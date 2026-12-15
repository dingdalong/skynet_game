local skynet = require("skynet")
local httpc = require("http.httpc")
local websocket = require("http.websocket")
local cjson = require("cjson.safe")
local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local auth = require("game.auth")
local SignedRequest = require("game.signed_request")
local support = require("testkit.support")
local GameClient = require("game_client")

local HTTP_TIMEOUT_TICKS = 500
local gm_nonce_seq = 0

---@return string
local function next_nonce()
    gm_nonce_seq = gm_nonce_seq + 1
    return string.format("fault-nonce-%d-%d", os.time(), gm_nonce_seq)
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
---@return integer status
---@return table? decoded
---@return string raw_body
local function post_gm(game_admin_host, admin_secret, command, payload)
    local path = "/gm/" .. command
    local body_str = encode_json_body(payload)
    local headers = SignedRequest.sign("POST", path, "", body_str, admin_secret, os.time(), next_nonce())
    headers["content-type"] = "application/json"
    local status, raw_body = httpc.request("POST", game_admin_host, path, nil, headers, body_str)
    local decoded = type(raw_body) == "string" and raw_body ~= "" and cjson.decode(raw_body) or nil
    return status, decoded, raw_body
end

---@param game_admin_host string
---@param admin_secret string
---@return { online: integer, loaded: integer }
local function query_online(game_admin_host, admin_secret)
    local status, body, raw = post_gm(game_admin_host, admin_secret, "online", {})
    support.equal(status, 200, "POST /gm/online 应返回 200: " .. tostring(raw))
    assert(type(body) == "table" and body.ok == true and type(body.result) == "table", "POST /gm/online 返回格式非法")
    return body.result
end

---@param game_admin_host string
---@param admin_secret string
---@param expected_online integer?
---@param expected_loaded integer?
---@param timeout_ticks integer
---@param label string
---@return { online: integer, loaded: integer }
local function wait_online_state(game_admin_host, admin_secret, expected_online, expected_loaded, timeout_ticks, label)
    local deadline = skynet.now() + timeout_ticks
    local last_stats = nil
    while true do
        local ok, stats = pcall(query_online, game_admin_host, admin_secret)
        if ok and type(stats) == "table" then
            last_stats = stats
            local online_ok = expected_online == nil or stats.online == expected_online
            local loaded_ok = expected_loaded == nil or stats.loaded == expected_loaded
            if online_ok and loaded_ok then
                return stats
            end
        end
        if skynet.now() >= deadline then
            error(
                string.format(
                    "%s 超时: expected(online=%s, loaded=%s) got(online=%s, loaded=%s)",
                    label,
                    tostring(expected_online),
                    tostring(expected_loaded),
                    tostring(last_stats and last_stats.online),
                    tostring(last_stats and last_stats.loaded)
                )
            )
        end
        skynet.sleep(10)
    end
end

---@param barrier_dir string
---@param name string
local function write_barrier(barrier_dir, name)
    local tmp = barrier_dir .. "/" .. name .. ".tmp"
    local final = barrier_dir .. "/" .. name
    support.write(tmp, "ready\n")
    assert(os.rename(tmp, final), "写入同步屏障失败: " .. final)
end

---@param barrier_dir string
---@param name string
---@param timeout_ticks integer
local function wait_barrier(barrier_dir, name, timeout_ticks)
    local path = barrier_dir .. "/" .. name
    local deadline = skynet.now() + timeout_ticks
    while true do
        local f = io.open(path, "rb")
        if f then
            f:close()
            return
        end
        if skynet.now() >= deadline then
            error("等待同步屏障超时: " .. path)
        end
        skynet.sleep(5)
    end
end

---@param ws_url string
---@param timeout_ticks integer
---@return integer ws
local function connect_ws_with_retry(ws_url, timeout_ticks)
    local deadline = skynet.now() + timeout_ticks
    local last_err = nil
    while true do
        local ok, ws_or_err = pcall(websocket.connect, ws_url, nil, 200)
        if ok and ws_or_err then
            return ws_or_err
        end
        last_err = ws_or_err
        if skynet.now() >= deadline then
            error("重试连接 WebSocket 失败: " .. tostring(last_err))
        end
        skynet.sleep(5)
    end
end

---@param ws_url string
---@param timeout_ticks integer
---@return testkit.GameClient
local function connect_client_with_retry(ws_url, timeout_ticks)
    local deadline = skynet.now() + timeout_ticks
    local last_err = nil
    while true do
        local client = GameClient:new({ url = ws_url })
        local ok, err = pcall(client.connect, client, ws_url, 200)
        if ok then
            return client
        end
        last_err = err
        client:close()
        if skynet.now() >= deadline then
            error("重试连接 GameClient 失败: " .. tostring(last_err))
        end
        skynet.sleep(5)
    end
end

---@param client testkit.GameClient
---@param ws_url string
---@param token string
---@param opts table
---@param timeout_ticks integer
---@return game.Frame frame
---@return table? body
local function login_with_retry_after_restart(client, ws_url, token, opts, timeout_ticks)
    local deadline = skynet.now() + timeout_ticks
    local last_err = nil
    while true do
        if client:is_closed() then
            local ok_conn, conn_err = pcall(client.connect, client, ws_url, 200)
            if not ok_conn then
                last_err = conn_err
                if skynet.now() >= deadline then
                    error("重启后连接 gate 重试超时: " .. tostring(last_err))
                end
                skynet.sleep(20)
            end
        end
        if not client:is_closed() then
            local frame, body = client:login(token, opts)
            if frame ~= nil and frame.code ~= game_error.SERVER_BUSY then
                return frame, body
            end
            last_err = frame and ("code=" .. tostring(frame.code)) or tostring(body)
            if skynet.now() >= deadline then
                error("重启后登录重试超时: " .. tostring(last_err))
            end
            skynet.sleep(20)
        end
    end
