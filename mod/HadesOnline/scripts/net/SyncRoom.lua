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

local SyncRoom = {}
-- Filled by SyncEnemy.lua (stage 2): Install, OnHostLoadMap, HostSerial, OnGuestFollow,
-- OnGuestMapLoaded, OnHostEnemySetup, BeginSetup, EndSetup. SyncRoom.RemoteUp:
-- function(map) -> true if another player in this room is up (SyncHero's HeroSnaps).
SyncRoom.Hooks = {}
SyncRoom.mirrorSetup = false

-- Pots (Breakable*) and neutral hazards (traps, blast cubes) are each PC's own.
local function LocalThing(name, data)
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

-- A guest connected to a host: the host decides the map.
local function Following()
	local s = Session()
	return s.role == "guest" and not s.offlineTest and s:IsConnected()
end
SyncRoom.Following = Following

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

function SyncRoom.ShowText(text)
	if type(CreateScreenObstacle) ~= "function" or type(CreateTextBox) ~= "function" then return end
	HideText()
	local ok, err = pcall(function()
		local id = CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_UI", X = ScreenCenterX or 960, Y = 200 })
		CreateTextBox({ Id = id, Text = text, FontSize = 28, Font = "AlegreyaSansSCBold", Color = { 1, 0.85, 0.55, 1 },
			ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 }, ShadowBlur = 0, OutlineThickness = 2,
			OutlineColor = { 0, 0, 0, 1 }, Justification = "Center" })
		state.textId = id
		state.textUntil = OnlineTimeMs() + TEXT_MS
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
	state.capture = {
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
	if d.map ~= nil and d.map == state.map then
		log("host: player %d is on the host's map already: no run sent (enemy room id only)", d.p)
		Hook("OnSameMapRequest", peer, d.p)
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
	if not IsHost() or HEALTH_PER_PLAYER <= 0 or type(enemy) ~= "table" or enemy.HadesOnlineScaled then return end
	local players = 1 + GuestCount()
	if players <= 1 or not enemy.MaxHealth or enemy.AlwaysTraitor or enemy.IsAlly then return end
	-- enemies in run rooms only: not the courtyard's training dummy, not pots (Breakable*) or traps
	if not InRunRoom() or LocalThing(enemy.Name, enemy) or enemy.MaxHealth <= 1 then return end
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

local function StandUp(hero, why, inPlace)
	if not state.downed then return end
	state.downed = false
	state.downTriggerArgs = nil
	hero.IsDead = false
	hero.Health = math.max(1, math.floor((hero.MaxHealth or 50) * 0.5 + 0.5))
	pcall(RemoveInputBlock, { Name = DOWNED_BLOCK })
	pcall(SetPlayerVulnerable, DOWNED_BLOCK)
	if inPlace and hero.ObjectId then
		pcall(SetAnimation, { Name = "ZagreusLanding", DestinationId = hero.ObjectId })
		pcall(UpdateHealthUI)
	end
	log("%s: the local hero stands up with %s/%s health (%s)", RoleText(), tostring(hero.Health), tostring(hero.MaxHealth),
		why)
end

-- Stage 2: at the encounter end (host: before EndEncounterEffects; guest: EncounterEnd).
function SyncRoom.StandUpIfDown(why)
	if not state.downed then return false end
	local hero = MainHero()
	if hero then StandUp(hero, why, true) end
	return true
end

local function DoFollow(meta, run)
	local s = Session()
	local hero = MainHero()
	local before = HeroState(hero)
	local wasDown = state.downed
	log("guest: follow #%d -> map %s [%s] (run %d); before: %s", state.follows + 1, tostring(meta.map),
		tostring(meta.kind), meta.id or 0, before.text)
	if state.textId then HideText() end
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
	local kept = AdoptRun(run, hero)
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

local function OnGuestMapLoaded(map)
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
		return
	end
	-- a map this PC loaded itself (the host's save): ask for the host's room
	if state.loadedBySave then
		state.loadedBySave = false
		if Following() then
			Session():Send("RoomRequest", { map = map }, true)
			log("guest: map %s loaded from the host's save: RoomRequest sent", tostring(map))
		end
	end
end

---------------------------------------------------------------- guest: downed rule

local function GoDown(hero, triggerArgs)
	state.downed = true
	state.downTriggerArgs = triggerArgs
	state.downSince = OnlineTimeMs()
	hero.IsDead = true
	hero.Health = 0
	pcall(AddInputBlock, { Name = DOWNED_BLOCK })
	pcall(SetPlayerInvulnerable, DOWNED_BLOCK)
	if hero.ObjectId then
		pcall(SetAnimation, { Name = "ZagreusDeadStartBlood", DestinationId = hero.ObjectId })
	end
	log("%s: the local hero went DOWN on %s (no input, invulnerable, HeroSnap dead); it stands up with 50%% "
		.. "health at the encounter end or on the next map%s", RoleText(), tostring(state.map),
		Session().role == "host" and "; the run ends when every player is down" or "")
end

-- Host: is another player in this room up? (SyncEnemy sets SyncRoom.RemoteUp.)
local function AnyRemoteUp()
	if type(SyncRoom.RemoteUp) ~= "function" then return false end
	local ok, up = pcall(SyncRoom.RemoteUp, state.map)
	return ok and up == true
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
		if Following() and InRunRoom() then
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
	Wrap("HandleDeath", function(base, ...)
		state.pendingKind = "death"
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
			log("guest: enemy %s (%s) set up on %s although the encounter is the host's: destroyed (#%d)",
				tostring(newEnemy.Name), tostring(newEnemy.ObjectId), tostring(state.map), state.gated.SetupEnemyObject)
			if newEnemy.ObjectId then pcall(Destroy, { Id = newEnemy.ObjectId }) end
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
		if victim ~= nil and victim == hero and InRunRoom() and not state.downed then
			if Following() or (IsHost() and AnyRemoteUp()) then
				GoDown(hero, triggerArgs)
				return
			end
		end
		return base(victim, triggerArgs, ...)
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

---------------------------------------------------------------- tick, init

function SyncRoom.Tick()
	if state.textId and OnlineTimeMs() > state.textUntil then HideText() end
	local following = Following()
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
	if state.downed and Session().role == "host" then
		local ok, err = pcall(CheckAllDown)
		if not ok then log("all-down check failed: %s", tostring(err)) end
	end
end

function SyncRoom.Init()
	Online.Handlers.RoomState = OnRoomState
	Online.Handlers.RunOffer = function(d, session) OnRunMessage("RunOffer", d, session) end
	Online.Handlers.RunChunk = function(d, session) OnRunMessage("RunChunk", d, session) end
	Online.Handlers.RoomLeave = OnRoomLeave
	Online.Handlers.RoomRequest = OnRoomRequest
	-- After the fork's own hooks (its OnPreThingCreation handler was registered first).
	Online.Deferred.WhenDefined("room sync install", { "OnPreThingCreation" }, function()
		OnPreThingCreation { function() pcall(Install, "map loading") end }
	end)
	Online.Deferred.WhenDefined("room sync", { "OnAnyLoad" }, function()
		OnAnyLoad {
			function(triggerArgs)
				local map = triggerArgs and triggerArgs.name
				state.map = map
				state.mapAt = OnlineTimeMs()
				pcall(Install, "map loaded")
				state.textId = nil -- the previous map's obstacles are gone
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
