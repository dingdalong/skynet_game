local base_error = require("base_error")
local bson_util = require("game.bson_util")
local route = require("game.route")

local DEFAULT_COLLECTION = "pending_ops"
local DEFAULT_DB_ADDR = ".database"
local DEFAULT_TTL_SEC = 7 * 86400
local DEFAULT_FETCH_LIMIT = 50
local MAX_BSON_DATE_TS = 0xFFFFFFFF
local ACK_BATCH_SIZE = 256

---@class game.InboxCursor
---@field created_at integer
---@field id string

---@class game.InboxOp
---@field id string 幂等唯一键（映射为 `_id`）
---@field kind string 投递操作类型
---@field payload table? 投递业务数据
---@field ttl_sec integer? 过期秒数（默认 7 天）

---@class game.InboxOptions
---@field db_addr network.RpcAddress?
---@field collection string?
---@field topology game.TopologyConfig?
---@field local_node string?
---@field rpc table?
---@field bson table?
---@field now integer?
---@field after game.InboxCursor? 分页游标（跳过早于等于该位置的条目）
---@field filter_expired boolean? 是否在查询侧过滤已过期条目（默认 true）
---@field wake boolean? 是否向目标玩家 agent 发送 `wake_inbox` 唤醒（默认 true）

---@class game.Inbox
local Inbox = {}

---@param value any
---@param label string
local function assert_safe_string(value, label)
    assert(type(value) == "string" and value ~= "", label .. " 必须是非空字符串")
    assert(not value:find("%z") and utf8.len(value) ~= nil, label .. " 不能包含 NUL 或非法 UTF-8")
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

---@param db_addr_or_opts (network.RpcAddress|game.InboxOptions)?
---@param extra_opts game.InboxOptions?
---@return network.RpcAddress db_addr
---@return string collection
---@return table rpc
---@return game.InboxOptions? opts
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

---幂等投递离线/延迟操作至 `pending_ops`（`$setOnInsert` 避免重复键异常），并唤醒目标玩家 agent。
---TTL `expire_at` 始终基于真实墙钟 `os.time()`，与 MongoDB 服务端 TTL 清理时钟一致。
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

    if not opts or opts.wake ~= false then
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

    local created = type(last_err) == "table" and (last_err.updatedExisting == false or last_err.upserted ~= nil)
    return doc, created
end

---按 `(created_at, _id)` 升序拉取指定玩家待处理操作；支持游标 `opts.after` 续拉与过期条目过滤。
---@param player_id string
---@param limit integer?
---@param db_addr (network.RpcAddress|game.InboxOptions)?
---@param opts game.InboxOptions?
---@return table[]
function Inbox.fetch(player_id, limit, db_addr, opts)
    assert_safe_string(player_id, "player_id")
    local max_rows = limit or DEFAULT_FETCH_LIMIT
    assert(
        type(max_rows) == "number" and math.type(max_rows) == "integer" and max_rows >= 1,
        "inbox fetch limit 必须是正整数"
    )
    local resolved_db, collection, rpc, resolved_opts = resolve_db_context(db_addr, opts)
    local filter = {
        player_id = player_id,
    }
    if not resolved_opts or resolved_opts.filter_expired ~= false then
        local now = (resolved_opts and resolved_opts.now) or os.time()
        if type(now) == "number" and math.type(now) == "integer" and now >= 0 and now <= MAX_BSON_DATE_TS then
            local bson_mod = (resolved_opts and resolved_opts.bson) or nil
            if bson_mod == nil then
                local ok_bson, loaded_bson = pcall(require, "bson")
                if ok_bson and type(loaded_bson) == "table" and type(loaded_bson.date) == "function" then
                    bson_mod = loaded_bson
                end
            end
            if bson_mod ~= nil then
                filter.expire_at = { ["$gt"] = bson_mod.date(now) }
            end
        end
    end
    local after = resolved_opts and resolved_opts.after or nil
    if after ~= nil then
        assert(type(after) == "table", "inbox fetch after 必须是 table")
        assert(
            type(after.created_at) == "number" and math.type(after.created_at) == "integer",
            "inbox fetch after.created_at 必须是整数"
        )
        assert_safe_string(after.id, "inbox fetch after.id")
        filter["$or"] = {
            { created_at = { ["$gt"] = after.created_at } },
            { created_at = after.created_at,              _id = { ["$gt"] = after.id } },
        }
    end
    local code, rows = rpc.call(resolved_db, "find", collection, filter, {
        sort = { { "created_at", 1 }, { "_id", 1 } },
        limit = max_rows,
    })
    assert(code == base_error.succ, "inbox fetch 查询失败 player_id=" .. player_id .. " code=" .. tostring(code))
    return type(rows) == "table" and rows or {}
end

---批量确认并删除已随玩家存档落盘的操作 ID（必须在玩家存档成功后再调用）。
---@param op_ids string[]
---@param db_addr (network.RpcAddress|game.InboxOptions)?
---@param opts game.InboxOptions?
---@return integer deleted
function Inbox.ack(op_ids, db_addr, opts)
    assert(type(op_ids) == "table", "op_ids 必须是数组")
    if #op_ids == 0 then
        return 0
    end
    local resolved_db, collection, rpc = resolve_db_context(db_addr, opts)
    local deleted = 0
    local idx = 1
    while idx <= #op_ids do
        local batch = {}
        local last = math.min(#op_ids, idx + ACK_BATCH_SIZE - 1)
        for i = idx, last do
            local id = op_ids[i]
            assert_safe_string(id, "op_ids 元素")
            batch[#batch + 1] = id
        end
        local code, count = rpc.call_no_timeout(resolved_db, "delete_many", collection, {
            _id = { ["$in"] = batch },
        })
        assert(code == base_error.succ, "inbox ack 删除失败 count=" .. #batch .. " code=" .. tostring(code))
        deleted = deleted + (count or 0)
        idx = last + 1
    end
    return deleted
end

return Inbox
