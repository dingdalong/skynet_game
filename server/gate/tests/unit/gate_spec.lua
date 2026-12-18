local base_error = require("base_error")
local protobuf = require("helper.protobuf")
local Metrics = require("helper.metrics")
local game_config = require("game.config")
local protocol = require("game.protocol")
local game_error = require("game.error")
local route = require("game.route")
local schema = require("etc.cfg.schema")
local Scope = require("testkit.modules")

---@param overrides table?
---@return table
local function make_config(overrides)
    local cfg = {
        worker_thread = 4,
        runtime = {
            env = "dev",
            control_dir = "/tmp",
            log_level = "info",
            base_root = "../skynet_base/",
            skynet_root = "../skynet_base/3rd/skynet/",
        },
        node = { name = "gate" },
        server = { area_id = 1, server_id = 1, open_time = 0 },
        protocol = { schema_dir = "../../proto" },
        data = { dir = "../../data" },
        topology = {
            game_nodes = { "game" },
            agents_per_game = 2,
        },
        auth = {
            mode = "hmac",
            secret = nil,
            token_ttl_sec = 300,
            required = false,
        },
        gm = { client_enabled = false },
        admin = {
            enabled = true,
            host = "127.0.0.1",
            port = 19201,
        },
        cluster = {
            auth = "none",
            bind_host = "127.0.0.1",
            port = 19001,
            peers = { game = "127.0.0.1:19002" },
        },
        gate = {
            ws = {
                host = "127.0.0.1",
                port = 19100,
                path = "/ws",
                trust_proxy = false,
                max_connections = 4096,
                max_frame_bytes = 65536,
                login_timeout_sec = 10,
                idle_timeout_sec = 60,
                rate_capacity = 30,
                rate_per_sec = 15,
                max_violations = 5,
            },
            liveness = {
                ping_interval_sec = 5,
                fail_threshold = 3,
            },
        },
    }
    if overrides then
        return game_config.build(cfg, overrides, schema)
    end
    return game_config.build(cfg, nil, schema)
end

