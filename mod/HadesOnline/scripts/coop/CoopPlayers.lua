--
-- Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
-- Licensed under the MIT license. See LICENSE file in the project root for details.
--

---@type GameModifed
local GameModifed = ModRequire "GameModifed.lua"
---@type HeroContext
local HeroContext = ModRequire "HeroContext.lua"
---@type CoopControl
local CoopControl = ModRequire "CoopControl.lua"
---@type HeroEx
local HeroEx = ModRequire "HeroEx.lua"
---@type RunEx
local RunEx = ModRequire "RunEx.lua"
---@type PlayerVisibilityHelper
local PlayerVisibilityHelper = ModRequire "PlayerVisibilityHelper.lua"

---@class CoopPlayers
local CoopPlayers = {}

-- HadesOnline: a puppet's hero data follows the remote player's loadout
-- (weapon, aspect, keepsake, assist); scripts/net/SyncHero.lua provides
-- HadesOnlineCreatePuppetHero. Without it this is upstream's behaviour.
local function CreateFreshHeroFor(playerId, args)
    if HadesOnlineCreatePuppetHero then
        return HadesOnlineCreatePuppetHero(playerId, args)
    end
    return HeroEx.CreateFreshHero(args)
end

---@private
---@type table<number, table>
CoopPlayers.PlayerUnitIdToHero = {}
---@private
---@type table[]
CoopPlayers.CoopHeroes = {}

function CoopPlayers.IsPlayerHero(t)
    for i = 1, #CoopPlayers.CoopHeroes do
        if CoopPlayers.CoopHeroes[i] == t then
            return true
        end
    end
    return false
end

function CoopPlayers.GetMainHero()
    return CoopPlayers.CoopHeroes[1]
end

---@return number
function CoopPlayers.GetPlayersCount()
    return CoopGetPlayersCount()
end

---@param unitId integer
---@return boolean
function CoopPlayers.IsPlayerUnit(unitId)
    return CoopPlayers.PlayerUnitIdToHero[unitId] and true
end

function CoopPlayers.SetMainHero(hero)
    DebugPrint{Text = "Set main hero: " .. tostring(hero) }
    CoopPlayers.CoopHeroes[1] = hero
    if hero.ObjectId then
        CoopPlayers.PlayerUnitIdToHero[hero.ObjectId] = hero
    end
end

function CoopPlayers.GetHero(playerId)
    return CoopPlayers.CoopHeroes[playerId]
end

function CoopPlayers.PlayersIterator()
    return ipairs(CoopPlayers.CoopHeroes)
end

function CoopPlayers.AdditionalHeroesIterator()
    local interator, t, prevKey = ipairs(CoopPlayers.CoopHeroes)
    prevKey = 1
    return interator, t, prevKey
end

---@param hero table
function CoopPlayers.GetPlayerByHero(hero)
    for playerId = 1, #CoopPlayers.CoopHeroes do
        if CoopPlayers.CoopHeroes[playerId] == hero then
            return playerId
        end
    end
end

function CoopPlayers.GetHeroByUnit(unitId)
    return CoopPlayers.PlayerUnitIdToHero[unitId]
end

-- HadesOnline (DESIGN.md 6.1 decision 11, rule 1): in an online session every
-- hero except this PC's own (CoopHeroes[1]) is a display-only puppet of the
-- remote player. A puppet never triggers a local interaction: no Use, no
-- auto-use (doors), no weapon rack, NPC, pickup, loot, room switch, no use
-- prompt. Every OnUsed / OnActiveUseTarget(Lost) path of the coop fork asks this
-- one function (hooks/UseHooks.lua), and OnControlPressed asks it for the
-- non-combat controls (hooks/ControlHooks.lua). SyncHero.lua switches the
-- online rule on; without it (upstream same-screen coop) every hero may act.
CoopPlayers.OnlinePuppets = false
CoopPlayers.PuppetGuardDisabled = false -- dev only (diag.flag "noguard"): reproduce 0.3.0
CoopPlayers.BlockedLog = {}             -- "unit|what" -> last log time (ms)
CoopPlayers.BlockedCount = 0

