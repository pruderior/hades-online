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
config.Session = config.Session or {}
Online.Config = config

-- Decision 10: silence alone never ends a session; 0 = no limit (default).
local peerTimeoutMs = tonumber(config.Session.PeerTimeoutMs) or 0
if peerTimeoutMs < 0 then peerTimeoutMs = 0 end

Online.Ticker = Ticker
Online.Handlers = {} -- msgType -> function(data, session)

local function dispatch(session, msgType, data)
	local h = Online.Handlers[msgType]
	if h then
		h(data, session)
	end
end

-- The peer's loadout (weapon, aspect, keepsake, assist), as last received.
-- Received in EVERY Lua state, the main menu's included (DESIGN.md 6.1 decision
-- 8: the peer may enter a map while this PC is still on the save-slot screen,
-- and loadouts are only re-sent on change), and kept in the native stash so the
-- Lua state of the run finds it. Cleared when the session ends (Idle / Lost /
-- Error), so a later peer never gets an earlier peer's loadout.
local REMOTE_LOADOUT_STASH = "HadesOnline.RemoteLoadout"
Online.REMOTE_LOADOUT_STASH = REMOTE_LOADOUT_STASH
local remoteLoadout = OnlineUnstash(REMOTE_LOADOUT_STASH)

function Online.RemoteLoadout()
	return remoteLoadout
end

function Online.LoadoutKey(lo)
	if type(lo) ~= "table" then return "none" end
	return table.concat({ tostring(lo.weapon), tostring(lo.aspect), tostring(lo.keepsake), tostring(lo.assist) }, "|")
end

local function ClearRemoteLoadout(why)
	if remoteLoadout == nil and OnlineUnstash(REMOTE_LOADOUT_STASH) == nil then return end
	remoteLoadout = nil
	OnlineStash(REMOTE_LOADOUT_STASH, nil)
	OnlineLog("[online] remote loadout cleared (" .. tostring(why) .. ")")
end

Online.Handlers.Loadout = function(d, session)
	if d.p ~= Online.RemotePlayerId() then return end
	remoteLoadout = { weapon = d.weapon, aspect = d.aspect, keepsake = d.keepsake, assist = d.assist }
	OnlineStash(REMOTE_LOADOUT_STASH, remoteLoadout)
	OnlineLog("[online] received remote loadout " .. Online.LoadoutKey(remoteLoadout) .. " (stashed)")
end

-- The host's save (decision 9), in every Lua state.
local SaveShare = ModRequire "SaveShare.lua"
Online.SaveShare = SaveShare
SaveShare.Init(Online)

-- DESIGN.md 6.1 decision 11 rule 3: while the session is Connected (peer
-- stalled included, offline test included) the game keeps running when its
-- window is in the background; otherwise it pauses as shipped. Native state,
-- so it survives Lua state rebuilds; set on every change and after a restore.
local function UpdateBackgroundRun(session, why)
	if type(OnlineBackgroundRun) == "function" then
		OnlineBackgroundRun(session.state == Session.State.Connected, why)
	end
end

Online.Session = Session.new {
	slot = 1,
	timeouts = { PeerTimeoutMs = peerTimeoutMs },
	onMessage = dispatch,
	onStateChanged = function(session, old, new)
		UpdateBackgroundRun(session, "session " .. tostring(old) .. " -> " .. tostring(new))
		if new == Session.State.Idle or new == Session.State.Lost or new == Session.State.Error then
			ClearRemoteLoadout("session " .. tostring(old) .. " -> " .. tostring(new))
		end
		SaveShare.OnSessionState(session, old, new)
		if Online.OnSessionState then
			Online.OnSessionState(session, old, new)
		end
	end,
	onPeerStall = function(session, stalled, silentMs)
		if Online.OnPeerStall then
			Online.OnPeerStall(session, stalled, silentMs)
		end
	end,
}
Online.Session:Restore()
UpdateBackgroundRun(Online.Session, "session " .. tostring(Online.Session.state) .. " in a new Lua state")
-- A stash left from a session that ended in an earlier Lua state.
if Online.Session.state ~= Session.State.Connected and Online.Session.state ~= Session.State.Handshake then
	ClearRemoteLoadout("no session after restore (" .. tostring(Online.Session.state) .. ")")
	if Online.Session.state ~= Session.State.Lost then SaveShare.Clear("no session after restore") end
end
OnlineLog(string.format("[online] session %s, role %s; liveness: peer stalled after %d ms of silence, %s",
	tostring(Online.Session.state), tostring(Online.Session.role), Online.Session.t.PeerStallMs,
	peerTimeoutMs > 0 and string.format("Lost after %d ms of silence (config.lua Session.PeerTimeoutMs)", peerTimeoutMs)
	or "never Lost while the connection stands (Session.PeerTimeoutMs = 0)"))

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

-- Decision 11 item 5: HadesOnline.dll ended the guest session because this PC's
-- own save-slot screen loaded one of its own saves (Bye sent, disconnected,
-- guest mode off). This Lua state (if it still ticks) forgets it too.
local function CheckGuestLeft()
	if type(OnlineGuestInfo) ~= "function" then return end
	local gi = OnlineGuestInfo()
	if not gi or not gi.leftWhy then return end
	OnlineGuestLeftAck()
	OnlineLog("[online] guest session ended natively (" .. tostring(gi.leftWhy) .. "); session " .. tostring(Online.Session.state)
		.. " -> Idle")
	if Online.Session.state ~= Session.State.Idle then
		Online.Session:Leave("the guest loads its own save")
	end
end
Online.CheckGuestLeft = CheckGuestLeft
pcall(CheckGuestLeft)

Ticker.Add("session", function()
	CheckGuestLeft()
	Online.Session:Tick()
	SaveShare.Tick(Online.Session)
end)

-- Back at the main menu without a session: the guest mode (if this PC played a
-- host's save) ends; the game's profile is this PC's own again.
Deferred.WhenDefined("guest mode end", { "OnMenuOpened" }, function()
	OnMenuOpened {
		"MainMenuScreen",
		function(triggerArgs)
			if not Online.Session:IsConnected() then
				OnlineGuestEnd("main menu without a session")
			end
		end
	}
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
