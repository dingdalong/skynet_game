local cjson = require("cjson.safe")

local FALLBACK_SCALAR_KEYS = {
    "scope",
    "command",
    "ok",
    "code",
    "player_id",
    "account",
    "actor",
    "source",
    "error",
}

---@class game.Audit
local Audit = {}

---@param fields table?
---@return table?
local function extract_safe_summary(fields)
    if type(fields) ~= "table" then
        return nil
    end
    local summary = {}
    for i = 1, #FALLBACK_SCALAR_KEYS do
        local key = FALLBACK_SCALAR_KEYS[i]
        local val = fields[key]
        local t = type(val)
        if t == "string" or t == "number" or t == "boolean" then
            summary[key] = val
        end
    end
    return next(summary) ~= nil and summary or nil
end

---@param encoded string
local function write_audit_line(encoded)
    local skynet = package.loaded["skynet"]
    if type(skynet) == "table" and type(skynet.error) == "function" then
        skynet.error(string.format("[audit] %s", encoded))
        return
    end
    local ok_skynet, skynet_mod = pcall(require, "skynet")
    if ok_skynet and type(skynet_mod) == "table" and type(skynet_mod.error) == "function" then
        skynet_mod.error(string.format("[audit] %s", encoded))
        return
    end
    -- 单元测试无 skynet 宿主时回退至最高日志级别输出，确保不受 info/warn 过滤影响。
    local log_mod = require("log")
    if type(log_mod.error) == "function" then
        log_mod.error("audit", "%s", encoded)
    else
        log_mod.info("audit", "%s", encoded)
    end
end

---输出结构化 JSON 审计日志行（直写 `skynet.error`，不受 `log.set_level` 静默过滤）。
---@param event string
---@param fields table?
---@return string encoded
function Audit.emit(event, fields)
    assert(type(event) == "string" and event ~= "", "audit event 必须是非空字符串")
    assert(fields == nil or type(fields) == "table", "audit fields 必须是 table 或 nil")

    local ts = os.time()
    local encoded, err = cjson.encode({
        event = event,
        ts = ts,
        fields = fields or {},
    })
    if type(encoded) ~= "string" then
        encoded = assert(cjson.encode({
            event = event,
            ts = ts,
            fields = extract_safe_summary(fields),
            encode_error = tostring(err),
        }))
    end
    write_audit_line(encoded)
    return encoded
end

return Audit
