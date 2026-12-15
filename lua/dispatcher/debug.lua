--------------------------------------------------------------------------------
-- Debug tools for Dispatcher.Line
--   dispatcher_stations     list stations/platforms as Line sees them
--   dispatcher_where        print the state of your consist
--   dispatcher_debug 1      live state on screen + arrive/depart in chat
--------------------------------------------------------------------------------
local Line = Dispatcher.Line

local function out(ply, text)
    Dispatcher.Chat(ply, text, HUD_PRINTCONSOLE)
end

local function allowed(ply)
    return not IsValid(ply) or game.SinglePlayer() or ply:IsSuperAdmin()
end

local function plName(pl)
    if not pl then return "-" end
    if pl.depot then return pl.title end
    if pl.siding then return Format("%s [siding of %d/%d]", pl.name, pl.station.id, pl.from) end
    return Format("%s [%d/%d]", pl.station.name, pl.station.id, pl.index)
end

concommand.Add("dispatcher_stations", function(ply)
    if not allowed(ply) then return end
    local list = Line.GetStations()
    if #list == 0 then out(ply, "[Dispatcher] no stations (map not supported or not loaded yet)") return end
    for _, st in ipairs(list) do
        out(ply, Format("%2d. %3d  %s", st.order, st.id, st.name))
        for idx, pl in SortedPairs(st.platforms) do
            out(ply, Format("      platform %d: path #%s  x %.1f -> %.1f  (%.0f m)  %s%s  next: %s",
                idx, pl.path and pl.path.id or "?", pl.xStart, pl.xEnd, pl.length,
                pl.dir and "+x" or "-x", pl.terminal and "  TERMINAL" or "",
                plName(Line.NextPlatform(pl))))
        end
    end
    for idx = 1, 2 do
        out(ply, Format("platform %d goes %s the list", idx, Line.OrderDir(idx) > 0 and "up" or "down"))
    end
end)

