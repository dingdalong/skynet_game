local skynet = require("skynet")
local class = require("class")
local bson = require("bson")
local log = require("log")
local Metrics = require("helper.metrics")
local Base = require("database.base")
local alert = require("game.alert")

local WRITE_CONCERN = { w = 1, j = true }
local DEFAULT_MAX_PENDING_PLAYERS = 20000
local DEFAULT_MAX_PENDING_BATCHES = 50000
local DEFAULT_MAX_PENDING_BYTES = 128 * 1024 * 1024
local DEFAULT_RETRY_BASE_SEC = 0.5
local DEFAULT_RETRY_MAX_SEC = 3.0
local DEFAULT_WAIT_COMMIT_TIMEOUT_SEC = 10
local DEFAULT_SHUTDOWN_LOG_INTERVAL_SEC = 2
local DUPLICATE_KEY_CODE = 11000

-- MongoDB 可恢复的瞬态故障错误码（网络抖动、主从切换、关闭中、写关注超时等）
local RECOVERABLE_MONGO_CODES = {
    [6] = true,     -- HostUnreachable
    [7] = true,     -- HostNotFound
    [64] = true,    -- WriteConcernFailed
    [89] = true,    -- NetworkTimeout
    [91] = true,    -- ShutdownInProgress
    [189] = true,   -- PrimarySteppedDown
    [262] = true,   -- ExceededTimeLimit
    [9001] = true,  -- SocketException
    [10107] = true, -- NotWritablePrimary
    [11600] = true, -- InterruptedAtShutdown
    [11602] = true, -- InterruptedDueToReplStateChange
    [13435] = true, -- NotPrimaryNoSecondaryOk
    [13436] = true, -- NotPrimaryOrSecondary
}

local WRITER_GUARD_MT = {
    __close = function(guard)
        guard.db:_on_writer_exit(guard.player_id, guard.queue)
    end,
}

local LOADING_GUARD_MT = {
    __close = function(guard)
        local active = guard.db.loading_players[guard.player_id]
        if active ~= nil then
            active[guard.token] = nil
            if next(active) == nil then
                guard.db.loading_players[guard.player_id] = nil
            end
        end
    end,
}

---@class game_sdk.SaveWaiter
---@field co thread
---@field done boolean
---@field result table?
---@field next game_sdk.SaveWaiter?

---@class game_sdk.PlayerWriteBatch
---@field seq integer 由 Player 分配的单玩家单调写序号（重试保持不变）
---@field encoded any 预编码的完整 MongoDB update entry BSON 对象（重试复用，不重复编码）
---@field bytes integer BSON 编码字节数
---@field enqueued_at number 入队单调秒级时间戳
---@field attempts integer 已尝试写入次数
---@field conflict_reject boolean 遇 E11000 唯一索引冲突时直接拒绝并移除，不隔离队列
---@field no_retry boolean 禁止进入故障重试队列（仅尝试一次，如改名）
---@field waiter game_sdk.SaveWaiter? 等待本批完成的协程链表头

---@class game_sdk.PlayerWriteQueue
---@field player_id string
---@field batches table<integer, game_sdk.PlayerWriteBatch>
---@field head integer
---@field tail integer
---@field writing boolean
---@field isolated boolean
---@field isolated_error string?
---@field last_error string?

---@class game_sdk.Database: database.Base
---@field new fun(self: game_sdk.Database): game_sdk.Database
---@field enforce_known_collections boolean dev 环境下是否拒绝写入未登记集合
---@field pending table<string, game_sdk.PlayerWriteQueue> 按 player_id 维护的待写队列
---@field loading_players table<string, table<table, boolean>> 正在执行 find_one 的玩家读盘登记表
---@field pending_player_count integer 待写玩家数（含被隔离队列）
---@field pending_batch_count integer 待写增量批次数
---@field pending_bytes integer 待写数据估算总字节数
---@field isolated_player_count integer 确定性错误隔离的玩家数
---@field write_failures { recoverable: integer, deterministic: integer, rejected: integer }
---@field max_pending_players integer
---@field max_pending_batches integer
---@field max_pending_bytes integer
---@field retry_base_sec number
---@field retry_max_sec number
---@field wait_commit_timeout_sec number
---@field shutdown_log_interval_sec number
---@field closing boolean
local Database = setmetatable(class(), { __index = Base })

