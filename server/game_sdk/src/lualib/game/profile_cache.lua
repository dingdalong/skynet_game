local base_error = require("base_error")
local cjson = require("cjson.safe")
local alert = require("game.alert")

local DEFAULT_REDIS_ADDR = ".redis"
local DEFAULT_DB_ADDR = ".database"
local DEFAULT_PLAYERS_COL = "players"
local DEFAULT_KEY_PREFIX = "profile:"
local DEFAULT_TTL_SEC = 300
local DEFAULT_RPC_TIMEOUT_TICKS = 300
local DEFAULT_MAX_IDS = 100
local DEFAULT_BATCH_SIZE = 50
local DEFAULT_MAX_BACKFILL = 50
local DEFAULT_MAX_DB_FALLBACK = 50

local DEFAULT_PROJECTION = {
    _id = 0,
    player_id = 1,
    ["data.name"] = 1,
    ["data.created_at"] = 1,
    ["data.last_login_at"] = 1,
}

---@class game.ProfileCacheOptions
---@field redis_addr any? 默认 `".redis"`
---@field db_addr any? 默认 `".database"`
---@field players_collection string? 默认 `"players"`
---@field key_prefix string? 默认 `"profile:"`
---@field ttl_sec integer? Redis 缓存 TTL 秒数（默认 `300`）
---@field max_ids integer? 单次 `get_many` 允许的最大去重玩家数（默认 `100`）
---@field batch_size integer? 单批 Redis `MGET`/`MSETEX` 与 MongoDB `$in` 分片上限（默认 `50`）
---@field max_backfill integer? 单次 `get_many` 回填 Redis 的最大条数（默认 `50`）
---@field max_db_fallback integer? Redis 故障降级时单次 `get_many` 最多回源 MongoDB 的条数（默认 `50`）
---@field projection table? MongoDB 回源投影字段
---@field extract_fn (fun(doc: table): table)? 将玩家存档投影转为名片摘要表
---@field rpc table? 可选 RPC 依赖注入
---@field alert_mod table? 可选告警模块依赖注入

---@class game.ProfileCache
---@field DEFAULT_MAX_IDS integer
---@field DEFAULT_BATCH_SIZE integer
---@field DEFAULT_MAX_BACKFILL integer
---@field DEFAULT_MAX_DB_FALLBACK integer
local ProfileCache = {
    DEFAULT_MAX_IDS = DEFAULT_MAX_IDS,
    DEFAULT_BATCH_SIZE = DEFAULT_BATCH_SIZE,
    DEFAULT_MAX_BACKFILL = DEFAULT_MAX_BACKFILL,
    DEFAULT_MAX_DB_FALLBACK = DEFAULT_MAX_DB_FALLBACK,
}

---@param doc table
---@return table
local function default_extract(doc)
    local data = type(doc.data) == "table" and doc.data or {}
    return {
        player_id = doc.player_id,
        name = data.name or "",
        created_at = data.created_at or 0,
        last_login_at = data.last_login_at or 0,
    }
end

---@param val any
---@param default_val integer
---@param min_val integer
---@param label string
---@return integer
local function resolve_int_opt(val, default_val, min_val, label)
    if val == nil then
        return default_val
    end
    assert(
        type(val) == "number" and math.type(val) == "integer" and val >= min_val,
        string.format("%s 必须是 >= %d 的整数", label, min_val)
    )
    return val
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

