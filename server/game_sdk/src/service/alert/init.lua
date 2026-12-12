local skynet = require("skynet")
local class = require("class")
local cjson = require("cjson.safe")
local TokenBucket = require("helper.token_bucket")
local Metrics = require("helper.metrics")

local DEFAULT_WINDOW_SEC = 60
local DEFAULT_MAX_KEYS = 1024
local DEFAULT_RATE_CAPACITY = 20
local DEFAULT_RATE_PER_SEC = 1
local MAX_SIG_HEAD_BYTES = 128

---纯 Lua FNV-1a 32 位哈希，构造告警指纹。
---@param s string
---@return string
local function fnv1a_hex(s)
    local h = 2166136261
    for i = 1, #s do
        h = ((h ~ s:byte(i)) * 16777619) & 0xFFFFFFFF
    end
    return string.format("%08x", h)
end

---@param event table
---@return string
local function build_fingerprint(event)
    local tag = tostring(event.tag or "")
    local action = tostring(event.action or "")
    local msg = tostring(event.message or "")
    local first_line = msg:match("^([^\r\n]*)") or msg
    if #first_line > MAX_SIG_HEAD_BYTES then
        first_line = first_line:sub(1, MAX_SIG_HEAD_BYTES)
    end
    return fnv1a_hex(tag .. "\0" .. action .. "\0" .. first_line)
end

---@class game_sdk.AlertBucket
---@field last_sent_at number
---@field suppressed integer

---@class game_sdk.AlertService
---@field new fun(self: game_sdk.AlertService): game_sdk.AlertService
---@field window_sec number
---@field max_keys integer
---@field buckets table<string, game_sdk.AlertBucket>
---@field bucket_count integer
---@field rate_bucket helper.TokenBucket?
---@field sink (fun(payload: table))?
---@field now_fn (fun(): number)?
---@field received_total integer
---@field sent_total integer
---@field suppressed_dedup_total integer
---@field suppressed_rate_total integer
local AlertService = class()

AlertService.commands = {
    report = true,
    stats = true,
    set_sink = true,
}

function AlertService:ctor()
    self.window_sec = DEFAULT_WINDOW_SEC
    self.max_keys = DEFAULT_MAX_KEYS
    self.buckets = {}
    self.bucket_count = 0
    self.rate_bucket = nil
    self.sink = nil
    self.now_fn = nil
    self.received_total = 0
    self.sent_total = 0
    self.suppressed_dedup_total = 0
    self.suppressed_rate_total = 0
end

---@param params { window_sec: number?, max_keys: integer?, rate_capacity: number?, rate_per_sec: number?, sink: (fun(payload: table))?, now_fn: (fun(): number)? }?
function AlertService:init(params)
    local opts = type(params) == "table" and params or {}
    self.window_sec = opts.window_sec or DEFAULT_WINDOW_SEC
    self.max_keys = opts.max_keys or DEFAULT_MAX_KEYS
    self.now_fn = opts.now_fn
    self.sink = opts.sink
    local cap = opts.rate_capacity or DEFAULT_RATE_CAPACITY
    local rate = opts.rate_per_sec or DEFAULT_RATE_PER_SEC
    self.rate_bucket = TokenBucket:new(cap, rate, self.now_fn)
end

---@return number
function AlertService:_now()
    if self.now_fn then
        return self.now_fn()
    end
    return skynet.now() / 100
end

---@param now number
function AlertService:_evict_if_full(now)
    if self.bucket_count < self.max_keys then
        return
    end
    local oldest_fp = nil
    local oldest_at = math.huge
    for fp, b in pairs(self.buckets) do
        if (now - b.last_sent_at) >= self.window_sec then
            self.buckets[fp] = nil
            self.bucket_count = self.bucket_count - 1
        elseif b.last_sent_at < oldest_at then
            oldest_at = b.last_sent_at
            oldest_fp = fp
        end
    end
    if self.bucket_count >= self.max_keys and oldest_fp ~= nil then
        self.buckets[oldest_fp] = nil
        self.bucket_count = self.bucket_count - 1
    end