---@param unitId integer? the unit that uses / touches something (triggerArgs.UserId)
---@param what string? what is used (for the log)
---@return boolean allowed
function CoopPlayers.InteractionAllowed(unitId, what)
    if not CoopPlayers.OnlinePuppets or unitId == nil then
        return true
    end
    local main = CoopPlayers.CoopHeroes[1]
    if main and main.ObjectId == unitId then
        return true
    end
    if CoopPlayers.PuppetGuardDisabled then
        if OnlineLog then
            OnlineLog(string.format("[use] NOT blocked (dev noguard): %s by unit %s (main hero unit %s)", tostring(what),
                tostring(unitId), tostring(main and main.ObjectId)))
        end
        return true
    end
    -- Not this PC's own hero (a puppet, or a player unit we do not know): ignore.
    CoopPlayers.BlockedCount = CoopPlayers.BlockedCount + 1
    local key = tostring(unitId) .. "|" .. tostring(what)
    local now = OnlineTimeMs and OnlineTimeMs() or 0
    local last = CoopPlayers.BlockedLog[key]
    if not last or now - last > 5000 then
        CoopPlayers.BlockedLog[key] = now
        if OnlineLog then
            local hero = CoopPlayers.PlayerUnitIdToHero[unitId]
            OnlineLog(string.format("[use] ignored: %s by unit %s (%s), not this PC's hero %s (blocked %d so far)",
                tostring(what), tostring(unitId), hero and "online puppet" or "unknown unit",
                tostring(main and main.ObjectId), CoopPlayers.BlockedCount))
        end
    end
    return false
end

-- A short description of a use target for the log.
function CoopPlayers.DescribeUse(triggerArgs, kind)
    local t = triggerArgs and triggerArgs.AttachedTable
    local name = t and (t.OnUsedFunctionName or t.Name) or (triggerArgs and triggerArgs.triggeredById)
    return string.format("%s %s%s", tostring(kind), tostring(name),
        (triggerArgs and triggerArgs.AutoActivate) and " (auto-use)" or "")
end

---@return table<number>
function CoopPlayers.GetUnits()
    local out = {}
    for unit in pairs(CoopPlayers.PlayerUnitIdToHero) do
        table.insert(out, unit)
    end
    return out
end

function CoopPlayers.InitCoopPlayer()
    local playerId = 2

    if not CoopHasPlayer(playerId) then
        playerId = CoopCreatePlayer()
        CoopControl.InitControlSchemas()
    end

    return playerId
end

---@return boolean
function CoopPlayers.HasAlivePlayers()
    for _, hero in CoopPlayers.PlayersIterator() do
        if hero and not hero.IsDead then
            return true
        end
    end

    return false
end

function CoopPlayers.OnAllPlayersDead()
    -- The main player can changed when Player 1 is dead
    -- We should reset the player after death
    HeroContext.SetDefaultHero(CoopPlayers.GetMainHero())

    -- Heal all players in the Hades home
    for _, hero in CoopPlayers.PlayersIterator() do
        hero.Health = hero.MaxHealth or 50
    end

    -- Sometimes we change control schemas during the run
    -- We need reset it whe the run is finished
    CoopControl.ResetAllPlayers("UserDefined")
end

---@return table[]
function CoopPlayers.GetAliveHeroes()
    local out = {}
    for _, hero in CoopPlayers.PlayersIterator() do
        if hero and not hero.IsDead then
            table.insert(out, hero)
        end
    end

    return out
end

---@return table?
function CoopPlayers.GetFirstAliveHero()
    for _, hero in CoopPlayers.PlayersIterator() do
        if hero and not hero.IsDead then
            return hero
        end
    end
end

function CoopPlayers.RestoreSavedHero(playerId)
    local hero = CurrentRun["Hero" .. playerId]
    DebugPrint { Text = "Restore player hero" .. tostring(playerId) .. " " .. tostring(hero) }
    if hero then
        CoopPlayers.CoopHeroes[playerId] = hero
        if not hero.IsDead then
            CoopPlayers.InitCoopUnit(playerId)
        end
    end
end

