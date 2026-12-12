local class = require("class")
local TokenBucket = require("helper.token_bucket")

local DEFAULT_RATE_CAPACITY = 30
local DEFAULT_RATE_PER_SEC = 15

local modname = ...
local existing = type(modname) == "string" and package.loaded[modname] or nil

---@class gate.SessionStateStore
---@field next_session_id integer 单调递增会话 ID 计数器（热修保活，绝不复用 socket fd）

---@class gate.SessionOptions
---@field fd integer WebSocket 套接字句柄
---@field ip string? 客户端 IP
---@field now number? 单调时间戳（单位：秒）
---@field session_id integer? 可选显式会话 ID（默认单调分配）
---@field rate_capacity number? 令牌桶容量
---@field rate_per_sec number? 令牌桶每秒补充速率
---@field now_fn (fun(): number)? 令牌桶单调时钟函数
---@field bucket helper.TokenBucket? 可选外部构造的令牌桶

---@class gate.Session
---@field new fun(self: gate.Session, opts: gate.SessionOptions): gate.Session
---@field _state gate.SessionStateStore
---@field session_id integer 进程内单调递增会话 ID（与 fd 彻底解耦）
---@field fd integer 底层 WebSocket socket fd
---@field state "connected"|"authing"|"online"|"closed" 会话生命周期状态
---@field ip string 客户端真实 IP（受 trust_proxy 控制）
---@field connected_at number 建连单调时间戳（秒）
---@field last_active_at number 最近活跃单调时间戳（秒）
---@field authing_since number? 开始鉴权单调时间戳（秒）
---@field player_id string? 绑定在线后的玩家 ID
---@field game_node string? 绑定在线后的目标 game 节点名
---@field agent_service string? 绑定在线后的目标 agent 服务名（如 agent_1）
---@field bucket helper.TokenBucket 单连接请求限流令牌桶
---@field violations integer 协议违规累计次数
---@field rate_limit_hits integer 连续触发限流的次数
---@field pending_deliver string[]? authing 期间暂存的异步下行帧队列
---@field pending_deliver_bytes integer authing 暂存队列累计字节数
---@field pending_deliver_overflowed boolean authing 暂存队列是否已触发溢出（锁存以维持严格 FIFO 前缀）
---@field closed boolean 会话是否已关闭
local Session = class()

-- 热更新时复用已有单调计数表，防止热修后 session_id 倒退并与在途集群消息冲突。
Session._state = (type(existing) == "table" and type(existing._state) == "table") and existing._state
    or { next_session_id = 0 }

---@param value any
---@return boolean
local function is_finite_number(value)
    return type(value) == "number" and value == value and value < math.huge and value > -math.huge
end

---@param now number?
---@param now_fn (fun(): number)?
---@return number
local function resolve_now(now, now_fn)
    if now ~= nil then
        assert(is_finite_number(now), "now 必须是有限数字")
        return now
    end
    if now_fn ~= nil then
        local current = now_fn()
        assert(is_finite_number(current), "now_fn 必须返回有限数字")
        return current
    end
    return require("skynet").now() / 100
end

---分配进程内单调递增的会话 ID（绝不复用 socket fd）。
---@return integer
function Session.next_id()
    local next_id = Session._state.next_session_id + 1
    Session._state.next_session_id = next_id
    return next_id
end

---@param opts gate.SessionOptions
function Session:ctor(opts)
    assert(type(opts) == "table", "Session 选项必须是 table")
    assert(type(opts.fd) == "number" and opts.fd % 1 == 0, "Session fd 必须是整数")

    local session_id = opts.session_id
    if session_id ~= nil then
        assert(
            type(session_id) == "number" and session_id % 1 == 0 and session_id >= 1,
            "Session session_id 必须是正整数"
        )
    else
        session_id = Session.next_id()
    end

    local now = resolve_now(opts.now, opts.now_fn)
    local bucket = opts.bucket
    if bucket == nil then
        bucket = TokenBucket:new(
            opts.rate_capacity or DEFAULT_RATE_CAPACITY,
            opts.rate_per_sec or DEFAULT_RATE_PER_SEC,
            opts.now_fn
        )
    end

    self.session_id = session_id
    self.fd = opts.fd
    self.state = "connected"
    self.ip = (type(opts.ip) == "string" and opts.ip ~= "") and opts.ip or "unknown"
    self.connected_at = now
    self.last_active_at = now
    self.authing_since = nil
    self.player_id = nil
    self.game_node = nil
    self.agent_service = nil
    self.bucket = bucket
    self.violations = 0
    self.rate_limit_hits = 0
    self.pending_deliver = nil
    self.pending_deliver_bytes = 0
    self.pending_deliver_overflowed = false
    self.closed = false
end

---从 `connected` 进入 `authing`；其他状态一律拒绝以防止并发重复认证。
---@param now number?
---@return boolean
function Session:begin_auth(now)
    if self.closed or self.state ~= "connected" then
        return false
    end
    local current = resolve_now(now)
    self.state = "authing"
    self.authing_since = current
    self.last_active_at = current
    return true
end

---登录或重连失败时从 `authing` 回退到 `connected`（保留原始 connected_at 防止绕过登录超时）。
---@param now number?
---@return boolean
function Session:cancel_auth(now)
    if self.closed or self.state ~= "authing" then
        return false
    end
    self.state = "connected"
    self.authing_since = nil
    self:clear_pending_deliver()
    if now ~= nil then
        self.last_active_at = resolve_now(now)
    end
    return true
