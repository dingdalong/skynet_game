local class = require("class")
local base_error = require("base_error")
local bson_util = require("game.bson_util")
local alert = require("game.alert")

-- 63 位正整数布局（大端序、按时间字典序可排）：
--   [30 bit 物理相对秒（2024-01-01 起约 34 年）] [16 bit 节点固定编号 fix_id (1..65535)] [17 bit 节点共享序列 (0..131071)]
local EPOCH_SEC = 1704067200 -- 2024-01-01 00:00:00 UTC
local TS_BITS = 30
local FIX_ID_BITS = 16
local SEQ_BITS = 17
local MAX_TS = (1 << TS_BITS) - 1
local MIN_FIX_ID = 1
local MAX_FIX_ID = (1 << FIX_ID_BITS) - 1
local MAX_SEQ = (1 << SEQ_BITS) - 1
local MAX_BATCH_COUNT = MAX_SEQ + 1
local TS_SHIFT = FIX_ID_BITS + SEQ_BITS
local FIX_ID_SHIFT = SEQ_BITS

local DEFAULT_SERVICE_ADDR = ".uuid_mgr"
local DEFAULT_DB_ADDR = ".database"
local COUNTERS_COLLECTION = "counters"
local SEQ_COUNTER_KEY = "uuid_node_seq"
local NODE_KEY_PREFIX = "uuid_node:"
local WAIT_NEXT_SEC_TICKS = 10
local DEFAULT_MAX_ROLLBACK_WAIT_SEC = 5

-- Crockford Base32 字符表（去除了易混淆的 I/L/O/U，按 ASCII 升序保持字典序单调）
local BASE32_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
local BASE32_LEN = 13 -- ceil(63 / 5) = 13 位定长（首字符有效位仅 3 bit，即 0..7）
local MAX_FIRST_BASE32_DIGIT = 7
local BASE32_DECODE = {}
for i = 1, #BASE32_ALPHABET do
    local ch = BASE32_ALPHABET:sub(i, i)
    BASE32_DECODE[ch] = i - 1
    BASE32_DECODE[ch:lower()] = i - 1
end

---@class game.UuidGeneratorOptions
---@field node_name string? 稳定节点标识（默认自动拼装 `<etc.cfg.node.name>-<etc.cfg.server.server_id>`，单测可显式覆盖）
---@field db_addr network.RpcAddress? 登记节点固定编号的数据库服务地址（默认 `".database"`）
---@field rpc table? 可选 RPC 依赖注入
---@field alert_mod table? 可选告警依赖注入
---@field now_fn (fun(): integer)? 物理墙钟函数（默认 `os.time`，绝不读取 `game.clock`）
---@field sleep_fn (fun(ticks: integer))? 等待睡眠函数（默认 `skynet.sleep`）
---@field max_rollback_wait_sec integer? 允许等待恢复的最大时钟回拨秒数（默认 `5`；超出直接告警拒绝）
---@field queue_factory (fun(): fun(fn: function, ...): ...)? 串行队列工厂（生产默认直接依赖 `skynet.queue`）

---@class game.UuidCallOptions
---@field service_addr network.RpcAddress? `.uuid_mgr` 地址（默认 `".uuid_mgr"`）
---@field rpc table? 可选 RPC 依赖注入

---@class game.UuidParts
---@field timestamp integer Unix 物理秒时间戳
---@field ts_offset integer 相对 2024-01-01 纪元的秒偏移
---@field fix_id integer 16 位节点固定编号（1..65535）
---@field seq integer 17 位同秒自增序号（0..131071）
---@field raw integer 63 位正整数原值

---@class game.UuidGenerator
---@field new fun(self: game.UuidGenerator, opts?: game.UuidGeneratorOptions): game.UuidGenerator
---@field node_name string?
---@field fix_id integer?
---@field last_ts integer
---@field seq integer
---@field boot_sec integer?
---@field initialized boolean
---@field db_addr network.RpcAddress
---@field max_rollback_wait_sec integer
---@field _rpc table?
---@field _alert_mod table?
---@field _now_fn (fun(): integer)?
---@field _sleep_fn (fun(ticks: integer))?
---@field _queue_factory (fun(): fun(fn: function, ...): ...)?
---@field _queue (fun(fn: function, ...): ...)?
local Generator = class()

