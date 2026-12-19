local skynet = require("skynet")
local class = require("class")
local base_error = require("base_error")
local log = require("log")
local Timer = require("helper.timer")
local network_rpc = require("network.rpc")
local alert = require("game.alert")

local DEFAULT_REDIS_ADDR = ".redis"
local DEFAULT_TTL_MS = 30000
local DEFAULT_RENEW_INTERVAL_SEC = 10
local DEFAULT_RETRY_INTERVAL_SEC = 2
local DEFAULT_RPC_TIMEOUT_TICKS = 300
local TIMER_CLOSE_WAIT_SEC = 5

-- 原子续期/抢回脚本：
--   1) 键仍属于本 boot_id -> PEXPIRE 续期，返回 { 1, boot_id }
--   2) 键不存在（如 Redis 重启丢键）-> SET PX 重新占回，返回 { 2, boot_id }
--   3) 键已被其他 boot_id 占用（双开冲突）-> 不改写，返回 { 0, holder }
local RENEW_OR_REACQUIRE_SCRIPT = [[
local cur = redis.call("GET", KEYS[1])
if cur == ARGV[1] then
    redis.call("PEXPIRE", KEYS[1], ARGV[2])
    return { 1, cur }
end
if not cur then
    redis.call("SET", KEYS[1], ARGV[1], "PX", ARGV[2])
    return { 2, ARGV[1] }
end
return { 0, cur }
]]

local RENEW_GUARD_MT = {
    __close = function(guard)
        guard.owner.renewing = false
    end,
}

---@class game_sdk.BootLockParams
---@field boot_id string 当前节点进程级启动标识
---@field ttl_ms integer? 锁 TTL（毫秒，默认 30000）
---@field renew_interval_sec number? 续期间隔（秒，默认 10）
---@field retry_interval_sec number? 抢锁重试间隔（秒，默认 2）
---@field max_wait_ms integer? 抢锁最大等待时长（毫秒，默认等于 ttl_ms）
---@field redis_addr any? Redis 服务地址（默认 `".redis"`）
---@field rpc_timeout_ticks integer? RPC 超时 tick（默认 300）
---@field cfg table? 可选配置注入（单测用）
---@field rpc table? 可选 RPC 依赖注入（单测用）
---@field alert_mod table? 可选告警依赖注入（单测用）
---@field timer_opts helper.TimerOptions? 可选定时器参数（单测用）
---@field sleep_fn (fun(ticks: integer))? 可选睡眠函数（单测用）
---@field now_ms_fn (fun(): integer)? 可选单调毫秒时钟（单测用）

---@class game_sdk.BootLockService
---@field new fun(self: game_sdk.BootLockService): game_sdk.BootLockService
---@field redis_addr any
---@field rpc_timeout_ticks integer
---@field lock_key string?
---@field boot_id string?
---@field ttl_ms integer
---@field renew_interval_sec number
---@field retry_interval_sec number
---@field max_wait_ms integer
---@field held boolean
---@field acquired_once boolean
---@field closing boolean
---@field renewing boolean
---@field timer helper.Timer?
---@field reacquired_total integer
---@field conflict_total integer
---@field renew_fail_total integer
---@field _rpc table?
---@field _alert table?
---@field _sleep_fn (fun(ticks: integer))?
---@field _now_ms_fn (fun(): integer)?
local BootLockService = class()

BootLockService.commands = {
    stats = true,
}

function BootLockService:ctor()
    self.redis_addr = DEFAULT_REDIS_ADDR
    self.rpc_timeout_ticks = DEFAULT_RPC_TIMEOUT_TICKS
    self.lock_key = nil
    self.boot_id = nil
    self.ttl_ms = DEFAULT_TTL_MS
    self.renew_interval_sec = DEFAULT_RENEW_INTERVAL_SEC
    self.retry_interval_sec = DEFAULT_RETRY_INTERVAL_SEC
    self.max_wait_ms = DEFAULT_TTL_MS
    self.held = false
    self.acquired_once = false
    self.closing = false
    self.renewing = false
    self.timer = nil
    self.reacquired_total = 0
    self.conflict_total = 0
    self.renew_fail_total = 0
    self._rpc = nil
    self._alert = nil
    self._sleep_fn = nil
    self._now_ms_fn = nil
end

---@return integer
function BootLockService:_now_ms()
    if self._now_ms_fn then
        return self._now_ms_fn()
    end
    return skynet.now() * 10
end

---@param ticks integer
function BootLockService:_sleep(ticks)
    if ticks <= 0 then
        return
    end
    if self._sleep_fn then
        self._sleep_fn(ticks)
        return
    end
    skynet.sleep(ticks)
