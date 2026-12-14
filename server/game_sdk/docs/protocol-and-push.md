# 协议编解码、路由推送与网关接入

本手册说明 `game_sdk` 的协议与路由推送能力（`game.protocol`、`game.error`、`game.route`、`game.push`、`game.player_call`），以及 `gate` 节点（`ws_gate` + `gate.session`）的连接管理、限流防护与跨节点保活机制。客户端视角的二进制线协议契约详见 [proto/README.md](../../../proto/README.md)。

<a id="ready-flow"></a>
## 完整登录的就绪流程（已定设计，尚未实现）

客户端需要先用 `LoginRes` 初始化模块。提前到达的业务推送会访问尚未建立的客户端状态，因此服务器以 `ReadyReq` 作为允许同步业务数据的信号。客户端无需缓存初始化期间的业务消息。

| 阶段 | 客户端 | 游戏服 |
| --- | --- | --- |
| 登录 | 发送 `LoginReq`，收到 `LoginRes` 后使用必要信息初始化模块 | 鉴权、绑定会话、返回必要信息。连接已建立，业务上尚未上线 |
| 等待就绪 | 初始化完成后必须发 `ReadyReq` | 不计在线，不发布在线路由，不下发业务推送，不入待发队列或回放环，不消耗业务 `sid`。鉴权结果、心跳和踢人等控制消息仍可送达 |
| 全量同步 | Ready 后按模块拉取全量数据。服务器主动同步的模块接收全量推送 | 校验当前会话，按玩家串行处理 Ready，切换上线只做一次。每次 Ready 都可重新生成当前全量数据 |
| 增量 | 以全量结果覆盖本地状态，再应用后续变更 | 各模块先发送当前完整状态，再发送其后的增量，避免增量抢在对应全量之前 |

- **就绪前丢弃的是通知**。邮件、奖励、跨天和其他持久状态照常处理，Ready 全量按最新状态生成。不得把重要事实只存于待发送消息中。未收到 Ready 时保持未上线，沿用连接清理机制，不增加专门的兜底推送或催发任务。
- **重复 Ready 可重入**。全量同步可反复执行，不能重复计在线、注册监听、创建定时器、扣款、发奖或重复结算。把首次上线动作与可重复的全量同步分开。已上线会话再次 Ready 不清空现有序号。
- **重连单独处理**。已就绪会话保留 `ReconnectRes` 先于回放、回放先于新增量的顺序。未就绪即断线时建议重新完整登录。完整登录不再需要缓存初始化期业务推送。移除共用的 `AuthFrameCollector` 或 `pending_deliver` 前，需验证重连期间并发推送仍然有序。
- **验收**覆盖初始化期间收到广播和邮件、重复 Ready、未就绪断线、全量与增量交错以及已上线重连补帧。无需为客户端跳过必经步骤设计自动修复流程。

## 能力与源码入口（当前实现）

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 16B 固定二进制帧头与 Protobuf 单次编解码 | `require("game.protocol")` | [protocol.lua](../src/lualib/game/protocol.lua) |
| Protobuf `ErrorCode` 枚举同步与致命踢出判定 | `require("game.error")` | [error.lua](../src/lualib/game/error.lua) |
| 玩家虚拟槽位确定性路由与拓扑哈希 | `require("game.route")` | [route.lua](../src/lualib/game/route.lua) |
| 单推、分组批推、全服广播与踢下线 | `require("game.push")` | [push.lua](../src/lualib/game/push.lua) |
| 跨玩家同步/异步模块调用与同玩家自调用死锁守卫 | `require("game.player_call")` | [player_call.lua](../src/lualib/game/player_call.lua) |
| 网关单连接会话状态机与单调 `session_id` | `require("gate.session")` | [session.lua](../../gate/src/lualib/gate/session.lua) |
| WebSocket 接入、限流、真实 IP 与 `gate ↔ game` 探活 | `ws_gate` 服务 | [ws_gate/init.lua](../../gate/src/service/ws_gate/init.lua) |

