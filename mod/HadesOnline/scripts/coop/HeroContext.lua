--
-- Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
-- Licensed under the MIT license. See LICENSE file in the project root for details.
--

---@class HeroContext
local HeroContext = {}

local CorontinueToHero = setmetatable({}, { __mode ="k" })

local defaultHero

local RunMT = {
    __index = function(self, key)
        if key == "Hero" then
            return HeroContext.GetCurrentHeroContext()
        end

        return rawget(self, key)
    end;
}

local coroutine_create = coroutine.create
coroutine.create = function(...)
    local hero = HeroContext.GetCurrentHeroContext()

    local co = coroutine_create(...)
    CorontinueToHero[co] = hero

    return co
end

function HeroContext.InitRunHook()
    if not CurrentRun.Hero then
        error("Current run has no hero")
    end

    defaultHero = CurrentRun.Hero
    CurrentRun.Hero = nil
    setmetatable(CurrentRun, RunMT)
end

function HeroContext.GetCurrentHeroContext()
    local thread, isMain = coroutine.running()
    if not isMain then
        return CorontinueToHero[thread] or defaultHero
    end

    return defaultHero
end

function HeroContext.IsHeroContextExplicit()
    local thread, isMain = coroutine.running()
    if not isMain then
        return CorontinueToHero[thread] and true
    end
    return false
end

function HeroContext.SetDefaultHero(hero)
    defaultHero = hero
end

function HeroContext.GetDefaultHero()
    return defaultHero
end

---@param hero table Hero info
---@param fun function
---@param ... unknown params
function HeroContext.RunWithHeroContext(hero, fun, ...)
    local args = {...}
    local co = coroutine_create(function()
        -- HadesOnline (M2): an error in fun is logged instead of vanishing with the coroutine.
        local ok, err = pcall(fun, table.unpack(args))
        if not ok and OnlineLog then
            OnlineLog("[coop] RunWithHeroContext: error with hero " .. tostring(hero) .. ": " .. tostring(err))
        end
    end)
    CorontinueToHero[co] = hero
    --coroutine.resume(co, ...)
    resume(co, _threads)
end

---@param hero table Hero info
---@param fun function
---@param ... unknown params
---@return unknown
function HeroContext.RunWithHeroContextReturn(hero, fun, ...)
    local out = {}
    HeroContext.RunWithHeroContext(hero, function(...)
        out = { fun(...) }
    end, ...)

    return table.unpack(out)
end

-- HadesOnline (DESIGN.md 6.1 decision 11 rule 2): runs fun synchronously with
-- CurrentRun.Hero == hero, also before InitRunHook installed the context
-- metatable (e.g. CoopInit creates the second hero while a save loads). There
-- RunWithHeroContext would leave CurrentRun.Hero = the local hero, and
-- EquipWeaponUpgrade / AddTraitToHero would give the second hero's aspect trait
-- to the LOCAL hero (seen in 0.3.0). Errors propagate after the swap is undone.
function HeroContext.RunAsHero(hero, fun, ...)
    if CurrentRun == nil or getmetatable(CurrentRun) == RunMT then
        local results
        local args = { ... }
        HeroContext.RunWithHeroContext(hero, function()
            results = { pcall(fun, table.unpack(args)) }
        end)
        if results == nil then
            error("RunAsHero: the function yielded (must be synchronous)")
        end
        if not results[1] then
            error(results[2], 0)
        end
        return table.unpack(results, 2)
    end
    local saved = rawget(CurrentRun, "Hero")
    rawset(CurrentRun, "Hero", hero)
    local results = { pcall(fun, ...) }
    rawset(CurrentRun, "Hero", saved)
    if not results[1] then
        error(results[2], 0)
    end
    return table.unpack(results, 2)
end

local awaitableThreadId = 0

---@param hero table Hero info
---@param fun function
---@param ... unknown params
function HeroContext.RunWithHeroContextAwait(hero, fun, ...)
    awaitableThreadId = awaitableThreadId + 1
    local notifyName = "RunWithHeroContextAwait" .. awaitableThreadId

    local args = { ... }
    local co = coroutine_create(function()
        -- HadesOnline (M2): an error in fun must not leave the caller waiting forever
        -- (StartEncounterEffects for a puppet hero hung the host's room start).
        local ok, err = pcall(fun, table.unpack(args))
        if not ok and OnlineLog then
            OnlineLog("[coop] RunWithHeroContextAwait: error with hero " .. tostring(hero) .. ": " .. tostring(err))
        end
        notifyExistingWaiters(notifyName)
    end)
    CorontinueToHero[co] = hero

    if resume(co, _threads) ~= "done" then
        -- HadesOnline (M2 diagnostics): which call waits, and whether it ever ends.
        if OnlineLog then
            local tb = debug and debug.traceback and debug.traceback("", 2) or ""
            OnlineLog("[coop] " .. notifyName .. " waits (hero " .. tostring(hero) .. "):" .. tb:gsub("\n%s*", " | "))
        end
        waitUntil(notifyName)
        if OnlineLog then OnlineLog("[coop] " .. notifyName .. " done") end
    end
end

return HeroContext
