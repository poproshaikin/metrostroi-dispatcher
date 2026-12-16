--------------------------------------------------------------------------------
-- Dispatcher.HUD — the driver's on-screen panel, server side
-- (client: autorun/client/dispatcher_hud_cl.lua).
--
--   Dispatcher_HUD    server -> driver, every second while there is a timetable:
--                     a small state for the corner window (JSON)
--   Dispatcher_TT     server -> client, on request: the timetable and the planned
--                     route chain for the big window (compressed JSON)
--   Dispatcher_Msg    server -> client: every dispatcher message (history tab)
--   Dispatcher_TTReq  client -> server: send me the timetable
--
-- Also the shared texts of the timetable (trip titles, stop names, rows), used
-- by the console !график too.
--------------------------------------------------------------------------------
local Line, S = Dispatcher.Line, Dispatcher.Schedule
local H = Dispatcher.HUD or {}
Dispatcher.HUD = H

util.AddNetworkString("Dispatcher_HUD")
util.AddNetworkString("Dispatcher_TT")
util.AddNetworkString("Dispatcher_Msg")
util.AddNetworkString("Dispatcher_TTReq")

local function T(t) return t and Line.FormatTime(t) or nil end
local function short(t) return t and Line.FormatTime(t, false) or "?" end

--------------------------------------------------------------------------------
-- Texts
--------------------------------------------------------------------------------
function H.StopName(s)
    local pl = s.platform
    if pl.siding or pl.depot then return pl.title end
    return Format("%s (%s)", pl.title, pl.index == 1 and "I" or "II")
end

