# 游戏领域公共层（`game_sdk`）

`server/game_sdk` 叠加在跨项目通用底座 [server/skynet_base](../skynet_base/README.md) 之上，承载本游戏服多个节点共用的路径配置、配置校验入口、Protobuf 信封编解码与 MongoDB 游戏库基类。

## 能力与源码入口

| 场景 | 用什么 | 源码 |
| --- | --- | --- |
| 统一路径入口（含 `proto_root`、`data_root` 与三层 `layer_roots`） | `include "../../game_sdk/etc/config.path"` | [config.path](etc/config.path) |
| 游戏配置加载与校验（继承 `config.loader`） | `require("game.config").load(schema)` | [config.lua](src/lualib/game/config.lua) |
| Protobuf 游戏信封与消息体编解码 | `require("game.codec")` | [codec.lua](src/lualib/game/codec.lua) |
| MongoDB 游戏库子类（继承 `database.base`，预建 `players` 唯一索引） | `database.game` | [game.lua](src/service/database/game.lua) |

## 构建与测试

```bash
make -C server/game_sdk images     # 构建 skynet-game-sdk-runtime:local（零联网继承底座）
make -C server/game_sdk dev-image  # 构建 skynet-game-sdk-dev:local
make -C server/game_sdk test       # 运行游戏公共层单元测试
```

## 分层预制环境扩展约定

当前 `game_sdk` 零额外系统依赖，直接继承 `skynet_base` 预制环境镜像（`BASE_RUNTIME_IMAGE` / `BASE_DEV_IMAGE`）。后续若需引入游戏专属系统包或第三方 C 库（例如压缩库、寻路/物理库），在 `server/env/Dockerfile` 中继承 `skynet-base-*` 冻结外部下载，并保持 `game_sdk` 及所有业务节点构建强制 `BUILD_NETWORK=none`。
