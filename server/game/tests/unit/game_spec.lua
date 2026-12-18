local Scope = require("testkit.modules")

---@param env_map table<string, string?>
---@return table
local function make_loader_env(env_map)
    local skynet_env = {
        thread = "4",
        base_root = "../skynet_base/",
        skynet_root = "../skynet_base/3rd/skynet/",
        layer_roots = "./;../game_sdk/;../skynet_base/",
        proto_root = "../../proto/",
        data_root = "../../data/",
    }
    return {
        skynet = {
            getenv = function(key)
                return skynet_env[key]
            end,
        },
        ["etc.cfg.common"] = false,
        ["etc.cfg.schema"] = false,
        ["etc.cfg"] = false,
        ["game.config"] = false,
        ["config.loader"] = false,
        _env_map = env_map,
    }
end

describe("game config and main", function()
    it("加载默认配置并校验 auth.secret、node.name 与 game 参数", function()
        local scope = Scope.new(make_loader_env({}))
        finally(function()
            scope:restore()
        end)

        local game_config = require("game.config")
        local common = require("etc.cfg.common")
        local schema = require("etc.cfg.schema")

        assert.are.equal("game", common.node.name)
        assert.are.equal(19002, common.cluster.port)
        assert.are.equal("127.0.0.1:19001", common.cluster.peers.gate)
        assert.are.equal("127.0.0.1", common.admin.host)
        assert.are.equal(19202, common.admin.port)
        assert.are.equal(2, common.topology.agents_per_game)
        assert.is_true(common.auth.required)
        assert.are.equal(300, common.game.session_timeout_sec)
        assert.are.equal(128, common.game.replay_ring_size)
        assert.are.equal(262144, common.game.replay_ring_max_bytes)
        assert.are.equal("redis.base", common.redis.service)
        assert.are.equal("skynet_game:", common.redis.key_prefix)

        -- 缺少 server.area_id / server.server_id 时 fail-fast
        assert.error_matches(function()
            game_config.build(common, { auth = { secret = "test-secret" } }, schema, nil)
        end, "server.area_id")

        -- hmac 模式缺少 auth.secret 时 fail-fast
        assert.error_matches(function()
            game_config.build(common, { server = { area_id = 10, server_id = 2 } }, schema, nil)
        end, "auth.secret")

        -- 提供 server ID 与 auth.secret 后校验通过，并自动推导库名与 Redis 前缀
        local cfg = game_config.build(common, {
            server = { area_id = 10, server_id = 2 },
            auth = { secret = "test-secret" },
        }, schema, nil)
        assert.are.equal("game", cfg.node.name)
        assert.are.equal(10, cfg.server.area_id)
        assert.are.equal(2, cfg.server.server_id)
        assert.are.equal("skynet_game_10", cfg.database.name)
        assert.are.equal("skynet_game_10:", cfg.redis.key_prefix)
        assert.are.equal("127.0.0.1", cfg.admin.host)
        assert.are.equal(19202, cfg.admin.port)
        assert.are.equal(2, cfg.topology.agents_per_game)
        assert.are.equal(120, cfg.game.save_jitter_sec)

        -- node.name 不在 topology.game_nodes 中时 fail-fast
        assert.has_error(function()
            game_config.build(common, {
                server = { area_id = 10, server_id = 2 },
                node = { name = "game-orphan" },
                auth = { secret = "test-secret" },
            }, schema, nil)
        end)

        -- 生产环境禁止 dev auth 与客户端 GM
        assert.has_error(function()
            game_config.build(common, {
                runtime = { env = "prod" },
                server = { area_id = 10, server_id = 2 },
                auth = { mode = "dev" },
            }, schema, nil)
        end)
        assert.has_error(function()
            game_config.build(common, {
                runtime = { env = "prod" },
                server = { area_id = 10, server_id = 2 },
                auth = { secret = "prod-secret" },
                gm = { client_enabled = true },
            }, schema, nil)
        end)

        -- 合法 min_client_version（含单段、多段、v 前缀）通过校验
        for _, valid_ver in ipairs({ "1", "1.2", "1.2.0", "v1.2.0" }) do
            local ver_cfg = game_config.build(common, {
                server = { area_id = 10, server_id = 2 },
                auth = { secret = "test-secret" },
                game = { min_client_version = valid_ver },
            }, schema, nil)
            assert.are.equal(valid_ver, ver_cfg.game.min_client_version)
        end

        -- 非法 min_client_version 启动期 fail-fast（含空段、尾点、后缀与非数字串）
        for _, bad_ver in ipairs({ "release-2.0", "1..2", "1.2.", ".1.2", "..1", "1.2.0-rc1", "v" }) do
            assert.error_matches(function()
                game_config.build(common, {
                    server = { area_id = 10, server_id = 2 },
                    auth = { secret = "test-secret" },
                    game = { min_client_version = bad_ver },
                }, schema, nil)
            end, "min_client_version")
        end

        -- 单 game 节点无需在 cluster.peers 中配置自身地址
        local single_cfg = game_config.build(common, {
            server = { area_id = 10, server_id = 2 },
            auth = { secret = "test-secret" },
            topology = { game_nodes = { "game" }, agents_per_game = 2 },
            cluster = { peers = { gate = "127.0.0.1:19001" } },
        }, schema, nil)
        assert.is_nil(single_cfg.cluster.peers.game)

        -- 多 game 节点互配对端地址通过校验；缺少其他逻辑节点地址时启动报错并指出节点名
        local multi_ok = game_config.build(common, {
            server = { area_id = 10, server_id = 2 },
            auth = { secret = "test-secret" },
            topology = { game_nodes = { "game", "game2" }, agents_per_game = 2 },
            cluster = { peers = { gate = "127.0.0.1:19001", game2 = "127.0.0.1:19003" } },
        }, schema, nil)
        assert.are.equal("127.0.0.1:19003", multi_ok.cluster.peers.game2)

        assert.error_matches(function()
            game_config.build(common, {
                server = { area_id = 10, server_id = 2 },
                auth = { secret = "test-secret" },
                topology = { game_nodes = { "game", "game2" }, agents_per_game = 2 },
            }, schema, nil)
        end, "game2")

        -- Redis 为 game 节点启动期必需依赖：缺失配置必须 fail-fast
        local no_redis_common = table.deep_copy(common)
        no_redis_common.redis = nil
        assert.error_matches(function()
            game_config.build(no_redis_common, {
                server = { area_id = 10, server_id = 2 },
                auth = { secret = "test-secret" },
            }, schema, nil)
        end, "redis")
    end)

    it("Schema.env 支持游戏节点专属环境变量覆盖", function()
        local scope = Scope.new(make_loader_env({}))
        finally(function()
            scope:restore()
        end)

        local schema = require("etc.cfg.schema")
        local vars = {
            CLUSTER_BIND_HOST = "0.0.0.0",
            GAME_CLUSTER_PORT = "29002",
            GATE_ADDR = "10.0.0.2:29001",
            GAME_ADMIN_HOST = "0.0.0.0",
            GAME_ADMIN_PORT = "29202",
            GAME_SESSION_TIMEOUT_SEC = "15",
            GAME_SAVE_INTERVAL_SEC = "120",
            GAME_MAX_ONLINE = "5000",
            GAME_MIN_CLIENT_VERSION = "1.2.0",
        }
        local fake_loader = {
            mongo_database_env = function()
                return { host = "127.0.0.1", port = 27017, password = "pw" }
            end,
            redis_env = function()
                return { host = "10.0.0.9", port = 6380 }
            end,
            env = function(k)
                return vars[k]
            end,
            env_number = function(k)
                local raw = vars[k]
                return raw and (tonumber(raw) or raw) or nil
            end,
            cluster_peer = function(addr_k)
                return vars[addr_k]
            end,
        }

        local env = schema.env(fake_loader)
        assert.are.equal("0.0.0.0", env.cluster.bind_host)
        assert.are.equal(29002, env.cluster.port)
        assert.are.equal("10.0.0.2:29001", env.cluster.peers.gate)
        assert.are.equal("0.0.0.0", env.admin.host)
        assert.are.equal(29202, env.admin.port)
        assert.are.equal(15, env.game.session_timeout_sec)
        assert.are.equal(120, env.game.save_interval_sec)
        assert.are.equal(5000, env.game.max_online)
        assert.are.equal("1.2.0", env.game.min_client_version)
        assert.are.same({ host = "10.0.0.9", port = 6380 }, env.redis)
    end)

    it("main.lua 按严格逆序优雅停机顺序启动全节点服务", function()
        local calls = {}
        local start_cb
        local scope = Scope.new({
            node = {
                init = function(fn)
                    start_cb = fn
                end,
            },
            ["helper.protobuf"] = {
                load = function(dir)
                    calls[#calls + 1] = { "protobuf.load", dir }
                end,
            },
            ["game.datatable"] = {
                load_dir = function(dir)
                    calls[#calls + 1] = { "datatable.load_dir", dir }
                end,
            },
            ["game.clock"] = {
                init = function()
                    calls[#calls + 1] = { "clock.init" }
                end,
            },
            ["game.server_meta"] = {
                init = function()
                    calls[#calls + 1] = { "server_meta.init" }
                end,
            },
            ["game.alert"] = {
                install = function()
                    calls[#calls + 1] = { "alert.install" }
                end,
            },
            ["network.nodes"] = {
                open = function(port)
                    calls[#calls + 1] = { "nodes.open", port }
                end,
            },
            ["etc.cfg"] = {
                protocol = { schema_dir = "../../proto" },
                data = { dir = "../../data" },
                database = { service = "database.game" },
                redis = { service = "redis.base" },
                topology = { game_nodes = { "game" }, agents_per_game = 2 },
                cluster = { port = 19002 },
                admin = { enabled = true, port = 19202 },
            },
            main = false,
        })
        finally(function()
            scope:restore()
        end)

        assert(loadfile("src/main.lua", "t"))()
        assert.is_function(start_cb)

        local fake_node = {
            launch = function(_, name, count, params, registered)
                calls[#calls + 1] = { "launch", name, count, params, registered }
            end,
            launch_indexed = function(_, name, count, params)
                calls[#calls + 1] = { "launch_indexed", name, count, params }
            end,
        }
        start_cb(fake_node)

        assert.are.same({
            { "protobuf.load",      "../../proto" },
            { "datatable.load_dir", "../../data" },
            { "clock.init" },
            { "launch",             "alert",         1, nil,                       ".alert" },
            { "alert.install" },
            { "launch",             "database.game", 1, nil,                       ".database" },
            { "launch",             "redis.base",    1, nil,                       ".redis" },
            { "launch",             "uuid_mgr",      1, nil,                       ".uuid_mgr" },
            { "server_meta.init" },
            { "launch",             "mail",          1, nil,                       ".mail" },
            { "launch",             "http_client",   1, nil,                       ".http_client" },
            { "launch_indexed",     "agent",         2, nil },
            { "launch",             "login",         1, nil,                       ".login" },
            { "nodes.open",         19002 },
            { "launch",             "admin",         1, { gm_service = ".login" }, ".admin" },
        }, calls)

        -- 故障测试：Redis 启动期不可用时（.redis 抛错），节点直接 fail-fast 中止后续 agent/login 拉起
        local failing_node = {
            launch = function(_, name)
                if name == "redis.base" then
                    error("redis connect refused")
                end
            end,
            launch_indexed = function()
                error("should not launch agents when redis failed")
            end,
        }
        assert.error_matches(function()
            start_cb(failing_node)
        end, "redis connect refused")
    end)

    it("deploy/config 下每份分层配置都能经 game 真实加载器校验，且 prod 误开 GM/dev 鉴权会被阻断", function()
        local p = assert(io.popen('ls -1 ../deploy/config/*.lua', "r"))
        local files = {}
        for line in p:lines() do
            if line ~= "" then
                files[#files + 1] = line
            end
        end
        p:close()
        table.sort(files)
        assert.is_true(#files >= 2)

        local secret_path = os.tmpname()
        local f = assert(io.open(secret_path, "wb"))
        f:write("test-prod-auth-secret\n")
        f:close()
        local orig_getenv = os.getenv
        local env_map = {}
        finally(function()
            os.getenv = orig_getenv
            os.remove(secret_path)
        end)
        os.getenv = function(key)
            return env_map[key]
        end

        for _, path in ipairs(files) do
            local name = path:match("([^/]+)$")
            env_map = {
                SKYNET_CFG_OVERRIDE = path,
                AREA_ID = "1",
                SERVER_ID = "1",
                AUTH_SECRET_FILE = secret_path,
            }
            local scope = Scope.new(make_loader_env({}))
            local game_config = require("game.config")
            local schema = require("etc.cfg.schema")
            local ok, loaded = pcall(game_config.load, schema)
            scope:restore()
            assert.is_true(ok, string.format("game 加载 %s 失败: %s", name, tostring(loaded)))
            assert.are.equal("game", loaded.node.name)
            assert.are.equal("skynet_game_1", loaded.database.name)
            assert.are.equal("skynet_game_1:", loaded.redis.key_prefix)
            if name == "dev.lua" then
                assert.are.equal("dev", loaded.runtime.env)
                assert.is_true(loaded.gm.client_enabled)
                assert.are.equal("dev", loaded.auth.mode)
            elseif name == "prod.lua" then
                assert.are.equal("prod", loaded.runtime.env)
                assert.is_false(loaded.gm.client_enabled)
                assert.are.equal("hmac", loaded.auth.mode)
                assert.is_false(loaded.http_client.allow_unsafe_direct)
            end
        end

        -- 篡改 prod.lua 打开客户端 GM 或 dev 鉴权时，真实加载校验必须拒绝
        local scope = Scope.new(make_loader_env({}))
        finally(function()
            scope:restore()
        end)
        local game_config = require("game.config")
        local common = require("etc.cfg.common")
        local schema = require("etc.cfg.schema")
        local prod_override = assert(loadfile("../deploy/config/prod.lua", "t", {}))()
        local bad_gm = table.deep_copy(prod_override)
        bad_gm.gm.client_enabled = true
        assert.error_matches(function()
            game_config.build(common, bad_gm, schema, {
                server = { area_id = 1, server_id = 1 },
                auth = { secret = "test-prod-auth-secret" },
            })
        end, "gm.client_enabled")

        local bad_auth = table.deep_copy(prod_override)
        bad_auth.auth.mode = "dev"
        assert.error_matches(function()
            game_config.build(common, bad_auth, schema, {
                server = { area_id = 1, server_id = 1 },
            })
        end, "auth.mode=dev")
    end)
end)