---

## 一、16B 固定帧头、`game.protocol` 与 `game.error`

- **启动加载顺序**：节点 `main.lua` 先调用 `helper.protobuf.load(config.protocol.schema_dir)` 加载 `proto/schema.proto`；随后每个使用协议的服务在 `init()` 中按序调用：
  1. `helper.protobuf.attach()`（接入 `main` 持有的只读全局 schema）
  2. `game.protocol.attach()`（扫描全部顶层 `.game.<MessageName>`，建立双向名称/ID 索引、校验 `*Req` 必配 `*Res`、断言 FNV-1a 哈希非 `0` 且无冲突）
  3. `game.error.attach()`（扫描 `.game.ErrorCode`，动态缓存 `by_name`/`by_code`/`fatal_kicks`，断言 `OK == 0`）
- **帧头格式（`>I4I4I4i4`）**：`id`（uint32）、`seq`（uint32）、`sid`（uint32）、`code`（int32），共 16 字节。
  - `code == 0`：尾部为裸 Protobuf 字节；`code ~= 0`：尾部为裸 UTF-8 调试错误文本。
  - 便捷编码接口：`encode_frame`、`encode_request`、`encode_response`、`encode_push`、`encode_error`。
  - 解码接口 `decode_frame(bytes)` 面向不可信网络输入，遇非字符串或短于 16 字节时安全返回 `nil, err` 而不抛错。
- **错误码读取（`game.error`）**：
  - 通过元表 `__index` 访问全大写常量（如 `game_error.SESSION_EXPIRED`、`game_error.DEMO_INVALID_TEXT`），通过 `game_error.name(code)` 反查枚举名（未知码统一返回 `"UNKNOWN"`，便于 Prometheus 有限基数打标）。
  - `game_error.is_fatal_kick(reason)` 判定是否属于致命踢出（`KICK_DUPLICATE_LOGIN`、`KICK_BANNED`、`KICK_ADMIN`、`KICK_PROTOCOL_ERROR`）。

---

## 二、虚拟槽位确定性路由（`game.route`）

玩家无需全局中心路由表即可由任意服务确定性定位其唯一归属的 `(game_node, agent_service, agent_index)`：

```lua
local game_node, agent_service, agent_idx = route.locate(player_id, topology)
```

- **槽位映射公式**：
  - 总槽位数 `total_slots = #topology.game_nodes * topology.agents_per_game`
  - `slot = hash.fnv1a32(player_id) % total_slots`
  - `node_idx = slot // topology.agents_per_game + 1`
  - `agent_idx = slot % topology.agents_per_game + 1`
  - 返回 `topology.game_nodes[node_idx]`、`"agent_" .. agent_idx`、`agent_idx`。
- **拓扑一致性校验（`topology_hash`）**：
  - `route.topology_hash(topology)` 对 `table.concat(topology.game_nodes, ",") .. "|" .. tostring(topology.agents_per_game)` 计算 FNV-1a 32 位哈希并格式化为 8 位小写十六进制字符串（`%08x`）。
  - `ws_gate` 每次向各 `game` 节点的 `@login` 发送 `ping` 心跳时附带本地 `topology_hash`，`login` 比对不一致时返回 `topology_match = false`，`ws_gate` 立即打印告警日志、标记该节点 `topology_mismatch = true` / `healthy = false`、踢出该节点既有在线会话并阻断后续转发与跨节点新绑定；同时 `login` 向 `agent` 转发登录/重连时附带 `topology_hash` 进行节点间互检，防止双边拓扑漂移引发分裂路由。

---

## 三、推送通道与下行微批（`game.push`）

任何业务服务（如 `login`、未来玩法/排行榜/活动服务）向玩家发推送或踢人时，统一经 `game.push` 路由到玩家所属 `agent`，**严禁**绕过 `agent` 直接向 `@gate` 发帧：

