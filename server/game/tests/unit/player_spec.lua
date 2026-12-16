local class = require("class")
local base_error = require("base_error")
local orm = require("orm")
local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local clock = require("game.clock")
local PlayerModule = require("player.module")
local Registry = require("player.registry")
local Modules = require("player.modules")
local Scope = require("testkit.modules")

---@param update table
local function assert_no_path_conflicts(update)
    local paths = {}
    local seen = {}
    for _, op in ipairs({ "$set", "$unset" }) do
        local payload = update[op]
        if type(payload) == "table" then
            for path in pairs(payload) do
                assert(not seen[path], "MongoDB 更新路径重复冲突: " .. tostring(path))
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
                error(string.format("MongoDB 更新路径父子冲突 (Error 40): '%s' vs '%s'", a, b))
            end
        end
    end
end

---@param doc table
---@param update table
local function apply_mongo_update(doc, update)
    assert_no_path_conflicts(update)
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

---@param extra_proto string?
---@return table
local function compile_test_save_schema(extra_proto)
    local tmp_dir = os.tmpname()
    os.remove(tmp_dir)
    assert(os.execute(string.format('mkdir -p "%s"', tmp_dir)))
    local out_file = tmp_dir .. "/schema.lua"
    local f1 = assert(io.open(tmp_dir .. "/demo.proto", "w"))
    f1:write([[
syntax = "proto3";
package save;
message DemoData {
  int64 echo_count = 1;
  int64 daily_echo_count = 2;
  string last_message = 3;
  int64 inbox_count = 4;
  int64 last_new_day = 5;
}
]])
    f1:close()
    local has_extra = type(extra_proto) == "string" and extra_proto ~= ""
    if has_extra then
        local f2 = assert(io.open(tmp_dir .. "/extra.proto", "w"))
        f2:write(extra_proto)
        f2:close()
    end
    local f3 = assert(io.open(tmp_dir .. "/player.proto", "w"))
    f3:write([[
syntax = "proto3";
package save;
message PlayerSave {
  string account = 1;
  int64 created_at = 2;
  int64 last_login_at = 3;
  int64 last_day_index = 4;
  int64 last_week_index = 5;
  map<string, bool> flags = 6;
  map<string, bool> applied_migrations = 7;
  string name = 8;
}
]])
    f3:close()
    assert(os.execute(string.format('sh tools/gen_save_schema.sh "%s" "%s"', tmp_dir, out_file)))
    local compiled = assert(loadfile(out_file, "t"))()
    os.execute(string.format('rm -rf "%s"', tmp_dir))
    return compiled
