--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Shared hub for the net scripts: config, the one session instance, message
-- handlers and the ticker. ModRequire caches modules by path, so every script
-- that requires this file gets the same table.
--
-- Never store tables in Lua globals: the game saves every non-function global
-- (Main.lua Save()), and a table holding functions would break the save.
--

local Session = ModRequire "Session.lua"
local Ticker = ModRequire "Ticker.lua"
local Deferred = ModRequire "Deferred.lua"

local Online = {}
Online.Deferred = Deferred

-- config.lua is user-edited: load it with OnlineLoadModFile (engine loader,
-- returns errors) and run it under pcall. Never ModRequire a file that may be
-- missing or broken, and never call ModRequire through pcall: its errors are
-- raised by the loader's own Lua copy and terminate the game.
local function LoadConfig()
	local chunk, err = OnlineLoadModFile("config.lua")
	if not chunk then
		return nil, err
	end
	local ok, result = pcall(chunk)
	if not ok then
		return nil, result
	end
	if type(result) ~= "table" then
		return nil, "config.lua must return a table"
	end
	return result
end
local config, configErr = LoadConfig()
if not config then
	OnlineLog("[online] config.lua missing or invalid (" .. tostring(configErr) .. "); using defaults")
	config = {}
end
config.Host = config.Host or { Port = 27016, BindAddress = "" }
config.Join = config.Join or { Address = "127.0.0.1", Port = 27016 }
config.Input = config.Input or {}
config.Sync = config.Sync or {}
Online.Config = config

Online.Ticker = Ticker
Online.Handlers = {} -- msgType -> function(data, session)

local function dispatch(session, msgType, data)
	local h = Online.Handlers[msgType]
	if h then
		h(data, session)
	end
end

Online.Session = Session.new {
	slot = 1,
	onMessage = dispatch,
	onStateChanged = function(session, old, new)
		if Online.OnSessionState then
			Online.OnSessionState(session, old, new)
		end
	end,
}
Online.Session:Restore()

-- Network player ids: host = 1, guest = 2.
function Online.LocalPlayerId()
	return Online.Session.localPlayerId or 1
end

function Online.RemotePlayerId()
	return 3 - Online.LocalPlayerId()
end

function Online.DevMode()
	local demo = OnlineFlag("demo")
	local echo = OnlineFlag("echo")
	if demo then return "demo" end
	if echo then return "echo" end
	return nil
end

Ticker.Add("session", function()
	Online.Session:Tick()
end)

-- Difficulty audit: the mod never changes the God Mode option ("EasyMode"). The
-- engine writes the save header's God Mode flag (shown on the profile card) from
-- this option, which it loads from <Saved Games>\Hades\ProfileN.sjson, not from
-- the save (docs/M1-results.md, "God Mode label"). Logged per Lua state and map.
local function EasyModeText()
	if type(GetConfigOptionValue) ~= "function" then return "n/a" end
	local ok, v = pcall(GetConfigOptionValue, { Name = "EasyMode" })
	return ok and tostring(v) or ("error " .. tostring(v))
end
Online.EasyModeText = EasyModeText
OnlineLog("[online] config option EasyMode (God Mode) = " .. EasyModeText() .. " at Lua state start")
Deferred.WhenDefined("difficulty audit", { "OnAnyLoad" }, function()
	OnAnyLoad {
		function(triggerArgs)
			OnlineLog(string.format("[online] map %s loaded; config option EasyMode (God Mode) = %s",
				tostring(triggerArgs and triggerArgs.name), EasyModeText()))
		end
	}
end)
Deferred.WhenDefined("difficulty audit (save)", { "Save" }, function()
	local base = Save
	Save = function(...)
		OnlineLog("[online] Save(): config option EasyMode (God Mode) = " .. EasyModeText()
			.. " (written to the save header)")
		return base(...)
	end
end)

-- Wrap update() the moment Main.lua defines it.
Deferred.WhenDefined("ticker", { "update" }, function()
	Ticker.Install("update() defined")
end)

return Online
