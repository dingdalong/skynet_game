-- 正式环境：关 GM。地址、密码、ID 由运维填，见 envs/ 和 secrets/。
return {
    runtime = { env = "prod", log_level = "info" },
    gm = { client_enabled = false },
    auth = { mode = "hmac", token_ttl_sec = 300 },
    http_client = { allow_unsafe_direct = false },
    calendar = { tz_offset_sec = 8 * 3600, reset_offset_sec = 0 },                                -- 每日重置按哪个时区算；上线后不要改
    game = { max_online = 4000, min_client_version = "" },                                        -- 先占位，压测后定
    gate = { ws = { trust_proxy = true, max_connections = 4096, max_connections_per_ip = 256 } }, -- 前面有负载均衡
}
