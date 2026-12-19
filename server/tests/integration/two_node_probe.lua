local skynet = require("skynet")
local sharetable = require("skynet.sharetable")
local httpc = require("http.httpc")
local mongo = require("skynet.db.mongo")
local bson = require("bson")
local cjson = require("cjson.safe")
local orm = require("orm")
local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local auth = require("game.auth")
local uuid = require("game.uuid")
local SignedRequest = require("game.signed_request")
local support = require("testkit.support")
local GameClient = require("game_client")

local HTTP_TIMEOUT_TICKS = 500
local gm_nonce_seq = 0

---@param data_dir string
---@return string
local function load_expected_demo_name(data_dir)
    local path = data_dir .. "/demo.lua"
    local source = support.read(path)
    local chunk = assert(load(source, "@" .. path, "t", {}), "无法加载配表: " .. path)
    local demo_data = assert(chunk())
    local item = assert(demo_data[1001], "data/demo.lua 缺少条目 1001")
    assert(type(item.name) == "string" and item.name ~= "", "data/demo.lua[1001].name 必须是非空字符串")
    return item.name
end

---@return string
local function next_nonce()
    gm_nonce_seq = gm_nonce_seq + 1
    return string.format("smoke-nonce-%d-%d", os.time(), gm_nonce_seq)
end

---@param payload table|string|nil
---@return string
local function encode_json_body(payload)
    if payload == nil then
        return "{}"
    end
    if type(payload) == "string" then
        return payload
    end
    if next(payload) == nil then
        return "{}"
    end
    return assert(cjson.encode(payload), "JSON 编码失败")
end

---@param game_admin_host string
---@param admin_secret string
---@param command string
---@param payload table|string|nil
---@param opts { unsigned?: boolean, headers?: table<string, string>, sign_path?: string, ts?: integer, nonce?: string }?
---@return integer status
---@return table? decoded
---@return string raw_body
---@return table<string, string> sent_headers
local function post_gm(game_admin_host, admin_secret, command, payload, opts)
    local path = "/gm/" .. command
    local body_str = encode_json_body(payload)
    ---@type table<string, string>
    local headers = {}

    if opts and opts.unsigned then
        headers["content-type"] = "application/json"
    elseif opts and opts.headers then
        for k, v in pairs(opts.headers) do
            headers[k] = v
        end
        headers["content-type"] = headers["content-type"] or "application/json"
    else
        local sign_path = (opts and opts.sign_path) or path
        local ts = (opts and opts.ts) or os.time()
        local nonce = (opts and opts.nonce) or next_nonce()
        headers = SignedRequest.sign("POST", sign_path, "", body_str, admin_secret, ts, nonce)
        headers["content-type"] = "application/json"
    end

    local status, raw_body = httpc.request("POST", game_admin_host, path, nil, headers, body_str)
    local decoded = type(raw_body) == "string" and raw_body ~= "" and cjson.decode(raw_body) or nil
    return status, decoded, raw_body, headers
end

---@param host string
---@return integer
local function read_uuid_fix_id_metric(host)
    local status, body = httpc.get(host, "/metrics")
    support.equal(status, 200, "game /metrics 应返回 200 (" .. host .. ")")
    local fix_id_str = ("\n" .. body .. "\n"):match('\nuuid_node_fix_id%{service="%.uuid_mgr"%} (%d+)\n')
    local fix_id = tonumber(fix_id_str)
    assert(fix_id ~= nil, "无法解析 uuid_node_fix_id (" .. host .. "): " .. tostring(fix_id_str))
    return fix_id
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

