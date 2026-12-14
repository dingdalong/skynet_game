# 玩家体系、模块生命周期与增量存盘

本手册说明 `game` 节点的核心业务架构：`game.config` 配置红线、`game.auth` 鉴权、`game.id` 发号、`database.game` 数据库基类、`login` + `agent×N` 双服务分工、`player` / `module` / `registry` / `migrations` 玩家模块化体系、`<close>` 过渡态忙守卫、增量存盘、BSON 约束与逻辑时间/跨天机制。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 游戏配置加载、公共环境变量与生产红线校验 | `require("game.config")` | [config.lua](../src/lualib/game/config.lua) |
| 登录票据签发与校验（`hmac` / `dev` / 自定义 `verifier`） | `require("game.auth")` | [auth.lua](../src/lualib/game/auth.lua) |
| MongoDB 号段式全局字符串 ID 分配器 | `require("game.id")` | [id.lua](../src/lualib/game/id.lua) |
| 逻辑时钟与非生产环境偏移（业务时间唯一入口） | `require("game.clock")` | [clock.lua](../src/lualib/game/clock.lua) |
| 纯整数日历（逻辑跨天、周一对齐跨周、次日零点） | `require("game.calendar")` | [calendar.lua](../src/lualib/game/calendar.lua) |
| BSON 键类型转换与安全存档结构校验 | `require("game.bson_util")` | [bson_util.lua](../src/lualib/game/bson_util.lua) |
| MongoDB 游戏库子类（4 集合索引与 `dev` 写守卫） | `database.game` 服务 | [database/game.lua](../src/service/database/game.lua) |
| 节点引导（协议、配表、DB、`agent×N`、`login`、`admin`） | `game` 主入口 | [game/src/main.lua](../../game/src/main.lua) |
| 鉴权、建号、封禁/维护、网关保活与服级 GM | `login` 服务 | [login/init.lua](../../game/src/service/login/init.lua) |
| 玩家分片承载、串行队列、回放重连与存盘调度 | `agent` 服务（`agent_1..N`） | [agent/init.lua](../../game/src/service/agent/init.lua) |
| 玩家状态机、增量脏追踪、回放环、跨天与收件箱 | `require("player.player")` | [player.lua](../../game/src/lualib/player/player.lua) |
| 玩家模块基类（请求/命令/GM/事件/定时器/钩子） | `require("player.module")` | [module.lua](../../game/src/lualib/player/module.lua) |
| 启动期模块路由表构建与冲突校验 | `require("player.registry")` | [registry.lua](../../game/src/lualib/player/registry.lua) |
| 玩家模块有序注册清单 | `require("player.modules")` | [modules.lua](../../game/src/lualib/player/modules.lua) |
| 有序一次性玩家存档迁移表 | `require("player.migrations")` | [migrations.lua](../../game/src/lualib/player/migrations.lua) |
| 标准示例玩家模块（覆盖全部开发范式） | `require("player.modules.demo")` | [demo.lua](../../game/src/lualib/player/modules/demo.lua) |

---

## 一、配置入口、鉴权、发号与数据库基类

- **配置红线（`game.config`）**：
  - 各节点 `etc/cfg/init.lua` 一律走 `require("game.config").load(schema)`；除 `etc/cfg/` 与 `game/config.lua` 外，禁止业务代码直接调用 `os.getenv` / `skynet.getenv`。
  - 自动校验 `runtime.env`（默认 `"prod"`，支持 `dev` / `staging` / `prod`）、`topology`（非空连续去重 `game_nodes` 与正整数 `agents_per_game`）、`calendar`（`tz_offset_sec` 默认 `+8h`、`reset_offset_sec` 默认 `0`）。
  - **生产环境强阻断**：当 `runtime.env == "prod"` 时，若配置 `auth.mode == "dev"` 或 `gm.client_enabled == true`，启动阶段直接报错退出。
