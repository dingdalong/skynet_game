local class = require("class")
local cjson = require("cjson.safe")
local base_error = require("base_error")
local protobuf = require("helper.protobuf")
local Metrics = require("helper.metrics")
local protocol = require("game.protocol")
local game_error = require("game.error")
local clock = require("game.clock")
local datatable = require("game.datatable")
local player_call = require("game.player_call")
local PlayerModule = require("player.module")
local Scope = require("testkit.modules")

---@return table
local function make_fake_timer_class()
    local FakeTimer = {}
    FakeTimer.__index = FakeTimer
    function FakeTimer:new()
        return setmetatable({
            now = 0,
            next_id = 0,
            entries = {},
            closed = false,
        }, self)
    end

    function FakeTimer:after(delay, target, method, ...)
        assert(not self.closed, "timer closed")
        self.next_id = self.next_id + 1
        local id = self.next_id
        self.entries[id] = {
            id = id,
            deadline = self.now + delay,
            interval = 0,
            target = target,
            method = method,
            args = table.pack(...),
        }
        return id
    end

    function FakeTimer:every(interval, target, method, ...)
        assert(not self.closed, "timer closed")
        self.next_id = self.next_id + 1
        local id = self.next_id
        self.entries[id] = {
            id = id,
            deadline = self.now + interval,
            interval = interval,
            target = target,
            method = method,
            args = table.pack(...),
        }
        return id
    end

    function FakeTimer:cancel(id)
        if id ~= nil and self.entries[id] ~= nil then
            self.entries[id] = nil
            return true
        end
        return false
    end

    function FakeTimer:close()
        self.closed = true
        self.entries = {}
    end

    function FakeTimer:advance(sec)
        self.now = self.now + sec
        local due = {}
        for _, entry in pairs(self.entries) do
            if entry.deadline <= self.now then
                due[#due + 1] = entry
            end
        end
        table.sort(due, function(a, b)
            return a.id < b.id
        end)
        for i = 1, #due do
            local e = due[i]
            if not self.closed and self.entries[e.id] == e then
                if e.interval > 0 then
                    e.deadline = self.now + e.interval
                else
                    self.entries[e.id] = nil
                end
                e.target[e.method](e.target, table.unpack(e.args, 1, e.args.n))
            end
        end
    end

    return FakeTimer
end

---@param opts table?
---@return table env
local function setup_agent(opts)
    opts = opts or {}
    -- 2024-01-07 12:00:00 +08:00
    local now_sec = opts.now_sec or 1704600000
    local hpc_ns = opts.hpc_ns or 1000000000
    local hpc_step_ns = opts.hpc_step_ns or 0
    local db_players = opts.db_players or {}
    local pending_ops = opts.pending_ops or {}
    local gate_events = {}
    local rpc_calls = {}
    local audits = {}
    local forked_tasks = {}
    local defer_fork = opts.defer_fork == true
    local fail_save_pids = opts.fail_save_pids or {}
    local db_find_hook = opts.db_find_hook
    local db_update_calls = 0

    local cfg = {
        runtime = { env = opts.env or "dev" },
        node = { name = "game" },
        topology = { game_nodes = { "game" }, agents_per_game = 2 },
        calendar = { tz_offset_sec = 8 * 3600, reset_offset_sec = 0 },
        gm = { client_enabled = opts.gm_client_enabled == true },
        game = {
            grace_period_sec = opts.grace_period_sec or 60,
            replay_ring_size = opts.replay_ring_size or 128,
            replay_ring_max_bytes = opts.replay_ring_max_bytes or 262144,
            save_interval_sec = opts.save_interval_sec or 300,
            save_jitter_sec = 0,
            shutdown_save_concurrency = opts.shutdown_save_concurrency or 2,
            shutdown_save_retries = opts.shutdown_save_retries or 3,
            max_online = 1000,
            login_rate_capacity = 200,
            login_rate_per_sec = 100,
            gate_timeout_sec = 25,
            min_client_version = "",
            save_data_check = opts.save_data_check == true,
        },
    }

    -- 准备真实 data/demo.lua 供 DemoModule 读取
    local shared_tables = {}
    local multicast_subs = {}
    datatable.set_deps({
        sharetable = {
            loadtable = function(name, data)
                shared_tables[name] = data
            end,
            query = function(name)
                return shared_tables[name]
            end,
        },
        multicast = {
            new = function(o)
                local ch_id = (o and o.channel) or 1
                local ch = {
                    channel = ch_id,
                    dispatch = o and o.dispatch or nil,
                }
                function ch:subscribe()
                    multicast_subs[ch_id] = multicast_subs[ch_id] or {}
                    multicast_subs[ch_id][#multicast_subs[ch_id] + 1] = ch
                end

                function ch:unsubscribe()
                    multicast_subs[ch_id] = nil
                end

                function ch:publish(msg)
                    for _, sub in ipairs(multicast_subs[ch_id] or {}) do
                        if sub.dispatch then
                            sub.dispatch(sub, 0, msg)
                        end
                    end
                end

                return ch
            end,
        },
        datacenter = {
            set = function(g, k, v)
                shared_tables[g .. ":" .. k] = v
            end,
            get = function(g, k)
                return shared_tables[g .. ":" .. k]
            end,
        },
    })
    datatable.load_dir("../../data")

    local FakeTimer = make_fake_timer_class()

    local overrides = {
        skynet = {
            time = function()
                return now_sec
            end,
            now = function()
                return now_sec * 100
            end,
            hpc = function()
                local cur = hpc_ns
                hpc_ns = hpc_ns + hpc_step_ns
                return cur
            end,
            fork = function(fn)
                if defer_fork then
                    forked_tasks[#forked_tasks + 1] = fn
                else
                    fn()
                end
            end,
            sleep = function() end,
            wait = function() end,
            wakeup = function() end,
        },
        ["skynet.cluster"] = {
            register = function() end,
        },
        ["skynet.queue"] = function()
            return function(fn, ...)
                return fn(...)
            end
        end,
        log = { info = function() end, warn = function() end, failure = function() end },
        ["etc.cfg"] = cfg,
        ["game.audit"] = {
            emit = function(event, fields)
                audits[#audits + 1] = { event = event, fields = fields }
            end,
        },
        ["helper.protobuf"] = {
            load = protobuf.load,
            encode = protobuf.encode,
            decode = protobuf.decode,
            attach = function() end,
        },
        ["helper.node_version"] = {
            read = function()
                return "0.1.0-test"
            end,
        },
        ["helper.timer"] = FakeTimer,
        ["network.rpc"] = {
            call = function(target, cmd, col, filter)
                rpc_calls[#rpc_calls + 1] = { target = target, cmd = cmd, arg1 = col, arg2 = filter }
                if target == ".database" and cmd == "find_one" and col == "players" then
                    if db_find_hook then
                        db_find_hook(filter.player_id)
                    end
                    local doc = db_players[filter.player_id]
                    return base_error.succ, doc and table.deep_copy(doc) or nil
                end
                if target == ".database" and cmd == "find" and col == "pending_ops" then
                    return base_error.succ, table.deep_copy(pending_ops[filter.player_id] or {})
                end
                return base_error.succ, { ok = true }
            end,
            call_no_timeout = function(target, cmd, col, arg1, arg2)
                if target == ".database" and cmd == "insert" and col == "players" then
                    db_players[arg1.player_id] = table.deep_copy(arg1)
                    return base_error.succ, 1
                end
                if target == ".database" and cmd == "update_fields" and col == "players" then
                    db_update_calls = db_update_calls + 1
                    local pid = arg1.player_id
                    if fail_save_pids[pid] then
                        return base_error.call_fail, 0
                    end
                    local doc = db_players[pid]
                    if not doc then
                        return base_error.succ, 0
                    end
                    for k, v in pairs(arg2) do
                        local mod_name = k:match("^modules%.(.+)$")
                        if mod_name then
                            doc.modules = doc.modules or {}
                            doc.modules[mod_name] = table.deep_copy(v)
                        else
                            doc[k] = table.deep_copy(v)
                        end
                    end
                    return base_error.succ, 1
                end
                if target == ".database" and cmd == "delete_one" and col == "pending_ops" then
                    for pid, list in pairs(pending_ops) do
                        local kept = {}
                        for i = 1, #list do
                            if list[i]._id ~= arg1._id then
                                kept[#kept + 1] = list[i]
                            end
                        end
                        pending_ops[pid] = kept
                    end
                    return base_error.succ, 1
                end
                return base_error.succ, 1
            end,
            send = function(target, cmd, ...)
                gate_events[#gate_events + 1] = {
                    target = target,
                    cmd = cmd,
                    args = table.pack(...),
                }
                return base_error.succ
            end,
        },
        agent = false,
        ["player.player"] = false,
    }
    if opts.modules then
        overrides["player.modules"] = opts.modules
    end

    local scope = Scope.new(overrides)
    local Agent = require("agent")
    local service = Agent:new()
    service:init({ index = 1 })

    local function collect_delivered_frames()
        local out = {}
        for i = 1, #gate_events do
            local ev = gate_events[i]
            if ev.cmd == "deliver" then
                local batch = ev.args[2]
                for j = 1, #batch do
                    local frame = assert(protocol.decode_frame(batch[j].frame))
                    out[#out + 1] = {
                        session_id = batch[j].session_id,
                        gate_boot = ev.args[1],
                        frame = frame,
                        name = protocol.name_of(frame.id),
                    }
                end
            end
        end
        return out
    end

    return {
        scope = scope,
        service = service,
        cfg = cfg,
        db_players = db_players,
        pending_ops = pending_ops,
        gate_events = gate_events,
        rpc_calls = rpc_calls,
        audits = audits,
        fail_save_pids = fail_save_pids,
        collect_delivered_frames = collect_delivered_frames,
        publish_datatable_reload = function(names)
            for _, list in pairs(multicast_subs) do
                for i = 1, #list do
                    if list[i].dispatch then
                        list[i].dispatch(list[i], 0, { names = names })
                    end
                end
            end
        end,
        clear_events = function()
            for i = #gate_events, 1, -1 do
                gate_events[i] = nil
            end
        end,
        flush_forks = function()
            while #forked_tasks > 0 do
                local fn = table.remove(forked_tasks, 1)
                fn()
            end
        end,
        set_now = function(ts)
            now_sec = ts
        end,
        get_update_calls = function()
            return db_update_calls
        end,
    }
end

describe("agent service", function()
    before_each(function()
        assert.is_true(protobuf.load("../../proto"))
        protocol.attach()
        game_error.attach()
        clock.set_offset(0, "dev")
        player_call.clear_current_player(nil)
    end)

    after_each(function()
        clock.set_offset(0, "dev")
        datatable.reset()
        player_call.clear_current_player(nil)
    end)

    it("登录严格按序下发 LoginRes(sid=0) -> NewDayPush -> on_login 推送，并支持 EchoReq 与业务错误", function()
        local LoginPushMod = setmetatable(class(), { __index = PlayerModule })
        LoginPushMod.name = "login_push"
        function LoginPushMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function LoginPushMod:on_login()
            self:send("NoticePush", { from_player_id = "system", message = "welcome" })
        end

        local demo_mod = require("player.modules.demo")
        -- 存档停留在昨天，以触发登录时的跨天 NewDayPush
        local yesterday = 1704600000 - 86400
        local env = setup_agent({
            modules = { demo_mod, LoginPushMod },
            db_players = {
                ["100001"] = {
                    player_id = "100001",
                    account = "alice",
                    created_at = yesterday,
                    last_login_at = yesterday,
                    last_day_index = 19728,
                    last_week_index = 2818,
                    flags = {},
                    applied_migrations = {},
                    modules = { demo = { echo_count = 2, daily_echo_count = 2, last_message = "old" } },
                },
            },
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        local login_res = env.service:login({}, {
            player_id = "100001",
            account = "alice",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 11,
            seq = 7,
            ip = "127.0.0.1",
            maintain_at = 0,
            is_gm = false,
        })
        assert.is_true(login_res.ok)

        local frames = env.collect_delivered_frames()
        assert.are.equal(3, #frames)
        assert.are.equal("LoginRes", frames[1].name)
        assert.are.equal(0, frames[1].frame.sid)
        assert.are.equal(7, frames[1].frame.seq)
        local login_body = protocol.decode_payload("LoginRes", frames[1].frame.payload)
        assert.are.equal("100001", login_body.player_id)
        assert.are.equal("0.1.0-test", login_body.server_version)
        assert.is_true(#login_body.resume_token == 64)

        assert.are.equal("NewDayPush", frames[2].name)
        assert.are.equal(1, frames[2].frame.sid)
        assert.are.equal("NoticePush", frames[3].name)
        assert.are.equal(2, frames[3].frame.sid)

        -- EchoReq 正常处理 + 读取真实 demo 配表
        env.clear_events()
        env.service:client(
            {},
            "100001",
            "gate",
            "gate",
            "boot-1",
            11,
            protocol.id_of("EchoReq"),
            8,
            protocol.encode_payload("EchoReq", { message = "ping!" })
        )
        local echo_frames = env.collect_delivered_frames()
        assert.are.equal(1, #echo_frames)
        assert.are.equal("EchoRes", echo_frames[1].name)
        assert.are.equal(8, echo_frames[1].frame.seq)
        assert.are.equal(3, echo_frames[1].frame.sid)
        local echo_body = protocol.decode_payload("EchoRes", echo_frames[1].frame.payload)
        assert.are.equal(3, echo_body.count)
        assert.are.equal("Demo Alpha", echo_body.demo_item_name)

        -- 陈旧会话 4 元组被拒绝并返回 SESSION_EXPIRED
        env.clear_events()
        env.service:client(
            {},
            "100001",
            "gate",
            "gate",
            "boot-1",
            999,
            protocol.id_of("EchoReq"),
            9,
            protocol.encode_payload("EchoReq", { message = "stale" })
        )
        local stale_frames = env.collect_delivered_frames()
        assert.are.equal(1, #stale_frames)
        assert.are.equal(game_error.SESSION_EXPIRED, stale_frames[1].frame.code)
        assert.are.equal(9, stale_frames[1].frame.seq)
    end)

    it("模块 load 异常时 fail-closed 不登记玩家、不写库；并发登录忙锁立即返回 BUSY", function()
        -- 1. fail-closed load
        local FailLoadMod = setmetatable(class(), { __index = PlayerModule })
        FailLoadMod.name = "fail_load"
        function FailLoadMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function FailLoadMod:load()
            error("bad save")
        end

        local env1 = setup_agent({
            modules = { FailLoadMod },
            db_players = {
                ["100001"] = { player_id = "100001", account = "a", created_at = 1704600000, modules = {} },
            },
        })
        local r_fail = env1.service:login({}, {
            player_id = "100001",
            account = "a",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 1,
            seq = 1,
        })
        assert.is_false(r_fail.ok)
        assert.are.equal(game_error.INTERNAL_ERROR, r_fail.code)
        assert.is_nil(env1.service.players["100001"])
        assert.are.equal(0, env1.get_update_calls())
        env1.service:close()
        env1.scope:restore()

        -- 2. 并发登录忙锁 BUSY
        local env2 = setup_agent({
            db_find_hook = function()
                coroutine.yield("paused_in_db")
            end,
        })
        finally(function()
            env2.service:close()
            env2.scope:restore()
        end)

        local req = {
            player_id = "100002",
            account = "bob",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 2,
            seq = 1,
        }
        local co = coroutine.create(function()
            return env2.service:login({}, req)
        end)
        local ok_co, tag = coroutine.resume(co)
        assert.is_true(ok_co)
        assert.are.equal("paused_in_db", tag)

        local r_busy = env2.service:login({}, req)
        assert.is_false(r_busy.ok)
        assert.are.equal(game_error.BUSY, r_busy.code)

        local ok_done, r_ok = coroutine.resume(co)
        assert.is_true(ok_done)
        assert.is_true(r_ok.ok)
        assert.is_nil(env2.service.busy["100002"])
    end)

    it("顶号先冲刷待发 outbox 再发 KickPush，断线宽限期支持补帧重连、环断档拒绝、在线换网重连与存盘失败滞留重试", function()
        local logout_calls = 0
        local SpyMod = setmetatable(class(), { __index = PlayerModule })
        SpyMod.name = "spy"
        function SpyMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function SpyMod:on_logout()
            logout_calls = logout_calls + 1
        end

        local demo_mod = require("player.modules.demo")
        local env = setup_agent({
            modules = { demo_mod, SpyMod },
            defer_fork = true,
            grace_period_sec = 60,
            replay_ring_size = 3,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        -- 首次登录
        assert.is_true(env.service:login({}, {
            player_id = "100001",
            account = "alice",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 10,
            seq = 1,
        }).ok)
        local p = env.service.players["100001"]
        local tok1 = p.resume_token
        env.clear_events()

        -- 产生一条待发 outbox 帧（defer_fork=true 尚未自动冲刷），此时顶号应先冲刷 deliver 再发 kick
        p:send_push("NoticePush", { from_player_id = "sys", message = "before_kick" })
        assert.is_true(env.service:login({}, {
            player_id = "100001",
            account = "alice",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 11,
            seq = 2,
        }).ok)
        -- 验证事件顺序：先 deliver(before_kick) -> 再 kick(session 10, KICK_DUPLICATE_LOGIN) -> 再 deliver(LoginRes)
        assert.are.equal("deliver", env.gate_events[1].cmd)
        assert.are.equal("kick", env.gate_events[2].cmd)
        assert.are.equal(10, env.gate_events[2].args[2])
        assert.are.equal("KICK_DUPLICATE_LOGIN", env.gate_events[2].args[4])
        local tok2 = p.resume_token
        assert.are_not.equal(tok1, tok2)

        -- 旧连接 session=10 迟到的 disconnect 必须被忽略
        env.service:disconnect({}, "100001", "gate", "gate", "boot-1", 10)
        assert.are.equal("online", p.state)

        -- 活跃连接 session=11 断线进入 grace
        env.service:disconnect({}, "100001", "gate", "gate", "boot-1", 11)
        assert.are.equal("grace", p.state)
        assert.are.equal(0, env.service:online({}).online)
        assert.are.equal(1, env.service:online({}).loaded)

        -- 宽限期内收到跨玩家 player_cmd 推送 NoticePush（存入回放环，sid=1）
        local cmd_res = env.service:player_cmd({}, "100001", "demo", "deliver_notice", {
            from = "100002",
            message = "missed_while_offline",
        })
        assert.is_true(cmd_res.ok)
        assert.are.equal(1, p.head_sid)

        -- 错误 resume_token 重连被拒
        local bad_rec = env.service:reconnect({}, {
            player_id = "100001",
            resume_token = "wrong",
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 12,
            seq = 3,
        })
        assert.is_false(bad_rec.ok)
        assert.are.equal(game_error.SESSION_EXPIRED, bad_rec.code)

        -- 正确重连：先发 ReconnectRes(sid=0, head_sid=1)，再补发 NoticePush(sid=1)
        env.clear_events()
        local ok_rec = env.service:reconnect({}, {
            player_id = "100001",
            resume_token = tok2,
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 12,
            seq = 3,
        })
        assert.is_true(ok_rec.ok)
        assert.are.equal("online", p.state)
        local tok3 = p.resume_token
        assert.are_not.equal(tok2, tok3)
        local rec_frames = env.collect_delivered_frames()
        assert.are.equal(2, #rec_frames)
        assert.are.equal("ReconnectRes", rec_frames[1].name)
        assert.are.equal(0, rec_frames[1].frame.sid)
        assert.are.equal(1, protocol.decode_payload("ReconnectRes", rec_frames[1].frame.payload).head_sid)
        assert.are.equal("NoticePush", rec_frames[2].name)
        assert.are.equal(1, rec_frames[2].frame.sid)

        -- 在线态 4G/WiFi 切换直接重连：踢掉旧 session=12 并绑定 session=13
        env.clear_events()
        local ok_switch = env.service:reconnect({}, {
            player_id = "100001",
            resume_token = tok3,
            last_sid = 1,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 13,
            seq = 4,
        })
        assert.is_true(ok_switch.ok)
        assert.are.equal("kick", env.gate_events[1].cmd)
        assert.are.equal(12, env.gate_events[1].args[2])
        local tok4 = p.resume_token

        -- 撑爆回放环(size=3)导致 last_sid=0 断档 -> SESSION_EXPIRED
        for i = 1, 5 do
            p:send_push("NoticePush", { from_player_id = "sys", message = "overflow-" .. i })
        end
        env.flush_forks()
        local gap_rec = env.service:reconnect({}, {
            player_id = "100001",
            resume_token = tok4,
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 14,
            seq = 5,
        })
        assert.is_false(gap_rec.ok)
        assert.are.equal(game_error.SESSION_EXPIRED, gap_rec.code)

        -- 断线到期存盘失败时不驱逐玩家，重试成功后驱逐且 on_logout 只调用一次
        p.modules.demo.echo_count = 88
        p.modules.demo:mark_dirty()
        env.service:disconnect({}, "100001", "gate", "gate", "boot-1", 13)
        env.fail_save_pids["100001"] = true

        env.service.timer:advance(60)
        assert.are.equal(1, logout_calls)
        assert.is_true(p.logged_out)
        assert.is_not_nil(env.service.players["100001"])

        -- 存盘恢复后定时重试成功并卸载，on_logout 不重复触发
        env.fail_save_pids["100001"] = nil
        env.service.timer:advance(5)
        assert.are.equal(1, logout_calls)
        assert.is_nil(env.service.players["100001"])
        assert.are.equal(88, env.db_players["100001"].modules.demo.echo_count)
    end)

    it("玩家定时器防 ABA、gate_lost 转宽限期、停机有界并发存盘与指标导出", function()
        local timer_hits = {}
        local TimerMod = setmetatable(class(), { __index = PlayerModule })
        TimerMod.name = "timer_spy"
        function TimerMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function TimerMod:on_tick(tag)
            timer_hits[#timer_hits + 1] = tag
        end

        local demo_mod = require("player.modules.demo")
        local env = setup_agent({
            modules = { demo_mod, TimerMod },
            grace_period_sec = 10,
            shutdown_save_retries = 2,
        })
        finally(function()
            env.scope:restore()
        end)

        -- 登录玩家 100001，注册 20s 定时器，随后卸载并重新登录为新对象，旧定时器不得触发
        assert.is_true(env.service:login({}, {
            player_id = "100001",
            account = "a1",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 1,
            seq = 1,
        }).ok)
        local p_old = env.service.players["100001"]
        p_old.modules.timer_spy:timer_after(20, "on_tick", "old_instance")
        env.service:disconnect({}, "100001", "gate", "gate", "boot-1", 1)
        env.service.timer:advance(10) -- 卸载旧实例（同时取消了 timer_handles）
        assert.is_nil(env.service.players["100001"])

        -- 人工再模拟一个残留旧回调（即使定时器未取消，身份比对也阻断 ABA）
        assert.is_true(env.service:login({}, {
            player_id = "100001",
            account = "a1",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 2,
            seq = 1,
        }).ok)
        env.service:_on_player_timer("100001", p_old, false, {}, "timer_spy", "on_tick", table.pack("stale_aba"))
        assert.are.same({}, timer_hits)

        -- gate_lost 将受影响网关上的玩家切入 grace
        env.service:gate_lost({}, "gate", "gate", "boot-1")
        assert.are.equal("grace", env.service.players["100001"].state)

        -- 登录第二个玩家 100002（正常存盘），故意令 100001 停机存盘失败
        assert.is_true(env.service:login({}, {
            player_id = "100002",
            account = "a2",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-2",
            session_id = 3,
            seq = 1,
        }).ok)
        env.service.players["100001"].modules.demo.echo_count = 11
        env.service.players["100001"].modules.demo:mark_dirty()
        env.service.players["100002"].modules.demo.echo_count = 22
        env.service.players["100002"].modules.demo:mark_dirty()

        -- 指标检查
        local families = env.service:metrics(".agent_1")
        local family_names = {}
        for i = 1, #families do
            family_names[families[i].name] = true
        end
        assert.is_true(family_names["agent_players_online"])
        assert.is_true(family_names["agent_players_loaded"])
        assert.is_true(family_names["agent_requests_total"])
        assert.is_true(family_names["agent_saves_total"])

        -- 停机存盘：100001 失败、100002 仍成功落盘，close() 返回 false 且不卡死
        env.fail_save_pids["100001"] = true
        local close_ok = env.service:close()
        assert.is_false(close_ok)
        assert.are.equal(22, env.db_players["100002"].modules.demo.echo_count)
        assert.are.equal(0, env.service:online({}).loaded)
    end)

    it("客户端 GmReq 权限门控（默认 403、is_gm/client_enabled 放行、严禁服级 GM 转发）与审计", function()
        local env = setup_agent({ gm_client_enabled = false })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        -- 两个玩家登录：100001 普通玩家，100002 普通玩家
        assert.is_true(env.service:login({}, {
            player_id = "100001",
            account = "alice",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 1,
            seq = 1,
            is_gm = false,
        }).ok)
        assert.is_true(env.service:login({}, {
            player_id = "100002",
            account = "bob",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 2,
            seq = 1,
            is_gm = false,
        }).ok)

        local function send_gm(pid, session_id, seq, command, args_json)
            env.clear_events()
            env.service:client(
                {},
                pid,
                "gate",
                "gate",
                "boot-1",
                session_id,
                protocol.id_of("GmReq"),
                seq,
                protocol.encode_payload("GmReq", {
                    command = command,
                    args_json = args_json or "",
                })
            )
            return env.collect_delivered_frames()
        end

        -- 1. 默认关闭且无 GM 权限 -> 403 FORBIDDEN
        local f_forbid = send_gm("100001", 1, 10, "set_count", '{"count":9}')
        assert.are.equal(1, #f_forbid)
        assert.are.equal(game_error.FORBIDDEN, f_forbid[1].frame.code)
        assert.are.equal("GmRes", f_forbid[1].name)
        assert.are.equal(0, env.service.players["100001"].modules.demo.echo_count)

        -- 2. 赋予 player.flags.is_gm = true -> 即使 client_enabled=false 也放行自身 module.gm
        env.service.players["100001"].flags.is_gm = true
        local f_ok = send_gm("100001", 1, 11, "set_count", '{"count":42,"player_id":"100002"}')
        assert.are.equal(1, #f_ok)
        assert.are.equal(0, f_ok[1].frame.code)
        assert.are.equal("GmRes", f_ok[1].name)
        local gm_body = protocol.decode_payload("GmRes", f_ok[1].frame.payload)
        assert.are.same({ echo_count = 42 }, cjson.decode(gm_body.result_json))
        -- 仅修改发起者自身，绝不影响 100002
        assert.are.equal(42, env.service.players["100001"].modules.demo.echo_count)
        assert.are.equal(0, env.service.players["100002"].modules.demo.echo_count)

        -- 3. 尝试经客户端 GmReq 调用服级命令（kick_all / ban / reload_data / maintenance）-> 404 且绝不转发 .login
        local rpc_count_before = #env.rpc_calls
        for _, forbidden_cmd in ipairs({ "kick_all", "ban", "maintenance", "reload_data", "clock_offset" }) do
            local f_srv = send_gm("100001", 1, 12, forbidden_cmd, "{}")
            assert.are.equal(1, #f_srv)
            assert.are.equal(game_error.NOT_FOUND, f_srv[1].frame.code)
        end
        assert.are.equal(rpc_count_before, #env.rpc_calls)

        -- 4. 非法 args_json -> 400 BAD_REQUEST
        local f_bad_json = send_gm("100001", 1, 13, "set_count", "{not-json")
        assert.are.equal(1, #f_bad_json)
        assert.are.equal(game_error.BAD_REQUEST, f_bad_json[1].frame.code)

        -- 5. 开启 client_enabled=true 时普通玩家也可调用自身 module.gm（空 args_json 按 {} 处理）
        env.cfg.gm.client_enabled = true
        local f_dev_ok = send_gm("100002", 2, 14, "demo.set_count", '{"count":7}')
        assert.are.equal(1, #f_dev_ok)
        assert.are.equal(0, f_dev_ok[1].frame.code)
        assert.are.equal(7, env.service.players["100002"].modules.demo.echo_count)

        -- 审计事件记录完整
        local gm_client_audits = 0
        for i = 1, #env.audits do
            if env.audits[i].event == "gm_client" then
                gm_client_audits = gm_client_audits + 1
            end
        end
        assert.is_true(gm_client_audits >= 8)
    end)

    it("kick_all、set_clock_offset 跨天推送、datatable 重载回调与 O(1) 有界基数指标导出", function()
        local env = setup_agent({
            hpc_ns = 1000000000,
            hpc_step_ns = 5000000, -- 每次调用递增 5ms
            gm_client_enabled = false,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        -- 登录玩家 100001（在线）与 100002（在线后断线进入 grace）
        assert.is_true(env.service:login({}, {
            player_id = "100001",
            account = "alice",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 1,
            seq = 1,
        }).ok)
        assert.is_true(env.service:login({}, {
            player_id = "100002",
            account = "bob",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 2,
            seq = 1,
        }).ok)

        -- 触发配表重载组播回调
        env.publish_datatable_reload({ "demo" })
        assert.are.equal(1, env.service.datatable_reloads)

        -- 客户端成功 EchoReq + 业务失败 EchoReq + 未知 msg_id（多随机 ID 归并到 __unknown__）+ 禁止 GmReq
        env.service:client(
            {},
            "100001",
            "gate",
            "gate",
            "boot-1",
            1,
            protocol.id_of("EchoReq"),
            2,
            protocol.encode_payload("EchoReq", { message = "hi" })
        )
        env.service:client(
            {},
            "100001",
            "gate",
            "gate",
            "boot-1",
            1,
            protocol.id_of("EchoReq"),
            3,
            protocol.encode_payload("EchoReq", { message = "" })
        )
        env.service:client({}, "100001", "gate", "gate", "boot-1", 1, 0x11111111, 4, "")
        env.service:client({}, "100001", "gate", "gate", "boot-1", 1, 0x22222222, 5, "")
        env.service:client(
            {},
            "100001",
            "gate",
            "gate",
            "boot-1",
            1,
            protocol.id_of("GmReq"),
            6,
            protocol.encode_payload("GmReq", { command = "set_count", args_json = "{}" })
        )

        -- 触发 100002 进入 grace，然后验证 set_clock_offset 立即向在线的 100001 推送 NewDayPush
        env.service:disconnect({}, "100002", "gate", "gate", "boot-1", 2)
        env.clear_events()

        -- prod 拒绝 set_clock_offset
        env.cfg.runtime.env = "prod"
        local r_prod = env.service:set_clock_offset({}, 86400, true)
        assert.is_false(r_prod.ok)
        assert.are.equal(game_error.FORBIDDEN, r_prod.code)
        assert.are.equal(0, clock.get_offset())
        env.cfg.runtime.env = "dev"

        -- dev 推进 +86400s -> 100001 立刻收到 NewDayPush，daily_echo_count 归零
        assert.are.equal(1, env.service.players["100001"].modules.demo.daily_echo_count)
        local r_clk = env.service:set_clock_offset({}, 86400, true)
        assert.is_true(r_clk.ok)
        assert.are.equal(86400, clock.get_offset())
        assert.are.equal(1, r_clk.rolled_day)
        assert.are.equal(0, env.service.players["100001"].modules.demo.daily_echo_count)
        local day_frames = env.collect_delivered_frames()
        assert.are.equal(1, #day_frames)
        assert.are.equal("NewDayPush", day_frames[1].name)

        -- 触发一次成功存盘与一次失败存盘
        assert.is_true(env.service.players["100001"]:flush_save())
        env.service.players["100001"].modules.demo:mark_dirty()
        env.fail_save_pids["100001"] = true
        assert.is_false(env.service.players["100001"]:flush_save())
        env.fail_save_pids["100001"] = nil

        -- 检查完整 7 组 O(1) 有界基数指标与 Prometheus 文本渲染
        local families = env.service:metrics(".agent_1")
        local by_name = {}
        for i = 1, #families do
            by_name[families[i].name] = families[i]
        end

        assert.is_not_nil(by_name.agent_players_online)
        assert.is_not_nil(by_name.agent_players_loaded)
        assert.is_not_nil(by_name.agent_requests_total)
        assert.is_not_nil(by_name.agent_request_errors_total)
        assert.is_not_nil(by_name.agent_request_duration_seconds_sum)
        assert.is_not_nil(by_name.agent_pushes_total)
        assert.is_not_nil(by_name.agent_saves_total)

        assert.are.equal(1, by_name.agent_players_online.samples[1].value)
        assert.are.equal(2, by_name.agent_players_loaded.samples[1].value)
        assert.is_true(by_name.agent_pushes_total.samples[1].value >= 1)

        -- 校验 agent_requests_total 仅含有限标签：EchoReq(2), GmReq(1), __unknown__(2)
        local req_counts = {}
        for _, s in ipairs(by_name.agent_requests_total.samples) do
            req_counts[s.labels.msg] = s.value
        end
        assert.are.same({ EchoReq = 2, GmReq = 1, __unknown__ = 2 }, req_counts)

        -- 校验 agent_request_errors_total 标签使用 ErrorCode 枚举名
        local err_counts = {}
        for _, s in ipairs(by_name.agent_request_errors_total.samples) do
            err_counts[s.labels.msg .. ":" .. s.labels.code] = s.value
        end
        assert.are.same({
            ["EchoReq:DEMO_INVALID_TEXT"] = 1,
            ["GmReq:FORBIDDEN"] = 1,
            ["__unknown__:NOT_FOUND"] = 2,
        }, err_counts)

        -- 校验 agent_request_duration_seconds_sum 非零累加
        local dur_by_msg = {}
        for _, s in ipairs(by_name.agent_request_duration_seconds_sum.samples) do
            dur_by_msg[s.labels.msg] = s.value
        end
        assert.is_true(dur_by_msg.EchoReq > 0)
        assert.is_true(dur_by_msg.__unknown__ > 0)

        -- 校验 Prometheus 文本渲染有效且无未知 msg_id 泄漏
        local rendered = Metrics.render(families)
        assert.is_truthy(rendered:find("agent_players_online", 1, true))
        assert.is_truthy(rendered:find('agent_requests_total{msg="EchoReq"', 1, true))
        assert.is_truthy(rendered:find('agent_request_errors_total{code="DEMO_INVALID_TEXT",msg="EchoReq"', 1, true))
        assert.is_truthy(rendered:find("agent_request_duration_seconds_sum", 1, true))
        assert.is_truthy(rendered:find("agent_pushes_total", 1, true))
        assert.is_truthy(rendered:find('agent_saves_total{service=".agent_1",status="ok"} 1', 1, true))
        assert.is_truthy(rendered:find('agent_saves_total{service=".agent_1",status="fail"} 1', 1, true))
        assert.is_nil(rendered:find("0x11111111", 1, true))

        -- kick_all 踢出所有在线玩家并清空 fatal resume_token
        env.clear_events()
        local ka = env.service:kick_all({}, game_error.KICK_ADMIN, true, "server maint")
        assert.are.same({ kicked = 1 }, ka)
        assert.are.equal("grace", env.service.players["100001"].state)
        assert.is_nil(env.service.players["100001"].resume_token)
        assert.is_nil(env.service.players["100002"].resume_token)
        assert.are.equal(0, env.service:online({}).online)
        local kick_ev
        for i = 1, #env.gate_events do
            if env.gate_events[i].cmd == "kick" then
                kick_ev = env.gate_events[i]
            end
        end
        assert.is_not_nil(kick_ev)
        assert.are.equal("KICK_ADMIN", kick_ev.args[4])
    end)

    it("login/reconnect/grace_timeout 异常时 <close> 忙锁自动释放，绝不永久卡死 BUSY", function()
        local should_throw_find = true
        local env = setup_agent({
            grace_period_sec = 10,
            db_find_hook = function()
                if should_throw_find then
                    coroutine.yield("paused_find")
                    error("simulated db find crash")
                end
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        -- 1. Agent:login 途中抛异常 -> <close> 自动清理 busy[pid]
        local req = {
            player_id = "100051",
            account = "crash_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 1,
            seq = 1,
        }
        local co = coroutine.create(function()
            return pcall(env.service.login, env.service, {}, req)
        end)
        local ok_step1, tag = coroutine.resume(co)
        assert.is_true(ok_step1)
        assert.are.equal("paused_find", tag)
        assert.are.equal("logging_in", env.service.busy["100051"])
        assert.are.equal(game_error.BUSY, env.service:login({}, req).code)

        local ok_step2, ok_login = coroutine.resume(co)
        assert.is_true(ok_step2)
        assert.is_false(ok_login)
        assert.is_nil(env.service.busy["100051"])

        -- 恢复后登录成功
        should_throw_find = false
        assert.is_true(env.service:login({}, req).ok)
        local p = env.service.players["100051"]
        assert.is_not_nil(p)

        -- 2. Agent:reconnect 途中抛异常 -> <close> 自动清理 busy[pid]
        local orig_can_replay = p.can_replay
        p.can_replay = function()
            error("simulated reconnect crash")
        end
        local ok_rec = pcall(env.service.reconnect, env.service, {}, {
            player_id = "100051",
            resume_token = p.resume_token,
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 2,
            seq = 2,
        })
        assert.is_false(ok_rec)
        assert.is_nil(env.service.busy["100051"])
        p.can_replay = orig_can_replay

        -- 正常重连仍可成功
        assert.is_true(env.service:reconnect({}, {
            player_id = "100051",
            resume_token = p.resume_token,
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 2,
            seq = 3,
        }).ok)

        -- 3. Agent:_on_grace_timeout 途中抛异常 -> <close> 自动清理 busy[pid]
        env.service:disconnect({}, "100051", "gate", "gate", "boot-1", 2)
        local orig_flush = p.flush_save
        p.flush_save = function()
            error("simulated grace flush crash")
        end
        local ok_grace = pcall(env.service.timer.advance, env.service.timer, 10)
        assert.is_false(ok_grace)
        assert.is_nil(env.service.busy["100051"])
        assert.is_true(p.logged_out)
        assert.are.equal(p, env.service.players["100051"])
        p.flush_save = orig_flush
    end)

    it("宽限期存盘失败滞留内存(logged_out=true)期间拒绝重连/推送/命令，全新登录可无损恢复脏数据", function()
        local env = setup_agent({ grace_period_sec = 5 })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        assert.is_true(env.service:login({}, {
            player_id = "100060",
            account = "retained_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 1,
            seq = 1,
        }).ok)
        local p = env.service.players["100060"]
        local tok = p.resume_token
        p.modules.demo.echo_count = 55
        p.modules.demo:mark_dirty()

        env.service:disconnect({}, "100060", "gate", "gate", "boot-1", 1)
        env.fail_save_pids["100060"] = true
        env.service.timer:advance(5)

        -- 存盘失败后玩家滞留内存、logged_out=true、dirty_rev > saved_rev
        assert.are.equal(p, env.service.players["100060"])
        assert.is_true(p.logged_out)
        assert.are.equal("grace", p.state)
        assert.is_true(p.module_dirty_rev.demo > p.module_saved_rev.demo)

        -- logged_out 期间必须拒绝 ReconnectReq、player_cmd 并静默忽略 push
        local rec_res = env.service:reconnect({}, {
            player_id = "100060",
            resume_token = tok,
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 2,
            seq = 2,
        })
        assert.is_false(rec_res.ok)
        assert.are.equal(game_error.SESSION_EXPIRED, rec_res.code)

        local cmd_res = env.service:player_cmd({}, "100060", "demo", "deliver_notice", {
            from = "100002",
            message = "should-not-deliver",
        })
        assert.is_false(cmd_res.ok)
        assert.are.equal(game_error.NOT_ONLINE, cmd_res.code)

        local head_before = p.head_sid
        env.service:push(
            {},
            "100060",
            protocol.id_of("NoticePush"),
            protocol.encode_payload("NoticePush", { from_player_id = "sys", message = "ignored" })
        )
        assert.are.equal(head_before, p.head_sid)

        -- 全新登录必须清除 logged_out、复用内存实例且保留未落盘的 echo_count=55
        assert.is_true(env.service:login({}, {
            player_id = "100060",
            account = "retained_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 3,
            seq = 3,
        }).ok)
        assert.is_false(p.logged_out)
        assert.are.equal("online", p.state)
        assert.are.equal(55, p.modules.demo.echo_count)
        assert.is_true(p.module_dirty_rev.demo > p.module_saved_rev.demo)

        -- DB 恢复后落盘写入 55
        env.fail_save_pids["100060"] = nil
        assert.is_true(p:flush_save())
        assert.are.equal(55, env.db_players["100060"].modules.demo.echo_count)
    end)
end)