-- One line about a trip: what it is, from where to where, when
function H.TripTitle(n, trip)
    local first, last = trip.stops[1], trip.stops[#trip.stops]
    local real = {}
    for _, s in ipairs(trip.stops) do
        if not s.platform.siding and not s.platform.depot then real[#real + 1] = s end
    end
    local what
    if #real <= 1 and last.platform.siding then
        what = "оборот через " .. last.platform.title
    elseif first.platform.depot then
        what = Format("выход из депо: %s → %s", first.platform.title, real[#real] and real[#real].platform.title or "?")
    elseif last.platform.depot then
        what = Format("%s → %s, заход в депо", real[1] and real[1].platform.title or "?", last.platform.title)
    else
        what = Format("%s → %s, %d ост.", real[1].platform.title, real[#real].platform.title, #real - 1)
        if last.platform.siding then what = what .. ", оборот через " .. last.platform.title end
    end
    return Format("Рейс %d · %s · %s–%s", n, what, short(first.dep), short(last.dep or last.arr))
end

local function dev(d) return d and Format("%+d s", math.Round(d)) or nil end

-- The timetable as plain data: { header, trips = { {title, current, done, stops = {...}} } }
function H.Timetable(a)
    local first, lastTrip = a.trips[1], a.trips[#a.trips]
    local lastStop = lastTrip.stops[#lastTrip.stops]
    local data = {
        header = Format("Наряд: %d рейс(а), %s – %s", #a.trips,
            T(first.stops[1].dep or first.stops[1].arr) or "?", T(lastStop.dep or lastStop.arr) or "?"),
        trips = {},
    }
    for ti, trip in ipairs(a.trips) do
        local tr = { title = H.TripTitle(ti, trip), current = ti == a.ti, done = trip.done and true or false, stops = {} }
        for j, s in ipairs(trip.stops) do
            local notes = {}
            if s.platform.siding then notes[#notes + 1] = "смена кабины" end
            if s.skip then notes[#notes + 1] = "без остановки" end
            if s.missed then notes[#notes + 1] = "ПРОПУЩЕНА" end
            if s.shortDwell then notes[#notes + 1] = "короткая стоянка" end
            if s.hold then notes[#notes + 1] = Format("задержка +%d с", s.hold) end
            if s.restricted then notes[#notes + 1] = Format("ограничение %d км/ч", s.restricted) end
            if s.stopError and math.abs(s.stopError) > 1 then notes[#notes + 1] = Format("знак %+.1f м", s.stopError) end
            tr.stops[j] = {
                here = ti == a.ti and j == trip.cur,
                name = H.StopName(s),
                arr = j > 1 and T(s.arr) or nil, arrDev = s.factArr and s.arr and j > 1 and dev(s.factArr - s.arr) or nil,
                dep = T(s.dep), depDev = s.factDep and s.dep and dev(s.factDep - s.dep) or nil,
                notes = table.concat(notes, ", "),
            }
        end
        data.trips[ti] = tr
    end
    return data
end

--------------------------------------------------------------------------------
-- Corner state
--------------------------------------------------------------------------------
local ORDER_KIND = { turnback = "оборот", skip = "проследовать без остановки", hold = "задержка",
                     restrict = "ограничение скорости" }

local function orderLine(o)
    local where = o.platform and o.platform.title or ""
    local what = ORDER_KIND[o.kind] or o.kind
    if o.kind == "hold" and o.seconds then what = Format("задержка %d с", o.seconds) end
    if o.kind == "restrict" and o.limit then what = Format("не более %d км/ч", o.limit) end
    return Format("Приказ №%d: %s%s", o.id, what, where ~= "" and (" — " .. where) or "")
end

local function chainLine(cid)
    local R = Dispatcher.Routes
    local cc = R and R.Chains and R.Chains[cid]
    local chain = cc and cc.chain
    if not chain or #chain.steps == 0 then return end
    local parts = {}
    for _, step in ipairs(chain.steps) do
        parts[#parts + 1] = step.rev and "смена кабины" or (step.S.name or "?")
    end
    return table.concat(parts, " → ")
end

function H.State(c, st)
    local a = S.GetAssignment(c)
    if not a then return end
    local trip = a.trips[a.ti]
    local t = { now = Line.Now(), tol = S.Tolerance(), tn = #a.trips, ti = math.min(a.ti, #a.trips) }
    if a.finished or not trip then
        t.finished = true
        return t
    end
    t.title = H.TripTitle(a.ti, trip)
    local status = S.GetStatus(c)
    if status and status.stop then
        local s = status.stop
        t.stop = H.StopName(s)
        t.siding = s.platform.siding and true or nil
        if status.plannedDep then
            t.standing, t.time = true, status.plannedDep           -- waiting to depart
            t.dev = status.deviation                               -- how late already (>= 0)
        elseif status.plannedArr then
            t.time, t.eta, t.dev = status.plannedArr, status.eta, status.deviation
        end
        local nxt = trip.stops[(trip.cur or 1) + 1]
        local nextTrip = a.trips[a.ti + 1]
        -- the last stop of the trip (a turnover dead end): the status has no
        -- times. Standing there: its departure; left it: the next trip's first
        -- platform and the departure from it.
        if not nxt and not status.plannedDep and not status.plannedArr then
            if s.dep and not s.factDep then
                t.standing, t.time = true, s.dep
                t.dev = math.max(0, Line.Now() - s.dep)
                if nextTrip then t.after = H.StopName(nextTrip.stops[1]) end
            elseif nextTrip then
                local f = nextTrip.stops[1]
                t.stop, t.siding = H.StopName(f), nil
                t.time, t.label, t.dev = f.dep, "Отпр.", 0
            end
        end
        if t.standing and nxt then t.after = H.StopName(nxt) end
    end
    t.route = chainLine(c.id)
    local O = Dispatcher.Orders
    local o = O and O.Active and O.Active[c.id]
    if o and o.state == "issued" then t.order, t.orderAck = orderLine(o), o.acked and true or nil end
    return t
end

timer.Create("Dispatcher_HUD", 1, 0, function()
    for _, c in ipairs(Line.GetConsists()) do
        local st = Line.GetState(c)
        if not st or not IsValid(st.driver) then continue end
        local t = H.State(c, st)
        if not t then continue end
        net.Start("Dispatcher_HUD")
        net.WriteString(util.TableToJSON(t))
        net.Send(st.driver)
    end
end)

--------------------------------------------------------------------------------
-- Big window: timetable + route chain, on request
--------------------------------------------------------------------------------
function H.SendTimetable(ply)
    local c = Line.GetPlayerConsist(ply)
    local a = c and S.GetAssignment(c)
    local data = a and H.Timetable(a) or { header = "Наряда нет. Встаньте у платформы и напишите !рейс.", trips = {} }
    local R = Dispatcher.Routes
    local cc = c and R and R.Chains and R.Chains[c.id]
    if cc and cc.chain and R.DescribeStep then
        data.chain = {}
        for _, step in ipairs(cc.chain.steps) do data.chain[#data.chain + 1] = R.DescribeStep(step) end
    end
    local raw = util.Compress(util.TableToJSON(data))
    net.Start("Dispatcher_TT")
    net.WriteUInt(#raw, 32)
    net.WriteData(raw, #raw)
    net.Send(ply)
end

local lastReq = {}
net.Receive("Dispatcher_TTReq", function(_, ply)
    if (lastReq[ply] or 0) > CurTime() - 1 then return end   -- at most once a second
    lastReq[ply] = CurTime()
    H.SendTimetable(ply)
end)

-- every dispatcher message also goes to the history tab
hook.Add("Dispatcher_Said", "Dispatcher_HUD", function(ply, text)
    net.Start("Dispatcher_Msg")
    net.WriteString(Line.FormatTime(Line.Now()))
    net.WriteString(text)
    net.Send(ply)
end)

--------------------------------------------------------------------------------
-- Platform departure board (ПУИ, gmod_track_pui): countdown to the departure
--
-- Metrostroi drives the board from its platform: while a train boards there the
-- platform runs a boarding timer (at least 20 s) and shows it, lighting the lamp
-- 8 s before the end and announcing the departure. While a train with a
-- timetable stands at its stop, the dispatcher sets that timer to the planned
-- departure: board, lamp and announcement follow the timetable (late: minus).
--------------------------------------------------------------------------------
local cvBoard = CreateConVar("dispatcher_clock_countdown", "1", FCVAR_ARCHIVE,
    "Platform departure board (ПУИ) counts down to the timetable departure")

-- Every platform entity this train stands at gets the same timer. Maps put a
-- platform in twice (Чапаевская: every one, both on one board): one of the two
-- boards the train and runs a timer, the other has the train but no timer and
-- switches the shared board off every frame — the board blinked. The timer is
-- set once per departure (a second off at most): set again every half second
-- from the dispatcher's clock, the board jumped back and forth.
timer.Create("Dispatcher_ClockCountdown", 0.5, 0, function()
    if not cvBoard:GetBool() then return end
    local Track = Dispatcher.Track
    for cid, a in pairs(S.Assignments) do
        local trip = a.trips[a.ti]
        local s = trip and not a.finished and trip.stops[trip.cur or 1]
        if not (s and s.dep and not s.factDep and not s.platform.siding) then continue end
        local c = Line.GetConsist(cid)
        local st = c and Line.GetState(c)
        if not (st and st.stopped and Line.PlatformUnder(st) == s.platform) then continue end
        local mine, ours, boarding = {}, {}, false
        for _, w in ipairs(c.wagons) do mine[w] = true end
        for _, pe in ipairs(Track.PlatformEnts()) do
            if mine[Track.BoardingTrain(pe) or false] then
                ours[#ours + 1] = pe
                boarding = boarding or Track.BoardTimer(pe) ~= nil
            end
        end
        -- once boarding has begun (doors open): the departure from the timetable
        if boarding then
            local want = CurTime() + (s.dep - Line.Now())
            for _, pe in ipairs(ours) do
                local t = Track.BoardTimer(pe)
                if not t or math.abs(t - want) > 1 then Track.SetBoardTimer(pe, want) end
            end
        end
    end
end)

-- dispatcher_pui (chat: !пуи): what the platform's board shows and what the timetable wants
concommand.Add("dispatcher_pui", function(ply)
    if not IsValid(ply) then return end
    local function say(t) Dispatcher.Chat(ply, "[ДЦХ] " .. t) end
    local c = Line.GetPlayerConsist(ply)
    local st = c and Line.GetState(c)
    local pl = st and Line.PlatformUnder(st)
    if not pl then say("Встань у платформы.") return end
    local pe = pl.ent
    say(Format("Платформа %s [%s]: сущность %s, ПУИ %s", pl.title, pl.key, IsValid(pe) and "есть" or "НЕТ",
        IsValid(pe) and IsValid(pe.PUI) and "есть" or "НЕТ"))
    -- every platform entity boarding this train (and the dispatcher's own)
    local mine = {}
    for _, w in ipairs(c.wagons) do mine[w] = true end
    for _, e in ipairs(Dispatcher.Track.PlatformEnts()) do
        if e == pe or mine[Dispatcher.Track.BoardingTrain(e) or false] then
            say(Format("  сущность #%d%s: таймер %s (через %s с), посадка этого поезда: %s, ПУИ #%s: %s, вкл: %s",
                e:EntIndex(), e == pe and " (диспетчера)" or "", tostring(e.Timer and math.Round(e.Timer, 1)),
                e.Timer and math.Round(e.Timer - CurTime()) or "—", tostring(mine[Dispatcher.Track.BoardingTrain(e) or false] or false),
                IsValid(e.PUI) and e.PUI:EntIndex() or "—", IsValid(e.PUI) and tostring(e.PUI.BoardTime and math.Round(e.PUI.BoardTime)) or "—",
                IsValid(e.PUI) and tostring(e.PUI.Work) or "—"))
        end
    end
    local a = S.GetAssignment(c)
    local trip = a and a.trips[a.ti]
    local s = trip and trip.stops[trip.cur or 1]
    if not s then say("  наряда нет — ПУИ работает по-своему.") return end
    say(Format("  по наряду: остановка %s, отпр %s (через %s с), отправились: %s, это эта платформа: %s",
        s.platform.title, s.dep and Line.FormatTime(s.dep) or "—", s.dep and math.Round(s.dep - Line.Now()) or "—",
        tostring(s.factDep ~= nil), tostring(s.platform == pl)))
end)
