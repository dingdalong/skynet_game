local DATACENTER_GROUP = "game"
local DATACENTER_KEY = "datatable_channel"

local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.datatable"]

---@class game.DataTableDeps
---@field sharetable table?
---@field multicast table?
---@field datacenter table?
---@field lfs table?
---@field datacheck (fun(name: string): (fun(data: table): table?)?)?

---@class game.DataTableOptions
---@field deps game.DataTableDeps?
---@field validators table<string, fun(data: table): table?>?

---@class game.DataTableState
---@field cache table<string, table>
---@field channel table?
---@field channel_id integer?
---@field on_reload (fun(names: string[]))?
---@field pub_channel table?
---@field deps game.DataTableDeps?
---@field table_names table<string, boolean>
local state = (type(existing) == "table" and type(existing._state) == "table") and existing._state
    or {
        cache = {},
        channel = nil,
        channel_id = nil,
        on_reload = nil,
        pub_channel = nil,
        deps = nil,
        table_names = {},
    }

---@class game.DataTable
---@field _state game.DataTableState
local DataTable = {
    _state = state,
}

---@param tbl table
local function clear_table(tbl)
    for key in pairs(tbl) do
        tbl[key] = nil
    end
end

---@param key "sharetable"|"multicast"|"datacenter"|"lfs"
---@param module_name string
---@param opts game.DataTableOptions?
---@return table
local function get_dep(key, module_name, opts)
    local override = opts and opts.deps and opts.deps[key]
    if override ~= nil then
        return override
    end
    if state.deps and state.deps[key] ~= nil then
        return state.deps[key]
    end
    local mod = require(module_name)
    return mod
end

---@param name string
---@param opts game.DataTableOptions?
---@return (fun(data: table): table?)?
local function resolve_validator(name, opts)
    if opts and opts.validators and opts.validators[name] ~= nil then
        local fn = opts.validators[name]
        assert(type(fn) == "function", "datacheck validator 必须是函数: " .. name)
        return fn
    end
    local resolver = (opts and opts.deps and opts.deps.datacheck) or (state.deps and state.deps.datacheck)
    if resolver ~= nil then
        local fn = resolver(name)
        assert(fn == nil or type(fn) == "function", "datacheck resolver 必须返回函数或 nil: " .. name)
        return fn
    end

    local check_mod_name = "datacheck." .. name
    local exists = package.loaded[check_mod_name] ~= nil
        or package.preload[check_mod_name] ~= nil
        or package.searchpath(check_mod_name, package.path) ~= nil
    if not exists then
        return nil
    end

    local mod = require(check_mod_name)
    if type(mod) == "function" then
        return mod
    end
    if type(mod) == "table" then
        if type(mod.check) == "function" then
            return mod.check
        end
        if type(mod[name]) == "function" then
            return mod[name]
        end
    end
    error("datacheck 模块必须导出函数或 check 方法: " .. check_mod_name)
end

