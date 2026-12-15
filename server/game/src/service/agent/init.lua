local skynet = require("skynet")
local cluster = require("skynet.cluster")
local class = require("class")
local cjson = require("cjson.safe")
local base_error = require("base_error")
local log = require("log")
local protobuf = require("helper.protobuf")
local crypto = require("helper.crypto")
local KeyedQueue = require("helper.keyed_queue")
local Timer = require("helper.timer")
local Metrics = require("helper.metrics")
local node_version = require("helper.node_version")
local network_rpc = require("network.rpc")
local protocol = require("game.protocol")
local game_error = require("game.error")
local route = require("game.route")
local datatable = require("game.datatable")
local clock = require("game.clock")
local server_meta = require("game.server_meta")
local alert = require("game.alert")
local audit = require("game.audit")
local inbox = require("game.inbox")
local player_call = require("game.player_call")
local Player = require("player.player")
local Registry = require("player.registry")
local Modules = require("player.modules")
local Migrations = require("player.migrations")

local OUTBOX_FLUSH_BYTES = 32768
local MAX_AUTH_RPC_FRAMES_BYTES = 524288
local DB_LOAD_TIMEOUT_TICKS = 300
local SHUTDOWN_RETRY_SLEEP_TICKS = 50
local LEASE_CHECK_INTERVAL_SEC = 1
local LEASE_UNLOAD_CONCURRENCY = 16
local SAVE_RETRY_SEC = 5
local INBOX_CLAIM_LIMIT = 50
local TIMER_CLOSE_WAIT_SEC = 5

---@class game.OutboxItem
---@field session_id integer
---@field frame string

---@class game.OutboxBucket
---@field gate_node string
---@field gate_service string
---@field gate_boot string
---@field batch game.OutboxItem[]
---@field bytes integer
---@field flush_scheduled boolean

---@class game.AuthFrameCollector
---@field frames string[]
---@field bytes integer
---@field max_bytes integer
---@field overflowed boolean

---@class game.UnloadTask
---@field pid string
---@field player game.Player

---@class game.AgentRequestMetric
---@field count integer
---@field duration_seconds number

---@class game.AgentService
---@field new fun(self: game.AgentService): game.AgentService
---@field index integer
---@field service_name string
---@field config table?
---@field server_version string
---@field game_boot string?
---@field topology_hash string?
---@field players table<string, game.Player>
---@field queue helper.KeyedQueue?
---@field busy table<string, "logging_in"|"reconnecting"|"unloading">
---@field timer helper.Timer?
---@field lease_timer_id integer?
---@field registry game.PlayerRegistry?
---@field ping_req_id integer?
---@field ready_req_id integer?
---@field gm_req_id integer?
---@field outbox table<string, game.OutboxBucket>
---@field max_auth_rpc_frames_bytes integer
---@field unload_concurrency integer
---@field unload_pending table<string, boolean>
---@field unload_queue table<integer, game.UnloadTask>
---@field unload_queue_head integer
---@field unload_queue_tail integer
---@field unload_active integer
---@field unload_starting integer
---@field closing boolean
---@field online_count integer
---@field loaded_count integer
---@field requests_total integer
---@field request_metrics table<string, game.AgentRequestMetric>
---@field request_error_counts table<string, table<string, integer>>
---@field pushes_total integer
---@field saves_ok integer
---@field saves_fail integer
---@field datatable_reloads integer
local Agent = class()

Agent.commands = {
    login = true,
    reconnect = true,
    client = true,
    disconnect = true,
    push = true,
    push_many = true,
    broadcast = true,
    kick = true,
    kick_all = true,
    shutdown_kick = true,
    set_clock_offset = true,
    player_cmd = true,
    player_gm = true,
    wake_inbox = true,
    online = true,
}

local BUSY_GUARD_MT = {
    __close = function(guard)
        if guard.owner.busy[guard.pid] == guard.state then
            guard.owner.busy[guard.pid] = nil
        end
    end,
}

local PLAYER_CALL_GUARD_MT = {
    __close = function(guard)
        player_call.clear_current_player(guard.prev)
    end,
}

local AUTH_COLLECTOR_GUARD_MT = {
    __close = function(guard)
        guard.player:set_auth_frame_collector(nil)
    end,
}

local UNLOAD_PID_GUARD_MT = {
    __close = function(guard)
        guard.owner.unload_pending[guard.pid] = nil
    end,
}

local UNLOAD_WORKER_GUARD_MT = {
    __close = function(guard)
        guard.owner.unload_active = guard.owner.unload_active - 1
    end,
}

---@param value any
---@return integer?
local function to_exact_integer(value)
    if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
        return nil
    end
    return math.tointeger(value)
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

---@param value any
---@param null_sentinel any
---@return any
local function strip_json_null(value, null_sentinel)
    if null_sentinel ~= nil and value == null_sentinel then
        return nil
    end
    if type(value) == "table" then
        for key, item in pairs(value) do
            if null_sentinel ~= nil and item == null_sentinel then
                value[key] = nil
            elseif type(item) == "table" then
                strip_json_null(item, null_sentinel)
            end
        end
    end
    return value
end

---@param gate_node string
---@param gate_service string
---@param gate_boot string
---@return string
local function outbox_key(gate_node, gate_service, gate_boot)
    return gate_node .. "\0" .. gate_service .. "\0" .. gate_boot
end

function Agent:ctor()
    self.index = 0
    self.service_name = ""
    self.config = nil
    self.server_version = "0.0.0"
    self.game_boot = nil
    self.topology_hash = nil
    self.players = {}
    self.queue = nil
    self.busy = {}
    self.timer = nil
    self.lease_timer_id = nil
    self.registry = nil
    self.ping_req_id = nil
    self.ready_req_id = nil
    self.gm_req_id = nil
    self.outbox = {}
    self.max_auth_rpc_frames_bytes = MAX_AUTH_RPC_FRAMES_BYTES
    self.unload_concurrency = LEASE_UNLOAD_CONCURRENCY
    self.unload_pending = {}
    self.unload_queue = {}
    self.unload_queue_head = 1
    self.unload_queue_tail = 0
    self.unload_active = 0
    self.unload_starting = 0
    self.closing = false
    self.online_count = 0
    self.loaded_count = 0
    self.requests_total = 0
    self.request_metrics = {}
    self.request_error_counts = {}
    self.pushes_total = 0
    self.saves_ok = 0
    self.saves_fail = 0
    self.datatable_reloads = 0
end

---@param params { index: integer }?
function Agent:init(params)
    assert(type(params) == "table" and params.index ~= nil, "agent 启动缺少 index 参数")
    assert(
        type(params.index) == "number" and math.type(params.index) == "integer" and params.index >= 1,
        "agent index 必须是正整数"
    )

    self.index = params.index
    self.service_name = "agent_" .. tostring(self.index)
    self.config = require("etc.cfg")

    protobuf.attach()
    protocol.attach()
    game_error.attach()
    alert.install()
    clock.attach()
    server_meta.attach()
    datatable.attach(function(names)
        self:_on_datatable_reload(names)
    end)

    local ok_ver, ver = pcall(node_version.read)
    if ok_ver and type(ver) == "string" and ver ~= "" then
        self.server_version = ver
    end

    self.game_boot = assert(server_meta.get_boot_id(), "agent 启动前必须先执行 server_meta.init()")
    self.topology_hash = route.topology_hash(self.config.topology)

    self.queue = KeyedQueue:new()
    self.timer = Timer:new({ log_tag = self.service_name })
    self.registry = Registry.build(Modules)
    self.ping_req_id = protocol.id_of("PingReq")
    self.ready_req_id = protocol.id_of("ReadyReq")
    self.gm_req_id = protocol.id_of("GmReq")
    self.lease_timer_id = self.timer:every(LEASE_CHECK_INTERVAL_SEC, self, "_on_lease_scan")

    ---@diagnostic disable-next-line: missing-parameter
    cluster.register(self.service_name)
    log.info(
        self.service_name,
        "init",
        "代理服务已就绪 index=%d version=%s game_boot=%s",
        self.index,
        self.server_version,
        self.game_boot
    )
end

---@param names string[]
function Agent:_on_datatable_reload(names)
    self.datatable_reloads = self.datatable_reloads + 1
    local joined = type(names) == "table" and table.concat(names, ",") or ""
    log.info(self.service_name, "datatable_reload", "配表已热重载 tables=%s", joined)
end

function Agent:_record_push()
    self.pushes_total = self.pushes_total + 1
end

---@param msg_label string
---@param elapsed_seconds number
---@param err_code integer?
function Agent:_record_request(msg_label, elapsed_seconds, err_code)
    self.requests_total = self.requests_total + 1
    local stat = self.request_metrics[msg_label]
    if not stat then
        stat = { count = 0, duration_seconds = 0 }
        self.request_metrics[msg_label] = stat
    end
    stat.count = stat.count + 1
    stat.duration_seconds = stat.duration_seconds + elapsed_seconds

    if err_code ~= nil then
        local code_name = game_error.name(err_code)
        local by_code = self.request_error_counts[msg_label]
        if not by_code then
            by_code = {}
            self.request_error_counts[msg_label] = by_code
        end
        by_code[code_name] = (by_code[code_name] or 0) + 1
    end
