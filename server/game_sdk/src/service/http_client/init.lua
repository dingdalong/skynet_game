local skynet = require("skynet")
local class = require("class")
local cjson = require("cjson.safe")
local log = require("log")
local Metrics = require("helper.metrics")
local game_config = require("game.config")

local DEFAULT_MAX_CONCURRENCY = 32
local DEFAULT_TIMEOUT_SEC = 5
local MAX_RESPONSE_BYTES = 1024 * 1024
local DEFAULT_MAX_RETRIES = 2
local RETRY_BACKOFF_TICKS = 10

local IDEMPOTENT_METHODS = {
    GET = true,
    HEAD = true,
    OPTIONS = true,
}

---@class game_sdk.HttpClientRequest
---@field method string? HTTP 方法（默认 `"GET"`）
---@field url string 目标完整 URL（`http://...` 或 `https://...`）
---@field headers table<string, string>? 可选请求头
---@field body string? 请求体原文
---@field timeout_sec number? 单次请求超时秒数（默认 `5`）
---@field idempotent boolean? 是否幂等允许重试（GET/HEAD 默认 `true`，POST 等默认 `false`）
---@field max_retries integer? 失败重试次数（仅当 `idempotent == true` 生效，上限 `2`）

---@class game_sdk.HttpClientResponse
---@field ok boolean 是否拿到 HTTP 响应（不代表 2xx，由 `status` 判定）
---@field status integer? HTTP 状态码
---@field body string? 响应体
---@field headers table<string, string>? 响应头
---@field error string? 错误原因
---@field via_proxy boolean? 是否经 Sidecar 出口代理发出

---@class game_sdk.HttpClientConfig
---@field max_concurrency integer? 最大在途并发数（默认 `32`，满并发立即快速失败 `http_client_overloaded`）
---@field default_timeout_sec number?
---@field egress_proxy_url string? 本机 Sidecar 出口代理基址（如 `"http://127.0.0.1:18080"`），用于所有公网 HTTPS/域名请求（规避 SB-005）
---@field allow_unsafe_direct boolean? 仅限开发/测试显式放开直连（默认 `false`）

---@class game_sdk.HttpClientDeps
---@field httpc table? 替换 `http.httpc`（单测用）
---@field cfg table?
---@field sleep_fn (fun(ticks: integer))?

---@class game_sdk.HttpClientService
---@field new fun(self: game_sdk.HttpClientService): game_sdk.HttpClientService
---@field max_concurrency integer
---@field default_timeout_sec number
---@field egress_proxy_url string?
---@field allow_unsafe_direct boolean
---@field closing boolean
---@field inflight integer
---@field requests_total integer
---@field errors_total integer
---@field _deps game_sdk.HttpClientDeps
local HttpClient = class()

HttpClient.MAX_RESPONSE_BYTES = MAX_RESPONSE_BYTES

HttpClient.commands = {
    request = true,
    get = true,
    post_json = true,
    stats = true,
}

local PERMIT_GUARD_MT = {
    __close = function(guard)
        guard.owner:_release_permit()
    end,
}

---@param host string
---@return boolean
local function is_private_or_loopback_ip(host)
    return game_config.is_private_or_loopback_ip(host)
end

---@param value any
---@return boolean
local function is_positive_finite(value)
    return type(value) == "number" and value == value and value > 0 and value < math.huge
end

---@param headers table<string, string>
---@param lower_name string
---@return boolean
local function has_header_ci(headers, lower_name)
    for key in pairs(headers) do
        if type(key) == "string" and key:lower() == lower_name then
            return true
        end
    end
    return false
end

---@param headers table<string, string>
---@param lower_name string
local function remove_header_ci(headers, lower_name)
    for key in pairs(headers) do
        if type(key) == "string" and key:lower() == lower_name then
            headers[key] = nil
        end
    end
end

---@param status integer?
---@return boolean
local function is_retryable_status(status)
    return status == nil or status == 429 or (status >= 500 and status <= 599)
end

