local ItemUtil = require("game.item_util")

-- 概率统一采用万分比整数：10000 = 100%，彻底禁用浮点数以消除精度误差。
local PROB_BASE = 10000

---@class game.DropEntry
---@field item_id integer 道具正整数 ID
---@field min_count integer 最小掉落数量（正整数）
---@field max_count integer 最大掉落数量（正整数，>= min_count）
---@field prob integer? 独立概率万分比（0..10000，仅 `mode = "independent"`）
---@field weight integer? 互斥权重非负整数（仅 `mode = "weighted"`）

---@class game.DropGroup
---@field id integer?
---@field mode "independent"|"weighted"
---@field rolls integer? 抽取次数（默认 `1`，仅 `weighted` 模式生效）
---@field repeat_allowed boolean? `weighted` 多次抽取是否允许重复抽中同一项（默认 `true`）
---@field entries game.DropEntry[]
---@field prefix_sums integer[]? 由 `compile_group` 在 `datacheck` 期预计算的整数前缀和
---@field total_weight integer? 由 `compile_group` 在 `datacheck` 期预计算的总权重

---@class game.DropRollOptions
---@field rng (fun(min: integer, max: integer): integer)? 可选整数随机函数（默认 `math.random`）

---@class game.Drop
---@field PROB_BASE integer
local Drop = {
    PROB_BASE = PROB_BASE,
}

---@param val any
---@param label string
---@param min_val integer?
---@param max_val integer?
---@return integer
local function assert_int(val, label, min_val, max_val)
    assert(
        type(val) == "number" and math.type(val) == "integer",
        string.format("掉落配置 %s 必须是整数（禁止浮点数）: %s", label, tostring(val))
    )
    if min_val ~= nil then
        assert(val >= min_val, string.format("掉落配置 %s 必须 >= %d: %d", label, min_val, val))
    end
    if max_val ~= nil then
        assert(val <= max_val, string.format("掉落配置 %s 必须 <= %d: %d", label, max_val, val))
    end
    return val
end

