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
local datatable = require("game.datatable")
local clock = require("game.clock")
local player_call = require("game.player_call")
local Player = require("player.player")
local Registry = require("player.registry")
local Modules = require("player.modules")
local Migrations = require("player.migrations")

local OUTBOX_FLUSH_BYTES = 32768
local SHUTDOWN_RETRY_SLEEP_TICKS = 20
local GRACE_SAVE_RETRY_SEC = 5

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

---@class game.AgentService
---@field new fun(self: game.AgentService): game.AgentService
---@field index integer
---@field service_name string
---@field config table?
---@field server_version string
---@field players table<string, game.Player>
---@field queue helper.KeyedQueue?
---@field busy table<string, "logging_in"|"reconnecting"|"unloading">
---@field timer helper.Timer?
---@field registry game.PlayerRegistry?
---@field outbox table<string, game.OutboxBucket>
---@field closing boolean
---@field online_count integer
---@field loaded_count integer
---@field requests_total integer
---@field saves_ok integer
---@field saves_fail integer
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
    player_cmd = true,
    player_gm = true,
    wake_inbox = true,
    gate_lost = true,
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
    self.players = {}
    self.queue = nil
    self.busy = {}
    self.timer = nil
    self.registry = nil
    self.outbox = {}
    self.closing = false
    self.online_count = 0
    self.loaded_count = 0
    self.requests_total = 0
    self.saves_ok = 0
    self.saves_fail = 0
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
    datatable.attach()

    local ok_ver, ver = pcall(node_version.read)
    if ok_ver and type(ver) == "string" and ver ~= "" then
        self.server_version = ver
    end

    self.queue = KeyedQueue:new()
    self.timer = Timer:new({ log_tag = self.service_name })
    self.registry = Registry.build(Modules)

    ---@diagnostic disable-next-line: missing-parameter
    cluster.register(self.service_name)
    log.info(self.service_name, "init", "代理服务已就绪 index=%d version=%s", self.index, self.server_version)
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
---@param new_state "loading"|"online"|"grace"|"unloading"|"unloaded"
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
function Agent:_schedule_periodic_save(player)
    if self.closing or not self.timer or self.timer.closed then
        return
    end
    player:cancel_save_timer()
    local interval = self.config.game.save_interval_sec
    local jitter = self.config.game.save_jitter_sec or 0
    local delay = interval
    if jitter > 0 then
        delay = interval + math.random(0, jitter)
    end
    player.save_timer_id = self.timer:after(delay, self, "_on_periodic_save", player.player_id, player)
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
        expected_player:commit_save_snapshot(snapshot)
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
        -- 按对象身份校验（防 ABA：玩家登出重登为新实例时丢弃旧定时器）。
        if self.players[pid] ~= expected_player or expected_player.state == "unloaded" then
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
end

---@param player game.Player
function Agent:_enter_grace(player)
    player:detach_session()
    self:_set_player_state(player, "grace")
    player:call_hook("on_disconnect")
    player:cancel_grace_timer()
    player.grace_gen = player.grace_gen + 1
    local gen = player.grace_gen
    if not self.closing and self.timer and not self.timer.closed then
        player.grace_timer_id = self.timer:after(
            self.config.game.grace_period_sec,
            self,
            "_on_grace_timeout",
            player.player_id,
            player,
            gen
        )
    end
end