Database.initial_collection = "players"

Database.known_collections = {
    players = true,
    accounts = true,
    counters = true,
    pending_ops = true,
    server_meta = true,
    mails = true,
    orders = true,
}

Database.collection_order = {
    "players",
    "accounts",
    "counters",
    "pending_ops",
    "server_meta",
    "mails",
    "orders",
}

Database.commands = setmetatable({
    update_many_fields = true,
    load_player = true,
    save_player = true,
    flush_player = true,
}, { __index = Base.commands })

---统一构造对外返回结果，严格区分「Database 是否接管 (`accepted`)」与「MongoDB 是否确认落库 (`committed`)」。
---@param accepted boolean
---@param committed boolean
---@param status "committed"|"accepted"|"rejected"|"failed"|"unknown"
---@param reason string?
---@param err string?
---@param code integer?
---@return { ok: boolean, accepted: boolean, committed: boolean, status: string, reason?: string, error?: string, code?: integer }
local function make_result(accepted, committed, status, reason, err, code)
    return {
        ok = status == "committed" or status == "accepted",
        accepted = accepted,
        committed = committed,
        status = status,
        reason = reason,
        error = err,
        code = code,
    }
end

---@param update any
---@return boolean ok
---@return string? err
local function validate_player_update(update)
    if type(update) ~= "table" or next(update) == nil then
        return false, "update 必须是非空 table"
    end
    local has_op = false
    for op, payload in pairs(update) do
        if op ~= "$set" and op ~= "$unset" then
            return false, "仅允许 $set / $unset 操作符: " .. tostring(op)
        end
        if type(payload) ~= "table" or next(payload) == nil then
            return false, "操作符内容必须是非空 table: " .. op
        end
        if payload._save_seq ~= nil then
            return false, "禁止业务层直接写入内部字段 _save_seq"
        end
        has_op = true
    end
    if not has_op then
        return false, "update 内容不能为空"
    end
    return true, nil
end

---@param encoded any
---@return integer
local function estimate_bson_bytes(encoded)
    if type(encoded) == "string" then
        return #encoded
    end
    local ok_len, len = pcall(function()
        return #encoded
    end)
    if ok_len and type(len) == "number" and len > 0 then
        return len
    end
    return 64
end

---@param batch game_sdk.PlayerWriteBatch
---@param waiter game_sdk.SaveWaiter
local function attach_waiter(batch, waiter)
    waiter.next = batch.waiter
    batch.waiter = waiter
end

---@param head game_sdk.SaveWaiter?
---@param result table
local function notify_waiters(head, result)
    local w = head
    while w ~= nil do
        local nxt = w.next
        w.next = nil
        if not w.done then
            w.done = true
            w.result = result
            skynet.wakeup(w.co)
        end
        w = nxt
    end
end

---@param waiter game_sdk.SaveWaiter
---@param timeout_sec number
local function await_waiter(waiter, timeout_sec)
    if waiter.done then
        return
    end
    local timeout_ticks = math.max(1, math.floor(timeout_sec * 100))
    skynet.timeout(timeout_ticks, function()
        if not waiter.done then
            waiter.done = true
            skynet.wakeup(waiter.co)
        end
    end)
    if not waiter.done then
        skynet.wait(waiter.co)
    end
end

function Database:ctor()
    Base.ctor(self)
    self.enforce_known_collections = false
    self.pending = {}
    self.loading_players = {}
    self.pending_player_count = 0
    self.pending_batch_count = 0
    self.pending_bytes = 0
    self.isolated_player_count = 0
    self.write_failures = {
        recoverable = 0,
        deterministic = 0,
        rejected = 0,
    }
    self.max_pending_players = DEFAULT_MAX_PENDING_PLAYERS
    self.max_pending_batches = DEFAULT_MAX_PENDING_BATCHES
    self.max_pending_bytes = DEFAULT_MAX_PENDING_BYTES
    self.retry_base_sec = DEFAULT_RETRY_BASE_SEC
    self.retry_max_sec = DEFAULT_RETRY_MAX_SEC
    self.wait_commit_timeout_sec = DEFAULT_WAIT_COMMIT_TIMEOUT_SEC
    self.shutdown_log_interval_sec = DEFAULT_SHUTDOWN_LOG_INTERVAL_SEC
    self.closing = false
