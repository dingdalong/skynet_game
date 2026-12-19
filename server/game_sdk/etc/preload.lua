require("base.preload")

local service_path = type(SERVICE_PATH) == "string" and SERVICE_PATH or ""
local is_system_service = service_path:find("3rd/skynet/", 1, true) ~= nil
    or service_path:find("3rd/skynet-console/", 1, true) ~= nil

if not is_system_service and SERVICE_NAME ~= "alert" then
    require("game.alert").install()
end