end

---轮换会话 ID（如鉴权 RPC 超时/异常回退后），防止迟到的旧 session_id 下行帧或自踢影响重试登录。
---@param new_session_id integer?
---@return integer old_session_id
---@return integer new_session_id
function Session:rotate_session_id(new_session_id)
    if new_session_id ~= nil then
        assert(
            type(new_session_id) == "number" and new_session_id % 1 == 0 and new_session_id >= 1,
            "Session session_id 必须是正整数"
        )
    else
        new_session_id = Session.next_id()
    end
    local old_session_id = self.session_id
    self.session_id = new_session_id
    return old_session_id, new_session_id
end

---仅允许从 `authing` 绑定到 `online`；若鉴权期间连接已关闭则返回 false。
---@param player_id string
---@param game_node string
---@param agent_service string
---@param now number?
---@return boolean
function Session:bind_online(player_id, game_node, agent_service, now)
    assert(type(player_id) == "string" and player_id ~= "", "player_id 必须是非空字符串")
    assert(type(game_node) == "string" and game_node ~= "", "game_node 必须是非空字符串")
    assert(type(agent_service) == "string" and agent_service ~= "", "agent_service 必须是非空字符串")
    if self.closed or self.state ~= "authing" then
        return false
    end
    local current = resolve_now(now)
    self.state = "online"
    self.authing_since = nil
    self.player_id = player_id
    self.game_node = game_node
    self.agent_service = agent_service
    self.last_active_at = current
    return true
end

---幂等标记会话关闭；仅首次关闭返回 true，便于外层执行一次性资源回收。
---@return boolean transitioned
function Session:mark_closed()
    if self.closed or self.state == "closed" then
        self.closed = true
        self.state = "closed"
        self.authing_since = nil
        self:clear_pending_deliver()
        return false
    end
    self.state = "closed"
    self.closed = true
    self.authing_since = nil
    self:clear_pending_deliver()
    return true
end

---刷新会话最近活跃时间（已关闭会话忽略）。
---@param now number?
function Session:touch(now)
    if self.closed then
        return
    end
    self.last_active_at = resolve_now(now)
end

---按单连接令牌桶判定当前请求是否放行。
---@param now number?
---@return boolean
function Session:allow_packet(now)
    if self.closed then
        return false
    end
    local ok = self.bucket:allow(1, now)
    if ok then
        self.rate_limit_hits = 0
    end
    return ok
end

---记录一次连续限流命中并返回是否达到踢出阈值。
---@param max_hits integer
---@return boolean exceeded
---@return integer count
function Session:record_rate_limit_hit(max_hits)
    assert(
        type(max_hits) == "number" and max_hits % 1 == 0 and max_hits >= 1,
        "max_hits 必须是正整数"
    )
    self.rate_limit_hits = self.rate_limit_hits + 1
    return self.rate_limit_hits >= max_hits, self.rate_limit_hits
end

---记录一次协议违规并返回是否达到踢出阈值。
---@param max_violations integer
---@return boolean exceeded
---@return integer count
function Session:record_violation(max_violations)
    assert(
        type(max_violations) == "number" and max_violations % 1 == 0 and max_violations >= 1,
        "max_violations 必须是正整数"
    )
    self.violations = self.violations + 1
    return self.violations >= max_violations, self.violations
end

---在 `authing` 期间有上限暂存服务端异步下行帧，待鉴权 RPC 确认成功后再按序写出。
---一旦触发上限即锁存溢出标志，拒绝所有后续暂存帧，避免后续小帧越过已丢弃的大帧破坏严格 FIFO 顺序。
---@param frame string
---@param max_bytes integer?
---@return boolean queued
function Session:enqueue_pending_deliver(frame, max_bytes)
    if self.closed or self.state ~= "authing" or type(frame) ~= "string" or self.pending_deliver_overflowed then
        return false
    end
    local size = #frame
    if max_bytes ~= nil and (self.pending_deliver_bytes + size) > max_bytes then
        self.pending_deliver_overflowed = true
        return false
    end
    local queue = self.pending_deliver
    if not queue then
        queue = {}
        self.pending_deliver = queue
    end
    queue[#queue + 1] = frame
    self.pending_deliver_bytes = self.pending_deliver_bytes + size
    return true
end

---取出并清空 `authing` 期间暂存的下行帧列表。
---@return string[]?
function Session:take_pending_deliver()
    local queue = self.pending_deliver
    self.pending_deliver = nil
    self.pending_deliver_bytes = 0
    self.pending_deliver_overflowed = false
    return queue
end

---清空 `authing` 期间暂存的下行帧（用于鉴权取消、失败或连接关闭）。
function Session:clear_pending_deliver()
    self.pending_deliver = nil
    self.pending_deliver_bytes = 0
    self.pending_deliver_overflowed = false
end

---是否允许接收服务端下行帧（`authing` 态仅暂存、`online` 态直接写出）。
---@return boolean
function Session:can_deliver()
    return not self.closed and (self.state == "authing" or self.state == "online")
end

---会话是否已绑定在线玩家。
---@return boolean
function Session:is_online()
    return not self.closed and self.state == "online"
end

return Session