end

---@return number
function Database:_monotonic_sec()
    return skynet.now() / 100
end

---@param player_id string
function Database:_mark_loads_interleaved(player_id)
    local active = self.loading_players[player_id]
    if active ~= nil then
        for token in pairs(active) do
            token.interleaved = true
        end
    end
end

---@return integer
function Database:_retryable_pending_players()
    local count = self.pending_player_count - self.isolated_player_count
    return count > 0 and count or 0
end

---@return number oldest_wait_sec
---@return string? sample_error
function Database:_collect_pending_summary()
    local now = self:_monotonic_sec()
    local oldest_wait = 0
    local sample_error = nil
    for _, queue in pairs(self.pending) do
        local head_batch = queue.batches[queue.head]
        if head_batch ~= nil then
            local wait_sec = now - head_batch.enqueued_at
            if wait_sec > oldest_wait then
                oldest_wait = wait_sec
            end
        end
        if sample_error == nil and queue.last_error ~= nil then
            sample_error = queue.last_error
        end
    end
    return oldest_wait, sample_error
end

function Database:_report_pending()
    local oldest_wait, sample_err = self:_collect_pending_summary()
    local retryable_players = self:_retryable_pending_players()
    local msg = string.format(
        "关服排空等待待写存档落库 pending_players=%d pending_batches=%d pending_bytes=%d oldest_wait=%.1fs err=%s",
        retryable_players,
        self.pending_batch_count,
        self.pending_bytes,
        oldest_wait,
        tostring(sample_err or "draining")
    )
    log.warn("database", "shutdown_drain_waiting", "%s", msg)
    alert.emit("database", "shutdown_drain_waiting", msg, {
        pending_players = retryable_players,
        pending_batches = self.pending_batch_count,
        pending_bytes = self.pending_bytes,
        oldest_wait_seconds = oldest_wait,
    })
end

function Database:init()
    Base.init(self)
    alert.install()

    local cfg = require("etc.cfg")
    self.enforce_known_collections = type(cfg) == "table"
        and type(cfg.runtime) == "table"
        and cfg.runtime.env == "dev"

    for index = 1, #self.collection_order do
        local name = self.collection_order[index]
        if name ~= self.initial_collection then
            self:ensure_collection(self.db, name)
        end
    end

    self:ensure_indexes("players", {
        { key = { { "player_id", 1 } }, name = "player_id", unique = true },
        {
            key = { { "name", 1 } },
            name = "name_partial_unique",
            unique = true,
            partialFilterExpression = { name = { ["$type"] = "string" } },
        },
    })
    self:ensure_indexes("accounts", {
        { key = { { "account", 1 } },   name = "account",   unique = true },
        { key = { { "player_id", 1 } }, name = "player_id", unique = true },
    })
    self:ensure_indexes("pending_ops", {
        {
            key = { { "player_id", 1 }, { "status", 1 }, { "created_at", 1 }, { "_id", 1 } },
            name = "player_status_created",
        },
        { key = { { "status", 1 }, { "claimed_at", 1 } }, name = "status_claimed_at" },
        { key = { { "expire_at", 1 } },                   name = "expire_at_ttl",    expireAfterSeconds = 0 },
    })
    self:ensure_indexes("mails", {
        {
            key = { { "player_id", 1 }, { "created_at", -1 }, { "_id", -1 } },
            name = "player_created",
        },
        { key = { { "expire_at", 1 } }, name = "expire_at_ttl", expireAfterSeconds = 0 },
    })
    self:ensure_indexes("orders", {
        { key = { { "player_id", 1 }, { "created_at", -1 } }, name = "player_created" },
        { key = { { "status", 1 }, { "claimed_at", 1 } },     name = "status_claimed_at" },
    })
end

---@param collection string
function Database:_assert_writable_collection(collection)
    if self.enforce_known_collections then
        assert(
            self.known_collections[collection] == true,
            "dev 环境禁止写入未登记的数据库集合: " .. tostring(collection)
        )
    end
