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
local RedisLock = require("helper.redis_lock")
local network_rpc = require("network.rpc")
local nodes = require("network.nodes")
local game_config = require("game.config")
local protocol = require("game.protocol")
local game_error = require("game.error")
local datatable = require("game.datatable")
local auth = require("game.auth")
local GameId = require("game.id")
local route = require("game.route")
local clock = require("game.clock")
local calendar = require("game.calendar")
local server_meta = require("game.server_meta")
local alert = require("game.alert")
local push = require("game.push")
local audit = require("game.audit")
local Gm = require("game.gm")
local inbox = require("game.inbox")
local payment = require("game.payment")

local GATE_RECONNECT_GAP_SEC = 20
local ONLINE_CACHE_REFRESH_SEC = 5
local ONLINE_CACHE_STALE_SEC = 15
local ONLINE_QUERY_TIMEOUT_TICKS = 150
local AGENT_AUTH_TIMEOUT_TICKS = 800
local AUTH_RETURN_RESERVE_TICKS = 50
local DB_CALL_TIMEOUT_TICKS = 300
local GM_FANOUT_TIMEOUT_TICKS = 300
local LOGIN_LOCK_TTL_MS = 10000
local LOGIN_LOCK_TIMEOUT_TICKS = 300
local TIMER_CLOSE_WAIT_SEC = 5
local MAX_PLAYER_ID_BYTES = 128
local VALID_LOG_LEVELS = {
    debug = true,
    info = true,
    warn = true,
    error = true,
}

---@class game.GateBootEntry
---@field gate_boot string
---@field last_seen number

---@class game.MaintenanceState
---@field enabled boolean
---@field maintain_at integer
---@field whitelist table<string, boolean>

---@class game.AgentOnlineSample
---@field online integer
---@field loaded integer
---@field updated_at number

---@class game.OnlineStats
---@field online integer
---@field loaded integer
---@field agents table<string, { online: integer, loaded: integer }>
---@field complete boolean
---@field degraded boolean
---@field failed_agents string[]
---@field stale_agents string[]
---@field updated_at number

---@class game.LoginService
---@field new fun(self: game.LoginService): game.LoginService
---@field config table?
---@field boot_id string?
---@field id_gen game.Id?
---@field login_bucket helper.TokenBucket?
---@field reconnect_bucket helper.TokenBucket?
---@field timer helper.Timer?
---@field gate_boots table<string, game.GateBootEntry>
---@field reconnecting_gates table<string, boolean>
---@field maintenance_state game.MaintenanceState
---@field in_flight_accounts table<string, boolean>
---@field online_cache_timer_id integer?
---@field cached_online_stats game.OnlineStats?
---@field cached_online_at number
---@field online_cache_stale_sec number
---@field agent_online_samples table<string, game.AgentOnlineSample>
---@field online_stats_missing_agents integer
---@field online_cache_refreshing boolean
---@field wall_time_fn (fun(): integer)?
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
    sync_maintenance = true,
    sync_reload_data = true,
    sync_log_level = true,
    sync_clock_offset = true,
    sync_open_time = true,
}

local ACCOUNT_GUARD_MT = {
    __close = function(guard)
        guard.owner.in_flight_accounts[guard.account] = nil
    end,
}

local GATE_RECONNECT_GUARD_MT = {
    __close = function(guard)
        guard.owner.reconnecting_gates[guard.gate_node] = nil
    end,
}

local ONLINE_CACHE_GUARD_MT = {
    __close = function(guard)
        guard.owner.online_cache_refreshing = false
    end,
}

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
    self.reconnect_bucket = nil
    self.timer = nil
    self.gate_boots = {}
    self.reconnecting_gates = {}
    self.maintenance_state = {
        enabled = false,
        maintain_at = 0,
        whitelist = {},
    }
    self.in_flight_accounts = {}
    self.online_cache_timer_id = nil
    self.cached_online_stats = nil
    self.cached_online_at = -1
    self.online_cache_stale_sec = ONLINE_CACHE_STALE_SEC
    self.agent_online_samples = {}
    self.online_stats_missing_agents = 0
    self.online_cache_refreshing = false
    self.wall_time_fn = nil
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
    clock.attach()
    server_meta.attach()

    local game_cfg = self.config.game
    local server_id = self:_server_id()
    self.boot_id = assert(server_meta.get_boot_id(), "login 启动前必须先执行 server_meta.init()")
    -- 启动期从 server_meta 恢复持久化维护状态；读库失败直接 fail-fast 阻止启动，绝不当成非维护放行玩家。
    local persisted_maint = server_meta.load_maintenance({ server_id = server_id })
    self.maintenance_state = {
        enabled = persisted_maint.enabled == true,
        maintain_at = persisted_maint.maintain_at or 0,
        whitelist = normalize_whitelist(persisted_maint.whitelist),
    }
    self.id_gen = GameId:new()
    self.login_bucket = TokenBucket:new(game_cfg.login_rate_capacity, game_cfg.login_rate_per_sec)
    self.reconnect_bucket = TokenBucket:new(game_cfg.login_rate_capacity, game_cfg.login_rate_per_sec)
    self.timer = Timer:new({ log_tag = "login" })
    self.topology_hash = route.topology_hash(self.config.topology)
    self.gm = Gm:new()
    self:_register_gm_commands()
    self.online_cache_timer_id = self.timer:every(ONLINE_CACHE_REFRESH_SEC, self, "_refresh_online_cache")

    ---@diagnostic disable-next-line: missing-parameter
    cluster.register("login")
    log.info(
        "login",
        "init",
        "登录服务已就绪 node=%s server_id=%d boot_id=%s topology_hash=%s maintenance=%s",
        self.config.node.name,
        server_id,
        self.boot_id,
        self.topology_hash,
        tostring(self.maintenance_state.enabled)
    )
end

