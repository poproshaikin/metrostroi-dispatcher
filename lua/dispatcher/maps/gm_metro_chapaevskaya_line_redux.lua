-- Chapaevskaya line (workshop 2944509317): markup exported with !экспорт.
-- 8 stations 101..108. Platform 1 (path I): 101 -> 108, platform 2 (path II): 108 -> 101.
-- Data saved on a server in data/dispatcher/ takes priority over this file.
-- Not marked yet: depot tracks (!канава), stop marks (!знак).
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

    depotTracks = {},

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
