local class = require("class")
local base_error = require("base_error")

-- 63 位正整数布局（大端序、按时间字典序可排）：
--   [30 bit 秒级相对时间戳（2024-01-01 起约 34 年）] [16 bit worker_id (0..65535)] [17 bit 同秒序列 (0..131071)]
local EPOCH_SEC = 1704067200 -- 2024-01-01 00:00:00 UTC
local WORKER_BITS = 16
local SEQ_BITS = 17
local MAX_TS = (1 << 30) - 1
local MAX_WORKER_ID = (1 << WORKER_BITS) - 1
local MAX_SEQ = (1 << SEQ_BITS) - 1
local TS_SHIFT = WORKER_BITS + SEQ_BITS
local WORKER_SHIFT = SEQ_BITS

local DEFAULT_DB_ADDR = ".database"
local DEFAULT_COLLECTION = "counters"
local DEFAULT_COUNTER_KEY = "uuid_worker_id"

-- Crockford Base32 字符表（去除了易混淆的 I/L/O/U，按 ASCII 升序保持字典序单调）
local BASE32_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
local BASE32_LEN = 13 -- ceil(63 / 5) = 13 位定长
local BASE32_DECODE = {}
for i = 1, #BASE32_ALPHABET do
    local ch = BASE32_ALPHABET:sub(i, i)
    BASE32_DECODE[ch] = i - 1
    BASE32_DECODE[ch:lower()] = i - 1
end

---@class game.UuidOptions
---@field worker_id integer? 显式指定 worker_id（0..65535，通常仅单测使用）
---@field db_addr network.RpcAddress? 分配 worker_id 的数据库服务地址（默认 `".database"`）
---@field collection string? 计数器集合名（默认 `"counters"`）
---@field counter_key string? 计数器主键 `_id`（默认 `"uuid_worker_id"`）
---@field rpc table? 可选 RPC 依赖注入
---@field now_fn (fun(): integer)? 物理墙钟函数（默认 `os.time`，绝不读取 `game.clock`）
---@field queue_factory (fun(): fun(fn: function, ...): ...)? 可选串行队列工厂

---@class game.UuidParts
---@field timestamp integer Unix 物理秒时间戳
---@field ts_offset integer 相对 2024-01-01 纪元的秒偏移
---@field worker_id integer 16 位节点/服务实例编号（0..65535）
---@field seq integer 17 位同秒自增序号（0..131071）
---@field raw integer 63 位正整数原值

---@class game.UuidGenerator
---@field new fun(self: game.UuidGenerator, opts?: game.UuidOptions): game.UuidGenerator
---@field worker_id integer?
---@field last_ts integer
---@field seq integer
---@field db_addr network.RpcAddress
---@field collection string
---@field counter_key string
---@field _rpc table?
---@field _now_fn (fun(): integer)?
---@field _queue_factory (fun(): fun(fn: function, ...): ...)?
---@field _init_queue (fun(fn: function, ...): ...)?
local Generator = class()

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
    local worker_id = (raw >> WORKER_SHIFT) & MAX_WORKER_ID
    local seq = raw & MAX_SEQ
    return {
        timestamp = EPOCH_SEC + ts_offset,
        ts_offset = ts_offset,
        worker_id = worker_id,
        seq = seq,
        raw = raw,
    }
end

---@param opts game.UuidOptions?
function Generator:ctor(opts)
    assert(opts == nil or type(opts) == "table", "game.uuid 选项必须是 table 或 nil")
    self.worker_id = nil
    self.last_ts = -1
    self.seq = 0
    self.db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    self.collection = (opts and opts.collection) or DEFAULT_COLLECTION
    self.counter_key = (opts and opts.counter_key) or DEFAULT_COUNTER_KEY
    self._rpc = opts and opts.rpc or nil
    self._now_fn = opts and opts.now_fn or nil
    self._queue_factory = opts and opts.queue_factory or nil
    self._init_queue = nil

    if opts and opts.worker_id ~= nil then
        assert(
            type(opts.worker_id) == "number"
            and math.type(opts.worker_id) == "integer"
            and opts.worker_id >= 0
            and opts.worker_id <= MAX_WORKER_ID,
            "worker_id 必须是 0..65535 的整数"
        )
        self.worker_id = opts.worker_id
    end
end

---@return integer
function Generator:_physical_now_sec()
    -- 严禁读取 game.clock，防止测试环境调表/回拨导致实体 UUID 撞号。
    if self._now_fn then
        local t = self._now_fn()
        assert(type(t) == "number", "now_fn 必须返回数字")
        return math.floor(t)
    end
    return os.time()
end

---@return integer
function Generator:_allocate_worker_id()
    if self.worker_id ~= nil then
        return self.worker_id
    end
    local rpc = self._rpc or require("network.rpc")
    local req = {
        query = { _id = self.counter_key },
        update = { ["$inc"] = { next_id = 1 } },
        upsert = true,
        new = true,
    }
    local code, doc = rpc.call_no_timeout(self.db_addr, "find_and_modify", self.collection, req)
    if code == base_error.call_fail then
        -- 多服务并发首次建 counters 文档时 MongoDB 可能抛 E11000，重试一次。
        code, doc = rpc.call_no_timeout(self.db_addr, "find_and_modify", self.collection, req)
    end
    assert(code == base_error.succ, "分配 uuid worker_id 失败 code=" .. tostring(code))
    assert(
        type(doc) == "table" and type(doc.next_id) == "number" and math.type(doc.next_id) == "integer" and
        doc.next_id >= 1,
        "uuid worker_id 计数器文档格式无效"
    )
    self.worker_id = (doc.next_id - 1) & MAX_WORKER_ID
    return self.worker_id
