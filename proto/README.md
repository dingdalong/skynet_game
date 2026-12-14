# 客户端与服务端通信协议契约（`proto/`）

本目录是客户端与服务端共享的 Protobuf 协议唯一真源，入口文件为 [schema.proto](schema.proto)。服务端由 `helper.protobuf.load` 加载并由 [protocol.lua](../server/game_sdk/src/lualib/game/protocol.lua) 与 [error.lua](../server/game_sdk/src/lualib/game/error.lua) 在启动期建立路由与错误码索引。

完整登录统一采用 [Ready 就绪流程](../server/game_sdk/docs/protocol-and-push.md#ready-flow)：客户端先发 `LoginReq` 并依据 `LoginRes` 初始化模块，完成后发送 `ReadyReq` 触发全量同步，再接收并处理后续增量。

---

## 一、WebSocket 传输与握手约束

- **默认地址**：`ws://<host>:19100/ws`（路径由 `gate.ws.path` 配置，须严格匹配，不带路径前缀容错）。
- **仅接受 Binary 帧**：所有协议消息必须以 WebSocket `binary` 帧收发；发送 `text` 等非二进制帧会收到 `ErrorCode.BAD_REQUEST (400)` 并累计协议违规次数（默认达 `max_violations = 5` 触发 `KICK_PROTOCOL_ERROR` 断连）。
- **单帧大小上限**：受 `gate.ws.max_frame_bytes` 限制（默认 `65536` 字节，Skynet WebSocket 帧硬上限 `256 KiB`）；超限返回 `ErrorCode.PAYLOAD_TOO_LARGE (413)` 并计一次协议违规。
- **心跳、断连探测与超时**：
  - 建连后须在 `login_timeout_sec`（默认 `10s`）内完成 `LoginReq` 或 `ReconnectReq`；未登录阶段的 `PingReq` 由 `gate` 本地回复（`head_sid = 0`）。
  - 登录进入在线态后，`PingReq` 由 `gate` 转发至 `agent` 处理并返回 `PingRes(sid = 0, head_sid = 当前服务端已发追踪帧最大序号)`，同时刷新网关连接空闲超时（`gate.ws.idle_timeout_sec`，默认 `60s`）与服务端玩家会话租约（`game.session_timeout_sec`，默认 `300s`）。
  - **客户端心跳与主动重连规则**：
    - 在线期间建议按固定周期（如每 `10~15s`）发送一次 `PingReq`（注意 `PingReq` 同样计入单连接令牌桶限流，默认容量 `30`、速率 `15/s`）。
    - **连续 3 个心跳周期未收到 `PingRes`**（例如弱网假死、TCP 半开或网关与逻辑服间网络抖动），或**在线态收到 `PingRes.head_sid > 0` 且 `PingRes.head_sid ~= last_sid`**（说明末尾批次下行帧丢失或序列号已回绕），客户端应**主动断开当前 WebSocket 连接**，新建连接并携带连续确认的 `last_sid` 发送 `ReconnectReq` 恢复会话；重连时**可以且允许切换至任意一台健康网关节点**，服务端 `agent` 会无缝接管内存中的玩家对象并补发断线期间遗漏帧。
    - 若在线连接上收到 `ErrorCode.SESSION_EXPIRED (410)`（例如逻辑服重启或会话租约已到期），客户端须**主动关闭旧连接**（已登录连接在同一 WS 上直接重发 `LoginReq` 会被网关拒绝），清空 `resume_token` / `last_sid` 后重建连接发起 `LoginReq`。
- **Skynet `http/websocket.lua` 的 `Sec-WebSocket-Protocol` 怪癖**：
  - Skynet 内置 `http.websocket` 服务端要求 `Sec-WebSocket-Version: 13`。
  - 若客户端在握手请求中携带了 `Sec-WebSocket-Protocol` 请求头，Skynet 源码会强制检查其中必须包含 `"chat"`，否则直接拒绝握手并返回 HTTP `400 Sec-WebSocket-Protocol need include chat`。
  - **客户端接入约定**：**省略 `Sec-WebSocket-Protocol` 头**（推荐），或显式传入 `"chat"`；**严禁**将自定义子协议名或鉴权 Token 放入 `Sec-WebSocket-Protocol`。

---

## 二、16 字节固定大端二进制帧头

每条 WebSocket 二进制消息采用**固定 16 字节大端二进制帧头 + 裸尾部载荷**，**零嵌套 Protobuf**（单帧只做一次 Protobuf 编解码）：

```text
 0               4               8               12              16
 +---------------+---------------+---------------+---------------+----------------------+
 |  id (uint32)  |  seq (uint32) |  sid (uint32) | code (int32)  | tail (0..N bytes)    |
 +---------------+---------------+---------------+---------------+----------------------+
                       Lua string.pack 格式：">I4I4I4i4"
```

| 字段 | 偏移 | 类型（大端） | 语义 |
| --- | --- | --- | --- |
| `id` | `0..3` | `uint32` (`I4`) | 消息 ID，取 `"game.<MessageName>"` 的 FNV-1a 32 位哈希；部分框架/网关级错误帧可为 `0` |
| `seq` | `4..7` | `uint32` (`I4`) | 客户端请求匹配号：上行请求须 `>= 1`；响应/错误帧原样回显；服务端主动推送固定为 `0` |
| `sid` | `8..11` | `uint32` (`I4`) | 服务端每会话单调递增下行序列号（`1..0xFFFFFFFF`）；控制帧与未入回放环帧固定为 `0` |
| `code` | `12..15` | `int32` (`i4`) | `ErrorCode` 数值；`0` 表示成功，非 `0` 表示错误 |
| `tail` | `16..end` | `bytes` | 载荷尾部，语义完全由 `code` 决定（见下文） |

**尾部载荷规则（`code == 0` vs `code ~= 0`）**：

- **`code == 0`**：`tail` 为 `id` 对应消息的**裸 Protobuf 编码字节**（proto3 全默认值消息允许为 0 字节空串）。
- **`code ~= 0`**：`tail` 为**裸 UTF-8 调试错误文本**（非 Protobuf！），客户端按 `code` 处理错误逻辑并仅将 `tail` 用于日志或调试提示，**严禁**把非零 `code` 的 `tail` 交给 Protobuf 解码。错误帧的 `id` 可能为对应 `*Res` 的消息 ID（如 `EchoRes`、`GmRes`），也可能为 `0`（如网关校验失败或会话过期）。

---

## 三、消息命名、配对与 FNV-1a 32 位 ID 规则

- **协议入口**：[schema.proto](schema.proto) 通过 `import public` 汇总全部模块文件（当前为 [system.proto](system.proto) 与 [demo.proto](demo.proto)），统一归属 `package game;`。
- **顶层消息命名约定**（服务端 `protocol.attach()` 仅扫描 `.game.<MessageName>` 顶层消息）：
  - **`*Req`**：客户端上行请求消息；**必须存在同名配对的 `*Res` 消息**（例如 `EchoReq` ↔ `EchoRes`），缺失会在服务启动时直接断言失败。
  - **`*Res`**：服务端对 `*Req` 的响应消息。
  - **`*Push`**：服务端主动下行推送消息（帧头 `seq = 0`）。
  - **非上述后缀的消息**（如 `ClientInfo`）：仅作嵌套子结构使用，不参与消息路由。
- **系统保留请求**：`PingReq`、`LoginReq`、`ReadyReq`、`ReconnectReq`、`GmReq` 由框架层统一处理，业务玩家模块禁止注册覆盖。
- **FNV-1a 32 位消息 ID 计算规则**：
  - 输入字符串固定为规范名 `"game.<MessageName>"`（**不含前导点 `.`**，例如 `"game.EchoReq"`）。
  - 参数：初始值 `offset_basis = 0x811c9dc5`（`2166136261`），素数 `prime = 0x01000193`（`16777619`），逐字节异或再乘素数并截断至无符号 32 位整数：

```text
hash = 0x811c9dc5
for byte in utf8_bytes("game." + MessageName):
    hash = ((hash XOR byte) * 0x01000193) & 0xFFFFFFFF
```

  - 哈希结果禁止为 `0`，且不同消息之间不允许哈希冲突；服务端在启动期 `protocol.attach()` 时自动全量校验。

---

## 四、`ErrorCode` 唯一真源与 `KickPush` 分类

全部错误码统一定义在 [system.proto](system.proto) 的 `enum ErrorCode` 中，服务端通过 [error.lua](../server/game_sdk/src/lualib/game/error.lua) 在运行期从已加载的 `.game.ErrorCode` 直接读取，零手工双份维护。

### 4.1 号段与完整枚举表

| 号段 | 枚举名 | 数值 | 说明与客户端建议动作 |
| --- | --- | --- | --- |
| 成功 | `OK` | `0` | 请求成功，`tail` 为 Protobuf 响应体 |
| 框架 `400..503` | `BAD_REQUEST` | `400` | 非法帧、非二进制帧、`seq == 0`、参数错误或 Protobuf 解码失败 |
| 框架 `400..503` | `UNAUTHORIZED` | `401` | 未登录发送业务请求，或登录凭据校验失败 |
| 框架 `400..503` | `FORBIDDEN` | `403` | 无权限操作（如未授权客户端调用 `GmReq` 或生产环境禁用的操作） |
| 框架 `400..503` | `NOT_FOUND` | `404` | 未注册的消息 ID、未知 GM 命令或目标记录不存在 |
| 框架 `400..503` | `SESSION_EXPIRED` | `410` | 重连会话过期、令牌无效、`last_sid` 越界/回放环断档或在线会话已失效；**须清空重连态退回 `LoginReq`（若当前连接处于已登录态须先断开旧 WS 再重建连接）** |
| 框架 `400..503` | `PAYLOAD_TOO_LARGE` | `413` | 单帧总长度超过 `gate.ws.max_frame_bytes` |
| 框架 `400..503` | `RATE_LIMITED` | `429` | 触发网关单连接令牌桶限流，应放缓发送频率 |
| 框架 `400..503` | `INTERNAL_ERROR` | `500` | 服务端内部异常或数据库读写失败 |
| 框架 `400..503` | `SERVER_BUSY` | `503` | 逻辑节点不可用、登录限流、达到在线上限或节点正在关服，可退避重试 |
| 状态 `1001..1005` | `BUSY` | `1001` | 同账号/同玩家正在执行登录、重连或卸载过渡，**可短退避后重试** |
| 状态 `1001..1005` | `VERSION_TOO_OLD` | `1002` | `LoginReq.client_version` 低于服务端 `min_client_version`，须提示强更 |
| 状态 `1001..1005` | `BANNED` | `1003` | 账号处于封禁期内，拒绝登录 |
| 状态 `1001..1005` | `MAINTENANCE` | `1004` | 服务器处于维护模式且账号不在白名单/非 GM |
| 状态 `1001..1005` | `NOT_ONLINE` | `1005` | 内部跨玩家调用或玩家级 GM 目标不在线 |
| 踢下线 `4001+` | `KICK_DUPLICATE_LOGIN` | `4001` | **致命**：账号在另一连接登录或重连顶号 |
| 踢下线 `4001+` | `KICK_SERVER_SHUTDOWN` | `4002` | 可重连：逻辑服正在优雅停机 |
| 踢下线 `4001+` | `KICK_GATE_SHUTDOWN` | `4003` | 可重连：网关节点正在停机 |
| 踢下线 `4001+` | `KICK_SERVER_RESTARTED` | `4004` | 可重连：所属逻辑服已重启 |
| 踢下线 `4001+` | `KICK_BANNED` | `4005` | **致命**：在线期间被封禁 |
| 踢下线 `4001+` | `KICK_ADMIN` | `4006` | **致命**：管理员强制踢下线 |
| 踢下线 `4001+` | `KICK_IDLE_TIMEOUT` | `4007` | 可重连：未登录超时或在线空闲超时 |
| 踢下线 `4001+` | `KICK_PROTOCOL_ERROR` | `4008` | **致命**：协议违规次数达到上限 |
| 踢下线 `4001+` | `KICK_SLOW_CONSUMER` | `4009` | 可重连：客户端接收过慢导致网关写缓冲积压 |
| 业务 `10000+` | `DEMO_INVALID_TEXT` | `10001` | 示例业务错误：回声/通知文本为空或超过 1024 字节（新业务错误按模块分段在此号段末尾追加） |

### 4.2 `KickPush`：致命踢出 vs 可重连踢出

服务端踢人前会尽力发送一条 `KickPush { int32 reason; bool fatal; string message; }`（`seq = 0, sid = 0`），随后关闭 WebSocket 连接：

- **`fatal == true`**（默认对应 `KICK_DUPLICATE_LOGIN`、`KICK_BANNED`、`KICK_ADMIN`、`KICK_PROTOCOL_ERROR`）：
  - 服务端令牌失效机制分场景生效：`KICK_BANNED` 与 `KICK_ADMIN` 由 `agent` 主动清除 `resume_token` 阻止重连绕过；`KICK_DUPLICATE_LOGIN` 由新会话在 `agent` 轮换 `resume_token` 使旧连接令牌失效；`KICK_PROTOCOL_ERROR` 由 `ws_gate` 本地踢断并向 `agent` 发送 `disconnect`（不清除 `agent` 侧 `resume_token`）。
  - 无论何种 `fatal == true` 踢出，客户端都**不得自动重连**，应清空本地会话并回到登录界面或向用户展示 `message`。
- **`fatal == false`**（对应 `KICK_SERVER_SHUTDOWN`、`KICK_GATE_SHUTDOWN`、`KICK_SERVER_RESTARTED`、`KICK_IDLE_TIMEOUT`、`KICK_SLOW_CONSUMER`）：
  - 客户端可按指数退避策略重新建立 WebSocket，先尝试 `ReconnectReq`（若遇 `SESSION_EXPIRED` 则自动降级为 `LoginReq`）。

---

## 五、`seq`、`sid`、断线重连流程与上行幂等指引

### 5.1 `seq` 与 `sid` 语义

- **`seq`（上行匹配号）**：由客户端单连接内递增分配（必须为 `uint32` 正整数 `>= 1`），用于将收到的响应/错误帧与在途请求关联；所有服务端 `*Push` 帧均带 `seq = 0`。
- **`sid`（下行序列号）**：由 `agent` 为每个已登录玩家单调递增分配（`1..0xFFFFFFFF`）。
  - 凡登录/重连之后的业务响应、业务错误帧与所有业务 `*Push` 均携带 `sid > 0` 并写入玩家回放环（默认最多 `128` 帧且总字节 `<= 256 KiB`）。
  - 控制帧（`PingRes`、`LoginRes`、`ReadyRes`、`ReconnectRes`、`KickPush`）、未就绪拒绝帧及网关直接返回的错误帧携带 `sid = 0`，不写入回放环。
  - 若极长会话触及 `0xFFFFFFFF` 上限，服务端清空回放环并将 `sid` 回绕至 `1`，跨界重连时安全返回 `SESSION_EXPIRED` 退回完整登录。
- 客户端在单次登录会话中必须将 **`last_sid` 维护为连续处理成功的最大序号**（忽略 `sid == 0` 的控制帧；发起新的 `LoginReq` 前将 `last_sid` 归零），严禁简单取 `max(last_sid, frame.sid)`：
  - 期望的下一条追踪帧序号为 `expected_sid = (last_sid == 0xFFFFFFFF) ? 1 : (last_sid + 1)`。
  - 收到 `frame.sid == expected_sid`：按序应用该帧，再将 `last_sid` 推进为 `frame.sid`。
  - 收到 `frame.sid <= last_sid`（未发生回绕）：属于重复帧，直接幂等忽略。
  - 收到 `frame.sid ~= expected_sid`（发现中间跳号缺帧）：**立即暂停应用该帧及后续业务帧，切勿推进 `last_sid`**，主动关闭当前 WebSocket 连接并以当前 `last_sid` 发起 `ReconnectReq` 补帧（若超出回放环窗口收到 `410 SESSION_EXPIRED`，退回完整 `LoginReq`）。
  - **尾帧丢失检测（`PingRes.head_sid` vs `ReconnectRes.head_sid`）**：
    - **`PingRes.head_sid` / `ReadyRes.head_sid`**：由 `agent` 与业务帧在同一 FIFO 通道按序发出，表示**在本条响应之前已经全部发出完毕的追踪帧上限**（未登录或未就绪前固定为 `0`）。客户端处于在线态时，若收到 `PingRes.head_sid > 0` 且 `PingRes.head_sid ~= last_sid`，即说明此前有尾帧丢失（或已跨 `0xFFFFFFFF` 回绕），应立即断开连接并以当前 `last_sid` 发起 `ReconnectReq`。
    - **`ReconnectRes.head_sid`**：表示**即将紧随 `ReconnectRes` 之后按序补发完毕的追踪帧上限**（帧在 `ReconnectRes` 之后到达），仅用于告知本次补帧目标水位，勿与 `PingRes.head_sid` 混淆。

### 5.2 登录与断线重连流程

```mermaid
sequenceDiagram
    participant C as 客户端
    participant G as gate (ws_gate)
    participant A as game (login / agent)
    C->>G: WebSocket Connect /ws (省略 Sec-WebSocket-Protocol 或 "chat")
    C->>G: LoginReq(token, client_version, client_info) [seq=1]
    G->>A: login RPC (携带剩余时间预算)
    A-->>G: login RPC 返回结果 + LoginRes [seq=1, sid=0]（仅鉴权态 authed，不计在线、不推业务、不占 sid）
    G-->>C: 写出 LoginRes（客户端依据必要信息初始化模块；期间心跳与踢人仍可用）
    C->>G: ReadyReq [seq=2]（可重入）
    G->>A: client(ReadyReq)
    A-->>G: 首次在 authed 执行一次性初始化(on_login) -> 切 online -> 全量同步推送(on_ready, sid=1..N) -> ReadyRes(head_sid=N) [seq=2, sid=0]
    G-->>C: 全量推送 -> ReadyRes -> 客户端拉取其余模块全量并处理后续增量
    Note over C,A: 已就绪会话断线 / 连续 3 次无 PingRes / 收到跳号 sid / PingRes.head_sid ~= last_sid -> 主动断连；租约期(默认 300s)内推送继续入回放环（未就绪断线退回完整 LoginReq）
    C->>G: 新建 WebSocket（可换任意网关），发送 ReconnectReq(player_id, resume_token, last_sid) [seq=1]
    G->>A: reconnect RPC (携带剩余时间预算)
    alt 租约期内 + token 匹配 + last_sid 未越界且未断档
        A-->>G: reconnect RPC 返回结果 + ReconnectRes(head_sid) [sid=0] + 重放帧 (sid > last_sid)
        G-->>C: 确认鉴权成功后按序写出 ReconnectRes -> 重放帧 -> 暂存后续推送（客户端连续推进 last_sid）
    else 租约已过期 / 节点重启 / token 失效 / last_sid 断档或越界
        A-->>G: ErrorCode.SESSION_EXPIRED (410) [seq=1, sid=0]
        G-->>C: 错误帧 -> 客户端清空 resume_token/last_sid，回退发送 LoginReq
    end
```

- **客户端心跳探活与跨网关重连**：客户端在线期间按周期发 `PingReq`；只要**连续 3 个心跳周期未收到 `PingRes`**，即判定当前链路异常，主动关闭当前 WebSocket 并按退避策略重连（可切换到任意一台健康网关）发送 `ReconnectReq`。无论旧网关是否存活、旧断线通知是否到达，只要仍在 `game.session_timeout_sec`（默认 `300s`）租约期内，目标 `agent` 都会直接接管玩家对象、顶掉旧绑定并按 `last_sid` 补帧。
- 每次重连成功后服务端都会**轮换** `resume_token`（64 字符十六进制串，由 32 字节随机数十六进制编码生成），旧 `resume_token` 立即失效；客户端必须持久化覆盖最新的 `resume_token`。
- 若 4G/WiFi 切换或跨网关重连时旧连接尚未断开，服务端会向旧连接发送 `KickPush(KICK_DUPLICATE_LOGIN, fatal=true)` 并无缝绑定新连接。
- 若登录或重连收到 `ErrorCode.BUSY (1001)`，表示服务端正在处理同一账号/玩家的过渡态（加载、重连或卸载），客户端等待短暂随机退避（如 `100~300ms`）后重试即可。

### 5.3 上行不去重与幂等性指引

- 下行回放环（`sid`）保证了**服务端到客户端**在会话租约期内的可靠补帧；但服务端**不对客户端上行 `seq` 做跨连接去重缓存**。
- 当客户端发送某条业务请求后在收到 `*Res` 前发生断线，重连后无法仅靠传输层判断该请求是否已执行完毕：
  - **只读查询或天然幂等操作**（如拉取列表、设置目标状态）：重连后直接重发即可。
  - **非幂等写操作**（如扣除道具、发奖领取、商城下单）：协议层应携带业务幂等键（如 `client_req_id`）或在重连后先校验服务端权威状态，避免无条件重发造成重复扣费或重复执行。

---

## 相关文档

- 协议入口与定义：[schema.proto](schema.proto) · [system.proto](system.proto) · [demo.proto](demo.proto)
- 服务端协议编解码、路由、推送与网关实现：[protocol-and-push.md](../server/game_sdk/docs/protocol-and-push.md)
