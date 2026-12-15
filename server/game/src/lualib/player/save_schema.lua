-- Code generated from schema_define.lua
-- DO NOT EDIT!

local orm = require "orm"
local tointeger = math.tointeger
local sformat = string.format

local number = setmetatable({
    type = "number",
}, {
    __tostring = function()
        return "schema_number"
    end,
})

local integer = setmetatable({
    type = "integer",
}, {
    __tostring = function()
        return "schema_integer"
    end,
})

local string = setmetatable({
    type = "string",
}, {
    __tostring = function()
        return "schema_string"
    end,
})

local boolean = setmetatable({
    type = "boolean",
}, {
    __tostring = function()
        return "schema_boolean"
    end,
})

local function _parse_k_tp(k, need_tp)
    if need_tp == integer then
        local nk = tointeger(k)
        if tointeger(k) == nil then
            error(sformat("not equal k type. need integer, real: %s, k: %s, need_tp: %s", type(k), tostring(k),
                tostring(need_tp)))
        end
        return nk
    elseif need_tp == string then
        return tostring(k)
    end
    error(sformat("not support need_tp type: %s, k: %s", tostring(need_tp), tostring(k)))
end

local function _check_k_tp(k, need_tp)
    if need_tp == integer then
        if (type(k) ~= "number") or (tointeger(k) == nil) then
            error(sformat("not equal k type. need integer, real: %s, k: %s, need_tp: %s", type(k), tostring(k),
                tostring(need_tp)))
        end
        return
    elseif need_tp == string then
        if type(k) ~= "string" then
            error(sformat("not equal k type. need string, real: %s, k: %s, need_tp: %s", type(k), tostring(k),
                tostring(need_tp)))
        end
        return
    end
    error(sformat("not support need_tp type: %s, k: %s", tostring(need_tp), tostring(k)))
end

local function _check_v_tp(v, need_tp)
    if need_tp == integer then
        if (type(v) ~= "number") or (tointeger(v) == nil) then
            error(sformat("not equal v type. need integer, real: %s, v: %s, need_tp: %s", type(v), tostring(v),
                tostring(need_tp)))
        end
        return
    elseif need_tp == number then
        if type(v) ~= "number" then
            error(sformat("not equal v type. need number, real: %s, v: %s, need_tp: %s", type(v), tostring(v),
                tostring(need_tp)))
        end
        return
    elseif need_tp == string then
        if type(v) ~= "string" then
            error(sformat("not equal v type. need string, real: %s, v: %s, need_tp: %s", type(v), tostring(v),
                tostring(need_tp)))
        end
        return
    elseif need_tp == boolean then
        if type(v) ~= "boolean" then
            error(sformat("not equal v type. need boolean, real: %s, v: %s, need_tp: %s", type(v), tostring(v),
                tostring(need_tp)))
        end
        return
    end
    if v ~= need_tp then
        error(sformat("not equal v type. need_tp: %s, v: %s", tostring(need_tp), tostring(v)))
    end
end

local function parse_k_func(need_tp)
    return function(self, k)
        return _parse_k_tp(k, need_tp)
    end
end

local function check_k_func(need_tp)
    return function(self, k)
        _check_k_tp(k, need_tp)
    end
end

local function check_kv_func(k_need_tp, v_need_tp)
    return function(self, k, v)
        _check_k_tp(k, k_need_tp)
        _check_v_tp(v, v_need_tp)
    end
end

local function parse_k(self, k)
    local schema = self[k]
    if not schema then
        error(sformat("not exist key: %s", k))
    end
    return k
end

local function check_k(self, k)
    local schema = self[k]
    if not schema then
        error(sformat("not exist key: %s", k))
    end
end

local function check_kv(self, k, v)
    local schema = self[k]
    if not schema then
        error(sformat("not exist key: %s", k))
    end

    _check_v_tp(v, schema)
end

local DemoData = { type = "struct" }
local PlayerSave = { type = "struct" }
local map_string_boolean = { type = "map" }

setmetatable(DemoData, {
    __tostring = function()
        return "schema_DemoData"
    end,
})
DemoData.daily_echo_count = integer
DemoData.echo_count = integer
DemoData.inbox_count = integer
DemoData.last_message = string
DemoData.last_new_day = integer
DemoData._parse_k = parse_k
DemoData._check_k = check_k
DemoData._check_kv = check_kv
DemoData.new = function(init)
    return orm.new(DemoData, init)
end
local DemoData_fields = { "daily_echo_count", "echo_count", "inbox_count", "last_message", "last_new_day" }
DemoData.fields = function()
    return DemoData_fields
end

setmetatable(map_string_boolean, {
    __tostring = function()
        return "schema_map_string_boolean"
    end,
    __index = function(t, k)
        return boolean
    end,
})
map_string_boolean._parse_k = parse_k_func(string)
map_string_boolean._check_k = check_k_func(string)
map_string_boolean._check_kv = check_kv_func(string, boolean)
map_string_boolean.new = function(init)
    return orm.new(map_string_boolean, init)
end

setmetatable(PlayerSave, {
    __tostring = function()
        return "schema_PlayerSave"
    end,
})
PlayerSave.account = string
PlayerSave.applied_migrations = map_string_boolean
PlayerSave.created_at = integer
PlayerSave.flags = map_string_boolean
PlayerSave.last_day_index = integer
PlayerSave.last_login_at = integer
PlayerSave.last_week_index = integer
PlayerSave._parse_k = parse_k
PlayerSave._check_k = check_k
PlayerSave._check_kv = check_kv
PlayerSave.new = function(init)
    return orm.new(PlayerSave, init)
end
local PlayerSave_fields = { "account", "applied_migrations", "created_at", "flags", "last_day_index", "last_login_at",
    "last_week_index" }
PlayerSave.fields = function()
    return PlayerSave_fields
end

return {
    DemoData = DemoData,
    PlayerSave = PlayerSave,
    map_string_boolean = map_string_boolean,
}
