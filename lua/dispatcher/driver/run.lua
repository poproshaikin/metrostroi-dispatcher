--------------------------------------------------------------------------------
-- Driver bot: driving — speed under the code, signals, the braking curve and
-- the two-stage stop at the mark
--------------------------------------------------------------------------------
local Line = Dispatcher.Line
local S = Dispatcher.Schedule
local DR = Dispatcher.Driver
local P = DR._   -- the driver's internals shared between its files (see driver.lua)
-- (from the other files of the driver)
local TICK = P.TICK
local TURNOUT_SPEED = P.TURNOUT_SPEED
local function hold(...) return P.hold(...) end
local function pneu(...) return P.pneu(...) end
local function say(...) return P.say(...) end
local function setKV(...) return P.setKV(...) end

local DECEL       = 0.55   -- m/s², the braking curve planned to the stop mark
local ARS_MARGIN  = 4      -- km/h under the ARS code
local NO_ARS_CAP  = 40     -- km/h when the cab receives no ARS at all
local OCH_SPEED   = 18     -- km/h under ОЧ after the stand ARS wants (it allows 20 with the pedal)
local STOP_OK     = 2.5    -- m: close enough to the mark to open the doors
local CREEP_FAR = 25         -- m: farther than this, draw up through ARS's 4.5-6 km/h dead band on X2
local CREEP_MAX = 3.0        -- km/h: closer, crawl under the dead band
local BRAKE_LAG   = 2.5    -- s for the brake to come in after the handle moves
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

-- The nearest light signal ahead (not ARS-only) when it shows red (also КЖ):
-- distance to it and its name. An invitation signal (white) lets the train by.
local function redSignalAhead(st, maxDist)
    local R = Dispatcher.Routes   -- (was an unset global: closed signals were never seen)
    if not (R and R.SignalsAhead) then return nil end
    for _, it in ipairs(R.SignalsAhead(st, maxDist, true)) do
        local e = it.S.ent
        if it.dist > 3 and IsValid(e) and Dispatcher.Track.IsLight(e) then
            if Dispatcher.Track.ShowsRed(e) and not Dispatcher.Track.InvitationOn(e) then return it.dist, it.S.name end
            return nil
        end
    end
end
DR.RedSignalAhead = redSignalAhead

local SIGNAL_GAP = 6   -- m short of a closed signal
local INVITE_SPEED = 20   -- km/h past an invitation (white) signal, until the next signal
local ASK_AFTER  = 60     -- s standing under "0" / at a closed signal before asking for !пс
local ASK_AGAIN  = 60     -- s between asks while refused

-- The dispatcher's permission for this train now (!пс), and how far it reaches
-- ahead on this path (m; nil: anywhere it is, as for an invitation signal)
local function permission(bot, st)
    local I = Dispatcher.Invite
    local A = I and I.Active and I.Active[bot.cid]
    if not A then return end
    if st.path == A.path and A.endX then return A, (A.endX - st.x) * A.dir end
    return A
end

-- Standing under "0" or at a closed signal: after a while ask the dispatcher,
-- as a driver would (!пс). It judges as for a player: a train ahead, a route
-- not set — no.
local function askInvite(bot, st)
    local I = Dispatcher.Invite
    if not (I and I.Request) then return end
    bot.stuckT = bot.stuckT or CurTime()
    if CurTime() - bot.stuckT < ASK_AFTER or (bot.askedT and CurTime() - bot.askedT < ASK_AGAIN) then return end
    bot.askedT = CurTime()
    local c = Line.GetConsist(bot.cid)
    if not c then return end
    say(bot.cid, "Машинист: прошу разрешение ДЦХ (!пс).")
    local ok = I.Request(c, st)
    DR.Log(bot, "asked for !пс: " .. (ok and "given" or "refused"))
end

-- A switch thrown to its diverging track ahead (within `ahead` m) or under the
-- train (within `behind` m back): the train takes the turnout. It went over
-- one at 28 km/h out of a platform and derailed.
local function turnoutNear(st, ahead, behind)
    local G = Dispatcher.Graph
    if not (G and G.SwitchPoints) or not st.onTrack then return end
    local s = st.dirPlus and 1 or -1
    for _, sw in ipairs(Dispatcher.Track.Switches()) do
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
        if it.dist > -2 and IsValid(e) and Dispatcher.Track.IsLight(e) then
            if Dispatcher.Track.InvitationOn(e) then return it.dist end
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
    -- moving under "0" with the dispatcher's leave (!пс): at most 20 with the
    -- pedal (held all the time), within what it allows
    local permit, permitLeft = permission(bot, st)
    if lim == 0 and permit and (not permitLeft or permitLeft > 0) then lim, why = INVITE_SPEED, "разрешение ДЦХ" end
    if not st.stopped then bot.stuckT = nil end
    if lim == 0 then
        -- stop indication: brake to a stand and wait for a code (or leave)
        if st.stopped then hold(bot) askInvite(bot, st) else setKV(bot, v > 20 and -3 or -2, true) end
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
    if inv or bot.inviteLeft or permit then vmax = math.min(vmax, INVITE_SPEED - 3) end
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
    -- a closed signal inside what the dispatcher allowed (!пс) is passed
    if sd and permit and permitLeft and sd < permitLeft then sd, sname = nil, nil end
    if sd and st.stopped and sd < 60 then askInvite(bot, st) end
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

P.redSignalAhead = redSignalAhead
P.turnoutNear = turnoutNear
P.run = run