---@param pid string
---@param expected_player game.Player
---@param gen integer
function Agent:_on_grace_timeout(pid, expected_player, gen)
    self.queue:run(pid, function()
        if
            self.players[pid] ~= expected_player
            or expected_player.state ~= "grace"
            or expected_player.grace_gen ~= gen
            or self.closing
        then
            return
        end
        if self.busy[pid] then
            return
        end
        self.busy[pid] = "unloading"
        local _busy_guard <close> = setmetatable({ owner = self, pid = pid, state = "unloading" }, BUSY_GUARD_MT)
        local _ = _busy_guard

        expected_player.grace_timer_id = nil
        if not expected_player.logged_out then
            expected_player:call_hook("on_logout")
            expected_player.logged_out = true
        end

        local ok_save, save_err = expected_player:flush_save()
        if not ok_save then
            -- 落库失败绝不驱逐内存玩家，保留脏数据并定时重试。
            log.failure(
                self.service_name,
                "grace_save",
                string.format(
                    "player_id=%s dirty=%s err=%s",
                    pid,
                    table.concat(expected_player:dirty_module_names(), ","),
                    tostring(save_err)
                )
            )
            expected_player.grace_gen = expected_player.grace_gen + 1
            local retry_gen = expected_player.grace_gen
            local retry_sec = math.min(self.config.game.grace_period_sec, GRACE_SAVE_RETRY_SEC)
            if not self.closing and self.timer and not self.timer.closed then
                expected_player.grace_timer_id = self.timer:after(
                    retry_sec,
                    self,
                    "_on_grace_timeout",
                    pid,
                    expected_player,
                    retry_gen
                )
            end
            return
        end

        expected_player:check_unsaved_mutations()
        self:_unregister_player(expected_player)
        expected_player:destroy()
    end)
end

---@param _ base.CommandContext
---@param req table
---@return table
function Agent:login(_, req)
    if type(req) ~= "table" or type(req.player_id) ~= "string" or req.player_id == "" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "invalid player_id" }
    end
    local pid = req.player_id
    if self.closing then
        return { ok = false, code = game_error.SERVER_BUSY, error = "agent closing" }
    end
    if self.busy[pid] then
        return { ok = false, code = game_error.BUSY, error = "player transition in progress" }
    end

    return self.queue:run(pid, function()
        if self.closing then
            return { ok = false, code = game_error.SERVER_BUSY, error = "agent closing" }
        end
        if self.busy[pid] then
            return { ok = false, code = game_error.BUSY, error = "player transition in progress" }
        end
        self.busy[pid] = "logging_in"
        local _busy_guard <close> = setmetatable({ owner = self, pid = pid, state = "logging_in" }, BUSY_GUARD_MT)
        local _ = _busy_guard

        local player = self.players[pid]
        if player ~= nil then
            if player:has_session() then
                player:send_kick(game_error.KICK_DUPLICATE_LOGIN, true, "duplicate login")
            end
            player:cancel_grace_timer()
            player.grace_gen = player.grace_gen + 1
            player.logged_out = false
            player.account = req.account or player.account
            player.is_gm = req.is_gm == true
        else
            local find_code, doc = network_rpc.call(".database", "find_one", "players", { player_id = pid })
            if find_code ~= base_error.succ then
                return { ok = false, code = game_error.INTERNAL_ERROR, error = "load player db failed" }
            end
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
                    return { ok = false, code = game_error.INTERNAL_ERROR, error = "create player failed" }
                end
            else
                -- fail-closed：任意模块反序列化报错立即拒绝登录，绝不登记内存或覆写存档。
                local ok_load = player:load(doc)
                if not ok_load then
                    return { ok = false, code = game_error.INTERNAL_ERROR, error = "load player failed" }
                end
            end

            if self.closing then
                return { ok = false, code = game_error.SERVER_BUSY, error = "agent closing" }
            end
            self:_register_player(player)
        end

        Migrations.apply(player)
        player.last_login_at = clock.now()
        player:mark_meta_dirty()

        player:bind_session(
            req.gate_node,
            req.gate_service,
            req.gate_boot,
            req.session_id,
            req.ip,
            req.client_version,
            req.client_info
        )
        self:_set_player_state(player, "online")
        player:cancel_grace_timer()
        player:clear_replay_ring()
        player.resume_token = crypto.random_hex(32)

        -- 顺序硬约束：先发 LoginRes(sid=0)，再跨天检查(NewDayPush)、拉取收件箱、触发 on_login 推送(sid=1..N)。
        player:send_response("LoginRes", {
            player_id = pid,
            resume_token = player.resume_token,
            server_version = self.server_version,
            server_time = clock.now_ms(),
            maintain_at = req.maintain_at or 0,
        }, req.seq or 0, { untracked = true })

        local prev = player_call.set_current_player(pid)
        local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
        local _ = _pc_guard

        player:check_rollover()
        player:drain_inbox()
        player:call_hook("on_login")

        self:_schedule_periodic_save(player)
        self:_flush_outbox_key(outbox_key(req.gate_node, req.gate_service, req.gate_boot))

        return { ok = true, player_id = pid }
    end)