---@return boolean
function Login:close()
    if self.timer and not self.timer.closed then
        self.timer:close(TIMER_CLOSE_WAIT_SEC)
    end
    -- 关服已停止受理新登录/重连；在进入逐个 Agent 存盘前，先统一向本节点全部 Agent 发送关服停接客并踢人，
    -- 同时阻断其他 Game 节点路由过来的登录/重连请求。RPC 明确失败时返回 false，允许人工重试。
    local agents_per_game = self.config and self.config.topology and self.config.topology.agents_per_game or 0
    if agents_per_game > 0 then
        local targets = {}
        for i = 1, agents_per_game do
            local svc_name = "agent_" .. i
            targets[svc_name] = "." .. svc_name
        end
        local ok_kick, results = pcall(
            network_rpc.select_call,
            targets,
            GM_FANOUT_TIMEOUT_TICKS,
            "shutdown_kick",
            "server shutting down"
        )
        if not ok_kick then
            log.failure("login", "close", "关服通知 Agent 停接客踢人异常 err=" .. tostring(results))
            return false
        end
        local failed = {}
        for name in pairs(targets) do
            local item = type(results) == "table" and results[name] or nil
            if not item or item.code ~= base_error.succ then
                failed[#failed + 1] = string.format("%s(code=%s)", name, tostring(item and item.code))
            end
        end
        if #failed > 0 then
            table.sort(failed)
            log.failure("login", "close", "关服通知 Agent 停接客踢人失败 agents=" .. table.concat(failed, ","))
            return false
        end
    end
    datatable.detach()
    clock.detach()
    server_meta.detach()
    return true
end

---@return integer
function Login:_server_id()
    local server_id = self.config and self.config.server and self.config.server.server_id
    assert(
        type(server_id) == "number" and math.type(server_id) == "integer" and server_id >= 1,
        "login 缺少合法的 server.server_id 配置"
    )
    return server_id
end

---@return number
function Login:_monotonic_sec()
    return skynet.now() / 100
end

---@return integer
function Login:_wall_time_sec()
    if self.wall_time_fn then
        return self.wall_time_fn()
    end
    return os.time()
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

---@param budget_ticks integer
---@param started_at integer
---@param reserve_ticks integer?
---@return integer
function Login:_remaining_budget_ticks(budget_ticks, started_at, reserve_ticks)
    local elapsed = skynet.now() - started_at
    if elapsed < 0 then
        elapsed = 0
    end
    local reserve = reserve_ticks or 0
    if reserve > 0 then
        local cap = math.floor(budget_ticks / 4)
        if reserve > cap then
            reserve = cap
        end
    end
    return math.floor(budget_ticks - elapsed - reserve)
end

---@param budget_ticks integer
---@param started_at integer
---@param cmd string
---@param ... any
---@return base_error
---@return any ...
function Login:_db_call_bounded(budget_ticks, started_at, cmd, ...)
    local rem = self:_remaining_budget_ticks(budget_ticks, started_at, AUTH_RETURN_RESERVE_TICKS)
    if rem <= 0 then
        return base_error.timeout
    end
    local ticks = cmd == "find_and_modify" and rem or math.min(DB_CALL_TIMEOUT_TICKS, rem)
    return network_rpc.call_timeout(".database", ticks, cmd, ...)
end

---@param target network.RpcAddress
---@param req table
---@param player_id string
function Login:_cleanup_late_agent_session(target, req, player_id)
    network_rpc.send(
        target,
        "disconnect",
        player_id,
        req.gate_node,
        req.gate_service,
        req.gate_boot,
        req.session_id
    )
end

---@param target network.RpcAddress
---@param cmd string
---@param req table
---@param timeout_ticks integer
---@return base_error
---@return any
function Login:_call_agent_auth(target, cmd, req, timeout_ticks)
    return network_rpc.call_timeout(target, timeout_ticks, cmd, req)
end

---@return table<string, network.RpcAddress>
function Login:_peer_login_targets()
    local targets = {}
    local topology = self.config and self.config.topology
    local self_node = self.config and self.config.node and self.config.node.name
    if type(topology) ~= "table" or type(topology.game_nodes) ~= "table" then
        return targets
    end
    for i = 1, #topology.game_nodes do
        local node_name = topology.game_nodes[i]
        if node_name ~= self_node then
            targets[node_name] = network_rpc.remote(node_name, "@login")
        end
    end
    return targets
end

---记录最近观测到的网关实例标识；仅在网关重启（boot 变更）或长时间静默恢复时异步刷新集群通道（SB-002）。
---@param gate_node string
---@param gate_service string
---@param gate_boot string
function Login:_observe_gate(gate_node, gate_service, gate_boot)
    local key = gate_key(gate_node, gate_service)
    local now = self:_monotonic_sec()
    local prev = self.gate_boots[key]
    -- 先更新最新记录再让出，避免并发 ping/登录重复触发重连。
    self.gate_boots[key] = {
        gate_boot = gate_boot,
        last_seen = now,
    }
    if prev == nil then
        return
    end
    if prev.gate_boot ~= gate_boot then
        log.warn(
            "login",
            "ping",
            "检测到网关重启 gate_node=%s gate_service=%s old_boot=%s new_boot=%s",
            gate_node,
            gate_service,
            prev.gate_boot,
            gate_boot
        )
        self:_schedule_gate_reconnect(gate_node)
    elseif (now - prev.last_seen) >= GATE_RECONNECT_GAP_SEC then
        log.warn(
            "login",
            "ping",
            "失联网关重新接入，刷新集群连接 gate_node=%s gate_service=%s gate_boot=%s",
            gate_node,
            gate_service,
            gate_boot
        )
        self:_schedule_gate_reconnect(gate_node)
    end
end

---异步单飞重连指定网关集群通道，避免同步阻塞 ping 心跳引发假失联。
---@param gate_node string
function Login:_schedule_gate_reconnect(gate_node)
    if self.reconnecting_gates[gate_node] then
        return
    end
    local run = function()
        local _guard <close> = setmetatable({ owner = self, gate_node = gate_node }, GATE_RECONNECT_GUARD_MT)
        local _ = _guard
        pcall(nodes.reconnect, gate_node)
        network_rpc.invalidate(gate_node)
    end
    self.reconnecting_gates[gate_node] = true
    if type(skynet.fork) == "function" then
        skynet.fork(run)
    else
        run()
    end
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

---@param use_retained_samples boolean?
---@return game.OnlineStats
function Login:_query_online_stats(use_retained_samples)
    local now = self:_monotonic_sec()
    local targets = self:_all_agent_targets()
    local results = network_rpc.select_call(targets, ONLINE_QUERY_TIMEOUT_TICKS, "online")
    local total_online = 0
    local total_loaded = 0
    local per_agent = {}
    local failed_agents = {}
    local stale_agents = {}
    local target_names = {}
    for name in pairs(targets) do
        target_names[#target_names + 1] = name
    end
    table.sort(target_names)

    for i = 1, #target_names do
        local name = target_names[i]
        local item = results[name]
        if item ~= nil and item.code == base_error.succ and type(item.value) == "table" then
            local online = item.value.online or 0
            local loaded = item.value.loaded or 0
            self.agent_online_samples[name] = {
                online = online,
                loaded = loaded,
                updated_at = now,
            }
            total_online = total_online + online
            total_loaded = total_loaded + loaded
            per_agent[name] = { online = online, loaded = loaded }
        else
            failed_agents[#failed_agents + 1] = name
            local sample = use_retained_samples and self.agent_online_samples[name] or nil
            if sample ~= nil and (now - sample.updated_at) <= self.online_cache_stale_sec then
                total_online = total_online + sample.online
                total_loaded = total_loaded + sample.loaded
                per_agent[name] = { online = sample.online, loaded = sample.loaded }
            else
                if use_retained_samples and sample ~= nil then
                    -- 过期样本不再计入总数，避免失联或旧满服样本长期阻断健康节点登录。
                    self.agent_online_samples[name] = nil
                end
                stale_agents[#stale_agents + 1] = name
            end
        end
    end

    local complete = #failed_agents == 0
    local degraded = #stale_agents > 0
    if not complete then
        log.warn(
            "login",
            "online_stats",
            "在线人数查询存在缺失节点 failed=%s stale=%s retained_online=%d",
            table.concat(failed_agents, ","),
            table.concat(stale_agents, ","),
            total_online
        )
    end
    if use_retained_samples then
        self.online_stats_missing_agents = #failed_agents
        if degraded then
            alert.emit(
                "login",
                "online_stats_degraded",
                "online stats incomplete or stale: " .. table.concat(stale_agents, ","),
                { failed_agents = failed_agents, stale_agents = stale_agents }
            )
        end
    end

    return {
        online = total_online,
        loaded = total_loaded,
        agents = per_agent,
        complete = complete,
        degraded = degraded,
        failed_agents = failed_agents,
        stale_agents = stale_agents,
        updated_at = now,
    }
end

---@return game.OnlineStats?
function Login:_refresh_online_cache()
    if self.online_cache_refreshing then
        return self.cached_online_stats
    end
    self.online_cache_refreshing = true
    local _guard <close> = setmetatable({ owner = self }, ONLINE_CACHE_GUARD_MT)
    local _ = _guard

    local stats = self:_query_online_stats(true)
    self.cached_online_stats = stats
    self.cached_online_at = stats.updated_at
    return stats
end

---@return game.OnlineStats?
function Login:_get_cached_online_stats()
    -- 登录只读最近有效缓存估值，不做冷启动同步扇出或排队等待；冷启动及整份缓存过期时返回 nil，交由令牌桶控制增速。
    local stats = self.cached_online_stats
    if stats == nil then
        return nil
    end
    local now = self:_monotonic_sec()
    if (now - stats.updated_at) > self.online_cache_stale_sec then
        return nil
    end
    return stats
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
        or type(req.budget_ticks) ~= "number"
        or math.type(req.budget_ticks) ~= "integer"
        or req.budget_ticks < 1
    then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.BAD_REQUEST, error = "invalid login request" }
    end

    -- 先做廉价 HMAC 验签再扣全局限流桶，防止少量恶意连接发假票据耗尽全服登录配额。
    local auth_ok, account_or_err = auth.verify(req.token, self.config.auth, self.wall_time_fn)
    if not auth_ok then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.UNAUTHORIZED, error = tostring(account_or_err or "unauthorized") }
    end
    local account = account_or_err

    if not game_config.version_at_least(req.client_version, self.config.game.min_client_version) then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.VERSION_TOO_OLD, error = "client version too old" }
    end

    if not self.login_bucket:allow() then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.SERVER_BUSY, error = "login rate limited" }
    end

    if self.in_flight_accounts[account] then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.BUSY, error = "login in progress" }
    end
    self.in_flight_accounts[account] = true
    local _guard <close> = setmetatable({ owner = self, account = account }, ACCOUNT_GUARD_MT)
    local _ = _guard

    local started_at = skynet.now()
    local budget_ticks = req.budget_ticks

    local server_id = self:_server_id()

    local function acquire_global_login_lock()
        if not (self.config and self.config.redis ~= nil) then
            return nil, nil
        end
        local rem = self:_remaining_budget_ticks(budget_ticks, started_at, AUTH_RETURN_RESERVE_TICKS)
        if rem <= 0 then
            return nil, "budget_exhausted"
        end
        local lock_timeout = math.min(LOGIN_LOCK_TIMEOUT_TICKS, rem)
        return RedisLock.acquire(string.format("lock:login:%d:%s", server_id, account), LOGIN_LOCK_TTL_MS, {
            redis_addr = ".redis",
            timeout_ticks = lock_timeout,
            rpc = network_rpc,
        })
    end
    local _redis_lock <close>, redis_lock_token_or_err = acquire_global_login_lock()
    if not _redis_lock then
        if redis_lock_token_or_err == "budget_exhausted" then
            self.login_fail_total = self.login_fail_total + 1
            return { ok = false, code = game_error.SERVER_BUSY, error = "login timeout" }
        elseif redis_lock_token_or_err == "locked" then
            self.login_fail_total = self.login_fail_total + 1
            return { ok = false, code = game_error.BUSY, error = "login in progress" }
        elseif redis_lock_token_or_err ~= nil then
            -- Redis 为节点启动必需依赖；此处仅针对运行期 Redis 短暂抖动/重启做降级兜底并上报去重告警，避免全服登录瘫痪。
            log.warn(
                "login",
                "redis_lock",
                "运行期全局登录锁获取失败，临时降级本节点守卫 account=%s err=%s",
                account,
                tostring(redis_lock_token_or_err)
            )
            alert.emit("login", "redis_lock_degraded", tostring(redis_lock_token_or_err), { account = account })
        end
    end

    local find_code, acc = self:_db_call_bounded(
        budget_ticks,
        started_at,
        "find_one",
        "accounts",
        { account = account, server_id = server_id }
    )
    if find_code == base_error.timeout then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.SERVER_BUSY, error = "account lookup timeout" }
    end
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

    local is_exempt_limit = (type(acc) == "table" and acc.is_gm == true)
        or self.maintenance_state.whitelist[account] == true
    if not is_exempt_limit then
        -- 在线人数属于容量软上限：仅比对最近有效估值，冷启动或过期无有效样本时由令牌桶控制增速放行，避免故障放大为长期拒登。
        local stats = self:_get_cached_online_stats()
        if stats ~= nil and stats.online >= self.config.game.max_online then
            self.login_fail_total = self.login_fail_total + 1
            return { ok = false, code = game_error.SERVER_BUSY, error = "server online limit reached" }
        end
    end

    if acc == nil then
        local ok_id, new_pid = pcall(self.id_gen.next_id, self.id_gen, "player_id")
        if not ok_id or type(new_pid) ~= "string" or new_pid == "" then
            log.failure("login", "next_id", new_pid)
            self.login_fail_total = self.login_fail_total + 1
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "allocate player_id failed" }
        end

        local upsert_code, doc = self:_db_call_bounded(budget_ticks, started_at, "find_and_modify", "accounts", {
            query = { account = account, server_id = server_id },
            update = {
                ["$setOnInsert"] = {
                    account = account,
                    server_id = server_id,
                    player_id = new_pid,
                    created_at = clock.now(),
                    ban_until = 0,
                    is_gm = false,
                },
            },
            upsert = true,
            new = true,
        })
        if upsert_code == base_error.call_fail then
            -- 多节点同账号并发首次登录时 MongoDB 唯一索引可能抛 E11000，回读一次已建账号。
            local retry_code, retry_acc = self:_db_call_bounded(
                budget_ticks,
                started_at,
                "find_one",
                "accounts",
                { account = account, server_id = server_id }
            )
            if retry_code == base_error.succ and type(retry_acc) == "table" and type(retry_acc.player_id) == "string" then
                upsert_code = base_error.succ
                doc = retry_acc
            elseif retry_code == base_error.timeout then
                upsert_code = base_error.timeout
            end
        end
        if upsert_code == base_error.timeout then
            self.login_fail_total = self.login_fail_total + 1
            return { ok = false, code = game_error.SERVER_BUSY, error = "account creation timeout" }
        end
        if upsert_code ~= base_error.succ or type(doc) ~= "table" or type(doc.player_id) ~= "string" then
            self.login_fail_total = self.login_fail_total + 1
            return { ok = false, code = game_error.INTERNAL_ERROR, error = "account creation failed" }
        end
        acc = doc
    end

    if acc.ban_until and acc.ban_until > self:_wall_time_sec() then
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

    self:_observe_gate(req.gate_node, req.gate_service, req.gate_boot)

    local player_id = acc.player_id
    local game_node, agent_service = route.locate(player_id, self.config.topology)
    local target = self:_agent_target(game_node, agent_service)

    local rem_for_agent = self:_remaining_budget_ticks(budget_ticks, started_at, AUTH_RETURN_RESERVE_TICKS)
    if rem_for_agent <= 0 then
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.SERVER_BUSY, error = "login timeout" }
    end
    local agent_timeout = math.min(AGENT_AUTH_TIMEOUT_TICKS, rem_for_agent)

    local rpc_code, res = self:_call_agent_auth(target, "login", {
        player_id = player_id,
        account = account,
        gate_node = req.gate_node,
        gate_service = req.gate_service,
        gate_boot = req.gate_boot,
        session_id = req.session_id,
        seq = req.seq or 0,
        budget_ticks = rem_for_agent,
        topology_hash = self.topology_hash,
        ip = req.ip,
        client_version = req.client_version,
        client_info = req.client_info,
        maintain_at = self.maintenance_state.maintain_at or 0,
        is_gm = acc.is_gm == true,
    }, agent_timeout)

    if rpc_code == base_error.timeout then
        self:_cleanup_late_agent_session(target, req, player_id)
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.SERVER_BUSY, error = "agent login timeout" }
    end
    if rpc_code ~= base_error.succ then
        -- call_fail 也可能发生在 agent 已提交绑定后（如回包链路断开），统一按四元组幂等清理防幽灵在线。
        self:_cleanup_late_agent_session(target, req, player_id)
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "agent login rpc failed" }
    end
    if type(res) ~= "table" or not res.ok then
        if type(res) ~= "table" then
            self:_cleanup_late_agent_session(target, req, player_id)
        end
        self.login_fail_total = self.login_fail_total + 1
        return {
            ok = false,
            code = (type(res) == "table" and res.code) or game_error.INTERNAL_ERROR,
            error = (type(res) == "table" and res.error) or "agent login rejected",
        }
    end
    if type(res.frames) ~= "table" or #res.frames == 0 then
        self:_cleanup_late_agent_session(target, req, player_id)
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "agent login missing frames" }
    end

    -- 在最终预算校验前显式按剩余预算释放 Redis 锁，确保解锁等待计入总预算且不在 return 之后阻塞撑爆网关超时。
    if _redis_lock and _redis_lock:is_held() then
        local rem_for_unlock = self:_remaining_budget_ticks(budget_ticks, started_at, AUTH_RETURN_RESERVE_TICKS)
        if rem_for_unlock <= 0 then
            self:_cleanup_late_agent_session(target, req, player_id)
            self.login_fail_total = self.login_fail_total + 1
            return { ok = false, code = game_error.SERVER_BUSY, error = "login timeout" }
        end
        _redis_lock.timeout_ticks = math.min(_redis_lock.timeout_ticks, rem_for_unlock)
        _redis_lock:release()
    end

    local rem_after = self:_remaining_budget_ticks(budget_ticks, started_at, AUTH_RETURN_RESERVE_TICKS)
    if rem_after <= 0 then
        self:_cleanup_late_agent_session(target, req, player_id)
        self.login_fail_total = self.login_fail_total + 1
        return { ok = false, code = game_error.SERVER_BUSY, error = "login timeout" }
    end

    self.login_ok_total = self.login_ok_total + 1
    audit.emit("login", {
        player_id = player_id,
        account = account,
        server_id = server_id,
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
        game_boot = res.game_boot,
        frames = res.frames,
    }
end

---@param _ base.CommandContext
---@param req table
---@return table
function Login:reconnect(_, req)
    if
        type(req) ~= "table"
        or type(req.player_id) ~= "string"
        or req.player_id == ""
        or #req.player_id > MAX_PLAYER_ID_BYTES
        or type(req.gate_node) ~= "string"
        or req.gate_node == ""
        or type(req.gate_service) ~= "string"
        or req.gate_service == ""
        or type(req.gate_boot) ~= "string"
        or req.gate_boot == ""
        or type(req.session_id) ~= "number"
        or type(req.budget_ticks) ~= "number"
        or math.type(req.budget_ticks) ~= "integer"
        or req.budget_ticks < 1
    then
        return { ok = false, code = game_error.BAD_REQUEST, error = "invalid reconnect request" }
    end

    if not self.reconnect_bucket:allow() then
        return { ok = false, code = game_error.SERVER_BUSY, error = "reconnect rate limited" }
    end

    local started_at = skynet.now()
    local budget_ticks = req.budget_ticks
    local rem_for_agent = self:_remaining_budget_ticks(budget_ticks, started_at, AUTH_RETURN_RESERVE_TICKS)
    if rem_for_agent <= 0 then
        return { ok = false, code = game_error.SERVER_BUSY, error = "reconnect timeout" }
    end

    self:_observe_gate(req.gate_node, req.gate_service, req.gate_boot)

    local game_node, agent_service = route.locate(req.player_id, self.config.topology)
    local target = self:_agent_target(game_node, agent_service)
    local agent_timeout = math.min(AGENT_AUTH_TIMEOUT_TICKS, rem_for_agent)
    local agent_req = {
        gate_node = req.gate_node,
        gate_service = req.gate_service,
        gate_boot = req.gate_boot,
        session_id = req.session_id,
        seq = req.seq or 0,
        budget_ticks = rem_for_agent,
        topology_hash = self.topology_hash,
        player_id = req.player_id,
        resume_token = req.resume_token,
        last_sid = req.last_sid,
        ip = req.ip,
    }
    local rpc_code, res = self:_call_agent_auth(target, "reconnect", agent_req, agent_timeout)
    if rpc_code == base_error.timeout then
        self:_cleanup_late_agent_session(target, req, req.player_id)
        return { ok = false, code = game_error.SERVER_BUSY, error = "agent reconnect timeout" }
    end
    if rpc_code ~= base_error.succ then
        self:_cleanup_late_agent_session(target, req, req.player_id)
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "agent reconnect rpc failed" }
    end
    if type(res) ~= "table" or not res.ok then
        if type(res) ~= "table" then
            self:_cleanup_late_agent_session(target, req, req.player_id)
        end
        return {
            ok = false,
            code = (type(res) == "table" and res.code) or game_error.SESSION_EXPIRED,
            error = (type(res) == "table" and res.error) or "session expired",
        }
    end
    if type(res.frames) ~= "table" or #res.frames == 0 then
        self:_cleanup_late_agent_session(target, req, req.player_id)
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "agent reconnect missing frames" }
    end
    local rem_after = self:_remaining_budget_ticks(budget_ticks, started_at, AUTH_RETURN_RESERVE_TICKS)
    if rem_after <= 0 then
        self:_cleanup_late_agent_session(target, req, req.player_id)
        return { ok = false, code = game_error.SERVER_BUSY, error = "reconnect timeout" }
    end
    return {
        ok = true,
        player_id = req.player_id,
        game_node = game_node,
        agent_service = agent_service,
        game_boot = res.game_boot,
        frames = res.frames,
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

    self:_observe_gate(gate_node, gate_service, gate_boot)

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
    local server_id = self:_server_id()
    local upd_code, matched = network_rpc.call_no_timeout(
        ".database",
        "update_fields",
        "accounts",
        { account = acc.account, server_id = server_id },
        { ban_until = until_ts },
        { upsert = false }
    )
    if upd_code ~= base_error.succ or matched ~= 1 then
        return false, game_error.INTERNAL_ERROR, "update ban_until failed"
    end

    if until_ts > self:_wall_time_sec() and type(acc.player_id) == "string" and acc.player_id ~= "" then
        local kick_code = push.kick(acc.player_id, game_error.KICK_BANNED, true, message or "account banned")
        if kick_code ~= nil and kick_code ~= base_error.succ then
            log.warn("login", "ban_kick", "封禁后踢人通知失败 player_id=%s code=%s", acc.player_id, tostring(kick_code))
        end
    end

    audit.emit("ban", {
        account = acc.account,
        server_id = server_id,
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

    local server_id = self:_server_id()
    local code, acc = network_rpc.call(
        ".database",
        "find_one",
        "accounts",
        { account = account_or_player_id, server_id = server_id }
    )
    if code ~= base_error.succ then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "account query failed" }
    end
    if not acc then
        code, acc = network_rpc.call(
            ".database",
            "find_one",
            "accounts",
            { player_id = account_or_player_id, server_id = server_id }
        )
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
        { name = "set_open_time", method = "_gm_set_open_time", desc = "Set dynamic server open time and broadcast" },
        { name = "player_cmd",    method = "_gm_player_cmd",    desc = "Invoke a registered module.gm command on a player" },
        { name = "inbox_enqueue", method = "_gm_inbox_enqueue", desc = "Enqueue an idempotent pending_ops item" },
        { name = "inbox_stuck",   method = "_gm_inbox_stuck",   desc = "List stuck claimed or failed pending_ops items" },
        { name = "orders_stuck",  method = "_gm_orders_stuck",  desc = "List stuck claimed payment orders (read-only)" },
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
            failed = failed,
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

    local server_id = self:_server_id()
    local code, acc
    if has_account then
        code, acc = network_rpc.call(
            ".database",
            "find_one",
            "accounts",
            { account = args.account, server_id = server_id }
        )
    else
        code, acc = network_rpc.call(
            ".database",
            "find_one",
            "accounts",
            { player_id = args.player_id, server_id = server_id }
        )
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

    local next_enabled = args.enabled == true
    local next_maintain_at = maintain_at ~= nil and maintain_at or (self.maintenance_state.maintain_at or 0)
    local next_whitelist = args.whitelist ~= nil and normalize_whitelist(args.whitelist)
        or table.deep_copy(self.maintenance_state.whitelist)

    -- 先写库成功再改内存与同步对端，防止写库失败却改了内存导致重启丢维护状态或状态分裂。
    local ok_save, save_err = server_meta.save_maintenance({
        enabled = next_enabled,
        maintain_at = next_maintain_at,
        whitelist = next_whitelist,
    }, { server_id = self:_server_id() })
    if not ok_save then
        log.failure("login", "gm_maintenance", "持久化维护状态失败 err=" .. tostring(save_err))
        return { ok = false, code = game_error.INTERNAL_ERROR, error = save_err or "save maintenance failed" }
    end

    local state = self:maintenance(nil, next_enabled, {
        maintain_at = next_maintain_at,
        whitelist = next_whitelist,
    })

    -- 多 game 节点部署下向所有对端 @login 同步维护状态，避免网关轮询到未开启维护的节点绕过拦截。
    local peer_targets = self:_peer_login_targets()
    if next(peer_targets) ~= nil then
        local peer_results = network_rpc.select_call(peer_targets, GM_FANOUT_TIMEOUT_TICKS, "sync_maintenance",
            next_enabled, {
                maintain_at = next_maintain_at,
                whitelist = next_whitelist,
            })
        for peer_name, item in pairs(peer_results) do
            if item.code ~= base_error.succ then
                log.warn("login", "gm_maintenance", "同步维护态到对端失败 node=%s code=%s", peer_name, tostring(item.code))
            end
        end
    end

    if args.notify == true and type(args.content) == "string" and args.content ~= "" then
        push.broadcast("SystemNoticePush", {
            title = args.title or "",
            content = args.content,
        })
    end

    return { ok = true, result = state }
end

---@param _ base.CommandContext?
---@param enabled boolean
---@param opts { maintain_at: integer?, whitelist: table? }?
---@return game.MaintenanceState
function Login:sync_maintenance(_, enabled, opts)
    return self:maintenance(nil, enabled, opts)
end

---@param _ base.CommandContext?
---@param names string[]?
---@return table
function Login:sync_reload_data(_, names)
    local data_dir = self.config and self.config.data and self.config.data.dir
    if type(data_dir) ~= "string" or data_dir == "" then
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "data.dir not configured" }
    end
    local ok_reload, reloaded_or_err, extra_err, detail = pcall(datatable.reload, data_dir, names)
    if not ok_reload then
        return { ok = false, code = game_error.BAD_REQUEST, error = tostring(reloaded_or_err) }
    end
    if reloaded_or_err == nil or reloaded_or_err == false then
        return { ok = false, code = game_error.BAD_REQUEST, error = tostring(extra_err or "reload_data failed") }
    end
    local res = { ok = true, reloaded = reloaded_or_err }
    if type(detail) == "table" then
        res.checked_dependents = detail.checked_dependents
        res.cascaded = detail.cascaded
    end
    return res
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

    local local_res = self:sync_reload_data(nil, names)
    if not local_res.ok then
        return local_res
    end

    local peer_targets = self:_peer_login_targets()
    if next(peer_targets) ~= nil then
        local peer_results = network_rpc.select_call(peer_targets, GM_FANOUT_TIMEOUT_TICKS, "sync_reload_data", names)
        local failed_nodes = {}
        for peer_name, item in pairs(peer_results) do
            if item.code ~= base_error.succ or type(item.value) ~= "table" or item.value.ok ~= true then
                failed_nodes[#failed_nodes + 1] = peer_name
                log.warn("login", "gm_reload_data", "对端热更配表失败 node=%s code=%s", peer_name, tostring(item.code))
            end
        end
        if #failed_nodes > 0 then
            table.sort(failed_nodes)
            return {
                ok = false,
                code = game_error.INTERNAL_ERROR,
                error = "peer reload_data failed: " .. table.concat(failed_nodes, ","),
            }
        end
    end

    local result = {
        reloaded = local_res.reloaded,
    }
    if local_res.checked_dependents ~= nil then
        result.checked_dependents = local_res.checked_dependents
    end
    if local_res.cascaded ~= nil then
        result.cascaded = local_res.cascaded
    end
    return {
        ok = true,
        result = result,
    }
end

---@param _ base.CommandContext?
---@param level string
---@return table
function Login:sync_log_level(_, level)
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
function Login:_gm_log_level(args)
    local local_res = self:sync_log_level(nil, args.level)
    if not local_res.ok then
        return local_res
    end
    local peer_targets = self:_peer_login_targets()
    if next(peer_targets) ~= nil then
        local peer_results = network_rpc.select_call(peer_targets, GM_FANOUT_TIMEOUT_TICKS, "sync_log_level", args.level)
        for peer_name, item in pairs(peer_results) do
            if item.code ~= base_error.succ then
                log.warn("login", "gm_log_level", "同步日志级别到对端失败 node=%s code=%s", peer_name, tostring(item.code))
            end
        end
    end
    return local_res
end

---@param _ base.CommandContext?
---@param offset_sec integer
---@return table
function Login:sync_clock_offset(_, offset_sec)
    local env_name = self.config and self.config.runtime and self.config.runtime.env
    if env_name == "prod" or type(env_name) ~= "string" or env_name == "" then
        return { ok = false, code = game_error.FORBIDDEN, error = "clock_offset forbidden in prod" }
    end
    local parsed = to_exact_integer(offset_sec)
    if parsed == nil then
        return { ok = false, code = game_error.BAD_REQUEST, error = "offset_sec must be an integer" }
    end
    clock.publish_offset(parsed, env_name)
    return { ok = true, offset_sec = clock.get_offset(), now = clock.now() }
end

---@param _ base.CommandContext?
---@param open_time integer
---@return table
function Login:sync_open_time(_, open_time)
    local parsed = to_exact_integer(open_time)
    if parsed == nil or parsed < 1 then
        return { ok = false, code = game_error.BAD_REQUEST, error = "open_time must be a positive integer" }
    end
    server_meta.publish_local(parsed)
    return {
        ok = true,
        open_time = parsed,
        is_opened = server_meta.is_opened(),
        open_day = server_meta.open_day(nil, self.config and self.config.calendar),
    }
end

---@param args table
---@return integer? offset_sec
---@return string? err
function Login:_resolve_clock_offset_arg(args)
    local modes = 0
    if args.offset_sec ~= nil then
        modes = modes + 1
    end
    if args.add_sec ~= nil then
        modes = modes + 1
    end
    if args.target_time ~= nil then
        modes = modes + 1
    end
    if args.reset ~= nil then
        modes = modes + 1
    end
    if modes ~= 1 then
        return nil, "exactly one of offset_sec, add_sec, target_time, or reset must be provided"
    end

    if args.reset ~= nil then
        if args.reset ~= true then
            return nil, "reset must be true"
        end
        return 0, nil
    end

    if args.offset_sec ~= nil then
        local parsed = to_exact_integer(args.offset_sec)
        if parsed == nil then
            return nil, "offset_sec must be an integer"
        end
        return parsed, nil
    end

    if args.add_sec ~= nil then
        local delta = to_exact_integer(args.add_sec)
        if delta == nil then
            return nil, "add_sec must be an integer"
        end
        return clock.get_offset() + delta, nil
    end

    -- target_time 支持整数时间戳或 "YYYY-MM-DD HH:MM:SS" / "YYYY-MM-DD"
    local target_ts = to_exact_integer(args.target_time)
    if target_ts == nil then
        if type(args.target_time) == "string" and args.target_time ~= "" then
            local ok_p, parsed_ts = pcall(calendar.parse_datetime, args.target_time, self.config and self.config
                .calendar)
            if not ok_p then
                return nil, "invalid target_time: " .. tostring(parsed_ts)
            end
            target_ts = parsed_ts
        else
            return nil, "target_time must be an integer timestamp or datetime string"
        end
    end
    return target_ts - self:_wall_time_sec(), nil
end

---@param args table
---@return table
function Login:_gm_clock_offset(args)
    local env_name = self.config and self.config.runtime and self.config.runtime.env
    if env_name == "prod" or type(env_name) ~= "string" or env_name == "" then
        return { ok = false, code = game_error.FORBIDDEN, error = "clock_offset forbidden in prod" }
    end

    local offset_sec, arg_err = self:_resolve_clock_offset_arg(args)
    if offset_sec == nil then
        return { ok = false, code = game_error.BAD_REQUEST, error = arg_err }
    end
    if args.trigger_rollover ~= nil and type(args.trigger_rollover) ~= "boolean" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "trigger_rollover must be a boolean" }
    end
    local trigger_rollover = args.trigger_rollover ~= false

    local prev_offset = clock.get_offset()
    clock.publish_offset(offset_sec, env_name)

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
        clock.publish_offset(prev_offset, env_name)
        return { ok = false, code = game_error.INTERNAL_ERROR, error = "set_clock_offset rpc failed" }
    end

    -- 同步对端 game 节点的 @login 逻辑时钟偏移，保持全集群时间一致（在线 PingReq 由 agent 直接回复）。
    local peer_targets = self:_peer_login_targets()
    if next(peer_targets) ~= nil then
        local peer_results = network_rpc.select_call(peer_targets, GM_FANOUT_TIMEOUT_TICKS, "sync_clock_offset",
            offset_sec)
        for peer_name, item in pairs(peer_results) do
            if item.code ~= base_error.succ then
                log.warn("login", "gm_clock_offset", "同步时钟偏移到对端 login 失败 node=%s code=%s", peer_name, tostring(item.code))
            end
        end
    end

    return {
        ok = true,
        result = {
            offset_sec = clock.get_offset(),
            now = clock.now(),
            agents_updated = updated,
            agents_failed = failed,
            rolled_day = rolled_day,
            rolled_week = rolled_week,
        },
    }
end

---@param args table
---@return table
function Login:_gm_set_open_time(args)
    local has_ts = args.open_time ~= nil
    local has_str = args.open_time_str ~= nil
    if (has_ts and has_str) or (not has_ts and not has_str) then
        return { ok = false, code = game_error.BAD_REQUEST, error = "provide exactly one of open_time or open_time_str" }
    end
    if args.force ~= nil and type(args.force) ~= "boolean" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "force must be a boolean" }
    end

    local open_ts
    if has_ts then
        open_ts = to_exact_integer(args.open_time)
        if open_ts == nil or open_ts < 1 then
            return { ok = false, code = game_error.BAD_REQUEST, error = "open_time must be a positive integer" }
        end
    else
        if type(args.open_time_str) ~= "string" or args.open_time_str == "" then
            return { ok = false, code = game_error.BAD_REQUEST, error = "open_time_str must be a non-empty string" }
        end
        local ok_p, parsed_ts = pcall(calendar.parse_datetime, args.open_time_str, self.config and self.config.calendar)
        if not ok_p or type(parsed_ts) ~= "number" or parsed_ts < 1 then
            return { ok = false, code = game_error.BAD_REQUEST, error = "invalid open_time_str: " .. tostring(parsed_ts) }
        end
        open_ts = parsed_ts
    end

    local env_name = self.config and self.config.runtime and self.config.runtime.env
    local ok_set, err_set = server_meta.set_open_time(open_ts, {
        env = env_name,
        force = args.force == true,
        now = clock.now(),
        server_id = self:_server_id(),
    })
    if not ok_set then
        local code = (type(err_set) == "string" and err_set:find("force=true", 1, true)) and game_error.FORBIDDEN
            or game_error.INTERNAL_ERROR
        return { ok = false, code = code, error = tostring(err_set) }
    end

    local peer_targets = self:_peer_login_targets()
    if next(peer_targets) ~= nil then
        local peer_results = network_rpc.select_call(peer_targets, GM_FANOUT_TIMEOUT_TICKS, "sync_open_time", open_ts)
        for peer_name, item in pairs(peer_results) do
            if item.code ~= base_error.succ then
                log.warn("login", "gm_set_open_time", "同步开服时间到对端失败 node=%s code=%s", peer_name, tostring(item.code))
            end
        end
    end

    return {
        ok = true,
        result = {
            open_time = open_ts,
            is_opened = server_meta.is_opened(),
            open_day = server_meta.open_day(nil, self.config and self.config.calendar),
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
            status = type(doc_or_err) == "table" and doc_or_err.status or nil,
        },
    }
