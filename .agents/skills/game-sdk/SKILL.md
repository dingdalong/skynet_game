---
name: game-sdk
description: 在开发、重构或扩展 skynet_game 服务端（game_sdk、gate、game 或新增游戏节点）时使用，用于导航通用底座 skynet-base 与本仓游戏层 game_sdk 能力、判断新代码归属并执行红线自检。
metadata:
  short-description: 引导复用 skynet_base 底座与 game_sdk 游戏公共层
---

# `game-sdk` 开发与复用引导

本仓服务端采用**三层结构**：业务节点（`gate` / `game` / 后续游戏服）→ 本仓游戏公共层 [server/game_sdk/README.md](../../../server/game_sdk/README.md) → 跨项目通用底座 [server/skynet_base/README.md](../../../server/skynet_base/README.md)。

> 通用底座规范、编码红线与 `SB-*` 运行经验以底座自带 Skill [skynet-base](../../../server/skynet_base/.agents/skills/skynet-base/SKILL.md) 为准。

## 1. 先按需查能力，再动手写代码

| 你要做什么 | 先读哪里 |
| --- | --- |
| 通用 Skynet 节点/服务/RPC/`base_error`/热修/`config.loader`/`database.base`/`cluster.auth`/`helper/*` | [skynet-base Skill](../../../server/skynet_base/.agents/skills/skynet-base/SKILL.md) 与 `server/skynet_base/docs/` |
| 游戏配置加载 `game.config`、16B 固定二进制帧头与 Protobuf 协议 `game.protocol`、游戏库基类 `database.game` | [server/game_sdk/README.md](../../../server/game_sdk/README.md) |
| 协议定义与新增消息 | [proto/schema.proto](../../../proto/schema.proto) |
| 预制环境复用、离线打包（`export-env` / `import-env` / `OFFLINE=1` / `dev-shell`）与未来领域环境扩展 | [README.md](../../../README.md) · [server/game_sdk/README.md](../../../server/game_sdk/README.md) |

## 2. 放业务节点、`game_sdk` 还是回流 `skynet_base`？

1. **跨领域通用能力**（纯 Lua/Skynet 运行时、Cluster、通用数据库/运维脚本，不带游戏语义）：按四步 Submodule 纪律回流 `server/skynet_base/`。
2. **本游戏多个节点共用**（玩家会话、房间/场景、配表、游戏协议编解码、游戏库基类）：放入 `server/game_sdk/` 并同步登记进 [server/game_sdk/README.md](../../../server/game_sdk/README.md)。
3. **仅单节点用到或玩法试错期逻辑**：留在对应节点 `src/service/<name>/` 或 `src/lualib/`，切勿过早抽象。

## 3. 本仓构建与环境红线

- **零联网业务构建**：`game_sdk` 与全部游戏节点 Dockerfile 严禁引入 `apt-get`、`curl` 等外网下载（构建期强制 `BUILD_NETWORK=none`）；未来若需引入游戏专属系统包或外部 C 依赖，须统一沉入 `server/env/Dockerfile` 继承 `skynet_base` 预制环境镜像并纳入 `export-env` 离线归档。

## 4. 自检命令

```bash
python3 server/skynet_base/.agents/skills/skynet-base/scripts/check_base_sdk.py
python3 .agents/skills/game-sdk/scripts/check_game_sdk.py
```
