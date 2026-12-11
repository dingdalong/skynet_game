local loader = require("game.config")
local defaults = loader.defaults()

defaults.node = defaults.node or {}
defaults.node.name = "gate"

defaults.auth = defaults.auth or {}
defaults.auth.required = false

defaults.admin = defaults.admin or {}
defaults.admin.host = defaults.admin.host or "127.0.0.1"
defaults.admin.port = 19201

defaults.cluster = {
    auth = "none",
    bind_host = "127.0.0.1",
    port = 19001,
    peers = {
        game = "127.0.0.1:19002",
    },
}

defaults.gate = {
    ws = {
        host = "127.0.0.1",
        port = 19100,
        path = "/ws",
        trust_proxy = false,
        max_connections = 4096,
        max_connections_per_ip = 256,
        max_frame_bytes = 65536,
        login_timeout_sec = 10,
        idle_timeout_sec = 60,
        rate_capacity = 30,
        rate_per_sec = 15,
        max_violations = 5,
    },
    liveness = {
        ping_interval_sec = 5,
        fail_threshold = 3,
    },
}

return defaults
