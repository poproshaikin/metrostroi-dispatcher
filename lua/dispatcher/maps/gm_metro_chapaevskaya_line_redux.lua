-- Chapaevskaya line (workshop 2944509317): markup exported with !экспорт.
-- 8 stations 101..108. Platform 1 (path I): 101 -> 108, platform 2 (path II): 108 -> 101.
-- Data saved on a server in data/dispatcher/ takes priority over this file.
-- Not marked yet: stop marks (!знак).
return {
    names = {
        [102] = "Чапаевский парк",
        [106] = "Токоями", -- the map's StationConfigurations has a Latin "o" ("Токoями")
    },

    -- Turnback dead ends (Metrostroi track path + stop mark x, m)
    sidings = {
        { name = "Заря т3", station = 101, from = 2, path = 16, x = 944.88853683357, dir = false },
        { name = "Заря т4", station = 101, from = 2, path = 17, x = 15078.917874133, dir = true },
        { name = "Перловская т3", station = 104, from = 2, path = 21, x = 152.19402347374, dir = true },
        -- the same dead end for trains from Заря (path I): at 104/1 change cabs, back
        -- into т3 (PLDM, PLD-3), change cabs, out by PL3 (PL3-2) onto 104/2 from its
        -- far end, change cabs again, depart towards Заря
        { name = "Перловская т3 (с I пути)", station = 104, from = 1, path = 21, x = 152.19402347374, dir = true,
          reverseIn = true, reverseOut = true },
        { name = "Токоями т3", station = 106, from = 1, path = 19, x = 163.73180483093, dir = true },
        { name = "Токоями т4", station = 106, from = 1, path = 20, x = 160.86335811539, dir = true },
        { name = "Красноярская т3", station = 108, from = 1, path = 15, x = 161.40009541168, dir = true },
        { name = "Красноярская т4", station = 108, from = 1, path = 18, x = 162.12332568512, dir = true },
    },

    -- The stations' own automatic turnover: trigger_multiple entities that throw
    -- the switches into т3 / т4 when a train passes (Заря zr1/zr2, Токоями
    -- tk3/tk4, Красноярская kr3/kr4). Disabled while the dispatcher runs
    -- (dispatcher_station_auto 0), they fought its routes.
    stationAutomation = {
        "zr1_trig1", "zr1_trig2", "zr1_trig3", "zr1_trig4", "zr2_trig1", "zr2_trig2", "zr2_trig3", "zr2_trig4",
        "tk3_trig1", "tk3_trig2", "tk3_trig3", "tk3_trig4", "tk4_trig1", "tk4_trig2", "tk4_trig3", "tk4_trig4",
        "kr3_trig1", "kr3_trig2", "kr3_trig3", "kr3_trig4", "kr4_trig1", "kr4_trig2", "kr4_trig3", "kr4_trig4",
    },
    -- With the automation on, it sends trains into т4 (by default only that one
    -- is on): plan the same dead end while it is free
    turnbackPrefer = {
        [101] = "Заря т4",
        [106] = "Токоями т4",
        [108] = "Красноярская т4",
    },

    -- Depot (behind Заря): entered from the turnover dead ends, straight on past
    -- their stop marks — V2 (right behind т4, route DEPOT2, ZRAO4-) and V1 (right
    -- behind т3, DEPOT1, ZRAO3-). Past them the depot is not in the track data.
    -- NOT the X2 / X1 throat further along the main tracks: service tracks.
    -- The canals: world segments start (a, gate side) -> end (b).
    depotEntry = "101/2",  -- into the depot from Заря, path II (straight on past т4)
    depotExit = "101/1",   -- out by E1 onto path I to Заря
    depotRoutes = {
        V2 = { "DEPOT2" },
        V1 = { "DEPOT1" },
    },
    -- The way to each canal, signal by signal (from V2 behind т4). Canal 5 is
    -- from a real run; 6..8 are the same way with the other P2 route (P2-Dn),
    -- not driven yet. Canals 1..4: M10 straight to P1 (M10-P1), then P1-Dn —
    -- from the route names and targets in the map data, not driven yet.
    depotWays = {
        ["1"] = { { "V2", "DEPOT2" }, { "M4", "M4-M10" }, { "M10", "M10-P1" }, { "P1", "P1-D1" } },
        ["2"] = { { "V2", "DEPOT2" }, { "M4", "M4-M10" }, { "M10", "M10-P1" }, { "P1", "P1-D2" } },
        ["3"] = { { "V2", "DEPOT2" }, { "M4", "M4-M10" }, { "M10", "M10-P1" }, { "P1", "P1-D3" } },
        ["4"] = { { "V2", "DEPOT2" }, { "M4", "M4-M10" }, { "M10", "M10-P1" }, { "P1", "P1-D4" } },
        ["5"] = { { "V2", "DEPOT2" }, { "M4", "M4-M10" }, { "M10", "M10-M14" }, { "M14", "M14-P2" }, { "P2", "P2-D5" } },
        ["6"] = { { "V2", "DEPOT2" }, { "M4", "M4-M10" }, { "M10", "M10-M14" }, { "M14", "M14-P2" }, { "P2", "P2-D6" } },
        ["7"] = { { "V2", "DEPOT2" }, { "M4", "M4-M10" }, { "M10", "M10-M14" }, { "M14", "M14-P2" }, { "P2", "P2-D7" } },
        ["8"] = { { "V2", "DEPOT2" }, { "M4", "M4-M10" }, { "M10", "M10-M14" }, { "M14", "M14-P2" }, { "P2", "P2-D8" } },
    },
    depotTracks = {
        { name = "1", a = { -5886.61, -7923.08, 546.87 }, b = { -5886.43, -12696.7, 546.79 } },
        { name = "2", a = { -5620.9, -7944.81, 546.92 }, b = { -5621.2, -12719.04, 546.64 } },
        { name = "3", a = { -5356.1, -7926.56, 546.72 }, b = { -5356.41, -12712.95, 546.99 } },
        { name = "4", a = { -5089.51, -7917.09, 546.93 }, b = { -5091.77, -12704.81, 546.76 } },
        { name = "5", a = { -4827.55, -7921.41, 546.84 }, b = { -4828.49, -12703.3, 546.88 } },
        { name = "6", a = { -4561.69, -7921.85, 546.99 }, b = { -4562.19, -12708.38, 546.71 } },
        { name = "7", a = { -4297.43, -7939.63, 546.8 }, b = { -4296.78, -12713.96, 546.79 } },
        { name = "8", a = { -4031.7, -7910.14, 546.9 }, b = { -4032.15, -12696.35, 546.7 } },
    },

    -- Learned run times between platforms, s (no data yet: 106/1 > 107/1)
    runs = {
        ["101/1>102/1"] = 127,
        ["102/1>103/1"] = 119,
        ["103/1>104/1"] = 181,
        ["104/1>105/1"] = 129,
        ["105/1>106/1"] = 127,
        ["107/1>108/1"] = 163,
        ["108/2>107/2"] = 160,
        ["107/2>106/2"] = 141,
        ["106/2>105/2"] = 127,
        ["105/2>104/2"] = 166,
        ["104/2>103/2"] = 151,
        ["103/2>102/2"] = 115,
        ["102/2>101/2"] = 127,
    },
}
