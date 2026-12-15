local class = require("class")

---@class game.PlayerModule
---@field name string 模块唯一名称（用于存档字段 `modules.<name>` 与跨玩家命令路由）
---@field schema string? 持久化 Schema 消息名（如 `"DemoData"`）；纯运行时模块留空
---@field requests table<string, string> 客户端请求映射 `{ ReqName = "method_name" }`
---@field commands table<string, string> 内部跨玩家命令映射 `{ cmd_name = "method_name" }`
---@field gm table<string, string> 玩家级 GM 命令映射 `{ gm_name = "method_name" }`
---@field new fun(self: game.PlayerModule, player: game.Player, name?: string): game.PlayerModule
---@field player game.Player 所属玩家对象
---@field data table? 由框架创建的独立 ORM 持久化根对象（按模块独立采集并隔离异常），纯运行时模块为 `nil`
local PlayerModule = class()

PlayerModule.name = ""
PlayerModule.schema = nil
PlayerModule.requests = {}
PlayerModule.commands = {}
PlayerModule.gm = {}

---@param player game.Player
---@param name string?
function PlayerModule:ctor(player, name)
    self.player = player
    self.data = nil
    if name ~= nil then
        self.name = name
    end
end

---向所属玩家推送下行消息（会分配 `sid` 并进入断线重连回放环）。
---@param push_name string
---@param body table
function PlayerModule:send(push_name, body)
    self.player:send_push(push_name, body)
end

---将与当前玩家存档绑定的普通个人邮件暂存在内存队列中，仅在对应存档落盘成功后向 `.mail` 尝试发送一次（失败或崩溃不自动重投）。
---@param mail_spec game.MailSpec
---@return game.MailSpec
function PlayerModule:send_mail_after_save(mail_spec)
    return self.player:queue_pending_mail(mail_spec)
end

---触发玩家内局部事件。
---@param event any
---@param ... any
function PlayerModule:emit(event, ...)
    self.player:emit(event, ...)
end

---监听玩家内局部事件（存方法名以兼容热修）。
---@param event any
---@param method string
---@return integer handle
function PlayerModule:on_event(event, method)
    return self.player:on_event(event, self, method)
end

---一次性监听玩家内局部事件（首次触发前自动退订，存方法名以兼容热修）。
---@param event any
---@param method string
---@return integer handle
function PlayerModule:once_event(event, method)
    return self.player:once_event(event, self, method)
end

---取消玩家内局部事件监听。
---@param handle integer
---@return boolean
function PlayerModule:off_event(handle)
    return self.player:off_event(handle)
end

---注册一次性玩家定时器（回调自动进入玩家串行队列并校验对象身份）。
---@param delay_sec number
---@param method string
---@param ... any
---@return integer handle
function PlayerModule:timer_after(delay_sec, method, ...)
    return self.player:timer_after(delay_sec, self.name, method, ...)
end

---注册周期性玩家定时器（回调自动进入玩家串行队列并校验对象身份）。
---@param interval_sec number
---@param method string
---@param ... any
---@return integer handle
function PlayerModule:timer_every(interval_sec, method, ...)
    return self.player:timer_every(interval_sec, self.name, method, ...)
end

---取消玩家定时器。
---@param handle integer?
---@return boolean
function PlayerModule:cancel_timer(handle)
    return self.player:cancel_timer(handle)
end

---首次创角或老档新增本持久化模块时调用，用于初始化 `self.data` 默认值。
function PlayerModule:on_create() end

---从已有存档加载并绑定 `self.data` 后调用（可选），用于构建纯运行时缓存或校验状态；抛错将中止本次登录。
function PlayerModule:on_load() end

---首次 `ReadyReq` 时在 `authed` 态触发一次，用于一次性上线初始化（定时器、监听、上线状态等；期间业务推送会被丢弃，防止增量抢在全量前；不随重复 `ReadyReq` 重跑）。
function PlayerModule:on_login() end

---每次 `ReadyReq` 处于 `online` 态时调用（首次紧跟 `on_login` 与切上线之后，重复 `ReadyReq` 可重入）；仅负责无副作用的全量状态同步推送。
function PlayerModule:on_ready() end

---已就绪会话断线重连成功后调用（在 `ReconnectRes`、回放补帧、`check_rollover` 之后）。
function PlayerModule:on_reconnect() end

---网络连接断开进入宽限期时调用。
function PlayerModule:on_disconnect() end

---宽限期到期或关服卸载前调用（在最终落盘之前）。
function PlayerModule:on_logout() end

---逻辑跨天时调用（仅触发一次）。
---@param _prev_day integer
---@param _cur_day integer
function PlayerModule:on_new_day(_prev_day, _cur_day) end

---逻辑跨周时调用（仅触发一次）。
---@param _prev_week integer
---@param _cur_week integer
function PlayerModule:on_new_week(_prev_week, _cur_week) end

---处理延迟投递收件箱消息；返回 `true` 表示已认领处理。
---@param _op table
---@return boolean
function PlayerModule:on_inbox(_op)
    return false
end

return PlayerModule
