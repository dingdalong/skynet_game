# 玩法核心基础包（UUID、经济、纯整数掉落、个人邮件、条件引擎与告警）

本手册说明 Phase 1 引入的游戏公共玩法基础件：实体 UUID（`game.uuid`）、惰性配额与冷却（`game.quota` / `game.cooldown`）、动态开服时间（`game.server_meta`）、声明式条件进度引擎（`game.condition`）、道具合并与纯整数掉落（`game.item_util` / `game.drop`）、个人邮件（`game.mail` / `.mail`）、三段式事务经济门面（`game.economy`）及节点级去重告警（`game.alert` / `.alert`）。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 63 位 Snowflake/Base32 内部实体 UUID（物理墙钟 + 防回拨 + 0 DB） | `require("game.uuid")` | [uuid.lua](../src/lualib/game/uuid.lua) |
| 日/周/月/永久惰性限购与配额计数 | `require("game.quota")` | [quota.lua](../src/lualib/game/quota.lua) |
| 零定时器惰性冷却管理 | `require("game.cooldown")` | [cooldown.lua](../src/lualib/game/cooldown.lua) |
| 动态开服时间（`server_meta` 单文档 + `datacenter`/`multicast` 缓存） | `require("game.server_meta")` | [server_meta.lua](../src/lualib/game/server_meta.lua) |
| 声明式条件进度引擎（挂接 `Player.events`，支持热修） | `require("game.condition")` | [condition.lua](../src/lualib/game/condition.lua) |
| 道具列表去重合并、正整数校验与 64 位防溢出 | `require("game.item_util")` | [item_util.lua](../src/lualib/game/item_util.lua) |
| 纯整数掉落（万分比独立概率 + `datacheck` 预计算前缀和二分） | `require("game.drop")` | [drop.lua](../src/lualib/game/drop.lua) |
| 个人邮件逻辑库（`biz_key` 幂等发送、原子领奖、列表与已读） | `require("game.mail")` | [mail.lua](../src/lualib/game/mail.lua) |
| 节点个人邮件服务（`.mail`，O(1) 指标） | `mail` 服务 | [service/mail/init.lua](../src/service/mail/init.lua) |
| 三段式事务经济门面（合并 → 校验 → 执行 + 审计 + 溢出邮发） | `require("game.economy")` | [economy.lua](../src/lualib/game/economy.lua) |
| 节点级去重告警安装器与主动上报门面 | `require("game.alert")` | [alert.lua](../src/lualib/game/alert.lua) |
| 节点级去重与限流告警服务（`.alert`，60s FNV-1a 指纹窗口） | `alert` 服务 | [service/alert/init.lua](../src/service/alert/init.lua) |

---

## 一、ID 分工：对外短 ID（`game.id`）vs 内部实体 UUID（`game.uuid`）

- **`game.id`**：专供对外展示的短数字 ID（如 `player_id`、未来 `guild_id`），默认号段已调大至 `1000`，减少 `counters` 集合访问频率。
- **`game.uuid`**：专供海量内部实体（道具实例、邮件、订单、战报等），采用 63 位正整数布局 `[30b 秒级相对时间戳 | 16b worker_id | 17b 同秒序号]` 并编码为 13 位定长 Crockford Base32（字典序单调递增）：
  1. **严格物理墙钟**：永远读取 `os.time()`，完全不受测试环境 `game.clock` 调表影响。
  2. **时钟回拨保护**：物理时钟倒退时停留在 `last_ts` 递增 `seq`（满 `131071` 顺延至 `last_ts + 1`），绝不撞号、绝不阻塞协程。
  3. **启动领一次 `worker_id`**：服务 `init()` 调用 `uuid.init()` 向 MongoDB `counters`（`_id = "uuid_worker_id"`）原子领一次 `next_id % 65536`，1 秒内快重启拿到不同 `worker_id` 零碰撞，运行期 **0 DB、0 让出**。

---

## 二、动态开服时间（`game.server_meta`）与惰性配额/冷却

- **动态开服时间与节点启动标识（`game.server_meta`）**：
  - 存于 MongoDB `server_meta` 单文档（`_id = "server"`），启动期 `main.lua` 调用 `server_meta.init()` 允许未设置（`open_time = nil`）正常起服，并同时在 `datacenter` 写入节点级共享 `boot_id`；各业务服务在 `init()` 中 `server_meta.attach()` 共享本地缓存，通过 `server_meta.get_boot_id()` 获取统一的节点启动标识（供 `login`/`agent` 与网关同节点重启判定一致对齐）。
  - 通过签名 GM `POST /gm/set_open_time`（传 `open_time` 或 `open_time_str`）写入 MongoDB 并广播刷新全服缓存；`prod` 环境若服务器已正式开服，必须显式传 `force = true` 防误改。
  - 未设置或尚未到达开服逻辑日时，`server_meta.open_day()` 安全返回 `1`，是否正式开服以 `server_meta.is_opened()` 为准。
