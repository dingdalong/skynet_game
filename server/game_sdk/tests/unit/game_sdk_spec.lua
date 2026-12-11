local game_config = require("game.config")
local codec = require("game.codec")
local protobuf = require("helper.protobuf")
local Scope = require("testkit.modules")

describe("game_sdk", function()
    it("game_sdk config.path 提供 proto_root、data_root 与三层 layer_roots", function()
        local export_path = dofile("../skynet_base/etc/export_path.lua")
        local env = export_path.load("etc/config.path")
        assert.are.equal("../../proto/", env.proto_root)
        assert.are.equal("../../data/", env.data_root)
        assert.are.equal("../skynet_base/", env.base_root)
        assert.are.equal("./;../game_sdk/;../skynet_base/", env.layer_roots)
        local demo = assert(loadfile(env.data_root .. "demo.lua", "t", {}))()
        assert.are.equal("table", type(demo))
        assert.are.equal(1001, demo[1001].id)
    end)

    it("game.config 继承底座校验器、默认使用 skynet_game 库并支持 cluster.auth=none", function()
        local db = game_config.mongo_database()
        assert.are.equal("skynet_game", db.name)
        assert.are.equal(27017, db.port)
        assert.are.equal("database.game", db.service)

        local built = game_config.build({
            worker_thread = 2,
            runtime = { control_dir = "/tmp" },
            protocol = { schema_dir = "../../proto" },
            cluster = { auth = "none", bind_host = "127.0.0.1", port = 19001 },
        }, {})
        assert.are.equal("none", built.cluster.auth)
        assert.are.equal("../../proto", built.protocol.schema_dir)

        assert.error_matches(function()
            game_config.build({
                worker_thread = 2,
                runtime = { control_dir = "/tmp" },
                protocol = { schema_dir = "" },
            }, {})
        end, "protocol.schema_dir")
    end)

    it("game.codec 完成 Envelope 与 Ping/Echo 消息编解码并拒绝非法消息名", function()
        assert.is_true(protobuf.load("../../proto"))
        local req_bytes = codec.encode_envelope({
            seq = 7,
            cmd = "PingReq",
            payload = codec.encode_message("PingReq", { client_time = 123456 }),
        })
        local envelope = codec.decode_envelope(req_bytes)
        assert.are.equal(7, envelope.seq)
        assert.are.equal("PingReq", envelope.cmd)
        local req = codec.decode_message("PingReq", envelope.payload)
        assert.are.equal(123456, req.client_time)

        local res_bytes = codec.encode_response(7, "PingRes", { client_time = 123456, server_time = 123499 })
        local res_env = codec.decode_envelope(res_bytes)
        assert.are.equal(0, res_env.code)
        assert.are.equal("PingRes", res_env.cmd)
        local res = codec.decode_message("PingRes", res_env.payload)
        assert.are.equal(123499, res.server_time)

        local err_bytes = codec.encode_error(8, "EchoReq", 400, "bad request")
        local err_env = codec.decode_envelope(err_bytes)
        assert.are.equal(400, err_env.code)
        assert.are.equal("bad request", err_env.error)

        assert.error_matches(function() codec.encode_message("bad_name", {}) end, "无效的游戏协议消息名")
    end)

    it("database.game 继承 database.base 并声明 players 初始集合", function()
        local scope = Scope.new({
            ["skynet.db.mongo"] = {},
            bson = {},
            log = {},
            ["database.base"] = false,
            ["database.game"] = false,
        })
        finally(function() scope:restore() end)

        local GameDB = require("database.game")
        assert.are.equal("players", GameDB.initial_collection)
        assert.is_true(GameDB.commands.find_one)
        assert.is_true(GameDB.commands.replace_one)
    end)
end)
