local hash = require("helper.hash")

---@class game.Route
local Route = {}

---@param topology game.TopologyConfig?
---@return game.TopologyConfig
local function resolve_topology(topology)
    local topo = topology
    if topo == nil then
        local cfg = require("etc.cfg")
        topo = cfg and cfg.topology or nil
    end
    assert(type(topo) == "table", "topology 配置必须是 table")
    assert(type(topo.game_nodes) == "table" and #topo.game_nodes >= 1, "topology.game_nodes 必须是非空数组")
    assert(
        type(topo.agents_per_game) == "number"
        and math.type(topo.agents_per_game) == "integer"
        and topo.agents_per_game >= 1,
        "topology.agents_per_game 必须是正整数"
    )
    return topo
end

---按虚拟槽位将 `player_id` 确定性映射到 `(game_node, agent_service, agent_index)`。
---@param player_id string
---@param topology game.TopologyConfig?
---@return string game_node
---@return string agent_service
---@return integer agent_index
function Route.locate(player_id, topology)
    assert(type(player_id) == "string" and player_id ~= "", "player_id 必须是非空字符串")
    local topo = resolve_topology(topology)
    local game_count = #topo.game_nodes
    local agents_per_game = topo.agents_per_game
    local slot = hash.fnv1a32(player_id) % (game_count * agents_per_game)
    local node_idx = slot // agents_per_game + 1
    local agent_idx = slot % agents_per_game + 1
    local game_node = topo.game_nodes[node_idx]
    assert(type(game_node) == "string" and game_node ~= "", "topology.game_nodes 节点名必须是非空字符串")
    return game_node, "agent_" .. agent_idx, agent_idx
end

---计算集群拓扑的确定性十六进制摘要（用于 gate/game 心跳校验拓扑一致性）。
---@param topology game.TopologyConfig?
---@return string
function Route.topology_hash(topology)
    local topo = resolve_topology(topology)
    for index = 1, #topo.game_nodes do
        local name = topo.game_nodes[index]
        assert(type(name) == "string" and name ~= "", "topology.game_nodes 节点名必须是非空字符串")
    end
    local canonical = table.concat(topo.game_nodes, ",") .. "|" .. tostring(topo.agents_per_game)
    return string.format("%08x", hash.fnv1a32(canonical))
end

return Route
