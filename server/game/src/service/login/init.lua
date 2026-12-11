local skynet = require("skynet")
local cluster = require("skynet.cluster")
local class = require("class")
local base_error = require("base_error")
local log = require("log")
local protobuf = require("helper.protobuf")
local crypto = require("helper.crypto")
local TokenBucket = require("helper.token_bucket")
local Timer = require("helper.timer")
local Metrics = require("helper.metrics")
local network_rpc = require("network.rpc")
local nodes = require("network.nodes")
local protocol = require("game.protocol")
local game_error = require("game.error")
local datatable = require("game.datatable")
local auth = require("game.auth")
local GameId = require("game.id")
local route = require("game.route")
local clock = require("game.clock")
local push = require("game.push")
local audit = require("game.audit")
local Gm = require("game.gm")
local inbox = require("game.inbox")

local GATE_CHECK_INTERVAL_SEC = 5
local ONLINE_QUERY_TIMEOUT_TICKS = 150
local GM_FANOUT_TIMEOUT_TICKS = 300
local VALID_LOG_LEVELS = {
    debug = true,
    info = true,
    warn = true,
    error = true,
}

---@class game.GateLivenessEntry
---@field gate_node string
---@field gate_service string
---@field gate_boot string
---@field last_seen number

---@class game.MaintenanceState
---@field enabled boolean
---@field maintain_at integer
---@field whitelist table<string, boolean>

---@class game.LoginService
---@field new fun(self: game.LoginService): game.LoginService
---@field config table?
---@field boot_id string?
---@field id_gen game.Id?
---@field login_bucket helper.TokenBucket?
---@field timer helper.Timer?
---@field gates table<string, game.GateLivenessEntry>
---@field last_gate_boots table<string, string>
---@field maintenance_state game.MaintenanceState
---@field in_flight_accounts table<string, boolean>
---@field gate_check_timer_id integer?
---@field topology_hash string?
---@field gm game.Gm?
---@field login_ok_total integer
---@field login_fail_total integer
local Login = class()

Login.commands = {
    login = true,
    reconnect = true,
    ping = true,
    maintenance = true,
    set_ban = true,
    online_count = true,
    gm_execute = true,
}

local ACCOUNT_GUARD_MT = {
    __close = function(guard)
        guard.owner.in_flight_accounts[guard.account] = nil
    end,
}

