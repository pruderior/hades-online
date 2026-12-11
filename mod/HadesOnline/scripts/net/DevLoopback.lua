--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Dev switch loopback.flag (deploy.ps1 -Loopback guest|host [-LoopbackPeers N]):
-- one game plays against up to 3 fake players that run inside the same process
-- on transport slots 2..4 over 127.0.0.1 (two Hades cannot run on one PC).
-- Everything goes through the real ENet transport, the real messages, the
-- host's real relay and the real native input path.
--
--   role=host (this game is the HOST): fake players A, B, C are guests that join
--     one after another (player ids 2, 3, 4). Each one asks for the host's save
--     and verifies what it gets (it does not load it).
--   role=guest (this game is a GUEST): fake player A is the host (id 1) and
--     answers the save request with the bytes of <source> (default Profile2.sav,
--     read from disk, never written); this game joins it (id 2) and loads the
--     copy; B and C are further guests of A (ids 3, 4) whose messages and input
--     reach this game through A's relay.
--
-- Every fake player produces a hero stream like a real game: a Loadout (its own
-- weapon), HeroSnaps at 20 Hz (this PC's map, health / max health / dead from
-- the script below; no position: its puppet is moved by its input alone), and
-- native input frames at its own frame rate (input/FakePeer.h: 60, 144, 90 Hz,
-- its own movement pattern, optional one-frame attack taps).
--
-- loopback.flag content (key=value, space separated):
--   role=host|guest port=27016 source=Profile2.sav peers=3
--   hz=60,144,90 weapons=SpearWeapon,SwordWeapon,ShieldWeapon patterns=circle,eight,line
--   taps=0,900,0 (ms between one-frame taps, 0 = none) tapbuttons=52,52,52 (GamepadButtonId of the tap:
--   52 = X = attack, 55 = R1 = Use) periods=7000,6000,4000
--   events=leave:B@40;join:B@55;hp:A@25=20;dead:C@45;alive:C@70
--     seconds since this game first loaded the House courtyard (RoomPreRun) in
--     the Online gamemode; A/B/C = fake players 1..3. Each event fires once.
--
-- The fake sessions are stashed natively and restored in every Lua state, so
-- they keep answering while this game loads saves. Off without the file.
--

local Online = ModRequire "Online.lua"
local Session = ModRequire "Session.lua"

local DevLoopback = {}

local flag = OnlineFlag("loopback")
if not flag then
	return DevLoopback
end

local function opt(key, default)
	return flag:match(key .. "=([^%s]+)") or default