end

---@param args table
---@return table
function Login:_gm_inbox_stuck(args)
    local stale_sec
    if args.stale_sec ~= nil then
        stale_sec = to_exact_integer(args.stale_sec)
        if stale_sec == nil or stale_sec < 0 then
            return { ok = false, code = game_error.BAD_REQUEST, error = "stale_sec must be a non-negative integer" }
        end
    end
    local limit
    if args.limit ~= nil then
        limit = to_exact_integer(args.limit)
        if limit == nil or limit < 1 or limit > 200 then
            return { ok = false, code = game_error.BAD_REQUEST, error = "limit must be an integer in 1..200" }
        end
    end
    local player_id = args.player_id
    if player_id ~= nil and (type(player_id) ~= "string" or player_id == "") then
        return { ok = false, code = game_error.BAD_REQUEST, error = "player_id must be a non-empty string" }
    end
    local status = args.status
    if status ~= nil and status ~= "claimed" and status ~= "failed" then
        return { ok = false, code = game_error.BAD_REQUEST, error = "status must be claimed or failed" }
    end

    local ok_list, rows_or_err = pcall(inbox.list_stuck, {
        stale_sec = stale_sec,
        limit = limit,
        player_id = player_id,
        status = status,
        now = self:_wall_time_sec(),
    })
    if not ok_list then
        log.failure("login", "gm_inbox_stuck", tostring(rows_or_err))
        return { ok = false, code = game_error.INTERNAL_ERROR, error = tostring(rows_or_err) }
    end

    local rows = type(rows_or_err) == "table" and rows_or_err or {}
    local items = {}
    for i = 1, #rows do
        local row = rows[i]
        items[i] = {
            id = row._id,
            player_id = row.player_id,
            kind = row.kind,
            status = row.status,
            created_at = row.created_at,
            claimed_at = row.claimed_at,
            failed_at = row.failed_at,
            error = row.error,
            payload = row.payload,
        }
    end
    return {
        ok = true,
        result = {
            count = #items,
            items = items,
        },
    }
