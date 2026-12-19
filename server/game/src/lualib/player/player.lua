local skynet = require("skynet")
local class = require("class")
local base_error = require("base_error")
local log = require("log")
local orm = require("orm")
local EventBus = require("helper.event_bus")
local network_rpc = require("network.rpc")
local protocol = require("game.protocol")
local game_error = require("game.error")
local clock = require("game.clock")
local calendar = require("game.calendar")
local inbox = require("game.inbox")
local mail = require("game.mail")
local alert = require("game.alert")
local audit = require("game.audit")
local bson_util = require("game.bson_util")
local Migrations = require("player.migrations")
local default_save_schema = require("player.save_schema")

local DEFAULT_REPLAY_RING_SIZE = 128
local DEFAULT_REPLAY_RING_MAX_BYTES = 262144
local UINT32_MAX = 0xFFFFFFFF
local PLAIN_COMMIT_OPTS = { plain = true }

---@class game.ReplayEntry
---@field sid integer
---@field frame string
---@field bytes integer

---@class game.PendingSave
---@field seq integer 单玩家单调递增持久化序号
---@field update table MongoDB `$set`/`$unset` 增量表
---@field done_ids string[] 本批待翻 done 的收件箱 op_id
---@field pending_mails game.MailSpec[] 本批待落盘后单次发送的普通邮件

---@class game.SaveSnapshot
---@field seq integer? 本次提交的持久化序号
---@field pending game.PendingSave? 对应的待交接增量引用
---@field update table? 实际发送给数据库的更新表
---@field done_ids string[]
---@field pending_mails game.MailSpec[]
---@field failed_modules string[] 本次采集发生异常被隔离跳过的模块名列表
---@field partial_error string? 存在模块采集异常时的错误摘要

---@class game.FailedInboxOp
---@field op_id string
---@field kind string
---@field error string

---@class game.PlayerSaveData
---@field account string
---@field name string?
---@field created_at integer
---@field last_login_at integer
---@field last_day_index integer
---@field last_week_index integer
---@field flags table<string, boolean>
---@field applied_migrations table<string, boolean>

---@class game.PlayerOptions
---@field player_id string
---@field account string
---@field name string?
---@field is_gm boolean?
---@field registry game.PlayerRegistry
---@field save_schema table?
---@field agent table?
---@field config table
---@field db_addr string?
---@field mail_addr string?

---@class game.PlayerModules: table<string, game.PlayerModule>
---@field demo game.DemoModule

---@class game.Player
---@field new fun(self: game.Player, opts: game.PlayerOptions): game.Player
---@field player_id string
---@field is_gm boolean
---@field registry game.PlayerRegistry
---@field save_schema table
---@field agent table?
---@field config table
---@field db_addr string
---@field state "loading"|"authed"|"online"|"grace"|"unloading"|"unloaded"
---@field logged_out boolean
---@field data game.PlayerSaveData 玩家基础数据独立 ORM 根对象（对应 MongoDB `data` 字段）
---@field modules game.PlayerModules
---@field events helper.EventBus
---@field gate_node string?
---@field gate_service string?
---@field gate_boot string?
---@field session_id integer?
---@field ip string?
---@field client_version string?
---@field client_info table?
---@field resume_token string?
---@field head_sid integer
---@field replay_ring table<integer, game.ReplayEntry>
---@field replay_head integer
---@field replay_tail integer
---@field replay_bytes integer
---@field replay_ring_size integer
---@field replay_ring_max_bytes integer
---@field last_active_at number 最近一次收到客户端上行消息或完成登录/重连的单调秒级时间戳
---@field next_save_retry_at number 租约到期存盘失败后的下次重试单调秒级时间戳
---@field save_timer_id integer?
---@field timer_handles table<integer, true>
---@field saving boolean
---@field save_seq integer 单玩家单调持久化序号（由 Player 持有，随每批增量递增）
---@field db_write_unconfirmed boolean 是否存在已交接 Database 但尚未确认落库的普通增量
---@field pending_save game.PendingSave? 已提取但尚未确认交接的增量
---@field need_full_rewrite boolean 跑过迁移后置位，下次存盘整份 `$set data` 与 `$set modules`
---@field resave_after_flight boolean
---@field save_waiters thread[]
---@field claimed_inbox_ids string[]
---@field pending_mails game.MailSpec[] 仅存于内存的待发普通邮件（随对应存档批次成功后取走并发一次，失败或崩溃不重投）
---@field need_immediate_save boolean
---@field mail_addr string
---@field _auth_frame_collector { frames: string[], bytes: integer, max_bytes: integer, overflowed: boolean }?
local Player = class()

local SAVE_GUARD_MT = {
    __close = function(guard)
        guard.player:_finish_save()
    end,
}

local CONTAINER_VALUE_KEY = {}
local MAX_FILL_DEPTH = 64

---按 ORM schema 递归补齐缺失字段零值（置于原始迁移之后、ORM `.new()` 之前，避免将老存档标脏）：
---标量补 `0` / `""` / `false`，map/array 补 `{}`，单个子消息字段缺失保持 `nil`；已有子消息及容器内元素递归补齐；
---字段类型损坏（非 table）时跳过不抛错，交由紧随其后的 ORM `.new()` 统一告警并拒绝登录。
---@param schema_def table
---@param raw_tbl any
---@param depth integer?
---@return any
local function fill_schema_defaults(schema_def, raw_tbl, depth)
    if type(schema_def) ~= "table" or type(raw_tbl) ~= "table" then
        return raw_tbl
    end
    local d = depth or 1
    if d > MAX_FILL_DEPTH then
        return raw_tbl
    end
    local stype = schema_def.type
    if stype == "struct" then
        local fields = schema_def.fields()
        for i = 1, #fields do
            local fname = fields[i]
            local fschema = schema_def[fname]
            local ftype = fschema.type
            local val = raw_tbl[fname]
            if val == nil then
                if ftype == "integer" or ftype == "number" then
                    raw_tbl[fname] = 0
                elseif ftype == "string" then
                    raw_tbl[fname] = ""
                elseif ftype == "boolean" then
                    raw_tbl[fname] = false
                elseif ftype == "map" or ftype == "array" then
                    raw_tbl[fname] = {}
                end
            elseif type(val) == "table" and (ftype == "struct" or ftype == "map" or ftype == "array") then
                fill_schema_defaults(fschema, val, d + 1)
            end
        end
    elseif stype == "map" or stype == "array" then
        local vschema = schema_def[CONTAINER_VALUE_KEY]
        if type(vschema) == "table" then
            local vtype = vschema.type
            if vtype == "struct" or vtype == "map" or vtype == "array" then
                for _, elem in pairs(raw_tbl) do
                    if type(elem) == "table" then
                        fill_schema_defaults(vschema, elem, d + 1)
                    end
                end
            end
        end
    end
    return raw_tbl
end

