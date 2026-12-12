# 配表热重载（`game.datatable`）与离线收件箱（`game.inbox`）

本手册说明跨服务零拷贝共享只读配表的加载、沙箱校验与热重载机制（`game.datatable`），以及面向离线/跨服可靠送达的幂等收件箱模型（`game.inbox` + `pending_ops`）。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 沙箱配表加载、`sharetable` 共享与 `multicast` 热重载 | `require("game.datatable")` | [datatable.lua](../src/lualib/game/datatable.lua) |
| 离线/延迟操作幂等投递、原子认领、终态标记与滞留查询 | `require("game.inbox")` | [inbox.lua](../src/lualib/game/inbox.lua) |
| `pending_ops` 复合索引与 TTL 自动过期索引声明 | `database.game` 服务 | [database/game.lua](../src/service/database/game.lua) |
| 示例纯 Lua 共享配表 | `data/demo.lua` | [data/demo.lua](../../../data/demo.lua) |
| 示例配表校验器与 `by_code` 二级索引构建 | `require("datacheck.demo")` | [datacheck/demo.lua](../../game/src/lualib/datacheck/demo.lua) |

---

## 一、配表热重载（`game.datatable`）

### 1.1 `sharetable` + `multicast` + `datacenter` 协同机制

```mermaid
flowchart LR
    MAIN["game/main.lua"] -- "1. load_dir(config.data.dir)" --> ST["skynet.sharetable"]
    MAIN -- "2. 创建组播并登记 channel_id" --> DC["skynet.datacenter (game, datatable_channel)"]
    SVC["login / agent_1..N"] -- "3. init(): datatable.attach()" --> MC["skynet.multicast 订阅"]
    GM["POST /gm/reload_data"] -- "4. datatable.reload()" --> ST
    GM -- "5. publish({ names })" --> MC
    MC -- "6. state.cache[name] = nil" --> SVC
    SVC -- "7. 下次 get(name) 按需 query" --> ST
```

- **启动期**：`game/src/main.lua` 调用 `datatable.load_dir(config.data.dir)`，扫描目录下全部合法标识符命名的 `*.lua` 配表（`^[%a_][%w_]*%.lua$`），全部加载校验后写入 `skynet.sharetable`，创建 `skynet.multicast` 频道并将频道 ID 写入 `datacenter.set("game", "datatable_channel", channel_id)`。
- **服务接入与退出**：所有消费配表的服务在 `init()` 调用 `datatable.attach(on_reload?)` 订阅频道，在 `close()` 调用 `datatable.detach()` 退订并清空本 VM 缓存。

### 1.2 为何使用 `io.open + load` 而非 `loadfile`

Skynet 开启 `codecache` 时，`loadfile(path)` 会按文件路径缓存已编译字节码，导致磁盘配表更新后热重载仍执行旧文件。`game.datatable` 显式采用：

```lua
local file <close>, open_err = io.open(path, "rb")
local source = file:read("a")
local chunk = load(source, "@" .. path, "t", {})
```

- **绕过 `codecache`**：每次热重载稳定读取磁盘最新源码。
- **纯文本 + 空环境沙箱**：`"t"` 拒绝加载预编译二进制字节码，`{}` 空环境彻底禁止配表脚本访问 `os`、`io`、`skynet` 或任何运行态全局。

### 1.3 两段式跨表校验（All-or-Nothing）与二级索引变换

- `load_dir` 与局部 `reload(dir, names)` 共用同一套两段式流水线（零热更特判）：
  1. **Pass 1**：先将本批所有目标原始表读入临时 `raw_staged`；
  2. **Pass 2**：对每张表调用 `datacheck.<name>(data, get_table)`（可导出校验函数、`.check(data, get_table)` 或 `.<name>(data, get_table)`，见 [datacheck/demo.lua](../../game/src/lualib/datacheck/demo.lua)），其中 `get_table(other)` 优先取本批已校验/暂存的新表（按需懒校验并带互引用破环保护），否则读取已上线的 `DataTable.get(other)`：
     - 校验失败：直接 `assert`/`error`，或返回 `false, err` / `nil, err`。
     - 变换数据：返回新的 `table` 时将直接以该变换后的表发布进 `sharetable`（例如保留 `[id]` 主索引同时构建 `by_code` 二级索引或预计算掉落整数前缀和）。注意主索引与二级索引条目须分别 `table.deep_copy`，避免共享子表别名。
