--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- In-run hero sync (M1), loaded only in the "Online" gamemode.
--
--   * Remote input on/off: once the puppet (engine player 2) exists and the
--     session is connected (or an offline test runs), the native input module
--     captures this PC's input and injects the remote frames into the virtual
--     gamepad slot the puppet reads (coop/CoopControl.lua assigns it).
--   * Loadout: weapon, aspect, keepsake, assist of the local hero are sent
--     (reliable "Loadout") whenever they change; the puppet is (re)created with
--     the remote player's loadout. Received loadouts are stored by Online.lua in
--     every Lua state (decision 8). Re-equip rules (decision 8): nothing happens
--     without a remote loadout that has a weapon (the default puppet stays);
--     every loadout key is tried once (also when it fails); at most one
--     re-equip per second.
--   * Remote input is injected into the puppet only while the peer is not
--     stalled (Session.peerStalled) and its latest HeroSnap is on this PC's map;
--     otherwise the puppet's slot stays neutral (our own input and HeroSnaps are
--     still sent).
--   * HeroSnap: position, facing and health of the local hero at Sync.HeroSnapHz
--     (unreliable). The receiver corrects the puppet's drift: nothing below the
--     deadband, a fraction of the error per snapshot below TeleportDistance, a
--     jump above it. Only when both PCs are on the same map.
--
-- Enemies/rooms are NOT synchronised in M1.
--

local Online = ModRequire "Online.lua"
local CoopPlayers = ModRequire "../coop/CoopPlayers.lua"
local HeroEx = ModRequire "../coop/HeroEx.lua"
local HeroContext = ModRequire "../coop/HeroContext.lua"
local GameModifed = ModRequire "../coop/GameModifed.lua"

local SyncHero = {}

local cfg = Online.Config.Sync
local HERO_SNAP_HZ = cfg.HeroSnapHz or 20
local CORRECTION_DEADBAND = cfg.CorrectionDeadband or 24
local CORRECTION_FACTOR = cfg.CorrectionFactor or 0.3
local TELEPORT_DISTANCE = cfg.TeleportDistance or 300
local LOADOUT_CHECK_MS = cfg.LoadoutCheckMs or 1000
local REEQUIP_MIN_INTERVAL_MS = 1000 -- decision 8: at most one puppet re-equip per second
local STATS_LOG_MS = 5000

local state = {
	capture = false,
	inject = false,
	injectBlock = nil, -- why remote input is not injected now (logged once per change)
	map = nil,
	lastSnapSent = 0,
	snapSeq = 0,
	remoteSnap = nil,
	remoteSnapNew = false,
	lastLoadoutCheck = 0,
	sentLoadoutKey = nil,
	-- Offline test only: the local loadout mirrored to the puppet. With a peer
	-- the loadout comes from Online.RemoteLoadout().
	offlineLoadout = nil,
	lastReequipMs = -1e9,
	stats = { sent = 0, recv = 0, smooth = 0, teleport = 0, skippedMap = 0, lastDrift = 0, reequips = 0 },
	lastStatsLog = 0,
}

local function log(fmt, ...)
	OnlineLog(string.format("[sync] " .. fmt, ...))
end

local LoadoutKey = Online.LoadoutKey

-- Dev switch noloadout.flag (with demo/echo): the offline test does NOT mirror
-- the local loadout, so the puppet sees "no remote loadout" exactly as on a real
-- network before the peer's Loadout message arrived.
local devNoLoadout = OnlineFlag("noloadout") ~= nil

-- The loadout the puppet should have: the peer's, or in the offline test the
-- mirrored local one (none with noloadout.flag).
local function RemoteLoadout()
	if Online.Session.offlineTest then
		return state.offlineLoadout
	end
	return Online.RemoteLoadout()
end

local function LocalLoadout(hero)
	local weapon = HeroEx.GetWeapon(hero)
	local aspect = weapon and GetEquippedWeaponTraitIndex(weapon) or 1
	local keepsake, assist = HeroEx.GetGiftAndAssist(hero)
	return {
		weapon = weapon,
		aspect = aspect,
		keepsake = keepsake or GameState.LastAwardTrait,
		assist = assist or GameState.LastAssistTrait,
	}
end

