local base_error = require("base_error")
local crypto = require("helper.crypto")
local bson_util = require("game.bson_util")
local calendar = require("game.calendar")
local clock = require("game.clock")

local DATACENTER_GROUP = "game"
local DATACENTER_OPEN_TIME_KEY = "server_meta_open_time"
local DATACENTER_CHANNEL_KEY = "server_meta_channel"
local DATACENTER_BOOT_ID_KEY = "node_boot_id"
local DEFAULT_DB_ADDR = ".database"
local DEFAULT_COLLECTION = "server_meta"
local META_DOC_PREFIX = "server:"

local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.server_meta"]

---@class game.ServerMetaDeps
---@field multicast table?
---@field datacenter table?
---@field rpc table?

---@class game.ServerMetaOptions
---@field deps game.ServerMetaDeps?
---@field db_addr network.RpcAddress?
---@field collection string?
---@field env string?
---@field force boolean?
---@field now integer?
---@field fallback_open_time integer?
---@field boot_id string?
---@field server_id integer?

---@class game.ServerMetaState
---@field open_time integer?
---@field boot_id string?
---@field ready boolean
---@field channel table?
---@field channel_id integer?
---@field pub_channel table?
---@field on_change (fun(new_open_time: integer?, prev_open_time: integer?))?
---@field deps game.ServerMetaDeps?
local state = (type(existing) == "table" and type(existing._state) == "table") and existing._state
    or {
        open_time = nil,
        boot_id = nil,
        ready = false,
        channel = nil,
        channel_id = nil,
        pub_channel = nil,
        on_change = nil,
        deps = nil,
    }
if state.ready == nil then
    state.ready = state.channel ~= nil or state.pub_channel ~= nil or state.boot_id ~= nil
end

---@class game.ServerMeta
---@field _state game.ServerMetaState
local ServerMeta = {
    _state = state,
}

---@param key "multicast"|"datacenter"|"rpc"
---@param module_name string
---@param opts game.ServerMetaOptions?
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

---@param raw any
---@return integer?
local function normalize_open_time(raw)
    if type(raw) == "number" and math.type(raw) == "integer" and raw > 0 then
        return raw
    end
    return nil
end

---@param opts game.ServerMetaOptions?
---@return string doc_id
local function resolve_server_doc(opts)
    local server_id = opts and opts.server_id
    if server_id == nil then
        local ok_cfg, cfg = pcall(require, "etc.cfg")
        if ok_cfg and type(cfg) == "table" and type(cfg.server) == "table" then
            server_id = cfg.server.server_id
        end
    end
    assert(
        type(server_id) == "number" and math.type(server_id) == "integer" and server_id >= 1,
        "server_meta 缺少合法的 server.server_id 配置"
    )
    return META_DOC_PREFIX .. tostring(server_id)
end

---@param action string
local function assert_ready(action)
    assert(state.ready == true, "game.server_meta 尚未就绪，请先执行 init 或 attach: " .. action)
end

---配置默认依赖注入（主要供单元测试使用）。
---@param deps game.ServerMetaDeps?
function ServerMeta.set_deps(deps)
    assert(deps == nil or type(deps) == "table", "deps 必须是 table 或 nil")
    state.deps = deps
end

