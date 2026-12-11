local SECONDS_PER_DAY = 86400
local SECONDS_PER_WEEK = 7 * SECONDS_PER_DAY
-- 1970-01-01 为周四，加 3 天对齐到周一 00:00 作为周起点。
local MONDAY_ALIGN_OFFSET_SEC = 3 * SECONDS_PER_DAY
local DEFAULT_TZ_OFFSET_SEC = 8 * 3600
local DEFAULT_RESET_OFFSET_SEC = 0

---@class game.Calendar
local Calendar = {}

---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return integer tz_offset_sec
---@return integer reset_offset_sec
local function resolve_offsets(cfg)
    local source = cfg
    if source == nil then
        local loaded = package.loaded["etc.cfg"]
        if type(loaded) == "table" and type(loaded.calendar) == "table" then
            source = loaded.calendar
        end
    elseif type(source) == "table" and type(source.calendar) == "table" then
        source = source.calendar
    end

    local tz = DEFAULT_TZ_OFFSET_SEC
    local reset = DEFAULT_RESET_OFFSET_SEC
    if source ~= nil then
        assert(type(source) == "table", "calendar 配置必须是 table")
        if source.tz_offset_sec ~= nil then
            tz = source.tz_offset_sec
        end
        if source.reset_offset_sec ~= nil then
            reset = source.reset_offset_sec
        end
    end

    assert(type(tz) == "number" and math.type(tz) == "integer", "tz_offset_sec 必须是整数")
    assert(
        type(reset) == "number" and math.type(reset) == "integer" and reset >= 0 and reset < SECONDS_PER_DAY,
        "reset_offset_sec 必须是 0 到 86399 的整数"
    )
    return tz, reset
end

---@param ts any
---@return integer
local function assert_timestamp(ts)
    assert(type(ts) == "number" and math.type(ts) == "integer", "时间戳 ts 必须是整数")
    return ts
end

---计算逻辑日序号（纯整数地板除）。
---@param ts integer
---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return integer
function Calendar.day_index(ts, cfg)
    local stamp = assert_timestamp(ts)
    local tz, reset = resolve_offsets(cfg)
    return (stamp + tz - reset) // SECONDS_PER_DAY
end

---计算逻辑周序号（周一为每周第一天，纯整数地板除）。
---@param ts integer
---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return integer
function Calendar.week_index(ts, cfg)
    local stamp = assert_timestamp(ts)
    local tz, reset = resolve_offsets(cfg)
    return (stamp + tz - reset + MONDAY_ALIGN_OFFSET_SEC) // SECONDS_PER_WEEK
end

---计算下一次逻辑跨日切换的 Unix 秒时间戳。
---@param ts integer
---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return integer
function Calendar.next_day_start(ts, cfg)
    local stamp = assert_timestamp(ts)
    local tz, reset = resolve_offsets(cfg)
    local current_day = (stamp + tz - reset) // SECONDS_PER_DAY
    return (current_day + 1) * SECONDS_PER_DAY - tz + reset
end

return Calendar
