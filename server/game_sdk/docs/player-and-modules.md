# 玩家体系、模块生命周期与增量存盘

本手册说明 `game` 节点的架构分工与开发模式：配置与鉴权红线、`database.game` 索引策略、`login` + `agent×N` 协作、`<close>` 过渡态忙守卫、增量存盘与优雅停服、BSON 安全规则、内存常驻与会话钩子边界，以及逻辑时钟跨天机制。具体配置默认值与环境变量见 [game/etc/cfg/common.lua](../../game/etc/cfg/common.lua) 与 [schema.lua](../../game/etc/cfg/schema.lua)。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 游戏配置加载、公共校验与生产红线阻断 | `require("game.config")` | [config.lua](../src/lualib/game/config.lua) |
| 登录票据签发与校验（`hmac` / `dev` / 自定义 `verifier`） | `require("game.auth")` | [auth.lua](../src/lualib/game/auth.lua) |
| MongoDB 号段式对外短数字 ID 分配器 | `require("game.id")` | [id.lua](../src/lualib/game/id.lua) |
| 逻辑时钟与 `datacenter + multicast` 全服务偏移同步 | `require("game.clock")` | [clock.lua](../src/lualib/game/clock.lua) |
| 纯整数日历（逻辑日/周/月、开服天数与显式时区解析） | `require("game.calendar")` | [calendar.lua](../src/lualib/game/calendar.lua) |
| BSON 键类型转换与安全存档结构校验 | `require("game.bson_util")` | [bson_util.lua](../src/lualib/game/bson_util.lua) |
| MongoDB 游戏库子类（游戏集合索引与 `dev` 写守卫） | `database.game` 服务 | [database/game.lua](../src/service/database/game.lua) |
| 节点引导（协议、配表、DB/Redis、公共服务、`agent×N`、`login`、`admin`） | `game` 主入口 | [game/src/main.lua](../../game/src/main.lua) |
| 鉴权、建号、封禁/维护、网关保活与服级 GM | `login` 服务 | [login/init.lua](../../game/src/service/login/init.lua) |
| 玩家分片承载、串行队列、回放重连与存盘调度 | `agent` 服务（`agent_1..N`） | [agent/init.lua](../../game/src/service/agent/init.lua) |
| 玩家状态机、增量脏追踪、回放环、跨天与收件箱 | `require("player.player")` | [player.lua](../../game/src/lualib/player/player.lua) |
| 玩家模块基类（请求/命令/GM/事件/定时器/钩子） | `require("player.module")` | [module.lua](../../game/src/lualib/player/module.lua) |
| 启动期模块路由表构建与冲突校验 | `require("player.registry")` | [registry.lua](../../game/src/lualib/player/registry.lua) |
| 玩家模块有序注册清单 | `require("player.modules")` | [modules.lua](../../game/src/lualib/player/modules.lua) |
| 有序一次性玩家存档迁移表 | `require("player.migrations")` | [migrations.lua](../../game/src/lualib/player/migrations.lua) |
| 玩家模块间统一事件常量 | `require("player.events")` | [events.lua](../../game/src/lualib/player/events.lua) |
| 标准示例玩家模块（覆盖全部开发范式） | `require("player.modules.demo")` | [demo.lua](../../game/src/lualib/player/modules/demo.lua) |

---

## 一、配置入口、鉴权与数据库基类

