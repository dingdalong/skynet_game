local skynet = require("skynet")
local class = require("class")
local cjson = require("cjson.safe")
local log = require("log")
local Metrics = require("helper.metrics")
local game_config = require("game.config")

local DEFAULT_MAX_CONCURRENCY = 32
local DEFAULT_MAX_WAITERS = 64
local DEFAULT_QUEUE_TIMEOUT_SEC = 2
local DEFAULT_TIMEOUT_SEC = 5
local DEFAULT_MAX_RESPONSE_BYTES = 1024 * 1024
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
---@field queue_timeout_sec number? 排队等待许可超时秒数（默认取 `min(queue_timeout_sec, timeout_sec)`）
---@field max_response_bytes integer? 单次请求响应体字节上限（不可超过服务级上限）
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
---@field max_concurrency integer?
---@field max_waiters integer? 满并发时允许排队的最大请求数（`0` 表示直接快速失败，默认 `64`）
---@field queue_timeout_sec number? 排队等待并发许可的超时秒数（默认 `2`）
---@field default_timeout_sec number?
---@field max_response_bytes integer? 响应体字节上限（默认 1 MiB）
---@field egress_proxy_url string? 本机 Sidecar 出口代理基址（如 `"http://127.0.0.1:18080"`），用于所有公网 HTTPS/域名请求（规避 SB-005）
---@field allow_unsafe_direct boolean? 仅限开发/测试显式放开直连（默认 `false`）

---@class game_sdk.HttpClientDeps
---@field httpc table? 替换 `http.httpc`（单测用）
---@field cfg table?
---@field sleep_fn (fun(ticks: integer))?
---@field timeout_fn (fun(ticks: integer, fn: fun()))?

---@class game_sdk.HttpClientWaiter
---@field co thread
---@field state "waiting"|"granted"|"timed_out"|"closing"

---@class game_sdk.HttpClientService
---@field new fun(self: game_sdk.HttpClientService): game_sdk.HttpClientService
---@field max_concurrency integer
---@field max_waiters integer
---@field queue_timeout_sec number
---@field default_timeout_sec number
---@field max_response_bytes integer
---@field egress_proxy_url string?
---@field allow_unsafe_direct boolean
---@field closing boolean
---@field inflight integer
---@field waiters game_sdk.HttpClientWaiter[]
---@field requests_total integer
---@field errors_total integer
---@field _deps game_sdk.HttpClientDeps
local HttpClient = class()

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
    self.max_waiters = DEFAULT_MAX_WAITERS
    self.queue_timeout_sec = DEFAULT_QUEUE_TIMEOUT_SEC
    self.default_timeout_sec = DEFAULT_TIMEOUT_SEC
    self.max_response_bytes = DEFAULT_MAX_RESPONSE_BYTES
    self.egress_proxy_url = nil
    self.allow_unsafe_direct = false
    self.closing = false
    self.inflight = 0
    self.waiters = {}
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
    self.max_waiters = hc_cfg.max_waiters ~= nil and hc_cfg.max_waiters or DEFAULT_MAX_WAITERS
    self.queue_timeout_sec = hc_cfg.queue_timeout_sec ~= nil and hc_cfg.queue_timeout_sec or DEFAULT_QUEUE_TIMEOUT_SEC
    self.default_timeout_sec = hc_cfg.default_timeout_sec ~= nil and hc_cfg.default_timeout_sec or DEFAULT_TIMEOUT_SEC
    self.max_response_bytes = hc_cfg.max_response_bytes ~= nil and hc_cfg.max_response_bytes or
    DEFAULT_MAX_RESPONSE_BYTES
    self.egress_proxy_url = hc_cfg.egress_proxy_url
    self.allow_unsafe_direct = hc_cfg.allow_unsafe_direct == true

    assert(
        type(self.max_concurrency) == "number" and math.type(self.max_concurrency) == "integer" and
        self.max_concurrency >= 1,
        "http_client.max_concurrency 必须是正整数"
    )
    assert(
        type(self.max_waiters) == "number" and math.type(self.max_waiters) == "integer" and
        self.max_waiters >= 0,
        "http_client.max_waiters 必须是非负整数"
    )
    assert(is_positive_finite(self.queue_timeout_sec), "http_client.queue_timeout_sec 必须是有限正数")
    assert(is_positive_finite(self.default_timeout_sec), "http_client.default_timeout_sec 必须是有限正数")
    assert(
        type(self.max_response_bytes) == "number" and math.type(self.max_response_bytes) == "integer" and
        self.max_response_bytes >= 1,
        "http_client.max_response_bytes 必须是正整数"
    )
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
        "出站 HTTP 服务已就绪 max_concurrency=%d max_waiters=%d max_response_bytes=%d proxy=%s",
        self.max_concurrency,
        self.max_waiters,
        self.max_response_bytes,
        tostring(self.egress_proxy_url or "none")
    )
