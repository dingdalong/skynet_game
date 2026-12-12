local class = require("class")

---@class game.PlayerModule
---@field name string 模块唯一名称（用于存档字段 `modules.<name>` 与跨玩家命令路由）
---@field requests table<string, string> 客户端请求映射 `{ ReqName = "method_name" }`
---@field commands table<string, string> 内部跨玩家命令映射 `{ cmd_name = "method_name" }`
---@field gm table<string, string> 玩家级 GM 命令映射 `{ gm_name = "method_name" }`
---@field new fun(self: game.PlayerModule, player: game.Player, name?: string): game.PlayerModule
---@field player game.Player 所属玩家对象
local PlayerModule = class()

PlayerModule.name = ""
PlayerModule.requests = {}
PlayerModule.commands = {}
PlayerModule.gm = {}

---@param player game.Player
---@param name string?
function PlayerModule:ctor(player, name)
    self.player = player
    if name ~= nil then
        self.name = name
    end
end

---标记本模块数据已变更，下次落盘时增量写入。
function PlayerModule:mark_dirty()
    self.player:mark_dirty(self.name)
end

---向所属玩家推送下行消息（会分配 `sid` 并进入断线重连回放环）。
---@param push_name string
---@param body table
function PlayerModule:send(push_name, body)
    self.player:send_push(push_name, body)
end

---通过持久化玩家发件箱（`players.outbox`）发送与玩家存档强绑定的普通个人邮件（存档成功后按 `biz_key` 幂等落入 `mails`）。
---@param mail_spec game.MailSpec
---@return game.MailSpec
function PlayerModule:send_outbox_mail(mail_spec)
    return self.player:queue_outbox_mail(mail_spec)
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

---从存档加载本模块数据；新模块上线时旧档可能为 `nil`，实现须容忍缺省。
---@param _data table?
function PlayerModule:load(_data) end

---导出可安全写入 MongoDB BSON 的纯表快照；无持久化状态的模块可返回 `nil`。
---@return table?
function PlayerModule:dump()
    return nil
end

---首次创角时调用（在写入初始存档之前）。
function PlayerModule:on_create() end

---每次完整登录成功后调用（在 `LoginRes`、`check_rollover`、`apply_claimed_inbox_ops` 之后）。
function PlayerModule:on_login() end

---断线重连成功后调用（在 `ReconnectRes`、回放补帧、`check_rollover`、`apply_claimed_inbox_ops` 之后）。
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