- **配置红线（`game.config`）**：各节点 `etc/cfg/init.lua` 一律走 `require("game.config").load(schema)`；业务源码禁直接调用 `os.getenv` / `skynet.getenv`；`runtime.env == "prod"` 启动期强阻断 `auth.mode == "dev"`、`gm.client_enabled == true` 与 `http_client.allow_unsafe_direct == true`。
- **登录鉴权（`game.auth`）**：默认 `hmac` 票据为 `account:expire:hex_sig`，`expire` 是到期时间（Unix 整数秒），`hex_sig = HMAC_SHA256_HEX(auth.secret, account .. ":" .. expire)`。服务端先常数时间验签，再按真实时钟校验有效期。`dev` 仅限非生产测试，外部账号平台可接入 `auth.verifier`。
- **ID 分工**：`game.id` 基于 MongoDB `counters` 预取号段，专供对外展示的短数字 ID（如 `player_id`）；海量内部实体走运行期零 DB 的 [game.uuid](gameplay-core.md#uuid-lifetime)。
- **MongoDB 游戏库（`database.game`）**：继承底座 `database.base`（见 [config-and-database.md](../../skynet_base/docs/config-and-database.md)），启动期幂等预建全部业务集合与索引（完整集合与索引定义以 `database/game.lua` 为准）。不在数据库内做业务逻辑，且在 `dev` 环境拦截未登记集合的写操作，倒逼新增集合先规划索引再上线。

---

## 二、`login` + `agent×N` 协作与登录边界

```mermaid
flowchart LR
    GATE["gate (ws_gate)"] -- "login / reconnect / ping" --> LOGIN["game .login (@login)"]
    LOGIN -- "find_one / find_and_modify" --> DB[".database (database.game)"]
    LOGIN -- "全局登录锁" --> REDIS[".redis"]
    LOGIN -- "route.locate" --> AGENT["game .agent_1..N (@agent_1..N)"]
    GATE -- "client / disconnect" --> AGENT
    AGENT -- "KeyedQueue(player_id)" --> PLAYER["Player + PlayerModules"]
    AGENT -- "deliver / kick (微批)" --> GATE
    PLAYER -- "insert / update_fields / inbox" --> DB
```

- **业务上线以 Ready 为准**：完整 `LoginReq` 仅进入 `authed` 态，收到 `ReadyReq` 才切换 `online`，并将一次性上线初始化（`on_login`）与可重复全量同步（`on_ready`）分离（见 [Ready 流程](protocol-and-push.md#ready-flow)）。
- **账号与角色分开写**：封号先定向写 `accounts.ban_until` 再踢人；完整登录仅在首次读取账号表时检查封禁，角色存档只写 `players`，绝不覆盖账号字段。
- **人数软上限**：入口独立令牌桶（登录与重连隔离）控制增长速率，后台低频刷新分 `agent` 有效人数估值；冷启动或样本过期时按令牌桶放行并自动剔除过期满服样本，不做同步全服扇出或精确占位。
- **并发建号防双档**：`login` 在本节点 `in_flight_accounts` 之外叠加 Redis 全局登录锁（`helper.redis_lock`，`game` 启动期强依赖 Redis，运行期抖动降级由唯一索引兜底），首次建号通过 `$setOnInsert + upsert` 幂等落库。
- **玩家串行与活动租约**：`agent` 按 `player_id` 在 `keyed_queue` 内修改玩家状态，客户端请求入队前不让出以保证 FIFO。租约按单调时钟计时，超时后限并发异步卸载。已就绪玩家可经任意健康网关尝试[重连补帧](../../../proto/README.md)。
- **玩家模块化结构**：`player/module.lua` 定义模块基类，`player/modules.lua` 固定模块执行顺序，`player/registry.lua` 在启动期全量校验模块名、请求配对、方法存在性与命令冲突，`player/migrations.lua` 管理一次性有序存档迁移（仅对旧档增量执行，单条成功落标，明确报错即中止）。

---

## 三、`<close>` 过渡态忙守卫哲学

并发登录、重连与宽限期卸载涉及异步 IO（协程让出）。框架刻意采用**「Lua 5.5 `<close>` 忙守卫 + 快速失败 `ErrorCode.BUSY` 可重试」**，而非让慢速过渡操作无限排队堆叠：

- `login` 维护账号级 `in_flight_accounts`，`agent` 维护玩家级 `busy[pid]`（`logging_in` / `reconnecting` / `unloading`）。
- 任何提前 `return` 或异常退出都由 `<close>` 确定性释放忙标记，彻底杜绝“永久卡死”的锁泄漏；客户端收到 `BUSY` 短退避重试即可。

---

## 四、增量存盘、防丢档与优雅停服

`Player` 采用**单调修订号（`dirty_rev` / `saved_rev`）+ 单飞队列外异步 `$set`** 模型，玩家模块严禁直接访问 `.database`：

1. **标脏与无阻塞异步存盘**：模块修改内存状态后调 `self:mark_dirty()`。定时存盘（带随机抖动分散尖峰）先在 `keyed_queue` 内零让出采集脏模块快照、做 BSON 安全校验并深拷贝，**退出队列后**再执行异步写库，存盘网络 IO 不阻塞该玩家后续业务请求。
2. **写后清脏与原子边界**：强制 `update_fields(..., { upsert = false })` 防止意外写出残缺文档；仅当数据库明确返回成功且命中文档后，才推进 `saved_rev`、确认改名状态与事件、异步标记已认领收件箱 `done`（失败只告警留痕，不阻断存档或发信）并取走本批暂存的待发邮件单次调用 `.mail`。写库失败完整保留脏标记待下次重试；`<close>` 守卫保证释放 `saving` 并唤醒等待者。
3. **加载与卸载保护**：读取已有存档时，任一模块 `load()` 抛错即拒绝登录，防止残缺对象覆盖好档。租约到期后若 `flush_save()` 失败，保留内存对象和脏数据，保持 `logged_out = true` 并定时重试落盘。
4. **严格逆序优雅停服与人工重试**：
   - 关服严格按启动顺序逆序逐个关闭服务（`.admin` → `.login` → `.agent_1..N` → 底层依赖如 `.database`）。
   - `Login:close()` 先向本节点所有 Agent 发关服踢人通知（同步置 `closing = true` 拦新登录/重连与业务帧并广播 `KICK_SERVER_SHUTDOWN`），再由各 `Agent:close()` 先完成下线准备（踢出在线玩家、逐模块异常隔离执行一次 `on_logout` 并置 `logged_out = true`、取消定时器），仅对明确完成准备的玩家并发重试存盘；`.database` 由底座 `Service` 先排空在途命令后再断开连接。
   - **区分两类异常**：单个业务模块 `on_logout` 抛错只告警留痕，继续执行其他模块并正常存盘关服；仅当框架异常导致准备未完成或存盘耗尽重试仍失败时，保留脏对象与底层依赖、撤销就绪标记并暂停退出，待人工修复依赖后重新触发停服从失败处继续补存（不重跑 `on_logout`）。
5. **漏标脏开发自检（`save_data_check`）**：开发/灰度环境开启后在卸载前比对内存快照与上次落盘快照，第一时间暴露漏调 `self:mark_dirty()`；生产环境关闭以节省深拷贝开销，但保留脏模块 BSON 安全校验。

---

## 五、BSON 安全规则（`game.bson_util`）

Skynet MongoDB BSON 驱动无法无损表达稀疏数组、整数键映射或混合键表。创角与每次增量存盘前均强制执行 `bson_util.assert_bson_safe`（拦截整数键 map、稀疏数组、混合键表、非法键名/UTF-8、过深嵌套、循环引用及非基础值类型，详见 `bson_util.lua`）。

**标准模式**：内存用整数 ID 作 key 时，在 `dump()` 中通过 `bson_util.to_string_keys` 转字符串键，在 `load(data)` 中通过 `bson_util.to_int_keys` 还原。

---

## 六、内存常驻生命周期与连接会话钩子

同一内存对象可经历多次断线和重连。若卸载存盘失败后玩家在重试成功前完整登录，服务端会复用该对象并清除 `logged_out`，下次卸载可再次触发 `on_logout`。

| 钩子 | 所属阶段 | 触发时机与边界 | 典型用途 |
| --- | --- | --- | --- |
| `on_create()` | 内存常驻 | 首次创角、写入初始文档前 | 初始化新手数据 |
| `load(data)` | 内存常驻 | 从 DB 加载入内存；新模块对旧档须容忍 `data == nil` | 反序列化状态（fail-closed） |
| `dump()` | 内存常驻 | 创角与增量存盘时；无持久化数据可返回 `nil` | 返回 BSON 安全快照 |
| `on_login()` | 连接会话 | 完整登录首次 `ReadyReq` 期间在 `authed` 态执行一次，完成后切 `online` | 一次性上线初始化（勿在此发增量推送抢在全量之前） |
| `on_ready()` | 连接会话 | 每次 `ReadyReq` 在 `online` 态执行（可重入） | 无副作用的全量同步推送 |
| `on_reconnect()` | 连接会话 | 已就绪重连补帧与跨天检查之后 | 必要重连增量提示（勿重发全量） |
| `on_disconnect()` | 连接会话 | 已上线连接断开、顶号或租约到期时（未就绪断线不触发） | 暂停实时交互、停在线定时器 |
| `on_logout()` | 卸载准备 | 租约到期或停服最终落盘前，同次卸载或停服重试存盘时不再触发 | 下线结算（业务须防重）、清理外部登记 |
| `on_new_day(prev, cur)` | 逻辑跨天 | 逻辑日推进时按模块序触发 | 重置每日计数与日常任务 |
| `on_new_week(prev, cur)` | 逻辑跨周 | 逻辑周推进（周一对齐）时按模块序触发 | 重置周常与周限购 |
| `on_inbox(op)` | 延迟投递 | 完整登录处理首批或 `wake_inbox` 唤醒时；认领须返回 `true` | 处理静默离线变更（发奖走普通邮件） |

- **定时器与事件**：玩家定时器托管在 `agent.timer`，回调入 `keyed_queue` 后自动复查对象身份与取消态，登出自动清理，周期任务默认非重入；跨模块解耦统一用 `on_event` / `once_event` / `emit` 并存方法名兼容热修，事件常量集中在 [player/events.lua](../../game/src/lualib/player/events.lua)。
- **路由与存档协同**：跨节点与节点内玩家寻址统一依赖确定性虚拟槽位路由 `game.route`；[改名](external-and-commerce.md)与扣卡复用同一玩家存档，绑定存档的[溢出邮件](gameplay-core.md)只在落盘成功后尝试一次。

---

## 七、逻辑时钟、日历跨天与范本模块

- **时间边界**：业务逻辑一律调用 `game.clock.now()` / `now_ms()`，玩家模块严禁调用 `os.time()`；非 `prod` 环境支持 `datacenter + multicast` 全服务调表，生产与未知环境强拒绝修改偏移。安全验签、TTL、UUID 等基础设施保持使用真实 `os.time()`。
- **纯整数日历与惰性跨天**：`game.calendar` 基于配置的时区与重置偏移执行纯整数跨日/跨周/跨月、开服天数与显式时区日期解析，零 OS 时区依赖；`Player:check_rollover()` 在登录、重连、请求分发、跨玩家调用、GM 与调表时 O(1) 检查，规避零点全服惊群。
- **权威开发范本**：新增玩家模块直接对照 [demo.lua](../../game/src/lualib/player/modules/demo.lua)，涵盖 `class()` 字段与 Sumneko 注释、`requests`/`commands`/`gm` 路由表、错误码返回、即时读配表 `datatable.get`、`mark_dirty()`、跨玩家 `player_call.send`、跨天与 `on_inbox` 完整写法。
