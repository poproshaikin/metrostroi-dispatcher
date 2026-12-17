--------------------------------------------------------------------------------
-- Dispatcher.Driver — a bot driver for a train the dispatcher knows.
--
-- Stage 1: the 81-717 family (controller KV-70, doors VUD1 / KDL / KDP).
-- The bot drives cab-forward from stop to stop:
--   * under ARS: keeps a few km/h under the code (80/70/60/40), stops under "0", ≤20 under ОЧ
--   * stops at the stop mark of the next planned platform (timetable) or of every
--     platform (no timetable), on a braking curve corrected all the way in
--   * opens the doors on the platform side, closes them, leaves on time
--   * at the end of its trip (cab change needed) it stops and hands the train back
--
-- To the dispatcher a bot is the train's driver: Line puts it in GetState
-- (st.bot), so arrive / depart events, the timetable, the automatic routes and
-- the violation watch work for it as for a player. Messages to a bot's train go
-- only to the players riding in it.
--
-- It presses the same inputs a player does (system TriggerInput): with Turbostroi
-- they are forwarded to the simulation thread; it reads only what Metrostroi
-- sends back (system outputs, the ALS coil, the wagon's speed and doors).
--
-- Chat: !бот (take over the train you drive), !бот_стоп (give it back), !боты
--
-- Files: driver/controls.lua (the cab: inputs, brakes, ARS code), plan.lua
-- (where to stop, when to leave), guards.lua (holding, ARS, overload relay),
-- doors.lua, run.lua (driving and braking to the mark), stoplog.lua (a line
-- per stop), turnback.lua (cab change); here: the tick, start / stop, commands.
--------------------------------------------------------------------------------
Dispatcher = Dispatcher or {}
local Line = Dispatcher.Line
local S = Dispatcher.Schedule
local DR = Dispatcher.Driver or {}
Dispatcher.Driver = DR

DR.Bots = DR.Bots or {}   -- [head wagon] = bot (the wagon keeps it across consist id changes)

-- The driver's internals shared between its files. Functions are called
-- through P at call time, so a file reloaded on its own is seen at once.
DR._ = DR._ or {}
local P = DR._
P.TICK = 0.2            -- s between the bot's ticks
P.DWELL = 25            -- s at a platform without a timetable
P.TURNOUT_SPEED = 20    -- km/h into / out of a dead end and over diverging switches
P.PN_TARGET = { 4.5, 4.1, 3.7 }   -- brake line, the driver's valve levels 1..3 (334 crane)

include("dispatcher/driver/controls.lua")
include("dispatcher/driver/plan.lua")
include("dispatcher/driver/guards.lua")
include("dispatcher/driver/doors.lua")
include("dispatcher/driver/run.lua")
include("dispatcher/driver/stoplog.lua")
include("dispatcher/driver/turnback.lua")

-- (from the other files of the driver)
local DWELL = P.DWELL
local TICK = P.TICK
local TURNOUT_SPEED = P.TURNOUT_SPEED
local cvLog = P.cvLog
local function arsGuard(...) return P.arsGuard(...) end
local function doors(...) return P.doors(...) end
local function hold(...) return P.hold(...) end
local function inp(...) return P.inp(...) end
local function otherCab(...) return P.otherCab(...) end
local function plan(...) return P.plan(...) end
local function platformOnCabLeft(...) return P.platformOnCabLeft(...) end
local function pneu(...) return P.pneu(...) end
local function prepare(...) return P.prepare(...) end
local function redSignalAhead(...) return P.redSignalAhead(...) end
local function rnd(...) return P.rnd(...) end
local function rpGuard(...) return P.rpGuard(...) end
local function run(...) return P.run(...) end
local function say(...) return P.say(...) end
local function setKV(...) return P.setKV(...) end
local function stateLine(...) return P.stateLine(...) end
local function stopRec(...) return P.stopRec(...) end
local function tailOff(...) return P.tailOff(...) end
local function turnoutNear(...) return P.turnoutNear(...) end

local LIGHTS_OFF_AFTER = 12 -- s after the doors opened there: saloon lights off
local CREEP_MIN = 5          -- m short of the mark at a stand: draw up only from this far
local cvPB = CreateConVar("dispatcher_bot_pb", "1", FCVAR_ARCHIVE, "Driver bot: use the vigilance pedal under 0 / ОЧ (1) or never (0)")

local function tick(bot)
    local head = bot.head
    local c
    for _, cc in ipairs(Line.GetConsists()) do
        for _, w in ipairs(cc.wagons) do if w == head then c = cc break end end
        if c then break end
    end
    if not c then return end
    bot.cid = c.id
    bot.trainLen = S.TrainLength(c)
    -- a dispatcher's order: read it, then confirm (!понял) after a few seconds,
    -- as a driver does; the timetable already carries what it changes
    local O = Dispatcher.Orders
    local order = O and O.Active and O.Active[c.id]
    if order and not order.acked and order.state == "issued" then
        if bot.ackFor ~= order.id then bot.ackFor, bot.ackAt = order.id, CurTime() + rnd(3, 7) end
        if CurTime() >= bot.ackAt and O.Ack(c) then
            say(bot.cid, Format("Машинист: понял, приказ №%d.", order.id))
            DR.Log(bot, "order acknowledged: " .. tostring(order.kind) .. " #" .. tostring(order.id))
        end
    end
    -- a player sat down at the controls of the bot's cab (not the one who
    -- started it and stayed there): the train is theirs
    local seat = IsValid(head.DriverSeat) and head.DriverSeat:GetDriver()
    seat = IsValid(seat) and seat:IsPlayer() and seat or false
    -- (never the player who started it: sitting down again to watch is fine)
    if bot.seatWas ~= nil and seat and seat ~= bot.seatWas and seat ~= bot.owner and not bot.turn then
        say(c.id, "Машинист: в кабину сел машинист — передаю управление.")
        DR.Log(bot, "a player took the cab: handed over")
        DR.Stop(head, true)
        return
    end
    bot.seatWas = seat
    local st = Line.GetState(c)
    if CurTime() < (bot.startAt or 0) then return end   -- the cab is being prepared
    if not st or not st.onTrack then hold(bot) return end
    if st.head ~= head then return end   -- a player drives from another cab: hands off
    if bot.turn then DR.TurnBack(bot, c, st, bot.p or {}) return end   -- changing cabs

    -- vigilance pedal: only for running under "0" / ОЧ. Held at speed it latches
    -- ARS relay БР1 (pedal mode) and ARS cuts the traction at 40 km/h — that was
    -- the ЛКВД at 40–41.5 on every run. dispatcher_bot_pb 0: never.
    local plim = DR.ArsLimit(head)
    -- (and for a few seconds after ARS has been switched on, whatever the code)
    -- no code at all (lim nil, gaps at some platforms) is ОЧ for ARS: it brakes
    -- unless the pedal is held — at low speed only (held at 40+ it cuts traction)
    local pb = ((cvPB:GetBool() and ((plim ~= nil and plim <= 20) or (plim == nil and st.speed < 30)))
        or CurTime() < (bot.pbUntil or 0)) and 1 or 0
    if bot.pbSent ~= pb or CurTime() - (bot.pbT or 0) > 2 then inp(head, "PB", "Set", pb); bot.pbSent, bot.pbT = pb, CurTime() end

    local p = plan(bot, c, st)
    bot.st, bot.p = st, p
    stopRec(bot, st, p)
    if rpGuard(bot, st) then return end
    if arsGuard(bot, st) then bot.creepT = nil return end   -- (a recovery is no "does not move")
    -- stopped short of the mark, the doors not opened yet: draw up first
    -- (the dispatcher counts the arrival within its tolerance already)
    -- (a few metres short is fine; and if the train does not get going on X1
    -- within a few seconds, open the doors where it stands)
    if p.dwell and not bot.doorsState and not bot.leaving and st.stop == p.platform
        and st.distToStop and st.distToStop >= CREEP_MIN and st.distToStop < 60
        and bot.creepGaveUp ~= p.platform then
        if st.stopped then
            bot.creepT = bot.creepT or CurTime()
            if CurTime() - bot.creepT > 6 then
                bot.creepGaveUp, bot.creepT = p.platform, nil
                setKV(bot, 0, true)
                DR.Log(bot, Format("draw-up: the train does not move, doors here (%.1f m short)", st.distToStop))
                return
            end
        else
            bot.creepT = nil
        end
        run(bot, st, { platform = p.platform, stop = true, creep = true })
        return
    end
    bot.creepT = nil
    if p.dwell and not st.stopped and not bot.leaving then
        -- "arrived" (within the dispatcher's tolerance) but still rolling: stop
        if st.speed > 10 then setKV(bot, -3, true) else setKV(bot, 0, true); pneu(bot, 3) end
        return
    end
    if p.dwell then
        bot.braking, bot.lowStop, bot.elLevel = nil, nil, nil
        if p.shiftOver and not bot.turn then
            say(bot.cid, "Машинист: смена окончена, поезд заторможен. Передаю управление (!бот, чтобы вести дальше).")
            DR.Log(bot, "shift over: handed over")
            DR.Stop(head, true)
            return
        end
        if (not p.dep or p.reverse) and DR.TurnBack(bot, c, st, p) then return end
        if not bot.leaving then hold(bot) end
        if not p.dep then
            if not bot.endSaid then
                bot.endSaid = true
                say(bot.cid, Format("Машинист: прибыл на %s, рейс окончен. Нужна смена кабины — передаю управление (!бот, чтобы вести дальше).",
                    p.platform and p.platform.title or "конечную"))
                DR.Stop(head, true)
            end
            return
        end
        local ready = doors(bot, st, p)
        if p.turnAhead and bot.doorsState == "open" and not bot.lightsOff
            and CurTime() - (bot.doorsT or CurTime()) > LIGHTS_OFF_AFTER then
            bot.lightsOff = true
            inp(head, "L_1", "Set", 0)
            say(bot.cid, "Машинист: выключил освещение салона (поезд идёт в тупик).")
            DR.Log(bot, "saloon lights off before the dead end")
        end
        -- a moment between "all set" and the handle (doors shut, signal open)
        local go = ready and Line.Now() >= p.dep and DR.ArsLimit(head) ~= 0
        if not go then bot.goT = nil elseif not bot.goT then bot.goT = CurTime() + rnd(0.8, 2.0) end
        if not bot.leaving and go and CurTime() >= bot.goT
            and not redSignalAhead(st, 150) then
            bot.leaving = CurTime()
        end
        if bot.leaving and p.platform and (p.platform.siding or p.platform.depot) and not bot.exitRun then
            bot.exitRun = 0   -- out over the switches slowly too (whatever the lights)
            if bot.lightsOff then
                bot.lightsOff = nil
                inp(head, "L_1", "Set", 1)
                DR.Log(bot, "saloon lights on, leaving the dead end")
            end
        end
        if bot.leaving then
            -- start off (through 0 from the holding brake); the Line departure
            -- event ends the dwell once the head has left the platform
            -- (still "standing" for the timetable until the head leaves the
            -- platform: the dead-end / turnout limit counts here too)
            local cap = (bot.exitRun or turnoutNear(st, 60, (bot.trainLen or 120) + 10)) and TURNOUT_SPEED - 2 or nil
            local v = st.speed
            setKV(bot, (v > 30 or (cap and v >= cap)) and 0 or (cap and v > cap - 6) and 1 or 2)
            if DR.ArsLimit(head) == 0 or redSignalAhead(st, 150) then bot.leaving = nil end   -- closed again
        end
        return
    end
    bot.leaving, bot.arrFor = nil, nil
    bot.endSaid = nil
    run(bot, st, p)
end

--------------------------------------------------------------------------------
-- Start / stop
--------------------------------------------------------------------------------
function DR.Start(head)
    if not DR.Supported(head) then return false, "этот поезд бот пока водить не умеет (нужна серия 81-717/714)" end
    local bot = DR.Bots[head] or {}
    bot.head, bot.kv, bot.kvT, bot.kvSent = head, nil, 0, 0
    bot.braking, bot.leaving, bot.doorsFor, bot.doorsState = nil, nil, nil, nil
    bot.emerg, bot.kvtOn, bot.lkvd = nil, false, false
    bot.seatWas = nil
    bot.startedAt, bot.startArrived = nil, nil
    bot.tmCharged, bot.chargeSaid, bot.vbdTried, bot.charge = nil, nil, nil, nil
    bot.turn, bot.turnedAt = nil, nil
    DR.Bots[head] = bot
    head.DispatcherBot = true
    bot.startAt = CurTime() + prepare(head) + rnd(0.5, 1.2)   -- drives once the cab is ready
    bot.pbUntil = bot.startAt + 3   -- prepare() pressed the pedal with ARS on: keep it
    -- The tail cab as left by the spawner ("запущен полностью") has the saloon
    -- lights, БПСН and МК on too: they feed the same train wires (27, 69, 22),
    -- so switching them off from the head did nothing. Shut them there.
    for _, cc in ipairs(Line.GetConsists()) do
        for _, w in ipairs(cc.wagons) do
            if w == head then
                local tail = otherCab(cc, head)
                if tail then tailOff(tail) end
                break
            end
        end
    end
    return true
end

-- quiet: no message (it said why itself)
function DR.Stop(head, quiet)
    local bot = DR.Bots[head]
    if not bot then return false end
    DR.Bots[head] = nil
    if IsValid(head) then
        head.DispatcherBot = nil
        inp(head, "KV", "ControllerSet", -3)   -- left braked: the next driver releases
    end
    return true
end

function DR.BotOf(consist)
    for _, w in ipairs(consist and consist.wagons or {}) do
        if DR.Bots[w] then return DR.Bots[w], w end
    end
end

timer.Create("Dispatcher_Driver", TICK, 0, function()
    for head, bot in pairs(DR.Bots) do
        if not IsValid(head) then DR.Bots[head] = nil continue end
        local ok, err = pcall(tick, bot)
        if ok and cvLog:GetBool() and CurTime() - (bot.logT or 0) >= 1 then
            bot.logT = CurTime()
            local line = stateLine(bot)
            if line then DR.Log(bot, line) end
        end
        if not ok then
            ErrorNoHalt("[Dispatcher] driver: " .. tostring(err) .. "\n")
            DR.Stop(head)
        end
    end
end)

-- A wagon removed: forget its bot
hook.Add("EntityRemoved", "Dispatcher_Driver", function(e)
    if DR.Bots[e] then DR.Bots[e] = nil end
end)

--------------------------------------------------------------------------------
-- Commands
--------------------------------------------------------------------------------
local function chat(ply, text) Dispatcher.Chat(ply, "[ДЦХ] " .. text) end

concommand.Add("dispatcher_bot", function(ply)
    if not IsValid(ply) then return end
    local c = Line.GetPlayerConsist(ply)
    local st = c and Line.GetState(c)
    if not st or st.driver ~= ply then chat(ply, "Сядьте на место машиниста поезда, который должен вести бот.") return end
    local ok, err = DR.Start(st.head)
    if not ok then chat(ply, "Бот не может принять поезд: " .. err .. ".") return end
    if DR.Bots[st.head] then DR.Bots[st.head].owner = ply end
    local trip = S.CurrentTrip(c)
    chat(ply, "Машинист-бот принял поезд" .. (trip and " и ведёт его по графику." or " (графика нет: остановки на каждой станции по " .. DWELL .. " с).")
        .. " Можно выйти из кабины. !бот_стоп — забрать управление.")
end)

concommand.Add("dispatcher_bot_stop", function(ply)
    if not IsValid(ply) then return end
    local c = Line.GetPlayerConsist(ply)
    local bot, head = DR.BotOf(c)
    if not bot then chat(ply, "В этом поезде нет бота.") return end
    DR.Stop(head)
    chat(ply, "Бот снят, поезд заторможен (КВ в Т2). Управление ваше.")
end)

concommand.Add("dispatcher_bots", function(ply)
    local n = 0
    for head, bot in pairs(DR.Bots) do
        if not IsValid(head) then continue end
        n = n + 1
        local c = Line.GetConsist(bot.cid or -1)
        local st = c and Line.GetState(c)
        local lim, why = DR.ArsLimit(head)
        Dispatcher.Chat(ply, Format("[ДЦХ] Бот #%d: %s, %.0f км/ч, АРС %s, КВ %s, у %s, до знака %s", n, head:GetClass(),
            st and st.speed or 0, why or (lim and tostring(lim) or "нет"), tostring(bot.kv),
            st and st.stop and st.stop.title or "?", st and st.distToStop and Format("%.1f м", st.distToStop) or "?"))
    end
    if n == 0 then Dispatcher.Chat(ply, "[ДЦХ] Ботов нет.") end
end)

-- On (re)load: where each bot thinks the platform is (log only)
timer.Simple(2, function()
    for head, bot in pairs(DR.Bots) do
        if IsValid(head) and bot.st and bot.st.stop then
            local left, which = platformOnCabLeft(head, bot.st.stop)
            DR.Log(bot, Format("platform side check at %s: %s (platform %s; dispatcher's entity #%s)", tostring(bot.st.stop.title),
                left == nil and "?" or left and "LEFT" or "RIGHT", tostring(which),
                IsValid(bot.st.stop.ent) and bot.st.stop.ent:EntIndex() or "-"))
        end
    end
end)
