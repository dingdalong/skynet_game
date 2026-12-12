local DATACENTER_GROUP = "game"
local DATACENTER_KEY = "datatable_channel"
local DATACENTER_DEPS_KEY = "datatable_deps"
local MAX_PACK_DEPTH = 31
local MAX_GET_RETRIES = 8

local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.datatable"]

---@class game.DataTableDeps
---@field sharetable table?
---@field multicast table?
---@field datacenter table?
---@field lfs table?
---@field datacheck (fun(name: string): (fun(data: table, get_table?: fun(other: string): table): any, any)?)?
---@field queue (fun(): fun(fn: function, ...): ...)?

---@class game.DataTableOptions
---@field deps game.DataTableDeps?
---@field validators table<string, fun(data: table, get_table?: fun(other: string): table): any, any>?

---@class game.DataTableState
---@field cache table<string, table>
---@field versions table<string, integer>
---@field channel table?
---@field channel_id integer?
---@field on_reload (fun(names: string[]))?
---@field pub_channel table?
---@field deps game.DataTableDeps?
---@field table_names table<string, boolean>
---@field deps_by_table table<string, table<string, boolean>> 记录每张表在 datacheck 中调用 get_table 依赖过的上游表名
---@field reload_queue (fun(fn: function, ...): ...)?
local state = (type(existing) == "table" and type(existing._state) == "table") and existing._state
    or {
        cache = {},
        versions = {},
        channel = nil,
        channel_id = nil,
        on_reload = nil,
        pub_channel = nil,
        deps = nil,
        table_names = {},
        deps_by_table = {},
        reload_queue = nil,
    }
if type(state.versions) ~= "table" then
    state.versions = {}
end
if type(state.deps_by_table) ~= "table" then
    state.deps_by_table = {}
end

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

---@param msg string
local function fail(msg)
    error(msg, 0)
end

---@param name string
local function invalidate_table(name)
    state.cache[name] = nil
    state.versions[name] = (state.versions[name] or 0) + 1
end

---在发布至 sharetable 前预校验 `skynet.pack` 安全性（无环、深度 <= 31、键值仅允许 string/number/boolean/table、无 NaN 键）。
---@param value any
---@param path string
---@param ancestors table<table, boolean>
---@param depth integer
local function validate_pack_value(value, path, ancestors, depth)
    local value_type = type(value)
    if value_type == "string" or value_type == "number" or value_type == "boolean" then
        return
    end
    if value_type ~= "table" then
        fail(string.format("配表包含 skynet.pack 不支持的 %s 类型值: %s", value_type, path))
    end
    if depth > MAX_PACK_DEPTH then
        fail(string.format("配表嵌套深度超限（max=%d）: %s", MAX_PACK_DEPTH, path))
    end
    if ancestors[value] then
        fail("配表包含循环引用: " .. path)
    end
    ancestors[value] = true
    for key, item in pairs(value) do
        local key_type = type(key)
        local child_path
        if key_type == "string" then
            child_path = path .. "." .. key
        elseif key_type == "number" then
            if key ~= key then
                fail("配表包含 NaN 键: " .. path)
            end
            child_path = string.format("%s[%s]", path, tostring(key))
        elseif key_type == "boolean" then
            child_path = string.format("%s[%s]", path, tostring(key))
        elseif key_type == "table" then
            validate_pack_value(key, path .. "[<key>]", ancestors, depth + 1)
            child_path = path .. "[<table>]"
        else
            fail(string.format("配表包含 skynet.pack 不支持的 %s 类型键: %s", key_type, path))
        end
        validate_pack_value(item, child_path, ancestors, depth + 1)
    end
    ancestors[value] = nil
end

---@param opts game.DataTableOptions?
---@return (fun(fn: function, ...): ...)?
---@return string? err
local function get_reload_queue(opts)
    local override = type(opts) == "table" and type(opts.deps) == "table" and opts.deps.queue or nil
    if override ~= nil then
        if type(override) ~= "function" then
            return nil, "deps.queue 必须是工厂函数"
        end
        return override(), nil
    end
    if state.reload_queue ~= nil then
        return state.reload_queue, nil
    end
    if state.deps and state.deps.queue ~= nil then
        if type(state.deps.queue) ~= "function" then
            return nil, "deps.queue 必须是工厂函数"
        end
        state.reload_queue = state.deps.queue()
        return state.reload_queue, nil
    end
    if package.loaded["skynet"] ~= nil then
        local ok, queue_factory = pcall(require, "skynet.queue")
        if ok and type(queue_factory) == "function" then
            state.reload_queue = queue_factory()
            return state.reload_queue, nil
        end
    end
    return nil, nil
end

