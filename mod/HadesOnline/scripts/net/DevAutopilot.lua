--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- DEV ONLY (M2 stage 1 tests on one PC, no effect without the switch files):
--
-- autopilot.flag (the host's instance), e.g. "rooms=5 runs=2 die=1 start=8":
--   * courtyard (RoomPreRun): `start` s after the map loaded and input is allowed,
--     start a run with the game's StartOver (what the courtyard window does after
--     the pact screen) - at most `runs` runs per game process;
--   * House main hall (DeathArea): when input is allowed, go to the courtyard
--     through the door function (DeathAreaSwitchRoom, as goto.flag);
--   * run room: 4 s after the map loaded, every second the game's Kill() for each
--     required enemy until the encounter is over and an exit door is ready; then
--     use a door with the game's AttemptUseDoor (a non-combat room - shop, story,
--     fountain - if offered, never a Chaos / challenge / boss door). After `rooms`
--     rooms of a run with die=1: KillHero on the local hero (the shipped death
--     flow back to the House).
-- devdown.flag (read as devdown.2.flag by a second game instance), e.g.
--   "room=2 delay=6": in the `room`-th run room this game follows into, `delay` s
--   after the map loaded, the local hero's health is set to 0 and KillHero is
--   called (the guest's downed rule must catch it). "weapon=SwordWeapon": in the
--   courtyard, pick up that weapon kit once (PickupWeaponKit, what the rack does).
--
--   autopilot.flag "jump=A_Boss01": the first exit door of the run leads straight to that room
--     (any RoomData name, e.g. A_PreBoss01, A_Boss02); no Kill() in that room. The weapon is the
--     sword unless "weapon=<Name>" (or "weapon=none": the one the save has).
--
-- M2 stage 2 (enemy mirroring) additions:
--   autopilot.flag "mode=fight": in a run room the host's hero FIGHTS instead of
--     Kill(): every 0.3 s it stands ~130 units from the nearest live enemy, faces
--     it and fires its own melee weapon (FireWeaponFromUnit: the engine's weapon,
--     projectiles, OnHit -> Damage as in play); after `timeout` s (default 150) the
--     remaining required enemies are Kill()ed (logged). "mode=idle": the host's
--     hero does nothing in the room (the guests fight; with kill=0 never Kill()).
--     "god=1": the host's hero is invulnerable in run rooms (dev flag
--     HadesOnlineDevGod). "weapon=SwordWeapon": take that weapon in the courtyard.
--   devdown.flag (guest) "fight=1": the same fighting for the guest's hero against
--     the mirrors; "approach=1": only move the guest's hero next to the nearest
--     mirror every 1.2 s (the attacks come from real input, hd.ps1); "god=1": the
--     guest's hero is invulnerable; "nodown=1": skip the room=N downing.
--

local Online = ModRequire "Online.lua"
local CoopPlayers = ModRequire "../coop/CoopPlayers.lua"
local PartyModule = ModRequire "SyncParty.lua" -- 0.6.6: loaded once here (ModRequire inside a running thread failed once: "attempt to call a string value")
local DevSettings = ModRequire "Settings.lua" -- 0.6.21: the "growth" switch

local Dev = {}

local function log(fmt, ...)
	OnlineLog("[autopilot] " .. string.format(fmt, ...))
end

local function num(flag, key, default)
	return tonumber(flag and flag:match(key .. "=(%d+)")) or default
end

local pilot = OnlineFlag("autopilot")
local down = OnlineFlag("devdown")
local P = {
	rooms = num(pilot, "rooms", 5), runs = num(pilot, "runs", 2), die = num(pilot, "die", 1) == 1,
	start = num(pilot, "start", 8),
	mode = pilot and pilot:match("mode=(%a+)") or "kill", god = num(pilot, "god", 0) == 1,
	timeout = num(pilot, "timeout", 150), kill = num(pilot, "kill", 1) == 1,
	-- 0.6.0: the sword unless weapon= says otherwise (a save's bow fights slowly and badly)
	weapon = pilot and pilot:match("weapon=(%w+)") or "SwordWeapon",
	downat = num(pilot, "hostdown", -1), alldownat = num(pilot, "alldown", -1),
	-- 0.6.17: "chill=1" with hostdown: the host's hero gets Demeter's Arctic Blast aura trait and its effect is on
	-- every enemy when it goes down (what was seen in a game: the aura went on ticking)
	chill = num(pilot, "chill", 0) == 1,
	-- 0.6.6: "afterdown=N": KillHero on the host's hero right after the encounter of run room N ended
	-- (it must stand up after 3 s); "surfacekill=N": the game's SurfaceKillHero 8 s into the encounter
	-- of run room N (the end of an escape: the shipped death for everybody, no downed rule)
	afterdown = num(pilot, "afterdown", -1), surfacekill = num(pilot, "surfacekill", -1),
	-- 0.6.0: "jump=A_Boss01": the first exit door of the run leads straight to that room
	-- (the game's own CreateRoom + AssignRoomToExitDoor, as its debug key "Force Next Room"
	-- does); in that room the autopilot never Kill()s (mode kill = stand still there).
	jump = pilot and pilot:match("jump=([%w_]+)") or nil,
	-- 0.6.18: "enc=<EncounterName>" with jump=: that room gets this encounter (the game's own ForceNextEncounter),
	-- e.g. SurvivalTartarus, ShrineChallengeTartarus (Erebus), ThanatosTartarus
	enc = pilot and pilot:match("enc=([%w_]+)") or nil,
	-- 0.6.6: "reroll=N": in the first N voted rooms the host rerolls a door (the game's
	-- AttemptReroll, as Fated Persuasion; a door a guest voted for if any) before its own vote
	reroll = num(pilot, "reroll", 0),
	-- 0.6.11: "bosscut=N": in a boss fight, every 20 s a boss above N% health (and not in a stage transition) is set
	-- to N% (its stages and phase changes come quickly; the guests fight it with devdown fight=1)
	bosscut = num(pilot, "bosscut", -1),
	-- 0.6.11: "cerberus=1": 10 s into D_Hub the host runs the game's ExitNPCPresentation for Cerberus (what the satyr
	-- sack and his dialogue do: the block in front of the boss door goes, he moves off)
	cerberus = num(pilot, "cerberus", 0) == 1,
}
if P.weapon == "none" then P.weapon = nil end
-- 0.6.0 hardening: autopilot "elite=HeavyMeleeElite@2" spawns one elite enemy of that type with
-- the game's own SpawnUnit + SetupEnemyObject (an elite attribute put into the room's list
-- first, "Blink" if eligible) 8 s into the encounter of run room 2; devdown "keys=1" logs this
-- PC's control presses (Attack1 = Cast, Attack2 = Attack, Attack3 = Special, Rush = Dash), its
-- cast ammo and the ammo lodged in mirrors.
P.elite, P.eliteRoom = (pilot and pilot:match("elite=(%w+)")), tonumber(pilot and pilot:match("elite=%w+@(%d+)")) or 2
local D = { room = num(down, "room", 2), delay = num(down, "delay", 6), done = num(down, "nodown", 0) == 1,
	fight = num(down, "fight", 0) == 1, approach = num(down, "approach", 0) == 1, god = num(down, "god", 0) == 1,
	followDown = num(down, "dieonhostdown", 0) == 1, dieRoom = num(down, "dieroom", 1),
	-- 0.6.0: "vote=host|random": when the doors open the guest drops its own room reward (not
	-- taken) and votes the door the host voted (once it has) or a random one
	vote = down and down:match("vote=(%a+)") or nil,
	-- 0.6.0: "take=1": open this PC's own room reward with the game's pickup (the boon menu
	-- appears; choose by hand or hd.ps1) and vote only once it is taken
	take = num(down, "take", 0) == 1,
	-- 0.6.0: "shop=1": in a room with this PC's own shop, stand next to the cheapest item it can
	-- afford (buy it with a real E press, hd.ps1) and vote once obols were spent or after 60 s
	shop = num(down, "shop", 0) == 1,
	-- 0.6.1: "door=1": instead of voting by itself, stand at the first door once the own reward is
	-- taken (vote with a real E press, hd.ps1)
	door = num(down, "door", 0) == 1,
	-- 0.6.4: "effecttest=1": in a fight, put typical boon status effects on one mirror from this
	-- PC's hero (ApplyEffectFromWeapon), to check that they reach the host's enemy
	effecttest = num(down, "effecttest", 0) == 1,
	-- 0.6.6: "hold=N": in this PC's N-th run room open the own boon menu and never choose (the vote
	-- deadline takes this player along with the menu open); the next map logs its screen / input state
	hold = num(down, "hold", -1),
	-- 0.6.6: "revive=1": when another player is down, stop fighting and stand next to its puppet
	-- (the revive itself: a real Interact hold, hd.ps1 "hold E 3600")
	revive = num(down, "revive", 0) == 1,
	-- 0.6.7: "drop=N": in this PC's N-th run room, 12 s after the load, close the connection without a
	-- goodbye (a dropped connection; with "rejoin=1" the game joins again by itself from the menu)
	drop = num(down, "drop", -1),
	-- 0.6.11: "walkdoor=1": once the doors are open, walk this PC's hero to the voted door with the game's own
	-- pathing (Move), log how close it got after 12 s, then vote (the boat room: walls in the way)
	walkdoor = num(down, "walkdoor", 0) == 1 }
local GOD_FLAG = "HadesOnlineDevGod"
local RUNS_STASH = "HadesOnline.devAutopilotRuns"

local st = { map = nil, gen = 0, roomsInRun = 0, guestRooms = 0 }

local function IsRunRoom(map)
	return map and RoomData and RoomData[map] ~= nil and not (DeathLoopData and DeathLoopData[map])