---@param opts table?
---@return table harness
local function setup_gate(opts)
    opts = opts or {}
    assert.is_true(protobuf.load("../../proto"))
    protocol.reset()
    game_error.reset()

    local cfg = make_config(opts.config)
    local state = {
        now = opts.start_now or 100,
        wall_time = opts.wall_time or 1700000000,
        listen_cb = nil,
        ws_handles = {},
        ws_closed = {},
        sent_frames = {},
        rpc_calls = {},
        rpc_sends = {},
        reconnects = {},
        invalidates = {},
        ws_closes = {},
        socket_closes = {},
        socket_close_fds = {},
        socket_shutdowns = {},
        socket_disconnected = {},
        deferred_forks = {},
        defer_forks = opts.defer_forks == true,
        timers = {},
        timer_closed = false,
        cluster_registered = nil,
        protobuf_attached = false,
        warnings = {},
        rpc_call_handler = opts.rpc_call_handler,
        ws_accept_handler = opts.ws_accept_handler,
        socket_listen_handler = opts.socket_listen_handler,
        socket_start_handler = opts.socket_start_handler,
    }

    local FakeTimer = {}
    FakeTimer.__index = FakeTimer
    function FakeTimer:new()
        return setmetatable({}, FakeTimer)
    end

    function FakeTimer:every(interval, target, method)
        local id = #state.timers + 1
        state.timers[id] = {
            id = id,
            interval = interval,
            target = target,
            method = method,
        }
        return id
    end

    function FakeTimer:close()
        state.timer_closed = true
    end

    local scope = Scope.new({
        skynet = {
            now = function()
                return math.floor(state.now * 100)
            end,
            time = function()
                return state.wall_time
            end,
            fork = function(fn)
                if state.defer_forks then
                    state.deferred_forks[#state.deferred_forks + 1] = fn
                else
                    fn()
                end
            end,
            timeout = function() end,
            error = function() end,
        },
        ["skynet.socket"] = {
            listen = function(host, port)
                if state.socket_listen_handler then
                    return state.socket_listen_handler(host, port)
                end
                return 1
            end,
            start = function(fd, cb)
                state.listen_cb = cb
                if state.socket_start_handler then
                    return state.socket_start_handler(fd, cb)
                end
                return fd
            end,
            close = function(fd)
                state.socket_closes[#state.socket_closes + 1] = fd
            end,
            close_fd = function(fd)
                state.socket_close_fds[#state.socket_close_fds + 1] = fd
            end,
            shutdown = function(fd)
                state.socket_shutdowns[#state.socket_shutdowns + 1] = fd
            end,
            disconnected = function(fd)
                return state.socket_disconnected[fd] == true
            end,
        },
        ["http.websocket"] = {
            accept = function(fd, handle, proto, addr)
                state.ws_handles[fd] = handle
                if state.ws_accept_handler then
                    return state.ws_accept_handler(fd, handle, proto, addr)
                end
                handle.connect(fd)
                handle.handshake(fd, {}, cfg.gate.ws.path)
                return true
            end,
            write = function(fd, frame, fmt)
                assert.are.equal("binary", fmt)
                state.sent_frames[#state.sent_frames + 1] = { fd = fd, frame = frame }
            end,
            close = function(fd, code, reason)
                state.ws_closed[fd] = true
                state.ws_closes[#state.ws_closes + 1] = { fd = fd, code = code, reason = reason }
            end,
            is_close = function(fd)
                return state.ws_closed[fd] == true
            end,
        },
        ["skynet.cluster"] = {
            register = function(name)
                state.cluster_registered = name
            end,
        },
        ["network.rpc"] = {
            call = function(target, method, ...)
                local args = table.pack(...)
                state.rpc_calls[#state.rpc_calls + 1] = { target = target, method = method, args = args }
                if state.rpc_call_handler then
                    return state.rpc_call_handler(target, method, ...)
                end
                return base_error.succ, { ok = true }
            end,
            call_timeout = function(target, timeout_ticks, method, ...)
                local args = table.pack(...)
                state.rpc_calls[#state.rpc_calls + 1] = {
                    target = target,
                    timeout_ticks = timeout_ticks,
                    method = method,
                    args = args,
                }
                if state.rpc_call_handler then
                    return state.rpc_call_handler(target, method, ...)
                end
                return base_error.succ, { ok = true }
            end,
            send = function(target, method, ...)
                local args = table.pack(...)
                state.rpc_sends[#state.rpc_sends + 1] = { target = target, method = method, args = args }
                return base_error.succ
            end,
            invalidate = function(node_name)
                state.invalidates[#state.invalidates + 1] = node_name
            end,
        },
        ["network.nodes"] = {
            reconnect = function(node_name)
                state.reconnects[#state.reconnects + 1] = node_name
                return true
            end,
        },
        ["helper.protobuf"] = {
            attach = function()
                state.protobuf_attached = true
            end,
            encode = protobuf.encode,
            decode = protobuf.decode,
        },
        ["helper.timer"] = FakeTimer,
        ["etc.cfg"] = cfg,
        log = {
            debug = function() end,
            info = function() end,
            warn = function(_, _, fmt, ...)
                state.warnings[#state.warnings + 1] = string.format(fmt, ...)
            end,
            error = function() end,
            failure = function() end,
        },
        ws_gate = false,
    })

    local Gate = require("ws_gate")
    local pre_init_attached = {
        protobuf = state.protobuf_attached,
        protocol = protocol._state.attached,
        game_error = game_error._state.attached,
    }

    local service = Gate:new()
    service.now_fn = function()
        return state.now
    end
    service:init()

    ---@param fd integer
    ---@param addr string?
    ---@param headers table?
    ---@param url string?
    ---@return gate.Session
    local function connect_client(fd, addr, headers, url)
        local session = service:_on_ws_connect(fd, addr or "10.0.0.5:54321")
        service:_on_ws_handshake(fd, addr or "10.0.0.5:54321", headers or {}, url or cfg.gate.ws.path)
        return session
    end

    local function flush_forks()
        while #state.deferred_forks > 0 do
            local fn = table.remove(state.deferred_forks, 1)
            fn()
        end
    end

    return {
        cfg = cfg,
        state = state,
        scope = scope,
        service = service,
        pre_init_attached = pre_init_attached,
        connect_client = connect_client,
        flush_forks = flush_forks,
    }
end

describe("gate node", function()
    it("加载 common 与 schema 校验，gate 无需 auth.secret 且校验 cluster.peers 覆盖拓扑", function()
        local scope = Scope.new({
            skynet = {
                getenv = function(key)
                    local values = {
                        thread = "4",
                        base_root = "../skynet_base/",
                        skynet_root = "../skynet_base/3rd/skynet/",
                        proto_root = "../../proto/",
                        data_root = "../../data/",
                    }
                    return values[key]
                end,
            },
            ["etc.cfg.common"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local common = require("etc.cfg.common")
        assert.error_matches(function()
            game_config.build(common, { runtime = { env = "prod" } }, schema)
        end, "server.area_id")

        local built = game_config.build(common, {
            runtime = { env = "prod" },
            server = { area_id = 1, server_id = 1 },
        }, schema)
        assert.are.equal("gate", built.node.name)
        assert.are.equal(1, built.server.area_id)
        assert.are.equal(1, built.server.server_id)
        assert.are.equal(19201, built.admin.port)
        assert.is_false(built.auth.required)
        assert.is_false(built.gate.ws.trust_proxy)
        assert.are.equal(4096, built.gate.ws.max_connections)
        assert.are.equal(65536, built.gate.ws.max_frame_bytes)
        assert.are.equal(5, built.gate.liveness.ping_interval_sec)
        assert.are.equal(3, built.gate.liveness.fail_threshold)
        assert.are.equal("127.0.0.1", built.admin.host)

        local overridden = game_config.build(common, nil, schema, {
            server = { area_id = 2, server_id = 3 },
            admin = { port = 19991 },
            gate = { ws = { port = 19200, path = "/game", trust_proxy = true } },
            cluster = { peers = { game = "10.0.0.2:19002" } },
        })
        assert.are.equal(2, overridden.server.area_id)
        assert.are.equal(3, overridden.server.server_id)
        assert.are.equal(19991, overridden.admin.port)
        assert.are.equal(19200, overridden.gate.ws.port)
        assert.are.equal("/game", overridden.gate.ws.path)
        assert.is_true(overridden.gate.ws.trust_proxy)
        assert.are.equal("10.0.0.2:19002", overridden.cluster.peers.game)

        local env_map = {
            GATE_ADMIN_HOST = "0.0.0.0",
            GATE_ADMIN_PORT = "19301",
            GATE_WS_HOST = "0.0.0.0",
            GATE_WS_PORT = "19110",
            GATE_WS_PATH = "/ws2",
            GATE_WS_TRUST_PROXY = "true",
            GATE_WS_MAX_CONNECTIONS = "1024",
            GATE_WS_MAX_FRAME_BYTES = "32768",
            GATE_WS_LOGIN_TIMEOUT_SEC = "4",
            GATE_WS_IDLE_TIMEOUT_SEC = "30",
            GATE_WS_RATE_CAPACITY = "12",
            GATE_WS_RATE_PER_SEC = "6",
            GATE_WS_MAX_VIOLATIONS = "3",
            GATE_LIVENESS_PING_INTERVAL_SEC = "3",
            GATE_LIVENESS_FAIL_THRESHOLD = "2",
        }
        local fake_loader = {
            env = function(key)
                return env_map[key]
            end,
            env_number = function(key)
                local raw = env_map[key]
                return raw and (tonumber(raw) or raw) or nil
            end,
            cluster_peer = function()
                return "10.0.0.9:19002"
            end,
        }
        local parsed_env = schema.env(fake_loader)
        assert.are.equal("0.0.0.0", parsed_env.admin.host)
        assert.are.equal(19301, parsed_env.admin.port)
        assert.is_true(parsed_env.gate.ws.trust_proxy)
        assert.are.equal(1024, parsed_env.gate.ws.max_connections)
        assert.are.equal(32768, parsed_env.gate.ws.max_frame_bytes)
        assert.are.equal(4, parsed_env.gate.ws.login_timeout_sec)
        assert.are.equal(30, parsed_env.gate.ws.idle_timeout_sec)
        assert.are.equal(12, parsed_env.gate.ws.rate_capacity)
        assert.are.equal(6, parsed_env.gate.ws.rate_per_sec)
        assert.are.equal(3, parsed_env.gate.ws.max_violations)
        assert.are.equal(3, parsed_env.gate.liveness.ping_interval_sec)
        assert.are.equal(2, parsed_env.gate.liveness.fail_threshold)
        assert.are.equal("10.0.0.9:19002", parsed_env.cluster.peers.game)

        assert.error_matches(function()
            game_config.build(common, { server = { area_id = 1, server_id = 1 }, gate = { ws = { path = "ws" } } },
                schema)
        end, "gate.ws.path")

        assert.error_matches(function()
            game_config.build(
                common,
                { server = { area_id = 1, server_id = 1 }, gate = { ws = { max_frame_bytes = 300000 } } },
                schema
            )
        end, "gate.ws.max_frame_bytes")

        assert.error_matches(function()
            game_config.build(
                common,
                { server = { area_id = 1, server_id = 1 }, gate = { ws = { max_frame_bytes = protocol.HEADER_SIZE - 1 } } },
                schema
            )
        end, "gate.ws.max_frame_bytes")

        local min_frame_cfg = game_config.build(
            common,
            { server = { area_id = 1, server_id = 1 }, gate = { ws = { max_frame_bytes = protocol.HEADER_SIZE } } },
            schema
        )
        assert.are.equal(protocol.HEADER_SIZE, min_frame_cfg.gate.ws.max_frame_bytes)

        assert.error_matches(function()
            game_config.build(common, {
                server = { area_id = 1, server_id = 1 },
                topology = { game_nodes = { "game", "game_2" }, agents_per_game = 2 },
            }, schema)
        end, "cluster.peers")
    end)

    it("仅在 init() 内执行 attach、生成 CSPRNG boot_id、注册 cluster gate 并启动定时器", function()
        local h = setup_gate()
        finally(function()
            h.scope:restore()
        end)

        assert.is_false(h.pre_init_attached.protobuf)
        assert.is_false(h.pre_init_attached.protocol)
        assert.is_false(h.pre_init_attached.game_error)

        assert.is_true(h.state.protobuf_attached)
        assert.is_true(protocol._state.attached)
        assert.is_true(game_error._state.attached)
        assert.are.equal("gate", h.state.cluster_registered)
        assert.are.equal(32, #h.service.boot_id)
        assert.is_not_nil(h.service.boot_id:match("^[0-9a-f]+$"))
        assert.are.equal(2, #h.state.timers)
        assert.are.equal(1, h.state.timers[1].interval)
        assert.are.equal("_on_timeout_scan", h.state.timers[1].method)
        assert.are.equal(5, h.state.timers[2].interval)
        assert.are.equal("_on_liveness_tick", h.state.timers[2].method)
    end)

    it("按 trust_proxy 决定是否采信 X-Real-IP / X-Forwarded-For", function()
        local active_scope
        finally(function()
            if active_scope then
                active_scope:restore()
            end
        end)

        local h_no_proxy = setup_gate({ config = { gate = { ws = { trust_proxy = false } } } })
        active_scope = h_no_proxy.scope

        local s1 = h_no_proxy.connect_client(10, "10.0.0.5:43210", {
            ["x-real-ip"] = "203.0.113.8",
            ["x-forwarded-for"] = "198.51.100.7, 10.0.0.1",
        })
        assert.are.equal("10.0.0.5", s1.ip)
        h_no_proxy.scope:restore()
        active_scope = nil

        local h_proxy = setup_gate({ config = { gate = { ws = { trust_proxy = true } } } })
        active_scope = h_proxy.scope

        local s2 = h_proxy.connect_client(11, "10.0.0.5:43211", {
            ["x-real-ip"] = "203.0.113.8",
            ["x-forwarded-for"] = "198.51.100.7, 10.0.0.1",
        })
        assert.are.equal("10.0.0.1", s2.ip)

        local s2_fallback = h_proxy.connect_client(14, "10.0.0.5:43214", {
            ["x-real-ip"] = "203.0.113.8",
        })
        assert.are.equal("203.0.113.8", s2_fallback.ip)

        local s3 = h_proxy.connect_client(12, "10.0.0.5:43212", {
            ["x-forwarded-for"] = "203.0.113.99, 198.51.100.7",
        })
        assert.are.equal("198.51.100.7", s3.ip)

        local s4 = h_proxy.connect_client(13, "[::1]:55555", {})
        assert.are.equal("::1", s4.ip)

        -- X-Forwarded-For 最右侧为带括号 IPv6 或 IPv4 映射 IPv6 时正确剥离并采信
        local s5 = h_proxy.connect_client(15, "10.0.0.5:43215", {
            ["x-forwarded-for"] = "198.51.100.7, [2001:db8::1]",
        })
        assert.are.equal("2001:db8::1", s5.ip)

        local s6 = h_proxy.connect_client(16, "10.0.0.5:43216", {
            ["x-forwarded-for"] = "::ffff:192.0.2.128",
        })
        assert.are.equal("::ffff:192.0.2.128", s6.ip)

        -- X-Forwarded-For 最右侧非法或为空时直接退回 peer_ip，绝不向左采用客户端伪造段或回退 X-Real-IP
        local s7 = h_proxy.connect_client(17, "10.0.0.5:43217", {
            ["x-real-ip"] = "203.0.113.8",
            ["x-forwarded-for"] = "1.2.3.4, unknown",
        })
        assert.are.equal("10.0.0.5", s7.ip)

        local s8 = h_proxy.connect_client(18, "10.0.0.5:43218", {
            ["x-real-ip"] = "203.0.113.8",
            ["x-forwarded-for"] = "1.2.3.4, ",
        })
        assert.are.equal("10.0.0.5", s8.ip)

        local s9 = h_proxy.connect_client(19, "10.0.0.5:43219", {
            ["x-real-ip"] = "deadbeef",
        })
        assert.are.equal("10.0.0.5", s9.ip)

        local s10 = h_proxy.connect_client(20, "10.0.0.5:43220", {
            ["x-real-ip"] = "1.2.3.4:8080",
        })
        assert.are.equal("10.0.0.5", s10.ip)
    end)

    it("拒绝超长帧 413、未登录业务包 401、限流 429 并支持本地 PingReq", function()
        local h = setup_gate({
            config = {
                gate = {
                    ws = {
                        max_frame_bytes = 64,
                        rate_capacity = 2,
                        rate_per_sec = 0,
                        max_violations = 2,
                    },
                },
            },
            wall_time = 1700000123.456,
        })
        finally(function()
            h.scope:restore()
        end)

        local s1 = h.connect_client(20)

        -- 未登录发送 EchoReq -> 401 且回显 seq
        local echo_frame = protocol.encode_request("EchoReq", { message = "hi" }, 7)
        h.service:_on_message(s1.fd, echo_frame, "binary")
        local frame1 = protocol.decode_frame(h.state.sent_frames[1].frame)
        assert.are.equal(game_error.UNAUTHORIZED, frame1.code)
        assert.are.equal(7, frame1.seq)
        assert.are.equal(0, #h.state.rpc_sends)

        -- 未登录允许 PingReq 本地应答
        local ping_frame = protocol.encode_request("PingReq", { client_time = 12345 }, 8)
        h.service:_on_message(s1.fd, ping_frame, "binary")
        local frame2 = protocol.decode_frame(h.state.sent_frames[2].frame)
        assert.are.equal(0, frame2.code)
        assert.are.equal(8, frame2.seq)
        assert.are.equal(0, frame2.sid)
        assert.are.equal("PingRes", protocol.name_of(frame2.id))
        local ping_res = protocol.decode_payload("PingRes", frame2.payload)
        assert.are.equal(12345, ping_res.client_time)
        assert.are.equal(1700000123456, ping_res.server_time)

        -- 令牌桶耗尽后连 PingReq 也返回 429
        h.service:_on_message(s1.fd, protocol.encode_request("PingReq", { client_time = 99 }, 9), "binary")
        local frame3 = protocol.decode_frame(h.state.sent_frames[3].frame)
        assert.are.equal(game_error.RATE_LIMITED, frame3.code)
        assert.are.equal(9, frame3.seq)
        assert.is_false(s1.closed)

        -- 超长帧在解码前直接返回 413 (seq=0) 并累计违规，达到阈值后踢出
        local s2 = h.connect_client(21)
        local oversized = string.rep("x", 65)
        h.service:_on_message(s2.fd, oversized, "binary")
        local frame4 = protocol.decode_frame(h.state.sent_frames[4].frame)
        assert.are.equal(game_error.PAYLOAD_TOO_LARGE, frame4.code)
        assert.are.equal(0, frame4.seq)
        assert.are.equal(1, s2.violations)
        assert.is_false(s2.closed)

        -- 第二次违规（非 binary 帧）触发 KICK_PROTOCOL_ERROR
        h.service:_on_message(s2.fd, "text payload", "text")
        local frame5 = protocol.decode_frame(h.state.sent_frames[5].frame)
        assert.are.equal(game_error.BAD_REQUEST, frame5.code)
        local kick_frame = protocol.decode_frame(h.state.sent_frames[6].frame)
        assert.are.equal("KickPush", protocol.name_of(kick_frame.id))
        local kick = protocol.decode_payload("KickPush", kick_frame.payload)
        assert.are.equal(game_error.KICK_PROTOCOL_ERROR, kick.reason)
        assert.is_true(kick.fatal)
        assert.is_true(s2.closed)
        assert.is_nil(h.service.sessions_by_fd[21])

        -- 短于 16 字节的二进制帧与上行非零 code 帧均返回 BAD_REQUEST 并累计违规直至踢出
        local s3 = h.connect_client(22)
        h.service:_on_message(s3.fd, "short", "binary")
        local frame7 = protocol.decode_frame(h.state.sent_frames[7].frame)
        assert.are.equal(game_error.BAD_REQUEST, frame7.code)
        assert.are.equal(0, frame7.seq)
        assert.are.equal("frame_too_short", frame7.error)
        assert.are.equal(1, s3.violations)
        assert.is_false(s3.closed)

        local bad_code_frame = protocol.encode_frame({
            id = protocol.id_of("PingReq"),
            seq = 12,
            sid = 0,
            code = game_error.BAD_REQUEST,
            error = "unexpected client code",
        })
        h.service:_on_message(s3.fd, bad_code_frame, "binary")
        local frame8 = protocol.decode_frame(h.state.sent_frames[8].frame)
        assert.are.equal(game_error.BAD_REQUEST, frame8.code)
        assert.are.equal(12, frame8.seq)
        assert.are.equal("invalid request code", frame8.error)
        assert.is_true(s3.closed)
        assert.is_nil(h.service.sessions_by_fd[22])
    end)

    it("authing 期间暂存 deliver、校验 gate_boot、拦截并发请求，确认成功后按序释放并转发业务包", function()
        local h
        local login_res
        local push_during_auth
        h = setup_gate({
            rpc_call_handler = function(target, method, req)
                assert.are.equal("game", target.node)
                assert.are.equal("@login", target.service)
                assert.are.equal("login", method)
                assert.are.equal(1000, req.budget_ticks)

                -- authing 期间收到并发业务请求 -> 立即返回 BUSY
                local concurrent = protocol.encode_request("EchoReq", { message = "early" }, 2)
                h.service:_on_message(30, concurrent, "binary")

                -- 错误 gate_boot 的 deliver 必须被静默丢弃
                login_res = protocol.encode_response("LoginRes", {
                    player_id = "100001",
                    resume_token = "rtok",
                    server_version = "0.1.0",
                    server_time = 1000,
                    maintain_at = 0,
                }, req.seq, 0)
                push_during_auth = protocol.encode_push("NoticePush", {
                    from_player_id = "sys",
                    message = "after-login",
                }, 1)
                assert.is_false(h.service:deliver({}, "wrong-boot", {
                    { session_id = req.session_id, frame = push_during_auth },
                }))

                -- 正确 gate_boot 在 authing 窗口投递的推送必须先暂存，确认 RPC 成功后才按序下发
                assert.is_true(h.service:deliver({}, h.service.boot_id, {
                    { session_id = req.session_id, frame = push_during_auth },
                }))
                assert.are.equal(1, #h.state.sent_frames) -- 仅有并发 BUSY 错误帧，推送尚未写出

                return base_error.succ, {
                    ok = true,
                    player_id = "100001",
                    game_node = "game",
                    agent_service = "agent_1",
                    game_boot = "boot-game",
                    frames = { login_res },
                }
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        local session = h.connect_client(30, "10.0.0.9:12345")
        local login_frame = protocol.encode_request("LoginReq", {
            token = "alice:999999:sig",
            client_version = "1.0.0",
        }, 1)
        h.service:_on_message(session.fd, login_frame, "binary")

        -- 并发 EchoReq 收到 BUSY，确认成功后先发 LoginRes 再按序释放 authing 期间暂存的推送
        assert.are.equal(3, #h.state.sent_frames)
        local busy_frame = protocol.decode_frame(h.state.sent_frames[1].frame)
        assert.are.equal(game_error.BUSY, busy_frame.code)
        assert.are.equal(2, busy_frame.seq)

        local res_frame = protocol.decode_frame(h.state.sent_frames[2].frame)
        assert.are.equal("LoginRes", protocol.name_of(res_frame.id))
        assert.are.equal(1, res_frame.seq)

        local push_frame = protocol.decode_frame(h.state.sent_frames[3].frame)
        assert.are.equal("NoticePush", protocol.name_of(push_frame.id))
        assert.are.equal(1, push_frame.sid)
        assert.are.equal("online", session.state)
        assert.are.equal("100001", session.player_id)
        assert.are.equal("agent_1", session.agent_service)

        -- 在线后转发业务请求给 @agent_1:client（精确核对 8 参数契约）
        local echo_payload = protocol.encode_payload("EchoReq", { message = "hello" })
        local echo_frame = protocol.encode_request("EchoReq", { message = "hello" }, 3)
        h.service:_on_message(session.fd, echo_frame, "binary")
        assert.are.equal(1, #h.state.rpc_sends)
        local send_rec = h.state.rpc_sends[1]
        assert.are.equal("game", send_rec.target.node)
        assert.are.equal("@agent_1", send_rec.target.service)
        assert.are.equal("client", send_rec.method)
        assert.are.equal("100001", send_rec.args[1])
        assert.are.equal("gate", send_rec.args[2])
        assert.are.equal("gate", send_rec.args[3])
        assert.are.equal(h.service.boot_id, send_rec.args[4])
        assert.are.equal(session.session_id, send_rec.args[5])
        assert.are.equal(protocol.id_of("EchoReq"), send_rec.args[6])
        assert.are.equal(3, send_rec.args[7])
        assert.are.equal(echo_payload, send_rec.args[8])
    end)

    it("登录失败回退到 connected 允许重试；鉴权途中掉线时发送补偿 disconnect", function()
        local mode = "reject"
        local h
        h = setup_gate({
            rpc_call_handler = function(_, _, req)
                if mode == "reject" then
                    return base_error.succ, {
                        ok = false,
                        code = game_error.UNAUTHORIZED,
                        error = "bad token",
                    }
                end
                -- 模拟客户端在 rpc.call(@login) 期间掉线
                h.service:_cleanup_session(40, h.service.sessions_by_id[req.session_id], true)
                return base_error.succ, {
                    ok = true,
                    player_id = "100002",
                    game_node = "game",
                    agent_service = "agent_2",
                    game_boot = "boot-game",
                    frames = {
                        protocol.encode_response("LoginRes", {
                            player_id = "100002",
                            resume_token = "rt",
                            server_version = "0.1.0",
                            server_time = 1000,
                            maintain_at = 0,
                        }, req.seq, 0),
                    },
                }
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        local session = h.connect_client(40)
        h.service:_on_message(40, protocol.encode_request("LoginReq", { token = "bad" }, 1), "binary")
        assert.are.equal("connected", session.state)
        local err_frame = protocol.decode_frame(h.state.sent_frames[1].frame)
        assert.are.equal(game_error.UNAUTHORIZED, err_frame.code)
        assert.are.equal(1, err_frame.seq)
        assert.are.equal(0, #h.state.rpc_sends)

        -- 重试登录但在途中掉线：必须发送补偿 disconnect
        mode = "mid_disconnect"
        h.service:_on_message(40, protocol.encode_request("LoginReq", { token = "ok" }, 2), "binary")
        assert.is_true(session.closed)
        assert.are.equal(0, h.service.active_count)
        assert.are.equal(1, #h.state.rpc_sends)
        local comp = h.state.rpc_sends[1]
        assert.are.equal("game", comp.target.node)
        assert.are.equal("@agent_2", comp.target.service)
        assert.are.equal("disconnect", comp.method)
        assert.are.equal("100002", comp.args[1])
        assert.are.equal("gate", comp.args[2])
        assert.are.equal("gate", comp.args[3])
        assert.are.equal(h.service.boot_id, comp.args[4])
        assert.are.equal(session.session_id, comp.args[5])
    end)

    it("ReconnectReq 通过 game.route.locate 路由到目标 game 节点", function()
        local h = setup_gate({
            config = {
                topology = { game_nodes = { "game_1", "game_2" }, agents_per_game = 2 },
                cluster = {
                    peers = {
                        game = "127.0.0.1:19002",
                        game_1 = "127.0.0.1:19012",
                        game_2 = "127.0.0.1:19022",
                    },
                },
            },
            rpc_call_handler = function(target, method, req)
                return base_error.succ, {
                    ok = true,
                    player_id = req.player_id,
                    game_node = target.node,
                    agent_service = "agent_1",
                    game_boot = "boot-" .. target.node,
                    frames = {
                        protocol.encode_response("ReconnectRes", {
                            player_id = req.player_id,
                            resume_token = "resume-new",
                            server_time = 1000,
                            head_sid = 42,
                        }, req.seq, 0),
                    },
                }
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        local expected_node = route.locate("100099", h.cfg.topology)
        local session = h.connect_client(50)
        local frame = protocol.encode_request("ReconnectReq", {
            player_id = "100099",
            resume_token = "resume-xyz",
            last_sid = 42,
        }, 5)
        h.service:_on_message(50, frame, "binary")

        assert.are.equal(1, #h.state.rpc_calls)
        local call = h.state.rpc_calls[1]
        assert.are.equal(expected_node, call.target.node)
        assert.are.equal("@login", call.target.service)
        assert.are.equal("reconnect", call.method)
        assert.are.equal("100099", call.args[1].player_id)
        assert.are.equal("resume-xyz", call.args[1].resume_token)
        assert.are.equal(42, call.args[1].last_sid)
        assert.are.equal("online", session.state)
        assert.are.equal(expected_node, session.game_node)
    end)

    it("远端 kick 校验 gate_boot 且异步关闭连接；1s 扫描处理登录/空闲超时与慢消费者告警", function()
        local h = setup_gate({
            defer_forks = true,
            config = {
                gate = {
                    ws = {
                        login_timeout_sec = 10,
                        idle_timeout_sec = 30,
                    },
                },
            },
        })
        finally(function()
            h.scope:restore()
        end)

        -- s1: 远端 kick 测试（不阻塞调用 websocket.close）
        local s1 = h.connect_client(60)
        s1:begin_auth(100)
        s1:bind_online("100010", "game", "agent_1", 100)

        local kick_frame = protocol.encode_push("KickPush", {
            reason = game_error.KICK_DUPLICATE_LOGIN,
            fatal = true,
            message = "duplicate",
        }, 0)
        assert.is_false(h.service:kick({}, "stale-boot", s1.session_id, kick_frame, "KICK_DUPLICATE_LOGIN"))
        assert.is_false(s1.closed)

        assert.is_true(h.service:kick({}, h.service.boot_id, s1.session_id, kick_frame, "KICK_DUPLICATE_LOGIN"))
        assert.is_true(s1.closed)
        assert.are.equal(0, #h.state.ws_closes)
        assert.are.equal(1, #h.state.deferred_forks)
        assert.are.equal(0, #h.state.rpc_sends)
        h.flush_forks()
        assert.are.equal(1, #h.state.ws_closes)

        -- s2: 登录超时；s3: 在线空闲超时
        local s2 = h.connect_client(61)
        local s3 = h.connect_client(62)
        s3:begin_auth(100)
        s3:bind_online("100011", "game", "agent_2", 100)

        h.state.now = 110
        h.service:_on_timeout_scan()
        assert.is_true(s2.closed)
        assert.is_false(s3.closed)
        assert.are.equal(1, #h.state.ws_closes) -- 扫描期间绝不同步调 websocket.close
        h.flush_forks()
        assert.are.equal(2, #h.state.ws_closes)

        h.state.now = 131
        h.service:_on_timeout_scan()
        assert.is_true(s3.closed)
        assert.are.equal(1, #h.state.rpc_sends)
        assert.are.equal("disconnect", h.state.rpc_sends[1].method)
        assert.are.equal("100011", h.state.rpc_sends[1].args[1])
        h.flush_forks()

        -- s4: 通过 websocket handle.warning 触发慢消费者（按 Skynet ws_obj 结构传参）
        local s4_captured
        h.state.ws_accept_handler = function(fd, handle)
            handle.connect(fd)
            handle.handshake(fd, {}, "/ws")
            s4_captured = h.service.sessions_by_fd[fd]
            s4_captured:begin_auth(131)
            s4_captured:bind_online("100012", "game", "agent_1", 131)
            handle.warning({ id = fd }, 2048)
            return true
        end
        h.service:_on_tcp_accept(63, "10.0.0.6:33333")
        h.flush_forks()
        assert.is_true(s4_captured.closed)
        assert.are.equal(63, h.state.socket_shutdowns[1])
        assert.are.equal(2, #h.state.rpc_sends)
        assert.are.equal(1, h.service.kicks_total.KICK_SLOW_CONSUMER)
    end)

    it("探活连续失败标记不健康并触发重连，game_boot 变更踢出对应节点玩家", function()
        local ping_mode = "fail"
        local remote_boot = "boot-v1"
        local topo_match = true
        local h
        h = setup_gate({
            config = {
                gate = { liveness = { ping_interval_sec = 5, fail_threshold = 3 } },
            },
            rpc_call_handler = function(target, method, gate_node, gate_service, gate_boot, topo_hash)
                if method == "ping" then
                    assert.are.equal("game", target.node)
                    assert.are.equal("@login", target.service)
                    assert.are.equal("gate", gate_node)
                    assert.are.equal("gate", gate_service)
                    assert.are.equal(h.service.boot_id, gate_boot)
                    assert.are.equal(route.topology_hash(h.cfg.topology), topo_hash)
                    if ping_mode == "fail" then
                        return base_error.timeout
                    end
                    return base_error.succ, {
                        game_node = "game",
                        game_boot = remote_boot,
                        topology_hash = topo_match and topo_hash or "deadbeef",
                        topology_match = topo_match,
                        server_time = 1000,
                    }
                end
                return base_error.succ, { ok = true }
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        local s1 = h.connect_client(70)
        s1:begin_auth(100)
        s1:bind_online("100020", "game", "agent_1", 100)

        -- 失败 #1 与 #2（timeout）：不误拆健康集群连接，也尚不标记不健康
        h.service:_probe_game_node("game")
        h.service:_probe_game_node("game")
        assert.are.equal(0, #h.state.reconnects)
        assert.are.equal(0, #h.state.invalidates)
        assert.is_false(s1.closed)
        assert.is_true(h.service.game_liveness.game.healthy)

        -- 失败 #3：达到阈值，标记不健康并触发 reconnect + invalidate（不因短暂网络抖动批量踢出既有在线连接）
        h.service:_probe_game_node("game")
        assert.is_false(h.service.game_liveness.game.healthy)
        assert.is_false(s1.closed)
        assert.are.equal(1, #h.state.reconnects)
        assert.are.equal(1, #h.state.invalidates)
        assert.are.equal(0, #h.state.rpc_sends)

        -- 不健康期间新登录返回 503
        local s2 = h.connect_client(71)
        h.service:_on_message(71, protocol.encode_request("LoginReq", { token = "x" }, 1), "binary")
        local busy_frame = protocol.decode_frame(h.state.sent_frames[1].frame)
        assert.are.equal(game_error.SERVER_BUSY, busy_frame.code)

        -- 恢复后遇到 topology_match=false 时隔离不健康并立即踢出既有在线会话 s1；
        -- 恢复匹配后记录 boot-v1，boot 变为 boot-v2（确认 game 重启）时再踢出新在线会话 s2
        ping_mode = "ok"
        topo_match = false
        h.service:_probe_game_node("game")
        assert.is_false(h.service.game_liveness.game.healthy)
        assert.is_true(h.service.game_liveness.game.topology_mismatch)
        assert.is_true(s1.closed)
        assert.is_true(#h.state.warnings > 0)

        topo_match = true
        h.service:_probe_game_node("game")
        assert.is_true(h.service.game_liveness.game.healthy)
        assert.is_false(h.service.game_liveness.game.topology_mismatch)
        assert.are.equal("boot-v1", h.service.game_liveness.game.game_boot)

        s2:begin_auth(105)
        s2:bind_online("100021", "game", "agent_1", 105)
        remote_boot = "boot-v2"
        h.service:_probe_game_node("game")
        assert.is_true(s1.closed)
        assert.is_true(s2.closed)
        assert.are.equal(0, #h.state.rpc_sends)
        assert.are.equal(2, h.service.kicks_total.KICK_SERVER_RESTARTED)
        local kick1 = protocol.decode_payload("KickPush", protocol.decode_frame(h.state.sent_frames[2].frame).payload)
        assert.are.equal(game_error.KICK_SERVER_RESTARTED, kick1.reason)
        assert.is_false(kick1.fatal)
    end)

    it("websocket.accept 异常退出无条件清理会话并通知 agent；关服与指标符合契约", function()
        local accept_mode = "oversized"
        local h
        h = setup_gate({
            defer_forks = true,
            config = {
                gate = { ws = { max_connections = 2 } },
            },
            ws_accept_handler = function(fd, handle)
                handle.connect(fd)
                if accept_mode == "bad_path" then
                    local ok, err = pcall(handle.handshake, fd, {}, "/wrong")
                    assert.is_false(ok)
                    return false, err
                end
                handle.handshake(fd, {}, "/ws")
                local s = h.service.sessions_by_fd[fd]
                s:begin_auth(100)
                s:bind_online("100030", "game", "agent_1", 100)
                if accept_mode == "lua_error" then
                    error("unexpected accept crash")
                end
                -- 模拟超过 256KiB 帧错误：Skynet websocket.accept 直接返回 false, err 且不调用 handle.close/error
                return false, "payload_len is too large"
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        -- 场景 1：>256KiB 帧错误返回 false, err 时无条件清理并通知 agent
        h.service:_on_tcp_accept(80, "10.0.0.8:22222")
        h.flush_forks()

        assert.is_nil(h.service.sessions_by_fd[80])
        assert.are.equal(0, h.service.active_count)
        assert.are.equal(1, #h.state.rpc_sends)
        assert.are.equal("disconnect", h.state.rpc_sends[1].method)
        assert.are.equal("100030", h.state.rpc_sends[1].args[1])

        -- 场景 2：非法握手路径被拒绝时无条件清理会话
        accept_mode = "bad_path"
        h.service:_on_tcp_accept(81, "10.0.0.8:22223")
        h.flush_forks()
        assert.is_nil(h.service.sessions_by_fd[81])
        assert.are.equal(0, h.service.active_count)

        -- 场景 3：accept 内部抛出未捕获 Lua 错误时仍无条件清理并通知 agent
        accept_mode = "lua_error"
        h.service:_on_tcp_accept(82, "10.0.0.8:22224")
        h.flush_forks()
        assert.is_nil(h.service.sessions_by_fd[82])
        assert.are.equal(0, h.service.active_count)
        assert.are.equal(2, #h.state.rpc_sends)

        -- 场景 4：超出 max_connections 直接通过 socket.close_fd 拒绝未 start 的连接
        local s_active = h.connect_client(83)
        s_active:begin_auth(101)
        s_active:bind_online("100031", "game", "agent_2", 101)
        local s_second = h.connect_client(84)
        h.service:_on_tcp_accept(85, "10.0.0.8:22225")
        assert.are.equal(85, h.state.socket_close_fds[1])
        assert.is_nil(h.service.sessions_by_fd[85])

        -- 指标导出与非阻塞关服
        local families = h.service:metrics(".ws_gate")
        local by_name = {}
        for _, f in ipairs(families) do
            by_name[f.name] = f
        end
        assert.are.equal(2, by_name.gate_connections_active.samples[1].value)
        assert.is_not_nil(by_name.gate_frames_in_total)
        assert.is_not_nil(by_name.gate_frames_out_total)
        assert.is_not_nil(by_name.gate_kicks_total)
        assert.is_not_nil(by_name.gate_errors_total)

        assert.is_true(h.service:close())
        assert.is_true(h.state.timer_closed)
        assert.are.equal(1, h.state.socket_closes[1])
        assert.is_true(s_active.closed)
        assert.is_true(s_second.closed)
        assert.are.equal(0, #h.state.ws_closes) -- 关服绝不同步阻塞在 websocket.close
        assert.are.equal(2, h.service.kicks_total.KICK_GATE_SHUTDOWN)
        local shut_kick = protocol.decode_payload(
            "KickPush",
            protocol.decode_frame(h.state.sent_frames[#h.state.sent_frames].frame).payload
        )
        assert.are.equal(game_error.KICK_GATE_SHUTDOWN, shut_kick.reason)
        assert.is_false(shut_kick.fatal)
        h.flush_forks()
        assert.are.equal(2, #h.state.ws_closes)
    end)

    it("ws_gate:metrics() O(1) 非让出导出全部 5 项有界基数指标并收敛非法标签", function()
        local h = setup_gate({
            config = {
                gate = {
                    ws = {
                        max_frame_bytes = 64,
                        rate_capacity = 2,
                        rate_per_sec = 0,
                        max_violations = 2,
                    },
                },
            },
            rpc_call_handler = function()
                -- 返回未知数值错误码，验证 gate_errors_total 收敛为 UNKNOWN
                return base_error.succ, {
                    ok = false,
                    code = 999999,
                    error = "unknown remote error",
                }
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        -- 触发 UNAUTHORIZED、UNKNOWN（登录返回未知码）、RATE_LIMITED 错误
        local s1 = h.connect_client(90)
        h.service:_on_message(90, protocol.encode_request("EchoReq", { message = "hi" }, 1), "binary")
        h.service:_on_message(90, protocol.encode_request("LoginReq", { token = "tok" }, 2), "binary")
        h.service:_on_message(90, protocol.encode_request("PingReq", { client_time = 1 }, 3), "binary")

        -- 触发 PAYLOAD_TOO_LARGE + BAD_REQUEST 并引发 KICK_PROTOCOL_ERROR
        local s2 = h.connect_client(91)
        h.service:_on_message(91, string.rep("x", 65), "binary")
        h.service:_on_message(91, "not-binary", "text")
        assert.is_true(s2.closed)

        -- 远端 kick：已知名称、整数错误码、原始不受信任字符串（必须收敛为 UNKNOWN，禁止高基数泄漏）
        local s3 = h.connect_client(92)
        local s4 = h.connect_client(93)
        local s5 = h.connect_client(94)
        assert.is_true(h.service:kick({}, h.service.boot_id, s3.session_id, nil, "KICK_BANNED"))
        assert.is_true(h.service:kick({}, h.service.boot_id, s4.session_id, nil, game_error.KICK_ADMIN))
        assert.is_true(h.service:kick({}, h.service.boot_id, s5.session_id, nil, "raw_untrusted_player_100001"))

        local families = h.service:metrics(".ws_gate")
        local by_name = {}
        for _, f in ipairs(families) do
            by_name[f.name] = f
        end

        assert.are.equal("gauge", by_name.gate_connections_active.type)
        assert.are.equal(1, by_name.gate_connections_active.samples[1].value)
        assert.are.equal("counter", by_name.gate_frames_in_total.type)
        assert.are.equal(5, by_name.gate_frames_in_total.samples[1].value)
        assert.are.equal("counter", by_name.gate_frames_out_total.type)
        assert.are.equal(6, by_name.gate_frames_out_total.samples[1].value)

        local kicks = {}
        for _, sample in ipairs(by_name.gate_kicks_total.samples) do
            kicks[sample.labels.reason] = sample.value
        end
        assert.are.same({
            KICK_PROTOCOL_ERROR = 1,
            KICK_BANNED = 1,
            KICK_ADMIN = 1,
            UNKNOWN = 1,
        }, kicks)
        assert.is_nil(kicks.raw_untrusted_player_100001)

        local errors = {}
        for _, sample in ipairs(by_name.gate_errors_total.samples) do
            errors[sample.labels.code] = sample.value
        end
        assert.are.same({
            UNAUTHORIZED = 1,
            UNKNOWN = 1,
            RATE_LIMITED = 1,
            PAYLOAD_TOO_LARGE = 1,
            BAD_REQUEST = 1,
        }, errors)

        local rendered = Metrics.render(families)
        assert.is_truthy(rendered:find("# TYPE gate_connections_active gauge", 1, true))
        assert.is_truthy(rendered:find("# TYPE gate_frames_in_total counter", 1, true))
        assert.is_truthy(rendered:find("# TYPE gate_frames_out_total counter", 1, true))
        assert.is_truthy(rendered:find("# TYPE gate_kicks_total counter", 1, true))
        assert.is_truthy(rendered:find("# TYPE gate_errors_total counter", 1, true))
        assert.is_nil(rendered:find("raw_untrusted_player_100001", 1, true))
        assert.is_false(s1.closed)
    end)

    it("ReconnectReq 鉴权途中底层 socket 断开、关服途中鉴权返回与 RPC 超时均正确补偿且无状态泄漏", function()
        local mode = "reconnect_socket_down"
        local h
        h = setup_gate({
            rpc_call_handler = function(_target, method, req)
                if mode == "reconnect_socket_down" then
                    assert.are.equal("reconnect", method)
                    -- 模拟底层 socket 已断开但尚未进入 _cleanup_session 回调的竞态窗口
                    h.state.socket_disconnected[101] = true
                    return base_error.succ, {
                        ok = true,
                        player_id = req.player_id,
                        game_node = "game",
                        agent_service = "agent_1",
                        game_boot = "boot-game",
                        frames = {
                            protocol.encode_response("ReconnectRes", {
                                player_id = req.player_id,
                                resume_token = "tok-2",
                                server_time = 1000,
                                head_sid = 2,
                            }, req.seq, 0),
                        },
                    }
                end
                if mode == "login_rpc_timeout" then
                    return base_error.timeout
                end
                if mode == "login_during_close" then
                    h.service:close()
                    return base_error.succ, {
                        ok = true,
                        player_id = "100042",
                        game_node = "game",
                        agent_service = "agent_2",
                        game_boot = "boot-game",
                        frames = {
                            protocol.encode_response("LoginRes", {
                                player_id = "100042",
                                resume_token = "tok-3",
                                server_version = "0.1.0",
                                server_time = 1000,
                                maintain_at = 0,
                            }, req.seq, 0),
                        },
                    }
                end
                return base_error.succ, { ok = true }
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        -- 1. ReconnectReq 鉴权途中底层 socket 断开 -> 清理会话并发送补偿 disconnect
        local s1 = h.connect_client(101)
        h.service:_on_message(
            101,
            protocol.encode_request("ReconnectReq", {
                player_id = "100040",
                resume_token = "tok-1",
                last_sid = 2,
            }, 1),
            "binary"
        )
        assert.is_true(s1.closed)
        assert.is_nil(h.service.sessions_by_fd[101])
        assert.are.equal(0, h.service.active_count)
        assert.are.equal(1, #h.state.rpc_sends)
        local comp1 = h.state.rpc_sends[1]
        assert.are.equal("disconnect", comp1.method)
        assert.are.equal("@agent_1", comp1.target.service)
        assert.are.equal("100040", comp1.args[1])
        assert.are.equal(s1.session_id, comp1.args[5])

        -- 2. LoginReq 期间 RPC 超时 -> 不触发同步/异步 reconnect，轮换 session_id 隔离迟到下发/自踢，回退 connected + 返回 SERVER_BUSY
        mode = "login_rpc_timeout"
        local s2 = h.connect_client(102)
        local s2_old_id = s2.session_id
        h.service:_on_message(102, protocol.encode_request("LoginReq", { token = "tok-2" }, 2), "binary")
        assert.are.equal("connected", s2.state)
        assert.are.equal(1000, h.state.rpc_calls[2].timeout_ticks)
        assert.is_true(s2.session_id > s2_old_id)
        assert.is_nil(h.service.sessions_by_id[s2_old_id])
        assert.are.equal(s2, h.service.sessions_by_id[s2.session_id])
        assert.are.equal(1, h.service.active_count)
        assert.are.same({}, h.state.invalidates)
        assert.are.same({}, h.state.reconnects)
        local busy_frame = protocol.decode_frame(h.state.sent_frames[1].frame)
        assert.are.equal(game_error.SERVER_BUSY, busy_frame.code)
        assert.are.equal(2, busy_frame.seq)
        assert.are.equal(1, #h.state.rpc_sends)

        -- 旧 session_id 的迟到 LoginRes 与 KICK_DUPLICATE_LOGIN 绝不会命中或误踢当前连接
        local late_login_res = protocol.encode_response("LoginRes", {
            player_id = "100041",
            resume_token = "late-tok",
            server_version = "0.1.0",
            server_time = 1000,
            maintain_at = 0,
        }, 2, 0)
        assert.is_true(h.service:deliver({}, h.service.boot_id, {
            { session_id = s2_old_id, frame = late_login_res },
        }))
        assert.are.equal(1, #h.state.sent_frames)
        local late_kick = protocol.encode_push("KickPush", {
            reason = game_error.KICK_DUPLICATE_LOGIN,
            fatal = true,
            message = "duplicate",
        }, 0)
        assert.is_false(h.service:kick({}, h.service.boot_id, s2_old_id, late_kick, "KICK_DUPLICATE_LOGIN"))
        assert.is_false(s2.closed)
        assert.are.equal("connected", s2.state)

        -- 3. LoginReq 鉴权期间 gate 执行 close() -> 必须补偿 disconnect 且不得绑定 online
        mode = "login_during_close"
        local s3 = h.connect_client(103)
        h.service:_on_message(103, protocol.encode_request("LoginReq", { token = "tok-3" }, 3), "binary")
        assert.is_true(h.service.closing)
        assert.is_true(s3.closed)
        assert.are.equal(0, h.service.active_count)
        local found_comp = false
        for i = 1, #h.state.rpc_sends do
            local rec = h.state.rpc_sends[i]
            if rec.method == "disconnect" and rec.args[1] == "100042" and rec.args[5] == s3.session_id then
                found_comp = true
                assert.are.equal("@agent_2", rec.target.service)
            end
        end
        assert.is_true(found_comp)
    end)

    it("ws_gate:init() 期间并发 close() 不会在 socket.start() 产生死锁且安全回收监听句柄", function()
        -- 场景 1：close() 发生在 socket.start() 让出期间 -> close() 不提前关闭未启动 listen_id，init() 返回后自行关闭并报错
        local start_saw_listen_id = nil
        local close_socket_count_during_start = nil

        assert.is_true(protobuf.load("../../proto"))
        protocol.reset()
        game_error.reset()
        local cfg = make_config()
        local socket_closes = {}
        local socket_close_fds = {}
        local timers_created = 0
        local FakeTimer = {}
        FakeTimer.__index = FakeTimer
        function FakeTimer:new()
            timers_created = timers_created + 1
            return setmetatable({}, FakeTimer)
        end

        function FakeTimer:every()
            return 1
        end

        function FakeTimer:close() end

        local service_ref
        local mode = "close_during_start"
        local scope = Scope.new({
            skynet = {
                now = function()
                    return 10000
                end,
                time = function()
                    return 1700000000
                end,
                fork = function(fn)
                    fn()
                end,
                timeout = function() end,
                error = function() end,
            },
            ["skynet.socket"] = {
                listen = function()
                    if mode == "close_during_listen" then
                        service_ref:close()
                    end
                    return 77
                end,
                start = function(fd)
                    start_saw_listen_id = service_ref.listen_id
                    if mode == "start_fail" then
                        return nil, "start failed"
                    end
                    if mode == "close_during_start" then
                        service_ref:close()
                        close_socket_count_during_start = #socket_closes
                    end
                    return fd
                end,
                close = function(fd)
                    socket_closes[#socket_closes + 1] = fd
                end,
                close_fd = function(fd)
                    if mode == "close_during_listen" then
                        -- 模拟 Skynet socket.listen() 已登记 socket_pool[id]，close_fd 触发断言
                        error("Use socket.close instead")
                    end
                    socket_close_fds[#socket_close_fds + 1] = fd
                end,
                shutdown = function() end,
                disconnected = function()
                    return false
                end,
            },
            ["http.websocket"] = {
                accept = function()
                    return true
                end,
                write = function() end,
                close = function() end,
                is_close = function()
                    return false
                end,
            },
            ["skynet.cluster"] = {
                register = function() end,
            },
            ["network.rpc"] = {
                call = function()
                    return base_error.succ, { ok = true }
                end,
                call_timeout = function()
                    return base_error.succ, { ok = true }
                end,
                send = function()
                    return base_error.succ
                end,
                invalidate = function() end,
            },
            ["network.nodes"] = {
                reconnect = function()
                    return true
                end,
            },
            ["helper.protobuf"] = {
                attach = function() end,
                encode = protobuf.encode,
                decode = protobuf.decode,
            },
            ["helper.timer"] = FakeTimer,
            ["etc.cfg"] = cfg,
            log = {
                debug = function() end,
                info = function() end,
                warn = function() end,
                error = function() end,
                failure = function() end,
            },
            ws_gate = false,
        })
        finally(function()
            scope:restore()
        end)

        local Gate = require("ws_gate")
        service_ref = Gate:new()
        assert.error_matches(function()
            service_ref:init()
        end, "启动期间已关闭")
        assert.is_nil(start_saw_listen_id)
        assert.are.equal(0, close_socket_count_during_start)
        assert.are.same({ 77 }, socket_closes)
        assert.is_nil(service_ref.listen_id)
        assert.are.equal(0, timers_created)

        -- 场景 2：close() 发生在 socket.listen() 让出期间 -> close_fd 因 socket_pool 已登记抛错后自动回退 socket.close，不进入 socket.start()
        mode = "close_during_listen"
        socket_closes = {}
        socket_close_fds = {}
        start_saw_listen_id = "not_called"
        service_ref = Gate:new()
        assert.error_matches(function()
            service_ref:init()
        end, "启动期间已关闭")
        assert.are.equal("not_called", start_saw_listen_id)
        assert.are.same({ 77 }, socket_closes)
        assert.are.same({}, socket_close_fds)
        assert.is_nil(service_ref.listen_id)
        assert.are.equal(0, timers_created)

        -- 场景 3：socket.start() 失败返回 nil, err -> 经 close_fd 清理未启动句柄并抛错
        mode = "start_fail"
        socket_closes = {}
        socket_close_fds = {}
        service_ref = Gate:new()
        assert.error_matches(function()
            service_ref:init()
        end, "启动监听失败")
        assert.are.same({}, socket_closes)
        assert.are.same({ 77 }, socket_close_fds)
        assert.is_nil(service_ref.listen_id)
        assert.are.equal(0, timers_created)
    end)

    it("ReconnectReq 超时轮换 session_id；call_fail 与探活采用异步单飞重连且在线 PingReq 转发给 agent", function()
        local rpc_mode = "reconnect_timeout"
        local h
        h = setup_gate({
            defer_forks = true,
            config = {
                gate = {
                    ws = { login_timeout_sec = 2 },
                    liveness = { ping_interval_sec = 5, fail_threshold = 2 },
                },
            },
            rpc_call_handler = function(_target, method, req)
                if method == "ping" then
                    return base_error.timeout
                end
                if rpc_mode == "reconnect_timeout" then
                    return base_error.timeout
                end
                if rpc_mode == "reconnect_timeout_closed" then
                    h.service:_cleanup_session(202, h.service.sessions_by_id[req.session_id], true)
                    return base_error.timeout
                end
                if rpc_mode == "login_call_fail" then
                    return base_error.call_fail
                end
                return base_error.succ, {
                    ok = true,
                    player_id = "100201",
                    game_node = "game",
                    agent_service = "agent_1",
                    game_boot = "boot-game",
                    frames = {
                        protocol.encode_response("LoginRes", {
                            player_id = "100201",
                            resume_token = "rt-201",
                            server_version = "0.1.0",
                            server_time = 1000,
                            maintain_at = 0,
                        }, req.seq, 0),
                    },
                }
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        -- 1. login_timeout_sec = 2 时 auth call_timeout 保底 300 ticks；ReconnectReq 超时轮换 session_id 且不重连
        local s1 = h.connect_client(201)
        local s1_old_id = s1.session_id
        h.service:_on_message(
            201,
            protocol.encode_request("ReconnectReq", {
                player_id = "100200",
                resume_token = "rt-1",
                last_sid = 1,
            }, 1),
            "binary"
        )
        assert.are.equal(300, h.state.rpc_calls[1].timeout_ticks)
        assert.are.equal("connected", s1.state)
        assert.is_true(s1.session_id > s1_old_id)
        assert.is_nil(h.service.sessions_by_id[s1_old_id])
        assert.are.equal(s1, h.service.sessions_by_id[s1.session_id])
        assert.are.same({}, h.state.reconnects)
        assert.are.same({}, h.state.invalidates)
        assert.are.equal(0, #h.state.deferred_forks)
        -- ReconnectReq 超时已知目标玩家与 agent，主动发送四元组补偿 disconnect 清理可能迟到的绑定
        assert.are.equal(1, #h.state.rpc_sends)
        assert.are.equal("disconnect", h.state.rpc_sends[1].method)
        assert.are.equal("100200", h.state.rpc_sends[1].args[1])
        assert.are.equal(s1_old_id, h.state.rpc_sends[1].args[5])

        -- 2. ReconnectReq 超时且客户端在途断连时会话正常关闭
        rpc_mode = "reconnect_timeout_closed"
        local s2 = h.connect_client(202)
        h.service:_on_message(
            202,
            protocol.encode_request("ReconnectReq", {
                player_id = "100200",
                resume_token = "rt-2",
                last_sid = 2,
            }, 2),
            "binary"
        )
        assert.is_true(s2.closed)

        -- 3. LoginReq 遇 call_fail：先回 SERVER_BUSY，仅异步单飞触发一次 invalidate + reconnect
        rpc_mode = "login_call_fail"
        local s3 = h.connect_client(203)
        local s4 = h.connect_client(204)
        h.service:_on_message(203, protocol.encode_request("LoginReq", { token = "t3" }, 3), "binary")
        h.service:_on_message(204, protocol.encode_request("LoginReq", { token = "t4" }, 4), "binary")
        assert.are.equal("connected", s3.state)
        assert.are.equal("connected", s4.state)
        -- 错误帧已同步发送，且重连尚未同步阻塞执行，两次并发 call_fail 仅入队一个单飞协程
        assert.are.equal(3, #h.state.sent_frames)
        assert.are.equal(0, #h.state.reconnects)
        assert.are.equal(0, #h.state.invalidates)
        assert.are.equal(1, #h.state.deferred_forks)
        h.flush_forks()
        assert.are.same({ "game" }, h.state.invalidates)
        assert.are.same({ "game" }, h.state.reconnects)

        -- 重试登录使用轮换后的新 session_id 正常绑定在线，随后在线态 PingReq 转发给 agent（不由 gate 本地拦截）
        rpc_mode = "ok"
        local retry_id = s3.session_id
        h.service:_on_message(203, protocol.encode_request("LoginReq", { token = "t3-ok" }, 5), "binary")
        assert.are.equal("online", s3.state)
        assert.are.equal(retry_id, h.state.rpc_calls[#h.state.rpc_calls].args[1].session_id)

        local frames_before_ping = #h.state.sent_frames
        local sends_before_ping = #h.state.rpc_sends
        h.service:_on_message(203, protocol.encode_request("PingReq", { client_time = 777 }, 6), "binary")
        assert.are.equal(frames_before_ping, #h.state.sent_frames)
        assert.are.equal(sends_before_ping + 1, #h.state.rpc_sends)
        local ping_fwd = h.state.rpc_sends[#h.state.rpc_sends]
        assert.are.equal("client", ping_fwd.method)
        assert.are.equal("100201", ping_fwd.args[1])
        assert.are.equal(protocol.id_of("PingReq"), ping_fwd.args[6])

        -- 4. _probe_game_node 单次 timeout 不提前拆连接；达到 fail_threshold 时标记不健康并异步单飞重连（不踢在线会话）
        h.state.reconnects = {}
        h.state.invalidates = {}
        h.service:_probe_game_node("game")
        assert.is_true(h.service.game_liveness.game.healthy)
        assert.are.equal(0, #h.state.reconnects)
        assert.are.equal(0, #h.state.deferred_forks)

        -- 第二次失败达到 fail_threshold=2：标不健康并入队异步重连；在途期间第三次探活不会重复入队重连
        h.service:_probe_game_node("game")
        assert.is_false(h.service.game_liveness.game.healthy)
        assert.is_false(s3.closed)
        assert.are.equal(0, #h.state.reconnects)
        assert.are.equal(1, #h.state.deferred_forks)
        h.service:_probe_game_node("game")
        assert.are.equal(1, #h.state.deferred_forks)
        h.flush_forks()
        assert.are.same({ "game" }, h.state.invalidates)
        assert.are.same({ "game" }, h.state.reconnects)
    end)

    it("全量鉴权失败轮换 session_id 并记违规、deliver 静默丢弃失联会话、拦截 WS ping 洪泛与单 IP 限连", function()
        local h = setup_gate({
            config = {
                gate = {
                    ws = {
                        max_connections = 10,
                        max_connections_per_ip = 2,
                        rate_capacity = 1,
                        rate_per_sec = 0,
                        max_violations = 2,
                    },
                    liveness = { ping_interval_sec = 5, fail_threshold = 3 },
                },
            },
            rpc_call_handler = function(_target, method)
                if method == "login" then
                    return base_error.succ, { ok = false, code = game_error.UNAUTHORIZED, error = "invalid_signature" }
                end
                if method == "reconnect" then
                    return base_error.succ,
                        { ok = false, code = game_error.INTERNAL_ERROR, error = "agent reconnect rpc failed" }
                end
                if method == "ping" then
                    return base_error.timeout
                end
                return base_error.succ, { ok = true }
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        -- 1. res.ok=false（鉴权失败）也必须轮换 session_id，且连续鉴权失败累计违规直至踢出
        local s1 = h.connect_client(301, "198.51.100.10:1111")
        local sid0 = s1.session_id
        h.service:_on_message(301, protocol.encode_request("LoginReq", { token = "bad" }, 1), "binary")
        assert.are_not.equal(sid0, s1.session_id)
        assert.are.equal(1, s1.violations)
        assert.is_false(s1.closed)

        -- 恢复令牌后再发一次非法登录 -> 第 2 次违规踢出
        s1.bucket.available = 1
        h.service:_on_message(301, protocol.encode_request("LoginReq", { token = "bad2" }, 2), "binary")
        assert.is_true(s1.closed)

        -- 2. ReconnectReq 返回 INTERNAL_ERROR 时轮换 session_id（不依赖补偿 disconnect）
        local s2 = h.connect_client(302, "198.51.100.11:1111")
        local r_sid0 = s2.session_id
        h.service:_on_message(
            302,
            protocol.encode_request("ReconnectReq", { player_id = "100088", resume_token = "rt", last_sid = 0 }, 3),
            "binary"
        )
        assert.are_not.equal(r_sid0, s2.session_id)
        assert.are.equal(0, #h.state.rpc_sends)

        -- 3. deliver 目标会话不存在或 gate_boot 不匹配时静默丢弃（绝不串包或额外发送 RPC）
        local fake_frame = protocol.encode_push("SystemNoticePush", { title = "t", content = "c" }, 1)
        assert.is_true(h.service:deliver({}, h.service.boot_id, {
            { session_id = 99999, frame = fake_frame },
        }))
        assert.is_false(h.service:deliver({}, "stale-boot", {
            { session_id = s2.session_id, frame = fake_frame },
        }))
        assert.are.equal(0, #h.state.rpc_sends)

        -- 4. 单次 ping 超时不拆健康集群通道（不调 reconnect）
        h.state.reconnects = {}
        h.service:_probe_game_node("game")
        assert.are.equal(0, #h.state.reconnects)

        -- 5. WS 原生 ping 洪泛受限流与违规踢出保护
        local s3 = h.connect_client(303, "198.51.100.12:1111")
        h.service:_on_ws_ping(303) -- 消耗 1 个令牌
        h.service:_on_ws_ping(303) -- 限流违规 #1
        assert.is_false(s3.closed)
        h.service:_on_ws_ping(303) -- 限流违规 #2 -> 踢出
        assert.is_true(s3.closed)

        -- 6. 单 IP 连接上限（max_connections_per_ip = 2）拒绝第 3 条同 IP 连接
        local _ip1 = h.connect_client(304, "198.51.100.20:1001")
        local _ip2 = h.connect_client(305, "198.51.100.20:1002")
        assert.error_matches(function()
            h.connect_client(306, "198.51.100.20:1003")
        end, "per%-ip")
    end)

    it("gate/src/main.lua 先执行 nodes.open 再启动 ws_gate 与 admin", function()
        local events = {}
        local fake_cfg = {
            protocol = { schema_dir = "../../proto" },
            cluster = { port = 19001 },
            admin = { enabled = true },
        }
        local fake_instance = {
            launch = function(_, name, count, _params, reg_name)
                events[#events + 1] = string.format("launch:%s:%d:%s", name, count, tostring(reg_name))
            end,
        }
        local scope = Scope.new({
            node = {
                init = function(cb)
                    cb(fake_instance)
                end,
            },
            ["helper.protobuf"] = {
                load = function(dir)
                    events[#events + 1] = "protobuf.load:" .. dir
                end,
            },
            ["game.alert"] = {
                install = function()
                    events[#events + 1] = "alert.install"
                end,
            },
            ["network.nodes"] = {
                open = function(port)
                    events[#events + 1] = "nodes.open:" .. tostring(port)
                end,
            },
            ["etc.cfg"] = fake_cfg,
        })
        finally(function()
            scope:restore()
        end)

        dofile("src/main.lua")
        assert.are.same({
            "protobuf.load:../../proto",
            "launch:alert:1:.alert",
            "alert.install",
            "nodes.open:19001",
            "launch:ws_gate:1:.ws_gate",
            "launch:admin:1:.admin",
        }, events)
    end)

    it("鉴权超时丢弃暂存帧不发矛盾响应、缺少 frames 拒绝绑定、下行写失败立即断连停发", function()
        local mode = "timeout_with_deliver"
        local h
        h = setup_gate({
            defer_forks = true,
            rpc_call_handler = function(_target, _method, req)
                if mode == "timeout_with_deliver" then
                    -- authing 期间若收到 deliver 帧但最终 RPC 超时，暂存帧必须丢弃，客户端只收到一条 503
                    local early_frame = protocol.encode_response("LoginRes", {
                        player_id = "100001",
                        resume_token = "tok-early",
                        server_version = "0.1.0",
                        server_time = 1000,
                        maintain_at = 0,
                    }, req.seq, 0)
                    h.service:deliver({}, req.gate_boot, { { session_id = req.session_id, frame = early_frame } })
                    return base_error.timeout
                end
                if mode == "missing_frames" then
                    return base_error.succ, {
                        ok = true,
                        player_id = "100001",
                        game_node = "game",
                        agent_service = "agent_1",
                        game_boot = "boot-game",
                    }
                end
                if mode == "missing_boot" then
                    local frame = protocol.encode_response("LoginRes", {
                        player_id = "100001",
                        resume_token = "tok-noboot",
                        server_version = "0.1.0",
                        server_time = 1000,
                        maintain_at = 0,
                    }, req.seq, 0)
                    return base_error.succ, {
                        ok = true,
                        player_id = "100001",
                        game_node = "game",
                        agent_service = "agent_1",
                        frames = { frame },
                    }
                end
                if mode == "reconnect_call_fail" then
                    return base_error.call_fail
                end
                return base_error.succ, { ok = false, code = game_error.INTERNAL_ERROR }
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        -- 1. authing 收到 deliver 后 RPC 超时 -> 仅有一条 503 错误帧，绝不出现成功+503 矛盾
        local s1 = h.connect_client(401)
        h.service:_on_message(401, protocol.encode_request("LoginReq", { token = "t1" }, 9), "binary")
        assert.are.equal("connected", s1.state)
        assert.is_nil(s1.pending_deliver)
        assert.are.equal(1, #h.state.sent_frames)
        local f1 = protocol.decode_frame(h.state.sent_frames[1].frame)
        assert.are.equal(9, f1.seq)
        assert.are.equal(game_error.SERVER_BUSY, f1.code)

        -- 2. RPC 返回 ok=true 但缺少 frames -> 拒绝绑定 online，回退 connected 并发送补偿 disconnect
        mode = "missing_frames"
        local s2 = h.connect_client(402)
        local s2_old_id = s2.session_id
        h.service:_on_message(402, protocol.encode_request("LoginReq", { token = "t2" }, 10), "binary")
        assert.are.equal("connected", s2.state)
        assert.is_true(s2.session_id > s2_old_id)
        local f2 = protocol.decode_frame(h.state.sent_frames[2].frame)
        assert.are.equal(10, f2.seq)
        assert.are.equal(game_error.INTERNAL_ERROR, f2.code)
        assert.are.equal(1, #h.state.rpc_sends)
        assert.are.equal("disconnect", h.state.rpc_sends[1].method)
        assert.are.equal(s2_old_id, h.state.rpc_sends[1].args[5])

        -- 3. online deliver 写出第一帧失败时立即断开会话、通知 agent 并停止向该会话写出后续帧
        local s3 = h.connect_client(403)
        s3:begin_auth(100)
        s3:bind_online("100003", "game", "agent_1", 100)
        local write_attempts = 0
        local orig_write = require("http.websocket").write
        require("http.websocket").write = function(fd, frame, msgtype)
            if fd == 403 then
                write_attempts = write_attempts + 1
                error("broken pipe")
            end
            return orig_write(fd, frame, msgtype)
        end
        local p1 = protocol.encode_push("NoticePush", { from_player_id = "sys", message = "m1" }, 1)
        local p2 = protocol.encode_push("NoticePush", { from_player_id = "sys", message = "m2" }, 2)
        h.service:deliver({}, h.service.boot_id, {
            { session_id = s3.session_id, frame = p1 },
            { session_id = s3.session_id, frame = p2 },
        })
        require("http.websocket").write = orig_write
        assert.are.equal(1, write_attempts)
        assert.is_true(s3.closed)
        assert.is_nil(h.service.sessions_by_id[s3.session_id])
        assert.are.equal(2, #h.state.rpc_sends)
        assert.are.equal("disconnect", h.state.rpc_sends[2].method)
        assert.are.equal("100003", h.state.rpc_sends[2].args[1])
        assert.are.equal(1, #h.state.deferred_forks)
        h.flush_forks()
        assert.are.equal(1, #h.state.ws_closes)

        -- 4. authing 暂存队列一旦超限即锁存溢出标志，后续更小的帧也必须拒绝以维持严格 FIFO 前缀
        local s4 = h.connect_client(404)
        assert.is_true(s4:begin_auth(100))
        assert.is_true(s4:enqueue_pending_deliver("1234", 10))
        assert.is_false(s4:enqueue_pending_deliver("1234567", 10))
        assert.is_true(s4.pending_deliver_overflowed)
        assert.is_false(s4:enqueue_pending_deliver("x", 10))
        local taken = s4:take_pending_deliver()
        assert.are.same({ "1234" }, taken)
        assert.is_false(s4.pending_deliver_overflowed)

        -- 5. RPC 返回 ok=true 但缺少 game_boot -> 拒绝绑定 online 并发送补偿 disconnect
        mode = "missing_boot"
        local s5 = h.connect_client(405)
        local s5_old_id = s5.session_id
        local sends_before_nb = #h.state.rpc_sends
        h.service:_on_message(405, protocol.encode_request("LoginReq", { token = "t5" }, 11), "binary")
        assert.are.equal("connected", s5.state)
        assert.is_true(s5.session_id > s5_old_id)
        local f_nb = protocol.decode_frame(h.state.sent_frames[#h.state.sent_frames].frame)
        assert.are.equal(11, f_nb.seq)
        assert.are.equal(game_error.INTERNAL_ERROR, f_nb.code)
        assert.are.equal(sends_before_nb + 1, #h.state.rpc_sends)
        assert.are.equal("disconnect", h.state.rpc_sends[#h.state.rpc_sends].method)
        assert.are.equal(s5_old_id, h.state.rpc_sends[#h.state.rpc_sends].args[5])

        -- 6. ReconnectReq 遇 call_fail 同样发送四元组补偿 disconnect（覆盖 agent 提交后断链场景）
        mode = "reconnect_call_fail"
        local s6 = h.connect_client(406)
        local s6_old_id = s6.session_id
        local sends_before_rcf = #h.state.rpc_sends
        h.service:_on_message(
            406,
            protocol.encode_request("ReconnectReq", {
                player_id = "100006",
                resume_token = "rt-6",
                last_sid = 1,
            }, 12),
            "binary"
        )
        assert.are.equal("connected", s6.state)
        assert.is_true(s6.session_id > s6_old_id)
        assert.are.equal(sends_before_rcf + 1, #h.state.rpc_sends)
        assert.are.equal("disconnect", h.state.rpc_sends[#h.state.rpc_sends].method)
        assert.are.equal("100006", h.state.rpc_sends[#h.state.rpc_sends].args[1])
        assert.are.equal(s6_old_id, h.state.rpc_sends[#h.state.rpc_sends].args[5])
        h.flush_forks()
    end)

    it("多 game 节点健康转交登录不误踢、仅同节点重启踢出，拓扑不一致完整隔离转发与跨节点新绑定", function()
        local boot_by_node = { game = "boot-game-1", game2 = "boot-game2-1" }
        local topo_by_node = { game = true, game2 = true }
        local auth_scenario = "healthy_cross"
        local h
        local pid_on_game, svc_on_game
        local pid_on_game2, svc_on_game2

        h = setup_gate({
            config = {
                topology = { game_nodes = { "game", "game2" }, agents_per_game = 2 },
                cluster = { peers = { game = "127.0.0.1:19002", game2 = "127.0.0.1:19003" } },
            },
            rpc_call_handler = function(target, method, req)
                if method == "ping" then
                    return base_error.succ, {
                        game_node = target.node,
                        game_boot = boot_by_node[target.node],
                        topology_match = topo_by_node[target.node],
                    }
                end
                assert.are.equal("login", method)
                local chosen_pid, chosen_node, chosen_svc, returned_boot
                if auth_scenario == "healthy_same" then
                    chosen_pid, chosen_node, chosen_svc = pid_on_game, "game", svc_on_game
                    returned_boot = boot_by_node.game
                elseif auth_scenario == "healthy_cross" then
                    chosen_pid, chosen_node, chosen_svc = pid_on_game2, "game2", svc_on_game2
                    returned_boot = boot_by_node.game2
                elseif auth_scenario == "target_restart_inflight" then
                    chosen_pid, chosen_node, chosen_svc = pid_on_game2, "game2", svc_on_game2
                    returned_boot = boot_by_node.game2
                    -- 模拟登录在途目标节点 game2 重启并被探活观测到新 boot
                    boot_by_node.game2 = "boot-game2-2"
                    h.service:_probe_game_node("game2")
                elseif auth_scenario == "cold_start_restart" then
                    chosen_pid, chosen_node, chosen_svc = pid_on_game2, "game2", svc_on_game2
                    returned_boot = "boot-game2-old"
                    -- 发起鉴权前尚未探活 game2，在途首次探活返回重启后的新 boot
                    boot_by_node.game2 = "boot-game2-new"
                    h.service:_probe_game_node("game2")
                elseif auth_scenario == "bound_after_restart" then
                    chosen_pid, chosen_node, chosen_svc = pid_on_game2, "game2", svc_on_game2
                    -- 目标节点在 agent 绑定前已完成重启且探活已同步新 boot，returned_boot == current_boot 应正常放行
                    boot_by_node.game2 = "boot-game2-fresh"
                    h.service:_probe_game_node("game2")
                    returned_boot = boot_by_node.game2
                elseif auth_scenario == "restart_before_probe" then
                    chosen_pid, chosen_node, chosen_svc = pid_on_game2, "game2", svc_on_game2
                    -- 目标节点已重启为新 boot，但网关探活缓存仍滞留在旧 boot
                    boot_by_node.game2 = "boot-game2-fast"
                    returned_boot = boot_by_node.game2
                elseif auth_scenario == "route_to_mismatched" then
                    chosen_pid, chosen_node, chosen_svc = pid_on_game2, "game2", svc_on_game2
                    returned_boot = boot_by_node.game2
                end
                local frame = protocol.encode_response("LoginRes", {
                    player_id = chosen_pid,
                    resume_token = "rt-" .. chosen_pid,
                    server_version = "0.1.0",
                    server_time = 1000,
                    maintain_at = 0,
                }, req.seq, 0)
                return base_error.succ, {
                    ok = true,
                    player_id = chosen_pid,
                    game_node = chosen_node,
                    agent_service = chosen_svc,
                    game_boot = returned_boot,
                    frames = { frame },
                }
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        for i = 100001, 100200 do
            local pid = tostring(i)
            local node, svc = route.locate(pid, h.cfg.topology)
            if node == "game" and not pid_on_game then
                pid_on_game, svc_on_game = pid, svc
            elseif node == "game2" and not pid_on_game2 then
                pid_on_game2, svc_on_game2 = pid, svc
            end
            if pid_on_game and pid_on_game2 then
                break
            end
        end
        assert.is_not_nil(pid_on_game)
        assert.is_not_nil(pid_on_game2)

        h.service:_on_liveness_tick()
        assert.are.equal("boot-game-1", h.service.game_liveness.game.game_boot)
        assert.are.equal("boot-game2-1", h.service.game_liveness.game2.game_boot)

        -- 1. A -> B 健康转交登录：两台不同 boot 绝不误踢
        auth_scenario = "healthy_cross"
        local s_cross = h.connect_client(501)
        h.service:_on_message(501, protocol.encode_request("LoginReq", { token = "t" }, 1), "binary")
        assert.are.equal("online", s_cross.state)
        assert.are.equal("game2", s_cross.game_node)
        assert.is_nil(h.service.kicks_total.KICK_SERVER_RESTARTED)

        -- 2. A -> A 健康同节点登录正常在线
        auth_scenario = "healthy_same"
        h.service.rr_cursor = 0
        local s_same = h.connect_client(502)
        h.service:_on_message(502, protocol.encode_request("LoginReq", { token = "t" }, 1), "binary")
        assert.are.equal("online", s_same.state)
        assert.are.equal("game", s_same.game_node)

        -- 3. A -> B 在途目标节点 B 重启 -> 准确触发 KICK_SERVER_RESTARTED
        auth_scenario = "target_restart_inflight"
        h.service.rr_cursor = 0
        local s_restart = h.connect_client(503)
        h.service:_on_message(503, protocol.encode_request("LoginReq", { token = "t" }, 1), "binary")
        assert.are.equal("closed", s_restart.state)
        -- s_cross 也在探活发现 boot-game2-2 时被踢出，加上 s_restart 共 2 次
        assert.are.equal(2, h.service.kicks_total.KICK_SERVER_RESTARTED)

        -- 4. 冷启动首次探活尚未返回，但返回结果中的 game_boot 与探活结果不一致 -> 仍准确踢出
        h.service.game_liveness.game2.game_boot = nil
        auth_scenario = "cold_start_restart"
        h.service.rr_cursor = 0
        local s_cold = h.connect_client(504)
        h.service:_on_message(504, protocol.encode_request("LoginReq", { token = "t" }, 1), "binary")
        assert.are.equal("closed", s_cold.state)
        assert.are.equal(3, h.service.kicks_total.KICK_SERVER_RESTARTED)

        -- 4.5. 目标节点在 agent 绑定前已重启且探活已切到新 boot，returned_boot == current_boot 时绝不误踢
        auth_scenario = "bound_after_restart"
        h.service.rr_cursor = 0
        local s_fresh = h.connect_client(508)
        h.service:_on_message(508, protocol.encode_request("LoginReq", { token = "t" }, 1), "binary")
        assert.are.equal("online", s_fresh.state)
        assert.are.equal("game2", s_fresh.game_node)
        assert.are.equal(3, h.service.kicks_total.KICK_SERVER_RESTARTED)
        h.service:_cleanup_session(508, s_fresh, false)

        -- 4.6. 节点重启且网关尚未到下次定时探活 -> 首次登录发现 boot 失配立即异步探活刷新，下一次登录立刻成功
        auth_scenario = "restart_before_probe"
        h.service.rr_cursor = 0
        local s_fast1 = h.connect_client(509)
        h.service:_on_message(509, protocol.encode_request("LoginReq", { token = "t" }, 1), "binary")
        assert.are.equal("closed", s_fast1.state)
        assert.are.equal("boot-game2-fast", h.service.game_liveness.game2.game_boot)
        assert.are.equal(4, h.service.kicks_total.KICK_SERVER_RESTARTED)
        local s_fast2 = h.connect_client(510)
        h.service:_on_message(510, protocol.encode_request("LoginReq", { token = "t" }, 1), "binary")
        assert.are.equal("online", s_fast2.state)
        assert.are.equal("game2", s_fast2.game_node)
        h.service:_cleanup_session(510, s_fast2, false)

        -- 5. 拓扑不一致（且伴随重启）-> 立即踢出既有会话、阻断残留在线转发，并拦截经健康入口 A 转交至异常节点 B 的新绑定
        local s_on_b = h.connect_client(505)
        s_on_b:begin_auth(100)
        s_on_b:bind_online(pid_on_game2, "game2", svc_on_game2, 100)
        topo_by_node.game2 = false
        boot_by_node.game2 = "boot-game2-badtopo"
        h.service:_probe_game_node("game2")
        assert.is_true(h.service.game_liveness.game2.topology_mismatch)
        assert.are.equal("boot-game2-badtopo", h.service.game_liveness.game2.game_boot)
        assert.is_true(s_on_b.closed)

        -- 即便绕过探活直接存在 online 会话，在 topology_mismatch 下发送业务请求也会被拦截踢出且不转发
        local s_stale_b = h.connect_client(506)
        s_stale_b:begin_auth(100)
        s_stale_b:bind_online(pid_on_game2, "game2", svc_on_game2, 100)
        local sends_before = #h.state.rpc_sends
        h.service:_on_message(506, protocol.encode_request("EchoReq", { message = "blocked" }, 1), "binary")
        assert.is_true(s_stale_b.closed)
        assert.are.equal(sends_before, #h.state.rpc_sends)

        -- 健康入口 game 把新登录路由到拓扑不一致的 game2 -> 拒绝绑定返回 503 并补偿 disconnect
        auth_scenario = "route_to_mismatched"
        local s_new_b = h.connect_client(507)
        local old_sid_b = s_new_b.session_id
        h.service:_on_message(507, protocol.encode_request("LoginReq", { token = "t" }, 7), "binary")
        assert.are.equal("connected", s_new_b.state)
        assert.is_true(s_new_b.session_id > old_sid_b)
        local last_err = protocol.decode_frame(h.state.sent_frames[#h.state.sent_frames].frame)
        assert.are.equal(7, last_err.seq)
        assert.are.equal(game_error.SERVER_BUSY, last_err.code)
        assert.are.equal(sends_before + 1, #h.state.rpc_sends)
        assert.are.equal("disconnect", h.state.rpc_sends[#h.state.rpc_sends].method)
        assert.are.equal("game2", h.state.rpc_sends[#h.state.rpc_sends].target.node)
        assert.are.equal(old_sid_b, h.state.rpc_sends[#h.state.rpc_sends].args[5])
    end)

    it("未登录拒绝 ReadyReq(401)，已鉴权转发 ReadyReq 至 agent，且 ReconnectReq 保持重连帧先于并发推送顺序", function()
        local h
        local reconn_res
        local replay_frame
        local concurrent_push
        h = setup_gate({
            rpc_call_handler = function(_target, method, req)
                if method == "login" then
                    local frame = protocol.encode_response("LoginRes", {
                        player_id = "100321",
                        resume_token = "rt-ready",
                        server_version = "0.1.0",
                        server_time = 1000,
                        maintain_at = 0,
                    }, req.seq, 0)
                    return base_error.succ, {
                        ok = true,
                        player_id = "100321",
                        game_node = "game",
                        agent_service = "agent_1",
                        game_boot = "boot-game",
                        frames = { frame },
                    }
                end
                assert.are.equal("reconnect", method)
                reconn_res = protocol.encode_response("ReconnectRes", {
                    player_id = req.player_id,
                    resume_token = "rt-reconn",
                    server_time = 2000,
                    head_sid = 2,
                }, req.seq, 0)
                replay_frame = protocol.encode_push("NoticePush", {
                    from_player_id = "replay",
                    message = "missed-2",
                }, 2)
                concurrent_push = protocol.encode_push("NoticePush", {
                    from_player_id = "live",
                    message = "concurrent-3",
                }, 3)
                -- 重连 RPC 尚未返回网关时，agent 并发发来实时推送 sid=3 -> 必须暂存并在 ReconnectRes + 重放帧之后写出
                assert.is_true(h.service:deliver({}, h.service.boot_id, {
                    { session_id = req.session_id, frame = concurrent_push },
                }))
                return base_error.succ, {
                    ok = true,
                    player_id = req.player_id,
                    game_node = "game",
                    agent_service = "agent_1",
                    game_boot = "boot-game",
                    frames = { reconn_res, replay_frame },
                }
            end,
        })
        finally(function()
            h.scope:restore()
        end)

        -- 1. 未登录发 ReadyReq -> 401 UNAUTHORIZED
        local s1 = h.connect_client(601)
        h.service:_on_message(s1.fd, protocol.encode_request("ReadyReq", {}, 1), "binary")
        local unauth = protocol.decode_frame(h.state.sent_frames[#h.state.sent_frames].frame)
        assert.are.equal(game_error.UNAUTHORIZED, unauth.code)
        assert.are.equal(1, unauth.seq)

        -- 2. LoginReq 成功后发送 ReadyReq -> 透传至 @agent_1:client
        h.service:_on_message(s1.fd, protocol.encode_request("LoginReq", { token = "alice:999999:sig" }, 2), "binary")
        local sends_before = #h.state.rpc_sends
        h.service:_on_message(s1.fd, protocol.encode_request("ReadyReq", {}, 3), "binary")
        assert.are.equal(sends_before + 1, #h.state.rpc_sends)
        local ready_send = h.state.rpc_sends[#h.state.rpc_sends]
        assert.are.equal("client", ready_send.method)
        assert.are.equal(protocol.id_of("ReadyReq"), ready_send.args[6])
        assert.are.equal(3, ready_send.args[7])

        -- 3. ReconnectReq 严格按序写出：ReconnectRes(sid=0) -> 回放帧(sid=2) -> 并发推送(sid=3)
        local s2 = h.connect_client(602)
        local sent_before = #h.state.sent_frames
        h.service:_on_message(
            s2.fd,
            protocol.encode_request("ReconnectReq", {
                player_id = "100321",
                resume_token = "rt-ready",
                last_sid = 1,
            }, 1),
            "binary"
        )
        assert.are.equal(sent_before + 3, #h.state.sent_frames)
        local f1 = protocol.decode_frame(h.state.sent_frames[sent_before + 1].frame)
        local f2 = protocol.decode_frame(h.state.sent_frames[sent_before + 2].frame)
        local f3 = protocol.decode_frame(h.state.sent_frames[sent_before + 3].frame)
        assert.are.equal("ReconnectRes", protocol.name_of(f1.id))
        assert.are.equal(0, f1.sid)
        assert.are.equal("NoticePush", protocol.name_of(f2.id))
        assert.are.equal(2, f2.sid)
        assert.are.equal("NoticePush", protocol.name_of(f3.id))
        assert.are.equal(3, f3.sid)
    end)

    it("deploy/config 下每份分层配置都能经 gate 真实加载器校验通过", function()
        local p = assert(io.popen('ls -1 ../deploy/config/*.lua', "r"))
        local files = {}
        for line in p:lines() do
            if line ~= "" then
                files[#files + 1] = line
            end
        end
        p:close()
        table.sort(files)
        assert.is_true(#files >= 2)

        local orig_getenv = os.getenv
        local env_map = {}
        finally(function()
            os.getenv = orig_getenv
        end)
        os.getenv = function(key)
            return env_map[key]
        end

        for _, path in ipairs(files) do
            local name = path:match("([^/]+)$")
            env_map = {
                SKYNET_CFG_OVERRIDE = path,
                AREA_ID = "1",
                SERVER_ID = "1",
            }
            local scope = Scope.new({
                skynet = {
                    getenv = function(key)
                        local values = {
                            thread = "4",
                            base_root = "../skynet_base/",
                            skynet_root = "../skynet_base/3rd/skynet/",
                            proto_root = "../../proto/",
                            data_root = "../../data/",
                        }
                        return values[key]
                    end,
                },
                ["etc.cfg.common"] = false,
            })
            local ok, loaded = pcall(game_config.load, schema)
            scope:restore()
            assert.is_true(ok, string.format("gate 加载 %s 失败: %s", name, tostring(loaded)))
            assert.are.equal("gate", loaded.node.name)
            assert.is_false(loaded.auth.required)
            if name == "dev.lua" then
                assert.are.equal("dev", loaded.runtime.env)
                assert.is_false(loaded.gate.ws.trust_proxy)
            elseif name == "prod.lua" then
                assert.are.equal("prod", loaded.runtime.env)
                assert.is_true(loaded.gate.ws.trust_proxy)
            end
        end
    end)
end)