---@param raw string?
---@return integer[]?
local function parse_semver_parts(raw)
    if type(raw) ~= "string" or raw == "" then
        return nil
    end
    local core = raw:gsub("^v", ""):match("^([0-9%.]+)")
    if not core or core == "" then
        return nil
    end
    local parts = {}
    for seg in core:gmatch("%d+") do
        local num = math.tointeger(seg)
        if num == nil then
            return nil
        end
        parts[#parts + 1] = num
    end
    if #parts == 0 then
        return nil
    end
    return parts
end

---@param client_version string?
---@param min_version string?
---@return boolean
local function version_at_least(client_version, min_version)
    if type(min_version) ~= "string" or min_version == "" then
        return true
    end
    local actual = parse_semver_parts(client_version)
    local required = parse_semver_parts(min_version)
    if not required then
        return true
    end
    if not actual then
        return false
    end
    local len = #actual > #required and #actual or #required
    for i = 1, len do
        local a = actual[i] or 0
        local b = required[i] or 0
        if a ~= b then
            return a > b
        end
    end
    return true
end

---@param gate_node string
---@param gate_service string
---@return string
local function gate_key(gate_node, gate_service)
    return gate_node .. "\0" .. gate_service
end

---@param value any
---@return integer?
local function to_exact_integer(value)
    if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
        return nil
    end
    return math.tointeger(value)
end

---@param name any
---@return boolean
local function is_valid_table_name(name)
    return type(name) == "string" and name:match("^[%a_][%w_]*$") ~= nil
end

---@param list table?
---@return table<string, boolean>
local function normalize_whitelist(list)
    local set = {}
    if type(list) ~= "table" then
        return set
    end
    for k, v in pairs(list) do
        if type(k) == "number" and type(v) == "string" and v ~= "" then
            set[v] = true
        elseif type(k) == "string" and k ~= "" and v == true then
            set[k] = true
        end
    end
    return set
end

function Login:ctor()
    self.config = nil
    self.boot_id = nil
    self.id_gen = nil
    self.login_bucket = nil
    self.timer = nil
    self.gates = {}
    self.last_gate_boots = {}
    self.maintenance_state = {
        enabled = false,
        maintain_at = 0,
        whitelist = {},
    }
    self.in_flight_accounts = {}
    self.gate_check_timer_id = nil
    self.topology_hash = nil
    self.gm = nil
    self.login_ok_total = 0
    self.login_fail_total = 0
end

function Login:init()
    self.config = require("etc.cfg")
    protobuf.attach()
    protocol.attach()
    game_error.attach()
    datatable.attach()

    local game_cfg = self.config.game
    self.boot_id = crypto.random_hex(16)
    self.id_gen = GameId:new()
    self.login_bucket = TokenBucket:new(game_cfg.login_rate_capacity, game_cfg.login_rate_per_sec)
    self.timer = Timer:new({ log_tag = "login" })
    self.topology_hash = route.topology_hash(self.config.topology)
    self.gm = Gm:new()
    self:_register_gm_commands()
    self.gate_check_timer_id = self.timer:every(GATE_CHECK_INTERVAL_SEC, self, "_check_stale_gates")

    ---@diagnostic disable-next-line: missing-parameter
    cluster.register("login")
    log.info(
        "login",
        "init",
        "登录服务已就绪 node=%s boot_id=%s topology_hash=%s",
        self.config.node.name,
        self.boot_id,
        self.topology_hash
    )
end

---@return boolean
function Login:close()
    if self.timer then
        self.timer:close()
    end
    datatable.detach()
    return true
end

---@return number
function Login:_monotonic_sec()
    return skynet.now() / 100
end

---@param game_node string
---@param agent_service string
---@return network.RpcAddress
function Login:_agent_target(game_node, agent_service)
    if game_node == self.config.node.name then
        return "." .. agent_service
    end
    return network_rpc.remote(game_node, "@" .. agent_service)
end

---@return table<string, network.RpcAddress>
function Login:_all_agent_targets()
    local targets = {}
    local topology = self.config.topology
    local multi_node = #topology.game_nodes > 1
    for n = 1, #topology.game_nodes do
        local node_name = topology.game_nodes[n]
        for i = 1, topology.agents_per_game do
            local svc_name = "agent_" .. i
            local key = multi_node and (node_name .. "." .. svc_name) or svc_name
            targets[key] = self:_agent_target(node_name, svc_name)
        end
    end
    return targets
end

---@return { online: integer, loaded: integer, agents: table<string, { online: integer, loaded: integer }> }
function Login:_query_online_stats()
    local targets = self:_all_agent_targets()
    local results = network_rpc.select_call(targets, ONLINE_QUERY_TIMEOUT_TICKS, "online")
    local total_online = 0
    local total_loaded = 0
    local per_agent = {}
    for name, item in pairs(results) do
        if item.code == base_error.succ and type(item.value) == "table" then
            local online = item.value.online or 0
            local loaded = item.value.loaded or 0
            total_online = total_online + online
            total_loaded = total_loaded + loaded
            per_agent[name] = { online = online, loaded = loaded }
        end
    end
    return {
        online = total_online,
        loaded = total_loaded,
        agents = per_agent,
    }
end

---@param gate_node string
---@param gate_service string
---@param old_boot string
function Login:_notify_gate_lost(gate_node, gate_service, old_boot)
    local count = self.config.topology.agents_per_game
    for i = 1, count do
        network_rpc.send(".agent_" .. i, "gate_lost", gate_node, gate_service, old_boot)
    end
end

function Login:_check_stale_gates()
    local now = self:_monotonic_sec()
    local timeout = self.config.game.gate_timeout_sec
    local expired = {}
    for key, entry in pairs(self.gates) do
        if (now - entry.last_seen) > timeout then
            expired[#expired + 1] = { key = key, entry = entry }
        end
    end
    for i = 1, #expired do
        local item = expired[i]
        local entry = item.entry
        self.last_gate_boots[item.key] = entry.gate_boot
        self.gates[item.key] = nil
        log.warn(
            "login",
            "gate_timeout",
            "网关失联超时 gate_node=%s gate_service=%s gate_boot=%s",
            entry.gate_node,
            entry.gate_service,
            entry.gate_boot
        )
        network_rpc.invalidate(entry.gate_node)
        self:_notify_gate_lost(entry.gate_node, entry.gate_service, entry.gate_boot)
    end
end

---@param account string
---@param acc table?
---@return boolean allowed
function Login:_check_maintenance_allowed(account, acc)
    if not self.maintenance_state.enabled then
        return true
    end
    if self.maintenance_state.whitelist[account] == true then
        return true
    end
    if type(acc) == "table" and acc.is_gm == true then
        return true
    end
    return false
end

---@param _ base.CommandContext
---@param req table
---@return table
function Login:login(_, req)
    if
        type(req) ~= "table"
        or type(req.gate_node) ~= "string"
        or req.gate_node == ""
        or type(req.gate_service) ~= "string"
        or req.gate_service == ""
        or type(req.gate_boot) ~= "string"
        or req.gate_boot == ""
        or type(req.session_id) ~= "number"
    then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.BAD_REQUEST, error = "invalid login request" }
    end

    if not self.login_bucket:allow() then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.SERVER_BUSY, error = "login rate limited" }
    end

    local auth_ok, account_or_err = auth.verify(req.token, self.config.auth)
    if not auth_ok then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.UNAUTHORIZED, error = tostring(account_or_err or "unauthorized") }
    end
    local account = account_or_err

    if not version_at_least(req.client_version, self.config.game.min_client_version) then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.VERSION_TOO_OLD, error = "client version too old" }
    end

    if self.in_flight_accounts[account] then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.BUSY, error = "login in progress" }
    end
    self.in_flight_accounts[account] = true
    local _guard <close> = setmetatable({ owner = self, account = account }, ACCOUNT_GUARD_MT)
    local _ = _guard

    local stats = self:_query_online_stats()
    if stats.online >= self.config.game.max_online then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.SERVER_BUSY, error = "server online limit reached" }
    end

    local find_code, acc = network_rpc.call(".database", "find_one", "accounts", { account = account })
    if find_code ~= base_error.succ then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "account lookup failed" }
    end

    if not self:_check_maintenance_allowed(account, acc) then
        self.login_fail_total = self.login_fail_total + 1
        return {
            ok = false,
            code = game_error.MAINTENANCE,
            error = "server under maintenance",
            maintain_at = self.maintenance_state.maintain_at,
        }
    end

    if acc == nil then
        local ok_id, new_pid = pcall(self.id_gen.next_id, self.id_gen, "player_id")
        if not ok_id or type(new_pid) ~= "string" or new_pid == "" then
            log.failure("login", "next_id", new_pid)
            self.login_fail_total = self.login_fail_total + 1
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "allocate player_id failed" }
        end

        local upsert_code, doc = network_rpc.call_no_timeout(".database", "find_and_modify", "accounts", {
            query = { account = account },
            update = {
                ["$setOnInsert"] = {
                    account = account,
                    player_id = new_pid,
                    created_at = clock.now(),
                    ban_until = 0,
                    is_gm = false,
                },
            },
            upsert = true,
            new = true,
        })
        if upsert_code ~= base_error.succ or type(doc) ~= "table" or type(doc.player_id) ~= "string" then
            self.login_fail_total = self.login_fail_total + 1
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "account creation failed" }
        end
        acc = doc
    end

    if acc.ban_until and acc.ban_until > clock.now() then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.BANNED, error = "account banned" }
    end

    -- 二次检查维护状态，防止 DB 让出期间进入维护模式。
    if not self:_check_maintenance_allowed(account, acc) then
        self.login_fail_total = self.login_fail_total + 1
        return {
            ok = false,
            code = game_error.MAINTENANCE,
            error = "server under maintenance",
            maintain_at = self.maintenance_state.maintain_at,
        }
    end

    local player_id = acc.player_id
    local game_node, agent_service = route.locate(player_id, self.config.topology)
    local target = self:_agent_target(game_node, agent_service)

    local rpc_code, res = network_rpc.call(target, "login", {
        player_id = player_id,
        account = account,
        gate_node = req.gate_node,
        gate_service = req.gate_service,
        gate_boot = req.gate_boot,
        session_id = req.session_id,
        seq = req.seq or 0,
        ip = req.ip,
        client_version = req.client_version,
        client_info = req.client_info,
        maintain_at = self.maintenance_state.maintain_at or 0,
        is_gm = acc.is_gm == true,
    })

    if rpc_code ~= base_error.succ then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "agent login rpc failed" }
    end
    if type(res) ~= "table" or not res.ok then
        self.login_fail_total = self.login_fail_total + 1
        return {
            ok = false,
            code = (type(res) == "table" and res.code) or game_error.INTERNAL_ERROR,
            error = (type(res) == "table" and res.error) or "agent login rejected",
        }
    end

    self.login_ok_total = self.login_ok_total + 1
    audit.emit("login", {
        player_id = player_id,
        account = account,
        ip = req.ip or "",
        gate_node = req.gate_node,
        game_node = game_node,
        agent_service = agent_service,
    })

    return {
        ok = true,
        player_id = player_id,
        game_node = game_node,
        agent_service = agent_service,
    }
