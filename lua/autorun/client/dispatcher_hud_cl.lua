--------------------------------------------------------------------------------
-- Metrostroi Dispatcher — client: the driver's panel
--   corner window (always, while there is a timetable): next stop, schedule
--   deviation, the route ahead, the active order   — dispatcher_hud 0/1
--   big window (!панель / dispatcher_panel): timetable, messages, route chain
-- Server side: lua/dispatcher/hud.lua
--------------------------------------------------------------------------------
local cvHud = CreateClientConVar("dispatcher_hud", "1", true, false, "Show the dispatcher corner window")

-- type roles: label (small caps), value, title (station); head bar; pill
surface.CreateFont("DispHUD_Label", { font = "Roboto", size = 13, weight = 700, extended = true })
surface.CreateFont("DispHUD_Value", { font = "Roboto", size = 17, weight = 500, extended = true })
surface.CreateFont("DispHUD_Title", { font = "Roboto", size = 22, weight = 700, extended = true })
surface.CreateFont("DispHUD_Head",  { font = "Roboto", size = 15, weight = 700, extended = true })
surface.CreateFont("DispHUD_Pill",  { font = "Roboto", size = 14, weight = 700, extended = true })

local C = {
    bg = Color(16, 19, 24, 225), headBg = Color(28, 34, 44, 245), text = Color(236, 239, 243),
    dim = Color(150, 158, 170), faint = Color(105, 112, 124), line = Color(255, 255, 255, 22),
    head = Color(70, 130, 220), ok = Color(80, 200, 120), early = Color(235, 190, 60),
    late = Color(235, 85, 75), order = Color(250, 160, 60),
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
--
-- Three type roles only: LABEL (small caps, dim) over VALUE (regular) and the
-- station name (TITLE). The schedule state is a coloured pill and the accent
-- stripe on the left; an order is a tinted banner. Built once a second into a
-- list of draw commands, the paint hook only replays them.
--------------------------------------------------------------------------------
local W, PAD, HEAD = 320, 12, 28

-- Text cut to the width with "…" (UTF-8 safe). Binary search over characters,
-- and remembered: the same lines come back every second.
local fitCache, fitCount = {}, 0
local function fit(text, font, w)
    local key = font .. "\1" .. w .. "\1" .. text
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
    fitCount = fitCount + 1
    if fitCount > 300 then fitCache, fitCount = {}, 0 end
    fitCache[key] = out
    return out
end

local function textW(text, font) surface.SetFont(font) return (surface.GetTextSize(text)) end
local hCache = {}
local function textH(font)
    if not hCache[font] then surface.SetFont(font) local _, h = surface.GetTextSize("ЁAg") hCache[font] = h end
    return hCache[font]
end

-- schedule state -> text of the pill, its colour
-- On the run it is a forecast of the arrival against the plan (from the distance
-- left), not a fact: "отставание" / "опережение"
local function devPill(d, tol)
    if math.abs(d) <= tol then return "по графику", C.ok end
    if d > 0 then return "отставание " .. mmss(d), C.late end
    return "опережение " .. mmss(d), C.early
end

local layout
local function buildLayout()
    local s = state
    local ops = {}          -- draw commands, relative to the window's top left
    local y = HEAD + PAD
    local inner = W - 2 * PAD
    local accent = C.head

    local function text(t, font, color, x, align)
        ops[#ops + 1] = { "t", t, font, color, x or PAD, y, align or TEXT_ALIGN_LEFT }
    end
    local function label(t)
        text(t, "DispHUD_Label", C.dim)
        y = y + textH("DispHUD_Label") + 1
    end
    local function line(t, font, color)
        text(fit(t, font, inner), font, color or C.text)
        y = y + textH(font) + 2
    end
    local function gap(n) y = y + (n or 8) end
    local function sep()
        ops[#ops + 1] = { "b", PAD, y, inner, 1, C.line }
        gap(9)
    end
    -- a value on the left and a coloured pill on the right of the same row
    local function valuePill(value, pill, pcol)
        local fh = textH("DispHUD_Value")
        local pw = textW(pill, "DispHUD_Pill") + 14
        text(fit(value, "DispHUD_Value", inner - pw - 8), "DispHUD_Value", C.text)
        ops[#ops + 1] = { "r", W - PAD - pw, y - 1, pw, fh + 2, ColorAlpha(pcol, 55) }
        ops[#ops + 1] = { "t", pill, "DispHUD_Pill", pcol, W - PAD - pw / 2, y + fh / 2, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER }
        y = y + fh + 4
    end

    if s.finished then
        label("СМЕНА")
        line("Окончена", "DispHUD_Title")
        line("Отчёт — в чате · новый наряд: !рейс", "DispHUD_Value", C.dim)
    else
        if s.title then line((s.title:gsub("^Рейс %d+ · ", "")), "DispHUD_Label", C.dim) gap(4) end
        if s.stop then
            if s.standing then
                label(s.siding and "СМЕНА КАБИНЫ" or "СТОЯНКА")
                line(s.stop, "DispHUD_Title")
                local left = (s.time or 0) - now()
                local pill, pcol
                if left > 0 then pill, pcol = "через " .. mmss(left), C.ok
                else
                    pill = "пора · +" .. mmss(left)
                    pcol = -left > (s.tol or 15) and C.late or C.early
                end
                accent = pcol
                valuePill("Отпр. " .. hhmm(s.time), pill, pcol)
                if s.after then line("далее — " .. s.after, "DispHUD_Value", C.dim) end
            else
                label("СЛЕДУЮЩАЯ")
                line(s.stop, "DispHUD_Title")
                local pill, pcol = devPill(s.dev or 0, s.tol or 15)
                accent = pcol
                valuePill((s.label or "Приб.") .. " " .. (s.time and hhmm(s.time) or "?"), pill, pcol)
            end
        end
        if s.route then
            sep()
            label("МАРШРУТ")
            line(s.route, "DispHUD_Value")
        end
        if s.order then
            gap(4)
            local bh = textH("DispHUD_Value") + (s.orderAck and 0 or textH("DispHUD_Label") + 2) + 12
            ops[#ops + 1] = { "r", PAD - 4, y, inner + 8, bh, ColorAlpha(C.order, 40) }
            ops[#ops + 1] = { "b", PAD - 4, y, 3, bh, C.order }
            y = y + 6
            text(fit(s.order, "DispHUD_Value", inner - 6), "DispHUD_Value", C.order, PAD + 4)
            y = y + textH("DispHUD_Value") + 2
            if not s.orderAck then
                text("подтвердите: !понял", "DispHUD_Label", C.order, PAD + 4)
                y = y + textH("DispHUD_Label") + 2
            end
            y = y + 6
            accent = C.order
        end
    end
    gap(6)
    text("!панель — график и сообщения", "DispHUD_Label", C.faint)
    y = y + textH("DispHUD_Label") + PAD

    layout = {
        ops = ops, h = y, accent = accent,
        head = Format("Рейс %d из %d", s.ti or 0, s.tn or 0),
        clock = os.date("!%H:%M", math.floor(now())),
    }
end

hook.Add("HUDPaint", "Dispatcher_HUD", function()
    if not cvHud:GetBool() or not state or CurTime() - stateAt > 3 then return end
    local sec = math.floor(CurTime())
    if layoutSec ~= sec or not layout then buildLayout() layoutSec = sec end
    local L = layout
    local x, y = ScrW() - W - 20, 20
    -- body, header, accent stripe
    draw.RoundedBox(6, x, y, W, L.h, C.bg)
    draw.RoundedBoxEx(6, x, y, W, HEAD, C.headBg, true, true, false, false)
    surface.SetDrawColor(L.accent)
    surface.DrawRect(x, y + HEAD, 3, L.h - HEAD - 6)
    draw.SimpleText("ДЦХ", "DispHUD_Head", x + PAD, y + HEAD / 2, C.text, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
    draw.SimpleText(L.head, "DispHUD_Label", x + PAD + textW("ДЦХ", "DispHUD_Head") + 8, y + HEAD / 2, C.dim,
        TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
    draw.SimpleText(L.clock, "DispHUD_Head", x + W - PAD, y + HEAD / 2, C.text, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
    for _, o in ipairs(L.ops) do
        if o[1] == "t" then
            draw.SimpleText(o[2], o[3], x + o[5], y + o[6], o[4], o[7], o[8] or TEXT_ALIGN_TOP)
        elseif o[1] == "r" then
            draw.RoundedBox(4, x + o[2], y + o[3], o[4], o[5], o[6])
        else
            surface.SetDrawColor(o[6])
            surface.DrawRect(x + o[2], y + o[3], o[4], o[5])
        end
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
    header:SetFont("DispHUD_Head")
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

--------------------------------------------------------------------------------
-- Station interval clocks: while the dispatcher marks one ("DCX_Dep" = CurTime of
-- the departure of the train standing there), it counts down to the departure
-- instead of up from the last train. The clock's own Think still runs first
-- (it builds its digit models); only the digits are overridden.
--------------------------------------------------------------------------------
local function patchClock()
    local stored = scripted_ents.GetStored("gmod_track_clock_interval")
    local ENT = stored and stored.t
    if not ENT or ENT.DCX_Patched or not ENT.Think then return ENT ~= nil end
    local orig = ENT.Think
    ENT.Think = function(self, ...)
        local ret = orig(self, ...)
        local dep = self:GetNW2Float("DCX_Dep", 0)
        if dep > 0 and self.Digits then
            local left = math.Clamp(math.ceil(dep - CurTime()), 0, 9 * 60 + 59)
            local d = { math.floor(left / 60), math.floor((left % 60) / 10), left % 10 }
            for i = 1, 3 do
                if IsValid(self.Digits[i]) then self.Digits[i]:SetSkin(d[i]) end
            end
        end
        return ret
    end
    ENT.DCX_Patched = true
    return true
end
hook.Add("InitPostEntity", "Dispatcher_ClockCountdown", function()
    if not patchClock() then timer.Simple(5, patchClock) end
end)
patchClock()   -- after a reload
