local crypto = require("helper.crypto")
local clock = require("game.clock")

---@class game.Auth
local Auth = {}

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
    assert(type(account) == "string" and account ~= "", "account 必须是非空字符串")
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
        local fn = resolve_verifier(cfg.verifier)
        local ok, account_or_err = fn(token, cfg, now_fn)
        if not ok then
            return false, type(account_or_err) == "string" and account_or_err or "verifier_rejected"
        end
        if type(account_or_err) ~= "string" or account_or_err == "" then
            return false, "invalid_verifier_account"
        end
        return true, account_or_err
    end

    if cfg.mode == "dev" then
        local account = token:match("^%s*(.-)%s*$")
        if account == "" or account:find("[:\r\n]") then
            return false, "invalid_dev_token"
        end
        return true, account
    end

    if cfg.mode == "hmac" then
        if type(cfg.secret) ~= "string" or cfg.secret == "" then
            return false, "missing_auth_secret"
        end
        local account, expire_str, sig = token:match("^([^:]+):(%d+):([0-9a-fA-F]+)$")
        if not account or not expire_str or not sig or #sig ~= 64 or account:find("[%s]") then
            return false, "invalid_token_format"
        end
        local expire = math.tointeger(expire_str)
        if not expire then
            return false, "invalid_token_format"
        end
        local now = now_fn and now_fn() or clock.now()
        if expire < now then
            return false, "token_expired"
        end
        local expected = crypto.hmac_sha256_hex(cfg.secret, account .. ":" .. expire_str)
        if not crypto.equals(string.lower(sig), expected) then
            return false, "invalid_signature"
        end
        return true, account
    end

    return false, "unsupported_auth_mode"
end

return Auth
