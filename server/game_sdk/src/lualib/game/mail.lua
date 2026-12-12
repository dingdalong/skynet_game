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
local MAX_BSON_DATE_TS = 0xFFFFFFFF

---@class game.MailSpec
---@field biz_key string? 业务幂等唯一键（推荐提供，防止重试重复发邮件）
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
---@field push_msg_name string? 发送成功后可选向在线玩家推送红点消息名
---@field push_body_fn (fun(doc: table): table)?
---@field push_mod table?

---@class game.Mail
local Mail = {}

---@param val any
---@param label string
---@param allow_empty boolean?
---@return boolean ok
---@return string? err
local function check_safe_string(val, label, allow_empty)
    if type(val) ~= "string" then
        return false, label .. " 必须是字符串"
    end
    if not allow_empty and val == "" then
        return false, label .. " 不能为空"
    end
    if val:find("%z") or utf8.len(val) == nil then
        return false, label .. " 不能包含 NUL 或非法 UTF-8"
    end
    return true, nil
end

---@param val any
---@param label string
---@param allow_empty boolean?
local function assert_safe_string(val, label, allow_empty)
    local ok, err = check_safe_string(val, label, allow_empty)
    assert(ok, err)
end

---校验并归一化一封个人邮件投递参数（供 `Mail.send`、`Economy` 与 `Player:queue_outbox_mail` 共用，前置拦截非法参数）。
---@param spec any
---@param opts { require_biz_key: boolean? }?
---@return game.MailSpec? normalized
---@return string? err
function Mail.validate_spec(spec, opts)
    if type(spec) ~= "table" then
        return nil, "mail spec 必须是 table"
    end
    local ok_t, err_t = check_safe_string(spec.title, "mail title", false)
    if not ok_t then
        return nil, err_t
    end
    local ok_c, err_c = check_safe_string(spec.content, "mail content", true)
    if not ok_c then
        return nil, err_c
    end
    if opts and opts.require_biz_key == true then
        local ok_b, err_b = check_safe_string(spec.biz_key, "mail biz_key", false)
        if not ok_b then
            return nil, err_b
        end
    elseif spec.biz_key ~= nil then
        local ok_b, err_b = check_safe_string(spec.biz_key, "mail biz_key", false)
        if not ok_b then
            return nil, err_b
        end
    end
    local source = spec.source == nil and "system" or spec.source
    local ok_s, err_s = check_safe_string(source, "mail source", false)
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
        biz_key = spec.biz_key,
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

---@param opts game.MailOptions?
---@return table?
local function resolve_bson(opts)
    if opts and opts.bson ~= nil then
        return opts.bson
    end
    local ok, mod = pcall(require, "bson")
    if ok and type(mod) == "table" and type(mod.date) == "function" then
        return mod
    end
    return nil
end

