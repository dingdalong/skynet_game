# 出站 HTTP、支付防重账本、文本审核、改名与名片缓存

本手册说明 Phase 2 引入的商业化、风控与外围缓存能力：节点出站 HTTP 服务（`.http_client`）、支付验签与防重账本（`game.payment`）、基于 `lua-utf8` 的文本合规与外部敏感词审核（`game.text`）、唯一改名（`game.name_registry`）与离线玩家名片缓存（`game.profile_cache`）。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 节点出站 HTTP 服务（限并发、超时、幂等重试、SB-005 Sidecar 代理） | `http_client` 服务（`.http_client`） | [service/http_client/init.lua](../src/service/http_client/init.lua) |
| 支付回调验签（HMAC/RSA/ECDSA）、AES-GCM 解密与防重订单账本 | `require("game.payment")` | [payment.lua](../src/lualib/game/payment.lua) |
| `lua-utf8` 文本显示宽度/控制符校验与外部 HTTP 敏感词审核 | `require("game.text")` | [text.lua](../src/lualib/game/text.lua) |
| 玩家改名与唯一名称校验 | `require("game.name_registry")` | [name_registry.lua](../src/lualib/game/name_registry.lua) |
| Redis `MGET`/`MSETEX` 离线名片缓存与 MongoDB 索引回源 | `require("game.profile_cache")` | [profile_cache.lua](../src/lualib/game/profile_cache.lua) |

---

## 一、节点出站 HTTP 服务（`.http_client`）与 SB-005 防护

全仓业务源码禁止直接 `require("http.httpc")`（`check_game_sdk.py` 强制门禁），所有对外 HTTP 统一收口到节点内唯一 `.http_client` 服务，且**严禁在玩家 `keyed_queue` 内同步调用 `.http_client`**：

- **SB-005 路由约束**：
  - **内网/回环 IP HTTP**（`127.0.0.1` / `10.x` / `172.16-31.x` / `192.168.x` / `::1`）：可直连（例如内部风控中台、支付网关内网接口）；
  - **公网 HTTPS 或域名请求**：默认拒绝直连（规避 Skynet `ltls.c` 不校证书与 `socket_server.c` 网络线程同步 DNS 阻塞），通过配置 `http_client.egress_proxy_url = "http://127.0.0.1:18080/..."`（配置校验与服务启动共用 `game.config.parse_http_url` 严格解析，拒绝 `localhost` 等域名、userinfo `@`、非法端口、畸形 IPv6 括号与控制符/CRLF；支持环境变量 `HTTP_CLIENT_EGRESS_PROXY_URL` / `HTTP_CLIENT_MAX_CONCURRENCY` / `HTTP_CLIENT_TIMEOUT_SEC`）转交本机 Sidecar 出口代理（去重覆盖 `x-target-url` 请求头）负责 TLS 证书校验、HTTP/2 连接池与异步 DNS；**`prod` 环境配置校验强制禁止 `http_client.allow_unsafe_direct = true`**。
- **稳定性保护与入站/出站边界**：
  - **入站 HTTP（`httpd`）**：面对外部调用方，由底座 `helper.http_server` 直接复用 Skynet 原生 `httpd.read_request(readfunc, max_body_bytes)` 在接收阶段同时限制 `Content-Length` 与 `Chunked` 请求体大小（默认 `1 MiB`，超限直接返回 `413`）。
  - **出站 HTTP（`.http_client`）**：目标均为自有后台或可信第三方接口，采用简单直接保护，不维护等待队列：最大在途并发默认 `32`（Lua 5.5 `<close>` 守卫保证异常释放许可），并发满立即快速失败返回 `http_client_overloaded`；已发出请求依靠正常请求超时结束，关服期间由底座拒绝新请求；响应体读取完成后执行固定 `1 MiB` 大小检查（超限返回 `response_too_large` 且不重试），**该检查仅限制向业务层 RPC 返回与 JSON 解析的数据量，不限制底层 `httpc` 接收过程的内存占用**；仅对显式幂等请求（`GET`/`HEAD` 或 `idempotent = true`）在网络错/`429`/`5xx` 时做有界退避重试，`POST` 等有副作用的请求绝不自动重试。

---

<a id="gm-payment"></a>
## 二、充值由外部 GM 后台管理，游戏服按通知发货

**接入设计，尚未全链路实现。** 外部 GM 后台负责订单、支付结果确认、客服对账和补偿。仓库里的 `admin` 与 `login` 是游戏服组件，不能代替外部 GM 后台。

