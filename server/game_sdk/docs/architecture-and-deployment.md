# 系统架构与部署运维指南

本手册提供 `skynet_game` 的**全景架构视图**与**从本地开发到生产上线的部署运维主线**，把代码分层、运行时链路、多机拓扑、网络边界、发版交付与日常运维串成一张地图。各子系统的设计细节与协议契约由对应专题手册维护，具体端口与默认值以各节点 `etc/cfg/common.lua` 为准，环境变量以 [game/config.lua](../src/lualib/game/config.lua)、[game/etc/cfg/schema.lua](../../game/etc/cfg/schema.lua) 及 [server/makefile](../../makefile) 为唯一真源。

---

## 一、三层代码与镜像继承架构

项目采用「通用底座 → 游戏公共层 → 具体节点」三层代码架构，容器镜像严格沿同一层次单向继承，业务层构建强制零联网（`BUILD_NETWORK=none`）：

```mermaid
flowchart TB
    subgraph L1["第 1 层：server/skynet_base（跨项目通用底座 · Git Submodule）"]
        BASE_CODE["Skynet + Lua 5.5 · Node / Service / RPC / Hotfix / Cluster / DB / Redis / Metrics"]
        BASE_OPS["3rd/skynet-console · deploy/healthcheck.lua · deploy/monitoring/（通用监控栈）"]
        BASE_IMG["skynet-base-runtime / dev / formatter（按 tag 复用）"]
    end

    subgraph L2["第 2 层：server/game_sdk（本游戏多节点公共层）"]
        SDK_CODE["协议路由 · 玩法基础包 · 商业化风控 · 配表/收件箱 · GM/审计 · mongodb-orm · database.game · admin"]
        SHARED["共享真源：proto/（客户端协议） · data/（共享配表）"]
        SDK_IMG["skynet-game-sdk-runtime / dev"]
    end

    subgraph L3["第 3 层：业务节点与部署编排（节点间互不跨目录引用源码）"]
        GATE["server/gate → skynet-game-gate:X.Y.Z"]
        GAME["server/game → skynet-game-game:X.Y.Z"]
        DEP["server/deploy（run.sh · Compose 积木 · 分层配置 · 环境清单 · 监控规则与看板）"]
    end

    BASE_IMG --> SDK_IMG
    SHARED --> SDK_IMG
    SDK_IMG --> GATE
    SDK_IMG --> GAME
```

- **归属边界**：第 1 层严禁引入任何游戏业务语义（见 [skynet_base/README.md](../../skynet_base/README.md)）；第 2 层沉淀多节点共享的游戏能力（模块索引见 [game_sdk/README.md](../README.md)）；第 3 层各节点通过 Skynet Cluster 通信，不跨目录直接 `require`。
- **扩展系统依赖约定**：当前 `game_sdk` 零额外系统依赖，直接继承底座预制镜像；未来若需新增游戏专属系统包或第三方 C 库，统一沉入 `server/env/Dockerfile` 继承底座并冻结外网下载，保持业务层构建 `BUILD_NETWORK=none`。

---

## 二、运行时全景架构与核心链路

