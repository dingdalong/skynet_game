# 出站 HTTP、支付防重账本、文本审核、改名与名片缓存

本手册说明商业化、风控与外围缓存的设计边界：节点出站 HTTP 服务（`.http_client`）、外部 GM 后台充值分工与 `game.payment`、文本校验与外部敏感词（`game.text`）、唯一改名（`game.name_registry`）以及离线名片缓存（`game.profile_cache`）。具体限额与默认值以对应源码和节点配置为准。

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

全仓业务源码禁止直接 `require("http.httpc")`（`check_game_sdk.py` 强制拦阻），对外 HTTP 一律收口至 `.http_client`，且**严禁在玩家 `keyed_queue` 内同步调用**。

- **SB-005 路由约束**：
  - **内网/回环 IP HTTP**：允许直连（如内部风控或中台接口）；
  - **公网 HTTPS 或域名请求**：默认拒绝直连（规避 Skynet `ltls.c` 不校证书与 `socket_server.c` 网络线程同步 DNS 阻塞），统一经 `http_client.egress_proxy_url` 转交本机 Sidecar 出口代理完成证书校验、连接池与异步 DNS；URL 由 `game.config.parse_http_url` 严格解析（拦截 userinfo `@`、畸形 IPv6、非法端口与 CRLF）；**`prod` 启动期强禁 `allow_unsafe_direct = true`**。
- **入站 vs 出站防御边界**：
  - **入站 HTTP（`httpd`）**：面对外部调用方，由底座 `helper.http_server` 复用 Skynet 原生 `httpd.read_request` 在接收阶段限体（同时覆盖 `Content-Length` 与 `Chunked`，超限返 `413`）。
  - **出站 HTTP（`.http_client`）**：面向自有后台或可信第三方。并发满立即返回 `http_client_overloaded`，不排队。关服拒绝新请求，在途请求受网络超时约束。响应读完后超过 `1 MiB` 返回 `response_too_large` 且不重试。此限制保护 RPC 与 JSON 解析，无法限制底层 `httpc` 接收内存。
  - **重试与结果**：仅幂等请求可配置有界重试。`POST` 默认不重试，确认幂等后才可设置 `idempotent = true` 和正整数 `max_retries`。`ok = true` 只表示收到 HTTP 响应，调用方还须检查 `status` 和业务结果。

---

<a id="gm-payment"></a>
## 二、充值由外部 GM 后台管理，游戏服按通知发货

**接入设计，游戏服建单与外部通知入口待随正式商业化接入。** 外部 GM 后台负责订单生命周期、支付结果确认、客服对账和补偿；仓库内 `admin` 与 `login` 是游戏服组件，不代替外部 GM 后台。

| 步骤 | 发起方 → 接收方 | 职责 |
| --- | --- | --- |
| 1 | 游戏服 → GM 后台 | 按玩家与商品配置确定商品、整数分金额与归属，向后台申请订单号 |
| 2 | 游戏服 → 客户端 → 支付 SDK | 客户端携带订单号发起支付 |
| 3 | 客户端 → GM 后台 | 支付完成后通知后台，由后台确认支付结果；客户端消息不能直接触发游戏服发奖 |
| 4 | GM 后台 → 游戏服 | 后台通知发货；游戏服验签并核对订单业务字段，按唯一订单号持久化防重，至多发货一次并返回实际结果 |
| 5 | 客服 → GM 后台 | 出现漏单、部分到账或结果不明，客服核实缺口后由后台发起有记录的人工补偿 |

- **两态防重与人工边界**：[game.payment](../src/lualib/game/payment.lua) 按唯一订单号直接原子插入 `claimed`，核对玩家、渠道、商品、金额与奖励（字段冲突拒绝并告警）；仅首次明确插入成功者执行发货，发货回调明确返回 `true` 才翻 `done`。重复通知区分已完成的 `done` 与待核实的 `claimed`，绝不重复发货；超时、异常或结果未知均保留现场，不做自动重试、回滚、补发或后台扫描。
- 离线首发可用普通邮件；邮件过期后订单防重仍须有效。充值漏发按[人工处置规则](reliability-and-defense-levels.md)由客服关联原订单补差，禁止重跑原订单。游戏服 [login](../../game/src/service/login/init.lua) 仅保留只读 `orders_stuck` 对账查询。

---

## 三、文本校验（`game.text`）与唯一改名（`game.name_registry`）

- **轻量本地校验 + 外部审核（不维护本地词库）**：
  - `Text.validate` 基于底座编译的 `lua-utf8` 校验 UTF-8 合法性、显示宽度、字符集，并拦截控制符、零宽字符与 BiDi 排版欺骗字符；
  - `Text.check_censor` 经 `.http_client` 异步调用外部审核（**必须在 `keyed_queue` 外执行**）；超时、网络失败或畸形 HTTP 200 响应体（非 JSON、HTML、缺布尔 `allowed` 或自定义解析异常）均按服务不可用归类，遵循 `fail_policy`（`open` / `closed`）并向 `.alert` 上报去重告警。
- **唯一改名流程（`game.name_registry` + `Player:rename`）**：
  1. 队列外校验格式、是否同名、可选只读预检、外部敏感词与 `players.name` 唯一索引点查，不改内存状态；
  2. 回到玩家串行队列复核当前玩家与改名卡余额，扣卡前先确认前序待写数据已落库（若 Database 仍有待写积压则快速拒绝返回繁忙，避免数据库故障期间误扣改名卡）；确认空闲后通过 `Player:rename` 将新名字、扣卡及已有 ORM 增量纳入同一份要求确认落库的增量存档提交，由 `players.name` 唯一索引兜底并发抢名；抢名撞唯一索引冲突直接拒返且不隔离写队列，网络异常不入重试队列并返回结果未知，冲突名称绝不污染后续普通存档；
  3. 落盘成功后更新 `player.name` 并触发 `player_renamed` 事件，榜单与名片异步跟随，允许局部滞后；异常留痕告警（含原名、目标名、扣卡状态与业务号），误扣交客服人工补卡，不自动退卡、不阻断后续存档或重登。

---

## 四、离线玩家名片缓存（`game.profile_cache`）

- 属于 **L3 展示类缓存**：单次查询设去重总数上限，并按批分片执行 Redis `MGET`、MongoDB `players.player_id` 索引 `$in` 投影回源与有上限异步 `MSETEX` 回填，避免在 Redis 集群逐键路由下产生大批量放大或冷缓存洪峰。
- **故障快速降级**：Redis 异常时立即上报 `.alert` 去重告警，**停止后续 Redis 分片读并跳过全部 `MSETEX` 回写**，对未命中项仅按限量降级回源 MongoDB（超出部分容忍缺失并告警）；MongoDB 回源失败同样告警并保留已命中缓存结果，避免展示查询拖垮数据库。
