local class = require("class")

local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.condition"]

---@class game.ConditionTypeSpec
---@field event string? 监听的玩家事件名（可选；纯状态条件可仅提供 `read_state`）
---@field mode "counter"|"threshold"|"flag" 进度累加方式
---@field read_state (fun(player: table, cfg: table): integer|boolean|nil)? 主动读取当前玩家状态（`add`/`load`/`evaluate` 时强制校对）
---@field extract_delta (fun(payload: any, cfg: table): integer)? 从事件载荷提取增量或当前值（默认读 `payload.delta`/`payload.count`/`payload.value` 或 `1`）
---@field match (fun(payload: any, cfg: table): boolean)? 事件过滤条件（可选；未提供时自动按 `cfg.filter` 做键值匹配）

---@class game.ConditionEntryState
---@field progress integer
---@field target integer
---@field completed boolean

---@class game.ConditionEntry
---@field id string
---@field cfg table
---@field spec game.ConditionTypeSpec
---@field progress integer
---@field target integer
---@field completed boolean
---@field event_handle integer?

---@class game.ConditionTrackerOptions
---@field player table 所属玩家对象（需提供 `on_event` / `off_event` 或 `events`）
---@field target table 回调目标模块（热修安全：通过方法名动态查表调用）
---@field on_change string? 进度变化回调方法名 `target[on_change](target, id, state)`
---@field on_complete string? 首次达成回调方法名 `target[on_complete](target, id, state)`
---@field types table<string, game.ConditionTypeSpec>? 可选局部扩展条件类型表

---@type table<string, game.ConditionTypeSpec>
local BUILTIN_TYPES = (type(existing) == "table" and type(existing._types) == "table") and existing._types
    or {
        counter = {
            mode = "counter",
        },
        threshold = {
            mode = "threshold",
        },
        flag = {
            mode = "flag",
        },
    }

---@param payload any
---@param filter table?
---@return boolean
local function match_filter(payload, filter)
    if type(filter) ~= "table" or next(filter) == nil then
        return true
    end
    if type(payload) ~= "table" then
        return false
    end
    for k, expected in pairs(filter) do
        if payload[k] ~= expected then
            return false
        end
    end
    return true
end

---@param payload any
---@param cfg table
---@param mode "counter"|"threshold"|"flag"
---@return integer
local function default_extract(payload, cfg, mode)
    local field = cfg.field
    local raw
    if type(payload) == "table" then
        if type(field) == "string" and field ~= "" then
            raw = payload[field]
        elseif mode == "counter" then
            raw = payload.delta ~= nil and payload.delta or (payload.count ~= nil and payload.count or 1)
        elseif mode == "threshold" then
            raw = payload.value ~= nil and payload.value or (payload.level ~= nil and payload.level or payload.count)
        else
            raw = payload.value ~= nil and payload.value or 1
        end
    elseif type(payload) == "number" then
        if mode == "counter" then
            -- 裸数字事件（如跨天日序号、ID 等）在计数模式下只代表触发 1 次；多增量必须通过表字段 delta/count 或 extract_delta 显式提供。
            raw = 1
        elseif mode == "threshold" then
            raw = payload
        else
            raw = payload > 0 and 1 or 0
        end
    elseif type(payload) == "boolean" then
        raw = payload and 1 or 0
    else
        raw = 1
    end

    if type(raw) == "boolean" then
        return raw and 1 or 0
    end
    if type(raw) == "number" and math.type(raw) == "integer" then
        return raw
    end
    return 0
end

---@class game.ConditionTracker
---@field new fun(self: game.ConditionTracker, opts: game.ConditionTrackerOptions): game.ConditionTracker
---@field player table
---@field target table
---@field on_change string?
---@field on_complete string?
---@field custom_types table<string, game.ConditionTypeSpec>
---@field entries table<string, game.ConditionEntry>
---@field event_index table<any, table<string, true>>
---@field event_handles table<any, integer>
local Tracker = class()

