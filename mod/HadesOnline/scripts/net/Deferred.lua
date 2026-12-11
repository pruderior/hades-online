--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Mod init.lua runs when the game opens Content\Scripts\Main.lua, i.e. before
-- Main.lua and the scripts it imports have run, and (as seen in game) before some
-- engine trigger functions such as OnMenuOpened exist. A Lua error at the top
-- level of a ModRequire'd file shows the game's bug reporter.
--
-- Deferred runs work as soon as the globals it needs are defined: it watches new
-- global definitions with a temporary __newindex on _G (chained to any existing
-- metatable) and removes the watcher when nothing is pending. If everything is
-- already defined, the work runs immediately.
--

local Deferred = {}
Deferred.waits = {}       -- { names = {...}, fn = function, label = string }
Deferred.installed = false
Deferred.previousMt = nil

local function log(fmt, ...)
	OnlineLog(string.format("[deferred] " .. fmt, ...))
end

local function allDefined(names)
	for _, n in ipairs(names) do
		if type(rawget(_G, n)) ~= "function" then
			return false
		end
	end
	return true
end

local function uninstall()
	if not Deferred.installed then return end
	setmetatable(_G, Deferred.previousMt)
	Deferred.installed = false
end

local function runReady()
	local i = 1
	while i <= #Deferred.waits do
		local w = Deferred.waits[i]
		if allDefined(w.names) then
			table.remove(Deferred.waits, i)
			local ok, err = pcall(w.fn)
			log("%s: ran (%s)%s", w.label, table.concat(w.names, ", "), ok and "" or (" ERROR: " .. tostring(err)))
		else
			i = i + 1
		end
	end
	if #Deferred.waits == 0 then
		uninstall()
	end
end

local function install()
	if Deferred.installed then return true end
	local previous = getmetatable(_G)
	local mt = {}
	if previous then
		for k, v in pairs(previous) do mt[k] = v end
	end
	local prevNewIndex = previous and previous.__newindex
	mt.__newindex = function(t, k, v)
		if type(prevNewIndex) == "function" then
			prevNewIndex(t, k, v)
		elseif type(prevNewIndex) == "table" then
			prevNewIndex[k] = v
		else
			rawset(t, k, v)
		end
		if type(v) == "function" and Deferred.installed then
			for _, w in ipairs(Deferred.waits) do
				for _, n in ipairs(w.names) do
					if n == k then
						runReady()
						return
					end
				end
			end
		end
	end
	local ok, err = pcall(setmetatable, _G, mt)
	if not ok then
		log("cannot watch globals (%s)", tostring(err))
		return false
	end
	Deferred.previousMt = previous
	Deferred.installed = true
	return true
end

-- Runs fn once every name in `names` is a global function (now, or later).
function Deferred.WhenDefined(label, names, fn)
	if allDefined(names) then
		local ok, err = pcall(fn)
		if not ok then log("%s: ERROR %s", label, tostring(err)) end
		return
	end
	local missing = {}
	for _, n in ipairs(names) do
		if type(rawget(_G, n)) ~= "function" then table.insert(missing, n) end
	end
	log("%s: waiting for %s", label, table.concat(missing, ", "))
	table.insert(Deferred.waits, { names = names, fn = fn, label = label })
	install()
end

return Deferred
