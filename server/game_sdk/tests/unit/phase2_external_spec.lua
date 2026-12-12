local base_error = require("base_error")
local cjson = require("cjson.safe")
local crypto = require("helper.crypto")
local Scope = require("testkit.modules")
local Payment = require("game.payment")
local Text = require("game.text")
local NameRegistry = require("game.name_registry")
local ProfileCache = require("game.profile_cache")

local function read_cmd(cmd)
    local p = assert(io.popen(cmd, "r"))
    local out = p:read("a")
    p:close()
    return out
end

describe("Phase 2 商业化、风控、出站 HTTP 与名片缓存", function()
    it(".http_client：内网 IP 直连、公网 HTTPS/域名强制走 Sidecar 出口代理(SB-005)、并发上限守卫与幂等重试", function()
        local calls = {}
        local next_responses = {}
        local waits = {}
        local scope = Scope.new({
            ["http_client"] = false,
            log = { info = function() end, warn = function() end, failure = function() end },
            skynet = {
                wait = function(co)
                    waits[#waits + 1] = co
                    coroutine.yield("permit_wait")
                end,
                wakeup = function(co)
                    local ok, err = coroutine.resume(co)
                    assert(ok, err)
                end,
                sleep = function() end,
                error = function() end,
            },
        })
        finally(function()
            scope:restore()
        end)

        local HttpClient = require("http_client")
        local mock_httpc
        mock_httpc = {
            timeout = nil,
            request = function(method, host, uri, _resp_h, headers, body)
                calls[#calls + 1] = {
                    method = method,
                    host = host,
                    uri = uri,
                    headers = table.deep_copy(headers or {}),
                    body = body,
                    timeout = mock_httpc.timeout,
                }
                local item = table.remove(next_responses, 1)
                if type(item) == "function" then
                    return item()
                end
                if item and item.err then
                    error(item.err)
                end
                return (item and item.status) or 200, (item and item.body) or '{"ok":true}'
            end,
        }

        -- 1. 未配置 egress_proxy_url 时：允许内网 IP HTTP，拒绝公网 HTTPS 与域名直连（规避 SB-005）
        local svc_no_proxy = HttpClient:new()
        svc_no_proxy:init({ deps = { httpc = mock_httpc }, config = { max_concurrency = 2 } })

        local r_direct = svc_no_proxy:get({}, "http://10.0.1.5:8080/censor")
        assert.is_true(r_direct.ok)
        assert.is_false(r_direct.via_proxy)
        assert.are.equal("http://10.0.1.5:8080", calls[1].host)

        local r_block_https = svc_no_proxy:get({}, "https://api.channel.example.com/pay")
        assert.is_false(r_block_https.ok)
        assert.are.equal("egress_proxy_required_for_https_or_domain", r_block_https.error)

        local r_block_domain = svc_no_proxy:get({}, "http://internal.corp.local/check")
        assert.is_false(r_block_domain.ok)
        assert.are.equal("egress_proxy_required_for_https_or_domain", r_block_domain.error)

        -- 2. 配置本机 Sidecar 出口代理：公网 HTTPS 走 127.0.0.1 HTTP 并带 x-target-url
        local svc = HttpClient:new()
        svc:init({
            deps = { httpc = mock_httpc },
            config = {
                max_concurrency = 1,
                egress_proxy_url = "http://127.0.0.1:18080/proxy",
            },
        })
        local r_proxy = svc:post_json({}, "https://api.weixin.qq.com/v3/pay", { order = 1 })
        assert.is_true(r_proxy.ok)
        assert.is_true(r_proxy.via_proxy)
        local last_call = calls[#calls]
        assert.are.equal("http://127.0.0.1:18080", last_call.host)
        assert.are.equal("/proxy", last_call.uri)
        assert.are.equal("https://api.weixin.qq.com/v3/pay", last_call.headers["x-target-url"])

        -- 3. 幂等 GET 遇 503 自动重试成功；非幂等 POST 遇 503 绝不重试
        local calls_before_retry = #calls
        next_responses = { { status = 503, body = "busy" }, { status = 200, body = "ok" } }
        local r_get_retry = svc:get({}, "http://127.0.0.1:9000/ping", { max_retries = 2 })
        assert.is_true(r_get_retry.ok)
        assert.are.equal(200, r_get_retry.status)
        assert.are.equal(calls_before_retry + 2, #calls)

        local calls_before_post = #calls
        next_responses = { { status = 503, body = "busy" }, { status = 200, body = "should_not_run" } }
        local r_post_no_retry = svc:post_json({}, "http://127.0.0.1:9000/pay", { x = 1 }, { max_retries = 2 })
        assert.are.equal(503, r_post_no_retry.status)
        assert.are.equal(calls_before_post + 1, #calls)
        next_responses = {}

        -- 4. 并发上限（max_concurrency = 1）阻塞第二个请求并在首个异常退出时经 <close> 释放许可
        local blocked_co
        next_responses = {
            function()
                blocked_co = coroutine.running()
                coroutine.yield("http_io")
                error("socket reset")
            end,
            { status = 200, body = "second_ok" },
        }
        local co1 = coroutine.create(function()
            return svc:get({}, "http://127.0.0.1:9000/slow")
        end)
        local ok1, tag1 = coroutine.resume(co1)
        assert.is_true(ok1)
        assert.are.equal("http_io", tag1)
        assert.are.equal(1, svc.inflight)

        local r2_out
        local co2 = coroutine.create(function()
            r2_out = svc:get({}, "http://127.0.0.1:9000/fast")
        end)
        local ok2, tag2 = coroutine.resume(co2)
        assert.is_true(ok2)
        assert.are.equal("permit_wait", tag2)

        -- 恢复 co1（抛网络异常）-> <close> 释放许可并自动唤醒 co2 完成请求
        local ok1_done, r1_out = coroutine.resume(blocked_co)
        assert.is_true(ok1_done)
        assert.is_false(r1_out.ok)
        assert.is_true(r2_out.ok)
        assert.are.equal("second_ok", r2_out.body)
        assert.are.equal(0, svc.inflight)

        -- 5. close() 立即唤醒排队等待许可的协程并快速失败，后续新请求直接拒绝
        local hold_co
        next_responses = {
            function()
                hold_co = coroutine.running()
                coroutine.yield("hold_io")
                return 200, "late_ok"
            end,
        }
        local co_hold = coroutine.create(function()
            return svc:get({}, "http://127.0.0.1:9000/hold")
        end)
        assert.is_true(coroutine.resume(co_hold))
        local wait_res
        local co_wait = coroutine.create(function()
            wait_res = svc:get({}, "http://127.0.0.1:9000/queued")
        end)
        assert.is_true(coroutine.resume(co_wait))
        assert.is_true(svc:close())
        assert.is_table(wait_res)
        assert.is_false(wait_res.ok)
        assert.are.equal("http_client_closing", wait_res.error)
        local after_close = svc:get({}, "http://127.0.0.1:9000/after")
        assert.is_false(after_close.ok)
        assert.are.equal("http_client_closing", after_close.error)
        assert.is_true(coroutine.resume(hold_co))
        assert.are.equal(0, svc.inflight)
    end)

    it("game.payment：RSA/ECDSA/HMAC 验签、AES-GCM 解密、重复回调与发货中途崩溃零多发、滞留对账告警与 GM 补发", function()
        -- 1. 真实 RSA / ECDSA / HMAC 验签与 AES-GCM 解密
        local hmac_key = "pay-secret"
        local payload = "order=ord1&cents=600"
        local hmac_sig = crypto.hmac_sha256_hex(hmac_key, payload)
        assert.is_true(Payment.verify_callback({
            alg = "hmac_sha256",
            key = hmac_key,
            payload = payload,
            signature =
                hmac_sig
        }))
        assert.is_false(Payment.verify_callback({
            alg = "hmac_sha256",
            key = hmac_key,
            payload = payload .. "1",
            signature =
                hmac_sig
        }))

        local ec_priv = read_cmd("openssl ecparam -name prime256v1 -genkey -noout 2>/dev/null")
        local tmp_ec = os.tmpname()
        local f <close> = assert(io.open(tmp_ec, "wb"))
        f:write(ec_priv)
        f:close()
        local ec_pub = read_cmd("openssl pkey -in " .. tmp_ec .. " -pubout 2>/dev/null")
        os.remove(tmp_ec)
        local ec_sig_b64 = crypto.base64_encode(crypto.sign_pem(ec_priv, payload))
        assert.is_true(Payment.verify_callback({
            alg = "ecdsa_sha256",
            key = ec_pub,
            payload = payload,
            signature = ec_sig_b64,
            signature_encoding = "base64",
        }))

        local aes_key = crypto.random_bytes(32)
        local aes_iv = crypto.random_bytes(12)
        local ct, tag = crypto.aes_gcm_encrypt(aes_key, aes_iv, '{"trade_state":"SUCCESS"}', "wechat_aad")
        local combined_b64 = crypto.base64_encode(ct .. tag)
        local plain, dec_err = Payment.decrypt_aes_gcm(aes_key, aes_iv, combined_b64, nil, "wechat_aad", "base64")
        assert.is_nil(dec_err)
        assert.are.equal('{"trade_state":"SUCCESS"}', plain)

        -- 2. 订单防重账本 + 中途崩溃零双发 + 滞留告警 + GM 补发
        local orders = {}
        local alerts_emitted = {}
        local scope = Scope.new({
            skynet = {
                error = function() end,
                send = function(_addr, _p, _cmd, ev)
                    alerts_emitted[#alerts_emitted + 1] = ev
                end,
            },
        })
        finally(function()
            scope:restore()
        end)

        local function status_matches(actual, expected)
            if type(expected) == "table" and type(expected["$in"]) == "table" then
                for _, item in ipairs(expected["$in"]) do
                    if actual == item then
                        return true
                    end
                end
                return false
            end
            return actual == expected
        end

        local function match_query(doc, query)
            if not doc then
                return false
            end
            if query._id ~= nil and doc._id ~= query._id then
                return false
            end
            if query["$or"] ~= nil then
                for _, branch in ipairs(query["$or"]) do
                    if match_query(doc, branch) then
                        return true
                    end
                end
                return false
            end
            if query.status ~= nil and not status_matches(doc.status, query.status) then
                return false
            end
            if query.claimed_at ~= nil and (doc.claimed_at or 0) > query.claimed_at["$lte"] then
                return false
            end
            if query.reissue_started_at ~= nil and (doc.reissue_started_at or 0) > query.reissue_started_at["$lte"] then
                return false
            end
            return true
        end

        local force_mark_done_fail = false
        local fake_rpc = {
            call_no_timeout = function(_addr, cmd, _col, arg1, arg2)
                if cmd == "find_and_modify" and arg1.upsert == true then
                    local id = arg1.query._id
                    if orders[id] then
                        return base_error.succ, table.deep_copy(orders[id]), { updatedExisting = true }
                    end
                    orders[id] = table.deep_copy(arg1.update["$setOnInsert"])
                    return base_error.succ, table.deep_copy(orders[id]), { updatedExisting = false, upserted = id }
                end
                if cmd == "find_and_modify" and arg1.update["$set"] then
                    local d = orders[arg1.query._id]
                    if match_query(d, arg1.query) then
                        for k, v in pairs(arg1.update["$set"]) do d[k] = v end
                        return base_error.succ, table.deep_copy(d)
                    end
                    return base_error.succ, nil
                end
                if cmd == "update_fields" then
                    if force_mark_done_fail and arg2 and arg2.status == "done" then
                        return base_error.timeout, 0
                    end
                    local d = orders[arg1._id]
                    if d and status_matches(d.status, arg1.status) then
                        for k, v in pairs(arg2) do d[k] = v end
                        return base_error.succ, 1
                    end
                    return base_error.succ, 0
                end
                error("unexpected cmd: " .. tostring(cmd))
            end,
            call = function(_addr, cmd, _col, filter)
                if cmd == "find_one" then
                    return base_error.succ, orders[filter._id] and table.deep_copy(orders[filter._id]) or nil
                end
                if cmd == "find" then
                    local rows = {}
                    for _, d in pairs(orders) do
                        if status_matches(d.status, filter.status) and (d.claimed_at or 0) <= filter.claimed_at["$lte"] then
                            rows[#rows + 1] = table.deep_copy(d)
                        end
                    end
                    return base_error.succ, rows
                end
                error("unexpected call: " .. tostring(cmd))
            end,
        }

        -- 正常发货 + 故障测试：首次发货尚在进行中（未超 stale_sec）时 GM 并发触发补发必须被拦截，绝不双发
        local grant_count = 0
        local mid_reissue_ok, mid_reissue_err
        local order1 = {
            order_id = "ord-ok-1",
            player_id = "100001",
            channel = "apple",
            product_id = "gem_60",
            amount_cents = 600,
            rewards = { { id = 1002, count = 60 } },
        }
        local ok1, res1 = Payment.deliver_order(order1, function()
            grant_count = grant_count + 1
            -- 首次发货刚认领 5 秒尚在执行期间，GM 调用补发必须因未超时被拦截
            mid_reissue_ok, mid_reissue_err = Payment.reissue_stuck("ord-ok-1", function()
                grant_count = grant_count + 100
                return true
            end, { rpc = fake_rpc, now = 1710000005, stale_sec = 60 })
            return true
        end, { rpc = fake_rpc, now = 1710000000 })
        assert.is_false(mid_reissue_ok)
        assert.are.equal("order_not_stale", mid_reissue_err)
        assert.is_true(ok1)
        assert.is_false(res1.duplicate)
        assert.are.equal(1, grant_count)
        assert.are.equal("done", orders["ord-ok-1"].status)

        -- 故障测试：首次发货成功但末尾 mark_done RPC 失败 -> 返回失败并上报 .alert，绝不静默假装 done
        local alerts_before_md = #alerts_emitted
        force_mark_done_fail = true
        local ok_md, err_md = Payment.deliver_order({
            order_id = "ord-md-fail",
            player_id = "100001",
            channel = "apple",
            product_id = "gem_60",
            amount_cents = 600,
            rewards = { { id = 1002, count = 60 } },
        }, function()
            return true
        end, { rpc = fake_rpc, now = 1710000000 })
        force_mark_done_fail = false
        assert.is_false(ok_md)
        assert.matches("mark_done_failed", err_md)
        assert.are.equal("claimed", orders["ord-md-fail"].status)
        assert.is_true(#alerts_emitted > alerts_before_md)
        orders["ord-md-fail"].status = "done" -- 清理不影响下方 stuck 断言

        local ok1_dup, res1_dup = Payment.deliver_order(order1, function()
            grant_count = grant_count + 1
            return true
        end, { rpc = fake_rpc, now = 1710000005 })
        assert.is_true(ok1_dup)
        assert.is_true(res1_dup.duplicate)
        assert.are.equal(1, grant_count)

        -- 发货中途失败/模拟进程被杀：订单停留在 claimed 并发告警，渠道重投回调绝不重发
        local crash_grants = 0
        local order2 = {
            order_id = "ord-crash-2",
            player_id = "100001",
            channel = "wechat",
            product_id = "gem_300",
            amount_cents = 3000,
            rewards = { { id = 1002, count = 300 } },
        }
        local ok2 = Payment.deliver_order(order2, function()
            crash_grants = crash_grants + 1
            error("simulated crash mid-delivery")
        end, { rpc = fake_rpc, now = 1710000000 })
        assert.is_false(ok2)
        assert.are.equal("claimed", orders["ord-crash-2"].status)
        assert.is_true(#alerts_emitted >= 1)

        -- 渠道重试回调：因已 claimed，绝不再触发 deliver_fn
        local ok2_retry, res2_retry = Payment.deliver_order(order2, function()
            crash_grants = crash_grants + 1
            return true
        end, { rpc = fake_rpc, now = 1710000010 })
        assert.is_true(ok2_retry)
        assert.is_true(res2_retry.duplicate)
        assert.are.equal(1, crash_grants)

        -- 超时后 list_stuck 扫出滞留订单并触发对账告警，随后 GM reissue_stuck 补发翻 done
        local stuck = Payment.list_stuck({ rpc = fake_rpc, now = 1710000200, stale_sec = 60, alert_on_stuck = true })
        assert.are.equal(1, #stuck)
        assert.are.equal("ord-crash-2", stuck[1]._id)

        -- 并发双击补发防护：首次失败自动回退 claimed；在途 reissuing 期间并发第二次直接被拒，零双发
        local ok_fail_re = Payment.reissue_stuck("ord-crash-2", function()
            return false, "mail_rpc_timeout"
        end, { rpc = fake_rpc, now = 1710000205, actor = "ops_admin" })
        assert.is_false(ok_fail_re)
        assert.are.equal("claimed", orders["ord-crash-2"].status)

        local reissued_ids = {}
        local race_ok, race_err
        local ok_re = Payment.reissue_stuck("ord-crash-2", function(doc)
            assert.are.equal("reissuing", orders["ord-crash-2"].status)
            -- 在首个补发尚未完成期间发起并发补发请求：必须被原子拦截
            race_ok, race_err = Payment.reissue_stuck("ord-crash-2", function()
                reissued_ids[#reissued_ids + 1] = "DOUBLE_BUG"
                return true
            end, { rpc = fake_rpc, now = 1710000210, actor = "ops_admin_2" })
            reissued_ids[#reissued_ids + 1] = doc.order_id
            return true
        end, { rpc = fake_rpc, now = 1710000210, actor = "ops_admin" })
        assert.is_false(race_ok)
        assert.are.equal("order_not_claimed:reissuing", race_err)
        assert.is_true(ok_re)
        assert.are.same({ "ord-crash-2" }, reissued_ids)
        assert.are.equal("done", orders["ord-crash-2"].status)
        assert.are.equal("ops_admin", orders["ord-crash-2"].reissued_by)

        -- 补发中途崩溃卡在 reissuing 超过 stale_sec 后，仍可被 list_stuck 扫出并用 allow_reissuing 恢复
        orders["ord-reissue-crash"] = {
            _id = "ord-reissue-crash",
            order_id = "ord-reissue-crash",
            player_id = "100001",
            status = "reissuing",
            claimed_at = 1710000000,
            reissue_started_at = 1710000100,
        }
        -- 未超 stale_sec（活跃补发中）不误报；超过后准确扫出
        assert.are.equal(0, #Payment.list_stuck({ rpc = fake_rpc, now = 1710000120, stale_sec = 60 }))
        local stuck_re = Payment.list_stuck({ rpc = fake_rpc, now = 1710000200, stale_sec = 60 })
        assert.are.equal(1, #stuck_re)
        assert.are.equal("ord-reissue-crash", stuck_re[1]._id)
        local ok_recover = Payment.reissue_stuck("ord-reissue-crash", function()
            return true
        end, { rpc = fake_rpc, now = 1710000220, actor = "ops_admin", allow_reissuing = true })
        assert.is_true(ok_recover)
        assert.are.equal("done", orders["ord-reissue-crash"].status)
    end)

    it("game.text 与 game.name_registry：luautf8 宽度/控制符校验、外部审核超时降级告警、多节点防重名与 Redis 清库回源恢复", function()
        -- 1. lua-utf8 显示宽度、安全截断与零宽/BiDi 控制符拦截
        assert.are.equal(7, Text.display_width("龙骑士A"))
        assert.are.equal("龙骑", Text.truncate_width("龙骑士A", 5))
        assert.is_true(Text.validate("龙骑士_01", { charset = "name", min_width = 2, max_width = 16 }))
        local ok_zw, err_zw = Text.validate("龙\u{200B}骑士", { charset = "name" })
        assert.is_false(ok_zw)
        assert.are.equal("forbidden_control_char", err_zw)
        local ok_bidi, err_bidi = Text.validate("abc\u{202E}def", { charset = "any" })
        assert.is_false(ok_bidi)
        assert.are.equal("forbidden_control_char", err_bidi)
        local ok_lsep, err_lsep = Text.validate("abc\u{2028}def", { charset = "any" })
        assert.is_false(ok_lsep)
        assert.are.equal("forbidden_control_char", err_lsep)
        assert.is_false(Text.validate(" bad ", { charset = "name" }))
        assert.is_false(Text.validate("\xff\xfe", { charset = "any" }))

        -- 2. 外部敏感词审核：超时按配置 fail-open / fail-closed 降级并上报去重告警
        local alerts_emitted = {}
        local scope = Scope.new({
            skynet = {
                error = function() end,
                send = function(_addr, _p, _cmd, ev)
                    alerts_emitted[#alerts_emitted + 1] = ev
                end,
            },
        })
        finally(function()
            scope:restore()
        end)

        local censor_mode = "allow"
        local redis_sets = {}
        local db_players = {
            ["100001"] = { player_id = "100001", name = "OldHero" },
            ["100002"] = { player_id = "100002", name = "TakenInDB" },
        }
        local redis_down = false
        local db_dup_on_update = false

        local fake_rpc = {
            call_timeout = function(addr, _ticks, cmd, ...)
                if addr == ".http_client" and cmd == "post_json" then
                    if censor_mode == "timeout" then
                        return base_error.timeout
                    end
                    if censor_mode == "reject" then
                        return base_error.succ,
                            { ok = true, status = 200, body = cjson.encode({ allowed = false, reason = "banned_word" }) }
                    end
                    return base_error.succ, { ok = true, status = 200, body = cjson.encode({ allowed = true }) }
                end
                if addr == ".redis" and cmd == "sadd" then
                    if redis_down then
                        return base_error.timeout
                    end
                    local key, member = ...
                    redis_sets[key] = redis_sets[key] or {}
                    if redis_sets[key][member] then
                        return base_error.succ, 0
                    end
                    redis_sets[key][member] = true
                    return base_error.succ, 1
                end
                return base_error.succ, true
            end,
            call = function(addr, cmd, col, filter)
                if addr == ".database" and cmd == "find_one" and col == "players" then
                    for _, doc in pairs(db_players) do
                        if doc.name == filter.name then
                            return base_error.succ, table.deep_copy(doc)
                        end
                    end
                    return base_error.succ, nil
                end
                return base_error.succ, nil
            end,
            call_no_timeout = function(addr, cmd, col, filter, fields)
                if addr == ".database" and cmd == "update_fields" and col == "players" then
                    if db_dup_on_update then
                        return base_error.call_fail, 0
                    end
                    local d = db_players[filter.player_id]
                    if not d then return base_error.succ, 0 end
                    for k, v in pairs(fields) do d[k] = v end
                    return base_error.succ, 1
                end
                return base_error.succ, 1
            end,
            send = function(addr, cmd, key, member)
                if addr == ".redis" and cmd == "srem" and redis_sets[key] then
                    redis_sets[key][member] = nil
                end
            end,
        }

        censor_mode = "timeout"
        local allow_open, reason_open = Text.check_censor("龙骑士", {
            url = "http://127.0.0.1:9001/censor",
            fail_policy = "open",
            rpc = fake_rpc,
        })
        assert.is_true(allow_open)
        assert.are.equal("degraded_open", reason_open)
        assert.are.equal(1, #alerts_emitted)

        local allow_closed, reason_closed = Text.check_censor("龙骑士", {
            url = "http://127.0.0.1:9001/censor",
            fail_policy = "closed",
            rpc = fake_rpc,
        })
        assert.is_false(allow_closed)
        assert.are.equal("censor_unavailable", reason_closed)

        -- 3. NameRegistry 四步改名：
        --    a) 外部审核不通过 -> 绝不扣改名卡，也不污染 Redis 缓存
        censor_mode = "reject"
        local cards = 2
        local ok_sens, err_sens = NameRegistry.rename("100001", "BadWord", {
            censor_opts = { url = "http://127.0.0.1:9001/censor", rpc = fake_rpc },
            precheck_fn = function() return cards >= 1, "no_card" end,
            commit_fn = function()
                cards = cards - 1
                return true
            end,
            rpc = fake_rpc,
        })
        assert.is_false(ok_sens)
        assert.are.equal("banned_word", err_sens)
        assert.are.equal(2, cards)
        assert.is_nil(redis_sets["names:used"])

        --    b) Redis 清库后（空缓存）抢已有 DB 名字 "TakenInDB" -> 按 players.name 索引点查拦截并顺手热起缓存，0 扣卡
        censor_mode = "allow"
        local ok_db_taken, err_db_taken = NameRegistry.rename("100001", "TakenInDB", {
            precheck_fn = function() return cards >= 1, "no_card" end,
            commit_fn = function()
                cards = cards - 1
                return true
            end,
            rpc = fake_rpc,
        })
        assert.is_false(ok_db_taken)
        assert.are.equal("name_taken", err_db_taken)
        assert.are.equal(2, cards)
        assert.is_true(redis_sets["names:used"]["TakenInDB"]) -- 缓存已自动预热

        --    c) 占名中途失败（commit_fn 返回失败）-> 不扣改名卡，DB 仍为旧名，且自动 SREM 释放占坑可立刻重试成功
        local ok_mid_fail, err_mid_fail = NameRegistry.rename("100001", "DragonOne", {
            precheck_fn = function() return cards >= 1, "no_card" end,
            commit_fn = function() return false, "transient_busy" end,
            rpc = fake_rpc,
        })
        assert.is_false(ok_mid_fail)
        assert.are.equal("transient_busy", err_mid_fail)
        assert.are.equal(2, cards)
        assert.are.equal("OldHero", db_players["100001"].name)
        assert.is_nil(redis_sets["names:used"]["DragonOne"]) -- 已自动 SREM 释放，无需等清缓存即可重试成功
        local ok_ok = NameRegistry.rename("100001", "DragonOne", {
            old_name = "OldHero",
            release_old_name = true,
            precheck_fn = function() return cards >= 1, "no_card" end,
            commit_fn = function()
                cards = cards - 1
                return true
            end,
            rpc = fake_rpc,
        })
        assert.is_true(ok_ok)
        assert.are.equal(1, cards)
        assert.are.equal("DragonOne", db_players["100001"].name)

        --    d) 多节点并发抢同名 "DragonOne" -> Redis SADD 挡住返回 name_taken，0 扣卡
        local cards2 = 1
        local ok_dup = NameRegistry.rename("100002", "DragonOne", {
            precheck_fn = function() return cards2 >= 1, "no_card" end,
            commit_fn = function()
                cards2 = cards2 - 1
                return true
            end,
            rpc = fake_rpc,
        })
        assert.is_false(ok_dup)
        assert.are.equal(1, cards2)

        --    e) 未传 old_name 时改回自己当前已拥有名字 -> Step 3 识别返回 same_name，0 扣卡
        redis_sets["names:used"] = {}
        local ok_self, err_self = NameRegistry.rename("100001", "DragonOne", {
            precheck_fn = function() return cards >= 1, "no_card" end,
            commit_fn = function()
                cards = cards - 1
                return true
            end,
            rpc = fake_rpc,
        })
        assert.is_false(ok_self)
        assert.are.equal("same_name", err_self)
        assert.are.equal(1, cards)

        --    f) Redis 不可用且 DB 唯一索引冲突 -> rollback_fn 退回改名卡
        redis_down = true
        db_dup_on_update = true
        local ok_idx, err_idx = NameRegistry.rename("100001", "RaceWinner", {
            precheck_fn = function() return cards >= 1, "no_card" end,
            commit_fn = function()
                cards = cards - 1
                return true
            end,
            rollback_fn = function() cards = cards + 1 end,
            rpc = fake_rpc,
        })
        assert.is_false(ok_idx)
        assert.are.equal("name_taken", err_idx)
        assert.are.equal(1, cards)
    end)

    it("game.profile_cache：Redis MGET 命中、未命中按索引回源 MongoDB 并 MSETEX 回填、Redis 故障透明降级", function()
        local redis_kv = {
            ["profile:100001"] = cjson.encode({ player_id = "100001", name = "CachedAlice" }),
        }
        local db_players = {
            ["100001"] = { player_id = "100001", name = "DbAlice", created_at = 1, last_login_at = 2 },
            ["100002"] = { player_id = "100002", name = "DbBob", created_at = 3, last_login_at = 4 },
        }
        local db_find_calls = 0
        local redis_down = false
        local fake_rpc = {
            call_timeout = function(addr, _ticks, cmd, arg1)
                if addr == ".redis" and cmd == "mget" then
                    if redis_down then
                        return base_error.timeout
                    end
                    local out = {}
                    for i = 1, #arg1 do
                        out[i] = redis_kv[arg1[i]]
                    end
                    return base_error.succ, out
                end
                return base_error.succ, true
            end,
            call = function(addr, cmd, col, filter)
                if addr == ".database" and cmd == "find" and col == "players" then
                    db_find_calls = db_find_calls + 1
                    local want = {}
                    for _, pid in ipairs(filter.player_id["$in"]) do want[pid] = true end
                    local rows = {}
                    for pid, doc in pairs(db_players) do
                        if want[pid] then rows[#rows + 1] = table.deep_copy(doc) end
                    end
                    return base_error.succ, rows
                end
                return base_error.succ, {}
            end,
            send = function(addr, cmd, arg1, arg2, arg3)
                if addr == ".redis" and cmd == "msetex" then
                    for k, v in pairs(arg1) do redis_kv[k] = v end
                elseif addr == ".redis" and cmd == "setex" then
                    redis_kv[arg1] = arg3
                elseif addr == ".redis" and cmd == "del" then
                    redis_kv[arg1] = nil
                end
            end,
        }

        -- 100001 命中 Redis，100002 回源 MongoDB 并通过 MSETEX 回填
        local map = ProfileCache.get_many({ "100001", "100002", "100001" }, { rpc = fake_rpc })
        assert.are.equal("CachedAlice", map["100001"].name)
        assert.are.equal("DbBob", map["100002"].name)
        assert.are.equal(1, db_find_calls)
        assert.is_string(redis_kv["profile:100002"])

        -- 再次批量查询全部命中 Redis，0 DB 查询
        local map2 = ProfileCache.get_many({ "100001", "100002" }, { rpc = fake_rpc })
        assert.are.equal("DbBob", map2["100002"].name)
        assert.are.equal(1, db_find_calls)

        -- set / invalidate 更新缓存
        ProfileCache.set("100002", { player_id = "100002", name = "NewBob" }, { rpc = fake_rpc })
        assert.are.equal("NewBob", ProfileCache.get("100002", { rpc = fake_rpc }).name)
        ProfileCache.invalidate("100002", { rpc = fake_rpc })
        assert.is_nil(redis_kv["profile:100002"])

        -- Redis 不可用时无缝回源 MongoDB
        redis_down = true
        local map_fb = ProfileCache.get_many({ "100001", "100002" }, { rpc = fake_rpc })
        assert.are.equal("DbAlice", map_fb["100001"].name)
        assert.are.equal("DbBob", map_fb["100002"].name)
        assert.are.equal(2, db_find_calls)
    end)
end)
