local loader = require("game.config")
local defaults = loader.defaults()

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
    },
}

return defaults
