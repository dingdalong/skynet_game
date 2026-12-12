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

---Howard Hinnant 纯整数格里高利历算法：由 1970-01-01 起的天数还原 `(year, month, day)`，不依赖容器 OS 时区。
---@param z integer
---@return integer year
---@return integer month
---@return integer day
local function civil_from_days(z)
    local shifted = z + 719468
    local era = shifted // 146097
    local doe = shifted - era * 146097
    local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    local y = yoe + era * 400
    local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    local mp = (5 * doy + 2) // 153
    local d = doy - (153 * mp + 2) // 5 + 1
    local m = mp < 10 and (mp + 3) or (mp - 9)
    if m <= 2 then
        y = y + 1
    end
    return y, m, d
end

---Howard Hinnant 纯整数格里高利历算法：由 `(year, month, day)` 计算自 1970-01-01 起的天数。
---@param year integer
---@param month integer
---@param day integer
---@return integer
local function days_from_civil(year, month, day)
    local y = month <= 2 and (year - 1) or year
    local era = y // 400
    local yoe = y - era * 400
    local mp = month > 2 and (month - 3) or (month + 9)
    local doy = (153 * mp + 2) // 5 + day - 1
    local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468
end

---@param year integer
---@param month integer
---@return integer
local function days_in_month(year, month)
    if month == 2 then
        local is_leap = (year % 4 == 0 and year % 100 ~= 0) or (year % 400 == 0)
        return is_leap and 29 or 28
    end
    if month == 4 or month == 6 or month == 9 or month == 11 then
        return 30
    end
    return 31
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

---计算逻辑月序号（`year * 12 + (month - 1)`，严格单调递增，不依赖 OS 时区）。
---@param ts integer
---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return integer
function Calendar.month_index(ts, cfg)
    local day = Calendar.day_index(ts, cfg)
    local year, month = civil_from_days(day)
    return year * 12 + (month - 1)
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

---计算下一次逻辑跨周（周一重置点）的 Unix 秒时间戳。
---@param ts integer
---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return integer
function Calendar.next_week_start(ts, cfg)
    local stamp = assert_timestamp(ts)
    local tz, reset = resolve_offsets(cfg)
    local current_week = (stamp + tz - reset + MONDAY_ALIGN_OFFSET_SEC) // SECONDS_PER_WEEK
    return (current_week + 1) * SECONDS_PER_WEEK - MONDAY_ALIGN_OFFSET_SEC - tz + reset
end

---计算下一次逻辑跨月（次月 1 日重置点）的 Unix 秒时间戳。
---@param ts integer
---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return integer
function Calendar.next_month_start(ts, cfg)
    local stamp = assert_timestamp(ts)
    local tz, reset = resolve_offsets(cfg)
    local current_day = (stamp + tz - reset) // SECONDS_PER_DAY
    local year, month = civil_from_days(current_day)
    local next_year = month == 12 and (year + 1) or year
    local next_month = month == 12 and 1 or (month + 1)
    return days_from_civil(next_year, next_month, 1) * SECONDS_PER_DAY - tz + reset
end

---计算两个时间戳之间的逻辑日差（`day_index(ts_b) - day_index(ts_a)`）。
---@param ts_a integer
---@param ts_b integer
---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return integer
function Calendar.day_diff(ts_a, ts_b, cfg)
    return Calendar.day_index(ts_b, cfg) - Calendar.day_index(ts_a, cfg)
end

---判断两个时间戳是否处于同一逻辑日。
---@param ts_a integer
---@param ts_b integer
---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return boolean
function Calendar.is_same_logic_day(ts_a, ts_b, cfg)
    return Calendar.day_index(ts_a, cfg) == Calendar.day_index(ts_b, cfg)
end

---判断两个时间戳是否处于同一逻辑周。
---@param ts_a integer
---@param ts_b integer
---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return boolean
function Calendar.is_same_logic_week(ts_a, ts_b, cfg)
    return Calendar.week_index(ts_a, cfg) == Calendar.week_index(ts_b, cfg)
end

---判断两个时间戳是否处于同一逻辑月。
---@param ts_a integer
---@param ts_b integer
---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return boolean
function Calendar.is_same_logic_month(ts_a, ts_b, cfg)
    return Calendar.month_index(ts_a, cfg) == Calendar.month_index(ts_b, cfg)
end

---判断在指定时间戳 `now` 下是否已正式开服（`open_time` 未设置或为 `0` 时返回 `false`）。
---@param now integer
---@param open_time integer?
---@return boolean
function Calendar.is_opened(now, open_time)
    local stamp = assert_timestamp(now)
    if open_time == nil or open_time == 0 then
        return false
    end
    assert(type(open_time) == "number" and math.type(open_time) == "integer" and open_time > 0, "open_time 必须是正整数或 nil")
    return stamp >= open_time
end

---计算开服第几天（A 方案：未设置 `open_time` 或尚未到达开服逻辑日时安全返回 `1`，是否正式开服请配合 `is_opened` 判断）。
---@param now integer
---@param open_time integer?
---@param cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return integer
function Calendar.open_day(now, open_time, cfg)
    local stamp = assert_timestamp(now)
    if open_time == nil or open_time == 0 then
        return 1
    end
    assert(type(open_time) == "number" and math.type(open_time) == "integer" and open_time > 0, "open_time 必须是正整数或 nil")
    local diff = Calendar.day_index(stamp, cfg) - Calendar.day_index(open_time, cfg) + 1
    return diff >= 1 and diff or 1
end

---按显式 `tz_offset_sec` 解析日期时间串（支持 `"YYYY-MM-DD HH:MM:SS"` 与 `"YYYY-MM-DD"`），完全不依赖容器 OS 时区。
---@param text string
---@param cfg_or_tz (integer|game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return integer
function Calendar.parse_datetime(text, cfg_or_tz)
    assert(type(text) == "string" and text ~= "", "日期时间字符串必须是非空字符串")
    local tz
    if type(cfg_or_tz) == "number" then
        assert(math.type(cfg_or_tz) == "integer", "tz_offset_sec 必须是整数")
        tz = cfg_or_tz
    else
        tz = resolve_offsets(cfg_or_tz)
    end

    local y_s, m_s, d_s, h_s, min_s, s_s = text:match("^(%d%d%d%d)%-(%d%d)%-(%d%d) (%d%d):(%d%d):(%d%d)$")
    if not y_s then
        y_s, m_s, d_s = text:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
        h_s, min_s, s_s = "0", "0", "0"
    end
    assert(y_s ~= nil, "日期时间格式无效，应为 YYYY-MM-DD 或 YYYY-MM-DD HH:MM:SS: " .. text)

    local year = assert(math.tointeger(y_s))
    local month = assert(math.tointeger(m_s))
    local day = assert(math.tointeger(d_s))
    local hour = assert(math.tointeger(h_s))
    local minute = assert(math.tointeger(min_s))
    local second = assert(math.tointeger(s_s))

    assert(year >= 1970 and year <= 2999, "年份超出有效范围: " .. text)
    assert(month >= 1 and month <= 12, "月份无效: " .. text)
    assert(day >= 1 and day <= days_in_month(year, month), "日期无效: " .. text)
    assert(hour >= 0 and hour <= 23, "小时无效: " .. text)
    assert(minute >= 0 and minute <= 59, "分钟无效: " .. text)
    assert(second >= 0 and second <= 59, "秒数无效: " .. text)

    local days = days_from_civil(year, month, day)
    return days * SECONDS_PER_DAY + hour * 3600 + minute * 60 + second - tz
end

return Calendar