end

---@param _ base.CommandContext
---@param req table
---@return table
function Login:reconnect(_, req)
    if type(req) ~= "table" or type(req.player_id) ~= "string" or req.player_id == "" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "invalid reconnect request" }
    end

    local game_node, agent_service = route.locate(req.player_id, self.config.topology)
    local target = self:_agent_target(game_node, agent_service)
    local rpc_code, res = network_rpc.call(target, "reconnect", req)
    if rpc_code ~= base_error.succ then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "agent reconnect rpc failed" }
    end
    if type(res) ~= "table" or not res.ok then
        return {
            ok = false,
            code = (type(res) == "table" and res.code) or game_error.SESSION_EXPIRED,
            error = (type(res) == "table" and res.error) or "session expired",
        }
    end
    return {
        ok = true,
        player_id = req.player_id,
        game_node = game_node,
        agent_service = agent_service,
    }
end

---@param _ base.CommandContext
---@param gate_node string
---@param gate_service string
---@param gate_boot string
---@param remote_topo_hash string?
---@return table
function Login:ping(_, gate_node, gate_service, gate_boot, remote_topo_hash)
    assert(type(gate_node) == "string" and gate_node ~= "", "gate_node 必须是非空字符串")
    assert(type(gate_service) == "string" and gate_service ~= "", "gate_service 必须是非空字符串")
    assert(type(gate_boot) == "string" and gate_boot ~= "", "gate_boot 必须是非空字符串")

    local key = gate_key(gate_node, gate_service)
    local prev = self.gates[key]
    local last_boot = self.last_gate_boots[key]

    -- 先刷新活跃网关与最近 boot，避免 nodes.reconnect 让出期间被重复触发或误判超时。
    self.gates[key] = {
        gate_node = gate_node,
        gate_service = gate_service,
        gate_boot = gate_boot,
        last_seen = self:_monotonic_sec(),
    }
    self.last_gate_boots[key] = gate_boot

    if prev and prev.gate_boot ~= gate_boot then
        log.warn(
            "login",
            "ping",
            "检测到网关重启 gate_node=%s gate_service=%s old_boot=%s new_boot=%s",
            gate_node,
            gate_service,
            prev.gate_boot,
            gate_boot
        )
        nodes.reconnect(gate_node)
        network_rpc.invalidate(gate_node)
        self:_notify_gate_lost(gate_node, gate_service, prev.gate_boot)
    elseif prev == nil and last_boot ~= nil then
        log.warn(
            "login",
            "ping",
            "失联网关重新接入，刷新集群连接 gate_node=%s gate_service=%s old_boot=%s new_boot=%s",
            gate_node,
            gate_service,
            last_boot,
            gate_boot
        )
        nodes.reconnect(gate_node)
        network_rpc.invalidate(gate_node)
    end

    return {
        game_node = self.config.node.name,
        game_boot = self.boot_id,
        topology_hash = self.topology_hash,
        topology_match = (remote_topo_hash == self.topology_hash),
        server_time = clock.now_ms(),
    }
