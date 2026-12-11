local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local datatable = require("game.datatable")
local Scope = require("testkit.modules")

describe("player.modules.demo", function()
    before_each(function()
        assert.is_true(protobuf.load("../../proto"))
        protocol.attach()
        game_error.attach()
    end)

    after_each(function()
        datatable.reset()
    end)

    it("处理 EchoReq、读取真实 demo 配表、NoticeReq 跨玩家非阻塞发送、GM、跨天与收件箱", function()
        -- 使用真实 data/demo.lua 与 injectable sharetable mock 验证配表读取
        local shared = {}
        local fake_deps = {
            sharetable = {
                loadtable = function(name, data)
                    shared[name] = data
                end,
                query = function(name)
                    return shared[name]
                end,
            },
            multicast = {
                new = function(opts)
                    return {
                        channel = (opts and opts.channel) or 1,
                        subscribe = function() end,
                        unsubscribe = function() end,
                        publish = function() end,
                    }
                end,
            },
            datacenter = {
                _store = {},
                set = function(g, k, v)
                    shared[g .. ":" .. k] = v
                end,
                get = function(g, k)
                    return shared[g .. ":" .. k]
                end,
            },
        }
        datatable.set_deps(fake_deps)
        datatable.load_dir("../../data")
        datatable.attach()

        local sent_player_calls = {}
        local scope = Scope.new({
            ["game.player_call"] = {
                send = function(target_id, mod_name, cmd_name, args)
                    sent_player_calls[#sent_player_calls + 1] = {
                        target_id = target_id,
                        mod_name = mod_name,
                        cmd_name = cmd_name,
                        args = args,
                    }
                end,
            },
            ["player.modules.demo"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local DemoModule = require("player.modules.demo")
        local dirty_calls = 0
        local pushed = {}
        local fake_player = {
            player_id = "100001",
            mark_dirty = function(_, mod_name)
                assert.are.equal("demo", mod_name)
                dirty_calls = dirty_calls + 1
            end,
            send_push = function(_, push_name, body)
                pushed[#pushed + 1] = { name = push_name, body = body }
            end,
        }

        local mod = DemoModule:new(fake_player, "demo")
        -- 容忍旧档 nil
        mod:load(nil)
        assert.are.equal(0, mod.echo_count)

        -- EchoReq 正常路径（同时验证 datacheck.demo 构建的 by_code 二级索引）
        assert.are.equal("Demo Alpha", assert(mod:find_item_by_code("demo_alpha")).name)
        assert.are.equal(1002, assert(mod:find_item_by_code("demo_beta")).id)
        assert.is_nil(mod:find_item_by_code("nonexistent"))

        local res1 = mod:on_echo({ message = "hello" })
        assert.are.same({
            message = "hello",
            count = 1,
            player_id = "100001",
            demo_item_name = "Demo Alpha",
        }, res1)
        assert.are.equal(1, dirty_calls)
        assert.are.equal(1, mod.daily_echo_count)

        -- EchoReq 空消息返回业务错误 DEMO_INVALID_TEXT
        local bad_res, bad_code = mod:on_echo({ message = "" })
        assert.is_nil(bad_res)
        assert.are.equal(game_error.DEMO_INVALID_TEXT, bad_code)

        -- NoticeReq 走非阻塞 player_call.send
        local notice_res = mod:on_notice({ target_player_id = "100002", message = "hi bob" })
        assert.are.same({ delivered = true }, notice_res)
        assert.are.equal(1, #sent_player_calls)
        assert.are.same({
            target_id = "100002",
            mod_name = "demo",
            cmd_name = "deliver_notice",
            args = { from = "100001", message = "hi bob" },
        }, sent_player_calls[1])

        -- deliver_notice 触发 NoticePush
        mod:on_deliver_notice({ from = "100002", message = "hey alice" })
        assert.are.equal(1, #pushed)
        assert.are.equal("NoticePush", pushed[1].name)
        assert.are.same({ from_player_id = "100002", message = "hey alice" }, pushed[1].body)

        -- GM set_count
        local gm_res = mod:gm_set_count({ count = 42 })
        assert.are.same({ echo_count = 42 }, gm_res)
        assert.are.equal(42, mod.echo_count)
        local gm_bad, gm_bad_code = mod:gm_set_count({ count = -1 })
        assert.is_nil(gm_bad)
        assert.are.equal(game_error.BAD_REQUEST, gm_bad_code)

        -- 跨天重置 daily_echo_count
        mod:on_new_day(10, 11)
        assert.are.equal(0, mod.daily_echo_count)
        assert.are.equal(11, mod.last_new_day)

        -- 收件箱处理
        assert.is_true(mod:on_inbox({ _id = "op-1", kind = "demo_grant", payload = { count = 5 } }))
        assert.are.equal(47, mod.echo_count)
        assert.are.equal(1, mod.inbox_count)

        assert.is_true(mod:on_inbox({
            _id = "op-2",
            kind = "demo_notice",
            payload = { from = "gm", message = "welcome" },
        }))
        assert.are.equal(2, #pushed)
        assert.are.same({ from_player_id = "gm", message = "welcome" }, pushed[2].body)
        assert.is_false(mod:on_inbox({ _id = "op-3", kind = "unknown_op", payload = {} }))

        -- dump / load 往返一致
        local dumped = mod:dump()
        local mod2 = DemoModule:new(fake_player, "demo")
        mod2:load(dumped)
        assert.are.same(dumped, mod2:dump())
    end)
end)