end

---场景 1（gate 硬杀重启 SB-002 重连 + gate_boot 隔离 + 租约接管重连）与场景 2（game 硬杀重启 SERVER_RESTARTED 保活踢出）。
---@param ws_url string
---@param auth_secret string
---@param admin_secret string
---@param game_admin_host string
---@param barrier_dir string
local function run_crash_drills(ws_url, auth_secret, admin_secret, game_admin_host, barrier_dir)
    local client_a = GameClient:new({ url = ws_url })
    local client_b = GameClient:new({ url = ws_url })
    local client_c = GameClient:new({ url = ws_url })

    local ok, err = xpcall(function()
        httpc.timeout = HTTP_TIMEOUT_TICKS
        local expire = os.time() + 240
        local token_a = auth.sign_hmac("fault_s1_alice", expire, auth_secret)
        local token_b = auth.sign_hmac("fault_s1_bob", expire, auth_secret)
        local token_c = auth.sign_hmac("fault_s2_charlie", expire, auth_secret)

        -- ===== 场景 1：真实 gate kill -KILL 硬杀与重启 =====
        client_a:connect()
        local login_a_frame, login_a = assert(client_a:login(token_a, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s1-a", channel = "fault" },
        }))
        support.equal(login_a_frame.code, game_error.OK, "S1 Client A 登录应成功")
        local ready_a_f = assert(client_a:ready())
        support.equal(ready_a_f.code, game_error.OK, "S1 Client A Ready 应成功")
        local pid_a = assert(login_a and login_a.player_id, "S1 Client A 应返回 player_id")

        local echo_a1_frame, echo_a1 = assert(client_a:request("EchoReq", { message = "s1-before-gate-kill" }))
        support.equal(echo_a1_frame.code, game_error.OK, "S1 Client A 首次 Echo 应成功")
        support.equal(echo_a1.count, 1, "S1 Client A 首次 Echo 计数应为 1")
        local saved_token_a = assert(client_a.resume_token, "S1 Client A 应持有 resume_token")
        local saved_last_sid_a = client_a.last_sid
        assert(saved_last_sid_a > 0, "S1 Client A 断线前 last_sid 应大于 0")

        wait_online_state(game_admin_host, admin_secret, 1, 1, 300, "S1 gate 硬杀前在线态")
        -- 等待 gate #1 首次 1s 探活 ping 到达 @login，确保 login 记录旧 gate_boot
        skynet.sleep(150)

        -- 通知外壳立即 kill -KILL gate 并启动新 gate（新 gate_boot，session_id 重置从 1 开始）
        write_barrier(barrier_dir, "s1_kill_gate")
        wait_barrier(barrier_dir, "s1_gate_restarted", 1500)

        assert(client_a:wait_close(500), "S1 gate 硬杀后 Client A 旧连接应断开")
        wait_online_state(game_admin_host, admin_secret, nil, 1, 500, "S1 gate 硬杀后 A 保留内存租约待接管")

        -- Client B 登录新 gate（在新 gate 上分配 session_id=1，与 A 在旧 gate 的 session_id=1 碰撞）
        client_b:connect()
        local login_b_frame, login_b = assert(client_b:login(token_b, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s1-b", channel = "fault" },
        }))
        support.equal(login_b_frame.code, game_error.OK, "S1 新 gate 重连后 Client B 登录应成功")
        local ready_b_f = assert(client_b:ready())
        support.equal(ready_b_f.code, game_error.OK, "S1 Client B Ready 应成功")
        local pid_b = assert(login_b and login_b.player_id, "S1 Client B 应返回 player_id")
        assert(pid_b ~= pid_a, "S1 Client B 与 Client A player_id 应不同")

        local echo_b1_frame, echo_b1 = assert(client_b:request("EchoReq", { message = "s1-bob-1" }))
        support.equal(echo_b1_frame.code, game_error.OK)
        support.equal(echo_b1.count, 1)
        support.equal(echo_b1.player_id, pid_b)

        -- B 向仍在宽限期的 A 发送 NoticeReq，验证 B（持有新 gate session_id=1）零串包泄漏
        local notice_frame, notice_res = assert(client_b:request("NoticeReq", {
            target_player_id = pid_a,
            message = "s1-after-gate-crash",
        }))
        support.equal(notice_frame.code, game_error.OK)
        support.equal(notice_res.delivered, true)

        local leaked, leak_err = client_b:wait_push("NoticePush", 30)
        support.equal(leaked, nil, "S1 复用 session_id=1 的 B 不得收到发给 A 的推送帧")
        support.equal(leak_err, "timeout")

        local echo_b2_frame, echo_b2 = assert(client_b:request("EchoReq", { message = "s1-bob-2" }))
        support.equal(echo_b2_frame.code, game_error.OK)
        support.equal(echo_b2.count, 2)

        -- A 通过新 gate 重连补帧，验证跨 gate 崩溃重连成功、收到离线推送且 count 保留
        client_a:connect()
        local reconn_frame, reconn_res = assert(client_a:reconnect({
            player_id = pid_a,
            resume_token = saved_token_a,
            last_sid = saved_last_sid_a,
        }))
        support.equal(reconn_frame.code, game_error.OK, "S1 Client A 在新 gate 上 ReconnectReq 应成功")
        support.equal(reconn_res.player_id, pid_a)
        assert(reconn_res.resume_token ~= saved_token_a, "S1 重连后应轮换 resume_token")
        assert(reconn_res.head_sid > saved_last_sid_a, "S1 重连 head_sid 应大于断线前 last_sid")

        local replayed = assert(client_a:wait_push("NoticePush", 500), "S1 A 重连后应补发 NoticePush")
        support.equal(replayed.body.from_player_id, pid_b)
        support.equal(replayed.body.message, "s1-after-gate-crash")

        local echo_a2_frame, echo_a2 = assert(client_a:request("EchoReq", { message = "s1-after-gate-restart" }))
        support.equal(echo_a2_frame.code, game_error.OK)
        support.equal(echo_a2.player_id, pid_a)
        support.equal(echo_a2.count, 2, "S1 A 重连后应保留崩溃前的 Echo 计数并递增至 2")

        local echo_b3_frame, echo_b3 = assert(client_b:request("EchoReq", { message = "s1-bob-3" }))
        support.equal(echo_b3_frame.code, game_error.OK)
        support.equal(echo_b3.count, 3)

        client_a:close()
        client_b:close()

        -- ===== 场景 2：真实 game kill -KILL 硬杀与重启（gate 探活踢出 SERVER_RESTARTED） =====
        -- 此时 gate #2 已在场景 1 中完成对 game #1 的 ping，并缓存了旧 game_boot
        client_c:connect()
        local login_c_frame, login_c = assert(client_c:login(token_c, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s2-c", channel = "fault" },
        }))
        support.equal(login_c_frame.code, game_error.OK, "S2 Client C 登录应成功")
        local ready_c_f = assert(client_c:ready())
        support.equal(ready_c_f.code, game_error.OK, "S2 Client C Ready 应成功")
        local pid_c = assert(login_c and login_c.player_id, "S2 Client C 应返回 player_id")

        local echo_c1_frame, echo_c1 = assert(client_c:request("EchoReq", { message = "s2-before-game-kill" }))
        support.equal(echo_c1_frame.code, game_error.OK)
        support.equal(echo_c1.count, 1)

        -- 保持 Client C 在线，通知外壳 kill -KILL game 并重启新 game
        write_barrier(barrier_dir, "s2_kill_game")

        local kick = assert(client_c:wait_push("KickPush", 1000), "S2 game 硬杀重启后在线客户端应收到 KickPush")
        support.equal(
            kick.body.reason,
            game_error.KICK_SERVER_RESTARTED,
            "S2 踢出原因应为 KICK_SERVER_RESTARTED"
        )
        support.equal(kick.body.fatal, false, "S2 KICK_SERVER_RESTARTED fatal 应为 false")
        assert(client_c:wait_close(500), "S2 收到 KICK_SERVER_RESTARTED 后 gate 应主动关闭连接")

        wait_barrier(barrier_dir, "s2_game_restarted", 1500)

        -- 重启后的 game 就绪后，Client C 重新登录并正常收发业务请求
        local relogin_frame, relogin_res = login_with_retry_after_restart(client_c, ws_url, token_c, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s2-c-relogin", channel = "fault" },
        }, 800)
        support.equal(relogin_frame.code, game_error.OK, "S2 game 重启恢复后重新登录应成功")
        support.equal(relogin_res.player_id, pid_c, "S2 重启后应保持同一 MongoDB player_id")
        local relogin_ready_c = assert(client_c:ready())
        support.equal(relogin_ready_c.code, game_error.OK, "S2 Client C 重登 Ready 应成功")

        local echo_c2_frame, echo_c2 = assert(client_c:request("EchoReq", { message = "s2-after-game-restart" }))
        support.equal(echo_c2_frame.code, game_error.OK)
        support.equal(echo_c2.player_id, pid_c)
        assert(echo_c2.count >= 1, "S2 重启后 Echo 计数应有效")
    end, debug.traceback)

    client_c:close()
    client_b:close()
    client_a:close()
    assert(ok, err)
    io.stderr:write("FAULT_SUITE_CRASH_OK\n")
    io.stderr:flush()
