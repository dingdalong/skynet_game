local node = require("node")
local protobuf = require("helper.protobuf")
local alert = require("game.alert")
local nodes = require("network.nodes")

node.init(function(instance)
    local config = require("etc.cfg")
    protobuf.load(config.protocol.schema_dir)
    instance:launch("alert", 1, nil, ".alert")
    alert.install()
    nodes.open(config.cluster.port)
    instance:launch("ws_gate", 1, nil, ".ws_gate")
    if config.admin and config.admin.enabled then
        instance:launch("admin", 1, nil, ".admin")
    end
end)
