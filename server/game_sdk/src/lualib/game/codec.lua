local protobuf = require("helper.protobuf")

local ENVELOPE_TYPE = "game.Envelope"
local PACKAGE_PREFIX = "game."

local M = {}

---@param name string
---@return string
local function message_type(name)
    assert(type(name) == "string" and name:match("^[A-Z][A-Za-z0-9_]*$") ~= nil,
        "无效的游戏协议消息名: " .. tostring(name))
    return PACKAGE_PREFIX .. name
end

---@param fields table
---@return string
function M.encode_envelope(fields)
    return protobuf.encode(ENVELOPE_TYPE, fields)
end

---@param data string
---@return table
function M.decode_envelope(data)
    local envelope = protobuf.decode(ENVELOPE_TYPE, data)
    assert(type(envelope) == "table", "无效的协议信封")
    return envelope
end

---@param cmd string
---@param body table
---@return string
function M.encode_message(cmd, body)
    return protobuf.encode(message_type(cmd), body)
end

---@param cmd string
---@param data string
---@return table
function M.decode_message(cmd, data)
    local decoded = protobuf.decode(message_type(cmd), data)
    assert(type(decoded) == "table", "无效的协议消息体: " .. tostring(cmd))
    return decoded
end

---@param seq integer
---@param res_cmd string
---@param body table
---@return string
function M.encode_response(seq, res_cmd, body)
    return M.encode_envelope({
        seq = seq,
        cmd = res_cmd,
        payload = M.encode_message(res_cmd, body),
        code = 0,
        error = "",
    })
end

---@param seq integer
---@param cmd string
---@param code integer
---@param err_message string
---@return string
function M.encode_error(seq, cmd, code, err_message)
    return M.encode_envelope({
        seq = seq,
        cmd = cmd or "",
        payload = "",
        code = code,
        error = err_message or "internal error",
    })
end

return M