end

---场景 3（宽限期到期 on_logout + 存盘 + 卸载 + SESSION_EXPIRED）与场景 6（真实 MongoDB 并发首次建号竞态 + BUSY 重试）。
---@param ws_url string
---@param auth_secret string
---@param admin_secret string
---@param game_admin_host string
local function run_grace_and_race(ws_url, auth_secret, admin_secret, game_admin_host)
    local client = GameClient:new({ url = ws_url })
    local race_clients = {}
    local c_follow = GameClient:new({ url = ws_url })

    local ok, err = xpcall(function()
        httpc.timeout = HTTP_TIMEOUT_TICKS
        local expire = os.time() + 240

        -- ===== 场景 3：租约到期（session_timeout_sec=2）存盘卸载、SESSION_EXPIRED 与不断连静默超期自动回收 =====
        local token_s3 = auth.sign_hmac("fault_s3_grace", expire, auth_secret)
        client:connect()
        local login_frame, login_res = assert(client:login(token_s3, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s3-grace", channel = "fault" },
        }))
        support.equal(login_frame.code, game_error.OK, "S3 登录应成功")
        local ready_s3 = assert(client:ready())
        support.equal(ready_s3.code, game_error.OK, "S3 Ready 应成功")
        local pid_s3 = assert(login_res and login_res.player_id)
        local tok_s3 = assert(client.resume_token)

        local echo1_frame, echo1 = assert(client:request("EchoReq", { message = "s3-before-grace-expire" }))
        support.equal(echo1_frame.code, game_error.OK)
        support.equal(echo1.count, 1)
        local last_sid_s3 = client.last_sid
        assert(last_sid_s3 > 0)

        wait_online_state(game_admin_host, admin_secret, 1, 1, 300, "S3 断线前在线态")
        client:close()

        -- 等待租约到期触发 on_logout + flush_save + unload（online==0 且 loaded==0）
        wait_online_state(game_admin_host, admin_secret, 0, 0, 800, "S3 断线后租约到期存盘卸载")

        -- 到期后发送 ReconnectReq -> 必须返回 ErrorCode.SESSION_EXPIRED (410)
        client:connect()
        local rec_frame, rec_body = assert(client:reconnect({
            player_id = pid_s3,
            resume_token = tok_s3,
            last_sid = last_sid_s3,
        }))
        support.equal(rec_frame.code, game_error.SESSION_EXPIRED, "S3 租约到期后重连应返回 SESSION_EXPIRED (410)")
        support.equal(rec_body, nil)

        -- 同一连接上重新 LoginReq 应成功，且持久化 count 从 1 续接至 2
        local relogin_frame, relogin_res = assert(client:login(token_s3, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s3-relogin", channel = "fault" },
        }))
        support.equal(relogin_frame.code, game_error.OK, "S3 过期后重新登录应成功")
        support.equal(relogin_res.player_id, pid_s3)
        local relogin_ready_s3 = assert(client:ready())
        support.equal(relogin_ready_s3.code, game_error.OK, "S3 重登 Ready 应成功")

        local echo2_frame, echo2 = assert(client:request("EchoReq", { message = "s3-after-grace-expire" }))
        support.equal(echo2_frame.code, game_error.OK)
        support.equal(echo2.count, 2, "S3 租约卸载落盘后重登 Echo 计数应续接至 2")

        -- 不断开 WS 也不发心跳：验证 agent 租约到期自动踢出 KICK_IDLE_TIMEOUT 并卸载（不依赖 disconnect 通知）
        local idle_kick = assert(client:wait_push("KickPush", 600), "S3 静默超过 session_timeout_sec 应收到 KICK_IDLE_TIMEOUT")
        support.equal(idle_kick.body.reason, game_error.KICK_IDLE_TIMEOUT)
        support.equal(idle_kick.body.fatal, false)
        assert(client:wait_close(500), "S3 静默超时后网关应关闭连接")
        wait_online_state(game_admin_host, admin_secret, 0, 0, 500, "S3 静默超时后完全卸载")

        -- ===== 场景 6：真实 MongoDB 并发首次登录建号竞态 + BUSY 过渡防卡死 =====
        local token_race = auth.sign_hmac("fault_s6_concurrent_new", expire, auth_secret)
        local concurrency = 3
        for i = 1, concurrency do
            local c = GameClient:new({ url = ws_url })
            c:connect()
            race_clients[i] = c
        end

        local results = {}
        local remaining = concurrency
        local main_co = coroutine.running()

        for i = 1, concurrency do
            skynet.fork(function()
                local frame, body = race_clients[i]:login(token_race, {
                    client_version = "1.0.0",
                    client_info = { platform = "test", device_id = "s6-race-" .. i, channel = "fault" },
                })
                results[i] = { frame = frame, body = body }
                remaining = remaining - 1
                if remaining == 0 and main_co ~= nil then
                    skynet.wakeup(main_co)
                end
            end)
        end
        if remaining > 0 then
            skynet.wait(main_co)
        end

        local ok_count = 0
        local busy_count = 0
        local race_pid = nil
        for i = 1, concurrency do
            local r = assert(results[i], "S6 缺少并发登录结果 #" .. i)
            assert(
                r.frame ~= nil,
                string.format("S6 并发登录 #%d 不应出现传输异常/崩溃: %s", i, tostring(r.body))
            )
            if r.frame.code == game_error.OK then
                ok_count = ok_count + 1
                assert(type(r.body) == "table" and type(r.body.player_id) == "string" and r.body.player_id ~= "")
                if race_pid == nil then
                    race_pid = r.body.player_id
                else
                    support.equal(r.body.player_id, race_pid, "S6 并发建号所有成功分支必须映射到同一 player_id")
                end
            elseif r.frame.code == game_error.BUSY then
                busy_count = busy_count + 1
            else
                error(
                    string.format(
                        "S6 并发登录 #%d 返回非预期错误码: code=%s err=%s",
                        i,
                        tostring(r.frame.code),
                        tostring(r.frame.error)
                    )
                )
            end
        end

        assert(ok_count >= 1, "S6 并发首次登录至少应有 1 个成功")
        support.equal(ok_count + busy_count, concurrency, "S6 全部并发请求仅允许返回 OK 或 BUSY")
        assert(race_pid ~= nil, "S6 应分配非空 player_id")

        for i = 1, #race_clients do
            race_clients[i]:close()
        end

        -- 后续跟进 LoginReq 必须干净成功（无卡死忙锁）且映射同一 MongoDB player_id
        c_follow:connect()
        local follow_frame, follow_res = assert(c_follow:login(token_race, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s6-follow", channel = "fault" },
        }))
        support.equal(follow_frame.code, game_error.OK, "S6 并发竞态后重试登录应干净成功")
        support.equal(follow_res.player_id, race_pid, "S6 后续登录必须复用唯一 MongoDB accounts 映射")
        local follow_ready = assert(c_follow:ready())
        support.equal(follow_ready.code, game_error.OK, "S6 后续登录 Ready 应成功")

        local echo_s6_frame, echo_s6 = assert(c_follow:request("EchoReq", { message = "s6-after-race" }))
        support.equal(echo_s6_frame.code, game_error.OK)
        support.equal(echo_s6.player_id, race_pid)
        support.equal(echo_s6.count, 1)
    end, debug.traceback)

    c_follow:close()
    for i = 1, #race_clients do
        race_clients[i]:close()
    end
    client:close()
    assert(ok, err)
    io.stderr:write("FAULT_SUITE_GRACE_RACE_OK\n")
    io.stderr:flush()