end

---@param _ base.CommandContext?
---@param enabled boolean
---@param opts { maintain_at: integer?, whitelist: table? }?
---@return game.MaintenanceState
function Login:maintenance(_, enabled, opts)
    self.maintenance_state.enabled = enabled == true
    if type(opts) == "table" then
        if opts.maintain_at ~= nil then
            self.maintenance_state.maintain_at = math.tointeger(opts.maintain_at) or 0
        end
        if opts.whitelist ~= nil then
            self.maintenance_state.whitelist = normalize_whitelist(opts.whitelist)
        end
    end
    return table.deep_copy(self.maintenance_state)
end

---@param acc table
---@param until_ts integer
---@param message string?
---@return boolean ok
---@return integer? err_code
---@return string? err_msg
function Login:_commit_ban(acc, until_ts, message)
    local upd_code, matched = network_rpc.call_no_timeout(
        ".database",
        "update_fields",
        "accounts",
        { account = acc.account },
        { ban_until = until_ts },
        { upsert = false }
    )
    if upd_code ~= base_error.succ or matched ~= 1 then
        return false, game_error.INTERNAL_ERROR, "update ban_until failed"
    end

    if until_ts > clock.now() and type(acc.player_id) == "string" and acc.player_id ~= "" then
        push.kick(acc.player_id, game_error.KICK_BANNED, true, message or "account banned")
    end

    audit.emit("ban", {
        account = acc.account,
        player_id = acc.player_id,
        ban_until = until_ts,
    })
    return true
