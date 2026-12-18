# `skynet_game`

基于 [skynet_base](server/skynet_base/README.md) 通用底座搭建的**三层架构**游戏服务端（`skynet_base` → `game_sdk` → `gate` + `game`），提供 WebSocket + 16B 固定帧头 Protobuf 接入、`ReadyReq` 登录与断线重连回放、分片玩家模块与增量存盘、`sharetable` 配表局部热载、玩法核心与商业化风控基础包、签名 GM、三层可观测监控栈与纯 Lua 现场诊断控制台。

## 架构鸟瞰

```mermaid
flowchart LR
    CLIENT["客户端（WebSocket · 16B 帧头 + Protobuf）"] --> GATE["gate 节点（.ws_gate · .admin）"]
    GATE -- "Cluster（login / reconnect / client / ping）" --> GAME["game 节点（.login · .agent×N · 公共服务 · .admin）"]
    GAME -- "deliver / kick（微批推送 + gate_boot）" --> GATE
    GAME -- ".database（真源账本）" --> MONGO[("MongoDB")]
    GAME -- ".redis（全局锁与共享缓存）" --> REDIS[("Redis")]
    ALLOY["Grafana Alloy（每机唯一采集器）"] -. "容器内网 /metrics + stdout 日志" .- GATE
    ALLOY -. "容器内网 /metrics + stdout 日志" .- GAME
    ALLOY -- "指标 / 日志" --> OBS["监控中心（Prometheus · Loki · Alertmanager · Grafana）"]
    GM["外部 GM / 运维（内网 HMAC）"] -- "POST /gm/:cmd" --> GAME
```

> 完整运行时架构、多机生产拓扑、端口暴露红线、启停顺序与发版/离线交付流程见 **[系统架构与部署运维指南](server/game_sdk/docs/architecture-and-deployment.md)**。默认端口见 [gate/etc/cfg/common.lua](server/gate/etc/cfg/common.lua) 与 [game/etc/cfg/common.lua](server/game/etc/cfg/common.lua)，环境变量真源见 [game/config.lua](server/game_sdk/src/lualib/game/config.lua) 与 [game/etc/cfg/schema.lua](server/game/etc/cfg/schema.lua)。

## 文档导航

| 想看什么 | 入口文档 |
| --- | --- |
| 全景架构、多机部署拓扑、网络端口红线、发版与日常运维 | [系统架构与部署运维指南](server/game_sdk/docs/architecture-and-deployment.md) |
| 本地全套、共享开发机与正式服部署操作、ID 分配表与运维清单 | [部署与运维指南](server/deploy/README.md) |
| 游戏公共层专题手册与全部模块源码索引 | [server/game_sdk/README.md](server/game_sdk/README.md) |
| 客户端线协议、16B 帧头、错误码与重连补帧契约 | [proto/README.md](proto/README.md) · [proto/schema.proto](proto/schema.proto) |
| 跨项目通用底座、预制镜像、监控栈接入与线上排障手册 | [server/skynet_base/README.md](server/skynet_base/README.md) · [monitoring.md](server/skynet_base/docs/monitoring.md) · [diagnostics.md](server/skynet_base/docs/diagnostics.md) |
| 仓库开发红线与协作纪律（面向人与 Agent） | [AGENTS.md](AGENTS.md) |

## 目录职责

| 目录 | 层次与职责 |
| --- | --- |
| `proto/` | 客户端与服务端共享的 Protobuf 协议唯一真源 |
| `data/` | 客户端与服务端共享的纯 Lua 数据配表（示例 [data/demo.lua](data/demo.lua)），由 `game.datatable` 沙箱加载 |
| `server/skynet_base` | 第 1 层：跨项目通用 Skynet + Lua 5.5 底座（Git Submodule，含 `skynet-console` 与通用监控栈） |
| `server/game_sdk` | 第 2 层：游戏领域多节点公共层（协议路由、玩法基础包、商业化风控、配表/收件箱、GM/审计、`mongodb-orm`、`database.game`、`admin`） |
| `server/gate` | 第 3 层：WebSocket 接入网关节点（`ws_gate` + `gate.session` + `admin`） |
| `server/game` | 第 3 层：游戏逻辑节点（`login` + `agent×N` + `player` 模块体系 + `schema/` 存档 + `datacheck` + `database.game` + 节点公共服务） |
| `server/deploy` | 统一部署入口（`run.sh`、Compose 积木、分层游戏配置、环境清单、开发密钥、游戏监控规则/单测与看板） |
| `server/tests` | 隔离 MongoDB / Redis 容器 + 真实 `game` / `gate` 双节点集成冒烟与故障演练套件 |

## 快速开始

```bash
# 1. 递归拉取底座与 3rd 子模块
git submodule update --init --recursive

# 2. 运行完整验证门禁（格式检查、双层 SDK 自检、监控校验、全部单测与双节点真实集成/故障测试）
make -C server check

# 3. 构建全部运行镜像（skynet-game-gate:local / skynet-game-game:local）
make -C server build
```

## 常用命令

### 开发与验证

| 命令 | 说明 |
| --- | --- |
| `make -C server check-basic` | 自动格式化变更、格式检查、双层 SDK 自检与 `game_sdk` / `gate` / `game` 全部单测 |
| `make -C server test-integration` | 启动隔离 MongoDB / Redis 容器并运行真实双节点集成冒烟与故障演练 |
| `make -C server check` | 完整门禁（基础检查 + 监控配置/规则单测 + 部署清单与渲染红线校验 + 全部真实集成测试，与 GitHub Actions `Server CI` 一致） |
| `make -C server dev-shell` | 以离线 `dev` 容器打开交互式开发终端 |
| `make -C server format SCOPE=all` | 格式化全部自有 Lua 与 `.proto` 文件 |

### 本地运行、监控与现场诊断

| 命令 | 说明 |
| --- | --- |
| `make -C server up` | 构建镜像并按 `server/deploy/envs/all-in-one.env` 拉起本地全套（`gate`/`game`/`mongo`/`redis` + 监控栈）；可传 `ENV=dev` 起共享机私服 |
| `make -C server down` | 按对应部署清单优雅停服并移除容器（默认 `ENV=all-in-one`） |
| `make -C server monitor-check` | 容器内 `--network none` 校验底座与游戏监控配置、告警规则单测与看板 JSON |
| `make -C server deploy-check` | 校验 `server/deploy/envs/` 下全部部署清单配置完整合法 |
| `make -C server console NODE=game CMD="top"` | 通过 `skynet-console` 执行诊断命令（支持 `ENV=...`、`OPTS="-w 2"` 或省略 `CMD` 进入 REPL，排障流程见 [diagnostics.md](server/skynet_base/docs/diagnostics.md)） |

### 构建、发版与离线交付

| 命令 | 说明 |
| --- | --- |
| `make -C server build` | 构建底座、`game_sdk`、`gate` 与 `game` 运行镜像（业务层强制 `--network=none`；可传 `APP_VERSION=X.Y.Z`） |
| `make -C server release-check APP_VERSION=X.Y.Z` | 发版总门禁（防漏存档快照校验 `schema-release-check` + 全量 `check` + 构建并核验版本镜像） |
| `make -C server export-release APP_VERSION=X.Y.Z` | 构建并导出 `gate` + `game` 离线发版镜像包、无源码部署包与校验清单至 `build/` |
| `make -C server export-env` | 将底座预制环境、测试 MongoDB/Redis 与监控栈镜像打包为离线归档 |
| `make -C server import-env` | 在无网内网导入离线环境包，随后可带 `OFFLINE=1` 全程断网构建与测试 |
