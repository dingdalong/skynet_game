# GM 控制台、管理 HTTP 服务、审计日志与监控指标

本手册说明 `admin` 运维 HTTP 服务的暴露边界、`game.signed_request` 签名规范、GM 命令分层与 `GmReq` 权限隔离、`game.audit` 审计规范，以及 O(1) 有界基数监控指标设计。底座 HTTP 与 Prometheus 渲染细节见 [http-and-metrics.md](../../skynet_base/docs/http-and-metrics.md)，端口与超时配置见各节点 `etc/cfg/common.lua` 与 `schema.lua`。

## 能力与源码入口

| 场景 | 用什么 | 源码（以源码为准） |
| --- | --- | --- |
| 节点运维 HTTP 服务（`/healthz`、`/metrics`、签名 `POST /gm/:command`） | `admin` 服务 | [admin/init.lua](../src/service/admin/init.lua) |
| 规范字符串 HMAC-SHA256 签发/验签与有界 Nonce 防重放 | `require("game.signed_request")` | [signed_request.lua](../src/lualib/game/signed_request.lua) |
| 服级与玩家级 GM 命令注册表、服级命令执行审计 | `require("game.gm")` | [gm.lua](../src/lualib/game/gm.lua) |
| 结构化 JSON 审计日志门面 | `require("game.audit")` | [audit.lua](../src/lualib/game/audit.lua) |
| 网关指标采集 | `ws_gate:metrics` | [ws_gate/init.lua](../../gate/src/service/ws_gate/init.lua) |
| 服级 GM 注册实现与登录指标 | `login` 服务 | [login/init.lua](../../game/src/service/login/init.lua) |
| 玩家级 `GmReq` 隔离与代理指标 | `agent` 服务 | [agent/init.lua](../../game/src/service/agent/init.lua) |

---

## 一、`admin` HTTP 服务与暴露边界

- **仅内网回环暴露**：每个节点启动独立 `.admin` 服务，默认仅绑定回环地址，不面向公网暴露。`gate` 仅挂载 `GET /healthz` 与 `GET /metrics`；`game` 额外挂载签名 `POST /gm/:command` 并转发至 `.login:gm_execute`。
- **入站请求体保护**：底层复用了底座 `helper.http_server` 与 Skynet 原生 `httpd.read_request` 的接收期请求体大小限制（超限直接返回 `413`）及读超时保护，GM 接口仅接受 JSON Object 或空体。具体 HTTP 状态码映射以 [admin/init.lua](../src/service/admin/init.lua) 为准。

---

## 二、规范 HMAC 签名与防重放契约（`game.signed_request`）

所有 `POST /gm/:command` 请求必须通过 `game.signed_request` 验签，密钥通过 `ADMIN_SECRET_FILE` 从只读密钥文件注入（未配置密钥直接 fail-closed 拒绝）。

### 规范待签名串（外部运维脚本接入契约）

6 行以 `\n` 拼接：

```text
UPPER(METHOD)
RAW_PATH
RAW_QUERY
X-TIMESTAMP
X-NONCE
SHA256_HEX(BODY)
```

请求头名称不区分大小写，Lua 可调用 `SignedRequest.sign(...)` 生成：

- `x-timestamp`：Unix 时间戳，十进制整数秒。
- `x-nonce`：每次请求唯一的随机串，1 至 128 字节，不含 `\r` 或 `\n`。
- `x-signature`：`HMAC_SHA256_HEX(admin.secret, canonical_string)`，以 64 个小写十六进制字符表示。

### 严格校验顺序（安全经验）

1. 检查服务端密钥已配置、请求头完整、`nonce` 无换行、时间戳落入允许时间窗内；
2. 校验签名格式并用常数时间 `helper.crypto.equals` 比对签名；
3. **仅在验签通过后**淘汰过期 Nonce 并写入有界最小堆防重放——避免未鉴权垃圾流量刷爆防重放缓存。