end

---@param _ base.CommandContext
---@param req table
---@return table
function Agent:reconnect(_, req)
    if type(req) ~= "table" or type(req.player_id) ~= "string" or req.player_id == "" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "invalid player_id" }
    end
    local pid = req.player_id
    if self.closing then
        return { ok = false, code = game_error.SERVER_BUSY, error = "agent closing" }
    end
    if self.busy[pid] then
        return { ok = false, code = game_error.BUSY, error = "player transition in progress" }
    end

    return self.queue:run(pid, function()
        if self.closing then
            return { ok = false, code = game_error.SERVER_BUSY, error = "agent closing" }
        end
        if self.busy[pid] then
            return { ok = false, code = game_error.BUSY, error = "player transition in progress" }
        end
        self.busy[pid] = "reconnecting"
        local _busy_guard <close> = setmetatable({ owner = self, pid = pid, state = "reconnecting" }, BUSY_GUARD_MT)
        local _ = _busy_guard

        local player = self.players[pid]
        local last_sid = req.last_sid or 0
        if
            player == nil
            or player.logged_out
            or (player.state ~= "grace" and player.state ~= "online")
            or type(player.resume_token) ~= "string"
            or not crypto.equals(player.resume_token, req.resume_token)
            or not player:can_replay(last_sid)
        then
            return { ok = false, code = game_error.SESSION_EXPIRED, error = "session expired" }
        end

        -- 4G/WiFi 切换时旧连接可能尚未断开，先踢掉旧连接再绑定新连接。
        if player:has_session() then
            player:send_kick(game_error.KICK_DUPLICATE_LOGIN, true, "reconnected from new session")
        end

        player:cancel_grace_timer()
        player.grace_gen = player.grace_gen + 1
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
        player.resume_token = crypto.random_hex(32)

        local head_sid = player.head_sid
        local replay_frames = player:frames_since(last_sid)

        -- 顺序硬约束：先发 ReconnectRes(sid=0)，再按序重放遗漏帧，最后跨天/收件箱/on_reconnect。
        player:send_response("ReconnectRes", {
            player_id = pid,
            resume_token = player.resume_token,
            server_time = clock.now_ms(),
            head_sid = head_sid,
        }, req.seq or 0, { untracked = true })

        for i = 1, #replay_frames do
            self:enqueue_frame(req.gate_node, req.gate_service, req.gate_boot, req.session_id, replay_frames[i])
        end

        local prev = player_call.set_current_player(pid)
        local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
        local _ = _pc_guard

        player:check_rollover()
        player:drain_inbox()
        player:call_hook("on_reconnect")

        self:_flush_outbox_key(outbox_key(req.gate_node, req.gate_service, req.gate_boot))

        return { ok = true, player_id = pid }
    end)
end

