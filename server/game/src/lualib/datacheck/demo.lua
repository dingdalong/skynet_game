---@class game.DemoItem
---@field id integer
---@field code string
---@field name string
---@field level integer
---@field value number

---@class game.DemoTable: table<integer, game.DemoItem>
---@field by_code table<string, game.DemoItem>

---@class game.DemoDataCheck
local DemoCheck = {}

---@param value any
---@return boolean
local function is_integer(value)
    return type(value) == "number" and math.type(value) == "integer"
end

---@param value any
---@return boolean
local function is_finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

---严格校验 `data/demo.lua`，保留 `[id]` 主键索引并构建 `by_code` 二级索引（避免共享子表别名）。
---@param data table
---@return game.DemoTable
function DemoCheck.check(data)
    assert(type(data) == "table", "demo 配表必须是 table")
    assert(next(data) ~= nil, "demo 配表不能为空")

    ---@type table<any, any>
    local validated = {}
    ---@type table<string, game.DemoItem>
    local by_code = {}

    for key, entry in pairs(data) do
        assert(is_integer(key), "demo 配表键必须是整数: " .. tostring(key))
        assert(type(entry) == "table", "demo 配表条目必须是 table: id=" .. tostring(key))
        assert(
            is_integer(entry.id) and entry.id == key,
            string.format("demo 配表条目 id 必须等于键 key=%d id=%s", key, tostring(entry.id))
        )
        assert(
            type(entry.code) == "string" and entry.code ~= "",
            string.format("demo 配表条目 code 必须是非空字符串 id=%d", key)
        )
        assert(
            by_code[entry.code] == nil,
            string.format("demo 配表存在重复 code=%s id=%d", entry.code, key)
        )
        assert(
            type(entry.name) == "string" and entry.name ~= "",
            string.format("demo 配表条目 name 必须是非空字符串 id=%d", key)
        )
        assert(
            is_integer(entry.level) and entry.level >= 1,
            string.format("demo 配表条目 level 必须是 >= 1 的整数 id=%d", key)
        )
        assert(
            is_finite_number(entry.value) and entry.value >= 0,
            string.format("demo 配表条目 value 必须是 >= 0 的有限数字 id=%d", key)
        )

        -- 主索引与二级索引各持独立副本，兼容 sharetable 打包与热更新替换语义。
        validated[key] = table.deep_copy(entry)
        by_code[entry.code] = table.deep_copy(entry)
    end

    validated.by_code = by_code
    ---@cast validated game.DemoTable
    return validated
end

return DemoCheck
