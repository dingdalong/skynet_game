# `skynet_game`

基于 [skynet_base](server/skynet_base/README.md) 通用底座搭建的**三层架构**游戏服务端（`skynet_base` → `game_sdk` → `gate` + `game`），开箱支持 **WebSocket + 16B 固定帧头 Protobuf + 分片玩家模块 + 增量存盘 + 断线重连回放 + `sharetable` 配表热重载 + 离线收件箱 + 签名 GM / Prometheus 运维面 + 全内网免鉴权 Cluster（`cluster.auth = "none"`）**。

## 架构概览

```mermaid
flowchart LR
    CLIENT["客户端（WebSocket :19100/ws · 16B 帧头 + Protobuf）"] --> GATE["gate 节点（ws_gate :19100 · Cluster :19001 · admin :19201）"]
    GATE -- "Skynet Cluster（login / reconnect / client / ping）" --> GAME["game 节点（login + agent×N · Cluster :19002 · admin :19202）"]
    GAME -- "deliver / kick（outbox 微批 + gate_boot）" --> GATE
    OPS["内部运维 / 监控（127.0.0.1）"] -- "GET /healthz /metrics" --> GATE
    OPS -- "GET /healthz /metrics · HMAC POST /gm/:cmd" --> GAME
    GAME -- "RPC .database（database.game）" --> MONGO[("MongoDB skynet_game（players / accounts / counters / pending_ops）")]
```

### 默认端口一览

| 节点 / 服务 | 默认监听地址与端口 | 用途 |
| --- | --- | --- |
| `gate` WebSocket 接入 | `127.0.0.1:19100` (`/ws`) | 客户端二进制帧接入、单连接限流、会话与真实 IP 管理 |
| `gate` Cluster | `127.0.0.1:19001` | 节点间 Skynet Cluster 通信（`cluster.auth = "none"`） |
| `game` Cluster | `127.0.0.1:19002` | `login` 与 `agent_1..N` 集群通信（`cluster.auth = "none"`） |
| `gate` Admin HTTP | `127.0.0.1:19201` | 内部健康检查 `GET /healthz` 与指标抓取 `GET /metrics` |
| `game` Admin HTTP | `127.0.0.1:19202` | `GET /healthz`、`GET /metrics` 与 HMAC 签名 `POST /gm/:command` |

### 目录与层次职责

| 目录 | 层次与职责 |
| --- | --- |
| `proto/` | 客户端与服务端共享的 Protobuf 协议唯一真源（[proto/README.md](proto/README.md) · 入口 [proto/schema.proto](proto/schema.proto)） |
| `data/` | 客户端与服务端共享的纯 Lua 数据配表（示例 [data/demo.lua](data/demo.lua)），由 `game.datatable` 沙箱加载并共享 |
| `server/skynet_base` | 第 1 层：跨项目通用 Skynet + Lua 5.5 底座（Git Submodule，钉在稳定 tag） |
| `server/game_sdk` | 第 2 层：游戏领域公共层（18 个模块：协议、错误码、路由、推送、跨玩家调用、鉴权、发号、时钟/日历、GM、签名、配表、收件箱、审计、BSON、游戏库与 `admin` HTTP），详见 [server/game_sdk/README.md](server/game_sdk/README.md) |
| `server/gate` | 第 3 层：WebSocket 接入节点（`ws_gate` + `gate.session` + `admin`），承载连接防护、限流、保活与 `gate_boot` 隔离 |
| `server/game` | 第 3 层：游戏逻辑节点（`login` + `agent×N` + `player` 模块体系 + `datacheck` + `database.game` + `admin`），按 `player_id` 串行队列执行业务与增量存盘 |
| `server/tests` | 隔离 `mongo:8.0` 容器 + 真实 `game` / `gate` 双节点集成冒烟与故障演练测试套件 |

## 快速开始

```bash
# 1. 递归拉取底座与 3rd 子模块
git submodule update --init --recursive

# 2. 运行完整验证门禁（格式检查、双层 SDK 自检、全部单元测试与双节点真实集成/故障测试）
make -C server check

# 3. 构建全部运行镜像（skynet-game-gate:local / skynet-game-game:local）
make -C server build
```

## 常用命令

| 命令 | 说明 |
| --- | --- |
| `make -C server check-basic` | 自动格式化变更、格式检查、双层 SDK 自检与 `game_sdk` / `gate` / `game` 全部单测 |
| `make -C server test-integration` | 启动隔离 `mongo:8.0` 容器并运行真实双节点 WebSocket + Protobuf 集成冒烟与故障演练 |
| `make -C server check` | 完整门禁（基础检查 + 全部真实集成测试，与 GitHub Actions `Server CI` 一致） |
| `make -C server build` | 构建底座、`game_sdk`、`gate` 与 `game` 运行镜像（同 tag 底座本机自动跨项目复用，业务层强制 `--network=none`） |
| `make -C server export-env` | 将底座预制环境与 `mongo:8.0` 打包为离线归档（`ENV_ARCHIVE` / `EXPORT_PLATFORM` 可选） |
| `make -C server import-env` | 在无网内网导入离线环境包，随后可带 `OFFLINE=1` 全程断网执行 `build` / `check` / `format` |
| `make -C server dev-shell` | 以离线 `dev` 容器打开交互式开发终端（自带 `skynet` / `lua` / `busted` / `python3`） |
| `make -C server format SCOPE=all` | 格式化全部自有 Lua 与 `.proto` 文件 |
