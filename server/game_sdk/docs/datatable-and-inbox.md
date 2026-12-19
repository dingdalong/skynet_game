# 配表热重载（`game.datatable`）与离线收件箱（`game.inbox`）

本手册说明跨服务零拷贝只读配表的加载、沙箱校验与热重载模式（`game.datatable`），以及面向静默离线变更的至多一次收件箱模型（`game.inbox` + `pending_ops`）。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 沙箱配表加载、`sharetable` 共享与 `multicast` 局部热载 | `require("game.datatable")` | [datatable.lua](../src/lualib/game/datatable.lua) |
| 静默离线变更幂等投递、原子认领、终态标记与滞留查询 | `require("game.inbox")` | [inbox.lua](../src/lualib/game/inbox.lua) |
| `pending_ops` 索引与 TTL 声明 | `database.game` 服务 | [database/game.lua](../src/service/database/game.lua) |
| 示例纯 Lua 共享配表 | `data/demo.lua` | [data/demo.lua](../../../data/demo.lua) |
| 示例配表校验器与二级索引构建 | `require("datacheck.demo")` | [datacheck/demo.lua](../../game/src/lualib/datacheck/demo.lua) |

---

## 一、配表热重载（`game.datatable`）

### 1.1 `sharetable` + `multicast` + `datacenter` 协同流程

```mermaid
flowchart LR
    MAIN["game/main.lua"] -- "1. load_dir()" --> ST["skynet.sharetable"]
    MAIN -- "2. 创建组播并登记频道" --> DC["skynet.datacenter"]
    SVC["业务服务（首次 get 自动订阅，agent 显式 attach 挂回调）"] -- "3. 订阅热更频道" --> MC["skynet.multicast 订阅"]
    GM["POST /gm/reload_data"] -- "4. datatable.reload()" --> ST
    GM -- "5. publish({ names })" --> MC
    MC -- "6. state.cache[name] = nil" --> SVC
    SVC -- "7. 下次 get(name) 按需 query" --> ST
```

业务服务首次调用 `datatable.get()` 且 `datacenter` 已有频道时自动完成组播订阅（并发协程等待首个订阅结束再查表，避免漏掉热更通知），需要自定义重载回调的服务（如 `agent`）照旧在 `init()` 中显式调用 `datatable.attach(cb)`；服务在 `close()` 中调用 `datatable.detach()` 退订并清理本地缓存（退订后不再自动重订）。

### 1.2 为什么用 `io.open + load` 而非 `loadfile`

Skynet 开启 `codecache` 时，`loadfile(path)` 会按路径缓存已编译字节码，导致磁盘配表更新后热载仍读到旧内容。因此 `game.datatable` 显式采用 `io.open` 读全文配合 `load(source, "@" .. path, "t", {})`：

- **绕过 `codecache`**：保证每次热重载读到磁盘最新源码；
- **纯文本 + 空环境沙箱**：`"t"` 拒绝预编译字节码，`{}` 空环境禁止配表访问 `os`、`io`、`skynet` 等运行态全局。

### 1.3 两段式跨表校验与发布边界

- 启动加载（`load_dir`）与按需局部重载（`reload`）共用同一套两段式流水线，零热更特判：
  1. **Pass 1**：将本批原始表读入临时暂存表；
  2. **Pass 2**：调用各表对应 `datacheck.<name>(data, get_table)` 完成合法性校验与二次处理（如构建二级索引或预计算掉落整数前缀和）。`get_table(other)` 优先取本批暂存新表（带互引用破环保护），否则读取当前线上版本。
- **局部重载与依赖复检**：局部重载时仅拿下游表的**当前线上版本**复检依赖，绝不误把磁盘未上线改动带上线，仅在下游二次处理结果变化时级联发布。
- **整批校验，逐表发布**：`reload` 通过 `skynet.queue` 串行执行。本节点任一表解析或校验失败，整批不发布、不发组播。通过后逐表写入 `sharetable`，各服务和节点不保证同时切换版本。