end

---@param command string
---@param collection string
---@param field string
---@param entry table
---@return integer
---@return integer?
function Database:write(command, collection, field, entry)
    self:_assert_writable_collection(collection)
    return Base.write(self, command, collection, field, entry)
end

---@param context base.CommandContext
---@param collection string
---@param document table
---@return integer
function Database:insert(context, collection, document)
    if
        collection == "players"
        and type(document) == "table"
        and type(document.player_id) == "string"
        and document.player_id ~= ""
    then
        self:_mark_loads_interleaved(document.player_id)
        if document._save_seq == nil then
            local doc_copy = {}
            for k, v in pairs(document) do
                doc_copy[k] = v
            end
            doc_copy._save_seq = 0
            return Base.insert(self, context, collection, doc_copy)
        end
    end
    return Base.insert(self, context, collection, document)
end

---@param context base.CommandContext
---@param collection string
---@param opts database.FindAndModifyOptions
---@return table? document
---@return table? last_error_object
function Database:find_and_modify(context, collection, opts)
    self:_assert_writable_collection(collection)
    return Base.find_and_modify(self, context, collection, opts)
end

---按非空过滤条件批量更新匹配文档字段（`multi = true, upsert = false`），用于收件箱批量标记终态。
---@param _ base.CommandContext
---@param collection string
---@param filter table
---@param fields table
---@return integer matched
---@return integer? modified
function Database:update_many_fields(_, collection, filter, fields)
    assert(type(collection) == "string" and collection ~= "", "集合名必须是非空字符串")
    assert(type(filter) == "table" and next(filter) ~= nil, "update_many_fields 过滤条件必须是非空 table")
    assert(type(fields) == "table" and next(fields) ~= nil, "update_many_fields 更新字段必须是非空 table")
    return self:write("update", collection, "updates", {
        q = filter,
        u = { ["$set"] = fields },
        upsert = false,
        multi = true,
    })
end

---读取玩家存档（读取保护：只要该玩家存在在途/排队/故障积压、已隔离待写，或读盘期间出现并发写盘，一律返回 `busy`）。
---@param context base.CommandContext
---@param player_id string
---@return { ok: boolean, status: "ok"|"busy"|"unavailable", doc?: table, reason?: string, error?: string }
function Database:load_player(context, player_id)
    assert(type(player_id) == "string" and player_id ~= "", "load_player player_id 必须是非空字符串")
    local existing = self.pending[player_id]
    if existing ~= nil then
        return {
            ok = false,
            status = "busy",
            reason = existing.isolated and "isolated" or "pending_write",
        }
    end

    if self.db == nil then
        return {
            ok = false,
            status = "unavailable",
            error = "database not connected",
        }
    end

    local token = { interleaved = false }
    local active = self.loading_players[player_id]
    if active == nil then
        active = {}
        self.loading_players[player_id] = active
    end
    active[token] = true
    local _load_guard <close> = setmetatable({ db = self, player_id = player_id, token = token }, LOADING_GUARD_MT)
    local _ = _load_guard

    local ok_find, doc = pcall(self.find_one, self, context, "players", { player_id = player_id })
    if not ok_find then
        return {
            ok = false,
            status = "unavailable",
            error = tostring(doc),
        }
    end

    -- 读盘让出期间若出现新写入（哪怕已经迅速写完清空 pending），一律返回 busy，避免加载陈旧文档与旧 _save_seq。
    local after = self.pending[player_id]
    if after ~= nil then
        return {
            ok = false,
            status = "busy",
            reason = after.isolated and "isolated" or "pending_write",
        }
    end
    if token.interleaved then
        return {
            ok = false,
            status = "busy",
            reason = "concurrent_write",
        }
    end

    return {
        ok = true,
        status = "ok",
        doc = doc,
    }
end

