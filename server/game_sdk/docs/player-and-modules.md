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

- **配置红线（`game.config`）**：各节点 `etc/cfg/init.lua` 一律走 `require("game.config").load(schema)`，配置按「`common.lua` → `server/deploy/config/<环境>.lua`（`SKYNET_CFG_OVERRIDE`，随环境变化的游戏设置统一写在此处，不再为此新增环境变量）→ 环境变量（ID、地址、密码文件）→ 统一校验」四层叠加；业务源码禁直接调用 `os.getenv` / `skynet.getenv`；`server.area_id`（`AREA_ID`）与 `server.server_id`（`SERVER_ID`）为必填十进制正整数（拒绝小数、科学计数法与前导零，避免库名与部署脚本错位），无默认值，并在归一化阶段统一推导 `database.name`（`skynet_game_<area_id>`）与 `redis.key_prefix`（`skynet_game_<area_id>:`），避免漏配写串库；`runtime.env == "prod"` 启动期强阻断 `auth.mode == "dev"`、`gm.client_enabled == true` 与 `http_client.allow_unsafe_direct == true`。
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
- **账号与角色分开写**：同大区多服共用集合时，`accounts` 按 `{ account, server_id }` 联合唯一隔离各服角色，封号与登录查询均携带本服 `server_id`；封号先定向写 `accounts.ban_until` 再踢人，仅影响当前服角色（封账号由外部平台负责）；完整登录仅在首次读取账号表时检查封禁，角色存档只写 `players`，绝不覆盖账号字段。
- **人数软上限**：入口独立令牌桶（登录与重连隔离）控制增长速率，后台低频刷新分 `agent` 有效人数估值；冷启动或样本过期时按令牌桶放行并自动剔除过期满服样本，不做同步全服扇出或精确占位。
- **并发建号防双档**：`login` 在本节点 `in_flight_accounts` 之外叠加按 `server_id` 分服隔离的 Redis 全局登录锁（`lock:login:<server_id>:<account>`，`helper.redis_lock`，`game` 启动期强依赖 Redis，运行期抖动降级由唯一索引兜底），同大区多服互不阻塞，首次建号通过 `$setOnInsert + upsert` 幂等落库。
- **玩家串行与活动租约**：`agent` 按 `player_id` 在 `keyed_queue` 内修改玩家状态，客户端请求入队前不让出以保证 FIFO。租约按单调时钟计时，超时后限并发异步卸载。已就绪玩家可经任意健康网关尝试[重连补帧](../../../proto/README.md)。
- **玩家模块化结构**：`player/module.lua` 定义模块基类，`player/modules.lua` 固定模块执行顺序，`player/registry.lua` 在启动期全量校验模块名（禁止 `.`/`$` 与 `__` 保留前缀）、持久化模块声明的 `schema` 在 `save_schema` 中存在、请求配对、方法存在性与命令冲突，`player/migrations.lua` 管理一次性有序存档迁移（禁止 `__` 保留前缀 ID；支持 ORM 加载前的 `raw_fn` 原始结构迁移与加载后的 `fn` 业务迁移，统一在 `Player:load` 内执行，跑过任何迁移后下次存盘整份重写，仅对旧档增量执行，单条成功落标，明确报错即中止）。

---

## 三、`<close>` 过渡态忙守卫哲学

并发登录、重连与宽限期卸载涉及异步 IO（协程让出）。框架刻意采用**「Lua 5.5 `<close>` 忙守卫 + 快速失败 `ErrorCode.BUSY` 可重试」**，而非让慢速过渡操作无限排队堆叠：

- `login` 维护账号级 `in_flight_accounts`，`agent` 维护玩家级 `busy[pid]`（`logging_in` / `reconnecting` / `unloading`）。
- 任何提前 `return` 或异常退出都由 `<close>` 确定性释放忙标记，彻底杜绝“永久卡死”的锁泄漏；客户端收到 `BUSY` 短退避重试即可。

---

## 四、按模块独立 ORM 存档、字段级增量与 Database 故障排空