end

---@return table
function HttpClient:_httpc()
    return self._deps.httpc or require("http.httpc")
end

---@param target game_sdk.HttpClientWaiter
function HttpClient:_remove_waiter(target)
    for i = 1, #self.waiters do
        if self.waiters[i] == target then
            table.remove(self.waiters, i)
            return
        end
    end
end

---@param wait_timeout_sec number
---@return table? guard
---@return string? err
function HttpClient:_acquire_permit(wait_timeout_sec)
    if self.closing then
        return nil, "http_client_closing"
    end
    if self.inflight < self.max_concurrency then
        self.inflight = self.inflight + 1
        return setmetatable({ owner = self }, PERMIT_GUARD_MT), nil
    end
    if #self.waiters >= self.max_waiters then
        return nil, "http_client_overloaded"
    end

    local co = coroutine.running()
    ---@type game_sdk.HttpClientWaiter
    local waiter = { co = co, state = "waiting" }
    self.waiters[#self.waiters + 1] = waiter

    local timeout_fn = self._deps.timeout_fn or skynet.timeout
    if is_positive_finite(wait_timeout_sec) and type(timeout_fn) == "function" then
        local ticks = math.max(1, math.floor(wait_timeout_sec * 100 + 0.5))
        timeout_fn(ticks, function()
            if waiter.state == "waiting" then
                waiter.state = "timed_out"
                self:_remove_waiter(waiter)
                skynet.wakeup(co)
            end
        end)
    end

    skynet.wait(co)
    if waiter.state == "granted" then
        if self.closing then
            self:_release_permit()
            return nil, "http_client_closing"
        end
        return setmetatable({ owner = self }, PERMIT_GUARD_MT), nil
    end
    if self.closing or waiter.state == "closing" then
        return nil, "http_client_closing"
    end
    return nil, "http_client_queue_timeout"
end

function HttpClient:_release_permit()
    if not self.closing then
        while #self.waiters > 0 do
            local next_waiter = table.remove(self.waiters, 1)
            if next_waiter.state == "waiting" then
                next_waiter.state = "granted"
                skynet.wakeup(next_waiter.co)
                return
            end
        end
    end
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
---@param max_response_bytes integer
---@return boolean ok
---@return integer? status
---@return string? resp_body
---@return table? resp_headers
---@return string? err
function HttpClient:_do_once(method, target_host, target_uri, headers, body, timeout_sec, max_response_bytes)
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
    local raw_cl = resp_headers["content-length"]
    local declared_len = type(raw_cl) == "string" and math.tointeger(raw_cl:gsub("^%s*(.-)%s*$", "%1")) or nil
    if (declared_len and declared_len > max_response_bytes) or (type(resp_body) == "string" and #resp_body > max_response_bytes) then
        return false, num_status, nil, resp_headers, "response_too_large"
    end
    return true, num_status, resp_body, resp_headers, nil
end

---发送一次受并发上限、有界排队、超时、响应体大小限制、SB-005 路由约束与幂等重试保护的出站 HTTP 请求。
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
    local req_queue_timeout = is_positive_finite(req.queue_timeout_sec) and req.queue_timeout_sec or
    self.queue_timeout_sec
    local wait_timeout_sec = math.min(req_queue_timeout, timeout_sec)
    local max_response_bytes = self.max_response_bytes
    if
        type(req.max_response_bytes) == "number"
        and math.type(req.max_response_bytes) == "integer"
        and req.max_response_bytes >= 1
    then
        max_response_bytes = math.min(req.max_response_bytes, self.max_response_bytes)
    end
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
    local _permit <close>, permit_err = self:_acquire_permit(wait_timeout_sec)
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
            timeout_sec,
            max_response_bytes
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
        waiters = #self.waiters,
        max_concurrency = self.max_concurrency,
        max_waiters = self.max_waiters,
        max_response_bytes = self.max_response_bytes,
        requests_total = self.requests_total,
        errors_total = self.errors_total,
        egress_proxy_url = self.egress_proxy_url,
    }
end

---@return boolean
function HttpClient:close()
    self.closing = true
    local waiters = self.waiters
    if #waiters > 0 then
        self.waiters = {}
        for i = 1, #waiters do
            local waiter = waiters[i]
            if waiter.state == "waiting" then
                waiter.state = "closing"
                skynet.wakeup(waiter.co)
            end
        end
    end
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
