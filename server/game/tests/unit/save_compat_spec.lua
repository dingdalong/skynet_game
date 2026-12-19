local base_error = require("base_error")
local orm = require("orm")
local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local clock = require("game.clock")
local Registry = require("player.registry")
local Modules = require("player.modules")
local Migrations = require("player.migrations")
local Scope = require("testkit.modules")

local FIXED_NOW = 1710000000

---@param path string
---@return string
local function shell_quote(path)
    return "'" .. path:gsub("'", "'\\''") .. "'"
end

---检查 MongoDB 更新文档中是否存在冲突路径（同路径重复或互为父子前缀，会触发 40 号错误）。
---@param update table
local function assert_no_path_conflicts(update)
    local paths = {}
    local seen = {}
    for _, op in ipairs({ "$set", "$unset" }) do
        local payload = update[op]
        if type(payload) == "table" then
            for path in pairs(payload) do
                assert(not seen[path], "MongoDB 更新路径在 $set/$unset 中重复冲突: " .. tostring(path))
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
                error(string.format("MongoDB 更新路径存在父子前缀冲突 (Error 40): '%s' vs '%s'", a, b))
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

---@param schema_dir string
---@return table
local function compile_schema_dir(schema_dir)
    local tmp_file = os.tmpname()
    local ok = os.execute(string.format("sh tools/gen_save_schema.sh %s %s", shell_quote(schema_dir),
        shell_quote(tmp_file)))
    assert(ok, "编译快照 schema 失败: " .. schema_dir)
    local compiled = assert(loadfile(tmp_file, "t"))()
    os.remove(tmp_file)
    return compiled
end

---根据任意生成的 ORM schema 递归填满所有字段（map/array 各放 2 个元素，嵌套结构递归填充）。
---@param schema_def table
---@param seed integer
---@param depth integer
---@param field_name string?
---@return any
local function fill_schema_value(schema_def, seed, depth, field_name)
    local tp = schema_def.type
    if tp == "integer" then
        if field_name == "created_at" or field_name == "last_login_at" then
            return FIXED_NOW - 100
        end
        return 10 + seed
    end
    if tp == "number" then
        return 1.25 + seed
    end
    if tp == "string" then
        if field_name == "account" then
            return "compat_user"
        end
        if field_name == "name" then
            return "CompatHero"
        end
        return "str_" .. tostring(seed)
    end
    if tp == "boolean" then
        return seed % 2 == 1
    end
    if depth >= 4 then
        return {}
    end
    if tp == "array" then
        local elem_schema = schema_def[1]
        return {
            fill_schema_value(elem_schema, seed + 1, depth + 1),
            fill_schema_value(elem_schema, seed + 2, depth + 1),
        }
    end
    if tp == "map" then
        local is_int_key = pcall(schema_def._check_k, schema_def, 1)
        local val_schema = schema_def[is_int_key and 1 or "k1"]
        if is_int_key then
            return {
                [1001] = fill_schema_value(val_schema, seed + 1, depth + 1),
                [1002] = fill_schema_value(val_schema, seed + 2, depth + 1),
            }
        end
        return {
            k1 = fill_schema_value(val_schema, seed + 1, depth + 1),
            k2 = fill_schema_value(val_schema, seed + 2, depth + 1),
        }
    end
    if tp == "struct" then
        local out = {}
        local fields = schema_def.fields()
        for i = 1, #fields do
            local fname = fields[i]
            out[fname] = fill_schema_value(schema_def[fname], seed + i, depth + 1, fname)
        end
        return out
    end
    error("未知的 ORM schema 类型: " .. tostring(tp))
end