---@param claimed_ids string[]
---@param done_ids string[]
---@return string[]
local function remove_claimed_ids(claimed_ids, done_ids)
    if #done_ids == 0 or #claimed_ids == 0 then
        return claimed_ids
    end
    local done_set = {}
    for i = 1, #done_ids do
        done_set[done_ids[i]] = true
    end
    local remaining = {}
    for i = 1, #claimed_ids do
        local id = claimed_ids[i]
        if not done_set[id] then
            remaining[#remaining + 1] = id
        end
    end
    return remaining
end

---@return table<string, boolean>
local function premarked_migrations()
    local applied = {}
    for i = 1, #Migrations.list do
        local entry = Migrations.list[i]
        if type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "" then
            applied[entry.id] = true
        end
    end
    return applied
end

---@param opts game.PlayerOptions
function Player:ctor(opts)
    assert(type(opts) == "table", "Player opts 必须是 table")
    assert(type(opts.player_id) == "string" and opts.player_id ~= "", "player_id 必须是非空字符串")
    assert(type(opts.registry) == "table", "registry 必须是 table")
    assert(type(opts.config) == "table", "config 必须是 table")

    local game_cfg = opts.config.game or {}

    self.player_id = opts.player_id
    self.is_gm = opts.is_gm == true
    self.registry = opts.registry
    self.save_schema = opts.save_schema or default_save_schema
    self.agent = opts.agent
    self.config = opts.config
    self.db_addr = opts.db_addr or ".database"
    self.mail_addr = opts.mail_addr or ".mail"

    self.state = "loading"
    self.logged_out = false

    local modules = {}
    ---@cast modules game.PlayerModules
    self.modules = modules
    self.events = EventBus:new("player." .. self.player_id)

    self.gate_node = nil
    self.gate_service = nil
    self.gate_boot = nil
    self.session_id = nil
    self.ip = nil
    self.client_version = nil
    self.client_info = nil

    self.resume_token = nil
    self.head_sid = 0
    self.replay_ring = {}
    self.replay_head = 1
    self.replay_tail = 0
    self.replay_bytes = 0
    self.replay_ring_size = game_cfg.replay_ring_size or DEFAULT_REPLAY_RING_SIZE
    self.replay_ring_max_bytes = game_cfg.replay_ring_max_bytes or DEFAULT_REPLAY_RING_MAX_BYTES

    self.last_active_at = 0
    self.next_save_retry_at = 0
    self.save_timer_id = nil
    self.timer_handles = {}

    self.saving = false
    self.save_seq = 0
    self.db_write_unconfirmed = false
    self.pending_save = nil
    self.need_full_rewrite = false
    self.resave_after_flight = false
    self.save_waiters = {}

    self.claimed_inbox_ids = {}
    self.pending_mails = {}
    self.need_immediate_save = false
    self._auth_frame_collector = nil

    for i = 1, #self.registry.order do
        local entry = self.registry.order[i]
        local mod = entry.cls:new(self, entry.name)
        if entry.schema ~= nil then
            local mod_schema = self.save_schema[entry.schema]
            mod.data = mod_schema.new(fill_schema_defaults(mod_schema, {}))
        else
            mod.data = nil
        end
        self.modules[entry.name] = mod
    end

    self.data = self.save_schema.PlayerSave.new(fill_schema_defaults(self.save_schema.PlayerSave, {
        account = opts.account or "",
        name = type(opts.name) == "string" and opts.name or "",
        created_at = 0,
        last_login_at = 0,
        last_day_index = 0,
        last_week_index = 0,
        applied_migrations = premarked_migrations(),
    }))
end

---@param target_set table
---@param target_unset table
---@param prefix string
---@param patch table
local function merge_orm_patch(target_set, target_unset, prefix, patch)
    if type(patch["$set"]) == "table" then
        for k, v in pairs(patch["$set"]) do
            target_set[prefix .. k] = v
        end
    end
    if type(patch["$unset"]) == "table" then
        for k in pairs(patch["$unset"]) do
            target_unset[prefix .. k] = true
        end
    end
end

---@return boolean
function Player:has_gm_privilege()
    return self.is_gm == true or (self.data ~= nil and self.data.flags ~= nil and self.data.flags.is_gm == true)
end

function Player:_finish_save()
    self.saving = false
    local waiters = self.save_waiters
    if #waiters > 0 then
        self.save_waiters = {}
        for i = 1, #waiters do
            skynet.wakeup(waiters[i])
        end
    end
end

---请求在当前玩家串行队列处理结束后立即发起一次非阻塞存盘（重要业务主动触发，不让出当前队列）。
function Player:save()
    self.need_immediate_save = true
end

---@return boolean
function Player:has_dirty()
    if self.pending_save ~= nil or self.need_full_rewrite then
        return true
    end
    if self.data ~= nil and orm.is_dirty(self.data) then
        return true
    end
    for i = 1, #self.registry.order do
        local entry = self.registry.order[i]
        if entry.schema ~= nil then
            local mod = self.modules[entry.name]
            if mod and mod.data ~= nil and orm.is_dirty(mod.data) then
                return true
            end
        end
    end
    return #self.claimed_inbox_ids > 0 or #self.pending_mails > 0
end

---@return string[]
function Player:dirty_module_names()
    local names = {}
    if self.pending_save ~= nil then
        names[#names + 1] = "_pending_save"
    end
    if self.need_full_rewrite then
        names[#names + 1] = "_full_rewrite"
    end
    if self.data ~= nil and orm.is_dirty(self.data) then
        names[#names + 1] = "_player"
    end
    for i = 1, #self.registry.order do
        local entry = self.registry.order[i]
        if entry.schema ~= nil then
            local mod = self.modules[entry.name]
            if mod and mod.data ~= nil and orm.is_dirty(mod.data) then
                names[#names + 1] = entry.name
            end
        end
    end
    if #self.claimed_inbox_ids > 0 then
        names[#names + 1] = "_inbox"
    end
    if #self.pending_mails > 0 then
        names[#names + 1] = "_pending_mails"
    end
    return names
end

---将与当前玩家存档绑定的普通个人邮件暂存在内存队列中：
---入队时写 `mail_queued` 审计留存应发明细（不额外写库，便于崩溃漏发时客服按 `biz_id` 核实）；
---仅在该批脏数据明确落盘成功后取走并向 `.mail` 尝试发送一次，不写入 `players` 文档，失败、未知或崩溃均不自动重投。
---@param mail_spec game.MailSpec
---@return game.MailSpec normalized
function Player:queue_pending_mail(mail_spec)
    local normalized, err = mail.validate_spec(mail_spec)
    assert(normalized ~= nil, "player pending mail 无效: " .. tostring(err))
    self.pending_mails[#self.pending_mails + 1] = normalized
    self.need_immediate_save = true
    audit.emit("mail_queued", {
        player_id = self.player_id,
        biz_id = normalized.biz_id,
        source = normalized.source or "system",
        title = normalized.title,
        attachments = normalized.attachments,
        ttl_sec = normalized.ttl_sec or mail.DEFAULT_TTL_SEC,
    })
    return normalized
end

---在玩家串行队列内执行改名：校验名字、扣道具（必须明确返回 `true`）、更新 `self.data.name`、派发 `player_renamed` 事件并触发异步存盘。
---@param new_name string
---@param apply_cost_fn (fun(new_name: string): boolean, any?)?
---@return boolean ok
---@return string? err
---@return { cost_applied: boolean, old_name: string } detail
function Player:rename(new_name, apply_cost_fn)
    local old_name = (self.data and self.data.name) or ""
    local ok_name, name_err = bson_util.check_safe_string(new_name, "player name", false)
    if not ok_name then
        return false, tostring(name_err), { cost_applied = false, old_name = old_name }
    end
    if self.state == "unloaded" then
        return false, "player_unloaded", { cost_applied = false, old_name = old_name }
    end
    if old_name == new_name then
        return false, "same_name", { cost_applied = false, old_name = old_name }
    end

    local cost_applied = false
    if apply_cost_fn ~= nil then
        assert(type(apply_cost_fn) == "function", "apply_cost_fn 必须是函数或 nil")
        local ok_call, cost_res, cost_err = xpcall(apply_cost_fn, debug.traceback, new_name)
        if not ok_call then
            return false, tostring(cost_res), { cost_applied = true, old_name = old_name }
        end
        if cost_res ~= true then
            if cost_res == false then
                return false, tostring(cost_err or "rename_cost_rejected"), {
                    cost_applied = false,
                    old_name = old_name,
                }
            end
            return false, tostring(cost_err or ("rename_cost_invalid_return:" .. type(cost_res))), {
                cost_applied = true,
                old_name = old_name,
            }
        end
        cost_applied = true
    end

    self.data.name = new_name
    self:emit("player_renamed", {
        player_id = self.player_id,
        old_name = old_name,
        new_name = new_name,
    })
    self:save()
    return true, nil, {
        cost_applied = cost_applied,
        old_name = old_name,
    }
end

---首次创角：按模块顺序执行 `on_create`，通过各模块独立 ORM 导出完整初始四字段文档并同步写入 MongoDB（fail-closed）。
---@return boolean ok
---@return any? err
function Player:create_initial_doc()
    local now = clock.now()
    local account = self.data and self.data.account or ""
    local init_name = self.data and self.data.name or ""
    self.data = self.save_schema.PlayerSave.new(fill_schema_defaults(self.save_schema.PlayerSave, {
        account = account,
        name = init_name,
        created_at = now,
        last_login_at = now,
        last_day_index = calendar.day_index(now, self.config.calendar),
        last_week_index = calendar.week_index(now, self.config.calendar),
        applied_migrations = premarked_migrations(),
    }))

    for i = 1, #self.registry.order do
        local entry = self.registry.order[i]
        local mod = self.modules[entry.name]
        if entry.schema ~= nil then
            local mod_schema = self.save_schema[entry.schema]
            mod.data = mod_schema.new(fill_schema_defaults(mod_schema, {}))
        else
            mod.data = nil
        end
    end

    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        local mod = self.modules[name]
        local ok_create, create_err = xpcall(mod.on_create, debug.traceback, mod)
        if not ok_create then
            log.failure(
                "player",
                "on_create",
                string.format("player_id=%s module=%s err=%s", self.player_id, name, tostring(create_err))
            )
            return false, create_err
        end
    end

    local ok_export, doc = xpcall(function()
        local data_out = orm.export(self.data)
        local mods_out = {}
        for i = 1, #self.registry.order do
            local entry = self.registry.order[i]
            if entry.schema ~= nil then
                local mod = self.modules[entry.name]
                mods_out[entry.name] = orm.export(mod.data)
            end
        end
        return {
            player_id = self.player_id,
            _save_seq = 0,
            data = data_out,
            modules = mods_out,
        }
    end, debug.traceback)
    if not ok_export then
        log.failure(
            "player",
            "create_export",
            string.format("player_id=%s err=%s", self.player_id, tostring(doc))
        )
        return false, doc
    end

    local code, count = network_rpc.call_no_timeout(self.db_addr, "insert", "players", doc)
    if code ~= base_error.succ or count ~= 1 then
        log.failure(
            "player",
            "create_insert",
            string.format("player_id=%s code=%s count=%s", self.player_id, tostring(code), tostring(count))
        )
        return false, "insert player document failed"
    end

    orm.clear_dirty(self.data)
    for i = 1, #self.registry.order do
        local entry = self.registry.order[i]
        if entry.schema ~= nil then
            orm.clear_dirty(self.modules[entry.name].data)
        end
    end
    self.save_seq = 0
    self.db_write_unconfirmed = false
    self.pending_save = nil
    self.need_full_rewrite = false
    return true
end

---从已有 MongoDB 四字段文档（`player_id` / `_save_seq` / `data` / `modules`）加载玩家：
---依次执行：1) 原始迁移 `apply_raw`；2) 按 schema 补齐缺失字段零值 + ORM 加载；3) 业务迁移 `apply`；4) `on_load` / `on_create`。
---任一环节异常均 fail-closed 拒绝登录并告警，绝不覆盖原档；跑过任何迁移或为老档新建模块时置 `need_full_rewrite` 于下次存盘整份重写。
---@param doc table
---@return boolean ok
---@return any? err
function Player:load(doc)
    assert(type(doc) == "table", "玩家存档文档必须是 table")
    local now = clock.now()

    local raw_doc = {}
    for k, v in pairs(doc) do
        if k ~= "_id" and k ~= "player_id" and k ~= "_save_seq" then
            raw_doc[k] = type(v) == "table" and table.deep_copy(v) or v
        end
    end

    if raw_doc.data ~= nil and type(raw_doc.data) ~= "table" then
        local err_msg = string.format("orm load failed player_id=%s module=_player err=data payload must be table",
            self.player_id)
        log.failure("player", "load", err_msg)
        alert.emit("player", "load_failed", err_msg, { player_id = self.player_id, module = "_player" })
        return false, "data payload must be table"
    end
    if raw_doc.modules ~= nil and type(raw_doc.modules) ~= "table" then
        local err_msg = string.format("orm load failed player_id=%s module=_player err=modules payload must be table",
            self.player_id)
        log.failure("player", "load", err_msg)
        alert.emit("player", "load_failed", err_msg, { player_id = self.player_id, module = "_player" })
        return false, "modules payload must be table"
    end

    if raw_doc.data == nil then
        raw_doc.data = {}
    end
    if raw_doc.modules == nil then
        raw_doc.modules = {}
    end

    local raw_data = raw_doc.data
    if raw_data.account == nil then
        raw_data.account = self.data and self.data.account or ""
    end
    if raw_data.created_at == nil then
        raw_data.created_at = now
    end
    if raw_data.last_login_at == nil then
        raw_data.last_login_at = 0
    end
    if raw_data.last_day_index == nil then
        local base_ts = type(raw_data.created_at) == "number" and raw_data.created_at or now
        raw_data.last_day_index = calendar.day_index(base_ts, self.config.calendar)
    end
    if raw_data.last_week_index == nil then
        local base_ts = type(raw_data.created_at) == "number" and raw_data.created_at or now
        raw_data.last_week_index = calendar.week_index(base_ts, self.config.calendar)
    end

    -- 1) 原始迁移（补齐通用零值与 ORM 加载之前，保留缺失字段判定语义）
    local ok_raw, raw_applied_ids, failed_raw_id, raw_err =
        Migrations.apply_raw(self.player_id, raw_doc, Migrations.list)
    if not ok_raw then
        local err_msg = string.format(
            "raw migration failed player_id=%s id=%s err=%s",
            self.player_id,
            tostring(failed_raw_id),
            tostring(raw_err)
        )
        log.failure("player", "load_raw_migration", err_msg)
        alert.emit("player", "load_failed", err_msg, { player_id = self.player_id })
        return false, raw_err
    end

    for k in pairs(raw_doc) do
        if k ~= "data" and k ~= "modules" then
            local err_msg = string.format(
                "orm load failed player_id=%s err=unexpected top-level field: %s",
                self.player_id,
                tostring(k)
            )
            log.failure("player", "load", err_msg)
            alert.emit("player", "load_failed", err_msg, { player_id = self.player_id })
            return false, "unexpected top-level field: " .. tostring(k)
        end
    end
    if type(raw_doc.data) ~= "table" or type(raw_doc.modules) ~= "table" then
        local err_msg = string.format("orm load failed player_id=%s err=data/modules must be table", self.player_id)
        log.failure("player", "load", err_msg)
        alert.emit("player", "load_failed", err_msg, { player_id = self.player_id })
        return false, "data/modules must be table"
    end

    -- 2) 按 schema 补齐缺失零值并执行 ORM 加载（均在 xpcall 内执行，坏档走统一告警与拒登）
    local ok_top, new_top_data = xpcall(function()
        fill_schema_defaults(self.save_schema.PlayerSave, raw_doc.data)
        return self.save_schema.PlayerSave.new(raw_doc.data)
    end, debug.traceback)
    if not ok_top then
        local err_msg = string.format("orm load failed player_id=%s module=_player err=%s", self.player_id,
            tostring(new_top_data))
        log.failure("player", "load", err_msg)
        alert.emit("player", "load_failed", err_msg, { player_id = self.player_id, module = "_player" })
        return false, new_top_data
    end

    local raw_modules = raw_doc.modules
    local new_mod_data = {}
    local created_modules = {}
    for i = 1, #self.registry.order do
        local entry = self.registry.order[i]
        if entry.schema ~= nil then
            local mod_schema = self.save_schema[entry.schema]
            local mod_raw = raw_modules[entry.name]
            if mod_raw == nil then
                local ok_m, loaded_m = xpcall(function()
                    return mod_schema.new(fill_schema_defaults(mod_schema, {}))
                end, debug.traceback)
                if not ok_m then
                    local err_msg = string.format(
                        "orm load failed player_id=%s module=%s err=%s",
                        self.player_id,
                        entry.name,
                        tostring(loaded_m)
                    )
                    log.failure("player", "load", err_msg)
                    alert.emit("player", "load_failed", err_msg, {
                        player_id = self.player_id,
                        module = entry.name,
                    })
                    return false, loaded_m
                end
                new_mod_data[entry.name] = loaded_m
                created_modules[entry.name] = true
            else
                if type(mod_raw) ~= "table" then
                    local err_msg = string.format(
                        "orm load failed player_id=%s module=%s err=module payload must be table",
                        self.player_id,
                        entry.name
                    )
                    log.failure("player", "load", err_msg)
                    alert.emit("player", "load_failed", err_msg, {
                        player_id = self.player_id,
                        module = entry.name,
                    })
                    return false, "module payload must be table"
                end
                local ok_m, loaded_m = xpcall(function()
                    fill_schema_defaults(mod_schema, mod_raw)
                    return mod_schema.new(mod_raw)
                end, debug.traceback)
                if not ok_m then
                    local err_msg = string.format(
                        "orm load failed player_id=%s module=%s err=%s",
                        self.player_id,
                        entry.name,
                        tostring(loaded_m)
                    )
                    log.failure("player", "load", err_msg)
                    alert.emit("player", "load_failed", err_msg, {
                        player_id = self.player_id,
                        module = entry.name,
                    })
                    return false, loaded_m
                end
                new_mod_data[entry.name] = loaded_m
            end
        end
    end

    local prev_data = self.data
    local prev_mod_data = {}
    self.data = new_top_data
    for i = 1, #self.registry.order do
        local entry = self.registry.order[i]
        local mod = self.modules[entry.name]
        prev_mod_data[entry.name] = mod.data
        mod.data = entry.schema ~= nil and new_mod_data[entry.name] or nil
    end

    local function rollback_loaded()
        self.data = prev_data
        for j = 1, #self.registry.order do
            local e = self.registry.order[j]
            self.modules[e.name].data = prev_mod_data[e.name]
        end
    end

    -- 3) 业务迁移（ORM 加载后、on_load / on_create 之前，保证缓存构建读到迁移后最新数据）
    local ok_mig, applied_mig, failed_mig, mig_err = Migrations.apply(self, Migrations.list)
    if not ok_mig then
        rollback_loaded()
        local err_msg = string.format(
            "business migration failed player_id=%s id=%s err=%s",
            self.player_id,
            tostring(failed_mig),
            tostring(mig_err)
        )
        log.failure("player", "load_migration", err_msg)
        alert.emit("player", "load_failed", err_msg, {
            player_id = self.player_id,
            migration = failed_mig,
        })
        return false, mig_err or ("migration failed: " .. tostring(failed_mig))
    end

    -- 4) on_load / on_create
    for i = 1, #self.registry.order do
        local entry = self.registry.order[i]
        local name = entry.name
        local mod = self.modules[name]
        local hook = created_modules[name] and "on_create" or "on_load"
        local fn = mod[hook]
        if type(fn) == "function" then
            local ok_hook, hook_err = xpcall(fn, debug.traceback, mod)
            if not ok_hook then
                rollback_loaded()
                local err_msg = string.format(
                    "player_id=%s module=%s hook=%s err=%s",
                    self.player_id,
                    name,
                    hook,
                    tostring(hook_err)
                )
                log.failure("player", "load", err_msg)
                alert.emit("player", "load_failed", err_msg, {
                    player_id = self.player_id,
                    module = name,
                    hook = hook,
                })
                return false, hook_err
            end
        end
    end

    local has_created_modules = next(created_modules) ~= nil
    local need_rewrite = (#raw_applied_ids > 0) or (applied_mig > 0) or has_created_modules
    self.save_seq = (type(doc._save_seq) == "number" and math.tointeger(doc._save_seq)) or 0
    self.db_write_unconfirmed = false
    self.pending_save = nil
    self.pending_mails = {}
    self.need_full_rewrite = need_rewrite
    if need_rewrite then
        self.need_immediate_save = true
    end
    return true
end

---@return boolean
function Player:_has_orm_dirty()
    if self.data ~= nil and orm.is_dirty(self.data) then
        return true
    end
    for i = 1, #self.registry.order do
        local entry = self.registry.order[i]
        if entry.schema ~= nil then
            local mod = self.modules[entry.name]
            if mod and mod.data ~= nil and orm.is_dirty(mod.data) then
                return true
            end
        end
    end
    return false
end

---在玩家串行队列内同步采集各独立 ORM 根对象增量（或迁移后的整份重写）与附属提交状态，单模块异常经 `xpcall` 隔离，不产生任何让出。
---@return game.SaveSnapshot
function Player:_build_save_snapshot()
    self.resave_after_flight = false
    self.need_immediate_save = false

    -- 存在前序未确认交接的待交接增量时优先续传（保留原 seq，绝不跨批合并或丢弃未交接数据）。
    if self.pending_save ~= nil then
        local pending = self.pending_save
        if
            self:_has_orm_dirty()
            or self.need_full_rewrite
            or #self.claimed_inbox_ids > #pending.done_ids
            or #self.pending_mails > #pending.pending_mails
        then
            self.resave_after_flight = true
        end
        return {
            seq = pending.seq,
            pending = pending,
            update = pending.update,
            done_ids = pending.done_ids,
            pending_mails = pending.pending_mails,
            failed_modules = {},
            partial_error = nil,
        }
    end

    -- 跑过任何迁移后整份导出，用 `$set data`、`$set modules` 一次性重写，避免增量路径冲突（MongoDB 40 号错误）。
    if self.need_full_rewrite then
        local ok_exp, exported_data, exported_mods = xpcall(function()
            local d_out = orm.export(self.data)
            local m_out = {}
            for i = 1, #self.registry.order do
                local entry = self.registry.order[i]
                if entry.schema ~= nil then
                    local mod = self.modules[entry.name]
                    m_out[entry.name] = orm.export(mod.data)
                end
            end
            return d_out, m_out
        end, debug.traceback)
        if not ok_exp then
            local err_msg = string.format(
                "full rewrite export failed player_id=%s err=%s",
                self.player_id,
                tostring(exported_data)
            )
            log.failure("player", "full_rewrite", err_msg)
            alert.emit("player", "module_save_failed", err_msg, {
                player_id = self.player_id,
                module = "_full_rewrite",
            })
            return {
                seq = nil,
                pending = nil,
                update = nil,
                done_ids = {},
                pending_mails = {},
                failed_modules = { "_full_rewrite" },
                partial_error = "full rewrite export failed: " .. tostring(exported_data),
            }
        end

        orm.clear_dirty(self.data)
        for i = 1, #self.registry.order do
            local entry = self.registry.order[i]
            if entry.schema ~= nil then
                orm.clear_dirty(self.modules[entry.name].data)
            end
        end
        self.need_full_rewrite = false

        local done_ids = {}
        local pending_mails = {}
        for i = 1, #self.claimed_inbox_ids do
            done_ids[i] = self.claimed_inbox_ids[i]
        end
        for i = 1, #self.pending_mails do
            pending_mails[i] = self.pending_mails[i]
        end

        local update = {
            ["$set"] = {
                data = exported_data,
                modules = exported_mods,
            },
        }
        self.save_seq = self.save_seq + 1
        local seq = self.save_seq
        local pending = {
            seq = seq,
            update = update,
            done_ids = done_ids,
            pending_mails = pending_mails,
        }
        self.pending_save = pending
        return {
            seq = seq,
            pending = pending,
            update = update,
            done_ids = done_ids,
            pending_mails = pending_mails,
            failed_modules = {},
            partial_error = nil,
        }
    end

    local merged_set = {}
    local merged_unset = {}
    local failed_modules = {}

    if self.data ~= nil and orm.is_dirty(self.data) then
        local ok_top, dirty_or_err, patch = xpcall(orm.commit_mongo, debug.traceback, self.data, PLAIN_COMMIT_OPTS)
        if ok_top then
            if dirty_or_err == true and type(patch) == "table" then
                merge_orm_patch(merged_set, merged_unset, "data.", patch)
            end
        else
            failed_modules[#failed_modules + 1] = "_player"
            local err_msg = string.format(
                "module commit_mongo failed player_id=%s module=_player err=%s",
                self.player_id,
                tostring(dirty_or_err)
            )
            log.failure("player", "commit_mongo", err_msg)
            alert.emit("player", "module_save_failed", err_msg, {
                player_id = self.player_id,
                module = "_player",
            })
        end
    end

    for i = 1, #self.registry.order do
        local entry = self.registry.order[i]
        if entry.schema ~= nil then
            local name = entry.name
            local mod = self.modules[name]
            if mod and mod.data ~= nil and orm.is_dirty(mod.data) then
                local ok_m, dirty_or_err, patch = xpcall(orm.commit_mongo, debug.traceback, mod.data, PLAIN_COMMIT_OPTS)
                if ok_m then
                    if dirty_or_err == true and type(patch) == "table" then
                        merge_orm_patch(merged_set, merged_unset, "modules." .. name .. ".", patch)
                    end
                else
                    failed_modules[#failed_modules + 1] = name
                    local err_msg = string.format(
                        "module commit_mongo failed player_id=%s module=%s err=%s",
                        self.player_id,
                        name,
                        tostring(dirty_or_err)
                    )
                    log.failure("player", "commit_mongo", err_msg)
                    alert.emit("player", "module_save_failed", err_msg, {
                        player_id = self.player_id,
                        module = name,
                    })
                end
            end
        end
    end

    local update = {}
    if next(merged_set) ~= nil then
        update["$set"] = merged_set
    end
    if next(merged_unset) ~= nil then
        update["$unset"] = merged_unset
    end
    if next(update) == nil then
        update = nil
    end

    local partial_error = nil
    if #failed_modules > 0 then
        partial_error = "module commit_mongo failed: " .. table.concat(failed_modules, ",")
    end

    -- 存在任意模块采集异常时：正常模块仍合并为一次存档继续落盘，但保守阻断本批需要完整确认的特殊业务（收件箱翻 done/待发邮件）。
    local done_ids = {}
    local pending_mails = {}
    if partial_error == nil then
        for i = 1, #self.claimed_inbox_ids do
            done_ids[i] = self.claimed_inbox_ids[i]
        end
        for i = 1, #self.pending_mails do
            pending_mails[i] = self.pending_mails[i]
        end
    end

    local seq = nil
    local pending = nil
    if update ~= nil then
        self.save_seq = self.save_seq + 1
        seq = self.save_seq
        pending = {
            seq = seq,
            update = update,
            done_ids = done_ids,
            pending_mails = pending_mails,
        }
        self.pending_save = pending
    end

    return {
        seq = seq,
        pending = pending,
        update = update,
        done_ids = done_ids,
        pending_mails = pending_mails,
        failed_modules = failed_modules,
        partial_error = partial_error,
    }
end

---尝试启动一次非阻塞周期存盘：若已有在途存盘或无脏数据则返回 `nil`。
---调用方必须在 `keyed_queue` 内调用本方法，并在退出队列后立即调用 `commit_save_snapshot(snapshot)`。
---@return game.SaveSnapshot?
function Player:begin_async_save()
    if self.saving or not self:has_dirty() then
        return nil
    end
    local snapshot = self:_build_save_snapshot()
    self.saving = true
    return snapshot
end

---@param snapshot game.SaveSnapshot
---@param status string?
---@param reason any
function Player:_record_unconfirmed_special_ops(snapshot, status, reason)
    if #snapshot.done_ids > 0 then
        self.claimed_inbox_ids = remove_claimed_ids(self.claimed_inbox_ids, snapshot.done_ids)
        local msg = string.format(
            "存档确认结果未知或失败，收件箱暂保留 claimed 待核实 player_id=%s op_ids=%s status=%s",
            self.player_id,
            table.concat(snapshot.done_ids, ","),
            tostring(status)
        )
        audit.emit("inbox_save_unknown", {
            player_id = self.player_id,
            op_ids = snapshot.done_ids,
            status = status,
            reason = reason,
        })
        log.failure("player", "inbox_save_unknown", msg)
        alert.emit("player", "inbox_save_unknown", msg, {
            player_id = self.player_id,
            status = status,
        })
    end
    if #snapshot.pending_mails > 0 then
        local taken_set = {}
        local biz_ids = {}
        for i = 1, #snapshot.pending_mails do
            local m = snapshot.pending_mails[i]
            taken_set[m] = true
            if m.biz_id ~= nil then
                biz_ids[#biz_ids + 1] = m.biz_id
            end
        end
        local remaining = {}
        for i = 1, #self.pending_mails do
            local item = self.pending_mails[i]
            if not taken_set[item] then
                remaining[#remaining + 1] = item
            end
        end
        self.pending_mails = remaining
        local msg = string.format(
            "存档确认结果未知或失败，本批待发邮件未发送待人工核实 player_id=%s biz_ids=%s status=%s",
            self.player_id,
            table.concat(biz_ids, ","),
            tostring(status)
        )
        audit.emit("mail_save_unknown", {
            player_id = self.player_id,
            pending_mail_count = #snapshot.pending_mails,
            pending_mail_biz_ids = biz_ids,
            status = status,
            reason = reason,
        })
        log.failure("player", "mail_save_unknown", msg)
        alert.emit("player", "mail_save_unknown", msg, {
            player_id = self.player_id,
            biz_ids = biz_ids,
            status = status,
        })
    end
end

---提交一份已采集的存盘快照（通过 `Database:save_player` / `flush_player` 落盘或交接）：
---普通存档（`wait_commit = false`）在 Database 确认接管后即释放 `pending_save`；
---涉及改名、收件箱翻 `done` 或待发邮件的批次强制确认落库（含无新 ORM 增量时同步等待前序批次落库）。
---@param snapshot game.SaveSnapshot
---@param opts { wait_commit?: boolean }?
---@return boolean ok
---@return any? err
---@return { status?: string, accepted?: boolean, committed?: boolean, unknown?: boolean, partial_error?: string }? detail
function Player:commit_save_snapshot(snapshot, opts)
    local _guard <close> = setmetatable({ player = self }, SAVE_GUARD_MT)
    local _ = _guard

    local need_confirm = #snapshot.done_ids > 0 or #snapshot.pending_mails > 0
    local wait_commit = need_confirm or (type(opts) == "table" and opts.wait_commit == true)

    local wrote_fields = snapshot.update ~= nil
    local save_status = "committed"
    local committed = true
    local accepted = true

    if wrote_fields then
        local code, res = network_rpc.call_no_timeout(
            self.db_addr,
            "save_player",
            self.player_id,
            snapshot.seq,
            snapshot.update,
            wait_commit
        )
        local res_tbl = type(res) == "table" and res or nil
        local status = res_tbl and res_tbl.status or nil
        accepted = code == base_error.succ and res_tbl ~= nil and res_tbl.accepted == true
        committed = code == base_error.succ and res_tbl ~= nil and res_tbl.committed == true

        if accepted and snapshot.pending ~= nil and self.pending_save == snapshot.pending then
            -- Database 已接管该批 ORM 增量（含后续确定性隔离或确认超时场景），释放 Agent 侧副本避免双层重复持有。
            self.pending_save = nil
        end

        if committed then
            self.db_write_unconfirmed = false
        elseif accepted then
            self.db_write_unconfirmed = true
        end

        local ok_handoff = wait_commit and committed or (not wait_commit and accepted)
        if not ok_handoff then
            if self.agent and self.agent._record_save then
                self.agent:_record_save(false)
            end
            local reason = (res_tbl and (res_tbl.reason or res_tbl.error)) or tostring(res)
            local err = string.format(
                "save_player failed player_id=%s code=%s status=%s reason=%s",
                self.player_id,
                tostring(code),
                tostring(status),
                tostring(reason)
            )
            log.failure("player", "save", err)

            if accepted then
                self:_record_unconfirmed_special_ops(snapshot, status, reason)
                return false, err, {
                    status = status,
                    accepted = true,
                    committed = false,
                    unknown = status == "unknown" or nil,
                    partial_error = snapshot.partial_error,
                }
            end

            if type(snapshot.pending_mails) == "table" and #snapshot.pending_mails > 0 then
                local biz_ids = {}
                for i = 1, #snapshot.pending_mails do
                    local m = snapshot.pending_mails[i]
                    if m.biz_id ~= nil then
                        biz_ids[#biz_ids + 1] = m.biz_id
                    end
                end
                audit.emit("player_save_failed", {
                    player_id = self.player_id,
                    code = code,
                    status = status,
                    reason = reason,
                    pending_mail_count = #snapshot.pending_mails,
                    pending_mail_biz_ids = biz_ids,
                })
            end
            return false, err, {
                status = status,
                accepted = false,
                committed = false,
                unknown = status == "unknown" or nil,
                partial_error = snapshot.partial_error,
            }
        end
        save_status = status or (committed and "committed" or "accepted")
    elseif wait_commit and self.db_write_unconfirmed and snapshot.partial_error == nil then
        -- 无新 ORM 增量但存在已交接未确认落库的普通批次：确认前必须等待 Database 排空前序批次。
        local f_code, f_res = network_rpc.call_no_timeout(self.db_addr, "flush_player", self.player_id)
        local f_tbl = type(f_res) == "table" and f_res or nil
        local f_status = f_tbl and f_tbl.status or nil
        committed = f_code == base_error.succ and f_tbl ~= nil and f_tbl.committed == true
        if committed then
            self.db_write_unconfirmed = false
            save_status = f_status or "committed"
        else
            if self.agent and self.agent._record_save then
                self.agent:_record_save(false)
            end
            local reason = (f_tbl and (f_tbl.reason or f_tbl.error)) or tostring(f_res)
            local err = string.format(
                "flush_player failed player_id=%s code=%s status=%s reason=%s",
                self.player_id,
                tostring(f_code),
                tostring(f_status),
                tostring(reason)
            )
            log.failure("player", "save", err)
            self:_record_unconfirmed_special_ops(snapshot, f_status, reason)
            return false, err, {
                status = f_status,
                accepted = true,
                committed = false,
                unknown = f_status == "unknown" or nil,
            }
        end
    end

    if snapshot.pending ~= nil and self.pending_save == snapshot.pending then
        self.pending_save = nil
    end

    if snapshot.partial_error ~= nil then
        -- 正常模块已按本次快照落盘或交接，但不确认需要完整一致的特殊业务。
        if self.agent and self.agent._record_save then
            self.agent:_record_save(false)
        end
        return false, snapshot.partial_error, {
            status = save_status,
            accepted = accepted,
            committed = committed,
            partial_error = snapshot.partial_error,
        }
    end

    -- 玩家档成功落盘后，将本批已认领的收件箱条目翻为终态 done（核对实际更新数，部分匹配绝不审计成全部成功）。
    if #snapshot.done_ids > 0 then
        local expected_done = #snapshot.done_ids
        local ok_done, done_res, done_err = pcall(inbox.mark_done, snapshot.done_ids, self.db_addr)
        if ok_done and type(done_res) == "number" and done_res == expected_done then
            self.claimed_inbox_ids = remove_claimed_ids(self.claimed_inbox_ids, snapshot.done_ids)
            audit.emit("inbox_done", {
                player_id = self.player_id,
                op_ids = snapshot.done_ids,
                expected = expected_done,
                updated = done_res,
                count = done_res,
            })
        elseif ok_done and type(done_res) == "number" then
            -- 玩家档已落盘，绝不重复应用；但部分条目未匹配（可能已过期或被外部修改），如实记部分匹配审计与告警。
            self.claimed_inbox_ids = remove_claimed_ids(self.claimed_inbox_ids, snapshot.done_ids)
            local msg = string.format(
                "收件箱标记 done 数量不匹配（玩家档已落盘且不会重复应用） player_id=%s expected=%d updated=%d op_ids=%s",
                self.player_id,
                expected_done,
                done_res,
                table.concat(snapshot.done_ids, ",")
            )
            audit.emit("inbox_done_partial", {
                player_id = self.player_id,
                op_ids = snapshot.done_ids,
                expected = expected_done,
                updated = done_res,
            })
            log.failure("player", "inbox_done_partial", msg)
            alert.emit("player", "inbox_done_partial", msg, {
                player_id = self.player_id,
                expected = expected_done,
                updated = done_res,
            })
        else
            -- 玩家档已成功落盘且收件箱条目已原子认领，标记 done 失败绝不会导致重复应用；
            -- 解耦玩家存盘结果：清理内存队列、写审计与告警交人工核实，不阻断改名、本批发信或玩家卸载。
            self.claimed_inbox_ids = remove_claimed_ids(self.claimed_inbox_ids, snapshot.done_ids)
            local err = (not ok_done and done_res) or done_err or "inbox mark_done failed"
            local msg = string.format(
                "收件箱标记 done 失败（玩家档已落盘且不会重复应用，请按 inbox_stuck 核实） player_id=%s expected=%d op_ids=%s err=%s",
                self.player_id,
                expected_done,
                table.concat(snapshot.done_ids, ","),
                tostring(err)
            )
            audit.emit("inbox_done_failed", {
                player_id = self.player_id,
                op_ids = snapshot.done_ids,
                expected = expected_done,
                error = tostring(err),
            })
            log.failure("player", "inbox_done_failed", msg)
            alert.emit("player", "inbox_done_failed", msg, {
                player_id = self.player_id,
                expected = expected_done,
            })
        end
    end

    -- 玩家档明确落盘成功后，仅取走本批待发邮件并向 `.mail` 尝试发送一次；
    -- 在途存盘期间新入队的邮件留在 `self.pending_mails` 等待下一批落盘后再发；失败或超时留痕告警，绝不自动重投。
    local dispatched_any = false
    if type(snapshot.pending_mails) == "table" and #snapshot.pending_mails > 0 then
        local taken_set = {}
        for i = 1, #snapshot.pending_mails do
            taken_set[snapshot.pending_mails[i]] = true
        end
        local remaining = {}
        for i = 1, #self.pending_mails do
            local item = self.pending_mails[i]
            if not taken_set[item] then
                remaining[#remaining + 1] = item
            end
        end
        self.pending_mails = remaining

        for i = 1, #snapshot.pending_mails do
            local m = snapshot.pending_mails[i]
            local m_code, m_doc = network_rpc.call_no_timeout(self.mail_addr, "send", self.player_id, m)
            if m_code == base_error.succ and type(m_doc) == "table" then
                dispatched_any = true
            else
                local err_msg = string.format(
                    "pending mail send failed player_id=%s biz_id=%s code=%s",
                    self.player_id,
                    tostring(m.biz_id or ""),
                    tostring(m_code)
                )
                audit.emit("mail_dispatch_failed", {
                    player_id = self.player_id,
                    biz_id = m.biz_id,
                    title = m.title,
                    attachments = m.attachments,
                    source = m.source or "system",
                    ttl_sec = m.ttl_sec or mail.DEFAULT_TTL_SEC,
                    code = m_code,
                    outcome = "unknown",
                })
                log.failure("player", "mail_dispatch", err_msg)
                alert.emit("player", "mail_dispatch_failed", err_msg, {
                    player_id = self.player_id,
                    biz_id = m.biz_id,
                    code = m_code,
                })
            end
        end
    end

    if
        (wrote_fields or #snapshot.done_ids > 0 or dispatched_any)
        and self.agent
        and self.agent._record_save
    then
        self.agent:_record_save(true)
    end

    return true, nil, { status = save_status, accepted = true, committed = committed }
end

---同步等待在途存盘完成后将当前全部脏数据落库（默认 `wait_commit = true`，要求确认落库，含等待前序已交接批次；
---下线与关服场景可经 `handoff_save()` 传 `wait_commit = false`，由 Database 接管后即返回，且单模块采集异常不阻塞释放）。
---@param opts { wait_commit?: boolean }?
---@return boolean ok
---@return any? err
---@return { status?: string, accepted?: boolean, committed?: boolean, unknown?: boolean, partial_error?: string }? detail
function Player:flush_save(opts)
    local wait_commit = opts == nil or opts.wait_commit ~= false
    while self.saving do
        local co = coroutine.running()
        self.save_waiters[#self.save_waiters + 1] = co
        skynet.wait(co)
    end
    local confirmed_db = false
    while self:has_dirty() do
        local snapshot = self:_build_save_snapshot()
        self.saving = true
        local ok, err, detail = self:commit_save_snapshot(snapshot, { wait_commit = wait_commit })
        if snapshot.partial_error ~= nil then
            -- 单模块采集异常：下线/关服交接模式只要正常模块已交接成功（或无正常增量），跳过异常模块并告警，绝不阻塞玩家释放与关服；
            -- 特殊业务确认模式必须返回失败，禁止误确认改名/收件箱/待发邮件。
            if not wait_commit and (snapshot.update == nil or (type(detail) == "table" and detail.accepted == true)) then
                if #self.claimed_inbox_ids > 0 or #self.pending_mails > 0 then
                    local leftover_ids = {}
                    for i = 1, #self.claimed_inbox_ids do
                        leftover_ids[i] = self.claimed_inbox_ids[i]
                    end
                    local leftover_mails = {}
                    for i = 1, #self.pending_mails do
                        leftover_mails[i] = self.pending_mails[i]
                    end
                    self:_record_unconfirmed_special_ops({
                        done_ids = leftover_ids,
                        pending_mails = leftover_mails,
                    }, "partial_error", snapshot.partial_error)
                end
                local msg = string.format(
                    "下线或关服交接跳过采集异常模块，正常模块已安全交接 player_id=%s err=%s",
                    self.player_id,
                    tostring(snapshot.partial_error)
                )
                log.failure("player", "handoff_partial_save", msg)
                alert.emit("player", "handoff_partial_save", msg, {
                    player_id = self.player_id,
                    failed_modules = snapshot.failed_modules,
                })
                return true
            end
            return false, err, detail
        end
        if not ok then
            if not wait_commit and type(detail) == "table" and detail.accepted == true then
                -- 下线/关服交接模式下，Database 已接管 ORM 增量（仅特殊业务确认超时未知并已留痕清队），继续排空剩余变更。
            else
                return false, err, detail
            end
        elseif wait_commit and type(detail) == "table" and detail.committed == true then
            confirmed_db = true
        end
    end

    if wait_commit and not confirmed_db and self.db_write_unconfirmed then
        local f_code, f_res = network_rpc.call_no_timeout(self.db_addr, "flush_player", self.player_id)
        local f_tbl = type(f_res) == "table" and f_res or nil
        local f_status = f_tbl and f_tbl.status or nil
        local committed = f_code == base_error.succ and f_tbl ~= nil and f_tbl.committed == true
        if not committed then
            local reason = (f_tbl and (f_tbl.reason or f_tbl.error)) or tostring(f_res)
            local err = string.format(
                "flush_player failed player_id=%s code=%s status=%s reason=%s",
                self.player_id,
                tostring(f_code),
                tostring(f_status),
                tostring(reason)
            )
            log.failure("player", "save", err)
            return false, err, {
                status = f_status,
                accepted = true,
                committed = false,
                unknown = f_status == "unknown" or nil,
            }
        end
        self.db_write_unconfirmed = false
    end

    return true
end

---下线与关服专用存盘交接：普通变更由 Database 确认接管即完成，允许数据库暂不可用时安全释放玩家对象。
---@return boolean ok
---@return any? err
function Player:handoff_save()
    return self:flush_save({ wait_commit = false })
end

---按注册顺序调用所有模块的生命周期钩子（单模块异常隔离，不中断其余模块）。
---@param hook_name string
---@param ... any
function Player:call_hook(hook_name, ...)
    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        local mod = self.modules[name]
        local fn = mod and mod[hook_name]
        if type(fn) == "function" then
            local ok, err = xpcall(fn, debug.traceback, mod, ...)
            if not ok then
                log.failure(
                    "player",
                    hook_name,
                    string.format("player_id=%s module=%s err=%s", self.player_id, name, tostring(err))
                )
            end
        end
    end
end

---O(1) 逻辑跨天/跨周检查；若跨天则触发全部模块 `on_new_day` 并向在线客户端推送 `NewDayPush`。
---@return boolean rolled_day
---@return boolean rolled_week
function Player:check_rollover()
    local now = clock.now()
    local cur_day = calendar.day_index(now, self.config.calendar)
    local cur_week = calendar.week_index(now, self.config.calendar)
    local last_day = self.data.last_day_index or 0
    local last_week = self.data.last_week_index or 0
    if cur_day <= last_day and cur_week <= last_week then
        return false, false
    end

    local rolled_day = false
    local rolled_week = false

    if cur_day > last_day then
        local prev_day = last_day
        self.data.last_day_index = cur_day
        rolled_day = true
        self:call_hook("on_new_day", prev_day, cur_day)
        self.events:emit("new_day", { prev_day = prev_day, cur_day = cur_day, delta = 1 })
        if self:can_push() then
            self:send_push("NewDayPush", {
                server_time = clock.now_ms(),
                day_index = cur_day,
            })
        end
    end

    if cur_week > last_week then
        local prev_week = last_week
        self.data.last_week_index = cur_week
        rolled_week = true
        self:call_hook("on_new_week", prev_week, cur_week)
        self.events:emit("new_week", { prev_week = prev_week, cur_week = cur_week, delta = 1 })
    end

    return rolled_day, rolled_week
end

---同步在内存中应用已原子认领的收件箱条目：
---认领成功记入 `claimed_inbox_ids` 并写 `inbox_applied` 审计日志，等待存盘成功后翻为 `"done"`；
---无模块认领或执行抛错的条目收集至 `failed_ops` 并写 `inbox_failed` 审计日志与错误日志，供调用方标记 `"failed"`。
---@param ops table[]?
---@return integer applied_count
---@return game.FailedInboxOp[] failed_ops
function Player:apply_claimed_inbox_ops(ops)
    ---@type game.FailedInboxOp[]
    local failed_ops = {}
    if type(ops) ~= "table" or #ops == 0 then
        return 0, failed_ops
    end

    local applied_count = 0
    for i = 1, #ops do
        local op = ops[i]
        local op_id = op and (op._id or op.id)
        if type(op_id) == "string" and op_id ~= "" then
            local kind = type(op.kind) == "string" and op.kind or ""
            local handled = false
            local fail_err = nil
            for m = 1, #self.registry.order do
                local name = self.registry.order[m].name
                local mod = self.modules[name]
                local fn = mod and mod.on_inbox
                if type(fn) == "function" then
                    local ok_op, res, res_err = xpcall(fn, debug.traceback, mod, op)
                    if not ok_op or ((res == false or res == nil) and res_err ~= nil) then
                        local reason = not ok_op and tostring(res) or tostring(res_err)
                        fail_err = string.format("module=%s err=%s", name, reason)
                        log.failure(
                            "player",
                            "on_inbox",
                            string.format(
                                "player_id=%s module=%s op_id=%s kind=%s err=%s",
                                self.player_id,
                                name,
                                op_id,
                                tostring(op.kind),
                                reason
                            )
                        )
                        break
                    end
                    if res == true then
                        handled = true
                        break
                    end
                end
            end

            if handled and fail_err == nil then
                self.claimed_inbox_ids[#self.claimed_inbox_ids + 1] = op_id
                applied_count = applied_count + 1
                audit.emit("inbox_applied", {
                    player_id = self.player_id,
                    op_id = op_id,
                    kind = kind,
                })
            else
                if fail_err == nil then
                    fail_err = "unhandled inbox kind: " .. tostring(op.kind)
                    log.failure(
                        "player",
                        "on_inbox",
                        string.format(
                            "未找到处理该收件箱消息的模块 player_id=%s op_id=%s kind=%s",
                            self.player_id,
                            op_id,
                            tostring(op.kind)
                        )
                    )
                end
                failed_ops[#failed_ops + 1] = {
                    op_id = op_id,
                    kind = kind,
                    error = fail_err,
                }
                audit.emit("inbox_failed", {
                    player_id = self.player_id,
                    op_id = op_id,
                    kind = kind,
                    error = fail_err,
                })
            end
        end
    end
    return applied_count, failed_ops
end

---@return boolean
function Player:can_push()
    return not self.logged_out and (self.state == "online" or self.state == "grace")
end

---@return boolean
function Player:has_session()
    return (self.state == "online" or self.state == "authed")
        and self.gate_node ~= nil
        and self.gate_service ~= nil
        and self.gate_boot ~= nil
        and self.session_id ~= nil
end

---@param gate_node string?
---@param gate_service string?
---@param gate_boot string?
---@param session_id integer?
---@return boolean
function Player:matches_session(gate_node, gate_service, gate_boot, session_id)
    return self.session_id ~= nil
        and self.gate_node ~= nil
        and self.gate_service ~= nil
        and self.gate_boot ~= nil
        and self.gate_node == gate_node
        and self.gate_service == gate_service
        and self.gate_boot == gate_boot
        and self.session_id == session_id
end

---@param gate_node string
---@param gate_service string
---@param gate_boot string
---@param session_id integer
---@param ip string?
---@param client_version string?
---@param client_info table?
function Player:bind_session(gate_node, gate_service, gate_boot, session_id, ip, client_version, client_info)
    self.gate_node = gate_node
    self.gate_service = gate_service
    self.gate_boot = gate_boot
    self.session_id = session_id
    self.ip = ip
    if client_version ~= nil then
        self.client_version = client_version
    end
    if client_info ~= nil then
        self.client_info = client_info
    end
end

function Player:detach_session()
    self.gate_node = nil
    self.gate_service = nil
    self.gate_boot = nil
    self.session_id = nil
end

function Player:clear_replay_ring()
    self.head_sid = 0
    self.replay_ring = {}
    self.replay_head = 1
    self.replay_tail = 0
    self.replay_bytes = 0
end

---返回回放环内最旧的 `sid`；环为空时返回 `head_sid + 1` 以精确检测断档。
---@return integer
function Player:oldest_sid()
    if self.replay_head <= self.replay_tail then
        return self.replay_ring[self.replay_head].sid
    end
    return self.head_sid + 1
end

---@param last_sid integer
---@return boolean
function Player:can_replay(last_sid)
    if type(last_sid) ~= "number" or math.type(last_sid) ~= "integer" or last_sid < 0 or last_sid > UINT32_MAX then
        return false
    end
    if last_sid > self.head_sid then
        return false
    end
    if last_sid < self:oldest_sid() - 1 then
        return false
    end
    return true
end

---@param last_sid integer
---@return string[]
function Player:frames_since(last_sid)
    local frames = {}
    for i = self.replay_head, self.replay_tail do
        local entry = self.replay_ring[i]
        if entry.sid > last_sid then
            frames[#frames + 1] = entry.frame
        end
    end
    return frames
end

---@param sid integer
---@param frame string
function Player:_record_replay_frame(sid, frame)
    local size = #frame
    if size > self.replay_ring_max_bytes then
        -- 单帧超过回放环字节上限时清空环，使 oldest_sid() == head_sid + 1 触发安全过期重登。
        self.replay_ring = {}
        self.replay_head = 1
        self.replay_tail = 0
        self.replay_bytes = 0
        return
    end

    local tail = self.replay_tail + 1
    self.replay_tail = tail
    self.replay_ring[tail] = {
        sid = sid,
        frame = frame,
        bytes = size,
    }
    self.replay_bytes = self.replay_bytes + size

    while
        self.replay_head <= self.replay_tail
        and (
            (self.replay_tail - self.replay_head + 1) > self.replay_ring_size
            or self.replay_bytes > self.replay_ring_max_bytes
        )
    do
        local oldest = self.replay_ring[self.replay_head]
        self.replay_ring[self.replay_head] = nil
        self.replay_head = self.replay_head + 1
        self.replay_bytes = self.replay_bytes - oldest.bytes
    end

    if self.replay_head > self.replay_tail then
        self.replay_head = 1
        self.replay_tail = 0
        self.replay_bytes = 0
    end
end

---挂载或卸载登录/重连提交期的帧采集器（预算内帧随 RPC 返回，超限溢流至 outbox）。
---@param collector { frames: string[], bytes: integer, max_bytes: integer, overflowed: boolean }?
function Player:set_auth_frame_collector(collector)
    self._auth_frame_collector = collector
end

---@param frame string
function Player:_deliver_if_online(frame)
    if not self:has_session() then
        return
    end
    local collector = self._auth_frame_collector
    if collector ~= nil then
        if
            not collector.overflowed
            and (#collector.frames == 0 or (collector.bytes + #frame) <= collector.max_bytes)
        then
            collector.frames[#collector.frames + 1] = frame
            collector.bytes = collector.bytes + #frame
            return
        end
        collector.overflowed = true
    end
    if self.agent then
        self.agent:enqueue_frame(self.gate_node, self.gate_service, self.gate_boot, self.session_id, frame)
    end
end

---计算下一个在 `uint32` 范围内（`1..0xFFFFFFFF`）的下行 `sid`（纯只读，不修改任何状态）。
---极长会话触及 `0xFFFFFFFF` 上限时标记 `wrapped = true`，待帧编码成功后再清空回放环并回绕至 `1`。
---@return integer sid
---@return boolean wrapped
function Player:_peek_next_sid()
    if self.head_sid >= UINT32_MAX then
        return 1, true
    end
    return self.head_sid + 1, false
end

---在帧编码成功后提交下行 `sid`（若回绕则先重置回放环）、写入重连回放环并在在线时投递。
---@param sid integer
---@param wrapped boolean
---@param frame string
function Player:_commit_outbound_frame(sid, wrapped, frame)
    if wrapped then
        self:clear_replay_ring()
    end
    self.head_sid = sid
    self:_record_replay_frame(sid, frame)
    self:_deliver_if_online(frame)
end

---@param res_name string
---@param body table
---@param seq integer
---@param opts { untracked: boolean? }?
---@return string frame
function Player:send_response(res_name, body, seq, opts)
    if opts and opts.untracked then
        local frame = protocol.encode_response(res_name, body, seq, 0)
        self:_deliver_if_online(frame)
        return frame
    end
    local sid, wrapped = self:_peek_next_sid()
    local frame = protocol.encode_response(res_name, body, seq, sid)
    self:_commit_outbound_frame(sid, wrapped, frame)
    return frame
end

---@param code integer
---@param seq integer
---@param err_msg string?
---@param msg_name string?
---@param opts { untracked: boolean? }?
---@return string frame
function Player:send_error(code, seq, err_msg, msg_name, opts)
    if opts and opts.untracked then
        local frame = protocol.encode_error(code, seq, 0, err_msg, msg_name)
        self:_deliver_if_online(frame)
        return frame
    end
    local sid, wrapped = self:_peek_next_sid()
    local frame = protocol.encode_error(code, seq, sid, err_msg, msg_name)
    self:_commit_outbound_frame(sid, wrapped, frame)
    return frame
end

---@param push_name string
---@param body table
---@return string? frame
function Player:send_push(push_name, body)
    if not self:can_push() then
        return nil
    end
    local sid, wrapped = self:_peek_next_sid()
    local frame = protocol.encode_push(push_name, body, sid)
    self:_commit_outbound_frame(sid, wrapped, frame)
    if self.agent and self.agent._record_push then
        self.agent:_record_push()
    end
    return frame
end

---@param msg_id integer
---@param payload string
---@return string? frame
function Player:send_raw_push(msg_id, payload)
    if not self:can_push() then
        return nil
    end
    local sid, wrapped = self:_peek_next_sid()
    local frame = protocol.encode_frame({
        id = msg_id,
        seq = 0,
        sid = sid,
        code = 0,
        payload = payload,
    })
    self:_commit_outbound_frame(sid, wrapped, frame)
    if self.agent and self.agent._record_push then
        self.agent:_record_push()
    end
    return frame
end

---@param reason integer
---@param fatal boolean
---@param message string?
---@return boolean
function Player:send_kick(reason, fatal, message)
    if not self:has_session() then
        return false
    end
    local gate_node = self.gate_node
    local gate_service = self.gate_service
    local gate_boot = self.gate_boot
    local session_id = self.session_id
    local frame = protocol.encode_push("KickPush", {
        reason = reason,
        fatal = fatal == true,
        message = message or "",
    }, 0)
    self:detach_session()
    if self.agent then
        self.agent:send_kick(gate_node, gate_service, gate_boot, session_id, frame, game_error.name(reason))
    end
    return true
end

---@param event any
---@param target table
---@param method string
---@return integer handle
function Player:on_event(event, target, method)
    return self.events:on(event, target, method)
end

---@param event any
---@param target table
---@param method string
---@return integer handle
function Player:once_event(event, target, method)
    return self.events:once(event, target, method)
end

---@param event_or_handle any
---@param target table?
---@param method string?
---@return boolean
function Player:off_event(event_or_handle, target, method)
    return self.events:off(event_or_handle, target, method)
end

---@param event any
---@param ... any
function Player:emit(event, ...)
    self.events:emit(event, ...)
end

---@param delay_sec number
---@param module_name string
---@param method string
---@param ... any
---@return integer handle
function Player:timer_after(delay_sec, module_name, method, ...)
    assert(self.agent ~= nil, "Player 缺少所属 agent，无法注册定时器")
    local mod = assert(self.modules[module_name], "未知的玩家模块: " .. tostring(module_name))
    assert(type(mod[method]) == "function", "玩家模块定时器方法不存在: " .. tostring(method))
    return self.agent:_schedule_player_timer(self, delay_sec, false, module_name, method, table.pack(...))
end

---@param interval_sec number
---@param module_name string
---@param method string
---@param ... any
---@return integer handle
function Player:timer_every(interval_sec, module_name, method, ...)
    assert(self.agent ~= nil, "Player 缺少所属 agent，无法注册定时器")
    local mod = assert(self.modules[module_name], "未知的玩家模块: " .. tostring(module_name))
    assert(type(mod[method]) == "function", "玩家模块定时器方法不存在: " .. tostring(method))
    return self.agent:_schedule_player_timer(self, interval_sec, true, module_name, method, table.pack(...))
end

---@param handle integer?
---@return boolean
function Player:cancel_timer(handle)
    if handle == nil then
        return false
    end
    self.timer_handles[handle] = nil
    if self.agent and self.agent.timer then
        return self.agent.timer:cancel(handle)
    end
    return false
end

---刷新玩家活跃租约时间戳（仅在登录、重连或收到客户端上行消息/心跳时调用）。
---@param now_sec number?
function Player:touch_activity(now_sec)
    if type(now_sec) == "number" then
        self.last_active_at = now_sec
    elseif self.agent and self.agent._monotonic_sec then
        self.last_active_at = self.agent:_monotonic_sec()
    end
end

function Player:cancel_save_timer()
    if self.save_timer_id ~= nil then
        local id = self.save_timer_id
        self.save_timer_id = nil
        if self.agent and self.agent.timer then
            self.agent.timer:cancel(id)
        end
    end
end

function Player:cancel_all_timers()
    self:cancel_save_timer()
    if self.agent and self.agent.timer then
        for id in pairs(self.timer_handles) do
            self.agent.timer:cancel(id)
        end
    end
    self.timer_handles = {}
end

---彻底释放玩家持有的定时器、事件监听与会话引用。
function Player:destroy()
    self.state = "unloaded"
    self:cancel_all_timers()
    self.events:clear()
    self:detach_session()
end

return Player