local function describe(st)
    if not st then return "not in a train" end
    local lines = {
        Format("%s ×%d  driver: %s", st.head:GetClass(), st.wagons, IsValid(st.driver) and st.driver:Nick() or "-"),
        Format("speed %.1f km/h%s  doors L:%s R:%s", st.speed, st.stopped and " (stopped)" or "",
            st.doors.left and "open" or "closed", st.doors.right and "open" or "closed"),
    }
    if not st.onTrack then
        lines[#lines + 1] = "OFF TRACK"
    else
        lines[#lines + 1] = Format("path #%d  x %.1f  dir %s  (tracks under cab: %d)", st.path.id, st.x,
            st.dirPlus and "+x" or "-x", st.trackCandidates or 1)
        lines[#lines + 1] = "at: " .. plName(st.at)
        lines[#lines + 1] = Format("stop: %s  %s", plName(st.stop),
            st.distToStop and Format("%.1f m", st.distToStop) or "(distance unknown)")
        lines[#lines + 1] = "last stop: " .. plName(st.last)
    end
    local ds = Dispatcher.Depot and Dispatcher.Depot.State(st.consist)
    if ds then
        lines[#lines + 1] = Format("depot: %s, %s (train %.1f..%.1f m of %.1f m)", ds.track.title,
            ds.full and "весь состав на канаве" or "частично", ds.lo, ds.hi, ds.track.length)
    end
    return table.concat(lines, "\n")
end

concommand.Add("dispatcher_where", function(ply)
    if not IsValid(ply) then return end
    out(ply, describe(Line.GetPlayerState(ply)))
end)

local cvDebug = CreateConVar("dispatcher_debug", "0", FCVAR_ARCHIVE, "Show Dispatcher.Line state on screen")

timer.Create("Dispatcher_Debug", 0.5, 0, function()
    if not cvDebug:GetBool() then return end
    for _, ply in ipairs(player.GetHumans()) do
        local st = Line.GetPlayerState(ply)
        if st then
            -- one center message, max 255 bytes: cut, not mid-character
            local s = describe(st)
            if #s > 240 then
                local cut = 240
                while cut > 1 and s:byte(cut + 1) and s:byte(cut + 1) >= 128 and s:byte(cut + 1) < 192 do cut = cut - 1 end
                s = s:sub(1, cut)
            end
            ply:PrintMessage(HUD_PRINTCENTER, s)
        end
    end
end)

hook.Add("Dispatcher_Arrive", "Dispatcher_Debug", function(c, st, pl, err)
    if not cvDebug:GetBool() then return end
    PrintMessage(HUD_PRINTTALK, Format("[Line] ARRIVE %s, stop error %s", plName(pl),
        err and Format("%+.1f m", err) or "?"))
end)

hook.Add("Dispatcher_Depart", "Dispatcher_Debug", function(c, st, pl)
    if not cvDebug:GetBool() then return end
    PrintMessage(HUD_PRINTTALK, "[Line] DEPART " .. plName(pl))
end)

--------------------------------------------------------------------------------
-- Schedule
--   dispatcher_trip [N]       start N trips (default 2: there and back) from your platform
--   dispatcher_schedule       your timetable: plan vs fact
--   dispatcher_trip_cancel    drop your timetable
--   dispatcher_runs           run times between stations: estimate vs learned
--   dispatcher_runs_reset     forget learned run times
--------------------------------------------------------------------------------
local S = Dispatcher.Schedule
local T = Line.FormatTime

local function devStr(d)
    if not d then return "" end
    return Format("%+d s", math.Round(d))
end

-- pad to n characters (UTF-8 aware: a Cyrillic letter is 2 bytes)
local function pad(s, n)
    s = s or ""
    local len = utf8.len(s) or #s
    return len >= n and s or (s .. string.rep(" ", n - len))
end

-- The timetable in the console, from the same data as the panel's window
local function printTimetable(ply, a)
    local data = Dispatcher.HUD.Timetable(a)
    out(ply, data.header .. ". Время — по станционным часам; > — где вы сейчас.")
    for _, tr in ipairs(data.trips) do
        out(ply, "")
        out(ply, tr.title .. (tr.done and "  ✓ выполнен" or (tr.current and "  ← текущий" or "")))
        for _, r in ipairs(tr.stops) do
            out(ply, Format(" %s %s приб %s%s отпр %s%s %s", r.here and ">" or " ", pad(r.name, 22),
                pad(r.arr, 8), pad(r.arrDev and (" " .. r.arrDev) or "", 8),
                pad(r.dep, 8), pad(r.depDev and (" " .. r.depDev) or "", 8), r.notes))
        end
    end
end

concommand.Add("dispatcher_trip", function(ply, _, args)
    if not IsValid(ply) then return end
    local c = Line.GetPlayerConsist(ply)
    local st = Line.GetState(c)
    -- !рейс депо: from here straight into the depot (over the depot entry platform)
    local toDepot = args[1] and (Line.Lower(args[1]) == "депо" or Line.Lower(args[1]) == "depot")
    local count = toDepot and 6 or math.Clamp(tonumber(args[1]) or 2, 1, 20)   -- trips from a platform, circles from the depot
    -- turnbacks are planned for this train's length (dead ends it fits in)
    S.PlanLen = c and S.TrainLength(c)
    timer.Simple(0, function() S.PlanLen = nil end)

    -- From the depot: depot track -> line -> back to a depot track
    local D = Dispatcher.Depot
    local ds = c and D and D.State(c)
    if ds and ds.full and not toDepot then
        local exitPl, entryPl = D.Exit(), D.Entry()
        if not exitPl then
            Dispatcher.Chat(ply, "[Dispatcher] Не знаю, куда выезд из депо. Выедь на линию один раз (первая платформа запомнится) "
                .. "или задай: !выезд <станция> [путь].") return
        end
        local home = D.FreeTrack(c, ds.track)
        count = math.Clamp(tonumber(args[1]) or 1, 1, 10)   -- from the depot: circles, default 1
        local trips = S.BuildDepotRoute(ds.track, exitPl, count, home, entryPl)
        if #trips == 0 then Dispatcher.Chat(ply, "[Dispatcher] Не удалось построить маршрут из депо.") return end
        local a = S.Assign(c, trips)
        trips[1].stops[1].factArr = Line.Now()
        local first, lastTrip = trips[1], trips[#trips]
        local endStop = lastTrip.stops[#lastTrip.stops]
        Dispatcher.Comms.Say(c.id, Format("Наряд: %d круг(а), %d рейс(а). Выход из депо с пути %s в %s, ст. %s по %s пути — в %s. "
            .. "Конец смены: постановка на путь %s в %s. График — в консоли.",
            count, #trips, ds.track.name, T(first.stops[1].dep), first.stops[2].platform.title,
            first.stops[2].platform.index == 1 and "I" or "II", T(first.stops[2].arr),
            endStop.platform.name, T(endStop.arr)))
        printTimetable(ply, a)
        return
    end

    -- the platform under the train, and which way the cab faces on it
    local at, reversed = Line.PlatformUnder(st)
    local sd = not at and Line.SidingUnder(st)
    if not st or not (at or sd) or not st.stopped then
        Dispatcher.Chat(ply, "[Dispatcher] Встань на платформе станции, в оборотном тупике или целиком на канаве в депо и остановись.") return
    end
    local dep = math.ceil((Line.Now() + 60) / 30) * 30
    local trips, how

    -- !рейс депо [путь]: where in the depot, and over which platform
    local entryPl, home
    if toDepot then
        entryPl = D and D.Entry()
        if not entryPl then Dispatcher.Chat(ply, "[Dispatcher] Не знаю, откуда заезд в депо: задай !заезд <станция> <путь>.") return end
        if args[2] then
            home = D.Track(args[2])
            if not home or not home.complete then Dispatcher.Chat(ply, "[Dispatcher] В депо нет размеченного пути " .. args[2] .. " (!канавы).") return end
            if D.Occupied(home, c) then Dispatcher.Chat(ply, "[Dispatcher] Путь " .. home.name .. " в депо занят.") return end
        else
            home = D.FreeTrack(c)
            if not home then Dispatcher.Chat(ply, "[Dispatcher] В депо нет размеченных свободных путей (!канава).") return end
        end
    end

    if sd and toDepot and sd.station == entryPl.station and sd.from == entryPl.index then
        -- a dead end of the depot entry: on into the depot from here, same cab
        -- (Заря т3/т4: the depot lies beyond them)
        trips = { S.BuildSidingToDepot(sd, dep, home) }
        how = Format("тупик %s: дальше в депо на путь %s, кабину не менять", sd.name, home.name)
        toDepot = false   -- already ends in the depot
    elseif sd then
        -- in a turnover dead end: out of it onto its departure platform
        if not sd.opposite then Dispatcher.Chat(ply, "[Dispatcher] Не знаю, на какую платформу выезд из этого тупика.") return end
        trips = S.BuildRouteFromSiding(sd, dep, count)
        how = Format("тупик %s, выезд на ст. %s, путь %d%s", sd.name, sd.opposite.title, sd.opposite.index,
            (st.dirPlus == sd.dir) and " (смените кабину)" or "")
    elseif reversed then
        -- cab facing back along this track: depart from here the other way
        -- (cab already changed on the platform), as after a turn on the platform
        local opp = Line.OppositePlatform(at)
        if not opp or not Line.NextPlatform(opp) then
            Dispatcher.Chat(ply, Format("[Dispatcher] Кабина смотрит против хода по пути %d, а дальше в ту сторону станций нет. Смени кабину.", at.index)) return
        end
        trips = S.BuildRoute(opp, dep, count, at)
        how = Format("ст. %s, путь %d, кабина против хода: отправление отсюда в сторону ст. %s (по неправильному пути до съезда)",
            at.title, at.index, Line.NextPlatform(opp).title)
    elseif Line.NextPlatform(at) then
        trips = S.BuildRoute(at, dep, count)
        how = Format("ст. %s, путь %d", at.title, at.index)
    else
        -- arrival side of a terminal, facing on: the turnover first (dead end /
        -- on the platform / a flat time), then the line from the departure side
        local t0, pl, t, rev = S.BuildTurnoverStart(at, dep)
        trips = (pl and S.BuildRoute(pl, t, count, rev)) or {}
        if t0 and #trips > 0 then table.insert(trips, 1, t0) end
        local sd = t0 and t0.stops[#t0.stops].platform
        how = Format("ст. %s, путь %d (прибытие), сначала оборот%s", at.title, at.index,
            sd and (" через " .. sd.name) or (rev and " с платформы" or ""))
    end
    if #trips == 0 then Dispatcher.Chat(ply, "[Dispatcher] Не удалось построить рейс отсюда.") return end
    if toDepot then
        if not S.CutAtDepot(trips, entryPl, home) then
            Dispatcher.Chat(ply, Format("[Dispatcher] Отсюда не доехать до заезда в депо (ст. %s, путь %d).", entryPl.title, entryPl.index)) return
        end
        how = how .. Format(", в депо через %s (путь %d) на путь %s", entryPl.title, entryPl.index, home.name)
    end
    Dispatcher.Chat(ply, "[Dispatcher] Ты стоишь: " .. how .. ".")
    local a = S.Assign(c, trips)
    local first = trips[1]
    Dispatcher.Comms.Say(c.id, Format("Маршрут принят: %d рейс(а). Отправление со ст. %s в %s, до ст. %s в %s. График — в консоли.",
        #trips, first.stops[1].platform.title, T(first.stops[1].dep),
        first.stops[#first.stops].platform.title, T(first.stops[#first.stops].arr)))
    printTimetable(ply, a)
end)

concommand.Add("dispatcher_schedule", function(ply)
    if not IsValid(ply) then return end
    local a = S.GetAssignment(Line.GetPlayerConsist(ply))
    if not a then out(ply, "no timetable, use dispatcher_trip") return end
    out(ply, "Now " .. T(Line.Now()))
    local order = Dispatcher.Orders and Dispatcher.Orders.Active[a.cid]
    if order then out(ply, "Active order: " .. (order.text or order.kind) .. (order.acked and "  [ack]" or "  [NOT ACKED]")) end
    printTimetable(ply, a)
end)

-- Clock check: server line time vs the station clocks on the client
util.AddNetworkString("dispatcher_clock")
concommand.Add("dispatcher_clock", function(ply)
    if not IsValid(ply) then print("line time " .. T(Line.Now()) .. "  os.time " .. os.date("!%H:%M:%S")) return end
    ply.DispatcherClockAsk = { now = Line.Now(), os = os.time(), ct = CurTime() }
    net.Start("dispatcher_clock") net.Send(ply)
end)
net.Receive("dispatcher_clock", function(_, ply)
    local ask = ply.DispatcherClockAsk
    if not ask then return end
    local sync, cos, cct = net.ReadDouble(), net.ReadDouble(), net.ReadDouble()
    Dispatcher.Chat(ply, Format("[Dispatcher] Часы: диспетчер %s | станционные часы у тебя %s (разница %+.1f с) | "
        .. "системное время сервер %s, у тебя %s | CurTime сервер %.1f, у тебя %.1f",
        T(ask.now), sync >= 0 and T(sync) or "?", sync >= 0 and (sync - ask.now) or 0,
        os.date("!%H:%M:%S", ask.os), os.date("!%H:%M:%S", cos), ask.ct, cct))
    ply.DispatcherClockAsk = nil
end)

-- "Train ready": depart earlier than planned (from the depot, the first station, after a turnover)
concommand.Add("dispatcher_ready", function(ply)
    if not IsValid(ply) then return end
    local c = Line.GetPlayerConsist(ply)
    local a = S.GetAssignment(c)
    if not a then Dispatcher.Chat(ply, "[Dispatcher] Нет наряда: !рейс") return end
    local trip = a.trips[a.ti]
    local s = trip.stops[trip.cur or 1]
    local order = Dispatcher.Orders and Dispatcher.Orders.Active[c.id]
    if order and order.kind == "hold" and order.stop == s then
        Dispatcher.Comms.Say(c.id, "Отказано: действует приказ на задержку отправления.") return
    end
    local old = s and s.dep
    local dep, why = S.ReportReady(c, 60)
    if not dep then Dispatcher.Chat(ply, "[Dispatcher] " .. why .. ".") return end
    if why then
        Dispatcher.Comms.Say(c.id, "Готовность принята. Отправление по графику в " .. T(dep) .. ".")
    else
        local earlier = math.Round(old - dep)
        Dispatcher.Comms.Say(c.id, Format("Готовность принята. Отправление в %s, на %d мин %02d с раньше. График сдвинут.",
            T(dep), math.floor(earlier / 60), earlier % 60))
    end
end)

concommand.Add("dispatcher_trip_cancel", function(ply)
    if not IsValid(ply) then return end
    S.Cancel(Line.GetPlayerConsist(ply))
    Dispatcher.Chat(ply, "[Dispatcher] График снят.")
end)

concommand.Add("dispatcher_runs", function(ply)
    if not allowed(ply) then return end
    for _, st in ipairs(Line.GetStations()) do
        for idx, pl in SortedPairs(st.platforms) do
            local nxt = Line.NextPlatform(pl)
            if nxt then
                local t, src, norm = S.RunTime(pl, nxt)
                local d = Line.Distance(pl, nxt)
                out(ply, Format("%-22s -> %-22s %4.0f m  %3ds (%s, estimate %ds)%s",
                    pl.station.name, nxt.station.name, d or -1, t, src, norm,
                    d and Format("  avg %.0f km/h", d / t * 3.6) or ""))
            end
        end
    end
end)

concommand.Add("dispatcher_runs_reset", function(ply)
    if not allowed(ply) then return end
    S.ForgetRuns()
    out(ply, "learned run times cleared")
end)

--------------------------------------------------------------------------------
-- Stop mark calibration
--   dispatcher_stopmark [all]   stand with the cab at the real stop sign
--   dispatcher_stopmark_reset
--------------------------------------------------------------------------------
concommand.Add("dispatcher_stopmark", function(ply, _, args)
    if not IsValid(ply) then return end
    if not allowed(ply) then Dispatcher.Chat(ply, "[Dispatcher] Калибровать знаки может только суперадмин.") return end
    local all = args[1] == "all" or args[1] == "все"
    local offset, pl = Line.CalibrateStopMark(Line.GetPlayerConsist(ply), all)
    if not offset then Dispatcher.Chat(ply, "[Dispatcher] Не удалось: " .. pl .. ".") return end
    Dispatcher.Chat(ply, Format("[Dispatcher] Знак остановки %s: %+.1f м от конца платформы. %s",
        all and "для всех платформ" or ("ст. " .. pl.station.name .. ", путь " .. pl.index), offset,
        all and "Платформы с собственной калибровкой не тронуты." or "Действует сразу."))
end)

concommand.Add("dispatcher_stopmark_reset", function(ply)
    if IsValid(ply) and not allowed(ply) then return end
    Line.ResetStopMarks()
    if IsValid(ply) then Dispatcher.Chat(ply, "[Dispatcher] Калибровка знаков сброшена.") else print("stop marks reset") end
end)

--------------------------------------------------------------------------------
-- Sidings (turnback dead ends)
--   dispatcher_siding_add [name]   mark: stand in the dead end at the stop mark
--   dispatcher_siding_del <name>
--   dispatcher_sidings
--------------------------------------------------------------------------------
concommand.Add("dispatcher_siding_add", function(ply, _, args)
    if not IsValid(ply) then return end
    if not allowed(ply) then Dispatcher.Chat(ply, "[Dispatcher] Размечать тупики может только суперадмин.") return end
    local def, err = Line.AddSiding(Line.GetPlayerConsist(ply), table.concat(args, " "))
    if not def then Dispatcher.Chat(ply, "[Dispatcher] Не удалось: " .. err .. ".") return end
    local st = Line.GetStation(def.station)
    Dispatcher.Chat(ply, Format("[Dispatcher] Тупик «%s» сохранён: после ст. %s (путь %d), выезд на путь %d. Действует для новых нарядов.",
        def.name, st and st.name or def.station, def.from, def.from == 1 and 2 or 1))
end)

concommand.Add("dispatcher_siding_del", function(ply, _, args)
    if IsValid(ply) and not allowed(ply) then return end
    local name = table.concat(args, " ")
    if name == "все" or name == "all" then
        local n = 0
        for _, d in ipairs(table.Copy(Line.SidingDefs())) do
            if Line.RemoveSiding(d.name) then n = n + 1 end
        end
        local msg = Format("[Dispatcher] Удалено тупиков: %d.", n)
        if IsValid(ply) then Dispatcher.Chat(ply, msg) else print(msg) end
        return
    end
    local ok = Line.RemoveSiding(name)
    local msg = ok and ("[Dispatcher] Тупик «" .. name .. "» удалён.") or ("[Dispatcher] Нет тупика «" .. name .. "» (список: !тупики).")
    if IsValid(ply) then Dispatcher.Chat(ply, msg) else print(msg) end
end)

concommand.Add("dispatcher_sidings", function(ply)
    local list = Line.GetSidings()
    local lines = {}
    if #list == 0 then lines[1] = "[Dispatcher] Тупиков нет. Разметить: заехать в тупик, встать у знака/упора, !тупик [название]" end
    for _, sd in ipairs(list) do
        lines[#lines + 1] = Format("[Dispatcher] %s — после %s (путь %d) -> выезд на путь %d",
            sd.name, sd.station.name, sd.from, sd.opposite and sd.opposite.index or 0)
    end
    for _, d in ipairs(Line.SidingDefs()) do
        if d.kind == "platform" then
            local st = Line.GetStation(d.station)
            lines[#lines + 1] = Format("[Dispatcher] %s — с платформы %s (путь %d), назад через съезд",
                d.name, st and st.name or d.station, d.from)
        end
    end
    if #lines > 1 and #list == 0 then table.remove(lines, 1) end
    for _, l in ipairs(lines) do
        if IsValid(ply) then Dispatcher.Chat(ply, l) else print(l) end
    end
end)

-- Turn on the platform over a crossover behind it (no dead end):
-- stand at the platform, dispatcher_platform_turn [name]   (chat: !съезд)
concommand.Add("dispatcher_platform_turn", function(ply, _, args)
    if not IsValid(ply) then return end
    if not allowed(ply) then Dispatcher.Chat(ply, "[Dispatcher] Размечать обороты может только суперадмин.") return end
    local def, pl = Line.AddPlatformTurn(Line.GetPlayerConsist(ply), table.concat(args, " "))
    if not def then Dispatcher.Chat(ply, "[Dispatcher] Не удалось: " .. pl .. ".") return end
    local after = Line.NextPlatform(Line.OppositePlatform(pl))
    Dispatcher.Chat(ply, Format("[Dispatcher] «%s» сохранён: прибытие на ст. %s по пути %d, смена кабины на платформе, "
        .. "назад через съезд%s. Действует для новых нарядов и приказов.", def.name, pl.station.name, pl.index,
        after and (", следующая — " .. after.station.name) or ""))
end)

--------------------------------------------------------------------------------
-- Depot
--   dispatcher_depot_mark <путь> начало|конец   (chat: !канава 3 начало)
--   dispatcher_depot_del <путь>, dispatcher_depot_list
--   dispatcher_depot_exit <станция> [путь], dispatcher_depot_entry <станция> [путь]
--------------------------------------------------------------------------------
local D = Dispatcher.Depot

local function say(ply, text) if IsValid(ply) then Dispatcher.Chat(ply, text) else print(text) end end

local WHICH = { ["начало"] = "a", ["start"] = "a", ["н"] = "a", ["1"] = "a",
                ["конец"] = "b", ["end"] = "b", ["к"] = "b", ["2"] = "b" }

concommand.Add("dispatcher_depot_mark", function(ply, _, args)
    if not IsValid(ply) then return end
    if not allowed(ply) then say(ply, "[Dispatcher] Размечать депо может только суперадмин.") return end
    local name, which = args[1], WHICH[Line.Lower(args[2] or "")]
    if not name or not which then
        say(ply, "[Dispatcher] Формат: !канава <путь> начало | !канава <путь> конец. Встань торцом кабины у маркера.") return
    end
    local def, err = D.Mark(Line.GetPlayerConsist(ply), name, which)
    if not def then say(ply, "[Dispatcher] Не удалось: " .. err .. ".") return end
    local t = D.Track(name)
    if t and t.complete then
        say(ply, Format("[Dispatcher] Путь %s размечен: длина канавы %.0f м.", name, t.length))
    else
        say(ply, Format("[Dispatcher] Путь %s: %s отмечено. Теперь отметь %s.", name,
            which == "a" and "начало" or "конец", which == "a" and "конец" or "начало"))
    end
    D.SendMarks(ply)
end)

concommand.Add("dispatcher_depot_del", function(ply, _, args)
    if IsValid(ply) and not allowed(ply) then return end
    local name = args[1] or ""
    say(ply, D.Remove(name) and ("[Dispatcher] Путь " .. name .. " удалён.") or ("[Dispatcher] Нет пути " .. name .. "."))
    if IsValid(ply) then D.SendMarks(ply) end
end)

concommand.Add("dispatcher_depot_list", function(ply)
    local list = D.Tracks()
    if #list == 0 then say(ply, "[Dispatcher] Пути депо не размечены. В кабине у маркера: !канава <путь> начало, потом !канава <путь> конец.") end
    for _, t in ipairs(list) do
        say(ply, Format("[Dispatcher] Путь %s: %s%s", t.name,
            t.complete and Format("%.0f м", t.length) or ("нет " .. (t.a and "конца" or "начала")),
            D.Occupied(t) and ", занят" or ""))
    end
    local ex, en = D.Exit(), D.Entry()
    say(ply, "[Dispatcher] Выезд на линию: " .. (ex and (ex.title .. ", путь " .. ex.index) or "не известен (запомнится при первом выезде, или !выезд)"))
    say(ply, "[Dispatcher] Заезд с линии: " .. (en and (en.title .. ", путь " .. en.index) or "не известен (запомнится при первом заезде, или !заезд)"))
end)

local function setEnd(fn, label)
    return function(ply, _, args)
        if IsValid(ply) and not allowed(ply) then return end
        local idx = tonumber(args[#args])
        if idx then table.remove(args) end
        local st = Line.FindStation(table.concat(args, " "))
        if not st then say(ply, "[Dispatcher] Формат: !" .. label .. " <станция> [путь 1/2]") return end
        local pl = st.platforms[idx or 1]
        if not pl then say(ply, "[Dispatcher] На ст. " .. st.name .. " нет пути " .. tostring(idx)) return end
        fn(pl)
        say(ply, Format("[Dispatcher] %s: ст. %s, путь %d.", label == "выезд" and "Выезд из депо" or "Заезд в депо", st.name, pl.index))
    end
end
concommand.Add("dispatcher_depot_exit", setEnd(D.SetExit, "выезд"))
concommand.Add("dispatcher_depot_entry", setEnd(D.SetEntry, "заезд"))

--------------------------------------------------------------------------------
-- Export everything marked on this map as a map config (to move to another
-- server or to ship it with the addon): data/dispatcher/export_<map>.txt
--------------------------------------------------------------------------------
concommand.Add("dispatcher_export", function(ply)
    if IsValid(ply) and not allowed(ply) then return end
    local cfg = table.Copy(Dispatcher.MapConfig or {})
    cfg.sidings = Line.SidingDefs()
    cfg.stopMarks = util.JSONToTable(file.Read("dispatcher/stopmarks_" .. game.GetMap():lower() .. ".json", "DATA") or "") or cfg.stopMarks
    local dd = D.Data()
    cfg.depotTracks, cfg.depotExit, cfg.depotEntry = dd.tracks, dd.exit, dd.entry
    -- learned run times, rounded: a good starting timetable for everyone
    local runs = util.JSONToTable(file.Read("dispatcher/runs_" .. game.GetMap():lower() .. ".json", "DATA") or "")
    if runs then
        for k, v in pairs(runs) do runs[k] = math.Round(v) end
        cfg.runs = runs
    end

    local function ser(v, ind)
        ind = ind or ""
        if istable(v) then
            local out, inner = {}, ind .. "    "
            local keys = table.GetKeys(v)
            if #v > 0 and #keys == #v then          -- array
                for i = 1, #v do out[#out + 1] = inner .. ser(v[i], inner) end
            else
                table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
                for _, k in ipairs(keys) do
                    local key = (isstring(k) and k:match("^[%a_][%w_]*$")) and k
                        or ("[" .. (isstring(k) and Format("%q", k) or tostring(k)) .. "]")
                    out[#out + 1] = inner .. key .. " = " .. ser(v[k], inner)
                end
            end
            if #out == 0 then return "{}" end
            return "{\n" .. table.concat(out, ",\n") .. "\n" .. ind .. "}"
        elseif isstring(v) then return Format("%q", v)
        else return tostring(v) end
    end
    local text = "-- Exported by dispatcher_export from " .. game.GetMap() .. "\n-- Save as lua/dispatcher/maps/" .. game.GetMap():lower() .. ".lua\nreturn " .. ser(cfg) .. "\n"
    file.CreateDir("dispatcher")
    local fname = "dispatcher/export_" .. game.GetMap():lower() .. ".txt"
    file.Write(fname, text)
    say(ply, "[Dispatcher] Экспортировано в garrysmod/data/" .. fname)
end)

-- dispatcher_ars: why does ARS not allow driving (ЛКВД lit)? Dumps the head cab's
-- ARS receiver, ARS unit and its relays (81-717 style: BSM_*, BUM_*), controller.
concommand.Add("dispatcher_ars", function(ply)
    local c = IsValid(ply) and Line.GetPlayerConsist(ply)
    local st = c and Line.GetState(c)
    local t = st and st.head
    if not IsValid(t) then Dispatcher.Chat(ply, "[ДЦХ] Сядьте в кабину.") return end
    local out = {}
    local function add(s) out[#out + 1] = s end
    local function nums(sys, keys)
        local parts = {}
        for _, k in ipairs(keys) do
            local v = sys and sys[k]
            if type(v) == "number" then parts[#parts + 1] = k .. "=" .. math.Round(v, 2)
            elseif type(v) == "boolean" then parts[#parts + 1] = k .. "=" .. tostring(v) end
        end
        return table.concat(parts, " ")
    end
    add("[ДЦХ] АРС вагона " .. t:GetClass() .. ":")
    add("  приём: " .. (t.ALSCoil and nums(t.ALSCoil, { "Enabled", "F1", "F2", "F3", "F4", "F5", "F6", "NoFreq", "Speed" }) or "нет ALSCoil"))
    local ars = t.ALS_ARS
    if ars then
        local keys = {}
        for k, v in SortedPairs(ars) do
            if type(k) == "string" and (type(v) == "number" or type(v) == "boolean") and #k <= 12 then keys[#keys + 1] = k end
        end
        add("  блок АРС: " .. nums(ars, keys))
    else
        add("  нет ALS_ARS")
    end
    local rel = {}
    for k, v in SortedPairs(t:GetTable()) do
        if type(k) == "string" and (k:sub(1, 4) == "BSM_" or k:sub(1, 4) == "BUM_" or k:sub(1, 4) == "BIS_")
            and istable(v) and type(v.Value) == "number" and v.Value > 0 then
            rel[#rel + 1] = k
        end
    end
    add("  включены реле: " .. (#rel > 0 and table.concat(rel, " ") or "нет"))
    if t.Panel then add("  лампы: " .. nums(t.Panel, { "LKVD", "LKVC", "LSN", "RedRP", "GreenRP", "SD", "LST", "LVD", "KT" })) end
    if t.KV then add("  контроллер: " .. nums(t.KV, { "ControllerPosition", "ReverserPosition", "RealControllerPosition" })) end
    for _, l in ipairs(out) do Dispatcher.Chat(ply, l, HUD_PRINTCONSOLE) end
    Dispatcher.Chat(ply, "[ДЦХ] Состояние АРС выведено в консоль (~).")
end)

--------------------------------------------------------------------------------
-- dispatcher_off: switch the whole dispatcher off (hooks + timers) to see whether
-- a lag comes from it; dispatcher_reload switches it back on. Also prints how
-- many train cars exist (forgotten / stuck trains are a common cause of lag).
--------------------------------------------------------------------------------
concommand.Add("dispatcher_off", function(ply)
    if IsValid(ply) and not (game.SinglePlayer() or ply:IsSuperAdmin()) then return end
    local nh = 0
    for event, tbl in pairs(hook.GetTable()) do
        for name in pairs(table.Copy(tbl)) do
            if isstring(name) and name:find("^Dispatcher") then hook.Remove(event, name) nh = nh + 1 end
        end
    end
    local timers = { "Dispatcher_CommsLate", "Dispatcher_CommsDriver", "Dispatcher_Debug", "Dispatcher_RandomOrders", "Dispatcher_OrderAck",
        "Dispatcher_OrderSpeed", "Dispatcher_RouteRelease", "Dispatcher_ScheduleWatch", "Dispatcher_Reconcile", "Dispatcher_SwitchHold" }
    for _, t in ipairs(timers) do timer.Remove(t) end
    local cars, broken = 0, 0
    for _, e in ipairs(ents.FindByClass("gmod_subway_*")) do
        if e.FrontBogey ~= nil or e.RearBogey ~= nil then cars = cars + 1 if e.DispatcherBroken then broken = broken + 1 end end
    end
    Dispatcher.Chat(ply, Format("[Dispatcher] Выключен (хуков %d, таймеров %d). Вагонов на сервере: %d, из них неисправных: %d, всего энтити: %d. Включить: dispatcher_reload",
        nh, #timers, cars, broken, #ents.GetAll()))
end)

--------------------------------------------------------------------------------
-- dispatcher_trains (chat: !поезда): every train on the server, where it is
--------------------------------------------------------------------------------
concommand.Add("dispatcher_trains", function(ply)
    if IsValid(ply) and not (game.SinglePlayer() or ply:IsSuperAdmin()) then return end
    local list = Line.GetConsists()
    Dispatcher.Chat(ply, Format("[Dispatcher] Поездов: %d", #list))
    for i, c in ipairs(list) do
        local head = c.wagons[1]
        local st = Line.GetState(c)
        local where = "вне путей"
        if st and st.onTrack then
            local best, bd
            for _, stn in ipairs(Line.GetStations()) do
                for _, pl in pairs(stn.platforms) do
                    if pl.path == st.path then
                        local d = math.abs(pl.xEnd - st.x)
                        if not bd or d < bd then best, bd = pl, d end
                    end
                end
            end
            where = best and Format("%.0f м от ст. %s (путь %d)", bd, best.station.name, best.index) or "на путях"
        end
        local broken, tilted = false, 0
        for _, w in ipairs(c.wagons) do
            if w.DispatcherBroken then broken = true end
            if math.abs(w:GetAngles().r) > 5 then tilted = tilted + 1 end
        end
        local owner = IsValid(head.Owner) and head.Owner:Nick() or "?"
        Dispatcher.Chat(ply, Format("  %d) %s ×%d, %s, %s, владелец %s, %.0f км/ч%s%s", i, head:GetClass():gsub("gmod_subway_", ""),
            #c.wagons, where, st and IsValid(st.driver) and ("машинист " .. st.driver:Nick()) or "без машиниста", owner,
            st and st.speed or 0, broken and ", НЕИСПРАВНЫЙ" or "", tilted > 0 and Format(", накренено вагонов: %d", tilted) or ""))
    end
end)
