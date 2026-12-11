local pb = require("pb")

local ERROR_ENUM_TYPE = ".game.ErrorCode"

local FATAL_KICK_NAMES = {
    KICK_DUPLICATE_LOGIN = true,
    KICK_BANNED = true,
    KICK_ADMIN = true,
    KICK_PROTOCOL_ERROR = true,
}

local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.error"]

---@class game.ErrorState
---@field attached boolean
---@field by_name table<string, integer>
---@field by_code table<integer, string>
---@field fatal_kicks table<integer, boolean>
local state = (type(existing) == "table" and type(existing._state) == "table") and existing._state
    or {
        attached = false,
        by_name = {},
        by_code = {},
        fatal_kicks = {},
    }

---@class game.Error
---@field _state game.ErrorState
---@field OK integer
---@field BAD_REQUEST integer
---@field UNAUTHORIZED integer
---@field FORBIDDEN integer
---@field NOT_FOUND integer
---@field SESSION_EXPIRED integer
---@field PAYLOAD_TOO_LARGE integer
---@field RATE_LIMITED integer
---@field INTERNAL_ERROR integer
---@field SERVER_BUSY integer
---@field BUSY integer
---@field VERSION_TOO_OLD integer
---@field BANNED integer
---@field MAINTENANCE integer
---@field NOT_ONLINE integer
---@field KICK_DUPLICATE_LOGIN integer
---@field KICK_SERVER_SHUTDOWN integer
---@field KICK_GATE_SHUTDOWN integer
---@field KICK_SERVER_RESTARTED integer
---@field KICK_BANNED integer
---@field KICK_ADMIN integer
---@field KICK_IDLE_TIMEOUT integer
---@field KICK_PROTOCOL_ERROR integer
---@field KICK_SLOW_CONSUMER integer
---@field DEMO_INVALID_TEXT integer
local Error = {
    _state = state,
}

---@param tbl table
local function clear_table(tbl)
    for key in pairs(tbl) do
        tbl[key] = nil
    end
end

local function ensure_attached()
    if state.attached then
        return
    end
    if pb.type(ERROR_ENUM_TYPE) ~= nil then
        Error.attach()
        return
    end
    error("game.error 尚未初始化，请先加载并 attach protobuf schema")
end

---在 `helper.protobuf.load` / `helper.protobuf.attach` 之后从 `.game.ErrorCode` 读取全部枚举数值。
---@return true
function Error.attach()
    assert(pb.type(ERROR_ENUM_TYPE) ~= nil, "protobuf schema 未加载 .game.ErrorCode")

    clear_table(state.by_name)
    clear_table(state.by_code)
    clear_table(state.fatal_kicks)
    state.attached = false

    for enum_name in pb.fields(ERROR_ENUM_TYPE) do
        local code = pb.enum(ERROR_ENUM_TYPE, enum_name)
        assert(
            type(code) == "number" and math.type(code) == "integer",
            "无法读取 ErrorCode 枚举值: " .. tostring(enum_name)
        )
        state.by_name[enum_name] = code
        state.by_code[code] = enum_name
        if FATAL_KICK_NAMES[enum_name] then
            state.fatal_kicks[code] = true
        end
    end

    assert(state.by_name.OK == 0, "ErrorCode.OK 必须为 0")
    state.attached = true
    return true
end

---重置内部错误码缓存（供单元测试使用）。
function Error.reset()
    clear_table(state.by_name)
    clear_table(state.by_code)
    clear_table(state.fatal_kicks)
    state.attached = false
end

---按数值返回错误码名称，未知码统一返回 `"UNKNOWN"`。
---@param code integer
---@return string
function Error.name(code)
    ensure_attached()
    if type(code) ~= "number" or math.type(code) ~= "integer" then
        return "UNKNOWN"
    end
    return state.by_code[code] or "UNKNOWN"
end

---判断踢下线原因是否属于致命踢出（客户端不应自动重连）。
---@param reason integer
---@return boolean
function Error.is_fatal_kick(reason)
    ensure_attached()
    if type(reason) ~= "number" or math.type(reason) ~= "integer" then
        return false
    end
    return state.fatal_kicks[reason] == true
end

setmetatable(Error, {
    __index = function(_, key)
        if type(key) == "string" and key:match("^[A-Z][A-Z0-9_]*$") then
            ensure_attached()
            return state.by_name[key]
        end
        return nil
    end,
})

return Error
