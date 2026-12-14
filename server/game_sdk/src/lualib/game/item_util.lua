local MAX_INT = math.maxinteger
local MIN_INT = math.mininteger

---@class game.ItemEntry
---@field id integer 道具或货币正整数 ID
---@field count integer 正整数数量

---@class game.ItemUtil
---@field MAX_COUNT integer
local ItemUtil = {
    MAX_COUNT = MAX_INT,
}

---带 64 位有符号整数溢出/下溢保护的安全加法。
---@param a integer
---@param b integer
---@return integer? sum
---@return string? err
function ItemUtil.safe_add(a, b)
    if type(a) ~= "number" or math.type(a) ~= "integer" then
        return nil, "first operand must be integer"
    end
    if type(b) ~= "number" or math.type(b) ~= "integer" then
        return nil, "second operand must be integer"
    end
    if b > 0 and a > MAX_INT - b then
        return nil, "integer_overflow"
    end
    if b < 0 and a < MIN_INT - b then
        return nil, "integer_underflow"
    end
    return a + b, nil
end

---带 64 位有符号整数溢出保护的正整数乘法。
---@param a integer
---@param b integer
---@return integer? product
---@return string? err
function ItemUtil.safe_mul(a, b)
    if type(a) ~= "number" or math.type(a) ~= "integer" or a < 0 then
        return nil, "first operand must be non-negative integer"
    end
    if type(b) ~= "number" or math.type(b) ~= "integer" or b < 0 then
        return nil, "second operand must be non-negative integer"
    end
    if a == 0 or b == 0 then
        return 0, nil
    end
    if a > MAX_INT // b then
        return nil, "integer_overflow"
    end
    return a * b, nil
end

---@param list table
---@return boolean ok
---@return integer count
local function is_dense_array(list)
    local count = #list
    local total_keys = 0
    for k in pairs(list) do
        total_keys = total_keys + 1
        if type(k) ~= "number" or math.type(k) ~= "integer" or k < 1 or k > count then
            return false, count
        end
    end
    return total_keys == count, count
end

---校验并合并道具列表：强拦截浮点、非正数、稀疏数组与 64 位溢出，按 `id` 升序合并重复条目。
---@param items game.ItemEntry[]?
---@return game.ItemEntry[]? normalized
---@return table<integer, integer>|string? by_id_or_err
function ItemUtil.normalize(items)
    if items == nil then
        return {}, {}
    end
    if type(items) ~= "table" then
        return nil, "items must be array or nil"
    end
    local ok_dense, count = is_dense_array(items)
    if not ok_dense then
        return nil, "items must be dense array"
    end

    local by_id = {}
    local ids = {}
    for i = 1, count do
        local entry = items[i]
        if type(entry) ~= "table" then
            return nil, string.format("items[%d] must be table", i)
        end
        local id = entry.id
        local qty = entry.count
        if type(id) ~= "number" or math.type(id) ~= "integer" or id < 1 then
            return nil, string.format("items[%d].id must be positive integer", i)
        end
        if type(qty) ~= "number" or math.type(qty) ~= "integer" or qty < 1 then
            return nil, string.format("items[%d].count must be positive integer", i)
        end
        local prev = by_id[id]
        if prev == nil then
            by_id[id] = qty
            ids[#ids + 1] = id
        else
            local sum, add_err = ItemUtil.safe_add(prev, qty)
            if not sum then
                return nil, string.format("items[%d] count overflow for id=%d: %s", i, id, tostring(add_err))
            end
            by_id[id] = sum
        end
    end

    table.sort(ids)
    ---@type game.ItemEntry[]
    local out = {}
    for i = 1, #ids do
        local id = ids[i]
        out[i] = { id = id, count = by_id[id] }
    end
    return out, by_id
end

---按正整数倍率缩放道具列表（带 64 位溢出保护）。
---@param items game.ItemEntry[]?
---@param factor integer
---@return game.ItemEntry[]? scaled
---@return string? err
function ItemUtil.scale(items, factor)
    if type(factor) ~= "number" or math.type(factor) ~= "integer" or factor < 1 then
        return nil, "factor must be positive integer"
    end
    local normalized, err = ItemUtil.normalize(items)
    if not normalized then
        return nil, tostring(err)
    end
    local out = {}
    for i = 1, #normalized do
        local entry = normalized[i]
        local prod, mul_err = ItemUtil.safe_mul(entry.count, factor)
        if not prod then
            return nil, string.format("scale overflow for id=%d: %s", entry.id, tostring(mul_err))
        end
        out[i] = { id = entry.id, count = prod }
    end
    return out, nil
end

---合并多组道具列表并去重汇总。
---@param ... game.ItemEntry[]?
---@return game.ItemEntry[]? merged
---@return table<integer, integer>|string? by_id_or_err
function ItemUtil.merge(...)
    local flat = {}
    for arg_i = 1, select("#", ...) do
        local list = select(arg_i, ...)
        if list ~= nil then
            if type(list) ~= "table" then
                return nil, "merge argument must be array or nil"
            end
            local ok_dense, count = is_dense_array(list)
            if not ok_dense then
                return nil, "merge argument must be dense array"
            end
            for j = 1, count do
                flat[#flat + 1] = list[j]
            end
        end
    end
    return ItemUtil.normalize(flat)
end

return ItemUtil
