# 部署与运维指南（`server/deploy/`）

本目录是 `skynet_game` 本地全套、共享开发机与正式服的**唯一部署入口**。系统全景架构、网络边界与服务启停原理见 [architecture-and-deployment.md](../game_sdk/docs/architecture-and-deployment.md)。

## 一、目录结构与职责分工

| 路径 | 职责 | 维护人 / 是否进 git |
| --- | --- | --- |
| [run.sh](run.sh) | 统一命令入口（`check`、`up`、`stop`、`down`、`console`、`hotfix`、`reset-db` 或任意 `docker compose` 子命令） | 程序 · 进 git |
| `stacks/` | 共享 Compose 积木（`game.yaml`、`gm-port.yaml`、`data.yaml`、`game-with-data.yaml`、`reset-db.yaml`、`monitor-center.yaml`、`monitor-agent.yaml`） | 程序 · 进 git |
| `config/` | 分环境游戏配置（[dev.lua](config/dev.lua)、[prod.lua](config/prod.lua)），打入运行镜像，字段对齐由单测强校验 | 项目组 · 进 git |
| `envs/` | 环境清单（`all-in-one.env`、`dev-shared.env`、`dev.env`、`prod.env`）；单机/单服覆写写在 `<环境>.local.env` | 公共清单进 git · `*.local.env` 不进 git |
| `monitoring/` | 本游戏 Prometheus 告警规则与单测、Grafana 游戏总览看板与 [monitoring.env](monitoring/monitoring.env) | 程序 · 进 git |
| `secrets/` | `secrets/dev/` 为开发环境固定密钥；`secrets/prod/` 为正式服密钥 | `dev/` 进 git（私有仓） · `prod/` 严禁进 git |

> 配置叠加顺序：`common.lua` → `config/<GAME_CONFIG>.lua` → 环境变量（ID、地址、密码文件）→ 统一校验。随环境变化的游戏开关一律写入 `config/*.lua`，不再新增环境变量。

---

## 二、大区 ID（`AREA_ID`）与服务器 ID（`SERVER_ID`）分配表

- `AREA_ID` 隔离整个数据库与缓存命名空间（MongoDB 库名 `skynet_game_<AREA_ID>`、Redis 键前缀 `skynet_game_<AREA_ID>:`）；
- `SERVER_ID` 隔离同大区内的角色（`accounts` 按 `account + server_id` 联合唯一）、开服时间（`server_meta` `_id = "server:<SERVER_ID>"`）与 UUID 节点登记名（`<node.name>-<SERVER_ID>`）；
- 两个 ID 均无默认值，缺失直接拒绝启动。新开发者从 **101** 起先登记再使用：

| `AREA_ID` | `SERVER_ID` | 归属 |
| ---: | ---: | --- |
| 1 | 1 | 共享开发机公共服 |
| 99 | 99 | 本机 `all-in-one` 全套（独立数据库，互不冲突） |
| 101 | 101 | 开发者 A（按需登记） |
| 102 | 102 | 开发者 B（按需登记） |

---

## 三、常用模式与命令

### 1. 本机全套（`all-in-one`，自带 MongoDB / Redis / 监控栈）

```bash
make -C server up                           # 构建镜像并启动全套（Grafana http://127.0.0.1:3000，admin / skynet-dev）
make -C server console NODE=game CMD="top"  # 现场诊断控制台
sh server/deploy/run.sh all-in-one reset-db 99   # 清空 99 大区库与 Redis 键（需在 mongo/redis 运行时执行，即 down 之前）
make -C server down                         # 优雅停服并移除容器
```

### 2. 共享开发机（公共设施 + 公共服 / 开发者私服）

- 拉代码的账号 `umask` 须为 `022`（`077` 会导致容器内 MongoDB / Grafana 无法读取密钥与配置）。
- 公共设施和公共服放在独立代码目录（如 `/srv/skynet_game`，固定在主干），不要放在个人开发目录内。
- 共享机多人并发跑 `make -C server check` 时会共享本机 Docker 守护进程与测试镜像标签，建议错峰或通过 `flock` 串行执行。
- 手改 `*.local.env` 注意文件末尾仅保留一个 LF 换行、不留行尾空白，否则 `make -C server check` 格式检查会报错。

```bash
# 公共设施（MongoDB + Redis + 监控中心 + Alloy，整机只起一次；按需在 dev-shared.local.env 填 DATA_BIND_HOST / CENTER_BIND_HOST）
sh server/deploy/run.sh dev-shared up

# 开发者私服（独立代码目录，在 dev.local.env 填自己的 AREA_ID / SERVER_ID 及共享机内网 IP）
printf 'AREA_ID=101\nSERVER_ID=101\n' > server/deploy/envs/dev.local.env
make -C server up ENV=dev                     # 按 dev-101-101 独立标签构建并启动，互不覆盖
sh server/deploy/run.sh dev logs -f game
sh server/deploy/run.sh dev reset-db 101      # 只清 101 大区，不影响其他大区
```

### 3. 正式服（`prod-<大区>-<服务器>`，无需源码与 `make`）

