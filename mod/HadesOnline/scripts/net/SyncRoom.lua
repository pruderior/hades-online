--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- M2 stage 1 (DESIGN.md 6.1 decision 21): "follow the host's map". Loaded only
-- in the "Online" gamemode (init.lua, next to SyncHero).
--
-- Host:
--   * every LoadMap of the host's game (run start from the courtyard, a door in a
--     run, death back to the House, a House door, anything else) captures its
--     CurrentRun natively at that moment (OnlineRunCapture: without the heroes,
--     functions left out), i.e. exactly the state the game loads the map with;
--   * once its own map has loaded (OnAnyLoad) it sends "RoomState" {id, map,
--     kind, room, startPoint, endPoint, binks} and the run itself ("RunOffer" +
--     "RunChunk", the chunked save-transfer wire) to every guest, reliable;
--   * before it leaves through a door (LeaveRoom, House doors, the courtyard
--     window) it sends "RoomLeave";
--   * a guest that asks ("RoomRequest", after loading the host's save on a map
--     other than the host's) gets the last RoomState and run again;
--   * enemy health +Room.EnemyHealthPerPlayer (config, 0.5) per extra player
--     when an enemy is set up (decision 21).
-- Guest (while connected to a host):
--   * replaces its CurrentRun with the host's, keeping its own hero (and the
--     puppets' data), and loads the map with the game's own LoadMap, so the
--     normal map load and room start run for the host's room. When the host
--     starts a new run, this PC builds its own run hero with the game's
--     StartNewRun (its own weapon, aspect, keepsake). Hero health, weapons and
--     traits are logged before and after every follow.
--   * cannot change the map by itself: exit doors, the courtyard window, the
--     House doors that load another map and the pause menu's Give Up do nothing
--     but show "The host decides when to move on."; a RoomLeave shows "The host
--     is moving to the next room...".
--   * the encounter runs on the host only: no encounter start, no pre-placed or
--     spawned enemy, no secret spawns, exits never unlock by themselves.
--   * downed rule (minimal): the guest's hero dying in a run does not run the
--     shipped death flow; it goes down (no input, invulnerable, HeroSnap dead)
--     and stands up with 50% health on the next map the host loads.
--
-- 0.6.0 stage 2 (enemy mirroring, SyncEnemy.lua fills SyncRoom.Hooks):
--   * RoomState carries the host's map serial "es" (enemy messages name the room
--     by it) and the host's RNG seed for the next room start "seed" (NextSeeds[1]
--     at LoadMap); the guest loads the map with the same seed, so the props and
--     breakables of the room start agree. RandomInit logs the seed on both PCs.
--   * pots / breakables (Breakable*) and neutral hazards (traps, blast cubes: DamageType
--     "Neutral") are set up on the guest too (local to each PC, never mirrored);
--     SetupEnemyObject for a mirror passes the guest gate (SyncRoom.mirrorSetup).
--   * downed rule, complete: the HOST's hero also goes down instead of dying while
--     at least one other player is up (HeroSnap); everybody stands up with 50%
--     health at the encounter end or on the next map; when every player is down,
--     the host runs the shipped death flow (run over for everybody).
--

local Online = ModRequire "Online.lua"
local CoopPlayers = ModRequire "../coop/CoopPlayers.lua"
local HeroContext = ModRequire "../coop/HeroContext.lua"
local HeroEx = ModRequire "../coop/HeroEx.lua"
local LootHooks = ModRequire "../coop/hooks/LootHooks.lua"
local Settings = ModRequire "Settings.lua" -- 0.6.6: multiplayer settings (Online page)

local SyncRoom = {}
-- Filled by SyncEnemy.lua (stage 2): Install, OnHostLoadMap, HostSerial, OnGuestFollow,
-- OnGuestMapLoaded, OnHostEnemySetup, BeginSetup, EndSetup. SyncRoom.RemoteUp:
-- function(map) -> true if another player in this room is up (SyncHero's HeroSnaps).
SyncRoom.Hooks = {}
SyncRoom.mirrorSetup = false

-- Pots (Breakable*) and neutral hazards (traps, blast cubes) are each PC's own.
-- 0.6.14: except the neutral units that are part of the fight itself: Hades' heal tombstones (he heals for every
-- one left standing; as each PC's own, a guest could not break the host's). They are the host's and mirrored.
-- 0.6.15: and every trap and hazard (EnemyData entries that inherit BaseTrap: spike, axe, dart, saw, archer, phalanx,
-- gas and poison traps, blast and spike cubes, the thieves' mines, lava splashes) and the dart traps' emitters. As
-- each PC's own they fired at other times and at other targets on every PC, a guest's trap dealt nothing to the
-- real enemy, a cube blown on one PC stood on the others, and a guest never saw a mine the host's enemy laid.
-- Now the host's trap decides (its AI, triggered by any player's hero or puppet, or an enemy); a guest's is a
-- mirror that plays the host's animations and fires. Not the hero's own bomb (GunBombUnit).
SyncRoom.SHARED_NEUTRAL = { HadesTombstone = true, DartTrapEmitter = true }
local NOT_SHARED = { GunBombUnit = true, BaseTrap = true }
local sharedBuilt = false
local function BuildShared()
	if sharedBuilt or type(EnemyData) ~= "table" then return end
	sharedBuilt = true
	local function IsTrap(name, depth)
		local d = EnemyData[name]
		if type(d) ~= "table" or depth > 6 then return false end
		for _, parent in ipairs(type(d.InheritFrom) == "table" and d.InheritFrom or {}) do
			if parent == "BaseTrap" or IsTrap(parent, depth + 1) then return true end
		end
		return false
	end
	local n = 0
	for name in pairs(EnemyData) do
		if not NOT_SHARED[name] and IsTrap(name, 0) then
			SyncRoom.SHARED_NEUTRAL[name] = true
			n = n + 1
		end
	end
	OnlineLog(string.format("[room] shared neutral units: %d trap / hazard types of EnemyData, Hades' tombstones, dart emitters", n))
end
function SyncRoom.IsSharedNeutral(name)
	BuildShared()
	return SyncRoom.SHARED_NEUTRAL[tostring(name)] == true
end
local function LocalThing(name, data)
	if SyncRoom.IsSharedNeutral(name) then return false end
	return tostring(name):find("Breakable", 1, true) ~= nil or (type(data) == "table" and data.DamageType == "Neutral")
end

local function Hook(name, ...)
	local f = SyncRoom.Hooks[name]
	if f then
		local ok, r = pcall(f, ...)
		if not ok then OnlineLog("[room] hook " .. name .. " failed: " .. tostring(r)) end
		return r
	end
end

local SLOT = 1
local TEXT_BLOCKED = "The host decides when to move on."
local TEXT_LEAVING = "The host is moving to the next room..."
local TEXT_MS = 3000
local DOWNED_BLOCK = "HadesOnlineDowned"
local MY_HERO_STASH = "HadesOnline.myHero" -- 0.6.7: a guest's own hero while it is out of the escape

local cfg = Online.Config.Room or {}
local HEALTH_PER_PLAYER = tonumber(cfg.EnemyHealthPerPlayer) or 0.5

local state = {
	installed = false,
	-- host
	pendingKind = nil,     -- set by the wrappers of the functions that call LoadMap
	capture = nil,         -- { id, map, kind, ..., size, ms } of the last LoadMap
	lastSent = nil,        -- the RoomState meta last sent to everybody
	captures = 0, sends = 0,
	-- guest
	incoming = nil,        -- RoomState meta waiting for its run transfer
	offerAt = nil,
	pending = nil,         -- { meta, run } waiting for the guest to be free
	following = nil,       -- { meta, before, startMs } while a follow's LoadMap runs
	follows = 0,
	map = nil,
	loadedBySave = true,   -- the first map of this Lua state comes from a save
	downed = false,
	textId = nil, textUntil = 0, lastBlockedText = 0,
	blocked = 0, gated = {},
}
SyncRoom.state = state

local function log(fmt, ...)
	OnlineLog("[room] " .. string.format(fmt, ...))
end

local function Session() return Online.Session end

local function IsHost()
	local s = Session()
	return s.role == "host" and not s.offlineTest and (s.state == "Connected" or s.state == "Hosting" or s.state == "Handshake")
end

-- A guest connected to a host: the host decides the map. 0.6.0: not at the main
-- menu (this Lua state survives "back to the main menu"; a RoomState arriving there
-- must not load a map).
local function Following()
	local s = Session()
	return s.role == "guest" and not s.offlineTest and s:IsConnected() and not state.atMainMenu
end
SyncRoom.Following = Following

