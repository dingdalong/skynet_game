local class = require("class")
local base_error = require("base_error")
local log = require("log")
local HttpRouter = require("helper.http_router")
local HttpServer = require("helper.http_server")
local Metrics = require("helper.metrics")
local SignedRequest = require("game.signed_request")

local PROMETHEUS_CONTENT_TYPE = "text/plain; version=0.0.4; charset=utf-8"
local DEFAULT_METRICS_CACHE_SEC = 1
local DEFAULT_METRICS_TIMEOUT_TICKS = 500
local DEFAULT_SIGNATURE_WINDOW_SEC = 60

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
---@field metrics_inflight boolean
---@field metrics_waiters thread[]?
---@field metrics_last_ok boolean
---@field metrics_last_body string?
---@field metrics_last_err string?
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
    self.metrics_inflight = false
    self.metrics_waiters = nil
    self.metrics_last_ok = false
    self.metrics_last_body = nil
    self.metrics_last_err = nil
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
    if self.metrics_inflight then
        local co = coroutine.running()
        self.metrics_waiters[#self.metrics_waiters + 1] = co
        skynet.wait(co)
        if self.metrics_last_ok and self.metrics_last_body ~= nil then
            return HttpServer.text_response(200, self.metrics_last_body, PROMETHEUS_CONTENT_TYPE)
        end
        return HttpServer.json_response(503, {
            ok = false,
            error = self.metrics_last_err or "metrics_unavailable",
        })
    end

    self.metrics_inflight = true
    self.metrics_waiters = {}

    local rpc = self:_rpc()
    local ok, err_or_reason, rendered = xpcall(function()
        local code, families = rpc.call_timeout(".main", self.metrics_timeout_ticks, "metrics")
        if code ~= base_error.succ then
            return code == base_error.timeout and "metrics_timeout" or "metrics_failed", nil
        end
        if type(families) ~= "table" then
            return "invalid_metrics_payload", nil
        end
        return nil, Metrics.render(families)
    end, debug.traceback)

    if ok and err_or_reason == nil and type(rendered) == "string" then
        self.metrics_last_ok = true
        self.metrics_last_body = rendered
        self.metrics_last_err = nil
        self.metrics_cache_body = rendered
        self.metrics_cache_expire = self:_monotonic_sec() + self.metrics_cache_sec
    else
        if not ok then
            log.failure("admin", "metrics", err_or_reason)
        end
        self.metrics_last_ok = false
        self.metrics_last_body = nil
        self.metrics_last_err = ok and tostring(err_or_reason) or "metrics_error"
    end

    self.metrics_inflight = false
    local waiters = self.metrics_waiters
    self.metrics_waiters = nil
    if waiters then
        for index = 1, #waiters do
            skynet.wakeup(waiters[index])
        end
    end

    if self.metrics_last_ok and self.metrics_last_body ~= nil then
        return HttpServer.text_response(200, self.metrics_last_body, PROMETHEUS_CONTENT_TYPE)
    end
    return HttpServer.json_response(503, {
        ok = false,
        error = self.metrics_last_err or "metrics_unavailable",
    })
end

---@param req helper.HttpRequest
---@return helper.HttpResponse
function Admin:_handle_gm(req)
    local ok, verify_err = assert(self.verifier):verify(req)
    if not ok then
        return HttpServer.json_response(401, {
            ok = false,
            error = verify_err or "unauthorized",
        })
    end

    local args = {}
    if type(req.body) == "string" and req.body ~= "" then
        local decoded, decode_err = HttpServer.decode_json(req.body)
        if decode_err ~= nil or type(decoded) ~= "table" then
            return HttpServer.json_response(400, {
                ok = false,
                error = decode_err or "invalid_json_object",
            })
        end
        args = decoded
    end

    local command = req.params and req.params.command or ""
    local rpc = self:_rpc()
    local rpc_code, res = rpc.call(assert(self.gm_service), "gm_execute", command, args)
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
            local status = type(res.status) == "number" and res.status
                or (res.error == "unknown_command" and 404 or 400)
            return HttpServer.json_response(status, res)
        end
        return HttpServer.json_response(200, res)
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
