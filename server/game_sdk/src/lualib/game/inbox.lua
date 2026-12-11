local base_error = require("base_error")
local clock = require("game.clock")
local route = require("game.route")

local DEFAULT_COLLECTION = "pending_ops"
local DEFAULT_DB_ADDR = ".database"
local DEFAULT_TTL_SEC = 7 * 86400
local DEFAULT_FETCH_LIMIT = 50
local MAX_BSON_DATE_TS = 0xFFFFFFFF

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
---@field wake boolean? 是否向目标玩家 agent 发送 `wake_inbox` 唤醒（默认 true）

---@class game.Inbox
local Inbox = {}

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
    return final_db, collection, rpc
end

---幂等投递离线/延迟操作至 `pending_ops`（`$setOnInsert` 避免重复键异常），并唤醒目标玩家 agent。
---@param player_id string
---@param op game.InboxOp
---@param opts game.InboxOptions?
---@return table? doc
---@return boolean created
function Inbox.enqueue(player_id, op, opts)
    assert(type(player_id) == "string" and player_id ~= "", "player_id 必须是非空字符串")
    assert(type(op) == "table", "inbox op 必须是 table")
    assert(type(op.id) == "string" and op.id ~= "", "inbox op.id 必须是非空字符串")
    assert(type(op.kind) == "string" and op.kind ~= "", "inbox op.kind 必须是非空字符串")
    assert(op.payload == nil or type(op.payload) == "table", "inbox op.payload 必须是 table 或 nil")

    local ttl = op.ttl_sec or DEFAULT_TTL_SEC
    assert(type(ttl) == "number" and math.type(ttl) == "integer" and ttl >= 1, "inbox op.ttl_sec 必须是正整数")

    local db_addr = (opts and opts.db_addr) or DEFAULT_DB_ADDR
    local collection = (opts and opts.collection) or DEFAULT_COLLECTION
    local rpc = (opts and opts.rpc) or require("network.rpc")
    local bson_mod = (opts and opts.bson) or require("bson")
    local now = (opts and opts.now) or clock.now()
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

---按 `created_at` 升序拉取指定玩家待处理操作。
---@param player_id string
---@param limit integer?
---@param db_addr (network.RpcAddress|game.InboxOptions)?
---@param opts game.InboxOptions?
---@return table[]
function Inbox.fetch(player_id, limit, db_addr, opts)
    assert(type(player_id) == "string" and player_id ~= "", "player_id 必须是非空字符串")
    local max_rows = limit or DEFAULT_FETCH_LIMIT
    assert(
        type(max_rows) == "number" and math.type(max_rows) == "integer" and max_rows >= 1,
        "inbox fetch limit 必须是正整数"
    )
    local resolved_db, collection, rpc = resolve_db_context(db_addr, opts)
    local code, rows = rpc.call(resolved_db, "find", collection, { player_id = player_id }, {
        sort = { { "created_at", 1 }, { "_id", 1 } },
        limit = max_rows,
    })
    assert(code == base_error.succ, "inbox fetch 查询失败 player_id=" .. player_id .. " code=" .. tostring(code))
    return type(rows) == "table" and rows or {}
end

---确认并删除已随玩家存档落盘的操作 ID（必须在玩家存档成功后再调用）。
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
    for index = 1, #op_ids do
        local id = op_ids[index]
        assert(type(id) == "string" and id ~= "", "op_ids 元素必须是非空字符串")
        local code, count = rpc.call_no_timeout(resolved_db, "delete_one", collection, { _id = id })
        assert(code == base_error.succ, "inbox ack 删除失败 id=" .. id .. " code=" .. tostring(code))
        deleted = deleted + (count or 0)
    end
    return deleted
end

return Inbox
