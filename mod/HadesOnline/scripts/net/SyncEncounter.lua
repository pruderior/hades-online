--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- 0.6.18: an encounter's own scripts, the same for every player. Loaded in the "Online" gamemode after SyncWorld.
-- The encounter runs on the host (SyncRoom's EncounterGate); a guest's copy of its events never runs, so whatever
-- those events show was the host's alone.
--
--   * the objectives panel ("Objective"): the encounter objectives of the host (the survival countdown, Erebus'
--     "don't get hit", the kill race against Thanatos, the trove's timer) are shown on every guest: the set, each
--     value change, done and failed.
--   * the start and end presentations ("EncPres"): the survival / Erebus / trove alarm (Hades' voice, the tolls, the
--     red screen), Erebus' music, Thanatos' arrival (green screen, "DEATH APPROACHES", his music).
--   * Erebus' "don't get hit" counts for the party ("EncHurt"): a hit on ANY player's hero fails it (the objective
--     fails on every PC, the reward becomes the consolation prize). Before, only the host's hero counted.
--   * Thanatos' Centaur Heart: when the party wins the race, every guest gets a heart of its own.
--

local Online = ModRequire "Online.lua"
local CoopPlayers = ModRequire "../coop/CoopPlayers.lua"

local SyncEncounter = {}
local SyncRoom

local state = {
	installed = false,
	map = nil,
	fromHost = nil,   -- guest: the objective whose failure the host has just reported (not this PC's own hero's hit)
	nested = false,   -- host: the next SurvivalEncounterStartPresentation is part of a presentation already sent
	partyHit = nil,   -- host: the map in which a guest's hero was hit during an Erebus encounter
	hurtSent = nil,   -- guest: the map for which EncHurt was sent
	early = {},       -- guest: [map] = { messages that came before this PC had loaded that map }
	counts = {},
}
SyncEncounter.state = state

local function log(fmt, ...)
	OnlineLog("[encounter] " .. string.format(fmt, ...))
end

local function Count(key)
	state.counts[key] = (state.counts[key] or 0) + 1
	return state.counts[key]
end

local function Session() return Online.Session end
local function Connected()
	local s = Session()
	return s:IsConnected() and not s.offlineTest
end
local function IsHost() return Session().role == "host" and Connected() end
local function IsGuest() return Session().role == "guest" and Connected() and SyncRoom ~= nil and SyncRoom.Following() end
local function InRunRoom() return SyncRoom ~= nil and SyncRoom.InRunRoom() end
local function Send(msgType, d)
	d.map = state.map
	return Session():Send(msgType, d, true)
end

local function Wrap(name, fn)
	local base = _G[name]
	if type(base) ~= "function" then
		log("cannot wrap %s: not defined", name)
		return nil
	end
	_G[name] = function(...) return fn(base, ...) end
	return base
end

local function Encounter()
	local room = CurrentRun and CurrentRun.CurrentRoom
	return room and room.Encounter, room
end

---------------------------------------------------------------- objectives

-- The objective sets an encounter shows, and the set each objective belongs to.
local SETS = { SurvivalChallenge = true, PerfectClear = true, ThanatosChallenge = true, TimeChallenge = true }
local SET_OF = {
	SurvivalChallenge = "SurvivalChallenge", PerfectClear = "PerfectClear", PerfectClearCleanup = "PerfectClear",
	ThanatosKills = "ThanatosChallenge", PlayerKills = "ThanatosChallenge",
	TimeChallenge = "TimeChallenge", TimeChallengeValue = "TimeChallenge", TimeChallengeReward = "TimeChallenge",
}

local function Active(name)
	return CurrentRun and type(CurrentRun.ActiveObjectives) == "table" and CurrentRun.ActiveObjectives[name] or nil
end

local function HostObjective(d)
	if not IsHost() or not InRunRoom() then return end
	if Send("Objective", d) then
		Count("objectiveSent")
		if Count("objectiveSent:" .. tostring(d.k)) <= 3 then
			log("host: objective %s %s%s sent to the guests", tostring(d.k), tostring(d.nm), d.v ~= nil and (" = " .. tostring(d.v)) or "")
		end
	end
end

local function ShowSet(name)
	if type(ObjectiveSetData) ~= "table" or not ObjectiveSetData[name] then return false end
	-- (the game's own check first; it refuses while another set is up: the encounter's set replaces it, as on the host
	-- where the encounter's events show it at their start)
	local ok, shown = pcall(CheckObjectiveSet, name)
	if not (ok and shown) then
		ObjectiveSetData[name].ObjectiveIndex = nil
		thread(function() pcall(ShowObjectiveSet, name) end)
	end
	return true
end

local function ApplyObjective(d)
	local name = d.nm
	if type(name) ~= "string" then return end
	if d.k == "set" then
		if not SETS[name] then return end
		ShowSet(name)
		Count("objectiveSet")
		log("guest: the host's encounter objectives %s are shown here", name)
		return
	end
	local set = SET_OF[name]
	if not set then return end
	thread(function()
		if not Active(name) then
			-- this PC came into the room after the set went up on the host
			if GameState and GameState.ActiveObjectiveSet ~= set then
				ShowSet(set)
				log("guest: objective %s without its set here: %s shown now", name, set)
			end
			wait(0.3)
			if not Active(name) then return end
		end
		local ok, err = true, nil
		if d.k == "upd" then
			ok, err = pcall(UpdateObjective, name, d.key, d.v, d.pu and { Pulse = true } or nil)
			local enc = Encounter()
			if enc and d.key == "RemainingSeconds" and type(d.v) == "number" then enc.RemainingTime = d.v end
		elseif d.k == "desc" then
			ok, err = pcall(UpdateObjectiveDescription, name, d.d, d.key, d.v)
			local enc = Encounter()
			if enc and (d.key == "ThanatosKills" or d.key == "PlayerKills") and type(d.v) == "number" then enc[d.key] = d.v end
		end
		if d.k == "ok" then
			thread(function() pcall(MarkObjectiveComplete, name) end)
		elseif d.k == "fail" then
			local o = Active(name)
			local wasActive = o and o.Status == "Active"
			log("guest: the host's objective %s failed%s", name, wasActive and "" or " (already over here)")
			thread(function()
				state.fromHost = name -- (read by the wrap as the call starts)
				pcall(MarkObjectiveFailed, name)
			end)
			-- Hades' words for it, as on the PC whose hero was hit
			if wasActive and name == "PerfectClear" and type(PerfectClearObjectiveFailedPresentation) == "function" then
				thread(function() pcall(PerfectClearObjectiveFailedPresentation, CurrentRun) end)
			end
		end
		Count("objectiveApplied")
		if not ok then log("guest: objective %s %s failed: %s", tostring(d.k), name, tostring(err)) end
	end)
end

---------------------------------------------------------------- presentations

local function HostPres(d)
	if not IsHost() or not InRunRoom() then return end
	if Send("EncPres", d) then
		Count("presSent")
		log("host: encounter presentation %s sent to the guests", tostring(d.k))
	end
end

local function Run(name, ...)
	local fn = _G[name]
	if type(fn) ~= "function" then return end
	local args = { ... }
	thread(function()
		local ok, err = pcall(fn, table.unpack(args))
		log("guest: the host's %s here: %s", name, ok and "done" or tostring(err))
	end)
end

local function Heart(d)
	local hero = CoopPlayers.GetHero(1)
	if not hero or not hero.ObjectId then return end
	local ok, err = pcall(function()
		local id = SpawnObstacle({ Name = "RoomRewardMaxHealthDrop", DestinationId = hero.ObjectId, Group = "Standing",
			OffsetX = 120, OffsetY = -60 })
		local item = CreateConsumableItem(id, "RoomRewardMaxHealthDrop", 0)
		ActivatedObjects[item.ObjectId] = item
		ApplyUpwardForce({ Id = id, Speed = 450 })
		PlaySound({ Name = "/Leftovers/World Sounds/TrainingMontageWhoosh", Id = id })
	end)
	log("guest: the party won the race against Thanatos: a Centaur Heart of this PC's own: %s", ok and "spawned" or tostring(err))
end

local function ApplyPres(d)
	local enc = Encounter()
	if not enc then return end
	Count("presApplied")
	if d.k == "sv" then
		Run("SurvivalEncounterStartPresentation", enc, d.tt, d.cg, d.cf, d.pv, d.ov)
	elseif d.k == "pcs" then
		Run("PerfectClearEncounterStartPresentation", enc)
	elseif d.k == "pce" then
		Run("PerfectClearEncounterEndPresentation", enc)
	elseif d.k == "th" then
		-- the arrival only: the pan to him and his words are the host's dialogue; the combat UI comes back by itself
		local fn = _G.ThanatosPreSpawnPresentation
		if type(fn) ~= "function" then return end
		local map = state.map
		thread(function()
			local ok, err = pcall(fn, enc)
			log("guest: the host's ThanatosPreSpawnPresentation here: %s", ok and "done" or tostring(err))
			wait(3.0)
			if state.map == map then pcall(ShowCombatUI, "ThanatosIntro") end
		end)
	elseif d.k == "ths" then
		Run("ThanatosEncounterStartPresentation", enc)
	elseif d.k == "heart" then
		Heart(d)
	end
end

---------------------------------------------------------------- Erebus: a hit on any player

local function OnEncHurt(d, session)
	if session.role ~= "host" or d.map ~= state.map then return end
	local enc = Encounter()
	if not enc or enc.EncounterType ~= "PerfectClear" or enc.Completed then return end
	if state.partyHit == state.map then return end
	state.partyHit = state.map
	log("host: player %s's hero was hit in the Erebus encounter: failed for the party (the reward becomes the consolation prize)",
		tostring(d.p))
	local o = Active("PerfectClear")
	if o and o.Status == "Active" then
		thread(function() pcall(MarkObjectiveFailed, "PerfectClear") end) -- (its wrap tells every guest)
		thread(function() pcall(PerfectClearObjectiveFailedPresentation, CurrentRun) end)
	else
		-- the host's own hero was hit before: the guests know already
	end
end

---------------------------------------------------------------- messages

local function Apply(kind, d)
	if kind == "Objective" then ApplyObjective(d) else ApplyPres(d) end
end

local function OnHostMessage(kind, d, session)
	if session.role ~= "guest" or d.p ~= 1 then return end
	if d.map ~= state.map or not IsGuest() then
		-- for a room this PC has not loaded yet: kept until it has
		if type(d.map) == "string" and d.map ~= state.map then
			local list = state.early[d.map] or {}
			state.early[d.map] = list
			if #list < 60 then list[#list + 1] = { kind = kind, d = d } end
		end
		return
	end
	Apply(kind, d)
end

local function ReplayEarly(map)
	local list = state.early[map]
	state.early = {}
	if not list or #list == 0 then return end
	thread(function()
		wait(2.0)
		if state.map ~= map or not IsGuest() then return end
		log("guest: %d encounter message(s) of the host came before this PC had loaded %s: played now", #list, tostring(map))
		-- (of a countdown only its last value)
		local lastUpd = {}
		for i, m in ipairs(list) do
			if m.kind == "Objective" and m.d.k == "upd" then lastUpd[tostring(m.d.nm)] = i end
		end
		for i, m in ipairs(list) do
			if not (m.kind == "Objective" and m.d.k == "upd" and lastUpd[tostring(m.d.nm)] ~= i) then
				pcall(Apply, m.kind, m.d)
				wait(0.05)
			end
		end
	end)
end

---------------------------------------------------------------- install

local function Install()
	if state.installed or type(CheckObjectiveSet) ~= "function" or type(MarkObjectiveFailed) ~= "function" then return end
	state.installed = true
	-- the objectives panel
	Wrap("CheckObjectiveSet", function(base, name, ...)
		local shown = base(name, ...)
		if shown and SETS[name or ""] then HostObjective({ k = "set", nm = name }) end
		return shown
	end)
	Wrap("UpdateObjective", function(base, name, key, value, args, ...)
		if SET_OF[name or ""] and Active(name) then
			HostObjective({ k = "upd", nm = name, key = key, v = value, pu = type(args) == "table" and args.Pulse and 1 or nil })
		end
		return base(name, key, value, args, ...)
	end)
	Wrap("UpdateObjectiveDescription", function(base, name, description, key, value, ...)
		if SET_OF[name or ""] and Active(name) then
			HostObjective({ k = "desc", nm = name, d = description, key = key, v = value })
		end
		return base(name, description, key, value, ...)
	end)
	Wrap("MarkObjectiveComplete", function(base, name, ...)
		local o = SET_OF[name or ""] and Active(name)
		if o and o.Status == "Active" then HostObjective({ k = "ok", nm = name }) end
		return base(name, ...)
	end)
	Wrap("MarkObjectiveFailed", function(base, name, ...)
		local fromHost = state.fromHost == name
		state.fromHost = nil
		local o = SET_OF[name or ""] and Active(name)
		if o and o.Status == "Active" then
			HostObjective({ k = "fail", nm = name })
			-- a guest's own hero was hit in the Erebus encounter (the game fails the objective on this PC): the party's
			if name == "PerfectClear" and not fromHost and IsGuest() and InRunRoom() and state.hurtSent ~= state.map then
				state.hurtSent = state.map
				Send("EncHurt", {})
				log("guest: this PC's hero was hit in the Erebus encounter: told the host (it fails for the party)")
			end
		end
		return base(name, ...)
	end)
	-- the presentations
	Wrap("SurvivalEncounterStartPresentation", function(base, eventSource, tollTimes, colorGrade, colorFx, playerLines, opponentLines, ...)
		local nested = state.nested
		state.nested = false
		if not nested then
			HostPres({ k = "sv", tt = tollTimes, cg = colorGrade, cf = colorFx, pv = playerLines, ov = opponentLines })
		end
		return base(eventSource, tollTimes, colorGrade, colorFx, playerLines, opponentLines, ...)
	end)
	Wrap("PerfectClearEncounterStartPresentation", function(base, ...)
		HostPres({ k = "pcs" })
		state.nested = true -- (its own call of the survival presentation is part of it)
		return base(...)
	end)
	Wrap("PerfectClearEncounterEndPresentation", function(base, ...)
		HostPres({ k = "pce" })
		return base(...)
	end)
	Wrap("ThanatosPreSpawnPresentation", function(base, ...)
		HostPres({ k = "th" })
		return base(...)
	end)
	Wrap("ThanatosEncounterStartPresentation", function(base, ...)
		HostPres({ k = "ths" })
		return base(...)
	end)
	-- Thanatos' reward: the party's
	Wrap("HandleThanatosEncounterReward", function(base, thanatos, ...)
		local enc = Encounter()
		if enc and IsHost() and InRunRoom() and not ((enc.ThanatosKills or 0) > (enc.PlayerKills or 0)) then
			HostPres({ k = "heart" })
		end
		return base(thanatos, ...)
	end)
	-- Erebus: the reward after a hit on a guest's hero
	Wrap("SpawnPerfectClearRoomReward", function(base, eventSource, args, ...)
		local enc, room = Encounter()
		if enc and room and IsHost() and state.partyHit == state.map and not enc.PlayerTookDamage then
			room.ChangeReward = "RoomRewardConsolationPrize"
			log("host: the Erebus encounter was failed by a guest's hero: the consolation prize")
			return SpawnRoomReward(eventSource, args, ...)
		end
		return base(eventSource, args, ...)
	end)
	log("installed: encounter objectives and presentations for guests, Erebus for the party, "
		.. "Thanatos' heart")
end

function SyncEncounter.Init(syncRoom)
	SyncRoom = syncRoom
	Online.Handlers.Objective = function(d, s) OnHostMessage("Objective", d, s) end
	Online.Handlers.EncPres = function(d, s) OnHostMessage("EncPres", d, s) end
	Online.Handlers.EncHurt = OnEncHurt
	Online.Deferred.WhenDefined("encounter install", { "OnPreThingCreation" }, function()
		OnPreThingCreation { function() pcall(Install) end }
	end)
	Online.Deferred.WhenDefined("encounter", { "OnAnyLoad" }, function()
		OnAnyLoad {
			function(triggerArgs)
				state.map = triggerArgs and triggerArgs.name
				state.partyHit, state.hurtSent, state.nested, state.fromHost = nil, nil, false, nil
				pcall(Install)
				if Session().role == "guest" then pcall(ReplayEarly, state.map) end
			end
		}
	end)
	log("initialised (role %s)", tostring(Session().role))
end

return SyncEncounter
