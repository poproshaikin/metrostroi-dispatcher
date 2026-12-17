--------------------------------------------------------------------------------
-- Dispatcher.Track — the interlocking as the dispatcher sees it: switches,
-- signals, routes, invitation signals, track circuits, platform boards.
--
-- With Line (trains, platforms, track data) the only place the modules reach
-- Metrostroi's entities and their internals: when Metrostroi changes, these
-- two files are the ones to fix.
--------------------------------------------------------------------------------
Dispatcher = Dispatcher or {}
local T = Dispatcher.Track or {}
Dispatcher.Track = T

-- All switches / all signals on the map
function T.Switches() return ents.FindByClass("gmod_track_switch") end
function T.Signals() return ents.FindByClass("gmod_track_signal") end

function T.SwitchByName(name) return Metrostroi.GetSwitchByName(name) end

-- "main" / "alt" (nil: no such switch), and the switch
function T.SwitchPos(name)
    local sw = T.SwitchByName(name)
    if not IsValid(sw) then return end
    return (sw:GetSignal() ~= 0) and "alt" or "main", sw
end

-- Throw a switch by name to "main" / "alt" (nothing if it is there already)
function T.SetSwitch(name, pos)
    local s = T.SwitchByName(name)
    if IsValid(s) and ((s:GetSignal() ~= 0) and "alt" or "main") ~= pos then s:SendSignal(pos, nil, true) end
end

-- Is the switch set to its diverging track?
function T.IsAlt(sw) return sw.AlternateTrack and true or false end

-- Metrostroi throws a switch set to "-" back to "+" 20 s after it was last
-- commanded: this counts as a command now (keeps it where it is)
function T.HoldSwitch(sw) sw.LastSignalTime = CurTime() end

-- Open route `index` of signal entity `ent`. Its other MANUAL route is closed
-- first (it stays "opened" otherwise). Not for ordinary routes: Metrostroi's
-- CloseRoute throws every switch of the route to "+" (it compares an undefined
-- SwitchState), even ones nobody asked for. Returns ok.
function T.OpenRoute(ent, index)
    local last = ent.LastOpenedRoute and ent.Routes[ent.LastOpenedRoute]
    if last and last.Manual and ent.LastOpenedRoute ~= index then
        pcall(ent.CloseRoute, ent, ent.LastOpenedRoute)
    end
    return (pcall(ent.OpenRoute, ent, index))
end

-- A signal closed by hand (!sclose <signal>) stays red whatever route is set.
-- Open it again; returns true if it was closed.
function T.ReopenSignal(ent)
    if not ent.Close then return false end
    ent.Close = false
    return true
end

-- Is signal entity `ent` a light signal (not an ARS-only one), and does it show red?
function T.IsLight(ent) return not ent.ARSOnly end
function T.ShowsRed(ent) return ent.Red and true or false end

-- Invitation (white) signal of signal entity `ent`
function T.HasInvitation(ent) return (ent.GoodInvationSignal or 0) ~= 0 end
function T.InvitationOn(ent) return ent.InvationSignal and true or false end
function T.SetInvitation(ent, on) ent.InvationSignal = on and true or false end

-- Is the track circuit of signal entity `e` occupied? (as Metrostroi's own
-- check: occupied, ?, first train) — nil when the signal is off the track data
function T.SignalOccupied(e)
    local tp = e.TrackPosition
    if not (e.Node and tp) then return end
    return Metrostroi.IsTrackOccupied(e.Node, tp.x, tp.forward, e.ARSOnly and "ars" or "light")
end

-- Platform departure board (ПУИ): the platform entity's boarding timer
-- (CurTime() of the departure; nil while no train boards there), the wagon
-- boarding there, its board. A station can have several platform entities on
-- one track (and two of them can share one board).
function T.PlatformEnts() return ents.FindByClass("gmod_track_platform") end
function T.BoardingTrain(pe) return IsValid(pe.CurrentTrain) and pe.CurrentTrain or nil end
function T.Board(pe) return IsValid(pe.PUI) and pe.PUI or nil end
function T.BoardTimer(pe) return pe.Timer end
function T.SetBoardTimer(pe, t) pe.Timer = t end