---@param queue game_sdk.PlayerWriteQueue
---@return game_sdk.PlayerWriteBatch?
function Database:_pop_batch(queue)
    local head = queue.head
    if head > queue.tail then
        return nil
    end
    local batch = queue.batches[head]
    queue.batches[head] = nil
    head = head + 1
    if head > queue.tail then
        queue.head = 1
        queue.tail = 0
    else
        queue.head = head
    end
    self.pending_batch_count = self.pending_batch_count - 1
    self.pending_bytes = self.pending_bytes - batch.bytes
    if self.pending_bytes < 0 then
        self.pending_bytes = 0
    end
    return batch
end

---@param batch game_sdk.PlayerWriteBatch
---@return "ok"|"conflict"|"recoverable"|"deterministic" outcome
---@return string? err_msg
---@return integer? err_code
---@return boolean maybe_sent
function Database:_execute_player_batch(batch)
    if self.db == nil then
        return "recoverable", "db_not_connected", nil, false
    end

    batch.attempts = batch.attempts + 1
    local ok_cmd, reply = pcall(
        self.db.runCommand,
        self.db,
        "update",
        "players",
        "updates",
        { batch.encoded },
        "writeConcern",
        WRITE_CONCERN
    )
    if not ok_cmd then
        return "recoverable", tostring(reply), nil, true
    end
    if type(reply) ~= "table" then
        return "recoverable", "invalid_mongo_reply", nil, true
    end

    local write_err = reply.writeErrors and reply.writeErrors[1] or nil
    if write_err ~= nil then
        local code = write_err.code
        if code == DUPLICATE_KEY_CODE and batch.conflict_reject then
            return "conflict", "duplicate_key", code, false
        end
        if RECOVERABLE_MONGO_CODES[code] then
            return "recoverable", "mongo_write_error code=" .. tostring(code), code, true
        end
        return "deterministic", "mongo_write_error code=" .. tostring(code), code, false
    end

    local wc_err = reply.writeConcernError
    if wc_err ~= nil then
        return "recoverable", "write_concern_error code=" .. tostring(wc_err.code), wc_err.code, true
    end

    if reply.ok ~= 1 then
        local code = reply.code
        if RECOVERABLE_MONGO_CODES[code] then
            return "recoverable", "mongo_cmd_error code=" .. tostring(code), code, true
        end
        return "deterministic", "mongo_cmd_error code=" .. tostring(code), code, false
    end

    if reply.n == 1 then
        return "ok", nil, nil, false
    end
    return "deterministic", "player_doc_not_matched n=" .. tostring(reply.n), nil, false
end

---@param player_id string
---@param queue game_sdk.PlayerWriteQueue
function Database:_on_writer_exit(player_id, queue)
    queue.writing = false
    if queue.head > queue.tail and not queue.isolated then
        if self.pending[player_id] == queue then
            self.pending[player_id] = nil
            self.pending_player_count = self.pending_player_count - 1
        end
    end
end

