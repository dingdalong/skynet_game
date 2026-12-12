local crypto = require("helper.crypto")
local ItemUtil = require("game.item_util")
local Mail = require("game.mail")
local audit = require("game.audit")
local uuid = require("game.uuid")

local DEFAULT_OVERFLOW_TITLE = "背包已满物品补发"
local DEFAULT_OVERFLOW_CONTENT = "您的背包空间不足，以下溢出物品已通过邮件发放，请及时查收。"

---@class game.EconomyAdapter
---@field get_balance fun(item_id: integer): integer
---@field can_grant (fun(item_id: integer, count: integer): integer|boolean, integer?)? 返回 `(accepted_count, overflow_count)` 或布尔值
---@field plan_grants (fun(grants: game.ItemEntry[]): game.ItemEntry[], game.ItemEntry[])? 可选整批容量规划（多道具竞争格子时使用）
---@field apply_cost fun(item_id: integer, count: integer)
---@field apply_grant fun(item_id: integer, count: integer)
---@field snapshot (fun(): any)? 可选原子快照函数（异常回滚用）
---@field restore (fun(snap: any))? 可选原子快照恢复函数

---@class game.EconomyExchangeSpec
---@field costs game.ItemEntry[]? 扣除列表
---@field grants game.ItemEntry[]? 发放列表
---@field reason string 必填审计来源标识（如 `"shop_buy"` / `"gacha"` / `"mail_claim"`）
---@field biz_id string? 可选业务单号/幂等键（用于审计关联与溢出邮件去重键）
---@field overflow_mode ("mail"|"reject")? 背包满时的处理策略（默认 `"mail"`：落盘后发普通个人邮件）
---@field mail_title string? 溢出邮件标题
---@field mail_content string? 溢出邮件正文

---@class game.EconomyOptions
---@field adapter game.EconomyAdapter
---@field audit_mod table?

---@class game.EconomyResult
---@field costs game.ItemEntry[]
---@field grants game.ItemEntry[]
---@field overflow game.ItemEntry[]
---@field overflow_mail_biz_key string?

---@class game.Economy
local Economy = {}

