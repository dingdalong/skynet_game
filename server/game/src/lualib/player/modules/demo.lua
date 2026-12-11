local class = require("class")
local PlayerModule = require("player.module")
local game_error = require("game.error")
local datatable = require("game.datatable")
local player_call = require("game.player_call")

local DEMO_ITEM_ID = 1001
local MAX_MESSAGE_BYTES = 1024
local UINT32_MAX = 0xFFFFFFFF

---@param value any
---@return integer?
local function to_uint32(value)
    local num = tonumber(value)
    if type(num) ~= "number" or num ~= num or num == math.huge or num == -math.huge then
        return nil
    end
    local int_val = math.tointeger(num)
    if int_val == nil or int_val < 0 or int_val > UINT32_MAX then
        return nil
    end
    return int_val
end

---示例玩法模块：展示客户端请求、配表读取、脏标记持久化、跨玩家通信、GM、跨天与收件箱的标准写法。
---@class game.DemoModule: game.PlayerModule
---@field new fun(self: game.DemoModule, player: game.Player, name?: string): game.DemoModule
---@field echo_count integer 累计回声次数
---@field daily_echo_count integer 当日回声次数（跨天重置）
---@field last_message string 最近一次回声内容
---@field inbox_count integer 已处理的延迟投递收件箱次数
---@field last_new_day integer 最近一次触发跨天的逻辑日索引
local DemoModule = setmetatable(class(), { __index = PlayerModule })

DemoModule.name = "demo"

DemoModule.requests = {
    EchoReq = "on_echo",
    NoticeReq = "on_notice",
}

DemoModule.commands = {
    deliver_notice = "on_deliver_notice",
}

DemoModule.gm = {
    set_count = "gm_set_count",
}

---@param player game.Player
---@param name string?
function DemoModule:ctor(player, name)
    PlayerModule.ctor(self, player, name or DemoModule.name)
    self.echo_count = 0
    self.daily_echo_count = 0
    self.last_message = ""
    self.inbox_count = 0
    self.last_new_day = 0
end

---@param data table?
function DemoModule:load(data)
    if type(data) ~= "table" then
        return
    end
    self.echo_count = data.echo_count or 0
    self.daily_echo_count = data.daily_echo_count or 0
    self.last_message = data.last_message or ""
    self.inbox_count = data.inbox_count or 0
    self.last_new_day = data.last_new_day or 0
end

---@return table
function DemoModule:dump()
    return {
        echo_count = self.echo_count,
        daily_echo_count = self.daily_echo_count,
        last_message = self.last_message,
        inbox_count = self.inbox_count,
        last_new_day = self.last_new_day,
    }
end

---@param code string
---@return table?
function DemoModule:find_item_by_code(code)
    if type(code) ~= "string" or code == "" then
        return nil
    end
    local demo_table = datatable.get("demo")
    local by_code = demo_table and demo_table.by_code
    if type(by_code) ~= "table" then
        return nil
    end
    return by_code[code]
end

---@param req { message: string? }
---@return table? res
---@return integer? err_code
---@return string? err_msg
function DemoModule:on_echo(req)
    local message = req and req.message or ""
    if
        type(message) ~= "string"
        or message == ""
        or #message > MAX_MESSAGE_BYTES
        or message:find("\0", 1, true)
        or utf8.len(message) == nil
    then
        return nil, game_error.DEMO_INVALID_TEXT, "message must be 1..1024 valid UTF-8 bytes without NUL"
    end
    if self.echo_count >= UINT32_MAX then
        return nil, game_error.BAD_REQUEST, "echo_count overflow"
    end

    local demo_table = datatable.get("demo")
    local item = demo_table and demo_table[DEMO_ITEM_ID]
    local item_name = item and item.name or ""

    self.echo_count = self.echo_count + 1
    self.daily_echo_count = self.daily_echo_count + 1
    self.last_message = message
    self:mark_dirty()

    return {
        message = message,
        count = self.echo_count,
        player_id = self.player.player_id,
        demo_item_name = item_name,
    }
end

---@param req { target_player_id: string?, message: string? }
---@return table? res
---@return integer? err_code
---@return string? err_msg
function DemoModule:on_notice(req)
    local target_player_id = req and req.target_player_id or ""
    local message = req and req.message or ""
    if type(target_player_id) ~= "string" or target_player_id == "" then
        return nil, game_error.BAD_REQUEST, "target_player_id required"
    end
    if
        type(message) ~= "string"
        or message == ""
        or #message > MAX_MESSAGE_BYTES
        or message:find("\0", 1, true)
        or utf8.len(message) == nil
    then
        return nil, game_error.DEMO_INVALID_TEXT, "message must be 1..1024 valid UTF-8 bytes without NUL"
    end

    -- 跨玩家发送必须使用非阻塞 send，避免双人互相调用形成死锁。
    player_call.send(target_player_id, "demo", "deliver_notice", {
        from = self.player.player_id,
        message = message,
    })
    return {
        delivered = true,
    }
end

---@param args { from: string?, message: string? }
---@return { delivered: boolean }
function DemoModule:on_deliver_notice(args)
    self:send("NoticePush", {
        from_player_id = (args and args.from) or "",
        message = (args and args.message) or "",
    })
    return { delivered = true }
end

---@param args { count: number|string|nil }
---@return table? res
---@return integer? err_code
---@return string? err_msg
function DemoModule:gm_set_count(args)
    local count = to_uint32(args and args.count)
    if count == nil then
        return nil, game_error.BAD_REQUEST, "count must be an integer in 0..4294967295"
    end
    self.echo_count = count
    self:mark_dirty()
    return { echo_count = self.echo_count }
end

---@param _prev_day integer
---@param cur_day integer
function DemoModule:on_new_day(_prev_day, cur_day)
    self.daily_echo_count = 0
    self.last_new_day = cur_day
    self:mark_dirty()
end

---@param op { _id: string?, id: string?, kind: string?, payload: table? }
---@return boolean
function DemoModule:on_inbox(op)
    local kind = op and op.kind
    local payload = (op and type(op.payload) == "table") and op.payload or {}
    if kind == "demo_grant" then
        local raw_count = payload.count
        local delta = raw_count == nil and 1 or to_uint32(raw_count)
        if delta == nil or (self.echo_count + delta) > UINT32_MAX then
            return false
        end
        self.echo_count = self.echo_count + delta
        self.inbox_count = self.inbox_count + 1
        self:mark_dirty()
        return true
    end
    if kind == "demo_notice" then
        local from_id = payload.from
        local msg_text = payload.message
        if
            (from_id ~= nil and (type(from_id) ~= "string" or utf8.len(from_id) == nil))
            or (msg_text ~= nil and (type(msg_text) ~= "string" or utf8.len(msg_text) == nil))
        then
            return false
        end
        -- 先发送通知推送再修改状态并标脏，避免编码抛错时状态已递增却被标记 failed 造成状态与通知不一致。
        self:send("NoticePush", {
            from_player_id = from_id or "system",
            message = msg_text or "",
        })
        self.inbox_count = self.inbox_count + 1
        self:mark_dirty()
        return true
    end
    return false
end

return DemoModule