-- Validates a remote loadout against this PC's game data.
local function SanitizeLoadout(lo)
	if type(lo) ~= "table" then return nil end
	local out = {}
	if type(lo.weapon) == "string" and WeaponData[lo.weapon] and WeaponUpgradeData[lo.weapon] then
		out.weapon = lo.weapon
		local aspect = tonumber(lo.aspect) or 1
		out.aspect = WeaponUpgradeData[lo.weapon][aspect] and aspect or 1
	end
	if type(lo.keepsake) == "string" and TraitData[lo.keepsake] then out.keepsake = lo.keepsake end
	if type(lo.assist) == "string" and TraitData[lo.assist] then out.assist = lo.assist end
	return out
end

-- Used by coop/CoopPlayers.lua for every puppet hero it creates.
-- Global function on purpose (functions are not saved; tables would be).
-- The hero always records the loadout key it was made for (also when the remote
-- loadout failed and the defaults were used), so ApplyLoadoutToPuppet tries
-- every key only once.
function HadesOnlineCreatePuppetHero(playerId, args)
	local lo = playerId == 2 and SanitizeLoadout(RemoteLoadout()) or nil
	if not lo or not lo.weapon then
		return HeroEx.CreateFreshHero(args)
	end
	local remoteArgs = {
		keepsake = lo.keepsake,
		assist = lo.assist,
		weaponName = lo.weapon,
		weaponVariant = lo.aspect,
	}
	-- EquipWeaponUpgrade reads the aspect from GameState.LastWeaponUpgradeData
	-- (this PC's save): override it for the duration of the creation.
	local upgrades = GameState.LastWeaponUpgradeData
	local saved = upgrades[lo.weapon]
	upgrades[lo.weapon] = { Index = lo.aspect }
	local ok, hero = pcall(HeroEx.CreateFreshHero, remoteArgs)
	upgrades[lo.weapon] = saved
	local key = LoadoutKey(lo)
	if not ok then
		log("puppet hero with remote loadout %s failed (%s); using defaults (not retried)", key, tostring(hero))
		hero = HeroEx.CreateFreshHero(args)
	else
		log("puppet hero created with remote loadout %s", key)
	end
	hero.HadesOnlineLoadout = key
	return hero
end

-- Called every tick (network and offline test alike). Cheap when nothing changes.
local function ApplyLoadoutToPuppet()
	local puppet = CoopPlayers.GetHero(2)
	if not puppet or not puppet.ObjectId or puppet.IsDead then return end
	-- No remote loadout with a weapon (none received yet, or not valid on this
	-- PC): keep the default puppet. 0.2.0 re-created it every frame here.
	local lo = SanitizeLoadout(RemoteLoadout())
	if not lo or not lo.weapon then return end
	local key = LoadoutKey(lo)
	if puppet.HadesOnlineLoadout == key then return end
	local t = OnlineTimeMs()
	if t - state.lastReequipMs < REEQUIP_MIN_INTERVAL_MS then return end
	state.lastReequipMs = t
	-- Record the key on the current hero first: whatever fails below, this key
	-- is not tried again.
	puppet.HadesOnlineLoadout = key
	local unit = puppet.ObjectId
	local oldWeapon = HeroEx.GetWeapon(puppet)
	local hero = HadesOnlineCreatePuppetHero(2, {
		keepsake = GameState.LastAwardTrait, assist = GameState.LastAssistTrait,
		weaponName = WeaponSets.HeroMeleeWeapons[1], weaponVariant = 1,
	})
	hero.HadesOnlineLoadout = key
	CoopPlayers.PlayerUnitIdToHero[unit] = hero
	CoopPlayers.CoopHeroes[2] = hero
	CurrentRun.Hero2 = hero
	if oldWeapon then
		UnequipWeapon { DestinationId = unit, Names = { oldWeapon }, UnloadPackages = false }
	end
	HeroContext.RunWithHeroContext(hero, GameModifed.SetupAdditional, CurrentRun, nil, hero, unit)
	SetUntargetable { Id = unit }
	SetUnitProperty { DestinationId = unit, Property = "FriendlyToPlayer", Value = true }
	state.stats.reequips = state.stats.reequips + 1
	log("puppet re-equipped: %s -> %s (re-equip #%d)", tostring(oldWeapon), key, state.stats.reequips)
	return true
end

-- capture: this PC's input is sent to the peer; inject: the peer's frames drive
-- the puppet. With inject off the engine leaves the puppet's virtual slot
-- neutral (sticks centred, no buttons), and frames that arrive meanwhile are
-- dropped natively; turning inject on again restarts the jitter buffer, so no
-- old input is replayed.
local function SetInput(capture, inject)
	inject = inject and capture
	if capture == state.capture and inject == state.inject then return end
	if capture and not state.capture then
		local i = Online.Config.Input
		local ok, err = OnlineInputConfigure {
			slot = i.VirtualSlot or 3,
			playerId = Online.LocalPlayerId(),
			axisScale = i.AxisScale, axisYSign = i.AxisYSign,
			triggerAxisL = i.TriggerAxisL, triggerAxisR = i.TriggerAxisR,
			jitterDepth = i.JitterDepth,
			facingSource = (i.FacingSource == "current") and 0 or 1,
		}
		if not ok then log("OnlineInputConfigure failed: %s", tostring(err)) end
	end
	OnlineInputEnable(capture, inject)
	local wasCapture = state.capture
	state.capture, state.inject = capture, inject
	local s = OnlineInputStats()
	if capture ~= wasCapture then
		log("remote input %s (source %s, slot %s, player id %s, hook %s)%s", capture and "ON" or "OFF",
			tostring(s.source), tostring(s.slot), tostring(s.playerId), tostring(s.hooked),
			capture and not inject and "; not injected into the puppet yet" or "")
	else
		log("remote input into the puppet %s", inject and "resumed" or "paused (puppet slot neutral)")
	end
end

-- Why the peer's input must not drive the puppet right now (nil = inject).
-- Decision 8: not while the peer is stalled (its frames stop; holding the last
-- one would keep it running/attacking), not while its latest HeroSnap is on
-- another map or none arrived yet (room sync is M2).
local function InjectBlockReason(session)
	if session.peerStalled then return "peer stalled" end
	local snap = state.remoteSnap
	if not snap then return "no HeroSnap from the peer yet" end
	if snap.map == nil or snap.map ~= state.map then
		return string.format("peer on map %s, this PC on %s", tostring(snap.map), tostring(state.map))
	end
	return nil
end

local function UpdateInjectBlock(reason)
	if reason == state.injectBlock then return end
	if reason then
		log("remote input not injected into the puppet: %s", reason)
	else
		log("remote input injected into the puppet again (was: %s)", tostring(state.injectBlock))
	end
	state.injectBlock = reason
end

local function CorrectPuppet(puppetUnit, snap)
	if snap.map ~= state.map then
		state.stats.skippedMap = state.stats.skippedMap + 1
		return
	end
	local loc = GetLocation { Id = puppetUnit }
	if not loc or not loc.X or not snap.x then return end
	local dx, dy = snap.x - loc.X, snap.y - loc.Y
	local dist = math.sqrt(dx * dx + dy * dy)
	state.stats.lastDrift = dist
	if dist > TELEPORT_DISTANCE then
		Teleport { Id = puppetUnit, OffsetX = snap.x, OffsetY = snap.y }
		state.stats.teleport = state.stats.teleport + 1
	elseif dist > CORRECTION_DEADBAND then
		Teleport { Id = puppetUnit, OffsetX = loc.X + dx * CORRECTION_FACTOR, OffsetY = loc.Y + dy * CORRECTION_FACTOR }
		state.stats.smooth = state.stats.smooth + 1
	end
end

-- Offline test only (demo/echo dev switches): position log of the local hero and
-- the puppet at 10 Hz ("[drift] ..." lines, for measuring how far input
-- replication alone diverges) and, with "snap=1" in echo.flag, the HeroSnap
-- correction path fed with this PC's own snapshots delayed like the echoed input.
local offline = { lastPos = 0, lastStats = 0, snaps = {}, snapCfg = nil }

local function OfflineSnapConfig()
	if offline.snapCfg == nil then
		local echo = OnlineFlag("echo")
		offline.snapCfg = {
			on = echo ~= nil and echo:find("snap=1", 1, true) ~= nil,
			delay = tonumber(echo and echo:match("delay_ms=(%d+)")) or 120,
		}
		log("offline test: drift log 10 Hz; echo HeroSnap correction %s (delay %d ms)",
			offline.snapCfg.on and "ON" or "off", offline.snapCfg.delay)
	end
	return offline.snapCfg
end

local function OfflineTick(me, puppetUnit)
	local t = OnlineTimeMs()
	local cfgSnap = OfflineSnapConfig()
	if not (me and me.ObjectId and puppetUnit) then return end
	if t - offline.lastPos >= 100 then
		offline.lastPos = t
		local a = GetLocation { Id = me.ObjectId }
		local b = GetLocation { Id = puppetUnit }
		if a and b and a.X and b.X then
			OnlineLog(string.format("[drift] t=%d map=%s hero=(%.1f,%.1f,%.0f) puppet=(%.1f,%.1f,%.0f) d=%.1f", t,
				tostring(state.map), a.X, a.Y, GetAngle { Id = me.ObjectId } or -1, b.X, b.Y,
				GetAngle { Id = puppetUnit } or -1, math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2)))
		end
		if cfgSnap.on and a and a.X then
			state.snapSeq = state.snapSeq + 1
			table.insert(offline.snaps, { due = t + cfgSnap.delay, seq = state.snapSeq, map = state.map, x = a.X, y = a.Y })
			state.stats.sent = state.stats.sent + 1
		end
	end
	while offline.snaps[1] and offline.snaps[1].due <= t do
		local snap = table.remove(offline.snaps, 1)
		state.stats.recv = state.stats.recv + 1
		CorrectPuppet(puppetUnit, snap)
	end
	if t - offline.lastStats >= STATS_LOG_MS then
		offline.lastStats = t
		local s = OnlineInputStats()
		log("offline map %s; snaps %d applied %d; corrections smooth %d teleport %d, last drift %.0f; input sent %d "
			.. "packets %d/%d recv %d injected %d lost %d skipped %d held %d late %d dup %d depth %d; puppet re-equips %d",
			tostring(state.map), state.stats.sent, state.stats.recv, state.stats.smooth, state.stats.teleport,
			state.stats.lastDrift, s.framesSent, s.packetsSent, s.packetsReceived, s.framesReceived, s.injected,
			s.lost, s.skipped, s.held, s.late, s.duplicates, s.bufferDepth, state.stats.reequips)
	end
