---
name: game-sdk
description: 修改或评审 skynet_game 的服务端节点、共享 SDK、客户端协议、配表校验或服务端构建时使用。用于判断代码归属并查找相关契约和门禁。
metadata:
  short-description: 按改动查找 Skynet 游戏服务端契约
---

# 游戏服务端导航

按任务查对应行。仅单节点使用的逻辑留在该节点，多节点游戏能力进 `server/game_sdk/` 并同步模块清单和主题文档。通用能力按 [仓库规范](../../../AGENTS.md) 的子模块流程回流底座。

| 你要做什么 | 按需查阅 |
| --- | --- |
| 通用 Skynet 节点/服务/RPC/`base_error`/热修/`config.loader`/`database.base`/`cluster.auth`/`helper/*` | [skynet-base Skill](../../../server/skynet_base/.agents/skills/skynet-base/SKILL.md) 与 `server/skynet_base/docs/` |
| 架构评审、容错取舍、防御分级（L1/L2/L3）、数据库克制与反过度防御自查 | [reliability-and-defense-levels.md](../../../server/game_sdk/docs/reliability-and-defense-levels.md) |
| 客户端协议契约（16B 帧头、FNV-1a ID、`ErrorCode` 真源、重连补帧、上行幂等、WS 子协议怪癖） | [proto/README.md](../../../proto/README.md) · [proto/schema.proto](../../../proto/schema.proto) |
| 协议编解码、路由（`game.route`）、推送（`game.push`）、跨玩家调用（`game.player_call`）与 `ws_gate` | [protocol-and-push.md](../../../server/game_sdk/docs/protocol-and-push.md) |
| 配置红线、鉴权/发号、`login` + `agent×N`、玩家模块生命周期、`<close>` 忙守卫、增量存盘、BSON 与跨天 | [player-and-modules.md](../../../server/game_sdk/docs/player-and-modules.md) |
| `admin` HTTP（`19201`/`19202`）、HMAC 签名、服级 GM、`GmReq` 隔离、`game.audit` 与 O(1) 指标 | [gm-admin-and-metrics.md](../../../server/game_sdk/docs/gm-admin-and-metrics.md) |
| 配表热重载（两段式 `game.datatable` + `datacheck`）与离线收件箱（`game.inbox` + `pending_ops`） | [datatable-and-inbox.md](../../../server/game_sdk/docs/datatable-and-inbox.md) |
| 玩法核心基础包（`game.uuid`/`quota`/`cooldown`/`server_meta`/`condition`/`item_util`/`drop`/`mail`/`economy`/`alert`） | [gameplay-core.md](../../../server/game_sdk/docs/gameplay-core.md) |
| 出站 HTTP（`.http_client`）、支付防重账本（`game.payment`）、外部审核与唯一改名（`game.text`/`name_registry`）、名片缓存（`game.profile_cache`） | [external-and-commerce.md](../../../server/game_sdk/docs/external-and-commerce.md) |
| `game_sdk` 全部模块清单、构建测试与预制环境离线打包 | [server/game_sdk/README.md](../../../server/game_sdk/README.md) · [README.md](../../../README.md) |

## 易混淆的入口

- 新请求与推送查协议契约及推送手册，玩家模块参考 [demo.lua](../../../server/game/src/lualib/player/modules/demo.lua)。新增请求或配表校验补对应单测。
- 离线奖励发一次普通邮件，与玩家档绑定的发信及溢出在对应存档成功后只尝试一次，不重投。业务源头防止重复发奖，邮件附件原子认领。只有静默变更走 `game.inbox`。
- 配表与校验示例见 [data/demo.lua](../../../data/demo.lua) 和 [datacheck/demo.lua](../../../server/game/src/lualib/datacheck/demo.lua)。
- 网络和玩家模块修改核对 [静态门禁](scripts/check_game_sdk.py)。仅 HTTP 客户端服务可用 `http.httpc`，公网 HTTPS 和域名走 Sidecar。玩家模块不直接调用 `.redis`、`.http_client` 或裸 `skynet.sleep`。
- 验收范围见 [仓库规范](../../../AGENTS.md)。完整门禁已包含两项 SDK 自检。
