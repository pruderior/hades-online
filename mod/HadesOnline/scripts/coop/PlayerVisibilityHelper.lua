--
-- Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
-- Licensed under the MIT license. See LICENSE file in the project root for details.
--

---@type CoopModConfig
local Config = ModRequire "config.lua"

---@class PlayerVisibilityHelper
local PlayerVisibilityHelper = {}

-- HadesOnline 0.6.9: the outline follows the player's "Player outlines" setting (net/Settings.lua,
-- HadesOnlineOutlineWidth: 0 = none, else the width); refresh = the setting changed (the old outline goes first).
---@param playerId number
---@param unit number
---@param refresh boolean?
function PlayerVisibilityHelper.SetOutline(playerId, unit, refresh)
    local width = type(HadesOnlineOutlineWidth) == "function" and HadesOnlineOutlineWidth() or nil
    if refresh then
        RemoveOutline({ Id = unit })
    end
    if width ~= 0 and Config["Player" .. playerId .. "HasOutline"] then
        AddOutline(
            MergeTables(Config["Player" .. playerId .. "Outline"], { Id = unit, Thickness = width })
        )
    end
end

---@param playerId number
---@param unit number
function PlayerVisibilityHelper.AddPlayerMarkers(playerId, unit)
    PlayerVisibilityHelper.SetOutline(playerId, unit)
    if Config.TextAbovePlayersEnabled then
        CreateTextBox(
            MergeTables(Config.TextAbovePlayersParams,
            {
                Id = unit,
                Text = "P" .. playerId,
            })
        )
    end
end

return PlayerVisibilityHelper
