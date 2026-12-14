local skynet = require("skynet")
local class = require("class")
local base_error = require("base_error")
local log = require("log")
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

local DEFAULT_REPLAY_RING_SIZE = 128
local DEFAULT_REPLAY_RING_MAX_BYTES = 262144
local UINT32_MAX = 0xFFFFFFFF

---@class game.ReplayEntry
---@field sid integer
---@field frame string
---@field bytes integer

---@class game.SaveSnapshot
---@field fields table<string, any>
---@field meta_rev integer?
---@field mod_revs table<string, integer>
---@field mod_copies table<string, table>?
---@field done_ids string[]
---@field pending_name string?
---@field pending_mails game.MailSpec[]
---@field dump_failed boolean
---@field dump_error string?

---@class game.FailedInboxOp
---@field op_id string
---@field kind string
---@field error string

---@class game.PlayerOptions
---@field player_id string
---@field account string
---@field name string?
---@field is_gm boolean?
---@field registry game.PlayerRegistry
---@field agent table?
---@field config table
---@field db_addr string?
---@field mail_addr string?

---@class game.PlayerModules: table<string, game.PlayerModule>
---@field demo game.DemoModule

---@class game.Player
---@field new fun(self: game.Player, opts: game.PlayerOptions): game.Player
---@field player_id string
---@field account string
---@field name string?
---@field is_gm boolean
---@field registry game.PlayerRegistry
---@field agent table?
---@field config table
---@field db_addr string
---@field state "loading"|"authed"|"online"|"grace"|"unloading"|"unloaded"
---@field logged_out boolean
---@field created_at integer
---@field last_login_at integer
---@field last_day_index integer
---@field last_week_index integer
---@field flags table<string, any>
---@field applied_migrations table<string, boolean>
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
---@field meta_dirty_rev integer
---@field meta_saved_rev integer
---@field module_dirty_rev table<string, integer>
---@field module_saved_rev table<string, integer>
---@field saving boolean
---@field resave_after_flight boolean
---@field save_waiters thread[]
---@field pending_name string? 本次改名待随正常增量存档提交的目标角色名（仅单次提交生效，不持久化）
---@field claimed_inbox_ids string[]
---@field pending_mails game.MailSpec[] 仅存于内存的待发普通邮件（随对应存档批次成功后取走并发一次，失败或崩溃不重投）
---@field need_immediate_save boolean
---@field mail_addr string
---@field last_saved_snapshots table<string, table>
---@field _auth_frame_collector { frames: string[], bytes: integer, max_bytes: integer, overflowed: boolean }?
local Player = class()

local SAVE_GUARD_MT = {
    __close = function(guard)
        guard.player:_finish_save()
    end,
}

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

---@param a any
---@param b any
---@return boolean
local function deep_equal(a, b)
    if a == b then
        return true
    end
    if type(a) ~= "table" or type(b) ~= "table" then
        return false
    end
    for k, va in pairs(a) do
        if not deep_equal(va, b[k]) then
            return false
        end
    end
    for k in pairs(b) do
        if a[k] == nil then
            return false
        end
    end
    return true
end

---@param opts game.PlayerOptions
function Player:ctor(opts)
    assert(type(opts) == "table", "Player opts 必须是 table")
    assert(type(opts.player_id) == "string" and opts.player_id ~= "", "player_id 必须是非空字符串")
    assert(type(opts.registry) == "table", "registry 必须是 table")
    assert(type(opts.config) == "table", "config 必须是 table")

    local game_cfg = opts.config.game or {}

    self.player_id = opts.player_id
    self.account = opts.account or ""
    self.name = type(opts.name) == "string" and opts.name ~= "" and opts.name or nil
    self.is_gm = opts.is_gm == true
    self.registry = opts.registry
    self.agent = opts.agent
    self.config = opts.config
    self.db_addr = opts.db_addr or ".database"
    self.mail_addr = opts.mail_addr or ".mail"

    self.state = "loading"
    self.logged_out = false
    self.created_at = 0
    self.last_login_at = 0
    self.last_day_index = 0
    self.last_week_index = 0
    self.flags = {}
    self.applied_migrations = {}
    -- 新建角色本身已是最新格式，预标记当前全部迁移 ID 为已应用，避免误跑历史老档迁移/补偿。
    for i = 1, #Migrations.list do
        local entry = Migrations.list[i]
        if type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "" then
            self.applied_migrations[entry.id] = true
        end
    end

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

    self.meta_dirty_rev = 0
    self.meta_saved_rev = 0
    self.module_dirty_rev = {}
    self.module_saved_rev = {}
    self.saving = false
    self.resave_after_flight = false
    self.save_waiters = {}
    self.pending_name = nil

    self.claimed_inbox_ids = {}
    self.pending_mails = {}
    self.need_immediate_save = false
    self.last_saved_snapshots = {}
    self._auth_frame_collector = nil

    for i = 1, #self.registry.order do
        local entry = self.registry.order[i]
        self.modules[entry.name] = entry.cls:new(self, entry.name)
        self.module_dirty_rev[entry.name] = 0
        self.module_saved_rev[entry.name] = 0
    end
