# 后续待办清单（TODO）

记录当前阶段暂缓实现、留待对应里程碑再落地的加固与演进事项。已完成项直接移除，历史由 Git 提交记录承载。

## 公网暴露前

- [ ] **底座 `http/websocket.lua` 分片帧上限防护**（需走 [`skynet_base`](server/skynet_base/README.md#六跨项目-submodule-协作与防分叉纪律) 四步流程在底座仓修改并发新 tag）
  - 现状：Skynet 底层 `3rd/skynet/lualib/http/websocket.lua` 接收连续 0 字节分片帧时未限制分片数量，公网直连 `ws_gate` 存在 OOM 风险（本仓外层已补齐 WS `ping` 洪泛限流与单 IP 限连）。
  - 方案：在底座仓为单条分片流补齐分片计数/总字节数上限；若公网前置反代/WAF 已拦截异常分片，可降低优先级。

## 接入正式游戏业务时

- [ ] **按[节点固定编号与共享序列](server/game_sdk/docs/gameplay-core.md#uuid-lifetime)重构 UUID**。保留 30/16/17 位布局。节点内统一发号，支持单次 RPC 批量取号。验证新增服务及重启不消耗节点编号、并发取号不重复、编号越界不回绕。
- [ ] **按[充值职责](server/game_sdk/docs/external-and-commerce.md#gm-payment)对接外部 GM 后台**（服内补发入口 `order_reissue` / `reissue_stuck` 已移除，待接入游戏服向外部 GM 后台申请订单与通知发货入口）。验证重复通知、超时和客服核账。
- [ ] **实现 [Ready 就绪流程](server/game_sdk/docs/protocol-and-push.md#ready-flow)**。同步调整协议、客户端接入说明、网关、玩家模块和集成测试。验证 Ready 前无业务推送、重复全量同步无重复副作用、已就绪重连按序补帧。
- [ ] **简化[登录与人数控制](server/game_sdk/docs/player-and-modules.md)**。去掉封号尾部复查，验证角色存档不覆盖账号封禁。令牌桶配合低频人数估算，容许短暂超员。

## 运营监控与多节点扩服时

- [ ] **`game.inbox` 毒消息指标告警与死信转储**
  - 现状：无模块认领或 `on_inbox` 抛错的毒消息已被跳过不堵队头，7 天后由 TTL 自动清理。
  - 方案：接入真实运营监控后，补充毒消息计数 Prometheus 指标，必要时将多次失败条目转存死信集合并告警。
- [ ] **多节点部署下的跨机限流与 GM 防重放**
  - 现状：`ws_gate` 单 IP 限连与 `admin` GM 签名 nonce 去重表目前为单机内存态。
  - 方案：扩为多 `gate` / 多 `game` 时，优先由前置四层/七层网关做全局 IP 限连、由运维入口固定路由到指定 `game` 节点（内部已有跨节点 GM 同步）；若需要无状态负载均衡打散 GM 请求，再下沉共享防重放存储。