end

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

    it("模块 on_load 或 ORM 结构校验异常时 fail-closed 返回 false 且不产生脏状态；新模块补齐与干净加载零写库", function()
        local BadMod = setmetatable(class(), { __index = PlayerModule })
        BadMod.name = "bad_mod"
        function BadMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function BadMod:on_load()
            error("corrupt module payload")
        end

        local alerts = {}
        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.alert"] = {
                emit = function(tag, action, msg)
                    alerts[#alerts + 1] = { tag = tag, action = action, msg = msg }
                end,
            },
            ["network.rpc"] = {},
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg_bad = Registry.build({ BadMod }, protocol)
        local p_bad = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg_bad,
            config = make_config(),
        })

        local ok, err = p_bad:load({
            player_id = "100001",
            data = {
                account = "alice",
                created_at = 1700000000,
            },
            modules = {},
        })
        assert.is_false(ok)
        assert.truthy(tostring(err):find("corrupt module payload", 1, true))
        assert.is_false(p_bad:has_dirty())

        -- 损坏字段类型、data 内未知字段或顶层多余字段时 fail-closed 拒载并告警
        local reg_demo = Registry.build(Modules, protocol)
        local p_demo = Player:new({
            player_id = "100002",
            account = "bob",
            registry = reg_demo,
            config = make_config(),
        })
        local ok_type = p_demo:load({
            player_id = "100002",
            data = {
                account = "bob",
                created_at = "not-an-integer",
            },
            modules = {},
        })
        assert.is_false(ok_type)
        assert.is_false(p_demo:has_dirty())

        local ok_unknown = p_demo:load({
            player_id = "100002",
            data = {
                account = "bob",
                created_at = 1700000000,
                unexpected_field = 123,
            },
            modules = {},
        })
        assert.is_false(ok_unknown)
        assert.is_false(p_demo:has_dirty())

        local ok_unknown_top = p_demo:load({
            player_id = "100002",
            unexpected_top = 123,
            data = { account = "bob", created_at = 1700000000 },
            modules = {},
        })
        assert.is_false(ok_unknown_top)
        assert.is_false(p_demo:has_dirty())
        assert.is_true(#alerts >= 4)

        -- 已有完整四字段存档加载后为干净态，flush_save 不访问数据库
        assert.is_true(p_demo:load({
            _id = "mongo-oid-1",
            player_id = "100002",
            _save_seq = 5,
            data = {
                account = "bob",
                name = "Bob",
                created_at = 1700000000,
                last_login_at = 1700000010,
                last_day_index = 19700,
                last_week_index = 2814,
                flags = { vip = true },
                applied_migrations = {},
            },
            modules = { demo = { echo_count = 7, daily_echo_count = 2, last_message = "ok" } },
        }))
        assert.is_false(p_demo:has_dirty())
        assert.are.equal("Bob", p_demo.data.name)
        assert.are.equal(5, p_demo.save_seq)
        assert.are.equal(7, p_demo.modules.demo.data.echo_count)
        assert.is_true(p_demo:flush_save())

        -- 老档缺失新增持久化模块时自动执行 on_create 并标脏
        assert.is_true(p_demo:load({
            player_id = "100002",
            data = {
                account = "bob",
                created_at = 1700000000,
            },
            modules = {},
        }))
        assert.are.equal(0, p_demo.modules.demo.data.echo_count)
        assert.is_true(p_demo:has_dirty())
    end)

    it("ORM 自动标脏与 pending_save 支持并发存盘等待、存盘期间新增写不丢失与失败保留未交接增量", function()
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
                call_no_timeout = function(_addr, cmd, arg1, arg2, arg3, arg4)
                    if cmd == "insert" then
                        return base_error.succ, 1
                    end
                    if cmd == "flush_player" then
                        return base_error.succ, {
                            ok = true,
                            status = "committed",
                            accepted = true,
                            committed = true,
                        }
                    end
                    assert.are.equal("save_player", cmd)
                    assert.are.equal("100001", arg1)
                    assert.is_number(arg2)
                    if db_gate_co == "arm" then
                        db_gate_co = coroutine.running()
                        coroutine.yield()
                    end
                    if fail_next_write then
                        fail_next_write = false
                        return base_error.call_fail, nil
                    end
                    writes[#writes + 1] = table.deep_copy(arg3)
                    if matched_override ~= 1 then
                        return base_error.succ, {
                            ok = false,
                            status = "rejected",
                            accepted = false,
                            committed = false,
                            reason = "capacity_limit",
                        }
                    end
                    return base_error.succ, {
                        ok = true,
                        status = arg4 and "committed" or "accepted",
                        accepted = true,
                        committed = arg4 == true,
                    }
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
        player.modules.demo.data.echo_count = 1
        assert.is_true(player:has_dirty())
        local snap = assert(player:begin_async_save())
        assert.is_table(snap)
        assert.is_true(player.saving)
        assert.is_not_nil(player.pending_save)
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

        -- 存盘在途期间发生新修改，由 ORM 自动追踪
        player.modules.demo.data.echo_count = 2

        -- flush_save 挂起等待 co1
        local co2_res
        local co2 = coroutine.create(function()
            co2_res = player:flush_save()
        end)
        assert.is_true(coroutine.resume(co2))
        assert.are.equal("suspended", coroutine.status(co2))

        -- 释放 co1，释放 pending_save 并唤醒 co2（此时新修改仍在 ORM 中保持脏态）
        db_gate_co = nil
        assert.is_true(coroutine.resume(co1))
        assert.is_true(co1_res)
        assert.are.equal(1, #writes)
        assert.are.same({ ["$set"] = { ["modules.demo.echo_count"] = 1 } }, writes[1])
        assert.is_nil(player.pending_save)
        assert.is_true(player:has_dirty())
        assert.are.equal(1, #ready_cos)
        assert.are.equal(co2, ready_cos[1])

        -- 恢复 co2，写出 echo_count == 2 后彻底干净
        assert.is_true(coroutine.resume(co2))
        assert.is_true(co2_res)
        assert.are.equal(2, #writes)
        assert.are.same({ ["$set"] = { ["modules.demo.echo_count"] = 2 } }, writes[2])
        assert.is_false(player:has_dirty())
        assert.are.equal(2, save_metrics.ok)

        -- DB 写失败或 matched ~= 1 时保留 pending_save，后续新增变更也不丢失且按序落盘
        player.modules.demo.data.echo_count = 3
        fail_next_write = true
        local ok_fail = player:flush_save()
        assert.is_false(ok_fail)
        assert.is_not_nil(player.pending_save)
        assert.is_true(player:has_dirty())
        assert.are.equal(1, save_metrics.fail)

        player.modules.demo.data.last_message = "after-fail"
        matched_override = 0
        local ok_unmatched = player:flush_save()
        assert.is_false(ok_unmatched)
        assert.is_not_nil(player.pending_save)
        assert.is_true(player:has_dirty())
        assert.are.equal(2, save_metrics.fail)

        -- 恢复后重试：先落盘 pending_save(echo_count=3)，再落盘新增脏数据(last_message)
        matched_override = 1
        assert.is_true(player:flush_save())
        assert.is_false(player:has_dirty())
        assert.is_nil(player.pending_save)
        assert.are.same({ ["$set"] = { ["modules.demo.echo_count"] = 3 } }, writes[4])
        assert.are.same({ ["$set"] = { ["modules.demo.last_message"] = "after-fail" } }, writes[5])
    end)

    it("ORM 写入期拦截非法数据；迁移在 on_load 之前执行并触发整份重写（含删除整模块无路径冲突与导出失败留标重试）", function()
        local db_updates = {}
        local alerts = {}
        local load_trace = {}
        local observed_in_on_load = nil
        local fail_export_once = false

        local CacheMod = setmetatable(class(), { __index = PlayerModule })
        CacheMod.name = "cache_spy"
        function CacheMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
            self.cached_echo = 0
        end

        function CacheMod:on_load()
            load_trace[#load_trace + 1] = "on_load"
            self.cached_echo = self.player.modules.demo.data.echo_count
            observed_in_on_load = self.cached_echo
        end

        local fake_orm = setmetatable({
            export = function(doc)
                if fail_export_once then
                    fail_export_once = false
                    error("simulated full rewrite export failure")
                end
                return orm.export(doc)
            end,
        }, { __index = orm })

        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            orm = fake_orm,
            ["game.alert"] = {
                emit = function(tag, action, msg, meta)
                    alerts[#alerts + 1] = { tag = tag, action = action, msg = msg, meta = meta }
                end,
            },
            ["network.rpc"] = {
                call_no_timeout = function(_addr, cmd, _arg1, _arg2, arg3, arg4)
                    if cmd == "save_player" then
                        db_updates[#db_updates + 1] = table.deep_copy(arg3)
                        return base_error.succ, {
                            ok = true,
                            status = arg4 and "committed" or "accepted",
                            accepted = true,
                            committed = arg4 == true,
                        }
                    end
                    return base_error.succ, 1
                end,
            },
            ["player.migrations"] = {
                list = {
                    {
                        id = "20260401_rename_old_echo",
                        raw_fn = function(raw_doc)
                            load_trace[#load_trace + 1] = "raw_fn"
                            raw_doc.data.legacy_field = nil
                            raw_doc.modules.old_removed_mod = nil
                            local d = raw_doc.modules and raw_doc.modules.demo
                            if type(d) == "table" and d.legacy_echo ~= nil then
                                d.echo_count = tonumber(d.legacy_echo) or 0
                                d.legacy_echo = nil
                            end
                        end,
                    },
                    {
                        id = "20260402_bonus_before_on_load",
                        fn = function(p)
                            load_trace[#load_trace + 1] = "biz_fn"
                            p.modules.demo.data.echo_count = p.modules.demo.data.echo_count + 1
                        end,
                    },
                },
                apply = require("player.migrations").apply,
                apply_raw = require("player.migrations").apply_raw,
            },
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local reg = Registry.build({ Modules[1], CacheMod }, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            config = make_config(),
        })
        assert.is_true(player:create_initial_doc())

        -- 写入错误类型、未定义字段、保留前缀、非法 BSON 键与含 NUL 字符串时即时报错且不标脏
        assert.has_error(function()
            player.modules.demo.data.echo_count = "bad_type"
        end)
        assert.has_error(function()
            player.modules.demo.data.unknown_field = 1
        end)
        assert.has_error(function()
            player.data.flags["bad.key"] = true
        end)
        assert.has_error(function()
            player.data.flags["__dirty"] = true
        end)
        assert.has_error(function()
            player.modules.demo.data.last_message = "abc\0def"
        end)
        assert.is_false(player:has_dirty())

        -- player:save() 标记即时异步存盘（不阻塞队列）
        assert.is_false(player.need_immediate_save)
        player:save()
        assert.is_true(player.need_immediate_save)

        -- raw_fn 删掉 data.legacy_field、modules.demo.legacy_echo 以及整块 modules.old_removed_mod；
        -- 业务迁移在 on_load 之前把 echo_count 从 99 升为 100，on_load 缓存必须读到 100
        local stored_doc = {
            player_id = "100001",
            _save_seq = 0,
            data = {
                account = "alice",
                created_at = 1700000000,
                legacy_field = 100,
                applied_migrations = {},
            },
            modules = {
                demo = { legacy_echo = "99", daily_echo_count = 1, last_message = "old" },
                old_removed_mod = { obsolete = true },
            },
        }
        assert.is_true(player:load(stored_doc))
        assert.are.same({ "raw_fn", "biz_fn", "on_load" }, load_trace)
        assert.are.equal(100, observed_in_on_load)
        assert.are.equal(100, player.modules.cache_spy.cached_echo)
        assert.is_true(player.data.applied_migrations["20260401_rename_old_echo"])
        assert.is_true(player.data.applied_migrations["20260402_bonus_before_on_load"])
        assert.is_true(player.need_full_rewrite)
        assert.is_true(player:has_dirty())

        -- 整份导出失败时按模块采集异常处理：告警、本次不写、保留 need_full_rewrite 下次重试
        fail_export_once = true
        local ok_fail_exp = player:flush_save()
        assert.is_false(ok_fail_exp)
        assert.are.equal(0, #db_updates)
        assert.is_true(player.need_full_rewrite)
        assert.are.equal("module_save_failed", alerts[#alerts].action)

        -- 重试整份重写：只发 $set data 与 $set modules，无 $unset，无路径冲突（不触发 MongoDB 40 号错误）
        assert.is_true(player:flush_save())
        assert.is_false(player.need_full_rewrite)
        assert.are.equal(1, #db_updates)
        assert.is_nil(db_updates[1]["$unset"])
        assert.is_table(db_updates[1]["$set"].data)
        assert.is_table(db_updates[1]["$set"].modules)
        assert.are.equal(100, db_updates[1]["$set"].modules.demo.echo_count)
        assert.is_nil(db_updates[1]["$set"].modules.old_removed_mod)
        assert.is_true(db_updates[1]["$set"].data.applied_migrations["20260401_rename_old_echo"])
        assert.is_true(db_updates[1]["$set"].data.applied_migrations["20260402_bonus_before_on_load"])

        apply_mongo_update(stored_doc, db_updates[1])
        assert.is_nil(stored_doc.data.legacy_field)
        assert.is_nil(stored_doc.modules.demo.legacy_echo)
        assert.is_nil(stored_doc.modules.old_removed_mod)

        -- 二次加载不再触发迁移、不再整份重写且保持干净态
        load_trace = {}
        assert.is_true(player:load(stored_doc))
        assert.are.same({ "on_load" }, load_trace)
        assert.are.equal(100, player.modules.demo.data.echo_count)
        assert.is_false(player.need_full_rewrite)
        assert.is_false(player:has_dirty())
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
        player.state = "online"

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
        player.modules.demo.data.daily_echo_count = 9
        local d1, w1 = player:check_rollover()
        assert.is_true(d1)
        assert.is_true(w1)
        assert.are.equal(0, player.modules.demo.data.daily_echo_count)
        assert.are.equal(1, week_calls)
        assert.are.equal(1, #enqueued)
        local frame = assert(protocol.decode_frame(enqueued[1]))
        assert.are.equal("NewDayPush", protocol.name_of(frame.id))
        local body = protocol.decode_payload("NewDayPush", frame.payload)
        assert.are.equal(player.data.last_day_index, body.day_index)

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
                    p.data.flags.step1 = true
                end,
            },
            {
                id = "002_upgrade",
                fn = function(p)
                    trace[#trace + 1] = "m2"
                    if should_fail_m2 then
                        error("transient failure")
                    end
                    p.data.flags.step2 = true
                end,
            },
            {
                id = "003_finalize",
                fn = function(p)
                    trace[#trace + 1] = "m3"
                    p.data.flags.step3 = true
                end,
            },
        }

        local ok1, applied1, failed1 = Mig.apply(player, list)
        assert.is_false(ok1)
        assert.are.equal(1, applied1)
        assert.are.equal("002_upgrade", failed1)
        assert.are.same({ "m1", "m2" }, trace)
        assert.is_true(player.data.applied_migrations["001_init"])
        assert.is_nil(player.data.applied_migrations["002_upgrade"])
        assert.is_nil(player.data.applied_migrations["003_finalize"])
        assert.is_true(player:has_dirty())

        -- 修复 m2 后重试：跳过 m1，按序完成 m2 与 m3
        should_fail_m2 = false
        local ok2, applied2 = Mig.apply(player, list)
        assert.is_true(ok2)
        assert.are.equal(2, applied2)
        assert.are.same({ "m1", "m2", "m2", "m3" }, trace)
        assert.is_true(player.data.applied_migrations["002_upgrade"])
        assert.is_true(player.data.applied_migrations["003_finalize"])

        -- 再次执行全部跳过；禁止使用 '__' 保留前缀的迁移 ID
        local ok3, applied3 = Mig.apply(player, list)
        assert.is_true(ok3)
        assert.are.equal(0, applied3)
        assert.error_matches(function()
            Mig.apply(player, { { id = "__bad_id", fn = function() end } })
        end, "以 '__' 开头")
    end)

    it("收件箱 apply_claimed_inbox_ops 隔离毒消息、记录审计日志且严格在玩家存档落库成功后才 mark_done", function()
        local ThrowMod = setmetatable(class(), { __index = PlayerModule })
        ThrowMod.name = "throw_inbox"
        function ThrowMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function ThrowMod:on_inbox(op)
            if op.kind == "boom_kind" then
                error("inbox handler boom")
            end
            return false
        end

        local events = {}
        local audits = {}
        local fail_update = true

        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.audit"] = {
                emit = function(event, fields)
                    audits[#audits + 1] = { event = event, fields = table.deep_copy(fields) }
                end,
            },
            ["game.inbox"] = {
                mark_done = function(ids)
                    events[#events + 1] = { "mark_done", table.deep_copy(ids) }
                    return #ids
                end,
            },
            ["network.rpc"] = {
                call_no_timeout = function(_addr, cmd, _arg1, _arg2, _arg3, wait_commit)
                    if cmd == "insert" then
                        return base_error.succ, 1
                    end
                    if cmd == "save_player" then
                        if fail_update then
                            events[#events + 1] = { "update_fail" }
                            return base_error.call_fail, nil
                        end
                        events[#events + 1] = { "update_ok" }
                        return base_error.succ, {
                            ok = true,
                            status = wait_commit and "committed" or "accepted",
                            accepted = true,
                            committed = wait_commit == true,
                        }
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
        local reg = Registry.build({ Modules[1], ThrowMod }, protocol)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            config = make_config(),
        })
        assert.is_true(player:create_initial_doc())

        -- 同时应用有效条目与两类毒消息（未知 kind 与抛错），毒消息绝不阻塞后续有效条目
        local applied, failed_ops = player:apply_claimed_inbox_ops({
            { _id = "op-1", player_id = "100001", kind = "demo_grant",          payload = { count = 3 } },
            { _id = "op-2", player_id = "100001", kind = "unknown_future_kind", payload = {} },
            { _id = "op-3", player_id = "100001", kind = "boom_kind",           payload = {} },
            { _id = "op-4", player_id = "100001", kind = "demo_grant",          payload = { count = 2 } },
        })
        assert.are.equal(2, applied)
        assert.are.equal(5, player.modules.demo.data.echo_count)
        assert.are.same({ "op-1", "op-4" }, player.claimed_inbox_ids)
        assert.are.equal(2, #failed_ops)
        assert.are.equal("op-2", failed_ops[1].op_id)
        assert.are.equal("op-3", failed_ops[2].op_id)
        assert.is_truthy(failed_ops[2].error:find("inbox handler boom", 1, true))
        assert.are.same({}, events)

        -- 存盘失败时不调用 mark_done
        assert.is_false(player:flush_save())
        assert.are.same({ { "update_fail" } }, events)

        -- 存盘成功后先落盘再 mark_done op-1 与 op-4（毒消息 op-2/op-3 不进入 done）
        fail_update = false
        assert.is_true(player:flush_save())
        assert.are.same({
            { "update_fail" },
            { "update_ok" },
            { "mark_done",  { "op-1", "op-4" } },
        }, events)
        assert.are.same({}, player.claimed_inbox_ids)
        assert.is_false(player:has_dirty())

        -- 审计事件涵盖 inbox_applied / inbox_failed / inbox_done
        local audit_counts = {}
        for i = 1, #audits do
            local ev = audits[i].event
            audit_counts[ev] = (audit_counts[ev] or 0) + 1
        end
        assert.are.same({
            inbox_applied = 2,
            inbox_failed = 2,
            inbox_done = 1,
        }, audit_counts)
    end)

    it("按模块独立 ORM 异常隔离：单模块 commit_mongo 抛错不影响正常模块落盘与 handoff_save 关服，但阻断特殊业务确认", function()
        local test_schema = compile_test_save_schema([[
syntax = "proto3";
package save;
message BadData {
  int64 val = 1;
}
]])
        local BadMod = setmetatable(class(), { __index = PlayerModule })
        BadMod.name = "bad"
        BadMod.schema = "BadData"
        function BadMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function BadMod:on_create()
            self.data.val = 0
        end

        local fail_bad_commit = true
        local bad_orm_ref = nil
        local done_calls = {}
        local mail_calls = 0
        local updates = {}
        local save_metrics = { ok = 0, fail = 0 }
        local alerts = {}
        local audits = {}

        local fake_orm = setmetatable({
            commit_mongo = function(doc, opts)
                if fail_bad_commit and doc == bad_orm_ref then
                    error("simulated bad module commit failure")
                end
                return orm.commit_mongo(doc, opts)
            end,
        }, { __index = orm })

        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            orm = fake_orm,
            ["game.audit"] = {
                emit = function(ev, fields)
                    audits[#audits + 1] = { event = ev, fields = table.deep_copy(fields) }
                end,
            },
            ["game.alert"] = {
                emit = function(tag, action, msg, meta)
                    alerts[#alerts + 1] = { tag = tag, action = action, msg = msg, meta = meta }
                end,
            },
            ["game.inbox"] = {
                mark_done = function(ids)
                    done_calls[#done_calls + 1] = table.deep_copy(ids)
                    return #ids
                end,
            },
            ["network.rpc"] = {
                call_no_timeout = function(addr, cmd, _arg1, _arg2, arg3, wait_commit)
                    if addr == ".mail" and cmd == "send" then
                        mail_calls = mail_calls + 1
                        return base_error.succ, { _id = "m-1" }
                    end
                    if cmd == "save_player" then
                        updates[#updates + 1] = table.deep_copy(arg3)
                        return base_error.succ, {
                            ok = true,
                            status = wait_commit and "committed" or "accepted",
                            accepted = true,
                            committed = wait_commit == true,
                        }
                    end
                    if cmd == "flush_player" then
                        return base_error.succ, {
                            ok = true,
                            status = "committed",
                            accepted = true,
                            committed = true,
                        }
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
        local reg = Registry.build({ Modules[1], BadMod }, protocol, test_schema)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            save_schema = test_schema,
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
        bad_orm_ref = player.modules.bad.data

        -- 同时修改正常模块 demo、顶层 flags、异常模块 bad，并附带收件箱与待发邮件
        local applied, failed_ops = player:apply_claimed_inbox_ops({
            { _id = "op-iso-1", player_id = "100001", kind = "demo_grant", payload = { count = 2 } },
        })
        assert.are.equal(1, applied)
        assert.are.equal(0, #failed_ops)
        player:queue_pending_mail({
            biz_id = "mail-iso-1",
            title = "隔离测试",
            content = "c",
            attachments = { { id = 1, count = 1 } },
            source = "overflow",
        })
        player.data.flags.note = true
        player.modules.bad.data.val = 99

        -- 1. flush_save：正常模块 demo + 顶层 flags 合并落盘，异常模块 bad 保留脏态并告警，但保守阻断 mark_done 与发信
        local ok1, err1, det1 = player:flush_save()
        assert.is_false(ok1)
        assert.matches("bad", tostring(err1))
        assert.is_true(det1.accepted)
        assert.are.equal(1, #updates)
        assert.are.equal(2, updates[1]["$set"]["modules.demo.echo_count"])
        assert.is_true(updates[1]["$set"]["data.flags.note"])
        assert.is_nil(updates[1]["$set"]["modules.bad.val"])
        assert.is_false(orm.is_dirty(player.data))
        assert.is_false(orm.is_dirty(player.modules.demo.data))
        assert.is_true(orm.is_dirty(player.modules.bad.data))
        assert.is_nil(player.pending_save)
        assert.are.equal(0, #done_calls)
        assert.are.equal(0, mail_calls)
        assert.are.equal(1, save_metrics.fail)
        assert.are.equal("module_save_failed", alerts[1].action)

        -- 2. handoff_save（下线/关服）：即使 bad 仍抛错，正常新改动照常交接，跳过坏模块告警并返回 true，绝不阻塞关服
        player.modules.demo.data.echo_count = 3
        local ok_handoff = player:handoff_save()
        assert.is_true(ok_handoff)
        assert.are.equal(2, #updates)
        assert.are.equal(3, updates[2]["$set"]["modules.demo.echo_count"])
        assert.are.equal(0, #done_calls)
        assert.are.equal(0, mail_calls)
        local saw_handoff_alert = false
        for i = 1, #alerts do
            if alerts[i].action == "handoff_partial_save" then
                saw_handoff_alert = true
            end
        end
        assert.is_true(saw_handoff_alert)

        -- 3. 异常恢复后重试 flush_save：坏模块独立落盘成功
        fail_bad_commit = false
        assert.is_true(player:flush_save())
        assert.are.equal(3, #updates)
        assert.are.equal(99, updates[3]["$set"]["modules.bad.val"])
        assert.is_false(orm.is_dirty(player.modules.bad.data))
        assert.is_false(player:has_dirty())
    end)

    it("存盘 RPC 抛异常时 <close> 守卫释放 saving 锁、保留 pending_save 并唤醒等待者", function()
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
                call_no_timeout = function(_addr, cmd, _pid, _seq, update, wait_commit)
                    if cmd == "insert" then
                        return base_error.succ, 1
                    end
                    if cmd == "flush_player" then
                        return base_error.succ, {
                            ok = true,
                            status = "committed",
                            accepted = true,
                            committed = true,
                        }
                    end
                    if db_gate_co == "arm" then
                        db_gate_co = coroutine.running()
                        coroutine.yield()
                        if throw_after_yield then
                            throw_after_yield = false
                            error("simulated db rpc panic")
                        end
                    end
                    writes[#writes + 1] = table.deep_copy(update)
                    return base_error.succ, {
                        ok = true,
                        status = wait_commit and "committed" or "accepted",
                        accepted = true,
                        committed = wait_commit == true,
                    }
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

        player.data.flags.touched = true
        player.modules.demo.data.echo_count = 15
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

        -- co1 抛异常后 <close> 守卫必须清理 saving、唤醒 co2 且保留 pending_save
        db_gate_co = nil
        assert.is_true(coroutine.resume(co1))
        assert.is_false(co1_ok)
        assert.is_truthy(tostring(co1_err):find("simulated db rpc panic", 1, true))
        assert.is_false(player.saving)
        assert.is_not_nil(player.pending_save)
        assert.is_true(player:has_dirty())
        assert.are.equal(1, #ready_cos)
        assert.are.equal(co2, ready_cos[1])

        -- 恢复 co2 完成落盘
        assert.is_true(coroutine.resume(co2))
        assert.is_true(co2_res)
        assert.is_false(player:has_dirty())
        assert.is_nil(player.pending_save)
        assert.are.equal(1, #writes)
        assert.are.equal(15, writes[1]["$set"]["modules.demo.echo_count"])
        assert.is_true(writes[1]["$set"]["data.flags.touched"])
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

    it("认领后存档前崩溃绝不重发且可被 list_stuck 发现；队外 mark_done 并发新增 claimed 条目不丢失", function()
        local docs = {
            ["op-crash"] = {
                _id = "op-crash",
                player_id = "100001",
                kind = "demo_grant",
                payload = { count = 10 },
                status = "pending",
                created_at = 1700000000,
            },
        }
        local done_co = nil
        local done_batches = {}
        local pause_mark_done = false

        local fake_rpc = {
            call_no_timeout = function(_addr, cmd, col, arg1, arg2, arg3)
                if cmd == "save_player" then
                    return base_error.succ, {
                        ok = true,
                        status = arg3 and "committed" or "accepted",
                        accepted = true,
                        committed = arg3 == true,
                    }
                end
                if cmd == "flush_player" then
                    return base_error.succ, {
                        ok = true,
                        status = "committed",
                        accepted = true,
                        committed = true,
                    }
                end
                if col == "players" then
                    return base_error.succ, 1
                end
                if col == "pending_ops" and cmd == "find_and_modify" then
                    local candidates = {}
                    for _, d in pairs(docs) do
                        if d.player_id == arg1.query.player_id and d.status == arg1.query.status then
                            candidates[#candidates + 1] = d
                        end
                    end
                    table.sort(candidates, function(a, b)
                        if (a.created_at or 0) ~= (b.created_at or 0) then
                            return (a.created_at or 0) < (b.created_at or 0)
                        end
                        return a._id < b._id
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
                if col == "pending_ops" and cmd == "update_many_fields" then
                    if pause_mark_done then
                        done_co = coroutine.running()
                        coroutine.yield("paused_in_mark_done")
                    end
                    local ids = arg1._id["$in"]
                    done_batches[#done_batches + 1] = table.deep_copy(ids)
                    local n = 0
                    for i = 1, #ids do
                        local d = docs[ids[i]]
                        if d and d.status == arg1.status then
                            for k, v in pairs(arg2) do
                                d[k] = v
                            end
                            n = n + 1
                        end
                    end
                    return base_error.succ, n
                end
                return base_error.succ, 1
            end,
            call = function(_addr, cmd, col, filter)
                assert.are.equal("find", cmd)
                assert.are.equal("pending_ops", col)
                local rows = {}
                for _, d in pairs(docs) do
                    for _, branch in ipairs(filter["$or"] or {}) do
                        if d.status == branch.status then
                            if branch.claimed_at == nil or (d.claimed_at or 0) <= branch.claimed_at["$lte"] then
                                rows[#rows + 1] = table.deep_copy(d)
                                break
                            end
                        end
                    end
                end
                return base_error.succ, rows
            end,
        }

        local scope = Scope.new({
            skynet = {
                time = function() return 1700000000 end,
                wait = function() coroutine.yield() end,
                wakeup = function() end,
            },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.audit"] = { emit = function() end },
            ["network.rpc"] = fake_rpc,
            ["game.inbox"] = false,
            ["player.player"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local inbox = require("game.inbox")
        local Player = require("player.player")
        local reg = Registry.build(Modules, protocol)

        -- 1. 模拟在原子认领并应用到内存后、尚未落盘前进程崩溃
        local p1 = Player:new({ player_id = "100001", account = "alice", registry = reg, config = make_config() })
        assert.is_true(p1:create_initial_doc())
        local ops1 = inbox.claim_batch("100001", 10, ".database", {
            rpc = fake_rpc,
            now = 1700000000,
            filter_expired = false,
        })
        assert.are.equal(1, #ops1)
        assert.are.equal("claimed", docs["op-crash"].status)
        assert.are.equal(1, p1:apply_claimed_inbox_ops(ops1))
        -- 崩溃：不调用 flush_save，直接丢弃 p1

        -- 2. 重启后新实例再次认领：op-crash 仍为 claimed 绝不重复认领，且 60 秒后可被 list_stuck 暴露供对账补发
        local ops_after_crash = inbox.claim_batch("100001", 10, ".database", {
            rpc = fake_rpc,
            now = 1700000010,
            filter_expired = false,
        })
        assert.are.equal(0, #ops_after_crash)
        local stuck = inbox.list_stuck({ rpc = fake_rpc, now = 1700000100, stale_sec = 60 })
        assert.are.equal(1, #stuck)
        assert.are.equal("op-crash", stuck[1]._id)
        assert.are.equal("claimed", stuck[1].status)

        -- 3. 队外异步存盘在 mark_done 让出期间，新认领并应用的 op-b 保留在 claimed_inbox_ids 中不被误清
        docs["op-a"] = {
            _id = "op-a",
            player_id = "100001",
            kind = "demo_grant",
            payload = { count = 4 },
            status = "pending",
            created_at = 1700000010,
        }
        docs["op-b"] = {
            _id = "op-b",
            player_id = "100001",
            kind = "demo_grant",
            payload = { count = 6 },
            status = "pending",
            created_at = 1700000020,
        }
        local p2 = Player:new({ player_id = "100001", account = "alice", registry = reg, config = make_config() })
        assert.is_true(p2:create_initial_doc())
        local claimed_a = inbox.claim_next("100001", ".database", {
            rpc = fake_rpc,
            now = 1700000020,
            filter_expired = false,
        })
        assert.are.equal(1, p2:apply_claimed_inbox_ops({ claimed_a }))
        local snap = assert(p2:begin_async_save())
        pause_mark_done = true
        local save_co = coroutine.create(function()
            return p2:commit_save_snapshot(snap)
        end)
        local ok_s1, tag_s1 = coroutine.resume(save_co)
        assert.is_true(ok_s1)
        assert.are.equal("paused_in_mark_done", tag_s1)
        assert.are.equal(save_co, done_co)

        local claimed_b = inbox.claim_next("100001", ".database", {
            rpc = fake_rpc,
            now = 1700000025,
            filter_expired = false,
        })
        assert.are.equal(1, p2:apply_claimed_inbox_ops({ claimed_b }))

        pause_mark_done = false
        local ok_s2, res_s2 = coroutine.resume(save_co)
        assert.is_true(ok_s2)
        assert.is_true(res_s2)
        assert.are.equal("done", docs["op-a"].status)
        assert.are.equal("claimed", docs["op-b"].status)
        assert.are.same({ "op-b" }, p2.claimed_inbox_ids)

        assert.is_true(p2:flush_save())
        assert.are.equal("done", docs["op-b"].status)
        assert.are.same({}, p2.claimed_inbox_ids)
        assert.are.same({ { "op-a" }, { "op-b" } }, done_batches)
    end)

    it("create_initial_doc 分两轮执行全部 on_create 再统一 ORM 导出，不丢失跨模块创角修改", function()
        local test_schema = compile_test_save_schema([[
syntax = "proto3";
package save;
message ModAData {
  int64 starter_gold = 1;
}
message ModBData {
  bool granted = 1;
}
]])

        local ModA = setmetatable(class(), { __index = PlayerModule })
        ModA.name = "mod_a"
        ModA.schema = "ModAData"
        function ModA:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function ModA:on_create()
            self.data.starter_gold = 100
        end

        local ModB = setmetatable(class(), { __index = PlayerModule })
        ModB.name = "mod_b"
        ModB.schema = "ModBData"
        function ModB:ctor(player, name)
            PlayerModule.ctor(self, player, name)
        end

        function ModB:on_create()
            self.data.granted = true
            local mod_a = self.player.modules["mod_a"]
            mod_a.data.starter_gold = mod_a.data.starter_gold + 50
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
        local reg = Registry.build({ ModA, ModB }, protocol, test_schema)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            save_schema = test_schema,
            config = make_config(),
        })

        assert.is_true(player:create_initial_doc())
        assert.is_table(inserted_doc)
        assert.are.equal(150, inserted_doc.modules.mod_a.starter_gold)
        assert.is_true(inserted_doc.modules.mod_b.granted)
        assert.is_false(player:has_dirty())
    end)

    it("玩家档落盘与附属操作解耦：inbox.mark_done 失败不误报改名失败、不阻断本批发信与卸载，普通发信留存应发审计", function()
        local done_mode = "throw"
        local update_calls = 0
        local done_calls = 0
        local mail_sends = {}
        local audits = {}
        local alerts = {}
        local save_metrics = { ok = 0, fail = 0 }

        local scope = Scope.new({
            skynet = {
                time = function() return 1700000000 end,
                wait = function() end,
                wakeup = function() end,
            },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.audit"] = {
                emit = function(ev, fields)
                    audits[#audits + 1] = { event = ev, fields = table.deep_copy(fields) }
                end,
            },
            ["game.alert"] = {
                emit = function(tag, action, msg, meta)
                    alerts[#alerts + 1] = { tag = tag, action = action, msg = msg, meta = meta }
                end,
            },
            ["game.inbox"] = {
                mark_done = function(ids)
                    done_calls = done_calls + 1
                    if done_mode == "throw" then
                        error("mark_done rpc timeout")
                    end
                    if done_mode == "false" then
                        return false, "mark_done rejected"
                    end
                    return #ids
                end,
            },
            ["network.rpc"] = {
                call_no_timeout = function(addr, cmd, col, arg1, arg2, arg3)
                    if addr == ".mail" and cmd == "send" then
                        mail_sends[#mail_sends + 1] = { player_id = col, spec = table.deep_copy(arg1) }
                        return base_error.succ, { _id = "M-" .. #mail_sends }
                    end
                    if cmd == "save_player" then
                        update_calls = update_calls + 1
                        return base_error.succ, {
                            ok = true,
                            status = arg3 and "committed" or "accepted",
                            accepted = true,
                            committed = arg3 == true,
                        }
                    end
                    if cmd == "flush_player" then
                        return base_error.succ, {
                            ok = true,
                            status = "committed",
                            accepted = true,
                            committed = true,
                        }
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
            name = "OldAlice",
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

        -- 场景 1：同批存在已认领收件箱 + 普通模块待发邮件，mark_done 抛错绝不误报存盘失败或阻断本批邮件发送
        assert.are.equal(1, player:apply_claimed_inbox_ops({
            { _id = "op-done-1", player_id = "100001", kind = "demo_grant", payload = { count = 4 } },
        }))
        player.modules.demo:send_mail_after_save({
            biz_id = "mod-mail-1",
            title = "普通模块奖励",
            content = "hi",
            attachments = { { id = 1001, count = 7 } },
            source = "quest",
        })
        -- 普通模块入队即写 mail_queued 审计留存应发明细（不额外写库）
        local queued_audit = nil
        for _, a in ipairs(audits) do
            if a.event == "mail_queued" and a.fields.biz_id == "mod-mail-1" then
                queued_audit = a.fields
            end
        end
        assert.is_not_nil(queued_audit)
        assert.are.same({ { id = 1001, count = 7 } }, queued_audit.attachments)
        assert.are.equal("quest", queued_audit.source)

        local ok_ren, err_ren = player:rename("NewAlice")
        assert.is_true(ok_ren, tostring(err_ren))
        assert.are.equal("NewAlice", player.data.name)
        assert.is_true(player.need_immediate_save)
        assert.is_true(player:flush_save())
        assert.are.equal(1, update_calls)
        assert.are.equal(1, done_calls)
        assert.are.equal(1, #mail_sends)
        assert.are.equal("mod-mail-1", mail_sends[1].spec.biz_id)
        assert.is_false(player:has_dirty())
        assert.are.same({}, player.claimed_inbox_ids)
        assert.are.equal(1, save_metrics.ok)
        assert.are.equal(0, save_metrics.fail)

        local saw_done_fail = false
        for _, a in ipairs(audits) do
            if a.event == "inbox_done_failed" then
                saw_done_fail = true
                assert.are.same({ "op-done-1" }, a.fields.op_ids)
                assert.is_truthy(tostring(a.fields.error):find("mark_done rpc timeout", 1, true))
            end
        end
        assert.is_true(saw_done_fail)
        assert.are.equal(1, #alerts)

        -- 场景 2：mark_done 返回 false 同样不阻断玩家存盘，写 inbox_done_failed 审计与告警并清队
        done_mode = "false"
        assert.are.equal(1, player:apply_claimed_inbox_ops({
            { _id = "op-done-2", player_id = "100001", kind = "demo_grant", payload = { count = 2 } },
        }))
        assert.is_true(player:flush_save())
        assert.are.equal(2, update_calls)
        assert.are.equal(2, done_calls)
        assert.is_false(player:has_dirty())
        assert.are.equal(2, save_metrics.ok)
        assert.are.equal(0, save_metrics.fail)
        assert.are.equal(2, #alerts)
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
        player.state = "online"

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

    it("新建角色预标全部已有迁移、宽限期跨天写入回放环、百条含毒消息收件箱全部隔离不阻塞", function()
        local now_ts = 1704600000
        local all_ops = {}
        -- 前 64 条均为未知 kind 毒消息，后 40 条为正常 demo_grant（总数 104）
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
            ["game.audit"] = { emit = function() end },
            ["game.inbox"] = {
                mark_done = function(ids)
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
                apply_raw = require("player.migrations").apply_raw,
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
        assert.is_true(player.data.applied_migrations["20260101_legacy_comp"])
        local ok_mig, applied = Mig.apply(player, Mig.list)
        assert.is_true(ok_mig)
        assert.are.equal(0, applied)
        assert.is_false(migration_ran)

        -- 2. 64 条毒消息全部收集入 failed_ops 且绝不阻塞后续 40 条正常消息
        local applied_n, failed_ops = player:apply_claimed_inbox_ops(all_ops)
        assert.are.equal(40, applied_n)
        assert.are.equal(64, #failed_ops)
        assert.are.equal(40, player.modules.demo.data.echo_count)
        assert.are.equal("poison-001", failed_ops[1].op_id)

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

    it("S-24/S-23/S-05 与回调语义：部分完成核对、交错存档一次发信、正常增量改名与显式错误拦截", function()
        local wall_now = 1710000000
        local audits = {}
        local alerts = {}
        local mail_sends = {}
        local db_updates = {}
        local db_docs = {}
        local on_update_hook = nil
        local fail_next_mail = false

        local scope = Scope.new({
            skynet = {
                time = function() return wall_now end,
                wait = function() end,
                wakeup = function() end,
            },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.audit"] = {
                emit = function(ev, fields)
                    audits[#audits + 1] = { event = ev, fields = table.deep_copy(fields) }
                end,
            },
            ["game.alert"] = {
                emit = function(tag, action, msg, meta)
                    alerts[#alerts + 1] = { tag = tag, action = action, msg = msg, meta = meta }
                end,
            },
            ["game.inbox"] = {
                mark_done = function(ids)
                    -- 故意模拟部分匹配：预期 2 条实际仅更新 1 条
                    return 1, #ids
                end,
            },
            ["network.rpc"] = {
                call_no_timeout = function(addr, cmd, col, arg1, arg2, arg3, arg4)
                    if addr == ".mail" and cmd == "send" then
                        if fail_next_mail then
                            fail_next_mail = false
                            return base_error.timeout
                        end
                        mail_sends[#mail_sends + 1] = { player_id = col, spec = table.deep_copy(arg1) }
                        return base_error.succ, { _id = "M-" .. #mail_sends }
                    end
                    if cmd == "insert" and col == "players" then
                        db_docs[arg1.player_id] = table.deep_copy(arg1)
                        return base_error.succ, 1
                    end
                    if cmd == "flush_player" then
                        return base_error.succ, {
                            ok = true,
                            status = "committed",
                            accepted = true,
                            committed = true,
                        }
                    end
                    if cmd == "save_player" then
                        local pid, _seq, update, wait_commit = col, arg1, arg2, arg3
                        db_updates[#db_updates + 1] = table.deep_copy(update)
                        if on_update_hook then
                            local code, res = on_update_hook({ player_id = pid }, update, wait_commit, arg4)
                            if code ~= nil then
                                return code, res
                            end
                        end
                        local d = db_docs[pid]
                        if d then
                            apply_mongo_update(d, update)
                        end
                        return base_error.succ, {
                            ok = true,
                            status = wait_commit and "committed" or "accepted",
                            accepted = true,
                            committed = wait_commit == true,
                        }
                    end
                    return base_error.succ, 1
                end,
            },
            ["player.player"] = false,
            ["player.migrations"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Player = require("player.player")
        local PlayerModule = require("player.module")
        local class = require("class")

        -- 构造带双模块（demo + bag）的注册表，验证改名时不拆写其他脏模块及 on_inbox 传递语义
        local test_schema = compile_test_save_schema([[
syntax = "proto3";
package save;
message BagData {
  int64 rename_cards = 1;
}
]])

        local BagMod = setmetatable(class(), { __index = PlayerModule })
        BagMod.name = "bag"
        BagMod.schema = "BagData"
        function BagMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
            self.inbox_mode = "pass"
            self.inbox_calls = 0
        end

        function BagMod:on_create()
            self.data.rename_cards = 2
        end

        function BagMod:on_inbox(op)
            if op.kind ~= "test_cb" then
                return false
            end
            self.inbox_calls = self.inbox_calls + 1
            if self.inbox_mode == "pass_false" then
                return false
            end
            if self.inbox_mode == "pass_nil" then
                return nil
            end
            if self.inbox_mode == "fail_false_err" then
                return false, "bag_bad_false"
            end
            if self.inbox_mode == "fail_nil_err" then
                return nil, "bag_bad_nil"
            end
            if self.inbox_mode == "throw" then
                error("bag_boom")
            end
            return true
        end

        local CatchMod = setmetatable(class(), { __index = PlayerModule })
        CatchMod.name = "catcher"
        function CatchMod:ctor(player, name)
            PlayerModule.ctor(self, player, name)
            self.handled = 0
        end

        function CatchMod:on_inbox(op)
            if op.kind == "test_cb" then
                self.handled = self.handled + 1
                return true
            end
            return false
        end

        local demo_cls = require("player.modules.demo")
        local reg = Registry.build({ demo_cls, BagMod, CatchMod }, protocol, test_schema)
        local player = Player:new({
            player_id = "100001",
            account = "alice",
            name = "InitAlice",
            registry = reg,
            save_schema = test_schema,
            config = make_config(),
        })
        assert.is_true(player:create_initial_doc())
        assert.is_nil(db_docs["100001"].outbox) -- 严禁持久化 players.outbox
        assert.are.equal("InitAlice", db_docs["100001"].data.name)

        -- 1. S-24：inbox mark_done 部分匹配 -> 记 inbox_done_partial（而非 inbox_done）并告警，且不重复应用
        local applied = player:apply_claimed_inbox_ops({
            { _id = "op-a", player_id = "100001", kind = "demo_grant", payload = { count = 2 } },
            { _id = "op-b", player_id = "100001", kind = "demo_grant", payload = { count = 3 } },
        })
        assert.are.equal(2, applied)
        assert.is_true(player:flush_save())
        assert.are.same({}, player.claimed_inbox_ids)

        local saw_partial, saw_done = false, false
        for _, a in ipairs(audits) do
            if a.event == "inbox_done_partial" then
                saw_partial = true
                assert.are.equal(2, a.fields.expected)
                assert.are.equal(1, a.fields.updated)
            elseif a.event == "inbox_done" then
                saw_done = true
            end
        end
        assert.is_true(saw_partial)
        assert.is_false(saw_done)
        assert.is_true(#alerts >= 1)

        -- 2. S-23：两轮异步存档交错时邮件不提前发；普通发信零额外清队列写库；失败/超时后后续存档与重登均不再发
        db_updates = {}
        mail_sends = {}
        audits = {}
        alerts = {}

        player.modules.demo.data.echo_count = 10
        player:queue_pending_mail({
            biz_id = "batch-1",
            title = "批次1邮件",
            content = "c1",
            attachments = { { id = 1, count = 1 } },
            source = "overflow",
        })
        local snap1 = assert(player:begin_async_save())
        -- 模拟 Save 1 在途写库期间，玩家发生第二笔变更并暂存 batch-2 邮件
        on_update_hook = function()
            on_update_hook = nil
            player.modules.demo.data.echo_count = 20
            player:queue_pending_mail({
                biz_id = "batch-2",
                title = "批次2邮件",
                content = "c2",
                attachments = { { id = 1, count = 2 } },
                source = "overflow",
            })
            return nil
        end
        assert.is_true(player:commit_save_snapshot(snap1))
        -- Save 1 仅执行 1 次 DB 写（无 outbox 字段、无清队列二次写库），且只发了 batch-1，绝未提前发 batch-2
        assert.are.equal(1, #db_updates)
        assert.is_nil(db_updates[1]["$set"].outbox)
        assert.are.equal(1, #mail_sends)
        assert.are.equal("batch-1", mail_sends[1].spec.biz_id)
        assert.are.equal(1, #player.pending_mails)
        assert.are.equal("batch-2", player.pending_mails[1].biz_id)

        -- Save 2 落盘 batch-2 后仅再写 1 次 DB 并发送 batch-2 一次
        assert.is_true(player:flush_save())
        assert.are.equal(2, #db_updates)
        assert.are.equal(2, #mail_sends)
        assert.are.equal("batch-2", mail_sends[2].spec.biz_id)
        assert.are.equal(0, #player.pending_mails)
        assert.is_false(player:has_dirty())

        -- 首次发信超时/失败：留痕告警，且已从内存取走，后续存盘与重登均不再发
        player.modules.demo.data.echo_count = 21
        player:queue_pending_mail({
            biz_id = "fail-once-3",
            title = "超时邮件",
            content = "c3",
            attachments = { { id = 1, count = 3 } },
            source = "overflow",
        })
        fail_next_mail = true
        assert.is_true(player:flush_save())
        assert.are.equal(3, #db_updates)
        assert.are.equal(2, #mail_sends) -- 失败未增加成功数
        assert.are.equal(0, #player.pending_mails)
        local saw_dispatch_fail = false
        for _, a in ipairs(audits) do
            if a.event == "mail_dispatch_failed" and a.fields.biz_id == "fail-once-3" then
                saw_dispatch_fail = true
            end
        end
        assert.is_true(saw_dispatch_fail)

        -- 再次存盘及重新加载存档：绝不再重发 fail-once-3
        player.modules.demo.data.echo_count = 22
        assert.is_true(player:flush_save())
        assert.are.equal(2, #mail_sends)

        local reloaded = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            save_schema = test_schema,
            config = make_config(),
        })
        assert.is_true(reloaded:load(db_docs["100001"]))
        assert.are.equal(0, #reloaded.pending_mails)
        assert.is_true(reloaded:flush_save())
        assert.are.equal(2, #mail_sends)

        -- 存档失败时：未发出的待发邮件留在内存，随脏数据重存成功后才发出一次
        player.modules.demo.data.echo_count = 23
        player:queue_pending_mail({
            biz_id = "save-fail-4",
            title = "先落盘再发",
            content = "c4",
            attachments = { { id = 1, count = 4 } },
            source = "overflow",
        })
        on_update_hook = function()
            on_update_hook = nil
            return base_error.call_fail, 0
        end
        assert.is_false(player:flush_save())
        assert.are.equal(2, #mail_sends)
        assert.are.equal(1, #player.pending_mails)
        assert.is_true(player:flush_save())
        assert.are.equal(3, #mail_sends)
        assert.are.equal("save-fail-4", mail_sends[3].spec.biz_id)
        assert.are.equal(0, #player.pending_mails)

        -- 3. 精简改名：同步扣卡 -> 设置 data.name -> 派发 player_renamed -> 触发 self:save()，扣卡失败/异常不改名
        db_updates = {}
        local rename_events = {}
        local board_listener = {
            on_renamed = function(_, ev)
                rename_events[#rename_events + 1] = ev
                error("simulated leaderboard offline")
            end,
        }
        player:on_event("player_renamed", board_listener, "on_renamed")

        player.modules.demo.data.echo_count = 77
        local ok_ren, err_ren, det_ren = player:rename("DragonOne", function()
            player.modules.bag.data.rename_cards = player.modules.bag.data.rename_cards - 1
            return true
        end)
        assert.is_true(ok_ren, tostring(err_ren))
        assert.is_true(det_ren.cost_applied)
        assert.are.equal("DragonOne", player.data.name)
        assert.is_true(player.need_immediate_save)
        assert.are.equal(1, #rename_events)
        assert.are.equal("InitAlice", rename_events[1].old_name)
        assert.are.equal("DragonOne", rename_events[1].new_name)

        -- 随一次正常增量存档将 data.name、bag 扣卡与 demo 变更合并写入
        assert.is_true(player:flush_save())
        assert.are.equal(1, #db_updates)
        assert.are.equal("DragonOne", db_updates[1]["$set"]["data.name"])
        assert.are.equal(77, db_updates[1]["$set"]["modules.demo.echo_count"])
        assert.are.equal(1, db_updates[1]["$set"]["modules.bag.rename_cards"])

        -- 扣卡拒绝（返回 false）或抛异常时：绝不修改 data.name，也不触发事件
        local ok_rej, err_rej, det_rej = player:rename("NoCardName", function()
            return false, "no_rename_card"
        end)
        assert.is_false(ok_rej)
        assert.are.equal("no_rename_card", err_rej)
        assert.is_false(det_rej.cost_applied)
        assert.are.equal("DragonOne", player.data.name)

        local ok_boom, _, det_boom = player:rename("BoomName", function()
            error("cost_callback_boom")
        end)
        assert.is_false(ok_boom)
        assert.is_true(det_boom.cost_applied)
        assert.are.equal("DragonOne", player.data.name)
        assert.are.equal(1, #rename_events)

        -- 重登加载四字段文档正常恢复
        local relog_after_rename = Player:new({
            player_id = "100001",
            account = "alice",
            registry = reg,
            save_schema = test_schema,
            config = make_config(),
        })
        assert.is_true(relog_after_rename:load(db_docs["100001"]))
        assert.are.equal("DragonOne", relog_after_rename.data.name)
        assert.are.equal(77, relog_after_rename.modules.demo.data.echo_count)
        assert.are.equal(1, relog_after_rename.modules.bag.data.rename_cards)

        -- 4. 回调与迁移返回语义：区分未处理、失败（false/nil+err/抛错）和成功（无返回值/true）
        local Mig = require("player.migrations")
        local ok_m_ok, applied_m_ok = Mig.apply(player, {
            { id = "m_void", fn = function() end },
            { id = "m_true", fn = function() return true end },
        })
        assert.is_true(ok_m_ok)
        assert.are.equal(2, applied_m_ok)
        assert.is_true(player.data.applied_migrations["m_void"])
        assert.is_true(player.data.applied_migrations["m_true"])

        local ok_m_false, applied_mf, failed_mf = Mig.apply(player, {
            { id = "m_ret_false",   fn = function() return false, "bad_state" end },
            { id = "m_after_false", fn = function() end },
        })
        assert.is_false(ok_m_false)
        assert.are.equal(0, applied_mf)
        assert.are.equal("m_ret_false", failed_mf)
        assert.is_nil(player.data.applied_migrations["m_ret_false"])
        assert.is_nil(player.data.applied_migrations["m_after_false"])

        local ok_m_nil, applied_mn, failed_mn, err_mn = Mig.apply(player, {
            { id = "m_ret_nil_err", fn = function() return nil, "nil_failure" end },
            { id = "m_after_nil",   fn = function() end },
        })
        assert.is_false(ok_m_nil)
        assert.are.equal(0, applied_mn)
        assert.are.equal("m_ret_nil_err", failed_mn)
        assert.are.equal("nil_failure", err_mn)
        assert.is_nil(player.data.applied_migrations["m_ret_nil_err"])
        assert.is_nil(player.data.applied_migrations["m_after_nil"])

        -- on_inbox：return false / return nil 表示未认领并交给下个模块；return false,err / nil,err / 抛错立即中止，绝不传给下个模块
        player.modules.bag.inbox_mode = "pass_false"
        local app1, fail1 = player:apply_claimed_inbox_ops({ { _id = "cb-1", kind = "test_cb" } })
        assert.are.equal(1, app1)
        assert.are.equal(0, #fail1)
        assert.are.equal(1, player.modules.catcher.handled)

        player.modules.bag.inbox_mode = "pass_nil"
        local app2, fail2 = player:apply_claimed_inbox_ops({ { _id = "cb-2", kind = "test_cb" } })
        assert.are.equal(1, app2)
        assert.are.equal(0, #fail2)
        assert.are.equal(2, player.modules.catcher.handled)

        player.modules.bag.inbox_mode = "fail_false_err"
        local app3, fail3 = player:apply_claimed_inbox_ops({ { _id = "cb-3", kind = "test_cb" } })
        assert.are.equal(0, app3)
        assert.are.equal(1, #fail3)
        assert.matches("bag_bad_false", fail3[1].error)
        assert.are.equal(2, player.modules.catcher.handled)

        player.modules.bag.inbox_mode = "fail_nil_err"
        local app4, fail4 = player:apply_claimed_inbox_ops({ { _id = "cb-4", kind = "test_cb" } })
        assert.are.equal(0, app4)
        assert.are.equal(1, #fail4)
        assert.matches("bag_bad_nil", fail4[1].error)
        assert.are.equal(2, player.modules.catcher.handled)

        player.modules.bag.inbox_mode = "throw"
        local app5, fail5 = player:apply_claimed_inbox_ops({ { _id = "cb-5", kind = "test_cb" } })
        assert.are.equal(0, app5)
        assert.are.equal(1, #fail5)
        assert.matches("bag_boom", fail5[1].error)
        assert.are.equal(2, player.modules.catcher.handled)
    end)

    it("authed 就绪前丢弃业务推送不占 sid 但保留会话踢出；ORM 写入期实时阻断不安全 BSON 键与值", function()
        local enqueued = {}
        local kicks = {}
        local push_metric_count = 0
        local db_updates = {}

        local scope = Scope.new({
            skynet = { time = function() return 1700000000 end },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["network.rpc"] = {
                call_no_timeout = function(_addr, cmd, col, arg1, arg2, arg3)
                    db_updates[#db_updates + 1] = { cmd = cmd, col = col, arg1 = arg1, arg2 = arg2 }
                    if cmd == "save_player" then
                        return base_error.succ, {
                            ok = true,
                            status = arg3 and "committed" or "accepted",
                            accepted = true,
                            committed = arg3 == true,
                        }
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
        local agent_stub = {
            enqueue_frame = function(_, _gn, _gs, _gb, _sid, frame)
                enqueued[#enqueued + 1] = frame
            end,
            send_kick = function(_, _gn, _gs, _gb, session_id, frame, reason_name)
                kicks[#kicks + 1] = { session_id = session_id, frame = frame, reason_name = reason_name }
            end,
            _record_push = function()
                push_metric_count = push_metric_count + 1
            end,
        }

        -- 1. authed 态（已绑定会话但未 Ready）：业务推送与原始推送直接丢弃，不占 sid、不入回放环、不发帧；踢人控制帧照常送达
        local p = Player:new({
            player_id = "100501",
            account = "authed_user",
            registry = reg,
            agent = agent_stub,
            config = make_config(),
        })
        p:bind_session("gate", "gate", "boot-1", 77, "127.0.0.1")
        p.state = "authed"
        assert.is_true(p:has_session())
        assert.is_false(p:can_push())
        assert.is_nil(p:send_push("NoticePush", { from_player_id = "sys", message = "before-ready" }))
        assert.is_nil(p:send_raw_push(protocol.id_of("NoticePush"), protocol.encode_payload("NoticePush", {
            from_player_id = "sys",
            message = "raw-before-ready",
        })))
        assert.are.equal(0, p.head_sid)
        assert.are.equal(0, #p:frames_since(0))
        assert.are.equal(0, #enqueued)
        assert.are.equal(0, push_metric_count)

        assert.is_true(p:send_kick(game_error.KICK_ADMIN, true, "kick while authed"))
        assert.are.equal(1, #kicks)
        assert.are.equal(77, kicks[1].session_id)
        assert.are.equal("KICK_ADMIN", kicks[1].reason_name)
        assert.is_false(p:has_session())

        -- 2. ORM 写入期即拦截非法 BSON 键（'$'/'.'/NUL）及非法类型，脏状态不被污染且合法写入可正常落盘
        assert.is_true(p:create_initial_doc())
        assert.has_error(function()
            p.data.flags["$bad"] = true
        end)
        assert.has_error(function()
            p.data.flags["a.b"] = true
        end)
        assert.is_false(p:has_dirty())

        local db_before = #db_updates
        p.modules.demo.data.echo_count = 2
        assert.is_true(p:flush_save())
        assert.are.equal(db_before + 1, #db_updates)
    end)

    it("handoff_save 接管即返回；无新增量 flush_save 走 flush_player 确认；确定性丢弃释放 pending_save 且不误确认特殊业务", function()
        local save_calls = {}
        local flush_calls = 0
        local done_calls = 0
        local mail_calls = 0
        local audits = {}
        local alerts = {}
        local next_save_res = nil
        local next_flush_res = nil

        local scope = Scope.new({
            skynet = {
                time = function() return 1700000000 end,
                wait = function() end,
                wakeup = function() end,
            },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.audit"] = {
                emit = function(ev, fields)
                    audits[#audits + 1] = { event = ev, fields = table.deep_copy(fields) }
                end,
            },
            ["game.alert"] = {
                emit = function(tag, action, msg, meta)
                    alerts[#alerts + 1] = { tag = tag, action = action, msg = msg, meta = meta }
                end,
            },
            ["game.inbox"] = {
                mark_done = function(ids)
                    done_calls = done_calls + 1
                    return #ids
                end,
            },
            ["network.rpc"] = {
                call_no_timeout = function(addr, cmd, arg1, arg2, arg3, arg4, arg5)
                    if addr == ".mail" and cmd == "send" then
                        mail_calls = mail_calls + 1
                        return base_error.succ, { _id = "m-1" }
                    end
                    if cmd == "insert" then
                        return base_error.succ, 1
                    end
                    if cmd == "flush_player" then
                        flush_calls = flush_calls + 1
                        if next_flush_res ~= nil then
                            local r = next_flush_res
                            next_flush_res = nil
                            return base_error.succ, r
                        end
                        return base_error.succ, {
                            ok = true,
                            status = "committed",
                            accepted = true,
                            committed = true,
                        }
                    end
                    if cmd == "save_player" then
                        save_calls[#save_calls + 1] = {
                            player_id = arg1,
                            seq = arg2,
                            update = table.deep_copy(arg3),
                            wait_commit = arg4,
                            opts = arg5 and table.deep_copy(arg5) or nil,
                        }
                        if next_save_res ~= nil then
                            local r = next_save_res
                            next_save_res = nil
                            return base_error.succ, r
                        end
                        return base_error.succ, {
                            ok = true,
                            status = arg4 and "committed" or "accepted",
                            accepted = true,
                            committed = arg4 == true,
                        }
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
        local p = Player:new({
            player_id = "100601",
            account = "handoff_user",
            registry = reg,
            config = make_config(),
        })
        assert.is_true(p:create_initial_doc())

        -- 1. handoff_save 传 wait_commit = false，Database 确认 accepted 后即释放 pending_save 并标记 db_write_unconfirmed
        p.modules.demo.data.echo_count = 5
        assert.is_true(p:handoff_save())
        assert.are.equal(1, #save_calls)
        assert.are.equal(1, save_calls[1].seq)
        assert.is_false(save_calls[1].wait_commit)
        assert.is_nil(p.pending_save)
        assert.is_false(p:has_dirty())
        assert.is_true(p.db_write_unconfirmed)

        -- 2. 回归验证：无新 ORM 脏数据时，flush_save 必须调用 flush_player 确认前序批次落库（不可提前返回 true）
        next_flush_res = {
            ok = false,
            status = "unknown",
            accepted = true,
            committed = false,
            reason = "commit_timeout",
        }
        local ok_f1, _, det_f1 = p:flush_save()
        assert.is_false(ok_f1)
        assert.is_true(det_f1.unknown)
        assert.are.equal(1, flush_calls)
        assert.is_true(p.db_write_unconfirmed)

        -- 无新 ORM 增量但有待发邮件时，若前序批次未确认，绝不提前发信
        p:queue_pending_mail({
            biz_id = "mail-wait-flush",
            title = "等前序落库",
            content = "body",
            attachments = { { id = 1, count = 1 } },
            source = "overflow",
        })
        next_flush_res = {
            ok = false,
            status = "unknown",
            accepted = true,
            committed = false,
            reason = "commit_timeout",
        }
        assert.is_false(p:flush_save())
        assert.are.equal(2, flush_calls)
        assert.are.equal(0, mail_calls)
        assert.are.equal(0, #p.pending_mails)

        -- 前序排空确认成功后，清除 db_write_unconfirmed，后续无脏数据 flush_save 零 RPC
        assert.is_true(p:flush_save())
        assert.are.equal(3, flush_calls)
        assert.is_false(p.db_write_unconfirmed)
        assert.is_true(p:flush_save())
        assert.are.equal(3, flush_calls)

        -- 3. Database 确定性错误丢弃返回 accepted=true, committed=false, status="failed"：
        --    释放 pending_save（避免双层重复持有），但不误标 done、不误发邮件
        assert.are.equal(1, p:apply_claimed_inbox_ops({
            { _id = "op-unk-1", player_id = "100601", kind = "demo_grant", payload = { count = 3 } },
        }))
        p:queue_pending_mail({
            biz_id = "mail-unk-1",
            title = "失败未确认邮件",
            content = "body",
            attachments = { { id = 1, count = 1 } },
            source = "overflow",
        })
        next_save_res = {
            ok = false,
            status = "failed",
            accepted = true,
            committed = false,
            reason = "deterministic_error",
        }
        local ok_u, _, det_u = p:flush_save()
        assert.is_false(ok_u)
        assert.is_true(det_u.accepted)
        assert.is_false(det_u.committed)
        assert.is_true(save_calls[2].wait_commit)
        assert.are.equal(2, save_calls[2].seq)
        assert.is_nil(p.pending_save)
        assert.are.equal(0, done_calls)
        assert.are.equal(0, mail_calls)
        assert.are.same({}, p.claimed_inbox_ids)
        assert.are.same({}, p.pending_mails)
        assert.is_false(p:has_dirty())

        local saw_inbox_unk, saw_mail_unk = false, false
        for i = 1, #audits do
            if audits[i].event == "inbox_save_unknown" then
                saw_inbox_unk = true
            elseif audits[i].event == "mail_save_unknown" then
                saw_mail_unk = true
            end
        end
        assert.is_true(saw_inbox_unk)
        assert.is_true(saw_mail_unk)
        assert.is_true(#alerts >= 2)
    end)
end)
