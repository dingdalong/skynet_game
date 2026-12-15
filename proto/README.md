# 客户端与服务端通信协议契约（`proto/`）

本目录是客户端与服务端共享的 Protobuf 协议唯一真源，入口文件为 [schema.proto](schema.proto)。服务端由 `helper.protobuf.load` 加载并由 [protocol.lua](../server/game_sdk/src/lualib/game/protocol.lua) 与 [error.lua](../server/game_sdk/src/lualib/game/error.lua) 在启动期建立路由与错误码索引。

完整登录统一采用 [Ready 就绪流程](../server/game_sdk/docs/protocol-and-push.md#ready-flow)：客户端先发 `LoginReq` 并依据 `LoginRes` 初始化模块，完成后发送 `ReadyReq` 触发全量同步，再接收并处理后续增量。

> 服务端端口、超时、单帧大小上限、令牌桶速率与回放环容量等具体默认配置不在此重复维护，统一以 [gate/etc/cfg/common.lua](../server/gate/etc/cfg/common.lua) 与 [game/etc/cfg/common.lua](../server/game/etc/cfg/common.lua) 为准。

---

## 一、WebSocket 传输与握手约束

- **路径严格匹配**：客户端连接路径必须与网关 `gate.ws.path` 配置完全一致，不提供路径前缀容错。
- **仅接受 Binary 帧**：所有协议消息必须以 WebSocket `binary` 帧收发；发送非二进制帧会收到 `BAD_REQUEST` 并计入协议违规，累计达上限触发致命踢出（`KICK_PROTOCOL_ERROR`）。
- **上行大小限制**：超过 Skynet WebSocket 的 `256 KiB` 硬上限可能直接断连。网关收到的二进制消息若超过 `gate.ws.max_frame_bytes`，返回 `PAYLOAD_TOO_LARGE` 并计违规。
- **心跳、断连探测与重连边界**：
  - 建连后须在登录超时前完成 `LoginReq` 或 `ReconnectReq`；未登录阶段的 `PingReq` 由网关本地回复（`head_sid = 0`）。
  - 在线态 `PingReq` 经网关透传至 `agent`，同时刷新网关连接空闲超时与逻辑服玩家会话租约，返回 `PingRes(sid = 0, head_sid = 当前已发追踪帧最大序号)`。
  - **主动重连条件**：在线期间建议固定周期发 `PingReq`（计入单连接限流）；若**连续 3 个心跳周期未收到 `PingRes`**，或**在线态收到 `PingRes.head_sid > 0` 且 `PingRes.head_sid ~= last_sid`**，客户端应主动断开当前 WebSocket，新建连接（可切换至任意健康网关）携带连续确认的 `last_sid` 发 `ReconnectReq`。
  - **会话失效退回登录**：若在线连接收到 `SESSION_EXPIRED`，须**主动关闭旧连接**（已登录连接在同一 WS 上直接重发 `LoginReq` 会被拒绝），清空 `resume_token` / `last_sid` 后重建连接发起 `LoginReq`。
- **Skynet `Sec-WebSocket-Protocol` 怪癖**：
  - Skynet 内置 `http.websocket` 要求 `Sec-WebSocket-Version: 13`；若握手头携带了 `Sec-WebSocket-Protocol`，Skynet 源码会强制要求其中包含 `"chat"`，否则直接返回 HTTP `400`。
  - **客户端约定**：**省略 `Sec-WebSocket-Protocol` 头**（推荐）或显式传入 `"chat"`；**严禁**将自定义子协议名或鉴权 Token 放入该请求头。

---

## 二、16 字节固定大端二进制帧头

每条 WebSocket 二进制消息采用**固定 16 字节大端帧头 + 裸尾部载荷**，**零嵌套 Protobuf**（单帧仅一次 Protobuf 编解码）：

```text
 0               4               8               12              16
 +---------------+---------------+---------------+---------------+----------------------+
 |  id (uint32)  |  seq (uint32) |  sid (uint32) | code (int32)  | tail (0..N bytes)    |
 +---------------+---------------+---------------+---------------+----------------------+
                       Lua string.pack 格式：">I4I4I4i4"
```

| 字段 | 类型（大端） | 语义 |
| --- | --- | --- |
| `id` | `uint32` (`I4`) | 消息 ID，取 `"game.<MessageName>"` 的 FNV-1a 32 位哈希；网关/框架级错误帧可为 `0` |
| `seq` | `uint32` (`I4`) | 上行请求号须 `>= 1`。响应和错误帧回显有效请求号，网关未取得有效请求号时用 `0`。主动推送固定为 `0` |
| `sid` | `uint32` (`I4`) | 会话内下行追踪序号（`1..0xFFFFFFFF`），不追踪的帧为 `0` |
| `code` | `int32` (`i4`) | `ErrorCode` 数值；`0` 表示成功，非 `0` 表示错误 |
| `tail` | `bytes` | 载荷尾部，语义完全由 `code` 决定 |

**尾部载荷规则（`code == 0` vs `code ~= 0`）**：

- **`code == 0`**：`tail` 为 `id` 对应消息的**裸 Protobuf 编码字节**（proto3 全默认值允许为 0 字节空串）。
- **`code ~= 0`**：`tail` 为**裸 UTF-8 调试错误文本（非 Protobuf）**；客户端按 `code` 走错误处理逻辑，仅将 `tail` 用于日志或调试提示，**严禁**交给 Protobuf 解码。错误帧的 `id` 可能为对应 `*Res` 的消息 ID，也可能为 `0`。

---

## 三、消息命名、配对与 FNV-1a 32 位 ID 规则

- **协议入口**：[schema.proto](schema.proto) 通过 `import public` 汇总全部 `.proto` 文件，统一归属 `package game;`。
- **顶层消息命名约定**（启动期 `protocol.attach()` 仅扫描顶层 `.game.<MessageName>`）：
  - **`*Req` / `*Res`**：启动时只检查每个请求是否有同名响应（如 `EchoReq` → `EchoRes`），缺少响应则启动失败。
  - **`*Push`**：服务端主动推送消息（帧头 `seq = 0`）。
  - **非上述后缀**：仅作嵌套子结构，不参与消息路由。
- **系统保留请求**：`PingReq`、`LoginReq`、`ReadyReq`、`ReconnectReq`、`GmReq` 由框架层统一处理，业务玩家模块禁止覆盖。
- **FNV-1a 32 位消息 ID 计算规则**：
  - 输入为规范名 `"game.<MessageName>"`（不含前导 `.`，例如 `"game.EchoReq"`）；初始值 `0x811c9dc5`、素数 `0x01000193`，逐字节异或再乘素数并截断至无符号 32 位整数：

```text
hash = 0x811c9dc5
for byte in utf8_bytes("game." + MessageName):
    hash = ((hash XOR byte) * 0x01000193) & 0xFFFFFFFF
```

  - 哈希值禁止为 `0` 且不允许碰撞，启动期全量校验。

---

## 四、`ErrorCode` 号段规划与 `KickPush` 分类

全部错误码唯一定义在 [system.proto](system.proto) 的 `enum ErrorCode` 中，服务端运行期经 [error.lua](../server/game_sdk/src/lualib/game/error.lua) 动态读取，文档不手工维护完整枚举副本。

| 号段 | 归属与客户端通用处理原则 |
| --- | --- |
| `0` | `OK`：成功，`tail` 为 Protobuf 响应体 |
| `400..503` | 协议/接入与框架级错误（非法帧、未鉴权、限流、超限、服务忙等）；遇 `SESSION_EXPIRED` 须断旧连并清空重连态退回 `LoginReq`，遇 `SERVER_BUSY` 可退避重试 |
| `1001..1005` | 登录与会话状态错误（过渡态忙 `BUSY` 可短退避重试；版本过低提示强更；封禁/维护阻断登录） |
| `4001+` | 踢下线原因码，配合 `KickPush.fatal` 区分是否允许自动重连 |
| `10000+` | 业务模块错误码，按模块分段在末尾追加 |

### `KickPush`：致命踢出 vs 可重连踢出

服务端踢人前尽力下发 `KickPush { reason, fatal, message }`（`seq = 0, sid = 0`），随后关闭连接：

- **`fatal == true`**（账号顶号、封禁、管理踢出、协议违规等，准确集合以 [error.lua](../server/game_sdk/src/lualib/game/error.lua) 为准）：客户端**不得自动重连**，须清空本地会话并回到登录界面或展示 `message`。
- **`fatal == false`**（节点停机/重启、空闲超时、慢消费者等）：客户端可按指数退避重建 WebSocket，先尝试 `ReconnectReq`，遇 `SESSION_EXPIRED` 自动降级为完整 `LoginReq`。

---

## 五、`seq`、`sid`、登录重连流程与上行幂等指引

### 5.1 `seq`、`sid` 与 `last_sid` 推进契约

- **`seq`**：客户端单连接内正整数递增分配，用于关联在途请求与响应；`*Push` 固定为 `0`。
- **`sid`**：就绪后的业务响应、业务错误和业务推送携带递增的 `sid > 0`。控制帧（`PingRes`/`LoginRes`/`ReadyRes`/`ReconnectRes`/`KickPush`）、未就绪拒绝帧和网关错误帧用 `sid = 0`，不入环。
- **回放窗口**：回放环受帧数和总字节数限制。单帧超过整环字节上限时仍推进 `sid`，但清空回放环且不保留该帧。`sid` 从 `0xFFFFFFFF` 回绕到 `1` 时也清空旧帧。
- **连续推进 `last_sid`（严禁取 `max`）**：
  - 每次新 `LoginReq` 前归零 `last_sid`，忽略 `sid == 0` 的控制帧；期望序号 `expected_sid = (last_sid == 0xFFFFFFFF) ? 1 : (last_sid + 1)`。
  - `frame.sid == expected_sid`：按序应用并推进 `last_sid`；`frame.sid <= last_sid`（未回绕）：幂等忽略重复帧；**出现跳号缺帧**：立即停止应用并保持原 `last_sid`，主动断连发 `ReconnectReq` 补帧。
- **区分两类 `head_sid`**：
  - **`PingRes.head_sid` / `ReadyRes.head_sid`**：与业务帧同通道 FIFO 发出，表示**此前已全部发出的追踪帧上限**（未就绪前为 `0`）；在线态若 `PingRes.head_sid > 0` 且不等于 `last_sid`，即判定尾帧丢失，立即断连重连。
  - **`ReconnectRes.head_sid`**：表示**紧随 `ReconnectRes` 之后即将补发完毕的目标水位**，勿与 `PingRes.head_sid` 混淆。

### 5.2 登录与断线重连时序

```mermaid
sequenceDiagram
    participant C as 客户端
    participant G as gate (ws_gate)
    participant A as game (login / agent)
    C->>G: WebSocket Connect (省略 Sec-WebSocket-Protocol 或 "chat")
    C->>G: LoginReq [seq=1]
    G->>A: login RPC
    A-->>G: LoginRes [seq=1, sid=0]（authed 态：不计在线、不推业务、不占 sid）
    G-->>C: LoginRes（客户端初始化模块；心跳与踢人仍可用）
    C->>G: ReadyReq [seq=2]（可重入）
    G->>A: client(ReadyReq)
    A-->>G: 首次在 authed 执行 on_login -> 切 online -> on_ready 全量推送(sid=1..N) -> ReadyRes(head_sid=N) [sid=0]
    G-->>C: 全量推送 -> ReadyRes -> 客户端拉取其余全量并应用增量
    Note over C,A: 已就绪会话断线 / 连续 3 次无 PingRes / 跳号 / head_sid 失配 -> 断连换任意健康网关重连（未就绪断线退回 LoginReq）
    C->>G: 新建 WS，发送 ReconnectReq(player_id, resume_token, last_sid) [seq=1]
    G->>A: reconnect RPC
    alt 租约期内 + token 匹配 + last_sid 未越界且未断档
        A-->>G: ReconnectRes(head_sid) [sid=0] + 重放帧 (sid > last_sid)
        G-->>C: 按序写出 ReconnectRes -> 重放帧 -> 暂存并发推送
    else 租约过期 / 节点重启 / token 失效 / 回放断档
        A-->>G: SESSION_EXPIRED [seq=1, sid=0]
        G-->>C: 错误帧 -> 清空重连态，退回完整 LoginReq
    end
```

- 每次重连成功后服务端轮换 `resume_token`，旧令牌立即失效，客户端须持久化覆盖最新值；跨网关或切网重连顶掉旧连接时会向旧连接下发致命 `KICK_DUPLICATE_LOGIN`。
- 登录或重连返回 `BUSY` 表示同账号/玩家正处加载、重连或卸载过渡态，客户端短退避后重试即可。

### 5.3 上行不去重与幂等性指引

- 下行补帧要求租约有效且缺失帧仍在回放窗口内。断档或跨回绕边界重连时，收到 `SESSION_EXPIRED` 须退回完整登录。服务端**不对上行 `seq` 做跨连接去重**。
- 业务请求在收到 `*Res` 前断线时：只读查询或天然幂等操作可直接重发；非幂等写操作（扣费、领奖、下单等）须由业务协议携带幂等键或在重连后以服务端权威状态为准，避免无条件重发造成重复执行。

---

## 相关文档

- 协议定义真源：[schema.proto](schema.proto) · [system.proto](system.proto) · [demo.proto](demo.proto)
- 服务端协议、路由、推送与网关设计：[protocol-and-push.md](../server/game_sdk/docs/protocol-and-push.md)
