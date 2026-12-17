--------------------------------------------------------------------------------
-- Driver bot: the cab — log, inputs (controller, valve, buttons), ARS code,
-- which side the platform is on
--------------------------------------------------------------------------------
local Line = Dispatcher.Line
local S = Dispatcher.Schedule
local DR = Dispatcher.Driver
local P = DR._   -- the driver's internals shared between its files (see driver.lua)
-- (from the other files of the driver)
local PN_TARGET = P.PN_TARGET

local KV_MIN_HOLD = 0.8    -- s between controller moves (except a sharp brake)

local function say(cid, text) Dispatcher.Comms.Say(cid, text) end

-- Log to the server console (console.log): events, and with dispatcher_bot_log 1
-- a state line per bot every second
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

-- ARS switched on, but the EPK not armed? ARS arms it only at the moment it is
-- switched on (with the reverser forward already); after that the open EPK vents
-- the brake line for good. A train spawned "fully started" stands like that.
local function epkDown(head)
    local ars = head.ALS_ARS
    return istable(ars) and ars.EPK ~= nil and (tonumber(ars.EPK) or 0) < 0.5
        and istable(head.ARS) and (head.ARS.Value or 0) > 0.5
end

-- Make the cab ready: controller key in, reverser forward, brake valve
-- connected and in the running position, ALS / ARS on, vigilance pedal held.
-- Returns how long it takes.
local function prepare(head)
    return seq(head, {
        { 0.2, 0.4, function() if head.OnButtonPress and (head.KVWrenchMode or 0) == 0 then pcall(head.OnButtonPress, head, "KVWrenchKV") end
                               inp(head, "KV", "ControllerSet", 0)
                               -- off now, on again below (4+ s later, reverser forward): arms the EPK
                               if epkDown(head) then inp(head, "ARS", "Set", 0) end end },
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

local function cabSign(head) return Line.CabSign(head) end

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

P.say = say
P.inp = inp
P.rnd = rnd
P.seq = seq
P.press = press
P.prepare = prepare
P.pneu = pneu
P.setKV = setKV
P.stateLine = stateLine
P.platformOnCabLeft = platformOnCabLeft
P.cvLog = cvLog
