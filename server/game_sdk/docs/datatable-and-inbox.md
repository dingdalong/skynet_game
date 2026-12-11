# 配表热重载（`game.datatable`）与离线收件箱（`game.inbox`）

本手册说明跨服务零拷贝共享只读配表的加载、沙箱校验与热重载机制（`game.datatable`），以及面向离线/跨服可靠送达的幂等收件箱模型（`game.inbox` + `pending_ops`）。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 沙箱配表加载、`sharetable` 共享与 `multicast` 热重载 | `require("game.datatable")` | [datatable.lua](../src/lualib/game/datatable.lua) |
| 离线/延迟操作幂等投递、拉取与落盘后确认 | `require("game.inbox")` | [inbox.lua](../src/lualib/game/inbox.lua) |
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

### 1.3 All-or-Nothing 原子校验与二级索引变换

- 若存在 `datacheck.<name>` 模块（可导出校验函数、`.check(data)` 或 `.<name>(data)` 方法，见 [datacheck/demo.lua](../../game/src/lualib/datacheck/demo.lua)），`load_dir` 与 `reload` 会在发布前自动调用它：
  - 校验失败：直接 `assert`/`error`，或返回 `false, err` / `nil, err`。
  - 变换数据：返回新的 `table` 时将直接以该变换后的表发布进 `sharetable`（例如保留 `[id]` 主索引同时构建 `by_code` 二级索引）。注意主索引与二级索引条目须分别 `table.deep_copy`，避免共享子表别名。
- **全有或全无（All-or-Nothing）**：`load_dir` 与 `reload` 先将全部目标表加载、执行并校验进临时 `staged` 表；**只要任意一张表解析或校验失败，`reload` 零写入 `sharetable`、不发组播，并返回 `nil, err`**，在线运行数据毫发无损。
- `reload` 内部走 `skynet.queue` 串行执行，防止并发调用 `reload_data` 交错写表。

### 1.4 惰性 `nil` 缓存失效 vs `sharetable.update` 的取舍

收到热重载组播通知时，`DataTable._on_multicast` **仅置空本服务的 `state.cache[name] = nil`**，等待业务下次调用 `datatable.get(name)` 时再按需 `sharetable.query(name)` 获取最新只读视图，而非在广播瞬间对全服务就地调用 `sharetable.update`：

- **无撕裂**：某个在途请求协程若前半段已经读出旧表，处理完当前请求前看到的仍是完整一致的快照，不会被半路原地篡改字段。
- **无尖峰**：组播回调 O(1) 仅做表键置空，不引起成百上千服务在同一 tick 集中反序列化或重建表。
- **代价与红线**：正是因为旧表引用不会被原地覆写，**业务代码严禁将 `datatable.get(name)` 返回的表或其中子条目缓存在模块 upvalue、`self` 字段或长期状态中**；每次使用必须即时调用 `datatable.get(name)`（命中本 VM `state.cache` 时仅一次表查找，开销可忽略）。

---

<a id="inbox"></a>

## 二、离线/延迟操作收件箱（`game.inbox` + `pending_ops`）

当业务操作**必须可靠送达（无论目标玩家在线、宽限期还是离线）**时——例如发放奖励、补发邮件、跨服结算、GM 补偿——严禁只用 `game.push` 或 `player_call.send`（离线会丢），一律通过 `game.inbox` 写入 MongoDB `pending_ops` 集合。

### 2.1 数据模型与索引

`database.game` 在启动期为 `pending_ops` 预建两条索引：

- `player_created_id`：`{ { "player_id", 1 }, { "created_at", 1 }, { "_id", 1 } }`，完整覆盖按玩家按 `(created_at, _id)` 有序游标分页拉取。
- `expire_at_ttl`：`{ { "expire_at", 1 } }, expireAfterSeconds = 0`，配合基于真实墙钟 `os.time()` 计算的 `expire_at = bson.date(now + ttl_sec)`（默认 `ttl_sec = 7 * 86400`）由 MongoDB 自动清理过期未消费记录，且 `Inbox.fetch` 在查询侧同时过滤已过期条目。