end

---向 MongoDB 申请一次 16 位 `worker_id`（建议在服务 `init()` 中调用，此后运行期 0 DB、0 让出）。
---@return integer
function Generator:init()
    if self.worker_id ~= nil then
        return self.worker_id
    end
    if self._init_queue == nil then
        local factory = self._queue_factory
        if factory == nil and package.loaded["skynet"] ~= nil then
            local ok, qf = pcall(require, "skynet.queue")
            if ok and type(qf) == "function" then
                factory = qf
            end
        end
        if factory ~= nil then
            self._init_queue = factory()
        end
    end
    if self._init_queue ~= nil then
        return self._init_queue(self._allocate_worker_id, self)
    end
    return self:_allocate_worker_id()
end

---生成单个 63 位正整数 UUID（物理墙钟 + 回拨单调保护 + 同秒序列溢出顺延）。
---@return integer
function Generator:gen_number()
    local worker_id = self.worker_id
    if worker_id == nil then
        worker_id = self:init()
    end

    local ts = self:_physical_now_sec() - EPOCH_SEC
    if ts < 0 then
        ts = 0
    end
    -- 时钟回拨保护：留在 last_ts 继续递增 seq，绝不倒退撞号也不阻塞协程。
    if ts < self.last_ts then
        ts = self.last_ts
    end

    if ts == self.last_ts then
        local next_seq = self.seq + 1
        if next_seq > MAX_SEQ then
            ts = self.last_ts + 1
            self.last_ts = ts
            self.seq = 0
        else
            self.seq = next_seq
        end
    else
        self.last_ts = ts
        self.seq = 0
    end

    assert(ts <= MAX_TS, "uuid 时间戳超出 30 位上限")
    return (ts << TS_SHIFT) | (worker_id << WORKER_SHIFT) | self.seq
end

---生成一个或批量生成 Base32 字符串 UUID（无参返回单串，传正整数 `count` 返回数组）。
---@param count integer?
---@return string|string[]
function Generator:gen(count)
    if count == nil then
        return encode_base32(self:gen_number())
    end
    assert(type(count) == "number" and math.type(count) == "integer" and count >= 1, "uuid count 必须是正整数")
    local list = {}
    for i = 1, count do
        list[i] = encode_base32(self:gen_number())
    end
    return list
end

-- 默认进程级/VM 级单例（支持热修保活 state）
local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.uuid"]

---@class game.UuidState
---@field default game.UuidGenerator?
local state = (type(existing) == "table" and type(existing._state) == "table") and existing._state
    or {
        default = nil,
    }

---@class game.Uuid
---@field _state game.UuidState
---@field EPOCH_SEC integer
---@field MAX_WORKER_ID integer
---@field MAX_SEQ integer
---@field BASE32_LEN integer
local Uuid = {
    _state = state,
    EPOCH_SEC = EPOCH_SEC,
    MAX_WORKER_ID = MAX_WORKER_ID,
    MAX_SEQ = MAX_SEQ,
    BASE32_LEN = BASE32_LEN,
}

---创建独立 UUID 生成器实例（适合多实例隔离或单元测试）。
---@param opts game.UuidOptions?
---@return game.UuidGenerator
function Uuid.new(opts)
    return Generator:new(opts)
end

---初始化当前服务 VM 的默认 UUID 生成器（向 MongoDB `counters` 申请一次 `worker_id`）。
---@param opts game.UuidOptions?
---@return integer worker_id
function Uuid.init(opts)
    if state.default == nil or opts ~= nil then
        state.default = Generator:new(opts)
    end
    return state.default:init()
end

---@return game.UuidGenerator
local function ensure_default()
    if state.default == nil then
        state.default = Generator:new()
    end
    return state.default
end

---生成单个 63 位正整数实体 UUID。
---@return integer
function Uuid.gen_number()
    return ensure_default():gen_number()
end

---生成单个或批量 13 位定长 Base32 实体 UUID。
---@param count integer?
---@return string|string[]
function Uuid.gen(count)
    return ensure_default():gen(count)
end

---将 63 位正整数编码为 13 位 Crockford Base32 字符串。
---@param num integer
---@return string
function Uuid.encode_base32(num)
    return encode_base32(num)
end

---将 13 位 Crockford Base32 字符串解码为 63 位正整数。
---@param str string
---@return integer
function Uuid.decode_base32(str)
    return decode_base32(str)
end

---解析实体 UUID 的时间戳、worker_id 与同秒序号（便于排查定位）。
---@param id integer|string
---@return game.UuidParts
function Uuid.split(id)
    return split_uuid(id)
end

---重置当前 VM 默认 UUID 生成器（仅供单元测试使用）。
function Uuid.reset()
    state.default = nil
end

return Uuid
