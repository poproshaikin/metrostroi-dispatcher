--------------------------------------------------------------------------------
-- Dispatcher.Routes — setting routes at route signals (switches + opening).
--
-- Automatic: when a train with a driver comes within AUTO_DIST of a route
-- signal ahead, the dispatcher picks the route:
--   with a timetable: the one leading to the path of the next planned stop
--                     (platform, turnback dead end, depot link, crossover)
--   without:          leaves it if the switches already form one of the signal's
--                     routes (someone set it by hand), else the straight one
-- and sets it once per approach. Manual: !маршрут [номер | название | куда].
--
-- Safety: a switch with a train on or next to it is never thrown; switches set
-- for one train are reserved for it until it has passed, another train's route
-- that needs them differently waits.
--------------------------------------------------------------------------------
local Line, G = Dispatcher.Line, Dispatcher.Graph
local R = Dispatcher.Routes or {}
Dispatcher.Routes = R

local cvAuto = CreateConVar("dispatcher_autoroutes", "1", FCVAR_ARCHIVE, "Set routes at route signals automatically")

local U2M = Dispatcher.Line.U2M
local AUTO_DIST     = 800   -- m: route signal this close ahead -> set the route (ARS codes drop a block before it)
local ASK_DIST      = 900   -- m: !маршрут looks this far ahead
local SWITCH_BUSY   = 25    -- m: a car this close to a switch blocks throwing it
local RESERVE_AFTER = 150   -- m: a reservation is released once the train is this far past the signal

R.Reserved = R.Reserved or {}   -- [switchName] = { cid, pos ("main"|"alt"), sig }
R.Done = R.Done or {}           -- [cid] = { [signal] = true }: routes already set on this approach
R.DoneKey = R.DoneKey or {}     -- [cid] = key of the next stop R.Done was made for
R.DoneRoute = R.DoneRoute or {} -- [cid] = { [signal] = { r, t } }: the planned route set there, and when

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------
local function isRouteSignal(S)
    if #S.routes > 1 then return true end
    local r = S.routes[1]
    return r and (r.manual or next(r.switches) ~= nil)
end

local function switchPos(name) return Dispatcher.Track.SwitchPos(name) end

-- Is a car on the switch? Along the track, on every path the switch joins
-- (the host at the join, the branch at its end): not world distance, so a train
-- on a parallel track or on another level does not count.
-- forCid: the train the route is for. Its own cars only count when they stand
-- ON the switch (OWN_ON m), not merely near it: a train in a short dead end has
-- its tail within SWITCH_BUSY of the throat it is about to leave by.
local OWN_ON = 3
local function switchOccupied(sw, forCid)
    if not forCid then return G.SwitchOccupied(sw, SWITCH_BUSY) ~= nil end
    if G.SwitchOccupied(sw, SWITCH_BUSY, forCid) then return true end
    for _, p in ipairs(G.SwitchPoints(sw)) do
        for _, s in ipairs(Line.CarSpans()) do
            if s.cid == forCid and s.path == p.path and s.hi >= p.x - OWN_ON and s.lo <= p.x + OWN_ON then return true end
        end
    end
    return false
end

-- Does the route already stand (switches in place, a manual route opened)?
function R.IsSet(S, r)
    for name, want in pairs(r.switches) do
        if switchPos(name) ~= want then return false end
    end
    if r.manual then
        local raw = S.ent.Routes and S.ent.Routes[r.index]
        if not (raw and raw.IsOpened) then return false end
    end
    return true
end

-- A route with no signal after it ("X"): the data does not say where it goes
-- (a stub where the map ends, a wrong-direction exit, an unsignalled depot track).
-- Never chosen automatically; a map config can name the ones that lead somewhere.
-- Exception: r.depot, routes the map config lists in depotRoutes (into the depot).
local function noSignal(r) return not r.target and r.next == "X" and not r.depot end

-- Metrostroi's fallback route of a signal: no next signal and no switches. Its
-- switch check always passes, later routes override it; it is the "closed" state.
local function isFallback(r) return r.closed or (r.next == nil or r.next == "") and next(r.switches) == nil and not r.manual end

-- What is the route's target path (where the train ends up)
local function targetPath(S, r)
    if r.target then return r.target.path end
    return S.path   -- "*": on to the line, stays on this path
end

