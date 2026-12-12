local DATACENTER_GROUP = "game"
local DATACENTER_OFFSET_KEY = "clock_offset"
local DATACENTER_CHANNEL_KEY = "clock_channel"

local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.clock"]

---@class game.ClockDeps
---@field multicast table?
---@field datacenter table?

---@class game.ClockOptions
---@field deps game.ClockDeps?

---@class game.ClockState
---@field offset_sec integer
---@field channel table?
---@field channel_id integer?
---@field pub_channel table?
---@field on_change (fun(new_offset: integer, prev_offset: integer))?
---@field deps game.ClockDeps?
local state = (type(existing) == "table" and type(existing._state) == "table") and existing._state
    or {
        offset_sec = 0,
        channel = nil,
        channel_id = nil,
        pub_channel = nil,
        on_change = nil,
        deps = nil,
    }

---@class game.Clock
---@field _state game.ClockState
local Clock = {
    _state = state,
}

---@param key "multicast"|"datacenter"
---@param module_name string
---@param opts game.ClockOptions?
---@return table
local function get_dep(key, module_name, opts)
    local override = opts and opts.deps and opts.deps[key]
    if override ~= nil then
        return override
    end
    if state.deps and state.deps[key] ~= nil then
        return state.deps[key]
    end
    return require(module_name)
end

---@return number
local function wall_time_sec()
    local skynet = package.loaded["skynet"]
    if type(skynet) == "table" and type(skynet.time) == "function" then
        return skynet.time()
    end
    return os.time()
end

---@param env string?
---@return string?
local function resolve_env(env)
    if env ~= nil then
        return env
    end
    local ok, cfg = pcall(require, "etc.cfg")
    if ok and type(cfg) == "table" and type(cfg.runtime) == "table" then
        return cfg.runtime.env
    end
    return nil
end

---配置默认依赖注入（主要供单元测试使用）。
---@param deps game.ClockDeps?
function Clock.set_deps(deps)
    assert(deps == nil or type(deps) == "table", "deps 必须是 table 或 nil")
    state.deps = deps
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

---返回当前物理墙钟时间戳（秒，整数，不受逻辑时钟偏移影响）。
---@return integer
function Clock.wall_now()
    return math.floor(wall_time_sec())
end

---返回当前逻辑时钟偏移量（秒）。
---@return integer
function Clock.get_offset()
    return state.offset_sec
end

---设置本服务 VM 的逻辑时钟偏移量（仅限非 `prod` 环境用于测试跨日/跨周等时间逻辑）。
---@param sec integer
---@param env string?
---@return integer
function Clock.set_offset(sec, env)
    assert(type(sec) == "number" and math.type(sec) == "integer", "时钟偏移秒数必须是整数")
    local effective_env = resolve_env(env)
    assert(
        type(effective_env) == "string" and effective_env ~= "" and effective_env ~= "prod",
        "生产环境或未知环境禁止修改逻辑时钟偏移"
    )
    state.offset_sec = sec
    return state.offset_sec
end

---在节点 `main.lua` 启动阶段创建全服务逻辑时钟组播频道并写入 `datacenter`。
---@param opts game.ClockOptions?
---@return integer channel_id
function Clock.init(opts)
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")
    local multicast = get_dep("multicast", "skynet.multicast", opts)
    local datacenter = get_dep("datacenter", "skynet.datacenter", opts)
    if state.pub_channel == nil then
        local ch = multicast.new()
        state.pub_channel = ch
        state.channel_id = ch.channel
    end
    datacenter.set(DATACENTER_GROUP, DATACENTER_CHANNEL_KEY, state.pub_channel.channel)
    datacenter.set(DATACENTER_GROUP, DATACENTER_OFFSET_KEY, state.offset_sec)
    return state.pub_channel.channel
end

