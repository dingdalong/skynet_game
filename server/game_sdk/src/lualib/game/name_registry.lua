local base_error = require("base_error")
local bson_util = require("game.bson_util")
local Text = require("game.text")
local audit = require("game.audit")
local alert = require("game.alert")

local DEFAULT_DB_ADDR = ".database"
local DEFAULT_PLAYERS_COL = "players"

---@class game.NameRegistryCommitDetail
---@field cost_applied boolean? 本次提交是否已执行扣卡（用于区分前置拒绝与扣卡异常/失败）
---@field old_name string? 队列内确认的原角色名

---@class game.NameRegistryOptions
---@field biz_id string? 可选业务单号（写入改名审计与异常告警，便于人工核账）
---@field text_opts game.TextValidateOptions? 文本格式校验选项（默认 `charset = "name", min_width = 2, max_width = 16`）
---@field censor_opts game.TextCensorOptions? 可选外部敏感词审核配置（在队列外执行）
---@field precheck_fn (fun(): boolean, string?)? 可选队列外前置只读检查（如查改名卡余额，必须明确返回 `true` 才放行，绝不扣费）
---@field old_name string? 原角色名（用于快速拦截同名及审计留痕）
---@field run_in_queue (fun(fn: fun(): boolean, string?): boolean, string?)? 可选玩家串行队列包装（在 `keyed_queue` 内执行 `commit_fn`）
---@field commit_fn fun(new_name: string): boolean, string?, game.NameRegistryCommitDetail? 在队列内复核状态、扣卡并更新 `data.name`（如 `player:rename(new_name, apply_cost_fn)`），必须明确返回 `true` 才算成功
---@field db_addr any? 默认 `".database"`
---@field players_collection string? 默认 `"players"`
---@field rpc table? 可选 RPC 依赖注入
---@field audit_mod table?
---@field alert_mod table?

---@class game.NameRegistry
local NameRegistry = {}

---@param log_action string
---@param msg string
local function log_failure_safe(log_action, msg)
    local ok_log, log_mod = pcall(require, "log")
    if ok_log and type(log_mod) == "table" and type(log_mod.failure) == "function" then
        log_mod.failure("name_registry", log_action, msg)
    end
end

---精简改名流程（前置普通索引查重，不加分布式锁或唯一索引，偶尔并发重名可接受）：
---1. **队列外前置校验**：格式校验、同名拦截、可选只读预检、外部 HTTP 敏感词审核及 `players` 上 `data.name` 普通索引点查（均不修改状态）；
---2. **队列内扣卡并改名**：在玩家串行队列内调用 `commit_fn(new_name)`（如 `player:rename`），扣卡后设置 `data.name`、发出 `player_renamed` 事件并触发异步存盘；
---3. **结果与人工兜底**：仅区分成功与失败两种结果；扣卡失败或抛异常时写 `player_rename_failed` 审计与告警交客服核实补卡，不自动退卡。
---@param player_id string
---@param new_name string
---@param opts game.NameRegistryOptions
---@return boolean ok
---@return string? err
function NameRegistry.rename(player_id, new_name, opts)
    bson_util.assert_safe_string(player_id, "player_id")
    assert(type(opts) == "table", "opts 必须是 table")
    assert(type(opts.commit_fn) == "function", "name_registry 缺少 opts.commit_fn")

    -- Step 1: 队列外合规校验 -> 同名检查 -> 前置只读验卡 -> 外部 HTTP 敏感词审核
    local text_opts = opts.text_opts or {
        charset = "name",
        min_width = 2,
        max_width = 16,
    }
    local valid_ok, valid_err = Text.validate(new_name, text_opts)
    if not valid_ok then
        return false, valid_err
    end

    if type(opts.old_name) == "string" and opts.old_name == new_name then
        return false, "same_name"
    end

    if type(opts.precheck_fn) == "function" then
        local pre_ok, pre_err = opts.precheck_fn()
        if pre_ok ~= true then
            return false, tostring(pre_err or "precheck_failed")
        end
    end

    if type(opts.censor_opts) == "table" then
        local censor_opts = {}
        for k, v in pairs(opts.censor_opts) do
            censor_opts[k] = v
        end
        censor_opts.scene = censor_opts.scene or "nickname"
        censor_opts.player_id = censor_opts.player_id or player_id
        local allowed, censor_err = Text.check_censor(new_name, censor_opts)
        if not allowed then
            return false, tostring(censor_err or "sensitive_name")
        end
    end

    local rpc = opts.rpc or require("network.rpc")
    local db_addr = opts.db_addr or DEFAULT_DB_ADDR
    local players_col = opts.players_collection or DEFAULT_PLAYERS_COL
    local audit_mod = opts.audit_mod or audit
    local alert_mod = opts.alert_mod or alert

    -- Step 2: 走 players 上 data.name 普通索引点查 MongoDB，前置拦截已知重名
    local find_code, existing =
        rpc.call(db_addr, "find_one", players_col, { ["data.name"] = new_name }, { player_id = 1 })
    if find_code ~= base_error.succ then
        return false, "name_lookup_failed"
    end
    if type(existing) == "table" then
        if existing.player_id == player_id then
            return false, "same_name"
        end
        return false, "name_taken"
    end

    -- Step 3: 回到玩家串行队列内复核、扣卡并设置 data.name
    local function commit_step()
        local ok_call, commit_ok, commit_err, detail = xpcall(opts.commit_fn, debug.traceback, new_name)
        local old_name = (type(detail) == "table" and type(detail.old_name) == "string" and detail.old_name)
            or opts.old_name
            or ""
        local cost_applied = type(detail) == "table" and detail.cost_applied == true or false

        if ok_call and commit_ok == true then
            audit_mod.emit("player_rename", {
                player_id = player_id,
                biz_id = opts.biz_id,
                old_name = old_name,
                new_name = new_name,
                cost_applied = cost_applied,
            })
            return true, nil
        end

        local err_str
        local need_alert = cost_applied
        if not ok_call then
            err_str = tostring(commit_ok)
            need_alert = true
        elseif commit_ok ~= false then
            err_str = tostring(commit_err or ("commit_invalid_return:" .. type(commit_ok)))
            need_alert = true
        else
            err_str = tostring(commit_err or "rename_commit_failed")
        end

        if need_alert then
            local msg = string.format(
                "改名提交失败或扣卡异常（不自动退卡，请按日志核实） player_id=%s biz_id=%s old_name=%s new_name=%s cost_applied=%s err=%s",
                player_id,
                tostring(opts.biz_id or ""),
                old_name,
                new_name,
                tostring(cost_applied),
                err_str
            )
            audit_mod.emit("player_rename_failed", {
                player_id = player_id,
                biz_id = opts.biz_id,
                old_name = old_name,
                new_name = new_name,
                cost_applied = cost_applied,
                error = err_str,
            })
            log_failure_safe("commit_failed", msg)
            alert_mod.emit("name_registry", "commit_failed", msg, {
                player_id = player_id,
                biz_id = opts.biz_id,
            })
        end

        return false, err_str
    end

    if type(opts.run_in_queue) == "function" then
        return opts.run_in_queue(commit_step)
    end
    return commit_step()
end

return NameRegistry
