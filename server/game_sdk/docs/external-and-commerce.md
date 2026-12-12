# 出站 HTTP、支付防重账本、文本审核、缓存式改名与名片缓存

本手册说明 Phase 2 引入的商业化、风控与外围缓存能力：节点出站 HTTP 服务（`.http_client`）、支付验签与防重账本（`game.payment`）、基于 `lua-utf8` 的文本合规与外部敏感词审核（`game.text`）、Redis 缓存占坑式唯一改名（`game.name_registry`）与离线玩家名片缓存（`game.profile_cache`）。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 节点出站 HTTP 服务（限并发、超时、幂等重试、SB-005 Sidecar 代理） | `http_client` 服务（`.http_client`） | [service/http_client/init.lua](../src/service/http_client/init.lua) |
| 支付回调验签（HMAC/RSA/ECDSA）、AES-GCM 解密与防重订单账本 | `require("game.payment")` | [payment.lua](../src/lualib/game/payment.lua) |
| `lua-utf8` 文本显示宽度/控制符校验与外部 HTTP 敏感词审核 | `require("game.text")` | [text.lua](../src/lualib/game/text.lua) |
| Redis `SADD` 缓存占坑 + `players.name` 部分唯一索引四步改名 | `require("game.name_registry")` | [name_registry.lua](../src/lualib/game/name_registry.lua) |
| Redis `MGET`/`MSETEX` 离线名片缓存与 MongoDB 索引回源 | `require("game.profile_cache")` | [profile_cache.lua](../src/lualib/game/profile_cache.lua) |

---

## 一、节点出站 HTTP 服务（`.http_client`）与 SB-005 防护

全仓业务源码禁止直接 `require("http.httpc")`（`check_game_sdk.py` 强制门禁），所有对外 HTTP 统一收口到节点内唯一 `.http_client` 服务，且**严禁在玩家 `keyed_queue` 内同步调用 `.http_client`**：

- **SB-005 路由约束**：
  - **内网/回环 IP HTTP**（`127.0.0.1` / `10.x` / `172.16-31.x` / `192.168.x` / `::1`）：可直连（例如内部风控中台、支付网关内网接口）；
  - **公网 HTTPS 或域名请求**：默认拒绝直连（规避 Skynet `ltls.c` 不校证书与 `socket_server.c` 网络线程同步 DNS 阻塞），通过配置 `http_client.egress_proxy_url = "http://127.0.0.1:18080/..."`（配置校验与服务启动共用内网/回环字面 IP 规则，拒绝 `localhost` 等域名；支持环境变量 `HTTP_CLIENT_EGRESS_PROXY_URL` / `HTTP_CLIENT_MAX_CONCURRENCY` / `HTTP_CLIENT_TIMEOUT_SEC`）转交本机 Sidecar 出口代理（透传 `x-target-url` 请求头）负责 TLS 证书校验、HTTP/2 连接池与异步 DNS；**`prod` 环境配置校验强制禁止 `http_client.allow_unsafe_direct = true`**。
- **稳定性保护**：信号量限制最大在途并发（默认 `32`，Lua 5.5 `<close>` 守卫确保异常不泄漏许可，关服 `close()` 唤醒等待协程并快速失败）、每次请求独立超时、仅对显式幂等请求（`GET`/`HEAD` 或 `idempotent = true`）在网络错/`429`/`5xx` 时做有界退避重试（`POST` 支付等非幂等调用绝不自动重试）。

---

## 二、支付验签与防重订单账本（`game.payment` + `orders`）

支付发货严格遵循**“宁可少发不能多发，少发可发现可补发”**红线，严禁删除订单记录：

1. **回调验签与解密**：
   - `Payment.verify_callback` 支持 `hmac_sha256`、`rsa_sha256`、`ecdsa_sha256`（底层调用 `skynet_base` OpenSSL `helper.crypto.verify_pem`）；
   - `Payment.decrypt_aes_gcm` 支持微信支付 v3 等渠道的 AES-GCM 认证解密。