---幂等发送一封个人邮件（常规离线发奖与背包溢出均走此接口）。
---提供 `spec.biz_key` 时通过 MongoDB `biz_key` 部分唯一索引 + `$setOnInsert` 保证全链路幂等不重发。
---@param player_id string
---@param spec game.MailSpec
---@param opts game.MailOptions?
---@return table doc
---@return boolean created
function Mail.send(player_id, spec, opts)
    assert_safe_string(player_id, "player_id")
    local normalized, spec_err = Mail.validate_spec(spec)
    assert(normalized ~= nil, tostring(spec_err))

    local source = assert(normalized.source)
    local attachments = assert(normalized.attachments)
    local ttl_sec = normalized.ttl_sec or DEFAULT_TTL_SEC

    local now = (opts and opts.now) or os.time()
    assert(type(now) == "number" and math.type(now) == "integer", "now 必须是整数时间戳")
    local expire_ts = now + ttl_sec
    assert(
        expire_ts >= now and expire_ts >= 0 and expire_ts <= MAX_BSON_DATE_TS,
        "mail expire_ts 超出 bson.date 范围"
    )

    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local bson_mod = (opts and opts.bson) or require("bson")
    local gen_id = (opts and opts.uuid_gen) or uuid.gen

    local mail_id = gen_id()
    assert_safe_string(mail_id, "mail_id")

    local doc_to_insert = {
        _id = mail_id,
        player_id = player_id,
        biz_key = normalized.biz_key,
        title = normalized.title,
        content = normalized.content,
        attachments = attachments,
        source = source,
        read = false,
        claimed = #attachments == 0,
        created_at = now,
        expire_at = bson_mod.date(expire_ts),
    }

    local doc
    local created = false
    if normalized.biz_key ~= nil then
        local req = {
            query = { biz_key = normalized.biz_key },
            update = { ["$setOnInsert"] = doc_to_insert },
            fields = { expire_at = 0 },
            upsert = true,
            new = true,
        }
        local code, res_doc, last_err = rpc.call_no_timeout(db_addr, "find_and_modify", collection, req)
        if code == base_error.call_fail then
            -- 多协程同 biz_key 并发撞唯一索引时回读既有文档。
            local r_code, existing =
                rpc.call(db_addr, "find_one", collection, { biz_key = normalized.biz_key }, { expire_at = 0 })
            if r_code == base_error.succ and type(existing) == "table" then
                code, res_doc, last_err = base_error.succ, existing, { updatedExisting = true }
            end
        end
        assert(code == base_error.succ and type(res_doc) == "table", "发送个人邮件失败 code=" .. tostring(code))
        if res_doc.player_id ~= nil and res_doc.player_id ~= player_id then
            error(
                string.format(
                    "mail biz_key 归属冲突 biz_key=%s existing=%s target=%s",
                    normalized.biz_key,
                    tostring(res_doc.player_id),
                    player_id
                )
            )
        end
        doc = res_doc
        doc.expire_at = nil
        created = type(last_err) == "table" and (last_err.updatedExisting == false or last_err.upserted ~= nil)
    else
        local code, count = rpc.call_no_timeout(db_addr, "insert", collection, doc_to_insert)
        assert(code == base_error.succ and count == 1, "插入个人邮件失败 code=" .. tostring(code))
        doc = table.deep_copy(doc_to_insert)
        doc.expire_at = nil
        created = true
    end

    if created then
        audit.emit("mail_sent", {
            player_id = player_id,
            mail_id = doc._id,
            biz_key = normalized.biz_key,
            source = source,
            attachments = attachments,
        })
        if opts and type(opts.push_msg_name) == "string" and opts.push_msg_name ~= "" then
            local pusher = opts.push_mod or require("game.push")
            local body = type(opts.push_body_fn) == "function" and opts.push_body_fn(doc)
                or { mail_id = doc._id, title = doc.title }
            pcall(pusher.to_player, player_id, opts.push_msg_name, body)
        end
    end

    return doc, created
end

---按 `(created_at DESC, _id DESC)` 查询玩家未过期的个人邮件列表（走 `player_created` 复合索引）。
---@param player_id string
---@param opts game.MailOptions?
---@return table[]
function Mail.list(player_id, opts)
    assert_safe_string(player_id, "player_id")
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
    local bson_mod = resolve_bson(opts)
    if bson_mod ~= nil and now >= 0 and now <= MAX_BSON_DATE_TS then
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
    assert_safe_string(player_id, "player_id")
    assert_safe_string(mail_id, "mail_id")
    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local now = (opts and opts.now) or os.time()

    local query = {
        _id = mail_id,
        player_id = player_id,
        claimed = false,
    }
    local bson_mod = resolve_bson(opts)
    if bson_mod ~= nil and now >= 0 and now <= MAX_BSON_DATE_TS then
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

    audit.emit("mail_claimed", {
        player_id = player_id,
        mail_id = doc._id,
        biz_key = doc.biz_key,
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
    assert_safe_string(player_id, "player_id")
    assert_safe_string(mail_id, "mail_id")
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
