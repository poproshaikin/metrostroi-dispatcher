--------------------------------------------------------------------------------
-- Driver bot: holding the train, and what ARS / the overload relay demand
--------------------------------------------------------------------------------
local Line = Dispatcher.Line
local S = Dispatcher.Schedule
local DR = Dispatcher.Driver
local P = DR._   -- the driver's internals shared between its files (see driver.lua)
-- (from the other files of the driver)
local function inp(...) return P.inp(...) end
local function pneu(...) return P.pneu(...) end
local function rnd(...) return P.rnd(...) end
local function say(...) return P.say(...) end
local function setKV(...) return P.setKV(...) end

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

-- Charging the brake line, but it does not fill although the train line has the
-- air for it: something vents it (an EPK that is not armed)
local CHARGE_STUCK = 10   -- s
local function chargeStuck(bot, tm, pn)
    local w, now = bot.charge, CurTime()
    if not w or tm > w.tm + 0.1 or (pn.TrainLinePressure or 0) < tm + 1 then
        bot.charge = { tm = w and math.max(w.tm, tm) or tm, t = now }
        return false
    end
    return now - w.t > CHARGE_STUCK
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
        if not (tm and chargeStuck(bot, tm, pn)) then return true end
        bot.emerg = {}
        say(bot.cid, "Машинист: магистраль не заряжается, перезапускаю АРС.")
        DR.Log(bot, Format("brake line does not charge (%.1f): recovery", tm))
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
        -- once more from the start, or give up after three
        local function again()
            e.tries = (e.tries or 1) + 1
            if e.tries > 3 then
                say(bot.cid, "Машинист: не могу восстановить ЭПК, передаю управление.")
                DR.Log(bot, "recovery failed, handing over")
                DR.Stop(head, true)
                return
            end
            e.step = "stop"
        end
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
            e.step, e.t, e.opened, bot.charge = "arsoff", now, nil, nil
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
            elseif tm and chargeStuck(bot, tm, pn) then
                DR.Log(bot, Format("recovery: the line does not charge (%.1f)", tm))
                again()
            end
        elseif e.step == "check" and now - e.t > 4 then
            if tm and tm >= 4.6 and not (head.UAVAC and (head.UAVAC.Value or 1) < 0.5) then
                bot.emerg = nil
                if e.autostop and istable(head.UAVA) then inp(head, "UAVA", "Set", 0) end   -- УАВА back off
                say(bot.cid, "Машинист: восстановил, продолжаю.")
                DR.Log(bot, "recovered")
                return false
            end
            again()   -- the line fell again
        end
        return true
    end
    if wantKVT ~= (bot.kvtOn or false) then inp(head, "KVT", "Set", wantKVT and 1 or 0); bot.kvtOn = wantKVT end
    return false
end

P.hold = hold
P.rpGuard = rpGuard
P.arsGuard = arsGuard