end

---@param ok boolean
function Agent:_record_save(ok)
    if ok then
        self.saves_ok = self.saves_ok + 1
    else
        self.saves_fail = self.saves_fail + 1
    end
end

---@param player game.Player
function Agent:_register_player(player)
    assert(self.players[player.player_id] == nil, "重复注册玩家: " .. player.player_id)
    self.players[player.player_id] = player
    self.loaded_count = self.loaded_count + 1
    if player.state == "online" then
        self.online_count = self.online_count + 1
    end
end

---@param player game.Player
---@param new_state "loading"|"authed"|"online"|"grace"|"unloading"|"unloaded"
function Agent:_set_player_state(player, new_state)
    local prev = player.state
    if prev == new_state then
        return
    end
    if self.players[player.player_id] == player then
        if prev == "online" and new_state ~= "online" then
            self.online_count = self.online_count - 1
        elseif prev ~= "online" and new_state == "online" then
            self.online_count = self.online_count + 1
        end
    end
    player.state = new_state
end

---@param player game.Player
function Agent:_unregister_player(player)
    if self.players[player.player_id] ~= player then
        return
    end
    if player.state == "online" then
        self.online_count = self.online_count - 1
    end
    self.players[player.player_id] = nil
    self.loaded_count = self.loaded_count - 1
end

---@return number
function Agent:_monotonic_sec()
    return skynet.now() / 100
end

---@param budget_ticks integer
---@param started_at integer
---@return integer
function Agent:_remaining_budget_ticks(budget_ticks, started_at)
    local elapsed = skynet.now() - started_at
    if elapsed < 0 then
        elapsed = 0
    end
    return math.floor(budget_ticks - elapsed)
end

---@return game.AuthFrameCollector
function Agent:_new_auth_collector()
    return {
        frames = {},
        bytes = 0,
        max_bytes = self.max_auth_rpc_frames_bytes,
        overflowed = false,
    }
end

