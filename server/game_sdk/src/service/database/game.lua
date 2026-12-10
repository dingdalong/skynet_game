local class = require("class")
local Base = require("database.base")

---@class game_sdk.Database: database.Base
local Database = setmetatable(class(), { __index = Base })

Database.initial_collection = "players"

Database.commands = setmetatable({}, { __index = Base.commands })

function Database:init()
    Base.init(self)
    local reply = self.db:runCommand("createIndexes", "players", "indexes", {
        { key = { player_id = 1 }, name = "player_id", unique = true },
    }, "writeConcern", { w = 1, j = true })
    assert(reply.ok == 1 and not reply.writeConcernError, "无法创建玩家集合唯一索引")
end

return Database