- **`push.to_player(player_id, msg_name, body, opts?)`**：校验 `protocol.is_push(msg_name)`，编码一次 Protobuf `payload`，路由到目标 `.agent_N`（本节点）或 `{ node, service = "@agent_N" }`（跨节点），异步 `rpc.send(..., "push", player_id, msg_id, payload)`。
- **`push.to_players(player_ids, msg_name, body, opts?)`**：仅编码一次 `payload`，自动对 `player_ids` 去重并按目标 `(game_node, agent_idx)` 分组，对每个目标发送一次 `push_many`。
- **`push.broadcast(msg_name, body, opts?)`**：仅编码一次 `payload`，扇出到拓扑中所有 `game_nodes` 的全部 `agent_1..N`（命令 `broadcast`）。
- **`push.kick(player_id, reason, fatal?, message?, opts?)`**：当 `fatal` 为 `nil` 时自动按 `game_error.is_fatal_kick(reason)` 推导，再路由发送 `kick` 至目标 `agent`。
- **与 `agent` 微批协同**：
  - `agent` 收到推送后在玩家串行队列内调用 `player:send_raw_push`，统一分配单调 `sid` 并写入断线重连回放环（在线或宽限期玩家均可接收并入环）。
  - 下行帧进入按 `(gate_node, gate_service, gate_boot)` 分桶的 `outbox` 微批缓冲区：累计达 `OUTBOX_FLUSH_BYTES = 32768` 立即发送，否则在当前事件循环通过单次 `skynet.fork` 合并打包为一条 `@gate:deliver` 集群消息。
  - `agent:send_kick` 在发出 `@gate:kick` 前先冲刷同一网关桶的 `outbox`，保证前置响应/推送不会被踢人帧超车。
- **架构红线**：直接向 `@gate` 发送 `deliver` / `kick` 仅允许存在于 `server/game/src/service/agent/` 与 `server/game/src/lualib/player/`（不含 `player/modules/` 业务玩家模块）；其余代码必须调用 `game.push` 或玩家模块自身的 `self:send()`。

---

## 四、跨玩家模块调用与自调用死锁守卫（`game.player_call`）

当一个服务或玩家模块需要触发另一位在线玩家的模块逻辑时，目标模块在 `commands = { cmd_name = "method_name" }` 注册命令，调用方通过 `game.player_call` 路由到对应 `agent` 的 `player_cmd`：

