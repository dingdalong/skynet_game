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
| BSON 键类型转换与安全存档结构校验（非 ORM 文档与改名校验） | `require("game.bson_util")` | [bson_util.lua](../src/lualib/game/bson_util.lua) |
| 纯 Lua MongoDB ORM（自动脏追踪、写入期校验、`$set`/`$unset` 增量与导出） | `require("orm")` | [orm/init.lua](../3rd/mongodb-orm/orm/init.lua) |
| MongoDB 游戏库子类（索引、`dev` 写守卫、玩家顺序写/故障重试/`BUSY`/关服排空与指标） | `database.game` 服务 | [database/game.lua](../src/service/database/game.lua) |
| 玩家存档 Protobuf 定义入口与编译脚本 | `server/game/schema/` · `require("player.save_schema")`（构建期生成，不入仓） | [player.proto](../../game/schema/player.proto) · [gen_save_schema.sh](../../game/tools/gen_save_schema.sh) · [export_schema_release.lua](../../game/tools/export_schema_release.lua) |
| 节点引导（协议、配表、DB/Redis、公共服务、`agent×N`、`login`、`admin`） | `game` 主入口 | [game/src/main.lua](../../game/src/main.lua) |
| 鉴权、建号、封禁/维护、网关保活与服级 GM | `login` 服务 | [login/init.lua](../../game/src/service/login/init.lua) |
| 玩家分片承载、串行队列、回放重连与存盘调度 | `agent` 服务（`agent_1..N`） | [agent/init.lua](../../game/src/service/agent/init.lua) |
| 玩家状态机、按模块独立 ORM 存档与交接、回放环、跨天与收件箱 | `require("player.player")` | [player.lua](../../game/src/lualib/player/player.lua) |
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
    PLAYER -- "insert / load_player / save_player / flush_player / inbox" --> DB
