local lfs = require("lfs")
local datatable = require("game.datatable")
local demo_check = require("datacheck.demo")

---@return table deps
---@return table store
local function make_datatable_deps()
    local store = {}
    local dc = {}
    local subscribers = {}
    local next_ch = 10

    local deps = {
        sharetable = {
            loadtable = function(name, tbl)
                store[name] = table.deep_copy(tbl)
            end,
            query = function(name)
                return store[name] and table.deep_copy(store[name]) or nil
            end,
        },
        datacenter = {
            set = function(g, k, v)
                dc[g .. ":" .. k] = v
            end,
            get = function(g, k)
                return dc[g .. ":" .. k]
            end,
        },
        multicast = {
            new = function(conf)
                local ch_id = conf and conf.channel or nil
                if ch_id == nil then
                    next_ch = next_ch + 1
                    ch_id = next_ch
                end
                local ch = {
                    channel = ch_id,
                    dispatch = conf and conf.dispatch or nil,
                }
                function ch:subscribe()
                    subscribers[ch_id] = subscribers[ch_id] or {}
                    subscribers[ch_id][#subscribers[ch_id] + 1] = ch
                end

                function ch:unsubscribe()
                    subscribers[ch_id] = nil
                end

                function ch:publish(msg)
                    for _, sub in ipairs(subscribers[ch_id] or {}) do
                        if sub.dispatch then
                            sub.dispatch(sub, 0, msg)
                        end
                    end
                end

                return ch
            end,
        },
    }
    return deps, store
end

describe("datacheck.demo", function()
    after_each(function()
        datatable.reset()
    end)

    it("校验真实 data/demo.lua，保留 [id] 主键索引并构建独立 by_code 二级索引", function()
        local deps = make_datatable_deps()
        datatable.set_deps(deps)
        local loaded = datatable.load_dir("../../data")
        assert.are.same({ "demo" }, loaded)

        datatable.attach()
        local tbl = datatable.get("demo")
        assert.are.equal("Demo Alpha", tbl[1001].name)
        assert.are.equal(100, tbl[1001].value)
        assert.are.equal("Demo Beta", tbl[1002].name)
        assert.are.equal("Demo Gamma", tbl[1003].name)

        assert.is_table(tbl.by_code)
        assert.are.equal(1001, tbl.by_code.demo_alpha.id)
        assert.are.equal("Demo Alpha", tbl.by_code.demo_alpha.name)
        assert.are.equal(1002, tbl.by_code.demo_beta.id)
        assert.are.equal(2, tbl.by_code.demo_beta.level)
        assert.are.equal(1003, tbl.by_code.demo_gamma.id)
        assert.are.equal(500, tbl.by_code.demo_gamma.value)
        -- 独立副本，无共享表引用别名
        assert.are_not.equal(tbl[1001], tbl.by_code.demo_alpha)
    end)

    it("严格拒绝各类非法配表结构与字段", function()
        -- 非 table 或空表
        assert.has_error(function()
            local not_table = "not-table"
            ---@cast not_table any
            demo_check.check(not_table)
        end)
        assert.has_error(function()
            demo_check.check({})
        end)

        -- 非整数键
        assert.has_error(function()
            demo_check.check({
                foo = { id = 1001, code = "a", name = "A", level = 1, value = 0 },
            })
        end)
        assert.has_error(function()
            demo_check.check({
                [1.5] = { id = 1.5, code = "a", name = "A", level = 1, value = 0 },
            })
        end)

        -- 条目非 table
        assert.has_error(function()
            demo_check.check({ [1001] = "bad" })
        end)

        -- id 与键不一致
        assert.has_error(function()
            demo_check.check({
                [1001] = { id = 1002, code = "a", name = "A", level = 1, value = 0 },
            })
        end)

        -- code 缺失/为空/重复
        assert.has_error(function()
            demo_check.check({
                [1001] = { id = 1001, code = "", name = "A", level = 1, value = 0 },
            })
        end)
        assert.has_error(function()
            demo_check.check({
                [1001] = { id = 1001, code = "dup", name = "A", level = 1, value = 10 },
                [1002] = { id = 1002, code = "dup", name = "B", level = 2, value = 20 },
            })
        end)

        -- name 缺失或为空
        assert.has_error(function()
            demo_check.check({
                [1001] = { id = 1001, code = "a", name = "", level = 1, value = 0 },
            })
        end)
        assert.has_error(function()
            demo_check.check({
                [1001] = { id = 1001, code = "a", level = 1, value = 0 },
            })
        end)

        -- level < 1 或非整数
        assert.has_error(function()
            demo_check.check({
                [1001] = { id = 1001, code = "a", name = "A", level = 0, value = 0 },
            })
        end)
        assert.has_error(function()
            demo_check.check({
                [1001] = { id = 1001, code = "a", name = "A", level = 1.5, value = 0 },
            })
        end)

        -- value < 0 / NaN / Inf / 非数字
        assert.has_error(function()
            demo_check.check({
                [1001] = { id = 1001, code = "a", name = "A", level = 1, value = -1 },
            })
        end)
        assert.has_error(function()
            demo_check.check({
                [1001] = { id = 1001, code = "a", name = "A", level = 1, value = 0 / 0 },
            })
        end)
        assert.has_error(function()
            demo_check.check({
                [1001] = { id = 1001, code = "a", name = "A", level = 1, value = math.huge },
            })
        end)
        assert.has_error(function()
            demo_check.check({
                [1001] = { id = 1001, code = "a", name = "A", level = 1, value = "10" },
            })
        end)

        -- 允许 value == 0 与浮点非负数
        local ok_tbl = demo_check.check({
            [1001] = { id = 1001, code = "zero_val", name = "Zero", level = 1, value = 0 },
            [1002] = { id = 1002, code = "float_val", name = "Float", level = 2, value = 12.5 },
        })
        assert.are.equal(0, ok_tbl[1001].value)
        assert.are.equal(12.5, ok_tbl.by_code.float_val.value)
    end)

    it("配合 datatable.reload 支持合法热重载与非法配置原子回滚", function()
        local tmp_dir = string.format("/tmp/skynet_game_dc_demo_%d_%d", os.time(), math.random(100000, 999999))
        assert(lfs.mkdir(tmp_dir))
        local function write_demo(content)
            local f = assert(io.open(tmp_dir .. "/demo.lua", "wb"))
            assert(f:write(content))
            f:close()
        end
        finally(function()
            os.remove(tmp_dir .. "/demo.lua")
            lfs.rmdir(tmp_dir)
        end)

        write_demo([[
return {
    [1001] = { id = 1001, code = "demo_alpha", name = "Alpha V1", level = 1, value = 100 },
}
]])

        local deps, store = make_datatable_deps()
        datatable.set_deps(deps)
        assert.are.same({ "demo" }, datatable.load_dir(tmp_dir))

        local reload_events = {}
        datatable.attach(function(names)
            reload_events[#reload_events + 1] = names
        end)
        assert.are.equal("Alpha V1", datatable.get("demo")[1001].name)

        -- 合法修改热重载生效
        write_demo([[
return {
    [1001] = { id = 1001, code = "demo_alpha", name = "Alpha V2", level = 2, value = 200 },
}
]])
        local reloaded = assert(datatable.reload(tmp_dir, { "demo" }))
        assert.are.same({ "demo" }, reloaded)
        assert.are.equal(1, #reload_events)
        assert.are.equal("Alpha V2", datatable.get("demo")[1001].name)
        assert.are.equal("Alpha V2", datatable.get("demo").by_code.demo_alpha.name)

        -- 写入重复 code 非法配表 -> 拒绝重载且现网 sharetable 与缓存不受污染
        write_demo([[
return {
    [1001] = { id = 1001, code = "dup_code", name = "Bad 1", level = 1, value = 10 },
    [1002] = { id = 1002, code = "dup_code", name = "Bad 2", level = 1, value = 20 },
}
]])
        local res, err = datatable.reload(tmp_dir, { "demo" })
        assert.is_nil(res)
        assert.is_truthy(tostring(err):find("重复 code", 1, true))
        assert.are.equal("Alpha V2", store.demo[1001].name)
        assert.are.equal("Alpha V2", datatable.get("demo")[1001].name)
        assert.are.equal(1, #reload_events)
    end)
end)
