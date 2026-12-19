# 玩法核心基础包（UUID、经济、纯整数掉落、个人邮件、条件引擎与告警）

本手册说明游戏公共玩法基础件的设计边界与使用规范：实体 UUID（`game.uuid` / `.uuid_mgr`）、惰性配额与冷却（`game.quota` / `game.cooldown`）、动态开服时间（`game.server_meta`）、声明式条件引擎（`game.condition`）、道具合并与纯整数掉落（`game.item_util` / `game.drop`）、个人邮件（`game.mail` / `.mail`）、经济操作（`game.economy`）及节点级去重告警（`game.alert` / `.alert`）。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 63 位物理时钟内部实体 UUID 门面（30/16/17 位、批取单次 RPC、0 DB） | `require("game.uuid")` | [uuid.lua](../src/lualib/game/uuid.lua) |
| 节点统一 UUID 发号服务（`.uuid_mgr`，固定节点编号与共享序列） | `uuid_mgr` 服务 | [service/uuid_mgr/init.lua](../src/service/uuid_mgr/init.lua) |
| 日/周/月/永久惰性限购与配额计数 | `require("game.quota")` | [quota.lua](../src/lualib/game/quota.lua) |
| 零定时器惰性冷却管理 | `require("game.cooldown")` | [cooldown.lua](../src/lualib/game/cooldown.lua) |
| 动态开服时间与节点启动标识（`server_meta` + 组播缓存） | `require("game.server_meta")` | [server_meta.lua](../src/lualib/game/server_meta.lua) |
| 声明式条件进度引擎（挂接 `Player.events`，支持热修） | `require("game.condition")` | [condition.lua](../src/lualib/game/condition.lua) |
| 道具列表去重合并、正整数校验与 64 位防溢出 | `require("game.item_util")` | [item_util.lua](../src/lualib/game/item_util.lua) |
| 纯整数掉落（万分比独立概率 + `datacheck` 预计算前缀和二分） | `require("game.drop")` | [drop.lua](../src/lualib/game/drop.lua) |
| 个人邮件门面（单次发信、原子领奖、分页列表与已读） | `require("game.mail")` | [mail.lua](../src/lualib/game/mail.lua) |
| 节点个人邮件服务（`.mail`） | `mail` 服务 | [service/mail/init.lua](../src/service/mail/init.lua) |
| 经济操作门面（合并 → 校验 → 执行 + 审计 + 溢出邮发） | `require("game.economy")` | [economy.lua](../src/lualib/game/economy.lua) |
| 节点级去重告警安装与主动上报门面 | `require("game.alert")` | [alert.lua](../src/lualib/game/alert.lua) |
| 节点级去重与限流告警服务（`.alert`） | `alert` 服务 | [service/alert/init.lua](../src/service/alert/init.lua) |

---

<a id="uuid-lifetime"></a>
## 一、ID 分工：对外短 ID（`game.id`）vs 内部实体 UUID（`game.uuid`）

- **`game.id`**：专供对外展示的短数字 ID（如 `player_id`、未来 `guild_id`），通过 MongoDB `counters` 批量预取号段减少查库频率。
- **`game.uuid`**：专供道具实例、邮件、战报等内部实体。使用真实物理时钟（不受 GM 逻辑调表影响），运行期零 DB 访问；仅确需实体 ID 时取号，普通邮件 ID 由 `.mail` 统一生成。

### UUID 位结构与部署唯一性约束

占用 64 位有符号整数的低 63 位，支持 13 位定长 Crockford Base32 编码（解码强校验首字符为 `0..7` 防有符号溢出）：

| 字段 | 位数 | 语义 |
| --- | ---: | --- |
| `time_stamp` | 30 | 相对物理秒，跨度约 34 年 |
| `fix_id` | 16 | 同一唯一性范围内按稳定节点名持久登记的固定编号（`1..65535`） |
| `sequence` | 17 | 节点内所有服务同秒共享序列（最大 `131071`） |

- **固定节点编号与启动即登记**：编号规则收口在 `game.uuid` / `.uuid_mgr` 内部（默认从 `etc.cfg` 拼装 `<node.name>-<server.server_id>`，单测可显式覆盖 `opts.node_name`），节点 `main.lua` 与业务调用方无需感知节点编号。约定**只有会生成 UUID 的节点才启动 `.uuid_mgr`**（如 `gate` 不起 `.uuid_mgr`，不占编号）；`.uuid_mgr` 启动期即在 MongoDB `counters` 原子查复或登记固定编号（既能起服立刻暴露 DB 异常，重启又永久复用原编号、不消耗 16 位名额，增减服务不消耗编号，严禁按服务分配编号、切分序列位或越界回绕）。**所有要求 UUID 全局唯一的节点必须共享同一份固定编号登记数据**（未来若引入独立分库、合服或跨服，须统一登记库或预先划分互不重叠的 `fix_id` 编号段）。
- **节点共享序列与简单防撞**：每节点仅起一个 `.uuid_mgr`，业务通过 `game.uuid` 单次本地 RPC 批量申请连续序号并在本地编码。依托“同名节点不同时多开”部署约束，启动初始化与当前秒序列耗尽均等待进入下一自然秒，禁止透支未来时间戳，也不引入时间租约、实例代际或运行期 DB/Redis 协调；真实时钟小幅回拨等待追平，超限直接拒绝发号并告警。

