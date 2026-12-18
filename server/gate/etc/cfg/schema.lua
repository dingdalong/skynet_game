local Schema = {}

local MIN_FRAME_BYTES = 16
local MAX_SKYNET_WS_FRAME_BYTES = 256 * 1024

---@param value any
---@param field string
---@param allow_zero boolean?
---@return number
local function finite_number_field(value, field, allow_zero)
    local ok = type(value) == "number"
        and value == value
        and value < math.huge
        and value > -math.huge
        and ((allow_zero and value >= 0) or (not allow_zero and value > 0))
    if not ok then
        local cond = allow_zero and "大于等于 0" or "大于 0"
        error(string.format("服务器配置 %s 必须是%s的有限数字", field, cond))
    end
    return value
end

---@param config table
function Schema.normalize(config)
    -- gate 不执行登录态/令牌签名验证，显式关闭 auth.required 避免要求注入 AUTH_SECRET_FILE。
    if type(config.auth) == "table" then
        config.auth.required = false
    end
end

---@param config table
---@param loader table
function Schema.validate(config, loader)
    local gate = loader.table_field(config.gate, "gate")
    local ws = loader.table_field(gate.ws, "gate.ws")
    loader.string_field(ws.host, "gate.ws.host")
    loader.integer_field(ws.port, "gate.ws.port", 1, 65535)
    local path = loader.string_field(ws.path, "gate.ws.path")
    assert(path:sub(1, 1) == "/", "服务器配置 gate.ws.path 必须以 / 开头")
    loader.boolean_field(ws.trust_proxy, "gate.ws.trust_proxy")
    loader.integer_field(ws.max_connections, "gate.ws.max_connections", 1)
    if ws.max_connections_per_ip ~= nil then
        loader.integer_field(ws.max_connections_per_ip, "gate.ws.max_connections_per_ip", 0)
    end
    loader.integer_field(ws.max_frame_bytes, "gate.ws.max_frame_bytes", MIN_FRAME_BYTES, MAX_SKYNET_WS_FRAME_BYTES)
    finite_number_field(ws.login_timeout_sec, "gate.ws.login_timeout_sec", false)
    finite_number_field(ws.idle_timeout_sec, "gate.ws.idle_timeout_sec", false)
    finite_number_field(ws.rate_capacity, "gate.ws.rate_capacity", false)
    finite_number_field(ws.rate_per_sec, "gate.ws.rate_per_sec", true)
    loader.integer_field(ws.max_violations, "gate.ws.max_violations", 1)

    local liveness = loader.table_field(gate.liveness, "gate.liveness")
    finite_number_field(liveness.ping_interval_sec, "gate.liveness.ping_interval_sec", false)
    loader.integer_field(liveness.fail_threshold, "gate.liveness.fail_threshold", 1)

    local cluster = loader.table_field(config.cluster, "cluster")
    if cluster.port ~= nil then
        loader.integer_field(cluster.port, "cluster.port", 1, 65535)
    end
    local peers = loader.table_field(cluster.peers, "cluster.peers")
    local topology = loader.table_field(config.topology, "topology")
    local game_nodes = loader.table_field(topology.game_nodes, "topology.game_nodes")
    for _, game_node in ipairs(game_nodes) do
        assert(
            type(peers[game_node]) == "string" and peers[game_node] ~= "",
            string.format("服务器配置 cluster.peers 缺少 topology.game_nodes 中的节点: %s", tostring(game_node))
        )
    end
end

return Schema
