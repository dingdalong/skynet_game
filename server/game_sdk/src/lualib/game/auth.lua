local crypto = require("helper.crypto")

local TTL_CLOCK_SKEW_SEC = 30

---@class game.Auth
local Auth = {}

---@param account any
---@return boolean
local function is_safe_account(account)
    if type(account) ~= "string" or account == "" then
        return false
    end
    if account:find("[%z%c]") or utf8.len(account) == nil then
        return false
    end
    return true
end

---@param verifier string|function
---@return fun(token: string, cfg: game.AuthConfig, now_fn?: fun(): integer): boolean, string
local function resolve_verifier(verifier)
    if type(verifier) == "function" then
        return verifier
    end
    assert(type(verifier) == "string" and verifier ~= "", "auth.verifier 必须是函数或非空模块名")
    local mod = require(verifier)
    if type(mod) == "function" then
        return mod
    end
    if type(mod) == "table" and type(mod.verify) == "function" then
        return mod.verify
    end
    error("auth.verifier 模块必须导出函数或 verify 方法: " .. verifier)
end

---签发 HMAC-SHA256 登录票据：`account:expire:hex_sig`。
---@param account string
---@param expire integer
---@param secret string
---@return string
function Auth.sign_hmac(account, expire, secret)
    assert(is_safe_account(account), "account 必须是不含控制字符的合法 UTF-8 非空字符串")
    assert(not account:find("[:%s]"), "account 不能包含冒号或空白字符")
    assert(
        type(expire) == "number" and math.type(expire) == "integer" and expire >= 0,
        "expire 必须是非负整数"
    )
    assert(type(secret) == "string" and secret ~= "", "secret 必须是非空字符串")

    local payload = account .. ":" .. tostring(expire)
    local sig = crypto.hmac_sha256_hex(secret, payload)
    return payload .. ":" .. sig
end

---校验登录票据；成功返回 `true, account`，失败返回 `false, err_reason`。
---票据过期与 TTL 校验始终采用真实墙钟 `os.time()`，不受测试服逻辑时钟偏移或单调时钟漂移影响。
---@param token string
---@param auth_cfg game.AuthConfig?
---@param now_fn (fun(): integer)?
---@return boolean ok
---@return string account_or_err
function Auth.verify(token, auth_cfg, now_fn)
    if type(token) ~= "string" or token == "" then
        return false, "empty_token"
    end

    local cfg = auth_cfg
    if cfg == nil then
        local loaded = require("etc.cfg")
        cfg = loaded and loaded.auth or nil
    end
    if type(cfg) ~= "table" then
        return false, "missing_auth_config"
    end

    if cfg.verifier ~= nil then
        local ok_res, fn_or_err = pcall(resolve_verifier, cfg.verifier)
        if not ok_res then
            return false, "verifier_error"
        end
        local ok_call, ok, account_or_err = pcall(fn_or_err, token, cfg, now_fn)
        if not ok_call then
            return false, "verifier_error"
        end
        if not ok then
            return false, type(account_or_err) == "string" and account_or_err or "verifier_rejected"
        end
        if not is_safe_account(account_or_err) then
            return false, "invalid_verifier_account"
        end
        return true, account_or_err
    end

    if cfg.mode == "dev" then
        local account = token:match("^%s*(.-)%s*$")
        if not is_safe_account(account) or account:find(":", 1, true) then
            return false, "invalid_dev_token"
        end
        return true, account
    end

    if cfg.mode == "hmac" then
        if type(cfg.secret) ~= "string" or cfg.secret == "" then
            return false, "missing_auth_secret"
        end
        local account, expire_str, sig = token:match("^([^:]+):(%d+):([0-9a-fA-F]+)$")
        if
            not account
            or not expire_str
            or not sig
            or #sig ~= 64
            or account:find("[%s]")
            or not is_safe_account(account)
        then
            return false, "invalid_token_format"
        end
        local expire = math.tointeger(expire_str)
        if not expire then
            return false, "invalid_token_format"
        end
        -- 先常数时间验签再校验时间窗，防止未鉴权请求借错误原因探测服务端时钟。
        local expected = crypto.hmac_sha256_hex(cfg.secret, account .. ":" .. expire_str)
        if not crypto.equals(string.lower(sig), expected) then
            return false, "invalid_signature"
        end
        local now = now_fn and now_fn() or os.time()
        if expire < now then
            return false, "token_expired"
        end
        local max_ttl = cfg.token_ttl_sec
        if type(max_ttl) == "number" and max_ttl > 0 and expire > now + max_ttl + TTL_CLOCK_SKEW_SEC then
            return false, "token_ttl_exceeded"
        end
        return true, account
    end

    return false, "unsupported_auth_mode"
end

return Auth
