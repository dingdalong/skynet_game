local skynet = require("skynet")
local class = require("class")
local bson = require("bson")
local log = require("log")
local Metrics = require("helper.metrics")
local Base = require("database.base")
local alert = require("game.alert")
local audit = require("game.audit")

local WRITE_CONCERN = { w = 1, j = true }
local DEFAULT_MAX_PENDING_PLAYERS = 20000
local DEFAULT_MAX_PENDING_BATCHES = 50000
local DEFAULT_MAX_PENDING_BYTES = 128 * 1024 * 1024
local DEFAULT_RETRY_BASE_SEC = 0.5
local DEFAULT_RETRY_MAX_SEC = 3.0
local DEFAULT_WAIT_COMMIT_TIMEOUT_SEC = 10
local DEFAULT_SHUTDOWN_LOG_INTERVAL_SEC = 2
local DEFAULT_AUDIT_MAX_BYTES = 1024 * 1024
local DEFAULT_DOC_SIZE_WARN_BYTES = 1024 * 1024
local DEFAULT_DOC_SIZE_ALERT_BYTES = 4 * 1024 * 1024

-- 明确属于数据/更新结构问题的确定性 MongoDB 错误码；
-- 其余未列出的错误码一律按可恢复故障处理（退避重试并告警），避免误分类导致静默丢档。
local DETERMINISTIC_MONGO_CODES = {
    [2] = true,     -- BadValue
    [9] = true,     -- FailedToParse
    [14] = true,    -- TypeMismatch
    [16] = true,    -- InvalidLength
    [28] = true,    -- PathNotViable
    [40] = true,    -- ConflictingUpdateOperators
    [52] = true,    -- DollarPrefixedFieldName
    [53] = true,    -- InvalidIdField
    [57] = true,    -- DottedFieldName
    [66] = true,    -- ImmutableField
    [121] = true,   -- DocumentValidationFailure
    [10334] = true, -- BSONObjectTooLarge
    [11000] = true, -- DuplicateKey
    [11001] = true, -- DuplicateKeyLegacy
    [17419] = true, -- Location17419 (旧版本 MongoDB 更新后文档超过 16MB)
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
---@field waiter game_sdk.SaveWaiter? 等待本批完成的协程链表头

---@class game_sdk.PlayerWriteQueue
---@field player_id string
---@field batches table<integer, game_sdk.PlayerWriteBatch>
---@field head integer
---@field tail integer
---@field writing boolean
---@field last_error string?

---@class game_sdk.Database: database.Base
---@field new fun(self: game_sdk.Database): game_sdk.Database
---@field enforce_known_collections boolean dev 环境下是否拒绝写入未登记集合
---@field pending table<string, game_sdk.PlayerWriteQueue> 按 player_id 维护的待写队列
---@field loading_players table<string, table<table, boolean>> 正在执行 find_one 的玩家读盘登记表
---@field pending_player_count integer 待写玩家数
---@field pending_batch_count integer 待写增量批次数
---@field pending_bytes integer 待写数据估算总字节数
---@field write_failures { recoverable: integer, deterministic: integer, rejected: integer }
---@field player_write_duration helper.HistogramState
---@field player_load_duration helper.HistogramState
---@field max_pending_players integer
---@field max_pending_batches integer
---@field max_pending_bytes integer
---@field retry_base_sec number
---@field retry_max_sec number
---@field wait_commit_timeout_sec number
---@field shutdown_log_interval_sec number
---@field audit_max_bytes integer
---@field doc_size_warn_bytes integer
---@field doc_size_alert_bytes integer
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

---@param tbl table?
---@return string[]
local function sorted_string_keys(tbl)
    local out = {}
    if type(tbl) == "table" then
        for k in pairs(tbl) do
            out[#out + 1] = tostring(k)
        end
        table.sort(out)
    end
    return out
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

---@return integer
---@return number
local function clock_start()
    if type(skynet.hpc) == "function" then
        return skynet.hpc(), 1e9
    end
    if type(skynet.now) == "function" then
        return skynet.now(), 100
    end
    return 0, 1
end

---@param started integer
---@param scale number
---@return number
local function clock_elapsed(started, scale)
    local now
    if scale == 1e9 and type(skynet.hpc) == "function" then
        now = skynet.hpc()
    elseif scale == 100 and type(skynet.now) == "function" then
        now = skynet.now()
    else
        return 0
    end
    local delta = now - started
    if delta <= 0 then
        return 0
    end
    return delta / scale
end

function Database:ctor()
    Base.ctor(self)
    self.enforce_known_collections = false
    self.pending = {}
    self.loading_players = {}
    self.pending_player_count = 0
    self.pending_batch_count = 0
    self.pending_bytes = 0
    self.write_failures = {
        recoverable = 0,
        deterministic = 0,
        rejected = 0,
    }
    self.player_write_duration = Metrics.new_histogram()
    self.player_load_duration = Metrics.new_histogram()
    self.max_pending_players = DEFAULT_MAX_PENDING_PLAYERS
    self.max_pending_batches = DEFAULT_MAX_PENDING_BATCHES
    self.max_pending_bytes = DEFAULT_MAX_PENDING_BYTES
    self.retry_base_sec = DEFAULT_RETRY_BASE_SEC
    self.retry_max_sec = DEFAULT_RETRY_MAX_SEC
    self.wait_commit_timeout_sec = DEFAULT_WAIT_COMMIT_TIMEOUT_SEC
    self.shutdown_log_interval_sec = DEFAULT_SHUTDOWN_LOG_INTERVAL_SEC
    self.audit_max_bytes = DEFAULT_AUDIT_MAX_BYTES
    self.doc_size_warn_bytes = DEFAULT_DOC_SIZE_WARN_BYTES
    self.doc_size_alert_bytes = DEFAULT_DOC_SIZE_ALERT_BYTES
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
    local msg = string.format(
        "关服排空等待待写存档落库 pending_players=%d pending_batches=%d pending_bytes=%d oldest_wait=%.1fs err=%s",
        self.pending_player_count,
        self.pending_batch_count,
        self.pending_bytes,
        oldest_wait,
        tostring(sample_err or "draining")
    )
    log.warn("database", "shutdown_drain_waiting", "%s", msg)
    alert.emit("database", "shutdown_drain_waiting", msg, {
        pending_players = self.pending_player_count,
        pending_batches = self.pending_batch_count,
        pending_bytes = self.pending_bytes,
        oldest_wait_seconds = oldest_wait,
    })
end

---@param player_id string
---@param doc table
function Database:_check_doc_size(player_id, doc)
    local ok_enc, encoded = pcall(bson.encode, doc)
    if not ok_enc then
        return
    end
    local size = estimate_bson_bytes(encoded)
    if size > self.doc_size_alert_bytes then
        local msg = string.format(
            "玩家存档体积超过告警阈值 player_id=%s bytes=%d limit=%d",
            player_id,
            size,
            self.doc_size_alert_bytes
        )
        log.failure("database", "player_doc_oversized", msg)
        alert.emit("database", "player_doc_oversized", msg, {
            player_id = player_id,
            bytes = size,
            limit = self.doc_size_alert_bytes,
        })
    elseif size > self.doc_size_warn_bytes then
        log.warn(
            "database",
            "player_doc_large",
            "玩家存档体积偏大 player_id=%s bytes=%d warn_limit=%d",
            player_id,
            size,
            self.doc_size_warn_bytes
        )
    end
end

---@param player_id string
---@param batch game_sdk.PlayerWriteBatch
---@param err_msg string?
---@param err_code integer?
function Database:_audit_dropped_batch(player_id, batch, err_msg, err_code)
    local ok_dec, decoded = pcall(bson.decode, batch.encoded)
    local update = ok_dec and type(decoded) == "table" and type(decoded.u) == "table" and decoded.u or nil

    local fields = {
        player_id = player_id,
        seq = batch.seq,
        code = err_code,
        error = err_msg,
        bytes = batch.bytes,
    }
    if update ~= nil then
        if batch.bytes > self.audit_max_bytes then
            fields.truncated = true
            fields.paths = {
                set = sorted_string_keys(update["$set"]),
                unset = sorted_string_keys(update["$unset"]),
            }
        else
            fields.update = update
        end
    else
        fields.decode_error = not ok_dec and tostring(decoded) or "missing_update_payload"
    end

    audit.emit("player_save_dropped", fields)
    local msg = string.format(
        "玩家存档确定性写入失败，已审计原文并丢弃该批继续后续写入 player_id=%s seq=%d bytes=%d code=%s err=%s",
        player_id,
        batch.seq,
        batch.bytes,
        tostring(err_code),
        tostring(err_msg)
    )
    log.failure("database", "player_save_dropped", msg)
    alert.emit("database", "player_save_dropped", msg, {
        player_id = player_id,
        seq = batch.seq,
        bytes = batch.bytes,
        code = err_code,
        truncated = fields.truncated == true or nil,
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
        { key = { { "data.name", 1 } }, name = "data_name" },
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

---读取玩家存档（读取保护：只要该玩家存在在途/排队/重试待写，或读盘期间出现并发写盘，一律返回 `busy`）。
---@param context base.CommandContext
---@param player_id string
---@return { ok: boolean, status: "ok"|"busy"|"unavailable", doc?: table, reason?: string, error?: string }
function Database:load_player(context, player_id)
    assert(type(player_id) == "string" and player_id ~= "", "load_player player_id 必须是非空字符串")
    if self.pending[player_id] ~= nil then
        return {
            ok = false,
            status = "busy",
            reason = "pending_write",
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

    local started, scale = clock_start()
    local ok_find, doc = pcall(self.find_one, self, context, "players", { player_id = player_id })
    Metrics.observe(self.player_load_duration, clock_elapsed(started, scale))
    if not ok_find then
        return {
            ok = false,
            status = "unavailable",
            error = tostring(doc),
        }
    end

    -- 读盘让出期间若出现新写入（哪怕已经迅速写完清空 pending），一律返回 busy，避免加载陈旧文档与旧 _save_seq。
    if self.pending[player_id] ~= nil then
        return {
            ok = false,
            status = "busy",
            reason = "pending_write",
        }
    end
    if token.interleaved then
        return {
            ok = false,
            status = "busy",
            reason = "concurrent_write",
        }
    end

    if type(doc) == "table" then
        self:_check_doc_size(player_id, doc)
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
---@return "ok"|"recoverable"|"deterministic" outcome
---@return string? err_msg
---@return integer? err_code
function Database:_execute_player_batch(batch)
    if self.db == nil then
        return "recoverable", "db_not_connected", nil
    end

    batch.attempts = batch.attempts + 1
    local started, scale = clock_start()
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
    Metrics.observe(self.player_write_duration, clock_elapsed(started, scale))
    if not ok_cmd then
        return "recoverable", tostring(reply), nil
    end
    if type(reply) ~= "table" then
        return "recoverable", "invalid_mongo_reply", nil
    end

    local write_err = reply.writeErrors and reply.writeErrors[1] or nil
    if write_err ~= nil then
        local code = write_err.code
        if DETERMINISTIC_MONGO_CODES[code] then
            return "deterministic", "mongo_write_error code=" .. tostring(code), code
        end
        return "recoverable", "mongo_write_error code=" .. tostring(code), code
    end

    local wc_err = reply.writeConcernError
    if wc_err ~= nil then
        return "recoverable", "write_concern_error code=" .. tostring(wc_err.code), wc_err.code
    end

    if reply.ok ~= 1 then
        local code = reply.code
        if DETERMINISTIC_MONGO_CODES[code] then
            return "deterministic", "mongo_cmd_error code=" .. tostring(code), code
        end
        return "recoverable", "mongo_cmd_error code=" .. tostring(code), code
    end

    if reply.n == 1 then
        return "ok", nil, nil
    end
    return "deterministic", "player_doc_not_matched n=" .. tostring(reply.n), nil
end

---@param player_id string
---@param queue game_sdk.PlayerWriteQueue
function Database:_on_writer_exit(player_id, queue)
    queue.writing = false
    if queue.head > queue.tail then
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
    while queue.head <= queue.tail do
        local batch = queue.batches[queue.head]
        local outcome, err_msg, err_code = self:_execute_player_batch(batch)
        if outcome == "ok" then
            backoff = self.retry_base_sec
            queue.last_error = nil
            self:_pop_batch(queue)
            notify_waiters(batch.waiter, make_result(true, true, "committed"))
            batch.waiter = nil
        elseif outcome == "recoverable" then
            self.write_failures.recoverable = self.write_failures.recoverable + 1
            queue.last_error = err_msg
            if batch.attempts == 1 or batch.attempts % 5 == 0 then
                local msg = string.format(
                    "玩家存档写入暂不可用，保留待写数据退避重试 player_id=%s seq=%d attempts=%d backoff=%.2fs err=%s",
                    player_id,
                    batch.seq,
                    batch.attempts,
                    backoff,
                    tostring(err_msg)
                )
                log.warn("database", "save_player_retry", "%s", msg)
                if err_code ~= nil or batch.attempts >= 5 then
                    alert.emit("database", "save_player_retry", msg, {
                        player_id = player_id,
                        seq = batch.seq,
                        attempts = batch.attempts,
                        code = err_code,
                    })
                end
            end
            local sleep_ticks = math.max(1, math.floor(backoff * 100))
            skynet.sleep(sleep_ticks)
            backoff = math.min(backoff * 2, self.retry_max_sec)
        else
            -- 确定性数据错误：审计原文并告警后丢弃本批，继续写入后续批次，绝不隔离玩家或阻断关服。
            self.write_failures.deterministic = self.write_failures.deterministic + 1
            backoff = self.retry_base_sec
            queue.last_error = nil
            self:_pop_batch(queue)
            self:_audit_dropped_batch(player_id, batch, err_msg, err_code)
            notify_waiters(batch.waiter, make_result(true, false, "failed", "deterministic_error", err_msg, err_code))
            batch.waiter = nil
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
---@param opts { wait_timeout_sec?: number }?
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

    local queue = self.pending[player_id]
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

    local options = type(opts) == "table" and opts or {}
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

---优雅停服排空：低频轮询等待全部待写数据落库后再关闭数据库连接；
---MongoDB 不可用时绝不超时丢档，定期输出积压告警并暂停退出直到恢复。
---@return boolean
function Database:close()
    self.closing = true
    local poll_ticks = math.min(50, math.max(1, math.floor(self.shutdown_log_interval_sec * 100)))
    local poll_sec = poll_ticks / 100
    local elapsed = self.shutdown_log_interval_sec

    while self.pending_player_count > 0 do
        if elapsed >= self.shutdown_log_interval_sec then
            self:_report_pending()
            elapsed = 0
        end
        skynet.sleep(poll_ticks)
        elapsed = elapsed + poll_sec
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
    reg:define("database_write_failures_total", "counter", "Total player write failures by kind")
    reg:define(
        "database_player_write_duration_seconds",
        "histogram",
        "Duration in seconds of MongoDB player batch write operations"
    )
    reg:define(
        "database_player_load_duration_seconds",
        "histogram",
        "Duration in seconds of MongoDB player load operations"
    )

    local oldest_wait = self:_collect_pending_summary()
    reg:set("database_pending_players", nil, self.pending_player_count)
    reg:set("database_pending_batches", nil, self.pending_batch_count)
    reg:set("database_pending_bytes", nil, self.pending_bytes)
    reg:set("database_pending_oldest_wait_seconds", nil, oldest_wait)
    reg:inc("database_write_failures_total", { kind = "recoverable" }, self.write_failures.recoverable)
    reg:inc("database_write_failures_total", { kind = "deterministic" }, self.write_failures.deterministic)
    reg:inc("database_write_failures_total", { kind = "rejected" }, self.write_failures.rejected)
    reg:set_histogram("database_player_write_duration_seconds", nil, self.player_write_duration)
    reg:set_histogram("database_player_load_duration_seconds", nil, self.player_load_duration)
    return reg:export()
end

return Database