- **全有或全无（All-or-Nothing）**：**只要任意一张表解析或校验失败，`reload` 零写入 `sharetable`、不发组播，并返回 `nil, err`**，在线运行数据毫发无损。
- `reload` 内部走 `skynet.queue` 串行执行，防止并发调用 `reload_data` 交错写表。

### 1.4 惰性 `nil` 缓存失效 vs `sharetable.update` 的取舍

收到热重载组播通知时，`DataTable._on_multicast` **仅置空本服务的 `state.cache[name] = nil`**，等待业务下次调用 `datatable.get(name)` 时再按需 `sharetable.query(name)` 获取最新只读视图，而非在广播瞬间对全服务就地调用 `sharetable.update`：

- **无撕裂**：某个在途请求协程若前半段已经读出旧表，处理完当前请求前看到的仍是完整一致的快照，不会被半路原地篡改字段。
- **无尖峰**：组播回调 O(1) 仅做表键置空，不引起成百上千服务在同一 tick 集中反序列化或重建表。
- **代价与红线**：正是因为旧表引用不会被原地覆写，**业务代码严禁将 `datatable.get(name)` 返回的表或其中子条目缓存在模块 upvalue、`self` 字段或长期状态中**；每次使用必须即时调用 `datatable.get(name)`（命中本 VM `state.cache` 时仅一次表查找，开销可忽略）。

---

<a id="inbox"></a>

## 二、离线/延迟操作收件箱（`game.inbox` + `pending_ops`）

当业务操作**需要静默离线送达（无论目标玩家在线、宽限期还是离线）**时，严禁只用 `game.push` 或 `player_call.send`（离线会丢），统一通过 `game.inbox` 写入 MongoDB `pending_ops` 集合（注意：不依赖在线状态的离线发奖仍优先走独立邮件集合，由玩家主动领奖做原子防重）。`game.inbox` 严格遵循 **“宁可少发，不能多发；少发必须能被发现、能补发”** 原则，采用**至多一次原子认领（`pending → claimed → done | failed`）**模型，**绝不主动删除账本记录**，仅靠 TTL 自然过期。

### 2.1 数据模型与索引

`database.game` 在启动期为 `pending_ops` 预建三条索引：

- `player_status_created`：`{ { "player_id", 1 }, { "status", 1 }, { "created_at", 1 }, { "_id", 1 } }`，完整覆盖 `claim_next` 按玩家、状态与 `(created_at, _id)` 升序原子认领。
- `status_claimed_at`：`{ { "status", 1 }, { "claimed_at", 1 } }`，覆盖 `list_stuck` 与 `POST /gm/inbox_stuck` 排查滞留 `"claimed"` 与 `"failed"` 条目。
- `expire_at_ttl`：`{ { "expire_at", 1 } }, expireAfterSeconds = 0`，配合基于真实墙钟 `os.time()` 计算的 `expire_at = bson.date(now + ttl_sec)`（默认保留期 `ttl_sec = 30 * 86400`，即 30 天对账窗口）由 MongoDB 自动清理过期记录，且 `claim_next` 在认领查询侧同时过滤已过期条目。

### 2.2 全链路：幂等投递 → 原子认领 → 立即异步落盘 → 终态标记（`done` / `failed`）

```mermaid
sequenceDiagram
    participant S as 投递方 (GM / 活动 / 跨服)
    participant DB as .database (pending_ops / players)
    participant A as 目标 agent (Player)
    S->>DB: inbox.enqueue(pid, { id, kind, payload }) [$setOnInsert status="pending"]
    S--)A: wake_inbox(pid) [仅 created 或 status=="pending" 时唤醒]
    Note over A: 玩家在线/宽限期立即触发，或下次 login/reconnect 自动触发
    A->>DB: inbox.claim_batch(pid) [find_and_modify pending -> claimed]
    DB-->>A: ops[] (status="claimed", claimed_at=now)
    A->>A: 按模块顺序调用 mod:on_inbox(op) + 写 inbox_applied / inbox_failed 审计
    alt 无人认领或抛错（毒消息）
        A->>DB: inbox.mark_failed(op_id, err) [claimed -> failed]
    else 应用成功（记入 claimed_inbox_ids）
        A->>DB: 立刻异步存盘 update_fields(players)
        DB-->>A: matched = 1 (落库成功)
        A->>DB: inbox.mark_done(done_ids) [update_many_fields claimed -> done]
    end
```