---@param body string
---@param required_metrics string[]
---@param label string
local function verify_prometheus_metrics(body, required_metrics, label)
    assert(type(body) == "string" and #body > 0, label .. " /metrics 响应不能为空")
    local seen_help = {}
    local seen_type = {}
    local seen_samples = {}

    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
        if line ~= "" then
            local help_name = line:match("^# HELP ([A-Za-z_:][A-Za-z0-9_:]*)%s")
            local type_name, type_kind = line:match("^# TYPE ([A-Za-z_:][A-Za-z0-9_:]*)%s+(%a+)$")
            if help_name then
                assert(
                    not seen_help[help_name],
                    string.format("%s /metrics 出现重复 # HELP 头: %s", label, help_name)
                )
                seen_help[help_name] = true
            elseif type_name then
                assert(
                    not seen_type[type_name],
                    string.format("%s /metrics 出现重复 # TYPE 头: %s", label, type_name)
                )
                assert(
                    type_kind == "counter" or type_kind == "gauge" or type_kind == "histogram",
                    string.format("%s /metrics 非法指标类型: %s=%s", label, type_name, tostring(type_kind))
                )
                seen_type[type_name] = type_kind
            elseif line:sub(1, 1) ~= "#" then
                local sample_name = line:match("^([A-Za-z_:][A-Za-z0-9_:]*)[{ ]")
                assert(sample_name ~= nil, string.format("%s /metrics 出现非法采样行: %s", label, line))
                seen_samples[sample_name] = true
            end
        end
    end

    for i = 1, #required_metrics do
        local name = required_metrics[i]
        assert(seen_type[name] ~= nil, string.format("%s /metrics 缺少 # TYPE 定义: %s", label, name))
        if seen_type[name] == "histogram" then
            assert(seen_samples[name .. "_bucket"] == true, string.format("%s /metrics 缺少直方图桶采样: %s", label, name))
            assert(seen_samples[name .. "_sum"] == true, string.format("%s /metrics 缺少直方图 sum 采样: %s", label, name))
            assert(seen_samples[name .. "_count"] == true, string.format("%s /metrics 缺少直方图 count 采样: %s", label, name))
        else
            assert(seen_samples[name] == true, string.format("%s /metrics 缺少指标采样: %s", label, name))
        end
    end
end

---@param game_admin_host string
---@param admin_secret string
---@param player_id string
---@param op_id string
---@param kind string
---@param payload table
---@param expected_status string
---@param timeout_ticks integer
---@return table result
local function wait_inbox_dedup_status(
    game_admin_host,
    admin_secret,
    player_id,
    op_id,
    kind,
    payload,
    expected_status,
    timeout_ticks
)
    local deadline = skynet.now() + timeout_ticks
    local last_status = nil
    while true do
        local st, body = post_gm(game_admin_host, admin_secret, "inbox_enqueue", {
            player_id = player_id,
            id = op_id,
            kind = kind,
            payload = payload,
        })
        support.equal(st, 200, "重复投递 POST /gm/inbox_enqueue 应返回 200")
        assert(type(body) == "table" and body.ok == true and type(body.result) == "table")
        support.equal(body.result.created, false, "已消费 op.id 重投绝不能重新创建文档: " .. op_id)
        last_status = body.result.status
        if last_status == expected_status then
            return body.result
        end
        if skynet.now() >= deadline then
            error(
                string.format(
                    "等待 pending_ops %s 状态变为 %s 超时，当前=%s",
                    op_id,
                    expected_status,
                    tostring(last_status)
                )
            )
        end
        skynet.sleep(5)
    end
end

---@param ws_url string
---@param auth_secret string
---@param admin_secret string
---@param data_dir string
---@param gate_admin_host string
---@param game_admin_host string
---@param state_file string
---@param expected_demo_name string
local function run_phase1(
    ws_url,
    auth_secret,
    admin_secret,
    data_dir,
    gate_admin_host,
    game_admin_host,
    state_file,
    expected_demo_name
)
    local demo_path = data_dir .. "/demo.lua"
    local original_demo_source = support.read(demo_path)

    local client_a = GameClient:new({ url = ws_url })
    local client_b = GameClient:new({ url = ws_url })
    local client_a2 = GameClient:new({ url = ws_url })

    local ok, err = xpcall(function()
        httpc.timeout = HTTP_TIMEOUT_TICKS

        -- 0. sharetable 真实打包校验：两个键指向同一子表，发布后均能正确读出且天然解耦
        local shared_entry = { id = 1001, code = "demo_alpha", name = "Shared Alpha" }
        sharetable.loadtable("smoke_shared_alias", {
            [1001] = shared_entry,
            by_code = { demo_alpha = shared_entry },
        })
        local queried_shared = assert(sharetable.query("smoke_shared_alias"), "sharetable 查询共享子表失败")
        support.equal(queried_shared[1001].name, "Shared Alpha", "主索引应读到共享子表内容")
        support.equal(queried_shared.by_code.demo_alpha.name, "Shared Alpha", "二级索引应读到共享子表内容")
        assert(
            queried_shared[1001] ~= queried_shared.by_code.demo_alpha,
            "真实 sharetable 经 skynet.pack 发布后共享子表应各自独立"
        )

        -- 1. 未登录发送业务请求 -> ErrorCode.UNAUTHORIZED (401)
        client_a:connect()
        local unauth_frame, unauth_body = assert(client_a:request("EchoReq", { message = "before-login" }))
        support.equal(game_error.UNAUTHORIZED, 401, "ErrorCode.UNAUTHORIZED 枚举值应为 401")
        support.equal(unauth_frame.code, game_error.UNAUTHORIZED, "未登录 EchoReq 应返回 UNAUTHORIZED")
        support.equal(unauth_frame.payload, "", "错误响应帧 payload 应为空")
        support.equal(unauth_frame.error, "unauthorized", "错误响应帧尾部应携带 UTF-8 调试错误文本")
        support.equal(unauth_body, nil, "错误响应不应解码业务消息体")

        -- 2. Client A 与 Client B 使用合法 HMAC 票据登录（有效期须在 token_ttl_sec=300 以内）
        local expire = os.time() + 240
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

        -- 2.1 Ready 流程校验：Ready 前不计在线、拒业务请求、不收广播、不占 sid，保留心跳与收件箱持久状态
        local pre_online_status, pre_online_body = post_gm(game_admin_host, admin_secret, "online", {})
        support.equal(pre_online_status, 200, "Ready 前 POST /gm/online 应返回 200")
        support.equal(pre_online_body.result.online, 0, "Ready 前不应计入在线人数")
        support.equal(pre_online_body.result.loaded, 1, "Ready 前玩家已加载")

        local pre_echo_f, pre_echo_b = assert(client_a:request("EchoReq", { message = "before-ready" }))
        support.equal(pre_echo_f.code, game_error.BAD_REQUEST, "Ready 前业务请求应被拒绝")
        support.equal(pre_echo_f.sid, 0, "Ready 前拒绝帧不得消耗 sid")
        support.equal(pre_echo_b, nil)
        support.equal(client_a.last_sid, 0, "Ready 前 last_sid 应保持为 0")

        local pre_ping_f, pre_ping_res = assert(client_a:request("PingReq", { client_time = 98765 }))
        support.equal(pre_ping_f.code, game_error.OK, "Ready 前 PingReq 应正常回复")
        support.equal(pre_ping_f.sid, 0)
        support.equal(pre_ping_res.head_sid, 0)

        local pre_bc_status = post_gm(game_admin_host, admin_secret, "broadcast", {
            title = "PreReady",
            content = "must-not-deliver-before-ready",
        })
        support.equal(pre_bc_status, 200)
        local dropped_bc, dropped_err = client_a:wait_push("SystemNoticePush", 30)
        support.equal(dropped_bc, nil, "Ready 前广播通知应被丢弃")
        support.equal(dropped_err, "timeout")
        support.equal(client_a.last_sid, 0)

        -- Ready 前收到收件箱持久状态变更（demo_grant +2）：应正常生效，并在 Ready 后可见
        local pre_inbox_st, pre_inbox_body = post_gm(game_admin_host, admin_secret, "inbox_enqueue", {
            player_id = login_a.player_id,
            id = "smoke-inbox-while-authed",
            kind = "demo_grant",
            payload = { count = 2 },
        })
        support.equal(pre_inbox_st, 200)
        support.equal(pre_inbox_body and pre_inbox_body.ok, true)
        wait_inbox_dedup_status(
            game_admin_host,
            admin_secret,
            login_a.player_id,
            "smoke-inbox-while-authed",
            "demo_grant",
            { count = 2 },
            "done",
            300
        )

        -- 未就绪即断线 -> ReconnectReq 必须返回 SESSION_EXPIRED，退回完整登录 + Ready
        local unready_token = client_a.resume_token
        client_a:close()
        skynet.sleep(15)
        client_a:connect()
        local unready_rec_f, unready_rec_b = assert(client_a:reconnect({
            player_id = login_a.player_id,
            resume_token = unready_token,
            last_sid = 0,
        }))
        support.equal(unready_rec_f.code, game_error.SESSION_EXPIRED, "未就绪断线后 ReconnectReq 应返回 SESSION_EXPIRED")
        support.equal(unready_rec_b, nil)

        local relogin_a_frame, relogin_a = assert(client_a:login(token_a, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-a-relogin", channel = "smoke" },
        }))
        support.equal(relogin_a_frame.code, game_error.OK, "未就绪断线退回完整登录应成功")
        support.equal(relogin_a.player_id, login_a.player_id)

        local ready_a_frame, ready_a = assert(client_a:ready())
        support.equal(ready_a_frame.code, game_error.OK, "Client A ReadyRes code 应为 OK")
        support.equal(ready_a_frame.sid, 0, "ReadyRes sid 应为 0")
        assert(type(ready_a) == "table" and ready_a.server_time > 0, "ReadyRes 应包含有效 server_time")
        support.equal(ready_a.head_sid, 0)

        -- 重复 Ready 可重入：不双计在线人数
        local ready_a2_frame, ready_a2 = assert(client_a:ready())
        support.equal(ready_a2_frame.code, game_error.OK, "重复 ReadyReq 应可重入成功")
        support.equal(ready_a2.head_sid, 0)
        local after_ready_st, after_ready_body = post_gm(game_admin_host, admin_secret, "online", {})
        support.equal(after_ready_st, 200)
        support.equal(after_ready_body.result.online, 1, "重复 Ready 后在线人数仍应精确为 1")

        client_b:connect()
        local login_b_frame, login_b = assert(client_b:login(token_b, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-b", channel = "smoke" },
        }))
        support.equal(login_b_frame.code, game_error.OK, "Client B LoginRes code 应为 OK")
        support.equal(login_b_frame.sid, 0, "LoginRes sid 应为 0")
        assert(type(login_b) == "table", "Client B LoginRes 应为 table")
        assert(type(login_b.player_id) == "string" and login_b.player_id ~= "", "Client B player_id 应非空")
        assert(type(login_b.resume_token) == "string" and login_b.resume_token ~= "", "Client B resume_token 应非空")
        assert(login_b.player_id ~= login_a.player_id, "不同账号分配的 player_id 应不同")
        local ready_b_frame = assert(client_b:ready())
        support.equal(ready_b_frame.code, game_error.OK, "Client B ReadyRes code 应为 OK")

        -- 3. PingReq -> PingRes
        local ping_frame, ping_res = assert(client_a:request("PingReq", { client_time = 123456789 }))
        support.equal(ping_frame.code, game_error.OK, "PingRes code 应为 OK")
        support.equal(ping_frame.sid, 0, "PingRes sid 应为 0")
        support.equal(ping_res.client_time, 123456789, "PingRes client_time 应原样回传")
        assert(type(ping_res.server_time) == "number" and ping_res.server_time > 0, "PingRes server_time 应大于 0")

        -- 4. 连续两次 EchoReq -> count 递增 3 -> 4（含 Ready 前收件箱 demo_grant +2）且返回真实 sharetable 配表名称
        local echo1_frame, echo1 = assert(client_a:request("EchoReq", { message = "hello-1" }))
        support.equal(echo1_frame.code, game_error.OK, "首次 EchoRes code 应为 OK")
        assert(echo1_frame.sid > 0, "EchoRes 应分配正整数 sid")
        support.equal(echo1.message, "hello-1")
        support.equal(echo1.count, 3, "Ready 前收件箱 +2 后首次 Echo 计数应为 3")
        support.equal(echo1.player_id, login_a.player_id)
        support.equal(echo1.demo_item_name, expected_demo_name, "demo_item_name 应与 data/demo.lua[1001].name 一致")

        local echo2_frame, echo2 = assert(client_a:request("EchoReq", { message = "hello-2" }))
        support.equal(echo2_frame.code, game_error.OK, "二次 EchoRes code 应为 OK")
        assert(echo2_frame.sid > echo1_frame.sid, "二次 EchoRes sid 应递增")
        support.equal(echo2.message, "hello-2")
        support.equal(echo2.count, 4, "二次 Echo 计数应递增至 4")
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
        skynet.sleep(20)

        local notice2_frame, notice2 = assert(client_b:request("NoticeReq", {
            target_player_id = login_a.player_id,
            message = "offline-notice-for-alice",
        }))
        support.equal(notice2_frame.code, game_error.OK, "离线期间 NoticeRes code 应为 OK")
        support.equal(notice2.delivered, true)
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
        local ready_a2_dup = assert(client_a2:ready())
        support.equal(ready_a2_dup.code, game_error.OK, "A2 Ready 应成功")

        local kick_push = assert(client_a:wait_push("KickPush", 500), "旧连接 A 应收到 KickPush")
        support.equal(kick_push.body.reason, game_error.KICK_DUPLICATE_LOGIN, "顶号踢出原因应为 KICK_DUPLICATE_LOGIN")
        support.equal(kick_push.body.fatal, true, "顶号踢出 fatal 应为 true")
        assert(client_a:wait_close(500), "旧连接 A 收到 KickPush 后应自动断开")

        -- 8. GM 接口安全校验：未签名 401、路径篡改 401、Nonce 重放 401；合法签名 /gm/online 返回 online == 2
        local unauth_gm_status, unauth_gm_body = post_gm(game_admin_host, admin_secret, "broadcast", {
            title = "x",
            content = "unsigned",
        }, { unsigned = true })
        support.equal(unauth_gm_status, 401, "未签名 POST /gm/broadcast 应返回 401")
        support.equal(unauth_gm_body and unauth_gm_body.ok, false)

        local tamper_status, tamper_body = post_gm(game_admin_host, admin_secret, "kick_all", {}, {
            sign_path = "/gm/online",
        })
        support.equal(tamper_status, 401, "为 /gm/online 签名却重放至 /gm/kick_all 应返回 401")
        support.equal(tamper_body and tamper_body.ok, false)

        local online_status, online_body, _, online_headers = post_gm(game_admin_host, admin_secret, "online", {}, {
            nonce = "smoke-fixed-replay-nonce",
        })
        support.equal(online_status, 200, "签名 POST /gm/online 应返回 200")
        assert(type(online_body) == "table" and online_body.ok == true, "POST /gm/online 应返回 ok=true")
        assert(type(online_body.result) == "table", "POST /gm/online 应返回 result 对象")
        support.equal(online_body.result.online, 2, "A2 与 B 同时在线时 online 应为 2")
        assert(online_body.result.loaded >= 2, "loaded 应 >= 2")

        local replay_status, replay_body = post_gm(game_admin_host, admin_secret, "online", {}, {
            headers = online_headers,
        })
        support.equal(replay_status, 401, "重放同一 Nonce 应返回 401")
        support.equal(replay_body and replay_body.ok, false)
        support.equal(replay_body and replay_body.error, "replay_nonce")

        -- 9. 签名 POST /gm/broadcast -> A2 与 B 双方均收到 SystemNoticePush
        local bc_status, bc_body = post_gm(game_admin_host, admin_secret, "broadcast", {
            title = "Stage3Notice",
            content = "hello-all-online",
        })
        support.equal(bc_status, 200, "签名 POST /gm/broadcast 应返回 200")
        support.equal(bc_body and bc_body.ok, true)

        local sys_a = assert(client_a2:wait_push("SystemNoticePush", 500), "A2 应收到 SystemNoticePush")
        support.equal(sys_a.body.title, "Stage3Notice")
        support.equal(sys_a.body.content, "hello-all-online")

        local sys_b = assert(client_b:wait_push("SystemNoticePush", 500), "B 应收到 SystemNoticePush")
        support.equal(sys_b.body.title, "Stage3Notice")
        support.equal(sys_b.body.content, "hello-all-online")

        -- 10. 签名 POST /gm/ban 封禁 B -> B 立即收到致命 KICK_BANNED 并断开 -> 重登返回 BANNED -> 解封后重登成功
        local ban_until = os.time() + 3600
        local ban_status, ban_body = post_gm(game_admin_host, admin_secret, "ban", {
            player_id = login_b.player_id,
            ban_until = ban_until,
            message = "smoke-ban",
        })
        support.equal(ban_status, 200, "签名 POST /gm/ban 应返回 200")
        support.equal(ban_body and ban_body.ok, true)
        support.equal(ban_body.result.account, "smoke_bob")
        support.equal(ban_body.result.player_id, login_b.player_id)
        support.equal(ban_body.result.ban_until, ban_until)

        local ban_kick = assert(client_b:wait_push("KickPush", 500), "封禁后 B 应立即收到 KickPush")
        support.equal(ban_kick.body.reason, game_error.KICK_BANNED, "封禁踢出原因应为 KICK_BANNED")
        support.equal(ban_kick.body.fatal, true, "封禁踢出 fatal 应为 true")
        assert(client_b:wait_close(500), "封禁后 B 连接应自动关闭")

        client_b:connect()
        local banned_login_frame, banned_login_body = assert(client_b:login(token_b, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-b-banned", channel = "smoke" },
        }))
        support.equal(banned_login_frame.code, game_error.BANNED, "被封禁账号重登应返回 ErrorCode.BANNED")
        support.equal(banned_login_body, nil)

        local unban_status, unban_body = post_gm(game_admin_host, admin_secret, "ban", {
            account = "smoke_bob",
            ban_until = 0,
        })
        support.equal(unban_status, 200, "解封 POST /gm/ban 应返回 200")
        support.equal(unban_body and unban_body.ok, true)
        support.equal(unban_body.result.ban_until, 0)

        local unban_login_frame, unban_login_res = assert(client_b:login(token_b, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-b-unban", channel = "smoke" },
        }))
        support.equal(unban_login_frame.code, game_error.OK, "解封后 B 登录应成功")
        support.equal(unban_login_res.player_id, login_b.player_id)
        local unban_ready_b = assert(client_b:ready())
        support.equal(unban_ready_b.code, game_error.OK, "解封后 B Ready 应成功")

        -- 11. 签名 POST /gm/maintenance（启用 + 白名单 A）：B 登录被拒(MAINTENANCE)，A 白名单放行 -> 关闭维护
        client_b:close()
        client_a2:close()
        skynet.sleep(15)

        local maint_on_status, maint_on_body = post_gm(game_admin_host, admin_secret, "maintenance", {
            enabled = true,
            maintain_at = os.time() + 600,
            whitelist = { "smoke_alice" },
        })
        support.equal(maint_on_status, 200, "开启维护 POST /gm/maintenance 应返回 200")
        support.equal(maint_on_body and maint_on_body.ok, true)
        support.equal(maint_on_body.result.enabled, true)

        client_b:connect()
        local maint_b_frame, maint_b_body = assert(client_b:login(token_b, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-b-maint", channel = "smoke" },
        }))
        support.equal(maint_b_frame.code, game_error.MAINTENANCE, "维护期间非白名单 B 登录应返回 MAINTENANCE")
        support.equal(maint_b_body, nil)
        client_b:close()

        client_a2:connect()
        local maint_a_frame, maint_a_res = assert(client_a2:login(token_a, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-a-maint", channel = "smoke" },
        }))
        support.equal(maint_a_frame.code, game_error.OK, "维护期间白名单 A 登录应成功")
        support.equal(maint_a_res.player_id, login_a.player_id)
        local maint_ready_a = assert(client_a2:ready())
        support.equal(maint_ready_a.code, game_error.OK, "维护期间白名单 A Ready 应成功")

        local maint_off_status, maint_off_body = post_gm(game_admin_host, admin_secret, "maintenance", {
            enabled = false,
            maintain_at = 0,
            whitelist = {},
        })
        support.equal(maint_off_status, 200, "关闭维护 POST /gm/maintenance 应返回 200")
        support.equal(maint_off_body and maint_off_body.ok, true)
        support.equal(maint_off_body.result.enabled, false)

        -- 12. 签名 POST /gm/inbox_enqueue 投递离线 B（demo_grant count=5）-> 登录消费并立即异步翻 done -> 同 _id 重投绝不重复加次数 -> inbox_stuck 为空
        local inbox_status, inbox_body = post_gm(game_admin_host, admin_secret, "inbox_enqueue", {
            player_id = login_b.player_id,
            id = "smoke-inbox-grant-phase1",
            kind = "demo_grant",
            payload = { count = 5 },
        })
        support.equal(inbox_status, 200, "签名 POST /gm/inbox_enqueue 应返回 200")
        support.equal(inbox_body and inbox_body.ok, true)
        support.equal(inbox_body.result.created, true)
        support.equal(inbox_body.result.status, "pending")
        support.equal(inbox_body.result.player_id, login_b.player_id)

        client_b:connect()
        local login_b_after_maint, login_b_after_res = assert(client_b:login(token_b, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-b-inbox", channel = "smoke" },
        }))
        support.equal(login_b_after_maint.code, game_error.OK, "关闭维护后 B 登录应成功")
        support.equal(login_b_after_res.player_id, login_b.player_id)
        local ready_b_after = assert(client_b:ready())
        support.equal(ready_b_after.code, game_error.OK, "关闭维护后 B Ready 应成功")

        local echo_b_frame, echo_b = assert(client_b:request("EchoReq", { message = "after-inbox-phase1" }))
        support.equal(echo_b_frame.code, game_error.OK, "B EchoRes code 应为 OK")
        support.equal(echo_b.count, 6, "B 收到 demo_grant(5) 后首次 Echo 计数应为 6")

        -- 等待立即异步存盘把 pending_ops 翻为 done，随后用同 _id 重复投递并验证绝不重插、绝不重复加次数
        wait_inbox_dedup_status(
            game_admin_host,
            admin_secret,
            login_b.player_id,
            "smoke-inbox-grant-phase1",
            "demo_grant",
            { count = 5 },
            "done",
            300
        )
        local echo_b_dedup_frame, echo_b_dedup = assert(client_b:request("EchoReq", { message = "after-inbox-dedup" }))
        support.equal(echo_b_dedup_frame.code, game_error.OK)
        support.equal(echo_b_dedup.count, 7, "同 _id 重投后 B 计数应严格为 7（绝不重复加 5）")

        local stuck1_status, stuck1_body = post_gm(game_admin_host, admin_secret, "inbox_stuck", {
            stale_sec = 0,
        })
        support.equal(stuck1_status, 200, "签名 POST /gm/inbox_stuck 应返回 200")
        support.equal(stuck1_body and stuck1_body.ok, true)
        support.equal(stuck1_body.result.count, 0, "阶段 1 消费后不应存在任何滞留 claimed 或 failed 条目")

        -- 13. 签名 POST /gm/reload_data（针对临时配表目录）：合法热重载生效 + 非法配置 400 原子回滚
        support.write(
            demo_path,
            [[return {
    [1001] = {
        id = 1001,
        code = "demo_alpha",
        name = "Demo Beta",
        level = 1,
        value = 100,
    },
    [1002] = {
        id = 1002,
        code = "demo_beta",
        name = "Demo Beta",
        level = 2,
        value = 250,
    },
    [1003] = {
        id = 1003,
        code = "demo_gamma",
        name = "Demo Gamma",
        level = 3,
        value = 500,
    },
}
]]
        )
        local rel_ok_status, rel_ok_body = post_gm(game_admin_host, admin_secret, "reload_data", {
            names = { "demo" },
        })
        support.equal(rel_ok_status, 200, "合法修改后 POST /gm/reload_data 应返回 200")
        support.equal(rel_ok_body and rel_ok_body.ok, true)
        support.equal(rel_ok_body.result.reloaded[1], "demo")
        skynet.sleep(5)

        local echo_rel_ok_frame, echo_rel_ok = assert(client_a2:request("EchoReq", { message = "after-reload-ok" }))
        support.equal(echo_rel_ok_frame.code, game_error.OK)
        support.equal(echo_rel_ok.demo_item_name, "Demo Beta", "热重载后 EchoReq 应立即返回新配表名 Demo Beta")
        support.equal(echo_rel_ok.count, 5)

        -- 写入重复 code 且缺少 name 的非法配表 -> reload_data 必须返回 400 且线上 sharetable 仍为 Demo Beta
        support.write(
            demo_path,
            [[return {
    [1001] = {
        id = 1001,
        code = "dup_code",
        level = 1,
        value = 100,
    },
    [1002] = {
        id = 1002,
        code = "dup_code",
        name = "Broken",
        level = 2,
        value = 250,
    },
}
]]
        )
        local rel_bad_status, rel_bad_body = post_gm(game_admin_host, admin_secret, "reload_data", {
            names = { "demo" },
        })
        support.equal(rel_bad_status, 400, "非法配表 POST /gm/reload_data 应返回 400")
        support.equal(rel_bad_body and rel_bad_body.ok, false)
        support.equal(rel_bad_body and rel_bad_body.code, game_error.BAD_REQUEST)

        local echo_rel_bad_frame, echo_rel_bad = assert(client_a2:request("EchoReq", { message = "after-reload-bad" }))
        support.equal(echo_rel_bad_frame.code, game_error.OK)
        support.equal(
            echo_rel_bad.demo_item_name,
            "Demo Beta",
            "非法重载失败后现网 sharetable 不得被破坏，应仍返回 Demo Beta"
        )
        support.equal(echo_rel_bad.count, 6)

        -- 恢复临时目录中的合法 demo.lua 内容
        support.write(demo_path, original_demo_source)

        -- 14. 签名 POST /gm/player_cmd (set_count) + 客户端 GmReq 门控拒绝 FORBIDDEN (403)
        local pcmd_status, pcmd_body = post_gm(game_admin_host, admin_secret, "player_cmd", {
            player_id = login_a.player_id,
            command = "set_count",
            args = { count = 42 },
        })
        support.equal(pcmd_status, 200, "签名 POST /gm/player_cmd (set_count) 应返回 200")
        support.equal(pcmd_body and pcmd_body.ok, true)
        support.equal(pcmd_body.result.echo_count, 42)

        local echo_pcmd_frame, echo_pcmd = assert(client_a2:request("EchoReq", { message = "after-player-cmd" }))
        support.equal(echo_pcmd_frame.code, game_error.OK)
        support.equal(echo_pcmd.count, 43, "player_cmd set_count=42 后下一次 EchoReq 应递增至 43")

        local pcmd_srv_status, pcmd_srv_body = post_gm(game_admin_host, admin_secret, "player_cmd", {
            player_id = login_a.player_id,
            command = "kick_all",
            args = {},
        })
        support.equal(pcmd_srv_status, 404, "player_cmd 禁止执行未注册的服级命令")
        support.equal(pcmd_srv_body and pcmd_srv_body.ok, false)
        support.equal(pcmd_srv_body and pcmd_srv_body.code, game_error.NOT_FOUND)

        local gm_req_frame, gm_req_body = assert(client_a2:request("GmReq", {
            command = "set_count",
            args_json = '{"count":999}',
        }))
        support.equal(gm_req_frame.code, game_error.FORBIDDEN, "关闭 client_enabled 且非 GM 时客户端 GmReq 应返回 403 FORBIDDEN")
        support.equal(gm_req_body, nil)

        -- 15. 签名 POST /gm/log_level (debug -> info)
        local log_dbg_status, log_dbg_body = post_gm(game_admin_host, admin_secret, "log_level", {
            level = "debug",
        })
        support.equal(log_dbg_status, 200, "POST /gm/log_level debug 应返回 200")
        support.equal(log_dbg_body and log_dbg_body.ok, true)
        support.equal(log_dbg_body.result.level, "debug")

        local log_info_status, log_info_body = post_gm(game_admin_host, admin_secret, "log_level", {
            level = "info",
        })
        support.equal(log_info_status, 200, "POST /gm/log_level info 应返回 200")
        support.equal(log_info_body and log_info_body.ok, true)
        support.equal(log_info_body.result.level, "info")

        -- 16. 签名 POST /gm/clock_offset (+86400) -> 在线客户端立即收到 NewDayPush
        local clk_status, clk_body = post_gm(game_admin_host, admin_secret, "clock_offset", {
            offset_sec = 86400,
        })
        support.equal(clk_status, 200, "签名 POST /gm/clock_offset 应返回 200")
        support.equal(clk_body and clk_body.ok, true)
        support.equal(clk_body.result.offset_sec, 86400)
        assert(clk_body.result.rolled_day >= 2, "两名在线玩家均应触发跨天 rollover")

        local new_day_a = assert(client_a2:wait_push("NewDayPush", 500), "A2 应立即收到 NewDayPush")
        assert(type(new_day_a.body) == "table" and new_day_a.body.server_time > 0, "A2 NewDayPush server_time 应大于 0")
        assert(type(new_day_a.body.day_index) == "number", "A2 NewDayPush day_index 应为整数")

        local new_day_b = assert(client_b:wait_push("NewDayPush", 500), "B 应立即收到 NewDayPush")
        assert(type(new_day_b.body) == "table" and new_day_b.body.server_time > 0, "B NewDayPush server_time 应大于 0")
        support.equal(new_day_b.body.day_index, new_day_a.body.day_index, "A2 与 B 的 NewDayPush day_index 应一致")

        local clk_reset_status, clk_reset_body = post_gm(game_admin_host, admin_secret, "clock_offset", {
            offset_sec = 0,
            trigger_rollover = false,
        })
        support.equal(clk_reset_status, 200, "复位 clock_offset 应返回 200")
        support.equal(clk_reset_body and clk_reset_body.ok, true)

        -- 17. 校验 gate/game 的 /healthz 与单头 Prometheus /metrics（A2 与 B 均在线）
        verify_healthz(gate_admin_host, "gate")
        verify_healthz(game_admin_host, "game")

        local gate_metrics_status, gate_metrics_body = httpc.get(gate_admin_host, "/metrics")
        support.equal(gate_metrics_status, 200, "gate /metrics 应返回 200")
        verify_prometheus_metrics(gate_metrics_body, {
            "skynet_service_up",
            "gate_connections_active",
            "gate_frames_in_total",
            "gate_frames_out_total",
            "gate_kicks_total",
            "gate_errors_total",
        }, "gate")
        support.contains(gate_metrics_body, 'reason="KICK_DUPLICATE_LOGIN"')
        support.contains(gate_metrics_body, 'reason="KICK_BANNED"')

        local game_metrics_status, game_metrics_body = httpc.get(game_admin_host, "/metrics")
        support.equal(game_metrics_status, 200, "game /metrics 应返回 200")
        verify_prometheus_metrics(game_metrics_body, {
            "skynet_service_up",
            "agent_players_online",
            "agent_players_loaded",
            "agent_request_errors_total",
            "agent_request_duration_seconds",
            "agent_pushes_total",
            "agent_saves_total",
            "database_pending_players",
            "database_pending_batches",
            "database_pending_bytes",
            "database_pending_oldest_wait_seconds",
            "database_write_failures_total",
            "database_player_write_duration_seconds",
            "database_player_load_duration_seconds",
            "uuid_allocated_total",
            "uuid_rpc_calls_total",
            "uuid_node_fix_id",
        }, "game")
        support.contains(game_metrics_body, 'code="FORBIDDEN"')
        -- 启动即完成 UUID 节点编号申请，并与 player_cmd gen_uuid 返回的 fix_id 一致
        local boot_fix_id_str = ("\n" .. game_metrics_body .. "\n"):match(
            '\nuuid_node_fix_id%{service="%.uuid_mgr"%} (%d+)\n')
        local boot_fix_id = tonumber(boot_fix_id_str)
        assert(boot_fix_id and boot_fix_id >= 1, "阶段 1 启动后应已分配合法 fix_id: " .. tostring(boot_fix_id_str))

        local uuid_status, uuid_body = post_gm(game_admin_host, admin_secret, "player_cmd", {
            player_id = login_a.player_id,
            command = "gen_uuid",
            args = {},
        })
        support.equal(uuid_status, 200, "阶段 1 POST /gm/player_cmd gen_uuid 应返回 200")
        support.equal(uuid_body and uuid_body.ok, true)
        local generated_uuid = uuid_body and uuid_body.result and uuid_body.result.uuid
        assert(type(generated_uuid) == "string" and #generated_uuid == 13, "应返回 13 位 Base32 UUID")
        local phase1_fix_id = uuid.split(generated_uuid).fix_id
        support.equal(phase1_fix_id, boot_fix_id, "阶段 1 生成 UUID 的 fix_id 应与启动登记编号一致")

        -- 18. 设置开服时间并开启维护（含带 '.' 邮箱白名单），验证停服重启后维护状态持久化不丢失且不覆盖开服时间
        local expected_open_time = os.time() - 3600
        local open_st, open_body = post_gm(game_admin_host, admin_secret, "set_open_time", {
            open_time = expected_open_time,
        })
        support.equal(open_st, 200, "阶段 1 POST /gm/set_open_time 应返回 200")
        support.equal(open_body and open_body.ok, true)

        local expected_maint_at = os.time() + 1800
        local p1_maint_st, p1_maint_body = post_gm(game_admin_host, admin_secret, "maintenance", {
            enabled = true,
            maintain_at = expected_maint_at,
            whitelist = { "smoke_alice", "qa.tester@example.com" },
        })
        support.equal(p1_maint_st, 200, "阶段 1 停服前开启维护 POST /gm/maintenance 应返回 200")
        support.equal(p1_maint_body and p1_maint_body.ok, true)

        support.write(state_file, assert(cjson.encode({
            player_a_id = login_a.player_id,
            player_a_count = 43,
            player_b_id = login_b.player_id,
            player_b_count = 7,
            uuid_fix_id = phase1_fix_id,
            expected_open_time = expected_open_time,
            expected_maint_at = expected_maint_at,
        })))
    end, debug.traceback)

    pcall(support.write, demo_path, original_demo_source)
    client_a2:close()
    client_b:close()
    client_a:close()
    assert(ok, err)
    io.stderr:write("TWO_NODE_SMOKE_PHASE1_OK\n")
    io.stderr:flush()
