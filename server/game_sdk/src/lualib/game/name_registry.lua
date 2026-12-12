local base_error = require("base_error")
local Text = require("game.text")
local audit = require("game.audit")

local DEFAULT_REDIS_ADDR = ".redis"
local DEFAULT_DB_ADDR = ".database"
local DEFAULT_CACHE_KEY = "names:used"
local DEFAULT_PLAYERS_COL = "players"
local DEFAULT_RPC_TIMEOUT_TICKS = 300

---@class game.NameRegistryOptions
---@field text_opts game.TextValidateOptions? 文本格式校验选项（默认 `charset = "name", min_width = 2, max_width = 16`）
---@field censor_opts game.TextCensorOptions? 可选外部敏感词审核配置（放队列外执行）
---@field precheck_fn (fun(): boolean, string?)? 前置只读资源检查（如查改名卡余额，绝不扣费）
---@field commit_fn fun(new_name: string): boolean, string? 在玩家 `keyed_queue` 内执行最终复检、扣改名卡与更新内存 `player.name`
---@field rollback_fn (fun())? 若 `commit_fn` 后立即 `$set` 落盘 `players.name` 撞唯一索引或失败时执行回滚（退回改名卡与内存旧名）
---@field old_name string? 原角色名（成功改名后如 `release_old_name == true` 可选从缓存移除）
---@field release_old_name boolean? 改名成功后是否从 Redis 缓存释放旧名（默认 `false`）
---@field cache_key string? Redis Set 键名（默认 `"names:used"`）
---@field redis_addr any? 默认 `".redis"`
---@field db_addr any? 默认 `".database"`
---@field players_collection string? 默认 `"players"`
---@field rpc table? 可选 RPC 依赖注入
---@field skip_db_persist boolean? 若 `commit_fn` 自行处理 `$set players.name` 可设 `true`（默认由本模块立即落盘 `players.name`）

---@class game.NameRegistry
local NameRegistry = {}

---四步缓存式唯一改名流程（无额外 `pending` 落盘表、启动 0 全表扫描、资源消耗放最后）：
---1. **合规/外部敏感词/只读前置验卡放最前**（均在玩家 `keyed_queue` 外，不扣资源）；
---2. **Redis `SADD` 纯缓存占坑**（多节点防并发重名；Redis 不可用时平滑回源 MongoDB）；
---3. **缓存未命中按 `players.name` 部分唯一索引点查 MongoDB**（零全表扫描；命中则直接留在 Redis 缓存热起并拒绝）；
---4. **最后提交**：调用 `commit_fn`（在玩家串行队列内复检并扣改名卡 + 改 `player.name`）并立即 `$set` 落盘 `players.name`（撞唯一索引则自动触发 `rollback_fn` 绝不扣卡）。
---@param player_id string
---@param new_name string
---@param opts game.NameRegistryOptions
---@return boolean ok
---@return string? err
function NameRegistry.rename(player_id, new_name, opts)
    assert(type(player_id) == "string" and player_id ~= "", "player_id 必须是非空字符串")
    assert(type(opts) == "table", "opts 必须是 table")
    assert(type(opts.commit_fn) == "function", "name_registry 缺少 opts.commit_fn")

    -- Step 1: 文本合规校验 -> 前置只读验卡 -> 外部 HTTP 敏感词审核（全程不扣资源、不锁队列）
    local text_opts = opts.text_opts or {
        charset = "name",
        min_width = 2,
        max_width = 16,
    }
    local valid_ok, valid_err = Text.validate(new_name, text_opts)
    if not valid_ok then
        return false, valid_err
    end

    if type(opts.old_name) == "string" and opts.old_name == new_name then
        return false, "same_name"
    end

    if type(opts.precheck_fn) == "function" then
        local pre_ok, pre_err = opts.precheck_fn()
        if not pre_ok then
            return false, tostring(pre_err or "precheck_failed")
        end
    end

    if type(opts.censor_opts) == "table" then
        local censor_opts = table.deep_copy(opts.censor_opts)
        censor_opts.scene = censor_opts.scene or "nickname"
        censor_opts.player_id = censor_opts.player_id or player_id
        local allowed, censor_err = Text.check_censor(new_name, censor_opts)
        if not allowed then
            return false, tostring(censor_err or "sensitive_name")
        end
    end

    local rpc = opts.rpc or require("network.rpc")
    local redis_addr = opts.redis_addr or DEFAULT_REDIS_ADDR
    local db_addr = opts.db_addr or DEFAULT_DB_ADDR
    local cache_key = opts.cache_key or DEFAULT_CACHE_KEY
    local players_col = opts.players_collection or DEFAULT_PLAYERS_COL

    -- Step 2: Redis SADD 纯缓存占坑（不落盘；仅在非重名冲突失败时顺手 SREM 释放，异常崩溃后重启/清缓存自然恢复）
    local sadd_code, sadd_added
    if type(rpc.call_timeout) == "function" then
        sadd_code, sadd_added = rpc.call_timeout(redis_addr, DEFAULT_RPC_TIMEOUT_TICKS, "sadd", cache_key, new_name)
    else
        sadd_code, sadd_added = rpc.call(redis_addr, "sadd", cache_key, new_name)
    end
    local claimed_in_redis = false
    if sadd_code == base_error.succ then
        if sadd_added == 0 then
            return false, "name_taken"
        end
        claimed_in_redis = true
    end

    local function release_claimed_in_redis()
        if claimed_in_redis then
            claimed_in_redis = false
            if type(rpc.send) == "function" then
                rpc.send(redis_addr, "srem", cache_key, new_name)
            end
        end
    end

    -- Step 3: 缓存未命中或 Redis 抖动 -> 走 players.name 部分唯一索引点查 MongoDB（启动 0 全表扫描）
    local find_code, existing = rpc.call(db_addr, "find_one", players_col, { name = new_name }, { player_id = 1 })
    if find_code ~= base_error.succ then
        release_claimed_in_redis()
        return false, "name_lookup_failed"
    end
    if type(existing) == "table" then
        if existing.player_id == player_id then
            return false, "same_name"
        end
        -- 保留 new_name 在 Redis 集合中自然预热缓存，后续同名请求不再打 DB。
        return false, "name_taken"
    end

    -- Step 4: 最后入队复检扣卡、改名并立即 $set 落盘 players.name（唯一索引终极兜底）
    local commit_ok, commit_err = opts.commit_fn(new_name)
    if not commit_ok then
        release_claimed_in_redis()
        return false, tostring(commit_err or "commit_failed")
    end

    if opts.skip_db_persist ~= true then
        local upd_code, matched = rpc.call_no_timeout(
            db_addr,
            "update_fields",
            players_col,
            { player_id = player_id },
            { name = new_name },
            { upsert = false }
        )
        if upd_code ~= base_error.succ or matched ~= 1 then
            if type(opts.rollback_fn) == "function" then
                pcall(opts.rollback_fn)
            end
            if upd_code == base_error.call_fail then
                -- 撞 MongoDB 唯一索引说明已被他人占用，保留在 Redis 缓存挡住后续请求。
                return false, "name_taken"
            end
            release_claimed_in_redis()
            return false, "persist_name_failed"
        end
    end

    if opts.release_old_name == true and type(opts.old_name) == "string" and opts.old_name ~= "" then
        if type(rpc.send) == "function" then
            rpc.send(redis_addr, "srem", cache_key, opts.old_name)
        end
    end

    audit.emit("player_rename", {
        player_id = player_id,
        old_name = opts.old_name or "",
        new_name = new_name,
    })
    return true, nil
end

return NameRegistry
