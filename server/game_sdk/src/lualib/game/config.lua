local Loader = require("config.loader")

local VALID_ENVS = {
    dev = true,
    staging = true,
    prod = true,
}

local VALID_AUTH_MODES = {
    dev = true,
    hmac = true,
}

---@class game.NodeConfig
---@field name string

---@class game.ProtocolConfig
---@field schema_dir string

---@class game.DataConfig
---@field dir string

---@class game.TopologyConfig
---@field game_nodes string[]
---@field agents_per_game integer

---@class game.ServerMetaConfig
---@field area_id integer?
---@field server_id integer?
---@field open_time integer

---@class game.CalendarConfig
---@field tz_offset_sec integer
---@field reset_offset_sec integer

---@class game.AuthConfig
---@field mode "dev"|"hmac"
---@field secret string?
---@field token_ttl_sec integer?
---@field verifier (string|function)?
---@field required boolean?

---@class game.GmConfig
---@field client_enabled boolean

---@class game.AdminConfig
---@field enabled boolean
---@field host string
---@field port integer?
---@field secret string?
---@field max_body_bytes integer
---@field read_timeout_sec number
---@field metrics_cache_sec number
---@field metrics_timeout_ticks integer
---@field signature_window_sec integer

---@class game.HttpClientConfig
---@field max_concurrency integer
---@field default_timeout_sec number
---@field egress_proxy_url string?
---@field allow_unsafe_direct boolean?

local GameConfig = {}

---@param target any
---@param mt table
local function attach_metatable(target, mt)
    setmetatable(target, mt)
end

attach_metatable(GameConfig, { __index = Loader })

---@param target table
---@param source table
local function merge(target, source)
    for key, value in pairs(source) do
        if type(value) == "table" and type(target[key]) == "table" then
            merge(target[key], value)
        else
            target[key] = table.deep_copy(value)
        end
    end
end

---@param value any
---@param field string
---@return number
local function non_negative_finite_number(value, field)
    if type(value) ~= "number" or value ~= value or value < 0 or value == math.huge then
        error(string.format("服务器配置 %s 必须是有限非负数", field))
    end
    return value
end

