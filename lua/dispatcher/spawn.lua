--------------------------------------------------------------------------------
-- Dispatcher.Spawn — put a broken (cold, unmanned) train on the track ahead of
-- a train, for the "take the failed train to the depot" scenario.
--
--   SP.SpawnBrokenAhead(consist, opts) -> info | nil, reason
--     opts.minAhead / maxAhead  metres ahead of the cab (default 400 / 3500)
--     opts.station = true       place it at the next platform (stop mark as anchor)
--
-- The broken train is as long as the rescuing one (same number of cars), of a
-- series picked from SP.Families: any older series (the older, the rarer) or a
-- slightly newer similar one. It is spawned "fully started" with a traction
-- drive failure (SP.MakeBroken). Its spot is straight, free of switches and trains.
--------------------------------------------------------------------------------
local Line = Dispatcher.Line
local SP = Dispatcher.Spawn or {}
Dispatcher.Spawn = SP

local U2M = 0.01905

-- Series that couple with each other (standard Metrostroi coupler). Head car,
-- intermediate car, year (approximate start of production / modernisation).
-- Яуза (81-720), Юбилейный (81-722) and Ока (81-760) are left out on purpose.
SP.Families = {
    { head = "gmod_subway_81-702",       interim = "gmod_subway_81-702_int",  year = 1955, name = "81-702 (Д)" },
    { head = "gmod_subway_81-703",       interim = "gmod_subway_81-703_int",  year = 1959, name = "81-703 (Е)" },
    { head = "gmod_subway_81-502",       interim = "gmod_subway_81-501",      year = 1966, name = "81-502 (Ема)" },
    { head = "gmod_subway_81-502k",      interim = "gmod_subway_81-501k",     year = 1966, name = "81-502К" },
    { head = "gmod_subway_em508",        interim = "gmod_subway_em509",       year = 1969, name = "Ем-508" },
    { head = "gmod_subway_ezh",          interim = "gmod_subway_ezh1",        year = 1970, name = "Еж" },
    { head = "gmod_subway_ezh3",         interim = "gmod_subway_em508t",      year = 1973, name = "Еж3" },
    { head = "gmod_subway_81-717_mvm",   interim = "gmod_subway_81-714_mvm",  year = 1976, name = "81-717 (МВМ)" },
    { head = "gmod_subway_81-717_lvz",   interim = "gmod_subway_81-714_lvz",  year = 1978, name = "81-717 (ЛВЗ)" },
    { head = "gmod_subway_81-718",       interim = "gmod_subway_81-719",      year = 1991, name = "81-718 (ТИСУ)" },
    { head = "gmod_subway_81-717_2",     interim = "gmod_subway_81-714_mvm",  year = 1993, name = "81-717.2" },
    { head = "gmod_subway_81-717_5m",    interim = "gmod_subway_81-714_5m",   year = 1993, name = "81-717.5М" },
    { head = "gmod_subway_81-717_5a",    interim = "gmod_subway_81-714_5a",   year = 1995, name = "81-717.5А" },
    { head = "gmod_subway_ezh3ru1",      interim = "gmod_subway_em508tru1",   year = 1996, name = "Еж3 РУ1" },
    { head = "gmod_subway_81-7175p",     interim = "gmod_subway_81-7145p",    year = 1999, name = "81-717.5П" },
    { head = "gmod_subway_81-540_1",     interim = "gmod_subway_81-541_1",    year = 2004, name = "81-540.1" },
    { head = "gmod_subway_81-540_2_lvz", interim = "gmod_subway_81-714_lvz",  year = 2006, name = "81-540.2 (ЛВЗ)" },
    { head = "gmod_subway_81-540_2k",    interim = "gmod_subway_81-541_2k",   year = 2006, name = "81-540.2К" },
    { head = "gmod_subway_81-540_8",     interim = "gmod_subway_81-541_8",    year = 2008, name = "81-540.8" },
    { head = "gmod_subway_81-717_6",     interim = "gmod_subway_81-714_6",    year = 2009, name = "81-717.6" },
}

local function installed(class) return scripted_ents.GetStored(class) ~= nil end

