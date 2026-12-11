local base_error = require("base_error")
local bson_util = require("game.bson_util")
local route = require("game.route")

local DEFAULT_COLLECTION = "pending_ops"
local DEFAULT_DB_ADDR = ".database"
local DEFAULT_TTL_SEC = 30 * 86400
local DEFAULT_CLAIM_LIMIT = 50
local DEFAULT_STALE_SEC = 60
local DEFAULT_STUCK_LIMIT = 50
local MAX_BSON_DATE_TS = 0xFFFFFFFF
local MARK_DONE_BATCH_SIZE = 256
local MAX_ERROR_BYTES = 512

---@class game.InboxOp
---@field id string 幂等唯一键（映射为 `_id`）
---@field kind string 投递操作类型
---@field payload table? 投递业务数据
---@field ttl_sec integer? 过期秒数（默认 30 天）

---@class game.InboxOptions
---@field db_addr network.RpcAddress?
---@field collection string?
---@field topology game.TopologyConfig?
---@field local_node string?
---@field rpc table?
---@field bson table?
---@field now integer?
---@field filter_expired boolean? 是否在认领查询侧过滤已过期条目（默认 true）
---@field wake boolean? 是否向目标玩家 agent 发送 `wake_inbox` 唤醒（默认 true）

---@class game.InboxListStuckOptions
---@field db_addr network.RpcAddress?
---@field collection string?
---@field rpc table?
---@field now integer?
---@field stale_sec integer? `claimed` 滞留判定秒数（默认 60）
---@field limit integer? 最大返回条数（默认 50）
---@field player_id string? 可选按玩家过滤
---@field status ("claimed"|"failed")? 可选按滞留状态过滤

---@class game.Inbox
local Inbox = {}

---@param value any
---@param label string
local function assert_safe_string(value, label)
    assert(type(value) == "string" and value ~= "", label .. " 必须是非空字符串")
    assert(not value:find("%z") and utf8.len(value) ~= nil, label .. " 不能包含 NUL 或非法 UTF-8")
end