1. **幂等投递（`Inbox.enqueue`）**：
   - 调用方为每条业务操作指定全局唯一的字符串幂等键 `op.id`（如 `"mail:20260101:100001"` 或 `"order:<order_id>"`），写入时映射为文档 `_id` 并以 `$setOnInsert` 初始化 `status = "pending"`。
   - 由于已处理的文档**永不主动删除**（保留在 `pending_ops` 中直至 30 天 TTL 过期），上游用相同 `op.id` 重试 `enqueue` 时 `$setOnInsert` 恒为空操作，**绝不重插、绝不重复发放**；且仅在 `created == true` 或既有文档仍为 `status == "pending"` 时才发送 `wake_inbox` 唤醒。
2. **原子认领（`Inbox.claim_next` / `Inbox.claim_batch`）**：
   - 消费前先经 MongoDB `find_and_modify` 原子地将 `{ player_id, status = "pending", expire_at > now }` 按 `(created_at, _id)` 升序翻为 `status = "claimed", claimed_at = now`（每次最多认领 50 条，满批时自动异步续排下一批）。
   - `agent:login` 与 `agent:reconnect` 在发送 `LoginRes`/`ReconnectRes` 之前完成认领；若认领期间发生关服或前置失效而中止登录/重连，会自动同步应用已认领条目并 `flush_save()` + `mark_done`/`mark_failed`，避免遗留孤儿 `"claimed"`。
   - 若 `claim_batch` 在认领多条的中途遭遇 DB 异常，已认领到的条目仍会随 `partial_err` 一并返回并安全处理。
3. **毒消息隔离（`Inbox.mark_failed`）**：
   - `Player:apply_claimed_inbox_ops(ops)` 按 `modules.lua` 顺序依次调用 `mod:on_inbox(op)`；首个返回 `true` 的模块即认领该操作（修改内存状态并调 `self:mark_dirty()`，记入 `claimed_inbox_ids` 并写 `inbox_applied` 审计日志）。
   - 无模块认领或执行抛错的毒消息已被原子翻出 `"pending"`，由 `agent` 异步调用 `Inbox.mark_failed(op_id, err)` 标记为 `status = "failed"`（记录安全截断的 `error`、`failed_at` 并写 `inbox_failed` 审计与 `log.failure`），既不阻塞后续条目也不静默丢弃。
4. **立即异步落盘与终态标记（`Inbox.mark_done`）**：
   - 只要本批有应用成功条目，`agent` 在完成当前请求/登录后**立刻 `skynet.fork` 触发一次异步存盘**（毫秒级将 `"claimed"` 翻为 `"done"`，不等 5 分钟周期存盘；若恰逢已有在途存盘则自动置位 `resave_after_flight` 紧随续存）。
   - `commit_save_snapshot()` 仅在 `players` 集合 `$set` 落盘成功后调用 `Inbox.mark_done(snapshot.done_ids)`（经 `database.game:update_many_fields` 批量将 `claimed → done`），并写 `inbox_done` 审计日志。
   - 崩溃与对账语义：
     - **`claim_next` 前崩溃**：仍为 `"pending"`，下次上线正常认领；
     - **`claim_next` 后、玩家存档前崩溃**：停留在 `"claimed"`，重启绝不重复认领；运维可通过签名接口 `POST /gm/inbox_stuck`（底层 `Inbox.list_stuck`）检索滞留 `"claimed"`（默认超过 60s）与 `"failed"` 条目并对照 `inbox_applied` 审计日志精准 GM 补发；
     - **玩家存档后、`mark_done` 前崩溃或网络失败**：玩家档已落盘、文档为 `"claimed"`，绝不重发（在线则下次存盘跳过 `players` 写入仅重试 `mark_done`），核对 `inbox_applied` 审计日志可知已到账。
