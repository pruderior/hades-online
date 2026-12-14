--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Session state machine (DESIGN.md section 4 and 6.1 decisions 6, 8, 10, 12).
--
-- Up to 4 players (decision 12): the host (player 1) and up to 3 guests, star
-- topology. Guests connect to the host only; the host assigns the player ids
-- 2..4 and relays the guests' input and hero messages to each other natively
-- (net/Slots.h: same bytes, the sender's own player id, checked).
--
-- Host:
--   Idle --Host()--> Hosting --a peer connects--> Handshake --Hello ok--> Connected
--   Every peer has its own handshake and liveness. A guest that joins or leaves
--   while others play only adds or removes that player (Roster message to every
--   guest); the session stays Connected while at least one guest is connected.
--   0.5.0 (decision 20): "Hosting (0 guests)" is a normal session state - the
--   host may start the game in it - and the last guest gone -> Hosting again
--   (not Lost; the transport keeps listening, a guest can join at any time ->
--   Handshake -> Connected). A refused peer (version mismatch, session full)
--   never changes the host's state. The host's transport is ENet + Steam
--   (net/CompositeTransport.h): IP guests and Steam guests share one session.
-- Guest:
--   Idle --Join()--> Connecting --connected--> Handshake --Welcome ok--> Connected
--   Connected --transport disconnected--> Lost ("connection lost")
--   Connected --the host sent Bye--> Lost ("the host left")
-- Both:
--   any --version mismatch / timeout / transport failure--> Error
--   any --Leave()--> Idle (Bye to the others first)
--
-- Liveness (decisions 8 and 10). A Hades window in the background may stop the
-- game's main loop (no Lua tick), while our network thread and ENet keep
-- running. So, per connected peer:
--   * no Lua message for PeerStallMs -> "stalled" (soft: still Connected,
--     logged once on enter and once on resume; guest: self.peerStalled and the
--     onPeerStall callback for the host);
--   * gone only when the transport disconnects (ENet's own timeout) or the peer
--     says Bye. PeerTimeoutMs = 0 (default) = silence never ends a session; a
--     non-zero value restores the old behaviour;
--   * our own main-loop pause (gap between two Tick calls > OwnPauseMs) is not
--     the peers' silence.
-- The guest waits HandshakeTimeoutMs for the Welcome; the host answers a Hello
-- whenever its loop runs again.
--
-- The transport lives natively in HadesOnline.dll and survives the game
-- recreating its Lua state when a save is loaded. The Lua side of the session
-- (peers, roster) is saved with OnlineStash on every change and restored with
-- Session.Restore() in the new Lua state.
--
-- Pure Lua 5.2 + the Online* functions: the same file runs in the game (loaded
-- with ModRequire) and in net_selftest.exe (several sessions in one process, on
-- test transport slots).
--

local Session = {}
Session.__index = Session

-- 2: input frames carry the owner's facing (decision 7).
-- 3: the host's save is the only save (decision 9).
-- 4: up to 4 players (decision 12: Welcome assigns 2..4, Roster, relay), input
--    frames carry the sender's time (decision 16, native wire version 3), HeroSnap
--    carries maxHealth and dead (decision 14).
-- 5: HeroFire {p, n, w, a, t} (decision 18: every weapon fire of the owner, reliable,
--    relayed like the other Hero* messages); HeroSnap carries pz (pause menu open,
--    decision 19). Older peers are rejected at the handshake with the
--    version-mismatch text.
-- 6 (0.6.0, M2 stage 1, decision 21): the guests follow the host's map: RoomState
--    {id, map, kind, room, startPoint, endPoint, ...} + RunOffer / RunChunk (the
--    host's CurrentRun on the save-transfer wire), RoomLeave, RoomRequest.
-- 7 (0.6.0, M2 stage 2, decisions 21, 22): enemy mirroring: EnemySpawn, EnemySnap,
--    EnemyAnim, EnemyFire, EnemyDeath, EncounterStart, EncounterEnd, EnemyRoom (host -> guests),
--    EnemyHit, EnemySyncReq (guest -> host); RoomState carries "es" (the host's map
--    serial) and "seed". Stage-1 peers (0.6.0-dev, protocol 6) are rejected with the
--    version-mismatch text.
Session.PROTOCOL_VERSION = 7
Session.MAX_PLAYERS = 4
Session.HOST_ID = 1
Session.DEFAULT_NAME = "Player"

Session.State = {
	Idle = "Idle",
	Hosting = "Hosting",       -- listening, no guest connected
	Connecting = "Connecting", -- guest: transport connecting
	Handshake = "Handshake",   -- transport up, Hello/Welcome in flight
	Connected = "Connected",
	Lost = "Lost",             -- was connected, the other side gone
	Error = "Error",           -- could not connect / rejected / version mismatch
}

-- Timeouts in milliseconds (named constants; tests shorten them per session).
Session.Defaults = {
	ConnectTimeoutMs = 10000,   -- guest: transport must connect within this
	-- Hello -> Welcome. Long, because the host's game answers only while its main
	-- loop runs (not while its window is in the background, decision 8).
	HandshakeTimeoutMs = 60000,
	HandshakeHintMs = 3000,     -- guest: after this, the page says the host's window may be in the background
	HeartbeatIntervalMs = 1000,
	PeerStallMs = 3000,
	-- No Lua message for this long = gone; 0 = never (decision 10, the default).
	PeerTimeoutMs = 0,
	OwnPauseMs = 2000,          -- a gap between two of our own ticks longer than this is our pause
	RejectCloseDelayMs = 300,   -- let the Reject message leave before closing
}

local MSG = {
	Hello = "Hello", Welcome = "Welcome", Reject = "Reject", Heartbeat = "Heartbeat", Bye = "Bye", Roster = "Roster",
}
Session.Messages = MSG

local STASH_KEY = "HadesOnline.Session"

local function now()
	return OnlineTimeMs()
end

local function log(self, fmt, ...)
	OnlineLog(string.format("[session%s] " .. fmt, self.tag ~= "" and (" " .. self.tag) or "", ...))
end

-- A display name: no control characters, at most NAME_MAX_CHARS characters and
-- NAME_MAX_BYTES bytes, always cut between whole UTF-8 characters (0.6.0: before,
-- 20 bytes = 6 CJK characters, Steam names are up to 32 characters).
Session.NAME_MAX_CHARS = 20
Session.NAME_MAX_BYTES = 64

function Session.CleanName(name)
	name = tostring(name or ""):gsub("%c", ""):gsub("^%s+", ""):gsub("%s+$", "")
	local chars, cut, i, n = 0, 0, 1, #name
	while i <= n do
		local b = name:byte(i)
		local len = b < 0x80 and 1 or (b >= 0xF0 and 4) or (b >= 0xE0 and 3) or (b >= 0xC0 and 2) or 1
		if i + len - 1 > n or i + len - 1 > Session.NAME_MAX_BYTES or chars >= Session.NAME_MAX_CHARS then break end
		chars = chars + 1
		cut = i + len - 1
		i = i + len
	end
	name = name:sub(1, cut):gsub("%s+$", "")
	if name == "" then name = Session.DEFAULT_NAME end
	return name
end

-- The name shown for a player: the default name gets the player number.
function Session.DisplayName(player)
	if type(player) ~= "table" then return "?" end
	local name = Session.CleanName(player.name)
	if name == Session.DEFAULT_NAME then
		return name .. " " .. tostring(player.id)
	end
	return name
end

-- opts: { slot = 1, tag = "", name = "Player", info = {protocol, mod, build, variant}, timeouts = {...},
--         stashKey = string|false, onMessage = fn(session, msgType, data, peer),
--         onStateChanged = fn(session, old, new), onPeerStall = fn(session, stalled, silentMs),
--         onPlayersChanged = fn(session, players, added, removed, why), testSilent = bool }
function Session.new(opts)
	opts = opts or {}
	local self = setmetatable({}, Session)
	self.slot = opts.slot or 1
	self.tag = opts.tag or ""
	self.name = Session.CleanName(opts.name)
	self.info = opts.info or Session.LocalInfo()
	self.t = {}
	for k, v in pairs(Session.Defaults) do self.t[k] = v end
	for k, v in pairs(opts.timeouts or {}) do self.t[k] = v end
	self.stashKey = opts.stashKey
	if self.stashKey == nil then self.stashKey = STASH_KEY end
	self.onMessage = opts.onMessage
	self.onStateChanged = opts.onStateChanged
	self.onPeerStall = opts.onPeerStall
	self.onPlayersChanged = opts.onPlayersChanged
	self.testSilent = opts.testSilent -- test only: host never answers Hello
	self.peerStalled = false
	self.lastTickMs = nil
	self.ownPauses = 0
	self.state = Session.State.Idle
	self.stateSince = now()
	self.error = nil
	self.role = nil
	self.peer = nil          -- guest: the host's transport peer id
	self.peers = {}          -- host: [transport peer] = { state, playerId, name, info, since, lastRecv, stalled, rttMs, bye }
	self.players = {}        -- roster: [playerId] = { id, name, state, host }
	self.localPlayerId = nil
	self.remoteInfo = nil
	self.lastRecv = 0
	self.lastHeartbeat = 0
	self.rttMs = nil
	self.closeAt = nil
	self.lastRefusal = nil
	self.offlineTest = false
	return self
end

function Session.LocalInfo()
	return {
		protocol = Session.PROTOCOL_VERSION,
		mod = OnlineModVersion(),
		build = OnlineGameBuild and OnlineGameBuild() or "unknown",
		variant = OnlineGameVariant(),
	}
end

-- Returns nil if compatible, otherwise a human-readable reason.
function Session.CheckCompatible(localInfo, remoteInfo)
	if type(remoteInfo) ~= "table" then
		return "peer sent no version information"
	end
	if remoteInfo.protocol ~= localInfo.protocol then
		return string.format("protocol mismatch (ours %s, peer %s)", tostring(localInfo.protocol), tostring(remoteInfo.protocol))
	end
	-- 0.5.0 (decision 20: "protocol 5, 0.4.1 and 0.5.0 can connect by IP"): the
	-- protocol number decides; a different mod version with the same protocol is
	-- accepted (the page shows the peer's version). Before 0.5.0 the mod versions
	-- had to be equal.
	if remoteInfo.build ~= localInfo.build then
		return string.format("game build mismatch (ours %s, peer %s)", tostring(localInfo.build), tostring(remoteInfo.build))
	end
	-- The renderer (DirectX / Vulkan) may differ between the PCs.
	return nil
end

---------------------------------------------------------------- 0.4.1 interoperation (0.5.0)
-- 0.4.1 (protocol 5) still refuses any other mod version in the handshake (it
-- compares the "mod" strings). So that 0.4.1 and 0.5.0 connect by IP as decision
-- 20 says, a 0.5.0 PC presents the 0.4.1 version string to a 0.4.1 peer and
-- sends its real version in "modReal" (0.4.1 ignores unknown fields):
--   * 0.5.0 host, 0.4.1 guest: the Welcome carries mod = "0.4.1", modReal;
--   * 0.5.0 guest, 0.4.1 host: the first Hello (real version) is refused with
--     "mod version mismatch (ours 0.4.1, ...)" and the host's info; the guest
--     connects once more and says mod = "0.4.1", modReal = its own.
Session.STRICT_MOD_PEERS = { ["0.4.1"] = 5 } -- mod version -> its protocol

function Session.StrictModPeer(info)
	return type(info) == "table" and info.modReal == nil and Session.STRICT_MOD_PEERS[info.mod] ~= nil
		and Session.STRICT_MOD_PEERS[info.mod] == info.protocol
end

-- The version a peer really runs.
function Session.RealMod(info)
	if type(info) ~= "table" then return nil end
	return info.modReal or info.mod
end

---------------------------------------------------------------- 0.5.0 helpers (pure)

Session.SteamConnectTimeoutMs = 25000

function Session.IsSteamAddress(addr)
	return type(addr) == "string" and addr:sub(1, 6) == "steam:"
end

-- The name the others see (decision 20): config.lua Player.Name if it is not the
-- default "Player", else the Steam persona name, else "Player".
function Session.ChooseName(configName, persona)
	if type(configName) == "string" and not configName:match("^%s*$") then
		local n = Session.CleanName(configName)
		if n ~= Session.DEFAULT_NAME then return n end
	end
	if type(persona) == "string" and not persona:match("^%s*$") then
		return Session.CleanName(persona)
	end
	return Session.DEFAULT_NAME
end

-- "0.5.0" vs "0.4.1": -1 / 0 / 1 (numeric parts; missing parts are 0).
function Session.CompareVersions(a, b)
	local pa, pb = {}, {}
	for n in tostring(a):gmatch("%d+") do pa[#pa + 1] = tonumber(n) end
	for n in tostring(b):gmatch("%d+") do pb[#pb + 1] = tonumber(n) end
	for i = 1, math.max(#pa, #pb) do
		local x, y = pa[i] or 0, pb[i] or 0
		if x ~= y then return x < y and -1 or 1 end
	end
	return 0
end

-- The guest checks the lobby's version data before connecting (decisions 17,
-- 20). data = { ver = "0.5.0", proto = "5" } (strings from the lobby);
-- info = Session.LocalInfo(). nil = compatible, else a text that says who must
-- update.
function Session.CheckLobbyVersion(data, info)
	info = info or Session.LocalInfo()
	local ver, proto = tostring(data and data.ver or ""), tostring(data and data.proto or "")
	if ver == "" or proto == "" then
		return "Error: not a Hades Online lobby\n(no version data)."
	end
	if ver == tostring(info.mod) and proto == tostring(info.protocol) then return nil end
	local cmp = Session.CompareVersions(ver, info.mod)
	if cmp > 0 then
		return string.format("Version mismatch: host %s, here %s.\nUpdate THIS PC to Hades Online %s.", ver,
			tostring(info.mod), ver)
	elseif cmp < 0 then
		return string.format("Version mismatch: host %s, here %s.\nHOST must update: Hades Online %s.",
			ver, tostring(info.mod), tostring(info.mod))
	end
	return string.format("Version mismatch: protocol %s vs %s.\nReinstall Hades Online on both PCs.", proto,
		tostring(info.protocol))
end

---------------------------------------------------------------- roster

local function CountConnected(self)
	local n = 0
	for _, p in pairs(self.peers) do
		if p.state == "Connected" then n = n + 1 end
	end
	return n
end
Session.CountConnectedGuests = CountConnected

-- Remote player ids (sorted), from this PC's point of view.
function Session:RemotePlayerIds()
	local out = {}
	for id, p in pairs(self.players) do
		if id ~= self.localPlayerId and p.state ~= "gone" then out[#out + 1] = id end
	end
	table.sort(out)
	return out
end

-- 0.6.7 host: end one player's connection (one that stopped answering: it can join again)
function Session:DropPlayer(id, why)
	if self.role ~= "host" then return false end
	for peer, p in pairs(self.peers) do
		if p.playerId == id and p.state == "Connected" then
			log(self, "player %d dropped by the host (%s)", id, tostring(why))
			OnlineDisconnectPeer(self.slot, peer)
			return true
		end
	end
	return false
end

function Session:PlayerCount()
	local n = 0
	for _, p in pairs(self.players) do
		if p.state ~= "gone" then n = n + 1 end
	end
	return n
end

local function RosterArray(self)
	local arr = {}
	for id = 1, Session.MAX_PLAYERS do
		local p = self.players[id]
		if p then
			arr[#arr + 1] = { id = id, name = p.name, state = p.state, host = p.host or false }
		end
	end
	return arr
end

local function PlayersChanged(self, added, removed, why)
	self:Save()
	if self.onPlayersChanged then
		local ok, err = pcall(self.onPlayersChanged, self, self.players, added or {}, removed or {}, why)
		if not ok then log(self, "onPlayersChanged error: %s", tostring(err)) end
	end
end

-- Host: tell every connected guest who is in the session. gone = { [id] = why }.
local function BroadcastRoster(self, gone)
	if self.role ~= "host" then return end
	local msg = { p = Session.HOST_ID, players = RosterArray(self) }
	if gone and next(gone) then
		msg.gone = {}
		for id, why in pairs(gone) do msg.gone[#msg.gone + 1] = { id = id, why = why } end
	end
	for peer, p in pairs(self.peers) do
		if p.state == "Connected" then
			OnlineSend(MSG.Roster, true, msg, self.slot, peer)
		end
	end
end

local function PlayerStateOf(p)
	return p.stalled and "stalled" or "connected"
end

-- Host: the stalled flag of a player changed (shown in the roster).
local function UpdatePlayerState(self, p)
	local pl = p.playerId and self.players[p.playerId]
	if pl and pl.state ~= PlayerStateOf(p) then
		pl.state = PlayerStateOf(p)
		BroadcastRoster(self)
		PlayersChanged(self, {}, {}, "state")
	end
end

---------------------------------------------------------------- state

function Session:SetState(newState, errorText)
	local old = self.state
	self.state = newState
	self.stateSince = now()
	if errorText then self.error = errorText end
	if newState == Session.State.Idle then self.error = nil end
	if newState ~= Session.State.Connected then self.peerStalled = false end
	log(self, "%s -> %s%s", old, newState, errorText and (" (" .. errorText .. ")") or "")
	self:Save()
	if self.onStateChanged and old ~= newState then
		local ok, err = pcall(self.onStateChanged, self, old, newState)
		if not ok then log(self, "onStateChanged error: %s", tostring(err)) end
	end
end

function Session:IsConnected()
	return self.state == Session.State.Connected
end

function Session:Save()
	if not self.stashKey then return end
	local peers = {}
	for peer, p in pairs(self.peers) do
		peers[#peers + 1] = { peer = peer, state = p.state, playerId = p.playerId, name = p.name, info = p.info,
			bye = p.bye }
	end
	OnlineStash(self.stashKey, {
		state = self.state, error = self.error, role = self.role, peer = self.peer, name = self.name,
		localPlayerId = self.localPlayerId, remoteInfo = self.remoteInfo, slot = self.slot,
		offlineTest = self.offlineTest, peers = peers, players = RosterArray(self), lastRefusal = self.lastRefusal,
		port = self.port, address = self.address,
	})
end

local function SetRoster(self, arr)
	self.players = {}
	for _, p in ipairs(type(arr) == "table" and arr or {}) do
		if type(p) == "table" and tonumber(p.id) then
			local id = tonumber(p.id)
			self.players[id] = { id = id, name = Session.CleanName(p.name), state = tostring(p.state or "connected"),
				host = p.host and true or false }
		end
	end
end

-- Restores the Lua-side session after the game recreated its Lua state.
-- The native transport is the source of truth: if it is no longer connected,
-- a Connected session becomes Lost.
function Session:Restore()
	if not self.stashKey then return false end
	local s = OnlineUnstash(self.stashKey)
	if type(s) ~= "table" then return false end
	self.state = s.state or Session.State.Idle
	self.error = s.error
	self.role = s.role
	self.peer = s.peer
	self.localPlayerId = s.localPlayerId
	self.remoteInfo = s.remoteInfo
	self.offlineTest = s.offlineTest or false
	self.lastRefusal = s.lastRefusal
	self.port, self.address = s.port, s.address
	if s.name then self.name = Session.CleanName(s.name) end
	self.stateSince = now()
	self.lastRecv = now()
	self.lastHeartbeat = 0
	self.peers = {}
	for _, p in ipairs(type(s.peers) == "table" and s.peers or {}) do
		if tonumber(p.peer) then
			self.peers[tonumber(p.peer)] = { state = p.state, playerId = p.playerId, name = p.name, info = p.info,
				bye = p.bye, since = now(), lastRecv = now(), stalled = false }
		end
	end
	SetRoster(self, s.players)
	local transport = OnlineState(self.slot)
	log(self, "restored: state %s, role %s, player %s, %d player(s), transport %s", tostring(self.state),
		tostring(self.role), tostring(self.localPlayerId), self:PlayerCount(), tostring(transport))
	if self.role == "host" and self.state ~= Session.State.Idle and self.state ~= Session.State.Error then
		OnlineRelayHost(self.slot, true)
		for peer, p in pairs(self.peers) do
			if p.state == "Connected" and p.playerId then OnlineRelayPeer(self.slot, peer, p.playerId) end
		end
	end
	if self.localPlayerId and not self.offlineTest then OnlineSetLocalPlayer(self.slot, self.localPlayerId) end
	-- An offline test (demo/echo) has no transport: it stays Connected. A host
	-- keeps listening: its guests' disconnects are still queued natively.
	if (self.state == Session.State.Connected or self.state == Session.State.Handshake) and not self.offlineTest then
		if self.role == "host" then
			if transport ~= "connected" and transport ~= "listening" then
				self:SetState(Session.State.Lost, "connection lost while loading")
			end
		elseif transport ~= "connected" then
			self:SetState(Session.State.Lost, "connection lost while loading")
		end
	end
	return true
end

---------------------------------------------------------------- commands

function Session:Host(port, bindAddr)
	-- 0.3.1: Host while already hosting (waiting, a guest in the handshake, or
	-- connected) does nothing.
	local S = Session.State
	if self.state == S.Hosting or self.state == S.Handshake or self.state == S.Connected then
		if self.hostIgnoredIn ~= self.state then
			self.hostIgnoredIn = self.state
			log(self, "Host pressed while %s (role %s): ignored", self.state, tostring(self.role))
		end
		return true, "ignored"
	end
	self.hostIgnoredIn = nil
	self:Leave("re-host")
	local ok, err = OnlineHost(port, self.slot, bindAddr)
	if not ok then
		self:SetState(Session.State.Error, "cannot host on UDP port " .. tostring(port) .. ": " .. tostring(err))
		return false
	end
	self.role = "host"
	self.localPlayerId = Session.HOST_ID
	self.port = port
	self.bindAddr = bindAddr
	self.lastLeft = nil
	self.peers = {}
	self.players = { [Session.HOST_ID] = { id = Session.HOST_ID, name = self.name, state = "connected", host = true } }
	self.lastRefusal = nil
	OnlineRelayHost(self.slot, true)
	OnlineSetLocalPlayer(self.slot, Session.HOST_ID)
	self:SetState(Session.State.Hosting)
	return true
end

-- addr: an IP address / host name (ENet, port needed) or "steam:<SteamID64>"
-- (0.5.0: Steam P2P through the relay, no port).
-- deferMs (dev loopback only): the transport connects natively that much later.
function Session:Join(addr, port, deferMs)
	self:Leave("re-join")
	self.address, self.port = addr, port -- also for the error text if connecting fails at once
	local steam = Session.IsSteamAddress(addr)
	local ok, err
	if deferMs then
		ok, err = OnlineDevConnectLater(addr, port, self.slot, deferMs)
	else
		ok, err = OnlineConnect(addr, port, self.slot)
	end
	if not ok then
		self:SetState(Session.State.Error, (steam and "cannot connect to the host through Steam" or
			("cannot connect to " .. tostring(addr) .. ":" .. tostring(port))) .. ": " .. tostring(err))
		return false
	end
	-- Steam: finding a relay route may take longer than a LAN connect
	self.connectTimeoutMs = steam and math.max(self.t.ConnectTimeoutMs, Session.SteamConnectTimeoutMs) or nil
	if deferMs then self.connectTimeoutMs = self.t.ConnectTimeoutMs + deferMs end
	self.role = "guest"
	self.localPlayerId = nil
	self.hostInGame, self.hostInGameAt = nil, nil
	self.address = addr
	self.legacyMod = nil
	self.port = port
	self.players = {}
	self:SetState(Session.State.Connecting)
	return true
end

-- Offline test (demo/echo switch files): no peer; the puppet is driven locally.
function Session:StartOfflineTest()
	self:Leave("offline test")
	self.offlineTest = true
	self.role = "offline"
	self.localPlayerId = 1
	self.players = {
		[1] = { id = 1, name = self.name, state = "connected", host = true },
		[2] = { id = 2, name = "Echo", state = "connected", host = false },
	}
	self:SetState(Session.State.Connected)
	PlayersChanged(self, { 2 }, {}, "offline test")
end

function Session:Leave(reason)
	local hadPlayers = self:PlayerCount() > 1
	if self.state ~= Session.State.Idle or OnlineState(self.slot) ~= "idle" then
		local talking = (self.state == Session.State.Connected or (self.role == "host" and CountConnected(self) > 0))
			and not self.offlineTest
		if talking then
			OnlineSend(MSG.Bye, true, { p = self.localPlayerId, reason = reason or "leave" }, self.slot)
			OnlineSleep(20) -- let the Bye leave before the graceful disconnect
		end
		OnlineDisconnect(self.slot)
	end
	local removed = {}
	for id in pairs(self.players) do
		if id ~= self.localPlayerId then removed[#removed + 1] = id end
	end
	self.offlineTest = false
	self.peer = nil
	self.peers = {}
	self.players = {}
	self.remoteInfo = nil
	self.closeAt = nil
	self.rttMs = nil
	if self.state ~= Session.State.Idle then
		self:SetState(Session.State.Idle)
	end
	if hadPlayers then PlayersChanged(self, {}, removed, "left: " .. tostring(reason)) end
end

-- peer: a transport peer (host: one guest), nil = everyone.
function Session:Send(msgType, data, reliable, peer)
	if self.state ~= Session.State.Connected or self.offlineTest then
		return false, "not connected"
	end
	data = data or {}
	data.p = data.p or self.localPlayerId
	return OnlineSend(msgType, reliable and true or false, data, self.slot, peer)
end

---------------------------------------------------------------- host side

local function LowestFreeId(self)
	for id = 2, Session.MAX_PLAYERS do
		if not self.players[id] then return id end
	end
	return nil
end

local function Refuse(self, peer, reason, info)
	OnlineSend(MSG.Reject, true, { p = Session.HOST_ID, reason = reason, info = info }, self.slot, peer)
	local p = self.peers[peer]
	if p then
		p.state = "Refused"
		p.closeAt = now() + self.t.RejectCloseDelayMs
	end
	self.lastRefusal = reason
	log(self, "refused peer %s: %s", tostring(peer), reason)
	if self.state == Session.State.Handshake and CountConnected(self) == 0 then
		self:SetState(Session.State.Hosting)
	else
		self:Save()
	end
end

local function HostHello(self, peer, data)
	if self.testSilent then return end
	local reason = Session.CheckCompatible(self.info, data)
	if reason then
		Refuse(self, peer, reason, self.info)
		return
	end
	local id = LowestFreeId(self)
	if not id then
		Refuse(self, peer, string.format("session full (%d players)", Session.MAX_PLAYERS), self.info)
		return
	end
	local p = self.peers[peer]
	p.state = "Connected"
	p.playerId = id
	p.name = Session.CleanName(data.name)
	p.info = data
	p.lastRecv = now()
	p.stalled = false
	self.players[id] = { id = id, name = p.name, state = "connected", host = false }
	self.remoteInfo = data
	OnlineRelayPeer(self.slot, peer, id)
	local welcomeInfo = self.info
	if Session.StrictModPeer(data) and data.mod ~= self.info.mod then
		-- a 0.4.1 guest refuses any other version string (see above)
		welcomeInfo = {}
		for k, v in pairs(self.info) do welcomeInfo[k] = v end
		welcomeInfo.mod, welcomeInfo.modReal = data.mod, self.info.mod
		log(self, "peer %s runs Hades Online %s (same protocol %s): the Welcome says %s-compatible (modReal %s)",
			tostring(peer), tostring(data.mod), tostring(data.protocol), tostring(data.mod), tostring(self.info.mod))
	end
	OnlineSend(MSG.Welcome, true, { p = Session.HOST_ID, playerId = id, info = welcomeInfo, players = RosterArray(self) },
		self.slot, peer)
	log(self, "player %d '%s' joined (peer %s, mod %s, %s); %d player(s) in the session", id, p.name, tostring(peer),
		tostring(Session.RealMod(data)), tostring(data.variant), self:PlayerCount())
	BroadcastRoster(self)
	if self.state ~= Session.State.Connected then
		self:SetState(Session.State.Connected)
	end
	PlayersChanged(self, { id }, {}, "joined")
end

-- Host: a guest is gone (Bye or transport). why: "left (reason)" | "connection lost".
local function HostPeerGone(self, peer, why, isError)
	local p = self.peers[peer]
	self.peers[peer] = nil
	OnlineRelayPeer(self.slot, peer, 0)
	if not p then return end
	if p.state ~= "Connected" or not p.playerId then
		if self.state == Session.State.Handshake and CountConnected(self) == 0 then
			self:SetState(Session.State.Hosting)
		end
		return
	end
	local id = p.playerId
	self.players[id] = nil
	log(self, "player %d '%s' %s; %d player(s) in the session", id, tostring(p.name), why, self:PlayerCount())
	BroadcastRoster(self, { [id] = why })
	if CountConnected(self) == 0 then
		-- 0.5.0 (decision 20): the host keeps hosting with 0 guests (not Lost); a
		-- player can join again at any time.
		self.lastLeft = isError and "connection lost" or ("left: " .. tostring(p.bye or why))
		self:SetState(Session.State.Hosting)
	end
	PlayersChanged(self, {}, { id }, why)
end

---------------------------------------------------------------- guest side

function Session:HandleHandshake(msgType, data, peer)
	local S = Session.State
	if self.role == "guest" and msgType == MSG.Welcome then
		local reason = Session.CheckCompatible(self.info, data.info)
		if reason then
			self:Fail("host is incompatible: " .. reason)
			return
		end
		self.peer = peer
		self.remoteInfo = data.info
		self.localPlayerId = tonumber(data.playerId) or 2
		SetRoster(self, data.players)
		if not self.players[self.localPlayerId] then
			self.players[self.localPlayerId] = { id = self.localPlayerId, name = self.name, state = "connected" }
		end
		OnlineSetLocalPlayer(self.slot, self.localPlayerId)
		self:SetState(S.Connected)
		local added = self:RemotePlayerIds()
		PlayersChanged(self, added, {}, "welcome")
	elseif self.role == "guest" and msgType == MSG.Reject then
		local hi = data and data.info
		if not self.legacyMod and Session.StrictModPeer(hi) and hi.protocol == self.info.protocol
			and hi.build == self.info.build and tostring(data.reason):find("mod version mismatch", 1, true) then
			-- a 0.4.1 host: connect once more as a 0.4.1-compatible peer
			self.legacyMod = hi.mod
			log(self, "the host runs Hades Online %s (same protocol %s) and refuses other version strings: connecting "
				.. "again as %s-compatible (real version %s)", tostring(hi.mod), tostring(hi.protocol), tostring(hi.mod),
				tostring(self.info.mod))
			OnlineDisconnect(self.slot)
			local ok, err = OnlineConnect(self.address, self.port, self.slot)
			if not ok then
				self:Fail("cannot connect to " .. tostring(self.address) .. ": " .. tostring(err))
				return
			end
			self:SetState(S.Connecting)
			return
		end
		self:Fail("host rejected us: " .. tostring(data and data.reason))
	end
end

local function GuestRoster(self, data)
	local before = {}
	for id in pairs(self.players) do before[id] = true end
	SetRoster(self, data.players)
	if self.localPlayerId and not self.players[self.localPlayerId] then
		self.players[self.localPlayerId] = { id = self.localPlayerId, name = self.name, state = "connected" }
	end
	local added, removed = {}, {}
	for id in pairs(self.players) do
		if not before[id] and id ~= self.localPlayerId then added[#added + 1] = id end
	end
	for id in pairs(before) do
		if not self.players[id] then removed[#removed + 1] = id end
	end
	local why = "roster"
	for _, g in ipairs(type(data.gone) == "table" and data.gone or {}) do
		log(self, "player %s %s", tostring(g.id), tostring(g.why))
		why = tostring(g.why)
	end
	table.sort(added)
	table.sort(removed)
	if #added > 0 or #removed > 0 then
		log(self, "roster: %d player(s); joined {%s}, gone {%s}", self:PlayerCount(), table.concat(added, ","),
			table.concat(removed, ","))
	end
	PlayersChanged(self, added, removed, why)
end

---------------------------------------------------------------- tick

function Session:Fail(reason)
	OnlineDisconnect(self.slot)
	self:SetState(Session.State.Error, reason)
end

-- Our own main loop did not run for gapMs (window in the background, loading,
-- debugger, ...): that time is not the peers' silence, and it does not count
-- towards our own connect/handshake timeouts either.
function Session:CompensateOwnPause(gapMs)
	self.ownPauses = self.ownPauses + 1
	if self.lastRecv > 0 then self.lastRecv = self.lastRecv + gapMs end
	if self.stateSince then self.stateSince = self.stateSince + gapMs end
	for _, p in pairs(self.peers) do
		if p.lastRecv then p.lastRecv = p.lastRecv + gapMs end
		if p.since then p.since = p.since + gapMs end
	end
	log(self, "own main loop paused for %d ms (state %s): not counted as the peers' silence", gapMs, tostring(self.state))
end

function Session:SetPeerStalled(stalled, silentMs)
	if stalled == self.peerStalled then return end
	self.peerStalled = stalled
	if stalled then
		log(self, "peer stalled: no message for %d ms (its game window may be in the background); still Connected, %s",
			silentMs, (self.t.PeerTimeoutMs or 0) > 0 and string.format("Lost after %d s", math.floor(self.t.PeerTimeoutMs / 1000))
			or "no time limit while the connection stands")
	else
		log(self, "peer resumed (silent for %d ms)", silentMs)
	end
	if self.onPeerStall then
		local ok, err = pcall(self.onPeerStall, self, stalled, silentMs)
		if not ok then log(self, "onPeerStall error: %s", tostring(err)) end
	end
end

local function HostTick(self, t)
	local S = Session.State
	for _, e in ipairs(OnlinePoll(self.slot)) do
		local peer = e.peer
		if e.kind == "connected" then
			if self.state == S.Hosting or self.state == S.Lost or self.state == S.Connected or self.state == S.Handshake then
				if self.state == S.Lost then log(self, "a guest connects again after: %s", tostring(self.error)) end
				self.peers[peer] = { state = "Handshake", since = t, lastRecv = t, stalled = false }
				log(self, "peer %s connected: handshake", tostring(peer))
				if self.state ~= S.Connected and self.state ~= S.Handshake then
					self:SetState(S.Handshake)
				end
			end
		elseif e.kind == "disconnected" then
			local p = self.peers[peer]
			if p and p.bye then
				HostPeerGone(self, peer, "left (" .. tostring(p.bye) .. ")", false)
			else
				HostPeerGone(self, peer, "lost (connection closed)", true)
			end
		elseif e.kind == "msg" then
			local msgType, data = e.msgType, e.data or {}
			local p = self.peers[peer]
			if p then
				p.lastRecv = t
				if p.stalled then
					log(self, "player %s resumed", tostring(p.playerId))
					p.stalled = false
					UpdatePlayerState(self, p)
				end
				if p.state == "Handshake" then
					if msgType == MSG.Hello then HostHello(self, peer, data) end
				elseif p.state == "Connected" then
					if data.p ~= p.playerId then
						-- the native relay check already drops these; never trust a peer's id
						log(self, "dropped %s from peer %s with player id %s (it is player %s)", tostring(msgType),
							tostring(peer), tostring(data.p), tostring(p.playerId))
					elseif msgType == MSG.Heartbeat then
						if data.echo then
							p.rttMs = t - data.echo
							self.rttMs = p.rttMs
						else
							OnlineSend(MSG.Heartbeat, false, { p = Session.HOST_ID, echo = data.ms }, self.slot, peer)
						end
					elseif msgType == MSG.Bye then
						p.bye = tostring(data.reason)
						HostPeerGone(self, peer, "left (" .. p.bye .. ")", false)
						OnlineDisconnectPeer(self.slot, peer)
					elseif self.onMessage then
						local ok, err = pcall(self.onMessage, self, msgType, data, peer)
						if not ok then log(self, "onMessage(%s) error: %s", tostring(msgType), tostring(err)) end
					end
				end
			end
		end
	end

	local ts, terr = OnlineState(self.slot)
	if self.state == S.Hosting or self.state == S.Lost or self.state == S.Handshake or self.state == S.Connected then
		if ts == "failed" then
			self:Fail("host socket failed: " .. tostring(terr))
			return
		end
	end
	local anyStalled = false
	for peer, p in pairs(self.peers) do
		if p.state == "Refused" then
			if p.closeAt and t >= p.closeAt then
				p.closeAt = nil
				OnlineDisconnectPeer(self.slot, peer)
			end
		elseif p.state == "Handshake" then
			if t - (p.since or t) > self.t.HandshakeTimeoutMs then
				log(self, "peer %s: handshake timeout; still hosting", tostring(peer))
				OnlineDisconnectPeer(self.slot, peer)
				p.state = "Refused"
			end
		elseif p.state == "Connected" then
			local silent = t - (p.lastRecv or t)
			if (self.t.PeerTimeoutMs or 0) > 0 and silent > self.t.PeerTimeoutMs then
				OnlineDisconnectPeer(self.slot, peer)
				HostPeerGone(self, peer, string.format("lost (heartbeat timeout: no message for %d s)", math.floor(silent / 1000)), true)
			elseif silent > self.t.PeerStallMs and not p.stalled then
				p.stalled = true
				log(self, "player %s stalled: no message for %d ms (its game window may be in the background); still "
					.. "connected", tostring(p.playerId), silent)
				UpdatePlayerState(self, p)
			end
			if p.stalled then anyStalled = true end
		end
	end
	if self.state == S.Handshake then
		local waiting = false
		for _, p in pairs(self.peers) do
			if p.state == "Handshake" then waiting = true end
		end
		if not waiting and CountConnected(self) == 0 then self:SetState(S.Hosting) end
	end
	if self.state == S.Connected then
		if anyStalled ~= self.peerStalled then self.peerStalled = anyStalled end
		if t - self.lastHeartbeat >= self.t.HeartbeatIntervalMs then
			self.lastHeartbeat = t
			-- 0.6.0: g = 1 while the host plays a save, 0 at its main menu (nil: not known yet)
			local g = nil
			if self.inGame ~= nil then g = self.inGame and 1 or 0 end
			OnlineSend(MSG.Heartbeat, false, { p = Session.HOST_ID, ms = t, g = g }, self.slot)
		end
	end
end

local function GuestTick(self, t)
	local S = Session.State
	local silentBefore = t - self.lastRecv
	for _, e in ipairs(OnlinePoll(self.slot)) do
		if e.kind == "connected" then
			self.lastRecv = t
			if self.state == S.Connecting then
				self.peer = e.peer
				OnlineSend(MSG.Hello, true, {
					protocol = self.info.protocol, mod = self.legacyMod or self.info.mod, build = self.info.build,
					variant = self.info.variant, name = self.name, modReal = self.legacyMod and self.info.mod or nil,
				}, self.slot)
				self:SetState(S.Handshake)
			end
		elseif e.kind == "disconnected" then
			if self.state == S.Connected then
				self:SetState(S.Lost, self.hostBye and ("peer left: " .. self.hostBye) or "peer disconnected")
				local removed = self:RemotePlayerIds()
				self.players = {}
				PlayersChanged(self, {}, removed, "host gone")
			elseif self.state == S.Handshake then
				self:Fail("disconnected during handshake")
			end
		elseif e.kind == "msg" then
			self.lastRecv = t
			local msgType, data = e.msgType, e.data or {}
			if self.state == S.Handshake then
				self:HandleHandshake(msgType, data, e.peer)
			elseif self.state == S.Connected then
				if data.p ~= nil and data.p == self.localPlayerId then
					-- nobody speaks for us (the native slot check drops these already)
				elseif msgType == MSG.Heartbeat then
					if data.p == Session.HOST_ID then
						if data.g ~= nil then
							self.hostInGame, self.hostInGameAt = data.g == 1, t
						end
						if data.echo then
							self.rttMs = t - data.echo
						else
							OnlineSend(MSG.Heartbeat, false, { p = self.localPlayerId, echo = data.ms }, self.slot)
						end
					end
				elseif msgType == MSG.Bye then
					if data.p == Session.HOST_ID or data.p == nil then
						self.hostBye = tostring(data.reason)
						self:SetState(S.Lost, "peer left: " .. self.hostBye)
						local removed = self:RemotePlayerIds()
						self.players = {}
						PlayersChanged(self, {}, removed, "the host left")
					end
				elseif msgType == MSG.Roster then
					if data.p == Session.HOST_ID then GuestRoster(self, data) end
				elseif self.onMessage then
					local ok, err = pcall(self.onMessage, self, msgType, data, e.peer)
					if not ok then log(self, "onMessage(%s) error: %s", tostring(msgType), tostring(err)) end
				end
			end
		end
	end

	-- transport-level failures
	local ts, terr = OnlineState(self.slot)
	if self.state == S.Connecting then
		if ts == "disconnected" or ts == "failed" then
			self:Fail("could not connect: " .. tostring(terr or ts))
		elseif t - self.stateSince > (self.connectTimeoutMs or self.t.ConnectTimeoutMs) then
			self:Fail("connect timeout")
		end
	elseif self.state == S.Handshake then
		if t - self.stateSince > self.t.HandshakeTimeoutMs then
			self:Fail("handshake timeout (no Welcome from host)")
		end
	elseif self.state == S.Connected then
		local silent = t - self.lastRecv
		if ts ~= "connected" then
			self:SetState(S.Lost, "transport " .. tostring(ts))
		elseif (self.t.PeerTimeoutMs or 0) > 0 and silent > self.t.PeerTimeoutMs then
			OnlineDisconnect(self.slot)
			self:SetState(S.Lost, string.format("heartbeat timeout (no message from the peer for %d s)",
				math.floor(silent / 1000)))
		else
			if silent > self.t.PeerStallMs then
				self:SetPeerStalled(true, silent)
			elseif self.peerStalled then
				self:SetPeerStalled(false, silentBefore)
			end
			if t - self.lastHeartbeat >= self.t.HeartbeatIntervalMs then
				self.lastHeartbeat = t
				OnlineSend(MSG.Heartbeat, false, { p = self.localPlayerId, ms = t }, self.slot)
			end
		end
	end
end

function Session:Tick()
	local t = now()

	-- Own pause first, before anything compares times (decision 8).
	if self.lastTickMs and t - self.lastTickMs > self.t.OwnPauseMs then
		self:CompensateOwnPause(t - self.lastTickMs)
	end
	self.lastTickMs = t

	if self.closeAt and t >= self.closeAt then
		self.closeAt = nil
		OnlineDisconnect(self.slot)
	end

	if self.offlineTest or self.state == Session.State.Idle then
		return
	end
	if self.role == "host" then
		HostTick(self, t)
	else
		if self.state == Session.State.Connecting then self.hostBye = nil end
		GuestTick(self, t)
	end
end

---------------------------------------------------------------- texts

-- Guest, still waiting for the Welcome after HandshakeHintMs (decision 8: the
-- host's game only answers while its window is in the foreground).
Session.HandshakeWaitText = "Reached the host, waiting for its answer... The host's game window may be in the "
	.. "background: the host should click on the Hades window."

-- One line per player for the Online page: "2 Anna - you", "1 Bob (host) - stalled".
function Session:PlayersText()
	local lines = {}
	for id = 1, Session.MAX_PLAYERS do
		local p = self.players[id]
		if p then
			local tags = {}
			if p.host then tags[#tags + 1] = "host" end
			if id == self.localPlayerId then tags[#tags + 1] = "you" end
			-- 0.4.1: short lines, the state only when it is not "connected" (the
			-- page's text box broke "1  Anna (host) - connected" into two lines
			-- drawn over the others)
			local st = p.state == "stalled" and "not responding" or p.state
			lines[#lines + 1] = string.format("%d %s%s%s", id, Session.DisplayName(p),
				#tags > 0 and (" (" .. table.concat(tags, ", ") .. ")") or "",
				(st and st ~= "connected") and (": " .. st) or "")
		end
	end
	return table.concat(lines, "\n")
end

-- Host: how players can reach this host (one short line). 0.5.0: the composite
-- transport tells whether Steam and/or IP listen.
function Session:HostReachText()
	local port = tostring(self.port)
	local ti = type(OnlineTransportInfo) == "function" and OnlineTransportInfo(self.slot) or nil
	if ti and ti.kind == "composite" then
		local steam = ti.steam and ti.steam.hosting
		local ip = ti.enet and ti.enet.hosting
		if steam and ip then return "Join via Steam or IP (UDP " .. port .. ")." end
		if steam then return "Join via Steam (IP join is off)." end
		if ip and Session.LoopbackBind(self) then return "Waiting for players (UDP " .. port .. ")..." end
		if ip then return "No Steam: IP join only (UDP " .. port .. ")." end
	end
	return "Waiting for players (UDP " .. port .. ")..."
end

function Session.LoopbackBind(self)
	return self.bindAddr == "127.0.0.1"
end

-- One line for the menu.
function Session:StatusText()
	local S = Session.State
	local st = self.state
	if st == S.Idle then return "Not connected." end
	if st == S.Hosting then
		-- two short lines: a line that wraps is drawn over the first one in this text box
		local text = string.format("Hosting (0 guests)%s.\n%s",
			self.lastLeft and (": last player " .. (self.lastLeft:match("^left") and "left" or "lost"))
				or ", up to " .. Session.MAX_PLAYERS .. " players",
			self:HostReachText())
		if self.lastRefusal then
			text = text .. " A player was refused: " .. Session.RefusalText(self.lastRefusal, self.info)
		end
		return text
	end
	if st == S.Connecting then
		if Session.IsSteamAddress(self.address) then return "Connecting to the host through Steam..." end
		return string.format("Connecting to %s:%s ...", tostring(self.address), tostring(self.port))
	end
	if st == S.Handshake then
		if self.role == "guest" and now() - self.stateSince > self.t.HandshakeHintMs then
			return Session.HandshakeWaitText
		end
		return "Connected, checking versions (handshake)..."
	end
	if st == S.Connected then
		if self.offlineTest then return "Offline test (no peer): the puppet is driven locally." end
		if self.role == "host" then
			local text = string.format("Hosting: %d of %d players.%s", self:PlayerCount(), Session.MAX_PLAYERS,
				self.peerStalled and " A player is not responding: its game window may be in the background." or "")
			if self.lastRefusal then
				text = text .. " A player was refused: " .. Session.RefusalText(self.lastRefusal, self.info)
			end
			return text
		end
		return string.format("Connected as player %s (%s). Host: mod %s, %s.%s%s", tostring(self.localPlayerId),
			tostring(self.role), tostring(self.remoteInfo and self.remoteInfo.mod), tostring(self.remoteInfo and self.remoteInfo.variant),
			self.rttMs and string.format(" RTT %d ms.", self.rttMs) or "",
			self.peerStalled and " The host is not responding: its game window may be in the background." or "")
	end
	if st == S.Lost then
		local err = tostring(self.error)
		local left = err:match("^peer left: (.*)$")
		if self.role == "host" then
			return (left and ("The last player left (" .. left .. ")") or ("Connection lost: " .. err))
				.. (OnlineState(self.slot) == "listening" and ". Players can join again." or "")
		end
		if left then
			return "The host left the session\n(" .. left .. ").\nPress Back, then Join again\nwhen the host is back."
		end
		if self.role == "guest" then
			return "The connection to the host was lost\n(" .. err .. ").\nPress Back, then Join again."
		end
		return "Connection lost: " .. err
	end
	if st == S.Error then return Session.ErrorText(self.error, self.address, self.port, self.info) end
	return tostring(st)
end

-- Why the host refused a peer, in words (host page).
function Session.RefusalText(reason, info)
	reason = tostring(reason)
	if reason:find("session full", 1, true) then
		return string.format("the session is full (%d players).", Session.MAX_PLAYERS)
	end
	if reason:find("mismatch", 1, true) then
		return string.format("version mismatch: %s. Everyone needs the same Hades Online (this PC: %s) and Hades version.",
			reason, tostring(info and info.mod or "?"))
	end
	return reason
end

-- The usual failures in words a player can act on (shown on the Online page).
-- The raw reason stays in HadesOnline.log ("[session] ... -> Error (...)").
function Session.ErrorText(err, address, port, info)
	err = tostring(err)
	if Session.IsSteamAddress(address) then
		local why = err:match("Steam not available: (.*)$")
		if why then
			return "Error: no Steam on this PC.\nStart Hades from Steam; IP join works."
		end
		if err:find("connect timeout", 1, true) or err:find("could not connect", 1, true)
			or err:find("cannot connect", 1, true) then
			return "Error: host not reachable via Steam.\nStill hosting? Both online in Steam?"
		end
		if err:find("handshake timeout", 1, true) then
			return "Error: no answer from the host.\nThe host should click its window."
		end
		address = "the host"
	end
	local target = string.format("%s:%s", tostring(address), tostring(port))
	local mine = info and info.mod or "?"
	-- 0.6.0: every text fits the page's status box (4 lines of about 38 characters,
	-- Menu.FitStatus); the raw reason is in HadesOnline.log.
	if err:find("connect timeout", 1, true) or err:find("could not connect", 1, true) then
		return string.format("Error: no answer from the host at %s.\nCheck: Host pressed, Join.Address,\nthe host's firewall "
			.. "(UDP %s).", target, tostring(port))
	end
	if err:find("session full", 1, true) then
		return string.format("Error: the session is full (%d players).\nJoin again when a player has left.",
			Session.MAX_PLAYERS)
	end
	if err:find("mismatch", 1, true) then
		local side = err:find("host rejected us", 1, true) and "the host refused us"
			or err:find("rejected peer", 1, true) and "a player was refused"
			or "the host is incompatible"
		local detail = err:match("(%a[%a ]*mismatch %b())") or err
		local kind, ours, peer = detail:match("^(%a[%a ]-) mismatch %(ours ([^,]+), peer ([^)]+)%)")
		local short = kind == "protocol" and ("protocol " .. ours .. " vs " .. peer) or kind or detail
		return string.format("Error: %s:\nversion mismatch (%s).\nSame Hades Online (here %s) and\nHades version on "
			.. "every PC.", side, short, mine)
	end
	if err:find("host rejected us", 1, true) then
		return "Error: the host refused the connection\n(" .. err:gsub("^host rejected us: ", "") .. ")."
	end
	if err:find("rejected peer", 1, true) then
		return "Error: a player was refused\n(" .. err:gsub("^rejected peer: ", "") .. ").\nPress Host to wait again."
	end
	if err:find("handshake timeout", 1, true) then
		return string.format("Error: %s did not answer as a host\n(handshake timeout). Host pressed?\nIts Hades window in "
			.. "front?", target)
	end
	if err:find("cannot host", 1, true) then
		return "Error: cannot host on UDP " .. tostring(port or "?") .. ".\nAnother program may use the port:\nchange "
			.. "Host.Port in config.lua."
	end
	return "Error: " .. err
end

return Session
