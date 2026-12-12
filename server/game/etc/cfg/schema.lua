local Schema = {}

---@param raw string?
---@return boolean|string|nil
local function parse_bool_env(raw)
    if raw == nil then
        return nil
    end
    local lowered = string.lower(raw)
    if lowered == "1" or lowered == "true" then
        return true
    end
    if lowered == "0" or lowered == "false" then
        return false
    end
    return raw
end

---@param loader table
---@return table
function Schema.env(loader)
    local env = {}
    local database = loader.mongo_database_env()
    if database then
        env.database = database
    end

    local redis_env = loader.redis_env and loader.redis_env() or nil
    if redis_env then
        env.redis = redis_env
    end

    local bind_host = loader.env("CLUSTER_BIND_HOST")
    local cluster_port = loader.env_number("GAME_CLUSTER_PORT")
    local gate_peer = loader.cluster_peer("GATE_ADDR", "GATE_CLUSTER_PORT")
    if bind_host or cluster_port ~= nil or gate_peer then
        env.cluster = {
            bind_host = bind_host,
            port = cluster_port,
            peers = gate_peer and { gate = gate_peer } or nil,
        }
    end

    local admin_port = loader.env_number("GAME_ADMIN_PORT")
    if admin_port ~= nil then
        env.admin = {
            port = admin_port,
        }
    end

    local session_timeout_sec = loader.env_number("GAME_SESSION_TIMEOUT_SEC")
    local replay_ring_size = loader.env_number("GAME_REPLAY_RING_SIZE")
    local replay_ring_max_bytes = loader.env_number("GAME_REPLAY_RING_MAX_BYTES")
    local save_interval_sec = loader.env_number("GAME_SAVE_INTERVAL_SEC")
    local max_online = loader.env_number("GAME_MAX_ONLINE")
    local min_client_version = loader.env("GAME_MIN_CLIENT_VERSION")
    local save_data_check = parse_bool_env(loader.env("GAME_SAVE_DATA_CHECK"))
    if
        session_timeout_sec ~= nil
        or replay_ring_size ~= nil
        or replay_ring_max_bytes ~= nil
        or save_interval_sec ~= nil
        or max_online ~= nil
        or min_client_version ~= nil
        or save_data_check ~= nil
    then
        env.game = {
            session_timeout_sec = session_timeout_sec,
            replay_ring_size = replay_ring_size,
            replay_ring_max_bytes = replay_ring_max_bytes,
            save_interval_sec = save_interval_sec,
            max_online = max_online,
            min_client_version = min_client_version,
            save_data_check = save_data_check,
        }
    end

    return env
end

---@param value any
---@param field string
local function validate_positive_number(value, field)
    if type(value) ~= "number" or value ~= value or value <= 0 or value == math.huge then
        error(string.format("服务器配置 %s 必须是大于 0 的有限数字", field))
    end
end

---@param config table
---@param loader table
function Schema.validate(config, loader)
    loader.table_field(config.database, "database")
    -- Redis 为 game 节点启动期必需依赖（连不上直接启动失败，防止漏配无锁运行）；运行期短暂闪断由调用侧降级兜底。
    loader.table_field(config.redis, "redis")

    local cluster = loader.table_field(config.cluster, "cluster")
    if cluster.port ~= nil then
        loader.integer_field(cluster.port, "cluster.port", 1, 65535)
    end

    local auth = loader.table_field(config.auth, "auth")
    if auth.mode == "hmac" and auth.verifier == nil then
        loader.string_field(auth.secret, "auth.secret")
    end

    local node = loader.table_field(config.node, "node")
    local topology = loader.table_field(config.topology, "topology")
    local node_in_topology = false
    for i = 1, #topology.game_nodes do
        if topology.game_nodes[i] == node.name then
            node_in_topology = true
            break
        end
    end
    assert(
        node_in_topology,
        string.format("服务器配置 node.name=%s 必须包含在 topology.game_nodes 中", tostring(node.name))
    )
    if #topology.game_nodes > 1 then
        local peers = loader.table_field(cluster.peers, "cluster.peers")
        for i = 1, #topology.game_nodes do
            local peer_node = topology.game_nodes[i]
            if peer_node ~= node.name then
                assert(
                    type(peers[peer_node]) == "string" and peers[peer_node] ~= "",
                    string.format("服务器配置 cluster.peers 缺少 topology.game_nodes 中的对端节点: %s", tostring(peer_node))
                )
            end
        end
    end

    local game = loader.table_field(config.game, "game")
    loader.integer_field(game.session_timeout_sec, "game.session_timeout_sec", 1)
    loader.integer_field(game.replay_ring_size, "game.replay_ring_size", 1)
    loader.integer_field(game.replay_ring_max_bytes, "game.replay_ring_max_bytes", 1024)
    loader.integer_field(game.save_interval_sec, "game.save_interval_sec", 1)
    loader.integer_field(game.save_jitter_sec, "game.save_jitter_sec", 0)
    loader.integer_field(game.shutdown_save_concurrency, "game.shutdown_save_concurrency", 1)
    loader.integer_field(game.shutdown_save_retries, "game.shutdown_save_retries", 1)
    loader.integer_field(game.max_online, "game.max_online", 1)
    validate_positive_number(game.login_rate_capacity, "game.login_rate_capacity")
    validate_positive_number(game.login_rate_per_sec, "game.login_rate_per_sec")
    assert(type(game.min_client_version) == "string", "服务器配置 game.min_client_version 必须是字符串")
    if game.min_client_version ~= "" then
        assert(
            loader.parse_version(game.min_client_version) ~= nil,
            "服务器配置 game.min_client_version 格式无效，应为数字版本号（如 1.2.0）: " .. game.min_client_version
        )
    end
    loader.boolean_field(game.save_data_check, "game.save_data_check")
end

return Schema