---@param collector game.AuthFrameCollector
---@param req table
---@param frame string
function Agent:_collect_or_enqueue(collector, req, frame)
    if
        not collector.overflowed
        and (#collector.frames == 0 or (collector.bytes + #frame) <= collector.max_bytes)
    then
        collector.frames[#collector.frames + 1] = frame
        collector.bytes = collector.bytes + #frame
        return
    end
    collector.overflowed = true
    self:enqueue_frame(req.gate_node, req.gate_service, req.gate_boot, req.session_id, frame)
end

---@param collector game.AuthFrameCollector
---@param req table
---@return string[]
function Agent:_flush_auth_collector(collector, req)
    if collector.overflowed then
        self:_flush_outbox_key(outbox_key(req.gate_node, req.gate_service, req.gate_boot))
    end
    return collector.frames
end

---@param key string
function Agent:_flush_outbox_key(key)
    local bucket = self.outbox[key]
    if not bucket then
        return
    end
    self.outbox[key] = nil
    if #bucket.batch == 0 then
        return
    end
    network_rpc.send(
        { node = bucket.gate_node, service = "@" .. bucket.gate_service },
        "deliver",
        bucket.gate_boot,
        bucket.batch
    )
end

function Agent:_flush_all_outboxes()
    local keys = {}
    for key in pairs(self.outbox) do
        keys[#keys + 1] = key
    end
    for i = 1, #keys do
        self:_flush_outbox_key(keys[i])
    end
end

---将下行帧写入目标网关的微批缓冲区，按字节上限或单次 fork 统一发送 `deliver`。
---@param gate_node string
---@param gate_service string
---@param gate_boot string
---@param session_id integer
---@param frame string
function Agent:enqueue_frame(gate_node, gate_service, gate_boot, session_id, frame)
    local key = outbox_key(gate_node, gate_service, gate_boot)
    local bucket = self.outbox[key]
    if not bucket then
        bucket = {
            gate_node = gate_node,
            gate_service = gate_service,
            gate_boot = gate_boot,
            batch = {},
            bytes = 0,
            flush_scheduled = false,
        }
        self.outbox[key] = bucket
    end
    bucket.batch[#bucket.batch + 1] = {
        session_id = session_id,
        frame = frame,
    }
    bucket.bytes = bucket.bytes + #frame

    if bucket.bytes >= OUTBOX_FLUSH_BYTES then
        self:_flush_outbox_key(key)
    elseif not bucket.flush_scheduled then
        bucket.flush_scheduled = true
        skynet.fork(function()
            self:_flush_outbox_key(key)
        end)
    end
end

---先冲刷同一网关的待发微批，再发送 `kick`，确保踢人帧不会超车前置响应或推送。
---@param gate_node string
---@param gate_service string
---@param gate_boot string
---@param session_id integer
---@param frame string?
---@param reason_name string?
function Agent:send_kick(gate_node, gate_service, gate_boot, session_id, frame, reason_name)
    local key = outbox_key(gate_node, gate_service, gate_boot)
    self:_flush_outbox_key(key)
    network_rpc.send(
        { node = gate_node, service = "@" .. gate_service },
        "kick",
        gate_boot,
        session_id,
        frame,
        reason_name
    )
end

---@param player game.Player
---@param is_first boolean?
function Agent:_schedule_periodic_save(player, is_first)
    if self.closing or not self.timer or self.timer.closed then
        return
    end
    player:cancel_save_timer()
    local interval = self.config.game.save_interval_sec
    local jitter = self.config.game.save_jitter_sec or 0
    local delay = interval
    if is_first and jitter > 0 then
        local min_delay = interval - jitter
        if min_delay < 1 then
            min_delay = 1
        end
        delay = math.random(min_delay, interval)
    end
    player.save_timer_id = self.timer:after(delay, self, "_on_periodic_save", player.player_id, player)
end

---@param pid string
---@param expected_player game.Player
---@param snapshot game.SaveSnapshot?
function Agent:_commit_async_save_loop(pid, expected_player, snapshot)
    while snapshot ~= nil do
        local ok_commit = expected_player:commit_save_snapshot(snapshot, { wait_commit = false })
        snapshot = nil
        if not ok_commit or self.closing then
            break
        end
        if expected_player.resave_after_flight then
            self.queue:run(pid, function()
                expected_player.resave_after_flight = false
                if self.players[pid] ~= expected_player or self.closing or expected_player.state == "unloaded" then
                    return
                end
                snapshot = expected_player:begin_async_save()
            end)
        end
    end
end

---@param pid string
---@param expected_player game.Player
function Agent:_trigger_async_save(pid, expected_player)
    if self.closing then
        return
    end
    skynet.fork(function()
        local snapshot
        self.queue:run(pid, function()
            if self.players[pid] ~= expected_player or self.closing or expected_player.state == "unloaded" then
                return
            end
            snapshot = expected_player:begin_async_save()
            if snapshot == nil and expected_player.saving and expected_player:has_dirty() then
                expected_player.resave_after_flight = true
            end
        end)
        if snapshot then
            self:_commit_async_save_loop(pid, expected_player, snapshot)
        end
    end)
end

---@param pid string
function Agent:_maybe_trigger_immediate_save(pid)
    local player = self.players[pid]
    if player and player.need_immediate_save and not self.closing and player.state ~= "unloaded" then
        player.need_immediate_save = false
        self:_trigger_async_save(pid, player)
    end
end

---@param pid string
---@param db_addr string?
---@return table[] ops
---@return any? partial_err
function Agent:_claim_inbox_batch(pid, db_addr)
    local ok, ops_or_err, partial_err = pcall(inbox.claim_batch, pid, INBOX_CLAIM_LIMIT, db_addr)
    if not ok then
        log.failure(self.service_name, "claim_inbox", string.format("player_id=%s err=%s", pid, tostring(ops_or_err)))
        return {}, ops_or_err
    end
    local ops = type(ops_or_err) == "table" and ops_or_err or {}
    if partial_err ~= nil then
        log.failure(
            self.service_name,
            "claim_inbox",
            string.format("player_id=%s claimed=%d err=%s", pid, #ops, tostring(partial_err))
        )
    end
    return ops, partial_err
end

---@param pid string
---@param db_addr string?
---@param failed_ops game.FailedInboxOp[]?
function Agent:_mark_failed_sync(pid, db_addr, failed_ops)
    if type(failed_ops) ~= "table" or #failed_ops == 0 then
        return
    end
    for i = 1, #failed_ops do
        local item = failed_ops[i]
        local ok_mark, mark_err = pcall(inbox.mark_failed, item.op_id, item.error, db_addr)
        if not ok_mark then
            log.warn(
                self.service_name,
                "inbox_mark_failed",
                "收件箱毒消息标记 failed 失败 player_id=%s op_id=%s err=%s",
                pid,
                tostring(item.op_id),
                tostring(mark_err)
            )
        end
    end
end

---@param pid string
---@param db_addr string?
---@param failed_ops game.FailedInboxOp[]?
function Agent:_mark_failed_async(pid, db_addr, failed_ops)
    if type(failed_ops) ~= "table" or #failed_ops == 0 then
        return
    end
    skynet.fork(function()
        self:_mark_failed_sync(pid, db_addr, failed_ops)
    end)
end

---@param pid string
function Agent:_schedule_wake_inbox(pid)
    if self.closing then
        return
    end
    skynet.fork(function()
        self:wake_inbox(nil, pid)
    end)
end

---当登录/重连/唤醒在已原子认领收件箱条目后发生关服或前置失效而中止时，
---同步完成应用、`mark_failed` 与 `flush_save()`（落盘并翻 `"done"`），确保不遗留孤儿 `"claimed"`。
---@param player game.Player
---@param ops table[]?
function Agent:_settle_claimed_ops_on_abort(player, ops)
    if type(ops) ~= "table" or #ops == 0 then
        return
    end
    local prev = player_call.set_current_player(player.player_id)
    local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
    local _ = _pc_guard

    player:check_rollover()
    local applied_count, failed_ops = player:apply_claimed_inbox_ops(ops)
    if #failed_ops > 0 then
        self:_mark_failed_sync(player.player_id, player.db_addr, failed_ops)
    end
    if applied_count > 0 then
        local ok_call, res_or_err, flush_err = xpcall(player.flush_save, debug.traceback, player)
        local ok_save = ok_call and res_or_err == true
        if not ok_save then
            log.failure(
                self.service_name,
                "inbox_abort_save",
                string.format(
                    "中止路径收件箱兜底落盘失败 player_id=%s err=%s",
                    player.player_id,
                    tostring(ok_call and flush_err or res_or_err)
                )
            )
        end
    end
end

---@param pid string
---@param post_player game.Player?
---@param post_db_addr string?
---@param failed_ops game.FailedInboxOp[]?
---@param need_save boolean
---@param need_more_inbox boolean
function Agent:_finalize_inbox_post_actions(pid, post_player, post_db_addr, failed_ops, need_save, need_more_inbox)
    if failed_ops and #failed_ops > 0 then
        self:_mark_failed_async(pid, post_db_addr, failed_ops)
    end
    if post_player and post_player.need_immediate_save then
        post_player.need_immediate_save = false
        need_save = true
    end
    if need_save and post_player then
        self:_trigger_async_save(pid, post_player)
    else
        self:_maybe_trigger_immediate_save(pid)
    end
    if need_more_inbox and not self.closing then
        self:_schedule_wake_inbox(pid)
    end
end

---@param pid string
---@param expected_player game.Player
function Agent:_on_periodic_save(pid, expected_player)
    local snapshot
    self.queue:run(pid, function()
        if self.players[pid] ~= expected_player or self.closing or expected_player.state == "unloaded" then
            return
        end
        expected_player.save_timer_id = nil
        self:_schedule_periodic_save(expected_player)
        snapshot = expected_player:begin_async_save()
    end)
    -- 在玩家串行队列外执行 MongoDB 写入，避免存盘 IO 阻塞后续客户端请求。
    if snapshot then
        self:_commit_async_save_loop(pid, expected_player, snapshot)
    end
end

---@param player game.Player
---@param delay_sec number
---@param is_every boolean
---@param module_name string
---@param method string
---@param packed_args table
---@return integer handle
function Agent:_schedule_player_timer(player, delay_sec, is_every, module_name, method, packed_args)
    local meta = { id = nil }
    local id
    if is_every then
        id = self.timer:every(
            delay_sec,
            self,
            "_on_player_timer",
            player.player_id,
            player,
            true,
            meta,
            module_name,
            method,
            packed_args
        )
    else
        id = self.timer:after(
            delay_sec,
            self,
            "_on_player_timer",
            player.player_id,
            player,
            false,
            meta,
            module_name,
            method,
            packed_args
        )
    end
    meta.id = id
    player.timer_handles[id] = true
    return id
end

---@param pid string
---@param expected_player game.Player
---@param is_every boolean
---@param meta { id: integer? }
---@param module_name string
---@param method string
---@param packed_args table
function Agent:_on_player_timer(pid, expected_player, is_every, meta, module_name, method, packed_args)
    self.queue:run(pid, function()
        -- 按对象身份校验（防 ABA：玩家登出重登为新实例时丢弃旧定时器），并拦截已登出、已取消或关服状态。
        if
            self.players[pid] ~= expected_player
            or expected_player.state == "unloaded"
            or expected_player.logged_out
            or self.closing
        then
            return
        end
        if meta and meta.id ~= nil and not expected_player.timer_handles[meta.id] then
            return
        end
        if not is_every and meta and meta.id ~= nil then
            expected_player.timer_handles[meta.id] = nil
        end
        local mod = expected_player.modules[module_name]
        local fn = mod and mod[method]
        if type(fn) ~= "function" then
            log.failure(
                self.service_name,
                "player_timer",
                string.format("回调不存在 player_id=%s module=%s method=%s", pid, tostring(module_name), tostring(method))
            )
            return
        end
        local prev = player_call.set_current_player(pid)
        local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
        local _ = _pc_guard
        local ok, err = xpcall(fn, debug.traceback, mod, table.unpack(packed_args, 1, packed_args.n))
        if not ok then
            log.failure(
                self.service_name,
                "player_timer",
                string.format("player_id=%s module=%s method=%s err=%s", pid, module_name, method, tostring(err))
            )
        end
    end)
    self:_maybe_trigger_immediate_save(pid)
end

---@param player game.Player
function Agent:_enter_grace(player)
    player:detach_session()
    self:_set_player_state(player, "grace")
    local prev = player_call.set_current_player(player.player_id)
    local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
    local _ = _pc_guard
    player:call_hook("on_disconnect")
end

---判断玩家会话租约是否已超出 `session_timeout_sec`（使用单调时钟）。
---@param player game.Player
---@param now number
---@return boolean
function Agent:_is_lease_expired(player, now)
    local timeout = self.config.game.session_timeout_sec
    return (now - player.last_active_at) >= timeout
end

---@param pid string
---@param player game.Player
function Agent:_enqueue_unload(pid, player)
    if self.unload_pending[pid] then
        return
    end
    self.unload_pending[pid] = true
    local tail = self.unload_queue_tail + 1
    self.unload_queue_tail = tail
    self.unload_queue[tail] = { pid = pid, player = player }
end

---@return game.UnloadTask?
function Agent:_pop_unload()
    local head = self.unload_queue_head
    if head > self.unload_queue_tail then
        return nil
    end
    local task = self.unload_queue[head]
    self.unload_queue[head] = nil
    head = head + 1
    if head > self.unload_queue_tail then
        self.unload_queue_head = 1
        self.unload_queue_tail = 0
    else
        self.unload_queue_head = head
    end
    return task
end

function Agent:_run_unload_worker()
    if self.unload_starting > 0 then
        self.unload_starting = self.unload_starting - 1
    end
    local _worker_guard <close> = setmetatable({ owner = self }, UNLOAD_WORKER_GUARD_MT)
    local _ = _worker_guard

    while not self.closing do
        local task = self:_pop_unload()
        if not task then
            break
        end
        local pid = task.pid
        local expected_player = task.player
        do
            local _pid_guard <close> = setmetatable({ owner = self, pid = pid }, UNLOAD_PID_GUARD_MT)
            local _ = _pid_guard
            local ok, err = xpcall(self.queue.run, debug.traceback, self.queue, pid, function()
                self:_unload_expired_player(pid, expected_player)
            end)
            if not ok then
                log.failure(
                    self.service_name,
                    "lease_unload",
                    string.format("player_id=%s err=%s", pid, tostring(err))
                )
            end
        end
    end
end

function Agent:_pump_unload_workers()
    while not self.closing and self.unload_active < self.unload_concurrency do
        local queued = self.unload_queue_tail - self.unload_queue_head + 1
        if queued <= self.unload_starting then
            break
        end
        self.unload_active = self.unload_active + 1
        self.unload_starting = self.unload_starting + 1
        local service = self
        skynet.fork(function()
            service:_run_unload_worker()
        end)
    end
end

---单一租约巡检：纯内存扫描已加载玩家，将到期或到达存盘重试时间的玩家按 pid 去重派发给有限并发异步卸载协程，
---绝不在扫描协程内同步执行存盘 IO，防止单玩家慢盘拖停其他玩家卸载。
function Agent:_on_lease_scan()
    if self.closing then
        return
    end
    local now = self:_monotonic_sec()
    for pid, player in pairs(self.players) do
        if not self.busy[pid] and not self.unload_pending[pid] then
            if not player.logged_out and self:_is_lease_expired(player, now) then
                self:_enqueue_unload(pid, player)
            elseif player.logged_out and (player.next_save_retry_at or 0) <= now then
                self:_enqueue_unload(pid, player)
            end
        end
    end
    self:_pump_unload_workers()
end

---@param pid string
---@param expected_player game.Player
function Agent:_unload_expired_player(pid, expected_player)
    if self.players[pid] ~= expected_player or self.closing or self.busy[pid] then
        return
    end
    local now = self:_monotonic_sec()
    local timeout = self.config.game.session_timeout_sec
    if not expected_player.logged_out and not self:_is_lease_expired(expected_player, now) then
        return
    end
    if expected_player.logged_out and (expected_player.next_save_retry_at or 0) > now then
        return
    end

    self.busy[pid] = "unloading"
    local _busy_guard <close> = setmetatable({ owner = self, pid = pid, state = "unloading" }, BUSY_GUARD_MT)
    local _ = _busy_guard

    local prev = player_call.set_current_player(pid)
    local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
    local _ = _pc_guard

    if expected_player:has_session() then
        expected_player:send_kick(game_error.KICK_IDLE_TIMEOUT, false, "session timeout")
    end
    if expected_player.state == "online" then
        self:_set_player_state(expected_player, "grace")
        expected_player:call_hook("on_disconnect")
    end
    if not expected_player.logged_out then
        expected_player:call_hook("on_logout")
        expected_player.logged_out = true
        expected_player:cancel_all_timers()
    end

    local ok_call, res_or_err, flush_err = xpcall(expected_player.handoff_save, debug.traceback, expected_player)
    local ok_save = ok_call and res_or_err == true
    local save_err = ok_call and flush_err or res_or_err
    if not ok_save then
        -- Database 未能接管数据时绝不驱逐内存玩家，保留待交接增量并按固定间隔重试。
        log.failure(
            self.service_name,
            "lease_save",
            string.format(
                "player_id=%s dirty=%s err=%s",
                pid,
                table.concat(expected_player:dirty_module_names(), ","),
                tostring(save_err)
            )
        )
        expected_player.next_save_retry_at = self:_monotonic_sec() + math.min(timeout, SAVE_RETRY_SEC)
        return
    end

    self:_unregister_player(expected_player)
    expected_player:destroy()
end

---@param _ base.CommandContext
---@param req table
---@return table
function Agent:login(_, req)
    if
        type(req) ~= "table"
        or type(req.player_id) ~= "string"
        or req.player_id == ""
        or type(req.budget_ticks) ~= "number"
        or math.type(req.budget_ticks) ~= "integer"
        or req.budget_ticks < 1
    then
        return { ok = false, code = game_error.BAD_REQUEST, error = "invalid login request" }
    end
    local pid = req.player_id
    if self.closing then
        return { ok = false, code = game_error.SERVER_BUSY, error = "agent closing" }
    end
    if type(req.topology_hash) == "string" and req.topology_hash ~= "" and req.topology_hash ~= self.topology_hash then
        return { ok = false, code = game_error.SERVER_BUSY, error = "topology mismatch" }
    end
    if self.busy[pid] then
        return { ok = false, code = game_error.BUSY, error = "player transition in progress" }
    end

    local started_at = skynet.now()
    local budget_ticks = req.budget_ticks
    if self:_remaining_budget_ticks(budget_ticks, started_at) <= 0 then
        return { ok = false, code = game_error.SERVER_BUSY, error = "login timeout" }
    end

    local post_player = nil
    local post_db_addr = nil
    local post_failed_ops = nil
    local need_save = false
    local need_more_inbox = false

    local res = self.queue:run(pid, function()
        if self.closing then
            return { ok = false, code = game_error.SERVER_BUSY, error = "agent closing" }
        end
        if self.busy[pid] then
            return { ok = false, code = game_error.BUSY, error = "player transition in progress" }
        end
        if self:_remaining_budget_ticks(budget_ticks, started_at) <= 0 then
            return { ok = false, code = game_error.SERVER_BUSY, error = "login timeout" }
        end
        self.busy[pid] = "logging_in"
        local _busy_guard <close> = setmetatable({ owner = self, pid = pid, state = "logging_in" }, BUSY_GUARD_MT)
        local _ = _busy_guard

        local prev = player_call.set_current_player(pid)
        local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
        local _ = _pc_guard

        local is_new_loaded = self.players[pid] == nil
        local player = self.players[pid]
        local function abort_new_player()
            if is_new_loaded and player ~= nil and self.players[pid] ~= player then
                player:destroy()
            end
        end

        if is_new_loaded then
            local rem_db = self:_remaining_budget_ticks(budget_ticks, started_at)
            if rem_db <= 0 then
                return { ok = false, code = game_error.SERVER_BUSY, error = "login timeout" }
            end
            local find_code, load_res = network_rpc.call_timeout(
                ".database",
                math.min(DB_LOAD_TIMEOUT_TICKS, rem_db),
                "load_player",
                pid
            )
            if find_code == base_error.timeout then
                return { ok = false, code = game_error.SERVER_BUSY, error = "load player db timeout" }
            end
            if find_code ~= base_error.succ or type(load_res) ~= "table" then
                return { ok = false, code = game_error.INTERNAL_ERROR, error = "load player db failed" }
            end
            if not load_res.ok then
                if load_res.status == "busy" then
                    return { ok = false, code = game_error.BUSY, error = "player save pending" }
                end
                if load_res.status == "unavailable" then
                    return { ok = false, code = game_error.SERVER_BUSY, error = "load player db unavailable" }
                end
                return {
                    ok = false,
                    code = game_error.INTERNAL_ERROR,
                    error = tostring(load_res.error or "load player db failed"),
                }
            end
            local doc = load_res.doc
            if self.closing then
                return { ok = false, code = game_error.SERVER_BUSY, error = "agent closing" }
            end

            player = Player:new({
                player_id = pid,
                account = req.account or "",
                is_gm = req.is_gm == true,
                registry = self.registry,
                agent = self,
                config = self.config,
            })

            if doc == nil then
                local ok_create = player:create_initial_doc()
                if not ok_create then
                    abort_new_player()
                    return { ok = false, code = game_error.INTERNAL_ERROR, error = "create player failed" }
                end
            else
                -- fail-closed：任意模块反序列化报错立即拒绝登录，绝不登记内存或覆写存档。
                local ok_load = player:load(doc)
                if not ok_load then
                    abort_new_player()
                    return { ok = false, code = game_error.INTERNAL_ERROR, error = "load player failed" }
                end
            end
        end

        local ok_mig, applied_mig, failed_mig = Migrations.apply(player)
        if not ok_mig then
            abort_new_player()
            return {
                ok = false,
                code = game_error.INTERNAL_ERROR,
                error = "player migration failed: " .. tostring(failed_mig or "unknown"),
            }
        end
        if applied_mig > 0 then
            player:save()
        end

        if self.closing then
            abort_new_player()
            return { ok = false, code = game_error.SERVER_BUSY, error = "agent closing" }
        end

        if self:_remaining_budget_ticks(budget_ticks, started_at) <= 0 then
            abort_new_player()
            return { ok = false, code = game_error.SERVER_BUSY, error = "login timeout" }
        end

        -- 先完成收件箱原子认领，再踢旧会话、绑定新会话并采集 LoginRes，避免让出期间产生副作用或提前发帧。
        local inbox_ops, claim_err = self:_claim_inbox_batch(pid, player.db_addr)

        if self.closing or self:_remaining_budget_ticks(budget_ticks, started_at) <= 0 then
            if is_new_loaded or self.players[pid] == player then
                self:_settle_claimed_ops_on_abort(player, inbox_ops)
            end
            abort_new_player()
            return {
                ok = false,
                code = game_error.SERVER_BUSY,
                error = self.closing and "agent closing" or "login timeout",
            }
        end
        if not is_new_loaded and self.players[pid] ~= player then
            return { ok = false, code = game_error.BUSY, error = "player state changed" }
        end

        if is_new_loaded then
            self:_register_player(player)
        else
            if player:has_session() then
                player:send_kick(game_error.KICK_DUPLICATE_LOGIN, true, "duplicate login")
            end
            if player.state == "online" then
                player:call_hook("on_disconnect")
            end
            player.logged_out = false
            player.next_save_retry_at = 0
            if type(req.account) == "string" and req.account ~= "" then
                player.data.account = req.account
            end
            player.is_gm = req.is_gm == true
        end

        player.data.last_login_at = clock.now()

        player:bind_session(
            req.gate_node,
            req.gate_service,
            req.gate_boot,
            req.session_id,
            req.ip,
            req.client_version,
            req.client_info
        )
        -- 完整登录仅进入已鉴权态（authed）：不计在线、不发业务推送、不消耗业务 sid，待客户端初始化后发 ReadyReq 上线。
        self:_set_player_state(player, "authed")
        player:touch_activity()
        player:clear_replay_ring()
        player.resume_token = crypto.random_hex(32)

        player:check_rollover()
        if #inbox_ops > 0 then
            local applied_count, failed_ops = player:apply_claimed_inbox_ops(inbox_ops)
            post_db_addr = player.db_addr
            post_failed_ops = failed_ops
            if applied_count > 0 then
                post_player = player
                need_save = true
            end
            if claim_err == nil and #inbox_ops >= INBOX_CLAIM_LIMIT then
                need_more_inbox = true
            end
        end

        self:_schedule_periodic_save(player, is_new_loaded)
        local login_res_frame = protocol.encode_response("LoginRes", {
            player_id = pid,
            resume_token = player.resume_token,
            server_version = self.server_version,
            server_time = clock.now_ms(),
            maintain_at = req.maintain_at or 0,
        }, req.seq or 0, 0)

        return { ok = true, player_id = pid, game_boot = self.game_boot, frames = { login_res_frame } }
    end)

    self:_finalize_inbox_post_actions(pid, post_player, post_db_addr, post_failed_ops, need_save, need_more_inbox)
    return res
end

---@param _ base.CommandContext
---@param req table
---@return table
function Agent:reconnect(_, req)
    if
        type(req) ~= "table"
        or type(req.player_id) ~= "string"
        or req.player_id == ""
        or type(req.budget_ticks) ~= "number"
        or math.type(req.budget_ticks) ~= "integer"
        or req.budget_ticks < 1
    then
        return { ok = false, code = game_error.BAD_REQUEST, error = "invalid reconnect request" }
    end
    local pid = req.player_id
    if self.closing then
        return { ok = false, code = game_error.SERVER_BUSY, error = "agent closing" }
    end
    if type(req.topology_hash) == "string" and req.topology_hash ~= "" and req.topology_hash ~= self.topology_hash then
        return { ok = false, code = game_error.SERVER_BUSY, error = "topology mismatch" }
    end
    if self.busy[pid] then
        return { ok = false, code = game_error.BUSY, error = "player transition in progress" }
    end

    local started_at = skynet.now()
    local budget_ticks = req.budget_ticks
    if self:_remaining_budget_ticks(budget_ticks, started_at) <= 0 then
        return { ok = false, code = game_error.SERVER_BUSY, error = "reconnect timeout" }
    end

    local res = self.queue:run(pid, function()
        if self.closing then
            return { ok = false, code = game_error.SERVER_BUSY, error = "agent closing" }
        end
        if self.busy[pid] then
            return { ok = false, code = game_error.BUSY, error = "player transition in progress" }
        end
        if self:_remaining_budget_ticks(budget_ticks, started_at) <= 0 then
            return { ok = false, code = game_error.SERVER_BUSY, error = "reconnect timeout" }
        end
        self.busy[pid] = "reconnecting"
        local _busy_guard <close> = setmetatable({ owner = self, pid = pid, state = "reconnecting" }, BUSY_GUARD_MT)
        local _ = _busy_guard

        local player = self.players[pid]
        local last_sid = req.last_sid or 0
        -- 仅允许已就绪会话（online/grace）重连；未完成 Ready（authed）或租约过期一律返回 SESSION_EXPIRED 退回完整登录。
        if
            player == nil
            or player.logged_out
            or (player.state ~= "grace" and player.state ~= "online")
            or self:_is_lease_expired(player, self:_monotonic_sec())
            or type(player.resume_token) ~= "string"
            or not crypto.equals(player.resume_token, req.resume_token)
            or not player:can_replay(last_sid)
        then
            return { ok = false, code = game_error.SESSION_EXPIRED, error = "session expired" }
        end

        -- 4G/WiFi 切换或旧网关崩溃时旧连接可能尚未断开，先踢掉旧连接再绑定新连接。
        if player:has_session() then
            player:send_kick(game_error.KICK_DUPLICATE_LOGIN, true, "reconnected from new session")
        end

        player:bind_session(
            req.gate_node,
            req.gate_service,
            req.gate_boot,
            req.session_id,
            req.ip,
            player.client_version,
            player.client_info
        )
        self:_set_player_state(player, "online")
        player:touch_activity()
        player.resume_token = crypto.random_hex(32)

        local head_sid = player.head_sid
        local replay_frames = player:frames_since(last_sid)

        local collector = self:_new_auth_collector()
        player:set_auth_frame_collector(collector)
        local _col_guard <close> = setmetatable({ player = player }, AUTH_COLLECTOR_GUARD_MT)
        local _ = _col_guard

        -- 顺序硬约束：先采集 ReconnectRes(sid=0)，再按序重放遗漏帧，最后同步跨天与 on_reconnect（已就绪重连不再同步查收件箱）。
        player:send_response("ReconnectRes", {
            player_id = pid,
            resume_token = player.resume_token,
            server_time = clock.now_ms(),
            head_sid = head_sid,
        }, req.seq or 0, { untracked = true })

        for i = 1, #replay_frames do
            self:_collect_or_enqueue(collector, req, replay_frames[i])
        end

        local prev = player_call.set_current_player(pid)
        local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
        local _ = _pc_guard

        player:check_rollover()
        player:call_hook("on_reconnect")

        local auth_frames = self:_flush_auth_collector(collector, req)

        return { ok = true, player_id = pid, game_boot = self.game_boot, frames = auth_frames }
    end)

    self:_maybe_trigger_immediate_save(pid)
    return res
end

---@param player game.Player
---@param seq integer
---@param payload string
---@return integer? err_code
function Agent:_handle_client_gm(player, seq, payload)
    local client_enabled = self.config ~= nil and self.config.gm ~= nil and self.config.gm.client_enabled == true
    if not (client_enabled or player:has_gm_privilege()) then
        audit.emit("gm_client", {
            player_id = player.player_id,
            ok = false,
            code = game_error.FORBIDDEN,
            error = "gm forbidden",
        })
        player:send_error(game_error.FORBIDDEN, seq, "gm forbidden", "GmRes")
        return game_error.FORBIDDEN
    end

    local ok_dec, req = pcall(protocol.decode_payload, "GmReq", payload or "")
    if not ok_dec or type(req) ~= "table" or type(req.command) ~= "string" or req.command == "" then
        audit.emit("gm_client", {
            player_id = player.player_id,
            ok = false,
            code = game_error.BAD_REQUEST,
            error = "invalid GmReq",
        })
        player:send_error(game_error.BAD_REQUEST, seq, "invalid GmReq", "GmRes")
        return game_error.BAD_REQUEST
    end

    local args = {}
    if type(req.args_json) == "string" and req.args_json ~= "" then
        local decoded, dec_err = cjson.decode(req.args_json)
        local first_char = req.args_json:match("^%s*(.)")
        if dec_err ~= nil or type(decoded) ~= "table" or first_char ~= "{" then
            audit.emit("gm_client", {
                player_id = player.player_id,
                command = req.command,
                ok = false,
                code = game_error.BAD_REQUEST,
                error = "invalid args_json",
            })
            player:send_error(game_error.BAD_REQUEST, seq, "invalid args_json", "GmRes")
            return game_error.BAD_REQUEST
        end
        args = strip_json_null(decoded, cjson.null)
    end

    -- 客户端 GmReq 严格限定为当前玩家自身已注册的 module.gm 命令，绝不转发服级 GM。
    local gm_route = self.registry:get_gm(req.command)
    if not gm_route then
        audit.emit("gm_client", {
            player_id = player.player_id,
            command = req.command,
            ok = false,
            code = game_error.NOT_FOUND,
            error = "unknown_command",
        })
        player:send_error(game_error.NOT_FOUND, seq, "unknown gm command", "GmRes")
        return game_error.NOT_FOUND
    end

    local mod = player.modules[gm_route.module_name]
    local fn = mod and mod[gm_route.method]
    if type(fn) ~= "function" then
        audit.emit("gm_client", {
            player_id = player.player_id,
            command = req.command,
            ok = false,
            code = game_error.INTERNAL_ERROR,
            error = "gm handler missing",
        })
        player:send_error(game_error.INTERNAL_ERROR, seq, "gm handler missing", "GmRes")
        return game_error.INTERNAL_ERROR
    end

    local ok_call, res, err_code, err_msg = xpcall(fn, debug.traceback, mod, args)
    if not ok_call then
        log.failure(self.service_name, "client_gm", res)
        audit.emit("gm_client", {
            player_id = player.player_id,
            command = req.command,
            ok = false,
            code = game_error.INTERNAL_ERROR,
            error = "gm execution error",
        })
        player:send_error(game_error.INTERNAL_ERROR, seq, "gm execution error", "GmRes")
        return game_error.INTERNAL_ERROR
    end
    if res == nil and err_code ~= nil then
        audit.emit("gm_client", {
            player_id = player.player_id,
            command = req.command,
            ok = false,
            code = err_code,
            error = err_msg or "",
        })
        player:send_error(err_code, seq, err_msg or "", "GmRes")
        return err_code
    end

    local encoded_res, enc_err = cjson.encode(res ~= nil and res or { ok = true })
    if type(encoded_res) ~= "string" then
        log.failure(self.service_name, "client_gm", enc_err)
        audit.emit("gm_client", {
            player_id = player.player_id,
            command = req.command,
            ok = false,
            code = game_error.INTERNAL_ERROR,
            error = "encode gm result failed",
        })
        player:send_error(game_error.INTERNAL_ERROR, seq, "encode gm result failed", "GmRes")
        return game_error.INTERNAL_ERROR
    end

    audit.emit("gm_client", {
        player_id = player.player_id,
        command = req.command,
        ok = true,
    })
    local ok_send, send_err = pcall(player.send_response, player, "GmRes", {
        result_json = encoded_res,
    }, seq)
    if not ok_send then
        log.failure(self.service_name, "client_gm", send_err)
        player:send_error(game_error.INTERNAL_ERROR, seq, "encode gm response failed", "GmRes")
        return game_error.INTERNAL_ERROR
    end
    return nil
end

---@param player game.Player
---@param seq integer
---@param payload string
---@return integer? err_code
function Agent:_handle_ready(player, seq, payload)
    local ok_dec, body = pcall(protocol.decode_payload, "ReadyReq", payload)
    if not ok_dec or type(body) ~= "table" then
        player:send_error(game_error.BAD_REQUEST, seq, "invalid ReadyReq", "ReadyRes", { untracked = true })
        return game_error.BAD_REQUEST
    end

    -- 首次 Ready 前仍在 authed 态同步跨天（只更新持久状态不提前发 NewDayPush）；重复 Ready 在 online 态正常跨天。
    player:check_rollover()

    if player.state == "authed" then
        -- 保持 authed 态执行一次性上线初始化，避免 on_login 中直接或间接产生的增量推送抢在 on_ready 全量同步之前。
        player:call_hook("on_login")
        self:_set_player_state(player, "online")
    end

    -- 全量同步可重入：重复 Ready 不重复计在线、不重跑 on_login、不清空 head_sid/回放环。
    player:call_hook("on_ready")

    player:send_response("ReadyRes", {
        server_time = clock.now_ms(),
        head_sid = player.head_sid,
    }, seq, { untracked = true })
    return nil
end

---@param pid string
---@param gate_node string
---@param gate_service string
---@param gate_boot string
---@param session_id integer
---@param msg_id integer
---@param seq integer
---@param payload string
---@return string msg_label
---@return integer? err_code
function Agent:_dispatch_client_request(pid, gate_node, gate_service, gate_boot, session_id, msg_id, seq, payload)
    local is_ping_req = self.ping_req_id ~= nil and msg_id == self.ping_req_id
    local is_ready_req = self.ready_req_id ~= nil and msg_id == self.ready_req_id
    local is_gm_req = self.gm_req_id ~= nil and msg_id == self.gm_req_id
    local route_entry = (not is_ping_req and not is_ready_req and not is_gm_req) and self.registry:get_request(msg_id)
        or nil
    local msg_label = is_ping_req and "PingReq"
        or (
            is_ready_req and "ReadyReq"
            or (is_gm_req and "GmReq" or (route_entry and route_entry.req_name or "__unknown__"))
        )

    local player = self.players[pid]
    if
        not player
        or player.logged_out
        or (player.state ~= "online" and player.state ~= "authed")
        or not player:matches_session(gate_node, gate_service, gate_boot, session_id)
    then
        local frame = protocol.encode_error(game_error.SESSION_EXPIRED, seq, 0, "session expired")
        self:enqueue_frame(gate_node, gate_service, gate_boot, session_id, frame)
        return msg_label, game_error.SESSION_EXPIRED
    end

    player:touch_activity()

    local prev = player_call.set_current_player(pid)
    local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
    local _ = _pc_guard

    if is_ping_req then
        player:check_rollover()
        local ok_ping, ping_body = pcall(protocol.decode_payload, "PingReq", payload)
        if not ok_ping or type(ping_body) ~= "table" then
            player:send_error(game_error.BAD_REQUEST, seq, "invalid PingReq", "PingRes", { untracked = true })
            return msg_label, game_error.BAD_REQUEST
        end
        player:send_response("PingRes", {
            client_time = ping_body.client_time or 0,
            server_time = clock.now_ms(),
            head_sid = player.head_sid,
        }, seq, { untracked = true })
        return msg_label, nil
    end

    if is_ready_req then
        return msg_label, self:_handle_ready(player, seq, payload)
    end

    if player.state ~= "online" then
        local err_res_name = is_gm_req and "GmRes" or (route_entry and route_entry.res_name or nil)
        player:send_error(game_error.BAD_REQUEST, seq, "not ready", err_res_name, { untracked = true })
        return msg_label, game_error.BAD_REQUEST
    end

    player:check_rollover()

    if is_gm_req then
        return msg_label, self:_handle_client_gm(player, seq, payload)
    end

    if not route_entry then
        player:send_error(game_error.NOT_FOUND, seq, "unknown message id")
        return msg_label, game_error.NOT_FOUND
    end

    local ok_dec, body = pcall(protocol.decode_payload, route_entry.req_name, payload)
    if not ok_dec then
        player:send_error(game_error.BAD_REQUEST, seq, "invalid request payload", route_entry.res_name)
        return msg_label, game_error.BAD_REQUEST
    end

    local mod = player.modules[route_entry.module_name]
    local fn = mod and mod[route_entry.method]
    if type(fn) ~= "function" then
        log.failure(
            self.service_name,
            route_entry.req_name,
            string.format("处理器不存在 module=%s method=%s", route_entry.module_name, route_entry.method)
        )
        player:send_error(game_error.INTERNAL_ERROR, seq, "handler missing", route_entry.res_name)
        return msg_label, game_error.INTERNAL_ERROR
    end

    local ok_call, res_body, err_code, err_msg = xpcall(fn, debug.traceback, mod, body)
    if not ok_call then
        log.failure(
            self.service_name,
            route_entry.req_name,
            string.format("player_id=%s err=%s", pid, tostring(res_body))
        )
        player:send_error(game_error.INTERNAL_ERROR, seq, "internal error", route_entry.res_name)
        return msg_label, game_error.INTERNAL_ERROR
    end

    if res_body == nil then
        local resolved_code = (type(err_code) == "number" and err_code ~= 0) and err_code or game_error.INTERNAL_ERROR
        local safe_msg = type(err_msg) == "string" and err_msg or ""
        local ok_err, send_err = pcall(player.send_error, player, resolved_code, seq, safe_msg, route_entry.res_name)
        if not ok_err then
            log.failure(self.service_name, route_entry.res_name, send_err)
            player:send_error(game_error.INTERNAL_ERROR, seq, "internal error", route_entry.res_name)
            return msg_label, game_error.INTERNAL_ERROR
        end
        return msg_label, resolved_code
    end

    local ok_send, send_err = pcall(player.send_response, player, route_entry.res_name, res_body, seq)
    if not ok_send then
        log.failure(
            self.service_name,
            route_entry.res_name,
            string.format("编码响应失败 player_id=%s err=%s", pid, tostring(send_err))
        )
        player:send_error(game_error.INTERNAL_ERROR, seq, "encode response failed", route_entry.res_name)
        return msg_label, game_error.INTERNAL_ERROR
    end
    return msg_label, nil
end

---@param _ base.CommandContext
---@param pid string
---@param gate_node string
---@param gate_service string
---@param gate_boot string
---@param session_id integer
---@param msg_id integer
---@param seq integer
---@param payload string
function Agent:client(_, pid, gate_node, gate_service, gate_boot, session_id, msg_id, seq, payload)
    if self.closing then
        return
    end
    -- 严禁在进入 keyed_queue 前产生任何让出，保证单玩家客户端消息严格保序。
    self.queue:run(pid, function()
        local started, scale = clock_start()
        local msg_label, err_code = self:_dispatch_client_request(
            pid,
            gate_node,
            gate_service,
            gate_boot,
            session_id,
            msg_id,
            seq or 0,
            payload or ""
        )
        self:_record_request(msg_label, clock_elapsed(started, scale), err_code)
    end)
    self:_maybe_trigger_immediate_save(pid)
end

---@param _ base.CommandContext
---@param pid string
---@param gate_node string
---@param gate_service string
---@param gate_boot string
---@param session_id integer
function Agent:disconnect(_, pid, gate_node, gate_service, gate_boot, session_id)
    self.queue:run(pid, function()
        local player = self.players[pid]
        if not player or not player:matches_session(gate_node, gate_service, gate_boot, session_id) then
            return
        end
        if player.state == "online" then
            self:_enter_grace(player)
        else
            -- 未完成 Ready 前断线：仅解绑连接并失效重连令牌，不进 grace、不触 on_disconnect，下次须走完整登录。
            player:detach_session()
            player.resume_token = nil
        end
    end)
end

---按玩家分派非阻塞操作：空闲玩家同步直跑以零开销严格保序，繁忙玩家独立 fork 排队以彻底消除队头阻塞。
---@param pid string
---@param fn fun()
function Agent:_dispatch_player_async(pid, fn)
    if self.queue:pending(pid) == 0 then
        self.queue:run(pid, fn)
        return
    end
    skynet.fork(function()
        self.queue:run(pid, fn)
    end)
end

---并行覆盖一批玩家并等待全部完成：空闲玩家同步直跑，繁忙玩家并发 fork 避免串行队头叠加超时。
---@param pids string[]
---@param fn fun(pid: string)
function Agent:_run_players_parallel(pids, fn)
    local busy_pids = {}
    for i = 1, #pids do
        local pid = pids[i]
        if self.queue:pending(pid) == 0 then
            local ok, err = xpcall(self.queue.run, debug.traceback, self.queue, pid, function()
                fn(pid)
            end)
            if not ok then
                log.failure(
                    self.service_name,
                    "parallel_player",
                    string.format("player_id=%s err=%s", pid, tostring(err))
                )
            end
        else
            busy_pids[#busy_pids + 1] = pid
        end
    end
    if #busy_pids == 0 then
        return
    end
    local remaining = #busy_pids
    local done_co = coroutine.running()
    for i = 1, #busy_pids do
        local pid = busy_pids[i]
        skynet.fork(function()
            local ok, err = xpcall(self.queue.run, debug.traceback, self.queue, pid, function()
                fn(pid)
            end)
            if not ok then
                log.failure(
                    self.service_name,
                    "parallel_player",
                    string.format("player_id=%s err=%s", pid, tostring(err))
                )
            end
            remaining = remaining - 1
            if remaining == 0 and done_co ~= nil then
                skynet.wakeup(done_co)
            end
        end)
    end
    if remaining > 0 then
        skynet.wait(done_co)
    end
end

---@param _ base.CommandContext
---@param pid string
---@param msg_id integer
---@param payload string
function Agent:push(_, pid, msg_id, payload)
    if not self.players[pid] and not self.busy[pid] then
        return
    end
    self.queue:run(pid, function()
        local player = self.players[pid]
        if player and player:can_push() then
            player:send_raw_push(msg_id, payload)
        end
    end)
end

---@param _ base.CommandContext
---@param player_ids string[]
---@param msg_id integer
---@param payload string
function Agent:push_many(_, player_ids, msg_id, payload)
    if type(player_ids) ~= "table" then
        return
    end
    for i = 1, #player_ids do
        local pid = player_ids[i]
        if self.players[pid] or self.busy[pid] then
            self:_dispatch_player_async(pid, function()
                local player = self.players[pid]
                if player and player:can_push() then
                    player:send_raw_push(msg_id, payload)
                end
            end)
        end
    end
end

---@param _ base.CommandContext
---@param msg_id integer
---@param payload string
function Agent:broadcast(_, msg_id, payload)
    local seen = {}
    local pids = {}
    for pid in pairs(self.players) do
        seen[pid] = true
        pids[#pids + 1] = pid
    end
    for pid in pairs(self.busy) do
        if not seen[pid] then
            seen[pid] = true
            pids[#pids + 1] = pid
        end
    end
    for i = 1, #pids do
        local pid = pids[i]
        self:_dispatch_player_async(pid, function()
            local player = self.players[pid]
            if player and player:can_push() then
                player:send_raw_push(msg_id, payload)
            end
        end)
    end
end

---@param _ base.CommandContext
---@param pid string
---@param reason integer
---@param fatal boolean
---@param message string?
---@return boolean
function Agent:kick(_, pid, reason, fatal, message)
    if not self.players[pid] and not self.busy[pid] then
        return false
    end
    return self.queue:run(pid, function()
        local player = self.players[pid]
        if not player or player.state == "unloaded" then
            return false
        end
        local is_fatal = fatal ~= false
        if is_fatal then
            -- 致命踢出使重连令牌失效，防止封禁/管理员踢人后通过 ReconnectReq 绕过。
            player.resume_token = nil
        end
        local had_session = player:has_session()
        if had_session then
            player:send_kick(reason, is_fatal, message or "")
        end
        if player.state == "online" then
            self:_enter_grace(player)
        elseif player.state == "authed" then
            player.resume_token = nil
        end
        return true
    end)
end

---@param _ base.CommandContext
---@param reason integer?
---@param fatal boolean?
---@param message string?
---@return { kicked: integer }
function Agent:kick_all(_, reason, fatal, message)
    local kick_reason = to_exact_integer(reason) or game_error.KICK_ADMIN
    local is_fatal = fatal ~= false
    local kick_msg = type(message) == "string" and message or "kicked by admin"

    local seen = {}
    local pids = {}
    for pid in pairs(self.players) do
        seen[pid] = true
        pids[#pids + 1] = pid
    end
    -- 包含正在 logging_in / reconnecting 过渡态的玩家，避免维护清人遗漏登录途中的连接。
    for pid in pairs(self.busy) do
        if not seen[pid] then
            seen[pid] = true
            pids[#pids + 1] = pid
        end
    end

    local kicked = 0
    self:_run_players_parallel(pids, function(pid)
        local player = self.players[pid]
        if not player or player.state == "unloaded" then
            return
        end
        if is_fatal then
            player.resume_token = nil
        end
        if player:has_session() then
            player:send_kick(kick_reason, is_fatal, kick_msg)
            kicked = kicked + 1
        end
        if player.state == "online" then
            self:_enter_grace(player)
        elseif player.state == "authed" then
            player.resume_token = nil
        end
    end)
    return { kicked = kicked }
end

---关服前停接客并统一踢出在线玩家：设置 `self.closing = true` 拦截跨节点路由的新登录/重连与客户端业务帧，
---再复用 `kick_all` 向网关下发 `KICK_SERVER_SHUTDOWN`（不等待客户端确认）。普通 GM `kick_all` 不受影响。
---@param context base.CommandContext
---@param message string?
---@return { kicked: integer }
function Agent:shutdown_kick(context, message)
    self.closing = true
    return self:kick_all(context, game_error.KICK_SERVER_SHUTDOWN, false, message or "server shutting down")
end

---@param _ base.CommandContext
---@param offset_sec integer
---@param trigger_rollover boolean?
---@return table
function Agent:set_clock_offset(_, offset_sec, trigger_rollover)
    local env_name = self.config and self.config.runtime and self.config.runtime.env
    if env_name == "prod" or type(env_name) ~= "string" or env_name == "" then
        return { ok = false, code = game_error.FORBIDDEN, error = "clock_offset forbidden in prod" }
    end
    local parsed_offset = to_exact_integer(offset_sec)
    if parsed_offset == nil then
        return { ok = false, code = game_error.BAD_REQUEST, error = "offset_sec must be an integer" }
    end

    clock.set_offset(parsed_offset, env_name)

    local rolled_day_count = 0
    local rolled_week_count = 0
    if trigger_rollover ~= false then
        local pids = {}
        for pid, player in pairs(self.players) do
            if player.state == "online" and not player.logged_out then
                pids[#pids + 1] = pid
            end
        end
        self:_run_players_parallel(pids, function(pid)
            local player = self.players[pid]
            if player and player.state == "online" and not player.logged_out then
                local prev = player_call.set_current_player(pid)
                local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
                local _ = _pc_guard
                local rolled_day, rolled_week = player:check_rollover()
                if rolled_day then
                    rolled_day_count = rolled_day_count + 1
                end
                if rolled_week then
                    rolled_week_count = rolled_week_count + 1
                end
            end
        end)
        self:_flush_all_outboxes()
    end

    return {
        ok = true,
        offset_sec = clock.get_offset(),
        now = clock.now(),
        rolled_day = rolled_day_count,
        rolled_week = rolled_week_count,
    }
end

---@param _ base.CommandContext
---@param pid string
---@param module_name string
---@param cmd_name string
---@param args any?
---@return table
function Agent:player_cmd(_, pid, module_name, cmd_name, args)
    local route_entry = self.registry:get_command(module_name, cmd_name)
    if not route_entry then
        return { ok = false, code = game_error.NOT_FOUND, error = "unknown player command" }
    end
    if not self.players[pid] and not self.busy[pid] then
        return { ok = false, code = game_error.NOT_ONLINE, error = "player not online" }
    end

    local res = self.queue:run(pid, function()
        local player = self.players[pid]
        if
            not player
            or player.logged_out
            or (player.state ~= "online" and player.state ~= "grace" and player.state ~= "authed")
        then
            return { ok = false, code = game_error.NOT_ONLINE, error = "player not online" }
        end

        local prev = player_call.set_current_player(pid)
        local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
        local _ = _pc_guard

        player:check_rollover()

        local mod = player.modules[route_entry.module_name]
        local fn = mod and mod[route_entry.method]
        if type(fn) ~= "function" then
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "player command handler missing" }
        end
        local ok_call, cmd_res, err_code, err_msg = xpcall(fn, debug.traceback, mod, args or {})
        if not ok_call then
            log.failure(
                self.service_name,
                "player_cmd",
                string.format("player_id=%s module=%s cmd=%s err=%s", pid, module_name, cmd_name, tostring(cmd_res))
            )
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "player_cmd failed" }
        end
        if cmd_res == nil and err_code ~= nil then
            return { ok = false, code = err_code, error = err_msg or "" }
        end
        return { ok = true, result = cmd_res }
    end)
    self:_maybe_trigger_immediate_save(pid)
    return res
end

---@param _ base.CommandContext
---@param pid string
---@param command string
---@param args table?
---@return table
function Agent:player_gm(_, pid, command, args)
    local gm_route = self.registry:get_gm(command)
    if not gm_route then
        return { ok = false, code = game_error.NOT_FOUND, error = "unknown_command" }
    end
    if not self.players[pid] and not self.busy[pid] then
        return { ok = false, code = game_error.NOT_ONLINE, error = "player not online" }
    end

    local res = self.queue:run(pid, function()
        local player = self.players[pid]
        if
            not player
            or player.logged_out
            or (player.state ~= "online" and player.state ~= "grace" and player.state ~= "authed")
        then
            return { ok = false, code = game_error.NOT_ONLINE, error = "player not online" }
        end

        local prev = player_call.set_current_player(pid)
        local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
        local _ = _pc_guard

        player:check_rollover()

        local mod = player.modules[gm_route.module_name]
        local fn = mod and mod[gm_route.method]
        if type(fn) ~= "function" then
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "player gm handler missing" }
        end
        local ok_call, gm_res, err_code, err_msg = xpcall(fn, debug.traceback, mod, args or {})
        if not ok_call then
            log.failure(
                self.service_name,
                "player_gm",
                string.format("player_id=%s command=%s err=%s", pid, tostring(command), tostring(gm_res))
            )
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "player_gm failed" }
        end
        if gm_res == nil and err_code ~= nil then
            return { ok = false, code = err_code, error = err_msg or "" }
        end
        return { ok = true, result = gm_res }
    end)
    self:_maybe_trigger_immediate_save(pid)
    return res
end

---@param _ base.CommandContext?
---@param pid string
function Agent:wake_inbox(_, pid)
    if self.closing or (not self.players[pid] and not self.busy[pid]) then
        return
    end
    local post_player = nil
    local post_db_addr = nil
    local post_failed_ops = nil
    local need_save = false
    local need_more_inbox = false

    self.queue:run(pid, function()
        local player = self.players[pid]
        if
            self.closing
            or not player
            or player.logged_out
            or (player.state ~= "online" and player.state ~= "grace" and player.state ~= "authed")
        then
            return
        end

        local prev = player_call.set_current_player(pid)
        local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
        local _ = _pc_guard

        player:check_rollover()
        local inbox_ops, claim_err = self:_claim_inbox_batch(pid, player.db_addr)
        if #inbox_ops == 0 then
            return
        end
        if self.closing or self.players[pid] ~= player or player.logged_out or player.state == "unloaded" then
            if self.players[pid] == player and player.state ~= "unloaded" then
                self:_settle_claimed_ops_on_abort(player, inbox_ops)
            end
            return
        end

        player:check_rollover()
        local applied_count, failed_ops = player:apply_claimed_inbox_ops(inbox_ops)
        post_db_addr = player.db_addr
        post_failed_ops = failed_ops
        if applied_count > 0 then
            post_player = player
            need_save = true
        end
        if claim_err == nil and #inbox_ops >= INBOX_CLAIM_LIMIT then
            need_more_inbox = true
        end
    end)

    self:_finalize_inbox_post_actions(pid, post_player, post_db_addr, post_failed_ops, need_save, need_more_inbox)
end

---@param _ base.CommandContext
---@return { online: integer, loaded: integer }
function Agent:online(_)
    return {
        online = self.online_count,
        loaded = self.loaded_count,
    }
end

---@param pid string
function Agent:_prepare_shutdown_player(pid)
    local player = self.players[pid]
    if not player then
        return
    end
    local prev = player_call.set_current_player(pid)
    local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
    local _ = _pc_guard

    if player:has_session() then
        player:send_kick(game_error.KICK_SERVER_SHUTDOWN, false, "server shutting down")
    end
    if player.state ~= "unloading" then
        self:_set_player_state(player, "unloading")
    end
    if not player.logged_out then
        player:call_hook("on_logout")
        player.logged_out = true
        player:cancel_all_timers()
    end
end

---@param pid string
---@param max_retries integer
---@return boolean
function Agent:_save_shutdown_player(pid, max_retries)
    return self.queue:run(pid, function()
        local player = self.players[pid]
        if not player then
            return true
        end
        local prev = player_call.set_current_player(pid)
        local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
        local _ = _pc_guard

        local ok_save, save_err = false, nil
        for attempt = 1, max_retries do
            local ok_call, res_or_err, flush_err = xpcall(player.handoff_save, debug.traceback, player)
            ok_save = ok_call and res_or_err == true
            save_err = ok_call and flush_err or res_or_err
            if ok_save then
                break
            end
            if attempt < max_retries then
                skynet.sleep(SHUTDOWN_RETRY_SLEEP_TICKS)
            end
        end

        if not ok_save then
            -- 停机存盘失败绝不销毁内存玩家对象，保留脏状态（logged_out 已置 true 避免重试重复跑 on_logout）并输出结构化审计与告警。
            local dirty_names = player:dirty_module_names()
            local err_msg = string.format(
                "停机存盘最终失败，保留内存脏对象待重试或人工处置 player_id=%s dirty=%s err=%s",
                pid,
                table.concat(dirty_names, ","),
                tostring(save_err)
            )
            audit.emit("shutdown_save_failed", {
                player_id = pid,
                service = self.service_name,
                dirty_modules = dirty_names,
                pending_mail_count = #player.pending_mails,
                claimed_inbox_ids = table.deep_copy(player.claimed_inbox_ids),
                attempts = max_retries,
                error = tostring(save_err),
            })
            log.failure(self.service_name, "close_save", err_msg)
            alert.emit(self.service_name, "shutdown_save_failed", err_msg, {
                player_id = pid,
                dirty_modules = dirty_names,
            })
            return false
        end

        self:_unregister_player(player)
        player:destroy()
        return true
    end)
end

---@return boolean
function Agent:close()
    self.closing = true
    self.unload_queue = {}
    self.unload_queue_head = 1
    self.unload_queue_tail = 0
    self.unload_pending = {}
    if self.timer and not self.timer.closed then
        self.timer:close(TIMER_CLOSE_WAIT_SEC)
    end
    self:_flush_all_outboxes()

    local pids = {}
    for pid in pairs(self.players) do
        pids[#pids + 1] = pid
    end
    table.sort(pids)

    local all_ok = true
    if #pids > 0 then
        -- 第 1 阶段（纯内存 + 网关发包，不碰 DB）：先把本 Agent 全部在线玩家统一踢下线、执行一次 on_logout 并冲刷出站缓冲，
        -- 避免前面玩家存盘慢或失败导致其余玩家迟迟无法下线；直接正向收集明确完成下线准备的玩家进入存盘名单。
        local prepared = {}
        self:_run_players_parallel(pids, function(pid)
            self:_prepare_shutdown_player(pid)
            prepared[pid] = true
        end)
        self:_flush_all_outboxes()

        local save_pids = {}
        for i = 1, #pids do
            local pid = pids[i]
            if prepared[pid] then
                save_pids[#save_pids + 1] = pid
            else
                all_ok = false
            end
        end

        -- 第 2 阶段（受控并发存盘）：仅对下线准备成功的玩家执行持久化与释放，失败时保留内存对象待人工重试。
        if #save_pids > 0 then
            local game_cfg = self.config and self.config.game or {}
            local concurrency = game_cfg.shutdown_save_concurrency or 16
            local max_retries = game_cfg.shutdown_save_retries or 3
            local worker_count = #save_pids < concurrency and #save_pids or concurrency

            local next_idx = 1
            local active = 0
            local done_co = coroutine.running()

            for _ = 1, worker_count do
                active = active + 1
                skynet.fork(function()
                    while true do
                        local idx = next_idx
                        if idx > #save_pids then
                            break
                        end
                        next_idx = idx + 1
                        local ok_run, saved =
                            xpcall(self._save_shutdown_player, debug.traceback, self, save_pids[idx], max_retries)
                        if not ok_run or not saved then
                            all_ok = false
                            if not ok_run then
                                log.failure(
                                    self.service_name,
                                    "close_worker",
                                    string.format("player_id=%s err=%s", save_pids[idx], tostring(saved))
                                )
                            end
                        end
                    end
                    active = active - 1
                    if active == 0 and done_co ~= nil then
                        skynet.wakeup(done_co)
                    end
                end)
            end

            if active > 0 then
                skynet.wait(done_co)
            end

            self:_flush_all_outboxes()
        end
    end

    if all_ok then
        datatable.detach()
        clock.detach()
        server_meta.detach()
    end
    return all_ok
end

---@param service_label string
---@return helper.MetricFamily[]
function Agent:metrics(service_label)
    local reg = Metrics:new({ service = service_label })
    reg:define("agent_players_online", "gauge", "Number of currently connected online players on this agent")
    reg:define("agent_players_loaded", "gauge", "Number of players currently loaded in memory on this agent")
    reg:define("agent_requests_total", "counter", "Total number of client requests processed by message name")
    reg:define("agent_request_errors_total", "counter",
        "Total number of failed client requests by message and error code")
    reg:define(
        "agent_request_duration_seconds_sum",
        "counter",
        "Total time spent handling client requests in seconds by message name"
    )
    reg:define("agent_pushes_total", "counter", "Total number of push messages sent by this agent")
    reg:define("agent_saves_total", "counter", "Total number of player save attempts by status")

    reg:set("agent_players_online", nil, self.online_count)
    reg:set("agent_players_loaded", nil, self.loaded_count)
    for msg_label, stat in pairs(self.request_metrics) do
        reg:inc("agent_requests_total", { msg = msg_label }, stat.count)
        reg:inc("agent_request_duration_seconds_sum", { msg = msg_label }, stat.duration_seconds)
    end
    for msg_label, by_code in pairs(self.request_error_counts) do
        for code_name, count in pairs(by_code) do
            reg:inc("agent_request_errors_total", { msg = msg_label, code = code_name }, count)
        end
    end
    reg:inc("agent_pushes_total", nil, self.pushes_total)
    reg:inc("agent_saves_total", { status = "ok" }, self.saves_ok)
    reg:inc("agent_saves_total", { status = "fail" }, self.saves_fail)
    return reg:export()
end

return Agent
