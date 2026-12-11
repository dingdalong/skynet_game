local base_error = require("base_error")
local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local auth = require("game.auth")
local clock = require("game.clock")
local route = require("game.route")
local Scope = require("testkit.modules")

local AUTH_SECRET = "login-spec-hmac-secret"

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
        if id ~= nil then
            self.entries[id] = nil
        end
        return true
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
            if self.entries[e.id] == e then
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
local function setup_login(opts)
    opts = opts or {}
    local now_sec = opts.now_sec or 1700000000
    local monotonic_ticks = 1000
    local accounts = opts.accounts or {}
    local next_pid_num = 100000
    local online_total = opts.online_total or 0
    local agent_calls = {}
    local sends = {}
    local audits = {}
    local reconnected_nodes = {}
    local invalidated_nodes = {}
    local kicks = {}
    local broadcasts = {}
    local db_find_hook = opts.db_find_hook
    local agent_login_hook = opts.agent_login_hook

    local cfg = {
        runtime = { env = "dev" },
        node = { name = "game" },
        topology = { game_nodes = { "game" }, agents_per_game = 2 },
        auth = { mode = "hmac", secret = AUTH_SECRET, token_ttl_sec = 300 },
        game = {
            max_online = opts.max_online or 100,
            login_rate_capacity = opts.rate_capacity or 50,
            login_rate_per_sec = opts.rate_per_sec or 50,
            gate_timeout_sec = opts.gate_timeout_sec or 25,
            min_client_version = opts.min_client_version or "",
        },
    }

    local FakeTimer = make_fake_timer_class()

    local scope = Scope.new({
        skynet = {
            time = function()
                return now_sec
            end,
            now = function()
                return monotonic_ticks
            end,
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
        ["helper.protobuf"] = {
            load = protobuf.load,
            encode = protobuf.encode,
            decode = protobuf.decode,
            attach = function() end,
        },
        ["helper.timer"] = FakeTimer,
        ["game.datatable"] = {
            attach = function() end,
            detach = function() end,
        },
        ["game.audit"] = {
            emit = function(event, fields)
                audits[#audits + 1] = { event = event, fields = fields }
            end,
        },
        ["game.push"] = {
            kick = function(pid, reason, fatal, message)
                kicks[#kicks + 1] = { pid = pid, reason = reason, fatal = fatal, message = message }
            end,
            broadcast = function(msg_name, body)
                broadcasts[#broadcasts + 1] = { msg_name = msg_name, body = body }
            end,
        },
        ["network.nodes"] = {
            reconnect = function(node_name)
                reconnected_nodes[#reconnected_nodes + 1] = node_name
                return true
            end,
        },
        ["network.rpc"] = {
            remote = function(node, service)
                return { node = node, service = service }
            end,
            invalidate = function(node_name)
                invalidated_nodes[#invalidated_nodes + 1] = node_name
            end,
            select_call = function(targets, _timeout, cmd)
                assert.are.equal("online", cmd)
                local res = {}
                local first = true
                for key in pairs(targets) do
                    res[key] = {
                        code = base_error.succ,
                        value = {
                            online = first and online_total or 0,
                            loaded = first and online_total or 0,
                        },
                    }
                    first = false
                end
                return res
            end,
            call = function(target, cmd, ...)
                if target == ".database" and cmd == "find_one" then
                    local col, filter = ...
                    assert.are.equal("accounts", col)
                    if db_find_hook then
                        db_find_hook(filter)
                    end
                    if filter.account then
                        return base_error.succ, accounts[filter.account]
                    end
                    for _, acc in pairs(accounts) do
                        if acc.player_id == filter.player_id then
                            return base_error.succ, acc
                        end
                    end
                    return base_error.succ, nil
                end
                agent_calls[#agent_calls + 1] = { target = target, cmd = cmd, args = table.pack(...) }
                if cmd == "login" and agent_login_hook then
                    return agent_login_hook(target, ...)
                end
                if cmd == "login" or cmd == "reconnect" then
                    local req = ...
                    return base_error.succ, { ok = true, player_id = req.player_id }
                end
                if cmd == "player_gm" then
                    local pid, gm_cmd, args = ...
                    return base_error.succ, { ok = true, result = { pid = pid, cmd = gm_cmd, args = args } }
                end
                return base_error.succ, true
            end,
            call_no_timeout = function(target, cmd, col, arg1, arg2)
                assert.are.equal(".database", target)
                if cmd == "find_and_modify" and col == "counters" then
                    next_pid_num = next_pid_num + 100
                    return base_error.succ, { _id = arg1.query._id, next_id = next_pid_num - 100000 }
                end
                if cmd == "find_and_modify" and col == "accounts" then
                    local acc_name = arg1.query.account
                    if not accounts[acc_name] then
                        accounts[acc_name] = table.deep_copy(arg1.update["$setOnInsert"])
                    end
                    return base_error.succ, accounts[acc_name]
                end
                if cmd == "update_fields" and col == "accounts" then
                    local acc = accounts[arg1.account]
                    if not acc then
                        return base_error.succ, 0
                    end
                    for k, v in pairs(arg2) do
                        acc[k] = v
                    end
                    return base_error.succ, 1
                end
                return base_error.succ, 1
            end,
            send = function(target, cmd, ...)
                sends[#sends + 1] = { target = target, cmd = cmd, args = table.pack(...) }
                return base_error.succ
            end,
        },
        login = false,
    })

    local Login = require("login")
    local service = Login:new()
    service:init()

    return {
        scope = scope,
        service = service,
        cfg = cfg,
        accounts = accounts,
        agent_calls = agent_calls,
        sends = sends,
        audits = audits,
        reconnected_nodes = reconnected_nodes,
        invalidated_nodes = invalidated_nodes,
        kicks = kicks,
        broadcasts = broadcasts,
        set_now = function(ts)
            now_sec = ts
        end,
        set_monotonic_ticks = function(ticks)
            monotonic_ticks = ticks
        end,
        set_online = function(n)
            online_total = n
        end,
    }
end

describe("login service", function()
    before_each(function()
        assert.is_true(protobuf.load("../../proto"))
        protocol.attach()
        game_error.attach()
        clock.set_offset(0, "dev")
    end)

    after_each(function()
        clock.set_offset(0, "dev")
    end)

    it("完成首次登录原子建号、路由转发、审计日志与后续复登", function()
        local env = setup_login()
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        local token = auth.sign_hmac("alice", 1700000300, AUTH_SECRET)
        local res = env.service:login({}, {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "gboot-1",
            session_id = 1,
            seq = 1,
            token = token,
            ip = "10.0.0.1",
            client_version = "1.0.0",
        })

        assert.is_true(res.ok)
        assert.are.equal("100001", res.player_id)
        assert.are.equal("game", res.game_node)
        local expected_node, expected_agent = route.locate("100001", env.cfg.topology)
        assert.are.equal(expected_node, res.game_node)
        assert.are.equal(expected_agent, res.agent_service)
        assert.are.equal(1, #env.agent_calls)
        assert.are.equal("." .. expected_agent, env.agent_calls[1].target)
        assert.are.equal(1, #env.audits)
        assert.are.equal("login", env.audits[1].event)

        -- 已有账号二次登录复用原 player_id
        local res2 = env.service:login({}, {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "gboot-1",
            session_id = 2,
            seq = 2,
            token = token,
            ip = "10.0.0.2",
        })
        assert.is_true(res2.ok)
        assert.are.equal("100001", res2.player_id)
    end)

    it("校验限流、人数上限、令牌、版本号、维护模式与封禁", function()
        local env = setup_login({
            max_online = 10,
            rate_capacity = 20,
            rate_per_sec = 0,
            min_client_version = "1.2.0",
            accounts = {
                gm_user = { account = "gm_user", player_id = "100010", ban_until = 0, is_gm = true },
                banned_user = { account = "banned_user", player_id = "100011", ban_until = 1700009999, is_gm = false },
            },
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        local function req_for(account, ver, token_override)
            return {
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "gboot-1",
                session_id = 1,
                seq = 1,
                token = token_override or auth.sign_hmac(account, 1700000300, AUTH_SECRET),
                client_version = ver or "1.2.0",
            }
        end

        -- 非法令牌 -> UNAUTHORIZED
        local r_bad_tok = env.service:login({}, req_for("bob", "1.2.0", "invalid"))
        assert.is_false(r_bad_tok.ok)
        assert.are.equal(game_error.UNAUTHORIZED, r_bad_tok.code)

        -- 版本过低 -> VERSION_TOO_OLD
        local r_old_ver = env.service:login({}, req_for("bob", "1.1.9"))
        assert.is_false(r_old_ver.ok)
        assert.are.equal(game_error.VERSION_TOO_OLD, r_old_ver.code)

        -- 封禁账号 -> BANNED
        local r_ban = env.service:login({}, req_for("banned_user", "1.2.0"))
        assert.is_false(r_ban.ok)
        assert.are.equal(game_error.BANNED, r_ban.code)

        -- 维护模式拒绝普通玩家，允许白名单与 GM
        env.service:maintenance({}, true, { maintain_at = 1700005000, whitelist = { "vip" } })
        local r_maint = env.service:login({}, req_for("bob", "1.2.0"))
        assert.is_false(r_maint.ok)
        assert.are.equal(game_error.MAINTENANCE, r_maint.code)
        assert.are.equal(1700005000, r_maint.maintain_at)

        assert.is_true(env.service:login({}, req_for("vip", "1.2.0")).ok)
        assert.is_true(env.service:login({}, req_for("gm_user", "1.2.0")).ok)
        env.service:maintenance({}, false)

        -- 在线人数满 -> SERVER_BUSY
        env.set_online(10)
        local r_full = env.service:login({}, req_for("bob", "1.2.0"))
        assert.is_false(r_full.ok)
        assert.are.equal(game_error.SERVER_BUSY, r_full.code)
        env.set_online(0)

        -- 令牌桶耗尽 -> SERVER_BUSY
        env.service.login_bucket.available = 0
        local r_rate = env.service:login({}, req_for("bob", "1.2.0"))
        assert.is_false(r_rate.ok)
        assert.are.equal(game_error.SERVER_BUSY, r_rate.code)
    end)

    it("同账号并发登录通过 <close> 忙锁立即返回 BUSY，异常时自动释放", function()
        local yield_on_find = true
        local throw_after_resume = false
        local env = setup_login({
            db_find_hook = function()
                if yield_on_find then
                    coroutine.yield("db_yield")
                    if throw_after_resume then
                        error("simulated db boom")
                    end
                end
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        local req = {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "gboot-1",
            session_id = 1,
            seq = 1,
            token = auth.sign_hmac("alice", 1700000300, AUTH_SECRET),
        }

        local co1 = coroutine.create(function()
            return pcall(env.service.login, env.service, {}, req)
        end)
        local ok1, tag = coroutine.resume(co1)
        assert.is_true(ok1)
        assert.are.equal("db_yield", tag)
        assert.is_true(env.service.in_flight_accounts["alice"])

        -- 并发第二次登录立即返回 BUSY
        local r_busy = env.service:login({}, req)
        assert.is_false(r_busy.ok)
        assert.are.equal(game_error.BUSY, r_busy.code)

        -- 首次登录抛异常被 pcall/xpcall 捕获时 <close> 自动释放忙锁（与 Service:dispatch 一致）
        throw_after_resume = true
        local ok_resume, ok_login = coroutine.resume(co1)
        assert.is_true(ok_resume)
        assert.is_false(ok_login)
        assert.is_nil(env.service.in_flight_accounts["alice"])

        -- 后续登录可正常进行
        yield_on_find = false
        assert.is_true(env.service:login({}, req).ok)
    end)

    it("ping 感知网关重启与超时失联并广播 gate_lost，支持 reconnect/set_ban/gm_execute", function()
        local env = setup_login({
            gate_timeout_sec = 25,
            accounts = {
                alice = { account = "alice", player_id = "100001", ban_until = 0, is_gm = false },
            },
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        local topo_hash = route.topology_hash(env.cfg.topology)
        local p1 = env.service:ping({}, "gate", "gate", "boot-A", topo_hash)
        assert.are.equal("game", p1.game_node)
        assert.is_true(p1.topology_match)
        assert.are.equal(0, #env.reconnected_nodes)

        -- gate_boot 变更 -> nodes.reconnect + rpc.invalidate + 向所有本地 agent 发 gate_lost
        local p2 = env.service:ping({}, "gate", "gate", "boot-B", "wrong-hash")
        assert.is_false(p2.topology_match)
        assert.are.same({ "gate" }, env.reconnected_nodes)
        assert.are.same({ "gate" }, env.invalidated_nodes)
        assert.are.equal(2, #env.sends)
        assert.are.equal("gate_lost", env.sends[1].cmd)
        assert.are.equal("boot-A", env.sends[1].args[3])

        -- 网关心跳超时 -> _check_stale_gates 清理并广播 gate_lost
        env.set_monotonic_ticks(1000 + 3000) -- +30s > 25s
        env.service.timer:advance(5)
        assert.is_nil(next(env.service.gates))
        assert.are.equal(4, #env.sends)
        assert.are.equal("boot-B", env.sends[3].args[3])

        -- reconnect 路由转发
        local rec = env.service:reconnect({}, { player_id = "100001", resume_token = "tok", last_sid = 0 })
        assert.is_true(rec.ok)
        assert.are.equal("100001", rec.player_id)

        -- set_ban 更新数据库并踢下线
        local ban_res = env.service:set_ban({}, "alice", 1700009999)
        assert.is_true(ban_res.ok)
        assert.are.equal(1700009999, env.accounts.alice.ban_until)
        assert.are.equal(1, #env.kicks)
        assert.are.equal(game_error.KICK_BANNED, env.kicks[1].reason)

        -- gm_execute 内置命令 + 玩家 GM 转发 + 未知命令
        assert.is_true(env.service:gm_execute({}, "online", {}).ok)
        assert.is_true(env.service:gm_execute({}, "kick", { player_id = "100001" }).ok)
        assert.is_true(env.service:gm_execute({}, "broadcast", { title = "t", content = "hello" }).ok)
        assert.are.equal(1, #env.broadcasts)
        local p_gm = env.service:gm_execute({}, "set_count", { player_id = "100001", count = 5 })
        assert.is_true(p_gm.ok)
        local unk = env.service:gm_execute({}, "nope", {})
        assert.is_false(unk.ok)
        assert.are.equal("unknown_command", unk.error)

        local families = env.service:metrics(".login")
        assert.is_table(families)
        assert.is_true(#families >= 2)
    end)
end)
