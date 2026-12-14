local base_error = require("base_error")
local bson_util = require("game.bson_util")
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
---@field order_id string 外部 GM 后台全局唯一订单号（映射为 `_id`）
---@field player_id string 目标玩家 ID
---@field channel string 支付渠道标识（如 `"apple"` / `"google"` / `"wechat"` / `"alipay"`）
---@field product_id string 商品 SKU
---@field amount_cents integer 实付金额（分，正整数，禁止浮点）
---@field rewards game.ItemEntry[]? 发货道具列表（正整数校验并合并）
---@field extra table? 渠道扩展对账元信息（BSON 安全表）

---@class game.PaymentOptions
---@field db_addr network.RpcAddress?
---@field collection string?
---@field rpc table?
---@field now integer?
---@field stale_sec integer?
---@field limit integer?
---@field player_id string?
---@field alert_on_stuck boolean?
---@field audit_mod table?
---@field alert_mod table?

---@class game.Payment
local Payment = {}

---@param a game.ItemEntry[]?
---@param b game.ItemEntry[]?
---@return boolean
local function rewards_equal(a, b)
    local norm_a = ItemUtil.normalize(a)
    local norm_b = ItemUtil.normalize(b)
    if norm_a == nil or norm_b == nil or #norm_a ~= #norm_b then
        return false
    end
    for i = 1, #norm_a do
        if norm_a[i].id ~= norm_b[i].id or norm_a[i].count ~= norm_b[i].count then
            return false
        end
    end
    return true
end

---@param action string
---@param msg string
local function log_failure_safe(action, msg)
    local ok_log, log_mod = pcall(require, "log")
    if ok_log and type(log_mod) == "table" and type(log_mod.failure) == "function" then
        log_mod.failure("payment", action, msg)
    end
end

---校验外部后台或渠道回调签名（支持 HMAC-SHA256、RSA-SHA256、ECDSA-SHA256）。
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
    if type(key) ~= "string" or type(iv) ~= "string" or type(ciphertext_or_b64) ~= "string" then
        return nil, "invalid_ciphertext"
    end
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
    elseif type(tag) ~= "string" then
        return nil, "invalid_tag"
    end
    local ok, plain_or_err = pcall(crypto.aes_gcm_decrypt, key, iv, ct, tag, aad)
    if not ok or type(plain_or_err) ~= "string" then
        return nil, "aes_gcm_decrypt_failed"
    end
    return plain_or_err, nil
end