end

---@param game_admin_host string
---@param admin_secret string
---@param player_id string
---@param op_id string
---@param kind string
---@param payload table
---@param expected_status string
---@param timeout_ticks integer
---@return table result
local function wait_inbox_dedup_status(
    game_admin_host,
    admin_secret,
    player_id,
    op_id,
    kind,
    payload,
    expected_status,
    timeout_ticks
)
    local deadline = skynet.now() + timeout_ticks
    local last_status = nil
    while true do
        local st, body = post_gm(game_admin_host, admin_secret, "inbox_enqueue", {
            player_id = player_id,
            id = op_id,
            kind = kind,
            payload = payload,
        })
        support.equal(st, 200, "重复投递 POST /gm/inbox_enqueue 应返回 200")
        assert(type(body) == "table" and body.ok == true and type(body.result) == "table")
        support.equal(body.result.created, false, "已消费 op.id 重投绝不能重新创建文档: " .. op_id)
        last_status = body.result.status
        if last_status == expected_status then
            return body.result
        end
        if skynet.now() >= deadline then
            error(
                string.format(
                    "等待 pending_ops %s 状态变为 %s 超时，当前=%s",
                    op_id,
                    expected_status,
                    tostring(last_status)
                )
            )
        end
        skynet.sleep(5)
    end
