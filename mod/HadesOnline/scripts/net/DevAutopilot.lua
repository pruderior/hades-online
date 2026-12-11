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

local Online = ModRequire "Online.lua"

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
}
local D = { room = num(down, "room", 2), delay = num(down, "delay", 6), done = false }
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
	if name:find("Boss") or door.ForceRoomName == "D_Boss01" then return nil end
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
	end
end

local function RunRoom(gen, map)
	wait(4)
	local t, moved, lastStatus, released, completedFor = 0, false, 0, false, 0
	while Current(gen) and t < 300 do
		local room = CurrentRun and CurrentRun.CurrentRoom
		local enc = room and room.Encounter
		local killed = 0
		for id, enemy in pairs(RequiredKillEnemies or {}) do
			if not enemy.IsDead then
				killed = killed + 1
				thread(Kill, enemy, {})
			end
		end
		if killed > 0 then log("%s: Kill() for %d required enemies", map, killed) end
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
				local names = {}
				for id, obj in pairs(ActivatedObjects or {}) do
					names[#names + 1] = tostring(obj and obj.Name) .. "(" .. tostring(id) .. ")"
					pcall(Destroy, { Id = id })
					ActivatedObjects[id] = nil
				end
				log("%s: encounter completed; reward(s) removed (not taken): %s; UnlockRoomExits", map,
					#names > 0 and table.concat(names, ",") or "none")
				thread(UnlockRoomExits, CurrentRun, room)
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
			if s and (not bestScore or s > bestScore) then best, bestScore = door, s end
		end
		if room and room.ExitsUnlocked and best and IsInputAllowed({}) then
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
			AttemptUseDoor(best)
			-- AttemptUseDoor gives up silently when the door is not ready (CannotUseDoorPresentation);
			-- then the game's LeaveRoom, which the door would have called.
			wait(8)
			if Current(gen) then
				log("%s: still here 8 s after AttemptUseDoor: LeaveRoom to %s", map, tostring(best.Room.Name))
				LeaveRoom(CurrentRun, best)
			end
			return
		end
		wait(1)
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
	OnlineStash(RUNS_STASH, runs + 1)
	st.roomsInRun = 0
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
		local weapon = down:match("weapon=(%w+)")
		if weapon then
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
	Online.Deferred.WhenDefined("dev autopilot", { "OnAnyLoad" }, function()
		OnAnyLoad { function(triggerArgs) OnMap(triggerArgs and triggerArgs.name) end }
	end)
	log("DEV switches: autopilot %s (rooms=%d runs=%d die=%s start=%d), devdown %s (room=%d delay=%d)",
		pilot and "ON" or "off", P.rooms, P.runs, tostring(P.die), P.start, down and "ON" or "off", D.room, D.delay)
	return true
end

return Dev