---@param old_schema table
---@param meta { migrations: string[], modules: table<string, string> }
---@return table doc
local function build_filled_legacy_doc(old_schema, meta)
    local raw_data = fill_schema_value(old_schema.PlayerSave, 1, 0)
    local applied = {}
    for i = 1, #(meta.migrations or {}) do
        applied[meta.migrations[i]] = true
    end
    raw_data.applied_migrations = applied
    local exported_data = orm.export(old_schema.PlayerSave.new(raw_data))

    local exported_modules = {}
    for mod_name, msg_name in pairs(meta.modules or {}) do
        local mod_schema = assert(old_schema[msg_name], "快照缺少模块消息定义: " .. tostring(msg_name))
        local raw_mod = fill_schema_value(mod_schema, 100, 0)
        exported_modules[mod_name] = orm.export(mod_schema.new(raw_mod))
    end

    return {
        player_id = "compat_100001",
        _save_seq = 0,
        data = exported_data,
        modules = exported_modules,
    }
end

---@param player table
---@return table snapshot
local function export_player_state(player)
    local state = {
        data = orm.export(player.data),
        modules = {},
    }
    for i = 1, #player.registry.order do
        local entry = player.registry.order[i]
        if entry.schema ~= nil then
            state.modules[entry.name] = orm.export(player.modules[entry.name].data)
        end
    end
    return state
end

