--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Session state machine (DESIGN.md section 4 and 6.1 decision 6).
--
--   Idle --Host()--> Hosting --peer connects--> Handshake --Hello ok--> Connected
--   Idle --Join()--> Connecting --connected--> Handshake --Welcome ok--> Connected
--   Connected --transport disconnected / peer sent Bye--> Lost
--   Lost (host) --a guest connects again--> Handshake  (the host's transport keeps listening)
--   any --version mismatch / timeout / transport failure--> Error
--   any --Leave()--> Idle
--
-- Liveness (DESIGN.md 6.1 decisions 8 and 10). A Hades window in the background
-- stops the game's main loop (no Lua tick), while our network thread and ENet
-- keep running. So, in Connected:
--   * no Lua message from the peer for PeerStallMs -> "peer stalled" (soft:
--     the session stays Connected, self.peerStalled = true, logged once on
--     enter and once on resume, onPeerStall callback);
--   * Lost only when the transport disconnects (ENet's own timeout on the
--     network thread catches a dead peer) or the peer says Bye. Silence alone
--     never ends the session: PeerTimeoutMs = 0 (default, config.lua
--     Session.PeerTimeoutMs) = no limit; a non-zero value restores the old
--     behaviour (no Lua message for that long -> Lost);
--   * our own main-loop pause (gap between two Tick calls > OwnPauseMs) is not
--     the peer's silence: lastRecv (and stateSince) move forward by the gap.
-- The guest waits HandshakeTimeoutMs for the Welcome; the host answers a Hello
-- whenever its loop runs again (connect + Hello are handled in one poll).
--
-- The transport (and so the connection) lives natively in HadesOnline.dll and
-- survives the game recreating its Lua state when a save is loaded. The Lua side
-- of the session is saved with OnlineStash on every change and restored with
-- Session.Restore() in the new Lua state.
--
-- Pure Lua 5.2 + the Online* functions: the same file runs in the game (loaded
-- with ModRequire) and in net_selftest.exe (two sessions in one process, on
-- test transport slots).
--
-- Network player ids: host = 1, guest = 2 (assigned by the host in Welcome).
--

local Session = {}
Session.__index = Session

-- 2: input frames carry the owner's facing (native wire version 2, DESIGN.md 6.1
-- decision 7); a version-1 peer is rejected at the handshake.
-- 3: the host's save is the only save (decision 9): SaveRequest / SaveOffer /
-- SaveChunk / SaveResult; the guest has no save-slot screen. Older peers are
-- rejected at the handshake.
Session.PROTOCOL_VERSION = 3

Session.State = {
	Idle = "Idle",
	Hosting = "Hosting",       -- listening, waiting for a peer
	Connecting = "Connecting", -- guest: transport connecting
	Handshake = "Handshake",   -- transport up, Hello/Welcome in flight
	Connected = "Connected",
	Lost = "Lost",             -- was connected, peer gone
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
	-- No Lua message from the peer for this long = "peer stalled" (soft state:
	-- its window is in the background, it loads a save, ...).
	PeerStallMs = 3000,
	-- No Lua message for this long = Lost; 0 = never (decision 10, the default:
	-- while the transport is connected the peer is only "stalled"). ENet's own
	-- timeout (on the network thread, independent of the main loop) catches dead
	-- peers. config.lua Session.PeerTimeoutMs overrides it.
	PeerTimeoutMs = 0,
	OwnPauseMs = 2000,          -- a gap between two of our own ticks longer than this is our pause
	RejectCloseDelayMs = 300,   -- let the Reject message leave before closing
}

local MSG = {
	Hello = "Hello", Welcome = "Welcome", Reject = "Reject", Heartbeat = "Heartbeat", Bye = "Bye",
}
Session.Messages = MSG

local STASH_KEY = "HadesOnline.Session"

local function now()
	return OnlineTimeMs()
end

local function log(self, fmt, ...)
	OnlineLog(string.format("[session%s] " .. fmt, self.tag ~= "" and (" " .. self.tag) or "", ...))
end

