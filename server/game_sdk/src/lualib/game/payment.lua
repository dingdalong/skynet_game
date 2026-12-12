local base_error = require("base_error")
local crypto = require("helper.crypto")
local ItemUtil = require("game.item_util")
local audit = require("game.audit")
local alert = require("game.alert")

local DEFAULT_DB_ADDR = ".database"
local DEFAULT_COLLECTION = "orders"
local DEFAULT_STALE_SEC = 60
local DEFAULT_STUCK_LIMIT = 50
local MAX_STUCK_LIMIT = 200

---@class game.PaymentVerifySpec
---@field alg "hmac_sha256"|"rsa_sha256"|"ecdsa_sha256"
---@field payload string 待验签原文
---@field signature string HMAC 为 hex；RSA/ECDSA 为原始字节或（`signature_encoding = "base64"`）Base64 串
---@field signature_encoding ("raw"|"base64")?
---@field key string HMAC 为密钥；RSA/ECDSA 为 PEM 公钥

---@class game.PaymentOrderSpec
---@field order_id string 渠道全局唯一订单号（映射为 `_id`）
---@field player_id string 目标玩家 ID
---@field channel string 支付渠道标识（如 `"apple"` / `"google"` / `"wechat"` / `"alipay"`）
---@field product_id string 商品 SKU
---@field amount_cents integer 实付金额（分，正整数，禁止浮点）
---@field rewards game.ItemEntry[]? 发货道具列表（正整数校验并合并）
---@field extra table? 渠道扩展对账元信息

---@class game.PaymentOptions
---@field db_addr network.RpcAddress?
---@field collection string?
---@field rpc table?
---@field now integer?
---@field stale_sec integer?
---@field limit integer?
---@field player_id string?
---@field alert_on_stuck boolean?
---@field actor string?
---@field allow_reissuing boolean? 允许对超时卡在 `reissuing` 态的崩溃补发单重试（默认 `false`）

---@class game.Payment
local Payment = {}

---@param val any
---@param label string
local function assert_safe_string(val, label)
    assert(type(val) == "string" and val ~= "", label .. " 必须是非空字符串")
    assert(not val:find("%z") and utf8.len(val) ~= nil, label .. " 不能包含 NUL 或非法 UTF-8")
end

---校验支付渠道回调签名（支持 HMAC-SHA256、RSA-SHA256、ECDSA-SHA256）。
---@param spec game.PaymentVerifySpec
---@return boolean ok
---@return string? err
function Payment.verify_callback(spec)
    if type(spec) ~= "table" then
        return false, "invalid_verify_spec"
    end
    if type(spec.payload) ~= "string" or type(spec.signature) ~= "string" or type(spec.key) ~= "string" or spec.key == "" then
        return false, "missing_verify_fields"
    end
    if spec.alg == "hmac_sha256" then
        local expected = crypto.hmac_sha256_hex(spec.key, spec.payload)
        if crypto.equals(expected, string.lower(spec.signature)) then
            return true, nil
        end
        return false, "invalid_signature"
    end
    if spec.alg == "rsa_sha256" or spec.alg == "ecdsa_sha256" then
        local sig_raw = spec.signature
        if spec.signature_encoding == "base64" then
            local ok_dec, decoded = pcall(crypto.base64_decode, spec.signature)
            if not ok_dec or type(decoded) ~= "string" then
                return false, "invalid_base64_signature"
            end
            sig_raw = decoded
        end
        local ok_call, verified = pcall(crypto.verify_pem, spec.key, spec.payload, sig_raw)
        if ok_call and verified == true then
            return true, nil
        end
        return false, "invalid_signature"
    end
    return false, "unsupported_alg"
end

