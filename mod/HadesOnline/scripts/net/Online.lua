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
config.Player = config.Player or {}
config.Room = config.Room or {}
Online.Config = config

-- The name the other players see above this PC's hero and in their player
-- lists (decision 20): config.lua Player.Name if it is not the default
-- "Player", else the Steam persona name, else "Player".
function Online.LocalPlayerName()
	local persona
	if type(OnlineSteamInfo) == "function" then
		local ok, si = pcall(OnlineSteamInfo)
		if ok and type(si) == "table" and si.available then persona = si.persona end
	end
	return Session.ChooseName(config.Player.Name, persona)
end

-- Steam may finish starting after this Lua state was created: take the name again
-- right before hosting or joining.
function Online.RefreshName()
	if not Online.Session then return end
	local name = Online.LocalPlayerName()
	if name ~= Online.Session.name then
		OnlineLog("[online] player name: " .. name .. " (config Player.Name, else the Steam persona name)")
		Online.Session.name = name
	end
end

-- Decision 10: silence alone never ends a session; 0 = no limit (default).
local peerTimeoutMs = tonumber(config.Session.PeerTimeoutMs) or 0
if peerTimeoutMs < 0 then peerTimeoutMs = 0 end

Online.Ticker = Ticker
Online.Handlers = {} -- msgType -> function(data, session)

local function dispatch(session, msgType, data, peer)
	local h = Online.Handlers[msgType]
	if h then
		h(data, session, peer)
	end
end

-- Every remote player's loadout (weapon, aspect, keepsake, assist), as last
-- received, by player id (decision 12). Received in EVERY Lua state, the main
-- menu's included (DESIGN.md 6.1 decision 8: a player may enter a map while
-- this PC is still on the save-slot screen, and loadouts are only re-sent on
-- change), and kept in the native stash so the Lua state of the run finds them.
-- A player's loadout is dropped when that player leaves; all are dropped when
-- the session ends (Idle / Lost / Error), so a later player never gets an
-- earlier player's loadout.
local REMOTE_LOADOUT_STASH = "HadesOnline.RemoteLoadouts"
Online.REMOTE_LOADOUT_STASH = REMOTE_LOADOUT_STASH
local remoteLoadouts = OnlineUnstash(REMOTE_LOADOUT_STASH)
if type(remoteLoadouts) ~= "table" then remoteLoadouts = {} end

-- playerId nil: the lowest player id that has one (2-player code and tests).
function Online.RemoteLoadout(playerId)
	if playerId then return remoteLoadouts[playerId] end
	for id = 1, Session.MAX_PLAYERS do
		if remoteLoadouts[id] then return remoteLoadouts[id] end
	end
	return nil
end

function Online.LoadoutKey(lo)
	if type(lo) ~= "table" then return "none" end
	return table.concat({ tostring(lo.weapon), tostring(lo.aspect), tostring(lo.keepsake), tostring(lo.assist) }, "|")
end

local function ClearRemoteLoadout(why, playerId)
	if playerId then
		if remoteLoadouts[playerId] == nil then return end
		remoteLoadouts[playerId] = nil
		OnlineStash(REMOTE_LOADOUT_STASH, remoteLoadouts)
		OnlineLog(string.format("[online] remote loadout of player %d cleared (%s)", playerId, tostring(why)))
		return
	end
	if next(remoteLoadouts) == nil and OnlineUnstash(REMOTE_LOADOUT_STASH) == nil then return end
	remoteLoadouts = {}
	OnlineStash(REMOTE_LOADOUT_STASH, nil)
	OnlineLog("[online] remote loadouts cleared (" .. tostring(why) .. ")")
end

local function IsRemoteId(p)
	return type(p) == "number" and p >= 1 and p <= Session.MAX_PLAYERS and p == math.floor(p)
		and p ~= Online.LocalPlayerId()
end
Online.IsRemoteId = IsRemoteId

