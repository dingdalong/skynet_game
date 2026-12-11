local class = require("class")

---@class game.GmServerSpec
---@field handler fun(args: table, ctx: table): any
---@field desc string?

---@class game.GmPlayerSpec
---@field handler (fun(args: table, ctx: table): any)?
---@field module string?
---@field method string?
---@field desc string?

---@class game.GmOptions
---@field audit table?

---@class game.Gm
---@field new fun(self: game.Gm, opts?: game.GmOptions): game.Gm
---@field server_commands table<string, game.GmServerSpec>
---@field player_commands table<string, game.GmPlayerSpec>
---@field _audit table?
---@overload fun(opts?: game.GmOptions): game.Gm
local Gm = class()

---@param target any
---@param mt table
local function attach_metatable(target, mt)
    setmetatable(target, mt)
end

attach_metatable(Gm, {
    __call = function(cls, opts)
        return cls:new(opts)
    end,
})

---@param name any
local function assert_command_name(name)
    assert(
        type(name) == "string" and name ~= "" and not name:find("%s"),
        "GM 命令名必须是非空无空白字符串: " .. tostring(name)
    )
end

---@param opts game.GmOptions?
function Gm:ctor(opts)
    assert(opts == nil or type(opts) == "table", "game.gm 选项必须是 table 或 nil")
    self.server_commands = {}
    self.player_commands = {}
    self._audit = opts and opts.audit or nil
end

---@return table
function Gm:_get_audit()
    return self._audit or require("game.audit")
end

---注册服级 GM 命令。
---@param name string
---@param spec game.GmServerSpec|fun(args: table, ctx: table): any
---@return game.Gm
function Gm:register_server(name, spec)
    assert_command_name(name)
    assert(self.server_commands[name] == nil, "重复注册服级 GM 命令: " .. name)
    local normalized
    if type(spec) == "function" then
        normalized = { handler = spec }
    else
        assert(type(spec) == "table" and type(spec.handler) == "function", "服级 GM spec 必须包含 handler 函数")
        normalized = table.copy(spec)
    end
    self.server_commands[name] = normalized
    return self
end

---注册玩家级 GM 命令描述。
---@param name string
---@param spec game.GmPlayerSpec|fun(args: table, ctx: table): any
---@return game.Gm
function Gm:register_player(name, spec)
    assert_command_name(name)
    assert(self.player_commands[name] == nil, "重复注册玩家级 GM 命令: " .. name)
    local normalized
    if type(spec) == "function" then
        normalized = { handler = spec }
    else
        assert(type(spec) == "table", "玩家级 GM spec 必须是 table 或函数")
        normalized = table.copy(spec)
    end
    self.player_commands[name] = normalized
    return self
end

---@param name string
---@return boolean
function Gm:has_server(name)
    return type(name) == "string" and self.server_commands[name] ~= nil
end

---@param name string
---@return boolean
function Gm:has_player(name)
    return type(name) == "string" and self.player_commands[name] ~= nil
end

---@param name string
---@return game.GmServerSpec?
function Gm:get_server(name)
    if type(name) ~= "string" then
        return nil
    end
    return self.server_commands[name]
end

---@param name string
---@return game.GmPlayerSpec?
function Gm:get_player(name)
    if type(name) ~= "string" then
        return nil
    end
    return self.player_commands[name]
end

---执行服级 GM 命令，并对成功/失败全路径记录结构化审计日志。
---@param name string
---@param args table?
---@param ctx table?
---@return boolean ok
---@return any result_or_err
function Gm:execute_server(name, args, ctx)
    local audit = self:_get_audit()
    local call_ctx = type(ctx) == "table" and ctx or {}
    local spec = type(name) == "string" and self.server_commands[name] or nil
    if not spec then
        audit.emit("gm", {
            scope = "server",
            command = tostring(name),
            ok = false,
            error = "unknown_command",
            actor = call_ctx.actor,
            source = call_ctx.source,
        })
        return false, "unknown_command"
    end

    local call_args = args == nil and {} or args
    local ok, result = xpcall(spec.handler, debug.traceback, call_args, call_ctx)
    local audit_ok = ok
    local audit_err = not ok and tostring(result) or nil
    local audit_code = nil
    if ok and type(result) == "table" then
        audit_code = result.code
        if result.ok == false then
            audit_ok = false
            audit_err = result.error ~= nil and tostring(result.error) or "failed"
        end
    end
    audit.emit("gm", {
        scope = "server",
        command = name,
        ok = audit_ok,
        code = audit_code,
        args = call_args,
        actor = call_ctx.actor,
        source = call_ctx.source,
        error = audit_err,
    })
    if not ok then
        return false, tostring(result)
    end
    return true, result
end

---@param registry table<string, table>
---@return { name: string, desc: string?, module: string?, method: string? }[]
local function export_sorted_commands(registry)
    local names = {}
    for name in pairs(registry) do
        names[#names + 1] = name
    end
    table.sort(names)

    local items = {}
    for index = 1, #names do
        local name = names[index]
        local spec = registry[name]
        items[index] = {
            name = name,
            desc = spec.desc,
            module = spec.module,
            method = spec.method,
        }
    end
    return items
end

---列出已注册的服级与玩家级 GM 命令清单（按名称排序）。
---@return { server: table[], player: table[] }
function Gm:list()
    return {
        server = export_sorted_commands(self.server_commands),
        player = export_sorted_commands(self.player_commands),
    }
end

return Gm
