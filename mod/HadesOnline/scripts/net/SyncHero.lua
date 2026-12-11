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
--     the remote player's loadout.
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
local STATS_LOG_MS = 5000
local REMOTE_LOADOUT_STASH = "HadesOnline.RemoteLoadout"

local state = {
	inputOn = false,
	map = nil,
	lastSnapSent = 0,
	snapSeq = 0,
	remoteSnap = nil,
	remoteSnapNew = false,
	lastLoadoutCheck = 0,
	sentLoadoutKey = nil,
	remoteLoadout = OnlineUnstash(REMOTE_LOADOUT_STASH),
	stats = { sent = 0, recv = 0, smooth = 0, teleport = 0, skippedMap = 0, lastDrift = 0 },
	lastStatsLog = 0,
}

local function log(fmt, ...)
	OnlineLog(string.format("[sync] " .. fmt, ...))
end

local function LoadoutKey(lo)
	if type(lo) ~= "table" then return "none" end
	return table.concat({ tostring(lo.weapon), tostring(lo.aspect), tostring(lo.keepsake), tostring(lo.assist) }, "|")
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
function HadesOnlineCreatePuppetHero(playerId, args)
	local lo = playerId == 2 and SanitizeLoadout(state.remoteLoadout) or nil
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
	if not ok then
		log("puppet hero with remote loadout failed (%s); using defaults", tostring(hero))
		return HeroEx.CreateFreshHero(args)
	end
	hero.HadesOnlineLoadout = LoadoutKey(lo)
	log("puppet hero created with remote loadout %s", hero.HadesOnlineLoadout)
	return hero
end

local function ApplyLoadoutToPuppet()
	local puppet = CoopPlayers.GetHero(2)
	if not puppet or not puppet.ObjectId or puppet.IsDead then return end
	local key = LoadoutKey(SanitizeLoadout(state.remoteLoadout))
	if puppet.HadesOnlineLoadout == key then return end
	local unit = puppet.ObjectId
	local oldWeapon = HeroEx.GetWeapon(puppet)
	local hero = HadesOnlineCreatePuppetHero(2, {
		keepsake = GameState.LastAwardTrait, assist = GameState.LastAssistTrait,
		weaponName = WeaponSets.HeroMeleeWeapons[1], weaponVariant = 1,
	})
	CoopPlayers.PlayerUnitIdToHero[unit] = hero
	CoopPlayers.CoopHeroes[2] = hero
	CurrentRun.Hero2 = hero
	if oldWeapon then
		UnequipWeapon { DestinationId = unit, Names = { oldWeapon }, UnloadPackages = false }
	end
	HeroContext.RunWithHeroContext(hero, GameModifed.SetupAdditional, CurrentRun, nil, hero, unit)
	SetUntargetable { Id = unit }
	SetUnitProperty { DestinationId = unit, Property = "FriendlyToPlayer", Value = true }
	log("puppet re-equipped: %s -> %s", tostring(oldWeapon), key)
	return true
end

local function SetInput(on)
	if on == state.inputOn then return end
	if on then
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
	OnlineInputEnable(on, on)
	state.inputOn = on
	local s = OnlineInputStats()
	log("remote input %s (source %s, slot %s, player id %s, hook %s)", on and "ON" or "OFF", tostring(s.source),
		tostring(s.slot), tostring(s.playerId), tostring(s.hooked))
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
			.. "packets %d/%d recv %d injected %d lost %d skipped %d held %d late %d dup %d depth %d",
			tostring(state.map), state.stats.sent, state.stats.recv, state.stats.smooth, state.stats.teleport,
			state.stats.lastDrift, s.framesSent, s.packetsSent, s.packetsReceived, s.framesReceived, s.injected,
			s.lost, s.skipped, s.held, s.late, s.duplicates, s.bufferDepth)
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
		SetInput(false)
		return
	end

	SetInput(connected and puppetUnit ~= nil)
	if not connected then return end
	if puppetUnit then
		local ok, err = pcall(DisablePuppetAutoLock, puppet, puppetUnit, me, false)
		if not ok then log("auto-lock check failed: %s", tostring(err)) end
	end
	if session.offlineTest then
		-- Echo/demo: the puppet mirrors this PC's loadout (the same path a received
		-- "Loadout" message takes), so both heroes fire the same weapons.
		local t = OnlineTimeMs()
		if me and puppetUnit and t - state.lastLoadoutCheck >= LOADOUT_CHECK_MS then
			state.lastLoadoutCheck = t
			local lo = LocalLoadout(me)
			if LoadoutKey(lo) ~= LoadoutKey(state.remoteLoadout) then
				state.remoteLoadout = lo
				log("offline test: puppet mirrors the local loadout %s", LoadoutKey(lo))
			end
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
		if ApplyLoadoutToPuppet() then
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
			.. "input sent %d recv %d injected %d dropped %d depth %d; RTT %s ms",
			tostring(state.map), state.stats.sent, state.stats.recv, state.stats.smooth, state.stats.teleport,
			state.stats.skippedMap, state.stats.lastDrift, s.framesSent, s.framesReceived, s.injected, s.dropped,
			s.bufferDepth, tostring(session.rttMs))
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
local SAVETEST_STASH = "HadesOnline.devSaveTestDone"
function SyncHero.DevSaveTest(map)
	if not OnlineFlag("savetest") or OnlineUnstash(SAVETEST_STASH) or not map or not map:find("^DeathArea")
		and map ~= "RoomPreRun" then return end
	OnlineStash(SAVETEST_STASH, true)
	local delay = tonumber((OnlineFlag("savetest") or ""):match("delay_s=(%d+)")) or 8
	thread(function()
		wait(delay)
		-- A queued SaveCheckpoint is only written when the next map loads, so
		-- re-enter the same House map through the door function (save + load).
		local hero = CurrentRun and CurrentRun.Hero or CoopPlayers.GetHero(1)
		if not (hero and hero.ObjectId) then log("dev savetest.flag: no hero") return end
		local args = { Name = map }
		if map == "RoomPreRun" then args.HeroStartPoint, args.HeroEndPoint = 40009, 40012 end
		log("dev savetest.flag: DeathAreaSwitchRoom %s -> %s (save + reload; EasyMode %s)", tostring(map), tostring(map),
			Online.EasyModeText())
		DeathAreaSwitchRoom({ ObjectId = hero.ObjectId }, args)
	end)
end

function SyncHero.Init()
	Online.Handlers.HeroSnap = function(d)
		if d.p ~= Online.RemotePlayerId() then return end
		if state.remoteSnap and d.seq and state.remoteSnap.seq and d.seq <= state.remoteSnap.seq then return end
		state.remoteSnap = d
		state.remoteSnapNew = true
		state.stats.recv = state.stats.recv + 1
	end
	Online.Handlers.Loadout = function(d)
		if d.p ~= Online.RemotePlayerId() then return end
		state.remoteLoadout = { weapon = d.weapon, aspect = d.aspect, keepsake = d.keepsake, assist = d.assist }
		OnlineStash(REMOTE_LOADOUT_STASH, state.remoteLoadout)
		log("received remote loadout %s", LoadoutKey(state.remoteLoadout))
	end
	local previous = Online.OnSessionState
	Online.OnSessionState = function(session, old, new)
		if previous then previous(session, old, new) end
		if new == "Connected" then state.sentLoadoutKey = nil end
		if new ~= "Connected" then SetInput(false) end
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
