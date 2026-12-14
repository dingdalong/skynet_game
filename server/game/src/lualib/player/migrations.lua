---@class game.PlayerMigration
---@field id string 迁移唯一标识（不含 '.' 或 '$'）
---@field fn fun(player: game.Player) 迁移执行函数

---@class game.PlayerMigrations
---@field list game.PlayerMigration[] 有序单次玩家存档迁移列表
local Migrations = {
    list = {},
}

---按声明顺序对玩家执行尚未应用的一次性迁移；仅在单条迁移成功时记录 `applied_migrations[id] = true` 并标脏元信息。
---若某条迁移失败，立即停止后续依赖迁移且不记录该迁移 ID，便于修复后下次登录自动重试。
---@param player game.Player
---@param entries game.PlayerMigration[]?
---@return boolean ok
---@return integer applied_count
---@return string? failed_id
---@return any? err
function Migrations.apply(player, entries)
    local list = entries or Migrations.list
    local applied_count = 0
    for i = 1, #list do
        local entry = list[i]
        assert(type(entry) == "table", "迁移项必须是 table")
        assert(
            type(entry.id) == "string"
            and entry.id ~= ""
            and not entry.id:find(".", 1, true)
            and not entry.id:find("$", 1, true),
            "迁移 ID 必须是不含 '.' 和 '$' 的非空字符串"
        )
        assert(type(entry.fn) == "function", "迁移 fn 必须是函数: " .. entry.id)

        if not player.applied_migrations[entry.id] then
            local ok, res, res_err = xpcall(entry.fn, debug.traceback, player)
            if not ok or res == false or (res == nil and res_err ~= nil) then
                local err = not ok and res or (res_err or "migration_returned_false")
                require("log").failure(
                    "migrations",
                    entry.id,
                    string.format("player_id=%s err=%s", tostring(player.player_id), tostring(err))
                )
                return false, applied_count, entry.id, err
            end
            player.applied_migrations[entry.id] = true
            player:mark_meta_dirty()
            applied_count = applied_count + 1
        end
    end
    return true, applied_count
end

return Migrations