function CoopPlayers.InitCoopUnit(playerId)
    local unit = CoopCreatePlayerUnit(playerId)

    if not unit then
        return false
    end

    local hero = CoopPlayers.CoopHeroes[playerId]
    if not hero then
        hero = CreateFreshHeroFor(playerId, { -- HadesOnline: was HeroEx.CreateFreshHero{
            keepsake = GameState.LastAwardTrait;
            assist = GameState.LastAssistTrait;
            weaponName = WeaponSets.HeroMeleeWeapons[1];
            weaponVariant = 1;
        })
    end

    DebugPrint { Text = "Create hero for player " .. tostring(playerId) }

    CoopPlayers.PlayerUnitIdToHero[unit] = hero
    CoopPlayers.CoopHeroes[playerId] = hero
    CurrentRun["Hero" .. playerId] = hero

    PlayerVisibilityHelper.AddPlayerMarkers(playerId, unit)

    if HadesOnlinePuppetScope and playerId ~= 1 then
        -- HadesOnline: the setup of the puppet must not change the local hero or
        -- this PC's GameState (DESIGN.md 6.1 decision 11 rule 2; checked and logged).
        HadesOnlinePuppetScope("puppet unit setup", function()
            HeroContext.RunWithHeroContext(hero, GameModifed.SetupAdditional, CurrentRun, nil, hero, unit)
        end)
    else
        HeroContext.RunWithHeroContext(hero, GameModifed.SetupAdditional, CurrentRun, nil, hero, unit)
    end

    SetUntargetable { Id = hero.ObjectId }
    -- Disables bow arrow bounces
    SetUnitProperty { DestinationId = unit, Property = "FriendlyToPlayer", Value = true }

    return hero
end

---@param playerId number
function CoopPlayers.RecreateFreshHeroWithCurrentMeta(playerId)
    local hero = CoopPlayers.CoopHeroes[playerId]
    local currentUnit = hero.ObjectId
    local keepsake, assist = HeroEx.GetGiftAndAssist(hero)
    local weaponName, weaponIndex = HeroEx.GetHeroWeaponFull(hero)

    weaponName = weaponName or WeaponSets.HeroMeleeWeapons[1]
    weaponIndex = weaponIndex or 1

    hero = CreateFreshHeroFor(playerId, { -- HadesOnline: was HeroEx.CreateFreshHero{
        keepsake = keepsake;
        assist = assist;
        weaponName = weaponName;
        weaponVariant = weaponIndex;
    })

    if currentUnit then
        CoopPlayers.PlayerUnitIdToHero[currentUnit] = hero
    end
    CoopPlayers.CoopHeroes[playerId] = hero
    CurrentRun["Hero" .. playerId] = hero
end

function CoopPlayers.RecreateAllAdditionalPlayers()
    for playerIndex = 2, CoopPlayers.GetPlayersCount() do
        CoopPlayers.RecreateFreshHeroWithCurrentMeta(playerIndex)
    end
end

function CoopPlayers.UpdateMainHero()
    local hero = CoopPlayers.GetMainHero()
    CoopPlayers.PlayerUnitIdToHero[hero.ObjectId] = hero
    SetUntargetable { Id = hero.ObjectId }
end

function CoopPlayers.CoopInit()
    CoopPlayers.InitCoopPlayer()

    if RunEx.WasTheFirstRunStarted() then
        return
    end

    -- HadesOnline (0.3.1): a save written while the main hero was dead (always the
    -- case in the House after a run) holds the first alive hero - the second
    -- player's - in CurrentRun.Hero and the real one in CoopWorkaroundMainHero
    -- (hooks/SaveHooks.lua); DoPatches puts it back only after this runs. Taking
    -- CurrentRun.Hero here made the OTHER player's old hero this PC's main hero
    -- until the next House transition (0.3.0 two-PC test: first loadout
    -- SwordWeapon|4 = the saved puppet's, then BowWeapon|3 = the real one).
    local savedMain = rawget(CurrentRun, "CoopWorkaroundMainHero")
    CoopPlayers.CoopHeroes[1] = savedMain or CurrentRun.Hero
    if OnlineLog then
        OnlineLog(string.format("[coop] CoopInit: main hero %s (%s)", tostring(CoopPlayers.CoopHeroes[1]),
            savedMain and "CurrentRun.CoopWorkaroundMainHero of a save made while the main hero was dead"
            or "CurrentRun.Hero"))
    end

    if RunEx.IsRunEnded() then
        -- Create fresh hero for all players
        for playerId = 2, CoopPlayers.GetPlayersCount() do
            CoopPlayers.CoopHeroes[playerId] = CreateFreshHeroFor(playerId, { -- HadesOnline: was HeroEx.CreateFreshHero {
                keepsake = GameState.LastAwardTrait,
                assist = GameState.LastAssistTrait,
                weaponName = WeaponSets.HeroMeleeWeapons[1],
                weaponVariant = 1,
            })
        end
    else
        -- Load saved heroes
        for playerId = 2, CoopPlayers.GetPlayersCount() do
            CoopPlayers.CoopHeroes[playerId] = CurrentRun["Hero" .. playerId]
        end
    end
end

return CoopPlayers
