local base_error = require("base_error")
local bson_util = require("game.bson_util")
local ItemUtil = require("game.item_util")
local audit = require("game.audit")
local uuid = require("game.uuid")

local DEFAULT_DB_ADDR = ".database"
local DEFAULT_COLLECTION = "mails"
local DEFAULT_TTL_SEC = 30 * 86400
local DEFAULT_LIST_LIMIT = 50
local MAX_LIST_LIMIT = 200

---@class game.MailSpec
---@field biz_id string? 可选上游业务单号（用于审计串联与人工核账，不作发信去重账本）
---@field title string 邮件标题
---@field content string 邮件正文
---@field attachments game.ItemEntry[]? 附件道具列表（正整数校验与去重汇总）
---@field source string? 来源标记（如 `"overflow"` / `"gm"` / `"payment"` / `"activity"`）
---@field ttl_sec integer? 过期秒数（默认 30 天）

---@class game.MailOptions
---@field db_addr network.RpcAddress?
---@field collection string?
---@field rpc table?
---@field bson table?
---@field uuid_gen (fun(): string)?
---@field now integer? 物理墙钟时间戳（默认 `os.time()`，与 MongoDB TTL 清理时钟一致）
---@field limit integer?
---@field before_created_at integer? 游标分页：仅返回早于该时间戳（或同秒更小 `_id`）的邮件
---@field before_id string? 游标分页：配合 `before_created_at` 精确翻页
---@field unclaimed_only boolean? 仅返回未领取附件的邮件
---@field push_msg_name string? 发送成功后可选向在线玩家推送红点消息名
---@field push_body_fn (fun(doc: table): table)?
---@field push_mod table?
---@field audit_mod table?

---@class game.Mail
local Mail = {
    DEFAULT_TTL_SEC = DEFAULT_TTL_SEC,
}

---校验并归一化一封个人邮件投递参数（供 `Mail.send`、`Economy` 与 `Player:queue_pending_mail` 共用）。
---@param spec any
---@return game.MailSpec? normalized
---@return string? err
function Mail.validate_spec(spec)
    if type(spec) ~= "table" then
        return nil, "mail spec 必须是 table"
    end
    local ok_t, err_t = bson_util.check_safe_string(spec.title, "mail title", false)
    if not ok_t then
        return nil, err_t
    end
    local ok_c, err_c = bson_util.check_safe_string(spec.content, "mail content", true)
    if not ok_c then
        return nil, err_c
    end
    if spec.biz_id ~= nil then
        local ok_bi, err_bi = bson_util.check_safe_string(spec.biz_id, "mail biz_id", false)
        if not ok_bi then
            return nil, err_bi
        end
    end
    local source = spec.source == nil and "system" or spec.source
    local ok_s, err_s = bson_util.check_safe_string(source, "mail source", false)
    if not ok_s then
        return nil, err_s
    end
    local attachments, norm_err = ItemUtil.normalize(spec.attachments)
    if attachments == nil then
        return nil, "mail attachments 无效: " .. tostring(norm_err)
    end
    local ttl_sec = spec.ttl_sec
    if ttl_sec ~= nil then
        if type(ttl_sec) ~= "number" or math.type(ttl_sec) ~= "integer" or ttl_sec < 1 then
            return nil, "ttl_sec 必须是正整数"
        end
    end

    ---@type game.MailSpec
    local normalized = {
        biz_id = spec.biz_id,
        title = spec.title,
        content = spec.content,
        attachments = attachments,
        source = source,
        ttl_sec = ttl_sec,
    }
    local ok_bson, bson_err = pcall(bson_util.assert_bson_safe, normalized, "mail")
    if not ok_bson then
        return nil, tostring(bson_err)
    end
    return normalized, nil
end

---单次插入一封个人邮件（不做发信去重账本或重投；重复触发由业务源头凭证拦截，附件由 `Mail.claim` 原子防重）。
---@param player_id string
---@param spec game.MailSpec
---@param opts game.MailOptions?
---@return table doc
function Mail.send(player_id, spec, opts)
    bson_util.assert_safe_string(player_id, "player_id")
    local normalized, spec_err = Mail.validate_spec(spec)
    assert(normalized ~= nil, tostring(spec_err))

    local source = assert(normalized.source)
    local attachments = assert(normalized.attachments)
    local ttl_sec = normalized.ttl_sec or DEFAULT_TTL_SEC

    local now = (opts and opts.now) or os.time()
    local audit_mod = (opts and opts.audit_mod) or audit
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local bson_mod = (opts and opts.bson) or require("bson")
    local expire_date = bson_util.make_expire_date(now, ttl_sec, bson_mod, "mail expire_ts")
    local gen_id = (opts and opts.uuid_gen) or uuid.gen

    local mail_id = gen_id()
    bson_util.assert_safe_string(mail_id, "mail_id")

    local doc_to_insert = {
        _id = mail_id,
        player_id = player_id,
        biz_id = normalized.biz_id,
        title = normalized.title,
        content = normalized.content,
        attachments = attachments,
        source = source,
        read = false,
        claimed = #attachments == 0,
        created_at = now,
        expire_at = expire_date,
    }

    local code, count = rpc.call_no_timeout(db_addr, "insert", collection, doc_to_insert)
    assert(code == base_error.succ and count == 1, "插入个人邮件失败 code=" .. tostring(code))

    local doc = table.deep_copy(doc_to_insert)
    doc.expire_at = nil

    audit_mod.emit("mail_sent", {
        player_id = player_id,
        mail_id = doc._id,
        biz_id = normalized.biz_id,
        source = source,
        attachments = attachments,
        ttl_sec = ttl_sec,
    })
    if opts and type(opts.push_msg_name) == "string" and opts.push_msg_name ~= "" then
        local pusher = opts.push_mod or require("game.push")
        local body = type(opts.push_body_fn) == "function" and opts.push_body_fn(doc)
            or { mail_id = doc._id, title = doc.title }
        pcall(pusher.to_player, player_id, opts.push_msg_name, body)
    end

    return doc
