local class = require("class")
local protobuf = require("helper.protobuf")
local protocol = require("game.protocol")
local game_error = require("game.error")
local PlayerModule = require("player.module")
local Registry = require("player.registry")
local Modules = require("player.modules")

describe("player.registry", function()
    before_each(function()
        assert.is_true(protobuf.load("../../proto"))
        protocol.attach()
        game_error.attach()
    end)

    it("正确注册默认模块列表并支持 request/command/gm 查表", function()
        local reg = Registry.build(Modules, protocol)
        assert.are.equal(1, #reg.order)
        assert.are.equal("demo", reg.order[1].name)
        assert.are.equal("DemoData", reg.order[1].schema)

        local echo_id = assert(protocol.id_of("EchoReq"))
        local echo_route = assert(reg:get_request(echo_id))
        assert.is_table(echo_route)
        assert.are.equal("demo", echo_route.module_name)
        assert.are.equal("on_echo", echo_route.method)
        assert.are.equal("EchoReq", echo_route.req_name)
        assert.are.equal("EchoRes", echo_route.res_name)

        local cmd = assert(reg:get_command("demo", "deliver_notice"))
        assert.is_table(cmd)
        assert.are.equal("on_deliver_notice", cmd.method)
        assert.is_nil(reg:get_command("demo", "missing"))
        assert.is_nil(reg:get_command("missing", "deliver_notice"))

        local gm1 = assert(reg:get_gm("set_count"))
        local gm2 = reg:get_gm("demo.set_count")
        assert.is_table(gm1)
        assert.are.same(gm1, gm2)
        assert.are.equal("gm_set_count", gm1.method)
        assert.is_nil(reg:get_gm("other.set_count"))
        assert.are.same({ "gen_uuid", "set_count" }, reg:list_gm())
    end)

    it("遇到重复模块名、重复请求、重复 GM、系统消息覆盖、缺失方法或缺失 *Res 时 fail-fast", function()
        local function make_mod(name, opts)
            local M = setmetatable(class(), { __index = PlayerModule })
            M.name = name
            M.requests = opts.requests or {}
            M.commands = opts.commands or {}
            M.gm = opts.gm or {}
            function M:ctor(player, mod_name)
                PlayerModule.ctor(self, player, mod_name)
            end

            for method_name, fn in pairs(opts.methods or {}) do
                M[method_name] = fn
            end
            return M
        end

        -- 重复模块名
        local dup_a = make_mod("dup", {})
        local dup_b = make_mod("dup", {})
        assert.has_error(function()
            Registry.build({ dup_a, dup_b }, protocol)
        end)

        -- 模块名含非法字符 '.' / '$' 或 ORM 保留前缀 '__'
        assert.has_error(function()
            Registry.build({ make_mod("bad.name", {}) }, protocol)
        end)
        assert.has_error(function()
            Registry.build({ make_mod("$bad", {}) }, protocol)
        end)
        assert.error_matches(function()
            Registry.build({ make_mod("__reserved", {}) }, protocol)
        end, "以 '__' 开头")

        -- 重复客户端请求
        local req_a = make_mod("mod_a", {
            requests = { EchoReq = "handle" },
            methods = { handle = function() end },
        })
        local req_b = make_mod("mod_b", {
            requests = { EchoReq = "handle" },
            methods = { handle = function() end },
        })
        assert.has_error(function()
            Registry.build({ req_a, req_b }, protocol)
        end)

        -- 重复 GM 命令
        local gm_a = make_mod("gm_a", {
            gm = { reset_all = "do_reset" },
            methods = { do_reset = function() end },
        })
        local gm_b = make_mod("gm_b", {
            gm = { reset_all = "do_reset" },
            methods = { do_reset = function() end },
        })
        assert.has_error(function()
            Registry.build({ gm_a, gm_b }, protocol)
        end)

        -- 禁止覆盖系统请求
        for _, sys_req in ipairs({ "PingReq", "LoginReq", "ReadyReq", "ReconnectReq", "GmReq" }) do
            local bad_sys = make_mod("sys_" .. sys_req, {
                requests = { [sys_req] = "handle" },
                methods = { handle = function() end },
            })
            assert.has_error(function()
                Registry.build({ bad_sys }, protocol)
            end)
        end

        -- 方法不存在
        local missing_method = make_mod("no_method", {
            requests = { EchoReq = "nonexistent" },
        })
        assert.has_error(function()
            Registry.build({ missing_method }, protocol)
        end)

        -- 缺失 *Res 的协议定义
        local fake_proto = {
            attach = function() end,
            is_request = function(name)
                return name == "OrphanReq"
            end,
            response_of = function()
                return nil
            end,
            id_of = function(name)
                return name == "OrphanReq" and 12345 or nil
            end,
        }
        local orphan = make_mod("orphan", {
            requests = { OrphanReq = "handle" },
            methods = { handle = function() end },
        })
        assert.has_error(function()
            Registry.build({ orphan }, fake_proto)
        end)

        -- 模块声明未知 Schema 时 fail-fast；声明已有独立 Schema 时无需 PlayerModules 集中登记即可合法注册
        local bad_schema_mod = make_mod("demo", {})
        bad_schema_mod.schema = "NonExistentData"
        assert.error_matches(function()
            Registry.build({ bad_schema_mod }, protocol)
        end, "Schema 未定义")

        local other_mod = make_mod("other_mod", {})
        other_mod.schema = "DemoData"
        local other_reg = Registry.build({ other_mod }, protocol)
        assert.are.equal("DemoData", other_reg.order[1].schema)
    end)
end)