end

---@param a any
---@param b any
---@return boolean
local function deep_equal(a, b)
    if a == b then
        return true
    end
    if type(a) ~= "table" or type(b) ~= "table" then
        return false
    end
    for k, va in pairs(a) do
        if not deep_equal(va, b[k]) then
            return false
        end
    end
    for k in pairs(b) do
        if a[k] == nil then
            return false
        end
    end
    return true
end

---在真实 MongoDB 8.0 上验证 ORM 完整存档与多轮字段级增量（$set/$unset/整型键 Map/空容器/数组整替）往返一致性，
---并核对真实 game 节点写入的 `players` 文档结构无任何 ORM 内部字段或残留脏键。
---@param saved_player_id string
---@param db_name string
local function verify_orm_mongo_roundtrip(saved_player_id, db_name)
    local mongo_host = os.getenv("MONGO_HOST") or "127.0.0.1"
    local mongo_port = tonumber(os.getenv("MONGO_PORT")) or 27017
    local mongo_password = assert(os.getenv("MONGO_ROOT_PASSWORD"), "缺少 MONGO_ROOT_PASSWORD")
    local client = mongo.client({
        host = mongo_host,
        port = mongo_port,
        username = "root",
        password = mongo_password,
        authdb = "admin",
    })
    local ok, err = xpcall(function()
        local db = client:getDB(db_name)
        local wc = { w = 1, j = true }

        -- 1. 核对真实 game 节点落盘的 players 四字段文档结构干净且完整
        local real_player = assert(
            db:getCollection("players"):findOne({ player_id = saved_player_id }),
            "MongoDB 缺少真实玩家存档: " .. tostring(saved_player_id)
        )
        support.equal(real_player.player_id, saved_player_id)
        assert(type(real_player._save_seq) == "number")
        assert(type(real_player.data) == "table")
        support.equal(real_player.data.account, "smoke_alice")
        assert(type(real_player.modules) == "table" and type(real_player.modules.demo) == "table")
        assert(type(real_player.modules.demo.echo_count) == "number" and real_player.modules.demo.echo_count >= 43)
        for k in pairs(real_player) do
            assert(
                k == "_id" or k == "player_id" or k == "_save_seq" or k == "data" or k == "modules",
                "players 顶层不应存在多余字段: " .. tostring(k)
            )
        end

        -- 2. 使用 mongodb-orm 自带工具离线编译包含 struct/map<int32,msg>/map<string,bool>/repeated 的测试 Schema
        local tmp_dir = os.tmpname()
        os.remove(tmp_dir)
        assert(os.execute(string.format('mkdir -p "%s"', tmp_dir)))
        local out_file = tmp_dir .. "/rt_schema.lua"
        local proto_file = assert(io.open(tmp_dir .. "/rt.proto", "w"))
        proto_file:write([[
syntax = "proto3";
package rt;

message RtItem {
  int32 id = 1;
  int64 count = 2;
  string tag = 3;
}

message RtBag {
  map<int32, RtItem> items = 1;
  int32 capacity = 2;
  repeated int32 slots = 3;
  map<string, bool> flags = 4;
}

message RtPlayer {
  string account = 1;
  RtBag bag = 2;
}
]])
        proto_file:close()
        local gen_ok = os.execute(string.format('sh ../game/tools/gen_save_schema.sh "%s" "%s"', tmp_dir, out_file))
        assert(gen_ok, "生成 ORM 往返测试 Schema 失败")
        local rt_schema = assert(loadfile(out_file, "t"))()
        os.execute(string.format('rm -rf "%s"', tmp_dir))

        local col_name = "orm_roundtrip_smoke"
        db:runCommand("drop", col_name)

        local function apply_and_verify(doc, label)
            local dirty, update = orm.commit_mongo(doc, { plain = true })
            assert(dirty, label .. " 应产生增量")
            local reply = db:runCommand("update", col_name, "updates", {
                bson.encode({
                    q = { player_id = "rt-1" },
                    u = update,
                    upsert = false,
                    multi = false,
                }),
            }, "writeConcern", wc)
            assert(reply.ok == 1 and reply.n == 1 and not reply.writeErrors, label .. " MongoDB 增量写入失败")

            local fetched = assert(db:getCollection(col_name):findOne({ player_id = "rt-1" }), label .. " 回读失败")
            fetched._id = nil
            fetched.player_id = nil
            local reloaded = rt_schema.RtPlayer.new(fetched)
            local expected_b = orm.export(doc)
            local reloaded_c = orm.export(reloaded)
            assert(
                deep_equal(expected_b, reloaded_c),
                string.format("%s 增量回读 B != C\nB=%s\nC=%s", label, cjson.encode(expected_b), cjson.encode(reloaded_c))
            )
            return reloaded
        end

        -- 初始完整建档插入
        local doc = rt_schema.RtPlayer.new({
            account = "rt_user",
            bag = {
                capacity = 100,
                items = {
                    [1001] = { id = 1001, count = 10, tag = "sword" },
                    [1002] = { id = 1002, count = 5, tag = "potion" },
                },
                slots = { 1001, 1002 },
                flags = { starter = true, promo = true },
            },
        })
        local init_doc = orm.export(doc)
        init_doc.player_id = "rt-1"
        local ins_reply = db:runCommand("insert", col_name, "documents", { bson.encode(init_doc) }, "writeConcern", wc)
        assert(ins_reply.ok == 1 and ins_reply.n == 1, "ORM 往返初始插入失败")

        -- 轮次 1：深层字段修改 + 整数键新增/删除($unset) + 数组变更 + 字符串 map 删除($unset)
        doc.bag.items[1001].count = 25
        doc.bag.items[1002] = nil
        doc.bag.items[1003] = { id = 1003, count = 1, tag = "shield" }
        orm.insert(doc.bag.slots, 1003)
        orm.remove(doc.bag.slots, 2)
        doc.bag.flags.promo = nil
        doc.bag.flags.vip = true
        apply_and_verify(doc, "round1-mixed-delta")

        -- 轮次 2：清空 map、删光最后一个元素、清空数组，验证空容器明确落盘且 B == C
        doc.bag.items = {}
        doc.bag.flags.starter = nil
        doc.bag.flags.vip = nil
        doc.bag.slots = {}
        apply_and_verify(doc, "round2-empty-containers")

        -- 轮次 3：整体替换嵌套对象后再次字段级修改，验证无父子路径冲突且 B == C
        doc.bag = {
            capacity = 200,
            items = { [2001] = { id = 2001, count = 9, tag = "gem" } },
            slots = { 2001 },
            flags = { upgraded = true },
        }
        apply_and_verify(doc, "round3-replace-struct")

        doc.bag.capacity = 250
        doc.bag.items[2001].count = 12
        apply_and_verify(doc, "round4-post-replace-delta")

        -- 无变化时 commit_mongo 返回 false
        local clean_dirty, clean_update = orm.commit_mongo(doc, { plain = true })
        assert(clean_dirty == false and next(clean_update) == nil, "无变化时不应产生增量")

        db:runCommand("drop", col_name)
    end, debug.traceback)
    client:disconnect()
    assert(ok, err)
