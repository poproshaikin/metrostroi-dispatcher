--------------------------------------------------------------------------------
-- Dispatcher.Line — clean facade over Metrostroi's rail network.
--
-- Everything that knows about Metrostroi internals (paths, nodes, wagons,
-- platforms entities) lives here. Other modules work only with:
--   Station  { id, name, order, platforms = { [idx] = Platform } }
--   Platform { station, index, path, xStart, xEnd, dir, length, terminal, ent }
--   Consist  { id, wagons = {...} }
--   State    (see Line.GetState)
--
-- Units: distances in metres along the track, speed in km/h.
--
-- Events (hook.Run), fired for consists that have a driver:
--   Dispatcher_Arrive (consist, state, platform, stopError, arriveTime)  stopped at a platform
--                     arriveTime: Line.Now() when the train came to a stop
--                     (or in a siding: platform.siding == true)
--                     stopError: metres to the stop mark (+ short, - overrun)
--   Dispatcher_Depart (consist, state, platform, departTime) left the platform;
--                     departTime: Line.Now() when the train started moving
--------------------------------------------------------------------------------
Dispatcher = Dispatcher or {}
local Line = Dispatcher.Line or {}
Dispatcher.Line = Line

local U2M          = 0.01905  -- source units -> metres
local CAB_FRONT    = 470      -- local X of the wagon's cab end, units
local STOP_OVERRUN = 15       -- metres past the stop mark still counted "at platform"
local OVERRUN_BACK = 60       -- metres past it a driver may still back up to the mark (not a missed stop)
Line.STOP_OVERRUN, Line.OVERRUN_BACK = STOP_OVERRUN, OVERRUN_BACK
Line.U2M = U2M

--------------------------------------------------------------------------------
-- Small helpers every module uses (each module had its own copy)
--------------------------------------------------------------------------------
-- Length of a wagon / of a list of wagons or a consist, metres (+1 m per coupling)
function Line.CarLength(w) return (w:OBBMaxs().x - w:OBBMins().x) * U2M + 1 end
function Line.TrainLength(consistOrWagons)
    local list = consistOrWagons and (consistOrWagons.wagons or consistOrWagons) or {}
    local L = 0
    for _, w in ipairs(list) do if IsValid(w) then L = L + Line.CarLength(w) end end
    return L
end

