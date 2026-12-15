local class = require("class")

local SYSTEM_REQUESTS = {
    PingReq = true,
    LoginReq = true,
    ReadyReq = true,
    ReconnectReq = true,
    GmReq = true,
}

---@class game.ModuleOrderEntry
---@field name string
---@field cls game.PlayerModule
---@field schema string?

---@class game.RequestRoute
---@field module_name string
---@field method string
---@field req_name string
---@field res_name string
---@field msg_id integer

---@class game.CommandRoute
---@field module_name string
---@field cmd_name string
---@field method string

---@class game.GmRoute
---@field module_name string
---@field gm_name string
---@field method string

---@class game.PlayerRegistry
---@field new fun(self: game.PlayerRegistry): game.PlayerRegistry
---@field order game.ModuleOrderEntry[] 有序模块注册表
---@field by_name table<string, game.PlayerModule> 按模块名索引的模块类
---@field requests table<integer, game.RequestRoute> 按 msg_id 索引的客户端请求路由
---@field commands table<string, table<string, game.CommandRoute>> 按 (module_name, cmd_name) 索引的内部命令路由
---@field gm table<string, game.GmRoute> 按 gm_name 索引的玩家 GM 命令路由
local Registry = class()

function Registry:ctor()
    self.order = {}
    self.by_name = {}
    self.requests = {}
    self.commands = {}
    self.gm = {}
end

---@param name any
---@param label string
local function assert_non_empty_string(name, label)
    assert(type(name) == "string" and name ~= "", label .. " 必须是非空字符串")
end

---@param cls table
---@param method any
---@param label string
local function assert_method(cls, method, label)
    assert_non_empty_string(method, label)
    assert(
        type(cls[method]) == "function",
        string.format("%s 指向的方法不存在: %s", label, tostring(method))
    )
end

---根据有序模块列表校验并构建请求/命令/GM 路由表（须在 `protocol.attach()` 之后调用）。
---@param module_list game.PlayerModule[]
---@param protocol_mod table?
---@param save_schema_mod table?
---@return game.PlayerRegistry
function Registry.build(module_list, protocol_mod, save_schema_mod)
    assert(type(module_list) == "table", "module_list 必须是数组")
    local protocol = protocol_mod or require("game.protocol")
    if type(protocol.attach) == "function" then
        protocol.attach()
    end
    local save_schema = save_schema_mod or require("player.save_schema")
    assert(
        type(save_schema) == "table" and type(save_schema.PlayerSave) == "table",
        "save_schema 缺少 PlayerSave 定义"
    )

    local reg = Registry:new()
    local seen_req_names = {}

    for index = 1, #module_list do
        local cls = module_list[index]
        assert(type(cls) == "table", string.format("玩家模块 #%d 必须是 table", index))
        assert_non_empty_string(cls.name, string.format("玩家模块 #%d 的 name", index))
        local name = cls.name
        assert(
            not name:find(".", 1, true) and not name:find("$", 1, true) and name:sub(1, 2) ~= "__",
            "玩家模块名不能包含 '.'/'$' 或以 '__' 开头: " .. name
        )
        assert(not reg.by_name[name], "重复的玩家模块名: " .. name)
        assert(type(cls.new) == "function", "玩家模块必须由 class() 定义: " .. name)

        local schema_name = cls.schema
        if schema_name ~= nil then
            assert_non_empty_string(schema_name, name .. ".schema")
            local expected_schema = save_schema[schema_name]
            assert(
                type(expected_schema) == "table",
                string.format("玩家模块 %s 声明的 Schema 未定义: %s", name, schema_name)
            )
        end

        reg.order[#reg.order + 1] = { name = name, cls = cls, schema = schema_name }
        reg.by_name[name] = cls
        reg.commands[name] = {}

        if cls.requests ~= nil then
            assert(type(cls.requests) == "table", "模块 requests 必须是 table: " .. name)
            for req_name, method in pairs(cls.requests) do
                assert_non_empty_string(req_name, name .. ".requests key")
                assert(not SYSTEM_REQUESTS[req_name], "禁止玩家模块覆盖系统请求: " .. req_name)
                assert(protocol.is_request(req_name), "非法的客户端请求消息名: " .. req_name)
                assert(not seen_req_names[req_name], "重复注册的客户端请求: " .. req_name)
                assert_method(cls, method, string.format("%s.requests.%s", name, req_name))

                local res_name = protocol.response_of(req_name)
                assert(
                    type(res_name) == "string" and res_name ~= "" and protocol.id_of(res_name) ~= nil,
                    string.format("客户端请求缺少对应的 *Res 消息定义: %s", req_name)
                )
                local msg_id = assert(protocol.id_of(req_name), "无法获取请求消息 ID: " .. req_name)
                assert(not reg.requests[msg_id], "重复的客户端请求 msg_id: " .. req_name)

                seen_req_names[req_name] = true
                reg.requests[msg_id] = {
                    module_name = name,
                    method = method,
                    req_name = req_name,
                    res_name = res_name,
                    msg_id = msg_id,
                }
            end
        end

        if cls.commands ~= nil then
            assert(type(cls.commands) == "table", "模块 commands 必须是 table: " .. name)
            local mod_cmds = reg.commands[name]
            for cmd_name, method in pairs(cls.commands) do
                assert_non_empty_string(cmd_name, name .. ".commands key")
                assert_method(cls, method, string.format("%s.commands.%s", name, cmd_name))
                mod_cmds[cmd_name] = {
                    module_name = name,
                    cmd_name = cmd_name,
                    method = method,
                }
            end
        end

        if cls.gm ~= nil then
            assert(type(cls.gm) == "table", "模块 gm 必须是 table: " .. name)
            for gm_name, method in pairs(cls.gm) do
                assert_non_empty_string(gm_name, name .. ".gm key")
                assert_method(cls, method, string.format("%s.gm.%s", name, gm_name))
                assert(not reg.gm[gm_name], "重复注册的玩家 GM 命令: " .. gm_name)
                reg.gm[gm_name] = {
                    module_name = name,
                    gm_name = gm_name,
                    method = method,
                }
            end
        end
    end

    return reg
end

---@param msg_id integer
---@return game.RequestRoute?
function Registry:get_request(msg_id)
    return self.requests[msg_id]
end

---@param module_name string
---@param cmd_name string
---@return game.CommandRoute?
function Registry:get_command(module_name, cmd_name)
    local mod_cmds = self.commands[module_name]
    if not mod_cmds then
        return nil
    end
    return mod_cmds[cmd_name]
end

---查找玩家 GM 命令，同时支持 `"set_count"` 与 `"demo.set_count"` 两种写法。
---@param command string
---@return game.GmRoute?
function Registry:get_gm(command)
    if type(command) ~= "string" or command == "" then
        return nil
    end
    local direct = self.gm[command]
    if direct then
        return direct
    end
    local mod_name, sub_cmd = command:match("^([^%.]+)%.(.+)$")
    if mod_name and sub_cmd then
        local entry = self.gm[sub_cmd]
        if entry and entry.module_name == mod_name then
            return entry
        end
    end
    return nil
end

---@return string[]
function Registry:list_gm()
    local names = {}
    for name in pairs(self.gm) do
        names[#names + 1] = name
    end
    table.sort(names)
    return names
end

return Registry