---@param dir string
---@return string[]
local function list_release_dirs(dir)
    local cmd = string.format(
        "for d in %s/*; do [ -d \"$d\" ] && basename \"$d\"; done 2>/dev/null",
        shell_quote(dir)
    )
    local p = assert(io.popen(cmd, "r"))
    local dirs = {}
    for line in p:lines() do
        if line ~= "" and line:sub(1, 1) ~= "." then
            dirs[#dirs + 1] = line
        end
    end
    p:close()
    table.sort(dirs)
    return dirs
end

---@return table
local function make_config()
    return {
        runtime = { env = "dev" },
        node = { name = "game" },
        topology = { game_nodes = { "game" }, agents_per_game = 2 },
        calendar = { tz_offset_sec = 8 * 3600, reset_offset_sec = 0 },
        game = {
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
        },
    }
end

describe("player save schema backward compatibility", function()
    before_each(function()
        assert.is_true(protobuf.load("../../proto"))
        protocol.attach()
        game_error.attach()
        clock.set_offset(0, "dev")
    end)

    after_each(function()
        clock.set_offset(0, "dev")
    end)

    it("所有已发布快照及当前协议的满字段存档与空存档均可无损加载、无冲突路径落盘并二次一致重载", function()
        local releases_root = "tests/schema_releases"
        local targets = {}

        local release_names = list_release_dirs(releases_root)
        for i = 1, #release_names do
            local ver = release_names[i]
            local dir = releases_root .. "/" .. ver
            local meta_fn = assert(loadfile(dir .. "/meta.lua", "t", {}), "快照缺少 meta.lua: " .. ver)
            local meta = assert(meta_fn(), "快照 meta.lua 未返回 table: " .. ver)
            targets[#targets + 1] = {
                label = "release:" .. ver,
                schema_dir = dir,
                meta = meta,
            }
        end

        -- 始终追加“当前协议”自身校验（上线前尚无历史快照时即覆盖当前版本往返一致性）
        local cur_migs = {}
        for i = 1, #Migrations.list do
            cur_migs[#cur_migs + 1] = Migrations.list[i].id
        end
        local cur_mods = {}
        for i = 1, #Modules do
            if Modules[i].schema ~= nil then
                cur_mods[Modules[i].name] = Modules[i].schema
            end
        end
        targets[#targets + 1] = {
            label = "current",
            schema_dir = "schema",
            meta = {
                version = "current",
                migrations = cur_migs,
                modules = cur_mods,
            },
        }

        local function verify_doc_roundtrip(label, doc)
            local stored = table.deep_copy(doc)
            local updates = {}
            local scope = Scope.new({
                skynet = {
                    time = function() return FIXED_NOW end,
                    wait = function() end,
                    wakeup = function() end,
                },
                log = { info = function() end, warn = function() end, failure = function() end },
                ["game.alert"] = { emit = function() end },
                ["game.audit"] = { emit = function() end },
                ["network.rpc"] = {
                    call_no_timeout = function(_addr, cmd, _pid, _seq, update, wait_commit)
                        if cmd == "save_player" then
                            assert_no_path_conflicts(update)
                            updates[#updates + 1] = table.deep_copy(update)
                            apply_mongo_update(stored, update)
                            return base_error.succ, {
                                ok = true,
                                accepted = true,
                                committed = wait_commit == true,
                                status = wait_commit and "committed" or "accepted",
                            }
                        end
                        if cmd == "flush_player" then
                            return base_error.succ, {
                                ok = true,
                                accepted = true,
                                committed = true,
                                status = "committed",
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

            local p1 = Player:new({
                player_id = stored.player_id,
                account = "compat_user",
                registry = reg,
                config = make_config(),
            })
            local ok_load, err_load = p1:load(stored)
            assert.is_true(ok_load, string.format("[%s] 首次加载失败: %s", label, tostring(err_load)))

            -- 触发一次真实字段修改，确保一定产生一次合法落盘更新并检查路径无冲突
            p1.data.last_login_at = FIXED_NOW
            local ok_save, err_save = p1:flush_save()
            assert.is_true(ok_save, string.format("[%s] 存盘失败: %s", label, tostring(err_save)))
            assert.is_true(#updates >= 1, string.format("[%s] 应至少产生 1 次更新", label))

            local expected_state = export_player_state(p1)

            local p2 = Player:new({
                player_id = stored.player_id,
                account = "compat_user",
                registry = reg,
                config = make_config(),
            })
            local ok_reload, err_reload = p2:load(stored)
            assert.is_true(ok_reload, string.format("[%s] 二次重载失败: %s", label, tostring(err_reload)))
            assert.are.same(expected_state, export_player_state(p2))
        end

        for i = 1, #targets do
            local target = targets[i]
            local old_schema = compile_schema_dir(target.schema_dir)

            -- a) 满字段旧存档往返
            local filled_doc = build_filled_legacy_doc(old_schema, target.meta)
            verify_doc_roundtrip(target.label .. "/filled", filled_doc)

            -- b) 空存档（所有字段未填）往返
            local empty_doc = {
                player_id = "compat_empty_100001",
                _save_seq = 0,
            }
            verify_doc_roundtrip(target.label .. "/empty", empty_doc)
        end
    end)

    it("export_schema_release 支持导出、无变化跳过及 --check 发版防漏校验", function()
        local tmp_root = os.tmpname()
        os.remove(tmp_root)
        assert(os.execute("mkdir -p " .. shell_quote(tmp_root)))
        local tmp_schema = os.tmpname()
        os.remove(tmp_schema)
        assert(os.execute("cp -R schema " .. shell_quote(tmp_schema)))
        finally(function()
            os.execute("rm -rf " .. shell_quote(tmp_root))
            os.execute("rm -rf " .. shell_quote(tmp_schema))
        end)

        local lua_bin = "../skynet_base/bin/lua"
        local env_prefix = string.format(
            "LUA_PATH=%s LUA_CPATH=%s ",
            shell_quote(package.path),
            shell_quote(package.cpath)
        )
        local function run_exporter(args_str)
            local cmd = string.format(
                "%s%s tools/export_schema_release.lua %s 2>&1",
                env_prefix,
                shell_quote(lua_bin),
                args_str
            )
            local p = assert(io.popen(cmd, "r"))
            local out = p:read("a")
            local ok = p:close()
            return ok == true, out
        end

        -- 0. 拒绝非 X.Y.Z 格式版本号（如误带 v 前缀）；尚未导出任何快照时 --check 必须报错拦阻
        local ok_bad_ver, out_bad_ver = run_exporter(
            string.format("v1.0.0 %s %s", shell_quote(tmp_schema), shell_quote(tmp_root))
        )
        assert.is_false(ok_bad_ver)
        assert.matches("X%.Y%.Z", out_bad_ver)

        local ok_empty_chk, out_empty_chk = run_exporter(
            string.format("--check %s %s", shell_quote(tmp_schema), shell_quote(tmp_root))
        )
        assert.is_false(ok_empty_chk)
        assert.matches("未找到任何已发布的存档快照", out_empty_chk)

        -- 1. 导出 1.0.0 快照后，--check 必须通过
        local ok1, out1 = run_exporter(string.format("1.0.0 %s %s", shell_quote(tmp_schema), shell_quote(tmp_root)))
        assert.is_true(ok1, out1)
        assert.matches("已导出存档快照", out1)

        local meta1 = assert(loadfile(tmp_root .. "/1.0.0/meta.lua", "t", {}))()
        assert.are.equal("1.0.0", meta1.version)
        assert.are.equal("DemoData", meta1.modules.demo)

        local ok_chk1, out_chk1 = run_exporter(
            string.format("--check %s %s 1.0.0", shell_quote(tmp_schema), shell_quote(tmp_root))
        )
        assert.is_true(ok_chk1, out_chk1)
        assert.matches("存档快照校验通过", out_chk1)
        assert.matches("1.0.0", out_chk1)

        -- 2. 协议与迁移无变化时导出 1.0.1 必须直接跳过，不生成重复目录，且 --check 1.0.1（最新快照 1.0.0 <= 1.0.1）通过
        local ok2, out2 = run_exporter(string.format("1.0.1 %s %s", shell_quote(tmp_schema), shell_quote(tmp_root)))
        assert.is_true(ok2, out2)
        assert.matches("跳过导出", out2)
        assert.is_nil(io.open(tmp_root .. "/1.0.1/meta.lua", "r"))

        local ok_chk_patch, out_chk_patch = run_exporter(
            string.format("--check %s %s 1.0.1", shell_quote(tmp_schema), shell_quote(tmp_root))
        )
        assert.is_true(ok_chk_patch, out_chk_patch)

        -- 3. 修改 proto 后未导出新快照，--check 必须失败并指出 schema/*.proto 变化
        local f_demo = assert(io.open(tmp_schema .. "/demo.proto", "a"))
        f_demo:write("\n// schema changed\n")
        f_demo:close()

        local ok_chk_dirty, out_chk_dirty = run_exporter(
            string.format("--check %s %s 1.1.0", shell_quote(tmp_schema), shell_quote(tmp_root))
        )
        assert.is_false(ok_chk_dirty)
        assert.matches("schema/%*%.proto", out_chk_dirty)

        -- 4. 补拍 1.1.0 快照后，--check 1.1.0 通过，而用更低发版号 1.0.9 必须因最新快照 > APP_VERSION 失败
        local ok3, out3 = run_exporter(string.format("1.1.0 %s %s", shell_quote(tmp_schema), shell_quote(tmp_root)))
        assert.is_true(ok3, out3)
        assert.matches("已导出存档快照", out3)

        local ok_chk2, out_chk2 = run_exporter(
            string.format("--check %s %s 1.1.0", shell_quote(tmp_schema), shell_quote(tmp_root))
        )
        assert.is_true(ok_chk2, out_chk2)
        assert.matches("1.1.0", out_chk2)

        local ok_chk_older, out_chk_older = run_exporter(
            string.format("--check %s %s 1.0.9", shell_quote(tmp_schema), shell_quote(tmp_root))
        )
        assert.is_false(ok_chk_older)
        assert.matches("大于本次发版号", out_chk_older)

        -- 5. 模拟新增迁移但未补拍快照（篡改最新快照 meta.lua 里的 migrations），--check 必须报错指出迁移列表不一致
        local f_meta = assert(io.open(tmp_root .. "/1.1.0/meta.lua", "w"))
        f_meta:write(
            'return {\n    version = "1.1.0",\n    migrations = { "legacy_only" },\n    modules = { demo = "DemoData" },\n}\n')
        f_meta:close()

        local ok_chk_mig, out_chk_mig = run_exporter(
            string.format("--check %s %s", shell_quote(tmp_schema), shell_quote(tmp_root))
        )
        assert.is_false(ok_chk_mig)
        assert.matches("迁移列表", out_chk_mig)
    end)

    it("老存档缺失新字段自动补齐零值且零写入、老档新增模块 on_create 只写零值也强制落盘防重跑、字段类型损坏拒绝登录并告警", function()
        local class = require("class")
        local PlayerModule = require("player.module")

        -- 构造带标量/map/array/嵌套子消息/容器内子消息的真实编译 schema
        local tmp_schema_dir = os.tmpname()
        os.remove(tmp_schema_dir)
        assert(os.execute("cp -R schema " .. shell_quote(tmp_schema_dir)))
        finally(function()
            os.execute("rm -rf " .. shell_quote(tmp_schema_dir))
        end)

        local f_ext = assert(io.open(tmp_schema_dir .. "/ext_defaults.proto", "w"))
        f_ext:write([[
syntax = "proto3";
package save;

message SubDetail {
  int64 score = 1;
  string tag = 2;
  bool active = 3;
}

message ExtModData {
  int64 level = 1;
  double ratio = 2;
  string title = 3;
  bool claimed = 4;
  map<string, int64> counters = 5;
  repeated int64 history = 6;
  SubDetail present_sub = 7;
  SubDetail optional_sub = 8;
  map<string, SubDetail> sub_map = 9;
  repeated SubDetail sub_list = 10;
}

message ZeroOnlyModData {
  int64 count = 1;
  string memo = 2;
}
]])
        f_ext:close()

        local custom_schema = compile_schema_dir(tmp_schema_dir)

        local ExtMod = setmetatable(class(), { __index = PlayerModule })
        ExtMod.name = "ext"
        ExtMod.schema = "ExtModData"

        local zero_create_calls = 0
        local zero_load_calls = 0
        local ZeroMod = setmetatable(class(), { __index = PlayerModule })
        ZeroMod.name = "zero_new"
        ZeroMod.schema = "ZeroOnlyModData"
        function ZeroMod:on_create()
            zero_create_calls = zero_create_calls + 1
            -- 故意只写零值，验证模块仍然强制整份落盘，下次加载不再重跑 on_create
            self.data.count = 0
            self.data.memo = ""
        end

        function ZeroMod:on_load()
            zero_load_calls = zero_load_calls + 1
        end

        local alerts = {}
        local save_calls = 0
        local stored_docs = {}
        local raw_saw_missing_level = nil

        local orig_migrations = Migrations.list
        finally(function()
            Migrations.list = orig_migrations
        end)

        local scope = Scope.new({
            skynet = {
                time = function()
                    return FIXED_NOW
                end,
                wait = function() end,
                wakeup = function() end,
            },
            log = { info = function() end, warn = function() end, failure = function() end },
            ["game.alert"] = {
                emit = function(tag, action, msg, extra)
                    alerts[#alerts + 1] = { tag = tag, action = action, msg = msg, extra = extra }
                end,
            },
            ["game.audit"] = { emit = function() end },
            ["network.rpc"] = {
                call_no_timeout = function(_addr, cmd, pid, _seq, update, wait_commit)
                    if cmd == "save_player" then
                        save_calls = save_calls + 1
                        assert_no_path_conflicts(update)
                        stored_docs[pid] = stored_docs[pid] or { player_id = pid, _save_seq = 0 }
                        apply_mongo_update(stored_docs[pid], update)
                        return base_error.succ, {
                            ok = true,
                            accepted = true,
                            committed = wait_commit == true,
                            status = wait_commit and "committed" or "accepted",
                        }
                    end
                    if cmd == "flush_player" then
                        return base_error.succ, {
                            ok = true,
                            accepted = true,
                            committed = true,
                            status = "committed",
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
        local reg_ext_only = Registry.build({ ExtMod }, protocol, custom_schema)
        local reg_with_zero = Registry.build({ ExtMod, ZeroMod }, protocol, custom_schema)

        -- 1. 旧快照缺新字段 -> 读到全部零值（标量/map/array 补零，已有子消息与容器内子消息递归补齐，单个缺失子消息保持 nil），且零标脏、零写库
        --    同时验证 raw_fn 原始迁移在补默认值之前执行，仍能通过 nil 识别旧档。
        Migrations.list = {
            {
                id = "check_raw_before_defaults",
                raw_fn = function(raw_doc)
                    raw_saw_missing_level = (raw_doc.modules.ext.level == nil)
                end,
            },
        }
        local legacy_doc = {
            player_id = "legacy_defaults_1",
            _save_seq = 3,
            data = {
                account = "legacy_acc",
                created_at = FIXED_NOW - 1000,
                applied_migrations = { check_raw_before_defaults = true },
            },
            modules = {
                ext = {
                    -- 故意缺失 level / ratio / title / claimed / counters / history / optional_sub
                    present_sub = { score = 99 },  -- 缺 tag / active
                    sub_map = {
                        hero_a = { tag = "hero" }, -- 缺 score / active
                    },
                    sub_list = {
                        { active = true }, -- 缺 score / tag
                    },
                },
            },
        }
        local p_legacy = Player:new({
            player_id = legacy_doc.player_id,
            account = "legacy_acc",
            registry = reg_ext_only,
            save_schema = custom_schema,
            config = make_config(),
        })
        local ok_l1, err_l1 = p_legacy:load(legacy_doc)
        assert.is_true(ok_l1, tostring(err_l1))
        assert.is_nil(raw_saw_missing_level) -- 已标记 applied_migrations 不重跑
        assert.are.equal("", p_legacy.data.name)
        assert.are.same({}, orm.export(p_legacy.data.flags))
        local ed = p_legacy.modules.ext.data
        assert.are.equal(0, ed.level)
        assert.are.equal(0, ed.ratio)
        assert.are.equal("", ed.title)
        assert.is_false(ed.claimed)
        assert.are.same({}, orm.export(ed.counters))
        assert.are.same({}, orm.export(ed.history))
        assert.is_nil(ed.optional_sub)
        assert.are.equal(99, ed.present_sub.score)
        assert.are.equal("", ed.present_sub.tag)
        assert.is_false(ed.present_sub.active)
        assert.are.equal(0, ed.sub_map.hero_a.score)
        assert.are.equal("hero", ed.sub_map.hero_a.tag)
        assert.is_false(ed.sub_map.hero_a.active)
        assert.are.equal(0, ed.sub_list[1].score)
        assert.are.equal("", ed.sub_list[1].tag)
        assert.is_true(ed.sub_list[1].active)
        assert.is_false(p_legacy:has_dirty())
        assert.is_false(p_legacy.need_full_rewrite)
        assert.is_false(p_legacy.need_immediate_save)
        assert.is_true(p_legacy:flush_save())
        assert.are.equal(0, save_calls)

        -- 1b. 验证新号两条路径（Player:ctor 与 create_initial_doc）也走同一套补齐逻辑，新老存档零值行为一致
        local p_ctor = Player:new({
            player_id = "new_ctor_1",
            account = "new_acc",
            registry = reg_ext_only,
            save_schema = custom_schema,
            config = make_config(),
        })
        assert.are.equal(0, p_ctor.modules.ext.data.level)
        assert.are.equal("", p_ctor.modules.ext.data.title)
        assert.is_false(p_ctor.modules.ext.data.claimed)
        assert.are.same({}, orm.export(p_ctor.modules.ext.data.counters))
        assert.are.same({}, orm.export(p_ctor.modules.ext.data.history))
        assert.is_nil(p_ctor.modules.ext.data.optional_sub)

        local ok_init_doc, err_init_doc = p_ctor:create_initial_doc()
        assert.is_true(ok_init_doc, tostring(err_init_doc))
        assert.are.equal(0, p_ctor.modules.ext.data.level)
        assert.are.equal(0, p_ctor.modules.ext.data.ratio)
        assert.are.equal("", p_ctor.modules.ext.data.title)
        assert.is_false(p_ctor.modules.ext.data.claimed)
        assert.are.same({}, orm.export(p_ctor.modules.ext.data.counters))
        assert.are.same({}, orm.export(p_ctor.modules.ext.data.history))
        assert.is_nil(p_ctor.modules.ext.data.optional_sub)

        -- 未标记该原始迁移时，确认 raw_fn 看到的 level 仍是 nil（证明补默认值确实发生在 apply_raw 之后）
        local legacy_unmigrated = table.deep_copy(legacy_doc)
        legacy_unmigrated.data.applied_migrations = {}
        local p_mig_order = Player:new({
            player_id = "legacy_defaults_order",
            account = "legacy_acc",
            registry = reg_ext_only,
            save_schema = custom_schema,
            config = make_config(),
        })
        assert.is_true(p_mig_order:load(legacy_unmigrated))
        assert.is_true(raw_saw_missing_level)

        -- 2. 老档新增模块（zero_new），on_create 只写零值 -> 触发整份重写落盘，第二次登录走 on_load 不再跑 on_create
        Migrations.list = {}
        local doc_for_new_mod = table.deep_copy(legacy_doc)
        doc_for_new_mod.player_id = "legacy_add_mod_1"
        doc_for_new_mod.data.applied_migrations = {}
        stored_docs[doc_for_new_mod.player_id] = table.deep_copy(doc_for_new_mod)
        save_calls = 0

        local p_newmod1 = Player:new({
            player_id = doc_for_new_mod.player_id,
            account = "legacy_acc",
            registry = reg_with_zero,
            save_schema = custom_schema,
            config = make_config(),
        })
        assert.is_true(p_newmod1:load(stored_docs[doc_for_new_mod.player_id]))
        assert.are.equal(1, zero_create_calls)
        assert.are.equal(0, zero_load_calls)
        assert.is_true(p_newmod1.need_full_rewrite)
        assert.is_true(p_newmod1.need_immediate_save)
        assert.is_true(p_newmod1:has_dirty())
        assert.is_true(p_newmod1:flush_save())
        assert.are.equal(1, save_calls)
        assert.is_table(stored_docs[doc_for_new_mod.player_id].modules.zero_new)

        -- 第二次加载：zero_new 已存在于库中，只跑 on_load，不再重跑 on_create，且无新脏数据
        local p_newmod2 = Player:new({
            player_id = doc_for_new_mod.player_id,
            account = "legacy_acc",
            registry = reg_with_zero,
            save_schema = custom_schema,
            config = make_config(),
        })
        assert.is_true(p_newmod2:load(stored_docs[doc_for_new_mod.player_id]))
        assert.are.equal(1, zero_create_calls)
        assert.are.equal(1, zero_load_calls)
        assert.is_false(p_newmod2:has_dirty())

        -- 3. 字段类型损坏（例如子消息/map/array 写成非 table 或标量类型错乱）-> 走正常 fail-closed 拒登并告警，不直接崩
        local bad_cases = {
            {
                name = "corrupt_struct_as_number",
                patch = function(d)
                    d.modules.ext.present_sub = 12345
                end,
            },
            {
                name = "corrupt_map_as_string",
                patch = function(d)
                    d.modules.ext.sub_map = "not-a-map"
                end,
            },
            {
                name = "corrupt_map_elem_as_number",
                patch = function(d)
                    d.modules.ext.sub_map = { k1 = 99 }
                end,
            },
            {
                name = "corrupt_top_flags_as_string",
                patch = function(d)
                    d.data.flags = "broken"
                end,
            },
        }
        for i = 1, #bad_cases do
            alerts = {}
            local bad_doc = table.deep_copy(legacy_doc)
            bad_doc.data.applied_migrations = {}
            bad_cases[i].patch(bad_doc)
            local p_bad = Player:new({
                player_id = "bad_" .. bad_cases[i].name,
                account = "legacy_acc",
                registry = reg_ext_only,
                save_schema = custom_schema,
                config = make_config(),
            })
            local ok_bad, err_bad = p_bad:load(bad_doc)
            assert.is_false(ok_bad, "损坏存档应拒绝登录: " .. bad_cases[i].name)
            assert.is_not_nil(err_bad)
            assert.are.equal(1, #alerts, "损坏存档应发出 load_failed 告警: " .. bad_cases[i].name)
            assert.are.equal("load_failed", alerts[1].action)
        end
    end)
end)