end

-- DESIGN.md 6.1 decision 7 (c): the puppet's facing comes from its owner (set
-- natively before every input frame), so none of its weapons may auto-lock onto
-- a target on THIS PC (the puppet plays by gamepad rules, so AutoLock applies to
-- it). Weapon properties are per unit (SetWeaponProperty with DestinationId);
-- the local hero's weapons keep their values (verified in the log). Re-checked
-- every second because traits/upgrades and re-equips can set them again.
local AUTOLOCK_PROPS = { "AutoLock", "AutoLockWithMouse" }
local AUTOLOCK_CHECK_MS = 1000
local autolock = { unit = nil, lastCheck = 0, sets = 0, logged = {} }

local function PuppetWeaponNames(puppet)
	local names, seen = {}, {}
	local function add(n)
		if type(n) == "string" and not seen[n] and WeaponData and WeaponData[n] then
			seen[n] = true
			names[#names + 1] = n
		end
	end
	local sets = WeaponSets and WeaponSets.HeroWeaponSets or {}
	for name in pairs(puppet.Weapons or {}) do
		add(name)
		for _, linked in ipairs(sets[name] or {}) do add(linked) end
	end
	table.sort(names)
	return names
end

local function WeaponValue(id, weapon, prop)
	local ok, v = pcall(GetWeaponDataValue, { Id = id, WeaponName = weapon, Property = prop })
	if ok then return v end
	return nil
end

local function DisablePuppetAutoLock(puppet, puppetUnit, me, force)
	local t = OnlineTimeMs()
	if not force and puppetUnit == autolock.unit and t - autolock.lastCheck < AUTOLOCK_CHECK_MS then return end
	local newUnit = puppetUnit ~= autolock.unit
	autolock.unit = puppetUnit
	autolock.lastCheck = t
	local changed = {}
	for _, weapon in ipairs(PuppetWeaponNames(puppet)) do
		for _, prop in ipairs(AUTOLOCK_PROPS) do
			local before = WeaponValue(puppetUnit, weapon, prop)
			if before == true then
				SetWeaponProperty { WeaponName = weapon, DestinationId = puppetUnit, Property = prop, Value = false }
				autolock.sets = autolock.sets + 1
				changed[#changed + 1] = { weapon = weapon, prop = prop }
			end
		end
	end
	if #changed == 0 and not newUnit then return end
	-- Evidence that the change is per unit: puppet after vs. local hero, same weapon name.
	local heroId = me and me.ObjectId
	local parts = {}
	for _, c in ipairs(changed) do
		parts[#parts + 1] = string.format("%s.%s puppet %s hero %s", c.weapon, c.prop,
			tostring(WeaponValue(puppetUnit, c.weapon, c.prop)),
			heroId and tostring(WeaponValue(heroId, c.weapon, c.prop)) or "n/a")
	end
	log("puppet %s auto-lock off: %d properties changed%s%s", tostring(puppetUnit), #changed,
		#parts > 0 and ": " or " (none set)", table.concat(parts, "; "))
end

function SyncHero.Tick()
	local session = Online.Session
	local connected = session:IsConnected()
	local me = CoopPlayers.GetHero(1)
	local puppet = CoopPlayers.GetHero(2)
	local puppetUnit = puppet and not puppet.IsDead and puppet.ObjectId or nil

	-- "Quit & Return to Main Menu" keeps this Lua state (M1 in-run finding): the
	-- hero units are gone, so nothing is captured, injected or corrected until a
	-- map loads again.
	if state.atMainMenu then
		SetInput(false, false)
		return
	end

	local active = connected and puppetUnit ~= nil
	if not active then
		SetInput(false, false)
	elseif session.offlineTest then
		SetInput(true, true)
	else
		local reason = InjectBlockReason(session)
		UpdateInjectBlock(reason)
		SetInput(true, reason == nil)
	end
	if not connected then return end
	if puppetUnit then
		local ok, err = pcall(DisablePuppetAutoLock, puppet, puppetUnit, me, false)
		if not ok then log("auto-lock check failed: %s", tostring(err)) end
	end
	if session.offlineTest then
		local t = OnlineTimeMs()
		if devNoLoadout then
			-- noloadout.flag: nothing is mirrored; ApplyLoadoutToPuppet runs every
			-- tick exactly as in the network branch below.
			if not state.noLoadoutLogged then
				state.noLoadoutLogged = true
				log("offline test with noloadout.flag: the local loadout is NOT mirrored (no remote loadout); "
					.. "re-equip check every tick as with a peer")
			end
		elseif me and puppetUnit and t - state.lastLoadoutCheck >= LOADOUT_CHECK_MS then
			-- Echo/demo: the puppet mirrors this PC's loadout (the same path a
			-- received "Loadout" message takes), so both heroes fire the same weapons.
			state.lastLoadoutCheck = t
			local lo = LocalLoadout(me)
			if LoadoutKey(lo) ~= LoadoutKey(state.offlineLoadout) then
				state.offlineLoadout = lo
				log("offline test: puppet mirrors the local loadout %s", LoadoutKey(lo))
			end
		end
		if puppetUnit then
			local ok, changed = pcall(ApplyLoadoutToPuppet)
			if not ok then
				log("offline test: re-equip failed: %s", tostring(changed))
			elseif changed then
				pcall(DisablePuppetAutoLock, CoopPlayers.GetHero(2) or puppet, puppetUnit, me, true)
			end
		end
		OfflineTick(me, puppetUnit)
		return
	end

	local t = OnlineTimeMs()

	-- outgoing loadout
	if me and t - state.lastLoadoutCheck >= LOADOUT_CHECK_MS then
		state.lastLoadoutCheck = t
		local lo = LocalLoadout(me)
		local key = LoadoutKey(lo)
		if key ~= state.sentLoadoutKey then
			lo.p = Online.LocalPlayerId()
			if session:Send("Loadout", lo, true) then
				state.sentLoadoutKey = key
				log("sent loadout %s", key)
			end
		end
	end

	-- outgoing HeroSnap
	if me and me.ObjectId and t - state.lastSnapSent >= 1000 / HERO_SNAP_HZ then
		state.lastSnapSent = t
		local loc = GetLocation { Id = me.ObjectId }
		if loc then
			state.snapSeq = state.snapSeq + 1
			session:Send("HeroSnap", {
				seq = state.snapSeq, map = state.map, x = loc.X, y = loc.Y,
				a = GetAngle { Id = me.ObjectId }, hp = me.Health, mhp = me.MaxHealth,
			}, false)
			state.stats.sent = state.stats.sent + 1
		end
	end

	-- incoming
	if puppetUnit then
		local ok, changed = pcall(ApplyLoadoutToPuppet)
		if not ok then
			log("puppet re-equip failed: %s", tostring(changed))
		elseif changed then
			pcall(DisablePuppetAutoLock, CoopPlayers.GetHero(2) or puppet, puppetUnit, me, true)
		end
		if state.remoteSnapNew and state.remoteSnap then
			state.remoteSnapNew = false
			CorrectPuppet(puppetUnit, state.remoteSnap)
		end
	end

	if t - state.lastStatsLog >= STATS_LOG_MS then
		state.lastStatsLog = t
		local s = OnlineInputStats()
		log("map %s; HeroSnap sent %d recv %d; corrections smooth %d teleport %d (other map %d), last drift %.0f; "
			.. "input sent %d recv %d injected %d dropped %d depth %d; RTT %s ms; peer %s; re-equips %d",
			tostring(state.map), state.stats.sent, state.stats.recv, state.stats.smooth, state.stats.teleport,
			state.stats.skippedMap, state.stats.lastDrift, s.framesSent, s.framesReceived, s.injected, s.dropped,
			s.bufferDepth, tostring(session.rttMs), session.peerStalled and "STALLED" or "ok", state.stats.reequips)
	end
end

-- Dev switch goto.flag (content: a House map, e.g. "RoomPreRun"): once per game
-- process, when a House map (DeathArea*) has loaded in the Online gamemode and the
-- hero accepts input, switch to that map the way the House doors do
-- (DeathAreaSwitchRoom). Saves time in automated tests; off without the file.
local GOTO_STASH = "HadesOnline.devGotoDone"
function SyncHero.DevGoto(map)
	local target = OnlineFlag("goto")
	if not target or OnlineUnstash(GOTO_STASH) then return end
	target = target:match("^%s*([%w_]+)")
	if not target or not map or map == target or not map:find("^DeathArea") then return end
	if not (DeathLoopData and DeathLoopData[target]) then
		log("dev goto: unknown House map %s", tostring(target))
		return
	end
	OnlineStash(GOTO_STASH, true)
	thread(function()
		wait(3)
		local waited = 0
		while not IsInputAllowed({}) and waited < 120 do
			wait(0.5)
			waited = waited + 0.5
		end
		local hero = CurrentRun and CurrentRun.Hero
		if not hero or not hero.ObjectId then
			log("dev goto: no hero")
			return
		end
		local door = { ObjectId = hero.ObjectId }
		local args = { Name = target }
		if target == "RoomPreRun" then
			args.HeroStartPoint, args.HeroEndPoint = 40009, 40012
		end
		log("dev goto.flag: %s -> %s (waited %.1f s for input)", map, target, waited)
		DeathAreaSwitchRoom(door, args)
	end)
end

-- Dev switch savetest.flag: once per game process, 8 s after a House map
-- (DeathArea*, RoomPreRun) loaded in the Online gamemode, go through the door
-- function into the same map (DeathLoop.lua DeathAreaSwitchRoom: SaveCheckpoint
-- + load), so a test can check what the save header records (God Mode).
-- Content "count=N" (0.3.0): do it N times (one per map load), e.g. to produce
-- several autosaves of a guest's copy.
local SAVETEST_STASH = "HadesOnline.devSaveTestDone"
function SyncHero.DevSaveTest(map)
	local flag = OnlineFlag("savetest")
	if not flag or not map or not map:find("^DeathArea") and map ~= "RoomPreRun" then return end
	local count = tonumber(flag:match("count=(%d+)")) or 1
	local done = OnlineUnstash(SAVETEST_STASH)
	done = type(done) == "number" and done or (done and 1 or 0)
	if done >= count then return end
	OnlineStash(SAVETEST_STASH, done + 1)
	local delay = tonumber(flag:match("delay_s=(%d+)")) or 8
	thread(function()
		wait(delay)
		-- A queued SaveCheckpoint is only written when the next map loads, so
		-- re-enter the same House map through the door function (save + load).
		local hero = CurrentRun and CurrentRun.Hero or CoopPlayers.GetHero(1)
		if not (hero and hero.ObjectId) then log("dev savetest.flag: no hero") return end
		local args = { Name = map }
		if map == "RoomPreRun" then args.HeroStartPoint, args.HeroEndPoint = 40009, 40012 end
		log("dev savetest.flag %d/%d: DeathAreaSwitchRoom %s -> %s (save + reload; EasyMode %s)", done + 1, count,
			tostring(map), tostring(map), Online.EasyModeText())
		DeathAreaSwitchRoom({ ObjectId = hero.ObjectId }, args)
	end)
end

function SyncHero.Init()
	Online.Handlers.HeroSnap = function(d)
		if d.p ~= Online.RemotePlayerId() then return end
		-- Drop reordered/duplicate snapshots. The peer's sequence restarts at 1 when
		-- its Lua state is rebuilt (it loads a save): a lower number after a silence
		-- of more than a second is a restart, not an old packet.
		local t = OnlineTimeMs()
		local prev = state.remoteSnap
		if prev and d.seq and prev.seq and d.seq <= prev.seq and t - (state.remoteSnapAt or 0) < 1000 then return end
		state.remoteSnapAt = t
		state.remoteSnap = d
		state.remoteSnapNew = true
		state.stats.recv = state.stats.recv + 1
	end
	-- "Loadout" is handled by Online.lua in every Lua state (decision 8).
	local previous = Online.OnSessionState
	Online.OnSessionState = function(session, old, new)
		if previous then previous(session, old, new) end
		if new == "Connected" then state.sentLoadoutKey = nil end
		if new ~= "Connected" then
			SetInput(false, false)
			state.remoteSnap = nil
		end
	end
	Online.Deferred.WhenDefined("map tracking", { "OnAnyLoad" }, function()
		OnAnyLoad {
			function(triggerArgs)
				state.map = triggerArgs and triggerArgs.name
				if state.atMainMenu then log("map %s loaded: leaving main-menu mode", tostring(state.map)) end
				state.atMainMenu = false
				Online.Ticker.Install("map load " .. tostring(state.map))
				SyncHero.DevGoto(state.map)
				SyncHero.DevSaveTest(state.map)
			end
		}
	end)
	Online.Deferred.WhenDefined("main menu (sync)", { "OnMenuOpened" }, function()
		OnMenuOpened {
			"MainMenuScreen",
			function(triggerArgs)
				state.atMainMenu = true
				state.map = nil
				log("main menu opened from a run: remote input off until the next map")
			end
		}
	end)
	-- Offline test only: one line per weapon fired by the local hero or the puppet
	-- (attack/special/cast/dash are weapons in Hades), with the unit's facing.
	Online.Deferred.WhenDefined("fire log", { "OnWeaponFired" }, function()
		OnWeaponFired {
			function(triggerArgs)
				if not Online.Session.offlineTest or not triggerArgs then return end
				local owner = triggerArgs.OwnerTable
				local id = owner and owner.ObjectId or triggerArgs.OwnerId
				if not id then return end
				local h1, h2 = CoopPlayers.GetHero(1), CoopPlayers.GetHero(2)
				local who = (h1 and h1.ObjectId == id) and "hero" or (h2 and h2.ObjectId == id) and "puppet"
					or (CurrentRun and CurrentRun.Hero and CurrentRun.Hero.ObjectId == id) and "hero(ctx)" or nil
				if not who then return end
				owner = { ObjectId = id }
				local loc = GetLocation { Id = owner.ObjectId }
				OnlineLog(string.format("[fire] t=%d %s %s angle=%.0f at (%.0f,%.0f)", OnlineTimeMs(), who,
					tostring(triggerArgs.name), GetAngle { Id = owner.ObjectId } or -1, loc and loc.X or 0, loc and loc.Y or 0))
			end
		}
	end)
	Online.Ticker.Add("sync", SyncHero.Tick)
	log("initialised (HeroSnap %d Hz, deadband %d, factor %.2f, teleport %d)", HERO_SNAP_HZ, CORRECTION_DEADBAND,
		CORRECTION_FACTOR, TELEPORT_DISTANCE)
end

return SyncHero
