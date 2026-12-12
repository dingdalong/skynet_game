local loader = require("game.config")
local defaults = loader.defaults()

defaults.node = defaults.node or {}
defaults.node.name = "game"

defaults.database = loader.mongo_database()
defaults.redis = loader.redis()

defaults.cluster = {
    auth = "none",
    bind_host = "127.0.0.1",
    port = 19002,
    peers = {
        gate = "127.0.0.1:19001",
    },
}

defaults.topology = defaults.topology or {}
defaults.topology.game_nodes = { "game" }
defaults.topology.agents_per_game = 2

defaults.auth = defaults.auth or {}
defaults.auth.required = true

defaults.admin = defaults.admin or {}
defaults.admin.host = defaults.admin.host or "127.0.0.1"
defaults.admin.port = 19202

defaults.game = {
    session_timeout_sec = 300,
    replay_ring_size = 128,
    replay_ring_max_bytes = 262144,
    save_interval_sec = 300,
    save_jitter_sec = 30,
    shutdown_save_concurrency = 16,
    shutdown_save_retries = 3,
    max_online = 10000,
    login_rate_capacity = 200,
    login_rate_per_sec = 100,
    min_client_version = "",
    save_data_check = false,
}

return defaults
