local bson_util = require("game.bson_util")
local ItemUtil = require("game.item_util")
local Mail = require("game.mail")
local audit = require("game.audit")
local alert = require("game.alert")

local DEFAULT_OVERFLOW_TITLE = "背包已满物品补发"
local DEFAULT_OVERFLOW_CONTENT = "您的背包空间不足，以下溢出物品已通过邮件发放，请及时查收。"

---@class game.EconomyAdapter
---@field get_balance fun(item_id: integer): integer
---@field can_grant (fun(item_id: integer, count: integer): integer|boolean, integer?)? 返回 `(accepted_count, overflow_count)` 或布尔值
---@field plan_grants (fun(grants: game.ItemEntry[]): game.ItemEntry[], game.ItemEntry[])? 可选整批容量规划（多道具竞争格子时使用）
---@field apply_cost fun(item_id: integer, count: integer): boolean, any? 必须明确返回 `true` 才算扣除成功；返回 `false`/`nil` 或抛错均立即中止
---@field apply_grant fun(item_id: integer, count: integer): boolean, any? 必须明确返回 `true` 才算发放成功；返回 `false`/`nil` 或抛错均立即中止

---@class game.EconomyExchangeSpec
---@field costs game.ItemEntry[]? 扣除列表
---@field grants game.ItemEntry[]? 发放列表
---@field reason string 必填审计来源标识（如 `"shop_buy"` / `"gacha"` / `"mail_claim"`）
---@field biz_id string? 可选业务单号（仅用于审计串联与人工核账，不替代业务源头防重）
---@field overflow_mode ("mail"|"reject")? 背包满时的处理策略（默认 `"mail"`：暂存内存，待本批玩家档落盘成功后尝试发普通邮件一次）
---@field mail_title string? 溢出邮件标题
---@field mail_content string? 溢出邮件正文
---@field mail_ttl_sec integer? 溢出邮件有效期秒数（默认 30 天）

---@class game.EconomyOptions
---@field adapter game.EconomyAdapter
---@field audit_mod table?
---@field alert_mod table?

---@class game.EconomyResult
---@field costs game.ItemEntry[]
---@field grants game.ItemEntry[]
---@field overflow game.ItemEntry[]

---@class game.EconomyFailureDetail
---@field stage "apply_cost"|"apply_grant"|"queue_overflow_mail"
---@field outcome "failed"|"unknown"|"exception_unknown"
---@field error string
---@field expected_costs game.ItemEntry[]
---@field confirmed_costs game.ItemEntry[]
---@field unknown_cost game.ItemEntry?
---@field expected_grants game.ItemEntry[]
---@field confirmed_grants game.ItemEntry[]
---@field unknown_grant game.ItemEntry?
---@field expected_overflow game.ItemEntry[]
---@field overflow_queued boolean
---@field overflow_unknown boolean

---@class game.Economy
local Economy = {}

---@param adapter game.EconomyAdapter
---@param grants game.ItemEntry[]
---@param grants_by_id table<integer, integer>
---@param costs_by_id table<integer, integer>
---@return game.ItemEntry[]? direct_grants
---@return game.ItemEntry[]? overflow_grants
---@return string? err
local function plan_grants(adapter, grants, grants_by_id, costs_by_id)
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
                    if r1 > entry.count then
                        return nil, nil, string.format(
                            "adapter.can_grant accepted exceeds count item_id=%d accepted=%d count=%d",
                            entry.id,
                            r1,
                            entry.count
                        )
                    end
                    accepted = r1
                    if r2 ~= nil then
                        if type(r2) ~= "number" or math.type(r2) ~= "integer" or r2 < 0 then
                            return nil, nil, "adapter.can_grant returned invalid overflow count"
                        end
                        over = r2
                    else
                        over = entry.count - accepted
                    end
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

    -- 严格逐项守恒校验：直接入包数量 + 溢出数量必须逐 item_id 精确等于应发数量，杜绝适配器缺陷导致刷道具或静默吞道具。
    local combined_by_id = {}
    for i = 1, #direct do
        local entry = direct[i]
        local sum, add_err = ItemUtil.safe_add(combined_by_id[entry.id] or 0, entry.count)
        if not sum then
            return nil, nil,
                string.format("grant plan conservation overflow item_id=%d: %s", entry.id, tostring(add_err))
        end
        combined_by_id[entry.id] = sum
    end
    for i = 1, #overflow do
        local entry = overflow[i]
        local sum, add_err = ItemUtil.safe_add(combined_by_id[entry.id] or 0, entry.count)
        if not sum then
            return nil, nil,
                string.format("grant plan conservation overflow item_id=%d: %s", entry.id, tostring(add_err))
        end
        combined_by_id[entry.id] = sum
    end
    for id, expected_count in pairs(grants_by_id) do
        local actual_count = combined_by_id[id] or 0
        if actual_count ~= expected_count then
            return nil, nil, string.format(
                "grant plan conservation mismatch item_id=%d expected=%d actual=%d",
                id,
                expected_count,
                actual_count
            )
        end
    end
    for id, actual_count in pairs(combined_by_id) do
        if grants_by_id[id] ~= actual_count then
            return nil, nil, string.format(
                "grant plan unexpected item_id=%d expected=%d actual=%d",
                id,
                grants_by_id[id] or 0,
                actual_count
            )
        end
    end

    -- 校验直接入包发放不会触发 64 位整数溢出（考虑本次同步扣除后的余额）。
    for i = 1, #direct do
        local entry = direct[i]
        local cur = adapter.get_balance(entry.id) or 0
        if type(cur) ~= "number" or math.type(cur) ~= "integer" then
            return nil, nil, string.format("grant invalid current balance item_id=%d", entry.id)
        end
        local deducted = costs_by_id[entry.id] or 0
        local base_bal = cur - deducted
        local sum, add_err = ItemUtil.safe_add(base_bal, entry.count)
        if not sum then
            return nil, nil, string.format("grant overflow item_id=%d: %s", entry.id, tostring(add_err))
        end
    end

    return direct, overflow, nil