end

---@param ws_url string
---@param auth_secret string
---@param admin_secret string
---@param game_admin_host string
---@param state_file string
---@param expected_demo_name string
---@param area_id string
local function run_phase2(ws_url, auth_secret, admin_secret, game_admin_host, state_file, expected_demo_name, area_id)
    local saved_state = assert(cjson.decode(support.read(state_file)), "无法读取阶段 1 状态文件")
    local expected_a_pid = assert(saved_state.player_a_id, "阶段 1 状态文件缺少 player_a_id")
    local expected_a_count = assert(saved_state.player_a_count, "阶段 1 状态文件缺少 player_a_count")
    local expected_b_pid = assert(saved_state.player_b_id, "阶段 1 状态文件缺少 player_b_id")
    local expected_b_count = assert(saved_state.player_b_count, "阶段 1 状态文件缺少 player_b_count")
    local expected_uuid_fix_id = assert(saved_state.uuid_fix_id, "阶段 1 状态文件缺少 uuid_fix_id")

    local client_a = GameClient:new({ url = ws_url })
    local client_b = GameClient:new({ url = ws_url })
    local ok, err = xpcall(function()
        httpc.timeout = HTTP_TIMEOUT_TICKS

        -- 重启后零玩家在内存：先验证对真正未加载的离线玩家 B 投递 pending_ops
        local online_status, online_body = post_gm(game_admin_host, admin_secret, "online", {})
        support.equal(online_status, 200, "重启后 POST /gm/online 应返回 200")
        support.equal(online_body.result.online, 0)
        support.equal(online_body.result.loaded, 0)

        -- 验证重启后阶段 1 的同 _id 仍保留在 pending_ops 且为 done，重投绝不重插
        local replay_p1_status, replay_p1_body = post_gm(game_admin_host, admin_secret, "inbox_enqueue", {
            player_id = expected_b_pid,
            id = "smoke-inbox-grant-phase1",
            kind = "demo_grant",
            payload = { count = 5 },
        })
        support.equal(replay_p1_status, 200, "重启后同 _id 重投应返回 200")
        support.equal(replay_p1_body and replay_p1_body.ok, true)
        support.equal(replay_p1_body.result.created, false, "重启后阶段 1 同 _id 绝不重插")
        support.equal(replay_p1_body.result.status, "done", "重启后阶段 1 文档应保持 status=done")

        local inbox2_status, inbox2_body = post_gm(game_admin_host, admin_secret, "inbox_enqueue", {
            player_id = expected_b_pid,
            id = "smoke-inbox-grant-phase2",
            kind = "demo_grant",
            payload = { count = 5 },
        })
        support.equal(inbox2_status, 200, "重启后离线投递 POST /gm/inbox_enqueue 应返回 200")
        support.equal(inbox2_body and inbox2_body.ok, true)
        support.equal(inbox2_body.result.created, true)
        support.equal(inbox2_body.result.status, "pending")

        -- 验证重启后持久化维护状态仍生效：非白名单 B 被拒(MAINTENANCE)，白名单 A 照常登录，且 server_meta 保留 open_time 与数组白名单
        local token_b = auth.sign_hmac("smoke_bob", os.time() + 240, auth_secret)
        client_b:connect()
        local maint_restart_b_frame, maint_restart_b_body = assert(client_b:login(token_b, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-b-maint-restart", channel = "smoke" },
        }))
        support.equal(
            maint_restart_b_frame.code,
            game_error.MAINTENANCE,
            "重启后持久化维护状态应仍拦截非白名单玩家 B"
        )
        support.equal(maint_restart_b_body, nil)
        client_b:close()

        do
            local mclient = mongo.client({
                host = os.getenv("MONGO_HOST") or "127.0.0.1",
                port = tonumber(os.getenv("MONGO_PORT") or "27017"),
                username = "root",
                password = assert(os.getenv("MONGO_ROOT_PASSWORD"), "缺少 MONGO_ROOT_PASSWORD"),
                authdb = "admin",
            })
            local ok_m, err_m = xpcall(function()
                local meta_doc = assert(
                    mclient:getDB("skynet_game_" .. area_id):getCollection("server_meta"):findOne({ _id = "server:1" }),
                    "重启后 server_meta 文档应存在"
                )
                support.equal(meta_doc.open_time, saved_state.expected_open_time, "写维护状态不得覆盖 open_time")
                support.equal(meta_doc.maintenance_enabled, true, "server_meta 应持久化 maintenance_enabled=true")
                support.equal(meta_doc.maintenance_maintain_at, saved_state.expected_maint_at)
                assert(
                    type(meta_doc.maintenance_whitelist) == "table"
                    and meta_doc.maintenance_whitelist[1] == "qa.tester@example.com"
                    and meta_doc.maintenance_whitelist[2] == "smoke_alice",
                    "maintenance_whitelist 应以排序账号数组存入 MongoDB（支持含 '.' 邮箱）"
                )
            end, debug.traceback)
            mclient:disconnect()
            assert(ok_m, err_m)
        end

        -- 验证 A 停机存盘 + 重启加载持久化（白名单在维护期仍可登录，延续 set_count=42 + EchoReq=43 -> 44）
        client_a:connect()
        local token_a = auth.sign_hmac("smoke_alice", os.time() + 240, auth_secret)
        local login_a_frame, login_a_res = assert(client_a:login(token_a, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-a-restart", channel = "smoke" },
        }))
        support.equal(login_a_frame.code, game_error.OK, "重启后白名单 Client A 登录应成功")
        support.equal(login_a_res.player_id, expected_a_pid, "重启后应保持同一 player_id")
        local ready_a_p2 = assert(client_a:ready())
        support.equal(ready_a_p2.code, game_error.OK, "重启后 Client A Ready 应成功")

        local echo_a_frame, echo_a = assert(client_a:request("EchoReq", { message = "after-restart-a" }))
        support.equal(echo_a_frame.code, game_error.OK, "重启后 A EchoRes code 应为 OK")
        support.equal(echo_a.player_id, expected_a_pid)
        support.equal(echo_a.message, "after-restart-a")
        support.equal(echo_a.count, expected_a_count + 1, "停机存盘并重启后 A Echo 计数应续接")
        support.equal(echo_a.demo_item_name, expected_demo_name)

        -- 关闭维护后验证 B 登录与离线收件箱消费
        local p2_maint_off_st, p2_maint_off_body = post_gm(game_admin_host, admin_secret, "maintenance", {
            enabled = false,
            maintain_at = 0,
            whitelist = {},
        })
        support.equal(p2_maint_off_st, 200, "阶段 2 关闭维护 POST /gm/maintenance 应返回 200")
        support.equal(p2_maint_off_body and p2_maint_off_body.ok, true)

        -- 验证 B：阶段 1 的 pending_ops 保持 done（不会重复发放），且阶段 2 离线投递的 +5 在登录时被原子认领生效
        client_b:connect()
        local login_b_frame, login_b_res = assert(client_b:login(token_b, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "dev-b-restart", channel = "smoke" },
        }))
        support.equal(login_b_frame.code, game_error.OK, "重启后 Client B 登录应成功")
        support.equal(login_b_res.player_id, expected_b_pid)
        local ready_b_p2 = assert(client_b:ready())
        support.equal(ready_b_p2.code, game_error.OK, "重启后 Client B Ready 应成功")

        local echo_b_frame, echo_b = assert(client_b:request("EchoReq", { message = "after-restart-b" }))
        support.equal(echo_b_frame.code, game_error.OK, "重启后 B EchoRes code 应为 OK")
        support.equal(
            echo_b.count,
            expected_b_count + 5 + 1,
            "重启后 B 计数应精确等于阶段 1 持久值 + 阶段 2 离线 demo_grant(5) + 本次 Echo(1)"
        )
        support.equal(echo_b.demo_item_name, expected_demo_name)

        wait_inbox_dedup_status(
            game_admin_host,
            admin_secret,
            expected_b_pid,
            "smoke-inbox-grant-phase2",
            "demo_grant",
            { count = 5 },
            "done",
            300
        )
        local echo_b2_frame, echo_b2 = assert(client_b:request("EchoReq", { message = "after-restart-b-dedup" }))
        support.equal(echo_b2_frame.code, game_error.OK)
        support.equal(echo_b2.count, expected_b_count + 5 + 2, "阶段 2 同 _id 重投绝不重复加次数")

        local stuck2_status, stuck2_body = post_gm(game_admin_host, admin_secret, "inbox_stuck", {
            stale_sec = 0,
        })
        support.equal(stuck2_status, 200, "阶段 2 POST /gm/inbox_stuck 应返回 200")
        support.equal(stuck2_body and stuck2_body.ok, true)
        support.equal(stuck2_body.result.count, 0, "阶段 2 消费后不应存在任何滞留 claimed 或 failed 条目")

        -- 节点重启后启动期即精确复用阶段 1 的固定节点编号
        support.equal(read_uuid_fix_id_metric(game_admin_host), expected_uuid_fix_id, "重启后应立即复用阶段 1 fix_id")
        local uuid2_status, uuid2_body = post_gm(game_admin_host, admin_secret, "player_cmd", {
            player_id = expected_a_pid,
            command = "gen_uuid",
            args = {},
        })
        support.equal(uuid2_status, 200, "重启后 POST /gm/player_cmd gen_uuid 应返回 200")
        support.equal(uuid2_body and uuid2_body.ok, true)
        local phase2_fix_id = uuid.split(assert(uuid2_body.result.uuid)).fix_id
        support.equal(phase2_fix_id, expected_uuid_fix_id, "重启后应精确复用同一节点固定编号")

        -- 真实 MongoDB 8.0 ORM 增量往返一致性校验（B == C）及 players 文档核查
        verify_orm_mongo_roundtrip(expected_a_pid, "skynet_game_" .. area_id)
    end, debug.traceback)

    client_b:close()
    client_a:close()
    assert(ok, err)
    io.stderr:write("TWO_NODE_SMOKE_PHASE2_OK\n")
    io.stderr:flush()