---

## 三、GM 分层分工与客户端 `GmReq` 权限隔离

> 充值订单管理、异常核账与客服补偿归属外部 GM 后台（见 [充值职责](external-and-commerce.md#gm-payment)）；游戏服内建命令仅覆盖服级运维与只读对账，不提供充值补发入口。

- **服级 GM（`POST /gm/:command`）**：命令与入参见 [login/init.lua](../../game/src/service/login/init.lua)。`game.gm` 记录命令执行的成功与失败。验签或 JSON 校验失败由接入层拒绝，不进入命令审计。RPC 异常时须另行核实执行结果。
- **跨节点同步**：维护、配表、日志级别、时钟偏移和开服时间会尝试同步至其他 `game` 节点。`reload_data` 先在本节点发布，再通知对端。对端失败时已发布的节点不会自动回滚，须逐节点核实版本。
- **客户端 `GmReq` 两层硬隔离**：
  1. **准入隔离**：仅当非生产环境开启 `gm.client_enabled`（`prod` 启动期强阻断），或该玩家账号/存档具备 `is_gm` 权限时放行，否则返回 `FORBIDDEN`。
  2. **作用域隔离**：`GmReq` 仅分发到当前玩家的 `module.gm` 命令，不转发服级 GM 或其他玩家的命令。进入客户端 GM 处理器后记录 `gm_client` 审计事件。

---

## 四、结构化 JSON 审计日志（`game.audit`）

- `game.audit.emit(event, fields)` 输出单行 `[audit] <json>` 至标准输出，**不受 `log.set_level` 级别过滤影响**，便于日志采集侧按业务号、玩家与事件类型检索。
- **安全与容错边界**：字段含不可编码值时自动降级输出核心标量摘要而不崩溃主流程；**审计与错误日志严禁记录密钥、令牌、签名原文或完整支付报文**。
- **核账原则**：
  - 围绕登录/封号/GM、经济变更（`economy_change*`）、邮件投递与领取（`mail_*`）、支付订单（`payment_*`）、改名（`player_rename*`）、静默收件箱（`inbox_*`）与停服存盘失败（`shutdown_save_failed`）留痕，具体事件字段以各调用处源码为准。
  - 区分“内存执行成功”“邮件投递成功”“附件认领成功”与“玩家存档落盘成功”——人工补差必须结合业务记录、存档与日志核实实际缺口，不能仅凭单一失败或超时日志直接补发。
  - 关服期间 MongoDB 暂不可用时，`.agent_*` 交接增量后正常释放，`.database` 保持 `closing` 暂停退出并持续输出 `shutdown_drain_waiting` 告警（`.alert` 保持 `ready`）待恢复自动排空；仅当交接被拒或框架异常触发 `shutdown_save_failed` 时保留内存脏对象待人工修复后重停补存，且不重跑 `on_logout`。

---

## 五、O(1) 有界基数监控指标与 `/metrics` 单飞保护

- **`/metrics` 防打爆保护**：`admin` 对 Prometheus 抓取结果做短周期缓存，缓存过期期间的并发抓取通过**单飞合并（Single-Flight）**共享同一次带超时透传的 `.main:metrics` 采集，底座 `Node:metrics` 自动跳过 `.admin` 防自调用死锁，采集失败返回 `503`。
- **热路径与基数铁律**：
  - 所有业务指标在热路径只做 O(1) 内存计数，`metrics()` 钩子绝不让出；
  - **所有标签严格限定为有界枚举集合**（如 `service`、已注册消息名、`ErrorCode` 名称、`status = "ok" | "fail"`），**严禁将 `player_id`、`account`、`session_id` 或 `ip` 等无界高基数字段放入标签**。
  - 各服务暴露的具体指标名称以 `ws_gate`、`login`、`agent`、`database`、`uuid_mgr`、`mail`、`alert`、`http_client` 源码中的 `metrics()` 实现为准。