```

- **业务上线以 Ready 为准**：完整 `LoginReq` 仅进入 `authed` 态，收到 `ReadyReq` 才切换 `online`，并将一次性上线初始化（`on_login`）与可重复全量同步（`on_ready`）分离（见 [Ready 流程](protocol-and-push.md#ready-flow)）。
- **账号与角色分开写**：封号先定向写 `accounts.ban_until` 再踢人；完整登录仅在首次读取账号表时检查封禁，角色存档只写 `players`，绝不覆盖账号字段。
- **人数软上限**：入口独立令牌桶（登录与重连隔离）控制增长速率，后台低频刷新分 `agent` 有效人数估值；冷启动或样本过期时按令牌桶放行并自动剔除过期满服样本，不做同步全服扇出或精确占位。
- **并发建号防双档**：`login` 在本节点 `in_flight_accounts` 之外叠加 Redis 全局登录锁（`helper.redis_lock`，`game` 启动期强依赖 Redis，运行期抖动降级由唯一索引兜底），首次建号通过 `$setOnInsert + upsert` 幂等落库。
- **玩家串行与活动租约**：`agent` 按 `player_id` 在 `keyed_queue` 内修改玩家状态，客户端请求入队前不让出以保证 FIFO。租约按单调时钟计时，超时后限并发异步卸载。已就绪玩家可经任意健康网关尝试[重连补帧](../../../proto/README.md)。
- **玩家模块化结构**：`player/module.lua` 定义模块基类，`player/modules.lua` 固定模块执行顺序，`player/registry.lua` 在启动期全量校验模块名（禁止 `.`/`$` 与 `__` 保留前缀）、持久化模块声明的 `schema` 在 `save_schema` 中存在、请求配对、方法存在性与命令冲突，`player/migrations.lua` 管理一次性有序存档迁移（禁止 `__` 保留前缀 ID；支持 ORM 加载前的 `raw_fn` 原始结构迁移与加载后的 `fn` 业务迁移，删除的旧顶层或模块顶层字段会在首次落盘补发 `$unset`，仅对旧档增量执行，单条成功落标，明确报错即中止）。

---

## 三、`<close>` 过渡态忙守卫哲学

并发登录、重连与宽限期卸载涉及异步 IO（协程让出）。框架刻意采用**「Lua 5.5 `<close>` 忙守卫 + 快速失败 `ErrorCode.BUSY` 可重试」**，而非让慢速过渡操作无限排队堆叠：

- `login` 维护账号级 `in_flight_accounts`，`agent` 维护玩家级 `busy[pid]`（`logging_in` / `reconnecting` / `unloading`）。
- 任何提前 `return` 或异常退出都由 `<close>` 确定性释放忙标记，彻底杜绝“永久卡死”的锁泄漏；客户端收到 `BUSY` 短退避重试即可。

---

## 四、按模块独立 ORM 存档、字段级增量与 Database 故障排空

玩家持久化遵循**「ORM 决定保存什么，Agent 决定什么时候保存，Database 负责顺序写入与故障重试」**三层分工，玩家模块严禁直接访问 `.database` 或手动标脏：

1. **按模块独立 ORM 根对象与离线 Schema 生成**：
   - 玩家存档结构由 `server/game/schema/*.proto` 独立维护（与客户端通信协议 `proto/` 解耦），在镜像构建阶段由 `mongodb-orm` 自带工具离线生成 `save_schema.lua`（不入仓，发版时通过 `make -C server/game schema-release VERSION=<版本号>` 导出快照供兼容测试）。
   - `Player` 持有玩家顶层公共元数据根对象 `player.data`（`save_schema.PlayerSave`），每个声明 `Mod.schema` 的持久化模块各自持有独立的 ORM 根对象 `self.data`（无需在公共消息中集中登记所有模块），直接读写字段即自动标脏；纯运行时模块不声明 `schema`（`self.data == nil`）。文档顶层只读标识（`_id`、`player_id`、`_save_seq`）与唯一索引字段 `name` 独立于 `PlayerSave` 外维护。
2. **单模块异常隔离与增量采集交接**：
   - `Agent` 负责定时存盘（首次上线错峰抖动，正常在线周期触发）与 `player:save()` 触发的即时异步存盘；先在 `keyed_queue` 内零让出逐个独立根对象通过 `xpcall` 两阶段异常安全提取独立 `$set`/`$unset` 快照，按 `modules.<mod>.` 前缀合并为一次 MongoDB 单文档更新并分配单玩家递增写序号 `_save_seq`，暂存 `pending_save`。
   - **普通异步存盘**退出 `keyed_queue` 后再调用 `Database:save_player` 提交，其数据库 IO 不阻塞后续客户端请求；**同步确认路径**（如改名 `Player:rename`）在玩家队列内等待落库确认以保证业务一致性。
   - **异常隔离与归属边界**：单模块采集异常时保留该模块脏状态并上报严重告警，其余正常模块仍合并正常落盘，但保守阻断本批需要完整确认的特殊业务（改名、收件箱翻 `done`、待发邮件）；下线/关服交接跳过坏模块告警放行，绝不阻塞玩家释放与停服。仅当 Database 明确拒绝接管时，Agent 保留 `pending_save` 重试；一旦 Database 确认接管（含后续确定性隔离或确认超时），Agent 即释放 `pending_save`，避免双层重复持有。存盘在途期间的新变更由 ORM 继续追踪进入下一批；`<close>` 守卫保证释放 `saving` 并唤醒等待者。
3. **Database 顺序写入、故障重试与读取 `BUSY` 保护**：
   - `database.game` 为存在待写数据的玩家维护按 `player_id` 隔离的 FIFO 写入队列（同玩家严格顺序、不同玩家并发），接管阶段一次性预编码完整更新文档并在重试间复用，立即以确认写关注（`upsert = false`）写入 MongoDB，并校验 `Player` 传入的单调 `_save_seq` 防止断连旧连接上的迟到包覆盖新数据。
   - **可恢复故障**（断连、网络超时、主从切换、写关注错误）保留队头并指数退避重试，恢复后按原序续写；**确定性异常**（文档未命中、非改名写错误）立即隔离该玩家队列阻止后续批次越过并触发严重告警交人工核实；待写总量超安全上限时告警并拒绝新接管，绝不静默丢档。监控指标经 `/metrics` 暴露待写玩家数、批次数、估算字节数、最老等待时长、隔离玩家数与分类失败计数。
   - **读取保护**：`Database:load_player` 在读库前后检查待写队列，并追踪读盘期间是否发生并发写盘（即使对方迅速落库清空待写）；凡命中待写或并发交错一律返回 `busy`，`Agent:login` 映射为 `ErrorCode.BUSY` 阻断陈旧文档与旧 `_save_seq` 加载。
4. **普通交接 vs 特殊业务确认**：
   - 定时存盘、玩家宽限期下线与关服走 `handoff_save()`：只要 Database 确认接管即释放玩家内存对象，数据库短暂不可用时也能正常下线与释放。
   - 改名（`Player:rename`）、收件箱翻 `done` 与绑定存档的待发邮件要求确认落库（`flush_save()`，带有限超时）：若本次无新 ORM 增量但前序异步批次尚未确认落库，先经 `Database:flush_player` 确认排空，绝不提前放行后续动作；改名撞唯一索引直接拒返且不隔离队列、网络异常不入重试队列；确认超时或结果未知时绝不误标收件箱 `done`、绝不自动补发邮件或自动退卡，留痕审计并告警交人工核实。
5. **加载保护、优雅停服与故障保障边界**：
   - 首次创角通过 `orm.export` 合并顶层与各模块完整初始文档并同步插入 MongoDB（初始化失败中止创角）；已有档案加载若发生原始迁移、ORM 结构校验或 `on_load`/`on_create` 异常，立刻 fail-closed 拒绝登录并告警，绝不覆盖原档。
   - 关服按启动逆序逐个关闭服务：`.admin` → `.login`（发关服踢人）→ `.agent_1..N`（先统一踢出在线玩家、逐模块异常隔离执行一次 `on_logout` 并停定时器，再经 `handoff_save()` 交接剩余增量并释放玩家）→ 其余依赖 → `.database` → `.alert`。
   - `.database:close()` 在 MongoDB 不可用时绝不超时丢档：以低频轮询暂停退出并定期输出积压日志与 `shutdown_drain_waiting` 告警（此时 `.alert` 保持 `ready`），待 MongoDB 恢复自动排空后断开退出；存在确定性隔离队列则告警返回失败，交人工核实处置。
   - **故障保障边界**：Database 待写队列保存在进程内存中，覆盖正常运行、正常下线、正常关服与 MongoDB 瞬态断连恢复；依赖同一玩家在集群内唯一写入归属（确定性槽位路由）；若游戏进程本身意外崩溃（如断电或 `SIGKILL`），仍可能丢失最近一次落库之后尚未落盘的内存变更。

---

## 五、BSON 安全规则（`mongodb-orm` 与 `game.bson_util`）

Skynet MongoDB BSON 驱动无法无损表达稀疏数组、整数键映射或混合键表，也不允许字段名含 `.` / `$` / NUL：

- **玩家存档（`mongodb-orm`）**：由 ORM 自动托管并在**写入期实时校验**字段名、类型、ORM 保留前缀（`__`）、非法 BSON 键、含 NUL 字节字符串及非有限浮点数，同时自动完成整数键 Map 与 BSON 字符串键往返转换、空容器持久化及数组整值替换，业务模块无需手写转换或额外全量快照检查。
- **非 ORM 持久化文档（`game.bson_util`）**：邮件、订单、收件箱等非 ORM 集合及角色改名格式检查继续复用 `game.bson_util`（整数键映射经 `to_string_keys` / `to_int_keys` 转换，写入前执行 `assert_bson_safe` / `check_safe_string`）。

---

## 六、内存常驻生命周期与连接会话钩子

同一内存对象可经历多次断线和重连。若交接存盘失败导致玩家滞留内存，在重试成功前完整登录会复用该对象并清除 `logged_out`，下次卸载可再次触发 `on_logout`。

| 钩子 | 所属阶段 | 触发时机与边界 | 典型用途 |
| --- | --- | --- | --- |
| `on_create()` | 内存常驻 | 首次创角，或加载旧档补齐新增持久化模块时 | 初始化新手数据或新模块默认结构 |
| `on_load()` | 内存常驻 | 从 DB 完成 ORM 加载之后（可选，异常 fail-closed 拒登） | 基于 `self.data` 构建运行时缓存与索引 |
| `on_login()` | 连接会话 | 完整登录首次 `ReadyReq` 期间在 `authed` 态执行一次，完成后切 `online` | 一次性上线初始化（勿在此发增量推送抢在全量之前） |
| `on_ready()` | 连接会话 | 每次 `ReadyReq` 在 `online` 态执行（可重入） | 无副作用的全量同步推送 |
| `on_reconnect()` | 连接会话 | 已就绪重连补帧与跨天检查之后 | 必要重连增量提示（勿重发全量） |
| `on_disconnect()` | 连接会话 | 已上线连接断开、顶号或租约到期时（未就绪断线不触发） | 暂停实时交互、停在线定时器 |
| `on_logout()` | 卸载准备 | 租约到期或停服最终交接前，同次卸载或停服重试时不再触发 | 下线结算（业务须防重）、清理外部登记 |
| `on_new_day(prev, cur)` | 逻辑跨天 | 逻辑日推进时按模块序触发 | 重置每日计数与日常任务 |
| `on_new_week(prev, cur)` | 逻辑跨周 | 逻辑周推进（周一对齐）时按模块序触发 | 重置周常与周限购 |
| `on_inbox(op)` | 延迟投递 | 完整登录处理首批或 `wake_inbox` 唤醒时；认领须返回 `true` | 处理静默离线变更（发奖走普通邮件） |

- **定时器与事件**：玩家定时器托管在 `agent.timer`，回调入 `keyed_queue` 后自动复查对象身份与取消态，登出自动清理，周期任务默认非重入；跨模块解耦统一用 `on_event` / `once_event` / `emit` 并存方法名兼容热修，事件常量集中在 [player/events.lua](../../game/src/lualib/player/events.lua)。
- **路由与存档协同**：跨节点与节点内玩家寻址统一依赖确定性虚拟槽位路由 `game.route`；[改名](external-and-commerce.md)与扣卡复用同一玩家存档，绑定存档的[溢出邮件](gameplay-core.md)只在落盘确认成功后尝试一次。

---

## 七、逻辑时钟、日历跨天与范本模块

- **时间边界**：业务逻辑一律调用 `game.clock.now()` / `now_ms()`，玩家模块严禁调用 `os.time()`；非 `prod` 环境支持 `datacenter + multicast` 全服务调表，生产与未知环境强拒绝修改偏移。安全验签、TTL、UUID 等基础设施保持使用真实 `os.time()`。
- **纯整数日历与惰性跨天**：`game.calendar` 基于配置的时区与重置偏移执行纯整数跨日/跨周/跨月、开服天数与显式时区日期解析，零 OS 时区依赖；`Player:check_rollover()` 在登录、重连、请求分发、跨玩家调用、GM 与调表时 O(1) 检查，规避零点全服惊群。
- **权威开发范本**：新增玩家模块直接对照 [demo.lua](../../game/src/lualib/player/modules/demo.lua) 与 [demo.proto](../../game/schema/demo.proto)，涵盖 `class()` 字段与 Sumneko 注释、`schema` 声明与直接修改 `self.data`、`requests`/`commands`/`gm` 路由表、错误码返回、即时读配表 `datatable.get`、跨玩家 `player_call.send`、跨天与 `on_inbox` 完整写法。
