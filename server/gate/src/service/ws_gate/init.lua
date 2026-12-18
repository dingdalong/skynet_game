local skynet = require("skynet")
local socket = require("skynet.socket")
local websocket = require("http.websocket")
local cluster = require("skynet.cluster")
local class = require("class")
local base_error = require("base_error")
local log = require("log")
local protobuf = require("helper.protobuf")
local crypto = require("helper.crypto")
local Timer = require("helper.timer")
local Metrics = require("helper.metrics")
local nodes = require("network.nodes")
local network_rpc = require("network.rpc")
local protocol = require("game.protocol")
local game_error = require("game.error")
local route = require("game.route")
local clock = require("game.clock")
local Session = require("gate.session")

local GATE_CLUSTER_SERVICE = "gate"
local DEFAULT_CLOSE_FALLBACK_TICKS = 100
local AUTH_TIMEOUT_GRACE_SEC = 5
local MIN_AUTH_RPC_TIMEOUT_TICKS = 300
local MAX_AUTHING_DELIVER_BYTES = 262144
local MAX_PLAYER_ID_BYTES = 128
local MAX_IP_BYTES = 64

---@class ws_gate.GameLiveness
---@field healthy boolean 该 game 节点当前是否健康
---@field topology_mismatch boolean 该 game 节点是否存在拓扑哈希不一致隔离
---@field game_boot string? 最近观测到的 game 节点启动标识
---@field fail_count integer 连续探活失败次数
---@field probing boolean 当前是否已有在途探活协程

---@class ws_gate.Service
---@field new fun(self: ws_gate.Service): ws_gate.Service
---@field config table? 节点配置引用
---@field node_name string 当前 gate 节点名
---@field gate_service string 集群注册服务名（固定为 "gate"）
---@field boot_id string? 进程级 CSPRNG 启动标识（用于屏蔽旧实例延迟下发/踢人）
---@field listen_id integer? WebSocket 监听套接字句柄
---@field ws_path string 允许握手的 WebSocket 路径
---@field trust_proxy boolean 是否信任反向代理的 X-Real-IP / X-Forwarded-For 头
---@field max_connections integer 最大并发连接数（含待握手）
---@field max_connections_per_ip integer 单 IP 最大并发连接数（0 表示不限制）
---@field max_frame_bytes integer 单帧最大载荷字节数
---@field login_timeout_sec number 建连后未完成登录的超时秒数
---@field idle_timeout_sec number 在线后无上行帧的空闲超时秒数
---@field rate_capacity number 单连接令牌桶容量
---@field rate_per_sec number 单连接令牌桶每秒补充速率
---@field max_violations integer 单连接协议违规踢出阈值
---@field ping_interval_sec number game 节点保活探针周期（秒）
---@field fail_threshold integer 判定 game 节点失联的连续失败次数阈值
---@field topology table? 集群拓扑配置（game_nodes / agents_per_game）
---@field topology_hash string? 当前拓扑确定性哈希
---@field sessions_by_fd table<integer, gate.Session> fd 到会话映射
---@field sessions_by_id table<integer, gate.Session> session_id 到会话映射
---@field ip_counts table<string, integer> 按客户端 IP 统计的当前活跃连接数
---@field active_count integer 当前活跃会话数（O(1) 指标）
---@field pending_fds table<integer, boolean> 已 accept 尚未进入 websocket.accept 的 fd 集合
---@field pending_count integer 当前 pending fd 数量
---@field closing boolean 是否处于关服流程
---@field timer helper.Timer? 定时器实例
---@field scan_timer_id integer? 1 秒超时扫描定时器 ID
---@field liveness_timer_id integer? game 探活定时器 ID
---@field game_liveness table<string, ws_gate.GameLiveness> 各 game 节点健康状态
---@field reconnecting_nodes table<string, boolean> 正在执行异步单飞重连的 game 节点集合
---@field rr_cursor integer 登录选节点轮询游标
---@field frames_in_total integer 累计收帧计数（O(1)）
---@field frames_out_total integer 累计发帧计数（O(1)）
---@field kicks_total table<string, integer> 按 ErrorCode 名称分桶的累计踢人计数（O(1)）
---@field errors_total table<string, integer> 按 ErrorCode 名称分桶的累计错误响应计数（O(1)）
---@field now_fn (fun(): number)? 可选单调秒级时钟函数（便于单测注入）
local Gate = class()

Gate.commands = {
    deliver = true,
    kick = true,
}

local accept_cleanup_mt = {
    __close = function(guard)
        if guard.session then
            guard.service:_cleanup_session(guard.fd, guard.session, true)
        end
    end,
}

local probe_guard_mt = {
    __close = function(guard)
        guard.state.probing = false
    end,
}

local reconnect_guard_mt = {
    __close = function(guard)
        guard.service.reconnecting_nodes[guard.game_node] = nil
    end,
}

---@param service_name string
---@return string
local function remote_service_name(service_name)
    if service_name:sub(1, 1) == "@" then
        return service_name
    end
    return "@" .. service_name
end

---@param addr any
---@return string
local function extract_peer_ip(addr)
    if type(addr) ~= "string" or addr == "" then
        return "unknown"
    end
    local ipv6 = addr:match("^%[([^%]]+)%]")
    if ipv6 and ipv6 ~= "" then
        return ipv6
    end
    local host = addr:match("^(.+):%d+$")
    if host and host ~= "" then
        return host
    end
    return addr
end

