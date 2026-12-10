local skynet = require("skynet")
local websocket = require("http.websocket")
local protobuf = require("helper.protobuf")
local codec = require("game.codec")
local support = require("testkit.support")

skynet.start(function()
    local ok, failure = xpcall(function()
        local url = assert(os.getenv("TEST_GATE_WS_URL"), "缺少 TEST_GATE_WS_URL")
        assert(protobuf.load("../../proto"))

        local ws = assert(websocket.connect(url, nil, 500))
        local function request(seq, cmd, body)
            local payload = body and codec.encode_message(cmd, body) or ""
            local frame = codec.encode_envelope({
                seq = seq,
                cmd = cmd,
                payload = payload,
            })
            websocket.write(ws, frame, "binary", 0x12345678)
            local raw = assert(websocket.read(ws), "等待 gate 响应失败")
            return codec.decode_envelope(raw)
        end

        local ping_env = request(1, "PingReq", { client_time = 12345 })
        support.equal(ping_env.seq, 1, "PingRes seq 应一致")
        support.equal(ping_env.code, 0, "PingRes code 应为 0")
        support.equal(ping_env.cmd, "PingRes", "应返回 PingRes")
        local ping_res = codec.decode_message("PingRes", ping_env.payload)
        support.equal(ping_res.client_time, 12345, "client_time 应回传一致")
        assert(type(ping_res.server_time) == "number" and ping_res.server_time > 0, "server_time 应大于 0")

        local echo1_env = request(2, "EchoReq", { player_id = "hero-1", message = "hello" })
        support.equal(echo1_env.seq, 2)
        support.equal(echo1_env.code, 0)
        support.equal(echo1_env.cmd, "EchoRes")
        local echo1 = codec.decode_message("EchoRes", echo1_env.payload)
        support.equal(echo1.player_id, "hero-1")
        support.equal(echo1.message, "hello")
        support.equal(echo1.count, 1, "首次 Echo 持久化计数应为 1")

        local echo2_env = request(3, "EchoReq", { player_id = "hero-1", message = "again" })
        support.equal(echo2_env.seq, 3)
        support.equal(echo2_env.code, 0)
        local echo2 = codec.decode_message("EchoRes", echo2_env.payload)
        support.equal(echo2.count, 2, "二次 Echo 持久化计数应递增至 2")

        local unknown_env = request(4, "UnknownReq", nil)
        support.equal(unknown_env.seq, 4)
        support.equal(unknown_env.code, 404, "未知命令应返回 404")

        websocket.close(ws, 1000, "done")
        io.stderr:write("TWO_NODE_SMOKE_OK\n")
        io.stderr:flush()
    end, debug.traceback)
    if not ok then
        io.stderr:write(tostring(failure) .. "\n")
        io.stderr:flush()
    end
    os.exit(ok and 0 or 1)
end)
