local Schema = {}

---@param loader table
---@return table
function Schema.env(loader)
    local env = {}
    local database = loader.mongo_database_env()
    if database then
        env.database = database
    end
    local bind_host = loader.env("CLUSTER_BIND_HOST")
    local cluster_port = loader.env_number("GAME_CLUSTER_PORT")
    if bind_host or cluster_port ~= nil then
        env.cluster = {
            bind_host = bind_host,
            port = cluster_port,
        }
    end
    return env
end

return Schema