同一大区的多个逻辑服共用一个部署目录（如 `/data/apps/sg-8/`）与 `secrets/prod/`，每个服在 `envs/prod-<大区>-<服务器>.local.env` 维护自己的 `AREA_ID`、`SERVER_ID`、`IMAGE_TAG`、数据库/Redis 地址与绑定内网 IP：

```bash
sh server/deploy/run.sh prod-8-1 check        # 校验必填变量与密码文件
sh server/deploy/run.sh prod-8-1 up           # 首次自动分配 PORT_FIX（191NN / 193NN）并启动
sh server/deploy/run.sh prod-8-1 stop         # 停服维护（保留容器与端口号，等存盘完成后退出，绝不强杀）
sh server/deploy/run.sh prod-8-1 logs -f game
sh server/deploy/run.sh prod-8-1 console game top
sh server/deploy/run.sh prod-8-1 hotfix game game/src/service/login/init.lua
```

---

## 四、一机多开与日常操作要点

- **自动端口分配（`PORT_FIX`）**：容器内端口全部固定，宿主机仅对外映射客户端 WS `191NN` 与内网 GM `193NN`（`NN` 为两位数 `PORT_FIX`）。首次 `up` 时 `run.sh` 先在锁外拉齐缺失镜像，再通过宿主机锁（Linux 用 `flock`，macOS 用 `mkdir`）保护「取已有容器最大 `skynet.port_fix` 加 1 → `compose create --pull never`」并在建容器成功后写入该服 `local.env`（`create` 失败则保持 `local.env` 不变，并发首次 `up` 自动分到不同端口），此后更新、停服、重启均不再拿锁且端口号不变；超过 `99` 会报错提示手工指定空闲两位数。约定：**停服用 `stop`，永久下线才用 `down` 且先从 GM 后台摘除**。
- **优雅停服与卡死排查**：`stacks/game.yaml` 设置 `stop_grace_period: 8760h`，底座 `entrypoint.sh` 将 `SIGTERM`/`SIGINT` 翻译为 `skynet-stop` 优雅停服请求且**绝不强杀**。若数据库故障导致关服等待，通过 `logs -f game` 查看原因；恢复数据库后会自动排空退出，若单个服务关闭失败可修复后再次执行 `stop`。
- **正式服停服更新**：同大区所有服一起备份数据库并更新；先调游戏服签名 GM `POST /gm/maintenance` 开启维护（带测试账号白名单，维护状态会持久化进 `server_meta`，重启仍生效；同时在 GM 后台更新对外服务器列表展示）→ `run.sh prod-8-1 stop` → 覆盖新部署包（不含 `local.env` 与 `secrets/prod/`；注意 `tar -xzf` 覆盖不会清理 `data/` 中已删除的旧配表文件，如有删表须手动清理）→ 修改 `IMAGE_TAG` 并 `check`（若配置私仓 `IMAGE_PREFIX`，**必须以 `/` 结尾**，如 `harbor.internal/game/`）→ 直接 `run.sh prod-8-1 up`（起服即保持维护态，无需再等待签名过期）→ 白名单测试账号验证通过后调 `POST /gm/maintenance` 关闭维护并对外开放。
- **不停服热更新配表**：逐文件覆盖部署目录 `data/` 下变更配表（**禁止整目录删除重建**，否则容器仍持有旧目录 inode），随后通过签名 GM 执行 `POST /gm/reload_data`。
- **不停服逻辑热修（`hotfix`）**：先在同版本测试服演练通过；仅支持修改函数体，不可新增文件或数据字段；无源码正式服执行 `hotfix` 前，须将补丁文件放到 `<部署目录>/server/<相对 server/ 的路径>`（例如 `/data/apps/sg-8/server/game/src/service/login/init.lua`）。`run.sh hotfix` 会先将补丁拷入容器临时目录并用内置 Lua 检查语法，语法错误会直接报错退出且不动正式路径；若因改了字段、改了常量或模块执行报错等非语法原因被底座拒绝，此时容器内已是新文件，须尽快修复重跑或还原原文件重跑，且补丁必须合入下个版本镜像。
- **迁服（`relocate`）**：先在旧机器 `run.sh prod-8-1 down`（坏机先在安全组断库；`game` 节点的 Redis 启动锁会自动拦截同 `AREA_ID` + `SERVER_ID` 双开，旧实例未退净或锁未过期前新机器不会启动成功）→ 拷贝 `local.env` 与 `secrets/prod/` 到新机器并删除 `PORT_FIX` 行、修改绑定 IP → 新机器 `check` / `up` 并更新 GM 后台与负载均衡。

---

## 五、运维交付与环境核对清单

