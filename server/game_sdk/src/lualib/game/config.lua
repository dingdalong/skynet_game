local Loader = require("config.loader")

local GameConfig = setmetatable({}, { __index = Loader })

---读取游戏服通用默认配置（在底座默认段之上补充 proto_root 协议目录）。
---@return table
function GameConfig.defaults()
    local skynet = require("skynet")
    local defaults = Loader.defaults()
    local proto_root = assert(skynet.getenv("proto_root"), "缺少游戏配置 proto_root")
    defaults.protocol = {
        schema_dir = proto_root:gsub("/+$", ""),
    }
    return defaults
end

---构造游戏服默认 MongoDB 连接配置。
---@param service_name string?
---@param port integer?
---@return server.DatabaseConfig
function GameConfig.mongo_database(service_name, port)
    return Loader.mongo_database("skynet_game", service_name or "database.game", port)
end

---游戏领域级配置校验。
---@param config table
function GameConfig.validate_game(config)
    if config.protocol ~= nil then
        local protocol = Loader.table_field(config.protocol, "protocol")
        Loader.string_field(protocol.schema_dir, "protocol.schema_dir")
    end
end

---@param schema table|function?
---@return table
local function wrap_schema(schema)
    return {
        env = function()
            if type(schema) == "table" and schema.env then
                return schema.env(GameConfig)
            end
            return {}
        end,
        normalize = function(config)
            if type(schema) == "table" and schema.normalize then
                schema.normalize(config, GameConfig)
            end
        end,
        validate = function(config)
            GameConfig.validate_game(config)
            if type(schema) == "function" then
                schema(config, GameConfig)
            elseif type(schema) == "table" and schema.validate then
                schema.validate(config, GameConfig)
            end
        end,
    }
end

---@param common table
---@param override table?
---@param schema table|function?
---@param env table?
---@return table
function GameConfig.build(common, override, schema, env)
    return Loader.build(common, override, wrap_schema(schema), env)
end

---@param schema table|function?
---@return table
function GameConfig.load(schema)
    return Loader.load(wrap_schema(schema))
end

return GameConfig
