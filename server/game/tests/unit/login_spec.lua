local base_error = require("base_error")
local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local auth = require("game.auth")
local clock = require("game.clock")
local server_meta = require("game.server_meta")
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
    local orders = opts.orders or {}
    local mail_sends = {}
    local next_pid_num = 100000
    local online_total = opts.online_total or 0
    local agent_calls = {}
    local sends = {}
    local audits = {}
    local reconnected_nodes = {}
    local invalidated_nodes = {}
    local kicks = {}
    local broadcasts = {}
    local select_calls = {}
    local main_calls = {}
    local inbox_enqueues = {}
    local inbox_stuck_calls = {}
    local reload_calls = {}
    local db_find_hook = opts.db_find_hook
    local db_upsert_hook = opts.db_upsert_hook
    local agent_login_hook = opts.agent_login_hook
    local agent_reconnect_hook = opts.agent_reconnect_hook
    local reload_hook = opts.reload_hook
    local inbox_hook = opts.inbox_hook
    local inbox_stuck_hook = opts.inbox_stuck_hook
    local player_gm_hook = opts.player_gm_hook
    local reconnect_hook = opts.reconnect_hook
    local redis_hook = opts.redis_hook
    local redis_locks = opts.redis_locks or {}
    local redis_calls = {}
    local warnings = {}
    local alerts = {}

    local cfg = {
        runtime = { env = opts.env or "dev" },
        node = { name = "game" },
        redis = opts.redis,
        calendar = { tz_offset_sec = 8 * 3600, reset_offset_sec = 0 },
        data = { dir = opts.data_dir or "../../data" },
        topology = { game_nodes = { "game" }, agents_per_game = 2 },
        auth = { mode = "hmac", secret = AUTH_SECRET, token_ttl_sec = 300 },
        game = {
            max_online = opts.max_online or 100,
            login_rate_capacity = opts.rate_capacity or 50,
            login_rate_per_sec = opts.rate_per_sec or 50,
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
            fork = function(fn)
                fn()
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
        log = {
            info = function() end,
            warn = function(tag, action, fmt, ...)
                warnings[#warnings + 1] = {
                    tag = tag,
                    action = action,
                    message = type(fmt) == "string" and string.format(fmt, ...) or tostring(fmt),
                }
            end,
            failure = function() end,
        },
        ["game.alert"] = {
            install = function() end,
            emit = function(tag, action, message, extra)
                alerts[#alerts + 1] = { tag = tag, action = action, message = message, extra = extra }
            end,
        },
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
            reload = function(dir, names)
                reload_calls[#reload_calls + 1] = { dir = dir, names = names }
                if reload_hook then
                    return reload_hook(dir, names)
                end
                return names or { "demo" }
            end,
        },
        ["game.inbox"] = {
            enqueue = function(pid, op)
                inbox_enqueues[#inbox_enqueues + 1] = { player_id = pid, op = op }
                if inbox_hook then
                    return inbox_hook(pid, op)
                end
                return { _id = op.id, player_id = pid, kind = op.kind, payload = op.payload, status = "pending" }, true
            end,
            list_stuck = function(list_opts)
                inbox_stuck_calls[#inbox_stuck_calls + 1] = list_opts
                if inbox_stuck_hook then
                    return inbox_stuck_hook(list_opts)
                end
                return {}
            end,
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
                if reconnect_hook then
                    reconnect_hook(node_name)
                end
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
            select_call = function(targets, _timeout, cmd, ...)
                select_calls[#select_calls + 1] = { targets = targets, cmd = cmd, args = table.pack(...) }
                local res = {}
                local first = true
                for key in pairs(targets) do
                    if cmd == "online" then
                        res[key] = {
                            code = base_error.succ,
                            value = {
                                online = first and online_total or 0,
                                loaded = first and online_total or 0,
                            },
                        }
                    elseif cmd == "kick_all" then
                        res[key] = {
                            code = base_error.succ,
                            value = { kicked = first and 2 or 1 },
                        }
                    elseif cmd == "set_clock_offset" then
                        local offset_sec, trigger = ...
                        res[key] = {
                            code = base_error.succ,
                            value = {
                                ok = true,
                                offset_sec = offset_sec,
                                rolled_day = (trigger ~= false and first) and 2 or 0,
                                rolled_week = 0,
                            },
                        }
                    else
                        res[key] = { code = base_error.succ, value = true }
                    end
                    first = false
                end
                return res
            end,
            call_timeout = function(target, timeout_ticks, cmd, ...)
                if target == ".redis" then
                    redis_calls[#redis_calls + 1] = { cmd = cmd, timeout_ticks = timeout_ticks, args = table.pack(...) }
                    if redis_hook then
                        return redis_hook(cmd, ...)
                    end
                    if cmd == "lock" then
                        local key, token = ...
                        if redis_locks[key] ~= nil then
                            return base_error.succ, false
                        end
                        redis_locks[key] = token
                        return base_error.succ, true
                    end
                    if cmd == "unlock" then
                        local key, token = ...
                        if redis_locks[key] == token then
                            redis_locks[key] = nil
                            return base_error.succ, true
                        end
                        return base_error.succ, false
                    end
                    return base_error.succ, true
                end
                if target == ".database" and cmd == "find_one" then
                    local col, filter = ...
                    if col == "orders" then
                        return base_error.succ, orders[filter._id] and table.deep_copy(orders[filter._id]) or nil
                    end
                    assert.are.equal("accounts", col)
                    if db_find_hook then
                        local hook_code, hook_val = db_find_hook(filter, timeout_ticks)
                        if hook_code ~= nil then
                            return hook_code, hook_val
                        end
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
                if target == ".database" and cmd == "find_and_modify" then
                    local col, arg1 = ...
                    if col == "accounts" then
                        if db_upsert_hook then
                            local hook_code, hook_val = db_upsert_hook(arg1, timeout_ticks)
                            if hook_code ~= nil then
                                return hook_code, hook_val
                            end
                        end
                        local acc_name = arg1.query.account
                        if not accounts[acc_name] then
                            accounts[acc_name] = table.deep_copy(arg1.update["$setOnInsert"])
                        end
                        return base_error.succ, accounts[acc_name]
                    end
                end
                if target == ".database" and cmd == "find" then
                    local col, filter = ...
                    if col == "orders" then
                        local function status_ok(actual, expected)
                            if type(expected) == "table" and type(expected["$in"]) == "table" then
                                for _, item in ipairs(expected["$in"]) do
                                    if actual == item then
                                        return true
                                    end
                                end
                                return false
                            end
                            return actual == expected
                        end
                        local rows = {}
                        for _, doc in pairs(orders) do
                            if
                                status_ok(doc.status, filter.status)
                                and (doc.claimed_at or 0) <= filter.claimed_at["$lte"]
                                and (filter.player_id == nil or doc.player_id == filter.player_id)
                            then
                                rows[#rows + 1] = table.deep_copy(doc)
                            end
                        end
                        return base_error.succ, rows
                    end
                end
                agent_calls[#agent_calls + 1] = {
                    target = target,
                    cmd = cmd,
                    timeout_ticks = timeout_ticks,
                    args = table.pack(...),
                }
                if cmd == "login" and agent_login_hook then
                    return agent_login_hook(target, ..., timeout_ticks)
                end
                if cmd == "reconnect" and agent_reconnect_hook then
                    return agent_reconnect_hook(target, ..., timeout_ticks)
                end
                if cmd == "login" then
                    local req = ...
                    local frame = protocol.encode_response("LoginRes", {
                        player_id = req.player_id,
                        resume_token = "rt-" .. req.player_id,
                        server_version = "0.1.0",
                        server_time = now_sec * 1000,
                        maintain_at = 0,
                    }, req.seq or 0, 0)
                    return base_error.succ, {
                        ok = true,
                        player_id = req.player_id,
                        game_boot = server_meta.get_boot_id() or "test-node-boot",
                        frames = { frame },
                    }
                end
                if cmd == "reconnect" then
                    local req = ...
                    local frame = protocol.encode_response("ReconnectRes", {
                        player_id = req.player_id,
                        resume_token = "rt-rec-" .. req.player_id,
                        server_time = now_sec * 1000,
                        head_sid = req.last_sid or 0,
                    }, req.seq or 0, 0)
                    return base_error.succ, {
                        ok = true,
                        player_id = req.player_id,
                        game_boot = server_meta.get_boot_id() or "test-node-boot",
                        frames = { frame },
                    }
                end
                return base_error.succ, true
            end,
            call = function(target, cmd, ...)
                if target == ".main" then
                    main_calls[#main_calls + 1] = { target = target, cmd = cmd, args = table.pack(...) }
                    if cmd == "set_log_level" then
                        local level = ...
                        return base_error.succ, { level = level, updated = 4, failed = 0 }
                    end
                    return base_error.succ, true
                end
                if target == ".database" and cmd == "find_one" then
                    local col, filter = ...
                    if col == "orders" then
                        return base_error.succ, orders[filter._id] and table.deep_copy(orders[filter._id]) or nil
                    end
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
                if target == ".database" and cmd == "find" then
                    local col, filter = ...
                    if col == "orders" then
                        local function status_ok(actual, expected)
                            if type(expected) == "table" and type(expected["$in"]) == "table" then
                                for _, item in ipairs(expected["$in"]) do
                                    if actual == item then
                                        return true
                                    end
                                end
                                return false
                            end
                            return actual == expected
                        end
                        local rows = {}
                        for _, doc in pairs(orders) do
                            if
                                status_ok(doc.status, filter.status)
                                and (doc.claimed_at or 0) <= filter.claimed_at["$lte"]
                                and (filter.player_id == nil or doc.player_id == filter.player_id)
                            then
                                rows[#rows + 1] = table.deep_copy(doc)
                            end
                        end
                        return base_error.succ, rows
                    end
                end
                agent_calls[#agent_calls + 1] = { target = target, cmd = cmd, args = table.pack(...) }
                if cmd == "login" and agent_login_hook then
                    return agent_login_hook(target, ...)
                end
                if cmd == "login" then
                    local req = ...
                    local frame = protocol.encode_response("LoginRes", {
                        player_id = req.player_id,
                        resume_token = "rt-" .. req.player_id,
                        server_version = "0.1.0",
                        server_time = now_sec * 1000,
                        maintain_at = 0,
                    }, req.seq or 0, 0)
                    return base_error.succ, { ok = true, player_id = req.player_id, frames = { frame } }
                end
                if cmd == "reconnect" then
                    local req = ...
                    local frame = protocol.encode_response("ReconnectRes", {
                        player_id = req.player_id,
                        resume_token = "rt-rec-" .. req.player_id,
                        server_time = now_sec * 1000,
                        head_sid = req.last_sid or 0,
                    }, req.seq or 0, 0)
                    return base_error.succ, { ok = true, player_id = req.player_id, frames = { frame } }
                end
                if cmd == "kick" then
                    return base_error.succ, true
                end
                if cmd == "player_gm" then
                    if player_gm_hook then
                        return player_gm_hook(target, ...)
                    end
                    local pid, gm_cmd, args = ...
                    return base_error.succ, { ok = true, result = { pid = pid, cmd = gm_cmd, args = args } }
                end
                return base_error.succ, true
            end,
            call_no_timeout = function(target, cmd, col, arg1, arg2)
                if target == ".mail" and cmd == "send" then
                    mail_sends[#mail_sends + 1] = { player_id = col, spec = table.deep_copy(arg1) }
                    return base_error.succ, { _id = "m-" .. #mail_sends }
                end
                assert.are.equal(".database", target)
                if cmd == "find_and_modify" and col == "orders" then
                    local function match_order_q(doc, q)
                        if not doc then
                            return false
                        end
                        if q._id ~= nil and doc._id ~= q._id then
                            return false
                        end
                        if q["$or"] ~= nil then
                            for _, br in ipairs(q["$or"]) do
                                if match_order_q(doc, br) then
                                    return true
                                end
                            end
                            return false
                        end
                        if q.status ~= nil then
                            if type(q.status) == "table" and type(q.status["$in"]) == "table" then
                                local ok_st = false
                                for _, item in ipairs(q.status["$in"]) do
                                    if doc.status == item then
                                        ok_st = true
                                        break
                                    end
                                end
                                if not ok_st then return false end
                            elseif doc.status ~= q.status then
                                return false
                            end
                        end
                        if q.claimed_at ~= nil and (doc.claimed_at or 0) > q.claimed_at["$lte"] then
                            return false
                        end
                        if q.reissue_started_at ~= nil and (doc.reissue_started_at or 0) > q.reissue_started_at["$lte"] then
                            return false
                        end
                        return true
                    end
                    local d = orders[arg1.query._id]
                    if match_order_q(d, arg1.query) and arg1.update and arg1.update["$set"] then
                        for k, v in pairs(arg1.update["$set"]) do
                            d[k] = v
                        end
                        return base_error.succ, table.deep_copy(d)
                    end
                    return base_error.succ, nil
                end
                if cmd == "update_fields" and col == "orders" then
                    local d = orders[arg1._id]
                    if d and d.status == arg1.status then
                        for k, v in pairs(arg2) do
                            d[k] = v
                        end
                        return base_error.succ, 1
                    end
                    return base_error.succ, 0
                end
                if cmd == "find_and_modify" and col == "counters" then
                    local inc = (arg1 and arg1.update and arg1.update["$inc"] and arg1.update["$inc"].next_id) or 100
                    next_pid_num = next_pid_num + inc
                    return base_error.succ, { _id = arg1.query._id, next_id = next_pid_num - 100000 }
                end
                if cmd == "store_fields" and col == "server_meta" then
                    return base_error.succ, 1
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

    if opts.skip_boot_id ~= true and server_meta.get_boot_id() == nil then
        server_meta._state.boot_id = opts.boot_id or "test-node-boot"
    end

    local Login = require("login")
    local service = Login:new()
    service.wall_time_fn = function()
        return now_sec
    end
    local ok_init, err_init = pcall(service.init, service)
    if not ok_init then
        scope:restore()
        error(err_init, 0)
    end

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
        select_calls = select_calls,
        main_calls = main_calls,
        inbox_enqueues = inbox_enqueues,
        inbox_stuck_calls = inbox_stuck_calls,
        reload_calls = reload_calls,
        redis_locks = redis_locks,
        redis_calls = redis_calls,
        warnings = warnings,
        alerts = alerts,
        orders = orders,
        mail_sends = mail_sends,
        set_now = function(ts)
            now_sec = ts
        end,
        set_monotonic_ticks = function(ticks)
            monotonic_ticks = ticks
        end,
        set_online = function(n)
            online_total = n
            service.cached_online_stats = nil
            service.cached_online_at = -1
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
        clock.reset()
        server_meta.reset()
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
            budget_ticks = 1000,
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
            budget_ticks = 1000,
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
                budget_ticks = 1000,
                token = token_override or auth.sign_hmac(account, 1700000300, AUTH_SECRET),
                client_version = ver or "1.2.0",
            }
        end

        -- 非法令牌 -> UNAUTHORIZED（不得触发集群 _query_online_stats 扇出）
        local sel_before_bad = #env.select_calls
        local r_bad_tok = env.service:login({}, req_for("bob", "1.2.0", "invalid"))
        assert.is_false(r_bad_tok.ok)
        assert.are.equal(game_error.UNAUTHORIZED, r_bad_tok.code)
        assert.are.equal(sel_before_bad, #env.select_calls)

        -- 版本过低或非法版本格式 -> VERSION_TOO_OLD（不得触发集群 _query_online_stats 扇出）
        for _, rejected_ver in ipairs({ "1.1.9", "1..2", "1.2.", "..1", "" }) do
            local r_old_ver = env.service:login({}, req_for("bob", rejected_ver))
            assert.is_false(r_old_ver.ok)
            assert.are.equal(game_error.VERSION_TOO_OLD, r_old_ver.code)
        end
        assert.are.equal(sel_before_bad, #env.select_calls)

        -- 同版本、带 v 前缀与合法预发布后缀放行
        assert.is_true(env.service:login({}, req_for("ver_eq", "1.2.0")).ok)
        assert.is_true(env.service:login({}, req_for("ver_v", "v1.2.0")).ok)
        assert.is_true(env.service:login({}, req_for("ver_rc", "1.2.0-rc1")).ok)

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
            budget_ticks = 1000,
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

    it("ping 感知网关重启并异步重连集群通道，支持 reconnect/set_ban/gm_execute", function()
        local env = setup_login({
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

        -- gate_boot 变更 -> nodes.reconnect + rpc.invalidate（不再广播 gate_lost）
        local p2 = env.service:ping({}, "gate", "gate", "boot-B", "wrong-hash")
        assert.is_false(p2.topology_match)
        assert.are.same({ "gate" }, env.reconnected_nodes)
        assert.are.same({ "gate" }, env.invalidated_nodes)
        assert.are.equal(0, #env.sends)

        -- reconnect 路由转发
        local rec = env.service:reconnect({}, {
            player_id = "100001",
            resume_token = "tok",
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "boot-B",
            session_id = 1,
            seq = 1,
            budget_ticks = 1000,
        })
        assert.is_true(rec.ok)
        assert.are.equal("100001", rec.player_id)

        -- set_ban 更新数据库并踢下线
        local ban_res = env.service:set_ban({}, "alice", 1700009999)
        assert.is_true(ban_res.ok)
        assert.are.equal(1700009999, env.accounts.alice.ban_until)
        assert.are.equal(1, #env.kicks)
        assert.are.equal(game_error.KICK_BANNED, env.kicks[1].reason)

        -- gm_execute 内置命令 + player_cmd 转发 + 未知命令
        assert.is_true(env.service:gm_execute({}, "online", {}).ok)
        assert.is_true(env.service:gm_execute({}, "kick", { player_id = "100001" }).ok)
        assert.is_true(env.service:gm_execute({}, "broadcast", { title = "t", content = "hello" }).ok)
        assert.are.equal(1, #env.broadcasts)
        local p_gm = env.service:gm_execute({}, "player_cmd", {
            player_id = "100001",
            command = "set_count",
            args = { count = 5 },
        })
        assert.is_true(p_gm.ok)
        assert.are.equal("set_count", p_gm.result.cmd)
        local unk = env.service:gm_execute({}, "nope", { player_id = "100001" })
        assert.is_false(unk.ok)
        assert.are.equal(game_error.NOT_FOUND, unk.code)
        assert.are.equal("unknown_command", unk.error)

        local families = env.service:metrics(".login")
        assert.is_table(families)
        local metric_names = {}
        for i = 1, #families do
            metric_names[families[i].name] = true
        end
        assert.is_true(metric_names.login_requests_total)
        assert.is_true(metric_names.login_online_stats_missing_agents)
    end)

    it("全量 12 条服级 GM 命令：参数校验、封禁/解封、维护通知、重载回滚、时钟偏移 prod 拦截、玩家命令白名单与收件箱运维", function()
        local reload_mode = "ok"
        local env = setup_login({
            online_total = 3,
            accounts = {
                alice = { account = "alice", player_id = "100001", ban_until = 0, is_gm = false },
                bob = { account = "bob", player_id = "100002", ban_until = 0, is_gm = false },
            },
            reload_hook = function(_dir, names)
                if reload_mode == "throw" then
                    error("datacheck failed: duplicate code")
                end
                if reload_mode == "nil_err" then
                    return nil, "invalid demo.lua"
                end
                if reload_mode == "cascaded" then
                    return { "item", "summary" }, nil, {
                        requested = { "item" },
                        checked_dependents = { "drop", "summary" },
                        cascaded = { "summary" },
                    }
                end
                return names or { "demo" }
            end,
            player_gm_hook = function(_target, pid, cmd, args)
                if cmd == "kick_all" then
                    return base_error.succ, { ok = false, code = game_error.NOT_FOUND, error = "unknown_command" }
                end
                return base_error.succ, { ok = true, result = { player_id = pid, command = cmd, args = args } }
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        -- 1. online
        local r_online = env.service:gm_execute({}, "online", {})
        assert.is_true(r_online.ok)
        assert.are.equal(3, r_online.result.online)
        assert.are.equal(3, r_online.result.loaded)
        assert.is_table(r_online.result.agents)

        -- 2. kick（合法与非法参数）
        local r_kick_bad = env.service:gm_execute({}, "kick", {})
        assert.is_false(r_kick_bad.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_kick_bad.code)
        local r_kick = env.service:gm_execute({}, "kick", { player_id = "100001", message = "bye" })
        assert.is_true(r_kick.ok)
        assert.are.same({ player_id = "100001", kicked = true }, r_kick.result)
        local last_agent = env.agent_calls[#env.agent_calls]
        assert.are.equal("kick", last_agent.cmd)
        assert.are.equal("100001", last_agent.args[1])
        assert.are.equal(game_error.KICK_ADMIN, last_agent.args[2])
        assert.is_true(last_agent.args[3])
        assert.are.equal("bye", last_agent.args[4])

        -- 3. kick_all
        local r_kick_all = env.service:gm_execute({}, "kick_all", { message = "maint" })
        assert.is_true(r_kick_all.ok)
        assert.are.equal(3, r_kick_all.result.kicked)
        local last_sel = env.select_calls[#env.select_calls]
        assert.are.equal("kick_all", last_sel.cmd)
        assert.are.equal(game_error.KICK_ADMIN, last_sel.args[1])
        assert.is_true(last_sel.args[2])

        -- 4. broadcast（空 content 拒绝）
        local r_bc_bad = env.service:gm_execute({}, "broadcast", { title = "t", content = "" })
        assert.is_false(r_bc_bad.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_bc_bad.code)
        local r_bc = env.service:gm_execute({}, "broadcast", { title = "Notice", content = "Server event!" })
        assert.is_true(r_bc.ok)
        assert.are.equal("SystemNoticePush", env.broadcasts[#env.broadcasts].msg_name)
        assert.are.same({ title = "Notice", content = "Server event!" }, env.broadcasts[#env.broadcasts].body)

        -- 5. ban（按 player_id 封禁立踢 + 按 account 解封不踢 + 错误校验）
        local r_ban_missing = env.service:gm_execute({}, "ban", { account = "bob" })
        assert.is_false(r_ban_missing.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_ban_missing.code)
        local r_ban_404 = env.service:gm_execute({}, "ban", { player_id = "999999", ban_until = 1700009999 })
        assert.is_false(r_ban_404.ok)
        assert.are.equal(game_error.NOT_FOUND, r_ban_404.code)

        local r_ban = env.service:gm_execute({}, "ban", {
            player_id = "100002",
            ban_until = 1700009999,
            message = "cheating",
        })
        assert.is_true(r_ban.ok)
        assert.are.same({ account = "bob", player_id = "100002", ban_until = 1700009999 }, r_ban.result)
        assert.are.equal(1700009999, env.accounts.bob.ban_until)
        assert.are.equal(1, #env.kicks)
        assert.are.equal("100002", env.kicks[1].pid)
        assert.are.equal(game_error.KICK_BANNED, env.kicks[1].reason)
        assert.is_true(env.kicks[1].fatal)
        assert.are.equal("cheating", env.kicks[1].message)

        -- 解封（ban_until = 0）不踢人
        local r_unban = env.service:gm_execute({}, "ban", { account = "bob", ban_until = 0 })
        assert.is_true(r_unban.ok)
        assert.are.equal(0, env.accounts.bob.ban_until)
        assert.are.equal(1, #env.kicks)

        -- 6. maintenance（启用 + 白名单 + notify 广播）
        local r_maint_bad = env.service:gm_execute({}, "maintenance", { enabled = "yes" })
        assert.is_false(r_maint_bad.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_maint_bad.code)
        local r_maint = env.service:gm_execute({}, "maintenance", {
            enabled = true,
            maintain_at = 1700005000,
            whitelist = { "alice" },
            notify = true,
            title = "Maintenance",
            content = "Starting soon",
        })
        assert.is_true(r_maint.ok)
        assert.is_true(r_maint.result.enabled)
        assert.are.equal(1700005000, r_maint.result.maintain_at)
        assert.is_true(r_maint.result.whitelist.alice)
        assert.are.equal(2, #env.broadcasts)
        assert.are.equal("Starting soon", env.broadcasts[2].body.content)

        -- 7. reload_data（成功 + 异常回滚 + nil,err 软失败 + 非法 names）
        local r_rel_ok = env.service:gm_execute({}, "reload_data", { names = { "demo" } })
        assert.is_true(r_rel_ok.ok)
        assert.are.same({ reloaded = { "demo" } }, r_rel_ok.result)

        reload_mode = "cascaded"
        local r_rel_cas = env.service:gm_execute({}, "reload_data", { names = { "item" } })
        assert.is_true(r_rel_cas.ok)
        assert.are.same({
            reloaded = { "item", "summary" },
            checked_dependents = { "drop", "summary" },
            cascaded = { "summary" },
        }, r_rel_cas.result)

        reload_mode = "throw"
        local r_rel_throw = env.service:gm_execute({}, "reload_data", {})
        assert.is_false(r_rel_throw.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_rel_throw.code)
        assert.is_truthy(r_rel_throw.error:find("duplicate code", 1, true))

        reload_mode = "nil_err"
        local r_rel_soft = env.service:gm_execute({}, "reload_data", { names = { "demo" } })
        assert.is_false(r_rel_soft.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_rel_soft.code)
        assert.are.equal("invalid demo.lua", r_rel_soft.error)

        local r_rel_bad_names = env.service:gm_execute({}, "reload_data", { names = {} })
        assert.is_false(r_rel_bad_names.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_rel_bad_names.code)

        -- 8. log_level
        local r_log_bad = env.service:gm_execute({}, "log_level", { level = "verbose" })
        assert.is_false(r_log_bad.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_log_bad.code)
        local r_log = env.service:gm_execute({}, "log_level", { level = "debug" })
        assert.is_true(r_log.ok)
        assert.are.equal("debug", r_log.result.level)
        assert.are.equal(1, #env.main_calls)
        assert.are.equal("set_log_level", env.main_calls[1].cmd)
        assert.are.equal("debug", env.main_calls[1].args[1])

        -- 9. clock_offset（dev 正常广播到全部 agent；prod 严格 403 FORBIDDEN）
        local r_clk_bad = env.service:gm_execute({}, "clock_offset", { offset_sec = 1.5 })
        assert.is_false(r_clk_bad.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_clk_bad.code)

        local r_clk = env.service:gm_execute({}, "clock_offset", { offset_sec = 86400 })
        assert.is_true(r_clk.ok)
        assert.are.equal(86400, clock.get_offset())
        assert.are.equal(86400, r_clk.result.offset_sec)
        assert.are.equal(2, r_clk.result.agents_updated)
        assert.are.equal(2, r_clk.result.rolled_day)
        local clk_sel = env.select_calls[#env.select_calls]
        assert.are.equal("set_clock_offset", clk_sel.cmd)
        assert.are.equal(86400, clk_sel.args[1])
        assert.is_true(clk_sel.args[2])

        -- 切换为 prod 环境：严格返回 FORBIDDEN 且绝不修改时钟或发 RPC
        env.cfg.runtime.env = "prod"
        local sel_before = #env.select_calls
        local r_clk_prod = env.service:gm_execute({}, "clock_offset", { offset_sec = 0 })
        assert.is_false(r_clk_prod.ok)
        assert.are.equal(game_error.FORBIDDEN, r_clk_prod.code)
        assert.are.equal(86400, clock.get_offset())
        assert.are.equal(sel_before, #env.select_calls)
        env.cfg.runtime.env = "dev"

        -- 10. player_cmd（严格路由至 agent:player_gm，仅允许注册的 module.gm）
        local r_pc_bad = env.service:gm_execute({}, "player_cmd", { player_id = "100001" })
        assert.is_false(r_pc_bad.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_pc_bad.code)

        local r_pc_ok = env.service:gm_execute({}, "player_cmd", {
            player_id = "100001",
            command = "set_count",
            args = { count = 77 },
        })
        assert.is_true(r_pc_ok.ok)
        assert.are.same({ player_id = "100001", command = "set_count", args = { count = 77 } }, r_pc_ok.result)

        local r_pc_unk = env.service:gm_execute({}, "player_cmd", {
            player_id = "100001",
            command = "kick_all",
            args = {},
        })
        assert.is_false(r_pc_unk.ok)
        assert.are.equal(game_error.NOT_FOUND, r_pc_unk.code)

        -- 11. inbox_enqueue（自动生成 id 与显式 id 均支持）
        local r_inb_bad = env.service:gm_execute({}, "inbox_enqueue", { player_id = "100002" })
        assert.is_false(r_inb_bad.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_inb_bad.code)

        local r_inb = env.service:gm_execute({}, "inbox_enqueue", {
            player_id = "100002",
            kind = "demo_grant",
            payload = { count = 5 },
        })
        assert.is_true(r_inb.ok)
        assert.are.equal("100002", r_inb.result.player_id)
        assert.are.equal("demo_grant", r_inb.result.kind)
        assert.are.equal("pending", r_inb.result.status)
        assert.is_true(type(r_inb.result.id) == "string" and #r_inb.result.id > 0)
        assert.are.equal(1, #env.inbox_enqueues)
        assert.are.same({ count = 5 }, env.inbox_enqueues[1].op.payload)

        -- 12. inbox_stuck（参数校验 + 过滤透传）
        local r_stuck_bad_stale = env.service:gm_execute({}, "inbox_stuck", { stale_sec = -1 })
        assert.is_false(r_stuck_bad_stale.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_stuck_bad_stale.code)

        local r_stuck_bad_limit = env.service:gm_execute({}, "inbox_stuck", { limit = 500 })
        assert.is_false(r_stuck_bad_limit.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_stuck_bad_limit.code)

        local r_stuck_bad_status = env.service:gm_execute({}, "inbox_stuck", { status = "done" })
        assert.is_false(r_stuck_bad_status.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_stuck_bad_status.code)

        local r_stuck_ok = env.service:gm_execute({}, "inbox_stuck", {
            stale_sec = 30,
            limit = 20,
            player_id = "100002",
            status = "claimed",
        })
        assert.is_true(r_stuck_ok.ok)
        assert.are.equal(0, r_stuck_ok.result.count)
        assert.are.same({}, r_stuck_ok.result.items)
        assert.are.equal(1, #env.inbox_stuck_calls)
        assert.are.equal(30, env.inbox_stuck_calls[1].stale_sec)
        assert.are.equal(20, env.inbox_stuck_calls[1].limit)
        assert.are.equal("100002", env.inbox_stuck_calls[1].player_id)
        assert.are.equal("claimed", env.inbox_stuck_calls[1].status)

        -- 校验全部 GM 调用均通过 game.gm 写入审计日志
        local gm_audit_count = 0
        for i = 1, #env.audits do
            if env.audits[i].event == "gm" then
                gm_audit_count = gm_audit_count + 1
            end
        end
        assert.is_true(gm_audit_count >= 12)
    end)

    it("agent:login RPC 超时、返回 BUSY 或抛异常时 <close> 释放账号忙锁并透传错误码", function()
        local mode = "timeout"
        local env = setup_login({
            agent_login_hook = function(_target, req)
                if mode == "timeout" then
                    return base_error.timeout
                end
                if mode == "busy" then
                    return base_error.succ, {
                        ok = false,
                        code = game_error.BUSY,
                        error = "player transition in progress",
                    }
                end
                if mode == "yield_throw" then
                    coroutine.yield("agent_yield")
                    error("simulated agent rpc panic")
                end
                local frame = protocol.encode_response("LoginRes", {
                    player_id = req.player_id,
                    resume_token = "rt-" .. req.player_id,
                    server_version = "0.1.0",
                    server_time = 1700000000000,
                    maintain_at = 0,
                }, req.seq or 0, 0)
                return base_error.succ, { ok = true, player_id = req.player_id, frames = { frame } }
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
            budget_ticks = 1000,
            token = auth.sign_hmac("alice_edge", 1700000300, AUTH_SECRET),
        }

        -- 1. agent RPC 超时 -> SERVER_BUSY、忙锁释放，并发送四元组 disconnect 清理可能迟到的绑定
        local sends_before = #env.sends
        local r_timeout = env.service:login({}, req)
        assert.is_false(r_timeout.ok)
        assert.are.equal(game_error.SERVER_BUSY, r_timeout.code)
        assert.is_nil(env.service.in_flight_accounts["alice_edge"])
        assert.are.equal(1, env.service.login_fail_total)
        assert.are.equal(sends_before + 1, #env.sends)
        assert.are.equal("disconnect", env.sends[#env.sends].cmd)
        assert.are.equal(1, env.sends[#env.sends].args[5])

        -- 2. agent 返回 BUSY -> 透传 BUSY 且忙锁释放
        mode = "busy"
        local r_busy = env.service:login({}, req)
        assert.is_false(r_busy.ok)
        assert.are.equal(game_error.BUSY, r_busy.code)
        assert.is_nil(env.service.in_flight_accounts["alice_edge"])
        assert.are.equal(2, env.service.login_fail_total)

        -- 3. agent 调用阶段抛异常 -> 期间拦截并发登录返回 BUSY，异常后 <close> 立即释放忙锁
        mode = "yield_throw"
        local co = coroutine.create(function()
            return pcall(env.service.login, env.service, {}, req)
        end)
        local ok_yield, tag = coroutine.resume(co)
        assert.is_true(ok_yield)
        assert.are.equal("agent_yield", tag)
        assert.is_true(env.service.in_flight_accounts["alice_edge"])
        assert.are.equal(game_error.BUSY, env.service:login({}, req).code)

        local ok_res, ok_login = coroutine.resume(co)
        assert.is_true(ok_res)
        assert.is_false(ok_login)
        assert.is_nil(env.service.in_flight_accounts["alice_edge"])

        -- 恢复正常后可立即登录成功
        mode = "ok"
        local r_ok = env.service:login({}, req)
        assert.is_true(r_ok.ok)
    end)

    it("网关重启或长时间断网恢复后重新接入触发 nodes.reconnect 与 rpc.invalidate，且先更新记录再让出", function()
        local gate_boot_during_reconnect
        local env
        env = setup_login({
            reconnect_hook = function()
                local entry = env.service.gate_boots["gate\0gate"]
                gate_boot_during_reconnect = entry and entry.gate_boot or nil
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        local topo_hash = route.topology_hash(env.cfg.topology)

        -- 1. 首次 ping 注册 boot-A（不触发 reconnect）
        env.service:ping({}, "gate", "gate", "boot-A", topo_hash)
        assert.are.equal(0, #env.reconnected_nodes)
        assert.are.equal(0, #env.invalidated_nodes)

        -- 2. 网关以新 boot-B 重启接入 -> 先刷新 self.gate_boots 再调用 nodes.reconnect + rpc.invalidate
        env.service:ping({}, "gate", "gate", "boot-B", topo_hash)
        assert.are.equal("boot-B", gate_boot_during_reconnect)
        assert.are.same({ "gate" }, env.reconnected_nodes)
        assert.are.equal(1, #env.invalidated_nodes)

        -- 正常心跳不重复触发 reconnect
        env.service:ping({}, "gate", "gate", "boot-B", topo_hash)
        assert.are.equal(1, #env.reconnected_nodes)

        -- 3. 同一网关断网 > 20s 后以相同 boot-B 恢复 -> 刷新集群通道且绝不拉黑该网关
        env.set_monotonic_ticks(1000 + 3000)
        gate_boot_during_reconnect = nil
        env.service:ping({}, "gate", "gate", "boot-B", topo_hash)
        assert.are.equal("boot-B", gate_boot_during_reconnect)
        assert.are.same({ "gate", "gate" }, env.reconnected_nodes)
        assert.are.equal(2, #env.invalidated_nodes)
    end)

    it("先验签再扣桶、1s 在线人数缓存避免逐登录扇出、登录并发封禁二次复检与 reconnect 限流补偿", function()
        local ban_during_agent_login = false
        local env
        env = setup_login({
            max_online = 10,
            rate_capacity = 2,
            rate_per_sec = 0,
            accounts = {
                gm_vip = { account = "gm_vip", player_id = "100201", ban_until = 0, is_gm = true },
            },
            agent_login_hook = function(_target, req)
                if ban_during_agent_login and req.account == "race_victim" then
                    env.accounts["race_victim"].ban_until = 1700009999
                end
                local frame = protocol.encode_response("LoginRes", {
                    player_id = req.player_id,
                    resume_token = "rt-" .. req.player_id,
                    server_version = "0.1.0",
                    server_time = 1700000000000,
                    maintain_at = 0,
                }, req.seq or 0, 0)
                return base_error.succ, { ok = true, player_id = req.player_id, frames = { frame } }
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        -- 1. 假票据连发 10 次绝不消耗 login_bucket
        for i = 1, 10 do
            local bad = env.service:login({}, {
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "b1",
                session_id = i,
                seq = i,
                budget_ticks = 1000,
                token = "attacker:1700000300:" .. string.rep("0", 64),
            })
            assert.is_false(bad.ok)
            assert.are.equal(game_error.UNAUTHORIZED, bad.code)
        end
        assert.are.equal(2, env.service.login_bucket.available)

        -- 2. 在线人数满时，GM 仍豁免放行，且同一秒内连续登录复用 1s 缓存不重复扇出 select_call
        env.set_online(10)
        local sel_before = #env.select_calls
        local gm_ok = env.service:login({}, {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "b1",
            session_id = 100,
            seq = 1,
            budget_ticks = 1000,
            token = auth.sign_hmac("gm_vip", 1700000300, AUTH_SECRET),
        })
        assert.is_true(gm_ok.ok)
        assert.are.equal(sel_before, #env.select_calls)

        env.service.login_bucket.available = 10
        env.set_online(0)
        local t1 = auth.sign_hmac("u1", 1700000300, AUTH_SECRET)
        local t2 = auth.sign_hmac("u2", 1700000300, AUTH_SECRET)
        assert.is_true(env.service:login({}, {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "b1",
            session_id = 101,
            seq = 1,
            budget_ticks = 1000,
            token = t1,
        }).ok)
        local sel_after_u1 = #env.select_calls
        assert.is_true(env.service:login({}, {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "b1",
            session_id = 102,
            seq = 1,
            budget_ticks = 1000,
            token = t2,
        }).ok)
        assert.are.equal(sel_after_u1, #env.select_calls)

        -- 3. 登录在途并发封号：agent:login 返回后复检 ban_until 立即踢出并返回 BANNED
        ban_during_agent_login = true
        local kicked_count = 0
        local orig_calls = #env.agent_calls
        local r_race = env.service:login({}, {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "b1",
            session_id = 103,
            seq = 1,
            budget_ticks = 1000,
            token = auth.sign_hmac("race_victim", 1700000300, AUTH_SECRET),
        })
        assert.is_false(r_race.ok)
        assert.are.equal(game_error.BANNED, r_race.code)
        for i = orig_calls + 1, #env.agent_calls do
            if env.agent_calls[i].cmd == "kick" then
                kicked_count = kicked_count + 1
            end
        end
        assert.are.equal(1, kicked_count)

        -- 4. reconnect 使用独立 reconnect_bucket：刷干重连桶不影响真实登录
        env.service.login_bucket.available = 2
        env.service.reconnect_bucket.available = 0
        local r_rec_lim = env.service:reconnect({}, {
            player_id = "100001",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "b1",
            session_id = 104,
            seq = 1,
            budget_ticks = 1000,
            resume_token = "rt",
            last_sid = 0,
        })
        assert.is_false(r_rec_lim.ok)
        assert.are.equal(game_error.SERVER_BUSY, r_rec_lim.code)
        assert.are.equal(2, env.service.login_bucket.available)

        -- 5. 在线缓存过期后登录只读缓存不惊群，刷新由 1 秒定时器单飞完成
        env.set_monotonic_ticks(1000 + 500)
        local sel_before_stale = #env.select_calls
        assert.is_true(env.service:login({}, {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "b1",
            session_id = 105,
            seq = 1,
            budget_ticks = 1000,
            token = auth.sign_hmac("u3", 1700000300, AUTH_SECRET),
        }).ok)
        assert.are.equal(sel_before_stale, #env.select_calls)
        env.service.timer:advance(1)
        assert.are.equal(sel_before_stale + 1, #env.select_calls)
    end)

    it("Redis 全局登录锁支持多节点互斥、异常自动解锁与 RPC 故障降级放行", function()
        local redis_fail = false
        local throw_in_db = false
        local shared_locks = {}
        local env = setup_login({
            redis = { host = "127.0.0.1", port = 6379 },
            redis_locks = shared_locks,
            redis_hook = function(cmd, key, token)
                if redis_fail then
                    return base_error.timeout
                end
                if cmd == "lock" then
                    if shared_locks[key] ~= nil then
                        return base_error.succ, false
                    end
                    shared_locks[key] = token
                    return base_error.succ, true
                end
                if cmd == "unlock" then
                    if shared_locks[key] == token then
                        shared_locks[key] = nil
                        return base_error.succ, true
                    end
                    return base_error.succ, false
                end
                return base_error.succ, true
            end,
            db_find_hook = function()
                if throw_in_db then
                    error("db crash under redis lock")
                end
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        local function make_req(acc, budget)
            return {
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "b1",
                session_id = 1,
                seq = 1,
                budget_ticks = budget or 1000,
                token = auth.sign_hmac(acc, 1700000300, AUTH_SECRET),
            }
        end

        -- 1. 正常登录加锁并在返回前经 <close> 释放锁，且不得误触发降级警告或告警
        assert.is_true(env.service:login({}, make_req("alice")).ok)
        assert.is_nil(shared_locks["lock:login:alice"])
        assert.are.equal(2, #env.redis_calls)
        assert.are.equal("lock", env.redis_calls[1].cmd)
        assert.are.equal("unlock", env.redis_calls[2].cmd)
        assert.are.equal(0, #env.warnings)
        assert.are.equal(0, #env.alerts)

        -- 2. 其他节点已持锁时直接返回 BUSY，不触发降级告警
        shared_locks["lock:login:bob"] = "other-node-token"
        local r_busy = env.service:login({}, make_req("bob"))
        assert.is_false(r_busy.ok)
        assert.are.equal(game_error.BUSY, r_busy.code)
        assert.are.equal("other-node-token", shared_locks["lock:login:bob"])
        assert.are.equal(0, #env.warnings)
        assert.are.equal(0, #env.alerts)
        shared_locks["lock:login:bob"] = nil

        -- 3. 持锁期间抛异常时 <close> 守卫确定性解锁，且不触发降级告警
        throw_in_db = true
        local ok_err = pcall(env.service.login, env.service, {}, make_req("charlie"))
        assert.is_false(ok_err)
        assert.is_nil(shared_locks["lock:login:charlie"])
        assert.are.equal(0, #env.warnings)
        assert.are.equal(0, #env.alerts)
        throw_in_db = false

        -- 4. Redis 超时故障时降级为本节点守卫，记录降级警告与告警（不含锁令牌）
        redis_fail = true
        assert.is_true(env.service:login({}, make_req("dave")).ok)
        assert.are.equal(1, #env.warnings)
        assert.are.equal("redis_lock", env.warnings[1].action)
        assert.matches("rpc_failed", env.warnings[1].message)
        assert.are.equal(1, #env.alerts)
        assert.are.equal("redis_lock_degraded", env.alerts[1].action)
        assert.are.equal("rpc_failed", env.alerts[1].message)

        -- 5. Redis 解锁耗时耗尽剩余预算 -> 显式解锁后即在 rem_after 感知超时，立即清理刚绑定的 agent 会话防幽灵在线
        redis_fail = false
        local slow_unlock_env
        slow_unlock_env = setup_login({
            redis = { host = "127.0.0.1", port = 6379 },
            redis_hook = function(cmd, key, token)
                if cmd == "lock" then
                    return base_error.succ, true
                end
                if cmd == "unlock" then
                    slow_unlock_env.set_monotonic_ticks(1360) -- 消耗 360 ticks，超过 400 - 50 = 350 可用预算
                    return base_error.timeout
                end
                return base_error.succ, true
            end,
        })
        finally(function()
            slow_unlock_env.service:close()
            slow_unlock_env.scope:restore()
        end)
        local r_slow_unlock = slow_unlock_env.service:login({}, {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "b-slow",
            session_id = 77,
            seq = 1,
            budget_ticks = 400,
            token = auth.sign_hmac("slow_unlock_user", 1700000300, AUTH_SECRET),
        })
        assert.is_false(r_slow_unlock.ok)
        assert.are.equal(game_error.SERVER_BUSY, r_slow_unlock.code)
        assert.are.equal(1, #slow_unlock_env.sends)
        assert.are.equal("disconnect", slow_unlock_env.sends[1].cmd)
        assert.are.equal(77, slow_unlock_env.sends[1].args[5])
    end)

    it("GM clock_offset 支持 add_sec / target_time / reset，GM set_open_time 动态设置并在 prod 已开服时要求 force=true", function()
        local env = setup_login({ now_sec = 1704067200 }) -- 2024-01-01 00:00:00 UTC
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        -- clock_offset: add_sec / target_time / reset
        local r_add = env.service:gm_execute({}, "clock_offset", { add_sec = 3600 })
        assert.is_true(r_add.ok)
        assert.are.equal(3600, r_add.result.offset_sec)

        local r_add2 = env.service:gm_execute({}, "clock_offset", { add_sec = 1800 })
        assert.is_true(r_add2.ok)
        assert.are.equal(5400, r_add2.result.offset_sec)

        local r_tgt = env.service:gm_execute({}, "clock_offset", { target_time = "2024-01-02 08:00:00" })
        assert.is_true(r_tgt.ok)
        assert.are.equal(86400, r_tgt.result.offset_sec)

        local r_rst = env.service:gm_execute({}, "clock_offset", { reset = true })
        assert.is_true(r_rst.ok)
        assert.are.equal(0, r_rst.result.offset_sec)

        -- 多模式冲突拒绝
        local r_conflict = env.service:gm_execute({}, "clock_offset", { offset_sec = 10, reset = true })
        assert.is_false(r_conflict.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_conflict.code)

        -- set_open_time: 首次动态设置（使用日期字符串）
        local r_open = env.service:gm_execute({}, "set_open_time", { open_time_str = "2024-01-01 08:00:00" })
        assert.is_true(r_open.ok)
        assert.are.equal(1704067200, r_open.result.open_time)
        assert.is_true(r_open.result.is_opened)
        assert.are.equal(1, r_open.result.open_day)

        -- prod 已开服后未传 force=true 被拒绝（FORBIDDEN），传 force=true 放行
        env.cfg.runtime.env = "prod"
        local r_prod_deny = env.service:gm_execute({}, "set_open_time", { open_time = 1704153600 })
        assert.is_false(r_prod_deny.ok)
        assert.are.equal(game_error.FORBIDDEN, r_prod_deny.code)

        local r_prod_force = env.service:gm_execute({}, "set_open_time", { open_time = 1704153600, force = true })
        assert.is_true(r_prod_force.ok)
        assert.are.equal(1704153600, server_meta.get_open_time())
    end)

    it("GM orders_stuck 与 order_reissue 支持滞留支付订单查询、未超时互斥拦截、空奖励拦截与幂等邮件补发", function()
        local env = setup_login({
            now_sec = 1710000500,
            orders = {
                ["ord-stuck-1"] = {
                    _id = "ord-stuck-1",
                    order_id = "ord-stuck-1",
                    player_id = "100001",
                    product_id = "sku_60",
                    amount_cents = 600,
                    rewards = { { id = 1002, count = 60 } },
                    status = "claimed",
                    claimed_at = 1710000000,
                },
                ["ord-fresh-1"] = {
                    _id = "ord-fresh-1",
                    order_id = "ord-fresh-1",
                    player_id = "100001",
                    product_id = "sku_60",
                    amount_cents = 600,
                    rewards = { { id = 1002, count = 60 } },
                    status = "claimed",
                    claimed_at = 1710000495, -- 仅认领 5 秒，尚在首次发货窗口内
                },
                ["ord-empty-1"] = {
                    _id = "ord-empty-1",
                    order_id = "ord-empty-1",
                    player_id = "100001",
                    product_id = "sku_0",
                    amount_cents = 600,
                    rewards = {}, -- 空奖励不可发出空邮件并标完成
                    status = "claimed",
                    claimed_at = 1710000000,
                },
                ["ord-done-1"] = {
                    _id = "ord-done-1",
                    order_id = "ord-done-1",
                    player_id = "100001",
                    status = "done",
                    claimed_at = 1710000000,
                },
            },
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        local r_stuck = env.service:gm_execute({}, "orders_stuck", { stale_sec = 60 })
        assert.is_true(r_stuck.ok)
        assert.are.equal(2, r_stuck.result.count)

        -- 故障测试 1：未超时 claimed 订单（可能正在首次发货中）拒绝补发
        local r_fresh = env.service:gm_execute({}, "order_reissue", { order_id = "ord-fresh-1" })
        assert.is_false(r_fresh.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_fresh.code)
        assert.are.equal("order_not_stale", r_fresh.error)
        assert.are.equal(0, #env.mail_sends)

        -- 故障测试 2：rewards 为空时拒绝补发，订单保持 claimed 不被悄悄标 done
        local r_empty = env.service:gm_execute({}, "order_reissue", { order_id = "ord-empty-1" })
        assert.is_false(r_empty.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_empty.code)
        assert.are.equal("empty_order_rewards", r_empty.error)
        assert.are.equal("claimed", env.orders["ord-empty-1"].status)
        assert.are.equal(0, #env.mail_sends)

        -- 对已完成的订单拒绝补发
        local r_done = env.service:gm_execute({}, "order_reissue", { order_id = "ord-done-1" })
        assert.is_false(r_done.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_done.code)

        -- 对滞留 claimed 订单触发幂等邮件补发（biz_key = "order:ord-stuck-1"）并翻 done
        local r_reissue = env.service:gm_execute({}, "order_reissue", { order_id = "ord-stuck-1" })
        assert.is_true(r_reissue.ok)
        assert.are.equal("done", env.orders["ord-stuck-1"].status)
        assert.are.equal(1, #env.mail_sends)
        assert.are.equal("order:ord-stuck-1", env.mail_sends[1].spec.biz_key)
    end)

    it("登录/重连沿全链路透传剩余时间预算，超时、call_fail、缺少 frames 或复检失败时按四元组清理迟到绑定", function()
        local mode = "ok"
        local db_calls = 0
        local env
        env = setup_login({
            accounts = {
                budget_user = { account = "budget_user", player_id = "100801", ban_until = 0, is_gm = false },
            },
            db_find_hook = function(filter)
                db_calls = db_calls + 1
                if mode == "upsert_conflict_reread_timeout" and filter.account == "new_conflict" and db_calls == 2 then
                    return base_error.timeout
                end
                if mode == "slow_recheck" and db_calls == 2 then
                    return base_error.timeout
                end
                if mode == "budget_drain_on_first_db" and db_calls == 1 then
                    env.set_monotonic_ticks(1350)
                end
            end,
            db_upsert_hook = function(arg1)
                if mode == "upsert_conflict_reread_timeout" and arg1.query.account == "new_conflict" then
                    return base_error.call_fail
                end
            end,
            agent_login_hook = function(_target, req)
                if mode == "agent_timeout" then
                    return base_error.timeout
                end
                if mode == "agent_call_fail" then
                    return base_error.call_fail
                end
                if mode == "missing_frames" then
                    return base_error.succ, { ok = true, player_id = req.player_id }
                end
                local frame = protocol.encode_response("LoginRes", {
                    player_id = req.player_id,
                    resume_token = "rt-budget",
                    server_version = "0.1.0",
                    server_time = 1700000000000,
                    maintain_at = 0,
                }, req.seq or 0, 0)
                return base_error.succ, {
                    ok = true,
                    player_id = req.player_id,
                    game_boot = "test-node-boot",
                    frames = { frame },
                }
            end,
            agent_reconnect_hook = function(_target, _req)
                if mode == "reconnect_call_fail" then
                    return base_error.call_fail
                end
                return base_error.succ, { ok = true, frames = { "f" }, game_boot = "test-node-boot" }
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        local function make_login_req(session_id, budget_ticks)
            return {
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "gboot-9",
                session_id = session_id,
                seq = 1,
                budget_ticks = budget_ticks,
                token = auth.sign_hmac("budget_user", 1700000300, AUTH_SECRET),
            }
        end

        -- 1. 正常带预算登录透传 frames 且 agent 收到扣减 reserve 后的剩余预算
        local ok_res = env.service:login({}, make_login_req(11, 400))
        assert.is_true(ok_res.ok)
        assert.are.equal(1, #ok_res.frames)
        assert.are.equal(350, env.agent_calls[#env.agent_calls].timeout_ticks)
        assert.are.equal(350, env.agent_calls[#env.agent_calls].args[1].budget_ticks)

        -- 2. agent 登录超时 -> 发送四元组 disconnect 清理迟到绑定并返回 503
        mode = "agent_timeout"
        db_calls = 0
        local sends_before = #env.sends
        local r_to = env.service:login({}, make_login_req(12, 400))
        assert.is_false(r_to.ok)
        assert.are.equal(game_error.SERVER_BUSY, r_to.code)
        assert.are.equal(sends_before + 1, #env.sends)
        local disc1 = env.sends[#env.sends]
        assert.are.equal("disconnect", disc1.cmd)
        assert.are.equal("100801", disc1.args[1])
        assert.are.equal("gboot-9", disc1.args[4])
        assert.are.equal(12, disc1.args[5])

        -- 3. 二次封禁复检超时 -> 发送四元组 disconnect 且绝不返回 LoginRes
        mode = "slow_recheck"
        db_calls = 0
        sends_before = #env.sends
        local r_rc = env.service:login({}, make_login_req(13, 400))
        assert.is_false(r_rc.ok)
        assert.is_nil(r_rc.frames)
        assert.are.equal(game_error.SERVER_BUSY, r_rc.code)
        assert.are.equal(sends_before + 1, #env.sends)
        assert.are.equal(13, env.sends[#env.sends].args[5])

        -- 4. agent 返回缺少 frames -> 拒绝登录并发送四元组 disconnect
        mode = "missing_frames"
        db_calls = 0
        sends_before = #env.sends
        local r_nf = env.service:login({}, make_login_req(14, 400))
        assert.is_false(r_nf.ok)
        assert.are.equal(game_error.INTERNAL_ERROR, r_nf.code)
        assert.are.equal(sends_before + 1, #env.sends)
        assert.are.equal(14, env.sends[#env.sends].args[5])

        -- 5. 首次查库耗尽全部预算 -> 在调 agent 前提前返回 503，不触发 agent 登录
        mode = "budget_drain_on_first_db"
        db_calls = 0
        env.set_monotonic_ticks(1000)
        local agent_before = #env.agent_calls
        local r_drain = env.service:login({}, make_login_req(15, 400))
        assert.is_false(r_drain.ok)
        assert.are.equal(game_error.SERVER_BUSY, r_drain.code)
        assert.are.equal(agent_before, #env.agent_calls)

        -- 6. 封禁复检命中且剩余预算耗尽 -> 同步 kick 降级异步 send("kick") 补偿并仍返回 BANNED（绝不泄露 LoginRes）
        mode = "ok"
        db_calls = 0
        env.set_monotonic_ticks(1000)
        local rpc_mock = require("network.rpc")
        local orig_call_timeout = rpc_mock.call_timeout
        rpc_mock.call_timeout = function(target, timeout, cmd, ...)
            if cmd == "kick" then
                return base_error.timeout
            end
            if cmd == "find_one" and db_calls == 1 then
                env.accounts.budget_user.ban_until = 1700009999
            end
            return orig_call_timeout(target, timeout, cmd, ...)
        end
        local sends_before_ban = #env.sends
        local r_ban = env.service:login({}, make_login_req(16, 400))
        rpc_mock.call_timeout = orig_call_timeout
        env.accounts.budget_user.ban_until = 0
        assert.is_false(r_ban.ok)
        assert.is_nil(r_ban.frames)
        assert.are.equal(game_error.BANNED, r_ban.code)
        assert.are.equal(sends_before_ban + 1, #env.sends)
        assert.are.equal("kick", env.sends[#env.sends].cmd)
        assert.are.equal("100801", env.sends[#env.sends].args[1])
        assert.are.equal(game_error.KICK_BANNED, env.sends[#env.sends].args[2])

        -- 7. agent 登录与重连返回 call_fail 同样发送四元组 disconnect 清理可能的迟到绑定
        mode = "agent_call_fail"
        db_calls = 0
        local sends_before_cf = #env.sends
        local r_cf = env.service:login({}, make_login_req(17, 400))
        assert.is_false(r_cf.ok)
        assert.are.equal(game_error.INTERNAL_ERROR, r_cf.code)
        assert.are.equal(sends_before_cf + 1, #env.sends)
        assert.are.equal("disconnect", env.sends[#env.sends].cmd)
        assert.are.equal(17, env.sends[#env.sends].args[5])

        mode = "reconnect_call_fail"
        local r_rcf = env.service:reconnect({}, {
            player_id = "100801",
            resume_token = "rt",
            last_sid = 0,
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "gboot-9",
            session_id = 18,
            seq = 1,
            budget_ticks = 400,
        })
        assert.is_false(r_rcf.ok)
        assert.are.equal(game_error.INTERNAL_ERROR, r_rcf.code)
        assert.are.equal(sends_before_cf + 2, #env.sends)
        assert.are.equal("disconnect", env.sends[#env.sends].cmd)
        assert.are.equal(18, env.sends[#env.sends].args[5])

        -- 8. 建号冲突回读超时返回可重试的 SERVER_BUSY（不误报 INTERNAL_ERROR）
        mode = "upsert_conflict_reread_timeout"
        db_calls = 0
        local r_upsert_to = env.service:login({}, {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "gboot-9",
            session_id = 19,
            seq = 1,
            budget_ticks = 400,
            token = auth.sign_hmac("new_conflict", 1700000300, AUTH_SECRET),
        })
        assert.is_false(r_upsert_to.ok)
        assert.are.equal(game_error.SERVER_BUSY, r_upsert_to.code)

        -- 9. 缺少 budget_ticks 的非法请求直接返回 BAD_REQUEST
        local r_no_budget_login = env.service:login({}, {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "gboot-9",
            session_id = 20,
            seq = 1,
            token = auth.sign_hmac("budget_user", 1700000300, AUTH_SECRET),
        })
        assert.is_false(r_no_budget_login.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_no_budget_login.code)

        local r_no_budget_rec = env.service:reconnect({}, {
            player_id = "100801",
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "gboot-9",
            session_id = 20,
            seq = 1,
        })
        assert.is_false(r_no_budget_rec.ok)
        assert.are.equal(game_error.BAD_REQUEST, r_no_budget_rec.code)
    end)

    it("在线人数查询超时保留各 agent 最近有效值不归零并上报指标告警，单节点失联不放大为全服拒登", function()
        local select_mode = "ok"
        local env = setup_login({
            max_online = 10,
            online_total = 10,
            accounts = {
                gm_vip = { account = "gm_vip", player_id = "100910", ban_until = 0, is_gm = true },
            },
        })
        finally(function()
            env.service:close()
            env.scope:restore()
        end)

        local rpc_mock = require("network.rpc")
        local orig_select_call = rpc_mock.select_call
        rpc_mock.select_call = function(targets, timeout, cmd, ...)
            if cmd == "online" then
                if select_mode == "all_timeout" then
                    local out = {}
                    for k in pairs(targets) do
                        out[k] = { code = base_error.timeout }
                    end
                    return out
                end
                if select_mode == "partial_timeout" then
                    local out = {}
                    for k in pairs(targets) do
                        if k == "agent_1" then
                            out[k] = { code = base_error.timeout }
                        else
                            out[k] = { code = base_error.succ, value = { online = 4, loaded = 4 } }
                        end
                    end
                    return out
                end
                if select_mode == "both_five" then
                    local out = {}
                    for k in pairs(targets) do
                        out[k] = { code = base_error.succ, value = { online = 5, loaded = 5 } }
                    end
                    return out
                end
                if select_mode == "recovered_low" then
                    local out = {}
                    for k in pairs(targets) do
                        out[k] = { code = base_error.succ, value = { online = 1, loaded = 1 } }
                    end
                    return out
                end
            end
            return orig_select_call(targets, timeout, cmd, ...)
        end

        local function make_req(acc)
            return {
                gate_node = "gate",
                gate_service = "gate",
                gate_boot = "gboot-1",
                session_id = 1,
                seq = 1,
                budget_ticks = 1000,
                token = auth.sign_hmac(acc, 1700000300, AUTH_SECRET),
            }
        end

        -- 1. 冷启动首次查询全超时 -> 无样本按 0 计并上报降级告警与缺失指标，但不放大为全服拒登
        select_mode = "all_timeout"
        local r_cold = env.service:login({}, make_req("cold_user"))
        assert.is_true(r_cold.ok)
        assert.are.equal(2, env.service.online_stats_missing_agents)
        assert.is_true(#env.alerts >= 1)
        assert.is_true(env.service:login({}, make_req("gm_vip")).ok)

        -- 2. 恢复正常满服（agent_1=5, agent_2=5 -> total=10 >= 10）-> 普通登录被 503 拦下
        select_mode = "both_five"
        env.service:_refresh_online_cache()
        assert.are.equal(0, env.service.online_stats_missing_agents)
        assert.are.equal(10, env.service.cached_online_stats.online)
        local r_full1 = env.service:login({}, make_req("normal_1"))
        assert.is_false(r_full1.ok)
        assert.are.equal(game_error.SERVER_BUSY, r_full1.code)

        -- 3. 随后全部 agent 短暂超时 -> 保留最近有效值 10（绝不归零），普通登录继续返回 503
        select_mode = "all_timeout"
        env.set_monotonic_ticks(1000 + 200) -- +2s，在 15s 过期窗口内
        env.service:_refresh_online_cache()
        assert.are.equal(10, env.service.cached_online_stats.online)
        assert.is_false(env.service.cached_online_stats.complete)
        assert.is_false(env.service.cached_online_stats.degraded)
        assert.are.equal(2, env.service.online_stats_missing_agents)
        local r_full2 = env.service:login({}, make_req("normal_2"))
        assert.is_false(r_full2.ok)
        assert.are.equal(game_error.SERVER_BUSY, r_full2.code)

        -- 4. 部分 agent 超时（agent_1 超时沿用 5 + agent_2 返回 4 -> total = 9 < 10）-> 可准确计入缺失节点历史人数
        select_mode = "partial_timeout"
        env.set_monotonic_ticks(1000 + 400) -- +4s
        env.service:_refresh_online_cache()
        assert.are.equal(9, env.service.cached_online_stats.online)
        assert.are.equal(1, env.service.online_stats_missing_agents)
        assert.is_true(env.service:login({}, make_req("normal_3")).ok)

        -- 5. agent_1 持续超时超过 15s（stale）-> 沿用最后样本并触发告警，不阻断健康节点的普通玩家登录
        local alerts_before_stale = #env.alerts
        env.set_monotonic_ticks(1000 + 2000) -- +20s > 15s
        env.service:_refresh_online_cache()
        assert.is_true(env.service.cached_online_stats.degraded)
        assert.is_true(#env.alerts > alerts_before_stale)
        local r_stale = env.service:login({}, make_req("normal_4"))
        assert.is_true(r_stale.ok)
        assert.is_true(env.service:login({}, make_req("gm_vip")).ok)

        -- 6. 节点恢复低负载 -> 缺失指标清零并恢复放行普通登录
        select_mode = "recovered_low"
        env.service:_refresh_online_cache()
        assert.are.equal(0, env.service.online_stats_missing_agents)
        assert.is_true(env.service.cached_online_stats.complete)
        assert.is_false(env.service.cached_online_stats.degraded)
        assert.is_true(env.service:login({}, make_req("normal_5")).ok)

        -- 7. 临时 GM/online_count 查询偶发超时不会污染周期缓存缺失指标或误发降级告警
        local alerts_before_adhoc = #env.alerts
        select_mode = "partial_timeout"
        local adhoc_stats = env.service:online_count({})
        assert.is_false(adhoc_stats.complete)
        assert.are.equal(0, env.service.online_stats_missing_agents)
        assert.are.equal(alerts_before_adhoc, #env.alerts)

        -- 校验 Prometheus 暴露 login_online_stats_missing_agents 指标
        local families = env.service:metrics(".login")
        local found_missing_metric = false
        for _, f in ipairs(families) do
            if f.name == "login_online_stats_missing_agents" then
                found_missing_metric = true
                assert.are.equal(0, f.samples[1].value)
            end
        end
        assert.is_true(found_missing_metric)
    end)

    it("Login 复用 server_meta 节点级 boot_id，向 agent 透传 topology_hash 并回传 agent 的 game_boot", function()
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
        server_meta.init({ boot_id = "shared-node-boot-001" })

        local observed_topo = nil
        local env = setup_login({
            agent_login_hook = function(_target, req)
                observed_topo = req.topology_hash
                local frame = protocol.encode_response("LoginRes", {
                    player_id = req.player_id,
                    resume_token = "rt-boot",
                    server_version = "0.1.0",
                    server_time = 1700000000000,
                    maintain_at = 0,
                }, req.seq or 0, 0)
                return base_error.succ, {
                    ok = true,
                    player_id = req.player_id,
                    game_boot = "target-agent-boot-002",
                    frames = { frame },
                }
            end,
        })
        finally(function()
            env.service:close()
            env.scope:restore()
            server_meta.reset()
        end)

        assert.are.equal("shared-node-boot-001", env.service.boot_id)
        local r = env.service:login({}, {
            gate_node = "gate",
            gate_service = "gate",
            gate_boot = "gboot-1",
            session_id = 1,
            seq = 1,
            budget_ticks = 1000,
            token = auth.sign_hmac("boot_user", 1700000300, AUTH_SECRET),
        })
        assert.is_true(r.ok)
        assert.are.equal(route.topology_hash(env.cfg.topology), observed_topo)
        assert.are.equal("target-agent-boot-002", r.game_boot)

        -- 未初始化 server_meta boot_id 时启动必须 fail-fast 抛错，绝不静默回退随机值
        server_meta.reset()
        assert.error_matches(function()
            setup_login({ skip_boot_id = true })
        end, "server_meta")
    end)
end)
