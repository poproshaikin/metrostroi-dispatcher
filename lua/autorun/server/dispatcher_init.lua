--------------------------------------------------------------------------------
-- Metrostroi Dispatcher — entry point (server only)
--------------------------------------------------------------------------------
Dispatcher = Dispatcher or {}

AddCSLuaFile("autorun/client/dispatcher_cl.lua")   -- marks drawn on the client
AddCSLuaFile("autorun/client/dispatcher_hud_cl.lua")   -- the driver's panel

-- Chat line to a player. A chat message is limited to 255 bytes (and a
-- Cyrillic letter takes 2), longer ones are silently dropped by the engine:
-- split at spaces into parts of at most MAX bytes.
local MAX = 190
-- kind: nil = chat, or HUD_PRINTCONSOLE / HUD_PRINTCENTER; multi-line text is sent line by line
function Dispatcher.Chat(ply, text, kind)
    if not IsValid(ply) then print(text) return end
    text = tostring(text)
    if text:find("\n", 1, true) then
        for _, line in ipairs(string.Explode("\n", text)) do Dispatcher.Chat(ply, line, kind) end
        return
    end
    if text == "" then return end
    local first = true
    while #text > 0 do
        local part = text
        if #part > MAX then
            local cut = MAX
            -- back off to a space, else at least to a UTF-8 character start
            local sp = part:sub(1, MAX):match(".*() ")
            if sp and sp > MAX / 2 then cut = sp - 1
            else
                while cut > 1 and part:byte(cut + 1) and part:byte(cut + 1) >= 128 and part:byte(cut + 1) < 192 do cut = cut - 1 end
            end
            part = text:sub(1, cut)
        end
        part = first and part or ("  " .. part)
        if kind then ply:PrintMessage(kind, part) else ply:ChatPrint(part) end
        text = string.TrimLeft(text:sub(#part + 1))
        first = false
    end
end

local function load()
    if not Metrostroi then
        MsgC(Color(255, 120, 80), "[Dispatcher] Metrostroi not found, disabled\n")
        return
    end

    -- Optional per-map config: lua/dispatcher/maps/<mapname>.lua returns a table
    local mapFile = "dispatcher/maps/" .. game.GetMap():lower() .. ".lua"
    Dispatcher.MapConfig = file.Exists(mapFile, "LUA") and include(mapFile) or {}

    -- Everything the modules register (hooks / timers named "Dispatcher*",
    -- console commands "dispatcher_*") runs only while the dispatcher is on
    -- (dispatcher_enabled). Not gated: the switch itself, the chat (it answers
    -- "the dispatcher is off"), the map automation switch (it gives the map its
    -- automatic turnover back when the dispatcher is off).
    local UNGATED = { Dispatcher_ChatCommands = true, Dispatcher_StationAuto = true, Dispatcher_Load = true,
                      dispatcher_toggle = true, dispatcher_reload = true }
    local hookAdd, timerCreate, ccAdd = hook.Add, timer.Create, concommand.Add
    local function gated(name, f)
        if UNGATED[name] or not isfunction(f) then return f end
        return function(...) if Dispatcher.IsOn() then return f(...) end end
    end
    hook.Add = function(ev, name, f, ...)
        if isstring(name) and name:find("^Dispatcher") then f = gated(name, f) end
        return hookAdd(ev, name, f, ...)
    end
    timer.Create = function(name, delay, reps, f)
        if isstring(name) and name:find("^Dispatcher") then f = gated(name, f) end
        return timerCreate(name, delay, reps, f)
    end
    concommand.Add = function(name, f, ...)
        if isstring(name) and name:find("^dispatcher_") and not UNGATED[name] and isfunction(f) then
            local inner = f
            f = function(ply, ...)
                if Dispatcher.IsOn() then return inner(ply, ...) end
                local msg = "[ДЦХ] Диспетчер выключен (!диспетчер вкл — включить, суперадмин)."
                if IsValid(ply) then ply:ChatPrint(msg) else print(msg) end
            end
        end
        return ccAdd(name, f, ...)
    end
    local ok, err = pcall(function()
        include("dispatcher/line.lua")
        include("dispatcher/schedule.lua")
        include("dispatcher/comms.lua")
        include("dispatcher/orders.lua")
        include("dispatcher/depot.lua")
        include("dispatcher/graph.lua")
        include("dispatcher/routes.lua")
        include("dispatcher/invite.lua")
        include("dispatcher/rescue.lua")
        include("dispatcher/persist.lua")
        include("dispatcher/spawn.lua")
        include("dispatcher/hud.lua")
        include("dispatcher/driver.lua")
        include("dispatcher/debug.lua")
    end)
    hook.Add, timer.Create, concommand.Add = hookAdd, timerCreate, ccAdd
    if not ok then ErrorNoHalt("[Dispatcher] load failed: " .. tostring(err) .. "\n") return end

    MsgC(Color(120, 200, 255), "[Dispatcher] ", Dispatcher.VERSION, " loaded (", Dispatcher.IsOn() and "on" or "OFF",
        "), map config: ", file.Exists(mapFile, "LUA") and mapFile or "none", "\n")
end

--------------------------------------------------------------------------------
-- On / off: dispatcher_enabled, or !диспетчер [вкл|выкл] (superadmin)
--------------------------------------------------------------------------------
Dispatcher.VERSION = "0.10.3-beta"

-- "What's new": told once per version to every player (the client remembers the
-- last version it was shown). Rewrite the lines for EVERY release: tools/publish.sh
-- refuses to upload while they are the same as in the previous upload.
Dispatcher.NEWS = {
    "Машинист-бот (!бот в кабине 81-717) теперь встаёт точно у знака: на малой скорости тормозит как машинист — Т1 и краном, УППС больше не даёт ОЧ у платформы.",
    "Ещё: сам возвращает сработавшее РП, при опоздании всё равно открывает двери, перед тупиком гасит свет в салоне. Все команды: !помощь",
}
util.AddNetworkString("Dispatcher_News")
hook.Add("PlayerInitialSpawn", "Dispatcher_News", function(ply)
    timer.Simple(20, function()
        if not IsValid(ply) or not Dispatcher.IsOn() or not Dispatcher.NEWS then return end
        net.Start("Dispatcher_News")
        net.WriteString(Dispatcher.VERSION)
        net.WriteUInt(#Dispatcher.NEWS, 8)
        for _, line in ipairs(Dispatcher.NEWS) do net.WriteString(line) end
        net.Send(ply)
    end)
end)
local cvEnabled = CreateConVar("dispatcher_enabled", "1", FCVAR_ARCHIVE, "Dispatcher on (1) / off (0)")
function Dispatcher.IsOn() return cvEnabled:GetBool() end

-- Turning off: nothing of it stays in the way — timetables, orders, scenarios,
-- switch holds and invitations are dropped, the map gets its own automation back.
local function wentOff()
    if Dispatcher.Schedule then Dispatcher.Schedule.Assignments = {} end
    if Dispatcher.Orders then Dispatcher.Orders.Active = {} end
    if Dispatcher.Rescue then Dispatcher.Rescue.Missions = {} end
    if Dispatcher.Routes then
        Dispatcher.Routes.Reserved, Dispatcher.Routes.Done, Dispatcher.Routes.Chains = {}, {}, {}
    end
    if Dispatcher.Invite then Dispatcher.Invite.Active, Dispatcher.Invite.Permits = {}, {} end
    if Dispatcher.Driver then
        for head in pairs(Dispatcher.Driver.Bots) do Dispatcher.Driver.Stop(head, true) end   -- left braked
    end
end

cvars.AddChangeCallback("dispatcher_enabled", function(_, _, new)
    local on = tobool(new)
    if not on then wentOff() end
    if Dispatcher.Routes and Dispatcher.Routes.ApplyStationAuto then Dispatcher.Routes.ApplyStationAuto() end
    for _, p in ipairs(player.GetHumans()) do
        p:ChatPrint(on and "[ДЦХ] Диспетчер включён." or "[ДЦХ] Диспетчер выключен: наряды и маршруты сняты, автоматика станций — у карты.")
    end
end, "Dispatcher_Enabled")

concommand.Add("dispatcher_toggle", function(ply, _, args)
    if IsValid(ply) and not (game.SinglePlayer() or ply:IsSuperAdmin()) then
        ply:ChatPrint("[ДЦХ] Включать и выключать диспетчер может только суперадмин.") return
    end
    local a = string.lower(args[1] or "")
    local on
    if a == "вкл" or a == "on" or a == "1" then on = true
    elseif a == "выкл" or a == "off" or a == "0" then on = false
    else on = not Dispatcher.IsOn() end
    RunConsoleCommand("dispatcher_enabled", on and "1" or "0")
end)

-- Re-include every module without a map change (GMod's auto-refresh does not
-- always pick up changed included files). Timetables and markup are kept.
concommand.Add("dispatcher_reload", function(ply)
    if IsValid(ply) and not (game.SinglePlayer() or ply:IsSuperAdmin()) then return end
    -- re-run this file itself: picks up new modules in the list without a map change
    -- (Dispatcher.Loaded is set, so the file's last lines call load())
    include("autorun/server/dispatcher_init.lua")
    if IsValid(ply) then ply:ChatPrint("[Dispatcher] Модули перезагружены.") end
end)

-- Metrostroi loads its own files from autorun too; wait until everything is in.
if Dispatcher.Loaded then load() else
    hook.Add("Initialize", "Dispatcher_Load", function() Dispatcher.Loaded = true; load() end)
end