end

---场景 4：回放环断档（replay_ring_size=3）、伪造 last_sid、失效与已轮换 resume_token 校验。
---@param ws_url string
---@param auth_secret string
---@param admin_secret string
---@param game_admin_host string
local function run_replay_ring(ws_url, auth_secret, admin_secret, game_admin_host)
    local client_a = GameClient:new({ url = ws_url })
    local client_b = GameClient:new({ url = ws_url })

    local ok, err = xpcall(function()
        httpc.timeout = HTTP_TIMEOUT_TICKS
        local expire = os.time() + 240
        local token_a = auth.sign_hmac("fault_s4_alice", expire, auth_secret)
        local token_b = auth.sign_hmac("fault_s4_bob", expire, auth_secret)

        client_a:connect()
        local login_a_frame, login_a = assert(client_a:login(token_a, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s4-a", channel = "fault" },
        }))
        support.equal(login_a_frame.code, game_error.OK, "S4 Client A 登录应成功")
        local ready_a_s4 = assert(client_a:ready())
        support.equal(ready_a_s4.code, game_error.OK, "S4 Client A Ready 应成功")
        local pid_a = assert(login_a and login_a.player_id)
        local tok_1 = assert(client_a.resume_token)

        client_b:connect()
        local login_b_frame, login_b = assert(client_b:login(token_b, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s4-b", channel = "fault" },
        }))
        support.equal(login_b_frame.code, game_error.OK, "S4 Client B 登录应成功")
        local ready_b_s4 = assert(client_b:ready())
        support.equal(ready_b_s4.code, game_error.OK, "S4 Client B Ready 应成功")
        assert(login_b and login_b.player_id ~= pid_a)

        -- 先执行一次合法重连以轮换 resume_token（tok_1 -> tok_2），便于后续验证旧轮换令牌被拒绝
        client_a:close()
        wait_online_state(game_admin_host, admin_secret, 1, 2, 300, "S4 首次断线进入宽限期")

        client_a:connect()
        local rot_frame, rot_res = assert(client_a:reconnect({
            player_id = pid_a,
            resume_token = tok_1,
            last_sid = 0,
        }))
        support.equal(rot_frame.code, game_error.OK, "S4 首次合法重连应成功")
        local tok_2 = assert(rot_res and rot_res.resume_token)
        assert(tok_2 ~= tok_1, "S4 重连必须轮换 resume_token")

        -- A 再次断线进入宽限期，B 发送 5 条 NoticeReq 冲爆 replay_ring_size=3（淘汰 sid=1..2，保留 3..5）
        client_a:close()
        wait_online_state(game_admin_host, admin_secret, 1, 2, 300, "S4 二次断线进入宽限期")

        for i = 1, 5 do
            local nf, nr = assert(client_b:request("NoticeReq", {
                target_player_id = pid_a,
                message = "s4-ring-evict-" .. i,
            }))
            support.equal(nf.code, game_error.OK)
            support.equal(nr.delivered, true)
        end
        skynet.sleep(25)

        client_a:connect()

        -- (a1) 使用已轮换淘汰的旧 resume_token (tok_1) -> SESSION_EXPIRED (410)
        local rot_stale_frame, rot_stale_body = assert(client_a:reconnect({
            player_id = pid_a,
            resume_token = tok_1,
            last_sid = 5,
        }))
        support.equal(rot_stale_frame.code, game_error.SESSION_EXPIRED, "S4 已轮换旧 resume_token 应返回 SESSION_EXPIRED")
        support.equal(rot_stale_body, nil)

        -- (a2) 使用完全错误的 resume_token -> SESSION_EXPIRED (410)
        local bad_tok_frame, bad_tok_body = assert(client_a:reconnect({
            player_id = pid_a,
            resume_token = "wrong-forged-resume-token",
            last_sid = 5,
        }))
        support.equal(bad_tok_frame.code, game_error.SESSION_EXPIRED, "S4 错误 resume_token 应返回 SESSION_EXPIRED")
        support.equal(bad_tok_body, nil)

        -- (b) 使用当前合法 tok_2 但伪造 last_sid=9999 (> head_sid) -> SESSION_EXPIRED (410)
        local forged_sid_frame, forged_sid_body = assert(client_a:reconnect({
            player_id = pid_a,
            resume_token = tok_2,
            last_sid = 9999,
        }))
        support.equal(forged_sid_frame.code, game_error.SESSION_EXPIRED, "S4 伪造超大 last_sid 应返回 SESSION_EXPIRED")
        support.equal(forged_sid_body, nil)

        -- (c) 使用当前合法 tok_2 但 last_sid=0 已被回放环淘汰断档 -> SESSION_EXPIRED (410)
        local gap_frame, gap_body = assert(client_a:reconnect({
            player_id = pid_a,
            resume_token = tok_2,
            last_sid = 0,
        }))
        support.equal(gap_frame.code, game_error.SESSION_EXPIRED, "S4 回放环淘汰断档 last_sid=0 应返回 SESSION_EXPIRED")
        support.equal(gap_body, nil)

        -- 确认 A 仍驻留宽限期内存（loaded==2），证明上述 410 均由令牌/序列号/环断档精确触发而非宽限期超时
        local stats = query_online(game_admin_host, admin_secret)
        support.equal(stats.online, 1, "S4 校验拒绝重连后 A 仍未在线")
        support.equal(stats.loaded, 2, "S4 校验拒绝重连后 A 仍驻留内存")

        -- 使用全新 LoginReq 干净恢复
        local fresh_frame, fresh_res = assert(client_a:login(token_a, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s4-a-fresh", channel = "fault" },
        }))
        support.equal(fresh_frame.code, game_error.OK, "S4 全新 LoginReq 应干净恢复")
        support.equal(fresh_res.player_id, pid_a)
        local fresh_ready = assert(client_a:ready())
        support.equal(fresh_ready.code, game_error.OK, "S4 全新登录 Ready 应成功")

        local echo_frame, echo_res = assert(client_a:request("EchoReq", { message = "s4-recovered" }))
        support.equal(echo_frame.code, game_error.OK)
        support.equal(echo_res.player_id, pid_a)
        support.equal(echo_res.count, 1)
    end, debug.traceback)

    client_b:close()
    client_a:close()
    assert(ok, err)
    io.stderr:write("FAULT_SUITE_REPLAY_OK\n")
    io.stderr:flush()