end

---@param cmd string
---@param ... any
---@return integer code
---@return any ...
function BootLockService:_call_redis(cmd, ...)
    local rpc = self._rpc or network_rpc
    if type(rpc.call_timeout) == "function" then
        return rpc.call_timeout(self.redis_addr, self.rpc_timeout_ticks, cmd, ...)
    end
    return rpc.call(self.redis_addr, cmd, ...)
end

---@return string holder
---@return integer remaining_ms
function BootLockService:_inspect_holder()
    local g_code, holder = self:_call_redis("get", self.lock_key)
    local t_code, pttl = self:_call_redis("pttl", self.lock_key)
    local holder_str = (g_code == base_error.succ and holder ~= nil) and tostring(holder) or "<unknown>"
    local rem_ms = (t_code == base_error.succ and type(pttl) == "number") and math.tointeger(pttl) or -1
    return holder_str, rem_ms
end

---@param params game_sdk.BootLockParams
function BootLockService:init(params)
    assert(type(params) == "table", "boot_lock 启动参数必须是 table")
    assert(type(params.boot_id) == "string" and params.boot_id ~= "", "boot_lock 缺少非空 boot_id")

    local cfg = params.cfg or require("etc.cfg")
    local server_id = type(cfg) == "table" and type(cfg.server) == "table" and cfg.server.server_id or nil
    local node_name = type(cfg) == "table" and type(cfg.node) == "table" and cfg.node.name or nil
    assert(
        type(server_id) == "number" and math.type(server_id) == "integer" and server_id >= 1,
        "boot_lock 缺少合法的 server.server_id 配置"
    )
    assert(type(node_name) == "string" and node_name ~= "", "boot_lock 缺少合法的 node.name 配置")

    local ttl_ms = params.ttl_ms or DEFAULT_TTL_MS
    assert(type(ttl_ms) == "number" and math.type(ttl_ms) == "integer" and ttl_ms >= 1000, "ttl_ms 必须是 >= 1000 的整数")
    local renew_sec = params.renew_interval_sec or DEFAULT_RENEW_INTERVAL_SEC
    assert(type(renew_sec) == "number" and renew_sec > 0, "renew_interval_sec 必须大于 0")
    local retry_sec = params.retry_interval_sec or DEFAULT_RETRY_INTERVAL_SEC
    assert(type(retry_sec) == "number" and retry_sec > 0, "retry_interval_sec 必须大于 0")
    local max_wait_ms = params.max_wait_ms ~= nil and params.max_wait_ms or (ttl_ms + math.floor(retry_sec * 1000))
    assert(
        type(max_wait_ms) == "number" and math.type(max_wait_ms) == "integer" and max_wait_ms >= 0,
        "max_wait_ms 必须是非负整数"
    )

    self.redis_addr = params.redis_addr or DEFAULT_REDIS_ADDR
    self.rpc_timeout_ticks = params.rpc_timeout_ticks or DEFAULT_RPC_TIMEOUT_TICKS
    self.boot_id = params.boot_id
    self.lock_key = string.format("lock:boot:%d:%s", server_id, node_name)
    self.ttl_ms = ttl_ms
    self.renew_interval_sec = renew_sec
    self.retry_interval_sec = retry_sec
    self.max_wait_ms = max_wait_ms
    self._rpc = params.rpc
    self._alert = params.alert_mod
    self._sleep_fn = params.sleep_fn
    self._now_ms_fn = params.now_ms_fn

    local start_ms = self:_now_ms()
    local logged_wait = false
    local last_holder = nil

    while true do
        local code, acquired = self:_call_redis("lock", self.lock_key, self.boot_id, self.ttl_ms)
        if code ~= base_error.succ then
            error(
                string.format("获取节点启动锁 Redis RPC 失败 key=%s code=%s", self.lock_key, tostring(code)),
                0
            )
        end
        if acquired == true then
            self.held = true
            self.acquired_once = true
            break
        end

        local holder, remaining_ms = self:_inspect_holder()
        if not logged_wait or holder ~= last_holder then
            logged_wait = true
            last_holder = holder
            log.warn(
                "boot_lock",
                "acquire_wait",
                "启动锁被占用，等待重试 key=%s self=%s holder=%s remaining_ms=%d max_wait_ms=%d",
                self.lock_key,
                self.boot_id,
                holder,
                remaining_ms,
                self.max_wait_ms
            )
        end

        local elapsed_ms = self:_now_ms() - start_ms
        if elapsed_ms >= self.max_wait_ms then
            error(
                string.format(
                    "同服节点启动锁已被占用且等待超时，拒绝双开启动 key=%s self=%s holder=%s remaining_ms=%d waited_ms=%d",
                    self.lock_key,
                    self.boot_id,
                    holder,
                    remaining_ms,
                    elapsed_ms
                ),
                0
            )
        end

        local wait_ms = math.min(math.floor(self.retry_interval_sec * 1000), self.max_wait_ms - elapsed_ms)
        local wait_ticks = math.max(1, math.ceil(wait_ms / 10))
        self:_sleep(wait_ticks)
    end

    local timer_opts = type(params.timer_opts) == "table" and table.deep_copy(params.timer_opts) or {}
    timer_opts.log_tag = timer_opts.log_tag or "boot_lock"
    self.timer = Timer:new(timer_opts)
    self.timer:every(self.renew_interval_sec, self, "_renew")
    log.info(
        "boot_lock",
        "init",
        "节点启动锁已获取 key=%s boot_id=%s ttl_ms=%d renew_sec=%s",
        self.lock_key,
        self.boot_id,
        self.ttl_ms,
        tostring(self.renew_interval_sec)
    )