---@param dir string
---@param lfs_mod table
---@return string clean_dir
---@return string[] names
local function scan_lua_files(dir, lfs_mod)
    assert(type(dir) == "string" and dir ~= "", "配表目录不能为空")
    local clean_dir = dir:gsub("/+$", "")
    assert(clean_dir ~= "", "配表目录路径无效")
    assert(lfs_mod.attributes(clean_dir, "mode") == "directory", "配表目录不存在: " .. clean_dir)

    local names = {}
    for entry in lfs_mod.dir(clean_dir) do
        local name = entry:match("^([%a_][%w_]*)%.lua$")
        if name then
            local full_path = clean_dir .. "/" .. entry
            if lfs_mod.attributes(full_path, "mode") == "file" then
                names[#names + 1] = name
            end
        end
    end
    table.sort(names)
    return clean_dir, names
end

---@param clean_dir string
---@param name string
---@param opts game.DataTableOptions?
---@return table
local function load_and_validate(clean_dir, name, opts)
    local path = clean_dir .. "/" .. name .. ".lua"
    -- 通过 io.open + load 绕过 Skynet codecache 对 loadfile 的按路径缓存，确保热重载读到最新源码，
    -- 同时保持 `"t"` 纯文本模式与 `{}` 空环境沙箱，禁止配表访问全局运行态。
    local file <close>, open_err = io.open(path, "rb")
    assert(file, string.format("打开配表失败 path=%s: %s", path, tostring(open_err)))
    local source, read_err = file:read("a")
    assert(type(source) == "string", string.format("读取配表失败 path=%s: %s", path, tostring(read_err)))
    local chunk, load_err = load(source, "@" .. path, "t", {})
    assert(chunk, string.format("加载配表失败 path=%s: %s", path, tostring(load_err)))
    local ok, data = pcall(chunk)
    assert(ok, string.format("执行配表失败 path=%s: %s", path, tostring(data)))
    assert(type(data) == "table", "配表必须返回 table: " .. path)

    local validator = resolve_validator(name, opts)
    if validator then
        local transformed = validator(data)
        if transformed ~= nil then
            assert(type(transformed) == "table", "datacheck 返回值必须是 table 或 nil: " .. name)
            data = transformed
        end
    end
    return data
end

---配置默认依赖注入（主要供单元测试使用）。
---@param deps game.DataTableDeps?
function DataTable.set_deps(deps)
    assert(deps == nil or type(deps) == "table", "deps 必须是 table 或 nil")
    state.deps = deps
end

---扫描目录并沙箱加载全部 `*.lua` 配表；仅在全部解析与 `datacheck` 通过后统一发布到 `sharetable` 并登记组播通道。
---@param dir string
---@param opts game.DataTableOptions?
---@return string[] loaded_names
function DataTable.load_dir(dir, opts)
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")
    local lfs_mod = get_dep("lfs", "lfs", opts)
    local sharetable = get_dep("sharetable", "skynet.sharetable", opts)
    local multicast = get_dep("multicast", "skynet.multicast", opts)
    local datacenter = get_dep("datacenter", "skynet.datacenter", opts)

    local clean_dir, names = scan_lua_files(dir, lfs_mod)
    ---@type table<string, table>
    local staged = {}
    for index = 1, #names do
        local name = names[index]
        staged[name] = load_and_validate(clean_dir, name, opts)
    end

    for index = 1, #names do
        local name = names[index]
        sharetable.loadtable(name, staged[name])
        state.table_names[name] = true
        state.cache[name] = nil
    end

    if state.pub_channel == nil then
        local ch = multicast.new()
        state.pub_channel = ch
        state.channel_id = ch.channel
    end
    datacenter.set(DATACENTER_GROUP, DATACENTER_KEY, state.pub_channel.channel)
    return names
end

---原子重载全部或指定配表：先全量加载校验，全部通过后再写入 `sharetable` 并组播通知各服务失效本地缓存。
---@param dir string
---@param names string[]?
---@param opts game.DataTableOptions?
---@return string[] reloaded_names
function DataTable.reload(dir, names, opts)
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")
    local lfs_mod = get_dep("lfs", "lfs", opts)
    local sharetable = get_dep("sharetable", "skynet.sharetable", opts)
    local multicast = get_dep("multicast", "skynet.multicast", opts)
    local datacenter = get_dep("datacenter", "skynet.datacenter", opts)

    local clean_dir
    local target_names
    if names == nil then
        clean_dir, target_names = scan_lua_files(dir, lfs_mod)
    else
        assert(type(dir) == "string" and dir ~= "", "配表目录不能为空")
        clean_dir = dir:gsub("/+$", "")
        assert(lfs_mod.attributes(clean_dir, "mode") == "directory", "配表目录不存在: " .. clean_dir)
        assert(type(names) == "table" and #names > 0, "reload names 必须是非空数组或 nil")
        local seen = {}
        target_names = {}
        for index = 1, #names do
            local name = names[index]
            assert(
                type(name) == "string" and name:match("^[%a_][%w_]*$") ~= nil,
                "非法配表名: " .. tostring(name)
            )
            if not seen[name] then
                seen[name] = true
                target_names[#target_names + 1] = name
            end
        end
        table.sort(target_names)
    end

    ---@type table<string, table>
    local staged = {}
    for index = 1, #target_names do
        local name = target_names[index]
        staged[name] = load_and_validate(clean_dir, name, opts)
    end

    for index = 1, #target_names do
        local name = target_names[index]
        sharetable.loadtable(name, staged[name])
        state.table_names[name] = true
        state.cache[name] = nil
    end

    if state.pub_channel == nil then
        local ch_id = datacenter.get(DATACENTER_GROUP, DATACENTER_KEY)
        if ch_id ~= nil then
            state.pub_channel = multicast.new({ channel = ch_id })
            state.channel_id = ch_id
        end
    end
    if state.pub_channel ~= nil then
        state.pub_channel:publish({ names = target_names })
    end

    return target_names
end

---处理配表热重载组播消息（通过模块表动态查找以兼容热更新）。
---@param msg any
function DataTable._on_multicast(msg)
    if type(msg) ~= "table" or type(msg.names) ~= "table" then
        return
    end
    for index = 1, #msg.names do
        local name = msg.names[index]
        if type(name) == "string" then
            state.cache[name] = nil
        end
    end
    if type(state.on_reload) == "function" then
        local ok, err = xpcall(state.on_reload, debug.traceback, msg.names)
        if not ok then
            require("log").failure("game.datatable", "on_reload", err)
        end
    end
end

---在业务服务 `init()` 中接入配表重载组播通道，支持注册可选重载回调。
---@param on_reload (fun(names: string[]))?
---@param opts game.DataTableOptions?
---@return true
function DataTable.attach(on_reload, opts)
    assert(on_reload == nil or type(on_reload) == "function", "on_reload 必须是函数或 nil")
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")

    if state.channel ~= nil then
        state.on_reload = on_reload
        return true
    end

    local multicast = get_dep("multicast", "skynet.multicast", opts)
    local datacenter = get_dep("datacenter", "skynet.datacenter", opts)
    local ch_id = datacenter.get(DATACENTER_GROUP, DATACENTER_KEY)
    assert(ch_id ~= nil, "game.datatable 尚未初始化组播通道，请先在 main 中调用 load_dir")

    state.on_reload = on_reload
    state.channel_id = ch_id
    local ch = multicast.new({
        channel = ch_id,
        dispatch = function(_self, _source, msg)
            DataTable._on_multicast(msg)
        end,
    })
    ch:subscribe()
    state.channel = ch
    return true
end

---读取并缓存指定配表（只读 `sharetable` 视图；缺失时立即报错）。
---@param name string
---@param opts game.DataTableOptions?
---@return table
function DataTable.get(name, opts)
    assert(type(name) == "string" and name ~= "", "配表名必须是非空字符串")
    local cached = state.cache[name]
    if cached ~= nil then
        return cached
    end
    local sharetable = get_dep("sharetable", "skynet.sharetable", opts)
    local tbl = sharetable.query(name)
    assert(type(tbl) == "table", "配表不存在或尚未加载: " .. name)
    state.cache[name] = tbl
    return tbl
end

---在服务 `close()` 中退订配表组播通道并清空本 VM 缓存。
function DataTable.detach()
    if state.channel ~= nil then
        pcall(state.channel.unsubscribe, state.channel)
        state.channel = nil
    end
    state.on_reload = nil
    clear_table(state.cache)
end

---彻底重置模块内部状态（仅供单元测试使用）。
function DataTable.reset()
    DataTable.detach()
    state.pub_channel = nil
    state.channel_id = nil
    state.deps = nil
    clear_table(state.table_names)
end

return DataTable