---@param player_id string
function Database:_run_player_writer(player_id)
    local queue = self.pending[player_id]
    if queue == nil then
        return
    end
    local _guard <close> = setmetatable({ db = self, player_id = player_id, queue = queue }, WRITER_GUARD_MT)
    local _ = _guard

    local backoff = self.retry_base_sec
    while queue.head <= queue.tail and not queue.isolated do
        local batch = queue.batches[queue.head]
        local outcome, err_msg, err_code, maybe_sent = self:_execute_player_batch(batch)
        if outcome == "ok" then
            backoff = self.retry_base_sec
            queue.last_error = nil
            self:_pop_batch(queue)
            notify_waiters(batch.waiter, make_result(true, true, "committed"))
            batch.waiter = nil
        elseif outcome == "conflict" then
            self:_pop_batch(queue)
            notify_waiters(batch.waiter, make_result(false, false, "failed", "duplicate_key", err_msg, err_code))
            batch.waiter = nil
        elseif outcome == "recoverable" then
            self.write_failures.recoverable = self.write_failures.recoverable + 1
            queue.last_error = err_msg
            if batch.no_retry then
                -- 改名等禁止重试的批次绝不滞留重试队列，按是否可能已发出区分 unknown / rejected。
                self:_pop_batch(queue)
                local status = maybe_sent and "unknown" or "rejected"
                notify_waiters(batch.waiter, make_result(false, false, status, err_msg, err_msg, err_code))
                batch.waiter = nil
            else
                if batch.attempts == 1 or batch.attempts % 5 == 0 then
                    log.warn(
                        "database",
                        "save_player_retry",
                        "玩家存档写入暂不可用，保留待写数据退避重试 player_id=%s seq=%d attempts=%d backoff=%.2fs err=%s",
                        player_id,
                        batch.seq,
                        batch.attempts,
                        backoff,
                        tostring(err_msg)
                    )
                end
                local sleep_ticks = math.max(1, math.floor(backoff * 100))
                skynet.sleep(sleep_ticks)
                backoff = math.min(backoff * 2, self.retry_max_sec)
            end
        else
            -- 确定性异常：Database 保留并隔离该玩家全部待写批次阻止越过（对上层回报 accepted = true, committed = false）。
            self.write_failures.deterministic = self.write_failures.deterministic + 1
            queue.isolated = true
            queue.isolated_error = err_msg
            queue.last_error = err_msg
            self.isolated_player_count = self.isolated_player_count + 1
            local isolated_batches = queue.tail - queue.head + 1
            local msg = string.format(
                "玩家存档确定性写入失败，已隔离队列阻止越过 player_id=%s batches=%d seq=%d code=%s err=%s",
                player_id,
                isolated_batches,
                batch.seq,
                tostring(err_code),
                tostring(err_msg)
            )
            log.failure("database", "player_save_isolated", msg)
            alert.emit("database", "player_save_isolated", msg, {
                player_id = player_id,
                batches = isolated_batches,
                seq = batch.seq,
                code = err_code,
            })
            local fail_res = make_result(true, false, "failed", "deterministic_error", err_msg, err_code)
            for i = queue.head, queue.tail do
                local b = queue.batches[i]
                if b ~= nil and b.waiter ~= nil then
                    notify_waiters(b.waiter, fail_res)
                    b.waiter = nil
                end
            end
            break
        end
    end
end

