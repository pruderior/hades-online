--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- In-run hero sync (M1, 0.4.0: up to 3 remote players), loaded only in the
-- "Online" gamemode. Everything below is per remote player (network player id
-- 1..4, DESIGN.md 6.1 decision 12); its puppet is coop player
-- Online.CoopIndexOf(id) (2..4) with its own virtual pad slot.
--
--   * Puppets: one per remote player in the session (Session roster). The coop
--     fork creates them where it always did (House courtyard, room entrance);
--     a player who joins or leaves while this PC is on such a map gets / loses
--     exactly its puppet here, nobody else's is touched.
--   * Remote input: while connected and this PC's hero exists, the native input
--     module captures this PC's input; each puppet's frames are injected into
--     its own virtual pad slot. Injection per player is blocked while that
--     player's HeroSnaps stopped (stalled) or are on another map (room sync is M2).
--   * Loadout: weapon, aspect, keepsake, assist of the local hero are sent
--     (reliable "Loadout") whenever they change; each puppet is (re)created
--     with its player's loadout (decision 8 re-equip rules, per player).
--   * HeroSnap: position, facing, health, max health and dead of the local hero
--     at Sync.HeroSnapHz (unreliable; the host relays it to the other guests).
--     The receiver corrects that player's puppet (deadband / fraction /
--     teleport) and updates its health bar (decision 14, HealthBars.lua).
--   * Decision 11 holds for every puppet: no local interaction
--     (CoopPlayers.InteractionAllowed), PuppetScope + invariant check around
--     every creation / re-equip.
--
-- Rooms: SyncRoom.lua (M2 stage 1); enemies: SyncEnemy.lua (M2 stage 2).
--

local Online = ModRequire "Online.lua"
local HealthBars = ModRequire "HealthBars.lua"
local FirePairing = ModRequire "FirePairing.lua"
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
local REEQUIP_MIN_INTERVAL_MS = 1000 -- decision 8: at most one re-equip per second (per player)
local SNAP_STALL_MS = 3000           -- no HeroSnap from a player for this long: its input is not injected
local STATS_LOG_MS = 5000

local state = {
	capture = false,
	inject = false,
	map = nil,
	lastSnapSent = 0,
	snapSeq = 0,
	lastLoadoutCheck = 0,
	sentLoadoutKey = nil,
	-- Offline test only: the local loadout mirrored to the puppet.
	offlineLoadout = nil,
	sent = 0,
	lastStatsLog = 0,
	players = {}, -- [netId] = per-player state (PlayerState)
}
SyncHero.state = state

local function log(fmt, ...)
	OnlineLog(string.format("[sync] " .. fmt, ...))
end

local function PlayerState(netId)
	local p = state.players[netId]
	if not p then
		p = {
			id = netId,
			remoteSnap = nil, remoteSnapNew = false, snapAt = nil,
			injectBlock = nil, inject = nil, registeredSlot = nil,
			lastReequipMs = -1e9,
			pairing = FirePairing.new(), -- decision 18: HeroFire vs. the puppet's own fires
			stats ={ recv = 0, smooth = 0, teleport = 0, skippedMap = 0, lastDrift = 0, reequips = 0, fired = 0 },
		}
		state.players[netId] = p
	end
	return p
end
SyncHero.PlayerState = PlayerState

local LoadoutKey = Online.LoadoutKey

-- Dev switch noloadout.flag (with demo/echo): the offline test does NOT mirror
-- the local loadout (the "no remote loadout yet" path of a real session).
local devNoLoadout = OnlineFlag("noloadout") ~= nil
-- Dev (diag.flag / loopback.flag): one line per injected button change and per
-- puppet fire, to compare taps and fires by time.
local devFireLog = OnlineFlag("diag") ~= nil or OnlineFlag("loopback") ~= nil

-- The network player of a puppet (coop index 2..4).
local function NetIdOfCoop(coop)
	if Online.Session.offlineTest then return coop end
	return Online.NetIdOfCoop(coop)
end

local function CoopOfNetId(netId)
	if Online.Session.offlineTest then return netId end
	return Online.CoopIndexOf(netId)
end

-- The remote players that should have a puppet: the session's (offline test: 2).
local function RemoteIds()
	if Online.Session.offlineTest then return { 2 } end
	return Online.RemotePlayerIds()
end

-- The loadout a puppet should have: its player's, or in the offline test the
-- mirrored local one (none with noloadout.flag).
local function RemoteLoadout(netId)
	if Online.Session.offlineTest then
		return state.offlineLoadout
	end
	return Online.RemoteLoadout(netId)
end

-- "Down" for the other players' health bars (HeroSnap.dead). hero.IsDead alone
-- is wrong: the game keeps it true for the whole stay in the House (it is set by
-- the death that brought the hero there and cleared when the next run starts),
-- so in 0.4.0 every bar in the House read "(down)". Down = dead during a run.
local function LocalHeroDown(hero)
	if not hero or not hero.IsDead then return false end
	if CurrentDeathAreaRoom ~= nil then return false end
	-- the same by map name, in case the global is not set yet right after a load
	return not (type(DeathLoopData) == "table" and state.map ~= nil and DeathLoopData[state.map] ~= nil)
end

-- One log line whenever the sent "down" flag changes (with the raw IsDead).
local function LocalHeroDownLogged(hero)
	local down = LocalHeroDown(hero)
	local key = tostring(down) .. "/" .. tostring(hero and hero.IsDead) .. "/" .. tostring(state.map)
	if state.downKey ~= key then
		state.downKey = key
		log("local hero: HeroSnap dead=%s (IsDead %s, map %s, CurrentDeathAreaRoom %s)", tostring(down),
			tostring(hero and hero.IsDead), tostring(state.map), CurrentDeathAreaRoom ~= nil and "set" or "nil")
	end
	return down
end

-- Decision 19: the pause menu is open on this PC during the session (native).
local function LocalPaused()
	local ok, f = pcall(OnlineFocusInfo)
	return ok and type(f) == "table" and f.paused == true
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

-- Decision 11 rule 2: equipping a puppet must not touch the local hero or this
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
-- puppet's own table is put back afterwards, on every path (errors included).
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

