--------------------------------------------------------------------------------
-- Metrostroi Dispatcher — client: the driver's panel
--   corner window (always, while there is a timetable): next stop, schedule
--   deviation, the route ahead, the active order   — dispatcher_hud 0/1
--   big window (!панель / dispatcher_panel): timetable, messages, route chain
-- Server side: lua/dispatcher/hud.lua
--------------------------------------------------------------------------------
local cvHud = CreateClientConVar("dispatcher_hud", "1", true, false, "Show the dispatcher corner window")

surface.CreateFont("DispHUD_Small", { font = "Roboto", size = 15, weight = 500, extended = true })
surface.CreateFont("DispHUD", { font = "Roboto", size = 17, weight = 500, extended = true })
surface.CreateFont("DispHUD_Bold", { font = "Roboto", size = 17, weight = 700, extended = true })
surface.CreateFont("DispHUD_Big", { font = "Roboto", size = 22, weight = 700, extended = true })

local C = {
    bg = Color(18, 22, 28, 215), head = Color(30, 60, 110, 235), text = Color(235, 238, 242),
    dim = Color(160, 168, 180), ok = Color(90, 210, 110), early = Color(240, 200, 60),
    late = Color(240, 90, 80), order = Color(255, 165, 60), line = Color(255, 255, 255, 25),
}

local state, stateAt = nil, 0     -- last corner state, CurTime() it came
local messages = {}               -- { {time, text} }, newest last
local tt = nil                    -- last timetable data
local frame                       -- the big window
local layoutSec                   -- second the corner layout was built for (nil: rebuild)

net.Receive("Dispatcher_HUD", function()
    state, stateAt = util.JSONToTable(net.ReadString()), CurTime()
    layoutSec = nil   -- rebuild the corner window on the next frame
end)

