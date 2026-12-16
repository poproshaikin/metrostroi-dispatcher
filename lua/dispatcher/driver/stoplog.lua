--------------------------------------------------------------------------------
-- Driver bot: one line per platform stop in data/dispatcher/bot_stops.csv
--------------------------------------------------------------------------------
local Line = Dispatcher.Line
local S = Dispatcher.Schedule
local DR = Dispatcher.Driver
local P = DR._   -- the driver's internals shared between its files (see driver.lua)

--------------------------------------------------------------------------------
-- Stop summary: one line per platform stop in data/dispatcher/bot_stops.csv
-- (and the console), to tune the braking on many stops, not by eye
--------------------------------------------------------------------------------
local STOPS_FILE = "dispatcher/bot_stops.csv"
local STOPS_HEAD = "time;map;train;station;platform;v300;brakeD;brakeV;handD;handV;firstErr;finalErr;"
    .. "toDoors;doorsOpen;closedToGo;released;valveBackup;lkvd;noCode;drawUp;result\n"

local function num(x, f) return x and Format(f or "%.1f", x) or "" end

local function stopWrite(bot, r, result)
    bot.rec = nil
    if not r.v300 and not r.tStop then return end   -- (picked up too close to tell)
    local line = table.concat({
        os.date("%Y-%m-%d %H:%M:%S"), game.GetMap(), tostring(bot.cid), tostring(r.pl.title or "?"), tostring(r.pl.index or ""),
        num(r.v300), num(r.brakeD, "%.0f"), num(r.brakeV), num(r.handD, "%.0f"), num(r.handV),
        num(r.firstErr), num(r.finalErr),
        num(r.tDoors and r.tStop and r.tDoors - r.tStop), num(r.tClosed and r.tDoors and r.tClosed - r.tDoors),
        num(r.tGo and r.tClosed and r.tGo - r.tClosed),
        tostring(r.released), r.backup and "1" or "0", r.lkvd and "1" or "0", r.noCode and "1" or "0",
        r.drawUp and "1" or "0", result }, ";")
    if not file.Exists(STOPS_FILE, "DATA") then file.CreateDir("dispatcher"); file.Write(STOPS_FILE, STOPS_HEAD) end
    file.Append(STOPS_FILE, line .. "\n")
    DR.Log(bot, Format("stop at %s: %s, first %s m, final %s m (+ short / - past), braking from %s m at %s km/h, "
        .. "valve from %s m at %s, doors after %s s, off %s s after closing%s%s%s",
        tostring(r.pl.title), result, num(r.firstErr), num(r.finalErr), num(r.brakeD, "%.0f"), num(r.brakeV, "%.0f"),
        num(r.handD, "%.0f"), num(r.handV, "%.0f"), num(r.tDoors and r.tStop and r.tDoors - r.tStop),
        num(r.tGo and r.tClosed and r.tGo - r.tClosed), r.lkvd and ", ЛКВД" or "", r.noCode and ", code lost" or "",
        r.drawUp and ", drew up" or ""))
end

local function stopRec(bot, st, p)
    local r = bot.rec
    local pl = p.platform
    -- the target changed: the stop is over (or the train never stopped there)
    if r and pl ~= r.pl then
        stopWrite(bot, r, r.tGo and "ok" or r.tStop and (r.tDoors and "ok" or "no doors") or "passed")
        r = nil
    end
    -- (at the platform the plan is a dwell, not a stop: the doors are seen there)
    if not pl or not (p.stop or (p.dwell and r)) or pl.siding or pl.depot then return end
    local d = st.stop == pl and st.distToStop or (p.overrun and -p.overrun) or nil
    if not r then
        if not d or d > 400 or (st.stopped and not p.dwell and d > 60) then return end
        r = { pl = pl, released = 0 }
        bot.rec = r
    end
    local now = CurTime()
    if d and not r.v300 and d <= 300 and not r.tStop then r.v300 = st.speed end
    if not r.tStop then
        if bot.braking and not r.brakeD and d then r.brakeD, r.brakeV = d, st.speed end
        if bot.lowStop and not r.handD and d then r.handD, r.handV = d, st.speed end
        if r.wasBraking and not bot.braking and not st.stopped then r.released = r.released + 1 end
        r.wasBraking = bot.braking
        if bot.pnBackup then r.backup = true end
        local lim = DR.ArsLimit(bot.head)
        if (lim == nil or lim == 0) and not st.stopped and d and d > 0 then r.noCode = true end
    end
    if bot.lkvd and not r.tGo then r.lkvd = true end
    -- (a stand at a red signal on the approach is no stop)
    if st.stopped and not r.tStop and d and (d < 60 or p.dwell) then r.tStop, r.firstErr = now, d end
    if r.tStop and not r.tDoors and not st.stopped then r.drawUp = true end
    if bot.doorsState == "open" and not r.tDoors then r.tDoors, r.finalErr = now, d end
    if bot.doorsState == "closed" and r.tDoors and not r.tClosed then r.tClosed = now end
    if r.tClosed and not r.tGo and st.speed > 1 then r.tGo = now end
end

P.stopRec = stopRec
