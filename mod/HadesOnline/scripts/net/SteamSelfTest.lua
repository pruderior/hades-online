--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Dev switch steamtest.flag (deploy.ps1 -SteamTest): the Steam layer tested on
-- one PC with one Steam account, at the main menu (no save is opened):
--   1. Steam API: available, persona, app id, overlay enabled;
--   2. relay network access reaches "current";
--   3. a lobby: created (PRIVATE: the switch also writes lobbyprivate.flag),
--      data read back, member count 1, owner = us;
--   4. SteamTransport loopback in one process: transport slot 5 hosts (Steam +
--      ENet on 127.0.0.1), slot 6 connects to this account's own SteamID: both
--      directions reliable and unreliable, a save-sized reliable transfer
--      (Profile2.sav read only, chunked exactly as SaveShare sends it),
--      DisconnectPeer, reconnect, Close; then the lobby-member gate forced to
--      fail must refuse the connection;
--   5. (invite=1) the overlay's invite dialog: OnlineSteamInvite, the game's
--      SteamAPI_RunCallbacks delivers GameOverlayActivated_t; whoever runs the
--      test closes the overlay with ESC (nobody is invited);
--   6. the lobby is left and the state read back.
-- Every step logs "[steamtest] PASS|FAIL <step>: ..." and the end
-- "[steamtest] RESULT: PASS|FAIL (n passed, m failed)". Never invites anyone,
-- never sets rich presence (private lobby), logs only this account's own data.
--

local Online = ModRequire "Online.lua"

local T = {}

local flag = OnlineFlag("steamtest")

-- steamtest.flag "pendingjoin=<lobby id>@<s>": <s> seconds after the first map of
-- this Lua state loaded, a join request arrives as if a friend's invitation was
-- accepted (OnlineSteamDevPendingJoin): tests the hint in an own save and the
-- "already in a session" rule without a second Steam account.
local pjLobby, pjAt = (flag or ""):match("pendingjoin=(%d*)@(%d+)")
if pjAt then
	local loadedAt, fired = nil, false
	Online.Deferred.WhenDefined("steam test pending join", { "OnAnyLoad" }, function()
		OnAnyLoad { function() loadedAt = loadedAt or OnlineTimeMs() end }
	end)
	Online.Ticker.Add("steam test pending join", function()
		if fired or not loadedAt or OnlineTimeMs() - loadedAt < tonumber(pjAt) * 1000 then return end
		fired = true
		OnlineLog("[steamtest] dev: a join request (source 'invite') arrives now")
		OnlineSteamDevPendingJoin(pjLobby, "invite")
	end)
end

if not flag or not flag:find("selftest=1", 1, true) then
	return T
end
local wantInvite = flag:find("invite=1", 1, true) ~= nil

local HOST, CLIENT = 5, 6
local passed, failed = 0, 0
local st = { step = "wait", at = 0 }
local results = {}

local function log(fmt, ...)
	OnlineLog("[steamtest] " .. string.format(fmt, ...))
end

