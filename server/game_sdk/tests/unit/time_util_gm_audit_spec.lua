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
            log = {
                info = function(tag, fmt, ...)
                    logged[#logged + 1] = { tag = tag, msg = string.format(fmt, ...) }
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

        -- 四次调用全部产生合法 JSON 审计日志，软失败准确标记 ok=false/code/error
        assert.are.equal(4, #logged)
        for index = 1, 4 do
            assert.are.equal("audit", logged[index].tag)
            local decoded = assert(cjson.decode(logged[index].msg))
            assert.are.equal("gm", decoded.event)
            assert.is_number(decoded.ts)
        end
        local soft_audit = assert(cjson.decode(logged[3].msg))
        assert.is_false(soft_audit.fields.ok)
        assert.are.equal(400, soft_audit.fields.code)
        assert.are.equal("bad_param", soft_audit.fields.error)

        local summary = gm:list()
        assert.are.equal(3, #summary.server)
        assert.are.equal("boom", summary.server[1].name)
        assert.are.equal("reload_data", summary.server[2].name)
        assert.are.equal("soft_fail", summary.server[3].name)
        assert.are.equal(1, #summary.player)
        assert.are.equal("set_count", summary.player[1].name)
    end)
end)