存档系统聚焦三件事：**字段写错由 ORM 当场拦住、外部故障靠 Database 重试、旧数据读不进来靠演进规范与自动兼容测试拦截**。三层分工为「ORM 决定保存什么，Agent 决定什么时候保存，Database 负责顺序写入与故障重试」，玩家模块严禁直接访问 `.database`、手动 `mark_dirty` 或调用 `orm.clear_dirty` / `orm.commit_mongo`。

<a id="orm-and-save-strategy"></a>
**ORM 只是数据工具，保存方式是另一层。** `mongodb-orm` 负责结构定义、写入期检查、字段级差异提取（`$set` / `$unset`）与导出 BSON 安全文档，本身不访问数据库，也不决定什么时候存、用什么写法存。保存方式按数据归属另选：玩家档由 Agent 定时或即时把各模块差异合并成一次写入；邮件领取、订单防重、收件箱认领这类正确性依赖单文档原子操作的数据，在业务发生时立即写库。用了 ORM 不代表要套用玩家的定时存盘流程，保存策略也不能写进 ORM。当前实现边界：只有玩家存档使用 ORM，邮件、订单、收件箱等非 ORM 文档按下文第五节用 `game.bson_util` 检查。玩家存档的具体做法如下：

1. **统一四字段文档与按模块独立 ORM 根对象**：
   - `players` 文档顶层统一只保留四个字段：`player_id`、`_save_seq`、`data`、`modules`。玩家基础信息（含角色名 `data.name`、账号、登录时间、标志位、迁移记录）统一收进 `data`（`PlayerSave`），各持久化模块各自持有独立的 ORM 根对象 `self.data` 并存入 `modules.<mod>`；纯运行时模块不声明 `schema`（`self.data == nil`）。
   - 玩家存档结构由 `server/game/schema/*.proto` 独立维护（与客户端协议 `proto/` 解耦），镜像构建阶段自动执行 [gen_save_schema.sh](../../game/tools/gen_save_schema.sh) 生成 `save_schema.lua`（已移出仓库并加入 `.gitignore`）。
2. **统一加载顺序、自动补默认值、迁移与新模块整份重写及单模块采集隔离**：
   - 已有存档统一通过 `Player:load` 按固定顺序执行：**原始迁移（`apply_raw`）→ 按 schema 补齐缺失字段零值 → ORM 加载 → 业务迁移（`apply`）→ `on_load` / `on_create`**。缺失标量补 `0`/`""`/`false`，缺失 map/array 补 `{}`，已有子消息及容器内子消息递归补齐，单个缺失子消息保持 `nil`；补齐放在 ORM 加载之前因此不会将老存档标脏，并包在 `xpcall` 内确保坏档走正常告警拒登。新号创建路径（`ctor` / `create_initial_doc`）走同一套补齐逻辑，新老存档行为一致。任一环节异常均严格 fail-closed 拒绝登录并告警，绝不覆盖原档。
   - **迁移与新模块整份重写**：只要本次加载跑过任何原始迁移、业务迁移，或为老档补建了新增持久化模块（防止 `on_create` 只写零值或不写字段时模块未落盘、下次登录重复执行 `on_create`），就给玩家打上整份重写标记并触发即时异步存盘；下次存盘直接导出整份 `data` 与 `modules` 以 `$set data`、`$set modules` 写入，不再走增量，从根源消除路径冲突；若整份导出失败，按模块采集异常处理（告警、本次不写、保留标记下次再试）。
   - **普通增量与采集隔离**：`Agent` 负责定时存盘与 `player:save()` 触发的即时异步存盘；在 `keyed_queue` 内零让出逐模块经 `xpcall` 提取独立 `$set`/`$unset` 快照（`data.*` 与 `modules.<mod>.*`），合并为一次 MongoDB 更新并分配单玩家递增写序号 `_save_seq`，暂存 `pending_save`。普通异步存盘退出队列后提交 `Database:save_player`，不阻塞后续客户端请求；单模块采集异常时保留该模块脏状态并严重告警，其余正常模块照常落盘，保守阻断本批收件箱翻 `done` 与待发邮件确认，下线/关服交接跳过坏模块放行绝不卡服。Database 确认接管后即释放 `pending_save`。
