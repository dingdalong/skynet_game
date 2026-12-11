local class = require("class")
local base_error = require("base_error")
local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local clock = require("game.clock")
local PlayerModule = require("player.module")
local Registry = require("player.registry")
local Modules = require("player.modules")
local Scope = require("testkit.modules")

---@return table
local function make_config(extra_game)
    local game_cfg = {
        session_timeout_sec = 300,
        replay_ring_size = 128,
        replay_ring_max_bytes = 262144,
        save_interval_sec = 300,
        save_jitter_sec = 0,
        shutdown_save_concurrency = 4,
        shutdown_save_retries = 3,
        max_online = 1000,
        login_rate_capacity = 200,
        login_rate_per_sec = 100,
        min_client_version = "",
        save_data_check = false,
    }
    for k, v in pairs(extra_game or {}) do
        game_cfg[k] = v
    end
    return {
        runtime = { env = "dev" },
        node = { name = "game" },
        topology = { game_nodes = { "game" }, agents_per_game = 2 },
        calendar = { tz_offset_sec = 8 * 3600, reset_offset_sec = 0 },
        game = game_cfg,
    }
end

describe("player.player and migrations", function()
    before_each(function()
        assert.is_true(protobuf.load("../../proto"))
        protocol.attach()
        game_error.attach()
        clock.set_offset(0, "dev")
    end)

    after_each(function()
        clock.set_offset(0, "dev")
    end)

    it("模块 load 异常时 fail-closed 返回 false 且不产生脏状态", function()
        local BadMod = setmetatable(class(), { __index = PlayerModule })
        BadMod.name = "bad_mod"
        function BadMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function BadMod:load()
            error("corrupt module payload")
        end

        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["network.rpc"] = {},
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build({ BadMod }, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            config = make_config(),
        })

        local ok, err = player:load({
            player_id = "100001",
            account = "alice",
            created_at = 1700000000,
            modules = { bad_mod = {} },
        })
        assert.is_false(ok)
        assert.truthy(tostring(err):find("corrupt module payload", 1, true))
    end)

    it("versioned dirty_rev/saved_rev 支持并发存盘等待、存盘期间新增写不丢失与失败保留脏标记", function()
        local writes = {}
        local ready_cos = {}
        local db_gate_co = nil
        local fail_next_write = false
        local matched_override = 1

        local scope = Scope.new({
            skynet = {
                time = function() return 1700000000 end,
                wait = function()
                    coroutine.yield()
                end,
                wakeup = function(co)
                    ready_cos[#ready_cos + 1] = co
                end,
            },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["network.rpc"] = {
                call_no_timeout = function(_addr, cmd, col, filter, fields, opts)
                    if cmd == "insert" then
                        return base_error.succ, 1
                    end
                    assert.are.equal("update_fields", cmd)
                    assert.are.equal("players", col)
                    assert.are.equal("100001", filter.player_id)
                    assert.is_false(opts.upsert)
                    if db_gate_co == "arm" then
                        db_gate_co = coroutine.running()
                        coroutine.yield()
                    end
                    if fail_next_write then
                        fail_next_write = false
                        return base_error.call_fail, 0
                    end
                    writes[#writes + 1] = table.deep_copy(fields)
                    return base_error.succ, matched_override
                end,
            },
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build(Modules, protocol)
        local save_metrics = { ok = 0, fail = 0 }
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            agent = {
                _record_save = function(_, ok)
                    if ok then
                        save_metrics.ok = save_metrics.ok + 1
                    else
                        save_metrics.fail = save_metrics.fail + 1
                    end
                end,
            },
            config = make_config(),
        })
        assert.is_true(player:create_initial_doc())
        assert.is_false(player:has_dirty())

        -- 修改并启动异步存盘，在 DB 让出期间再次修改数据，同时 flush_save 排队等待
        player.modules.demo.echo_count = 1
        player.modules.demo:mark_dirty()
        local snap = assert(player:begin_async_save())
        assert.is_table(snap)
        assert.is_true(player.saving)
        -- 存盘期间再次 begin_async_save 返回 nil（跳过）
        assert.is_nil(player:begin_async_save())

        db_gate_co = "arm"
        local co1_ok, co1_res
        local co1 = coroutine.create(function()
            co1_res = player:commit_save_snapshot(snap)
        end)
        co1_ok = coroutine.resume(co1)
        assert.is_true(co1_ok)
        assert.are.equal(co1, db_gate_co)

        -- 存盘在途期间发生新修改
        player.modules.demo.echo_count = 2
        player.modules.demo:mark_dirty()

        -- flush_save 挂起等待 co1
        local co2_res
        local co2 = coroutine.create(function()
            co2_res = player:flush_save()
        end)
        assert.is_true(coroutine.resume(co2))
        assert.are.equal("suspended", coroutine.status(co2))

        -- 释放 co1，应推进 saved_rev 到 1（仍小于 dirty_rev=2）并唤醒 co2
        db_gate_co = nil
        assert.is_true(coroutine.resume(co1))
        assert.is_true(co1_res)
        assert.are.equal(1, #writes)
        assert.are.equal(1, writes[1]["modules.demo"].echo_count)
        assert.is_true(player:has_dirty())
        assert.are.equal(1, #ready_cos)
        assert.are.equal(co2, ready_cos[1])

        -- 恢复 co2，写出 echo_count == 2 后彻底干净
        assert.is_true(coroutine.resume(co2))
        assert.is_true(co2_res)
        assert.are.equal(2, #writes)
        assert.are.equal(2, writes[2]["modules.demo"].echo_count)
        assert.is_false(player:has_dirty())
        assert.are.equal(2, save_metrics.ok)

        -- DB 写失败或 matched ~= 1 时绝不推进 saved_rev
        player.modules.demo.echo_count = 3
        player.modules.demo:mark_dirty()
        fail_next_write = true
        local ok_fail = player:flush_save()
        assert.is_false(ok_fail)
        assert.is_true(player:has_dirty())
        assert.are.equal(1, save_metrics.fail)

        matched_override = 0
        local ok_unmatched = player:flush_save()
        assert.is_false(ok_unmatched)
        assert.is_true(player:has_dirty())
        assert.are.equal(2, save_metrics.fail)

        -- 恢复后重试成功落盘
        matched_override = 1
        assert.is_true(player:flush_save())
        assert.is_false(player:has_dirty())
        assert.are.equal(3, writes[3]["modules.demo"].echo_count)
    end)

    it("开启 save_data_check 时可捕获未调用 mark_dirty 的静默修改", function()
        local warnings = {}
        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = {
                info = function() end,
                warn = function(_, method, fmt, ...)
                    warnings[#warnings + 1] = method .. ":" .. string.format(fmt, ...)
                end,
                failure = function() end,
            },
            ["network.rpc"] = {
                call_no_timeout = function()
                    return base_error.succ, 1
                end,
            },
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build(Modules, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            config = make_config({ save_data_check = true }),
        })
        assert.is_true(player:create_initial_doc())
        assert.are.same({}, player:check_unsaved_mutations())

        -- 故意不调 mark_dirty 直接改字段
        player.modules.demo.echo_count = 77
        local mismatched = player:check_unsaved_mutations()
        assert.are.same({ "demo" }, mismatched)
        assert.are.equal(1, #warnings)
    end)

    it("回放环同时受条数与字节数上限约束，并准确检测断档", function()
        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["network.rpc"] = {},
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build(Modules, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            config = make_config({ replay_ring_size = 3, replay_ring_max_bytes = 200 }),
        })

        -- 初始空环
        assert.are.equal(0, player.head_sid)
        assert.are.equal(1, player:oldest_sid())
        assert.is_true(player:can_replay(0))
        assert.is_false(player:can_replay(1))

        -- 推送 5 条短消息，超过 replay_ring_size=3，保留 3..5
        for i = 1, 5 do
            player:send_push("NoticePush", { from_player_id = "sys", message = "m" .. i })
        end
        assert.are.equal(5, player.head_sid)
        assert.are.equal(3, player:oldest_sid())
        assert.is_false(player:can_replay(1))
        assert.is_true(player:can_replay(2))
        assert.is_true(player:can_replay(5))
        assert.is_false(player:can_replay(6))
        assert.are.equal(3, #player:frames_since(2))
        assert.are.equal(1, #player:frames_since(4))
        assert.are.equal(0, #player:frames_since(5))

        -- 超过单帧字节上限 200 字节时，环清空，仅 last_sid == head_sid 有效
        player:send_push("NoticePush", { from_player_id = "sys", message = string.rep("x", 220) })
        assert.are.equal(6, player.head_sid)
        assert.are.equal(7, player:oldest_sid())
        assert.is_false(player:can_replay(5))
        assert.is_true(player:can_replay(6))

        -- 达到 uint32 上限时安全回绕至 1 并重置回放环，拒绝跨界 last_sid 且拒绝越界整数
        player.head_sid = 0xFFFFFFFF
        assert.is_false(player:can_replay(0x100000000))
        local wrapped_raw = player:send_push("NoticePush", { from_player_id = "sys", message = "after-wrap" })
        local wrapped_frame = assert(protocol.decode_frame(wrapped_raw))
        assert.are.equal(1, wrapped_frame.sid)
        assert.are.equal(1, player.head_sid)
        assert.are.equal(1, player:oldest_sid())
        assert.is_false(player:can_replay(0xFFFFFFFF))
        assert.is_true(player:can_replay(1))
    end)

    it("跨天与跨周检查仅触发一次，在线推送 NewDayPush、离线不推送", function()
        -- 2024-01-07 23:59:50 +08:00（周日）= UTC 2024-01-07 15:59:50 = 1704643190
        local now_ts = 1704643190
        local enqueued = {}
        local week_calls = 0

        local WeekMod = setmetatable(class(), { __index = PlayerModule })
        WeekMod.name = "week_spy"
        function WeekMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function WeekMod:on_new_week()
            week_calls = week_calls + 1
        end

        local scope = Scope.new({
            skynet = { time = function() return now_ts end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["network.rpc"] = {
                call_no_timeout = function()
                    return base_error.succ, 1
                end,
            },
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build({ Modules[1], WeekMod }, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            agent = {
                enqueue_frame = function(_, _gn, _gs, _gb, _sid, frame)
                    enqueued[#enqueued + 1] = frame
                end,
            },
            config = make_config(),
        })
        assert.is_true(player:create_initial_doc())
        player:bind_session("gate", "gate", "boot-1", 10, "127.0.0.1")
        player.state = "online"

        -- 同日不触发
        local d0, w0 = player:check_rollover()
        assert.is_false(d0)
        assert.is_false(w0)
        assert.are.equal(0, #enqueued)

        -- 推进 20 秒跨入周一 00:00:10 +08:00：同时跨天与跨周
        now_ts = now_ts + 20
        player.modules.demo.daily_echo_count = 9
        local d1, w1 = player:check_rollover()
        assert.is_true(d1)
        assert.is_true(w1)
        assert.are.equal(0, player.modules.demo.daily_echo_count)
        assert.are.equal(1, week_calls)
        assert.are.equal(1, #enqueued)
        local frame = assert(protocol.decode_frame(enqueued[1]))
        assert.are.equal("NewDayPush", protocol.name_of(frame.id))
        local body = protocol.decode_payload("NewDayPush", frame.payload)
        assert.are.equal(player.last_day_index, body.day_index)

        -- 同一天再次调用不重复触发
        local d2, w2 = player:check_rollover()
        assert.is_false(d2)
        assert.is_false(w2)
        assert.are.equal(1, #enqueued)

        -- 离线跨天不推送 NewDayPush（但仍触发钩子）
        player.state = "grace"
        player:detach_session()
        now_ts = now_ts + 86400
        local d3, w3 = player:check_rollover()
        assert.is_true(d3)
        assert.is_false(w3)
        assert.are.equal(1, #enqueued)
    end)

    it("有序迁移按声明顺序执行，单条失败时不记录且阻止后续依赖迁移，修复后可重试", function()
        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["network.rpc"] = {},
            ["player.player"] = false,
            ["player.migrations"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local Mig = require("player.migrations")
        local reg = Registry.build(Modules, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            config = make_config(),
        })

        local trace = {}
        local should_fail_m2 = true
        local list = {
            {
                id = "001_init",
                fn = function(p)
                    trace[#trace + 1] = "m1"
                    p.flags.step1 = true
                end,
            },
            {
                id = "002_upgrade",
                fn = function(p)
                    trace[#trace + 1] = "m2"
                    if should_fail_m2 then
                        error("transient failure")
                    end
                    p.flags.step2 = true
                end,
            },
            {
                id = "003_finalize",
                fn = function(p)
                    trace[#trace + 1] = "m3"
                    p.flags.step3 = true
                end,
            },
        }

        local ok1, applied1, failed1 = Mig.apply(player, list)
        assert.is_false(ok1)
        assert.are.equal(1, applied1)
        assert.are.equal("002_upgrade", failed1)
        assert.are.same({ "m1", "m2" }, trace)
        assert.is_true(player.applied_migrations["001_init"])
        assert.is_nil(player.applied_migrations["002_upgrade"])
        assert.is_nil(player.applied_migrations["003_finalize"])
        assert.is_true(player:has_dirty())

        -- 修复 m2 后重试：跳过 m1，按序完成 m2 与 m3
        should_fail_m2 = false
        local ok2, applied2 = Mig.apply(player, list)
        assert.is_true(ok2)
        assert.are.equal(2, applied2)
        assert.are.same({ "m1", "m2", "m2", "m3" }, trace)
        assert.is_true(player.applied_migrations["002_upgrade"])
        assert.is_true(player.applied_migrations["003_finalize"])

        -- 再次执行全部跳过
        local ok3, applied3 = Mig.apply(player, list)
        assert.is_true(ok3)
        assert.are.equal(0, applied3)
    end)

    it("收件箱 drain_inbox 幂等去重且严格在玩家存档落库成功后才 ack", function()
        local pending_ops = {
            { _id = "op-1", player_id = "100001", kind = "demo_grant",          payload = { count = 3 } },
            { _id = "op-2", player_id = "100001", kind = "unknown_future_kind", payload = {} },
        }
        local events = {}
        local fail_update = true

        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.inbox"] = {
                fetch = function(_pid, _limit, _db)
                    return pending_ops
                end,
                ack = function(ids)
                    events[#events + 1] = { "ack", table.deep_copy(ids) }
                    return #ids
                end,
            },
            ["network.rpc"] = {
                call_no_timeout = function(_addr, cmd)
                    if cmd == "insert" then
                        return base_error.succ, 1
                    end
                    if cmd == "update_fields" then
                        if fail_update then
                            events[#events + 1] = { "update_fail" }
                            return base_error.call_fail, 0
                        end
                        events[#events + 1] = { "update_ok" }
                        return base_error.succ, 1
                    end
                    return base_error.succ, 1
                end,
            },
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build(Modules, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            config = make_config(),
        })
        assert.is_true(player:create_initial_doc())

        -- 第一次拉取仅消费 demo_grant，不立即 ack
        assert.are.equal(1, player:drain_inbox())
        assert.are.equal(3, player.modules.demo.echo_count)
        assert.are.same({}, events)

        -- 存盘前再次拉取不会重复消费 op-1
        assert.are.equal(0, player:drain_inbox())
        assert.are.equal(3, player.modules.demo.echo_count)

        -- 存盘失败时不调用 ack
        assert.is_false(player:flush_save())
        assert.are.same({ { "update_fail" } }, events)

        -- 存盘成功后先落盘再 ack op-1（未知 kind op-2 不 ack）
        fail_update = false
        assert.is_true(player:flush_save())
        assert.are.same({
            { "update_fail" },
            { "update_ok" },
            { "ack",        { "op-1" } },
        }, events)
        assert.is_false(player:has_dirty())
    end)

    it("部分模块 dump 失败或返回非 BSON 安全数据时整次拒写（防撕裂与双倍发奖）且保留全部脏标记与阻断 inbox ack", function()
        local flaky_mode = "throw"
        local FlakyMod = setmetatable(class(), { __index = PlayerModule })
        FlakyMod.name = "flaky"
        function FlakyMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
            self.value = 0
        end

        function FlakyMod:dump()
            if flaky_mode == "throw" then
                error("dump boom")
            end
            if flaky_mode == "unsafe" then
                return { bad = function() end }
            end
            return { value = self.value }
        end

        local pending_ops = {
            { _id = "op-flaky-1", player_id = "100001", kind = "demo_grant", payload = { count = 2 } },
        }
        local ack_calls = {}
        local update_calls = 0
        local save_metrics = { ok = 0, fail = 0 }

        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.inbox"] = {
                fetch = function()
                    return pending_ops
                end,
                ack = function(ids)
                    ack_calls[#ack_calls + 1] = table.deep_copy(ids)
                    return #ids
                end,
            },
            ["network.rpc"] = {
                call_no_timeout = function(_addr, cmd)
                    if cmd == "update_fields" then
                        update_calls = update_calls + 1
                    end
                    return base_error.succ, 1
                end,
            },
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build({ Modules[1], FlakyMod }, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            agent = {
                _record_save = function(_, ok)
                    if ok then
                        save_metrics.ok = save_metrics.ok + 1
                    else
                        save_metrics.fail = save_metrics.fail + 1
                    end
                end,
            },
            config = make_config(),
        })

        flaky_mode = "ok"
        assert.is_true(player:create_initial_doc())
        assert.are.equal(1, player:drain_inbox())

        -- flaky dump 抛错时：整次拒写，不调用 update_fields，保留 _meta/demo/flaky 脏标记且阻断 inbox.ack
        player:mark_meta_dirty()
        player.modules.flaky.value = 10
        player.modules.flaky:mark_dirty()
        flaky_mode = "throw"

        local ok1 = player:flush_save()
        assert.is_false(ok1)
        assert.are.equal(0, update_calls)
        assert.is_true(player.meta_dirty_rev > player.meta_saved_rev)
        assert.is_true(player.module_dirty_rev.demo > player.module_saved_rev.demo)
        assert.is_true(player.module_dirty_rev.flaky > player.module_saved_rev.flaky)
        assert.is_true(player:has_dirty())
        assert.are.equal(0, #ack_calls)
        assert.are.equal(0, save_metrics.ok)
        assert.are.equal(1, save_metrics.fail)

        -- flaky 返回非 BSON 安全数据时同样整次拒写并阻断 inbox.ack
        flaky_mode = "unsafe"
        local ok2 = player:flush_save()
        assert.is_false(ok2)
        assert.are.equal(0, update_calls)
        assert.is_true(player.module_dirty_rev.flaky > player.module_saved_rev.flaky)
        assert.are.equal(0, #ack_calls)
        assert.are.equal(0, save_metrics.ok)
        assert.are.equal(2, save_metrics.fail)

        -- 恢复后重试一次性原子落盘成功，推进全部 saved_rev 并 ack 收件箱
        flaky_mode = "ok"
        assert.is_true(player:flush_save())
        assert.are.equal(1, update_calls)
        assert.are.equal(player.meta_dirty_rev, player.meta_saved_rev)
        assert.are.equal(player.module_dirty_rev.demo, player.module_saved_rev.demo)
        assert.are.equal(player.module_dirty_rev.flaky, player.module_saved_rev.flaky)
        assert.is_false(player:has_dirty())
        assert.are.same({ { "op-flaky-1" } }, ack_calls)
        assert.are.equal(1, save_metrics.ok)
        assert.are.equal(2, save_metrics.fail)
    end)

    it("存盘 RPC 抛异常时 <close> 守卫释放 saving 锁、保留 dirty_rev > saved_rev 并唤醒等待者", function()
        local ready_cos = {}
        local db_gate_co = nil
        local throw_after_yield = false
        local writes = {}

        local scope = Scope.new({
            skynet = {
                time = function() return 1700000000 end,
                wait = function()
                    coroutine.yield()
                end,
                wakeup = function(co)
                    ready_cos[#ready_cos + 1] = co
                end,
            },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["network.rpc"] = {
                call_no_timeout = function(_addr, cmd, _col, _filter, fields)
                    if cmd == "insert" then
                        return base_error.succ, 1
                    end
                    if db_gate_co == "arm" then
                        db_gate_co = coroutine.running()
                        coroutine.yield()
                        if throw_after_yield then
                            throw_after_yield = false
                            error("simulated db rpc panic")
                        end
                    end
                    writes[#writes + 1] = table.deep_copy(fields)
                    return base_error.succ, 1
                end,
            },
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build(Modules, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            config = make_config(),
        })
        assert.is_true(player:create_initial_doc())

        player:mark_meta_dirty()
        player.modules.demo.echo_count = 15
        player.modules.demo:mark_dirty()
        local snap = assert(player:begin_async_save())
        assert.is_true(player.saving)

        db_gate_co = "arm"
        throw_after_yield = true
        local co1_ok, co1_err
        local co1 = coroutine.create(function()
            co1_ok, co1_err = pcall(player.commit_save_snapshot, player, snap)
        end)
        assert.is_true(coroutine.resume(co1))
        assert.are.equal(co1, db_gate_co)

        -- 并发 flush_save 挂起等待 co1
        local co2_res
        local co2 = coroutine.create(function()
            co2_res = player:flush_save()
        end)
        assert.is_true(coroutine.resume(co2))
        assert.are.equal("suspended", coroutine.status(co2))

        -- co1 抛异常后 <close> 守卫必须清理 saving、唤醒 co2 且保留 meta/module dirty_rev > saved_rev
        db_gate_co = nil
        assert.is_true(coroutine.resume(co1))
        assert.is_false(co1_ok)
        assert.is_truthy(tostring(co1_err):find("simulated db rpc panic", 1, true))
        assert.is_false(player.saving)
        assert.is_true(player.meta_dirty_rev > player.meta_saved_rev)
        assert.is_true(player.module_dirty_rev.demo > player.module_saved_rev.demo)
        assert.are.equal(1, #ready_cos)
        assert.are.equal(co2, ready_cos[1])

        -- 恢复 co2 完成落盘
        assert.is_true(coroutine.resume(co2))
        assert.is_true(co2_res)
        assert.is_false(player:has_dirty())
        assert.are.equal(1, #writes)
        assert.are.equal(15, writes[1]["modules.demo"].echo_count)
    end)

    it("game schema.env 支持 GAME_REPLAY_RING_SIZE 与 GAME_REPLAY_RING_MAX_BYTES 环境变量覆盖", function()
        local schema = require("etc.cfg.schema")
        local vars = {
            GAME_REPLAY_RING_SIZE = "3",
            GAME_REPLAY_RING_MAX_BYTES = "4096",
        }
        local fake_loader = {
            mongo_database_env = function()
                return nil
            end,
            env = function(k)
                return vars[k]
            end,
            env_number = function(k)
                local raw = vars[k]
                return raw and (tonumber(raw) or raw) or nil
            end,
            cluster_peer = function()
                return nil
            end,
        }
        local env = schema.env(fake_loader)
        assert.are.equal(3, env.game.replay_ring_size)
        assert.are.equal(4096, env.game.replay_ring_max_bytes)
    end)

    it("并发 inbox.fetch 与队外 inbox.ack 交错时通过 recently_acked_inbox_ids 杜绝重复消费", function()
        local fetch_stage = 1
        local ops_stage1 = {
            { _id = "op-1", player_id = "100001", kind = "demo_grant", payload = { count = 10 } },
        }
        -- 模拟 MongoDB find 在 delete_one 之前求值，因而返回了旧的 op-1 与新的 op-2
        local ops_stage2 = {
            { _id = "op-1", player_id = "100001", kind = "demo_grant", payload = { count = 10 } },
            { _id = "op-2", player_id = "100001", kind = "demo_grant", payload = { count = 5 } },
        }
        local fetch_co
        local ack_co
        local acked_batches = {}

        local scope = Scope.new({
            skynet = {
                time = function() return 1700000000 end,
                wait = function() coroutine.yield() end,
                wakeup = function() end,
            },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.inbox"] = {
                fetch = function()
                    if fetch_stage == 1 then
                        return ops_stage1
                    end
                    fetch_co = coroutine.running()
                    coroutine.yield("paused_in_fetch")
                    return ops_stage2
                end,
                ack = function(ids)
                    ack_co = coroutine.running()
                    coroutine.yield("paused_in_ack")
                    acked_batches[#acked_batches + 1] = table.deep_copy(ids)
                    return #ids
                end,
            },
            ["network.rpc"] = {
                call_no_timeout = function()
                    return base_error.succ, 1
                end,
            },
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build(Modules, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            config = make_config(),
        })
        assert.is_true(player:create_initial_doc())

        -- 1. 首次拉取消费 op-1（echo_count = 10），准备异步存盘并在 inbox.ack 处让出
        assert.are.equal(1, player:drain_inbox())
        assert.are.equal(10, player.modules.demo.echo_count)
        local snap = assert(player:begin_async_save())
        local save_co = coroutine.create(function()
            return player:commit_save_snapshot(snap)
        end)
        local ok_s1, tag_s1 = coroutine.resume(save_co)
        assert.is_true(ok_s1)
        assert.are.equal("paused_in_ack", tag_s1)
        assert.are.equal(save_co, ack_co)

        -- 2. 并发执行 drain_inbox()，在 inbox.fetch() 让出期间由队外存盘完成 ack({"op-1"})
        fetch_stage = 2
        local drain_co = coroutine.create(function()
            return player:drain_inbox()
        end)
        local ok_d1, tag_d1 = coroutine.resume(drain_co)
        assert.is_true(ok_d1)
        assert.are.equal("paused_in_fetch", tag_d1)
        assert.are.equal(drain_co, fetch_co)
        assert.is_true(player.draining_inbox)

        -- 队外 inbox.ack 先返回，从 processed_inbox_ids 删除 op-1 并写入 recently_acked_inbox_ids
        local ok_s2, save_res = coroutine.resume(save_co)
        assert.is_true(ok_s2)
        assert.is_true(save_res)
        assert.is_nil(player.processed_inbox_ids["op-1"])
        assert.is_true(player.recently_acked_inbox_ids["op-1"])

        -- 3. drain_inbox 恢复拿到 {op-1, op-2}：必须跳过 op-1，仅消费 op-2（echo_count = 15，非 25）
        local ok_d2, processed = coroutine.resume(drain_co)
        assert.is_true(ok_d2)
        assert.are.equal(1, processed)
        assert.are.equal(15, player.modules.demo.echo_count)
        assert.are.equal(2, player.modules.demo.inbox_count)
        assert.is_false(player.draining_inbox)
        assert.is_nil(next(player.recently_acked_inbox_ids))
        assert.are.same({ { "op-1" } }, acked_batches)

        -- 4. 独立调用 fetch_inbox() + apply_inbox_ops() 同样在 fetch 期间拦截并发 ack
        local snap2 = assert(player:begin_async_save())
        local save_co2 = coroutine.create(function()
            return player:commit_save_snapshot(snap2)
        end)
        assert.is_true(coroutine.resume(save_co2))
        local standalone_ops
        local fetch_only_co = coroutine.create(function()
            standalone_ops = player:fetch_inbox()
        end)
        assert.is_true(coroutine.resume(fetch_only_co))
        assert.is_true(player.draining_inbox)
        -- 存盘 ack op-2 在独立 fetch_inbox 让出期间完成
        assert.is_true(coroutine.resume(save_co2))
        assert.is_true(coroutine.resume(fetch_only_co))
        assert.is_false(player.draining_inbox)
        assert.is_nil(next(player.recently_acked_inbox_ids))
        -- 返回结果中 op-2 已被过滤，再应用仅剩未处理的 ID（此处 op-1 若还在 DB 则验证 op-2 不重复）
        local ids_returned = {}
        for i = 1, #standalone_ops do
            ids_returned[standalone_ops[i]._id] = true
        end
        assert.is_nil(ids_returned["op-2"])
    end)

    it("create_initial_doc 分两轮执行全部 on_create 再统一 dump，不丢失跨模块创角修改", function()
        local ModA = setmetatable(class(), { __index = PlayerModule })
        ModA.name = "mod_a"
        function ModA:ctor(player, name)
            PlayerModule.ctor(self, player, name)
            self.starter_gold = 0
        end

        function ModA:on_create()
            self.starter_gold = 100
        end

        function ModA:dump()
            return { starter_gold = self.starter_gold }
        end

        local ModB = setmetatable(class(), { __index = PlayerModule })
        ModB.name = "mod_b"
        function ModB:ctor(player, name)
            PlayerModule.ctor(self, player, name)
            self.granted = false
        end

        function ModB:on_create()
            self.granted = true
            local mod_a = self.player.modules["mod_a"]
            mod_a.starter_gold = mod_a.starter_gold + 50
            mod_a:mark_dirty()
        end

        function ModB:dump()
            return { granted = self.granted }
        end

        local inserted_doc
        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["network.rpc"] = {
                call_no_timeout = function(_addr, cmd, _col, doc)
                    assert.are.equal("insert", cmd)
                    inserted_doc = table.deep_copy(doc)
                    return base_error.succ, 1
                end,
            },
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build({ ModA, ModB }, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            config = make_config({ save_data_check = true }),
        })

        assert.is_true(player:create_initial_doc())
        assert.is_table(inserted_doc)
        assert.are.equal(150, inserted_doc.modules.mod_a.starter_gold)
        assert.is_true(inserted_doc.modules.mod_b.granted)
        assert.is_false(player:has_dirty())
        assert.are.same({}, player:check_unsaved_mutations())
    end)

    it("commit_save_snapshot 在 inbox.ack 失败时返回 false，重试跳过 update_fields 仅重试 inbox.ack", function()
        local pending_ops = {
            { _id = "op-ack-1", player_id = "100001", kind = "demo_grant", payload = { count = 4 } },
        }
        local ack_mode = "throw"
        local update_calls = 0
        local ack_calls = 0
        local save_metrics = { ok = 0, fail = 0 }

        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.inbox"] = {
                fetch = function()
                    return pending_ops
                end,
                ack = function(ids)
                    ack_calls = ack_calls + 1
                    if ack_mode == "throw" then
                        error("ack rpc timeout")
                    end
                    if ack_mode == "false" then
                        return false, "ack rejected"
                    end
                    return #ids
                end,
            },
            ["network.rpc"] = {
                call_no_timeout = function(_addr, cmd)
                    if cmd == "update_fields" then
                        update_calls = update_calls + 1
                    end
                    return base_error.succ, 1
                end,
            },
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build(Modules, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            agent = {
                _record_save = function(_, ok)
                    if ok then
                        save_metrics.ok = save_metrics.ok + 1
                    else
                        save_metrics.fail = save_metrics.fail + 1
                    end
                end,
            },
            config = make_config(),
        })
        assert.is_true(player:create_initial_doc())
        assert.are.equal(1, player:drain_inbox())

        -- 首次存盘：update_fields 成功推进 saved_rev，但 inbox.ack 抛错 -> 必须返回 false
        local ok1, err1 = player:flush_save()
        assert.is_false(ok1)
        assert.is_truthy(tostring(err1):find("ack rpc timeout", 1, true))
        assert.are.equal(1, update_calls)
        assert.are.equal(1, ack_calls)
        assert.are.equal(player.module_dirty_rev.demo, player.module_saved_rev.demo)
        assert.is_true(player:has_dirty())
        assert.are.equal(0, save_metrics.ok)
        assert.are.equal(1, save_metrics.fail)

        -- 第二次重试：inbox.ack 返回 false -> 跳过 update_fields，仍返回 false
        ack_mode = "false"
        local ok2, err2 = player:flush_save()
        assert.is_false(ok2)
        assert.are.equal("ack rejected", err2)
        assert.are.equal(1, update_calls)
        assert.are.equal(2, ack_calls)
        assert.is_true(player:has_dirty())
        assert.are.equal(0, save_metrics.ok)
        assert.are.equal(2, save_metrics.fail)

        -- 第三次重试恢复成功：仍跳过 update_fields，仅完成 inbox.ack 并清理脏状态
        ack_mode = "ok"
        assert.is_true(player:flush_save())
        assert.are.equal(1, update_calls)
        assert.are.equal(3, ack_calls)
        assert.is_false(player:has_dirty())
        assert.are.equal(1, save_metrics.ok)
        assert.are.equal(2, save_metrics.fail)
    end)

    it("send_* 编码失败时不推进 head_sid、不清空回放环且不产生 sid 断层；matches_session 拒绝空会话", function()
        local push_metric_count = 0
        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["network.rpc"] = {},
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build(Modules, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            agent = {
                _record_push = function()
                    push_metric_count = push_metric_count + 1
                end,
            },
            config = make_config({ replay_ring_size = 8 }),
        })

        -- 未绑定会话时，matches_session 对全 nil 4 元组必须返回 false
        assert.is_false(player:matches_session(nil, nil, nil, nil))
        player:bind_session("gate", "gate", "boot-1", 7, "127.0.0.1")
        assert.is_true(player:matches_session("gate", "gate", "boot-1", 7))
        player:detach_session()
        assert.is_false(player:matches_session(nil, nil, nil, nil))

        -- 1. 初始 head_sid=0 时，编码失败绝不推进 head_sid 或破坏 can_replay(0)
        assert.has_error(function()
            player:send_push("NonExistentPush", {})
        end)
        assert.are.equal(0, player.head_sid)
        assert.is_true(player:can_replay(0))
        assert.are.equal(0, push_metric_count)

        assert.has_error(function()
            player:send_response("NonExistentRes", {}, 1)
        end)
        assert.are.equal(0, player.head_sid)

        assert.has_error(function()
            player:send_error(game_error.INTERNAL_ERROR, 1, "bad", "NonExistentRes")
        end)
        assert.are.equal(0, player.head_sid)

        assert.has_error(function()
            player:send_raw_push(-1, "")
        end)
        assert.are.equal(0, player.head_sid)

        -- 正常发送拿到连续 sid = 1，无断层
        local f1 = assert(protocol.decode_frame(player:send_push("NoticePush", { from_player_id = "s", message = "ok" })))
        assert.are.equal(1, f1.sid)
        assert.are.equal(1, player.head_sid)
        assert.are.equal(1, push_metric_count)

        -- 2. head_sid 处于 0xFFFFFFFF 边界时，编码失败绝不清空已有 replay_ring
        player.head_sid = 0xFFFFFFFF
        assert.are.equal(1, #player:frames_since(0))
        assert.has_error(function()
            player:send_push("NonExistentPush", {})
        end)
        assert.are.equal(0xFFFFFFFF, player.head_sid)
        assert.are.equal(1, #player:frames_since(0))

        -- 合法发送才在编码成功后回绕至 sid = 1 并重置旧环
        local f_wrap = assert(
            protocol.decode_frame(player:send_push("NoticePush", { from_player_id = "s", message = "wrap" }))
        )
        assert.are.equal(1, f_wrap.sid)
        assert.are.equal(1, player.head_sid)
        assert.are.equal(1, player:oldest_sid())
    end)

    it("新建角色预标全部已有迁移、宽限期跨天写入回放环、收件箱游标分页越过毒消息并一次拉空百条", function()
        local now_ts = 1704600000
        local all_ops = {}
        -- 前 64 条均为未知 kind 毒消息，后 40 条为正常 demo_grant（总数 104 > 64）
        for i = 1, 64 do
            all_ops[#all_ops + 1] = {
                _id = string.format("poison-%03d", i),
                player_id = "100001",
                kind = "unknown_poison",
                payload = {},
                created_at = 1000 + i,
            }
        end
        for i = 1, 40 do
            all_ops[#all_ops + 1] = {
                _id = string.format("good-%03d", i),
                player_id = "100001",
                kind = "demo_grant",
                payload = { count = 1 },
                created_at = 2000 + i,
            }
        end

        local migration_ran = false
        local scope = Scope.new({
            skynet = { time = function() return now_ts end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.inbox"] = {
                fetch = function(_pid, limit, _db, opts)
                    local after = opts and opts.after
                    local out = {}
                    for i = 1, #all_ops do
                        local op = all_ops[i]
                        local pass = true
                        if after then
                            pass = (op.created_at > after.created_at)
                                or (op.created_at == after.created_at and op._id > after.id)
                        end
                        if pass then
                            out[#out + 1] = op
                            if #out >= limit then
                                break
                            end
                        end
                    end
                    return out
                end,
                ack = function(ids)
                    return #ids
                end,
            },
            ["network.rpc"] = {
                call_no_timeout = function()
                    return base_error.succ, 1
                end,
            },
            ["player.migrations"] = {
                list = {
                    {
                        id = "20260101_legacy_comp",
                        fn = function()
                            migration_ran = true
                        end,
                    },
                },
                apply = require("player.migrations").apply,
            },
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local Mig = require("player.migrations")
        local reg = Registry.build(Modules, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "newbie",
            registry = reg,
            config = make_config(),
        })

        -- 1. 首次建档直接将 Migrations.list 标记已应用，不会误跑历史迁移
        assert.is_true(player:create_initial_doc())
        assert.is_true(player.applied_migrations["20260101_legacy_comp"])
        local ok_mig, applied = Mig.apply(player, Mig.list)
        assert.is_true(ok_mig)
        assert.are.equal(0, applied)
        assert.is_false(migration_ran)

        -- 2. 收件箱分页越过 64 条毒消息，一次拉取消费全部 40 条正常消息
        assert.are.equal(40, player:drain_inbox(64))
        assert.are.equal(40, player.modules.demo.echo_count)
        assert.is_true(player.skipped_inbox_ids["poison-001"])

        -- 3. 宽限期跨天必须写入 replay_ring（重连可补发 NewDayPush）
        player.state = "grace"
        player:detach_session()
        now_ts = now_ts + 86400
        local rolled_day = player:check_rollover()
        assert.is_true(rolled_day)
        local replay = player:frames_since(0)
        assert.are.equal(1, #replay)
        local f = assert(protocol.decode_frame(replay[1]))
        assert.are.equal("NewDayPush", protocol.name_of(f.id))
    end)
end)