-- Which end of the wagon its cab is (+1 / -1: the driver seat's local X), and
-- the world point of that end (from the wagon's own bounds, they differ per
-- series; odd bounds: CAB_FRONT)
function Line.CabSign(head)
    if not IsValid(head.DriverSeat) then return 1 end
    return head:WorldToLocal(head.DriverSeat:GetPos()).x >= 0 and 1 or -1
end
function Line.CabEnd(head)
    local cabSign = Line.CabSign(head)
    local fx = cabSign > 0 and head:OBBMaxs().x or head:OBBMins().x
    if math.abs(fx) < 300 or math.abs(fx) > 700 then fx = CAB_FRONT * cabSign end
    return head:LocalToWorld(Vector(fx, 0, 0))
end

-- A duration for messages: "45 с", "3 мин 05 с", "1 ч 02 мин"
function Line.Dur(s)
    s = math.Round(math.abs(s))
    if s < 60 then return s .. " с" end
    local h, m = math.floor(s / 3600), math.floor(s % 3600 / 60)
    if h > 0 then return Format("%d ч %02d мин", h, m) end
    if s % 60 == 0 then return m .. " мин" end
    return Format("%d мин %02d с", m, s % 60)
end

-- The station platform nearest to point x on track path pathId (sidings never):
-- platform, distance along the path (m). opts:
--   ahead   = +1 / -1: only platforms that way along the path from x (their stop mark)
--   sameDir = +1 / -1: only platforms used in that direction of travel (a little
--             slack: 20 m behind x still counts)
--   maxDist = m
function Line.NearestPlatform(pathId, x, opts)
    opts = opts or {}
    local best, bestD
    for _, st in ipairs(Line.GetStations()) do
        for _, pl in pairs(st.platforms) do
            if pl.siding or not pl.path or pl.path.id ~= pathId then continue end
            local dx = (pl.xEnd or 0) - x
            if opts.ahead and dx * opts.ahead < 0 then continue end
            if opts.sameDir and ((pl.dir and 1 or -1) ~= opts.sameDir or dx * opts.sameDir <= -20) then continue end
            local d = math.abs(dx)
            if (not opts.maxDist or d <= opts.maxDist) and (not bestD or d < bestD) then best, bestD = pl, d end
        end
    end
    return best, bestD
end

-- The marked turnback dead end on track path pathId (nearest to x within 400 m,
-- the train's way when dir is given), or nil
function Line.SidingOnPath(pathId, x, dir)
    for _, sd in ipairs(Line.GetSidings()) do
        if sd.path and sd.path.id == pathId and sd.xEnd and (not x or math.abs(sd.xEnd - x) < 400) then
            if not dir or ((sd.dir and 1 or -1) == dir and (sd.xEnd - x) * dir > -20) then return sd end
        end
    end
end

-- A place on the line for messages: a dead end there, else "Станция (путь N)"
-- within 1500 m, else "путь #id". Second value: true for a dead end.
function Line.PlaceName(pathId, x, dir, depotLink)
    local sd = Line.SidingOnPath(pathId, x, dir)
    if sd then return sd.name, true end
    local pl = Line.NearestPlatform(pathId, x, { sameDir = dir, maxDist = 1500 })
    if pl then return pl.station.name .. " (путь " .. (pl.index or "?") .. ")" end
    if depotLink then return "путь #" .. pathId .. " (к депо)" end
    return "путь #" .. pathId
end

-- A track path for messages: "Заря т4 (путь #17)" for a dead end's, else "путь #17"
function Line.PathName(pathId)
    local sd = Line.SidingOnPath(pathId)
    if sd then return Format("%s (путь #%d)", sd.name, pathId) end
    return "путь #" .. pathId
end

--------------------------------------------------------------------------------
-- Metrostroi's track data: the modules reach it only through these
--------------------------------------------------------------------------------
-- Track paths, [id] = path (nil before Metrostroi has loaded them)
function Line.Paths() return Metrostroi.Paths end
-- Track positions under a world point: { {path, x, forward, distance, ...}, ... }, nearest first
function Line.TrackPositions(pos, ang) return Metrostroi.GetPositionOnTrack(pos, ang) or {} end
-- World point x metres along a track path (path or its id)
function Line.TrackPoint(path, x) return Metrostroi.GetTrackPosition(path, x) end
-- Track positions under a wagon's end (ex: its local X)
function Line.WagonEndOnTrack(w, ex) return Line.TrackPositions(w:LocalToWorld(Vector(ex, 0, 0)), w:GetAngles()) end

-- What a cab's ARS receives from the rails: "0", "ОЧ" or nil (a code that
-- allows running, or no ARS on this series / switched off)
function Line.ArsStop(head)
    local coil = IsValid(head) and head.ALSCoil
    if not coil or (coil.Enabled or 0) <= 0 then return end   -- 1 or 2 when on (2 on the 717)
    if coil.NoFreq == 1 then return "ОЧ" end
    if coil.F5 == 1 and (coil.F1 or 0) + (coil.F2 or 0) + (coil.F3 or 0) + (coil.F4 or 0) == 0 then return "0" end
end

-- May this player run the dispatcher's admin commands? (the server console too)
function Line.IsAdmin(ply)
    return not IsValid(ply) or game.SinglePlayer() or ply:IsSuperAdmin()
end
local STOP_SPEED   = 1.5      -- km/h, below this the train is "stopped" (physics jitter at rest)
local MOVE_SPEED   = 2        -- km/h, above this a stopped train "started moving"
local SIDING_ACCEPT = 80      -- metres short of a siding's stop mark still counted "in the siding"

--------------------------------------------------------------------------------
-- Stations
--------------------------------------------------------------------------------
local cache = {}

local function stationName(id)
    local cfg = Dispatcher.MapConfig
    if cfg and cfg.names and cfg.names[id] then return cfg.names[id] end
    local sc = Metrostroi.StationConfigurations and Metrostroi.StationConfigurations[id]
    if sc and sc.names and sc.names[1] then return sc.names[1] end
    return tostring(id)
end

local function build()
    local src = Metrostroi.Stations
    if not src then return false end
    if cache.src == src and cache.stations and cache.sidingsVersion == Line._sidingsVersion then return true end

    -- Station/Platform tables keep their identity across rebuilds and Lua reloads,
    -- so trips and orders holding them stay valid (they compare platforms with ==).
    Line._objs = Line._objs or { stations = {}, platforms = {} }
    local objs = Line._objs

    local stations, byId, platforms = {}, {}, {}
    for id, plats in pairs(src) do
        if not isnumber(id) then continue end
        local st = objs.stations[id] or {}
        objs.stations[id] = st
        st.id, st.name, st.platforms = id, stationName(id), {}
        for idx, p in pairs(plats) do
            local node = p.node_end or p.node_start
            if not node then continue end
            local key = id .. "/" .. idx
            local pl = objs.platforms[key] or {}
            objs.platforms[key] = pl
            pl.station  = st
            pl.index    = idx
            pl.path     = node.path
            pl.xStart   = p.x_start
            pl.dir      = p.x_end > p.x_start      -- trains moving towards +x use it
            -- stop mark (head of the train): platform end, moved by a calibration if any
            pl.xEndRaw  = p.x_end
            pl.xEnd     = p.x_end + (pl.dir and 1 or -1) * Line.StopMarkOffset(key)
            pl.length   = p.length
            pl.terminal = IsValid(p.ent) and p.ent.PlatformLast or false
            pl.ent      = p.ent
            pl.node     = p.node_end               -- opaque, for Line.TravelTime only
            pl.key      = key                      -- stable id, for saving
            pl.title    = st.name                  -- what to call it in messages
            st.platforms[idx] = pl
            platforms[#platforms + 1] = pl
        end
        stations[#stations + 1] = st
        byId[id] = st
    end
    table.sort(stations, function(a, b) return a.id < b.id end)
    for i, st in ipairs(stations) do st.order = i end

    -- Which way along the station list does each platform index go?
    -- A terminal platform at the first station means that index runs "down".
    local orderDir = {}
    for _, pl in ipairs(platforms) do
        if pl.terminal then
            orderDir[pl.index] = (pl.station.order == 1) and -1 or 1
        end
    end

    -- Sidings (turnback dead ends): Platform-like stop marks off the station list.
    --   siding = true, name, station (parent), from (arrival platform index),
    --   opposite (departure platform after the cab change)
    local sidings = {}
    for _, pl in ipairs(platforms) do pl.turnHere = nil end
    for _, def in ipairs(Line.SidingDefs()) do
        local st = byId[def.station]
        -- "Turn on the platform": change cabs at the platform and go back over a
        -- crossover behind it (no dead end). Just a flag on the platform.
        if def.kind == "platform" then
            local pl = st and st.platforms[def.from]
            if pl then pl.turnHere = def.name end
            continue
        end
        local path = Metrostroi.Paths and Metrostroi.Paths[def.path]
        if not st or not path then continue end
        local node
        for _, n in ipairs(path) do
            if n.x <= def.x then node = n else break end
        end
        local key = "siding:" .. def.name
        local sd = objs.platforms[key] or {}
        objs.platforms[key] = sd
        local s = def.dir and 1 or -1
        sd.siding   = true
        sd.name     = def.name
        sd.title    = def.name
        sd.key      = key
        sd.station  = st
        sd.index    = 0
        sd.from     = def.from
        -- a dead end reached backwards from the arrival platform (cab change there
        -- first) and / or left onto the departure platform from its far end (cab
        -- change there again): Перловская т3 for trains from Заря
        sd.reverseIn, sd.reverseOut = def.reverseIn and true or nil, def.reverseOut and true or nil
        sd.opposite = st.platforms[def.from == 1 and 2 or 1]
        sd.path     = path
        sd.xEnd     = def.x
        sd.xStart   = def.x - s * SIDING_ACCEPT
        sd.dir      = def.dir
        sd.length   = SIDING_ACCEPT
        sd.terminal = false
        sd.node     = node
        sidings[#sidings + 1] = sd
        platforms[#platforms + 1] = sd
    end

    cache = { src = src, stations = stations, byId = byId, platforms = platforms, orderDir = orderDir,
              sidings = sidings, sidingsVersion = Line._sidingsVersion }
    return true
end

--------------------------------------------------------------------------------
-- Stop mark calibration (!знак): where on the platform the head should stop,
-- in metres along the direction of travel relative to the platform end
-- (negative = before it). Per platform, or a default for the whole map.
--------------------------------------------------------------------------------
local MARKS_FILE = "dispatcher/stopmarks_" .. game.GetMap():lower() .. ".json"

local function marks()
    if not Line._stopMarks then
        Line._stopMarks = util.JSONToTable(file.Read(MARKS_FILE, "DATA") or "") or {}
    end
    return Line._stopMarks
end

function Line.StopMarkOffset(key)
    local m = marks()
    local cfg = (Dispatcher.MapConfig or {}).stopMarks or {}
    return m[key] or cfg[key] or m.default or cfg.default or 0
end

-- Calibrate with the train standing at the real stop sign of its platform.
-- all = true: use this offset as the default for every platform without its own.
function Line.CalibrateStopMark(consist, all)
    local st = Line.GetState(consist)
    if not st or not st.at or st.at.siding then return nil, "встань у знака остановки на платформе" end
    if not st.stopped then return nil, "остановись" end
    local pl = st.at
    local offset = (st.x - pl.xEndRaw) * (pl.dir and 1 or -1)
    local m = marks()
    if all then m.default = offset else m[pl.key] = offset end
    file.CreateDir("dispatcher")
    file.Write(MARKS_FILE, util.TableToJSON(m, true))
    Line._sidingsVersion = (Line._sidingsVersion or 0) + 1   -- rebuild platforms
    return offset, pl
end

function Line.ResetStopMarks()
    Line._stopMarks = {}
    file.Delete(MARKS_FILE)
    Line._sidingsVersion = (Line._sidingsVersion or 0) + 1
end

--------------------------------------------------------------------------------
-- Sidings: marked in game (!тупик) and saved per map, or listed in the map config
--------------------------------------------------------------------------------
local SIDINGS_FILE = "dispatcher/sidings_" .. game.GetMap():lower() .. ".json"

function Line.SidingDefs()
    if not Line._sidingDefs then
        Line._sidingDefs = util.JSONToTable(file.Read(SIDINGS_FILE, "DATA") or "") or {}
    end
    -- map config first; a saved siding with the same name replaces it
    local list, byName = {}, {}
    local function add(d)
        if byName[d.name] then list[byName[d.name]] = d else list[#list + 1] = d; byName[d.name] = #list end
    end
    for _, d in ipairs((Dispatcher.MapConfig or {}).sidings or {}) do add(d) end
    for _, d in ipairs(Line._sidingDefs) do add(d) end
    return list
end

local function saveSidings()
    file.CreateDir("dispatcher")
    file.Write(SIDINGS_FILE, util.TableToJSON(Line._sidingDefs, true))
    Line._sidingsVersion = (Line._sidingsVersion or 0) + 1
end

function Line.GetSidings()
    if not build() then return {} end
    return cache.sidings
end

-- All sidings a train that arrived at `platform` can go to for the cab change
-- (a turnback with two dead-end tracks = two sidings of the same platform).
function Line.SidingsFor(platform)
    if not build() or not platform or platform.siding then return {} end
    local list = {}
    for _, sd in ipairs(cache.sidings) do
        if sd.station == platform.station and sd.from == platform.index then list[#list + 1] = sd end
    end
    return list
end

-- Is a train standing in this siding (or planned into it by another timetable)?
function Line.SidingBusy(sd, exceptConsist)
    for id, mem in pairs(Line._memory or {}) do
        if id ~= (exceptConsist and exceptConsist.id) and mem.arrived == sd then return true end
    end
    return false
end

-- Siding to plan for: a free one if there are several, alternating between them.
function Line.SidingFor(platform, exceptConsist)
    local list = Line.SidingsFor(platform)
    if #list <= 1 then return list[1] end
    -- the map's own automatic turnover sends trains to one dead end (Чапаевская:
    -- т4): plan the same one while it is free, or the two fight over the switches
    -- (map config turnbackPrefer[station id] = siding name)
    local want = ((Dispatcher.MapConfig or {}).turnbackPrefer or {})[platform.station.id]
    if want then
        for _, sd in ipairs(list) do
            if sd.name == want and not Line.SidingBusy(sd, exceptConsist) then return sd end
        end
    end
    Line._sidingTurn = (Line._sidingTurn or 0) + 1
    for i = 0, #list - 1 do
        local sd = list[(Line._sidingTurn + i) % #list + 1]
        if not Line.SidingBusy(sd, exceptConsist) then return sd end
    end
    return list[Line._sidingTurn % #list + 1]
end

-- Platform / siding / depot track by its stable key ("101/1", "siding:<name>", "depot:<name>")
function Line.PlatformByKey(key)
    if not key or not build() then return end
    local depotName = key:match("^depot:(.+)$")
    if depotName then return Dispatcher.Depot and Dispatcher.Depot.Track(depotName) end
    for _, pl in ipairs(cache.platforms) do
        if pl.key == key then return pl end
    end
end

-- Can a train that arrived at `platform` turn back here (dead end or crossover)?
function Line.CanTurnBack(platform, len)
    if not platform or platform.siding then return false end
    if platform.turnHere or #Line.SidingsFor(platform) > 0 then return true end
    -- any way over the graph with cab changes (the station's dead ends, its platforms)
    local R = Dispatcher.Routes
    if R and R.PlanTurnback and R.PlanTurnback(platform, len) then return true end
    local list = Dispatcher.MapConfig and Dispatcher.MapConfig.turnbacks or {}
    for _, id in ipairs(list) do if id == platform.station.id then return true end end
    return false
end

-- Two sidings serving the same turnback (either track will do)
function Line.SameTurnback(a, b)
    return a == b or (a and b and a.siding and b.siding and a.station == b.station and a.from == b.from)
end

-- Platform a train standing in a dead end came from: search the track graph
-- back from the cab (against the direction it is facing), over every way a
-- train could have come onto each stretch:
--   * straight along the path;
--   * from a branch joining it behind us (a crossover into the middle of the
--     path, as behind Заря: path II -> crossover -> dead end on path I);
--   * at the path's own end, from the path it joins;
--   * from a signal route ending at a signal behind us (ladders that are not
--     in the track data, as at Некрасовка).
-- The nearest platform (by track distance) of a train running our way wins.
local GUESS_RANGE = 3000   -- m of track to search back
function Line.GuessSidingPlatform(st)
    local G = Dispatcher.Graph
    local g = G and G.Get()
    if not g or not st or not st.path or not g.paths[st.path.id] then return end
    local best, bestD
    local seen = {}
    local queue = { { P = g.paths[st.path.id], x = st.x, travel = st.dirPlus and 1 or -1, walked = 0 } }
    local function push(P, x, travel, walked)
        if P and walked <= GUESS_RANGE and (not bestD or walked < bestD) then
            queue[#queue + 1] = { P = P, x = x, travel = travel, walked = walked }
        end
    end
    local steps = 0
    while #queue > 0 and steps < 200 do
        steps = steps + 1
        -- nearest first
        local bi = 1
        for i = 2, #queue do if queue[i].walked < queue[bi].walked then bi = i end end
        local n = table.remove(queue, bi)
        local P, x, travel, walked = n.P, n.x, n.travel, n.walked
        local key = P.id .. ":" .. travel .. ":" .. math.floor(x / 10)
        if seen[key] then continue end
        seen[key] = true

        -- behind = how far a point at px is behind us on this path (>= 0)
        local function behind(px) return (x - px) * travel end

        -- platforms behind us, used by trains running our way
        for _, pl in ipairs(P.platforms) do
            if pl.siding or pl.dir ~= (travel > 0) then continue end
            local d = behind(pl.xEnd)
            if d >= -STOP_OVERRUN then
                d = walked + math.max(d, 0)
                if d <= GUESS_RANGE and (not bestD or d < bestD) then best, bestD = pl, d end
            end
        end

        -- branches joining this path behind us: a train coming off a branch onto
        -- the host runs against J.facing (J.facing is the way that diverges INTO it)
        for _, J in ipairs(P.junctions) do
            local d = behind(J.hostX)
            if d > 0 and -J.facing == travel then
                -- on the branch it was running towards its joining end
                push(J.branch, J.branchX, J.branchEnd == "start" and -1 or 1, walked + d)
            end
        end

        -- this path's own end behind us, joined to another path
        local endName = travel > 0 and "start" or "end"
        local J = P.ends[endName]
        if J then
            push(J.host, J.hostX, J.facing, walked + math.abs(x - (travel > 0 and 0 or P.length)))
        end

        -- signal routes that end at a signal behind us governing our direction:
        -- the train came from the route's start signal
        for _, L in ipairs(g.links or {}) do
            local T = L.to
            if T.path == P and T.dir == travel and L.from.path ~= P then
                local d = behind(T.x)
                if d >= 0 then push(L.from.path, L.from.x, L.from.dir, walked + d) end
            end
        end
    end
    return best
end

-- Mark the current cab position of `consist` as a siding stop mark.
-- Returns the siding definition, or nil + error text.
function Line.AddSiding(consist, name)
    local st = Line.GetState(consist)
    if not st or not st.onTrack then return nil, "поезд не на путях" end
    if not st.stopped then return nil, "остановись" end
    if st.at and not st.at.siding then return nil, "ты на платформе, а не в тупике" end
    local from = Line.GetMemory(consist).passed
    -- No memory (train spawned / teleported into the dead end, server restarted):
    -- the arrival platform is the nearest one whose far end points at us.
    if not from or from.siding then from = Line.GuessSidingPlatform(st) end
    if not from then return nil, "не знаю, от какой станции этот тупик: сначала проедь её платформу" end
    name = (name and name ~= "") and name or ("Тупик ст. " .. from.station.name)
    Line._sidingDefs = Line._sidingDefs or {}
    for i = #Line._sidingDefs, 1, -1 do
        if Line._sidingDefs[i].name == name then table.remove(Line._sidingDefs, i) end
    end
    local def = { name = name, station = from.station.id, from = from.index, path = st.path.id, x = st.x, dir = st.dirPlus }
    table.insert(Line._sidingDefs, def)
    saveSidings()
    return def
end

-- Mark the platform the train stands at as "turn here": cab change on the
-- platform, back over a crossover onto the other track.
function Line.AddPlatformTurn(consist, name)
    local st = Line.GetState(consist)
    if not st or not st.at or st.at.siding then return nil, "встань у платформы" end
    if not st.stopped then return nil, "остановись" end
    local pl = st.at
    name = (name and name ~= "") and name or ("Оборот с платформы ст. " .. pl.station.name)
    Line.SidingDefs()
    for i = #Line._sidingDefs, 1, -1 do
        local d = Line._sidingDefs[i]
        if d.name == name or (d.kind == "platform" and d.station == pl.station.id and d.from == pl.index) then
            table.remove(Line._sidingDefs, i)
        end
    end
    local def = { name = name, kind = "platform", station = pl.station.id, from = pl.index }
    table.insert(Line._sidingDefs, def)
    saveSidings()
    return def, pl
end

function Line.RemoveSiding(name)
    Line.SidingDefs()
    for i = #Line._sidingDefs, 1, -1 do
        if Line._sidingDefs[i].name == name then
            table.remove(Line._sidingDefs, i)
            saveSidings()
            return true
        end
    end
    return false
end

-- Ordered list of stations (by station index). Empty table if not ready yet.
function Line.GetStations()
    if not build() then return {} end
    return cache.stations
end

function Line.GetStation(id)
    if not build() then return end
    return cache.byId[id]
end

-- +1: trains on this platform index go up the station list, -1: down.
function Line.OrderDir(platformIndex)
    build()
    return (cache.orderDir and cache.orderDir[platformIndex]) or (platformIndex == 1 and 1 or -1)
end

-- Next platform in line order after `platform` (same platform index). nil at a terminal.
function Line.NextPlatform(platform)
    if not build() or not platform then return end
    local st = cache.stations[platform.station.order + Line.OrderDir(platform.index)]
    return st and st.platforms[platform.index]
end

-- Lowercase for Cyrillic too (string.lower only handles ASCII)
function Line.Lower(s)
    s = string.lower(s)
    return (s:gsub("\208([\144-\175])", function(c)          -- А..Я (D0 90..AF)
        local b = c:byte()
        if b < 160 then return "\208" .. string.char(b + 32) end   -- А..П -> а..п (D0 B0..BF)
        return "\209" .. string.char(b - 32)                       -- Р..Я -> р..я (D1 80..8F)
    end):gsub("\208\129", "\209\145"))                        -- Ё -> ё
end

-- Station by id or name prefix ("окс", "108")
function Line.FindStation(query)
    if not query or query == "" then return end
    local q = Line.Lower(query)
    for _, st in ipairs(Line.GetStations()) do
        if tostring(st.id) == q or string.find(Line.Lower(st.name), q, 1, true) == 1 then return st end
    end
end

-- Line time in seconds: the same clock the station clocks show (UTC-based, as
-- Metrostroi draws them with os.date("!...")). Use Line.FormatTime to print.
--
-- Metrostroi bug worked around here: its time globals go to clients as 32-bit
-- floats, and "MetrostroiTY" (~1.8e9) loses up to ±64 s on the way (−32 s at
-- UTC+1). The server computes with exact values, so its Metrostroi.GetSyncTime()
-- differs from what every player's station clocks show. We repeat the client's
-- math with the same float32 rounding, so the timetable matches the clocks.
local function f32(x)
    if x == 0 then return 0 end
    local m, e = math.frexp(x)                         -- x = m * 2^e, 0.5 <= |m| < 1
    return math.ldexp(math.floor(m * 16777216 + 0.5) / 16777216, e)   -- 24-bit mantissa
end

function Line.Now()
    local ty = GetGlobalFloat("MetrostroiTY", 0)
    if ty == 0 then
        return Metrostroi.GetSyncTime and Metrostroi.GetSyncTime() or os.time()
    end
    local T0 = f32(GetGlobalFloat("MetrostroiT0", 0)) + f32(ty)
    local T1 = f32(GetGlobalFloat("MetrostroiT1", CurTime()))
    local dT = (os.time() - T0 + (CurTime() % 1.0)) - (CurTime() - T1)
    return os.time() - dT
end

function Line.FormatTime(t, withSeconds)
    return os.date(withSeconds == false and "!%H:%M" or "!%H:%M:%S", math.floor(t))
end

-- The other platform of the same station (where a train departs after turnover).
function Line.OppositePlatform(platform)
    if not platform then return end
    if platform.siding then return platform.opposite end
    return platform.station.platforms[platform.index == 1 and 2 or 1]
end

-- Platform the train stands along whichever way its cab faces (GetState's `at`
-- only knows platforms used in the cab's direction). Returns platform, and
-- true when the cab faces against the platform's direction of travel.
function Line.PlatformUnder(st)
    if not st or not st.onTrack or not build() then return end
    if st.at and not st.at.siding then return st.at, false end
    for _, pl in ipairs(cache.platforms) do
        if pl.siding or pl.path ~= st.path then continue end
        local lo = math.min(pl.xStart, pl.xEndRaw or pl.xEnd) - STOP_OVERRUN
        local hi = math.max(pl.xStart, pl.xEndRaw or pl.xEnd) + STOP_OVERRUN
        if st.x >= lo and st.x <= hi then return pl, pl.dir ~= st.dirPlus end
    end
end

-- Marked turnback dead end the train stands in (either way the cab faces:
-- before or after the cab change), or nil.
function Line.SidingUnder(st)
    if not st or not st.onTrack or not build() then return end
    if st.at and st.at.siding then return st.at end
    for _, sd in ipairs(cache.sidings or {}) do
        if sd.path == st.path and math.abs(st.x - sd.xEnd) <= SIDING_ACCEPT + STOP_OVERRUN then return sd end
    end
end

-- Distance between two stop marks in metres, if both are on the same track path.
function Line.Distance(a, b)
    if not a or not b or a.path ~= b.path then return end
    return math.abs(b.xEnd - a.xEnd)
end

-- Normative run time stop mark -> stop mark, seconds (Metrostroi's own estimate:
-- 82% of the ARS limit on every section + 25 s for acceleration/braking).
-- nil if it can't be computed (different paths, no ARS data).
local travelCache = setmetatable({}, { __mode = "k" })
function Line.TravelTime(a, b)
    if not a or not b or not a.node or not b.node or a.path ~= b.path then return end
    travelCache[a] = travelCache[a] or {}
    local c = travelCache[a][b]
    if c == nil then
        local ok, t = pcall(Metrostroi.GetTravelTime, a.node, b.node)
        c = (ok and isnumber(t) and t > 0) and (t + 25) or false
        travelCache[a][b] = c
    end
    return c or nil
end

--------------------------------------------------------------------------------
-- Consists
--------------------------------------------------------------------------------
local function isWagon(e)
    return IsValid(e) and (e.Base == "gmod_subway_base") and not e.NoTrain
end

local consistCache, consistTime = {}, -1

-- All consists on the map. A consist = electrically connected wagons.
function Line.GetConsists()
    if consistTime == CurTime() then return consistCache end
    local seen, list = {}, {}
    for _, e in ipairs(ents.FindByClass("gmod_subway_*")) do
        if not isWagon(e) or seen[e] then continue end
        local wagons = {}
        for _, w in ipairs(e.WagonList or { e }) do
            if isWagon(w) and not seen[w] then seen[w] = true; wagons[#wagons + 1] = w end
        end
        if not seen[e] then seen[e] = true; wagons[#wagons + 1] = e end
        local id = math.huge
        for _, w in ipairs(wagons) do id = math.min(id, w:EntIndex()) end
        list[#list + 1] = { id = id, wagons = wagons }
    end

    -- Coupling / uncoupling changes the id: carry the per-consist memory over
    -- (where it stopped, what it passed) from the id most of its wagons had.
    Line._wagonOwner = Line._wagonOwner or setmetatable({}, { __mode = "k" })
    local owner = Line._wagonOwner
    for _, c in ipairs(list) do
        if not Line._memory or Line._memory[c.id] then continue end
        local count, best, bestN = {}, nil, 0
        for _, w in ipairs(c.wagons) do
            local o = owner[w]
            if o and o ~= c.id then
                count[o] = (count[o] or 0) + 1
                if count[o] > bestN then best, bestN = o, count[o] end
            end
        end
        if best and Line._memory[best] then
            -- shallow copy: platforms must stay the same objects (compared with ==)
            local m = {}
            for k, v in pairs(Line._memory[best]) do m[k] = v end
            Line._memory[c.id] = m
        end
    end
    for _, c in ipairs(list) do
        for _, w in ipairs(c.wagons) do owner[w] = c.id end
    end

    consistCache, consistTime = list, CurTime()
    return list
end

function Line.GetConsist(id)
    for _, c in ipairs(Line.GetConsists()) do
        if c.id == id then return c end
    end
end

-- Consist the player drives / sits in / stands on.
function Line.GetPlayerConsist(ply)
    local veh = ply:InVehicle() and ply:GetVehicle()
    local wagon = IsValid(veh) and veh:GetParent()
    if not isWagon(wagon) then wagon = ply:GetGroundEntity() end
    if not isWagon(wagon) then return end
    for _, c in ipairs(Line.GetConsists()) do
        for _, w in ipairs(c.wagons) do
            if w == wagon then return c end
        end
    end
end

-- Head wagon: the one with a driver, else a cab wagon at an end of the consist.
local function findHead(consist)
    for _, w in ipairs(consist.wagons) do
        local drv = w.GetDriver and w:GetDriver()
        if IsValid(drv) then return w, drv end
    end
    -- a bot driver (Dispatcher.Driver) drives from its wagon's cab
    for _, w in ipairs(consist.wagons) do
        if w.DispatcherBot then return w end
    end
    for _, w in ipairs(consist.wagons) do
        if IsValid(w.DriverSeat) and (not IsValid(w.FrontTrain) or not IsValid(w.RearTrain)) then return w end
    end
    return consist.wagons[1]
end

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------
-- Per consist (not per head wagon: the head changes when the driver changes cabs)
Line._memory = Line._memory or {}
local memory = Line._memory

function Line.GetMemory(consist)
    local mem = memory[consist.id] or {}
    memory[consist.id] = mem
    return mem
end

local function locate(path, x, dirPlus)
    local s = dirPlus and 1 or -1
    local at, stop, best
    for _, pl in ipairs(cache.platforms) do
        if pl.path ~= path or pl.dir ~= dirPlus then continue end
        local toEnd     = (pl.xEnd - x) * s
        local fromStart = (x - pl.xStart) * s
        if toEnd < -STOP_OVERRUN then continue end
        if fromStart >= 0 and (not at or at.siding) then at = pl end   -- a real platform wins
        if not best or toEnd < best then best, stop = toEnd, pl end
    end
    return at, stop, best
end

--[[ Line.GetState(consist) ->
{
    consist, head, driver,          -- head wagon and its driver (Player or nil)
    wagons      = 6,
    onTrack     = true,             -- false: off the rail network (depot props, etc.)
    path, x,                        -- raw track position of the cab end (avoid using outside line.lua)
    dirPlus     = true,             -- raw direction, cab-forward
    speed       = 54.2,             -- km/h
    stopped     = false,
    doors       = { left = false, right = true },
    at          = Platform | nil,   -- platform the head is currently along
    stop        = Platform | nil,   -- next stop mark ahead (may be `at`)
    distToStop  = 312.5 | nil,      -- metres to `stop` mark; nil if unknown (other track path)
    last        = Platform | nil,   -- last platform the train stopped at
}
]]
-- Many modules ask for the same train's state within one server tick (events,
-- routes, schedule, HUD, invitations): it is computed at most every 0.1 s per
-- train. Each computation is a Metrostroi track lookup for the cab.
local stateCache = setmetatable({}, { __mode = "k" })
local computeState
function Line.GetState(consist)
    if not consist then return end
    local c = stateCache[consist]
    if c and CurTime() - c.t < 0.1 then return c.st end
    local st = computeState(consist)
    stateCache[consist] = { t = CurTime(), st = st }
    return st
end

function computeState(consist)
    if not build() or not consist then return end
    local head, driver = findHead(consist)
    if not IsValid(head) then return end


    local st = {
        consist = consist,
        head    = head,
        driver  = driver,
        wagons  = #consist.wagons,
        speed   = math.abs(head.Speed or 0),
        doors   = { left = head.LeftDoorsOpen == true, right = head.RightDoorsOpen == true },
    }
    -- a bot drives it (Dispatcher.Driver); driven = a player or a bot is at the controls
    st.bot = head.DispatcherBot and Dispatcher.Driver and Dispatcher.Driver.Bots[head] or nil
    st.driven = IsValid(driver) or st.bot ~= nil
    st.stopped = st.speed < STOP_SPEED

    local mem = Line.GetMemory(consist)
    st.last = mem.last

    -- Near switches / parallel tracks several track paths can be under the cab.
    -- Pick: the one along a platform > the one we were on before > the nearest.
    local cabSign = Line.CabSign(head)
    local front = Line.CabEnd(head)
    local positions = Metrostroi.GetPositionOnTrack(front, head:GetAngles())
    st.onTrack = positions[1] ~= nil
    if not st.onTrack then return st end

    local pos, at, stop, dist
    for i, p in ipairs(positions) do
        -- distance = units from the track axis (incl. height of the body); a parallel
        -- track is ~200 units away, a switch branch that we are actually on is close
        if p.distance > positions[1].distance + 100 then break end
        local dirPlus = (p.forward == (cabSign > 0))
        local a, s, d = locate(p.path, p.x, dirPlus)
        local score = (a and 3 or 0) + (p.path == mem.path and 2 or 0) + (s and 1 or 0)
        if not pos or score > pos.score then
            pos = { p = p, dirPlus = dirPlus, score = score }
            at, stop, dist = a, s, d
        end
    end
    if not pos then
        local p = positions[1]
        pos = { p = p, dirPlus = (p.forward == (cabSign > 0)) }
        at, stop, dist = locate(p.path, p.x, pos.dirPlus)
    end
    st.path, st.x, st.dirPlus = pos.p.path, pos.p.x, pos.dirPlus
    st.trackCandidates = #positions
    mem.path = st.path
    st.at = at
    if at and not at.siding then mem.passed = at end   -- passed through, stopped or not
    if stop then
        st.stop, st.distToStop = stop, dist
    elseif mem.passed then
        -- The next platform is on another track path (after a switch / path split):
        -- we know which one by line order, but not the exact distance.
        st.stop = Line.NextPlatform(mem.passed)
    end
    return st
end

--------------------------------------------------------------------------------
-- Cars on the track: where every car stands in track terms (raw path + x, m),
-- for "is something on this stretch / switch" without world distances.
--   { { cid, wagon, path, lo, hi }, ... }  one entry per path a car is on;
--   a car across a join has one entry per side (that end only: lo == hi).
--------------------------------------------------------------------------------
local spansCache, spansTime = nil, 0
function Line.CarSpans()
    if spansCache and CurTime() - spansTime < 0.25 then return spansCache end
    local list = {}
    for _, c in ipairs(Line.GetConsists()) do
        for _, w in ipairs(c.wagons) do
            local ends = {}   -- [path] = { x... }
            for _, ex in ipairs({ w:OBBMins().x, w:OBBMaxs().x }) do
                local cands = Line.WagonEndOnTrack(w, ex)
                for _, p in ipairs(cands) do
                    -- same rule as GetState: a parallel track is ~200 units further away
                    if p.distance > cands[1].distance + 100 then break end
                    ends[p.path] = ends[p.path] or {}
                    table.insert(ends[p.path], p.x)
                end
            end
            for path, xs in pairs(ends) do
                list[#list + 1] = { cid = c.id, wagon = w, path = path,
                                    lo = math.min(unpack(xs)), hi = math.max(unpack(xs)) }
            end
        end
    end
    spansCache, spansTime = list, CurTime()
    return list
end

-- First car (other than consist `exceptCid`) on raw `path` within [x1, x2] m: its span, or nil
function Line.CarOn(path, x1, x2, exceptCid)
    if x1 > x2 then x1, x2 = x2, x1 end
    for _, s in ipairs(Line.CarSpans()) do
        if s.path == path and s.cid ~= exceptCid and s.hi >= x1 and s.lo <= x2 then return s end
    end
end

function Line.GetPlayerState(ply)
    return Line.GetState(Line.GetPlayerConsist(ply))
end

--------------------------------------------------------------------------------
-- Arrive / depart events
--------------------------------------------------------------------------------
local nextTick = 0
hook.Add("Think", "Dispatcher_LineEvents", function()
    if CurTime() < nextTick then return end
    nextTick = CurTime() + 0.25
    if not build() then return end

    for _, c in ipairs(Line.GetConsists()) do
        local st = Line.GetState(c)
        if not st or not st.driven then continue end
        local mem = Line.GetMemory(c)

        -- Arrival: the time is when the train first came to a stop at the platform;
        -- it counts once it has stood for a second (speed jitters at rest) or the
        -- doors are opened.
        local arrivedNow
        if st.at and mem.arrived ~= st.at then
            if st.stopped then
                if not mem.stopSince or mem.stopSince.pl ~= st.at then
                    mem.stopSince = { pl = st.at, t = Line.Now(), ct = CurTime() }
                end
                arrivedNow = CurTime() - mem.stopSince.ct >= 1 or st.doors.left or st.doors.right
            else
                mem.stopSince = nil
            end
        end

        if arrivedNow then
            local t = mem.stopSince.t
            mem.arrived, mem.last, mem.moveStart, mem.arrivedHead, mem.stopSince = st.at, st.at, nil, st.head, nil
            local err = st.stop == st.at and st.distToStop or nil
            hook.Run("Dispatcher_Arrive", c, st, st.at, err, t)
        elseif mem.arrived then
            -- Departure time = when the train started moving, not when the head
            -- cleared the platform (that is 15+ m and several seconds later).
            -- Creeping up to the stop mark and stopping again resets it.
            if st.stopped then
                mem.moveStart = nil
            elseif not mem.moveStart and st.speed > MOVE_SPEED then
                mem.moveStart = Line.Now()
            end
            local pl = mem.arrived
            -- A siding is left the other way round, after a cab change (the head is
            -- now the other end of the train): moving at all = departed.
            -- A platform: the head has left it AND the train has moved (a cab change
            -- while standing at a platform must not count as a departure).
            local departed
            if pl.siding then
                -- creeping up to the buffer with the same cab is not a departure;
                -- out after a cab change, or on past the mark with the same cab
                -- (Заря т4 -> the depot behind it) is
                departed = mem.moveStart ~= nil and (st.head ~= mem.arrivedHead or st.at ~= pl)
            else
                -- left it FORWARD: the head beyond the stop mark (+ overrun) on its
                -- path, or on another path. Backing up to the mark after an overrun,
                -- or creeping up to it, is not a departure.
                local ahead = true
                if st.path == pl.path then
                    ahead = (st.x - pl.xEnd) * (pl.dir and 1 or -1) > STOP_OVERRUN
                end
                -- ...or the other cab: changed cabs and left backwards (Перловская:
                -- from 104/1 back into т3)
                departed = st.at ~= pl and mem.moveStart ~= nil and (ahead or st.head ~= mem.arrivedHead)
            end
            if departed then
                mem.arrived = nil
                hook.Run("Dispatcher_Depart", c, st, pl, mem.moveStart)
                mem.moveStart = nil
            end
        end
    end
end)
