local pb = require("pb")
local protobuf = require("helper.protobuf")
local hash = require("helper.hash")
local protocol = require("game.protocol")
local game_error = require("game.error")

describe("game.protocol & game.error", function()
    before_each(function()
        protocol.reset()
        game_error.reset()
        assert.is_true(protobuf.load("../../proto"))
    end)

    after_each(function()
        protocol.reset()
        game_error.reset()
    end)

    it("支持显式与惰性 attach，并正确建立 FNV-1a 消息 ID 与 Req/Res/Push 映射", function()
        assert.are.equal(16, protocol.HEADER_SIZE)
        assert.is_nil(pb.type(".game.Envelope"))

        -- 显式 attach
        assert.is_true(protocol.attach())

        local echo_req_id = assert(protocol.id_of("EchoReq"))
        assert.are.equal(hash.fnv1a32("game.EchoReq"), echo_req_id)
        assert.are.equal(echo_req_id, protocol.id_of("game.EchoReq"))
        assert.are.equal("EchoReq", protocol.name_of(echo_req_id))
        assert.are.equal("game.EchoReq", protocol.full_name("EchoReq"))
        assert.are.equal("game.EchoReq", protocol.full_name("game.EchoReq"))
        assert.are.equal("EchoRes", protocol.response_of("EchoReq"))
        assert.are.equal("EchoRes", protocol.response_of("game.EchoReq"))

        assert.is_true(protocol.is_request("PingReq"))
        assert.is_true(protocol.is_request("LoginReq"))
        assert.is_true(protocol.is_request("ReconnectReq"))
        assert.is_true(protocol.is_request("GmReq"))
        assert.is_true(protocol.is_request("EchoReq"))
        assert.is_true(protocol.is_request("NoticeReq"))
        assert.is_false(protocol.is_request("EchoRes"))
        assert.is_false(protocol.is_request("NoticePush"))
        assert.is_false(protocol.is_request("UnknownReq"))

        assert.is_true(protocol.is_push("KickPush"))
        assert.is_true(protocol.is_push("SystemNoticePush"))
        assert.is_true(protocol.is_push("NewDayPush"))
        assert.is_true(protocol.is_push("NoticePush"))
        assert.is_false(protocol.is_push("EchoReq"))
        assert.is_nil(protocol.name_of(999999))
        assert.is_nil(protocol.id_of("NoSuchMessage"))

        -- 重置后验证惰性 attach
        protocol.reset()
        assert.are.equal(echo_req_id, protocol.id_of("EchoReq"))
    end)

    it("完成 16 字节大端固定二进制帧头与请求、响应、推送、错误帧编解码", function()
        protocol.attach()

        local raw_req_payload = protocol.encode_payload("EchoReq", { message = "hello" })
        local req_bytes = protocol.encode_request("EchoReq", { message = "hello" }, 11)
        assert.are.equal(16 + #raw_req_payload, #req_bytes)
        local raw_id, raw_seq, raw_sid, raw_code = string.unpack(">I4I4I4i4", req_bytes)
        assert.are.equal(protocol.id_of("EchoReq"), raw_id)
        assert.are.equal(11, raw_seq)
        assert.are.equal(0, raw_sid)
        assert.are.equal(0, raw_code)
        assert.are.equal(raw_req_payload, req_bytes:sub(17))

        local req_frame, req_err = protocol.decode_frame(req_bytes)
        assert.is_nil(req_err)
        local checked_req = assert(req_frame)
        assert.are.equal(protocol.id_of("EchoReq"), checked_req.id)
        assert.are.equal(11, checked_req.seq)
        assert.are.equal(0, checked_req.sid)
        assert.are.equal(0, checked_req.code)
        assert.are.equal(raw_req_payload, checked_req.payload)
        assert.are.equal("", checked_req.error)
        local req_body = protocol.decode_payload("EchoReq", checked_req.payload)
        assert.are.equal("hello", req_body.message)

        local res_bytes = protocol.encode_response("EchoRes", {
            message = "hello",
            count = 2,
            player_id = "100001",
            demo_item_name = "Demo Alpha",
        }, 11, 42)
        local res_id, res_seq, res_sid, res_code = string.unpack(">I4I4I4i4", res_bytes)
        assert.are.equal(protocol.id_of("EchoRes"), res_id)
        assert.are.equal(11, res_seq)
        assert.are.equal(42, res_sid)
        assert.are.equal(0, res_code)
        local res_frame = assert(protocol.decode_frame(res_bytes))
        assert.are.equal(protocol.id_of("EchoRes"), res_frame.id)
        assert.are.equal(11, res_frame.seq)
        assert.are.equal(42, res_frame.sid)
        assert.are.equal(0, res_frame.code)
        assert.are.equal("", res_frame.error)
        local res_body = protocol.decode_payload("EchoRes", res_frame.payload)
        assert.are.equal(2, res_body.count)
        assert.are.equal("100001", res_body.player_id)
        assert.are.equal("Demo Alpha", res_body.demo_item_name)

        local push_bytes = protocol.encode_push("KickPush", {
            reason = game_error.KICK_DUPLICATE_LOGIN,
            fatal = true,
            message = "duplicate login",
        }, 7)
        local push_frame = assert(protocol.decode_frame(push_bytes))
        assert.are.equal(protocol.id_of("KickPush"), push_frame.id)
        assert.are.equal(0, push_frame.seq)
        assert.are.equal(7, push_frame.sid)
        assert.are.equal(0, push_frame.code)
        assert.are.equal("", push_frame.error)
        local push_body = protocol.decode_payload("KickPush", push_frame.payload)
        assert.are.equal(4001, push_body.reason)
        assert.is_true(push_body.fatal)

        -- code ~= 0 时尾部直接为裸 UTF-8 错误文本，payload 为空
        local err_bytes = protocol.encode_error(game_error.UNAUTHORIZED, 5, 0, "need login", "EchoReq")
        assert.are.equal(16 + #"need login", #err_bytes)
        local err_id, err_seq, err_sid, err_code = string.unpack(">I4I4I4i4", err_bytes)
        assert.are.equal(protocol.id_of("EchoReq"), err_id)
        assert.are.equal(5, err_seq)
        assert.are.equal(0, err_sid)
        assert.are.equal(401, err_code)
        assert.are.equal("need login", err_bytes:sub(17))
        local err_frame = assert(protocol.decode_frame(err_bytes))
        assert.are.equal(protocol.id_of("EchoReq"), err_frame.id)
        assert.are.equal(5, err_frame.seq)
        assert.are.equal(0, err_frame.sid)
        assert.are.equal(401, err_frame.code)
        assert.are.equal("need login", err_frame.error)
        assert.are.equal("", err_frame.payload)

        -- 无 msg_name 与空错误文本时仅包含 16 字节帧头
        local raw_err_bytes = protocol.encode_error(game_error.PAYLOAD_TOO_LARGE)
        assert.are.equal(16, #raw_err_bytes)
        local raw_err_frame = assert(protocol.decode_frame(raw_err_bytes))
        assert.are.equal(0, raw_err_frame.id)
        assert.are.equal(0, raw_err_frame.seq)
        assert.are.equal(0, raw_err_frame.sid)
        assert.are.equal(413, raw_err_frame.code)
        assert.are.equal("", raw_err_frame.error)
        assert.are.equal("", raw_err_frame.payload)

        -- ReconnectReq.last_sid 与 ReconnectRes.head_sid 均支持 uint32 边界
        local reconn_req = protocol.decode_payload(
            "ReconnectReq",
            protocol.encode_payload("ReconnectReq", {
                player_id = "100001",
                resume_token = "tok",
                last_sid = 0xFFFFFFFF,
            })
        )
        assert.are.equal(0xFFFFFFFF, reconn_req.last_sid)
        local reconn_res = protocol.decode_payload(
            "ReconnectRes",
            protocol.encode_payload("ReconnectRes", {
                player_id = "100001",
                resume_token = "tok2",
                server_time = 1700000000000,
                head_sid = 0xFFFFFFFF,
            })
        )
        assert.are.equal(0xFFFFFFFF, reconn_res.head_sid)
    end)

    it("严格校验帧头字段整数范围、短帧与非字符串边界", function()
        protocol.attach()

        -- uint32 与 int32 边界值精确往返（含大端字节序验证）
        local max_ok_bytes = protocol.encode_frame({
            id = 0xFFFFFFFF,
            seq = 0x12345678,
            sid = 0x89ABCDEF,
            code = 0,
            payload = "\x01\x02\x03",
        })
        assert.are.equal(
            "\xff\xff\xff\xff\x12\x34\x56\x78\x89\xab\xcd\xef\x00\x00\x00\x00\x01\x02\x03",
            max_ok_bytes
        )
        local max_ok = assert(protocol.decode_frame(max_ok_bytes))
        assert.are.equal(0xFFFFFFFF, max_ok.id)
        assert.are.equal(0x12345678, max_ok.seq)
        assert.are.equal(0x89ABCDEF, max_ok.sid)
        assert.are.equal(0, max_ok.code)
        assert.are.equal("\x01\x02\x03", max_ok.payload)
        assert.are.equal("", max_ok.error)

        local min_code_bytes = protocol.encode_frame({
            id = 0,
            seq = 0xFFFFFFFF,
            sid = 0xFFFFFFFF,
            code = -0x80000000,
            error = "fatal err",
        })
        assert.are.equal(
            "\x00\x00\x00\x00\xff\xff\xff\xff\xff\xff\xff\xff\x80\x00\x00\x00fatal err",
            min_code_bytes
        )
        local min_code = assert(protocol.decode_frame(min_code_bytes))
        assert.are.equal(0, min_code.id)
        assert.are.equal(0xFFFFFFFF, min_code.seq)
        assert.are.equal(0xFFFFFFFF, min_code.sid)
        assert.are.equal(-0x80000000, min_code.code)
        assert.are.equal("", min_code.payload)
        assert.are.equal("fatal err", min_code.error)

        local max_code_bytes = protocol.encode_frame({
            id = 1,
            seq = 2,
            sid = 3,
            code = 0x7FFFFFFF,
            error = "max int32",
        })
        local max_code = assert(protocol.decode_frame(max_code_bytes))
        assert.are.equal(0x7FFFFFFF, max_code.code)
        assert.are.equal("max int32", max_code.error)
        assert.are.equal("", max_code.payload)

        -- 短于 16 字节的帧与非字符串返回 nil, err 而非抛异常
        for _, short_bytes in ipairs({ "", "\x0d\x01", "\x2a\x10abc", string.rep("\0", 15) }) do
            local bad_frame, bad_err = protocol.decode_frame(short_bytes)
            assert.is_nil(bad_frame)
            assert.are.equal("frame_too_short", bad_err)
        end

        ---@type any
        local non_string = 123
        local nil_frame, nil_err = protocol.decode_frame(non_string)
        assert.is_nil(nil_frame)
        assert.are.equal("invalid_frame_bytes", nil_err)

        -- 越界 uint32 / int32 或非整数立即报错
        assert.has_error(function()
            protocol.encode_frame({ id = -1 })
        end)
        assert.has_error(function()
            protocol.encode_frame({ id = 0x100000000 })
        end)
        assert.has_error(function()
            protocol.encode_frame({ seq = -1 })
        end)
        assert.has_error(function()
            protocol.encode_frame({ seq = 0x100000000 })
        end)
        assert.has_error(function()
            protocol.encode_frame({ sid = -1 })
        end)
        assert.has_error(function()
            protocol.encode_frame({ sid = 0x100000000 })
        end)
        assert.has_error(function()
            protocol.encode_frame({ code = -0x80000001 })
        end)
        assert.has_error(function()
            protocol.encode_frame({ code = 0x80000000 })
        end)
        assert.has_error(function()
            protocol.encode_frame({ seq = 1.5 })
        end)

        -- encode_error 严禁 code == 0（避免静默发出空成功帧）
        assert.error_matches(function()
            protocol.encode_error(0, 1, 0, "should fail")
        end, "不能为 0")

        -- 非法消息名或错配方向立即报错
        assert.has_error(function()
            protocol.encode_payload("BadMessage", {})
        end)
        assert.has_error(function()
            protocol.encode_request("EchoRes", {}, 1)
        end)
        assert.has_error(function()
            protocol.encode_push("EchoReq", {})
        end)
    end)

    it("game.error 正确读取全部 ErrorCode 枚举值、名称与致命踢出判定", function()
        -- 即使在 lua-protobuf 默认 enum_as_name 模式下也能读取精确数值
        pb.option("enum_as_name")
        assert.is_true(game_error.attach())

        assert.are.equal(0, game_error.OK)
        assert.are.equal(400, game_error.BAD_REQUEST)
        assert.are.equal(401, game_error.UNAUTHORIZED)
        assert.are.equal(410, game_error.SESSION_EXPIRED)
        assert.are.equal(413, game_error.PAYLOAD_TOO_LARGE)
        assert.are.equal(429, game_error.RATE_LIMITED)
        assert.are.equal(1001, game_error.BUSY)
        assert.are.equal(1005, game_error.NOT_ONLINE)
        assert.are.equal(4001, game_error.KICK_DUPLICATE_LOGIN)
        assert.are.equal(4009, game_error.KICK_SLOW_CONSUMER)
        assert.are.equal(10001, game_error.DEMO_INVALID_TEXT)

        assert.are.equal("OK", game_error.name(0))
        assert.are.equal("SESSION_EXPIRED", game_error.name(410))
        assert.are.equal("KICK_DUPLICATE_LOGIN", game_error.name(4001))
        assert.are.equal("UNKNOWN", game_error.name(999999))
        ---@type any
        local str_code = "401"
        assert.are.equal("UNKNOWN", game_error.name(str_code))

        -- 致命踢出 vs 非致命踢出
        assert.is_true(game_error.is_fatal_kick(game_error.KICK_DUPLICATE_LOGIN))
        assert.is_true(game_error.is_fatal_kick(game_error.KICK_BANNED))
        assert.is_true(game_error.is_fatal_kick(game_error.KICK_ADMIN))
        assert.is_true(game_error.is_fatal_kick(game_error.KICK_PROTOCOL_ERROR))

        assert.is_false(game_error.is_fatal_kick(game_error.KICK_SERVER_SHUTDOWN))
        assert.is_false(game_error.is_fatal_kick(game_error.KICK_GATE_SHUTDOWN))
        assert.is_false(game_error.is_fatal_kick(game_error.KICK_SERVER_RESTARTED))
        assert.is_false(game_error.is_fatal_kick(game_error.KICK_IDLE_TIMEOUT))
        assert.is_false(game_error.is_fatal_kick(game_error.KICK_SLOW_CONSUMER))
        assert.is_false(game_error.is_fatal_kick(game_error.OK))

        -- 惰性 attach 生效
        game_error.reset()
        assert.are.equal(1001, game_error.BUSY)
    end)
end)
