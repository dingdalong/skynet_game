local class = require("class")
local crypto = require("helper.crypto")

local DEFAULT_WINDOW_SEC = 60
local DEFAULT_MAX_NONCES = 4096
local MAX_NONCE_BYTES = 128

---@class game.NonceEntry
---@field nonce string
---@field expire_at integer
---@field seq integer

---@class game.SignedRequestOptions
---@field secret string?
---@field window_sec integer?
---@field max_nonces integer?
---@field now_fn (fun(): integer)?

---@class game.SignedRequest
---@field new fun(self: game.SignedRequest, opts?: game.SignedRequestOptions): game.SignedRequest
---@field secret string?
---@field window_sec integer
---@field max_nonces integer
---@field now_fn (fun(): integer)?
---@field nonces table<string, integer>
---@field nonce_heap game.NonceEntry[]
---@field nonce_seq integer
---@field nonce_count integer
---@overload fun(opts?: game.SignedRequestOptions): game.SignedRequest
local SignedRequest = class()

---@param target any
---@param mt table
local function attach_metatable(target, mt)
    setmetatable(target, mt)
end

attach_metatable(SignedRequest, {
    __call = function(cls, opts)
        return cls:new(opts)
    end,
})

---@param a game.NonceEntry
---@param b game.NonceEntry
---@return boolean
local function entry_less(a, b)
    if a.expire_at ~= b.expire_at then
        return a.expire_at < b.expire_at
    end
    return a.seq < b.seq
end

---@param headers table<string, any>
---@param lower_name string
---@return string?
local function read_header(headers, lower_name)
    local direct = headers[lower_name]
    if direct ~= nil then
        return type(direct) == "string" and direct or nil
    end
    for key, value in pairs(headers) do
        if type(key) == "string" and key:lower() == lower_name then
            return type(value) == "string" and value or nil
        end
    end
    return nil
end

---构造规范待签名字符串：`METHOD\nRAW_PATH\nRAW_QUERY\nTS\nNONCE\nSHA256_HEX(BODY)`。
---@param method string
---@param raw_path string
---@param raw_query string?
---@param ts integer|string
---@param nonce string
---@param body string?
---@return string
function SignedRequest.canonical_string(method, raw_path, raw_query, ts, nonce, body)
    assert(type(method) == "string" and method ~= "", "method 必须是非空字符串")
    assert(type(raw_path) == "string" and raw_path ~= "", "raw_path 必须是非空字符串")
    assert(raw_query == nil or type(raw_query) == "string", "raw_query 必须是 string 或 nil")
    assert(type(nonce) == "string" and nonce ~= "", "nonce 必须是非空字符串")
    assert(body == nil or type(body) == "string", "body 必须是 string 或 nil")

    return string.upper(method)
        .. "\n"
        .. raw_path
        .. "\n"
        .. (raw_query or "")
        .. "\n"
        .. tostring(ts)
        .. "\n"
        .. nonce
        .. "\n"
        .. crypto.sha256_hex(body or "")
end

---生成管理请求签名头表（`x-timestamp`、`x-nonce`、`x-signature`）。
---@param method string
---@param raw_path string
---@param raw_query string?
---@param body string?
---@param secret string
---@param ts integer
---@param nonce string
---@return table<string, string>
function SignedRequest.sign(method, raw_path, raw_query, body, secret, ts, nonce)
    assert(type(secret) == "string" and secret ~= "", "secret 必须是非空字符串")
    assert(type(ts) == "number" and math.type(ts) == "integer", "ts 必须是整数")
    assert(type(nonce) == "string" and nonce ~= "" and #nonce <= MAX_NONCE_BYTES and not nonce:find("[\r\n]"),
        "nonce 格式无效")

    local ts_str = tostring(ts)
    local canonical = SignedRequest.canonical_string(method, raw_path, raw_query, ts_str, nonce, body)
    local sig = crypto.hmac_sha256_hex(secret, canonical)
    return {
        ["x-timestamp"] = ts_str,
        ["x-nonce"] = nonce,
        ["x-signature"] = sig,
    }
end

---@param opts game.SignedRequestOptions?
function SignedRequest:ctor(opts)
    assert(opts == nil or type(opts) == "table", "SignedRequest 选项必须是 table 或 nil")
    local secret = opts and opts.secret or nil
    local window_sec = opts and opts.window_sec or DEFAULT_WINDOW_SEC
    local max_nonces = opts and opts.max_nonces or DEFAULT_MAX_NONCES
    local now_fn = opts and opts.now_fn or nil

    assert(secret == nil or type(secret) == "string", "secret 必须是 string 或 nil")
    assert(
        type(window_sec) == "number" and math.type(window_sec) == "integer" and window_sec >= 1,
        "window_sec 必须是正整数"
    )
    assert(
        type(max_nonces) == "number" and math.type(max_nonces) == "integer" and max_nonces >= 1,
        "max_nonces 必须是正整数"
    )
    assert(now_fn == nil or type(now_fn) == "function", "now_fn 必须是函数或 nil")

    self.secret = secret
    self.window_sec = window_sec
    self.max_nonces = max_nonces
    self.now_fn = now_fn
    self.nonces = {}
    self.nonce_heap = {}
    self.nonce_seq = 0
    self.nonce_count = 0
end