2. **三态防重状态机（`paid → claimed → done`）**：
   - `record_paid` 通过 `$setOnInsert` 以渠道 `order_id` 为主键幂等落账 `status = "paid"`（金额强整数 `amount_cents`，严禁浮点）；
   - `claim_for_delivery` 通过原子 `find_and_modify` 将 `paid → claimed`，全集群至多仅一次能抢占发货权；重复回调直接返回 `duplicate = true`；
   - 发货**必须**与 GM 补发共用同一持久化幂等凭据（默认调 `.mail:send` 并固定 `biz_key = "order:" .. order_id`；因为超过 `stale_sec` 后，防止慢首发与 GM 补发重发全靠两路共享同一 `biz_key` 去重），成功后 `mark_done` 翻为终态 `done`（若 `mark_done` 失败或未命中，必须记错误并向 `.alert` 告警，绝不静默报成功）；
   - 若发货中途抛错或进程被杀，订单留在 `claimed` 绝不回退 `paid`、绝不重发，并立即上报 `.alert`。
3. **滞留对账与 GM 补发**：
   - 运维可定期调用签名接口 `POST /gm/orders_stuck`（走 `orders` 集合 `(status, claimed_at)` 索引）发现超时滞留 `claimed`（或崩溃卡在 `reissuing`）订单；
   - 人工核实未到账后调用 `POST /gm/order_reissue`：强制校验订单已超过 `stale_sec`（默认 60s，与在途首次发货互斥）且 `rewards` 非空（杜绝空邮件补发掩盖少发），再原子抢占 `claimed → reissuing`（杜绝多 GM 并发双补）并通过幂等 `biz_key = "order:" .. order_id` 个人邮件补发后翻为 `done`（写 `payment_reissued` 审计；发货 RPC 失败自动回退 `claimed` 供修复后重试）。

---

## 三、文本校验（`game.text`）与缓存式唯一改名（`game.name_registry`）

- **轻量本地校验 + 外部 HTTP 敏感词（不维护本地词库）**：
  - `Text.validate` 基于 `skynet_base` 编译的 `lua-utf8` 执行 UTF-8 合法性、显示宽度（`utf8.width`，汉字计 2 / ASCII 计 1）、字符集检查，并拦截 ASCII/C1 控制符、零宽字符（`U+200B..200F`/`U+FEFF`）与 BiDi 双向排版欺骗字符（`U+202A..202E`/`U+2066..2069`）；
  - `Text.check_censor` 经 `.http_client` 异步调用外部风控接口（**必须在 `keyed_queue` 外执行**），超时按 `fail_policy`（`"open"` 或 `"closed"`）降级并向 `.alert` 上报去重告警。
- **四步缓存式唯一改名（无额外 `pending` 落盘表、启动 0 全表扫描）**：
  1. 合规校验、只读前置验卡（不扣费）与外部敏感词审核全放最前（队列外）；
  2. Redis `SADD names:used <new_name>` 纯缓存占坑（挡多节点并发重名）；
  3. 缓存未命中或 Redis 抖动时，走 MongoDB `players.name` 部分唯一索引（`partialFilterExpression = { name = { ["$type"] = "string" } }`）做 O(log N) 点查——既免去启动期全表扫描，又在 Redis 清库后自然按需回源预热缓存；
  4. 最后入玩家 `keyed_queue` 复检扣改名卡、改 `player.name` 并立即 `$set` 落盘 `players.name`（若撞 MongoDB 唯一索引则调用 `rollback_fn` 退卡并保留缓存；非重名冲突失败则顺手 `SREM` 释放刚占的缓存坑位）。

---

## 四、离线玩家名片缓存（`game.profile_cache`）

- `ProfileCache.get_many(player_ids)` 先发一次 Redis `MGET` 读取命中项，仅对未命中 ID 按 `players.player_id` 唯一索引执行一次带投影的 `$in` 查询，随后异步 `MSETEX`（默认 TTL 300s）回填缓存；
- Redis 不可用或清库时自动透明降级回源 MongoDB；玩家改名、升级或登录时可异步调用 `ProfileCache.set` / `ProfileCache.invalidate` 保持新鲜度。
