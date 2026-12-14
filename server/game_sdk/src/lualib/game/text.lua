local base_error = require("base_error")
local cjson = require("cjson.safe")
local lutf8 = require("lua-utf8")
local alert = require("game.alert")

local DEFAULT_HTTP_CLIENT_ADDR = ".http_client"
local DEFAULT_CENSOR_TIMEOUT_SEC = 3
local DEFAULT_CENSOR_RPC_TICKS = 400

---@class game.TextValidateOptions
---@field min_width integer? 最小显示宽度（默认 `1`，汉字计 2、ASCII 计 1）
---@field max_width integer? 最大显示宽度（默认 `16`）
---@field min_len integer? 最小字符数
---@field max_len integer? 最大字符数
---@field charset ("any"|"name"|"ascii_alnum")? 字符集约束（默认 `"any"`）

---@class game.TextCensorOptions
---@field url string 外部敏感词审核 HTTP 接口 URL
---@field timeout_sec number? 外部审核超时秒数（默认 `3`）
---@field rpc_timeout_ticks integer? 调用 `.http_client` 的 RPC 超时 tick（默认 `400`）
---@field fail_policy ("open"|"closed")? 外部接口超时或异常时的降级策略（默认 `"open"` 放行并告警）
---@field scene string? 业务场景（如 `"nickname"` / `"chat"` / `"signature"`）
---@field player_id string? 透传给风控系统的玩家 ID
---@field http_client_addr any? 默认 `".http_client"`
---@field rpc table? 可选 RPC 依赖注入
---@field parse_response (fun(resp: table): boolean, string?)? 自定义响应解析
---@field headers table<string, string>? 附加请求头（如鉴权 token）

---@class game.Text
local Text = {}

---判断单个 Unicode 码点是否为禁止的控制字符、零宽字符或 BiDi 双向排版控制符。
---@param cp integer
---@return boolean
local function is_forbidden_codepoint(cp)
    -- ASCII 控制符与 DEL
    if cp <= 0x1F or cp == 0x7F then
        return true
    end
    -- C1 控制符与软连字符
    if (cp >= 0x80 and cp <= 0x9F) or cp == 0x00AD then
        return true
    end
    -- 零宽字符、BOM、Word Joiner 与阿拉伯文方向标记
    if
        (cp >= 0x200B and cp <= 0x200F)
        or cp == 0x2060
        or cp == 0xFEFF
        or cp == 0x061C
    then
        return true
    end
    -- Unicode 行/段分隔符与 BiDi 嵌入/覆写/隔离控制符（防界面文字伪装/视觉欺骗）
    if cp == 0x2028 or cp == 0x2029 or (cp >= 0x202A and cp <= 0x202E) or (cp >= 0x2066 and cp <= 0x2069) then
        return true
    end
    return false
end

---@param cp integer
---@return boolean
local function is_ascii_alnum(cp)
    return (cp >= 0x30 and cp <= 0x39)
        or (cp >= 0x41 and cp <= 0x5A)
        or (cp >= 0x61 and cp <= 0x7A)
end

---@param cp integer
---@return boolean
local function is_allowed_name_codepoint(cp)
    if is_ascii_alnum(cp) or cp == 0x5F or cp == 0x2D then -- _ -
        return true
    end
    -- 中日韩统一表意文字及扩展 A、日文假名、韩文音节、常见拉丁扩展字母
    if
        (cp >= 0x4E00 and cp <= 0x9FFF)
        or (cp >= 0x3400 and cp <= 0x4DBF)
        or (cp >= 0x3040 and cp <= 0x30FF)
        or (cp >= 0xAC00 and cp <= 0xD7AF)
        or (cp >= 0x00C0 and cp <= 0x024F)
    then
        return true
    end
    return false
end

---使用 `lua-utf8` 对输入文本做基础合规校验：UTF-8 合法性、禁零宽/BiDi/控制符、显示宽度、字符数与字符集。
---@param raw any
---@param opts game.TextValidateOptions?
---@return boolean ok
---@return string? err
function Text.validate(raw, opts)
    if type(raw) ~= "string" then
        return false, "not_string"
    end
    if not lutf8.isvalid(raw) then
        return false, "invalid_utf8"
    end

    local o = type(opts) == "table" and opts or {}
    local min_width = o.min_width ~= nil and o.min_width or 1
    local max_width = o.max_width ~= nil and o.max_width or 16
    local charset = o.charset or "any"

    if charset == "name" then
        if raw:match("^%s") or raw:match("%s$") then
            return false, "leading_or_trailing_space"
        end
    end

    local char_count = 0
    for _, cp in lutf8.codes(raw) do
        char_count = char_count + 1
        if is_forbidden_codepoint(cp) or lutf8.width(lutf8.char(cp)) < 0 then
            return false, "forbidden_control_char"
        end
        if charset == "ascii_alnum" and not is_ascii_alnum(cp) then
            return false, "invalid_charset"
        elseif charset == "name" and not is_allowed_name_codepoint(cp) then
            return false, "invalid_charset"
        end
    end

    if o.min_len ~= nil and char_count < o.min_len then
        return false, "too_short"
    end
    if o.max_len ~= nil and char_count > o.max_len then
        return false, "too_long"
    end

    local width = lutf8.width(raw)
    if min_width ~= nil and width < min_width then
        return false, "width_too_small"
    end
    if max_width ~= nil and width > max_width then
        return false, "width_too_large"
    end

    return true, nil