end

---@param ws_url1 string
---@param ws_url2 string
---@param auth_secret string
---@param admin_secret string
---@param game_admin1 string
---@param game_admin2 string
---@param area_id string
---@param prev_area_id string
local function run_phase3_dual_server(
    ws_url1,
    ws_url2,
    auth_secret,
    admin_secret,
    game_admin1,
    game_admin2,
    area_id,
    prev_area_id
)
    local c1 = GameClient:new({ url = ws_url1 })
    local c2 = GameClient:new({ url = ws_url2 })
    local c1_retry = GameClient:new({ url = ws_url1 })
    local c2_retry = GameClient:new({ url = ws_url2 })
    local mongo_host = os.getenv("MONGO_HOST") or "127.0.0.1"
    local mongo_port = tonumber(os.getenv("MONGO_PORT")) or 27017
    local mongo_password = assert(os.getenv("MONGO_ROOT_PASSWORD"), "缺少 MONGO_ROOT_PASSWORD")
    local mclient = mongo.client({
        host = mongo_host,
        port = mongo_port,
        username = "root",
        password = mongo_password,
        authdb = "admin",
    })

    local ok, err = xpcall(function()
        httpc.timeout = HTTP_TIMEOUT_TICKS
        local db = mclient:getDB("skynet_game_" .. area_id)

        -- 1. 双服启动即按 game-1 / game-2 分配不同固定节点编号
        local boot_fix1 = read_uuid_fix_id_metric(game_admin1)
        local boot_fix2 = read_uuid_fix_id_metric(game_admin2)
        assert(
            boot_fix1 >= 1 and boot_fix2 >= 1 and boot_fix1 ~= boot_fix2,
            string.format("双服启动分配的 UUID fix_id 必须独立: %s vs %s", tostring(boot_fix1), tostring(boot_fix2))
        )
        local node1_doc = assert(db:getCollection("counters"):findOne({ _id = "uuid_node:game-1" }))
        local node2_doc = assert(db:getCollection("counters"):findOne({ _id = "uuid_node:game-2" }))
        support.equal(node1_doc.fix_id, boot_fix1)
        support.equal(node2_doc.fix_id, boot_fix2)

        -- 2. 同一账号分别登录同大区的 1 服和 2 服：得到两个独立角色
        local token = auth.sign_hmac("dual_alice", os.time() + 240, auth_secret)
        c1:connect()
        local f1, l1 = assert(c1:login(token, { client_version = "1.0.0" }))
        support.equal(f1.code, game_error.OK, "dual_alice 登录 1 服应成功")
        support.equal(assert(c1:ready()).code, game_error.OK)

        c2:connect()
        local f2, l2 = assert(c2:login(token, { client_version = "1.0.0" }))
        support.equal(f2.code, game_error.OK, "dual_alice 登录 2 服应成功")
        support.equal(assert(c2:ready()).code, game_error.OK)

        assert(
            l1.player_id ~= l2.player_id,
            string.format("同大区双服同账号应分配独立角色 ID: s1=%s s2=%s", tostring(l1.player_id), tostring(l2.player_id))
        )

        local e1_f, e1 = assert(c1:request("EchoReq", { message = "srv1" }))
        support.equal(e1_f.code, game_error.OK)
        support.equal(e1.count, 1)
        local e2_f, e2 = assert(c2:request("EchoReq", { message = "srv2" }))
        support.equal(e2_f.code, game_error.OK)
        support.equal(e2.count, 1)

        -- 3. 两个服生成 UUID 的 fix_id 与各自启动登记编号一致
        local u1_st, u1_body = post_gm(game_admin1, admin_secret, "player_cmd", {
            player_id = l1.player_id,
            command = "gen_uuid",
            args = {},
        })
        support.equal(u1_st, 200)
        support.equal(u1_body and u1_body.ok, true)
        local fix1 = uuid.split(assert(u1_body.result.uuid)).fix_id

        local u2_st, u2_body = post_gm(game_admin2, admin_secret, "player_cmd", {
            player_id = l2.player_id,
            command = "gen_uuid",
            args = {},
        })
        support.equal(u2_st, 200)
        support.equal(u2_body and u2_body.ok, true)
        local fix2 = uuid.split(assert(u2_body.result.uuid)).fix_id

        support.equal(fix1, boot_fix1)
        support.equal(fix2, boot_fix2)

        -- 4. 独立开服时间：server_meta 按 server:1 / server:2 分开存储，互不覆盖
        local t1, t2 = 1710000100, 1710099900
        local ot1_st, ot1_body = post_gm(game_admin1, admin_secret, "set_open_time", { open_time = t1 })
        support.equal(ot1_st, 200)
        support.equal(ot1_body and ot1_body.ok, true)
        local ot2_st, ot2_body = post_gm(game_admin2, admin_secret, "set_open_time", { open_time = t2 })
        support.equal(ot2_st, 200)
        support.equal(ot2_body and ot2_body.ok, true)

        local meta1 = assert(db:getCollection("server_meta"):findOne({ _id = "server:1" }))
        local meta2 = assert(db:getCollection("server_meta"):findOne({ _id = "server:2" }))
        support.equal(meta1.open_time, t1)
        support.equal(meta2.open_time, t2)

        -- 5. 跨服封号拒绝：在 1 服传 2 服的 player_id 必须返回 NOT_FOUND
        local xban_st, xban_body = post_gm(game_admin1, admin_secret, "ban", {
            player_id = l2.player_id,
            ban_until = os.time() + 3600,
        })
        support.equal(xban_st, 404)
        support.equal(xban_body and xban_body.ok, false)
        support.equal(xban_body.code, game_error.NOT_FOUND, "跨服按 player_id 封号应返回 NOT_FOUND")

        -- 6. 按服封角色：在 1 服封 dual_alice，1 服被踢且重登被拒，2 服照常可登且保留原角色
        local ban1_st, ban1_body = post_gm(game_admin1, admin_secret, "ban", {
            account = "dual_alice",
            ban_until = os.time() + 3600,
        })
        support.equal(ban1_st, 200)
        support.equal(ban1_body and ban1_body.ok, true)
        support.equal(ban1_body.result.player_id, l1.player_id)
        local kick_push = assert(c1:wait_push("KickPush", 500), "1 服应踢出被封角色")
        support.equal(kick_push.body.reason, game_error.KICK_BANNED)

        c1_retry:connect()
        local denied_f = assert(c1_retry:login(token, { client_version = "1.0.0" }))
        support.equal(denied_f.code, game_error.BANNED, "1 服被封角色重登应被拒")

        c2:close()
        c2_retry:connect()
        local ok2_f, ok2_res = assert(c2_retry:login(token, { client_version = "1.0.0" }))
        support.equal(ok2_f.code, game_error.OK, "2 服同账号应不受 1 服封号影响")
        support.equal(ok2_res.player_id, l2.player_id)
        support.equal(assert(c2_retry:ready()).code, game_error.OK)

        -- 7. 大区库隔离：大区 99 不应存在大区 77 的账号
        local prev_db = mclient:getDB("skynet_game_" .. prev_area_id)
        assert(
            prev_db:getCollection("accounts"):findOne({ account = "dual_alice" }) == nil,
            "不同 AREA_ID 的 MongoDB 库应完全隔离"
        )
    end, debug.traceback)

    mclient:disconnect()
    c2_retry:close()
    c1_retry:close()
    c2:close()
    c1:close()
    assert(ok, err)
    io.stderr:write("DUAL_SERVER_SMOKE_OK\n")
    io.stderr:flush()
