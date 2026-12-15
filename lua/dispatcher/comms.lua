--------------------------------------------------------------------------------
-- Dispatcher.Comms — what the dispatcher says to the driver.
-- For now: chat lines with a radio beep, driven by schedule events.
--------------------------------------------------------------------------------
local Line, S = Dispatcher.Line, Dispatcher.Schedule
local Comms = Dispatcher.Comms or {}
Dispatcher.Comms = Comms

local PREFIX = "[ДЦХ] "
local BEEP = "buttons/blip1.wav"

-- Players to address for a consist: its driver; with nobody in the cab, the
-- players riding it and the last one who drove it (out on the platform, say).
-- Never the whole server: one driver's "you are late" is nobody else's business.
local function recipients(cid)
    local c = Line.GetConsist(cid)
    local st = c and Line.GetState(c)
    if st and IsValid(st.driver) then
        Line.GetMemory(c).lastDriver = st.driver
        return { st.driver }
    end
    local list = {}
    for _, ply in ipairs(player.GetHumans()) do
        local pc = Line.GetPlayerConsist(ply)
        if pc and pc.id == cid then list[#list + 1] = ply end
    end
    -- a bot drives: only the players riding in this train hear it
    if st and st.bot then return list end
    local last = c and Line.GetMemory(c).lastDriver
    -- (not when they have moved on to another train: that one's messages are theirs now)
    if IsValid(last) and not table.HasValue(list, last) and not Line.GetPlayerConsist(last) then list[#list + 1] = last end
    return list
end

-- Remember who drives each train, for the messages that come while they are out of the cab
timer.Create("Dispatcher_CommsDriver", 1, 0, function()
    for _, c in ipairs(Line.GetConsists()) do
        local st = Line.GetState(c)
        if st and IsValid(st.driver) then Line.GetMemory(c).lastDriver = st.driver end
    end
end)

function Comms.Say(cid, text)
    local list = recipients(cid)
    if #list == 0 then MsgN(Format("[Dispatcher] to consist %s (nobody to hear it): %s", tostring(cid), text)) end
    for _, ply in ipairs(list) do
        Dispatcher.Chat(ply, PREFIX .. text)
        ply:SendLua(Format("surface.PlaySound(%q)", BEEP))
        hook.Run("Dispatcher_Said", ply, text)   -- the panel's message history
    end
end

local function dur(s)
    s = math.Round(math.abs(s))
    if s < 60 then return s .. " с" end
    return Format("%d:%02d", math.floor(s / 60), s % 60)
end

local function stName(stop) return stop.platform.title end

--------------------------------------------------------------------------------
hook.Add("Dispatcher_StopArrive", "Dispatcher_Comms", function(cid, trip, s, dev)
    local tol = S.Tolerance()
    local msg
    if s.skip then
        msg = Format("%s — остановка не предусмотрена, следуйте без стоянки.", stName(s))
    elseif dev > tol then
        msg = Format("%s, прибытие с опозданием %s.", stName(s), dur(dev))
    elseif dev < -tol then
        msg = Format("%s, прибыли раньше на %s. Раньше графика не отправляться.", stName(s), dur(dev))
    else
        msg = Format("%s, по графику.", stName(s))
    end
    if s.stopError then
        if math.abs(s.stopError) > 3 then
            msg = msg .. Format(" Остановка: %s %.1f м.", s.stopError > 0 and "недоезд" or "проезд знака", math.abs(s.stopError))
        end
    end
    if s.dep then msg = msg .. " Отправление в " .. Line.FormatTime(s.dep) .. "." end
    -- next is the turnback dead end: say which track (there may be two)
    local nxt = trip.stops[(trip.cur or 1) + 1]
    if nxt and nxt.platform.siding then msg = msg .. " Оборот через " .. nxt.platform.title .. "." end
    -- next is the depot: which track to go to
    if nxt and nxt.platform.depot then
        msg = msg .. Format(" После высадки следуйте в депо: постановка на путь %s (канава %s) в %s.",
            nxt.platform.name, nxt.platform.name, Line.FormatTime(nxt.arr))
    end
    -- last stop and the next trip leaves from here backwards: turn on the platform
    local a = S.Assignments[cid]
    local nt = a and a.trips[a.ti + 1]
    if not nxt and nt and nt.stops[1].reverse and nt.stops[1].platform == s.platform then
        local after = nt.stops[2] and nt.stops[2].platform
        msg = msg .. Format(" Оборот с платформы: высадка, смена кабины, отправление обратно через съезд%s в %s.",
            after and (" на ст. " .. after.title) or "", Line.FormatTime(nt.stops[1].dep))
    end
    if s.plannedPlatform then msg = msg .. Format(" (назначен был %s — принято.)", s.plannedPlatform.title) end
    Comms.Say(cid, msg)
end)

hook.Add("Dispatcher_StopDepart", "Dispatcher_Comms", function(cid, trip, s, dev)
    local tol = S.Tolerance()
    if dev < -tol then
        Comms.Say(cid, Format("Отправились раньше графика на %s!", dur(dev)))
    elseif s.shortDwell then
        Comms.Say(cid, Format("Стоянка на ст. %s слишком короткая.", stName(s)))
    end
end)

hook.Add("Dispatcher_StopMissed", "Dispatcher_Comms", function(cid, trip, s)
    Comms.Say(cid, Format("Проследовали ст. %s без остановки! Нарушение.", stName(s)))
end)

hook.Add("Dispatcher_WrongDepotTrack", "Dispatcher_Comms", function(cid, trip, planned, actual)
    Comms.Say(cid, Format("Вы на пути %s, а постановка назначена на путь %s! Переставьте состав.", actual.name, planned.platform.name))
end)

hook.Add("Dispatcher_TripDone", "Dispatcher_Comms", function(cid, trip)
    local a = S.Assignments[cid]
    local nxt = a and a.trips[a.ti + 1]
    if nxt and nxt.stops[1].reverse then
        -- turned on the platform: already told on arrival, now just going
        Comms.Say(cid, Format("Рейс %d окончен, следуйте по графику.", trip.id))
    elseif nxt then
        local first = nxt.stops[1]
        local late = Line.Now() - first.dep
        if late > S.Tolerance() then
            -- the planned departure has already passed: say so instead of a time in the past
            Comms.Say(cid, Format("Рейс %d окончен. Отправление со ст. %s (путь %d) по графику было в %s — "
                .. "опаздываете на %s, отправляйтесь, как только будете готовы.",
                trip.id, stName(first), first.platform.index, Line.FormatTime(first.dep), dur(late)))
        else
            Comms.Say(cid, Format("Рейс %d окончен. Оборот, отправление со ст. %s (путь %d) в %s.",
                trip.id, stName(first), first.platform.index, Line.FormatTime(first.dep)))
        end
    else
        Comms.Say(cid, Format("Рейс %d окончен.", trip.id))
    end
end)

hook.Add("Dispatcher_ShiftDone", "Dispatcher_Comms", function(cid, a)
    local total, onTime, missed = 0, 0, 0
    for _, trip in ipairs(a.trips) do
        for j = 2, #trip.stops do
            local s = trip.stops[j]
            if s.missed then missed = missed + 1 end
            if s.factArr and not s.skip then
                total = total + 1
                if math.abs(s.factArr - s.arr) <= S.Tolerance() then onTime = onTime + 1 end
            end
        end
    end
    local nv = a.violations and #a.violations or 0
    Comms.Say(cid, Format("Смена окончена. Рейсов: %d, прибытий по графику: %d из %d, пропущено остановок: %d%s.",
        #a.trips, onTime, total, missed, nv > 0 and Format(", нарушений: %d", nv) or ""))
    for _, v in ipairs(a.violations or {}) do Comms.Say(cid, "  • " .. v) end
    -- the client counts finished shifts and asks for a rating once (after the second)
    net.Start("Dispatcher_ShiftDone") net.Send(recipients(cid))
end)
util.AddNetworkString("Dispatcher_ShiftDone")

-- Help
local HELP = {
    "Диспетчер ДЦХ — команды в чат:",
    "  !рейс [N] — взять наряд: N рейсов от текущей платформы (по умолчанию 2, туда и обратно)",
    "  !рейс депо [путь] — отсюда сразу в депо (через станцию заезда; путь депо — номер канавы, иначе свободный)",
    "  !график — план и факт по станциям (в консоли ~)",
    "  !панель — окно: график, сообщения ДЦХ, маршрут (повторно — закрыть). Окошко в углу: dispatcher_hud 0/1",
    "  !диспетчер [вкл|выкл] — включить / выключить диспетчер целиком (суперадмин); выключенный ничего не трогает",
    "  !где — что диспетчер видит про твой поезд (в консоли ~)",
    "  !понял — подтвердить приказ",
    "  !готов — состав принят/готов раньше: отправление через минуту, график сдвигается (из депо, с первой станции, после оборота)",
    "Запросить приказ (станция — необязательно, по умолчанию ближайшая подходящая):",
    "  !приказ — случайный приказ прямо сейчас",
    "  !оборот [станция] — оборот (сократить рейс)",
    "  !проследовать [станция] — проследовать станцию без остановки",
    "  !задержка [сек] [станция] — задержать отправление (по умолчанию 120 с)",
    "  !ограничение [км/ч] [станция] — ограничение скорости на перегоне до станции (по умолчанию 40)",
    "  !отмена — снять наряд",
    "  !тупики — размеченные оборотные тупики; !тупик [название] — разметить (стоя в тупике у знака, админ)",
    "  !съезд [название] — оборот прямо с этой платформы назад через съезд (стоя у платформы, админ)",
    "  !знак — откалибровать знак остановки этой платформы (встать кабиной точно у знака, админ); !знак все — для всех",
    "Депо:",
    "  !канава <путь> начало / !канава <путь> конец — разметить путь депо (торец кабины у маркера, админ)",
    "  !канавы — пути депо, куда выезд и откуда заезд; !канава_удалить <путь>",
    "  !выезд <станция> [путь], !заезд <станция> [путь] — задать вручную (обычно запоминается само)",
    "  !рейс [N], стоя целиком на канаве, — наряд из депо на N кругов до дальней конечной и обратно (по умолчанию 1), постановка обратно в депо",
    "  !метки — показать/скрыть метки в мире (канавы, тупики, знаки остановки, стрелки)",
    "  !маршрут — маршруты ближайшего маршрутного светофора; !маршрут <номер|куда> — приготовить (сами готовятся по графику)",
    "  !пс (!пригласительный) — стоя на «0»/ОЧ или у закрытого светофора: разрешение ехать дальше (пригласительный, если на светофоре он есть). Дают только при причине: неисправный поезд впереди, неисправность РЦ, приказ. Не более 20 км/ч. Тронуться на «0»/ОЧ без разрешения — нарушение",
    "  !неисправный [станция] — поставить впереди неисправный поезд той же длины (в тоннеле или у следующей платформы, админ); !неисправный_убрать — убрать; !неисправный_починить — вернуть ему тягу",
    "  !вывод — сценарий: впереди неисправный поезд (уже стоящий или поставленный сейчас), сцепиться и вывести в депо по плану ДЦХ; !вывод 10 — поломка случится в ближайшие минуты; !вывод отмена",
    "  !экспорт — сохранить всю разметку карты в файл (для другого сервера или аддона, админ)",
    "  !новое — что нового в этой версии ДЦХ",
    "  !оценить — страница ДЦХ в Мастерской Steam; !баг — сообщить об ошибке",
    "  !помощь — эта справка",
    "Наряд берётся, стоя у платформы (или на канаве) на месте машиниста. Время — по станционным часам.",
}
local HELP_ADMIN = {
    "Настройки (консоль сервера): dispatcher_dwell (стоянка, 30), dispatcher_turnover (оборот без тупика, 240),",
    "  dispatcher_unload (высадка перед тупиком, 60), dispatcher_cabchange (смена кабины в тупике, 120),",
    "  dispatcher_tolerance (допуск, 15), dispatcher_orders_chance (случайные приказы, 0.08/мин), dispatcher_orders_per_trip (2),",
    "  dispatcher_learn (учиться на поездках, 1). Отладка: dispatcher_stations, dispatcher_runs, dispatcher_debug 1",
}

concommand.Add("dispatcher_news", function(ply)
    local lines = { "ДЦХ " .. tostring(Dispatcher.VERSION) .. " — что нового:" }
    for _, l in ipairs(Dispatcher.NEWS or {}) do lines[#lines + 1] = "  " .. l end
    for _, l in ipairs(lines) do
        if IsValid(ply) then Dispatcher.Chat(ply, l) else print(l) end
    end
end)

concommand.Add("dispatcher_help", function(ply)
    local lines = table.Copy(HELP)
    if not IsValid(ply) or game.SinglePlayer() or ply:IsSuperAdmin() then
        for _, l in ipairs(HELP_ADMIN) do lines[#lines + 1] = l end
    end
    for _, l in ipairs(lines) do
        if IsValid(ply) then Dispatcher.Chat(ply, l) else print(l) end
    end
end)

-- Chat commands -> console commands
local CHAT = {
    ["!рейс"] = "dispatcher_trip", ["!trip"] = "dispatcher_trip",
    ["!график"] = "dispatcher_schedule", ["!schedule"] = "dispatcher_schedule",
    ["!отмена"] = "dispatcher_trip_cancel", ["!cancel"] = "dispatcher_trip_cancel",
    ["!где"] = "dispatcher_where", ["!where"] = "dispatcher_where",
    ["!диспетчер"] = "dispatcher_toggle", ["!dispatcher"] = "dispatcher_toggle",
    ["!понял"] = "dispatcher_ack", ["!ack"] = "dispatcher_ack",
    ["!готов"] = "dispatcher_ready", ["!ready"] = "dispatcher_ready",
    ["!часы"] = "dispatcher_clock", ["!clock"] = "dispatcher_clock",
    ["!неисправный"] = "dispatcher_spawn_broken", ["!broken"] = "dispatcher_spawn_broken",
    ["!неисправный_убрать"] = "dispatcher_remove_broken",
    ["!неисправный_починить"] = "dispatcher_repair_broken",
    ["!граф"] = "dispatcher_graph", ["!graph"] = "dispatcher_graph",
    ["!маршрут"] = "dispatcher_route", ["!route"] = "dispatcher_route", ["!цепочка"] = "dispatcher_chain", ["!chain"] = "dispatcher_chain", ["!планоборота"] = "dispatcher_turnplan", ["!пуи"] = "dispatcher_pui",
    ["!арс"] = "dispatcher_ars",
    ["!новое"] = "dispatcher_news", ["!что_нового"] = "dispatcher_news", ["!news"] = "dispatcher_news",
    ["!бот"] = "dispatcher_bot", ["!bot"] = "dispatcher_bot", ["!машинист"] = "dispatcher_bot",
    ["!бот_стоп"] = "dispatcher_bot_stop", ["!bot_stop"] = "dispatcher_bot_stop", ["!боты"] = "dispatcher_bots", ["!bots"] = "dispatcher_bots",
    ["!вывод"] = "dispatcher_rescue", ["!rescue"] = "dispatcher_rescue",
    ["!поезда"] = "dispatcher_trains",
    ["!съезды"] = "dispatcher_crossovers", ["!сьезды"] = "dispatcher_crossovers",
    ["!пригласительный"] = "dispatcher_invite", ["!пс"] = "dispatcher_invite", ["!invite"] = "dispatcher_invite",
    ["!оборот"] = "dispatcher_order_turnback", ["!turnback"] = "dispatcher_order_turnback",
    ["!помощь"] = "dispatcher_help", ["!help"] = "dispatcher_help", ["!дцх"] = "dispatcher_help",
    ["!тупик"] = "dispatcher_siding_add", ["!siding"] = "dispatcher_siding_add",
    ["!тупики"] = "dispatcher_sidings", ["!sidings"] = "dispatcher_sidings",
    ["!тупик_удалить"] = "dispatcher_siding_del",
    ["!съезд"] = "dispatcher_platform_turn", ["!сьезд"] = "dispatcher_platform_turn",
    ["!оборот_платформа"] = "dispatcher_platform_turn",
    ["!знак"] = "dispatcher_stopmark", ["!stopmark"] = "dispatcher_stopmark",
    ["!знак_сброс"] = "dispatcher_stopmark_reset",
    ["!проследовать"] = "dispatcher_order_skip", ["!skip"] = "dispatcher_order_skip",
    ["!задержка"] = "dispatcher_order_hold", ["!hold"] = "dispatcher_order_hold",
    ["!ограничение"] = "dispatcher_order_restrict", ["!limit"] = "dispatcher_order_restrict",
    ["!приказ"] = "dispatcher_order_random", ["!order"] = "dispatcher_order_random",
    ["!канава"] = "dispatcher_depot_mark", ["!канавы"] = "dispatcher_depot_list", ["!депо"] = "dispatcher_depot_list",
    ["!канава_удалить"] = "dispatcher_depot_del",
    ["!выезд"] = "dispatcher_depot_exit", ["!заезд"] = "dispatcher_depot_entry",
    ["!экспорт"] = "dispatcher_export", ["!export"] = "dispatcher_export",
}
local SILENT = { dispatcher_trip = true, dispatcher_trip_cancel = true, dispatcher_ack = true,
    dispatcher_order_turnback = true, dispatcher_help = true,
    dispatcher_siding_add = true, dispatcher_sidings = true, dispatcher_siding_del = true,
    dispatcher_platform_turn = true,
    dispatcher_stopmark = true, dispatcher_stopmark_reset = true,
    dispatcher_ready = true, dispatcher_toggle = true, dispatcher_clock = true, dispatcher_spawn_broken = true, dispatcher_remove_broken = true, dispatcher_repair_broken = true, dispatcher_trains = true, dispatcher_graph = true, dispatcher_route = true, dispatcher_chain = true, dispatcher_turnplan = true, dispatcher_pui = true, dispatcher_bot = true, dispatcher_bot_stop = true, dispatcher_bots = true, dispatcher_invite = true, dispatcher_ars = true, dispatcher_rescue = true, dispatcher_crossovers = true, dispatcher_order_skip = true, dispatcher_order_hold = true, dispatcher_order_restrict = true,
    dispatcher_order_random = true,
    dispatcher_depot_mark = true, dispatcher_depot_list = true, dispatcher_depot_del = true,
    dispatcher_depot_exit = true, dispatcher_depot_entry = true, dispatcher_export = true }
hook.Add("PlayerSay", "Dispatcher_ChatCommands", function(ply, text)
    local args = string.Explode(" ", string.Trim(text))
    local first = Line.Lower(args[1] or "")
    if first == "!метки" or first == "!marks" then
        ply:ConCommand("dispatcher_marks_toggle")   -- client-side toggle
        return ""
    end
    if first == "!панель" or first == "!panel" then
        ply:ConCommand("dispatcher_panel")          -- client-side window
        return ""
    end
    -- Workshop page / bug thread in the Steam overlay (client side, work with the dispatcher off too)
    if first == "!оценить" or first == "!rate" or first == "!мастерская" or first == "!workshop" then
        ply:ConCommand("dispatcher_workshop")
        return ""
    end
    if first == "!баг" or first == "!bug" or first == "!ошибка" then
        ply:ConCommand("dispatcher_bugs")
        return ""
    end
    local cmd = CHAT[first]
    if not cmd then return end
    table.remove(args, 1)
    concommand.Run(ply, cmd, args, table.concat(args, " "))
    if not SILENT[cmd] then
        Dispatcher.Chat(ply, "[Dispatcher] Ответ в консоли (~).")
    end
    return ""
end)

-- Hint when someone takes the driver's seat without a timetable
hook.Add("PlayerEnteredVehicle", "Dispatcher_Hint", function(ply)
    timer.Simple(1, function()
        if not IsValid(ply) then return end
        local c = Line.GetPlayerConsist(ply)
        local st = c and Line.GetState(c)
        if not st or st.driver ~= ply or S.GetAssignment(c) then return end
        -- busy with a rescue (cab changes while towing): no timetable hint
        if Dispatcher.Rescue and Dispatcher.Rescue.Missions and Dispatcher.Rescue.Missions[c.id] then return end
        for _, w in ipairs(c.wagons) do if w.DispatcherBroken then return end end
        local ds = Dispatcher.Depot and Dispatcher.Depot.State(c)
        if ds and ds.full then
            Dispatcher.Chat(ply, PREFIX .. Format("Машинист, вы в депо на пути %s. Для наряда напишите !рейс. Все команды: !помощь", ds.track.name))
        elseif st.at then
            Dispatcher.Chat(ply, PREFIX .. Format("Машинист, вы на ст. %s. Для наряда напишите !рейс (или !рейс 4 — четыре рейса). Все команды: !помощь", st.at.station.name))
        else
            Dispatcher.Chat(ply, PREFIX .. "Для наряда встаньте на платформу и напишите !рейс.")
        end
    end)
end)

-- Running late in the tunnel: one reminder per run
timer.Create("Dispatcher_CommsLate", 5, 0, function()
    for cid, a in pairs(S.Assignments) do
        if a.finished or S.IsPaused(a) then continue end
        local c = Line.GetConsist(cid)
        local status = c and S.GetStatus(c)
        if not status or not status.eta then continue end
        local s = status.stop
        if not s.warnedLate and status.deviation > S.Tolerance() * 2 then
            s.warnedLate = true
            Comms.Say(cid, Format("Опаздываете на %s, ст. %s по графику в %s.",
                dur(status.deviation), stName(s), Line.FormatTime(s.arr)))
        end
    end
end)
