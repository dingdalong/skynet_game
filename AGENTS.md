# Skynet Game 仓库规范

本仓库基于通用底座 `server/skynet_base`（Git Submodule）采用**三层架构**开发游戏服务端。
Talk to me ELI5 by default and go deeper if I ask.

## 三层架构与归属边界

- **第 1 层 `server/skynet_base/`**：跨项目通用 Skynet + Lua 5.5 底座（节点、服务、RPC、热修、`config.loader`、`database.base`、`cluster.auth`、`helper/*`、测试与格式化工具链）。
  - 严禁在 `server/skynet_base/` 引入任何游戏业务语义、协议或专有路径，也严禁为其开设本仓定制分支。
  - 修改底座前先 `git -C server/skynet_base switch main`，遵循「本地联调验证 → 推底座 `main` 等 CI 变绿 → 打新 tag → 本仓切回该 tag」四步纪律（详见 [skynet_base README](server/skynet_base/README.md#六跨项目-submodule-协作与防分叉纪律)）。
- **第 2 层 `server/game_sdk/`**：本游戏领域多节点共用的基础设施（配置校验 `game.config`、16B 帧头协议与错误码 `game.protocol`/`game.error`、虚拟槽位路由 `game.route`、推送 `game.push`、跨玩家调用 `game.player_call`、鉴权/发号/时钟/日历/GM/HMAC 签名/审计/BSON 工具、配表热载 `game.datatable`、离线收件箱 `game.inbox`、游戏库基类 `database.game` 与运维 `admin` HTTP 服务），详见 [server/game_sdk/README.md](server/game_sdk/README.md)。
- **第 3 层 `server/<节点>/`**（当前为 `gate` 与 `game`）：具体游戏服节点，互不跨目录引用源码；节点间通过 Skynet Cluster 通信（内网互信统一显式声明 `cluster.auth = "none"`）。
  - `server/gate/`：WebSocket 接入网关（`ws_gate` + `gate.session` + `admin`）。
  - `server/game/`：游戏逻辑节点（`login` + `agent×N` + `player` 模块体系 + `datacheck` + `database.game` + `admin`）。
- **`proto/` 与 `data/`**：客户端与服务端共享的 Protobuf 协议定义（契约见 [proto/README.md](proto/README.md)，入口 [proto/schema.proto](proto/schema.proto)）与纯 Lua 共享配表（由 `game.datatable` 沙箱加载）。

## 编码与协作红线

- 通用 Skynet 编码、目录归纳、热更新与 `SB-*` 避坑规范统一以 [skynet_base 底座文档](server/skynet_base/README.md) 与 [skynet-base Skill](server/skynet_base/.agents/skills/skynet-base/SKILL.md) 为准，配合本仓 [game-sdk Skill](.agents/skills/game-sdk/SKILL.md) 与 `server/game_sdk/docs/` 按需查阅。
- **配置入口**：各节点 `etc/cfg/init.lua` 一律走 `require("game.config").load(schema)`；除 `etc/cfg/` 与 `game/config.lua` 外，禁止在业务代码中直接调用 `os.getenv` / `skynet.getenv`；生产环境严禁 `auth.mode = "dev"` 或 `gm.client_enabled = true`。
- **网关与推送通道隔离**：
  - `http.websocket` 仅允许在 `server/gate/src/` 内使用；
  - 直接向 `@gate` 发送 `deliver` / `kick` 仅允许在 `server/game/src/service/agent/` 与 `server/game/src/lualib/player/` 内使用；其余服务推送与踢人一律走 `game.push`，玩家模块内用 `self:send()`。
- **玩家并发、过渡态忙守卫与持久化**：
  - 修改玩家状态一律在 `agent` 的按 `player_id` 分键串行队列（`keyed_queue`）内执行；登录、重连与宽限期卸载等含异步 IO 的过渡态必须采用 Lua 5.5 `<close>` 忙守卫 + 快速失败 `ErrorCode.BUSY`（可重试），绝不阻塞堆叠。
  - `server/game/src/lualib/player/modules/` 玩家模块内**禁止**直接调用 `.database`、裸 `skynet.call`、`print(` 或 `os.time(`；数据持久化一律改内存状态 + 调用 `self:mark_dirty()` 交由增量存盘落库。
- **跨玩家通信、离线投递与增益发放防刷红线**：
  - **增益类发放总原则（宁可少发，不能多发；少发必须能被发现、能补发）**：任何发奖、发道具、发货币、充值发货、邮件领奖、排行/活动结算等增益操作，绝不允许因超时、重连或崩溃重试导致重复发放（多发会被玩家刷成 P0 级运营事故）。凡跨文档或异步发放，必须在业务源头与落库侧建立持久化去重凭证（如唯一订单表、结算进度表、随同一次玩家存档原子落库的已处理凭证），**严禁**仅依赖内存态去重或可被删除后重插的投递记录；同时必须保留审计流水与对账/GM 补发能力。
  - **离线奖励优先走邮件**：不依赖玩家是否在线的离线发奖（运营补偿、排行/活动结算、好友赠礼、离线支付发货等）默认直接落独立邮件集合（按唯一业务来源幂等写入，在线顺手推红点），玩家主动领取时做原子防重；`game.inbox`（`pending_ops`）采用**至多一次原子认领（`pending → claimed → done | failed`）**的静默离线投递通道，绝不删单（仅靠 TTL 过期），仅用于确需静默生效的离线变更，滞留 `claimed` / `failed` 条目通过 `POST /gm/inbox_stuck` 与审计日志对账补发。
  - 严禁在玩家协程内对自身调用同步 `game.player_call.call`（防同玩家队列死锁）；跨玩家通知优先使用非阻塞 `game.player_call.send`。
- **配表、业务时间与 BSON 安全**：
  - 每次读取配表必须即时调用 `game.datatable.get("<name>")`，**严禁**将返回表或子条目缓存在模块 upvalue 或长期对象字段中，否则热重载失效。
  - 业务时间一律通过 `game.clock.now()` / `now_ms()` 获取，禁止在玩家模块直接调用 `os.time()`。
  - 玩家存档须满足 BSON 规则：整数键映射须经 `game.bson_util.to_string_keys` / `to_int_keys` 转换，严禁稀疏数组与混合键表。
- **类与并发**：有状态对象使用 `require("class")()` 并在 `ctor` 显式声明全部字段，补齐具体 Sumneko 类型注释；按实体主键并发防重入须用 `skynet.queue` + `<close>` 守卫；严禁在 Skynet 服务内对子进程管道调用 `skynet.socket.bind`（见底座 [SB-004](server/skynet_base/LESSONS.md#sb-004)）。
- **验证门禁**：改动代码后运行 `make -C server check`（格式、双层 SDK 自检、全部单元测试与双节点真实集成/故障测试）；改动 Dockerfile 或镜像打包时同步运行 `make -C server build`。
- **预制环境与零联网构建**：同版本 `skynet_base` 预制镜像按干净 tag 在本机跨项目自动复用；`game_sdk` 与全部游戏节点 Dockerfile 严禁外网下载（构建期强制 `BUILD_NETWORK=none`），未来若新增游戏专属系统包或外部 C 库须统一沉入 `server/env/Dockerfile` 继承底座。无网内网开发统一通过 `make -C server export-env` / `import-env` 与 `OFFLINE=1`、`make -C server dev-shell` 完成。
- 当前项目尚未上线，无需兼容旧版本或保留过渡代码；文档只记录最新状态，变更历史由 Git 提交记录承载。
