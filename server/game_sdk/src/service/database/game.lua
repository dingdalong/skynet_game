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
    server_meta = true,
    mails = true,
    orders = true,
}

Database.collection_order = {
    "players",
    "accounts",
    "counters",
    "pending_ops",
    "server_meta",
    "mails",
    "orders",
}

Database.commands = setmetatable({
    update_many_fields = true,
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
        {
            key = { { "name", 1 } },
            name = "name_partial_unique",
            unique = true,
            partialFilterExpression = { name = { ["$type"] = "string" } },
        },
    })
    self:ensure_indexes("accounts", {
        { key = { { "account", 1 } },   name = "account",   unique = true },
        { key = { { "player_id", 1 } }, name = "player_id", unique = true },
    })
    self:ensure_indexes("pending_ops", {
        {
            key = { { "player_id", 1 }, { "status", 1 }, { "created_at", 1 }, { "_id", 1 } },
            name = "player_status_created",
        },
        { key = { { "status", 1 }, { "claimed_at", 1 } }, name = "status_claimed_at" },
        { key = { { "expire_at", 1 } },                   name = "expire_at_ttl",    expireAfterSeconds = 0 },
    })
    self:ensure_indexes("mails", {
        {
            key = { { "player_id", 1 }, { "created_at", -1 }, { "_id", -1 } },
            name = "player_created",
        },
        { key = { { "expire_at", 1 } }, name = "expire_at_ttl", expireAfterSeconds = 0 },
        {
            key = { { "biz_key", 1 } },
            name = "biz_key_unique",
            unique = true,
            partialFilterExpression = { biz_key = { ["$type"] = "string" } },
        },
    })
    self:ensure_indexes("orders", {
        { key = { { "player_id", 1 }, { "created_at", -1 } }, name = "player_created" },
        { key = { { "status", 1 }, { "claimed_at", 1 } },     name = "status_claimed_at" },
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

---按非空过滤条件批量更新匹配文档字段（`multi = true, upsert = false`），用于收件箱批量标记终态。
---@param _ base.CommandContext
---@param collection string
---@param filter table
---@param fields table
---@return integer matched
---@return integer? modified
function Database:update_many_fields(_, collection, filter, fields)
    assert(type(collection) == "string" and collection ~= "", "集合名必须是非空字符串")
    assert(type(filter) == "table" and next(filter) ~= nil, "update_many_fields 过滤条件必须是非空 table")
    assert(type(fields) == "table" and next(fields) ~= nil, "update_many_fields 更新字段必须是非空 table")
    return self:write("update", collection, "updates", {
        q = filter,
        u = { ["$set"] = fields },
        upsert = false,
        multi = true,
    })
end

return Database