---@return integer
function SignedRequest:_now()
    if self.now_fn then
        return self.now_fn()
    end
    return os.time()
end

---@param entry game.NonceEntry
function SignedRequest:_heap_push(entry)
    local heap = self.nonce_heap
    local idx = #heap + 1
    heap[idx] = entry
    while idx > 1 do
        local parent = idx // 2
        if entry_less(heap[idx], heap[parent]) then
            heap[idx], heap[parent] = heap[parent], heap[idx]
            idx = parent
        else
            break
        end
    end
end

---@return game.NonceEntry?
function SignedRequest:_heap_pop()
    local heap = self.nonce_heap
    local n = #heap
    if n == 0 then
        return nil
    end
    local top = heap[1]
    if n == 1 then
        heap[1] = nil
        return top
    end
    heap[1] = heap[n]
    heap[n] = nil
    n = n - 1
    local idx = 1
    while true do
        local left = idx * 2
        if left > n then
            break
        end
        local smallest = left
        local right = left + 1
        if right <= n and entry_less(heap[right], heap[left]) then
            smallest = right
        end
        if entry_less(heap[smallest], heap[idx]) then
            heap[idx], heap[smallest] = heap[smallest], heap[idx]
            idx = smallest
        else
            break
        end
    end
    return top
end

function SignedRequest:_compact_heap()
    local old = self.nonce_heap
    self.nonce_heap = {}
    for index = 1, #old do
        local entry = old[index]
        if self.nonces[entry.nonce] == entry.expire_at then
            self:_heap_push(entry)
        end
    end
end

---@param now integer
function SignedRequest:_evict_expired(now)
    local heap = self.nonce_heap
    while #heap > 0 do
        local top = heap[1]
        if self.nonces[top.nonce] ~= top.expire_at then
            -- 惰性丢弃已失效或被覆盖的堆条目
            self:_heap_pop()
        elseif top.expire_at < now then
            self:_heap_pop()
            self.nonces[top.nonce] = nil
            self.nonce_count = self.nonce_count - 1
        else
            break
        end
    end
end

function SignedRequest:_evict_oldest()
    local heap = self.nonce_heap
    while #heap > 0 and self.nonce_count >= self.max_nonces do
        local entry = assert(self:_heap_pop())
        if self.nonces[entry.nonce] == entry.expire_at then
            self.nonces[entry.nonce] = nil
            self.nonce_count = self.nonce_count - 1
        end
    end
end

---严格按顺序校验请求签名：密钥非空 -> 头字段与时间窗 -> HMAC 常数时间比较 -> Nonce 防重放与有界缓存。
---@param req { method: string, path?: string, raw_path?: string, raw_query?: string, headers: table<string, any>, body?: string }
---@return boolean ok
---@return string? err
function SignedRequest:verify(req)
    if type(self.secret) ~= "string" or self.secret == "" then
        return false, "missing_secret"
    end
    if type(req) ~= "table" or type(req.headers) ~= "table" then
        return false, "missing_headers"
    end

    local ts_str = read_header(req.headers, "x-timestamp")
    local nonce = read_header(req.headers, "x-nonce")
    local sig = read_header(req.headers, "x-signature")
    if not ts_str or ts_str == "" or not nonce or nonce == "" or not sig or sig == "" then
        return false, "missing_signature_headers"
    end
    if #nonce > MAX_NONCE_BYTES or nonce:find("[\r\n]") then
        return false, "invalid_nonce"
    end
    if not ts_str:match("^%d+$") then
        return false, "invalid_timestamp"
    end
    local ts = math.tointeger(ts_str)
    if not ts then
        return false, "invalid_timestamp"
    end

    local now = self:_now()
    if math.abs(now - ts) > self.window_sec then
        return false, "timestamp_out_of_window"
    end

    local method = req.method
    local raw_path = req.path or req.raw_path
    if type(method) ~= "string" or method == "" or type(raw_path) ~= "string" or raw_path == "" then
        return false, "invalid_request"
    end
    if #sig ~= 64 or not sig:match("^[0-9a-fA-F]+$") then
        return false, "invalid_signature"
    end

    local canonical = SignedRequest.canonical_string(method, raw_path, req.raw_query or "", ts_str, nonce, req.body or "")
    local expected = crypto.hmac_sha256_hex(self.secret, canonical)
    if not crypto.equals(string.lower(sig), expected) then
        return false, "invalid_signature"
    end

    -- 仅在验签通过后检查并写入 nonce 缓存，防止未鉴权请求污染缓存。
    self:_evict_expired(now)
    local existing_expire = self.nonces[nonce]
    if existing_expire ~= nil then
        if existing_expire >= now then
            return false, "replay_nonce"
        end
        self.nonces[nonce] = nil
        self.nonce_count = self.nonce_count - 1
    end

    if self.nonce_count >= self.max_nonces then
        self:_evict_oldest()
    end

    local expire_at = ts + self.window_sec
    self.nonce_seq = self.nonce_seq + 1
    self.nonces[nonce] = expire_at
    self:_heap_push({
        nonce = nonce,
        expire_at = expire_at,
        seq = self.nonce_seq,
    })
    self.nonce_count = self.nonce_count + 1
    if #self.nonce_heap > self.max_nonces * 2 then
        self:_compact_heap()
    end
    return true, nil
end

return SignedRequest
