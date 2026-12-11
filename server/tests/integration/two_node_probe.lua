local skynet = require("skynet")
local httpc = require("http.httpc")
local cjson = require("cjson.safe")
local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local auth = require("game.auth")
local support = require("testkit.support")
local GameClient = require("game_client")

local HTTP_TIMEOUT_TICKS = 500

---@return string
local function load_expected_demo_name()
    local chunk = assert(loadfile("../../data/demo.lua", "t", {}))
    local demo_data = assert(chunk())
    local item = assert(demo_data[1001], "data/demo.lua 缺少条目 1001")
    assert(type(item.name) == "string" and item.name ~= "", "data/demo.lua[1001].name 必须是非空字符串")
    return item.name
end

---@param host string
---@param expected_node string
local function verify_healthz(host, expected_node)
    local status, body = httpc.get(host, "/healthz")
    support.equal(status, 200, "healthz HTTP 状态码应为 200 (" .. host .. ")")
    local decoded = assert(cjson.decode(body), "healthz 返回非法 JSON: " .. tostring(body))
    support.equal(decoded.ok, true, "healthz ok 应为 true (" .. host .. ")")
    support.equal(decoded.node, expected_node, "healthz node 名称应匹配")
end

---@param ws_url string
---@param auth_secret string
---@param gate_admin_host string
---@param game_admin_host string
---@param state_file string
---@param expected_demo_name string
local function run_phase1(ws_url, auth_secret, gate_admin_host, game_admin_host, state_file, expected_demo_name)
    local client_a = GameClient:new({ url = ws_url })
    local client_b = GameClient:new({ url = ws_url })
    local client_a2 = GameClient:new({ url = ws_url })

    local ok, err = xpcall(function()
        -- 1. 未登录发送业务请求 -> ErrorCode.UNAUTHORIZED (401)
        client_a:connect()
        local unauth_frame, unauth_body = assert(client_a:request("EchoReq", { message = "before-login" }))
        support.equal(game_error.UNAUTHORIZED, 401, "ErrorCode.UNAUTHORIZED 枚举值应为 401")
        support.equal(unauth_frame.code, game_error.UNAUTHORIZED, "未登录 EchoReq 应返回 UNAUTHORIZED")
        support.equal(unauth_frame.payload, "", "错误响应帧 payload 应为空")
        support.equal(unauth_frame.error, "unauthorized", "错误响应帧尾部应携带 UTF-8 调试错误文本")
        support.equal(unauth_body, nil, "错误响应不应解码业务消息体")

        -- 2. Client A 与 Client B 使用合法 HMAC 票据登录
        local expire = os.time() + 300
        local token_a = auth.sign_hmac("smoke_alice", expire, auth_secret)
        local token_b = auth.sign_hmac("smoke_bob", expire, auth_secret)

        local login_a_frame, login_a = assert(client_a:login(token_a, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-a", channel = "smoke" },
        }))
        support.equal(login_a_frame.code, game_error.OK, "Client A LoginRes code 应为 OK")
        support.equal(login_a_frame.sid, 0, "LoginRes sid 应为 0")
        assert(type(login_a) == "table", "Client A LoginRes 应为 table")
        assert(type(login_a.player_id) == "string" and login_a.player_id ~= "", "Client A player_id 应非空")
        assert(type(login_a.resume_token) == "string" and login_a.resume_token ~= "", "Client A resume_token 应非空")
        assert(
            type(login_a.server_version) == "string" and login_a.server_version ~= "",
            "Client A server_version 应非空"
        )
        assert(type(login_a.server_time) == "number" and login_a.server_time > 0, "Client A server_time 应大于 0")

        client_b:connect()
        local login_b_frame, login_b = assert(client_b:login(token_b, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-b", channel = "smoke" },
        }))
        support.equal(login_b_frame.code, game_error.OK, "Client B LoginRes code 应为 OK")
        support.equal(login_b_frame.sid, 0, "Client B LoginRes sid 应为 0")
        assert(type(login_b) == "table", "Client B LoginRes 应为 table")
        assert(type(login_b.player_id) == "string" and login_b.player_id ~= "", "Client B player_id 应非空")
        assert(type(login_b.resume_token) == "string" and login_b.resume_token ~= "", "Client B resume_token 应非空")
        assert(login_b.player_id ~= login_a.player_id, "不同账号分配的 player_id 应不同")

        -- 3. PingReq -> PingRes
        local ping_frame, ping_res = assert(client_a:request("PingReq", { client_time = 123456789 }))
        support.equal(ping_frame.code, game_error.OK, "PingRes code 应为 OK")
        support.equal(ping_frame.sid, 0, "PingRes sid 应为 0")
        support.equal(ping_res.client_time, 123456789, "PingRes client_time 应原样回传")
        assert(type(ping_res.server_time) == "number" and ping_res.server_time > 0, "PingRes server_time 应大于 0")

        -- 4. 连续两次 EchoReq -> count 递增 1 -> 2 且返回真实 sharetable 配表名称
        local echo1_frame, echo1 = assert(client_a:request("EchoReq", { message = "hello-1" }))
        support.equal(echo1_frame.code, game_error.OK, "首次 EchoRes code 应为 OK")
        assert(echo1_frame.sid > 0, "EchoRes 应分配正整数 sid")
        support.equal(echo1.message, "hello-1")
        support.equal(echo1.count, 1, "首次 Echo 计数应为 1")
        support.equal(echo1.player_id, login_a.player_id)
        support.equal(echo1.demo_item_name, expected_demo_name, "demo_item_name 应与 data/demo.lua[1001].name 一致")

        local echo2_frame, echo2 = assert(client_a:request("EchoReq", { message = "hello-2" }))
        support.equal(echo2_frame.code, game_error.OK, "二次 EchoRes code 应为 OK")
        assert(echo2_frame.sid > echo1_frame.sid, "二次 EchoRes sid 应递增")
        support.equal(echo2.message, "hello-2")
        support.equal(echo2.count, 2, "二次 Echo 计数应递增至 2")
        support.equal(echo2.player_id, login_a.player_id)
        support.equal(echo2.demo_item_name, expected_demo_name)

        -- 5. A 发送 NoticeReq 给 B -> B 收到 NoticePush
        local notice1_frame, notice1 = assert(client_a:request("NoticeReq", {
            target_player_id = login_b.player_id,
            message = "hello-bob",
        }))
        support.equal(notice1_frame.code, game_error.OK, "NoticeRes code 应为 OK")
        support.equal(notice1.delivered, true, "NoticeRes delivered 应为 true")

        local push_b = assert(client_b:wait_push("NoticePush", 500), "Client B 应收到来自 A 的 NoticePush")
        assert(push_b.sid > 0, "NoticePush 应分配正整数 sid")
        support.equal(push_b.body.from_player_id, login_a.player_id, "NoticePush 发送者应为 A")
        support.equal(push_b.body.message, "hello-bob", "NoticePush 内容应一致")

        -- 6. A 断开进入宽限期，B 在 A 离线期间发 NoticeReq，A 重连补帧收到遗漏 NoticePush
        local saved_last_sid = client_a.last_sid
        local prev_resume_token = client_a.resume_token
        assert(saved_last_sid > 0, "断线前 Client A last_sid 应大于 0")
        client_a:close()
        -- 等待 gate 将 disconnect 转发至 agent 并令 A 进入 grace 宽限态。
        skynet.sleep(20)

        local notice2_frame, notice2 = assert(client_b:request("NoticeReq", {
            target_player_id = login_a.player_id,
            message = "offline-notice-for-alice",
        }))
        support.equal(notice2_frame.code, game_error.OK, "离线期间 NoticeRes code 应为 OK")
        support.equal(notice2.delivered, true)
        -- 等待异步 player_call.send 完成并在 A 的回放环记录该 NoticePush。
        skynet.sleep(15)

        client_a:connect()
        local reconn_frame, reconn_res = assert(client_a:reconnect({
            player_id = login_a.player_id,
            resume_token = prev_resume_token,
            last_sid = saved_last_sid,
        }))
        support.equal(reconn_frame.code, game_error.OK, "ReconnectRes code 应为 OK")
        support.equal(reconn_frame.sid, 0, "ReconnectRes sid 应为 0")
        support.equal(reconn_res.player_id, login_a.player_id)
        assert(
            type(reconn_res.resume_token) == "string"
            and reconn_res.resume_token ~= ""
            and reconn_res.resume_token ~= prev_resume_token,
            "ReconnectRes 应轮换新的 resume_token"
        )
        assert(
            type(reconn_res.head_sid) == "number" and reconn_res.head_sid > saved_last_sid,
            "ReconnectRes head_sid 应大于断线前 last_sid"
        )

        local replayed = assert(client_a:wait_push("NoticePush", 500), "A 重连后应收到补帧重放的 NoticePush")
        assert(replayed.sid > saved_last_sid, "重放 NoticePush 的 sid 应大于 last_sid")
        support.equal(replayed.body.from_player_id, login_b.player_id)
        support.equal(replayed.body.message, "offline-notice-for-alice")

        -- 7. 第二连接 A2 使用 A 的账号登录 -> 旧连接 A 收到致命 KickPush 并断开，A2 登录成功
        client_a2:connect()
        local login_a2_frame, login_a2 = assert(client_a2:login(token_a, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-a2", channel = "smoke" },
        }))
        support.equal(login_a2_frame.code, game_error.OK, "A2 顶号登录应成功")
        support.equal(login_a2.player_id, login_a.player_id, "A2 应绑定同一 player_id")

        local kick_push = assert(client_a:wait_push("KickPush", 500), "旧连接 A 应收到 KickPush")
        support.equal(kick_push.body.reason, game_error.KICK_DUPLICATE_LOGIN, "顶号踢出原因应为 KICK_DUPLICATE_LOGIN")
        support.equal(kick_push.body.fatal, true, "顶号踢出 fatal 应为 true")
        assert(client_a:wait_close(500), "旧连接 A 收到 KickPush 后应自动断开")

        -- 8. 校验 gate/game 的 /healthz 与 /metrics（A2 与 B 均在线）
        httpc.timeout = HTTP_TIMEOUT_TICKS
        verify_healthz(gate_admin_host, "gate")
        verify_healthz(game_admin_host, "game")

        local game_metrics_status, game_metrics_body = httpc.get(game_admin_host, "/metrics")
        support.equal(game_metrics_status, 200, "game /metrics 应返回 200")
        support.contains(game_metrics_body, "skynet_service_up")
        support.contains(game_metrics_body, "agent_players_online")

        local gate_metrics_status, gate_metrics_body = httpc.get(gate_admin_host, "/metrics")
        support.equal(gate_metrics_status, 200, "gate /metrics 应返回 200")
        support.contains(gate_metrics_body, "skynet_service_up")
        support.contains(gate_metrics_body, "gate_connections_active")

        support.write(state_file, assert(cjson.encode({
            player_a_id = login_a.player_id,
        })))
    end, debug.traceback)

    client_a2:close()
    client_b:close()
    client_a:close()
    assert(ok, err)
    io.stderr:write("TWO_NODE_SMOKE_PHASE1_OK\n")
    io.stderr:flush()
