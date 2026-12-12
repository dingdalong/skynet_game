---
name: game-sdk
description: 在开发、重构或扩展 skynet_game 服务端（game_sdk、gate、game 或新增游戏节点）时使用，用于导航通用底座 skynet-base 与本仓游戏层 game_sdk 能力、判断新代码归属并执行红线自检。
metadata:
  short-description: 引导复用 skynet_base 底座与 game_sdk 游戏公共层
---

# `game-sdk` 开发与复用引导

本仓服务端采用**三层结构**：业务节点（`gate` / `game` / 后续游戏服）→ 本仓游戏公共层 [server/game_sdk/README.md](../../../server/game_sdk/README.md) → 跨项目通用底座 [server/skynet_base/README.md](../../../server/skynet_base/README.md)。

> 通用底座规范、编码红线与 `SB-*` 运行经验以底座自带 Skill [skynet-base](../../../server/skynet_base/.agents/skills/skynet-base/SKILL.md) 为准。

## 1. 先按需查手册，再动手写代码

| 你要做什么 | 先读哪里 |
| --- | --- |
| 通用 Skynet 节点/服务/RPC/`base_error`/热修/`config.loader`/`database.base`/`cluster.auth`/`helper/*` | [skynet-base Skill](../../../server/skynet_base/.agents/skills/skynet-base/SKILL.md) 与 `server/skynet_base/docs/` |
| 客户端协议契约（16B 帧头、FNV-1a ID、`ErrorCode` 真源、重连补帧、上行幂等、WS 子协议怪癖） | [proto/README.md](../../../proto/README.md) · [proto/schema.proto](../../../proto/schema.proto) |
| 协议编解码、路由（`game.route`）、推送（`game.push`）、跨玩家调用（`game.player_call`）与 `ws_gate` | [protocol-and-push.md](../../../server/game_sdk/docs/protocol-and-push.md) |
| 配置红线、鉴权/发号、`login` + `agent×N`、玩家模块生命周期、`<close>` 忙守卫、增量存盘、BSON 与跨天 | [player-and-modules.md](../../../server/game_sdk/docs/player-and-modules.md) |
| `admin` HTTP（`19201`/`19202`）、HMAC 签名、15 条服级 GM、`GmReq` 隔离、`game.audit` 与 O(1) 指标 | [gm-admin-and-metrics.md](../../../server/game_sdk/docs/gm-admin-and-metrics.md) |
| 配表热重载（两段式 `game.datatable` + `datacheck`）与离线收件箱（`game.inbox` + `pending_ops`） | [datatable-and-inbox.md](../../../server/game_sdk/docs/datatable-and-inbox.md) |
| 玩法核心基础包（`game.uuid`/`quota`/`cooldown`/`server_meta`/`condition`/`item_util`/`drop`/`mail`/`economy`/`alert`） | [gameplay-core.md](../../../server/game_sdk/docs/gameplay-core.md) |
| 出站 HTTP（`.http_client`）、支付防重账本（`game.payment`）、外部审核与缓存式改名（`game.text`/`name_registry`）、名片缓存（`game.profile_cache`） | [external-and-commerce.md](../../../server/game_sdk/docs/external-and-commerce.md) |
| `game_sdk` 全部模块清单、构建测试与预制环境离线打包 | [server/game_sdk/README.md](../../../server/game_sdk/README.md) · [README.md](../../../README.md) |

## 2. 放业务节点、`game_sdk` 还是回流 `skynet_base`？

1. **跨领域通用能力**（纯 Lua/Skynet 运行时、Cluster、通用数据库/运维脚本，不带游戏语义）：按四步 Submodule 纪律回流 `server/skynet_base/`。
2. **本游戏多个节点共用**（协议、路由、推送、鉴权、配表、收件箱、管理服务、游戏库基类）：放入 `server/game_sdk/` 并同步登记进 [server/game_sdk/README.md](../../../server/game_sdk/README.md) 与对应 `server/game_sdk/docs/*.md`。
3. **仅单节点用到或玩法逻辑**（具体玩家模块、`datacheck`、`ws_gate`、`login`、`agent`）：留在对应节点 `src/service/<name>/` 或 `src/lualib/`，切勿过早抽象。

## 3. 核心机械红线（`check_game_sdk.py` 强制门禁）

