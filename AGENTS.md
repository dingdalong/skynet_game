# Skynet Game 仓库规范

本仓库基于通用底座 `server/skynet_base`（Git Submodule）采用**三层架构**开发游戏服务端。
Talk to me ELI5 by default and go deeper if I ask.

## 三层架构与归属边界

- **第 1 层 `server/skynet_base/`**：跨项目通用 Skynet + Lua 5.5 底座（节点、服务、RPC、热修、`config.loader`、`database.base`、`cluster.auth`、`helper/*`、测试与格式化工具链）。
  - 严禁在 `server/skynet_base/` 引入任何游戏业务语义、协议或专有路径，也严禁为其开设本仓定制分支。
  - 修改底座前先 `git -C server/skynet_base switch main`，遵循「本地联调验证 → 推底座 `main` 等 CI 变绿 → 打新 tag → 本仓切回该 tag」四步纪律（详见 [skynet_base README](server/skynet_base/README.md#六跨项目-submodule-协作与防分叉纪律)）。
- **第 2 层 `server/game_sdk/`**：本游戏领域多个节点共用的配置入口（`game.config`）、16B 固定二进制帧头与 Protobuf 编解码（`game.protocol`）、MongoDB 游戏库基类（`database.game`）与后续游戏公共模块（玩家会话、配表、房间/场景等）。
- **第 3 层 `server/<节点>/`**（当前为 `gate` 与 `game`）：具体游戏服节点，互不跨目录引用源码；节点间通过 Skynet Cluster 通信（内网互信统一显式声明 `cluster.auth = "none"`）。
- **`proto/`**：客户端与服务端共享的 Protobuf 协议定义（入口 `proto/schema.proto`）。

## 编码与协作红线

- 通用 Skynet 编码、目录归纳、热更新与 `SB-*` 避坑规范统一以 [skynet_base 底座文档](server/skynet_base/README.md) 与 [skynet-base Skill](server/skynet_base/.agents/skills/skynet-base/SKILL.md) 为准，配合本仓 [game-sdk Skill](.agents/skills/game-sdk/SKILL.md) 按需查阅。
- **配置入口**：各节点 `etc/cfg/init.lua` 一律走 `require("game.config").load(schema)`；除 `etc/cfg/` 与 `game/config.lua` 外，禁止在业务代码中直接调用 `os.getenv` / `skynet.getenv`。
- **类与并发**：有状态对象使用 `require("class")()` 并在 `ctor` 显式声明全部字段，补齐具体 Sumneko 类型注释；按玩家/实体主键写库须用 `skynet.queue` + `<close>` 守卫防重入；严禁在 Skynet 服务内对子进程管道调用 `skynet.socket.bind`（见底座 [SB-004](server/skynet_base/LESSONS.md#sb-004)）。
- **验证门禁**：改动代码后运行 `make -C server check`（格式、双层 SDK 自检、全部单元测试与双节点真实集成冒烟）；改动 Dockerfile 或镜像打包时同步运行 `make -C server build`。
- **预制环境与零联网构建**：同版本 `skynet_base` 预制镜像按干净 tag 在本机跨项目自动复用；`game_sdk` 与全部游戏节点 Dockerfile 严禁外网下载（构建期强制 `BUILD_NETWORK=none`），未来若新增游戏专属系统包或外部 C 库须统一沉入 `server/env/Dockerfile` 继承底座。无网内网开发统一通过 `make -C server export-env` / `import-env` 与 `OFFLINE=1`、`make -C server dev-shell` 完成。
- 当前项目尚未上线，无需兼容旧版本或保留过渡代码；文档只记录最新状态，变更历史由 Git 提交记录承载。