- **登录鉴权（`game.auth`）**：
  - `hmac`（默认）：格式 `account:expire:hex_sig`，基于 `AUTH_SECRET_FILE`（`auth.secret`）先做常数时间 HMAC-SHA256 验签，再基于真实墙钟 `os.time()` 校验过期与 `token_ttl_sec` 上限（默认 `300s`，含 `30s` 跨机时钟偏移容差），并拒绝控制字符、NUL 与非法 UTF-8；`Auth.sign_hmac(account, expire, secret)` 供登录服或测试签发票据。
  - `dev`：仅限非 `prod` 开发测试，去除首尾空白后将 token 直接作为账号名（禁止冒号、控制字符、NUL 与非法 UTF-8）。
  - `auth.verifier`：支持注入自定义函数或导出函数/`.verify` 的模块名以对接第三方账号平台（内部 `pcall` 隔离异常并校验返回账号合法性）。
- **短数字 ID 分配（`game.id`）**：
  - 基于 MongoDB `counters` 集合原子 `find_and_modify`（`$inc = segment_size`，默认每段 `1000`，起始 ID `100001`），专供对外展示的短数字 ID（如 `player_id`）；海量内部实体统一改用运行期 0 DB 的 `game.uuid`（参见 [gameplay-core.md](gameplay-core.md)）。
