--------------------------------------------------------------------------------
-- Driver bot: the plan — where to stop next, when to leave (the timetable side
-- of it is Schedule.Position)
--------------------------------------------------------------------------------
local Line = Dispatcher.Line
local S = Dispatcher.Schedule
local DR = Dispatcher.Driver
local P = DR._   -- the driver's internals shared between its files (see driver.lua)
-- (from the other files of the driver)
local DWELL = P.DWELL
local function say(...) return P.say(...) end

local DWELL_TURN  = 50     -- s at the last platform before a turnback dead end

--------------------------------------------------------------------------------
-- The plan: where to stop next, when to leave
--------------------------------------------------------------------------------
-- { platform, stop = true|false, limit } for the run ahead, and for a train
-- standing at a stop: { dwell = true, platform, dep (Line time) | nil = end of the trip }
local function plan(bot, c, st)
    -- where the train is against its timetable: the schedule says (S.Position);
    -- here only what the bot does about it
    local pos = S.Position(c, st)
    local mem = Line.GetMemory(c)
    -- cabs changed since the arrival here? By this bot (turnedAt), or before it
    -- was started: it drives from another cab than the one that arrived (a second
    -- !бот in the dead end changed cabs again, away from the exit signal)
    local turned = mem.arrived and (bot.turnedAt == mem.arrived
        or IsValid(mem.arrivedHead) and mem.arrivedHead ~= bot.head) or false
    -- the shift is over: stand and hand over (in the Заря dead end it changed
    -- cabs as for a turnback and was getting ready to drive on without a
    -- timetable — with a player sitting in the cab it shut)
    if pos.state == "finished" and st.stopped then
        return { dwell = true, platform = mem.arrived or st.stop, shiftOver = true }
    end
    if pos.trip then
        local trip, cur = pos.trip, pos.cur
        -- standing in a dead end the timetable does not list (the dispatcher
        -- sent it there to turn): change cabs, then out once the signal opens
        if mem.arrived and mem.arrived.siding and cur.platform ~= mem.arrived then
            if not turned then return { dwell = true, platform = mem.arrived } end
            return { dwell = true, platform = mem.arrived, dep = Line.Now(), free = true }
        end
        if pos.state == "atStop" then
            local nn = trip.stops[(trip.cur or 1) + 1]
            return { dwell = true, platform = cur.platform, dep = pos.dep,
                turnAhead = nn and nn.platform and (nn.platform.siding or nn.platform.depot) and true or nil,
                -- a dead end on the timetable: change cabs there, then leave at its
                -- departure (put there facing out: no cab change)
                reverse = cur.platform.siding and not pos.inStart and not turned or nil }
        end
        if pos.state == "toStop" and cur.dep then
            -- standing at the end of the last trip, the next one starts the other
            -- way (opposite platform, a dead end behind): that needs a cab change
            if mem.arrived and not turned and (cur.platform == Line.OppositePlatform(mem.arrived) or cur.reverse
                or (cur.platform.siding and cur.platform.reverseIn)) then
                return { dwell = true, platform = mem.arrived }
            end
            -- not standing at it (yet): drive there first
            return { platform = cur.platform, stop = true }
        end
        local nxt = pos.next
        if nxt and not pos.nextNewTrip then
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
        if nxt and pos.state == "running" then return { platform = nxt.platform, stop = true } end
        return { platform = cur.platform, stop = true, last = true }
    end
    -- no timetable: every platform ahead; in a turnback dead end / the depot
    -- the run is over (it needs a cab change): hand over
    if bot.startedAt == nil then bot.startedAt, bot.startArrived = Line.Now(), mem.arrived or false end
    if mem.arrived and (mem.arrived.siding or mem.arrived.depot) then
        -- taken over while standing there (the cab already changed): drive out
        -- once the exit signal opens; arrived there under the bot: hand over
        if bot.startArrived == mem.arrived or turned then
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

P.plan = plan
