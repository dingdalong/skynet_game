local bson_ok, real_bson = pcall(require, "bson")
local cjson = require("cjson.safe")
local Metrics = require("helper.metrics")
local Scope = require("testkit.modules")

---检查 MongoDB 更新文档是否存在父子前缀冲突或同路径重复（触发 40 号错误）。
---@param update table
---@return string? conflict_msg
local function find_path_conflict(update)
    local paths = {}
    local seen = {}
    for _, op in ipairs({ "$set", "$unset" }) do
        local payload = update[op]
        if type(payload) == "table" then
            for path in pairs(payload) do
                if seen[path] then
                    return "Updating the path '" .. tostring(path) .. "' would create a conflict"
                end
                seen[path] = true
                paths[#paths + 1] = path
            end
        end
    end
    table.sort(paths)
    for i = 1, #paths do
        local a = paths[i]
        local prefix = a .. "."
        local plen = #prefix
        for j = i + 1, #paths do
            local b = paths[j]
            if b:sub(1, plen) == prefix then
                return string.format("Updating the path '%s' would create a conflict at '%s'", b, a)
            end
        end
    end
    return nil
end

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
    local audits = {}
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
            local conflict = find_path_conflict(entry.u)
            if conflict ~= nil then
                return { ok = 1, writeErrors = { { code = 40, errmsg = conflict } } }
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
            error = function(line)
                if type(line) == "string" and line:sub(1, 8) == "[audit] " then
                    local decoded = assert(cjson.decode(line:sub(9)), "invalid audit json: " .. line)
                    audits[#audits + 1] = decoded
                end
            end,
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
                elseif type(doc) == "table" and type(doc._fake_bytes) == "number" then
                    size = doc._fake_bytes
                end
                return setmetatable({ encoded = table.deep_copy(doc), _size = size }, {
                    __len = function(t)
                        return t._size
                    end,
                })
            end,
            decode = function(encoded_doc)
                assert(type(encoded_doc) == "table" and type(encoded_doc.encoded) == "table", "invalid encoded bson")
                return table.deep_copy(encoded_doc.encoded)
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
        ["game.audit"] = false,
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
        audits = audits,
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
            data = { account = "a1" },
            modules = { demo = { echo_count = 0 } },
        }))
        assert.are.equal(1, env.db:insert(ctx, "players", {
            player_id = "100002",
            data = { account = "a2" },
            modules = { demo = { echo_count = 0 } },
        }))
        assert.are.equal(0, env.docs["100001"]._save_seq)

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

        local r2 = env.db:save_player(ctx, "100001", 2, { ["$set"] = { ["modules.demo.echo_count"] = 2 } }, false)
        assert.is_true(r2.ok)

        local r_p2 = env.db:save_player(ctx, "100002", 1, { ["$set"] = { ["modules.demo.echo_count"] = 99 } }, false)
        assert.is_true(r_p2.ok)

        env.run_ready()
        assert.is_thread(p1_gate)
        assert.are.equal(99, env.docs["100002"].modules.demo.echo_count)
        assert.are.equal(1, env.docs["100002"]._save_seq)

        local load_busy = env.db:load_player(ctx, "100001")
        assert.is_false(load_busy.ok)
        assert.are.equal("busy", load_busy.status)
        assert.are.equal("pending_write", load_busy.reason)

        local load_p2 = env.db:load_player(ctx, "100002")
        assert.is_true(load_p2.ok)
        assert.are.equal(99, load_p2.doc.modules.demo.echo_count)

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

        local p1_writes = {}
        for i = 1, #env.update_log do
            if env.update_log[i].player_id == "100001" then
                p1_writes[#p1_writes + 1] = env.update_log[i]
            end
        end
        assert.are.equal(2, #p1_writes)
        assert.are.equal(1, p1_writes[1].u["$set"]._save_seq)
        assert.are.same({ w = "majority", j = true, wtimeout = 10000 }, p1_writes[1].wc)
        assert.are.equal(2, p1_writes[2].u["$set"]._save_seq)
        assert.are.equal(2, p1_writes[2].q["$or"][2]._save_seq["$lte"])

        -- 读盘让出期间有新写入完成并清空 pending，迟到的 load_player 仍必须返回 busy(concurrent_write)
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

        local w3 = env.spawn(function()
            return env.db:save_player(ctx, "100001", 3, { ["$set"] = { ["modules.demo.echo_count"] = 3 } }, true)
        end)
        env.run_ready()
        assert.is_true(w3.done)
        assert.is_true(w3.value.committed)
        assert.is_nil(env.db.pending["100001"])

        env.fake_wakeup(load_gate)
        env.run_ready()
        assert.is_true(race_res.done)
        assert.is_false(race_res.value.ok)
        assert.are.equal("busy", race_res.value.status)
        assert.are.equal("concurrent_write", race_res.value.reason)
        assert.is_nil(env.db.loading_players["100001"])
    end)

    it("可恢复故障与未列出的未知错误码一律按可恢复退避重试并告警，单批仅 BSON 编码一次并在重试间复用", function()
        local env = make_db_env({
            docs = {
                ["100001"] = {
                    player_id = "100001",
                    _save_seq = 10,
                    data = { account = "a1" },
                    modules = { demo = { echo_count = 10 } },
                },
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
                -- 未列出的未知错误码（例如 99999）必须按可恢复故障重试并告警，绝不误丢弃
                return true, { ok = 1, writeErrors = { { code = 99999, errmsg = "unknown transient code" } } }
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
        assert.are.equal(2, env.get_encode_count())

        env.run_ready()
        assert.are.equal(1, env.db.write_failures.recoverable)
        assert.are.equal(10, env.docs["100001"].modules.demo.echo_count)
        assert.are.equal("busy", env.db:load_player(ctx, "100001").status)

        env.advance(50)
        assert.are.equal(2, env.db.write_failures.recoverable)
        assert.are.equal(0, env.db.write_failures.deterministic)

        env.advance(100)
        assert.are.equal(3, env.db.write_failures.recoverable)

        env.advance(200)
        assert.are.equal(12, env.docs["100001"].modules.demo.echo_count)
        assert.are.equal(12, env.docs["100001"]._save_seq)
        assert.is_nil(env.db.pending["100001"])
        assert.are.same({ 11, 11, 11, 11, 12 }, attempt_seqs)
        assert.are.equal(2, env.get_encode_count())
    end)

    it("flush_player 精确等待前序异步待写批次落库、超时返回 unknown", function()
        local env = make_db_env({
            docs = {
                ["100001"] = {
                    player_id = "100001",
                    _save_seq = 0,
                    data = { account = "a1" },
                    modules = { demo = { echo_count = 0 } },
                },
            },
        })
        finally(function()
            env.scope:restore()
        end)

        local ctx = { source = 0, session = 0 }

        local empty_f = env.db:flush_player(ctx, "100001")
        assert.is_true(empty_f.ok)
        assert.is_true(empty_f.committed)
        assert.are.equal("committed", empty_f.status)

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
        assert.are.equal(5, env.docs["100001"].modules.demo.echo_count)
    end)

    it("确定性数据错误（含 40 号路径冲突与未匹配）审计原文并告警后丢弃本批、继续后续写入，超阈值仅记路径，不阻断登录与关服", function()
        local env = make_db_env({
            docs = {
                ["100002"] = {
                    player_id = "100002",
                    _save_seq = 0,
                    data = { account = "a2" },
                    modules = { demo = { echo_count = 0 } },
                },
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

        -- 2. 路径冲突触发 MongoDB 40 号确定性错误：审计原文并告警后丢弃批 1（含 signature/cookie/secret 原样保留），紧接着正常落库批 2，不隔离、不阻断重登
        local w_conflict = env.spawn(function()
            return env.db:save_player(ctx, "100002", 1, {
                ["$set"] = {
                    ["modules.demo.echo_count"] = 1,
                    ["modules.profile.signature"] = "我爱冒险",
                    ["modules.bag.items.cookie"] = 5,
                    ["modules.guild.secret"] = "club-motto",
                },
                ["$unset"] = { ["modules.demo"] = true },
            }, true)
        end)
        local w_after = env.spawn(function()
            return env.db:save_player(ctx, "100002", 2, {
                ["$set"] = { ["modules.demo.echo_count"] = 22 },
            }, true)
        end)
        env.run_ready()

        assert.is_true(w_conflict.done)
        assert.is_false(w_conflict.value.ok)
        assert.is_true(w_conflict.value.accepted)
        assert.is_false(w_conflict.value.committed)
        assert.are.equal("failed", w_conflict.value.status)
        assert.are.equal("deterministic_error", w_conflict.value.reason)
        assert.are.equal(40, w_conflict.value.code)

        assert.is_true(w_after.done)
        assert.is_true(w_after.value.ok)
        assert.is_true(w_after.value.committed)
        assert.are.equal(22, env.docs["100002"].modules.demo.echo_count)
        assert.are.equal(2, env.docs["100002"]._save_seq)
        assert.is_nil(env.db.pending["100002"])

        -- 重登读取完全正常
        local load_ok = env.db:load_player(ctx, "100002")
        assert.is_true(load_ok.ok)
        assert.are.equal(22, load_ok.doc.modules.demo.echo_count)

        -- 核对完整原文已进 player_save_dropped 审计并触发告警（真实 game.audit.emit 不得脱敏存档字段）
        assert.are.equal(1, #env.audits)
        assert.are.equal("player_save_dropped", env.audits[1].event)
        assert.are.equal("100002", env.audits[1].fields.player_id)
        assert.are.equal(1, env.audits[1].fields.seq)
        assert.are.equal(40, env.audits[1].fields.code)
        assert.are.equal(1, env.audits[1].fields.update["$set"]["modules.demo.echo_count"])
        assert.are.equal("我爱冒险", env.audits[1].fields.update["$set"]["modules.profile.signature"])
        assert.are.equal(5, env.audits[1].fields.update["$set"]["modules.bag.items.cookie"])
        assert.are.equal("club-motto", env.audits[1].fields.update["$set"]["modules.guild.secret"])
        assert.is_true(env.audits[1].fields.update["$unset"]["modules.demo"])
        assert.are.equal("player_save_dropped", env.alerts[#env.alerts].action)

        -- 3. 原文超过 audit_max_bytes（默认 1MB）时，审计只记字段路径和大小，不打整份 payload；
        -- 同时验证旧版本 MongoDB 更新超 16MB 返回的 17419 也被识别为确定性错误并丢弃
        env.db.audit_max_bytes = 100
        env.set_mongo_handler(function()
            return true, {
                ok = 1,
                writeErrors = { { code = 17419, errmsg = "Resulting document after update is larger than 16777216" } },
            }
        end)
        local w_big_drop = env.spawn(function()
            return env.db:save_player(ctx, "100002", 3, {
                ["$set"] = { payload = string.rep("x", 150) },
                ["$unset"] = { ["data.old_flag"] = true },
            }, true)
        end)
        env.run_ready()
        assert.is_true(w_big_drop.done)
        assert.are.equal("failed", w_big_drop.value.status)
        assert.are.equal(17419, w_big_drop.value.code)
        assert.is_nil(env.db.pending["100002"])

        local big_audit = env.audits[#env.audits]
        assert.are.equal("player_save_dropped", big_audit.event)
        assert.are.equal(17419, big_audit.fields.code)
        assert.is_true(big_audit.fields.truncated)
        assert.is_nil(big_audit.fields.update)
        assert.are.equal(150, big_audit.fields.bytes)
        assert.are.same({ "_save_seq", "payload" }, big_audit.fields.paths.set)
        assert.are.same({ "data.old_flag" }, big_audit.fields.paths.unset)

        -- 4. 文档未匹配同样按确定性错误审计丢弃，随后容量上限限制接管并告警，指标清单不含 database_isolated_players
        env.set_mongo_handler(nil)
        local w_missing = env.spawn(function()
            return env.db:save_player(ctx, "missing_pid", 1, { ["$set"] = { a = 1 } }, true)
        end)
        env.run_ready()
        assert.is_true(w_missing.done)
        assert.are.equal("failed", w_missing.value.status)
        assert.are.equal("deterministic_error", w_missing.value.reason)
        assert.matches("player_doc_not_matched", w_missing.value.error)
        assert.is_nil(env.db.pending["missing_pid"])

        env.set_mongo_handler(function()
            error("db offline")
        end)
        env.db.max_pending_bytes = 200
        assert.is_true(
            env.db:save_player(ctx, "100002", 4, { ["$set"] = { payload = string.rep("a", 120) } }, false).ok
        )
        local cap_rej = env.db:save_player(ctx, "100002", 5, { ["$set"] = { payload = string.rep("b", 120) } }, false)
        assert.is_false(cap_rej.ok)
        assert.are.equal("rejected", cap_rej.status)
        assert.are.equal("capacity_limit", cap_rej.reason)

        env.advance(100)
        local load_res = env.db:load_player(ctx, "100001")
        assert.is_true(load_res.ok)
        local families = env.db:metrics("database")
        local by_name = {}
        for _, f in ipairs(families) do
            by_name[f.name] = f
        end
        assert.are.equal("histogram", by_name.database_player_write_duration_seconds.type)
        assert.are.equal("histogram", by_name.database_player_load_duration_seconds.type)
        assert.is_true(by_name.database_player_write_duration_seconds.samples[1].count >= 1)
        assert.is_true(by_name.database_player_load_duration_seconds.samples[1].count >= 1)
        local text = Metrics.render(families)
        assert.matches("database_pending_players", text)
        assert.matches("database_pending_batches", text)
        assert.matches("database_pending_bytes", text)
        assert.matches("database_pending_oldest_wait_seconds", text)
        assert.is_nil(text:find("database_isolated_players", 1, true))
        assert.matches('database_write_failures_total{kind="recoverable",service="database"}', text)
        assert.matches('database_write_failures_total{kind="deterministic",service="database"}', text)
        assert.matches('database_write_failures_total{kind="rejected",service="database"}', text)
        assert.is_truthy(text:find("# TYPE database_player_write_duration_seconds histogram", 1, true))
        assert.is_truthy(text:find("# TYPE database_player_load_duration_seconds histogram", 1, true))
        assert.is_truthy(text:find('database_player_write_duration_seconds_bucket{service="database",le="+Inf"}', 1, true))
        assert.is_truthy(text:find('database_player_load_duration_seconds_count{service="database"}', 1, true))
    end)

    it("save_player 与 load_player 耗时直方图按真实耗时落桶并累加 sum", function()
        local env = make_db_env({
            docs = {
                ["100010"] = { player_id = "100010", _save_seq = 0, data = { gold = 1 } },
            },
        })
        finally(function()
            env.scope:restore()
        end)

        env.set_find_hook(function()
            env.advance(5) -- 50ms
        end)
        env.set_mongo_handler(function()
            env.advance(3) -- 30ms
            return false
        end)

        local ctx = { source = 1, session = 1 }
        assert.is_true(env.db:load_player(ctx, "100010").ok)
        local save_job = env.spawn(function()
            return env.db:save_player(ctx, "100010", 1, { ["$set"] = { ["data.gold"] = 2 } }, true)
        end)
        env.run_ready()
        assert.is_true(save_job.done)
        assert.is_true(save_job.value.ok)

        local families = env.db:metrics("database")
        local by_name = {}
        for _, f in ipairs(families) do
            by_name[f.name] = f
        end
        local load_s = by_name.database_player_load_duration_seconds.samples[1]
        local write_s = by_name.database_player_write_duration_seconds.samples[1]
        assert.are.equal(1, load_s.count)
        assert.is_true(math.abs(load_s.sum - 0.05) < 1e-6)
        assert.are.equal(1, write_s.count)
        assert.is_true(math.abs(write_s.sum - 0.03) < 1e-6)
    end)

    it("load_player 读盘后估算文档体积：超过 1MB 记警告，超过 4MB 上报告警且不阻塞登录", function()
        local env = make_db_env({
            docs = {
                ["warn_pid"] = {
                    player_id = "warn_pid",
                    _save_seq = 0,
                    _fake_bytes = 2 * 1024 * 1024,
                    data = {},
                    modules = {},
                },
                ["alert_pid"] = {
                    player_id = "alert_pid",
                    _save_seq = 0,
                    _fake_bytes = 5 * 1024 * 1024,
                    data = {},
                    modules = {},
                },
            },
        })
        finally(function()
            env.scope:restore()
        end)

        local ctx = { source = 0, session = 0 }
        local r_warn = env.db:load_player(ctx, "warn_pid")
        assert.is_true(r_warn.ok)
        assert.are.equal(0, #env.alerts)
        local saw_warn = false
        for i = 1, #env.logs do
            if env.logs[i].level == "warn" and env.logs[i].args[2] == "player_doc_large" then
                saw_warn = true
            end
        end
        assert.is_true(saw_warn)

        local r_alert = env.db:load_player(ctx, "alert_pid")
        assert.is_true(r_alert.ok)
        assert.are.equal(1, #env.alerts)
        assert.are.equal("player_doc_oversized", env.alerts[1].action)
    end)

    it("Database:close() 在数据库不可用时低频等待并定期告警，恢复后自动排空落库并返回 true；确定性错误不阻止关服", function()
        local env = make_db_env({
            docs = {
                ["100001"] = {
                    player_id = "100001",
                    _save_seq = 0,
                    data = { account = "a1" },
                    modules = { demo = { echo_count = 0 } },
                },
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
        -- 混入一个目标不存在的确定性失败批次：恢复后审计丢弃，不影响正常关服
        assert.is_true(
            env.db:save_player(ctx, "missing_pid", 1, { ["$set"] = { ["modules.demo.echo_count"] = 1 } }, false).ok
        )
        env.run_ready()

        local close_res = env.spawn(function()
            return env.db:close()
        end)
        env.run_ready()
        assert.is_nil(close_res.done)
        assert.is_false(env.is_disconnected())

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

        db_down = false
        env.advance(400)
        assert.is_true(close_res.done)
        assert.is_true(close_res.value)
        assert.is_true(env.is_disconnected())
        assert.are.equal(88, env.docs["100001"].modules.demo.echo_count)
        assert.are.equal(2, env.docs["100001"]._save_seq)
        assert.are.equal(0, env.db.pending_player_count)
    end)
end)