end

---场景 5：gate 实时防护（连接数上限 max_connections=4、超长帧 413、令牌桶限流 429、未登录超时踢出）。
---@param ws_url string
local function run_gate_protections(ws_url)
    local held = {}
    local raw_ws = nil
    local client_rl = nil
    local client_idle = nil

    local ok, err = xpcall(function()
        -- (a) 连接数上限 max_connections=4：保持 4 条活跃连接，第 5 条必须被干净拒绝
        for i = 1, 4 do
            local c = GameClient:new({ url = ws_url })
            c:connect()
            local ping_f, ping_b = assert(c:request("PingReq", { client_time = 100 + i }))
            support.equal(ping_f.code, game_error.OK, "S5 占位连接 #" .. i .. " PingReq 应成功")
            support.equal(ping_b.client_time, 100 + i)
            held[i] = c
        end

        local ok_fifth, ws_fifth_or_err = pcall(websocket.connect, ws_url, nil, 300)
        if ok_fifth and ws_fifth_or_err then
            pcall(websocket.close, ws_fifth_or_err, 1000, "unexpected")
        end
        assert(not ok_fifth, "S5 超过 max_connections=4 的第 5 条连接应被网关拒绝")

        -- 确认既有连接未受超额建连影响
        local still_ok_f, still_ok_b = assert(held[1]:request("PingReq", { client_time = 201 }))
        support.equal(still_ok_f.code, game_error.OK)
        support.equal(still_ok_b.client_time, 201)

        for i = 1, #held do
            held[i]:close()
        end
        held = {}

        -- (b) 超长帧（> max_frame_bytes=256）-> ErrorCode.PAYLOAD_TOO_LARGE (413)
        raw_ws = connect_ws_with_retry(ws_url, 300)
        websocket.write(raw_ws, string.rep("A", 300), "binary", 0x13572468)
        local raw_resp = assert(websocket.read(raw_ws), "S5 超长帧应收到错误响应帧")
        local over_frame = assert(protocol.decode_frame(raw_resp), "S5 超长帧错误响应应可解码")
        support.equal(over_frame.code, game_error.PAYLOAD_TOO_LARGE, "S5 超长帧应返回 PAYLOAD_TOO_LARGE (413)")
        support.equal(over_frame.seq, 0, "S5 超长帧在解码前拒绝，seq 应为 0")
        support.equal(over_frame.error, "payload too large")
        pcall(websocket.close, raw_ws, 1000, "bye")
        raw_ws = nil

        -- (c) 突发限流（rate_capacity=3, rate_per_sec=0）-> 第 4 帧返回 ErrorCode.RATE_LIMITED (429)
        client_rl = connect_client_with_retry(ws_url, 300)
        for i = 1, 3 do
            local pf, pb = assert(client_rl:request("PingReq", { client_time = 300 + i }))
            support.equal(pf.code, game_error.OK, "S5 令牌桶额度内第 " .. i .. " 帧应放行")
            support.equal(pb.client_time, 300 + i)
        end
        local rl_frame, rl_body = assert(client_rl:request("PingReq", { client_time = 304 }))
        support.equal(rl_frame.code, game_error.RATE_LIMITED, "S5 超出令牌桶容量应返回 RATE_LIMITED (429)")
        support.equal(rl_frame.error, "rate limited")
        support.equal(rl_body, nil)
        client_rl:close()
        client_rl = nil

        -- (d) 未登录空闲超时（login_timeout_sec=2）：建连不发 LoginReq，网关下发 KICK_IDLE_TIMEOUT 并关连
        client_idle = connect_client_with_retry(ws_url, 300)
        local kick = assert(client_idle:wait_push("KickPush", 600), "S5 未登录超时应收到 KickPush")
        support.equal(kick.body.reason, game_error.KICK_IDLE_TIMEOUT, "S5 未登录超时原因应为 KICK_IDLE_TIMEOUT")
        support.equal(kick.body.fatal, false, "S5 未登录超时 fatal 应为 false")
        assert(client_idle:wait_close(500), "S5 未登录超时后网关应关闭连接")
    end, debug.traceback)

    if client_idle then
        client_idle:close()
    end
    if client_rl then
        client_rl:close()
    end
    if raw_ws then
        pcall(websocket.close, raw_ws, 1000, "cleanup")
    end
    for i = 1, #held do
        held[i]:close()
    end
    assert(ok, err)
    io.stderr:write("FAULT_SUITE_GATE_PROTECT_OK\n")
    io.stderr:flush()