---在节点 `main.lua` 启动阶段（`.database` 启动后）加载 `server_meta` 单文档并初始化组播通道。
---允许开服时间尚未设置（`open_time = nil`）时正常起服，后续通过 GM `set_open_time` 动态写入并全服同步。
---@param opts game.ServerMetaOptions?
---@return integer? open_time
function ServerMeta.init(opts)
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")
    local rpc = get_dep("rpc", "network.rpc", opts)
    local multicast = get_dep("multicast", "skynet.multicast", opts)
    local datacenter = get_dep("datacenter", "skynet.datacenter", opts)
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local doc_id = resolve_server_doc(opts)

    local code, doc = rpc.call(db_addr, "find_one", collection, { _id = doc_id })
    assert(code == base_error.succ, "加载 server_meta 失败 code=" .. tostring(code))

    local loaded_open_time = type(doc) == "table" and normalize_open_time(doc.open_time) or nil
    if loaded_open_time == nil then
        local fallback = opts and opts.fallback_open_time
        if fallback == nil then
            local ok_cfg, cfg = pcall(require, "etc.cfg")
            if ok_cfg and type(cfg) == "table" and type(cfg.server) == "table" then
                fallback = cfg.server.open_time
            end
        end
        loaded_open_time = normalize_open_time(fallback)
    end
    state.open_time = loaded_open_time

    local boot_id = (opts and type(opts.boot_id) == "string" and opts.boot_id ~= "") and opts.boot_id
        or state.boot_id
        or crypto.random_hex(16)
    state.boot_id = boot_id

    if state.pub_channel == nil then
        local ch = multicast.new()
        state.pub_channel = ch
        state.channel_id = ch.channel
    end
    datacenter.set(DATACENTER_GROUP, DATACENTER_CHANNEL_KEY, state.pub_channel.channel)
    datacenter.set(DATACENTER_GROUP, DATACENTER_OPEN_TIME_KEY, state.open_time or 0)
    datacenter.set(DATACENTER_GROUP, DATACENTER_BOOT_ID_KEY, boot_id)
    state.ready = true
    return state.open_time
end

---处理开服时间变更组播通知。
---@param msg any
function ServerMeta._on_multicast(msg)
    if type(msg) ~= "table" then
        return
    end
    local new_open_time = normalize_open_time(msg.open_time)
    local prev = state.open_time
    if prev == new_open_time and msg.has_prev == true then
        prev = normalize_open_time(msg.prev_open_time)
    end
    state.open_time = new_open_time
    if type(state.on_change) == "function" then
        local ok, err = xpcall(state.on_change, debug.traceback, state.open_time, prev)
        if not ok then
            require("log").failure("game.server_meta", "on_change", err)
        end
    end
end

---在业务服务 `init()` 中订阅开服时间变更并初始化本地缓存；频道尚未初始化时直接抛错（fail-fast）。
---@param on_change (fun(new_open_time: integer?, prev_open_time: integer?))?
---@param opts game.ServerMetaOptions?
---@return true
function ServerMeta.attach(on_change, opts)
    assert(on_change == nil or type(on_change) == "function", "on_change 必须是函数或 nil")
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")

    if state.channel ~= nil then
        state.on_change = on_change
        state.ready = true
        return true
    end

    local ok_dc, datacenter = pcall(get_dep, "datacenter", "skynet.datacenter", opts)
    assert(
        ok_dc and type(datacenter) == "table" and type(datacenter.get) == "function",
        "game.server_meta.attach 缺少合法的 datacenter 依赖: " .. tostring(not ok_dc and datacenter or "")
    )
    local ok_ch, ch_id = pcall(datacenter.get, DATACENTER_GROUP, DATACENTER_CHANNEL_KEY)
    assert(
        ok_ch and ch_id ~= nil,
        "game.server_meta 尚未初始化组播通道，请先在 main 中调用 init"
        .. (not ok_ch and (": " .. tostring(ch_id)) or "")
    )
    local stored_ot = datacenter.get(DATACENTER_GROUP, DATACENTER_OPEN_TIME_KEY)
    state.open_time = normalize_open_time(stored_ot)
    local stored_boot = datacenter.get(DATACENTER_GROUP, DATACENTER_BOOT_ID_KEY)
    if type(stored_boot) == "string" and stored_boot ~= "" then
        state.boot_id = stored_boot
    end

    local multicast = get_dep("multicast", "skynet.multicast", opts)
    state.on_change = on_change
    state.channel_id = ch_id
    local ch = multicast.new({
        channel = ch_id,
        dispatch = function(_self, _source, msg)
            ServerMeta._on_multicast(msg)
        end,
    })
    ch:subscribe()
    state.channel = ch
    state.ready = true
    return true
end