-- opts: { slot = 1, tag = "", info = {protocol, mod, build, variant}, timeouts = {...},
--         stashKey = string|false, onMessage = fn(session, msgType, data, peer),
--         onStateChanged = fn(session, old, new), onPeerStall = fn(session, stalled, silentMs),
--         testSilent = bool }
function Session.new(opts)
	opts = opts or {}
	local self = setmetatable({}, Session)
	self.slot = opts.slot or 1
	self.tag = opts.tag or ""
	self.info = opts.info or Session.LocalInfo()
	self.t = {}
	for k, v in pairs(Session.Defaults) do self.t[k] = v end
	for k, v in pairs(opts.timeouts or {}) do self.t[k] = v end
	self.stashKey = opts.stashKey
	if self.stashKey == nil then self.stashKey = STASH_KEY end
	self.onMessage = opts.onMessage
	self.onStateChanged = opts.onStateChanged
	self.onPeerStall = opts.onPeerStall
	self.testSilent = opts.testSilent -- test only: host never answers Hello
	self.peerStalled = false
	self.lastTickMs = nil
	self.ownPauses = 0
	self.state = Session.State.Idle
	self.stateSince = now()
	self.error = nil
	self.role = nil
	self.peer = nil
	self.localPlayerId = nil
	self.remotePlayerId = nil
	self.remoteInfo = nil
	self.lastRecv = 0
	self.lastHeartbeat = 0
	self.rttMs = nil
	self.closeAt = nil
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
	if remoteInfo.mod ~= localInfo.mod then
		return string.format("mod version mismatch (ours %s, peer %s)", tostring(localInfo.mod), tostring(remoteInfo.mod))
	end
	if remoteInfo.build ~= localInfo.build then
		return string.format("game build mismatch (ours %s, peer %s)", tostring(localInfo.build), tostring(remoteInfo.build))
	end
	-- The renderer (DirectX / Vulkan) may differ between the two PCs.
	return nil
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
	OnlineStash(self.stashKey, {
		state = self.state, error = self.error, role = self.role, peer = self.peer,
		localPlayerId = self.localPlayerId, remotePlayerId = self.remotePlayerId,
		remoteInfo = self.remoteInfo, slot = self.slot, offlineTest = self.offlineTest,
	})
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
	self.remotePlayerId = s.remotePlayerId
	self.remoteInfo = s.remoteInfo
	self.offlineTest = s.offlineTest or false
	self.stateSince = now()
	self.lastRecv = now()
	self.lastHeartbeat = 0
	local transport = OnlineState(self.slot)
	log(self, "restored: state %s, role %s, player %s, transport %s", tostring(self.state), tostring(self.role),
		tostring(self.localPlayerId), tostring(transport))
	-- An offline test (demo/echo) has no transport: it stays Connected.
	if (self.state == Session.State.Connected or self.state == Session.State.Handshake) and transport ~= "connected"
		and not self.offlineTest then
		self:SetState(Session.State.Lost, "connection lost while loading")
	end
	return true
end

---------------------------------------------------------------- commands

function Session:Host(port, bindAddr)
	-- DESIGN.md 6.1 decision 11 (0.3.1): Host while already hosting (waiting, a
	-- guest in the handshake, or connected) does nothing; 0.3.0 restarted the host
	-- on every press ("Hosting -> Idle -> Hosting" a dozen times in 4 s).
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
	self.localPlayerId = 1
	self.remotePlayerId = 2
	self.port = port
	self:SetState(Session.State.Hosting)
	return true
end

function Session:Join(addr, port)
	self:Leave("re-join")
	local ok, err = OnlineConnect(addr, port, self.slot)
	if not ok then
		self:SetState(Session.State.Error, "cannot connect to " .. tostring(addr) .. ":" .. tostring(port) .. ": " .. tostring(err))
		return false
	end
	self.role = "guest"
	self.localPlayerId = nil
	self.remotePlayerId = 1
	self.address = addr
	self.port = port
	self:SetState(Session.State.Connecting)
	return true
end

-- Offline test (demo/echo switch files): no peer; the puppet is driven locally.
function Session:StartOfflineTest()
	self:Leave("offline test")
	self.offlineTest = true
	self.role = "offline"
	self.localPlayerId = 1
	self.remotePlayerId = 2
	self:SetState(Session.State.Connected)
end