- **惰性配额（`game.quota`）与冷却（`game.cooldown`）**：
  - 无需在 `on_new_day` / `on_new_week` 写样板清零代码，也无需为冷却开定时器；每次读取/消耗按 `game.calendar` 周期序号或 `game.clock.now()` 惰性判定，提供 `prune()` 清理陈旧条目与 BSON 安全 `dump()` / `load()`。

---

## 三、三段式事务经济（`game.economy`）、纯整数掉落（`game.drop`）与个人邮件（`.mail`）

1. **三段式经济事务（`Coalesce → Validate → Apply`）**：
   - **Coalesce**：经 `game.item_util.normalize` 合并重复 `id` 并拦截浮点、非正数与 64 位溢出，彻底堵死“拆多条同 `id` 绕过余额校验”漏洞。
   - **Validate**：全量前置校验余额、背包容量与入包后 64 位防溢出，失败原子返回零修改。
   - **Apply**：扣费与直接入包全程受 `xpcall` + 快照/逆向回滚保护，零半扣半发；成功后强制写入 `economy_change` 审计日志并触发 `economy_changed` / `item_consumed` / `item_gained` 事件。
2. **通用持久化玩家发件箱（`players.outbox`）与背包溢出（零第二套表、零刷物、零丢物）**：
   - `overflow_mode = "mail"`（默认）或业务模块调用 `self:send_outbox_mail(...)` 时，先经 `Mail.validate_spec` 强校验标题/正文/附件/BSON 合法性（非法参数前置拒绝，绝不污染存档），随后写入 `player.outbox` 并触发本轮结束后立刻异步存盘；
   - `players.outbox` 随本次玩家档的货币/道具变更在**同一次 MongoDB `$set`** 中原子落盘；
   - 仅当 `Player:commit_save_snapshot` 确认 `players` 落盘成功后，才按幂等 `biz_key` 调用 `.mail:send` 写入 `mails` 集合、记录 `outbox_mail_dispatched` 审计并从内存移除（下一次存盘清理 `players.outbox`）：
     - 落盘前崩溃：扣费与 `outbox` 均未落库、邮件未发出 → **零刷物**；
     - 落盘后、发邮件前崩溃：待发记录已持久化在 `players.outbox`，玩家下次登录加载时自动幂等补发 → **零丢物**；
     - 单封发信遇到 `.mail` 故障：记录 `log.failure` + `.alert` 告警并留在 `outbox` 等待重试，**绝不阻塞玩家后续正常存档与卸载**。
   - 主动开箱/购买也可选择 `overflow_mode = "reject"`，背包满时直接提示清理。
3. **纯整数掉落（`game.drop`）**：
   - 强约束配表禁用浮点数，独立概率统一万分比整数（`10000 = 100%`）；`datacheck` 期调用 `Drop.compile_table(data, get_table("item"))` 强断言 `math.type == "integer"` 并预计算互斥权重整数前缀和写入 `sharetable`。
   - 运行期 `Drop.roll(datatable.get("drop")[id])` 零浮点、零缓存，互斥权重走 O(log N) 二分查找，局部热更瞬间生效。
4. **个人邮件（`mails` + `.mail`）**：
   - 覆盖运营补偿、活动/排行发奖、好友赠礼、离线支付发货与背包溢出；
   - 发送带 `biz_key` 走 MongoDB 部分唯一索引 + `$setOnInsert` 幂等防重；
   - 领取时严格先用 `find_and_modify` 原子翻 `claimed = true` 并写 `mail_claimed` 审计，再发奖入包。

---

## 四、声明式条件进度引擎（`game.condition`）与节点级去重告警（`.alert`）

- **`game.condition`**：原生挂载 `Player.events`（配合 [player/events.lua](../../game/src/lualib/player/events.lua) 统一事件常量），支持 `counter`、`threshold`、`flag` 与自定义条件类型；在 `add()` 与 `load()` 时强制执行 `evaluate()` 同步已有玩家状态（避免已达标条件卡死），达成后自动退订事件并通过方法名回调（兼容热更新）。
- **节点级告警（`game.alert` + `.alert`）**：
  - 节点启动即拉起唯一 `.alert` 服务，各服务调用 `alert.install()` 将 `log.set_alert_hook` 设为**严格非让出**的 `skynet.send(".alert", "lua", "report", event)`；
  - `.alert` 按 `FNV-1a(tag, action, first_line)` 在 60 秒窗口内去重并累计抑制数，配合令牌桶全局限流；sink 异常时只写 `skynet.error` 绝不回写 `log.failure`，彻底杜绝告警递归死循环。
