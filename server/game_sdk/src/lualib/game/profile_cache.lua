local base_error = require("base_error")
local cjson = require("cjson.safe")

local DEFAULT_REDIS_ADDR = ".redis"
local DEFAULT_DB_ADDR = ".database"
local DEFAULT_PLAYERS_COL = "players"
local DEFAULT_KEY_PREFIX = "profile:"
local DEFAULT_TTL_SEC = 300
local DEFAULT_RPC_TIMEOUT_TICKS = 300

local DEFAULT_PROJECTION = {
    _id = 0,
    player_id = 1,
    name = 1,
    created_at = 1,
    last_login_at = 1,
}

---@class game.ProfileCacheOptions
---@field redis_addr any? 默认 `".redis"`
---@field db_addr any? 默认 `".database"`
---@field players_collection string? 默认 `"players"`
---@field key_prefix string? 默认 `"profile:"`
---@field ttl_sec integer? Redis 缓存 TTL 秒数（默认 `300`）
---@field projection table? MongoDB 回源投影字段
---@field extract_fn (fun(doc: table): table)? 将玩家存档投影转为名片摘要表
---@field rpc table? 可选 RPC 依赖注入

---@class game.ProfileCache
local ProfileCache = {}

---@param doc table
---@return table
local function default_extract(doc)
    return {
        player_id = doc.player_id,
        name = doc.name or "",
        created_at = doc.created_at or 0,
        last_login_at = doc.last_login_at or 0,
    }
end

---@param rpc table
---@param addr any
---@param cmd string
---@param ... any
---@return integer code
---@return any res
local function call_redis(rpc, addr, cmd, ...)
    if type(rpc.call_timeout) == "function" then
        return rpc.call_timeout(addr, DEFAULT_RPC_TIMEOUT_TICKS, cmd, ...)
    end
    return rpc.call(addr, cmd, ...)
end

---批量读取离线/在线玩家名片（Redis `MGET` 命中直返；未命中按 `player_id` 唯一索引 `$in` 回源 MongoDB 并以 `MSETEX` 异步回填）。
---Redis 不可用或清库时自动全量回源 MongoDB，业务无感知降级。
---@param player_ids string[]
---@param opts game.ProfileCacheOptions?
---@return table<string, table> profiles_by_id
function ProfileCache.get_many(player_ids, opts)
    assert(type(player_ids) == "table", "player_ids 必须是字符串数组")
    local o = type(opts) == "table" and opts or {}
    local rpc = o.rpc or require("network.rpc")
    local redis_addr = o.redis_addr or DEFAULT_REDIS_ADDR
    local db_addr = o.db_addr or DEFAULT_DB_ADDR
    local players_col = o.players_collection or DEFAULT_PLAYERS_COL
    local key_prefix = o.key_prefix or DEFAULT_KEY_PREFIX
    local ttl_sec = o.ttl_sec or DEFAULT_TTL_SEC
    local projection = o.projection or DEFAULT_PROJECTION
    local extract_fn = o.extract_fn or default_extract

    local unique_ids = {}
    local keys = {}
    local seen = {}
    for i = 1, #player_ids do
        local pid = player_ids[i]
        if type(pid) == "string" and pid ~= "" and not seen[pid] then
            seen[pid] = true
            unique_ids[#unique_ids + 1] = pid
            keys[#keys + 1] = key_prefix .. pid
        end
    end
    if #unique_ids == 0 then
        return {}
    end

    ---@type table<string, table>
    local result = {}
    local missed_ids = {}

    local r_code, cached_list = call_redis(rpc, redis_addr, "mget", keys)
    if r_code == base_error.succ and type(cached_list) == "table" then
        for i = 1, #unique_ids do
            local pid = unique_ids[i]
            local raw = cached_list[i]
            local parsed = type(raw) == "string" and cjson.decode(raw) or nil
            if type(parsed) == "table" then
                result[pid] = parsed
            else
                missed_ids[#missed_ids + 1] = pid
            end
        end
    else
        -- Redis 不可用时无缝降级回源 MongoDB。
        missed_ids = unique_ids
    end

    if #missed_ids == 0 then
        return result
    end

    local db_code, rows = rpc.call(db_addr, "find", players_col, {
        player_id = { ["$in"] = missed_ids },
    }, {
        projection = projection,
        limit = #missed_ids,
    })
    assert(db_code == base_error.succ, "回源查询玩家名片失败 code=" .. tostring(db_code))

    local to_cache = {}
    local has_cache_write = false
    if type(rows) == "table" then
        for i = 1, #rows do
            local doc = rows[i]
            if type(doc) == "table" and type(doc.player_id) == "string" and doc.player_id ~= "" then
                local summary = extract_fn(doc)
                result[doc.player_id] = summary
                local encoded = cjson.encode(summary)
                if type(encoded) == "string" then
                    to_cache[key_prefix .. doc.player_id] = encoded
                    has_cache_write = true
                end
            end
        end
    end

    if has_cache_write and type(rpc.send) == "function" then
        rpc.send(redis_addr, "msetex", to_cache, ttl_sec)
    end
    return result
end

---读取单个玩家名片。
---@param player_id string
---@param opts game.ProfileCacheOptions?
---@return table?
function ProfileCache.get(player_id, opts)
    assert(type(player_id) == "string" and player_id ~= "", "player_id 必须是非空字符串")
    local map = ProfileCache.get_many({ player_id }, opts)
    return map[player_id]
end

---主动写入或刷新单个玩家名片缓存（例如登录、改名、升级后异步调用，非阻塞）。
---@param player_id string
---@param profile table
---@param opts game.ProfileCacheOptions?
---@return boolean
function ProfileCache.set(player_id, profile, opts)
    assert(type(player_id) == "string" and player_id ~= "", "player_id 必须是非空字符串")
    assert(type(profile) == "table", "profile 必须是 table")
    local o = type(opts) == "table" and opts or {}
    local rpc = o.rpc or require("network.rpc")
    local redis_addr = o.redis_addr or DEFAULT_REDIS_ADDR
    local key_prefix = o.key_prefix or DEFAULT_KEY_PREFIX
    local ttl_sec = o.ttl_sec or DEFAULT_TTL_SEC

    local encoded = cjson.encode(profile)
    if type(encoded) ~= "string" then
        return false
    end
    if type(rpc.send) == "function" then
        rpc.send(redis_addr, "setex", key_prefix .. player_id, ttl_sec, encoded)
        return true
    end
    local code = call_redis(rpc, redis_addr, "setex", key_prefix .. player_id, ttl_sec, encoded)
    return code == base_error.succ
end

---失效单个玩家名片缓存。
---@param player_id string
---@param opts game.ProfileCacheOptions?
function ProfileCache.invalidate(player_id, opts)
    assert(type(player_id) == "string" and player_id ~= "", "player_id 必须是非空字符串")
    local o = type(opts) == "table" and opts or {}
    local rpc = o.rpc or require("network.rpc")
    local redis_addr = o.redis_addr or DEFAULT_REDIS_ADDR
    local key_prefix = o.key_prefix or DEFAULT_KEY_PREFIX
    if type(rpc.send) == "function" then
        rpc.send(redis_addr, "del", key_prefix .. player_id)
    else
        call_redis(rpc, redis_addr, "del", key_prefix .. player_id)
    end
end

return ProfileCache
