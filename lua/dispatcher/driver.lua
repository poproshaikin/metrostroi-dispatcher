--------------------------------------------------------------------------------
-- Dispatcher.Driver — a bot driver for a train the dispatcher knows.
--
-- Stage 1: the 81-717 family (controller KV-70, doors VUD1 / KDL / KDP).
-- The bot drives cab-forward from stop to stop:
--   * under ARS: keeps a few km/h under the code (80/70/60/40), stops under "0" / ОЧ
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
--------------------------------------------------------------------------------
Dispatcher = Dispatcher or {}
local Line = Dispatcher.Line
local S = Dispatcher.Schedule
local DR = Dispatcher.Driver or {}
Dispatcher.Driver = DR

DR.Bots = DR.Bots or {}   -- [head wagon] = bot (the wagon keeps it across consist id changes)

local TICK        = 0.2
local DECEL       = 0.75   -- m/s², the braking curve planned to the stop mark
local ARS_MARGIN  = 4      -- km/h under the ARS code
local NO_ARS_CAP  = 40     -- km/h when the cab receives no ARS at all
local STOP_OK     = 2.5    -- m: close enough to the mark to open the doors
local DWELL       = 25     -- s at a platform without a timetable
local CLOSE_AHEAD = 7      -- s before the departure the doors start closing
local KV_MIN_HOLD = 0.8    -- s between controller moves (except a sharp brake)

local function say(cid, text) Dispatcher.Comms.Say(cid, text) end

--------------------------------------------------------------------------------
-- Cab inputs (81-717)
--------------------------------------------------------------------------------
local function inp(head, sys, name, v)
    local s = head[sys]
    if istable(s) and s.TriggerInput then pcall(s.TriggerInput, s, name, v) end
end

local function press(head, button, hold)
    if not head.OnButtonPress then return end
    pcall(head.OnButtonPress, head, button)
    timer.Simple(hold or 0.4, function()
        if IsValid(head) and head.OnButtonRelease then pcall(head.OnButtonRelease, head, button) end
    end)
end

