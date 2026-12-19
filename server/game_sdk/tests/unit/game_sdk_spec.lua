local game_config = require("game.config")
local Scope = require("testkit.modules")

describe("game_sdk", function()
    it("game_sdk config.path 提供 proto_root、data_root 与三层 layer_roots", function()
        local export_path = dofile("../skynet_base/etc/export_path.lua")
        local env = export_path.load("etc/config.path")
        assert.are.equal("../../proto/", env.proto_root)
        assert.are.equal("../../data/", env.data_root)
        assert.are.equal("../skynet_base/", env.base_root)
        assert.are.equal("../game_sdk/3rd/mongodb-orm/", env.orm_root)
        assert.are.equal("./;../game_sdk/;../skynet_base/", env.layer_roots)
        local orm = require("orm")
        assert.is_function(orm.commit_mongo)
        assert.is_function(orm.export)
        local demo = assert(loadfile(env.data_root .. "demo.lua", "t", {}))()
        assert.are.equal("table", type(demo))
        assert.are.equal(1001, demo[1001].id)
    end)

    it("game.config 提供完整游戏默认段与生产安全校验", function()
        local scope = Scope.new({
            skynet = {
                getenv = function(key)
                    local env_map = {
                        thread = "2",
                        base_root = "../skynet_base/",
                        skynet_root = "../skynet_base/3rd/skynet/",
                        layer_roots = "./;../game_sdk/;../skynet_base/",
                        proto_root = "../../proto/",
                        data_root = "../../data/",
                    }
                    return env_map[key]
                end,
            },
        })
        finally(function()
            scope:restore()
        end)

        local db = game_config.mongo_database()
        assert.are.equal("skynet_game", db.name)
        assert.are.equal(27017, db.port)
        assert.are.equal("database.game", db.service)

        local defaults = game_config.defaults()
        assert.are.equal("prod", defaults.runtime.env)
        assert.are.equal("node", defaults.node.name)
        assert.is_nil(defaults.server.area_id)
        assert.is_nil(defaults.server.server_id)
        assert.are.equal("../../proto", defaults.protocol.schema_dir)
        assert.are.equal("../../data", defaults.data.dir)
        assert.are.same({ "game" }, defaults.topology.game_nodes)
        assert.are.equal(2, defaults.topology.agents_per_game)
        assert.are.equal(8 * 3600, defaults.calendar.tz_offset_sec)
        assert.are.equal(0, defaults.calendar.reset_offset_sec)
        assert.are.equal("hmac", defaults.auth.mode)
        assert.is_false(defaults.gm.client_enabled)
        assert.are.equal("0.0.0.0", defaults.admin.host)
        assert.is_nil(defaults.admin.enabled)
        assert.are.equal(500, defaults.admin.metrics_timeout_ticks)

        -- 缺少 server.area_id 或 server.server_id（或非法值）必须 fail-fast
        assert.error_matches(function()
            game_config.build(defaults, {
                node = { name = "gate" },
                server = { server_id = 1 },
                auth = { required = false },
                admin = { port = 19201 },
            })
        end, "server.area_id")
        assert.error_matches(function()
            game_config.build(defaults, {
                node = { name = "gate" },
                server = { area_id = 1 },
                auth = { required = false },
                admin = { port = 19201 },
            })
        end, "server.server_id")
        assert.error_matches(function()
            game_config.build(defaults, {
                node = { name = "gate" },
                server = { area_id = 0, server_id = 1 },
                auth = { required = false },
                admin = { port = 19201 },
            })
        end, "server.area_id")

        -- gate 侧设置 auth.required = false 时无需 auth.secret，且无 database/redis 时跳过库名与前缀推导
        local gate_cfg = game_config.build(defaults, {
            node = { name = "gate" },
            server = { area_id = 1, server_id = 2 },
            cluster = { auth = "none", bind_host = "127.0.0.1", port = 19001 },
            auth = { required = false },
            admin = { port = 19201 },
        })
        assert.are.equal("gate", gate_cfg.node.name)
        assert.are.equal(1, gate_cfg.server.area_id)
        assert.are.equal(2, gate_cfg.server.server_id)
        assert.is_nil(gate_cfg.database)
        assert.is_nil(gate_cfg.redis)
        assert.are.equal(19201, gate_cfg.admin.port)

        -- game 侧 hmac 模式且 auth.required ~= false 时缺少 auth.secret 必须失败
        assert.error_matches(function()
            game_config.build(defaults, {
                node = { name = "game" },
                server = { area_id = 1, server_id = 1 },
                admin = { port = 19202 },
            })
        end, "auth.secret")

        -- 补齐 auth.secret 后通过校验，并按 area_id 自动推导 database.name 与 redis.key_prefix
        local game_cfg = game_config.build(defaults, {
            node = { name = "game" },
            server = { area_id = 5, server_id = 3 },
            database = game_config.mongo_database(),
            redis = game_config.redis(),
            auth = { secret = "super-secret" },
            admin = { port = 19202 },
        })
        assert.are.equal("super-secret", game_cfg.auth.secret)
        assert.are.equal("skynet_game_5", game_cfg.database.name)
        assert.are.equal("skynet_game_5:", game_cfg.redis.key_prefix)

        -- prod 环境严格禁止 auth.mode = "dev" 与 gm.client_enabled = true
        assert.error_matches(function()
            game_config.build(defaults, {
                runtime = { env = "prod" },
                server = { area_id = 1, server_id = 1 },
                auth = { mode = "dev" },
                admin = { port = 19202 },
            })
        end, "auth.mode=dev")

        assert.error_matches(function()
            game_config.build(defaults, {
                runtime = { env = "prod" },
                server = { area_id = 1, server_id = 1 },
                auth = { secret = "prod-secret" },
                gm = { client_enabled = true },
                admin = { port = 19202 },
            })
        end, "gm.client_enabled")

        -- topology 重复节点名、非法 env、缺少 admin.port 均被拒绝
        assert.error_matches(function()
            game_config.build(defaults, {
                server = { area_id = 1, server_id = 1 },
                topology = { game_nodes = { "game", "game" }, agents_per_game = 2 },
                auth = { required = false },
                admin = { port = 19201 },
            })
        end, "重复节点名")

        assert.error_matches(function()
            game_config.build(defaults, {
                runtime = { env = "qa" },
                server = { area_id = 1, server_id = 1 },
                auth = { required = false },
                admin = { port = 19201 },
            })
        end, "runtime.env")

        assert.error_matches(function()
            game_config.build(defaults, {
                server = { area_id = 1, server_id = 1 },
                auth = { required = false },
                admin = { port = nil },
            })
        end, "admin.port")

        assert.error_matches(function()
            local no_host = table.deep_copy(defaults)
            no_host.admin.host = nil
            game_config.build(no_host, {
                server = { area_id = 1, server_id = 1 },
                auth = { required = false },
                admin = { port = 19201 },
            })
        end, "admin.host")

        assert.error_matches(function()
            local no_admin = table.deep_copy(defaults)
            no_admin.admin = nil
            game_config.build(no_admin, {
                server = { area_id = 1, server_id = 1 },
                auth = { required = false },
            })
        end, "admin")

        -- game_env 读取 ID、密钥文件路径与出口代理地址并自动推导库名与前缀
        local Loader = require("config.loader")
        local orig_env = Loader.env
        local orig_secret_file = Loader.secret_file
        finally(function()
            Loader.env = orig_env
            Loader.secret_file = orig_secret_file
        end)
        local fake_env = {
            AREA_ID = "8",
            SERVER_ID = "2",
            HTTP_CLIENT_EGRESS_PROXY_URL = "http://127.0.0.1:18080/proxy",
        }
        local fake_secrets = {
            AUTH_SECRET_FILE = "env-auth-secret",
            ADMIN_SECRET_FILE = "env-admin-secret",
        }
        Loader.env = function(key)
            return fake_env[key]
        end
        Loader.secret_file = function(key)
            return fake_secrets[key]
        end
        local parsed_game_env = game_config.game_env()
        assert.are.same({ area_id = 8, server_id = 2 }, parsed_game_env.server)
        assert.are.same({ secret = "env-auth-secret" }, parsed_game_env.auth)
        assert.are.same({ secret = "env-admin-secret" }, parsed_game_env.admin)
        assert.are.same({ egress_proxy_url = "http://127.0.0.1:18080/proxy" }, parsed_game_env.http_client)
        local overridden_data = game_config.build(defaults, {
            database = game_config.mongo_database(),
            redis = game_config.redis(),
            data = { dir = "/tmp/skynet_game_data///" },
            auth = { required = false },
            admin = { port = 19202 },
        }, nil, parsed_game_env)
        assert.are.equal(8, overridden_data.server.area_id)
        assert.are.equal(2, overridden_data.server.server_id)
        assert.are.equal("skynet_game_8", overridden_data.database.name)
        assert.are.equal("skynet_game_8:", overridden_data.redis.key_prefix)
        assert.are.equal("/tmp/skynet_game_data", overridden_data.data.dir)
        assert.are.equal("http://127.0.0.1:18080/proxy", overridden_data.http_client.egress_proxy_url)

        -- 严格拒绝 AREA_ID / SERVER_ID 小数、科学计数法、前导零与 Lua 浮点，防止库名与 Compose 清库错位
        for _, bad_val in ipairs({ "1.0", "1e2", "01", "0x10", "0", "-1" }) do
            fake_env.AREA_ID = bad_val
            fake_env.SERVER_ID = "2"
            local bad_env = game_config.game_env()
            assert.error_matches(function()
                game_config.build(defaults, {
                    database = game_config.mongo_database(),
                    redis = game_config.redis(),
                    auth = { required = false },
                    admin = { port = 19202 },
                }, nil, bad_env)
            end, "server.area_id")
        end
        fake_env.AREA_ID = "8"
        for _, bad_val in ipairs({ "2.0", "02", "1e1" }) do
            fake_env.SERVER_ID = bad_val
            local bad_env = game_config.game_env()
            assert.error_matches(function()
                game_config.build(defaults, {
                    database = game_config.mongo_database(),
                    redis = game_config.redis(),
                    auth = { required = false },
                    admin = { port = 19202 },
                }, nil, bad_env)
            end, "server.server_id")
        end
        assert.error_matches(function()
            game_config.build(defaults, {
                server = { area_id = 1.0, server_id = 1 },
                database = game_config.mongo_database(),
                redis = game_config.redis(),
                auth = { required = false },
                admin = { port = 19202 },
            })
        end, "server.area_id")
        assert.error_matches(function()
            game_config.build(defaults, {
                server = { area_id = 1, server_id = 2.0 },
                database = game_config.mongo_database(),
                redis = game_config.redis(),
                auth = { required = false },
                admin = { port = 19202 },
            })
        end, "server.server_id")

        assert.error_matches(function()
            game_config.build(defaults, {
                server = { area_id = 1, server_id = 1 },
                http_client = { egress_proxy_url = "https://bad.proxy" },
                auth = { required = false },
                admin = { port = 19202 },
            })
        end, "http_client.egress_proxy_url")

        -- 配置校验与 .http_client 启动校验一致：拒绝 localhost 等需 DNS 解析的域名与带前导 0 的八进制 IP，且 prod 禁止 allow_unsafe_direct
        assert.is_false(game_config.is_private_or_loopback_ip("010.0.0.1"))
        assert.is_false(game_config.is_private_or_loopback_ip("127.0.0.01"))
        assert.is_true(game_config.is_private_or_loopback_ip("10.0.0.1"))
        assert.error_matches(function()
            game_config.build(defaults, {
                server = { area_id = 1, server_id = 1 },
                http_client = { egress_proxy_url = "http://010.0.0.1:18080/proxy" },
                auth = { required = false },
                admin = { port = 19202 },
            })
        end, "http_client.egress_proxy_url")
        assert.error_matches(function()
            game_config.build(defaults, {
                server = { area_id = 1, server_id = 1 },
                http_client = { egress_proxy_url = "http://localhost:18080/proxy" },
                auth = { required = false },
                admin = { port = 19202 },
            })
        end, "http_client.egress_proxy_url")

        -- S-04：拒绝 userinfo @ 绕过、畸形 IPv6 括号、非法端口与 CRLF 控制符
        assert.is_false(game_config.is_safe_egress_proxy_url("http://127.0.0.1:80@evil.com/proxy"))
        assert.is_false(game_config.is_safe_egress_proxy_url("http://[::1]evil.com/proxy"))
        assert.is_false(game_config.is_safe_egress_proxy_url("http://127.0.0.1:99999/proxy"))
        assert.is_false(game_config.is_safe_egress_proxy_url("http://127.0.0.1:18080/a\r\nb"))
        assert.is_true(game_config.is_safe_egress_proxy_url("http://[::1]:18080/proxy"))
        local s_scheme, s_hp, s_host, s_path = game_config.parse_http_url("http://127.0.0.1:8080?x=1#frag")
        assert.are.equal("http", s_scheme)
        assert.are.equal("127.0.0.1:8080", s_hp)
        assert.are.equal("127.0.0.1", s_host)
        assert.are.equal("/?x=1", s_path)

        assert.error_matches(function()
            game_config.build(defaults, {
                runtime = { env = "prod" },
                server = { area_id = 1, server_id = 1 },
                http_client = { allow_unsafe_direct = true },
                auth = { required = false },
                admin = { port = 19202 },
            })
        end, "allow_unsafe_direct")

        assert.error_matches(function()
            game_config.build(defaults, {
                server = { area_id = 1, server_id = 1 },
                data = { dir = "///" },
                auth = { required = false },
                admin = { port = 19202 },
            })
        end, "data.dir")
    end)

    it("database.game 预建 4 个集合与有序索引，并在 dev 环境拦截未登记集合写入", function()
        local commands_called = {}
        local fake_db = {
            runCommand = function(_, ...)
                local args = table.pack(...)
                commands_called[#commands_called + 1] = args
                return { ok = 1, n = 1, nModified = 1, value = { _id = "ok" } }
            end,
        }
        local fake_cfg = {
            runtime = { env = "dev" },
            database = {
                host = "127.0.0.1",
                port = 27017,
                name = "skynet_game",
                password = "secret",
            },
        }
        local scope = Scope.new({
            ["skynet.db.mongo"] = {
                client = function()
                    return {
                        getDB = function()
                            return fake_db
                        end,
                        disconnect = function() end,
                    }
                end,
            },
            bson = {
                null = "\0\10",
                encode = function(doc)
                    return { encoded = doc }
                end,
                encode_order = function(...)
                    return { ordered = table.pack(...) }
                end,
            },
            log = { info = function() end },
            ["etc.cfg"] = fake_cfg,
            ["database.base"] = false,
            ["database.game"] = false,
        })
        finally(function()
            scope:restore()
        end)

        local GameDB = require("database.game")
        assert.are.equal("players", GameDB.initial_collection)
        assert.is_true(GameDB.known_collections.players)
        assert.is_true(GameDB.known_collections.accounts)
        assert.is_true(GameDB.known_collections.counters)
        assert.is_true(GameDB.known_collections.pending_ops)
        assert.is_true(GameDB.known_collections.server_meta)
        assert.is_true(GameDB.known_collections.mails)
        assert.is_true(GameDB.known_collections.orders)

        local instance = GameDB:new()
        instance:init()
        assert.is_true(instance.enforce_known_collections)

        -- 7 次 create + 5 次 createIndexes（players, accounts, pending_ops, mails, orders）
        local created_collections = {}
        local indexed_collections = {}
        for _, call in ipairs(commands_called) do
            if call[1] == "create" then
                created_collections[call[2]] = true
            elseif call[1] == "createIndexes" then
                indexed_collections[call[2]] = call[4]
            end
        end
        assert.is_true(created_collections.players)
        assert.is_true(created_collections.accounts)
        assert.is_true(created_collections.counters)
        assert.is_true(created_collections.pending_ops)
        assert.is_true(created_collections.server_meta)
        assert.is_true(created_collections.mails)
        assert.is_true(created_collections.orders)

        assert.are.equal(2, #indexed_collections.players)
        assert.are.equal("player_id", indexed_collections.players[1].name)
        assert.is_true(indexed_collections.players[1].unique)
        assert.are.equal("data_name", indexed_collections.players[2].name)
        assert.is_nil(indexed_collections.players[2].unique)
        assert.are.same({ "data.name", 1, n = 2 }, indexed_collections.players[2].key.ordered)
        assert.are.equal(2, #indexed_collections.accounts)
        assert.are.equal("account_server", indexed_collections.accounts[1].name)
        assert.is_true(indexed_collections.accounts[1].unique)
        assert.are.same({ "account", 1, "server_id", 1, n = 4 }, indexed_collections.accounts[1].key.ordered)
        assert.are.equal("player_id", indexed_collections.accounts[2].name)
        assert.is_true(indexed_collections.accounts[2].unique)
        assert.are.same({ "player_id", 1, n = 2 }, indexed_collections.accounts[2].key.ordered)
        assert.are.equal(3, #indexed_collections.pending_ops)
        assert.are.equal("player_status_created", indexed_collections.pending_ops[1].name)
        assert.are.same(
            { "player_id", 1, "status", 1, "created_at", 1, "_id", 1, n = 8 },
            indexed_collections.pending_ops[1].key.ordered
        )
        assert.are.equal("status_claimed_at", indexed_collections.pending_ops[2].name)
        assert.are.same(
            { "status", 1, "claimed_at", 1, n = 4 },
            indexed_collections.pending_ops[2].key.ordered
        )
        assert.are.equal("expire_at_ttl", indexed_collections.pending_ops[3].name)
        assert.are.equal(0, indexed_collections.pending_ops[3].expireAfterSeconds)

        assert.are.equal(2, #indexed_collections.mails)
        assert.are.equal("player_created", indexed_collections.mails[1].name)
        assert.are.equal("expire_at_ttl", indexed_collections.mails[2].name)

        assert.are.equal(2, #indexed_collections.orders)
        assert.are.equal("player_created", indexed_collections.orders[1].name)
        assert.are.equal("status_claimed_at", indexed_collections.orders[2].name)

        assert.is_nil(GameDB.commands.delete_many)
        assert.is_nil(GameDB.commands.update_doc)
        assert.is_true(GameDB.commands.update_many_fields)
        assert.is_true(GameDB.commands.load_player)
        assert.is_true(GameDB.commands.save_player)
        assert.is_true(GameDB.commands.flush_player)

        local ctx = { source = 0, session = 0 }
        -- 允许写入与批量更新已登记集合
        assert.are.equal(1, instance:insert(ctx, "players", { player_id = "100001" }))
        local matched, modified = instance:update_many_fields(
            ctx,
            "pending_ops",
            { _id = { ["$in"] = { "op-1", "op-2" } }, status = "claimed" },
            { status = "done", done_at = 1700000001 }
        )
        assert.are.equal(1, matched)
        assert.are.equal(1, modified)
        local last_update_cmd = commands_called[#commands_called]
        assert.are.equal("update", last_update_cmd[1])
        assert.are.equal("pending_ops", last_update_cmd[2])
        assert.is_true(last_update_cmd[4][1].encoded.multi)
        assert.is_false(last_update_cmd[4][1].encoded.upsert)
        assert.are.same({ status = "done", done_at = 1700000001 }, last_update_cmd[4][1].encoded.u["$set"])

        -- update_many_fields 拒绝空过滤条件与空更新字段
        assert.error_matches(function()
            instance:update_many_fields(ctx, "pending_ops", {}, { status = "done" })
        end, "过滤条件")
        assert.error_matches(function()
            instance:update_many_fields(ctx, "pending_ops", { status = "claimed" }, {})
        end, "更新字段")

        local doc = assert(instance:find_and_modify(ctx, "counters", {
            query = { _id = "player_id" },
            update = { ["$inc"] = { next_id = 100 } },
            upsert = true,
            new = true,
        }))
        assert.are.equal("ok", doc._id)

        -- dev 环境禁止写入、update_many_fields 或 find_and_modify 未登记集合
        assert.error_matches(function()
            instance:insert(ctx, "unregistered_col", { a = 1 })
        end, "未登记的数据库集合")

        assert.error_matches(function()
            instance:update_many_fields(ctx, "unregistered_col", { _id = "x" }, { v = 1 })
        end, "未登记的数据库集合")

        assert.error_matches(function()
            instance:find_and_modify(ctx, "unregistered_col", {
                query = { _id = "x" },
                update = { ["$set"] = { v = 1 } },
            })
        end, "未登记的数据库集合")

        -- prod 环境关闭集合写入拦截
        fake_cfg.runtime.env = "prod"
        local prod_instance = GameDB:new()
        prod_instance:init()
        assert.is_false(prod_instance.enforce_known_collections)
        assert.are.equal(1, prod_instance:insert({}, "ad_hoc_col", { a = 1 }))
    end)

    it("game.config.parse_version 与 version_at_least 严格解析数字版本号并支持客户端后缀", function()
        assert.are.same({ 1 }, game_config.parse_version("1"))
        assert.are.same({ 1, 2, 0 }, game_config.parse_version("1.2.0"))
        assert.are.same({ 1, 2, 0 }, game_config.parse_version("v1.2.0"))

        -- 严格模式拒绝空段、首尾点、非法字符与预发布后缀
        for _, bad in ipairs({ "", "v", ".1", "1.", "1.2.", "1..2", "..1", "1.2a", "V1.2.0", "release-2.0", "1.2.0-rc1" }) do
            assert.is_nil(game_config.parse_version(bad), "应拒绝版本: " .. bad)
        end

        -- allow_suffix 模式允许合法 -/+ 后缀，仍拒绝空后缀与非法核心段
        assert.are.same({ 1, 2, 0 }, game_config.parse_version("1.2.0-rc.1", { allow_suffix = true }))
        assert.are.same({ 1, 2, 0 }, game_config.parse_version("v1.2.0+build42", { allow_suffix = true }))
        assert.is_nil(game_config.parse_version("1.2.0-", { allow_suffix = true }))
        assert.is_nil(game_config.parse_version("1..2-rc1", { allow_suffix = true }))
        assert.is_nil(game_config.parse_version("1.2.-rc1", { allow_suffix = true }))

        -- version_at_least 比较语义
        assert.is_true(game_config.version_at_least("", ""))
        assert.is_true(game_config.version_at_least("1.2", "1.2.0"))
        assert.is_true(game_config.version_at_least("1.2.0", "1.2.0"))
        assert.is_true(game_config.version_at_least("v1.2.1", "1.2.0"))
        assert.is_true(game_config.version_at_least("1.2.0-rc1", "1.2.0"))
        assert.is_false(game_config.version_at_least("1.1.9", "1.2.0"))
        assert.is_false(game_config.version_at_least("1..2", "1.2.0"))
        assert.is_false(game_config.version_at_least("1.2.", "1.2.0"))
        assert.is_false(game_config.version_at_least("..1", "1.0.0"))
        assert.is_false(game_config.version_at_least("1.2.0", "invalid-min"))
    end)

    it("game.server_meta.init 与 attach 通过 datacenter 共享进程级 node_boot_id", function()
        local server_meta = require("game.server_meta")
        local dc_store = {}
        local fake_deps = {
            rpc = {
                call = function()
                    return require("base_error").succ, nil
                end,
            },
            datacenter = {
                set = function(g, k, v)
                    dc_store[g .. ":" .. k] = v
                end,
                get = function(g, k)
                    return dc_store[g .. ":" .. k]
                end,
            },
            multicast = {
                new = function(o)
                    return {
                        channel = (o and o.channel) or 7,
                        subscribe = function() end,
                        unsubscribe = function() end,
                        publish = function() end,
                    }
                end,
            },
        }

        server_meta.reset()
        finally(function()
            server_meta.reset()
        end)

        server_meta.set_deps(fake_deps)
        -- 未就绪时所有读取接口直接报错，attach 拿不到频道也 fail-fast 抛错
        assert.error_matches(function()
            server_meta.get_open_time()
        end, "server_meta")
        assert.error_matches(function()
            server_meta.get_boot_id()
        end, "server_meta")
        assert.error_matches(function()
            server_meta.is_opened(1700000000)
        end, "server_meta")
        assert.error_matches(function()
            server_meta.open_day(1700000000)
        end, "server_meta")
        assert.error_matches(function()
            server_meta.attach()
        end, "组播通道")

        assert.error_matches(function()
            server_meta.init()
        end, "server_id")
        -- main 仅执行 init()（不调用 attach，state.channel == nil）即可正常读取全部字段
        server_meta.init({ server_id = 1 })
        assert.is_nil(server_meta._state.channel)
        assert.is_nil(server_meta.get_open_time())
        assert.is_false(server_meta.is_opened(1700000000))
        assert.are.equal(1, server_meta.open_day(1700000000))
        local boot_from_init = server_meta.get_boot_id()
        assert.is_string(boot_from_init)
        assert.are.equal(32, #boot_from_init)
        assert.are.equal(boot_from_init, dc_store["game:node_boot_id"])

        -- 模拟同节点另一服务（login / agent）清空进程内缓存后：未 attach 读取报错，attach 后读取同一 node_boot_id
        server_meta.reset()
        server_meta.set_deps(fake_deps)
        assert.error_matches(function()
            server_meta.get_boot_id()
        end, "server_meta")
        assert.is_true(server_meta.attach())
        assert.are.equal(boot_from_init, server_meta.get_boot_id())

        -- detach 后重新变为未就绪，publish_local 可再次标记就绪
        server_meta.detach()
        assert.error_matches(function()
            server_meta.get_open_time()
        end, "server_meta")
        server_meta.publish_local(1700000000)
        assert.are.equal(1700000000, server_meta.get_open_time())
    end)

    it("deploy/config 分层配置字段完全对齐，非 dev 配置必须为 prod/staging 且容量上限一致", function()
        local config_dir = "../deploy/config"
        local p = assert(io.popen('ls -1 "' .. config_dir .. '"/*.lua', "r"))
        local files = {}
        for line in p:lines() do
            if line ~= "" then
                files[#files + 1] = line
            end
        end
        p:close()
        table.sort(files)
        assert.is_true(#files >= 2, "deploy/config 至少应包含 dev.lua 与 prod.lua")

        local function collect_keys(tbl, prefix, out)
            for k, v in pairs(tbl) do
                local key_path = prefix == "" and tostring(k) or (prefix .. "." .. tostring(k))
                if type(v) == "table" then
                    out[key_path] = "table"
                    collect_keys(v, key_path, out)
                else
                    out[key_path] = "leaf"
                end
            end
        end

        local loaded = {}
        local base_name, base_keys
        for _, path in ipairs(files) do
            local name = path:match("([^/]+)$")
            local chunk = assert(loadfile(path, "t", {}), "加载分层配置失败: " .. path)
            local cfg = assert(chunk(), "分层配置必须返回 table: " .. path)
            assert.are.equal("table", type(cfg), "分层配置必须返回 table: " .. path)

            local keys = {}
            collect_keys(cfg, "", keys)
            loaded[name] = { cfg = cfg, keys = keys }

            if base_keys == nil then
                base_name = name
                base_keys = keys
            else
                for field, kind in pairs(base_keys) do
                    assert.are.equal(
                        kind,
                        keys[field],
                        string.format("分层配置 %s 缺少字段或类型与 %s 不一致: %s", name, base_name, field)
                    )
                end
                for field, kind in pairs(keys) do
                    assert.are.equal(
                        kind,
                        base_keys[field],
                        string.format("分层配置 %s 多出字段或类型与 %s 不一致: %s", name, base_name, field)
                    )
                end
            end

            if name ~= "dev.lua" then
                assert.is_true(
                    cfg.runtime and (cfg.runtime.env == "prod" or cfg.runtime.env == "staging"),
                    string.format("非 dev 配置 %s 的 runtime.env 必须是 prod 或 staging", name)
                )
            else
                assert.are.equal("dev", cfg.runtime and cfg.runtime.env)
            end

            assert.is_true(
                cfg.game.max_online <= cfg.gate.ws.max_connections,
                string.format("分层配置 %s 的 game.max_online 不能大于 gate.ws.max_connections", name)
            )
        end

        assert.is_not_nil(loaded["dev.lua"], "deploy/config 缺少 dev.lua")
        assert.is_not_nil(loaded["prod.lua"], "deploy/config 缺少 prod.lua")
    end)
end)
