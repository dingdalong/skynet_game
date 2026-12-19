# 文档、Skill 与静态门禁编写规范

文档与 Skill 是给**人与 AI Agent 共用的“地图与设计指南”**，不是源码说明书。核心原则是**渐进式披露**：先通过极短导航找到归属，再读对应主题的设计边界与经验，最后直接读源码和单测确认细节。

---

## 一、四级文档分工（L0 ~ L3）

| 层级 | 承载文件 | 只写什么 | 绝不写什么 |
| --- | --- | --- | --- |
| **L0 导航图** | [README.md](../../../README.md)、[game_sdk/README.md](../README.md)、[SKILL.md](../../../.agents/skills/game-sdk/SKILL.md) | 架构鸟瞰、目录归属、按任务查手册的路由表、模块源码索引、常用命令 | 不展开实现细节、不抄端口与参数表 |
| **L1 常驻铁律** | [AGENTS.md](../../../AGENTS.md) | 跨所有任务必守的硬红线、架构原则与验收门禁（保持简短，控在几十行） | 不枚举全部模块、不堆砌一次性补丁说明 |
| **L2 概念与边界** | `server/game_sdk/docs/*.md`、[proto/README.md](../../../proto/README.md) | 设计思想、职责边界、协作模式、外部协议契约与真实踩坑经验 | 不写源码行号、不抄完整枚举与详尽配置默认值表 |
| **L3 唯一真源** | `.lua`、`.proto`、`etc/cfg/*.lua`、`data/*.lua`、单测与 [demo.lua](../../game/src/lualib/player/modules/demo.lua) | 一切参数名、默认值、环境变量、完整错误码/GM/指标清单、类型注释与可运行范本 | — |

---

## 二、写什么 vs 绝不写什么

### 区分「外部契约」与「内部实现」

- **必须写清的外部契约**：跨语言客户端或外部系统无法从 Lua 源码直接推导的稳定协议与约束（例如 16B 帧头布局、FNV-1a 算法、HMAC 待签名串格式、Skynet WebSocket `"chat"` 子协议怪癖、UUID 位结构与部署唯一性约束）。
- **交回源码的内部细节**：配置默认值、环境变量清单、完整 `ErrorCode` 枚举副本、全部内置 GM 入参表、全部监控指标表、逐行执行步骤——文档只说明设计目的与不变式，并用链接指向对应真源文件。

### 四条硬性禁忌

1. **禁止硬编码源码行号**：链接和正文用文件路径、语义锚点或符号名定位。[check_game_sdk.py](../../../.agents/skills/game-sdk/scripts/check_game_sdk.py) 拦截 `文件.lua#L<行号>`、`文件.lua:<行号>` 等引用，允许文档章节锚点。
2. **禁止双份维护易变清单**：配置项看 `etc/cfg/common.lua` 与 `schema.lua`，错误码看 [system.proto](../../../proto/system.proto)，模块接口看源码与 Sumneko 类型注释。
3. **禁止夹带历史变更账**：文档只描述**当前真实状态**，不写“Phase 1 引入”“已移除旧功能 X”“待后续联调”等过渡措辞；演进历史由 Git 提交记录承载。
4. **禁止把未落地设想写成现状**：确需提前落盘的跨系统接入方案（如外部 GM 后台充值流程），必须在段落开头明确标明当前实现边界。

---

## 三、Skill（`SKILL.md`）编写要点

- **轻路由、重触发**：frontmatter 的 `description` 写清“做什么任务时启用”；正文核心是一张「你要做什么 → 先读哪份手册」的路由表，避免把主题手册整段抄进 `SKILL.md` 占用上下文。
- **优先指向可运行范本**：写新模块、配表校验或事件时，直接引导对照真实范本（如 [demo.lua](../../game/src/lualib/player/modules/demo.lua)、[events.lua](../../game/src/lualib/player/events.lua)、[datacheck/demo.lua](../../game/src/lualib/datacheck/demo.lua)），比大段文字模板更保真。
- **规则能由代码保证就不只写成文字**：先按[防御分级](reliability-and-defense-levels.md#核心架构原则)第 9 条判断能否用接口设计、启动期校验或运行期报错让规则自动生效；能通过脚本静态扫描拦住的红线（路径隔离、禁用 API、悬空链接、模块覆盖、禁源码行号），沉入 [check_game_sdk.py](../../../.agents/skills/game-sdk/scripts/check_game_sdk.py)，不单靠文字自觉。

---

## 四、改文档与 Skill 提交前自检

- [ ] **精简不得损失契约**。删改后，调用方仍能判断如何调用、可依赖哪些时序保证、失败有何后果及如何恢复。
- [ ] **行为保证必须有源码或测试依据**。逐项核实“全部”“立即”“仅”“原子”等表述的适用条件和例外。
- [ ] 新增或删改 `server/game_sdk/src/` 模块时，已同步更新 [server/game_sdk/README.md](../README.md) 与对应 `docs/*.md` 的源码入口。
- [ ] 新增或重命名主题手册时，已挂载到 [server/game_sdk/README.md](../README.md) 与 [SKILL.md](../../../.agents/skills/game-sdk/SKILL.md) 导航表。
- [ ] 改动设计原则或边界后，已通查受影响文档，清除过时描述、历史过渡句、行号与详尽默认参数表。
- [ ] 已运行 `python3 .agents/skills/game-sdk/scripts/check_game_sdk.py`（涉及底座时同时跑 `check_base_sdk.py`），确认链接、锚点、换行、模块覆盖与防行号检查全部通过。