end

---@param ws_url string
---@param auth_secret string
---@param state_file string
---@param expected_demo_name string
local function run_phase2(ws_url, auth_secret, state_file, expected_demo_name)
    local saved_state = assert(cjson.decode(support.read(state_file)), "无法读取阶段 1 状态文件")
    local expected_pid = assert(saved_state.player_a_id, "阶段 1 状态文件缺少 player_a_id")

    local client_a = GameClient:new({ url = ws_url })
    local ok, err = xpcall(function()
        client_a:connect()
        local token_a = auth.sign_hmac("smoke_alice", os.time() + 300, auth_secret)
        local login_frame, login_res = assert(client_a:login(token_a, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-a-restart", channel = "smoke" },
        }))
        support.equal(login_frame.code, game_error.OK, "重启后 Client A 登录应成功")
        support.equal(login_res.player_id, expected_pid, "重启后应保持同一 player_id")

        local echo3_frame, echo3 = assert(client_a:request("EchoReq", { message = "after-restart" }))
        support.equal(echo3_frame.code, game_error.OK, "重启后 EchoRes code 应为 OK")
        support.equal(echo3.player_id, expected_pid)
        support.equal(echo3.message, "after-restart")
        support.equal(echo3.count, 3, "停机存盘并重启后 Echo 计数应续接至 3")
        support.equal(echo3.demo_item_name, expected_demo_name)
    end, debug.traceback)

    client_a:close()
    assert(ok, err)
    io.stderr:write("TWO_NODE_SMOKE_PHASE2_OK\n")
    io.stderr:flush()
