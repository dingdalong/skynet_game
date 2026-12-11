local cjson = require("cjson.safe")
local lfs = require("lfs")
local base_error = require("base_error")
local inbox = require("game.inbox")
local datatable = require("game.datatable")
local SignedRequest = require("game.signed_request")
local Metrics = require("helper.metrics")
local Scope = require("testkit.modules")

describe("game.inbox, game.datatable & service.admin", function()
    after_each(function()
        datatable.reset()
    end)

    it("game.inbox 幂等投递 pending_ops（含 BSON TTL 日期）并支持拉取与确认删除", function()
        local calls = {}
        local fake_rpc = {
            call_no_timeout = function(addr, cmd, col, arg)
                calls[#calls + 1] = { kind = "call_no_timeout", addr = addr, cmd = cmd, col = col, arg = arg }
                if cmd == "find_and_modify" then
                    return base_error.succ, arg.update["$setOnInsert"],
                        { updatedExisting = false, upserted = arg.query._id }
                end
                if cmd == "delete_one" then
                    return base_error.succ, 1
                end
                error("unexpected cmd: " .. tostring(cmd))
            end,
            call = function(addr, cmd, col, filter, opts)
                calls[#calls + 1] = { kind = "call", addr = addr, cmd = cmd, col = col, filter = filter, opts = opts }
                return base_error.succ, {
                    { _id = "op-1", player_id = "100001", kind = "mail", payload = { gold = 50 }, created_at = 100 },
                }
            end,
            send = function(target, method, ...)
                calls[#calls + 1] = { kind = "send", target = target, method = method, args = table.pack(...) }
                return base_error.succ
            end,
        }
        local fake_bson = {
            date = function(ts)
                return { __bson_date = ts }
            end,
        }

        local doc, created = inbox.enqueue("100001", {
            id = "op-1",
            kind = "mail",
            payload = { gold = 50 },
            ttl_sec = 3600,
        }, {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000000,
            topology = { game_nodes = { "game" }, agents_per_game = 2 },
            local_node = "game",
        })
        assert.is_true(created)
        assert.is_table(doc)
        assert.are.equal("op-1", assert(doc)._id)
        assert.are.same({ __bson_date = 1700003600 }, assert(doc).expire_at)
        assert.are.equal(2, #calls)
        assert.are.equal("find_and_modify", calls[1].cmd)
        assert.are.equal("pending_ops", calls[1].col)
        assert.are.equal("send", calls[2].kind)
        assert.are.equal("wake_inbox", calls[2].method)
        assert.are.equal("100001", calls[2].args[1])

        local rows = inbox.fetch("100001", 20, ".database", { rpc = fake_rpc })
        assert.are.equal(1, #rows)
        assert.are.equal("op-1", rows[1]._id)
        assert.are.equal(20, calls[3].opts.limit)

        local deleted = inbox.ack({ "op-1", "op-2" }, ".database", { rpc = fake_rpc })
        assert.are.equal(2, deleted)
        assert.are.equal("delete_one", calls[4].cmd)
        assert.are.same({ _id = "op-1" }, calls[4].arg)
        assert.are.same({ _id = "op-2" }, calls[5].arg)
    end)

    it("game.datatable 沙箱加载、datacheck 校验原子发布并经组播热失效本地缓存", function()
        local tmp_dir = string.format("/tmp/skynet_game_dt_%d_%d", os.time(), math.random(100000, 999999))
        assert(lfs.mkdir(tmp_dir))
        local function write_tmp(name, content)
            local f = assert(io.open(tmp_dir .. "/" .. name, "wb"))
            assert(f:write(content))
            f:close()
        end
        finally(function()
            os.remove(tmp_dir .. "/alpha.lua")
            os.remove(tmp_dir .. "/beta.lua")
            os.remove(tmp_dir .. "/broken.lua")
            lfs.rmdir(tmp_dir)
        end)

        write_tmp("alpha.lua", "return { [1] = { id = 1, name = 'v1' } }\n")
        write_tmp("beta.lua", "return { rate = 10 }\n")

        local store = {}
        local dc_data = {}
        local subscribers = {}
        local next_channel = 100
        local unsubscribed = false

        local deps = {
            sharetable = {
                loadtable = function(name, tbl)
                    store[name] = table.deep_copy(tbl)
                end,
                query = function(name)
                    return store[name] and table.deep_copy(store[name]) or nil
                end,
            },
            datacenter = {
                set = function(g, k, v)
                    dc_data[g .. "." .. k] = v
                end,
                get = function(g, k)
                    return dc_data[g .. "." .. k]
                end,
            },
            multicast = {
                new = function(conf)
                    local ch_id = conf and conf.channel or nil
                    if ch_id == nil then
                        next_channel = next_channel + 1
                        ch_id = next_channel
                    end
                    local ch = {
                        channel = ch_id,
                        dispatch = conf and conf.dispatch or nil,
                    }
                    function ch:subscribe()
                        subscribers[ch_id] = subscribers[ch_id] or {}
                        subscribers[ch_id][#subscribers[ch_id] + 1] = ch
                    end

                    function ch:unsubscribe()
                        unsubscribed = true
                        subscribers[ch_id] = nil
                    end

                    function ch:publish(msg)
                        for _, sub in ipairs(subscribers[ch_id] or {}) do
                            if sub.dispatch then
                                sub.dispatch(sub, 0, msg)
                            end
                        end
                    end

                    return ch
                end,
            },
        }

        local scope = Scope.new({
            log = { failure = function() end },
            ["game.datatable"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local dt = require("game.datatable")
        dt.set_deps(deps)

        -- 1. 正常加载 + datacheck 转换表结构
        local loaded = dt.load_dir(tmp_dir, {
            validators = {
                alpha = function(raw)
                    return { by_id = raw, count = 1 }
                end,
            },
        })
        assert.are.same({ "alpha", "beta" }, loaded)
        assert.are.equal(101, dc_data["game.datatable_channel"])

        local reloaded_events = {}
        dt.attach(function(names)
            reloaded_events[#reloaded_events + 1] = names
        end)

        local alpha_v1 = dt.get("alpha")
        local beta_v1 = dt.get("beta")
        assert.are.equal("v1", alpha_v1.by_id[1].name)
        assert.are.equal(10, beta_v1.rate)
        -- 命中缓存返回同一引用
        assert.are.equal(alpha_v1, dt.get("alpha"))

        -- 2. 破坏 beta 尝试同时重载 alpha+beta -> 校验失败，alpha 也不得被发布
        write_tmp("alpha.lua", "return { [1] = { id = 1, name = 'v2' } }\n")
        write_tmp("beta.lua", "return os.time()\n") -- 沙箱无 os 全局，执行必失败
        assert.has_error(function()
            dt.reload(tmp_dir, { "alpha", "beta" })
        end)
        assert.are.equal("v1", store.alpha.by_id[1].name)
        assert.are.equal(0, #reloaded_events)

        -- 3. 修复后单独重载 alpha -> beta 缓存保持，alpha 缓存失效并触发 on_reload
        local reloaded = dt.reload(tmp_dir, { "alpha" }, {
            validators = {
                alpha = function(raw)
                    return { by_id = raw, count = 2 }
                end,
            },
        })
        assert.are.same({ "alpha" }, reloaded)
        assert.are.equal(1, #reloaded_events)
        assert.are.same({ "alpha" }, reloaded_events[1])
        assert.are.equal("v2", dt.get("alpha").by_id[1].name)
        assert.are.equal(beta_v1, dt.get("beta"))

        -- 4. detach 退订组播并清空缓存
        dt.detach()
        assert.is_true(unsubscribed)
    end)

    it("service.admin 提供 /healthz、1s TTL 单飞 /metrics 与签名校验 POST /gm/:command", function()
        local now_mono = 10.0
        local now_unix = 1700001000
        local secret = "admin-test-secret"
        local metrics_calls = 0
        local metrics_timeout_seen = nil
        local gm_calls = {}
        local metrics_pause_co = nil
        local waited_cos = {}

        local fake_skynet = {
            now = function()
                return math.floor(now_mono * 100)
            end,
            wait = function(co)
                waited_cos[#waited_cos + 1] = co
                coroutine.yield("metrics_wait")
            end,
            wakeup = function(co)
                local ok, err = coroutine.resume(co)
                assert(ok, err)
            end,
        }
        local fake_rpc = {
            call_timeout = function(target, ticks, method)
                assert.are.equal(".main", target)
                assert.are.equal("metrics", method)
                metrics_timeout_seen = ticks
                metrics_calls = metrics_calls + 1
                if metrics_calls == 1 then
                    metrics_pause_co = coroutine.running()
                    coroutine.yield("rpc_wait")
                end
                local reg = Metrics:new({ service = ".main" })
                reg:set("skynet_service_up", { service = ".agent_1" }, 1)
                return base_error.succ, reg:export()
            end,
            call = function(target, method, command, args)
                gm_calls[#gm_calls + 1] = { target = target, method = method, command = command, args = args }
                if command == "missing" then
                    return base_error.succ, { ok = false, error = "unknown_command" }
                end
                return base_error.succ, { ok = true, echo = args }
            end,
        }

        local started_opts = nil
        local closed = false
        local FakeHttpServer = {}
        FakeHttpServer.__index = FakeHttpServer
        function FakeHttpServer:new(opts)
            started_opts = opts
            return setmetatable({ opts = opts }, FakeHttpServer)
        end

        function FakeHttpServer:start()
            return 1, self.opts.host, self.opts.port
        end

        function FakeHttpServer:close()
            closed = true
        end

        local scope = Scope.new({
            log = { info = function() end, failure = function() end },
            ["helper.http_server"] = false,
            ["admin"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Admin = require("admin")
        local svc = Admin:new()
        svc:init({
            gm_service = ".login",
            deps = {
                skynet = fake_skynet,
                rpc = fake_rpc,
                http_server_class = FakeHttpServer,
                now_fn = function()
                    return now_mono
                end,
                sign_now_fn = function()
                    return now_unix
                end,
                cfg = {
                    node = { name = "game" },
                    admin = {
                        enabled = true,
                        host = "127.0.0.1",
                        port = 19202,
                        secret = secret,
                        metrics_cache_sec = 1,
                        metrics_timeout_ticks = 500,
                        signature_window_sec = 60,
                    },
                },
            },
        })
        assert.is_not_nil(started_opts)
        local router = assert(svc.router)

        ---@param method string
        ---@param path string
        ---@param headers table<string, string>?
        ---@param body string?
        ---@param params table<string, string>?
        ---@return helper.HttpRequest
        local function make_req(method, path, headers, body, params)
            return {
                method = method,
                raw_url = path,
                path = path,
                raw_query = "",
                query = {},
                headers = headers or {},
                body = body or "",
                params = params or {},
            }
        end

        -- 1. GET /healthz
        local hz_fn = assert(router:match("GET", "/healthz"))
        local hz_res = hz_fn(make_req("GET", "/healthz"))
        assert.are.equal(200, hz_res.status)
        assert.are.same({ ok = true, node = "game" }, cjson.decode(hz_res.body))

        -- 2. GET /metrics 并发单飞 + 500 ticks 外层超时 + 1s TTL 缓存
        local m_fn = assert(router:match("GET", "/metrics"))
        local m_res1, m_res2
        local co1 = coroutine.create(function()
            m_res1 = m_fn(make_req("GET", "/metrics"))
        end)
        local co2 = coroutine.create(function()
            m_res2 = m_fn(make_req("GET", "/metrics"))
        end)
        local ok1, y1 = coroutine.resume(co1)
        assert.is_true(ok1)
        assert.are.equal("rpc_wait", y1)

        local ok2, y2 = coroutine.resume(co2)
        assert.is_true(ok2)
        assert.are.equal("metrics_wait", y2)

        assert.is_true(coroutine.resume(assert(metrics_pause_co)))
        assert.are.equal(1, metrics_calls)
        assert.are.equal(500, metrics_timeout_seen)
        assert.are.equal(200, m_res1.status)
        assert.are.equal(200, m_res2.status)
        assert.are.equal(m_res1.body, m_res2.body)
        assert.is_truthy(m_res1.body:find("skynet_service_up", 1, true))

        -- TTL 内命中缓存不再触发 RPC
        now_mono = 10.5
        local m_res3 = m_fn(make_req("GET", "/metrics"))
        assert.are.equal(200, m_res3.status)
        assert.are.equal(1, metrics_calls)

        -- TTL 过期后重新拉取
        now_mono = 11.2
        local m_res4 = m_fn(make_req("GET", "/metrics"))
        assert.are.equal(200, m_res4.status)
        assert.are.equal(2, metrics_calls)

        -- 3. POST /gm/:command 验签、JSON 校验与转发
        local gm_fn, gm_params = router:match("POST", "/gm/ping")
        local checked_gm_fn = assert(gm_fn)
        local checked_gm_params = assert(gm_params)
        assert.are.same({ command = "ping" }, checked_gm_params)

        -- 未签名 -> 401
        local unauth = checked_gm_fn(make_req("POST", "/gm/ping", {}, "{}", checked_gm_params))
        assert.are.equal(401, unauth.status)

        -- 签名合法但 JSON 非法 -> 400
        local bad_json_body = "{not-json"
        local bad_json_headers = SignedRequest.sign("POST", "/gm/ping", "", bad_json_body, secret, now_unix, "n-bad-json")
        local bad_json_res = checked_gm_fn(
            make_req("POST", "/gm/ping", bad_json_headers, bad_json_body, checked_gm_params)
        )
        assert.are.equal(400, bad_json_res.status)

        -- 合法签名与 JSON -> 200 并转发到 .login:gm_execute
        local ok_body = '{"val":42}'
        local ok_headers = SignedRequest.sign("POST", "/gm/ping", "", ok_body, secret, now_unix, "n-ok")
        local ok_res = checked_gm_fn(make_req("POST", "/gm/ping", ok_headers, ok_body, checked_gm_params))
        assert.are.equal(200, ok_res.status)
        assert.are.same({ ok = true, echo = { val = 42 } }, cjson.decode(ok_res.body))
        assert.are.equal(1, #gm_calls)
        assert.are.equal(".login", gm_calls[1].target)
        assert.are.equal("ping", gm_calls[1].command)

        -- 未知命令 -> 404
        local _, miss_params = router:match("POST", "/gm/missing")
        local miss_headers = SignedRequest.sign("POST", "/gm/missing", "", "", secret, now_unix, "n-miss")
        local miss_res = checked_gm_fn(make_req("POST", "/gm/missing", miss_headers, "", assert(miss_params)))
        assert.are.equal(404, miss_res.status)

        -- 4. 未配置 gm_service 时不注册 /gm/:command（如 gate 节点）
        local gate_admin = Admin:new()
        gate_admin:init({
            deps = {
                skynet = fake_skynet,
                rpc = fake_rpc,
                http_server_class = FakeHttpServer,
                cfg = {
                    node = { name = "gate" },
                    admin = { enabled = true, host = "127.0.0.1", port = 19201 },
                },
            },
        })
        local no_gm, _, status_404 = gate_admin.router:match("POST", "/gm/ping")
        assert.is_nil(no_gm)
        assert.are.equal(404, status_404)

        assert.is_true(svc:close())
        assert.is_true(closed)
    end)
end)