end

---场景 7（真实 MongoDB 故障演练：运行期断库下线交接+重登 BUSY+恢复落库 + 关服断库 Database 暂停排空与恢复自动退出）：
---Part A:
---1. Charlie 登录、Ready 并完成 Echo×2；外壳切断 MongoDB；
---2. 断库期间继续 Echo×2（count=4）并断线，宽限期到期后 Agent 交接 .database 立即释放玩家（loaded=0）；
---3. 核验 /metrics 上报 database_pending_players=1；待进入 3s 退避窗口后恢复 MongoDB 连通性，
---   立即重登命中 Database.load_player 待写保护返回 ErrorCode.BUSY；
---4. 等待退避唤醒排空落库后重登成功且 Echo 续接为 5；
---Part B:
---5. 两名玩家登录、Ready 并制造未落盘脏状态（Echo 计数分别为 3 与 4）；
---6. 外壳阻断 MongoDB 并触发真实 skynet-stop：验证两名玩家立即收到 KICK_SERVER_SHUTDOWN 下线，
---   Agent 交接后关闭，.database 保持 closing 暂停退出、.alert 保持 ready；
---7. 外壳恢复 MongoDB 后 .database 自动排空并 exit(0)；
---8. 重启 game 后两名玩家重新登录并再发一次 Echo，验证计数连续（4 与 5），未发生丢档或回档。
---@param ws_url string
---@param auth_secret string
---@param admin_secret string
---@param game_admin_host string
---@param barrier_dir string
local function run_shutdown_save_recover(ws_url, auth_secret, admin_secret, game_admin_host, barrier_dir)
    local client_c = GameClient:new({ url = ws_url })
    local client_a = GameClient:new({ url = ws_url })
    local client_b = GameClient:new({ url = ws_url })

    local ok, err = xpcall(function()
        httpc.timeout = HTTP_TIMEOUT_TICKS
        local expire = os.time() + 240
        local token_c = auth.sign_hmac("fault_s5_charlie", expire, auth_secret)
        local token_a = auth.sign_hmac("fault_s5_alice", expire, auth_secret)
        local token_b = auth.sign_hmac("fault_s5_bob", expire, auth_secret)

        -- ===== Part A：运行期 MongoDB 断开 -> 下线交接释放 -> 重登 BUSY -> 恢复按序落库 =====
        client_c:connect()
        local lf_c = assert(client_c:login(token_c, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s5-c", channel = "fault" },
        }))
        support.equal(lf_c.code, game_error.OK, "S5 Part A Charlie 登录应成功")
        support.equal(assert(client_c:ready()).code, game_error.OK, "S5 Part A Charlie Ready 应成功")
        for i = 1, 2 do
            local ef, er = assert(client_c:request("EchoReq", { message = "s5-c-" .. i }))
            support.equal(ef.code, game_error.OK)
            support.equal(er.count, i)
        end

        write_barrier(barrier_dir, "s5_block_runtime")
        wait_barrier(barrier_dir, "s5_runtime_blocked", 1000)

        -- 断库期间玩家继续操作并断线，宽限期结束后 Agent 交接 .database 应正常释放玩家
        for i = 3, 4 do
            local ef, er = assert(client_c:request("EchoReq", { message = "s5-c-" .. i }))
            support.equal(ef.code, game_error.OK)
            support.equal(er.count, i)
        end
        client_c:close()

        wait_online_state(game_admin_host, admin_secret, 0, 0, 1000, "S5 Part A 断库期间宽限期到期交接释放玩家")

        -- 校验 /metrics 暴露 database_pending_players 积压指标
        local m_status, m_body = httpc.get(game_admin_host, "/metrics")
        support.equal(m_status, 200, "S5 Part A GET /metrics 应返回 200")
        assert(
            type(m_body) == "string" and m_body:find('database_pending_players{service=".database"} 1', 1, true),
            "S5 Part A /metrics 应上报 database_pending_players=1: " .. tostring(m_body)
        )

        -- 通知外壳等待第 5 次重试进入 3s 退避窗口后恢复 MongoDB，随后立即重登命中 BUSY
        write_barrier(barrier_dir, "s5_wait_backoff_and_unblock")
        wait_barrier(barrier_dir, "s5_runtime_unblocked", 2000)

        local client_c2 = GameClient:new({ url = ws_url })
        local ok_c2, err_c2 = xpcall(function()
            client_c2:connect()
            local busy_frame = assert(client_c2:login(token_c, {
                client_version = "1.0.0",
                client_info = { platform = "test", device_id = "s5-c-busy", channel = "fault" },
            }))
            support.equal(
                busy_frame.code,
                game_error.BUSY,
                "S5 Part A 待写队列未排空期间重登必须返回 ErrorCode.BUSY"
            )

            -- 等待退避唤醒排空落库后，再次登录成功并保留断库前的全部 Echo 变更（4 -> 5）
            local deadline = skynet.now() + 800
            local relog_frame = nil
            while true do
                skynet.sleep(25)
                if client_c2:is_closed() then
                    client_c2:connect()
                end
                local f = assert(client_c2:login(token_c, {
                    client_version = "1.0.0",
                    client_info = { platform = "test", device_id = "s5-c-recover", channel = "fault" },
                }))
                if f.code == game_error.OK then
                    relog_frame = f
                    break
                end
                support.equal(f.code, game_error.BUSY, "S5 Part A 排空前仅允许返回 BUSY")
                if skynet.now() >= deadline then
                    error("S5 Part A 等待排空后重登超时")
                end
            end
            support.equal(relog_frame.code, game_error.OK)
            support.equal(assert(client_c2:ready()).code, game_error.OK)
            local ef5, er5 = assert(client_c2:request("EchoReq", { message = "s5-c-5" }))
            support.equal(ef5.code, game_error.OK)
            support.equal(er5.count, 5, "S5 Part A 断库积压排空后 Echo 计数应从 4 续接至 5")
        end, debug.traceback)
        client_c2:close()
        assert(ok_c2, err_c2)
        wait_online_state(game_admin_host, admin_secret, 0, 0, 1000, "S5 Part A 清理 Charlie 卸载")

        -- ===== Part B：关服断库 -> Agent 交接关闭 -> Database 暂停排空 -> 恢复自动退出 =====
        client_a:connect()
        local lf_a = assert(client_a:login(token_a, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s5-a", channel = "fault" },
        }))
        support.equal(lf_a.code, game_error.OK, "S5 Client A 登录应成功")
        support.equal(assert(client_a:ready()).code, game_error.OK, "S5 Client A Ready 应成功")

        client_b:connect()
        local lf_b = assert(client_b:login(token_b, {
            client_version = "1.0.0",
            client_info = { platform = "test", device_id = "s5-b", channel = "fault" },
        }))
        support.equal(lf_b.code, game_error.OK, "S5 Client B 登录应成功")
        support.equal(assert(client_b:ready()).code, game_error.OK, "S5 Client B Ready 应成功")

        for i = 1, 3 do
            local ef, er = assert(client_a:request("EchoReq", { message = "s5-a-" .. i }))
            support.equal(ef.code, game_error.OK)
            support.equal(er.count, i)
        end
        for i = 1, 4 do
            local ef, er = assert(client_b:request("EchoReq", { message = "s5-b-" .. i }))
            support.equal(ef.code, game_error.OK)
            support.equal(er.count, i)
        end

        -- 通知外壳切断 MongoDB 并向 game 发出首次 skynet-stop。
        write_barrier(barrier_dir, "s5_trigger_fault_shutdown")

        -- 即使 DB 已断且停机存盘会失败，全体在线玩家也必须第一时间收到 KICK_SERVER_SHUTDOWN 并下线。
        local kick_a, kick_a_err = client_a:wait_push("KickPush", 500)
        assert(kick_a ~= nil, "S5 Client A 应在关服时收到 KickPush: " .. tostring(kick_a_err))
        support.equal(kick_a.body.reason, game_error.KICK_SERVER_SHUTDOWN, "S5 Client A 应收到 KICK_SERVER_SHUTDOWN")
        support.equal(kick_a.body.fatal, false, "S5 KICK_SERVER_SHUTDOWN 应为可重连非致命踢人")
        assert(client_a:wait_close(500), "S5 Client A 收到踢人后应断连")

        local kick_b, kick_b_err = client_b:wait_push("KickPush", 500)
        assert(kick_b ~= nil, "S5 Client B 应在关服时收到 KickPush: " .. tostring(kick_b_err))
        support.equal(kick_b.body.reason, game_error.KICK_SERVER_SHUTDOWN, "S5 Client B 应收到 KICK_SERVER_SHUTDOWN")
        support.equal(kick_b.body.fatal, false, "S5 KICK_SERVER_SHUTDOWN 应为可重连非致命踢人")
        assert(client_b:wait_close(500), "S5 Client B 收到踢人后应断连")

        -- 等待外壳完成：核验 game 存活与 .database ready → 恢复 MongoDB → 再次 skynet-stop 正常 exit(0) → 重启 game。
        wait_barrier(barrier_dir, "s5_game_restarted", 2000)

        -- 重启后重新登录并再各发 1 次 Echo，核对内存脏状态已完整持久化（3->4，4->5）。
        local client_a2 = GameClient:new({ url = ws_url })
        local client_b2 = GameClient:new({ url = ws_url })
        local ok2, err2 = xpcall(function()
            local rf_a = assert(login_with_retry_after_restart(client_a2, ws_url, token_a, {
                client_version = "1.0.0",
                client_info = { platform = "test", device_id = "s5-a2", channel = "fault" },
            }, 1500))
            support.equal(rf_a.code, game_error.OK, "S5 重启后 Client A 登录应成功")
            support.equal(assert(client_a2:ready()).code, game_error.OK)
            local ef_a, er_a = assert(client_a2:request("EchoReq", { message = "s5-a-after" }))
            support.equal(ef_a.code, game_error.OK)
            support.equal(er_a.count, 4, "S5 重启后 Client A 计数应从 3 续到 4（停服脏档未丢失）")

            local rf_b = assert(login_with_retry_after_restart(client_b2, ws_url, token_b, {
                client_version = "1.0.0",
                client_info = { platform = "test", device_id = "s5-b2", channel = "fault" },
            }, 1500))
            support.equal(rf_b.code, game_error.OK, "S5 重启后 Client B 登录应成功")
            support.equal(assert(client_b2:ready()).code, game_error.OK)
            local ef_b, er_b = assert(client_b2:request("EchoReq", { message = "s5-b-after" }))
            support.equal(ef_b.code, game_error.OK)
            support.equal(er_b.count, 5, "S5 重启后 Client B 计数应从 4 续到 5（停服脏档未丢失）")
        end, debug.traceback)
        client_a2:close()
        client_b2:close()
        assert(ok2, err2)
    end, debug.traceback)

    client_c:close()
    client_a:close()
    client_b:close()
    assert(ok, err)
    io.stderr:write("FAULT_SUITE_SHUTDOWN_RECOVER_OK\n")
    io.stderr:flush()
