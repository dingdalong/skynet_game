---
name: game-sdk
description: 编写、修改或评审 skynet_game 的服务端节点、共享 SDK、客户端协议、配表校验、服务端构建、项目文档、Skill 或静态门禁时使用。用于判断归属并查找相关契约和验收要求。
metadata:
  short-description: 按改动查找 Skynet 游戏服务端契约
---

# 游戏服务端导航

本 Skill 只做按需导航、归属判断与易错提醒，不抄写实现细节与配置表；具体参数与实现请直接阅读对应源码与单测。仅单节点使用的逻辑留在该节点，多节点游戏能力进 `server/game_sdk/` 并同步模块清单与主题手册；通用底座能力按 [仓库规范](../../../AGENTS.md) 的子模块四步流程回流 `skynet_base`。

| 你要做什么 | 按需查阅 |
| --- | --- |
| 全景架构、多机部署拓扑、端口暴露边界、发版/离线交付与启停运维 | [architecture-and-deployment.md](../../../server/game_sdk/docs/architecture-and-deployment.md) · [server/deploy/README.md](../../../server/deploy/README.md) |
| 通用 Skynet 节点/服务/RPC/热修/配置/数据库/Redis/集群/`helper/*` | [skynet-base Skill](../../../server/skynet_base/.agents/skills/skynet-base/SKILL.md) 与 `server/skynet_base/docs/` |
| 三层监控栈部署接入（Alloy/Prometheus/Loki/Grafana）与 `skynet-console` 现场排障 | [monitoring.md](../../../server/skynet_base/docs/monitoring.md) · [diagnostics.md](../../../server/skynet_base/docs/diagnostics.md) |
| 架构评审、容错取舍、防御分级（L1/L2/L3）、输入可信度与反过度防御自查 | [reliability-and-defense-levels.md](../../../server/game_sdk/docs/reliability-and-defense-levels.md) |
| 新增或整理文档、Skill、协议契约与静态门禁规则 | [docs-and-skills-guide.md](../../../server/game_sdk/docs/docs-and-skills-guide.md) · 精简时保留契约，依据源码或测试核实行为保证 |
| 客户端线协议契约（16B 帧头、FNV-1a ID、`ErrorCode` 号段、重连补帧、上行幂等、WS 子协议怪癖） | [proto/README.md](../../../proto/README.md) · [proto/schema.proto](../../../proto/schema.proto) |
| Ready 就绪登录、协议编解码、路由（`game.route`）、推送（`game.push`）、跨玩家调用（`game.player_call`）与 `ws_gate` | [protocol-and-push.md](../../../server/game_sdk/docs/protocol-and-push.md) |
| 配置红线、鉴权/短 ID、`login` + `agent×N`、`mongodb-orm` 按模块独立存档与异常隔离、`<close>` 忙守卫、`Database` 故障队列/重登 `BUSY`/关服排空与跨天 | [player-and-modules.md](../../../server/game_sdk/docs/player-and-modules.md) |
| `admin` 运维 HTTP、HMAC 签名、GM 分层与 `GmReq` 隔离、`game.audit` 审计与 O(1) 有界指标 | [gm-admin-and-metrics.md](../../../server/game_sdk/docs/gm-admin-and-metrics.md) |
| 配表热重载（两段式 `game.datatable` + `datacheck`）与离线静默收件箱（`game.inbox` + `pending_ops`） | [datatable-and-inbox.md](../../../server/game_sdk/docs/datatable-and-inbox.md) |
| 玩法核心基础包（`game.uuid`/`.uuid_mgr`、`quota`/`cooldown`、`server_meta`、`condition`、`item_util`/`drop`、`mail`、`economy`、`alert`） | [gameplay-core.md](../../../server/game_sdk/docs/gameplay-core.md) |
| 出站 HTTP（`.http_client`）、外部 GM 后台充值与 `game.payment`、文本审核与改名（`game.text`/`name_registry`）、名片缓存（`game.profile_cache`） | [external-and-commerce.md](../../../server/game_sdk/docs/external-and-commerce.md) |
| `game_sdk` 全部模块源码索引、构建测试与离线预制环境 | [server/game_sdk/README.md](../../../server/game_sdk/README.md) · [README.md](../../../README.md) |

## 易混淆的入口与边界

- **玩家模块与事件范本**：新增玩家模块直接对照 [demo.lua](../../../server/game/src/lualib/player/modules/demo.lua) 与事件常量 [events.lua](../../../server/game/src/lualib/player/events.lua)；持久化模块在 `server/game/schema/` 定义 `.proto`（镜像构建自动生成 `save_schema.lua`，不入仓）并声明 `Mod.schema` 直接操作 `self.data`；发版分支打 `vX.Y.Z` tag 前按需执行 `make -C server/game schema-release VERSION=<X.Y.Z>` 留存快照并由 `make -C server release-check APP_VERSION=<X.Y.Z>` 校验与注入整服发版号（`server/VERSION` 仅作开发默认兜底）；新增请求或配表校验须补对应单测。
- **离线投递分工**：离线奖励发一次普通邮件，绑定玩家档的发信及背包溢出在对应存档成功后只尝试一次，不设持久化发件箱或重投。业务源头防重复发奖，邮件附件原子认领；仅静默离线变更走 `game.inbox`。
- **配表与校验范本**：参考 [data/demo.lua](../../../data/demo.lua) 与 [datacheck/demo.lua](../../../server/game/src/lualib/datacheck/demo.lua)；概率与权重配置严禁浮点数。
- **静态门禁红线**：网络、文档与玩家模块修改核对 [静态门禁](scripts/check_game_sdk.py)。仅 `.http_client` 可用 `http.httpc`，公网 HTTPS/域名走 Sidecar；玩家模块禁直接调用 `.database`/`.redis`/`.http_client`/裸 `skynet.call`/裸 `skynet.sleep`/`os.time`/`print`/`mark_dirty`/`orm.clear_dirty`/`orm.commit_mongo`。
- **文档与验收**：改动设计边界时同步更新对应主题手册（禁写行号与详尽配置表），新增 `game_sdk` 模块须登记到 `server/game_sdk/README.md` 与对应主题手册；验收范围见 [仓库规范](../../../AGENTS.md)。