- **零联网业务构建**：`game_sdk` 与全部游戏节点 Dockerfile 严禁外网下载（`BUILD_NETWORK=none`）；专属系统依赖统一沉入 `server/env/Dockerfile`。
- **配置与管道**：除 `etc/cfg/` 与 `game/config.lua` 外禁用 `os.getenv` / `skynet.getenv`；全仓禁用 `socket.bind`（SB-004）。
- **网关、出站 HTTP 与推送隔离**：`http.websocket` 仅限 `server/gate/src/`；`http.httpc` 仅限 `server/game_sdk/src/service/http_client/`（公网 HTTPS/域名须走 Sidecar 代理规避 SB-005）；直接向 `@gate` 发送 `deliver` / `kick` 仅限 `server/game/src/service/agent/` 与 `server/game/src/lualib/player/`。
- **玩家模块禁令（`server/game/src/lualib/player/modules/`）**：禁用裸 `skynet.call`、裸 `skynet.sleep(`、`print(`、直接访问 `".database"` / `".redis"` / `".http_client"` 与 `os.time(`（业务时间一律走 `game.clock.now()`）；配表必须即时 `datatable.get()` 严禁缓存；严禁对自身同步调用 `player_call.call`；整数键映射落盘前须走 `bson_util.to_string_keys`。

---

## 4. 高频开发配方（可直接套用）

### 配方 1：新增客户端请求（`*Req` / `*Res`）

1. 在 `proto/<module>.proto` 定义同名配对的顶层消息（必须同时声明 `*Req` 和 `*Res`），并在 [proto/schema.proto](../../../proto/schema.proto) 中 `import public "<module>.proto";`。若需新增业务错误码，在 [proto/system.proto](../../../proto/system.proto) 的 `ErrorCode` `10000+` 号段末尾追加。
2. 在目标玩家模块声明 `requests` 映射并实现处理器（不覆盖系统请求 `PingReq`/`LoginReq`/`ReconnectReq`/`GmReq`）：

```lua
-- server/game/src/lualib/player/modules/<mod>.lua
MyModule.requests = {
    BuyItemReq = "on_buy_item",
}

---@param req { item_id: integer?, count: integer? }
---@return table? res, integer? err_code, string? err_msg
function MyModule:on_buy_item(req)
    local item_id = req and req.item_id or 0
    local cfg = datatable.get("item")[item_id]
    if not cfg then
        return nil, game_error.BAD_REQUEST, "unknown item_id"
    end
    self.items[item_id] = (self.items[item_id] or 0) + (req.count or 1)
    self:mark_dirty()
    return { item_id = item_id, total = self.items[item_id] }
end
```

3. 补充对应模块单元测试（参考 `server/game/tests/unit/demo_spec.lua`）。

### 配方 2：新增服务端推送（`*Push`）

1. 在 `proto/<module>.proto` 定义顶层 `*Push` 消息（确保 `schema.proto` 已 `import public`）。
2. 发送侧按所处位置二选一（两者均经 `agent` 分配单调 `sid` 并写入重连回放环）：

```lua
-- A. 在玩家模块内向当前玩家推送
self:send("ItemChangedPush", { item_id = item_id, total = self.items[item_id] })

-- B. 在非玩家服务（如 login、排行榜、活动）推送单人/多人/全服
local push = require("game.push")
push.to_player(player_id, "ItemChangedPush", { item_id = 1001, total = 5 })
push.to_players({ pid1, pid2 }, "SystemNoticePush", { title = "活动", content = "已开启" })
push.broadcast("SystemNoticePush", { title = "公告", content = "即将维护" })
```

### 配方 3：新增玩家模块（`PlayerModule`）

完整范本见 [demo.lua](../../../server/game/src/lualib/player/modules/demo.lua)。

1. 新建 `server/game/src/lualib/player/modules/<name>.lua`：继承 `player.module`，`ctor` 显式声明全部字段，`load(data)` 容忍旧档为 `nil`，`dump()` 用 `bson_util.to_string_keys` 处理整数键映射并返回纯 BSON 安全表：

```lua
local class = require("class")
local PlayerModule = require("player.module")
local bson_util = require("game.bson_util")

---@class game.BagModule: game.PlayerModule
---@field items table<integer, integer>
local BagModule = setmetatable(class(), { __index = PlayerModule })

BagModule.name = "bag"
BagModule.requests = {}
BagModule.commands = {}
BagModule.gm = {}

function BagModule:ctor(player, name)
    PlayerModule.ctor(self, player, name or BagModule.name)
    self.items = {}
end

function BagModule:load(data)
    if type(data) ~= "table" then
        return
    end
    self.items = type(data.items) == "table" and bson_util.to_int_keys(data.items) or {}
end

function BagModule:dump()
    return {
        items = bson_util.to_string_keys(self.items),
    }
end

return BagModule
```

