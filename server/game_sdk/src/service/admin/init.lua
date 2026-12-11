local class = require("class")
local base_error = require("base_error")
local log = require("log")
local HttpRouter = require("helper.http_router")
local HttpServer = require("helper.http_server")
local Metrics = require("helper.metrics")
local SignedRequest = require("game.signed_request")
local game_error = require("game.error")

local PROMETHEUS_CONTENT_TYPE = "text/plain; version=0.0.4; charset=utf-8"
local DEFAULT_METRICS_CACHE_SEC = 1
local DEFAULT_METRICS_TIMEOUT_TICKS = 500
local DEFAULT_SIGNATURE_WINDOW_SEC = 60
local GM_RPC_TIMEOUT_TICKS = 1500

local ERROR_NAME_TO_HTTP_STATUS = {
    BAD_REQUEST = 400,
    UNAUTHORIZED = 401,
    FORBIDDEN = 403,
    NOT_FOUND = 404,
    SESSION_EXPIRED = 410,
    PAYLOAD_TOO_LARGE = 413,
    RATE_LIMITED = 429,
    INTERNAL_ERROR = 500,
    SERVER_BUSY = 503,
    BUSY = 409,
    BANNED = 403,
    MAINTENANCE = 503,
    NOT_ONLINE = 409,
}

local EXTRA_CODE_TO_HTTP_STATUS = {
    [1001] = 409, -- BUSY
    [1003] = 403, -- BANNED
    [1004] = 503, -- MAINTENANCE
    [1005] = 409, -- NOT_ONLINE
}

---@param res table
---@return integer
local function resolve_gm_error_status(res)
    local explicit = type(res.status) == "number" and math.tointeger(res.status) or nil
    if explicit ~= nil and explicit >= 100 and explicit <= 599 then
        return explicit
    end
    local code = type(res.code) == "number" and math.tointeger(res.code) or nil
    if code ~= nil then
        if game_error._state.attached then
            local mapped = ERROR_NAME_TO_HTTP_STATUS[game_error.name(code)]
            if mapped ~= nil then
                return mapped
            end
        end
        if code >= 400 and code <= 599 then
            return code
        end
        local extra = EXTRA_CODE_TO_HTTP_STATUS[code]
        if extra ~= nil then
            return extra
        end
    end
    if res.error == "unknown_command" then
        return 404
    end
    return 400
end

---@class game_sdk.MetricsFlight
---@field waiters thread[]
---@field ok boolean
---@field body string?
---@field err string?

---@class game_sdk.AdminDeps: helper.HttpServerDeps
---@field rpc table?
---@field cfg table?
---@field now_fn (fun(): number)? 单调秒时钟（用于 metrics 缓存 TTL）
---@field sign_now_fn (fun(): integer)? Unix 秒时钟（用于签名时间窗校验）
---@field http_server_class table?

---@class game_sdk.AdminInitParams
---@field gm_service string? 可选服级 GM 执行服务地址（例如 `".login"`）
---@field node_name string?
---@field deps game_sdk.AdminDeps?

---@class game_sdk.Admin
---@field new fun(self: game_sdk.Admin): game_sdk.Admin
---@field node_name string
---@field gm_service string?
---@field server helper.HttpServer?
---@field router helper.HttpRouter?
---@field verifier game.SignedRequest?
---@field metrics_cache_sec number
---@field metrics_timeout_ticks integer
---@field metrics_cache_body string?
---@field metrics_cache_expire number
---@field metrics_flight game_sdk.MetricsFlight?
---@field _deps game_sdk.AdminDeps?
local Admin = class()

Admin.commands = {}

function Admin:ctor()
    self.node_name = "node"
    self.gm_service = nil
    self.server = nil
    self.router = nil
    self.verifier = nil
    self.metrics_cache_sec = DEFAULT_METRICS_CACHE_SEC
    self.metrics_timeout_ticks = DEFAULT_METRICS_TIMEOUT_TICKS
    self.metrics_cache_body = nil
    self.metrics_cache_expire = 0
    self.metrics_flight = nil
    self._deps = nil
