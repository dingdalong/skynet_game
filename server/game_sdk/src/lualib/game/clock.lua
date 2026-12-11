local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.clock"]

---@class game.ClockState
---@field offset_sec integer
local state = (type(existing) == "table" and type(existing._state) == "table") and existing._state
    or {
        offset_sec = 0,
    }

---@class game.Clock
---@field _state game.ClockState
local Clock = {
    _state = state,
}

---@return number
local function wall_time_sec()
    local skynet = package.loaded["skynet"]
    if type(skynet) == "table" and type(skynet.time) == "function" then
        return skynet.time()
    end
    return os.time()
end

---返回当前逻辑时间戳（秒，整数）。
---@return integer
function Clock.now()
    return math.floor(wall_time_sec()) + state.offset_sec
end

---返回当前逻辑时间戳（毫秒，整数）。
---@return integer
function Clock.now_ms()
    return math.floor(wall_time_sec() * 1000 + 0.5) + state.offset_sec * 1000
end

---返回当前逻辑时钟偏移量（秒）。
---@return integer
function Clock.get_offset()
    return state.offset_sec
end

---设置逻辑时钟偏移量（仅限非 `prod` 环境用于测试跨日/跨周等时间逻辑）。
---@param sec integer
---@param env string?
---@return integer
function Clock.set_offset(sec, env)
    assert(type(sec) == "number" and math.type(sec) == "integer", "时钟偏移秒数必须是整数")
    local effective_env = env
    if effective_env == nil then
        local ok, cfg = pcall(require, "etc.cfg")
        if ok and type(cfg) == "table" and type(cfg.runtime) == "table" then
            effective_env = cfg.runtime.env
        end
    end
    assert(
        type(effective_env) == "string" and effective_env ~= "" and effective_env ~= "prod",
        "生产环境或未知环境禁止修改逻辑时钟偏移"
    )
    state.offset_sec = sec
    return state.offset_sec
end

return Clock