---判断主机名是否为内网或回环字面 IP（拒绝 `localhost` 等需经 DNS 解析的域名，规避 SB-005）。
---@param host string
---@return boolean
function GameConfig.is_private_or_loopback_ip(host)
    if type(host) ~= "string" then
        return false
    end
    if host == "::1" or host == "[::1]" then
        return true
    end
    local a, b, c, d = host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not a then
        return false
    end
    -- 严禁前导 0（如 010.0.0.1），避免字符串校验按十进制放行而底层套接字按八进制解析为公网地址。
    if
        (#a > 1 and a:sub(1, 1) == "0")
        or (#b > 1 and b:sub(1, 1) == "0")
        or (#c > 1 and c:sub(1, 1) == "0")
        or (#d > 1 and d:sub(1, 1) == "0")
    then
        return false
    end
    local n1, n2, n3, n4 = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
    if not (n1 and n2 and n3 and n4) or n1 > 255 or n2 > 255 or n3 > 255 or n4 > 255 then
        return false
    end
    if n1 == 127 or n1 == 10 then
        return true
    end
    if n1 == 172 and n2 >= 16 and n2 <= 31 then
        return true
    end
    if n1 == 192 and n2 == 168 then
        return true
    end
    return false
end

---严格解析 HTTP/HTTPS URL（拒绝控制字符、空白、userinfo `@`、非法端口与畸形 IPv6 括号）。
---配置校验与 `.http_client` 路由共用同一解析入口，防止 `http://127.0.0.1:80@evil.com` 等 SSRF/CRLF 绕过。
---@param url any
---@return "http"|"https"? scheme
---@return string? host_port
---@return string? host_only
---@return string? path
function GameConfig.parse_http_url(url)
    if type(url) ~= "string" or url == "" then
        return nil
    end
    if url:find("[%z\1-\31\127 \t]") then
        return nil
    end
    local raw_scheme, rest = url:match("^([hH][tT][tT][pP][sS]?)://(.+)$")
    if not raw_scheme or not rest then
        return nil
    end
    local scheme = raw_scheme:lower()
    if scheme ~= "http" and scheme ~= "https" then
        return nil
    end

    local authority, suffix = rest:match("^([^/?#]+)(.*)$")
    if not authority or authority == "" then
        return nil
    end
    -- 拒绝 userinfo（user:pass@host），防止内网 IP 校验被 @ 绕过。
    if authority:find("@", 1, true) then
        return nil
    end

    local host_only, port_str
    if authority:sub(1, 1) == "[" then
        local ipv6_host, tail = authority:match("^%[([^%]]+)%](.*)$")
        if not ipv6_host or ipv6_host == "" then
            return nil
        end
        if tail ~= "" then
            port_str = tail:match("^:(%d+)$")
            if not port_str then
                return nil
            end
        end
        host_only = ipv6_host
    else
        if authority:find("[%[%]]") then
            return nil
        end
        local colon_pos = authority:find(":", 1, true)
        if colon_pos then
            host_only = authority:sub(1, colon_pos - 1)
            port_str = authority:sub(colon_pos + 1)
            if host_only == "" or not port_str:match("^%d+$") then
                return nil
            end
        else
            host_only = authority
        end
    end

    if port_str ~= nil then
        local port_num = math.tointeger(port_str)
        if not port_num or port_num < 1 or port_num > 65535 then
            return nil
        end
    end

    local hash_pos = suffix:find("#", 1, true)
    if hash_pos then
        suffix = suffix:sub(1, hash_pos - 1)
    end
    local path
    if suffix == "" then
        path = "/"
    elseif suffix:sub(1, 1) == "?" then
        path = "/" .. suffix
    else
        path = suffix
    end
    return scheme, authority, host_only, path
end

---判断出口代理 URL 是否为合法的内网/回环字面 IP HTTP 地址（与 `.http_client` 启动校验共用同一规则）。
---@param url any
---@return boolean
function GameConfig.is_safe_egress_proxy_url(url)
    local scheme, _, host_only = GameConfig.parse_http_url(url)
    if scheme ~= "http" or not host_only then
        return false
    end
    return GameConfig.is_private_or_loopback_ip(host_only)
end

---解析数字版本号为非负整数段数组（配置校验与登录服务共用同一规则）。
---支持可选小写 `v` 前缀；默认严格要求纯数字点分段（禁止空段、首尾点与非数字字符）；
---仅当 `opts.allow_suffix == true` 时允许剥离 `-prerelease` / `+build` 后缀。
---@param raw any
---@param opts { allow_suffix: boolean? }?
---@return integer[]?
function GameConfig.parse_version(raw, opts)
    if type(raw) ~= "string" or raw == "" then
        return nil
    end
    local body = raw
    if body:sub(1, 1) == "v" then
        body = body:sub(2)
    end
    if body == "" then
        return nil
    end

    local core = body
    if opts and opts.allow_suffix == true then
        local sep_pos = body:find("[-+]")
        if sep_pos ~= nil then
            if sep_pos == #body then
                return nil
            end
            core = body:sub(1, sep_pos - 1)
        end
    end
    if core == "" or core:sub(1, 1) == "." or core:sub(-1) == "." then
        return nil
    end

    local parts = {}
    local pos = 1
    local len = #core
    while pos <= len do
        local dot_pos = core:find(".", pos, true)
        local seg = dot_pos and core:sub(pos, dot_pos - 1) or core:sub(pos)
        if seg == "" or not seg:match("^%d+$") then
            return nil
        end
        local num = math.tointeger(seg)
        if num == nil or num < 0 then
            return nil
        end
        parts[#parts + 1] = num
        if not dot_pos then
            break
        end
        pos = dot_pos + 1
    end
    if #parts == 0 then
        return nil
    end
    return parts
end

---判断客户端版本是否满足服务端最低版本要求（空 `min_version` 表示不限制；任一非法版本按 fail-closed 拒绝）。
---@param client_version any
---@param min_version any
---@return boolean
function GameConfig.version_at_least(client_version, min_version)
    if min_version == nil or min_version == "" then
        return true
    end
    local required = GameConfig.parse_version(min_version)
    if not required then
        return false
    end
    local actual = GameConfig.parse_version(client_version, { allow_suffix = true })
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

---解析严格十进制正整数环境变量（禁止小数、前导零与科学计数法；非法值原样返回交由校验报错）。
---@param name string
---@return integer|string|nil
local function env_canonical_positive_integer(name)
    local raw = Loader.env(name)
    if raw == nil then
        return nil
    end
    if not raw:match("^[1-9]%d*$") then
        return raw
    end
    local parsed = math.tointeger(raw)
    if parsed == nil or parsed < 1 then
        return raw
    end
    return parsed
end

---解析布尔环境变量（支持 `true`/`1`/`false`/`0`，大小写不敏感；非法值原样返回交由校验报错）。
---@param name string
---@return boolean|string|nil
function GameConfig.env_boolean(name)
    local raw = Loader.env(name)
    if raw == nil then
        return nil
    end
    local lower = raw:lower()
    if lower == "true" or lower == "1" then
        return true
    end
    if lower == "false" or lower == "0" then
        return false
    end
    return raw
end

---读取游戏服通用默认配置（在底座默认段之上补充游戏领域公共段）。
---@return table
function GameConfig.defaults()
    local skynet = require("skynet")
    local defaults = Loader.defaults()
    local proto_root = assert(skynet.getenv("proto_root"), "缺少游戏配置 proto_root")
    local data_root = assert(skynet.getenv("data_root"), "缺少游戏配置 data_root")

    defaults.runtime.env = "prod"
    defaults.node = {
        name = "node",
    }
    defaults.protocol = {
        schema_dir = proto_root:gsub("/+$", ""),
    }
    defaults.data = {
        dir = data_root:gsub("/+$", ""),
    }
    defaults.topology = {
        game_nodes = { "game" },
        agents_per_game = 2,
    }
    defaults.server = {
        area_id = nil,
        server_id = nil,
        open_time = 0,
    }
    defaults.calendar = {
        tz_offset_sec = 8 * 3600,
        reset_offset_sec = 0,
    }
    defaults.auth = {
        mode = "hmac",
        secret = nil,
        token_ttl_sec = 300,
        verifier = nil,
        required = true,
    }
    defaults.gm = {
        client_enabled = false,
    }
    defaults.admin = {
        enabled = true,
        host = "127.0.0.1",
        port = nil,
        secret = nil,
        max_body_bytes = 1048576,
        read_timeout_sec = 5,
        metrics_cache_sec = 1,
        metrics_timeout_ticks = 500,
        signature_window_sec = 60,
    }
    defaults.http_client = {
        max_concurrency = 32,
        default_timeout_sec = 5,
        egress_proxy_url = nil,
        allow_unsafe_direct = false,
    }
    return defaults
end

---读取游戏领域公共环境变量覆盖。
---@return table
function GameConfig.game_env()
    local env = {}

    local game_env = Loader.env("GAME_ENV")
    if game_env ~= nil then
        env.runtime = { env = game_env }
    end

    local node_name = Loader.env("NODE_NAME")
    if node_name ~= nil then
        env.node = { name = node_name }
    end

    local area_id = env_canonical_positive_integer("AREA_ID")
    local server_id = env_canonical_positive_integer("SERVER_ID")
    if area_id ~= nil or server_id ~= nil then
        env.server = {
            area_id = area_id,
            server_id = server_id,
        }
    end

    local data_dir = Loader.env("DATA_DIR")
    if data_dir ~= nil then
        env.data = { dir = data_dir }
    end

    local auth_mode = Loader.env("AUTH_MODE")
    local auth_secret = Loader.secret_file("AUTH_SECRET_FILE", { field = "auth.secret" })
    if auth_mode ~= nil or auth_secret ~= nil then
        env.auth = {
            mode = auth_mode,
            secret = auth_secret,
        }
    end

    local gm_client_enabled = GameConfig.env_boolean("GM_CLIENT_ENABLED")
    if gm_client_enabled ~= nil then
        env.gm = { client_enabled = gm_client_enabled }
    end

    local admin_enabled = GameConfig.env_boolean("ADMIN_ENABLED")
    local admin_host = Loader.env("ADMIN_HOST")
    local admin_port = Loader.env_number("ADMIN_PORT")
    local admin_secret = Loader.secret_file("ADMIN_SECRET_FILE", { field = "admin.secret" })
    if admin_enabled ~= nil or admin_host ~= nil or admin_port ~= nil or admin_secret ~= nil then
        env.admin = {
            enabled = admin_enabled,
            host = admin_host,
            port = admin_port,
            secret = admin_secret,
        }
    end

    local hc_proxy = Loader.env("HTTP_CLIENT_EGRESS_PROXY_URL")
    local hc_max_conc = Loader.env_number("HTTP_CLIENT_MAX_CONCURRENCY")
    local hc_timeout = Loader.env_number("HTTP_CLIENT_TIMEOUT_SEC")
    if hc_proxy ~= nil or hc_max_conc ~= nil or hc_timeout ~= nil then
        env.http_client = {
            egress_proxy_url = hc_proxy,
            max_concurrency = hc_max_conc,
            default_timeout_sec = hc_timeout,
        }
    end

    return env
end

---构造游戏服默认 MongoDB 连接配置。
---@param service_name string?
---@param port integer?
---@return server.DatabaseConfig
function GameConfig.mongo_database(service_name, port)
    return Loader.mongo_database("skynet_game", service_name or "database.game", port)
end

---构造游戏服默认 Redis 连接配置（默认带 `skynet_game:` 键前缀）。
---@param opts table?
---@return server.RedisConfig
function GameConfig.redis(opts)
    local merged = {
        key_prefix = "skynet_game:",
    }
    if type(opts) == "table" then
        for key, value in pairs(opts) do
            merged[key] = value
        end
    end
    return Loader.redis(merged)
end

---@param topology table
local function validate_topology(topology)
    local game_nodes = Loader.table_field(topology.game_nodes, "topology.game_nodes")
    local count = #game_nodes
    assert(count >= 1, "服务器配置 topology.game_nodes 必须是非空数组")
    local seen = {}
    local total_keys = 0
    for key in pairs(game_nodes) do
        total_keys = total_keys + 1
        assert(
            type(key) == "number" and math.type(key) == "integer" and key >= 1 and key <= count,
            "服务器配置 topology.game_nodes 必须是连续数组"
        )
    end
    assert(total_keys == count, "服务器配置 topology.game_nodes 必须是连续数组")
    for index = 1, count do
        local name = Loader.string_field(game_nodes[index], "topology.game_nodes[" .. index .. "]")
        assert(not seen[name], "服务器配置 topology.game_nodes 存在重复节点名: " .. name)
        seen[name] = true
    end
    Loader.integer_field(topology.agents_per_game, "topology.agents_per_game", 1)
end

---@param auth table
---@param env_name string
local function validate_auth(auth, env_name)
    assert(VALID_AUTH_MODES[auth.mode], "服务器配置 auth.mode 必须是 dev 或 hmac")
    if auth.required ~= nil then
        Loader.boolean_field(auth.required, "auth.required")
    end
    if auth.token_ttl_sec ~= nil then
        Loader.integer_field(auth.token_ttl_sec, "auth.token_ttl_sec", 1)
    end
    if auth.verifier ~= nil then
        local vtype = type(auth.verifier)
        assert(
            vtype == "function" or (vtype == "string" and auth.verifier ~= ""),
            "服务器配置 auth.verifier 必须是函数或非空模块名"
        )
    end
    if env_name == "prod" and auth.mode == "dev" then
        error("生产环境禁止使用 auth.mode=dev")
    end
    if auth.secret ~= nil then
        Loader.string_field(auth.secret, "auth.secret")
    elseif auth.required ~= false and auth.mode == "hmac" and auth.verifier == nil then
        error("服务器配置 auth.secret 必须是非空字符串")
    end
end

---@param admin table
local function validate_admin(admin)
    if admin.enabled == nil then
        admin.enabled = true
    else
        Loader.boolean_field(admin.enabled, "admin.enabled")
    end
    if admin.host == nil then
        admin.host = "127.0.0.1"
    else
        Loader.string_field(admin.host, "admin.host")
    end
    if admin.enabled then
        Loader.integer_field(admin.port, "admin.port", 1, 65535)
    elseif admin.port ~= nil then
        Loader.integer_field(admin.port, "admin.port", 0, 65535)
    end
    if admin.secret ~= nil then
        Loader.string_field(admin.secret, "admin.secret")
    end
    if admin.max_body_bytes ~= nil then
        Loader.integer_field(admin.max_body_bytes, "admin.max_body_bytes", 0)
    end
    if admin.read_timeout_sec ~= nil then
        non_negative_finite_number(admin.read_timeout_sec, "admin.read_timeout_sec")
    end
    if admin.metrics_cache_sec ~= nil then
        non_negative_finite_number(admin.metrics_cache_sec, "admin.metrics_cache_sec")
    end
    if admin.metrics_timeout_ticks ~= nil then
        Loader.integer_field(admin.metrics_timeout_ticks, "admin.metrics_timeout_ticks", 1)
    end
    if admin.signature_window_sec ~= nil then
        Loader.integer_field(admin.signature_window_sec, "admin.signature_window_sec", 1)
    end
end

---@param hc table
---@param env_name string
local function validate_http_client(hc, env_name)
    if hc.max_concurrency ~= nil then
        Loader.integer_field(hc.max_concurrency, "http_client.max_concurrency", 1)
    end
    if hc.default_timeout_sec ~= nil then
        local v = non_negative_finite_number(hc.default_timeout_sec, "http_client.default_timeout_sec")
        assert(v > 0, "服务器配置 http_client.default_timeout_sec 必须大于 0")
    end
    if hc.egress_proxy_url ~= nil then
        local url = Loader.string_field(hc.egress_proxy_url, "http_client.egress_proxy_url")
        assert(
            GameConfig.is_safe_egress_proxy_url(url),
            "服务器配置 http_client.egress_proxy_url 必须是内网/回环 IP HTTP 地址（禁止域名如 localhost，示例 http://127.0.0.1:18080）"
        )
    end
    if hc.allow_unsafe_direct ~= nil then
        Loader.boolean_field(hc.allow_unsafe_direct, "http_client.allow_unsafe_direct")
        if env_name == "prod" and hc.allow_unsafe_direct == true then
            error("生产环境禁止开启 http_client.allow_unsafe_direct")
        end
    end
end

---@param value any
---@param field string
---@return integer
local function strict_positive_integer_field(value, field)
    if type(value) ~= "number" or math.type(value) ~= "integer" or value < 1 then
        error(string.format("服务器配置 %s 必须是大于等于 1 的十进制正整数（禁止小数或前导零）", field))
    end
    return value
end

---@param server table
---@return integer area_id
---@return integer server_id
local function validate_server(server)
    local area_id = strict_positive_integer_field(server.area_id, "server.area_id")
    local server_id = strict_positive_integer_field(server.server_id, "server.server_id")
    if server.open_time ~= nil then
        Loader.integer_field(server.open_time, "server.open_time", 0)
    end
    return area_id, server_id
end

---游戏领域级配置归一化（先于底座 validate_base 执行）：强校验大区/服 ID，并统一推导库名与 Redis 前缀。
---@param config table
function GameConfig.normalize_game(config)
    local area_id = validate_server(Loader.table_field(config.server, "server"))
    if type(config.database) == "table" then
        config.database.name = "skynet_game_" .. area_id
    end
    if type(config.redis) == "table" then
        config.redis.key_prefix = "skynet_game_" .. area_id .. ":"
    end
end

---游戏领域级配置校验。
---@param config table
function GameConfig.validate_game(config)
    local runtime = Loader.table_field(config.runtime, "runtime")
    if runtime.env == nil then
        runtime.env = "prod"
    else
        local env_name = Loader.string_field(runtime.env, "runtime.env")
        assert(VALID_ENVS[env_name], "服务器配置 runtime.env 必须是 dev、staging 或 prod")
    end
    local env_name = runtime.env

    if config.node ~= nil then
        local node = Loader.table_field(config.node, "node")
        Loader.string_field(node.name, "node.name")
    end
    if config.protocol ~= nil then
        local protocol = Loader.table_field(config.protocol, "protocol")
        Loader.string_field(protocol.schema_dir, "protocol.schema_dir")
    end
    if config.data ~= nil then
        local data = Loader.table_field(config.data, "data")
        data.dir = Loader.string_field(data.dir, "data.dir"):gsub("/+$", "")
        assert(data.dir ~= "", "服务器配置 data.dir 路径无效")
    end
    if config.topology ~= nil then
        validate_topology(Loader.table_field(config.topology, "topology"))
    end
    validate_server(Loader.table_field(config.server, "server"))
    if config.calendar ~= nil then
        local calendar = Loader.table_field(config.calendar, "calendar")
        Loader.integer_field(calendar.tz_offset_sec, "calendar.tz_offset_sec", -43200, 50400)
        Loader.integer_field(calendar.reset_offset_sec, "calendar.reset_offset_sec", 0, 86399)
    end
    if config.gm ~= nil then
        local gm = Loader.table_field(config.gm, "gm")
        if gm.client_enabled == nil then
            gm.client_enabled = false
        else
            Loader.boolean_field(gm.client_enabled, "gm.client_enabled")
        end
        if env_name == "prod" and gm.client_enabled then
            error("生产环境禁止开启 gm.client_enabled")
        end
    end
    if config.auth ~= nil then
        validate_auth(Loader.table_field(config.auth, "auth"), env_name)
    end
    if config.admin ~= nil then
        validate_admin(Loader.table_field(config.admin, "admin"))
    end
    if config.http_client ~= nil then
        validate_http_client(Loader.table_field(config.http_client, "http_client"), env_name)
    end
end

---@param schema table|function?
---@return table
local function wrap_schema(schema)
    return {
        env = function()
            local env = GameConfig.game_env()
            if type(schema) == "table" and schema.env then
                local extra = schema.env(GameConfig)
                if type(extra) == "table" then
                    merge(env, extra)
                end
            end
            return env
        end,
        normalize = function(config)
            GameConfig.normalize_game(config)
            if type(schema) == "table" and schema.normalize then
                schema.normalize(config, GameConfig)
            end
        end,
        validate = function(config)
            GameConfig.validate_game(config)
            if type(schema) == "function" then
                schema(config, GameConfig)
            elseif type(schema) == "table" and schema.validate then
                schema.validate(config, GameConfig)
            end
        end,
    }
end

---@param common table
---@param override table?
---@param schema table|function?
---@param env table?
---@return table
function GameConfig.build(common, override, schema, env)
    return Loader.build(common, override, wrap_schema(schema), env)
end

---@param schema table|function?
---@return table
function GameConfig.load(schema)
    return Loader.load(wrap_schema(schema))
end

return GameConfig
