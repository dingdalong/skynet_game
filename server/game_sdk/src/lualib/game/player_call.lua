local base_error = require("base_error")
local game_error = require("game.error")
local route = require("game.route")

local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.player_call"]

---@class game.PlayerCallState
---@field active_players table<thread, string>
---@field reconnecting_nodes table<string, boolean>
local state = (type(existing) == "table" and type(existing._state) == "table") and existing._state
    or {
        active_players = setmetatable({}, { __mode = "k" }),
        reconnecting_nodes = {},
    }
if type(state.reconnecting_nodes) ~= "table" then
    state.reconnecting_nodes = {}
end

local RECONNECT_GUARD_MT = {
    __close = function(guard)
        state.reconnecting_nodes[guard.node_name] = nil
    end,
}

---@param node_name string
---@param rpc table
local function schedule_remote_reconnect(node_name, rpc)
    if state.reconnecting_nodes[node_name] then
        return
    end
    local skynet = package.loaded["skynet"]
    if type(skynet) ~= "table" or type(skynet.fork) ~= "function" then
        if type(rpc.invalidate) == "function" then
            pcall(rpc.invalidate, node_name)
        end
        return
    end
    state.reconnecting_nodes[node_name] = true
    skynet.fork(function()
        local _guard <close> = setmetatable({ node_name = node_name }, RECONNECT_GUARD_MT)
        local _ = _guard
        if type(rpc.invalidate) == "function" then
            pcall(rpc.invalidate, node_name)
        end
        local ok_nodes, nodes = pcall(require, "network.nodes")
        if ok_nodes and type(nodes) == "table" and type(nodes.reconnect) == "function" then
            pcall(nodes.reconnect, node_name)
        end
    end)
end

---@class game.PlayerCallOptions
---@field topology game.TopologyConfig?
---@field local_node string?
---@field rpc table?
---@field timeout_ticks integer?

---@class game.PlayerCall
---@field _state game.PlayerCallState
local PlayerCall = {
    _state = state,
}

---@param opts game.PlayerCallOptions?
---@return game.TopologyConfig? topology
---@return string? local_node
---@return table rpc
local function resolve_context(opts)
    local topology = opts and opts.topology or nil
    local local_node = opts and opts.local_node or nil
    if topology == nil or local_node == nil then
        local cfg = require("etc.cfg")
        if topology == nil then
            topology = cfg and cfg.topology or nil
        end
        if local_node == nil then
            local_node = cfg and cfg.node and cfg.node.name or nil
        end
    end
    local rpc = (opts and opts.rpc) or require("network.rpc")
    return topology, local_node, rpc
end

---@param player_id string
---@param opts game.PlayerCallOptions?
---@return network.RpcAddress target
---@return table rpc
local function resolve_target(player_id, opts)
    local topology, local_node, rpc = resolve_context(opts)
    local target_node, _, agent_idx = route.locate(player_id, topology)
    if local_node ~= nil and target_node == local_node then
        return ".agent_" .. agent_idx, rpc
    end
    return {
        node = target_node,
        service = "@agent_" .. agent_idx,
    }, rpc
end

---@param module_name any
---@param cmd_name any
local function assert_cmd_args(module_name, cmd_name)
    assert(type(module_name) == "string" and module_name ~= "", "module_name 必须是非空字符串")
    assert(type(cmd_name) == "string" and cmd_name ~= "", "cmd_name 必须是非空字符串")
end

---标记当前协程正在执行的玩家 ID，用于阻断同玩家同步重入死锁。
---@param player_id string
---@return string? previous
function PlayerCall.set_current_player(player_id)
    assert(type(player_id) == "string" and player_id ~= "", "player_id 必须是非空字符串")
    local co = coroutine.running()
    local prev = state.active_players[co]
    state.active_players[co] = player_id
    return prev
end

---清除（或恢复为先前值）当前协程绑定的玩家 ID。
---@param prev string?
function PlayerCall.clear_current_player(prev)
    local co = coroutine.running()
    state.active_players[co] = prev
end

---查询当前协程绑定的玩家 ID。
---@return string?
function PlayerCall.get_current_player()
    return state.active_players[coroutine.running()]
end

---同步调用目标玩家的模块命令；若在玩家协程内同步调用自身将立即报错阻断死锁。
---@param player_id string
---@param module_name string
---@param cmd_name string
---@param args any?
---@param opts game.PlayerCallOptions?
---@return integer ok_code
---@return any result_or_err
function PlayerCall.call(player_id, module_name, cmd_name, args, opts)
    assert(type(player_id) == "string" and player_id ~= "", "player_id 必须是非空字符串")
    assert_cmd_args(module_name, cmd_name)

    local current = state.active_players[coroutine.running()]
    if current ~= nil and current == player_id then
        error("禁止在玩家协程内对自身发起同步 player_call: " .. player_id)
    end

    local target, rpc = resolve_target(player_id, opts)
    local rpc_code, resp
    if opts and opts.timeout_ticks ~= nil then
        rpc_code, resp = rpc.call_timeout(target, opts.timeout_ticks, "player_cmd", player_id, module_name, cmd_name,
            args)
    else
        rpc_code, resp = rpc.call(target, "player_cmd", player_id, module_name, cmd_name, args)
    end

    if rpc_code == base_error.timeout then
        return game_error.SERVER_BUSY, "player_call timeout"
    end
    if rpc_code ~= base_error.succ then
        if rpc_code == base_error.call_fail and type(target) == "table" and type(target.node) == "string" then
            schedule_remote_reconnect(target.node, rpc)
        end
        return game_error.INTERNAL_ERROR, "player_call rpc failed"
    end
    if type(resp) ~= "table" then
        return game_error.INTERNAL_ERROR, "invalid player_cmd response"
    end
    if resp.ok == true then
        return game_error.OK, resp.result
    end
    local err_code = (type(resp.code) == "number" and resp.code ~= 0) and resp.code or game_error.INTERNAL_ERROR
    return err_code, resp.error or ""
end

---非阻塞异步发送目标玩家模块命令（可在玩家处理器内安全调用，包括发给自己）。
---@param player_id string
---@param module_name string
---@param cmd_name string
---@param args any?
---@param opts game.PlayerCallOptions?
---@return base_error
function PlayerCall.send(player_id, module_name, cmd_name, args, opts)
    assert(type(player_id) == "string" and player_id ~= "", "player_id 必须是非空字符串")
    assert_cmd_args(module_name, cmd_name)
    local target, rpc = resolve_target(player_id, opts)
    return rpc.send(target, "player_cmd", player_id, module_name, cmd_name, args)
end

return PlayerCall