Online.Handlers.Loadout = function(d, session)
	if not IsRemoteId(d.p) then return end
	remoteLoadouts[d.p] = { weapon = d.weapon, aspect = d.aspect, keepsake = d.keepsake, assist = d.assist }
	OnlineStash(REMOTE_LOADOUT_STASH, remoteLoadouts)
	OnlineLog(string.format("[online] received the loadout of player %d: %s (stashed)", d.p,
		Online.LoadoutKey(remoteLoadouts[d.p])))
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
		-- (dev "rejoin=1": also while it joins again by itself, Menu.lua)
		-- (dev bgrun.flag: always, so a one-PC test needs no window in front)
		OnlineBackgroundRun(session.state == Session.State.Connected or Online.devKeepRunning == true
			or (type(OnlineFlag) == "function" and OnlineFlag("bgrun") ~= nil), why)
	end
end

Online.Session = Session.new {
	slot = 1,
	name = Online.LocalPlayerName(),
	timeouts = { PeerTimeoutMs = peerTimeoutMs },
	onMessage = dispatch,
	onPlayersChanged = function(session, players, added, removed, why)
		for _, id in ipairs(removed or {}) do ClearRemoteLoadout("player left: " .. tostring(why), id) end
		if Online.OnPlayersChanged then
			Online.OnPlayersChanged(session, players, added, removed, why)
		end
	end,
	onStateChanged = function(session, old, new)
		UpdateBackgroundRun(session, "session " .. tostring(old) .. " -> " .. tostring(new))
		if new == Session.State.Idle or new == Session.State.Lost or new == Session.State.Error then
			ClearRemoteLoadout("session " .. tostring(old) .. " -> " .. tostring(new))
		end
		SaveShare.OnSessionState(session, old, new)
		-- 0.5.0 (decision 20): the Steam lobby goes with the session: left on
		-- Leave / Back (Idle) and errors, and by a guest whose session is Lost. A
		-- host keeps it while "Hosting (0 guests)". (Steam joins leave the old
		-- session BEFORE entering a lobby, so this never drops a lobby being joined.)
		if type(OnlineSteamLeaveLobby) == "function" and (new == Session.State.Idle or new == Session.State.Error
			or (new == Session.State.Lost and session.role == "guest")) then
			OnlineSteamLeaveLobby("session " .. tostring(old) .. " -> " .. tostring(new))
		end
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

-- Network player ids: host = 1, guests 2..4 (assigned by the host, decision 12).
function Online.LocalPlayerId()
	return Online.Session.localPlayerId or 1
end

-- The remote players in the session (sorted ids).
function Online.RemotePlayerIds()
	return Online.Session:RemotePlayerIds()
end

-- 2-player code and tests: the lowest remote player id.
function Online.RemotePlayerId()
	local ids = Online.RemotePlayerIds()
	if ids[1] then return ids[1] end
	return Online.LocalPlayerId() == 1 and 2 or 1
end

-- This PC's hero is coop player (engine player) 1; the remote players take
-- coop indices 2..4 in the order of their network ids, the same on every PC
-- apart from skipping our own id. Fixed while the session lasts, so a player
-- joining or leaving never moves the others' puppets.
function Online.CoopIndexOf(netId)
	local me = Online.LocalPlayerId()
	if netId == me then return 1 end
	return netId < me and netId + 1 or netId
end

function Online.NetIdOfCoop(coopIndex)
	if coopIndex == 1 then return Online.LocalPlayerId() end
	local me = Online.LocalPlayerId()
	return coopIndex - 1 < me and coopIndex - 1 or coopIndex
end

-- Virtual pad slots of the puppets (decision 12). The engine has 4 pad slots
-- (0..3). This PC's player uses the keyboard/mouse or one physical pad; each of
-- up to 3 puppets (coop indices 2..4) gets its own slot: config Input.VirtualSlot
-- first (3), then 2, 1, 0, never the local player's pad slot, and slots with a
-- connected (unused) pad only when no free slot is left. With the local player
-- on a pad, the 3 other slots are exactly enough for 3 puppets; a further
-- connected pad on a puppet's slot is overwritten every frame (it does nothing
-- while that puppet exists). Fixed when the session starts (Menu.lua Proceed)
-- and kept in the native stash for every later Lua state.
local PUPPET_SLOTS_STASH = "HadesOnline.PuppetSlots"

