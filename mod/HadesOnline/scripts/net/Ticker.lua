--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Per-frame tick for the session and sync modules. Two sources:
--   * the game's global Lua update(time, screenTime) (Content\Scripts\Main.lua),
--     wrapped as soon as Main.lua defines it - observed NOT to run while the
--     main menu is shown;
--   * HadesOnlineNativeTick(), called by HadesOnline.dll from its input hook.
-- Every tick function is pcall-protected so an error never breaks the caller.
--

local Ticker = {}
Ticker.fns = {}
Ticker.order = {}
Ticker.count = 0
Ticker.lastLogMs = 0

local LOG_INTERVAL_MS = 10000

function Ticker.Add(name, fn)
	if not Ticker.fns[name] then
		table.insert(Ticker.order, name)
	end
	Ticker.fns[name] = fn
end

function Ticker.Remove(name)
	Ticker.fns[name] = nil
end

local MIN_INTERVAL_MS = 10
Ticker.lastRunMs = 0
Ticker.sources = {}

function Ticker.Run(source)
	local now = OnlineTimeMs()
	source = source or "update"
	Ticker.sources[source] = (Ticker.sources[source] or 0) + 1
	-- Two sources may tick in the same frame (update() wrapper, native tick).
	if now - Ticker.lastRunMs < MIN_INTERVAL_MS then
		return
	end
	Ticker.lastRunMs = now
	Ticker.count = Ticker.count + 1
	for _, name in ipairs(Ticker.order) do
		local fn = Ticker.fns[name]
		if fn then
			local ok, err = pcall(fn)
			if not ok then
				OnlineLog("[tick] " .. name .. " error: " .. tostring(err))
			end
		end
	end
	local t = OnlineTimeMs()
	if t - Ticker.lastLogMs >= LOG_INTERVAL_MS then
		Ticker.lastLogMs = t
		OnlineLog(string.format("[tick] alive: %d ticks so far (calls from update(): %d, native: %d)", Ticker.count,
			Ticker.sources.update or 0, Ticker.sources.native or 0))
	end
end

-- Called by HadesOnline.dll from its input hook (at most every 30 ms) while the
-- native tick is enabled. Global function on purpose: functions are not written
-- into the save file.
function HadesOnlineNativeTick()
	Ticker.Run("native")
end

-- The native tick must only run at the main menu (update() is not called there).
-- In a run the engine executes Lua on its map-loading thread too, and a native
-- tick on the main thread at the same time corrupts the Lua state (M1 in-run
-- finding, crash in luaH_set while a save loaded). HadesOnline.dll switches it
-- off for every new Lua state; Menu.lua switches it on when the main menu opens;
-- the first update() call switches it off again.
Ticker.nativeOn = false

function Ticker.EnableNative(where)
	if Ticker.nativeOn or type(OnlineNativeTick) ~= "function" then return end
	Ticker.nativeOn = true
	OnlineNativeTick(true)
	OnlineLog("[tick] native tick enabled (" .. tostring(where) .. ")")
end

function Ticker.DisableNative(where)
	if not Ticker.nativeOn or type(OnlineNativeTick) ~= "function" then return end
	Ticker.nativeOn = false
	OnlineNativeTick(false)
	OnlineLog("[tick] native tick disabled (" .. tostring(where) .. ")")
end

-- Idempotent. Returns true if update() is (now) wrapped.
function Ticker.Install(where)
	if type(update) ~= "function" then
		return false
	end
	if update == Ticker.wrapped then
		return true
	end
	local original = update
	Ticker.wrapped = function(...)
		original(...)
		if Ticker.nativeOn then Ticker.DisableNative("update() runs") end
		Ticker.Run("update")
	end
	update = Ticker.wrapped
	OnlineLog("[tick] installed on update() (" .. tostring(where) .. ")")
	return true
end

return Ticker
