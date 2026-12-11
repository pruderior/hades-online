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

-- Decision 11 rule 2: equipping the puppet must not touch the local hero or this
-- PC's GameState. A snapshot of everything the equip code could write, taken
-- before and compared after every puppet create / re-equip.
local function LocalHero()
	return CoopPlayers.GetHero(1) or (CurrentRun and rawget(CurrentRun, "Hero"))
end

local function SortedKeys(t)
	local out = {}
	for k in pairs(type(t) == "table" and t or {}) do out[#out + 1] = tostring(k) end
	table.sort(out)
	return table.concat(out, ",")
end

local function LocalSnapshot()
	local me = LocalHero()
	local traits = {}
	for _, tr in pairs(me and me.Traits or {}) do traits[#traits + 1] = tostring(tr.Name) end
	table.sort(traits)
	local gs = GameState or {}
	local upgrades = {}
	for w, d in pairs(gs.LastWeaponUpgradeData or {}) do
		upgrades[#upgrades + 1] = tostring(w) .. "=" .. tostring(type(d) == "table" and d.Index)
	end
	table.sort(upgrades)
	local lwu = gs.LastInteractedWeaponUpgrade
	return {
		hero = me,
		key = me and LoadoutKey(LocalLoadout(me)) or "none",
		weapons = me and SortedKeys(me.Weapons) or "",
		traits = table.concat(traits, ","),
		award = tostring(gs.LastAwardTrait), assist = tostring(gs.LastAssistTrait),
		lastInteracted = type(lwu) == "table" and (tostring(lwu.WeaponName) .. "/" .. tostring(lwu.ItemIndex)) or tostring(lwu),
		lastInteractedRaw = lwu,
		upgrades = table.concat(upgrades, ","),
		rawRunHero = CurrentRun and rawget(CurrentRun, "Hero"),
	}
end

-- Returns a list of differences ("" if none).
local function SnapshotDiff(a, b)
	local out = {}
	for _, f in ipairs({ "key", "weapons", "traits", "award", "assist", "lastInteracted", "upgrades" }) do
		if a[f] ~= b[f] then out[#out + 1] = string.format("%s '%s' -> '%s'", f, a[f], b[f]) end
	end
	if a.hero ~= b.hero then out[#out + 1] = "local hero table replaced" end
	if a.rawRunHero ~= b.rawRunHero then out[#out + 1] = "raw CurrentRun.Hero changed" end
	return table.concat(out, "; ")
end
SyncHero.LocalSnapshot, SyncHero.SnapshotDiff = LocalSnapshot, SnapshotDiff

local function CheckInvariant(what, before)
	local ok, after = pcall(LocalSnapshot)
	if not ok then
		log("invariant check after %s failed: %s", what, tostring(after))
		return
	end
	local diff = SnapshotDiff(before, after)
	if diff == "" then
		log("invariant ok after %s: local loadout %s unchanged", what, after.key)
	else
		OnlineLog(string.format("[sync] ERROR: %s changed the LOCAL hero/GameState: local loadout before %s after %s; %s",
			what, before.key, after.key, diff))
	end
	return diff, after
end

-- Decision 11 rule 2: everything the game's equip/setup code writes outside the
-- puppet's own table is put back afterwards, on every path (errors included):
-- GameState.LastWeaponUpgradeData[weapon] (the aspect override below),
-- LastInteractedWeaponUpgrade (EquipWeaponUpgrade), LastPickedTraitName
-- (AddTraitToHero), LastAwardTrait / LastAssistTrait, CurrentRun.TraitCache
-- (EquipKeepsake), CurrentRun.InvulnerableFlags / PhasingFlags (SetupAdditional
-- replaces them), CurrentRun.CurrentRoom.AcquiredSlot (AddTraitToHero).
-- override = { weapon = name, aspect = index } or nil.
local function PuppetScope(override, fn, ...)
	local gs, cr = GameState, CurrentRun
	local s = {}
	if gs then
		s.upgrades = gs.LastWeaponUpgradeData
		if override and s.upgrades then s.upgrade = s.upgrades[override.weapon] end
		s.lastInteracted, s.lastPicked = gs.LastInteractedWeaponUpgrade, gs.LastPickedTraitName
		s.award, s.assist = gs.LastAwardTrait, gs.LastAssistTrait
	end
	if cr then
		s.traitCacheRef = rawget(cr, "TraitCache")
		if s.traitCacheRef then
			s.traitCache = {}
			for k, v in pairs(s.traitCacheRef) do s.traitCache[k] = v end
		end
		s.invul, s.phasing = rawget(cr, "InvulnerableFlags"), rawget(cr, "PhasingFlags")
		s.room = rawget(cr, "CurrentRoom")
		s.slot = s.room and s.room.AcquiredSlot
	end
	if override and s.upgrades then
		s.upgrades[override.weapon] = { Index = override.aspect }
	end
	local results = { pcall(fn, ...) }
	if gs then
		if override and s.upgrades then s.upgrades[override.weapon] = s.upgrade end
		gs.LastInteractedWeaponUpgrade, gs.LastPickedTraitName = s.lastInteracted, s.lastPicked
		gs.LastAwardTrait, gs.LastAssistTrait = s.award, s.assist
	end
	if cr then
		if s.traitCacheRef then
			for k in pairs(s.traitCacheRef) do s.traitCacheRef[k] = nil end
			for k, v in pairs(s.traitCache) do s.traitCacheRef[k] = v end
		end
		rawset(cr, "TraitCache", s.traitCacheRef)
		rawset(cr, "InvulnerableFlags", s.invul)
		rawset(cr, "PhasingFlags", s.phasing)
		if s.room then s.room.AcquiredSlot = s.slot end
	end
	if not results[1] then
		error(results[2], 0)
	end
	return table.unpack(results, 2)
end

-- For coop/CoopPlayers.lua (the puppet unit's setup when a map loads).
-- Global function on purpose (functions are not saved).
function HadesOnlinePuppetScope(what, fn, ...)
	local okBefore, before = pcall(LocalSnapshot)
	local results = { pcall(PuppetScope, nil, fn, ...) }
	if okBefore then CheckInvariant(what, before) end
	if not results[1] then
		error(results[2], 0)
	end
	return table.unpack(results, 2)
end

-- Used by coop/CoopPlayers.lua for every puppet hero it creates.
-- Global function on purpose (functions are not saved; tables would be).
-- The hero always records the loadout key it was made for (also when the remote
-- loadout failed and the defaults were used), so ApplyLoadoutToPuppet tries
-- every key only once.
local CreatePuppetHeroUnchecked
function HadesOnlineCreatePuppetHero(playerId, args)
	local okBefore, before = pcall(LocalSnapshot)
	local hero = CreatePuppetHeroUnchecked(playerId, args)
	if okBefore then CheckInvariant("puppet hero creation", before) end
	return hero
end

-- The puppet before (or without) a valid remote loadout: the first melee weapon,
-- aspect 1, no keepsake, no assist - nothing taken from this PC's GameState
-- (the coop fork's callers pass GameState.LastAwardTrait / LastAssistTrait,
-- which are the LOCAL player's choices; decision 11 rule 2).
local function DefaultPuppetArgs()
	return { keepsake = nil, assist = nil, weaponName = WeaponSets.HeroMeleeWeapons[1], weaponVariant = 1, noDefaults = true }
end

CreatePuppetHeroUnchecked = function(playerId, args)
	local lo = playerId == 2 and SanitizeLoadout(RemoteLoadout()) or nil
	if playerId ~= 2 then
		return HeroEx.CreateFreshHero(args)
	end
	local default = DefaultPuppetArgs()
	if not lo or not lo.weapon then
		return PuppetScope({ weapon = default.weaponName, aspect = 1 }, HeroEx.CreateFreshHero, default)
	end
	local remoteArgs = {
		keepsake = lo.keepsake,
		assist = lo.assist,
		weaponName = lo.weapon,
		weaponVariant = lo.aspect,
		noDefaults = true,
	}
	-- EquipWeaponUpgrade reads the aspect from GameState.LastWeaponUpgradeData
	-- (this PC's save): PuppetScope overrides it for the duration of the creation
	-- and restores it (and everything else the equip code writes) afterwards.
	local ok, hero = pcall(PuppetScope, { weapon = lo.weapon, aspect = lo.aspect }, HeroEx.CreateFreshHero, remoteArgs)
	local key = LoadoutKey(lo)
	if not ok then
		log("puppet hero with remote loadout %s failed (%s); using defaults (not retried)", key, tostring(hero))
		hero = PuppetScope({ weapon = default.weaponName, aspect = 1 }, HeroEx.CreateFreshHero, default)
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
	local okBefore, before = pcall(LocalSnapshot)
	local unit = puppet.ObjectId
	local oldWeapon = HeroEx.GetWeapon(puppet)
	local hero = HadesOnlineCreatePuppetHero(2, DefaultPuppetArgs())
	hero.HadesOnlineLoadout = key
	CoopPlayers.PlayerUnitIdToHero[unit] = hero
	CoopPlayers.CoopHeroes[2] = hero
	CurrentRun.Hero2 = hero
	PuppetScope(nil, function()
		if oldWeapon then
			UnequipWeapon { DestinationId = unit, Names = { oldWeapon }, UnloadPackages = false }
		end
		HeroContext.RunWithHeroContext(hero, GameModifed.SetupAdditional, CurrentRun, nil, hero, unit)
	end)
	SetUntargetable { Id = unit }
	SetUnitProperty { DestinationId = unit, Property = "FriendlyToPlayer", Value = true }
	state.stats.reequips = state.stats.reequips + 1
	log("puppet re-equipped: %s -> %s (re-equip #%d)", tostring(oldWeapon), key, state.stats.reequips)
	if okBefore then CheckInvariant("puppet re-equip #" .. state.stats.reequips, before) end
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

-- Dev switch puppetpos.flag (deploy.ps1 -PuppetPos "<steps>"): after a map load
-- in the Online gamemode, teleport the PUPPET (not the local hero) onto
-- objects, to test decision 11 rule 1 on one PC. Steps, space-separated:
--   <seconds>:door:<objectId>   e.g. 12:door:391697 (RoomPreRun bedroom door)
--   <seconds>:kit:<WeaponName>  the weapon rack of that weapon (MapState.WeaponKits)
--   <seconds>:id:<objectId>     any object
-- Seconds count from the map load. Every step logs the puppet's and the local
-- hero's distance to the target. Once per map load.
function SyncHero.DevPuppetPos(map)
	local flag = OnlineFlag("puppetpos")
	if not flag or not map then return end
	local steps = {}
	for t, kind, arg in flag:gmatch("(%d+):(%a+):([%w_]+)") do
		steps[#steps + 1] = { t = tonumber(t), kind = kind, arg = arg }
	end
	if #steps == 0 then return end
	log("dev puppetpos.flag on %s: %d step(s) (%s)", map, #steps, flag:gsub("%s+$", ""))
	thread(function()
		local elapsed = 0
		for _, s in ipairs(steps) do
			if s.t > elapsed then
				wait(s.t - elapsed)
				elapsed = s.t
			end
			if state.map ~= map then log("dev puppetpos: map changed to %s, stop", tostring(state.map)) return end
			local puppet = CoopPlayers.GetHero(2)
			local me = CoopPlayers.GetHero(1)
			local target
			if s.kind == "kit" then
				for kitId, data in pairs(MapState and MapState.WeaponKits or {}) do
					if data and data.Name == s.arg then target = kitId end
				end
			else
				target = tonumber(s.arg)
			end
			if not (puppet and puppet.ObjectId and target) then
				log("dev puppetpos: step %s:%s: no puppet or no target", s.kind, s.arg)
			else
				local tl = GetLocation { Id = target }
				Teleport { Id = puppet.ObjectId, DestinationId = target }
				wait(0.1)
				local pl = GetLocation { Id = puppet.ObjectId }
				local hl = me and me.ObjectId and GetLocation { Id = me.ObjectId }
				local function d(a, b) return (a and b and a.X and b.X) and math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2) or -1 end
				log("dev puppetpos: puppet %s -> %s %s (id %s at %.0f,%.0f): puppet at %.0f,%.0f (d=%.0f), local hero at "
					.. "%.0f,%.0f (d=%.0f)", tostring(puppet.ObjectId), s.kind, s.arg, tostring(target), tl and tl.X or 0,
					tl and tl.Y or 0, pl and pl.X or 0, pl and pl.Y or 0, d(pl, tl), hl and hl.X or 0, hl and hl.Y or 0, d(hl, tl))
			end
		end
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

-- DIAG (0.3.1 investigation): who changes the local hero's loadout.
local diag = { key = nil, tbl = nil }
local function Role(hero)
	if hero == nil then return "nil" end
	if hero == CoopPlayers.GetHero(1) then return "main" end
	if hero == CoopPlayers.GetHero(2) then return "puppet" end
	return "other(" .. tostring(hero) .. ")"
end
SyncHero.Role = Role
local function Weapons(hero)
	if not hero or type(hero.Weapons) ~= "table" then return "?" end
	local t = {}
	for k in pairs(hero.Weapons) do t[#t + 1] = tostring(k) end
	table.sort(t)
	return table.concat(t, ",")
end
SyncHero.Weapons = Weapons
local function Trace()
	if type(debug) == "table" and type(debug.traceback) == "function" then
		local tb = debug.traceback("", 3) or ""
		tb = tb:gsub("\n%s*", " <- "):gsub("stack traceback:", "")
		return tb:sub(1, 900)
	end
	return "(no traceback)"
end
SyncHero.Trace = Trace
local function DiagLocalWatch(me)
	if not me then return end
	local key = LoadoutKey(LocalLoadout(me))
	if key ~= diag.key or me ~= diag.tbl then
		OnlineLog(string.format("[diag] local hero loadout %s -> %s (table %s%s; weapons %s; raw CurrentRun.Hero %s; ctx hero %s)",
			tostring(diag.key), key, tostring(me), me ~= diag.tbl and " NEW" or "", Weapons(me),
			Role(rawget(CurrentRun or {}, "Hero")), Role(CurrentRun and CurrentRun.Hero)))
		diag.key, diag.tbl = key, me
	end
end
local function DiagWrap(name)
	local f = rawget(_G, name)
	if type(f) ~= "function" then return end
	_G[name] = function(...)
		local a = select(1, ...)
		local what = type(a) == "table" and (a.Name or a.WeaponName or tostring(a)) or tostring(a)
		OnlineLog(string.format("[diag] %s(%s) ctx hero %s weapons %s | %s", name, tostring(what),
			Role(CurrentRun and CurrentRun.Hero), Weapons(CurrentRun and CurrentRun.Hero), Trace()))
		return f(...)
	end
end

function SyncHero.Init()
	-- Decision 11 rule 1: the second hero is the remote player's display-only puppet.
	CoopPlayers.OnlinePuppets = true
	local diagFlag = OnlineFlag("diag")
	if diagFlag and diagFlag:find("noguard", 1, true) then
		CoopPlayers.PuppetGuardDisabled = true
		OnlineLog("[diag] diag.flag noguard: the puppet interaction gate is OFF (reproduces 0.3.0)")
	end
	if diagFlag then
		for _, n in ipairs({ "EquipPlayerWeapon", "EquipWeaponUpgrade", "UnequipWeaponUpgrade", "PickupWeaponKit",
			"DeathAreaSwitchRoom", "GatherAndEquipWeapons", "CreateNewHero", "SetupHeroObject" }) do
			Online.Deferred.WhenDefined("diag " .. n, { n }, function() DiagWrap(n) end)
		end
		Online.Ticker.Add("diag", function() pcall(DiagLocalWatch, CoopPlayers.GetHero(1)) end)
		OnlineLog("[diag] diag.flag: weapon/door function logging ON")
	end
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
				SyncHero.DevPuppetPos(state.map)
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
