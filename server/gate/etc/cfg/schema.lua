local Schema = {}

local MIN_FRAME_BYTES = 16
local MAX_SKYNET_WS_FRAME_BYTES = 256 * 1024

---@param loader table
---@param name string
---@return boolean|string|nil
local function env_boolean(loader, name)
    local raw = loader.env(name)
    if raw == nil then
        return nil
    end
    local lower = raw:lower()
    if lower == "true" or lower == "1" then
        return true
    end
    if lower == "false" or lower == "0" then
        return false
    end
    return raw
end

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

---@param loader table
---@return table
function Schema.env(loader)
    local env = {}
    local bind_host = loader.env("CLUSTER_BIND_HOST")
    local cluster_port = loader.env_number("GATE_CLUSTER_PORT")
    local game_peer = loader.cluster_peer("GAME_ADDR", "GAME_CLUSTER_PORT")
    if bind_host or cluster_port ~= nil or game_peer then
        env.cluster = {
            bind_host = bind_host,
            port = cluster_port,
            peers = game_peer and { game = game_peer } or nil,
        }
    end

    local admin_host = loader.env("GATE_ADMIN_HOST")
    local admin_port = loader.env_number("GATE_ADMIN_PORT")
    if admin_port == nil then
        admin_port = loader.env_number("ADMIN_PORT")
    end
    if admin_host ~= nil or admin_port ~= nil then
        env.admin = {
            host = admin_host,
            port = admin_port,
        }
    end

    local ws = {}
    local ws_host = loader.env("GATE_WS_HOST")
    local ws_port = loader.env_number("GATE_WS_PORT")
    local ws_path = loader.env("GATE_WS_PATH")
    local trust_proxy = env_boolean(loader, "GATE_WS_TRUST_PROXY")
    local max_connections = loader.env_number("GATE_WS_MAX_CONNECTIONS")
    local max_connections_per_ip = loader.env_number("GATE_WS_MAX_CONNECTIONS_PER_IP")
    local max_frame_bytes = loader.env_number("GATE_WS_MAX_FRAME_BYTES")
    local login_timeout_sec = loader.env_number("GATE_WS_LOGIN_TIMEOUT_SEC")
    local idle_timeout_sec = loader.env_number("GATE_WS_IDLE_TIMEOUT_SEC")
    local rate_capacity = loader.env_number("GATE_WS_RATE_CAPACITY")
    local rate_per_sec = loader.env_number("GATE_WS_RATE_PER_SEC")
    local max_violations = loader.env_number("GATE_WS_MAX_VIOLATIONS")
    if ws_host ~= nil then
        ws.host = ws_host
    end
    if ws_port ~= nil then
        ws.port = ws_port
    end
    if ws_path ~= nil then
        ws.path = ws_path
    end
    if trust_proxy ~= nil then
        ws.trust_proxy = trust_proxy
    end
    if max_connections ~= nil then
        ws.max_connections = max_connections
    end
    if max_connections_per_ip ~= nil then
        ws.max_connections_per_ip = max_connections_per_ip
    end
    if max_frame_bytes ~= nil then
        ws.max_frame_bytes = max_frame_bytes
    end
    if login_timeout_sec ~= nil then
        ws.login_timeout_sec = login_timeout_sec
    end
    if idle_timeout_sec ~= nil then
        ws.idle_timeout_sec = idle_timeout_sec
    end
    if rate_capacity ~= nil then
        ws.rate_capacity = rate_capacity
    end
    if rate_per_sec ~= nil then
        ws.rate_per_sec = rate_per_sec
    end
    if max_violations ~= nil then
        ws.max_violations = max_violations
    end

    local liveness = {}
    local ping_interval_sec = loader.env_number("GATE_LIVENESS_PING_INTERVAL_SEC")
    local fail_threshold = loader.env_number("GATE_LIVENESS_FAIL_THRESHOLD")
    if ping_interval_sec ~= nil then
        liveness.ping_interval_sec = ping_interval_sec
    end
    if fail_threshold ~= nil then
        liveness.fail_threshold = fail_threshold
    end

    if next(ws) ~= nil or next(liveness) ~= nil then
        env.gate = {
            ws = next(ws) ~= nil and ws or nil,
            liveness = next(liveness) ~= nil and liveness or nil,
        }
    end
    return env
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
