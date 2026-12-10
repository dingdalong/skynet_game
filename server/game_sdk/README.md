# 游戏领域公共层（`game_sdk`）

`server/game_sdk` 叠加在跨项目通用底座 [server/skynet_base](../skynet_base/README.md) 之上，承载本游戏服多个节点共用的路径配置、配置校验入口、Protobuf 信封编解码与 MongoDB 游戏库基类。

## 能力与源码入口

| 场景 | 用什么 | 源码 |
| --- | --- | --- |
| 统一路径入口（含 `proto_root` 与三层 `layer_roots`） | `include "../../game_sdk/etc/config.path"` | [config.path](etc/config.path) |
| 游戏配置加载与校验（继承 `config.loader`） | `require("game.config").load(schema)` | [config.lua](src/lualib/game/config.lua) |
| Protobuf 游戏信封与消息体编解码 | `require("game.codec")` | [codec.lua](src/lualib/game/codec.lua) |
| MongoDB 游戏库子类（继承 `database.base`，预建 `players` 唯一索引） | `database.game` | [game.lua](src/service/database/game.lua) |

## 构建与测试

```bash
make -C server/game_sdk images     # 构建 skynet-game-sdk-runtime:local
make -C server/game_sdk dev-image  # 构建 skynet-game-sdk-dev:local
make -C server/game_sdk test       # 运行游戏公共层单元测试
```
