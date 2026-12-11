local class = require("class")
local Base = require("database.base")

---@class game_sdk.Database: database.Base
---@field new fun(self: game_sdk.Database): game_sdk.Database
---@field enforce_known_collections boolean dev 环境下是否拒绝写入未登记集合
local Database = setmetatable(class(), { __index = Base })

Database.initial_collection = "players"

Database.known_collections = {
    players = true,
    accounts = true,
    counters = true,
    pending_ops = true,
}

Database.collection_order = {
    "players",
    "accounts",
    "counters",
    "pending_ops",
}

Database.commands = setmetatable({
    delete_many = true,
}, { __index = Base.commands })

function Database:ctor()
    Base.ctor(self)
    self.enforce_known_collections = false
end

function Database:init()
    Base.init(self)

    local cfg = require("etc.cfg")
    self.enforce_known_collections = type(cfg) == "table"
        and type(cfg.runtime) == "table"
        and cfg.runtime.env == "dev"

    for index = 1, #self.collection_order do
        local name = self.collection_order[index]
        if name ~= self.initial_collection then
            self:ensure_collection(self.db, name)
        end
    end

    self:ensure_indexes("players", {
        { key = { { "player_id", 1 } }, name = "player_id", unique = true },
    })
    self:ensure_indexes("accounts", {
        { key = { { "account", 1 } },   name = "account",   unique = true },
        { key = { { "player_id", 1 } }, name = "player_id", unique = true },
    })
    self:ensure_indexes("pending_ops", {
        { key = { { "player_id", 1 }, { "created_at", 1 }, { "_id", 1 } }, name = "player_created_id" },
        { key = { { "expire_at", 1 } },                                    name = "expire_at_ttl",    expireAfterSeconds = 0 },
    })
end

---@param collection string
function Database:_assert_writable_collection(collection)
    if self.enforce_known_collections then
        assert(
            self.known_collections[collection] == true,
            "dev 环境禁止写入未登记的数据库集合: " .. tostring(collection)
        )
    end
end

---@param command string
---@param collection string
---@param field string
---@param entry table
---@return integer
---@return integer?
function Database:write(command, collection, field, entry)
    self:_assert_writable_collection(collection)
    return Base.write(self, command, collection, field, entry)
end

---@param context base.CommandContext
---@param collection string
---@param opts database.FindAndModifyOptions
---@return table? document
---@return table? last_error_object
function Database:find_and_modify(context, collection, opts)
    self:_assert_writable_collection(collection)
    return Base.find_and_modify(self, context, collection, opts)
end

---按非空过滤条件批量删除匹配文档（`limit = 0`），用于收件箱批量 `ack`。
---@param _ base.CommandContext
---@param collection string
---@param filter table
---@return integer
function Database:delete_many(_, collection, filter)
    assert(type(collection) == "string" and collection ~= "", "集合名必须是非空字符串")
    assert(type(filter) == "table" and next(filter) ~= nil, "delete_many 过滤条件必须是非空 table")
    local count = self:write("delete", collection, "deletes", { q = filter, limit = 0 })
    return count
end

return Database