---仅同步本节点本地缓存与组播（供多 `game` 节点对端同步使用，不重复写库）。
---@param open_time integer?
---@param opts game.ServerMetaOptions?
---@return integer?
function ServerMeta.publish_local(open_time, opts)
    local prev = state.open_time
    local normalized = normalize_open_time(open_time)
    state.open_time = normalized
    state.ready = true
    local ok_dc, datacenter = pcall(get_dep, "datacenter", "skynet.datacenter", opts)
    if ok_dc and type(datacenter) == "table" and type(datacenter.set) == "function" then
        pcall(datacenter.set, DATACENTER_GROUP, DATACENTER_OPEN_TIME_KEY, normalized or 0)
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
        state.pub_channel:publish({
            open_time = normalized or 0,
            prev_open_time = prev or 0,
            has_prev = true,
        })
    end
    return normalized
end

---@param raw any
---@return string[]? list
---@return string? err
local function normalize_whitelist_array(raw)
    if raw == nil then
        return {}, nil
    end
    if type(raw) ~= "table" then
        return nil, "whitelist must be a table"
    end
    local seen = {}
    local out = {}
    for k, v in pairs(raw) do
        local acc
        if type(k) == "number" and math.type(k) == "integer" and type(v) == "string" and v ~= "" then
            acc = v
        elseif type(k) == "string" and k ~= "" and type(v) == "boolean" then
            if v then
                acc = k
            end
        else
            return nil, "whitelist contains invalid entry"
        end
        if acc ~= nil then
            local ok_s, s_err = bson_util.check_safe_string(acc, "maintenance whitelist", false)
            if not ok_s then
                return nil, tostring(s_err)
            end
            if not seen[acc] then
                seen[acc] = true
                out[#out + 1] = acc
            end
        end
    end
    table.sort(out)
    return out, nil
end

---从 MongoDB `server_meta` 单文档读取本服维护状态；读库失败直接抛错（fail-fast，绝不当成非维护放行）。
---@param opts game.ServerMetaOptions?
---@return { enabled: boolean, maintain_at: integer, whitelist: string[] }
function ServerMeta.load_maintenance(opts)
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")
    local rpc = get_dep("rpc", "network.rpc", opts)
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local doc_id = resolve_server_doc(opts)

    local code, doc = rpc.call(db_addr, "find_one", collection, { _id = doc_id })
    assert(code == base_error.succ, "加载 server_meta 维护状态失败 code=" .. tostring(code))
    if type(doc) ~= "table" then
        return {
            enabled = false,
            maintain_at = 0,
            whitelist = {},
        }
    end
    local maintain_at = 0
    if type(doc.maintenance_maintain_at) == "number"
        and math.type(doc.maintenance_maintain_at) == "integer"
        and doc.maintenance_maintain_at >= 0
    then
        maintain_at = doc.maintenance_maintain_at
    end
    local whitelist, wl_err = normalize_whitelist_array(doc.maintenance_whitelist)
    assert(whitelist ~= nil, "server_meta 维护白名单格式非法: " .. tostring(wl_err))
    return {
        enabled = doc.maintenance_enabled == true,
        maintain_at = maintain_at,
        whitelist = whitelist,
    }
end

---将本服维护状态经 `$set` 写入 MongoDB `server_meta`（白名单存为账号字符串数组兼容含 `.` 邮箱，且不覆盖开服时间）。
---@param maint { enabled: boolean, maintain_at: integer?, whitelist: table? }
---@param opts game.ServerMetaOptions?
---@return boolean ok
---@return string? err
function ServerMeta.save_maintenance(maint, opts)
    if type(maint) ~= "table" then
        return false, "maintenance state must be a table"
    end
    if type(maint.enabled) ~= "boolean" then
        return false, "maintenance enabled must be a boolean"
    end
    local maintain_at = maint.maintain_at == nil and 0 or maint.maintain_at
    if type(maintain_at) ~= "number" or math.type(maintain_at) ~= "integer" or maintain_at < 0 then
        return false, "maintenance maintain_at must be a non-negative integer"
    end
    local whitelist, wl_err = normalize_whitelist_array(maint.whitelist)
    if whitelist == nil then
        return false, wl_err
    end
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")

    local rpc = get_dep("rpc", "network.rpc", opts)
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local doc_id = resolve_server_doc(opts)
    local code = rpc.call_no_timeout(db_addr, "store_fields", collection, { _id = doc_id }, {
        maintenance_enabled = maint.enabled,
        maintenance_maintain_at = maintain_at,
        maintenance_whitelist = whitelist,
        maintenance_updated_at = os.time(),
    }, { upsert = true })
    if code ~= base_error.succ then
        return false, "store server_meta maintenance failed: " .. tostring(code)
    end
    return true, nil
end

---动态设置开服时间（写入 MongoDB `server_meta` 并广播刷新本节点全部服务缓存）。
---生产环境（或无法解析运行环境时按 fail-closed 视作生产环境）若服务器已正式开服，必须显式传入 `opts.force = true` 防误改。
---@param open_time integer
---@param opts game.ServerMetaOptions?
---@return boolean ok
---@return string? err
function ServerMeta.set_open_time(open_time, opts)
    if type(open_time) ~= "number" or math.type(open_time) ~= "integer" or open_time < 1 then
        return false, "open_time must be a positive integer"
    end
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")

    local env_name = opts and opts.env
    if env_name == nil then
        local ok_cfg, cfg = pcall(require, "etc.cfg")
        if ok_cfg and type(cfg) == "table" and type(cfg.runtime) == "table" then
            env_name = cfg.runtime.env
        end
    end
    if type(env_name) ~= "string" or env_name == "" then
        env_name = "prod"
    end
    local now = (opts and opts.now) or clock.now()
    if env_name == "prod" and ServerMeta.is_opened(now) and not (opts and opts.force == true) then
        return false, "server already opened in prod; force=true required"
    end

    local rpc = get_dep("rpc", "network.rpc", opts)
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local doc_id = resolve_server_doc(opts)
    local code = rpc.call_no_timeout(db_addr, "store_fields", collection, { _id = doc_id }, {
        open_time = open_time,
        updated_at = os.time(),
    }, { upsert = true })
    if code ~= base_error.succ then
        return false, "store server_meta failed: " .. tostring(code)
    end

    ServerMeta.publish_local(open_time, opts)
    return true, nil
end

---返回当前缓存的开服时间戳（未设置时返回 `nil`；未就绪时直接抛错）。
---@return integer?
function ServerMeta.get_open_time()
    assert_ready("get_open_time")
    return state.open_time
end

---返回当前节点进程级共享启动标识（由 `main.lua` 调用 `ServerMeta.init()` 写入 `datacenter`，供 `login` 与 `agent` 同源读取；未就绪时直接抛错）。
---@return string?
function ServerMeta.get_boot_id()
    assert_ready("get_boot_id")
    return state.boot_id
end

---返回服务器在指定时间（默认 `game.clock.now()`）是否已正式开服（未就绪时直接抛错）。
---@param now integer?
---@return boolean
function ServerMeta.is_opened(now)
    assert_ready("is_opened")
    return calendar.is_opened(now or clock.now(), state.open_time)
end

---返回当前开服第几天（A 方案：未设置开服时间或尚未到开服逻辑日时安全返回 `1`；未就绪时直接抛错）。
---@param now integer?
---@param cal_cfg (game.CalendarConfig|{ calendar: game.CalendarConfig? })?
---@return integer
function ServerMeta.open_day(now, cal_cfg)
    assert_ready("open_day")
    return calendar.open_day(now or clock.now(), state.open_time, cal_cfg)
end

---在服务 `close()` 中退订开服时间组播通道。
function ServerMeta.detach()
    if state.channel ~= nil then
        pcall(state.channel.unsubscribe, state.channel)
        state.channel = nil
    end
    state.on_change = nil
    state.ready = false
end

---彻底重置模块状态（仅供单元测试使用）。
function ServerMeta.reset()
    ServerMeta.detach()
    state.open_time = nil
    state.boot_id = nil
    state.pub_channel = nil
    state.channel_id = nil
    state.deps = nil
end

return ServerMeta
