local DEFAULT_ALERT_ADDR = ".alert"

---@class game.AlertInstallOptions
---@field addr any? 目标告警服务地址（默认 `".alert"`）
---@field send_fn (fun(addr: any, cmd: string, event: table))? 可选发送函数（单测用）

---@class game.Alert
local Alert = {}

---@param addr any
---@param event table
---@param send_fn (fun(addr: any, cmd: string, event: table))?
local function send_non_yielding(addr, event, send_fn)
    if type(send_fn) == "function" then
        pcall(send_fn, addr, "report", event)
        return
    end
    local skynet = package.loaded["skynet"]
    if type(skynet) == "table" and type(skynet.send) == "function" then
        -- 严格非让出投递到节点级 .alert 服务，绝不阻塞日志调用方，也不反向调用 log.failure。
        pcall(skynet.send, addr, "lua", "report", event)
    end
end

---为当前服务 VM 安装 `log.failure` 告警钩子（非让出 `skynet.send` 发往节点唯一 `.alert` 服务统一去重限流）。
---@param opts game.AlertInstallOptions?
---@return boolean installed
function Alert.install(opts)
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")
    local ok_log, log_mod = pcall(require, "log")
    if not ok_log or type(log_mod) ~= "table" or type(log_mod.set_alert_hook) ~= "function" then
        return false
    end
    local addr = (opts and opts.addr) or DEFAULT_ALERT_ADDR
    local send_fn = opts and opts.send_fn or nil
    log_mod.set_alert_hook(function(service, method, err)
        send_non_yielding(addr, {
            level = "error",
            tag = tostring(service or ""),
            action = tostring(method or ""),
            message = tostring(err or ""),
        }, send_fn)
    end)
    return true
end

---卸载当前服务 VM 的 `log.failure` 告警钩子。
function Alert.uninstall()
    local ok_log, log_mod = pcall(require, "log")
    if ok_log and type(log_mod) == "table" and type(log_mod.set_alert_hook) == "function" then
        log_mod.set_alert_hook(nil)
    end
end

---主动向节点级 `.alert` 服务上报运维告警（如支付对账滞留、外部风控降级等）。
---@param tag string
---@param action string
---@param message string
---@param extra table?
---@param opts game.AlertInstallOptions?
function Alert.emit(tag, action, message, extra, opts)
    local addr = (opts and opts.addr) or DEFAULT_ALERT_ADDR
    local send_fn = opts and opts.send_fn or nil
    send_non_yielding(addr, {
        level = "error",
        tag = tostring(tag or ""),
        action = tostring(action or ""),
        message = tostring(message or ""),
        extra = type(extra) == "table" and extra or nil,
    }, send_fn)
end

return Alert
