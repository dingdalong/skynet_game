# GM 控制台、管理 HTTP 服务、审计日志与监控指标

本手册说明 `admin` 内部运维 HTTP 服务、`game.signed_request` 规范 HMAC 签名、服级 GM 命令、客户端 `GmReq` 权限隔离、`game.audit` 结构化审计日志，以及全节点 O(1) 有界基数监控指标。底座 HTTP 与 Prometheus 渲染细节参见 [http-and-metrics.md](../../skynet_base/docs/http-and-metrics.md)。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 节点运维 HTTP 服务（`/healthz`、`/metrics`、签名 `POST /gm/:command`） | `admin` 服务 | [admin/init.lua](../src/service/admin/init.lua) |
| 规范字符串 HMAC-SHA256 签发/验签与有界 Nonce 防重放 | `require("game.signed_request")` | [signed_request.lua](../src/lualib/game/signed_request.lua) |
| 服级与玩家级 GM 命令注册表（全路径自带审计） | `require("game.gm")` | [gm.lua](../src/lualib/game/gm.lua) |
| 结构化 JSON 审计日志门面 | `require("game.audit")` | [audit.lua](../src/lualib/game/audit.lua) |
| 网关 5 项 O(1) `gate_*` 指标采集 | `ws_gate:metrics` | [ws_gate/init.lua](../../gate/src/service/ws_gate/init.lua) |
| 登录 2 项 `login_*` 指标与服级 GM 实现 | `login` 服务 | [login/init.lua](../../game/src/service/login/init.lua) |
| 代理 7 项 `agent_*` 指标与客户端 `GmReq` 处理 | `agent` 服务 | [agent/init.lua](../../game/src/service/agent/init.lua) |

---

## 一、`admin` HTTP 服务与节点端口隔离

每个节点按 `config.admin.enabled`（默认 `true`）启动独立 `.admin` 服务，默认仅绑定回环地址 `127.0.0.1`，不向公网暴露：

| 节点 | 默认监听 | 端口环境变量 | 挂载路由 |
| --- | --- | --- | --- |
| `gate` | `127.0.0.1:19201` | `GATE_ADMIN_PORT` / `ADMIN_PORT` | `GET /healthz`、`GET /metrics`（未传 `gm_service`，不开放 `/gm/*`） |
| `game` | `127.0.0.1:19202` | `GAME_ADMIN_PORT` / `ADMIN_PORT` | `GET /healthz`、`GET /metrics`、`POST /gm/:command`（转发至 `.login:gm_execute`） |

- **请求保护**：底层基于底座 `helper.http_server`，默认单请求体上限 `max_body_bytes = 1048576`（1 MiB）、读超时 `read_timeout_sec = 5s`，仅接受 JSON Object（`{...}`）或空体。
- **响应格式与 HTTP 状态码映射**：
  - `GET /healthz` → `200 { "ok": true, "node": "<node_name>" }`
  - `POST /gm/:command`：验签失败返回 `401`，非法 JSON 返回 `400`，RPC 超时返回 `504`，RPC 故障返回 `502`；业务逻辑返回 `ok = false` 时按 `res.status` → `ErrorCode` 映射（如 `BAD_REQUEST=400`、`UNAUTHORIZED=401`、`FORBIDDEN`/`BANNED=403`、`NOT_FOUND`/`unknown_command=404`、`BUSY`/`NOT_ONLINE=409`、`INTERNAL_ERROR=500`、`SERVER_BUSY`/`MAINTENANCE=503`）。

---

## 二、规范 HMAC 签名与防重放（`game.signed_request`）

所有 `POST /gm/:command` 请求必须通过 `game.signed_request` 验签，密钥通过 `ADMIN_SECRET_FILE`（`admin.secret`）从只读密钥文件注入。

### 2.1 规范待签名串（Canonical String）

6 行以 `\n` 拼接：

```text
UPPER(METHOD)
RAW_PATH
RAW_QUERY
X-TIMESTAMP
X-NONCE
SHA256_HEX(BODY)
```

计算 `x-signature = HMAC_SHA256_HEX(admin.secret, canonical_string)`（64 位小写十六进制），通过以下 3 个请求头发送（头名大小写不敏感）：

- `x-timestamp`：请求方 Unix 秒整数时间戳
- `x-nonce`：单次请求唯一随机串（`1..128` 字节，禁止包含 `\r` / `\n`）
- `x-signature`：64 位十六进制 HMAC-SHA256 签名

Lua 侧调用方（如管理脚本或测试探针）可直接调用 `SignedRequest.sign(method, raw_path, raw_query, body, secret, ts, nonce)` 生成请求头表。

