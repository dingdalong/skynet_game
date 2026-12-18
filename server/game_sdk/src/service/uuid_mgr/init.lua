local class = require("class")
local log = require("log")
local Metrics = require("helper.metrics")
local uuid = require("game.uuid")

---@class game_sdk.UuidMgrService
---@field new fun(self: game_sdk.UuidMgrService): game_sdk.UuidMgrService
---@field generator game.UuidGenerator?
---@field node_name string
---@field fix_id integer
---@field allocated_total integer
---@field rpc_calls_total integer
local UuidMgrService = class()

UuidMgrService.commands = {
    alloc_range = true,
    info = true,
}

function UuidMgrService:ctor()
    self.generator = nil
    self.node_name = ""
    self.fix_id = 0
    self.allocated_total = 0
    self.rpc_calls_total = 0
end

---@param params game.UuidGeneratorOptions?
function UuidMgrService:init(params)
    local opts = type(params) == "table" and params or {}
    self.generator = uuid.new(opts)
    self.node_name = self.generator:validate_config()
    self.fix_id = 0
    log.info("uuid_mgr", "init", "节点 UUID 发号服务已就绪（按需懒申号） node=%s", self.node_name)
end

---@param _ base.CommandContext?
---@param count integer?
---@return integer ts_offset
---@return integer fix_id
---@return integer start_seq
function UuidMgrService:alloc_range(_, count)
    local gen = assert(self.generator, "uuid_mgr 尚未初始化")
    local n = count == nil and 1 or count
    local ts_offset, fix_id, start_seq = gen:alloc_range(n)
    if self.fix_id == 0 then
        self.fix_id = fix_id
        self.node_name = gen.node_name or self.node_name
        log.info("uuid_mgr", "alloc_fix_id", "节点首次取号已分配固定编号 node=%s fix_id=%d", self.node_name, self.fix_id)
    end
    self.rpc_calls_total = self.rpc_calls_total + 1
    self.allocated_total = self.allocated_total + n
    return ts_offset, fix_id, start_seq
end

---@param _ base.CommandContext?
---@return table
function UuidMgrService:info(_)
    local gen = assert(self.generator, "uuid_mgr 尚未初始化")
    return {
        node_name = self.node_name,
        fix_id = self.fix_id,
        last_ts = gen.last_ts,
        allocated_total = self.allocated_total,
        rpc_calls_total = self.rpc_calls_total,
    }
end

---@return boolean
function UuidMgrService:close()
    return true
end

---@param service_label string
---@return helper.MetricFamily[]
function UuidMgrService:metrics(service_label)
    local reg = Metrics:new({ service = service_label })
    reg:define("uuid_allocated_total", "counter", "Total number of entity UUIDs allocated by this node")
    reg:define("uuid_rpc_calls_total", "counter", "Total number of alloc_range RPC calls handled by uuid_mgr")
    reg:define("uuid_node_fix_id", "gauge", "Fixed 16-bit node identifier assigned to this node")
    reg:inc("uuid_allocated_total", nil, self.allocated_total)
    reg:inc("uuid_rpc_calls_total", nil, self.rpc_calls_total)
    reg:set("uuid_node_fix_id", nil, self.fix_id)
    return reg:export()
end

return UuidMgrService