end

---@param ok_call boolean
---@param res any
---@param err any
---@param label string
---@return "failed"|"unknown"|"exception_unknown" outcome
---@return string reason
local function classify_callback_failure(ok_call, res, err, label)
    if not ok_call then
        return "exception_unknown", tostring(res)
    end
    if res == false then
        return "failed", tostring(err or (label .. "_returned_false"))
    end
    return "unknown", tostring(err or (label .. "_invalid_return:" .. type(res)))
end

---@param audit_mod table
---@param alert_mod table
---@param player table
---@param spec game.EconomyExchangeSpec
---@param detail game.EconomyFailureDetail
local function report_apply_failure(audit_mod, alert_mod, player, spec, detail)
    audit_mod.emit("economy_change_failed", {
        player_id = player.player_id,
        reason = spec.reason,
        biz_id = spec.biz_id,
        failed_stage = detail.stage,
        outcome = detail.outcome,
        error = detail.error,
        expected_costs = detail.expected_costs,
        confirmed_costs = detail.confirmed_costs,
        unknown_cost = detail.unknown_cost,
        expected_grants = detail.expected_grants,
        confirmed_grants = detail.confirmed_grants,
        unknown_grant = detail.unknown_grant,
        expected_overflow = detail.expected_overflow,
        overflow_queued = detail.overflow_queued,
        overflow_unknown = detail.overflow_unknown,
    })

    local msg = string.format(
        "player_id=%s reason=%s biz_id=%s stage=%s outcome=%s err=%s",
        player.player_id,
        spec.reason,
        tostring(spec.biz_id or ""),
        detail.stage,
        detail.outcome,
        detail.error
    )
    local ok_log, log_mod = pcall(require, "log")
    if ok_log and type(log_mod) == "table" and type(log_mod.failure) == "function" then
        log_mod.failure("economy", "apply_failed", msg)
    end
    if type(alert_mod) == "table" and type(alert_mod.emit) == "function" then
        alert_mod.emit("economy", "apply_failed", msg, {
            player_id = player.player_id,
            reason = spec.reason,
            biz_id = spec.biz_id,
            stage = detail.stage,
            outcome = detail.outcome,
        })
    end
end