---批量读取离线/在线玩家名片（按 `batch_size` 分片执行 Redis `MGET` 与 MongoDB `$in` 回源，并限量 `MSETEX` 异步回填）。
---Redis 异常时上报去重告警、停止继续向故障 Redis 发起读/回填，并按 `max_db_fallback` 限量降级回源 MongoDB；
---MongoDB 回源失败时同样告警并保留已命中缓存结果，不拖垮数据库或业务调用方。
---@param player_ids string[]
---@param opts game.ProfileCacheOptions?
---@return table<string, table> profiles_by_id
---@return string? err
function ProfileCache.get_many(player_ids, opts)
    assert(type(player_ids) == "table", "player_ids 必须是字符串数组")
    local o = type(opts) == "table" and opts or {}
    local rpc = o.rpc or require("network.rpc")
    local alert_mod = o.alert_mod or alert
    local redis_addr = o.redis_addr or DEFAULT_REDIS_ADDR
    local db_addr = o.db_addr or DEFAULT_DB_ADDR
    local players_col = o.players_collection or DEFAULT_PLAYERS_COL
    local key_prefix = o.key_prefix or DEFAULT_KEY_PREFIX
    local ttl_sec = resolve_int_opt(o.ttl_sec, DEFAULT_TTL_SEC, 1, "ttl_sec")
    local max_ids = resolve_int_opt(o.max_ids, DEFAULT_MAX_IDS, 1, "max_ids")
    local batch_size = resolve_int_opt(o.batch_size, DEFAULT_BATCH_SIZE, 1, "batch_size")
    local max_backfill = resolve_int_opt(o.max_backfill, DEFAULT_MAX_BACKFILL, 0, "max_backfill")
    local max_db_fallback = resolve_int_opt(o.max_db_fallback, DEFAULT_MAX_DB_FALLBACK, 0, "max_db_fallback")
    local projection = o.projection or DEFAULT_PROJECTION
    local extract_fn = o.extract_fn or default_extract

    local unique_ids = {}
    local seen = {}
    for i = 1, #player_ids do
        local pid = player_ids[i]
        if type(pid) == "string" and pid ~= "" and not seen[pid] then
            seen[pid] = true
            unique_ids[#unique_ids + 1] = pid
        end
    end
    if #unique_ids == 0 then
        return {}, nil
    end
    assert(
        #unique_ids <= max_ids,
        string.format("单次名片查询玩家数超过上限 %d: %d", max_ids, #unique_ids)
    )

    ---@type table<string, table>
    local result = {}
    local missed_ids = {}
    local redis_ok = true

    for start_i = 1, #unique_ids, batch_size do
        local end_i = math.min(start_i + batch_size - 1, #unique_ids)
        local key_chunk = {}
        for i = start_i, end_i do
            key_chunk[#key_chunk + 1] = key_prefix .. unique_ids[i]
        end

        local r_code, cached_list = call_redis(rpc, redis_addr, "mget", key_chunk)
        if r_code == base_error.succ and type(cached_list) == "table" then
            for offset = 1, #key_chunk do
                local pid = unique_ids[start_i + offset - 1]
                local raw = cached_list[offset]
                local parsed = type(raw) == "string" and cjson.decode(raw) or nil
                if type(parsed) == "table" then
                    result[pid] = parsed
                else
                    missed_ids[#missed_ids + 1] = pid
                end
            end
        else
            redis_ok = false
            alert_mod.emit("profile_cache", "redis_mget_failed", "code=" .. tostring(r_code), {
                total = #unique_ids,
                remaining = #unique_ids - start_i + 1,
            })
            for i = start_i, #unique_ids do
                missed_ids[#missed_ids + 1] = unique_ids[i]
            end
            break
        end
    end

    if #missed_ids == 0 then
        return result, nil
    end

    local fallback_limit = #missed_ids
    if not redis_ok and fallback_limit > max_db_fallback then
        alert_mod.emit("profile_cache", "redis_degraded_truncated", "missed_exceeds_db_fallback_cap", {
            missed = #missed_ids,
            cap = max_db_fallback,
        })
        fallback_limit = max_db_fallback
    end

    local db_err = nil
    local backfilled = 0
    for start_i = 1, fallback_limit, batch_size do
        local end_i = math.min(start_i + batch_size - 1, fallback_limit)
        local id_chunk = {}
        for i = start_i, end_i do
            id_chunk[#id_chunk + 1] = missed_ids[i]
        end

        local db_code, rows = rpc.call(db_addr, "find", players_col, {
            player_id = { ["$in"] = id_chunk },
        }, {
            projection = projection,
            limit = #id_chunk,
        })
        if db_code ~= base_error.succ then
            db_err = "db_find_failed: code=" .. tostring(db_code)
            alert_mod.emit("profile_cache", "db_find_failed", db_err, {
                batch_size = #id_chunk,
                redis_ok = redis_ok,
            })
            break
        end

        local to_cache = nil
        local can_backfill = redis_ok and backfilled < max_backfill and type(rpc.send) == "function"
        if type(rows) == "table" then
            for i = 1, #rows do
                local doc = rows[i]
                if type(doc) == "table" and type(doc.player_id) == "string" and doc.player_id ~= "" then
                    local summary = extract_fn(doc)
                    result[doc.player_id] = summary
                    if can_backfill and backfilled < max_backfill then
                        local encoded = cjson.encode(summary)
                        if type(encoded) == "string" then
                            if to_cache == nil then
                                to_cache = {}
                            end
                            to_cache[key_prefix .. doc.player_id] = encoded
                            backfilled = backfilled + 1
                        end
                    end
                end
            end
        end

        if to_cache ~= nil then
            rpc.send(redis_addr, "msetex", to_cache, ttl_sec)
        end
    end

    return result, db_err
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
