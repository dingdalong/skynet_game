local cjson = require("cjson.safe")

local REDACTED = "***"

-- 第一档：不会与游戏业务字段重名的敏感词（字段名规范化并按词切分后命中任意一词即脱敏）。
local SENSITIVE_WORDS = {
    secret = true,
    password = true,
    passwd = true,
    signature = true,
    authorization = true,
    cookie = true,
}

-- 第二档：容易与游戏业务字段重名（如 token_count、item_key）的词，仅精确匹配完整规范化字段名。
local SENSITIVE_EXACT_KEYS = {
    token = true,
    access_token = true,
    accesstoken = true,
    refresh_token = true,
    refreshtoken = true,
    resume_token = true,
    resumetoken = true,
    session_token = true,
    sessiontoken = true,
    auth_token = true,
    authtoken = true,
    id_token = true,
    idtoken = true,
    private_key = true,
    privatekey = true,
    api_key = true,
    apikey = true,
    x_api_key = true,
    x_auth_token = true,
}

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

---@param key any
---@return boolean
local function is_sensitive_key(key)
    if type(key) ~= "string" or key == "" then
        return false
    end
    local normalized = key
        :gsub("(%u+)(%u%l)", "%1_%2")
        :gsub("([%l%d])(%u)", "%1_%2")
        :lower()
        :gsub("[^%w]+", "_")
        :gsub("^_+", "")
        :gsub("_+$", "")
    if normalized == "" then
        return false
    end
    if SENSITIVE_EXACT_KEYS[normalized] then
        return true
    end
    for word in normalized:gmatch("[^_]+") do
        if SENSITIVE_WORDS[word] then
            return true
        end
    end
    return false
end

---深拷贝并脱敏审计字段，绝不原地修改调用方传入的表；遇循环引用指向脱敏副本供上层走编码降级。
---@param value any
---@param ancestors table<table, table>
---@return any
local function sanitize_value(value, ancestors)
    if type(value) ~= "table" then
        return value
    end
    if ancestors[value] ~= nil then
        return ancestors[value]
    end
    local out = {}
    ancestors[value] = out
    for key, item in pairs(value) do
        if is_sensitive_key(key) then
            out[key] = REDACTED
        else
            out[key] = sanitize_value(item, ancestors)
        end
    end
    ancestors[value] = nil
    return out
end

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
            summary[key] = is_sensitive_key(key) and REDACTED or val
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

---输出结构化 JSON 审计日志行（直写 `skynet.error`，不受 `log.set_level` 静默过滤，编码前自动拷贝脱敏敏感字段）。
---@param event string
---@param fields table?
---@return string encoded
function Audit.emit(event, fields)
    assert(type(event) == "string" and event ~= "", "audit event 必须是非空字符串")
    assert(fields == nil or type(fields) == "table", "audit fields 必须是 table 或 nil")

    local ts = os.time()
    local safe_fields = fields ~= nil and sanitize_value(fields, {}) or {}
    local encoded, err = cjson.encode({
        event = event,
        ts = ts,
        fields = safe_fields,
    })
    if type(encoded) ~= "string" then
        encoded = assert(cjson.encode({
            event = event,
            ts = ts,
            fields = extract_safe_summary(safe_fields),
            encode_error = tostring(err),
        }))
    end
    write_audit_line(encoded)
    return encoded
end

return Audit
