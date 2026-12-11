--
-- Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
-- Licensed under the MIT license. See LICENSE file in the project root for details.
--

-- HadesOnline: this file is NOT executed. The mod's own init.lua (mod root)
-- registers the "Online" gamemode (scripts/net/Menu.lua) and loads
-- GamemodeInit.lua when Gamemode == "Online". Kept unchanged for diffing.

-- Load menu and add gamemode button
ModRequire "CoopMenu.lua"

-- Get current gamemode
local _, data = GetTempRuntimeData("Gamemode")
if data ~= "Coop" then
    return
end

-- Disable the gamemode for the next run
SetTempRuntimeData("Gamemode", nil)
-- Load gamemode hooks
ModRequire "GamemodeInit.lua"
