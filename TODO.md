# 后续待办清单（TODO）

记录当前阶段暂缓实现、留待对应里程碑再落地的加固与演进事项。已完成项直接移除，历史由 Git 提交记录承载。

## 公网暴露前

- [ ] **底座 `http/websocket.lua` 分片帧上限防护**（需走 [`skynet_base`](server/skynet_base/README.md#六跨项目-submodule-协作与防分叉纪律) 四步流程在底座仓修改并发新 tag）
  - 现状：Skynet 底层 `3rd/skynet/lualib/http/websocket.lua` 接收连续 0 字节分片帧时未限制分片数量，公网直连 `ws_gate` 存在 OOM 风险（本仓外层已补齐 WS `ping` 洪泛限流与单 IP 限连）。
  - 方案：在底座仓为单条分片流补齐分片计数/总字节数上限；若公网前置反代/WAF 已拦截异常分片，可降低优先级。

## 接入正式游戏业务时

- [ ] **离线发奖改为独立邮件集合 + 持久化去重凭证**
  - 现状：`game.inbox`（`pending_ops`）定位为“至少送达一次（at-least-once）”的静默投递通道，在 `players` 落盘成功与 `inbox.ack` 删库之间存在极小崩溃重放窗口（见 [datatable-and-inbox.md](server/game_sdk/docs/datatable-and-inbox.md) 与 [AGENTS.md](AGENTS.md)）。
  - 方案：运营补偿、排行/活动结算、好友赠礼、离线充值发货等统一落独立邮件集合（按唯一业务来源幂等写入、玩家领奖原子防重）；若某模块确需经 `game.inbox` 做静默增益，须在模块自身存档中随同一次 `$set` 原子写入已处理 `op_id` 凭证。

## 运营监控与多节点扩服时

- [ ] **`game.inbox` 毒消息指标告警与死信转储**
  - 现状：无模块认领或 `on_inbox` 抛错的毒消息已被跳过不堵队头，7 天后由 TTL 自动清理。
  - 方案：接入真实运营监控后，补充毒消息计数 Prometheus 指标，必要时将多次失败条目转存死信集合并告警。
- [ ] **多节点部署下的跨机限流与 GM 防重放**
  - 现状：`ws_gate` 单 IP 限连与 `admin` GM 签名 nonce 去重表目前为单机内存态。
  - 方案：扩为多 `gate` / 多 `game` 时，优先由前置四层/七层网关做全局 IP 限连、由运维入口固定路由到指定 `game` 节点（内部已有跨节点 GM 同步）；若需要无状态负载均衡打散 GM 请求，再下沉共享防重放存储。