end

---@param _ base.CommandContext?
---@param account_or_player_id string
---@param ban_until integer
---@param message string?
---@return table
function Login:set_ban(_, account_or_player_id, ban_until, message)
    if type(account_or_player_id) ~= "string" or account_or_player_id == "" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "account_or_player_id required" }
    end
    local until_ts = to_exact_integer(ban_until)
    if until_ts == nil or until_ts < 0 then
        return { ok = false, code = game_error.BAD_REQUEST, error = "ban_until must be non-negative integer" }
    end
    if message ~= nil and type(message) ~= "string" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "message must be a string" }
    end

    local code, acc = network_rpc.call(".database", "find_one", "accounts", { account = account_or_player_id })
    if code ~= base_error.succ then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "account query failed" }
    end
    if not acc then
        code, acc = network_rpc.call(".database", "find_one", "accounts", { player_id = account_or_player_id })
        if code ~= base_error.succ then
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "account query failed" }
        end
    end
    if not acc then
        return { ok = false, code = game_error.NOT_FOUND, error = "account not found" }
    end

    local ok, err_code, err_msg = self:_commit_ban(acc, until_ts, message)
    if not ok then
        return { ok = false, code = err_code, error = err_msg }
    end

    return {
        ok = true,
        account = acc.account,
        player_id = acc.player_id,
        ban_until = until_ts,
    }
end

---@param _ base.CommandContext
---@return table
function Login:online_count(_)
    return self:_query_online_stats()
end

function Login:_register_gm_commands()
    local gm = assert(self.gm)
    local specs = {
        { name = "online",        method = "_gm_online",        desc = "Query online and loaded player counts across all agents" },
        { name = "kick",          method = "_gm_kick",          desc = "Kick a specific player by player_id" },
        { name = "kick_all",      method = "_gm_kick_all",      desc = "Kick all online players across all agents" },
        { name = "broadcast",     method = "_gm_broadcast",     desc = "Broadcast SystemNoticePush to all players" },
        { name = "ban",           method = "_gm_ban",           desc = "Ban or unban an account by account or player_id" },
        { name = "maintenance",   method = "_gm_maintenance",   desc = "Toggle maintenance mode and whitelist" },
        { name = "reload_data",   method = "_gm_reload_data",   desc = "Atomically validate and reload data tables" },
        { name = "log_level",     method = "_gm_log_level",     desc = "Change log level across all services on this node" },
        { name = "clock_offset",  method = "_gm_clock_offset",  desc = "Adjust logical clock offset (non-prod only)" },
        { name = "player_cmd",    method = "_gm_player_cmd",    desc = "Invoke a registered module.gm command on a player" },
        { name = "inbox_enqueue", method = "_gm_inbox_enqueue", desc = "Enqueue an idempotent pending_ops item" },
    }
    for i = 1, #specs do
        local spec = specs[i]
        local method_name = spec.method
        gm:register_server(spec.name, {
            desc = spec.desc,
            -- 通过方法名动态分派以兼容热修替换 Login 方法。
            handler = function(args, ctx)
                return self[method_name](self, args, ctx)
            end,
        })
    end
end

---@param _args table
---@return table
function Login:_gm_online(_args)
    return { ok = true, result = self:_query_online_stats() }
end

---@param args table
---@return table
function Login:_gm_kick(args)
    local pid = args.player_id
    if type(pid) ~= "string" or pid == "" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "player_id required" }
    end
    local reason = game_error.KICK_ADMIN
    if args.reason ~= nil then
        local parsed_reason = to_exact_integer(args.reason)
        if parsed_reason == nil then
            return { ok = false, code = game_error.BAD_REQUEST, error = "reason must be an integer" }
        end
        reason = parsed_reason
    end
    if args.fatal ~= nil and type(args.fatal) ~= "boolean" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "fatal must be a boolean" }
    end
    local fatal = args.fatal ~= false
    if args.message ~= nil and type(args.message) ~= "string" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "message must be a string" }
    end
    local message = args.message or "kicked by admin"

    local game_node, agent_service = route.locate(pid, self.config.topology)
    local target = self:_agent_target(game_node, agent_service)
    local rpc_code, kicked = network_rpc.call(target, "kick", pid, reason, fatal, message)
    if rpc_code ~= base_error.succ then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "kick rpc failed" }
    end
    return {
        ok = true,
        result = {
            player_id = pid,
            kicked = kicked == true,
        },
    }
