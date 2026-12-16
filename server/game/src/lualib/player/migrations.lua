---@class game.PlayerMigration
---@field id string 迁移唯一标识（不含 '.' 或 '$'）
---@field raw_fn (fun(raw_doc: table): any, any?)? ORM 加载前执行的原始存档结构转换（可选，用于字段改名或类型变更）
---@field fn (fun(player: game.Player): any, any?)? ORM 加载后执行的玩家数据迁移（可选）

---@class game.PlayerMigrations
---@field list game.PlayerMigration[] 有序单次玩家存档迁移列表
local Migrations = {
    list = {},
}

---@param entry any
local function validate_entry(entry)
    assert(type(entry) == "table", "迁移项必须是 table")
    assert(
        type(entry.id) == "string"
        and entry.id ~= ""
        and not entry.id:find(".", 1, true)
        and not entry.id:find("$", 1, true)
        and entry.id:sub(1, 2) ~= "__",
        "迁移 ID 必须是不含 '.'/'$' 且不以 '__' 开头的非空字符串"
    )
    assert(
        entry.raw_fn == nil or type(entry.raw_fn) == "function",
        "迁移 raw_fn 必须是函数或 nil: " .. entry.id
    )
    assert(
        entry.fn == nil or type(entry.fn) == "function",
        "迁移 fn 必须是函数或 nil: " .. entry.id
    )
    assert(
        type(entry.raw_fn) == "function" or type(entry.fn) == "function",
        "迁移项必须提供 raw_fn 或 fn: " .. entry.id
    )
end

---在 ORM 加载前对原始文档副本执行 `raw_fn` 迁移（用于字段改名、字段类型变化等结构演进）。
---`raw_doc` 结构与持久化文档一致（`{ data = ..., modules = ... }`）；
---仅含 `raw_fn`（无 `fn`）的迁移成功后即在 `raw_doc.data.applied_migrations` 记入完成标记。
---@param player_id string
---@param raw_doc table
---@param entries game.PlayerMigration[]?
---@return boolean ok
---@return string[] applied_ids
---@return string? failed_id
---@return any? err
function Migrations.apply_raw(player_id, raw_doc, entries)
    local list = entries or Migrations.list
    local applied_ids = {}
    if type(raw_doc.data) ~= "table" then
        raw_doc.data = {}
    end
    local applied = raw_doc.data.applied_migrations
    if type(applied) ~= "table" then
        applied = {}
        raw_doc.data.applied_migrations = applied
    end
    for i = 1, #list do
        local entry = list[i]
        validate_entry(entry)
        if type(entry.raw_fn) == "function" and not applied[entry.id] then
            local ok, res, res_err = xpcall(entry.raw_fn, debug.traceback, raw_doc)
            if not ok or res == false or (res == nil and res_err ~= nil) then
                local err = not ok and res or (res_err or "migration_returned_false")
                require("log").failure(
                    "migrations",
                    entry.id,
                    string.format("player_id=%s stage=raw err=%s", tostring(player_id), tostring(err))
                )
                return false, applied_ids, entry.id, err
            end
            applied_ids[#applied_ids + 1] = entry.id
            if entry.fn == nil then
                applied[entry.id] = true
            end
        end
    end
    return true, applied_ids
end

---按声明顺序对玩家执行尚未应用的一次性迁移；仅在单条迁移成功时记录 `player.data.applied_migrations[id] = true`（由 ORM 自动标脏）。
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
    local applied = player.data.applied_migrations
    for i = 1, #list do
        local entry = list[i]
        validate_entry(entry)
        if type(entry.fn) == "function" and not applied[entry.id] then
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
            applied[entry.id] = true
            applied_count = applied_count + 1
        end
    end
    return true, applied_count
end

return Migrations
