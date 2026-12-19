# Skynet Game 仓库规范

本仓库基于通用底座 `server/skynet_base`（Git Submodule）采用**三层架构**开发游戏服务端。
Talk to me ELI5 by default and go deeper if I ask.

## 三层架构与归属边界

- **第 1 层 `server/skynet_base/`**：跨项目通用 Skynet + Lua 5.5 底座（节点、服务、RPC、热修、`config.loader`、`database.base`、`cluster.auth`、`helper/*`、测试与格式化工具链）。
  - 严禁在 `server/skynet_base/` 引入任何游戏业务语义、协议或专有路径，也严禁为其开设本仓定制分支。
  - 修改底座前先 `git -C server/skynet_base switch main`，遵循「本地联调验证 → 推底座 `main` 等 CI 变绿 → 打新 tag → 本仓切回该 tag」四步纪律（详见 [skynet_base README](server/skynet_base/README.md#六跨项目-submodule-协作与防分叉纪律)）。
- **第 2 层 `server/game_sdk/`**：本游戏领域多节点共用的基础设施（协议与路由推送、玩法核心基础包、商业化与外部风控、配表热载、离线收件箱、GM/审计、`mongodb-orm` 子模块、游戏库基类与运维 HTTP），完整模块索引见 [server/game_sdk/README.md](server/game_sdk/README.md)。
- **第 3 层 `server/<节点>/`**（当前为 `gate` 与 `game`）：具体游戏服节点，互不跨目录引用源码；节点间通过 Skynet Cluster 通信（内网互信统一显式声明 `cluster.auth = "none"`）。
  - `server/gate/`：WebSocket 接入网关（`ws_gate` + `gate.session` + `admin`）。
  - `server/game/`：游戏逻辑节点（`login` + `agent×N` + `schema/` 存档定义 + `player` ORM 模块体系 + `datacheck` + `database.game` + Redis 依赖 + 节点公共服务）。
- **`proto/` 与 `data/`**：客户端与服务端共享的 Protobuf 协议定义（契约见 [proto/README.md](proto/README.md)，入口 [proto/schema.proto](proto/schema.proto)）与纯 Lua 共享配表（由 `game.datatable` 沙箱加载）。

## 编码与协作红线

- 通用 Skynet 编码、目录归纳、热更新与 `SB-*` 避坑规范统一以 [skynet_base 底座文档](server/skynet_base/README.md) 与 [skynet-base Skill](server/skynet_base/.agents/skills/skynet-base/SKILL.md) 为准，配合本仓 [game-sdk Skill](.agents/skills/game-sdk/SKILL.md) 与 `server/game_sdk/docs/` 按需查阅。
- **配置与部署入口**：各节点 `etc/cfg/init.lua` 一律走 `require("game.config").load(schema)`；随环境变化的游戏设置统一写在 `server/deploy/config/`（按 `SKYNET_CFG_OVERRIDE` 覆盖 `common.lua`），环境变量只放 ID、地址与密码文件路径（由 [check_game_sdk.py](.agents/skills/game-sdk/scripts/check_game_sdk.py) 白名单强制校验），其余一律写 `common.lua` 或 `server/deploy/config/`；除 `game/config.lua` 读取 Skynet 路径配置外，禁止在业务代码中直接调用 `os.getenv` / `skynet.getenv`；生产环境严禁 `auth.mode = "dev"`、`gm.client_enabled = true` 或 `http_client.allow_unsafe_direct = true`。部署文件统一放在 `server/deploy/`，个性化参数只写清单 `envs/`，密码只放 `secrets/`，正式服密码严禁进 git；**只有 `game` 的 admin 端口可以映射，只在 `server/deploy/stacks/gm-port.yaml` 里写，绑内网 IP，由安全组只放行 GM 后台**，`gate` 的 admin 端口严禁映射（容器内 admin 可监听 `0.0.0.0` 供同机采集器经容器内网抓指标）。
- **网关与推送通道隔离**：
  - `http.websocket` 仅允许在 `server/gate/src/` 内使用；
  - 直接向 `@gate` 发送 `deliver` / `kick` 仅允许在 `server/game/src/service/agent/` 与 `server/game/src/lualib/player/` 内使用；其余服务推送与踢人一律走 `game.push`，玩家模块内用 `self:send()`。
- **玩家并发、过渡态忙守卫、定时器与持久化**：
  - 修改玩家状态一律在 `agent` 的按 `player_id` 分键串行队列（`keyed_queue`）内执行；登录、重连与宽限期卸载等含异步 IO 的过渡态必须采用 Lua 5.5 `<close>` 忙守卫 + 快速失败 `ErrorCode.BUSY`（可重试），绝不阻塞堆叠。
  - `server/game/src/lualib/player/modules/` 玩家模块内**禁止**直接调用 `.database`、裸 `skynet.call`、`print(`、`os.time(`、手动 `mark_dirty(` 或 `orm.clear_dirty` / `orm.commit_mongo`；持久化模块声明 `Mod.schema` 并直接修改各自独立 `mongodb-orm` 根对象 `self.data`，由框架按模块隔离采集字段级增量合并为一次玩家更新，经 `Agent` 调度、`Database` 顺序落库（单模块采集异常跳过该模块并严重告警，不阻断正常模块与关服；外部故障期间由 `.database` 保留待写并退避重试，待写未排空前重登返回 `ErrorCode.BUSY`，关服排空落库后退出；确定性写入失败时，审计原文后丢弃这一批并告警，不隔离，不阻断登录和关服）。
  - **[ORM 与保存方式分离](server/game_sdk/docs/player-and-modules.md#orm-and-save-strategy)**：`mongodb-orm` 只负责结构定义、写入检查、差异提取与导出，不访问数据库，也不决定保存时机与写法；保存方式按数据归属另选（玩家档定时合并增量写，邮件领取、订单防重、收件箱认领等依赖单文档原子操作的立即写库）。不得把保存策略写进 ORM，也不得因为用了 ORM 就套用玩家的定时存盘流程。
  - **存档演进与发版号**：字段只加不删，不改类型，不改含义；确实要删或改，就写迁移，由兼容测试覆盖；整服共用发版号（开发兜底占位维护在 `server/VERSION`，平时不改；正式发版由发版分支 `vX.Y.Z` tag 或 `APP_VERSION=X.Y.Z` 注入镜像），发版前若存档结构或迁移有变更须执行 `make -C server/game schema-release VERSION=<X.Y.Z>` 并由 `make -C server release-check APP_VERSION=<X.Y.Z>` 校验防漏；上线后版本只往前更新，不回退；存档里只放有上限的数据。
  - **定时器与协程挂起红线**：定时回调内禁止裸 `skynet.sleep`；玩家定时器原则上纯内存同步不让出；确需跨服务/外部 HTTP/DB 慢 IO 的操作必须放 `keyed_queue` 外执行，挂起唤醒后再入队并复查对象存活与定时器取消态；周期任务须防重入叠协程。
- **[防御分级与人工处置](server/game_sdk/docs/reliability-and-defense-levels.md)**：先看能否删掉引入风险的步骤或直接快速失败，再决定加什么防御；同时结合错误后果与输入来源可信度定防御成本（客户端/公开 HTTP 严检；自有后台/可信第三方保契约、超时与资产/验签/防重；内部调用与已校验配表不层层重复校验），接入底层库前先确认已有保障。区分普通业务异常与单模块存盘采集异常（隔离跳过、留痕告警、正常保存其余变更且不阻断关服，禁止因框架重试重跑一次性业务）与底层持久化未接管/故障（未接管由 Agent 保留待交接增量，已接管由 Database 保留并在关服暂停退出直至排空）。守住不多发、不白领、不丢档、不卡死、不失控崩溃。允许展示偏差和可核实的漏发，优先复用部署约束、现有存档和日志。
  - **规则优先由代码自动保证**：约定要求每个人每次都记住，违反时常常不报错。违反后果不轻、实现能收在一两个文件内且不改调用方写法的规则，用接口设计、启动期校验、运行期报错或静态门禁落地；依赖的部署约束同理。代码判断不了的业务语义才写成约定（判断标准见[核心架构原则](server/game_sdk/docs/reliability-and-defense-levels.md#核心架构原则)第 9 条）。
  - **L1 资产与存档**：先校验，后扣减或记领取凭证，再发放。扣费、发放和充值发货回调必须明确返回 `true` 才算成功；购买、消耗、发奖等执行异常或返回非 `true` 时立即停止并留痕，禁止自动回滚、退款或重发。客服核实缺口后在外部 GM 后台补偿。未交接或未落库的正常存档保留待写，绝不静默丢弃（确定性写入失败除外，审计后丢弃）。
  - **L2 登录与会话**：允许重登和短暂时序差异。完整登录按 `LoginRes → ReadyReq → 全量同步 → 增量` 设计，就绪前视为未上线，重复 Ready 可重入。封号先写账号表再踢人，角色存档不得覆盖账号字段。
  - **L3 统计与展示**：允许近似和短暂缺失，缓存与队列有界。在线人数软上限配合令牌桶，不做精确占位或高频全服轮询。
- **数据库与缓存分工原则（少用数据库，不在数据库中做业务逻辑）**：
  - 尽量少碰数据库，**不在数据库中做业务逻辑**（禁止 `$lookup`、复杂聚合管道、多文档事务、启动期全表扫描与热路径高频查询）；数据库只做简单主键/索引存取，仅账号创建、号段发号、个人邮件、充值发货凭证、静默离线变更与 `server_meta` 等极少数真源边界使用 TTL 过期与单文档原子 `find_and_modify`。
  - **三层存储分工（MongoDB → Redis → 进程内存，三者配合）**：
    - **MongoDB 管持久化真源账本**（玩家存档、对外短 ID 发号、发货凭证、个人邮件、静默离线变更、动态开服时间 `server_meta` 等），唯一索引为最终裁判；
    - **Redis 作跨节点共享缓存、分布式锁与临时共享态**（多节点全局登录锁、名片缓存、临时战报等），为 `game` 节点**启动期必需依赖**（连不上直接启动失败，防漏配无锁运行），运行期短暂抖动由调用侧降级兜底并告警；借其持久化避免重启后大量回源数据库；预定、锁等临时协调数据一律带 TTL；设计必须保证 Redis 清库或重启不丢玩家资产，未命中按索引懒回源 MongoDB；
    - **进程内存只作本地热点缓存**：仅缓存不变或短 TTL 的数据并限容（如 LRU），**严禁**缓存“不存在/可用”这类其他节点随时可改变的结论。
  - **ID 分工**：对外短 ID 走号段。内部实体用[物理时钟 UUID](server/game_sdk/docs/gameplay-core.md#uuid-lifetime)，运行期零 DB。保留 30 位时间、16 位节点固定编号、17 位节点共享序列；所有要求 UUID 全局唯一的节点必须共享同一份固定编号登记数据（未来独立分库、合服或跨服须统一登记源或预先划分互不重叠编号段）；依托节点唯一运行部署约束，初始化与序列耗尽均等待进入下一自然秒，禁止透支未来时间戳、按服务占号或截断回绕，批量取号减少 RPC。
- **跨玩家通信、离线投递与增益发放防刷红线**：
  - **防重与对账**：重复请求在业务源头用订单、领取或结算记录拦截，附件在领取时原子认领。按业务号留存应发、已确认结果与未知项。普通发信不另建防重账本。
  - **[充值](server/game_sdk/docs/external-and-commerce.md#gm-payment)**：游戏服向外部 GM 后台申请订单，按后台可信通知至多发货一次。游戏服不重试发货、不做充值补发。
  - **投递**：离线奖励发普通邮件。绑定玩家档的发信（含背包溢出）在对应存档成功后只尝试一次，失败或未知留痕交客服，无持久化发件箱、重登补投或自动重发。静默变更走 `game.inbox` 至多一次认领，滞留项查 `POST /gm/inbox_stuck`。
  - 严禁在玩家协程内对自身调用同步 `game.player_call.call`（防同玩家队列死锁）；跨玩家通知优先使用非阻塞 `game.player_call.send`。
- **配表、业务时间、文本合规与 BSON 安全**：
  - 每次读取配表必须即时调用 `game.datatable.get("<name>")`，**严禁**将返回表或子条目缓存在模块 upvalue 或长期对象字段中；配表热重载坚持按需局部重载，与起服共用同一套 `datacheck` 校验与二次处理；**概率与权重配置禁止浮点数，统一使用万分比整数**（`datacheck` 强断言整数）。
  - 业务时间一律通过 `game.clock.now()` / `now_ms()` 获取，禁止在玩家模块直接调用 `os.time()`（安全验签、TTL、UUID 等基础设施保持使用真实 `os.time()`）；开服时间按动态持久化配置管理（允许未设置起服）。
  - **改名**：前置校验格式、敏感词、重名和改名卡；扣卡后改 `data.name` 并调用 `player:save()`；普通索引查重，偶尔重名可以接受；成功后发事件。榜单、名片允许滞后；扣卡失败或异常留痕告警，交客服人工补卡。
  - 玩家存档由 `mongodb-orm` 在写入期自动完成类型/保留前缀（`__`）/BSON 键与字符串安全校验及整数键 Map / 空容器转换；非 ORM 持久化文档须满足 BSON 规则（整数键映射经 `game.bson_util.to_string_keys` / `to_int_keys` 转换，严禁稀疏数组与混合键表）。
- **[分层文档与门禁同步](server/game_sdk/docs/docs-and-skills-guide.md)（面向人与 Agent 协作）**：`AGENTS.md` 只沉淀跨任务必守的铁律与红线（保持简短）；`SKILL.md` 与 `README.md` 只做按需导航与归属索引；`server/game_sdk/docs/*.md` 与 `proto/README.md` 聚焦**设计思想、契约边界、协作模式与踩坑经验**，**禁止出现源码行号、完整枚举副本或详尽配置默认值表**，具体参数、默认值与实现细节以源码、配表、`.proto` 和单测为唯一真源；能静态扫描的红线优先固化进 [check_game_sdk.py](.agents/skills/game-sdk/scripts/check_game_sdk.py) 随 `make -C server check` 强制拦阻。
- **类与并发**：有状态对象使用 `require("class")()` 并在 `ctor` 显式声明全部字段，补齐具体 Sumneko 类型注释；按实体主键并发防重入须用 `skynet.queue` + `<close>` 守卫；严禁在 Skynet 服务内对子进程管道调用 `skynet.socket.bind`（见底座 [SB-004](server/skynet_base/LESSONS.md#sb-004)）。
- **验证门禁**：仅改规则、文档或技能导航时检查引用、契约一致性和相关 SDK 自检。代码改动交付前运行 `make -C server check`（格式、双层 SDK 自检、全部单元测试与双节点真实集成/故障测试）；改动 Dockerfile 或镜像打包时同步运行 `make -C server build`。
- **预制环境与零联网构建**：同版本 `skynet_base` 预制镜像按干净 tag 在本机跨项目自动复用；`game_sdk` 与全部游戏节点 Dockerfile 严禁外网下载（构建期强制 `BUILD_NETWORK=none`），未来若新增游戏专属系统包或外部 C 库须统一沉入 `server/env/Dockerfile` 继承底座。无网内网开发统一通过 `make -C server export-env` / `import-env` 与 `OFFLINE=1`、`make -C server dev-shell` 完成。
- 当前项目尚未上线，无需兼容旧版本或保留过渡代码；文档只记录最新状态，变更历史由 Git 提交记录承载。