end

---@param args table
---@return table
function Login:_gm_kick_all(args)
    local reason = game_error.KICK_ADMIN
    if args.reason ~= nil then
        local parsed_reason = to_exact_integer(args.reason)
        if parsed_reason == nil then
            return { ok = false, code = game_error.BAD_REQUEST, error = "reason must be an integer" }
        end
        reason = parsed_reason
    end
    if args.fatal ~= nil and type(args.fatal) ~= "boolean" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "fatal must be a boolean" }
    end
    local fatal = args.fatal ~= false
    if args.message ~= nil and type(args.message) ~= "string" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "message must be a string" }
    end
    local message = args.message or "kicked by admin"

    local targets = self:_all_agent_targets()
    local results = network_rpc.select_call(targets, GM_FANOUT_TIMEOUT_TICKS, "kick_all", reason, fatal, message)
    local total_kicked = 0
    local succeeded = 0
    local failed = 0
    for name, item in pairs(results) do
        if item.code == base_error.succ and type(item.value) == "table" then
            succeeded = succeeded + 1
            total_kicked = total_kicked + (item.value.kicked or 0)
        else
            failed = failed + 1
            log.warn("login", "gm_kick_all", "踢出所有玩家失败 agent=%s code=%s", name, tostring(item.code))
        end
    end
    if failed > 0 and succeeded == 0 then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "kick_all rpc failed" }
    end
    return {
        ok = true,
        result = {
            kicked = total_kicked,
        },
    }
end

---@param args table
---@return table
function Login:_gm_broadcast(args)
    if args.title ~= nil and type(args.title) ~= "string" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "title must be a string" }
    end
    if type(args.content) ~= "string" or args.content == "" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "content required" }
    end
    local code = push.broadcast("SystemNoticePush", {
        title = args.title or "",
        content = args.content,
    })
    if code ~= nil and code ~= base_error.succ then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "broadcast failed" }
    end
    return { ok = true, result = { broadcast = true } }
end

---@param args table
---@return table
function Login:_gm_ban(args)
    local has_account = args.account ~= nil
    local has_player_id = args.player_id ~= nil
    if not has_account and not has_player_id then
        return { ok = false, code = game_error.BAD_REQUEST, error = "account or player_id required" }
    end
    if has_account and (type(args.account) ~= "string" or args.account == "") then
        return { ok = false, code = game_error.BAD_REQUEST, error = "account must be a non-empty string" }
    end
    if has_player_id and (type(args.player_id) ~= "string" or args.player_id == "") then
        return { ok = false, code = game_error.BAD_REQUEST, error = "player_id must be a non-empty string" }
    end

    local until_ts = to_exact_integer(args.ban_until)
    if until_ts == nil or until_ts < 0 then
        return { ok = false, code = game_error.BAD_REQUEST, error = "ban_until must be a non-negative integer" }
    end
    if args.message ~= nil and type(args.message) ~= "string" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "message must be a string" }
    end

    local code, acc
    if has_account then
        code, acc = network_rpc.call(".database", "find_one", "accounts", { account = args.account })
    else
        code, acc = network_rpc.call(".database", "find_one", "accounts", { player_id = args.player_id })
    end
    if code ~= base_error.succ then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "account query failed" }
    end
    if not acc then
        return { ok = false, code = game_error.NOT_FOUND, error = "account not found" }
    end
    if has_account and has_player_id and acc.player_id ~= args.player_id then
        return { ok = false, code = game_error.BAD_REQUEST, error = "account and player_id mismatch" }
    end

    local ok, err_code, err_msg = self:_commit_ban(acc, until_ts, args.message)
    if not ok then
        return { ok = false, code = err_code, error = err_msg }
    end
    return {
        ok = true,
        result = {
            account = acc.account,
            player_id = acc.player_id,
            ban_until = until_ts,
        },
    }
end