2. 将模块加入 `server/game/src/lualib/player/modules.lua` 的有序数组，并在 `server/game/src/lualib/player/player.lua` 的 `---@class game.PlayerModules` 中补充字段注解。
3. 若需对既有线上玩家做一次性数据结构转换，向 `server/game/src/lualib/player/migrations.lua` 的 `Migrations.list` 追加 `{ id = "20260101_init_bag", fn = function(player) ... end }`（`id` 不含 `.` 和 `$`）。

### 配方 4：跨服务推送、跨玩家通信与离线收件箱投递

- **在线轻量跨玩家通知（不要求离线必达）**：目标模块声明 `commands = { deliver_notice = "on_deliver_notice" }`，调用方使用非阻塞 `player_call.send`（严禁对自身调用同步 `player_call.call`）：

```lua
local player_call = require("game.player_call")
player_call.send(target_player_id, "demo", "deliver_notice", {
    from = self.player.player_id,
    message = message,
})
```

- **离线/跨服静默投递（至多一次原子认领，离线发奖优先独立邮件）**：投递方用 `game.inbox.enqueue` 携带业务幂等键 `id`（`$setOnInsert` 置 `status="pending"` 防重插，仅新建或仍为 `pending` 时唤醒 `wake_inbox`）；框架在消费前先经 `claim_batch` 原子翻为 `claimed`，目标模块实现 `on_inbox(op)` 修改状态后 `self:mark_dirty()` 并返回 `true`，框架随即异步落盘并调用 `inbox.mark_done` 翻为终态 `done`（毒消息翻 `failed`，文档保留至 TTL 过期供防重插与 `POST /gm/inbox_stuck` 对账）：

```lua
-- 投递侧（如 GM、活动、发奖服务）
local inbox = require("game.inbox")
inbox.enqueue(player_id, {
    id = "reward:" .. order_id,
    kind = "bag_grant",
    payload = { item_id = 1001, count = 10 },
})

-- 消费侧（玩家模块内）
function BagModule:on_inbox(op)
    if op.kind ~= "bag_grant" then
        return false
    end
    local p = op.payload or {}
    self.items[p.item_id] = (self.items[p.item_id] or 0) + (p.count or 1)
    self:mark_dirty()
    return true
end
```

### 配方 5：新增 GM 命令（玩家级 vs 服级）

- **玩家级 GM（修改单玩家状态，供签名 `POST /gm/player_cmd` 与授权客户端 `GmReq` 调用）**：在玩家模块声明 `gm` 映射并校验入参 + 调 `self:mark_dirty()`：

```lua
BagModule.gm = {
    add_item = "gm_add_item",
}

function BagModule:gm_add_item(args)
    local item_id = math.tointeger(tonumber(args and args.item_id))
    local count = math.tointeger(tonumber(args and args.count))
    if not item_id or not count or count <= 0 then
        return nil, game_error.BAD_REQUEST, "item_id and positive count required"
    end
    self.items[item_id] = (self.items[item_id] or 0) + count
    self:mark_dirty()
    return { item_id = item_id, total = self.items[item_id] }
end
```

- **服级 GM（仅限签名 HTTP `POST /gm/:command`，绝不暴露给客户端 `GmReq`）**：在 `server/game/src/service/login/init.lua` 的 `Login:_register_gm_commands()` 注册 `{ name = "my_op", method = "_gm_my_op", desc = "..." }`，并实现 `Login:_gm_my_op(args)`（严格校验入参，返回 `{ ok = true, result = ... }` 或 `{ ok = false, code = game_error.BAD_REQUEST, error = "..." }`，审计日志由 `game.gm` 自动写入）。

### 配方 6：新增配表与 `datacheck` 校验

1. 在 `data/<name>.lua` 编写纯 Lua 数据表（无任何全局依赖，文件名符合 `^[%a_][%w_]*%.lua$`，示例见 [data/demo.lua](../../../data/demo.lua)）。
2. 在 `server/game/src/lualib/datacheck/<name>.lua` 实现校验与可选二级索引变换（参考 [datacheck/demo.lua](../../../server/game/src/lualib/datacheck/demo.lua)）：

```lua
local ItemCheck = {}

function ItemCheck.check(data)
    assert(type(data) == "table" and next(data) ~= nil, "item 配表不能为空")
    local validated, by_code = {}, {}
    for key, entry in pairs(data) do
        assert(math.type(key) == "integer" and entry.id == key, "非法主键: " .. tostring(key))
        assert(type(entry.code) == "string" and by_code[entry.code] == nil, "重复 code")
        -- 主索引与二级索引各持独立副本，兼容 sharetable 打包与热重载
        validated[key] = table.deep_copy(entry)
        by_code[entry.code] = table.deep_copy(entry)
    end
    validated.by_code = by_code
    return validated
end

return ItemCheck
```

