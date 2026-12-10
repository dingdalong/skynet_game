local loader = require("game.config")
local defaults = loader.defaults()

defaults.database = loader.mongo_database()
defaults.cluster = {
    auth = "none",
    bind_host = "127.0.0.1",
    port = 19002,
}

return defaults