---@param args table
---@return table
function Login:_gm_maintenance(args)
    if type(args.enabled) ~= "boolean" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "enabled must be a boolean" }
    end
    local maintain_at
    if args.maintain_at ~= nil then
        maintain_at = to_exact_integer(args.maintain_at)
        if maintain_at == nil or maintain_at < 0 then
            return { ok = false, code = game_error.BAD_REQUEST, error = "maintain_at must be a non-negative integer" }
        end
    end
    if args.whitelist ~= nil then
        if type(args.whitelist) ~= "table" then
            return { ok = false, code = game_error.BAD_REQUEST, error = "whitelist must be a table" }
        end
        for k, v in pairs(args.whitelist) do
            local valid_array = type(k) == "number" and math.type(k) == "integer" and type(v) == "string" and v ~= ""
            local valid_set = type(k) == "string" and k ~= "" and type(v) == "boolean"
            if not (valid_array or valid_set) then
                return { ok = false, code = game_error.BAD_REQUEST, error = "whitelist contains invalid entry" }
            end
        end
    end
    if args.notify ~= nil and type(args.notify) ~= "boolean" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "notify must be a boolean" }
    end
    if args.title ~= nil and type(args.title) ~= "string" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "title must be a string" }
    end
    if args.content ~= nil and type(args.content) ~= "string" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "content must be a string" }
    end

    local state = self:maintenance(nil, args.enabled, {
        maintain_at = maintain_at,
        whitelist = args.whitelist,
    })

    if args.notify == true and type(args.content) == "string" and args.content ~= "" then
        push.broadcast("SystemNoticePush", {
            title = args.title or "",
            content = args.content,
        })
    end

    return { ok = true, result = state }
end

---@param args table
---@return table
function Login:_gm_reload_data(args)
    local names = args.names
    if names ~= nil then
        if type(names) ~= "table" or #names == 0 then
            return { ok = false, code = game_error.BAD_REQUEST, error = "names must be a non-empty array" }
        end
        local total_keys = 0
        for k, v in pairs(names) do
            total_keys = total_keys + 1
            if
                type(k) ~= "number"
                or math.type(k) ~= "integer"
                or k < 1
                or k > #names
                or not is_valid_table_name(v)
            then
                return { ok = false, code = game_error.BAD_REQUEST, error = "names must contain valid table names" }
            end
        end
        if total_keys ~= #names then
            return { ok = false, code = game_error.BAD_REQUEST, error = "names must be a dense array" }
        end
    end

    local data_dir = self.config and self.config.data and self.config.data.dir
    if type(data_dir) ~= "string" or data_dir == "" then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "data.dir not configured" }
    end

    local ok_reload, reloaded_or_err, extra_err = pcall(datatable.reload, data_dir, names)
    if not ok_reload then
        return { ok = false, code = game_error.BAD_REQUEST, error = tostring(reloaded_or_err) }
    end
    if reloaded_or_err == nil or reloaded_or_err == false then
        return { ok = false, code = game_error.BAD_REQUEST, error = tostring(extra_err or "reload_data failed") }
    end
    return {
        ok = true,
        result = {
            reloaded = reloaded_or_err,
        },
    }
end

---@param args table
---@return table
function Login:_gm_log_level(args)
    local level = args.level
    if type(level) ~= "string" or not VALID_LOG_LEVELS[level] then
        return { ok = false, code = game_error.BAD_REQUEST, error = "level must be debug, info, warn, or error" }
    end
    local rpc_code, res = network_rpc.call(".main", "set_log_level", level)
    if rpc_code ~= base_error.succ then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "set_log_level rpc failed" }
    end
    return {
        ok = true,
        result = type(res) == "table" and res or { level = level },
    }
end

---@param args table
---@return table
function Login:_gm_clock_offset(args)
    local env_name = self.config and self.config.runtime and self.config.runtime.env
    if env_name == "prod" or type(env_name) ~= "string" or env_name == "" then
        return { ok = false, code = game_error.FORBIDDEN, error = "clock_offset forbidden in prod" }
    end

    local offset_sec = to_exact_integer(args.offset_sec)
    if offset_sec == nil then
        return { ok = false, code = game_error.BAD_REQUEST, error = "offset_sec must be an integer" }
    end
    if args.trigger_rollover ~= nil and type(args.trigger_rollover) ~= "boolean" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "trigger_rollover must be a boolean" }
    end
    local trigger_rollover = args.trigger_rollover ~= false

    clock.set_offset(offset_sec, env_name)

    local targets = self:_all_agent_targets()
    local results = network_rpc.select_call(
        targets,
        GM_FANOUT_TIMEOUT_TICKS,
        "set_clock_offset",
        offset_sec,
        trigger_rollover
    )
    local updated = 0
    local failed = 0
    local rolled_day = 0
    local rolled_week = 0
    for name, item in pairs(results) do
        if item.code == base_error.succ and type(item.value) == "table" and item.value.ok == true then
            updated = updated + 1
            rolled_day = rolled_day + (item.value.rolled_day or 0)
            rolled_week = rolled_week + (item.value.rolled_week or 0)
        else
            failed = failed + 1
            log.warn("login", "gm_clock_offset", "同步时钟偏移失败 agent=%s code=%s", name, tostring(item.code))
        end
    end
    if failed > 0 and updated == 0 then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "set_clock_offset rpc failed" }
    end
    return {
        ok = true,
        result = {
            offset_sec = clock.get_offset(),
            now = clock.now(),
            agents_updated = updated,
            rolled_day = rolled_day,
            rolled_week = rolled_week,
        },
    }