3. **Database 顺序写入、确定性丢弃审计与读取 `BUSY` 保护**：
   - `database.game` 为存在待写数据的玩家维护按 `player_id` 隔离的 FIFO 写入队列（同玩家严格顺序、不同玩家并发），接管阶段一次性预编码完整更新文档并在重试间复用，以多数派落盘写关注（`{ w = "majority", j = true, wtimeout = 10000 }`，`upsert = false`）写入 MongoDB，并校验 `Player` 传入的单调 `_save_seq` 防迟到包覆盖新数据。
   - **反转错误分类与确定性丢弃审计**：仅显式列出明确属于数据/结构问题的 MongoDB 错误码（文档过大、路径冲突、类型不匹配、非法字段名、重复键等）以及文档未匹配作为确定性错误；**其余所有未见错误码与网络异常一律按可恢复故障处理，保留队列指数退避重试并告警**。遇到确定性错误时，不隔离玩家队列，而是解码该批更新内容记入 `player_save_dropped` 审计日志（原文超约 1 MiB 时仅记录字段路径与大小）并发严重告警，随后丢弃本批并继续写入后续批次，绝不阻断登录或关服；等待本批确认的调用方收到失败结果（收件箱与邮件按结果不明留痕交客服核实）。待写总量超安全上限时告警并拒绝新接管。
   - **读取保护与文档体积监控**：`Database:load_player` 在读库前后检查待写队列，并拦截读盘期间发生并发写盘的旧快照，命中一律返回 `busy`（映射为 `ErrorCode.BUSY`）；读到文档后估算体积，超过 1 MiB 记录警告日志，超过 4 MiB 上报严重告警。监控指标暴露待写玩家数、批次数、估算字节数、最老等待时长与分类失败计数。
4. **普通交接、特殊业务确认与严格逆序关服**：
   - 定时存盘、改名触发的 `player:save()`、宽限期下线与关服均走异步交接（`handoff_save()`），Database 确认接管即释放玩家内存对象；收件箱翻 `done` 与绑定存档的待发邮件要求确认落库（无新增量时先经 `Database:flush_player` 确认前序批次落库），超时或失败绝不误标 `done` 或补发邮件，留痕交客服核实。
   - 首次创角导出四字段初始文档同步插入 MongoDB。关服按启动逆序依次关闭 `.admin` → `.login` → `.agent_1..N` → 其余依赖 → `.database` → `.boot_lock` → `.redis` → `.alert`；`.database:close()` 低频轮询等待全部待写排空后退出，MongoDB 暂不可用时暂停退出并定期告警，绝不超时丢档；排空完成后才由 `.boot_lock` 释放本实例启动锁并关闭 `.redis`。
   - **故障保障边界**：Database 待写队列保存在进程内存中，覆盖正常运行、正常下线、正常关服与 MongoDB 瞬态断连恢复，依赖确定性路由保证同玩家唯一写入归属；进程意外崩溃仍可能丢失尚未落盘的内存变更。
5. **存档演进规范、整服发版号与自动兼容测试**：
   - 字段只加不删、不改类型、不改含义；确实需要删除或改造结构时编写迁移，并由 `save_compat_spec.lua` 自动兼容测试覆盖（对所有已发布快照及当前协议生成满字段与空存档，验证 `Player:load`、无冲突路径落盘与二次重载一致）。
   - 整服 `gate` / `game` 共用同一发版号：仓库内 `server/VERSION` 保持开发默认占位不动，避免分支合并冲突；正式发版在发版分支按需执行 `make -C server/game schema-release VERSION=<X.Y.Z>`（导出 `.proto` 与元信息快照至 `server/game/tests/schema_releases/<X.Y.Z>/`，无变化自动跳过且不打入运行镜像），完整发版与离线交付步骤见 [architecture-and-deployment.md](architecture-and-deployment.md)。上线后版本只往前演进，不回退；存档内仅存放有界数据。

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