function Session:Leave(reason)
	if self.state ~= Session.State.Idle or OnlineState(self.slot) ~= "idle" then
		if self.state == Session.State.Connected and not self.offlineTest then
			OnlineSend(MSG.Bye, true, { p = self.localPlayerId, reason = reason or "leave" }, self.slot)
			OnlineSleep(20) -- let the Bye leave before the graceful disconnect
		end
		OnlineDisconnect(self.slot)
	end
	self.offlineTest = false
	self.peer = nil
	self.remoteInfo = nil
	self.closeAt = nil
	self.rttMs = nil
	if self.state ~= Session.State.Idle then
		self:SetState(Session.State.Idle)
	end
end

function Session:Send(msgType, data, reliable)
	if self.state ~= Session.State.Connected or self.offlineTest then
		return false, "not connected"
	end
	data = data or {}
	data.p = data.p or self.localPlayerId
	return OnlineSend(msgType, reliable and true or false, data, self.slot)
end

---------------------------------------------------------------- tick

function Session:Fail(reason)
	OnlineDisconnect(self.slot)
	self:SetState(Session.State.Error, reason)
end

function Session:HandleHandshake(msgType, data, peer)
	local S = Session.State
	if self.role == "host" and msgType == MSG.Hello then
		if self.testSilent then return end
		self.peer = peer
		local reason = Session.CheckCompatible(self.info, data)
		if reason then
			OnlineSend(MSG.Reject, true, { p = 1, reason = reason, info = self.info }, self.slot)
			self.closeAt = now() + self.t.RejectCloseDelayMs
			self:SetState(S.Error, "rejected peer: " .. reason)
			return
		end
		self.remoteInfo = data
		OnlineSend(MSG.Welcome, true, { p = 1, playerId = 2, info = self.info }, self.slot)
		self:SetState(S.Connected)
	elseif self.role == "guest" and msgType == MSG.Welcome then
		local reason = Session.CheckCompatible(self.info, data.info)
		if reason then
			self:Fail("host is incompatible: " .. reason)
			return
		end
		self.peer = peer
		self.remoteInfo = data.info
		self.localPlayerId = data.playerId or 2
		self:SetState(S.Connected)
	elseif self.role == "guest" and msgType == MSG.Reject then
		self:Fail("host rejected us: " .. tostring(data and data.reason))
	end
end

-- Our own main loop did not run for gapMs (window in the background, loading,
-- debugger, ...): that time is not the peer's silence, and it does not count
-- towards our own connect/handshake timeouts either.
function Session:CompensateOwnPause(gapMs)
	self.ownPauses = self.ownPauses + 1
	if self.lastRecv > 0 then self.lastRecv = self.lastRecv + gapMs end
	if self.stateSince then self.stateSince = self.stateSince + gapMs end
	log(self, "own main loop paused for %d ms (state %s): not counted as the peer's silence", gapMs, tostring(self.state))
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

function Session:Tick()
	local S = Session.State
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

	if self.offlineTest then
		return
	end

	local silentBefore = t - self.lastRecv
	for _, e in ipairs(OnlinePoll(self.slot)) do
		if e.kind == "connected" then
			self.lastRecv = t
			if self.state == S.Connecting and self.role == "guest" then
				self.peer = e.peer
				OnlineSend(MSG.Hello, true, {
					protocol = self.info.protocol, mod = self.info.mod, build = self.info.build, variant = self.info.variant,
				}, self.slot)
				self:SetState(S.Handshake)
			elseif (self.state == S.Hosting or self.state == S.Lost) and self.role == "host" then
				-- Lost: the guest comes back (or a new one joins) while the host plays;
				-- the host's transport kept listening.
				if self.state == S.Lost then log(self, "a guest connects again after: %s", tostring(self.error)) end
				self.peer = e.peer
				self:SetState(S.Handshake)
			end
		elseif e.kind == "disconnected" then
			if self.state == S.Connected then
				self:SetState(S.Lost, "peer disconnected")
			elseif self.state == S.Handshake then
				if self.role == "host" then
					self:SetState(S.Hosting) -- keep listening for another attempt
				else
					self:Fail("disconnected during handshake")
				end
			end
		elseif e.kind == "msg" then
			self.lastRecv = t
			local msgType, data = e.msgType, e.data or {}
			if self.state == S.Handshake then
				self:HandleHandshake(msgType, data, e.peer)
			elseif self.state == S.Connected then
				if msgType == MSG.Heartbeat then
					if data.echo then
						self.rttMs = t - data.echo
					else
						OnlineSend(MSG.Heartbeat, false, { p = self.localPlayerId, echo = data.ms }, self.slot)
					end
				elseif msgType == MSG.Bye then
					self:SetState(S.Lost, "peer left: " .. tostring(data.reason))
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
		elseif t - self.stateSince > self.t.ConnectTimeoutMs then
			self:Fail("connect timeout")
		end
	elseif self.state == S.Handshake then
		if t - self.stateSince > self.t.HandshakeTimeoutMs then
			if self.role == "host" then
				log(self, "handshake timeout; still hosting")
				self:SetState(S.Hosting)
				self.stateSince = t
			else
				self:Fail("handshake timeout (no Welcome from host)")
			end
		end
	elseif self.state == S.Hosting then
		if ts == "failed" then self:Fail("host socket failed: " .. tostring(terr)) end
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