end

local function WaitInput(maxS)
	local waited = 0
	while not IsInputAllowed({}) and waited < maxS do
		wait(0.5)
		waited = waited + 0.5
	end
	return waited
end

local function Current(gen) return st.gen == gen end

local NONCOMBAT = { "Shop", "Story", "Reprieve", "Fountain" }

local function DoorScore(door)
	local room = door.Room
	if not room or not door.ReadyToUse then return nil end
	local name = room.Name or ""
	if door.OnUsedPresentationFunctionName == "SecretDoorUsedPresentation"
		or door.OnUsedPresentationFunctionName == "ShrinePointDoorUsedPresentation" then
		return nil
	end
	-- stage 2: mode fight / idle goes on to the boss (out of scope, reported); mode kill never does
	if P.mode == "kill" and (name:find("^%a_Boss") or door.ForceRoomName == "D_Boss01") then return nil end
	if CheckSpecialDoorRequirement and CheckSpecialDoorRequirement(door) ~= nil then return nil end
	for _, n in ipairs(NONCOMBAT) do
		if name:find(n) then return 2 end
	end
	return 1
end

-- The encounter of most rooms starts when the hero comes near an
-- EncounterStartPoint (StartRoom's NotifyWithinDistanceAny): the autopilot puts
-- the hero there once.
local function PendingWaits()
	local waits = {}
	for event in pairs(_eventListeners or {}) do waits[#waits + 1] = tostring(event) end
	table.sort(waits)
	return table.concat(waits, ",")
end

-- 0.6.0: take a boon / Pom / hammer the way a player does: the game's pickup (god's words,
-- then the boon menu), the dialogue advanced, the first option chosen with the menu's own
-- HandleUpgradeChoiceSelection. Returns at once; done(ok) is called when it is over.
local function AutoTakeLoot(obj, who, map, done)
	obj.HadesOnlineDevOpened = true
	log("%s (%s): taking own %s with the game's pickup (first option)", map, who, tostring(obj.Name))
	thread(HandleLootPickup, CurrentRun, obj)
	thread(function()
		for _ = 1, 200 do
			if PlayingTextLines then notifyExistingWaiters("NarrativeLineNextInput") end
			local scr = ScreenAnchors and ScreenAnchors.ChoiceScreen
			local b = scr and scr.Components and scr.Components.PurchaseButton1
			if b and b.Data and IsScreenOpen and IsScreenOpen("BoonMenu") then
				wait(0.5)
				local ok, err = pcall(HandleUpgradeChoiceSelection, scr, b)
				log("%s (%s): chose %s from %s: %s", map, who, tostring(b.Data.Name), tostring(obj.Name), ok and "ok" or tostring(err))
				if done then done(ok) end
				return
			end
			wait(0.3)
		end
		log("%s (%s): the menu of %s never opened", map, who, tostring(obj.Name))
		if done then done(false) end
	end)
end

local function MoveToEncounterStart(map)
	local hero = CurrentRun and CurrentRun.Hero
	if not hero or not hero.ObjectId then return end
	local ids = GetIdsByType({ Name = "EncounterStartPoint" }) or {}
	local first, n = nil, 0
	for _, id in pairs(ids) do
		n = n + 1
		first = first or id
	end
	local waits = {}
	for event in pairs(_eventListeners or {}) do waits[#waits + 1] = tostring(event) end
	table.sort(waits)
	log("%s: %d EncounterStartPoint(s) (first %s); pending waitUntil events: %s", map, n, tostring(first),
		table.concat(waits, ","))
	if first then
		Teleport({ Id = hero.ObjectId, DestinationId = first })
		log("%s: hero teleported to EncounterStartPoint %s", map, tostring(first))
		return
	end
	-- 0.6.0: a room whose fight starts when the hero comes near a point (a boss room: Hades
	-- waits for "WithinDistance<id>"): stand on that point
	for _, w in ipairs(waits) do
		local id = tonumber(w:match("^WithinDistance(%d+)$"))
		if id then
			local ok = pcall(Teleport, { Id = hero.ObjectId, DestinationId = id })
			log("%s: hero teleported to %s (the room waits for %s): %s", map, tostring(id), w, ok and "ok" or "failed")
			return
		end
	end
end

---------------------------------------------------------------- stage 2: fighting

local function MeleeWeapon(hero)
	for _, w in ipairs(WeaponSets and WeaponSets.HeroMeleeWeapons or {}) do
		if hero.Weapons and hero.Weapons[w] then return w end
	end
	return nil
end

-- The nearest live enemy of `pool` (table of enemy tables) to unit `from`.
local function Nearest(pool, from)
	local best, bestD, open, openD
	for _, e in pairs(pool or {}) do
		if type(e) == "table" and not e.IsDead and e.ObjectId and not tostring(e.Name):find("Breakable", 1, true)
			and e.DamageType ~= "Neutral" and (pool ~= ActiveEnemies or e.RequiredKill or e.HadesOnlineMirror)
			and not e.IsAlly and not e.AlwaysTraitor and type(e.MaxHealth) == "number" then
			local ok, d = pcall(GetDistance, { Id = from, DestinationId = e.ObjectId })
			if ok and type(d) == "number" and (not bestD or d < bestD) then best, bestD = e, d end
			-- (0.6.19: one that takes hits now before an invulnerable one, e.g. the Hydra's side heads before its main head)
			local fl = e.InvulnerableFlags
			if ok and type(d) == "number" and not (type(fl) == "table" and next(fl) ~= nil) and (not openD or d < openD) then
				open, openD = e, d
			end
		end
	end
	if open then return open, openD end
	return best, bestD
end

-- Stand ~130 units from the target (on the line to it), face it. `turn` (0.6.18): stand a quarter turn further
-- round the target per step of it (a spawner among pillar stumps: every swing from one spot hit a stump, seen twice).
local function StandNear(hero, target, turn)
	local hx, hy, tx, ty
	local hl = GetLocation({ Id = hero.ObjectId })
	local tl = GetLocation({ Id = target.ObjectId })
	if not (hl and tl and hl.X and tl.X) then return false end
	hx, hy, tx, ty = hl.X, hl.Y, tl.X, tl.Y
	local dx, dy = hx - tx, hy - ty
	local d = math.sqrt(dx * dx + dy * dy)
	if turn and turn > 0 then
		local r = math.rad(90 * turn)
		if d < 1 then dx, dy, d = 1, 0, 1 end
		local rx, ry = dx * math.cos(r) - dy * math.sin(r), dx * math.sin(r) + dy * math.cos(r)
		Teleport({ Id = hero.ObjectId, OffsetX = tx + rx / d * 130, OffsetY = ty + ry / d * 130 })
	elseif d > 180 then
		if d < 1 then dx, dy, d = 1, 0, 1 end
		Teleport({ Id = hero.ObjectId, OffsetX = tx + dx / d * 130, OffsetY = ty + dy / d * 130 })
	end
	local angle = GetAngleBetween and GetAngleBetween({ Id = hero.ObjectId, DestinationId = target.ObjectId }) or nil
	if angle then SetAngle({ Id = hero.ObjectId, Angle = angle }) end
	return true, angle
end

-- 0.6.19 trove=: both bots vote for a door only once the room's trove is open
local npcBusy = false -- ("npc=": this PC's hero is still at the story character)
local function TrovePending()
	if npcBusy then return true end
	if not ((pilot and pilot:find("trove=", 1, true)) or (down and down:find("trove=", 1, true))) then return false end
	local room = CurrentRun and CurrentRun.CurrentRoom
	local sw = room and room.ChallengeSwitch
	return type(sw) == "table" and sw.ObjectId ~= nil and not sw.IsOpen
end

local fightStats = { fires = 0 }

-- One fighting step of a hero against the nearest enemy of `pool`. Returns the target.
local function FightStep(hero, pool, who)
	if not hero or not hero.ObjectId or hero.IsDead then return nil end
	local target = Nearest(pool, hero.ObjectId)
	if not target then return nil end
	-- (0.6.18: 40 fires at the same target and it still lives: from another side)
	if fightStats.target ~= target.ObjectId then fightStats.target, fightStats.same = target.ObjectId, 0 end
	fightStats.same = fightStats.same + 1
	local turn = (fightStats.same % 40 == 0) and 1 or nil
	if turn then log("%s fights: %d fires at %s %s and it lives: standing a quarter turn round it", who, fightStats.same, tostring(target.Name), tostring(target.ObjectId)) end
	local ok, angle = StandNear(hero, target, turn)
	if not ok then return target end
	local w = MeleeWeapon(hero)
	if not w then return target end
	-- a charge weapon (bow) fires from a one-frame request only without a minimum charge (dev hero only)
	local okC, minCharge = pcall(GetWeaponDataValue, { Id = hero.ObjectId, WeaponName = w, Property = "MinChargeToFire" })
	if okC and type(minCharge) == "number" and minCharge > 0 then
		SetWeaponProperty({ WeaponName = w, DestinationId = hero.ObjectId, Property = "MinChargeToFire", Value = 0 })
	end
	local fired = pcall(FireWeaponFromUnit, { Weapon = w, Id = hero.ObjectId, DestinationId = target.ObjectId, Angle = angle })
	if fired then
		fightStats.fires = fightStats.fires + 1
		if fightStats.fires <= 5 or fightStats.fires % 100 == 0 then
			log("%s fights: %s at %s %s (fire #%d)", who, w, tostring(target.Name), tostring(target.ObjectId), fightStats.fires)
			-- 0.6.6 diagnostics (boss fights): why a hit might not count
			if target.IsBoss then
				local function Keys(t)
					local k = {}
					for n in pairs(type(t) == "table" and t or {}) do k[#k + 1] = tostring(n) end
					return table.concat(k, ",")
				end
				local okD, d = pcall(GetDistance, { Id = hero.ObjectId, DestinationId = target.ObjectId })
				log("%s fights diag: target flags [%s] persistent [%s] effects [%s] dead %s mirror %s; hero flags [%s] frozen [%s] "
					.. "Frozen %s input %s; distance %s", who, Keys(target.InvulnerableFlags), Keys(target.PersistentInvulnerableFlags),
					Keys(target.ActiveEffects), tostring(target.IsDead), tostring(target.HadesOnlineMirror), Keys(hero.InvulnerableFlags),
					Keys(hero.FreezeInputKeys), tostring(hero.Frozen), tostring(IsInputAllowed and IsInputAllowed({})),
					okD and string.format("%.0f", d or -1) or "?")
			end
		end
	end
	return target
end

local function GodOn(hero, why)
	if hero and hero.ObjectId then
		hero.InvulnerableFlags = hero.InvulnerableFlags or {}
		hero.InvulnerableFlags[GOD_FLAG] = true
		SetInvulnerable({ Id = hero.ObjectId })
		log("dev god=1: the local hero is invulnerable (%s)", why)
	end
end

local function SpawnElite(map)
	local name = P.elite
	local data = EnemyData and EnemyData[name]
	local hero = CurrentRun and CurrentRun.Hero
	if not data or not hero or not hero.ObjectId then
		log("%s: elite=%s: no such enemy (or no hero)", map, tostring(name))
		return
	end
	local room = CurrentRun.CurrentRoom
	room.EliteAttributes = room.EliteAttributes or {}
	if not room.EliteAttributes[name] then
		local pick
		for _, a in ipairs(data.EliteAttributeOptions or {}) do
			if data.EliteAttributeData and data.EliteAttributeData[a] and IsEliteAttributeEligible(data, a) then
				if a == "Blink" then pick = a break end
				pick = pick or a
			end
		end
		room.EliteAttributes[name] = pick and { pick } or {}
	end
	local id = SpawnUnit({ Name = name, Group = "Standing", DestinationId = hero.ObjectId, OffsetX = 350, OffsetY = 0,
		ForceToValidLocation = true, DoActivatePresentation = true })
	local e = DeepCopyTable(data)
	e.ObjectId = id
	SetupEnemyObject(e, CurrentRun, {})
	log("%s: elite=%s: spawned unit %s with the game's SpawnUnit + SetupEnemyObject: elite attributes [%s], health %s, "
		.. "armour %s (dev switch)", map, name, tostring(id), table.concat(e.EliteAttributes or {}, ","), tostring(e.Health),
		tostring(e.HealthBuffer))
end

local function RunRoom(gen, map)
	wait(4)
	local eliteDone = false
	if P.god then GodOn(CurrentRun and CurrentRun.Hero, map) end
	local t, moved, lastStatus, released, completedFor = 0, false, 0, false, 0
	st.bosscutAt = nil
	local fightUntil = P.timeout
	local downDone, encFor = false, 0
	-- the room jump= leads to: no Kill() there (mode kill stands still; mode fight fights and
	-- never Kill()s after the timeout), so the room can be watched as it plays
	local mode = P.mode
	local target = P.jump ~= nil and map == P.jump
	if target then
		-- mode kill stands still there; mode fight fights and Kill()s after its timeout as usual
		if mode == "kill" then
			mode = "idle"
			fightUntil = math.huge
		end
		log("%s: jump target reached: mode %s%s", map, mode, mode == "idle" and ", no Kill() in this room" or "")
	end
	while Current(gen) and t < (P.bosscut > 0 and 900 or 300) do
		local room = CurrentRun and CurrentRun.CurrentRoom
		local enc = room and room.Encounter
		local killed = 0
		local fighting = false
		if mode == "fight" and t < fightUntil then
			-- 0.3 s steps for one second
			for _ = 1, 3 do
				if not Current(gen) then return end
				FightStep(CurrentRun.Hero, ActiveEnemies, "host")
				wait(0.3)
			end
			fighting = true
		elseif mode == "kill" or (mode ~= "idle" and P.kill and t >= fightUntil) then
			for id, enemy in pairs(RequiredKillEnemies or {}) do
				if not enemy.IsDead then
					killed = killed + 1
					thread(Kill, enemy, {})
				end
			end
			if killed > 0 then log("%s: Kill() for %d required enemies%s", map, killed,
				P.mode ~= "kill" and string.format(" (mode %s: %d s timeout)", P.mode, fightUntil) or "") end
		end
		-- RoomOpening and the like: the room start waits until its reward is picked
		-- up (SpawnRoomReward WaitUntilPickup). The autopilot cannot choose a boon:
		-- it releases that wait once (the reward stays on the floor).
		if not released and _eventListeners then
			local found
			for event in pairs(_eventListeners) do
				local e = tostring(event)
				if e == (UIData and UIData.BoonMenuId or "BoonMenu") or e:match("^OnUsed%d+$") then found = event end
			end
			if found then
				released = true
				log("%s: the room start waits for its reward pickup (%s): released (reward not taken)", map, tostring(found))
				notifyExistingWaiters(found)
			end
		end
		-- After the encounter the exits open when the room's reward is taken
		-- (CheckRoomExitsReady: ActivatedObjects empty). The autopilot does not
		-- take rewards: it removes them and calls the game's UnlockRoomExits.
		if enc and enc.Completed and room and not room.ExitsUnlocked then
			completedFor = completedFor + 1
			if completedFor == 3 then
				-- 0.6.1: a boon / Pom / hammer is TAKEN like a player does (the game's menu, first
				-- option); other rewards (resources) are removed; the exits open once all are gone
				local names, taking = {}, 0
				for id, obj in pairs(ActivatedObjects or {}) do
					local pr = PartyModule.state.partyReward
					local partyWho = pilot and pilot:match("party=(%a+)")
					if obj and partyWho and pr and pr.map == map and obj.Name == pr.rt and not obj.HadesOnlineDevOpened then
						-- (0.6.20 party=: the party's reward is taken, by the host's hero or left for the guest's)
						obj.HadesOnlineDevOpened = true
						if partyWho == "host" then
							thread(function()
								wait(1.5)
								local ok, err = pcall(PurchaseConsumableItem, CurrentRun, obj, { AttachedTable = obj })
								log("%s: party=host: this PC's hero takes the party's %s: %s", map, tostring(obj.Name), ok and "ok" or tostring(err))
							end)
						else
							log("%s: party=%s: the party's %s is left on the floor for the guest", map, partyWho, tostring(obj.Name))
						end
					elseif obj and type(obj.Name) == "string" and LootData and LootData[obj.Name] and not obj.HadesOnlineDevOpened then
						taking = taking + 1
						AutoTakeLoot(obj, "host", map)
					elseif obj and not obj.HadesOnlineDevOpened then
						names[#names + 1] = tostring(obj and obj.Name) .. "(" .. tostring(id) .. ")"
						pcall(Destroy, { Id = id })
						ActivatedObjects[id] = nil
					end
				end
				log("%s: encounter completed; %d reward(s) taken through the menu, removed (not taken): %s", map, taking,
					#names > 0 and table.concat(names, ",") or "none")
				thread(function()
					for _ = 1, 150 do
						if IsEmpty(ActivatedObjects or {}) and not (IsScreenOpen and IsScreenOpen("BoonMenu")) then break end
						wait(0.3)
					end
					UnlockRoomExits(CurrentRun, room)
				end)
			end
		end
		-- stage 2: downat=N / alldownat=N: the host's hero dies (health 0, KillHero) 8 s into the
		-- encounter of run room N (the downed rule decides what happens; dev call, not enemy damage)
		if (P.downat == st.roomsInRun or P.alldownat == st.roomsInRun) and enc and enc.InProgress and not downDone then
			encFor = encFor + 1
			if P.chill and encFor == 4 and CurrentRun.Hero then
				local ok, err = pcall(AddTraitToHero, { TraitName = "MaximumChillBonusSlow" })
				log("%s: chill=1: MaximumChillBonusSlow given to the host's hero: %s", map, ok and "ok" or tostring(err))
			end
			if encFor >= 8 then
				downDone = true
				local hero = CurrentRun.Hero
				log("%s: room %d: health %s -> 0, KillHero on the host's hero (%s)", map, st.roomsInRun, tostring(hero.Health),
					P.downat == st.roomsInRun and "downat" or "alldownat")
				if P.chill then
					local ids = GetAllKeys(RequiredKillEnemies or {})
					local ok, err = pcall(ApplyEffectFromWeapon, { Id = hero.ObjectId, DestinationIds = ids, WeaponName = "DemeterWorldChill",
						EffectName = "DemeterWorldChill" })
					log("%s: chill=1: DemeterWorldChill put on %d enemies right before the host's hero goes down: %s", map, #ids,
						ok and "ok" or tostring(err))
				end
				hero.Health = 0
				KillHero(hero, {})
			end
		end
		if P.surfacekill == st.roomsInRun and enc and enc.InProgress and not st.surfaceDone and t >= 8 then
			st.surfaceDone = true
			log("%s: room %d: SurfaceKillHero (surfacekill)", map, st.roomsInRun)
			thread(SurfaceKillHero, nil, {})
		end
		if P.afterdown == st.roomsInRun and enc and enc.Completed and not st.afterDone then
			st.afterDone = true
			local hero = CurrentRun.Hero
			log("%s: room %d: the encounter is over: health %s -> 0, KillHero on the host's hero (afterdown)", map,
				st.roomsInRun, tostring(hero.Health))
			hero.Health = 0
			KillHero(hero, {})
			wait(5)
			log("%s: afterdown: 5 s later the host's hero is %s", map, hero.IsDead and "STILL DOWN" or "up")
		end
		if P.cerberus and map == "D_Hub" and t >= 10 and not st.cerberusDone then
			st.cerberusDone = true
			log("%s: cerberus=1: ExitNPCPresentation for Cerberus (547487 to 551568, 551569 deleted)", map)
			thread(ExitNPCPresentation, {}, { InitialWaitTime = 0.2, ObjectId = 547487, TeleportToId = 551568, DeleteId = 551569,
				EndUnlockText = "ClearedCerberus", FullFadeTime = 1.8 })
		end
		if P.bosscut > 0 and enc and enc.InProgress and t - (st.bosscutAt or -100) >= 20 then
			for _, e in pairs(ActiveEnemies or {}) do
				if e.IsBoss and not e.IsDead and not e.InTransition and e.MaxHealth and e.Health and e.Health > e.MaxHealth * P.bosscut / 100 + 1 then
					st.bosscutAt = t
					local before = e.Health
					e.Health = math.floor(e.MaxHealth * P.bosscut / 100)
					pcall(UpdateHealthBar, e, 0, { Force = true })
					log("%s: bosscut: %s health %s -> %s (phase %s)", map, tostring(e.Name), tostring(before), tostring(e.Health), tostring(e.CurrentPhase))
				end
			end
		end
		if P.elite and not eliteDone and st.roomsInRun >= P.eliteRoom and enc and enc.InProgress and t >= 8 then
			eliteDone = true
			if OnlineUnstash("HadesOnline.devEliteDone") then P.elite = nil end
			if P.elite then
				OnlineStash("HadesOnline.devEliteDone", true)
				local ok, err = pcall(SpawnElite, map)
				if not ok then log("%s: elite spawn failed: %s", map, tostring(err)) end
			end
		end
		if not moved and t >= 2 and killed == 0 and not (room and room.ExitsUnlocked) then
			moved = true
			MoveToEncounterStart(map)
		end
		if t - lastStatus >= 15 then
			lastStatus = t
			log("%s: waiting %d s: encounter %s in progress %s completed %s, exits unlocked %s, doors %d; waits: %s", map, t,
				tostring(enc and enc.Name), tostring(enc and enc.InProgress), tostring(enc and enc.Completed),
				tostring(room and room.ExitsUnlocked), TableLength and TableLength(OfferedExitDoors or {}) or -1, PendingWaits())
		end
		local best, bestScore
		for _, door in pairs(OfferedExitDoors or {}) do
			local s = DoorScore(door)
			-- stage 2: mode fight / idle wants combat rooms (non-combat rooms score below them)
			if s and P.mode ~= "kill" then s = 3 - s end
			if s and (not bestScore or s > bestScore) then best, bestScore = door, s end
		end
		-- a door that never becomes ready (seen in a shop): after 40 s with open exits, any door with a room
		if room and room.ExitsUnlocked and not best and t >= 40 then
			for _, door in pairs(OfferedExitDoors or {}) do
				if door.Room and (P.mode ~= "kill" or not (door.Room.Name or ""):find("^%a_Boss")) then best = door break end
			end
			if best then log("%s: no door ready after %d s: taking the door to %s anyway", map, t, tostring(best.Room.Name)) end
		end
		if best and t < 250 and TrovePending() then best = nil end
		-- jump=: the first door of the run is pointed at the target room
		if P.jump and not st.jumped and not target and room and room.ExitsUnlocked and best then
			st.jumped = true
			if RoomData and RoomData[P.jump] then
				if P.enc and EncounterData and EncounterData[P.enc] then
					ForceNextEncounter = P.enc
					log("%s: enc=%s: the room behind this door gets that encounter", map, P.enc)
				end
				local ok, err = pcall(function()
					local jumpRoom = CreateRoom(RoomData[P.jump])
					-- 0.6.19 trove=: that room gets an Infernal Trove (the game's own ForceChallengeSwitch)
					if pilot and pilot:find("trove=", 1, true) then jumpRoom.ForceChallengeSwitch = true end
					if pilot and pilot:find("fish=", 1, true) then jumpRoom.ForceFishing = true end
					-- 0.6.20 "gate": that room gets a Chaos gate; "reward=<type>": its reward is of that type
					if pilot and pilot:find("gate", 1, true) then jumpRoom.ForceSecretDoor = true end
					local rw = pilot and pilot:match("reward=(%a+)")
					if rw then jumpRoom.ChosenRewardType, jumpRoom.ForceLootName = rw, nil end
					-- ("trovetype=Money|Health|Darkness|Gem": only troves of that kind are in the game's list from here on)
					local kind = pilot and pilot:match("trovetype=(%a+)")
					if kind and EncounterSets and EncounterSets.ChallengeOptions then
						local only = {}
						for _, name in ipairs(EncounterSets.ChallengeOptions) do
							if name:find(kind, 1, true) == 1 then only[#only + 1] = name end
						end
						if #only > 0 then EncounterSets.ChallengeOptions = only end
					end
					AssignRoomToExitDoor(best, jumpRoom)
				end)
				log("%s: jump=%s: this door now leads there%s", map, P.jump, ok and "" or (" - FAILED: " .. tostring(err)))
			else
				log("%s: jump=%s: no such room in RoomData", map, P.jump)
			end
		end
		if room and room.ExitsUnlocked and best and (IsInputAllowed({}) or t >= 40) then
			wait(2) -- let the room's own end-of-encounter presentation run
			if P.die and st.roomsInRun >= P.rooms then
				log("%s: room %d of the run: KillHero on the local hero (die=1)", map, st.roomsInRun)
				local hero = CurrentRun.Hero
				hero.Health = 0
				KillHero(hero, {})
				return
			end
			log("%s: exits unlocked after %.0f s; using the door to %s (encounter %s)", map, t + 4,
				tostring(best.Room.Name), tostring(best.Room.Encounter and best.Room.Encounter.Name))
			-- the exit presentation walks the hero into the door: start next to it
			local hero = CurrentRun.Hero
			if hero and hero.ObjectId and best.ObjectId then
				Teleport({ Id = hero.ObjectId, DestinationId = best.ObjectId })
				wait(0.3)
			end
			-- 0.6.6 reroll=N: reroll one door during the vote (a guest's voted door if any)
			if P.reroll > 0 and (st.rerolls or 0) < P.reroll and Online.DoorVoteActive
				and not (P.jump and best.Room and best.Room.Name == P.jump) then
				st.rerolls = (st.rerolls or 0) + 1
				wait(3)
				local Party = PartyModule
				local target
				for pid, v in pairs(Party.state.votes or {}) do
					if pid ~= 1 and OfferedExitDoors[v] then target = OfferedExitDoors[v] break end
				end
				target = target or best
				local before = Party.DoorText and Party.state.doors and Party.DoorText(Party.state.doors[target.ObjectId])
				target.CanBeRerolled = true
				CurrentRun.NumRerolls = (CurrentRun.NumRerolls or 0) + 1
				local ok, err = pcall(AttemptReroll, CurrentRun, target)
				log("%s: reroll=%d: rerolled door %s (%s -> %s): %s", map, P.reroll, tostring(target.ObjectId), tostring(before),
					tostring(target.Room and (target.Room.ForceLootName or target.Room.ChosenRewardType)), ok and "ok" or tostring(err))
				if not Current(gen) then return end
				wait(1)
			end
			AttemptUseDoor(best)
			-- 0.6.0: with guests the door is a vote (SyncParty): wait for the draw, never force it
			if Online.DoorVoteActive then
				log("%s: voted for the door to %s; waiting for the other players' votes", map, tostring(best.Room.Name))
				return
			end
			-- AttemptUseDoor gives up silently when the door is not ready (CannotUseDoorPresentation);
			-- then the game's LeaveRoom, which the door would have called.
			wait(8)
			if Current(gen) then
				log("%s: still here 8 s after AttemptUseDoor: LeaveRoom to %s", map, tostring(best.Room.Name))
				LeaveRoom(CurrentRun, best)
			end
			return
		end
		wait(fighting and 0.1 or 1)
		t = t + 1
	end
	if Current(gen) then log("%s: gave up waiting for the exits after %d s", map, t) end
end

local function Courtyard(gen, map)
	local runs = OnlineUnstash(RUNS_STASH) or 0
	if runs >= P.runs then
		log("%s: %d run(s) started already (runs=%d): nothing to do", map, runs, P.runs)
		return
	end
	wait(P.start)
	local waited = WaitInput(60)
	if not Current(gen) then return end
	if P.weapon then
		local hero = CurrentRun and CurrentRun.Hero
		if hero and not (hero.Weapons and hero.Weapons[P.weapon]) then
			for _, kit in pairs(MapState and MapState.WeaponKits or {}) do
				if kit and kit.Name == P.weapon then
					log("%s: weapon=%s: PickupWeaponKit (the courtyard rack's own function)", map, P.weapon)
					PickupWeaponKit(kit)
					wait(2)
					break
				end
			end
		end
	end
	OnlineStash(RUNS_STASH, runs + 1)
	st.roomsInRun = 0
	st.jumped = false
	log("%s: StartOver (run %d of %d; waited %.1f s for input)", map, runs + 1, P.runs, waited)
	StartOver()
end

local function House(gen, map)
	wait(3)
	local waited = WaitInput(90)
	if not Current(gen) then return end
	local runs = OnlineUnstash(RUNS_STASH) or 0
	if runs >= P.runs then
		log("%s: %d run(s) done: staying in the House", map, runs)
		return
	end
	local hero = CurrentRun and CurrentRun.Hero
	if not hero or not hero.ObjectId then return end
	log("%s: to the courtyard (waited %.1f s for input)", map, waited)
	DeathAreaSwitchRoom({ ObjectId = hero.ObjectId }, { Name = "RoomPreRun", HeroStartPoint = 40009, HeroEndPoint = 40012 })
end

local function OnMap(map)
	st.map = map
	st.gen = st.gen + 1
	local gen = st.gen
	if IsRunRoom(map) and Online.Session.role == "guest" then st.guestRunRooms = (st.guestRunRooms or 0) + 1 end
	if D.drop > 0 and IsRunRoom(map) and Online.Session.role == "guest" and (st.guestRunRooms or 0) == D.drop
		and not OnlineUnstash("HadesOnline.devDropped") then
		thread(function()
			wait(12)
			if not Current(gen) then return end
			OnlineStash("HadesOnline.devDropped", true)
			log("%s (guest): drop=%d: closing the connection without a goodbye", map, D.drop)
			OnlineDisconnect(Online.Session.slot)
		end)
	end
	if st.held and st.held ~= map and not st.heldLogged then
		st.heldLogged = true
		thread(function()
			for i = 1, 3 do
				wait(3)
				local blocks = {}
				for name in pairs((CurrentRun and CurrentRun.Hero and CurrentRun.Hero.InputBlocks) or {}) do blocks[#blocks + 1] = tostring(name) end
				log("%s (guest): hold: %d s after the follow from %s: BoonMenu open %s, input allowed %s, hero blocks [%s], "
					.. "frozen keys %s", map, i * 3, tostring(st.held), tostring(IsScreenOpen and IsScreenOpen("BoonMenu")),
					tostring(IsInputAllowed({})), table.concat(blocks, ","),
					tostring(CurrentRun and CurrentRun.Hero and CurrentRun.Hero.FreezeInputKeys ~= nil))
			end
		end)
	end
	-- 0.6.16 (autopilot or devdown, this PC's hero):
	--   "assist=<TraitName>": in a fight, give this PC's hero that companion keepsake (the game's AddTraitToHero)
	--     and call the companion with the game's DoAssist (what the Assist control does), once per room
	--   "bag=1" (host): once this room's shop stands, the game's CheckForbiddenShopItem (as its 22 % roll)
	--   "steal=1": 5 s after Charon's bag exists on this PC, the game's ForbiddenShopItemTaken (what using it does)
	--   "card=1" (host): in the fight with Charon, 4 s after the card dropped: the card's own use functions
	--   "em4=1" (host): Extreme Measures 4 for this run (Hades' third phase with his darkness)
	--   "ending=1" (host): as a save that saw the true ending: the final boss's door ends the escape (the outro)
	local both = (pilot or "") .. " " .. (down or "")
	if Online.Session.role == "host" and IsRunRoom(map) and CurrentRun then
		if both:match("em4=1") then
			CurrentRun.MetaUpgradeCache = CurrentRun.MetaUpgradeCache or {}
			if CurrentRun.MetaUpgradeCache.BossDifficultyShrineUpgrade ~= 4 then
				CurrentRun.MetaUpgradeCache.BossDifficultyShrineUpgrade = 4
				log("%s: em4=1: Extreme Measures 4 for this run (GetNumMetaUpgrades says %s)", map,
					tostring(GetNumMetaUpgrades("BossDifficultyShrineUpgrade")))
			end
		end
		if both:match("ending=1") and type(TextLinesRecord) == "table" and not TextLinesRecord.Ending01 then
			TextLinesRecord.Ending01 = true
			log("%s: ending=1: TextLinesRecord.Ending01 set (the final boss's door ends the escape)", map)
		end
	end
	-- the host's bot in the final boss's room: the victory screen waits for a button: closed after 4 s
	if pilot and Online.Session.role == "host" and map == "D_Boss01" then
		thread(function()
			for i = 1, 900 do
				wait(1)
				if not Current(gen) then return end
				if IsScreenOpen and IsScreenOpen("RunClear") then
					wait(4)
					if not Current(gen) then return end
					-- as a press of its close button: the screen's own input loop runs the close
					local id
					for _, c in pairs(ScreenAnchors.RunClear and ScreenAnchors.RunClear.Components or {}) do
						if type(c) == "table" and c.OnPressedFunctionName == "CloseRunClearScreen" then id = c.Id end
					end
					log("%s: the run clear screen is open: its close button %s pressed (autopilot)", map, tostring(id))
					NotifyResultsTable["ScreenInputRunClear"] = id
					notifyExistingWaiters("ScreenInputRunClear")
					return
				end
			end
		end)
	end
	local wantAssist = both:match("assist=(%w+)")
	if wantAssist and IsRunRoom(map) then
		thread(function()
			wait(6)
			for i = 1, 60 do
				if not Current(gen) then return end
				local hero = CurrentRun and CurrentRun.Hero
				if hero and not hero.IsDead and CurrentRun.CurrentRoom and IsCombatEncounterActive(CurrentRun) then
					local has = false
					for _, tr in pairs(hero.Traits or {}) do
						if tr.Name == wantAssist then has = true end
					end
					if not has then
						local ok, err = pcall(AddTraitToHero, { TraitName = wantAssist })
						log("%s: assist=%s: AddTraitToHero: %s", map, wantAssist, ok and "ok" or tostring(err))
						wait(1.5)
						if not Current(gen) then return end
					end
					for _, tr in pairs(hero.Traits or {}) do
						if tr.AddAssist and (tr.RemainingUses or 0) < 1 then tr.RemainingUses = 1 end
					end
					-- (only the wanted companion: the save's own assist keepsake would be called first)
					hero.AssistWeapons = {}
					for _, tr in pairs(hero.Traits or {}) do
						if tr.Name == wantAssist then AddAssistWeapons(hero, tr) end
					end
					local can = CanFireAssist()
					log("%s: assist=%s: CanFireAssist %s (assist weapons %d, used in this room %s)", map, wantAssist, tostring(can),
						TableLength(hero.AssistWeapons or {}), tostring(CurrentRun.CurrentRoom.UsedAssist))
					if can then
						local ok, err = pcall(DoAssist, hero)
						log("%s: assist=%s: DoAssist: %s", map, wantAssist, ok and "done" or tostring(err))
					end
					return
				end
				wait(1)
			end
			log("%s: assist=%s: no fight within 66 s", map, wantAssist)
		end)
	end
	if both:match("bag=1") and IsRunRoom(map) and Online.Session.role == "host" then
		thread(function()
			for i = 1, 40 do
				wait(1)
				if not Current(gen) then return end
				local room = CurrentRun and CurrentRun.CurrentRoom
				if room and room.Store and room.Store.SpawnedStoreItems then
					wait(4)
					if not Current(gen) then return end
					CurrentRun.ForbiddenShopItemOffered = nil
					local ok, err = pcall(CheckForbiddenShopItem, nil, nil)
					log("%s: bag=1: CheckForbiddenShopItem: %s; bags here %d", map, ok and "ok" or tostring(err),
						#(GetIdsByType({ Name = "ForbiddenShopItem" }) or {}))
					return
				end
			end
		end)
	end
	-- 0.6.19: "trove=host|guest" in the autopilot text (with jump=: that room gets an Infernal Trove) and "trove=1" in
	-- the devdown text of the guest that uses it (with trove=guest): that PC's hero uses the chest 3 s after it unlocks
	-- and again once its fight is over, through the function the game's use handler calls.
	local troveWho = pilot and pilot:match("trove=(%a+)")
	if IsRunRoom(map) and ((troveWho == "host" and Online.Session.role == "host")
		or (down and down:find("trove=1", 1, true) and Online.Session.role == "guest")) then
		thread(function()
			local used, opened, t = false, false, 0
			while Current(gen) and t < 280 do
				wait(0.5)
				t = t + 0.5
				local room = CurrentRun and CurrentRun.CurrentRoom
				local sw = room and room.ChallengeSwitch
				local enc = room and room.ChallengeEncounter
				if type(sw) == "table" and sw.ObjectId and type(enc) == "table" and sw.ReadyToUse and CheckRoomExitsReady(room) then
					local fn = _G[sw.ChallengeSwitchUseFunctionName or ""]
					if not used and not enc.InProgress and not enc.Completed then
						wait(3)
						used = true
						log("%s: trove=: this PC's hero uses the trove (%s)", map, tostring(sw.ChallengeSwitchUseFunctionName))
						if fn then thread(fn, sw, sw.ObjectId) end
					elseif used and not opened and enc.Completed and not sw.IsOpen then
						wait(2)
						opened = true
						log("%s: trove=: this PC's hero opens the trove", map)
						if fn then thread(fn, sw, sw.ObjectId) end
					end
				end
			end
		end)
	end
	-- 0.6.20: "party=host|guest" (autopilot text) and "party=1" (devdown text of the guest that takes it): the room's
	-- reward of the party (Darkness, gems, ...) is taken by that PC's hero, through the game's use of a consumable.
	if Online.Session.role == "guest" and down and down:find("party=1", 1, true) and IsRunRoom(map) then
		thread(function()
			local t = 0
			while Current(gen) and t < 280 do
				wait(0.5)
				t = t + 0.5
				for _, item in pairs(PartyModule.state.partyItems or {}) do
					if item.HadesOnlineParty == map and not item.HadesOnlineGrabbed and not item.HadesOnlineDevOpened then
						item.HadesOnlineDevOpened = true
						wait(2)
						local ok, err = pcall(PurchaseConsumableItem, CurrentRun, item, { AttachedTable = item })
						log("%s: party=1: this PC's hero takes the party's %s: %s", map, tostring(item.Name), ok and "ok" or tostring(err))
					end
				end
			end
		end)
	end
	-- 0.6.20: "fish=host|guest" (autopilot text; with jump=: that room gets a fishing spot) and "fish=1" (devdown text
	-- of the guest that fishes): 2 s after the exits open that PC's hero casts at the room's spot (the game's
	-- StartFishing) and pulls when the game says the bite is good. The door vote waits for it.
	local fishWho = pilot and pilot:match("fish=(%a+)")
	if IsRunRoom(map) and ((fishWho == "host" and P.jump == map and Online.Session.role == "host")
		or (down and down:find("fish=1", 1, true) and Online.Session.role == "guest")) then
		npcBusy = true
		thread(function()
			local t, open = 0, nil
			while Current(gen) and t < 200 do
				wait(0.5)
				t = t + 0.5
				local room = CurrentRun and CurrentRun.CurrentRoom
				if room and room.ExitsUnlocked then
					open = open or t
					local id = room.FishingPointId
					local okU, usable = pcall(IsUseable, { Id = id })
					if id and okU and usable and not room.CompletedFishing then
						wait(2)
						log("%s: fish=: this PC's hero casts at the fishing spot %s", map, tostring(id))
						CurrentRun.Hero.FishingStarted = true
						thread(StartFishing, id)
						for _ = 1, 100 do
							wait(0.1)
							local st = CurrentRun.Hero.FishingState
							if st == "Good" or st == "Perfect" then
								log("%s: fish=: the bite is %s: pulled", map, st)
								notifyExistingWaiters("FishingInput")
								break
							end
						end
						wait(6)
						log("%s: fish=: done (room's fishing completed %s, fish of this run here: %s)", map, tostring(room.CompletedFishing),
							tostring(CurrentRun.CaughtFish and TableLength(CurrentRun.CaughtFish)))
						break
					elseif t - open > 8 then
						log("%s: fish=: no usable fishing spot here (id %s, completed %s)", map, tostring(id), tostring(room.CompletedFishing))
						break
					end
				end
			end
			npcBusy = false
		end)
	end
	-- 0.6.19: "npc=<function>" (autopilot text: the host's hero; devdown text: that guest's hero): 4 s into a story
	-- room this PC's hero takes that gift of the character there, through the function the choice in the dialogue calls
	-- (SisyphusHealing / SisyphusMetaPoints / SisyphusMoney / AddRandomBouldyBlessing); a Darkness drop is picked up
	-- 2 s later. A guest first tries to give Sisyphus nectar (refused: the save is the host's). The door vote waits.
	local npcPick = (Online.Session.role == "host" and pilot and pilot:match("npc=([%w_]+)"))
		or (Online.Session.role == "guest" and down and down:match("npc=([%w_]+)")) or nil
	if npcPick and map:find("_Story01", 1, true) then
		npcBusy = true
		thread(function()
			wait(4)
			local function Find(name)
				for _, e in pairs(ActiveEnemies or {}) do
					if e.Name == name then return e end
				end
			end
			local sis, npc = Find("NPC_Sisyphus_01"), Find(npcPick:find("Bouldy", 1, true) and "NPC_Bouldy_01" or "NPC_Sisyphus_01")
			if Current(gen) and npc and type(_G[npcPick]) == "function" then
				if sis and Online.Session.role == "guest" then
					local ok, err = pcall(AttemptGift, CurrentRun, sis)
					log("%s: npc=: a gift to Sisyphus tried by this PC's hero: %s", map, ok and "returned" or tostring(err))
				end
				local item
				local baseCreate = CreateConsumableItem
				CreateConsumableItem = function(...)
					item = baseCreate(...)
					return item
				end
				local ok, err = pcall(_G[npcPick], npc, npcPick == "AddRandomBouldyBlessing" and PresetEventArgs.BouldyRandomBlessings or {})
				CreateConsumableItem = baseCreate
				log("%s: npc=%s on %s: %s (money now %s, health %s)", map, npcPick, tostring(npc.Name), ok and "ok" or tostring(err),
					tostring(CurrentRun.Money), tostring(CurrentRun.Hero and CurrentRun.Hero.Health))
				if item then
					wait(2)
					local ok2, err2 = pcall(PurchaseConsumableItem, CurrentRun, item, { AttachedTable = item })
					log("%s: npc=: the drop %s picked up: %s (Darkness in this PC's copy of the save now %s)", map, tostring(item.Name),
						ok2 and "ok" or tostring(err2), tostring(GameState and GameState.Resources and GameState.Resources.MetaPoints))
				end
				wait(4)
				log("%s: npc=: done (money now %s, health %s, Darkness %s)", map, tostring(CurrentRun.Money),
					tostring(CurrentRun.Hero and CurrentRun.Hero.Health), tostring(GameState and GameState.Resources and GameState.Resources.MetaPoints))
			else
				log("%s: npc=%s: not done (character %s)", map, npcPick, npc and "found" or "not found")
			end
			npcBusy = false
		end)
	end
	-- 0.6.18: "trait=<TraitName>": this PC's hero gets that trait 3 s into each run room (the game's AddTraitToHero),
	-- e.g. OnEnemyDeathDamageInstanceBuffTrait (Ares' on-kill buff)
	local wantTrait = both:match("trait=(%w+)")
	if wantTrait and IsRunRoom(map) and ((pilot and pilot:find("trait=", 1, true) and Online.Session.role == "host")
		or (down and down:find("trait=", 1, true) and Online.Session.role == "guest")) then
		thread(function()
			wait(3)
			if not Current(gen) then return end
			local hero = CurrentRun and CurrentRun.Hero
			if hero and not HeroHasTrait(wantTrait) then
				local ok, err = pcall(AddTraitToHero, { TraitName = wantTrait })
				log("%s: trait=%s: AddTraitToHero: %s", map, wantTrait, ok and "ok" or tostring(err))
			end
		end)
	end
	-- 0.6.17: "buyshop=first|last": 5 s after this PC's shop stands, its items are logged and the first / last boon
	-- of it is bought (the game's own bookkeeping, RemoveStoreItem; no boon menu, no obols)
	local buy = both:match("buyshop=(%a+)")
	if buy and IsRunRoom(map) then
		thread(function()
			for i = 1, 40 do
				wait(1)
				if not Current(gen) then return end
				local room = CurrentRun and CurrentRun.CurrentRoom
				local store = room and room.Store
				if store and store.SpawnedStoreItems and #store.SpawnedStoreItems > 0 then
					wait(5)
					if not Current(gen) then return end
					local names, boons, alive = {}, {}, 0
					for _, it in ipairs(store.SpawnedStoreItems) do
						if IsAlive({ Id = it.ObjectId }) then
							alive = alive + 1
							local obj = LootObjects and LootObjects[it.ObjectId]
							if obj then boons[#boons + 1] = obj end
							names[#names + 1] = obj and tostring(obj.Name) or ("item@" .. tostring(it.Cost))
						end
					end
					log("%s: buyshop: this PC's shop has %d item(s): %s; stock in the room's Store: %d", map, alive, table.concat(names, ","),
						TableLength(store.StoreOptions or {}))
					local obj = boons[buy == "last" and #boons or 1]
					if obj then
						obj.Purchased = true
						local ok, err = pcall(RemoveStoreItem, { Name = obj.Name, IsBoon = true, BoonRaritiesOverride = obj.BoonRaritiesOverride,
							StackNum = obj.StackNum })
						LootObjects[obj.ObjectId] = nil
						if ActivatedObjects then ActivatedObjects[obj.ObjectId] = nil end
						pcall(Destroy, { Id = obj.ObjectId })
						log("%s: buyshop=%s: bought %s (RemoveStoreItem: %s); stock in the room's Store now: %d", map, buy, tostring(obj.Name),
							ok and "ok" or tostring(err), TableLength(store.StoreOptions or {}))
					else
						log("%s: buyshop=%s: no boon in this PC's shop", map, buy)
					end
					return
				end
			end
		end)
	end
	if both:match("steal=1") and IsRunRoom(map) then
		thread(function()
			for i = 1, 90 do
				wait(1)
				if not Current(gen) then return end
				if #(GetIdsByType({ Name = "ForbiddenShopItem" }) or {}) > 0 then
					wait(5)
					if not Current(gen) then return end
					log("%s: steal=1: this PC's hero takes Charon's forbidden item (ForbiddenShopItemTaken)", map)
					local ok, err = pcall(ForbiddenShopItemTaken, nil, {})
					log("%s: steal=1: ForbiddenShopItemTaken returned: %s", map, ok and "ok" or tostring(err))
					return
				end
			end
		end)
	end
	if both:match("card=1") and map == "CharonFight01" and Online.Session.role == "host" then
		thread(function()
			for i = 1, 600 do
				wait(1)
				if not Current(gen) then return end
				if #(GetIdsByType({ Name = "CharonStoreDiscount" }) or {}) > 0 then
					wait(4)
					if not Current(gen) then return end
					log("%s: card=1: the host's hero takes Charon's card (AddTraitToHero DiscountTrait, LeaveCharonFight)", map)
					pcall(AddTraitToHero, { TraitName = "DiscountTrait" })
					local ok, err = pcall(LeaveCharonFight, nil, {})
					log("%s: card=1: LeaveCharonFight returned: %s", map, ok and "ok" or tostring(err))
					return
				end
			end
		end)
	end
	if map == "DeathArea" or map == "RoomPreRun" then st.guestRunRooms = 0 end
	if pilot then
		if map == "RoomPreRun" then
			thread(Courtyard, gen, map)
		elseif map == "DeathArea" then
			thread(House, gen, map)
		elseif IsRunRoom(map) and Online.Session.role ~= "guest" then
			st.roomsInRun = st.roomsInRun + 1
			log("%s: run room %d", map, st.roomsInRun)
			thread(RunRoom, gen, map)
		end
	end
	-- stage 2, guest: fight the mirrors / stand next to them / god / follow the host's downing
	if down and IsRunRoom(map) and Online.Session.role == "guest" and (D.fight or D.approach or D.god or D.followDown) then
		thread(function()
			wait(3)
			local hero = CurrentRun and CurrentRun.Hero
			if D.god then GodOn(hero, map) end
			local hostDownFor = 0
			while Current(gen) do
				hero = CurrentRun and CurrentRun.Hero
				local downed
				if D.revive then
					for coop, puppet in CoopPlayers.AdditionalHeroesIterator() do
						if puppet and puppet.HadesOnlineDown and puppet.ObjectId then downed = { coop = coop, unit = puppet.ObjectId } end
					end
				end
				if downed and hero and not hero.IsDead and hero.ObjectId then
					local l = GetLocation({ Id = downed.unit })
					if l and l.X then Teleport({ Id = hero.ObjectId, OffsetX = l.X + 70, OffsetY = l.Y }) end
					if st.reviveFor ~= downed.unit then
						st.reviveFor = downed.unit
						log("%s (guest): revive=1: standing next to downed player %d (hold E to revive)", map,
							Online.NetIdOfCoop(downed.coop))
					end
				elseif hero and not hero.IsDead then
					st.reviveFor = nil
					if D.fight then
						FightStep(hero, ActiveEnemies, "guest")
					elseif D.approach then
						local target = Nearest(ActiveEnemies, hero.ObjectId)
						-- real attacks come from hd.ps1 with the cursor right of the screen centre:
						-- the hero stands 110 units left of the target (screen-aligned world axes)
						if target then
							local tl = GetLocation({ Id = target.ObjectId })
							if tl and tl.X then Teleport({ Id = hero.ObjectId, OffsetX = tl.X - 110, OffsetY = tl.Y }) end
						end
					end
				end
				if D.followDown and hero and not hero.IsDead and (st.guestRunRooms or 0) >= D.dieRoom then
					local hp = CoopPlayers.GetHero(Online.CoopIndexOf(1))
					hostDownFor = (hp and hp.HadesOnlineDown) and hostDownFor + 1 or 0
					if hostDownFor >= 10 then
						hostDownFor = -1000
						log("%s (guest): the host has been down for 3 s: health -> 0, KillHero (dieonhostdown=1)", map)
						hero.Health = 0
						KillHero(hero, {})
					end
				end
				wait(D.fight and 0.3 or (D.approach and 0.8 or 0.3))
			end
		end)
	end
	if down and down:find("keys=1") then
		thread(function()
			local prev, prevAmmo, prevLodged = {}, nil, nil
			local controls = { "Attack1", "Attack2", "Attack3", "Rush" }
			while Current(gen) do
				for _, c in ipairs(controls) do
					local okC, isDown = pcall(IsControlDown, { Name = c })
					isDown = okC and isDown and true or false
					if isDown ~= (prev[c] or false) then
						prev[c] = isDown
						if isDown then log("%s: keys: control %s pressed (real input)", map, c) end
					end
				end
				local hero = CurrentRun and CurrentRun.Hero
				if hero and hero.ObjectId then
					local okA, ammo = pcall(GetWeaponProperty, { Id = hero.ObjectId, WeaponName = "RangedWeapon", Property = "Ammo" })
					ammo = okA and ammo or nil
					if ammo ~= prevAmmo then
						log("%s: keys: cast ammo %s -> %s", map, tostring(prevAmmo), tostring(ammo))
						prevAmmo = ammo
					end
					local lodged = 0
					for _, e in pairs(ActiveEnemies or {}) do
						if type(e) == "table" and e.HadesOnlineMirror and type(e.StoredAmmo) == "table" then
							lodged = lodged + TableLength(e.StoredAmmo)
						end
					end
					if lodged ~= prevLodged then
						log("%s: keys: cast ammo lodged in mirrors: %s", map, tostring(lodged))
						prevLodged = lodged
					end
				end
				wait(0.02)
			end
		end)
	end
	if down and IsRunRoom(map) and Online.Session.role == "guest" then
		thread(function()
			wait(12)
			if not Current(gen) then return end
			local room = CurrentRun and CurrentRun.CurrentRoom
			local enc = room and room.Encounter
			log("%s (guest): 12 s after the load: encounter %s in progress %s, exits unlocked %s, active enemies %d; "
				.. "waits: %s", map, tostring(enc and enc.Name), tostring(enc and enc.InProgress),
				tostring(room and room.ExitsUnlocked), TableLength and TableLength(ActiveEnemies or {}) or -1, PendingWaits())
		end)
	end
	-- 0.6.4 devdown "effecttest=1"
	if down and D.effecttest and IsRunRoom(map) and Online.Session.role == "guest" then
		thread(function()
			local target
			for _ = 1, 60 do
				if not Current(gen) then return end
				for id, e in pairs(ActiveEnemies or {}) do
					if e.HadesOnlineMirror and not e.IsDead and not e.IsBoss then target = e break end
				end
				if target then break end
				wait(0.5)
			end
			if not target then return end
			wait(2)
			local hero = CurrentRun and CurrentRun.Hero
			local weapon
			for w in pairs(hero and hero.Weapons or {}) do
				if WeaponData and WeaponData[w] and not w:find("Ranged") and not w:find("Rush") then weapon = w break end
			end
			for _, eff in ipairs({ "DemeterSlow", "ReduceDamageOutput", "ZeusAttackPenalty", "OnHitStun", "DelayedKnockback",
				"IncreaseDamageTaken", "DelayedDamage" }) do
				if not Current(gen) or target.IsDead then return end
				local ok, err = pcall(ApplyEffectFromWeapon, { WeaponName = weapon, EffectName = eff, Id = hero.ObjectId,
					DestinationId = target.ObjectId })
				wait(0.3)
				log("%s (guest): effecttest %s from %s on mirror %s: call %s, on the mirror now: %s", map, eff, tostring(weapon),
					tostring(target.HadesOnlineMirror), ok and "ok" or tostring(err),
					tostring(target.ActiveEffects and target.ActiveEffects[eff]))
			end
		end)
	end
	-- 0.6.0 devdown "vote=host|random": the guest takes part in the door vote (SyncParty)
	if down and D.vote and IsRunRoom(map) and Online.Session.role == "guest" then
		thread(function()
			local Party = PartyModule
			local t = 0
			while Current(gen) and t < 600 do
				local ps = Party.state
				-- shop=1: stand next to the cheapest affordable item of this PC's own shop
				local shopping = false
				local store = CurrentRun and CurrentRun.CurrentRoom and CurrentRun.CurrentRoom.Store
				if D.shop and ps.applied and not ps.chosen and store and type(store.SpawnedStoreItems) == "table"
					and #store.SpawnedStoreItems > 0 then
					st.shopFor = st.shopFor or { gen = gen, t = 0, money = CurrentRun.Money }
					if st.shopFor.gen ~= gen then st.shopFor = { gen = gen, t = 0, money = CurrentRun.Money } end
					local sf = st.shopFor
					if not sf.at then
						local best
						for _, it in ipairs(store.SpawnedStoreItems) do
							if it.Cost and it.Cost <= (CurrentRun.Money or 0) and (not best or it.Cost < best.Cost) then best = it end
						end
						if best then
							sf.at = best.ObjectId
							local l = GetLocation({ Id = best.ObjectId })
							Teleport({ Id = CurrentRun.Hero.ObjectId, OffsetX = l.X, OffsetY = l.Y + 90 })
							log("%s (guest): shop=1: standing next to item %s (cost %s, obols %s): press E to buy", map,
								tostring(best.ObjectId), tostring(best.Cost), tostring(CurrentRun.Money))
						else
							log("%s (guest): shop=1: %d item(s), none affordable with %s obols", map, #store.SpawnedStoreItems,
								tostring(CurrentRun.Money))
							sf.at = -1
						end
					end
					sf.t = sf.t + 1
					shopping = sf.at ~= -1 and (CurrentRun.Money or 0) >= (sf.money or 0) and sf.t < 120
					if not shopping and sf.at ~= -1 and not sf.logged then
						sf.logged = true
						log("%s (guest): shop=1: obols %s -> %s, voting", map, tostring(sf.money), tostring(CurrentRun.Money))
					end
				end
				-- take=1: open the own reward (the game's menu), vote once it is taken
				local opened = false
				if D.hold > 0 and (st.guestRunRooms or 0) >= D.hold and not st.held and not IsEmpty(ActivatedObjects or {}) then
					for id, obj in pairs(ActivatedObjects or {}) do
						if obj and type(obj.Name) == "string" and LootData and LootData[obj.Name] then
							st.held = map
							obj.HadesOnlineDevOpened = true
							thread(HandleLootPickup, CurrentRun, obj)
							log("%s (guest): hold=%d: own %s menu opened, never chosen", map, D.hold, tostring(obj.Name))
							return
						end
					end
				end
				if D.take and not ps.chosen and not IsEmpty(ActivatedObjects or {}) then
					for id, obj in pairs(ActivatedObjects or {}) do
						if obj and not obj.HadesOnlineDevOpened and type(obj.Name) == "string" and LootData and LootData[obj.Name] then
							obj.HadesOnlineDevOpened = true
							AutoTakeLoot(obj, "guest", map)
						elseif obj and not obj.HadesOnlineDevOpened and not (ConsumableData and ConsumableData[obj.Name]) then
							-- 0.6.6: not a reward (a healing fountain, ...): the bot neither walks there nor uses it
							-- (before: it stood in the fountain, and its vote waited minutes)
							obj.HadesOnlineDevOpened = true
							ActivatedObjects[id] = nil
							log("%s (guest): take=1: %s (%s) is not a reward to take: skipped", map, tostring(obj.Name), tostring(id))
						elseif obj and not obj.HadesOnlineDevOpened and CurrentRun.Hero then
							-- 0.6.5: obols, a heart, ...: picked up by walking over them; the hero goes there
							obj.HadesOnlineDevOpened = true
							pcall(Teleport, { Id = CurrentRun.Hero.ObjectId, DestinationId = id })
							-- 0.6.6: these need the use button (E): the game's own use of a consumable
							local how = "walked onto"
							if ConsumableData and ConsumableData[obj.Name] and PurchaseConsumableItem then
								wait(0.3)
								local ok, err = pcall(PurchaseConsumableItem, CurrentRun, obj, {})
								how = ok and "used" or ("use FAILED (" .. tostring(err) .. ")")
							end
							log("%s (guest): take=1: %s own reward %s (%s)", map, how, tostring(obj.Name), tostring(id))
						end
					end
					opened = true
				end
				if D.take and IsScreenOpen and IsScreenOpen("BoonMenu") then opened = true end
				if not opened and not shopping and ps.applied and ps.doors and not ps.chosen and not (t < 500 and TrovePending()) then
					local dropped = {}
					for id, obj in pairs(ActivatedObjects or {}) do
						if obj and type(obj.Name) == "string" and LootData and LootData[obj.Name] then pcall(SetTraitsOnLoot, obj) end
						dropped[#dropped + 1] = tostring(obj and obj.Name) .. "(" .. tostring(id) .. ")"
						pcall(Destroy, { Id = id })
						ActivatedObjects[id] = nil
					end
					if #dropped > 0 then log("%s (guest): own room reward dropped (not taken): %s", map, table.concat(dropped, ",")) end
					-- 0.6.5 "vote=none": takes its reward, never votes (the host's vote deadline)
					if D.vote == "none" then
						log("%s (guest): vote=none: not voting", map)
						return
					end
					local target
					if D.vote == "host" then
						target = ps.votes[1]
					else
						local ids = {}
						for id in pairs(ps.doors) do ids[#ids + 1] = id end
						table.sort(ids)
						target = ids[math.random(#ids)]
					end
					local door = target and Party.LocalDoor(target)
					if door then
						wait(0.5 + math.random() * 2)
						if D.walkdoor and st.walked ~= map then
							st.walked = map
							local hero = CurrentRun.Hero
							local function Dist()
								local a, b = GetLocation({ Id = hero.ObjectId }), GetLocation({ Id = door.ObjectId })
								return (a and b) and math.floor(math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2)) or -1
							end
							local d0 = Dist()
							pcall(Move, { Id = hero.ObjectId, DestinationId = door.ObjectId, SuccessDistance = 100 })
							wait(12)
							log("%s (guest): walkdoor=1: walked toward door %s: distance %d -> %d%s", map, tostring(target), d0, Dist(),
								Dist() <= 250 and " (REACHED)" or " (NOT reached)")
							pcall(Stop, { Id = hero.ObjectId })
						end
						if D.door then
							local hero = CurrentRun.Hero
							local l = GetLocation({ Id = door.ObjectId })
							Teleport({ Id = hero.ObjectId, OffsetX = l.X, OffsetY = l.Y + 120 })
							log("%s (guest): door=1: standing at door %s (%s): press E to vote", map, tostring(target),
								tostring(Party.DoorText(ps.doors[target])))
							return
						end
						log("%s (guest): vote=%s: using door %s", map, D.vote, tostring(target))
						AttemptUseDoor(door)
						-- 0.6.6: a host reroll of the voted door clears the vote: vote again then
						local w = 0
						while Current(gen) and not ps.chosen and ps.myVote ~= nil and w < 400 do
							wait(0.5)
							w = w + 1
						end
						if not (Current(gen) and not ps.chosen and ps.myVote == nil and w < 400) then return end
						log("%s (guest): own vote cleared (the host rerolled that door): voting again", map)
					end
				end
				wait(0.5)
				t = t + 1
			end
		end)
	end
	-- devdown "gates=1": the guest uses the map-changing functions itself, the way
	-- the interactions call them (each must only show the "host decides" text).
	if down and down:find("gates=1") and Online.Session.role == "guest" then
		thread(function()
			wait(9)
			if not Current(gen) then return end
			local hero = CurrentRun and CurrentRun.Hero
			if map == "RoomPreRun" then
				log("%s (guest): gates: UseEscapeDoor (the courtyard window)", map)
				UseEscapeDoor({ ObjectId = hero and hero.ObjectId }, {})
				log("%s (guest): gates: DeathAreaSwitchRoom to DeathArea", map)
				DeathAreaSwitchRoom({ ObjectId = hero and hero.ObjectId }, { Name = "DeathArea" })
			elseif map == "DeathArea" then
				log("%s (guest): gates: DeathAreaSwitchRoom to RoomPreRun", map)
				DeathAreaSwitchRoom({ ObjectId = hero and hero.ObjectId }, { Name = "RoomPreRun", HeroStartPoint = 40009, HeroEndPoint = 40012 })
			elseif IsRunRoom(map) then
				for _, door in pairs(OfferedExitDoors or {}) do
					log("%s (guest): gates: AttemptUseDoor to %s", map, tostring(door.Room and door.Room.Name))
					AttemptUseDoor(door)
					log("%s (guest): gates: LeaveRoom to %s", map, tostring(door.Room and door.Room.Name))
					LeaveRoom(CurrentRun, door)
					break
				end
			end
		end)
	end
	if down and map == "RoomPreRun" and Online.Session.role == "guest" and not D.weaponDone then
		-- 0.6.6: test bots fight with the sword unless "weapon=<Name>" / "weapon=none" (the bow was slow)
		local weapon = down:match("weapon=(%w+)") or "SwordWeapon"
		if weapon ~= "none" then
			D.weaponDone = true
			thread(function()
				wait(3)
				WaitInput(30)
				for _, kit in pairs(MapState and MapState.WeaponKits or {}) do
					if kit and kit.Name == weapon then
						log("%s: devdown weapon=%s: PickupWeaponKit (the courtyard rack's own function)", map, weapon)
						PickupWeaponKit(kit)
						return
					end
				end
				log("%s: devdown weapon=%s: no such weapon kit on this map", map, weapon)
			end)
		end
	end
	if down and IsRunRoom(map) and Online.Session.role == "guest" and not D.done then
		st.guestRooms = st.guestRooms + 1
		if st.guestRooms == D.room then
			D.done = true
			thread(function()
				wait(D.delay)
				if not Current(gen) then return end
				local hero = CurrentRun and CurrentRun.Hero
				if not hero then return end
				log("%s: devdown: health %s -> 0, KillHero on the local hero", map, tostring(hero.Health))
				hero.Health = 0
				KillHero(hero, {})
			end)
		end
	end
end

function Dev.Init()
	if not pilot and not down then return false end
	-- 0.6.21 "growth" (autopilot text): the rule "Room rewards: only run growth" is on for this test (in memory only:
	-- the settings file of this PC is not written)
	if pilot and pilot:find("growth", 1, true) then
		local baseGet = DevSettings.Get
		DevSettings.Get = function(key, ...)
			if key == "growthOnly" then return 1 end
			return baseGet(key, ...)
		end
		log("growth: the rule 'only run growth' is on for this test")
	end
	-- 0.6.20 "goldurn" (autopilot text): the host's game makes every urn it may a valuable one (the game's own
	-- chance multiplier of a mutator, for the length of its HandleBreakableSwap)
	if pilot and pilot:find("goldurn", 1, true) then
		Online.Deferred.WhenDefined("dev goldurn", { "HandleBreakableSwap" }, function()
			local base = HandleBreakableSwap
			HandleBreakableSwap = function(room, ...)
				if Online.Session.role ~= "host" or not (GameState and GameState.ActiveMutators) then return base(room, ...) end
				GameState.ActiveMutators.HadesOnlineDev = { BreakableChanceMultiplier = 1000 }
				local ok, err = pcall(base, room, ...)
				GameState.ActiveMutators.HadesOnlineDev = nil
				log("goldurn: this room's urns rolled with the chance x1000: %s", ok and "ok" or tostring(err))
			end
		end)
	end
	Online.Deferred.WhenDefined("dev autopilot", { "OnAnyLoad" }, function()
		OnAnyLoad { function(triggerArgs) OnMap(triggerArgs and triggerArgs.name) end }
	end)
	-- 0.6.14: with the autopilot, a dialogue that waits for a key (a boss's intro, its phase lines) goes on by
	-- itself after a moment: a test needs no mouse click and no window in front. Not a choice (it has its own wait).
	if pilot then
		local at, said = 0, 0
		Online.Ticker.Add("dev dialogue", function()
			local now = OnlineTimeMs()
			if now - at < 700 then return end
			at = now
			if _eventListeners and _eventListeners["NarrativeLineNextInput"] then
				said = said + 1
				if said <= 5 then log("a dialogue line waits for a key: advanced (autopilot; #%d)", said) end
				pcall(notifyExistingWaiters, "NarrativeLineNextInput")
			end
		end)
	end
	log("DEV switches: autopilot %s (rooms=%d runs=%d die=%s start=%d mode=%s god=%s timeout=%d kill=%s weapon=%s jump=%s), devdown %s "
		.. "(room=%d delay=%d%s fight=%s approach=%s god=%s dieonhostdown=%s dieroom=%d; host hostdown=%d alldown=%d)", pilot and "ON" or "off", P.rooms, P.runs,
		tostring(P.die), P.start, P.mode, tostring(P.god), P.timeout, tostring(P.kill), tostring(P.weapon), tostring(P.jump), down and "ON" or "off",
		D.room, D.delay, D.done and " nodown" or "", tostring(D.fight), tostring(D.approach), tostring(D.god), tostring(D.followDown), D.dieRoom, P.downat, P.alldownat)
	return true
end

return Dev