end
local function list(key, default)
	local out = {}
	for item in tostring(opt(key, default)):gmatch("[^,]+") do out[#out + 1] = item end
	return out
end

local role = opt("role", "guest")
local port = tonumber(opt("port", "27018")) or 27018
local source = flag:match("source=([%w_%.]+)") or "Profile2.sav"
local peerCount = math.max(1, math.min(3, tonumber(opt("peers", "1")) or 1))
local hzs = list("hz", "60,144,90")
local weapons = list("weapons", "SpearWeapon,SwordWeapon,ShieldWeapon")
local patterns = list("patterns", "circle,eight,line")
local taps = list("taps", "0,900,0")
local tapButtons = list("tapbuttons", "52,52,52")
local tapHolds = list("holds", "0,0,0")
local stills = list("stills", "0,0,0")
-- firew keeps empty entries (",,ShieldWeaponRush" = only C names another weapon)
local fireWeapons = {}
for item in (tostring(opt("firew", "")) .. ","):gmatch("([^,]*),") do fireWeapons[#fireWeapons + 1] = item end
local heroFire = opt("herofire", "0") == "1"
local saveDelayMs = tonumber(opt("savedelay", "0")) or 0
local delayedSaves = {}
local periods = list("periods", "7000,6000,4000")
-- 0.5.0: autojoin=0 - the fake guests of a host do not join at Start, only through events
local autoJoin = opt("autojoin", "1") ~= "0"
local LETTERS = { "A", "B", "C" }
DevLoopback.role = role

local STATE_STASH = "HadesOnline.LoopbackState"
local SNAP_MS = 50
local STATS_MS = 5000

local function log(fmt, ...)
	OnlineLog("[loopback] " .. string.format(fmt, ...))
end

-- What survives Lua state rebuilds: t0 (first courtyard), events done, per fake hp/dead/joined.
local st = OnlineUnstash(STATE_STASH)
if type(st) ~= "table" then st = { done = {}, fakes = {} } end
st.done = st.done or {}
st.fakes = st.fakes or {}
local function SaveState() OnlineStash(STATE_STASH, st) end

local fakes = {}
DevLoopback.fakes = fakes

local function FakeIsHost(i)
	return role == "guest" and i == 1
end


-- The native input stream of a fake player (restarted on every connection).
local function StartInput(f)
	local pid = f.session.localPlayerId
	if not pid then return end
	f.tapsAnnounced = 0 -- the restarted stream numbers its taps from 1 again
	local ok, err = OnlineDevFakeInput {
		slot = f.slot, playerId = pid, hz = f.st.hz or f.hz, pattern = f.pattern, periodMs = f.period,
		phase = (f.index - 1) / 3, tapEveryMs = f.tapMs, tapHoldMs = f.st.hold or f.hold, tapButton = f.tapButton,
		stick = (f.st.still or f.still) and 0 or 0.6,
	}
	if not ok then log("fake %s: input stream not started: %s", f.letter, tostring(err)) end
	OnlineDevFakeInputDead(pid, f.st.dead and true or false)
	f.inputFor = pid
end

local function StopInput(f)
	if f.inputFor then
		OnlineDevFakeInputStop(f.inputFor)
		f.inputFor = nil
	end
end

local function OnFakeMessage(f, msgType, d, peer)
	local s = f.session
	-- 0.4.1: what the fake sees of the other players' pause flag (decision 19)
	if msgType == "HeroSnap" then
		f.seenPaused = f.seenPaused or {}
		local down = d.dead and true or false
		f.seenDown = f.seenDown or {}
		if f.seenDown[d.p] ~= down then
			f.seenDown[d.p] = down
			log("fake %s: player %s on map %s is %s (HeroSnap dead, hp %s/%s)", f.letter, tostring(d.p), tostring(d.map),
				down and "DOWN" or "not down", tostring(d.hp), tostring(d.mhp))
		end
		local pz = d.pz and true or false
		if (f.seenPaused[d.p] or false) ~= pz then
			f.seenPaused[d.p] = pz
			log("fake %s: player %s %s (HeroSnap pz)", f.letter, tostring(d.p), pz and "has the pause menu open" or "plays again")
		end
		return
	end
	if FakeIsHost(f.index) then
		-- the fake host: answers save requests of every guest (only that guest gets it)
		if msgType == "SaveRequest" and saveDelayMs > 0 and not d.delayed then
			-- 0.4.1 dev: answer later (savedelay=ms), so the guest page with its
			-- player list can be looked at
			d.delayed = true
			delayedSaves[#delayedSaves + 1] = { at = OnlineTimeMs() + saveDelayMs, f = f, d = d, peer = peer }
			log("host %s: save request of player %s answered in %d ms (savedelay)", f.letter, tostring(d.p), saveDelayMs)
			return
		end
		if msgType == "SaveRequest" then
			local info, err = OnlineSaveSendFile(f.slot, source, "loopback host: player " .. tostring(d.p) .. " asked ("
				.. tostring(d.reason) .. ")", true, peer)
			if info then
				log("host %s: sent %s (%d bytes, SHA-256 %s, EasyMode %s) in %d messages to player %s only", f.letter,
					info.source, info.size, info.sha256, tostring(info.easyMode), info.messages, tostring(d.p))
			else
				log("host %s: cannot send %s: %s", f.letter, source, tostring(err))
			end
		elseif msgType == "SaveResult" then
			log("host %s: player %s reports transfer %s ok=%s %s", f.letter, tostring(d.p), tostring(d.id), tostring(d.ok),
				tostring(d.error or d.sha256))
		end
		return
	end
	-- a fake guest: receives and verifies the host's save (does not load it)
	if (msgType == "SaveOffer" or msgType == "SaveChunk") and d.p == 1 then
		local res, err = OnlineSaveReceive(f.slot, msgType, d)
		if not res then
			log("fake %s (player %s): %s rejected: %s", f.letter, tostring(s.localPlayerId), msgType, tostring(err))
		elseif res.state == "complete" then
			log("fake %s (player %s): received and verified %s: %d bytes, SHA-256 %s, EasyMode %s (not loaded: loopback)",
				f.letter, tostring(s.localPlayerId), tostring(res.source), res.size, res.sha256, tostring(res.easyMode))
			s:Send("SaveResult", { id = res.id, ok = true, sha256 = res.sha256 }, true)
			OnlineSaveReset(f.slot)
		elseif res.state == "failed" then
			log("fake %s: transfer failed: %s", f.letter, tostring(res.error))
			s:Send("SaveResult", { id = res.id, ok = false, error = res.error }, true)
		end
	end
end

local function OnFakeState(f, old, new)
	if new == "Connected" then
		f.loadoutSent = false
		if not FakeIsHost(f.index) then
			OnlineSaveReset(f.slot)
			f.session:Send("SaveRequest", { reason = "connected", try = 1 }, true)
		end
		StartInput(f)
		log("fake %s connected as player %s (%s, %s Hz, %s, %s, taps every %s ms)", f.letter,
			tostring(f.session.localPlayerId), FakeIsHost(f.index) and "host" or "guest", tostring(f.hz), f.weapon,
			f.pattern, tostring(f.tapMs))
	elseif old == "Connected" or new == "Idle" or new == "Lost" or new == "Error" then
		StopInput(f)
	end
end

for i = 1, peerCount do
	local f = {
		index = i, letter = LETTERS[i], slot = 1 + i,
		hz = tonumber(hzs[i]) or 60, weapon = weapons[i] or "SwordWeapon", pattern = patterns[i] or "circle",
		tapMs = tonumber(taps[i]) or 0, tapButton = tonumber(tapButtons[i]) or 52, period = tonumber(periods[i]) or 6000,
		hold = tonumber(tapHolds[i]) or 0, still = stills[i] == "1",
		fireWeapon = nil,
		lastSnap = 0, seq = 0, lastStats = 0,
	}
	st.fakes[i] = st.fakes[i] or { hp = 50, mhp = 50, dead = false, joined = true }
	f.st = st.fakes[i]
	f.fireWeapon = (fireWeapons[i] and fireWeapons[i] ~= "") and fireWeapons[i] or f.weapon
	f.session = Session.new {
		slot = f.slot,
		tag = "fake " .. f.letter,
		name = "Fake " .. f.letter,
		stashKey = "HadesOnline.LoopbackPeer" .. i,
		timeouts = { PeerTimeoutMs = 0 },
		onMessage = function(s, msgType, d, peer) OnFakeMessage(f, msgType, d, peer) end,
		onStateChanged = function(s, old, new) OnFakeState(f, old, new) end,
	}
	if f.session:Restore() then
		log("fake %s restored in this Lua state: %s, player %s", f.letter, tostring(f.session.state),
			tostring(f.session.localPlayerId))
		if f.session:IsConnected() then StartInput(f) end
	end
	fakes[i] = f
end

-- The hero stream of a connected fake player: Loadout once, HeroSnap at 20 Hz.
local function HeroStream(f, t)
	local s = f.session
	if not s:IsConnected() then return end
	if not f.loadoutSent then
		if s:Send("Loadout", { weapon = f.weapon, aspect = 1 }, true) then
			f.loadoutSent = true
			log("fake %s (player %s): sent loadout %s|1", f.letter, tostring(s.localPlayerId), f.weapon)
		end
	end
	if t - f.lastSnap >= SNAP_MS then
		f.lastSnap = t
		f.seq = f.seq + 1
		s:Send("HeroSnap", { seq = f.seq, map = DevLoopback.map, hp = f.st.hp, mhp = f.st.mhp,
			dead = f.st.dead and true or nil, pz = f.st.paused and true or nil }, false)
	end
	-- 0.4.1 (herofire=1): one HeroFire per tap, as if the fake's hero fired at the
	-- release (press time + hold); weapon = firew list (default: its weapon).
	if heroFire and f.inputFor and not f.st.dead then
		local all = OnlineDevFakeInputStats()
		local fs = all and all[f.inputFor]
		for _, tap in ipairs(fs and fs.recentTaps or {}) do
			if tap.n > (f.tapsAnnounced or 0) then
				f.tapsAnnounced = tap.n
				f.fireSeq = (f.fireSeq or 0) + 1
				local hold = f.st.hold or f.hold or 0
				-- "Short:Long:ms": a tap held ms or longer fires Long (charge attack)
				local w = f.fireWeapon
				local short, long, ms = w:match("^(%w+):(%w+):(%d+)$")
				if short then w = (hold >= tonumber(ms)) and long or short end
				if s:Send("HeroFire", { n = f.fireSeq, w = w, a = (f.index - 1) / 3 * 360, t = tap.t + hold }, true) then
					f.firesSent = (f.firesSent or 0) + 1
				end
			end
		end
	end
end

local function FakeByLetter(letter)
	for _, f in ipairs(fakes) do
		if f.letter == letter or tostring(f.index) == letter then return f end
	end
end

local function RunEvent(kind, f, value)
	if kind == "leave" then
		if FakeIsHost(f.index) then log("event leave: fake %s is the host; ignored", f.letter) return end
		log("event: fake %s (player %s) leaves", f.letter, tostring(f.session.localPlayerId))
		StopInput(f)
		f.session:Leave("loopback test leave")
		f.st.joined = false
	elseif kind == "join" or kind == "joinlater" then
		if f.session.state ~= "Idle" and f.session.state ~= "Error" and f.session.state ~= "Lost" then return end
		if kind == "joinlater" then
			-- 0.5.0: the transport connects natively value ms later (from the input hook,
			-- which runs under the pause menu too): a joiner arriving while this game
			-- is paused must wake it (decision 20)
			local ms = tonumber(value) or 5000
			log("event: fake %s joins in %d ms (native connect: arrives even while this game is paused)", f.letter, ms)
			f.session:Join("127.0.0.1", port, ms)
		else
			log("event: fake %s joins%s", f.letter, f.everJoined and " again" or "")
			f.session:Join("127.0.0.1", port)
		end
		f.everJoined = true
		f.st.joined = true
	elseif kind == "hp" then
		f.st.hp = tonumber(value) or f.st.hp
		log("event: fake %s (player %s) health %s/%s", f.letter, tostring(f.session.localPlayerId), tostring(f.st.hp),
			tostring(f.st.mhp))
	elseif kind == "dead" then
		f.st.dead = true
		f.st.hp = 0
		if f.inputFor then OnlineDevFakeInputDead(f.inputFor, true) end
		log("event: fake %s (player %s) is dead", f.letter, tostring(f.session.localPlayerId))
	elseif kind == "alive" then
		f.st.dead = false
		f.st.hp = f.st.mhp
		if f.inputFor then OnlineDevFakeInputDead(f.inputFor, false) end
		log("event: fake %s (player %s) is alive again", f.letter, tostring(f.session.localPlayerId))
	elseif kind == "pause" or kind == "unpause" then
		f.st.paused = kind == "pause"
		log("event: fake %s (player %s) %s", f.letter, tostring(f.session.localPlayerId),
			f.st.paused and "opens its pause menu (HeroSnap pz, input neutral)" or "closes its pause menu")
		if f.inputFor then OnlineDevFakeInputDead(f.inputFor, f.st.paused or f.st.dead) end
	elseif kind == "hold" or kind == "hz" or kind == "still" then
		-- 0.4.1: change the tap hold time (ms, 0 = one frame), the frame rate or
		-- standing still, and restart the input stream with it
		if kind == "hold" then f.st.hold = tonumber(value) or 0
		elseif kind == "hz" then f.st.hz = tonumber(value) or f.hz
		else f.st.still = value == "1" end
		log("event: fake %s (player %s): taps held %s ms, %s Hz, still %s", f.letter, tostring(f.session.localPlayerId),
			tostring(f.st.hold or f.hold), tostring(f.st.hz or f.hz), tostring(f.st.still or f.still))
		if f.inputFor then StartInput(f) end
	end
	SaveState()
end

local function Events(t)
	if not st.t0 then return end
	local elapsed = (t - st.t0) / 1000
	for item in tostring(opt("events", "")):gmatch("[^;]+") do
		local kind, who, at, value = item:match("^(%a+):(%w+)@(%d+)=?(%-?%d*)$")
		if kind and not st.done[item] and elapsed >= tonumber(at) then
			st.done[item] = true
			local f = FakeByLetter(who)
			if f then RunEvent(kind, f, value) else log("event %s: no fake %s", item, who) end
			SaveState()
		end
	end
end

local function Stats(t)
	for _, f in ipairs(fakes) do
		if t - f.lastStats >= STATS_MS and f.session:IsConnected() then
			f.lastStats = t
			local all = OnlineDevFakeInputStats()
			local s = f.inputFor and all[f.inputFor]
			log("fake %s player %s: %s Hz input frames %s packets %s one-frame taps sent %s%s; HeroSnaps %d, hp %s/%s%s",
				f.letter, tostring(f.session.localPlayerId), tostring(f.hz), tostring(s and s.frames), tostring(s and s.packets),
				tostring(s and s.taps), s and s.dead and " (dead: neutral)" or "", f.seq, tostring(f.st.hp), tostring(f.st.mhp),
				f.st.dead and " DEAD" or "")
		end
	end
end

Online.Ticker.Add("loopback peers", function()
	local t = OnlineTimeMs()
	for i = #delayedSaves, 1, -1 do
		local q = delayedSaves[i]
		if t >= q.at then
			table.remove(delayedSaves, i)
			OnFakeMessage(q.f, "SaveRequest", q.d, q.peer)
		end
	end
	for _, f in ipairs(fakes) do
		f.session:Tick()
		HeroStream(f, t)
	end
	-- staggered first joins (stashed: the game may load a save in between)
	if st.pendingJoins then
		for i, at in pairs(st.pendingJoins) do
			if t >= at and fakes[i] then
				st.pendingJoins[i] = nil
				SaveState()
				fakes[i].session:Join("127.0.0.1", port)
			end
		end
	end
	Events(t)
	Stats(t)
end)

-- The map this game is on (HeroSnap map of the fake players: same map, so their
-- input is injected) and the event clock (first courtyard load).
Online.Deferred.WhenDefined("loopback map", { "OnAnyLoad" }, function()
	OnAnyLoad {
		function(triggerArgs)
			DevLoopback.map = triggerArgs and triggerArgs.name
			if DevLoopback.map == "RoomPreRun" and not st.t0 then
				st.t0 = OnlineTimeMs()
				SaveState()
				log("event clock starts: courtyard loaded (events: %s)", tostring(opt("events", "none")))
			end
		end
	}
end)

DevLoopback.ButtonText = role == "guest"
	and string.format("Loopback: join a fake host (+%d fake guests)", peerCount - 1)
	or string.format("Loopback: host + %d fake guest(s)", peerCount)

function DevLoopback.Start()
	log("start: this game is the %s, %d fake player(s) on transport slots 2..%d, 127.0.0.1:%d, source %s", role, peerCount,
		1 + peerCount, port, source)
	st.done, st.t0 = {}, nil
	for i = 1, peerCount do st.fakes[i] = { hp = 50, mhp = 50, dead = false, joined = true }; fakes[i].st = st.fakes[i] end
	SaveState()
	local t = OnlineTimeMs()
	st.pendingJoins = {}
	if role == "guest" then
		fakes[1].session:Host(port, "127.0.0.1")
		Online.Session:Join("127.0.0.1", port)
		for i = 2, peerCount do st.pendingJoins[i] = t + 1500 + 700 * (i - 2) end
	else
		Online.Session:Host(port, "127.0.0.1")
		if autoJoin then
			for i = 1, peerCount do st.pendingJoins[i] = t + 300 + 700 * (i - 1) end
		else
			log("autojoin=0: the fake players join only through events (join:A@s, joinlater:A@s=ms)")
		end
	end
	SaveState()
end

log("loopback.flag present (%s): role %s, port %d, %d fake player(s), source %s", (flag:gsub("%s+$", "")), role, port,
	peerCount, source)

return DevLoopback