- **`player_call.send(player_id, module_name, cmd_name, args?, opts?)`**：非阻塞异步发送，可在任意玩家处理器内安全调用（包括发给自己），返回 `base_error`。**玩家互发消息（如 `demo.lua` 的 `on_notice`）优先使用 `send`，天然杜绝双向互调死锁。**
- **`player_call.call(player_id, module_name, cmd_name, args?, opts?)`**：同步等待返回 `(ok_code, result_or_err)`（支持 `opts.timeout_ticks`；RPC 超时转译为 `ErrorCode.SERVER_BUSY`，目标离线返回 `ErrorCode.NOT_ONLINE`）。
- **同玩家同步自调用死锁守卫**：
  - `agent` 在进入玩家串行队列处理请求、定时器、`player_cmd`、`player_gm` 与登录/重连钩子时，通过 `<close>` 守卫登记 `player_call.set_current_player(pid)`（存储在弱键表 `active_players[coroutine.running()]` 中）。
  - 若玩家协程内对**自身**发起同步 `player_call.call(pid, ...)`，因当前协程正持有该 `pid` 的 `keyed_queue` 锁，等待必定死锁；`player_call.call` 会立即 `error()` 阻断。
  - 离线奖励和结算发奖走[普通邮件](gameplay-core.md)，与玩家档绑定的发信在对应存档成功后只尝试一次。静默变更走 [game.inbox](datatable-and-inbox.md#inbox)。网关发包微批与邮件无关。

---

## 五、`ws_gate` 会话生命周期、安全防护与 `gate_boot` 隔离

`server/gate` 是唯一允许引用 `http.websocket` 的业务节点，核心逻辑由 [session.lua](../../gate/src/lualib/gate/session.lua) 与 [ws_gate/init.lua](../../gate/src/service/ws_gate/init.lua) 承担：

### 5.1 会话状态机与单调 `session_id`

- 每个连接建连时分配进程内单调递增的 `session_id`（`Session._state.next_session_id` 热修保活），**绝不直接拿操作系统会复用的 `fd` 当会话标识**，彻底消除 fd ABA 串流风险。
- 状态转换：`connected` → `authing`（`begin_auth`）→ `online`（`bind_online`）→ `closed`（幂等 `mark_closed`）；任何认证失败回退到 `connected` 时均轮换 `session_id`（`cancel_auth` 保留原 `connected_at`），防止迟到帧串号或同连接重试自踢。
- **`authing` 暂存与唯一结果返回路径**：`agent` 在登录/重连 RPC 返回值内直接携带控制帧（`LoginRes` / `ReconnectRes`）及有上限的初始/回放帧（默认 512 KiB，超限溢流走 `deliver`）；网关在 `authing` 态收到 `deliver` 仅入有上限的 `pending_deliver` 暂存队列（默认 256 KiB，超限锁存溢出位维持严格 FIFO 前缀）而不直接写套接字，待鉴权 RPC 确认成功后先切换 `online` 并按“控制帧/初始帧 → 暂存推送”顺序写出，失败或超时则丢弃暂存队列并轮换 `session_id`，确保同一登录请求绝不产生成功帧与错误帧矛盾。**当前实现的容量限制**：`on_login` 同步首推总量应控制在 RPC 采集上限（512 KiB）以内，海量列表数据（如大背包、邮件列表、排行榜）应改为客户端登录后按需分页拉取，避免超过网关暂存与回放环容量导致反复丢帧重登。
- **写出失败主动断连**：`ws_gate` 在 `deliver` 或鉴权成功写出帧时若 `websocket.write` 返回失败，立即清理会话、通知 `agent` 解绑并异步关闭套接字，避免静默丢帧后继续写出后续帧造成客户端状态失步。
- **在线心跳透传**：未登录连接的 `PingReq` 由 `ws_gate` 本地回复（`head_sid = 0`）；进入 `online` 态后，`PingReq` 直接转发给目标 `agent`，由 `agent` 刷新玩家活跃租约并返回携带 `head_sid = player.head_sid` 的 `PingRes(sid=0)`，供客户端及时发现尾帧丢失。
- **断线通知仅为可选优化**：客户端关闭连接或鉴权中段断连时，`ws_gate` 尽力向目标 `agent` 发送 `disconnect` 以便尽快解绑会话；即使通知因网络故障或进程崩溃丢失，`agent` 侧单一活动租约也会在 `session_timeout_sec` 后自动回收，不依赖断线通知必达。

### 5.2 FIFO 保序、限流与慢消费者保护

- **严格 FIFO**：`_on_message` 直接在单连接 WebSocket 读协程中按序执行，**严禁**逐帧 `skynet.fork` 破坏客户端上行保序。
- **全量防护配置**（默认见 [gate/etc/cfg/common.lua](../../gate/etc/cfg/common.lua)，环境变量覆盖见 [gate/etc/cfg/schema.lua](../../gate/etc/cfg/schema.lua)）：
  - `max_connections = 4096`（含 `active_count + pending_count`，超限对未 `socket.start` 的连接调用 `socket.close_fd` 零泄漏拒绝）；`max_connections_per_ip = 256`（单 IP 并发连接上限，`0` 为不限制）
  - `max_frame_bytes = 65536`（Skynet 上限 256 KiB）
  - `rate_capacity = 30`、`rate_per_sec = 15`（单连接 `TokenBucket`，覆盖含 `PingReq` 与 WebSocket 原生 `ping` 帧在内的全部请求；连续限流达 `max_violations` 次将踢出）
  - `max_violations = 5`（非二进制帧、超长帧、短帧、`seq <= 0`、`code ~= 0`、未知请求、非法 `PingReq`/`LoginReq`/`ReconnectReq`、鉴权拒绝与 WS `ping` 洪泛均累加，达阈值触发 `KICK_PROTOCOL_ERROR` 致命踢出）
  - `login_timeout_sec = 10`、`idle_timeout_sec = 60`（1 秒定时扫描清理，触发 `KICK_IDLE_TIMEOUT` 可重连踢出）
  - **慢消费者保护**：收到 Skynet `websocket` 的 `warning` 写缓冲积压回调时，立即调用 `socket.shutdown(fd)` 并按 `KICK_SLOW_CONSUMER` 清理断开，且所有异步断连均附带 1 秒 `socket.shutdown` 超时兜底，避免半开连接永久阻塞 `socket.close`（参见底座 [SB-002](../../skynet_base/LESSONS.md#sb-002)）。
- **真实客户端 IP 解析**：`gate.ws.trust_proxy` 默认 `false`（直接取对端 TCP 地址，防止客户端伪造头）；仅当位于受控反向代理后显式开启 `trust_proxy = true` 时，才按 `X-Real-IP` → `X-Forwarded-For` 最右侧代理追加段提取并校验合法 IP。

### 5.3 `gate_boot` 隔离与 `gate ↔ game` 健康探测

- `ws_gate` 启动时用 CSPRNG 生成进程唯一 `boot_id`（`crypto.random_hex(16)`）；`game` 节点由 `game.server_meta.init()` 生成进程级共享 `game_boot` 写入 `datacenter`，`login` 与所有 `agent` 启动时强断言同源读取。`ws_gate` 鉴权完成时强校验返回的 `game_boot` 并严格按**实际归属节点**比对（支持多 `game` 节点健康转交登录而不误踢）；若发现与本地探活缓存不一致，踢出本次会话并立即异步单飞探活刷新目标节点的 `game_boot`，缩短重启后的过渡窗口。
- `ws_gate` 发给 `game` 的所有消息（`login`、`reconnect`、`client`、`disconnect`、`ping`）均携带 `(gate_node, gate_service, gate_boot, session_id)`；`agent` 回传的 `deliver`/`kick` 必须携带对应 `gate_boot`。
- **重启隔离与集群重连（SB-002）**：若 `gate` 崩溃重启，`session_id` 从 `1` 重新计数，但新实例拥有全新 `boot_id`：
  - 旧 `agent` 在途延迟发往旧 `gate_boot` 的 `deliver`/`kick` 会被新 `ws_gate` 因 `gate_boot ~= self.boot_id` 直接静默丢弃，**绝不会串流到新玩家连接**。
  - `ws_gate` 启动后立即异步首探，并按 `ping_interval_sec = 5` 向各 `game` 节点的 `@login` 探活：
    - `login` 发现同一网关的 `gate_boot` 变更或长时间静默恢复时，仅异步单飞刷新对应网关集群通道（`nodes.reconnect` + `network_rpc.invalidate`），不维护网关黑名单或向 `agent` 广播断线。
    - `ws_gate` 连续探活失败达 `fail_threshold = 3` 时标记目标 `game` 节点不健康（新登录避开该节点）并异步单飞重连（普通心跳抖动不批量踢出既有连接，单次 `ping` 超时不提前拆断健康集群连接）；收到 `topology_match == false` 时独立标记 `topology_mismatch = true`、立即向该节点既有连接发送 `KickPush(KICK_SERVER_RESTARTED, fatal=false)` 并拦截在线转发与跨节点新绑定；观测到 `game_boot` 变更（确认目标 `game` 已重启）时，向绑定该节点的在线连接发送 `KickPush(KICK_SERVER_RESTARTED, fatal=false)` 引导客户端重登。
- **优雅停机**：`Gate:close()` 停止监听与定时器、释放 pending fd，向全部活跃连接发送 `KickPush(KICK_GATE_SHUTDOWN, fatal=false)` 并尽力通知 `agent` 解绑会话。
