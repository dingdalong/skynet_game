# `skynet_game`

基于 [skynet_base](server/skynet_base/README.md) 通用底座搭建的**三层架构**游戏服务端（`skynet_base` → `game_sdk` → `gate` + `game`），提供 WebSocket + 16B 固定帧头 Protobuf 接入、`ReadyReq` 登录与断线重连回放、分片玩家模块与增量存盘、`sharetable` 配表局部热载、玩法核心与商业化风控基础包、签名 GM / Prometheus 运维面与全内网免鉴权 Cluster（`cluster.auth = "none"`）。

## 架构概览

```mermaid
flowchart LR
    CLIENT["客户端（WebSocket · 16B 帧头 + Protobuf）"] --> GATE["gate 节点（ws_gate + gate.session + admin）"]
    GATE -- "Skynet Cluster（login / reconnect / client / ping）" --> GAME["game 节点（login + agent×N + .uuid_mgr/.mail/.alert/.http_client + admin）"]
    GAME -- "deliver / kick（微批推送 + gate_boot）" --> GATE
    OPS["内部运维 / 监控（回环地址）"] -- "GET /healthz /metrics" --> GATE
    OPS -- "GET /healthz /metrics · HMAC POST /gm/:cmd" --> GAME
    GAME -- "RPC .database（持久化真源账本）" --> MONGO[("MongoDB")]
    GAME -- "RPC .redis（全局锁与共享缓存）" --> REDIS[("Redis")]
```

> 默认监听端口、超时与限流参数统一维护在各节点配置真源：[gate/etc/cfg/common.lua](server/gate/etc/cfg/common.lua)（[schema.lua](server/gate/etc/cfg/schema.lua)）与 [game/etc/cfg/common.lua](server/game/etc/cfg/common.lua)（[schema.lua](server/game/etc/cfg/schema.lua)）。

### 目录与层次职责

| 目录 | 层次与职责 |
| --- | --- |
| `proto/` | 客户端与服务端共享的 Protobuf 协议唯一真源（契约见 [proto/README.md](proto/README.md)，入口 [proto/schema.proto](proto/schema.proto)） |
| `data/` | 客户端与服务端共享的纯 Lua 数据配表（示例 [data/demo.lua](data/demo.lua)），由 `game.datatable` 沙箱加载并共享 |
| `server/skynet_base` | 第 1 层：跨项目通用 Skynet + Lua 5.5 底座（Git Submodule，钉在稳定 tag） |
| `server/game_sdk` | 第 2 层：游戏领域多节点公共层（协议路由、玩法基础包、商业化风控、配表/收件箱/GM/游戏库与运维 HTTP），模块索引见 [server/game_sdk/README.md](server/game_sdk/README.md) |
| `server/gate` | 第 3 层：WebSocket 接入节点（`ws_gate` + `gate.session` + `admin`），承载连接防护、限流、保活与 `gate_boot` 隔离 |
| `server/game` | 第 3 层：游戏逻辑节点（`login` + `agent×N` + `player` 模块体系 + `datacheck` + `database.game` + Redis 依赖 + 节点公共服务），按 `player_id` 串行队列执行业务与增量存盘 |
| `server/monitoring` | 本地开发监控编排（`include` 底座中心栈与 Alloy 采集端 + `mongo`/`redis`/`game`/`gate`）、游戏告警规则/单测与游戏总览 Grafana 看板（接入说明见 [gm-admin-and-metrics.md](server/game_sdk/docs/gm-admin-and-metrics.md) 与底座 [monitoring.md](server/skynet_base/docs/monitoring.md)） |
| `server/tests` | 隔离 MongoDB / Redis 容器 + 真实 `game` / `gate` 双节点集成冒烟与故障演练测试套件（容器镜像版本见 [server/makefile](server/makefile)） |

## 快速开始

```bash
# 1. 递归拉取底座与 3rd 子模块
git submodule update --init --recursive

# 2. 运行完整验证门禁（格式检查、双层 SDK 自检、监控配置/规则单测、全部单元测试与双节点真实集成/故障测试）
make -C server check

# 3. 构建全部运行镜像（skynet-game-gate:local / skynet-game-game:local）
make -C server build
```

## 常用命令

| 命令 | 说明 |
| --- | --- |
| `make -C server check-basic` | 自动格式化变更、格式检查、双层 SDK 自检与 `game_sdk` / `gate` / `game` 全部单测 |
| `make -C server test-integration` | 启动隔离 MongoDB / Redis 容器并运行真实双节点 WebSocket + Protobuf 集成冒烟与故障演练 |
| `make -C server check` | 完整门禁（基础检查 + 监控规则/配置校验 + 全部真实集成测试，与 GitHub Actions `Server CI` 一致） |
| `make -C server build` | 构建底座、`game_sdk`、`gate` 与 `game` 运行镜像（同 tag 底座本机自动跨项目复用，业务层强制 `--network=none`；可传 `APP_VERSION=X.Y.Z` 注入发版号） |
| `make -C server monitor-up` | 构建镜像、自动生成本地开发密钥到 `build/monitoring/` 并拉起本地监控栈与 `gate`/`game`/`mongo`/`redis` |
| `make -C server monitor-down` | 停止并移除本地监控栈与游戏节点容器 |
| `make -C server monitor-check` | 容器内 `--network none` 校验底座与游戏 Prometheus/Alertmanager/Loki/Alloy 配置、规则单测及看板 JSON |
| `make -C server console NODE=game CMD="top"` | 通过 `skynet-console` 连接本地节点执行现场诊断命令（如 `top`/`diagnose`/`task .agent_1`）或进入 REPL（排查手册见 [diagnostics.md](server/skynet_base/docs/diagnostics.md)） |
| `make -C server release-check APP_VERSION=X.Y.Z` | 发版总门禁（防漏存档快照校验 `schema-release-check` + 全量 `check` + 构建并核验带版本号镜像，供 `vX.Y.Z` tag CI 或任意打包机调用） |
| `make -C server export-release APP_VERSION=X.Y.Z` | 构建并导出 `gate` + `game` 离线发版镜像归档与清单（输出到 `build/`） |
| `make -C server export-env` | 将底座预制环境、测试 MongoDB/Redis 与监控栈镜像打包为离线归档（可选环境变量见 [server/makefile](server/makefile)） |
| `make -C server import-env` | 在无网内网导入离线环境包，随后可带 `OFFLINE=1` 全程断网执行 `build` / `check` / `format` |
| `make -C server dev-shell` | 以离线 `dev` 容器打开交互式开发终端 |
| `make -C server format SCOPE=all` | 格式化全部自有 Lua 与 `.proto` 文件 |