---使用 AES-GCM 解密渠道加密回调载荷（如微信支付 v3 resource）。
---@param key string 16/24/32 字节密钥
---@param iv string 12 字节 nonce
---@param ciphertext_or_b64 string
---@param tag_or_nil string? 若密文末尾已附带 16 字节 tag 则可传 `nil`
---@param aad string?
---@param encoding ("raw"|"base64")?
---@return string? plaintext
---@return string? err
function Payment.decrypt_aes_gcm(key, iv, ciphertext_or_b64, tag_or_nil, aad, encoding)
    local raw = ciphertext_or_b64
    if encoding == "base64" then
        local ok_b64, dec = pcall(crypto.base64_decode, ciphertext_or_b64)
        if not ok_b64 or type(dec) ~= "string" then
            return nil, "invalid_base64_ciphertext"
        end
        raw = dec
    end
    local ct, tag = raw, tag_or_nil
    if tag == nil then
        if #raw < 16 then
            return nil, "ciphertext_too_short"
        end
        ct = raw:sub(1, #raw - 16)
        tag = raw:sub(#raw - 15)
    end
    local ok, plain_or_err = pcall(crypto.aes_gcm_decrypt, key, iv, ct, tag, aad)
    if not ok or type(plain_or_err) ~= "string" then
        return nil, "aes_gcm_decrypt_failed"
    end
    return plain_or_err, nil
end

---幂等落账已支付订单（`$setOnInsert` 置 `status = "paid"`，绝不覆写既有状态，绝不删单）。
---@param order game.PaymentOrderSpec
---@param opts game.PaymentOptions?
---@return table doc
---@return boolean created
function Payment.record_paid(order, opts)
    assert(type(order) == "table", "order 必须是 table")
    assert_safe_string(order.order_id, "order_id")
    assert_safe_string(order.player_id, "player_id")
    assert_safe_string(order.channel, "channel")
    assert_safe_string(order.product_id, "product_id")
    assert(
        type(order.amount_cents) == "number"
        and math.type(order.amount_cents) == "integer"
        and order.amount_cents >= 1,
        "amount_cents 必须是正整数（分）"
    )
    local rewards, norm_err = ItemUtil.normalize(order.rewards)
    assert(rewards ~= nil, "order.rewards 无效: " .. tostring(norm_err))

    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local now = (opts and opts.now) or os.time()

    local req = {
        query = { _id = order.order_id },
        update = {
            ["$setOnInsert"] = {
                _id = order.order_id,
                order_id = order.order_id,
                player_id = order.player_id,
                channel = order.channel,
                product_id = order.product_id,
                amount_cents = order.amount_cents,
                rewards = rewards,
                status = "paid",
                paid_at = now,
                created_at = now,
            },
        },
        upsert = true,
        new = true,
    }

    local code, doc, last_err = rpc.call_no_timeout(db_addr, "find_and_modify", collection, req)
    if code == base_error.call_fail then
        local r_code, existing = rpc.call(db_addr, "find_one", collection, { _id = order.order_id })
        if r_code == base_error.succ and type(existing) == "table" then
            code, doc, last_err = base_error.succ, existing, { updatedExisting = true }
        end
    end
    assert(code == base_error.succ and type(doc) == "table", "写入支付订单失败 order_id=" .. order.order_id)
    if doc.player_id ~= order.player_id then
        error(
            string.format(
                "order_id 归属冲突 order_id=%s existing=%s target=%s",
                order.order_id,
                tostring(doc.player_id),
                order.player_id
            )
        )
    end
    local created = type(last_err) == "table" and (last_err.updatedExisting == false or last_err.upserted ~= nil)
    if created then
        audit.emit("payment_paid", {
            order_id = order.order_id,
            player_id = order.player_id,
            channel = order.channel,
            product_id = order.product_id,
            amount_cents = order.amount_cents,
        })
    end
    return doc, created
end

---发货前原子抢占订单状态 `paid → claimed`，确保全集群至多只有一次真实发货。
---@param order_id string
---@param opts game.PaymentOptions?
---@return table? claimed_doc
function Payment.claim_for_delivery(order_id, opts)
    assert_safe_string(order_id, "order_id")
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local now = (opts and opts.now) or os.time()

    local code, doc = rpc.call_no_timeout(db_addr, "find_and_modify", collection, {
        query = {
            _id = order_id,
            status = "paid",
        },
        update = {
            ["$set"] = {
                status = "claimed",
                claimed_at = now,
            },
        },
        new = true,
    })
    assert(code == base_error.succ, "原子认领支付订单失败 order_id=" .. order_id .. " code=" .. tostring(code))
    if type(doc) ~= "table" then
        return nil
    end
    audit.emit("payment_claimed", {
        order_id = order_id,
        player_id = doc.player_id,
        product_id = doc.product_id,
        amount_cents = doc.amount_cents,
    })
    return doc
end

---发货成功后将订单翻为终态 `done`（保留账本记录供对账，永不删除）。
---@param order_id string
---@param opts game.PaymentOptions?
---@return boolean
function Payment.mark_done(order_id, opts)
    assert_safe_string(order_id, "order_id")
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local now = (opts and opts.now) or os.time()

    local code, matched = rpc.call_no_timeout(db_addr, "update_fields", collection, {
        _id = order_id,
        status = "claimed",
    }, {
        status = "done",
        done_at = now,
    }, {
        upsert = false,
    })
    assert(code == base_error.succ, "标记支付订单完成失败 order_id=" .. order_id .. " code=" .. tostring(code))
    if (matched or 0) > 0 then
        audit.emit("payment_done", {
            order_id = order_id,
            done_at = now,
        })
        return true
    end
    return false
end

---支付全链路防重发货：`record_paid` → 原子 `paid → claimed` → 执行 `deliver_fn(order)` → `mark_done`。
---若重复回调到达，直接幂等返回 `duplicate = true` 绝不重发；若 `deliver_fn` 失败或进程崩溃，订单停在 `claimed` 并发告警，供对账与 GM 补发。
---@param order game.PaymentOrderSpec
---@param deliver_fn fun(doc: table): boolean, any?
---@param opts game.PaymentOptions?
---@return boolean ok
---@return table|string result_or_err
function Payment.deliver_order(order, deliver_fn, opts)
    assert(type(deliver_fn) == "function", "deliver_fn 必须是函数")
    local recorded = Payment.record_paid(order, opts)
    local claimed = Payment.claim_for_delivery(order.order_id, opts)
    if not claimed then
        return true, {
            order_id = order.order_id,
            status = recorded.status,
            duplicate = true,
        }
    end

    local ok_call, ok_deliver, deliver_err = xpcall(deliver_fn, debug.traceback, claimed)
    if not ok_call or ok_deliver == false then
        local reason = not ok_call and tostring(ok_deliver) or tostring(deliver_err or "deliver_failed")
        local ok_log, log_mod = pcall(require, "log")
        if ok_log and type(log_mod) == "table" and type(log_mod.failure) == "function" then
            log_mod.failure(
                "payment",
                "deliver_order",
                string.format("order_id=%s player_id=%s err=%s", order.order_id, order.player_id, reason)
            )
        end
        alert.emit("payment", "deliver_stuck", reason, {
            order_id = order.order_id,
            player_id = order.player_id,
        })
        return false, reason
    end

    local ok_done, marked = pcall(Payment.mark_done, order.order_id, opts)
    if not ok_done or marked ~= true then
        local reason = not ok_done and tostring(marked) or "mark_done_not_matched"
        local ok_log, log_mod = pcall(require, "log")
        if ok_log and type(log_mod) == "table" and type(log_mod.failure) == "function" then
            log_mod.failure(
                "payment",
                "mark_done",
                string.format("order_id=%s player_id=%s err=%s", order.order_id, order.player_id, reason)
            )
        end
        alert.emit("payment", "mark_done_failed", reason, {
            order_id = order.order_id,
            player_id = order.player_id,
        })
        return false, "mark_done_failed:" .. reason
    end
    return true, {
        order_id = order.order_id,
        status = "done",
        duplicate = false,
    }
end

---查询超时停留在 `claimed` 或 `reissuing` 态的滞留支付订单（走 `status_claimed_at` 索引），供对账告警与 GM 排查。
---@param opts game.PaymentOptions?
---@return table[]
function Payment.list_stuck(opts)
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local now = (opts and opts.now) or os.time()
    local stale_sec = (opts and opts.stale_sec ~= nil) and opts.stale_sec or DEFAULT_STALE_SEC
    local limit = (opts and opts.limit ~= nil) and opts.limit or DEFAULT_STUCK_LIMIT
    assert(type(stale_sec) == "number" and math.type(stale_sec) == "integer" and stale_sec >= 0, "stale_sec 必须是非负整数")
    assert(type(limit) == "number" and math.type(limit) == "integer" and limit >= 1 and limit <= MAX_STUCK_LIMIT,
        "limit 必须在 1..200 之间")

    local cutoff = now - stale_sec
    local filter = {
        status = { ["$in"] = { "claimed", "reissuing" } },
        claimed_at = { ["$lte"] = cutoff },
    }
    if opts and opts.player_id ~= nil then
        assert_safe_string(opts.player_id, "player_id")
        filter.player_id = opts.player_id
    end

    local code, rows = rpc.call(db_addr, "find", collection, filter, {
        sort = { { "claimed_at", 1 }, { "_id", 1 } },
        limit = limit,
    })
    assert(code == base_error.succ, "查询滞留支付订单失败 code=" .. tostring(code))
    local out = {}
    if type(rows) == "table" then
        for i = 1, #rows do
            local doc = rows[i]
            if doc.status == "claimed" or (doc.reissue_started_at or doc.claimed_at or 0) <= cutoff then
                out[#out + 1] = doc
            end
        end
    end
    if #out > 0 and opts and opts.alert_on_stuck == true then
        alert.emit("payment", "stuck_orders", string.format("检测到 %d 笔滞留支付订单", #out), {
            count = #out,
            first_order_id = out[1]._id,
        })
    end
    return out
end

---GM 人工核实滞留订单后触发补发：仅允许对已超过 `stale_sec`（默认 60s）未完成的滞留订单执行（与在途首次发货互斥），
---先通过原子 `find_and_modify` 将 `claimed → reissuing` 抢占补发权（杜绝多 GM 并发双补），
---再执行幂等 `deliver_fn` 并在成功后翻为 `done` + 留痕；若 `deliver_fn` 失败则自动回退 `claimed` 供修复后重试。
---@param order_id string
---@param deliver_fn fun(doc: table): boolean, any?
---@param opts game.PaymentOptions?
---@return boolean ok
---@return table|string result_or_err
function Payment.reissue_stuck(order_id, deliver_fn, opts)
    assert_safe_string(order_id, "order_id")
    assert(type(deliver_fn) == "function", "deliver_fn 必须是函数")
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local now = (opts and opts.now) or os.time()
    local actor = (opts and opts.actor) or "gm"
    local stale_sec = (opts and opts.stale_sec ~= nil) and opts.stale_sec or DEFAULT_STALE_SEC
    assert(type(stale_sec) == "number" and math.type(stale_sec) == "integer" and stale_sec >= 0, "stale_sec 必须是非负整数")
    local cutoff = now - stale_sec

    local query
    if opts and opts.allow_reissuing == true then
        query = {
            _id = order_id,
            ["$or"] = {
                { status = "claimed",   claimed_at = { ["$lte"] = cutoff } },
                { status = "reissuing", reissue_started_at = { ["$lte"] = cutoff } },
            },
        }
    else
        query = {
            _id = order_id,
            status = "claimed",
            claimed_at = { ["$lte"] = cutoff },
        }
    end

    local c_code, doc = rpc.call_no_timeout(db_addr, "find_and_modify", collection, {
        query = query,
        update = {
            ["$set"] = {
                status = "reissuing",
                reissue_started_at = now,
                reissued_by = actor,
            },
        },
        new = true,
    })
    if c_code ~= base_error.succ then
        return false, "claim_reissue_failed"
    end
    if type(doc) ~= "table" then
        local q_code, existing = rpc.call(db_addr, "find_one", collection, { _id = order_id })
        if q_code ~= base_error.succ then
            return false, "query_order_failed"
        end
        if type(existing) ~= "table" then
            return false, "order_not_found"
        end
        if existing.status == "claimed" and (existing.claimed_at or 0) > cutoff then
            return false, "order_not_stale"
        end
        if
            existing.status == "reissuing"
            and opts
            and opts.allow_reissuing == true
            and (existing.reissue_started_at or 0) > cutoff
        then
            return false, "order_not_stale"
        end
        return false, "order_not_claimed:" .. tostring(existing.status)
    end

    local ok_call, ok_deliver, deliver_err = xpcall(deliver_fn, debug.traceback, doc)
    if not ok_call or ok_deliver == false then
        local reason = not ok_call and tostring(ok_deliver) or tostring(deliver_err or "reissue_deliver_failed")
        pcall(rpc.call_no_timeout, db_addr, "update_fields", collection, {
            _id = order_id,
            status = "reissuing",
        }, {
            status = "claimed",
            last_reissue_error = reason:sub(1, 256),
            last_reissue_failed_at = now,
        }, {
            upsert = false,
        })
        return false, reason
    end

    local u_code, matched = rpc.call_no_timeout(db_addr, "update_fields", collection, {
        _id = order_id,
        status = "reissuing",
    }, {
        status = "done",
        done_at = now,
        reissued_at = now,
        reissued_by = actor,
    }, {
        upsert = false,
    })
    if u_code ~= base_error.succ or (matched or 0) == 0 then
        return false, "mark_done_after_reissue_failed"
    end

    audit.emit("payment_reissued", {
        order_id = order_id,
        player_id = doc.player_id,
        actor = actor,
        reissued_at = now,
    })
    return true, {
        order_id = order_id,
        player_id = doc.player_id,
        status = "done",
    }
end

return Payment
