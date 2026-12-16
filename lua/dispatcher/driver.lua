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
--------------------------------------------------------------------------------
Dispatcher = Dispatcher or {}
local Line = Dispatcher.Line
local S = Dispatcher.Schedule
local DR = Dispatcher.Driver or {}
Dispatcher.Driver = DR

DR.Bots = DR.Bots or {}   -- [head wagon] = bot (the wagon keeps it across consist id changes)

local TICK        = 0.2
local DECEL       = 0.55   -- m/s², the braking curve planned to the stop mark
local ARS_MARGIN  = 4      -- km/h under the ARS code
local NO_ARS_CAP  = 40     -- km/h when the cab receives no ARS at all
local OCH_SPEED   = 18     -- km/h under ОЧ after the stand ARS wants (it allows 20 with the pedal)
local STOP_OK     = 2.5    -- m: close enough to the mark to open the doors
local DWELL       = 25     -- s at a platform without a timetable
local DWELL_TURN  = 50     -- s at the last platform before a turnback dead end
local LIGHTS_OFF_AFTER = 12 -- s after the doors opened there: saloon lights off
local CREEP_MIN = 5          -- m short of the mark at a stand: draw up only from this far
local CREEP_FAR = 25         -- m: farther than this, draw up through ARS's 4.5-6 km/h dead band on X2
local CREEP_MAX = 3.0        -- km/h: closer, crawl under the dead band
local MIN_OPEN = 12          -- s the doors stay open at least, even when running late
local MIN_OPEN_TURN = 35     -- ...and before a dead end (everybody gets off; the saloon lights go off at 12 s)
local CLOSE_AHEAD = 3      -- s before the departure the doors start closing (they take ~3 s)
local BRAKE_LAG   = 2.5    -- s for the brake to come in after the handle moves
local TURNOUT_SPEED = 20   -- km/h into / out of a dead end and over diverging switches
local KV_MIN_HOLD = 0.8    -- s between controller moves (except a sharp brake)
-- The electric brake takes 2-3 s to assemble and then bites much harder than
-- the curve plans for (in game, 81-717 x5: T1 ~0.3 m/s², T1A 1.3 once КТ lit,
-- T2 1.0-1.2). One more position only after it has had time to take effect.
local EL_STEP_WAIT = 3.0   -- s before the next harder position (КТ not lit yet)
local EL_STEP_KT   = 1.5   -- s ... with КТ lit (the brake is in and still too weak)
local EL_EASE_WAIT = 0.6   -- s before a lighter position when it brakes too hard
-- under the curve by this much with the mark still far: let the brake go
local UNDER_CURVE  = 0.7
-- stopping on the driver's valve (T1 + the valve) only from this close: the
-- distance it needs at ~0.3 m/s² plus a margin (from 15 km/h: 37 m)
local PN_DECEL = 0.4     -- m/s², the valve stop planned from PN_SPEED
local function lowStopDist(ms) return ms * ms / (2 * PN_DECEL) + 8 end

local function say(cid, text) Dispatcher.Comms.Say(cid, text) end

-- Log to the server console (console.log): events, and with dispatcher_bot_log 1
-- a state line per bot every second
local cvPB = CreateConVar("dispatcher_bot_pb", "1", FCVAR_ARCHIVE, "Driver bot: use the vigilance pedal under 0 / ОЧ (1) or never (0)")
local cvLog = CreateConVar("dispatcher_bot_log", "1", FCVAR_ARCHIVE, "Driver bot: state line every second in the server console")
function DR.Log(bot, text)
    MsgN(Format("[Bot %s] %s", IsValid(bot.head) and bot.head:EntIndex() or "?", text))
end

