local skynet = require("skynet")
local websocket = require("http.websocket")
local class = require("class")
local protocol = require("game.protocol")

local DEFAULT_TIMEOUT_TICKS = 500
local DEFAULT_CLIENT_VERSION = "1.0.0"
local UINT32_MAX = 0xFFFFFFFF

---@class testkit.GameClientOptions
---@field url string? 默认 WebSocket 地址（例如 `"ws://127.0.0.1:19100/ws"`）
---@field timeout_ticks integer? 默认请求与等待超时（tick，10ms，默认 500）
---@field client_version string? 默认登录客户端版本号
---@field client_info table? 默认客户端设备信息

---@class testkit.GameClientPush
---@field name string? 推送短消息名（如 `"NoticePush"` / `"KickPush"`）
---@field id integer 协议消息 ID
---@field sid integer 服务端下行序列号
---@field code integer 响应码
---@field frame game.Frame 原始解码帧
---@field body table? 解码后的推送消息体

---@class testkit.GameClientPending
---@field token table
---@field done boolean
---@field frame game.Frame?
---@field err string?

---@class testkit.GameClientPushWaiter
---@field token table
---@field expected_name string?
---@field done boolean
---@field push testkit.GameClientPush?
---@field err string?

---@class testkit.GameClientCloseWaiter
---@field token table
---@field done boolean

---@class testkit.GameClient
---@field new fun(self: testkit.GameClient, opts?: testkit.GameClientOptions): testkit.GameClient
---@field url string? WebSocket 连接地址
---@field timeout_ticks integer 默认超时（tick）
---@field client_version string 默认客户端版本
---@field client_info table? 默认客户端信息
---@field ws integer? 当前活跃 WebSocket 句柄
---@field closed boolean 当前连接是否已关闭
---@field close_reason string? 关闭原因
---@field next_seq integer 客户端自增请求序号
---@field last_sid integer 连续处理成功的最大服务端下行 `sid`
---@field online boolean 当前连接是否已登录/重连成功进入在线态
---@field sid_gap_detected boolean 是否检测到下行 `sid` 跳号或尾帧缺失
---@field player_id string? 最近登录/重连成功的玩家 ID
---@field resume_token string? 最近登录/重连获得的重连令牌
---@field pending table<integer, testkit.GameClientPending> 按 `seq` 索引的在途请求等待者
---@field pushes testkit.GameClientPush[] 未消费推送 FIFO 队列
---@field push_waiters testkit.GameClientPushWaiter[] 推送等待者队列
---@field close_waiters testkit.GameClientCloseWaiter[] 断连等待者队列
---@field mask_seed integer 客户端 WS 帧掩码生成器状态
local GameClient = class()

---@param opts testkit.GameClientOptions?
function GameClient:ctor(opts)
    assert(opts == nil or type(opts) == "table", "GameClient opts 必须是 table 或 nil")
    self.url = opts and opts.url or nil
    self.timeout_ticks = (opts and opts.timeout_ticks) or DEFAULT_TIMEOUT_TICKS
    self.client_version = (opts and opts.client_version) or DEFAULT_CLIENT_VERSION
    self.client_info = opts and opts.client_info or nil
    self.ws = nil
    self.closed = true
    self.close_reason = nil
    self.next_seq = 0
    self.last_sid = 0
    self.online = false
    self.sid_gap_detected = false
    self.arrival_seq = 0
    self.player_id = nil
    self.resume_token = nil
    self.pending = {}
    self.pushes = {}
    self.push_waiters = {}
    self.close_waiters = {}
    self.mask_seed = 0x13572468
end

---@return integer
function GameClient:_next_mask()
    local next_val = (self.mask_seed * 1664525 + 1013904223) & 0xffffffff
    if next_val == 0 then
        next_val = 0x12345678
    end
    self.mask_seed = next_val
    return next_val
end

---@param list table[]
---@param item table
local function remove_waiter(list, item)
    for i = 1, #list do
        if list[i] == item then
            table.remove(list, i)
            return
        end
    end
