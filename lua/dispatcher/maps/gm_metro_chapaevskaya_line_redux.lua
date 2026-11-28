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
        { name = "Токоями т3", station = 106, from = 1, path = 19, x = 163.73180483093, dir = true },
        { name = "Токоями т4", station = 106, from = 1, path = 20, x = 160.86335811539, dir = true },
        { name = "Красноярская т3", station = 108, from = 1, path = 15, x = 161.40009541168, dir = true },
        { name = "Красноярская т4", station = 108, from = 1, path = 18, x = 162.12332568512, dir = true },
    },

    -- Depot (behind Заря): both main tracks run on past т3 / т4 into the depot
    -- throat (signals X1 on path I, X2 on path II, routes X1-D1..D8 / X2-D1..D8).
    -- The canals themselves are not in the track data: world segments
    -- start (a, gate side) -> end (b).
    depotEntry = "101/2",  -- into the depot from Заря, path II (straight on past т4)
    depotExit = "101/1",   -- out by E1 onto path I to Заря
    -- Signal routes into the depot (by route name). Path II past Заря: ZR16
    -- straight on past т4 (ZR2-D, ZRP-), ZR4 onto the depot track (ZRAO4+), then
    -- the throat signal X2 (path I: X1) to canal n by route X2-Dn — the canal exit
    -- signals D1..D8 stand on the fan tracks of canals 1..8.
    depotRoutes = {
        ZR16 = { "ZR2-D" },
        ZR4 = { "DEPOT-ZR4" },
        X2 = { "X2-D1", "X2-D2", "X2-D3", "X2-D4", "X2-D5", "X2-D6", "X2-D7", "X2-D8" },
        X1 = { "X1-D1", "X1-D2", "X1-D3", "X1-D4", "X1-D5", "X1-D6", "X1-D7", "X1-D8" },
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
