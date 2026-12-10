local skynet = require("skynet")
local cluster = require("skynet.cluster")
local queue = require("skynet.queue")
local class = require("class")
local base_error = require("base_error")
local rpc = require("rpc")
local log = require("log")
local protobuf = require("helper.protobuf")
local codec = require("game.codec")

---@class game.PlayerLock
---@field run fun(fn: fun(): ...): ...
---@field refs integer

---@class game.Service
---@field new fun(self: game.Service): game.Service
---@field player_locks table<string, game.PlayerLock> 按 player_id 串行化的引用计数锁表
local Game = class()

Game.commands = {
    handle = true,
}

Game.HANDLERS = {}

function Game:ctor()
    self.player_locks = {}
end

function Game:init()
    protobuf.attach()
    cluster.register("game")
    log.info("game", "init", "游戏逻辑服务已注册 @game")
end

---@param player_id string
---@param fn fun(): ...
---@return ...
function Game:_with_player_lock(player_id, fn)
    local entry = self.player_locks[player_id]
    if not entry then
        entry = { run = queue(), refs = 0 }
        self.player_locks[player_id] = entry
    end
    entry.refs = entry.refs + 1
    local release <close> = setmetatable({}, {
        __close = function()
            entry.refs = entry.refs - 1
            if entry.refs == 0 and self.player_locks[player_id] == entry then
                self.player_locks[player_id] = nil
            end
        end,
    })
    local _ = release
    return entry.run(fn)
end

---@param payload string
---@return string? res_cmd
---@return string? res_payload
---@return integer? err_code
---@return string? err_msg
function Game.HANDLERS:PingReq(payload)
    local req = codec.decode_message("PingReq", payload)
    local res_payload = codec.encode_message("PingRes", {
        client_time = req.client_time or 0,
        server_time = math.floor(skynet.time() * 1000),
    })
    return "PingRes", res_payload
end

---@param payload string
---@return string? res_cmd
---@return string? res_payload
---@return integer? err_code
---@return string? err_msg
function Game.HANDLERS:EchoReq(payload)
    local req = codec.decode_message("EchoReq", payload)
    local player_id = req.player_id
    if type(player_id) ~= "string" or player_id == "" then
        return nil, nil, 400, "player_id 不能为空"
    end
    local message = req.message or ""
    return self:_with_player_lock(player_id, function()
        local find_code, doc = rpc.call(".database", "find_one", "players", { player_id = player_id })
        if find_code ~= base_error.succ then
            return nil, nil, 500, "读取玩家存档失败"
        end
        local count = ((type(doc) == "table" and doc.echo_count) or 0) + 1
        local save_code = rpc.call_no_timeout(".database", "store_fields", "players", { player_id = player_id }, {
            player_id = player_id,
            echo_count = count,
            last_message = message,
        })
        if save_code ~= base_error.succ then
            return nil, nil, 500, "保存玩家存档失败"
        end
        return "EchoRes", codec.encode_message("EchoRes", {
            player_id = player_id,
            message = message,
            count = count,
        })
    end)
end

---@param _ base.CommandContext
---@param cmd string
---@param payload string
---@return string? res_cmd
---@return string? res_payload
---@return integer? err_code
---@return string? err_msg
function Game:handle(_, cmd, payload)
    local handler = Game.HANDLERS[cmd]
    if not handler then
        return nil, nil, 404, "unknown command: " .. tostring(cmd)
    end
    local ok, res_cmd, res_payload, err_code, err_msg = pcall(handler, self, payload or "")
    if not ok then
        log.failure("game", "handle cmd=" .. tostring(cmd), res_cmd)
        return nil, nil, 500, "internal error"
    end
    return res_cmd, res_payload, err_code, err_msg
end

return Game