function HttpClient:ctor()
    self.max_concurrency = DEFAULT_MAX_CONCURRENCY
    self.default_timeout_sec = DEFAULT_TIMEOUT_SEC
    self.egress_proxy_url = nil
    self.allow_unsafe_direct = false
    self.closing = false
    self.inflight = 0
    self.requests_total = 0
    self.errors_total = 0
    self._deps = {}
end

---@param params { deps: game_sdk.HttpClientDeps?, config: game_sdk.HttpClientConfig? }?
function HttpClient:init(params)
    self._deps = type(params) == "table" and type(params.deps) == "table" and params.deps or {}
    local cfg_root = self._deps.cfg
    if cfg_root == nil then
        local ok_cfg, loaded = pcall(require, "etc.cfg")
        if ok_cfg and type(loaded) == "table" then
            cfg_root = loaded
        end
    end
    local hc_cfg = (type(params) == "table" and type(params.config) == "table" and params.config)
        or (type(cfg_root) == "table" and type(cfg_root.http_client) == "table" and cfg_root.http_client)
        or {}

    self.max_concurrency = hc_cfg.max_concurrency ~= nil and hc_cfg.max_concurrency or DEFAULT_MAX_CONCURRENCY
    self.default_timeout_sec = hc_cfg.default_timeout_sec ~= nil and hc_cfg.default_timeout_sec or DEFAULT_TIMEOUT_SEC
    self.egress_proxy_url = hc_cfg.egress_proxy_url
    self.allow_unsafe_direct = hc_cfg.allow_unsafe_direct == true

    assert(
        type(self.max_concurrency) == "number" and math.type(self.max_concurrency) == "integer" and
        self.max_concurrency >= 1,
        "http_client.max_concurrency 必须是正整数"
    )
    assert(is_positive_finite(self.default_timeout_sec), "http_client.default_timeout_sec 必须是有限正数")
    if self.egress_proxy_url ~= nil then
        assert(
            game_config.is_safe_egress_proxy_url(self.egress_proxy_url),
            "http_client.egress_proxy_url 必须是内网/回环 IP HTTP 地址（禁止域名如 localhost，示例 http://127.0.0.1:18080）"
        )
    end
    if
        self.allow_unsafe_direct
        and type(cfg_root) == "table"
        and type(cfg_root.runtime) == "table"
        and cfg_root.runtime.env == "prod"
    then
        error("生产环境禁止开启 http_client.allow_unsafe_direct")
    end
    log.info(
        "http_client",
        "init",
        "出站 HTTP 服务已就绪 max_concurrency=%d proxy=%s",
        self.max_concurrency,
        tostring(self.egress_proxy_url or "none")
    )
end

---@return table
function HttpClient:_httpc()
    return self._deps.httpc or require("http.httpc")
end

---@return table? guard
---@return string? err
function HttpClient:_acquire_permit()
    if self.closing then
        return nil, "http_client_closing"
    end
    if self.inflight >= self.max_concurrency then
        return nil, "http_client_overloaded"
    end
    self.inflight = self.inflight + 1
    return setmetatable({ owner = self }, PERMIT_GUARD_MT), nil
end

function HttpClient:_release_permit()
    if self.inflight > 0 then
        self.inflight = self.inflight - 1
    end
end