---提交玩家增量更新：接收 Player 分配的单调 `seq`，一次预编码 BSON 后按 `player_id` 顺序立即写入；
---`wait_commit = false` 时接管即返回 `accepted`；`wait_commit = true` 时有限等待本次落库并返回 `committed`/`failed`/`unknown`。
---@param _ base.CommandContext
---@param player_id string
---@param seq integer
---@param update table
---@param wait_commit boolean?
---@param opts { conflict_reject?: boolean, no_retry?: boolean, wait_timeout_sec?: number }?
---@return table
function Database:save_player(_, player_id, seq, update, wait_commit, opts)
    if type(player_id) ~= "string" or player_id == "" then
        self.write_failures.rejected = self.write_failures.rejected + 1
        return make_result(false, false, "rejected", "invalid_player_id", "player_id 必须是非空字符串")
    end
    if type(seq) ~= "number" or math.type(seq) ~= "integer" or seq < 1 then
        self.write_failures.rejected = self.write_failures.rejected + 1
        return make_result(false, false, "rejected", "invalid_seq", "seq 必须是正整数")
    end

    local ok_upd, upd_err = validate_player_update(update)
    if not ok_upd then
        self.write_failures.rejected = self.write_failures.rejected + 1
        return make_result(false, false, "rejected", "invalid_update", upd_err)
    end

    local options = type(opts) == "table" and opts or {}
    local conflict_reject = options.conflict_reject == true
    local no_retry = options.no_retry == true

    local queue = self.pending[player_id]
    if queue ~= nil and queue.isolated then
        self.write_failures.rejected = self.write_failures.rejected + 1
        return make_result(
            false,
            false,
            "rejected",
            "player_isolated",
            queue.isolated_error or "player write queue isolated"
        )
    end
    if (conflict_reject or no_retry) and queue ~= nil then
        -- 改名等禁止重试的特殊写入要求待写队列为空，存在积压时直接快速失败，避免长时间排队。
        self.write_failures.rejected = self.write_failures.rejected + 1
        return make_result(false, false, "rejected", "busy", "player has pending writes")
    end
    if no_retry and self.db == nil then
        self.write_failures.rejected = self.write_failures.rejected + 1
        return make_result(false, false, "rejected", "db_not_connected", "database not connected")
    end

    -- 接管阶段一次性构造并编码完整 MongoDB update entry（附带单调写序号防迟到包覆盖），重试直接复用。
    local u_set = {}
    if update["$set"] ~= nil then
        for k, v in pairs(update["$set"]) do
            u_set[k] = v
        end
    end
    u_set._save_seq = seq

    local u = { ["$set"] = u_set }
    if update["$unset"] ~= nil then
        u["$unset"] = update["$unset"]
    end

    local entry = {
        q = {
            player_id = player_id,
            ["$or"] = {
                { _save_seq = { ["$exists"] = false } },
                { _save_seq = { ["$lte"] = seq } },
            },
        },
        u = u,
        upsert = false,
        multi = false,
    }

    local ok_enc, encoded_entry = pcall(bson.encode, entry)
    if not ok_enc then
        self.write_failures.rejected = self.write_failures.rejected + 1
        return make_result(false, false, "rejected", "bson_encode_failed", tostring(encoded_entry))
    end
    local batch_bytes = estimate_bson_bytes(encoded_entry)

    local add_player = queue == nil and 1 or 0
    if
        (self.pending_player_count + add_player) > self.max_pending_players
        or (self.pending_batch_count + 1) > self.max_pending_batches
        or (self.pending_bytes + batch_bytes) > self.max_pending_bytes
    then
        self.write_failures.rejected = self.write_failures.rejected + 1
        local msg = string.format(
            "Database 待写容量达到上限，拒绝新存档接管 player_id=%s players=%d/%d batches=%d/%d bytes=%d/%d",
            player_id,
            self.pending_player_count,
            self.max_pending_players,
            self.pending_batch_count,
            self.max_pending_batches,
            self.pending_bytes,
            self.max_pending_bytes
        )
        log.failure("database", "pending_capacity_exceeded", msg)
        alert.emit("database", "pending_capacity_exceeded", msg, {
            player_id = player_id,
            pending_players = self.pending_player_count,
            pending_batches = self.pending_batch_count,
            pending_bytes = self.pending_bytes,
        })
        return make_result(false, false, "rejected", "capacity_limit", "database pending capacity exceeded")
    end

    local wait_flag = wait_commit == true
    local wait_timeout_sec = (type(options.wait_timeout_sec) == "number" and options.wait_timeout_sec > 0)
        and options.wait_timeout_sec
        or self.wait_commit_timeout_sec

    ---@type game_sdk.SaveWaiter?
    local waiter = nil
    if wait_flag then
        waiter = {
            co = coroutine.running(),
            done = false,
            result = nil,
            next = nil,
        }
    end

    ---@type game_sdk.PlayerWriteBatch
    local batch = {
        seq = seq,
        encoded = encoded_entry,
        bytes = batch_bytes,
        enqueued_at = self:_monotonic_sec(),
        attempts = 0,
        conflict_reject = conflict_reject,
        no_retry = no_retry,
        waiter = waiter,
    }

    self:_mark_loads_interleaved(player_id)

    if queue == nil then
        queue = {
            player_id = player_id,
            batches = {},
            head = 1,
            tail = 0,
            writing = false,
            isolated = false,
            isolated_error = nil,
            last_error = nil,
        }
        self.pending[player_id] = queue
        self.pending_player_count = self.pending_player_count + 1
    end
    local tail = queue.tail + 1
    queue.tail = tail
    queue.batches[tail] = batch
    self.pending_batch_count = self.pending_batch_count + 1
    self.pending_bytes = self.pending_bytes + batch_bytes

    if not queue.writing then
        queue.writing = true
        skynet.fork(function()
            self:_run_player_writer(player_id)
        end)
    end

    if not wait_flag then
        return make_result(true, false, "accepted")
    end

    assert(waiter ~= nil)
    await_waiter(waiter, wait_timeout_sec)

    if waiter.result ~= nil then
        return waiter.result
    end
    if batch.no_retry then
        return make_result(false, false, "unknown", "commit_timeout", "wait_commit timeout")
    end
    return make_result(true, false, "unknown", "commit_timeout", "wait_commit timeout while queued in database")
end

