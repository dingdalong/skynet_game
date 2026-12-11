local base_error = require("base_error")
local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local route = require("game.route")
local push = require("game.push")
local player_call = require("game.player_call")

describe("game.route, game.push & game.player_call", function()
    before_each(function()
        protocol.reset()
        game_error.reset()
        assert.is_true(protobuf.load("../../proto"))
        protocol.attach()
        game_error.attach()
        player_call.clear_current_player()
    end)

    after_each(function()
        player_call.clear_current_player()
        protocol.reset()
        game_error.reset()
    end)

    it("game.route 按虚拟槽位确定性路由并计算拓扑摘要", function()
        local topo = {
            game_nodes = { "game_1", "game_2" },
            agents_per_game = 3,
        }

        local node_a, svc_a, idx_a = route.locate("100001", topo)
        local node_b, svc_b, idx_b = route.locate("100001", topo)
        assert.are.equal(node_a, node_b)
        assert.are.equal(svc_a, svc_b)
        assert.are.equal(idx_a, idx_b)
        assert.are.equal("agent_" .. idx_a, svc_a)

        -- 覆盖多个槽位，验证全部落入合法节点与 agent 范围
        local seen_slots = {}
        for i = 1, 200 do
            local n, s, idx = route.locate(tostring(100000 + i), topo)
            assert.is_true(n == "game_1" or n == "game_2")
            assert.is_true(idx >= 1 and idx <= 3)
            assert.are.equal("agent_" .. idx, s)
            seen_slots[n .. ":" .. idx] = true
        end
        local slot_count = 0
        for _ in pairs(seen_slots) do
            slot_count = slot_count + 1
        end
        assert.are.equal(6, slot_count)

        assert.has_error(function()
            route.locate("", topo)
        end)
        ---@type any
        local num_pid = 100001
        assert.has_error(function()
            route.locate(num_pid, topo)
        end)

        local h1 = route.topology_hash(topo)
        local h2 = route.topology_hash({ game_nodes = { "game_1", "game_2" }, agents_per_game = 3 })
        local h3 = route.topology_hash({ game_nodes = { "game_2", "game_1" }, agents_per_game = 3 })
        local h4 = route.topology_hash({ game_nodes = { "game_1", "game_2" }, agents_per_game = 2 })
        assert.are.equal(8, #h1)
        assert.are.equal(h1, h2)
        assert.are_not.equal(h1, h3)
        assert.are_not.equal(h1, h4)
    end)

    it("game.push 支持单推、分组批推、全服广播与踢人", function()
        local sent = {}
        local fake_rpc = {
            send = function(target, method, ...)
                sent[#sent + 1] = {
                    target = target,
                    method = method,
                    args = table.pack(...),
                }
                return base_error.succ
            end,
        }
        local topo = {
            game_nodes = { "game_1", "game_2" },
            agents_per_game = 2,
        }
        local opts = {
            topology = topo,
            local_node = "game_1",
            rpc = fake_rpc,
        }

        -- 找一个路由到 game_1 和一个路由到 game_2 的 player_id
        local local_pid, remote_pid
        for i = 1, 100 do
            local pid = tostring(100000 + i)
            local n = route.locate(pid, topo)
            if n == "game_1" and not local_pid then
                local_pid = pid
            elseif n == "game_2" and not remote_pid then
                remote_pid = pid
            end
            if local_pid and remote_pid then
                break
            end
        end
        assert.is_string(local_pid)
        assert.is_string(remote_pid)

        assert.are.equal(base_error.succ, push.to_player(local_pid, "NoticePush", {
            from_player_id = "100000",
            message = "hi",
        }, opts))
        assert.are.equal(1, #sent)
        assert.is_string(sent[1].target)
        assert.are.equal("push", sent[1].method)
        assert.are.equal(local_pid, sent[1].args[1])
        assert.are.equal(protocol.id_of("NoticePush"), sent[1].args[2])
        local decoded = protocol.decode_payload("NoticePush", sent[1].args[3])
        assert.are.equal("hi", decoded.message)

        assert.are.equal(base_error.succ, push.to_player(remote_pid, "NoticePush", {
            from_player_id = "100000",
            message = "remote",
        }, opts))
        assert.are.equal("table", type(sent[2].target))
        assert.are.equal("game_2", sent[2].target.node)

        -- 分组批推并去重
        sent = {}
        assert.are.equal(base_error.succ, push.to_players({ local_pid, remote_pid, local_pid }, "SystemNoticePush", {
            title = "t",
            content = "c",
        }, opts))
        assert.are.equal(2, #sent)
        assert.are.equal("push_many", sent[1].method)
        assert.are.same({ local_pid }, sent[1].args[1])
        assert.are.same({ remote_pid }, sent[2].args[1])
        assert.are.equal(sent[1].args[3], sent[2].args[3])

        -- 全服广播覆盖 2 节点 * 2 agent = 4 条 send
        sent = {}
        assert.are.equal(base_error.succ, push.broadcast("SystemNoticePush", { title = "all", content = "go" }, opts))
        assert.are.equal(4, #sent)
        assert.are.equal(".agent_1", sent[1].target)
        assert.are.equal(".agent_2", sent[2].target)
        assert.are.same({ node = "game_2", service = "@agent_1" }, sent[3].target)
        assert.are.same({ node = "game_2", service = "@agent_2" }, sent[4].target)

        -- kick 缺省 fatal 自动查 game.error.is_fatal_kick
        sent = {}
        assert.are.equal(base_error.succ, push.kick(local_pid, game_error.KICK_DUPLICATE_LOGIN, nil, "dup", opts))
        assert.are.equal("kick", sent[1].method)
        assert.are.equal(local_pid, sent[1].args[1])
        assert.are.equal(4001, sent[1].args[2])
        assert.is_true(sent[1].args[3])
        assert.are.equal("dup", sent[1].args[4])

        -- 拒绝非 Push 消息
        assert.has_error(function()
            push.to_player(local_pid, "EchoReq", { message = "no" }, opts)
        end)
    end)

    it("game.player_call 阻断同玩家同步死锁并支持跨玩家同步调用与异步发送", function()
        local calls = {}
        local next_rpc_result = { base_error.succ, { ok = true, result = { delivered = true } } }
        local fake_rpc = {
            call = function(target, method, ...)
                calls[#calls + 1] = { kind = "call", target = target, method = method, args = table.pack(...) }
                return table.unpack(next_rpc_result)
            end,
            call_timeout = function(target, ticks, method, ...)
                calls[#calls + 1] = {
                    kind = "call_timeout",
                    target = target,
                    ticks = ticks,
                    method = method,
                    args = table.pack(...),
                }
                return table.unpack(next_rpc_result)
            end,
            send = function(target, method, ...)
                calls[#calls + 1] = { kind = "send", target = target, method = method, args = table.pack(...) }
                return base_error.succ
            end,
        }
        local opts = {
            topology = { game_nodes = { "game" }, agents_per_game = 2 },
            local_node = "game",
            rpc = fake_rpc,
        }

        local prev = player_call.set_current_player("100001")
        assert.is_nil(prev)
        assert.are.equal("100001", player_call.get_current_player())

        -- 同玩家同步 call 立即报错阻断死锁
        assert.error_matches(function()
            player_call.call("100001", "demo", "ping", {}, opts)
        end, "同步 player_call")

        -- 同玩家异步 send 安全放行
        assert.are.equal(base_error.succ,
            player_call.send("100001", "demo", "deliver_notice", { message = "self" }, opts))
        assert.are.equal(1, #calls)
        assert.are.equal("send", calls[1].kind)
        assert.are.equal("player_cmd", calls[1].method)

        -- 跨玩家同步 call 成功
        local code, res = player_call.call("100002", "demo", "ping", { v = 1 }, opts)
        assert.are.equal(game_error.OK, code)
        assert.are.same({ delivered = true }, res)

        -- 指定 timeout_ticks 走 call_timeout
        local opts_to = {
            topology = opts.topology,
            local_node = opts.local_node,
            rpc = fake_rpc,
            timeout_ticks = 120,
        }
        next_rpc_result = { base_error.succ, { ok = false, code = game_error.NOT_ONLINE, error = "offline" } }
        local off_code, off_err = player_call.call("100002", "demo", "ping", nil, opts_to)
        assert.are.equal(game_error.NOT_ONLINE, off_code)
        assert.are.equal("offline", off_err)
        assert.are.equal("call_timeout", calls[#calls].kind)
        assert.are.equal(120, calls[#calls].ticks)

        -- RPC 超时映射为 SERVER_BUSY，且 ok=false 但 code=0 不得误判为 OK
        next_rpc_result = { base_error.timeout }
        local to_code = player_call.call("100002", "demo", "ping", nil, opts)
        assert.are.equal(game_error.SERVER_BUSY, to_code)

        next_rpc_result = { base_error.succ, { ok = false, code = 0, error = "weird" } }
        local zero_code = player_call.call("100002", "demo", "ping", nil, opts)
        assert.are.equal(game_error.INTERNAL_ERROR, zero_code)

        player_call.clear_current_player(prev)
        assert.is_nil(player_call.get_current_player())
    end)
end)
