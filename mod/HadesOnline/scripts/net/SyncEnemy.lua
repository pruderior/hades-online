--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- M2 stage 2 (DESIGN.md 6.1 decisions 21, 22): enemy mirroring. Loaded only in
-- the "Online" gamemode (init.lua, after SyncRoom). Log prefix "[enemy]".
--
-- The host is the only PC that runs enemy AI and decides enemy life and death.
-- Every message carries r = the host's map serial (one per host LoadMap, sent
-- with RoomState as "es"); a guest takes enemy messages only for the room it
-- follows. Times t are the sender's input clock (ms).
--
-- Host (role host, run rooms):
--   * SetupEnemyObject (after the stage-1 health scaling): net id, "EnemySpawn"
--     (reliable) with name, position, angle, health / max / armour, the weapon,
--     elite attributes, flip, speed and scale it rolled, and the map ObjectId of
--     a pre-placed unit (not made by SpawnUnit). Pots (Breakable*) and allies
--     are not mirrored.
--   * "EnemySnap" (unreliable, Sync.EnemySnapHz, one message for all live
--     enemies: net id, x, y, angle, health, armour).
--   * "EnemyAnim" (reliable): SetAnimation / CreateAnimation on an enemy.
--   * "EnemyFire" (reliable): FireWeaponFromUnit from an enemy: weapon, where the
--     enemy stands and faces, and the target as a player id / net id / itself /
--     a map object or point.
--   * "EnemyDeath" (reliable): KillEnemy (the game's kill), or g=1 when an
--     enemy left without a kill (Destroy, cleanup).
--   * "EncounterStart" / "EncounterEnd" (reliable) for the room's encounter.
--   * "EnemyHit" from a guest: applied with the game's Damage, attacker = that
--     player's puppet (in its hero context), without the damage multipliers a
--     second time (the guest computed them). A puppet's own hits deal 0.
--   * "EnemySyncReq" from a guest that (re)entered the room: every live enemy is
--     sent to it again (sy=1).
-- Guest (following a host):
--   * mirrors: the game's SpawnUnit + SetupEnemyObject(e, run, { IgnoreAI = true })
--     with the host's rolls; never RequiredKill, no AI, the spawn-side scripts
--     with gameplay effects removed from the copy; a pre-placed enemy is this
--     map's own unit with the same ObjectId. Health and armour always follow the
--     host's snapshots.
--   * movement: interpolation of the snapshot stream with a render delay
--     (Sync.EnemyRenderDelayMs) on the host's clock (offset estimated from the
--     messages), driven by the engine's own locomotion (Move to a waypoint) or by
--     Teleport (Sync.EnemyMoveMode); anims, fires and deaths are played at the
--     same render time, so they line up with the positions.
--   * own hits on a mirror: the game's Damage computes the amount (numbers, hit
--     effects), the mirror's health is not touched (ProcessHealthBuffer says
--     "protected"), EnemyHit goes to the host. Hits on a mirror by anything else
--     (puppets, traps, other enemies) deal 0 and send nothing.
--   * death: presentation, the guest's own cast ammo lodged in the mirror drops,
--     the unit goes; no loot, money, records, kill credit.
--   * EncounterStart / EncounterEnd: the shipped encounter start / end effects for
--     this PC's own hero only; a downed hero stands up at the end.
--

local Online = ModRequire "Online.lua"
local EnemyLogic = ModRequire "EnemyLogic.lua"
local CoopPlayers = ModRequire "../coop/CoopPlayers.lua"
local HeroContext = ModRequire "../coop/HeroContext.lua"

local SyncEnemy = {}

local cfg = Online.Config.Sync or {}
local SNAP_HZ = tonumber(cfg.EnemySnapHz) or 15
local RENDER_DELAY_MS = tonumber(cfg.EnemyRenderDelayMs) or 100
-- 0.6.0: a mirror further than this from its interpolated position is snapped there (stage 2: 250)
local TELEPORT_DISTANCE = tonumber(cfg.EnemySnapDistance) or tonumber(cfg.EnemyTeleportDistance) or 150
local MOVE_CFG = { deadband = 30, pull = 60, stop = 12, snap = TELEPORT_DISTANCE }
local JUMP_DISTANCE = tonumber(cfg.EnemyJumpDistance) or EnemyLogic.JUMP_DISTANCE
local MOVE_MODE = cfg.EnemyMoveMode == "teleport" and "teleport" or "move"
local STATS_LOG_MS = 5000
local ORPHAN_REMOVE_MS = 5000   -- a mirror absent from the host's snapshots this long is removed
local MISSING_GRACE_MS = 1500   -- a host enemy without a mirror this long is "missing"
local SYNC_REQ_MIN_MS = 3000

local SyncRoom -- set in Init (SyncRoom requires nothing from here)
local SyncHero

local function log(fmt, ...)
	OnlineLog("[enemy] " .. string.format(fmt, ...))
end

local function Session() return Online.Session end
local function Now() return OnlineInputClockMs() end

local state = {
	installed = false,
	serial = 0,               -- host: map serial (every LoadMap); guest: the serial of the followed room
	ids = EnemyLogic.NewIds(),
	ledger = EnemyLogic.NewLedger(),
	-- host
	enemies = {},             -- [net] = enemy table
	spawned = {},             -- [ObjectId] = { act = DoActivatePresentation } from SpawnUnit
	flips = {},               -- [ObjectId] = true: FlipHorizontal during its SetupEnemyObject
	settingUp = nil,          -- the enemy in SetupEnemyObject (host)
	lastSnap = 0,
	applyHit = nil,           -- host: { victim, reached, amount } while an EnemyHit is applied
	-- guest
	mirrors = {},             -- [net] = { e, unit, track, born, lastSeen, wp, moving, lastMove }
	queue = {},               -- events waiting for their render time: { lt, kind, d }
	future = {},              -- [serial] = { msgs } for a room this PC does not follow yet
	ready = false,            -- guest: the followed map has loaded
	clock = EnemyLogic.NewClock(), -- guest: the host's input clock on this PC
	hitCapture = nil,         -- guest: { victim, amount } while this PC's hero hits a mirror
	dying = {},               -- [unit] = true: the mirror dies by the host's word
	lastSnapNets = {}, lastSnapAt = 0,
	missingSince = {},        -- [net] = first time seen in a snapshot without a mirror
	lastSyncReq = -1e9,
	-- counters (per room and total)
	c = {}, room = {},
	posErr = EnemyLogic.NewDist(2048), roomPosErr = EnemyLogic.NewDist(2048),
	-- 0.6.0: the same after this frame's correction (a snapped mirror is 0 off)
	posErrAfter = EnemyLogic.NewDist(2048), roomPosErrAfter = EnemyLogic.NewDist(2048),
	snapBytes = EnemyLogic.NewDist(256),
	lastStats = 0,
}
SyncEnemy.state = state

local function Count(key, n)
	n = n or 1
	state.c[key] = (state.c[key] or 0) + n
	state.room[key] = (state.room[key] or 0) + n
end
local function C(key, room)
	if room then return state.room[key] or 0 end
	return state.c[key] or 0
end

---------------------------------------------------------------- roles

local function IsHost()
	local s = Session()
	return s.role == "host" and not s.offlineTest and (s.state == "Connected" or s.state == "Hosting" or s.state == "Handshake")
end

local function Following() return SyncRoom and SyncRoom.Following() end

local function GuestCount()
	local n = 0
	for _, id in ipairs(Session():RemotePlayerIds()) do
		if id ~= 1 then n = n + 1 end
	end
	return n
end

local function InRunRoom(map)
	map = map or (SyncRoom and SyncRoom.state.map)
	return map ~= nil and type(RoomData) == "table" and RoomData[map] ~= nil
		and not (type(DeathLoopData) == "table" and DeathLoopData[map] ~= nil)
end

-- Pots (Breakable*) and neutral hazards (traps, blast cubes: DamageType "Neutral")
-- are each PC's own; SyncRoom sets them up on the guest too.
function SyncEnemy.IsLocalThing(enemy)
	if type(enemy) == "table" and SyncRoom and SyncRoom.IsSharedNeutral and SyncRoom.IsSharedNeutral(enemy.Name) then return false end
	return type(enemy) == "table" and (tostring(enemy.Name):find("Breakable", 1, true) ~= nil or enemy.DamageType == "Neutral")
end

-- 0.6.16: allies that are mirrored all the same: a summoned keepsake companion is the host's unit, seen by
-- everybody (Dusa; Skelly is not a "traitor" unit and was always mirrored). Not a charmed enemy's flag itself.
local ALLY_MIRRORS = { DusaSummon = true }

local function Mirrorable(enemy)
	if type(enemy) ~= "table" or not enemy.ObjectId or not enemy.Name then return false end
	if SyncEnemy.IsLocalThing(enemy) then return false end
	if (enemy.AlwaysTraitor or enemy.IsAlly) and not ALLY_MIRRORS[tostring(enemy.Name)] then return false end
	return true
end
SyncEnemy.Mirrorable = Mirrorable

local function Send(msgType, d, reliable, peer)
	local s = Session()
	if not s:IsConnected() then return false end
	d.r = state.serial
	local ok, size = s:Send(msgType, d, reliable, peer)
	return ok, size
end

local function Loc(id)
	local ok, l = pcall(GetLocation, { Id = id })
	if ok and l and l.X then return l.X, l.Y end
	return nil
end

local function Ang(id)
	local ok, a = pcall(GetAngle, { Id = id })
	if ok and type(a) == "number" then return a end
	return 0
end

---------------------------------------------------------------- room summary

