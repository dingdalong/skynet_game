local DATACENTER_GROUP = "game"
local DATACENTER_KEY = "datatable_channel"
local DATACENTER_DEPS_KEY = "datatable_deps"
local RAW_TABLE_PREFIX = "__raw:"
local MAX_PACK_DEPTH = 31
local MAX_GET_RETRIES = 8

local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.datatable"]

---@class game.DataTableDeps
---@field sharetable table?
---@field multicast table?
---@field datacenter table?
---@field lfs table?
---@field skynet table?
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
---@field detached boolean
---@field attaching boolean
---@field attach_waiters thread[]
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
        detached = false,
        attaching = false,
        attach_waiters = {},
    }
if type(state.versions) ~= "table" then
    state.versions = {}
end
if type(state.deps_by_table) ~= "table" then
    state.deps_by_table = {}
end
if state.detached == nil then
    state.detached = false
end
if state.attaching == nil then
    state.attaching = false
end
if type(state.attach_waiters) ~= "table" then
    state.attach_waiters = {}
end

local ATTACH_GUARD_MT = {
    __close = function(guard)
        local st = guard.state
        if st.attaching then
            st.attaching = false
            local waiters = st.attach_waiters
            st.attach_waiters = {}
            local skynet_mod = guard.skynet
            if skynet_mod ~= nil and type(skynet_mod.wakeup) == "function" then
                for i = 1, #waiters do
                    skynet_mod.wakeup(waiters[i])
                end
            end
        end
    end,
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

---@param val any
---@param ancestors table<table, boolean>?
---@param depth integer?
---@return any copied
---@return boolean ok
local function safe_copy_value(val, ancestors, depth)
    if type(val) ~= "table" then
        return val, true
    end
    local d = depth or 1
    if d > MAX_PACK_DEPTH then
        return nil, false
    end
    local anc = ancestors or {}
    if anc[val] then
        return nil, false
    end
    anc[val] = true
    local out = {}
    for k, v in pairs(val) do
        if type(k) == "number" and k ~= k then
            anc[val] = nil
            return nil, false
        end
        local ck, ok_k = safe_copy_value(k, anc, d + 1)
        if not ok_k then
            anc[val] = nil
            return nil, false
        end
        local cv, ok_v = safe_copy_value(v, anc, d + 1)
        if not ok_v then
            anc[val] = nil
            return nil, false
        end
        out[ck] = cv
    end
    anc[val] = nil
    return out, true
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
---Pass 1 将显式待加载表从磁盘读入 `raw_staged`，将仅因依赖被带入复检的下游表直接使用 `online_raw_overrides`（当前线上版本，绝不误读磁盘未上线改动）；
---Pass 2 统一执行 `datacheck(data, get_table)`（其中 `get_table(other)` 优先取本批已校验/暂存表，否则读已上线 `DataTable.get(other)`），
---并自动记录每张表的跨表依赖边，供后续局部热更自动联动复检下游依赖表。
---@param clean_dir string
---@param target_names string[]
---@param opts game.DataTableOptions?
---@param online_raw_overrides table<string, table>?
---@return table<string, table> validated_staged
---@return table<string, table<string, boolean>> recorded_deps
---@return table<string, table> raw_snapshots
local function stage_and_validate(clean_dir, target_names, opts, online_raw_overrides)
    ---@type table<string, table>
    local raw_staged = {}
    ---@type table<string, table>
    local raw_snapshots = {}
    for index = 1, #target_names do
        local name = target_names[index]
        local raw
        if online_raw_overrides and online_raw_overrides[name] ~= nil then
            local copied = safe_copy_value(online_raw_overrides[name])
            raw = assert(copied, "复制线上原始配表快照失败: " .. name)
        else
            raw = load_raw_table(clean_dir, name)
        end
        raw_staged[name] = raw
        local snap, ok_snap = safe_copy_value(raw)
        if ok_snap then
            raw_snapshots[name] = snap
        end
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

    return validated_staged, recorded_deps, raw_snapshots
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

---给定本次显式待重载的表名集合，按反向依赖图（BFS）找出所有直接或间接依赖它们的下游配表名（不含显式目标本身）。
---@param requested_names string[]
---@param deps_graph table<string, table<string, boolean>>
---@return string[]
local function collect_dependent_names(requested_names, deps_graph)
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

    local requested_set = {}
    local seen = {}
    local queue = {}
    for i = 1, #requested_names do
        local name = requested_names[i]
        requested_set[name] = true
        seen[name] = true
        queue[#queue + 1] = name
    end

    local dependents_out = {}
    local head = 1
    while head <= #queue do
        local cur = queue[head]
        head = head + 1
        local dependents = reverse_deps[cur]
        if dependents then
            for i = 1, #dependents do
                local dep = dependents[i]
                if not seen[dep] then
                    seen[dep] = true
                    if not requested_set[dep] then
                        dependents_out[#dependents_out + 1] = dep
                    end
                    queue[#queue + 1] = dep
                end
            end
        end
    end

    table.sort(dependents_out)
    return dependents_out
end

---为存在跨表依赖的配表保存当前线上原始快照至 sharetable，供后续局部重载上游表时用线上版本复检（绝不误读磁盘未上线改动）。
---@param sharetable table
---@param name string
---@param deps_set table<string, boolean>?
---@param raw_snapshot table?
local function store_raw_snapshot_if_needed(sharetable, name, deps_set, raw_snapshot)
    if type(deps_set) == "table" and next(deps_set) ~= nil and type(raw_snapshot) == "table" then
        if pcall(validate_pack_value, raw_snapshot, RAW_TABLE_PREFIX .. name, {}, 1) then
            sharetable.loadtable(RAW_TABLE_PREFIX .. name, raw_snapshot)
        end
    end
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
    local staged, recorded_deps, raw_snapshots = stage_and_validate(clean_dir, names, opts)

    for index = 1, #names do
        local name = names[index]
        sharetable.loadtable(name, staged[name])
        store_raw_snapshot_if_needed(sharetable, name, recorded_deps[name], raw_snapshots[name])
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
    local requested_names
    local dependent_names = {}
    ---@type table<string, table>?
    local online_raw_overrides = nil
    if names == nil then
        clean_dir, requested_names = scan_lua_files(dir, lfs_mod)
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
        requested_names = {}
        for index = 1, #names do
            local name = names[index]
            if type(name) ~= "string" or name:match("^[%a_][%w_]*$") == nil then
                fail("非法配表名: " .. tostring(name))
            end
            if not seen[name] then
                seen[name] = true
                requested_names[#requested_names + 1] = name
            end
        end
        table.sort(requested_names)
        -- 局部重载时仅用下游表“当前线上版本”重新校验（绝不误把磁盘上未完工的下游改动带上线）。
        local deps_graph = load_deps_graph(datacenter)
        local raw_deps = collect_dependent_names(requested_names, deps_graph)
        if #raw_deps > 0 then
            online_raw_overrides = {}
            for i = 1, #raw_deps do
                local dep = raw_deps[i]
                local online_raw = sharetable.query(RAW_TABLE_PREFIX .. dep)
                if type(online_raw) ~= "table" then
                    fail(
                        string.format(
                            "缺少下游依赖表的线上原始快照，请先全量重载或显式同时重载该表: %s",
                            dep
                        )
                    )
                end
                dependent_names[#dependent_names + 1] = dep
                online_raw_overrides[dep] = online_raw
            end
        end
    end

    local check_names = {}
    for i = 1, #requested_names do
        check_names[#check_names + 1] = requested_names[i]
    end
    for i = 1, #dependent_names do
        check_names[#check_names + 1] = dependent_names[i]
    end
    table.sort(check_names)

    local staged, recorded_deps, raw_snapshots =
        stage_and_validate(clean_dir, check_names, opts, online_raw_overrides)

    local published_names = {}
    local cascaded_names = {}
    for index = 1, #requested_names do
        local name = requested_names[index]
        sharetable.loadtable(name, staged[name])
        store_raw_snapshot_if_needed(sharetable, name, recorded_deps[name], raw_snapshots[name])
        state.table_names[name] = true
        invalidate_table(name)
        published_names[#published_names + 1] = name
    end
    for index = 1, #dependent_names do
        local dep = dependent_names[index]
        local current_online = sharetable.query(dep)
        -- 只有下游表经新上游表二次处理后的结果真正发生变化时，才重新发布并记入 cascaded。
        if not deep_equal(staged[dep], current_online) then
            sharetable.loadtable(dep, staged[dep])
            state.table_names[dep] = true
            invalidate_table(dep)
            published_names[#published_names + 1] = dep
            cascaded_names[#cascaded_names + 1] = dep
        end
    end
    table.sort(published_names)
    table.sort(cascaded_names)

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
        state.pub_channel:publish({ names = published_names })
    end

    return published_names, {
        requested = requested_names,
        checked_dependents = dependent_names,
        cascaded = cascaded_names,
    }
end

---原子重载全部或指定配表：先全量加载校验，全部通过后再写入 `sharetable` 并组播通知各服务失效本地缓存；
---局部重载时自动用线上版本复检所有下游依赖表（不读磁盘未上线改动），仅在二次处理结果变化时级联发布并在第 3 返回值 `detail` 中标明；
---任一配表加载或校验失败时零发布并返回 `nil, err`，不破坏在线数据。
---@param dir string
---@param names string[]?
---@param opts game.DataTableOptions?
---@return string[]? reloaded_names
---@return string? err
---@return { requested: string[], checked_dependents: string[], cascaded: string[] }? detail
function DataTable.reload(dir, names, opts)
    local queue, queue_err = get_reload_queue(opts)
    if queue_err ~= nil then
        return nil, queue_err
    end
    local run = function()
        local ok, result, detail = pcall(reload_impl, dir, names, opts)
        if not ok then
            return nil, tostring(result), nil
        end
        return result, nil, detail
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

---@param opts game.DataTableOptions?
---@return table?
local function get_skynet_for_wait(opts)
    local skynet_mod = (opts and opts.deps and opts.deps.skynet)
        or (state.deps and state.deps.skynet)
        or package.loaded["skynet"]
    if type(skynet_mod) == "table" and type(skynet_mod.wait) == "function" and type(skynet_mod.wakeup) == "function" then
        return skynet_mod
    end
    return nil
end

---@param opts game.DataTableOptions?
---@return table? datacenter
---@return table? multicast
local function resolve_auto_attach_deps(opts)
    local has_injected = (opts and opts.deps ~= nil) or state.deps ~= nil
    local dc = (opts and opts.deps and opts.deps.datacenter) or (state.deps and state.deps.datacenter)
    local mc = (opts and opts.deps and opts.deps.multicast) or (state.deps and state.deps.multicast)
    if dc ~= nil and mc ~= nil then
        return dc, mc
    end
    if has_injected then
        -- 只注入了 sharetable 等部分依赖的单测不触发自动订阅，避免尝试加载真实 Skynet 模块。
        return nil, nil
    end
    if package.loaded["skynet"] == nil then
        return nil, nil
    end
    local ok_dc, real_dc = pcall(require, "skynet.datacenter")
    local ok_mc, real_mc = pcall(require, "skynet.multicast")
    if ok_dc and ok_mc and type(real_dc) == "table" and type(real_mc) == "table" then
        return real_dc, real_mc
    end
    return nil, nil
end

---@param skynet_mod table?
---@return boolean waited_done
local function wait_while_attaching(skynet_mod)
    while state.attaching do
        if skynet_mod == nil then
            return false
        end
        local co = coroutine.running()
        state.attach_waiters[#state.attach_waiters + 1] = co
        skynet_mod.wait(co)
    end
    return true
end

---在首次 `get()` 尚未订阅且未显式 `detach()` 时，仅当 `datacenter` 已发布频道时自动订阅（并发协程等待首个订阅完成）。
---@param opts game.DataTableOptions?
local function try_auto_attach(opts)
    if state.channel ~= nil or state.detached then
        return
    end
    local datacenter, multicast = resolve_auto_attach_deps(opts)
    if datacenter == nil or multicast == nil then
        return
    end

    local skynet_mod = get_skynet_for_wait(opts)
    if not wait_while_attaching(skynet_mod) then
        return
    end
    if state.channel ~= nil or state.detached then
        return
    end

    state.attaching = true
    local _attach_guard <close> = setmetatable({
        state = state,
        skynet = skynet_mod,
    }, ATTACH_GUARD_MT)
    local _ = _attach_guard

    local ch_id = datacenter.get(DATACENTER_GROUP, DATACENTER_KEY)
    if ch_id == nil then
        -- 例如 main 起服 load_dir 校验阶段尚未发布频道，放行给后续 sharetable.query 报出真实缺表错误。
        return
    end
    if state.channel ~= nil or state.detached then
        return
    end

    state.channel_id = ch_id
    local ch = multicast.new({
        channel = ch_id,
        dispatch = function(_self, _source, msg)
            DataTable._on_multicast(msg)
        end,
    })
    ch:subscribe()
    if state.detached then
        pcall(ch.unsubscribe, ch)
        return
    end
    state.channel = ch
end

---在业务服务 `init()` 中接入配表重载组播通道，支持注册可选重载回调（无回调需求的服务由首次 `get()` 自动订阅）。
---@param on_reload (fun(names: string[]))?
---@param opts game.DataTableOptions?
---@return true
function DataTable.attach(on_reload, opts)
    assert(on_reload == nil or type(on_reload) == "function", "on_reload 必须是函数或 nil")
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")

    state.detached = false
    local skynet_mod = get_skynet_for_wait(opts)
    wait_while_attaching(skynet_mod)

    if state.channel ~= nil then
        state.on_reload = on_reload
        return true
    end

    state.attaching = true
    local _attach_guard <close> = setmetatable({
        state = state,
        skynet = skynet_mod,
    }, ATTACH_GUARD_MT)
    local _ = _attach_guard

    local multicast = get_dep("multicast", "skynet.multicast", opts)
    local datacenter = get_dep("datacenter", "skynet.datacenter", opts)
    local ch_id = datacenter.get(DATACENTER_GROUP, DATACENTER_KEY)
    assert(ch_id ~= nil, "game.datatable 尚未初始化组播通道，请先在 main 中调用 load_dir")

    if state.channel ~= nil then
        state.on_reload = on_reload
        return true
    end
    if state.detached then
        return true
    end

    state.on_reload = on_reload
    state.channel_id = ch_id
    local ch = multicast.new({
        channel = ch_id,
        dispatch = function(_self, _source, msg)
            DataTable._on_multicast(msg)
        end,
    })
    ch:subscribe()
    if state.detached then
        pcall(ch.unsubscribe, ch)
        return true
    end
    state.channel = ch
    return true
end

---读取并缓存指定配表（只读 `sharetable` 视图；未订阅且未 `detach` 时自动订阅热更频道，缺失时立即报错）。
---@param name string
---@param opts game.DataTableOptions?
---@return table
function DataTable.get(name, opts)
    assert(type(name) == "string" and name ~= "", "配表名必须是非空字符串")
    if state.channel == nil and not state.detached then
        try_auto_attach(opts)
    end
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
            if not state.detached then
                state.cache[name] = tbl
            end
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
    state.detached = true
    if state.channel ~= nil then
        local ch = state.channel
        state.channel = nil
        pcall(ch.unsubscribe, ch)
    end
    state.on_reload = nil
    clear_table(state.cache)
end

---彻底重置模块内部状态（仅供单元测试使用）。
function DataTable.reset()
    DataTable.detach()
    state.detached = false
    state.attaching = false
    state.attach_waiters = {}
    state.pub_channel = nil
    state.channel_id = nil
    state.deps = nil
    state.reload_queue = nil
    clear_table(state.versions)
    clear_table(state.table_names)
    clear_table(state.deps_by_table)
end

return DataTable