end

---按 `(created_at DESC, _id DESC)` 查询玩家未过期的个人邮件列表（走 `player_created` 复合索引）。
---支持可选游标分页（`before_created_at` / `before_id`）与 `unclaimed_only` 过滤，确保旧未领取邮件始终可达。
---@param player_id string
---@param opts game.MailOptions?
---@return table[]
function Mail.list(player_id, opts)
    bson_util.assert_safe_string(player_id, "player_id")
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local now = (opts and opts.now) or os.time()
    local limit = (opts and opts.limit) or DEFAULT_LIST_LIMIT
    assert(
        type(limit) == "number" and math.type(limit) == "integer" and limit >= 1 and limit <= MAX_LIST_LIMIT,
        "mail list limit 必须在 1..200 之间"
    )

    local filter = { player_id = player_id }
    if opts and opts.unclaimed_only == true then
        filter.claimed = false
    end
    if opts and opts.before_created_at ~= nil then
        assert(
            type(opts.before_created_at) == "number" and math.type(opts.before_created_at) == "integer",
            "before_created_at 必须是整数时间戳"
        )
        if opts.before_id ~= nil then
            bson_util.assert_safe_string(opts.before_id, "before_id")
            filter["$or"] = {
                { created_at = { ["$lt"] = opts.before_created_at } },
                { created_at = opts.before_created_at,              _id = { ["$lt"] = opts.before_id } },
            }
        else
            filter.created_at = { ["$lt"] = opts.before_created_at }
        end
    elseif opts and opts.before_id ~= nil then
        error("before_id 必须配合 before_created_at 使用")
    end

    local bson_mod = bson_util.resolve_bson(opts)
    if bson_mod ~= nil and now >= 0 and now <= bson_util.MAX_BSON_DATE_TS then
        filter.expire_at = { ["$gt"] = bson_mod.date(now) }
    end

    local code, rows = rpc.call(db_addr, "find", collection, filter, {
        projection = { expire_at = 0 },
        sort = { { "created_at", -1 }, { "_id", -1 } },
        limit = limit,
    })
    assert(code == base_error.succ, "查询个人邮件列表失败 code=" .. tostring(code))
    return type(rows) == "table" and rows or {}
end

---原子领取一封未过期且未领取的个人邮件附件（先 `find_and_modify` 翻 `claimed = true` 再由调用方发奖，彻底防并发双领）。
---@param player_id string
---@param mail_id string
---@param opts game.MailOptions?
---@return table? mail_doc
---@return string? err
function Mail.claim(player_id, mail_id, opts)
    bson_util.assert_safe_string(player_id, "player_id")
    bson_util.assert_safe_string(mail_id, "mail_id")
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local now = (opts and opts.now) or os.time()
    local audit_mod = (opts and opts.audit_mod) or audit

    local query = {
        _id = mail_id,
        player_id = player_id,
        claimed = false,
    }
    local bson_mod = bson_util.resolve_bson(opts)
    if bson_mod ~= nil and now >= 0 and now <= bson_util.MAX_BSON_DATE_TS then
        query.expire_at = { ["$gt"] = bson_mod.date(now) }
    end

    local code, doc = rpc.call_no_timeout(db_addr, "find_and_modify", collection, {
        query = query,
        update = {
            ["$set"] = {
                claimed = true,
                read = true,
                claimed_at = now,
            },
        },
        fields = { expire_at = 0 },
        new = true,
    })
    if code ~= base_error.succ then
        return nil, "claim_rpc_failed"
    end
    if type(doc) ~= "table" then
        return nil, "already_claimed_or_expired"
    end
    doc.expire_at = nil

    audit_mod.emit("mail_claimed", {
        player_id = player_id,
        mail_id = doc._id,
        biz_id = doc.biz_id,
        source = doc.source,
        attachments = doc.attachments or {},
    })
    return doc, nil
end

---将指定个人邮件标记为已读。
---@param player_id string
---@param mail_id string
---@param opts game.MailOptions?
---@return boolean
function Mail.mark_read(player_id, mail_id, opts)
    bson_util.assert_safe_string(player_id, "player_id")
    bson_util.assert_safe_string(mail_id, "mail_id")
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")

    local code, matched = rpc.call_no_timeout(db_addr, "update_fields", collection, {
        _id = mail_id,
        player_id = player_id,
    }, {
        read = true,
    }, {
        upsert = false,
    })
    assert(code == base_error.succ, "标记邮件已读失败 code=" .. tostring(code))
    return (matched or 0) > 0
end

return Mail