---@param ts_offset integer
---@param fix_id integer
---@param seq integer
---@return integer
local function compose_uuid(ts_offset, fix_id, seq)
    assert(
        type(ts_offset) == "number" and math.type(ts_offset) == "integer" and ts_offset >= 0 and ts_offset <= MAX_TS,
        "uuid ts_offset 超出 30 位范围"
    )
    assert(
        type(fix_id) == "number" and math.type(fix_id) == "integer" and fix_id >= MIN_FIX_ID and fix_id <= MAX_FIX_ID,
        "uuid fix_id 必须是 1..65535 的整数"
    )
    assert(
        type(seq) == "number" and math.type(seq) == "integer" and seq >= 0 and seq <= MAX_SEQ,
        "uuid seq 超出 17 位范围"
    )
    return (ts_offset << TS_SHIFT) | (fix_id << FIX_ID_SHIFT) | seq
end

---@param num integer
---@return string
local function encode_base32(num)
    assert(type(num) == "number" and math.type(num) == "integer" and num >= 0, "uuid 数值必须是非负整数")
    local chars = {}
    local v = num
    for i = BASE32_LEN, 1, -1 do
        local idx = (v & 31) + 1
        chars[i] = BASE32_ALPHABET:sub(idx, idx)
        v = v >> 5
    end
    return table.concat(chars)
end