local function PadConnected(slot)
	if type(CoopGetGamepadName) ~= "function" then return false end
	local ok, name = pcall(CoopGetGamepadName, slot)
	return ok and type(name) == "string" and name ~= ""
end

function Online.ComputePuppetSlots(localPadSlot)
	local first = tonumber(config.Input.VirtualSlot) or 3
	local order, seen = {}, {}
	for _, s in ipairs({ first, 3, 2, 1, 0 }) do
		if s >= 0 and s <= 3 and not seen[s] and s ~= localPadSlot then
			seen[s] = true
			order[#order + 1] = s
		end
	end
	local free, busy = {}, {}
	for _, s in ipairs(order) do
		if PadConnected(s) then busy[#busy + 1] = s else free[#free + 1] = s end
	end
	for _, s in ipairs(busy) do free[#free + 1] = s end
	local slots = {}
	for coop = 2, Session.MAX_PLAYERS do slots[coop] = free[coop - 1] end
	return slots, busy
end

function Online.SetPuppetSlots(slots)
	OnlineStash(PUPPET_SLOTS_STASH, slots)
end

function Online.PuppetSlot(coopIndex)
	local slots = OnlineUnstash(PUPPET_SLOTS_STASH)
	if type(slots) ~= "table" then slots = Online.ComputePuppetSlots(-1) end
	return slots[coopIndex]
end

function Online.PlayerName(netId)
	local p = Online.Session.players[netId]
	if p then return Session.DisplayName(p) end
	return Session.DisplayName({ id = netId, name = Session.DEFAULT_NAME })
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
			local s = Online.Session
			-- 0.6.0: "back to the main menu" keeps the game's Lua state (M1 finding): from
			-- here on this state is a main-menu state again (a guest takes the host's next
			-- save here; a host sends its save only when it picks a slot again).
			local wasInRun = SaveShare.inRun
			SaveShare.inRun = false
			if s.role == "host" and not s.offlineTest then
				s.inGame = false
				if wasInRun and s:IsConnected() then
					s:Send("HostMenu", { why = "the host went back to its main menu" }, true)
					OnlineLog("[online] host: back at the main menu with " .. Session.CountConnectedGuests(s)
						.. " guest(s): HostMenu sent (the guests leave their game and wait for the next save)")
				end
			end
			if not s:IsConnected() then
				OnlineGuestEnd("main menu without a session")
			end
			-- 0.6.0: a guest whose host went away kept running in the background until here
			UpdateBackgroundRun(s, "main menu opened")
		end
	}
end)

-- 0.6.0: the host's heartbeat says whether it plays a save (Session.inGame).
Deferred.WhenDefined("in-game flag", { "OnAnyLoad" }, function()
	OnAnyLoad {
		function(triggerArgs)
			if SaveShare.inRun and Online.Session.role == "host" then Online.Session.inGame = true end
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

-- DEV (mute.flag, one-PC tests): no sound from a test game. The master volume is set to 0 while this game runs
-- (again every 2 s: a save load brings the profile's own value back). The test scripts keep and restore the
-- profiles' settings files, so the player's own volume is never changed.
if type(OnlineFlag) == "function" and OnlineFlag("mute") then
	local function Mute()
		if type(SetConfigOption) == "function" then pcall(SetConfigOption, { Name = "MasterVolume", Value = 0.0 }) end
	end
	Mute()
	local at = 0
	Ticker.Add("dev mute", function()
		local now = OnlineTimeMs()
		if now - at >= 2000 then
			at = now
			Mute()
		end
	end)
	OnlineLog("[online] DEV mute.flag: master volume 0 while this game runs")
end

return Online