-- For coop/CoopPlayers.lua (a puppet unit's setup). Global function on purpose
-- (functions are not saved).
function HadesOnlinePuppetScope(what, fn, ...)
	local okBefore, before = pcall(LocalSnapshot)
	local results = { pcall(PuppetScope, nil, fn, ...) }
	if okBefore then CheckInvariant(what, before) end
	if not results[1] then
		error(results[2], 0)
	end
	return table.unpack(results, 2)
end

-- Used by coop/CoopPlayers.lua for every puppet hero it creates (playerId is
-- the coop index 2..4). Global function on purpose (functions are not saved).
-- The hero always records the loadout key it was made for, so
-- ApplyLoadoutToPuppet tries every key only once.
local CreatePuppetHeroUnchecked
function HadesOnlineCreatePuppetHero(playerId, args)
	local okBefore, before = pcall(LocalSnapshot)
	local hero = CreatePuppetHeroUnchecked(playerId, args)
	if okBefore then CheckInvariant("puppet hero creation (coop player " .. tostring(playerId) .. ")", before) end
	return hero
end

-- The puppet before (or without) a valid remote loadout: the first melee weapon,
-- aspect 1, no keepsake, no assist - nothing taken from this PC's GameState.
local function DefaultPuppetArgs()
	return { keepsake = nil, assist = nil, weaponName = WeaponSets.HeroMeleeWeapons[1], weaponVariant = 1, noDefaults = true }
end

CreatePuppetHeroUnchecked = function(playerId, args)
	if playerId == 1 then
		return HeroEx.CreateFreshHero(args)
	end
	local netId = NetIdOfCoop(playerId)
	local lo = SanitizeLoadout(RemoteLoadout(netId))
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
		log("puppet of player %d with loadout %s failed (%s); using defaults (not retried)", netId, key, tostring(hero))
		hero = PuppetScope({ weapon = default.weaponName, aspect = 1 }, HeroEx.CreateFreshHero, default)
	else
		log("puppet of player %d (coop player %d) created with loadout %s", netId, playerId, key)
	end
	hero.HadesOnlineLoadout = key
	return hero
end

-- Called every tick (network and offline test alike). Cheap when nothing changes.
local function ApplyLoadoutToPuppet(netId)
	local coop = CoopOfNetId(netId)
	local puppet = CoopPlayers.GetHero(coop)
	if not puppet or not puppet.ObjectId or puppet.IsDead then return end
	-- No remote loadout with a weapon: keep the default puppet.
	local lo = SanitizeLoadout(RemoteLoadout(netId))
	if not lo or not lo.weapon then return end
	local key = LoadoutKey(lo)
	if puppet.HadesOnlineLoadout == key then return end
	local ps = PlayerState(netId)
	local t = OnlineTimeMs()
	if t - ps.lastReequipMs < REEQUIP_MIN_INTERVAL_MS then return end
	ps.lastReequipMs = t
	-- Record the key on the current hero first: whatever fails below, this key
	-- is not tried again.
	puppet.HadesOnlineLoadout = key
	local okBefore, before = pcall(LocalSnapshot)
	local unit = puppet.ObjectId
	local oldWeapon = HeroEx.GetWeapon(puppet)
	local hero = HadesOnlineCreatePuppetHero(coop, DefaultPuppetArgs())
	hero.HadesOnlineLoadout = key
	CoopPlayers.PlayerUnitIdToHero[unit] = hero
	CoopPlayers.CoopHeroes[coop] = hero
	CurrentRun["Hero" .. coop] = hero
	PuppetScope(nil, function()
		if oldWeapon then
			UnequipWeapon { DestinationId = unit, Names = { oldWeapon }, UnloadPackages = false }
		end
		HeroContext.RunWithHeroContext(hero, GameModifed.SetupAdditional, CurrentRun, nil, hero, unit)
	end)
	SetUntargetable { Id = unit }
	SetUnitProperty { DestinationId = unit, Property = "FriendlyToPlayer", Value = true }
	ps.stats.reequips = ps.stats.reequips + 1
	log("puppet of player %d re-equipped: %s -> %s (re-equip #%d)", netId, tostring(oldWeapon), key, ps.stats.reequips)
	if okBefore then CheckInvariant("puppet re-equip of player " .. netId .. " #" .. ps.stats.reequips, before) end
	return true
end


---------------------------------------------------------------- 0.6.11: the others' boons on their puppets

-- A puppet fired its weapon without the owner's boons: the others saw plain attacks (no Ares rift for a cast, no
-- Zeus swipe, ...), and a curse the owner's boon put on an enemy could not be repeated from the puppet (the
-- effect is part of the boon's weapon data, which the puppet did not have).
-- 0.6.13: each PC sends every trait of its hero that changes weapons ("HeroBoons"): the boons of attack, special,
-- cast and dash, the other boons with weapon changes (jolted, exposed, ...) and the Daedalus hammer upgrades, each
-- with the NUMBERS its hero really has (rarity, Pom levels: the processed ChangeValue of each property change, by
-- its index in TraitData). On the other PCs the puppet's weapons get all of those property changes, in the
-- owner's order, as the game's ApplyTraitUpgrade does: projectiles, graphics, fire effects, and the curses'
-- strength, duration and stack limit. Not applied: Lua-side values (a puppet's hits deal nothing: the owner's PC
-- decides), and on the host the curses' "Active" switch (its enemies get a guest's curses from the guest's own
-- reports, one per stack: SyncEnemy EnemyEffect). A puppet's unit is new on every map: everything goes on again
-- there. A boon taken mid-room goes on at once; one whose numbers changed mid-room (a Pom) is right from the next room.
local SKIP_SLOTS = { Keepsake = true, Assist = true, Aspect = true } -- the puppet has these from the loadout
local WEAPON_KEYS = { "PreEquipWeapons", "AddOnHitWeapons", "AddOnDamageWeapons", "AddOnSlamWeapons", "AddOnFireWeapons" }
local remoteBoons = {} -- [netId] = { sig = "...", names = "A,B", list = { { n = name, v = {i, value, ...}, c = {i, type, ...} } } }
local boonGod -- [trait name] = the god's loot name (its package has the boon's art)

local function WeaponChange(pc)
	return type(pc) == "table" and (pc.WeaponName ~= nil or pc.WeaponNames ~= nil)
		and (pc.WeaponProperty ~= nil or pc.ProjectileProperty ~= nil or pc.EffectProperty ~= nil)
end