---@param str string
---@return integer
local function decode_base32(str)
    assert(type(str) == "string" and #str == BASE32_LEN, "uuid 字符串长度必须为 13")
    local v = 0
    for i = 1, BASE32_LEN do
        local digit = BASE32_DECODE[str:sub(i, i)]
        assert(digit ~= nil, "uuid 包含非法 Base32 字符: " .. str)
        if i == 1 then
            assert(digit <= MAX_FIRST_BASE32_DIGIT, "uuid 首字符超出 63 位有符号正整数范围（必须为 0..7）: " .. str)
        end
        v = (v << 5) | digit
    end
    return v
end

---@param id integer|string
---@return game.UuidParts
local function split_uuid(id)
    local raw
    if type(id) == "string" then
        raw = decode_base32(id)
    elseif type(id) == "number" and math.type(id) == "integer" and id >= 0 then
        raw = id
    else
        error("uuid 必须是 13 位 Base32 字符串或非负整数")
    end
    local ts_offset = raw >> TS_SHIFT
    local fix_id = (raw >> FIX_ID_SHIFT) & MAX_FIX_ID
    local seq = raw & MAX_SEQ
    return {
        timestamp = EPOCH_SEC + ts_offset,
        ts_offset = ts_offset,
        fix_id = fix_id,
        seq = seq,
        raw = raw,
    }
end

---@param ts_offset integer
---@param fix_id integer
---@param start_seq integer
---@param count integer
---@param as_base32 boolean
---@return (string|integer)[]
local function expand_range(ts_offset, fix_id, start_seq, count, as_base32)
    compose_uuid(ts_offset, fix_id, start_seq)
    compose_uuid(ts_offset, fix_id, start_seq + count - 1)
    local base = (ts_offset << TS_SHIFT) | (fix_id << FIX_ID_SHIFT)
    local out = {}
    for i = 0, count - 1 do
        local raw = base | (start_seq + i)
        out[i + 1] = as_base32 and encode_base32(raw) or raw
    end
    return out
end

---@param msg string
local function log_failure_safe(msg)
    local ok_log, log_mod = pcall(require, "log")
    if ok_log and type(log_mod) == "table" and type(log_mod.failure) == "function" then
        log_mod.failure("uuid_mgr", "clock_rollback", msg)
    end
end

---@param opts game.UuidGeneratorOptions?
function Generator:ctor(opts)
    assert(opts == nil or type(opts) == "table", "game.uuid 选项必须是 table 或 nil")
    self.node_name = opts and opts.node_name or nil
    self.fix_id = nil
    self.last_ts = -1
    self.seq = -1
    self.boot_sec = nil
    self.initialized = false
    self.db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    self.max_rollback_wait_sec = (opts and opts.max_rollback_wait_sec ~= nil) and opts.max_rollback_wait_sec
        or DEFAULT_MAX_ROLLBACK_WAIT_SEC
    self._rpc = opts and opts.rpc or nil
    self._alert_mod = opts and opts.alert_mod or nil
    self._now_fn = opts and opts.now_fn or nil
    self._sleep_fn = opts and opts.sleep_fn or nil
    self._queue_factory = opts and opts.queue_factory or nil
    self._queue = nil

    assert(
        type(self.max_rollback_wait_sec) == "number"
        and math.type(self.max_rollback_wait_sec) == "integer"
        and self.max_rollback_wait_sec >= 0,
        "max_rollback_wait_sec 必须是非负整数"
    )
end

---@return integer
function Generator:_physical_now_sec()
    -- 严禁读取 game.clock，防止逻辑调表/回拨导致实体 UUID 撞号。
    if self._now_fn then
        local t = self._now_fn()
        assert(type(t) == "number", "now_fn 必须返回数字")
        return math.floor(t)
    end
    return os.time()
end

---@param ticks integer
function Generator:_sleep_ticks(ticks)
    if self._sleep_fn then
        self._sleep_fn(ticks)
        return
    end
    require("skynet").sleep(ticks)
end

---@param target_sec integer
---@param reason string
---@param max_wait_sec integer
---@return integer now_sec
function Generator:_wait_until_sec(target_sec, reason, max_wait_sec)
    local max_loops = math.max(100, math.ceil((max_wait_sec * 100) / WAIT_NEXT_SEC_TICKS))
    local now = self:_physical_now_sec()
    local loops = 0
    while now < target_sec do
        loops = loops + 1
        if loops > max_loops then
            error(string.format("uuid 等待物理时钟推进超时 reason=%s now=%d target=%d", reason, now, target_sec))
        end
        self:_sleep_ticks(WAIT_NEXT_SEC_TICKS)
        now = self:_physical_now_sec()
    end
    return now
end

---@return fun(fn: function, ...): ...
function Generator:_ensure_queue()
    if self._queue == nil then
        -- 生产直接依赖 skynet.queue，缺失立即失败绝不无锁降级；纯 Lua 单测按需注入 queue_factory。
        local factory = self._queue_factory or require("skynet.queue")
        assert(type(factory) == "function", "uuid_mgr 缺少有效的 skynet.queue 串行队列工厂")
        self._queue = factory()
    end
    return self._queue
end

---@param fn function
---@param ... any
---@return ...
function Generator:_run_serialized(fn, ...)
    local queue = self:_ensure_queue()
    return queue(fn, self, ...)
end

---解析并校验本节点 UUID 登记名（默认从 `etc.cfg` 拼装 `<node.name>-<server.server_id>`，不触碰数据库）。
---@return string
function Generator:resolve_node_name()
    local node_name = self.node_name
    if node_name == nil then
        local cfg = require("etc.cfg")
        local base_name = type(cfg) == "table" and type(cfg.node) == "table" and cfg.node.name or nil
        bson_util.assert_safe_string(base_name, "uuid cfg.node.name")
        local server_id = type(cfg) == "table" and type(cfg.server) == "table" and cfg.server.server_id or nil
        assert(
            type(server_id) == "number" and math.type(server_id) == "integer" and server_id >= 1,
            "uuid 缺少合法的 server.server_id 配置"
        )
        node_name = string.format("%s-%d", base_name, server_id)
    end
    bson_util.assert_safe_string(node_name, "uuid node_name")
    self.node_name = node_name
    return node_name
end

---启动期仅校验节点标识、串行队列依赖并记录启动物理秒，不写库占号；真正取号时再按需懒申请 `fix_id`。
---@return string node_name
function Generator:validate_config()
    self:_ensure_queue()
    local node_name = self:resolve_node_name()
    if self.boot_sec == nil then
        self.boot_sec = self:_physical_now_sec()
    end
    return node_name
end

---@return integer
function Generator:_resolve_fix_id()
    if self.fix_id ~= nil then
        return self.fix_id
    end
    local node_name = self:resolve_node_name()

    local rpc = self._rpc or require("network.rpc")
    local mapping_id = NODE_KEY_PREFIX .. node_name

    -- 1. 已登记过的节点直接复用永久固定编号（重启零递增、零消耗额度）
    local find_code, existing = rpc.call(self.db_addr, "find_one", COUNTERS_COLLECTION, { _id = mapping_id })
    assert(
        find_code == base_error.succ,
        "查询 uuid 节点固定编号失败 node=" .. node_name .. " code=" .. tostring(find_code)
    )
    if type(existing) == "table" then
        assert(
            type(existing.fix_id) == "number"
            and math.type(existing.fix_id) == "integer"
            and existing.fix_id >= MIN_FIX_ID
            and existing.fix_id <= MAX_FIX_ID,
            "uuid 节点映射文档 fix_id 无效 node=" .. node_name
        )
        self.fix_id = existing.fix_id
        return self.fix_id
    end

    -- 2. 新节点名首次登记：原子分配 1..65535 编号（严禁取模回绕，越界直接报错阻断启动）
    local inc_req = {
        query = { _id = SEQ_COUNTER_KEY },
        update = { ["$inc"] = { next_id = 1 } },
        upsert = true,
        new = true,
    }
    local inc_code, counter_doc = rpc.call_no_timeout(self.db_addr, "find_and_modify", COUNTERS_COLLECTION, inc_req)
    if inc_code == base_error.call_fail then
        inc_code, counter_doc = rpc.call_no_timeout(self.db_addr, "find_and_modify", COUNTERS_COLLECTION, inc_req)
    end
    assert(inc_code == base_error.succ, "分配 uuid 节点固定编号失败 code=" .. tostring(inc_code))
    local candidate = type(counter_doc) == "table" and counter_doc.next_id or nil
    assert(
        type(candidate) == "number" and math.type(candidate) == "integer" and candidate >= MIN_FIX_ID,
        "uuid 节点编号计数器文档格式无效"
    )
    assert(
        candidate <= MAX_FIX_ID,
        string.format("uuid 节点固定编号已耗尽（超出 16 位上限 %d）: next_id=%d", MAX_FIX_ID, candidate)
    )

    -- 3. 持久化节点名 -> fix_id 映射（按 _id 主键幂等落盘，所有要求全局唯一的节点须共享同一登记库）
    local up_code, saved = bson_util.upsert_once(rpc, self.db_addr, COUNTERS_COLLECTION, { _id = mapping_id }, {
        _id = mapping_id,
        node_name = node_name,
        fix_id = candidate,
    })
    assert(up_code == base_error.succ and type(saved) == "table", "保存 uuid 节点映射失败 code=" .. tostring(up_code))
    assert(
        type(saved.fix_id) == "number"
        and math.type(saved.fix_id) == "integer"
        and saved.fix_id >= MIN_FIX_ID
        and saved.fix_id <= MAX_FIX_ID,
        "uuid 节点映射保存结果无效 node=" .. node_name
    )
    self.fix_id = saved.fix_id
    return self.fix_id
end

---@return integer
function Generator:_init_locked()
    if self.initialized then
        return assert(self.fix_id)
    end
    local fix_id = self:_resolve_fix_id()
    -- 依托“同一节点不并发多实例”部署约束，只需确保首次发号晚于进程启动所在自然秒即可消除同秒重启撞号；
    -- 节点启动已超过 1 秒后首次取号零等待，避免在玩家请求路径上无谓阻塞。
    local boot_sec = self.boot_sec or self:_physical_now_sec()
    self.boot_sec = boot_sec
    local ready_sec = self:_wait_until_sec(boot_sec + 1, "init_wait_next_second", 5)
    local ts = ready_sec - EPOCH_SEC
    assert(ts >= 0 and ts <= MAX_TS, "uuid 初始化物理时间戳超出 30 位范围: " .. tostring(ready_sec))
    self.last_ts = ts
    self.seq = -1
    self.initialized = true
    return fix_id
end

---初始化节点发号状态：按稳定节点名登记/复用固定编号，并等待进入下一个真实自然秒后就绪。
---@return integer fix_id
function Generator:init()
    return self:_run_serialized(self._init_locked)
end

---@param count integer
---@return integer ts_offset
---@return integer fix_id
---@return integer start_seq
function Generator:_alloc_range_locked(count)
    if not self.initialized then
        self:_init_locked()
    end

    local now_sec = self:_physical_now_sec()
    local ts = now_sec - EPOCH_SEC
    assert(ts >= 0 and ts <= MAX_TS, "uuid 物理时间戳超出 30 位范围: " .. tostring(now_sec))

    -- 真实物理时钟回拨检测：始终告警；小幅回拨可有限等待追平，大幅回拨直接拒绝发号，绝不透支未来时间。
    if ts < self.last_ts then
        local rollback_sec = self.last_ts - ts
        local msg = string.format(
            "uuid 检测到真实物理时钟回拨 node=%s fix_id=%d rollback_sec=%d last_ts=%d now_ts=%d",
            tostring(self.node_name or ""),
            assert(self.fix_id),
            rollback_sec,
            self.last_ts,
            ts
        )
        log_failure_safe(msg)
        local alert_mod = self._alert_mod or alert
        if type(alert_mod) == "table" and type(alert_mod.emit) == "function" then
            alert_mod.emit("uuid_mgr", "clock_rollback", msg, {
                node_name = self.node_name,
                fix_id = self.fix_id,
                rollback_sec = rollback_sec,
            })
        end
        if rollback_sec > self.max_rollback_wait_sec then
            error(
                string.format(
                    "uuid 真实时钟回拨 %d 秒超过等待上限 %d 秒，拒绝发号",
                    rollback_sec,
                    self.max_rollback_wait_sec
                )
            )
        end
        now_sec = self:_wait_until_sec(EPOCH_SEC + self.last_ts, "clock_rollback_wait", rollback_sec + 2)
        ts = now_sec - EPOCH_SEC
        assert(ts <= MAX_TS, "uuid 物理时间戳超出 30 位上限")
    end

    if ts > self.last_ts then
        self.last_ts = ts
        self.seq = count - 1
        return ts, assert(self.fix_id), 0
    end

    local start_seq = self.seq + 1
    local end_seq = start_seq + count - 1
    if end_seq <= MAX_SEQ then
        self.seq = end_seq
        return ts, assert(self.fix_id), start_seq
    end

    -- 当前自然秒序列耗尽：等待进入下一个真实自然秒，严禁透支未来时间戳。
    local next_sec = self:_wait_until_sec(EPOCH_SEC + self.last_ts + 1, "seq_exhausted_wait_next_second", 5)
    local next_ts = next_sec - EPOCH_SEC
    assert(next_ts <= MAX_TS, "uuid 物理时间戳超出 30 位上限")
    self.last_ts = next_ts
    self.seq = count - 1
    return next_ts, assert(self.fix_id), 0
end

---原子分配一段连续序列号（单次申请 `1..131072` 个，返回 `ts_offset, fix_id, start_seq`）。
---@param count integer?
---@return integer ts_offset
---@return integer fix_id
---@return integer start_seq
function Generator:alloc_range(count)
    local n = count == nil and 1 or count
    assert(
        type(n) == "number" and math.type(n) == "integer" and n >= 1 and n <= MAX_BATCH_COUNT,
        "uuid count 必须是 1..131072 的整数"
    )
    return self:_run_serialized(self._alloc_range_locked, n)
end

-- 节点内 `.uuid_mgr` 客户端门面配置（支持热修保活）
local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.uuid"]

---@class game.UuidClientState
---@field service_addr network.RpcAddress?
---@field rpc table?
local state = (type(existing) == "table" and type(existing._state) == "table") and existing._state
    or {
        service_addr = nil,
        rpc = nil,
    }

---@class game.Uuid
---@field _state game.UuidClientState
---@field EPOCH_SEC integer
---@field MIN_FIX_ID integer
---@field MAX_FIX_ID integer
---@field MAX_SEQ integer
---@field MAX_BATCH_COUNT integer
---@field BASE32_LEN integer
local Uuid = {
    _state = state,
    EPOCH_SEC = EPOCH_SEC,
    MIN_FIX_ID = MIN_FIX_ID,
    MAX_FIX_ID = MAX_FIX_ID,
    MAX_SEQ = MAX_SEQ,
    MAX_BATCH_COUNT = MAX_BATCH_COUNT,
    BASE32_LEN = BASE32_LEN,
}

---@param count integer
---@param opts game.UuidCallOptions?
---@return integer ts_offset
---@return integer fix_id
---@return integer start_seq
local function request_range(count, opts)
    assert(
        type(count) == "number" and math.type(count) == "integer" and count >= 1 and count <= MAX_BATCH_COUNT,
        "uuid count 必须是 1..131072 的整数"
    )
    local addr = (opts and opts.service_addr) or state.service_addr or DEFAULT_SERVICE_ADDR
    local rpc = (opts and opts.rpc) or state.rpc or require("network.rpc")
    local code, ts_offset, fix_id, start_seq = rpc.call_no_timeout(addr, "alloc_range", count)
    assert(code == base_error.succ, "向 .uuid_mgr 申请 UUID 失败 code=" .. tostring(code))
    assert(
        type(ts_offset) == "number"
        and math.type(ts_offset) == "integer"
        and type(fix_id) == "number"
        and math.type(fix_id) == "integer"
        and type(start_seq) == "number"
        and math.type(start_seq) == "integer",
        ".uuid_mgr 返回格式无效"
    )
    return ts_offset, fix_id, start_seq
end

---创建独立节点级 UUID 生成器实例（供 `.uuid_mgr` 服务与单元测试使用）。
---@param opts game.UuidGeneratorOptions?
---@return game.UuidGenerator
function Uuid.new(opts)
    return Generator:new(opts)
end

---配置当前 VM 访问 `.uuid_mgr` 的默认地址或 RPC 依赖（主要用于单测注入）。
---@param opts game.UuidCallOptions?
function Uuid.configure(opts)
    if opts == nil then
        state.service_addr = nil
        state.rpc = nil
        return
    end
    assert(type(opts) == "table", "opts 必须是 table 或 nil")
    state.service_addr = opts.service_addr
    state.rpc = opts.rpc
end

---重置当前 VM 默认客户端配置（仅供单元测试使用）。
function Uuid.reset()
    state.service_addr = nil
    state.rpc = nil
end

---向节点唯一 `.uuid_mgr` 服务申请单个 63 位正整数 UUID（1 次本地 RPC）。
---@param opts game.UuidCallOptions?
---@return integer
function Uuid.gen_number(opts)
    local ts, fix_id, start_seq = request_range(1, opts)
    return compose_uuid(ts, fix_id, start_seq)
end

---向节点唯一 `.uuid_mgr` 服务批量申请 `count` 个 63 位正整数 UUID（整批仅 1 次本地 RPC）。
---@param count integer
---@param opts game.UuidCallOptions?
---@return integer[]
function Uuid.gen_numbers(count, opts)
    local ts, fix_id, start_seq = request_range(count, opts)
    return expand_range(ts, fix_id, start_seq, count, false)
end

---向节点唯一 `.uuid_mgr` 服务申请单个或批量 13 位定长 Base32 UUID（无参返回单串，传 `count` 整批仅 1 次本地 RPC）。
---@param count integer?
---@param opts game.UuidCallOptions?
---@return string|string[]
function Uuid.gen(count, opts)
    if count == nil then
        return encode_base32(Uuid.gen_number(opts))
    end
    local ts, fix_id, start_seq = request_range(count, opts)
    return expand_range(ts, fix_id, start_seq, count, true)
end

---查询 `.uuid_mgr` 节点编号与统计信息。
---@param opts game.UuidCallOptions?
---@return table
function Uuid.info(opts)
    local addr = (opts and opts.service_addr) or state.service_addr or DEFAULT_SERVICE_ADDR
    local rpc = (opts and opts.rpc) or state.rpc or require("network.rpc")
    local code, info = rpc.call(addr, "info")
    assert(code == base_error.succ and type(info) == "table", "查询 .uuid_mgr 信息失败 code=" .. tostring(code))
    return info
end

---按 30/16/17 位拼装 63 位正整数 UUID。
---@param ts_offset integer
---@param fix_id integer
---@param seq integer
---@return integer
function Uuid.compose(ts_offset, fix_id, seq)
    return compose_uuid(ts_offset, fix_id, seq)
end

---将 63 位正整数编码为 13 位 Crockford Base32 字符串。
---@param num integer
---@return string
function Uuid.encode_base32(num)
    return encode_base32(num)
end

---将 13 位 Crockford Base32 字符串解码为 63 位正整数（首字符必须为 `0..7`，拒绝 64 位有符号溢出）。
---@param str string
---@return integer
function Uuid.decode_base32(str)
    return decode_base32(str)
end

---解析实体 UUID 的物理时间戳、节点固定编号 `fix_id` 与同秒序号（便于排查定位）。
---@param id integer|string
---@return game.UuidParts
function Uuid.split(id)
    return split_uuid(id)
end

return Uuid