| 项 | 要求 |
| --- | --- |
| 密钥文件（`secrets/prod/`） | 同大区部署目录共用：`mongo.password`、`redis.password`、`auth.secret`（GM 后台提供，**每大区独立**）、`admin.secret`（与 GM 后台一致，建议 32 位以上随机串） |
| 负载均衡与高防 | 公网只进负载均衡，由其终结 TLS 并追加 `X-Forwarded-For`；支持 WebSocket 且空闲超时 `>= 60s`。前置高防须走**四层透传**，避免再追加一层 `X-Forwarded-For` 导致全服玩家显示为高防 IP |
| 安全组 | 游戏机入方向仅放行：负载均衡 → `19100～19199`；GM 后台内网 IP → `19300～19399`。**公网不得直连 `19100～19199`**（正式环境开启 `trust_proxy = true`，允许直连会让客户端伪造 `X-Forwarded-For`）；**只有 `game` 的 admin 端口（`19202`）可经 `stacks/gm-port.yaml` 绑内网 IP 映射，严禁暴露公网或映射 `gate` 的 `19201`** |
| Docker 网段与目录 | 一个大区一个部署目录；开服前在 `/etc/docker/daemon.json` 通过 `default-address-pools` 配置与云内网不冲突的私有网段，避免默认约 30 个网络上限或网段撞库 |
| 云数据库与出站代理 | 与游戏服同内网且**不强制 TLS**（Skynet 驱动不支持 TLS）；MongoDB 须为 **3 数据节点标准副本集（PSS）**（**不要买含仲裁节点版本**，避免从库故障时 `w = "majority"` 持续超时），**副本集所有成员地址须在容器内可解析可达**，账号建在 `admin` 库并支持 SCRAM-SHA-1，具备 `skynet_game_<AREA_ID>` 读写与建索引权限；Redis 集群模式仅支持密码认证（不填 `REDIS_USERNAME`）；开启自动备份与时间点恢复并上线前实测恢复。若业务需访问公网 HTTPS，必须在 `local.env` 配置内网/回环 IP 形式的 `HTTP_CLIENT_EGRESS_PROXY_URL`（正式服禁止直连） |
| 宿主机关机保档 | 正常重启前先对各服执行 `stop` 再重启（共享开发机先停全部游戏服：`docker ps -q --filter label=skynet.metrics.port \| xargs -r docker stop`，再停 `dev-shared`）；兜底可在正式机配置 systemd drop-in（`/etc/systemd/system/docker.service.d/stop.conf` 设 `TimeoutStopSec=infinity`，`reboot.target.d/` 与 `poweroff.target.d/` 设 `JobTimeoutSec=infinity` 并 `systemctl daemon-reload`） |
| 日志、时间与监控 | 容器 stdout 日志（含 `[audit]` 审计日志）须采集外送并至少留存 90 天；宿主机开启 NTP 自动校时（GM 与游戏服偏差 > 30s 会影响登录验签、> 60s 会拒绝签名 GM，大幅时钟回拨会拒绝生成 UUID）；自建监控或接入运维现有采集器（从本机经容器内网 IP 抓 `gate` 19201 与 `game` 19202 的 `/metrics`，保留 `job`/`instance`/`host`/`kind` 标签，参考底座 [monitoring.md](../skynet_base/docs/monitoring.md)）；**Alertmanager 默认接收人为 `"null"`，上线前须配置真实告警通知渠道（钉钉/企微/飞书/邮件），否则告警只在 Grafana 界面可见、不会触达值班人** |

---

## 六、正式服发版导出与无源码部署

1. **构建与导出（发版分支 / CI）**：
   - 先执行 `make -C server release-check APP_VERSION=<X.Y.Z>`（存档有变更须先跑 `make -C server/game schema-release VERSION=<X.Y.Z>`）；
   - 再执行 `make -C server export-release APP_VERSION=<X.Y.Z>`（在 Apple Silicon Mac 上为 x86 服务器打包时附加 `BUILD_PLATFORM=linux/amd64`），产物输出至 `build/`：
     - `skynet-game-release-<X.Y.Z>.tar.gz`：`skynet-game-gate:<X.Y.Z>` 与 `skynet-game-game:<X.Y.Z>` 离线镜像归档（使用镜像仓库时直接推送这两个镜像即可）；
     - `skynet-game-deploy-<X.Y.Z>.tar.gz`：保持仓库原相对路径的**无源码部署包**（包含 `server/deploy/`、`data/` 与底座 `server/skynet_base/deploy/monitoring/`，天然不含 `*.local.env` 与任何 `secrets/`）；
     - `skynet-game-release-<X.Y.Z>.tar.gz.manifest.txt`：版本、平台、镜像摘要与部署包清单。
2. **正式服机器导入与启动（无需源码与 `make`）**：
   ```bash
   # 导入离线镜像（使用镜像仓库时省略此步，改为 docker pull）
   docker load -i skynet-game-release-<X.Y.Z>.tar.gz

   # 解压覆盖到大区部署目录（包内不含 *.local.env 与 secrets/，不会覆盖现网配置与密钥）
   mkdir -p /data/apps/sg-8 && tar -xzf skynet-game-deploy-<X.Y.Z>.tar.gz -C /data/apps/sg-8

   # 核对并拉起（首次开服先备齐 secrets/prod/* 与 envs/prod-8-1.local.env）
   cd /data/apps/sg-8
   sh server/deploy/run.sh prod-8-1 check
   sh server/deploy/run.sh prod-8-1 up
   ```