---@param name string
---@param opts game.DataTableOptions?
---@return (fun(data: table): any, any)?
local function resolve_validator(name, opts)
    if opts and opts.validators and opts.validators[name] ~= nil then
        local fn = opts.validators[name]
        if type(fn) ~= "function" then
            fail("datacheck validator 必须是函数: " .. name)
        end
        return fn
    end
    local resolver = (opts and opts.deps and opts.deps.datacheck) or (state.deps and state.deps.datacheck)
    if resolver ~= nil then
        local fn = resolver(name)
        if fn ~= nil and type(fn) ~= "function" then
            fail("datacheck resolver 必须返回函数或 nil: " .. name)
        end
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
    fail("datacheck 模块必须导出函数或 check 方法: " .. check_mod_name)
end

---@param dir string
---@param lfs_mod table
---@return string clean_dir
---@return string[] names
local function scan_lua_files(dir, lfs_mod)
    if type(dir) ~= "string" or dir == "" then
        fail("配表目录不能为空")
    end
    local clean_dir = dir:gsub("/+$", "")
    if clean_dir == "" then
        fail("配表目录路径无效")
    end
    if lfs_mod.attributes(clean_dir, "mode") ~= "directory" then
        fail("配表目录不存在: " .. clean_dir)
    end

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

---Pass 1：纯文本沙箱读取单张原始配表，不触发 `datacheck`。
---@param clean_dir string
---@param name string
---@return table
local function load_raw_table(clean_dir, name)
    local path = clean_dir .. "/" .. name .. ".lua"
    -- 通过 io.open + load 绕过 Skynet codecache 对 loadfile 的按路径缓存，确保热重载读到最新源码，
    -- 同时保持 `"t"` 纯文本模式与 `{}` 空环境沙箱，禁止配表访问全局运行态。
    local file <close>, open_err = io.open(path, "rb")
    if not file then
        fail(string.format("打开配表失败 path=%s: %s", path, tostring(open_err)))
    end
    local source, read_err = file:read("a")
    if type(source) ~= "string" then
        fail(string.format("读取配表失败 path=%s: %s", path, tostring(read_err)))
    end
    local chunk, load_err = load(source, "@" .. path, "t", {})
    if not chunk then
        fail(string.format("加载配表失败 path=%s: %s", path, tostring(load_err)))
    end
    local ok, data = pcall(chunk)
    if not ok then
        fail(string.format("执行配表失败 path=%s: %s", path, tostring(data)))
    end
    if type(data) ~= "table" then
        fail("配表必须返回 table: " .. path)
    end
    return data
end

---两段式加载与校验（起服 `load_dir` 与局部热更 `reload` 共用同一套逻辑，零热更特判）：
---Pass 1 先把本批目标原始表全部读入 `raw_staged`；
---Pass 2 统一执行 `datacheck(data, get_table)`（其中 `get_table(other)` 优先取本批已校验/暂存表，否则读已上线 `DataTable.get(other)`），
---并自动记录每张表的跨表依赖边，供后续局部热更自动联动复检下游依赖表。
---@param clean_dir string
---@param target_names string[]
---@param opts game.DataTableOptions?
---@return table<string, table> validated_staged
---@return table<string, table<string, boolean>> recorded_deps
local function stage_and_validate(clean_dir, target_names, opts)
    ---@type table<string, table>
    local raw_staged = {}
    for index = 1, #target_names do
        local name = target_names[index]
        raw_staged[name] = load_raw_table(clean_dir, name)
    end

    ---@type table<string, table>
    local validated_staged = {}
    ---@type table<string, boolean>
    local validating = {}
    ---@type table<string, table<string, boolean>>
    local recorded_deps = {}

    local validate_one
    ---@param other string
    ---@return table
    local function get_table(other)
        assert(type(other) == "string" and other ~= "", "跨表查询表名必须是非空字符串")
        if validated_staged[other] ~= nil then
            return validated_staged[other]
        end
        if raw_staged[other] ~= nil then
            if validating[other] then
                -- 若两张表互为跨表引用，返回原始表打破递归死循环。
                return raw_staged[other]
            end
            return validate_one(other)
        end
        return DataTable.get(other, opts)
    end

    ---@param name string
    ---@return table
    validate_one = function(name)
        if validated_staged[name] ~= nil then
            return validated_staged[name]
        end
        validating[name] = true
        local deps_set = {}
        recorded_deps[name] = deps_set
        local data = raw_staged[name]
        local validator = resolve_validator(name, opts)
        if validator then
            local function get_table_for(other)
                if type(other) == "string" and other ~= "" and other ~= name then
                    deps_set[other] = true
                end
                return get_table(other)
            end
            local ok_v, transformed, val_err = pcall(validator, data, get_table_for)
            if not ok_v then
                validating[name] = nil
                fail(string.format("校验配表失败 name=%s: %s", name, tostring(transformed)))
            end
            if transformed == false then
                validating[name] = nil
                fail(string.format("校验配表失败 name=%s: %s", name, tostring(val_err or "validation failed")))
            end
            if transformed == nil and val_err ~= nil then
                validating[name] = nil
                fail(string.format("校验配表失败 name=%s: %s", name, tostring(val_err)))
            end
            if transformed ~= nil and transformed ~= true then
                if type(transformed) ~= "table" then
                    validating[name] = nil
                    fail("datacheck 返回值必须是 table、true、false 或 nil: " .. name)
                end
                data = transformed
            end
        end
        validate_pack_value(data, name, {}, 1)
        validating[name] = nil
        validated_staged[name] = data
        return data
    end

    for index = 1, #target_names do
        validate_one(target_names[index])
    end

    return validated_staged, recorded_deps