-- Family of a consist: by the class of its head (driven) wagon, else any wagon
function SP.FamilyOf(consist, head)
    local classes = {}
    if IsValid(head) then classes[1] = head:GetClass() end
    for _, w in ipairs(consist.wagons) do classes[#classes + 1] = w:GetClass() end
    for _, cls in ipairs(classes) do
        for _, f in ipairs(SP.Families) do if f.head == cls then return f end end
    end
    for _, cls in ipairs(classes) do
        for _, f in ipairs(SP.Families) do if f.interim == cls then return f end end
    end
end

-- Families a train of family `f` can meet broken on the line: any older series,
-- and newer ones only if close in time (similar trains, e.g. 81-718 for an 81-717).
local NEWER_MAX = 20   -- years

function SP.Compatible(f)
    local list = {}
    for _, c in ipairs(SP.Families) do
        if c.year <= f.year + NEWER_MAX and installed(c.head) and installed(c.interim) then list[#list + 1] = c end
    end
    return list
end

-- How likely a series is: the own generation most, older ones rarer and rarer
-- (halving every 5 years: 81-702 for an 81-717 is very unlikely), a bit newer
-- ones nearly as likely as the own one.
local function weight(c, f)
    if c.year <= f.year then return 10 * 0.5 ^ ((f.year - c.year) / 5) end
    return 10 * 0.9 ^ ((c.year - f.year) / 5)
end

function SP.PickFamily(f)
    local list = SP.Compatible(f)
    if #list == 0 then return end
    local total = 0
    for _, c in ipairs(list) do c._w = weight(c, f); total = total + c._w end
    local r = math.random() * total
    for _, c in ipairs(list) do
        r = r - c._w
        if r <= 0 then return c end
    end
    return list[#list]
end

--------------------------------------------------------------------------------
-- Track geometry (Metrostroi paths: arrays of nodes with x in metres)
--------------------------------------------------------------------------------
local function nodeIndex(path, x)
    local lo, hi = 1, #path
    if x <= path[1].x then return 1 end
    while hi - lo > 1 do
        local mid = math.floor((lo + hi) / 2)
        if path[mid].x <= x then lo = mid else hi = mid end
    end
    return lo
end

-- World position and direction (towards +x) of a point on a path
function SP.TrackAt(path, x)
    local i = nodeIndex(path, x)
    local n = path[i]
    if not n.length or n.length <= 0 then
        local p = path[i - 1] or n
        return n.pos, p.dir
    end
    local t = math.Clamp((x - n.x) / n.length, 0, 1)
    return n.pos + n.vec * t, n.dir
end

-- Horizontal bend (degrees) of the path between x1 and x2
local function bend(path, x1, x2)
    if x1 > x2 then x1, x2 = x2, x1 end
    local i1, i2 = nodeIndex(path, x1), nodeIndex(path, x2)
    local d0 = path[i1].dir
    if not d0 then return 0 end
    d0 = Vector(d0.x, d0.y, 0):GetNormalized()
    local worst = 0
    for i = i1, i2 do
        local d = path[i].dir
        if d and d:LengthSqr() > 0 then
            d = Vector(d.x, d.y, 0):GetNormalized()
            worst = math.max(worst, math.deg(math.acos(math.Clamp(d0:Dot(d), -1, 1))))
        end
    end
    return worst
end

-- Where switches / joins are on raw `path` (x, m), from the track graph: every
-- switch standing on it or serving a join of it, and joins without a switch
local function switchXs(path)
    local G = Dispatcher.Graph
    local g = G and G.Get()
    local xs = {}
    if not g then return xs end
    for _, sw in ipairs(ents.FindByClass("gmod_track_switch")) do
        for _, p in ipairs(G.SwitchPoints(sw)) do
            if p.path == path then xs[#xs + 1] = p.x end
        end
    end
    local P = g.paths[path.id]
    if P then
        for _, J in ipairs(P.junctions) do xs[#xs + 1] = J.hostX end
        if P.ends.start then xs[#xs + 1] = 0 end
        if P.ends["end"] then xs[#xs + 1] = P.length end
    end
    return xs
end

-- Is the stretch [x1, x2] of `path` a good place: straight, no switches, no trains.
-- All along the track (m): a train on a parallel track does not get in the way.
local SWITCH_CLEAR = 60     -- m
local TRAIN_CLEAR  = 150    -- m
local MAX_BEND     = 2      -- degrees over the whole train

local function goodStretch(path, x1, x2, switches)
    if x1 > x2 then x1, x2 = x2, x1 end
    if x1 < 5 or x2 > path.length - 5 then return false, "конец пути" end
    if bend(path, x1, x2) > MAX_BEND then return false, "кривая" end
    for _, x in ipairs(switches or {}) do
        if x > x1 - SWITCH_CLEAR and x < x2 + SWITCH_CLEAR then return false, "стрелка" end
    end
    if Line.CarOn(path, x1 - TRAIN_CLEAR, x2 + TRAIN_CLEAR) then return false, "поезд" end
    return true
end

-- Platforms of the path, to keep a tunnel spot off them
local function onPlatform(path, x1, x2)
    if x1 > x2 then x1, x2 = x2, x1 end
    for _, st in ipairs(Line.GetStations()) do
        for _, pl in pairs(st.platforms) do
            if pl.path == path then
                local a, b = math.min(pl.xStart, pl.xEnd) - 20, math.max(pl.xStart, pl.xEnd) + 20
                if x2 > a and x1 < b then return pl end
            end
        end
    end
end

--------------------------------------------------------------------------------
-- The fault: traction drive failure. After the car's own think the bogeys get no
-- motor power: no traction and no electric braking. Everything else (lights,
-- control, pneumatics — so it brakes from the rescuer's brake line) works.
--------------------------------------------------------------------------------
function SP.MakeBroken(ent)
    if not IsValid(ent) or ent.DispatcherBroken then return end
    ent.DispatcherBroken = true
    local orig = ent.Think
    ent.Think = function(self, ...)
        local r = orig(self, ...)
        if self.DispatcherBroken then
            if IsValid(self.FrontBogey) then self.FrontBogey.MotorPower = 0 end
            if IsValid(self.RearBogey) then self.RearBogey.MotorPower = 0 end
        end
        return r
    end
end

-- The head car's cab as a driver left it when the train stopped on the line:
-- reverser handle in and forward, driver's brake valve connected (разобщительный
-- кран open) and in its last position, ARS / ALS on. The names are the 81-717 family's (other series that
-- lack one of them simply skip it).
function SP.ActivateCab(ent)
    if not IsValid(ent) then return end
    local function set(sys, input, v)
        if istable(sys) and sys.TriggerInput then pcall(sys.TriggerInput, sys, input, v) end
    end
    if ent.OnButtonPress and (ent.KVWrenchMode or 0) == 0 then pcall(ent.OnButtonPress, ent, "KVWrenchKV") end
    set(ent.KV, "ReverserSet", 1)
    set(ent.DriverValveDisconnect, "Set", 1)
    set(ent.DriverValveBLDisconnect, "Set", 1)
    set(ent.DriverValveTLDisconnect, "Set", 1)
    -- driver's brake valve in its last position (Metrostroi clamps to the
    -- valve's own last one: 5 for the 334, 7 for the 013, 6 on the 720/722)
    set(ent.Pneumatic, "BrakeSet", 99)
    set(ent.ALS, "Set", 1)
    set(ent.ARS, "Set", 1)
    set(ent.PB, "Set", 1)   -- vigilance pedal held: no ARS beeping / braking with nobody in the cab
    set(ent.L_2, "Set", 1)  -- cab lights (the spawner turns on the saloon, panel lights and headlights, not these)
end

-- The fault survives a save / load (Metrostroi Dedicated Save)
hook.Add("MetrostroiSave_Save", "Dispatcher_Broken", function(ext, cars, index)
    local list = {}
    for _, car in ipairs(cars) do if car.DispatcherBroken and index[car] then list[#list + 1] = index[car] end end
    if #list > 0 then ext.dispatcher_broken = list end
end)
hook.Add("MetrostroiSave_Load", "Dispatcher_Broken", function(ext, cars)
    for _, i in ipairs(ext.dispatcher_broken or {}) do SP.MakeBroken(cars[i]) end
end)

--------------------------------------------------------------------------------
-- Spawning (same steps as Metrostroi's train spawner tool)
--------------------------------------------------------------------------------
local function spawnerValue(set)
    if set[1] == "SpawnMode" then return 1 end          -- "Запущен полностью": a train that stopped on the line
    if set[3] == "List" then
        -- skin lists (Texture / PassTexture / CabTexture) give their options by a
        -- function and take the skin's NAME, not an index: one random skin of the
        -- series for the whole train (an index matched nothing and every car kept
        -- its own random livery)
        if isfunction(set[4]) then
            local ok, opts = pcall(set[4])
            local keys = {}
            for k in pairs(ok and istable(opts) and opts or {}) do keys[#keys + 1] = k end
            if #keys > 0 then return keys[math.random(#keys)] end
        end
        return 1
    end
    if set[3] == "Boolean" then return set[4] == true end
    if set[3] == "Slider" then return set[7] or set[5] or 0 end
end

local function applySpawner(ENT, ent, rot, i, wagnum, settings)
    local sp = ENT.Spawner
    if not sp then return end
    for _, set in ipairs(sp) do
        if not istable(set) or set[1] == nil then continue end
        local val = settings[set[1]]
        local fn = (set[3] == "List" and set[6]) or (set[3] == "Boolean" and set[5]) or (set[3] == "Slider" and set[8])
        if isfunction(fn) then
            pcall(fn, ent, val, rot, i, wagnum)
        elseif val ~= nil then
            if isnumber(val) then ent:SetNW2Int(set[1], val)
            elseif isstring(val) then ent:SetNW2String(set[1], val)
            elseif isbool(val) then ent:SetNW2Bool(set[1], val) end
        end
    end
    if sp.func then pcall(sp.func, ent, i, wagnum, rot) end
    if sp.wagfunc and ent.GenerateWagonNumber then
        pcall(ent.GenerateWagonNumber, ent, function(_, number) return sp.wagfunc(ent, i, number) end)
    end
    if ent.TrainSpawnerUpdate then pcall(ent.TrainSpawnerUpdate, ent) end
    hook.Run("MetrostroiSpawnerUpdate", ent, settings)
    if ent.UpdateTextures then pcall(ent.UpdateTextures, ent) end
end

-- Spawn `wagnum` cars of family `fam`: the head car's front at path x `xFront`,
-- facing `dirPlus` (towards +x of the path), the rest behind it.
--
-- Every car is put on the rails at its own spot along the path (like the save
-- addon restores trains), the next one moved so that the coupling points of
-- the two facing couplers meet, then the couplers are joined directly. No
-- pushing the cars together with motors (that blew one up).
local function couplePoint(c) return c:LocalToWorld(c.CouplingPointOffset or Vector(65, 0, 0)) end

-- flat: level body (before Spawn). Metrostroi ties each bogey to the body by an
-- axis constraint that keeps their relative pitch from the moment the car is
-- created, and gives the rear bogey (turned 180) its angle by adding angles —
-- right only for a level body. Created on a gradient, the far bogeys stay
-- crooked for good. So: create level, tilt to the gradient after.
local function placeCar(ent, path, xCenter, s, rot, flat)
    local pos, dir = SP.TrackAt(path, xCenter)
    local fwd = dir * (s * (rot and -1 or 1))
    ent:SetPos(pos + Vector(0, 0, 60))
    -- keep the gradient: with the body level on a slope the end bogeys sink into or float above the rails
    local a = fwd:Angle()
    ent:SetAngles(Angle(flat and 0 or a.p, a.y, 0))
    for _, part in ipairs({ ent.FrontBogey, ent.RearBogey, ent.FrontCouple, ent.RearCouple }) do
        if IsValid(part) and part.SpawnPos then
            part:SetPos(ent:LocalToWorld(part.SpawnPos))
            if part.SpawnAng then part:SetAngles(ent:LocalToWorldAngles(part.SpawnAng)) end
        end
    end
    return dir * s   -- travel direction of the train
end

-- Rebuild the bogey-to-body hinge with the car already on the gradient.
-- Metrostroi's constraint.Axis keeps the relative pitch of the moment it was
-- made; however the car was created, a bogey can end up held level (or tilted
-- the wrong way) on a slope. Put each bogey exactly where it belongs under its
-- body (right after a rerail, the car still frozen), drop the old hinge and make a
-- new one with the same parameters Metrostroi uses.
local function rehingeBogeys(t)
    if not IsValid(t) or t.NoPhysics then return end
    for _, b in ipairs({ t.FrontBogey, t.RearBogey }) do
        if IsValid(b) and b.SpawnPos and b.SpawnAng then
            for _, c in ipairs(constraint.FindConstraints(b, "Axis") or {}) do
                if (c.Ent1 == t or c.Ent2 == t) and IsValid(c.Constraint) then c.Constraint:Remove() end
            end
            b:SetPos(t:LocalToWorld(b.SpawnPos))
            b:SetAngles(t:LocalToWorldAngles(b.SpawnAng))
            constraint.Axis(b, t, 0, 0, Vector(0, 0, 0), Vector(0, 0, 0), 0, 0, 0, 1, Vector(0, 0, 1), false)
        end
    end
end

local function removeAll(trains)
    for _, t in ipairs(trains) do if IsValid(t) then t:Remove() end end
end

function SP.SpawnTrain(fam, wagnum, path, xFront, dirPlus, owner, onFail)
    local ENTH = scripted_ents.Get(fam.head)
    if not ENTH then return nil, "серия не установлена" end
    local s = dirPlus and 1 or -1
    local settings = {}
    for _, set in ipairs(ENTH.Spawner or {}) do
        -- some series have separator entries without a name in the list
        if istable(set) and set[1] ~= nil then settings[set[1]] = spawnerValue(set) end
    end

    local trains, rots, pairsToCouple = {}, {}, {}
    local xNextFront = xFront           -- front end of the next car to place (path x)
    for i = 1, wagnum do
        local rot = i > 1 and ((i == wagnum) or math.random() > 0.5)
        local cls = (i == 1 or i == wagnum) and fam.head or fam.interim
        local ent = ents.Create(cls)
        if not IsValid(ent) then break end
        ent.DispatcherSpawned = true
        ent.Owner = owner
        placeCar(ent, path, xNextFront - s * 9.75, s, rot, true)   -- rough spot, level (see placeCar), the model is not loaded yet
        ent:Spawn()
        ent:Activate()
        local len = (ent:OBBMaxs().x - ent:OBBMins().x) * U2M
        if len < 10 then len = 19.5 end
        local xc = xNextFront - s * len / 2
        local tdir = placeCar(ent, path, xc, s, rot)

        -- move it so its front coupler meets the previous car's rear coupler
        local prev = trains[#trains]
        if prev then
            local cPrev = rots[#trains] and prev.FrontCouple or prev.RearCouple
            local cThis = rot and ent.RearCouple or ent.FrontCouple
            if IsValid(cPrev) and IsValid(cThis) then
                local gap = (couplePoint(cPrev) - couplePoint(cThis)):Dot(tdir) * U2M   -- > 0: too far back
                xc = xc + s * (gap - 0.05)
                placeCar(ent, path, xc, s, rot)
                pairsToCouple[#pairsToCouple + 1] = { cPrev, cThis }
            end
        end
        Metrostroi.RerailTrain(ent)

        -- hold it still while everything settles
        ent.IgnoreEngine = true
        for _, b in ipairs({ ent.FrontBogey, ent.RearBogey }) do
            if IsValid(b) then b.BrakeCylinderPressure = 3; b.MotorPower = 0; b.PneumaticBrakeForce = 50000 end
        end

        local n = #trains + 1
        trains[n], rots[n] = ent, rot
        applySpawner(ENTH, ent, rot, i, wagnum, settings)
        ent.FrontAutoCouple = i > 1 and i < wagnum
        ent.RearAutoCouple = true
        xNextFront = xc - s * len / 2
    end
    if #trains == 0 then return nil, "не удалось создать вагоны" end
    if ENTH.Spawner and ENTH.Spawner.postfunc then pcall(ENTH.Spawner.postfunc, trains, wagnum) end
    -- One train, one look. Metrostroi derives a car's version (Moscow / Petersburg
    -- body, ".5", saloon) and livery from its wagon number; every car got its own
    -- random number, so the train came out mixed (and an Е-series train in as many
    -- liveries as cars). The other cars take the head car's version and liveries;
    -- their own numbers stay.
    local head = trains[1]
    if IsValid(head) then
        local tex, ptex = head:GetNW2String("Texture", ""), head:GetNW2String("PassTexture", "")
        for k = 2, #trains do
            local t = trains[k]
            if not IsValid(t) then continue end
            if istable(head.WagonNumberConf) then t.WagonNumberConf = table.Copy(head.WagonNumberConf) end
            if t.TrainSpawnerUpdate then pcall(t.TrainSpawnerUpdate, t) end
            if tex ~= "" then t:SetNW2String("Texture", tex) end
            if ptex ~= "" then t:SetNW2String("PassTexture", ptex) end
            if t.UpdateTextures then pcall(t.UpdateTextures, t) end
        end
    end

    -- put every car on the rails once more after all of them stand: the first
    -- rerail ran before the car was moved to meet its neighbour's coupler, and
    -- the far bogie of the middle cars stayed level on a gradient
    timer.Simple(1, function()
        for _, t in ipairs(trains) do
            if IsValid(t) then Metrostroi.RerailTrain(t); rehingeBogeys(t) end
        end
    end)
    -- couple directly once the rerailer has let go (~1-1.5 s), then release
    timer.Simple(2.5, function()
        for _, p in ipairs(pairsToCouple) do
            local a, b = p[1], p[2]
            if IsValid(a) and IsValid(b) and not a.CoupledEnt and not b.CoupledEnt then pcall(a.Couple, a, b) end
        end
    end)
    timer.Simple(4, function()
        for _, t in ipairs(trains) do
            if IsValid(t) then t.IgnoreEngine = false; SP.MakeBroken(t) end
        end
        SP.ActivateCab(trains[1])
    end)
    -- a bogey the physics twisted while the car was put on the rails (it stays
    -- still, so the fly-off watch below misses it): put that car on the rails
    -- again; still twisted a moment later -> remove the train and try again
    local function crooked(t)
        for _, b in ipairs({ t.FrontBogey, t.RearBogey }) do
            if IsValid(b) and b.SpawnPos and b.SpawnAng then
                local want = t:LocalToWorldAngles(b.SpawnAng)
                local off = b:GetPos():Distance(t:LocalToWorld(b.SpawnPos))
                if off > 25 or b:GetUp():Dot(want:Up()) < 0.9995 or math.abs(b:GetForward():Dot(want:Forward())) < 0.97 then return true end
            end
        end
        return false
    end
    timer.Simple(3.5, function()
        for _, t in ipairs(trains) do
            if IsValid(t) and crooked(t) then Metrostroi.RerailTrain(t); rehingeBogeys(t) end
        end
    end)
    timer.Simple(6, function()
        for _, t in ipairs(trains) do
            if IsValid(t) and crooked(t) then
                MsgC(Color(255, 120, 80), "[Dispatcher] Broken train spawn: a bogey stayed twisted, removed\n")
                removeAll(trains)
                if onFail then onFail() end
                return
            end
        end
    end)
    -- safety: if anything flies off in the first seconds, remove the whole train
    local watchName = "Dispatcher_SpawnWatch_" .. trains[1]:EntIndex()
    timer.Create(watchName, 0.5, 16, function()
        for _, t in ipairs(trains) do
            for _, e in ipairs({ t, t.FrontBogey, t.RearBogey, t.FrontCouple, t.RearCouple }) do
                if IsValid(e) and e:GetVelocity():Length() > 1500 then
                    MsgC(Color(255, 120, 80), "[Dispatcher] Broken train spawn went wrong (physics), removed\n")
                    removeAll(trains)
                    if onFail then onFail() end
                    timer.Remove(watchName)
                    return
                end
            end
        end
    end)
    return trains
end

-- Remove every train spawned by the dispatcher
function SP.RemoveSpawned()
    local n = 0
    for _, e in ipairs(ents.GetAll()) do
        if e.DispatcherSpawned or e.DispatcherBroken then e:Remove(); n = n + 1 end
    end
    return n
end
--------------------------------------------------------------------------------
-- Broken train ahead
--------------------------------------------------------------------------------
local function trainLength(consist)
    local L = 0
    for _, w in ipairs(consist.wagons) do L = L + (w:OBBMaxs().x - w:OBBMins().x) * U2M + 1 end
    return L
end

local function stationBetween(path, x, s)
    -- names of the platforms just behind and ahead of x on this path, in travel direction
    local back, ahead, db, da = nil, nil, math.huge, math.huge
    for _, st in ipairs(Line.GetStations()) do
        for _, pl in pairs(st.platforms) do
            if pl.path == path then
                local d = (pl.xEnd - x) * s
                if d >= 0 and d < da then da, ahead = d, pl end
                if d < 0 and -d < db then db, back = -d, pl end
            end
        end
    end
    return back, ahead
end

function SP.SpawnBrokenAhead(consist, opts)
    opts = opts or {}
    local st = Line.GetState(consist)
    if not st or not st.onTrack then return nil, "поезд не на путях Метростроя" end
    local fam = SP.FamilyOf(consist, st.head)
    if not fam then return nil, "серия твоего поезда не поддерживается (Яуза, Юбилейный, Ока и т.п.)" end
    local pick = SP.PickFamily(fam)
    if not pick then return nil, "нет подходящей установленной серии" end

    local path, s = st.path, st.dirPlus and 1 or -1
    local L = trainLength(consist)
    local switches = switchXs(path)

    local xFront, why
    if opts.station then
        -- next platform ahead long enough: the head car at its stop mark
        local best
        for _, s2 in ipairs(Line.GetStations()) do
            for _, pl in pairs(s2.platforms) do
                local d = (pl.xEnd - st.x) * s
                if pl.path == path and pl.dir == st.dirPlus and d > (opts.minAhead or 300) and pl.length >= L - 10
                    and (not best or d < best.d) then
                    best = { pl = pl, d = d }
                end
            end
        end
        if best then
            local ok, r = goodStretch(path, best.pl.xEnd, best.pl.xEnd - s * L, nil)
            if ok then xFront = best.pl.xEnd else why = r end
        end
    else
        local from, to = opts.minAhead or 400, opts.maxAhead or 3500
        local start = from + math.random() * math.min(600, (to - from) / 2)   -- not always the same spot
        for d = start, to, 10 do
            local xTail = st.x + s * d
            local xF = xTail + s * L
            local ok, r = goodStretch(path, xTail, xF, switches)
            if ok and not onPlatform(path, xTail, xF) then xFront = xF break end
            why = r
        end
    end
    if not xFront then return nil, "впереди нет подходящего места" .. (why and (" (" .. why .. ")") or "") end

    local trains, err = SP.SpawnTrain(pick, #consist.wagons, path, xFront, st.dirPlus, st.driver, opts.onFail)
    if not trains then return nil, err end
    local back, ahead = stationBetween(path, xFront - s * L, s)
    return {
        trains = trains, family = pick, distance = math.abs(xFront - s * L - st.x),
        between = { back, ahead }, atStation = opts.station == true,
    }
end

--------------------------------------------------------------------------------
-- Command: dispatcher_spawn_broken [станция]   (chat: !неисправный)
--------------------------------------------------------------------------------
concommand.Add("dispatcher_spawn_broken", function(ply, _, args)
    if not IsValid(ply) then return end
    if not (game.SinglePlayer() or ply:IsSuperAdmin()) then
        Dispatcher.Chat(ply, "[Dispatcher] Только суперадмин.") return
    end
    local c = Line.GetPlayerConsist(ply)
    if not c then Dispatcher.Chat(ply, "[Dispatcher] Сядь в кабину своего поезда.") return end
    local station = args[1] and (Line.Lower(args[1]) == "станция" or args[1] == "station")
    local info, err = SP.SpawnBrokenAhead(c, { station = station, onFail = function()
        if IsValid(ply) then Dispatcher.Chat(ply, "[Dispatcher] Неисправный поезд встал криво (физика), убран. Попробуй ещё раз.") end
    end })
    if not info then Dispatcher.Chat(ply, "[Dispatcher] Не удалось: " .. err .. ".") return end
    local back, ahead = info.between[1], info.between[2]
    local where
    if info.atStation and ahead then
        where = "на ст. " .. ahead.station.name
    elseif back and ahead then
        where = "на перегоне " .. back.station.name .. " — " .. ahead.station.name
    else
        where = "на пути впереди"
    end
    Dispatcher.Chat(ply, Format("[Dispatcher] Неисправный поезд %s ×%d поставлен %s, в %.0f м впереди.",
        info.family.name, #info.trains, where, info.distance))
end)

concommand.Add("dispatcher_remove_broken", function(ply)
    if IsValid(ply) and not (game.SinglePlayer() or ply:IsSuperAdmin()) then return end
    local n = SP.RemoveSpawned()
    Dispatcher.Chat(ply, Format("[Dispatcher] Убрано вагонов неисправных поездов: %d.", n))
end)

-- Command: dispatcher_repair_broken (chat: !неисправный_починить) — the dispatcher's
-- broken trains get their motors back (for testing a spawned train by driving it)
concommand.Add("dispatcher_repair_broken", function(ply)
    if IsValid(ply) and not (game.SinglePlayer() or ply:IsSuperAdmin()) then return end
    local n = 0
    for _, e in ipairs(ents.GetAll()) do
        if e.DispatcherBroken then e.DispatcherBroken = nil; n = n + 1 end
    end
    Dispatcher.Chat(ply, Format("[Dispatcher] Исправлено вагонов: %d. Убрать их по-прежнему можно !неисправный_убрать.", n))
end)