---@param player game.Player
---@param seq integer
---@param payload string
function Agent:_handle_client_gm(player, seq, payload)
    if not (self.config.gm and self.config.gm.client_enabled == true and player.is_gm == true) then
        player:send_error(game_error.FORBIDDEN, seq, "gm forbidden", "GmRes")
        return
    end
    local ok_dec, req = pcall(protocol.decode_payload, "GmReq", payload or "")
    if not ok_dec or type(req) ~= "table" or type(req.command) ~= "string" or req.command == "" then
        player:send_error(game_error.BAD_REQUEST, seq, "invalid GmReq", "GmRes")
        return
    end

    local args = {}
    if type(req.args_json) == "string" and req.args_json ~= "" then
        local decoded, dec_err = cjson.decode(req.args_json)
        if dec_err ~= nil or type(decoded) ~= "table" then
            player:send_error(game_error.BAD_REQUEST, seq, "invalid args_json", "GmRes")
            return
        end
        args = decoded
    end

    local gm_route = self.registry:get_gm(req.command)
    if gm_route then
        local mod = player.modules[gm_route.module_name]
        local fn = mod and mod[gm_route.method]
        local ok_call, res, err_code, err_msg = xpcall(fn, debug.traceback, mod, args)
        if not ok_call then
            log.failure(self.service_name, "client_gm", res)
            player:send_error(game_error.INTERNAL_ERROR, seq, "gm execution error", "GmRes")
            return
        end
        if res == nil and err_code ~= nil then
            player:send_error(err_code, seq, err_msg or "", "GmRes")
            return
        end
        player:send_response("GmRes", {
            result_json = cjson.encode(res or { ok = true }) or "{}",
        }, seq)
        return
    end

    local rpc_code, res = network_rpc.call(".login", "gm_execute", req.command, args)
    if rpc_code ~= base_error.succ then
        player:send_error(game_error.INTERNAL_ERROR, seq, "gm forward failed", "GmRes")
        return
    end
    player:send_response("GmRes", {
        result_json = cjson.encode(res or {}) or "{}",
    }, seq)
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
    -- 严禁在进入 keyed_queue 前产生任何让出，保证单玩家客户端消息严格保序。
    self.queue:run(pid, function()
        self.requests_total = self.requests_total + 1

        local player = self.players[pid]
        if
            not player
            or player.state ~= "online"
            or not player:matches_session(gate_node, gate_service, gate_boot, session_id)
        then
            local frame = protocol.encode_error(game_error.SESSION_EXPIRED, seq or 0, 0, "session expired")
            self:enqueue_frame(gate_node, gate_service, gate_boot, session_id, frame)
            return
        end

        local prev = player_call.set_current_player(pid)
        local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
        local _ = _pc_guard

        player:check_rollover()

        if msg_id == protocol.id_of("GmReq") then
            self:_handle_client_gm(player, seq or 0, payload or "")
            return
        end

        local route_entry = self.registry:get_request(msg_id)
        if not route_entry then
            player:send_error(game_error.NOT_FOUND, seq or 0, "unknown message id")
            return
        end

        local ok_dec, body = pcall(protocol.decode_payload, route_entry.req_name, payload or "")
        if not ok_dec then
            player:send_error(game_error.BAD_REQUEST, seq or 0, "invalid request payload", route_entry.res_name)
            return
        end

        local mod = player.modules[route_entry.module_name]
        local fn = mod and mod[route_entry.method]
        if type(fn) ~= "function" then
            log.failure(
                self.service_name,
                route_entry.req_name,
                string.format("处理器不存在 module=%s method=%s", route_entry.module_name, route_entry.method)
            )
            player:send_error(game_error.INTERNAL_ERROR, seq or 0, "handler missing", route_entry.res_name)
            return
        end

        local ok_call, res_body, err_code, err_msg = xpcall(fn, debug.traceback, mod, body)
        if not ok_call then
            log.failure(
                self.service_name,
                route_entry.req_name,
                string.format("player_id=%s err=%s", pid, tostring(res_body))
            )
            player:send_error(game_error.INTERNAL_ERROR, seq or 0, "internal error", route_entry.res_name)
            return
        end

        if res_body == nil then
            player:send_error(
                err_code or game_error.INTERNAL_ERROR,
                seq or 0,
                err_msg or "",
                route_entry.res_name
            )
            return
        end

        local ok_send, send_err = pcall(player.send_response, player, route_entry.res_name, res_body, seq or 0)
        if not ok_send then
            log.failure(
                self.service_name,
                route_entry.res_name,
                string.format("编码响应失败 player_id=%s err=%s", pid, tostring(send_err))
            )
            player:send_error(game_error.INTERNAL_ERROR, seq or 0, "encode response failed", route_entry.res_name)
        end
    end)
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
        self:_enter_grace(player)
    end)