end

skynet.start(function()
    local ok, failure = xpcall(function()
        local suite = assert(os.getenv("TEST_FAULT_SUITE"), "缺少 TEST_FAULT_SUITE")
        local ws_url = assert(os.getenv("TEST_GATE_WS_URL"), "缺少 TEST_GATE_WS_URL")
        local auth_secret = assert(os.getenv("TEST_AUTH_SECRET"), "缺少 TEST_AUTH_SECRET")
        local admin_secret = assert(os.getenv("TEST_ADMIN_SECRET"), "缺少 TEST_ADMIN_SECRET")
        local game_admin_host = os.getenv("TEST_GAME_ADMIN_HOST") or "127.0.0.1:19202"
        local barrier_dir = os.getenv("TEST_BARRIER_DIR")

        assert(protobuf.load("../../proto"))
        protocol.attach()
        game_error.attach()

        if suite == "crash_drills" then
            assert(type(barrier_dir) == "string" and barrier_dir ~= "", "crash_drills 缺少 TEST_BARRIER_DIR")
            run_crash_drills(ws_url, auth_secret, admin_secret, game_admin_host, barrier_dir)
        elseif suite == "grace_and_race" then
            run_grace_and_race(ws_url, auth_secret, admin_secret, game_admin_host)
        elseif suite == "replay_ring" then
            run_replay_ring(ws_url, auth_secret, admin_secret, game_admin_host)
        elseif suite == "gate_protections" then
            run_gate_protections(ws_url)
        elseif suite == "shutdown_save_recover" then
            assert(type(barrier_dir) == "string" and barrier_dir ~= "", "shutdown_save_recover 缺少 TEST_BARRIER_DIR")
            run_shutdown_save_recover(ws_url, auth_secret, admin_secret, game_admin_host, barrier_dir)
        else
            error("未知 TEST_FAULT_SUITE: " .. tostring(suite))
        end
    end, debug.traceback)
    if not ok then
        io.stderr:write(tostring(failure) .. "\n")
        io.stderr:flush()
    end
    os.exit(ok and 0 or 1)
end)
