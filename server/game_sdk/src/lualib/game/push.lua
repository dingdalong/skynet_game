local base_error = require("base_error")
local protocol = require("game.protocol")
local game_error = require("game.error")
local route = require("game.route")

---@class game.PushOptions
---@field topology game.TopologyConfig?
---@field local_node string?
---@field rpc table?

---@class game.Push
local Push = {}

---@param opts game.PushOptions?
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

---@param target_node string
---@param agent_idx integer
---@param local_node string?
---@return network.RpcAddress
local function resolve_agent_target(target_node, agent_idx, local_node)
    if local_node ~= nil and target_node == local_node then
        return ".agent_" .. agent_idx
    end
    return {
        node = target_node,
        service = "@agent_" .. agent_idx,
    }
end

---@param msg_name string
---@param body table?
---@return integer msg_id
---@return string payload
local function encode_push_once(msg_name, body)
    assert(protocol.is_push(msg_name), "game.push 只能发送 *Push 协议消息: " .. tostring(msg_name))
    local msg_id = assert(protocol.id_of(msg_name))
    local payload = protocol.encode_payload(msg_name, body or {})
    return msg_id, payload
end

---向单个玩家路由并异步推送消息。
---@param player_id string
---@param msg_name string
---@param body table?
---@param opts game.PushOptions?
---@return base_error
function Push.to_player(player_id, msg_name, body, opts)
    local msg_id, payload = encode_push_once(msg_name, body)
    local topology, local_node, rpc = resolve_context(opts)
    local target_node, _, agent_idx = route.locate(player_id, topology)
    local target = resolve_agent_target(target_node, agent_idx, local_node)
    return rpc.send(target, "push", player_id, msg_id, payload)
end

---向一组玩家推送同一条消息：只编码一次，按目标 `(node, agent)` 分组批量发送 `push_many`。
---@param player_ids string[]
---@param msg_name string
---@param body table?
---@param opts game.PushOptions?
---@return base_error
function Push.to_players(player_ids, msg_name, body, opts)
    assert(type(player_ids) == "table", "player_ids 必须是数组")
    local msg_id, payload = encode_push_once(msg_name, body)
    if #player_ids == 0 then
        return base_error.succ
    end

    local topology, local_node, rpc = resolve_context(opts)
    ---@type { target: network.RpcAddress, ids: string[] }[]
    local groups = {}
    local group_by_key = {}
    local seen_players = {}

    for index = 1, #player_ids do
        local pid = player_ids[index]
        assert(type(pid) == "string" and pid ~= "", "player_ids 元素必须是非空字符串")
        if not seen_players[pid] then
            seen_players[pid] = true
            local target_node, _, agent_idx = route.locate(pid, topology)
            local key = target_node .. "\0" .. tostring(agent_idx)
            local group = group_by_key[key]
            if not group then
                group = {
                    target = resolve_agent_target(target_node, agent_idx, local_node),
                    ids = {},
                }
                group_by_key[key] = group
                groups[#groups + 1] = group
            end
            group.ids[#group.ids + 1] = pid
        end
    end

    local result = base_error.succ
    for index = 1, #groups do
        local group = groups[index]
        local code = rpc.send(group.target, "push_many", group.ids, msg_id, payload)
        if code ~= base_error.succ then
            result = code
        end
    end
    return result
end

---向拓扑内所有游戏节点的全部 agent 广播推送消息（仅编码一次）。
---@param msg_name string
---@param body table?
---@param opts game.PushOptions?
---@return base_error
function Push.broadcast(msg_name, body, opts)
    local msg_id, payload = encode_push_once(msg_name, body)
    local topology, local_node, rpc = resolve_context(opts)
    assert(type(topology) == "table", "topology 配置必须是 table")
    assert(type(topology.game_nodes) == "table" and #topology.game_nodes >= 1, "topology.game_nodes 必须是非空数组")
    assert(
        type(topology.agents_per_game) == "number"
        and math.type(topology.agents_per_game) == "integer"
        and topology.agents_per_game >= 1,
        "topology.agents_per_game 必须是正整数"
    )

    local result = base_error.succ
    for node_idx = 1, #topology.game_nodes do
        local node_name = topology.game_nodes[node_idx]
        for agent_idx = 1, topology.agents_per_game do
            local target = resolve_agent_target(node_name, agent_idx, local_node)
            local code = rpc.send(target, "broadcast", msg_id, payload)
            if code ~= base_error.succ then
                result = code
            end
        end
    end
    return result
end

---向指定玩家所在 agent 路由并发送踢下线命令。
---@param player_id string
---@param reason integer
---@param fatal boolean?
---@param message string?
---@param opts game.PushOptions?
---@return base_error
function Push.kick(player_id, reason, fatal, message, opts)
    assert(type(reason) == "number" and math.type(reason) == "integer", "kick reason 必须是整数错误码")
    assert(fatal == nil or type(fatal) == "boolean", "kick fatal 必须是 boolean 或 nil")
    assert(message == nil or type(message) == "string", "kick message 必须是 string 或 nil")

    local is_fatal = fatal
    if is_fatal == nil then
        is_fatal = game_error.is_fatal_kick(reason)
    end

    local topology, local_node, rpc = resolve_context(opts)
    local target_node, _, agent_idx = route.locate(player_id, topology)
    local target = resolve_agent_target(target_node, agent_idx, local_node)
    return rpc.send(target, "kick", player_id, reason, is_fatal, message or "")
end

return Push