end

---@param _ base.CommandContext
---@param pid string
---@param msg_id integer
---@param payload string
function Agent:push(_, pid, msg_id, payload)
    if not self.players[pid] then
        return
    end
    self.queue:run(pid, function()
        local player = self.players[pid]
        if player and not player.logged_out and (player.state == "online" or player.state == "grace") then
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
        if self.players[pid] then
            self.queue:run(pid, function()
                local player = self.players[pid]
                if player and not player.logged_out and (player.state == "online" or player.state == "grace") then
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
    local pids = {}
    for pid in pairs(self.players) do
        pids[#pids + 1] = pid
    end
    for i = 1, #pids do
        local pid = pids[i]
        self.queue:run(pid, function()
            local player = self.players[pid]
            if player and not player.logged_out and (player.state == "online" or player.state == "grace") then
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
    if not self.players[pid] then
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
        end
        return true
    end)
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
    if not self.players[pid] then
        return { ok = false, code = game_error.NOT_ONLINE, error = "player not online" }
    end

    return self.queue:run(pid, function()
        local player = self.players[pid]
        if not player or player.logged_out or (player.state ~= "online" and player.state ~= "grace") then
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
        local ok_call, res, err_code, err_msg = xpcall(fn, debug.traceback, mod, args or {})
        if not ok_call then
            log.failure(
                self.service_name,
                "player_cmd",
                string.format("player_id=%s module=%s cmd=%s err=%s", pid, module_name, cmd_name, tostring(res))
            )
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "player_cmd failed" }
        end
        if res == nil and err_code ~= nil then
            return { ok = false, code = err_code, error = err_msg or "" }
        end
        return { ok = true, result = res }
    end)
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
    if not self.players[pid] then
        return { ok = false, code = game_error.NOT_ONLINE, error = "player not online" }
    end

    return self.queue:run(pid, function()
        local player = self.players[pid]
        if not player or player.logged_out or (player.state ~= "online" and player.state ~= "grace") then
            return { ok = false, code = game_error.NOT_ONLINE, error = "player not online" }
        end

        local prev = player_call.set_current_player(pid)
        local _pc_guard <close> = setmetatable({ prev = prev }, PLAYER_CALL_GUARD_MT)
        local _ = _pc_guard

        local mod = player.modules[gm_route.module_name]
        local fn = mod and mod[gm_route.method]
        if type(fn) ~= "function" then
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "player gm handler missing" }
        end
        local ok_call, res, err_code, err_msg = xpcall(fn, debug.traceback, mod, args or {})
        if not ok_call then
            log.failure(
                self.service_name,
                "player_gm",
                string.format("player_id=%s command=%s err=%s", pid, tostring(command), tostring(res))
            )
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "player_gm failed" }
        end
        if res == nil and err_code ~= nil then
            return { ok = false, code = err_code, error = err_msg or "" }
        end
        return { ok = true, result = res }
    end)
end

---@param _ base.CommandContext
---@param pid string
function Agent:wake_inbox(_, pid)
    if not self.players[pid] then
        return
    end
    self.queue:run(pid, function()
        local player = self.players[pid]
        if player and not player.logged_out and (player.state == "online" or player.state == "grace") then
            player:drain_inbox()
        end
    end)
end

