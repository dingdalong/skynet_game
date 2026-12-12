---玩家内局部事件统一常量表（跨模块解耦与条件进度引擎共用，避免魔法字符串拼错）。
---@class game.PlayerEvents
local Events = {
    NEW_DAY = "new_day",
    NEW_WEEK = "new_week",
    LOGIN = "login",
    LEVEL_UP = "level_up",
    ECONOMY_CHANGED = "economy_changed",
    ITEM_GAINED = "item_gained",
    ITEM_CONSUMED = "item_consumed",
    MAIL_CLAIMED = "mail_claimed",
    PLAYER_RENAMED = "player_renamed",
    RECHARGE_DELIVERED = "recharge_delivered",
}

return Events