---

## 二、动态开服时间（`game.server_meta`）与惰性配额/冷却

- **`game.server_meta`**：MongoDB 按 `server:<server_id>` 分服存放开服时间与持久化维护状态（开关、`maintain_at` 与账号字符串数组形式白名单，兼容含 `.` 邮箱且 `$set` 不覆盖开服时间；同大区多服互不覆盖），允许未设置开服时间起服，维护状态读库失败则 fail-fast 阻止起服；同时写入节点级共享 `boot_id` 供 `login`/`agent` 与网关一致判断节点重启。未执行 `init()` / `attach()`（或 `publish_local()`）前调用读取接口直接抛错，`attach()` 拿不到频道也 fail-fast 抛错。签名 GM `set_open_time` 更新并广播刷新全服缓存（同 VM 回调正确传递旧值）；生产环境或未知运行环境（fail-closed 按 `prod` 处理）已正式开服后须显式传 `force = true`。未开服时 `open_day()` 返回 `1`，以 `is_opened()` 判定是否开服。
- **惰性配额（`game.quota`）与冷却（`game.cooldown`）**：零定时器、无需在 `on_new_day`/`on_new_week` 写样板清零，按 `game.calendar` 周期序号或 `game.clock.now()` 惰性判定，支持陈旧条目清理与 BSON 安全序列化。

---

## 三、经济操作（`game.economy`）、纯整数掉落（`game.drop`）与个人邮件（`.mail`）

严格遵循[防御分级与人工处置](reliability-and-defense-levels.md)：

1. **前置校验、顺序执行、异常即停**：
   - 购买、结算、领奖在业务源头检查已有持久记录防重；`game.economy` 合并重复道具（`game.item_util` 拒绝稀疏/混合数组），预检余额、容量、整数范围、逐项数量守恒及溢出邮件参数。
   - 先扣减再入包。`apply_cost` / `apply_grant` 的业务实现直接修改经 ORM 托管的 `self.data`（每次变更即时生效并自动追踪增量，即使中途异常中断也会保留已发生变更）。
   - 回调明确返回 `true` 才继续，否则（含抛错）立即停止。保留已有变更，按业务号记录应扣、实扣、应发、已确认与未知项，**绝不自动回滚、退款或重跑**。
2. **普通发信只尝试一次**：
   - 独立离线奖励确认后直接发一次普通邮件；与玩家档绑定的邮件（含背包溢出）先记入队应发明细并在内存关联当前存档批次，待对应玩家档落盘成功后取走本批待发项调用一次 `.mail`（在途存档之后新增的邮件留待下一批）。
   - 存档失败保留脏数据与尚未尝试的邮件；一旦尝试发送，无论成功、失败或超时均不再自动重投，也不设持久化发件箱或重登补投。漏发由客服凭业务号核实缺口后在外部 GM 后台补差。
3. **纯整数掉落（`game.drop`）**：
   - 概率用万分比整数（`10000 = 100%`），权重也须为整数。`datacheck` 预计算互斥权重前缀和，运行时按需读取。版本切换遵循[配表热载规则](datatable-and-inbox.md)。
4. **个人邮件（`mails` + `.mail`）**：
   - 覆盖运营补偿、活动/排行发奖、好友赠礼、离线充值首发与背包溢出；游标分页支持同秒多封无漏页，按服务端时间过滤过期（允许秒级边界误差，TTL 仅负责清理）。
   - 领奖严格先 `find_and_modify` 原子翻 `claimed = true` 并落审计再入包；认领成功不等同于入包成功。

---

## 四、声明式条件引擎（`game.condition`）与节点去重告警（`.alert`）

- **`game.condition`**：原生挂载 `Player.events`（事件名见 [player/events.lua](../../game/src/lualib/player/events.lua)），支持内置与自定义条件类型并在连续热修中保留已注册类型；`add()` / `load()` 强制 `evaluate()` 同步存量进度，达成后自动退订事件并按方法名回调；回调内删除、替换或嵌套推进同一条目均基于本次局部状态与实例一致性判定，不会错触发或重复触发 `on_complete`。
- **节点级告警（`game.alert` + `.alert`）**：经 [game_sdk/etc/preload.lua](../etc/preload.lua) 在非 Skynet 系统服务且非 `.alert` 的全部业务服务（含节点 `main`）启动时自动安装 `log.failure` 告警钩子，系统服务不加载任何游戏层模块；节点唯一 `.alert` 服务承接各服务非让出 `skynet.send` 上报，按指纹窗口去重并配合令牌桶限流；外发 sink 异常只写 `skynet.error` 绝不回写 `log.failure`，杜绝递归告警死循环。
