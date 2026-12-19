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

---@class game.AuditOptions
---@field raw string[]? 顶层字段名数组：对应字段原样保留不做敏感词脱敏（如存档丢批原文 `update`）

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

---@param opts game.AuditOptions?
---@return table<string, boolean>?
local function build_raw_set(opts)
    if opts == nil then
        return nil
    end
    assert(type(opts) == "table", "audit opts 必须是 table 或 nil")
    if opts.raw == nil then
        return nil
    end
    assert(type(opts.raw) == "table", "audit opts.raw 必须是非空字符串数组或 nil")
    local raw_set = {}
    local count = 0
    for k, v in pairs(opts.raw) do
        assert(
            type(k) == "number" and math.type(k) == "integer" and k >= 1 and type(v) == "string" and v ~= "",
            "audit opts.raw 必须是非空字符串数组"
        )
        raw_set[v] = true
        count = count + 1
    end
    assert(count == #opts.raw, "audit opts.raw 必须是紧凑数组")
    return next(raw_set) ~= nil and raw_set or nil
end

---@param fields table?
---@param raw_set table<string, boolean>?
---@return table
local function sanitize_top_fields(fields, raw_set)
    if fields == nil then
        return {}
    end
    local out = {}
    local ancestors = { [fields] = out }
    for key, item in pairs(fields) do
        if raw_set ~= nil and raw_set[key] then
            out[key] = item
        elseif is_sensitive_key(key) then
            out[key] = REDACTED
        else
            out[key] = sanitize_value(item, ancestors)
        end
    end
    ancestors[fields] = nil
    return out
end

---@param fields table?
---@param raw_set table<string, boolean>?
---@return table?
local function extract_safe_summary(fields, raw_set)
    if type(fields) ~= "table" then
        return nil
    end
    local summary = {}
    for i = 1, #FALLBACK_SCALAR_KEYS do
        local key = FALLBACK_SCALAR_KEYS[i]
        local val = fields[key]
        local t = type(val)
        if t == "string" or t == "number" or t == "boolean" then
            local keep_raw = raw_set ~= nil and raw_set[key] == true
            summary[key] = (not keep_raw and is_sensitive_key(key)) and REDACTED or val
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

---输出结构化 JSON 审计日志行（直写 `skynet.error`，不受 `log.set_level` 静默过滤，编码前自动拷贝脱敏敏感字段；
---可通过 `opts.raw` 声明无需脱敏、需原样留存恢复的顶层字段）。
---@param event string
---@param fields table?
---@param opts game.AuditOptions?
---@return string encoded
function Audit.emit(event, fields, opts)
    assert(type(event) == "string" and event ~= "", "audit event 必须是非空字符串")
    assert(fields == nil or type(fields) == "table", "audit fields 必须是 table 或 nil")
    local raw_set = build_raw_set(opts)

    local ts = os.time()
    local safe_fields = sanitize_top_fields(fields, raw_set)
    local encoded, err = cjson.encode({
        event = event,
        ts = ts,
        fields = safe_fields,
    })
    if type(encoded) ~= "string" then
        encoded = assert(cjson.encode({
            event = event,
            ts = ts,
            fields = extract_safe_summary(safe_fields, raw_set),
            encode_error = tostring(err),
        }))
    end
    write_audit_line(encoded)
    return encoded
end

return Audit