---经济变更核心入口（`Coalesce → Validate → Apply`），遵守 L1 资产底线：
---1. 重复请求由购买、结算、领取等业务源头使用自身持久业务记录拦截；本模块只将 `biz_id` 用于日志关联，不承诺传 `biz_id` 即幂等；
---2. 前置合并并校验余额、容量、逐项数量守恒（直接入包 + 溢出 == 应发）、64 位整数边界与溢出邮件参数，失败零写状态；
---3. 按序执行扣除 → 直接入包 → 暂存溢出待发邮件（仅随本批玩家档落盘成功后尝试发送一次）；`apply_cost`/`apply_grant` 必须明确返回 `true` 才继续；
---4. 执行阶段任一步骤返回非 `true` 或抛错立即停止，绝不自动回滚、退款或重发，保留已发生变更并统一输出审计与告警供客服核账。
---@param player table
---@param spec game.EconomyExchangeSpec
---@param opts game.EconomyOptions
---@return boolean ok
---@return game.EconomyResult|string result_or_err
---@return game.EconomyFailureDetail|table|string? detail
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

    local audit_mod = opts.audit_mod or audit
    local alert_mod = opts.alert_mod or alert

    if spec.biz_id ~= nil then
        local ok_bi, bi_err = bson_util.check_safe_string(spec.biz_id, "economy biz_id", false)
        if not ok_bi then
            return false, "invalid_biz_id", tostring(bi_err)
        end
    end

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

    ---@cast grants_by_id table<integer, integer>
    ---@cast costs_by_id table<integer, integer>
    local direct_grants, overflow_grants, plan_err = plan_grants(adapter, grants, grants_by_id, costs_by_id)
    if not direct_grants or not overflow_grants then
        return false, "grant_validate_failed", plan_err
    end

    if #overflow_grants > 0 and overflow_mode == "reject" then
        return false, "bag_full", { overflow = overflow_grants }
    end

    local queue_mail_fn = type(player.queue_pending_mail) == "function" and player.queue_pending_mail or nil
    local overflow_mail_spec = nil
    if #overflow_grants > 0 then
        if queue_mail_fn == nil then
            return false, "overflow_mail_unsupported", "player 缺少 queue_pending_mail 方法"
        end
        local validated_mail, mail_err = Mail.validate_spec({
            biz_id = spec.biz_id,
            title = spec.mail_title ~= nil and spec.mail_title or DEFAULT_OVERFLOW_TITLE,
            content = spec.mail_content ~= nil and spec.mail_content or DEFAULT_OVERFLOW_CONTENT,
            attachments = overflow_grants,
            source = "overflow",
            ttl_sec = spec.mail_ttl_sec,
        })
        if not validated_mail then
            return false, "invalid_overflow_mail", tostring(mail_err)
        end
        overflow_mail_spec = validated_mail
    end

    -- Phase 3: Apply（按序执行，每步必须明确成功；遇非 true 或抛错即停、绝不自动回滚）
    local confirmed_costs = {}
    local confirmed_grants = {}

    ---@param stage "apply_cost"|"apply_grant"|"queue_overflow_mail"
    ---@param ok_call boolean
    ---@param res any
    ---@param err any
    ---@param unknown_item game.ItemEntry?
    local function fail_apply(stage, ok_call, res, err, unknown_item)
        local outcome, err_str = classify_callback_failure(ok_call, res, err, stage)
        ---@type game.EconomyFailureDetail
        local detail = {
            stage = stage,
            outcome = outcome,
            error = err_str,
            expected_costs = costs,
            confirmed_costs = confirmed_costs,
            unknown_cost = stage == "apply_cost" and unknown_item or nil,
            expected_grants = direct_grants,
            confirmed_grants = confirmed_grants,
            unknown_grant = stage == "apply_grant" and unknown_item or nil,
            expected_overflow = overflow_grants,
            overflow_queued = false,
            overflow_unknown = stage == "queue_overflow_mail" and outcome ~= "failed",
        }
        report_apply_failure(audit_mod, alert_mod, player, spec, detail)
        return false, "apply_failed", detail
    end

    for i = 1, #costs do
        local entry = costs[i]
        local ok_call, ok_step, step_err = xpcall(adapter.apply_cost, debug.traceback, entry.id, entry.count)
        if not ok_call or ok_step ~= true then
            return fail_apply("apply_cost", ok_call, ok_step, step_err, entry)
        end
        confirmed_costs[#confirmed_costs + 1] = entry
    end

    for i = 1, #direct_grants do
        local entry = direct_grants[i]
        local ok_call, ok_step, step_err = xpcall(adapter.apply_grant, debug.traceback, entry.id, entry.count)
        if not ok_call or ok_step ~= true then
            return fail_apply("apply_grant", ok_call, ok_step, step_err, entry)
        end
        confirmed_grants[#confirmed_grants + 1] = entry
    end

    if overflow_mail_spec ~= nil then
        local ok_mail, mail_res, mail_err = xpcall(queue_mail_fn, debug.traceback, player, overflow_mail_spec)
        if not ok_mail or (type(mail_res) ~= "table" and mail_res ~= true) then
            return fail_apply("queue_overflow_mail", ok_mail, mail_res, mail_err, nil)
        end
    end

    audit_mod.emit("economy_change", {
        player_id = player.player_id,
        reason = spec.reason,
        biz_id = spec.biz_id,
        costs = costs,
        grants = direct_grants,
        overflow = overflow_grants,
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
---@return game.EconomyFailureDetail|table|string? detail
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
---@param extra { biz_id: string?, overflow_mode: ("mail"|"reject")?, mail_title: string?, mail_content: string?, mail_ttl_sec: integer? }?
---@return boolean ok
---@return game.EconomyResult|string result_or_err
---@return game.EconomyFailureDetail|table|string? detail
function Economy.grant(player, grants, reason, opts, extra)
    return Economy.exchange(player, {
        grants = grants,
        reason = reason,
        biz_id = extra and extra.biz_id or nil,
        overflow_mode = extra and extra.overflow_mode or nil,
        mail_title = extra and extra.mail_title or nil,
        mail_content = extra and extra.mail_content or nil,
        mail_ttl_sec = extra and extra.mail_ttl_sec or nil,
    }, opts)
end

return Economy
