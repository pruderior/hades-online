--
-- Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
-- Licensed under the MIT license. See LICENSE file in the project root for details.
--

---@type CoopPlayers
local CoopPlayers = ModRequire "CoopPlayers.lua"
---@type HeroContext
local HeroContext = ModRequire "HeroContext.lua"

---@class HeroContextWrapper
local HeroContextWrapper = {}

function HeroContextWrapper.WrapTriggerHero(name, argField)
    local original = _G[name]
    _G[name] = function(args)
        local names, fun
        if type(args[1]) == "function" then
            fun = args[1]
        else
            names = args[1]
            fun = args[2]
        end

        local hook = function(triggerArgs)
            local hero = triggerArgs[argField]

            -- HadesOnline (M2 stage 2): on a guest, a unit made by a mirrored enemy
            -- weapon (e.g. MineToss -> BloodMine) is removed at once (the host's copy is
            -- mirrored); a weapon the engine still fires for it arrives without an owner
            -- table, and the shipped handlers index OwnerTable -> "Script Crash" stopped
            -- the guest's whole Lua update (seen in A_Combat24). Online, skip those.
            if hero == nil and argField == "OwnerTable" and CoopPlayers.OnlinePuppets then
                if OnlineLog then
                    OnlineLog(string.format("[coop] %s for unit %s without a Lua table: handler skipped", name,
                        tostring(triggerArgs.OwnerId or triggerArgs.triggeredById)))
                end
                return
            end

            if CoopPlayers.IsPlayerHero(hero) then
                HeroContext.RunWithHeroContext(hero, fun, triggerArgs)
            else
                fun(triggerArgs)
            end
        end

        if names then
            original { names, hook }
        else
            original { hook }
        end
    end
end

return HeroContextWrapper
