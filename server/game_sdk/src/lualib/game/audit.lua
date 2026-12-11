local cjson = require("cjson.safe")

---@class game.Audit
local Audit = {}

---输出结构化 JSON 审计日志行（经 `log.info("audit", ...)` 写往标准输出）。
---@param event string
---@param fields table?
---@return string encoded
function Audit.emit(event, fields)
    assert(type(event) == "string" and event ~= "", "audit event 必须是非空字符串")
    assert(fields == nil or type(fields) == "table", "audit fields 必须是 table 或 nil")

    local ts = os.time()
    local encoded, err = cjson.encode({
        event = event,
        ts = ts,
        fields = fields or {},
    })
    if type(encoded) ~= "string" then
        encoded = assert(cjson.encode({
            event = event,
            ts = ts,
            encode_error = tostring(err),
        }))
    end
    require("log").info("audit", "%s", encoded)
    return encoded
end

return Audit
