local bson_ok, real_bson = pcall(require, "bson")
local Metrics = require("helper.metrics")
local Scope = require("testkit.modules")

---@param doc table
---@param update table
local function apply_mongo_update(doc, update)
    for path, val in pairs(update["$set"] or {}) do
        local cur = doc
        local parts = {}
        for seg in path:gmatch("[^%.]+") do
            parts[#parts + 1] = seg
        end
        for i = 1, #parts - 1 do
            local p = parts[i]
            if type(cur[p]) ~= "table" then
                cur[p] = {}
            end
            cur = cur[p]
        end
        cur[parts[#parts]] = type(val) == "table" and table.deep_copy(val) or val
    end
    for path in pairs(update["$unset"] or {}) do
        local cur = doc
        local parts = {}
        for seg in path:gmatch("[^%.]+") do
            parts[#parts + 1] = seg
        end
        for i = 1, #parts - 1 do
            cur = cur[parts[i]]
            if type(cur) ~= "table" then
                break
            end
        end
        if type(cur) == "table" then
            cur[parts[#parts]] = nil
        end
    end
end

---@param opts table?
local function make_db_env(opts)
    opts = opts or {}
    local now_ticks = opts.now_ticks or 1000
    local ready = {}
    local waiting = {}
    local timers = {}
    local next_timer_id = 0

    local function schedule_ready(co)
        ready[#ready + 1] = co
    end

    local function fake_fork(fn)
        local co = coroutine.create(fn)
        schedule_ready(co)
        return co
    end

    local function fake_wakeup(co)
        if co ~= nil and waiting[co] then
            waiting[co] = nil
            schedule_ready(co)
        end
    end

    local function fake_wait(co)
        co = co or coroutine.running()
        waiting[co] = true
        coroutine.yield("wait")
    end

    local function fake_timeout(ticks, fn)
        next_timer_id = next_timer_id + 1
        timers[#timers + 1] = {
            id = next_timer_id,
            deadline = now_ticks + ticks,
            fn = fn,
        }
    end

    local function fake_sleep(ticks)
        local co = coroutine.running()
        fake_timeout(ticks, function()
            fake_wakeup(co)
        end)
        fake_wait(co)
    end

    local function run_ready()
        while #ready > 0 do
            local co = table.remove(ready, 1)
            if coroutine.status(co) == "suspended" then
                local ok, err = coroutine.resume(co)
                if not ok then
                    error(err, 0)
                end
            end
        end
    end

    local function advance(ticks)
        local target = now_ticks + ticks
        while true do
            local next_idx = nil
            for i = 1, #timers do
                local t = timers[i]
                if t.deadline <= target then
                    if
                        next_idx == nil
                        or t.deadline < timers[next_idx].deadline
                        or (t.deadline == timers[next_idx].deadline and t.id < timers[next_idx].id)
                    then
                        next_idx = i
                    end
                end
            end
            if next_idx == nil then
                break
            end
            local t = table.remove(timers, next_idx)
            if t.deadline > now_ticks then
                now_ticks = t.deadline
            end
            fake_fork(t.fn)
            run_ready()
        end
        now_ticks = target
        run_ready()
    end

    local docs = opts.docs or {}
    local update_log = {}
    local alerts = {}
    local logs = {}
    local encode_count = 0
    local disconnected = false
    local mongo_handler = opts.mongo_handler
    local find_hook = opts.find_hook

    local function default_run_command(_, cmd, col, ...)
        if cmd == "create" or cmd == "createIndexes" then
            return { ok = 1 }
        end
        if cmd == "insert" and col == "players" then
            local _, list = ...
            local d = list[1].encoded
            docs[d.player_id] = table.deep_copy(d)
            return { ok = 1, n = 1 }
        end
        if cmd == "update" and col == "players" then
            local _, list, _, wc = ...
            local entry = list[1].encoded
            if mongo_handler then
                local handled, res = mongo_handler(entry, wc, docs)
                if handled then
                    return res
                end
            end
            local pid = entry.q.player_id
            local d = docs[pid]
            if not d then
                return { ok = 1, n = 0, nModified = 0 }
            end
            local seq_cond = entry.q["$or"] and entry.q["$or"][2] and entry.q["$or"][2]._save_seq
            if seq_cond and d._save_seq ~= nil and d._save_seq > seq_cond["$lte"] then
                return { ok = 1, n = 0, nModified = 0 }
            end
            apply_mongo_update(d, entry.u)
            update_log[#update_log + 1] = {
                player_id = pid,
                u = table.deep_copy(entry.u),
                q = table.deep_copy(entry.q),
                wc = wc and table.deep_copy(wc) or nil,
            }
            return { ok = 1, n = 1, nModified = 1 }
        end
        return { ok = 1, n = 1, nModified = 1 }
    end

    local fake_db = {
        runCommand = default_run_command,
        getCollection = function(_, col_name)
            return {
                findOne = function(_, query)
                    local snap = col_name == "players" and docs[query.player_id]
                    local result = snap and table.deep_copy(snap) or nil
                    if find_hook then
                        find_hook(col_name, query)
                    end
                    return result
                end,
            }
        end,
    }

    local fake_cfg = {
        runtime = { env = "dev" },
        database = {
            host = "127.0.0.1",
            port = 27017,
            name = "skynet_game",
            password = "secret",
        },
    }

    local scope = Scope.new({
        skynet = {
            now = function()
                return now_ticks
            end,
            fork = fake_fork,
            wait = fake_wait,
            wakeup = fake_wakeup,
            sleep = fake_sleep,
            timeout = fake_timeout,
        },
        ["skynet.db.mongo"] = {
            client = function()
                return {
                    getDB = function()
                        return fake_db
                    end,
                    disconnect = function()
                        disconnected = true
                    end,
                }
            end,
        },
        bson = {
            null = bson_ok and real_bson.null or "\0\10",
            encode = function(doc)
                encode_count = encode_count + 1
                local set_doc = type(doc) == "table" and (doc["$set"] or (doc.u and doc.u["$set"])) or nil
                if type(set_doc) == "table" and set_doc.__bad_bson then
                    error("cannot encode bad bson value")
                end
                local size = 32
                if type(set_doc) == "table" and type(set_doc.payload) == "string" then
                    size = #set_doc.payload
                end
                return setmetatable({ encoded = doc, _size = size }, {
                    __len = function(t)
                        return t._size
                    end,
                })
            end,
            encode_order = function(...)
                return { ordered = table.pack(...) }
            end,
        },
        log = {
            info = function(...)
                logs[#logs + 1] = { level = "info", args = table.pack(...) }
            end,
            warn = function(...)
                logs[#logs + 1] = { level = "warn", args = table.pack(...) }
            end,
            failure = function(...)
                logs[#logs + 1] = { level = "failure", args = table.pack(...) }
            end,
        },
        ["game.alert"] = {
            install = function() end,
            emit = function(tag, action, msg, meta)
                alerts[#alerts + 1] = { tag = tag, action = action, msg = msg, meta = meta }
            end,
        },
        ["etc.cfg"] = fake_cfg,
        ["database.base"] = false,
        ["database.game"] = false,
    })

    local GameDB = require("database.game")
    local db = GameDB:new()
    db:init()

    return {
        scope = scope,
        db = db,
        docs = docs,
        update_log = update_log,
        alerts = alerts,
        logs = logs,
        run_ready = run_ready,
        advance = advance,
        get_encode_count = function()
            return encode_count
        end,
        reset_encode_count = function()
            encode_count = 0
        end,
        set_mongo_handler = function(fn)
            mongo_handler = fn
        end,
        set_find_hook = function(fn)
            find_hook = fn
        end,
        is_disconnected = function()
            return disconnected
        end,
        fake_wait = fake_wait,
        fake_wakeup = fake_wakeup,
        spawn = function(fn)
            local res = {}
            local co = fake_fork(function()
                res.value = fn()
                res.done = true
            end)
            return res, co
        end,
    }
end

describe("database.game player persistence resilience", function()
    it("同玩家 FIFO 顺序写入、Player 传入 _save_seq 保护、跨玩家并发与 load_player 并发读盘 BUSY 保护", function()
        local p1_gate = nil
        local env = make_db_env()
        finally(function()
            env.scope:restore()
        end)

        local ctx = { source = 0, session = 0 }
        assert.are.equal(1, env.db:insert(ctx, "players", {
            player_id = "100001",
            modules = { demo = { echo_count = 0 } },
        }))
        assert.are.equal(1, env.db:insert(ctx, "players", {
            player_id = "100002",
            modules = { demo = { echo_count = 0 } },
        }))
        assert.are.equal(0, env.docs["100001"]._save_seq)

        -- 拦截玩家 100001 首次写入，验证：1) 100001 在途期间 load_player 返回 busy；2) 100002 可并发完成；3) 100001 多批严格 FIFO
        env.set_mongo_handler(function(entry)
            if entry.q.player_id == "100001" and p1_gate == "arm" then
                p1_gate = coroutine.running()
                env.fake_wait(p1_gate)
            end
            return false
        end)

        p1_gate = "arm"
        local r1 = env.db:save_player(ctx, "100001", 1, { ["$set"] = { ["modules.demo.echo_count"] = 1 } }, false)
        assert.is_true(r1.ok)
        assert.are.equal("accepted", r1.status)
        assert.is_true(r1.accepted)
        assert.is_false(r1.committed)

        -- 同玩家第二批紧接着入队，不会越过第一批
        local r2 = env.db:save_player(ctx, "100001", 2, { ["$set"] = { ["modules.demo.echo_count"] = 2 } }, false)
        assert.is_true(r2.ok)
        assert.are.equal("accepted", r2.status)

        -- 另一玩家 100002 写入不受 100001 阻塞
        local r_p2 = env.db:save_player(ctx, "100002", 1, { ["$set"] = { ["modules.demo.echo_count"] = 99 } }, false)
        assert.is_true(r_p2.ok)

        env.run_ready()
        assert.is_thread(p1_gate)
        assert.are.equal(99, env.docs["100002"].modules.demo.echo_count)
        assert.are.equal(1, env.docs["100002"]._save_seq)

        -- 100001 存在在途+排队批次时，load_player 返回 busy；100002 已排空可正常读取
        local load_busy = env.db:load_player(ctx, "100001")
        assert.is_false(load_busy.ok)
        assert.are.equal("busy", load_busy.status)
        assert.are.equal("pending_write", load_busy.reason)

        local load_p2 = env.db:load_player(ctx, "100002")
        assert.is_true(load_p2.ok)
        assert.are.equal("ok", load_p2.status)
        assert.are.equal(99, load_p2.doc.modules.demo.echo_count)

        -- 放行 100001：两批严格按 seq=1 -> seq=2 顺序落库并带 w=1,j=true
        local co_p1 = p1_gate
        p1_gate = nil
        env.fake_wakeup(co_p1)
        env.run_ready()

        assert.are.equal(2, env.docs["100001"].modules.demo.echo_count)
        assert.are.equal(2, env.docs["100001"]._save_seq)
        assert.is_nil(env.db.pending["100001"])
        assert.are.equal(0, env.db.pending_player_count)
        assert.are.equal(0, env.db.pending_batch_count)
        assert.are.equal(0, env.db.pending_bytes)

        -- 核对 100001 写入日志顺序及 writeConcern
        local p1_writes = {}
        for i = 1, #env.update_log do
            if env.update_log[i].player_id == "100001" then
                p1_writes[#p1_writes + 1] = env.update_log[i]
            end
        end
        assert.are.equal(2, #p1_writes)
        assert.are.equal(1, p1_writes[1].u["$set"]._save_seq)
        assert.are.equal(1, p1_writes[1].u["$set"]["modules.demo.echo_count"])
        assert.are.same({ w = 1, j = true }, p1_writes[1].wc)
        assert.are.equal(2, p1_writes[2].u["$set"]._save_seq)
        assert.are.equal(2, p1_writes[2].u["$set"]["modules.demo.echo_count"])
        assert.are.equal(2, p1_writes[2].q["$or"][2]._save_seq["$lte"])

        -- 排空后 load_player 恢复正常
        local load_ok = env.db:load_player(ctx, "100001")
        assert.is_true(load_ok.ok)
        assert.are.equal(2, load_ok.doc.modules.demo.echo_count)

        -- 回归验证：读盘让出期间有新写入开始并且已经落库清空 pending，迟到的 load_player 仍必须返回 busy(concurrent_write)
        local load_gate = nil
        env.set_find_hook(function()
            env.set_find_hook(nil)
            load_gate = coroutine.running()
            env.fake_wait(load_gate)
        end)
        local race_res = env.spawn(function()
            return env.db:load_player(ctx, "100001")
        end)
        env.run_ready()
        assert.is_thread(load_gate)

        -- 读盘挂起期间提交 seq=3 并彻底落库清空 pending
        local w3 = env.spawn(function()
            return env.db:save_player(ctx, "100001", 3, { ["$set"] = { ["modules.demo.echo_count"] = 3 } }, true)
        end)
        env.run_ready()
        assert.is_true(w3.done)
        assert.is_true(w3.value.committed)
        assert.is_nil(env.db.pending["100001"])

        -- 迟到的 load_player 恢复：虽然 pending 已空，但 loading_players 捕获并发写入，拒绝返回旧文档
        env.fake_wakeup(load_gate)
        env.run_ready()
        assert.is_true(race_res.done)
        assert.is_false(race_res.value.ok)
        assert.are.equal("busy", race_res.value.status)
        assert.are.equal("concurrent_write", race_res.value.reason)
        assert.is_nil(env.db.loading_players["100001"])
    end)

    it("可恢复故障保留待写数据与原 seq 退避重试，整批仅执行一次 BSON 编码并在重试间复用", function()
        local env = make_db_env({
            docs = {
                ["100001"] = { player_id = "100001", _save_seq = 10, modules = { demo = { echo_count = 10 } } },
            },
        })
        finally(function()
            env.scope:restore()
        end)

        local ctx = { source = 0, session = 0 }
        local attempt_seqs = {}
        local fault_step = 0
        env.set_mongo_handler(function(entry)
            attempt_seqs[#attempt_seqs + 1] = entry.u["$set"]._save_seq
            fault_step = fault_step + 1
            if fault_step == 1 then
                error("socketchannel broken pipe")
            elseif fault_step == 2 then
                return true, { ok = 1, writeErrors = { { code = 10107, errmsg = "not primary" } } }
            elseif fault_step == 3 then
                return true, { ok = 1, n = 1, writeConcernError = { code = 64, errmsg = "wtimeout" } }
            end
            return false
        end)

        env.reset_encode_count()
        assert.is_true(
            env.db:save_player(ctx, "100001", 11, { ["$set"] = { ["modules.demo.echo_count"] = 11 } }, false).ok
        )
        assert.is_true(
            env.db:save_player(ctx, "100001", 12, { ["$set"] = { ["modules.demo.echo_count"] = 12 } }, false).ok
        )
        -- 两批入队阶段各编码一次，后续 4 次重试与写入绝不重复编码
        assert.are.equal(2, env.get_encode_count())

        -- 第 1 次尝试抛 socket error，进入 0.5s 退避
        env.run_ready()
        assert.are.equal(1, env.db.write_failures.recoverable)
        assert.are.equal(10, env.docs["100001"].modules.demo.echo_count)
        assert.are.equal("busy", env.db:load_player(ctx, "100001").status)

        -- 推进 0.5s：第 2 次返回 10107，进入 1.0s 退避
        env.advance(50)
        assert.are.equal(2, env.db.write_failures.recoverable)

        -- 推进 1.0s：第 3 次返回 writeConcernError，进入 2.0s 退避
        env.advance(100)
        assert.are.equal(3, env.db.write_failures.recoverable)

        -- 推进 2.0s：第 4 次成功落库批 1（seq=11），紧接着落库批 2（seq=12）
        env.advance(200)
        assert.are.equal(12, env.docs["100001"].modules.demo.echo_count)
        assert.are.equal(12, env.docs["100001"]._save_seq)
        assert.is_nil(env.db.pending["100001"])
        assert.are.same({ 11, 11, 11, 11, 12 }, attempt_seqs)
        assert.are.equal(2, env.get_encode_count())
    end)

    it("flush_player 精确等待前序异步待写批次落库、超时返回 unknown、隔离队列返回 failed", function()
        local env = make_db_env({
            docs = {
                ["100001"] = { player_id = "100001", _save_seq = 0, modules = { demo = { echo_count = 0 } } },
            },
        })
        finally(function()
            env.scope:restore()
        end)

        local ctx = { source = 0, session = 0 }

        -- 1. 无待写批次时直接返回 committed
        local empty_f = env.db:flush_player(ctx, "100001")
        assert.is_true(empty_f.ok)
        assert.is_true(empty_f.accepted)
        assert.is_true(empty_f.committed)
        assert.are.equal("committed", empty_f.status)

        -- 2. 异步写入故障滞留时：flush_player 等待超时返回 unknown，恢复后第二次 flush_player 等待落库并返回 committed
        local db_down = true
        env.set_mongo_handler(function()
            if db_down then
                error("transient network error")
            end
            return false
        end)
        local r_async = env.db:save_player(ctx, "100001", 1, { ["$set"] = { ["modules.demo.echo_count"] = 5 } }, false)
        assert.is_true(r_async.accepted)
        assert.is_false(r_async.committed)

        local f_timeout = env.spawn(function()
            return env.db:flush_player(ctx, "100001", { wait_timeout_sec = 0.2 })
        end)
        env.run_ready()
        env.advance(25)
        assert.is_true(f_timeout.done)
        assert.is_false(f_timeout.value.ok)
        assert.is_true(f_timeout.value.accepted)
        assert.is_false(f_timeout.value.committed)
        assert.are.equal("unknown", f_timeout.value.status)

        local f_wait = env.spawn(function()
            return env.db:flush_player(ctx, "100001", { wait_timeout_sec = 3.0 })
        end)
        env.run_ready()
        assert.is_nil(f_wait.done)

        db_down = false
        env.advance(200)
        assert.is_true(f_wait.done)
        assert.is_true(f_wait.value.ok)
        assert.is_true(f_wait.value.committed)
        assert.are.equal("committed", f_wait.value.status)
        assert.are.equal(5, env.docs["100001"].modules.demo.echo_count)

        -- 3. 确定性隔离队列时 flush_player 返回 failed(player_isolated, accepted=true, committed=false)
        env.db:save_player(ctx, "missing_pid", 1, { ["$set"] = { ["modules.demo.echo_count"] = 1 } }, false)
        env.run_ready()
        local f_iso = env.db:flush_player(ctx, "missing_pid")
        assert.is_false(f_iso.ok)
        assert.is_true(f_iso.accepted)
        assert.is_false(f_iso.committed)
        assert.are.equal("failed", f_iso.status)
        assert.are.equal("player_isolated", f_iso.reason)
    end)

    it("改名批次 conflict_reject+no_retry 撞 E11000 不隔离队列、有待写时快速拒绝 busy、瞬态故障不入重试队列", function()
        local env = make_db_env({
            docs = {
                ["100001"] = { player_id = "100001", name = "OldName", _save_seq = 1, modules = { demo = { echo_count = 1 } } },
            },
        })
        finally(function()
            env.scope:restore()
        end)

        local ctx = { source = 0, session = 0 }

        -- 1. E11000 冲突直接返回 failed(duplicate_key)，绝不隔离队列，后续正常存档立即可写
        env.set_mongo_handler(function(entry)
            if entry.u["$set"].name == "TakenName" then
                return true, { ok = 1, writeErrors = { { code = 11000, errmsg = "E11000 duplicate key" } } }
            end
            return false
        end)
        local ren_res = env.spawn(function()
            return env.db:save_player(
                ctx,
                "100001",
                2,
                { ["$set"] = { name = "TakenName" } },
                true,
                { conflict_reject = true, no_retry = true }
            )
        end)
        env.run_ready()
        assert.is_true(ren_res.done)
        assert.is_false(ren_res.value.ok)
        assert.is_false(ren_res.value.accepted)
        assert.is_false(ren_res.value.committed)
        assert.are.equal("failed", ren_res.value.status)
        assert.are.equal("duplicate_key", ren_res.value.reason)
        assert.are.equal(11000, ren_res.value.code)
        assert.are.equal(0, env.db.isolated_player_count)
        assert.is_nil(env.db.pending["100001"])

        local normal_res = env.spawn(function()
            return env.db:save_player(ctx, "100001", 2, { ["$set"] = { ["modules.demo.echo_count"] = 2 } }, true)
        end)
        env.run_ready()
        assert.is_true(normal_res.done)
        assert.is_true(normal_res.value.ok)
        assert.is_true(normal_res.value.committed)
        assert.are.equal("committed", normal_res.value.status)
        assert.are.equal(2, env.docs["100001"].modules.demo.echo_count)

        -- 2. no_retry 遭遇网络断连：立刻弹出并返回 unknown(accepted=false)，不滞留重试队列
        env.set_mongo_handler(function()
            error("connection reset by peer")
        end)
        local unk_res = env.spawn(function()
            return env.db:save_player(
                ctx,
                "100001",
                3,
                { ["$set"] = { name = "NetDropName" } },
                true,
                { conflict_reject = true, no_retry = true }
            )
        end)
        env.run_ready()
        assert.is_true(unk_res.done)
        assert.is_false(unk_res.value.ok)
        assert.are.equal("unknown", unk_res.value.status)
        assert.is_false(unk_res.value.accepted)
        assert.is_false(unk_res.value.committed)
        assert.is_nil(env.db.pending["100001"])

        -- 3. 玩家存在待写队列时，改名直接快速失败返回 rejected(busy)，绝不排长队
        local block_db = true
        env.set_mongo_handler(function()
            if block_db then
                error("db still down")
            end
            return false
        end)
        assert.is_true(
            env.db:save_player(ctx, "100001", 3, { ["$set"] = { ["modules.demo.echo_count"] = 3 } }, false).ok
        )
        local busy_rename = env.db:save_player(
            ctx,
            "100001",
            4,
            { ["$set"] = { name = "ShouldRejectBusy" } },
            true,
            { conflict_reject = true, no_retry = true }
        )
        assert.is_false(busy_rename.ok)
        assert.is_false(busy_rename.accepted)
        assert.is_false(busy_rename.committed)
        assert.are.equal("rejected", busy_rename.status)
        assert.are.equal("busy", busy_rename.reason)

        -- 恢复数据库：前序普通批次成功落库，名字未变
        block_db = false
        env.advance(100)
        assert.are.equal(3, env.docs["100001"].modules.demo.echo_count)
        assert.are.equal("OldName", env.docs["100001"].name)
        assert.is_nil(env.db.pending["100001"])

        -- 4. 可重试批次 wait_commit 超时返回 unknown(accepted=true, committed=false)，Database 继续重试并恢复落库
        block_db = true
        local retry_wait = env.spawn(function()
            return env.db:save_player(
                ctx,
                "100001",
                4,
                { ["$set"] = { ["modules.demo.echo_count"] = 4 } },
                true,
                { wait_timeout_sec = 0.2 }
            )
        end)
        env.run_ready()
        env.advance(25)
        assert.is_true(retry_wait.done)
        assert.is_false(retry_wait.value.ok)
        assert.are.equal("unknown", retry_wait.value.status)
        assert.is_true(retry_wait.value.accepted)
        assert.is_false(retry_wait.value.committed)
        assert.is_not_nil(env.db.pending["100001"])

        block_db = false
        env.advance(100)
        assert.are.equal(4, env.docs["100001"].modules.demo.echo_count)
        assert.is_nil(env.db.pending["100001"])
    end)

    it("确定性异常隔离队列返回 accepted=true/committed=false 避免双层持有，容量上限与输入校验拒绝新接管", function()
        local env = make_db_env({
            docs = {
                ["100002"] = { player_id = "100002", _save_seq = 0, modules = { demo = { echo_count = 0 } } },
            },
        })
        finally(function()
            env.scope:restore()
        end)

        local ctx = { source = 0, session = 0 }

        -- 1. 输入校验拒绝非法参数、非法 seq、$inc、内部 _save_seq 与无法 BSON 编码的值
        assert.are.equal("invalid_player_id", env.db:save_player(ctx, "", 1, { ["$set"] = { a = 1 } }, false).reason)
        assert.are.equal("invalid_seq", env.db:save_player(ctx, "100002", 0, { ["$set"] = { a = 1 } }, false).reason)
        assert.are.equal(
            "invalid_update",
            env.db:save_player(ctx, "100002", 1, { ["$inc"] = { a = 1 } }, false).reason
        )
        assert.are.equal(
            "invalid_update",
            env.db:save_player(ctx, "100002", 1, { ["$set"] = { _save_seq = 9 } }, false).reason
        )
        assert.are.equal(
            "bson_encode_failed",
            env.db:save_player(ctx, "100002", 1, { ["$set"] = { __bad_bson = true } }, false).reason
        )

        -- 2. 目标玩家文档不存在（n == 0 确定性异常）：隔离 100001 队列并告警，返回 accepted=true, committed=false, status="failed"
        local iso_w1 = env.spawn(function()
            return env.db:save_player(ctx, "100001", 1, { ["$set"] = { ["modules.demo.echo_count"] = 1 } }, true)
        end)
        env.run_ready()
        assert.is_true(iso_w1.done)
        assert.is_false(iso_w1.value.ok)
        assert.is_true(iso_w1.value.accepted)
        assert.is_false(iso_w1.value.committed)
        assert.are.equal("failed", iso_w1.value.status)
        assert.are.equal("deterministic_error", iso_w1.value.reason)
        assert.are.equal(1, env.db.isolated_player_count)
        assert.are.equal(1, env.db.write_failures.deterministic)

        local rej_iso = env.db:save_player(ctx, "100001", 2, { ["$set"] = { ["modules.demo.echo_count"] = 2 } }, false)
        assert.is_false(rej_iso.ok)
        assert.is_false(rej_iso.accepted)
        assert.are.equal("rejected", rej_iso.status)
        assert.are.equal("player_isolated", rej_iso.reason)

        local load_iso = env.db:load_player(ctx, "100001")
        assert.is_false(load_iso.ok)
        assert.are.equal("busy", load_iso.status)
        assert.are.equal("isolated", load_iso.reason)

        local saw_iso_alert = false
        for i = 1, #env.alerts do
            if env.alerts[i].action == "player_save_isolated" then
                saw_iso_alert = true
            end
        end
        assert.is_true(saw_iso_alert)

        -- 3. 容量上限限制接管并告警，不丢弃已入队数据
        env.set_mongo_handler(function()
            error("db offline")
        end)
        env.db.max_pending_bytes = 200
        assert.is_true(
            env.db:save_player(ctx, "100002", 1, { ["$set"] = { payload = string.rep("a", 120) } }, false).ok
        )
        local cap_rej = env.db:save_player(ctx, "100002", 2, { ["$set"] = { payload = string.rep("b", 120) } }, false)
        assert.is_false(cap_rej.ok)
        assert.is_false(cap_rej.accepted)
        assert.are.equal("rejected", cap_rej.status)
        assert.are.equal("capacity_limit", cap_rej.reason)

        -- 4. 校验全部 6 组 Prometheus 监控指标
        env.advance(100)
        local families = env.db:metrics("database")
        local text = Metrics.render(families)
        assert.matches("database_pending_players", text)
        assert.matches("database_pending_batches", text)
        assert.matches("database_pending_bytes", text)
        assert.matches("database_pending_oldest_wait_seconds", text)
        assert.matches("database_isolated_players", text)
        assert.matches('database_write_failures_total{kind="recoverable",service="database"}', text)
        assert.matches('database_write_failures_total{kind="deterministic",service="database"}', text)
        assert.matches('database_write_failures_total{kind="rejected",service="database"}', text)
        assert.are.equal(2, env.db.pending_player_count)
        assert.are.equal(1, env.db.isolated_player_count)
    end)

    it("Database:close() 在数据库不可用时低频等待并定期告警，恢复后自动排空落库并返回 true；存在隔离队列返回 false", function()
        local env = make_db_env({
            docs = {
                ["100001"] = { player_id = "100001", _save_seq = 0, modules = { demo = { echo_count = 0 } } },
            },
        })
        finally(function()
            env.scope:restore()
        end)

        local ctx = { source = 0, session = 0 }
        local db_down = true
        env.set_mongo_handler(function()
            if db_down then
                error("mongo unreachable")
            end
            return false
        end)

        env.db.shutdown_log_interval_sec = 0.5
        assert.is_true(
            env.db:save_player(ctx, "100001", 1, { ["$set"] = { ["modules.demo.echo_count"] = 77 } }, false).ok
        )
        assert.is_true(
            env.db:save_player(ctx, "100001", 2, { ["$set"] = { ["modules.demo.echo_count"] = 88 } }, false).ok
        )
        env.run_ready()

        -- 发起 close()：由于 DB 不可用，必须挂起等待，不丢弃存档，不断开连接
        local close_res = env.spawn(function()
            return env.db:close()
        end)
        env.run_ready()
        assert.is_nil(close_res.done)
        assert.is_false(env.is_disconnected())

        -- 推进 1.1s：期间持续输出 shutdown_drain_waiting 告警且保持挂起
        env.advance(110)
        assert.is_nil(close_res.done)
        local drain_alerts = 0
        for i = 1, #env.alerts do
            if env.alerts[i].action == "shutdown_drain_waiting" then
                drain_alerts = drain_alerts + 1
            end
        end
        assert.is_true(drain_alerts >= 2)
        assert.is_false(env.is_disconnected())

        -- MongoDB 恢复：两批按序落库，close() 在下一轮检查排空后断开并返回 true
        db_down = false
        env.advance(400)
        assert.is_true(close_res.done)
        assert.is_true(close_res.value)
        assert.is_true(env.is_disconnected())
        assert.are.equal(88, env.docs["100001"].modules.demo.echo_count)
        assert.are.equal(2, env.docs["100001"]._save_seq)

        -- 另一实例存在确定性隔离队列时，close() 不静默丢档，告警并返回 false
        local env2 = make_db_env()
        finally(function()
            env2.scope:restore()
        end)
        env2.db:save_player(ctx, "missing_pid", 1, { ["$set"] = { ["modules.demo.echo_count"] = 1 } }, false)
        env2.run_ready()
        assert.are.equal(1, env2.db.isolated_player_count)
        assert.is_false(env2.db:close())
        assert.is_false(env2.is_disconnected())
        local saw_iso_close = false
        for i = 1, #env2.alerts do
            if env2.alerts[i].action == "shutdown_isolated_pending" then
                saw_iso_close = true
            end
        end
        assert.is_true(saw_iso_close)
    end)
end)