---根据 SB-005 规则解析目标路由：内网 IP HTTP 可直连；公网域名或 HTTPS 强制走本机 Sidecar 出口代理。
---@param url string
---@param headers table<string, string>?
---@return boolean ok
---@return string? target_host
---@return string? target_uri
---@return table<string, string>? final_headers
---@return boolean via_proxy
---@return string? err
function HttpClient:_resolve_route(url, headers)
    local scheme, host_port, host_only, path = game_config.parse_http_url(url)
    if not scheme or not host_port or not host_only or not path then
        return false, nil, nil, nil, false, "invalid_url"
    end

    local final_headers = {}
    if type(headers) == "table" then
        for k, v in pairs(headers) do
            if type(k) ~= "string" or k == "" or k:find("[%z\1-\31\127: \t]") then
                return false, nil, nil, nil, false, "invalid_headers"
            end
            local str_v = tostring(v)
            if str_v:find("[\r\n%z]") then
                return false, nil, nil, nil, false, "invalid_headers"
            end
            final_headers[k] = str_v
        end
    end

    local is_safe_direct = (scheme == "http" and is_private_or_loopback_ip(host_only))
    if is_safe_direct then
        return true, "http://" .. host_port, path, final_headers, false, nil
    end

    -- 公网域名或 HTTPS：走本机 Sidecar 出口代理，彻底规避 ltls.c 不校证书与网络线程同步 DNS 阻塞 (SB-005)。
    if type(self.egress_proxy_url) == "string" and self.egress_proxy_url ~= "" then
        local _, proxy_host_port, _, proxy_path = game_config.parse_http_url(self.egress_proxy_url)
        remove_header_ci(final_headers, "x-target-url")
        final_headers["x-target-url"] = url
        return true, "http://" .. assert(proxy_host_port), proxy_path or "/", final_headers, true, nil
    end

    if self.allow_unsafe_direct then
        return true, scheme .. "://" .. host_port, path, final_headers, false, nil
    end

    return false, nil, nil, nil, false, "egress_proxy_required_for_https_or_domain"
end