-- Can this train be driven by the bot (the 81-717 family's controls)?
function DR.Supported(head)
    return IsValid(head) and istable(head.KV) and istable(head.VUD1) and head.OnButtonPress ~= nil
end

-- Make the cab ready: controller key in, reverser forward, brake valve
-- connected and in the running position, ALS / ARS on, vigilance pedal held.
local function prepare(head)
    if head.OnButtonPress and (head.KVWrenchMode or 0) == 0 then pcall(head.OnButtonPress, head, "KVWrenchKV") end
    inp(head, "KV", "ControllerSet", 0)
    timer.Simple(0.3, function()
        if not IsValid(head) then return end
        inp(head, "KV", "ReverserSet", 1)
        inp(head, "DriverValveDisconnect", "Set", 1)
        inp(head, "DriverValveBLDisconnect", "Set", 1)
        inp(head, "DriverValveTLDisconnect", "Set", 1)
        inp(head, "Pneumatic", "BrakeSet", 2)
        inp(head, "ALS", "Set", 1)
        inp(head, "ARS", "Set", 1)
        inp(head, "PB", "Set", 1)
        inp(head, "VUD1", "Set", 1)
    end)
end

-- Controller position: -3 T2, -2 T1A, -1 T1, 0, 1 X1, 2 X2, 3 X3.
-- Re-sent every 2 s (an input can be dropped while the key / reverser settle).
local function setKV(bot, pos, urgent)
    local now = CurTime()
    if bot.kv == pos then
        if now - (bot.kvSent or 0) > 2 then inp(bot.head, "KV", "ControllerSet", pos); bot.kvSent = now end
        return
    end
    if not urgent and now - (bot.kvT or 0) < KV_MIN_HOLD then return end
    -- traction <-> brake: through 0 (the circuit has to come apart first)
    if bot.kv and pos ~= 0 and bot.kv ~= 0 and (pos > 0) ~= (bot.kv > 0) then pos = 0 end
    inp(bot.head, "KV", "ControllerSet", pos)
    bot.kv, bot.kvT, bot.kvSent = pos, now, now
end

--------------------------------------------------------------------------------
-- What the cab knows
--------------------------------------------------------------------------------
local CODES = { { "F1", 80 }, { "F2", 70 }, { "F3", 60 }, { "F4", 40 } }

-- ARS code in the cab: km/h, and "0" / "ОЧ" for a stop indication; nil when the
-- cab receives no ARS (switched off, not equipped)
function DR.ArsLimit(head)
    local coil = IsValid(head) and head.ALSCoil
    if not coil or (coil.Enabled or 0) <= 0 then return nil end
    if coil.NoFreq == 1 then return 0, "ОЧ" end
    local lim
    for _, c in ipairs(CODES) do
        if coil[c[1]] == 1 then lim = math.min(lim or 999, c[2]) end
    end
    if not lim then return 0, "0" end
    return lim
end

local function cabSign(head)
    if not IsValid(head.DriverSeat) then return 1 end
    return head:WorldToLocal(head.DriverSeat:GetPos()).x >= 0 and 1 or -1
end

-- Is the platform on the cab's left? (Metrostroi's own rule for its passengers,
-- relative to the wagon; turned round when the cab is at the wagon's -x end)
local function platformOnCabLeft(head, pl)
    local ent = pl and pl.ent
    if not IsValid(ent) or not isvector(ent.PlatformStart) or not isvector(ent.PlatformDir) then return end
    local ps, pd = ent.PlatformStart, ent.PlatformDir
    local maxb = head:LocalToWorld(Vector(head:OBBMaxs().x, 0, 0))
    local minb = head:LocalToWorld(Vector(head:OBBMins().x, 0, 0))
    local wagonLeft = (maxb - ps):Dot(pd) > (minb - ps):Dot(pd)
    if ent.InvertSides then wagonLeft = not wagonLeft end
    return wagonLeft == (cabSign(head) > 0)
end

--------------------------------------------------------------------------------
-- The plan: where to stop next, when to leave
--------------------------------------------------------------------------------
-- { platform, stop = true|false, limit } for the run ahead, and for a train
-- standing at a stop: { dwell = true, platform, dep (Line time) | nil = end of the trip }
local function plan(bot, c, st)
    local trip, a = S.CurrentTrip(c)
    local mem = Line.GetMemory(c)
    if trip and not a.finished then
        local cur = trip.stops[trip.cur or 1]
        local nxt = trip.stops[(trip.cur or 1) + 1]
        if cur and not cur.factDep and mem.arrived == cur.platform then
            return { dwell = true, platform = cur.platform, dep = cur.dep and (cur.dep + (cur.hold or 0)) or nil }
        end
        if cur and not cur.factDep and cur.dep then
            -- standing at the end of the last trip, the next one starts the other
            -- way (opposite platform, a dead end behind): that needs a cab change
            if mem.arrived and (cur.platform == Line.OppositePlatform(mem.arrived) or cur.reverse
                or (cur.platform.siding and cur.platform.reverseIn)) then
                return { dwell = true, platform = mem.arrived }
            end
            -- not standing at it (yet): drive there first
            return { platform = cur.platform, stop = true }
        end
        if nxt then return { platform = nxt.platform, stop = not nxt.skip, limit = nxt.restricted } end
        return { platform = cur and cur.platform, stop = true, last = true }
    end
    -- no timetable: every platform ahead
    if mem.arrived then
        bot.arrT = bot.arrFor == mem.arrived and bot.arrT or Line.Now()
        bot.arrFor = mem.arrived
        return { dwell = true, platform = mem.arrived, dep = bot.arrT + DWELL, free = true }
    end
    return { platform = st.stop, stop = st.stop ~= nil }
end

--------------------------------------------------------------------------------
-- Driving
--------------------------------------------------------------------------------
local function hold(bot) setKV(bot, -1) end   -- T1: with the train stopped the substitution valve holds it

local function doors(bot, st, p)
    local head = bot.head
    local open = st.doors.left or st.doors.right
    if bot.doorsFor ~= p.platform then
        bot.doorsFor, bot.doorsState = p.platform, nil
    end
    if p.platform.siding or p.platform.depot then return true end   -- nobody gets on or off there
    local now = Line.Now()
    local closeAt = p.dep and (p.dep - CLOSE_AHEAD) or math.huge
    if not bot.doorsState and now < closeAt then
        local left = platformOnCabLeft(head, p.platform)
        if left == nil then bot.doorsState = "skip" return true end
        inp(head, "VUD1", "Set", 0)
        timer.Simple(0.3, function() if IsValid(head) then press(head, left and "KDL" or "KDP", 0.5) end end)
        bot.doorsState, bot.doorsT = "opening", CurTime()
        return false
    end
    if bot.doorsState == "opening" and (open or CurTime() - bot.doorsT > 6) then bot.doorsState = "open" end
    if (bot.doorsState == "open" or bot.doorsState == "opening") and now >= closeAt then
        inp(head, "VUD1", "Set", 1)
        bot.doorsState, bot.doorsT = "closing", CurTime()
    end
    if bot.doorsState == "closing" then
        if not open then bot.doorsState = "closed" return true end
        if CurTime() - bot.doorsT > 15 and not bot.warnedDoors then
            bot.warnedDoors = true
            say(bot.cid, "Машинист: двери не закрываются, жду.")
        end
        return false
    end
    return bot.doorsState == "closed" or bot.doorsState == "skip"
end

local function run(bot, st, p)
    local v = st.speed
    local lim, why = DR.ArsLimit(bot.head)
    if lim == 0 then
        -- stop indication: brake to a stand and wait for a code
        if st.stopped then hold(bot) else setKV(bot, v > 20 and -3 or -2, true) end
        if st.stopped and not bot.waitSaid then
            bot.waitSaid = true
            say(bot.cid, Format("Машинист: стою под «%s», жду разрешающего показания.", why))
        end
        return
    end
    bot.waitSaid = nil
    local vmax = (lim or NO_ARS_CAP) - ARS_MARGIN
    if p.limit then vmax = math.min(vmax, p.limit - 3) end

    -- braking curve to the stop mark (only when the mark is on this track path)
    local d = p.stop and p.platform and st.stop == p.platform and st.distToStop or nil
    local vt, areq = vmax, 0
    if d then
        vt = math.min(vt, math.sqrt(2 * DECEL * math.max(d - 0.3, 0)) * 3.6)
        local ms = v / 3.6
        areq = ms * ms / (2 * math.max(d, 0.5))
    end

    if d and d < 0.4 then
        setKV(bot, -3, true)   -- at the mark (or past it): stop here
        bot.braking = nil
        return
    end
    if d and v < 1 and d >= STOP_OK then
        -- stopped short (the electric brake fades at low speed): creep up
        bot.braking = nil
        setKV(bot, 1)
        return
    end
    if d and (bot.braking or areq >= DECEL * 0.95) then
        bot.braking = true
        local level = areq < 0.3 and v > 8 and 0 or areq < 0.55 and -1 or areq < 0.9 and -2 or -3
        if d < 15 and v < 12 and level == 0 then level = -1 end   -- the last metres: keep braking
        if v < 5 and d < STOP_OK + 3 then level = -3 end
        setKV(bot, level, level <= -2)
        return
    end
    bot.braking = nil
    if v > vt + 8 then setKV(bot, -2, true)
    elseif v > vt + 3 then setKV(bot, -1)
    elseif v < vt - 5 then
        if bot.kv and bot.kv < 0 then setKV(bot, 0) return end
        setKV(bot, vt > 45 and 3 or 2)
    elseif v >= vt - 1.5 then setKV(bot, 0)
    elseif bot.kv and bot.kv < 0 then setKV(bot, 0) end
end

local function tick(bot)
    local head = bot.head
    local c
    for _, cc in ipairs(Line.GetConsists()) do
        for _, w in ipairs(cc.wagons) do if w == head then c = cc break end end
        if c then break end
    end
    if not c then return end
    bot.cid = c.id
    local st = Line.GetState(c)
    if not st or not st.onTrack then hold(bot) return end
    if st.head ~= head then return end   -- a player drives from another cab: hands off

    local p = plan(bot, c, st)
    if p.dwell then
        bot.braking = nil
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
        if not bot.leaving and ready and Line.Now() >= p.dep and DR.ArsLimit(head) ~= 0 then
            bot.leaving = CurTime()
        end
        if bot.leaving then
            -- start off (through 0 from the holding brake); the Line departure
            -- event ends the dwell once the head has left the platform
            setKV(bot, st.speed > 30 and 0 or 2)
            if DR.ArsLimit(head) == 0 then bot.leaving = nil end   -- the signal closed again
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
    DR.Bots[head] = bot
    head.DispatcherBot = true
    prepare(head)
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
