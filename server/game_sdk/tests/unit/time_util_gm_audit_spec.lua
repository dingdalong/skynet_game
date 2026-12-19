local cjson = require("cjson.safe")
local clock = require("game.clock")
local calendar = require("game.calendar")
local bson_util = require("game.bson_util")
local Gm = require("game.gm")
local Scope = require("testkit.modules")

describe("game.clock, game.calendar, game.bson_util, game.gm & game.audit", function()
    after_each(function()
        clock.set_offset(0, "dev")
    end)

    it("game.clock 支持非生产环境时间偏移并拒绝生产环境修改", function()
        local base = clock.now()
        assert.are.equal(0, clock.get_offset())

        clock.set_offset(3600, "dev")
        assert.are.equal(3600, clock.get_offset())
        local shifted = clock.now()
        assert.is_true(shifted >= base + 3599 and shifted <= base + 3602)
        local shifted_ms = clock.now_ms()
        assert.is_true(shifted_ms >= shifted * 1000 - 1000)

        assert.error_matches(function()
            clock.set_offset(100, "prod")
        end, "禁止修改")

        ---@type any
        local float_sec = 1.5
        assert.error_matches(function()
            clock.set_offset(float_sec, "dev")
        end, "整数")
    end)

    it("game.calendar 按纯整数地板除计算跨日、周一跨周与次日零点", function()
        -- UTC+0, reset=0 验证 1970-01-01 (周四) 与 1970-01-05 (周一)
        local utc = { tz_offset_sec = 0, reset_offset_sec = 0 }
        assert.are.equal(0, calendar.day_index(0, utc))
        assert.are.equal(0, calendar.day_index(86399, utc))
        assert.are.equal(1, calendar.day_index(86400, utc))
        assert.are.equal(-1, calendar.day_index(-1, utc))

        -- 1970-01-04 23:59:59 (周日) -> week 0; 1970-01-05 00:00:00 (周一) -> week 1
        local sunday_end = 4 * 86400 - 1
        local monday_start = 4 * 86400
        assert.are.equal(0, calendar.week_index(sunday_end, utc))
        assert.are.equal(1, calendar.week_index(monday_start, utc))

        -- UTC+8 且每日 05:00 刷新
        local cn_5am = { tz_offset_sec = 8 * 3600, reset_offset_sec = 5 * 3600 }
        -- 1970-01-01 05:00:00 UTC+8 == 1969-12-31 21:00:00 UTC == -3 * 3600
        local reset_ts = -3 * 3600
        assert.are.equal(-1, calendar.day_index(reset_ts - 1, cn_5am))
        assert.are.equal(0, calendar.day_index(reset_ts, cn_5am))
        assert.are.equal(reset_ts, calendar.next_day_start(reset_ts - 1, cn_5am))
        assert.are.equal(reset_ts + 86400, calendar.next_day_start(reset_ts, cn_5am))
    end)

    it("game.bson_util 完成键值转换并拒绝不安全的 BSON 表结构", function()
        local str_map = bson_util.to_string_keys({ [1001] = "sword", [1002] = "shield" })
        assert.are.same({ ["1001"] = "sword", ["1002"] = "shield" }, str_map)
        local int_map = bson_util.to_int_keys(str_map)
        assert.are.same({ [1001] = "sword", [1002] = "shield" }, int_map)

        -- 键冲突与非法键拒绝
        assert.has_error(function()
            bson_util.to_string_keys({ [1] = "a", ["1"] = "b" })
        end)
        assert.has_error(function()
            bson_util.to_int_keys({ abc = 1 })
        end)

        -- 合法嵌套文档与稠密数组通过（空串、单字节 NUL、非首字节 NUL 均合法）
        assert.is_true(bson_util.assert_bson_safe({
            player_id = "100001",
            tags = { "vip", "beta" },
            bag = { ["1001"] = { count = 3 } },
            empty = {},
            empty_str = "",
            single_nul = "\0",
            mid_nul = "abc\0def",
        }))

        -- 拒绝整数键 map、稀疏数组、混合表、循环引用、函数值与首字节为 NUL 的多字节字符串值
        assert.error_matches(function()
            bson_util.assert_bson_safe({ items = { [1001] = 1 } })
        end, "稀疏数组")
        assert.error_matches(function()
            bson_util.assert_bson_safe({ arr = { [1] = "a", [3] = "c" } })
        end, "稀疏数组")
        assert.error_matches(function()
            bson_util.assert_bson_safe({ [1] = "a", name = "mixed" })
        end, "混合")
        assert.error_matches(function()
            bson_util.assert_bson_safe({ fn = function() end })
        end, "function")
        assert.error_matches(function()
            bson_util.assert_bson_safe({ text = "\0A" })
        end, "NUL")
        assert.error_matches(function()
            bson_util.assert_bson_safe({ spoof_null = "\0\10" })
        end, "NUL")
        assert.error_matches(function()
            bson_util.assert_bson_safe({ list = { "ok", "\0\2payload" } })
        end, "NUL")
        assert.error_matches(function()
            bson_util.assert_bson_safe({ text = "\xff\xfe" })
        end, "UTF%-8")
        assert.error_matches(function()
            bson_util.assert_bson_safe({ ["$set"] = 1 })
        end, "%$")
        assert.error_matches(function()
            bson_util.assert_bson_safe({ ["a.b"] = 1 })
        end, "%.")
        assert.error_matches(function()
            bson_util.assert_bson_safe({ "root_array" })
        end, "根文档")

        local cyc = {}
        cyc.self = cyc
        assert.error_matches(function()
            bson_util.assert_bson_safe(cyc)
        end, "循环引用")
    end)

    it("game.gm 与 game.audit 记录结构化 JSON 审计日志并拒绝重复注册", function()
        local logged = {}
        local scope = Scope.new({
            ["game.audit"] = false,
            skynet = {
                error = function(line)
                    logged[#logged + 1] = line
                end,
            },
        })
        finally(function()
            scope:restore()
        end)

        local audit = require("game.audit")
        local gm = Gm({ audit = audit })

        gm:register_server("reload_data", {
            desc = "reload tables",
            handler = function(args, ctx)
                return { reloaded = args.tables or {}, actor = ctx.actor }
            end,
        })
        gm:register_server("boom", function()
            error("simulated failure")
        end)
        gm:register_server("soft_fail", function()
            return { ok = false, code = 400, error = "bad_param" }
        end)
        gm:register_player("set_count", { module = "demo", method = "gm_set_count", desc = "set echo count" })

        assert.is_true(gm:has_server("reload_data"))
        assert.is_true(gm:has_player("set_count"))
        assert.is_false(gm:has_server("missing"))

        -- 重复注册失败
        assert.has_error(function()
            gm:register_server("reload_data", function() end)
        end)

        local ok, res = gm:execute_server("reload_data", { tables = { "demo" } }, { actor = "ops" })
        assert.is_true(ok)
        assert.are.same({ reloaded = { "demo" }, actor = "ops" }, res)

        local ok_err, err_msg = gm:execute_server("boom", {}, { actor = "ops" })
        assert.is_false(ok_err)
        assert.is_truthy(err_msg:find("simulated failure", 1, true))

        local ok_soft, soft_res = gm:execute_server("soft_fail", { x = 1 }, { actor = "ops" })
        assert.is_true(ok_soft)
        assert.are.same({ ok = false, code = 400, error = "bad_param" }, soft_res)

        local ok_unk, err_unk = gm:execute_server("nope", {}, { actor = "ops" })
        assert.is_false(ok_unk)
        assert.are.equal("unknown_command", err_unk)

        -- 四次调用全部通过 skynet.error 输出合法 JSON 审计日志（不受 log.level 过滤）
        assert.are.equal(4, #logged)
        for index = 1, 4 do
            local json_part = assert(logged[index]:match("^%[audit%] (.+)$"))
            local decoded = assert(cjson.decode(json_part))
            assert.are.equal("gm", decoded.event)
            assert.is_number(decoded.ts)
        end
        local soft_json = assert(logged[3]:match("^%[audit%] (.+)$"))
        local soft_audit = assert(cjson.decode(soft_json))
        assert.is_false(soft_audit.fields.ok)
        assert.are.equal(400, soft_audit.fields.code)
        assert.are.equal("bad_param", soft_audit.fields.error)

        -- 稀疏数组导致编码失败时降级日志仍保留 command / scope / ok 等核心字段
        local sparse = { [1] = 1, [100] = 2 }
        local encoded_fallback = audit.emit("gm", {
            scope = "server",
            command = "kick_all",
            ok = true,
            args = sparse,
        })
        local fb = assert(cjson.decode(encoded_fallback))
        assert.are.equal("gm", fb.event)
        assert.is_string(fb.encode_error)
        assert.are.equal("kick_all", fb.fields.command)
        assert.are.equal("server", fb.fields.scope)
        assert.is_true(fb.fields.ok)

        local summary = gm:list()
        assert.are.equal(3, #summary.server)
        assert.are.equal("boom", summary.server[1].name)
        assert.are.equal("reload_data", summary.server[2].name)
        assert.are.equal("soft_fail", summary.server[3].name)
        assert.are.equal(1, #summary.player)
        assert.are.equal("set_count", summary.player[1].name)
    end)

    it("game.audit 自动拷贝脱敏敏感字段，不修改调用方原表且不误伤业务字段", function()
        local logged = {}
        local scope = Scope.new({
            ["game.audit"] = false,
            skynet = {
                error = function(line)
                    logged[#logged + 1] = line
                end,
            },
        })
        finally(function()
            scope:restore()
        end)

        local audit = require("game.audit")
        local payload = {
            player_id = "100001",
            secret = "top-secret",
            auth_secret = "s2",
            authSecret = "s3",
            v2Secret = "s4",
            user_password = "pw",
            passwd = "pw2",
            ["X-Signature"] = "sig-hex",
            Authorization = "Bearer xyz",
            cookie = "sid=1",
            token = "raw-token",
            access_token = "at",
            accessToken = "at2",
            resume_token = "rt",
            api_key = "ak",
            apiKey = "ak2",
            private_key = "pk",
            -- 非敏感游戏业务字段不得误抹
            token_count = 50,
            tokenCount = 60,
            gacha_token = 3,
            item_key = "sword_1",
            idempotency_key = "req-1",
            nested = {
                refresh_token = "nested-rt",
                session_token = "nested-st",
                nested_secret = "nested-sec",
                token_count = 9,
                deep_list = {
                    { password = "inner-pw", count = 2 },
                },
            },
        }

        local encoded = audit.emit("auth_check", payload)
        local decoded = assert(cjson.decode(encoded))
        local f = decoded.fields

        -- 第一档敏感词（不区分大小写/驼峰/连字符）与第二档精确凭据字段均替换为 "***"
        assert.are.equal("***", f.secret)
        assert.are.equal("***", f.auth_secret)
        assert.are.equal("***", f.authSecret)
        assert.are.equal("***", f.v2Secret)
        assert.are.equal("***", f.user_password)
        assert.are.equal("***", f.passwd)
        assert.are.equal("***", f["X-Signature"])
        assert.are.equal("***", f.Authorization)
        assert.are.equal("***", f.cookie)
        assert.are.equal("***", f.token)
        assert.are.equal("***", f.access_token)
        assert.are.equal("***", f.accessToken)
        assert.are.equal("***", f.resume_token)
        assert.are.equal("***", f.api_key)
        assert.are.equal("***", f.apiKey)
        assert.are.equal("***", f.private_key)
        assert.are.equal("***", f.nested.refresh_token)
        assert.are.equal("***", f.nested.session_token)
        assert.are.equal("***", f.nested.nested_secret)
        assert.are.equal("***", f.nested.deep_list[1].password)

        -- 业务字段保持原值
        assert.are.equal("100001", f.player_id)
        assert.are.equal(50, f.token_count)
        assert.are.equal(60, f.tokenCount)
        assert.are.equal(3, f.gacha_token)
        assert.are.equal("sword_1", f.item_key)
        assert.are.equal("req-1", f.idempotency_key)
        assert.are.equal(9, f.nested.token_count)
        assert.are.equal(2, f.nested.deep_list[1].count)

        -- 调用方原表及其嵌套子表绝未被原地篡改
        assert.are.equal("top-secret", payload.secret)
        assert.are.equal("raw-token", payload.token)
        assert.are.equal("nested-rt", payload.nested.refresh_token)
        assert.are.equal("inner-pw", payload.nested.deep_list[1].password)

        -- 循环引用降级路径不栈溢出，保留安全摘要且不泄漏敏感值
        local cyclic = {
            player_id = "100001",
            command = "login",
            secret = "leak-me-not",
        }
        cyclic.self = cyclic
        local encoded_cyc = audit.emit("cyclic_check", cyclic)
        local dec_cyc = assert(cjson.decode(encoded_cyc))
        assert.is_string(dec_cyc.encode_error)
        assert.are.equal("100001", dec_cyc.fields.player_id)
        assert.are.equal("login", dec_cyc.fields.command)
        assert.is_nil(dec_cyc.fields.secret)
        assert.are.equal("leak-me-not", cyclic.secret)

        -- opts.raw 声明的顶层原文子表（如 player_save_dropped.update）不脱敏，其余字段照常脱敏
        local raw_payload = {
            player_id = "100001",
            secret = "top-level-should-redact",
            extra = { password = "nested-should-redact" },
            update = {
                ["$set"] = {
                    ["modules.profile.signature"] = "我爱冒险",
                    ["modules.bag.items.cookie"] = 5,
                    ["modules.guild.secret"] = "club-motto",
                },
                profile = {
                    signature = "勇者签名",
                    password = "safe-save-field",
                    token = "save-token-raw",
                },
            },
        }
        local encoded_raw = audit.emit("player_save_dropped", raw_payload, { raw = { "update" } })
        local dec_raw = assert(cjson.decode(encoded_raw))
        assert.are.equal("***", dec_raw.fields.secret)
        assert.are.equal("***", dec_raw.fields.extra.password)
        assert.are.equal("我爱冒险", dec_raw.fields.update["$set"]["modules.profile.signature"])
        assert.are.equal(5, dec_raw.fields.update["$set"]["modules.bag.items.cookie"])
        assert.are.equal("club-motto", dec_raw.fields.update["$set"]["modules.guild.secret"])
        assert.are.equal("勇者签名", dec_raw.fields.update.profile.signature)
        assert.are.equal("safe-save-field", dec_raw.fields.update.profile.password)
        assert.are.equal("save-token-raw", dec_raw.fields.update.profile.token)
        assert.are.equal("top-level-should-redact", raw_payload.secret)
        -- opts.raw 传错形态（如 map 而非数组）必须立即报错，不能静默失效
        assert.has_error(function()
            audit.emit("bad_raw_opt", raw_payload, { raw = { update = true } })
        end)
    end)
end)
