local Session = require("gate.session")

describe("gate.session", function()
    it("分配进程内单调递增 session_id 且不复用 socket fd", function()
        local s1 = Session:new({ fd = 42, ip = "10.0.0.1", now = 100 })
        local s2 = Session:new({ fd = 42, ip = "10.0.0.2", now = 101 })

        assert.are.equal(42, s1.fd)
        assert.are.equal(42, s2.fd)
        assert.are.equal(s1.session_id + 1, s2.session_id)
        assert.are.equal("connected", s1.state)
        assert.are.equal("10.0.0.1", s1.ip)
        assert.are.equal(100, s1.connected_at)
        assert.are.equal(100, s1.last_active_at)
        assert.is_nil(s1.authing_since)
        assert.is_nil(s1.player_id)
        assert.is_nil(s1.game_node)
        assert.is_nil(s1.agent_service)
        assert.are.equal(0, s1.violations)
        assert.is_false(s1.closed)
        assert.is_false(s1:can_deliver())
        assert.is_false(s1:is_online())
    end)

    it("严格校验 connected -> authing -> online -> closed 状态机迁移", function()
        local session = Session:new({ fd = 7, ip = "127.0.0.1", now = 10 })

        -- connected 状态下不能直接 bind_online 或 cancel_auth
        assert.is_false(session:bind_online("100001", "game", "agent_1", 11))
        assert.is_false(session:cancel_auth(11))

        -- connected -> authing
        assert.is_true(session:begin_auth(12))
        assert.are.equal("authing", session.state)
        assert.are.equal(12, session.authing_since)
        assert.are.equal(12, session.last_active_at)
        assert.is_true(session:can_deliver())
        assert.is_false(session:is_online())

        -- authing 期间拒绝并发 begin_auth
        assert.is_false(session:begin_auth(13))

        -- 鉴权失败可回退到 connected，且保留原始 connected_at
        assert.is_true(session:cancel_auth(14))
        assert.are.equal("connected", session.state)
        assert.is_nil(session.authing_since)
        assert.are.equal(10, session.connected_at)
        assert.are.equal(14, session.last_active_at)
        assert.is_false(session:can_deliver())

        -- 再次鉴权并绑定在线
        assert.is_true(session:begin_auth(15))
        assert.is_true(session:bind_online("100001", "game", "agent_2", 16))
        assert.are.equal("online", session.state)
        assert.is_nil(session.authing_since)
        assert.are.equal("100001", session.player_id)
        assert.are.equal("game", session.game_node)
        assert.are.equal("agent_2", session.agent_service)
        assert.are.equal(16, session.last_active_at)
        assert.is_true(session:can_deliver())
        assert.is_true(session:is_online())

        -- online 后禁止重复 begin_auth / cancel_auth / bind_online
        assert.is_false(session:begin_auth(17))
        assert.is_false(session:cancel_auth(17))
        assert.is_false(session:bind_online("100002", "game", "agent_1", 17))

        -- mark_closed 幂等，且关闭后不可复活
        assert.is_true(session:mark_closed())
        assert.are.equal("closed", session.state)
        assert.is_true(session.closed)
        assert.is_false(session:can_deliver())
        assert.is_false(session:is_online())
        assert.is_false(session:mark_closed())
        assert.is_false(session:begin_auth(20))
        assert.is_false(session:cancel_auth(20))
        assert.is_false(session:bind_online("100001", "game", "agent_2", 20))
    end)

    it("支持活跃时间刷新、单连接令牌桶限流与违规阈值计数", function()
        local now = 50
        local session = Session:new({
            fd = 9,
            ip = "192.168.1.5",
            now = now,
            rate_capacity = 2,
            rate_per_sec = 1,
            now_fn = function()
                return now
            end,
        })

        session:touch(55)
        assert.are.equal(55, session.last_active_at)

        assert.is_true(session:allow_packet(55))
        assert.is_true(session:allow_packet(55))
        assert.is_false(session:allow_packet(55))
        -- 1 秒后补充 1 个令牌
        assert.is_true(session:allow_packet(56))
        assert.is_false(session:allow_packet(56))

        local exceeded, count = session:record_violation(3)
        assert.is_false(exceeded)
        assert.are.equal(1, count)
        exceeded, count = session:record_violation(3)
        assert.is_false(exceeded)
        assert.are.equal(2, count)
        exceeded, count = session:record_violation(3)
        assert.is_true(exceeded)
        assert.are.equal(3, count)

        session:mark_closed()
        session:touch(99)
        assert.are.equal(55, session.last_active_at)
        assert.is_false(session:allow_packet(99))
    end)

    it("支持单调或显式轮换 session_id 并校验非法参数", function()
        local session = Session:new({ fd = 12, ip = "127.0.0.1", now = 10 })
        local initial_id = session.session_id

        local old1, new1 = session:rotate_session_id()
        assert.are.equal(initial_id, old1)
        assert.are.equal(initial_id + 1, new1)
        assert.are.equal(new1, session.session_id)

        local old2, new2 = session:rotate_session_id(99999)
        assert.are.equal(new1, old2)
        assert.are.equal(99999, new2)
        assert.are.equal(99999, session.session_id)

        assert.has_error(function()
            session:rotate_session_id(0)
        end)
        assert.has_error(function()
            session:rotate_session_id(-5)
        end)
        assert.has_error(function()
            session:rotate_session_id(1.5)
        end)
    end)
end)