net.Receive("Dispatcher_Msg", function()
    messages[#messages + 1] = { time = net.ReadString(), text = net.ReadString() }
    if #messages > 200 then table.remove(messages, 1) end
    if IsValid(frame) and frame.RefreshMessages then frame:RefreshMessages() end
end)

net.Receive("Dispatcher_TT", function()
    local len = net.ReadUInt(32)
    tt = util.JSONToTable(util.Decompress(net.ReadData(len)) or "")
    if IsValid(frame) and frame.RefreshTimetable then frame:RefreshTimetable() end
end)

local function mmss(s)
    s = math.Round(math.abs(s))
    return Format("%d:%02d", math.floor(s / 60), s % 60)
end

-- Line time now, on the clock the server sent (it runs on between updates)
local function now()
    return state and (state.now + (CurTime() - stateAt)) or 0
end

local function hhmm(t) return os.date("!%H:%M:%S", math.floor(t)) end

--------------------------------------------------------------------------------
-- Corner window
--------------------------------------------------------------------------------
local W, PAD = 330, 10

-- Text cut to the width with "…" (UTF-8 safe). Binary search over characters,
-- and remembered: the same lines come back every second.
local fitCache = {}
local function fit(text, font, w)
    local key = font .. "\1" .. text
    local hit = fitCache[key]
    if hit then return hit end
    surface.SetFont(font)
    local out = text
    if surface.GetTextSize(text) > w then
        local lo, hi = 1, (utf8.len(text) or #text) - 1
        local function prefix(n) return text:sub(1, (utf8.offset(text, n + 1) or (#text + 1)) - 1) .. "…" end
        out = prefix(1)
        while lo <= hi do
            local mid = math.floor((lo + hi) / 2)
            local p = prefix(mid)
            if surface.GetTextSize(p) <= w then out, lo = p, mid + 1 else hi = mid - 1 end
        end
    end
    if table.Count(fitCache) > 300 then fitCache = {} end
    fitCache[key] = out
    return out
end

local lineH = {}
local function fontHeight(font)
    if not lineH[font] then
        surface.SetFont(font)
        local _, th = surface.GetTextSize("Ag")
        lineH[font] = th + 2
    end
    return lineH[font]
end

-- The corner window's rows, built once a second (texts change at most that often)
local layout
local function buildLayout()
    local s = state
    local rows = {}   -- { text, font, color, h }
    local function add(text, font, color)
        font = font or "DispHUD"
        rows[#rows + 1] = { fit(text, font, W - 2 * PAD), font, color or C.text, fontHeight(font) }
    end
    if s.finished then
        add("Смена окончена", "DispHUD_Big")
        add("Отчёт — в чате. Новый наряд: !рейс", "DispHUD_Small", C.dim)
    else
        if s.title then add((s.title:gsub("^Рейс %d+ · ", "")), "DispHUD_Small", C.dim) end
        if s.stop then
            if s.standing then
                add(s.stop .. (s.siding and " — смена кабины" or ""), "DispHUD_Big")
                local left = (s.time or 0) - now()
                if left > 0 then
                    add(Format("Отправление %s · через %s", hhmm(s.time), mmss(left)), "DispHUD", C.ok)
                else
                    add(Format("Отправление %s · пора, опоздание %s", hhmm(s.time), mmss(left)), "DispHUD_Bold",
                        -left > (s.tol or 15) and C.late or C.early)
                end
                if s.after then add("Далее: " .. s.after, "DispHUD_Small", C.dim) end
            else
                add("След.: " .. s.stop, "DispHUD_Big")
                local d, tol = s.dev or 0, s.tol or 15
                local txt, col
                if math.abs(d) <= tol then txt, col = "по графику", C.ok
                elseif d > 0 then txt, col = "опоздание " .. mmss(d), C.late
                else txt, col = "раньше на " .. mmss(d), C.early end
                add(Format("Прибытие %s · %s", s.time and hhmm(s.time) or "?", txt), "DispHUD_Bold", col)
            end
        end
        if s.route then add("Маршрут: " .. s.route, "DispHUD_Small", C.dim) end
        if s.order then
            add(s.order, "DispHUD_Bold", C.order)
            if not s.orderAck then add("Подтвердите: !понял", "DispHUD_Small", C.order) end
        end
    end
    add("!панель — график и сообщения", "DispHUD_Small", Color(120, 128, 140))
    local h = 26 + PAD * 2
    for _, r in ipairs(rows) do h = h + r[4] end
    layout = { rows = rows, h = h, head = Format("ДЦХ · Рейс %d/%d", s.ti or 0, s.tn or 0), clock = hhmm(now()) }
end

hook.Add("HUDPaint", "Dispatcher_HUD", function()
    if not cvHud:GetBool() or not state or CurTime() - stateAt > 3 then return end
    local sec = math.floor(CurTime())
    if layoutSec ~= sec or not layout then buildLayout() layoutSec = sec end
    local L = layout
    local x, y = ScrW() - W - 20, 20
    draw.RoundedBox(6, x, y, W, L.h, C.bg)
    draw.RoundedBoxEx(6, x, y, W, 26, C.head, true, true, false, false)
    draw.SimpleText(L.head, "DispHUD_Bold", x + PAD, y + 13, C.text, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
    draw.SimpleText(L.clock, "DispHUD_Bold", x + W - PAD, y + 13, C.text, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
    local cy = y + 26 + PAD
    for _, r in ipairs(L.rows) do
        draw.SimpleText(r[1], r[2], x + PAD, cy, r[3])
        cy = cy + r[4]
    end
end)

--------------------------------------------------------------------------------
-- Big window
--------------------------------------------------------------------------------
local function requestTT()
    net.Start("Dispatcher_TTReq") net.SendToServer()
end

local function openPanel()
    if IsValid(frame) then frame:Remove() return end   -- the command toggles
    frame = vgui.Create("DFrame")
    frame:SetSize(math.min(900, ScrW() - 80), math.min(560, ScrH() - 80))
    frame:Center()
    frame:SetTitle("ДЦХ — диспетчер")
    frame:MakePopup()
    frame:SetSizable(true)
    frame:SetDeleteOnClose(true)

    local sheet = vgui.Create("DPropertySheet", frame)
    sheet:Dock(FILL)

    -- timetable
    local ttPanel = vgui.Create("DPanel", sheet)
    ttPanel:SetPaintBackground(false)
    local header = vgui.Create("DLabel", ttPanel)
    header:Dock(TOP)
    header:SetFont("DispHUD_Bold")
    header:SetTall(24)
    header:SetTextColor(Color(30, 30, 30))
    local list = vgui.Create("DListView", ttPanel)
    list:Dock(FILL)
    list:SetMultiSelect(false)
    list:AddColumn(""):SetFixedWidth(18)
    list:AddColumn("Остановка"):SetWidth(220)
    list:AddColumn("Прибытие"):SetFixedWidth(72)
    list:AddColumn("±"):SetFixedWidth(56)
    list:AddColumn("Отправление"):SetFixedWidth(84)
    list:AddColumn("±"):SetFixedWidth(56)
    list:AddColumn("Заметки")
    sheet:AddSheet("График", ttPanel, "icon16/time.png")

    -- messages
    local msgList = vgui.Create("DListView", sheet)
    msgList:SetMultiSelect(false)
    msgList:AddColumn("Время"):SetFixedWidth(70)
    msgList:AddColumn("Сообщение")
    sheet:AddSheet("Сообщения", msgList, "icon16/comments.png")

    -- route chain
    local routeList = vgui.Create("DListView", sheet)
    routeList:SetMultiSelect(false)
    routeList:AddColumn("Маршрут до следующей остановки")
    sheet:AddSheet("Маршрут", routeList, "icon16/arrow_switch.png")

    local function styleLine(line, bold, color)
        for _, col in ipairs(line.Columns) do
            if bold then col:SetFont("DermaDefaultBold") end
            if color then col:SetTextColor(color) end
        end
    end

    function frame:RefreshTimetable()
        list:Clear()
        routeList:Clear()
        if not tt then header:SetText("Загрузка…") return end
        header:SetText("  " .. (tt.header or ""))
        for _, tr in ipairs(tt.trips or {}) do
            local l = list:AddLine("", tr.title .. (tr.done and "  ✓" or (tr.current and "  ← текущий" or "")), "", "", "", "", "")
            styleLine(l, true, tr.done and Color(120, 120, 120) or (tr.current and Color(20, 70, 160) or nil))
            for _, r in ipairs(tr.stops or {}) do
                local l2 = list:AddLine(r.here and "▶" or "", "    " .. r.name, r.arr or "", r.arrDev or "",
                    r.dep or "", r.depDev or "", r.notes or "")
                if r.here then styleLine(l2, true, Color(20, 70, 160)) end
                if tr.done then styleLine(l2, false, Color(130, 130, 130)) end
            end
        end
        if tt.chain and #tt.chain > 0 then
            for _, step in ipairs(tt.chain) do routeList:AddLine(step) end
        else
            routeList:AddLine("Цепочка не построена: маршруты готовятся у каждого светофора.")
        end
    end

    function frame:RefreshMessages()
        msgList:Clear()
        for i = #messages, 1, -1 do msgList:AddLine(messages[i].time, messages[i].text) end
    end

    frame:RefreshTimetable()
    frame:RefreshMessages()
    requestTT()
    -- keep it fresh while open
    local name = "Dispatcher_PanelRefresh"
    timer.Create(name, 5, 0, function()
        if not IsValid(frame) then timer.Remove(name) return end
        requestTT()
    end)
end

concommand.Add("dispatcher_panel", openPanel)
