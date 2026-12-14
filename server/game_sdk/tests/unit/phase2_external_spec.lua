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

        -- 6. S-04：队列满快速失败（max_waiters=0 与有界溢出）、排队超时释放槽位、响应体超限不重试、URL/头校验与大小写去重
        local timers = {}
        local svc_bounded = HttpClient:new()
        svc_bounded:init({
            deps = {
                httpc = mock_httpc,
                timeout_fn = function(ticks, fn)
                    timers[#timers + 1] = { ticks = ticks, fn = fn }
                end,
            },
            config = {
                max_concurrency = 1,
                max_waiters = 1,
                queue_timeout_sec = 1.5,
                max_response_bytes = 16,
                egress_proxy_url = "http://127.0.0.1:18080/proxy",
            },
        })

        -- 6a. 拒绝 userinfo SSRF、CRLF 注入头；保留大小写 Content-Type 不重复注入，覆盖大小写 X-Target-Url
        local r_ssrf = svc_bounded:get({}, "http://127.0.0.1:80@evil.com/leak")
        assert.is_false(r_ssrf.ok)
        assert.are.equal("invalid_url", r_ssrf.error)

        local r_crlf = svc_bounded:get({}, "http://127.0.0.1:9000/ok", { headers = { ["X-Bad"] = "a\r\nX-Inject: 1" } })
        assert.is_false(r_crlf.ok)
        assert.are.equal("invalid_headers", r_crlf.error)

        local calls_before_hdr = #calls
        next_responses = { { status = 200, body = "ok" } }
        local r_hdr = svc_bounded:post_json({}, "https://api.example.com/pay", { a = 1 }, {
            headers = {
                ["Content-Type"] = "application/json; charset=utf-8",
                ["X-Target-Url"] = "https://spoof.example.com",
            },
        })
        assert.is_true(r_hdr.ok)
        local hdr_sent = calls[calls_before_hdr + 1].headers
        assert.are.equal("application/json; charset=utf-8", hdr_sent["Content-Type"])
        assert.is_nil(hdr_sent["content-type"])
        assert.is_nil(hdr_sent["X-Target-Url"])
        assert.are.equal("https://api.example.com/pay", hdr_sent["x-target-url"])

        -- 6b. 响应体超限（> 16B）立即返回 response_too_large 且幂等 GET 也不重试
        local calls_before_big = #calls
        next_responses = {
            { status = 200, body = string.rep("x", 17) },
            { status = 200, body = "should_not_retry" },
        }
        local r_big = svc_bounded:get({}, "http://127.0.0.1:9000/big", { max_retries = 2 })
        assert.is_false(r_big.ok)
        assert.are.equal("response_too_large", r_big.error)
        assert.are.equal(200, r_big.status)
        assert.are.equal(calls_before_big + 1, #calls)

        -- 6c. 并发占满 + 队列占满快速失败，排队超时立即腾出队列位
        local slow_co
        next_responses = {
            function()
                slow_co = coroutine.running()
                coroutine.yield("slow_io")
                return 200, "done"
            end,
            { status = 200, body = "after_timeout_ok" },
        }
        timers = {}
        local co_s1 = coroutine.create(function()
            return svc_bounded:get({}, "http://127.0.0.1:9000/s1")
        end)
        assert.is_true(coroutine.resume(co_s1))
        assert.are.equal(1, svc_bounded.inflight)

        local q1_res
        local co_q1 = coroutine.create(function()
            q1_res = svc_bounded:get({}, "http://127.0.0.1:9000/q1")
        end)
        local ok_q1, tag_q1 = coroutine.resume(co_q1)
        assert.is_true(ok_q1)
        assert.are.equal("permit_wait", tag_q1)
        assert.are.equal(1, svc_bounded:stats().waiters)
        assert.are.equal(1, #timers)
        assert.are.equal(150, timers[1].ticks)

        -- 队列已满（max_waiters = 1），第三个请求立即快速失败
        local r_overloaded = svc_bounded:get({}, "http://127.0.0.1:9000/q2")
        assert.is_false(r_overloaded.ok)
        assert.are.equal("http_client_overloaded", r_overloaded.error)

        -- 触发 q1 排队超时：返回 http_client_queue_timeout 且队列位立刻释放
        timers[1].fn()
        assert.is_table(q1_res)
        assert.is_false(q1_res.ok)
        assert.are.equal("http_client_queue_timeout", q1_res.error)
        assert.are.equal(0, svc_bounded:stats().waiters)

        -- 释放队列位后新请求可重新入队，并在 s1 完成后获权执行
        local q3_res
        local co_q3 = coroutine.create(function()
            q3_res = svc_bounded:get({}, "http://127.0.0.1:9000/q3")
        end)
        assert.is_true(coroutine.resume(co_q3))
        assert.are.equal(1, svc_bounded:stats().waiters)
        assert.is_true(coroutine.resume(slow_co))
        assert.is_true(q3_res.ok)
        assert.are.equal("after_timeout_ok", q3_res.body)
        assert.are.equal(0, svc_bounded.inflight)
        assert.are.equal(0, svc_bounded:stats().waiters)

        -- 6d. max_waiters = 0 时满并发直接快速失败不排队
        local svc_zero_wait = HttpClient:new()
        svc_zero_wait:init({
            deps = { httpc = mock_httpc },
            config = { max_concurrency = 1, max_waiters = 0 },
        })
        local hold_zero_co
        next_responses = {
            function()
                hold_zero_co = coroutine.running()
                coroutine.yield("zero_io")
                return 200, "ok"
            end,
        }
        local co_z1 = coroutine.create(function()
            return svc_zero_wait:get({}, "http://127.0.0.1:9000/z1")
        end)
        assert.is_true(coroutine.resume(co_z1))
        local r_z2 = svc_zero_wait:get({}, "http://127.0.0.1:9000/z2")
        assert.is_false(r_z2.ok)
        assert.are.equal("http_client_overloaded", r_z2.error)
        assert.is_true(coroutine.resume(hold_zero_co))
        assert.are.equal(0, svc_zero_wait.inflight)
    end)

    it("game.payment：两态 claimed->done、未知插入绝不发货、全字段冲突告警、nil 回调绝不误标成功与只读对账", function()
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
        local bad_plain, bad_dec_err = Payment.decrypt_aes_gcm(aes_key, aes_iv, 12345)
        assert.is_nil(bad_plain)
        assert.are.equal("invalid_ciphertext", bad_dec_err)

        -- 2. 两态状态机（claimed -> done）：无 paid 中间态，无服内补发，仅首次明确插入成功者执行发货
        assert.is_nil(Payment.reissue_stuck)
        assert.is_nil(Payment.record_paid)
        assert.is_nil(Payment.claim_for_delivery)
        local orders = {}
        local alerts_emitted = {}
        local audits_emitted = {}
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

        local fake_audit = {
            emit = function(ev, f)
                audits_emitted[#audits_emitted + 1] = { ev = ev, f = f }
            end,
        }
        local fake_alert = {
            emit = function(tag, action, msg, meta)
                alerts_emitted[#alerts_emitted + 1] = { tag = tag, action = action, msg = msg, meta = meta }
            end,
        }

        local force_mark_done_fail = false
        local force_claim_timeout = false
        local claim_upsert_calls = 0
        local fake_rpc = {
            call_no_timeout = function(_addr, cmd, _col, arg1, arg2)
                if cmd == "find_and_modify" and arg1.upsert == true then
                    claim_upsert_calls = claim_upsert_calls + 1
                    if force_claim_timeout then
                        return base_error.timeout, nil
                    end
                    local id = arg1.query._id
                    if orders[id] then
                        return base_error.succ, table.deep_copy(orders[id]), { updatedExisting = true }
                    end
                    orders[id] = table.deep_copy(arg1.update["$setOnInsert"])
                    return base_error.succ, table.deep_copy(orders[id]), { updatedExisting = false, upserted = id }
                end
                if cmd == "update_fields" then
                    if force_mark_done_fail and arg2 and arg2.status == "done" then
                        return base_error.timeout, 0
                    end
                    local d = orders[arg1._id]
                    if d and d.status == arg1.status then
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
                        if d.status == filter.status and (d.claimed_at or 0) <= filter.claimed_at["$lte"] then
                            rows[#rows + 1] = table.deep_copy(d)
                        end
                    end
                    return base_error.succ, rows
                end
                error("unexpected call: " .. tostring(cmd))
            end,
        }

        local pay_opts = { rpc = fake_rpc, now = 1710000000, audit_mod = fake_audit, alert_mod = fake_alert }

        -- 故障测试：首次原子插入 claimed 超时（结果未知）-> 绝不执行 deliver_fn，写告警返回失败
        force_claim_timeout = true
        local unk_delivered = false
        local ok_unk_claim, err_unk_claim = Payment.deliver_order({
            order_id = "ord-claim-timeout",
            player_id = "100001",
            channel = "apple",
            product_id = "gem_60",
            amount_cents = 600,
            rewards = { { id = 1002, count = 60 } },
        }, function()
            unk_delivered = true
            return true
        end, pay_opts)
        force_claim_timeout = false
        assert.is_false(ok_unk_claim)
        assert.matches("claim_order_unknown", err_unk_claim)
        assert.is_false(unk_delivered)
        assert.is_true(#alerts_emitted >= 1)

        -- 正常发货：单次原子 upsert 直接写 claimed（仅 1 次认领写库），deliver_fn 返回 true 后翻 done，extra 持久化
        local grant_count = 0
        local order1 = {
            order_id = "ord-ok-1",
            player_id = "100001",
            channel = "apple",
            product_id = "gem_60",
            amount_cents = 600,
            rewards = { { id = 1002, count = 60 } },
            extra = { gm_order_no = "GM-9001" },
        }
        local upserts_before = claim_upsert_calls
        local ok1, res1 = Payment.deliver_order(order1, function(doc)
            assert.are.equal("claimed", doc.status)
            grant_count = grant_count + 1
            return true
        end, pay_opts)
        assert.is_true(ok1)
        assert.is_false(res1.duplicate)
        assert.is_false(res1.needs_manual_review)
        assert.are.equal(upserts_before + 1, claim_upsert_calls)
        assert.are.equal(1, grant_count)
        assert.are.equal("done", orders["ord-ok-1"].status)
        assert.are.same({ gm_order_no = "GM-9001" }, orders["ord-ok-1"].extra)

        -- 重复通知幂等返回已知结果：已完成订单 needs_manual_review = false，绝不重发
        local ok1_dup, res1_dup = Payment.deliver_order(order1, function()
            grant_count = grant_count + 1
            return true
        end, pay_opts)
        assert.is_true(ok1_dup)
        assert.is_true(res1_dup.duplicate)
        assert.are.equal("done", res1_dup.status)
        assert.is_false(res1_dup.needs_manual_review)
        assert.are.equal(1, grant_count)

        -- 故障测试：同 order_id 但金额/商品/奖励冲突 -> 拒绝并写审计与告警（不抛未捕获异常）
        local alerts_before_conflict = #alerts_emitted
        local ok_conf, err_conf = Payment.deliver_order({
            order_id = "ord-ok-1",
            player_id = "100001",
            channel = "apple",
            product_id = "gem_300",
            amount_cents = 3000,
            rewards = { { id = 1002, count = 300 } },
        }, function()
            grant_count = grant_count + 10
            return true
        end, pay_opts)
        assert.is_false(ok_conf)
        assert.matches("order_conflict", err_conf)
        assert.are.equal(1, grant_count)
        assert.is_true(#alerts_emitted > alerts_before_conflict)

        -- 故障测试：deliver_fn 返回 nil, "timeout"（结果未知）绝不能被当成发货成功翻 done
        local alerts_before_nil = #alerts_emitted
        local ok_nil, err_nil = Payment.deliver_order({
            order_id = "ord-nil-ret",
            player_id = "100001",
            channel = "wechat",
            product_id = "gem_60",
            amount_cents = 600,
            rewards = { { id = 1002, count = 60 } },
        }, function()
            return nil, "downstream_timeout"
        end, pay_opts)
        assert.is_false(ok_nil)
        assert.are.equal("downstream_timeout", err_nil)
        assert.are.equal("claimed", orders["ord-nil-ret"].status)
        assert.is_true(#alerts_emitted > alerts_before_nil)

        -- 对仍停在 claimed 的订单重投通知：返回 duplicate=true, status="claimed", needs_manual_review=true（明确区分待核实，且绝不重发）
        local nil_re_called = false
        local ok_nil_dup, res_nil_dup = Payment.deliver_order({
            order_id = "ord-nil-ret",
            player_id = "100001",
            channel = "wechat",
            product_id = "gem_60",
            amount_cents = 600,
            rewards = { { id = 1002, count = 60 } },
        }, function()
            nil_re_called = true
            return true
        end, pay_opts)
        assert.is_true(ok_nil_dup)
        assert.is_true(res_nil_dup.duplicate)
        assert.are.equal("claimed", res_nil_dup.status)
        assert.is_true(res_nil_dup.needs_manual_review)
        assert.is_false(nil_re_called)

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
        end, pay_opts)
        force_mark_done_fail = false
        assert.is_false(ok_md)
        assert.matches("mark_done_failed", err_md)
        assert.are.equal("claimed", orders["ord-md-fail"].status)
        assert.is_true(#alerts_emitted > alerts_before_md)

        -- 发货中途抛错：订单停留在 claimed 并发告警，渠道重投回调绝不重发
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
        end, pay_opts)
        assert.is_false(ok2)
        assert.are.equal("claimed", orders["ord-crash-2"].status)

        local ok2_retry, res2_retry = Payment.deliver_order(order2, function()
            crash_grants = crash_grants + 1
            return true
        end, pay_opts)
        assert.is_true(ok2_retry)
        assert.is_true(res2_retry.duplicate)
        assert.are.equal("claimed", res2_retry.status)
        assert.is_true(res2_retry.needs_manual_review)
        assert.are.equal(1, crash_grants)

        -- 只读 list_stuck 扫描全部超时滞留 claimed 订单（不会漏掉旧 paid 态孤儿单）
        local stuck = Payment.list_stuck({
            rpc = fake_rpc,
            now = 1710000200,
            stale_sec = 60,
            alert_on_stuck = true,
            alert_mod = fake_alert,
        })
        assert.are.equal(3, #stuck)
    end)

    it("game.text 与 game.name_registry：luautf8 宽度校验、外部审核降级告警与无 Redis 占坑的精简唯一改名", function()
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
        local db_players = {
            ["100001"] = { player_id = "100001", name = "OldHero" },
            ["100002"] = { player_id = "100002", name = "TakenInDB" },
        }
        local find_one_calls = 0

        local fake_rpc = {
            call_timeout = function(addr, _ticks, cmd)
                if addr == ".http_client" and cmd == "post_json" then
                    if censor_mode == "timeout" then
                        return base_error.timeout
                    end
                    if censor_mode == "reject" then
                        return base_error.succ,
                            { ok = true, status = 200, body = cjson.encode({ allowed = false, reason = "banned_word" }) }
                    end
                    if censor_mode == "malformed_html" then
                        return base_error.succ, { ok = true, status = 200, body = "<html>502 Bad Gateway</html>" }
                    end
                    if censor_mode == "malformed_json" then
                        return base_error.succ, { ok = true, status = 200, body = '{"code":500,"msg":"upstream err"}' }
                    end
                    return base_error.succ, { ok = true, status = 200, body = cjson.encode({ allowed = true }) }
                end
                if addr == ".redis" then
                    error("精简改名不应调用 Redis 占名锁或 names:used: " .. tostring(cmd))
                end
                return base_error.succ, true
            end,
            call = function(addr, cmd, col, filter)
                if addr == ".database" and cmd == "find_one" and col == "players" then
                    find_one_calls = find_one_calls + 1
                    for _, doc in pairs(db_players) do
                        if doc.name == filter.name then
                            return base_error.succ, table.deep_copy(doc)
                        end
                    end
                    return base_error.succ, nil
                end
                return base_error.succ, nil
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

        -- S-06：畸形 HTTP 200（HTML/缺 allowed 字段/自定义解析返回 nil）按服务不可用归类：遵循 fail_policy 并上报 .alert
        local alerts_before_bad = #alerts_emitted
        censor_mode = "malformed_html"
        local ok_html_open, r_html_open = Text.check_censor("龙骑士", {
            url = "http://127.0.0.1:9001/censor",
            fail_policy = "open",
            rpc = fake_rpc,
        })
        assert.is_true(ok_html_open)
        assert.are.equal("degraded_open", r_html_open)
        assert.are.equal(alerts_before_bad + 1, #alerts_emitted)
        assert.are.equal("parse_error", alerts_emitted[#alerts_emitted].action)

        censor_mode = "malformed_json"
        local ok_json_closed, r_json_closed = Text.check_censor("龙骑士", {
            url = "http://127.0.0.1:9001/censor",
            fail_policy = "closed",
            rpc = fake_rpc,
        })
        assert.is_false(ok_json_closed)
        assert.are.equal("censor_unavailable", r_json_closed)
        assert.are.equal(alerts_before_bad + 2, #alerts_emitted)
        assert.are.equal("parse_error", alerts_emitted[#alerts_emitted].action)

        censor_mode = "allow"
        local ok_custom_nil, r_custom_nil = Text.check_censor("龙骑士", {
            url = "http://127.0.0.1:9001/censor",
            fail_policy = "open",
            rpc = fake_rpc,
            parse_response = function()
                return nil, "unexpected_schema"
            end,
        })
        assert.is_true(ok_custom_nil)
        assert.are.equal("degraded_open", r_custom_nil)
        assert.are.equal(alerts_before_bad + 3, #alerts_emitted)

        -- 明确的敏感词拒绝不得误报 .alert
        local alerts_before_rej = #alerts_emitted
        censor_mode = "reject"
        local ok_rej, r_rej = Text.check_censor("坏词", {
            url = "http://127.0.0.1:9001/censor",
            fail_policy = "open",
            rpc = fake_rpc,
        })
        assert.is_false(ok_rej)
        assert.are.equal("banned_word", r_rej)
        assert.are.equal(alerts_before_rej, #alerts_emitted)

        -- 3. 精简 NameRegistry：队列外格式/审核/点查 -> 队列内单次 commit_fn 提交（零 Redis 占坑、零二次回查、零自动退卡）
        local mem_name = "OldHero"
        local mem_cards = 2
        local audits = {}
        local fake_audit = {
            emit = function(ev, f)
                audits[#audits + 1] = { ev = ev, f = f }
            end,
        }
        local fake_alert = {
            emit = function(tag, action, msg, meta)
                alerts_emitted[#alerts_emitted + 1] = { tag = tag, action = action, msg = msg, meta = meta }
            end,
        }

        local function commit_ok(new_name)
            if mem_cards < 1 then
                return false, "no_card", { cost_applied = false, old_name = mem_name }
            end
            local prev = mem_name
            mem_cards = mem_cards - 1
            mem_name = new_name
            db_players["100001"].name = new_name
            return true, nil, { cost_applied = true, old_name = prev }
        end

        --    a) 外部审核不通过 -> 绝不扣改名卡，不查库不进队列
        censor_mode = "reject"
        find_one_calls = 0
        local ok_sens, err_sens = NameRegistry.rename("100001", "BadWord", {
            censor_opts = { url = "http://127.0.0.1:9001/censor", rpc = fake_rpc },
            precheck_fn = function() return mem_cards >= 1, "no_card" end,
            commit_fn = commit_ok,
            rpc = fake_rpc,
            audit_mod = fake_audit,
            alert_mod = fake_alert,
        })
        assert.is_false(ok_sens)
        assert.are.equal("banned_word", err_sens)
        assert.are.equal(0, find_one_calls)
        assert.are.equal(2, mem_cards)
        assert.are.equal("OldHero", mem_name)

        --    b) DB 已有重名 "TakenInDB" -> 唯一索引点查拦截，0 扣卡
        censor_mode = "allow"
        find_one_calls = 0
        local ok_db_taken, err_db_taken = NameRegistry.rename("100001", "TakenInDB", {
            precheck_fn = function() return mem_cards >= 1, "no_card" end,
            commit_fn = commit_ok,
            rpc = fake_rpc,
            audit_mod = fake_audit,
            alert_mod = fake_alert,
        })
        assert.is_false(ok_db_taken)
        assert.are.equal("name_taken", err_db_taken)
        assert.are.equal(1, find_one_calls)
        assert.are.equal(2, mem_cards)

        --    c) 队列内复检扣卡前拒绝（cost_applied = false）-> 不告警不写失败审计
        local alerts_before = #alerts_emitted
        local ok_pre_rej, err_pre_rej = NameRegistry.rename("100001", "DragonOne", {
            precheck_fn = function() return true end,
            commit_fn = function()
                return false, "insufficient_card", { cost_applied = false, old_name = mem_name }
            end,
            rpc = fake_rpc,
            audit_mod = fake_audit,
            alert_mod = fake_alert,
        })
        assert.is_false(ok_pre_rej)
        assert.are.equal("insufficient_card", err_pre_rej)
        assert.are.equal(alerts_before, #alerts_emitted)
        assert.are.equal(0, #audits)

        --    d) 正常改名成功 -> 仅 1 次 find_one + 队列内 commit_fn，零 Redis 调用，写 player_rename 审计
        find_one_calls = 0
        local ran_in_queue = false
        local ok_ok = NameRegistry.rename("100001", "DragonOne", {
            old_name = mem_name,
            biz_id = "rename-1",
            precheck_fn = function() return mem_cards >= 1, "no_card" end,
            run_in_queue = function(fn)
                ran_in_queue = true
                return fn()
            end,
            commit_fn = commit_ok,
            rpc = fake_rpc,
            audit_mod = fake_audit,
            alert_mod = fake_alert,
        })
        assert.is_true(ok_ok)
        assert.is_true(ran_in_queue)
        assert.are.equal(1, find_one_calls)
        assert.are.equal(1, mem_cards)
        assert.are.equal("DragonOne", mem_name)
        assert.are.equal("player_rename", audits[#audits].ev)
        assert.are.equal("OldHero", audits[#audits].f.old_name)
        assert.are.equal("DragonOne", audits[#audits].f.new_name)
        assert.is_true(audits[#audits].f.cost_applied)

        --    e) 未传 old_name 改回自己当前名字 -> 点查识别 same_name，0 扣卡
        local ok_self, err_self = NameRegistry.rename("100001", "DragonOne", {
            precheck_fn = function() return mem_cards >= 1, "no_card" end,
            commit_fn = commit_ok,
            rpc = fake_rpc,
            audit_mod = fake_audit,
            alert_mod = fake_alert,
        })
        assert.is_false(ok_self)
        assert.are.equal("same_name", err_self)
        assert.are.equal(1, mem_cards)

        --    f) 扣卡后唯一索引冲突/落盘失败 -> 零二次回查、零自动退卡，记 player_rename_failed 审计与告警供人工补卡
        find_one_calls = 0
        alerts_before = #alerts_emitted
        local ok_race, err_race = NameRegistry.rename("100001", "RaceWinner", {
            biz_id = "rename-race-1",
            precheck_fn = function() return mem_cards >= 1, "no_card" end,
            commit_fn = function()
                mem_cards = mem_cards - 1
                return false, "update_fields_e11000", { cost_applied = true, old_name = mem_name }
            end,
            rpc = fake_rpc,
            audit_mod = fake_audit,
            alert_mod = fake_alert,
        })
        assert.is_false(ok_race)
        assert.are.equal("update_fields_e11000", err_race)
        assert.are.equal(1, find_one_calls) -- 绝不额外二次回查
        assert.are.equal(0, mem_cards)      -- 绝不自动退卡
        assert.are.equal("DragonOne", mem_name)
        assert.are.equal("player_rename_failed", audits[#audits].ev)
        assert.are.equal("rename-race-1", audits[#audits].f.biz_id)
        assert.is_true(audits[#audits].f.cost_applied)
        assert.are.equal(alerts_before + 1, #alerts_emitted)

        --    g) commit_fn 返回非法 nil 或抛错 -> 按 unknown/exception_unknown 告警留痕
        alerts_before = #alerts_emitted
        local ok_nil = NameRegistry.rename("100001", "NilHero", {
            biz_id = "rename-nil-1",
            commit_fn = function()
                return nil
            end,
            rpc = fake_rpc,
            audit_mod = fake_audit,
            alert_mod = fake_alert,
        })
        assert.is_false(ok_nil)
        assert.are.equal("unknown", audits[#audits].f.outcome)
        assert.are.equal(alerts_before + 1, #alerts_emitted)
    end)

    it("game.profile_cache：分片限流、限量回填、Redis 故障告警不回写且限量降级回源、DB 失败保留部分缓存（S-12④）", function()
        local redis_kv = {
            ["profile:100001"] = cjson.encode({ player_id = "100001", name = "CachedAlice" }),
        }
        local db_players = {
            ["100001"] = { player_id = "100001", name = "DbAlice", created_at = 1, last_login_at = 2 },
            ["100002"] = { player_id = "100002", name = "DbBob", created_at = 3, last_login_at = 4 },
            ["100003"] = { player_id = "100003", name = "DbCarol", created_at = 5, last_login_at = 6 },
            ["100004"] = { player_id = "100004", name = "DbDave", created_at = 7, last_login_at = 8 },
            ["100005"] = { player_id = "100005", name = "DbEve", created_at = 9, last_login_at = 10 },
        }
        local db_find_batches = {}
        local mget_batches = {}
        local msetex_calls = {}
        local alerts = {}
        local redis_down = false
        local db_down = false
        local fake_alert = {
            emit = function(tag, action, msg, meta)
                alerts[#alerts + 1] = { tag = tag, action = action, msg = msg, meta = meta }
            end,
        }
        local fake_rpc = {
            call_timeout = function(addr, _ticks, cmd, arg1)
                if addr == ".redis" and cmd == "mget" then
                    mget_batches[#mget_batches + 1] = #arg1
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
                    local ids = filter.player_id["$in"]
                    db_find_batches[#db_find_batches + 1] = #ids
                    if db_down then
                        return base_error.timeout
                    end
                    local want = {}
                    for _, pid in ipairs(ids) do want[pid] = true end
                    local rows = {}
                    for _, pid in ipairs(ids) do
                        local doc = db_players[pid]
                        if doc and want[pid] then rows[#rows + 1] = table.deep_copy(doc) end
                    end
                    return base_error.succ, rows
                end
                return base_error.succ, {}
            end,
            send = function(addr, cmd, arg1, _arg2, arg3)
                if addr == ".redis" and cmd == "msetex" then
                    local n = 0
                    for k, v in pairs(arg1) do
                        redis_kv[k] = v
                        n = n + 1
                    end
                    msetex_calls[#msetex_calls + 1] = n
                elseif addr == ".redis" and cmd == "setex" then
                    redis_kv[arg1] = arg3
                elseif addr == ".redis" and cmd == "del" then
                    redis_kv[arg1] = nil
                end
            end,
        }
        local base_opts = { rpc = fake_rpc, alert_mod = fake_alert }

        -- 1. 100001 命中 Redis，100002 回源 MongoDB 并通过 MSETEX 回填
        local map = ProfileCache.get_many({ "100001", "100002", "100001" }, base_opts)
        assert.are.equal("CachedAlice", map["100001"].name)
        assert.are.equal("DbBob", map["100002"].name)
        assert.are.equal(1, #db_find_batches)
        assert.is_string(redis_kv["profile:100002"])
        assert.are.equal(0, #alerts)

        -- 2. 再次批量查询全部命中 Redis，0 DB 查询
        local map2 = ProfileCache.get_many({ "100001", "100002" }, base_opts)
        assert.are.equal("DbBob", map2["100002"].name)
        assert.are.equal(1, #db_find_batches)

        -- 3. set / invalidate 更新缓存
        ProfileCache.set("100002", { player_id = "100002", name = "NewBob" }, base_opts)
        assert.are.equal("NewBob", ProfileCache.get("100002", base_opts).name)
        ProfileCache.invalidate("100002", base_opts)
        assert.is_nil(redis_kv["profile:100002"])

        -- 4. S-12④：单次查询超过 max_ids 直接拒绝；冷缓存按 batch_size 分片查库且回填不超过 max_backfill
        assert.error_matches(function()
            ProfileCache.get_many({ "100001", "100002", "100003" }, {
                rpc = fake_rpc,
                alert_mod = fake_alert,
                max_ids = 2,
            })
        end, "超过上限")

        redis_kv = {}
        db_find_batches = {}
        mget_batches = {}
        msetex_calls = {}
        local map_chunked = ProfileCache.get_many({ "100001", "100002", "100003", "100004", "100005" }, {
            rpc = fake_rpc,
            alert_mod = fake_alert,
            batch_size = 2,
            max_backfill = 3,
        })
        assert.are.same({ 2, 2, 1 }, mget_batches)
        assert.are.same({ 2, 2, 1 }, db_find_batches)
        assert.are.same({ 2, 1 }, msetex_calls) -- 累计回填严格受 max_backfill=3 约束
        assert.are.equal("DbEve", map_chunked["100005"].name)

        -- 5. S-12④：Redis 故障时上报去重告警、绝不继续发后续 MGET 或 MSETEX 回写，且回源受 max_db_fallback 限量保护
        redis_down = true
        db_find_batches = {}
        mget_batches = {}
        msetex_calls = {}
        alerts = {}
        local map_fb = ProfileCache.get_many({ "100001", "100002", "100003", "100004", "100005" }, {
            rpc = fake_rpc,
            alert_mod = fake_alert,
            batch_size = 2,
            max_db_fallback = 3,
        })
        assert.are.same({ 2 }, mget_batches)       -- 首个分片失败后立即中止后续 Redis 请求
        assert.are.same({}, msetex_calls)          -- 故障 Redis 绝不盲目回写 MSETEX
        assert.are.same({ 2, 1 }, db_find_batches) -- 降级回源受 max_db_fallback=3 限量
        assert.are.equal("DbAlice", map_fb["100001"].name)
        assert.are.equal("DbCarol", map_fb["100003"].name)
        assert.is_nil(map_fb["100004"])
        assert.are.equal(2, #alerts)
        assert.are.equal("redis_mget_failed", alerts[1].action)
        assert.are.equal("redis_degraded_truncated", alerts[2].action)

        -- 6. S-12④：MongoDB 回源失败时告警并保留已命中缓存结果，不继续向故障 DB 发后续分片
        redis_down = false
        db_down = true
        redis_kv = { ["profile:100001"] = cjson.encode({ player_id = "100001", name = "CachedAlice" }) }
        db_find_batches = {}
        msetex_calls = {}
        alerts = {}
        local map_partial, db_err = ProfileCache.get_many({ "100001", "100002", "100003", "100004" }, {
            rpc = fake_rpc,
            alert_mod = fake_alert,
            batch_size = 2,
        })
        assert.are.equal("CachedAlice", map_partial["100001"].name)
        assert.is_nil(map_partial["100002"])
        assert.matches("db_find_failed", tostring(db_err))
        assert.are.same({ 2 }, db_find_batches) -- 首批失败后不继续发下一批 $in
        assert.are.same({}, msetex_calls)
        assert.are.equal(1, #alerts)
        assert.are.equal("db_find_failed", alerts[1].action)
    end)
end)