local function stateLine(bot)
    local h, st, p = bot.head, bot.st, bot.p
    if not IsValid(h) or not st then return end
    local coil, panel, pn, kv = h.ALSCoil, h.Panel or {}, h.Pneumatic or {}, h.KV or {}
    local codes = {}
    if coil then
        for _, k in ipairs({ "F1", "F2", "F3", "F4", "F5", "F6" }) do if coil[k] == 1 then codes[#codes + 1] = k end end
        if coil.NoFreq == 1 then codes[#codes + 1] = "NF" end
    end
    for _, k in ipairs({ "AR80", "AR70", "AR60", "AR40", "AR0", "AR04" }) do
        if (panel[k] or 0) > 0.5 then codes[#codes + 1] = k end
    end
    local rel = {}
    for _, k in ipairs({ "BSM_SIR1", "BSM_SIR2", "BSM_SIR3", "BSM_SIR4", "BSM_SIR5", "BSM_BR1", "BSM_BR2", "BSM_RNT",
                         "BSM_SR1", "BSM_RVV", "BSM_KSR1", "BUM_RUVD", "BSM_KRO", "BSM_KRH", "PB", "KVT", "UAVA", "UAVAC", "BIS_R0", "BIS_R1", "BIS_R2", "BIS_R3", "BIS_R4", "BIS_R5", "BIS_R6", "BIS_R7", "BIS_R8", "BIS_R10" }) do
        local r = h[k]
        if istable(r) and (r.Value or 0) > 0.5 then rel[#rel + 1] = k:gsub("^BSM_", ""):gsub("^BUM_", "") end
    end
    codes[#codes + 1] = "|" .. table.concat(rel, ",")
    local lim = DR.ArsLimit(h)
    return Format("v=%.1f lim=%s codes=%s kv=%s(real %s) rev=%s LKVD=%d KT=%d KVT=%s EPK=%s TM=%.1f TC=%.1f vp=%s doors=%s%s %s plan=%s stop=%s d=%s brk=%s dep=%s doorsSt=%s leaving=%s emerg=%s sig=%s",
        st.speed, tostring(lim), table.concat(codes, ","), tostring(bot.kv), tostring(kv.ControllerPosition), tostring(kv.ReverserPosition),
        panel.LKVD or -1, panel.KT or -1, tostring(bot.kvtOn), tostring(h.ALS_ARS and h.ALS_ARS.EPK),
        pn.BrakeLinePressure or -1, pn.BrakeCylinderPressure or -1, tostring(pn.DriverValvePosition),
        st.doors.left and "L" or "-", st.doors.right and "R" or "-",
        p and (p.dwell and "DWELL" or "RUN") or "?",
        p and p.platform and ((p.platform.title or "?") .. "#" .. tostring(p.platform.index) .. (p.platform == st.stop and "" or "(other)")
            .. (p.stop and "" or "(pass)") .. (p.overrun and "(overrun)" or "")) or "-",
        st.stop and st.stop.title or "-",
        st.distToStop and Format("%.1f", st.distToStop) or "-", tostring(bot.braking),
        p and p.dep and Format("%+.0fs", p.dep - Line.Now()) or "-", tostring(bot.doorsState), tostring(bot.leaving ~= nil),
        bot.emerg and tostring(bot.emerg.step) or "-",
        (function()
            local R2 = Dispatcher.Routes
            if not (R2 and R2.SignalsAhead) then return "?" end
            for _, it in ipairs(R2.SignalsAhead(st, 1500, true)) do
                local e = it.S.ent
                if it.dist > 3 and IsValid(e) and not e.ARSOnly then
                    return Format("%s@%.0f:%s%s%s", tostring(it.S.name), it.dist, tostring(e.Colors), e.Red and "!R" or "", e.InvationSignal and "+W" or "")
                end
            end
            return "none"
        end)())
end

--------------------------------------------------------------------------------
-- Cab inputs (81-717)
--------------------------------------------------------------------------------
local function inp(head, sys, name, v)
    local s = head[sys]
    if istable(s) and s.TriggerInput then pcall(s.TriggerInput, s, name, v) end
end

-- Human pace: a random pause in [a, b] s, and a chain of cab actions with
-- such pauses between them (a driver does not flip ten switches in one frame)
local function rnd(a, b) return a + math.random() * (b - a) end
DR.Rnd = rnd
local function seq(head, steps)
    local t = 0
    for _, st in ipairs(steps) do
        t = t + rnd(st[1], st[2])
        local fn = st[3]
        timer.Simple(t, function() if IsValid(head) then fn() end end)
    end
    return t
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
-- Returns how long it takes.
local function prepare(head)
    return seq(head, {
        { 0.2, 0.4, function() if head.OnButtonPress and (head.KVWrenchMode or 0) == 0 then pcall(head.OnButtonPress, head, "KVWrenchKV") end
                               inp(head, "KV", "ControllerSet", 0) end },
        { 0.7, 1.1, function() inp(head, "KV", "ReverserSet", 1) end },
        { 0.6, 1.0, function() inp(head, "DriverValveDisconnect", "Set", 1) end },
        { 0.3, 0.5, function() inp(head, "DriverValveBLDisconnect", "Set", 1) end },
        { 0.3, 0.5, function() inp(head, "DriverValveTLDisconnect", "Set", 1) end },
        { 0.5, 0.8, function() inp(head, "Pneumatic", "BrakeSet", 2) end },
        { 0.6, 1.0, function() inp(head, "BPSNon", "Set", 1) end },   -- converter (БПСН)
        { 0.4, 0.7, function() inp(head, "VMK", "Set", 1) end },      -- motor-compressor (МК)
        { 0.6, 1.0, function() inp(head, "ALS", "Set", 1) end },
        { 0.4, 0.7, function() inp(head, "ARS", "Set", 1) end },
        -- ARS just switched on rings and arms the EPK: acknowledge with КВТ, as a
        -- driver does, or the EPK trips a few seconds later
        -- and the vigilance pedal right away: ARS wants it every time it is
        -- switched on (the EPK tripped when it came seconds later). Held a few
        -- seconds into the run, then only under "0" / ОЧ.
        { 0.3, 0.6, function() inp(head, "PB", "Set", 1); inp(head, "KVT", "Set", 1) end },
        { 1.2, 1.8, function() inp(head, "KVT", "Set", 0) end },
        { 0.4, 0.7, function() inp(head, "VUD1", "Set", 1) end },
    })
end

-- Controller position: -3 T2, -2 T1A, -1 T1, 0, 1 X1, 2 X2, 3 X3.
-- Re-sent every 2 s (an input can be dropped while the key / reverser settle).
local pneu   -- (below; setKV releases the pneumatic brake)
local function setKV(bot, pos, urgent)
    local now = CurTime()
    -- ЛКВД lit: ARS has cut the traction; it comes back only after the controller
    -- has been in 0 (relay КРО) with the speed under the code. No traction till then.
    if pos > 0 and bot.lkvd then pos = 0; urgent = true; bot.wantTraction = now end
    -- electric brake / traction: valve to the running position (unless the
    -- valve backs up an electric brake that does not come in, see run)
    if pos ~= 0 and bot.pneuOn and not (bot.pnBackup and bot.braking and pos < 0) then pneu(bot, 0) end
    if bot.kv == pos then
        bot.kvMoving = nil
        if now - (bot.kvSent or 0) > 2 then inp(bot.head, "KV", "ControllerSet", pos); bot.kvSent = now end
        return
    end
    if not bot.kvMoving and not urgent and now - (bot.kvT or 0) < KV_MIN_HOLD then return end
    if now < (bot.kvNext or 0) then return end
    -- one notch at a time, as a hand moves it (and through 0 between traction
    -- and brake by itself)
    local nxt = bot.kv and (bot.kv + (pos > bot.kv and 1 or -1)) or pos
    inp(bot.head, "KV", "ControllerSet", nxt)
    bot.kv, bot.kvT, bot.kvSent = nxt, now, now
    bot.kvMoving = nxt ~= pos or nil
    bot.kvNext = now + (urgent and rnd(0.1, 0.16) or rnd(0.22, 0.4))
    -- traction taken on the move: let the circuit assemble on X1 (and run up on
    -- X2) before the next notch — straight 0 -> X3 at 70 km/h threw the head
    -- car's БВ (РП) in game
    local st = bot.st
    if nxt > 0 and nxt < pos and st and st.speed > 30 then
        bot.kvNext = now + (nxt == 1 and rnd(1.5, 2.0) or rnd(1.2, 1.6))
    end
end

-- Pneumatic brake with the driver's valve: 0 release (position 2), 1..3 light..firm.
-- 013 (Crane 2): positions 3/4/5 hold the line at 4.3/4.0/3.7 by themselves.
-- 334 (Crane 1): 4 vents continuously, 3 laps — so it goes 4 until the line is
-- down to the target, then 3 (in the first version 4 was left on: line to 1.8).
-- below this the electric brake hardly acts (in game: 13 -> 10.6 km/h over
-- 45 m on T1–T3, 4 m past the mark; T1 0.05 m/s² at 17-18 km/h for 20 m at
-- Куликовская and Токоями): the pneumatic brake takes over
local PN_SPEED = 25
-- Two-stage stop: the electric brake takes the train down to PN_SPEED by
-- HANDOVER m before the mark (it need not be precise), the driver's valve
-- stops it from there — always from the same speed and distance, so the
-- stops come out alike (one curve to the mark left the electric brake to
-- do the last metres at 15-25 km/h, where it does next to nothing)
local HANDOVER = lowStopDist(PN_SPEED / 3.6)
local function stopCurve(d)   -- km/h allowed d m before the mark
    if d <= HANDOVER then return math.sqrt(2 * PN_DECEL * math.max(d - 8, 0)) * 3.6 end
    local vh = PN_SPEED / 3.6
    return math.sqrt(vh * vh + 2 * DECEL * (d - HANDOVER)) * 3.6
end
local PN_TARGET = { 4.5, 4.1, 3.7 }
function pneu(bot, level)
    local head, pn = bot.head, bot.head.Pneumatic
    if not pn then return end
    local pos
    if level <= 0 then
        pos = 2
    elseif head:GetNW2Int("Crane", 1) == 2 then
        pos = level + 2
    else
        local tm = pn.BrakeLinePressure or 5
        pos = tm > PN_TARGET[level] + 0.05 and 4 or 3
    end
    if bot.valvePos ~= pos or CurTime() - (bot.valveSent or 0) > 2 then
        inp(head, "Pneumatic", "BrakeSet", pos)
        bot.valvePos, bot.valveSent = pos, CurTime()
    end
    bot.pneuOn = level > 0
end
DR.Pneu = pneu

--------------------------------------------------------------------------------
-- What the cab knows
--------------------------------------------------------------------------------
local CODES = { { "F1", 80 }, { "F2", 70 }, { "F3", 60 }, { "F4", 40 } }

-- ARS code in the cab: km/h, and "0" / "ОЧ" for a stop indication; nil when the
-- cab receives no ARS (switched off, not equipped)
-- The ARS unit does not take a higher code from the rails at once (its signal
-- relays hold the code it has accepted): what counts is what the speedometer
-- lamps show (Panel.AR80 … AR0, as the driver sees it). The coil's frequencies
-- only when the panel has no such lamps.
local LAMPS = { { "AR80", 80 }, { "AR70", 70 }, { "AR60", 60 }, { "AR40", 40 } }
function DR.ArsLimit(head)
    local coil = IsValid(head) and head.ALSCoil
    if not coil or (coil.Enabled or 0) <= 0 then return nil end
    local panel = head.Panel
    if panel and panel.AR80 ~= nil then
        for _, l in ipairs(LAMPS) do
            if (panel[l[1]] or 0) > 0.5 then return l[2] end
        end
        if (panel.AR0 or 0) > 0.5 then return 0, "0" end
        -- ОЧ (no code): up to 20 with the vigilance pedal held
        if (panel.AR04 or 0) > 0.5 or coil.NoFreq == 1 then return 20, "ОЧ" end
        -- no lamp lit (between codes): the lowest the coil receives, else stop
    end
    if coil.NoFreq == 1 then return 20, "ОЧ" end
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

-- Is the platform on the cab's left? Metrostroi's own rule for its passengers
-- (gmod_track_platform): the markers lie on the track, the platform entity on
-- the platform; left_side is relative to the wagon's +x. Turned round when the
-- cab is at the wagon's -x end. Second value: the platform entity's offset to
-- the cab's right (units, < 0 = left), a cross-check for the log.
-- The platform entity for the track the train stands on: its start / end markers
-- lie on that track. A station has one per track, and the dispatcher's record
-- can point at the other track's (the doors then open on the wrong side).
local function platformEntAt(head, fallback)
    local p, best, bestD = head:GetPos(), nil, 150   -- units off the marker line
    for _, e in ipairs(ents.FindByClass("gmod_track_platform")) do
        local a, b = e.PlatformStart, e.PlatformEnd
        if isvector(a) and isvector(b) then
            local ab = b - a
            local L2 = ab:LengthSqr()
            if L2 > 0 then
                local t = (p - a):Dot(ab) / L2
                if t > -0.2 and t < 1.2 then
                    local q = a + ab * math.Clamp(t, 0, 1)
                    local dd = Vector(p.x - q.x, p.y - q.y, 0):Length()
                    if dd < bestD and math.abs(p.z - q.z) < 200 then best, bestD = e, dd end
                end
            end
        end
    end
    return best or fallback, best and bestD
end

local function platformOnCabLeft(head, pl)
    local ent, dd = platformEntAt(head, pl and pl.ent)
    if not IsValid(ent) or not isvector(ent.PlatformStart) or not isvector(ent.PlatformDir) then return end
    local ps, pd = ent.PlatformStart, ent.PlatformDir
    -- Metrostroi's passenger rule (relative to the wagon's +x)
    local maxb = head:LocalToWorld(Vector(head:OBBMaxs().x, 0, 0))
    local minb = head:LocalToWorld(Vector(head:OBBMins().x, 0, 0))
    local wagonLeft = (maxb - ps):Dot(pd) > (minb - ps):Dot(pd)
    if ent.InvertSides then wagonLeft = not wagonLeft end
    local rule = wagonLeft == (cabSign(head) > 0)
    -- Geometry: the markers stand ~2 m off the track on the platform edge, so
    -- the side they are on is the platform side. Metrostroi's rule (InvertSides)
    -- is not reliable for this: it gave the wrong side on several platforms.
    local p, ab = head:GetPos(), ent.PlatformEnd - ps
    local t = ab:LengthSqr() > 0 and math.Clamp((p - ps):Dot(ab) / ab:LengthSqr(), 0, 1) or 0
    local q = ps + ab * t
    local side = (q - p):Dot(head:GetRight()) * cabSign(head)   -- > 0: cab's right
    local left = rule
    if dd and math.abs(side) > 20 then left = side < 0 end
    return left, Format("%s #%d%s; markers %.0f u to the %s, Metrostroi rule says %s",
        tostring(ent.PlatformIndex), ent:EntIndex(), dd and Format(", %.0f u off its markers", dd) or ", the dispatcher's record",
        math.abs(side), side < 0 and "left" or "right", rule and "left" or "right")
end

--------------------------------------------------------------------------------
-- The plan: where to stop next, when to leave
--------------------------------------------------------------------------------
-- { platform, stop = true|false, limit } for the run ahead, and for a train
-- standing at a stop: { dwell = true, platform, dep (Line time) | nil = end of the trip }
local function plan(bot, c, st)
    local trip, a = S.CurrentTrip(c)
    local mem = Line.GetMemory(c)
    -- the shift is over: stand and hand over (in the Заря dead end it changed
    -- cabs as for a turnback and was getting ready to drive on without a
    -- timetable — with a player sitting in the cab it shut)
    if a and a.finished and st.stopped then
        return { dwell = true, platform = mem.arrived or st.stop, shiftOver = true }
    end
    if trip and not a.finished then
        local cur = trip.stops[trip.cur or 1]
        local nxt = trip.stops[(trip.cur or 1) + 1]
        -- standing in a dead end the timetable does not list (the dispatcher
        -- sent it there to turn): change cabs, then out once the signal opens
        if mem.arrived and mem.arrived.siding and not (cur and cur.platform == mem.arrived) then
            if bot.turnedAt ~= mem.arrived then return { dwell = true, platform = mem.arrived } end
            return { dwell = true, platform = mem.arrived, dep = Line.Now(), free = true }
        end
        if cur and not cur.factDep and mem.arrived == cur.platform then
            local nn = trip.stops[(trip.cur or 1) + 1]
            return { dwell = true, platform = cur.platform, dep = cur.dep and (cur.dep + (cur.hold or 0)) or nil,
                turnAhead = nn and nn.platform and (nn.platform.siding or nn.platform.depot) and true or nil,
                -- a dead end on the timetable: change cabs there, then leave at its departure
                reverse = cur.platform.siding and bot.turnedAt ~= mem.arrived or nil }
        end
        -- the trip begins in a dead end / depot track the train was put in (spawned
        -- there): Line never saw it arrive, so no departure either. Once out of
        -- it: on to the next stop (it ran for Заря т4 behind it and was about to
        -- go through Заря)
        -- (still in it: wait there for the departure time — it left at once, a
        -- minute early, as soon as the exit signal was open)
        if cur and not cur.factDep and cur.dep and cur.platform.siding and not mem.arrived
            and Line.SidingUnder(st) == cur.platform then
            return { dwell = true, platform = cur.platform, dep = cur.dep + (cur.hold or 0) }
        end
        local outOfStart = cur and not cur.factDep and (cur.platform.siding or cur.platform.depot)
            and mem.arrived ~= cur.platform and st.stop ~= cur.platform
        if cur and not cur.factDep and cur.dep and not outOfStart then
            -- standing at the end of the last trip, the next one starts the other
            -- way (opposite platform, a dead end behind): that needs a cab change
            if mem.arrived and bot.turnedAt ~= mem.arrived and (cur.platform == Line.OppositePlatform(mem.arrived) or cur.reverse
                or (cur.platform.siding and cur.platform.reverseIn)) then
                return { dwell = true, platform = mem.arrived }
            end
            -- not standing at it (yet): drive there first
            return { platform = cur.platform, stop = true }
        end
        -- a stop the dispatcher has marked as passed, or one to run through: on
        -- to the next real one (the plan pointed at a passed one for good and
        -- the train ran through every station after it)
        -- (and one the train is already well past: the dispatcher's watch did not
        -- always mark it — the bot ran on for Ярославская 3 km behind it)
        local function passed(s)
            if not (cur and cur.factDep) or s.platform == st.stop then return false end
            local pl = s.platform
            if st.path == pl.path and pl.xEnd then return (st.x - pl.xEnd) * (pl.dir and 1 or -1) > Line.OVERRUN_BACK end
            local d1 = st.stop and Line.Distance(cur.platform, st.stop)
            local d2 = Line.Distance(cur.platform, pl)
            return d1 ~= nil and d2 ~= nil and d1 > d2
        end
        local k = (trip.cur or 1) + 1
        while trip.stops[k] and trip.stops[k + 1] do
            local s = trip.stops[k]
            if not (s.missed or s.skip) then
                if not passed(s) then break end
                s.missed = true
                hook.Run("Dispatcher_StopMissed", c.id, trip, s)
                DR.Log(bot, "passed " .. tostring(s.platform.title) .. " without stopping: missed")
            end
            k = k + 1
        end
        nxt = trip.stops[k]
        if nxt then
            local p = { platform = nxt.platform, stop = not nxt.skip, limit = nxt.restricted }
            -- overran the mark: stop; standing beyond what counts as "at the
            -- platform" (the bot does not back up): a missed stop, drive on
            local pl = nxt.platform
            local past = p.stop and st.path == pl.path and pl.xEnd and (st.x - pl.xEnd) * (pl.dir and 1 or -1)
            if past and past > 0 and past <= Line.OVERRUN_BACK then
                p.overrun = past
                if st.stopped and past > Line.STOP_OVERRUN then
                    bot.overrunT = bot.overrunT or CurTime()
                    if CurTime() - bot.overrunT > 4 then
                        bot.overrunT = nil
                        nxt.missed = true
                        hook.Run("Dispatcher_StopMissed", c.id, trip, nxt)
                        DR.Log(bot, Format("overran %s by %.0f m: missed, driving on", pl.title or "?", past))
                        say(c.id, Format("Машинист: проехал знак остановки %s на %.0f м, следую дальше.", pl.title or "", past))
                    end
                else
                    bot.overrunT = nil
                end
            end
            return p
        end
        -- left the last stop of this trip (out of a turnback dead end): stop at
        -- the next trip's first platform (otherwise the plan still points at the
        -- dead end behind and the train runs through it)
        local nt = a.trips and a.trips[(a.ti or 1) + 1]
        if cur and cur.factDep and nt and nt.stops[1] then
            return { platform = nt.stops[1].platform, stop = true }
        end
        return { platform = cur and cur.platform, stop = true, last = true }
    end
    -- no timetable: every platform ahead; in a turnback dead end / the depot
    -- the run is over (it needs a cab change): hand over
    if bot.startedAt == nil then bot.startedAt, bot.startArrived = Line.Now(), mem.arrived or false end
    if mem.arrived and (mem.arrived.siding or mem.arrived.depot) then
        -- taken over while standing there (the cab already changed): drive out
        -- once the exit signal opens; arrived there under the bot: hand over
        if bot.startArrived == mem.arrived or bot.turnedAt == mem.arrived then
            return { dwell = true, platform = mem.arrived, dep = bot.startedAt + 5, free = true }
        end
        return { dwell = true, platform = mem.arrived }
    end
    if mem.arrived then
        bot.arrT = bot.arrFor == mem.arrived and bot.arrT or Line.Now()
        bot.arrFor = mem.arrived
        local turnAhead = #Line.SidingsFor(mem.arrived) > 0 or nil
        return { dwell = true, platform = mem.arrived, dep = bot.arrT + (turnAhead and DWELL_TURN or DWELL), free = true,
            turnAhead = turnAhead }
    end
    return { platform = st.stop, stop = st.stop ~= nil }
end

--------------------------------------------------------------------------------
-- Driving
--------------------------------------------------------------------------------
-- Standing: with ARS on the controller goes to 0 (ARS applies the holding brake
-- itself at zero speed, and the door circuit wants it); without ARS: T1.
-- Under "0" / ОЧ (a closed signal ahead) the train is also held on the
-- pneumatic brake: ARS keeps the EPK only while the brake is on (КТ) — with
-- the codes flickering 0 / ОЧ at a red, the EPK tripped otherwise.
local function hold(bot)
    local lim = DR.ArsLimit(bot.head)
    setKV(bot, lim ~= nil and 0 or -1)
    if lim ~= nil and lim <= 20 then pneu(bot, 1) elseif bot.pneuOn then pneu(bot, 0) end
end

-- What ARS demands of the driver (81-717, ARS-D):
--   КТ lit (ARS brakes): press КВТ (acknowledge braking) or the EPK trips after a few s
--   ЛКВД lit: traction cut — controller to 0 (setKV refuses traction meanwhile)
--   brake line emptied (EPK tripped / emergency): stop, controller to 0, КВТ,
--     brake valve in the running position, wait for the line to recharge
-- Returns true while it holds the train (an emergency recovery).
-- Overload relay (РП) tripped in some car (it latches, and the БВ, the main
-- breaker, goes off with it: no traction in that car, the red РП / ЛСН lamps).
-- As a driver does: handle to 0, then "Возврат РП" — the same button switches
-- the БВ back on (train wire 17). Logs what the train was doing when it tripped.
local function rpTripped(head)
    local list = {}
    for i, w in ipairs(head.WagonList or { head }) do
        if IsValid(w) and istable(w.RPvozvrat) and (w.RPvozvrat.Value or 0) > 0.5 then list[#list + 1] = i end
    end
    return #list > 0 and list or nil
end

local function rpGuard(bot, st)
    local head = bot.head
    if not istable(head.VozvratRP) then return false end
    local r = bot.rp
    if not r then
        local cars = rpTripped(head)
        if not cars then return false end
        local kv = head.KV or {}
        local pn = head.Pneumatic or {}
        bot.rp = { t = CurTime(), cars = cars }
        bot.rpCount = (bot.rpCount or 0) + 1
        local bv = {}
        for i, w in ipairs(head.WagonList or { head }) do
            bv[i] = istable(w.BV) and tostring(w.BV.State) or "?"
        end
        DR.Log(bot, Format("РП tripped in car(s) %s: v=%.1f kv=%s(real %s) TC=%.1f braking=%s BV=%s acc=%.2f",
            table.concat(cars, ","), st.speed, tostring(bot.kv), tostring(kv.ControllerPosition),
            pn.BrakeCylinderPressure or -1, tostring(bot.braking), table.concat(bv, ","), bot.acc or 0))
        say(bot.cid, Format("Машинист: сработало реле перегрузки (вагон %s), возвращаю РП.", table.concat(cars, ", ")))
        r = bot.rp
    end
    setKV(bot, 0, true)
    local t = CurTime() - r.t
    if t > 1.2 and not r.pressed then
        r.pressed = CurTime()
        inp(head, "VozvratRP", "Set", 1)
        timer.Simple(rnd(0.5, 0.8), function() if IsValid(head) then inp(head, "VozvratRP", "Set", 0) end end)
    end
    if r.pressed and CurTime() - r.pressed > 1.5 then
        if not rpTripped(head) then
            bot.rp = nil
            DR.Log(bot, "РП reset, БВ on")
            say(bot.cid, "Машинист: РП возвращено, БВ включен.")
            return false
        end
        r.tries = (r.tries or 1) + 1
        if r.tries > 3 then
            bot.rp = nil
            say(bot.cid, "Машинист: РП не возвращается, передаю управление.")
            DR.Stop(head, true)
            return true
        end
        r.pressed = nil   -- press again
    end
    return true
end

local function arsGuard(bot, st)
    local head = bot.head
    local panel, pn = head.Panel, head.Pneumatic
    local kt = panel and (panel.KT or 0) > 0.5
    local wasLkvd = bot.lkvd
    bot.lkvd = panel and (panel.LKVD or 0) > 0.5 or false
    if bot.lkvd and not wasLkvd then bot.logT = 0 end   -- the state line right now
    local tm = pn and pn.BrakeLinePressure

    -- КТ while moving: acknowledge with a short КВТ press, then let go. Holding
    -- КВТ keeps the ARS relay РВВ open, so ЛКВД cannot reset and ARS goes on
    -- braking (seen in game: from 70 down to 34 with ЛКВД lit). At a stand КТ is
    -- the holding brake: nothing to acknowledge.
    if kt and not st.stopped then bot.ktAck = bot.ktAck or (CurTime() + rnd(0.4, 0.9)) else bot.ktAck = nil end
    local wantKVT = bot.ktAck ~= nil and CurTime() >= bot.ktAck and CurTime() - bot.ktAck < rnd(1.2, 1.6)
    -- ARS overspeed (ЛКВД lit and faster than the code): ARS brakes itself (КТ);
    -- the driver puts the handle to 0 and acknowledges with КВТ, or the EPK trips.
    -- Under the code with ЛКВД still lit: controller to 0 resets it (КРО).
    local lim = DR.ArsLimit(head)
    local over = bot.lkvd and st.speed > (lim or 20) + 0.5
    if over and not bot.emerg then
        if not bot.overT then
            bot.overT = CurTime()
            DR.Log(bot, Format("ARS overspeed: v=%.1f code=%s", st.speed, tostring(lim)))
        end
        -- as a driver: the handle to 0 first, then КВТ (ARS brakes by itself).
        -- Under "0" or with a closed signal close ahead: brake hard as well.
        local rd = DR.RedSignalAhead and DR.RedSignalAhead(st, 300)
        local mustStop = lim == 0 or rd ~= nil
        setKV(bot, mustStop and -3 or 0, true)

        bot.overDelay = bot.overDelay or rnd(0.45, 0.9)
        if CurTime() - bot.overT > bot.overDelay and not bot.kvtOn then inp(head, "KVT", "Set", 1); bot.kvtOn = true end
        return true
    elseif bot.overT then
        bot.overT = nil
        if bot.kvtOn then inp(head, "KVT", "Set", 0); bot.kvtOn = false end
        setKV(bot, 0, true)
        DR.Log(bot, "ARS overspeed cleared")
    end
    -- autostop tripped (passed a closed signal): the УАВА contact is open, the
    -- traction circuit broken; the emergency valve empties the line as well
    local autostop = istable(head.UAVAC) and (head.UAVAC.Value or 1) < 0.5
    if autostop and not bot.emerg then
        bot.emerg = { autostop = true }
        say(bot.cid, "Машинист: сработал автостоп, восстанавливаю.")
        DR.Log(bot, "autostop tripped (UAVAC open)")
    end
    -- ЛКВД lit at a stand and it does not go out with the handle in 0 (e.g. on
    -- an up-grade): КВТ, then an ARS restart — what a driver does. Dealt with
    -- while the doors are open as well, not only once traction is wanted: it
    -- lit drawing up to the mark and then held the departure ~25 s at every
    -- station (15 s waiting + the restart).
    local dwellOpen = bot.doorsState == "open"
    if st.stopped and bot.lkvd and not bot.emerg
        and ((bot.wantTraction and CurTime() - bot.wantTraction < 1) or dwellOpen) then
        bot.lkvdStuck = bot.lkvdStuck or CurTime()
        local t = CurTime() - bot.lkvdStuck
        if t > 2 and t < 3.5 then wantKVT = true end
        if t > 6 then
            -- ARS restart the full way: EPK disconnect valve closed FIRST (ARS
            -- switched off with the valve open dumps the line: the EPK tripped)
            bot.lkvdStuck = nil
            bot.emerg = { lkvd = true }
            DR.Log(bot, "ЛКВД stuck at a stand: ARS restart (EPK valve closed)")
            say(bot.cid, "Машинист: ЛКВД не гаснет, перезапускаю АРС.")
        end
    else
        bot.lkvdStuck = nil
    end
    -- the line has to be charged once before a drop counts as an EPK trip (a
    -- train taken over with an empty line is not an emergency: charge it first)
    if tm and tm >= 4.5 then bot.tmCharged = true end
    if not bot.tmCharged and not bot.emerg then
        setKV(bot, 0, true)
        pneu(bot, 0)
        if not bot.chargeSaid then
            bot.chargeSaid = true
            say(bot.cid, Format("Машинист: тормозная магистраль %.1f, заряжаю.", tm or 0))
        end
        return true
    end
    if tm and tm < 2.8 then
        if not bot.emerg then
            bot.emerg = {}
            say(bot.cid, "Машинист: экстренное торможение (ЭПК), восстанавливаю.")
            DR.Log(bot, "EPK/emergency: brake line " .. Format("%.1f", tm))
        end
    end
    if bot.emerg then
        -- Recovery as a driver does it: stop, controller 0, valve in the running
        -- position; then close the driver's valve disconnect (разобщительный кран), ARS off for 5 s, ARS on +
        -- КВТ, open the disconnect valve again and wait for the line to recharge.
        local e, now = bot.emerg, CurTime()
        setKV(bot, st.stopped and 0 or -3, true)
        pneu(bot, 0)
        e.step = e.step or "stop"
        if e.step == "stop" and st.stopped then
            -- the driver's valve disconnect (разобщительный кран), not the EPK valve
            inp(head, "DriverValveDisconnect", "Set", 0)
            inp(head, "DriverValveBLDisconnect", "Set", 0)
            inp(head, "DriverValveTLDisconnect", "Set", 0)
            inp(head, "ARS", "Set", 0)
            if istable(head.UAVA) and (e.autostop or (head.UAVAC and (head.UAVAC.Value or 1) < 0.5)) then
                e.autostop = true
                inp(head, "UAVA", "Set", 1)   -- the УАВА lever on (allowed with the line empty)
                say(bot.cid, "Машинист: включил УАВА.")
            end
            e.step, e.t = "arsoff", now
            DR.Log(bot, "recovery: disconnect valve closed, ARS off")
            say(bot.cid, "Машинист: закрыл разобщительный кран, выключил АРС на 5 с.")
        elseif e.step == "arsoff" and now - e.t > 5 then
            inp(head, "ARS", "Set", 1)
            inp(head, "PB", "Set", 1); bot.pbUntil = now + 3   -- the pedal, always after ARS on
            inp(head, "KVT", "Set", 1); bot.kvtOn = true
            e.step, e.t = "arson", now
            DR.Log(bot, "recovery: ARS on, КВТ")
            say(bot.cid, "Машинист: включил АРС, нажал КВТ.")
        elseif e.step == "arson" and now - e.t > 1.5 then
            inp(head, "KVT", "Set", 0); bot.kvtOn = false
            if not e.opened then
                -- disconnect valve open again: the line charges through the driver's valve
                e.opened = true
                inp(head, "DriverValveDisconnect", "Set", 1)
                inp(head, "DriverValveBLDisconnect", "Set", 1)
                inp(head, "DriverValveTLDisconnect", "Set", 1)
                inp(head, "EPK", "Set", 1)
                say(bot.cid, "Машинист: открыл разобщительный кран, заряжаю магистраль.")
            end
            if e.autostop and istable(head.UAVAContact) and (head.UAVAC and (head.UAVAC.Value or 1) < 0.5) then
                -- reset the autostop contact
                inp(head, "UAVAContact", "Set", 1)
                timer.Simple(0.5, function() if IsValid(head) then inp(head, "UAVAContact", "Set", 0) end end)
            end
            if tm and tm >= 4.6 then
                e.step, e.t = "check", now
                DR.Log(bot, "recovery: brake line " .. Format("%.1f", tm))
                say(bot.cid, Format("Машинист: магистраль %.1f.", tm))
            end
        elseif e.step == "check" and now - e.t > 4 then
            if tm and tm >= 4.6 and not (head.UAVAC and (head.UAVAC.Value or 1) < 0.5) then
                bot.emerg = nil
                if e.autostop and istable(head.UAVA) then inp(head, "UAVA", "Set", 0) end   -- УАВА back off
                say(bot.cid, "Машинист: восстановил, продолжаю.")
                DR.Log(bot, "recovered")
                return false
            end
            e.tries = (e.tries or 1) + 1
            if e.tries > 3 then
                say(bot.cid, "Машинист: не могу восстановить ЭПК, передаю управление.")
                DR.Log(bot, "recovery failed, handing over")
                DR.Stop(head, true)
                return true
            end
            e.step = "stop"   -- the line fell again: once more
        end
        return true
    end
    if wantKVT ~= (bot.kvtOn or false) then inp(head, "KVT", "Set", wantKVT and 1 or 0); bot.kvtOn = wantKVT end
    return false
end

local function doors(bot, st, p)
    local head = bot.head
    local open = st.doors.left or st.doors.right
    if bot.doorsFor ~= p.platform then
        bot.doorsFor, bot.doorsState = p.platform, nil
    end
    if p.platform.siding or p.platform.depot then return true end   -- nobody gets on or off there
    local now = Line.Now()
    local closeAt = p.dep and (p.dep - CLOSE_AHEAD) or math.huge
    if not st.stopped then bot.stopT = nil elseif not bot.stopT then bot.stopT, bot.openDelay = CurTime(), rnd(1.0, 2.5) end
    if not bot.doorsState and not st.stopped then return false end   -- never on the move
    if not bot.doorsState and CurTime() - bot.stopT < bot.openDelay then return false end
    if not bot.doorsState then
        -- late or not, the passengers get their doors: the stand is just shorter
        local left = platformOnCabLeft(head, p.platform)
        if left == nil then bot.doorsState = "skip" return true end
        inp(head, "VUD1", "Set", 0)
        local _, which = platformOnCabLeft(head, p.platform)
        DR.Log(bot, Format("doors: open %s at %s (platform %s)", left and "LEFT (KDL)" or "RIGHT (KDP)", tostring(p.platform.title), tostring(which)))
        -- the button handler checks VUD1 on this side: give the switch time to come back
        timer.Simple(rnd(0.6, 1.1), function() if IsValid(head) then press(head, left and "KDL" or "KDP", rnd(0.4, 0.8)) end end)
        bot.doorsState, bot.doorsT = "opening", CurTime()
        return false
    end
    if bot.doorsState == "opening" then
        local t = CurTime() - bot.doorsT
        if open then
            bot.doorsState = "open"
        elseif t > 3 and not bot.vbdTried and istable(head.VBD) then
            -- 81-717 МВМ: the door command passes only with ASNP confirming the
            -- side (K1/K2) or the door-blocking switch ВБД off; ASNP not set up
            -- on a fresh train: switch ВБД off and press again, as a driver does
            bot.vbdTried = true
            inp(head, "VBD", "Set", 0)
            local panel = head.Panel or {}
            DR.Log(bot, Format("doors did not open (DoorsLeft=%s DoorsRight=%s VUD1=%s): ВБД off, pressing again",
                tostring(panel.DoorsLeft), tostring(panel.DoorsRight), tostring(head.VUD1 and head.VUD1.Value)))
            say(bot.cid, "Машинист: двери заблокированы АСНП, выключил ВБД.")
            local left = platformOnCabLeft(head, p.platform)
            timer.Simple(0.4, function() if IsValid(head) then press(head, left and "KDL" or "KDP", 0.6) end end)
        elseif t > 8 then
            bot.doorsState = "open"
            DR.Log(bot, "doors still shut, going on")
        end
    end
    if (bot.doorsState == "open" or bot.doorsState == "opening") and now >= closeAt
        and CurTime() - bot.doorsT >= (p.turnAhead and MIN_OPEN_TURN or MIN_OPEN) then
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

-- The nearest light signal ahead (not ARS-only) when it shows red (also КЖ):
-- distance to it and its name. An invitation signal (white) lets the train by.
local function redSignalAhead(st, maxDist)
    local R = Dispatcher.Routes   -- (was an unset global: closed signals were never seen)
    if not (R and R.SignalsAhead) then return nil end
    for _, it in ipairs(R.SignalsAhead(st, maxDist, true)) do
        local e = it.S.ent
        if it.dist > 3 and IsValid(e) and not e.ARSOnly then
            if e.Red and not e.InvationSignal then return it.dist, it.S.name end
            return nil
        end
    end
end
DR.RedSignalAhead = redSignalAhead

local SIGNAL_GAP = 6   -- m short of a closed signal
local INVITE_SPEED = 20   -- km/h past an invitation (white) signal, until the next signal

-- A switch thrown to its diverging track ahead (within `ahead` m) or under the
-- train (within `behind` m back): the train takes the turnout. It went over
-- one at 28 km/h out of a platform and derailed.
local function turnoutNear(st, ahead, behind)
    local G = Dispatcher.Graph
    if not (G and G.SwitchPoints) or not st.onTrack then return end
    local s = st.dirPlus and 1 or -1
    for _, sw in ipairs(ents.FindByClass("gmod_track_switch")) do
        if sw.AlternateTrack then
            for _, pt in ipairs(G.SwitchPoints(sw)) do
                if pt.path == st.path then
                    local d = (pt.x - st.x) * s
                    if d < ahead and d > -behind then return d end
                end
            end
        end
    end
end

-- The nearest light signal ahead shows the invitation (white): its distance
local function inviteAhead(st, maxDist)
    local R = Dispatcher.Routes
    if not (R and R.SignalsAhead) then return nil end
    for _, it in ipairs(R.SignalsAhead(st, maxDist, true)) do
        local e = it.S.ent
        if it.dist > -2 and IsValid(e) and not e.ARSOnly then
            if e.InvationSignal then return it.dist end
            return nil
        end
    end
end

local function run(bot, st, p)
    local v = st.speed
    -- A dead end ahead is always a stop, whatever the plan says (a timetable
    -- without it, the dispatcher routing the train there to turn): it ran into
    -- the end of one at 21 km/h and derailed
    if st.stop and st.stop.siding and st.stop ~= p.platform and st.distToStop then
        p = { platform = st.stop, stop = true, limit = p.limit }
    end
    -- acceleration, m/s² (smoothed over ~1 s)
    if bot.lastV then bot.acc = (bot.acc or 0) * 0.8 + ((v - bot.lastV) / 3.6 / TICK) * 0.2 end
    bot.lastV = v
    local lim, why = DR.ArsLimit(bot.head)
    -- In a dead end the code is often "0" / ОЧ for the last metres: with the
    -- mark close and no closed signal before it, go on under the pedal at <=15
    -- (the pedal is pressed whenever the code is 0 / ОЧ)
    local dMark = p.stop and p.platform and st.stop == p.platform and st.distToStop or nil
    if lim == 0 and p.platform and (p.platform.siding or p.platform.depot) and dMark and dMark < 80
        and not redSignalAhead(st, dMark + 5) then
        lim, why = 19, "педаль"
    end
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
    -- ОЧ (no code at all) on the move for more than a moment, not at a platform
    -- or in a dead end: УППС after an overrun or a dead track circuit — ARS
    -- wants a stand first, then lets the train on under the pedal at 20. It
    -- crept on at 20 instead, ARS braking it again and again (and an РП trip).
    local ochFree = st.at or (p.platform and (p.platform.siding or p.platform.depot)) or bot.exitRun
    if lim == nil and not ochFree then
        bot.ochT = bot.ochT or CurTime()
        if not bot.ochStood and CurTime() - bot.ochT > 2 then
            if st.stopped then
                bot.ochStood = true
                DR.Log(bot, "ОЧ: stood, on under the pedal at most " .. OCH_SPEED)
            else
                if not bot.ochSaid then bot.ochSaid = true; DR.Log(bot, Format("ОЧ at %.0f km/h: stopping first", v)) end
                setKV(bot, v > 20 and -3 or -2, true)
                return
            end
        end
    elseif lim ~= nil then
        bot.ochT, bot.ochStood, bot.ochSaid = nil, nil, nil
    end
    local vmax = (lim or (bot.ochStood and OCH_SPEED + ARS_MARGIN or NO_ARS_CAP)) - ARS_MARGIN
    if p.limit then vmax = math.min(vmax, p.limit - 3) end
    -- over a turnout set to the diverging track: slowly, from 60 m before it
    -- until the whole train is over (train length + a margin)
    if turnoutNear(st, 60, (bot.trainLen or 120) + 10) then vmax = math.min(vmax, TURNOUT_SPEED - 2) end
    -- an invitation signal: at most 20 km/h from it on (it went past one at 28),
    -- for the train's length + 200 m past it
    local inv = inviteAhead(st, 300)
    if inv then bot.inviteLeft = math.max(inv, 0) + (bot.trainLen or 120) + 200 end
    if bot.inviteLeft then
        bot.inviteLeft = bot.inviteLeft - v / 3.6 * TICK
        if bot.inviteLeft <= 0 then bot.inviteLeft = nil end
    end
    if inv or bot.inviteLeft then vmax = math.min(vmax, INVITE_SPEED - 3) end
    -- into a dead end / over its switches: slowly (it took them at 40 in game)
    if bot.exitRun then
        bot.exitRun = bot.exitRun + v / 3.6 * TICK
        if bot.exitRun < 250 then vmax = math.min(vmax, TURNOUT_SPEED - 2) else bot.exitRun = nil end
    end
    -- (the whole way from the platform: the mark distance is not known at once)
    if p.platform and (p.platform.siding or p.platform.depot) and (not dMark or dMark < 500) then
        vmax = math.min(vmax, TURNOUT_SPEED - 2)
    end

    -- braking curve to the stop mark (only when the mark is on this track path)
    local d = p.stop and p.platform and st.stop == p.platform and st.distToStop or nil
    if not d and p.overrun then d = -p.overrun end   -- past the mark (Line moved on to the next): stop
    -- or to a closed signal, whichever comes first: ARS gives 40–60 right before
    -- a red behind a curve on some maps, too late to stop on the code alone
    local sd, sname = redSignalAhead(st, 700)
    if sd and (not d or sd - SIGNAL_GAP < d) then
        d = math.max(sd - SIGNAL_GAP, 0)
        if st.stopped and bot.redSaid ~= sname then
            bot.redSaid = sname
            say(bot.cid, Format("Машинист: стою у закрытого светофора %s.", sname or ""))
        end
    end
    bot.sigStop = sd ~= nil
    -- The brake does not act at once (the circuit assembles, the cylinders fill):
    -- to START braking, plan as if the mark were BRAKE_LAG s of running closer.
    -- Once braking the brake is in, a short lag is enough (with the full lag it
    -- over-braked and stopped well short of the mark).
    local vt, areq = vmax, 0
    if d then
        local ms = v / 3.6
        local lag = bot.braking and 0.8 or BRAKE_LAG
        local de = d - ms * lag
        vt = math.min(vt, stopCurve(math.max(de - 0.3, 0)))
        -- (the electric stage: down to PN_SPEED at the handover point; inside it
        -- the valve stop below begins by itself, faster than PN_SPEED: to the mark)
        local vh = PN_SPEED / 3.6
        if de > HANDOVER then areq = (ms * ms - vh * vh) / (2 * (de - HANDOVER))
        elseif v > PN_SPEED then areq = ms * ms / (2 * math.max(de, 0.5)) end
    end

    if d and d < 0.4 then
        -- at the mark (or past it): stop here. Fast past it: T2 alone may not
        -- come in at ~30 km/h, the valve as well
        if v <= PN_SPEED then
            setKV(bot, 0, true); pneu(bot, 3)
            bot.braking, bot.pnBackup = nil, nil
        else
            bot.braking, bot.pnBackup = true, true
            setKV(bot, -3, true); pneu(bot, 3)
        end
        bot.lowStop, bot.elLevel = nil, nil
        return
    end
    -- Drawing up to the mark from a stand. ARS (БСМ/БИС of the 81-717) has a
    -- dead band around 4.5-6 km/h where no speed relay holds: lingering there
    -- on X1 drops КСР and РУВД and lights ЛКВД (it did at every draw-up, ARS
    -- then braked the train to a stand and needed a restart). Pass through it
    -- quickly on X2 when the mark is far, or crawl under it when it is close.
    if p.creep and d and d >= STOP_OK and not bot.braking then
        if d > CREEP_FAR then
            if v < 9 then setKV(bot, 2) return end
        elseif v < 1.5 then setKV(bot, 1) return
        elseif v < CREEP_MAX then
            if not bot.kv or bot.kv <= 0 then setKV(bot, 0) end   -- X1 kept until the cap, then coast
            return
        else
            setKV(bot, 0) return
        end
    end
    if d and v < 1 and d >= STOP_OK then
        -- stopped short (the electric brake fades at low speed; an up-grade):
        -- close: creep up on X1; far (otherwise it can stand there holding T1):
        -- drive on normally
        bot.braking, bot.lowStop, bot.elLevel = nil, nil, nil
        if d < 60 then setKV(bot, 1) return end
    end
    -- Over-braked: well under the braking curve (or crawling) with the mark still
    -- far. Let the brake go and run on (coasting, X1 near the mark) instead of
    -- dying on T1 30-80 m short of it, as it did at every station on
    -- Chapaevskaya: T1A bit at 1.3 m/s² and the valve stop began 80 m out.
    if d and bot.braking and not bot.lowStop then
        local ms = v / 3.6
        local vc = stopCurve(d)
        local under = v > PN_SPEED and d > 30 and v < vc * UNDER_CURVE
        local crawl = v <= PN_SPEED and d > lowStopDist(ms) + 10
        -- (the electric stage done before the handover point: coast up to it)
        -- (a little under PN_SPEED: let go at 25.2 it ran on at 25-26 past the
        -- handover point and the valve came in only 16 m before the mark)
        local done1 = d > HANDOVER + 10 and v <= PN_SPEED - 2
        if under or crawl or done1 then
            DR.Log(bot, Format("brake released: %.1f km/h, %.0f m to go (curve %.0f)", v, d, vc))
            bot.braking, bot.elLevel = nil, nil
            if bot.pneuOn then pneu(bot, 0) end
            areq = 0   -- (and no new braking this tick)
        end
    end
    if d and (bot.braking or areq >= DECEL * 0.95 or (v <= PN_SPEED + 3 and d <= lowStopDist(v / 3.6))) then
        local starting = not bot.braking
        bot.braking = true
        local ms = v / 3.6
        local dec = -(bot.acc or 0)
        -- Low speed close to the mark (or already stopping on the valve): handle
        -- in T1 — the brake circuit stays assembled, УППС reads that wire (with
        -- the handle in 0 it gave ОЧ at the platform) — and the driver's valve
        -- does the stopping, closed loop on the deceleration the train really
        -- has (the cylinders fill and empty with a lag: let go early).
        if bot.lowStop or (v <= PN_SPEED + 3 and d <= lowStopDist(ms)) then
            bot.lowStop = true
            -- (aimed 1.5 m past the mark: in the last metres T1 and the cylinders
            -- still hold, it kept stopping 2-4 m short)
            local need = ms * ms / (2 * math.max(d + 1.5 - ms * 1.2, 0.3))
            local lv
            if v < 5 and d < STOP_OK + 1 then lv = 3
            elseif dec > need * 1.15 then lv = 0
            elseif dec < need * 0.85 then lv = need > 0.6 and 3 or need > 0.35 and 2 or 1
            else lv = bot.pnLevel or 1 end
            bot.pnLevel = lv
            setKV(bot, -1, true)
            pneu(bot, lv)
            return
        end
        -- ЛКВД lit under the code while braking: ARS itself brakes and goes on
        -- until the handle has been in 0 (seen: it lit at 56 under 70 and ARS
        -- braked the train to a stand 125 m short of the mark, the handle on T1
        -- all the time). Handle to 0 for the reset, then brake on.
        local alim = DR.ArsLimit(bot.head)
        if bot.lkvd and alim and alim > 20 and v < alim - 3 then
            setKV(bot, 0, true)
            if not bot.lkvdBrakeSaid then bot.lkvdBrakeSaid = true; DR.Log(bot, "ЛКВД while braking: handle to 0 for the reset") end
            return
        end
        bot.lkvdBrakeSaid = nil
        -- Electric brake, closed loop as well: how hard T1/T1A/T2 brake depends
        -- a lot on the speed (seen: T1 at 30 km/h did nearly nothing for 160 m,
        -- then T2 threw it from 29 down to 10 well short of the mark). Step one
        -- position at a time, and give the circuit time to take effect.
        -- (T1A / T2 give 1.0-1.3 m/s² once in: start on them only when much is needed)
        -- (what the electric stage needs: down to PN_SPEED at the handover
        -- point; already inside it and still faster: to the mark)
        local vh, dh = PN_SPEED / 3.6, d - HANDOVER
        local need
        if ms > vh and dh > ms * 0.8 + 5 then need = (ms * ms - vh * vh) / (2 * math.max(dh - ms * 0.8, 0.5))
        else need = ms * ms / (2 * math.max(d - ms * 0.8, 0.5)) end
        local first = need > 1.0 and -3 or need > 0.7 and -2 or -1
        local lvl = bot.elLevel or first
        if starting then lvl = first; bot.elT = CurTime() end
        local since = CurTime() - (bot.elT or 0)
        local ktLit = bot.head.Panel and (bot.head.Panel.KT or 0) > 0.5
        -- (much needed: the mark is close for this speed — step up faster)
        local urgent = need > DECEL * 1.4
        if dec < need * 0.85 and lvl > -3 and since > ((ktLit or urgent) and EL_STEP_KT or EL_STEP_WAIT) then
            lvl = lvl - 1; bot.elT = CurTime()
        elseif dec > need * 1.25 and lvl < -1 and since > EL_EASE_WAIT then
            lvl = lvl + 1; bot.elT = CurTime()
        end
        -- Never back to 0 while braking: the circuit falls apart and at ~30 km/h
        -- it did not assemble again (T1-T2 for 60 m, КТ never lit: it ran
        -- through Чапаевский парк at 30). T1 holds it; too much on T1 is the
        -- "under the curve" release above.
        if lvl > -1 then lvl = -1 end
        bot.elLevel = lvl
        -- The electric brake not coming in with the mark close: the driver's
        -- valve as well (and let it go again once the deceleration is there)
        -- (below ~22 km/h the electric brake is weak whatever the position: at
        -- Куликовская and Токоями T1 gave 0.05 m/s² at 17-18 km/h for 20 m and
        -- the valve, on only at 15-18 m, left it 3-4 m past the mark)
        local weak = v < 22 and since > 1.5 and dec < need * 0.5
        local backup = need > 0.9 or weak or (lvl == -3 and since > 2 and dec < need * 0.7)
        if backup ~= (bot.pnBackup or false) then
            DR.Log(bot, Format("valve backup %s: need %.2f, dec %.2f, %.1f km/h, %.0f m", backup and "on" or "off", need, dec, v, d))
        end
        bot.pnBackup = backup or nil
        setKV(bot, lvl, lvl <= -2)
        if backup then pneu(bot, need > 1.2 and 3 or 2) elseif bot.pneuOn then pneu(bot, 0) end
        return
    end
    bot.braking, bot.lowStop, bot.elLevel = nil, nil, nil
    if bot.pneuOn then pneu(bot, 0) end
    -- on a down-grade the train gains speed while coasting (it ran up from 76
    -- to 80 under code 80 and tripped ARS): brake earlier when it is speeding up
    local gaining = (bot.acc or 0) > 0.04
    if v > vt + 8 or (gaining and v > vt + 2) then setKV(bot, -2, true)
    elseif v > vt + 3 or (gaining and v > vt) then setKV(bot, -1)
    elseif v < vt - 5 then
        if bot.kv and bot.kv < 0 then setKV(bot, 0) return end
        -- drawing up to a mark close ahead (or on after the brake was let go
        -- short of it): X1 only (X2 ran it up to 9 km/h)
        setKV(bot, (d and d < 100) and 1 or vt > 45 and 3 or 2)
    elseif v >= vt - 1.5 then setKV(bot, 0)
    elseif bot.kv and bot.kv < 0 then setKV(bot, 0) end
end

--------------------------------------------------------------------------------
-- Stop summary: one line per platform stop in data/dispatcher/bot_stops.csv
-- (and the console), to tune the braking on many stops, not by eye
--------------------------------------------------------------------------------
local STOPS_FILE = "dispatcher/bot_stops.csv"
local STOPS_HEAD = "time;map;train;station;platform;v300;brakeD;brakeV;handD;handV;firstErr;finalErr;"
    .. "toDoors;doorsOpen;closedToGo;released;valveBackup;lkvd;noCode;drawUp;result\n"

local function num(x, f) return x and Format(f or "%.1f", x) or "" end

local function stopWrite(bot, r, result)
    bot.rec = nil
    if not r.v300 and not r.tStop then return end   -- (picked up too close to tell)
    local line = table.concat({
        os.date("%Y-%m-%d %H:%M:%S"), game.GetMap(), tostring(bot.cid), tostring(r.pl.title or "?"), tostring(r.pl.index or ""),
        num(r.v300), num(r.brakeD, "%.0f"), num(r.brakeV), num(r.handD, "%.0f"), num(r.handV),
        num(r.firstErr), num(r.finalErr),
        num(r.tDoors and r.tStop and r.tDoors - r.tStop), num(r.tClosed and r.tDoors and r.tClosed - r.tDoors),
        num(r.tGo and r.tClosed and r.tGo - r.tClosed),
        tostring(r.released), r.backup and "1" or "0", r.lkvd and "1" or "0", r.noCode and "1" or "0",
        r.drawUp and "1" or "0", result }, ";")
    if not file.Exists(STOPS_FILE, "DATA") then file.CreateDir("dispatcher"); file.Write(STOPS_FILE, STOPS_HEAD) end
    file.Append(STOPS_FILE, line .. "\n")
    DR.Log(bot, Format("stop at %s: %s, first %s m, final %s m (+ short / - past), braking from %s m at %s km/h, "
        .. "valve from %s m at %s, doors after %s s, off %s s after closing%s%s%s",
        tostring(r.pl.title), result, num(r.firstErr), num(r.finalErr), num(r.brakeD, "%.0f"), num(r.brakeV, "%.0f"),
        num(r.handD, "%.0f"), num(r.handV, "%.0f"), num(r.tDoors and r.tStop and r.tDoors - r.tStop),
        num(r.tGo and r.tClosed and r.tGo - r.tClosed), r.lkvd and ", ЛКВД" or "", r.noCode and ", code lost" or "",
        r.drawUp and ", drew up" or ""))
end

local function stopRec(bot, st, p)
    local r = bot.rec
    local pl = p.platform
    -- the target changed: the stop is over (or the train never stopped there)
    if r and pl ~= r.pl then
        stopWrite(bot, r, r.tGo and "ok" or r.tStop and (r.tDoors and "ok" or "no doors") or "passed")
        r = nil
    end
    -- (at the platform the plan is a dwell, not a stop: the doors are seen there)
    if not pl or not (p.stop or (p.dwell and r)) or pl.siding or pl.depot then return end
    local d = st.stop == pl and st.distToStop or (p.overrun and -p.overrun) or nil
    if not r then
        if not d or d > 400 or (st.stopped and not p.dwell and d > 60) then return end
        r = { pl = pl, released = 0 }
        bot.rec = r
    end
    local now = CurTime()
    if d and not r.v300 and d <= 300 and not r.tStop then r.v300 = st.speed end
    if not r.tStop then
        if bot.braking and not r.brakeD and d then r.brakeD, r.brakeV = d, st.speed end
        if bot.lowStop and not r.handD and d then r.handD, r.handV = d, st.speed end
        if r.wasBraking and not bot.braking and not st.stopped then r.released = r.released + 1 end
        r.wasBraking = bot.braking
        if bot.pnBackup then r.backup = true end
        local lim = DR.ArsLimit(bot.head)
        if (lim == nil or lim == 0) and not st.stopped and d and d > 0 then r.noCode = true end
    end
    if bot.lkvd and not r.tGo then r.lkvd = true end
    -- (a stand at a red signal on the approach is no stop)
    if st.stopped and not r.tStop and d and (d < 60 or p.dwell) then r.tStop, r.firstErr = now, d end
    if r.tStop and not r.tDoors and not st.stopped then r.drawUp = true end
    if bot.doorsState == "open" and not r.tDoors then r.tDoors, r.finalErr = now, d end
    if bot.doorsState == "closed" and r.tDoors and not r.tClosed then r.tClosed = now end
    if r.tClosed and not r.tGo and st.speed > 1 then r.tGo = now end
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
-- Cab change (turnback)
--------------------------------------------------------------------------------
local cvWalk = CreateConVar("dispatcher_bot_cabchange", "20", FCVAR_ARCHIVE, "Driver bot: seconds to walk to the other cab")

-- The wagon at the other end of the consist, if it has a cab the bot can drive
local tailOff
local function otherCab(c, head)
    local first, last = c.wagons[1], c.wagons[#c.wagons]
    local other = (first == head) and last or (last == head) and first or nil
    if other and other ~= head and DR.Supported(other) then return other end
end

-- Shut the cab down as a driver leaving it: train braked on the line (lap),
-- disconnect valves closed, handle 0, reverser 0, key out, ALS / ARS off
local function shutCab(head)
    return seq(head, {
        { 0.2, 0.4, function() inp(head, "KV", "ControllerSet", 0) end },
        { 0.6, 1.0, function() inp(head, "KV", "ReverserSet", 0) end },
        { 0.6, 1.0, function() inp(head, "ARS", "Set", 0) end },
        { 0.3, 0.6, function() inp(head, "ALS", "Set", 0) end },
        { 0.2, 0.4, function() inp(head, "PB", "Set", 0); inp(head, "KVT", "Set", 0) end },
        { 0.6, 1.0, function() inp(head, "DriverValveDisconnect", "Set", 0) end },
        { 0.3, 0.5, function() inp(head, "DriverValveBLDisconnect", "Set", 0) end },
        { 0.3, 0.5, function() inp(head, "DriverValveTLDisconnect", "Set", 0) end },
        { 0.6, 1.0, function() if head.OnButtonPress then pcall(head.OnButtonPress, head, "KVWrenchNone") end end },
    })
end

-- A cab nobody drives from: its saloon lights, БПСН and МК switches off
function tailOff(cab)
    seq(cab, {
        { 0.1, 0.3, function() inp(cab, "L_1", "Set", 0) end },
        { 0.1, 0.3, function() inp(cab, "BPSNon", "Set", 0) end },
        { 0.1, 0.3, function() inp(cab, "VMK", "Set", 0) end },
    })
end

-- Returns true while it is turning the train (keeps the tick)
function DR.TurnBack(bot, c, st, p)
    local head = bot.head
    local other = otherCab(c, head)
    if not other then return false end
    local t = bot.turn
    -- a player at the controls of the other cab: the train is theirs (do not
    -- walk in on them)
    local od = IsValid(other.DriverSeat) and other.DriverSeat:GetDriver()
    if IsValid(od) and od:IsPlayer() then
        say(bot.cid, "Машинист: во второй кабине машинист — передаю управление.")
        DR.Log(bot, "turnback: a player in the other cab, handed over")
        DR.Stop(head, true)
        return true
    end
    if not t then
        if not st.stopped or st.doors.left or st.doors.right then return true end
        bot.turn = { step = "brake", t = CurTime(), at = Line.GetMemory(c).arrived }
        seq(head, {
            { 1.0, 2.0, function() inp(head, "L_1", "Set", 0) end },
            { 0.5, 0.9, function() inp(head, "VMK", "Set", 0) end },
            { 0.4, 0.8, function() inp(head, "BPSNon", "Set", 0) end },
        })
        bot.lightsOff = true
        DR.Log(bot, "turnback: БПСН and МК off")
        say(bot.cid, Format("Машинист: на %s, меняю кабину.", p.platform and p.platform.title or "конечной"))
        DR.Log(bot, "turnback: braking on the line before leaving the cab")
        return true
    end
    local now = CurTime()
    if t.step == "brake" then
        -- brake on the line, then lap, so the train stays braked meanwhile
        setKV(bot, 0, true)
        pneu(bot, 3)
        local tm = head.Pneumatic and head.Pneumatic.BrakeLinePressure or 5
        if tm <= PN_TARGET[3] + 0.15 or now - t.t > 12 then
            if head:GetNW2Int("Crane", 1) ~= 2 then inp(head, "Pneumatic", "BrakeSet", 3) end
            t.step, t.t = "walk", now + shutCab(head)   -- the walk starts once the cab is shut
            DR.Log(bot, Format("turnback: cab shut (line %.1f), walking %d s to wagon %d", tm, cvWalk:GetInt(), other:EntIndex()))
        end
        return true
    elseif t.step == "walk" then
        if now - t.t < math.max(cvWalk:GetFloat(), 2) then return true end
        -- take the other cab
        DR.Bots[head] = nil
        head.DispatcherBot = nil
        bot.head = other
        DR.Bots[other] = bot
        other.DispatcherBot = true
        bot.kv, bot.kvT, bot.kvSent, bot.valvePos, bot.pneuOn = nil, 0, 0, nil, nil
        bot.braking, bot.leaving, bot.doorsFor, bot.doorsState = nil, nil, nil, nil
        -- the line was lapped on purpose (train braked): counts as charged
        bot.tmCharged, bot.lkvd, bot.kvtOn, bot.vbdTried, bot.emerg = true, false, false, nil, nil
        bot.turnedAt, bot.turn, bot.seatWas = t.at, nil, nil
        timer.Simple(0.6, function() if IsValid(other) then inp(other, "L_1", "Set", 0) end end)   -- dark until it leaves
        bot.startAt = CurTime() + prepare(other) + rnd(0.5, 1.2)
        bot.pbUntil = bot.startAt + 3   -- prepare() pressed the pedal with ARS on: keep it
        say(bot.cid, "Машинист: принял кабину, готовлюсь к отправлению.")
        DR.Log(bot, "turnback: took the cab of wagon " .. other:EntIndex())
        return true
    end
    return true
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
    bot.tmCharged, bot.chargeSaid, bot.vbdTried = nil, nil, nil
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