end

---@param args table
---@return table
function Login:_gm_orders_stuck(args)
    local stale_sec
    if args.stale_sec ~= nil then
        stale_sec = to_exact_integer(args.stale_sec)
        if stale_sec == nil or stale_sec < 0 then
            return { ok = false, code = game_error.BAD_REQUEST, error = "stale_sec must be a non-negative integer" }
        end
    end
    local limit
    if args.limit ~= nil then
        limit = to_exact_integer(args.limit)
        if limit == nil or limit < 1 or limit > 200 then
            return { ok = false, code = game_error.BAD_REQUEST, error = "limit must be an integer in 1..200" }
        end
    end
    local player_id = args.player_id
    if player_id ~= nil and (type(player_id) ~= "string" or player_id == "") then
        return { ok = false, code = game_error.BAD_REQUEST, error = "player_id must be a non-empty string" }
    end

    local ok_list, rows_or_err = pcall(payment.list_stuck, {
        stale_sec = stale_sec,
        limit = limit,
        player_id = player_id,
        now = self:_wall_time_sec(),
    })
    if not ok_list then
        log.failure("login", "gm_orders_stuck", tostring(rows_or_err))
        return { ok = false, code = game_error.INTERNAL_ERROR, error = tostring(rows_or_err) }
    end

    local rows = type(rows_or_err) == "table" and rows_or_err or {}
    return {
        ok = true,
        result = {
            count = #rows,
            items = rows,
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
    reg:define(
        "login_online_stats_missing_agents",
        "gauge",
        "Number of agents missing from the latest online count refresh"
    )
    reg:inc("login_requests_total", { status = "ok" }, self.login_ok_total)
    reg:inc("login_requests_total", { status = "fail" }, self.login_fail_total)
    reg:set("login_online_stats_missing_agents", nil, self.online_stats_missing_agents)
    return reg:export()
end

return Login