-- this PC's hero's traits that change weapons, in its own order, with their processed numbers
local function LocalBoons(me)
	local list, names, parts = {}, {}, {}
	-- (in the hero's own order; the list may have holes)
	local keys = {}
	for k in pairs(me and me.Traits or {}) do if type(k) == "number" then keys[#keys + 1] = k end end
	table.sort(keys)
	for _, k in ipairs(keys) do
		local tr = me.Traits[k]
		local n = type(tr) == "table" and tr.Name
		local raw = n and TraitData and TraitData[n]
		if raw and type(raw.PropertyChanges) == "table" and type(tr.PropertyChanges) == "table" and not SKIP_SLOTS[raw.Slot or ""]
			and not raw.MetaUpgrade and n ~= "GodModeTrait" then
			local v, c, any = {}, {}, false
			for i, pc in ipairs(tr.PropertyChanges) do
				if WeaponChange(pc) then
					any = true
					if type(pc.ChangeValue) == "number" then
						v[#v + 1] = i
						v[#v + 1] = math.floor(pc.ChangeValue * 10000 + 0.5) / 10000
					end
					local rawPc = raw.PropertyChanges[i]
					if type(pc.ChangeType) == "string" and (type(rawPc) ~= "table" or rawPc.ChangeType ~= pc.ChangeType) then
						c[#c + 1] = i
						c[#c + 1] = pc.ChangeType
					end
				end
			end
			if any then
				list[#list + 1] = { n = n, v = v, c = c }
				names[#names + 1] = n
				parts[#parts + 1] = n .. ":" .. table.concat(v, ",") .. ":" .. table.concat(c, ",")
			end
		end
	end
	return list, table.concat(names, ","), table.concat(parts, ";")
end

local function BoonGod(traitName)
	if not boonGod then
		boonGod = {}
		for lootName, loot in pairs(LootData or {}) do
			if type(loot) == "table" and loot.GodLoot then
				for _, list in ipairs({ loot.WeaponUpgrades, loot.Traits, loot.PriorityUpgrades, loot.LinkedUpgrades }) do
					for k, n in pairs(type(list) == "table" and list or {}) do
						if type(n) == "string" then boonGod[n] = lootName end
						if type(k) == "string" then boonGod[k] = lootName end
					end
				end
			end
		end
	end
	return boonGod[traitName]
end

Online.Handlers.HeroBoons = function(d, session)
	if not Online.IsRemoteId(d.p) or type(d.t) ~= "table" then return end
	local list, names, parts = {}, {}, {}
	for _, e in ipairs(d.t) do
		if type(e) == "table" and type(e.n) == "string" and TraitData and TraitData[e.n] then
			local v, c = type(e.v) == "table" and e.v or {}, type(e.c) == "table" and e.c or {}
			list[#list + 1] = { n = e.n, v = v, c = c }
			names[#names + 1] = e.n
			parts[#parts + 1] = e.n .. ":" .. table.concat(v, ",") .. ":" .. table.concat(c, ",")
		end
	end
	local sig = table.concat(parts, ";")
	if remoteBoons[d.p] and remoteBoons[d.p].sig == sig then return end
	remoteBoons[d.p] = { sig = sig, names = table.concat(names, ","), list = list }
	log("boons of player %d: %s", d.p, #names > 0 and table.concat(names, ",") or "none")
end

-- The property changes of one of the owner's traits for this puppet: this PC's TraitData entry with the owner's
-- numbers. `owned`: the trait names the owner has (its boons and what the puppet has from the loadout): a change
-- for one aspect or for a second boon (TraitName) goes on only with that trait.
local function PuppetChanges(entry, owned, repeated)
	local raw = TraitData[entry.n]
	if not raw or type(raw.PropertyChanges) ~= "table" then return {} end
	local values, types = {}, {}
	for j = 1, #entry.v - 1, 2 do values[entry.v[j]] = entry.v[j + 1] end
	for j = 1, #entry.c - 1, 2 do types[entry.c[j]] = entry.c[j + 1] end
	local host = Online.Session.role == "host"
	local out = {}
	for i, rawPc in ipairs(raw.PropertyChanges) do
		if WeaponChange(rawPc) and (rawPc.TraitName == nil or owned[rawPc.TraitName])
			and not (host and rawPc.EffectProperty == "Active") then
			local c = {}
			for k, x in pairs(rawPc) do c[k] = x end
			c.TraitName = nil
			if values[i] ~= nil then c.ChangeValue = values[i] end
			if types[i] ~= nil then c.ChangeType = types[i] end
			-- (the game's ApplyTraitUpgrade: a change whose type the trait data leaves open is absolute the first
			-- time and added for a second trait of the same name)
			if c.ChangeType and not rawPc.ChangeType and not rawPc.DeriveValueFrom then c.ChangeType = repeated and "Add" or "Absolute" end
			local t = type(c.ChangeValue)
			if t == "number" or t == "string" or t == "boolean" then out[#out + 1] = c end
		end
	end
	return out
end

local function ApplyBoonsToPuppet(netId, puppet, unit)
	local rb = remoteBoons[netId]
	if not rb or not unit then return end
	-- 0.6.12: again on every map (a puppet's unit is made anew there, its weapons plain again), a moment after
	-- the load (the puppet's own setup first)
	if OnlineTimeMs() - (state.mapAt or 0) < 1200 then return end
	local base = tostring(state.mapLoads or 0) .. "|" .. tostring(unit)
	local st = puppet.HadesOnlineBoons
	if not st or st.base ~= base then
		st = { base = base, done = {}, sig = nil, changedLogged = false }
		puppet.HadesOnlineBoons = st
	end
	if st.sig == rb.sig then return end
	st.sig = rb.sig
	-- (what the puppet has itself, from the loadout: its aspect, keepsake, companion: applied by its own setup)
	local owned, own = {}, {}
	for _, tr in pairs(puppet.Traits or {}) do
		if type(tr) == "table" and tr.Name then owned[tr.Name], own[tr.Name] = true, true end
	end
	for _, e in ipairs(rb.list) do owned[e.n] = true end
	local applied, packages, seen, later = {}, {}, {}, 0
	for _, e in ipairs(rb.list) do
		local nth = (seen[e.n] or 0) + 1
		seen[e.n] = nth
		local id = e.n .. "#" .. nth
		local sig = table.concat(e.v, ",") .. ":" .. table.concat(e.c, ",")
		if own[e.n] then
			-- already on the puppet
		elseif st.done[id] == nil then
			st.done[id] = sig
			local changes = PuppetChanges(e, owned, nth > 1)
			local god = BoonGod(e.n)
			if god and not packages[god] then
				packages[god] = true
				pcall(LoadPackages, { Names = { god } })
			end
			local raw = TraitData[e.n]
			local ok, err = pcall(PuppetScope, nil, function()
				-- the weapons the trait brings (a lightning bolt, a rift, ...): its changes act on them too
				for _, key in ipairs(WEAPON_KEYS) do
					for _, w in pairs(type(raw[key]) == "table" and raw[key] or {}) do
						if type(w) == "string" then EquipWeapon({ Name = w, DestinationId = unit }) end
					end
				end
				if #changes > 0 then HeroContext.RunWithHeroContext(puppet, ApplyUnitPropertyChanges, puppet, changes, false) end
			end)
			applied[#applied + 1] = e.n .. "(" .. #changes .. ")" .. (ok and "" or (" FAILED: " .. tostring(err)))
		elseif st.done[id] ~= sig then
			later = later + 1 -- its numbers changed in this room (a Pom): cannot be taken back, right on the next map
		end
	end
	if #applied > 0 or later > 0 then
		log("puppet of player %d (unit %s): boons on its weapons: %s%s", netId, tostring(unit),
			#applied > 0 and table.concat(applied, ", ") or "-", later > 0 and (" (" .. later .. " changed: from the next room)") or "")
	end
end

-- capture: this PC's input is sent; inject: remote frames drive the puppets at
-- all (per player below). With inject off the engine leaves the virtual slots
-- neutral, and frames that arrive meanwhile are dropped natively.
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
			jitterDepth = i.JitterDepth, jitterMs = i.JitterMs,
			facingSource = (i.FacingSource == "current") and 0 or 1,
			tapLog = devFireLog and 1 or 0,
		}
		if not ok then log("OnlineInputConfigure failed: %s", tostring(err)) end
	end
	OnlineInputEnable(capture, inject)
	local wasCapture = state.capture
	state.capture, state.inject = capture, inject
	local s = OnlineInputStats()
	if capture ~= wasCapture then
		log("remote input %s (source %s, player id %s, hook %s)", capture and "ON" or "OFF", tostring(s.source),
			tostring(s.playerId), tostring(s.hooked))
	end
end

-- Why a player's input must not drive its puppet right now (nil = inject).
-- Decision 8: not while that player stalls (its HeroSnaps stopped: holding the
-- last frame would keep it running/attacking), not while its latest HeroSnap is
-- on another map or none arrived yet (room sync is M2).
local function InjectBlockReason(session, ps)
	if session.offlineTest then return nil end
	if session.role == "guest" and ps.id == 1 and session.peerStalled then return "host stalled" end
	local snap = ps.remoteSnap
	if not snap then return "no HeroSnap from the player yet" end
	if ps.snapAt and OnlineTimeMs() - ps.snapAt > SNAP_STALL_MS then
		-- a fixed text: UpdateInject logs every change of the reason (with the ms in it: every frame)
		return string.format("no HeroSnap for more than %d ms (stalled)", SNAP_STALL_MS)
	end
	if snap.map == nil or snap.map ~= state.map then
		return string.format("player on map %s, this PC on %s", tostring(snap.map), tostring(state.map))
	end
	return nil
end

local function UpdateInject(ps, reason)
	local on = reason == nil
	if ps.inject ~= on then
		OnlineInputInject(ps.id, on)
		ps.inject = on
	end
	if reason == ps.injectBlock then return end
	if reason then
		log("input of player %d not injected into its puppet: %s", ps.id, reason)
	elseif ps.injectBlock then
		log("input of player %d injected into its puppet again (was: %s)", ps.id, tostring(ps.injectBlock))
	end
	ps.injectBlock = reason
end

local function CorrectPuppet(ps, puppetUnit, snap)
	if snap.map ~= state.map then
		ps.stats.skippedMap = ps.stats.skippedMap + 1
		return
	end
	local loc = GetLocation { Id = puppetUnit }
	if not loc or not loc.X or not snap.x then return end
	local dx, dy = snap.x - loc.X, snap.y - loc.Y
	local dist = math.sqrt(dx * dx + dy * dy)
	ps.stats.lastDrift = dist
	-- 0.6.6: the owner is walked by the game's own script (a room's entrance, the exit into a door: no
	-- input of its own, so none reaches its puppet): the puppet runs along with the run animation
	-- instead of sliding there in its standing pose
	local moved = ps.prevSnapX and ((snap.x - ps.prevSnapX) ^ 2 + (snap.y - ps.prevSnapY) ^ 2) > 16
	ps.prevSnapX, ps.prevSnapY = snap.x, snap.y
	local scripted = snap.sm and moved
	if scripted and not ps.scriptRun then
		ps.scriptRun = true
		pcall(SetAnimation, { Name = "ZagreusRun", DestinationId = puppetUnit })
	elseif not scripted and ps.scriptRun then
		ps.scriptRun = false
		pcall(SetAnimation, { Name = "ZagreusStop", DestinationId = puppetUnit })
	end
	if scripted and dist <= TELEPORT_DISTANCE then
		if snap.a then pcall(SetAngle, { Id = puppetUnit, Angle = snap.a }) end
		Teleport { Id = puppetUnit, OffsetX = loc.X + dx * 0.6, OffsetY = loc.Y + dy * 0.6 }
		ps.stats.smooth = ps.stats.smooth + 1
		return
	end
	if dist > TELEPORT_DISTANCE then
		Teleport { Id = puppetUnit, OffsetX = snap.x, OffsetY = snap.y }
		ps.stats.teleport = ps.stats.teleport + 1
	elseif dist > CORRECTION_DEADBAND then
		Teleport { Id = puppetUnit, OffsetX = loc.X + dx * CORRECTION_FACTOR, OffsetY = loc.Y + dy * CORRECTION_FACTOR }
		ps.stats.smooth = ps.stats.smooth + 1
	end
end

---------------------------------------------------------------- puppets

-- Decision 12: the puppets follow the roster. A player who joined gets its
-- puppet (unit, input slot, health bar); one who left loses it. Only on maps
-- where the fork made the puppets (CoopPlayers.PuppetsReady).
local function SyncPuppets()
	if not CoopPlayers.PuppetsReady or state.atMainMenu then return end
	local main = CoopPlayers.GetHero(1)
	if not (main and main.ObjectId) then return end
	local wanted = {}
	for _, netId in ipairs(RemoteIds()) do wanted[CoopOfNetId(netId)] = netId end
	for coop = 2, CoopPlayers.MAX_PLAYERS do
		local hero = CoopPlayers.GetHero(coop)
		local netId = wanted[coop]
		if netId and not (hero and hero.ObjectId) then
			log("player %d (%s) joined: creating its puppet (coop player %d)", netId, Online.PlayerName(netId), coop)
			local ok, err = pcall(CoopPlayers.InitCoopUnit, coop)
			if not ok or not CoopPlayers.GetHero(coop) then
				log("puppet of player %d could not be created: %s", netId, tostring(err))
			end
		elseif not netId and hero then
			local gone = NetIdOfCoop(coop)
			local unit = CoopPlayers.RemovePuppet(coop)
			HealthBars.Destroy(gone, "player left")
			OnlineInputRemoveRemote(gone)
			if state.players[gone] then
				state.players[gone].registeredSlot = nil
				state.players[gone].inject = nil
			end
			log("player %d left: its puppet (coop player %d, unit %s) removed; %d puppet(s) remain", gone, coop,
				tostring(unit), #RemoteIds())
		end
	end
end

-- The native side of every puppet: its virtual pad slot, its health bar.
local function SetupPuppet(netId, hero)
	local ps = PlayerState(netId)
	local coop = CoopOfNetId(netId)
	local slot = Online.PuppetSlot(coop)
	if slot and ps.registeredSlot ~= slot then
		local ok, err = OnlineInputSetRemote(netId, slot)
		if ok then
			ps.registeredSlot = slot
			ps.inject = nil
			log("player %d: puppet coop %d unit %s reads virtual pad slot %d", netId, coop, tostring(hero.ObjectId), slot)
		elseif not ps.slotError then
			ps.slotError = true
			log("player %d: virtual pad slot %s refused: %s", netId, tostring(slot), tostring(err))
		end
	end
	-- M2 stage 2 (decision 21): a puppet's health is its owner's; enemies' hits and
	-- effects never land on it here (engine invulnerability, once per unit; the
	-- coop fork's player (in)vulnerability calls leave puppets alone online).
	if ps.invulUnit ~= hero.ObjectId then
		ps.invulUnit = hero.ObjectId
		local ok, err = pcall(SetInvulnerable, { Id = hero.ObjectId })
		log("player %d: puppet unit %s made invulnerable on this PC (%s)", netId, tostring(hero.ObjectId),
			ok and "ok" or tostring(err))
	end
	local bar = HealthBars.Ensure(netId, hero.ObjectId, Online.PlayerName(netId))
	if bar and ps.remoteSnap then
		HealthBars.Update(netId, ps.remoteSnap.hp, ps.remoteSnap.mhp, ps.remoteSnap.dead, ps.remoteSnap.pz)
	end
end

-- DESIGN.md 6.1 decision 7 (c): a puppet's facing comes from its owner, so none
-- of its weapons may auto-lock onto a target on THIS PC. Per unit, re-checked
-- every second.
local AUTOLOCK_PROPS = { "AutoLock", "AutoLockWithMouse" }
local AUTOLOCK_CHECK_MS = 1000
local autolock = {} -- [unit] = { lastCheck }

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
	local a = autolock[puppetUnit]
	if not force and a and t - a.lastCheck < AUTOLOCK_CHECK_MS then return end
	local newUnit = a == nil
	autolock[puppetUnit] = { lastCheck = t }
	local changed = {}
	for _, weapon in ipairs(PuppetWeaponNames(puppet)) do
		for _, prop in ipairs(AUTOLOCK_PROPS) do
			if WeaponValue(puppetUnit, weapon, prop) == true then
				SetWeaponProperty { WeaponName = weapon, DestinationId = puppetUnit, Property = prop, Value = false }
				changed[#changed + 1] = { weapon = weapon, prop = prop }
			end
		end
	end
	if #changed == 0 and not newUnit then return end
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

---------------------------------------------------------------- HeroFire (decision 18)

-- Weapons of a hero that are fired through its controls: its equipped weapons
-- and their linked weapons (the same set on the owner and on the puppet).
-- Script-fired effect weapons (e.g. ChargeBowWeapon1) are not announced and
-- never forced.
local function ControlWeapon(hero, name)
	if type(name) ~= "string" then return false end
	for _, n in ipairs(PuppetWeaponNames(hero)) do
		if n == name then return true end
	end
	return name == "RangedWeapon" and WeaponData and WeaponData[name] ~= nil and (hero.Weapons or {})[name] ~= nil
end

state.fireSeq = 0
state.firesSent = 0

-- The local hero fired: announce it to the others (reliable HeroFire).
function SyncHero.OnLocalFired(hero, name, unit)
	local session = Online.Session
	if session.offlineTest or not session:IsConnected() or not state.capture then return end
	if not ControlWeapon(hero, name) then return end
	state.fireSeq = state.fireSeq + 1
	local ok = session:Send("HeroFire", { n = state.fireSeq, w = name, a = GetAngle { Id = unit } or 0,
		t = OnlineInputClockMs() }, true)
	if ok then state.firesSent = state.firesSent + 1 end
	if devFireLog then
		OnlineLog(string.format("[fire] HeroFire #%d %s sent (%s)", state.fireSeq, tostring(name), tostring(ok)))
	end
end

-- A puppet fired by itself (replayed input) or because we forced it.
function SyncHero.OnPuppetFired(ps, hero, name)
	if not ControlWeapon(hero, name) then return end
	local r = ps.pairing:PuppetFire(name, OnlineInputClockMs())
	if devFireLog then
		OnlineLog(string.format("[fire] puppet p%d %s: %s", ps.id, tostring(name), r))
	end
end

-- A HeroFire of a remote player arrived.
local function OnHeroFire(d)
	if not Online.IsRemoteId(d.p) or type(d.w) ~= "string" then return end
	local ps = PlayerState(d.p)
	local now = OnlineInputClockMs()
	local expected = tonumber(d.t) and OnlineInputExpectedMs(d.p, d.t) or nil
	local r = ps.pairing:OwnerFire(d.n, d.w, tonumber(d.a), expected, now, d.t)
	if devFireLog then
		OnlineLog(string.format("[fire] HeroFire #%s of p%d %s: expected here in %s ms: %s", tostring(d.n), d.p, d.w,
			expected and string.format("%.0f", expected - now) or "?", r))
	end
end

-- Announced fires whose window passed without a puppet fire: fire them on the
-- puppet (only while its input is injected: same map, not stalled).
local function ForceDueFires(ps, puppet, unit)
	local now = OnlineInputClockMs()
	-- minimum charges lowered for a forced shot go back once the shot is out
	for w, r in pairs(ps.restoreCharge or {}) do
		if now >= r.at then
			pcall(SetWeaponProperty, { WeaponName = w, DestinationId = r.unit, Property = "MinChargeToFire", Value = r.value })
			ps.restoreCharge[w] = nil
		end
	end
	for _, e in ipairs(ps.pairing:Due(now)) do
		local ok, why = false, nil
		if not ps.inject then
			why = "input not injected (" .. tostring(ps.injectBlock) .. ")"
		elseif not ControlWeapon(puppet, e.w) then
			why = "the puppet has no weapon " .. tostring(e.w)
		else
			-- FireWeaponFromUnit is Weapon::RequestFire: a one-frame trigger. A
			-- charge weapon (bow: MinChargeToFire 0.2 of ChargeTime 0.6 s) would
			-- start charging and cancel on the release, exactly like a short tap,
			-- so its minimum charge is 0 on this puppet until the shot is out.
			local minCharge = WeaponValue(unit, e.w, "MinChargeToFire")
			if type(minCharge) == "number" and minCharge > 0 then
				SetWeaponProperty { WeaponName = e.w, DestinationId = unit, Property = "MinChargeToFire", Value = 0 }
				ps.restoreCharge = ps.restoreCharge or {}
				local r = ps.restoreCharge[e.w]
				ps.restoreCharge[e.w] = { unit = unit, value = r and r.value or minCharge, at = now + 250 }
			end
			if e.a then SetAngle { Id = unit, Angle = e.a } end
			local fired, err = pcall(FireWeaponFromUnit, { Weapon = e.w, Id = unit, DestinationId = unit, Angle = e.a })
			ok, why = fired, err
		end
		ps.pairing:Forced(e, ok, now)
		if devFireLog then
			log("player %d: announced fire #%s %s %s%s", ps.id, tostring(e.n), tostring(e.w),
				ok and "forced on the puppet" or "NOT forced: ", ok and "" or tostring(why))
		end
	end
end

---------------------------------------------------------------- offline test

-- Offline test only (demo/echo dev switches): position log of the local hero and
-- the puppet at 10 Hz, and with "snap=1" in echo.flag the HeroSnap correction
-- path fed with this PC's own snapshots delayed like the echoed input.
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
	local ps = PlayerState(2)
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
			state.sent = state.sent + 1
		end
	end
	while offline.snaps[1] and offline.snaps[1].due <= t do
		local snap = table.remove(offline.snaps, 1)
		ps.stats.recv = ps.stats.recv + 1
		CorrectPuppet(ps, puppetUnit, snap)
	end
	if t - offline.lastStats >= STATS_LOG_MS then
		offline.lastStats = t
		local s = OnlineInputStats()
		log("offline map %s; snaps %d applied %d; corrections smooth %d teleport %d, last drift %.0f; input sent %d "
			.. "packets %d/%d recv %d injected %d merged %d held %d lost %d late %d dup %d depth %d; puppet re-equips %d",
			tostring(state.map), state.sent, ps.stats.recv, ps.stats.smooth, ps.stats.teleport, ps.stats.lastDrift,
			s.framesSent, s.packetsSent, s.packetsReceived, s.framesReceived, s.injected, s.merged, s.held, s.lost,
			s.late, s.duplicates, s.bufferDepth, ps.stats.reequips)
	end
end

---------------------------------------------------------------- tick

local function StatsLog(session, t)
	if t - state.lastStatsLog < STATS_LOG_MS then return end
	state.lastStatsLog = t
	local s = OnlineInputStats()
	local relay = session.role == "host" and OnlineRelayStats(1) or nil
	log("map %s; %d remote player(s), puppets %d; HeroSnap sent %d; HeroFire sent %d; input sent %d; RTT %s ms%s%s",
		tostring(state.map), #RemoteIds(), SyncHero.PuppetCount(), state.sent, state.firesSent, s.framesSent,
		tostring(session.rttMs),
		relay and string.format("; relayed input %d msgs %d, spoofed dropped %d", relay.relayedRaw, relay.relayedMsgs,
			relay.spoofDropped) or "",
		s.perf and s.perf.frames > 0 and string.format("; frame time avg %.2f ms p95 %.2f max %.2f", s.perf.avgMs,
			s.perf.p95Ms, s.perf.maxMs) or "")
	for _, netId in ipairs(RemoteIds()) do
		local ps = PlayerState(netId)
		local r = s.remotes and s.remotes[netId] or {}
		log("  player %d %s: HeroSnap recv %d, corrections smooth %d teleport %d (other map %d), drift %.0f; input "
			.. "packets %d frames %d played %d merged %d held %d lost %d stale %d, presses %d taps injected %d "
			.. "(deferred %d), puppet fired %d; slot %s inject %s; re-equips %d",
			netId, Online.PlayerName(netId), ps.stats.recv, ps.stats.smooth, ps.stats.teleport, ps.stats.skippedMap,
			ps.stats.lastDrift, r.packets or 0, r.frames or 0, r.played or 0, r.merged or 0, r.held or 0, r.lost or 0,
			r.stale or 0, r.presses or 0, r.taps or 0, r.deferred or 0, ps.stats.fired, tostring(ps.registeredSlot),
			tostring(ps.inject), ps.stats.reequips)
		log("  player %d %s: %s", netId, Online.PlayerName(netId), ps.pairing:StatsText())
	end
end

function SyncHero.PuppetCount()
	local n = 0
	for _, hero in CoopPlayers.AdditionalHeroesIterator() do
		if hero.ObjectId then n = n + 1 end
	end
	return n
end

function SyncHero.Tick()
	local session = Online.Session
	local connected = session:IsConnected()
	local me = CoopPlayers.GetHero(1)

	-- "Quit & Return to Main Menu" keeps this Lua state (M1 in-run finding): the
	-- hero units are gone, so nothing is captured, injected or corrected until a
	-- map loads again.
	if state.atMainMenu then
		SetInput(false, false)
		return
	end

	if connected then
		local ok, err = pcall(SyncPuppets)
		if not ok then log("puppet sync failed: %s", tostring(err)) end
	end

	local active = connected and me ~= nil and me.ObjectId ~= nil and SyncHero.PuppetCount() > 0
	SetInput(active, active)
	if not connected then return end

	-- every puppet: native slot, health bar, auto-lock, input gating
	for coop, hero in CoopPlayers.AdditionalHeroesIterator() do
		local netId = NetIdOfCoop(coop)
		-- M2 (0.6.0): only once the fork made this map's puppets (PuppetsReady). Right after a map load
		-- hero.ObjectId still names the previous map's unit; a health bar attached to it (SpawnObstacle
		-- Attach) crashed the engine in Thing::AttachTo (both games, entering a combat room).
		if hero.ObjectId and not hero.IsDead and CoopPlayers.PuppetsReady then
			local ok, err = pcall(SetupPuppet, netId, hero)
			if not ok then log("puppet setup of player %d failed: %s", netId, tostring(err)) end
			ok, err = pcall(DisablePuppetAutoLock, hero, hero.ObjectId, me, false)
			if not ok then log("auto-lock check failed: %s", tostring(err)) end
			if active then UpdateInject(PlayerState(netId), InjectBlockReason(session, PlayerState(netId))) end
		end
	end

	if session.offlineTest then
		local t = OnlineTimeMs()
		local puppet = CoopPlayers.GetHero(2)
		local puppetUnit = puppet and not puppet.IsDead and puppet.ObjectId or nil
		if devNoLoadout then
			if not state.noLoadoutLogged then
				state.noLoadoutLogged = true
				log("offline test with noloadout.flag: the local loadout is NOT mirrored (no remote loadout); "
					.. "re-equip check every tick as with a peer")
			end
		elseif me and puppetUnit and t - state.lastLoadoutCheck >= LOADOUT_CHECK_MS then
			state.lastLoadoutCheck = t
			local lo = LocalLoadout(me)
			if LoadoutKey(lo) ~= LoadoutKey(state.offlineLoadout) then
				state.offlineLoadout = lo
				log("offline test: puppet mirrors the local loadout %s", LoadoutKey(lo))
			end
		end
		if puppetUnit then
			local ok, changed = pcall(ApplyLoadoutToPuppet, 2)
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
		-- 0.6.11: the boons of the attack, special, cast and dash (shown on this PC's puppet on the other PCs)
		local list, names, sig = LocalBoons(me)
		if sig ~= state.sentBoons and session:Send("HeroBoons", { p = Online.LocalPlayerId(), t = list }, true) then
			state.sentBoons = sig
			log("sent boons (%d with weapon changes): %s", #list, names ~= "" and names or "none")
		end
	end

	-- outgoing HeroSnap (decision 14: health, max health and dead for the bars)
	if me and me.ObjectId and t - state.lastSnapSent >= 1000 / HERO_SNAP_HZ then
		state.lastSnapSent = t
		local loc = GetLocation { Id = me.ObjectId }
		if loc then
			state.snapSeq = state.snapSeq + 1
			session:Send("HeroSnap", {
				seq = state.snapSeq, map = state.map, x = loc.X, y = loc.Y,
				a = GetAngle { Id = me.ObjectId }, hp = me.Health, mhp = me.MaxHealth, dead = LocalHeroDownLogged(me) or nil,
				pz = LocalPaused() or nil, -- decision 19: the pause menu is open on this PC
				-- 0.6.6: moved by the game's own script (no input allowed: entrance / exit walk)
				sm = (IsInputAllowed and not IsInputAllowed({})) or nil,
				-- 0.6.6: lives left (Death Defiance), for the player list
				ls = TableLength and TableLength(me.LastStands or {}) or nil,
			}, false)
			state.sent = state.sent + 1
		end
	end

	-- incoming, per player
	for coop, puppet in CoopPlayers.AdditionalHeroesIterator() do
		local netId = NetIdOfCoop(coop)
		local ps = PlayerState(netId)
		local puppetUnit = CoopPlayers.PuppetsReady and puppet.ObjectId and not puppet.IsDead and puppet.ObjectId or nil
		if puppetUnit then
			local ok, changed = pcall(ApplyLoadoutToPuppet, netId)
			local okB, errB = pcall(ApplyBoonsToPuppet, netId, CoopPlayers.GetHero(coop) or puppet, puppetUnit)
			if not okB then log("boons on the puppet of player %d failed: %s", netId, tostring(errB)) end
			if not ok then
				log("puppet re-equip of player %d failed: %s", netId, tostring(changed))
			elseif changed then
				local fresh = CoopPlayers.GetHero(coop) or puppet
				pcall(DisablePuppetAutoLock, fresh, puppetUnit, me, true)
			end
			if ps.remoteSnapNew and ps.remoteSnap then
				ps.remoteSnapNew = false
				CorrectPuppet(ps, puppetUnit, ps.remoteSnap)
				HealthBars.Update(netId, ps.remoteSnap.hp, ps.remoteSnap.mhp, ps.remoteSnap.dead, ps.remoteSnap.pz)
			end
			local okF, errF = pcall(ForceDueFires, ps, puppet, puppetUnit)
			if not okF then log("HeroFire forcing for player %d failed: %s", netId, tostring(errF)) end
		end
	end

	StatsLog(session, t)
end

---------------------------------------------------------------- dev switches

-- Dev switch goto.flag (content: a House map, e.g. "RoomPreRun"): once per game
-- process, when a House map (DeathArea*) has loaded in the Online gamemode and the
-- hero accepts input, switch to that map the way the House doors do.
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
-- in the Online gamemode, teleport EVERY PUPPET (not the local hero) onto
-- objects, to test decision 11 rule 1 on one PC. Steps, space-separated:
--   <seconds>:door:<objectId> | <seconds>:kit:<WeaponName> | <seconds>:id:<objectId>
-- Seconds count from the map load. Every step logs each puppet's and the local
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
			local me = CoopPlayers.GetHero(1)
			local target
			if s.kind == "kit" then
				for kitId, data in pairs(MapState and MapState.WeaponKits or {}) do
					if data and data.Name == s.arg then target = kitId end
				end
			else
				target = tonumber(s.arg)
			end
			local any = false
			for coop, puppet in CoopPlayers.AdditionalHeroesIterator() do
				if puppet.ObjectId and target then
					any = true
					local tl = GetLocation { Id = target }
					Teleport { Id = puppet.ObjectId, DestinationId = target }
					wait(0.1)
					local pl = GetLocation { Id = puppet.ObjectId }
					local hl = me and me.ObjectId and GetLocation { Id = me.ObjectId }
					local function d(a, b) return (a and b and a.X and b.X) and math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2) or -1 end
					log("dev puppetpos: puppet %s (player %d) -> %s %s (id %s at %.0f,%.0f): puppet at %.0f,%.0f (d=%.0f), "
						.. "local hero at %.0f,%.0f (d=%.0f)", tostring(puppet.ObjectId), NetIdOfCoop(coop), s.kind, s.arg,
						tostring(target), tl and tl.X or 0, tl and tl.Y or 0, pl and pl.X or 0, pl and pl.Y or 0, d(pl, tl),
						hl and hl.X or 0, hl and hl.Y or 0, d(hl, tl))
					wait(1.5)
				end
			end
			if not any then log("dev puppetpos: step %s:%s: no puppet or no target", s.kind, s.arg) end
		end
	end)
end

-- Dev switch savetest.flag: once per game process, N s after a House map
-- loaded in the Online gamemode, go through the door function into the same map
-- (save + load). Content "count=N": do it N times (one per map load).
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
	local coop = CoopPlayers.GetPlayerByHero(hero)
	if coop then return "puppet" .. coop end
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

---------------------------------------------------------------- init

function SyncHero.Init()
	-- Decision 11 rule 1: every other hero is a remote player's display-only puppet.
	CoopPlayers.OnlinePuppets = true
	-- Decision 12: the fork creates a puppet for every remote player in the session.
	CoopPlayers.DesiredPuppetIndices = function()
		local out = {}
		for _, netId in ipairs(RemoteIds()) do out[#out + 1] = CoopOfNetId(netId) end
		table.sort(out)
		return out
	end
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
	Online.Handlers.HeroFire = function(d) OnHeroFire(d) end
	Online.Handlers.HeroSnap = function(d)
		if not Online.IsRemoteId(d.p) then return end
		local ps = PlayerState(d.p)
		-- Drop reordered/duplicate snapshots. A player's sequence restarts at 1
		-- when its Lua state is rebuilt: a lower number after a silence of more
		-- than a second is a restart, not an old packet.
		local t = OnlineTimeMs()
		local prev = ps.remoteSnap
		if prev and d.seq and prev.seq and d.seq <= prev.seq and t - (ps.snapAt or 0) < 1000 then return end
		ps.snapAt = t
		ps.remoteSnap = d
		ps.remoteSnapNew = true
		ps.stats.recv = ps.stats.recv + 1
	end
	-- "Loadout" is handled by Online.lua in every Lua state (decision 8).
	local previous = Online.OnSessionState
	Online.OnSessionState = function(session, old, new)
		if previous then previous(session, old, new) end
		if new == "Connected" then state.sentLoadoutKey = nil; state.sentBoons = nil end
		if new ~= "Connected" then
			SetInput(false, false)
		end
	end
	local previousPlayers = Online.OnPlayersChanged
	Online.OnPlayersChanged = function(session, players, added, removed, why)
		if previousPlayers then previousPlayers(session, players, added, removed, why) end
		for _, id in ipairs(added or {}) do
			log("roster: player %d (%s) joined (%s)", id, Online.PlayerName(id), tostring(why))
			state.sentLoadoutKey = nil -- the newcomer needs our loadout
			state.sentBoons = nil -- and our boons (0.6.11)
		end
		for _, id in ipairs(removed or {}) do
			log("roster: player %d left (%s)", id, tostring(why))
			state.players[id] = nil
		end
		pcall(SyncPuppets)
	end
	Online.Deferred.WhenDefined("map tracking", { "OnAnyLoad" }, function()
		OnAnyLoad {
			function(triggerArgs)
				state.map = triggerArgs and triggerArgs.name
				state.mapLoads, state.mapAt = (state.mapLoads or 0) + 1, OnlineTimeMs()
				if state.atMainMenu then log("map %s loaded: leaving main-menu mode", tostring(state.map)) end
				state.atMainMenu = false
				CoopPlayers.PuppetsReady = false
				HealthBars.Reset()
				for _, ps in pairs(state.players) do ps.inject = nil end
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
				CoopPlayers.PuppetsReady = false
				log("main menu opened from a run: remote input off until the next map")
			end
		}
	end)
	-- Fires: counted per puppet (taps evidence: sent vs fired); in the offline
	-- test one line per weapon fired by the local hero or the puppet.
	Online.Deferred.WhenDefined("fire log", { "OnWeaponFired" }, function()
		OnWeaponFired {
			function(triggerArgs)
				if not triggerArgs then return end
				local owner = triggerArgs.OwnerTable
				local id = owner and owner.ObjectId or triggerArgs.OwnerId
				if not id then return end
				local hero = CoopPlayers.GetHeroByUnit(id)
				local coop = hero and CoopPlayers.GetPlayerByHero(hero)
				if coop and coop > 1 then
					local ps = PlayerState(NetIdOfCoop(coop))
					ps.stats.fired = ps.stats.fired + 1
					pcall(SyncHero.OnPuppetFired, ps, hero, triggerArgs.name)
				else
					local h1 = CoopPlayers.GetHero(1)
					if h1 and h1.ObjectId == id then pcall(SyncHero.OnLocalFired, h1, triggerArgs.name, id) end
				end
				if not Online.Session.offlineTest then return end
				local h1 = CoopPlayers.GetHero(1)
				local who = (h1 and h1.ObjectId == id) and "hero" or (coop and coop > 1) and "puppet"
					or (CurrentRun and CurrentRun.Hero and CurrentRun.Hero.ObjectId == id) and "hero(ctx)" or nil
				if not who then return end
				local loc = GetLocation { Id = id }
				OnlineLog(string.format("[fire] t=%d %s %s angle=%.0f at (%.0f,%.0f)", OnlineTimeMs(), who,
					tostring(triggerArgs.name), GetAngle { Id = id } or -1, loc and loc.X or 0, loc and loc.Y or 0))
			end
		}
	end)
	Online.Ticker.Add("sync", SyncHero.Tick)
	log("initialised (HeroSnap %d Hz, deadband %d, factor %.2f, teleport %d; up to %d remote players)", HERO_SNAP_HZ,
		CORRECTION_DEADBAND, CORRECTION_FACTOR, TELEPORT_DISTANCE, CoopPlayers.MAX_PLAYERS - 1)
end

return SyncHero