---按唯一订单号原子插入 `status = "claimed"`（两态状态机：`claimed → done`，无 `paid` 中间态，省一次 DB 写入且消除 `paid` 漏查窗口）。
---1. 仅首次明确插入成功时返回 `(doc, true, nil)` 允许执行发货；
---2. 写入超时或异常导致结果未知时返回 `(nil, false, err)` 并写告警，绝不贸然发货；
---3. 重复通知到达时校验玩家、渠道、商品、金额、奖励完全一致（任一冲突写审计告警并拒绝），一致则返回 `(existing_doc, false, nil)`。
---@param order game.PaymentOrderSpec
---@param opts game.PaymentOptions?
---@return table? doc
---@return boolean created
---@return string? err
function Payment.claim_order(order, opts)
    assert(type(order) == "table", "order 必须是 table")
    bson_util.assert_safe_string(order.order_id, "order_id")
    bson_util.assert_safe_string(order.player_id, "player_id")
    bson_util.assert_safe_string(order.channel, "channel")
    bson_util.assert_safe_string(order.product_id, "product_id")
    assert(
        type(order.amount_cents) == "number"
        and math.type(order.amount_cents) == "integer"
        and order.amount_cents >= 1,
        "amount_cents 必须是正整数（分）"
    )
    local rewards, norm_err = ItemUtil.normalize(order.rewards)
    assert(rewards ~= nil, "order.rewards 无效: " .. tostring(norm_err))
    assert(order.extra == nil or type(order.extra) == "table", "order.extra 必须是 table 或 nil")
    if order.extra ~= nil then
        bson_util.assert_bson_safe(order.extra, "order.extra")
    end

    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local now = (opts and opts.now) or os.time()
    local audit_mod = (opts and opts.audit_mod) or audit
    local alert_mod = (opts and opts.alert_mod) or alert

    local doc_to_insert = {
        _id = order.order_id,
        order_id = order.order_id,
        player_id = order.player_id,
        channel = order.channel,
        product_id = order.product_id,
        amount_cents = order.amount_cents,
        rewards = rewards,
        extra = order.extra ~= nil and table.deep_copy(order.extra) or nil,
        status = "claimed",
        claimed_at = now,
        created_at = now,
    }

    local code, doc, created = bson_util.upsert_once(
        rpc,
        db_addr,
        collection,
        { _id = order.order_id },
        doc_to_insert
    )
    if code ~= base_error.succ or type(doc) ~= "table" then
        local reason = "claim_order_unknown:" .. tostring(code)
        local msg = string.format(
            "原子认领支付订单结果未知（绝不执行发货） order_id=%s player_id=%s code=%s",
            order.order_id,
            order.player_id,
            tostring(code)
        )
        audit_mod.emit("payment_deliver_failed", {
            order_id = order.order_id,
            player_id = order.player_id,
            product_id = order.product_id,
            amount_cents = order.amount_cents,
            rewards = rewards,
            stage = "claim_order",
            outcome = "claim_unknown",
            error = reason,
        })
        log_failure_safe("claim_order", msg)
        alert_mod.emit("payment", "claim_unknown", msg, {
            order_id = order.order_id,
            player_id = order.player_id,
            code = code,
        })
        return nil, false, reason
    end

    local conflict_fields = {}
    if doc.player_id ~= order.player_id then
        conflict_fields[#conflict_fields + 1] = "player_id"
    end
    if doc.channel ~= nil and doc.channel ~= order.channel then
        conflict_fields[#conflict_fields + 1] = "channel"
    end
    if doc.product_id ~= nil and doc.product_id ~= order.product_id then
        conflict_fields[#conflict_fields + 1] = "product_id"
    end
    if doc.amount_cents ~= nil and doc.amount_cents ~= order.amount_cents then
        conflict_fields[#conflict_fields + 1] = "amount_cents"
    end
    if doc.rewards ~= nil and not rewards_equal(doc.rewards, rewards) then
        conflict_fields[#conflict_fields + 1] = "rewards"
    end
    if #conflict_fields > 0 then
        local reason = "order_conflict:" .. table.concat(conflict_fields, ",")
        local msg = string.format(
            "order_id 业务内容冲突 order_id=%s fields=%s existing_player=%s target_player=%s",
            order.order_id,
            table.concat(conflict_fields, ","),
            tostring(doc.player_id),
            order.player_id
        )
        audit_mod.emit("payment_order_conflict", {
            order_id = order.order_id,
            conflict_fields = conflict_fields,
            existing_player_id = doc.player_id,
            target_player_id = order.player_id,
            existing_product_id = doc.product_id,
            target_product_id = order.product_id,
            existing_amount_cents = doc.amount_cents,
            target_amount_cents = order.amount_cents,
        })
        log_failure_safe("order_conflict", msg)
        alert_mod.emit("payment", "order_conflict", msg, {
            order_id = order.order_id,
            conflict_fields = conflict_fields,
        })
        return nil, false, reason
    end

    if created then
        audit_mod.emit("payment_claimed", {
            order_id = order.order_id,
            player_id = order.player_id,
            channel = order.channel,
            product_id = order.product_id,
            amount_cents = order.amount_cents,
            rewards = rewards,
            claimed_at = now,
        })
    end
    return doc, created, nil
end

---发货明确成功后将订单翻为终态 `done`（保留账本记录供对账，永不删除）。
---@param order_id string
---@param opts game.PaymentOptions?
---@return boolean
function Payment.mark_done(order_id, opts)
    bson_util.assert_safe_string(order_id, "order_id")
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local now = (opts and opts.now) or os.time()
    local audit_mod = (opts and opts.audit_mod) or audit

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
        audit_mod.emit("payment_done", {
            order_id = order_id,
            done_at = now,
        })
        return true
    end
    return false
end

---支付全链路防重发货（两态 `claimed → done`）：
---1. `claim_order` 按唯一订单号原子插入 `claimed`（首次插入结果未知或业务字段冲突直接拒绝，绝不执行发货）；
---2. 重复通知直接返回已知状态并区分 `done`（已确认到账）与 `claimed`（`needs_manual_review = true`，待核实），绝不重发；
---3. 仅首次明确插入成功者执行 `deliver_fn(order)`，且仅当回调明确返回 `true` 时才翻 `done`；失败、返回 `nil`/`false` 或抛错均保留 `claimed` 并输出对账审计与告警。
---游戏服绝不自动重试、回滚、扫描补发或退款，漏单统一由客服在外部 GM 后台核实后按差额补偿。
---@param order game.PaymentOrderSpec
---@param deliver_fn fun(doc: table): boolean, any?
---@param opts game.PaymentOptions?
---@return boolean ok
---@return table|string result_or_err
function Payment.deliver_order(order, deliver_fn, opts)
    assert(type(deliver_fn) == "function", "deliver_fn 必须是函数")
    local audit_mod = (opts and opts.audit_mod) or audit
    local alert_mod = (opts and opts.alert_mod) or alert

    local claimed, created, claim_err = Payment.claim_order(order, opts)
    if claimed == nil then
        return false, tostring(claim_err or "claim_order_failed")
    end
    if not created then
        return true, {
            order_id = order.order_id,
            status = claimed.status,
            duplicate = true,
            needs_manual_review = claimed.status ~= "done",
        }
    end

    local ok_call, ok_deliver, deliver_err = xpcall(deliver_fn, debug.traceback, claimed)
    if not ok_call or ok_deliver ~= true then
        local reason
        local outcome
        if not ok_call then
            reason = tostring(ok_deliver)
            outcome = "exception_unknown"
        elseif ok_deliver == false then
            reason = tostring(deliver_err or "deliver_failed")
            outcome = "failed"
        else
            reason = tostring(deliver_err or ("ambiguous_deliver_return:" .. type(ok_deliver)))
            outcome = "unknown"
        end
        audit_mod.emit("payment_deliver_failed", {
            order_id = order.order_id,
            player_id = order.player_id,
            product_id = order.product_id,
            amount_cents = order.amount_cents,
            rewards = claimed.rewards,
            stage = "deliver",
            outcome = outcome,
            error = reason,
        })
        log_failure_safe(
            "deliver_order",
            string.format(
                "order_id=%s player_id=%s outcome=%s err=%s",
                order.order_id,
                order.player_id,
                outcome,
                reason
            )
        )
        alert_mod.emit("payment", "deliver_stuck", reason, {
            order_id = order.order_id,
            player_id = order.player_id,
            outcome = outcome,
        })
        return false, reason
    end

    local ok_done, marked = pcall(Payment.mark_done, order.order_id, opts)
    if not ok_done or marked ~= true then
        local reason = not ok_done and tostring(marked) or "mark_done_not_matched"
        audit_mod.emit("payment_deliver_failed", {
            order_id = order.order_id,
            player_id = order.player_id,
            product_id = order.product_id,
            amount_cents = order.amount_cents,
            rewards = claimed.rewards,
            stage = "mark_done",
            delivered = true,
            persisted_done = false,
            outcome = "delivered_but_mark_done_failed",
            error = reason,
        })
        log_failure_safe(
            "mark_done",
            string.format("order_id=%s player_id=%s err=%s", order.order_id, order.player_id, reason)
        )
        alert_mod.emit("payment", "mark_done_failed", reason, {
            order_id = order.order_id,
            player_id = order.player_id,
        })
        return false, "mark_done_failed:" .. reason
    end

    return true, {
        order_id = order.order_id,
        status = "done",
        duplicate = false,
        needs_manual_review = false,
    }
end

---只读查询超时停留在 `claimed` 态的滞留支付订单（走 `status_claimed_at` 索引），供外部 GM 后台与客服对账排查。
---@param opts game.PaymentOptions?
---@return table[]
function Payment.list_stuck(opts)
    assert(opts == nil or type(opts) == "table", "opts 必须是 table 或 nil")
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local now = (opts and opts.now) or os.time()
    local alert_mod = (opts and opts.alert_mod) or alert
    local stale_sec = (opts and opts.stale_sec ~= nil) and opts.stale_sec or DEFAULT_STALE_SEC
    local limit = (opts and opts.limit ~= nil) and opts.limit or DEFAULT_STUCK_LIMIT
    assert(
        type(stale_sec) == "number" and math.type(stale_sec) == "integer" and stale_sec >= 0,
        "stale_sec 必须是非负整数"
    )
    assert(
        type(limit) == "number" and math.type(limit) == "integer" and limit >= 1 and limit <= MAX_STUCK_LIMIT,
        "limit 必须在 1..200 之间"
    )

    local cutoff = now - stale_sec
    local filter = {
        status = "claimed",
        claimed_at = { ["$lte"] = cutoff },
    }
    if opts and opts.player_id ~= nil then
        bson_util.assert_safe_string(opts.player_id, "player_id")
        filter.player_id = opts.player_id
    end

    local code, rows = rpc.call(db_addr, "find", collection, filter, {
        sort = { { "claimed_at", 1 }, { "_id", 1 } },
        limit = limit,
    })
    assert(code == base_error.succ, "查询滞留支付订单失败 code=" .. tostring(code))
    local out = type(rows) == "table" and rows or {}
    if #out > 0 and opts and opts.alert_on_stuck == true then
        alert_mod.emit("payment", "stuck_orders", string.format("检测到 %d 笔滞留支付订单", #out), {
            count = #out,
            first_order_id = out[1]._id,
        })
    end
    return out
end

return Payment
