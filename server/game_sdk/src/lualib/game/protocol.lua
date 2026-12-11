local pb = require("pb")
local protobuf = require("helper.protobuf")
local hash = require("helper.hash")

local HEADER_FORMAT = ">I4I4I4i4"
local HEADER_SIZE = 16
local UINT32_MAX = 0xFFFFFFFF
local INT32_MIN = -0x80000000
local INT32_MAX = 0x7FFFFFFF
local READY_TYPE = ".game.ErrorCode"
local PACKAGE_PREFIX = "game."
local PB_GAME_MESSAGE_PATTERN = "^%.game%.([A-Z][A-Za-z0-9_]*)$"

local modname = ...
local existing = (type(modname) == "string" and package.loaded[modname]) or package.loaded["game.protocol"]

---@class game.ProtocolState
---@field attached boolean
---@field name_to_id table<string, integer>
---@field id_to_name table<integer, string>
---@field name_to_full table<string, string>
---@field req_to_res table<string, string>
---@field requests table<string, boolean>
---@field responses table<string, boolean>
---@field pushes table<string, boolean>
local state = (type(existing) == "table" and type(existing._state) == "table") and existing._state
    or {
        attached = false,
        name_to_id = {},
        id_to_name = {},
        name_to_full = {},
        req_to_res = {},
        requests = {},
        responses = {},
        pushes = {},
    }

---@class game.Frame
---@field id integer
---@field seq integer
---@field sid integer
---@field code integer
---@field payload string
---@field error string

---@class game.FrameOptions
---@field id integer?
---@field seq integer?
---@field sid integer?
---@field code integer?
---@field payload string?
---@field error string?

---@class game.Protocol
---@field HEADER_SIZE integer
---@field _state game.ProtocolState
local Protocol = {
    HEADER_SIZE = HEADER_SIZE,
    _state = state,
}

---@param tbl table
local function clear_table(tbl)
    for key in pairs(tbl) do
        tbl[key] = nil
    end
end

---@param value any
---@param field string
---@return integer
local function assert_uint32(value, field)
    assert(
        type(value) == "number" and math.type(value) == "integer" and value >= 0 and value <= UINT32_MAX,
        field .. " 必须是 [0, 0xFFFFFFFF] 范围内的整数"
    )
    return value
end

---@param value any
---@param field string
---@return integer
local function assert_int32(value, field)
    assert(
        type(value) == "number" and math.type(value) == "integer" and value >= INT32_MIN and value <= INT32_MAX,
        field .. " 必须是 [-0x80000000, 0x7FFFFFFF] 范围内的整数"
    )
    return value
end

