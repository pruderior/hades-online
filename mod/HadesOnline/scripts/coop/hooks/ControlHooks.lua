--
-- Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
-- Licensed under the MIT license. See LICENSE file in the project root for details.
--

---@type CoopPlayers
local CoopPlayers = ModRequire "../CoopPlayers.lua"
---@type HeroContext
local HeroContext = ModRequire "../HeroContext.lua"
---@type HookUtils
local HookUtils = ModRequire "../HookUtils.lua"
---@type GameModifed
local GameModifed = ModRequire "../GameModifed.lua"

-- HadesOnline (DESIGN.md 6.1 decision 11, rule 1): controls a puppet may press
-- on this PC. Everything else (Gift, Codex, AdvancedTooltip, ...) is a local
-- interaction or opens a screen on this PC and goes through the interaction gate.
local PUPPET_CONTROLS = { Rush = true, Attack1 = true, Attack2 = true, Attack3 = true, AutoLock = true, Shout = true,
    Reload = true }
local function CombatOnly(names)
    for name in tostring(names):gmatch("%S+") do
        if not PUPPET_CONTROLS[name] then
            return false
        end
    end
    return true
end

local _OnControlPressed = OnControlPressed
OnControlPressed = function(args)
    if args[1] == "AdvancedTooltip" then
        -- override control here
        args[2] = GameModifed.AdvancedTooltipModifedHandler
    end
    local combat = CombatOnly(args[1])
    _OnControlPressed {
        args[1],
        function(triggerArgs)
            local hero = CoopPlayers.GetHero(triggerArgs.mPlayerIndex)
            if hero then
                if not combat and hero ~= CoopPlayers.GetMainHero()
                    and not CoopPlayers.InteractionAllowed(hero.ObjectId or -1, "control " .. tostring(args[1])) then
                    return
                end
                HeroContext.RunWithHeroContext(hero, args[2], triggerArgs)
            end
        end
    }
end

-- HadesOnline: every existing engine player (up to 4; puppets may leave gaps).
local function ForEachEnginePlayer(fn)
    for playerId = 1, CoopPlayers.MAX_PLAYERS do
        if playerId == 1 or CoopPlayers.HasEnginePlayer(playerId) then
            fn(playerId)
        end
    end
end

HookUtils.wrap("AddInputBlock", function(baseFun, argumenst)
    if argumenst.PlayerIndex then
        baseFun(argumenst)
    else
        ForEachEnginePlayer(function(playerId)
            argumenst.PlayerIndex = playerId
            baseFun(argumenst)
        end)
    end
end)

HookUtils.wrap("RemoveInputBlock", function(baseFun, argumenst)
    if argumenst.PlayerIndex then
        baseFun(argumenst)
    else
        ForEachEnginePlayer(function(playerId)
            argumenst.PlayerIndex = playerId
            baseFun(argumenst)
        end)
    end
end)

HookUtils.wrap("NotifyOnControlPressed", function(baseFun, argumenst)
    if argumenst.PlayerIndex then
        baseFun(argumenst)
    elseif argumenst.Notify == "FishingInput" then
        local playerId = CoopPlayers.GetPlayerByHero(CurrentRun.Hero) or 1
        argumenst.PlayerIndex = playerId
        baseFun(argumenst)
    else
        baseFun(argumenst)
    end
end)
