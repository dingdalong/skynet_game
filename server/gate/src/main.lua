local node = require("node")
local protobuf = require("helper.protobuf")

node.init(function(instance)
    local config = require("etc.cfg")
    protobuf.load(config.protocol.schema_dir)
    instance:launch("ws_gate", 1, nil, ".ws_gate")
    require("network.nodes").open(config.cluster.port)
    if config.admin and config.admin.enabled then
        instance:launch("admin", 1, nil, ".admin")
    end
end)