-- Name of what lies at x on path P: a siding (only near its end mark) or the
-- nearest platform. The same path can hold a platform here and a dead end at the
-- other end of the line (path #1: Некрасовка … Нижегородская т3).
-- dir (+1/-1, optional): the way a train runs there (the target signal's). Then
-- only what lies ahead that way counts: ZRGL1 stands 105 m from Заря т3 but
-- faces the platform, so its route leads to Заря путь I, not into т3.
local function placeAt(P, x, dir) return Line.PlaceName(P.id, x, dir, P.kind == "depotlink") end

local function describeTarget(S, r)
    if r.target then
        local where, isSiding = placeAt(r.target.path, r.target.x, r.target.dir)
        return (isSiding and "в " or "на ") .. where .. ", до светофора " .. (r.target.name or "?")
    end
    if r.depot then return "в депо (без светофора)" end
    if noSignal(r) then return "без светофора впереди" end
    -- "*": on along this path, to the next platform in the signal's direction
    local best, bestD
    for _, pl in ipairs(S.path.platforms) do
        local d = ((pl.xEnd or 0) - S.x) * S.dir
        if not pl.siding and d > 0 and (not bestD or d < bestD) then best, bestD = pl, d end
    end
    -- a dead end on this same path that comes first (Нижегородская т3 lies on path #1)
    for _, sd in ipairs(Line.GetSidings()) do
        local d = sd.path and sd.path == S.path.raw and sd.xEnd and (sd.xEnd - S.x) * S.dir
        if d and d > 0 and d < 1000 and (not bestD or d < bestD) then return "в " .. sd.name end
    end
    if best then return "на " .. best.station.name .. " (путь " .. (best.index or "?") .. ")" end
    return "дальше по пути #" .. S.path.id
end

--------------------------------------------------------------------------------
-- Setting a route
--------------------------------------------------------------------------------
-- Hold the switches of a route that stands already for train cid (those nobody
-- holds yet). Returns the switch another train's route needs the other way.
function R.Hold(S, r, cid)
    for name, want in pairs(r.switches) do
        local res = R.Reserved[name]
        if res and res.cid ~= cid and res.pos ~= want then return name end
    end
    for name, want in pairs(r.switches) do
        local res = R.Reserved[name]
        if not res or res.pending then R.Reserved[name] = { cid = cid, pos = want, sig = S, key = R.DoneKey[cid] } end
    end
end

-- The route is for this train: a signal closed by hand would stay red
local function reopen(S, cid)
    if Dispatcher.Track.ReopenSignal(S.ent) and cid then
        Dispatcher.Comms.Say(cid, Format("Светофор %s был закрыт вручную, открываю.", S.name or "?"))
    end
end

-- Returns true, or false + reason
-- loose: only a guess for a train without a plan: a route that stands already is
-- not held for it, a signal closed by hand is left closed
function R.Set(S, r, cid, loose)
    if R.IsSet(S, r) then
        if loose then return true end
        -- standing already (left by the train before): held all the same, or the
        -- next route took its switches and this train waited at the red forever
        local busy = cid and R.Hold(S, r, cid)
        if busy then return false, "стрелка " .. busy .. " занята маршрутом другого поезда" end
        reopen(S, cid)
        return true
    end
    for name, want in pairs(r.switches) do
        local cur, sw = switchPos(name)
        if not sw then return false, "нет стрелки " .. name end
        if cur ~= want then
            local res = R.Reserved[name]
            if res and res.cid ~= cid and res.pos ~= want then return false, "стрелка " .. name .. " занята маршрутом другого поезда" end
            -- held for this same train by another signal's route it has not passed
            -- yet: that is the way it is already on (Перловская: PL2 of PL10M,
            -- wanted the other way by RC42A behind it)
            if res and res.cid == cid and not res.pending and res.sig and res.sig ~= S then
                -- ...unless the train is already past that signal and now asks the
                -- next one: the old route is behind it (it stood at a platform
                -- within RESERVE_AFTER of the signal it passed and waited forever)
                local c0 = cid and Line.GetConsist(cid)
                local st0 = c0 and Line.GetState(c0)
                local past = st0 and st0.onTrack and st0.path == res.sig.path.raw and (st0.x - res.sig.x) * res.sig.dir > 0
                    and S.path.raw == st0.path and (S.x - st0.x) * S.dir >= -3
                if past then
                    R.Reserved[name] = nil
                else
                    return false, "стрелка " .. name .. " стоит по маршруту светофора " .. (res.sig.name or "?")
                end
            end
            if switchOccupied(sw, cid) then return false, "на стрелке " .. name .. " стоит поезд" end
            -- a switch between the train and this signal: the train runs over it
            -- before it gets here, it is on its way already — never throw it
            local c = cid and Line.GetConsist(cid)
            local st = c and Line.GetState(c)
            if st and st.onTrack then
                local d = st.dirPlus and 1 or -1
                for _, p in ipairs(G.SwitchPoints(sw)) do
                    if p.path == st.path and (p.x - st.x) * d >= -3 and S.path.raw == st.path and (S.x - p.x) * d >= 0 then
                        return false, "стрелка " .. name .. " уже на пути поезда, перед светофором"
                    end
                end
            end
            -- a train already past the signal, short of the switch: never throw
            -- it in front of that train (it would run onto the other track)
            for _, p in ipairs(G.SwitchPoints(sw)) do
                if p.path == S.path.raw and (p.x - S.x) * S.dir > 0 then
                    local lo, hi = math.min(S.x, p.x), math.max(S.x, p.x)
                    if Line.CarOn(p.path, lo, hi) then
                        return false, "между светофором и стрелкой " .. name .. " уже поезд"
                    end
                end
            end
        end
    end
    -- (Track.OpenRoute closes the signal's other manual route first)
    local ent = S.ent
    -- reserve first: the switches this throws must not look like "thrown by
    -- someone else" to the watch below
    local before = {}
    for name, want in pairs(r.switches) do
        before[name] = R.Reserved[name]
        R.Reserved[name] = { cid = cid, pos = want, sig = S, key = R.DoneKey[cid] }
    end
    local ok = Dispatcher.Track.OpenRoute(ent, r.index)
    if not ok then
        for name, old in pairs(before) do R.Reserved[name] = old end
        for name in pairs(r.switches) do if not before[name] then R.Reserved[name] = nil end end
        return false, "светофор не принял маршрут"
    end
    -- (a route opened by a signal is no command for a switch: one left alone for
    -- 20 s would go back to "+" at once)
    for name, want in pairs(r.switches) do
        local _, sw = switchPos(name)
        if sw and want == "alt" then Dispatcher.Track.HoldSwitch(sw) end
    end
    if not loose then reopen(S, cid) end
    hook.Run("Dispatcher_RouteSet", cid, S, r)
    return true
end

-- Release reservations of trains that have passed their signal
timer.Create("Dispatcher_RouteRelease", 1, 0, function()
    for name, res in pairs(R.Reserved) do
        local c = Line.GetConsist(res.cid)
        if res.pending then
            -- held ahead for a planned chain: until the train sets it, gives up the
            -- chain (R.DropPending), disappears, or a few minutes pass
            if not c or CurTime() > res.expires then R.Reserved[name] = nil end
            continue
        end
        local st = c and Line.GetState(c)
        local passed = not st or not st.onTrack or (st.path == res.sig.path.raw and (st.x - res.sig.x) * res.sig.dir > RESERVE_AFTER)
            or (st.path ~= res.sig.path.raw)
        if passed then R.Reserved[name] = nil end
    end
end)

-- Metrostroi throws a switch set to "-" back to "+" 20 s after it was last
-- commanded, unless its own track check sees a train on it. A route opened by a
-- signal does not even count as a command, and the check misses cars on the
-- branch side: a long slow train (a rescue pulling a dead one at 5 km/h) gets the
-- switch thrown under its middle cars and derails. Keep every "-" switch with a
-- car near it from returning, and every one held by a route until its train is through.
timer.Create("Dispatcher_SwitchHold", 0.5, 0, function()
    local Track = Dispatcher.Track
    for _, sw in ipairs(Track.Switches()) do
        if Track.IsAlt(sw) then
            local res = sw.Name and R.Reserved[sw.Name]
            if res and not res.pending and res.pos == "alt" or switchOccupied(sw) then Track.HoldSwitch(sw) end
        end
    end
end)

-- A switch that moved with a car on it: say so in the console (diagnostics)
hook.Add("MetrostroiChangedSwitch", "Dispatcher_SwitchWatch", function(sw, alt)
    if not IsValid(sw) then return end
    if switchOccupied(sw) then
        MsgC(Color(255, 120, 80), Format("[Dispatcher] Стрелка %s переведена на %s под поездом!\n", sw.Name or "?", alt and "-" or "+"))
    end
    -- a switch of a route set for a train, thrown the other way by someone else
    -- (the map's automatic turnover, a station panel, another player): the route
    -- is broken — tell the driver at once, and let the dispatcher decide again
    local name = sw.Name
    local res = name and R.Reserved[name]
    local pos = alt and "alt" or "main"
    if res and not res.pending and res.pos ~= pos then
        R.Reserved[name] = nil
        if R.Done[res.cid] and res.sig then R.Done[res.cid][res.sig] = nil end
        Dispatcher.Comms.Say(res.cid, Format("Стой! Стрелка %s переведена не диспетчером (%s), маршрут светофора %s разобран. Без нового маршрута его не проезжать.",
            name, alt and "в минус" or "в плюс", res.sig and res.sig.name or "?"))
    end
end)

--------------------------------------------------------------------------------
-- The map's own automation that throws switches by itself (a station's
-- automatic turnover: trigger_multiple entities firing the switches when a train
-- passes). It fights the dispatcher's routes, so with dispatcher_station_auto 0
-- (default) the entities the map config lists in stationAutomation are disabled
-- a few seconds after map start (after the map's logic_auto turned them on);
-- 1 enables them again. A station panel button may switch them back on.
--------------------------------------------------------------------------------
local cvStationAuto = CreateConVar("dispatcher_station_auto", "0", FCVAR_ARCHIVE,
    "0: disable the map's own automatic turnover (map config stationAutomation) so only the dispatcher sets routes; 1: leave it on")

function R.ApplyStationAuto()
    local cfg = Dispatcher.MapConfig or {}
    local list = cfg.stationAutomation or {}
    local on = cvStationAuto:GetBool() or not Dispatcher.IsOn()   -- off: the map runs its own
    local n, seen = 0, {}
    local function fire(e)
        if seen[e] then return end
        seen[e] = true
        e:Fire(on and "Enable" or "Disable")
        n = n + 1
    end
    for _, name in ipairs(list) do
        for _, e in ipairs(ents.FindByName(name)) do fire(e) end
    end
    -- and every trigger whose name matches the config's pattern (a list by name
    -- misses dead ends: one station's triggers stayed on)
    if cfg.stationAutomationPattern then
        for _, e in ipairs(ents.FindByClass("trigger_multiple")) do
            if (e:GetName() or ""):match(cfg.stationAutomationPattern) then fire(e) end
        end
    end
    if n > 0 then print(Format("[Dispatcher] Map automation (%d entities): %s", n, on and "on" or "off")) end
end
hook.Add("InitPostEntity", "Dispatcher_StationAuto", function() timer.Simple(5, R.ApplyStationAuto) end)
timer.Simple(5, R.ApplyStationAuto)   -- after a reload
cvars.AddChangeCallback("dispatcher_station_auto", function() R.ApplyStationAuto() end, "Dispatcher_StationAuto")

--------------------------------------------------------------------------------
-- Choosing a route
--------------------------------------------------------------------------------
-- Route signals ahead of a train state, nearest first: { {S, dist}, ... }
function R.SignalsAhead(st, maxDist, any)   -- any: every signal, not only route ones
    local g = G.Get()
    if not g or not st or not st.onTrack then return {} end
    local P = g.paths[st.path.id]
    if not P then return {} end
    local s = st.dirPlus and 1 or -1
    local list = {}
    for _, S in ipairs(P.signals) do
        local d = (S.x - st.x) * s
        if S.dir == s and d > -5 and d < maxDist and (any or isRouteSignal(S)) then list[#list + 1] = { S = S, dist = d } end
    end
    table.sort(list, function(a, b) return a.dist < b.dist end)
    return list
end

-- The exit signal of the depot canal the train stands on: canals are not in the
-- track data, so nothing is "ahead" of a train standing there. Map config
-- depotExitSignals[track] names it, else the signal "D<track>" (Чапаевская: D5
-- at the gate of canal 5).
function R.DepotExitSignal(consist)
    local D = Dispatcher.Depot
    local ds = D and consist and D.State(consist)
    if not ds or not ds.track then return end
    local g = G.Get()
    if not g then return end
    local name = ((Dispatcher.MapConfig or {}).depotExitSignals or {})[ds.track.name] or ("D" .. ds.track.name)
    for _, S in ipairs(g.signals) do
        if S.name == name then return S end
    end
end

-- Path the timetable wants next (nil if no timetable)
-- (the schedule says which stop is next: S.Position — a stop already passed or
-- missed is no goal any more)
local function plannedPath(consist)
    local pos = Dispatcher.Schedule.Position(consist)
    if not pos.trip then return end
    local nxt = pos.next
    if not nxt then return end
    local pl = nxt.platform
    if pl.depot then return "depot", pl end
    -- out of a dead end left onto its platform from the far end: the train
    -- reaches that platform running against its direction (3rd value)
    local cur = pos.cur
    local rev = cur and cur.platform.siding and (cur.outReversed or cur.platform.reverseOut) and pl == cur.platform.opposite or nil
    return pl.path and pl.path.id, pl, rev
end

--------------------------------------------------------------------------------
-- Planning: the whole chain of routes from the train to its next stop
--
-- Dijkstra over the track graph, signal by signal, the way the train will have
-- to go: at each state (path, x, direction) the train obeys the nearest route
-- signal ahead; each of its routes is an edge to where that route leads:
--   to a named next signal (r.target, also over ladders missing from the track
--   data, as at Заря), or for "*" along the path, onto a branch at a join whose
--   switch the route sets to "-", and on over a branch end into its host path.
-- Cost: metres, x PLAN_WRONG against the path's normal direction, + a little per
-- switch in "-" (the straighter of two equal ways). Same search shape as
-- Rescue.Plan, without cab changes (a trip changes cabs only at stops).
--------------------------------------------------------------------------------
local PLAN_RANGE = 8000   -- m of track to search
local STOP_OVERRUN_M = 15  -- m past a stop mark still "stopped at it"
local PLAN_WRONG = 2
local PLAN_ALT   = 5      -- m per switch in "-"

-- Where a "*" route of S leads: the state after it (graph path, x, dir)
local function followStar(S, r)
    local P, x, d = S.path, S.x, S.dir
    for _ = 1, 4 do
        local J, jd, viaEnd
        -- a join ahead that diverges our way, its switch set to "-" by the route
        for _, j in ipairs(P.junctions) do
            local dd = (j.hostX - x) * d
            if dd > 0 and dd < 800 and j.facing == d and j.switchName and r.switches[j.switchName] == "alt"
                and (not jd or dd < jd) then J, jd, viaEnd = j, dd, false end
        end
        -- or this path's own end ahead, joined into a host
        local e = P.ends[d > 0 and "end" or "start"]
        if e then
            local dd = ((d > 0 and P.length or 0) - x) * d
            if dd >= 0 and dd < 1500 and (not jd or dd < jd) then J, jd, viaEnd = e, dd, true end
        end
        if not J then break end
        if viaEnd then
            -- off the branch into the host: running against the way it diverges
            P, x, d = J.host, J.hostX, -J.facing
        else
            -- onto the branch, away from its joining end
            P, x, d = J.branch, J.branchX, J.branchEnd == "start" and 1 or -1
        end
    end
    return P, x, d
end

-- Goals for a planned stop: { {P, x, dir, window} } (reached when passing x
-- running dir, from window m before it). nil: not on the graph (world depot).
local function goalsFor(pl, rev)
    local g = G.Get()
    if not g or not pl then return end
    if pl.depot and not pl.xa then
        -- depot tracks off the track data: plan to the depot entry signals
        -- (map config depotRoutes) — reached facing them, their route is the
        -- way in (Заря: V2 behind т4, V1 behind т3)
        local list = {}
        for _, S in ipairs(g.signals) do
            for _, r in ipairs(S.routes) do
                if r.depot then list[#list + 1] = { P = S.path, x = S.x, dir = S.dir, window = 0 } break end
            end
        end
        return #list > 0 and list or nil
    end
    local P = pl.path and g.paths[pl.path.id]
    if not P then return end
    if pl.depot then
        local xb = pl.xa + pl.sgn * pl.length
        return { { P = P, x = pl.xa, dir = pl.sgn, window = 0 }, { P = P, x = xb, dir = -pl.sgn, window = 0 } }
    end
    if rev and not pl.siding then
        -- reached from its far end, running the other way: anywhere along it
        local xs = pl.xStart or pl.xEnd
        return { { P = P, x = xs, dir = pl.dir and -1 or 1, window = pl.length or 0 } }
    end
    return { { P = P, x = pl.xEnd, dir = pl.dir and 1 or -1, window = pl.siding and 80 or (pl.length or 0) } }
end

-- Chain { steps = { {S, r} | {rev = siding}... }, cost } from (P, x, d) to one
-- of goals, or nil. opts.reverse: the train may also change cabs in a marked
-- dead end on the way ({rev = siding} step), for a target behind a turnover.
local PLAN_REV = 300   -- m: a cab change (dead end or platform)
local FIT_CLEAR = 10   -- m between a switch / join and the train after a cab change
local DEFAULT_LEN = 100

-- Is there a switch or a join of the track graph under a train standing on graph
-- path gP with its tail at tailX and head at headX (m)? Behind the tail it must be
-- FIT_CLEAR clear; right at the head is fine (a dead end's mark stands just
-- before its far switch: Заря т3 / т4 at ZRP).
local function switchBetween(gP, tailX, headX)
    local a, b
    if tailX < headX then a, b = tailX - FIT_CLEAR, headX - 3 else a, b = headX + 3, tailX + FIT_CLEAR end
    for _, J in ipairs(gP.junctions) do if J.hostX > a and J.hostX < b then return true end end
    if gP.ends.start and 0 > a and 0 < b then return true end
    if gP.ends["end"] and gP.length > a and gP.length < b then return true end
    for _, sw in ipairs(Dispatcher.Track.Switches()) do
        for _, p in ipairs(G.SwitchPoints(sw)) do
            if p.path == gP.raw and p.x > a and p.x < b then return true end
        end
    end
    return false
end

-- Cab changes on the graph (opts.reverse): the train, head at x running d, of
-- opts.len metres, stops and changes cabs; the new head is where the tail was.
--   in a marked dead end (opts.station: only that station's) — when it fits:
--     the tail on the same path and no switch / join under the train;
--   on a platform of opts.revPlatforms (arrival / departure platform of a turnback).
function R.FindChain(P, x, d, goals, opts)
    if not P or not goals then return end
    local open, seen = { { P = P, x = x, d = d, cost = 0 } }, {}
    local guard = 0
    while #open > 0 and guard < 4000 do
        guard = guard + 1
        local bi = 1
        for i = 2, #open do if open[i].cost < open[bi].cost then bi = i end end
        local n = table.remove(open, bi)
        if n.goal then
            local steps = {}
            local cur = n.prev
            while cur do
                if cur.S then table.insert(steps, 1, { S = cur.S, r = cur.r })
                elseif cur.rev then table.insert(steps, 1, { rev = cur.rev }) end
                cur = cur.prev
            end
            return { steps = steps, cost = n.cost }
        end
        local key = n.P.id .. ":" .. n.d .. ":" .. math.floor(n.x / 5)
        if seen[key] or n.cost > PLAN_RANGE * PLAN_WRONG then continue end
        seen[key] = true
        local nd = G.NormalDir(n.P)
        local w = (nd == nil or nd == n.d) and 1 or PLAN_WRONG

        -- the route signal the train meets next here
        local S, sd
        for _, s in ipairs(n.P.signals) do
            local dd = (s.x - n.x) * n.d
            if s.dir == n.d and dd > -1 and isRouteSignal(s) and (not sd or dd < sd) then S, sd = s, dd end
        end
        -- a cab change before it
        if opts and opts.reverse then
            local L = opts.len or DEFAULT_LEN
            local function reverseAt(place, headX, gd, extra)
                open[#open + 1] = { P = n.P, x = headX - n.d * L, d = -n.d, prev = n, rev = place,
                                    cost = n.cost + math.max(gd, 0) * w + PLAN_REV + (extra or 0) }
            end
            for _, sdg in ipairs(Line.GetSidings()) do
                if opts.station and sdg.station ~= opts.station then continue end
                if opts.busy and opts.busy(sdg) then continue end
                local sdir = sdg.dir and 1 or -1
                local gd = sdg.path == n.P.raw and (sdg.xEnd - n.x) * n.d
                if gd and sdir == n.d and gd >= -40 and (not sd or gd <= sd) then
                    local tail = sdg.xEnd - n.d * L
                    -- the whole train in the dead end, clear of its switches
                    if tail >= 0 and tail <= n.P.length and not switchBetween(n.P, tail, sdg.xEnd) then
                        reverseAt(sdg, sdg.xEnd, gd, opts.bias and opts.bias(sdg))
                    end
                end
            end
            for _, pl in ipairs(opts.revPlatforms or {}) do
                if pl.path ~= n.P.raw then continue end
                local pdir = pl.dir and 1 or -1
                -- stopping at its stop mark running its way, or at its far end
                -- running the other way (onto it from the back)
                local stopX = (pdir == n.d) and pl.xEnd or (pl.xStart or pl.xEnd)
                local gd = (stopX - n.x) * n.d
                if gd >= -STOP_OVERRUN_M and (not sd or gd <= sd) then reverseAt(pl, stopX, gd) end
            end
        end
        -- a goal before it
        for _, gl in ipairs(goals) do
            local gd = (gl.x - n.x) * n.d
            if gl.P == n.P and gl.dir == n.d and gd >= -STOP_OVERRUN_M and (not sd or gd <= sd) then
                open[#open + 1] = { goal = true, cost = n.cost + math.max(gd, 0) * w, prev = n }
            end
        end
        if S then
            for _, r in ipairs(S.routes) do
                if noSignal(r) or isFallback(r) or r.depot then continue end
                local P2, x2, d2
                if r.target then
                    -- just before the next signal: it is the one to obey there
                    P2, x2, d2 = r.target.path, r.target.x - r.target.dir * 2, r.target.dir
                else
                    P2, x2, d2 = followStar(S, r)
                    if P2 == S.path and x2 == S.x then x2 = S.x + d2 * 2 end   -- straight on: past S
                end
                local alt = 0
                for _, pos in pairs(r.switches) do if pos == "alt" then alt = alt + 1 end end
                open[#open + 1] = { P = P2, x = x2, d = d2, prev = n, S = S, r = r,
                                    cost = n.cost + math.max(sd, 0) * w + alt * PLAN_ALT }
            end
        end
    end
end

-- Turnback at platform A (the train arrived there): the cheapest way, over the
-- graph with cab changes, to stand on the opposite platform B ready to depart.
-- len: the train's length (dead ends it does not fit are not used); exceptCid:
-- dead ends another train stands in are not used. Returns
--   { B, siding = dead end used or nil, revA = cab change at A first,
--     revB = reaching B from its far end, cab change there, steps, cost } or nil.
local turnCache = {}
function R.PlanTurnback(A, len, exceptCid)
    local g = G.Get()
    if not g or not A or A.siding or A.depot or not A.path then return end
    local B = Line.OppositePlatform(A)
    local PA, PB = g.paths[A.path.id], B and B.path and g.paths[B.path.id]
    if not PA or not PB then return end
    len = len or DEFAULT_LEN
    local key = table.concat({ A.key, math.floor(len / 5), tostring(g), Line._sidingsVersion or 0, exceptCid or "" }, ":")
    local c = turnCache[key]
    if c and CurTime() - c.t < 30 then return c.plan or nil end
    local prefer = ((Dispatcher.MapConfig or {}).turnbackPrefer or {})[A.station.id]
    local goals = { { P = PB, x = B.xEnd, dir = B.dir and 1 or -1, window = (B.length or 0) + 20 } }
    local chain = R.FindChain(PA, A.xEnd, A.dir and 1 or -1, goals, {
        reverse = true, len = len, station = A.station, revPlatforms = { A, B },
        busy = function(sd) return Line.SidingBusy(sd, exceptCid and { id = exceptCid } or nil) end,
        -- the dead end the station's own automatic turnover uses: a little cheaper
        bias = function(sd) return (prefer and sd.name == prefer) and -150 or 0 end,
    })
    local plan
    if chain then
        plan = { B = B, steps = chain.steps, cost = chain.cost }
        for _, st in ipairs(chain.steps) do
            if st.rev then
                if st.rev.siding then plan.siding = plan.siding or st.rev
                elseif st.rev == A then plan.revA = true
                elseif st.rev == B then plan.revB = true end
            end
        end
    end
    turnCache[key] = { t = CurTime(), plan = plan or false }
    return plan
end

-- Hold the switches of the chain's later steps for this train (not thrown yet):
-- another train's route that needs them the other way waits.
function R.ReserveAhead(cid, chain, from)
    for i = from + 1, #chain.steps do
        local step = chain.steps[i]
        if step.rev then break end   -- holds end at a cab change
        for name, pos in pairs(step.r.switches) do
            local res = R.Reserved[name]
            if not res or res.cid == cid then
                R.Reserved[name] = { cid = cid, pos = pos, sig = step.S, pending = true, expires = CurTime() + 300 }
            end
        end
    end
end

function R.DropPending(cid)
    for name, res in pairs(R.Reserved) do
        if res.pending and res.cid == cid then R.Reserved[name] = nil end
    end
end

-- Chain for consist towards its planned stop pl (recomputed every few seconds:
-- the train moves, other trains take switches)
R.Chains = R.Chains or {}   -- [cid] = { key, time, chain, told }
function R.ChainFor(consist, pl, st, rev)
    if not pl or not st or not st.onTrack then return end
    local g = G.Get()
    local P = g and g.paths[st.path.id]
    if not P then return end
    local key = (pl.key or tostring(pl)) .. (rev and ":rev" or "")
    local c = R.Chains[consist.id]
    if c and c.key == key and CurTime() - c.time < 5 then return c.chain end
    if not c or c.key ~= key then
        R.DropPending(consist.id)   -- a new stop: the old chain's holds go
        c = { key = key, told = false }
        R.Chains[consist.id] = c
    end
    c.time, c.chain = CurTime(), R.FindChain(P, st.x, st.dirPlus and 1 or -1, goalsFor(pl, rev))
    return c.chain
end

local function describeChain(chain, pl)
    local parts = {}
    for _, step in ipairs(chain.steps) do
        if step.rev then
            parts[#parts + 1] = "смена кабины в " .. (step.rev.name or step.rev.title or "?")
            continue
        end
        parts[#parts + 1] = (step.S.name or "?") .. ((step.r.name and step.r.name ~= "") and (" (" .. step.r.name .. ")") or "")
    end
    return Format("до %s: %s", pl.title or pl.name or "?", table.concat(parts, " → "))
end

-- The route at S for this train
function R.Choose(S, consist)
    -- a running scenario (rescue) may want a particular route here
    local forced = Dispatcher.Rescue and Dispatcher.Rescue.RouteFor and Dispatcher.Rescue.RouteFor(S, consist)
    if forced then return forced, "plan" end
    local g = G.Get()
    -- a route this train already got here, for the same next stop: keep it.
    -- Never decide again under a moving train (in a yard the track under the
    -- cab flickers between parallel paths, and a second decision may differ).
    for _, r in ipairs(S.routes) do
        if not isFallback(r) and next(r.switches) ~= nil and R.IsSet(S, r) then
            local mine = true
            for name in pairs(r.switches) do
                local res = R.Reserved[name]
                if not res or res.cid ~= consist.id or res.pending or res.key ~= R.DoneKey[consist.id] then mine = false break end
            end
            if mine then return nil, "set" end
        end
    end
    local want, pl, rev = plannedPath(consist)
    -- into the depot: a depot entry signal takes its depot route first (it is
    -- where the chain to the depot ends, so the chain does not hold it)
    if want == "depot" then
        -- a way into this depot track known from a real run (map config
        -- depotWays[track] = { {signal, route}, ... }): its route here
        local way = pl and pl.name and ((Dispatcher.MapConfig or {}).depotWays or {})[pl.name]
        for _, step in ipairs(way or {}) do
            if step[1] == S.name then
                for _, r in ipairs(S.routes) do
                    if r.name == step[2] then return r, "plan" end
                end
            end
        end
        local first
        for _, r in ipairs(S.routes) do
            if r.depot then
                if pl and pl.name and r.name and r.name:match("D" .. pl.name .. "$") then return r, "plan" end
                first = first or r
            end
        end
        if first then return first, "plan" end
    end
    -- the planned chain, if the search found one through this signal
    local chain = pl and R.ChainFor(consist, pl, Line.GetState(consist), rev)
    if chain then
        for i, step in ipairs(chain.steps) do
            if step.S == S then return step.r, "plan", chain, i, pl end
        end
        -- the chain reaches the stop without this signal: it stands beyond the
        -- stop (V2 behind the Заря т4 mark). Leave it, nothing to set for it now.
        return nil, "set"
    end
    if want then
        -- 1) straight to the wanted path, 2) to a path that can reach it
        -- (routes without a signal after them are never picked: unknown where they go)
        if want == "depot" then
            -- of several depot routes, the one to the planned depot track: a route
            -- named "...D<track>" (Чапаевская X2-D3 -> canal 3), else the first
            local first
            for _, r in ipairs(S.routes) do
                if r.depot then
                    if pl and pl.name and r.name and r.name:match("D" .. pl.name .. "$") then return r, "plan" end
                    first = first or r
                end
            end
            if first then return first, "plan" end
        end
        -- Metrostroi's fallback route (no next signal, no switches: it matches
        -- always and is overridden by any route whose switches stand) is the
        -- signal's "closed" state, not a way anywhere: never plan with it, or the
        -- train gets "route set" while the switches stay where they were.
        -- Of several routes to the wanted path, the one with fewest switches in
        -- "-" (Заря ZR16: ZR2-4 into т4 rather than ZR2-D on into the depot).
        local function pick(ok)
            local best, bestAlt
            for _, r in ipairs(S.routes) do
                if noSignal(r) or r.depot or isFallback(r) or not ok(r, targetPath(S, r)) then continue end
                local alt = 0
                for _, pos in pairs(r.switches) do if pos == "alt" then alt = alt + 1 end end
                if not bestAlt or alt < bestAlt then best, bestAlt = r, alt end
            end
            return best
        end
        -- into the depot only by the map config (depotRoutes / depotWays): a
        -- route merely "towards the depot" may well be a service track
        -- (Чапаевская M14-15). Anything else: leave the signal to the driver.
        if want == "depot" then return nil, "set" end
        local r = pick(function(r, P) return P.id == want end) or pick(function(r, P) return P.reach[want] end)
        if r then return r, "plan" end
    end
    -- no plan (or it does not go through here): keep what is set by hand, else straight
    for _, r in ipairs(S.routes) do
        if not noSignal(r) and next(r.switches) ~= nil and R.IsSet(S, r) then return nil, "set" end
    end
    for _, r in ipairs(S.routes) do
        if noSignal(r) then continue end
        local straight = true
        for _, pos in pairs(r.switches) do if pos ~= "main" then straight = false end end
        if straight then return r, "default" end
    end
    for _, r in ipairs(S.routes) do if not noSignal(r) then return r, "default" end end
    return nil, "set"
end

--------------------------------------------------------------------------------
-- Automatic
--------------------------------------------------------------------------------
local nextTick = 0
local cvLead = CreateConVar("dispatcher_route_lead", "15", FCVAR_ARCHIVE,
    "A train standing at a timetabled stop gets its route this many seconds before its departure, not at once")

-- Seconds until a standing train's timetabled departure from where it stands
-- (nil: no timetable / not at its stop / no departure time) — the schedule
-- knows where it stands (S.Position: also put straight into the dead end its
-- trip starts in; the exit route was set at !рейс there)
local function departureIn(c, st)
    local pos = Dispatcher.Schedule.Position(c, st)
    if pos.state == "atStop" and pos.dep then return pos.dep - Line.Now() end
end
hook.Add("Think", "Dispatcher_AutoRoutes", function()
    if CurTime() < nextTick then return end
    nextTick = CurTime() + 1
    if not cvAuto:GetBool() or not G.Get() then return end
    for _, c in ipairs(Line.GetConsists()) do
        local st = Line.GetState(c)
        if not st or not st.driven then continue end
        -- a new next stop (timetable taken, stop reached, turnback order): what was
        -- decided at the signals ahead no longer holds, decide again
        local _, pl = plannedPath(c)
        local key = pl and (pl.key or tostring(pl)) or "none"
        if R.DoneKey[c.id] ~= key then R.Done[c.id], R.DoneRoute[c.id], R.DoneKey[c.id] = nil, nil, key end
        local done = R.Done[c.id] or {}
        R.Done[c.id] = done
        local doneRoute = R.DoneRoute[c.id] or {}
        R.DoneRoute[c.id] = doneRoute
        -- far enough to stop on the codes before it: braking distance at this speed + 500 m
        local v = (st.speed or 0) / 3.6
        local ahead = R.SignalsAhead(st, math.max(AUTO_DIST, v * v / 1.6 + 500))
        -- on a depot canal (off the track data): its exit signal, and only the
        -- route a chain from it to the next stop takes (no guessing in the depot)
        if #ahead == 0 then
            local XS = R.DepotExitSignal(c)
            local _, npl = plannedPath(c)
            if XS and npl and not done[XS] then
                done[XS] = CurTime()
                local chain = R.FindChain(XS.path, XS.x - XS.dir * 2, XS.dir, goalsFor(npl))
                local step = chain and chain.steps[1]
                if step and step.S == XS and not step.rev and not R.IsSet(XS, step.r) then
                    local ok, err = R.Set(XS, step.r, c.id)
                    if ok then
                        R.ReserveAhead(c.id, chain, 1)
                        Dispatcher.Comms.Say(c.id, Format("Светофор %s: маршрут %s приготовлен.", XS.name or "?", describeTarget(XS, step.r)))
                    else
                        done[XS] = CurTime() - 20   -- try again in ~10 s
                        Dispatcher.Comms.Say(c.id, Format("Светофор %s: маршрут %s пока не готов — %s. Ожидайте.",
                            XS.name or "?", describeTarget(XS, step.r), err))
                    end
                end
            end
        end
        -- forget signals this train is no longer approaching — after a while:
        -- in a yard a signal drops out of the list and back as the track under
        -- the cab flickers; deciding again then could throw switches in front
        local near = {}
        for _, a in ipairs(ahead) do near[a.S] = true end
        for S, t in pairs(done) do
            if near[S] then done[S] = CurTime()
            elseif CurTime() - t > 30 then done[S], doneRoute[S] = nil, nil end
        end

        -- standing at a timetabled stop with the departure still far off: the
        -- route comes dispatcher_route_lead s before it (as a dispatcher does;
        -- set at once it held the switches for minutes)
        local dIn = (st.speed or 0) < 1 and departureIn(c, st)
        if dIn and dIn > cvLead:GetFloat() then continue end

        for i, a in ipairs(ahead) do
            local set = done[a.S] and doneRoute[a.S]
            if set and R.IsSet(a.S, set.r) then
                R.Hold(a.S, set.r, c.id)
            elseif set and i == 1 and (st.speed or 0) < 1 and CurTime() - set.t > 3 then
                -- standing at the signal and its route has come apart: set it again
                done[a.S], doneRoute[a.S] = nil, nil
            end
            if done[a.S] then continue end
            local r, why, chain, ci, pl = R.Choose(a.S, c)
            if not r then done[a.S] = CurTime() continue end
            local ok, err = R.Set(a.S, r, c.id, why ~= "plan")
            if ok then
                done[a.S], a.S.waitTold = CurTime(), nil
                doneRoute[a.S] = why == "plan" and { r = r, t = CurTime() } or nil
                if chain then
                    -- hold the rest of the way now, and say it once
                    R.ReserveAhead(c.id, chain, ci)
                    local cc = R.Chains[c.id]
                    if cc and not cc.told and #chain.steps > 1 then
                        cc.told = true
                        Dispatcher.Comms.Say(c.id, "Маршрут " .. describeChain(chain, pl) .. ".")
                    end
                end
                if why == "plan" or a.S.ent.Routes[r.index].Manual then
                    Dispatcher.Comms.Say(c.id, Format("Светофор %s: маршрут %s приготовлен.", a.S.name or "?", describeTarget(a.S, r)))
                end
            elseif not a.S.waitTold then
                a.S.waitTold = CurTime()
                Dispatcher.Comms.Say(c.id, Format("Светофор %s: маршрут %s пока не готов — %s. Ожидайте.",
                    a.S.name or "?", describeTarget(a.S, r), err))
            elseif CurTime() - a.S.waitTold > 30 then
                a.S.waitTold = nil
            end
            break   -- one signal at a time: the nearest
        end
    end
end)

--------------------------------------------------------------------------------
-- Manual: !маршрут [номер | название | куда]
--------------------------------------------------------------------------------
concommand.Add("dispatcher_route", function(ply, _, args)
    if not IsValid(ply) then return end
    local c = Line.GetPlayerConsist(ply)
    local st = c and Line.GetState(c)
    local ahead = R.SignalsAhead(st, ASK_DIST)
    if #ahead == 0 and c then
        local XS = R.DepotExitSignal(c)   -- standing on a depot canal
        if XS then ahead = { { S = XS, dist = 0 } } end
    end
    local a = ahead[1]
    if not a then
        -- say what is near, to tell "none" from "facing the other way"
        local g, near = G.Get(), {}
        local P = g and st and st.onTrack and g.paths[st.path.id]
        for _, S2 in ipairs(P and P.signals or {}) do
            local d = math.abs(S2.x - st.x)
            if d < 300 and isRouteSignal(S2) then
                near[#near + 1] = Format("%s (%.0f м, для направления %s)", S2.name or "?", d, S2.dir > 0 and "+" or "-")
            end
        end
        Dispatcher.Chat(ply, "[ДЦХ] Впереди нет маршрутного светофора." .. (#near > 0 and
            Format(" Рядом: %s; ты едешь в направлении %s, путь #%s.", table.concat(near, ", "), st.dirPlus and "+" or "-", st.path.id) or ""))
        return
    end
    local S = a.S
    local q = Line.Lower(table.concat(args, " "))
    if q == "" then
        Dispatcher.Chat(ply, Format("[ДЦХ] Светофор %s в %.0f м. Маршруты:", S.name or "?", a.dist))
        for _, r in ipairs(S.routes) do
            local sws = {}
            for name, pos in SortedPairs(r.switches) do sws[#sws + 1] = name .. (pos == "alt" and "-" or "+") end
            Dispatcher.Chat(ply, Format("  %d. %s → %s%s%s", r.index, r.name or "", describeTarget(S, r),
                #sws > 0 and (" [" .. table.concat(sws, ",") .. "]") or "", R.IsSet(S, r) and "  (установлен)" or ""))
        end
        Dispatcher.Chat(ply, "  Выбрать: !маршрут <номер>  или  !маршрут <куда>, например !маршрут т4")
        return
    end
    local pick
    for _, r in ipairs(S.routes) do
        local tgt = Line.Lower(describeTarget(S, r))
        if tostring(r.index) == q or (r.name and Line.Lower(r.name) == q) or tgt:find(q, 1, true) then pick = r break end
    end
    if not pick then Dispatcher.Chat(ply, "[ДЦХ] Нет такого маршрута. Список: !маршрут") return end
    local ok, err = R.Set(S, pick, c.id)
    local done = R.Done[c.id] or {}
    R.Done[c.id] = done
    done[S] = CurTime()   -- the automatic one must not overrule a manual choice
    local doneRoute = R.DoneRoute[c.id] or {}
    R.DoneRoute[c.id] = doneRoute
    doneRoute[S] = ok and { r = pick, t = CurTime() } or nil
    Dispatcher.Comms.Say(c.id, ok and Format("Светофор %s: маршрут %s приготовлен.", S.name or "?", describeTarget(S, pick))
        or Format("Маршрут %s приготовить нельзя: %s.", describeTarget(S, pick), err))
end)

hook.Add("Dispatcher_Rekey", "Dispatcher_Routes", function(old, new)
    Dispatcher.Schedule.MoveKey(R.Done, old, new)
    Dispatcher.Schedule.MoveKey(R.DoneRoute, old, new)
    for _, res in pairs(R.Reserved) do if res.cid == old then res.cid = new end end
end)

-- One step of a chain as text: "ZR16 → в Заря т4 [ZR2+,ZR4+]" / a cab change
function R.DescribeStep(step)
    if step.rev then return "стоп в " .. (step.rev.name or step.rev.title or "?") .. ", смена кабины" end
    local sws = {}
    for name, pos in SortedPairs(step.r.switches) do sws[#sws + 1] = name .. (pos == "alt" and "-" or "+") end
    return Format("%s → %s%s", step.S.name or "?", describeTarget(step.S, step.r),
        #sws > 0 and (" [" .. table.concat(sws, ",") .. "]") or "")
end

--------------------------------------------------------------------------------
-- dispatcher_chain (chat: !цепочка): the planned chain of routes to the next stop
--------------------------------------------------------------------------------
-- Target for !цепочка <куда>: a siding by name ("заря т3"), a depot track
-- ("депо 3"), or a station + platform ("заря 2", "101 1"; platform 1 by default)
local function targetByText(q)
    q = Line.Lower(q)
    for _, sd in ipairs(Line.GetSidings()) do
        if Line.Lower(sd.name) == q then return sd end
    end
    local dn = q:match("^депо%s+(%S+)$")
    if dn and Dispatcher.Depot then return Dispatcher.Depot.Track(dn) end
    local words = string.Explode(" ", q)
    local idx = tonumber(words[#words])
    if idx and #words > 1 then table.remove(words) end
    local st = Line.FindStation(table.concat(words, " "))
    return st and st.platforms[idx or 1]
end

concommand.Add("dispatcher_chain", function(ply, _, args)
    if not IsValid(ply) then return end
    local c = Line.GetPlayerConsist(ply)
    if not c then Dispatcher.Chat(ply, "[ДЦХ] Сядь в поезд.") return end
    local pl, prev
    if #args > 0 then
        pl = targetByText(table.concat(args, " "))
        if not pl then Dispatcher.Chat(ply, "[ДЦХ] Не знаю такой цели. Примеры: !цепочка заря т3, !цепочка заря 2, !цепочка депо 3") return end
    else
        _, pl, prev = plannedPath(c)
        if not pl then Dispatcher.Chat(ply, "[ДЦХ] Нет наряда. Укажи цель: !цепочка заря т3 | заря 2 | депо 3") return end
    end
    if pl.depot and not pl.path and not goalsFor(pl) then
        Dispatcher.Chat(ply, "[ДЦХ] Канавы этого депо не в схеме путей, а въездные маршруты не размечены (depotRoutes): цепочки нет, маршруты — у каждого светофора.") return
    end
    -- say exactly which target was understood (station platforms by their key)
    Dispatcher.Chat(ply, Format("[ДЦХ] Цель: %s%s%s", pl.title or pl.name or "?",
        (pl.key and not pl.siding and not pl.depot) and (" [" .. pl.key .. "]") or "",
        #args > 0 and "" or " — следующая остановка по наряду"))
    local under = Line.PlatformUnder(Line.GetState(c))
    if under == pl then Dispatcher.Chat(ply, "[ДЦХ] Ты уже стоишь на ней.") return end
    local chain
    if #args > 0 then
        -- a test target: search directly, do not touch the trip's cached chain
        local st = Line.GetState(c)
        local g = G.Get()
        local P = g and st and st.onTrack and g.paths[st.path.id]
        chain = P and R.FindChain(P, st.x, st.dirPlus and 1 or -1, goalsFor(pl), { reverse = true })
    else
        if R.Chains[c.id] then R.Chains[c.id].time = 0 end   -- fresh search
        chain = R.ChainFor(c, pl, Line.GetState(c), prev)
    end
    if not chain then
        Dispatcher.Chat(ply, Format("[ДЦХ] До %s цепочка маршрутов не найдена: маршруты будут выбираться у каждого светофора.", pl.title or pl.name or "?"))
        -- where the search started and what it looked for, to tell why
        local st = Line.GetState(c)
        local goals = goalsFor(pl) or {}
        if st and st.onTrack then
            Dispatcher.Chat(ply, Format("[ДЦХ]   поезд: путь #%d, x=%.0f, движение %s", st.path.id, st.x, st.dirPlus and "+" or "-"))
            local dir = st.dirPlus and 1 or -1
            for _, gl in ipairs(goals) do
                local note = ""
                if gl.P.id == st.path.id and gl.dir == dir then
                    local gd = (gl.x - st.x) * dir
                    note = gd < -gl.window and Format(" — она ПОЗАДИ, %.0f м", -gd) or Format(" — впереди %.0f м", gd)
                end
                Dispatcher.Chat(ply, Format("[ДЦХ]   цель: путь #%d, x=%.0f, движение %s, длина %.0f%s",
                    gl.P.id, gl.x, gl.dir > 0 and "+" or "-", gl.window, note))
            end
            local ahead = R.SignalsAhead(st, 3000)
            if ahead[1] then
                Dispatcher.Chat(ply, Format("[ДЦХ]   ближайший маршрутный светофор впереди: %s через %.0f м", ahead[1].S.name or "?", ahead[1].dist))
            end
        end
        return
    end
    Dispatcher.Chat(ply, Format("[ДЦХ] Маршрут %s (≈%.0f м).", describeChain(chain, pl), chain.cost))
    for _, step in ipairs(chain.steps) do
        Dispatcher.Chat(ply, "  " .. R.DescribeStep(step))
    end
end)

--------------------------------------------------------------------------------
-- dispatcher_turnplan (chat: !планоборота [станция путь]): how a turnback at the
-- platform you stand at (or the one named) would go for your train, over the graph
--------------------------------------------------------------------------------
concommand.Add("dispatcher_turnplan", function(ply, _, args)
    if not IsValid(ply) then return end
    local c = Line.GetPlayerConsist(ply)
    if not c then Dispatcher.Chat(ply, "[ДЦХ] Сядь в поезд.") return end
    local pl
    if #args > 0 then pl = targetByText(table.concat(args, " "))
    else pl = Line.PlatformUnder(Line.GetState(c)) end
    if not pl or pl.siding or pl.depot then Dispatcher.Chat(ply, "[ДЦХ] Встань на платформе или укажи: !планоборота перловская 1") return end
    local len = Dispatcher.Schedule.TrainLength(c)
    local plan = R.PlanTurnback(pl, len, c.id)
    if not plan then
        Dispatcher.Chat(ply, Format("[ДЦХ] Оборот с %s [%s] для поезда %.0f м по графу не найден.", pl.title, pl.key, len or 0))
        return
    end
    Dispatcher.Chat(ply, Format("[ДЦХ] Оборот с %s [%s] → %s [%s], поезд %.0f м%s:", pl.title, pl.key, plan.B.title, plan.B.key,
        len or 0, plan.siding and (", через " .. plan.siding.name) or ", без тупика"))
    for _, step in ipairs(plan.steps) do Dispatcher.Chat(ply, "  " .. R.DescribeStep(step)) end
end)