---@param opts game.ConditionTrackerOptions
function Tracker:ctor(opts)
    assert(type(opts) == "table", "ConditionTracker opts 必须是 table")
    assert(type(opts.player) == "table", "ConditionTracker 缺少 player")
    assert(type(opts.target) == "table", "ConditionTracker 缺少 target")
    assert(opts.on_change == nil or type(opts.on_change) == "string", "on_change 必须是方法名字符串或 nil")
    assert(opts.on_complete == nil or type(opts.on_complete) == "string", "on_complete 必须是方法名字符串或 nil")

    self.player = opts.player
    self.target = opts.target
    self.on_change = opts.on_change
    self.on_complete = opts.on_complete
    self.custom_types = opts.types or {}
    self.entries = {}
    self.event_index = {}
    self.event_handles = {}
end

---@param type_name string
---@return game.ConditionTypeSpec
function Tracker:_resolve_spec(type_name)
    local spec = self.custom_types[type_name] or BUILTIN_TYPES[type_name]
    assert(type(spec) == "table", "未知的条件类型: " .. tostring(type_name))
    return spec
end

---@param event_name any
---@param entry_id string
function Tracker:_attach_event(event_name, entry_id)
    if event_name == nil then
        return
    end
    local bucket = self.event_index[event_name]
    if not bucket then
        bucket = {}
        self.event_index[event_name] = bucket
        local router = {
            tracker = self,
            event_name = event_name,
            on_event = function(r, payload)
                r.tracker:_handle_event_for(r.event_name, payload)
            end,
        }
        local handle
        if type(self.player.on_event) == "function" then
            handle = self.player:on_event(event_name, router, "on_event")
        elseif type(self.player.events) == "table" and type(self.player.events.on) == "function" then
            handle = self.player.events:on(event_name, router, "on_event")
        else
            error("player 缺少 on_event 或 events:on")
        end
        self.event_handles[event_name] = handle
    end
    bucket[entry_id] = true
end

---@param event_name any
---@param entry_id string
function Tracker:_detach_event(event_name, entry_id)
    if event_name == nil then
        return
    end
    local bucket = self.event_index[event_name]
    if not bucket then
        return
    end
    bucket[entry_id] = nil
    if next(bucket) == nil then
        self.event_index[event_name] = nil
        local handle = self.event_handles[event_name]
        self.event_handles[event_name] = nil
        if handle ~= nil then
            if type(self.player.off_event) == "function" then
                self.player:off_event(handle)
            elseif type(self.player.events) == "table" and type(self.player.events.off) == "function" then
                self.player.events:off(handle)
            end
        end
    end
end

---@param entry game.ConditionEntry
---@return game.ConditionEntryState
local function snapshot_entry(entry)
    return {
        progress = entry.progress,
        target = entry.target,
        completed = entry.completed,
    }
end

---@param entry game.ConditionEntry
---@param new_progress integer
---@param silent boolean?
function Tracker:_apply_progress(entry, new_progress, silent)
    if self.entries[entry.id] ~= entry then
        return
    end
    if new_progress < 0 then
        new_progress = 0
    end
    local prev_progress = entry.progress
    local was_completed = entry.completed
    local now_completed = was_completed or (new_progress >= entry.target)

    if now_completed and not entry.cfg.keep_tracking then
        new_progress = math.min(new_progress, entry.target)
    end
    entry.progress = new_progress
    entry.completed = now_completed

    if now_completed and not entry.cfg.keep_tracking then
        local event_name = entry.cfg.event or entry.spec.event
        self:_detach_event(event_name, entry.id)
    end

    if silent then
        return
    end
    if entry.progress ~= prev_progress or entry.completed ~= was_completed then
        if self.on_change and type(self.target[self.on_change]) == "function" then
            self.target[self.on_change](self.target, entry.id, snapshot_entry(entry))
        end
    end
    -- on_change 回调可能删除、替换当前条目或嵌套更新至完成；使用本次计算的 now_completed 并复核同一条目实例，避免重复触发 on_complete。
    if not was_completed and now_completed and self.entries[entry.id] == entry then
        if self.on_complete and type(self.target[self.on_complete]) == "function" then
            self.target[self.on_complete](self.target, entry.id, snapshot_entry(entry))
        end
    end