```mermaid
flowchart LR
    CLIENT["客户端（WebSocket · 16B 帧头 + Protobuf）"] --> GATE

    subgraph GAME_HOST["业务运行面（可横向扩展多台）"]
        GATE["gate 节点（.ws_gate · .alert · .admin）"]
        GAME["game 节点（.login · .agent_1..N · .boot_lock · .database · .redis · .uuid_mgr · .mail · .http_client · .alert · .admin）"]
        CONSOLE["skynet-console（仅 127.0.0.1 现场诊断）"]
        SIDECAR["可选出站代理 Sidecar（公网 HTTPS / 域名解析）"]
        GATE -- "Cluster（login / reconnect / client / ping）" --> GAME
        GAME -- "deliver / kick（微批 + gate_boot）" --> GATE
        GATE -. "容器内回环" .- CONSOLE
        GAME -. "容器内回环" .- CONSOLE
        GAME -- ".http_client（SB-005 防护）" --> SIDECAR
    end

    subgraph DATA_HOST["数据存储面"]
        MONGO[("MongoDB（持久化真源账本）")]
        REDIS[("Redis（全局登录锁与共享缓存）")]
    end

    GAME -- ".database（顺序队列 + 退避重试）" --> MONGO
    GAME -- ".redis（启动强依赖）" --> REDIS

    subgraph OBS_HOST["监控中心面（独立主机）"]
        PROM["Prometheus（指标存储 + 告警计算）"]
        LOKI["Loki（日志 7d · 审计 90d）"]
        AM["Alertmanager（分组 · 抑制 · 路由）"]
        GRAF["Grafana（三层看板 + 告警视图）"]
        PROM --> AM
        PROM --> GRAF
        LOKI --> GRAF
        AM --> GRAF
    end

    ALLOY["每台宿主机唯一采集器：Grafana Alloy（主机 / 容器 / 日志 / 节点 metrics）"]
    GAME_HOST -. "容器内网 IP /metrics + stdout 日志" .-> ALLOY
    DATA_HOST -. "主机/容器指标 + stdout 日志" .-> ALLOY
    ALLOY -- "remote_write" --> PROM
    ALLOY -- "Loki push" --> LOKI

    GM_SYS["外部 GM 后台 / 运维脚本"] -- "内网 HMAC POST /gm/:cmd" --> GAME
    OPS["运维浏览器（内网 / VPN）"] --> GRAF
```

### 核心链路与专题手册索引

| 链路 | 主线职责 | 详细设计与契约 |
| --- | --- | --- |
| 协议与网关接入 | 客户端经 `ws_gate` 接入，完整登录走 `LoginReq → ReadyReq` 就绪隔离，重连支持补帧与跨健康网关恢复 | [proto/README.md](../../../proto/README.md) · [protocol-and-push.md](protocol-and-push.md) |
| 玩家并发与存盘 | `agent×N` 按 `player_id` 串行执行业务，`mongodb-orm` 按模块采集增量，`.database` 顺序落库并在故障期退避重试、关服排空 | [player-and-modules.md](player-and-modules.md) · [reliability-and-defense-levels.md](reliability-and-defense-levels.md) |
| 三层存储分工 | MongoDB 管持久化真源（唯一索引裁判），Redis 管跨节点全局锁与共享缓存（`game` 启动必需），进程内存仅作有界热点缓存 | [AGENTS.md](../../../AGENTS.md) · [config-and-database.md](../../skynet_base/docs/config-and-database.md) |
| 配表、玩法与商业化 | `sharetable` 沙箱配表按需局部热载；对外短 ID 走号段、内部实体走零 DB UUID；公网 HTTP 经 `.http_client` + Sidecar；充值由外部 GM 后台控单 | [datatable-and-inbox.md](datatable-and-inbox.md) · [gameplay-core.md](gameplay-core.md) · [external-and-commerce.md](external-and-commerce.md) |
| 运维、审计与监控 | `.admin` 暴露 `/healthz`、单飞缓存 `/metrics` 与签名 GM；日志统一走 stdout 经 Alloy 汇入 Loki；`skynet-console` 负责现场即时排障 | [gm-admin-and-metrics.md](gm-admin-and-metrics.md) · [monitoring.md](../../skynet_base/docs/monitoring.md) · [diagnostics.md](../../skynet_base/docs/diagnostics.md) |

---

## 三、生产多机拓扑与网络暴露边界

### 1. 分机部署角色

```mermaid
flowchart LR
    A["游戏机 A（gate / game 容器 + Alloy）"] --> CENTER
    B["游戏机 B（gate / game 容器 + Alloy）"] --> CENTER
    D["数据机（MongoDB / Redis 容器 + Alloy）"] --> CENTER
    CENTER["监控中心机（Prometheus · Loki · Alertmanager · Grafana + 自身 Alloy）"]
    OPS["运维浏览器（内网 / VPN）"] --> CENTER
```

