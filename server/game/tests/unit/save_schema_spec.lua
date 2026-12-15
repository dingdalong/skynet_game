local orm = require("orm")
local save_schema = require("player.save_schema")

describe("player.save_schema", function()
    it("与 server/game/schema/*.proto 生成结果结构完全一致", function()
        local tmp_file = os.tmpname()
        finally(function()
            os.remove(tmp_file)
        end)

        local ok = os.execute(string.format('sh tools/gen_save_schema.sh schema "%s"', tmp_file))
        assert.is_truthy(ok)

        local generated = assert(loadfile(tmp_file, "t"))()
        assert.is_table(generated.PlayerSave)
        assert.is_nil(generated.PlayerModules)
        assert.is_table(generated.DemoData)

        local function collect_struct_fields(schema_mod)
            local summary = {}
            for name, def in pairs(schema_mod) do
                if type(def) == "table" and def.type == "struct" and type(def.fields) == "function" then
                    local field_types = {}
                    for _, field in ipairs(def.fields()) do
                        field_types[field] = tostring(def[field])
                    end
                    summary[name] = field_types
                end
            end
            return summary
        end

        assert.are.same(collect_struct_fields(generated), collect_struct_fields(save_schema))
    end)

    it("支持 PlayerSave 与 DemoData 独立 ORM 根对象自动标脏、类型与保留前缀校验及字段级增量导出", function()
        local doc = save_schema.PlayerSave.new({
            account = "alice",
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
        doc.flags.is_gm = nil
        doc.flags.vip = true
        assert.is_true(orm.is_dirty(doc))
        assert.is_true(orm.is_dirty(demo))

        local dirty_doc, update_doc = orm.commit_mongo(doc, { plain = true })
        assert.is_true(dirty_doc)
        assert.are.same({
            ["$set"] = {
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
