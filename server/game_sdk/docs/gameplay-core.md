# 玩法核心基础包（UUID、经济、纯整数掉落、个人邮件、条件引擎与告警）

本手册说明 Phase 1 引入的游戏公共玩法基础件：实体 UUID（`game.uuid`）、惰性配额与冷却（`game.quota` / `game.cooldown`）、动态开服时间（`game.server_meta`）、声明式条件进度引擎（`game.condition`）、道具合并与纯整数掉落（`game.item_util` / `game.drop`）、个人邮件（`game.mail` / `.mail`）、经济操作（`game.economy`）及节点级去重告警（`game.alert` / `.alert`）。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 63 位 Snowflake/Base32 内部实体 UUID 门面（30/16/17 位 + 单次 RPC 批取 + 0 DB） | `require("game.uuid")` | [uuid.lua](../src/lualib/game/uuid.lua) |
| 节点统一 UUID 发号服务（`.uuid_mgr`，固定节点编号 + 共享序列 + O(1) 指标） | `uuid_mgr` 服务 | [service/uuid_mgr/init.lua](../src/service/uuid_mgr/init.lua) |
| 日/周/月/永久惰性限购与配额计数 | `require("game.quota")` | [quota.lua](../src/lualib/game/quota.lua) |
| 零定时器惰性冷却管理 | `require("game.cooldown")` | [cooldown.lua](../src/lualib/game/cooldown.lua) |
| 动态开服时间（`server_meta` 单文档 + `datacenter`/`multicast` 缓存） | `require("game.server_meta")` | [server_meta.lua](../src/lualib/game/server_meta.lua) |
| 声明式条件进度引擎（挂接 `Player.events`，支持热修） | `require("game.condition")` | [condition.lua](../src/lualib/game/condition.lua) |
| 道具列表去重合并、正整数校验与 64 位防溢出 | `require("game.item_util")` | [item_util.lua](../src/lualib/game/item_util.lua) |
| 纯整数掉落（万分比独立概率 + `datacheck` 预计算前缀和二分） | `require("game.drop")` | [drop.lua](../src/lualib/game/drop.lua) |
| 个人邮件（一次发送、原子领奖、列表与已读） | `require("game.mail")` | [mail.lua](../src/lualib/game/mail.lua) |
| 节点个人邮件服务（`.mail`，O(1) 指标） | `mail` 服务 | [service/mail/init.lua](../src/service/mail/init.lua) |
| 经济操作（合并 → 校验 → 执行 + 审计 + 溢出邮发） | `require("game.economy")` | [economy.lua](../src/lualib/game/economy.lua) |
| 节点级去重告警安装器与主动上报门面 | `require("game.alert")` | [alert.lua](../src/lualib/game/alert.lua) |
| 节点级去重与限流告警服务（`.alert`，60s FNV-1a 指纹窗口） | `alert` 服务 | [service/alert/init.lua](../src/service/alert/init.lua) |

---

<a id="uuid-lifetime"></a>
## 一、ID 分工：对外短 ID（`game.id`）vs 内部实体 UUID（`game.uuid`）

- **`game.id`**：专供对外展示的短数字 ID（如 `player_id`、未来 `guild_id`），默认号段已调大至 `1000`，减少 `counters` 集合访问频率。
- **`game.uuid`** 用于道具实例、邮件、战报等内部实体。发号使用物理时间，不受游戏调表影响，运行期不查数据库。仅在需要实体 ID 时取号，普通邮件的 ID 由邮件服务分配，经济库无需再为重投预生成一个 ID。

### UUID 容量与节点内发号（`.uuid_mgr` + `game.uuid`）

使用 64 位有符号整数的低 63 位，保留 13 位定长 Crockford Base32 表示（`decode_base32` 强校验首字符为 `0..7`，拒绝 64 位有符号溢出或截断）。

