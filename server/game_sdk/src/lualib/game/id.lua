local class = require("class")
local base_error = require("base_error")

local DEFAULT_DB_ADDR = ".database"
local DEFAULT_COLLECTION = "counters"
local DEFAULT_SEGMENT_SIZE = 1000
local DEFAULT_START_ID = 100001
local DEFAULT_SEQUENCE = "player_id"

---@class game.IdSegment
---@field cursor integer
---@field upper integer

---@class game.IdOptions
---@field db_addr network.RpcAddress?
---@field collection string?
---@field segment_size integer?
---@field start_id integer?
---@field rpc table?
---@field queue_factory (fun(): fun(fn: function, ...): ...)?

---@class game.Id
---@field new fun(self: game.Id, opts?: game.IdOptions): game.Id
---@field db_addr network.RpcAddress
---@field collection string
---@field segment_size integer
---@field start_id integer
---@field segments table<string, game.IdSegment>
---@field queues table<string, fun(fn: function, ...): ...>
---@field _rpc table?
---@field _queue_factory (fun(): fun(fn: function, ...): ...)?
---@overload fun(opts?: game.IdOptions): game.Id
local Id = class()

---@param target any
---@param mt table
local function attach_metatable(target, mt)
    setmetatable(target, mt)
end

attach_metatable(Id, {
    __call = function(cls, opts)
        return cls:new(opts)
    end,
})

---@param opts game.IdOptions?
function Id:ctor(opts)
    assert(opts == nil or type(opts) == "table", "game.id 选项必须是 table 或 nil")
    local db_addr = opts and opts.db_addr or DEFAULT_DB_ADDR
    local collection = opts and opts.collection or DEFAULT_COLLECTION
    local segment_size = opts and opts.segment_size or DEFAULT_SEGMENT_SIZE
    local start_id = opts and opts.start_id or DEFAULT_START_ID

    assert(type(collection) == "string" and collection ~= "", "collection 必须是非空字符串")
    assert(
        type(segment_size) == "number" and math.type(segment_size) == "integer" and segment_size >= 1,
        "segment_size 必须是正整数"
    )
    assert(
        type(start_id) == "number" and math.type(start_id) == "integer" and start_id >= 1,
        "start_id 必须是正整数"
    )
    assert(opts == nil or opts.queue_factory == nil or type(opts.queue_factory) == "function", "queue_factory 必须是函数")

    self.db_addr = db_addr
    self.collection = collection
    self.segment_size = segment_size
    self.start_id = start_id
    self.segments = {}
    self.queues = {}
    self._rpc = opts and opts.rpc or nil
    self._queue_factory = opts and opts.queue_factory or nil
end

---@return table
function Id:_get_rpc()
    return self._rpc or require("network.rpc")
end

---@param seq string
---@return fun(fn: function, ...): ...
function Id:_get_queue(seq)
    local lock = self.queues[seq]
    if not lock then
        local factory = self._queue_factory or require("skynet.queue")
        lock = factory()
        self.queues[seq] = lock
    end
    return lock
end

---@param seq string
---@return string
function Id:_refill_and_take(seq)
    -- 获得串行锁后二次检查，避免并发协程重复向数据库申请多余号段。
    local seg = self.segments[seq]
    if seg and seg.cursor <= seg.upper then
        local allocated = seg.cursor
        seg.cursor = allocated + 1
        return tostring(allocated)
    end

    local rpc = self:_get_rpc()
    local req = {
        query = { _id = seq },
        update = { ["$inc"] = { next_id = self.segment_size } },
        upsert = true,
        new = true,
    }
    local code, doc = rpc.call_no_timeout(self.db_addr, "find_and_modify", self.collection, req)
    if code == base_error.call_fail then
        -- 多节点并发首次初始化空 counters 集合时 MongoDB 可能抛 E11000，重试一次即可命中已建文档。
        code, doc = rpc.call_no_timeout(self.db_addr, "find_and_modify", self.collection, req)
    end
    assert(code == base_error.succ, "分配号段失败 seq=" .. seq .. " code=" .. tostring(code))
    assert(
        type(doc) == "table"
        and type(doc.next_id) == "number"
        and math.type(doc.next_id) == "integer"
        and doc.next_id >= self.segment_size,
        "计数器文档格式无效 seq=" .. seq
    )

    local range_end = (self.start_id - 1) + doc.next_id
    local range_start = range_end - self.segment_size + 1
    self.segments[seq] = {
        cursor = range_start + 1,
        upper = range_end,
    }
    return tostring(range_start)
end

---按号段分配下一个全局唯一字符串 ID（默认序列 `"player_id"`）。
---@param sequence_name string?
---@return string
function Id:next_id(sequence_name)
    local seq = sequence_name or DEFAULT_SEQUENCE
    assert(type(seq) == "string" and seq ~= "", "sequence_name 必须是非空字符串")

    local seg = self.segments[seq]
    if seg and seg.cursor <= seg.upper then
        local allocated = seg.cursor
        seg.cursor = allocated + 1
        return tostring(allocated)
    end

    local lock = self:_get_queue(seq)
    return lock(self._refill_and_take, self, seq)
end

return Id