### 1.4 为什么采用惰性 `nil` 失效而非 `sharetable.update`

收到热载组播时，服务只将本 VM `state.cache[name]` 置空，等下次 `datatable.get(name)` 再按需 `sharetable.query`：

- 在途协程已取得的旧表不会被原地改写，后续读取可能拿到新版本。
- 组播回调按表名使缓存失效，避免各服务在同一 tick 集中重建表。
- **铁律红线**：正因为旧表引用不会被原地更新，**业务代码严禁将 `datatable.get(name)` 的返回表或子条目缓存在模块 upvalue、对象字段或长期状态中**，每次使用必须即时调用 `datatable.get(name)`。

---

<a id="inbox"></a>

## 二、离线静默变更收件箱（`game.inbox` + `pending_ops`）

需要静默生效的离线变更通过 `game.inbox` 写入 MongoDB `pending_ops`，采用**至多一次原子认领（`pending → claimed → done | failed`）**，记录仅由基于真实墙钟 `bson.date` 的 TTL 索引自动清理（完整索引与默认批次/TTL 参数见 `database/game.lua` 与 `inbox.lua`）。

> **通道分工**：离线奖励与活动/排行发奖走[普通邮件](gameplay-core.md)，绑定玩家档的发信与背包溢出在对应存档成功后只尝试一次；禁止用 `game.inbox` 替代普通邮件重投。

```mermaid
sequenceDiagram
    participant S as 投递方 (GM / 后台 / 跨服)
    participant DB as .database (pending_ops / players)
    participant A as 目标 agent (Player)
    S->>DB: inbox.enqueue(pid, op) [$setOnInsert status="pending"]
    S--)A: wake_inbox(pid) [仅新建或仍为 pending 时唤醒]
    Note over A: authed/online/grace 可唤醒消费，离线时等下次完整登录处理首批
    A->>DB: inbox.claim_batch(pid) [find_and_modify pending -> claimed]
    DB-->>A: ops[] (status="claimed")
    A->>A: 按模块序调用 mod:on_inbox(op) + 写审计日志
    alt 无人认领或抛错（毒消息）
        A->>DB: inbox.mark_failed(op_id, err) [claimed -> failed]
    else 应用成功（记入 claimed_inbox_ids）
        A->>DB: 立刻异步存盘并等待落库确认
        DB-->>A: 落库成功
        A->>DB: inbox.mark_done(done_ids) [claimed -> done]
    end
```

### 关键边界与崩溃语义

1. **幂等投递与有限窗口**：`op.id` 映射为文档 `_id` 并通过 `$setOnInsert` 初始化 `status = "pending"`；同一 `op.id` 在原文档 TTL 存活期间不会重复创建。跨 TTL 或异步资产变更仍须依赖业务源头与落库侧持久化凭证防重。
2. **消费时机**：完整登录在发 `LoginRes` 前只同步处理首批，满批后由 `wake_inbox` 异步续批。`ReadyReq` 和重连不等待收件箱排空。若登录因关服或超时中止，先处理已认领条目并尝试落盘。
3. **毒消息隔离**：无模块认领或 `on_inbox` 抛错的条目已被原子翻出 `pending`，异步标记为 `failed` 并留痕告警，绝不堵死队头。
4. **立即落盘与终态解耦**：应用成功后立刻 `skynet.fork` 触发异步存盘；玩家档落盘即认定存档成功，随后批量 `mark_done`（并核对实际更新条数）。
   - **`claim` 前崩溃**：仍为 `pending`，下次上线继续消费；
   - **认领后、存档前崩溃或确认超时未知**：停留在 `claimed` 不再自动重领（确认超时记 `inbox_save_unknown` 审计与告警），通过只读 `POST /gm/inbox_stuck` 排查并结合存档/业务记录人工核实；
   - **存档后、`mark_done` 失败或崩溃**：玩家档已生效且条目绝不重复应用，记录 `inbox_done_failed` 审计与告警交人工核实，**不阻断正常存档、改名、发信或玩家卸载**。