| 字段 | 位数 | 含义 |
| --- | ---: | --- |
| `time_stamp` | 30 | 相对物理秒，跨度约 34 年 |
| `fix_id` | 16 | 同一唯一性范围内按稳定节点名分配的固定编号，从 1 到 65,535 |
| `sequence` | 17 | 同一节点、同一时间戳下所有服务共享的序号，最大值 131,071 |

**容量与唯一性范围（部署约束）。** 新节点名首次启动时通过 MongoDB `counters`（自增计数器 `uuid_node_seq` 与永久映射 `uuid_node:<node_name>`）原子登记一次 `1..65535` 固定编号并持久化，重启直接按节点名复用。一个节点增加 Agent、Mail 或其他服务不消耗额外编号；禁止按服务分配固定编号、从序列中切位给服务，或在编号超过 `65535` 时截断回绕。按节点规划可覆盖 65,535 个不同节点名，重启次数不占额度，且映射存 MongoDB 不因缓存清理丢失。**所有要求 UUID 全局唯一的节点必须共享同一份固定编号登记数据**；未来若引入各服独立分库、合服或跨服互通，必须通过共享统一登记库或预先划分互不重叠的 `fix_id` 编号段保证全局唯一，当前不额外增加跨库协调机制。

**节点内统一分配序号与简单防撞。** 每个节点在启动期拉起唯一 `.uuid_mgr` 服务，所有调用方经 `game.uuid`（`gen()` / `gen(N)` / `gen_number()` / `gen_numbers(N)`）以**单次本地 RPC（`alloc_range`）**申请单个或批量连续序号并在本地编码，运行期零 DB 访问。当前秒序列耗尽时等待进入下一个真实自然秒，禁止透支未来时间戳。依托“同一节点不并发多实例”的部署约束，`.uuid_mgr` 初始化时等待进入下一个自然秒再开始发号，无需额外 Docker 延时，**不引入**持久化上次发号时间、时间租约、实例代际号、额外分布式锁或运行期 DB/Redis 协调；运行期检测到真实时钟回拨时告警，小幅回拨（默认 `<= 5s`）等待追平，超出上限直接拒绝发号。

---

## 二、动态开服时间（`game.server_meta`）与惰性配额/冷却

- **动态开服时间与节点启动标识（`game.server_meta`）**：
  - 存于 MongoDB `server_meta` 单文档（`_id = "server"`），启动期 `main.lua` 调用 `server_meta.init()` 允许未设置（`open_time = nil`）正常起服，并同时在 `datacenter` 写入节点级共享 `boot_id`；各业务服务在 `init()` 中 `server_meta.attach()` 共享本地缓存，通过 `server_meta.get_boot_id()` 获取统一的节点启动标识（供 `login`/`agent` 与网关同节点重启判定一致对齐）。
  - 通过签名 GM `POST /gm/set_open_time`（传 `open_time` 或 `open_time_str`）写入 MongoDB 并广播刷新全服缓存（同 VM 回调正确透传 `prev_open_time` 旧值）；`prod`（或未解析出运行环境时按 fail-closed 视作 `prod`）若服务器已正式开服，必须显式传 `force = true` 防误改。
  - 未设置或尚未到达开服逻辑日时，`server_meta.open_day()` 安全返回 `1`，是否正式开服以 `server_meta.is_opened()` 为准。
- **惰性配额（`game.quota`）与冷却（`game.cooldown`）**：
  - 无需在 `on_new_day` / `on_new_week` 写样板清零代码，也无需为冷却开定时器；每次读取/消耗按 `game.calendar` 周期序号或 `game.clock.now()` 惰性判定，提供 `prune()` 清理陈旧条目与 BSON 安全 `dump()` / `load()`。

---

## 三、经济操作（`game.economy`）、纯整数掉落（`game.drop`）与个人邮件（`.mail`）

遵守[防御分级与人工处置](reliability-and-defense-levels.md)：