end

skynet.start(function()
    local ok, failure = xpcall(function()
        local phase = os.getenv("TEST_SMOKE_PHASE") or "1"
        local ws_url = assert(os.getenv("TEST_GATE_WS_URL"), "缺少 TEST_GATE_WS_URL")
        local auth_secret = assert(os.getenv("TEST_AUTH_SECRET"), "缺少 TEST_AUTH_SECRET")
        local gate_admin_host = os.getenv("TEST_GATE_ADMIN_HOST") or "127.0.0.1:19201"
        local game_admin_host = os.getenv("TEST_GAME_ADMIN_HOST") or "127.0.0.1:19202"
        local state_file = assert(os.getenv("TEST_STATE_FILE"), "缺少 TEST_STATE_FILE")

        assert(protobuf.load("../../proto"))
        protocol.attach()
        game_error.attach()

        local expected_demo_name = load_expected_demo_name()
        if phase == "1" then
            run_phase1(ws_url, auth_secret, gate_admin_host, game_admin_host, state_file, expected_demo_name)
        elseif phase == "2" then
            run_phase2(ws_url, auth_secret, state_file, expected_demo_name)
        else
            error("未知 TEST_SMOKE_PHASE: " .. tostring(phase))
        end
    end, debug.traceback)
    if not ok then
        io.stderr:write(tostring(failure) .. "\n")
        io.stderr:flush()
    end
    os.exit(ok and 0 or 1)
end)
