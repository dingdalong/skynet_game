local class = require("class")
local log = require("log")
local Metrics = require("helper.metrics")
local mail = require("game.mail")
local uuid = require("game.uuid")
local clock = require("game.clock")

---@class game_sdk.MailServiceDeps
---@field rpc table?
---@field bson table?
---@field db_addr network.RpcAddress?
---@field uuid_gen (fun(): string)?
---@field now_fn (fun(): integer)?

---@class game_sdk.MailService
---@field new fun(self: game_sdk.MailService): game_sdk.MailService
---@field sent_total integer
---@field claimed_total integer
---@field _deps game_sdk.MailServiceDeps
local MailService = class()

MailService.commands = {
    send = true,
    list = true,
    claim = true,
    mark_read = true,
}

function MailService:ctor()
    self.sent_total = 0
    self.claimed_total = 0
    self._deps = {}
end

---@param params { deps: game_sdk.MailServiceDeps? }?
function MailService:init(params)
    self._deps = type(params) == "table" and type(params.deps) == "table" and params.deps or {}
    clock.attach()
    if self._deps.uuid_gen == nil then
        local init_opts = {}
        if self._deps.db_addr ~= nil then
            init_opts.db_addr = self._deps.db_addr
        end
        if self._deps.rpc ~= nil then
            init_opts.rpc = self._deps.rpc
        end
        uuid.init(next(init_opts) ~= nil and init_opts or nil)
    end
    log.info("mail", "init", "个人邮件服务已就绪")
end

---@param opts table?
---@return game.MailOptions
function MailService:_build_opts(opts)
    local merged = {}
    if type(opts) == "table" then
        for k, v in pairs(opts) do
            merged[k] = v
        end
    end
    if merged.db_addr == nil and self._deps.db_addr ~= nil then
        merged.db_addr = self._deps.db_addr
    end
    if merged.rpc == nil and self._deps.rpc ~= nil then
        merged.rpc = self._deps.rpc
    end
    if merged.bson == nil and self._deps.bson ~= nil then
        merged.bson = self._deps.bson
    end
    if merged.uuid_gen == nil and self._deps.uuid_gen ~= nil then
        merged.uuid_gen = self._deps.uuid_gen
    end
    if merged.now == nil and type(self._deps.now_fn) == "function" then
        merged.now = self._deps.now_fn()
    end
    return merged
end

---@param _ base.CommandContext
---@param player_id string
---@param spec game.MailSpec
---@param opts game.MailOptions?
---@return table doc
---@return boolean created
function MailService:send(_, player_id, spec, opts)
    local doc, created = mail.send(player_id, spec, self:_build_opts(opts))
    if created then
        self.sent_total = self.sent_total + 1
    end
    return doc, created
end

---@param _ base.CommandContext
---@param player_id string
---@param opts game.MailOptions?
---@return table[]
function MailService:list(_, player_id, opts)
    return mail.list(player_id, self:_build_opts(opts))
end

---@param _ base.CommandContext
---@param player_id string
---@param mail_id string
---@param opts game.MailOptions?
---@return table? doc
---@return string? err
function MailService:claim(_, player_id, mail_id, opts)
    local doc, err = mail.claim(player_id, mail_id, self:_build_opts(opts))
    if doc ~= nil then
        self.claimed_total = self.claimed_total + 1
    end
    return doc, err
end

---@param _ base.CommandContext
---@param player_id string
---@param mail_id string
---@param opts game.MailOptions?
---@return boolean
function MailService:mark_read(_, player_id, mail_id, opts)
    return mail.mark_read(player_id, mail_id, self:_build_opts(opts))
end

---@return boolean
function MailService:close()
    clock.detach()
    return true
end

---@param service_label string
---@return helper.MetricFamily[]
function MailService:metrics(service_label)
    local reg = Metrics:new({ service = service_label })
    reg:define("mail_sent_total", "counter", "Total number of personal mails created")
    reg:define("mail_claimed_total", "counter", "Total number of personal mails claimed")
    reg:inc("mail_sent_total", nil, self.sent_total)
    reg:inc("mail_claimed_total", nil, self.claimed_total)
    return reg:export()
end

return MailService
