local orm = require("orm")
local save_schema = require("player.save_schema")

describe("player.save_schema", function()
    it("包含 PlayerSave 与 DemoData 独立结构并声明完整字段集合", function()
        assert.is_table(save_schema.PlayerSave)
        assert.is_nil(save_schema.PlayerModules)
        assert.is_table(save_schema.DemoData)

        local player_fields = {}
        for _, f in ipairs(save_schema.PlayerSave.fields()) do
            player_fields[f] = true
        end
        assert.is_true(player_fields.account)
        assert.is_true(player_fields.name)
        assert.is_true(player_fields.created_at)
        assert.is_true(player_fields.last_login_at)
        assert.is_true(player_fields.last_day_index)
        assert.is_true(player_fields.last_week_index)
        assert.is_true(player_fields.flags)
        assert.is_true(player_fields.applied_migrations)
    end)

    it("支持 PlayerSave 与 DemoData 独立 ORM 根对象自动标脏、类型与保留前缀校验及字段级增量导出", function()
        local doc = save_schema.PlayerSave.new({
            account = "alice",
            name = "Alice",
            created_at = 1700000000,
            last_login_at = 1700000000,
            last_day_index = 19700,
            last_week_index = 2814,
            flags = { is_gm = true },
            applied_migrations = {},
        })
        local demo = save_schema.DemoData.new({
            echo_count = 1,
            daily_echo_count = 1,
            last_message = "hi",
            inbox_count = 0,
            last_new_day = 0,
        })

        assert.is_false(orm.is_dirty(doc))
        assert.is_false(orm.is_dirty(demo))

        -- 写入错误类型、未定义字段、保留前缀、非法 BSON 键与含 NUL 字符串时立即暴露且不污染脏状态
        assert.has_error(function()
            demo.echo_count = "not_an_int"
        end)
        assert.has_error(function()
            demo.nonexistent_field = 1
        end)
        assert.has_error(function()
            demo.last_message = "abc\0def"
        end)
        assert.has_error(function()
            doc.flags["bad.key"] = true
        end)
        assert.has_error(function()
            doc.flags["__dirty"] = true
        end)
        assert.is_false(orm.is_dirty(doc))
        assert.is_false(orm.is_dirty(demo))

        -- 分别修改顶层与模块 ORM，各自独立输出最小字段级增量
        demo.echo_count = 2
        doc.name = "AliceNew"
        doc.flags.is_gm = nil
        doc.flags.vip = true
        assert.is_true(orm.is_dirty(doc))
        assert.is_true(orm.is_dirty(demo))

        local dirty_doc, update_doc = orm.commit_mongo(doc, { plain = true })
        assert.is_true(dirty_doc)
        assert.are.same({
            ["$set"] = {
                name = "AliceNew",
                ["flags.vip"] = true,
            },
            ["$unset"] = {
                ["flags.is_gm"] = true,
            },
        }, update_doc)
        assert.is_false(orm.is_dirty(doc))

        local dirty_demo, update_demo = orm.commit_mongo(demo, { plain = true })
        assert.is_true(dirty_demo)
        assert.are.same({
            ["$set"] = {
                echo_count = 2,
            },
        }, update_demo)
        assert.is_false(orm.is_dirty(demo))

        -- 无变更时不产生更新
        local dirty2, update2 = orm.commit_mongo(doc, { plain = true })
        assert.is_false(dirty2)
        assert.are.same({}, update2)
    end)
end)