end

---从本 VM 与 datacenter 汇总最新跨表依赖图（解决 main 起服加载、.login 执行局部热更跨 VM 场景）。
---@param datacenter table?
---@return table<string, table<string, boolean>>
local function load_deps_graph(datacenter)
    ---@type table<string, table<string, boolean>>
    local graph = {}
    if type(datacenter) == "table" and type(datacenter.get) == "function" then
        local ok_dc, remote = pcall(datacenter.get, DATACENTER_GROUP, DATACENTER_DEPS_KEY)
        if ok_dc and type(remote) == "table" then
            for tbl, deps in pairs(remote) do
                if type(tbl) == "string" and type(deps) == "table" then
                    graph[tbl] = {}
                    for dep, flag in pairs(deps) do
                        if flag then
                            graph[tbl][dep] = true
                        end
                    end
                end
            end
        end
    end
    for tbl, deps in pairs(state.deps_by_table) do
        graph[tbl] = {}
        for dep, flag in pairs(deps) do
            if flag then
                graph[tbl][dep] = true
            end
        end
    end
    return graph
end

---@param datacenter table?
local function publish_deps_graph(datacenter)
    if type(datacenter) == "table" and type(datacenter.set) == "function" then
        pcall(datacenter.set, DATACENTER_GROUP, DATACENTER_DEPS_KEY, state.deps_by_table)
    end
end