-- Guest, still waiting for the Welcome after HandshakeHintMs (decision 8: the
-- host's game only answers while its window is in the foreground).
Session.HandshakeWaitText = "Reached the host, waiting for its answer... The host's game window may be in the "
	.. "background: the host should click on the Hades window."

-- One line for the menu.
function Session:StatusText()
	local S = Session.State
	local st = self.state
	if st == S.Idle then return "Not connected." end
	if st == S.Hosting then return string.format("Hosting on UDP port %s: waiting for peer...", tostring(self.port)) end
	if st == S.Connecting then return string.format("Connecting to %s:%s ...", tostring(self.address), tostring(self.port)) end
	if st == S.Handshake then
		if self.role == "guest" and now() - self.stateSince > self.t.HandshakeHintMs then
			return Session.HandshakeWaitText
		end
		return "Connected, checking versions (handshake)..."
	end
	if st == S.Connected then
		if self.offlineTest then return "Offline test (no peer): the puppet is driven locally." end
		return string.format("Connected as player %s (%s). Peer: mod %s, %s.%s%s", tostring(self.localPlayerId),
			tostring(self.role), tostring(self.remoteInfo and self.remoteInfo.mod), tostring(self.remoteInfo and self.remoteInfo.variant),
			self.rttMs and string.format(" RTT %d ms.", self.rttMs) or "",
			self.peerStalled and " The peer is not responding: its game window may be in the background." or "")
	end
	if st == S.Lost then
		return "Connection lost: " .. tostring(self.error)
			.. (self.role == "host" and OnlineState(self.slot) == "listening" and ". The guest can join again." or "")
	end
	if st == S.Error then return Session.ErrorText(self.error, self.address, self.port, self.info) end
	return tostring(st)
end

-- The usual failures in words a player can act on (shown on the Online page).
-- The raw reason stays in HadesOnline.log ("[session] ... -> Error (...)").
function Session.ErrorText(err, address, port, info)
	err = tostring(err)
	local target = string.format("%s:%s", tostring(address), tostring(port))
	local mine = info and info.mod or "?"
	if err:find("connect timeout", 1, true) or err:find("could not connect", 1, true) then
		return string.format("Error: no answer from the host at %s. Check: host pressed Host, Join.Address in "
			.. "config.lua, host's firewall allows Hades (UDP %s).", target, tostring(port))
	end
	if err:find("mismatch", 1, true) then
		local side = err:find("host rejected us", 1, true) and "the host refused us"
			or err:find("rejected peer", 1, true) and "a player was refused"
			or "the host is incompatible"
		local detail = err:match("(%a[%a ]*mismatch %b())") or err
		return string.format("Error: %s, version mismatch: %s. Use the same Hades Online (this PC: %s) and Hades "
			.. "version on both PCs.%s", side, detail, mine,
			err:find("rejected peer", 1, true) and " Press Host to wait again." or "")
	end
	if err:find("host rejected us", 1, true) then
		return "Error: the host refused the connection (" .. err:gsub("^host rejected us: ", "") .. ")."
	end
	if err:find("rejected peer", 1, true) then
		return "Error: a player was refused (" .. err:gsub("^rejected peer: ", "") .. "). Press Host to wait again."
	end
	if err:find("handshake timeout", 1, true) then
		return string.format("Error: reached %s, but it did not answer as a Hades Online host (handshake timeout). "
			.. "Is the host on the Online page with Host pressed, and its Hades window in the foreground?", target)
	end
	if err:find("cannot host", 1, true) then
		return "Error: " .. err .. ". Another program may be using the port; change Host.Port in config.lua."
	end
	return "Error: " .. err
end

return Session
