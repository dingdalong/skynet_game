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

    it("game.uuid：物理墙钟不受调表影响、时钟回拨单调不撞号、启动向 MongoDB 领 worker_id 快重启零冲突且运行期 0 DB", function()
        local wall = 1710000000
        local counter_val = 0
        local db_calls = 0
        local fake_rpc = {
            call_no_timeout = function(_addr, cmd, col, req)
                assert.are.equal("find_and_modify", cmd)
                assert.are.equal("counters", col)
                db_calls = db_calls + 1
                counter_val = counter_val + req.update["$inc"].next_id
                return base_error.succ, { _id = req.query._id, next_id = counter_val }
            end,
        }

        -- 即使测试把逻辑时钟拨快 10 年，UUID 仍严格使用物理墙钟
        clock.set_offset(10 * 365 * 86400, "dev")

        local g1 = Uuid.new({
            rpc = fake_rpc,
            now_fn = function()
                return wall
            end,
        })
        assert.are.equal(0, g1:init())
        assert.are.equal(1, db_calls)

        local seen = {}
        local id1 = g1:gen()
        assert.are.equal(13, #id1)
        local p1 = Uuid.split(id1)
        assert.are.equal(wall, p1.timestamp)
        assert.are.equal(0, p1.worker_id)
        assert.are.equal(0, p1.seq)
        assert.are.equal(id1, Uuid.encode_base32(p1.raw))
        seen[id1] = true

        -- 物理时钟回拨 10 秒：单调留在原 ts 并递增 seq，零撞号
        wall = wall - 10
        local id2 = g1:gen()
        local p2 = Uuid.split(id2)
        assert.are.equal(p1.timestamp, p2.timestamp)
        assert.are.equal(1, p2.seq)
        assert.is_true(id2 > id1)
        seen[id2] = true

        -- 批量生成 50 个，运行期全程 0 DB 调用
        local batch = g1:gen(50)
        assert.are.equal(50, #batch)
        for i = 1, #batch do
            assert.is_nil(seen[batch[i]])
            seen[batch[i]] = true
        end
        assert.are.equal(1, db_calls)

        -- 1 秒内快重启模拟：新实例 g2 启动再领一次 worker_id (= 1)，同物理秒绝不与 g1 撞号
        wall = 1710000000
        local g2 = Uuid.new({
            rpc = fake_rpc,
            now_fn = function()
                return wall
            end,
        })
        assert.are.equal(1, g2:init())
        local id_restart = g2:gen()
        assert.is_nil(seen[id_restart])
        assert.are.equal(1, Uuid.split(id_restart).worker_id)

        -- 边界值：0 与 63 位最大值 math.maxinteger Crockford Base32 往返完全精确且保持字典序
        local b0 = Uuid.encode_base32(0)
        local bmax = Uuid.encode_base32(math.maxinteger)
        assert.are.equal(13, #b0)
        assert.are.equal(13, #bmax)
        assert.are.equal(0, Uuid.decode_base32(b0))
        assert.are.equal(math.maxinteger, Uuid.decode_base32(bmax))
        assert.is_true(b0 < id1 and id1 < bmax)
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

        -- server_meta 未设置开服时间时允许起服，is_opened=false，open_day=1
        local meta_doc = nil
        local mock_rpc = {
            call = function(_addr, cmd)
                assert.are.equal("find_one", cmd)
                return base_error.succ, meta_doc
            end,
            call_no_timeout = function(_addr, cmd, _col, _q, fields)
                assert.are.equal("store_fields", cmd)
                meta_doc = { _id = "server", open_time = fields.open_time }
                return base_error.succ, 1
            end,
        }
        server_meta.set_deps({ multicast = mock_mc, datacenter = mock_dc, rpc = mock_rpc })
        assert.is_nil(server_meta.init())
        local meta_changes = {}
        assert.is_true(server_meta.attach(function(new_ts)
            meta_changes[#meta_changes + 1] = new_ts
        end))
        assert.is_false(server_meta.is_opened(t2))
        assert.are.equal(1, server_meta.open_day(t2, cal))

        -- 动态设置开服时间（未来时刻）：设置前/开服前 open_day 仍返回 1，到达后递增
        local open_ts = calendar.parse_datetime("2024-01-10 10:00:00", cal)
        local ok_set = server_meta.set_open_time(open_ts, { env = "prod", now = t2 })
        assert.is_true(ok_set)
        assert.are.same({ open_ts }, meta_changes)
        assert.is_false(server_meta.is_opened(open_ts - 1))
        assert.are.equal(1, server_meta.open_day(open_ts - 86400 * 3, cal))
        assert.is_true(server_meta.is_opened(open_ts))
        assert.are.equal(1, server_meta.open_day(open_ts, cal))
        assert.are.equal(2, server_meta.open_day(calendar.parse_datetime("2024-01-11 05:00:00", cal), cal))

        -- prod 已开服后修改未传 force=true 被拒绝
        local ok_deny, err_deny = server_meta.set_open_time(open_ts + 3600, { env = "prod", now = open_ts + 10 })
        assert.is_false(ok_deny)
        assert.matches("force=true", err_deny)
        assert.is_true(server_meta.set_open_time(open_ts + 3600, { env = "prod", now = open_ts + 10, force = true }))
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