-- Called by SyncEnemy when a mirror is made on the guest. A Fury boss whose room-start
-- event (MultiFuryActivations) ran before its mirror existed: activate the figures of the
-- sisters the host rolled (e.SupportAINames, from the host's EnemySpawn), as the game does.
function SyncRoom.OnBossMirror(e)
	local p = state.furyPending
	if not p or type(e) ~= "table" or e.ObjectId ~= p.bossId then return end
	state.furyPending = nil
	if p.map ~= state.map then return end
	e.MultiFuryObstacleIds = {}
	local names = {}
	for _, name in ipairs(e.SupportAINames or {}) do
		local id = p.ids[name]
		if id and pcall(Activate, { Id = id }) then
			e.MultiFuryObstacleIds[name] = id
			names[#names + 1] = name
		end
	end
	log("guest: boss %s on %s: sisters' figures from the host's list: %s", tostring(e.ObjectId), tostring(state.map),
		#names > 0 and table.concat(names, "+") or "none")
end

local function GuestCount()
	local s = Session()
	local n = 0
	for _, id in ipairs(s:RemotePlayerIds()) do
		if id ~= 1 then n = n + 1 end
	end
	return n
end

local function InHouse(map)
	map = map or state.map
	return map ~= nil and type(DeathLoopData) == "table" and DeathLoopData[map] ~= nil
end

local function InRunRoom(map)
	map = map or state.map
	return map ~= nil and type(RoomData) == "table" and RoomData[map] ~= nil and not InHouse(map)
end

---------------------------------------------------------------- on-screen text

local function HideText()
	if state.textId then pcall(Destroy, { Id = state.textId }) end
	state.textId = nil
end

function SyncRoom.ShowText(text, ms, group)
	if type(CreateScreenObstacle) ~= "function" or type(CreateTextBox) ~= "function" then return end
	HideText()
	local ok, err = pcall(function()
		local id = CreateScreenObstacle({ Name = "BlankObstacle", Group = group or "Combat_UI", X = ScreenCenterX or 960,
			Y = group and (ScreenCenterY or 540) or 200 })
		CreateTextBox({ Id = id, Text = text, FontSize = 28, Font = "AlegreyaSansSCBold", Color = { 1, 0.85, 0.55, 1 },
			ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 }, ShadowBlur = 0, OutlineThickness = 2,
			OutlineColor = { 0, 0, 0, 1 }, Justification = "Center" })
		state.textId = id
		state.textUntil = OnlineTimeMs() + (ms or TEXT_MS)
	end)
	if not ok then log("could not show the text '%s': %s", text, tostring(err)) end
end

-- Guest: something that would change the map was used (throttled text).
local function Blocked(what)
	state.blocked = state.blocked + 1
	log("guest: %s blocked: the host decides when to move on (#%d)", what, state.blocked)
	local t = OnlineTimeMs()
	if t - state.lastBlockedText > 1500 then
		state.lastBlockedText = t
		SyncRoom.ShowText(TEXT_BLOCKED)
	end
end

---------------------------------------------------------------- hero state (evidence)

local function MainHero()
	return CoopPlayers.GetMainHero() or (CurrentRun and CurrentRun.Hero)
end

local function HeroState(hero)
	hero = hero or MainHero()
	if not hero then return { text = "no hero" } end
	local traits = {}
	for _, t in pairs(hero.Traits or {}) do traits[#traits + 1] = tostring(t.Name) end
	table.sort(traits)
	local weapon = HeroEx.GetWeapon(hero)
	local aspect = weapon and type(GetEquippedWeaponTraitIndex) == "function" and GetEquippedWeaponTraitIndex(weapon) or nil
	local st = {
		health = hero.Health, max = hero.MaxHealth, weapon = weapon, aspect = aspect, traits = table.concat(traits, ","),
		dead = hero.IsDead and true or false, hero = tostring(hero),
	}
	st.text = string.format("hero %s health %s/%s weapon %s aspect %s dead %s traits [%s]", st.hero, tostring(st.health),
		tostring(st.max), tostring(st.weapon), tostring(st.aspect), tostring(st.dead), st.traits)
	return st
end
SyncRoom.HeroState = HeroState

---------------------------------------------------------------- host

-- 0.6.7: one escape's token (the host's run), so a guest who comes back into the same escape gets its
-- own hero back (MY_HERO_STASH)
local function RunToken()
	local run = CurrentRun
	if type(run) ~= "table" then return nil end
	if not rawget(run, "HadesOnlineRunToken") then
		rawset(run, "HadesOnlineRunToken", tostring(math.random(100000000, 999999999)) .. tostring(OnlineTimeMs() % 100000))
	end
	return rawget(run, "HadesOnlineRunToken")
end

local function CaptureForLoadMap(args)
	if not IsHost() or not CurrentRun or type(OnlineRunCapture) ~= "function" then return end
	local kind = state.pendingKind or "other"
	state.pendingKind = nil
	local seed = type(NextSeeds) == "table" and NextSeeds[1] or nil
	local info, err = OnlineRunCapture(CurrentRun)
	if not info then
		log("host: CurrentRun capture for map %s FAILED: %s", tostring(args and args.Name), tostring(err))
		state.capture = nil
		return
	end
	state.captures = state.captures + 1
	local rt = RunToken()
	state.capture = {
		rt = rt,
		-- 0.6.8: this room of this host's game (a save load of the same room gets a new one)
		nonce = tostring(math.random(100000, 999999)) .. tostring(OnlineTimeMs() % 1000000),
		id = info.id, map = args and args.Name, kind = kind,
		room = CurrentRun.CurrentRoom and CurrentRun.CurrentRoom.Name or nil,
		startPoint = NextHeroStartPoint, endPoint = NextHeroEndPoint,
		resetBinks = args and args.ResetBinks or nil, resetWeaponBinks = args and args.ResetWeaponBinks or nil,
		depth = CurrentRun.RunDepthCache, rooms = CurrentRun.RoomHistory and #CurrentRun.RoomHistory or 0,
		size = info.size, ms = info.ms, skipped = info.skipped, capturedAt = OnlineTimeMs(),
		es = Hook("HostSerial"), seed = seed,
	}
	log("host: LoadMap(%s) [%s]: CurrentRun captured as run %d: %d bytes (%d values left out), encoded in %.1f ms; "
		.. "room %s, %d room(s) in RoomHistory; enemy serial %s, next room seed %s", tostring(state.capture.map), kind,
		info.id, info.size, info.skipped, info.ms, tostring(state.capture.room), state.capture.rooms,
		tostring(state.capture.es), tostring(seed))
end


local function MetaOf(c)
	return {
		id = c.id, map = c.map, kind = c.kind, room = c.room, startPoint = c.startPoint, endPoint = c.endPoint,
		resetBinks = c.resetBinks, resetWeaponBinks = c.resetWeaponBinks, size = c.size, es = c.es, seed = c.seed,
		rt = c.rt, nonce = c.nonce, rooms = c.rooms,
	}
end

-- peer: one guest (RoomRequest), nil = everybody.
local function SendRoomState(why, peer)
	local c = state.capture
	if not c then
		log("host: nothing to send (%s): no CurrentRun captured yet", why)
		return false
	end
	local s = Session()
	if not s:IsConnected() then return false end
	local meta = MetaOf(c)
	if not s:Send("RoomState", meta, true, peer) then
		log("host: RoomState could not be sent (%s)", why)
		return false
	end
	local st, err = OnlineRunSend(SLOT, peer)
	if not st then
		log("host: run %d could not be sent (%s): %s", c.id, why, tostring(err))
		return false
	end
	state.sends = state.sends + 1
	if not peer then state.lastSent = meta end
	log("host: RoomState sent (%s) to %s: map %s [%s], run %d %d bytes in %d messages (%.1f ms); %d guest(s)", why,
		peer and ("peer " .. tostring(peer)) or "every guest", tostring(c.map), tostring(c.kind), c.id, st.size,
		st.messages, st.ms, GuestCount())
	return true
end

local function OnHostMapLoaded(map)
	local c = state.capture
	if not c then return end
	if c.map ~= map then
		log("host: map %s loaded but the capture was for %s: not sent", tostring(map), tostring(c.map))
		return
	end
	c.loadMs = OnlineTimeMs() - c.capturedAt
	if c.sent then return end
	c.sent = true
	-- 0.6.6: where the host's hero came in (StartRoom -> GatherRoomPresentationObjects ran just now,
	-- before this handler): the guests come in at the same place. Before, a guest picked its own
	-- entrance from the map (a biome's first room: the other end of the map).
	local room = CurrentRun and CurrentRun.CurrentRoom
	if c.startPoint == nil and room and room.Name == map and room.HeroStartPoint and room.HeroEndPoint then
		c.startPoint, c.endPoint = room.HeroStartPoint, room.HeroEndPoint
		log("host: map %s: hero start %s, end %s (sent to the guests)", tostring(map), tostring(c.startPoint),
			tostring(c.endPoint))
	end
	if GuestCount() == 0 then
		log("host: map %s loaded (%d ms after LoadMap); no guest to send the run to", tostring(map), c.loadMs)
		return
	end
	log("host: map %s loaded %d ms after LoadMap", tostring(map), c.loadMs)
	SendRoomState("map loaded")
end

local function SendRoomLeave(kind, target)
	if not IsHost() or GuestCount() == 0 then return end
	Session():Send("RoomLeave", { kind = kind, map = target }, true)
	log("host: RoomLeave sent (%s -> %s)", tostring(kind), tostring(target))
end

local function OnRoomRequest(d, session, peer)
	if session.role ~= "host" or type(d.p) ~= "number" or d.p < 2 then return end
	log("host: player %d asks for the room (it is on %s, the host on %s)", d.p, tostring(d.map), tostring(state.map))
	if d.map ~= nil and d.map == state.map and not d.force then
		log("host: player %d is on the host's map already: no run sent (enemy room id only)", d.p)
		Hook("OnSameMapRequest", peer, d.p)
		return
	end
	if state.capture and not state.capture.sent and state.capture.map ~= state.map then
		log("host: player %d asks while the host loads %s: the RoomState at that map load answers it", d.p,
			tostring(state.capture.map))
		return
	end
	if not state.capture then
		-- the host has not changed the map since its save loaded: capture now
		if CurrentRun and type(OnlineRunCapture) == "function" then
			state.pendingKind = "request"
			CaptureForLoadMap({ Name = state.map })
		end
	end
	SendRoomState("player " .. d.p .. " asked", peer)
end

-- Decision 21: enemy health +50% per extra player, at spawn, on the host.
local function ScaleEnemyHealth(enemy)
	-- 0.6.6: the host's multiplayer setting (Online page), config.lua's value its default
	HEALTH_PER_PLAYER = (tonumber(Settings.Get("enemyHealth")) or 50) / 100
	if not IsHost() or HEALTH_PER_PLAYER <= 0 or type(enemy) ~= "table" or enemy.HadesOnlineScaled then return end
	local players = 1 + GuestCount()
	if players <= 1 or not enemy.MaxHealth or enemy.AlwaysTraitor or enemy.IsAlly then return end
	-- enemies in run rooms only: not the courtyard's training dummy, not pots (Breakable*) or traps
	if not InRunRoom() or LocalThing(enemy.Name, enemy) or enemy.MaxHealth <= 1 or enemy.DamageType == "Neutral" then return end
	local mult = 1 + HEALTH_PER_PLAYER * (players - 1)
	local before = enemy.MaxHealth
	enemy.MaxHealth = enemy.MaxHealth * mult
	enemy.Health = (enemy.Health or before) * mult
	enemy.HadesOnlineScaled = mult
	state.scaled = (state.scaled or 0) + 1
	if state.scaled <= 20 or state.scaled % 50 == 0 then
		log("host: enemy %s (%s) health %s -> %s (x%.2f for %d players; #%d)", tostring(enemy.Name),
			tostring(enemy.ObjectId), tostring(before), tostring(enemy.MaxHealth), mult, players, state.scaled)
	end
end

---------------------------------------------------------------- guest: follow

local function KeepLocalKeys(oldRun, newRun)
	local kept = {}
	if type(oldRun) ~= "table" then return kept end
	for k, v in pairs(oldRun) do
		if type(k) == "string" and (k:match("^Hero[2-4]$") or k:match("CoopPlayer[1-4]$")) then
			rawset(newRun, k, v)
			kept[#kept + 1] = k
		end
	end
	-- 0.6.0: each player's obols are their own (their own shop, their own obol rewards): within
	-- a run the guest keeps its purse; a new run (no room in its history yet) starts from the
	-- host's starting obols.
	if Session().role == "guest" and type(rawget(oldRun, "Money")) == "number" and type(newRun.RoomHistory) == "table"
		and #newRun.RoomHistory > 0 and type(rawget(oldRun, "RoomHistory")) == "table" and #rawget(oldRun, "RoomHistory") > 0 then
		rawset(newRun, "Money", rawget(oldRun, "Money"))
		kept[#kept + 1] = "Money=" .. tostring(rawget(oldRun, "Money"))
	end
	table.sort(kept)
	return kept
end

-- Makes `run` the CurrentRun of this PC with `hero` as its hero (the fork's hero
-- context: InitRunHook moves Hero into the context and sets the run metatable).
local function AdoptRun(run, hero)
	local kept = KeepLocalKeys(CurrentRun, run)
	rawset(run, "Hero", hero)
	CurrentRun = run
	HeroContext.InitRunHook()
	pcall(LootHooks.InitRunHooks)
	CoopPlayers.SetMainHero(hero)
	return kept
end

-- The parts of LeaveRoom that belong to this PC's own hero (decision 21: its
-- health, weapon and traits stay on this PC and go on as the game would).
local function LeaveRoomForHero(hero, nextRoom, kind)
	if not hero then return end
	if kind == "room" and CurrentRun and CurrentRun.Hero == hero then pcall(ZeroSuperMeter) end
	if hero.ObjectId then
		pcall(ClearEffect, { Id = hero.ObjectId, All = true, BlockAll = true })
		pcall(StopCurrentStatusAnimation, hero)
	end
	if kind == "room" and InRunRoom() and not state.downed then
		pcall(RemoveRallyHealth)
		if nextRoom and not nextRoom.BlockDoorHealFromPrevious then pcall(CheckDoorHealTrait, CurrentRun) end
		local removed = {}
		for _, trait in pairs(hero.Traits or {}) do
			if trait.RemainingUses ~= nil and trait.UsesAsRooms then
				UseTraitData(hero, trait)
				if trait.RemainingUses ~= nil and trait.RemainingUses <= 0 then removed[#removed + 1] = trait end
			end
		end
		for _, trait in ipairs(removed) do RemoveTraitData(hero, trait) end
	end
	pcall(ResetObjectives)
	pcall(killTaggedThreads, RoomThreadName)
	for _, n in ipairs({ "RequiredKillEnemyKilledOrSpawned", "AllRequiredKillEnemiesDead", "RequiredEnemyKilled" }) do
		pcall(killWaitUntilThreads, n)
	end
end

local function RoleText() return Session().role == "host" and "host" or "guest" end

-- 0.6.17: the game's own hero loops (chill aura, auto retaliation, regeneration, the biome timer ...) end for good
-- the first time they see hero.IsDead: true for the game (the run is over), not for a downed online player who
-- stands up again in the same room. Each start by this PC's hero is recorded; a loop that has ended is started
-- again at the stand-up.
local HERO_LOOPS = { "AutoRetaliateThread", "MaximumChillThread", "SpearImmolationThread", "NoLastStandRegeneration",
	"SuperRegeneration", "BiomeSpeedTimerLoop" }
local heroLoops = {} -- [name] = { map, live, args, n }

local function RestartHeroLoops(hero)
	local started = {}
	for _, name in ipairs(HERO_LOOPS) do
		local rec = heroLoops[name]
		if rec and rec.map == state.map and rec.live <= 0 and type(_G[name]) == "function" then
			started[#started + 1] = name
			HeroContext.RunWithHeroContext(hero, function() thread(_G[name], table.unpack(rec.args, 1, rec.n)) end)
		end
	end
	if #started > 0 then
		log("%s: the local hero's loop(s) that had ended while it was down run again: %s", Session().role == "host" and "host" or "guest",
			table.concat(started, ", "))
	end
end

local function StandUp(hero, why, inPlace, health)
	if not state.downed then return end
	-- 0.6.10: the run is over (the death presentation plays): nobody stands up in this room any more
	if inPlace and state.runDeath ~= nil and state.runDeath == state.map then return end
	state.downed = false
	state.downTriggerArgs = nil
	hero.IsDead = false
	hero.Health = math.max(1, math.floor((hero.MaxHealth or 50) * 0.5 + 0.5))
	-- 0.6.6: revived by another player: the settings' revive health
	if health then hero.Health = math.max(1, math.min(math.floor(health), hero.MaxHealth or health)) end
	pcall(RemoveInputBlock, { Name = DOWNED_BLOCK })
	pcall(SetPlayerVulnerable, DOWNED_BLOCK)
	if inPlace and hero.ObjectId then
		pcall(SetAnimation, { Name = "ZagreusLanding", DestinationId = hero.ObjectId })
		pcall(UpdateHealthUI)
	end
	if inPlace then
		thread(function()
			wait(0.6) -- a loop still waiting sees IsDead false again and goes on: only the ended ones are started
			if not state.downed and hero == MainHero() and not hero.IsDead then RestartHeroLoops(hero) end
		end)
	end
	log("%s: the local hero stands up with %s/%s health (%s)", RoleText(), tostring(hero.Health), tostring(hero.MaxHealth),
		why)
end

-- 0.6.6: another player held Interact next to this PC's downed hero (Teamplay.lua).
function SyncRoom.ReviveLocal(health, why)
	if not state.downed or not InRunRoom() then return false end
	local hero = MainHero()
	if not hero then return false end
	StandUp(hero, why, true, health)
	return true
end

function SyncRoom.IsDown() return state.downed and true or false end
function SyncRoom.InRunRoom() return InRunRoom() end

-- Stage 2: at the encounter end (host: before EndEncounterEffects; guest: EncounterEnd).
function SyncRoom.StandUpIfDown(why)
	if not state.downed then return false end
	local hero = MainHero()
	if hero then StandUp(hero, why, true) end
	return true
end

---------------------------------------------------------------- guest: resume (0.6.8)

-- A guest's own hero, kept so it can come back into the same escape (the host's run token `rt`):
--   MY_HERO_STASH  in memory, when the host went away (0.6.7: a dropped connection);
--   RESUME_LATEST  on disk, every RESUME_EVERY_MS in a run room (this PC's game crashed or was closed);
--   RESUME_START   on disk, at each room's start = the end of the room before (the host's game crashed:
--                  its save, made at the room's start, starts that room again for everybody).
-- Each says which room it belongs to: the host's room `nonce` (new at every LoadMap of the host, and at
-- a save load), the room's name and the number of rooms in the run's history.
local RESUME_START = "HadesOnline.resumeStart"
local RESUME_LATEST = "HadesOnline.resumeLatest"
SyncRoom.RESUME_EVERY_MS = 10000

-- (at this file's load: the game's own scripts are not all there yet, e.g. WeaponSets: no HeroState here)
local function DiskResume(key)
	local ok = type(OnlineStashLoad) == "function" and OnlineStashLoad(key)
	if ok then
		local st = OnlineUnstash(key)
		if type(st) == "table" then
			local hero = type(st.hero) == "table" and st.hero or {}
			local n = 0
			for _ in pairs(type(hero.Traits) == "table" and hero.Traits or {}) do n = n + 1 end
			log("resume: %s read from disk: run %s, room %s (#%s), health %s/%s, %d trait(s)", key, tostring(st.rt),
				tostring(st.room), tostring(st.rooms), tostring(hero.Health), tostring(hero.MaxHealth), n)
		end
	end
end
for _, key in ipairs({ RESUME_START, RESUME_LATEST }) do
	local ok, err = pcall(DiskResume, key)
	if not ok then log("resume: %s could not be read from disk: %s", key, tostring(err)) end
end

local function ResumeInfo()
	local run = CurrentRun
	return {
		rt = state.runToken, nonce = state.roomNonce, room = state.roomName, rooms = state.roomCount, map = state.map,
		money = type(run) == "table" and rawget(run, "Money") or nil,
	}
end

-- this PC's hero now, for a return into this escape (guest, in a run room, up)
local function SaveResume(key, why)
	if Session().role ~= "guest" or not Following() or not InRunRoom() or state.downed or state.following then return false end
	if not state.runToken or not state.roomNonce then return false end
	local hero = MainHero()
	if type(hero) ~= "table" or hero.IsDead or (hero.Health or 0) < 1 then return false end
	local t0 = OnlineTimeMs()
	local snap = ResumeInfo()
	snap.hero = hero
	local ok, stashed, err = pcall(OnlineStash, key, snap)
	if not ok then err = stashed end
	local saved, serr = false, err
	if ok and stashed and type(OnlineStashSave) == "function" then saved, serr = OnlineStashSave(key) end
	state.resumeWrites = (state.resumeWrites or 0) + 1
	if not saved or key == RESUME_START or state.resumeWrites <= 5 then
		log("guest: resume %s (%s): run %s room %s (#%s): %s in %d ms%s", key == RESUME_START and "room start" or "latest",
			why, tostring(snap.rt), tostring(snap.room), tostring(snap.rooms), HeroState(hero).text, OnlineTimeMs() - t0,
			saved and "" or (": NOT written: " .. tostring(serr)))
	end
	return saved
end

-- Which kept hero goes with the host's room `meta` (nil: none of this escape).
local function PickResume(meta)
	local list = {}
	for _, e in ipairs({ { MY_HERO_STASH, "dropped" }, { RESUME_LATEST, "latest" }, { RESUME_START, "room start" } }) do
		local st = OnlineUnstash(e[1])
		if type(st) == "table" and type(st.hero) == "table" and st.rt ~= nil and st.rt == meta.rt then
			st.kind = e[2]
			list[#list + 1] = st
		end
	end
	if #list == 0 then return nil end
	-- the host is still in the room this PC left: the newest
	for _, st in ipairs(list) do
		if st.kind ~= "room start" and meta.nonce ~= nil and st.nonce == meta.nonce then
			return st, "the host is still in that room"
		end
	end
	-- the host started this room again (its save): this PC's hero as it came into the room
	for _, st in ipairs(list) do
		if st.kind == "room start" and st.room == meta.room and st.rooms == meta.rooms then
			return st, "the host starts this room again"
		end
	end
	-- the host is further on (or an older host): the one of the latest room
	table.sort(list, function(a, b)
		local ra, rb = tonumber(a.rooms) or -1, tonumber(b.rooms) or -1
		if ra ~= rb then return ra > rb end
		return (a.kind == "dropped" and 3 or a.kind == "latest" and 2 or 1) > (b.kind == "dropped" and 3 or b.kind == "latest" and 2 or 1)
	end)
	return list[1], "the newest this PC has"
end
SyncRoom.PickResume = PickResume

local function ResumeHint(token)
	if token == nil then return false end
	for _, key in ipairs({ MY_HERO_STASH, RESUME_LATEST, RESUME_START }) do
		local st = OnlineUnstash(key)
		if type(st) == "table" and st.rt == token and type(st.hero) == "table" then return true end
	end
	return false
end

local function ForgetResume(why)
	local had = false
	for _, key in ipairs({ MY_HERO_STASH, RESUME_LATEST, RESUME_START }) do
		if OnlineUnstash(key) ~= nil then
			had = true
			OnlineStash(key, nil)
			if key ~= MY_HERO_STASH and type(OnlineStashSave) == "function" then pcall(OnlineStashSave, key) end
		end
	end
	if had then log("guest: kept heroes forgotten (%s)", why) end
end

local function DoFollow(meta, run)
	local s = Session()
	local hero = MainHero()
	local before = HeroState(hero)
	local wasDown = state.downed
	-- 0.6.6: the host's entrance for this room (RoomStart, sent once its room started) before this PC's
	-- room starts with it (at most 1.5 s; without it this PC picks one itself, as before). 0.6.7: waited
	-- for BEFORE anything changes here (in 0.6.6 the old map ran on for that time with the host's new
	-- run already in CurrentRun: its threads saw a run that did not fit the map)
	if InRunRoom(meta.map) and meta.id then
		local waited = 0
		while not (state.hostStart and state.hostStart.id == meta.id) and waited < 1.5 do
			wait(0.05)
			waited = waited + 0.05
		end
		log("guest: the host's entrance for %s: %s after %.2f s", tostring(meta.map),
			(state.hostStart and state.hostStart.id == meta.id) and (tostring(state.hostStart.s) .. "/" .. tostring(state.hostStart.e))
			or "not here (this PC picks its own)", waited)
	end
	log("guest: follow #%d -> map %s [%s] (run %d); before: %s", state.follows + 1, tostring(meta.map),
		tostring(meta.kind), meta.id or 0, before.text)
	if state.textId then HideText() end
	-- 0.6.6: a boon menu still open (the vote deadline took this player along): closed the way the game
	-- closes it (the hero unfrozen, the boon tray back on, the pickup's waiting thread ends); the boon is
	-- not taken. Without this the old pickup thread waited on and woke at the next menu's close.
	if IsScreenOpen and IsScreenOpen("BoonMenu") and ScreenAnchors and ScreenAnchors.ChoiceScreen then
		local ok, err = pcall(CloseUpgradeChoiceScreen, ScreenAnchors.ChoiceScreen)
		log("guest: the boon menu was still open at the follow: closed (%s)", ok and "ok" or tostring(err))
	end
	local nextRoom = run.CurrentRoom
	LeaveRoomForHero(hero, nextRoom, meta.kind)
	if meta.kind == "newrun" then
		-- the shipped StartOver without its presentation: this PC's own new run hero
		AddInputBlock({ Name = "StartOver" })
		local prev = CurrentRun
		EndRun(prev)
		CurrentDeathAreaRoom = nil
		PreviousDeathAreaRoom = nil
		local mine = StartNewRun(prev)
		hero = HeroContext.GetDefaultHero() or (mine and rawget(mine, "Hero")) or hero
		pcall(StopSound, { Id = AmbientMusicId, Duration = 1.0 })
		AmbientMusicId = nil
		AmbientTrackName = nil
		RemoveInputBlock({ Name = "StartOver" })
		state.downed = false
		log("guest: new run: this PC's own run hero built by StartNewRun: %s", HeroState(hero).text)
	elseif meta.kind == "death" then
		-- the host died: the run is over for everybody (HandleDeath's hero part)
		hero.IsDead = true
		hero.Health = hero.MaxHealth
		state.downed = false
		pcall(RemoveInputBlock, { Name = DOWNED_BLOCK })
		GameState.LocationName = "Location_Home"
	elseif state.downed then
		StandUp(hero, "the host moved to " .. tostring(meta.map))
	end
	-- 0.6.7: back in the escape this PC dropped out of: its own hero again (stashed when the host went
	-- away), not the copy of the host's hero its save load made
	-- 0.6.8: also after this PC's game crashed (its hero on disk), and the room the host's save starts again
	local restoredMoney
	-- 0.6.9: this PC was not in this escape until now (its game just started or came back: its Lua state
	-- has another token or none): a hero of this escape kept here is its own. Also on a "newrun" follow: a
	-- guest that comes back while the host is still in the escape's first room loads the host's save from
	-- before the escape (the House) and follows with "newrun"; before, that made a new hero and dropped the
	-- kept one.
	local fromOutside = meta.rt ~= nil and state.runToken ~= meta.rt
	-- (every kind: a new escape's snapshots carry the new token; before, the old escape's)
	if meta.rt then state.runToken = meta.rt end
	local restoredHero = false
	if meta.rt and meta.kind ~= "death" then
		if state.resumeWanted or fromOutside then
			state.resumeWanted = false
			local st, why = PickResume(meta)
			if st then
				restoredHero = true
				hero = st.hero
				hero.IsDead = false
				if (hero.Health or 0) < 1 then hero.Health = 1 end
				restoredMoney = tonumber(st.money)
				log("guest: back in the escape it dropped out of (run %s): its own hero again from \"%s\" (room %s #%s; %s): %s%s",
					tostring(meta.rt), st.kind, tostring(st.room), tostring(st.rooms), why, HeroState(hero).text,
					restoredMoney and (", obols " .. tostring(restoredMoney)) or "")
			elseif meta.kind ~= "newrun" then
				log("guest: back in escape %s, but no hero of it kept here: the copy of the host's hero", tostring(meta.rt))
			end
			OnlineStash(MY_HERO_STASH, nil)
		end
	end
	-- heroes kept for older escapes (a new escape for this PC, or the escape is over)
	if (meta.kind == "newrun" and not restoredHero) or meta.kind == "death" then
		ForgetResume(meta.kind == "newrun" and "a new escape" or "the escape is over")
	end
	state.roomNonce, state.roomName, state.roomCount = meta.nonce, meta.room, meta.rooms
	local kept = AdoptRun(run, hero)
	if restoredMoney then rawset(CurrentRun, "Money", restoredMoney) end
	if nextRoom and nextRoom.LocationText and meta.kind ~= "death" and not InHouse(meta.map) then
		GameState.LocationName = nextRoom.LocationText
	end
	if meta.startPoint ~= nil then NextHeroStartPoint = meta.startPoint end
	if meta.endPoint ~= nil then NextHeroEndPoint = meta.endPoint end
	state.follows = state.follows + 1
	state.following = { meta = meta, before = before, startMs = OnlineTimeMs(), wasDown = wasDown }
	Hook("OnGuestFollow", meta)
	if type(meta.seed) == "number" then
		NextSeeds = type(NextSeeds) == "table" and NextSeeds or {}
		NextSeeds[1] = meta.seed
	end
	log("guest: CurrentRun replaced by the host's run %d (room %s, %d room(s) in history; kept %s); LoadMap(%s), "
		.. "enemy serial %s, room seed %s", meta.id or 0, tostring(run.CurrentRoom and run.CurrentRoom.Name),
		run.RoomHistory and #run.RoomHistory or 0, #kept > 0 and table.concat(kept, ",") or "-", tostring(meta.map),
		tostring(meta.es), tostring(meta.seed))
	AddInputBlock({ Name = "MapLoad" })
	LoadMap({ Name = meta.map, ResetBinks = meta.resetBinks, ResetWeaponBinks = meta.resetWeaponBinks })
end

local function StartFollow(meta, run)
	state.pending = nil
	thread(function()
		local ok, err = pcall(DoFollow, meta, run)
		if not ok then
			log("guest: follow to %s FAILED: %s", tostring(meta.map), tostring(err))
			state.following = nil
			pcall(RemoveInputBlock, { Name = "StartOver" })
			pcall(RemoveInputBlock, { Name = "MapLoad" })
			-- 0.6.6: ask the host for its room again (once per run)
			if state.retriedRun ~= meta.id then
				state.retriedRun = meta.id
				wait(3)
				if Following() and not state.following and not state.pending and not state.incoming then
					Session():Send("RoomRequest", { map = state.map }, true)
					log("guest: RoomRequest sent again after the failed follow")
				end
			end
		end
	end)
end

-- Guest: a complete run arrived (or the guest became free).
local function TryFollow()
	local p = state.pending
	if not p or state.following then return end
	if not Following() then
		state.pending = nil
		return
	end
	if state.map == nil then return end -- not on a map yet (loading)
	-- stage 2: not in the first 2 s of a map: its own start threads (e.g. the courtyard's
	-- UpdateWeaponKits) would run on the next map and stop the Lua update with a script
	-- crash (seen once: a late joiner followed 0.5 s after its save loaded)
	if state.mapAt and OnlineTimeMs() - state.mapAt < 2000 then return end
	-- 0.6.21: not under the region cutscene (at most 15 s)
	if state.biomeBusy and OnlineTimeMs() - state.biomeBusy < 15000 then return end
	StartFollow(p.meta, p.run)
end

local function OnRoomState(d, session)
	if session.role ~= "guest" or d.p ~= 1 then return end
	state.incoming = d
	state.offerAt = OnlineTimeMs()
	OnlineRunReset(SLOT)
	log("guest: RoomState from the host: map %s [%s], run %s, %s bytes", tostring(d.map), tostring(d.kind),
		tostring(d.id), tostring(d.size))
end

local function OnRunMessage(msgType, d, session)
	if session.role ~= "guest" or d.p ~= 1 then return end
	local st, err = OnlineRunReceive(SLOT, msgType, d)
	if not st then
		log("guest: %s rejected: %s", msgType, tostring(err))
		return
	end
	if st.state ~= "complete" then return end
	local meta = state.incoming
	if not meta or meta.id ~= st.id then
		log("guest: run %s complete but no RoomState for it (have %s): ignored", tostring(st.id),
			tostring(meta and meta.id))
		OnlineRunReset(SLOT)
		return
	end
	local run, decodeMs = OnlineRunTake(SLOT)
	if not run then
		log("guest: run %s could not be decoded: %s", tostring(st.id), tostring(decodeMs))
		return
	end
	state.incoming = nil
	log("guest: run %d received: %d bytes in %d ms after the RoomState, decoded in %.1f ms", st.id, st.size,
		OnlineTimeMs() - (state.offerAt or OnlineTimeMs()), decodeMs)
	if not Following() then
		log("guest: not following the host (session %s): run %d ignored", tostring(session.state), st.id)
		return
	end
	state.pending = { meta = meta, run = run }
	TryFollow()
end

local function OnRoomLeave(d, session)
	if session.role ~= "guest" or d.p ~= 1 then return end
	log("guest: the host leaves %s -> %s (%s)", tostring(state.map), tostring(d.map), tostring(d.kind))
	SyncRoom.ShowText(TEXT_LEAVING)
end

-- 0.6.21: the host's rule "Room rewards: only run growth" (Settings growthOnly). The game deals a room's reward
-- from one of two stores: "RunProgress" (boons, Poms, Centaur Hearts, hammers, obols, Hermes) and "MetaProgress"
-- (Darkness, gems, keys, nectar: nothing for this escape). With the rule on, the host's game deals from RunProgress
-- where it would have taken MetaProgress, and a trove (the Infernal Trove's switch) offers only obols or health.
-- Left as they are: a boss's own reward (its room forces its store), shops, fishing, Chaos, story rooms.
function SyncRoom.GrowthOnly()
	return IsHost() and Settings.Get("growthOnly") == 1
end

local TROVE_GROWTH = { Money = true, Health = true }
function SyncRoom.GrowthTroves()
	if type(EncounterSets) ~= "table" or type(EncounterSets.ChallengeOptions) ~= "table" or type(ObstacleData) ~= "table" then return end
	state.troveAll = state.troveAll or EncounterSets.ChallengeOptions
	if not SyncRoom.GrowthOnly() then
		EncounterSets.ChallengeOptions = state.troveAll
		return
	end
	local list = {}
	for _, name in ipairs(state.troveAll) do
		local data = ObstacleData[name]
		if data and TROVE_GROWTH[data.RewardType or "Money"] then list[#list + 1] = name end
	end
	if #list > 0 then EncounterSets.ChallengeOptions = list end
end

-- 0.6.21: the cutscene between two regions (the map of the Underworld with the way climbing to the next region,
-- the game's DoBiomePresentation in the leave presentation of a boss's reward room) ran on the host only: a guest
-- stood in the old room for those seconds and then loaded the next map. The host says when its own starts
-- ("BiomeMap"); a guest plays the game's same presentation (its run is the host's: the same regions), and its
-- follow to the next map waits until it is over.
local function OnBiomeMap(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not Following() or d.map ~= state.map then return end
	local room = CurrentRun and CurrentRun.CurrentRoom
	local hero = CurrentRun and CurrentRun.Hero
	if not (room and room.UseBiomeMap and hero and not hero.IsDead) or state.biomeBusy then return end
	if type(DoBiomePresentation) ~= "function" then return end
	state.biomeBusy = OnlineTimeMs()
	local map = state.map
	log("guest: the host's region cutscene (the Underworld map) starts: played here too")
	thread(function()
		local ok, err = pcall(function()
			state.biomeHud = true
			HideCombatUI("HadesOnlineBiome")
			FullScreenFadeOutAnimation(room.FadeOutAnimation)
			DoBiomePresentation()
		end)
		if state.map == map then
			log("guest: the region cutscene here: %s (%d ms)", ok and "done" or tostring(err), OnlineTimeMs() - (state.biomeBusy or OnlineTimeMs()))
		end
		state.biomeBusy = nil
		-- the screen is black now, as on the host: the next map follows. If it does not (the host dropped out in these
		-- seconds), the room comes back.
		wait(12.0)
		if state.map == map and state.biomeHud and not state.biomeBusy then
			state.biomeHud = nil
			log("guest: no next map 12 s after the region cutscene: the room is shown again")
			pcall(FullScreenFadeInAnimation)
			pcall(ShowCombatUI, "HadesOnlineBiome")
		end
	end)
end

local function OnGuestMapLoaded(map)
	if state.biomeHud then
		state.biomeHud = nil
		if type(CombatUI) == "table" and type(CombatUI.Hide) == "table" then CombatUI.Hide.HadesOnlineBiome = nil end
	end
	if state.biomeBusy then
		-- (the map changed under the region cutscene: its screen flag and its objects must not stay)
		state.biomeBusy = nil
		pcall(OnScreenClosed, "BiomePresentation")
		-- (its objects went with the old map: their ids are not destroyed here, a new object may have one of them)
		if type(ScreenAnchors) == "table" then
			ScreenAnchors.RunDepthDisplayAnchor, ScreenAnchors.BiomePresentation = nil, nil
		end
		log("guest: the region cutscene was still running at the map load: cleaned up")
	end
	local f = state.following
	state.following = nil
	if f then
		local hero = MainHero()
		if f.meta.map ~= map then
			log("guest: map %s loaded while following to %s", tostring(map), tostring(f.meta.map))
		end
		local after = HeroState(hero)
		local kept = after.weapon == f.before.weapon and after.traits == f.before.traits and after.max == f.before.max
		local verdict
		if f.meta.kind == "newrun" then
			verdict = " (new run: new hero)"
		elseif f.meta.kind == "death" then
			verdict = " (run over)"
		elseif kept and after.health == f.before.health then
			verdict = " (health, weapon, traits unchanged)"
		elseif kept and f.wasDown then
			verdict = " (weapon, traits unchanged; stood up from down)"
		elseif kept and (after.health or 0) > (f.before.health or 0) then
			verdict = string.format(" (weapon, traits unchanged; health +%s from this PC's own per-room heal)",
				tostring((after.health or 0) - (f.before.health or 0)))
		else
			verdict = " (CHANGED)"
		end
		log("guest: follow done: map %s room %s loaded %d ms after LoadMap; after: %s%s", tostring(map),
			tostring(CurrentRun and CurrentRun.CurrentRoom and CurrentRun.CurrentRoom.Name), OnlineTimeMs() - f.startMs,
			after.text, verdict)
		pcall(RemoveInputBlock, { Name = DOWNED_BLOCK })
		pcall(SetPlayerVulnerable, DOWNED_BLOCK)
		Hook("OnGuestMapLoaded", map)
		-- 0.6.6: seen once on a guest (3 games, Styx): GameState.ActiveMutators held a string, and every
		-- room start then failed in the game's breakable swaps (RoomManager.lua:3190) and its own shop.
		-- The game only ever puts tables there: anything else is logged and removed.
		if type(GameState) == "table" and type(GameState.ActiveMutators) == "table" then
			for k, v in pairs(GameState.ActiveMutators) do
				if type(v) ~= "table" then
					log("guest: GameState.ActiveMutators[%s] = %s (%s) is no mutator: removed", tostring(k), tostring(v), type(v))
					GameState.ActiveMutators[k] = nil
				end
			end
		end
		-- 0.6.8: this PC's hero as it comes into the room (= at the end of the room before), on disk: the host's
		-- save starts this room again after its game crashed. Taken once the room's start is over.
		thread(function()
			wait(2)
			if state.map ~= map then return end
			state.resumeAt = OnlineTimeMs()
			-- back into a room this PC had started before (the host still in it): that room's start stays
			local old = OnlineUnstash(RESUME_START)
			if type(old) == "table" and old.nonce ~= nil and old.nonce == state.roomNonce then
				log("guest: resume: back into room %s (#%s) mid-way: its room-start hero stays", tostring(old.room),
					tostring(old.rooms))
				return
			end
			local ok, saved = pcall(SaveResume, RESUME_START, "room start")
			if ok and saved then OnlineStash(RESUME_LATEST, nil) end
			if not ok then log("guest: resume save failed: %s", tostring(saved)) end
			state.resumeAt = OnlineTimeMs()
		end)
		-- 0.6.6: the room's entrance walks this PC's hero to the room's end point and gives the input
		-- back only once it is there (RoomEntranceHades: "WithinDistance<end point>"). Seen in the Hades
		-- fight: on the guests it never got there; they stood without input for the whole fight. A few
		-- seconds after the entrance should be over, the wait is ended (the hero stays where it is).
		local room = CurrentRun and CurrentRun.CurrentRoom
		local limit = ((room and room.IntroSequenceDuration) or 2) + 6
		-- (the end point is picked when the room's presentation starts, after this: read it then)
		thread(function()
			wait(limit)
			if state.map ~= map then return end
			local r = CurrentRun and CurrentRun.CurrentRoom
			local endPoint = r and r.HeroEndPoint
			local name = endPoint and ("WithinDistance" .. tostring(endPoint))
			if name and _eventListeners and _eventListeners[name] then
				log("guest: %s: the entrance walk did not reach end point %s in %.1f s: wait ended (input back)", tostring(map),
					tostring(endPoint), limit)
				pcall(notifyExistingWaiters, name)
			end
		end)
		return
	end
	-- a map this PC loaded itself (the host's save): ask for the host's room
	if state.loadedBySave then
		state.loadedBySave = false
		if Following() then
			-- 0.6.7: back into the escape this PC dropped out of (its hero stashed, the save's run has the same
			-- token): the host's room again although this map is the host's, so the follow gives it its own
			-- hero back (else it played the copy of the host's hero from the save)
			-- 0.6.8: or its hero kept on disk (its game crashed or was closed)
			local token = type(CurrentRun) == "table" and rawget(CurrentRun, "HadesOnlineRunToken") or nil
			local force = InRunRoom(map) and ResumeHint(token)
			state.resumeWanted = force and true or false
			Session():Send("RoomRequest", { map = map, force = force or nil }, true)
			log("guest: map %s loaded from the host's save: RoomRequest sent%s", tostring(map),
				force and " (forced: back in the escape it dropped out of, its own hero comes back with the follow)" or "")
		end
	end
end

---------------------------------------------------------------- guest: downed rule

-- 0.6.10: how a downed hero looks (this PC's own and the others' puppets). Until 0.6.9 the game's death
-- animation (ZagreusDeadStartBlood): Zagreus sinks into the blood pool and is gone, so a downed player
-- was invisible (only its name was left). Now he clutches his wound and kneels, and stays kneeling (the
-- surface's injured animations, E_Story01). Their videos are loaded with the surface only: each run room
-- of an online session loads them too (PreLoadBinks), so they are there when somebody goes down.
local DOWN_ANIM = "ZagreusInjured_IdleToSickKneeling" -- -> SickStanding_ToKneeling -> SickKneeling_Loop
local DOWN_BINKS = { "ZagreusInjured_IdleToSick_Bink", "ZagreusInjured_SickStandingSet_Bink" }
function SyncRoom.PreloadDownAnim()
	local ok, err = pcall(PreLoadBinks, { Names = DOWN_BINKS })
	if not ok then log("downed animation: PreLoadBinks failed: %s", tostring(err)) end
	return ok
end
function SyncRoom.PlayDownAnim(objectId)
	if not objectId then return end
	pcall(SetAnimation, { Name = DOWN_ANIM, DestinationId = objectId })
end

local function GoDown(hero, triggerArgs)
	state.downed = true
	state.downTriggerArgs = triggerArgs
	state.downSince = OnlineTimeMs()
	hero.IsDead = true
	hero.Health = 0
	pcall(AddInputBlock, { Name = DOWNED_BLOCK })
	pcall(SetPlayerInvulnerable, DOWNED_BLOCK)
	SyncRoom.PlayDownAnim(hero.ObjectId)
	log("%s: the local hero went DOWN on %s (no input, invulnerable, HeroSnap dead); it stands up with 50%% "
		.. "health at the encounter end or on the next map%s", RoleText(), tostring(state.map),
		Session().role == "host" and "; the run ends when every player is down" or "")
end

-- Host: is another player in this room up? (SyncEnemy sets SyncRoom.RemoteUp.)
local function AnyRemoteUp()
	if type(SyncRoom.RemoteUp) ~= "function" then return false end
	local ok, up = pcall(SyncRoom.RemoteUp, state.map)
	if ok and up == true then return true end
	-- 0.6.6: right after the host's map change the guests' snapshots still name the previous map
	-- while they follow (run transfer, then their LoadMap): up there counts for 20 s
	if state.prevMap and OnlineTimeMs() - (state.mapAt or 0) < 20000 then
		ok, up = pcall(SyncRoom.RemoteUp, state.prevMap)
		return ok and up == true
	end
	return false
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

local function GuestGate(name, what)
	Wrap(name, function(base, ...)
		if Following() then
			Blocked(what or name)
			return
		end
		return base(...)
	end)
end

-- Guest: the encounter is the host's.
local function EncounterGate(name)
	Wrap(name, function(base, ...)
		-- 0.6.0: a guest's own copy of a per-player room reward (SyncParty) passes
		local args = select(2, ...)
		local ownCopy = name == "SpawnRoomReward" and type(args) == "table" and args.HadesOnlineOwnCopy
		if Following() and InRunRoom() and not ownCopy then
			state.gated[name] = (state.gated[name] or 0) + 1
			if state.gated[name] <= 3 then
				log("guest: %s skipped on %s (the encounter runs on the host; #%d)", name, tostring(state.map),
					state.gated[name])
			end
			return
		end
		return base(...)
	end)
end

local function Install(why)
	if state.installed then return end
	state.installed = true
	-- host: what kind of map change the next LoadMap is
	Wrap("StartOver", function(base, ...)
		if Following() then Blocked("StartOver (run start)") return end
		if IsHost() then
			state.pendingKind = "newrun"
			SendRoomLeave("newrun", nil)
		end
		return base(...)
	end)
	-- 0.6.11: an NPC leaves after its dialogue (the game's ExitNPCPresentation: Cerberus in the Styx hub D_Hub
	-- after the satyr sack, ...): it deletes what stood in the way and moves the NPC off. The dialogue is the
	-- host's only, so on a guest Cerberus and the block in front of the boss door stayed: the guest could not
	-- reach that door. The host sends what moved; a guest does the same without the fade (it is playing).
	Wrap("ExitNPCPresentation", function(base, source, args, ...)
		if IsHost() and GuestCount() > 0 and InRunRoom() and type(args) == "table" then
			local obj = args.ObjectId or (type(source) == "table" and source.ObjectId) or nil
			Session():Send("NPCExit", { map = state.map, o = obj, alt = args.AltObjectId, to = args.TeleportToId,
				del = args.DeleteId, txt = args.EndUnlockText }, true)
			log("host: an NPC leaves (object %s to %s, %s deleted): NPCExit sent to the guests", tostring(obj),
				tostring(args.TeleportToId), tostring(args.DeleteId))
		end
		return base(source, args, ...)
	end)
	Wrap("HandleDeath", function(base, ...)
		state.pendingKind = "death"
		-- 0.6.10: everybody is down: the guests play the game's death presentation too (before, they saw the
		-- room until the host's death took them home). Not for the scripted end of an escape (the surface).
		if IsHost() and GuestCount() > 0 and InRunRoom() and (not state.scriptedDeath or state.outro) then
			Session():Send("RunDeath", { map = state.map }, true)
			log("host: the death presentation starts: RunDeath sent to the guests")
		end
		return base(...)
	end)
	-- 0.6.8: the new escape's token before the game saves it (StartOver saves before its LoadMap): a guest
	-- that comes back while the host is still in the first room finds it in the save
	Wrap("StartNewRun", function(base, ...)
		local run = base(...)
		if IsHost() then
			local ok, rt = pcall(RunToken)
			log("host: new escape: run token %s", ok and tostring(rt) or ("FAILED: " .. tostring(rt)))
		end
		return run
	end)
	-- 0.6.21: the rule "only run growth" (see SyncRoom.GrowthOnly)
	Wrap("ChooseNextRewardStore", function(base, run, ...)
		local store = base(run, ...)
		if store == "MetaProgress" and SyncRoom.GrowthOnly() then
			store = "RunProgress"
			if type(run) == "table" then run.NextRewardStoreName = store end
			log("host: only run growth: the next rooms' reward store is RunProgress (the game chose MetaProgress)")
		end
		return store
	end)
	Wrap("ChooseRoomReward", function(base, run, room, storeName, ...)
		if storeName == "MetaProgress" and type(room) == "table" and room.ForcedRewardStore ~= "MetaProgress"
			and SyncRoom.GrowthOnly() then
			storeName = "RunProgress"
			if room.RewardStoreName == "MetaProgress" then room.RewardStoreName = storeName end
			if type(run) == "table" and run.NextRewardStoreName == "MetaProgress" then run.NextRewardStoreName = storeName end
			local reward = base(run, room, storeName, ...)
			log("host: only run growth: room %s gets %s (RunProgress in place of MetaProgress)", tostring(room.Name), tostring(reward))
			return reward
		end
		return base(run, room, storeName, ...)
	end)
	Wrap("HandleSecretSpawns", function(base, ...)
		local ok, err = pcall(SyncRoom.GrowthTroves)
		if not ok then log("only run growth: troves: %s", tostring(err)) end
		return base(...)
	end)
	-- 0.6.21: the region cutscene (see OnBiomeMap)
	Wrap("DoBiomePresentation", function(base, ...)
		local room = CurrentRun and CurrentRun.CurrentRoom
		if IsHost() and GuestCount() > 0 and room and room.UseBiomeMap and CurrentRun.Hero and not CurrentRun.Hero.IsDead then
			Session():Send("BiomeMap", { map = state.map }, true)
			log("host: the region cutscene starts (%s): told to the guests", tostring(state.map))
		end
		return base(...)
	end)
	Wrap("LeaveRoom", function(base, currentRun, door, ...)
		if Following() then Blocked("LeaveRoom") return end
		if IsHost() then
			state.pendingKind = "room"
			SendRoomLeave("room", door and door.Room and door.Room.Name)
		end
		return base(currentRun, door, ...)
	end)
	Wrap("DeathAreaSwitchRoom", function(base, source, args, ...)
		if Following() then Blocked("House door to " .. tostring(args and args.Name)) return end
		if IsHost() then
			state.pendingKind = "house"
			SendRoomLeave("house", args and args.Name)
		end
		return base(source, args, ...)
	end)
	Wrap("LoadMap", function(base, args, ...)
		if Session().role == "host" then
			Hook("OnHostLoadMap", args and args.Name)
			if state.downed then
				local hero = MainHero()
				if hero then StandUp(hero, "LoadMap " .. tostring(args and args.Name)) end
			end
		end
		local ok, err = pcall(CaptureForLoadMap, args)
		if not ok then log("host: capture error: %s", tostring(err)) end
		return base(args, ...)
	end)
	-- guest: no map change of its own
	-- 0.6.17: see RestartHeroLoops
	for _, name in ipairs(HERO_LOOPS) do
		Wrap(name, function(base, ...)
			if HeroContext.GetCurrentHeroContext() ~= MainHero() then return base(...) end
			local rec = heroLoops[name]
			if not rec or rec.map ~= state.map then
				rec = { map = state.map, live = 0 }
				heroLoops[name] = rec
			end
			rec.args, rec.n = { ... }, select("#", ...)
			rec.live = rec.live + 1
			base(...)
			rec.live = rec.live - 1
		end)
	end
	GuestGate("AttemptUseDoor", "exit door")
	GuestGate("UseEscapeDoor", "courtyard window (run start)")
	GuestGate("LeaveRoomWithNoDoor", "LeaveRoomWithNoDoor")
	-- guest: the encounter is the host's
	EncounterGate("StartEncounter")
	-- stage 2: the pots / breakables of the room are each PC's own (the enemies are mirrors)
	Wrap("SetupPreActivatedEnemies", function(base, currentRun, ...)
		if Following() and InRunRoom() then
			local n = 0
			for enemyName, enemyData in pairs(type(EnemyData) == "table" and EnemyData or {}) do
				if LocalThing(enemyName, enemyData) then
					for _, id in pairs(GetIdsByType({ Name = enemyName }) or {}) do
						local e = DeepCopyTable(enemyData)
						e.ObjectId = id
						local ok, err = pcall(SetupEnemyObject, e, currentRun)
						if ok then n = n + 1 else log("guest: breakable %s %s: %s", enemyName, tostring(id), tostring(err)) end
					end
				end
			end
			state.gated.SetupPreActivatedEnemies = (state.gated.SetupPreActivatedEnemies or 0) + 1
			log("guest: SetupPreActivatedEnemies on %s: %d pot(s) / trap(s) set up on this PC; the enemies are the host's",
				tostring(state.map), n)
			return
		end
		return base(currentRun, ...)
	end)
	EncounterGate("HandleSecretSpawns")
	EncounterGate("DoUnlockRoomExits")
	EncounterGate("UnlockRoomExits")
	-- rewards are the host's in M2 (RoomOpening's start reward would also wait for its pickup)
	EncounterGate("SpawnRoomReward")
	Wrap("SetupEnemyObject", function(base, newEnemy, currentRun, args, ...)
		if Following() and InRunRoom() and type(newEnemy) == "table" and not SyncRoom.mirrorSetup
			and not LocalThing(newEnemy.Name, newEnemy) then
			state.gated.SetupEnemyObject = (state.gated.SetupEnemyObject or 0) + 1
			local id = newEnemy.ObjectId
			if type(id) == "number" and id < 1000000 then
				-- a unit of the map itself (a boss, the pre-placed enemies of a room): the host's
				-- EnemySpawn names the same ObjectId and its mirror takes this very unit. Until
				-- 0.6.0 it was destroyed here, so the mirror of a boss was a unit that no longer
				-- existed: the guest saw no boss at all, only the sisters' figures standing. Now it
				-- is left alone; if no mirror has taken it 6 s later it goes.
				local map = state.map
				log("guest: enemy %s (%s) set up on %s although the encounter is the host's: a unit of the map, kept for "
					.. "the host's mirror (#%d)", tostring(newEnemy.Name), tostring(id), tostring(map), state.gated.SetupEnemyObject)
				thread(function()
					wait(6)
					if state.map ~= map then return end
					local e = ActiveEnemies and ActiveEnemies[id]
					if e and e.HadesOnlineMirror then return end
					log("guest: unit %s %s on %s: the host has no such enemy: destroyed", tostring(id),
						tostring(newEnemy.Name), tostring(map))
					pcall(Destroy, { Id = id })
				end)
				return
			end
			log("guest: enemy %s (%s) set up on %s although the encounter is the host's: destroyed (#%d)",
				tostring(newEnemy.Name), tostring(id), tostring(state.map), state.gated.SetupEnemyObject)
			if id then pcall(Destroy, { Id = id }) end
			return
		end
		Hook("BeginSetup", newEnemy)
		local results = { pcall(base, newEnemy, currentRun, args, ...) }
		Hook("EndSetup")
		if not results[1] then error(results[2], 0) end
		pcall(ScaleEnemyHealth, newEnemy)
		if IsHost() then Hook("OnHostEnemySetup", newEnemy, args) end
		return table.unpack(results, 2)
	end)
	-- downed rule (outermost wrapper: the fork's KillHero hook is not run). Guest:
	-- always in a run room. Host (stage 2): while another player is up.
	Wrap("KillHero", function(base, victim, triggerArgs, ...)
		local hero = MainHero()
		if victim ~= nil and victim == hero and InRunRoom() and not state.downed and not state.scriptedDeath then
			if Following() or (IsHost() and AnyRemoteUp()) then
				GoDown(hero, triggerArgs)
				return
			end
		end
		return base(victim, triggerArgs, ...)
	end)
	-- 0.6.6: the surface (E_Story01): Persephone's last line kills the hero on purpose (the shipped end
	-- of an escape, SurfaceKillHero -> KillHero). On the host never the downed rule (it lay there for
	-- good); a guest's own copy does nothing (the host's death takes every guest home).
	Wrap("SurfaceKillHero", function(base, source, args, ...)
		if Following() then
			log("guest: SurfaceKillHero skipped (the host's ends the escape for everybody)")
			return
		end
		state.scriptedDeath = true
		log("%s: SurfaceKillHero: the shipped end of the escape (no downed rule)", RoleText())
		return base(source, args, ...)
	end)
	-- 0.6.16: after the true ending (TextLinesRecord Ending01) the final boss's door does not lead to the
	-- surface: the game shows an outro text and then kills the hero on purpose (CheckRunEndPresentation ->
	-- EndEarlyAccessPresentation -> Kill). The host's hero went "down" instead (the others were up), stood up
	-- again, and the party was stuck in the boss room for good (seen 2026-12-19). Now it is the escape's
	-- shipped end: no downed rule; the guests see the same outro (RunOutro) and the same death (RunDeath),
	-- and go home with the host.
	Wrap("EndEarlyAccessPresentation", function(base, ...)
		if Following() then
			log("guest: EndEarlyAccessPresentation skipped (the host's ends the escape for everybody)")
			return
		end
		if IsHost() then
			state.scriptedDeath = true
			state.outro = true
			log("host: the escape ends at the final boss's door (outro, then the hero's scripted death): no downed rule")
		end
		return base(...)
	end)
	Wrap("RunInterstitialPresentation", function(base, data, ...)
		if state.outro and IsHost() and GuestCount() > 0 and InRunRoom() and type(data) == "table" and data.Header then
			Session():Send("RunOutro", { map = state.map, hd = data.Header }, true)
			log("host: the outro %s starts: RunOutro sent to the guests", tostring(data.Header))
		end
		return base(data, ...)
	end)
	-- 0.6.6: the downed host keeps IsDead (the enemies, the HUD, the vote read it), but the game also
	-- reads it as "the run is over": its encounter stopped spawning waves (GetRemainingSpawns 0) and
	-- the combat timers stopped (IsCombatEncounterActive). Both see a living hero while it is down.
	local function AsUp(base, currentRun, ...)
		local hero = currentRun and currentRun.Hero
		if state.downed and IsHost() and hero and hero.IsDead and hero == MainHero() then
			hero.IsDead = false
			local r = { pcall(base, currentRun, ...) }
			hero.IsDead = true
			if not r[1] then error(r[2], 0) end
			return table.unpack(r, 2)
		end
		return base(currentRun, ...)
	end
	Wrap("GetRemainingSpawns", AsUp)
	Wrap("IsCombatEncounterActive", AsUp)
	-- 0.6.0: boss rooms on the guest. The boss is the host's: its mirror is made when
	-- the host's EnemySpawn arrives (after the map load), so the room-start events that
	-- index the boss table found nothing (RoomPresentation.lua:5316 "attempt to index
	-- local 'boss'"), and the error ended the guest's StartRoom early (no room art, no
	-- entrance presentation, the "StartRoom" input block left on). BossIntro would also
	-- start the boss's AI on the mirror (SetupBoss -> SetupAI).
	-- The figures of the boss's sisters are shown only for the sisters the host rolled
	-- (SelectHarpySupportAIs: none without the Extreme Measures pact). Until 0.6.0 the
	-- guest activated every figure of the room, so a guest saw two extra Furies standing
	-- in every Fury fight. The host's list comes with the boss's EnemySpawn (SyncEnemy),
	-- so the figures are activated when the boss mirror is made (SyncRoom.OnBossMirror).
	Wrap("MultiFuryActivations", function(base, eventSource, args, ...)
		if Following() and InRunRoom() and type(args) == "table" and not (ActiveEnemies and ActiveEnemies[args.BossId]) then
			state.furyPending = { map = state.map, bossId = args.BossId, ids = args.ObstacleIds or {} }
			log("guest: MultiFuryActivations on %s: boss %s is the host's (no mirror yet): the sisters' figures wait "
				.. "for the host's list", tostring(state.map), tostring(args.BossId))
			return
		end
		return base(eventSource, args, ...)
	end)
	Wrap("MultiFuryIntro", function(base, eventSource, args, ...)
		if Following() and InRunRoom() and type(args) == "table" then
			local boss = ActiveEnemies and ActiveEnemies[args.BossId]
			if not boss or type(boss.SupportAINames) ~= "table" then
				log("guest: MultiFuryIntro on %s skipped (boss %s: %s)", tostring(state.map), tostring(args.BossId),
					boss and "no support names on the mirror" or "no mirror yet")
				return
			end
		end
		return base(eventSource, args, ...)
	end)
	Wrap("BossIntro", function(base, eventSource, args, ...)
		if not (Following() and InRunRoom() and type(args) == "table") then return base(eventSource, args, ...) end
		-- guest: wait (up to 6 s) for the mirrors of the boss(es), then the health bar;
		-- no dialogue of its own: the host sends the set its boss speaks (SyncEnemy BossText, shown
		-- here too and closed with the host's) and no AI (the host's boss drives the mirror)
		local ids = args.SetupBossIds or args.ProcessTextLinesIds or {}
		local waited = 0
		local function AllThere()
			for _, id in ipairs(ids) do
				if not (ActiveEnemies and ActiveEnemies[id]) then return false end
			end
			return true
		end
		while not AllThere() and waited < 6 do
			wait(0.2, RoomThreadName)
			waited = waited + 0.2
		end
		local bars = 0
		for _, id in ipairs(ids) do
			local boss = ActiveEnemies and ActiveEnemies[id]
			if boss then
				local ok, err = pcall(CreateBossHealthBar, boss)
				if ok then bars = bars + 1 else log("guest: boss health bar for %s failed: %s", tostring(id), tostring(err)) end
				if CurrentRun and CurrentRun.CurrentRoom then CurrentRun.CurrentRoom.BossId = id end
			end
		end
		if not args.SkipBossMusic then pcall(StartBossRoomMusic) end
		-- as the game's BossIntro ends: the camera follows this PC's hero again (the boss room's
		-- entrance leaves it free; without this the guest's camera stood still for the whole fight)
		local hero = CurrentRun and CurrentRun.Hero
		if hero and hero.ObjectId then
			pcall(LockCamera, { Id = hero.ObjectId, Duration = args.DurationOut or 1.25, EaseIn = 0.04, EaseOut = 0.275 })
		end
		if args.DelayedStart then pcall(StartEncounterEffects, CurrentRun) end
		log("guest: BossIntro on %s: %d boss health bar(s) after %.1f s (boss ids %s); intro dialogue from the host (BossText), boss AI the "
			.. "host's", tostring(state.map), bars, waited, table.concat(ids, ","))
	end)
	-- 0.6.6: the room's entrance (start and end point). The host's choice goes to the guests (RoomStart);
	-- a guest comes in at the same place. Before, it picked its own from the map: in a biome's first
	-- room it stood at the far end (the fountain), and in the Hades fight its entrance walk never
	-- ended (no input for the whole fight).
	Wrap("GatherRoomPresentationObjects", function(base, currentRun, currentRoom, ...)
		local hs = state.hostStart
		local used = false
		local fid = state.following and state.following.meta and state.following.meta.id
		if Following() and type(currentRoom) == "table" and hs and hs.room == currentRoom.Name and hs.s and hs.e
			and (hs.id == nil or fid == nil or hs.id == fid) then
			NextHeroStartPoint, NextHeroEndPoint = hs.s, hs.e
			used = true
		end
		local r = { base(currentRun, currentRoom, ...) }
		if IsHost() and GuestCount() > 0 and type(currentRoom) == "table" and InRunRoom() and currentRoom.HeroStartPoint then
			Session():Send("RoomStart", { room = currentRoom.Name, s = currentRoom.HeroStartPoint, e = currentRoom.HeroEndPoint,
				id = state.capture and state.capture.room == currentRoom.Name and state.capture.id or nil }, true)
			log("host: %s: hero start %s, end %s (sent to the guests)", tostring(currentRoom.Name),
				tostring(currentRoom.HeroStartPoint), tostring(currentRoom.HeroEndPoint))
		elseif Following() and type(currentRoom) == "table" then
			log("guest: %s: hero start %s, end %s (%s)", tostring(currentRoom.Name), tostring(currentRoom.HeroStartPoint),
				tostring(currentRoom.HeroEndPoint), used and "the host's" or (hs and ("host's is for " .. tostring(hs.room)) or "no host's yet"))
		end
		return table.unpack(r)
	end)
	-- the seed each room start really used (both PCs; compare host and guest)
	Wrap("RandomInit", function(base, rngId, ...)
		local rng = base(rngId, ...)
		if (rngId == nil or rngId == 1) and type(rng) == "table" and rng.seed ~= state.lastSeedLogged then
			state.lastSeedLogged = rng.seed
			log("RandomInit: room start seed %s (%s, map %s)", tostring(rng.seed), RoleText(), tostring(state.map))
		end
		return rng
	end)
	log("installed (%s): host capture at LoadMap, guest gates and encounter gates; enemy health +%d%% per extra "
		.. "player on the host", why, math.floor(HEALTH_PER_PLAYER * 100 + 0.5))
	Hook("Install")
end

-- Host: its hero is down and nobody else is up any more: the shipped death flow.
local function CheckAllDown()
	if not state.downed or Session().role ~= "host" then return end
	if state.atMainMenu or not InRunRoom() then return end
	if OnlineTimeMs() - (state.downSince or 0) < 500 then return end
	if AnyRemoteUp() then return end
	local hero = MainHero()
	if not hero then return end
	log("host: every player is down: the shipped death flow (the run is over for everybody)")
	local triggerArgs = state.downTriggerArgs or {}
	state.downed = false
	state.downTriggerArgs = nil
	pcall(RemoveInputBlock, { Name = DOWNED_BLOCK })
	pcall(SetPlayerVulnerable, DOWNED_BLOCK)
	hero.Health = 0
	thread(function() KillHero(hero, triggerArgs) end)
end

---------------------------------------------------------------- 0.6.0: the host goes away

-- Every way the host can go away while this guest plays: the host's "HostMenu"
-- message (it went back to its main menu: Give Up, Quit, or its save unloaded), its
-- heartbeat saying it is not in a game, its hero snapshots stopping while the
-- connection still stands, or the session ending (the host quit the game: Bye, or
-- the connection broke). The guest shows a text, then goes back to the main menu,
-- where the Online page opens: still connected -> waiting for the host's next save
-- (as before the host pressed "Start game"); session over -> the session's text.
SyncRoom.HOST_SNAP_SILENCE_MS = 10000
SyncRoom.HOST_NOT_IN_GAME_MS = 1500
SyncRoom.HOST_GONE_MENU_DELAY_S = 3

local HOST_GONE_STASH = "HadesOnline.HostGone"

local function InGame()
	return state.map ~= nil and not state.atMainMenu
end

function SyncRoom.HostGone(why, text)
	local s = Session()
	if s.role ~= "guest" or s.offlineTest or state.hostGone or not InGame() then return false end
	state.hostGone = { why = why, at = OnlineTimeMs() }
	text = text or "The host left the game."
	log("guest: the host went away (%s) on %s: \"%s\" on screen, back to the main menu in %d s", why, tostring(state.map),
		text, SyncRoom.HOST_GONE_MENU_DELAY_S)
	-- "Overlay": above the HUD, menus and full-screen presentations (the room-start portrait hid a Combat_UI text)
	SyncRoom.ShowText(text .. "\nBack to the main menu...", (SyncRoom.HOST_GONE_MENU_DELAY_S + 5) * 1000, "Overlay")
	OnlineStash(HOST_GONE_STASH, { text = text, why = why, connected = s:IsConnected() })
	-- 0.6.7: this PC's hero, kept natively until it joins the same escape again (a dropped connection)
	if InRunRoom() and state.runToken then
		local hero = MainHero()
		local snap = ResumeInfo()
		snap.hero, snap.at = hero, OnlineTimeMs()
		local ok, err = pcall(OnlineStash, MY_HERO_STASH, snap)
		log("guest: own hero kept for a return into run %s: %s", tostring(state.runToken), ok and "ok" or tostring(err))
	end
	-- the game keeps running in the background / minimised until it is back at the main
	-- menu (a session that just ended would otherwise pause it before the text and the return)
	if type(OnlineBackgroundRun) == "function" then OnlineBackgroundRun(true, "the host went away: until the main menu") end
	if Online.SaveShare.GuestHostLeft then Online.SaveShare.GuestHostLeft(text) end
	state.pending, state.incoming = nil, nil
	thread(function()
		wait(SyncRoom.HOST_GONE_MENU_DELAY_S)
		local ok = type(OnlineReturnToMainMenu) == "function" and OnlineReturnToMainMenu("guest: " .. why)
		log("guest: back to the main menu (%s): %s", why, ok and "requested from the engine" or "NOT available")
	end)
	return true
end

local function HostGoneTick()
	local s = Session()
	if s.role ~= "guest" or s.offlineTest or state.hostGone or not InGame() then return end
	if not s:IsConnected() then return end -- Lost / Error: OnSessionGone below
	if state.following or state.pending then return end
	local t = OnlineTimeMs()
	if s.hostInGame == false and s.hostInGameAt and t - s.hostInGameAt < 3000 then
		state.notInGameSince = state.notInGameSince or t
		if t - state.notInGameSince >= SyncRoom.HOST_NOT_IN_GAME_MS then
			SyncRoom.HostGone("the host's heartbeat says it is not in a game")
			return
		end
	else
		state.notInGameSince = nil
	end
	-- hero snapshots stopped while the connection stands and the host's loop runs
	if s.peerStalled or not state.mapAt or t - state.mapAt < SyncRoom.HOST_SNAP_SILENCE_MS then return end
	local ps = SyncRoom.HostSnapAt and SyncRoom.HostSnapAt()
	local since = math.max(ps or 0, state.mapAt)
	if t - since > SyncRoom.HOST_SNAP_SILENCE_MS then
		SyncRoom.HostGone(string.format("no hero snapshot from the host for %d s while connected", math.floor((t - since) / 1000)))
	end
end

-- Session state changes (Online.OnSessionState chain, set in Init).
local function OnSessionGone(session, old, new)
	if session.role ~= "guest" or old ~= "Connected" then return end
	if new ~= "Lost" and new ~= "Error" then return end
	local err = tostring(session.error or "")
	local text = (err:find("peer left", 1, true) or err:find("Bye", 1, true)) and "The host left the game."
		or "The connection to the host was lost."
	SyncRoom.HostGone("session " .. tostring(old) .. " -> " .. tostring(new) .. " (" .. err .. ")", text)
end

---------------------------------------------------------------- tick, init

function SyncRoom.Tick()
	local okG, errG = pcall(HostGoneTick)
	if not okG then log("host-gone check failed: %s", tostring(errG)) end
	if state.textId and OnlineTimeMs() > state.textUntil then HideText() end
	local following = Following()
	-- 0.6.8: this PC's hero on disk now and then (its game may crash or be closed)
	if following and state.resumeAt and OnlineTimeMs() - state.resumeAt >= SyncRoom.RESUME_EVERY_MS then
		state.resumeAt = OnlineTimeMs()
		local ok, err = pcall(SaveResume, RESUME_LATEST, "every " .. math.floor(SyncRoom.RESUME_EVERY_MS / 1000) .. " s")
		if not ok then log("guest: resume save failed: %s", tostring(err)) end
	end
	if type(OnlineGiveUpGate) == "function" and following ~= state.giveUpGate then
		state.giveUpGate = following
		OnlineGiveUpGate(following)
	end
	if following and type(OnlineGiveUpGate) == "function" then
		local n = OnlineGiveUpGate()
		if n ~= (state.giveUpSeen or 0) then
			state.giveUpSeen = n
			SyncRoom.ShowText(TEXT_BLOCKED)
		end
	end
	if state.pending then TryFollow() end
	-- 0.6.6: down outside a fight (a trap, magma or a late projectile after the encounter end, before it
	-- started, a room without one): nothing stood the hero up before the next map, and a downed host
	-- cannot take its reward (its exits stay shut): up after 3 s
	if state.downed and InRunRoom() and OnlineTimeMs() - (state.downSince or 0) > 3000 then
		local room = CurrentRun and CurrentRun.CurrentRoom
		local enc = room and room.Encounter
		local fight = enc and enc.InProgress and not enc.Completed and enc.EncounterType ~= "NonCombat"
		local ch = room and room.StartedChallengeEncounter and room.ChallengeEncounter
		if not fight and not (ch and not ch.Completed) then SyncRoom.StandUpIfDown("down outside a fight") end
	end
	if state.downed and Session().role == "host" then
		local ok, err = pcall(CheckAllDown)
		if not ok then log("all-down check failed: %s", tostring(err)) end
	end
end

-- 0.6.10: guest: every player is down and the host's game plays its death: the same presentation here (the
-- game's DeathPresentation: the black-out, "there is no escape", Zagreus' fullscreen death, the stinger).
-- The killer is an invisible stand-in at this PC's hero (the presentation fades and moves its killer).
-- The host's LoadMap to the House follows as before ("death" follow).
local function OnRunDeath(d, session)
	if session.role ~= "guest" or d.p ~= 1 then return end
	if not Following() or not InRunRoom() or d.map ~= state.map or state.runDeath == state.map then
		log("guest: RunDeath for %s ignored (map %s, following %s)", tostring(d.map), tostring(state.map), tostring(Following()))
		return
	end
	state.runDeath = state.map
	local hero = MainHero()
	if not hero or not hero.ObjectId then return end
	thread(function()
		local okK, killerId = pcall(SpawnObstacle, { Name = "InvisibleTarget", DestinationId = hero.ObjectId })
		local killer = { Name = "HadesOnlineRunDeath", ObjectId = okK and killerId or nil }
		hero.IsDead = true
		log("guest: every player is down: the game's death presentation here too")
		local ok, err = pcall(DeathPresentation, CurrentRun, killer, nil)
		if not ok then
			log("guest: death presentation failed: %s", tostring(err))
			pcall(RemoveInputBlock, { Name = "DeathPresentation" })
			pcall(RemoveSimSpeedChange, "Death", { LerpTime = 0 })
		end
	end)
end

-- 0.6.16: guest: the host's escape ends at the final boss's door with the game's outro text: the same here
-- (the game's RunInterstitialPresentation with the host's pick). The host's death (RunDeath) and its way home
-- follow as after a wipe.
local function OnRunOutro(d, session)
	if session.role ~= "guest" or d.p ~= 1 then return end
	if not Following() or not InRunRoom() or d.map ~= state.map or state.runOutro == state.map then
		log("guest: RunOutro for %s ignored (map %s, following %s)", tostring(d.map), tostring(state.map), tostring(Following()))
		return
	end
	state.runOutro = state.map
	local data = nil
	for _, o in pairs(GameOutroData or {}) do
		if type(o) == "table" and o.Header == d.hd then data = o end
	end
	HideText()
	thread(function()
		log("guest: the host's escape ends: outro %s here too (%s)", tostring(d.hd), data and "found" or "not in GameOutroData: a black screen")
		pcall(SetPlayerInvulnerable, "HadesOnlineOutro")
		pcall(FadeOut, { Duration = 0.375, Color = Color.Black })
		local ok, err = true, nil
		if data then
			ok, err = pcall(RunInterstitialPresentation, data)
		else
			wait(12)
		end
		if not ok then
			log("guest: outro failed: %s", tostring(err))
			pcall(RemoveInputBlock, { Name = "ShowingInterstitial" })
			pcall(UnblockCombatUI, "ShowingInterstitial")
		end
		wait(0.65)
		pcall(SetPlayerVulnerable, "HadesOnlineOutro")
		pcall(FadeIn, { Duration = 0.5 })
	end)
end

-- 0.6.11: guest: an NPC of the host's room left (ExitNPCPresentation on the host): the same objects here
local function OnNPCExit(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not Following() then return end
	if d.map ~= state.map then
		log("guest: NPCExit for %s ignored (this PC is on %s)", tostring(d.map), tostring(state.map))
		return
	end
	local ok, err = pcall(function()
		if d.del then Destroy({ Id = d.del }) end
		if d.to then
			if d.o then Teleport({ Id = d.o, DestinationId = d.to }) end
			if d.alt then Teleport({ Id = d.alt, DestinationId = d.to }) end
		end
	end)
	log("guest: an NPC of the host's room left: object %s to %s, %s deleted: %s", tostring(d.o), tostring(d.to),
		tostring(d.del), ok and "done" or tostring(err))
	if ok and type(d.txt) == "string" and type(DisplayUnlockText) == "function" then
		thread(DisplayUnlockText, { TitleText = d.txt .. "_Title", SubtitleText = d.txt .. "_Subtitle",
			AnimationName = "LocationTextBGGeneric", AnimationOutName = "LocationTextBGGenericOut", Delay = 0.3 })
	end
end

function SyncRoom.Init()
	Online.Handlers.RunDeath = OnRunDeath
	Online.Handlers.RunOutro = OnRunOutro
	Online.Handlers.NPCExit = OnNPCExit
	Online.Handlers.RoomState = OnRoomState
	Online.Handlers.RunOffer = function(d, session) OnRunMessage("RunOffer", d, session) end
	Online.Handlers.RunChunk = function(d, session) OnRunMessage("RunChunk", d, session) end
	Online.Handlers.RoomLeave = OnRoomLeave
	Online.Handlers.BiomeMap = OnBiomeMap
	Online.Handlers.RoomRequest = OnRoomRequest
	Online.Handlers.RoomStart = function(d, session)
		if session.role ~= "guest" or d.p ~= 1 or type(d.room) ~= "string" then return end
		state.hostStart = { room = d.room, s = tonumber(d.s), e = tonumber(d.e), id = tonumber(d.id) }
	end
	-- 0.6.0: the host went back to its main menu
	Online.Handlers.HostMenu = function(d, session)
		if session.role ~= "guest" or d.p ~= 1 then return end
		log("guest: HostMenu from the host (%s)", tostring(d.why))
		if not SyncRoom.HostGone("the host went back to its main menu (" .. tostring(d.why) .. ")") then
			log("guest: HostMenu while not in a game (map %s, at main menu %s): nothing to leave", tostring(state.map),
				tostring(state.atMainMenu))
		end
	end
	local previousState = Online.OnSessionState
	Online.OnSessionState = function(session, old, new)
		if previousState then previousState(session, old, new) end
		local ok, err = pcall(OnSessionGone, session, old, new)
		if not ok then log("session-gone check failed: %s", tostring(err)) end
	end
	Online.Deferred.WhenDefined("room sync: main menu", { "OnMenuOpened" }, function()
		OnMenuOpened {
			"MainMenuScreen",
			function(triggerArgs)
				state.atMainMenu = true
				state.map = nil
				state.pending, state.incoming, state.following = nil, nil, nil
				-- 0.6.8: a host that loads its save again starts the room again: a new room nonce for it
				state.capture = nil
				state.resumeWanted, state.resumeAt = false, nil
				-- dev "rejoin=1" (one-PC tests, windows in the background): a game at the main menu pauses
				-- from this frame on; kept running so it can join again by itself (Menu.lua)
				local dd = state.hostGone and type(OnlineFlag) == "function" and OnlineFlag("devdown")
				if dd and dd:find("rejoin=1") and type(OnlineBackgroundRun) == "function" then
					Online.devKeepRunning = true
					OnlineBackgroundRun(true, "dev rejoin")
				end
				if state.downed then
					state.downed = false
					state.downTriggerArgs = nil
					pcall(RemoveInputBlock, { Name = DOWNED_BLOCK })
					pcall(SetPlayerVulnerable, DOWNED_BLOCK)
					log("main menu: the downed state is cleared")
				end
				if state.textId then state.textId = nil end
				log("main menu opened: no map follow until a save is loaded again")
			end
		}
	end)
	-- After the fork's own hooks (its OnPreThingCreation handler was registered first).
	Online.Deferred.WhenDefined("room sync install", { "OnPreThingCreation" }, function()
		OnPreThingCreation { function() pcall(Install, "map loading") end }
	end)
	Online.Deferred.WhenDefined("room sync", { "OnAnyLoad" }, function()
		OnAnyLoad {
			function(triggerArgs)
				local map = triggerArgs and triggerArgs.name
				if state.map and state.map ~= map then state.prevMap = state.map end
				state.map = map
				state.mapAt = OnlineTimeMs()
				state.scriptedDeath = false
				state.outro = false
				state.runDeath = nil
				state.runOutro = nil
				state.atMainMenu = false
				state.hostGone = nil
				pcall(Install, "map loaded")
				state.textId = nil -- the previous map's obstacles are gone
				-- 0.6.10: the downed animation's videos, in every run room of an online session
				if InRunRoom(map) and Session():IsConnected() and SyncRoom.PreloadDownAnim() then
					log("downed animation loaded for %s", tostring(map))
				end
				local ok, err = true, nil
				if Session().role == "host" then
					ok, err = pcall(OnHostMapLoaded, map)
				elseif Following() or state.following then
					ok, err = pcall(OnGuestMapLoaded, map)
				end
				if not ok then log("map %s: %s", tostring(map), tostring(err)) end
			end
		}
	end)
	Online.Ticker.Add("room", SyncRoom.Tick)
	log("initialised (role %s)", tostring(Session().role))
end

return SyncRoom