### 2.2 严格校验顺序

`SignedRequest:verify(req)` 按以下顺序执行，防时序攻击与缓存污染：

1. 检查服务端 `admin.secret` 已配置（未配置直接拒绝 `missing_secret`，fail-closed）。
2. 检查请求头完整、`nonce` 合法、时间戳为合法整数，且满足 `|now - ts| <= signature_window_sec`（默认 `60s`）。
3. 校验 `x-signature` 为 64 位 hex，重新拼装规范串并以常数时间 `helper.crypto.equals` 比对签名。
4. **仅在验签通过后**淘汰过期 Nonce 并检查重放（防未鉴权垃圾流量刷爆缓存），随后按 `expire_at = ts + window_sec` 写入有界最小堆（按 `(expire_at, seq)` 排序，默认 `max_nonces = 4096`，满时淘汰最早过期条目）。

---

## 三、14 条内置服级 GM 命令清单（当前实现）

> 内置命令属于游戏服。充值缺口由客服在外部 GM 后台核账补偿，详见[充值职责](external-and-commerce.md#gm-payment)；游戏服不提供充值补发入口，仅保留只读滞留订单查询供对账。

`game` 节点的 `.login` 服务在启动期通过 `game.gm` 注册了全部 14 条服级命令，经 `POST /gm/<command>` 调用，每次执行无论成功或失败均由 `game.gm:execute_server` 自动记录 `audit` 审计事件：

| # | 命令名 | 请求体 JSON 参数 | 行为与结果 |
| --- | --- | --- | --- |
| 1 | `online` | `{}` | 并行汇总全服所有 `agent` 的在线与内存常驻玩家数，返回 `{ online, loaded, agents }` |
| 2 | `kick` | `{ player_id, reason?, fatal?, message? }` | 路由到目标 `agent` 踢下线单个玩家（默认 `reason=KICK_ADMIN(4006)`、`fatal=true`），返回 `{ player_id, kicked }` |
| 3 | `kick_all` | `{ reason?, fatal?, message? }` | 并行扇出到全部 `agent` 踢下线所有在线玩家，返回 `{ kicked }` |
| 4 | `broadcast` | `{ title?, content }` | 通过 `game.push.broadcast` 向全服推送 `SystemNoticePush`，返回 `{ broadcast = true }` |
| 5 | `ban` | `{ account? \| player_id?, ban_until, message? }` | 更新 `accounts.ban_until`（`0` 表示解封）；若封禁生效且在线立即 `KICK_BANNED(4005)` 致命踢出并写 `ban` 审计 |
| 6 | `maintenance` | `{ enabled, maintain_at?, whitelist?, notify?, title?, content? }` | 切换维护模式与白名单（数组或集合）；`notify=true` 且提供 `content` 时顺带广播 `SystemNoticePush` |
| 7 | `reload_data` | `{ names? }` | 调用 `game.datatable.reload` 原子重载全部或指定配表并同步集群对端 `game` 节点（局部重载时用下游表**当前线上版本**复检依赖，绝不误把磁盘未上线改动带上线，仅在下游二次处理结果变化时级联发布）；返回 `{ reloaded, checked_dependents?, cascaded? }` |
| 8 | `log_level` | `{ level }` | 调 `.main:set_log_level` 广播切换本节点全部服务日志级别（`debug`/`info`/`warn`/`error`） |
| 9 | `clock_offset` | `{ offset_sec? \| add_sec? \| target_time? \| reset?, trigger_rollover? }` | 调整逻辑时钟偏移并通过 `datacenter + multicast` 与 `agent` 扇出同步全服（支持按秒偏移、增量、目标时间串或归零，默认触发在线玩家 `check_rollover`）；**`prod` 环境强制返回 `FORBIDDEN (403)`** |
| 10 | `set_open_time` | `{ open_time? \| open_time_str?, force? }` | 动态写入 MongoDB `server_meta` 开服时间并广播刷新全服缓存（`prod` 已开服后必须传 `force = true` 否则返回 `FORBIDDEN (403)`），返回 `{ open_time, is_opened, open_day }` |
| 11 | `player_cmd` | `{ player_id, command, args? }` | 路由到目标 `agent:player_gm` 对在线/宽限期玩家执行模块注册的 `module.gm` 命令（支持 `"cmd"` 或 `"<mod>.<cmd>"`） |
| 12 | `inbox_enqueue` | `{ player_id, kind, id?, payload?, ttl_sec? }` | 调用 `game.inbox.enqueue` 幂等写入 `pending_ops`（`$setOnInsert` 置 `status="pending"`，未传 `id` 时自动生成 `"gm-" .. random_hex(16)`），仅首次创建或仍为 `pending` 时唤醒目标 `agent`，返回 `{ id, player_id, kind, created, status }` |
| 13 | `inbox_stuck` | `{ stale_sec?, limit?, player_id?, status? }` | 只读调用 `game.inbox.list_stuck` 排查滞留 `claimed`（默认超过 60s）或 `failed` 的收件箱条目（`limit` 默认 50、上限 200），返回 `{ count, items }` 供对账与人工补发 |
| 14 | `orders_stuck` | `{ stale_sec?, limit?, player_id? }` | 只读调用 `game.payment.list_stuck` 排查超时滞留 `claimed` 的支付订单（走 `(status, claimed_at)` 索引），返回 `{ count, items }` 供外部 GM 后台对账 |

---

## 四、客户端 `GmReq` 权限隔离

客户端可通过 Protobuf `GmReq { string command; string args_json; }` / `GmRes { string result_json; }` 执行玩家调试命令，由 `agent:_handle_client_gm` 实施两层硬隔离：

1. **权限准入**：仅当以下任一条件成立时放行，否则返回 `ErrorCode.FORBIDDEN (403)`：
   - 节点配置 `gm.client_enabled == true`（仅允许非 `prod` 环境开启，`game.config` 在 `prod` 启动期强阻断）；或
   - 玩家账号/存档具备 GM 权限（`player:has_gm_privilege()`，即 `accounts.is_gm == true` 或 `player.flags.is_gm == true`）。
2. **命令作用域隔离**：
   - `GmReq` 只在 `player.registry:get_gm(command)` 中查找当前玩家自身模块注册的 `module.gm` 命令（支持 `"set_count"` 或 `"demo.set_count"`）。
   - **绝不转发服级 GM**，也无法通过 `GmReq` 操作其他玩家；若要对任意玩家或全服执行 GM，只能经签名 HTTP 管理接口。
   - 无论放行、拒绝、参数错误或执行异常，全路径写入 `gm_client` 审计事件。

---

## 五、结构化 JSON 审计日志（`game.audit`）

`game.audit.emit(event, fields)` 使用 `cjson.safe` 将 `{ event, ts = os.time(), fields }` 编码为单行 JSON，直接经 `skynet.error("[audit] " .. encoded)` 输出到标准输出（**不受 `log.set_level` 级别过滤影响**，便于容器日志采集侧按 `[audit]` 标签与 JSON 字段检索）；若业务字段包含不可编码值，降级日志仍保留 `scope`/`command`/`ok`/`code`/`player_id`/`account`/`actor`/`source` 等核心标量摘要与 `encode_error` 而不崩溃主流程。

当前内建审计事件：

- `login`：玩家登录成功（`player_id`、`account`、`ip`、`gate_node`、`game_node`、`agent_service`）
- `ban`：账号封禁/解封（`account`、`player_id`、`ban_until`）
- `gm`：服级 GM 执行全路径（`scope = "server"`、`command`、`ok`、`code`、`args`、`actor`、`source`、`error`）
- `gm_client`：客户端 `GmReq` 执行全路径（`player_id`、`command`、`ok`、`code`、`error`）
- `inbox_applied`：收件箱条目原子认领后已应用到玩家内存（`player_id`、`op_id`、`kind`）
- `inbox_failed`：收件箱毒消息无模块处理或抛错被隔离（`player_id`、`op_id`、`kind`、`error`）
- `inbox_done` / `inbox_done_partial` / `inbox_done_failed`：玩家档落盘成功后收件箱条目批量翻为终态 `done`（含 `expected`/`updated` 核对；部分匹配记 `inbox_done_partial`，标记失败记 `inbox_done_failed` 并告警交人工核实，不阻断玩家存盘、改名、发信或卸载）
- `economy_change` / `economy_change_failed` 记录内存执行结果、业务号、玩家、应扣与实扣、入包量和拟发附件。结合现有业务和存档日志核实是否落库，不能从执行成功推断落库成功。
- `mail_queued` / `mail_sent` / `mail_claimed` / `mail_dispatch_failed`：分别记录绑定玩家档邮件入队时的应发明细（不额外写库）、单次发信投递成功、附件原子认领与存档后发信失败/结果未知，核实后人工补差。
- `payment_claimed` / `payment_done` / `payment_order_conflict` / `payment_deliver_failed`：支付订单原子落 `claimed`、发货完成、业务字段冲突与发货失败/结果未知全链路留痕
- `player_rename` / `player_rename_failed`：记录改名原名、目标名、业务号、扣卡状态与结果；榜单或名片不一致不触发自动退卡。
- `shutdown_save_failed` 记录停机存盘失败的玩家、脏模块和错误。保留脏对象，停服退出策略还须与底座联合验收。

---

## 六、O(1) 有界基数监控指标与 `/metrics` 单飞缓存

### 6.1 `/metrics` 单飞缓存与超时保护

`admin:_handle_metrics()` 通过以下机制保护业务服务免受 Prometheus 并发抓取或慢服务拖垮：

- **短周期缓存**：命中 `metrics_cache_sec`（默认 `1s`，基于单调时钟 `skynet.now() / 100`）直接返回已渲染的 Prometheus 文本（`text/plain; version=0.0.4; charset=utf-8`）。
- **单飞合并（Single-Flight）**：缓存过期期间的并发 `/metrics` 请求挂入 `self.metrics_flight.waiters`，仅发出一次 `rpc.call_timeout(".main", metrics_timeout_ticks, "metrics", { timeout_ticks = metrics_timeout_ticks })`（默认 `500` ticks = 5s，内外超时一致透传），完成后一次性唤醒全部等待协程共享结果；采集失败返回 `503`。
- 底座 `Node:metrics` 并行采集本节点全部已注册服务（自动跳过发起方 `.admin` 防止自调用死锁），并输出底座通用 `skynet_service_*` 指标与业务服务 `metrics(service_label)` 指标。

### 6.2 业务层 O(1) 指标清单与标签基数约束

所有业务指标在热路径仅做 O(1) 内存计数，`metrics()` 钩子绝不让出；**全部标签严格限定在有限集合内，严禁使用 `player_id`、`account`、`session_id` 或 `ip` 等无界高基数字段作标签**：

| 来源服务 | 指标名 | 类型 | 标签（有界） | 说明 |
| --- | --- | --- | --- | --- |
| `ws_gate` | `gate_connections_active` | gauge | `service` | 当前活跃 WebSocket 连接数 |
| `ws_gate` | `gate_frames_in_total` | counter | `service` | 累计接收客户端 WebSocket 帧数 |
| `ws_gate` | `gate_frames_out_total` | counter | `service` | 累计发出服务端 WebSocket 帧数 |
| `ws_gate` | `gate_kicks_total` | counter | `service`, `reason` | 按 `ErrorCode` 名称分桶的累计踢人次数 |
| `ws_gate` | `gate_errors_total` | counter | `service`, `code` | 按 `ErrorCode` 名称分桶的网关错误响应次数 |
| `login` | `login_requests_total` | counter | `service`, `status` | 登录处理累计次数（`status` 仅 `"ok"` / `"fail"`） |
| `agent` | `agent_players_online` | gauge | `service` | 当前在线玩家数 |
| `agent` | `agent_players_loaded` | gauge | `service` | 当前内存常驻玩家数（含宽限期） |
| `agent` | `agent_requests_total` | counter | `service`, `msg` | 按已注册 `*Req` 名称或 `"__unknown__"` 分桶的请求总数 |
| `agent` | `agent_request_errors_total` | counter | `service`, `msg`, `code` | 按消息名与 `ErrorCode` 名称分桶的失败请求数 |
| `agent` | `agent_request_duration_seconds_sum` | counter | `service`, `msg` | 按消息名累计的请求处理耗时（秒） |
| `agent` | `agent_pushes_total` | counter | `service` | 本 `agent` 累计下发推送帧数 |
| `agent` | `agent_saves_total` | counter | `service`, `status` | 玩家存盘尝试次数（`status` 仅 `"ok"` / `"fail"`） |
| `uuid_mgr` | `uuid_allocated_total` / `uuid_rpc_calls_total` / `uuid_node_fix_id` | counter / gauge | `service` | 节点累计发号数、`alloc_range` RPC 次数与当前节点 16 位固定编号 |
| `mail` | `mail_sent_total` / `mail_claimed_total` | counter | `service` | 个人邮件累计创建数与原子领取数 |
| `alert` | `alert_received_total` / `alert_sent_total` / `alert_suppressed_total` | counter | `service`, `reason` | 告警接收、去重发送与按 `dedup`/`rate` 抑制计数 |
| `http_client` | `http_client_inflight` / `http_client_requests_total` / `http_client_errors_total` | gauge / counter | `service` | 出站 HTTP 当前并发在途数、累计请求数与失败数 |
