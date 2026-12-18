# 协议编解码、路由推送与网关接入

本手册说明 `game_sdk` 的协议与路由推送边界（`game.protocol`、`game.error`、`game.route`、`game.push`、`game.player_call`），以及 `gate` 节点（`ws_gate` + `gate.session`）的连接管理、防护模式与跨节点重启隔离。客户端线协议契约见 [proto/README.md](../../../proto/README.md)，网关具体配置默认值见 [gate/etc/cfg/common.lua](../../gate/etc/cfg/common.lua) 与 [schema.lua](../../gate/etc/cfg/schema.lua)。

<a id="ready-flow"></a>
## 完整登录的就绪流程

客户端需要先用 `LoginRes` 初始化模块。提前到达的业务推送会访问尚未建立的客户端状态，因此服务器以 `ReadyReq` 作为允许同步业务数据的信号，客户端无需缓存初始化期间的业务消息。

| 阶段 | 客户端 | 游戏服 |
| --- | --- | --- |
| 登录 | 发 `LoginReq`，收到 `LoginRes` 后初始化模块 | 鉴权、绑定会话、返回必要信息。连接已建立，业务上尚未上线 |
| 等待就绪 | 初始化完成后发 `ReadyReq` | 不计在线、不下发业务推送、不入回放环、不占业务 `sid`。心跳与踢人等控制帧仍可用 |
| 全量同步 | Ready 后拉取模块全量并接收主动全量推送 | 校验会话，按玩家串行处理：首次在 `authed` 态执行一次性 `on_login`，随后切 `online` 再执行可重入 `on_ready` |
| 增量 | 以全量覆盖本地状态，再应用后续变更 | 各模块先发当前完整状态，再发其后增量，避免增量抢在对应全量之前 |

- **就绪前丢弃的是通知**：邮件、奖励、跨天等持久状态照常处理，Ready 全量按最新状态生成，不得把重要事实只存于待发消息中。未收到 Ready 保持未上线，由连接与租约超时自然清理，不额外建催发或兜底推送任务。
- **重复 Ready 可重入**：首次一次性初始化（`on_login`）与可重复全量同步（`on_ready`）严格分离；已上线再次 Ready 不重复计在线、注册监听、建定时器或触发一次性业务，也不清空现有 `sid`。
- **重连单独处理**：仅已就绪会话支持 `ReconnectReq`，保持 `ReconnectRes → 回放帧 → 并发新增量` 严格有序；未就绪断线直接退回完整 `LoginReq`。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 16B 固定二进制帧头与 Protobuf 单次编解码 | `require("game.protocol")` | [protocol.lua](../src/lualib/game/protocol.lua) |
| Protobuf `ErrorCode` 枚举同步与致命踢出判定 | `require("game.error")` | [error.lua](../src/lualib/game/error.lua) |
| 玩家虚拟槽位确定性路由与拓扑哈希 | `require("game.route")` | [route.lua](../src/lualib/game/route.lua) |
| 单推、分组批推、全服广播与踢下线 | `require("game.push")` | [push.lua](../src/lualib/game/push.lua) |
| 跨玩家同步/异步模块调用与自调用死锁守卫 | `require("game.player_call")` | [player_call.lua](../src/lualib/game/player_call.lua) |
| 网关单连接会话状态机与单调 `session_id` | `require("gate.session")` | [session.lua](../../gate/src/lualib/gate/session.lua) |
| WebSocket 接入、限流防护与 `gate ↔ game` 探活 | `ws_gate` 服务 | [ws_gate/init.lua](../../gate/src/service/ws_gate/init.lua) |

---

## 一、协议与错误码装载顺序（`game.protocol` / `game.error`）

- **启动顺序**：节点 `main.lua` 先调用 `helper.protobuf.load` 加载 `proto/schema.proto`；随后每个使用协议的服务在 `init()` 中按序执行 `helper.protobuf.attach()` → `game.protocol.attach()` → `game.error.attach()`。
- **启动期强断言**：`protocol.attach()` 扫描顶层 `.game.<MessageName>`，强制校验 `*Req` 必配同名 `*Res`、FNV-1a 哈希非 `0` 且零碰撞；`error.attach()` 直接从 `.game.ErrorCode` 同步错误码并判定致命踢出集合，杜绝手工双份维护。
- **边界防护**：`decode_frame` 面向不可信网络输入，非法类型或不足 16 字节安全返回 `nil, err` 而不抛错；`error.name(code)` 对未知码返回 `"UNKNOWN"`，保证指标标签基数有界。

---

## 二、确定性路由与拓扑一致校验（`game.route`）