---给定本次待局部重载的表名集合，按反向依赖图（BFS）补齐所有间接/直接依赖它们的下游配表名。
---@param clean_dir string
---@param target_names string[]
---@param deps_graph table<string, table<string, boolean>>
---@param lfs_mod table
---@return string[]
local function expand_with_dependents(clean_dir, target_names, deps_graph, lfs_mod)
    ---@type table<string, string[]>
    local reverse_deps = {}
    for dependent, upstream_set in pairs(deps_graph) do
        for upstream in pairs(upstream_set) do
            local list = reverse_deps[upstream]
            if not list then
                list = {}
                reverse_deps[upstream] = list
            end
            list[#list + 1] = dependent
        end
    end

    local expanded = {}
    local seen = {}
    local queue = {}
    for i = 1, #target_names do
        local name = target_names[i]
        seen[name] = true
        expanded[#expanded + 1] = name
        queue[#queue + 1] = name
    end

    local head = 1
    while head <= #queue do
        local cur = queue[head]
        head = head + 1
        local dependents = reverse_deps[cur]
        if dependents then
            for i = 1, #dependents do
                local dep = dependents[i]
                if not seen[dep] then
                    local dep_path = clean_dir .. "/" .. dep .. ".lua"
                    if lfs_mod.attributes(dep_path, "mode") == "file" then
                        seen[dep] = true
                        expanded[#expanded + 1] = dep
                        queue[#queue + 1] = dep
                    end
                end
            end
        end
    end

    table.sort(expanded)
    return expanded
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
    local staged, recorded_deps = stage_and_validate(clean_dir, names, opts)

    for index = 1, #names do
        local name = names[index]
        sharetable.loadtable(name, staged[name])
        state.table_names[name] = true
        invalidate_table(name)
    end

    clear_table(state.deps_by_table)
    for name, deps in pairs(recorded_deps) do
        state.deps_by_table[name] = deps
    end

    if state.pub_channel == nil then
        local ch = multicast.new()
        state.pub_channel = ch
        state.channel_id = ch.channel
    end
    datacenter.set(DATACENTER_GROUP, DATACENTER_KEY, state.pub_channel.channel)
    publish_deps_graph(datacenter)
    return names
end

---@param dir string
---@param names string[]?
---@param opts game.DataTableOptions?
---@return string[]
local function reload_impl(dir, names, opts)
    if opts ~= nil and type(opts) ~= "table" then
        fail("opts 必须是 table 或 nil")
    end
    local lfs_mod = get_dep("lfs", "lfs", opts)
    local sharetable = get_dep("sharetable", "skynet.sharetable", opts)
    local multicast = get_dep("multicast", "skynet.multicast", opts)
    local datacenter = get_dep("datacenter", "skynet.datacenter", opts)

    local clean_dir
    local target_names
    if names == nil then
        clean_dir, target_names = scan_lua_files(dir, lfs_mod)
    else
        if type(dir) ~= "string" or dir == "" then
            fail("配表目录不能为空")
        end
        clean_dir = dir:gsub("/+$", "")
        if clean_dir == "" then
            fail("配表目录路径无效")
        end
        if lfs_mod.attributes(clean_dir, "mode") ~= "directory" then
            fail("配表目录不存在: " .. clean_dir)
        end
        if type(names) ~= "table" or #names == 0 then
            fail("reload names 必须是非空数组或 nil")
        end
        local key_count = 0
        for key in pairs(names) do
            key_count = key_count + 1
            if type(key) ~= "number" or math.type(key) ~= "integer" or key < 1 or key > #names then
                fail("reload names 必须是连续数组")
            end
        end
        if key_count ~= #names then
            fail("reload names 必须是连续数组")
        end
        local seen = {}
        target_names = {}
        for index = 1, #names do
            local name = names[index]
            if type(name) ~= "string" or name:match("^[%a_][%w_]*$") == nil then
                fail("非法配表名: " .. tostring(name))
            end
            if not seen[name] then
                seen[name] = true
                target_names[#target_names + 1] = name
            end
        end
        table.sort(target_names)
        -- 局部重载时沿反向依赖图自动补齐引用了目标表的下游依赖表，确保跨表引用与二次处理表一致校验。
        local deps_graph = load_deps_graph(datacenter)
        target_names = expand_with_dependents(clean_dir, target_names, deps_graph, lfs_mod)
    end

    local staged, recorded_deps = stage_and_validate(clean_dir, target_names, opts)

    for index = 1, #target_names do
        local name = target_names[index]
        sharetable.loadtable(name, staged[name])
        state.table_names[name] = true
        invalidate_table(name)
    end

    if names == nil then
        clear_table(state.deps_by_table)
    else
        -- 局部重载前先同步远程依赖图，避免在 .login VM 覆盖掉 main VM 记录的其他表依赖边。
        local merged = load_deps_graph(datacenter)
        clear_table(state.deps_by_table)
        for tbl, deps in pairs(merged) do
            state.deps_by_table[tbl] = deps
        end
    end
    for name, deps in pairs(recorded_deps) do
        state.deps_by_table[name] = deps
    end
    publish_deps_graph(datacenter)

    if state.pub_channel == nil then
        local ch_id = datacenter.get(DATACENTER_GROUP, DATACENTER_KEY) or state.channel_id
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

---原子重载全部或指定配表：先全量加载校验，全部通过后再写入 `sharetable` 并组播通知各服务失效本地缓存；
---任一配表加载或校验失败时零发布并返回 `nil, err`，不破坏在线数据。
---@param dir string
---@param names string[]?
---@param opts game.DataTableOptions?
---@return string[]? reloaded_names
---@return string? err
function DataTable.reload(dir, names, opts)
    local queue, queue_err = get_reload_queue(opts)
    if queue_err ~= nil then
        return nil, queue_err
    end
    local run = function()
        local ok, result = pcall(reload_impl, dir, names, opts)
        if not ok then
            return nil, tostring(result)
        end
        return result, nil
    end
    if queue ~= nil then
        return queue(run)
    end
    return run()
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
            invalidate_table(name)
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
    ---@type table?
    local tbl
    for _ = 1, MAX_GET_RETRIES do
        local ver = state.versions[name] or 0
        tbl = sharetable.query(name)
        assert(type(tbl) == "table", "配表不存在或尚未加载: " .. name)
        if (state.versions[name] or 0) == ver then
            state.cache[name] = tbl
            return tbl
        end
        -- sharetable.query 让出期间收到重载或失效通知：优先复用已被其他协程写入的最新缓存，否则重查。
        local latest = state.cache[name]
        if latest ~= nil then
            return latest
        end
    end
    -- 极端连续重载下避免把可能过期的表写入缓存，直接返回最后一次查询结果。
    return assert(tbl)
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
    state.reload_queue = nil
    clear_table(state.versions)
    clear_table(state.table_names)
    clear_table(state.deps_by_table)
end

return DataTable