- **MongoDB 游戏库（`database.game`）**：
  - 继承底座 `database.base`（参见 [config-and-database.md](../../skynet_base/docs/config-and-database.md)），启动时预建全部 7 个集合及索引：
    - `players`：唯一索引 `player_id` 与部分唯一索引 `name`
    - `accounts`：唯一索引 `account` 与 `player_id`
    - `counters`：对外短 ID 号段与节点固定 UUID 编号映射（`uuid_node_seq` / `uuid_node:<node_name>`，按 `_id` 主键，详见 [UUID 容量与发号](gameplay-core.md#uuid-lifetime)）
    - `pending_ops`：复合索引 `(player_id, status, created_at, _id)`、滞留对账索引 `(status, claimed_at)` 与 TTL 索引 `expire_at`（`expireAfterSeconds = 0`）
    - `server_meta`：动态开服时间单文档（`_id = "server"`）
    - `mails`：个人邮件复合索引 `(player_id, created_at, _id)` 与 TTL 索引 `expire_at`（单次发信，无 `biz_key` 唯一索引）
    - `orders`：支付订单复合索引 `(player_id, created_at)` 与滞留对账索引 `(status, claimed_at)`
  - 提供 `update_many_fields` 批量更新命令供 `game.inbox.mark_done` 使用（不提供批量删除，避免误删账本记录）；在 `runtime.env == "dev"` 下，对未在 `known_collections` 登记的集合执行 `write` 或 `find_and_modify` 会立即断言失败，倒逼新集合先登记索引再上线。

---

## 二、`login` + `agent×N` 与玩家模块架构

### 登录设计与实现边界

- **业务上线以 Ready 为准**。完整 `LoginReq` 仅进入已鉴权态（`authed`），收到 `ReadyReq` 才切换上线（`online`），并将一次性上线动作（`on_login`）与可重复的全量同步（`on_ready`）分开，遵守[登录就绪流程](protocol-and-push.md#ready-flow)。
- **账号与角色分开写**。封号先更新 `accounts.ban_until`，落库成功后通知踢人。完整登录仅随首次读账号表检查该字段，已移除尾部复查与补踢；角色下线保存 `players`，其他写入只改自己管理的字段，保证角色存档绝不覆盖账号封禁。
- **人数是软上限**。入口令牌桶控制增长速度，后台每 5 秒低频刷新人数近似值。登录只读最近有效估值，冷启动或过期无有效样本时直接沿用令牌桶放行（零首登同步扇出与等待队列），过期满服样本自动剔除不长期拒登。

### 服务与模块分工

```mermaid
flowchart LR
    GATE["gate (ws_gate)"] -- "login / reconnect / ping" --> LOGIN["game .login (@login)"]
    LOGIN -- "find_one / find_and_modify" --> DB[".database (database.game)"]
    LOGIN -- "route.locate" --> AGENT["game .agent_1..N (@agent_1..N)"]
    GATE -- "client / disconnect" --> AGENT
    AGENT -- "KeyedQueue(player_id)" --> PLAYER["Player + PlayerModules"]
    AGENT -- "deliver / kick (outbox 微批)" --> GATE
    PLAYER -- "insert / update_fields / inbox" --> DB
```

- **`login` 单例服务（`.login` / `@login`）**：
  - 负责登录入口保护：先执行 `game.auth.verify` 与 `game.config.version_at_least` 校验，再经独立令牌桶（`login_bucket` 与 `reconnect_bucket` 各自 `login_rate_capacity = 200`、`login_rate_per_sec = 100`，刷重连不影响真实登录）限流，并只读 5 秒低频定时器刷新的分 agent 有效样本缓存校验 `max_online = 10000`（冷启动无样本或样本超 `15s` 过期时交由令牌桶放行且自动剔除过期满服样本，短暂抖动内保留最近有效样本，GM 与白名单豁免）。
  - 在本节点 `in_flight_accounts` `<close>` 守卫之外，配置 `config.redis` 后自动叠加 `helper.redis_lock` 跨节点全局登录锁（`lock:login:<account>`），多节点并发冲突立即返回 `ErrorCode.BUSY`；Redis 短时不可用时自动降级本节点守卫与 MongoDB 唯一索引兜底。
  - 首次登录通过 `game.id` 申请 `player_id` 并以 `$setOnInsert` + `upsert = true` 幂等写入 `accounts`（多节点并发首登撞唯一索引时自动回读），避免同账号并发首次登录产生双档。
  - 执行封禁（仅在首次读取账号表时基于真实墙钟 `ban_until > os.time()` 检查，无尾部复查）与维护模式（含白名单与 GM 放行，并在 DB 让出后二次检查）校验，最后经 `game.route.locate` 转发至唯一归属的 `agent_N`。
  - 同时承载 `gate` 重启/断网恢复集群通道刷新（SB-002）与服级 GM 命令（维护、配表热更、日志级别、时钟偏移自动同步至多 `game` 节点，以及收件箱投递与滞留查询）。
- **`agent×N` 分片服务（`.agent_1..N` / `@agent_1..N`）**：
  - 由 `game/src/main.lua` 按 `topology.agents_per_game`（默认 `2`）通过 `instance:launch_indexed("agent", N)` 启动并注册集群名 `agent_<index>`。
  - 每个 `agent` 持有一份 `helper.keyed_queue`（按 `player_id` 分键串行）：**所有修改玩家状态的入口**（`login`、`reconnect`、`client`（含在线 `PingReq`）、`disconnect`、`push`/`push_many`/`broadcast`、`kick`/`kick_all`、`player_cmd`、`player_gm`、`wake_inbox`、玩家定时器、租约超时卸载、关服落盘）一律在对应 `player_id` 的串行队列内执行；`client` 在入队前零让出，严格保证单玩家消息 FIFO。
  - **基于活动租约的单一超时生命周期**：`Player` 记录最近一次收到客户端上行消息（含 `PingReq`/`ReadyReq`）或完成登录/重连的单调时间戳 `last_active_at`；`agent` 每 1 秒纯内存巡检一次并按 `player_id` 去重派发至有限并发异步卸载协程（绝不在扫描协程内同步等待存盘 IO），超出 `game.session_timeout_sec`（默认 `300s`，环境变量 `GAME_SESSION_TIMEOUT_SEC`）无活动即自动踢出、触发 `on_disconnect`（若已上线）/ `on_logout`、存盘并卸载；`Agent:reconnect` 仅接受已就绪会话（`online`/`grace`）并在重连入口核对单调时钟，未就绪或过期立即返回 `SESSION_EXPIRED (410)`，不再同步查收件箱。无论断线通知丢失、网关重启还是网络分区，既不会产生永久幽灵在线，已就绪玩家也可在租约期内通过任意网关无缝重连/顶号接管内存对象。
- **玩家模块化结构**：
  - `player/module.lua`（`game.PlayerModule`）：模块基类，声明静态元数据 `name`、`requests`、`commands`、`gm`，提供 `mark_dirty()`、`send()`、`send_mail_after_save()`、`emit()`/`on_event()`/`off_event()`、`timer_after()`/`timer_every()`/`cancel_timer()` 与生命周期钩子。
  - `player/modules.lua`：有序模块注册数组；决定创角、加载、钩子调用、跨天、收件箱消费的确定性顺序。
  - `player/registry.lua`（`Registry.build`）：在 `agent:init()` 期间校验模块名合法（不含 `.` 和 `$`）、无重名、`requests` 不得覆盖系统请求（`PingReq`/`LoginReq`/`ReadyReq`/`ReconnectReq`/`GmReq`）、请求消息有效且配对 `*Res`、全部声明的方法确实存在、无重复请求或玩家 GM 命令，启动即暴露配置错误。
  - `player/migrations.lua`：有序一次性存档迁移列表；新建角色创角时直接将当前 `Migrations.list` 标为已应用，仅对旧存档在 `login` 期间按序执行未应用迁移，单条成功才落标，失败即中止便于修复后下次登录重试。

---

## 三、`<close>` 过渡态忙守卫哲学

并发登录、重连与宽限期卸载涉及异步 MongoDB IO（存在协程让出）。本框架刻意采用**「`<close>` 过渡态忙守卫 + 快速失败 `ErrorCode.BUSY (1001)` 可重试」**设计，而非把慢速过渡调用无限制排进长队列：

- **`login` 账号级守卫**：`in_flight_accounts[account]` 在进入建号/查库前加锁并绑定 Lua 5.5 `<close>` 守卫；并发到达的同账号 `LoginReq` 立即收到 `ErrorCode.BUSY (1001)`。
- **`agent` 玩家级守卫**：`busy[pid]` 标记 `"logging_in"` / `"reconnecting"` / `"unloading"` 三种过渡态，在 `keyed_queue` 内加锁并绑定 `BUSY_GUARD_MT` `<close>` 守卫；在进入队列前与入队后均做检查，冲突时立即返回 `ErrorCode.BUSY`（或由宽限期超时安全让步）。
- **核心收益**：
  - 任何异常或提前 `return` 都由 Lua 5.5 `<close>` 确定性清理状态，绝不泄漏“永久卡死”的忙标记。
  - 客户端收到 `BUSY` 后短暂退避即可重试，避免同账号连点/弱网重传在 DB 抖动期拖垮协程队列。

---

## 四、增量存盘、防丢失机制与开发环境自检

`Player` 采用**单调修订号（`dirty_rev` / `saved_rev`）+ 单飞异步增量 `$set`**模型，严禁玩家模块直接访问 `.database`：

1. **标脏**：模块修改自身状态后调用 `self:mark_dirty()`（递增 `module_dirty_rev[name]`），玩家元信息变更调 `player:mark_meta_dirty()`（递增 `meta_dirty_rev`）。
2. **周期存盘不阻塞业务**：
   - 每个玩家登录成功后按 `save_interval_sec + random(0, save_jitter_sec)`（默认 `300s + [0, 30]s`）调度周期存盘，分散写入尖峰。
   - 触发时先在 `keyed_queue` 内同步执行 `begin_async_save()`：若已有在途存盘（`saving == true`）或无脏数据则直接跳过；否则零让出地对所有 `dirty_rev > saved_rev` 的模块调用 `dump()`、经 `bson_util.assert_bson_safe` 校验并深拷贝成不可变 `SaveSnapshot`，置 `saving = true`。
   - **退出 `keyed_queue` 后**再执行 `commit_save_snapshot(snapshot)` 写 MongoDB，存盘网络 IO 不阻塞该玩家后续客户端请求。
3. **写库安全语义**：
   - 仅更新本次采集到的脏字段（`"modules." .. name` 与元信息字段），且强制 `update_fields(..., { upsert = false })`——**禁止存盘路径意外创建残缺空文档**。
   - 仅当数据库返回 `base_error.succ` 且 `matched == 1` 时，才将 `saved_rev` 推进至快照采集时的修订号（期间新发生的写入使 `dirty_rev > snapshot_rev`，自动保留待下次存盘），若本批包含改名则同步更新 `player.name` 并派发 `player_renamed` 事件，随后执行 `inbox.mark_done(snapshot.done_ids)` 将已认领收件箱条目翻为 `"done"`，并取走本批暂存的 `pending_mails` 向 `.mail` 尝试发送一次（失败或超时不重投，在途期间新增的待发邮件留待下一批落盘后发送）。
   - 若任一脏模块或元信息 `dump` / BSON 校验失败，整次拒绝写入数据库并返回失败（不产生跨模块撕裂写库，也不误标收件箱完成）；若写库失败，`saved_rev` 保持不变，脏标记完整保留等待下次重试；通过 `SAVE_GUARD_MT` `<close>` 守卫释放 `saving` 并唤醒 `flush_save()` 等待者。
4. **Fail-Closed 加载与租约到期落盘保底**：
   - 已有存档加载时，任一模块 `load()` 抛错，`Player:load()` 立即返回 `false` 拒绝登录，**绝不把残缺对象登记进内存，更不会在后续存盘中覆盖线上好档**。
   - 租约到期（`session_timeout_sec` 无上行消息/心跳）执行 `on_logout` + `flush_save()`；若 `flush_save()` 失败，**绝不驱逐内存玩家**，保持 `player.logged_out = true`（确保 `on_logout` 只触发一次且阻断重连/推送）并在 `min(session_timeout_sec, 5)s` 后由巡检定时器自动重试落盘；若玩家此时发起完整 `LoginReq` 则恢复正常在线。
   - 优雅停机按启动逆序逐个关闭服务：`.admin` 停运维入口 → `.login` 停止受理新登录/重连并在 `Login:close()` 向本节点全部 Agent 发送 `shutdown_kick`（同步置 `self.closing = true` 拦截跨节点路由来的登录/重连与业务帧并广播 `KICK_SERVER_SHUTDOWN` 统一踢人；RPC 明确失败时返回 `false` 允许人工重试）→ 逐个 `Agent:close()` 先执行下线准备（踢出剩余在线玩家、按模块隔离执行一次 `on_logout` 并置 `logged_out = true`、取消定时器并冲刷缓冲；单个业务模块 `on_logout` 抛错只记录错误并告警，不阻塞其余模块执行和正常存盘），正向收集明确完成下线准备的玩家再以 `shutdown_save_concurrency = 16` 并发、单玩家最多尝试 `shutdown_save_retries = 3` 次执行存盘 → 最后关闭 `.database` 等底层依赖（底座 `Service` 先等待在途命令归零再调用 `instance:close()` 断开连接）。
   - 若框架队列异常导致玩家未完成下线准备，或任一 `Agent:close()` 存盘耗尽重试仍失败，**不销毁内存玩家对象**，保留脏状态（`logged_out = true` 确保重试仅补存脏档、绝不重跑 `on_logout` 或重复踢人）、写 `shutdown_save_failed` 审计与告警并返回 `false`；底座 `Node:close()` 立即停止关闭后续依赖（`.database` 等保持 `ready`）且 `Node:shutdown()` 保持进程存活、不调用 `os.exit(1)`，同时撤销 `skynet-ready` 就绪标记；待人工修复依赖后再次写入 `skynet-stop` 或执行 `console.sh stop`，跳过已关闭服务从失败处继续补存直至全部关闭并以 `0` 退出。
5. **漏标脏开发环境自检（`game.save_data_check`）**：
   - 开启 `game.save_data_check = true`（环境变量 `GAME_SAVE_DATA_CHECK=1`）后，系统会记录每个模块最近一次落盘快照；卸载前 `check_unsaved_mutations()` 深度比对当前 `dump()` 与上次落盘快照，若数据已变但未标脏则输出告警日志，帮助开发期第一时间定位漏调 `self:mark_dirty()`。

---

## 五、BSON 安全规则（`game.bson_util`）

Skynet MongoDB BSON 驱动无法安全无损表达稀疏数组、整数键 map 或混合键表。`Player` 在首次创角和每次增量存盘前都会强制执行 `bson_util.assert_bson_safe(dumped)`，拒绝以下非法结构：

- 整数键映射（如 `{ [1001] = item }`）或稀疏数组（存在 `nil` 空洞，如 `[1] = "a", [3] = "c"`）
- 同时包含字符串键与整数键的混合表
- 非正整数键（`0`、负数、浮点）或非 string/number 类型键
- 包含 NUL 字节（`\0`）、非法 UTF-8、以 `$` 开头或包含 `.` 的字符串键
- 以 NUL 字节开头的多字节字符串值（避免误判为 BSON 子类型标签）或非法 UTF-8 字符串值
- 根文档为数组或包含整数键
- 嵌套深度超过 `64` 层或包含循环引用
- 包含 `function`、`thread`、`userdata` 等非 BSON 基础值类型

**标准做法**：当业务内存用整数 ID 作 key（如背包格子或物品表 `items[item_id]`）时，在 `dump()` 中通过 `bson_util.to_string_keys(self.items)` 转为字符串键表，在 `load(data)` 中通过 `bson_util.to_int_keys(data.items)` 还原整数键（两者均自带键冲突与非法键校验）。

---

## 六、内存常驻生命周期与网络会话钩子

请严格区分**内存对象存活周期**与**单次连接会话周期**：一次内存常驻期间（登录 → 就绪上线 → 断线进入宽限期 → 重连恢复 → 再次断线 → 宽限期到期卸载）可能经历多次会话钩子，但仅执行一次 `load` 与一次 `on_logout`：

| 钩子 | 所属阶段 | 触发时机与前置条件 | 典型用途 |
| --- | --- | --- | --- |
| `on_create()` | 内存常驻 | 玩家首次创角，写入初始 MongoDB 文档前 | 初始化新手道具、默认配置 |
| `load(data)` | 内存常驻 | 从数据库加载玩家入内存；新模块上线旧档 `data` 可能为 `nil`，须容忍缺省 | 反序列化模块内存状态（fail-closed） |
| `dump()` | 内存常驻 | 创角与增量存盘时调用；无持久化状态可返回 `nil` | 返回可安全写 BSON 的纯表快照 |
| `on_login()` | 连接会话 | 每次完整登录首次 `ReadyReq` 期间在 `authed` 态触发一次，完成后才切换 `online`（重复 `ReadyReq` 不重跑） | 一次性上线初始化（建在线定时器、订阅监听、上线状态准备等；不得依赖此处发增量推送，以免抢在全量之前） |
| `on_ready()` | 连接会话 | 每次 `ReadyReq` 处于 `online` 态时调用（首次紧跟 `on_login()` 切上线之后，重复 `ReadyReq` 可重入） | 无副作用的可重入全量状态同步推送（`sid` 连续分配，紧随发出 `ReadyRes`） |
| `on_reconnect()` | 连接会话 | 已就绪会话每次 `ReconnectReq` 成功后；严格晚于 `ReconnectRes(sid=0)`、回放环补帧、`check_rollover()` | 仅做必要的重连后增量提示（勿重复发全量） |
| `on_disconnect()` | 连接会话 | 已上线（`online`）连接断开、被顶号或租约到期卸载时（未就绪 `authed` 断线不触发） | 暂停强实时交互状态、清理上线定时器（保留玩家内存直至租约到期） |
| `on_logout()` | 内存常驻 | 租约到期或关服卸载、最终 `flush_save()` 之前（保证只触发一次） | 结算离线态、清理外部房间/组队登记 |
| `on_new_day(prev, cur)` | 逻辑跨天 | 逻辑日推进时按模块顺序触发一次 | 重置每日计数与每日任务 |
| `on_new_week(prev, cur)` | 逻辑跨周 | 逻辑周推进（周一对齐）时触发一次 | 重置每周限购/周常进度 |
| `on_inbox(op)` | 延迟投递 | 完整登录排空或 `wake_inbox` 唤醒（含 `authed`/`online`/`grace`）时；认领须返回 `true` | 处理静默离线变更，离线发奖见[普通邮件](gameplay-core.md) |

- **玩家内定时器与事件**：
  - 模块通过 `self:timer_after(delay, "method_name", ...)` / `self:timer_every(interval, "method_name", ...)` 注册的定时器统一托管在 `agent.timer` 上；回调触发时自动进入该玩家 `keyed_queue` 并复查对象身份（防卸载重登 ABA）与 `timer_handles[id]`（防排队期间已被取消），玩家登出（`logged_out = true`）与卸载时自动取消全部定时器，周期回调默认非重入防叠协程。
  - [改名](external-and-commerce.md)的名字与扣卡使用同一玩家存档。与该批存档绑定的[溢出邮件](gameplay-core.md)只在成功后尝试一次，不能在重登时补投。榜单、名片等由事件通知，允许滞后。
  - 模块间解耦使用 `self:on_event(event, "method_name")`、`self:once_event(event, "method_name")` 与 `self:emit(event, ...)`，事件名统一定义在 [player/events.lua](../../game/src/lualib/player/events.lua)，存方法名以兼容热更新，卸载时自动清空。
  - 跨节点与节点内玩家寻址统一依赖确定性虚拟槽位路由 `game.route`，不再维护 `online:player:<pid>` Redis 路由缓存。

---

## 七、逻辑时钟与日历跨天（`game.clock` / `game.calendar`）

- **`game.clock`**：
  - 业务代码获取当前时间一律调用 `clock.now()`（整数秒）或 `clock.now_ms()`（整数毫秒），**玩家模块严禁调用 `os.time()`**。
  - 非 `prod` 环境支持通过 `clock.publish_offset(sec)`（或服级 GM `clock_offset`，支持 `offset_sec` / `add_sec` / `target_time` / `reset`）经 `datacenter + multicast` 全服务同步推进/回拨逻辑时间；生产环境与未知环境强断言拒绝修改偏移。
- **`game.calendar`**：
  - 基于 `config.calendar`（默认 `tz_offset_sec = 8 * 3600`、`reset_offset_sec = 0`，如设为 `5 * 3600` 即每日凌晨 05:00 跨天）执行纯整数算法，零浮点误差与系统时区依赖：
    - `calendar.day_index` / `week_index` / `month_index`：逻辑日/周/月序号
    - `calendar.next_day_start` / `next_week_start` / `next_month_start`：下一次逻辑切换的 Unix 秒时间戳
    - `calendar.day_diff` / `is_same_logic_day` / `is_same_logic_week` / `is_same_logic_month`：逻辑跨期比较
    - `calendar.open_day` / `is_opened`：动态开服天数与开服判定（配合 `game.server_meta`）
    - `calendar.parse_datetime(text, cfg_or_tz)`：按显式 `tz_offset_sec` 解析日期时间串（含闰年校验）
- **跨天触发时机（`Player:check_rollover()`）**：
  - 在 `login`、`reconnect`、每次客户端请求分发前、`player_cmd`、`player_gm` 与 GM `clock_offset` 触发时以 O(1) 检查。
  - 跨天时先更新 `last_day_index` 并 `mark_meta_dirty()`，按模块序执行 `on_new_day`、触发局部事件 `"new_day"`，若玩家处于在线或宽限期（未登出）则发送并写入回放环 `NewDayPush { server_time, day_index }`；跨周时同步更新 `last_week_index`、调用 `on_new_week` 并触发 `"new_week"`。

---

## 八、标准参考模板：`demo.lua`

[server/game/src/lualib/player/modules/demo.lua](../../game/src/lualib/player/modules/demo.lua) 是新增玩家模块的权威范本，单文件演示了全部规范：

- 继承 `player.module`，`ctor` 中显式声明全部状态字段并补齐 Sumneko `---@class` / `---@field`。
- `requests` / `commands` / `gm` 静态路由表声明，与方法名分离以支持热更新。
- `on_echo` 演示入参校验返回业务错误码（`nil, game_error.DEMO_INVALID_TEXT, msg`）、即时读取 `datatable.get("demo")`（不缓存）及修改状态后调用 `self:mark_dirty()`。
- `on_notice` + `on_deliver_notice` 演示跨玩家非阻塞 `player_call.send` 与接收侧 `self:send("NoticePush", ...)`。
- `gm_set_count` 演示玩家级 GM 强参数校验与脏标记；`on_new_day` 演示每日计数清零；`on_inbox` 演示消费 `demo_grant` / `demo_notice` 并返回 `true`。
