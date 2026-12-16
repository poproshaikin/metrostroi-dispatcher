--------------------------------------------------------------------------------
-- Driver bot: the doors at a platform
--------------------------------------------------------------------------------
local Line = Dispatcher.Line
local S = Dispatcher.Schedule
local DR = Dispatcher.Driver
local P = DR._   -- the driver's internals shared between its files (see driver.lua)
-- (from the other files of the driver)
local function inp(...) return P.inp(...) end
local function platformOnCabLeft(...) return P.platformOnCabLeft(...) end
local function press(...) return P.press(...) end
local function rnd(...) return P.rnd(...) end
local function say(...) return P.say(...) end

local MIN_OPEN = 12          -- s the doors stay open at least, even when running late
local MIN_OPEN_TURN = 35     -- ...and before a dead end (everybody gets off; the saloon lights go off at 12 s)
local CLOSE_AHEAD = 3      -- s before the departure the doors start closing (they take ~3 s)

local function doors(bot, st, p)
    local head = bot.head
    local open = st.doors.left or st.doors.right
    if bot.doorsFor ~= p.platform then
        bot.doorsFor, bot.doorsState = p.platform, nil
    end
    if p.platform.siding or p.platform.depot then return true end   -- nobody gets on or off there
    local now = Line.Now()
    local closeAt = p.dep and (p.dep - CLOSE_AHEAD) or math.huge
    if not st.stopped then bot.stopT = nil elseif not bot.stopT then bot.stopT, bot.openDelay = CurTime(), rnd(1.0, 2.5) end
    if not bot.doorsState and not st.stopped then return false end   -- never on the move
    if not bot.doorsState and CurTime() - bot.stopT < bot.openDelay then return false end
    if not bot.doorsState then
        -- late or not, the passengers get their doors: the stand is just shorter
        local left = platformOnCabLeft(head, p.platform)
        if left == nil then bot.doorsState = "skip" return true end
        inp(head, "VUD1", "Set", 0)
        local _, which = platformOnCabLeft(head, p.platform)
        DR.Log(bot, Format("doors: open %s at %s (platform %s)", left and "LEFT (KDL)" or "RIGHT (KDP)", tostring(p.platform.title), tostring(which)))
        -- the button handler checks VUD1 on this side: give the switch time to come back
        timer.Simple(rnd(0.6, 1.1), function() if IsValid(head) then press(head, left and "KDL" or "KDP", rnd(0.4, 0.8)) end end)
        bot.doorsState, bot.doorsT = "opening", CurTime()
        return false
    end
    if bot.doorsState == "opening" then
        local t = CurTime() - bot.doorsT
        if open then
            bot.doorsState = "open"
        elseif t > 3 and not bot.vbdTried and istable(head.VBD) then
            -- 81-717 МВМ: the door command passes only with ASNP confirming the
            -- side (K1/K2) or the door-blocking switch ВБД off; ASNP not set up
            -- on a fresh train: switch ВБД off and press again, as a driver does
            bot.vbdTried = true
            inp(head, "VBD", "Set", 0)
            local panel = head.Panel or {}
            DR.Log(bot, Format("doors did not open (DoorsLeft=%s DoorsRight=%s VUD1=%s): ВБД off, pressing again",
                tostring(panel.DoorsLeft), tostring(panel.DoorsRight), tostring(head.VUD1 and head.VUD1.Value)))
            say(bot.cid, "Машинист: двери заблокированы АСНП, выключил ВБД.")
            local left = platformOnCabLeft(head, p.platform)
            timer.Simple(0.4, function() if IsValid(head) then press(head, left and "KDL" or "KDP", 0.6) end end)
        elseif t > 8 then
            bot.doorsState = "open"
            DR.Log(bot, "doors still shut, going on")
        end
    end
    if (bot.doorsState == "open" or bot.doorsState == "opening") and now >= closeAt
        and CurTime() - bot.doorsT >= (p.turnAhead and MIN_OPEN_TURN or MIN_OPEN) then
        inp(head, "VUD1", "Set", 1)
        bot.doorsState, bot.doorsT = "closing", CurTime()
    end
    if bot.doorsState == "closing" then
        if not open then bot.doorsState = "closed" return true end
        if CurTime() - bot.doorsT > 15 and not bot.warnedDoors then
            bot.warnedDoors = true
            say(bot.cid, "Машинист: двери не закрываются, жду.")
        end
        return false
    end
    return bot.doorsState == "closed" or bot.doorsState == "skip"
end

P.doors = doors