end

---@return boolean
function Player:has_gm_privilege()
    return self.is_gm == true or (type(self.flags) == "table" and self.flags.is_gm == true)
end

---@return boolean
function Player:_save_check_enabled()
    return self.config.game ~= nil and self.config.game.save_data_check == true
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

function Player:mark_meta_dirty()
    self.meta_dirty_rev = self.meta_dirty_rev + 1
end

---@param module_name string
function Player:mark_dirty(module_name)
    assert(self.modules[module_name] ~= nil, "未知的玩家模块: " .. tostring(module_name))
    self.module_dirty_rev[module_name] = (self.module_dirty_rev[module_name] or 0) + 1
end

---@return boolean
function Player:has_dirty()
    if self.meta_dirty_rev > self.meta_saved_rev or self.pending_name ~= nil then
        return true
    end
    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        if (self.module_dirty_rev[name] or 0) > (self.module_saved_rev[name] or 0) then
            return true
        end
    end
    return #self.claimed_inbox_ids > 0 or #self.pending_mails > 0
end

---@return string[]
function Player:dirty_module_names()
    local names = {}
    if self.meta_dirty_rev > self.meta_saved_rev then
        names[#names + 1] = "_meta"
    end
    if self.pending_name ~= nil then
        names[#names + 1] = "_name"
    end
    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        if (self.module_dirty_rev[name] or 0) > (self.module_saved_rev[name] or 0) then
            names[#names + 1] = name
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

---在玩家串行队列内执行改名：复检目标名、执行可选扣卡回调，将新名称与扣卡及已有脏模块通过同一份正常增量存档提交；
---仅当本次存档明确成功后更新 `self.name` 并派发 `player_renamed` 事件；若因重名冲突或数据库故障落盘失败，
---冲突名称不会混入后续普通存档，也不阻断正常存盘或重登（不自动退卡，留痕供客服核实）。
---@param new_name string
---@param apply_cost_fn (fun(new_name: string): boolean, any?)?
---@return boolean ok
---@return string? err
---@return { cost_applied: boolean, unknown: boolean?, old_name: string? } detail
function Player:rename(new_name, apply_cost_fn)
    local old_name = self.name
    local ok_name, name_err = bson_util.check_safe_string(new_name, "player name", false)
    if not ok_name then
        return false, tostring(name_err), { cost_applied = false, old_name = old_name }
    end

    while self.saving do
        local co = coroutine.running()
        self.save_waiters[#self.save_waiters + 1] = co
        skynet.wait(co)
    end

    if self.state == "unloaded" then
        return false, "player_unloaded", { cost_applied = false, old_name = self.name }
    end

    old_name = self.name
    if old_name == new_name then
        return false, "same_name", { cost_applied = false, old_name = old_name }
    end

    local cost_applied = false
    if apply_cost_fn ~= nil then
        assert(type(apply_cost_fn) == "function", "apply_cost_fn 必须是函数或 nil")
        local ok_call, cost_res, cost_err = xpcall(apply_cost_fn, debug.traceback, new_name)
        if not ok_call then
            return false, tostring(cost_res), {
                cost_applied = true,
                unknown = true,
                old_name = old_name,
            }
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
                unknown = true,
                old_name = old_name,
            }
        end
        cost_applied = true
    end

    self.pending_name = new_name
    local ok_save, save_err = self:flush_save()
    if self.pending_name == new_name then
        self.pending_name = nil
    end
    if not ok_save then
        return false, tostring(save_err or "rename_save_failed"), {
            cost_applied = cost_applied,
            old_name = old_name,
        }
    end
    return true, nil, {
        cost_applied = cost_applied,
        old_name = old_name,
    }
end

---首次创角：按模块顺序执行 `on_create`，生成初始文档并写入 MongoDB（fail-closed）。
---@return boolean ok
---@return any? err
function Player:create_initial_doc()
    local now = clock.now()
    self.created_at = now
    self.last_login_at = now
    self.last_day_index = calendar.day_index(now, self.config.calendar)
    self.last_week_index = calendar.week_index(now, self.config.calendar)
    self.flags = {}
    self.applied_migrations = {}
    -- 新建角色本身已是最新格式，预标记当前全部迁移 ID 为已应用，避免误跑历史老档迁移/补偿。
    for i = 1, #Migrations.list do
        local entry = Migrations.list[i]
        if type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "" then
            self.applied_migrations[entry.id] = true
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

    local modules_doc = {}
    local check_snapshots = self:_save_check_enabled() and {} or nil

    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        local mod = self.modules[name]
        local ok_dump, dumped = xpcall(mod.dump, debug.traceback, mod)
        if not ok_dump then
            log.failure(
                "player",
                "create_dump",
                string.format("player_id=%s module=%s err=%s", self.player_id, name, tostring(dumped))
            )
            return false, dumped
        end
        if dumped ~= nil then
            local ok_bson, bson_err = pcall(bson_util.assert_bson_safe, dumped)
            if not ok_bson then
                log.failure(
                    "player",
                    "create_bson",
                    string.format("player_id=%s module=%s err=%s", self.player_id, name, tostring(bson_err))
                )
                return false, bson_err
            end
            local copy = table.deep_copy(dumped)
            modules_doc[name] = copy
            if check_snapshots then
                check_snapshots[name] = table.deep_copy(copy)
            end
        end
    end

    local ok_flags_bson, flags_bson_err = pcall(bson_util.assert_bson_safe, self.flags, "flags")
    if not ok_flags_bson then
        log.failure(
            "player",
            "create_bson",
            string.format("player_id=%s module=_meta err=%s", self.player_id, tostring(flags_bson_err))
        )
        return false, flags_bson_err
    end

    local doc = {
        player_id = self.player_id,
        account = self.account,
        created_at = self.created_at,
        last_login_at = self.last_login_at,
        last_day_index = self.last_day_index,
        last_week_index = self.last_week_index,
        flags = table.deep_copy(self.flags),
        applied_migrations = table.deep_copy(self.applied_migrations),
        modules = modules_doc,
    }
    if self.name ~= nil then
        doc.name = self.name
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

    self.meta_saved_rev = self.meta_dirty_rev
    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        self.module_saved_rev[name] = self.module_dirty_rev[name]
    end
    if check_snapshots then
        self.last_saved_snapshots = check_snapshots
    end
    return true
end

---从已有 MongoDB 文档加载玩家（fail-closed：任意模块 `load` 失败立即返回 `false`）。
---@param doc table
---@return boolean ok
---@return any? err
function Player:load(doc)
    assert(type(doc) == "table", "玩家存档文档必须是 table")
    local now = clock.now()
    self.account = doc.account or self.account
    self.name = type(doc.name) == "string" and doc.name or nil
    self.pending_name = nil
    self.created_at = doc.created_at or now
    self.last_login_at = doc.last_login_at or 0
    self.last_day_index = doc.last_day_index or calendar.day_index(self.created_at, self.config.calendar)
    self.last_week_index = doc.last_week_index or calendar.week_index(self.created_at, self.config.calendar)
    self.flags = type(doc.flags) == "table" and table.deep_copy(doc.flags) or {}
    self.applied_migrations = type(doc.applied_migrations) == "table" and table.deep_copy(doc.applied_migrations) or {}
    self.pending_mails = {}

    local modules_doc = type(doc.modules) == "table" and doc.modules or {}
    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        local mod = self.modules[name]
        local ok, err = xpcall(mod.load, debug.traceback, mod, modules_doc[name])
        if not ok then
            log.failure(
                "player",
                "load",
                string.format("player_id=%s module=%s err=%s", self.player_id, name, tostring(err))
            )
            return false, err
        end
    end

    if self:_save_check_enabled() then
        self.last_saved_snapshots = {}
        for i = 1, #self.registry.order do
            local name = self.registry.order[i].name
            local mod = self.modules[name]
            local ok_dump, dumped = xpcall(mod.dump, debug.traceback, mod)
            if ok_dump and dumped ~= nil then
                self.last_saved_snapshots[name] = table.deep_copy(dumped)
            end
        end
    end

    return true
end

---在玩家串行队列内同步采集脏模块与元信息快照，不产生任何让出。
---@return game.SaveSnapshot
function Player:_build_save_snapshot()
    ---@type game.SaveSnapshot
    local snapshot = {
        fields = {},
        meta_rev = nil,
        mod_revs = {},
        mod_copies = self:_save_check_enabled() and {} or nil,
        done_ids = {},
        pending_name = nil,
        pending_mails = {},
        dump_failed = false,
        dump_error = nil,
    }
    self.resave_after_flight = false
    self.need_immediate_save = false

    if self.meta_dirty_rev > self.meta_saved_rev then
        local ok_flags, flags_err = pcall(bson_util.assert_bson_safe, self.flags, "flags")
        local ok_migs, migs_err = pcall(bson_util.assert_bson_safe, self.applied_migrations, "applied_migrations")
        if not ok_flags then
            snapshot.dump_failed = true
            snapshot.dump_error = string.format("module=_meta flags bson unsafe: %s", tostring(flags_err))
            log.failure("player", "dump", string.format("player_id=%s %s", self.player_id, snapshot.dump_error))
        elseif not ok_migs then
            snapshot.dump_failed = true
            snapshot.dump_error = string.format("module=_meta applied_migrations bson unsafe: %s", tostring(migs_err))
            log.failure("player", "dump", string.format("player_id=%s %s", self.player_id, snapshot.dump_error))
        else
            snapshot.meta_rev = self.meta_dirty_rev
            snapshot.fields.last_login_at = self.last_login_at
            snapshot.fields.last_day_index = self.last_day_index
            snapshot.fields.last_week_index = self.last_week_index
            snapshot.fields.flags = table.deep_copy(self.flags)
            snapshot.fields.applied_migrations = table.deep_copy(self.applied_migrations)
        end
    end

    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        local dirty_rev = self.module_dirty_rev[name] or 0
        local saved_rev = self.module_saved_rev[name] or 0
        if dirty_rev > saved_rev then
            local mod = self.modules[name]
            local ok_dump, dumped = xpcall(mod.dump, debug.traceback, mod)
            if not ok_dump then
                snapshot.dump_failed = true
                snapshot.dump_error = string.format("module=%s dump failed: %s", name, tostring(dumped))
                log.failure("player", "dump", string.format("player_id=%s %s", self.player_id, snapshot.dump_error))
            elseif dumped ~= nil then
                local ok_bson, bson_err = pcall(bson_util.assert_bson_safe, dumped)
                if not ok_bson then
                    snapshot.dump_failed = true
                    snapshot.dump_error = string.format("module=%s bson unsafe: %s", name, tostring(bson_err))
                    log.failure("player", "dump", string.format("player_id=%s %s", self.player_id, snapshot.dump_error))
                else
                    local copy = table.deep_copy(dumped)
                    snapshot.fields["modules." .. name] = copy
                    snapshot.mod_revs[name] = dirty_rev
                    if snapshot.mod_copies then
                        snapshot.mod_copies[name] = table.deep_copy(copy)
                    end
                end
            else
                snapshot.mod_revs[name] = dirty_rev
            end
        end
    end

    if self.pending_name ~= nil then
        snapshot.fields.name = self.pending_name
        snapshot.pending_name = self.pending_name
        self.pending_name = nil
    end

    for i = 1, #self.claimed_inbox_ids do
        snapshot.done_ids[i] = self.claimed_inbox_ids[i]
    end
    for i = 1, #self.pending_mails do
        snapshot.pending_mails[i] = self.pending_mails[i]
    end

    return snapshot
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

---提交一份已采集的存盘快照（执行 `$set` 落盘，仅成功后推进 `saved_rev`、更新改名结果、翻收件箱 `"done"` 并尝试发送本批待发邮件一次）。
---@param snapshot game.SaveSnapshot
---@return boolean ok
---@return any? err
function Player:commit_save_snapshot(snapshot)
    local _guard <close> = setmetatable({ player = self }, SAVE_GUARD_MT)
    local _ = _guard

    -- 任一模块或元信息 dump/BSON 校验失败时整次拒绝落盘，防止跨模块撕裂写入及误标收件箱完成。
    if snapshot.dump_failed then
        if self.agent and self.agent._record_save then
            self.agent:_record_save(false)
        end
        return false, snapshot.dump_error
    end

    local wrote_fields = next(snapshot.fields) ~= nil
    if wrote_fields then
        local code, matched = network_rpc.call_no_timeout(
            self.db_addr,
            "update_fields",
            "players",
            { player_id = self.player_id },
            snapshot.fields,
            { upsert = false }
        )
        if code ~= base_error.succ or matched ~= 1 then
            if self.agent and self.agent._record_save then
                self.agent:_record_save(false)
            end
            local err = string.format(
                "update_fields failed player_id=%s code=%s matched=%s",
                self.player_id,
                tostring(code),
                tostring(matched)
            )
            log.failure("player", "save", err)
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
                    matched = matched,
                    pending_mail_count = #snapshot.pending_mails,
                    pending_mail_biz_ids = biz_ids,
                })
            end
            return false, err
        end
    end

    if snapshot.meta_rev ~= nil and snapshot.meta_rev > self.meta_saved_rev then
        self.meta_saved_rev = snapshot.meta_rev
    end
    for name, rev in pairs(snapshot.mod_revs) do
        if rev > (self.module_saved_rev[name] or 0) then
            self.module_saved_rev[name] = rev
        end
    end
    if snapshot.mod_copies then
        for name, copy in pairs(snapshot.mod_copies) do
            self.last_saved_snapshots[name] = copy
        end
    end
    if snapshot.pending_name ~= nil then
        local old_name = self.name
        self.name = snapshot.pending_name
        self:emit("player_renamed", {
            player_id = self.player_id,
            old_name = old_name or "",
            new_name = self.name,
        })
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

    return true
end

---同步等待在途存盘完成后将当前全部脏数据落库（用于改名提交、宽限期卸载与关服停机）。
---@return boolean ok
---@return any? err
function Player:flush_save()
    while self.saving do
        local co = coroutine.running()
        self.save_waiters[#self.save_waiters + 1] = co
        skynet.wait(co)
    end
    if not self:has_dirty() then
        return true
    end
    local snapshot = self:_build_save_snapshot()
    self.saving = true
    return self:commit_save_snapshot(snapshot)
end

---开发环境自检：在卸载前比对当前模块快照与最近一次落库快照，定位漏调 `mark_dirty()` 的模块。
---@return string[] mismatched
function Player:check_unsaved_mutations()
    local mismatched = {}
    if not self:_save_check_enabled() then
        return mismatched
    end
    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        local mod = self.modules[name]
        local ok_dump, current = xpcall(mod.dump, debug.traceback, mod)
        if ok_dump and current ~= nil then
            local saved = self.last_saved_snapshots[name]
            if not deep_equal(current, saved) then
                mismatched[#mismatched + 1] = name
                log.warn(
                    "player",
                    "save_data_check",
                    "检测到未标记脏的数据变更 player_id=%s module=%s",
                    self.player_id,
                    name
                )
            end
        end
    end
    return mismatched
end

---按注册顺序调用所有模块的生命周期钩子（单模块异常隔离，不中断其余模块）。
---@param hook_name string
---@param ... any
---@return boolean all_ok
function Player:call_hook(hook_name, ...)
    local all_ok = true
    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        local mod = self.modules[name]
        local fn = mod and mod[hook_name]
        if type(fn) == "function" then
            local ok, err = xpcall(fn, debug.traceback, mod, ...)
            if not ok then
                all_ok = false
                log.failure(
                    "player",
                    hook_name,
                    string.format("player_id=%s module=%s err=%s", self.player_id, name, tostring(err))
                )
            end
        end
    end
    return all_ok
end

---O(1) 逻辑跨天/跨周检查；若跨天则触发全部模块 `on_new_day` 并向在线客户端推送 `NewDayPush`。
---@return boolean rolled_day
---@return boolean rolled_week
function Player:check_rollover()
    local now = clock.now()
    local cur_day = calendar.day_index(now, self.config.calendar)
    local cur_week = calendar.week_index(now, self.config.calendar)
    if cur_day <= self.last_day_index and cur_week <= self.last_week_index then
        return false, false
    end

    local rolled_day = false
    local rolled_week = false

    if cur_day > self.last_day_index then
        local prev_day = self.last_day_index
        self.last_day_index = cur_day
        self:mark_meta_dirty()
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

    if cur_week > self.last_week_index then
        local prev_week = self.last_week_index
        self.last_week_index = cur_week
        self:mark_meta_dirty()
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
