local skynet = require("skynet")
local socket = require("skynet.socket")
local websocket = require("http.websocket")
local cluster = require("skynet.cluster")
local class = require("class")
local base_error = require("base_error")
local rpc = require("rpc")
local log = require("log")
local protobuf = require("helper.protobuf")
local nodes = require("network.nodes")
local codec = require("game.codec")

---@class ws_gate.Service
---@field new fun(self: ws_gate.Service): ws_gate.Service
---@field listen_id integer? WebSocket 监听句柄
---@field ws_path string? 允许的 WebSocket 路径
---@field connections table<integer, boolean> 当前在线 WebSocket 连接表
---@field game_proxy integer? 缓存的 game 逻辑服集群代理
---@field closing boolean 是否正在关服
local Gate = class()

Gate.commands = {}

function Gate:ctor()
    self.listen_id = nil
    self.ws_path = nil
    self.connections = {}
    self.game_proxy = nil
    self.closing = false
end

---@return integer
function Gate:_game_proxy()
    if not self.game_proxy then
        self.game_proxy = assert(cluster.proxy("game", "@game"), "无法创建 game 节点集群代理")
    end
    return self.game_proxy
end

---@param raw string
---@return string
function Gate:_dispatch_frame(raw)
    local ok_env, env = pcall(codec.decode_envelope, raw)
    if not ok_env then
        log.failure("ws_gate", "decode_envelope", env)
        return codec.encode_error(0, "", 400, "invalid envelope")
    end
    local seq = env.seq or 0
    local cmd = env.cmd or ""
    local ok_proxy, proxy = pcall(self._game_proxy, self)
    if not ok_proxy then
        log.failure("ws_gate", "game_proxy", proxy)
        return codec.encode_error(seq, cmd, 503, "game node unavailable")
    end
    local code, res_cmd, res_payload, err_code, err_msg = rpc.call(proxy, "handle", cmd, env.payload or "")
    if code ~= base_error.succ then
        log.failure("ws_gate", "forward cmd=" .. cmd, "code=" .. tostring(code))
        self.game_proxy = nil
        nodes.reconnect("game")
        return codec.encode_error(seq, cmd, 503, "game service call failed")
    end
    if not res_cmd then
        return codec.encode_error(seq, cmd, err_code or 400, err_msg or "request rejected")
    end
    return codec.encode_envelope({
        seq = seq,
        cmd = res_cmd,
        payload = res_payload or "",
        code = 0,
        error = "",
    })
end

---@param id integer
---@param raw string
function Gate:_on_message(id, raw)
    if self.closing then
        return
    end
    local reply = self:_dispatch_frame(raw)
    if self.connections[id] then
        local ok, err = pcall(websocket.write, id, reply, "binary")
        if not ok then
            log.failure("ws_gate", "ws_write id=" .. tostring(id), err)
        end
    end
end

---@param id integer
---@param addr string
function Gate:_accept(id, addr)
    if self.closing then
        socket.close(id)
        return
    end
    local service = self
    local handle = {
        connect = function(fd)
            service.connections[fd] = true
        end,
        handshake = function(_, _, url)
            local path = url:match("^([^?]+)") or url
            if path ~= service.ws_path then
                error("unsupported websocket path: " .. tostring(path))
            end
        end,
        message = function(fd, msg)
            skynet.fork(function()
                service:_on_message(fd, msg)
            end)
        end,
        close = function(fd)
            service.connections[fd] = nil
        end,
        error = function(fd, err)
            service.connections[fd] = nil
            log.failure("ws_gate", "ws_error id=" .. tostring(fd) .. " addr=" .. tostring(addr), err)
        end,
    }
    local ok, err = websocket.accept(id, handle, "ws", addr)
    self.connections[id] = nil
    if not ok and not self.closing then
        log.failure("ws_gate", "ws_accept addr=" .. tostring(addr), err)
    end
end

function Gate:init()
    local config = require("etc.cfg")
    protobuf.attach()
    local ws = config.gate.ws
    self.ws_path = ws.path
    self.listen_id = assert(socket.listen(ws.host, ws.port), "gate WebSocket 监听失败")
    local service = self
    socket.start(self.listen_id, function(id, addr)
        skynet.fork(function()
            service:_accept(id, addr)
        end)
    end)
    log.info("ws_gate", "init", "WebSocket 已监听 ws://%s:%d%s", ws.host, ws.port, ws.path)
end

function Gate:close()
    self.closing = true
    if self.listen_id then
        socket.close(self.listen_id)
        self.listen_id = nil
    end
    for id in pairs(self.connections) do
        self.connections[id] = nil
        pcall(websocket.close, id, 1001, "server shutdown")
    end
    return true
end

return Gate