---在 `datacheck` 期校验单个掉落组并预计算互斥权重整数前缀和（零浮点、零运行期衍生缓存）。
---@param group table
---@param item_table table? 可选物品总表（经 `datacheck(data, get_table)` 传入 `get_table("item")`）
---@param path string?
---@return game.DropGroup
function Drop.compile_group(group, item_table, path)
    local prefix = path or "drop_group"
    assert(type(group) == "table", prefix .. " 必须是 table")
    local mode = group.mode
    assert(mode == "independent" or mode == "weighted", prefix .. ".mode 必须是 independent 或 weighted")

    local entries = group.entries
    assert(type(entries) == "table" and #entries >= 1, prefix .. ".entries 必须是非空数组")
    local key_count = 0
    for k in pairs(entries) do
        key_count = key_count + 1
        assert(
            type(k) == "number" and math.type(k) == "integer" and k >= 1 and k <= #entries,
            prefix .. ".entries 必须是连续数组"
        )
    end
    assert(key_count == #entries, prefix .. ".entries 必须是连续数组")

    local rolls = group.rolls == nil and 1 or assert_int(group.rolls, prefix .. ".rolls", 1)
    local repeat_allowed = group.repeat_allowed ~= false
    if group.repeat_allowed ~= nil then
        assert(type(group.repeat_allowed) == "boolean", prefix .. ".repeat_allowed 必须是布尔值")
    end

    local compiled_entries = {}
    local prefix_sums = mode == "weighted" and {} or nil
    local total_weight = 0
    local positive_weight_count = 0

    for i = 1, #entries do
        local e = entries[i]
        local ep = string.format("%s.entries[%d]", prefix, i)
        assert(type(e) == "table", ep .. " 必须是 table")
        local item_id = assert_int(e.item_id, ep .. ".item_id", 1)
        if item_table ~= nil then
            assert(item_table[item_id] ~= nil, string.format("%s 引用了不存在的 item_id=%d", ep, item_id))
        end
        local min_count = assert_int(e.min_count, ep .. ".min_count", 1)
        local max_count = e.max_count == nil and min_count or assert_int(e.max_count, ep .. ".max_count", min_count)

        local compiled = {
            item_id = item_id,
            min_count = min_count,
            max_count = max_count,
        }
        if mode == "independent" then
            compiled.prob = assert_int(e.prob, ep .. ".prob", 0, PROB_BASE)
        else
            local weight = assert_int(e.weight, ep .. ".weight", 0)
            compiled.weight = weight
            if weight > 0 then
                positive_weight_count = positive_weight_count + 1
            end
            local next_total, add_err = ItemUtil.safe_add(total_weight, weight)
            assert(next_total ~= nil, string.format("%s 总权重溢出: %s", ep, tostring(add_err)))
            total_weight = next_total
            prefix_sums[i] = total_weight
        end
        compiled_entries[i] = compiled
    end

    if mode == "weighted" then
        assert(total_weight >= 1, prefix .. " 互斥权重总和必须 >= 1")
        if not repeat_allowed then
            assert(
                rolls <= positive_weight_count,
                string.format("%s 不放回抽取次数 rolls=%d 超过有效权重项数 %d", prefix, rolls, positive_weight_count)
            )
        end
    end

    ---@type game.DropGroup
    local out = {
        id = group.id ~= nil and assert_int(group.id, prefix .. ".id", 1) or nil,
        mode = mode,
        rolls = rolls,
        repeat_allowed = repeat_allowed,
        entries = compiled_entries,
        prefix_sums = prefix_sums,
        total_weight = mode == "weighted" and total_weight or nil,
    }
    return out
end

---批量校验并编译整张掉落配表（直接在 `datacheck/drop.lua` 中返回结果写入 `sharetable`）。
---@param raw_table table
---@param item_table table?
---@return table<integer, game.DropGroup>
function Drop.compile_table(raw_table, item_table)
    assert(type(raw_table) == "table" and next(raw_table) ~= nil, "drop 配表必须是非空 table")
    local compiled = {}
    for key, group in pairs(raw_table) do
        local gid = assert_int(key, "drop key", 1)
        if type(group) == "table" and group.id ~= nil then
            assert(group.id == gid, string.format("drop[%d].id 与主键不一致: %s", gid, tostring(group.id)))
        end
        local g = Drop.compile_group(group, item_table, string.format("drop[%d]", gid))
        g.id = gid
        compiled[gid] = g
    end
    return compiled
end

---在整数前缀和数组中二分查找首个 `prefix_sums[idx] >= target` 的位置。
---@param prefix_sums integer[]
---@param target integer
---@return integer
local function lower_bound(prefix_sums, target)
    local lo, hi = 1, #prefix_sums
    while lo < hi do
        local mid = (lo + hi) // 2
        if prefix_sums[mid] < target then
            lo = mid + 1
        else
            hi = mid
        end
    end
    return lo
end

---@param entry game.DropEntry
---@param rng fun(min: integer, max: integer): integer
---@return integer
local function pick_count(entry, rng)
    local min_count = entry.min_count
    local max_count = entry.max_count == nil and min_count or entry.max_count
    assert(
        type(min_count) == "number"
        and math.type(min_count) == "integer"
        and min_count >= 1
        and type(max_count) == "number"
        and math.type(max_count) == "integer"
        and max_count >= min_count,
        "掉落条目 min_count/max_count 必须是有效正整数且 max_count >= min_count"
    )
    if min_count == max_count then
        return min_count
    end
    return rng(min_count, max_count)
end

---按掉落组配置执行一次纯整数掉落（不缓存配置表，请每次即时传入 `datatable.get("drop")[id]`）。
---@param group game.DropGroup
---@param opts game.DropRollOptions?
---@return game.ItemEntry[]
function Drop.roll(group, opts)
    assert(type(group) == "table", "drop group 必须是 table")
    local rng = (opts and opts.rng) or math.random
    assert(type(rng) == "function", "rng 必须是函数")

    local raw_rewards = {}
    local entries = group.entries
    assert(type(entries) == "table" and #entries >= 1, "drop group.entries 必须是非空数组")

    if group.mode == "independent" then
        for i = 1, #entries do
            local e = entries[i]
            local prob = e.prob or 0
            if prob >= PROB_BASE or (prob > 0 and rng(1, PROB_BASE) <= prob) then
                raw_rewards[#raw_rewards + 1] = {
                    id = e.item_id,
                    count = pick_count(e, rng),
                }
            end
        end
    elseif group.mode == "weighted" then
        local rolls = group.rolls == nil and 1 or assert_int(group.rolls, "drop group.rolls", 1)
        local repeat_allowed = group.repeat_allowed ~= false

        if repeat_allowed or rolls == 1 then
            local prefix_sums = group.prefix_sums
            local total_weight = group.total_weight
            local roll_entries = entries
            if type(prefix_sums) ~= "table" or type(total_weight) ~= "number" then
                local compiled = Drop.compile_group(group)
                prefix_sums = assert(compiled.prefix_sums)
                total_weight = assert(compiled.total_weight)
                roll_entries = compiled.entries
            end
            for _ = 1, rolls do
                local hit = rng(1, total_weight)
                local idx = lower_bound(prefix_sums, hit)
                local e = roll_entries[idx]
                raw_rewards[#raw_rewards + 1] = {
                    id = e.item_id,
                    count = pick_count(e, rng),
                }
            end
        else
            -- 不放回加权抽取：按剩余池实时纯整数累加，保持零浮点且不修改只读配表。
            local pool = {}
            local remaining_weight = 0
            for i = 1, #entries do
                local w = entries[i].weight or 0
                if w > 0 then
                    pool[#pool + 1] = entries[i]
                    remaining_weight = remaining_weight + w
                end
            end
            assert(rolls <= #pool, "不放回抽取次数超过有效权重项数")
            for _ = 1, rolls do
                local hit = rng(1, remaining_weight)
                local acc = 0
                local picked_i = #pool
                for i = 1, #pool do
                    acc = acc + pool[i].weight
                    if acc >= hit then
                        picked_i = i
                        break
                    end
                end
                local e = table.remove(pool, picked_i)
                remaining_weight = remaining_weight - e.weight
                raw_rewards[#raw_rewards + 1] = {
                    id = e.item_id,
                    count = pick_count(e, rng),
                }
            end
        end
    else
        error("未知的掉落模式: " .. tostring(group.mode))
    end

    local normalized, err = ItemUtil.normalize(raw_rewards)
    assert(normalized ~= nil, "掉落结果汇总失败: " .. tostring(err))
    return normalized
end

return Drop