end

skynet.start(function()
    local ok, failure = xpcall(function()
        local phase = os.getenv("TEST_SMOKE_PHASE") or "1"
        local ws_url = assert(os.getenv("TEST_GATE_WS_URL"), "缺少 TEST_GATE_WS_URL")
        local auth_secret = assert(os.getenv("TEST_AUTH_SECRET"), "缺少 TEST_AUTH_SECRET")
        local admin_secret = assert(os.getenv("TEST_ADMIN_SECRET"), "缺少 TEST_ADMIN_SECRET")
        local data_dir = os.getenv("TEST_DATA_DIR") or "../../data"
        local gate_admin_host = os.getenv("TEST_GATE_ADMIN_HOST") or "127.0.0.1:19201"
        local game_admin_host = os.getenv("TEST_GAME_ADMIN_HOST") or "127.0.0.1:19202"
        local state_file = assert(os.getenv("TEST_STATE_FILE"), "缺少 TEST_STATE_FILE")

        assert(protobuf.load("../../proto"))
        protocol.attach()
        game_error.attach()

        local area_id = os.getenv("TEST_AREA_ID") or "99"
        local prev_area_id = os.getenv("TEST_PREV_AREA_ID") or "99"
        local expected_demo_name = load_expected_demo_name(data_dir)
        if phase == "1" then
            run_phase1(
                ws_url,
                auth_secret,
                admin_secret,
                data_dir,
                gate_admin_host,
                game_admin_host,
                state_file,
                expected_demo_name
            )
        elseif phase == "2" then
            run_phase2(ws_url, auth_secret, admin_secret, game_admin_host, state_file, expected_demo_name, area_id)
        elseif phase == "3" then
            local ws_url2 = assert(os.getenv("TEST_GATE2_WS_URL"), "缺少 TEST_GATE2_WS_URL")
            local game_admin2 = assert(os.getenv("TEST_GAME2_ADMIN_HOST"), "缺少 TEST_GAME2_ADMIN_HOST")
            run_phase3_dual_server(
                ws_url,
                ws_url2,
                auth_secret,
                admin_secret,
                game_admin_host,
                game_admin2,
                area_id,
                prev_area_id
            )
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
