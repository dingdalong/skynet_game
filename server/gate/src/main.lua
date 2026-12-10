local node = require("node")
local protobuf = require("helper.protobuf")

node.init(function(instance)
    local config = require("etc.cfg")
    protobuf.load(config.protocol.schema_dir)
    require("network.nodes").open(config.cluster.port)
    instance:launch("ws_gate", 1, nil, ".gate")
end)