- **业务机**：运行 `gate` 与 `game` 容器（规模增长时可拆分为独立网关机与逻辑机）；如需请求公网 HTTPS/第三方审核与支付接口，同机或内网部署出站代理 Sidecar（见 [external-and-commerce.md](external-and-commerce.md)）。
- **数据机**：运行 MongoDB（持久化真源）与 Redis（AOF/RDB 持久化，减少重启回源数据库）。
- **监控中心机**：单独部署一套中心栈（底座 [compose.center.yaml](../../skynet_base/deploy/monitoring/compose.center.yaml)），挂载本仓 [prometheus/rules](../../deploy/monitoring/prometheus/rules) 与 [grafana/dashboards](../../deploy/monitoring/grafana/dashboards)，避免与游戏争抢内存和磁盘，且业务机故障时监控仍能报出掉线。小规模阶段可暂与数据机合布，代价是同机故障时失去观测。
- **宿主机采集端（Alloy）**：**每台运行 Docker 的机器（含监控中心机自身）各部署一个独立 Alloy 容器**（底座 [compose.agent.yaml](../../skynet_base/deploy/monitoring/compose.agent.yaml)），统一采集主机指标、容器指标、全部容器 stdout 日志与打标节点的 `/metrics` 并推送中心端。容器标签约定、Docker `json-file` 轮转 `daemon.json`、日志留存与平台差异详见 [monitoring.md](../../skynet_base/docs/monitoring.md)。

### 2. 网络分区与端口暴露红线

具体默认端口号见 [gate/etc/cfg/common.lua](../../gate/etc/cfg/common.lua) 与 [game/etc/cfg/common.lua](../../game/etc/cfg/common.lua)，可覆盖环境变量见 [game/config.lua](../src/lualib/game/config.lua)、[game/etc/cfg/schema.lua](../../game/etc/cfg/schema.lua) 及监控 compose 文件，部署时严守以下暴露面分区：

| 端口 / 端点 | 所属组件 | 允许暴露范围 | 安全约束 |
| --- | --- | --- | --- |
| WebSocket 客户端入口 | `gate`（`.ws_gate`） | 公网（生产前置 TLS/LB 终结 `wss://`） | 入口限流、帧长/握手超时与连接上限保护 |
| Skynet Cluster 节点互通 | `gate` / `game` | 仅受信任私网 / 安全组白名单 | 内网互信显式声明 `cluster.auth = "none"`，**严禁暴露公网**（见 [network.md](../../skynet_base/docs/network.md)） |
| 运维 HTTP（`/healthz`、`/metrics`、`POST /gm/:cmd`） | `gate` / `game`（`.admin`） | 仅容器内网（供同机 Alloy 抓取）或受控私网 GM 网关 | 容器内可绑 `0.0.0.0`；**只有 `game` 的 admin 端口可以映射，只在 [gm-port.yaml](../../deploy/stacks/gm-port.yaml) 里写，绑内网 IP，由安全组只放行 GM 后台**，`gate` 的 admin 端口严禁映射，也禁止游戏服务使用 `network_mode: host`（由 [check_game_sdk.py](../../../.agents/skills/game-sdk/scripts/check_game_sdk.py) 强制拦截）；GM 强制 HMAC 验签 |
| 现场诊断控制台 | `gate` / `game`（`skynet_console`） | 仅容器内 `127.0.0.1` | 源码硬断言仅绑回环，不映射宿主机；经容器 `exec` 进入操作 |
| 数据库与缓存 | `MongoDB` / `Redis` | 仅业务机可访问的内网段 | 启用认证密钥，绝不开放公网 |
| 监控接收端口（`remote_write` / `Loki push`） | 监控中心 `Prometheus` / `Loki` | 仅允许各宿主机 Alloy 所在内网访问 | 默认只绑 `127.0.0.1`，多机部署通过 `CENTER_BIND_HOST`（或 `PROMETHEUS_BIND_HOST` / `LOKI_BIND_HOST`）改为内网 IP 并按安全组放行；未启用 Prometheus lifecycle 关闭接口 |
| Grafana / Alertmanager Web | 监控中心 `Grafana` / `Alertmanager` | 仅内网 / VPN | `GRAFANA_ADMIN_PASSWORD` 为必填项（缺省直接启动失败，无默认弱口令）；多机可通过 `GRAFANA_BIND_HOST` / `CENTER_BIND_HOST` 绑定内网地址 |
| Alloy 自身 HTTP | 每台宿主机 `Alloy` | 仅宿主机 `127.0.0.1` | 仅供本机健康检查，不对外开放 |

