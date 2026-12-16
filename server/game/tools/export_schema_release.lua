---发版期导出存档 Schema 快照：复制全部 `.proto` 并记录当时迁移 ID 列表及「模块名 → 存档消息名」映射。
---若协议与迁移/模块映射跟上一份快照完全一致，直接跳过不产生重复快照。
---用法：lua tools/export_schema_release.lua <version> [schema_dir] [releases_dir]

local version = arg[1]
local schema_dir = arg[2] or "schema"
local releases_dir = arg[3] or "tests/schema_releases"

assert(
    type(version) == "string"
    and version ~= ""
    and version ~= "."
    and version ~= ".."
    and version:match("^[A-Za-z0-9._-]+$") ~= nil,
    "VERSION 必须是非空且仅含字母、数字、'.'、'_'、'-' 的版本号: " .. tostring(version)
)

---@param path string
---@return string
local function shell_quote(path)
    return "'" .. path:gsub("'", "'\\''") .. "'"
end

---@param path string
---@return string?
local function read_file(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local content = f:read("a")
    f:close()
    return content
end

---@param path string
---@param content string
local function write_file(path, content)
    local f = assert(io.open(path, "wb"), "无法写入文件: " .. path)
    f:write(content)
    f:close()
end

---@param dir string
---@return string[]
local function list_proto_files(dir)
    local p = assert(io.popen("ls -1 " .. shell_quote(dir) .. " 2>/dev/null", "r"))
    local names = {}
    for line in p:lines() do
        if line:match("%.proto$") then
            names[#names + 1] = line
        end
    end
    p:close()
    table.sort(names)
    return names
end

---@param dir string
---@return string[]
local function list_release_dirs(dir)
    local cmd = string.format(
        "for d in %s/*; do [ -d \"$d\" ] && basename \"$d\"; done 2>/dev/null",
        shell_quote(dir)
    )
    local p = assert(io.popen(cmd, "r"))
    local names = {}
    for line in p:lines() do
        if line ~= "" and line:sub(1, 1) ~= "." then
            names[#names + 1] = line
        end
    end
    p:close()

    local function split_parts(v)
        local parts = {}
        for seg in v:gmatch("[^%.%-_]+") do
            local n = tonumber(seg)
            parts[#parts + 1] = n or seg
        end
        return parts
    end

    table.sort(names, function(a, b)
        local pa, pb = split_parts(a), split_parts(b)
        local limit = math.max(#pa, #pb)
        for i = 1, limit do
            local va, vb = pa[i], pb[i]
            if va ~= vb then
                if va == nil then
                    return true
                end
                if vb == nil then
                    return false
                end
                if type(va) == "number" and type(vb) == "number" then
                    return va < vb
                end
                return tostring(va) < tostring(vb)
            end
        end
        return a < b
    end)
    return names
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
    for k, v in pairs(a) do
        if not deep_equal(v, b[k]) then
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

---@param proto_dir string
---@return table<string, string>
local function read_proto_map(proto_dir)
    local files = list_proto_files(proto_dir)
    local out = {}
    for i = 1, #files do
        local name = files[i]
        out[name] = assert(read_file(proto_dir .. "/" .. name), "无法读取 proto 文件: " .. name)
    end
    return out
end

local LUA_KEYWORDS = {
    ["and"] = true,
    ["break"] = true,
    ["do"] = true,
    ["else"] = true,
    ["elseif"] = true,
    ["end"] = true,
    ["false"] = true,
    ["for"] = true,
    ["function"] = true,
    ["goto"] = true,
    ["if"] = true,
    ["in"] = true,
    ["local"] = true,
    ["nil"] = true,
    ["not"] = true,
    ["or"] = true,
    ["repeat"] = true,
    ["return"] = true,
    ["then"] = true,
    ["true"] = true,
    ["until"] = true,
    ["while"] = true,
}

---@param ver string
---@param migrations string[]
---@param modules table<string, string>
---@return string
local function format_meta_lua(ver, migrations, modules)
    local lines = {
        "return {",
        string.format("    version = %q,", ver),
    }
    if #migrations == 0 then
        lines[#lines + 1] = "    migrations = {},"
    else
        lines[#lines + 1] = "    migrations = {"
        for i = 1, #migrations do
            lines[#lines + 1] = string.format("        %q,", migrations[i])
        end
        lines[#lines + 1] = "    },"
    end

    local mod_names = {}
    for k in pairs(modules) do
        mod_names[#mod_names + 1] = k
    end
    table.sort(mod_names)
    if #mod_names == 0 then
        lines[#lines + 1] = "    modules = {},"
    else
        lines[#lines + 1] = "    modules = {"
        for i = 1, #mod_names do
            local k = mod_names[i]
            if k:match("^[A-Za-z_][A-Za-z0-9_]*$") and not LUA_KEYWORDS[k] then
                lines[#lines + 1] = string.format("        %s = %q,", k, modules[k])
            else
                lines[#lines + 1] = string.format("        [%q] = %q,", k, modules[k])
            end
        end
        lines[#lines + 1] = "    },"
    end
    lines[#lines + 1] = "}"
    return table.concat(lines, "\n") .. "\n"
end

local Migrations = require("player.migrations")
local Modules = require("player.modules")

local current_migrations = {}
for i = 1, #Migrations.list do
    local entry = Migrations.list[i]
    if type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "" then
        current_migrations[#current_migrations + 1] = entry.id
    end
end

local current_modules = {}
for i = 1, #Modules do
    local cls = Modules[i]
    if type(cls) == "table" and type(cls.name) == "string" and cls.name ~= "" and cls.schema ~= nil then
        current_modules[cls.name] = cls.schema
    end
end

local current_protos = read_proto_map(schema_dir)
assert(next(current_protos) ~= nil, "schema 目录未找到任何 .proto 文件: " .. schema_dir)

local existing_dirs = list_release_dirs(releases_dir)
if #existing_dirs > 0 then
    local latest = existing_dirs[#existing_dirs]
    local latest_dir = releases_dir .. "/" .. latest
    local latest_protos = read_proto_map(latest_dir)
    local meta_loader = loadfile(latest_dir .. "/meta.lua", "t", {})
    local latest_meta = meta_loader and meta_loader() or nil
    if
        type(latest_meta) == "table"
        and deep_equal(current_protos, latest_protos)
        and deep_equal(current_migrations, latest_meta.migrations or {})
        and deep_equal(current_modules, latest_meta.modules or {})
    then
        io.stdout:write(string.format("存档协议与迁移列表与上一份快照 %s 完全一致，跳过导出\n", latest))
        return
    end
end

local target_dir = releases_dir .. "/" .. version
local check_exists = io.open(target_dir .. "/meta.lua", "r")
if check_exists then
    check_exists:close()
    error("快照版本已存在且内容有差异，请使用新版本号: " .. version)
end

assert(os.execute("mkdir -p " .. shell_quote(target_dir)), "无法创建快照目录: " .. target_dir)
for name, content in pairs(current_protos) do
    write_file(target_dir .. "/" .. name, content)
end
write_file(target_dir .. "/meta.lua", format_meta_lua(version, current_migrations, current_modules))
io.stdout:write(string.format("已导出存档快照到 %s\n", target_dir))
