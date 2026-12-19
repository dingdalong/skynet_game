local cjson = require("cjson.safe")
local lfs = require("lfs")
local base_error = require("base_error")
local inbox = require("game.inbox")
local datatable = require("game.datatable")
local SignedRequest = require("game.signed_request")
local Metrics = require("helper.metrics")
local Scope = require("testkit.modules")

describe("game.inbox, game.datatable & service.admin", function()
    after_each(function()
        datatable.reset()
    end)

    it("game.inbox 支持四态原子认领、mark_done/mark_failed/list_stuck，且已处理 op.id 重投绝不重插不唤醒", function()
        local docs = {}
        local calls = {}
        local fail_claim_on_call = nil
        local claim_call_count = 0

        local fake_rpc = {
            call_no_timeout = function(addr, cmd, col, arg1, arg2, arg3)
                calls[#calls + 1] = {
                    kind = "call_no_timeout",
                    addr = addr,
                    cmd = cmd,
                    col = col,
                    arg1 = arg1,
                    arg2 = arg2,
                    arg3 = arg3,
                }
                if cmd == "find_and_modify" and arg1.upsert == true then
                    local id = arg1.query._id
                    local existing = docs[id]
                    if existing then
                        return base_error.succ, table.deep_copy(existing), { updatedExisting = true }
                    end
                    local inserted = table.deep_copy(arg1.update["$setOnInsert"])
                    docs[id] = inserted
                    return base_error.succ, table.deep_copy(inserted), { updatedExisting = false, upserted = id }
                end
                if cmd == "find_and_modify" and arg1.update and arg1.update["$set"] then
                    claim_call_count = claim_call_count + 1
                    if fail_claim_on_call ~= nil and claim_call_count == fail_claim_on_call then
                        return base_error.call_fail
                    end
                    local q = arg1.query
                    local candidates = {}
                    for _, d in pairs(docs) do
                        local expire_ok = true
                        if q.expire_at and q.expire_at["$gt"] then
                            expire_ok = d.expire_at and d.expire_at.__bson_date > q.expire_at["$gt"].__bson_date
                        end
                        if d.player_id == q.player_id and d.status == q.status and expire_ok then
                            candidates[#candidates + 1] = d
                        end
                    end
                    table.sort(candidates, function(a, b)
                        if a.created_at ~= b.created_at then
                            return a.created_at < b.created_at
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
                if cmd == "update_many_fields" then
                    local ids = arg1._id["$in"]
                    local id_set = {}
                    for i = 1, #ids do
                        id_set[ids[i]] = true
                    end
                    local matched = 0
                    for _, d in pairs(docs) do
                        if id_set[d._id] and d.status == arg1.status then
                            for k, v in pairs(arg2) do
                                d[k] = v
                            end
                            matched = matched + 1
                        end
                    end
                    return base_error.succ, matched
                end
                if cmd == "update_fields" then
                    local d = docs[arg1._id]
                    if d and d.status == arg1.status then
                        for k, v in pairs(arg2) do
                            d[k] = v
                        end
                        return base_error.succ, 1
                    end
                    return base_error.succ, 0
                end
                error("unexpected cmd: " .. tostring(cmd))
            end,
            call = function(addr, cmd, col, filter, opts)
                calls[#calls + 1] = { kind = "call", addr = addr, cmd = cmd, col = col, filter = filter, opts = opts }
                if cmd == "find_one" then
                    local existing = docs[filter._id]
                    return base_error.succ, existing and table.deep_copy(existing) or nil
                end
                assert.are.equal("find", cmd)
                local rows = {}
                for _, d in pairs(docs) do
                    local pid_ok = (filter.player_id == nil) or (d.player_id == filter.player_id)
                    local match = false
                    if filter["$or"] then
                        for _, branch in ipairs(filter["$or"]) do
                            if branch.status == d.status then
                                if branch.claimed_at == nil or (d.claimed_at or 0) <= branch.claimed_at["$lte"] then
                                    match = true
                                end
                            end
                        end
                    elseif filter.status == d.status then
                        if filter.claimed_at == nil or (d.claimed_at or 0) <= filter.claimed_at["$lte"] then
                            match = true
                        end
                    end
                    if pid_ok and match then
                        local copy = table.deep_copy(d)
                        if opts and opts.projection and opts.projection.expire_at == 0 then
                            copy.expire_at = nil
                        end
                        rows[#rows + 1] = copy
                    end
                end
                table.sort(rows, function(a, b)
                    if (a.claimed_at or 0) ~= (b.claimed_at or 0) then
                        return (a.claimed_at or 0) < (b.claimed_at or 0)
                    end
                    return a._id < b._id
                end)
                local limit = opts and opts.limit or #rows
                while #rows > limit do
                    rows[#rows] = nil
                end
                return base_error.succ, rows
            end,
            send = function(target, method, ...)
                calls[#calls + 1] = { kind = "send", target = target, method = method, args = table.pack(...) }
                return base_error.succ
            end,
        }
        local fake_bson = {
            date = function(ts)
                return { __bson_date = ts }
            end,
        }
        local base_opts = {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000000,
            topology = { game_nodes = { "game" }, agents_per_game = 2 },
            local_node = "game",
        }
        local function wake_count()
            local n = 0
            for i = 1, #calls do
                if calls[i].kind == "send" and calls[i].method == "wake_inbox" then
                    n = n + 1
                end
            end
            return n
        end

        -- 1. 首次投递写入 status="pending"、默认 30 天 TTL 并发送 wake_inbox
        local doc1, created1 = inbox.enqueue("100001", {
            id = "op-1",
            kind = "mail",
            payload = { gold = 50 },
        }, base_opts)
        assert.is_true(created1)
        assert.are.equal("op-1", assert(doc1)._id)
        assert.are.equal("pending", assert(doc1).status)
        assert.are.same({ __bson_date = 1700000000 + 30 * 86400 }, assert(doc1).expire_at)
        assert.are.equal(1, wake_count())

        -- 仍为 pending 时重复投递：created=false 但允许重新唤醒
        local doc1_retry, created1_retry = inbox.enqueue("100001", {
            id = "op-1",
            kind = "mail",
            payload = { gold = 50 },
        }, base_opts)
        assert.is_false(created1_retry)
        assert.are.equal("pending", assert(doc1_retry).status)
        assert.are.equal(2, wake_count())

        -- 再投递 op-2（稍晚）与已过期 op-expired
        inbox.enqueue("100001", { id = "op-2", kind = "poison", payload = {}, ttl_sec = 3600 }, {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000010,
            wake = false,
        })
        inbox.enqueue("100001", { id = "op-expired", kind = "mail", payload = {}, ttl_sec = 5 }, {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000000,
            wake = false,
        })

        -- 2. claim_batch 原子按 (created_at, _id) 升序认领未过期条目，跳过 op-expired
        local claimed = inbox.claim_batch("100001", 10, ".database", {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000020,
        })
        assert.are.equal(2, #claimed)
        assert.are.equal("op-1", claimed[1]._id)
        assert.are.equal("claimed", claimed[1].status)
        assert.are.equal(1700000020, claimed[1].claimed_at)
        assert.are.equal("op-2", claimed[2]._id)
        assert.are.equal("claimed", claimed[2].status)

        -- 再次 claim_next 无剩余可认领条目
        assert.is_nil(inbox.claim_next("100001", ".database", {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000020,
        }))

        -- 3. op-1 处于 claimed 时重投同 id：绝不重插且不发送 wake_inbox
        local wakes_before_claimed = wake_count()
        local doc1_claimed, created1_claimed = inbox.enqueue("100001", {
            id = "op-1",
            kind = "mail",
            payload = { gold = 50 },
        }, base_opts)
        assert.is_false(created1_claimed)
        assert.are.equal("claimed", assert(doc1_claimed).status)
        assert.are.equal(wakes_before_claimed, wake_count())

        -- 4. mark_done 仅将 claimed 翻为 done，不删除文档；done 后重投同 id 绝不重插不唤醒
        local done_n = inbox.mark_done({ "op-1" }, ".database", { rpc = fake_rpc, now = 1700000030 })
        assert.are.equal(1, done_n)
        assert.are.equal("done", docs["op-1"].status)
        assert.are.equal(1700000030, docs["op-1"].done_at)

        local doc1_done, created1_done = inbox.enqueue("100001", {
            id = "op-1",
            kind = "mail",
            payload = { gold = 50 },
        }, base_opts)
        assert.is_false(created1_done)
        assert.are.equal("done", assert(doc1_done).status)
        assert.are.equal(wakes_before_claimed, wake_count())

        -- 5. mark_failed 将毒消息翻为 failed 并安全截断超长中文错误至 <=512 字节合法 UTF-8
        local long_cn_err = string.rep("错误详情", 200)
        local fail_n = inbox.mark_failed("op-2", long_cn_err, ".database", { rpc = fake_rpc, now = 1700000040 })
        assert.are.equal(1, fail_n)
        assert.are.equal("failed", docs["op-2"].status)
        assert.are.equal(1700000040, docs["op-2"].failed_at)
        assert.is_true(#docs["op-2"].error <= 512)
        assert.is_not_nil(utf8.len(docs["op-2"].error))

        -- failed 后重投同 id 同样绝不重插不唤醒
        local doc2_failed, created2_failed = inbox.enqueue("100001", {
            id = "op-2",
            kind = "poison",
            payload = {},
        }, base_opts)
        assert.is_false(created2_failed)
        assert.are.equal("failed", assert(doc2_failed).status)
        assert.are.equal(wakes_before_claimed, wake_count())

        -- 6. list_stuck 查滞留 claimed（claimed_at <= now - stale_sec）与 failed，且剔除 expire_at
        inbox.enqueue("100001", { id = "op-stuck", kind = "mail", payload = {} }, {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000050,
            wake = false,
        })
        inbox.enqueue("100001", { id = "op-fresh", kind = "mail", payload = {} }, {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000120,
            wake = false,
        })
        assert.are.equal("op-stuck", assert(inbox.claim_next("100001", {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000050,
        }))._id)
        assert.are.equal("op-fresh", assert(inbox.claim_next("100001", {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000120,
        }))._id)

        local stuck = inbox.list_stuck({ rpc = fake_rpc, now = 1700000130, stale_sec = 60, limit = 50 })
        assert.are.equal(2, #stuck)
        assert.are.equal("op-2", stuck[1]._id)
        assert.are.equal("failed", stuck[1].status)
        assert.is_nil(stuck[1].expire_at)
        assert.are.equal("op-stuck", stuck[2]._id)
        assert.are.equal("claimed", stuck[2].status)
        assert.is_nil(stuck[2].expire_at)

        local only_claimed = inbox.list_stuck({
            rpc = fake_rpc,
            now = 1700000130,
            stale_sec = 60,
            status = "claimed",
            player_id = "100001",
        })
        assert.are.equal(1, #only_claimed)
        assert.are.equal("op-stuck", only_claimed[1]._id)

        -- 7. claim_batch 中途 DB 失败时返回此前已认领条目与 partial_err，绝不抛弃已认领条目
        inbox.enqueue("100001", { id = "op-p1", kind = "mail", payload = {} }, {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000200,
            wake = false,
        })
        inbox.enqueue("100001", { id = "op-p2", kind = "mail", payload = {} }, {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000201,
            wake = false,
        })
        fail_claim_on_call = claim_call_count + 2
        local partial_ops, partial_err = inbox.claim_batch("100001", 10, {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 1700000210,
        })
        fail_claim_on_call = nil
        assert.are.equal(1, #partial_ops)
        assert.are.equal("op-p1", partial_ops[1]._id)
        assert.is_not_nil(partial_err)

        -- 8. 拒绝不安全 BSON payload（非法 UTF-8 / 稀疏数组）及跨玩家 op.id 冲突
        assert.error_matches(function()
            inbox.enqueue("100001", { id = "op-bad-utf8", kind = "mail", payload = { text = "\xff\xfe" } }, {
                rpc = fake_rpc,
                bson = fake_bson,
                now = 1700000000,
                wake = false,
            })
        end, "UTF%-8")

        assert.error_matches(function()
            inbox.enqueue("100002", { id = "op-1", kind = "mail", payload = {} }, {
                rpc = fake_rpc,
                bson = fake_bson,
                now = 1700000000,
                wake = false,
            })
        end, "归属冲突")

        -- 9. 并发 upsert 触发 E11000 (call_fail) 时自动回读既有记录返回 (doc, false) 不报错，且 mark_done 返回 (updated, expected)
        local race_rpc = {
            call_no_timeout = function(_addr, cmd)
                assert.are.equal("find_and_modify", cmd)
                return base_error.call_fail
            end,
            call = fake_rpc.call,
            send = fake_rpc.send,
        }
        local race_doc, race_created = inbox.enqueue("100001", { id = "op-1", kind = "mail", payload = {} }, {
            rpc = race_rpc,
            bson = fake_bson,
            now = 1700000000,
            wake = false,
        })
        assert.is_false(race_created)
        assert.are.equal("done", assert(race_doc).status)

        local partial_updated, partial_expected =
            inbox.mark_done({ "op-p1", "op-1" }, ".database", { rpc = fake_rpc, now = 1700000220 })
        assert.are.equal(1, partial_updated)
        assert.are.equal(2, partial_expected)

        -- 9. bson.date 32 位上限边界：0xFFFFFFFF 允许，超界与溢出拒绝
        local boundary_doc = inbox.enqueue("100001", {
            id = "op-max-ts",
            kind = "mail",
            ttl_sec = 1,
        }, {
            rpc = fake_rpc,
            bson = fake_bson,
            now = 0xFFFFFFFE,
            wake = false,
        })
        assert.are.same({ __bson_date = 0xFFFFFFFF }, assert(boundary_doc).expire_at)

        assert.error_matches(function()
            inbox.enqueue("100001", {
                id = "op-overflow-ts",
                kind = "mail",
                ttl_sec = 1,
            }, {
                rpc = fake_rpc,
                bson = fake_bson,
                now = 0xFFFFFFFF,
                wake = false,
            })
        end, "0xFFFFFFFF")

        assert.error_matches(function()
            inbox.enqueue("100001", {
                id = "op-huge-ttl",
                kind = "mail",
                ttl_sec = math.maxinteger,
            }, {
                rpc = fake_rpc,
                bson = fake_bson,
                now = 1700000000,
                wake = false,
            })
        end, "0xFFFFFFFF")
    end)

    it("game.datatable 沙箱加载、datacheck 校验原子发布并经组播热失效本地缓存", function()
        local tmp_dir = string.format("/tmp/skynet_game_dt_%d_%d", os.time(), math.random(100000, 999999))
        assert(lfs.mkdir(tmp_dir))
        local function write_tmp(name, content)
            local f = assert(io.open(tmp_dir .. "/" .. name, "wb"))
            assert(f:write(content))
            f:close()
        end
        finally(function()
            os.remove(tmp_dir .. "/alpha.lua")
            os.remove(tmp_dir .. "/beta.lua")
            os.remove(tmp_dir .. "/broken.lua")
            lfs.rmdir(tmp_dir)
        end)

        write_tmp("alpha.lua", "return { [1] = { id = 1, name = 'v1' } }\n")
        write_tmp("beta.lua", "return { rate = 10 }\n")

        local store = {}
        local dc_data = {}
        local subscribers = {}
        local next_channel = 100
        local unsubscribed = false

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
                    dc_data[g .. "." .. k] = v
                end,
                get = function(g, k)
                    return dc_data[g .. "." .. k]
                end,
            },
            multicast = {
                new = function(conf)
                    local ch_id = conf and conf.channel or nil
                    if ch_id == nil then
                        next_channel = next_channel + 1
                        ch_id = next_channel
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
                        unsubscribed = true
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

        local scope = Scope.new({
            log = { failure = function() end },
            ["game.datatable"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local dt = require("game.datatable")
        dt.set_deps(deps)

        -- 1. 正常加载 + datacheck 转换表结构
        local loaded = dt.load_dir(tmp_dir, {
            validators = {
                alpha = function(raw)
                    return { by_id = raw, count = 1 }
                end,
            },
        })
        assert.are.same({ "alpha", "beta" }, loaded)
        assert.are.equal(101, dc_data["game.datatable_channel"])

        local reloaded_events = {}
        dt.attach(function(names)
            reloaded_events[#reloaded_events + 1] = names
        end)

        local alpha_v1 = dt.get("alpha")
        local beta_v1 = dt.get("beta")
        assert.are.equal("v1", alpha_v1.by_id[1].name)
        assert.are.equal(10, beta_v1.rate)
        -- 命中缓存返回同一引用
        assert.are.equal(alpha_v1, dt.get("alpha"))

        -- 2. 破坏 beta 尝试同时重载 alpha+beta -> 校验失败返回 nil, err，alpha 也不得被发布
        write_tmp("alpha.lua", "return { [1] = { id = 1, name = 'v2' } }\n")
        write_tmp("beta.lua", "return os.time()\n") -- 沙箱无 os 全局，执行必失败
        local failed, fail_err = dt.reload(tmp_dir, { "alpha", "beta" })
        assert.is_nil(failed)
        assert.is_string(fail_err)
        assert.are.equal("v1", store.alpha.by_id[1].name)
        assert.are.equal(0, #reloaded_events)

        -- 3. 修复后单独重载 alpha -> beta 缓存保持，alpha 缓存失效并触发 on_reload
        local reloaded, reload_err = dt.reload(tmp_dir, { "alpha" }, {
            validators = {
                alpha = function(raw)
                    return { by_id = raw, count = 2 }
                end,
            },
        })
        assert.is_nil(reload_err)
        assert.are.same({ "alpha" }, reloaded)
        assert.are.equal(1, #reloaded_events)
        assert.are.same({ "alpha" }, reloaded_events[1])
        assert.are.equal("v2", dt.get("alpha").by_id[1].name)
        assert.are.equal(beta_v1, dt.get("beta"))

        -- 4. detach 退订组播并清空缓存
        dt.detach()
        assert.is_true(unsubscribed)
    end)

    it("game.datatable 支持跨服务 reload（发现组播通道、datacheck 转换与校验失败原子回滚）", function()
        local tmp_dir = string.format("/tmp/skynet_game_dt_xsvc_%d_%d", os.time(), math.random(100000, 999999))
        assert(lfs.mkdir(tmp_dir))
        local function write_tmp(name, content)
            local f = assert(io.open(tmp_dir .. "/" .. name, "wb"))
            assert(f:write(content))
            f:close()
        end
        finally(function()
            os.remove(tmp_dir .. "/demo.lua")
            os.remove(tmp_dir .. "/extra.lua")
            lfs.rmdir(tmp_dir)
        end)

        write_tmp("demo.lua", "return { [1001] = { id = 1001, code = 'alpha', name = 'Demo Alpha' } }\n")
        write_tmp("extra.lua", "return { version = 1 }\n")

        local store = {}
        local loadtable_calls = 0
        local dc_data = {}
        local subscribers = {}
        local publisher_confs = {}
        local publish_calls = 0
        local next_channel = 200

        local deps = {
            sharetable = {
                loadtable = function(name, tbl)
                    loadtable_calls = loadtable_calls + 1
                    store[name] = table.deep_copy(tbl)
                end,
                query = function(name)
                    return store[name] and table.deep_copy(store[name]) or nil
                end,
            },
            datacenter = {
                set = function(g, k, v)
                    dc_data[g .. "." .. k] = v
                end,
                get = function(g, k)
                    return dc_data[g .. "." .. k]
                end,
            },
            multicast = {
                new = function(conf)
                    local ch_id = conf and conf.channel or nil
                    if ch_id == nil then
                        next_channel = next_channel + 1
                        ch_id = next_channel
                    elseif conf and conf.dispatch == nil then
                        publisher_confs[#publisher_confs + 1] = conf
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
                        local list = subscribers[ch_id]
                        if not list then
                            return
                        end
                        for i = #list, 1, -1 do
                            if list[i] == ch then
                                table.remove(list, i)
                            end
                        end
                    end

                    function ch:publish(msg)
                        publish_calls = publish_calls + 1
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

        local scope = Scope.new({
            log = { failure = function() end },
            ["game.datatable"] = false,
            ["datacheck.demo"] = function(raw)
                local out = { by_code = {} }
                for id, row in pairs(raw) do
                    if type(row) ~= "table" or type(row.name) ~= "string" or row.name == "" then
                        return false, "missing_name:" .. tostring(id)
                    end
                    if out.by_code[row.code] ~= nil then
                        return nil, "duplicate_code:" .. tostring(row.code)
                    end
                    out[id] = row
                    out.by_code[row.code] = row
                end
                return out
            end,
            ["datacheck.extra"] = {
                check = function(raw)
                    assert(type(raw.version) == "number" and raw.version >= 1, "invalid_extra_version")
                    return raw
                end,
            },
        })
        finally(function()
            scope:restore()
        end)

        -- 模拟三个独立服务 VM：main（仅 load_dir）、agent（attach + on_reload）、login（attach + reload）
        local function spawn_service_vm()
            package.loaded["game.datatable"] = nil
            local vm = require("game.datatable")
            vm.set_deps(deps)
            return vm
        end

        local main_dt = spawn_service_vm()
        local agent_dt = spawn_service_vm()
        local login_dt = spawn_service_vm()

        local loaded = main_dt.load_dir(tmp_dir)
        assert.are.same({ "demo", "extra" }, loaded)
        assert.are.equal(201, dc_data["game.datatable_channel"])
        assert.are.equal(2, loadtable_calls)

        local agent_reloaded = {}
        agent_dt.attach(function(names)
            agent_reloaded[#agent_reloaded + 1] = names
        end)
        login_dt.attach()
        assert.is_nil(login_dt._state.pub_channel)

        local agent_demo_v1 = agent_dt.get("demo")
        local login_demo_v1 = login_dt.get("demo")
        assert.are.equal("Demo Alpha", agent_demo_v1[1001].name)
        assert.are.equal(1001, agent_demo_v1.by_code.alpha.id)
        assert.are.equal("Demo Alpha", login_demo_v1[1001].name)

        -- 1. 跨服务（.login）合法重载：从 datacenter 发现通道并创建发布者，所有订阅服务缓存失效
        write_tmp("demo.lua", "return { [1001] = { id = 1001, code = 'alpha', name = 'Demo Beta' } }\n")
        write_tmp("extra.lua", "return { version = 2 }\n")
        local reloaded, reload_err = login_dt.reload(tmp_dir)
        assert.is_nil(reload_err)
        assert.are.same({ "demo", "extra" }, reloaded)
        assert.are.equal(1, #publisher_confs)
        assert.are.equal(201, publisher_confs[1].channel)
        assert.are.equal(1, publish_calls)
        assert.are.equal(4, loadtable_calls)
        assert.are.equal(1, #agent_reloaded)
        assert.are.same({ "demo", "extra" }, agent_reloaded[1])
        assert.are.equal("Demo Beta", agent_dt.get("demo")[1001].name)
        assert.are.equal("Demo Beta", agent_dt.get("demo").by_code.alpha.name)
        assert.are.equal("Demo Beta", login_dt.get("demo")[1001].name)
        assert.are.equal(2, agent_dt.get("extra").version)

        -- 2. 第 2 张表（extra）校验失败：零 sharetable 写入、零组播，demo 保持 v2 不被污染
        local cached_demo_v2 = agent_dt.get("demo")
        write_tmp("demo.lua", "return { [1001] = { id = 1001, code = 'alpha', name = 'Demo Gamma' } }\n")
        write_tmp("extra.lua", "return { version = 0 }\n")
        local r_fail1, err1 = login_dt.reload(tmp_dir)
        assert.is_nil(r_fail1)
        assert.is_truthy(err1 and err1:find("invalid_extra_version", 1, true))
        assert.are.equal(4, loadtable_calls)
        assert.are.equal(1, publish_calls)
        assert.are.equal("Demo Beta", store.demo[1001].name)
        assert.are.equal(cached_demo_v2, agent_dt.get("demo"))

        -- 3. datacheck 返回 false, err 与 nil, err 均被拒绝且零发布
        write_tmp("demo.lua", "return { [1001] = { id = 1001, code = 'alpha', name = '' } }\n")
        local r_fail2, err2 = login_dt.reload(tmp_dir, { "demo" })
        assert.is_nil(r_fail2)
        assert.is_truthy(err2 and err2:find("missing_name:1001", 1, true))
        assert.are.equal(4, loadtable_calls)
        assert.are.equal(1, publish_calls)

        write_tmp(
            "demo.lua",
            "return { [1001] = { id = 1001, code = 'dup', name = 'A' }, [1002] = { id = 1002, code = 'dup', name = 'B' } }\n"
        )
        local r_fail3, err3 = login_dt.reload(tmp_dir, { "demo" })
        assert.is_nil(r_fail3)
        assert.is_truthy(err3 and err3:find("duplicate_code:dup", 1, true))
        assert.are.equal(4, loadtable_calls)
        assert.are.equal(1, publish_calls)
        assert.are.equal("Demo Beta", agent_dt.get("demo")[1001].name)

        -- 4. 非法 names 参数返回 nil, err
        local r_bad_empty, err_empty = login_dt.reload(tmp_dir, {})
        assert.is_nil(r_bad_empty)
        assert.is_string(err_empty)
        local r_bad_name, err_name = login_dt.reload(tmp_dir, { "../secret" })
        assert.is_nil(r_bad_name)
        assert.is_string(err_name)
        local r_bad_hash, err_hash = login_dt.reload(tmp_dir, { "demo", extra = true })
        assert.is_nil(r_bad_hash)
        assert.is_string(err_hash)

        agent_dt.reset()
        login_dt.reset()
        main_dt.reset()
    end)

    it("game.datatable.get() 在 sharetable.query 让出期间遭遇重载不缓存旧视图并自动重查新版本", function()
        local current_store = { alpha = { version = 1 } }
        local query_calls = 0
        local paused_co = nil

        local deps = {
            sharetable = {
                query = function(name)
                    query_calls = query_calls + 1
                    local snapshot = table.deep_copy(current_store[name])
                    if query_calls == 1 then
                        paused_co = coroutine.running()
                        coroutine.yield("query_wait")
                    end
                    return snapshot
                end,
            },
        }

        local scope = Scope.new({
            log = { failure = function() end },
            ["game.datatable"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local dt = require("game.datatable")
        dt.set_deps(deps)

        -- 1. 协程 A 查询 alpha 挂起在 sharetable.query（已读到 v1）
        local got_a
        local co_a = coroutine.create(function()
            got_a = dt.get("alpha")
        end)
        local ok1, y1 = coroutine.resume(co_a)
        assert.is_true(ok1)
        assert.are.equal("query_wait", y1)
        assert.are.equal(1, query_calls)

        -- 挂起期间发生热重载：底层更新为 v2 并通过组播递增 versions.alpha
        current_store.alpha = { version = 2 }
        dt._on_multicast({ names = { "alpha" } })

        -- 恢复协程 A：发现 version 已变化，丢弃旧 v1 并重查 v2，最终返回并缓存 v2
        local ok2 = coroutine.resume(assert(paused_co))
        assert.is_true(ok2)
        assert.are.equal(2, query_calls)
        assert.are.equal(2, got_a.version)
        assert.are.equal(got_a, dt.get("alpha"))
        assert.are.equal(2, query_calls)

        -- 2. 若让出期间另一协程已将最新版本写入缓存，恢复后直接复用缓存不再重复查
        dt._on_multicast({ names = { "alpha" } })
        current_store.alpha = { version = 3 }
        query_calls = 0
        local got_c
        local co_c = coroutine.create(function()
            got_c = dt.get("alpha")
        end)
        local ok3, y3 = coroutine.resume(co_c)
        assert.is_true(ok3)
        assert.are.equal("query_wait", y3)

        current_store.alpha = { version = 4 }
        dt._on_multicast({ names = { "alpha" } })
        local cached_v4 = dt.get("alpha")
        assert.are.equal(4, cached_v4.version)
        assert.are.equal(2, query_calls)

        local ok4 = coroutine.resume(assert(paused_co))
        assert.is_true(ok4)
        assert.are.equal(cached_v4, got_c)
        assert.are.equal(2, query_calls)

        dt.reset()
        assert.is_nil(dt._state.versions.alpha)
    end)

    it("game.datatable 发布前预校验 skynet.pack 安全性（无环、深度<=31、合法类型、无 NaN 键）确保零部分发布", function()
        local tmp_dir = string.format("/tmp/skynet_game_dt_pack_%d_%d", os.time(), math.random(100000, 999999))
        assert(lfs.mkdir(tmp_dir))
        local function write_tmp(name, content)
            local f = assert(io.open(tmp_dir .. "/" .. name, "wb"))
            assert(f:write(content))
            f:close()
        end
        finally(function()
            os.remove(tmp_dir .. "/alpha.lua")
            os.remove(tmp_dir .. "/beta.lua")
            lfs.rmdir(tmp_dir)
        end)

        local store = {}
        local loadtable_calls = 0
        local publish_calls = 0
        local dc_data = {}

        local deps = {
            sharetable = {
                loadtable = function(name, tbl)
                    loadtable_calls = loadtable_calls + 1
                    store[name] = table.deep_copy(tbl)
                end,
                query = function(name)
                    return store[name] and table.deep_copy(store[name]) or nil
                end,
            },
            datacenter = {
                set = function(g, k, v)
                    dc_data[g .. "." .. k] = v
                end,
                get = function(g, k)
                    return dc_data[g .. "." .. k]
                end,
            },
            multicast = {
                new = function(conf)
                    return {
                        channel = conf and conf.channel or 301,
                        subscribe = function() end,
                        unsubscribe = function() end,
                        publish = function()
                            publish_calls = publish_calls + 1
                        end,
                    }
                end,
            },
        }

        local scope = Scope.new({
            log = { failure = function() end },
            ["game.datatable"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local dt = require("game.datatable")
        dt.set_deps(deps)

        -- 辅助函数：构造指定层数嵌套表（depth=1 为单层表 { leaf = "ok" }）
        local function make_nested(depth)
            local cur = { leaf = "ok" }
            for _ = 2, depth do
                cur = { child = cur }
            end
            return cur
        end

        -- 1. 合法基准（含 depth = 31 边界）允许 load_dir 成功发布
        write_tmp("alpha.lua", "return { v = 1 }\n")
        write_tmp("beta.lua", "return { v = 1 }\n")
        local loaded = dt.load_dir(tmp_dir, {
            validators = {
                beta = function()
                    return make_nested(31)
                end,
            },
        })
        assert.are.same({ "alpha", "beta" }, loaded)
        assert.are.equal(2, loadtable_calls)

        -- 2. reload 批次中 alpha 合法而 beta 含循环引用 / 超深度(32) / 函数 / 协程 / userdata / NaN 键 -> 全部零发布
        write_tmp("alpha.lua", "return { v = 2 }\n")

        -- (a) 循环引用（来自配表源码）
        write_tmp("beta.lua", "local t = {}; t.self = t; return t\n")
        local r_cyc, err_cyc = dt.reload(tmp_dir, { "alpha", "beta" })
        assert.is_nil(r_cyc)
        assert.is_truthy(err_cyc and err_cyc:find("循环引用", 1, true))
        assert.are.equal(2, loadtable_calls)
        assert.are.equal(0, publish_calls)
        assert.are.equal(1, store.alpha.v)

        -- (b) 嵌套深度 32 超限
        write_tmp("beta.lua", "return { ok = true }\n")
        local r_depth, err_depth = dt.reload(tmp_dir, { "alpha", "beta" }, {
            validators = {
                beta = function()
                    return make_nested(32)
                end,
            },
        })
        assert.is_nil(r_depth)
        assert.is_truthy(err_depth and err_depth:find("嵌套深度超限", 1, true))
        assert.are.equal(2, loadtable_calls)
        assert.are.equal(0, publish_calls)

        -- (c) 函数值
        write_tmp("beta.lua", "return { fn = function() return 1 end }\n")
        local r_fn, err_fn = dt.reload(tmp_dir, { "alpha", "beta" })
        assert.is_nil(r_fn)
        assert.is_truthy(err_fn and err_fn:find("function", 1, true))
        assert.are.equal(2, loadtable_calls)
        assert.are.equal(0, publish_calls)

        -- (d) thread 与 userdata（由 datacheck 返回）
        write_tmp("beta.lua", "return { ok = true }\n")
        local r_th, err_th = dt.reload(tmp_dir, { "alpha", "beta" }, {
            validators = {
                beta = function()
                    return { co = coroutine.create(function() end) }
                end,
            },
        })
        assert.is_nil(r_th)
        assert.is_truthy(err_th and err_th:find("thread", 1, true))
        assert.are.equal(2, loadtable_calls)

        local r_ud, err_ud = dt.reload(tmp_dir, { "alpha", "beta" }, {
            validators = {
                beta = function()
                    return { handle = io.stdout }
                end,
            },
        })
        assert.is_nil(r_ud)
        assert.is_truthy(err_ud and err_ud:find("userdata", 1, true))
        assert.are.equal(2, loadtable_calls)

        -- (e) NaN 键（经 __pairs 产出）
        local r_nan, err_nan = dt.reload(tmp_dir, { "alpha", "beta" }, {
            validators = {
                beta = function()
                    return setmetatable({}, {
                        __pairs = function()
                            local done = false
                            return function()
                                if done then
                                    return nil
                                end
                                done = true
                                return 0 / 0, "bad"
                            end
                        end,
                    })
                end,
            },
        })
        assert.is_nil(r_nan)
        assert.is_truthy(err_nan and err_nan:find("NaN", 1, true))
        assert.are.equal(2, loadtable_calls)
        assert.are.equal(0, publish_calls)

        -- 3. load_dir 遇第二张表不安全时，第一张合法表同样不得发布
        local calls_before = loadtable_calls
        write_tmp("beta.lua", "return { bad = function() end }\n")
        assert.error_matches(function()
            dt.load_dir(tmp_dir)
        end, "function")
        assert.are.equal(calls_before, loadtable_calls)

        dt.reset()
    end)

    it("game.datatable.get() 按需自动订阅热更频道：并发等待首个订阅完成、异常唤醒、load_dir 缺表报真实原因、detach 后不重订", function()
        local tmp_dir = string.format("/tmp/skynet_game_dt_lazy_%d_%d", os.time(), math.random(100000, 999999))
        assert(os.execute("mkdir -p " .. tmp_dir))
        finally(function()
            os.execute("rm -rf " .. tmp_dir)
        end)
        local function write_tmp(name, content)
            local f = assert(io.open(tmp_dir .. "/" .. name, "wb"))
            f:write(content)
            f:close()
        end

        local store = {}
        local dc_data = {}
        local channels = {}
        local subscribe_calls = 0
        local pause_subscribe = false
        local fail_subscribe = false
        local sub_co = nil
        local waited_cos = {}
        local woken_cos = {}

        local fake_skynet = {
            wait = function(co)
                waited_cos[#waited_cos + 1] = co
                coroutine.yield("wait_attach")
            end,
            wakeup = function(co)
                woken_cos[#woken_cos + 1] = co
            end,
        }

        local deps = {
            skynet = fake_skynet,
            sharetable = {
                loadtable = function(name, data)
                    store[name] = table.deep_copy(data)
                end,
                query = function(name)
                    return store[name] and table.deep_copy(store[name]) or nil
                end,
            },
            datacenter = {
                set = function(g, k, v)
                    dc_data[g .. "." .. k] = v
                end,
                get = function(g, k)
                    return dc_data[g .. "." .. k]
                end,
            },
            multicast = {
                new = function(opts)
                    local ch_id = (opts and opts.channel) or 301
                    channels[ch_id] = channels[ch_id] or {}
                    local handle = {
                        channel = ch_id,
                        dispatch = opts and opts.dispatch,
                    }
                    function handle:subscribe()
                        subscribe_calls = subscribe_calls + 1
                        if pause_subscribe then
                            sub_co = coroutine.running()
                            coroutine.yield("subscribe_yield")
                        end
                        if fail_subscribe then
                            error("subscribe boom", 0)
                        end
                        channels[ch_id][handle] = true
                    end

                    function handle:unsubscribe()
                        channels[ch_id][handle] = nil
                    end

                    function handle:publish(msg)
                        for sub in pairs(channels[ch_id]) do
                            if sub.dispatch then
                                sub.dispatch(sub, 0, msg)
                            end
                        end
                    end

                    return handle
                end,
            },
        }

        local scope = Scope.new({
            log = { failure = function() end },
            ["game.datatable"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local dt = require("game.datatable")
        dt.set_deps(deps)

        -- 1. load_dir 校验阶段跨表查不存在的表（此时频道未发布）：报真实“配表不存在”，不报“频道未初始化”
        write_tmp("alpha.lua", "return { v = 1 }\n")
        assert.error_matches(function()
            dt.load_dir(tmp_dir, {
                validators = {
                    alpha = function(_data, get_table)
                        get_table("nonexistent_table")
                    end,
                },
            })
        end, "配表不存在或尚未加载: nonexistent_table")
        assert.are.equal(0, subscribe_calls)

        -- 2. 正常 load_dir 发布频道后，不显式调用 attach()，并发两个协程调用 get()：
        --    第二个协程必须等待第一个协程 subscribe 完成再查表，且只订阅一次；后续热更自动生效
        assert.are.same({ "alpha" }, dt.load_dir(tmp_dir))
        pause_subscribe = true
        local got_a, got_b
        local co_a = coroutine.create(function()
            got_a = dt.get("alpha")
        end)
        local co_b = coroutine.create(function()
            got_b = dt.get("alpha")
        end)

        local ok_a1, y_a1 = coroutine.resume(co_a)
        assert.is_true(ok_a1)
        assert.are.equal("subscribe_yield", y_a1)
        assert.are.equal(1, subscribe_calls)

        -- 协程 B 在 A 订阅未完成时进入 get()，必须挂起等待而不是绕过订阅先查表
        local ok_b1, y_b1 = coroutine.resume(co_b)
        assert.is_true(ok_b1)
        assert.are.equal("wait_attach", y_b1)
        assert.is_nil(got_b)
        assert.are.equal(1, #waited_cos)
        assert.are.equal(co_b, waited_cos[1])

        -- 恢复协程 A 完成订阅 -> 自动唤醒协程 B -> B 恢复后复用已订阅状态查表
        local ok_a2 = coroutine.resume(assert(sub_co))
        assert.is_true(ok_a2)
        assert.are.equal(1, #woken_cos)
        assert.are.equal(co_b, woken_cos[1])
        assert.are.equal(1, got_a.v)

        local ok_b2 = coroutine.resume(co_b)
        assert.is_true(ok_b2)
        assert.are.equal(1, got_b.v)
        assert.are.equal(1, subscribe_calls)

        -- 验证自动订阅后热重载生效
        write_tmp("alpha.lua", "return { v = 2 }\n")
        assert.are.same({ "alpha" }, dt.reload(tmp_dir, { "alpha" }))
        assert.are.equal(2, dt.get("alpha").v)

        -- 3. detach() 后再次调用 get() 不重新订阅，也不写入缓存
        dt.detach()
        assert.is_nil(dt._state.channel)
        assert.are.equal(2, dt.get("alpha").v)
        assert.are.equal(1, subscribe_calls)
        assert.is_nil(dt._state.channel)
        assert.is_nil(dt._state.cache.alpha)

        -- 4. 首个订阅抛错时，<close> 守卫必须清理 attaching 并唤醒所有等待者，不造成永久挂起
        dt.reset()
        dt.set_deps(deps)
        dc_data["game.datatable_channel"] = 301
        waited_cos = {}
        woken_cos = {}
        pause_subscribe = true
        fail_subscribe = true

        local err_c
        local co_c = coroutine.create(function()
            local ok, err = pcall(dt.get, "alpha")
            if not ok then
                err_c = err
            end
        end)
        local got_d
        local co_d = coroutine.create(function()
            got_d = dt.get("alpha")
        end)

        assert.are.equal("subscribe_yield", select(2, coroutine.resume(co_c)))
        assert.are.equal("wait_attach", select(2, coroutine.resume(co_d)))
        assert.is_true(coroutine.resume(assert(sub_co)))
        assert.is_truthy(tostring(err_c):find("subscribe boom", 1, true))
        assert.is_false(dt._state.attaching)
        assert.are.equal(1, #woken_cos)
        assert.are.equal(co_d, woken_cos[1])

        -- 修复故障后唤醒的协程 D 可正常完成自动订阅并查表
        pause_subscribe = false
        fail_subscribe = false
        assert.is_true(coroutine.resume(co_d))
        assert.are.equal(2, got_d.v)
        assert.is_not_nil(dt._state.channel)

        dt.reset()
    end)

    it("service.admin 提供 /healthz、1s TTL 单飞 /metrics 与签名校验 POST /gm/:command", function()
        local now_mono = 10.0
        local now_unix = 1700001000
        local secret = "admin-test-secret"
        local metrics_calls = 0
        local metrics_timeout_seen = nil
        local gm_calls = {}
        local metrics_pause_co = nil
        local waited_cos = {}

        local fake_skynet = {
            now = function()
                return math.floor(now_mono * 100)
            end,
            wait = function(co)
                waited_cos[#waited_cos + 1] = co
                coroutine.yield("metrics_wait")
            end,
            wakeup = function(co)
                local ok, err = coroutine.resume(co)
                assert(ok, err)
            end,
        }
        local metrics_opts_seen = nil
        local fake_rpc = {
            call_timeout = function(target, ticks, method, arg1, arg2)
                if method == "gm_execute" then
                    assert.are.equal(1500, ticks)
                    gm_calls[#gm_calls + 1] = { target = target, method = method, command = arg1, args = arg2 }
                    if arg1 == "missing" then
                        return base_error.succ, { ok = false, error = "unknown_command" }
                    end
                    return base_error.succ, { ok = true, echo = arg2 }
                end
                assert.are.equal(".main", target)
                assert.are.equal("metrics", method)
                metrics_timeout_seen = ticks
                metrics_opts_seen = arg1
                metrics_calls = metrics_calls + 1
                if metrics_calls == 1 then
                    metrics_pause_co = coroutine.running()
                    coroutine.yield("rpc_wait")
                end
                local reg = Metrics:new({ service = ".main" })
                reg:set("skynet_service_up", { service = ".agent_1" }, 1)
                return base_error.succ, reg:export()
            end,
            call = function(target, method, command, args)
                gm_calls[#gm_calls + 1] = { target = target, method = method, command = command, args = args }
                if command == "missing" then
                    return base_error.succ, { ok = false, error = "unknown_command" }
                end
                return base_error.succ, { ok = true, echo = args }
            end,
        }

        local started_opts = nil
        local closed = false
        local FakeHttpServer = {}
        FakeHttpServer.__index = FakeHttpServer
        function FakeHttpServer:new(opts)
            started_opts = opts
            return setmetatable({ opts = opts }, FakeHttpServer)
        end

        function FakeHttpServer:start()
            return 1, self.opts.host, self.opts.port
        end

        function FakeHttpServer:close()
            closed = true
        end

        local scope = Scope.new({
            log = { info = function() end, warn = function() end, failure = function() end },
            ["helper.http_server"] = false,
            ["admin"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Admin = require("admin")
        local svc = Admin:new()
        svc:init({
            gm_service = ".login",
            deps = {
                skynet = fake_skynet,
                rpc = fake_rpc,
                http_server_class = FakeHttpServer,
                now_fn = function()
                    return now_mono
                end,
                sign_now_fn = function()
                    return now_unix
                end,
                cfg = {
                    node = { name = "game" },
                    admin = {
                        host = "127.0.0.1",
                        port = 19202,
                        secret = secret,
                        metrics_cache_sec = 1,
                        metrics_timeout_ticks = 500,
                        signature_window_sec = 60,
                    },
                },
            },
        })
        assert.is_not_nil(started_opts)
        local router = assert(svc.router)

        ---@param method string
        ---@param path string
        ---@param headers table<string, string>?
        ---@param body string?
        ---@param params table<string, string>?
        ---@return helper.HttpRequest
        local function make_req(method, path, headers, body, params)
            return {
                method = method,
                raw_url = path,
                path = path,
                raw_query = "",
                query = {},
                headers = headers or {},
                body = body or "",
                params = params or {},
            }
        end

        -- 1. GET /healthz
        local hz_fn = assert(router:match("GET", "/healthz"))
        local hz_res = hz_fn(make_req("GET", "/healthz"))
        assert.are.equal(200, hz_res.status)
        assert.are.same({ ok = true, node = "game" }, cjson.decode(hz_res.body))

        -- 2. GET /metrics 并发单飞 + 500 ticks 外层超时 + 1s TTL 缓存
        local m_fn = assert(router:match("GET", "/metrics"))
        local m_res1, m_res2
        local co1 = coroutine.create(function()
            m_res1 = m_fn(make_req("GET", "/metrics"))
        end)
        local co2 = coroutine.create(function()
            m_res2 = m_fn(make_req("GET", "/metrics"))
        end)
        local ok1, y1 = coroutine.resume(co1)
        assert.is_true(ok1)
        assert.are.equal("rpc_wait", y1)

        local ok2, y2 = coroutine.resume(co2)
        assert.is_true(ok2)
        assert.are.equal("metrics_wait", y2)

        assert.is_true(coroutine.resume(assert(metrics_pause_co)))
        assert.are.equal(1, metrics_calls)
        assert.are.equal(500, metrics_timeout_seen)
        assert.are.same({ timeout_ticks = 500 }, metrics_opts_seen)
        assert.are.equal(200, m_res1.status)
        assert.are.equal(200, m_res2.status)
        assert.are.equal(m_res1.body, m_res2.body)
        assert.is_truthy(m_res1.body:find("skynet_service_up", 1, true))

        -- TTL 内命中缓存不再触发 RPC
        now_mono = 10.5
        local m_res3 = m_fn(make_req("GET", "/metrics"))
        assert.are.equal(200, m_res3.status)
        assert.are.equal(1, metrics_calls)

        -- TTL 过期后重新拉取
        now_mono = 11.2
        local m_res4 = m_fn(make_req("GET", "/metrics"))
        assert.are.equal(200, m_res4.status)
        assert.are.equal(2, metrics_calls)

        -- 3. POST /gm/:command 验签、JSON 校验与转发
        local gm_fn, gm_params = router:match("POST", "/gm/ping")
        local checked_gm_fn = assert(gm_fn)
        local checked_gm_params = assert(gm_params)
        assert.are.same({ command = "ping" }, checked_gm_params)

        -- 未签名 -> 401
        local unauth = checked_gm_fn(make_req("POST", "/gm/ping", {}, "{}", checked_gm_params))
        assert.are.equal(401, unauth.status)

        -- 签名合法但 JSON 非法 -> 400
        local bad_json_body = "{not-json"
        local bad_json_headers = SignedRequest.sign("POST", "/gm/ping", "", bad_json_body, secret, now_unix, "n-bad-json")
        local bad_json_res = checked_gm_fn(
            make_req("POST", "/gm/ping", bad_json_headers, bad_json_body, checked_gm_params)
        )
        assert.are.equal(400, bad_json_res.status)

        -- 合法签名与 JSON -> 200 并转发到 .login:gm_execute
        local ok_body = '{"val":42}'
        local ok_headers = SignedRequest.sign("POST", "/gm/ping", "", ok_body, secret, now_unix, "n-ok")
        local ok_res = checked_gm_fn(make_req("POST", "/gm/ping", ok_headers, ok_body, checked_gm_params))
        assert.are.equal(200, ok_res.status)
        assert.are.same({ ok = true, echo = { val = 42 } }, cjson.decode(ok_res.body))
        assert.are.equal(1, #gm_calls)
        assert.are.equal(".login", gm_calls[1].target)
        assert.are.equal("ping", gm_calls[1].command)

        -- 未知命令 -> 404
        local _, miss_params = router:match("POST", "/gm/missing")
        local miss_headers = SignedRequest.sign("POST", "/gm/missing", "", "", secret, now_unix, "n-miss")
        local miss_res = checked_gm_fn(make_req("POST", "/gm/missing", miss_headers, "", assert(miss_params)))
        assert.are.equal(404, miss_res.status)

        -- 4. 未配置 gm_service 时不注册 /gm/:command（如 gate 节点）
        local gate_admin = Admin:new()
        gate_admin:init({
            deps = {
                skynet = fake_skynet,
                rpc = fake_rpc,
                http_server_class = FakeHttpServer,
                cfg = {
                    node = { name = "gate" },
                    admin = { host = "127.0.0.1", port = 19201 },
                },
            },
        })
        local no_gm, _, status_404 = gate_admin.router:match("POST", "/gm/ping")
        assert.is_nil(no_gm)
        assert.are.equal(404, status_404)

        assert.is_true(svc:close())
        assert.is_true(closed)
    end)

    it("service.admin 完整覆盖 GM 全状态码路径（401/400/403/404/409/500/502/504/200）与 /metrics 失败恢复", function()
        local now_mono = 20.0
        local now_unix = 1700002000
        local secret = "admin-status-secret"
        local metrics_mode = "timeout"
        local metrics_calls = 0
        local metrics_pause_co = nil

        local fake_skynet = {
            now = function()
                return math.floor(now_mono * 100)
            end,
            wait = function()
                coroutine.yield("metrics_wait")
            end,
            wakeup = function(co)
                local ok, err = coroutine.resume(co)
                assert(ok, err)
            end,
        }
        local fake_rpc = {
            call_timeout = function(_target, ticks, method, command, args)
                if method == "gm_execute" then
                    assert.are.equal(1500, ticks)
                    if command == "ok_envelope" then
                        return base_error.succ, { ok = true, result = { online = 2, args = args } }
                    end
                    if command == "ok_plain" then
                        return base_error.succ, { online = 3 }
                    end
                    if command == "bad_args" then
                        return base_error.succ, { ok = false, code = 400, error = "missing content" }
                    end
                    if command == "forbidden" then
                        return base_error.succ, { ok = false, code = 403, error = "forbidden in prod" }
                    end
                    if command == "not_found_code" then
                        return base_error.succ, { ok = false, code = 404, error = "command not registered" }
                    end
                    if command == "not_found_status" then
                        return base_error.succ, { ok = false, status = 404, error = "explicit 404" }
                    end
                    if command == "not_online" then
                        return base_error.succ, { ok = false, code = 1005, error = "player not online" }
                    end
                    if command == "internal_err" then
                        return base_error.succ, { ok = false, code = 500, error = "db failure" }
                    end
                    if command == "rpc_fail" then
                        return base_error.call_fail
                    end
                    if command == "rpc_timeout" then
                        return base_error.timeout
                    end
                    return base_error.succ, { ok = false, error = "unknown_command" }
                end
                assert.are.equal(500, ticks)
                assert.are.equal("metrics", method)
                assert.are.same({ timeout_ticks = 500 }, command)
                metrics_calls = metrics_calls + 1
                if metrics_mode == "timeout" then
                    metrics_pause_co = coroutine.running()
                    coroutine.yield("rpc_wait")
                    return base_error.timeout
                end
                local reg = Metrics:new({ service = ".main" })
                reg:define("skynet_service_up", "gauge", "Service up")
                reg:set("skynet_service_up", { service = ".login" }, 1)
                return base_error.succ, reg:export()
            end,
            call = function()
                error("unexpected call without timeout")
            end,
        }

        local FakeHttpServer = {}
        FakeHttpServer.__index = FakeHttpServer
        function FakeHttpServer:new(opts)
            return setmetatable({ opts = opts }, FakeHttpServer)
        end

        function FakeHttpServer:start()
            return 1, self.opts.host, self.opts.port
        end

        function FakeHttpServer:close() end

        local scope = Scope.new({
            log = { info = function() end, warn = function() end, failure = function() end },
            ["helper.http_server"] = false,
            ["admin"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local Admin = require("admin")
        local svc = Admin:new()
        svc:init({
            gm_service = ".login",
            deps = {
                skynet = fake_skynet,
                rpc = fake_rpc,
                http_server_class = FakeHttpServer,
                now_fn = function()
                    return now_mono
                end,
                sign_now_fn = function()
                    return now_unix
                end,
                cfg = {
                    node = { name = "game" },
                    admin = {
                        host = "127.0.0.1",
                        port = 19202,
                        secret = secret,
                        metrics_cache_sec = 1,
                        metrics_timeout_ticks = 500,
                        signature_window_sec = 60,
                    },
                },
            },
        })
        local router = assert(svc.router)

        local function call_gm(command, opts)
            opts = opts or {}
            local method = opts.method or "POST"
            local path = opts.path or ("/gm/" .. command)
            local body = opts.body or ""
            local headers = opts.headers
            if headers == nil then
                headers = SignedRequest.sign(
                    opts.sign_method or method,
                    opts.sign_path or path,
                    opts.sign_query or "",
                    opts.sign_body or body,
                    opts.sign_secret or secret,
                    opts.ts or now_unix,
                    opts.nonce or ("nonce-" .. command .. "-" .. tostring(math.random(100000, 999999)))
                )
            end
            local fn, params = router:match("POST", path)
            return assert(fn)({
                method = method,
                raw_url = path,
                path = path,
                raw_query = "",
                query = {},
                headers = headers,
                body = body,
                params = assert(params),
            })
        end

        -- 1. 401 全路径：缺签名、错签名、过期时间戳、路径篡改、方法篡改、重放 Nonce、缺 secret
        assert.are.equal(401, call_gm("ok_envelope", { headers = {} }).status)
        assert.are.equal(401, call_gm("ok_envelope", { sign_secret = "wrong-secret" }).status)
        assert.are.equal(401, call_gm("ok_envelope", { ts = now_unix - 120 }).status)
        assert.are.equal(401, call_gm("kick_all", { sign_path = "/gm/online" }).status)
        assert.are.equal(401, call_gm("ok_envelope", { sign_method = "GET" }).status)

        local replay_headers = SignedRequest.sign("POST", "/gm/ok_envelope", "", "{}", secret, now_unix, "fixed-nonce")
        assert.are.equal(200, call_gm("ok_envelope", { body = "{}", headers = replay_headers }).status)
        local replay_res = call_gm("ok_envelope", { body = "{}", headers = replay_headers })
        assert.are.equal(401, replay_res.status)
        assert.are.equal("replay_nonce", cjson.decode(replay_res.body).error)

        local no_secret_svc = Admin:new()
        no_secret_svc:init({
            gm_service = ".login",
            deps = {
                skynet = fake_skynet,
                rpc = fake_rpc,
                http_server_class = FakeHttpServer,
                sign_now_fn = function()
                    return now_unix
                end,
                cfg = {
                    node = { name = "game" },
                    admin = { host = "127.0.0.1", port = 19203, secret = nil },
                },
            },
        })
        local ns_fn, ns_params = no_secret_svc.router:match("POST", "/gm/online")
        local ns_headers = SignedRequest.sign("POST", "/gm/online", "", "", "any", now_unix, "ns-1")
        local ns_res = assert(ns_fn)({
            method = "POST",
            raw_url = "/gm/online",
            path = "/gm/online",
            raw_query = "",
            query = {},
            headers = ns_headers,
            body = "",
            params = assert(ns_params),
        })
        assert.are.equal(401, ns_res.status)
        assert.are.equal("missing_secret", cjson.decode(ns_res.body).error)

        -- 2. 400 非法 JSON 与非对象 JSON（数组/标量）及 GM BAD_REQUEST
        assert.are.equal(400, call_gm("ok_envelope", { body = "{bad" }).status)
        assert.are.equal(400, call_gm("ok_envelope", { body = "[1,2,3]" }).status)
        assert.are.equal(400, call_gm("ok_envelope", { body = '"hello"' }).status)
        local res_400 = call_gm("bad_args", { body = "{}" })
        assert.are.equal(400, res_400.status)
        assert.are.same({ ok = false, code = 400, error = "missing content" }, cjson.decode(res_400.body))

        -- 3. 403 / 404 / 409 / 500 / 502 / 504
        local res_403 = call_gm("forbidden")
        assert.are.equal(403, res_403.status)
        assert.are.equal(403, cjson.decode(res_403.body).code)

        assert.are.equal(404, call_gm("not_found_code").status)
        assert.are.equal(404, call_gm("not_found_status").status)
        assert.are.equal(404, call_gm("unregistered_cmd").status)

        local res_409 = call_gm("not_online")
        assert.are.equal(409, res_409.status)
        assert.are.same({ ok = false, code = 1005, error = "player not online" }, cjson.decode(res_409.body))

        assert.are.equal(500, call_gm("internal_err").status)
        assert.are.equal(502, call_gm("rpc_fail").status)
        assert.are.equal(504, call_gm("rpc_timeout").status)

        -- 4. 200（保留已有 ok=true 封装，非封装结果自动包一层 { ok = true, result = ... }）
        local res_env = call_gm("ok_envelope", { body = '{"k":1}' })
        assert.are.equal(200, res_env.status)
        assert.are.same({ ok = true, result = { online = 2, args = { k = 1 } } }, cjson.decode(res_env.body))

        local res_plain = call_gm("ok_plain")
        assert.are.equal(200, res_plain.status)
        assert.are.same({ ok = true, result = { online = 3 } }, cjson.decode(res_plain.body))

        -- 5. GET /metrics 单飞超时双方都收到 503，不缓存失败并在恢复后返回合法 Prometheus 文本
        local m_fn = assert(router:match("GET", "/metrics"))
        local r1, r2
        local co1 = coroutine.create(function()
            r1 = m_fn({ method = "GET", path = "/metrics", headers = {}, body = "", params = {} })
        end)
        local co2 = coroutine.create(function()
            r2 = m_fn({ method = "GET", path = "/metrics", headers = {}, body = "", params = {} })
        end)
        assert.are.equal("rpc_wait", select(2, coroutine.resume(co1)))
        assert.are.equal("metrics_wait", select(2, coroutine.resume(co2)))
        assert.is_true(coroutine.resume(assert(metrics_pause_co)))
        assert.are.equal(1, metrics_calls)
        assert.are.equal(503, r1.status)
        assert.are.equal(503, r2.status)
        assert.are.equal("metrics_timeout", cjson.decode(r1.body).error)

        metrics_mode = "ok"
        local r3 = m_fn({ method = "GET", path = "/metrics", headers = {}, body = "", params = {} })
        assert.are.equal(2, metrics_calls)
        assert.are.equal(200, r3.status)
        assert.are.equal("text/plain; version=0.0.4; charset=utf-8", r3.headers["Content-Type"])
        assert.is_truthy(r3.body:find("# TYPE skynet_service_up gauge", 1, true))
        assert.is_truthy(r3.body:find('skynet_service_up{service=".login"} 1', 1, true))
    end)
end)