end

---按显示宽度安全截断 UTF-8 文本（绝不劈断多字节字符）。
---@param raw string
---@param max_width integer
---@return string
function Text.truncate_width(raw, max_width)
    assert(type(raw) == "string" and lutf8.isvalid(raw), "raw 必须是合法 UTF-8 字符串")
    assert(type(max_width) == "number" and math.type(max_width) == "integer" and max_width >= 0, "max_width 必须是非负整数")
    local parts = {}
    local used = 0
    for _, cp in lutf8.codes(raw) do
        local ch = lutf8.char(cp)
        local w = lutf8.width(ch)
        if w < 0 then
            w = 0
        end
        if used + w > max_width then
            break
        end
        used = used + w
        parts[#parts + 1] = ch
    end
    return table.concat(parts)
end

---计算文本显示宽度（委托 `lua-utf8`）。
---@param raw string
---@return integer
function Text.display_width(raw)
    assert(type(raw) == "string" and lutf8.isvalid(raw), "raw 必须是合法 UTF-8 字符串")
    return lutf8.width(raw)
end

---大小写折叠归一化（便于不区分大小写的展示比对）。
---@param raw string
---@return string
function Text.fold(raw)
    assert(type(raw) == "string" and lutf8.isvalid(raw), "raw 必须是合法 UTF-8 字符串")
    return lutf8.fold(raw)
end

---@param resp table
---@return boolean? allowed 返回 `nil` 表示响应格式异常（按服务不可用处理）
---@return string? reason
local function default_parse_censor(resp)
    if type(resp) ~= "table" or not resp.ok or resp.status ~= 200 then
        return nil, "http_error"
    end
    local decoded = cjson.decode(resp.body or "")
    if type(decoded) ~= "table" or type(decoded.allowed) ~= "boolean" then
        return nil, "invalid_censor_payload"
    end
    if decoded.allowed then
        return true, nil
    end
    return false, tostring(decoded.reason or "sensitive_content")
end

---通过独立 `.http_client` 服务调用外部风控敏感词审核接口（**严禁在玩家 `keyed_queue` 内调用**）。
---当外部审核接口超时、不可用或返回畸形响应体时，按 `opts.fail_policy`（`"open"` 或 `"closed"`）降级并向 `.alert` 上报去重告警。
---@param text string
---@param opts game.TextCensorOptions
---@return boolean allowed
---@return string? reason
function Text.check_censor(text, opts)
    assert(type(text) == "string", "text 必须是字符串")
    assert(type(opts) == "table" and type(opts.url) == "string" and opts.url ~= "", "censor 缺少 opts.url")

    local fail_policy = opts.fail_policy or "open"
    assert(fail_policy == "open" or fail_policy == "closed", "fail_policy 必须是 open 或 closed")

    local addr = opts.http_client_addr or DEFAULT_HTTP_CLIENT_ADDR
    local rpc = opts.rpc or require("network.rpc")
    local timeout_sec = opts.timeout_sec or DEFAULT_CENSOR_TIMEOUT_SEC
    local rpc_ticks = opts.rpc_timeout_ticks or DEFAULT_CENSOR_RPC_TICKS

    local payload = {
        text = text,
        scene = opts.scene or "general",
        player_id = opts.player_id,
    }
    local req_opts = {
        timeout_sec = timeout_sec,
        idempotent = true,
        max_retries = 1,
        headers = opts.headers,
    }

    local function degrade_unavailable(action, err_reason)
        alert.emit("text_censor", action, err_reason, {
            scene = payload.scene,
            fail_policy = fail_policy,
        })
        if fail_policy == "open" then
            return true, "degraded_open"
        end
        return false, "censor_unavailable"
    end

    local code, resp
    if type(rpc.call_timeout) == "function" then
        code, resp = rpc.call_timeout(addr, rpc_ticks, "post_json", opts.url, payload, req_opts)
    else
        code, resp = rpc.call(addr, "post_json", opts.url, payload, req_opts)
    end

    local parse_fn = opts.parse_response or default_parse_censor
    if code ~= base_error.succ or type(resp) ~= "table" or not resp.ok or resp.status ~= 200 then
        local err_reason = code ~= base_error.succ and ("rpc_code=" .. tostring(code))
            or tostring((type(resp) == "table" and (resp.error or resp.status)) or "censor_failed")
        return degrade_unavailable("degraded", err_reason)
    end

    local ok_parse, allowed, reason = pcall(parse_fn, resp)
    if not ok_parse then
        return degrade_unavailable("parse_error", tostring(allowed))
    end
    if type(allowed) ~= "boolean" then
        return degrade_unavailable("parse_error", tostring(reason or "invalid_censor_payload"))
    end
    return allowed, reason
end

return Text