3. 业务代码每次即时读取 `local item_tbl = datatable.get("item")`（**严禁缓存**）；线上热重载通过签名接口 `POST /gm/reload_data`（`{"names":["item"]}`）原子校验发布；补充 `server/game/tests/unit/datacheck_<name>_spec.lua` 单测。

### 配方 7：三段式经济事务与纯整数掉落（防重复 ID 扣费 / 防浮点 / 背包溢出落盘后发邮）

```lua
-- 1. datacheck/drop.lua（两段式跨表校验 item，强禁浮点数，预计算整数前缀和）
local Drop = require("game.drop")
return {
    check = function(data, get_table)
        return Drop.compile_table(data, get_table("item"))
    end,
}

-- 2. 玩家模块内抽奖/购买（即时读表 + 三段式经济事务 + 溢出自动挂入落盘后普通个人邮件）
local datatable = require("game.datatable")
local Drop = require("game.drop")
local Economy = require("game.economy")

local rewards = Drop.roll(datatable.get("drop")[drop_id])
local ok, res_or_err = Economy.exchange(self.player, {
    costs = { { id = 1, count = 100 } },
    grants = rewards,
    reason = "gacha_draw",
    biz_id = req_biz_id,
    overflow_mode = "mail", -- 或 "reject" 背包满拒绝
}, { adapter = self.player.modules.bag:as_economy_adapter() })
```

### 配方 8：发送/领取个人邮件与声明式条件进度

```lua
-- A. 离线发奖统一走个人邮件（在非玩家服务通过 .mail 发送，必带幂等 biz_key）
local network_rpc = require("network.rpc")
network_rpc.call_no_timeout(".mail", "send", player_id, {
    biz_key = "act_reward:" .. act_id .. ":" .. player_id,
    title = "活动奖励",
    content = "恭喜获奖",
    attachments = { { id = 1001, count = 50 } },
    source = "activity",
})

-- B. 声明式条件追踪（挂接 Player.events，load/add 自动 evaluate 同步存量状态）
local Condition = require("game.condition")
local Events = require("player.events")
self.tracker = Condition.new({
    player = self.player,
    target = self,
    on_change = "on_quest_progress",
    on_complete = "on_quest_complete",
})
self.tracker:add("quest_spend", {
    type = "counter",
    event = Events.ITEM_CONSUMED,
    filter = { item_id = 1 },
    target = 500,
})
```

### 配方 9：外部 HTTP 敏感词审核与四步缓存式唯一改名（放 `keyed_queue` 外）

```lua
-- 在非玩家队列服务或 agent 队列外调用，绝不在玩家模块内同步调 .http_client
local NameRegistry = require("game.name_registry")

local ok, err = NameRegistry.rename(player_id, new_name, {
    old_name = old_name,
    censor_opts = { url = "http://127.0.0.1:18080/censor", fail_policy = "open" },
    precheck_fn = function()
        -- 只读检查改名卡是否足够（先不扣费）
        return has_rename_card(player_id), "no_rename_card"
    end,
    commit_fn = function(final_name)
        -- 最后进入玩家 keyed_queue 复检扣卡并更新内存 player.name
        return commit_rename_in_queue(player_id, final_name)
    end,
    rollback_fn = function()
        -- 极端 DB 唯一索引冲突时退回改名卡与旧名
        rollback_rename_in_queue(player_id, old_name)
    end,
})
```

### 配方 10：支付回调防重发货与离线名片缓存

```lua
-- A. 支付回调服务：先验签 -> deliver_order 原子防重发货（经 .mail 幂等发奖）
local Payment = require("game.payment")
local network_rpc = require("network.rpc")

local sig_ok = Payment.verify_callback({
    alg = "rsa_sha256",
    key = channel_pub_pem,
    payload = raw_body,
    signature = sig_b64,
    signature_encoding = "base64",
})
if sig_ok then
    Payment.deliver_order(order_spec, function(order_doc)
        local code = network_rpc.call_no_timeout(".mail", "send", order_doc.player_id, {
            biz_key = "order:" .. order_doc.order_id,
            title = "充值到账",
            content = "感谢支持，请查收附件。",
            attachments = order_doc.rewards,
            source = "payment",
        })
        return code == 0
    end)
end

-- B. 批量离线玩家名片（Redis MGET 命中直返，未命中按 player_id 索引回源并 MSETEX）
local ProfileCache = require("game.profile_cache")
local profiles = ProfileCache.get_many({ "100001", "100002" })
```

---

## 5. 自检与门禁命令

```bash
python3 server/skynet_base/.agents/skills/skynet-base/scripts/check_base_sdk.py
python3 .agents/skills/game-sdk/scripts/check_game_sdk.py
make -C server check
```