---@param method string
---@param target_host string
---@param target_uri string
---@param headers table<string, string>
---@param body string?
---@param timeout_sec number
---@return boolean ok
---@return integer? status
---@return string? resp_body
---@return table? resp_headers
---@return string? err
function HttpClient:_do_once(method, target_host, target_uri, headers, body, timeout_sec)
    local httpc = self:_httpc()
    local resp_headers = {}
    local ticks = math.max(1, math.floor(timeout_sec * 100 + 0.5))
    -- httpc.request 在首次让出前同步读取 httpc.timeout；并发场景禁止让出后回写旧值导致互相污染。
    httpc.timeout = ticks
    local ok, status, resp_body = pcall(httpc.request, method, target_host, target_uri, resp_headers, headers, body)
    if not ok then
        return false, nil, nil, nil, tostring(status)
    end
    local num_status = tonumber(status)
    -- 读取完成后的大小守卫：仅防止异常大响应体继续经 RPC 传递与 JSON 解析，不限制底层 httpc 接收过程的内存占用。
    local raw_cl = resp_headers["content-length"]
    local declared_len = type(raw_cl) == "string" and math.tointeger(raw_cl:gsub("^%s*(.-)%s*$", "%1")) or nil
    if (declared_len and declared_len > MAX_RESPONSE_BYTES) or (type(resp_body) == "string" and #resp_body > MAX_RESPONSE_BYTES) then
        return false, num_status, nil, resp_headers, "response_too_large"
    end
    return true, num_status, resp_body, resp_headers, nil
end

---发送一次受并发上限（满载快速失败）、超时、读后响应大小检查、SB-005 路由约束与幂等重试保护的出站 HTTP 请求。
---@param _ base.CommandContext?
---@param req game_sdk.HttpClientRequest
---@return game_sdk.HttpClientResponse
function HttpClient:request(_, req)
    if self.closing then
        self.errors_total = self.errors_total + 1
        return { ok = false, error = "http_client_closing" }
    end
    if type(req) ~= "table" or type(req.url) ~= "string" or req.url == "" then
        self.errors_total = self.errors_total + 1
        return { ok = false, error = "invalid_request" }
    end

    local method = string.upper(type(req.method) == "string" and req.method ~= "" and req.method or "GET")
    local timeout_sec = is_positive_finite(req.timeout_sec) and req.timeout_sec or self.default_timeout_sec
    local is_idempotent = req.idempotent
    if is_idempotent == nil then
        is_idempotent = IDEMPOTENT_METHODS[method] == true
    end
    local max_retries = 0
    if is_idempotent and type(req.max_retries) == "number" and math.type(req.max_retries) == "integer" then
        max_retries = math.min(math.max(0, req.max_retries), DEFAULT_MAX_RETRIES)
    end

    local route_ok, target_host, target_uri, final_headers, via_proxy, route_err =
        self:_resolve_route(req.url, req.headers)
    if not route_ok then
        self.errors_total = self.errors_total + 1
        return { ok = false, error = route_err, via_proxy = false }
    end

    self.requests_total = self.requests_total + 1
    local _permit <close>, permit_err = self:_acquire_permit()
    if _permit == nil then
        self.errors_total = self.errors_total + 1
        return { ok = false, error = permit_err or "http_client_closing", via_proxy = via_proxy }
    end
    local _ = _permit

    local sleep_fn = self._deps.sleep_fn or skynet.sleep
    local last_status, last_body, last_headers, last_err = nil, nil, nil, nil

    for attempt = 0, max_retries do
        if self.closing then
            self.errors_total = self.errors_total + 1
            return { ok = false, error = "http_client_closing", via_proxy = via_proxy }
        end
        local ok, status, resp_body, resp_headers, err = self:_do_once(
            method,
            assert(target_host),
            assert(target_uri),
            assert(final_headers),
            req.body,
            timeout_sec
        )
        if err == "response_too_large" then
            self.errors_total = self.errors_total + 1
            return {
                ok = false,
                status = status,
                headers = resp_headers,
                error = "response_too_large",
                via_proxy = via_proxy,
            }
        end
        if ok and not is_retryable_status(status) then
            return {
                ok = true,
                status = status,
                body = resp_body or "",
                headers = resp_headers,
                via_proxy = via_proxy,
            }
        end
        last_status = status
        last_body = resp_body
        last_headers = resp_headers
        last_err = err or (status and ("http_status_" .. tostring(status))) or "request_failed"
        if attempt < max_retries and not self.closing and type(sleep_fn) == "function" then
            sleep_fn(RETRY_BACKOFF_TICKS * (attempt + 1))
        end
    end

    self.errors_total = self.errors_total + 1
    if last_status ~= nil then
        return {
            ok = true,
            status = last_status,
            body = last_body or "",
            headers = last_headers,
            error = last_err,
            via_proxy = via_proxy,
        }
    end
    return {
        ok = false,
        error = tostring(last_err or "request_failed"),
        via_proxy = via_proxy,
    }
end

---@param ctx base.CommandContext?
---@param url string
---@param opts table?
---@return game_sdk.HttpClientResponse
function HttpClient:get(ctx, url, opts)
    local req = type(opts) == "table" and table.deep_copy(opts) or {}
    req.method = "GET"
    req.url = url
    return self:request(ctx, req)
end

---@param ctx base.CommandContext?
---@param url string
---@param payload table
---@param opts table?
---@return game_sdk.HttpClientResponse
function HttpClient:post_json(ctx, url, payload, opts)
    local encoded, enc_err = cjson.encode(payload)
    if type(encoded) ~= "string" then
        self.errors_total = self.errors_total + 1
        return { ok = false, error = "encode_json_failed: " .. tostring(enc_err) }
    end
    local req = type(opts) == "table" and table.deep_copy(opts) or {}
    req.method = "POST"
    req.url = url
    req.body = encoded
    req.headers = type(req.headers) == "table" and req.headers or {}
    if not has_header_ci(req.headers, "content-type") then
        req.headers["content-type"] = "application/json"
    end
    return self:request(ctx, req)
end

---@param _ base.CommandContext?
---@return table
function HttpClient:stats(_)
    return {
        inflight = self.inflight,
        max_concurrency = self.max_concurrency,
        requests_total = self.requests_total,
        errors_total = self.errors_total,
        egress_proxy_url = self.egress_proxy_url,
    }
end

---@return boolean
function HttpClient:close()
    self.closing = true
    return true
end

---@param service_label string
---@return helper.MetricFamily[]
function HttpClient:metrics(service_label)
    local reg = Metrics:new({ service = service_label })
    reg:define("http_client_inflight", "gauge", "Current in-flight outbound HTTP requests")
    reg:define("http_client_requests_total", "counter", "Total outbound HTTP requests attempted")
    reg:define("http_client_errors_total", "counter", "Total outbound HTTP requests failed or errored")
    reg:set("http_client_inflight", nil, self.inflight)
    reg:inc("http_client_requests_total", nil, self.requests_total)
    reg:inc("http_client_errors_total", nil, self.errors_total)
    return reg:export()
end

return HttpClient
