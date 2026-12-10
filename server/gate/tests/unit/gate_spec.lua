local base_error = require("base_error")
local game_config = require("game.config")
local codec = require("game.codec")
local protobuf = require("helper.protobuf")
local schema = require("etc.cfg.schema")
local Scope = require("testkit.modules")

describe("gate node", function()
    it("校验 gate.ws 配置并支持环境变量覆盖", function()
        local common = {
            worker_thread = 4,
            runtime = { control_dir = "/tmp" },
            protocol = { schema_dir = "../../proto" },
            cluster = { auth = "none", bind_host = "127.0.0.1", port = 19001, peers = { game = "127.0.0.1:19002" } },
            gate = { ws = { host = "127.0.0.1", port = 19100, path = "/ws" } },
        }
        local built = game_config.build(common, nil, schema, {
            gate = { ws = { port = 19200, path = "/game" } },
            cluster = { peers = { game = "10.0.0.2:19002" } },
        })
        assert.are.equal(19200, built.gate.ws.port)
        assert.are.equal("/game", built.gate.ws.path)
        assert.are.equal("10.0.0.2:19002", built.cluster.peers.game)

        assert.error_matches(function()
            game_config.build(common, { gate = { ws = { path = "ws" } } }, schema)
        end, "gate.ws.path")
    end)

    it("正确转发 Envelope 到 game 节点，并在 RPC 失败时触发 reconnect 返回错误包", function()
        assert.is_true(protobuf.load("../../proto"))
        local rpc_mode = "ok"
        local reconnected = nil
        local scope = Scope.new({
            skynet = { fork = function(fn) fn() end },
            ["skynet.socket"] = {},
            ["http.websocket"] = {},
            ["skynet.cluster"] = {
                proxy = function(node_name, service_name)
                    assert.are.equal("game", node_name)
                    assert.are.equal("@game", service_name)
                    return 77
                end,
            },
            rpc = {
                call = function(proxy, method, cmd, payload)
                    assert.are.equal(77, proxy)
                    assert.are.equal("handle", method)
                    if rpc_mode == "ok" then
                        local req = codec.decode_message(cmd, payload)
                        return base_error.succ, "PingRes",
                            codec.encode_message("PingRes", { client_time = req.client_time, server_time = 999 })
                    elseif rpc_mode == "reject" then
                        return base_error.succ, nil, nil, 404, "unknown command"
                    end
                    return base_error.call_fail
                end,
            },
            ["network.nodes"] = {
                reconnect = function(name)
                    reconnected = name
                    return true
                end,
            },
            log = { info = function() end, failure = function() end },
            ws_gate = false,
        })
        finally(function() scope:restore() end)

        local Gate = require("ws_gate")
        local service = Gate:new()
        local frame = codec.encode_envelope({
            seq = 11,
            cmd = "PingReq",
            payload = codec.encode_message("PingReq", { client_time = 500 }),
        })

        local reply_env = codec.decode_envelope(service:_dispatch_frame(frame))
        assert.are.equal(11, reply_env.seq)
        assert.are.equal(0, reply_env.code)
        assert.are.equal("PingRes", reply_env.cmd)
        assert.are.equal(999, codec.decode_message("PingRes", reply_env.payload).server_time)

        rpc_mode = "reject"
        local reject_env = codec.decode_envelope(service:_dispatch_frame(frame))
        assert.are.equal(404, reject_env.code)
        assert.are.equal("unknown command", reject_env.error)

        rpc_mode = "fail"
        local fail_env = codec.decode_envelope(service:_dispatch_frame(frame))
        assert.are.equal(503, fail_env.code)
        assert.are.equal("game", reconnected)
        assert.is_nil(service.game_proxy)
    end)
end)
