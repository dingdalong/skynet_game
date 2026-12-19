# 游戏领域公共层（`game_sdk`）

`server/game_sdk` 叠加在跨项目通用底座 [server/skynet_base](../skynet_base/README.md) 之上，承载本游戏服多节点共用的协议路由、玩法基础包、商业化风控、配表热载、离线收件箱、GM/审计、MongoDB 游戏库及运维 HTTP 服务。

## 专题手册导航

了解全局架构与多机部署先读[系统架构与部署运维指南](docs/architecture-and-deployment.md)，设计评审先读[防御分级与人工处置](docs/reliability-and-defense-levels.md)；客户端接入见 [Ready 就绪设计](docs/protocol-and-push.md#ready-flow)，充值接入见[外部 GM 后台职责](docs/external-and-commerce.md#gm-payment)。

| 主题 | 涵盖内容 | 手册 |
| --- | --- | --- |
| 系统架构与部署运维 | 三层代码与镜像继承、运行时全景图、多机拓扑与端口红线、发版/离线交付与启停排障主线 | [architecture-and-deployment.md](docs/architecture-and-deployment.md) |
| 防御分级与务实容错规范 | L1/L2/L3、输入可信度分级、经济异常不自动回滚、人工核账、数据库克制 | [reliability-and-defense-levels.md](docs/reliability-and-defense-levels.md) |
| 文档、Skill 与门禁编写规范 | 四级文档分工、外部契约与内部实现界限、禁行号/配置表与提交自检 | [docs-and-skills-guide.md](docs/docs-and-skills-guide.md) |
| 客户端协议契约 | 16B 固定帧头、FNV-1a ID、`ErrorCode` 号段、重连与上行幂等、Skynet WS 子协议约束 | [proto/README.md](../../proto/README.md) |
| 协议、路由推送与网关接入 | `game.protocol` / `game.error` / `game.route` / `game.push` / `game.player_call` 与 `ws_gate` | [protocol-and-push.md](docs/protocol-and-push.md) |
| 玩家体系、ORM 存档与故障排空 | `game.config` / `auth` / `id` / `clock` / `calendar` / `bson_util`、`mongodb-orm`、`database.game`（顺序写入/故障重试/重登 `BUSY`/关服排空）、`login` + `agent×N`、`player` 模块与 `<close>` 忙守卫 | [player-and-modules.md](docs/player-and-modules.md) |
| GM、管理 HTTP、审计与监控指标 | `admin` HTTP、`game.signed_request`、GM 分层与 `GmReq` 隔离、`game.audit`、直方图/有界指标与监控栈接入 | [gm-admin-and-metrics.md](docs/gm-admin-and-metrics.md) |
| 底座通用监控栈与现场排障 | 三层观测（机器/Docker、Skynet、业务）、Alloy 自动发现、日志保留与 `skynet-console` 排障流程 | [monitoring.md](../skynet_base/docs/monitoring.md) · [diagnostics.md](../skynet_base/docs/diagnostics.md) |
| 配表热载与离线收件箱 | `game.datatable`（两段式跨表 `datacheck` + `sharetable` + `multicast`）与 `game.inbox`（`pending_ops` 至多一次原子认领） | [datatable-and-inbox.md](docs/datatable-and-inbox.md) |
| 玩法核心基础包 | `game.uuid` / `quota` / `cooldown` / `server_meta` / `condition` / `item_util` / `drop` / `mail` / `economy` / `alert` 与 `.uuid_mgr` / `.mail` / `.alert` | [gameplay-core.md](docs/gameplay-core.md) |
| 出站 HTTP、商业化与风控 | `.http_client`（SB-005 Sidecar 代理）、`game.payment`（验签与防重账本）、`game.text`（`lua-utf8` + 外部敏感词）、`game.name_registry` 与 `game.profile_cache` | [external-and-commerce.md](docs/external-and-commerce.md) |

## 能力与源码入口

具体函数签名、配置默认值与实现细节以对应源码和单测为准。

| 场景 | 用什么 | 源码 |
| --- | --- | --- |
| 统一路径入口（含 `proto_root`、`data_root`、`orm_root` 与三层 `layer_roots`） | `include "../../game_sdk/etc/config.path"` | [config.path](etc/config.path) |
| 游戏配置加载与校验（继承 `config.loader`，含 Redis 与生产红线校验） | `require("game.config").load(schema)` | [config.lua](src/lualib/game/config.lua) |
| 16B 固定大端帧头、单次 Protobuf 编解码与消息 ID 路由 | `require("game.protocol")` | [protocol.lua](src/lualib/game/protocol.lua) |
| Protobuf `ErrorCode` 枚举同步与致命踢出判定 | `require("game.error")` | [error.lua](src/lualib/game/error.lua) |
| 玩家虚拟槽位路由与拓扑一致性哈希 | `require("game.route")` | [route.lua](src/lualib/game/route.lua) |
| 单推、分组批推、全服广播与踢下线封装 | `require("game.push")` | [push.lua](src/lualib/game/push.lua) |
| 跨玩家同步/异步模块调用与同玩家死锁守卫 | `require("game.player_call")` | [player_call.lua](src/lualib/game/player_call.lua) |
| 登录票据签发与校验（`hmac` / `dev` / 自定义 verifier） | `require("game.auth")` | [auth.lua](src/lualib/game/auth.lua) |
| MongoDB 号段短数字 ID 分配器（对外展示 ID） | `require("game.id")` | [id.lua](src/lualib/game/id.lua) |
| 63 位物理时钟内部实体 UUID 门面（30/16/17 位、批量单次 RPC、0 DB） | `require("game.uuid")` | [uuid.lua](src/lualib/game/uuid.lua) |
| 日/周/月/永久惰性限购与配额计数 | `require("game.quota")` | [quota.lua](src/lualib/game/quota.lua) |
| 零定时器惰性冷却管理 | `require("game.cooldown")` | [cooldown.lua](src/lualib/game/cooldown.lua) |
| 动态开服时间与节点启动标识（`server_meta` + 组播缓存） | `require("game.server_meta")` | [server_meta.lua](src/lualib/game/server_meta.lua) |
| 声明式条件进度引擎（原生挂接 `Player.events`） | `require("game.condition")` | [condition.lua](src/lualib/game/condition.lua) |
| 道具列表去重合并、正整数校验与 64 位防溢出 | `require("game.item_util")` | [item_util.lua](src/lualib/game/item_util.lua) |
| 纯整数掉落（万分比独立概率 + 预计算整数前缀和二分） | `require("game.drop")` | [drop.lua](src/lualib/game/drop.lua) |
| 个人邮件门面（单次发信与原子领奖） | `require("game.mail")` | [mail.lua](src/lualib/game/mail.lua) |
| 经济操作门面（合并 → 校验 → 执行 + 审计 + 溢出邮发） | `require("game.economy")` | [economy.lua](src/lualib/game/economy.lua) |
| 节点级去重告警钩子安装与主动上报 | `require("game.alert")` | [alert.lua](src/lualib/game/alert.lua) |
| 支付验签（HMAC/RSA/ECDSA）、AES-GCM 解密与防重订单账本 | `require("game.payment")` | [payment.lua](src/lualib/game/payment.lua) |
| `lua-utf8` 文本合法性校验与外部 HTTP 敏感词审核 | `require("game.text")` | [text.lua](src/lualib/game/text.lua) |
| 唯一改名与玩家存档协同 | `require("game.name_registry")` | [name_registry.lua](src/lualib/game/name_registry.lua) |
| Redis `MGET`/`MSETEX` 离线玩家名片缓存与索引回源 | `require("game.profile_cache")` | [profile_cache.lua](src/lualib/game/profile_cache.lua) |
| 服级与玩家级 GM 命令注册表（自带审计） | `require("game.gm")` | [gm.lua](src/lualib/game/gm.lua) |
| 逻辑时钟与 `datacenter + multicast` 全服务偏移同步 | `require("game.clock")` | [clock.lua](src/lualib/game/clock.lua) |
| 纯整数日历（日/周/月、开服天数、跨期起点与显式时区解析） | `require("game.calendar")` | [calendar.lua](src/lualib/game/calendar.lua) |
| 管理接口 HMAC 签名校验与有界 Nonce 防重放 | `require("game.signed_request")` | [signed_request.lua](src/lualib/game/signed_request.lua) |
| 两段式沙箱配表加载、`sharetable` 共享与 `multicast` 局部热载 | `require("game.datatable")` | [datatable.lua](src/lualib/game/datatable.lua) |
| 离线静默变更幂等投递箱（`pending_ops`） | `require("game.inbox")` | [inbox.lua](src/lualib/game/inbox.lua) |
| 结构化 JSON 审计日志门面 | `require("game.audit")` | [audit.lua](src/lualib/game/audit.lua) |
| BSON 键转换与安全存档结构校验（供非 ORM 文档与改名校验使用） | `require("game.bson_util")` | [bson_util.lua](src/lualib/game/bson_util.lua) |
| 纯 Lua MongoDB ORM（自动脏追踪、写入期校验与 `$set`/`$unset` 字段级增量） | `require("orm")` | [orm/init.lua](3rd/mongodb-orm/orm/init.lua) |
| MongoDB 游戏库子类（索引预建、`dev` 集合守卫、玩家顺序写/故障重试/重登 `BUSY`/关服排空与指标） | `database.game` | [game.lua](src/service/database/game.lua) |
| 节点 Redis 启动锁服务（`.boot_lock`，防同服双开、Redis 重启抢回与关服排空后释放） | `boot_lock` | [init.lua](src/service/boot_lock/init.lua) |
| 节点统一 UUID 发号服务（`.uuid_mgr`，固定节点编号与共享序列） | `uuid_mgr` | [init.lua](src/service/uuid_mgr/init.lua) |
| 节点个人邮件服务（`.mail`） | `mail` | [init.lua](src/service/mail/init.lua) |
| 节点去重限流告警服务（`.alert`） | `alert` | [init.lua](src/service/alert/init.lua) |
| 节点出站 HTTP 服务（`.http_client`，限并发、超时与 SB-005 代理） | `http_client` | [init.lua](src/service/http_client/init.lua) |
| 节点管理 HTTP 服务（`/healthz`、`/metrics` 单飞缓存与签名 `/gm/:cmd`） | `admin` | [init.lua](src/service/admin/init.lua) |

## 构建与测试

```bash
make -C server/game_sdk images     # 构建 skynet-game-sdk-runtime:local（零联网继承底座）
make -C server/game_sdk dev-image  # 构建 skynet-game-sdk-dev:local
make -C server/game_sdk test       # 运行游戏公共层单元测试
```

> 分层镜像继承、预制环境扩展约定与离线交付流程统一见 [architecture-and-deployment.md](docs/architecture-and-deployment.md)。