---

## 四、部署前置准备与生产红线

1. **只读密钥文件注入与必填管理口令**：业务密钥通过 Compose `secrets` 挂载为容器内只读文件（不在命令行或镜像层明文固化），正式服须在 `server/deploy/secrets/prod/` 准备 `mongo.password`、`redis.password`、`auth.secret`、`admin.secret`（具体部署清单与操作步骤见 [server/deploy/README.md](../../deploy/README.md)），并显式配置 `GRAFANA_ADMIN_PASSWORD`。
2. **只读共享配表与配置分层**：业务容器只读挂载 `data/` 目录，确保配表变更受控发布并通过两段式 `datacheck` 校验；随环境变化的游戏设置写入 `server/deploy/config/` 并打入镜像（`dev.lua` / `prod.lua`）。
3. **生产环境自动阻断项**：`runtime.env == "prod"` 下 [game/config.lua](../src/lualib/game/config.lua) 在启动期强制拦截 `auth.mode = "dev"`、`gm.client_enabled = true` 与 `http_client.allow_unsafe_direct = true`。
4. **节点与数据唯一性前提**：
   - 同一拓扑内每个 `game` 节点名（`node.name`）保持单实例运行，路由表（`topology.game_nodes` / `agents_per_game`）在所有 `gate` 与 `game` 节点间必须一致（见 [protocol-and-push.md](protocol-and-push.md)）；`game` 节点通过 [boot_lock/init.lua](../src/service/boot_lock/init.lua) 在 Redis 获取带 TTL 续期的启动锁（`lock:boot:<server_id>:<node>`），自动拦截同服双开并在 Redis 重启丢键后重新占回、发现异主占用时发严重告警；监控侧 `instance` 自动合成 `<host>/<node>` 防止多机同名节点冲突；
   - 凡要求内部 UUID 全局唯一的节点，必须共享同一份固定节点编号登记源或预先划分互不重叠的编号段（见 [gameplay-core.md](gameplay-core.md#uuid-lifetime)）；
   - 生产宿主机按 [monitoring.md](../../skynet_base/docs/monitoring.md) 配置全局 Docker `json-file` 日志轮转并为各业务容器设置合理 `mem_limit`。

---

## 五、开发、发版与离线交付流程

```mermaid
flowchart LR
    DEV["本地开发：make -C server check / up"] --> SNAP["存档有变更：schema-release VERSION=X.Y.Z"]
    SNAP --> REL["发版门禁：vX.Y.Z tag / release-check"]
    REL --> PUSH["在线交付：推送 gate:X.Y.Z 与 game:X.Y.Z"]
    REL --> TAR["离线交付：export-release 归档镜像与清单"]
```

| 场景 | 标准入口 | 说明与细节入口 |
| --- | --- | --- |
| 本地开发与全量自检 | `make -C server check` · `make -C server build` | 格式检查、双层 SDK 自检、全部单测、监控配置/规则单测/compose 校验、真实双节点集成与故障测试，与 [server-ci.yml](../../../.github/workflows/server-ci.yml) 一致 |
| 本地全套 / 共享机 / 正式服运行 | `make -C server up` / `down` · `server/deploy/run.sh` | 统一部署入口、一机多开、清库、热修与运维交付清单详见 [server/deploy/README.md](../../deploy/README.md) |
| 正式发版与防漏快照 | `schema-release` → `release-check APP_VERSION=X.Y.Z` | 整服 `gate`/`game` 共用发版号；存档结构或迁移有变更时先留存快照再发版（演进原则见 [player-and-modules.md](player-and-modules.md)，CI 流水线见 [server-release.yml](../../../.github/workflows/server-release.yml)） |
| 离线生产镜像与部署包分发 | `make -C server export-release APP_VERSION=X.Y.Z` | 导出 `skynet-game-gate:X.Y.Z` / `skynet-game-game:X.Y.Z` 镜像归档、无源码部署包（不含 `local.env` 与 `secrets/`）与校验清单至 `build/` |
| 无网内网开发准备 | `make -C server export-env` → `import-env` + `OFFLINE=1` | 一次打包底座预制环境镜像、测试 `MongoDB`/`Redis` 与 `images.env` 全部监控镜像，导入后全程断网构建测试（变量详见 [skynet_base/README.md](../../skynet_base/README.md)） |

---

## 六、日常运维：启停顺序、热载热修与现场排障

### 1. 启停顺序与依赖

- **启动顺序**：基础设施（`MongoDB`、`Redis`、可选出站代理 `Sidecar`）就绪 → 启动 `game` 节点（等待 `/healthz` 就绪，期间完成索引预建、配表校验与 Redis 连通性检查）→ 启动 `gate` 节点（等待 `/healthz` 就绪并开放客户端接入）。监控中心与各机 `Alloy` 独立启停，不阻塞游戏服启动。
- **优雅停服顺序**：先向 `gate` 触发优雅停服（截断新接入并通知断线），待 `gate` 退出后再向 `game` 触发优雅停服；标准入口为 `sh server/deploy/run.sh <环境> stop`（底座 `entrypoint.sh` 将 `SIGTERM`/`SIGINT` 翻译为 `control_dir/skynet-stop` 并等待优雅退出，绝不强杀）。
- **节点内服务关服逆序**：底座 `Node` 严格按启动逆序关闭服务（见 [gate/src/main.lua](../../gate/src/main.lua) 与 [game/src/main.lua](../../game/src/main.lua)）：
  - `gate`：`.admin` → `.ws_gate` → `.alert`；
  - `game`：`.admin` → `.login` → `.agent_1..N`（玩家增量交接落库）→ `.http_client` → `.mail` → `.uuid_mgr` → `.database`（等待全部待写排空，DB 暂不可用时保持等待并告警，绝不超时丢档）→ `.boot_lock`（存档排空后只删本实例启动锁）→ `.redis` → `.alert`。

### 2. 热载、热修与现场诊断

- **配表局部热重载**：更新共享 `data/` 文件后调用签名 `POST /gm/reload_data`，经两段式校验原子发布并尝试同步其他 `game` 节点，失败不污染线上快照（详见 [datatable-and-inbox.md](datatable-and-inbox.md) 与 [gm-admin-and-metrics.md](gm-admin-and-metrics.md)）。
- **逻辑代码热修**：按底座控制文件机制触发受控文件热修，编码时遵守底座热修规范（详见 [patterns.md](../../skynet_base/docs/patterns.md)）。
- **告警、日志与现场排查**：
  - 发现告警或指标异常时，统一从 Grafana 默认首页「监控总览」进入，经顶部导航切换三层看板（游戏总览 / Skynet 节点 / 主机与容器）、内置告警与 Loki 实时日志定位层级，再进入目标容器使用 `skynet-console` 执行 `top`、`task`、`netstat`、`cmem` 或一次性 `diagnose` 留存工单现场；完整「症状 → 看板 → 命令」排查路径见 [diagnostics.md](../../skynet_base/docs/diagnostics.md)。
  - **主动下线或改名节点**：由于 `TargetMissing` 回看 24 小时历史目标，主动下线或改名节点时请在 Alertmanager / Grafana 为对应 `instance` 添加 24 小时静默。
  - 涉及经济/邮件/支付/确定性存盘丢弃等 L1 异常，严禁依赖自动回滚或补发，统一结合 Loki `{kind="audit"}` 审计日志、存档与业务记录人工核账处置（见 [reliability-and-defense-levels.md](reliability-and-defense-levels.md) 与 [gm-admin-and-metrics.md](gm-admin-and-metrics.md)）。