end

---@param payload table
function AlertService:_dispatch(payload)
    if type(self.sink) == "function" then
        -- 严禁在 sink 失败时回写 log.failure，防止自触发死循环。
        local ok, err = pcall(self.sink, payload)
        if not ok then
            skynet.error("[alert_sink_err] " .. tostring(err))
        end
        return
    end
    local encoded = cjson.encode(payload)
    skynet.error("[alert] " .. (encoded or tostring(payload.message)))
end

---接收本节点任意服务经 `skynet.send(".alert", "lua", "report", event)` 上报的错误告警，执行指纹去重与全局限流。
---@param _ base.CommandContext?
---@param event table
---@return boolean dispatched
function AlertService:report(_, event)
    if type(event) ~= "table" then
        return false
    end
    self.received_total = self.received_total + 1

    local now = self:_now()
    local fp = build_fingerprint(event)
    local bucket = self.buckets[fp]
    if bucket ~= nil and (now - bucket.last_sent_at) < self.window_sec then
        bucket.suppressed = bucket.suppressed + 1
        self.suppressed_dedup_total = self.suppressed_dedup_total + 1
        return false
    end

    if self.rate_bucket and not self.rate_bucket:allow(1) then
        if bucket ~= nil then
            bucket.suppressed = bucket.suppressed + 1
        end
        self.suppressed_rate_total = self.suppressed_rate_total + 1
        return false
    end

    local prev_suppressed = 0
    if bucket == nil then
        self:_evict_if_full(now)
        bucket = { last_sent_at = now, suppressed = 0 }
        self.buckets[fp] = bucket
        self.bucket_count = self.bucket_count + 1
    else
        prev_suppressed = bucket.suppressed
        bucket.suppressed = 0
        bucket.last_sent_at = now
    end

    self.sent_total = self.sent_total + 1
    local payload = {
        fingerprint = fp,
        level = event.level or "error",
        tag = tostring(event.tag or ""),
        action = tostring(event.action or ""),
        message = tostring(event.message or ""),
        suppressed = prev_suppressed,
        ts = os.time(),
    }
    if type(event.extra) == "table" then
        payload.extra = event.extra
    end
    self:_dispatch(payload)
    return true
end

---@param _ base.CommandContext?
---@param sink_fn (fun(payload: table))?
---@return boolean
function AlertService:set_sink(_, sink_fn)
    assert(sink_fn == nil or type(sink_fn) == "function", "sink_fn 必须是函数或 nil")
    self.sink = sink_fn
    return true
end

---@param _ base.CommandContext?
---@return table
function AlertService:stats(_)
    return {
        received = self.received_total,
        sent = self.sent_total,
        suppressed_dedup = self.suppressed_dedup_total,
        suppressed_rate = self.suppressed_rate_total,
        active_buckets = self.bucket_count,
    }
end

---@return boolean
function AlertService:close()
    return true
end

---@param service_label string
---@return helper.MetricFamily[]
function AlertService:metrics(service_label)
    local reg = Metrics:new({ service = service_label })
    reg:define("alert_received_total", "counter", "Total number of alert events received by this node")
    reg:define("alert_sent_total", "counter", "Total number of deduplicated alerts dispatched")
    reg:define("alert_suppressed_total", "counter", "Total number of alerts suppressed by dedup or rate limit")
    reg:inc("alert_received_total", nil, self.received_total)
    reg:inc("alert_sent_total", nil, self.sent_total)
    reg:inc("alert_suppressed_total", { reason = "dedup" }, self.suppressed_dedup_total)
    reg:inc("alert_suppressed_total", { reason = "rate" }, self.suppressed_rate_total)
    return reg:export()
end

return AlertService