---@param _ base.CommandContext
---@param gate_node string
---@param gate_service string
---@param gate_boot string
function Agent:gate_lost(_, gate_node, gate_service, gate_boot)
    -- 丢弃指向已失联网关实例的残留待发缓冲。
    self.outbox[outbox_key(gate_node, gate_service, gate_boot)] = nil

    local affected = {}
    for pid, player in pairs(self.players) do
        if
            player.gate_node == gate_node
            and player.gate_service == gate_service
            and player.gate_boot == gate_boot
        then
            affected[#affected + 1] = pid
        end
    end

    for i = 1, #affected do
        local pid = affected[i]
        self.queue:run(pid, function()
            local player = self.players[pid]
            if
                player
                and player.state == "online"
                and player.gate_node == gate_node
                and player.gate_service == gate_service
                and player.gate_boot == gate_boot
            then
                self:_enter_grace(player)
            end
        end)
    end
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
---@param max_retries integer
---@return boolean
function Agent:_shutdown_one_player(pid, max_retries)
    return self.queue:run(pid, function()
        local player = self.players[pid]
        if not player then
            return true
        end
        if player:has_session() then
            player:send_kick(game_error.KICK_SERVER_SHUTDOWN, false, "server shutting down")
        end
        if not player.logged_out then
            player:call_hook("on_logout")
            player.logged_out = true
        end

        local ok_save, save_err = false, nil
        for attempt = 1, max_retries do
            ok_save, save_err = player:flush_save()
            if ok_save then
                break
            end
            if attempt < max_retries then
                skynet.sleep(SHUTDOWN_RETRY_SLEEP_TICKS)
            end
        end

        if not ok_save then
            log.failure(
                self.service_name,
                "close_save",
                string.format(
                    "停机存盘最终失败 player_id=%s dirty=%s err=%s",
                    pid,
                    table.concat(player:dirty_module_names(), ","),
                    tostring(save_err)
                )
            )
            self:_unregister_player(player)
            player:destroy()
            return false
        end

        player:check_unsaved_mutations()
        self:_unregister_player(player)
        player:destroy()
        return true
    end)
end

---@return boolean
function Agent:close()
    self.closing = true
    if self.timer then
        self.timer:close()
    end
    datatable.detach()
    self:_flush_all_outboxes()

    local pids = {}
    for pid in pairs(self.players) do
        pids[#pids + 1] = pid
    end
    table.sort(pids)

    if #pids == 0 then
        return true
    end

    local game_cfg = self.config and self.config.game or {}
    local concurrency = game_cfg.shutdown_save_concurrency or 16
    local max_retries = game_cfg.shutdown_save_retries or 3
    local worker_count = #pids < concurrency and #pids or concurrency

    local next_idx = 1
    local active = 0
    local all_ok = true
    local done_co = coroutine.running()

    for _ = 1, worker_count do
        active = active + 1
        skynet.fork(function()
            while true do
                local idx = next_idx
                if idx > #pids then
                    break
                end
                next_idx = idx + 1
                local ok_run, saved = xpcall(self._shutdown_one_player, debug.traceback, self, pids[idx], max_retries)
                if not ok_run or not saved then
                    all_ok = false
                    if not ok_run then
                        log.failure(
                            self.service_name,
                            "close_worker",
                            string.format("player_id=%s err=%s", pids[idx], tostring(saved))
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
    return all_ok
end

---@param service_label string
---@return helper.MetricFamily[]
function Agent:metrics(service_label)
    local reg = Metrics:new({ service = service_label })
    reg:define("agent_players_online", "gauge", "Number of currently connected online players on this agent")
    reg:define("agent_players_loaded", "gauge", "Number of players currently loaded in memory on this agent")
    reg:define("agent_requests_total", "counter", "Total number of client requests processed by this agent")
    reg:define("agent_saves_total", "counter", "Total number of player save attempts by status")

    reg:set("agent_players_online", nil, self.online_count)
    reg:set("agent_players_loaded", nil, self.loaded_count)
    reg:inc("agent_requests_total", nil, self.requests_total)
    reg:inc("agent_saves_total", { status = "ok" }, self.saves_ok)
    reg:inc("agent_saves_total", { status = "fail" }, self.saves_fail)
    return reg:export()
end

return Agent
