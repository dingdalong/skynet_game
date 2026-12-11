local base_error = require("base_error")
local auth = require("game.auth")
local SignedRequest = require("game.signed_request")
local GameId = require("game.id")
local Scope = require("testkit.modules")

describe("game.auth, game.signed_request & game.id", function()
    it("game.auth 支持 hmac/dev/自定义 verifier 并默认 fail-closed", function()
        local now = 1700000000
        local now_fn = function()
            return now
        end
        local secret = "test-hmac-secret"

        local token = auth.sign_hmac("alice_1", now + 60, secret)
        local ok, account = auth.verify(token, { mode = "hmac", secret = secret }, now_fn)
        assert.is_true(ok)
        assert.are.equal("alice_1", account)

        -- 大小写签名兼容
        local upper_token = token:gsub("(:[0-9a-f]+)$", function(s)
            return s:upper()
        end)
        local ok_u, acc_u = auth.verify(upper_token, { mode = "hmac", secret = secret }, now_fn)
        assert.is_true(ok_u)
        assert.are.equal("alice_1", acc_u)

        -- token_ttl_sec 上限生效（含 30 秒跨机时钟偏移容差，拒绝超过 TTL + 30s 的票据），且不受 game.clock 偏移影响
        local clock = require("game.clock")
        clock.set_offset(86400, "dev")
        finally(function()
            clock.set_offset(0, "dev")
        end)
        local real_now = os.time()
        local live_tok = auth.sign_hmac("wall_user", real_now + 60, secret)
        local ok_wall, acc_wall = auth.verify(live_tok, { mode = "hmac", secret = secret, token_ttl_sec = 300 })
        assert.is_true(ok_wall)
        assert.are.equal("wall_user", acc_wall)

        local skew_ok_tok = auth.sign_hmac("alice_1", now + 330, secret)
        local ok_skew, acc_skew = auth.verify(skew_ok_tok, { mode = "hmac", secret = secret, token_ttl_sec = 300 },
            now_fn)
        assert.is_true(ok_skew)
        assert.are.equal("alice_1", acc_skew)

        local skew_over_tok = auth.sign_hmac("alice_1", now + 331, secret)
        local ok_over, err_over = auth.verify(skew_over_tok, { mode = "hmac", secret = secret, token_ttl_sec = 300 },
            now_fn)
        assert.is_false(ok_over)
        assert.are.equal("token_ttl_exceeded", err_over)

        local long_tok = auth.sign_hmac("alice_1", now + 86400, secret)
        local ok_ttl, err_ttl = auth.verify(long_tok, { mode = "hmac", secret = secret, token_ttl_sec = 300 }, now_fn)
        assert.is_false(ok_ttl)
        assert.are.equal("token_ttl_exceeded", err_ttl)

        -- 拒绝 NUL / 控制字符 / 非法 UTF-8（阻断 BSON 正则与子类型注入）
        local ok_dev_nul = auth.verify("\0\x0b.*\0\0", { mode = "dev" })
        assert.is_false(ok_dev_nul)
        local ok_dev_utf8 = auth.verify("\xff\xfe", { mode = "dev" })
        assert.is_false(ok_dev_utf8)
        assert.has_error(function()
            auth.sign_hmac("\0bad", now + 60, secret)
        end)
        local ok_throw, err_throw = auth.verify("any", {
            mode = "hmac",
            verifier = function()
                error("boom")
            end,
        })
        assert.is_false(ok_throw)
        assert.are.equal("verifier_error", err_throw)

        -- 过期票据、错误签名、错误密钥、缺失密钥均拒绝
        local ok_exp, err_exp = auth.verify(token, { mode = "hmac", secret = secret }, function()
            return now + 61
        end)
        assert.is_false(ok_exp)
        assert.are.equal("token_expired", err_exp)

        local ok_bad, err_bad = auth.verify(token, { mode = "hmac", secret = "wrong-secret" }, now_fn)
        assert.is_false(ok_bad)
        assert.are.equal("invalid_signature", err_bad)

        local ok_nosec, err_nosec = auth.verify(token, { mode = "hmac", secret = "" }, now_fn)
        assert.is_false(ok_nosec)
        assert.are.equal("missing_auth_secret", err_nosec)

        -- 格式错误
        local ok_fmt, err_fmt = auth.verify("alice:123:short", { mode = "hmac", secret = secret }, now_fn)
        assert.is_false(ok_fmt)
        assert.are.equal("invalid_token_format", err_fmt)

        -- sign_hmac 拒绝含冒号账号
        assert.has_error(function()
            auth.sign_hmac("bad:acc", now + 60, secret)
        end)

        -- dev 模式
        local ok_dev, acc_dev = auth.verify("  dev_user  ", { mode = "dev" })
        assert.is_true(ok_dev)
        assert.are.equal("dev_user", acc_dev)

        local ok_dev_bad = auth.verify("bad:user", { mode = "dev" })
        assert.is_false(ok_dev_bad)

        -- 自定义 verifier 函数与模块名
        local ok_v, acc_v = auth.verify("tok-99", {
            mode = "hmac",
            verifier = function(raw_tok)
                return true, "ext_" .. raw_tok
            end,
        })
        assert.is_true(ok_v)
        assert.are.equal("ext_tok-99", acc_v)

        local scope = Scope.new({
            ["test_custom_verifier"] = {
                verify = function(raw_tok)
                    return raw_tok == "good", raw_tok == "good" and "mod_user" or "denied"
                end,
            },
        })
        finally(function()
            scope:restore()
        end)
        local ok_m, acc_m = auth.verify("good", { mode = "hmac", verifier = "test_custom_verifier" })
        assert.is_true(ok_m)
        assert.are.equal("mod_user", acc_m)
    end)

    it("game.signed_request 校验规范签名、时间窗、fail-closed 与有界 Nonce 防重放", function()
        local now = 1700000100
        local secret = "admin-hmac-key"
        local verifier = SignedRequest({
            secret = secret,
            window_sec = 60,
            max_nonces = 2,
            now_fn = function()
                return now
            end,
        })

        local body = '{"amount":10}'
        local headers = SignedRequest.sign("POST", "/gm/reward", "dry=1", body, secret, now, "nonce-1")

        -- 坏签名不会提前污染 nonce 缓存
        local bad_req = {
            method = "POST",
            path = "/gm/reward",
            raw_query = "dry=1",
            body = '{"amount":999}',
            headers = headers,
        }
        local ok_tamper, err_tamper = verifier:verify(bad_req)
        assert.is_false(ok_tamper)
        assert.are.equal("invalid_signature", err_tamper)
        assert.are.equal(0, verifier.nonce_count)

        -- 合法请求通过并写入 nonce 缓存
        local good_req = {
            method = "POST",
            path = "/gm/reward",
            raw_query = "dry=1",
            body = body,
            headers = headers,
        }
        local ok_good, err_good = verifier:verify(good_req)
        assert.is_true(ok_good)
        assert.is_nil(err_good)
        assert.are.equal(1, verifier.nonce_count)

        -- 相同 nonce 重放立即拒绝
        local ok_replay, err_replay = verifier:verify(good_req)
        assert.is_false(ok_replay)
        assert.are.equal("replay_nonce", err_replay)

        -- 时间窗外拒绝
        local old_headers = SignedRequest.sign("POST", "/gm/reward", "", body, secret, now - 61, "nonce-old")
        local ok_old, err_old = verifier:verify({
            method = "POST",
            path = "/gm/reward",
            raw_query = "",
            body = body,
            headers = old_headers,
        })
        assert.is_false(ok_old)
        assert.are.equal("timestamp_out_of_window", err_old)

        -- 有界缓存 max_nonces = 2，插入 nonce-2 与 nonce-3 后淘汰最旧的 nonce-1
        local h2 = SignedRequest.sign("POST", "/gm/reward", "", "", secret, now, "nonce-2")
        local h3 = SignedRequest.sign("POST", "/gm/reward", "", "", secret, now, "nonce-3")
        assert.is_true(verifier:verify({ method = "POST", path = "/gm/reward", headers = h2, body = "" }))
        assert.is_true(verifier:verify({ method = "POST", path = "/gm/reward", headers = h3, body = "" }))
        assert.are.equal(2, verifier.nonce_count)
        assert.is_nil(verifier.nonces["nonce-1"])

        -- 缺失密钥 fail-closed
        local no_secret = SignedRequest:new({ secret = nil })
        local ok_ns, err_ns = no_secret:verify(good_req)
        assert.is_false(ok_ns)
        assert.are.equal("missing_secret", err_ns)
    end)

    it("game.signed_request 最小堆按 expire_at 淘汰，乱序时间戳不会队头阻塞导致合法 Nonce 被提前淘汰重放", function()
        local now = 1700000100
        local secret = "admin-hmac-key"
        local verifier = SignedRequest({
            secret = secret,
            window_sec = 60,
            max_nonces = 2,
            now_fn = function()
                return now
            end,
        })

        local function make_req(ts, nonce)
            return {
                method = "POST",
                path = "/gm/reward",
                raw_query = "",
                body = "",
                headers = SignedRequest.sign("POST", "/gm/reward", "", "", secret, ts, nonce),
            }
        end

        -- 1. 先插入未来偏移时间戳请求 A（expire_at = now + 110），再插入过去偏移时间戳请求 B（expire_at = now + 10）
        local req_a = make_req(now + 50, "nonce-future-a")
        local req_b = make_req(now - 50, "nonce-past-b")
        assert.is_true(verifier:verify(req_a))
        assert.is_true(verifier:verify(req_b))
        assert.are.equal(2, verifier.nonce_count)

        -- 2. 时间推进 11 秒：B 已过期（expire_at = 1700000110 < 1700000111），A 仍在有效窗内（expire_at = 1700000210）
        now = now + 11
        local req_c = make_req(now, "nonce-c")
        assert.is_true(verifier:verify(req_c))
        assert.are.equal(2, verifier.nonce_count)
        assert.is_nil(verifier.nonces["nonce-past-b"])
        assert.is_not_nil(verifier.nonces["nonce-future-a"])
        assert.is_not_nil(verifier.nonces["nonce-c"])

        -- 3. 合法未过期的 A 未被提前淘汰，重放 A 必须被拒绝
        local ok_replay_a, err_replay_a = verifier:verify(req_a)
        assert.is_false(ok_replay_a)
        assert.are.equal("replay_nonce", err_replay_a)

        -- 4. 缓存满且均未过期时，再插入 D 必须优先淘汰最早过期的 C（expire_at = now + 60），继续保留更晚过期的 A
        local req_d = make_req(now + 5, "nonce-d")
        assert.is_true(verifier:verify(req_d))
        assert.are.equal(2, verifier.nonce_count)
        assert.is_nil(verifier.nonces["nonce-c"])
        assert.is_not_nil(verifier.nonces["nonce-future-a"])
        assert.is_not_nil(verifier.nonces["nonce-d"])
        local ok_replay_a2, err_replay_a2 = verifier:verify(req_a)
        assert.is_false(ok_replay_a2)
        assert.are.equal("replay_nonce", err_replay_a2)

        -- 5. 大量乱序插入与过期复用下，堆容量严格有界（ts=now+30, window=60 -> expire_at=now+90，故每轮推进 100s）
        for i = 1, 20 do
            now = now + 100
            assert.is_true(verifier:verify(make_req(now + 30, "reuse-a")))
            assert.is_true(verifier:verify(make_req(now - 30, "reuse-b-" .. i)))
        end
        assert.is_true(#verifier.nonce_heap <= verifier.max_nonces * 2)
        assert.are.equal(verifier.nonce_count, #verifier.nonce_heap)
    end)

    it("game.id 按号段从 100001 分配字符串 ID，并发补段遵循二次检查只请求一次数据库", function()
        local counters = {}
        local db_calls = 0
        local paused_co = nil

        -- 模拟单协程串行队列（允许第一次调用挂起，验证第二个协程排队与二次检查）
        local function make_queue()
            local busy = false
            local waiters = {}
            return function(fn, ...)
                local co = coroutine.running()
                if busy then
                    waiters[#waiters + 1] = co
                    coroutine.yield("queue_wait")
                end
                busy = true
                local res = table.pack(pcall(fn, ...))
                busy = false
                local next_co = table.remove(waiters, 1)
                if next_co then
                    local ok_r, err_r = coroutine.resume(next_co)
                    assert(ok_r, err_r)
                end
                if not res[1] then
                    error(res[2], 0)
                end
                return table.unpack(res, 2, res.n)
            end
        end

        local fake_rpc = {
            call_no_timeout = function(_addr, cmd, col, opts)
                assert.are.equal("find_and_modify", cmd)
                assert.are.equal("counters", col)
                db_calls = db_calls + 1
                if db_calls == 1 then
                    paused_co = coroutine.running()
                    coroutine.yield("db_wait")
                end
                local seq = opts.query._id
                local inc = opts.update["$inc"].next_id
                counters[seq] = (counters[seq] or 0) + inc
                return base_error.succ, { _id = seq, next_id = counters[seq] }
            end,
        }

        local id_gen = GameId({
            segment_size = 3,
            start_id = 100001,
            rpc = fake_rpc,
            queue_factory = make_queue,
        })

        local got1, got2
        local co1 = coroutine.create(function()
            got1 = id_gen:next_id()
        end)
        local co2 = coroutine.create(function()
            got2 = id_gen:next_id()
        end)

        -- co1 发起第一次补段并挂起在 DB；co2 并发进入队列等待
        local ok1, yield1 = coroutine.resume(co1)
        assert.is_true(ok1)
        assert.are.equal("db_wait", yield1)

        local ok2, yield2 = coroutine.resume(co2)
        assert.is_true(ok2)
        assert.are.equal("queue_wait", yield2)

        -- 恢复 co1 的 DB 响应：co1 拿到 100001，唤醒 co2 后二次检查命中内存号段直接拿 100002，总 DB 调用仅 1 次
        local ok3 = coroutine.resume(assert(paused_co))
        assert.is_true(ok3)
        assert.are.equal("100001", got1)
        assert.are.equal("100002", got2)
        assert.are.equal(1, db_calls)

        -- 第 3 次走快路径，第 4 次触发第二次号段填充
        assert.are.equal("100003", id_gen:next_id())
        assert.are.equal(1, db_calls)
        assert.are.equal("100004", id_gen:next_id())
        assert.are.equal(2, db_calls)

        -- 独立序列互不干扰
        assert.are.equal("100001", id_gen:next_id("guild_id"))
        assert.are.equal(3, db_calls)

        -- 多节点首次建 counters 碰撞（call_fail）时自动重试一次成功
        local fail_once = true
        local retry_gen = GameId({
            segment_size = 2,
            start_id = 100001,
            rpc = {
                call_no_timeout = function(_addr, _cmd, _col, opts)
                    if fail_once then
                        fail_once = false
                        return base_error.call_fail
                    end
                    return base_error.succ, { _id = opts.query._id, next_id = 2 }
                end,
            },
            queue_factory = make_queue,
        })
        assert.are.equal("100001", retry_gen:next_id("race_seq"))
    end)
end)