---@param err_msg any
---@return string
local function sanitize_error_msg(err_msg)
    local raw = tostring(err_msg or "unknown error"):gsub("%z", "")
    if utf8.len(raw) == nil then
        raw = raw:gsub("[\128-\255]", "?")
    end
    if #raw > MAX_ERROR_BYTES then
        raw = raw:sub(1, MAX_ERROR_BYTES)
        -- 若截断点落在多字节 UTF-8 序列中间，最多回退 3 字节以保持合法 UTF-8。
        for _ = 1, 3 do
            if #raw == 0 or utf8.len(raw) ~= nil then
                break
            end
            raw = raw:sub(1, #raw - 1)
        end
    end
    return raw
end

---@param opts game.InboxOptions?
---@return table?
local function resolve_bson_mod(opts)
    local bson_mod = (opts and opts.bson) or nil
    if bson_mod ~= nil then
        return bson_mod
    end
    local ok_bson, loaded_bson = pcall(require, "bson")
    if ok_bson and type(loaded_bson) == "table" and type(loaded_bson.date) == "function" then
        return loaded_bson
    end
    return nil
end

---@param opts game.InboxOptions?
---@return game.TopologyConfig? topology
---@return string? local_node
---@return table rpc
local function resolve_route_context(opts)
    local topology = opts and opts.topology or nil
    local local_node = opts and opts.local_node or nil
    if topology == nil or local_node == nil then
        local cfg = require("etc.cfg")
        if topology == nil then
            topology = cfg and cfg.topology or nil
        end
        if local_node == nil then
            local_node = cfg and cfg.node and cfg.node.name or nil
        end
    end
    local rpc = (opts and opts.rpc) or require("network.rpc")
    return topology, local_node, rpc
end

---@param db_addr_or_opts (network.RpcAddress|game.InboxOptions|game.InboxListStuckOptions)?
---@param extra_opts (game.InboxOptions|game.InboxListStuckOptions)?
---@return network.RpcAddress db_addr
---@return string collection
---@return table rpc
---@return (game.InboxOptions|game.InboxListStuckOptions)? opts
local function resolve_db_context(db_addr_or_opts, extra_opts)
    local opts = extra_opts
    ---@type network.RpcAddress?
    local resolved_db
    if
        type(db_addr_or_opts) == "table"
        and db_addr_or_opts.node == nil
        and db_addr_or_opts.service == nil
    then
        ---@cast db_addr_or_opts game.InboxOptions
        opts = db_addr_or_opts
        resolved_db = opts.db_addr
    else
        ---@cast db_addr_or_opts network.RpcAddress?
        resolved_db = db_addr_or_opts or (opts and opts.db_addr)
    end
    local final_db = resolved_db or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    return final_db, collection, rpc, opts
end

---幂等投递离线/延迟操作至 `pending_ops`（`$setOnInsert` 避免重复键与重插），仅首次写入或仍为 `pending` 时唤醒目标 agent。
---TTL `expire_at` 始终基于真实墙钟 `os.time()`，与 MongoDB 服务端 TTL 清理时钟一致；文档处理后永不主动删除，仅靠 TTL 过期。
---@param player_id string
---@param op game.InboxOp
---@param opts game.InboxOptions?
---@return table? doc
---@return boolean created
function Inbox.enqueue(player_id, op, opts)
    assert_safe_string(player_id, "player_id")
    assert(type(op) == "table", "inbox op 必须是 table")
    assert_safe_string(op.id, "inbox op.id")
    assert_safe_string(op.kind, "inbox op.kind")
    assert(op.payload == nil or type(op.payload) == "table", "inbox op.payload 必须是 table 或 nil")
    if op.payload ~= nil then
        bson_util.assert_bson_safe(op.payload, "inbox.payload")
    end

    local ttl = op.ttl_sec or DEFAULT_TTL_SEC
    assert(type(ttl) == "number" and math.type(ttl) == "integer" and ttl >= 1, "inbox op.ttl_sec 必须是正整数")

    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local bson_mod = (opts and opts.bson) or require("bson")
    local now = (opts and opts.now) or os.time()
    assert(type(now) == "number" and math.type(now) == "integer", "now 必须是整数时间戳")
    local expire_ts = now + ttl
    assert(
        expire_ts >= now and expire_ts >= 0 and expire_ts <= MAX_BSON_DATE_TS,
        "inbox expire_ts 超出 bson.date 32 位范围 [0, 0xFFFFFFFF]: " .. tostring(expire_ts)
    )

    local code, doc, last_err = rpc.call_no_timeout(db_addr, "find_and_modify", collection, {
        query = { _id = op.id },
        update = {
            ["$setOnInsert"] = {
                _id = op.id,
                player_id = player_id,
                kind = op.kind,
                payload = op.payload or {},
                status = "pending",
                created_at = now,
                expire_at = bson_mod.date(expire_ts),
            },
        },
        upsert = true,
        new = true,
    })
    assert(code == base_error.succ, "inbox enqueue 写入失败 id=" .. op.id .. " code=" .. tostring(code))
    if type(doc) == "table" and doc.player_id ~= nil and doc.player_id ~= player_id then
        error(
            string.format(
                "inbox op.id 归属冲突 id=%s existing_player_id=%s target_player_id=%s",
                op.id,
                tostring(doc.player_id),
                player_id
            )
        )
    end

    local created = type(last_err) == "table" and (last_err.updatedExisting == false or last_err.upserted ~= nil)
    local should_wake = (not opts or opts.wake ~= false)
        and (created or (type(doc) == "table" and doc.status == "pending"))
    if should_wake then
        local topology, local_node, route_rpc = resolve_route_context(opts)
        local target_node, _, agent_idx = route.locate(player_id, topology)
        local target
        if local_node ~= nil and target_node == local_node then
            target = ".agent_" .. agent_idx
        else
            target = { node = target_node, service = "@agent_" .. agent_idx }
        end
        route_rpc.send(target, "wake_inbox", player_id)
    end

    return doc, created
end

---按 `(created_at, _id)` 升序原子认领一条 `status = "pending"` 操作（`find_and_modify` 翻为 `"claimed"`），确保至多消费一次。
---@param player_id string
---@param db_addr (network.RpcAddress|game.InboxOptions)?
---@param opts game.InboxOptions?
---@return table? doc
function Inbox.claim_next(player_id, db_addr, opts)
    assert_safe_string(player_id, "player_id")
    local resolved_db, collection, rpc, resolved_opts = resolve_db_context(db_addr, opts)
    local now = (resolved_opts and resolved_opts.now) or os.time()
    assert(type(now) == "number" and math.type(now) == "integer", "now 必须是整数时间戳")

    local query = {
        player_id = player_id,
        status = "pending",
    }
    if not resolved_opts or resolved_opts.filter_expired ~= false then
        if now >= 0 and now <= MAX_BSON_DATE_TS then
            local bson_mod = resolve_bson_mod(resolved_opts)
            if bson_mod ~= nil then
                query.expire_at = { ["$gt"] = bson_mod.date(now) }
            end
        end
    end

    local code, doc = rpc.call_no_timeout(resolved_db, "find_and_modify", collection, {
        query = query,
        sort = { { "created_at", 1 }, { "_id", 1 } },
        update = {
            ["$set"] = {
                status = "claimed",
                claimed_at = now,
            },
        },
        new = true,
    })
    assert(code == base_error.succ, "inbox claim_next 失败 player_id=" .. player_id .. " code=" .. tostring(code))
    return type(doc) == "table" and doc or nil
end

---循环原子认领指定玩家待处理操作直至为空或达到 `limit`（默认 50）。
---若中途 DB 异常且此前已认领到条目，返回已认领数组与错误对象，避免抛弃已翻为 `claimed` 的条目。
---@param player_id string
---@param limit (integer|game.InboxOptions)?
---@param db_addr (network.RpcAddress|game.InboxOptions)?
---@param opts game.InboxOptions?
---@return table[] ops
---@return any? partial_err
function Inbox.claim_batch(player_id, limit, db_addr, opts)
    assert_safe_string(player_id, "player_id")
    if type(limit) == "table" and db_addr == nil and opts == nil then
        db_addr = limit
        limit = nil
    end
    local max_rows = limit or DEFAULT_CLAIM_LIMIT
    assert(
        type(max_rows) == "number" and math.type(max_rows) == "integer" and max_rows >= 1,
        "inbox claim_batch limit 必须是正整数"
    )
    local ops = {}
    for _ = 1, max_rows do
        local ok, doc_or_err = pcall(Inbox.claim_next, player_id, db_addr, opts)
        if not ok then
            if #ops > 0 then
                return ops, doc_or_err
            end
            error(doc_or_err, 0)
        end
        if doc_or_err == nil then
            break
        end
        ops[#ops + 1] = doc_or_err
    end
    return ops, nil
end

---批量将已随玩家存档落盘的 `claimed` 条目翻为终态 `done`（不删除文档，保留供对账与防重插直至 TTL 过期）。
---@param op_ids string[]
---@param db_addr (network.RpcAddress|game.InboxOptions)?
---@param opts game.InboxOptions?
---@return integer updated
function Inbox.mark_done(op_ids, db_addr, opts)
    assert(type(op_ids) == "table", "op_ids 必须是数组")
    if #op_ids == 0 then
        return 0
    end
    local resolved_db, collection, rpc, resolved_opts = resolve_db_context(db_addr, opts)
    local now = (resolved_opts and resolved_opts.now) or os.time()
    assert(type(now) == "number" and math.type(now) == "integer", "now 必须是整数时间戳")
    local updated = 0
    local idx = 1
    while idx <= #op_ids do
        local batch = {}
        local last = math.min(#op_ids, idx + MARK_DONE_BATCH_SIZE - 1)
        for i = idx, last do
            local id = op_ids[i]
            assert_safe_string(id, "op_ids 元素")
            batch[#batch + 1] = id
        end
        local code, matched = rpc.call_no_timeout(resolved_db, "update_many_fields", collection, {
            _id = { ["$in"] = batch },
            status = "claimed",
        }, {
            status = "done",
            done_at = now,
        })
        assert(code == base_error.succ, "inbox mark_done 失败 count=" .. #batch .. " code=" .. tostring(code))
        updated = updated + (matched or 0)
        idx = last + 1
    end
    return updated
end

---将无模块处理或执行抛错的毒消息从 `claimed` 翻为 `failed` 并记录截断后的错误详情，供运维排查与人工处理。
---@param op_id string
---@param err_msg any
---@param db_addr (network.RpcAddress|game.InboxOptions)?
---@param opts game.InboxOptions?
---@return integer updated
function Inbox.mark_failed(op_id, err_msg, db_addr, opts)
    assert_safe_string(op_id, "op_id")
    local resolved_db, collection, rpc, resolved_opts = resolve_db_context(db_addr, opts)
    local now = (resolved_opts and resolved_opts.now) or os.time()
    assert(type(now) == "number" and math.type(now) == "integer", "now 必须是整数时间戳")
    local code, matched = rpc.call_no_timeout(resolved_db, "update_fields", collection, {
        _id = op_id,
        status = "claimed",
    }, {
        status = "failed",
        failed_at = now,
        error = sanitize_error_msg(err_msg),
    }, {
        upsert = false,
    })
    assert(code == base_error.succ, "inbox mark_failed 失败 id=" .. op_id .. " code=" .. tostring(code))
    return matched or 0
end

---只读查询滞留的 `claimed`（超过 `stale_sec` 秒未完成）或 `failed` 条目，供运维对账与 GM 排查补发。
---@param opts game.InboxListStuckOptions?
---@return table[]
function Inbox.list_stuck(opts)
    assert(opts == nil or type(opts) == "table", "inbox list_stuck opts 必须是 table 或 nil")
    local resolved_db, collection, rpc, resolved_opts = resolve_db_context(opts, nil)
    local stale_sec = (resolved_opts and resolved_opts.stale_sec ~= nil) and resolved_opts.stale_sec
        or DEFAULT_STALE_SEC
    assert(
        type(stale_sec) == "number" and math.type(stale_sec) == "integer" and stale_sec >= 0,
        "inbox list_stuck stale_sec 必须是非负整数"
    )
    local limit = (resolved_opts and resolved_opts.limit ~= nil) and resolved_opts.limit or DEFAULT_STUCK_LIMIT
    assert(
        type(limit) == "number" and math.type(limit) == "integer" and limit >= 1,
        "inbox list_stuck limit 必须是正整数"
    )
    local now = (resolved_opts and resolved_opts.now) or os.time()
    assert(type(now) == "number" and math.type(now) == "integer", "now 必须是整数时间戳")

    local cutoff = now - stale_sec
    local status_filter = resolved_opts and resolved_opts.status or nil
    local filter
    if status_filter ~= nil then
        assert(
            status_filter == "claimed" or status_filter == "failed",
            "inbox list_stuck status 仅支持 claimed 或 failed"
        )
        if status_filter == "claimed" then
            filter = { status = "claimed", claimed_at = { ["$lte"] = cutoff } }
        else
            filter = { status = "failed" }
        end
    else
        filter = {
            ["$or"] = {
                { status = "claimed", claimed_at = { ["$lte"] = cutoff } },
                { status = "failed" },
            },
        }
    end

    if resolved_opts and resolved_opts.player_id ~= nil then
        assert_safe_string(resolved_opts.player_id, "player_id")
        filter.player_id = resolved_opts.player_id
    end

    local code, rows = rpc.call(resolved_db, "find", collection, filter, {
        projection = { expire_at = 0 },
        sort = { { "claimed_at", 1 }, { "_id", 1 } },
        limit = limit,
    })
    assert(code == base_error.succ, "inbox list_stuck 查询失败 code=" .. tostring(code))
    return type(rows) == "table" and rows or {}
end

return Inbox
