-- 开发、测试环境：开 GM，方便调试。地址、密码、ID 不写在这里，见 envs/ 和 secrets/。
return {
    runtime = { env = "dev", log_level = "debug" },
    gm = { client_enabled = true },                                -- 客户端 GM 命令
    auth = { mode = "dev", token_ttl_sec = 300 },                  -- 令牌直接填账号名就能登录
    http_client = { allow_unsafe_direct = true },                  -- 允许不经代理直连外部 HTTP
    calendar = { tz_offset_sec = 8 * 3600, reset_offset_sec = 0 }, -- 每日重置按哪个时区算；上线后不要改
    game = { max_online = 1000, min_client_version = "" },
    gate = { ws = { trust_proxy = false, max_connections = 4096, max_connections_per_ip = 4096 } },
}
