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
local bson_util = require("game.bson_util")
local Migrations = require("player.migrations")

local DEFAULT_REPLAY_RING_SIZE = 128
local DEFAULT_REPLAY_RING_MAX_BYTES = 262144
local DEFAULT_INBOX_BATCH_LIMIT = 64
local MAX_INBOX_DRAIN_PAGES = 16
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
---@field ack_ids string[]
---@field dump_failed boolean
---@field dump_error string?

---@class game.PlayerOptions
---@field player_id string
---@field account string
---@field is_gm boolean?
---@field registry game.PlayerRegistry
---@field agent table?
---@field config table
---@field db_addr string?

---@class game.PlayerModules: table<string, game.PlayerModule>
---@field demo game.DemoModule

---@class game.Player
---@field new fun(self: game.Player, opts: game.PlayerOptions): game.Player
---@field player_id string
---@field account string
---@field is_gm boolean
---@field registry game.PlayerRegistry
---@field agent table?
---@field config table
---@field db_addr string
---@field state "loading"|"online"|"grace"|"unloading"|"unloaded"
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
---@field save_waiters thread[]
---@field draining_inbox boolean
---@field recently_acked_inbox_ids table<string, true>
---@field pending_inbox_acks string[]
---@field processed_inbox_ids table<string, true>
---@field skipped_inbox_ids table<string, true>
---@field last_saved_snapshots table<string, table>
local Player = class()

local SAVE_GUARD_MT = {
    __close = function(guard)
        guard.player:_finish_save()
    end,
}

local DRAIN_GUARD_MT = {
    __close = function(guard)
        local player = guard.player
        player.draining_inbox = false
        player.recently_acked_inbox_ids = {}
    end,
}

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
    self.is_gm = opts.is_gm == true
    self.registry = opts.registry
    self.agent = opts.agent
    self.config = opts.config
    self.db_addr = opts.db_addr or ".database"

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
    self.save_waiters = {}

    self.draining_inbox = false
    self.recently_acked_inbox_ids = {}
    self.pending_inbox_acks = {}
    self.processed_inbox_ids = {}
    self.skipped_inbox_ids = {}
    self.last_saved_snapshots = {}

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
    if self.meta_dirty_rev > self.meta_saved_rev then
        return true
    end
    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        if (self.module_dirty_rev[name] or 0) > (self.module_saved_rev[name] or 0) then
            return true
        end
    end
    return #self.pending_inbox_acks > 0
end