---等待该玩家当前所有已接管的待写批次落库完成（用于无新 ORM 增量时的 `flush_save` 确认）。
---@param _ base.CommandContext
---@param player_id string
---@param opts { wait_timeout_sec?: number }?
---@return table
function Database:flush_player(_, player_id, opts)
    if type(player_id) ~= "string" or player_id == "" then
        return make_result(false, false, "rejected", "invalid_player_id", "player_id 必须是非空字符串")
    end
    local queue = self.pending[player_id]
    if queue == nil or queue.head > queue.tail then
        return make_result(true, true, "committed")
    end
    if queue.isolated then
        return make_result(
            true,
            false,
            "failed",
            "player_isolated",
            queue.isolated_error or "player write queue isolated"
        )
    end

    local options = type(opts) == "table" and opts or {}
    local wait_timeout_sec = (type(options.wait_timeout_sec) == "number" and options.wait_timeout_sec > 0)
        and options.wait_timeout_sec
        or self.wait_commit_timeout_sec

    local tail_batch = queue.batches[queue.tail]
    ---@type game_sdk.SaveWaiter
    local waiter = {
        co = coroutine.running(),
        done = false,
        result = nil,
        next = nil,
    }
    attach_waiter(tail_batch, waiter)
    await_waiter(waiter, wait_timeout_sec)

    if waiter.result ~= nil then
        return waiter.result
    end
    return make_result(true, false, "unknown", "commit_timeout", "flush_player timeout")
end

---优雅停服排空：低频轮询等待全部可重试待写数据落库后再关闭数据库连接；
---MongoDB 不可用时绝不超时丢档，定期输出积压告警并暂停退出直到恢复。
---@return boolean
function Database:close()
    self.closing = true
    local poll_ticks = math.min(50, math.max(1, math.floor(self.shutdown_log_interval_sec * 100)))
    local poll_sec = poll_ticks / 100
    local elapsed = self.shutdown_log_interval_sec

    while self:_retryable_pending_players() > 0 do
        if elapsed >= self.shutdown_log_interval_sec then
            self:_report_pending()
            elapsed = 0
        end
        skynet.sleep(poll_ticks)
        elapsed = elapsed + poll_sec
    end

    if self.isolated_player_count > 0 then
        local isolated_ids = {}
        for pid, q in pairs(self.pending) do
            if q.isolated then
                isolated_ids[#isolated_ids + 1] = pid
            end
        end
        table.sort(isolated_ids)
        local msg = string.format(
            "关服发现被隔离的确定性失败存档，暂停关闭待人工核实 players=%s",
            table.concat(isolated_ids, ",")
        )
        log.failure("database", "shutdown_isolated_pending", msg)
        alert.emit("database", "shutdown_isolated_pending", msg, {
            isolated_players = isolated_ids,
        })
        return false
    end

    Base.close(self)
    return true
end

---@param service_label string
---@return helper.MetricFamily[]
function Database:metrics(service_label)
    local reg = Metrics:new({ service = service_label })
    reg:define("database_pending_players", "gauge", "Number of players with pending write batches")
    reg:define("database_pending_batches", "gauge", "Total number of pending player write batches")
    reg:define("database_pending_bytes", "gauge", "Estimated memory bytes of pending player write batches")
    reg:define(
        "database_pending_oldest_wait_seconds",
        "gauge",
        "Wait time in seconds of the oldest pending player write batch"
    )
    reg:define("database_isolated_players", "gauge", "Number of players with isolated deterministic write failures")
    reg:define("database_write_failures_total", "counter", "Total player write failures by kind")

    local oldest_wait = self:_collect_pending_summary()
    reg:set("database_pending_players", nil, self.pending_player_count)
    reg:set("database_pending_batches", nil, self.pending_batch_count)
    reg:set("database_pending_bytes", nil, self.pending_bytes)
    reg:set("database_pending_oldest_wait_seconds", nil, oldest_wait)
    reg:set("database_isolated_players", nil, self.isolated_player_count)
    reg:inc("database_write_failures_total", { kind = "recoverable" }, self.write_failures.recoverable)
    reg:inc("database_write_failures_total", { kind = "deterministic" }, self.write_failures.deterministic)
    reg:inc("database_write_failures_total", { kind = "rejected" }, self.write_failures.rejected)
    return reg:export()
end

return Database