---处理时钟偏移组播更新（通过模块表动态查找以兼容热修）。
---@param msg any
function Clock._on_multicast(msg)
    if type(msg) ~= "table" or type(msg.offset_sec) ~= "number" or math.type(msg.offset_sec) ~= "integer" then
        return
    end
    local prev = state.offset_sec
    if prev == msg.offset_sec and type(msg.prev_offset) == "number" and math.type(msg.prev_offset) == "integer" then
        prev = msg.prev_offset
    end
    state.offset_sec = msg.offset_sec
    if type(state.on_change) == "function" then
        local ok, err = xpcall(state.on_change, debug.traceback, state.offset_sec, prev)
        if not ok then
            require("log").failure("game.clock", "on_change", err)
        end
    end
end

---在业务服务 `init()` 中接入逻辑时钟同步（读取当前 `datacenter` 偏移并订阅后续变更）。
---若节点未调用 `Clock.init()`（如轻单测环境），安全保持本地偏移 0 并返回 `false`。
---@param on_change (fun(new_offset: integer, prev_offset: integer))?
---@param opts game.ClockOptions?
---@return boolean attached
function Clock.attach(on_change, opts)
    assert(on_change == nil or type(on_change) == "function", "on_change 必须是函数或 nil")
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")

    if state.channel ~= nil then
        state.on_change = on_change
        return true
    end

    local ok_dc, datacenter = pcall(get_dep, "datacenter", "skynet.datacenter", opts)
    if not ok_dc or type(datacenter) ~= "table" or type(datacenter.get) ~= "function" then
        return false
    end
    local ok_ch, ch_id = pcall(datacenter.get, DATACENTER_GROUP, DATACENTER_CHANNEL_KEY)
    if not ok_ch or ch_id == nil then
        return false
    end
    local ok_off, stored = pcall(datacenter.get, DATACENTER_GROUP, DATACENTER_OFFSET_KEY)
    if ok_off and type(stored) == "number" and math.type(stored) == "integer" then
        state.offset_sec = stored
    end

    local multicast = get_dep("multicast", "skynet.multicast", opts)
    state.on_change = on_change
    state.channel_id = ch_id
    local ch = multicast.new({
        channel = ch_id,
        dispatch = function(_self, _source, msg)
            Clock._on_multicast(msg)
        end,
    })
    ch:subscribe()
    state.channel = ch
    return true
end

---修改本节点逻辑时钟偏移并广播给节点内全部已 `attach` 的服务（非 `prod` 强拦截）。
---@param sec integer
---@param env string?
---@param opts game.ClockOptions?
---@return integer
function Clock.publish_offset(sec, env, opts)
    local prev = state.offset_sec
    Clock.set_offset(sec, env)
    local ok_dc, datacenter = pcall(get_dep, "datacenter", "skynet.datacenter", opts)
    if ok_dc and type(datacenter) == "table" and type(datacenter.set) == "function" then
        pcall(datacenter.set, DATACENTER_GROUP, DATACENTER_OFFSET_KEY, sec)
        if state.pub_channel == nil then
            local ok_ch, ch_id = pcall(datacenter.get, DATACENTER_GROUP, DATACENTER_CHANNEL_KEY)
            ch_id = (ok_ch and ch_id) or state.channel_id
            if ch_id ~= nil then
                local ok_mc, multicast = pcall(get_dep, "multicast", "skynet.multicast", opts)
                if ok_mc and type(multicast) == "table" then
                    state.pub_channel = multicast.new({ channel = ch_id })
                    state.channel_id = ch_id
                end
            end
        end
    end
    if state.pub_channel ~= nil then
        state.pub_channel:publish({ offset_sec = sec, prev_offset = prev })
    end
    return state.offset_sec
end

---在服务 `close()` 中退订时钟组播通道。
function Clock.detach()
    if state.channel ~= nil then
        pcall(state.channel.unsubscribe, state.channel)
        state.channel = nil
    end
    state.on_change = nil
end

---彻底重置模块状态（仅供单元测试使用）。
function Clock.reset()
    Clock.detach()
    state.offset_sec = 0
    state.pub_channel = nil
    state.channel_id = nil
    state.deps = nil
end

return Clock
