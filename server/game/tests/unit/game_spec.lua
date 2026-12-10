local base_error = require("base_error")
local codec = require("game.codec")
local protobuf = require("helper.protobuf")
local Scope = require("testkit.modules")

describe("game node", function()
    it("处理 PingReq、按玩家锁经 .database 持久化 EchoReq 并拒绝未知命令", function()
        assert.is_true(protobuf.load("../../proto"))
        local store = {}
        local scope = Scope.new({
            skynet = { time = function() return 1700000.5 end },
            ["skynet.cluster"] = { register = function() end },
            ["skynet.queue"] = function()
                return function(fn) return fn() end
            end,
            rpc = {
                call = function(target, command, collection, filter)
                    assert.are.equal(".database", target)
                    assert.are.equal("find_one", command)
                    assert.are.equal("players", collection)
                    return base_error.succ, store[filter.player_id]
                end,
                call_no_timeout = function(target, command, collection, key, fields)
                    assert.are.equal(".database", target)
                    assert.are.equal("store_fields", command)
                    assert.are.equal("players", collection)
                    store[key.player_id] = table.copy(fields)
                    return base_error.succ, 1
                end,
            },
            log = { info = function() end, failure = function() end },
            game = false,
        })
        finally(function() scope:restore() end)

        local Game = require("game")
        local service = Game:new()

        local ping_cmd, ping_bytes = service:handle({ source = 0, session = 0 }, "PingReq",
            codec.encode_message("PingReq", { client_time = 100 }))
        assert.are.equal("PingRes", ping_cmd)
        local ping_res = codec.decode_message("PingRes", ping_bytes)
        assert.are.equal(100, ping_res.client_time)
        assert.are.equal(1700000500, ping_res.server_time)

        local echo1_cmd, echo1_bytes = service:handle({ source = 0, session = 0 }, "EchoReq",
            codec.encode_message("EchoReq", { player_id = "p-1", message = "first" }))
        assert.are.equal("EchoRes", echo1_cmd)
        local echo1 = codec.decode_message("EchoRes", echo1_bytes)
        assert.are.equal("p-1", echo1.player_id)
        assert.are.equal("first", echo1.message)
        assert.are.equal(1, echo1.count)

        local echo2_cmd, echo2_bytes = service:handle({ source = 0, session = 0 }, "EchoReq",
            codec.encode_message("EchoReq", { player_id = "p-1", message = "second" }))
        assert.are.equal("EchoRes", echo2_cmd)
        assert.are.equal(2, codec.decode_message("EchoRes", echo2_bytes).count)
        assert.is_nil(service.player_locks["p-1"])

        local bad_cmd, _, bad_code = service:handle({ source = 0, session = 0 }, "EchoReq",
            codec.encode_message("EchoReq", { player_id = "", message = "x" }))
        assert.is_nil(bad_cmd)
        assert.are.equal(400, bad_code)

        local unk_cmd, _, unk_code = service:handle({ source = 0, session = 0 }, "MissingReq", "")
        assert.is_nil(unk_cmd)
        assert.are.equal(404, unk_code)
    end)
end)