end

---@param reason string
function GameClient:_wake_all_waiters(reason)
    local pending = self.pending
    self.pending = {}
    for _, waiter in pairs(pending) do
        if not waiter.done then
            waiter.done = true
            waiter.err = reason
            skynet.wakeup(waiter.token)
        end
    end

    local push_waiters = self.push_waiters
    self.push_waiters = {}
    for i = 1, #push_waiters do
        local waiter = push_waiters[i]
        if not waiter.done then
            waiter.done = true
            waiter.err = reason
            skynet.wakeup(waiter.token)
        end
    end

    local close_waiters = self.close_waiters
    self.close_waiters = {}
    for i = 1, #close_waiters do
        local waiter = close_waiters[i]
        if not waiter.done then
            waiter.done = true
            skynet.wakeup(waiter.token)
        end
    end
end

---@param ws integer
---@param reason string
function GameClient:_on_eof(ws, reason)
    if self.ws ~= nil and self.ws ~= ws then
        return
    end
    self.ws = nil
    self.closed = true
    self.online = false
    self.close_reason = reason
    self:_wake_all_waiters(reason)
end

---@param raw string
function GameClient:_on_frame(raw)
    local frame = protocol.decode_frame(raw)
    if type(frame) ~= "table" then
        return
    end
    self.arrival_seq = self.arrival_seq + 1
    frame.arrival_seq = self.arrival_seq
    local sid = frame.sid or 0
    if sid > 0 then
        local expected_sid = (self.last_sid == UINT32_MAX) and 1 or (self.last_sid + 1)
        if sid == expected_sid then
            self.last_sid = sid
        elseif sid <= self.last_sid and not (self.last_sid == UINT32_MAX and sid == 1) then
            -- 已处理过的重复帧，幂等忽略。
            return
        else
            -- 检测到中间缺帧：停止应用后续帧且不推进 last_sid，由调用方重连补帧。
            self.sid_gap_detected = true
            return
        end
    elseif self.online and (frame.code or 0) == 0 and (frame.id or 0) ~= 0 then
        local ctrl_name = protocol.name_of(frame.id)
        if ctrl_name == "PingRes" then
            local ok_ping, ping_body = pcall(protocol.decode_payload, "PingRes", frame.payload or "")
            if
                ok_ping
                and type(ping_body) == "table"
                and type(ping_body.head_sid) == "number"
                and ping_body.head_sid > 0
                and ping_body.head_sid ~= self.last_sid
            then
                self.sid_gap_detected = true
            end
        end
    end

    local seq = frame.seq or 0
    if seq > 0 then
        local waiter = self.pending[seq]
        if waiter and not waiter.done then
            self.pending[seq] = nil
            waiter.done = true
            waiter.frame = frame
            skynet.wakeup(waiter.token)
        end
        return
    end

    local msg_id = frame.id or 0
    local msg_name = msg_id ~= 0 and protocol.name_of(msg_id) or nil
    local body = nil
    if msg_name ~= nil and (frame.code or 0) == 0 then
        local ok_dec, decoded = pcall(protocol.decode_payload, msg_name, frame.payload or "")
        if ok_dec then
            body = decoded
        end
    end

    ---@type testkit.GameClientPush
    local push = {
        name = msg_name,
        id = msg_id,
        sid = sid,
        arrival_seq = frame.arrival_seq,
        code = frame.code or 0,
        frame = frame,
        body = body,
    }

    for i = 1, #self.push_waiters do
        local waiter = self.push_waiters[i]
        if not waiter.done and (waiter.expected_name == nil or waiter.expected_name == msg_name) then
            table.remove(self.push_waiters, i)
            waiter.done = true
            waiter.push = push
            skynet.wakeup(waiter.token)
            return
        end
    end

    self.pushes[#self.pushes + 1] = push
end

---@param ws integer
function GameClient:_read_loop(ws)
    while not self.closed and self.ws == ws do
        local ok, data = pcall(websocket.read, ws)
        if not ok then
            self:_on_eof(ws, tostring(data))
            return
        end
        if data == false then
            self:_on_eof(ws, "remote_closed")
            return
        end
        if type(data) == "string" then
            self:_on_frame(data)
        end
    end
end

---建立 WebSocket 连接并启动后台读循环（保留 `player_id`/`resume_token`/`last_sid` 便于重连）。
---@param url string?
---@param timeout_ticks integer?
---@return testkit.GameClient
function GameClient:connect(url, timeout_ticks)
    if not self.closed or self.ws ~= nil then
        self:close()
    end
    local target_url = url or self.url
    assert(type(target_url) == "string" and target_url ~= "", "缺少 WebSocket 连接地址")
    self.url = target_url

    local ws = assert(websocket.connect(target_url, nil, timeout_ticks or self.timeout_ticks))
    self.ws = ws
    self.closed = false
    self.close_reason = nil
    self.pending = {}
    self.pushes = {}
    self.push_waiters = {}
    self.close_waiters = {}

    local client = self
    skynet.fork(function()
        client:_read_loop(ws)
    end)
    return self
end

---发送请求并等待匹配的 `seq` 响应（协程安全，支持并发在途请求与超时）。
---网络或超时失败返回 `nil, err`；收到服务端帧返回 `frame, decoded_body`（错误码非 0 时 `decoded_body` 为 `nil`）。
---@param req_name string
---@param body table?
---@param timeout_ticks integer?
---@return game.Frame? frame
---@return table|string|nil body_or_err
function GameClient:request(req_name, body, timeout_ticks)
    if self.closed or self.ws == nil then
        return nil, self.close_reason or "closed"
    end
    local seq = self.next_seq + 1
    self.next_seq = seq
    local frame_bytes = protocol.encode_request(req_name, body or {}, seq)

    ---@type testkit.GameClientPending
    local waiter = {
        token = {},
        done = false,
        frame = nil,
        err = nil,
    }
    self.pending[seq] = waiter

    local ws = self.ws
    local ok_write, write_err = pcall(websocket.write, ws, frame_bytes, "binary", self:_next_mask())
    if not ok_write then
        if self.pending[seq] == waiter then
            self.pending[seq] = nil
        end
        return nil, tostring(write_err)
    end

    if not waiter.done then
        skynet.sleep(timeout_ticks or self.timeout_ticks, waiter.token)
    end
    if self.pending[seq] == waiter then
        self.pending[seq] = nil
    end

    if not waiter.done then
        return nil, "timeout"
    end
    if waiter.err ~= nil then
        return nil, waiter.err
    end

    local frame = assert(waiter.frame)
    if (frame.code or 0) == 0 and frame.id ~= nil and frame.id ~= 0 then
        local res_name = protocol.name_of(frame.id)
        if res_name ~= nil then
            return frame, protocol.decode_payload(res_name, frame.payload or "")
        end
    end
    return frame, nil
end

---发送 `LoginReq` 鉴权登录；成功时自动记录 `player_id` 与 `resume_token`（需随后发送 `ready()` 进入在线态）。
---@param token string
---@param opts { client_version?: string, client_info?: table, timeout_ticks?: integer }?
---@return game.Frame? frame
---@return table|string|nil res_or_err
function GameClient:login(token, opts)
    assert(type(token) == "string", "login token 必须是 string")
    self.last_sid = 0
    self.online = false
    self.sid_gap_detected = false
    local frame, res = self:request("LoginReq", {
        token = token,
        client_version = (opts and opts.client_version) or self.client_version,
        client_info = (opts and opts.client_info) or self.client_info,
    }, opts and opts.timeout_ticks)
    if frame ~= nil and (frame.code or 0) == 0 and type(res) == "table" then
        self.player_id = res.player_id
        self.resume_token = res.resume_token
    end
    return frame, res
end

---发送 `ReadyReq` 宣告客户端初始化完成并请求全量同步；成功时切入在线态。
---@param opts { timeout_ticks?: integer }?
---@return game.Frame? frame
---@return table|string|nil res_or_err
function GameClient:ready(opts)
    local frame, res = self:request("ReadyReq", {}, opts and opts.timeout_ticks)
    if frame ~= nil and (frame.code or 0) == 0 and type(res) == "table" then
        self.online = true
    end
    return frame, res
end

---发送 `ReconnectReq` 断线重连（默认携带已记录的 `player_id`/`resume_token`/`last_sid`）。
---@param opts { player_id?: string, resume_token?: string, last_sid?: integer, timeout_ticks?: integer }?
---@return game.Frame? frame
---@return table|string|nil res_or_err
function GameClient:reconnect(opts)
    local player_id = (opts and opts.player_id) or self.player_id
    local resume_token = (opts and opts.resume_token) or self.resume_token
    local last_sid = (opts and opts.last_sid ~= nil) and opts.last_sid or self.last_sid
    assert(type(player_id) == "string" and player_id ~= "", "reconnect 缺少 player_id")
    assert(type(resume_token) == "string" and resume_token ~= "", "reconnect 缺少 resume_token")

    self.online = false
    self.sid_gap_detected = false
    local frame, res = self:request("ReconnectReq", {
        player_id = player_id,
        resume_token = resume_token,
        last_sid = last_sid,
    }, opts and opts.timeout_ticks)
    if frame ~= nil and (frame.code or 0) == 0 and type(res) == "table" then
        self.player_id = res.player_id
        self.resume_token = res.resume_token
        self.online = true
    end
    return frame, res
end

---等待一条推送（优先消费已缓冲的推送，即使连接随后已关闭也可取出先到达的 `KickPush` 等帧）。
---@param expected_name string? 指定等待的推送短名（`nil` 表示任意下一条推送）
---@param timeout_ticks integer?
---@return testkit.GameClientPush? push
---@return string? err
function GameClient:wait_push(expected_name, timeout_ticks)
    for i = 1, #self.pushes do
        local item = self.pushes[i]
        if expected_name == nil or item.name == expected_name then
            table.remove(self.pushes, i)
            return item, nil
        end
    end

    if self.closed then
        return nil, self.close_reason or "closed"
    end

    ---@type testkit.GameClientPushWaiter
    local waiter = {
        token = {},
        expected_name = expected_name,
        done = false,
        push = nil,
        err = nil,
    }
    self.push_waiters[#self.push_waiters + 1] = waiter
    skynet.sleep(timeout_ticks or self.timeout_ticks, waiter.token)
    remove_waiter(self.push_waiters, waiter)

    if waiter.push ~= nil then
        return waiter.push, nil
    end
    return nil, waiter.err or "timeout"
end

---等待底层 WebSocket 连接关闭。
---@param timeout_ticks integer?
---@return boolean closed
function GameClient:wait_close(timeout_ticks)
    if self.closed then
        return true
    end
    ---@type testkit.GameClientCloseWaiter
    local waiter = {
        token = {},
        done = false,
    }
    self.close_waiters[#self.close_waiters + 1] = waiter
    skynet.sleep(timeout_ticks or self.timeout_ticks, waiter.token)
    remove_waiter(self.close_waiters, waiter)
    return self.closed
end

---@return boolean
function GameClient:is_closed()
    return self.closed
end

---主动关闭当前 WebSocket 连接（幂等）。
---@param code integer?
---@param reason string?
function GameClient:close(code, reason)
    local ws = self.ws
    self.ws = nil
    self.online = false
    if not self.closed then
        self.closed = true
        self.close_reason = reason or "client_close"
        self:_wake_all_waiters(self.close_reason)
    end
    if ws ~= nil then
        pcall(websocket.close, ws, code or 1000, reason or "bye")
    end
end

return GameClient
