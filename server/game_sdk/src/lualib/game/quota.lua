local class = require("class")
local clock = require("game.clock")
local calendar = require("game.calendar")

local MAX_INT = math.maxinteger

local VALID_PERIODS = {
    daily = true,
    weekly = true,
    monthly = true,
    permanent = true,
}

---@alias game.QuotaPeriod "daily"|"weekly"|"monthly"|"permanent"

---@class game.QuotaRecord
---@field period game.QuotaPeriod
---@field index integer
---@field used integer

---@class game.QuotaOptions
---@field calendar (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@field now_fn (fun(): integer)?

---@class game.Quota
---@field new fun(self: game.Quota, opts?: game.QuotaOptions): game.Quota
---@field records table<string, game.QuotaRecord>
---@field calendar_cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@field _now_fn (fun(): integer)?
local Quota = class()

---@param key any
local function assert_key(key)
    assert(type(key) == "string" and key ~= "", "quota key 必须是非空字符串")
    assert(not key:find("%z") and not key:find(".", 1, true) and key:sub(1, 1) ~= "$", "quota key 不满足 BSON 字段规范")
end

---@param period any
local function assert_period(period)
    assert(VALID_PERIODS[period], "quota period 必须是 daily、weekly、monthly 或 permanent")
end

---@param self game.Quota
---@param period game.QuotaPeriod
---@param now integer?
---@return integer
local function current_period_index(self, period, now)
    if period == "permanent" then
        return 0
    end
    local ts = now ~= nil and now or (self._now_fn and self._now_fn() or clock.now())
    if period == "daily" then
        return calendar.day_index(ts, self.calendar_cfg)
    end
    if period == "weekly" then
        return calendar.week_index(ts, self.calendar_cfg)
    end
    return calendar.month_index(ts, self.calendar_cfg)
end

---@param opts game.QuotaOptions?
function Quota:ctor(opts)
    assert(opts == nil or type(opts) == "table", "game.quota 选项必须是 table 或 nil")
    self.records = {}
    self.calendar_cfg = opts and opts.calendar or nil
    self._now_fn = opts and opts.now_fn or nil
end

---惰性读取指定 `key` 在当前周期已消耗的次数（跨周期自动视作 `0`）。
---@param key string
---@param period game.QuotaPeriod
---@param now integer?
---@return integer
function Quota:get(key, period, now)
    assert_key(key)
    assert_period(period)
    local rec = self.records[key]
    if not rec or rec.period ~= period then
        return 0
    end
    local idx = current_period_index(self, period, now)
    if rec.index ~= idx then
        return 0
    end
    return rec.used
end

---计算当前周期剩余可用额度。
---@param key string
---@param period game.QuotaPeriod
---@param limit integer
---@param now integer?
---@return integer
function Quota:remaining(key, period, limit, now)
    assert(type(limit) == "number" and math.type(limit) == "integer" and limit >= 0, "limit 必须是非负整数")
    local used = self:get(key, period, now)
    if used >= limit then
        return 0
    end
    return limit - used
end

---预检当前周期是否允许消耗 `amount`（默认 `1`），不修改任何状态。
---@param key string
---@param period game.QuotaPeriod
---@param limit integer
---@param amount integer?
---@param now integer?
---@return boolean ok
---@return integer remaining
function Quota:can_consume(key, period, limit, amount, now)
    local delta = amount == nil and 1 or amount
    assert(type(delta) == "number" and math.type(delta) == "integer" and delta >= 1, "amount 必须是正整数")
    local rem = self:remaining(key, period, limit, now)
    return rem >= delta, rem
end

---尝试在当前周期消耗 `amount`（默认 `1`）额度；成功返回 `true, new_used`，超限返回 `false, remaining`。
---@param key string
---@param period game.QuotaPeriod
---@param limit integer
---@param amount integer?
---@param now integer?
---@return boolean ok
---@return integer used_or_remaining
function Quota:consume(key, period, limit, amount, now)
    assert_key(key)
    assert_period(period)
    assert(type(limit) == "number" and math.type(limit) == "integer" and limit >= 0, "limit 必须是非负整数")
    local delta = amount == nil and 1 or amount
    assert(type(delta) == "number" and math.type(delta) == "integer" and delta >= 1, "amount 必须是正整数")

    local idx = current_period_index(self, period, now)
    local rec = self.records[key]
    local used = (rec and rec.period == period and rec.index == idx) and rec.used or 0
    if delta > MAX_INT - used or (used + delta) > limit then
        return false, used >= limit and 0 or (limit - used)
    end

    local next_used = used + delta
    self.records[key] = {
        period = period,
        index = idx,
        used = next_used,
    }
    return true, next_used
end

---清空指定 `key` 的配额记录。
---@param key string
function Quota:reset(key)
    assert_key(key)
    self.records[key] = nil
end

---清理已经跨过当前周期的陈旧条目，控制存档体积。
---@param now integer?
---@return integer removed
function Quota:prune(now)
    local removed = 0
    for key, rec in pairs(self.records) do
        if rec.period ~= "permanent" then
            local idx = current_period_index(self, rec.period, now)
            if rec.index ~= idx then
                self.records[key] = nil
                removed = removed + 1
            end
        end
    end
    return removed
end

---导出纯 BSON 安全存档表。
---@return table<string, game.QuotaRecord>
function Quota:dump()
    local out = {}
    for key, rec in pairs(self.records) do
        out[key] = {
            period = rec.period,
            index = rec.index,
            used = rec.used,
        }
    end
    return out
end

---从存档还原配额记录（容忍旧档为 `nil`）。
---@param data table?
function Quota:load(data)
    self.records = {}
    if type(data) ~= "table" then
        return
    end
    for key, rec in pairs(data) do
        if
            type(key) == "string"
            and type(rec) == "table"
            and VALID_PERIODS[rec.period]
            and type(rec.index) == "number"
            and math.type(rec.index) == "integer"
            and type(rec.used) == "number"
            and math.type(rec.used) == "integer"
            and rec.used >= 0
        then
            self.records[key] = {
                period = rec.period,
                index = rec.index,
                used = rec.used,
            }
        end
    end
end

return Quota
