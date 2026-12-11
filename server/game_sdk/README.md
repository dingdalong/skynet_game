# 游戏领域公共层（`game_sdk`）

`server/game_sdk` 叠加在跨项目通用底座 [server/skynet_base](../skynet_base/README.md) 之上，承载本游戏服多个节点共用的路径配置、配置校验入口、Protobuf 协议路由与错误码、路由/推送/玩家调用、鉴权与签名、配表热载、延迟投递箱、MongoDB 游戏库及管理 HTTP 服务。

## 专题手册导航

| 主题 | 涵盖内容 | 手册 |
| --- | --- | --- |
| 客户端协议契约 | 16B 固定帧头、FNV-1a ID、`ErrorCode` 真源、重连与上行幂等、Skynet WS 子协议约束 | [proto/README.md](../../proto/README.md) |
| 协议、路由推送与网关接入 | `game.protocol` / `game.error` / `game.route` / `game.push` / `game.player_call` 与 `ws_gate` | [protocol-and-push.md](docs/protocol-and-push.md) |
| 玩家体系、模块与增量存盘 | `game.config` / `auth` / `id` / `clock` / `calendar` / `bson_util`、`database.game`、`login` + `agent×N`、`player` 模块与 `<close>` 忙守卫 | [player-and-modules.md](docs/player-and-modules.md) |
| GM、管理 HTTP、审计与指标 | `admin` HTTP、`game.signed_request`、12 条服级 GM、`GmReq` 隔离、`game.audit` 与 O(1) 指标 | [gm-admin-and-metrics.md](docs/gm-admin-and-metrics.md) |
| 配表热载与离线收件箱 | `game.datatable`（`sharetable` + `multicast` + `datacheck`）与 `game.inbox`（`pending_ops` 至多一次原子认领 `pending → claimed → done \| failed` 与滞留对账） | [datatable-and-inbox.md](docs/datatable-and-inbox.md) |

## 能力与源码入口

| 场景 | 用什么 | 源码 |
| --- | --- | --- |
| 统一路径入口（含 `proto_root`、`data_root` 与三层 `layer_roots`） | `include "../../game_sdk/etc/config.path"` | [config.path](etc/config.path) |
| 游戏配置加载与校验（继承 `config.loader`，含生产红线校验） | `require("game.config").load(schema)` | [config.lua](src/lualib/game/config.lua) |
| 16 字节固定大端二进制帧头（`>I4I4I4i4`）、单次 Protobuf 编解码与消息 ID 路由 | `require("game.protocol")` | [protocol.lua](src/lualib/game/protocol.lua) |
| Protobuf `ErrorCode` 枚举值、名称与致命踢出判定 | `require("game.error")` | [error.lua](src/lualib/game/error.lua) |
| 玩家虚拟槽位路由与拓扑一致性哈希 | `require("game.route")` | [route.lua](src/lualib/game/route.lua) |
| 单推、分组批推、全服广播与踢下线封装 | `require("game.push")` | [push.lua](src/lualib/game/push.lua) |
| 跨玩家同步/异步模块调用与同玩家死锁守卫 | `require("game.player_call")` | [player_call.lua](src/lualib/game/player_call.lua) |
| 登录票据签发与校验（`hmac`/`dev`/自定义 verifier） | `require("game.auth")` | [auth.lua](src/lualib/game/auth.lua) |
| MongoDB 号段式全局字符串 ID 分配器 | `require("game.id")` | [id.lua](src/lualib/game/id.lua) |
| 服级与玩家级 GM 命令注册表（自带审计） | `require("game.gm")` | [gm.lua](src/lualib/game/gm.lua) |
| 逻辑时钟与非生产环境时间偏移 | `require("game.clock")` | [clock.lua](src/lualib/game/clock.lua) |
| 跨日、周一对齐跨周与次日零点纯整数日历 | `require("game.calendar")` | [calendar.lua](src/lualib/game/calendar.lua) |
| 管理接口 HMAC 签名校验与有界 Nonce 防重放 | `require("game.signed_request")` | [signed_request.lua](src/lualib/game/signed_request.lua) |
| 沙箱配表加载、`sharetable` 共享与 `multicast` 热重载 | `require("game.datatable")` | [datatable.lua](src/lualib/game/datatable.lua) |
| 离线/延迟操作幂等投递箱（`pending_ops`） | `require("game.inbox")` | [inbox.lua](src/lualib/game/inbox.lua) |
| 结构化 JSON 审计日志门面 | `require("game.audit")` | [audit.lua](src/lualib/game/audit.lua) |
| BSON 键转换与安全存档结构校验 | `require("game.bson_util")` | [bson_util.lua](src/lualib/game/bson_util.lua) |
| MongoDB 游戏库子类（预建 `players`/`accounts`/`counters`/`pending_ops` 索引与 dev 集合守卫） | `database.game` | [game.lua](src/service/database/game.lua) |
| 节点管理 HTTP 服务（`/healthz`、`/metrics` 单飞缓存与签名 `POST /gm/:command`） | `admin` | [init.lua](src/service/admin/init.lua) |

## 构建与测试

```bash
make -C server/game_sdk images     # 构建 skynet-game-sdk-runtime:local（零联网继承底座）
make -C server/game_sdk dev-image  # 构建 skynet-game-sdk-dev:local
make -C server/game_sdk test       # 运行游戏公共层单元测试
```

## 分层预制环境扩展约定

当前 `game_sdk` 零额外系统依赖，直接继承 `skynet_base` 预制环境镜像（`BASE_RUNTIME_IMAGE` / `BASE_DEV_IMAGE`）。后续若需引入游戏专属系统包或第三方 C 库（例如压缩库、寻路/物理库），在 `server/env/Dockerfile` 中继承 `skynet-base-*` 冻结外部下载，并保持 `game_sdk` 及所有业务节点构建强制 `BUILD_NETWORK=none`。