end

---@param args table
---@return table
function Login:_gm_player_cmd(args)
    local pid = args.player_id
    if type(pid) ~= "string" or pid == "" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "player_id required" }
    end
    local sub_cmd = args.command
    if type(sub_cmd) ~= "string" or sub_cmd == "" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "command required" }
    end
    if args.args ~= nil and type(args.args) ~= "table" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "args must be a table" }
    end

    local game_node, agent_service = route.locate(pid, self.config.topology)
    local target = self:_agent_target(game_node, agent_service)
    local rpc_code, res = network_rpc.call(target, "player_gm", pid, sub_cmd, args.args or {})
    if rpc_code ~= base_error.succ then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "player_gm rpc failed" }
    end
    if type(res) ~= "table" then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "invalid player_gm response" }
    end
    return res
end

---@param args table
---@return table
function Login:_gm_inbox_enqueue(args)
    local pid = args.player_id
    if type(pid) ~= "string" or pid == "" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "player_id required" }
    end
    local kind = args.kind
    if type(kind) ~= "string" or kind == "" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "kind required" }
    end
    local op_id = args.id
    if op_id ~= nil then
        if type(op_id) ~= "string" or op_id == "" then
            return { ok = false, code = game_error.BAD_REQUEST, error = "id must be a non-empty string" }
        end
    else
        op_id = "gm-" .. crypto.random_hex(16)
    end
    if args.payload ~= nil and type(args.payload) ~= "table" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "payload must be a table" }
    end
    local ttl_sec
    if args.ttl_sec ~= nil then
        ttl_sec = to_exact_integer(args.ttl_sec)
        if ttl_sec == nil or ttl_sec < 1 then
            return { ok = false, code = game_error.BAD_REQUEST, error = "ttl_sec must be a positive integer" }
        end
    end

    local ok_enq, doc_or_err, created = pcall(inbox.enqueue, pid, {
        id = op_id,
        kind = kind,
        payload = args.payload or {},
        ttl_sec = ttl_sec,
    })
    if not ok_enq then
        log.failure(
            "login",
            "gm_inbox_enqueue",
            string.format("player_id=%s kind=%s err=%s", pid, kind, tostring(doc_or_err))
        )
        return { ok = false, code = game_error.INTERNAL_ERROR, error = tostring(doc_or_err) }
    end
    return {
        ok = true,
        result = {
            id = op_id,
            player_id = pid,
            kind = kind,
            created = created == true,
        },
    }
end

---@param ctx base.CommandContext?
---@param command string
---@param args table?
---@return table
function Login:gm_execute(ctx, command, args)
    if type(command) ~= "string" or command == "" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "gm command required" }
    end
    if args ~= nil and type(args) ~= "table" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "gm args must be a table" }
    end
    local ok, res = assert(self.gm):execute_server(command, args or {}, {
        source = type(ctx) == "table" and ctx.source or nil,
    })
    if not ok then
        if res == "unknown_command" then
            return { ok = false, code = game_error.NOT_FOUND, error = "unknown_command" }
        end
        log.failure("login", "gm_execute", string.format("command=%s err=%s", command, tostring(res)))
        return { ok = false, code = game_error.INTERNAL_ERROR, error = tostring(res) }
    end
    if type(res) == "table" and type(res.ok) == "boolean" then
        return res
    end
    return { ok = true, result = res }
end

---@param service_label string
---@return helper.MetricFamily[]
function Login:metrics(service_label)
    local reg = Metrics:new({ service = service_label })
    reg:define("login_requests_total", "counter", "Total number of login attempts processed")
    reg:define("login_gates_connected", "gauge", "Number of active gate nodes reporting heartbeats")
    reg:inc("login_requests_total", { status = "ok" }, self.login_ok_total)
    reg:inc("login_requests_total", { status = "fail" }, self.login_fail_total)
    local gate_count = 0
    for _ in pairs(self.gates) do
        gate_count = gate_count + 1
    end
    reg:set("login_gates_connected", nil, gate_count)
    return reg:export()
end

return Login
