local lfs = require("lfs")
local base_error = require("base_error")
local Scope = require("testkit.modules")
local Uuid = require("game.uuid")
local Quota = require("game.quota")
local Cooldown = require("game.cooldown")
local calendar = require("game.calendar")
local clock = require("game.clock")
local server_meta = require("game.server_meta")
local datatable = require("game.datatable")
local Condition = require("game.condition")
local ItemUtil = require("game.item_util")
local Drop = require("game.drop")
local Mail = require("game.mail")
local Economy = require("game.economy")
local EventBus = require("helper.event_bus")

local function make_temp_dir(prefix)
    local path = string.format("/tmp/%s_%d_%d", prefix, os.time(), math.random(100000, 999999))
    assert(lfs.mkdir(path))
    return path
end

local function write_text(path, content)
    local f <close> = assert(io.open(path, "wb"))
    assert(f:write(content))
end

local function rm_rf(dir)
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            os.remove(dir .. "/" .. entry)
        end
    end
    lfs.rmdir(dir)
end

describe("Phase 1 玩法核心基础包", function()
    after_each(function()
        clock.reset()
        server_meta.reset()
        datatable.reset()
        Uuid.reset()
    end)

    it("game.uuid 与 .uuid_mgr：节点名永久固定编号、重启等下一秒零撞号、批取单次 RPC、耗尽等下一秒与解码越界拒绝", function()
        local wall = 1710000000
        local counters_col = {}
        local db_find_calls = 0
        local db_inc_calls = 0
        local alerts = {}

        local fake_db_rpc = {
            call = function(_addr, cmd, col, filter)
                assert.are.equal("find_one", cmd)
                assert.are.equal("counters", col)
                db_find_calls = db_find_calls + 1
                local doc = counters_col[filter._id]
                return base_error.succ, doc and table.deep_copy(doc) or nil
            end,
            call_no_timeout = function(_addr, cmd, col, req)
                assert.are.equal("find_and_modify", cmd)
                assert.are.equal("counters", col)
                local id = req.query._id
                if req.update["$inc"] then
                    db_inc_calls = db_inc_calls + 1
                    local doc = counters_col[id] or { _id = id, next_id = 0 }
                    doc.next_id = doc.next_id + req.update["$inc"].next_id
                    counters_col[id] = doc
                    return base_error.succ, table.deep_copy(doc)
                end
                if req.update["$setOnInsert"] then
                    if counters_col[id] ~= nil then
                        return base_error.succ, table.deep_copy(counters_col[id]), { updatedExisting = true }
                    end
                    counters_col[id] = table.deep_copy(req.update["$setOnInsert"])
                    return base_error.succ,
                        table.deep_copy(counters_col[id]),
                        { updatedExisting = false, upserted = id }
                end
                error("unexpected find_and_modify update")
            end,
        }
        local fake_alert = {
            emit = function(tag, action, msg, meta)
                alerts[#alerts + 1] = { tag = tag, action = action, msg = msg, meta = meta }
            end,
        }

        -- 即使测试把逻辑时钟拨快 10 年，UUID 仍严格使用真实物理墙钟
        clock.set_offset(10 * 365 * 86400, "dev")

        local function make_coro_queue()
            local locked = false
            local waiters = {}
            return function(fn, ...)
                while locked do
                    local co = coroutine.running()
                    waiters[#waiters + 1] = co
                    coroutine.yield("queued")
                end
                locked = true
                local ok, r1, r2, r3 = xpcall(fn, debug.traceback, ...)
                locked = false
                if #waiters > 0 then
                    local next_co = table.remove(waiters, 1)
                    assert(coroutine.resume(next_co))
                end
                if not ok then
                    error(r1, 0)
                end
                return r1, r2, r3
            end
        end

        -- 0. 缺少 skynet.queue 且未注入 queue_factory 时必须直接失败，绝不无锁降级
        local g_no_queue = Uuid.new({
            node_name = "game_no_queue",
            rpc = fake_db_rpc,
            now_fn = function() return wall end,
            sleep_fn = function() wall = wall + 1 end,
        })
        assert.has_error(function()
            g_no_queue:init()
        end)

        -- 1. 不同稳定节点名分配不同固定编号（1, 2）；初始化必须等待进入下一个真实自然秒
        local init_sleeps = 0
        local g_node1 = Uuid.new({
            node_name = "game_1",
            rpc = fake_db_rpc,
            alert_mod = fake_alert,
            now_fn = function() return wall end,
            sleep_fn = function()
                init_sleeps = init_sleeps + 1
                wall = wall + 1
            end,
            queue_factory = make_coro_queue,
        })
        assert.are.equal(1, g_node1:init())
        assert.are.equal(1, init_sleeps)
        assert.are.equal(1710000001, wall) -- 已跨入下一自然秒
        assert.are.equal(1, db_inc_calls)

        local g_node2 = Uuid.new({
            node_name = "game_2",
            rpc = fake_db_rpc,
            alert_mod = fake_alert,
            now_fn = function() return wall end,
            sleep_fn = function() wall = wall + 1 end,
            queue_factory = make_coro_queue,
        })
        assert.are.equal(2, g_node2:init())
        assert.are.equal(2, db_inc_calls)

        -- 2. .uuid_mgr 启动即申请固定编号 + 从 etc.cfg 自动拼 <node.name>-<server_id> + 单取/批取仅 1 次本地 RPC
        local scope = Scope.new({
            ["uuid_mgr"] = false,
            ["skynet"] = { error = function() end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["etc.cfg"] = { node = { name = "game" }, server = { server_id = 7 } },
        })
        finally(function()
            scope:restore()
        end)

        local UuidMgrService = require("uuid_mgr")

        -- 2a. 未显式传 node_name 时自动从 etc.cfg 拼出 game-7，启动时即登记新编号 3
        local auto_svc = UuidMgrService:new()
        auto_svc:init({
            rpc = fake_db_rpc,
            alert_mod = fake_alert,
            now_fn = function() return wall end,
            sleep_fn = function() wall = wall + 1 end,
            queue_factory = make_coro_queue,
        })
        assert.are.equal("game-7", auto_svc.node_name)
        assert.are.equal(3, auto_svc.fix_id)
        assert.are.equal(3, auto_svc:info({}).fix_id)
        assert.are.equal(3, counters_col["uuid_node:game-7"].fix_id)

        -- 2b. 重启同名节点 game_1：启动即复用已有 fix_id = 1 且等入下一自然秒，不增加 uuid_node_seq 计数
        local mgr_sleeps = 0
        local mgr_pause_on_sleep = false
        local svc = UuidMgrService:new()
        local inc_before_restart = db_inc_calls
        local boot_sec_before = wall
        svc:init({
            node_name = "game_1",
            rpc = fake_db_rpc,
            alert_mod = fake_alert,
            now_fn = function() return wall end,
            sleep_fn = function()
                mgr_sleeps = mgr_sleeps + 1
                if mgr_pause_on_sleep then
                    coroutine.yield("waiting_next_sec")
                else
                    wall = wall + 1
                end
            end,
            queue_factory = make_coro_queue,
        })
        assert.are.equal("game_1", svc.node_name)
        assert.are.equal(1, svc.fix_id)                    -- 重启复用已有 fix_id = 1
        assert.are.equal(inc_before_restart, db_inc_calls) -- 重启零消耗新编号
        assert.are.equal(boot_sec_before + 1, wall)        -- 启动等入下一自然秒，彻底消除同秒重启撞号

        local mgr_rpc_calls = 0
        local fake_mgr_rpc = {
            call_no_timeout = function(addr, cmd, count)
                assert.are.equal(".uuid_mgr", addr)
                assert.are.equal("alloc_range", cmd)
                mgr_rpc_calls = mgr_rpc_calls + 1
                local ts, fid, start_seq = svc:alloc_range({}, count)
                return base_error.succ, ts, fid, start_seq
            end,
            call = function(addr, cmd)
                assert.are.equal(".uuid_mgr", addr)
                assert.are.equal("info", cmd)
                return base_error.succ, svc:info({})
            end,
        }
        Uuid.configure({ rpc = fake_mgr_rpc })

        local seen = {}
        local id1 = Uuid.gen()
        assert.are.equal(13, #id1)
        assert.are.equal(1, mgr_rpc_calls)
        local p1 = Uuid.split(id1)
        assert.are.equal(wall, p1.timestamp)
        assert.are.equal(1, p1.fix_id)
        assert.are.equal(0, p1.seq)
        assert.are.equal(id1, Uuid.encode_base32(p1.raw))
        seen[id1] = true

        -- 批取 50 个（Base32 与整数）：整批仅 1 次本地 RPC，运行期 0 DB 访问
        local find_before_gen = db_find_calls
        local batch = Uuid.gen(50)
        assert.are.equal(50, #batch)
        assert.are.equal(2, mgr_rpc_calls)
        for i = 1, #batch do
            assert.is_nil(seen[batch[i]])
            seen[batch[i]] = true
            assert.are.equal(1, Uuid.split(batch[i]).fix_id)
        end
        local num_batch = Uuid.gen_numbers(20)
        assert.are.equal(20, #num_batch)
        assert.are.equal(3, mgr_rpc_calls)
        for i = 1, #num_batch do
            local s = Uuid.encode_base32(num_batch[i])
            assert.is_nil(seen[s])
            seen[s] = true
        end
        assert.are.equal(find_before_gen, db_find_calls)
        assert.are.equal(inc_before_restart, db_inc_calls)

        -- 3. 当前秒序列耗尽 + 并发单取与批取：必须等待真实下一自然秒（严禁透支未来秒），并发排队零重号
        svc.generator.seq = Uuid.MAX_SEQ - 1 -- 仅剩最后 1 个槽位（seq = 131071）
        local last_slot = Uuid.gen()
        assert.are.equal(Uuid.MAX_SEQ, Uuid.split(last_slot).seq)
        assert.are.equal(wall, Uuid.split(last_slot).timestamp)
        seen[last_slot] = true

        local exhausted_sec = wall
        mgr_pause_on_sleep = true
        local co_batch_res, co_single_res = nil, nil
        local co1 = coroutine.create(function()
            co_batch_res = Uuid.gen(5)
        end)
        local co2 = coroutine.create(function()
            co_single_res = Uuid.gen()
        end)
        local ok1, tag1 = coroutine.resume(co1)
        assert.is_true(ok1)
        assert.are.equal("waiting_next_sec", tag1) -- 仍在 exhausted_sec 时绝不透支未来秒
        local ok2, tag2 = coroutine.resume(co2)
        assert.is_true(ok2)
        assert.are.equal("queued", tag2) -- 并发单取排入串行队列

        -- 真实物理秒推进 +1 后恢复：co1 与 co2 依次获得下一秒不重复编号
        wall = exhausted_sec + 1
        mgr_pause_on_sleep = false
        assert.is_true(coroutine.resume(co1))
        assert.are.equal("dead", coroutine.status(co1))
        assert.are.equal("dead", coroutine.status(co2))
        assert.are.equal(5, #co_batch_res)
        for i = 1, #co_batch_res do
            local parts = Uuid.split(co_batch_res[i])
            assert.are.equal(exhausted_sec + 1, parts.timestamp)
            assert.are.equal(i - 1, parts.seq)
            assert.is_nil(seen[co_batch_res[i]])
            seen[co_batch_res[i]] = true
        end
        local single_parts = Uuid.split(co_single_res)
        assert.are.equal(exhausted_sec + 1, single_parts.timestamp)
        assert.are.equal(5, single_parts.seq)
        assert.is_nil(seen[co_single_res])

        -- 4. 真实时钟回拨：小幅回拨告警并等待追平；大幅回拨（> 5s）告警并直接拒绝发号
        local alerts_before_rb = #alerts
        wall = wall - 2
        local id_after_small_rb = Uuid.gen()
        assert.is_true(#alerts > alerts_before_rb)
        assert.are.equal(exhausted_sec + 1, Uuid.split(id_after_small_rb).timestamp)

        alerts_before_rb = #alerts
        wall = wall - 30
        assert.error_matches(function()
            Uuid.gen()
        end, "时钟回拨")
        assert.is_true(#alerts > alerts_before_rb)
        wall = exhausted_sec + 2

        -- 5. 节点编号达到 65535 上限后再次登记新节点必须明确报错，绝不取模回绕为 0
        counters_col["uuid_node_seq"] = { _id = "uuid_node_seq", next_id = Uuid.MAX_FIX_ID }
        local g_overflow = Uuid.new({
            node_name = "game_overflow",
            rpc = fake_db_rpc,
            now_fn = function() return wall end,
            sleep_fn = function() wall = wall + 1 end,
            queue_factory = make_coro_queue,
        })
        assert.error_matches(function()
            g_overflow:init()
        end, "已耗尽")

        -- 6. S-12③：Base32 往返边界与首字符 > '7' 的 64 位有符号溢出拒绝
        local b0 = Uuid.encode_base32(0)
        local bmax = Uuid.encode_base32(math.maxinteger)
        assert.are.equal("0000000000000", b0)
        assert.are.equal("7ZZZZZZZZZZZZ", bmax)
        assert.are.equal(0, Uuid.decode_base32(b0))
        assert.are.equal(math.maxinteger, Uuid.decode_base32(bmax))
        assert.is_true(b0 < id1 and id1 < bmax)

        for _, bad_b32 in ipairs({ "8000000000000", "F000000000000", "G000000000000", "ZZZZZZZZZZZZZ", "zzzzzzzzzzzzz" }) do
            assert.error_matches(function()
                Uuid.decode_base32(bad_b32)
            end, "首字符超出")
            assert.error_matches(function()
                Uuid.split(bad_b32)
            end, "首字符超出")
        end

        local info = Uuid.info()
        assert.are.equal("game_1", info.node_name)
        assert.are.equal(1, info.fix_id)
        local families = svc:metrics("uuid_mgr")
        assert.are.equal(3, #families)
        assert.is_true(svc:close())
    end)

    it("game.quota 与 game.cooldown：日/周/月/永久惰性重置、安全防溢出、剪枝与 BSON 存档往返", function()
        local cal = { tz_offset_sec = 8 * 3600, reset_offset_sec = 5 * 3600 }
        -- 2024-01-31 06:00:00 +08:00
        local ts = calendar.parse_datetime("2024-01-31 06:00:00", cal)
        local q = Quota:new({
            calendar = cal,
            now_fn = function()
                return ts
            end,
        })

        assert.is_true(q:can_consume("shop_1", "daily", 3, 2))
        local ok1, used1 = q:consume("shop_1", "daily", 3, 2)
        assert.is_true(ok1)
        assert.are.equal(2, used1)
        assert.are.equal(1, q:remaining("shop_1", "daily", 3))
        local ok2, rem2 = q:consume("shop_1", "daily", 3, 2)
        assert.is_false(ok2)
        assert.are.equal(1, rem2)

        assert.is_true(q:consume("vip_pack", "monthly", 1, 1))
        assert.is_true(q:consume("first_buy", "permanent", 1, 1))

        -- 跨到次日次月 2024-02-01 05:00:00 +08:00：daily 与 monthly 自动惰性归零，permanent 保留
        ts = calendar.parse_datetime("2024-02-01 05:00:00", cal)
        assert.are.equal(0, q:get("shop_1", "daily"))
        assert.are.equal(0, q:get("vip_pack", "monthly"))
        assert.are.equal(1, q:get("first_buy", "permanent"))
        assert.are.equal(2, q:prune())

        local dumped = q:dump()
        local q2 = Quota:new({ calendar = cal, now_fn = function() return ts end })
        q2:load(dumped)
        assert.are.equal(1, q2:get("first_buy", "permanent"))

        -- Cooldown
        local cd = Cooldown:new({ now_fn = function() return ts end })
        assert.is_true(cd:is_ready("chat_world"))
        local ok_t, exp_at = cd:try_trigger("chat_world", 10)
        assert.is_true(ok_t)
        assert.are.equal(ts + 10, exp_at)
        assert.is_false(cd:is_ready("chat_world"))
        local ok_t2, rem_cd = cd:try_trigger("chat_world", 10)
        assert.is_false(ok_t2)
        assert.are.equal(10, rem_cd)

        ts = ts + 10
        assert.is_true(cd:is_ready("chat_world"))
        assert.are.equal(1, cd:prune())
    end)

    it("game.calendar / game.clock 组播全服务同步 / game.server_meta 动态开服时间（A 方案）", function()
        local cal = { tz_offset_sec = 8 * 3600, reset_offset_sec = 5 * 3600 }
        -- 闰年 2024-02-29 校验与 2023-02-29 拒绝
        local leap = calendar.parse_datetime("2024-02-29 06:00:00", cal)
        assert.are.equal(calendar.parse_datetime("2024-03-01 05:00:00", cal), calendar.next_month_start(leap, cal))
        assert.has_error(function()
            calendar.parse_datetime("2023-02-29 00:00:00", cal)
        end)

        local t1 = calendar.parse_datetime("2024-01-01 04:59:59", cal)
        local t2 = calendar.parse_datetime("2024-01-01 05:00:00", cal)
        assert.is_false(calendar.is_same_logic_day(t1, t2, cal))
        assert.is_false(calendar.is_same_logic_week(t1, t2, cal)) -- 2024-01-01 为周一
        assert.is_false(calendar.is_same_logic_month(t1, t2, cal))
        assert.are.equal(1, calendar.day_diff(t1, t2, cal))
        assert.are.equal(calendar.parse_datetime("2024-01-08 05:00:00", cal), calendar.next_week_start(t2, cal))

        -- A 方案开服时间 + 组播同步
        local dc_store = {}
        local mc_subs = {}
        local next_ch = 10
        local mock_mc = {
            new = function(o)
                local id = (o and o.channel) or (function()
                    next_ch = next_ch + 1
                    return next_ch
                end)()
                local ch = { channel = id, dispatch = o and o.dispatch }
                function ch:subscribe()
                    mc_subs[id] = mc_subs[id] or {}
                    mc_subs[id][#mc_subs[id] + 1] = ch
                end

                function ch:unsubscribe()
                    mc_subs[id] = nil
                end

                function ch:publish(msg)
                    for _, s in ipairs(mc_subs[id] or {}) do
                        if s.dispatch then
                            s.dispatch(s, 0, msg)
                        end
                    end
                end

                return ch
            end,
        }
        local mock_dc = {
            set = function(g, k, v) dc_store[g .. ":" .. k] = v end,
            get = function(g, k) return dc_store[g .. ":" .. k] end,
        }

        local clock_changes = {}
        clock.set_deps({ multicast = mock_mc, datacenter = mock_dc })
        clock.init()
        assert.is_true(clock.attach(function(new_v, old_v)
            clock_changes[#clock_changes + 1] = { old_v, new_v }
        end))
        clock.publish_offset(7200, "dev")
        assert.are.equal(7200, clock.get_offset())
        assert.are.same({ { 0, 7200 } }, clock_changes)

        -- server_meta 按 server_id 隔离文档 _id，未设置开服时间时允许起服，is_opened=false，open_day=1
        local meta_docs = {}
        local mock_rpc = {
            call = function(_addr, cmd, _col, q)
                assert.are.equal("find_one", cmd)
                return base_error.succ, meta_docs[q._id]
            end,
            call_no_timeout = function(_addr, cmd, _col, q, fields)
                assert.are.equal("store_fields", cmd)
                meta_docs[q._id] = meta_docs[q._id] or { _id = q._id }
                for k, v in pairs(fields) do
                    meta_docs[q._id][k] = type(v) == "table" and table.deep_copy(v) or v
                end
                return base_error.succ, 1
            end,
        }
        server_meta.set_deps({ multicast = mock_mc, datacenter = mock_dc, rpc = mock_rpc })
        assert.is_nil(server_meta.init({ server_id = 1 }))
        local meta_changes = {}
        assert.is_true(server_meta.attach(function(new_ts, prev_ts)
            meta_changes[#meta_changes + 1] = { prev = prev_ts, cur = new_ts }
        end))
        assert.is_false(server_meta.is_opened(t2))
        assert.are.equal(1, server_meta.open_day(t2, cal))

        -- 动态设置开服时间（未来时刻）：设置前/开服前 open_day 仍返回 1，到达后递增；同 VM 回调必须收到真实旧值 nil（S-08）
        local open_ts = calendar.parse_datetime("2024-01-10 10:00:00", cal)
        local ok_set = server_meta.set_open_time(open_ts, { env = "prod", now = t2, server_id = 1 })
        assert.is_true(ok_set)
        assert.are.equal(open_ts, meta_docs["server:1"].open_time)
        assert.is_nil(meta_docs["server:2"])
        assert.are.same({ { prev = nil, cur = open_ts } }, meta_changes)
        assert.is_false(server_meta.is_opened(open_ts - 1))
        assert.are.equal(1, server_meta.open_day(open_ts - 86400 * 3, cal))
        assert.is_true(server_meta.is_opened(open_ts))
        assert.are.equal(1, server_meta.open_day(open_ts, cal))
        assert.are.equal(2, server_meta.open_day(calendar.parse_datetime("2024-01-11 05:00:00", cal), cal))

        -- S-08：prod 或未知环境（未传 env 且无 etc.cfg）已开服后未传 force=true 一律按 fail-closed 拒绝
        local ok_deny, err_deny = server_meta.set_open_time(open_ts + 3600,
            { env = "prod", now = open_ts + 10, server_id = 1 })
        assert.is_false(ok_deny)
        assert.matches("force=true", err_deny)
        local ok_unknown_env, err_unknown_env = server_meta.set_open_time(open_ts + 3600,
            { now = open_ts + 10, server_id = 1 })
        assert.is_false(ok_unknown_env)
        assert.matches("force=true", err_unknown_env)
        assert.is_true(server_meta.set_open_time(open_ts + 3600,
            { env = "prod", now = open_ts + 10, force = true, server_id = 1 }))
        -- 第二次更新后，同 VM on_change 回调收到的 prev 必须是变更前的 open_ts 而非覆盖后的新值（S-08）
        assert.are.same({
            { prev = nil,     cur = open_ts },
            { prev = open_ts, cur = open_ts + 3600 },
        }, meta_changes)

        -- 同大区不同 server_id 读写各自独立的 server_meta 文档
        assert.is_true(server_meta.set_open_time(open_ts + 7200, { env = "dev", now = t2, server_id = 2 }))
        assert.are.equal(open_ts + 3600, meta_docs["server:1"].open_time)
        assert.are.equal(open_ts + 7200, meta_docs["server:2"].open_time)

        -- 维护状态存进同一 server_meta 文档：白名单存为账号字符串数组（兼容含 '.' 邮箱），$set 不覆盖 open_time
        local default_m = server_meta.load_maintenance({ server_id = 1 })
        assert.are.same({ enabled = false, maintain_at = 0, whitelist = {} }, default_m)

        local ok_sm, err_sm = server_meta.save_maintenance({
            enabled = true,
            maintain_at = open_ts + 900,
            whitelist = { ["qa.user@example.com"] = true, ["alice"] = true, ["ignored"] = false },
        }, { server_id = 1 })
        assert.is_true(ok_sm, tostring(err_sm))
        assert.are.equal(open_ts + 3600, meta_docs["server:1"].open_time)
        assert.are.same({ "alice", "qa.user@example.com" }, meta_docs["server:1"].maintenance_whitelist)

        local loaded_m = server_meta.load_maintenance({ server_id = 1 })
        assert.are.same({
            enabled = true,
            maintain_at = open_ts + 900,
            whitelist = { "alice", "qa.user@example.com" },
        }, loaded_m)
        -- 2 服维护状态相互隔离
        assert.are.same({ enabled = false, maintain_at = 0, whitelist = {} }, server_meta.load_maintenance({
            server_id = 2,
        }))

        -- DB 读失败时 load_maintenance 必须 fail-fast 抛错，DB 写失败时 save_maintenance 返回 false
        assert.error_matches(function()
            server_meta.load_maintenance({
                server_id = 1,
                deps = {
                    rpc = {
                        call = function()
                            return base_error.call_fail, nil
                        end,
                    },
                },
            })
        end, "维护状态")
        local ok_fail_save, err_fail_save = server_meta.save_maintenance({
            enabled = false,
            maintain_at = 0,
            whitelist = {},
        }, {
            server_id = 1,
            deps = {
                rpc = {
                    call_no_timeout = function()
                        return base_error.call_fail
                    end,
                },
            },
        })
        assert.is_false(ok_fail_save)
        assert.matches("maintenance", err_fail_save)
    end)

    it("game.datatable 两段式校验与局部热更：drop 跨表校验 item、拦截小数、热更即刻生效且失败零发布", function()
        local dir = make_temp_dir("dt_phase1")
        finally(function()
            rm_rf(dir)
        end)

        write_text(dir .. "/item.lua", [[
return {
    [1001] = { id = 1001, name = "Gold" },
    [1002] = { id = 1002, name = "Gem" },
}
]])
        write_text(dir .. "/drop.lua", [[
return {
    [1] = {
        id = 1,
        mode = "weighted",
        entries = {
            { item_id = 1001, min_count = 10, max_count = 10, weight = 7000 },
            { item_id = 1002, min_count = 1, max_count = 1, weight = 3000 },
        },
    },
}
]])

        local shared = {}
        local subs = {}
        datatable.set_deps({
            sharetable = {
                loadtable = function(n, t) shared[n] = t end,
                query = function(n) return shared[n] end,
            },
            multicast = {
                new = function(o)
                    local id = (o and o.channel) or 1
                    local ch = { channel = id, dispatch = o and o.dispatch }
                    function ch:subscribe()
                        subs[id] = subs[id] or {}; subs[id][#subs[id] + 1] = ch
                    end

                    function ch:unsubscribe() subs[id] = nil end

                    function ch:publish(msg)
                        for _, s in ipairs(subs[id] or {}) do
                            if s.dispatch then s.dispatch(s, 0, msg) end
                        end
                    end

                    return ch
                end,
            },
            datacenter = {
                set = function(g, k, v) shared[g .. ":" .. k] = v end,
                get = function(g, k) return shared[g .. ":" .. k] end,
            },
        })

        local validators = {
            item = function(data)
                return data
            end,
            drop = function(data, get_table)
                local items = get_table("item")
                return Drop.compile_table(data, items)
            end,
        }

        -- 起服 load_dir：虽然 "drop" 字典序早于 "item"，两段式校验仍能读到 staged item 并预计算前缀和
        datatable.load_dir(dir, { validators = validators })
        datatable.attach()
        local drop1 = datatable.get("drop")[1]
        assert.are.same({ 7000, 10000 }, drop1.prefix_sums)
        assert.are.equal(10000, drop1.total_weight)

        -- 浮点配置在局部热更时被拦截，原线数据毫发无损
        write_text(dir .. "/drop.lua", [[
return {
    [1] = {
        id = 1,
        mode = "independent",
        entries = {
            { item_id = 1001, min_count = 1, max_count = 1, prob = 0.25 },
        },
    },
}
]])
        local ok_bad, err_bad = datatable.reload(dir, { "drop" }, { validators = validators })
        assert.is_nil(ok_bad)
        assert.matches("禁止浮点数", err_bad)
        assert.are.equal("weighted", datatable.get("drop")[1].mode)

        -- 局部热更联动更新 item + drop（新增道具 1003），同一套流程校验通过并立刻生效
        write_text(dir .. "/item.lua", [[
return {
    [1001] = { id = 1001, name = "Gold" },
    [1002] = { id = 1002, name = "Gem" },
    [1003] = { id = 1003, name = "Sword" },
}
]])
        write_text(dir .. "/drop.lua", [[
return {
    [1] = {
        id = 1,
        mode = "independent",
        entries = {
            { item_id = 1003, min_count = 2, max_count = 2, prob = 10000 },
        },
    },
}
]])
        local reloaded, rel_err = datatable.reload(dir, { "drop", "item" }, { validators = validators })
        assert.is_nil(rel_err)
        assert.are.same({ "drop", "item" }, reloaded)
        local rolled = Drop.roll(datatable.get("drop")[1])
        assert.are.same({ { id = 1003, count = 2 } }, rolled)

        -- 故障测试：只重载道具表并删掉 drop 仍在引用的道具 1003（即使跨 VM 清空本地依赖图，仍经 datacenter 联动校验下游 drop 并整批拒绝）
        write_text(dir .. "/item.lua", [[
return {
    [1001] = { id = 1001, name = "Gold" },
    [1002] = { id = 1002, name = "Gem" },
}
]])
        datatable._state.deps_by_table = {}
        local ok_del, err_del = datatable.reload(dir, { "item" }, { validators = validators })
        assert.is_nil(ok_del)
        assert.matches("1003", err_del)
        assert.is_not_nil(datatable.get("item")[1003])

        -- 局部重载隔离测试：磁盘上 drop.lua 有未完工改动（min_count = 999），只重载 item 时绝不误把磁盘上的 drop 改动上线；
        -- 且因线上 drop 处理结果未变化，cascaded 为空、checked_dependents 列出 drop。
        write_text(dir .. "/drop.lua", [[
return {
    [1] = {
        id = 1,
        mode = "independent",
        entries = {
            { item_id = 1003, min_count = 999, max_count = 999, prob = 10000 },
        },
    },
}
]])
        write_text(dir .. "/item.lua", [[
return {
    [1001] = { id = 1001, name = "Gold" },
    [1002] = { id = 1002, name = "Gem" },
    [1003] = { id = 1003, name = "GreatSword" },
}
]])
        local rel_only_item, rel_item_err, rel_detail =
            datatable.reload(dir, { "item" }, { validators = validators })
        assert.is_nil(rel_item_err)
        assert.are.same({ "item" }, rel_only_item)
        assert.are.same({ "drop" }, rel_detail.checked_dependents)
        assert.are.same({}, rel_detail.cascaded)
        assert.are.equal("GreatSword", datatable.get("item")[1003].name)
        assert.are.equal(2, datatable.get("drop")[1].entries[1].min_count) -- 磁盘上的 999 未被带上线

        -- 下游二次派生表输出真正变化时，自动级联发布并在 detail.cascaded 中单独列明
        write_text(dir .. "/summary.lua", [[
return {
    featured_item_id = 1003,
}
]])
        validators.summary = function(data, get_table)
            local items = get_table("item")
            local it = assert(items[data.featured_item_id], "missing featured item")
            return { featured_item_id = it.id, featured_name = it.name }
        end
        local rel_sum, rel_sum_err = datatable.reload(dir, { "summary" }, { validators = validators })
        assert.is_nil(rel_sum_err)
        assert.are.same({ "summary" }, rel_sum)
        assert.are.equal("GreatSword", datatable.get("summary").featured_name)

        write_text(dir .. "/item.lua", [[
return {
    [1001] = { id = 1001, name = "Gold" },
    [1002] = { id = 1002, name = "Gem" },
    [1003] = { id = 1003, name = "LegendSword" },
}
]])
        local rel_cas, rel_cas_err, cas_detail =
            datatable.reload(dir, { "item" }, { validators = validators })
        assert.is_nil(rel_cas_err)
        assert.are.same({ "item", "summary" }, rel_cas)
        assert.are.same({ "drop", "summary" }, cas_detail.checked_dependents)
        assert.are.same({ "summary" }, cas_detail.cascaded)
        assert.are.equal("LegendSword", datatable.get("summary").featured_name)
        assert.are.equal(2, datatable.get("drop")[1].entries[1].min_count)

        -- 故障测试：若下游表线上原始快照 __raw: 缺失，局部重载必须直接报错拒绝，绝不退回用已二次处理表重跑 datacheck
        shared["__raw:summary"] = nil
        local ok_no_raw, err_no_raw = datatable.reload(dir, { "item" }, { validators = validators })
        assert.is_nil(ok_no_raw)
        assert.matches("线上原始快照", err_no_raw)
    end)

    it("game.condition：原生挂接 Player.events、add/load 强制 evaluate 达成已有状态并支持热修方法名回调", function()
        local bus = EventBus:new("p1")
        local fake_player = {
            level = 10,
            events = bus,
            on_event = function(self, ev, target, method) return self.events:on(ev, target, method) end,
            off_event = function(self, h) return self.events:off(h) end,
        }
        local events_seen = {}
        local mod = {
            on_cond_change = function(_, id, st)
                events_seen[#events_seen + 1] = { kind = "change", id = id, st = st }
            end,
            on_cond_complete = function(_, id, st)
                events_seen[#events_seen + 1] = { kind = "complete", id = id, st = st }
            end,
        }

        local tracker = Condition.new({
            player = fake_player,
            target = mod,
            on_change = "on_cond_change",
            on_complete = "on_cond_complete",
        })

        -- 1. threshold 条件在 add 时强制 evaluate，玩家已 10 级立即达成并退订事件
        local st_lv = tracker:add("q_lv5", {
            type = "threshold",
            event = "level_up",
            target = 5,
            read_state = function(p) return p.level end,
        })
        assert.is_true(st_lv.completed)
        assert.are.equal(5, st_lv.progress)

        -- 2. counter 条件带 filter 累加至目标后触发 on_complete 并自动退订
        tracker:add("q_kill", {
            type = "counter",
            event = "monster_kill",
            target = 3,
            filter = { boss = true },
        })
        bus:emit("monster_kill", { boss = false, delta = 5 })
        assert.are.equal(0, tracker:get("q_kill").progress)
        bus:emit("monster_kill", { boss = true, delta = 2 })
        assert.are.equal(2, tracker:get("q_kill").progress)
        assert.is_false(tracker:is_completed("q_kill"))
        bus:emit("monster_kill", { boss = true, delta = 2 })
        assert.is_true(tracker:is_completed("q_kill"))
        assert.are.equal(3, tracker:get("q_kill").progress)

        -- 3. 跨天计数故障防护：7 日登录监听 new_day，无论是 { prev_day, cur_day, delta=1 } 还是裸数字日序号，每次跨天只加 1（绝不加 ~20000 刷满）
        tracker:add("q_login_7d", {
            type = "counter",
            event = "new_day",
            target = 7,
        })
        bus:emit("new_day", { prev_day = 20000, cur_day = 20001, delta = 1 })
        assert.are.equal(1, tracker:get("q_login_7d").progress)
        assert.is_false(tracker:is_completed("q_login_7d"))
        bus:emit("new_day", 20001, 20002)
        assert.are.equal(2, tracker:get("q_login_7d").progress)
        assert.is_false(tracker:is_completed("q_login_7d"))

        -- dump / load 往返与 destroy 清理
        local dumped = tracker:dump()
        local tracker2 = Condition.new({ player = fake_player, target = mod })
        tracker2:load(dumped, {
            q_lv5 = { type = "threshold", event = "level_up", target = 5, read_state = function(p) return p.level end },
            q_kill = { type = "counter", event = "monster_kill", target = 3, filter = { boss = true } },
        })
        assert.is_true(tracker2:is_completed("q_lv5"))
        assert.is_true(tracker2:is_completed("q_kill"))
        tracker:destroy()
        tracker2:destroy()

        -- 4. S-07：回调重入防护（on_change 删除/替换条目后不触发旧 on_complete；同事件批处理中删除/替换后续条目不误触发）
        local re_completes = {}
        local re_changes = {}
        local re_tracker
        local re_mod = {
            on_change = function(_, id, st)
                re_changes[#re_changes + 1] = { id = id, progress = st.progress, completed = st.completed }
                if id == "q_remove_self" and st.completed then
                    re_tracker:remove("q_remove_self")
                elseif id == "q_replace_self" and st.completed then
                    re_tracker:add("q_replace_self", { type = "counter", event = "monster_kill", target = 10 }, nil,
                        { silent = true })
                elseif id == "q_a_kills_b" and st.completed then
                    re_tracker:remove("q_b_victim")
                    re_tracker:add("q_c_replaced", { type = "counter", event = "monster_kill", target = 5 }, nil,
                        { silent = true })
                end
            end,
            on_complete = function(_, id, st)
                re_completes[#re_completes + 1] = { id = id, progress = st.progress }
            end,
        }
        re_tracker = Condition.new({
            player = fake_player,
            target = re_mod,
            on_change = "on_change",
            on_complete = "on_complete",
        })
        re_tracker:add("q_remove_self", { type = "counter", event = "kill_rm", target = 1 })
        bus:emit("kill_rm", { delta = 1 })
        assert.is_nil(re_tracker:get("q_remove_self"))
        assert.are.same({}, re_completes)

        re_tracker:add("q_replace_self", { type = "counter", event = "kill_rep", target = 1 })
        bus:emit("kill_rep", { delta = 1 })
        assert.are.equal(0, re_tracker:get("q_replace_self").progress)
        assert.are.equal(10, re_tracker:get("q_replace_self").target)
        assert.are.same({}, re_completes)

        re_tracker:add("q_a_kills_b", { type = "counter", event = "batch_ev", target = 1 })
        re_tracker:add("q_b_victim", { type = "counter", event = "batch_ev", target = 1 })
        re_tracker:add("q_c_replaced", { type = "counter", event = "batch_ev", target = 1 })
        bus:emit("batch_ev", { delta = 1 })
        assert.are.same({ { id = "q_a_kills_b", progress = 1 } }, re_completes)
        assert.is_nil(re_tracker:get("q_b_victim"))
        assert.are.equal(0, re_tracker:get("q_c_replaced").progress)
        assert.are.equal(5, re_tracker:get("q_c_replaced").target)

        -- 同一条目回调内嵌套 evaluate 推进至完成时，on_complete 只允许触发一次（S-07 收尾）
        local nested_completes = {}
        local nested_state = 1
        local nested_tracker
        local nested_mod = {
            on_change = function(_, id, st)
                if id == "q_nested" and st.progress == 1 and not st.completed then
                    nested_state = 2
                    nested_tracker:evaluate("q_nested", false)
                end
            end,
            on_complete = function(_, id, st)
                nested_completes[#nested_completes + 1] = { id = id, progress = st.progress }
            end,
        }
        nested_tracker = Condition.new({
            player = fake_player,
            target = nested_mod,
            on_change = "on_change",
            on_complete = "on_complete",
        })
        nested_tracker:add("q_nested", {
            type = "threshold",
            event = "nested_ev",
            target = 2,
            read_state = function()
                return nested_state
            end,
        }, nil, { silent = true })
        nested_tracker.entries["q_nested"].progress = 0
        nested_tracker.entries["q_nested"].completed = false
        bus:emit("nested_ev", { value = 1 })
        assert.is_true(nested_tracker:is_completed("q_nested"))
        assert.are.equal(2, nested_tracker:get("q_nested").progress)
        assert.are.same({ { id = "q_nested", progress = 2 } }, nested_completes)
        nested_tracker:destroy()

        -- evaluate 全量扫描中回调删除后续条目后不再对其求值
        local eval_victim_reads = 0
        re_completes = {}
        local eval_tracker
        local eval_mod = {
            on_complete = function(_, id)
                re_completes[#re_completes + 1] = id
                if id == "e_1" then
                    eval_tracker:remove("e_2")
                end
            end,
        }
        eval_tracker = Condition.new({
            player = fake_player,
            target = eval_mod,
            on_complete = "on_complete",
        })
        eval_tracker:add("e_1", { type = "threshold", target = 5, read_state = function(p) return p.level end }, nil,
            { silent = true })
        eval_tracker:add("e_2", {
            type = "threshold",
            target = 5,
            read_state = function(p)
                eval_victim_reads = eval_victim_reads + 1
                return p.level
            end,
        }, nil, { silent = true })
        eval_tracker.entries["e_1"].completed = false
        eval_tracker.entries["e_1"].progress = 0
        eval_tracker.entries["e_2"].completed = false
        eval_tracker.entries["e_2"].progress = 0
        eval_victim_reads = 0
        eval_tracker:evaluate(nil, false)
        assert.are.same({ "e_1" }, re_completes)
        assert.are.equal(0, eval_victim_reads)
        eval_tracker:destroy()
        re_tracker:destroy()

        -- 5. S-07：连续两轮真实热修 game.condition 不丢失已注册全局类型，且新旧实例共享热修后的 Tracker 类表
        local hf_scope = Scope.new({
            ["base.hotfix"] = false,
            skynet = { error = function() end },
            ["skynet.debug"] = { reg_debugcmd = function() end },
        })
        local hotfix = require("base.hotfix")
        local orig_custom_type = Condition._types["s07_hotfix_type"]
        finally(function()
            Condition._types["s07_hotfix_type"] = orig_custom_type
            hf_scope:restore()
        end)
        Condition.register_type("s07_hotfix_type", {
            mode = "threshold",
            event = "s07_ev",
        })
        local t_before = Condition.new({ player = fake_player, target = mod })
        local ok_hf1, err_hf1, report1 = hotfix.reload({ "game.condition" }, { skip_cache_clear = true })
        assert.is_true(ok_hf1, tostring(err_hf1))
        assert.are.same({ "game.condition" }, report1.updated)
        assert.is_table(Condition._types["s07_hotfix_type"])
        local t_mid = Condition.new({ player = fake_player, target = mod })
        local ok_hf2, err_hf2, report2 = hotfix.reload({ "game.condition" }, { skip_cache_clear = true })
        assert.is_true(ok_hf2, tostring(err_hf2))
        assert.are.same({ "game.condition" }, report2.updated)
        assert.is_table(Condition._types["s07_hotfix_type"])
        local t_after = Condition.new({ player = fake_player, target = mod })
        assert.are.equal(getmetatable(t_before), getmetatable(t_mid))
        assert.are.equal(getmetatable(t_before), getmetatable(t_after))
        t_after:add("q_custom_hf", { type = "s07_hotfix_type", target = 3 })
        bus:emit("s07_ev", { value = 3 })
        assert.is_true(t_after:is_completed("q_custom_hf"))
        t_before:destroy()
        t_mid:destroy()
        t_after:destroy()
    end)

    it("game.item_util / game.drop / game.economy：防重复 ID 扣费绕过、逐项数量守恒、异常停止留痕不回滚与纯整数掉落", function()
        -- 1. 重复 id 合并 + 64 位溢出拦截
        local norm, by_id = ItemUtil.normalize({
            { id = 2, count = 5 },
            { id = 1, count = 60 },
            { id = 1, count = 60 },
        })
        assert.are.same({ { id = 1, count = 120 }, { id = 2, count = 5 } }, norm)
        assert.are.equal(120, by_id[1])

        local ov_ok, ov_err = ItemUtil.normalize({
            { id = 1, count = math.maxinteger },
            { id = 1, count = 1 },
        })
        assert.is_nil(ov_ok)
        assert.matches("overflow", ov_err)

        -- S-12②：ItemUtil.merge 必须拒绝稀疏数组与混合键表，绝不静默丢元素
        local m_ok, m_by_id = ItemUtil.merge({ { id = 1, count = 2 } }, nil,
            { { id = 1, count = 3 }, { id = 2, count = 4 } })
        assert.are.same({ { id = 1, count = 5 }, { id = 2, count = 4 } }, m_ok)
        assert.are.equal(5, m_by_id[1])
        local sp_ok, sp_err = ItemUtil.merge({ [1] = { id = 1, count = 2 }, [3] = { id = 2, count = 5 } })
        assert.is_nil(sp_ok)
        assert.matches("dense array", sp_err)
        local mix_ok, mix_err = ItemUtil.merge({ { id = 1, count = 2 }, extra = { id = 2, count = 5 } })
        assert.is_nil(mix_ok)
        assert.matches("dense array", mix_err)

        -- 2. weighted 不放回 + 二分前缀和确定性验证
        local compiled_w = Drop.compile_group({
            mode = "weighted",
            rolls = 2,
            repeat_allowed = false,
            entries = {
                { item_id = 101, min_count = 1, max_count = 1, weight = 10 },
                { item_id = 102, min_count = 1, max_count = 1, weight = 20 },
                { item_id = 103, min_count = 1, max_count = 1, weight = 30 },
            },
        })
        local picked = Drop.roll(compiled_w, {
            rng = function() return 1 end,
        })
        assert.are.same({ { id = 101, count = 1 }, { id = 102, count = 1 } }, picked)

        -- 2b. 首/中/尾含 0 权重项时：遍历 1..total_weight 绝不会命中 0 权重项
        local compiled_zero = Drop.compile_group({
            mode = "weighted",
            rolls = 1,
            entries = {
                { item_id = 901, min_count = 1, max_count = 1, weight = 0 },
                { item_id = 902, min_count = 1, max_count = 1, weight = 3 },
                { item_id = 903, min_count = 1, max_count = 1, weight = 0 },
                { item_id = 904, min_count = 1, max_count = 1, weight = 2 },
                { item_id = 905, min_count = 1, max_count = 1, weight = 0 },
            },
        })
        local hit_ids = {}
        for h = 1, compiled_zero.total_weight do
            local res = Drop.roll(compiled_zero, {
                rng = function() return h end,
            })
            assert.are.equal(1, #res)
            hit_ids[h] = res[1].id
        end
        assert.are.same({ 902, 902, 902, 904, 904 }, hit_ids)

        -- S-12①：未编译掉落组缺省 max_count（独立/权重/不放回）均回退 min_count 正常掉落，非法数量明确报错
        local raw_indep = Drop.roll({
            mode = "independent",
            entries = { { item_id = 1001, min_count = 3, prob = 10000 } },
        })
        assert.are.same({ { id = 1001, count = 3 } }, raw_indep)
        local raw_weighted = Drop.roll({
            mode = "weighted",
            rolls = 1,
            entries = { { item_id = 1002, min_count = 4, weight = 10 } },
        }, { rng = function() return 1 end })
        assert.are.same({ { id = 1002, count = 4 } }, raw_weighted)
        local raw_no_rep = Drop.roll({
            mode = "weighted",
            rolls = 2,
            repeat_allowed = false,
            entries = {
                { item_id = 1001, min_count = 2, weight = 10 },
                { item_id = 1002, min_count = 5, weight = 10 },
            },
        }, { rng = function() return 1 end })
        assert.are.same({ { id = 1001, count = 2 }, { id = 1002, count = 5 } }, raw_no_rep)
        assert.error_matches(function()
            Drop.roll({
                mode = "independent",
                entries = { { item_id = 1001, min_count = 5, max_count = 2, prob = 10000 } },
            })
        end, "max_count")

        -- 3. Economy：重复 ID 余额拦截、逐项守恒校验、回调明确返回 true、异常停止不自动回滚并留统一对账审计、背包满 reject vs mail
        local balances = { [1] = 100, [2] = 0 }
        local queued_mails = {}
        local audits = {}
        local alerts = {}
        local emitted = {}
        local boom_on_grant = false
        local mutate_before_boom = false
        local boom_on_pending_mail = false
        local cost_return_override = nil
        local grant_return_override = nil

        local fake_player = {
            player_id = "100001",
            queue_pending_mail = function(_, spec)
                if boom_on_pending_mail then
                    error("simulated pending mail queue failure")
                end
                queued_mails[#queued_mails + 1] = spec
                return spec
            end,
            emit = function(_, ev, payload)
                emitted[#emitted + 1] = { ev = ev, payload = payload }
            end,
        }
        local adapter = {
            get_balance = function(id) return balances[id] or 0 end,
            can_grant = function(id, count)
                if id == 2 then
                    local cap = 5 - (balances[2] or 0)
                    local accepted = math.min(cap, count)
                    return accepted, count - accepted
                end
                return count, 0
            end,
            apply_cost = function(id, count)
                if cost_return_override ~= nil then
                    if cost_return_override == "false" then
                        return false, "cost_denied"
                    end
                    if cost_return_override == "nil" then
                        return nil
                    end
                end
                balances[id] = (balances[id] or 0) - count
                return true
            end,
            apply_grant = function(id, count)
                if grant_return_override ~= nil then
                    if grant_return_override == "false" then
                        return false, "grant_denied"
                    end
                    if grant_return_override == "nil" then
                        return nil
                    end
                end
                if boom_on_grant then
                    if mutate_before_boom then
                        balances[id] = (balances[id] or 0) + count
                    end
                    error("simulated grant failure")
                end
                balances[id] = (balances[id] or 0) + count
                return true
            end,
        }
        local fake_audit = {
            emit = function(ev, f) audits[#audits + 1] = { ev = ev, f = f } end,
        }
        local fake_alert = {
            emit = function(tag, action, msg, meta)
                alerts[#alerts + 1] = { tag = tag, action = action, msg = msg, meta = meta }
            end,
        }

        -- 拆单重复 id 扣费 60 + 60 = 120 > 余额 100：Phase 1 合并后在 Phase 2 被原子拦截，零扣费
        local ok_dup, err_dup = Economy.exchange(fake_player, {
            costs = { { id = 1, count = 60 }, { id = 1, count = 60 } },
            grants = { { id = 2, count = 1 } },
            reason = "test_dup",
        }, { adapter = adapter, audit_mod = fake_audit, alert_mod = fake_alert })
        assert.is_false(ok_dup)
        assert.are.equal("insufficient_balance", err_dup)
        assert.are.equal(100, balances[1])
        assert.are.equal(0, #audits)

        -- 故障测试：can_grant 破坏数量守恒（如返回 (6, 6) 多发或 (6, 0) 少发）在 Phase 2 被直接拦截，零状态修改
        local bad_can_grant_adapter = {
            get_balance = adapter.get_balance,
            can_grant = function(_id, _count) return 6, 6 end,
            apply_cost = adapter.apply_cost,
            apply_grant = adapter.apply_grant,
        }
        local ok_cons1, err_cons1 = Economy.exchange(fake_player, {
            costs = { { id = 1, count = 10 } },
            grants = { { id = 2, count = 10 } },
            reason = "bad_conservation_over",
        }, { adapter = bad_can_grant_adapter, audit_mod = fake_audit, alert_mod = fake_alert })
        assert.is_false(ok_cons1)
        assert.are.equal("grant_validate_failed", err_cons1)
        assert.are.equal(100, balances[1])

        -- 故障测试：plan_grants 破坏数量守恒（少发或塞入额外 item_id）同样在 Phase 2 被直接拦截，零状态修改
        local bad_plan_adapter = {
            get_balance = adapter.get_balance,
            plan_grants = function()
                return { { id = 2, count = 6 } }, { { id = 2, count = 2 } }
            end,
            apply_cost = adapter.apply_cost,
            apply_grant = adapter.apply_grant,
        }
        local ok_cons2, err_cons2 = Economy.exchange(fake_player, {
            costs = { { id = 1, count = 10 } },
            grants = { { id = 2, count = 10 } },
            reason = "bad_plan_under",
        }, { adapter = bad_plan_adapter, audit_mod = fake_audit, alert_mod = fake_alert })
        assert.is_false(ok_cons2)
        assert.are.equal("grant_validate_failed", err_cons2)
        assert.are.equal(100, balances[1])

        -- 故障测试：apply_cost 返回 false 或 nil 时必须立即停止，绝不继续执行 apply_grant 发奖
        cost_return_override = "false"
        local ok_cf, err_cf, det_cf = Economy.exchange(fake_player, {
            costs = { { id = 1, count = 10 } },
            grants = { { id = 2, count = 3 } },
            reason = "cost_false",
            biz_id = "biz-cf-1",
        }, { adapter = adapter, audit_mod = fake_audit, alert_mod = fake_alert })
        cost_return_override = nil
        assert.is_false(ok_cf)
        assert.are.equal("apply_failed", err_cf)
        assert.are.equal("apply_cost", det_cf.stage)
        assert.are.equal("failed", det_cf.outcome)
        assert.are.equal(100, balances[1])
        assert.are.equal(0, balances[2]) -- 绝未白发道具
        assert.are.equal("economy_change_failed", audits[#audits].ev)

        cost_return_override = "nil"
        local ok_cn, err_cn, det_cn = Economy.exchange(fake_player, {
            costs = { { id = 1, count = 10 } },
            grants = { { id = 2, count = 3 } },
            reason = "cost_nil",
            biz_id = "biz-cn-1",
        }, { adapter = adapter, audit_mod = fake_audit, alert_mod = fake_alert })
        cost_return_override = nil
        assert.is_false(ok_cn)
        assert.are.equal("apply_failed", err_cn)
        assert.are.equal("unknown", det_cn.outcome)
        assert.are.equal(0, balances[2])

        -- 故障测试：apply_grant 返回 false 时立即停止、不回滚已扣费用并记录审计
        grant_return_override = "false"
        local ok_gf, err_gf, det_gf = Economy.exchange(fake_player, {
            costs = { { id = 1, count = 10 } },
            grants = { { id = 2, count = 3 } },
            reason = "grant_false",
            biz_id = "biz-gf-1",
        }, { adapter = adapter, audit_mod = fake_audit, alert_mod = fake_alert })
        grant_return_override = nil
        assert.is_false(ok_gf)
        assert.are.equal("apply_failed", err_gf)
        assert.are.equal("apply_grant", det_gf.stage)
        assert.are.equal("failed", det_gf.outcome)
        assert.are.equal(90, balances[1]) -- 绝不自动退款
        assert.are.equal(0, balances[2])

        -- 重置余额继续验证抛错停止与溢出暂存
        balances[1], balances[2] = 100, 0
        audits = {}
        alerts = {}

        -- 发放中途（甚至修改后）抛错：按 L1 规范立即停止，**绝不自动退款或回滚**，保留已发生变更并写对账审计与告警
        boom_on_grant = true
        mutate_before_boom = true
        local ok_boom, err_boom, detail_boom = Economy.exchange(fake_player, {
            costs = { { id = 1, count = 30 } },
            grants = { { id = 2, count = 2 } },
            reason = "test_boom",
            biz_id = "biz-boom-1",
        }, { adapter = adapter, audit_mod = fake_audit, alert_mod = fake_alert })
        boom_on_grant = false
        mutate_before_boom = false
        assert.is_false(ok_boom)
        assert.are.equal("apply_failed", err_boom)
        -- 绝不自动退款：30 已扣、修改后抛错产生的 2 也保留，交由审计按业务号核账
        assert.are.equal(70, balances[1])
        assert.are.equal(2, balances[2])
        assert.are.equal("apply_grant", detail_boom.stage)
        assert.are.same({ { id = 1, count = 30 } }, detail_boom.confirmed_costs)
        assert.are.same({ id = 2, count = 2 }, detail_boom.unknown_grant)
        assert.are.equal(1, #audits)
        assert.are.equal("economy_change_failed", audits[1].ev)
        assert.are.equal("biz-boom-1", audits[1].f.biz_id)
        assert.are.equal("apply_grant", audits[1].f.failed_stage)
        assert.are.equal(1, #alerts)

        -- 重置余额继续验证后续场景
        balances[1], balances[2] = 100, 0
        audits = {}
        alerts = {}

        -- 溢出邮件暂存抛错：同样立即停止不回滚，标记 overflow_unknown = true 并写审计与告警
        boom_on_pending_mail = true
        local ok_ob_fail, err_ob_fail, detail_ob = Economy.exchange(fake_player, {
            costs = { { id = 1, count = 15 } },
            grants = { { id = 2, count = 8 } },
            reason = "pending_mail_boom",
            biz_id = "biz-ob-1",
        }, { adapter = adapter, audit_mod = fake_audit, alert_mod = fake_alert })
        boom_on_pending_mail = false
        assert.is_false(ok_ob_fail)
        assert.are.equal("apply_failed", err_ob_fail)
        assert.are.equal(85, balances[1])
        assert.are.equal(5, balances[2])
        assert.are.equal("queue_overflow_mail", detail_ob.stage)
        assert.is_true(detail_ob.overflow_unknown)
        assert.are.equal(1, #audits)
        assert.are.equal("economy_change_failed", audits[1].ev)
        assert.are.equal(1, #alerts)

        -- 重置余额继续验证正常拒绝与正常溢出暂存
        balances[1], balances[2] = 100, 0
        audits = {}
        alerts = {}

        -- overflow_mode = "reject" 背包满原子拒绝
        local ok_rej, err_rej = Economy.exchange(fake_player, {
            costs = { { id = 1, count = 10 } },
            grants = { { id = 2, count = 8 } },
            reason = "test_reject",
            overflow_mode = "reject",
        }, { adapter = adapter, audit_mod = fake_audit, alert_mod = fake_alert })
        assert.is_false(ok_rej)
        assert.are.equal("bag_full", err_rej)
        assert.are.equal(100, balances[1])

        -- 非法溢出邮件参数（如空标题）在 Phase 2 Validate 提前拦截，零扣费、零入队
        local ok_bad_mail, err_bad_mail = Economy.exchange(fake_player, {
            costs = { { id = 1, count = 10 } },
            grants = { { id = 2, count = 8 } },
            reason = "bad_mail_title",
            mail_title = "",
        }, { adapter = adapter, audit_mod = fake_audit, alert_mod = fake_alert })
        assert.is_false(ok_bad_mail)
        assert.are.equal("invalid_overflow_mail", err_bad_mail)
        assert.are.equal(100, balances[1])
        assert.are.equal(0, #queued_mails)

        -- overflow_mode = "mail"：直接入包 5 个，溢出 3 个挂入内存待发邮件队列 + 写审计日志（含 biz_id）+ 发事件
        local ok_ov, res_ov = Economy.exchange(fake_player, {
            costs = { { id = 1, count = 20 } },
            grants = { { id = 2, count = 8 } },
            reason = "gacha_draw",
            biz_id = "draw-99",
        }, { adapter = adapter, audit_mod = fake_audit, alert_mod = fake_alert })
        assert.is_true(ok_ov)
        assert.are.equal(80, balances[1])
        assert.are.equal(5, balances[2])
        assert.are.same({ { id = 2, count = 3 } }, res_ov.overflow)
        assert.are.equal(1, #queued_mails)
        assert.are.equal("draw-99", queued_mails[1].biz_id)
        assert.is_nil(queued_mails[1].biz_key)
        assert.are.equal(1, #audits)
        assert.are.equal("economy_change", audits[1].ev)
        assert.are.equal("draw-99", audits[1].f.biz_id)
        assert.is_true(#emitted >= 3)
    end)

    it("game.mail 与 .mail 服务：单次插入发信、参数与 BSON 校验、游标分页与过期过滤、原子 claim 杜绝双领", function()
        local docs = {}
        local insert_calls = 0
        local fake_bson = { date = function(ts) return { __d = ts } end }
        local fake_rpc = {
            call_no_timeout = function(_addr, cmd, _col, arg1, arg2)
                if cmd == "insert" then
                    insert_calls = insert_calls + 1
                    local ins = table.deep_copy(arg1)
                    docs[ins._id] = ins
                    return base_error.succ, 1
                end
                if cmd == "find_and_modify" and arg1.update["$set"] then
                    local q = arg1.query
                    local d = docs[q._id]
                    if d and d.player_id == q.player_id and d.claimed == q.claimed then
                        if not q.expire_at or d.expire_at.__d > q.expire_at["$gt"].__d then
                            for k, v in pairs(arg1.update["$set"]) do
                                d[k] = v
                            end
                            return base_error.succ, table.deep_copy(d)
                        end
                    end
                    return base_error.succ, nil
                end
                if cmd == "update_fields" then
                    local d = docs[arg1._id]
                    if d and d.player_id == arg1.player_id then
                        for k, v in pairs(arg2) do d[k] = v end
                        return base_error.succ, 1
                    end
                    return base_error.succ, 0
                end
                error("unexpected cmd: " .. tostring(cmd))
            end,
            call = function(_addr, cmd, _col, filter, qopts)
                assert.are.equal("find", cmd)
                local rows = {}
                for _, d in pairs(docs) do
                    local ok_row = d.player_id == filter.player_id
                        and d.expire_at.__d > filter.expire_at["$gt"].__d
                    if ok_row and filter.claimed ~= nil then
                        ok_row = d.claimed == filter.claimed
                    end
                    if ok_row and filter.created_at and filter.created_at["$lt"] then
                        ok_row = d.created_at < filter.created_at["$lt"]
                    end
                    if ok_row and filter["$or"] then
                        local matched_or = false
                        for _, br in ipairs(filter["$or"]) do
                            if br.created_at and type(br.created_at) == "table" and br.created_at["$lt"] then
                                if d.created_at < br.created_at["$lt"] then
                                    matched_or = true
                                end
                            elseif br.created_at == d.created_at and br._id and br._id["$lt"] then
                                if d._id < br._id["$lt"] then
                                    matched_or = true
                                end
                            end
                        end
                        ok_row = matched_or
                    end
                    if ok_row then
                        local copy = table.deep_copy(d)
                        copy.expire_at = nil
                        rows[#rows + 1] = copy
                    end
                end
                table.sort(rows, function(a, b)
                    if a.created_at ~= b.created_at then
                        return a.created_at > b.created_at
                    end
                    return a._id > b._id
                end)
                local limit = qopts and qopts.limit or #rows
                while #rows > limit do
                    rows[#rows] = nil
                end
                return base_error.succ, rows
            end,
        }

        local seq = 0
        local cur_now = 1710000000
        local clock_called = false
        local scope = Scope.new({
            ["mail"] = false,
            ["game.clock"] = {
                attach = function() clock_called = true end,
                detach = function() clock_called = true end,
            },
            ["skynet"] = { error = function() end },
            log = { info = function() end, warn = function() end, failure = function() end },
        })
        finally(function()
            scope:restore()
        end)

        -- S-14：Mail.validate_spec 保留输入合法性与 BSON 校验
        local bad_m1 = Mail.validate_spec({ title = "", content = "x" })
        assert.is_nil(bad_m1)
        local bad_m2 = Mail.validate_spec({ title = "t", content = "\xff\xfe" })
        assert.is_nil(bad_m2)
        local bad_m3 = Mail.validate_spec({ title = "t", content = "c", ttl_sec = 0 })
        assert.is_nil(bad_m3)
        local ok_spec, err_spec = Mail.validate_spec({
            biz_id = "biz-1",
            title = "正常邮件",
            content = "正文",
            attachments = { { id = 1001, count = 2 }, { id = 1001, count = 3 } },
            ttl_sec = 3600,
        })
        assert.is_nil(err_spec)
        assert.are.same({ { id = 1001, count = 5 } }, ok_spec.attachments)
        assert.are.equal("biz-1", ok_spec.biz_id)

        local MailService = require("mail")
        local svc = MailService:new()
        svc:init({
            deps = {
                rpc = fake_rpc,
                bson = fake_bson,
                uuid_gen = function()
                    seq = seq + 1
                    return "M00000000000" .. seq
                end,
                now_fn = function() return cur_now end,
            },
        })
        -- S-15：.mail 服务使用物理时间，不再挂载未使用的逻辑时钟
        assert.is_false(clock_called)

        local d1 = svc:send({}, "100001", {
            biz_id = "comp:1",
            title = "补偿邮件",
            content = "请查收",
            attachments = { { id = 1001, count = 50 }, { id = 1001, count = 50 } },
        })
        assert.are.equal(1, insert_calls)
        assert.are.same({ { id = 1001, count = 100 } }, d1.attachments)
        assert.are.equal("comp:1", d1.biz_id)
        assert.is_nil(d1.expire_at)

        local listed = svc:list({}, "100001")
        assert.are.equal(1, #listed)
        assert.is_true(svc:mark_read({}, "100001", d1._id))

        -- 原子领奖：首次成功，二次重复领取立即拒绝
        local claimed, cerr = svc:claim({}, "100001", d1._id)
        assert.is_nil(cerr)
        assert.is_true(claimed.claimed)
        assert.is_nil(claimed.expire_at)
        local claimed2, cerr2 = svc:claim({}, "100001", d1._id)
        assert.is_nil(claimed2)
        assert.are.equal("already_claimed_or_expired", cerr2)
        assert.are.equal(1, svc.sent_total)
        assert.are.equal(1, svc.claimed_total)

        -- 明显过期的邮件在列表与领取侧均不可见/不可领
        local d_short = svc:send({}, "100001", {
            biz_id = "comp:short",
            title = "短效邮件",
            content = "short",
            attachments = { { id = 1001, count = 5 } },
            ttl_sec = 60,
        }, { now = cur_now })
        local claim_exp, claim_exp_err = svc:claim({}, "100001", d_short._id, { now = cur_now + 120 })
        assert.is_nil(claim_exp)
        assert.are.equal("already_claimed_or_expired", claim_exp_err)
        local list_after_exp = svc:list({}, "100001", { now = cur_now + 120, unclaimed_only = true })
        assert.are.equal(0, #list_after_exp)

        -- 游标分页与 unclaimed_only 保障同秒多封与旧未领取邮件可达
        svc:send({}, "100001", {
            biz_id = "comp:old",
            title = "旧未领邮件",
            content = "old",
            attachments = { { id = 1001, count = 10 } },
        }, { now = cur_now + 1 })
        svc:send({}, "100001", {
            biz_id = "comp:new1",
            title = "新邮件1",
            content = "n1",
            attachments = { { id = 1001, count = 10 } },
        }, { now = cur_now + 2 })
        svc:send({}, "100001", {
            biz_id = "comp:new2",
            title = "新邮件2",
            content = "n2",
            attachments = { { id = 1001, count = 10 } },
        }, { now = cur_now + 2 })

        local page1 = svc:list({}, "100001", { now = cur_now + 120, limit = 2, unclaimed_only = true })
        assert.are.equal(2, #page1)
        assert.are.equal("comp:new2", page1[1].biz_id)
        assert.are.equal("comp:new1", page1[2].biz_id)
        local page2 = svc:list({}, "100001", {
            now = cur_now + 120,
            limit = 2,
            unclaimed_only = true,
            before_created_at = page1[2].created_at,
            before_id = page1[2]._id,
        })
        assert.are.equal(1, #page2)
        assert.are.equal("comp:old", page2[1].biz_id)

        svc:close()
        assert.is_false(clock_called)
    end)

    it("game.alert 与 .alert 服务：60s 指纹去重、抑制计数与 sink 异常零递归死循环", function()
        local mono = 100
        local dispatched = {}
        local skynet_errors = {}
        local scope = Scope.new({
            ["alert"] = false,
            ["game.alert"] = false,
            log = false,
            skynet = {
                now = function() return mono * 100 end,
                error = function(msg) skynet_errors[#skynet_errors + 1] = msg end,
                send = function() end,
            },
        })
        finally(function()
            scope:restore()
        end)

        local AlertService = require("alert")
        local alert = require("game.alert")
        local log = require("log")

        local svc = AlertService:new()
        svc:init({
            window_sec = 60,
            now_fn = function() return mono end,
            sink = function(payload)
                dispatched[#dispatched + 1] = payload
            end,
        })

        alert.install({
            send_fn = function(_addr, _cmd, ev)
                svc:report({}, ev)
            end,
        })
        finally(function()
            alert.uninstall()
        end)

        -- 高频重复报错 50 次：60 秒窗口内仅触发 1 次告警
        for _ = 1, 50 do
            log.failure("agent_1", "save", "mongo timeout")
        end
        assert.are.equal(1, #dispatched)
        assert.are.equal(49, svc:stats({}).suppressed_dedup)

        -- 超过 60 秒后再次报错：放行第 2 次告警并附带此前 suppressed = 49
        mono = mono + 61
        log.failure("agent_1", "save", "mongo timeout")
        assert.are.equal(2, #dispatched)
        assert.are.equal(49, dispatched[2].suppressed)

        -- sink 抛错时绝不反向写 log.failure 引发递归，仅落 skynet.error
        svc:set_sink({}, function()
            error("webhook down")
        end)
        log.failure("agent_1", "other_action", "boom")
        assert.are.equal(3, svc:stats({}).sent)
        assert.is_true(#skynet_errors >= 1)
    end)
end)
