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
local MAX_RAW_LOG_BYTES = 2048
local MAX_RAW_LOG_DEPTH = 6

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
---@field outbox_rev integer?
---@field outbox_to_dispatch game.MailSpec[]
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
---@field resave_after_flight boolean
---@field save_waiters thread[]
---@field claimed_inbox_ids string[]
---@field outbox game.MailSpec[] 持久化玩家发件箱（随玩家档同一次 `$set` 落盘，落盘后幂等投递 `.mail`）
---@field outbox_dirty_rev integer
---@field outbox_saved_rev integer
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

---不依赖 cjson 的纯 Lua 文本展开（安全容忍 NaN、稀疏数组、循环引用并限长），用于损坏 outbox 条目日志兜底留底。
---@param val any
---@param depth integer?
---@param visited table<table, boolean>?
---@return string
local function format_raw_for_log(val, depth, visited)
    local t = type(val)
    if t == "string" then
        return string.format("%q", val)
    end
    if t ~= "table" then
        return tostring(val)
    end
    local d = depth or 1
    if d > MAX_RAW_LOG_DEPTH then
        return "{...}"
    end
    local seen = visited or {}
    if seen[val] then
        return "{<cycle>}"
    end
    seen[val] = true
    local keys = {}
    for k in pairs(val) do
        keys[#keys + 1] = k
    end
    table.sort(keys, function(a, b)
        local ta, tb = type(a), type(b)
        if ta ~= tb then
            return ta < tb
        end
        if ta == "number" or ta == "string" then
            if a ~= a then
                return false
            end
            if b ~= b then
                return true
            end
            return a < b
        end
        return tostring(a) < tostring(b)
    end)
    local parts = {}
    for i = 1, #keys do
        local k = keys[i]
        local ks = type(k) == "string" and k or ("[" .. tostring(k) .. "]")
        parts[#parts + 1] = ks .. "=" .. format_raw_for_log(val[k], d + 1, seen)
    end
    seen[val] = nil
    local out = "{" .. table.concat(parts, ", ") .. "}"
    if d == 1 and #out > MAX_RAW_LOG_BYTES then
        return out:sub(1, MAX_RAW_LOG_BYTES) .. "...(truncated)"
    end
    return out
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
    self.name = nil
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

    self.claimed_inbox_ids = {}
    self.outbox = {}
    self.outbox_dirty_rev = 0
    self.outbox_saved_rev = 0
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

---判断是否存在尚未写入 MongoDB 的脏字段或未结清的收件箱条目（不包含“已落盘仅待重发”的 `outbox`）。
---@return boolean
function Player:_has_unsaved_db_fields()
    if self.meta_dirty_rev > self.meta_saved_rev then
        return true
    end
    for i = 1, #self.registry.order do
        local name = self.registry.order[i].name
        if (self.module_dirty_rev[name] or 0) > (self.module_saved_rev[name] or 0) then
            return true
        end
    end
    return self.outbox_dirty_rev > self.outbox_saved_rev or #self.claimed_inbox_ids > 0
end

---@return boolean
function Player:has_dirty()
    return self:_has_unsaved_db_fields() or #self.outbox > 0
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
    if #self.claimed_inbox_ids > 0 then
        names[#names + 1] = "_inbox"
    end
    if self.outbox_dirty_rev > self.outbox_saved_rev or #self.outbox > 0 then
        names[#names + 1] = "_outbox"
    end
    return names
end

---通用玩家发件箱入队（服务背包溢出及一切需要与玩家存档绑定的发信场景）：
---1. 入队前强校验标题/正文/附件/BSON 合法性，非法参数立刻拒绝绝不污染存档；
---2. 随本次玩家档原子写入 `players.outbox` 并立刻触发存盘，避免扣费未落盘先发信刷物；
---3. 存档成功后幂等投递 `.mail`（按 `biz_key` 去重）并从内存移除、标脏待下次存盘清理 `players.outbox`；
---4. 若存档后发信前进程崩溃，下次玩家登录加载时发现 `players.outbox` 非空会自动幂等补发。
---@param mail_spec game.MailSpec
---@return game.MailSpec normalized
function Player:queue_outbox_mail(mail_spec)
    local normalized, err = mail.validate_spec(mail_spec, { require_biz_key = true })
    assert(normalized ~= nil, "player outbox mail 无效: " .. tostring(err))
    for i = 1, #self.outbox do
        if self.outbox[i].biz_key == normalized.biz_key then
            self.need_immediate_save = true
            return self.outbox[i]
        end
    end
    self.outbox[#self.outbox + 1] = normalized
    self.outbox_dirty_rev = self.outbox_dirty_rev + 1
    self.need_immediate_save = true
    return normalized
end

---背包溢出邮件快捷入口（统一复用持久化玩家发件箱 `queue_outbox_mail`）。
---@param mail_spec game.MailSpec
---@return game.MailSpec
function Player:queue_overflow_mail(mail_spec)
    return self:queue_outbox_mail(mail_spec)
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
        outbox = table.deep_copy(self.outbox),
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
    self.outbox_saved_rev = self.outbox_dirty_rev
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
    self.created_at = doc.created_at or now
    self.last_login_at = doc.last_login_at or 0
    self.last_day_index = doc.last_day_index or calendar.day_index(self.created_at, self.config.calendar)
    self.last_week_index = doc.last_week_index or calendar.week_index(self.created_at, self.config.calendar)
    self.flags = type(doc.flags) == "table" and table.deep_copy(doc.flags) or {}
    self.applied_migrations = type(doc.applied_migrations) == "table" and table.deep_copy(doc.applied_migrations) or {}
    self.outbox = {}
    self.outbox_dirty_rev = 0
    self.outbox_saved_rev = 0
    if type(doc.outbox) == "table" then
        local seen_keys = {}
        local skipped_invalid = false
        for i = 1, #doc.outbox do
            local normalized, mail_err = mail.validate_spec(doc.outbox[i], { require_biz_key = true })
            if normalized ~= nil then
                if not seen_keys[normalized.biz_key] then
                    seen_keys[normalized.biz_key] = true
                    self.outbox[#self.outbox + 1] = normalized
                end
            else
                skipped_invalid = true
                local raw_entry = doc.outbox[i]
                local raw_text = format_raw_for_log(raw_entry)
                local msg = string.format(
                    "跳过非法历史 outbox 条目 player_id=%s index=%d err=%s",
                    self.player_id,
                    i,
                    tostring(mail_err)
                )
                -- 丢弃前必须将原始条目完整写入审计日志，并额外以纯文本形式落入 log.failure 兜底（防止 NaN/稀疏数组导致 cjson 编码丢失现场）。
                audit.emit("outbox_mail_invalid", {
                    player_id = self.player_id,
                    index = i,
                    error = tostring(mail_err),
                    biz_key = type(raw_entry) == "table" and raw_entry.biz_key or nil,
                    title = type(raw_entry) == "table" and raw_entry.title or nil,
                    content = type(raw_entry) == "table" and raw_entry.content or nil,
                    attachments = type(raw_entry) == "table" and raw_entry.attachments or nil,
                    source = type(raw_entry) == "table" and raw_entry.source or nil,
                    raw = raw_entry,
                })
                log.failure("player", "outbox_load", msg .. " raw=" .. raw_text)
                alert.emit("player", "outbox_load_invalid", msg, { player_id = self.player_id })
            end
        end
        if skipped_invalid then
            self.outbox_dirty_rev = self.outbox_dirty_rev + 1
        end
        if #self.outbox > 0 then
            -- 存在上次崩溃未完成发信的残留 outbox：登录后立刻触发一次异步存盘并按 biz_key 幂等补发。
            self.need_immediate_save = true
        end
    end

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
        outbox_rev = nil,
        outbox_to_dispatch = {},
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

    if self.outbox_dirty_rev > self.outbox_saved_rev then
        snapshot.fields.outbox = table.deep_copy(self.outbox)
        snapshot.outbox_rev = self.outbox_dirty_rev
    end

    for i = 1, #self.claimed_inbox_ids do
        snapshot.done_ids[i] = self.claimed_inbox_ids[i]
    end
    for i = 1, #self.outbox do
        snapshot.outbox_to_dispatch[i] = table.deep_copy(self.outbox[i])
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

---提交一份已采集的存盘快照（执行 `$set` 落盘，仅成功后推进 `saved_rev` 并将已认领收件箱条目翻为 `"done"`）。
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
            return false, err
        end
    end

    if snapshot.meta_rev ~= nil and snapshot.meta_rev > self.meta_saved_rev then
        self.meta_saved_rev = snapshot.meta_rev
    end
    if snapshot.outbox_rev ~= nil and snapshot.outbox_rev > self.outbox_saved_rev then
        self.outbox_saved_rev = snapshot.outbox_rev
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

    -- 玩家档成功落盘后，将本批已认领的收件箱条目翻为终态 done（不删除文档，保留防重插与对账）。
    if #snapshot.done_ids > 0 then
        local ok_done, done_res, done_err = pcall(inbox.mark_done, snapshot.done_ids, self.db_addr)
        if ok_done and done_res ~= false then
            self.claimed_inbox_ids = remove_claimed_ids(self.claimed_inbox_ids, snapshot.done_ids)
            audit.emit("inbox_done", {
                player_id = self.player_id,
                op_ids = snapshot.done_ids,
                count = #snapshot.done_ids,
            })
        else
            local err = (not ok_done and done_res) or done_err or "inbox mark_done failed"
            log.warn(
                "player",
                "inbox_done",
                "收件箱标记 done 失败（玩家档已落盘且不会重发），将在下次存盘重试 player_id=%s err=%s",
                self.player_id,
                tostring(err)
            )
            if self.agent and self.agent._record_save then
                self.agent:_record_save(false)
            end
            return false, err
        end
    end

    -- 玩家档（含 players.outbox）成功落盘后，再幂等投递发件箱中的普通个人邮件（按 biz_key 去重）；
    -- 落盘前崩溃绝不提前发信刷物；落盘后发信前崩溃则保留在 players.outbox，下次登录自动补发；
    -- 单封邮件投递异常仅告警并保留在 outbox 重试，绝不卡死玩家后续存档与卸载。
    local dispatched_any = false
    if type(snapshot.outbox_to_dispatch) == "table" and #snapshot.outbox_to_dispatch > 0 then
        local sent_keys = {}
        for i = 1, #snapshot.outbox_to_dispatch do
            local m = snapshot.outbox_to_dispatch[i]
            local m_code, m_doc = network_rpc.call_no_timeout(self.mail_addr, "send", self.player_id, m)
            if m_code == base_error.succ then
                sent_keys[m.biz_key] = true
                dispatched_any = true
                audit.emit("outbox_mail_dispatched", {
                    player_id = self.player_id,
                    biz_key = m.biz_key,
                    mail_id = type(m_doc) == "table" and m_doc._id or nil,
                    source = m.source or "system",
                })
            else
                local err_msg = string.format(
                    "outbox mail send failed player_id=%s biz_key=%s code=%s",
                    self.player_id,
                    tostring(m.biz_key),
                    tostring(m_code)
                )
                log.failure("player", "outbox_mail", err_msg)
                alert.emit("player", "outbox_mail_failed", err_msg, {
                    player_id = self.player_id,
                    biz_key = m.biz_key,
                })
            end
        end
        if next(sent_keys) ~= nil then
            local remaining = {}
            for i = 1, #self.outbox do
                local item = self.outbox[i]
                if not sent_keys[item.biz_key] then
                    remaining[#remaining + 1] = item
                end
            end
            self.outbox = remaining
            self.outbox_dirty_rev = self.outbox_dirty_rev + 1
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

---同步等待在途存盘完成后将当前全部脏数据落库（用于宽限期卸载与关服停机）；
---若本轮发件箱投递成功并清空了 `outbox`，会自动再落一次库将 `players.outbox` 清空，避免日后邮件过期重登复活。
---@return boolean ok
---@return any? err
function Player:flush_save()
    local max_passes = 4
    for pass = 1, max_passes do
        while self.saving do
            local co = coroutine.running()
            self.save_waiters[#self.save_waiters + 1] = co
            skynet.wait(co)
        end
        if pass == 1 then
            if not self:has_dirty() then
                return true
            end
        elseif not self:_has_unsaved_db_fields() then
            return true
        end
        local snapshot = self:_build_save_snapshot()
        self.saving = true
        local ok, err = self:commit_save_snapshot(snapshot)
        if not ok then
            return false, err
        end
    end
    if not self:_has_unsaved_db_fields() then
        return true
    end
    return false, "flush_save_exceeded_max_passes"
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
        self.events:emit("new_day", { prev_day = prev_day, cur_day = cur_day, delta = 1 })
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
                    local ok_op, res = xpcall(fn, debug.traceback, mod, op)
                    if not ok_op then
                        fail_err = string.format("module=%s err=%s", name, tostring(res))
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
