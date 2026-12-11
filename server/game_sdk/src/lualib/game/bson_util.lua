local MAX_BSON_DEPTH = 64

---@class game.BsonUtil
local BsonUtil = {}

---将单层表的键统一转为字符串键（用于将整数键 map 转为安全 BSON 文档），检测转换后键冲突。
---@param tbl table
---@return table<string, any>
function BsonUtil.to_string_keys(tbl)
    assert(type(tbl) == "table", "to_string_keys 输入必须是 table")
    local out = {}
    for key, value in pairs(tbl) do
        local str_key = tostring(key)
        assert(out[str_key] == nil, "to_string_keys 键冲突: " .. str_key)
        out[str_key] = value
    end
    return out
end

---将单层表的字符串/整数键统一还原为整数键，检测非法键与键冲突。
---@param tbl table
---@return table<integer, any>
function BsonUtil.to_int_keys(tbl)
    assert(type(tbl) == "table", "to_int_keys 输入必须是 table")
    local out = {}
    for key, value in pairs(tbl) do
        local int_key
        if type(key) == "number" then
            int_key = math.type(key) == "integer" and key or nil
        elseif type(key) == "string" and key:match("^%-?%d+$") then
            int_key = math.tointeger(key)
        end
        assert(int_key ~= nil, "to_int_keys 包含非整数键: " .. tostring(key))
        assert(out[int_key] == nil, "to_int_keys 键冲突: " .. tostring(int_key))
        out[int_key] = value
    end
    return out
end

---@param node table
---@param path string
---@param visited table<table, boolean>
---@param depth integer
local function check_table(node, path, visited, depth)
    assert(depth <= MAX_BSON_DEPTH, "BSON 嵌套深度超限: " .. path)
    assert(not visited[node], "BSON 数据包含循环引用: " .. path)
    visited[node] = true

    local has_string_key = false
    local int_key_count = 0
    local max_int_key = 0

    for key, value in pairs(node) do
        local key_type = type(key)
        local child_path
        if key_type == "string" then
            assert(not key:find("%z"), "BSON 字符串键不能包含 NUL 字节: " .. path)
            assert(utf8.len(key) ~= nil, "BSON 字符串键必须是合法 UTF-8: " .. path)
            assert(key:sub(1, 1) ~= "$", "BSON 字符串键不能以 '$' 开头: " .. path)
            assert(not key:find(".", 1, true), "BSON 字符串键不能包含 '.': " .. path)
            has_string_key = true
            child_path = path .. "." .. key
        elseif key_type == "number" then
            assert(
                math.type(key) == "integer" and key >= 1,
                string.format("BSON 禁止非正整数或浮点数字键 %s[%s]", path, tostring(key))
            )
            int_key_count = int_key_count + 1
            if key > max_int_key then
                max_int_key = key
            end
            child_path = string.format("%s[%d]", path, key)
        else
            error(string.format("BSON 禁止 %s 类型键: %s", key_type, path))
        end

        local value_type = type(value)
        if value_type == "table" then
            check_table(value, child_path, visited, depth + 1)
        elseif value_type == "string" then
            if #value > 1 and value:byte(1) == 0 then
                error("BSON 禁止以 NUL 字节开头的多字节字符串值（避免误判为 BSON 子类型标签）: " .. child_path)
            end
            if utf8.len(value) == nil then
                error("BSON 字符串值必须是合法 UTF-8: " .. child_path)
            end
        elseif value_type ~= "number" and value_type ~= "boolean" then
            error(string.format("BSON 禁止 %s 类型值: %s", value_type, child_path))
        end
    end

    if has_string_key and int_key_count > 0 then
        error("BSON 禁止混合字符串键与整数键: " .. path)
    end
    if depth == 1 and int_key_count > 0 then
        error("BSON 根文档不能是数组或包含整数键: " .. path)
    end
    if int_key_count > 0 and max_int_key ~= int_key_count then
        error(
            string.format(
                "BSON 禁止稀疏数组或非连续整数键映射（count=%d max=%d，请改用 to_string_keys）: %s",
                int_key_count,
                max_int_key,
                path
            )
        )
    end

    visited[node] = nil
end

---递归校验 Lua table 是否可被 Skynet BSON 安全无损编码（拒绝整数键 map、稀疏数组、混合表、循环引用与非法类型）。
---@param tbl table
---@param path string?
---@return true
function BsonUtil.assert_bson_safe(tbl, path)
    assert(type(tbl) == "table", "assert_bson_safe 输入必须是 table")
    check_table(tbl, path or "$", {}, 1)
    return true
end

return BsonUtil