end

function BootLockService:_renew()
    if self.closing or self.renewing or not self.lock_key or not self.boot_id then
        return
    end
    self.renewing = true
    local _guard <close> = setmetatable({ owner = self }, RENEW_GUARD_MT)
    local _ = _guard

    local alert_mod = self._alert or alert
    local code, res = self:_call_redis("eval", RENEW_OR_REACQUIRE_SCRIPT, 1, self.lock_key, self.boot_id, self.ttl_ms)
    if code ~= base_error.succ or type(res) ~= "table" then
        self.renew_fail_total = self.renew_fail_total + 1
        local msg = string.format(
            "启动锁续期失败（保留进程继续运行，等待下次重试） key=%s boot_id=%s code=%s res=%s",
            self.lock_key,
            self.boot_id,
            tostring(code),
            tostring(res)
        )
        log.warn("boot_lock", "renew_failed", "%s", msg)
        alert_mod.emit("boot_lock", "renew_failed", msg, {
            key = self.lock_key,
            boot_id = self.boot_id,
            code = code,
        })
        return
    end

    local status = res[1]
    local holder = tostring(res[2] or "")
    if status == 1 then
        self.held = true
        return
    end
    if status == 2 then
        self.held = true
        self.reacquired_total = self.reacquired_total + 1
        log.warn(
            "boot_lock",
            "reacquired",
            "启动锁键消失（疑似 Redis 重启），已重新占回 key=%s boot_id=%s ttl_ms=%d",
            self.lock_key,
            self.boot_id,
            self.ttl_ms
        )
        return
    end

    -- status == 0：键被其他 boot_id 占用，说明可能发生同服双开，发严重告警但不杀进程。
    self.held = false
    self.conflict_total = self.conflict_total + 1
    local err_msg = string.format(
        "严重告警：节点启动锁已被其他实例占用（疑似同服双开），请立即排查 key=%s self=%s holder=%s",
        self.lock_key,
        self.boot_id,
        holder
    )
    log.failure("boot_lock", "lock_conflict", err_msg)
    alert_mod.emit("boot_lock", "lock_conflict", err_msg, {
        key = self.lock_key,
        boot_id = self.boot_id,
        holder = holder,
    })
end

---@return table
function BootLockService:stats()
    return {
        key = self.lock_key,
        boot_id = self.boot_id,
        ttl_ms = self.ttl_ms,
        held = self.held,
        reacquired_total = self.reacquired_total,
        conflict_total = self.conflict_total,
        renew_fail_total = self.renew_fail_total,
    }
end

---@return boolean
function BootLockService:close()
    self.closing = true
    if self.timer and not self.timer.closed then
        self.timer:close(TIMER_CLOSE_WAIT_SEC)
    end
    if self.acquired_once and self.lock_key and self.boot_id then
        local code, released = self:_call_redis("unlock", self.lock_key, self.boot_id)
        self.held = false
        if code ~= base_error.succ then
            log.warn(
                "boot_lock",
                "close",
                "关服释放启动锁失败（将等待 TTL 自然过期） key=%s boot_id=%s code=%s",
                self.lock_key,
                self.boot_id,
                tostring(code)
            )
        else
            log.info(
                "boot_lock",
                "close",
                "关服释放启动锁完成 key=%s boot_id=%s released=%s",
                self.lock_key,
                self.boot_id,
                tostring(released == true)
            )
        end
    end
    return true
end

return BootLockService