| 步骤 | 发起方 → 接收方 | 职责 |
| --- | --- | --- |
| 1 | 游戏服 → GM 后台 | 按玩家和商品配置确定商品、金额与归属，向后台申请订单。金额用整数分。后台创建订单并返回订单号 |
| 2 | 游戏服 → 客户端 → 支付 SDK | 客户端领取订单号，用该订单号发起支付 |
| 3 | 客户端 → GM 后台 | 支付完成后通知后台。由后台确认支付结果，客户端消息不能触发游戏服发奖 |
| 4 | GM 后台 → 游戏服 | 后台通知发货。游戏服验证通知来源、订单号、玩家、商品和金额，按订单号持久化防重，至多执行一次发货并返回实际结果 |
| 5 | 客服 → GM 后台 | 出现漏单、部分到账或结果不明，客服按订单核实，确认缺失后从后台发起有记录的人工补偿 |

- 游戏服只保留发货所需的凭证和审计。订单号与业务内容冲突时拒绝并告警。重复通知返回已知结果，处理中或结果未知不能当成已到账，也不能再发一次。超时、异常或回调没有明确成功时保留现场，不自动重试、回滚、扫描卡单或发补偿邮件。
- 离线首发可用普通邮件。发信成功只能证明投递成功。邮件过期后订单防重仍须有效。充值漏发统一按[人工处置规则](reliability-and-defense-levels.md)处理，客服补偿关联原订单，禁止通过重新执行原订单补偿。
- **接入边界**　[game.payment](../src/lualib/game/payment.lua) 按唯一订单号直接插入 `claimed`，核对玩家、渠道、商品、金额和奖励。首次明确插入成功才执行发货，回调明确返回 `true` 才标记 `done`。重复通知看状态，`claimed` 需要核实，不能仅凭接口调用成功认定已到账。[login](../../game/src/service/login/init.lua) 提供只读 `orders_stuck` 对账。外部 GM 后台的建单和发货通知入口待接入。

---

## 三、文本校验（`game.text`）与唯一改名（`game.name_registry`）

- **轻量本地校验 + 外部 HTTP 敏感词（不维护本地词库）**：
  - `Text.validate` 基于 `skynet_base` 编译的 `lua-utf8` 执行 UTF-8 合法性、显示宽度（`utf8.width`，汉字计 2 / ASCII 计 1）、字符集检查，并拦截 ASCII/C1 控制符、零宽字符（`U+200B..200F`/`U+FEFF`）与 BiDi 双向排版欺骗字符（`U+202A..202E`/`U+2066..2069`）；
  - `Text.check_censor` 经 `.http_client` 异步调用外部风控接口（**必须在 `keyed_queue` 外执行**），超时、网络失败或返回畸形 HTTP 200 响应体（非预期 JSON、HTML 错误页、缺少布尔 `allowed` 或自定义解析返回非布尔值/抛错）均按服务不可用归类，遵循 `fail_policy`（`"open"` 放行或 `"closed"` 拒绝）并向 `.alert` 上报去重告警。
- **唯一改名流程（`game.name_registry` + `Player:rename`）**：
  1. 队列外校验格式、是否同名、可选只读预检、外部敏感词与 `players.name` 唯一索引点查，均不修改状态。
  2. 回到玩家串行队列复核当前玩家与改名卡余额，通过 `Player:rename` 将新名字、扣卡变更及已有脏模块随同一份正常增量存档提交，沿用 `players.name` 唯一索引兜底并发抢名。抢名或落盘失败时冲突名称自动清除，绝不混入后续普通存档。
  3. 落盘成功后更新 `player.name` 并触发 `player_renamed` 事件（`EventBus` 隔离各监听异常）。榜单、名片等各自异步消费，允许局部不同步。扣卡后落盘失败或结果不明时写 `player_rename_failed` 审计与告警（含原名、目标名、扣卡状态与业务号），误扣由客服核实补卡，不自动退卡、不阻断后续普通存档或重登。

---

## 四、离线玩家名片缓存（`game.profile_cache`）

- `ProfileCache.get_many(player_ids)` 默认限制单次去重查询上限 `max_ids = 100`，并按 `batch_size = 50` 分片执行 Redis `MGET` 与 MongoDB `players.player_id` 唯一索引 `$in` 投影回源；单次异步 `MSETEX`（默认 TTL 300s）回填上限 `max_backfill = 50`，避免在 Redis 集群逐键路由下产生过大批次或冷缓存洪峰；
- Redis 故障时向 `.alert` 上报去重告警，**立即停止后续分片读与 `MSETEX` 回写**，仅按 `max_db_fallback = 50` 限量降级回源 MongoDB（超出部分按 L3 展示容忍缺失并告警）；MongoDB 回源失败同样告警并保留已命中缓存结果，避免名片故障拖垮数据库；玩家改名、升级或登录时可异步调用 `ProfileCache.set` / `ProfileCache.invalidate` 保持新鲜度。
