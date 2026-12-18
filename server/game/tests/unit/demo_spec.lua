local orm = require("orm")
local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local datatable = require("game.datatable")
local save_schema = require("player.save_schema")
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

    it("处理 EchoReq、读取真实 demo 配表、NoticeReq 跨玩家非阻塞发送、GM、跨天与收件箱并通过 ORM 自动追踪增量", function()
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
            ["game.uuid"] = {
                gen = function()
                    return "0000000000001"
                end,
            },
            ["player.modules.demo"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local DemoModule = require("player.modules.demo")
        assert.are.equal("DemoData", DemoModule.schema)

        local pushed = {}
        local fake_player = {
            player_id = "100001",
            send_push = function(_, push_name, body)
                pushed[#pushed + 1] = { name = push_name, body = body }
            end,
        }

        local mod = DemoModule:new(fake_player, "demo")
        mod.data = save_schema.DemoData.new({})
        mod:on_create()
        orm.clear_dirty(mod.data)
        assert.are.equal(0, mod.data.echo_count)
        assert.is_false(orm.is_dirty(mod.data))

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
        assert.is_true(orm.is_dirty(mod.data))
        assert.are.equal(1, mod.data.daily_echo_count)
        local dirty1, patch1 = orm.commit_mongo(mod.data, { plain = true })
        assert.is_true(dirty1)
        assert.are.same({
            ["$set"] = {
                echo_count = 1,
                daily_echo_count = 1,
                last_message = "hello",
            },
        }, patch1)

        -- EchoReq 空消息返回业务错误 DEMO_INVALID_TEXT，不产生脏状态
        local bad_res, bad_code = mod:on_echo({ message = "" })
        assert.is_nil(bad_res)
        assert.are.equal(game_error.DEMO_INVALID_TEXT, bad_code)
        assert.is_false(orm.is_dirty(mod.data))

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
        assert.are.equal(42, mod.data.echo_count)
        assert.is_true(orm.is_dirty(mod.data))
        local gm_bad, gm_bad_code = mod:gm_set_count({ count = -1 })
        assert.is_nil(gm_bad)
        assert.are.equal(game_error.BAD_REQUEST, gm_bad_code)

        -- GM gen_uuid
        assert.are.same({ uuid = "0000000000001" }, mod:gm_gen_uuid({}))

        -- 跨天重置 daily_echo_count
        mod:on_new_day(10, 11)
        assert.are.equal(0, mod.data.daily_echo_count)
        assert.are.equal(11, mod.data.last_new_day)

        -- 收件箱处理
        assert.is_true(mod:on_inbox({ _id = "op-1", kind = "demo_grant", payload = { count = 5 } }))
        assert.are.equal(47, mod.data.echo_count)
        assert.are.equal(1, mod.data.inbox_count)

        assert.is_true(mod:on_inbox({
            _id = "op-2",
            kind = "demo_notice",
            payload = { from = "gm", message = "welcome" },
        }))
        assert.are.equal(2, #pushed)
        assert.are.same({ from_player_id = "gm", message = "welcome" }, pushed[2].body)
        assert.is_false(mod:on_inbox({ _id = "op-3", kind = "unknown_op", payload = {} }))

        -- orm.export / DemoData.new 往返一致
        local exported = orm.export(mod.data)
        local reloaded_data = save_schema.DemoData.new(table.deep_copy(exported))
        assert.are.same(exported, orm.export(reloaded_data))
    end)

    it("拒绝含 NUL 字节的文本消息，并在 gm_set_count 与 demo_grant 严格校验 uint32 整数边界", function()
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
            ["game.uuid"] = {
                gen = function()
                    return "0000000000001"
                end,
            },
            ["player.modules.demo"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local DemoModule = require("player.modules.demo")
        local fake_player = {
            player_id = "100001",
            send_push = function() end,
        }
        local mod = DemoModule:new(fake_player, "demo")
        mod.data = save_schema.DemoData.new({})
        mod:on_create()
        orm.clear_dirty(mod.data)

        -- on_echo 与 on_notice 必须拒绝任何 NUL 字节与非法 UTF-8（防 lua-bson 编码永久砖档）
        for _, bad_msg in ipairs({ "\0A", "\0\n", "hello\0world", "\xff\xfe", "\xc3\x28" }) do
            local r1, c1 = mod:on_echo({ message = bad_msg })
            assert.is_nil(r1)
            assert.are.equal(game_error.DEMO_INVALID_TEXT, c1)

            local r2, c2 = mod:on_notice({ target_player_id = "100002", message = bad_msg })
            assert.is_nil(r2)
            assert.are.equal(game_error.DEMO_INVALID_TEXT, c2)
        end
        assert.is_false(orm.is_dirty(mod.data))
        assert.are.equal(0, #sent_player_calls)

        -- demo_notice 参数非字符串或非法 UTF-8 时拒绝，绝不提前递增 inbox_count
        assert.is_false(mod:on_inbox({ _id = "op-bad-notice", kind = "demo_notice", payload = { message = 12345 } }))
        assert.is_false(mod:on_inbox({ _id = "op-bad-utf8", kind = "demo_notice", payload = { message = "\xff\xfe" } }))
        assert.are.equal(0, mod.data.inbox_count)
        assert.is_false(orm.is_dirty(mod.data))

        -- gm_set_count 接受 0..0xFFFFFFFF，拒绝越界、浮点、NaN 与 Inf
        local ok_zero = mod:gm_set_count({ count = 0 })
        assert.are.same({ echo_count = 0 }, ok_zero)
        local ok_max = mod:gm_set_count({ count = 0xFFFFFFFF })
        assert.are.same({ echo_count = 0xFFFFFFFF }, ok_max)
        orm.clear_dirty(mod.data)

        for _, bad_val in ipairs({ -1, 1.5, 0x100000000, 1e20, math.huge, -math.huge, 0 / 0, "inf", "nan", "abc" }) do
            local res, code = mod:gm_set_count({ count = bad_val })
            assert.is_nil(res)
            assert.are.equal(game_error.BAD_REQUEST, code)
        end
        assert.are.equal(0xFFFFFFFF, mod.data.echo_count)
        assert.is_false(orm.is_dirty(mod.data))

        -- demo_grant：溢出 uint32 上限时拒绝；重置后拒绝非法数字，允许合法整数与缺省 count=1
        assert.is_false(mod:on_inbox({ _id = "op-overflow", kind = "demo_grant", payload = { count = 1 } }))
        assert.are.equal(0xFFFFFFFF, mod.data.echo_count)
        assert.are.equal(0, mod.data.inbox_count)
        assert.is_false(orm.is_dirty(mod.data))

        assert.are.same({ echo_count = 10 }, mod:gm_set_count({ count = 10 }))
        orm.clear_dirty(mod.data)
        for _, bad_delta in ipairs({ -1, 1.5, 0x100000000, 1e20, math.huge, -math.huge, 0 / 0, "inf", "nan", "bad" }) do
            assert.is_false(mod:on_inbox({
                _id = "op-bad",
                kind = "demo_grant",
                payload = { count = bad_delta },
            }))
        end
        assert.are.equal(10, mod.data.echo_count)
        assert.are.equal(0, mod.data.inbox_count)
        assert.is_false(orm.is_dirty(mod.data))

        assert.is_true(mod:on_inbox({ _id = "op-default", kind = "demo_grant", payload = {} }))
        assert.are.equal(11, mod.data.echo_count)
        assert.is_true(mod:on_inbox({ _id = "op-str", kind = "demo_grant", payload = { count = "9" } }))
        assert.are.equal(20, mod.data.echo_count)
        assert.are.equal(2, mod.data.inbox_count)
        assert.is_true(orm.is_dirty(mod.data))
    end)
end)