local function RoomSummary(why)
	local r = state.room
	if next(r) == nil and state.ids:Count() == 0 and next(state.mirrors) == nil then return end
	if Session().role == "host" then
		local left = {}
		for n, e in pairs(state.enemies) do
			if not e.IsDead then left[#left + 1] = string.format("%d:%s", n, tostring(e.Name)) end
		end
		table.sort(left)
		log("ROOM host serial %d %s (%s): spawns sent %d (pre-placed %d, by enemies %d, engine-made %d, sync %d), deaths sent %d (despawn %d), "
			.. "fires sent %d, anims sent %d, snaps sent %d (%s bytes), hits applied %d refused %d unknown %d, puppet hits "
			.. "dealt 0: %d; host enemies alive at the end: %d%s", state.serial, tostring(state.roomMap), why, C("spawnSent", true),
			C("spawnPre", true), C("spawnByEnemy", true), C("spawnEngine", true), C("syncSent", true), C("deathSent", true),
			C("despawnSent", true),
			C("fireSent", true), C("animSent", true), C("snapSent", true), state.snapBytes:Text(), C("hitApplied", true),
			C("hitRefused", true), C("hitUnknown", true), C("puppetHit", true), #left,
			#left > 0 and (" [" .. table.concat(left, ",") .. "]") or "")
		log("ROOM host serial %d: attack warnings sent %d; invulnerability changes sent %d, boss effects sent %d, damage numbers sent %d", state.serial, C("warnSent", true),
			C("invSent", true), C("fxSent", true), C("dmgSent", true))
	else
		local left = {}
		for n, m in pairs(state.mirrors) do left[#left + 1] = string.format("%d:%s", n, tostring(m.e.Name)) end
		table.sort(left)
		log("ROOM guest serial %d %s (%s): mirrors created %d (pre-placed %d, sync %d), removed by EnemyDeath %d (despawn %d), "
			.. "orphans removed %d; fires played %d (unknown net id %d), anims played %d; snaps recv %d; position error %s; "
			.. "hits sent %d (%s dmg), other hits on mirrors dealt 0: %d; move commands %d, pulls %d, far teleports %d; "
			.. "mirrors left at the end: %d%s", state.serial,
			tostring(state.roomMap), why,
			C("mirrorMade", true), C("mirrorPre", true), C("mirrorSync", true), C("mirrorDied", true), C("mirrorGone", true),
			C("orphanRemoved", true), C("firePlayed", true), C("fireUnknown", true), C("animPlayed", true),
			C("snapRecv", true), state.roomPosErr:Text() .. " / after correction " .. state.roomPosErrAfter:Text() .. ", snaps " .. C("teleportFar", true) .. " far + " .. C("snapJump", true) .. " at jumps", C("hitSent", true), tostring(C("hitSentDmg", true)),
			C("mirrorHitIgnored", true), C("moveCmd", true), C("nudge", true), C("teleportFar", true), #left,
			#left > 0 and (" [" .. table.concat(left, ",") .. "]") or "")
		log("ROOM guest serial %d: attack warnings played %d (failed %d); this PC's hero's kills %d (on-kill effects fired %d); "
			.. "death weapons fired %d; invulnerability changes applied %d (hits blocked here %d), boss effects played %d (failed %d); other players' damage numbers shown %d",
			state.serial, C("warnPlayed", true), C("warnFailed", true), C("ownKill", true),
			C("ownKillEffect", true), C("mirrorDeathWeapon", true), C("invApplied", true), C("mirrorHostInv", true),
			C("fxPlayed", true), C("fxFailed", true), C("dmgShown", true))
	end
	local pe = {}
	for k, v in pairs(state.puppetEffects or {}) do pe[#pe + 1] = k .. " x" .. v end
	table.sort(pe)
	log("ROOM %s serial %d %s: effects on puppets (not from their own weapons) %d (since start: %s); the puppets' own "
		.. "weapon effects (*Disable*, *Rush*) %d",Session().role == "host" and "host" or "guest", state.serial, tostring(state.roomMap),
		C("puppetEffect", true), #pe > 0 and table.concat(pe, ", ") or "none", C("puppetEffectOwn", true))
	state.room = {}
	state.roomPosErr = EnemyLogic.NewDist(2048)
	state.roomPosErrAfter = EnemyLogic.NewDist(2048)
	state.snapBytes = EnemyLogic.NewDist(256)
end

---------------------------------------------------------------- host: spawn

local function SpawnMsg(n, e, sync)
	local x, y = Loc(e.ObjectId)
	local sp = state.spawned[e.ObjectId]
	local el
	if type(e.EliteAttributes) == "table" and #e.EliteAttributes > 0 then
		el = {}
		for i, v in ipairs(e.EliteAttributes) do el[i] = tostring(v) end
	end
	-- Fury bosses: the sisters the host rolled to support this boss (SelectHarpySupportAIs; none
	-- without the Extreme Measures pact). The guest shows only these figures.
	local sup
	if type(e.SupportAINames) == "table" and #e.SupportAINames > 0 then
		sup = {}
		for i, v in ipairs(e.SupportAINames) do sup[i] = tostring(v) end
	end
	return {
		n = n, nm = e.Name, id = e.HadesOnlinePre and e.ObjectId or nil, x = x or 0, y = y or 0, a = Ang(e.ObjectId),
		h = e.Health, mh = e.MaxHealth, hb = e.HealthBuffer, w = e.WeaponName, el = el, sup = sup,
		fl = state.flips[e.ObjectId] or nil, spd = e.MoveSpeed, sc = e.Scale,
		act = (sp == nil or sp.act) and true or false, sy = sync and 1 or nil, t = Now(),
	}
end

-- After SetupEnemyObject (and the stage-1 health scaling) on the host.
function SyncEnemy.OnHostEnemySetup(enemy, args)
	if not IsHost() or not InRunRoom() or not Mirrorable(enemy) or enemy.HadesOnlineNet then return end
	local n = state.ids:Assign(enemy.ObjectId)
	enemy.HadesOnlineNet = n
	local sp = state.spawned[enemy.ObjectId]
	-- a unit of the map itself (ObjectIds of map units are below 1000000; units the engine makes
	-- at run time - SpawnUnit, or a projectile that spawns a unit, e.g. the Splitter's fragments -
	-- are numbered from 1000000 on and differ between the PCs)
	enemy.HadesOnlinePre = (sp == nil and enemy.ObjectId < 1000000) or nil
	if sp == nil and not enemy.HadesOnlinePre then Count("spawnEngine") end
	state.enemies[n] = enemy
	if enemy.HadesOnlinePre then Count("spawnPre") end
	if sp and sp.byEnemy then Count("spawnByEnemy") end
	if GuestCount() == 0 then return end
	local d = SpawnMsg(n, enemy, false)
	if Send("EnemySpawn", d, true) then
		Count("spawnSent")
		if C("spawnSent", true) <= 30 then
			log("host: EnemySpawn %d %s (unit %s%s) at %.0f,%.0f health %s/%s armour %s weapon %s elite %s flip %s",
				n, tostring(enemy.Name), tostring(enemy.ObjectId), enemy.HadesOnlinePre and ", pre-placed" or "", d.x, d.y,
				tostring(d.h), tostring(d.mh), tostring(d.hb), tostring(d.w), d.el and table.concat(d.el, "+") or "-",
				tostring(d.fl))
		end
	end
end

local function HostDeath(n, e, gone, triggerArgs)
	if e.HadesOnlineDeathSent then return end
	e.HadesOnlineDeathSent = true
	state.enemies[n] = nil
	state.ids:Remove(n)
	if GuestCount() == 0 then return end
	local x, y = Loc(e.ObjectId)
	-- (0.6.15: fz: its fuse had burnt down (a mine, a blast cube): the guests fire its blast too)
	local killer = triggerArgs and triggerArgs.AttackerTable
	-- 0.6.18: whose kill it is (kp, kw: that player's own game runs its on-kill boons), and the unit's own death
	-- weapon as the host's engine fires it now (dw; "null" = switched off for this death, e.g. the room was wiped)
	local kp, dw
	if killer and not gone then
		if killer == CoopPlayers.GetHero(1) then
			kp = Online.LocalPlayerId()
		elseif CoopPlayers.IsPlayerHero(killer) then
			kp = Online.NetIdOfCoop(CoopPlayers.GetPlayerByHero(killer))
		end
	end
	if not gone and type(GetUnitDataValue) == "function" then
		local ok, w = pcall(GetUnitDataValue, { Id = e.ObjectId, Property = "OnDeathWeapon" })
		if ok and type(w) == "string" and w ~= "" then dw = w end
	end
	if Send("EnemyDeath", { n = n, x = x, y = y, g = gone and 1 or nil, t = Now(), fz = (e.FuseActivated and not gone) and 1 or nil,
			kp = kp, kw = kp and triggerArgs.SourceWeapon or nil, dw = dw,
			-- 0.6.20: a silent kill of the game's own (Asterius walking out of his first fights, Charon ending his: the
			-- unit is only taken away, with no death and no defeat presentation)
			sl = (not gone and type(triggerArgs) == "table" and triggerArgs.Silent and triggerArgs.SkipOnDeathFunction) and 1 or nil }, true) then
		Count(gone and "despawnSent" or "deathSent")
		local by = killer and (killer == CoopPlayers.GetHero(1) and "host hero"
			or (CoopPlayers.IsPlayerHero(killer) and ("puppet of player " .. tostring(Online.NetIdOfCoop(CoopPlayers.GetPlayerByHero(killer)))))
			or tostring(killer.Name)) or "-"
		if C("deathSent", true) + C("despawnSent", true) <= 40 then
			log("host: EnemyDeath %d %s%s (killer %s, weapon %s, death weapon %s)", n, tostring(e.Name), gone and " [despawn]" or "", by,
				tostring(triggerArgs and triggerArgs.SourceWeapon), tostring(dw))
		end
	end
end

---------------------------------------------------------------- host: snapshots, sync

local function HostTick(t)
	-- enemies gone without KillEnemy (Destroy, cleanup)
	for n, e in pairs(state.enemies) do
		if e.IsDead or (ActiveEnemies and ActiveEnemies[e.ObjectId] ~= e) then
			HostDeath(n, e, not e.IsDead, nil)
		end
	end
	if GuestCount() == 0 or not InRunRoom() or (SyncHero and SyncHero.state.atMainMenu) then return end
	if t - state.lastSnap < 1000 / SNAP_HZ then return end
	state.lastSnap = t
	-- 0.6.14: an enemy that went invisible or came back (the game's EnemyInvisibility / EnemyHandleInvisibleAttack)
	state.visSent = state.visSent or {}
	for n, e in pairs(state.enemies) do
		local inv = e.IsInvisible and true or false
		if (state.visSent[n] or false) ~= inv then
			state.visSent[n] = inv
			Send("EnemyVis", { n = n, v = inv or nil }, true)
			Count("visSent")
		end
	end
	-- 0.6.19: an enemy that became invulnerable or vulnerable again (a boss's stage change), Alecto's rage meter
	state.invSent, state.rageSent = state.invSent or {}, state.rageSent or {}
	for n, e in pairs(state.enemies) do
		local fl, pf = e.InvulnerableFlags, e.PersistentInvulnerableFlags
		local inv = (type(fl) == "table" and next(fl) ~= nil) or (type(pf) == "table" and next(pf) ~= nil) or false
		if (state.invSent[n] or false) ~= inv then
			state.invSent[n] = inv
			Send("EnemyInv", { n = n, v = inv or nil }, true)
			Count("invSent")
			if C("invSent", true) <= 12 then
				log("host: %s %s is %s: sent to the guests", tostring(e.Name), tostring(n), inv and "invulnerable" or "vulnerable again")
			end
		end
		if type(e.RageFraction) == "number" and not e.Enraged then
			local fr = math.floor(e.RageFraction * 100 + 0.5)
			if state.rageSent[n] ~= fr then
				state.rageSent[n] = fr
				Send("BossFx", { n = n, f = "meter", fr = fr }, true)
				Count("fxSent")
			end
		end
	end
	local list = {}
	for n, e in pairs(state.enemies) do
		local x, y = Loc(e.ObjectId)
		if x then
			list[#list + 1] = { n = n, x = x, y = y, a = Ang(e.ObjectId), h = e.Health or 0, hb = e.HealthBuffer or 0 }
		end
	end
	table.sort(list, function(a, b) return a.n < b.n end)
	local ok, size = Send("EnemySnap", { t = t, s = EnemyLogic.EncodeSnap(list) }, false)
	if ok then
		Count("snapSent")
		if type(size) == "number" then state.snapBytes:Add(size) end
	end
end

local function OnSyncReq(d, session, peer)
	if session.role ~= "host" then return end
	if d.r ~= state.serial then
		log("host: EnemySyncReq from player %s for serial %s, the host is on %d: nothing sent", tostring(d.p),
			tostring(d.r), state.serial)
		return
	end
	local n = 0
	local nets = {}
	for net in pairs(state.enemies) do nets[#nets + 1] = net end
	table.sort(nets)
	for _, net in ipairs(nets) do
		local e = state.enemies[net]
		if e and not e.IsDead and Send("EnemySpawn", SpawnMsg(net, e, true), true, peer) then n = n + 1 end
	end
	Count("syncSent", n)
	log("host: EnemySyncReq from player %s (serial %d): %d live enemies sent", tostring(d.p), state.serial, n)
end

---------------------------------------------------------------- host: EnemyHit

-- 0.6.4: a status effect a guest's own attack put on its mirror: the same effect on the host's
-- enemy, applied from that player's puppet (the effect is defined on the hero weapons'
-- projectiles; the puppet's own weapons are tried in turn until the enemy has it).
local function OnEnemyEffect(d, session)
	if session.role ~= "host" or not Online.IsRemoteId(d.p) or d.r ~= state.serial then return end
	local e = state.enemies[d.n]
	local puppet = CoopPlayers.GetHero(Online.CoopIndexOf(d.p))
	-- 0.6.17: a downed player puts nothing on the enemies (see the Damage wrap)
	if puppet and puppet.HadesOnlineDown then
		Count("effectWhileDown")
		if C("effectWhileDown", true) <= 5 then
			log("host: effect %s from player %d on %s not applied: that player is down", tostring(d.e), d.p, tostring(d.n))
		end
		return
	end
	if not e or e.IsDead or not e.ObjectId or not puppet or not puppet.ObjectId or type(d.e) ~= "string" then
		Count("effectUnknown")
		return
	end
	-- 0.6.12: the weapon that applied this effect for this player before goes first, at once (the stacking
	-- curses come often: each report is one stack on the host's enemy, whose count every PC shows)
	state.effectWeapon = state.effectWeapon or {}
	local ck = tostring(d.p) .. "|" .. d.e
	local cached = state.effectWeapon[ck]
	if cached and not ((puppet.Weapons and puppet.Weapons[cached]) or cached == "RangedWeapon" or cached == "RushWeapon"
		or (state.effectEquipped and state.effectEquipped[tostring(puppet.ObjectId) .. "|" .. cached])) then
		state.effectWeapon[ck], cached = nil, nil
	end
	if cached then
		local ok = pcall(ApplyEffectFromWeapon, { WeaponName = cached, EffectName = d.e, Id = puppet.ObjectId, DestinationId = e.ObjectId })
		if ok then
			Count("effectApplied")
			return
		end
		state.effectWeapon[ck] = nil
	end
	thread(function()
		local tried = {}
		local weapons = {}
		for name in pairs(puppet.Weapons or {}) do weapons[#weapons + 1] = name end
		table.sort(weapons)
		for _, w in ipairs({ "RangedWeapon", "RushWeapon" }) do
			if not (puppet.Weapons and puppet.Weapons[w]) then weapons[#weapons + 1] = w end
		end
		local had = false
		-- 0.6.13: the weapon the guest hit with goes first. A weapon the puppet does not have (a boon's own: a
		-- lightning bolt, a rift, a blade) is equipped on it for this (its effects are defined there; it fires nothing)
		if type(d.w) == "string" and WeaponData and WeaponData[d.w] then
			if not (puppet.Weapons and puppet.Weapons[d.w]) then
				state.effectEquipped = state.effectEquipped or {}
				local ek = tostring(puppet.ObjectId) .. "|" .. d.w
				if not state.effectEquipped[ek] then
					state.effectEquipped[ek] = true
					pcall(EquipWeapon, { Name = d.w, DestinationId = puppet.ObjectId })
					Count("effectWeaponEquipped")
				end
			end
			table.insert(weapons, 1, d.w)
		end
		for _, w in ipairs(weapons) do
			if not tried[w] then
				tried[w] = true
				local before = e.ActiveEffects and e.ActiveEffects[d.e]
				local ok = pcall(ApplyEffectFromWeapon, { WeaponName = w, EffectName = d.e, Id = puppet.ObjectId,
					DestinationId = e.ObjectId })
				wait(0.15)
				local has = e.ActiveEffects and e.ActiveEffects[d.e]
				if ok and has and (has ~= before or not before) then
					Count("effectApplied")
					state.effectWeapon[ck] = w
					if C("effectApplied", true) <= 20 then
						log("host: player %d's effect %s on %s %d applied from the puppet's %s", d.p, d.e, tostring(e.Name), d.n, w)
					end
					return
				end
				if ok and has then had = true end
			end
		end
		if had then
			Count("effectRefreshed")
			return
		end
		Count("effectFailed")
		if C("effectFailed", true) <= 10 then
			log("host: player %d's effect %s on %s %d: none of the puppet's weapons (%s) applies it", d.p, d.e,
				tostring(e.Name), d.n, table.concat(weapons, ","))
		end
	end)
end

local function OnEnemyHit(d, session)
	if session.role ~= "host" or not Online.IsRemoteId(d.p) then return end
	local amount = tonumber(d.d) or 0
	if d.r ~= state.serial then
		state.ledger:Count(d.p, "unknown", amount)
		Count("hitUnknown")
		return
	end
	local e = state.enemies[d.n]
	if not e or e.IsDead or (e.Health or 0) <= 0 then
		state.ledger:Count(d.p, "unknown", amount)
		Count("hitUnknown")
		if C("hitUnknown", true) <= 10 then
			log("host: EnemyHit from player %d on %s (%s dmg): no such live enemy", d.p, tostring(d.n), tostring(d.d))
		end
		return
	end
	local puppet = CoopPlayers.GetHero(Online.CoopIndexOf(d.p))
	-- 0.6.17: a downed player deals no damage (see the Damage wrap)
	if puppet and puppet.HadesOnlineDown then
		Count("hitWhileDown")
		if C("hitWhileDown", true) <= 5 then
			log("host: EnemyHit from player %d (%s, %s dmg) not applied: that player is down", d.p, tostring(d.w), tostring(d.d))
		end
		return
	end
	if ALLY_MIRRORS[tostring(e.Name)] then
		Count("hitOnAlly")
		return
	end
	local before = (e.Health or 0) + (e.HealthBuffer or 0)
	local args = {
		DamageAmount = amount, SourceWeapon = d.w, IsCrit = d.c and true or nil,
		AttackerTable = puppet, AttackerId = puppet and puppet.ObjectId or nil,
		triggeredById = e.ObjectId, TriggeredByTable = e, HadesOnlineHit = d.p,
		-- what the shipped OnHit would have set (the damage text groups numbers by them)
		SourceProjectile = d.pj or d.w, AttackerName = puppet and puppet.Name or nil,
	}
	if puppet and d.w then
		local okW, wd = pcall(GetWeaponData, puppet, d.w)
		if okW then args.AttackerWeaponData = wd end
	end
	state.applyHit = { victim = e, reached = false }
	local ok, err
	if puppet then
		ok, err = pcall(HeroContext.RunWithHeroContext, puppet, Damage, e, args)
	else
		ok, err = pcall(Damage, e, args)
	end
	local ap = state.applyHit
	state.applyHit = nil
	-- the hit took the last health but the game's Damage did not get to Kill (an error
	-- in its presentation part): the kill must still happen on the host
	if ap.reached and (e.Health or 1) <= 0 and not e.IsDead and not e.CannotDieFromDamage
		and not (e.Phases ~= nil and (e.CurrentPhase or 1) < e.Phases) then
		Count("hitKillFallback")
		log("host: EnemyHit took %d %s to 0 health without a kill: Kill()", d.n, tostring(e.Name))
		if puppet then
			HeroContext.RunWithHeroContext(puppet, Kill, e, args)
		else
			thread(Kill, e, args)
		end
	end
	local after = (e.Health or 0) + (e.HealthBuffer or 0)
	if ok and ap.reached then
		state.ledger:Count(d.p, "applied", amount)
		Count("hitApplied")
		if C("hitApplied", true) <= 25 or C("hitApplied") % 50 == 0 then
			log("host: EnemyHit from player %d: %s dmg %s on %d %s -> applied (health+armour %s -> %s%s)", d.p,
				tostring(d.w), tostring(d.d), d.n, tostring(e.Name), tostring(before), tostring(after),
				e.IsDead and ", killed" or "")
		end
	else
		state.ledger:Count(d.p, "refused", amount)
		Count("hitRefused")
		if C("hitRefused", true) <= 20 then
			log("host: EnemyHit from player %d: %s dmg %s on %d %s -> refused by the game (%s)", d.p, tostring(d.w),
				tostring(d.d), d.n, tostring(e.Name), ok and "invulnerable or 0 damage" or tostring(err))
		end
	end
end

---------------------------------------------------------------- host: encounter

local function LiveNets()
	local out = {}
	for n, e in pairs(state.enemies) do
		if not e.IsDead then out[#out + 1] = n end
	end
	table.sort(out)
	return out
end

---------------------------------------------------------------- guest: clock, queue

local function UpdateOffset(t)
	state.clock:Update(t, Now())
end

local function LocalTime(t)
	return state.clock:Local(t, Now())
end

local function RenderTime() return Now() - RENDER_DELAY_MS end

local function Enqueue(kind, d)
	UpdateOffset(d.t)
	local lt = LocalTime(d.t)
	local q = state.queue
	local i = #q
	while i >= 1 and q[i].lt > lt do i = i - 1 end
	table.insert(q, i + 1, { lt = lt, kind = kind, d = d })
end

---------------------------------------------------------------- guest: mirrors

-- Fields of a copy of EnemyData that would run gameplay code on the guest
-- (spawn-side scripts, AI, loot, encounter, death scripts) or roll the guest's RNG.
local STRIP = {
	"DistanceTriggers", "SpawnUnthreadedEvents", "AdditionalEnemySetupFunctionName", "OnSpawnFireFunction",
	"PermanentlyEnrage", "SelectCustomSpawnOptions", "OnSpawnVoiceLines", "RandomFlipHorizontal", "SpeedMin", "SpeedMax",
	"ScaleMin", "ScaleMax", "RespawnOnDeath", "RespawnInPlaceOnDeath", "RespawnAtIdOnDeath", "CharacterInteractions",
	"OnHitFunctionName", "OnDamagedFunctionName", "OnFinalDamageFunctionName", "AggroSpawnsOnHit", "OnDeathFunctionName",
	"OnDeathThreadedFunctionName", "OnHealthBufferDepleteFunctionName", "OnHealthBufferedFunctionName",
	"FireWeaponOnActivationFinished", "OnActivationFinishedVoiceLines", "PreDeathFunctionName", "SpawnUnitOnDeath",
	"SpawnBossOnDeath", "OnDeathSpawnEncounter", "KillSpawnsOnDeath", "WipeEnemiesOnKill", "WipeEnemyTypesOnKill",
	"EnrageOnDeath", "SupportAIUnitId", "OnHitForcedWeapon", "PreDamageIfEncounterCompleted", "MoneyDropOnDeath",
	"HealDropOnDeath", "OnHitVoiceLines", "OnHitByWeaponVoiceLines", "LowHealthVoiceLines", "CriticalHealthVoiceLines",
	"DeathVoiceLines", "OnKillVoiceLines", "OnKillGlobalVoiceLines", "OnDeathVoiceLines", "UseableOnHit",
}

local function HeroUnit()
	local h = CoopPlayers.GetHero(1)
	return h and h.ObjectId
end

local function MakeMirror(d)
	local data = EnemyData and EnemyData[d.nm]
	if not data then
		log("guest: EnemySpawn %s: unknown enemy %s", tostring(d.n), tostring(d.nm))
		Count("spawnUnknownName")
		return nil
	end
	local unit
	local mapUnit = false
	if d.id then
		local ok, name = pcall(GetName, { Id = d.id, CheckInactive = true })
		if ok and name ~= nil and name ~= "" then
			unit = d.id
			mapUnit = true
			pcall(Activate, { Id = unit, DoPresentation = d.act and not d.sy })
		else
			-- the map's unit is gone on this PC (GetName gives "" for a destroyed unit): a new one
			log("guest: EnemySpawn %d %s: pre-placed unit %s does not exist on this map: spawned anew", d.n, tostring(d.nm),
				tostring(d.id))
			Count("spawnNoUnit")
		end
	end
	if not unit then
		local at = HeroUnit()
		if not at then return nil end
		unit = SpawnUnit({ Name = d.nm, Group = "Standing", DestinationId = at, DoActivatePresentation = d.act and not d.sy })
		if not unit or unit == 0 then
			log("guest: EnemySpawn %d %s: SpawnUnit failed", d.n, tostring(d.nm))
			Count("spawnFailed")
			return nil
		end
		Teleport({ Id = unit, OffsetX = d.x, OffsetY = d.y })
	end
	local e = DeepCopyTable(data)
	e.ObjectId = unit
	for _, k in ipairs(STRIP) do e[k] = nil end
	e.RequiredKill = false
	e.CanBeAggroed = false
	e.HadesOnlineMirror = d.n
	e.CannotDieFromDamage = true
	if d.w then
		e.WeaponName = d.w
		e.SkipSetupSelectWeapon = true
	end
	-- the host's elite attributes for this enemy type (the room table, put back afterwards)
	local room = CurrentRun and CurrentRun.CurrentRoom
	local prevElite
	if room and e.IsElite then
		room.EliteAttributes = room.EliteAttributes or {}
		prevElite = room.EliteAttributes[d.nm]
		room.EliteAttributes[d.nm] = d.el or {}
	end
	local gsSpawns = GameState and GameState.EnemySpawns and GameState.EnemySpawns[d.nm]
	SyncRoom.mirrorSetup = true
	local ok, err = pcall(SetupEnemyObject, e, CurrentRun, { IgnoreAI = true, SkipSpawnVoiceLines = true })
	SyncRoom.mirrorSetup = false
	if room and e.IsElite then room.EliteAttributes[d.nm] = prevElite end
	if GameState and GameState.EnemySpawns then GameState.EnemySpawns[d.nm] = gsSpawns end -- no records on the guest
	if not ok then
		log("guest: SetupEnemyObject for mirror %d %s failed: %s", d.n, tostring(d.nm), tostring(err))
		Count("spawnFailed")
		-- 0.6.7: a unit of the map itself (a boss) is never destroyed for this: the mirror takes it as it is
		-- (seen: Hades' own unit went on a failed setup, every later spawn failed too, no Hades on that PC)
		if not mapUnit then
			pcall(Destroy, { Id = unit })
			return nil
		end
		log("guest: mirror %d %s keeps the map's unit %s although its setup failed", d.n, tostring(d.nm), tostring(unit))
	end
	if d.w then pcall(EquipWeapon, { Name = d.w, DestinationId = unit }) end
	if d.spd then
		e.MoveSpeed = d.spd
		pcall(SetUnitProperty, { Property = "Speed", Value = d.spd, DestinationId = unit })
	end
	if d.sc then
		e.Scale = d.sc
		pcall(SetScale, { Fraction = d.sc, Id = unit })
	end
	if d.fl then pcall(FlipHorizontal, { Id = unit }) end
	e.MaxHealth = d.mh or e.MaxHealth
	e.Health = d.h or e.Health
	if d.hb ~= nil then e.HealthBuffer = d.hb end
	if e.SupportAIWeaponSetOptions ~= nil or d.sup then
		-- a Fury boss: the host's support sisters (an empty list = none), never this PC's roll
		e.SupportAINames = {}
		for i, v in ipairs(d.sup or {}) do e.SupportAINames[i] = v end
	end
	pcall(SetAngle, { Id = unit, Angle = d.a or 0 })
	local m = { e = e, unit = unit, track = EnemyLogic.NewTrack(12, 120, JUMP_DISTANCE), born = Now(), lastSeen = Now() }
	m.track:Push(LocalTime(d.t), d.x, d.y, d.a or 0)
	state.mirrors[d.n] = m
	state.ids:Map(d.n, unit)
	state.missingSince[d.n] = nil
	if SyncRoom and SyncRoom.OnBossMirror then pcall(SyncRoom.OnBossMirror, e) end
	if e.IsBoss then
		-- every unit of this type on this PC (a boss must exist once: the mirror)
		local name, mirrorUnit = d.nm, unit
		thread(function()
			for _, after in ipairs({ 0, 2, 8 }) do
				if after > 0 then wait(after) end
				local okA, active = pcall(GetIdsByType, { Name = name })
				local list = {}
				for _, id in pairs(okA and active or {}) do
					local x, y = Loc(id)
					list[#list + 1] = string.format("%s%s@%.0f,%.0f", tostring(id), id == mirrorUnit and "(mirror)" or "",
						x or -1, y or -1)
				end
				local okN, nm = pcall(GetName, { Id = mirrorUnit })
				local mx, my = Loc(mirrorUnit)
				log("guest: boss %s: units of this type on this PC %d s after the mirror: %d [%s]; mirror unit %s name %s at %s,%s",
					tostring(name), after, #list, table.concat(list, " "), tostring(mirrorUnit), tostring(okN and nm),
					tostring(mx), tostring(my))
				if after == 2 and OnlineFlag("devbosscam") then
					-- DEV: show the boss's spot on this PC for 6 s
					pcall(PanCamera, { Ids = mirrorUnit, Duration = 0.5 })
					wait(6)
					local hero = CurrentRun and CurrentRun.Hero
					if hero then pcall(LockCamera, { Id = hero.ObjectId, Duration = 0.5 }) end
				end
			end
		end)
	end
	Count("mirrorMade")
	if d.id then Count("mirrorPre") end
	if d.sy then Count("mirrorSync") end
	if C("mirrorMade", true) <= 30 then
		log("guest: mirror %d %s = unit %s%s%s at %.0f,%.0f health %s/%s armour %s weapon %s elite %s", d.n, tostring(d.nm),
			tostring(unit), d.id and " (this map's pre-placed unit)" or "", d.sy and " [sync]" or "", d.x or 0, d.y or 0,
			tostring(e.Health), tostring(e.MaxHealth), tostring(e.HealthBuffer), tostring(d.w),
			d.el and table.concat(d.el, "+") or "-")
	end
	return m
end

local function DestroyWaypoint(m)
	if m.wp then pcall(Destroy, { Id = m.wp }) end
	m.wp = nil
end

-- The host said this enemy died (or left: gone).
-- 0.6.16: Hades' darkness (Extreme Measures 4, his last phase: the game's HadesReverseDarkness puts a vignette on
-- unit 40000, the host's hero) was the host's alone: the host fought in the dark, the guests in the light. Now
-- every player has it around the own hero, and it ends for everybody with the fight.
local DARK_ANIMS = { "HadesReverseDarknessVignette", "HadesReverseDarknessVignetteHold" }
local function DarknessOff(why)
	if not state.hadesDark then return end
	state.hadesDark = nil
	local hero = CoopPlayers.GetMainHero()
	if hero and hero.ObjectId then
		for _, name in ipairs(DARK_ANIMS) do pcall(StopAnimation, { DestinationId = hero.ObjectId, Name = name }) end
		pcall(StopAnimation, { DestinationId = hero.ObjectId, Name = "HadesReverseDarknessGroundFog" })
	end
	log("guest: Hades' darkness around this PC's hero ends (%s)", tostring(why))
end
local function DarknessOn(m)
	local hero = CoopPlayers.GetMainHero()
	if state.hadesDark or not hero or not hero.ObjectId then return end
	state.hadesDark = true
	thread(function()
		wait(0.5) -- the weapon's wind-up on the host
		if not state.hadesDark or m.e.IsDead then return end
		local ok, err = pcall(CreateAnimation, { DestinationId = hero.ObjectId, Name = DARK_ANIMS[1] })
		log("guest: Hades' darkness around this PC's hero, as on the host: %s", ok and "on" or tostring(err))
	end)
end

-- 0.6.18: the unit's own death weapons that only hurt (a Bloodless' last bomb, a chariot's blast, a rat's puddle, a
-- cube or mine destroyed before its fuse): the host's engine fires them when its unit dies; a mirror is only
-- removed, so a guest saw nothing and was never hurt. Not the ones that make new units (a shade's soul, eggs):
-- those units are the host's and come as mirrors.
local DEATH_WEAPONS = { BloodlessGrenadierDeathDrop = true, BloodlessPitcherDeathLob = true, BloodlessSelfDestructDeathLob = true,
	ChariotRamDeathWeapon = true, RatDeathPuddle = true, ShadeNakedEliteTrapDeath = true, BlastCubeExplosion = true,
	BloodMineBlast = true, ImpulseMineBlast = true }

-- 0.6.18: this PC's hero made the kill (the host says so): what the game's KillEnemy does for the killer. Until now
-- a guest's on-kill boons never fired (the enemy dies on the host; a mirror is only removed): Ares' and Poseidon's
-- kill buffs, Aphrodite's weakening cloud at the dead enemy, the fists' heal on a kill, life on a kill.
local function OwnKill(n, e, weapon)
	local hero = CoopPlayers.GetHero(1)
	if not hero or hero.IsDead or not hero.ObjectId or (SyncRoom and SyncRoom.IsDown()) then return end
	hero.LastKillTime = _worldTime
	local fired = {}
	if not e.SkipModifiers then
		for _, wd in pairs(GetHeroTraitValues("OnEnemyDeathWeapon")) do
			if type(wd) == "table" and wd.Weapon and (not wd.RequiredKillWeapons or Contains(wd.RequiredKillWeapons, weapon)) then
				if wd.FireAtDeathLocation then
					pcall(FireWeaponFromUnit, { Weapon = wd.Weapon, Id = hero.ObjectId, DestinationId = e.ObjectId, FireFromTarget = true })
				else
					pcall(FireWeaponFromUnit, { Weapon = wd.Weapon, Id = hero.ObjectId, DestinationId = hero.ObjectId })
				end
				fired[#fired + 1] = tostring(wd.Weapon)
			end
		end
		for _, fn in pairs(GetHeroTraitValues("OnEnemyDeathFunction")) do
			if type(_G[fn]) == "function" then
				pcall(_G[fn])
				fired[#fired + 1] = tostring(fn) .. "()"
			end
		end
	end
	if weapon and type(hero.OnKillWeapons) == "table" and type(hero.OnKillWeapons[weapon]) == "table" then
		for w in pairs(hero.OnKillWeapons[weapon]) do
			pcall(FireWeaponFromUnit, { Weapon = w, AutoEquip = true, Id = hero.ObjectId, DestinationId = e.ObjectId })
			fired[#fired + 1] = tostring(w)
		end
	end
	-- (life on a kill: the game's own roll and drop, at the mirror)
	if weapon and type(CheckOnKillWeaponUpgrades) == "function" then pcall(CheckOnKillWeaponUpgrades, hero.ObjectId, e, weapon) end
	Count("ownKill")
	if #fired > 0 then Count("ownKillEffect", #fired) end
	if C("ownKill", true) <= 3 or (#fired > 0 and C("ownKillEffect", true) <= 12) then
		log("guest: mirror %d %s was this PC's hero's kill (%s): its on-kill effects here: %s", n, tostring(e.Name), tostring(weapon),
			#fired > 0 and table.concat(fired, ", ") or "none (no such boon)")
	end
end

local function MirrorDie(n, m, gone, fused, d)
	state.mirrors[n] = nil
	-- 0.6.19: its rage's screen tint ends with it (the game's EnrageUnit does that on the host)
	if m.e and (m.e.Enraged or m.e.PermanentEnraged) then
		m.e.Enraged, m.e.PermanentEnraged = false, nil
		pcall(AdjustColorGrading, { Name = "Off", Duration = 0.45 })
	end
	-- a boss speaks after its death (its defeat dialogue): keep its table for BossText
	if m.e and m.e.IsBoss then
		state.deadMirrors = state.deadMirrors or {}
		state.deadMirrors[n] = m.e
	end
	state.ids:Remove(n)
	DestroyWaypoint(m)
	local e = m.e
	if e.IsDead then return end
	e.IsDead = true
	if e.Name == "Hades" then DarknessOff("the boss is gone") end
	local id = e.ObjectId
	state.dying[id] = true
	-- 0.6.18: see OwnKill (before the mirror's effects and the unit go)
	if not gone and d and d.kp ~= nil and d.kp == Online.LocalPlayerId() then
		local ok, err = pcall(OwnKill, n, e, d.kw)
		if not ok then log("guest: on-kill effects for mirror %d failed: %s", n, tostring(err)) end
	end
	pcall(Stop, { Id = id })
	pcall(ClearEffect, { Id = id, All = true, BlockAll = true })
	pcall(StopStatusAnimation, e)
	pcall(CleanupEnemy, e)
	-- this PC's own cast ammo lodged in the mirror drops, as in the shipped Kill
	local ammo = 0
	if type(e.StoredAmmo) == "table" and not IsEmpty(e.StoredAmmo) then
		for i = 1, TableLength(e.StoredAmmo) do
			local a = e.StoredAmmo[i]
			local main = CoopPlayers.CoopHeroes and CoopPlayers.CoopHeroes[1]
			-- only this PC's own hero's ammo (another player's is refused by CheckAmmoDrop, SyncParty)
			if a and not (a.AttackerId and main and a.AttackerId ~= main.ObjectId) then
				a.ForceMin, a.ForceMax, a.UpwardForceMin, a.UpwardForceMax = 75, 200, 500, 700
				a.Angle, a.LocationX, a.LocationY = nil, nil, nil
				local ok, err = pcall(CheckAmmoDrop, CurrentRun, id, a)
				if ok then ammo = ammo + 1 else log("guest: ammo drop from mirror %d failed: %s", n, tostring(err)) end
			end
		end
		e.StoredAmmo = {}
	end
	if ammo > 0 then
		Count("ammoDropped", ammo)
		log("guest: mirror %d %s: %d lodged ammo of this PC's hero dropped", n, tostring(e.Name), ammo)
	end
	pcall(thread, HandleTetherParentDeath, e)
	if type(e.MultiFuryObstacleIds) == "table" then
		-- as the game's Kill does for a Fury boss: the sisters' figures go with it
		for _, fid in pairs(e.MultiFuryObstacleIds) do pcall(Destroy, { Ids = fid }) end
		e.MultiFuryObstacleIds = nil
	end
	if ActiveEnemies then ActiveEnemies[id] = nil end
	Count(gone and "mirrorGone" or "mirrorDied")
	if not gone and d and d.sl == 1 then
		-- (0.6.20) the host's game took it away silently: no death animation, no boss defeat presentation here
		log("guest: mirror %d %s was taken away silently on the host (no defeat presentation): removed", n, tostring(e.Name))
		gone = true
	end
	if gone then
		pcall(Destroy, { Id = id })
		state.dying[id] = nil
		return
	end
	-- 0.6.15: a mine or a blast cube whose fuse burnt down on the host: the game fires its blast when the unit is
	-- killed (the unit's own death weapon); a mirror is only removed, so a guest saw no explosion and was never
	-- hurt by one. The same blast from the mirror here (it hurts this PC's hero; enemies are the host's).
	if fused and type(e.FuseWarningWeapon) == "string" then
		local ok, err = pcall(FireWeaponFromUnit, { Weapon = e.FuseWarningWeapon, Id = id, DestinationId = id, AutoEquip = true })
		Count("mirrorBlast")
		if C("mirrorBlast", true) <= 5 or not ok then
			log("guest: mirror %d %s: its fuse burnt down on the host: %s fired here: %s", n, tostring(e.Name), e.FuseWarningWeapon,
				ok and "ok" or tostring(err))
		end
	end
	-- 0.6.18: see DEATH_WEAPONS (a fused unit's blast is the one above)
	if not fused and d and type(d.dw) == "string" and DEATH_WEAPONS[d.dw] then
		local ok, err = pcall(FireWeaponFromUnit, { Weapon = d.dw, Id = id, DestinationId = id, AutoEquip = true })
		Count("mirrorDeathWeapon")
		if C("mirrorDeathWeapon", true) <= 8 or not ok then
			log("guest: mirror %d %s died: its death weapon %s fired here: %s", n, tostring(e.Name), d.dw, ok and "ok" or tostring(err))
		end
	end
	-- 0.6.0: a boss's own defeat presentation (camera on the boss, black backdrop, "FURY
	-- VANQUISHED" / "BIOME CLEARED" banner, its voice line), as the game runs it on the PC
	-- where the boss died; its defeat dialogue, if any, comes from the host (BossText)
	local data = EnemyData and EnemyData[e.Name]
	local fnName = e.IsBoss and data and data.OnDeathFunctionName
	if type(fnName) == "string" and fnName:find("KillPresentation$") and type(_G[fnName]) == "function" then
		local args = DeepCopyTable(data.OnDeathFunctionArgs or {})
		args.AddInterBiomeTimerBlock = nil
		Count("bossKillPresentation")
		log("guest: mirror %d %s died: the boss's own %s", n, tostring(e.Name), fnName)
		thread(function()
			local ok, err = pcall(_G[fnName], e, args)
			if not ok then log("guest: %s for mirror %d failed: %s", fnName, n, tostring(err)) end
			state.dying[id] = nil
		end)
		return
	end
	if e.DeathAnimation ~= nil and not e.ManualDeathAnimation and m.lastAnim ~= e.DeathAnimation then
		pcall(SetAnimation, { Name = e.DeathAnimation, DestinationId = id })
	end
	thread(function()
		pcall(KillPresentation, e, {})
		if e.DestroyDelay and e.DestroyDelay > 0 then wait(e.DestroyDelay) end
		pcall(Destroy, { Id = id })
		state.dying[id] = nil
	end)
end

local function ApplyHealth(m, h, hb)
	local e = m.e
	if type(h) == "number" and h ~= e.Health then
		local delta = (e.Health or h) - h
		e.Health = h
		if not e.HasHealthBar and e.MaxHealth and h < e.MaxHealth then pcall(CreateHealthBar, e) end
		pcall(UpdateHealthBar, e, delta, { Force = true })
	end
	if type(hb) == "number" and hb ~= (e.HealthBuffer or 0) then
		local had = (e.HealthBuffer or 0) > 0
		e.HealthBuffer = hb
		if had and hb <= 0 then
			pcall(DoEnemyHealthBufferDeplete, e)
			thread(ArmorBreakPresentation, e)
			Count("armourBroken")
		end
		pcall(UpdateHealthBar, e, 0, { Force = true })
	end
end

local function UnitFor(d)
	if d.ts then return nil, "self" end
	if d.tp then
		if d.tp == Online.LocalPlayerId() then return HeroUnit(), "this PC's hero" end
		local p = CoopPlayers.GetHero(Online.CoopIndexOf(d.tp))
		if p and p.ObjectId then return p.ObjectId, "puppet of player " .. d.tp end
		return HeroUnit(), "player " .. d.tp .. " (no puppet: this PC's hero)"
	end
	if d.tn then
		local m = state.mirrors[d.tn]
		if m then return m.unit, "mirror " .. d.tn end
		return nil, "unknown mirror " .. d.tn
	end
	if d.tid then
		local x, y = Loc(d.tid)
		if x and d.tx and math.abs(x - d.tx) + math.abs(y - d.ty) < 60 then return d.tid, "map object" end
		if d.tx and HeroUnit() then
			local ok, id = pcall(SpawnObstacle, { Name = "InvisibleTarget", Group = "Standing", DestinationId = HeroUnit() })
			if ok and id then
				Teleport({ Id = id, OffsetX = d.tx, OffsetY = d.ty })
				thread(function() wait(5) pcall(Destroy, { Id = id }) end)
				return id, "point"
			end
		end
	end
	return nil, "none"
end

local function PlayFire(d)
	local m = state.mirrors[d.n]
	if not m then
		Count("fireUnknown")
		return
	end
	local unit = m.unit
	if d.x then
		local x, y = Loc(unit)
		if x and math.abs(x - d.x) + math.abs(y - d.y) > 8 then Teleport({ Id = unit, OffsetX = d.x, OffsetY = d.y }) end
	end
	if d.a then pcall(SetAngle, { Id = unit, Angle = d.a }) end
	local dest, what = UnitFor(d)
	if d.ts then dest = unit end
	local args = {}
	for k, v in pairs(d.o or {}) do args[k] = v end
	args.Weapon, args.Id, args.DestinationId, args.AutoEquip = d.w, unit, dest, true
	local ok, err = pcall(FireWeaponFromUnit, args)
	if ok then
		Count("firePlayed")
		if C("firePlayed", true) <= 25 then
			log("guest: EnemyFire %d %s %s at %s", d.n, tostring(m.e.Name), tostring(d.w), what)
		end
	else
		Count("fireFailed")
		log("guest: EnemyFire %d %s failed: %s", d.n, tostring(d.w), tostring(err))
	end
end

-- 0.6.18: what an enemy shows before it attacks. The host's AI scripts call these on its unit (the white flash, the
-- shake, a tint, the wind-up sound); a mirror has no AI, so a guest only saw the wind-up animation and the attack
-- itself. The host sends each call with the enemy's animations ("EnemyAnim", k = f / h / o / x / p).
local WARN_PLAY = { f = "Flash", h = "Shake", o = "SetColor", x = "StopFlashing", p = "PlaySound" }

local function PlayAnim(d)
	local m = state.mirrors[d.n]
	if not m then
		Count("animUnknown")
		return
	end
	local args = {}
	for k, v in pairs(d.o or {}) do args[k] = v end
	args.Name, args.DestinationId = d.nm, m.unit
	-- 0.6.18: the enemy's attack warning (white flash, shake, tint, wind-up sound), see WARN_PLAY
	local warn = WARN_PLAY[d.k]
	if warn then
		args.Name, args.DestinationId = nil, nil
		args.Id = m.unit
		if d.k == "p" then args.Name = d.nm end
		if type(d.c) == "table" then args.Color = { d.c[1], d.c[2], d.c[3], d.c[4] } end
		if m.e.IsDead or type(_G[warn]) ~= "function" then return end
		if pcall(_G[warn], args) then Count("warnPlayed") else Count("warnFailed") end
		return
	end
	-- 0.6.19: StopAnimation on the host's enemy
	if d.k == "t" then
		if type(d.ns) == "table" then args.Names = d.ns end
		if pcall(StopAnimation, args) then Count("animStopped") end
		return
	end
	local fn = d.k == "c" and CreateAnimation or SetAnimation
	if pcall(fn, args) then
		Count("animPlayed")
		if d.k ~= "c" then m.lastAnim = d.nm end
	end
end

local function PlaySpawn(d)
	if state.mirrors[d.n] then
		Count("spawnDuplicate")
		return
	end
	MakeMirror(d)
end

local function PlayDeath(d)
	local m = state.mirrors[d.n]
	if not m then
		Count("deathUnknown")
		return
	end
	MirrorDie(d.n, m, d.g == 1, d.fz == 1, d)
end

local PLAY = { spawn = PlaySpawn, fire = PlayFire, anim = PlayAnim, death = PlayDeath }

local function GuestEvent(kind, d, session)
	if session.role ~= "guest" or d.p ~= 1 then return end
	if not Following() then return end
	if d.r ~= state.serial or not state.ready then
		-- for a room this PC is not in yet (or still loading)
		if type(d.r) == "number" and (d.r > state.serial or (d.r == state.serial and not state.ready)) then
			local f = state.future[d.r] or {}
			state.future[d.r] = f
			f[#f + 1] = { kind = kind, d = d }
			UpdateOffset(d.t)
		else
			Count("staleMsg")
		end
		return
	end
	if kind == "spawn" and d.sy then
		UpdateOffset(d.t)
		PlaySpawn(d)
		return
	end
	Enqueue(kind, d)
end

---------------------------------------------------------------- guest: snapshots, motion

local function OnSnap(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not Following() then return end
	if d.r ~= state.serial or not state.ready then return end
	local list, err = EnemyLogic.DecodeSnap(d.s)
	if not list then
		Count("snapBad")
		log("guest: EnemySnap rejected: %s", tostring(err))
		return
	end
	UpdateOffset(d.t)
	Count("snapRecv")
	local lt = LocalTime(d.t)
	local now = Now()
	local seen = {}
	for _, s in ipairs(list) do
		seen[s.n] = true
		local m = state.mirrors[s.n]
		if m then
			m.track:Push(lt, s.x, s.y, s.a)
			m.lastSeen = now
			ApplyHealth(m, s.h, s.hb)
		else
			-- pending in the queue (spawn not played yet) is not missing
			local queued = false
			for _, q in ipairs(state.queue) do
				if q.kind == "spawn" and q.d.n == s.n then queued = true break end
			end
			if not queued then state.missingSince[s.n] = state.missingSince[s.n] or now end
		end
	end
	for n in pairs(state.missingSince) do
		if not seen[n] then state.missingSince[n] = nil end
	end
	state.lastSnapNets, state.lastSnapAt = seen, now
end

local function MoveMirror(m, rt)
	local x, y, a, mode = m.track:Sample(rt)
	if not x then return end
	local cx, cy = Loc(m.unit)
	if not cx then return end
	local err = math.sqrt((cx - x) ^ 2 + (cy - y) ^ 2)
	state.posErr:Add(err)
	state.roomPosErr:Add(err)
	-- 0.6.0: a jump in the host's stream, or a mirror too far from its target, is snapped
	-- there at once (stage 2 walked / pulled up to 250 units; teleporting and flying
	-- enemies were 408 / 720 units off for a moment)
	local action, residual = EnemyLogic.MoveAction(err, m.moving, mode == "jump" and m.lastMode ~= "jump", MOVE_CFG)
	m.lastMode = mode
	if MOVE_MODE == "teleport" then action, residual = err > 2 and "snap" or "none", 0 end
	state.posErrAfter:Add(residual)
	state.roomPosErrAfter:Add(residual)
	if action == "snap" then
		Teleport({ Id = m.unit, OffsetX = x, OffsetY = y })
		Count(err > MOVE_CFG.snap and "teleportFar" or "snapJump")
		if math.abs(EnemyLogic.AngleDelta(Ang(m.unit), a)) > 3 then pcall(SetAngle, { Id = m.unit, Angle = a }) end
		if m.moving then pcall(Stop, { Id = m.unit }) end
		m.moving = false
		return
	end
	-- "move": the engine's own locomotion (walk animation) toward a waypoint at the
	-- interpolated position; small errors are left alone, a standing enemy faces as on the host
	if action == "walk" or action == "pull" then
		if not m.wp then
			local ok, id = pcall(SpawnObstacle, { Name = "InvisibleTarget", Group = "Standing", DestinationId = m.unit })
			if ok and id then m.wp = id end
		end
		if m.wp then
			Teleport({ Id = m.wp, OffsetX = x, OffsetY = y })
			local t = Now()
			if not m.moving or t - (m.lastMove or 0) > 150 then
				local ok = pcall(Move, { Id = m.unit, DestinationId = m.wp, SuccessDistance = 12 })
				m.moving, m.lastMove = ok, t
				if ok then Count("moveCmd") end
			end
		end
		-- falling behind (a dash the engine walk cannot follow, a slower start): pull 30% closer
		if action == "pull" then
			Teleport({ Id = m.unit, OffsetX = cx + (x - cx) * 0.3, OffsetY = cy + (y - cy) * 0.3 })
			Count("nudge")
		end
	else
		if action == "stop" then
			pcall(Stop, { Id = m.unit })
			m.moving = false
		end
		if not m.moving and math.abs(EnemyLogic.AngleDelta(Ang(m.unit), a)) > 3 then
			pcall(SetAngle, { Id = m.unit, Angle = a })
		end
	end
end

local function GuestTick(t)
	if not state.ready or not Following() then return end
	local rt = RenderTime()
	-- events due
	local q = state.queue
	while q[1] and q[1].lt <= rt do
		local ev = table.remove(q, 1)
		local ok, err = pcall(PLAY[ev.kind], ev.d)
		if not ok then log("guest: %s %s failed: %s", ev.kind, tostring(ev.d.n), tostring(err)) end
	end
	local now = Now()
	for n, m in pairs(state.mirrors) do
		if not m.e.IsDead then
			local ok, err = pcall(MoveMirror, m, rt)
			if not ok and not m.moveErr then
				m.moveErr = true
				log("guest: moving mirror %d failed: %s", n, tostring(err))
			end
			-- 0.6.6: a boss with talk lines (e.g. Hades after the ending) became a talking NPC here after its
			-- dialogue ("..." over it, usable). The host's boss is not: never on a mirror.
			if m.e.IsBoss and m.e.ObjectId and now - (m.vulnAt or 0) >= 1000 then
				m.vulnAt = now
				-- 0.6.7: this PC's copy of the boss's scripts made the mirror invulnerable in the engine (seen
				-- in the Theseus fight: from then on every own hit dealt 0 here and none reached the host).
				-- The host's boss decides about every hit (its Damage refuses one while it is invulnerable).
				pcall(SetVulnerable, { Id = m.e.ObjectId })
				do
					m.e.NextInteractLines = nil
					pcall(UseableOff, { Id = m.e.ObjectId })
					if StatusAnimations and StatusAnimations.WantsToTalk then
						pcall(StopStatusAnimation, m.e, StatusAnimations.WantsToTalk)
					end
				end
				if not m.vulnLogged then
					m.vulnLogged = true
					log("guest: boss mirror %d %s: never a talking NPC on this PC (the host's boss fights)", n,
						tostring(m.e.Name))
				end
			end
			-- not in the host's snapshots for long: the host has no such enemy
			if state.lastSnapAt > 0 and now - m.lastSeen > ORPHAN_REMOVE_MS and now - m.born > ORPHAN_REMOVE_MS then
				log("guest: mirror %d %s not in the host's snapshots for %d ms: removed (orphan)", n, tostring(m.e.Name),
					now - m.lastSeen)
				Count("orphanRemoved")
				MirrorDie(n, m, true)
			end
		end
	end
	-- host enemies without a mirror: ask for the list again
	local missing = 0
	for _, since in pairs(state.missingSince) do
		if now - since > MISSING_GRACE_MS then missing = missing + 1 end
	end
	if missing > 0 and now - state.lastSyncReq > SYNC_REQ_MIN_MS then
		state.lastSyncReq = now
		Count("syncReqMissing")
		log("guest: %d host enemies without a mirror for > %d ms: EnemySyncReq", missing, MISSING_GRACE_MS)
		Send("EnemySyncReq", {}, true)
	end
end

---------------------------------------------------------------- guest: encounter

local function OnEncounterStart(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not Following() then return end
	local room = CurrentRun and CurrentRun.CurrentRoom
	local enc = room and room.Encounter
	log("guest: EncounterStart %s (serial %s, this PC on %s; local encounter %s)", tostring(d.nm), tostring(d.r),
		tostring(state.serial), tostring(enc and enc.Name))
	if d.r ~= state.serial or not enc then return end
	enc.InProgress = true
	enc.Completed = false
	-- 0.6.11: the Asphodel boat (B_Wrapping01, encounter WrappingAsphodel): its start sets the boat going (the
	-- landing moved away, the scenery moving past). Its events are the host's encounter, so a guest never ran
	-- them, and at the end the walls between the boat and the exit stayed: the guest could not reach the door.
	if type(enc.WrappingData) == "table" and type(WrappingEncounterStartPresentation) == "function" and not enc.HadesOnlineWrap then
		enc.HadesOnlineWrap = "started"
		thread(function()
			local ok, err = pcall(WrappingEncounterStartPresentation, enc)
			log("guest: the boat's start (WrappingEncounterStartPresentation): %s", ok and "done" or tostring(err))
		end)
	end
	if enc.EncounterType ~= "NonCombat" then
		pcall(ShowSuperMeter)
		if not enc.DelayedStart then
			thread(function()
				local ok, err = pcall(StartEncounterEffects, CurrentRun)
				log("guest: StartEncounterEffects for this PC's hero: %s", ok and "done" or tostring(err))
			end)
		end
	end
	Count("encounterStart")
end

local function OnEncounterEnd(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not Following() then return end
	local room = CurrentRun and CurrentRun.CurrentRoom
	local enc = room and room.Encounter
	local mine, theirs = {}, {}
	for n in pairs(state.mirrors) do mine[n] = true end
	local orphans, missing = {}, {}
	for _, n in ipairs(d.live or {}) do
		theirs[n] = true
		if not mine[n] then missing[#missing + 1] = n end
	end
	for n in pairs(mine) do
		if not theirs[n] then orphans[#orphans + 1] = n end
	end
	log("guest: EncounterEnd %s (serial %s): host enemies alive %d, mirrors %d; mirrors without a host enemy %d, host "
		.. "enemies without a mirror %d", tostring(d.nm), tostring(d.r), #(d.live or {}), TableLength and TableLength(mine) or 0,
		#orphans, #missing)
	if d.r ~= state.serial or not enc then return end
	enc.Completed = true
	enc.InProgress = false
	if enc.ClearTime == nil and type(_worldTime) == "number" then enc.ClearTime = _worldTime - (enc.StartTime or _worldTime) end
	Count("encounterEnd")
	-- 0.6.11: the boat lands (the landing comes back, the walls in the way go, the gate opens)
	if type(enc.WrappingData) == "table" and enc.HadesOnlineWrap ~= "ended" then
		local started = enc.HadesOnlineWrap == "started" and type(enc.WrappingData.EndingIds) == "table"
		enc.HadesOnlineWrap = "ended"
		thread(function()
			local ok, err
			if started and type(WrappingEncounterEndPresentation) == "function" then
				ok, err = pcall(WrappingEncounterEndPresentation, enc)
			else
				-- this PC came in after the boat set off: the landing never moved here; only the walls and the gate
				ok, err = pcall(function()
					Destroy({ Ids = GetIds({ Name = "WaterEndingObjectsDestroy" }) })
					if enc.WrappingData.StartingGroupName then Destroy({ Ids = GetIds({ Name = enc.WrappingData.StartingGroupName }) }) end
					SetAnimation({ DestinationId = 548134, Name = "MurderBoatGateReverse" })
				end)
			end
			log("guest: the boat lands (%s): %s", started and "WrappingEncounterEndPresentation" or "walls and gate only",
				ok and "done" or tostring(err))
		end)
	end
	if SyncRoom.StandUpIfDown then SyncRoom.StandUpIfDown("encounter end") end
	thread(function()
		local ok, err = pcall(EndEncounterEffects, CurrentRun, room, enc)
		log("guest: EndEncounterEffects for this PC's hero: %s", ok and "done" or tostring(err))
	end)
end

-- 0.6.12: the effects that a boon switches on (EffectProperty "Active" = true), and whether this PC's hero has one
function SyncEnemy.BoonEffects()
	if state.boonEffects then return state.boonEffects end
	local t = {}
	for _, td in pairs(TraitData or {}) do
		for _, pc in ipairs(type(td) == "table" and type(td.PropertyChanges) == "table" and td.PropertyChanges or {}) do
			if pc.EffectName and pc.EffectProperty == "Active" and pc.ChangeValue == true then t[pc.EffectName] = true end
		end
	end
	state.boonEffects = t
	return t
end
function SyncEnemy.OwnBoonEffect(name)
	local me = CoopPlayers.GetHero(1)
	for _, tr in pairs(me and me.Traits or {}) do
		for _, pc in ipairs(type(tr) == "table" and type(tr.PropertyChanges) == "table" and tr.PropertyChanges or {}) do
			if pc.EffectName == name and pc.EffectProperty == "Active" and pc.ChangeValue == true then return true end
		end
	end
	return false
end

-- 0.6.12: guest: the host's enemy's curse stacks (see the wrappers in Install): shown on its mirror here
local function OnEnemyStack(d, session)
	if session.role ~= "guest" or d.p ~= 1 or d.r ~= state.serial then return end
	local m = state.mirrors[d.n]
	local e = m and m.e
	if not e or e.IsDead or not e.ObjectId then return end
	local st = tonumber(d.st) or 0
	state.stackFromHost = true
	local ok, err = pcall(function()
		local args = { Stacks = st, triggeredById = e.ObjectId, TriggeredByTable = e }
		if d.k == "p" then
			if st > 0 then UpdatePoisonEffectStacks(args) else ClearPoisonEffectStacks(args) end
		elseif d.k == "c" then
			if st > 0 then
				-- (the first stack tints the enemy; the clear takes the tint off again)
				if not m.chillOn and st ~= 1 then ChillApplyPresentation(e, e.ObjectId, 1) end
				m.chillOn = true
				ChillApplyPresentation(e, e.ObjectId, st)
			elseif m.chillOn then
				m.chillOn = false
				ChillClearPresentation(e, e.ObjectId)
			end
		elseif d.k == "r" then
			if st > 0 then UpdateRuptureEffectStacks(args) else ClearRuptureEffectStacks(args) end
		end
	end)
	state.stackFromHost = nil
	Count("stackShown")
	if not ok then
		log("guest: EnemyStack %s %s on mirror %s failed: %s", tostring(d.k), tostring(st), tostring(d.n), tostring(err))
	elseif C("stackShown", true) <= 12 then
		log("guest: the host's count on mirror %d %s: %s = %d", d.n, tostring(e.Name),
			d.k == "p" and "hangover" or (d.k == "c" and "chill" or "rupture"), st)
	end
end

-- 0.6.14: guest: a boss script of the host's boss that changes the room (see the wrappers in Install)
local GUEST_BOSS_SCRIPTS = { Harpy3MapTransition = true }
local function OnBossScript(d, session)
	if session.role ~= "guest" or d.p ~= 1 or d.r ~= state.serial or not Following() then return end
	local m = state.mirrors[d.n]
	local fn = type(d.f) == "string" and GUEST_BOSS_SCRIPTS[d.f] and _G[d.f]
	if not m or not m.e or type(fn) ~= "function" then
		log("guest: BossScript %s for mirror %s: not run (%s)", tostring(d.f), tostring(d.n), m and "no such script" or "no mirror")
		return
	end
	m.e.BossSpawnsUses = m.e.BossSpawnsUses or 0
	thread(function()
		local ok, err = pcall(fn, m.e, CurrentRun)
		-- (whatever happened in it: never leave this PC without input or slowed down)
		if not ok then
			pcall(RemoveInputBlock, { Name = d.f })
			pcall(RemoveSimSpeedChange, d.f, { LerpTime = 0 })
			pcall(FullScreenFadeInAnimation)
			if CurrentRun and CurrentRun.CurrentRoom then CurrentRun.CurrentRoom.InStageTransition = false end
		end
		log("guest: %s of the host's %s (mirror %s) run here: %s", d.f, tostring(m.e.Name), tostring(d.n), ok and "done" or tostring(err))
	end)
end

-- Hades' phase change on a guest: what the game's HadesPhaseTransition does for the player and the room, without
-- the boss's own part (its dialogue comes as BossText, its health, casts and tombstones are the host's).
local HADES_EXPIRE = { "HadesCast", "HadesAmmoDrop", "HadesAmmoWeapon", "GraspingHands", "HadesTombstoneSpawn", "HadesCastBeam",
	"HadesCastBeamNoTracking" }
local function HadesPhaseEnd(m, phase, why, dark)
	local e = m.e
	if not m.hadesPhase then return end
	m.hadesPhase = nil
	if dark then DarknessOn(m) end
	local ok, err = pcall(function()
		local data = EnemyData and EnemyData[e.Name] or {}
		SetMusicSection(2)
		if phase == 2 then SetSoundCueValue({ Names = { "Duel" }, Id = MusicId, Value = 1 }) end
		local function Groups(key, on)
			local names = e[key] or data[key]
			if type(names) ~= "table" then return end
			if on then
				Activate({ Names = names })
				SetAlpha({ Ids = GetIds({ Names = names }), Fraction = 0.0 })
				SetAlpha({ Ids = GetIds({ Names = names }), Fraction = 1.0, Duration = 0.3 })
			else
				SetAlpha({ Ids = GetIds({ Names = names }), Fraction = 0.0, Duration = 0.3 })
			end
		end
		if phase == 1 then Groups("Phase2ActivateGroups", true); Groups("Phase2DeactivateGroups", false) end
		if phase == 2 then Groups("Phase3ActivateGroups", true); Groups("Phase3DeactivateGroups", false) end
		BossHealthBarPresentation(e)
		local vfx = e.Phase2VFX or data.Phase2VFX
		if phase == 1 and vfx ~= nil then CreateAnimation({ Name = vfx, DestinationId = e.ObjectId }) end
		if phase == 2 then
			SetAlpha({ Ids = GetIds({ Name = "Terrain_Lighting_01" }), Fraction = 0, Duration = 1.0 })
			Destroy({ Ids = GetIdsByType({ Name = "HadesBidentReturnPoint" }) })
		end
	end)
	pcall(SetPlayerVulnerable, "HadesPhaseTransition")
	e.CurrentPhase = phase + 1
	e.InTransition = false
	log("guest: Hades' phase %d -> %d here (%s): %s", phase, phase + 1, why, ok and "done" or tostring(err))
end

local function OnBossPhase(d, session)
	if session.role ~= "guest" or d.p ~= 1 or d.r ~= state.serial or not Following() then return end
	local m = state.mirrors[d.n]
	local e = m and m.e
	if not e or e.IsDead or not e.ObjectId then return end
	local phase = tonumber(d.ph) or 1
	if d.s == 2 then
		-- (in a thread: the health bar presentation in it waits)
		thread(HadesPhaseEnd, m, phase, "the host's change is over", d.dk == 1)
		return
	end
	if m.hadesPhase then return end
	m.hadesPhase = phase
	local ok, err = pcall(function()
		e.InTransition = true
		if e.IsInvisible then
			e.IsInvisible = false
			SetAlpha({ Id = e.ObjectId, Fraction = 1.0 })
		end
		local hero = CurrentRun.Hero
		if hero.SuperActive then
			StopSuper()
			if hero.CurrentSuperMeterDecrement then
				hero.SuperMeter = hero.SuperMeter - ((hero.SuperMeterDecrement or 0) - hero.CurrentSuperMeterDecrement)
			end
			hero.CurrentSuperMeterDecrement = hero.SuperMeterDecrement
			UpdateSuperMeterUI()
		end
		SetPlayerInvulnerable("HadesPhaseTransition")
		ClearStoredAmmoHero()
		ExpireProjectiles({ Names = HADES_EXPIRE, ExcludeNames = { "HadesCerberusAssist" } })
		Destroy({ Ids = GetIdsByType({ Name = "HadesBidentReturnPoint" }) })
		ClearShadeWeapons()
		thread(LastKillPresentation, e)
		local ammoIds = GetIdsByType({ Name = "AmmoPack" })
		SetObstacleProperty({ Property = "Magnetism", Value = 3000, DestinationIds = ammoIds })
		SetObstacleProperty({ Property = "MagnetismSpeedMax", Value = hero.LeaveRoomAmmoMangetismSpeed, DestinationIds = ammoIds })
		StopAnimation({ DestinationIds = ammoIds, Name = "AmmoReturnTimer" })
		SetMusicSection(1)
	end)
	log("guest: Hades' phase %d ends on the host: this PC's hero invulnerable, casts cleared: %s", phase, ok and "done" or tostring(err))
	-- the host's end never came (its boss thread ended): not invulnerable for good
	thread(function()
		wait(40)
		if state.mirrors[d.n] == m and m.hadesPhase == phase then HadesPhaseEnd(m, phase, "no end from the host after 40 s") end
	end)
end

-- 0.6.14: guest: an enemy of the host's went invisible / came back (Hades' vanishing, the thief's): the same on
-- its mirror. Before, a guest saw it standing there and hit it; the host refused those hits.
local function EnemyVisNow(d, session)
	if session.role ~= "guest" or d.p ~= 1 or d.r ~= state.serial then return end
	local m = state.mirrors[d.n]
	local e = m and m.e
	if not e or e.IsDead or not e.ObjectId then return end
	local hide = d.v and true or false
	e.IsInvisible = hide
	local ok, err = pcall(function()
		if hide then
			SetAlpha({ Id = e.ObjectId, Fraction = 0.0, Duration = 0.25 })
			SetColor({ Id = e.ObjectId, Color = { 0, 0, 0, 0 }, Duration = 0.25 })
			if not e.UseBossHealthBar and e.HasHealthBar then
				e.RemovingHealthBar = nil
				RemoveEnemyHealthBar(e)
				e.HasHealthBar = false
				e.RemovingHealthBar = nil
			end
		else
			SetAlpha({ Id = e.ObjectId, Fraction = 1.0, Duration = 0.25 })
			SetColor({ Id = e.ObjectId, Color = { 255, 255, 255, 255 }, Duration = 0.25 })
			if not e.UseBossHealthBar and (e.Health or 0) < (e.MaxHealth or 0) then
				CreateHealthBar(e)
				UpdateHealthBar(e, 0, { Force = true })
			end
		end
	end)
	Count("visShown")
	if C("visShown", true) <= 8 or not ok then
		log("guest: mirror %d %s %s (the host's): %s", d.n, tostring(e.Name), hide and "invisible" or "visible again", ok and "ok" or tostring(err))
	end
end
-- (in a thread: removing a health bar waits)
local function OnEnemyVis(d, session)
	thread(EnemyVisNow, d, session)
end


---------------------------------------------------------------- everybody's damage numbers (0.6.20)

-- A guest saw the numbers of its own hits only (its game's Damage on the mirror); what the host's hero, another
-- guest, a trap or a curse did to the same enemy showed as a falling health bar without a number. The host sends
-- every number its game shows on an enemy ("EnemyDmg", unreliable); a guest shows it on the mirror with the game's
-- own DisplayDamageText, except the numbers of its own hits (by = that player: shown here already).
local function OnEnemyDmg(d, session)
	if session.role ~= "guest" or d.p ~= 1 or d.r ~= state.serial or not Following() then return end
	if d.by == Online.LocalPlayerId() or type(d.a) ~= "number" then return end
	local m = state.mirrors[d.n]
	if not m or not m.e or m.e.IsDead then return end
	Count("dmgShown")
	thread(function()
		local ok, err = pcall(DisplayDamageText, m.e, { DamageAmount = d.a, IsCrit = d.c and true or nil, SourceProjectile = d.pj,
			EffectName = d.ef, AttackerId = d.w and 0 or nil, HitVulnerability = d.hv and true or nil,
			VulnerabilityMultiplier = d.hv and 2 or nil })
		if not ok and Count("dmgFailed") <= 3 then log("guest: a damage number on mirror %s failed: %s", tostring(d.n), tostring(err)) end
	end)
end

---------------------------------------------------------------- boss stage scripts on guests (0.6.19)

-- A boss's stage scripts run with its AI, on the host only. What they do to the fight besides the attacks did not
-- reach a guest: the boss looked hittable through its invulnerable stage change (the hits were sent and refused by
-- the host), Alecto had no rage meter and no rage, the Hydra kept its neck in its last stage, Theseus stayed in his
-- chariot's picture after it broke, Charon's cover pillars were the host's alone. The host says what it did:
--   * "EnemyInv" (reliable): an enemy of the host became invulnerable (v) or vulnerable again. The mirror follows:
--     the game's own flag, bubble and "blocked" hit effect, and a hit on it is not sent while it lasts.
--   * "BossFx" (reliable): f = meter / rage / calm (Alecto's rage, Theseus' and Asterius' rage presentation),
--     neck (the Hydra's last stage), dismount (Theseus' chariot), exit (Asterius leaves early, Charon gives up),
--     wrath (Theseus calls a god), spawns (Hades' summon tint), text (a stage's words over the boss),
--     cover (Charon's pillars: the ids that are up / down now).
--   * "EnemyAnim" k = "t": StopAnimation on an enemy (e.g. the bubble at the end of a stage change).
local STAGE_TEXTS = { PoweredUp = true }
-- (0.6.20) units with a frontal shield (the engine's InvulnerableCoverage in Enemies.sjson; Theseus2 once on foot)
local RAGE_FNS = { HarpyEnragedPresentation = true, TheseusEnragedPresentation = true, MinotaurEnragedPresentation = true }

local function RageMeter(m)
	if m.rageMeter then return end
	m.rageMeter = true
	pcall(CreateBossRageMeter, m.e)
end

local function RageFill(fraction)
	local id = ScreenAnchors and ScreenAnchors.BossRageFill
	if id then pcall(SetAnimationFrameTarget, { Name = "EnemyHealthBarFillBoss", Fraction = fraction, DestinationId = id }) end
end

local GUEST_FX = {}

GUEST_FX.meter = function(m, d)
	RageMeter(m)
	if m.e.Enraged then return end -- (the game's own drain animates it while the rage lasts)
	RageFill(1 - math.max(0, math.min(1, (tonumber(d.fr) or 0) / 100)))
end

GUEST_FX.rage = function(m, d)
	local fn = RAGE_FNS[d.fn] and _G[d.fn]
	if type(fn) ~= "function" then error("no such presentation " .. tostring(d.fn)) end
	local e = m.e
	if d.fn == "HarpyEnragedPresentation" then
		RageMeter(m)
		if type(e.EnragedDuration) ~= "number" then e.EnragedDuration = tonumber(d.du) or 10 end
	end
	e.Enraged, e.PermanentEnraged = true, d.pe and true or nil
	if d.pe then RageFill(0) end
	fn(e, CurrentRun)
end

GUEST_FX.calm = function(m, d)
	local e = m.e
	e.Enraged = false
	local id = ScreenAnchors and ScreenAnchors.BossRageFill
	if id then StopFlashing({ Id = id }) end
	AdjustColorGrading({ Name = "Off", Duration = 0.45 })
	if e.RageExpiredSound ~= nil then PlaySound({ Name = e.RageExpiredSound }) end
	if e.RageExpiredVoiceLines ~= nil then thread(PlayVoiceLines, e.RageExpiredVoiceLines, nil, e) end
	RageFill(1)
end

GUEST_FX.neck = function(m, d)
	local e = m.e
	HandleTetherParentDeath(e, e.DetachedNeckCount, e.DetachedNeckAnimation)
end

GUEST_FX.dismount = function(m, d)
	local e, id = m.e, m.unit
	SetUnitProperty({ Property = "MoveGraphic", Value = "Theseus_Walk", DestinationId = id })
	SetLifeProperty({ Property = "InvulnerableCoverage", Value = math.rad(140), DestinationId = id, DataValue = false })
	SetLifeProperty({ Property = "HitSound", Value = "/SFX/Enemy Sounds/Theseus/EmoteHurt", DestinationId = id })
	SetThingProperty({ Property = "Graphic", Value = "Theseus_Idle", DestinationId = id })
	e.Material, e.Dismounted = "Organic", true
	CreateAnimation({ DestinationId = id, Name = "GrenadeExplosion" })
	if GlobalVoiceLines and GlobalVoiceLines.TheseusChariotRuinedVoiceLines then
		thread(PlayVoiceLines, GlobalVoiceLines.TheseusChariotRuinedVoiceLines, true)
	end
end

GUEST_FX.exit = function(m, d)
	local e = m.e
	PlaySound({ Name = d.fn == "CharonFightEndPresentation" and "/Leftovers/SFX/AnnouncementPing3" or "/SFX/FightBell" })
	ExpireProjectiles({})
	if e.EarlyExitVoiceLines ~= nil then thread(PlayVoiceLines, e.EarlyExitVoiceLines, nil, e) end
end

GUEST_FX.wrath = function(m, d)
	local wd = type(d.w) == "string" and WeaponData and WeaponData[d.w] or nil
	DoTheseusSuperPresentation(m.e, wd and (wd.AIData or wd) or {})
end

GUEST_FX.spawns = function(m, d)
	HadesSpawnsPresentation()
end

GUEST_FX.text = function(m, d)
	if STAGE_TEXTS[d.tx] then thread(InCombatText, m.unit, d.tx, tonumber(d.du) or 3) end
end

-- Charon's cover pillars: the same ones up and down as on the host
local function ApplyCover(d)
	local n = 0
	if d.sh then pcall(ShakeScreen, { Speed = 300, Distance = 3, FalloffSpeed = 2000, Duration = 1.0 }) end
	for _, list in ipairs({ { d.on, true }, { d.off, false } }) do
		for _, id in ipairs(type(list[1]) == "table" and list[1] or {}) do
			local o = MapState and MapState.ActiveObstacles and MapState.ActiveObstacles[id]
			if o and (o.ToggledOn and true or false) ~= list[2] then
				local anim = list[2] and o.ToggleOnAnimation or o.ToggleOffAnimation
				if anim then pcall(SetAnimation, { DestinationId = id, Name = anim }) end
				pcall(SetThingProperty, { Property = "StopsProjectiles", Value = list[2], DestinationId = id })
				o.ToggledOn = list[2]
				n = n + 1
			end
		end
	end
	log("guest: the host's cover pillars: %d up, %d down, %d changed here", type(d.on) == "table" and #d.on or 0,
		type(d.off) == "table" and #d.off or 0, n)
end

local function OnBossFx(d, session)
	if session.role ~= "guest" or d.p ~= 1 or d.r ~= state.serial or not Following() then return end
	if d.f == "cover" then
		ApplyCover(d)
		return
	end
	local m = state.mirrors[d.n]
	local fx = type(d.f) == "string" and GUEST_FX[d.f]
	if not m or not m.e or m.e.IsDead or not fx then
		if d.f ~= "meter" then
			log("guest: boss effect %s for mirror %s: not run (%s)", tostring(d.f), tostring(d.n), fx and "no mirror" or "unknown")
		end
		return
	end
	thread(function()
		local ok, err = pcall(fx, m, d)
		if not ok and d.f == "wrath" then
			-- (whatever happened in it: never leave this PC slowed down or zoomed in)
			pcall(RemoveSimSpeedChange, "WeaponHit", { LerpTime = 0 })
			pcall(AdjustFullscreenBloom, { Name = "Off", Duration = 0.1 })
			pcall(AdjustZoom, { Fraction = CurrentRun and CurrentRun.CurrentRoom and CurrentRun.CurrentRoom.ZoomFraction or 0.75, LerpTime = 0.25 })
		end
		Count("fxPlayed")
		if not ok then Count("fxFailed") end
		if not ok or d.f ~= "meter" or C("fxMeter", true) <= 2 then
			if d.f == "meter" then Count("fxMeter") end
			log("guest: boss effect %s%s of the host's %s (mirror %s) here: %s", d.f, d.fn and (" " .. tostring(d.fn)) or "",
				tostring(m.e.Name), tostring(d.n), ok and "done" or tostring(err))
		end
	end)
end

local function OnEnemyInv(d, session)
	if session.role ~= "guest" or d.p ~= 1 or d.r ~= state.serial or not Following() then return end
	local m = state.mirrors[d.n]
	if not m or not m.e or m.e.IsDead then return end
	local e = m.e
	if d.v then
		pcall(SetUnitInvulnerable, e, "HadesOnlineHost")
	else
		-- (the host's enemy takes hits again: whatever this PC's own scripts flagged on the mirror goes too)
		e.InvulnerableFlags = {}
		pcall(SetVulnerable, { Id = m.unit })
	end
	Count("invApplied")
	if C("invApplied", true) <= 12 then
		log("guest: the host's %s (mirror %s) is %s: %s", tostring(e.Name), tostring(d.n), d.v and "invulnerable" or "vulnerable again",
			d.v and "hits on it are blocked here and not sent" or "hits count again")
	end
end

---------------------------------------------------------------- room changes (from SyncRoom)

-- Host: every LoadMap (before the capture): a new map serial.
function SyncEnemy.OnHostLoadMap(map)
	if Session().role ~= "host" then return end
	RoomSummary("left for " .. tostring(map))
	state.roomMap = map
	state.serial = state.serial + 1
	state.enemies = {}
	state.spawned = {}
	state.flips = {}
	state.stackSent, state.effectWeapon, state.effectEquipped, state.visSent = {}, {}, {}, {}
	state.invSent, state.rageSent = {}, {}
	state.ids:Clear()
end

function SyncEnemy.HostSerial() return state.serial end

-- Guest: a follow starts (the units of the old map go with the LoadMap).
function SyncEnemy.OnGuestFollow(meta)
	RoomSummary("follow to " .. tostring(meta and meta.map))
	state.roomMap = meta and meta.map
	for _, m in pairs(state.mirrors) do DestroyWaypoint(m) end
	state.mirrors = {}
	state.deadMirrors = {}
	DarknessOff("the map changes")
	state.effectSent, state.lastOwnHit, state.lastOwnHitWeapon = {}, {}, {}
	state.ids:Clear()
	state.queue = {}
	state.dying = {}
	state.missingSince = {}
	state.lastSnapNets, state.lastSnapAt = {}, 0
	state.ready = false
	state.clock:Reset()
	state.serial = tonumber(meta and meta.es) or state.serial
	for r in pairs(state.future) do
		if r < state.serial then state.future[r] = nil end
	end
end

-- Guest: the followed map has loaded.
function SyncEnemy.OnGuestMapLoaded(map)
	state.ready = true
	if not InRunRoom(map) then
		state.future = {}
		return
	end
	local f = state.future[state.serial] or {}
	state.future = {}
	for _, ev in ipairs(f) do
		if ev.kind == "spawn" and ev.d.sy then PlaySpawn(ev.d) else Enqueue(ev.kind, ev.d) end
	end
	state.lastSyncReq = Now()
	Send("EnemySyncReq", {}, true)
	log("guest: map %s loaded (serial %d): %d buffered enemy message(s); EnemySyncReq sent", tostring(map), state.serial, #f)
end

-- Host: a guest that loaded the host's save is on the host's map already (no
-- follow): it gets the room id ("EnemyRoom"), then asks for the enemies itself.
function SyncEnemy.OnSameMapRequest(peer, playerId)
	if Send("EnemyRoom", { map = SyncRoom.state.map, t = Now() }, true, peer) then
		log("host: EnemyRoom (serial %d, map %s) sent to player %s", state.serial, tostring(SyncRoom.state.map),
			tostring(playerId))
	end
end

local function OnEnemyRoom(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not Following() then return end
	if d.map ~= SyncRoom.state.map then
		log("guest: EnemyRoom for %s, this PC is on %s: ignored", tostring(d.map), tostring(SyncRoom.state.map))
		return
	end
	SyncEnemy.OnGuestFollow({ es = d.r, map = d.map })
	SyncEnemy.OnGuestMapLoaded(d.map)
end

---------------------------------------------------------------- wrappers

local function Wrap(name, fn)
	local base = _G[name]
	if type(base) ~= "function" then
		log("cannot wrap %s: not defined", name)
		return false
	end
	_G[name] = function(...) return fn(base, ...) end
	return true
end

local function IsMirror(t) return type(t) == "table" and t.HadesOnlineMirror ~= nil end

-- A weapon of the hero's own (its equipped weapons and their linked weapons, the cast).
-- 0.6.16: the weapons a hero's traits bring: a boon's own weapon (chain lightning, a retaliation, a rift, an
-- area weaken, a Call), a hammer upgrade's (a sword wave), a companion's (the keepsake's assist weapon). Every
-- weapon name anywhere in the hero's trait tables. Until 0.6.15 only the equipped weapons and their linked ones
-- counted as "this hero's": a guest's hits with all of the above were not sent, so that damage never reached the
-- host's enemies. Not in a trait: rubble, traps (run on the host too).
local traitWeapons = { key = nil, set = {} }
local function TraitWeapons(hero)
	local traits = type(hero.Traits) == "table" and hero.Traits or {}
	local n, last = 0, ""
	for _, tr in pairs(traits) do
		n = n + 1
		if type(tr) == "table" then last = last .. tostring(tr.Name):sub(1, 3) end
	end
	local key = n .. last
	if traitWeapons.key == key then return traitWeapons.set end
	local set = {}
	local function Scan(v, depth)
		if type(v) == "string" then
			if WeaponData and WeaponData[v] ~= nil then set[v] = true end
		elseif type(v) == "table" and depth < 6 then
			for k, x in pairs(v) do
				if type(k) == "string" and WeaponData and WeaponData[k] ~= nil and (x == true or type(x) == "table") then set[k] = true end
				Scan(x, depth + 1)
			end
		end
	end
	Scan(traits, 0)
	traitWeapons.key, traitWeapons.set = key, set
	return set
end

local function HeroWeapon(hero, name)
	if type(name) ~= "string" or type(hero) ~= "table" or type(hero.Weapons) ~= "table" then return false end
	if hero.Weapons[name] then return true end
	local sets = WeaponSets and WeaponSets.HeroWeaponSets or {}
	for w in pairs(hero.Weapons) do
		for _, linked in ipairs(sets[w] or {}) do
			if linked == name then return true end
		end
	end
	return TraitWeapons(hero)[name] == true
end

local function ScalarArgs(args, skip)
	local o
	for k, v in pairs(args) do
		local tv = type(v)
		if type(k) == "string" and not skip[k] and (tv == "number" or tv == "string" or tv == "boolean") then
			o = o or {}
			o[k] = v
		end
	end
	return o
end

local FIRE_SKIP = { Weapon = true, Id = true, DestinationId = true }
local ANIM_SKIP = { Name = true, DestinationId = true, Id = true }

---------------------------------------------------------------- boss dialogue (0.6.0)
-- The host's boss speaks (intro, defeat): the host sends which set of text lines it plays
-- ("BossText", the set's name and the boss's net id) and when it is closed ("BossTextEnd").
-- The guest plays the same set from its mirror's copy of the boss data, so both PCs see the
-- same dialogue; each player advances it on their own PC. The host never waits for a guest:
-- when the host's dialogue closes, the guest's is advanced to its end (the fight starts on
-- the host then).

local function FindTextLines(t, name)
	for _, src in ipairs({ t, EnemyData and t.Name and EnemyData[t.Name] or {} }) do
		for k, v in pairs(src) do
			if type(k) == "string" and k:find("TextLineSets$") and type(v) == "table" and type(v[name]) == "table" then
				return v[name]
			end
		end
	end
	return nil
end

local function OnBossText(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not Following() then return end
	thread(function()
		local waited = 0
		local function Boss()
			local m = state.mirrors[d.n]
			return (m and m.e) or (state.deadMirrors and state.deadMirrors[d.n])
		end
		while not Boss() and waited < 5 do
			wait(0.2)
			waited = waited + 0.2
		end
		local e = Boss()
		if not e then
			log("guest: BossText %s: no mirror %s here: not shown", tostring(d.nm), tostring(d.n))
			return
		end
		local tl = FindTextLines(e, d.nm)
		if not tl then
			log("guest: BossText %s: no such text lines in %s's data: not shown", tostring(d.nm), tostring(e.Name))
			return
		end
		if PlayingTextLines then
			log("guest: BossText %s: a dialogue is already open on this PC: not shown", tostring(d.nm))
			return
		end
		local t = { nm = d.nm, lines = tl, at = Now() }
		state.text = t
		log("guest: BossText %s (%s): the host's dialogue, shown here too", tostring(d.nm), tostring(e.Name))
		local ok, err = pcall(PlayTextLines, e, tl)
		if not ok then log("guest: BossText %s failed: %s", tostring(d.nm), tostring(err)) end
		if state.text == t then state.text = nil end
		log("guest: BossText %s closed after %.1f s%s", tostring(d.nm), (Now() - t.at) / 1000,
			t.ended and " (advanced to its end: the host's had closed)" or "")
	end)
end

local function OnBossTextEnd(d, session)
	if session.role ~= "guest" or d.p ~= 1 then return end
	local t = state.text
	if not t or t.nm ~= d.nm or t.ended then return end
	t.ended = true
	thread(function()
		local n = 0
		while state.text == t and n < 120 do
			notifyExistingWaiters("NarrativeLineNextInput")
			wait(0.25)
			n = n + 1
		end
	end)
end

local function Install()
	if state.installed then return end
	state.installed = true
	-- host: which units SpawnUnit made (the others are the map's pre-placed units)
	Wrap("SpawnUnit", function(base, args, ...)
		local id = base(args, ...)
		if id and IsHost() and type(args) == "table" then
			state.spawned[id] = { act = args.DoActivatePresentation and true or false,
				byEnemy = state.settingUp == nil and ActiveEnemies ~= nil and ActiveEnemies[args.DestinationId] ~= nil }
		end
		return id
	end)
	Wrap("FlipHorizontal", function(base, args, ...)
		if IsHost() and state.settingUp and type(args) == "table" and args.Id == state.settingUp.ObjectId then
			state.flips[args.Id] = true
		end
		return base(args, ...)
	end)
	-- host: fires and animations of enemies
	Wrap("FireWeaponFromUnit", function(base, args, ...)
		if type(args) == "table" and args.Id and IsHost() then
			local n = state.ids:Net(args.Id)
			local e = n and state.enemies[n]
			if e and not e.IsDead and GuestCount() > 0 then
				local x, y = Loc(args.Id)
				local d = { n = n, w = args.Weapon, x = x, y = y, a = Ang(args.Id), t = Now(), o = ScalarArgs(args, FIRE_SKIP) }
				local dest = args.DestinationId
				if dest == nil then
					-- nothing
				elseif dest == args.Id then
					d.ts = 1
				else
					local hero = CoopPlayers.GetHeroByUnit(dest)
					local coop = hero and CoopPlayers.GetPlayerByHero(hero)
					if coop then
						d.tp = Online.NetIdOfCoop(coop)
					elseif state.ids:Net(dest) then
						d.tn = state.ids:Net(dest)
					else
						d.tid = dest
						d.tx, d.ty = Loc(dest)
					end
				end
				if Send("EnemyFire", d, true) then
					Count("fireSent")
					if C("fireSent", true) <= 25 then
						log("host: EnemyFire %d %s %s -> %s", n, tostring(e.Name), tostring(args.Weapon),
							d.tp and ("player " .. d.tp) or d.tn and ("enemy " .. d.tn) or d.ts and "self"
							or d.tid and ("object " .. tostring(d.tid)) or "none")
					end
				end
			end
		end
		return base(args, ...)
	end)
	for _, name in ipairs({ "SetAnimation", "CreateAnimation" }) do
		local kind = name == "SetAnimation" and "s" or "c"
		Wrap(name, function(base, args, ...)
			if type(args) == "table" and args.DestinationId and IsHost() and args.Name then
				local n = state.ids:Net(args.DestinationId)
				local e = n and state.enemies[n]
				if e and GuestCount() > 0 then
					if Send("EnemyAnim", { n = n, k = kind, nm = args.Name, t = Now(), o = ScalarArgs(args, ANIM_SKIP) }, true) then
						Count("animSent")
					end
				end
			end
			return base(args, ...)
		end)
	end
	-- 0.6.18: the enemies' attack warnings, see WARN_PLAY
	local WARN_SKIP = { Id = true, Name = true }
	local function Warn(kind, args, name)
		if type(args) ~= "table" or not args.Id or not IsHost() or GuestCount() == 0 then return end
		local n = state.ids:Net(args.Id)
		local e = n and state.enemies[n]
		if not e or e.IsDead then return end
		local c = type(args.Color) == "table" and { args.Color[1], args.Color[2], args.Color[3], args.Color[4] } or nil
		if Send("EnemyAnim", { n = n, k = kind, nm = name, t = Now(), o = ScalarArgs(args, WARN_SKIP), c = c }, true) then
			Count("warnSent")
			if C("warnSent", true) <= 6 then
				log("host: %s on %d %s sent to the guests (%s)", WARN_PLAY[kind], n, tostring(e.Name), tostring(name or args.Duration))
			end
		end
	end
	-- the sounds the AI scripts play on an enemy around an attack (every value of these keys in the enemy and weapon data)
	local WARN_SOUND_KEYS = { PreAttackSound = true, PreAttackFlashSound = true, PreAttackEndShakeSound = true, PostAttackSound = true,
		TeleportSound = true, LeapChargeSound = true, LeapSound = true, LeapLandingSound = true, AttackSound = true, FireSound = true,
		ReloadedSound = true, IsAggroedSound = true, AttackTimerEndSound = true }
	local warnSounds
	local function WarnSounds()
		if warnSounds then return warnSounds end
		warnSounds = { ["/Leftovers/SFX/HarpDash"] = true, ["/Leftovers/SFX/ImpRef01_GoDown"] = true }
		local seen, count = {}, 0
		local function Scan(t, depth)
			if type(t) ~= "table" or seen[t] or depth > 6 then return end
			seen[t] = true
			for k, v in pairs(t) do
				if type(v) == "string" then
					if WARN_SOUND_KEYS[k] and not warnSounds[v] then
						warnSounds[v] = true
						count = count + 1
					end
				elseif type(v) == "table" then
					Scan(v, depth + 1)
				end
			end
		end
		Scan(EnemyData, 0)
		Scan(WeaponData, 0)
		log("host: %d attack sounds of the enemy and weapon data are sent to the guests when an enemy plays them", count)
		return warnSounds
	end
	Wrap("Flash", function(base, args, ...)
		-- (a rising flash is a warning or a fuse; a hit's flash fades from full and is each PC's own)
		if type(args) == "table" and (tonumber(args.MaxFraction) or 0) > (tonumber(args.MinFraction) or 0) then Warn("f", args) end
		return base(args, ...)
	end)
	Wrap("Shake", function(base, args, ...)
		-- (a hit's shake is short and has a direction)
		if type(args) == "table" and args.Angle == nil and (tonumber(args.Duration) or 0) > 0.2 then Warn("h", args) end
		return base(args, ...)
	end)
	Wrap("SetColor", function(base, args, ...)
		Warn("o", args)
		return base(args, ...)
	end)
	Wrap("StopFlashing", function(base, args, ...)
		Warn("x", args)
		return base(args, ...)
	end)
	Wrap("PlaySound", function(base, args, ...)
		if type(args) == "table" and args.Id and type(args.Name) == "string" and IsHost() and state.ids:Net(args.Id)
			and WarnSounds()[args.Name] then
			Warn("p", args, args.Name)
		end
		return base(args, ...)
	end)
	-- host: the game's kill of an enemy
	Wrap("KillEnemy", function(base, victim, triggerArgs, ...)
		if type(victim) == "table" and victim.HadesOnlineNet and Session().role == "host" then
			local ok, err = pcall(HostDeath, victim.HadesOnlineNet, victim, false, triggerArgs)
			if not ok then log("host: EnemyDeath failed: %s", tostring(err)) end
		end
		return base(victim, triggerArgs, ...)
	end)
	-- 0.6.6 diagnostics: a guest's own hits on a boss (every hit the engine reports plays its impact sound)
	Wrap("DoImpactSound", function(base, triggerArgs, ...)
		if Session().role == "guest" and type(triggerArgs) == "table" and triggerArgs.AttackerTable == CoopPlayers.GetHero(1) then
			local v = triggerArgs.TriggeredByTable
			if type(v) == "table" and v.IsBoss then
				Count("bossImpact")
				if C("bossImpact", true) <= 8 then
					log("guest diag: own hit on boss %s (mirror %s, unit %s): amount %s, invulnerable %s, weapon %s", tostring(v.Name),
						tostring(v.HadesOnlineMirror), tostring(v.ObjectId), tostring(triggerArgs.DamageAmount),
						tostring(triggerArgs.IsInvulnerable), tostring(triggerArgs.SourceWeapon))
				end
			end
		end
		return base(triggerArgs, ...)
	end)
	-- every PC: puppets' hits count nowhere; guest: own hits on mirrors become EnemyHit
	Wrap("Damage", function(base, victim, triggerArgs, ...)
		if type(triggerArgs) ~= "table" or type(victim) ~= "table" then return base(victim, triggerArgs, ...) end
		if triggerArgs.HadesOnlineHit then return base(victim, triggerArgs, ...) end
		local attacker = triggerArgs.AttackerTable
		local online = CoopPlayers.OnlinePuppets and not Session().offlineTest
		-- 0.6.17: a downed player deals no damage. "Down" is not the game's death (the run goes on), so what this
		-- hero left on the enemies kept ticking: seen in the Hades fight, the host down for 40 s and its chill aura
		-- (DemeterWorldChill, 32 every 0.5 s) still taking the boss's health. Host: the hit is not applied; guest:
		-- not sent.
		if attacker ~= nil and attacker == CoopPlayers.GetHero(1) and not CoopPlayers.IsPlayerHero(victim)
			and SyncRoom and SyncRoom.IsDown() and (victim.HadesOnlineNet or IsMirror(victim))
			-- (scenery the game credits to the hero, falling rubble or a trap, is not the player's damage: as before)
			and (triggerArgs.EffectName ~= nil or HeroWeapon(attacker, triggerArgs.SourceWeapon)) then
			Count("downedHit")
			if C("downedHit", true) <= 5 then
				log("%s: this PC's hero is down: its hit on %s (%s, %s dmg) deals 0", Session().role == "host" and "host" or "guest",
					tostring(victim.Name), tostring(triggerArgs.SourceWeapon or triggerArgs.EffectName), tostring(triggerArgs.DamageAmount))
			end
			return
		end
		if online and attacker ~= nil and CoopPlayers.IsOtherPlayerHero(attacker) and not CoopPlayers.IsPlayerHero(victim) then
			Count("puppetHit")
			state.ledger:Count(Online.NetIdOfCoop(CoopPlayers.GetPlayerByHero(attacker) or 2), "puppet",
				triggerArgs.DamageAmount)
			if C("puppetHit", true) <= 10 then
				log("%s: a puppet's hit on %s (%s, %s dmg) deals 0", Session().role == "host" and "host" or "guest",
					tostring(victim.Name), tostring(triggerArgs.SourceWeapon), tostring(triggerArgs.DamageAmount))
			end
			return
		end
		if victim.HadesOnlineNet and attacker ~= nil and attacker == CoopPlayers.GetHero(1) then
			-- host: its own hero's hits, logged to compare with the guests' EnemyHit amounts
			local results = { base(victim, triggerArgs, ...) }
			Count("hostHeroHit")
			if C("hostHeroHit", true) <= 25 then
				log("host: own hero hit: %s dmg %s%s on %d %s (health+armour now %s)", tostring(triggerArgs.SourceWeapon),
					tostring(triggerArgs.DamageAmount), triggerArgs.IsCrit and " crit" or "", victim.HadesOnlineNet,
					tostring(victim.Name), tostring((victim.Health or 0) + (victim.HealthBuffer or 0)))
			end
			return table.unpack(results)
		end
		if IsMirror(victim) then
			local me = CoopPlayers.GetHero(1)
			if attacker == nil or attacker ~= me or victim.IsDead or not HeroWeapon(me, triggerArgs.SourceWeapon) then
				-- not this PC's hero's own weapon: e.g. falling rubble or a trap that the
				-- game credits to the hero runs on the host too (counted there once)
				Count("mirrorHitIgnored")
				-- (0.6.16 diagnosis: a curse's own damage, hangover or doom, that is not sent: who the game says dealt it)
				if triggerArgs.EffectName and (tonumber(triggerArgs.DamageAmount) or 0) > 0 then
					Count("mirrorEffectDamageIgnored")
					if C("mirrorEffectDamageIgnored", true) <= 4 then
						log("guest: effect damage %s (%s) on mirror %s not sent: attacker %s, weapon %s", tostring(triggerArgs.EffectName),
							tostring(triggerArgs.DamageAmount), tostring(victim.HadesOnlineMirror),
							attacker == nil and "none" or (attacker == me and "this PC's hero" or tostring(attacker.Name)), tostring(triggerArgs.SourceWeapon))
					end
				end
				if attacker == me and C("mirrorHitIgnored", true) <= 5 then
					log("guest: a hit on mirror %s by %s (attacker this PC's hero) is not this hero's weapon: not sent",
						tostring(victim.HadesOnlineMirror), tostring(triggerArgs.SourceWeapon or triggerArgs.EffectName))
				end
				return
			end
			-- 0.6.16: a summoned companion (Dusa) is not hurt by the players: the engine marks such a hit invulnerable,
			-- and the rule below ("the host decides") would send it and the host's Damage would take her health
			-- (seen: a guest's sword killed the party's Dusa in 2 s).
			if ALLY_MIRRORS[tostring(victim.Name)] then
				Count("allyHitNotSent")
				if C("allyHitNotSent", true) <= 3 then
					log("guest: a hit on the companion %s (mirror %s) is not sent: the players do not hurt it", tostring(victim.Name),
						tostring(victim.HadesOnlineMirror))
				end
				return
			end
			state.hitCapture = { victim = victim, amount = nil }
			-- 0.6.6: invulnerability flags on a mirror are this PC's scripts' (the boss's intro, a stage
			-- transition run here too): whether the hit counts is the host's enemy's business (its Damage
			-- refuses it while that one is invulnerable). Seen in the Hades fight: no guest hit counted after
			-- the fight started (the game's Damage returned at the flags, nothing was sent).
			local flags, pflags = victim.InvulnerableFlags, victim.PersistentInvulnerableFlags
			local engineInv = triggerArgs.IsInvulnerable
			-- (never for a unit without health, e.g. Thanatos in the field: the game's Damage fails on it)
			-- 0.6.19: unless the HOST says its enemy is invulnerable now ("EnemyInv"): then the game's Damage blocks
			-- the hit here as it does on the host (its "blocked" effect), and nothing is sent
			local hostInv = type(flags) == "table" and flags.HadesOnlineHost
			if hostInv then
				Count("mirrorHostInv")
				if C("mirrorHostInv", true) <= 3 then
					log("guest: a hit on mirror %s %s is blocked: the host's is invulnerable now (not sent)",
						tostring(victim.HadesOnlineMirror), tostring(victim.Name))
				end
			end
			-- (0.6.20, checked with a shield bearer: a hit into a frontal shield comes from the engine without damage,
			-- the game's hit code never calls Damage for it: such a hit was never sent to the host)
			local lifted = not hostInv and type(victim.MaxHealth) == "number" and type(victim.Health) == "number"
				and ((type(flags) == "table" and next(flags) ~= nil) or (type(pflags) == "table" and next(pflags) ~= nil)
				or engineInv and true or false)
			if lifted then
				Count("mirrorFlagsLifted")
				triggerArgs.IsInvulnerable = nil
				if C("mirrorFlagsLifted", true) <= 5 then
					local names = {}
					if engineInv then names[#names + 1] = "the engine's (hit IsInvulnerable)" end
					for k in pairs(flags or {}) do names[#names + 1] = tostring(k) end
					for k in pairs(pflags or {}) do names[#names + 1] = "persistent " .. tostring(k) end
					log("guest: mirror %s %s has invulnerability flags here [%s]: the hit goes to the host anyway",
						tostring(victim.HadesOnlineMirror), tostring(victim.Name), table.concat(names, ","))
				end
				victim.InvulnerableFlags, victim.PersistentInvulnerableFlags = {}, nil
			end
			-- 0.6.12: a boss's stage threshold (AIEndHealthThreshold: the game's Damage cuts a hit so the health stays
			-- above it until the boss's AI moves to the next stage). The mirror has no AI: it kept the FIRST stage's
			-- threshold for the whole fight, so once the host's boss was past it every hit of a guest was cut to 0 or
			-- less and never sent (seen: no damage of the other players after a boss's first stage change, in every
			-- boss fight). The host's boss applies its own current threshold to the hit.
			local threshold = victim.AIEndHealthThreshold
			victim.AIEndHealthThreshold = nil
			if threshold ~= nil then Count("mirrorThresholdLifted") end
			local results = { pcall(base, victim, triggerArgs, ...) }
			victim.AIEndHealthThreshold = threshold
			if lifted then
				victim.InvulnerableFlags, victim.PersistentInvulnerableFlags = flags, pflags
				triggerArgs.IsInvulnerable = engineInv
			end
			local cap = state.hitCapture
			state.hitCapture = nil
			if not results[1] then
				log("guest: Damage on mirror %s failed: %s", tostring(victim.HadesOnlineMirror), tostring(results[2]))
				return
			end
			-- 0.6.4: this PC's own hit reached the mirror (with or without damage): its effects are this PC's
			state.lastOwnHit = state.lastOwnHit or {}
			state.lastOwnHit[victim.HadesOnlineMirror] = Now()
			state.lastOwnHitWeapon = state.lastOwnHitWeapon or {}
			state.lastOwnHitWeapon[victim.HadesOnlineMirror] = triggerArgs.SourceWeapon
			if cap.amount and cap.amount > 0 then
				local d = { n = victim.HadesOnlineMirror, d = cap.amount, w = triggerArgs.SourceWeapon, pj = triggerArgs.SourceProjectile,
					c = triggerArgs.IsCrit and 1 or nil }
				if Send("EnemyHit", d, true) then
					Count("hitSent")
					Count("hitSentDmg", cap.amount)
					state.ledger:Count(Online.LocalPlayerId(), "sent", cap.amount)
					if C("hitSent", true) <= 25 or C("hitSent") % 50 == 0 then
						log("guest: EnemyHit sent: %s dmg %s%s on mirror %d %s (host health %s)", tostring(d.w),
							tostring(d.d), d.c and " crit" or "", d.n, tostring(victim.Name), tostring(victim.Health))
					end
				end
			end
			return table.unpack(results, 2)
		end
		return base(victim, triggerArgs, ...)
	end)
	Wrap("ProcessHealthBuffer", function(base, enemy, args, ...)
		local cap = state.hitCapture
		if cap and cap.victim == enemy then
			cap.amount = args and args.DamageAmount
			return true -- the mirror's health and armour are the host's: untouched here
		end
		if IsMirror(enemy) then return true end
		local ap = state.applyHit
		if ap and ap.victim == enemy then
			ap.reached = true
			ap.amount = args and args.DamageAmount
		end
		return base(enemy, args, ...)
	end)
	-- host: an applied EnemyHit is the guest's final amount (multipliers were applied there)
	Wrap("CalculateDamageMultipliers", function(base, attacker, victim, ...)
		local ap = state.applyHit
		if ap and ap.victim == victim then return 1 end
		return base(attacker, victim, ...)
	end)
	Wrap("CalculateDamageAdditions", function(base, attacker, victim, ...)
		local ap = state.applyHit
		if ap and ap.victim == victim then return 0 end
		return base(attacker, victim, ...)
	end)
	Wrap("CalculateLifestealModifiers", function(base, attacker, victim, ...)
		local ap = state.applyHit
		if ap and ap.victim == victim then return end
		return base(attacker, victim, ...)
	end)
	-- guest: a mirror dies only by the host's EnemyDeath
	Wrap("Kill", function(base, victim, triggerArgs, ...)
		if IsMirror(victim) and not state.dying[victim.ObjectId] then
			Count("mirrorKillRefused")
			if C("mirrorKillRefused", true) <= 5 then
				log("guest: Kill(%s mirror %s) refused: the host decides enemy deaths", tostring(victim.Name),
					tostring(victim.HadesOnlineMirror))
			end
			return
		end
		return base(victim, triggerArgs, ...)
	end)
	-- host: the room's encounter start / end
	-- 0.6.12: the curses' stack counts (hangover, chill) and the rupture mark: every PC shows the HOST's enemy's
	-- count. Before, each PC counted only what it saw itself (its own hits; the others' through their puppets,
	-- or not at all), so the numbers differed between the players. The host sends each change ("EnemyStack");
	-- a guest's own count on a mirror is not shown. The stacks themselves reach the host as before (EnemyEffect).
	local function StackHost(e, k, st)
		local n = type(e) == "table" and e.HadesOnlineNet
		if not n or not IsHost() or GuestCount() == 0 or not InRunRoom() then return end
		state.stackSent = state.stackSent or {}
		local key = tostring(n) .. k
		if state.stackSent[key] == st then return end
		state.stackSent[key] = st
		Send("EnemyStack", { n = n, k = k, st = st }, true)
		Count("stackSent")
	end
	local function StackGate(e)
		if Following() and type(e) == "table" and e.HadesOnlineMirror ~= nil and not state.stackFromHost then
			Count("stackLocalHidden")
			return true
		end
		return false
	end
	Wrap("UpdatePoisonEffectStacks", function(base, args, ...)
		local e = type(args) == "table" and args.TriggeredByTable
		if StackGate(e) then return end
		StackHost(e, "p", tonumber(type(args) == "table" and args.Stacks) or 1)
		return base(args, ...)
	end)
	Wrap("ClearPoisonEffectStacks", function(base, args, ...)
		local e = type(args) == "table" and (args.TriggeredByTable or (ActiveEnemies and ActiveEnemies[args.triggeredById]))
		if StackGate(e) then return end
		StackHost(e, "p", 0)
		return base(args, ...)
	end)
	Wrap("ChillApplyPresentation", function(base, victim, victimId, stacks, ...)
		if StackGate(victim) then return end
		StackHost(victim, "c", tonumber(stacks) or 1)
		return base(victim, victimId, stacks, ...)
	end)
	Wrap("ChillClearPresentation", function(base, victim, victimId, ...)
		if StackGate(victim) then return end
		StackHost(victim, "c", 0)
		return base(victim, victimId, ...)
	end)
	Wrap("UpdateRuptureEffectStacks", function(base, args, ...)
		local e = type(args) == "table" and args.TriggeredByTable
		if StackGate(e) then return end
		StackHost(e, "r", 1)
		return base(args, ...)
	end)
	Wrap("ClearRuptureEffectStacks", function(base, args, ...)
		local e = type(args) == "table" and (args.TriggeredByTable or (ActiveEnemies and ActiveEnemies[args.triggeredById]))
		if StackGate(e) then return end
		StackHost(e, "r", 0)
		return base(args, ...)
	end)
	-- 0.6.14: boss scripts that change the room for the players. They run in the host's boss AI only (a mirror
	-- has none), so a guest kept the old room: Tisiphone's arena did not shrink for it (no fade, no teleport to the
	-- middle, no new walls), and Hades' phase changes did nothing (no arena change, no lights out, its hero
	-- vulnerable through the change). The host tells the guests; each runs the same on its own PC.
	Wrap("Harpy3MapTransition", function(base, enemy, currentRun, ...)
		local n = type(enemy) == "table" and enemy.HadesOnlineNet
		if n and IsHost() and GuestCount() > 0 then
			Send("BossScript", { n = n, f = "Harpy3MapTransition" }, true)
			log("host: %s %s: Harpy3MapTransition (the arena shrinks): sent to the guests", tostring(enemy.Name), tostring(n))
		end
		return base(enemy, currentRun, ...)
	end)
	-- 0.6.20: every damage number the host's game shows on an enemy goes to the guests (see OnEnemyDmg)
	Wrap("DisplayDamageText", function(base, victim, triggerArgs, ...)
		local n = type(victim) == "table" and victim.HadesOnlineNet
		if n and type(triggerArgs) == "table" and IsHost() and GuestCount() > 0 and type(triggerArgs.DamageAmount) == "number"
			and not victim.SkipDamageText then
			local by = triggerArgs.HadesOnlineHit
			local src, me = triggerArgs.AttackerId, CoopPlayers.GetHero(1)
			-- (the game's "it was the environment" look: not a player's hit, not an enemy's)
			local wall = not by and src ~= nil and src ~= -1 and not (me and src == me.ObjectId)
				and not (triggerArgs.AttackerName and EnemyData and EnemyData[triggerArgs.AttackerName])
			local pj = triggerArgs.SourceProjectile
			if Send("EnemyDmg", { n = n, a = math.floor(triggerArgs.DamageAmount + 0.5), c = triggerArgs.IsCrit and 1 or nil, by = by,
				pj = type(pj) == "string" and pj or nil, ef = type(triggerArgs.EffectName) == "string" and triggerArgs.EffectName or nil,
				w = wall and 1 or nil, hv = (triggerArgs.HitVulnerability and (triggerArgs.VulnerabilityMultiplier or 0) > 1) and 1 or nil },
				false) then
				Count("dmgSent")
			end
		end
		return base(victim, triggerArgs, ...)
	end)
	-- 0.6.19: what a boss's stage scripts do besides attacks, for the guests ("BossFx", see GUEST_FX)
	local function HostFx(enemy, d)
		local n = type(enemy) == "table" and enemy.HadesOnlineNet
		if not n or not IsHost() or GuestCount() == 0 then return false end
		d.n = n
		if Send("BossFx", d, true) then
			Count("fxSent")
			log("host: %s %s: boss effect %s%s sent to the guests", tostring(enemy.Name), tostring(n), d.f, d.fn and (" " .. d.fn) or "")
		end
		return true
	end
	local function FxWrap(name, make)
		Wrap(name, function(base, enemy, a2, ...)
			HostFx(enemy, make(enemy, a2))
			return base(enemy, a2, ...)
		end)
	end
	-- (Asterius' is a call of Theseus': told once, as Theseus')
	for _, fnName in ipairs({ "HarpyEnragedPresentation", "TheseusEnragedPresentation" }) do
		FxWrap(fnName, function(enemy) return { f = "rage", fn = fnName, pe = enemy.PermanentEnraged and 1 or nil, du = enemy.EnragedDuration } end)
	end
	FxWrap("EndEnemyEnrage", function() return { f = "calm" } end)
	FxWrap("HydraFinalStageTransition", function() return { f = "neck" } end)
	FxWrap("TheseusChariotDismount", function() return { f = "dismount" } end)
	FxWrap("MinotaurEarlyExitPresentation", function() return { f = "exit", fn = "MinotaurEarlyExitPresentation" } end)
	FxWrap("CharonFightEndPresentation", function() return { f = "exit", fn = "CharonFightEndPresentation" } end)
	FxWrap("DoTheseusSuperPresentation", function(_, wd) return { f = "wrath", w = type(wd) == "table" and wd.Name or nil } end)
	FxWrap("HadesSpawnsPresentation", function() return { f = "spawns" } end)
	Wrap("InCombatText", function(base, targetId, combatText, duration, ...)
		if STAGE_TEXTS[combatText] and IsHost() and GuestCount() > 0 and targetId then
			local n = state.ids:Net(targetId)
			if n and state.enemies[n] then HostFx(state.enemies[n], { f = "text", tx = combatText, du = duration }) end
		end
		return base(targetId, combatText, duration, ...)
	end)
	Wrap("StopAnimation", function(base, args, ...)
		if type(args) == "table" and args.DestinationId and (args.Name or args.Names) and IsHost() and GuestCount() > 0 then
			local n = state.ids:Net(args.DestinationId)
			if n and state.enemies[n] then
				if Send("EnemyAnim", { n = n, k = "t", nm = args.Name, ns = type(args.Names) == "table" and args.Names or nil, t = Now(),
					o = ScalarArgs(args, ANIM_SKIP) }, true) then
					Count("animStopSent")
				end
			end
		end
		return base(args, ...)
	end)
	Wrap("RandomizeCover", function(base, source, args, ...)
		if IsHost() and GuestCount() > 0 and type(args) == "table" and type(args.CoverOptions) == "table" then
			local ids, serial = {}, state.serial
			for _, id in pairs(args.CoverOptions) do ids[#ids + 1] = id end
			thread(function()
				wait((tonumber(args.StartWait) or 0) + 0.1, RoomThreadName)
				if state.serial ~= serial then return end
				local on, off = {}, {}
				for _, id in ipairs(ids) do
					local o = MapState and MapState.ActiveObstacles and MapState.ActiveObstacles[id]
					if o then
						if o.ToggledOn then on[#on + 1] = id else off[#off + 1] = id end
					end
				end
				if Send("BossFx", { f = "cover", on = on, off = off, sh = args.ShakeScreen and 1 or nil }, true) then
					log("host: the cover pillars: %d up, %d down: sent to the guests", #on, #off)
				end
			end)
		end
		return base(source, args, ...)
	end)
	Wrap("HadesPhaseTransition", function(base, boss, currentRun, aiStage, ...)
		local n = type(boss) == "table" and boss.HadesOnlineNet
		local tell = n and IsHost() and GuestCount() > 0
		local phase = type(boss) == "table" and boss.CurrentPhase or 1
		if tell then
			Send("BossPhase", { n = n, s = 1, ph = phase }, true)
			log("host: Hades %s: phase %s ends (HadesPhaseTransition): sent to the guests", tostring(n), tostring(phase))
		end
		local r = { pcall(base, boss, currentRun, aiStage, ...) }
		if tell then
			-- 0.6.16: the next phase fires the darkness (Extreme Measures 4): every guest gets its own
			local dark = false
			if type(aiStage) == "table" and type(aiStage.DumbFireWeapons) == "table" then
				for _, w in pairs(aiStage.DumbFireWeapons) do
					if w == "HadesReverseDarkness" then dark = true end
				end
			end
			Send("BossPhase", { n = n, s = 2, ph = phase, dk = dark and 1 or nil }, true)
			if dark then log("host: Hades %s: its next phase has the darkness: every guest gets it around its own hero", tostring(n)) end
		end
		if not r[1] then error(r[2], 0) end
		return table.unpack(r, 2)
	end)
	-- 0.6.16: a boss's kill presentation is this PC's player's. A guest's last hit is applied under its puppet's
	-- hero context (the kill is that player's), and the game's presentation then took the puppet for "the
	-- player": the host's camera followed the puppet for good after the fight (LockCamera on the "killer"), and
	-- Hades' darkness was stopped on the puppet, not on the host's hero. It runs as this PC's hero now.
	for _, name in ipairs({ "HarpyKillPresentation", "HadesKillPresentation", "HydraKillPresentation",
		"TheseusMinotaurKillPresentation", "CrawlerMiniBossKillPresentation" }) do
		Wrap(name, function(base, unit, args, ...)
			local main = CoopPlayers.GetMainHero()
			local cur = HeroContext.GetCurrentHeroContext()
			local _, isMain = coroutine.running()
			if main and cur ~= nil and cur ~= main and not isMain then
				Count("killAsLocal")
				log("%s of %s was started as another player's hero (its last hit): run as this PC's hero", name,
					tostring(type(unit) == "table" and unit.Name))
				return HeroContext.RunWithHeroContextAwait(main, base, unit, args, ...)
			end
			return base(unit, args, ...)
		end)
	end
	-- the same for whatever else locks the camera on "the player" under a puppet's context: this PC's camera
	-- never follows another player's hero
	Wrap("LockCamera", function(base, args, ...)
		if type(args) == "table" and args.Id ~= nil then
			local main = CoopPlayers.GetMainHero()
			if main and main.ObjectId and args.Id ~= main.ObjectId and CoopPlayers.IsPlayerUnit(args.Id) then
				Count("cameraKept")
				if C("cameraKept", true) <= 5 then
					log("LockCamera on another player's hero (unit %s): this PC's hero %s instead", tostring(args.Id),
						tostring(main.ObjectId))
				end
				local copy = {}
				for k, v in pairs(args) do copy[k] = v end
				copy.Id = main.ObjectId
				return base(copy, ...)
			end
		end
		return base(args, ...)
	end)
	-- 0.6.16: Hades' bloodstones lodged in a hero. The game keeps ONE list of their HUD icons (ScreenAnchors.StoredAmmo)
	-- and clears it with the hero it runs for (ClearStoredAmmoHero: the boss's defeat, leaving the room). With two
	-- heroes on a PC the other hero's stones stayed lodged, and their drop 12 s later read the cleared list
	-- (Combat.lua "attempt to get length of local 'ammoAnchors'"): a script crash, which stops every script of that
	-- game for good (seen on the host 0.7 s after a guest's hit killed Hades). The clearing is for every hero on
	-- this PC, the list is never nil, and a drop that still fails takes only its own stone away.
	Wrap("ClearStoredAmmoHero", function(base, ...)
		local cur = HeroContext.GetCurrentHeroContext()
		local r = { base(...) }
		for _, hero in CoopPlayers.PlayersIterator() do
			if hero ~= cur and type(hero.StoredAmmo) == "table" and not IsEmpty(hero.StoredAmmo) then
				Count("ammoCleared")
				if C("ammoCleared", true) <= 5 then
					log("ClearStoredAmmoHero: %d stone(s) lodged in another hero on this PC (unit %s) cleared too",
						TableLength(hero.StoredAmmo), tostring(hero.ObjectId))
				end
				HeroContext.RunWithHeroContext(hero, base, ...)
			end
		end
		if ScreenAnchors and ScreenAnchors.StoredAmmo == nil then ScreenAnchors.StoredAmmo = {} end
		return table.unpack(r)
	end)
	Wrap("DropStoredAmmoHero", function(base, weaponData, id, ...)
		local hero = CurrentRun and CurrentRun.Hero
		if ScreenAnchors and ScreenAnchors.StoredAmmo == nil then ScreenAnchors.StoredAmmo = {} end
		local ok, err = pcall(function(...)
			-- (the list may be cleared again while this waits: checked every half second until the stone is gone)
			local done = false
			local ticks = 2 * ((type(weaponData) == "table" and tonumber(weaponData.AmmoDropDelay) or 12) + 2)
			thread(function()
				for _ = 1, ticks do
					if done then return end
					if ScreenAnchors and ScreenAnchors.StoredAmmo == nil then ScreenAnchors.StoredAmmo = {} end
					wait(0.5)
				end
			end)
			local okB, errB = pcall(base, weaponData, id, ...)
			done = true
			if not okB then error(errB, 0) end
		end, ...)
		if not ok then
			Count("ammoDropFailed")
			log("DropStoredAmmoHero failed (%s): the stone %s is taken out of the hero's list", tostring(err), tostring(id))
			if hero and type(hero.StoredAmmo) == "table" then
				for i = #hero.StoredAmmo, 1, -1 do
					local a = hero.StoredAmmo[i]
					if type(a) == "table" and (id == nil or a.Id == id) then table.remove(hero.StoredAmmo, i) end
				end
			end
		end
	end)
	-- 0.6.11: guest: who takes a living boss mirror's health bar away (logged with the call stack)
	Wrap("RemoveEnemyUI", function(base, enemy, ...)
		if Following() and type(enemy) == "table" and enemy.HadesOnlineMirror and enemy.UseBossHealthBar and not enemy.IsDead then
			Count("bossBarRemoved")
			if C("bossBarRemoved", true) <= 10 then
				local tb = debug and debug.traceback and debug.traceback("", 2) or ""
				log("guest: RemoveEnemyUI on the living boss mirror %s %s: %s", tostring(enemy.HadesOnlineMirror),
					tostring(enemy.Name), (tb:gsub("\n%s*", " | ")):sub(1, 600))
			end
		end
		return base(enemy, ...)
	end)
	Wrap("StartEncounter", function(base, currentRun, currentRoom, currentEncounter, ...)
		if IsHost() and InRunRoom() and currentRoom and currentEncounter and currentEncounter == currentRoom.Encounter then
			Send("EncounterStart", { nm = currentEncounter.Name, ty = currentEncounter.EncounterType, t = Now() }, true)
			log("host: EncounterStart %s (%s), serial %d", tostring(currentEncounter.Name),
				tostring(currentEncounter.EncounterType), state.serial)
		end
		return base(currentRun, currentRoom, currentEncounter, ...)
	end)
	Wrap("EndEncounterEffects", function(base, currentRun, currentRoom, currentEncounter, ...)
		if Session().role == "host" and currentRoom and currentEncounter and currentEncounter == currentRoom.Encounter
			and InRunRoom() then
			if SyncRoom.StandUpIfDown then SyncRoom.StandUpIfDown("encounter end") end
			local live = LiveNets()
			if IsHost() then
				Send("EncounterEnd", { nm = currentEncounter.Name, live = live, t = Now() }, true)
			end
			log("host: EncounterEnd %s, serial %d, %d enemies still alive", tostring(currentEncounter.Name), state.serial, #live)
		end
		return base(currentRun, currentRoom, currentEncounter, ...)
	end)
	-- boss dialogue: the host tells the guests which text lines its boss speaks
	Wrap("PlayTextLines", function(base, source, textLines, ...)
		-- guest: a mirror only speaks what the host's boss speaks (BossText); its own copy of a
		-- presentation (a boss's defeat) choosing lines here would show a second, different one
		if Session().role == "guest" and type(source) == "table" and source.HadesOnlineMirror
			and not (state.text and textLines == state.text.lines) then
			log("guest: dialogue %s of mirror %s not played here (the host's comes as BossText)",
				tostring(type(textLines) == "table" and textLines.Name), tostring(source.HadesOnlineMirror))
			-- the presentation that asked for it goes on once the host's dialogue was shown and closed
			-- (up to 6 s for it to arrive), as it would have after its own
			local waited = 0
			while not state.text and waited < 6 do
				wait(0.2)
				waited = waited + 0.2
			end
			while state.text do wait(0.2) end
			return
		end
		local net = type(source) == "table" and source.HadesOnlineNet
		local name = type(textLines) == "table" and textLines.Name
		if not (net and name and IsHost() and InRunRoom() and GuestCount() > 0) or PlayingTextLines then
			return base(source, textLines, ...)
		end
		Send("BossText", { n = net, nm = name, t = Now() }, true)
		log("host: BossText %s (%s, net %d) sent", tostring(name), tostring(source.Name), net)
		local r = { pcall(base, source, textLines, ...) }
		Send("BossTextEnd", { n = net, nm = name, t = Now() }, true)
		log("host: BossTextEnd %s sent", tostring(name))
		if not r[1] then error(r[2], 0) end
		return table.unpack(r, 2)
	end)
	-- guest: the host's set is played even if this PC's copy of the save would not choose it
	Wrap("IsTextLineEligible", function(base, currentRun, textLines, ...)
		if state.text and textLines == state.text.lines then return true end
		return base(currentRun, textLines, ...)
	end)
	log("installed: host spawn/snapshot/anim/fire/death/encounter, guest mirrors (move mode %s, render delay %d ms, "
		.. "snapshots %d Hz), hit rules", MOVE_MODE, RENDER_DELAY_MS, SNAP_HZ)
end
SyncEnemy.Install = Install

-- Host: SyncRoom's SetupEnemyObject wrapper calls these around the base call.
function SyncEnemy.BeginSetup(enemy) state.settingUp = type(enemy) == "table" and enemy or nil end
function SyncEnemy.EndSetup() state.settingUp = nil end

---------------------------------------------------------------- stats, tick

local function StatsLog(t)
	if t - state.lastStats < STATS_LOG_MS then return end
	state.lastStats = t
	local s = Session()
	if s.role == "host" then
		if C("spawnSent") == 0 and C("hitApplied") + C("hitRefused") + C("puppetHit") == 0 then return end
		log("stats host: serial %d, %d live enemies with net ids; spawns sent %d, deaths sent %d (despawn %d), fires %d, anims "
			.. "%d, snaps %d (%.1f Hz in this room, %s bytes); hits: %s", state.serial, state.ids:Count(), C("spawnSent"),
			C("deathSent"), C("despawnSent"), C("fireSent"), C("animSent"), C("snapSent"), SNAP_HZ, state.snapBytes:Text(),
			state.ledger:Text())
	elseif s.role == "guest" then
		if C("mirrorMade") == 0 and C("snapRecv") == 0 then return end
		local orphans = 0
		for n, m in pairs(state.mirrors) do
			if state.lastSnapAt > 0 and not state.lastSnapNets[n] then orphans = orphans + 1 end
		end
		local missing = 0
		for _ in pairs(state.missingSince) do missing = missing + 1 end
		log("stats guest: serial %d ready %s, mirrors %d (made %d, died %d, despawn %d, orphans now %d), host enemies "
			.. "without a mirror now %d, queue %d; fires played %d (unknown %d), anims %d; snaps recv %d; position error "
			.. "(mirror vs interpolated stream) room %s; clock offset %s ms; hits: %s", state.serial, tostring(state.ready),
			state.ids:Count(), C("mirrorMade"), C("mirrorDied"), C("mirrorGone"), orphans, missing, #state.queue,
			C("firePlayed"), C("fireUnknown"), C("animPlayed"), C("snapRecv"), state.roomPosErr:Text() .. " / after correction " .. state.roomPosErrAfter:Text(),
			state.clock.offset and string.format("%.0f", state.clock.offset) or "?", state.ledger:Text())
	end
end

-- Decision 21 downed rule: another player is up in this room (its latest HeroSnap
-- is on this map, recent, not dead).
local function RemoteUp(map)
	if not SyncHero then return false end
	local now = OnlineTimeMs()
	for _, id in ipairs(Session():RemotePlayerIds()) do
		local ps = SyncHero.state.players[id]
		local snap = ps and ps.remoteSnap
		if snap and snap.map == map and not snap.dead and now - (ps.snapAt or 0) < 10000 then return true end
	end
	return false
end
SyncEnemy.RemoteUp = RemoteUp

-- Every PC: a remote player's HeroSnap says down -> its puppet lies down and the
-- host's enemy AI skips it (EnemyAiHooks.getNearestHero reads HadesOnlineDown).
local function PuppetsDown()
	if not SyncHero then return end
	for coop, puppet in CoopPlayers.AdditionalHeroesIterator() do
		local id = Online.NetIdOfCoop(coop)
		local ps = SyncHero.state.players[id]
		local down = ps and ps.remoteSnap and ps.remoteSnap.dead and true or false
		if (puppet.HadesOnlineDown or false) ~= down then
			puppet.HadesOnlineDown = down
			if puppet.ObjectId and CoopPlayers.PuppetsReady then
				-- 0.6.10: kneeling (SyncRoom.PlayDownAnim), not the game's death animation (the hero vanished)
				if down and SyncRoom and SyncRoom.PlayDownAnim then
					SyncRoom.PlayDownAnim(puppet.ObjectId)
				else
					pcall(SetAnimation, { Name = down and "ZagreusDeadStartBlood" or "ZagreusLanding", DestinationId = puppet.ObjectId })
				end
			end
			log("player %d is %s: its puppet %s%s", id, down and "DOWN" or "up again", down and "lies down" or "stands up",
				down and (Session().role == "host" and ", the enemies stop targeting it" or "") or "")
		end
	end
end

function SyncEnemy.Tick()
	if not state.installed then return end
	pcall(PuppetsDown)
	local t = Now()
	local s = Session()
	if s.role == "host" then
		local ok, err = pcall(HostTick, t)
		if not ok then log("host tick: %s", tostring(err)) end
	elseif Following() then
		local ok, err = pcall(GuestTick, t)
		if not ok then log("guest tick: %s", tostring(err)) end
		local okB, errB = pcall(SyncEnemy.BossBarWatch, t)
		if not okB then log("guest boss bar watch: %s", tostring(errB)) end
	end
	StatsLog(t)
end

-- 0.6.11: guest: a boss mirror that is alive keeps its boss health bar (top of the screen; the boss's
-- status effects show under it). Seen in the Hades fight: after a stage with the white shield a guest had no
-- bar and no effect icons for the rest of the fight. Once a second: a living, visible boss mirror without
-- its bar for 1.5 s gets it again (the game's CreateHealthBar; the cause is logged by the RemoveEnemyUI wrapper).
function SyncEnemy.BossBarWatch(t)
	if t - (state.bossBarAt or 0) < 1000 then return end
	state.bossBarAt = t
	if not InRunRoom() then return end
	local titles = ScreenAnchors and ScreenAnchors.BossHealthTitles
	for _, m in pairs(state.mirrors) do
		local e = m.e
		if e and e.UseBossHealthBar and not e.IsDead and not e.IsInvisible and e.ObjectId and not e.HideHealthBar then
			local has = titles ~= nil and titles[e.ObjectId] ~= nil
			if has then
				m.hadBar = true -- (the bar comes with the boss's intro: only a bar it had is made again)
				m.barMissingSince = nil
			elseif m.hadBar then
				m.barMissingSince = m.barMissingSince or t
				if t - m.barMissingSince >= 1500 then
					m.barMissingSince = nil
					e.HasHealthBar = false
					local ok, err = pcall(CreateHealthBar, e)
					if ok then pcall(UpdateHealthBar, e, 0, { Force = true }) end
					Count("bossBarRestored")
					log("guest: boss %s (mirror %s) had no health bar: made again (%s; health %s/%s)", tostring(e.Name),
						tostring(e.HadesOnlineMirror), ok and "ok" or tostring(err), tostring(e.Health), tostring(e.MaxHealth))
				end
			end
		end
	end
end

---------------------------------------------------------------- init

function SyncEnemy.Init(syncRoom, syncHero)
	SyncRoom = syncRoom
	SyncHero = syncHero
	SyncRoom.Hooks = SyncRoom.Hooks or {}
	SyncRoom.Hooks.Install = Install
	SyncRoom.Hooks.OnHostLoadMap = SyncEnemy.OnHostLoadMap
	SyncRoom.Hooks.HostSerial = SyncEnemy.HostSerial
	SyncRoom.Hooks.OnGuestFollow = SyncEnemy.OnGuestFollow
	SyncRoom.Hooks.OnGuestMapLoaded = SyncEnemy.OnGuestMapLoaded
	SyncRoom.Hooks.OnHostEnemySetup = SyncEnemy.OnHostEnemySetup
	SyncRoom.Hooks.BeginSetup = SyncEnemy.BeginSetup
	SyncRoom.Hooks.EndSetup = SyncEnemy.EndSetup
	SyncRoom.RemoteUp = RemoteUp
	-- 0.6.0: when the host's last HeroSnap arrived (SyncRoom's host-gone check)
	SyncRoom.HostSnapAt = function()
		local ps = SyncHero and SyncHero.state.players[1]
		return ps and ps.snapAt or nil
	end
	SyncRoom.Hooks.OnSameMapRequest = SyncEnemy.OnSameMapRequest
	Online.Handlers.EnemyRoom = OnEnemyRoom
	Online.Handlers.EnemySpawn = function(d, s) GuestEvent("spawn", d, s) end
	Online.Handlers.EnemyFire = function(d, s) GuestEvent("fire", d, s) end
	Online.Handlers.EnemyAnim = function(d, s) GuestEvent("anim", d, s) end
	Online.Handlers.EnemyDeath = function(d, s) GuestEvent("death", d, s) end
	Online.Handlers.EnemySnap = OnSnap
	Online.Handlers.EnemyHit = OnEnemyHit
	Online.Handlers.EnemySyncReq = OnSyncReq
	Online.Handlers.EncounterStart = OnEncounterStart
	Online.Handlers.EncounterEnd = OnEncounterEnd
	Online.Handlers.BossText = OnBossText
	Online.Handlers.BossTextEnd = OnBossTextEnd
	if SyncRoom.state.installed then Install() end
	-- 0.6.0: effects (stun, slow, ...) the engine puts on a puppet on a PC that does not own it,
	-- counted per effect name (see the ROOM lines): what still happens there.
	Online.Deferred.WhenDefined("puppet effects", { "OnEffectApply" }, function()
		OnEffectApply {
			function(triggerArgs)
				if not CoopPlayers.OnlinePuppets or Session().offlineTest then return end
				local victim = triggerArgs and triggerArgs.TriggeredByTable
				if not victim or not CoopPlayers.IsOtherPlayerHero(victim) or not victim.ObjectId then return end
				-- 0.6.0: counted and logged only. Clearing them here (ClearEffect inside the engine's
				-- effect-apply notification) was tried in the hardening round and dropped: the trigger
				-- carries no attacker, so the puppet's own weapon effects (SwordDisable* while it swings)
				-- were cleared too, and two host crashes (heap corruption) happened in those sessions.
				local name = tostring(triggerArgs.EffectName)
				local own = name:find("Disable", 1, true) ~= nil or name:find("Rush", 1, true) ~= nil
				Count(own and "puppetEffectOwn" or "puppetEffect")
				if own then return end
				state.puppetEffects = state.puppetEffects or {}
				state.puppetEffects[name] = (state.puppetEffects[name] or 0) + 1
				if C("puppetEffect") <= 30 then
					log("%s: effect %s (%s, %s s) on the puppet of player %s (not cleared: the owner's PC decides its hero)",
						Session().role == "host" and "host" or "guest", name, tostring(triggerArgs.EffectType),
						tostring(triggerArgs.Duration), tostring(Online.NetIdOfCoop(CoopPlayers.GetPlayerByHero(victim) or 2)))
				end
			end
		}
	end)
	-- 0.6.4: status effects of a guest's own attacks (Demeter's chill, Aphrodite's weak, Zeus,
	-- Poseidon's knockback, stuns, Doom's mark, ...) reach the host's enemy: the guest's game puts
	-- them on its mirror; the guest reports them ("EnemyEffect", only sending here: no engine call
	-- inside the effect notification) and the host applies the same effect from that player's
	-- puppet with the game's ApplyEffectFromWeapon. Damage from such an effect is the guest's own
	-- hit already (EnemyHit); applied from the puppet it deals 0 on the host (puppet rule).
	Online.Deferred.WhenDefined("guest effects", { "OnEffectApply" }, function()
		OnEffectApply {
			function(triggerArgs)
				if Session().role ~= "guest" or not Following() then return end
				local victim = triggerArgs and triggerArgs.TriggeredByTable
				local n = type(victim) == "table" and victim.HadesOnlineMirror
				local name = triggerArgs.EffectName
				if not n or victim.IsDead or type(name) ~= "string" then return end
				-- an enemy's own attack effects on itself (grip, rotation, disables) are not from a player
				if name:find("Grip", 1, true) or name:find("Rotation", 1, true) or name:find("Disable", 1, true) then return end
				-- 0.6.12: a curse that only a boon switches on (hangover, chill, weak, doom, ...) and that this PC's hero
				-- has no boon for is another player's (its puppet's hit put it on the mirror): theirs to report
				if SyncEnemy.BoonEffects()[name] and not SyncEnemy.OwnBoonEffect(name) then
					Count("effectNotOwnBoon")
					return
				end
				state.effectSent = state.effectSent or {}
				local key = tostring(n) .. "|" .. name
				local now = Now()
				-- (0.6.12: the stacking curses, chill and hangover, report every stack: the host counts them)
				local window = (name == "DamageOverTime" or name == "DemeterSlow") and 90 or 300
				if state.effectSent[key] and now - state.effectSent[key] < window then return end
				local serial = state.serial
				local etype, dur, stacks = tostring(triggerArgs.EffectType), triggerArgs.Duration, triggerArgs.Stacks
				-- only an effect of this PC's own attack: an own hit on this mirror within 0.6 s (the
				-- replays of the other players' attacks and of the enemies' own weapons put effects on
				-- mirrors too; the host has those already). Decided a moment later: the hit's Damage
				-- may come right after the effect.
				thread(function()
					wait(0.1)
					if state.serial ~= serial then return end -- the room changed meanwhile
					local hit = state.lastOwnHit and state.lastOwnHit[n]
					if not hit or math.abs(hit - now) > 600 then
						Count("effectNotOwn")
						return
					end
					if state.effectSent[key] and now - state.effectSent[key] < window then return end
					state.effectSent[key] = now
					-- 0.6.13: with the weapon of this PC's last hit on that mirror: the host applies the effect from it
					local hitWeapon = state.lastOwnHitWeapon and state.lastOwnHitWeapon[n] or nil
					Send("EnemyEffect", { n = n, e = name, d = dur, st = stacks, t = now, w = hitWeapon }, true)
					Count("effectSent")
					if C("effectSent", true) <= 20 then
						log("guest: effect %s (%s, %s s) on mirror %d after an own hit: EnemyEffect sent", name, etype,
							tostring(dur), n)
					end
				end)
			end
		}
	end)
	Online.Handlers.EnemyEffect = OnEnemyEffect
	Online.Handlers.EnemyStack = OnEnemyStack
	Online.Handlers.BossScript = OnBossScript
	Online.Handlers.BossPhase = OnBossPhase
	Online.Handlers.EnemyVis = OnEnemyVis
	Online.Handlers.EnemyInv = OnEnemyInv
	Online.Handlers.EnemyDmg = OnEnemyDmg
	Online.Handlers.BossFx = OnBossFx
	Online.Ticker.Add("enemy", SyncEnemy.Tick)
	log("initialised (role %s; snapshots %d Hz, render delay %d ms, move mode %s, teleport above %d)",
		tostring(Session().role), SNAP_HZ, RENDER_DELAY_MS, MOVE_MODE, TELEPORT_DISTANCE)
end

return SyncEnemy