end

---@return table
function Admin:_skynet()
    return (self._deps and self._deps.skynet) or require("skynet")
end

---@return table
function Admin:_rpc()
    return (self._deps and self._deps.rpc) or require("network.rpc")
end

---@return number
function Admin:_monotonic_sec()
    if self._deps and self._deps.now_fn then
        return self._deps.now_fn()
    end
    return self:_skynet().now() / 100
end

---@return helper.HttpResponse
function Admin:_handle_healthz()
    return HttpServer.json_response(200, {
        ok = true,
        node = self.node_name,
    })
end

---@return helper.HttpResponse
function Admin:_handle_metrics()
    local now = self:_monotonic_sec()
    if self.metrics_cache_body ~= nil and self.metrics_cache_sec > 0 and now < self.metrics_cache_expire then
        return HttpServer.text_response(200, self.metrics_cache_body, PROMETHEUS_CONTENT_TYPE)
    end

    local skynet = self:_skynet()
    local inflight = self.metrics_flight
    if inflight ~= nil then
        local co = coroutine.running()
        inflight.waiters[#inflight.waiters + 1] = co
        skynet.wait(co)
        if inflight.ok and inflight.body ~= nil then
            return HttpServer.text_response(200, inflight.body, PROMETHEUS_CONTENT_TYPE)
        end
        return HttpServer.json_response(503, {
            ok = false,
            error = inflight.err or "metrics_unavailable",
        })
    end

    ---@type game_sdk.MetricsFlight
    local flight = {
        waiters = {},
        ok = false,
        body = nil,
        err = nil,
    }
    self.metrics_flight = flight

    local rpc = self:_rpc()
    local ok, err_or_reason, rendered = xpcall(function()
        local code, families = rpc.call_timeout(".main", self.metrics_timeout_ticks, "metrics", {
            timeout_ticks = self.metrics_timeout_ticks,
        })
        if code ~= base_error.succ then
            return code == base_error.timeout and "metrics_timeout" or "metrics_failed", nil
        end
        if type(families) ~= "table" then
            return "invalid_metrics_payload", nil
        end
        return nil, Metrics.render(families)
    end, debug.traceback)

    if ok and err_or_reason == nil and type(rendered) == "string" then
        flight.ok = true
        flight.body = rendered
        flight.err = nil
        self.metrics_cache_body = rendered
        self.metrics_cache_expire = self:_monotonic_sec() + self.metrics_cache_sec
    else
        if not ok then
            log.failure("admin", "metrics", err_or_reason)
        end
        flight.ok = false
        flight.body = nil
        flight.err = ok and tostring(err_or_reason) or "metrics_error"
    end

    self.metrics_flight = nil
    for index = 1, #flight.waiters do
        skynet.wakeup(flight.waiters[index])
    end

    if flight.ok and flight.body ~= nil then
        return HttpServer.text_response(200, flight.body, PROMETHEUS_CONTENT_TYPE)
    end
    return HttpServer.json_response(503, {
        ok = false,
        error = flight.err or "metrics_unavailable",
    })
end

---@param req helper.HttpRequest
---@return helper.HttpResponse
function Admin:_handle_gm(req)
    local ok, verify_err = assert(self.verifier):verify(req)
    if not ok then
        log.warn(
            "admin",
            "gm_auth",
            "GM 验签失败 path=%s remote=%s err=%s",
            tostring(req.path or req.raw_path or ""),
            tostring(req.remote_addr or ""),
            tostring(verify_err or "unauthorized")
        )
        return HttpServer.json_response(401, {
            ok = false,
            error = verify_err or "unauthorized",
        })
    end

    local args = {}
    if type(req.body) == "string" and req.body ~= "" then
        local decoded, decode_err = HttpServer.decode_json(req.body)
        local first_char = req.body:match("^%s*(.)")
        if decode_err ~= nil or type(decoded) ~= "table" or first_char ~= "{" then
            return HttpServer.json_response(400, {
                ok = false,
                error = decode_err or "invalid_json_object",
            })
        end
        args = decoded
    end

    local command = req.params and req.params.command or ""
    local rpc = self:_rpc()
    local rpc_code, res
    if type(rpc.call_timeout) == "function" then
        rpc_code, res = rpc.call_timeout(assert(self.gm_service), GM_RPC_TIMEOUT_TICKS, "gm_execute", command, args)
    else
        rpc_code, res = rpc.call(assert(self.gm_service), "gm_execute", command, args)
    end
    if rpc_code == base_error.timeout then
        return HttpServer.json_response(504, {
            ok = false,
            error = "gm_timeout",
        })
    end
    if rpc_code ~= base_error.succ then
        return HttpServer.json_response(502, {
            ok = false,
            error = "gm_rpc_failed",
        })
    end

    if type(res) == "table" then
        if res.ok == false then
            return HttpServer.json_response(resolve_gm_error_status(res), res)
        end
        if res.ok == true then
            return HttpServer.json_response(200, res)
        end
        return HttpServer.json_response(200, {
            ok = true,
            result = res,
        })
    end
    return HttpServer.json_response(200, {
        ok = true,
        result = res,
    })
end

---@param params game_sdk.AdminInitParams?
function Admin:init(params)
    local opts = type(params) == "table" and params or {}
    self._deps = opts.deps

    local cfg = (self._deps and self._deps.cfg) or require("etc.cfg")
    assert(type(cfg) == "table" and type(cfg.admin) == "table", "缺少 admin 配置")
    ---@type game.AdminConfig
    local admin_cfg = cfg.admin
    self.node_name = (cfg.node and cfg.node.name) or opts.node_name or "node"
    self.gm_service = opts.gm_service
    if self.gm_service ~= nil then
        assert(type(self.gm_service) == "string" and self.gm_service ~= "", "gm_service 必须是非空字符串")
    end

    self.metrics_cache_sec = admin_cfg.metrics_cache_sec ~= nil and admin_cfg.metrics_cache_sec
        or DEFAULT_METRICS_CACHE_SEC
    self.metrics_timeout_ticks = admin_cfg.metrics_timeout_ticks or DEFAULT_METRICS_TIMEOUT_TICKS

    self.verifier = SignedRequest:new({
        secret = admin_cfg.secret,
        window_sec = admin_cfg.signature_window_sec or DEFAULT_SIGNATURE_WINDOW_SEC,
        now_fn = self._deps and self._deps.sign_now_fn or nil,
    })

    local router = HttpRouter:new()
    router:get("/healthz", function()
        return self:_handle_healthz()
    end)
    router:get("/metrics", function()
        return self:_handle_metrics()
    end)
    if self.gm_service ~= nil then
        router:post("/gm/:command", function(req)
            return self:_handle_gm(req)
        end)
    end
    self.router = router

    local server_cls = (self._deps and self._deps.http_server_class) or HttpServer
    self.server = server_cls:new({
        host = admin_cfg.host or "127.0.0.1",
        port = admin_cfg.port,
        router = router,
        max_body_bytes = admin_cfg.max_body_bytes,
        read_timeout_sec = admin_cfg.read_timeout_sec,
        log_tag = "admin",
        deps = self._deps,
    })
    local _, listen_addr, listen_port = self.server:start()
    log.info(
        "admin",
        "init",
        "管理接口启动 host=%s port=%d node=%s gm_enabled=%s",
        tostring(listen_addr),
        listen_port or admin_cfg.port,
        self.node_name,
        tostring(self.gm_service ~= nil)
    )
end

---@return boolean
function Admin:close()
    if self.server ~= nil then
        self.server:close()
        self.server = nil
    end
    return true
end

return Admin
