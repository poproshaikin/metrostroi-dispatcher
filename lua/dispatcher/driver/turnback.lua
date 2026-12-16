--------------------------------------------------------------------------------
-- Driver bot: changing cabs (turnback)
--------------------------------------------------------------------------------
local Line = Dispatcher.Line
local S = Dispatcher.Schedule
local DR = Dispatcher.Driver
local P = DR._   -- the driver's internals shared between its files (see driver.lua)
-- (from the other files of the driver)
local PN_TARGET = P.PN_TARGET
local function inp(...) return P.inp(...) end
local function pneu(...) return P.pneu(...) end
local function prepare(...) return P.prepare(...) end
local function rnd(...) return P.rnd(...) end
local function say(...) return P.say(...) end
local function seq(...) return P.seq(...) end
local function setKV(...) return P.setKV(...) end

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

P.tailOff = tailOff
P.otherCab = otherCab
