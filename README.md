# `skynet_game`

基于 [skynet_base](server/skynet_base/README.md) 通用底座搭建的游戏服务端最小三层骨架 MVP（`skynet_base` → `game_sdk` → `gate` + `game`），开箱支持 **WebSocket + Protobuf + MongoDB + 全内网免鉴权 Cluster（`cluster.auth = "none"`）**。

## 架构概览

```mermaid
flowchart LR
    CLIENT["客户端（WebSocket + 16B 二进制帧头 + Protobuf）"] --> GATE["gate 节点（:19100 /ws）"]
    GATE -- "Skynet Cluster（auth = none）" --> GAME["game 节点（@game）"]
    GAME -- "RPC .database（database.game）" --> MONGO[("MongoDB skynet_game.players")]
```

| 目录 | 层次与职责 |
| --- | --- |
| `proto/schema.proto` | 客户端与服务端共用的 Protobuf 协议（`PingReq/Res`、`LoginReq/Res`、`ReconnectReq/Res`、`EchoReq/Res` 等） |
| `server/skynet_base` | 第 1 层：跨项目通用 Skynet + Lua 5.5 底座（Git Submodule，钉在稳定 tag） |
| `server/game_sdk` | 第 2 层：游戏领域公共层（`etc/config.path`、`game.config`、`game.protocol`、`database.game`），详见 [server/game_sdk/README.md](server/game_sdk/README.md) |
| `server/gate` | 第 3 层：WebSocket 接入节点，解包 16B 固定二进制帧头后跨节点转发至 `@game` |
| `server/game` | 第 3 层：游戏逻辑节点，按 `player_id` 串行锁读写 MongoDB 玩家存档 |
| `server/tests` | 跨节点真实集成冒烟（隔离 `mongo:8.0` 容器 + 真实 `game` / `gate` + WebSocket Protobuf 探针） |

## 快速开始

```bash
# 1. 递归拉取底座与 3rd 子模块
git submodule update --init --recursive

# 2. 运行完整验证门禁（格式检查、SDK 自检、单元测试与双节点 WS+Protobuf+MongoDB 集成冒烟）
make -C server check

# 3. 构建全部运行镜像（skynet-game-gate:local / skynet-game-game:local）
make -C server build
```

## 常用命令

| 命令 | 说明 |
| --- | --- |
| `make -C server check-basic` | 自动格式化变更、格式检查、双层 SDK 自检与 `game_sdk` / `gate` / `game` 全部单测 |
| `make -C server test-integration` | 启动隔离 MongoDB 容器并运行真实双节点 WebSocket + Protobuf 冒烟 |
| `make -C server check` | 完整门禁（与 GitHub Actions `Server CI` 一致，业务镜像强制 `--network=none`） |
| `make -C server build` | 构建底座、`game_sdk`、`gate` 与 `game` 运行镜像（同 tag 底座本机自动跨项目复用） |
| `make -C server export-env` | 将底座预制环境与 `mongo:8.0` 打包为离线归档（`ENV_ARCHIVE` / `EXPORT_PLATFORM` 可选） |
| `make -C server import-env` | 在无网内网导入离线环境包，随后可带 `OFFLINE=1` 全程断网执行 `build` / `check` / `format` |
| `make -C server dev-shell` | 以离线 `dev` 容器打开交互式开发终端（自带 `skynet` / `lua` / `busted` / `python3`） |
| `make -C server format SCOPE=all` | 格式化全部自有 Lua 与 `.proto` 文件 |