1. **扣减和发放**
   - 购买、结算、领奖各自检查已有业务记录。经济库合并相同道具，校验参数、余额、容量、整数范围及逐项数量守恒。溢出策略为 `reject` 时在扣费前拒绝，为 `mail` 时先校验附件。
   - 按序扣减、入包、标脏。`apply_cost` 与 `apply_grant` 明确返回 `true` 才继续。失败立即停止，保留已有变更并记录应扣、实扣、应发、已确认和未知项，不回滚、不退款、不重跑。
2. **发信只尝试一次**
   - 不依赖玩家档的离线奖励，业务源头确认后直接发一次普通邮件。与玩家档绑定的邮件（含溢出）先记应发明细，随对应存档批次在内存中暂存。该批扣减等变更明确落盘后，取走本批待发内容并调用一次 `.mail`。在途存档之后新增的邮件不能提前发。
   - 存档失败保留脏数据，尚未发出的邮件可随对应变更保存成功后首次发送。已尝试发送的邮件无论结果如何都不再投递。没有持久化发件箱、重登扫描、重投时间窗、清队列二次写库或自动补偿。
   - 按业务号记录玩家、来源、附件和已知结果。允许落盘后发信前崩溃导致漏发，客服核实缺口后从外部 GM 后台补偿。发送超时记为未知。投递、认领、入包是不同结果。
   - `Mail.list` 使用 `before_created_at` 和 `before_id` 翻页，可选 `unclaimed_only`。同秒多封邮件也要能翻到。
3. **纯整数掉落（`game.drop`）**：
   - 强约束配表禁用浮点数，独立概率统一万分比整数（`10000 = 100%`）；`datacheck` 期调用 `Drop.compile_table(data, get_table("item"))` 强断言 `math.type == "integer"` 并预计算互斥权重整数前缀和写入 `sharetable`。
   - 运行期 `Drop.roll(datatable.get("drop")[id])` 零浮点、零缓存，互斥权重走 O(log N) 二分查找，局部热更瞬间生效。
4. **个人邮件（`mails` + `.mail`）**：
   - 覆盖运营补偿、活动/排行发奖、好友赠礼、离线支付发货与背包溢出；
   - 发奖来源用已有订单或领取记录防止重复触发。邮件 ID 或业务号用来查账，普通发信不要求额外的去重查询、冲突回读或永久凭证。列表和领取按服务端时间判断是否过期，允许秒级边界误差。MongoDB TTL 负责清理，不能仅靠文档是否还存在判断是否可领。
   - 领取时严格先用 `find_and_modify` 原子翻 `claimed = true` 并写 `mail_claimed` 审计，再发奖入包。认领成功不证明入包成功，不能据此断定已到账。

---

## 四、声明式条件进度引擎（`game.condition`）与节点级去重告警（`.alert`）

- **`game.condition`**：原生挂载 `Player.events`（配合 [player/events.lua](../../game/src/lualib/player/events.lua) 统一事件常量），支持 `counter`、`threshold`、`flag` 与自定义条件类型（跨连续热修保留已注册类型与追踪器类表）；在 `add()` 与 `load()` 时强制执行 `evaluate()` 同步已有玩家状态（避免已达标条件卡死），达成后自动退订事件并通过方法名回调；回调内删除或替换条目时复核条目实例一致性，避免继续触发旧条目完成回调。
- **节点级告警（`game.alert` + `.alert`）**：
  - 节点启动即拉起唯一 `.alert` 服务，各服务调用 `alert.install()` 将 `log.set_alert_hook` 设为**严格非让出**的 `skynet.send(".alert", "lua", "report", event)`；
  - `.alert` 按 `FNV-1a(tag, action, first_line)` 在 60 秒窗口内去重并累计抑制数，配合令牌桶全局限流；sink 异常时只写 `skynet.error` 绝不回写 `log.failure`，彻底杜绝告警递归死循环。
