local class = require("class")
local clock = require("game.clock")

---@class game.CooldownOptions
---@field now_fn (fun(): integer)?

---@class game.Cooldown
---@field new fun(self: game.Cooldown, opts?: game.CooldownOptions): game.Cooldown
---@field expires table<string, integer>
---@field _now_fn (fun(): integer)?
local Cooldown = class()

---@param key any
local function assert_key(key)
    assert(type(key) == "string" and key ~= "", "cooldown key 必须是非空字符串")
    assert(not key:find("%z") and not key:find(".", 1, true) and key:sub(1, 1) ~= "$", "cooldown key 不满足 BSON 字段规范")
end

---@param self game.Cooldown
---@param now integer?
---@return integer
local function resolve_now(self, now)
    if now ~= nil then
        assert(type(now) == "number" and math.type(now) == "integer", "now 必须是整数")
        return now
    end
    if self._now_fn then
        return self._now_fn()
    end
    return clock.now()
end

---@param opts game.CooldownOptions?
function Cooldown:ctor(opts)
    assert(opts == nil or type(opts) == "table", "game.cooldown 选项必须是 table 或 nil")
    self.expires = {}
    self._now_fn = opts and opts.now_fn or nil
end

---返回剩余冷却秒数（已就绪返回 `0`）。
---@param key string
---@param now integer?
---@return integer
function Cooldown:remaining(key, now)
    assert_key(key)
    local expire_at = self.expires[key]
    if not expire_at then
        return 0
    end
    local ts = resolve_now(self, now)
    if ts >= expire_at then
        return 0
    end
    return expire_at - ts
end

---判断指定冷却是否已就绪（无需后台定时器）。
---@param key string
---@param now integer?
---@return boolean
function Cooldown:is_ready(key, now)
    return self:remaining(key, now) == 0
end

---写入冷却截止时间戳（`duration_sec == 0` 表示立即清除）。
---@param key string
---@param duration_sec integer
---@param now integer?
---@return integer expire_at
function Cooldown:trigger(key, duration_sec, now)
    assert_key(key)
    assert(
        type(duration_sec) == "number" and math.type(duration_sec) == "integer" and duration_sec >= 0,
        "duration_sec 必须是非负整数"
    )
    local ts = resolve_now(self, now)
    if duration_sec == 0 then
        self.expires[key] = nil
        return ts
    end
    local expire_at = ts + duration_sec
    self.expires[key] = expire_at
    return expire_at
end

---原子检查并进入冷却：若已就绪则写入新冷却并返回 `true, expire_at`；仍在冷却中返回 `false, remaining_sec`。
---@param key string
---@param duration_sec integer
---@param now integer?
---@return boolean ok
---@return integer expire_or_remaining
function Cooldown:try_trigger(key, duration_sec, now)
    local rem = self:remaining(key, now)
    if rem > 0 then
        return false, rem
    end
    return true, self:trigger(key, duration_sec, now)
end

---清除指定冷却记录。
---@param key string
function Cooldown:reset(key)
    assert_key(key)
    self.expires[key] = nil
end

---清理已过期条目，保持存档精简。
---@param now integer?
---@return integer removed
function Cooldown:prune(now)
    local ts = resolve_now(self, now)
    local removed = 0
    for key, expire_at in pairs(self.expires) do
        if ts >= expire_at then
            self.expires[key] = nil
            removed = removed + 1
        end
    end
    return removed
end

---导出纯 BSON 安全存档表。
---@return table<string, integer>
function Cooldown:dump()
    local out = {}
    for key, expire_at in pairs(self.expires) do
        out[key] = expire_at
    end
    return out
end

---从存档还原冷却表（容忍旧档为 `nil`）。
---@param data table?
function Cooldown:load(data)
    self.expires = {}
    if type(data) ~= "table" then
        return
    end
    for key, expire_at in pairs(data) do
        if type(key) == "string" and type(expire_at) == "number" and math.type(expire_at) == "integer" and expire_at > 0 then
            self.expires[key] = expire_at
        end
    end
end

return Cooldown