---@param name any
---@return string?
local function to_short_name(name)
    if type(name) ~= "string" or name == "" then
        return nil
    end
    local canonical = state.name_to_full[name]
    if canonical then
        return canonical:sub(#PACKAGE_PREFIX + 1)
    end
    if name:sub(1, 1) == "." then
        local trimmed = name:sub(2)
        canonical = state.name_to_full[trimmed]
        if canonical then
            return canonical:sub(#PACKAGE_PREFIX + 1)
        end
    end
    return nil
end

local function ensure_attached()
    if state.attached then
        return
    end
    if pb.type(READY_TYPE) ~= nil then
        Protocol.attach()
        return
    end
    error("game.protocol 尚未初始化，请先加载并 attach protobuf schema")
end

---在 `helper.protobuf.load` / `helper.protobuf.attach` 之后扫描 `.game.*` 消息并建立 FNV-1a ID 映射表。
---@return true
function Protocol.attach()
    assert(pb.type(READY_TYPE) ~= nil, "protobuf schema 未加载 " .. READY_TYPE)

    clear_table(state.name_to_id)
    clear_table(state.id_to_name)
    clear_table(state.name_to_full)
    clear_table(state.req_to_res)
    clear_table(state.requests)
    clear_table(state.responses)
    clear_table(state.pushes)
    state.attached = false

    for pb_name, _basename, kind in pb.types() do
        if kind == "message" then
            local short_name = pb_name:match(PB_GAME_MESSAGE_PATTERN)
            if short_name then
                local canonical = PACKAGE_PREFIX .. short_name
                local id = hash.fnv1a32(canonical)
                assert(id ~= 0, "协议消息哈希 ID 不能为 0: " .. canonical)
                local existing_name = state.id_to_name[id]
                assert(
                    existing_name == nil,
                    string.format("协议消息 ID 冲突 id=%d existing=%s current=%s", id, tostring(existing_name), short_name)
                )
                state.name_to_id[short_name] = id
                state.name_to_id[canonical] = id
                state.id_to_name[id] = short_name
                state.name_to_full[short_name] = canonical
                state.name_to_full[canonical] = canonical

                if short_name:match("Req$") then
                    state.requests[short_name] = true
                elseif short_name:match("Res$") then
                    state.responses[short_name] = true
                elseif short_name:match("Push$") then
                    state.pushes[short_name] = true
                end
            end
        end
    end

    for req_name in pairs(state.requests) do
        local res_name = req_name:sub(1, -4) .. "Res"
        assert(
            state.responses[res_name] == true,
            string.format("请求消息 %s 缺少对应的响应消息 %s", req_name, res_name)
        )
        state.req_to_res[req_name] = res_name
    end

    state.attached = true
    return true
end

---重置内部协议索引表（供单元测试清理状态）。
function Protocol.reset()
    clear_table(state.name_to_id)
    clear_table(state.id_to_name)
    clear_table(state.name_to_full)
    clear_table(state.req_to_res)
    clear_table(state.requests)
    clear_table(state.responses)
    clear_table(state.pushes)
    state.attached = false
end

---获取消息名（支持 `"EchoReq"` 或 `"game.EchoReq"`）对应的 32 位协议 ID。
---@param name string
---@return integer?
function Protocol.id_of(name)
    ensure_attached()
    local short = to_short_name(name)
    if not short then
        return nil
    end
    return state.name_to_id[short]
end

---获取协议 ID 对应的短消息名（如 `"EchoReq"`）。
---@param id integer
---@return string?
function Protocol.name_of(id)
    ensure_attached()
    if type(id) ~= "number" or math.type(id) ~= "integer" then
        return nil
    end
    return state.id_to_name[id]
end

---获取消息名对应的规范全名（如 `"game.EchoReq"`）。
---@param name string
---@return string?
function Protocol.full_name(name)
    ensure_attached()
    local short = to_short_name(name)
    if not short then
        return nil
    end
    return state.name_to_full[short]
end

---获取请求消息对应的响应短消息名（如 `"EchoReq"` -> `"EchoRes"`）。
---@param req_name string
---@return string?
function Protocol.response_of(req_name)
    ensure_attached()
    local short = to_short_name(req_name)
    if not short then
        return nil
    end
    return state.req_to_res[short]
end

---判断是否为可路由客户端请求消息（`*Req`）。
---@param name string?
---@return boolean
function Protocol.is_request(name)
    ensure_attached()
    local short = to_short_name(name)
    return short ~= nil and state.requests[short] == true
end

---判断是否为服务端推送消息（`*Push`）。
---@param name string?
---@return boolean
function Protocol.is_push(name)
    ensure_attached()
    local short = to_short_name(name)
    return short ~= nil and state.pushes[short] == true
end

---编码单条业务消息体。
---@param name string
---@param body table
---@return string
function Protocol.encode_payload(name, body)
    local canonical = Protocol.full_name(name)
    assert(canonical ~= nil, "未知的游戏协议消息: " .. tostring(name))
    assert(type(body) == "table", "协议消息体必须是 table")
    return protobuf.encode(canonical, body)
end

---解码单条业务消息体。
---@param name string
---@param bytes string
---@return table
function Protocol.decode_payload(name, bytes)
    local canonical = Protocol.full_name(name)
    assert(canonical ~= nil, "未知的游戏协议消息: " .. tostring(name))
    assert(type(bytes) == "string", "协议消息体必须是 string")
    local decoded = protobuf.decode(canonical, bytes)
    assert(type(decoded) == "table", "无效的协议消息体: " .. tostring(name))
    return decoded
end

---编码 16 字节大端固定二进制帧头（`>I4I4I4i4`）与尾部字节。
---`code == 0` 时尾部为裸业务 Protobuf 字节；`code ~= 0` 时尾部为裸 UTF-8 调试错误信息。
---@param opts game.FrameOptions
---@return string
function Protocol.encode_frame(opts)
    assert(type(opts) == "table", "帧选项必须是 table")
    local id = assert_uint32(opts.id or 0, "frame.id")
    local seq = assert_uint32(opts.seq or 0, "frame.seq")
    local sid = assert_uint32(opts.sid or 0, "frame.sid")
    local code = assert_int32(opts.code or 0, "frame.code")
    local payload = opts.payload or ""
    assert(type(payload) == "string", "frame.payload 必须是 string")
    local err_msg = opts.error or ""
    assert(type(err_msg) == "string", "frame.error 必须是 string")

    local tail = code == 0 and payload or err_msg
    return string.pack(HEADER_FORMAT, id, seq, sid, code) .. tail
end

---编码客户端请求帧。
---@param req_name string
---@param body table?
---@param seq integer?
---@return string
function Protocol.encode_request(req_name, body, seq)
    assert(Protocol.is_request(req_name), "无效的请求协议消息: " .. tostring(req_name))
    local id = assert(Protocol.id_of(req_name))
    local seq_num = assert_uint32(seq or 0, "seq")
    local payload = Protocol.encode_payload(req_name, body or {})
    return Protocol.encode_frame({
        id = id,
        seq = seq_num,
        sid = 0,
        code = 0,
        payload = payload,
        error = "",
    })
end

---编码服务端响应帧（`code = 0`，默认 `sid = 0`）。
---@param res_name string
---@param body table?
---@param seq integer?
---@param sid integer?
---@return string
function Protocol.encode_response(res_name, body, seq, sid)
    ensure_attached()
    local short = to_short_name(res_name)
    assert(short ~= nil and state.responses[short] == true, "无效的响应协议消息: " .. tostring(res_name))
    local id = assert(state.name_to_id[short])
    local seq_num = assert_uint32(seq or 0, "seq")
    local sid_num = assert_uint32(sid or 0, "sid")
    local payload = Protocol.encode_payload(short, body or {})
    return Protocol.encode_frame({
        id = id,
        seq = seq_num,
        sid = sid_num,
        code = 0,
        payload = payload,
        error = "",
    })
end

---编码服务端推送帧（`seq = 0`，`code = 0`，默认 `sid = 0`）。
---@param push_name string
---@param body table?
---@param sid integer?
---@return string
function Protocol.encode_push(push_name, body, sid)
    assert(Protocol.is_push(push_name), "无效的推送协议消息: " .. tostring(push_name))
    local id = assert(Protocol.id_of(push_name))
    local sid_num = assert_uint32(sid or 0, "sid")
    local payload = Protocol.encode_payload(push_name, body or {})
    return Protocol.encode_frame({
        id = id,
        seq = 0,
        sid = sid_num,
        code = 0,
        payload = payload,
        error = "",
    })
end

---编码错误响应帧（`payload = ""`，尾部为裸 UTF-8 错误文本）。
---@param code integer
---@param seq integer?
---@param sid integer?
---@param err_msg string?
---@param msg_name string?
---@return string
function Protocol.encode_error(code, seq, sid, err_msg, msg_name)
    ensure_attached()
    local code_num = assert_int32(code, "code")
    assert(code_num ~= 0, "错误帧 code 不能为 0")
    local seq_num = assert_uint32(seq or 0, "seq")
    local sid_num = assert_uint32(sid or 0, "sid")
    local id = 0
    if msg_name ~= nil then
        id = assert(Protocol.id_of(msg_name), "未知的游戏协议消息: " .. tostring(msg_name))
    end
    return Protocol.encode_frame({
        id = id,
        seq = seq_num,
        sid = sid_num,
        code = code_num,
        payload = "",
        error = err_msg or "",
    })
end

---安全解码 16 字节固定二进制帧头并按 `code` 切分尾部；面对非字符串或短帧返回 `nil, err` 而非抛错。
---@param bytes string
---@return game.Frame?
---@return string?
function Protocol.decode_frame(bytes)
    if type(bytes) ~= "string" then
        return nil, "invalid_frame_bytes"
    end
    if #bytes < HEADER_SIZE then
        return nil, "frame_too_short"
    end
    local id, seq, sid, code = string.unpack(HEADER_FORMAT, bytes)
    local tail = #bytes > HEADER_SIZE and bytes:sub(HEADER_SIZE + 1) or ""
    if code == 0 then
        return {
                id = id,
                seq = seq,
                sid = sid,
                code = 0,
                payload = tail,
                error = "",
            },
            nil
    end
    return {
            id = id,
            seq = seq,
            sid = sid,
            code = code,
            payload = "",
            error = tail,
        },
        nil
end

return Protocol
