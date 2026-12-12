local class = require("class")
local cjson = require("cjson.safe")
local base_error = require("base_error")
local protobuf = require("helper.protobuf")
local Metrics = require("helper.metrics")
local protocol = require("game.protocol")
local game_error = require("game.error")
local clock = require("game.clock")
local server_meta = require("game.server_meta")
local datatable = require("game.datatable")
local player_call = require("game.player_call")
local PlayerModule = require("player.module")
local Scope = require("testkit.modules")

---@param on_advance fun(sec: number)?
---@return table
local function make_fake_timer_class(on_advance)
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
        if on_advance then
            on_advance(sec)
        end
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
    local mono_sec = opts.mono_sec or 1000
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
    local fail_done_ids = opts.fail_done_ids or {}
    local fail_mail_sends = opts.fail_mail_sends or {}
    local mail_sends = {}
    local db_find_hook = opts.db_find_hook
    local inbox_claim_hook = opts.inbox_claim_hook
    local inbox_done_hook = opts.inbox_done_hook
    local inbox_fail_hook = opts.inbox_fail_hook
    local db_update_calls = 0

    local cfg = {
        runtime = { env = opts.env or "dev" },
        node = { name = "game" },
        redis = opts.redis,
        topology = { game_nodes = { "game" }, agents_per_game = 2 },
        calendar = { tz_offset_sec = 8 * 3600, reset_offset_sec = 0 },
        gm = { client_enabled = opts.gm_client_enabled == true },
        game = {
            session_timeout_sec = opts.session_timeout_sec or 300,
            replay_ring_size = opts.replay_ring_size or 128,
            replay_ring_max_bytes = opts.replay_ring_max_bytes or 262144,
            save_interval_sec = opts.save_interval_sec or 300,
            save_jitter_sec = 0,
            shutdown_save_concurrency = opts.shutdown_save_concurrency or 2,
            shutdown_save_retries = opts.shutdown_save_retries or 3,
            max_online = 1000,
            login_rate_capacity = 200,
            login_rate_per_sec = 100,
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

    local FakeTimer = make_fake_timer_class(function(sec)
        mono_sec = mono_sec + sec
    end)

    local overrides = {
        skynet = {
            time = function()
                return now_sec
            end,
            now = function()
                return mono_sec * 100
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
            call_timeout = function(target, timeout_ticks, cmd, col, filter)
                rpc_calls[#rpc_calls + 1] = {
                    target = target,
                    timeout_ticks = timeout_ticks,
                    cmd = cmd,
                    arg1 = col,
                    arg2 = filter,
                }
                if target == ".database" and cmd == "find_one" and col == "players" then
                    if db_find_hook then
                        db_find_hook(filter.player_id)
                    end
                    local doc = db_players[filter.player_id]
                    return base_error.succ, doc and table.deep_copy(doc) or nil
                end
                return base_error.succ, { ok = true }
            end,
            call = function(target, cmd, col, filter)
                rpc_calls[#rpc_calls + 1] = { target = target, cmd = cmd, arg1 = col, arg2 = filter }
                if target == ".database" and cmd == "find_one" and col == "players" then
                    if db_find_hook then
                        db_find_hook(filter.player_id)
                    end
                    local doc = db_players[filter.player_id]
                    return base_error.succ, doc and table.deep_copy(doc) or nil
                end
                return base_error.succ, { ok = true }
            end,
            call_no_timeout = function(target, cmd, col, arg1, arg2)
                if target == ".mail" and cmd == "send" then
                    local pid, mail_spec = col, arg1
                    if fail_mail_sends[mail_spec.biz_key] then
                        return base_error.call_fail
                    end
                    mail_sends[#mail_sends + 1] = { player_id = pid, spec = table.deep_copy(mail_spec) }
                    return base_error.succ, { _id = "mail-" .. #mail_sends, biz_key = mail_spec.biz_key }
                end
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
                if target == ".database" and cmd == "find_and_modify" and col == "pending_ops" then
                    local pid = arg1.query.player_id
                    if inbox_claim_hook then
                        inbox_claim_hook(pid, arg1)
                    end
                    local list = pending_ops[pid] or {}
                    local candidates = {}
                    for i = 1, #list do
                        local doc = list[i]
                        local cur_status = doc.status or "pending"
                        if cur_status == arg1.query.status then
                            candidates[#candidates + 1] = doc
                        end
                    end
                    table.sort(candidates, function(a, b)
                        local ca = a.created_at or 0
                        local cb = b.created_at or 0
                        if ca ~= cb then
                            return ca < cb
                        end
                        return (a._id or "") < (b._id or "")
                    end)
                    local chosen = candidates[1]
                    if not chosen then
                        return base_error.succ, nil
                    end
                    for k, v in pairs(arg1.update["$set"]) do
                        chosen[k] = v
                    end
                    return base_error.succ, table.deep_copy(chosen)
                end
                if target == ".database" and cmd == "update_many_fields" and col == "pending_ops" then
                    local ids = arg1 and arg1._id and arg1._id["$in"] or {}
                    local id_set = {}
                    for i = 1, #ids do
                        if inbox_done_hook then
                            inbox_done_hook(ids[i])
                        end
                        if fail_done_ids[ids[i]] then
                            return base_error.call_fail, 0
                        end
                        id_set[ids[i]] = true
                    end
                    local updated = 0
                    for _, list in pairs(pending_ops) do
                        for i = 1, #list do
                            local doc = list[i]
                            if id_set[doc._id] and (doc.status or "pending") == arg1.status then
                                for k, v in pairs(arg2) do
                                    doc[k] = v
                                end
                                updated = updated + 1
                            end
                        end
                    end
                    return base_error.succ, updated
                end
                if target == ".database" and cmd == "update_fields" and col == "pending_ops" then
                    if inbox_fail_hook then
                        inbox_fail_hook(arg1._id, arg2)
                    end
                    local updated = 0
                    for _, list in pairs(pending_ops) do
                        for i = 1, #list do
                            local doc = list[i]
                            if doc._id == arg1._id and (doc.status or "pending") == arg1.status then
                                for k, v in pairs(arg2) do
                                    doc[k] = v
                                end
                                updated = updated + 1
                            end
                        end
                    end
                    return base_error.succ, updated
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

    if opts.skip_boot_id ~= true and server_meta.get_boot_id() == nil then
        server_meta._state.boot_id = opts.boot_id or "test-agent-boot"
    end

    local scope = Scope.new(overrides)
    local Agent = require("agent")
    local service = Agent:new()
    local ok_init, err_init = pcall(service.init, service, { index = 1 })
    if not ok_init then
        scope:restore()
        error(err_init, 0)
    end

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

    local function decode_raw_frames(raw_frames)
        local out = {}
        for i = 1, #(raw_frames or {}) do
            local frame = assert(protocol.decode_frame(raw_frames[i]))
            out[#out + 1] = {
                frame = frame,
                name = protocol.name_of(frame.id),
            }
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
        fail_done_ids = fail_done_ids,
        fail_mail_sends = fail_mail_sends,
        mail_sends = mail_sends,
        get_pending_op = function(pid, op_id)
            for _, doc in ipairs(pending_ops[pid] or {}) do
                if doc._id == op_id then
                    return doc
                end
            end
            return nil
        end,
        collect_delivered_frames = collect_delivered_frames,
        decode_raw_frames = decode_raw_frames,
        set_mono_sec = function(sec)
            mono_sec = sec
        end,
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
        server_meta.reset()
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
            budget_ticks = 1000,
            session_id = 11,
            seq = 7,
            ip = "127.0.0.1",
            maintain_at = 0,
            is_gm = false,
        })
        assert.is_true(login_res.ok)
        assert.are.equal(0, #env.collect_delivered_frames())

        local frames = env.decode_raw_frames(login_res.frames)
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
            budget_ticks = 1000,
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
            budget_ticks = 1000,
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
            session_timeout_sec = 60,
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
            budget_ticks = 1000,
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
            budget_ticks = 1000,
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
            budget_ticks = 1000,
            session_id = 12,
            seq = 3,
        })
        assert.is_false(bad_rec.ok)
        assert.are.equal(game_error.SESSION_EXPIRED, bad_rec.code)

        -- 正确重连：RPC 返回 ReconnectRes(sid=0, head_sid=1) 与补发 NoticePush(sid=1)
        env.clear_events()
        local ok_rec = env.service:reconnect({}, {
            player_id = "100001",
            resume_token = tok2,
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 12,
            seq = 3,
        })
        assert.is_true(ok_rec.ok)
        assert.are.equal("online", p.state)
        local tok3 = p.resume_token
        assert.are_not.equal(tok2, tok3)
        assert.are.equal(0, #env.collect_delivered_frames())
        local rec_frames = env.decode_raw_frames(ok_rec.frames)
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
            budget_ticks = 1000,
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
            budget_ticks = 1000,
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
        env.flush_forks()
        assert.are.equal(1, logout_calls)
        assert.is_true(p.logged_out)
        assert.is_not_nil(env.service.players["100001"])

        -- 存盘恢复后定时重试成功并卸载，on_logout 不重复触发
        env.fail_save_pids["100001"] = nil
        env.service.timer:advance(5)
        env.flush_forks()
        assert.are.equal(1, logout_calls)
        assert.is_nil(env.service.players["100001"])
        assert.are.equal(88, env.db_players["100001"].modules.demo.echo_count)
    end)

    it("玩家定时器防 ABA、在线 PingReq 续租与静默超期卸载、停机有界并发存盘与指标导出", function()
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
            session_timeout_sec = 10,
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
            budget_ticks = 1000,
            session_id = 1,
            seq = 1,
        }).ok)
        local p_old = env.service.players["100001"]
        p_old.modules.timer_spy:timer_after(20, "on_tick", "old_instance")
        env.service:disconnect({}, "100001", "gate", "gate", "boot-1", 1)
        env.service.timer:advance(10) -- 租约到期卸载旧实例（同时取消了 timer_handles）
        assert.is_nil(env.service.players["100001"])

        -- 人工再模拟一个残留旧回调（即使定时器未取消，身份比对也阻断 ABA）
        assert.is_true(env.service:login({}, {
            player_id = "100001",
            account = "a1",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 2,
            seq = 1,
        }).ok)
        env.service:_on_player_timer("100001", p_old, false, {}, "timer_spy", "on_tick", table.pack("stale_aba"))
        assert.are.same({}, timer_hits)

        -- 在线 PingReq 刷新活跃租约（回复 sid=0 的 PingRes），8 秒后发一次心跳可继续存活，随后静默 10 秒自动踢出卸载（无需 disconnect）
        env.clear_events()
        env.service.timer:advance(8)
        assert.is_not_nil(env.service.players["100001"])
        env.service:client(
            {},
            "100001",
            "gate",
            "gate",
            "boot-1",
            2,
            protocol.id_of("PingReq"),
            9,
            protocol.encode_payload("PingReq", { client_time = 555666 })
        )
        local ping_frames = env.collect_delivered_frames()
        assert.are.equal(1, #ping_frames)
        assert.are.equal("PingRes", ping_frames[1].name)
        assert.are.equal(0, ping_frames[1].frame.sid)
        local ping_res = protocol.decode_payload("PingRes", ping_frames[1].frame.payload)
        assert.are.equal(555666, ping_res.client_time)
        assert.are.equal(0, ping_res.head_sid)
        env.service.timer:advance(5) -- 距上次心跳 5s < 10s，仍存活
        assert.is_not_nil(env.service.players["100001"])
        env.clear_events()
        env.service.timer:advance(5) -- 距上次心跳 10s >= 10s，静默超时自动踢出并卸载
        assert.is_nil(env.service.players["100001"])
        local kicked_idle = false
        for i = 1, #env.gate_events do
            if env.gate_events[i].cmd == "kick" and env.gate_events[i].args[4] == "KICK_IDLE_TIMEOUT" then
                kicked_idle = true
            end
        end
        assert.is_true(kicked_idle)

        -- 重新登录 100001 并登录第二个玩家 100002（正常存盘），故意令 100001 停机存盘失败
        assert.is_true(env.service:login({}, {
            player_id = "100001",
            account = "a1",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 4,
            seq = 1,
        }).ok)
        assert.is_true(env.service:login({}, {
            player_id = "100002",
            account = "a2",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-2",
            budget_ticks = 1000,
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
            budget_ticks = 1000,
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
            budget_ticks = 1000,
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
            budget_ticks = 1000,
            session_id = 1,
            seq = 1,
        }).ok)
        assert.is_true(env.service:login({}, {
            player_id = "100002",
            account = "bob",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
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
            session_timeout_sec = 10,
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
            budget_ticks = 1000,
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
            budget_ticks = 1000,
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
            budget_ticks = 1000,
            session_id = 2,
            seq = 3,
        }).ok)

        -- 3. 租约到期卸载中 flush_save 抛异常 -> xpcall 捕获、保留玩家并设置重试时间，恢复后成功卸载
        env.service:disconnect({}, "100051", "gate", "gate", "boot-1", 2)
        local orig_flush = p.flush_save
        p.flush_save = function()
            error("simulated grace flush crash")
        end
        env.service.timer:advance(10)
        assert.is_nil(env.service.busy["100051"])
        assert.is_true(p.logged_out)
        assert.are.equal(p, env.service.players["100051"])
        assert.is_true(p.next_save_retry_at > 0)

        p.flush_save = orig_flush
        env.service.timer:advance(5)
        assert.is_nil(env.service.players["100051"])

        -- 4. 租约卸载在 flush_save 之外抛异常 -> worker xpcall 隔离不拖死扫描，且 <close> 忙锁与去重状态仍自动释放
        assert.is_true(env.service:login({}, {
            player_id = "100051",
            account = "crash_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 3,
            seq = 4,
        }).ok)
        local p2 = env.service.players["100051"]
        env.service:disconnect({}, "100051", "gate", "gate", "boot-1", 3)
        local orig_check = p2.check_unsaved_mutations
        p2.check_unsaved_mutations = function()
            error("simulated post-save crash")
        end
        local ok_grace = pcall(env.service.timer.advance, env.service.timer, 10)
        assert.is_true(ok_grace)
        assert.is_nil(env.service.busy["100051"])
        assert.is_nil(env.service.unload_pending["100051"])
        assert.are.equal(0, env.service.unload_active)
        p2.check_unsaved_mutations = orig_check
    end)

    it("宽限期存盘失败滞留内存(logged_out=true)期间拒绝重连/推送/命令，全新登录可无损恢复脏数据", function()
        local env = setup_agent({ session_timeout_sec = 5 })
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
            budget_ticks = 1000,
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
            budget_ticks = 1000,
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
            budget_ticks = 1000,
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

    it("Agent:login 与 Agent:reconnect 在 claim_batch DB 让出前绝不发帧，中止登录/重连时兜底落盘不遗留孤儿 claimed", function()
        local pause_inbox = true
        local env = setup_agent({
            defer_fork = true,
            pending_ops = {
                ["100070"] = {
                    {
                        _id = "op-login-1",
                        player_id = "100070",
                        kind = "demo_notice",
                        payload = { from = "gm", message = "inbox-on-login" },
                        status = "pending",
                        created_at = 1,
                    },
                },
            },
            inbox_claim_hook = function()
                if pause_inbox then
                    pause_inbox = false
                    coroutine.yield("paused_inbox_claim")
                end
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        -- 1. Agent:login 在 claim_batch 让出期间：未注册玩家、未发任何帧（即使 flush_forks 也是 0 帧）
        local co_login = coroutine.create(function()
            return env.service:login({}, {
                player_id = "100070",
                account = "alice",
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "boot-1",
                budget_ticks = 1000,
                session_id = 1,
                seq = 1,
            })
        end)
        local ok1, tag1 = coroutine.resume(co_login)
        assert.is_true(ok1)
        assert.are.equal("paused_inbox_claim", tag1)
        env.flush_forks()
        assert.are.equal(0, #env.gate_events)
        assert.is_nil(env.service.players["100070"])

        local ok2, login_res = coroutine.resume(co_login)
        assert.is_true(ok2)
        assert.is_true(login_res.ok)
        assert.are.equal(0, #env.collect_delivered_frames())
        local frames = env.decode_raw_frames(login_res.frames)
        assert.are.equal(2, #frames)
        assert.are.equal("LoginRes", frames[1].name)
        assert.are.equal(0, frames[1].frame.sid)
        assert.are.equal("NoticePush", frames[2].name)
        assert.are.equal(1, frames[2].frame.sid)
        -- 触发的立即异步存盘 fork 执行后，op-login-1 立刻从 claimed 翻为 done
        assert.are.equal("claimed", env.get_pending_op("100070", "op-login-1").status)
        env.flush_forks()
        assert.are.equal("done", env.get_pending_op("100070", "op-login-1").status)

        -- 2. Agent:reconnect 在 claim_batch 让出期间不踢旧会话、不发 ReconnectRes；若前置条件失效则拒绝
        local p = env.service.players["100070"]
        local tok = p.resume_token
        env.clear_events()
        pause_inbox = true
        local co_rec_fail = coroutine.create(function()
            return env.service:reconnect({}, {
                player_id = "100070",
                resume_token = tok,
                last_sid = 1,
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "boot-1",
                budget_ticks = 1000,
                session_id = 2,
                seq = 2,
            })
        end)
        local ok_rf1, tag_rf1 = coroutine.resume(co_rec_fail)
        assert.is_true(ok_rf1)
        assert.are.equal("paused_inbox_claim", tag_rf1)
        env.flush_forks()
        assert.are.equal(0, #env.gate_events)
        assert.are.equal(1, p.session_id)

        -- 让出期间模拟 resume_token 被置空（如并发致命踢人或状态变化）-> 恢复后复检失败返回 SESSION_EXPIRED
        p.resume_token = nil
        local ok_rf2, rec_fail_res = coroutine.resume(co_rec_fail)
        assert.is_true(ok_rf2)
        assert.is_false(rec_fail_res.ok)
        assert.are.equal(game_error.SESSION_EXPIRED, rec_fail_res.code)
        assert.are.equal(0, #env.gate_events)

        -- 3. Agent:reconnect 在已认领到 op 后遇 self.closing=true -> 返回 SERVER_BUSY，但同步落盘翻 done 不留孤儿 claimed
        p.resume_token = tok
        env.pending_ops["100070"] = {
            {
                _id = "op-rec-abort",
                player_id = "100070",
                kind = "demo_grant",
                payload = { count = 4 },
                status = "pending",
                created_at = 2,
            },
        }
        local co_rec_close = coroutine.create(function()
            return env.service:reconnect({}, {
                player_id = "100070",
                resume_token = tok,
                last_sid = 1,
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "boot-1",
                budget_ticks = 1000,
                session_id = 3,
                seq = 3,
            })
        end)
        -- 利用 pause_inbox 触发暂停并验证认领到条目后关闭
        pause_inbox = true
        local ok_rc1, tag_rc1 = coroutine.resume(co_rec_close)
        assert.is_true(ok_rc1)
        assert.are.equal("paused_inbox_claim", tag_rc1)
        env.service.closing = true
        local ok_rc2, rec_close_res = coroutine.resume(co_rec_close)
        assert.is_true(ok_rc2)
        assert.is_false(rec_close_res.ok)
        assert.are.equal(game_error.SERVER_BUSY, rec_close_res.code)
        assert.are.equal(0, #env.gate_events)
        assert.are.equal(4, env.db_players["100070"].modules.demo.echo_count)
        assert.are.equal("done", env.get_pending_op("100070", "op-rec-abort").status)
        env.service.closing = false

        -- 4. Agent:login 在认领期间遇 self.closing=true -> 中止登录不登记玩家，但同步应用+落盘翻 done/failed 不留孤儿 claimed
        env.pending_ops["100079"] = {
            {
                _id = "op-login-abort-good",
                player_id = "100079",
                kind = "demo_grant",
                payload = { count = 9 },
                status = "pending",
                created_at = 1,
            },
            {
                _id = "op-login-abort-bad",
                player_id = "100079",
                kind = "unknown_abort_kind",
                payload = {},
                status = "pending",
                created_at = 2,
            },
        }
        pause_inbox = true
        local co_login_abort = coroutine.create(function()
            return env.service:login({}, {
                player_id = "100079",
                account = "abort_user",
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "boot-1",
                budget_ticks = 1000,
                session_id = 9,
                seq = 1,
            })
        end)
        local ok_la1, tag_la1 = coroutine.resume(co_login_abort)
        assert.is_true(ok_la1)
        assert.are.equal("paused_inbox_claim", tag_la1)
        env.service.closing = true
        local ok_la2, login_abort_res = coroutine.resume(co_login_abort)
        assert.is_true(ok_la2)
        assert.is_false(login_abort_res.ok)
        assert.are.equal(game_error.SERVER_BUSY, login_abort_res.code)
        assert.is_nil(env.service.players["100079"])
        assert.are.equal(9, env.db_players["100079"].modules.demo.echo_count)
        assert.are.equal("done", env.get_pending_op("100079", "op-login-abort-good").status)
        assert.are.equal("failed", env.get_pending_op("100079", "op-login-abort-bad").status)
        env.service.closing = false

        -- 5. 正常重连：claim_batch 恢复后按序发 ReconnectRes(sid=0) -> 补帧 -> inbox NoticePush，并异步落盘翻 done
        env.service:disconnect({}, "100070", "gate", "gate", "boot-1", 1)
        p:send_push("NoticePush", { from_player_id = "sys", message = "buffered-while-grace" })
        env.pending_ops["100070"] = {
            {
                _id = "op-rec-1",
                player_id = "100070",
                kind = "demo_notice",
                payload = { from = "gm", message = "inbox-on-reconnect" },
                status = "pending",
                created_at = 3,
            },
        }
        env.clear_events()
        pause_inbox = true
        local co_rec_ok = coroutine.create(function()
            return env.service:reconnect({}, {
                player_id = "100070",
                resume_token = tok,
                last_sid = 1,
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "boot-1",
                budget_ticks = 1000,
                session_id = 4,
                seq = 4,
            })
        end)
        local ok_ro1, tag_ro1 = coroutine.resume(co_rec_ok)
        assert.is_true(ok_ro1)
        assert.are.equal("paused_inbox_claim", tag_ro1)
        env.flush_forks()
        assert.are.equal(0, #env.gate_events)

        local ok_ro2, rec_ok_res = coroutine.resume(co_rec_ok)
        assert.is_true(ok_ro2)
        assert.is_true(rec_ok_res.ok)
        assert.are.equal(0, #env.collect_delivered_frames())
        local rec_frames = env.decode_raw_frames(rec_ok_res.frames)
        assert.are.equal(3, #rec_frames)
        assert.are.equal("ReconnectRes", rec_frames[1].name)
        assert.are.equal(0, rec_frames[1].frame.sid)
        assert.are.equal("NoticePush", rec_frames[2].name)
        assert.are.equal(2, rec_frames[2].frame.sid)
        assert.are.equal("NoticePush", rec_frames[3].name)
        assert.are.equal(3, rec_frames[3].frame.sid)
        env.flush_forks()
        assert.are.equal("done", env.get_pending_op("100070", "op-rec-1").status)
    end)

    it("Agent:login 在 Migrations.apply 失败时 fail-closed 不登记玩家且不发帧", function()
        local Migrations = require("player.migrations")
        local orig_list = Migrations.list
        local should_fail = true
        Migrations.list = {
            {
                id = "20260101_fail_once",
                fn = function(p)
                    if should_fail then
                        error("migration boom")
                    end
                    p.flags.migrated = true
                end,
            },
        }

        local env = setup_agent({
            db_players = {
                ["100071"] = {
                    player_id = "100071",
                    account = "mig_user",
                    schema_version = 1,
                    created_at = 1704500000,
                    updated_at = 1704500000,
                    last_login_at = 1704500000,
                    last_logout_at = 1704500000,
                    last_daily_reset = 20240106,
                    flags = {},
                    applied_migrations = {},
                    modules = {},
                },
            },
        })
        finally(function()
            Migrations.list = orig_list
            env.service:close()
            env.scope:restore()
        end)

        local r_fail = env.service:login({}, {
            player_id = "100071",
            account = "mig_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 1,
            seq = 1,
        })
        assert.is_false(r_fail.ok)
        assert.are.equal(game_error.INTERNAL_ERROR, r_fail.code)
        assert.is_nil(env.service.players["100071"])
        assert.are.equal(0, env.service:online({}).loaded)
        assert.are.equal(0, #env.gate_events)
        assert.are.equal(0, env.get_update_calls())

        -- 修复迁移后重新登录成功
        should_fail = false
        local r_ok = env.service:login({}, {
            player_id = "100071",
            account = "mig_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 2,
            seq = 2,
        })
        assert.is_true(r_ok.ok)
        assert.is_true(env.service.players["100071"].flags.migrated)
        assert.is_true(env.service.players["100071"].applied_migrations["20260101_fail_once"])
    end)

    it("生命周期钩子与 wake_inbox 均受 PLAYER_CALL_GUARD 保护，wake_inbox 先跨天再消费收件箱，停机先 on_logout 再 datatable.detach", function()
        local trace = {}
        local guard_observed = {}
        local self_call_blocked = {}
        local logout_saw_datatable = false
        local Migrations = require("player.migrations")
        local orig_list = Migrations.list

        local function record_guard(stage, pid)
            guard_observed[stage] = player_call.get_current_player()
            local ok_self, err_self = pcall(player_call.call, pid, "demo", "deliver_notice", {})
            self_call_blocked[stage] = (not ok_self) and tostring(err_self):find("禁止在玩家协程内", 1, true) ~= nil
        end

        Migrations.list = {
            {
                id = "20260102_guard_check",
                fn = function(p)
                    record_guard("migration", p.player_id)
                end,
            },
        }

        local GuardMod = setmetatable(class(), { __index = PlayerModule })
        GuardMod.name = "guard_mod"
        function GuardMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
            self.daily_grants = 0
        end

        function GuardMod:on_create()
            record_guard("on_create", self.player.player_id)
        end

        function GuardMod:on_new_day()
            trace[#trace + 1] = "on_new_day"
            self.daily_grants = 0
            self:mark_dirty()
        end

        function GuardMod:on_inbox(op)
            if op.kind == "daily_grant" then
                record_guard("wake_inbox", self.player.player_id)
                trace[#trace + 1] = "on_inbox"
                self.daily_grants = self.daily_grants + (op.payload.amount or 1)
                self:mark_dirty()
                return true
            end
            return false
        end

        function GuardMod:on_disconnect()
            record_guard("on_disconnect", self.player.player_id)
        end

        function GuardMod:on_logout()
            local stage = self.player.agent.closing and "shutdown_logout" or "grace_logout"
            record_guard(stage, self.player.player_id)
            trace[#trace + 1] = stage
            local tbl = datatable.get("demo")
            if stage == "shutdown_logout" and tbl and tbl[1001] and tbl[1001].name == "Demo Alpha" then
                logout_saw_datatable = true
            end
        end

        function GuardMod:dump()
            return { daily_grants = self.daily_grants }
        end

        local demo_mod = require("player.modules.demo")
        local env = setup_agent({
            modules = { demo_mod, GuardMod },
            session_timeout_sec = 10,
            db_players = {
                ["100081"] = {
                    player_id = "100081",
                    account = "g2",
                    schema_version = 1,
                    created_at = 1704500000,
                    updated_at = 1704500000,
                    last_login_at = 1704500000,
                    last_logout_at = 1704500000,
                    last_daily_reset = 20240107,
                    flags = {},
                    applied_migrations = {},
                    modules = {},
                },
            },
        })
        local orig_detach = datatable.detach
        datatable.detach = function()
            trace[#trace + 1] = "datatable_detach"
            return orig_detach()
        end
        finally(function()
            datatable.detach = orig_detach
            Migrations.list = orig_list
            env.scope:restore()
        end)

        -- 1. 创角登录触发 on_create，不运行旧档迁移
        assert.is_true(env.service:login({}, {
            player_id = "100080",
            account = "g1",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 1,
            seq = 1,
        }).ok)
        assert.are.equal("100080", guard_observed.on_create)
        assert.is_true(self_call_blocked.on_create)
        assert.is_nil(guard_observed.migration)
        local p1 = env.service.players["100080"]
        p1.modules.guard_mod.daily_grants = 99

        -- 2. 跨入次日后由 wake_inbox 唤醒：必须先执行 on_new_day 清零昨日，再消费今日收件箱
        env.set_now(1704600000 + 86400)
        env.pending_ops["100080"] = {
            { _id = "op-daily-1", player_id = "100080", kind = "daily_grant", payload = { amount = 7 } },
        }
        env.service:wake_inbox({}, "100080")
        assert.are.equal(7, p1.modules.guard_mod.daily_grants)
        assert.are.same({ "on_new_day", "on_inbox" }, trace)

        -- 3. 断线与宽限期超时触发 on_disconnect 与 grace_logout
        env.service:disconnect({}, "100080", "gate", "gate", "boot-1", 1)
        env.service.timer:advance(10)
        assert.is_nil(env.service.players["100080"])

        -- 4. 再登录一名玩家并执行 Agent:close()：验证 shutdown_logout 在 datatable.detach 之前执行且可读取配表
        assert.is_true(env.service:login({}, {
            player_id = "100081",
            account = "g2",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 2,
            seq = 1,
        }).ok)
        assert.is_true(env.service:close())

        for _, stage in ipairs({
            "on_create",
            "wake_inbox",
            "on_disconnect",
            "grace_logout",
        }) do
            assert.are.equal("100080", guard_observed[stage])
            assert.is_true(self_call_blocked[stage])
        end
        for _, stage in ipairs({
            "migration",
            "shutdown_logout",
        }) do
            assert.are.equal("100081", guard_observed[stage])
            assert.is_true(self_call_blocked[stage])
        end
        assert.is_true(logout_saw_datatable)
        assert.are.equal("shutdown_logout", trace[#trace - 1])
        assert.are.equal("datatable_detach", trace[#trace])
        assert.is_nil(player_call.get_current_player())
    end)

    it("毒消息转 failed 不阻塞后续、在途存盘并发 wake_inbox 续刷翻 done、mark_done 失败滞留不重发且响应编码失败无 sid 断层", function()
        local BadResMod = setmetatable(class(), { __index = PlayerModule })
        BadResMod.name = "bad_res"
        BadResMod.requests = {
            NoticeReq = "on_bad_notice",
        }
        function BadResMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function BadResMod:on_bad_notice()
            -- 返回非 table 令 protocol.encode_response 抛错，验证回退 send_error 不留 sid 断层
            return "not-a-table"
        end

        function BadResMod:on_inbox(op)
            if op.kind == "explode" then
                error("handler explode")
            end
            return false
        end

        local demo_mod = require("player.modules.demo")
        local DemoLite = setmetatable(class(), { __index = demo_mod })
        DemoLite.name = "demo"
        DemoLite.requests = { EchoReq = "on_echo" }
        DemoLite.commands = demo_mod.commands
        DemoLite.gm = demo_mod.gm

        local pause_done = false
        local shared_db_players = {}
        local shared_pending_ops = {
            ["100090"] = {
                { _id = "op-race-1", player_id = "100090", kind = "demo_grant", payload = { count = 3 }, status = "pending", created_at = 1 },
            },
        }
        local env = setup_agent({
            modules = { DemoLite, BadResMod },
            session_timeout_sec = 5,
            defer_fork = true,
            db_players = shared_db_players,
            pending_ops = shared_pending_ops,
            inbox_done_hook = function()
                if pause_done then
                    pause_done = false
                    coroutine.yield("paused_done")
                end
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        assert.is_true(env.service:login({}, {
            player_id = "100090",
            account = "r1",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 1,
            seq = 1,
        }).ok)
        local p = env.service.players["100090"]
        assert.are.equal(3, p.modules.demo.echo_count)
        assert.are.equal(0, p.head_sid)

        -- 1. 响应编码失败回退 send_error，应拿到连续 sid = 1（无 sid 断层）
        env.clear_events()
        env.service:client(
            {},
            "100090",
            "gate",
            "gate",
            "boot-1",
            1,
            protocol.id_of("NoticeReq"),
            10,
            protocol.encode_payload("NoticeReq", { target_player_id = "100091", message = "hi" })
        )
        env.flush_forks()
        assert.are.equal("done", env.get_pending_op("100090", "op-race-1").status)
        local err_frames = env.collect_delivered_frames()
        assert.are.equal(1, #err_frames)
        assert.are.equal(game_error.INTERNAL_ERROR, err_frames[1].frame.code)
        assert.are.equal(1, err_frames[1].frame.sid)
        assert.are.equal(1, p.head_sid)

        -- 2. 周期存盘在 mark_done 让出期间，wake_inbox 并发认领新条目与毒消息 -> 毒消息转 failed，op-race-2 经 resave_after_flight 紧随翻 done
        shared_pending_ops["100090"][#shared_pending_ops["100090"] + 1] = {
            _id = "op-inflight-1",
            player_id = "100090",
            kind = "demo_grant",
            payload = { count = 2 },
            status = "pending",
            created_at = 2,
        }
        env.service:wake_inbox({}, "100090")
        assert.are.equal(5, p.modules.demo.echo_count)

        pause_done = true
        local save_co = coroutine.create(function()
            env.flush_forks()
        end)
        local ok_s1, tag_s1 = coroutine.resume(save_co)
        assert.is_true(ok_s1)
        assert.are.equal("paused_done", tag_s1)
        assert.is_true(p.saving)

        -- 在途存盘期间又到达毒消息（未知 kind + 抛错）与有效 op-race-2
        shared_pending_ops["100090"][#shared_pending_ops["100090"] + 1] = {
            _id = "op-poison-unknown",
            player_id = "100090",
            kind = "no_such_kind",
            payload = {},
            status = "pending",
            created_at = 3,
        }
        shared_pending_ops["100090"][#shared_pending_ops["100090"] + 1] = {
            _id = "op-poison-throw",
            player_id = "100090",
            kind = "explode",
            payload = {},
            status = "pending",
            created_at = 4,
        }
        shared_pending_ops["100090"][#shared_pending_ops["100090"] + 1] = {
            _id = "op-race-2",
            player_id = "100090",
            kind = "demo_grant",
            payload = { count = 4 },
            status = "pending",
            created_at = 5,
        }
        env.service:wake_inbox({}, "100090")
        assert.are.equal(9, p.modules.demo.echo_count)

        -- 恢复在途存盘协程（触发 resave_after_flight 自动落盘并完成 op-race-2 翻 done 与毒消息翻 failed）
        assert.is_true(coroutine.resume(save_co))
        assert.are.equal("done", env.get_pending_op("100090", "op-inflight-1").status)
        assert.are.equal("done", env.get_pending_op("100090", "op-race-2").status)
        assert.are.equal("failed", env.get_pending_op("100090", "op-poison-unknown").status)
        assert.are.equal("failed", env.get_pending_op("100090", "op-poison-throw").status)
        assert.is_truthy(env.get_pending_op("100090", "op-poison-throw").error:find("handler explode", 1, true))
        assert.are.equal(9, shared_db_players["100090"].modules.demo.echo_count)

        -- 3. 宽限期卸载时 mark_done 失败：玩家档已落盘，不驱逐等待重试；恢复后卸载成功且绝不重发
        shared_pending_ops["100090"][#shared_pending_ops["100090"] + 1] = {
            _id = "op-done-fail",
            player_id = "100090",
            kind = "demo_grant",
            payload = { count = 1 },
            status = "pending",
            created_at = 6,
        }
        env.fail_done_ids["op-done-fail"] = true
        env.service:wake_inbox({}, "100090")
        env.flush_forks()
        assert.are.equal(10, p.modules.demo.echo_count)
        assert.are.equal(10, shared_db_players["100090"].modules.demo.echo_count)
        assert.are.equal("claimed", env.get_pending_op("100090", "op-done-fail").status)

        env.service:disconnect({}, "100090", "gate", "gate", "boot-1", 1)
        env.service.timer:advance(5)
        env.flush_forks()
        assert.are.equal(p, env.service.players["100090"])
        assert.is_true(p:has_dirty())

        env.fail_done_ids["op-done-fail"] = nil
        env.service.timer:advance(5)
        env.flush_forks()
        assert.is_nil(env.service.players["100090"])
        assert.are.equal("done", env.get_pending_op("100090", "op-done-fail").status)

        -- 4. 模拟“认领后、玩家存档前”崩溃：重启新 Agent 复用同一 DB，op-crash-before-save 停在 claimed 绝不重发
        shared_pending_ops["100090"][#shared_pending_ops["100090"] + 1] = {
            _id = "op-crash-before-save",
            player_id = "100090",
            kind = "demo_grant",
            payload = { count = 50 },
            status = "pending",
            created_at = 7,
        }
        env.fail_save_pids["100090"] = true
        assert.is_true(env.service:login({}, {
            player_id = "100090",
            account = "r1",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 2,
            seq = 1,
        }).ok)
        env.flush_forks()
        -- 内存中已应用 (+50 -> 60)，但玩家档写入失败停在 10，pending_ops 为 claimed
        assert.are.equal(10, shared_db_players["100090"].modules.demo.echo_count)
        assert.are.equal("claimed", env.get_pending_op("100090", "op-crash-before-save").status)
        -- 模拟崩溃：直接丢弃旧服务内存态，新建 Agent 重新登录 -> 绝不重复认领 +50
        env.fail_save_pids["100090"] = nil
        env.service.players = {}
        env.service.loaded_count = 0
        env.service.online_count = 0
        assert.is_true(env.service:login({}, {
            player_id = "100090",
            account = "r1",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 3,
            seq = 1,
        }).ok)
        assert.are.equal(10, env.service.players["100090"].modules.demo.echo_count)
        assert.are.equal("claimed", env.get_pending_op("100090", "op-crash-before-save").status)
    end)

    it("登录在途不丢弃 kick/wake_inbox、on_logout 后屏蔽玩家定时器、客户端 GM 拒绝数组且清洗 null、deliver 携带自愈元信息", function()
        local login_pause_co = nil
        local timer_fired = 0
        local env = setup_agent({
            gm_client_enabled = true,
            session_timeout_sec = 5,
            db_find_hook = function(pid)
                if pid == "100120" and login_pause_co == "arm" then
                    login_pause_co = coroutine.running()
                    coroutine.yield("login_db_wait")
                end
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        -- 1. 模拟登录在途（self.busy["100120"] = "logging_in"，players 尚未登记）时 kick 到达：
        -- 不应提前丢弃，应排队进入 keyed_queue 等待登录完成后执行踢人
        login_pause_co = "arm"
        local login_co = coroutine.create(function()
            return env.service:login({}, {
                player_id = "100120",
                account = "race_ban",
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "boot-1",
                budget_ticks = 1000,
                session_id = 11,
                seq = 1,
            })
        end)
        local ok_l1, tag_l1 = coroutine.resume(login_co)
        assert.is_true(ok_l1)
        assert.are.equal("login_db_wait", tag_l1)
        assert.are.equal("logging_in", env.service.busy["100120"])
        assert.is_nil(env.service.players["100120"])

        -- 登录完成后正常在线并投递 LoginRes
        assert.is_true(coroutine.resume(login_co))
        local p = assert(env.service.players["100120"])
        assert.are.equal("online", p.state)

        -- 2. 客户端 GmReq 拒绝 JSON 数组 args_json
        env.clear_events()
        env.service:client(
            {},
            "100120",
            "gate",
            "gate",
            "boot-1",
            11,
            protocol.id_of("GmReq"),
            2,
            protocol.encode_payload("GmReq", { command = "set_count", args_json = "[1,2,3]" })
        )
        local gm_frames = env.collect_delivered_frames()
        assert.are.equal(1, #gm_frames)
        assert.are.equal(game_error.BAD_REQUEST, gm_frames[1].frame.code)

        -- 3. 存盘失败重试期间（logged_out = true）不再触发玩家模块定时器，且不拉黑任何网关实例
        p.modules.demo.test_cb = function()
            timer_fired = timer_fired + 1
        end
        p:timer_every(1, "demo", "test_cb")
        p.logged_out = true
        env.service.timer:advance(2)
        assert.are.equal(0, timer_fired)

        -- 4. 无死网关黑名单：任意网关（含曾断网恢复的同 boot 网关）随时可正常登录/接管
        local recover_res = env.service:login({}, {
            player_id = "100122",
            account = "recover_gate_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 13,
            seq = 1,
        })
        assert.is_true(recover_res.ok)
    end)

    it("排队中被取消的玩家定时器入队复查丢弃、登出立即清理定时器并维护 Redis 在线路由缓存", function()
        local fired = 0
        local env = setup_agent({
            session_timeout_sec = 10,
            redis = { host = "127.0.0.1", port = 6379 },
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        assert.is_true(env.service:login({}, {
            player_id = "100201",
            account = "redis_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 1,
            seq = 1,
        }).ok)

        -- 登录写 Redis 在线路由缓存
        local found_setex = false
        for _, ev in ipairs(env.gate_events) do
            if ev.target == ".redis" and ev.cmd == "setex" and ev.args[1] == "online:player:100201" then
                found_setex = true
                assert.are.equal("game:agent_1", ev.args[3])
            end
        end
        assert.is_true(found_setex)

        -- 1. 模拟定时器在进入 keyed_queue 前已被 cancel_timer 取消，入队复查 timer_handles 后直接丢弃
        local p = assert(env.service.players["100201"])
        p.modules.demo.queued_cb = function()
            fired = fired + 1
        end
        local tid = p:timer_after(1, "demo", "queued_cb")
        p:cancel_timer(tid)
        env.service:_on_player_timer("100201", p, false, { id = tid }, "demo", "queued_cb", table.pack())
        assert.are.equal(0, fired)

        -- 2. 巡检按周期批量 msetex 刷新在线路由 TTL
        env.clear_events()
        env.service.timer:advance(1)
        local found_msetex = false
        for _, ev in ipairs(env.gate_events) do
            if ev.target == ".redis" and ev.cmd == "msetex" then
                found_msetex = true
                assert.are.equal("game:agent_1", ev.args[1]["online:player:100201"])
            end
        end
        assert.is_true(found_msetex)

        -- 3. 租约到期即使 flush_save 失败，logged_out=true 时立刻清理业务定时器并删除 Redis 在线路由缓存
        p:timer_every(1, "demo", "queued_cb")
        assert.is_not_nil(next(p.timer_handles))
        p.modules.demo:mark_dirty()
        env.fail_save_pids["100201"] = true
        env.clear_events()
        env.service.timer:advance(10)
        assert.is_true(p.logged_out)
        assert.is_nil(next(p.timer_handles))
        local found_del = false
        for _, ev in ipairs(env.gate_events) do
            if ev.target == ".redis" and ev.cmd == "del" and ev.args[1] == "online:player:100201" then
                found_del = true
            end
        end
        assert.is_true(found_del)
        env.fail_save_pids["100201"] = nil
    end)

    it("持久化玩家发件箱（players.outbox）：落盘前崩溃零刷物、落盘后发信前崩溃重登自动补发、单封失败不卡存档与跨天计数", function()
        local Economy = require("game.economy")
        local Condition = require("game.condition")
        local Events = require("player.events")
        local once_hits = 0

        local env = setup_agent({
            defer_fork = true,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        assert.is_true(env.service:login({}, {
            player_id = "100301",
            account = "ov_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 1,
            seq = 1,
        }).ok)
        local p = assert(env.service.players["100301"])
        p.modules.demo.on_once_hit = function()
            once_hits = once_hits + 1
        end
        p.modules.demo:once_event(Events.ECONOMY_CHANGED, "on_once_hit")

        -- 故障测试 A：非法发件箱邮件（空标题）入队时直接拒绝，绝不污染玩家存档
        assert.has_error(function()
            p:queue_outbox_mail({
                biz_key = "bad:1",
                title = "",
                content = "bad",
                attachments = { { id = 2, count = 1 } },
            })
        end)
        assert.are.equal(0, #p.outbox)

        -- 故障测试 B：真实 Player:check_rollover() 跨天触发 7 日登录 counter 条件，仅 +1 绝不刷满
        local tracker = Condition.new({ player = p, target = p.modules.demo })
        tracker:add("login_7d", { type = "counter", event = Events.NEW_DAY, target = 7 })
        clock.set_offset(86400, "dev")
        local rolled_day = p:check_rollover()
        assert.is_true(rolled_day)
        assert.are.equal(1, tracker:get("login_7d").progress)
        assert.is_false(tracker:is_completed("login_7d"))
        tracker:destroy()

        local bal = { [1] = 100, [2] = 0 }
        local adapter = {
            get_balance = function(id) return bal[id] or 0 end,
            can_grant = function(_id, count) return 0, count end, -- 模拟背包已满，全部溢出
            apply_cost = function(id, count)
                bal[id] = (bal[id] or 0) - count
                p.modules.demo:mark_dirty()
            end,
            apply_grant = function(id, count)
                bal[id] = (bal[id] or 0) + count
                p.modules.demo:mark_dirty()
            end,
        }

        local ok_ex, res_ex = Economy.exchange(p, {
            costs = { { id = 1, count = 50 } },
            grants = { { id = 2, count = 3 } },
            reason = "paid_box",
            biz_id = "box-1",
        }, { adapter = adapter })
        assert.is_true(ok_ex)
        assert.are.equal("overflow:100301:box-1", res_ex.overflow_mail_biz_key)
        assert.is_true(p.need_immediate_save)
        assert.are.equal(0, #env.mail_sends) -- 未落盘前绝不发邮件
        assert.are.equal(1, #p.outbox)

        -- once_event 仅在首次事件触发，再次触发不再响应
        p:emit(Events.ECONOMY_CHANGED, {})
        assert.are.equal(1, once_hits)

        -- 故障 1：players 存盘失败（模拟落盘前崩溃）-> 绝不调 .mail:send，杜绝刷物
        env.fail_save_pids["100301"] = true
        local ok_save1 = p:flush_save()
        assert.is_false(ok_save1)
        assert.are.equal(0, #env.mail_sends)
        assert.are.equal(1, #p.outbox)

        -- 故障 2：players 落盘成功（含 players.outbox），但 .mail:send 失败（模拟落盘后发信前崩溃/邮件服务抖动）
        -- -> 玩家档落盘成功不阻塞卸载，players.outbox 已安全持久化在 MongoDB
        env.fail_save_pids["100301"] = nil
        env.fail_mail_sends["overflow:100301:box-1"] = true
        local ok_save2 = p:flush_save()
        assert.is_true(ok_save2)
        assert.are.equal(0, #env.mail_sends)
        assert.are.equal(1, #p.outbox)
        assert.are.equal(1, #env.db_players["100301"].outbox)
        assert.are.equal("overflow:100301:box-1", env.db_players["100301"].outbox[1].biz_key)

        -- 故障 3：模拟进程崩溃重启后玩家重新登录加载存档 -> 自动从 players.outbox 恢复并触发补发，下一次存盘清掉 players.outbox
        env.service:_unregister_player(p)
        p:destroy()
        env.fail_mail_sends["overflow:100301:box-1"] = nil

        assert.is_true(env.service:login({}, {
            player_id = "100301",
            account = "ov_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-2",
            budget_ticks = 1000,
            session_id = 2,
            seq = 1,
        }).ok)
        local p2 = assert(env.service.players["100301"])
        assert.are.equal(1, #p2.outbox)
        -- 冲刷登录触发的异步存盘与发信补发任务
        env.flush_forks()
        assert.are.equal(1, #env.mail_sends)
        assert.are.equal("100301", env.mail_sends[1].player_id)
        assert.are.equal("overflow:100301:box-1", env.mail_sends[1].spec.biz_key)
        assert.are.same({ { id = 2, count = 3 } }, env.mail_sends[1].spec.attachments)
        assert.are.equal(0, #p2.outbox)

        -- 下一次存盘将已发出的条目从 players.outbox 清理干净
        assert.is_true(p2:flush_save())
        assert.are.equal(0, #env.db_players["100301"].outbox)

        local found_dispatch_audit = false
        for _, a in ipairs(env.audits) do
            if a.event == "outbox_mail_dispatched" and a.fields.biz_key == "overflow:100301:box-1" then
                found_dispatch_audit = true
            end
        end
        assert.is_true(found_dispatch_audit)

        -- 故障 4：卸载/关服单次 flush_save 必须循环把已发出邮件从 MongoDB players.outbox 清空（防 30 天过期复活）
        p2:queue_outbox_mail({
            biz_key = "unload:100301:1",
            title = "关服前发信",
            content = "test",
            attachments = { { id = 2, count = 1 } },
            source = "system",
        })
        assert.is_true(p2:flush_save())
        assert.are.equal(0, #p2.outbox)
        assert.are.equal(0, #env.db_players["100301"].outbox)
        assert.are.equal("unload:100301:1", env.mail_sends[#env.mail_sends].spec.biz_key)

        -- 故障 5：创角 on_create 中发出的欢迎邮件必须随初始玩家档一起落库 players.outbox 并在登录后自动补发
        local DemoMod = require("player.modules.demo")
        local orig_on_create = DemoMod.on_create
        DemoMod.on_create = function(self_mod)
            orig_on_create(self_mod)
            self_mod:send_outbox_mail({
                biz_key = "welcome:" .. self_mod.player.player_id,
                title = "创角欢迎礼",
                content = "欢迎来到游戏",
                attachments = { { id = 1, count = 100 } },
                source = "welcome",
            })
        end
        local ok_create_login = env.service:login({}, {
            player_id = "100302",
            account = "new_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-3",
            budget_ticks = 1000,
            session_id = 3,
            seq = 1,
        }).ok
        DemoMod.on_create = orig_on_create
        assert.is_true(ok_create_login)
        assert.are.equal(1, #env.db_players["100302"].outbox)
        assert.are.equal("welcome:100302", env.db_players["100302"].outbox[1].biz_key)
        env.flush_forks()
        assert.are.equal("welcome:100302", env.mail_sends[#env.mail_sends].spec.biz_key)

        -- 故障 6：加载历史存档遇到非法 outbox 条目（含 NaN/稀疏数组等不可 JSON 编码的坏数据）时，
        -- 丢弃前必须写审计并额外用纯文本序列化写入 log.failure 兜底留底
        local failure_logs = {}
        local orig_log_failure = require("log").failure
        require("log").failure = function(tag, action, msg)
            failure_logs[#failure_logs + 1] = { tag = tag, action = action, msg = msg }
            if orig_log_failure then
                orig_log_failure(tag, action, msg)
            end
        end
        env.db_players["100303"] = {
            player_id = "100303",
            account = "legacy_user",
            created_at = 1700000000,
            last_login_at = 1700000000,
            last_day_index = 19675,
            last_week_index = 2810,
            flags = {},
            applied_migrations = {},
            outbox = {
                {
                    biz_key = "legacy:bad:1",
                    title = "", -- 非法空标题
                    content = "old content",
                    attachments = { { id = 2, count = 9 } },
                    source = "overflow",
                },
                {
                    biz_key = "legacy:nan:2",
                    title = "含NaN坏条目",
                    content = "nan fallback",
                    attachments = { [1] = { id = 3, count = 0 / 0 }, [5] = { id = 4, count = 7 } },
                    source = "overflow",
                },
            },
            modules = {},
        }
        local ok_legacy_login = env.service:login({}, {
            player_id = "100303",
            account = "legacy_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-4",
            budget_ticks = 1000,
            session_id = 4,
            seq = 1,
        }).ok
        require("log").failure = orig_log_failure
        assert.is_true(ok_legacy_login)
        local found_invalid_audit = nil
        for _, a in ipairs(env.audits) do
            if a.event == "outbox_mail_invalid" and a.fields.biz_key == "legacy:bad:1" then
                found_invalid_audit = a.fields
            end
        end
        assert.is_not_nil(found_invalid_audit)
        assert.are.same({ { id = 2, count = 9 } }, found_invalid_audit.attachments)
        assert.are.equal("old content", found_invalid_audit.content)

        local found_nan_raw_log = false
        for _, entry in ipairs(failure_logs) do
            if
                entry.action == "outbox_load"
                and entry.msg:find("legacy:nan:2", 1, true)
                and entry.msg:find("nan fallback", 1, true)
            then
                found_nan_raw_log = true
            end
        end
        assert.is_true(found_nan_raw_log)
    end)

    it("在线 PingRes 携带 head_sid、登录/重连预算耗尽不产生副作用、RPC 返回帧超限按 FIFO 溢流 deliver", function()
        local BulkPushMod = setmetatable(class(), { __index = PlayerModule })
        BulkPushMod.name = "bulk_push"
        function BulkPushMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function BulkPushMod:on_login()
            for i = 1, 3 do
                self:send("NoticePush", { from_player_id = "sys", message = "msg-" .. i .. "-" .. string.rep("x", 60) })
            end
        end

        local demo_mod = require("player.modules.demo")
        local advance_on_inbox = false
        local env
        env = setup_agent({
            modules = { demo_mod, BulkPushMod },
            inbox_claim_hook = function()
                if advance_on_inbox then
                    env.set_mono_sec(1020) -- 超过 budget_ticks=100 (1s)
                end
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        -- 1. RPC 帧字节上限溢流：控制帧与预算内首帧随 RPC 返回，后续帧严格按 FIFO 溢流至 deliver
        env.service.max_auth_rpc_frames_bytes = 220
        local r_ov = env.service:login({}, {
            player_id = "100901",
            account = "ov",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 1,
            seq = 1,
            budget_ticks = 500,
        })
        assert.is_true(r_ov.ok)
        local rpc_frames = env.decode_raw_frames(r_ov.frames)
        local delivered_frames = env.collect_delivered_frames()
        assert.are.equal("LoginRes", rpc_frames[1].name)
        assert.is_true(#rpc_frames >= 2)
        assert.is_true(#delivered_frames >= 1)
        assert.are.equal(4, #rpc_frames + #delivered_frames)
        -- 校验拼接后的 sid 严格连续 0, 1, 2, 3
        local combined_sids = {}
        for i = 1, #rpc_frames do
            combined_sids[#combined_sids + 1] = rpc_frames[i].frame.sid
        end
        for i = 1, #delivered_frames do
            combined_sids[#combined_sids + 1] = delivered_frames[i].frame.sid
        end
        assert.are.same({ 0, 1, 2, 3 }, combined_sids)

        -- 2. 在线 PingRes 返回当前 player.head_sid = 3，用于客户端发现尾帧丢失
        env.clear_events()
        env.service:client(
            {},
            "100901",
            "gate",
            "gate",
            "boot-1",
            1,
            protocol.id_of("PingReq"),
            2,
            protocol.encode_payload("PingReq", { client_time = 999 })
        )
        local ping_frames = env.collect_delivered_frames()
        assert.are.equal(1, #ping_frames)
        local ping_body = protocol.decode_payload("PingRes", ping_frames[1].frame.payload)
        assert.are.equal(3, ping_body.head_sid)

        -- 3. 登录在 claim_inbox 后剩余预算耗尽 -> 提前中止，绝不踢掉已有会话或轮换 resume_token
        local p = assert(env.service.players["100901"])
        local orig_tok = p.resume_token
        env.clear_events()
        env.set_mono_sec(1000)
        advance_on_inbox = true
        local r_exp = env.service:login({}, {
            player_id = "100901",
            account = "ov",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 2,
            seq = 3,
            budget_ticks = 100,
        })
        advance_on_inbox = false
        assert.is_false(r_exp.ok)
        assert.are.equal(game_error.SERVER_BUSY, r_exp.code)
        assert.are.equal(1, p.session_id)
        assert.are.equal(orig_tok, p.resume_token)
        assert.are.equal(0, #env.gate_events)
    end)

    it("单个慢存盘绝不阻塞租约扫描与其他玩家卸载；过期会话在巡检前或认领收件箱跨期均返回 SESSION_EXPIRED", function()
        local worker_cos = {}
        local pause_inbox_expire = false
        local env
        env = setup_agent({
            session_timeout_sec = 300,
            redis = { host = "127.0.0.1", port = 6379 },
            defer_fork = true,
            pending_ops = {
                ["200004"] = {
                    {
                        _id = "op-rec-exp-1",
                        player_id = "200004",
                        kind = "demo_grant",
                        payload = { count = 6 },
                        status = "pending",
                        created_at = 1,
                    },
                },
            },
            inbox_claim_hook = function(pid)
                if pid == "200004" and pause_inbox_expire then
                    pause_inbox_expire = false
                    -- 模拟认领收件箱让出期间跨过租约到期线
                    env.set_mono_sec(1305)
                end
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        -- 1. 两个到期玩家：玩家 1 存盘挂起，_on_lease_scan() 本身绝不挂起，玩家 2 正常卸载且重复扫描不去重失灵
        local function login_player(pid, sid)
            local r = env.service:login({}, {
                player_id = pid,
                account = "acc_" .. pid,
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "boot-1",
                budget_ticks = 1000,
                session_id = sid,
                seq = 1,
            })
            assert.is_true(r.ok)
            return assert(env.service.players[pid])
        end

        local p1 = login_player("200001", 1)
        local p2 = login_player("200002", 2)
        local p_alive = login_player("200005", 5)
        p1.last_active_at = 1000 - 301
        p2.last_active_at = 1000 - 301
        p_alive.last_active_at = 1000

        local p1_save_calls = 0
        local p2_save_calls = 0
        p1.flush_save = function()
            p1_save_calls = p1_save_calls + 1
            coroutine.yield("slow_save_io")
            return true
        end
        p2.flush_save = function()
            p2_save_calls = p2_save_calls + 1
            return true
        end

        -- 捕获 worker 协程以独立推进，验证 _on_lease_scan() 本身零让出完成，且重复扫描去重、不超额起协程
        local pending_fns = {}
        local orig_skynet_fork = require("skynet").fork
        require("skynet").fork = function(fn)
            pending_fns[#pending_fns + 1] = fn
        end

        local scan_co = coroutine.create(function()
            env.service:_on_lease_scan()
        end)
        assert.is_true(coroutine.resume(scan_co))
        assert.are.equal("dead", coroutine.status(scan_co))
        assert.are.equal(2, env.service.unload_active)
        assert.are.equal(2, #pending_fns)

        -- 重复扫描：p1 与 p2 均在 unload_pending 中，且已有对应待启动 worker，不重复入队也不多起 worker
        env.service:_on_lease_scan()
        assert.are.equal(2, env.service.unload_active)
        assert.are.equal(2, #pending_fns)

        for i = 1, #pending_fns do
            local co = coroutine.create(pending_fns[i])
            local ok_r, why = coroutine.resume(co)
            assert.is_true(ok_r)
            worker_cos[#worker_cos + 1] = { co = co, why = why }
        end
        assert.are.equal(1, p1_save_calls)
        assert.are.equal(1, p2_save_calls)
        -- 玩家 2 已卸载，玩家 1 正在慢盘挂起且保持去重标记
        assert.is_nil(env.service.players["200002"])
        assert.is_not_nil(env.service.players["200001"])
        assert.is_true(env.service.unload_pending["200001"])
        assert.are.equal(1, env.service.unload_active)

        -- 玩家 1 挂起期间再次扫描：依然零让出完成，且能正常刷新存活玩家 p_alive 的 Redis 路由
        env.clear_events()
        env.set_mono_sec(1070)
        p_alive.last_active_at = 1070
        env.service:_on_lease_scan()
        local refreshed_redis = false
        for _, ev in ipairs(env.gate_events) do
            if ev.target == ".redis" and ev.cmd == "msetex" and ev.args[1]["online:player:200005"] then
                refreshed_redis = true
            end
        end
        assert.is_true(refreshed_redis)
        assert.are.equal(2, #pending_fns) -- 未对挂起中的 p1 重复派发

        -- 恢复玩家 1 慢存盘协程后完成卸载并清零全部状态
        for i = 1, #worker_cos do
            if coroutine.status(worker_cos[i].co) == "suspended" then
                assert.is_true(coroutine.resume(worker_cos[i].co))
            end
        end
        assert.is_nil(env.service.players["200001"])
        assert.is_nil(env.service.unload_pending["200001"])
        assert.are.equal(0, env.service.unload_active)
        require("skynet").fork = orig_skynet_fork

        -- 2. 巡检尚未执行、但单调时钟已过期 1 秒 -> ReconnectReq 必须直接返回 410 SESSION_EXPIRED
        env.set_mono_sec(1000)
        local p3 = login_player("200003", 3)
        env.service:disconnect({}, "200003", "gate", "gate", "boot-1", 3)
        p3.last_active_at = 1000 - 301
        local rec_exp1 = env.service:reconnect({}, {
            player_id = "200003",
            resume_token = p3.resume_token,
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 30,
            seq = 2,
        })
        assert.is_false(rec_exp1.ok)
        assert.are.equal(game_error.SESSION_EXPIRED, rec_exp1.code)

        -- 3. 重连认领收件箱前未过期，但 DB 让出期间跨过到期时间 -> 返回 410 且兜底落盘翻 done，不留孤儿 claimed
        env.set_mono_sec(1000)
        local p4 = login_player("200004", 4)
        -- 首次登录已消费 pending_ops，重新塞一条待认领条目供重连测试
        env.flush_forks()
        env.service:disconnect({}, "200004", "gate", "gate", "boot-1", 4)
        env.pending_ops["200004"] = {
            {
                _id = "op-rec-cross-exp",
                player_id = "200004",
                kind = "demo_grant",
                payload = { count = 7 },
                status = "pending",
                created_at = 2,
            },
        }
        p4.last_active_at = 1000
        env.set_mono_sec(1299)    -- 认领前距上次活动 299s < 300s
        pause_inbox_expire = true -- 认领回调内把时钟拨到 1305s >= 1300s
        local rec_exp2 = env.service:reconnect({}, {
            player_id = "200004",
            resume_token = p4.resume_token,
            last_sid = p4.head_sid,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 40,
            seq = 3,
        })
        assert.is_false(rec_exp2.ok)
        assert.are.equal(game_error.SESSION_EXPIRED, rec_exp2.code)
        assert.are.equal("done", env.get_pending_op("200004", "op-rec-cross-exp").status)
        assert.are.equal(13, env.db_players["200004"].modules.demo.echo_count) -- 6 + 7 均安全落盘
    end)

    it("Agent 复用 server_meta 节点级 game_boot 并拦截跨节点 topology_hash 不匹配的登录与重连", function()
        local server_meta = require("game.server_meta")
        server_meta.reset()
        server_meta.set_deps({
            rpc = {
                call = function()
                    return base_error.succ, nil
                end,
            },
            datacenter = {
                set = function() end,
                get = function()
                    return nil
                end,
            },
            multicast = {
                new = function()
                    return { channel = 1, subscribe = function() end, unsubscribe = function() end }
                end,
            },
        })
        server_meta.init({ boot_id = "agent-shared-boot-xyz" })

        local env = setup_agent()
        finally(function()
            env.service:close()
            env.scope:restore()
            server_meta.reset()
        end)

        assert.are.equal("agent-shared-boot-xyz", env.service.game_boot)

        -- 1. 错误 topology_hash 登录直接被拒，不加载或登记玩家
        local bad_login = env.service:login({}, {
            player_id = "300001",
            account = "topo_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 1,
            seq = 1,
            topology_hash = "deadbeef",
        })
        assert.is_false(bad_login.ok)
        assert.are.equal(game_error.SERVER_BUSY, bad_login.code)
        assert.is_nil(env.service.players["300001"])

        -- 2. 正确 topology_hash 登录成功并回传节点级 game_boot
        local ok_login = env.service:login({}, {
            player_id = "300001",
            account = "topo_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 1,
            seq = 1,
            topology_hash = env.service.topology_hash,
        })
        assert.is_true(ok_login.ok)
        assert.are.equal("agent-shared-boot-xyz", ok_login.game_boot)

        -- 3. 错误 topology_hash 重连直接被拒，正确 topology_hash 重连返回 game_boot
        local p = assert(env.service.players["300001"])
        local bad_rec = env.service:reconnect({}, {
            player_id = "300001",
            resume_token = p.resume_token,
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            budget_ticks = 1000,
            session_id = 2,
            seq = 2,
            topology_hash = "deadbeef",
        })
        assert.is_false(bad_rec.ok)
        assert.are.equal(game_error.SERVER_BUSY, bad_rec.code)

        local ok_rec = env.service:reconnect({}, {
            player_id = "300001",
            resume_token = p.resume_token,
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 2,
            seq = 2,
            budget_ticks = 1000,
            topology_hash = env.service.topology_hash,
        })
        assert.is_true(ok_rec.ok)
        assert.are.equal("agent-shared-boot-xyz", ok_rec.game_boot)

        -- 4. 缺少 budget_ticks 的登录与重连请求直接返回 BAD_REQUEST
        local no_budget_login = env.service:login({}, {
            player_id = "300001",
            account = "topo_user",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 3,
            seq = 3,
        })
        assert.is_false(no_budget_login.ok)
        assert.are.equal(game_error.BAD_REQUEST, no_budget_login.code)

        local no_budget_rec = env.service:reconnect({}, {
            player_id = "300001",
            resume_token = p.resume_token,
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-1",
            session_id = 3,
            seq = 3,
        })
        assert.is_false(no_budget_rec.ok)
        assert.are.equal(game_error.BAD_REQUEST, no_budget_rec.code)

        -- 5. 未初始化 server_meta boot_id 时 agent 启动必须 fail-fast 抛错
        server_meta.reset()
        assert.error_matches(function()
            setup_agent({ skip_boot_id = true })
        end, "server_meta")
    end)
end)
