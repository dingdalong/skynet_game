local base_error = require("base_error")
local Scope = require("testkit.modules")

---构造支持 lock / unlock / get / pttl / eval 的内存假 Redis，用于精确测试启动锁全部边界。
local function make_fake_redis()
    local kv = {} -- key -> { val = string, expire_at = integer }
    local now_ms = 100000
    local next_rpc_err = nil
    local rpc_calls = {}

    local function prune(key)
        local entry = kv[key]
        if entry and entry.expire_at <= now_ms then
            kv[key] = nil
            return nil
        end
        return entry
    end

    local rpc = {
        call_timeout = function(addr, _timeout, cmd, ...)
            rpc_calls[#rpc_calls + 1] = { addr = addr, cmd = cmd, args = table.pack(...) }
            if next_rpc_err ~= nil then
                local err = next_rpc_err
                next_rpc_err = nil
                return err, nil
            end
            if cmd == "lock" then
                local key, token, ttl_ms = ...
                if prune(key) ~= nil then
                    return base_error.succ, false
                end
                kv[key] = { val = token, expire_at = now_ms + ttl_ms }
                return base_error.succ, true
            end
            if cmd == "unlock" then
                local key, token = ...
                local entry = prune(key)
                if entry and entry.val == token then
                    kv[key] = nil
                    return base_error.succ, true
                end
                return base_error.succ, false
            end
            if cmd == "get" then
                local key = ...
                local entry = prune(key)
                return base_error.succ, entry and entry.val or nil
            end
            if cmd == "pttl" then
                local key = ...
                local entry = prune(key)
                if not entry then
                    return base_error.succ, -2
                end
                return base_error.succ, math.max(0, entry.expire_at - now_ms)
            end
            if cmd == "eval" then
                local _script, numkeys, key, token, ttl_ms = ...
                assert.are.equal(1, numkeys)
                local entry = prune(key)
                if entry and entry.val == token then
                    entry.expire_at = now_ms + ttl_ms
                    return base_error.succ, { 1, entry.val }
                end
                if not entry then
                    kv[key] = { val = token, expire_at = now_ms + ttl_ms }
                    return base_error.succ, { 2, token }
                end
                return base_error.succ, { 0, entry.val }
            end
            error("unexpected fake redis cmd: " .. tostring(cmd))
        end,
    }

    return {
        kv = kv,
        rpc = rpc,
        rpc_calls = rpc_calls,
        now_ms = function()
            return now_ms
        end,
        advance_ms = function(delta)
            now_ms = now_ms + delta
        end,
        flush_all = function()
            for k in pairs(kv) do
                kv[k] = nil
            end
        end,
        fail_next_rpc = function(code)
            next_rpc_err = code or base_error.call_fail
        end,
    }
end

describe("service.boot_lock", function()
    it("正常抢锁、周期续期与关服仅删本实例锁，Redis 重启丢键自动抢回，异主占锁发严重告警且不误删他人锁", function()
        local redis = make_fake_redis()
        local warns = {}
        local failures = {}
        local alerts = {}
        local scheduled = {}

        local scope = Scope.new({
            skynet = {
                now = function()
                    return math.floor(redis.now_ms() / 10)
                end,
                sleep = function(ticks)
                    redis.advance_ms(ticks * 10)
                end,
            },
            log = {
                info = function() end,
                warn = function(tag, action, fmt, ...)
                    warns[#warns + 1] = {
                        tag = tag,
                        action = action,
                        msg = string.format(fmt, ...),
                    }
                end,
                failure = function(tag, action, err)
                    failures[#failures + 1] = { tag = tag, action = action, err = tostring(err) }
                end,
            },
            ["helper.timer"] = {
                new = function()
                    return {
                        closed = false,
                        every = function(_self, sec, owner, method)
                            scheduled[#scheduled + 1] = { sec = sec, owner = owner, method = method }
                            return #scheduled
                        end,
                        close = function(self)
                            self.closed = true
                        end,
                    }
                end,
            },
            ["game.alert"] = {
                emit = function(tag, action, msg, extra)
                    alerts[#alerts + 1] = { tag = tag, action = action, msg = msg, extra = extra }
                end,
            },
            ["network.rpc"] = redis.rpc,
            boot_lock = false,
        })
        finally(function()
            scope:restore()
        end)

        local BootLock = require("boot_lock")
        local cfg = { server = { server_id = 1 }, node = { name = "game" } }

        -- 1. 正常启动抢锁并挂起 10 秒周期续期
        local svc = BootLock:new()
        svc:init({
            boot_id = "boot-aaa",
            ttl_ms = 30000,
            renew_interval_sec = 10,
            retry_interval_sec = 2,
            cfg = cfg,
            rpc = redis.rpc,
            now_ms_fn = redis.now_ms,
        })
        assert.is_true(svc.held)
        assert.are.equal("lock:boot:1:game", svc.lock_key)
        assert.are.equal("boot-aaa", redis.kv["lock:boot:1:game"].val)
        assert.are.equal(1, #scheduled)
        assert.are.equal(10, scheduled[1].sec)
        assert.are.equal("_renew", scheduled[1].method)

        -- 2. 正常续期刷新 TTL
        redis.advance_ms(10000)
        svc:_renew()
        assert.are.equal(redis.now_ms() + 30000, redis.kv["lock:boot:1:game"].expire_at)
        assert.are.equal(0, #alerts)

        -- 3. 模拟 Redis 重启丢键 -> 续期自动 SET PX 重新占回，绝不永久放弃续期
        redis.flush_all()
        assert.is_nil(redis.kv["lock:boot:1:game"])
        svc:_renew()
        assert.is_true(svc.held)
        assert.are.equal("boot-aaa", redis.kv["lock:boot:1:game"].val)
        assert.are.equal(1, svc.reacquired_total)
        assert.are.equal(0, #alerts)

        -- 4. 续期遇到临时 Redis RPC 故障 -> 告警不杀进程，下次恢复后可继续续期
        redis.fail_next_rpc(base_error.timeout)
        svc:_renew()
        assert.are.equal(1, svc.renew_fail_total)
        assert.are.equal(1, #alerts)
        assert.are.equal("renew_failed", alerts[1].action)

        svc:_renew()
        assert.is_true(svc.held)
        assert.are.equal("boot-aaa", redis.kv["lock:boot:1:game"].val)

        -- 5. 键被其他 boot_id 占用（双开冲突）-> 立刻发严重告警 + log.failure，但不杀进程；
        --    且关服时绝不误删他人的键！
        redis.kv["lock:boot:1:game"] = { val = "boot-foreign", expire_at = redis.now_ms() + 30000 }
        svc:_renew()
        assert.is_false(svc.held)
        assert.are.equal(1, svc.conflict_total)
        assert.are.equal(1, #failures)
        assert.are.equal("lock_conflict", failures[1].action)
        assert.are.equal(2, #alerts)
        assert.are.equal("lock_conflict", alerts[2].action)
        assert.are.equal("boot-foreign", alerts[2].extra.holder)

        assert.is_true(svc:close())
        assert.are.equal("boot-foreign", redis.kv["lock:boot:1:game"].val)

        -- 6. 正常持锁关服 -> 精确删除自己的键
        local svc2 = BootLock:new()
        redis.kv["lock:boot:1:game"] = nil
        svc2:init({
            boot_id = "boot-bbb",
            ttl_ms = 30000,
            cfg = cfg,
            rpc = redis.rpc,
            now_ms_fn = redis.now_ms,
        })
        assert.are.equal("boot-bbb", redis.kv["lock:boot:1:game"].val)
        assert.is_true(svc2:close())
        assert.is_nil(redis.kv["lock:boot:1:game"])
    end)

    it("启动抢锁被占用时每 2 秒重试并记录持锁者与剩余 TTL，超前释放可成功、等满一个 TTL 失败退出", function()
        local redis = make_fake_redis()
        local warns = {}
        local sleeps = {}

        local scope = Scope.new({
            skynet = {
                now = function()
                    return math.floor(redis.now_ms() / 10)
                end,
                sleep = function(ticks)
                    sleeps[#sleeps + 1] = ticks
                    redis.advance_ms(ticks * 10)
                end,
            },
            log = {
                info = function() end,
                warn = function(tag, action, fmt, ...)
                    warns[#warns + 1] = {
                        tag = tag,
                        action = action,
                        msg = string.format(fmt, ...),
                    }
                end,
                failure = function() end,
            },
            ["helper.timer"] = {
                new = function()
                    return {
                        closed = false,
                        every = function()
                            return 1
                        end,
                        close = function(self)
                            self.closed = true
                        end,
                    }
                end,
            },
            ["game.alert"] = { emit = function() end },
            ["network.rpc"] = redis.rpc,
            boot_lock = false,
        })
        finally(function()
            scope:restore()
        end)

        local BootLock = require("boot_lock")
        local cfg = { server = { server_id = 2 }, node = { name = "game" } }

        -- 1. 旧进程占锁且永不释放（持续续期模拟）-> 每 2s 重试一次，打印一次 holder + remaining_ms，等满 max_wait_ms 抛错退出
        redis.kv["lock:boot:2:game"] = { val = "boot-old-alive", expire_at = redis.now_ms() + 60000 }
        local svc_fail = BootLock:new()
        assert.error_matches(function()
            svc_fail:init({
                boot_id = "boot-dup",
                ttl_ms = 6000,
                retry_interval_sec = 2,
                max_wait_ms = 6000,
                cfg = cfg,
                rpc = redis.rpc,
                now_ms_fn = redis.now_ms,
                sleep_fn = function(ticks)
                    sleeps[#sleeps + 1] = ticks
                    redis.advance_ms(ticks * 10)
                end,
            })
        end, "boot%-old%-alive")
        assert.are.equal(3, #sleeps) -- 2s, 2s, 2s -> 6s 满超时
        assert.are.equal(1, #warns)  -- 同一 holder 只打一次等待日志，避免刷屏
        assert.matches("holder=boot%-old%-alive", warns[1].msg)
        assert.matches("remaining_ms=", warns[1].msg)
        -- init 未抢到锁时调用 close() 不应触发多余 unlock RPC，也不得动他人锁
        local calls_before_close = #redis.rpc_calls
        assert.is_true(svc_fail:close())
        assert.are.equal(calls_before_close, #redis.rpc_calls)
        assert.are.equal("boot-old-alive", redis.kv["lock:boot:2:game"].val)

        -- 2. 旧进程在 3 秒后释放（或过期）-> 新进程在第 2 次重试（4s）抢到锁，无需傻等满整个 TTL
        sleeps = {}
        warns = {}
        redis.kv["lock:boot:2:game"] = { val = "boot-dying", expire_at = redis.now_ms() + 3000 }
        local svc_ok = BootLock:new()
        svc_ok:init({
            boot_id = "boot-new",
            ttl_ms = 30000,
            retry_interval_sec = 2,
            max_wait_ms = 30000,
            cfg = cfg,
            rpc = redis.rpc,
            now_ms_fn = redis.now_ms,
            sleep_fn = function(ticks)
                sleeps[#sleeps + 1] = ticks
                redis.advance_ms(ticks * 10)
            end,
        })
        assert.is_true(svc_ok.held)
        assert.are.equal(2, #sleeps) -- 0s 失败 -> 睡 2s -> 2s 失败 -> 睡 2s -> 4s 锁已过期抢到
        assert.are.equal("boot-new", redis.kv["lock:boot:2:game"].val)
        assert.is_true(svc_ok:close())
    end)
end)