- 任意服务无需全局路由表即可通过 `route.locate(player_id, topology)` 按 `FNV-1a(player_id)` 映射到唯一归属 `(game_node, agent_service, agent_idx)`。
- **防分裂路由（`topology_hash`）**：`ws_gate` 向各 `game` 节点 `@login` 探活及 `login` 向 `agent` 转发登录/重连时均携带拓扑哈希；一旦比对不一致，`ws_gate` 立即告警、标该节点失配并踢出其既有会话、阻断转发与新绑定，避免多节点视图漂移造成双活。

---

## 三、推送通道与跨玩家调用（`game.push` / `game.player_call`）

- **通道隔离红线**：直接向 `@gate` 发送 `deliver`/`kick` 仅允许存在于 `server/game/src/service/agent/` 与 `server/game/src/lualib/player/`（不含 `player/modules/`）。其余业务服务统一通过 `game.push`（`to_player` / `to_players` / `broadcast` / `kick`）一次编码并按目标分组路由到 `agent`；玩家模块内直接调用 `self:send()`。
- **下行微批与保序**：`agent` 为追踪帧分配 `sid` 并更新有界回放环，按 `(gate_node, gate_service, gate_boot)` 分桶微批发送。发 `@gate:kick` 前先冲刷同桶缓冲，保证此前的响应和推送先发出。
- **跨玩家模块调用（`game.player_call`）**：
  - 优先使用非阻塞 `player_call.send`（如玩家互发通知），天然杜绝双向互调死锁；确需返回值时才使用同步 `player_call.call`。
  - **同玩家自调用死锁守卫**：`agent` 进入玩家串行队列时以 `<close>` 守卫登记当前协程所属 `player_id`；若玩家协程内对自身发起同步 `player_call.call`，立即抛错阻断同队列死锁。
  - 离线奖励与结算发奖走[普通邮件](gameplay-core.md)，静默离线变更走 [game.inbox](datatable-and-inbox.md#inbox)。

---

## 四、`ws_gate` 连接安全、`session_id` 与重启隔离

`server/gate` 是唯一允许引用 `http.websocket` 的节点，核心设计遵循四条经验：

1. **单调 `session_id` 防 fd ABA 串流**：绝不以操作系统会复用的 `fd` 作为会话标识；每次认证失败回退至 `connected` 时轮换 `session_id`，防止迟到帧串号或重试自踢。
2. **严格 FIFO 与重连保序**：单连接上行消息在 WebSocket 读协程内按序执行，严禁逐帧 `skynet.fork` 破坏保序。已就绪重连期间，网关对并发到达的 `deliver` 走有界暂存队列，待鉴权确认后按“控制帧/回放帧 → 暂存推送”顺序写出，写出失败立即主动断连并通知解绑，防止静默丢帧导致客户端状态失步。
3. **连接防护与慢消费者保护**：网关实施总连接上限、单 IP 上限、单连接令牌桶（覆盖含 `PingReq` 与原生 WS `ping`）、协议违规累计致命踢出与登录/空闲超时扫描；收到写缓冲积压 `warning` 时立即 `socket.shutdown` 按 `KICK_SLOW_CONSUMER` 清理，且异步断连带超时兜底规避半开阻塞（见底座 [SB-002](../../skynet_base/LESSONS.md#sb-002)）；真实 IP 默认取对端 TCP 地址，仅显式启用 `trust_proxy` 时解析反代头：存在 `X-Forwarded-For` 时只采信最右一段（经字符集与长度过滤并兼容剥离 IPv6 方括号，非法或为空时直接退回 TCP 对端地址，绝不向左回退或回退 `X-Real-IP`），仅在无 `X-Forwarded-For` 时回退 `X-Real-IP`，防止客户端伪造来源 IP。
4. **`gate_boot` / `game_boot` 重启隔离**：
   - `ws_gate` 与 `game` 节点（由 `game.server_meta` 写入 `datacenter`）各自持有进程唯一 `boot_id`。发往旧 `gate_boot` 的迟到 `deliver`/`kick` 会被新网关直接丢弃，绝不串流新玩家。
   - `ws_gate` 周期探活各 `game` 节点：连续失败达阈值标记不健康并单飞重连（普通抖动不批量踢既有连接）；观测到 `game_boot` 变更或 `topology_mismatch` 时向绑定该节点的在线连接发送可重连 `KICK_SERVER_RESTARTED`。
   - 断线通知只是加速释放的可选优化，即使丢失也由 `agent` 侧活动租约到期自动回收；`Gate:close()` 停服时主动下发 `KICK_GATE_SHUTDOWN` 并通知解绑。