end

---内部统一事件入口（按事件名分派给相关条件；由 `EventBus` 通过方法名调用，热修安全）。
---@param event_name any
---@param payload any
function Tracker:_handle_event_for(event_name, payload)
    local bucket = self.event_index[event_name]
    if not bucket then
        return
    end
    local ids = {}
    for id in pairs(bucket) do
        ids[#ids + 1] = id
    end
    table.sort(ids)

    local snapshot = {}
    for i = 1, #ids do
        snapshot[i] = self.entries[ids[i]]
    end

    for i = 1, #snapshot do
        local entry = snapshot[i]
        if entry and self.entries[entry.id] == entry and (not entry.completed or entry.cfg.keep_tracking) then
            local spec = entry.spec
            local cfg = entry.cfg
            local matched
            if type(spec.match) == "function" then
                matched = spec.match(payload, cfg) == true
            else
                matched = match_filter(payload, cfg.filter)
            end
            if matched and self.entries[entry.id] == entry then
                local val
                if type(spec.extract_delta) == "function" then
                    val = spec.extract_delta(payload, cfg)
                else
                    val = default_extract(payload, cfg, spec.mode)
                end
                if type(val) == "number" and math.type(val) == "integer" and self.entries[entry.id] == entry then
                    if spec.mode == "counter" then
                        if val > 0 then
                            self:_apply_progress(entry, entry.progress + val, false)
                        end
                    elseif spec.mode == "threshold" then
                        if val > entry.progress then
                            self:_apply_progress(entry, val, false)
                        end
                    else
                        if val > 0 then
                            self:_apply_progress(entry, 1, false)
                        end
                    end
                end
            end
        end
    end
end

---添加一条声明式条件并立即强制 `evaluate(id)` 同步当前状态（防止“已达标条件永远等待下一次事件”）。
---@param id string
---@param cfg table `{ type, event?, target?, field?, filter?, read_state?, keep_tracking? }`
---@param saved { progress: integer?, completed: boolean? }?
---@param opts { silent: boolean? }?
---@return game.ConditionEntryState
function Tracker:add(id, cfg, saved, opts)
    assert(type(id) == "string" and id ~= "", "条件 id 必须是非空字符串")
    assert(type(cfg) == "table", "条件 cfg 必须是 table")
    assert(type(cfg.type) == "string" and cfg.type ~= "", "条件 cfg.type 必须是非空字符串")

    if self.entries[id] ~= nil then
        self:remove(id)
    end

    local spec = self:_resolve_spec(cfg.type)
    local target = cfg.target ~= nil and cfg.target or 1
    assert(type(target) == "number" and math.type(target) == "integer" and target >= 1, "条件 target 必须是正整数")

    local init_progress = 0
    local init_completed = false
    if type(saved) == "table" then
        if type(saved.progress) == "number" and math.type(saved.progress) == "integer" and saved.progress >= 0 then
            init_progress = saved.progress
        end
        if saved.completed == true then
            init_completed = true
        end
    end

    ---@type game.ConditionEntry
    local entry = {
        id = id,
        cfg = cfg,
        spec = spec,
        progress = init_progress,
        target = target,
        completed = init_completed,
    }
    self.entries[id] = entry

    if not entry.completed or cfg.keep_tracking then
        local event_name = cfg.event or spec.event
        self:_attach_event(event_name, id)
    end

    self:evaluate(id, opts and opts.silent == true)
    return snapshot_entry(entry)
end

---移除一条条件并自动退订不再使用的事件监听。
---@param id string
function Tracker:remove(id)
    local entry = self.entries[id]
    if not entry then
        return
    end
    local event_name = entry.cfg.event or entry.spec.event
    self:_detach_event(event_name, id)
    self.entries[id] = nil
end

---重新求值单条或全部条件（驱动 `read_state` 校对与 `progress >= target` 达成判定）。
---@param id string?
---@param silent boolean?
function Tracker:evaluate(id, silent)
    local list = {}
    if id ~= nil then
        local entry = self.entries[id]
        if entry then
            list[1] = entry
        end
    else
        local ids = {}
        for k in pairs(self.entries) do
            ids[#ids + 1] = k
        end
        table.sort(ids)
        for i = 1, #ids do
            list[i] = self.entries[ids[i]]
        end
    end

    for i = 1, #list do
        local entry = list[i]
        if self.entries[entry.id] == entry then
            local reader = entry.cfg.read_state or entry.spec.read_state
            local candidate = entry.progress
            if type(reader) == "function" then
                local raw = reader(self.player, entry.cfg)
                if type(raw) == "boolean" then
                    raw = raw and 1 or 0
                end
                if type(raw) == "number" and math.type(raw) == "integer" and raw > candidate then
                    candidate = raw
                end
            end
            if self.entries[entry.id] == entry then
                self:_apply_progress(entry, candidate, silent)
            end
        end
    end
end

---查询指定条件进度快照。
---@param id string
---@return game.ConditionEntryState?
function Tracker:get(id)
    local entry = self.entries[id]
    if not entry then
        return nil
    end
    return snapshot_entry(entry)
end

---判断指定条件是否已达成。
---@param id string
---@return boolean
function Tracker:is_completed(id)
    local entry = self.entries[id]
    return entry ~= nil and entry.completed == true
end

---导出纯 BSON 安全存档快照（字符串键映射）。
---@return table<string, { progress: integer, completed: boolean }>
function Tracker:dump()
    local out = {}
    for id, entry in pairs(self.entries) do
        out[id] = {
            progress = entry.progress,
            completed = entry.completed,
        }
    end
    return out
end

---从存档批量加载条件定义并强制 `evaluate()` 同步最新玩家状态（加载期默认 `silent = true` 防重入发奖，随后由业务按 `is_completed` 决定红点）。
---@param saved_map table<string, { progress: integer?, completed: boolean? }>?
---@param defs table<string, table>
---@param opts { silent: boolean? }?
function Tracker:load(saved_map, defs, opts)
    self:destroy()
    assert(type(defs) == "table", "defs 必须是 table")
    local silent = not opts or opts.silent ~= false
    local ids = {}
    for id in pairs(defs) do
        ids[#ids + 1] = id
    end
    table.sort(ids)
    for i = 1, #ids do
        local id = ids[i]
        local saved = type(saved_map) == "table" and saved_map[id] or nil
        self:add(id, defs[id], saved, { silent = silent })
    end
end

---退订全部玩家事件并清空追踪表。
function Tracker:destroy()
    local events = {}
    for ev in pairs(self.event_handles) do
        events[#events + 1] = ev
    end
    for i = 1, #events do
        local ev = events[i]
        local handle = self.event_handles[ev]
        self.event_handles[ev] = nil
        if handle ~= nil then
            if type(self.player.off_event) == "function" then
                self.player:off_event(handle)
            elseif type(self.player.events) == "table" and type(self.player.events.off) == "function" then
                self.player.events:off(handle)
            end
        end
    end
    self.event_index = {}
    self.entries = {}
end

---@class game.Condition
---@field _types table<string, game.ConditionTypeSpec>
---@field Tracker game.ConditionTracker
local Condition = {
    _types = BUILTIN_TYPES,
    Tracker = Tracker,
}

---注册全局共享的声明式条件类型（例如 `"reach_level"`、`"consume_item"`）。
---@param type_name string
---@param spec game.ConditionTypeSpec
function Condition.register_type(type_name, spec)
    assert(type(type_name) == "string" and type_name ~= "", "type_name 必须是非空字符串")
    assert(type(spec) == "table", "spec 必须是 table")
    assert(
        spec.mode == "counter" or spec.mode == "threshold" or spec.mode == "flag",
        "spec.mode 必须是 counter、threshold 或 flag"
    )
    BUILTIN_TYPES[type_name] = spec
end

---创建挂载在玩家事件总线上的声明式条件进度追踪器。
---@param opts game.ConditionTrackerOptions
---@return game.ConditionTracker
function Condition.new(opts)
    return Tracker:new(opts)
end

return Condition