### 2.2 全链路：幂等投递 → 在线唤醒 → 登录排空 → 存盘后确认

```mermaid
sequenceDiagram
    participant S as 投递方 (GM / 活动 / 跨服)
    participant DB as .database (pending_ops / players)
    participant A as 目标 agent (Player)
    S->>DB: inbox.enqueue(pid, { id, kind, payload }) [$setOnInsert _id=id]
    S--)A: wake_inbox(pid) [默认异步唤醒]
    Note over A: 玩家在线/宽限期立即触发，或下次 login/reconnect 自动触发
    A->>DB: inbox.fetch(pid, limit) [sort created_at ASC, _id ASC]
    DB-->>A: ops[]
    A->>A: 按模块顺序调用 mod:on_inbox(op) -> 返回 true 认领并 mark_dirty()
    A->>A: 记入 processed_inbox_ids 与 pending_inbox_acks（暂不删库）
    A->>DB: Player 增量存盘 update_fields(players)
    DB-->>A: matched = 1 (落库成功)
    A->>DB: inbox.ack(ack_ids) [delete_many _id $in]
```

1. **幂等投递（`Inbox.enqueue`）**：
   - 调用方为每条业务操作指定全局唯一的字符串幂等键 `op.id`（如 `"mail:20260101:100001"` 或 `"order:<order_id>"`），写入时映射为文档 `_id`。
   - 底层使用 `find_and_modify` + `$setOnInsert` + `upsert = true`，同一 `op.id` 重试投递不会重复入库，也不会抛出 DuplicateKey 异常，同时通过第二返回值 `created` 告知本次是否首次创建。
2. **在线即时唤醒（Online Poke）**：
   - 写入成功后（除非显式传 `opts.wake = false`），`enqueue` 自动通过 `game.route.locate` 定位目标 `agent` 并异步发送 `wake_inbox(player_id)`。
   - 若目标玩家当前在线或处于宽限期，`agent` 立刻在其 `keyed_queue` 内执行 `player:drain_inbox()`；若玩家离线则忽略唤醒，留待登录排空。
3. **登录/重连自动排空（Login / Reconnect Drain）**：
   - `agent:login` 与 `agent:reconnect` 均在发出 `LoginRes`/`ReconnectRes` 与 `check_rollover()` 之后执行 `player:drain_inbox()`（按 `(created_at, _id)` 游标分页循环拉取，每页 64 条、单次最多 16 页，带 `<close>` 防重入守卫）。
   - `drain_inbox()` 按 `modules.lua` 顺序依次调用 `mod:on_inbox(op)`；首个返回 `true` 的模块即认领该操作（模块内修改状态并调 `self:mark_dirty()`）；无模块认领或处理抛错的毒消息会记入本会话 `skipped_inbox_ids`，游标自动越过它们拉取后续正常条目，绝不队头阻塞。
4. **落盘后确认（Ack-After-Save）**：
   - 消费完成时只将 `op_id` 写入内存 `processed_inbox_ids`（防未 ack 前重复消费）和 `pending_inbox_acks`，**绝不在存盘前删除 `pending_ops`**。
   - 直到下一次周期存盘、宽限期卸载或关服 `commit_save_snapshot()` 成功将玩家新状态写入 `players` 集合后，才调用 `inbox.ack(snapshot.ack_ids)` 经 `delete_many` 批量删除对应 `pending_ops` 文档；若 `ack` 网络失败，待确认 ID 保留在内存并在下次存盘重试。
   - 由此保证：**进程在存盘前崩溃 → 下次登录重放不丢发奖**；极端情况下若进程恰好在 `players` 落盘成功与 `inbox.ack` 完成之间崩溃，下次登录会重放同一 `op._id`，因此对高价值发奖（如充值/订单）建议模块在自身存档中对关键 `op._id` 做有限窗口幂等去重。