---@return string[]
function Player:dirty_module_names()
    local names = {}
    if self.meta_dirty_rev > self.meta_saved_rev then
        names[#names + 1] = "_meta"
    end
    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        if (self.module_dirty_rev[name] or 0) > (self.module_saved_rev[name] or 0) then
            names[#names + 1] = name
        end
    end
    if #self.pending_inbox_acks > 0 then
        names[#names + 1] = "_inbox"
    end
    return names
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
    self.created_at = doc.created_at or now
    self.last_login_at = doc.last_login_at or 0
    self.last_day_index = doc.last_day_index or calendar.day_index(self.created_at, self.config.calendar)
    self.last_week_index = doc.last_week_index or calendar.week_index(self.created_at, self.config.calendar)
    self.flags = type(doc.flags) == "table" and table.deep_copy(doc.flags) or {}
    self.applied_migrations = type(doc.applied_migrations) == "table" and table.deep_copy(doc.applied_migrations) or {}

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
        ack_ids = {},
        dump_failed = false,
        dump_error = nil,
    }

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

    for i = 1, #self.pending_inbox_acks do
        snapshot.ack_ids[i] = self.pending_inbox_acks[i]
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

---@param ack_ids string[]
function Player:_remove_acked_inbox_ids(ack_ids)
    if #ack_ids == 0 then
        return
    end
    local acked_set = {}
    for i = 1, #ack_ids do
        local id = ack_ids[i]
        acked_set[id] = true
        self.processed_inbox_ids[id] = nil
        if self.draining_inbox then
            self.recently_acked_inbox_ids[id] = true
        end
    end
    local remaining = {}
    for i = 1, #self.pending_inbox_acks do
        local id = self.pending_inbox_acks[i]
        if not acked_set[id] then
            remaining[#remaining + 1] = id
        end
    end
    self.pending_inbox_acks = remaining
end

---提交一份已采集的存盘快照（执行 `$set` 落盘，仅成功后推进 `saved_rev` 并 `inbox.ack`）。
---@param snapshot game.SaveSnapshot
---@return boolean ok
---@return any? err
function Player:commit_save_snapshot(snapshot)
    local _guard <close> = setmetatable({ player = self }, SAVE_GUARD_MT)
    local _ = _guard

    -- 任一模块或元信息 dump/BSON 校验失败时整次拒绝落盘，防止跨模块撕裂写入及跳过 ack 引发的重启双倍发奖。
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

    -- 仅在玩家存档成功落库后确认删除已消费的收件箱操作，确保崩溃不丢消息。
    if #snapshot.ack_ids > 0 then
        local ok_ack, ack_res, ack_err = pcall(inbox.ack, snapshot.ack_ids, self.db_addr)
        if ok_ack and ack_res ~= false then
            self:_remove_acked_inbox_ids(snapshot.ack_ids)
        else
            local err = (not ok_ack and ack_res) or ack_err or "inbox ack failed"
            log.warn(
                "player",
                "inbox_ack",
                "收件箱确认删除失败，将在下次存盘重试 player_id=%s err=%s",
                self.player_id,
                tostring(err)
            )
            if self.agent and self.agent._record_save then
                self.agent:_record_save(false)
            end
            return false, err
        end
    end

    if (wrote_fields or #snapshot.ack_ids > 0) and self.agent and self.agent._record_save then
        self.agent:_record_save(true)
    end

    return true
end

---同步等待在途存盘完成后将当前全部脏数据落库（用于宽限期卸载与关服停机）。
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
        self.events:emit("new_day", prev_day, cur_day)
        if not self.logged_out and (self.state == "online" or self.state == "grace") then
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
        self.events:emit("new_week", prev_week, cur_week)
    end

    return rolled_day, rolled_week
end

---开启一次收件箱拉取/消费防重窗口，返回 Lua 5.5 `<close>` 守卫；若已在处理中则返回 `nil`。
---在 `fetch_inbox()` 与 `apply_inbox_ops()` 跨让出点配合使用时，由调用方持有该守卫覆盖全过程，
---确保期间队外 `inbox.ack()` 清理的 ID 均记入 `recently_acked_inbox_ids` 而不会重复消费。
---@return table? guard
function Player:begin_inbox_drain()
    if self.draining_inbox then
        return nil
    end
    self.draining_inbox = true
    self.recently_acked_inbox_ids = {}
    return setmetatable({ player = self }, DRAIN_GUARD_MT)
end

---仅执行异步 DB 查询按游标循环拉取全部可消费的收件箱条目，自动越过已消费未 ack 及本会话毒消息，不修改玩家内存状态。
---@param limit integer?
---@return table[]? ops
function Player:fetch_inbox(limit)
    local manage_guard = not self.draining_inbox
    if manage_guard then
        self.draining_inbox = true
        self.recently_acked_inbox_ids = {}
    end
    local _own_guard <close> = manage_guard and setmetatable({ player = self }, DRAIN_GUARD_MT) or nil
    local _ = _own_guard

    local page_size = limit or DEFAULT_INBOX_BATCH_LIMIT
    local collected = {}
    local seen_in_fetch = {}
    local after = nil
    local last_cursor_key = nil

    for _ = 1, MAX_INBOX_DRAIN_PAGES do
        local fetch_opts = after ~= nil and { after = after } or nil
        local ok_fetch, batch = pcall(inbox.fetch, self.player_id, page_size, self.db_addr, fetch_opts)
        if not ok_fetch or type(batch) ~= "table" then
            log.failure(
                "player",
                "drain_inbox",
                string.format("player_id=%s err=%s", self.player_id, tostring(batch))
            )
            return #collected > 0 and collected or nil
        end

        for i = 1, #batch do
            local op = batch[i]
            local op_id = op and (op._id or op.id)
            if
                type(op_id) == "string"
                and op_id ~= ""
                and not seen_in_fetch[op_id]
                and not self.processed_inbox_ids[op_id]
                and not self.recently_acked_inbox_ids[op_id]
                and not self.skipped_inbox_ids[op_id]
            then
                seen_in_fetch[op_id] = true
                collected[#collected + 1] = op
            end
        end

        if #batch < page_size then
            break
        end

        local last_op = batch[#batch]
        local last_id = last_op and (last_op._id or last_op.id)
        local last_ts = last_op and last_op.created_at
        if
            type(last_ts) ~= "number"
            or math.type(last_ts) ~= "integer"
            or type(last_id) ~= "string"
            or last_id == ""
        then
            break
        end
        local cursor_key = tostring(last_ts) .. "\0" .. last_id
        if cursor_key == last_cursor_key then
            break
        end
        last_cursor_key = cursor_key
        after = { created_at = last_ts, id = last_id }
    end

    if manage_guard and next(self.recently_acked_inbox_ids) ~= nil then
        local filtered = {}
        for i = 1, #collected do
            local op = collected[i]
            local op_id = op and (op._id or op.id)
            if not (type(op_id) == "string" and self.recently_acked_inbox_ids[op_id]) then
                filtered[#filtered + 1] = op
            end
        end
        return filtered
    end
    return collected
end

---同步在内存中应用已拉取的收件箱条目；仅记录待确认 ID，待后续存盘成功后再删除。
---对未认领或处理报错的毒消息记入本会话 `skipped_inbox_ids`，避免阻塞后续正常条目。
---@param ops table[]?
---@return integer processed_count
function Player:apply_inbox_ops(ops)
    if type(ops) ~= "table" or #ops == 0 then
        return 0
    end
    local manage_guard = not self.draining_inbox
    if manage_guard then
        self.draining_inbox = true
        self.recently_acked_inbox_ids = {}
    end
    local _own_guard <close> = manage_guard and setmetatable({ player = self }, DRAIN_GUARD_MT) or nil
    local _ = _own_guard

    local processed_count = 0
    for i = 1, #ops do
        local op = ops[i]
        local op_id = op and (op._id or op.id)
        if
            type(op_id) == "string"
            and op_id ~= ""
            and not self.processed_inbox_ids[op_id]
            and not self.recently_acked_inbox_ids[op_id]
            and not self.skipped_inbox_ids[op_id]
        then
            local handled = false
            local failed = false
            for m = 1, #self.registry.order do
                local name = self.registry.order[m].name
                local mod = self.modules[name]
                local fn = mod and mod.on_inbox
                if type(fn) == "function" then
                    local ok_op, res = xpcall(fn, debug.traceback, mod, op)
                    if not ok_op then
                        failed = true
                        log.failure(
                            "player",
                            "on_inbox",
                            string.format(
                                "player_id=%s module=%s op_id=%s kind=%s err=%s",
                                self.player_id,
                                name,
                                op_id,
                                tostring(op.kind),
                                tostring(res)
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

            if handled and not failed then
                self.processed_inbox_ids[op_id] = true
                self.pending_inbox_acks[#self.pending_inbox_acks + 1] = op_id
                processed_count = processed_count + 1
            else
                -- 毒消息（抛错或无模块认领）在本会话内跳过，防止阻塞后续收件箱条目；下次冷登录仍可重试。
                self.skipped_inbox_ids[op_id] = true
                if not failed then
                    log.warn(
                        "player",
                        "drain_inbox",
                        "未找到处理该收件箱消息的模块 player_id=%s op_id=%s kind=%s",
                        self.player_id,
                        op_id,
                        tostring(op.kind)
                    )
                end
            end
        end
    end
    return processed_count
end

---拉取并消费玩家延迟投递收件箱（`pending_ops`）；仅记录待确认 ID，待后续存盘成功后再删除。
---@param limit integer?
---@return integer processed_count
function Player:drain_inbox(limit)
    local _guard <close> = self:begin_inbox_drain()
    if not _guard then
        return 0
    end
    local ops = self:fetch_inbox(limit)
    if not ops then
        return 0
    end
    return self:apply_inbox_ops(ops)
end

---@return boolean
function Player:has_session()
    return self.state == "online"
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

---@param frame string
function Player:_deliver_if_online(frame)
    if self:has_session() and self.agent then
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
---@return string frame
function Player:send_push(push_name, body)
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
---@return string frame
function Player:send_raw_push(msg_id, payload)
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
