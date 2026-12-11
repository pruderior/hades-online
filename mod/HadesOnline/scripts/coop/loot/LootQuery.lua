--
-- Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
-- Licensed under the MIT license. See LICENSE file in the project root for details.
--

---@type CoopPlayers
local CoopPlayers = ModRequire "../CoopPlayers.lua"

---@class LootQuery
local LootQuery = {}

---@param heroesCount number
function LootQuery.Reset(heroesCount)
end

---@return number | nil
function LootQuery.UseNextHeroForLoot()
    -- HadesOnline: indices 1..MAX_PLAYERS, missing heroes skipped (decision 12)
    local playersCount = CoopPlayers.MAX_PLAYERS
    local count = 0
    for _ in CoopPlayers.PlayersIterator() do count = count + 1 end
    if count <= 1 then
        return
    end

    local startPos = CurrentRun.CoopLootCounter or RandomInt(1, playersCount)
    local playerIndex = startPos + 1
    while true do
        if playerIndex > playersCount then
            playerIndex = 1
        end

        if playerIndex == startPos then
            return
        end

        local hero = CoopPlayers.GetHero(playerIndex)
        if hero and not hero.IsDead then
            CurrentRun.CoopLootCounter = playerIndex
            return playerIndex
        end

        playerIndex = playerIndex + 1
    end
end

return LootQuery