---@param ip string
---@return boolean
local function is_valid_ipv4(ip)
    local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not a then
        return false
    end
    if
        (#a > 1 and a:sub(1, 1) == "0")
        or (#b > 1 and b:sub(1, 1) == "0")
        or (#c > 1 and c:sub(1, 1) == "0")
        or (#d > 1 and d:sub(1, 1) == "0")
    then
        return false
    end
    local n1, n2, n3, n4 = math.tointeger(a), math.tointeger(b), math.tointeger(c), math.tointeger(d)
    return n1 ~= nil
        and n2 ~= nil
        and n3 ~= nil
        and n4 ~= nil
        and n1 <= 255
        and n2 <= 255
        and n3 <= 255
        and n4 <= 255
end

---@param side string
---@param allow_ipv4_tail boolean
---@return integer?
local function count_ipv6_groups(side, allow_ipv4_tail)
    if side == "" then
        return 0
    end
    if side:sub(1, 1) == ":" or side:sub(-1) == ":" then
        return nil
    end
    local groups = 0
    local pos = 1
    local len = #side
    while pos <= len do
        local colon = side:find(":", pos, true)
        local seg = colon and side:sub(pos, colon - 1) or side:sub(pos)
        if seg == "" then
            return nil
        end
        if not colon and allow_ipv4_tail and seg:find(".", 1, true) then
            if not is_valid_ipv4(seg) then
                return nil
            end
            groups = groups + 2
        else
            if #seg > 4 or not seg:match("^[0-9a-fA-F]+$") then
                return nil
            end
            groups = groups + 1
        end
        if not colon then
            break
        end
        pos = colon + 1
    end
    return groups
end

---@param ip string
---@return boolean
local function is_valid_ipv6(ip)
    if not ip:find(":", 1, true) or ip:find(":::", 1, true) then
        return false
    end
    local dcolon_start, dcolon_end = ip:find("::", 1, true)
    if dcolon_start then
        if ip:find("::", dcolon_end + 1, true) then
            return false
        end
        local left = ip:sub(1, dcolon_start - 1)
        local right = ip:sub(dcolon_end + 1)
        local left_groups = count_ipv6_groups(left, false)
        local right_groups = count_ipv6_groups(right, true)
        if left_groups == nil or right_groups == nil then
            return false
        end
        return (left_groups + right_groups) < 8
    end
    local groups = count_ipv6_groups(ip, true)
    return groups == 8
end

---@param raw string?
---@return string?
local function sanitize_ip(raw)
    if type(raw) ~= "string" then
        return nil
    end
    local trimmed = raw:match("^%s*([^%s,]+)%s*$")
    if not trimmed or trimmed == "" then
        return nil
    end
    local bracketed = trimmed:match("^%[([^%]]+)%]$")
    if bracketed then
        trimmed = bracketed
    end
    if #trimmed == 0 or #trimmed > MAX_IP_BYTES then
        return nil
    end
    if is_valid_ipv4(trimmed) or is_valid_ipv6(trimmed) then
        return trimmed
    end
    return nil
end

---@param headers table<string, any>
---@param lower_name string
---@return string?
local function find_header(headers, lower_name)
    local value = headers[lower_name]
    if value == nil then
        for key, item in pairs(headers) do
            if type(key) == "string" and key:lower() == lower_name then
                value = item
                break
            end
        end
    end
    if type(value) == "table" then
        -- 存在多个同名代理头时取最后一个（最靠近受信任反向代理追加的值）。
        value = value[#value]
    end
    if type(value) ~= "string" then
        return nil
    end
    return value
end

---@param peer_addr any
---@param headers table<string, any>?
---@param trust_proxy boolean
---@return string
local function resolve_client_ip(peer_addr, headers, trust_proxy)
    local peer_ip = extract_peer_ip(peer_addr)
    if not trust_proxy or type(headers) ~= "table" then
        return peer_ip
    end
    local forwarded = find_header(headers, "x-forwarded-for")
    if forwarded ~= nil then
        -- 存在 X-Forwarded-For 时仅采信最右侧一段（受信任反向代理追加的值）；
        -- 若最右侧段为空或非法，绝不向左回退到客户端可伪造的前序段，也不回退到 X-Real-IP。
        local last_comma = forwarded:match("^.*(),")
        local rightmost = last_comma and forwarded:sub(last_comma + 1) or forwarded
        local candidate = sanitize_ip(rightmost)
        if candidate then
            return candidate
        end
        return peer_ip
    end
    local real_ip = sanitize_ip(find_header(headers, "x-real-ip"))
    if real_ip then
        return real_ip
    end
    return peer_ip
end

---@param reason integer|string|nil
---@return string
local function normalize_kick_reason(reason)
    if type(reason) == "number" then
        return game_error.name(reason)
    end
    if type(reason) == "string" and reason ~= "" then
        local code = game_error[reason]
        if type(code) == "number" then
            return game_error.name(code)
        end
    end
    return "UNKNOWN"
end

function Gate:ctor()
    self.config = nil
    self.node_name = "gate"
    self.gate_service = GATE_CLUSTER_SERVICE
    self.boot_id = nil
    self.listen_id = nil
    self.ws_path = "/ws"
    self.trust_proxy = false
    self.max_connections = 4096
    self.max_connections_per_ip = 0
    self.max_frame_bytes = 65536
    self.login_timeout_sec = 10
    self.idle_timeout_sec = 60
    self.rate_capacity = 30
    self.rate_per_sec = 15
    self.max_violations = 5
    self.ping_interval_sec = 5
    self.fail_threshold = 3
    self.topology = nil
    self.topology_hash = nil
    self.sessions_by_fd = {}
    self.sessions_by_id = {}
    self.ip_counts = {}
    self.active_count = 0
    self.pending_fds = {}
    self.pending_count = 0
    self.closing = false
    self.timer = nil
    self.scan_timer_id = nil
    self.liveness_timer_id = nil
    self.game_liveness = {}
    self.reconnecting_nodes = {}
    self.rr_cursor = 0
    self.frames_in_total = 0
    self.frames_out_total = 0
    self.kicks_total = {}
    self.errors_total = {}
    self.now_fn = nil
end

---@return number
function Gate:_now()
    if self.now_fn then
        return self.now_fn()
    end
    return skynet.now() / 100
end

---@return integer
function Gate:_next_session_id()
    return Session.next_id()
end

---@return integer
function Gate:_auth_rpc_timeout_ticks()
    return math.max(MIN_AUTH_RPC_TIMEOUT_TICKS, math.floor(self.login_timeout_sec * 100))
end

---@param session gate.Session
---@return integer old_session_id
---@return integer new_session_id
function Gate:_rotate_session_id(session)
    local old_id = session.session_id
    local new_id = self:_next_session_id()
    if self.sessions_by_id[old_id] == session then
        self.sessions_by_id[old_id] = nil
    end
    session:rotate_session_id(new_id)
    if not session.closed then
        self.sessions_by_id[new_id] = session
    end
    return old_id, new_id
end

---单飞异步失效代理缓存并重连指定 game 节点，避免同步阻塞请求协程或触发集群重连风暴。
---@param game_node string
function Gate:_schedule_reconnect(game_node)
    if self.closing or self.reconnecting_nodes[game_node] then
        return
    end
    self.reconnecting_nodes[game_node] = true
    local service = self
    skynet.fork(function()
        local guard <close> = setmetatable({ service = service, game_node = game_node }, reconnect_guard_mt)
        local _ = guard
        if service.closing then
            return
        end
        network_rpc.invalidate(game_node)
        pcall(nodes.reconnect, game_node)
    end)
end

---@param fd integer
function Gate:_close_unstarted_fd(fd)
    if type(socket.close_fd) == "function" then
        -- Skynet socket.listen() 会提前写入 socket_pool[id]，此时 close_fd 会断言失败，需回退 socket.close。
        local ok = pcall(socket.close_fd, fd)
        if ok then
            return
        end
    end
    pcall(socket.close, fd)
end

---@param reason integer|string|nil
---@return string
function Gate:_record_kick(reason)
    local label = normalize_kick_reason(reason)
    self.kicks_total[label] = (self.kicks_total[label] or 0) + 1
    return label
end

---@param code integer
function Gate:_record_error(code)
    local label = game_error.name(code)
    self.errors_total[label] = (self.errors_total[label] or 0) + 1
end

---@param fd integer
---@param code integer
---@param seq integer
---@param sid integer
---@param message string?
---@return boolean
function Gate:_send_error(fd, code, seq, sid, message)
    self:_record_error(code)
    return self:_send_frame(fd, protocol.encode_error(code, seq, sid, message))
end

---@param fd integer
---@param frame string
---@return boolean
function Gate:_send_frame(fd, frame)
    local ok, err = pcall(websocket.write, fd, frame, "binary")
    if ok then
        self.frames_out_total = self.frames_out_total + 1
        return true
    end
    log.debug("ws_gate", "ws_write", "发送帧失败 fd=%s error=%s", tostring(fd), tostring(err))
    return false
end

---下行写出失败时立即清理会话、通知 agent 解绑并异步关闭连接，防止静默丢帧导致客户端状态失步。
---@param session gate.Session
function Gate:_close_on_write_error(session)
    if not session or session.closed then
        return
    end
    local fd = session.fd
    log.warn("ws_gate", "ws_write", "下行帧写出失败，主动断开会话 fd=%d session_id=%d", fd, session.session_id)
    self:_cleanup_session(fd, session, true)
    self:_close_socket_async(fd, 1006, "write_failed")
end

---@param fd integer
---@param ws_code integer?
---@param ws_reason string?
function Gate:_close_socket_worker(fd, ws_code, ws_reason)
    -- 超时兜底 socket.shutdown 防止半开连接在 socket.close 上永久阻塞（SB-002），
    -- 同时保留正常连接写出 KickPush 与 WS close 帧的窗口。
    local done = false
    if type(skynet.timeout) == "function" then
        skynet.timeout(DEFAULT_CLOSE_FALLBACK_TICKS, function()
            if not done then
                pcall(socket.shutdown, fd)
            end
        end)
    end
    local is_closed = type(websocket.is_close) == "function" and websocket.is_close(fd)
    if not is_closed then
        pcall(websocket.close, fd, ws_code, ws_reason)
    end
    done = true
end

---@param fd integer
---@param ws_code integer?
---@param ws_reason string?
function Gate:_close_socket_async(fd, ws_code, ws_reason)
    local service = self
    skynet.fork(function()
        service:_close_socket_worker(fd, ws_code, ws_reason)
    end)
end

---@param ip string?
function Gate:_inc_ip_count(ip)
    if type(ip) == "string" and ip ~= "" then
        self.ip_counts[ip] = (self.ip_counts[ip] or 0) + 1
    end
end

---@param ip string?
function Gate:_dec_ip_count(ip)
    if type(ip) == "string" and ip ~= "" then
        local count = (self.ip_counts[ip] or 0) - 1
        if count > 0 then
            self.ip_counts[ip] = count
        else
            self.ip_counts[ip] = nil
        end
    end
end

---@param ip string
---@return boolean
function Gate:_ip_limit_exceeded(ip)
    return self.max_connections_per_ip > 0 and (self.ip_counts[ip] or 0) >= self.max_connections_per_ip
end

---@param game_node string
---@param agent_service string
---@param player_id string
---@param session_id integer
function Gate:_send_disconnect(game_node, agent_service, player_id, session_id)
    network_rpc.send(
        { node = game_node, service = remote_service_name(agent_service) },
        "disconnect",
        player_id,
        self.node_name,
        self.gate_service,
        self.boot_id,
        session_id
    )
end

---幂等清理会话并防止 fd 复用引发 ABA 误删；必要时向 agent 发送 disconnect。
---@param fd integer
---@param expected_session gate.Session?
---@param notify_agent boolean
function Gate:_cleanup_session(fd, expected_session, notify_agent)
    local session = expected_session or self.sessions_by_fd[fd]
    if not session then
        return
    end
    local was_online = session.state == "online"
    local player_id = session.player_id
    local game_node = session.game_node
    local agent_service = session.agent_service
    local session_id = session.session_id
    local session_ip = session.ip

    local transitioned = session:mark_closed()
    if self.sessions_by_fd[fd] == session then
        self.sessions_by_fd[fd] = nil
    end
    if self.sessions_by_id[session_id] == session then
        self.sessions_by_id[session_id] = nil
        if self.active_count > 0 then
            self.active_count = self.active_count - 1
        end
    end
    if not transitioned then
        return
    end
    self:_dec_ip_count(session_ip)
    if notify_agent and was_online and player_id and game_node and agent_service then
        self:_send_disconnect(game_node, agent_service, player_id, session_id)
    end
end

---@param session gate.Session
---@param reason_code integer
---@param fatal boolean
---@param message string?
---@param notify_agent boolean
---@param force_shutdown boolean?
function Gate:_kick_local(session, reason_code, fatal, message, notify_agent, force_shutdown)
    if not session or session.closed then
        return
    end
    local fd = session.fd
    local reason_name = self:_record_kick(reason_code)
    if not force_shutdown then
        local frame = protocol.encode_push("KickPush", {
            reason = reason_code,
            fatal = fatal == true,
            message = message or reason_name,
        }, 0)
        self:_send_frame(fd, frame)
    end
    self:_cleanup_session(fd, session, notify_agent)
    if force_shutdown then
        pcall(socket.shutdown, fd)
        self:_close_socket_async(fd, 1008, reason_name)
    else
        local ws_code = (
                reason_code == game_error.KICK_GATE_SHUTDOWN or reason_code == game_error.KICK_SERVER_RESTARTED
            )
            and 1001
            or 1000
        self:_close_socket_async(fd, ws_code, reason_name)
    end
end

---@param session gate.Session
---@param detail string
function Gate:_handle_violation(session, detail)
    if session.closed then
        return
    end
    local exceeded = session:record_violation(self.max_violations)
    if exceeded then
        self:_kick_local(session, game_error.KICK_PROTOCOL_ERROR, true, detail, true, false)
    end
end

---@return string?
function Gate:_pick_game_node()
    local game_nodes = self.topology and self.topology.game_nodes
    if type(game_nodes) ~= "table" or #game_nodes == 0 then
        return nil
    end
    local count = #game_nodes
    for offset = 1, count do
        local idx = ((self.rr_cursor + offset - 1) % count) + 1
        local node_name = game_nodes[idx]
        local state = self.game_liveness[node_name]
        if state == nil or state.healthy then
            self.rr_cursor = idx
            return node_name
        end
    end
    return nil
end

---@param session gate.Session
---@param seq integer
---@param payload string
function Gate:_handle_ping(session, seq, payload)
    local ok_body, body = pcall(protocol.decode_payload, "PingReq", payload)
    if not ok_body or type(body) ~= "table" then
        self:_send_error(session.fd, game_error.BAD_REQUEST, seq, 0, "invalid PingReq")
        self:_handle_violation(session, "invalid PingReq")
        return
    end
    local reply = protocol.encode_response("PingRes", {
        client_time = body.client_time or 0,
        server_time = clock.now_ms(),
    }, seq, 0)
    self:_send_frame(session.fd, reply)
end

---@param frames any
---@return boolean
local function is_valid_auth_frames(frames)
    if type(frames) ~= "table" or #frames == 0 then
        return false
    end
    for i = 1, #frames do
        if type(frames[i]) ~= "string" or #frames[i] == 0 then
            return false
        end
    end
    return true
end

---@param session gate.Session
---@param seq integer
---@param game_node string
---@param rpc_code base_error
---@param res any
---@param auth_ctx { session_id: integer, player_id: string?, target_node: string?, target_agent: string? }?
function Gate:_finish_auth(session, seq, game_node, rpc_code, res, auth_ctx)
    local auth_session_id = (auth_ctx and auth_ctx.session_id) or session.session_id
    if rpc_code ~= base_error.succ then
        log.failure(
            "ws_gate",
            string.format("auth rpc node=%s session_id=%d", game_node, auth_session_id),
            "code=" .. tostring(rpc_code)
        )
        local cancelled = session:cancel_auth(self:_now())
        if cancelled then
            -- 轮换 session_id，彻底隔离迟到的旧鉴权下行帧或 KICK_DUPLICATE_LOGIN 自踢。
            self:_rotate_session_id(session)
            self:_send_error(session.fd, game_error.SERVER_BUSY, seq, 0, "login service unavailable")
        end
        if
            auth_ctx ~= nil
            and type(auth_ctx.player_id) == "string"
            and auth_ctx.player_id ~= ""
            and type(auth_ctx.target_node) == "string"
            and auth_ctx.target_node ~= ""
            and type(auth_ctx.target_agent) == "string"
            and auth_ctx.target_agent ~= ""
        then
            -- timeout 与 call_fail 均可能发生在 agent 已提交绑定之后，统一四元组幂等清理。
            self:_send_disconnect(auth_ctx.target_node, auth_ctx.target_agent, auth_ctx.player_id, auth_session_id)
        end
        if rpc_code == base_error.call_fail then
            -- 仅在连接级调用失败时异步单飞重连；timeout 不重连以防止健康集群链路重连风暴。
            self:_schedule_reconnect(game_node)
        end
        return
    end

    if type(res) ~= "table" or res.ok ~= true then
        local err_code = (type(res) == "table" and type(res.code) == "number" and res.code ~= 0) and res.code
            or game_error.INTERNAL_ERROR
        local err_msg = (type(res) == "table" and type(res.error) == "string" and res.error ~= "") and res.error
            or "authentication failed"
        if session:cancel_auth(self:_now()) then
            -- 无论何种鉴权失败一律轮换 session_id，阻断迟到帧串号与同连接重试自踢。
            self:_rotate_session_id(session)
            self:_send_error(session.fd, err_code, seq, 0, err_msg)
            if
                err_code == game_error.UNAUTHORIZED
                or err_code == game_error.BAD_REQUEST
                or err_code == game_error.SESSION_EXPIRED
            then
                self:_handle_violation(session, "auth rejected: " .. err_msg)
            end
        end
        return
    end

    local target_game_node = (type(res.game_node) == "string" and res.game_node ~= "") and res.game_node or game_node
    local player_id = res.player_id
    local agent_service = res.agent_service
    if type(player_id) ~= "string" or player_id == "" or type(agent_service) ~= "string" or agent_service == "" then
        log.failure("ws_gate", "auth", "login 返回缺少 player_id 或 agent_service")
        if session:cancel_auth(self:_now()) then
            self:_rotate_session_id(session)
            self:_send_error(session.fd, game_error.INTERNAL_ERROR, seq, 0, "invalid login response")
        end
        return
    end

    if not is_valid_auth_frames(res.frames) then
        log.failure("ws_gate", "auth", "login 返回缺少有效的控制帧 frames")
        if session:cancel_auth(self:_now()) then
            self:_rotate_session_id(session)
            self:_send_error(session.fd, game_error.INTERNAL_ERROR, seq, 0, "invalid login response frames")
        end
        self:_send_disconnect(target_game_node, agent_service, player_id, auth_session_id)
        return
    end

    local returned_boot = res.game_boot
    if type(returned_boot) ~= "string" or returned_boot == "" then
        log.failure("ws_gate", "auth", "login 返回缺少有效的目标节点 game_boot")
        if session:cancel_auth(self:_now()) then
            self:_rotate_session_id(session)
            self:_send_error(session.fd, game_error.INTERNAL_ERROR, seq, 0, "invalid login response game_boot")
        end
        self:_send_disconnect(target_game_node, agent_service, player_id, auth_session_id)
        return
    end

    local target_liveness = self.game_liveness[target_game_node]
    if target_liveness ~= nil and target_liveness.topology_mismatch then
        log.warn(
            "ws_gate",
            "auth",
            "目标 game 节点拓扑不一致，拒绝绑定 target=%s player_id=%s session_id=%d",
            target_game_node,
            player_id,
            auth_session_id
        )
        if session:cancel_auth(self:_now()) then
            self:_rotate_session_id(session)
            self:_send_error(session.fd, game_error.SERVER_BUSY, seq, 0, "game node topology mismatch")
        end
        self:_send_disconnect(target_game_node, agent_service, player_id, auth_session_id)
        return
    end

    local current_boot = target_liveness ~= nil and target_liveness.game_boot or nil
    local target_restarted = current_boot ~= nil and returned_boot ~= current_boot

    local session_stale = self.closing
        or session.closed
        or session.state ~= "authing"
        or session.session_id ~= auth_session_id
        or self.sessions_by_id[auth_session_id] ~= session
        or (type(websocket.is_close) == "function" and websocket.is_close(session.fd))
        or (type(socket.disconnected) == "function" and socket.disconnected(session.fd))

    if session_stale then
        if session.session_id == auth_session_id then
            self:_cleanup_session(session.fd, session, false)
        end
        -- 客户端在途关闭连接或会话已轮换时尽力通知 agent 解绑（丢失也由 agent 租约自动回收）。
        self:_send_disconnect(target_game_node, agent_service, player_id, auth_session_id)
        return
    end

    if target_restarted then
        self:_kick_local(
            session,
            game_error.KICK_SERVER_RESTARTED,
            false,
            "game server restarted",
            false,
            false
        )
        -- 尽力解绑（若目标节点已重启，旧会话已消失，新节点收到 disconnect 为安全空操作；
        -- 若探活滞后而实际绑定在新实例，可避免新实例残留空会话直至租约过期）。
        self:_send_disconnect(target_game_node, agent_service, player_id, auth_session_id)
        -- 立即触发单飞异步探活刷新 target_game_node 的 game_boot，把重启后反复误踢窗口缩至单次 RPC。
        local service = self
        skynet.fork(function()
            service:_probe_game_node(target_game_node)
        end)
        return
    end

    local pending_frames = session:take_pending_deliver()
    session:bind_online(player_id, target_game_node, agent_service, self:_now())

    local auth_frames = res.frames
    for i = 1, #auth_frames do
        if not self:_send_frame(session.fd, auth_frames[i]) then
            self:_close_on_write_error(session)
            return
        end
    end
    if pending_frames then
        for i = 1, #pending_frames do
            if not self:_send_frame(session.fd, pending_frames[i]) then
                self:_close_on_write_error(session)
                return
            end
        end
    end
end

---@param session gate.Session
---@param seq integer
---@param payload string
---@param now number
function Gate:_handle_login(session, seq, payload, now)
    local ok_body, body = pcall(protocol.decode_payload, "LoginReq", payload)
    if not ok_body or type(body) ~= "table" then
        self:_send_error(session.fd, game_error.BAD_REQUEST, seq, 0, "invalid LoginReq")
        self:_handle_violation(session, "invalid LoginReq")
        return
    end

    local game_node = self:_pick_game_node()
    if not game_node then
        self:_send_error(session.fd, game_error.SERVER_BUSY, seq, 0, "no healthy game node")
        return
    end

    if not session:begin_auth(now) then
        self:_send_error(session.fd, game_error.BUSY, seq, 0, "authentication in progress")
        return
    end

    local session_id = session.session_id
    local timeout_ticks = self:_auth_rpc_timeout_ticks()
    local req = {
        gate_node = self.node_name,
        gate_service = self.gate_service,
        gate_boot = self.boot_id,
        session_id = session_id,
        seq = seq,
        budget_ticks = timeout_ticks,
        token = body.token or "",
        ip = session.ip,
        client_version = body.client_version or "",
        client_info = body.client_info,
    }
    local rpc_code, res = network_rpc.call_timeout(
        { node = game_node, service = "@login" },
        timeout_ticks,
        "login",
        req
    )
    self:_finish_auth(session, seq, game_node, rpc_code, res, {
        session_id = session_id,
    })
end

---@param session gate.Session
---@param seq integer
---@param payload string
---@param now number
function Gate:_handle_reconnect(session, seq, payload, now)
    local ok_body, body = pcall(protocol.decode_payload, "ReconnectReq", payload)
    if not ok_body or type(body) ~= "table" then
        self:_send_error(session.fd, game_error.BAD_REQUEST, seq, 0, "invalid ReconnectReq")
        self:_handle_violation(session, "invalid ReconnectReq")
        return
    end

    local player_id = body.player_id
    if
        type(player_id) ~= "string"
        or player_id == ""
        or #player_id > MAX_PLAYER_ID_BYTES
        or player_id:find("%z")
        or utf8.len(player_id) == nil
    then
        self:_send_error(session.fd, game_error.BAD_REQUEST, seq, 0, "invalid player_id")
        self:_handle_violation(session, "invalid player_id")
        return
    end

    local game_node, agent_service = route.locate(player_id, self.topology)
    local liveness = self.game_liveness[game_node]
    if liveness and not liveness.healthy then
        self:_send_error(session.fd, game_error.SERVER_BUSY, seq, 0, "game node unavailable")
        return
    end

    if not session:begin_auth(now) then
        self:_send_error(session.fd, game_error.BUSY, seq, 0, "authentication in progress")
        return
    end

    local session_id = session.session_id
    local timeout_ticks = self:_auth_rpc_timeout_ticks()
    local req = {
        gate_node = self.node_name,
        gate_service = self.gate_service,
        gate_boot = self.boot_id,
        session_id = session_id,
        seq = seq,
        budget_ticks = timeout_ticks,
        player_id = player_id,
        resume_token = body.resume_token or "",
        last_sid = body.last_sid or 0,
        ip = session.ip,
    }
    local rpc_code, res = network_rpc.call_timeout(
        { node = game_node, service = "@login" },
        timeout_ticks,
        "reconnect",
        req
    )
    self:_finish_auth(session, seq, game_node, rpc_code, res, {
        session_id = session_id,
        player_id = player_id,
        target_node = game_node,
        target_agent = agent_service,
    })
end

---直接在 websocket 读协程中按连接 FIFO 顺序处理上行帧，严禁逐帧 skynet.fork 破坏顺序。
---@param fd integer
---@param msg string
---@param msgtype string?
function Gate:_on_message(fd, msg, msgtype)
    if self.closing then
        return
    end
    local session = self.sessions_by_fd[fd]
    if not session or session.closed then
        return
    end

    self.frames_in_total = self.frames_in_total + 1
    local now = self:_now()

    if msgtype ~= "binary" then
        self:_send_error(fd, game_error.BAD_REQUEST, 0, 0, "binary frame required")
        self:_handle_violation(session, "non-binary websocket frame")
        return
    end

    if type(msg) ~= "string" or #msg > self.max_frame_bytes then
        self:_send_error(fd, game_error.PAYLOAD_TOO_LARGE, 0, 0, "payload too large")
        self:_handle_violation(session, "payload too large")
        return
    end

    local frame, dec_err = protocol.decode_frame(msg)
    if not frame then
        self:_send_error(fd, game_error.BAD_REQUEST, 0, 0, dec_err or "invalid frame")
        self:_handle_violation(session, dec_err or "invalid frame")
        return
    end

    local seq = frame.seq
    if type(seq) ~= "number" or seq <= 0 or seq % 1 ~= 0 then
        self:_send_error(fd, game_error.BAD_REQUEST, 0, 0, "invalid seq")
        self:_handle_violation(session, "invalid seq")
        return
    end

    if frame.code ~= 0 then
        self:_send_error(fd, game_error.BAD_REQUEST, seq, 0, "invalid request code")
        self:_handle_violation(session, "invalid request code")
        return
    end

    local msg_id = frame.id
    local msg_name = type(msg_id) == "number" and protocol.name_of(msg_id) or nil
    if not msg_name or not protocol.is_request(msg_name) then
        self:_send_error(fd, game_error.BAD_REQUEST, seq, 0, "unknown request")
        self:_handle_violation(session, "unknown request")
        return
    end

    -- 包括 PingReq 在内的全部请求均受单连接令牌桶限流保护；连续限流超阈值视作恶意洪泛踢出。
    if not session:allow_packet(now) then
        self:_send_error(fd, game_error.RATE_LIMITED, seq, 0, "rate limited")
        if session:record_rate_limit_hit(self.max_violations) then
            self:_kick_local(session, game_error.KICK_PROTOCOL_ERROR, true, "rate limit exceeded", true, false)
        end
        return
    end

    session:touch(now)

    if session.state == "authing" then
        self:_send_error(fd, game_error.BUSY, seq, 0, "authentication in progress")
        return
    end

    -- 未登录连接的 PingReq 由网关本地回复；在线玩家的 PingReq 转发给 agent 刷新租约并同步逻辑时间。
    if msg_name == "PingReq" and session.state ~= "online" then
        self:_handle_ping(session, seq, frame.payload or "")
        return
    end

    if session.state == "connected" then
        if msg_name == "LoginReq" then
            self:_handle_login(session, seq, frame.payload or "", now)
            return
        end
        if msg_name == "ReconnectReq" then
            self:_handle_reconnect(session, seq, frame.payload or "", now)
            return
        end
        self:_send_error(fd, game_error.UNAUTHORIZED, seq, 0, "unauthorized")
        return
    end

    if session.state == "online" then
        if msg_name == "LoginReq" or msg_name == "ReconnectReq" then
            self:_send_error(fd, game_error.BAD_REQUEST, seq, 0, "already authenticated")
            return
        end
        local target_liveness = self.game_liveness[session.game_node]
        if target_liveness and target_liveness.topology_mismatch then
            self:_kick_local(
                session,
                game_error.KICK_SERVER_RESTARTED,
                false,
                "game node topology mismatch",
                false,
                false
            )
            return
        end
        network_rpc.send(
            { node = session.game_node, service = remote_service_name(session.agent_service) },
            "client",
            session.player_id,
            self.node_name,
            self.gate_service,
            self.boot_id,
            session.session_id,
            msg_id,
            seq,
            frame.payload or ""
        )
    end
end

---@param fd integer
---@param addr string?
---@return gate.Session
function Gate:_on_ws_connect(fd, addr)
    if self.closing or self.active_count >= self.max_connections then
        error("gate overloaded or closing")
    end
    local peer_ip = extract_peer_ip(addr)
    if not self.trust_proxy and self:_ip_limit_exceeded(peer_ip) then
        error("gate per-ip connection limit reached: " .. peer_ip)
    end
    local session = Session:new({
        fd = fd,
        ip = peer_ip,
        now = self:_now(),
        rate_capacity = self.rate_capacity,
        rate_per_sec = self.rate_per_sec,
        now_fn = self.now_fn,
    })
    self.sessions_by_fd[fd] = session
    self.sessions_by_id[session.session_id] = session
    self.active_count = self.active_count + 1
    self:_inc_ip_count(session.ip)
    return session
end

---@param fd integer
---@param addr string?
---@param header table<string, any>?
---@param url string?
function Gate:_on_ws_handshake(fd, addr, header, url)
    local path = type(url) == "string" and (url:match("^([^?]+)") or url) or ""
    if path ~= self.ws_path then
        error("unsupported websocket path: " .. tostring(path))
    end
    local session = self.sessions_by_fd[fd]
    if session and not session.closed then
        local resolved_ip = resolve_client_ip(addr, header, self.trust_proxy)
        if resolved_ip ~= session.ip then
            self:_dec_ip_count(session.ip)
            session.ip = resolved_ip
            self:_inc_ip_count(session.ip)
        end
        if self.max_connections_per_ip > 0 and (self.ip_counts[session.ip] or 0) > self.max_connections_per_ip then
            error("gate per-ip connection limit reached: " .. session.ip)
        end
    end
end

---对 WebSocket 原生 ping 控制帧施加单连接限流，防止绕过业务帧限流的 ping 洪泛。
---@param fd integer
function Gate:_on_ws_ping(fd)
    if self.closing then
        return
    end
    local session = self.sessions_by_fd[fd]
    if not session or session.closed then
        return
    end
    local now = self:_now()
    if not session:allow_packet(now) then
        self:_handle_violation(session, "websocket ping flood")
        return
    end
    session:touch(now)
end

---@param fd integer
---@param size integer?
function Gate:_on_ws_warning(fd, size)
    local session = self.sessions_by_fd[fd]
    if not session or session.closed then
        return
    end
    log.warn(
        "ws_gate",
        "slow_consumer",
        "慢消费者写缓冲积压，立即断开 fd=%d session_id=%d size_kb=%s",
        fd,
        session.session_id,
        tostring(size)
    )
    self:_kick_local(session, game_error.KICK_SLOW_CONSUMER, false, "slow consumer", true, true)
end

---@param fd integer
---@param addr string?
function Gate:_on_tcp_accept(fd, addr)
    if self.closing or (self.active_count + self.pending_count) >= self.max_connections then
        self:_close_unstarted_fd(fd)
        return
    end
    self.pending_fds[fd] = true
    self.pending_count = self.pending_count + 1
    local service = self
    skynet.fork(function()
        service:_accept(fd, addr)
    end)
end

---@param fd integer
---@param addr string?
function Gate:_accept(fd, addr)
    if not self.pending_fds[fd] then
        return
    end
    self.pending_fds[fd] = nil
    if self.pending_count > 0 then
        self.pending_count = self.pending_count - 1
    end
    if self.closing then
        self:_close_unstarted_fd(fd)
        return
    end

    local service = self
    local cleanup_guard <close> = setmetatable({ service = self, fd = fd, session = nil }, accept_cleanup_mt)
    local handle = {
        connect = function(conn_fd)
            cleanup_guard.session = service:_on_ws_connect(conn_fd, addr)
        end,
        handshake = function(conn_fd, header, url)
            service:_on_ws_handshake(conn_fd, addr, header, url)
        end,
        message = function(conn_fd, msg, msgtype)
            service:_on_message(conn_fd, msg, msgtype)
        end,
        ping = function(conn_fd)
            service:_on_ws_ping(conn_fd)
        end,
        warning = function(id_or_ws, size)
            -- Skynet http.websocket 触发 warning 时首参为 ws_obj（含 .id），同时兼容单测直传 fd。
            local warn_fd = type(id_or_ws) == "table" and id_or_ws.id or id_or_ws
            if type(warn_fd) == "number" then
                service:_on_ws_warning(warn_fd, size)
            end
        end,
        close = function(conn_fd)
            service:_cleanup_session(conn_fd, cleanup_guard.session, true)
        end,
        error = function(conn_fd, err)
            if not service.closing then
                log.failure("ws_gate", "ws_error fd=" .. tostring(conn_fd) .. " addr=" .. tostring(addr), err)
            end
            service:_cleanup_session(conn_fd, cleanup_guard.session, true)
        end,
    }

    local pcall_ok, accept_ok, accept_err = pcall(websocket.accept, fd, handle, "ws", addr)
    if cleanup_guard.session then
        service:_cleanup_session(fd, cleanup_guard.session, true)
    end
    if not pcall_ok then
        if not self.closing then
            log.failure("ws_gate", "ws_accept addr=" .. tostring(addr), accept_ok)
        end
    elseif not accept_ok and not self.closing then
        log.failure("ws_gate", "ws_accept addr=" .. tostring(addr), accept_err)
    end
end

---1 秒超时扫描：清理未登录超时与在线空闲超时会话（全部采用非阻塞关闭）。
function Gate:_on_timeout_scan()
    if self.closing then
        return
    end
    local now = self:_now()
    local auth_timeout = math.max(self.login_timeout_sec, AUTH_TIMEOUT_GRACE_SEC) + AUTH_TIMEOUT_GRACE_SEC
    local expired = {}
    for _, session in pairs(self.sessions_by_id) do
        if not session.closed then
            if session.state == "connected" and (now - session.connected_at) >= self.login_timeout_sec then
                expired[#expired + 1] = { session = session, message = "login timeout" }
            elseif session.state == "authing" and session.authing_since and (now - session.authing_since) >= auth_timeout then
                expired[#expired + 1] = { session = session, message = "auth timeout" }
            elseif session.state == "online" and (now - session.last_active_at) >= self.idle_timeout_sec then
                expired[#expired + 1] = { session = session, message = "idle timeout" }
            end
        end
    end
    for i = 1, #expired do
        local item = expired[i]
        self:_kick_local(item.session, game_error.KICK_IDLE_TIMEOUT, false, item.message, true, false)
    end
end

---@param game_node string
---@param message string
function Gate:_kick_game_node_sessions(game_node, message)
    local targets = {}
    for _, session in pairs(self.sessions_by_id) do
        if not session.closed and session.game_node == game_node then
            targets[#targets + 1] = session
        end
    end
    for i = 1, #targets do
        self:_kick_local(targets[i], game_error.KICK_SERVER_RESTARTED, false, message, false, false)
    end
end

---@param game_node string
function Gate:_probe_game_node(game_node)
    if self.closing then
        return
    end
    local state = self.game_liveness[game_node]
    if not state or state.probing then
        return
    end
    state.probing = true
    local guard <close> = setmetatable({ state = state }, probe_guard_mt)
    local _ = guard

    local rpc_code, res = network_rpc.call(
        { node = game_node, service = "@login" },
        "ping",
        self.node_name,
        self.gate_service,
        self.boot_id,
        self.topology_hash
    )
    if self.closing then
        return
    end

    if rpc_code == base_error.succ and type(res) == "table" then
        local new_boot = res.game_boot
        if res.topology_match == false then
            log.warn(
                "ws_gate",
                "liveness",
                "拓扑哈希不一致，隔离目标节点并踢出既有会话 game_node=%s local=%s remote=%s",
                game_node,
                tostring(self.topology_hash),
                tostring(res.topology_hash)
            )
            state.healthy = false
            state.topology_mismatch = true
            if type(new_boot) == "string" and new_boot ~= "" then
                state.game_boot = new_boot
            end
            self:_kick_game_node_sessions(game_node, "game node topology mismatch")
            return
        end
        local old_boot = state.game_boot
        state.fail_count = 0
        state.healthy = true
        state.topology_mismatch = false
        if type(new_boot) == "string" and new_boot ~= "" then
            state.game_boot = new_boot
            if old_boot ~= nil and old_boot ~= new_boot then
                log.warn(
                    "ws_gate",
                    "liveness",
                    "检测到 game 节点重启 game_node=%s old_boot=%s new_boot=%s",
                    game_node,
                    old_boot,
                    new_boot
                )
                self:_kick_game_node_sessions(game_node, "game server restarted")
            end
        end
        return
    end

    state.fail_count = state.fail_count + 1
    log.warn(
        "ws_gate",
        "liveness",
        "game 节点探活失败 game_node=%s code=%s fail_count=%d",
        game_node,
        tostring(rpc_code),
        state.fail_count
    )
    if state.fail_count >= self.fail_threshold then
        state.healthy = false
    end
    -- 仅在连接级失败或已达失联阈值时重连集群通道，避免单次 ping 超时震断健康的集群链路。
    if rpc_code == base_error.call_fail or state.fail_count >= self.fail_threshold then
        self:_schedule_reconnect(game_node)
    end
end

function Gate:_on_liveness_tick()
    if self.closing or not self.topology then
        return
    end
    local service = self
    for _, game_node in ipairs(self.topology.game_nodes) do
        skynet.fork(function()
            service:_probe_game_node(game_node)
        end)
    end
end

---集群下行投递命令：校验 gate_boot；`authing` 态有上限暂存，`online` 态直接写出并在写失败时断开会话。
---@param _ base.CommandContext
---@param gate_boot string
---@param batch { session_id: integer, frame: string }[]
---@return boolean
function Gate:deliver(_, gate_boot, batch)
    if self.closing or gate_boot ~= self.boot_id or type(batch) ~= "table" then
        return false
    end
    for i = 1, #batch do
        local item = batch[i]
        if type(item) == "table" and item.session_id ~= nil and type(item.frame) == "string" then
            local session = self.sessions_by_id[item.session_id]
            if session and session:can_deliver() then
                if session.state == "authing" then
                    if not session:enqueue_pending_deliver(item.frame, MAX_AUTHING_DELIVER_BYTES) then
                        log.warn(
                            "ws_gate",
                            "deliver",
                            "authing 下行暂存队列超上限，丢弃后续帧 session_id=%d bytes=%d",
                            session.session_id,
                            session.pending_deliver_bytes
                        )
                    end
                elseif not self:_send_frame(session.fd, item.frame) then
                    self:_close_on_write_error(session)
                end
            end
        end
    end
    return true
end

---集群踢人命令：校验 gate_boot，写出可选 KickPush 帧后立即非阻塞断连并清理。
---@param _ base.CommandContext
---@param gate_boot string
---@param session_id integer
---@param frame string?
---@param reason_name string|integer?
---@return boolean
function Gate:kick(_, gate_boot, session_id, frame, reason_name)
    if gate_boot ~= self.boot_id then
        return false
    end
    local session = self.sessions_by_id[session_id]
    if not session or session.closed then
        return false
    end
    local label = self:_record_kick(reason_name)
    local fd = session.fd
    if type(frame) == "string" and #frame > 0 then
        self:_send_frame(fd, frame)
    end
    self:_cleanup_session(fd, session, false)
    self:_close_socket_async(fd, 1000, label)
    return true
end

---O(1) 非让出指标钩子，供 `.main` 并行聚合。
---@param service_label string?
---@return helper.MetricFamily[]
function Gate:metrics(service_label)
    local reg = Metrics:new(service_label and { service = service_label } or nil)
    reg:define("gate_connections_active", "gauge", "Current number of active WebSocket connections on gate")
    reg:define("gate_frames_in_total", "counter", "Total inbound WebSocket frames received by gate")
    reg:define("gate_frames_out_total", "counter", "Total outbound WebSocket frames sent by gate")
    reg:define("gate_kicks_total", "counter", "Total WebSocket connections kicked by gate")
    reg:define("gate_errors_total", "counter", "Total protocol and auth error frames sent by gate")

    reg:set("gate_connections_active", nil, self.active_count)
    reg:inc("gate_frames_in_total", nil, self.frames_in_total)
    reg:inc("gate_frames_out_total", nil, self.frames_out_total)
    for reason_name, count in pairs(self.kicks_total) do
        reg:inc("gate_kicks_total", { reason = reason_name }, count)
    end
    for code_name, count in pairs(self.errors_total) do
        reg:inc("gate_errors_total", { code = code_name }, count)
    end
    return reg:export()
end

function Gate:init()
    local config = require("etc.cfg")
    protobuf.attach()
    protocol.attach()
    game_error.attach()

    local ws = config.gate.ws
    local liveness = config.gate.liveness
    self.config = config
    self.node_name = config.node.name
    self.gate_service = GATE_CLUSTER_SERVICE
    self.boot_id = crypto.random_hex(16)
    self.ws_path = ws.path
    self.trust_proxy = ws.trust_proxy == true
    self.max_connections = ws.max_connections
    self.max_connections_per_ip = ws.max_connections_per_ip or 0
    self.max_frame_bytes = ws.max_frame_bytes
    self.login_timeout_sec = ws.login_timeout_sec
    self.idle_timeout_sec = ws.idle_timeout_sec
    self.rate_capacity = ws.rate_capacity
    self.rate_per_sec = ws.rate_per_sec
    self.max_violations = ws.max_violations
    self.ping_interval_sec = liveness.ping_interval_sec
    self.fail_threshold = liveness.fail_threshold
    self.topology = config.topology
    self.topology_hash = route.topology_hash(config.topology)

    self.game_liveness = {}
    for _, game_node in ipairs(config.topology.game_nodes) do
        self.game_liveness[game_node] = {
            healthy = true,
            topology_mismatch = false,
            game_boot = nil,
            fail_count = 0,
            probing = false,
        }
    end

    cluster.register(self.gate_service)

    if self.closing then
        error("ws_gate 启动期间已关闭")
    end
    local listen_id = assert(socket.listen(ws.host, ws.port), "gate WebSocket 监听失败")
    if self.closing then
        self:_close_unstarted_fd(listen_id)
        error("ws_gate 启动期间已关闭")
    end
    local service = self
    local started_id, start_err = socket.start(listen_id, function(fd, addr)
        service:_on_tcp_accept(fd, addr)
    end)
    if not started_id then
        self:_close_unstarted_fd(listen_id)
        error("gate WebSocket 启动监听失败: " .. tostring(start_err))
    end
    if self.closing then
        pcall(socket.close, listen_id)
        error("ws_gate 启动期间已关闭")
    end
    self.listen_id = listen_id

    self.timer = Timer:new({ log_tag = "ws_gate" })
    self.scan_timer_id = self.timer:every(1, self, "_on_timeout_scan")
    self.liveness_timer_id = self.timer:every(self.ping_interval_sec, self, "_on_liveness_tick")
    -- 启动后立即安排一次异步首探，消除首个 ping_interval_sec 期间的冷启动探活盲窗。
    if type(skynet.timeout) == "function" then
        skynet.timeout(0, function()
            if not service.closing then
                service:_on_liveness_tick()
            end
        end)
    end

    log.info(
        "ws_gate",
        "init",
        "WebSocket 已监听 ws://%s:%d%s node=%s boot_id=%s",
        ws.host,
        ws.port,
        ws.path,
        self.node_name,
        self.boot_id
    )
end

---@return boolean
function Gate:close()
    if self.closing then
        return true
    end
    self.closing = true
    if self.timer then
        self.timer:close()
        self.timer = nil
    end
    self.scan_timer_id = nil
    self.liveness_timer_id = nil

    if self.listen_id ~= nil then
        local listen_id = self.listen_id
        self.listen_id = nil
        pcall(socket.close, listen_id)
    end

    for fd in pairs(self.pending_fds) do
        self.pending_fds[fd] = nil
        if self.pending_count > 0 then
            self.pending_count = self.pending_count - 1
        end
        self:_close_unstarted_fd(fd)
    end

    local active = {}
    for _, session in pairs(self.sessions_by_id) do
        active[#active + 1] = session
    end
    for i = 1, #active do
        self:_kick_local(active[i], game_error.KICK_GATE_SHUTDOWN, false, "gate shutdown", true, false)
    end
    return true
end

return Gate