local function check(ok, name, detail)
	if ok then passed = passed + 1 else failed = failed + 1 end
	log("%s %s: %s", ok and "PASS" or "FAIL", name, tostring(detail))
	results[#results + 1] = name
	return ok
end

local function now() return OnlineTimeMs() end

local function goto_(step, delay)
	st.step = step
	st.at = now() + (delay or 0)
	st.since = now()
end

local function poll(slot, into)
	for _, e in ipairs(OnlinePoll(slot)) do into[#into + 1] = e end
end

local function info() return OnlineSteamInfo() end

local ev = { [HOST] = {}, [CLIENT] = {} }
local function clearEv() ev[HOST], ev[CLIENT] = {}, {} end
local function find(slot, kind, fn)
	for i, e in ipairs(ev[slot]) do
		if e.kind == kind and (not fn or fn(e)) then return e, i end
	end
end
local function count(slot, kind, fn)
	local n = 0
	for _, e in ipairs(ev[slot]) do
		if e.kind == kind and (not fn or fn(e)) then n = n + 1 end
	end
	return n
end

local function Tick()
	if st.step == "done" then return end
	poll(HOST, ev[HOST])
	poll(CLIENT, ev[CLIENT])
	local t = now()
	if t < st.at then return end
	local si = info()

	if st.step == "wait" then
		log("starting (invite step: %s)", wantInvite and "yes" or "no")
		goto_("api")
	elseif st.step == "api" and not si.available and t - st.since < 20000 then
		-- Steam may finish initialising after the main menu
	elseif st.step == "api" then
		local tail = tostring(si.steamId):sub(-4)
		if not check(si.available, "steam api", string.format("available=%s why='%s' persona='%s' steamId=...%s app=%s "
			.. "overlayEnabled=%s privateLobby=%s", tostring(si.available), tostring(si.why), tostring(si.persona), tail,
			tostring(si.appId), tostring(si.overlayEnabled), tostring(si.privateLobby))) then
			goto_("finish")
			return
		end
		check(si.privateLobby, "private lobbies", "lobbyprivate.flag active: " .. tostring(si.privateLobby))
		goto_("relay")
	elseif st.step == "relay" then
		if si.relay == "current" then
			check(true, "relay network", string.format("current after %d ms", t - st.since))
			if not si.privateLobby then
				check(false, "lobby", "not created: lobbies would not be private")
				goto_("finish")
				return
			end
			local ok, err = OnlineSteamCreateLobby(5)
			if not ok then check(false, "create lobby", err) goto_("finish") return end
			goto_("lobby")
		elseif t - st.since > 30000 then
			check(false, "relay network", "still " .. tostring(si.relay) .. " after 30 s")
			goto_("finish")
		end
	elseif st.step == "lobby" then
		local lb = si.lobby
		if lb.state == "in" then
			check(lb.isOwner and lb.members == 1 and lb.ver == OnlineModVersion() and lb.proto == "5"
				and lb.host == si.steamId, "lobby created and data read back",
				string.format("after %d ms: id %s, owner us %s, members %d, ho_ver %s, ho_proto %s, ho_host = own id %s, "
					.. "joinable %s", t - st.since, lb.id, tostring(lb.isOwner), lb.members, lb.ver, lb.proto,
					tostring(lb.host == si.steamId), tostring(lb.joinable)))
			-- 4. loopback transport
			local ok, err = OnlineHost(27031, HOST, "127.0.0.1", true)
			local ti = OnlineTransportInfo(HOST)
			check(ok and ti.steam and ti.steam.hosting, "steam listen socket",
				string.format("OnlineHost(slot %d, steam) %s %s; steam child %s", HOST, tostring(ok), tostring(err),
					ti.steam and ti.steam.state or "?"))
			clearEv()
			local ok2, err2 = OnlineConnect("steam:" .. si.steamId, nil, CLIENT)
			check(ok2, "connect to own SteamID", tostring(ok2) .. " " .. tostring(err2))
			goto_("connect")
		elseif lb.state == "failed" or t - st.since > 20000 then
			check(false, "lobby created", tostring(lb.state) .. " " .. tostring(lb.error))
			goto_("finish")
		end
	elseif st.step == "connect" then
		local hc = find(HOST, "connected")
		local cc = find(CLIENT, "connected")
		if hc and cc then
			check(true, "self-connection (loopback through Steam)", string.format("both sides connected after %d ms (host "
				.. "peer %s child %s)", t - st.since, tostring(hc.peer), tostring(OnlineTransportInfo(HOST).peers
				and "steam" or "?")))
			st.hostPeer = hc.peer
			clearEv()
			for i = 1, 20 do
				OnlineSend("T", true, { n = i, from = "client" }, CLIENT)
				OnlineSend("T", true, { n = i, from = "host" }, HOST, st.hostPeer)
			end
			for i = 1, 200 do
				OnlineSend("U", false, { n = i, from = "client" }, CLIENT)
				OnlineSend("U", false, { n = i, from = "host" }, HOST, st.hostPeer)
			end
			goto_("exchange")
		elseif OnlineState(CLIENT) == "disconnected" or OnlineState(CLIENT) == "failed" then
			local _, e = OnlineState(CLIENT)
			check(false, "self-connection (loopback through Steam)", "client " .. OnlineState(CLIENT) .. ": " .. tostring(e)
				.. " - this Steam library does not connect an account to itself; the real connection is a two-PC test")
			goto_("invite")
		elseif t - st.since > 30000 then
			check(false, "self-connection (loopback through Steam)", string.format("not connected after 30 s: host %s, "
				.. "client %s", OnlineState(HOST), OnlineState(CLIENT)))
			goto_("invite")
		end
	elseif st.step == "exchange" then
		local isRel = function(e) return e.msgType == "T" end
		local isUnrel = function(e) return e.msgType == "U" end
		local hr, cr = count(HOST, "msg", isRel), count(CLIENT, "msg", isRel)
		if (hr >= 20 and cr >= 20) or t - st.since > 5000 then
			local inOrder = true
			local last = 0
			for _, e in ipairs(ev[HOST]) do
				if e.kind == "msg" and e.msgType == "T" then
					if e.data.n ~= last + 1 or e.channel ~= 0 then inOrder = false end
					last = e.data.n
				end
			end
			local hu, cu = count(HOST, "msg", isUnrel), count(CLIENT, "msg", isUnrel)
			local unrelCh = true
			for _, e in ipairs(ev[HOST]) do if e.kind == "msg" and e.msgType == "U" and e.channel ~= 1 then unrelCh = false end end
			check(hr == 20 and cr == 20 and inOrder, "reliable both directions",
				string.format("host got %d/20, client got %d/20, in order on channel 0: %s", hr, cr, tostring(inOrder)))
			check(hu > 0 and cu > 0 and unrelCh, "unreliable both directions",
				string.format("host got %d/200, client got %d/200 (unreliable may drop), channel 1: %s", hu, cu,
					tostring(unrelCh)))
			clearEv()
			OnlineSaveReset(CLIENT)
			local res, err = OnlineSaveSendFile(HOST, "Profile2.sav", "steam self-test", true, st.hostPeer)
			if not res then
				check(false, "save-sized transfer", "send: " .. tostring(err))
				goto_("disconnectpeer")
			else
				st.sent = res
				log("sending %s: %d bytes in %d messages (%d chunks), SHA-256 %s", res.source, res.size, res.messages,
					res.chunks, res.sha256)
				goto_("transfer")
			end
		end
	elseif st.step == "transfer" then
		for i, e in ipairs(ev[CLIENT]) do
			if e.kind == "msg" and (e.msgType == "SaveOffer" or e.msgType == "SaveChunk") then
				local r = OnlineSaveReceive(CLIENT, e.msgType, e.data)
				e.kind = "used"
				if r and r.state == "complete" then
					check(r.sha256 == st.sent.sha256 and r.size == st.sent.size, "save-sized reliable transfer",
						string.format("%d bytes in %d ms, SHA-256 matches: %s", r.size, t - st.since,
							tostring(r.sha256 == st.sent.sha256)))
					OnlineSaveReset(CLIENT)
					goto_("disconnectpeer")
					return
				elseif r and r.state == "failed" then
					check(false, "save-sized reliable transfer", tostring(r.error))
					goto_("disconnectpeer")
					return
				end
			end
		end
		if t - st.since > 30000 then
			check(false, "save-sized reliable transfer", "not complete after 30 s")
			goto_("disconnectpeer")
		end
	elseif st.step == "disconnectpeer" then
		clearEv()
		local ok = OnlineDisconnectPeer(HOST, st.hostPeer)
		log("DisconnectPeer(host peer %s) -> %s", tostring(st.hostPeer), tostring(ok))
		goto_("disconnectwait")
	elseif st.step == "disconnectwait" then
		local hd, cd = find(HOST, "disconnected"), find(CLIENT, "disconnected")
		if (hd and cd) or t - st.since > 15000 then
			check(hd ~= nil and cd ~= nil, "DisconnectPeer", string.format("host saw disconnected: %s, client saw "
				.. "disconnected: %s, client transport %s after %d ms", tostring(hd ~= nil), tostring(cd ~= nil),
				OnlineState(CLIENT), t - st.since))
			OnlineDisconnect(CLIENT)
			clearEv()
			OnlineConnect("steam:" .. si.steamId, nil, CLIENT)
			goto_("reconnect")
		end
	elseif st.step == "reconnect" then
		local hc, cc = find(HOST, "connected"), find(CLIENT, "connected")
		if hc and cc then
			check(true, "reconnect", string.format("connected again after %d ms", t - st.since))
			clearEv()
			OnlineDisconnect(CLIENT) -- Close() of the client
			goto_("closewait")
		elseif t - st.since > 30000 then
			check(false, "reconnect", "not connected after 30 s")
			goto_("gate")
		end
	elseif st.step == "closewait" then
		local hd = find(HOST, "disconnected")
		if hd or t - st.since > 15000 then
			check(hd ~= nil and OnlineState(CLIENT) == "idle", "Close", string.format("client closed (state %s), host saw "
				.. "the peer disconnect: %s after %d ms", OnlineState(CLIENT), tostring(hd ~= nil), t - st.since))
			goto_("gate")
		end
	elseif st.step == "gate" then
		clearEv()
		OnlineSteamDevGate("deny")
		st.refusedBefore = si.refused
		OnlineConnect("steam:" .. si.steamId, nil, CLIENT)
		goto_("gatewait")
	elseif st.step == "gatewait" then
		local hc = find(HOST, "connected")
		local cs = OnlineState(CLIENT)
		if hc then
			check(false, "lobby-member gate refuses", "the host accepted the connection although the check was forced to fail")
			OnlineSteamDevGate("lobby")
			OnlineDisconnect(CLIENT)
			goto_("invite")
		elseif cs == "disconnected" or cs == "failed" or t - st.since > 20000 then
			local _, e = OnlineState(CLIENT)
			check(hc == nil and si.refused > (st.refusedBefore or 0), "lobby-member gate refuses",
				string.format("host refused %d connection(s) (no Connected event on the host); client %s (%s) after %d ms",
					si.refused - (st.refusedBefore or 0), cs, tostring(e), t - st.since))
			OnlineSteamDevGate("lobby")
			OnlineDisconnect(CLIENT)
			OnlineDisconnect(HOST)
			goto_("unreachable")
		end
	elseif st.step == "unreachable" then
		-- a guest session to a SteamID that does not listen: the page text
		OnlineDisconnect(CLIENT)
		OnlineDisconnect(HOST)
		local Session = ModRequire "Session.lua"
		st.guest = Session.new{ slot = CLIENT, tag = "steamtest guest", stashKey = false }
		st.guest:Join("steam:" .. si.steamId)
		goto_("unreachwait")
	elseif st.step == "unreachwait" then
		st.guest:Tick()
		if st.guest.state == "Error" or t - st.since > 40000 then
			local text = st.guest:StatusText()
			check(st.guest.state == "Error" and text:find("not reachable via Steam", 1, true) ~= nil,
				"host not reachable (nobody listens)", string.format("after %d ms: %s; page: '%s'", t - st.since,
					tostring(st.guest.error), text))
			st.guest:Leave("steam self-test")
			goto_("invite")
		end
	elseif st.step == "invite" then
		OnlineDisconnect(CLIENT)
		OnlineDisconnect(HOST)
		if not wantInvite then goto_("leave") return end
		st.overlayBefore = si.overlayActivations
		local ok, err = OnlineSteamInvite()
		log("invite dialog: %s %s - close it with ESC (do not click anything in it)", tostring(ok), tostring(err))
		goto_("invitewait")
	elseif st.step == "invitewait" then
		if si.overlayActivations > (st.overlayBefore or 0) then
			check(true, "invite dialog opens the overlay", string.format("GameOverlayActivated_t (active) after %d ms",
				t - st.since))
			goto_("overlayclose")
		elseif t - st.since > 15000 then
			check(false, "invite dialog opens the overlay", "no GameOverlayActivated_t within 15 s")
			goto_("leave")
		end
	elseif st.step == "overlayclose" then
		if not si.overlayActive then
			check(true, "overlay closed", string.format("GameOverlayActivated_t (inactive) after %d ms", t - st.since))
			goto_("leave")
		elseif t - st.since > 120000 then
			check(false, "overlay closed", "still open after 120 s")
			goto_("leave")
		end
	elseif st.step == "leave" then
		OnlineSteamLeaveLobby("steam self-test over")
		goto_("leavecheck", 500)
	elseif st.step == "leavecheck" then
		check(si.lobby.state == "none" and si.lobby.id == "", "lobby left", "state " .. tostring(si.lobby.state)
			.. ", id '" .. tostring(si.lobby.id) .. "'")
		goto_("finish")
	elseif st.step == "finish" then
		OnlineSteamDevGate("lobby")
		OnlineDisconnect(CLIENT)
		OnlineDisconnect(HOST)
		if si.lobby.state ~= "none" then OnlineSteamLeaveLobby("steam self-test finish") end
		log("RESULT: %s (%d passed, %d failed)", failed == 0 and "PASS" or "FAIL", passed, failed)
		st.step = "done"
	end
end

-- Runs once per process, in the Lua state that shows the main menu.
if OnlineUnstash("HadesOnline.steamtestDone") or type(OnMenuOpened) ~= "function" then
	return T
end
OnlineStash("HadesOnline.steamtestDone", true)
goto_("wait", 8000)
Online.Ticker.Add("steam self-test", function()
	local ok, err = pcall(Tick)
	if not ok then
		log("FAIL (Lua error in step %s): %s", tostring(st.step), tostring(err))
		failed = failed + 1
		st.step = "finish"
	end
end)
log("steamtest.flag (%s): the Steam self-test starts in 8 s at the main menu", (flag:gsub("%s+$", "")))

return T