---@param player table
---@param adapter game.EconomyAdapter
---@param grants game.ItemEntry[]
---@param costs_by_id table<integer, integer>
---@return game.ItemEntry[]? direct_grants
---@return game.ItemEntry[]? overflow_grants
---@return string? err
local function plan_grants(player, adapter, grants, costs_by_id)
    local _ = player
    if #grants == 0 then
        return {}, {}, nil
    end

    local direct = {}
    local overflow = {}

    if type(adapter.plan_grants) == "function" then
        local d_list, o_list = adapter.plan_grants(grants)
        local norm_d, d_err = ItemUtil.normalize(d_list)
        if not norm_d then
            return nil, nil, "invalid plan_grants direct: " .. tostring(d_err)
        end
        local norm_o, o_err = ItemUtil.normalize(o_list)
        if not norm_o then
            return nil, nil, "invalid plan_grants overflow: " .. tostring(o_err)
        end
        direct = norm_d
        overflow = norm_o
    else
        for i = 1, #grants do
            local entry = grants[i]
            local accepted = entry.count
            local over = 0
            if type(adapter.can_grant) == "function" then
                local r1, r2 = adapter.can_grant(entry.id, entry.count)
                if type(r1) == "boolean" then
                    if not r1 then
                        accepted = 0
                        over = entry.count
                    end
                elseif type(r1) == "number" and math.type(r1) == "integer" and r1 >= 0 then
                    accepted = math.min(r1, entry.count)
                    over = (type(r2) == "number" and math.type(r2) == "integer" and r2 >= 0) and r2
                        or (entry.count - accepted)
                else
                    return nil, nil, "adapter.can_grant returned invalid value"
                end
            end
            if accepted > 0 then
                direct[#direct + 1] = { id = entry.id, count = accepted }
            end
            if over > 0 then
                overflow[#overflow + 1] = { id = entry.id, count = over }
            end
        end
    end

    -- 校验直接入包发放不会触发 64 位整数溢出（考虑本次同步扣除后的余额）。
    for i = 1, #direct do
        local entry = direct[i]
        local cur = adapter.get_balance(entry.id) or 0
        local deducted = costs_by_id[entry.id] or 0
        local base_bal = cur - deducted
        local sum, add_err = ItemUtil.safe_add(base_bal, entry.count)
        if not sum then
            return nil, nil, string.format("grant overflow item_id=%d: %s", entry.id, tostring(add_err))
        end
    end

    return direct, overflow, nil
end

---@param spec game.EconomyExchangeSpec
---@param player_id string
---@return string
local function build_overflow_biz_key(spec, player_id)
    if type(spec.biz_id) == "string" and spec.biz_id ~= "" then
        return "overflow:" .. player_id .. ":" .. spec.biz_id
    end
    if uuid._state and uuid._state.default and uuid._state.default.worker_id ~= nil then
        return "overflow:" .. player_id .. ":" .. uuid.gen()
    end
    return "overflow:" .. player_id .. ":" .. crypto.random_hex(16)
end

---三段式事务经济变更（`Coalesce → Validate → Apply`），确保：
---1. 重复 `id` 先合并再校验，杜绝拆单绕过余额检查与 64 位溢出；
---2. 校验阶段零写状态，失败原子拒绝；
---3. 执行阶段异常自动回滚（绝不半扣半发），成功后必写 `economy_change` 审计日志与玩家事件；
---4. 背包溢出不建第二套表，而是挂入玩家待发队列，待 `Player:commit_save_snapshot` 玩家档落盘成功后异步发普通个人邮件（崩溃落盘前零刷物，落盘后审计可查可补发）。
---@param player table
---@param spec game.EconomyExchangeSpec
---@param opts game.EconomyOptions
---@return boolean ok
---@return game.EconomyResult|string result_or_err
---@return table|string? detail
function Economy.exchange(player, spec, opts)
    assert(type(player) == "table" and type(player.player_id) == "string", "player 对象无效")
    assert(type(spec) == "table", "spec 必须是 table")
    assert(type(spec.reason) == "string" and spec.reason ~= "", "economy reason 必须是非空字符串")
    assert(type(opts) == "table" and type(opts.adapter) == "table", "economy 缺少 opts.adapter")

    local adapter = opts.adapter
    assert(type(adapter.get_balance) == "function", "adapter.get_balance 必须是函数")
    assert(type(adapter.apply_cost) == "function", "adapter.apply_cost 必须是函数")
    assert(type(adapter.apply_grant) == "function", "adapter.apply_grant 必须是函数")

    local overflow_mode = spec.overflow_mode or "mail"
    assert(overflow_mode == "mail" or overflow_mode == "reject", "overflow_mode 必须是 mail 或 reject")

    -- Phase 1: Coalesce（合并重复 ID，校验正整数与 64 位溢出）
    local costs, costs_by_id = ItemUtil.normalize(spec.costs)
    if not costs then
        return false, "invalid_costs", tostring(costs_by_id)
    end
    local grants, grants_by_id = ItemUtil.normalize(spec.grants)
    if not grants then
        return false, "invalid_grants", tostring(grants_by_id)
    end

    -- Phase 2: Validate（全量前置校验，零状态修改）
    for i = 1, #costs do
        local entry = costs[i]
        local have = adapter.get_balance(entry.id) or 0
        if type(have) ~= "number" or math.type(have) ~= "integer" or have < entry.count then
            return false, "insufficient_balance", {
                item_id = entry.id,
                need = entry.count,
                have = have,
            }
        end
    end

    ---@cast costs_by_id table<integer, integer>
    local direct_grants, overflow_grants, plan_err = plan_grants(player, adapter, grants, costs_by_id)
    if not direct_grants or not overflow_grants then
        return false, "grant_validate_failed", plan_err
    end

    if #overflow_grants > 0 and overflow_mode == "reject" then
        return false, "bag_full", { overflow = overflow_grants }
    end
    local enqueue_mail_fn = type(player.queue_outbox_mail) == "function" and player.queue_outbox_mail
        or (type(player.queue_overflow_mail) == "function" and player.queue_overflow_mail or nil)
    local overflow_mail_spec = nil
    if #overflow_grants > 0 then
        if enqueue_mail_fn == nil then
            return false, "overflow_mail_unsupported", "player 缺少 queue_outbox_mail / queue_overflow_mail 方法"
        end
        local overflow_biz_key_preview = build_overflow_biz_key(spec, player.player_id)
        local validated_mail, mail_err = Mail.validate_spec({
            biz_key = overflow_biz_key_preview,
            title = spec.mail_title ~= nil and spec.mail_title or DEFAULT_OVERFLOW_TITLE,
            content = spec.mail_content ~= nil and spec.mail_content or DEFAULT_OVERFLOW_CONTENT,
            attachments = overflow_grants,
            source = "overflow",
        }, { require_biz_key = true })
        if not validated_mail then
            return false, "invalid_overflow_mail", tostring(mail_err)
        end
        overflow_mail_spec = validated_mail
    end

    -- Phase 3: Apply（带异常回滚保护，零半扣半发）
    local snap = type(adapter.snapshot) == "function" and adapter.snapshot() or nil
    local applied_costs = {}
    local applied_grants = {}

    local ok_apply, apply_err = xpcall(function()
        for i = 1, #costs do
            local entry = costs[i]
            adapter.apply_cost(entry.id, entry.count)
            applied_costs[#applied_costs + 1] = entry
        end
        for i = 1, #direct_grants do
            local entry = direct_grants[i]
            adapter.apply_grant(entry.id, entry.count)
            applied_grants[#applied_grants + 1] = entry
        end
    end, debug.traceback)

    if not ok_apply then
        if snap ~= nil and type(adapter.restore) == "function" then
            pcall(adapter.restore, snap)
        else
            for i = #applied_grants, 1, -1 do
                pcall(adapter.apply_cost, applied_grants[i].id, applied_grants[i].count)
            end
            for i = #applied_costs, 1, -1 do
                pcall(adapter.apply_grant, applied_costs[i].id, applied_costs[i].count)
            end
        end
        local ok_log, log_mod = pcall(require, "log")
        if ok_log and type(log_mod) == "table" and type(log_mod.failure) == "function" then
            log_mod.failure(
                "economy",
                "apply_rollback",
                string.format("player_id=%s reason=%s err=%s", player.player_id, spec.reason, tostring(apply_err))
            )
        end
        return false, "apply_failed", tostring(apply_err)
    end

    local overflow_biz_key = nil
    if overflow_mail_spec ~= nil then
        overflow_biz_key = overflow_mail_spec.biz_key
        enqueue_mail_fn(player, overflow_mail_spec)
    end

    local audit_mod = opts.audit_mod or audit
    audit_mod.emit("economy_change", {
        player_id = player.player_id,
        reason = spec.reason,
        biz_id = spec.biz_id,
        costs = costs,
        grants = direct_grants,
        overflow = overflow_grants,
        overflow_mail_biz_key = overflow_biz_key,
    })

    if type(player.emit) == "function" then
        player:emit("economy_changed", {
            reason = spec.reason,
            biz_id = spec.biz_id,
            costs = costs,
            grants = direct_grants,
            overflow = overflow_grants,
        })
        for i = 1, #costs do
            player:emit("item_consumed", {
                item_id = costs[i].id,
                count = costs[i].count,
                reason = spec.reason,
            })
        end
        for i = 1, #direct_grants do
            player:emit("item_gained", {
                item_id = direct_grants[i].id,
                count = direct_grants[i].count,
                reason = spec.reason,
            })
        end
    end

    return true, {
        costs = costs,
        grants = direct_grants,
        overflow = overflow_grants,
        overflow_mail_biz_key = overflow_biz_key,
    }
end

---便捷扣除入口。
---@param player table
---@param costs game.ItemEntry[]
---@param reason string
---@param opts game.EconomyOptions
---@param biz_id string?
---@return boolean ok
---@return game.EconomyResult|string result_or_err
---@return table|string? detail
function Economy.consume(player, costs, reason, opts, biz_id)
    return Economy.exchange(player, {
        costs = costs,
        reason = reason,
        biz_id = biz_id,
    }, opts)
end

---便捷发放入口（支持 `overflow_mode = "mail" | "reject"`）。
---@param player table
---@param grants game.ItemEntry[]
---@param reason string
---@param opts game.EconomyOptions
---@param extra { biz_id: string?, overflow_mode: ("mail"|"reject")?, mail_title: string?, mail_content: string? }?
---@return boolean ok
---@return game.EconomyResult|string result_or_err
---@return table|string? detail
function Economy.grant(player, grants, reason, opts, extra)
    return Economy.exchange(player, {
        grants = grants,
        reason = reason,
        biz_id = extra and extra.biz_id or nil,
        overflow_mode = extra and extra.overflow_mode or nil,
        mail_title = extra and extra.mail_title or nil,
        mail_content = extra and extra.mail_content or nil,
    }, opts)
end

return Economy
