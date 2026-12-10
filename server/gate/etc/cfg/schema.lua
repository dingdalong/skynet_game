local Schema = {}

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
    local ws_host = loader.env("GATE_WS_HOST")
    local ws_port = loader.env_number("GATE_WS_PORT")
    local ws_path = loader.env("GATE_WS_PATH")
    if ws_host or ws_port ~= nil or ws_path then
        env.gate = {
            ws = {
                host = ws_host,
                port = ws_port,
                path = ws_path,
            },
        }
    end
    return env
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
end

return Schema
