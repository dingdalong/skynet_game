local node = require("node")
local protobuf = require("helper.protobuf")
local datatable = require("game.datatable")
local clock = require("game.clock")
local server_meta = require("game.server_meta")
local alert = require("game.alert")
local nodes = require("network.nodes")

node.init(function(instance)
    local config = require("etc.cfg")
    protobuf.load(config.protocol.schema_dir)
    datatable.load_dir(config.data.dir)
    clock.init()
    instance:launch("alert", 1, nil, ".alert")
    alert.install()
    instance:launch(config.database.service, 1, nil, ".database")
    if config.redis then
        instance:launch(config.redis.service, 1, nil, ".redis")
    end
    server_meta.init()
    instance:launch("mail", 1, nil, ".mail")
    instance:launch("http_client", 1, nil, ".http_client")
    instance:launch_indexed("agent", config.topology.agents_per_game)
    instance:launch("login", 1, nil, ".login")
    nodes.open(config.cluster.port)
    if config.admin and config.admin.enabled then
        instance:launch("admin", 1, { gm_service = ".login" }, ".admin")
    end
end)
