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
	trove = nil,      -- host: the map whose trove was sent to the guests
	troveBusy = false, -- host: a guest's use is being paid for
	troveAsked = nil, -- guest: when this PC last asked the host to use the trove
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
	elseif d.k == "chs" then
		-- the trove's alarm (ChallengeEncounterStartPresentation without its enemy count, which reads the host's encounter)
		thread(function()
			local ok, err = pcall(function()
				SecretMusicPlayer("/Music/MusicExploration1_MC")
				SetSoundCueValue({ Names = { "Section" }, Id = SecretMusicId, Value = 2 })
				thread(PlayVoiceLines, GlobalVoiceLines.ChallengeSwitchActivatedLines, true)
				PlaySound({ Name = "/Leftovers/Menu Sounds/EmoteAnger" })
				PlaySound({ Name = "/Leftovers/Menu Sounds/TextReveal3" })
				enc.HadesDeathTaunt = true
				SurvivalEncounterStartPresentation(enc, 0)
			end)
			log("guest: the trove's alarm here: %s", ok and "done" or tostring(err))
		end)
	elseif d.k == "che" then
		Run("ChallengeEncounterEndPresentation", enc)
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

---------------------------------------------------------------- the Infernal Trove (0.6.19)

-- The trove (a "ChallengeSwitch" on one of the room's pedestals: HandleSecretSpawns) and its fight (the room's
-- ChallengeEncounter) are the host's. Until 0.6.18 a guest saw an empty pedestal, then enemies out of nowhere.
--   * "Trove" k = "new": the host names its trove (pedestal object, kind, key cost, value); a guest makes the same
--     chest on the same pedestal, with its own use prompt.
--   * anybody may start it and anybody may open it: a guest's use is a request ("TroveUse"); the host's game pays
--     the key (keys are the host's save's), starts the fight and later opens the chest.
--   * k = "avail" / "start" / "val" / "end" / "open": the chest's states and its falling value, as on the host.
--   * what is in it: obols and health are every player's (each PC pays its own hero the chest's value); Darkness,
--     gems and the nectar it may drop are the host's save's and reach the guests as every resource gain does.
-- A guest's room gets a stand-in for the ChallengeEncounter (InProgress / Completed only): the game and the mod
-- read those two (the Call does not drain, a downed hero is not stood up in the middle of the fight).

local TROVE_SOURCE = "HadesOnlineTrove" -- (no ObstacleData name: SyncWorld does not share these coins again)
local TROVE_ORDER = { locked = 0, avail = 1, start = 2, ["end"] = 3, open = 4 }

local function TroveName(sw)
	if type(sw.Name) == "string" and ObstacleData[sw.Name] then return sw.Name end
	for _, name in pairs(EncounterSets and EncounterSets.ChallengeOptions or {}) do
		local o = ObstacleData[name]
		if o and o.RewardType == sw.RewardType and (o.RewardMultiplier or 1) == (sw.RewardMultiplier or 1) then return name end
	end
	return "ChallengeSwitch"
end

-- host: its trove, the trove's encounter and the state a guest's copy has to be in
local function HostTroveState()
	local room = CurrentRun and CurrentRun.CurrentRoom
	local sw = room and room.ChallengeSwitch
	local enc = room and room.ChallengeEncounter
	if type(sw) ~= "table" or not sw.ObjectId or type(enc) ~= "table" then return nil end
	local st = "locked"
	if sw.IsOpen then st = "open"
	elseif enc.Completed then st = "end"
	elseif enc.InProgress then st = "start"
	elseif sw.ReadyToUse then st = "avail" end
	return sw, enc, st
end

local function HostSendTrove(why)
	if not IsHost() or not InRunRoom() then return end
	local sw, enc, st = HostTroveState()
	if not sw then return end
	state.trove = state.map
	local d = { k = "new", id = sw.ObjectId, nm = TroveName(sw), key = sw.KeyCost, paid = sw.Purchased and 1 or nil,
		sv = sw.StartingValue, v = sw.CurrentValue, st = st, enc = enc.Name,
		keys = GameState and GameState.Resources and GameState.Resources.LockKeys }
	Send("Trove", d)
	log("host: %s: the trove %s on object %s (%s, key cost %s, value %s, encounter %s) sent to the guests (%s)", tostring(state.map),
		d.nm, tostring(d.id), st, tostring(d.key), tostring(d.sv), tostring(d.enc), why)
end

local function HostTrove(k, d)
	if not IsHost() or not InRunRoom() or state.trove ~= state.map then return end
	d = d or {}
	d.k = k
	if Send("Trove", d) and (k ~= "val" or Count("troveValSent") <= 3) then
		log("host: trove %s%s sent to the guests", k, d.v ~= nil and (" " .. tostring(d.v)) or "")
	end
end

-- host: the chest's value falls during the fight (HandleChallengeLootDecay): its changes go to the guests
local function HostWatchValue(sw, enc, map)
	thread(function()
		local waited, last = 0, nil
		while state.map == map and not enc.InProgress and waited < 5 do
			wait(0.1)
			waited = waited + 0.1
		end
		while state.map == map and enc.InProgress and not enc.Completed and IsHost() do
			local v = type(sw.CurrentValue) == "number" and math.floor(sw.CurrentValue + 0.5) or nil
			if v and v ~= last then
				last = v
				HostTrove("val", { v = v })
			end
			wait(0.25)
		end
	end)
end

-- host: a guest's hero used its copy of the chest
local function OnTroveUse(d, session)
	if session.role ~= "host" or d.map ~= state.map or not InRunRoom() then return end
	local sw, enc, st = HostTroveState()
	if not sw then return end
	local room = CurrentRun.CurrentRoom
	log("host: player %s uses the trove (%s)", tostring(d.p), st)
	if st == "avail" and not state.troveBusy and CheckRoomExitsReady(room) then
		if (sw.KeyCost or 0) > 0 and not sw.Purchased and not HasResource("LockKeys", sw.KeyCost) then
			Send("Trove", { k = "deny", to = d.p })
			log("host: the trove costs %s key(s) and the host's save has fewer: refused", tostring(sw.KeyCost))
			return
		end
		state.troveBusy = true
		thread(function()
			-- (the game's UseChallengeSwitch without the host's hero's interact animation)
			local ok, err = pcall(function()
				sw.ReadyToUse = false
				if (sw.KeyCost or 0) > 0 and not sw.Purchased then
					SetAnimation({ DestinationId = sw.TextAnchorId, Name = "LockedIconRelease" })
					wait(0.65)
					DestroyTextBox({ Id = sw.TextAnchorId })
					SpendResource("LockKeys", sw.KeyCost, "ChallengeSwitch")
					sw.Purchased = true
				end
				state.troveBusy = false
				StartChallengeEncounter(sw) -- (returns when the fight is over)
				CheckCodexUnlock("Items", "ChallengeSwitch")
			end)
			state.troveBusy = false
			if not ok then log("host: the trove's start for player %s failed: %s", tostring(d.p), tostring(err)) end
		end)
	elseif st == "end" and sw.ReadyToUse and not sw.IsOpen then
		thread(function()
			local ok, err = pcall(function()
				HandleChallengeLoot(sw, enc)
				sw.IsOpen = true
				thread(MarkObjectiveComplete, "TimeChallengeReward")
			end)
			if not ok then log("host: opening the trove for player %s failed: %s", tostring(d.p), tostring(err)) end
		end)
	end
end

-- guest: this PC's hero uses its copy (the game's OnUsed "ChallengeSwitchBase" has checked the exits, the fight
-- and the keys, which are the host's number, see "new")
function HadesOnlineUseTrove(sw, id)
	if not IsGuest() then return end
	local now = OnlineTimeMs()
	if state.troveAsked and now - state.troveAsked < 1500 then return end
	state.troveAsked = now
	Send("TroveUse", {})
	log("guest: this PC's hero uses the trove: asked the host")
	pcall(PlayInteractAnimation, id)
end

local function GuestTrove()
	local room = CurrentRun and CurrentRun.CurrentRoom
	local sw = room and room.ChallengeSwitch
	if type(sw) == "table" and sw.HadesOnlineLocal then return sw, room, room.ChallengeEncounter end
	return nil
end

local function TroveValueText(sw, v, fadeIn)
	if type(v) ~= "number" or not sw.ValueTextAnchor then return end
	ModifyTextBox({ Id = sw.ValueTextAnchor, Text = sw.ChallengeText, LuaKey = "Amount", LuaValue = math.floor(v + 0.5), Format = "LootFormat",
		FadeTarget = fadeIn and 1.0 or nil, FadeDuration = fadeIn and 0.5 or nil })
end

-- this PC's own well and purging pool close during the fight, as the host's do
local function TroveShops(room, anim, on)
	for _, key in ipairs({ "WellShop", "SellTraitShop" }) do
		local shop = room[key]
		if type(shop) == "table" and shop.ObjectId then
			SetAnimation({ DestinationId = shop.ObjectId, Name = key .. anim })
			if on then UseableOn({ Id = shop.ObjectId }) else UseableOff({ Id = shop.ObjectId }) end
		end
	end
end

-- guest: one state of the chest; `late` = this PC came into the room after it happened (no sounds, no payout)
local function TroveStep(k, d, late)
	local sw, room, enc = GuestTrove()
	if not sw or type(enc) ~= "table" then return end
	local id = sw.ObjectId
	if k == "avail" then
		if type(d.sv) == "number" then sw.StartingValue = d.sv end
		sw.ReadyToUse = true
		sw.UseText = sw.ChallengeAvailableUseText
		RefreshUseButton(id, sw)
		SetAnimation({ Name = sw.UnlockedAnimationName, DestinationId = id })
		if not late then PlaySound({ Name = "/SFX/ChallengeChestUnlocked", Id = id }) end
	elseif k == "start" then
		sw.ReadyToUse, sw.IsOpen = false, false
		if (sw.KeyCost or 0) > 0 and not sw.Purchased and sw.TextAnchorId then
			local anchor = sw.TextAnchorId
			SetAnimation({ DestinationId = anchor, Name = "LockedIconRelease" })
			thread(function()
				wait(0.65)
				pcall(DestroyTextBox, { Id = anchor })
			end)
		end
		sw.Purchased = true
		SetAnimation({ DestinationId = id, Name = "ChallengeSwitchInProgress" })
		sw.UseText = "UseChallengeSwitchInProgress"
		RefreshUseButton(id, sw)
		if type(d.sv) == "number" then sw.StartingValue = d.sv end
		TroveValueText(sw, sw.StartingValue, true)
		SetAnimation({ Name = "InCombatTextShadow", DestinationId = sw.ValueTextAnchor, OffsetY = -227, OffsetX = -40 })
		SetScaleX({ Id = sw.ValueTextAnchor, Fraction = 0.66 })
		TroveShops(room, "Relock", false)
		room.StartedChallengeEncounter = true
		enc.InProgress, enc.Completed = true, false
		if not late then
			pcall(ShowSuperMeter)
			thread(function()
				local ok, err = pcall(StartEncounterEffects, CurrentRun)
				log("guest: the trove's fight: StartEncounterEffects for this PC's hero: %s", ok and "done" or tostring(err))
			end)
		end
	elseif k == "val" then
		if type(d.v) ~= "number" then return end
		sw.CurrentValue = d.v
		TroveValueText(sw, d.v)
		if not late and d.v % 10 == 0 then PlaySound({ Name = "/Leftovers/Menu Sounds/RosterPickup" }) end
	elseif k == "end" then
		enc.InProgress, enc.Completed = false, true
		SetAnimation({ DestinationId = id, Name = sw.ReadyToOpenAnimationName })
		UseableOn({ Id = id })
		sw.UseText = sw.ChallengeResolvedUseText
		RefreshUseButton(id, sw)
		sw.ReadyToUse = true
		TroveShops(room, "Unlocked", true)
	elseif k == "open" then
		if sw.IsOpen then return end
		sw.IsOpen = true
		enc.InProgress, enc.Completed = false, true
		pcall(Destroy, { Id = sw.ValueTextAnchor })
		sw.ValueTextAnchor = nil
		SetAnimation({ DestinationId = id, Name = "ChallengeSwitchOpen" })
		UseableOff({ Id = id })
		if late then return end
		PlaySound({ Name = "/Leftovers/World Sounds/Caravan Interior/ChestOpen", Id = id })
		PlaySound({ Name = "/Leftovers/Menu Sounds/EmoteAffection" })
		-- this PC's hero's share
		local hero = CurrentRun and CurrentRun.Hero
		local v = type(d.v) == "number" and d.v or 0
		local got = "its share through the host's save (Darkness, gems: the host's gain goes to every counter)"
		if hero and hero.ObjectId and not hero.IsDead and v > 0 then
			if d.ty == "Money" then
				local amount = HasHeroTraitValue("BlockMoney") and 0
					or round(v * GetTotalHeroTraitValue("MoneyMultiplier", { IsMultiplier = true }))
				if amount > 0 then
					local angle = GetAngleBetween({ Id = id, DestinationId = hero.ObjectId })
					local distance = GetDistance({ Id = id, DestinationId = hero.ObjectId })
					thread(GushMoney, { Amount = amount, LocationId = id, Radius = 50, Source = TROVE_SOURCE,
						Offset = CalcOffset(math.rad(angle), distance / 2) })
				end
				got = amount .. " obols"
			elseif d.ty == "Health" then
				if SyncRoom.state and SyncRoom.state.downed then
					got = "no health (this PC's hero is down)"
				else
					Heal(hero, { HealAmount = v, Name = "HealthChallengeSwitch" })
					thread(UpdateHealthUI)
					got = v .. " health"
				end
			end
		end
		log("guest: the trove was opened (%s %s): this PC's hero gets %s", tostring(d.ty), tostring(d.v), got)
	end
end

local function TroveNew(d)
	local room = CurrentRun and CurrentRun.CurrentRoom
	if not room or type(d.id) ~= "number" or type(d.nm) ~= "string" or not (ObstacleData and ObstacleData[d.nm]) then return end
	local have = room.ChallengeSwitch
	if type(have) == "table" and have.HadesOnlineLocal and have.ObjectId == d.id then return end
	local id = d.id
	local sw = DeepCopyTable(ObstacleData[d.nm])
	sw.ObjectId = id
	sw.HadesOnlineLocal = true
	sw.Name = sw.Name or d.nm
	sw.KeyCost = d.key
	sw.Purchased = d.paid == 1 or nil
	sw.StartingValue = type(d.sv) == "number" and d.sv or 0
	sw.CurrentValue = d.v
	sw.ChallengeSwitchUseFunctionName = "HadesOnlineUseTrove"
	room.ChallengeSwitch = sw
	room.ChallengeEncounter = { Name = d.enc, InProgress = false, Completed = false, Switch = sw, HadesOnlineStandIn = true }
	room.StartedChallengeEncounter = nil
	-- the keys are the host's save's: the chest's lock shows what the host can pay
	if type(d.keys) == "number" and GameState and type(GameState.Resources) == "table" then GameState.Resources.LockKeys = d.keys end
	local offsetX = sw.TextAnchorIdOffsetX or 0
	if IsHorizontallyFlipped({ Id = id }) then offsetX = offsetX * -1 end
	sw.TextAnchorId = SpawnObstacle({ Name = "BlankObstacle", Group = "Standing", DestinationId = id })
	Attach({ Id = sw.TextAnchorId, DestinationId = id, OffsetX = offsetX, OffsetY = sw.TextAnchorIdOffsetY, OffsetZ = sw.TextAnchorIdOffsetZ })
	SetThingProperty({ Property = "SortMode", Value = "FromParent", DestinationId = sw.TextAnchorId })
	sw.ValueTextAnchor = SpawnObstacle({ Name = "BlankObstacle", DestinationId = id })
	Attach({ Id = sw.ValueTextAnchor, DestinationId = id })
	CreateTextBox({ Id = sw.ValueTextAnchor, Text = sw.ChallengeText, LuaKey = "Amount", OffsetX = -40, OffsetY = -220,
		LuaValue = sw.StartingValue, Font = "FellType", FontSize = 40, Color = Color.White, OutlineThickness = 1,
		OutlineColor = { 0.0, 0.0, 0.0, 1 }, TextSymbolScale = 0.5 })
	ModifyTextBox({ Id = sw.ValueTextAnchor, FadeTarget = 0, FadeDuration = 0 })
	if sw.Purchased then sw.KeyCost = nil end -- (paid before this PC came: no lock)
	SetupObstacle(sw)
	SetAnimation({ DestinationId = id, Name = sw.LockedAnimationName })
	UseableOn({ Id = id })
	if sw.SpawnPropertyChanges ~= nil then ApplyUnitPropertyChanges(sw, sw.SpawnPropertyChanges, true) end
	log("guest: %s: the host's trove %s on object %s made here (key cost %s, value %s, the host has %s key(s)); the host's is %s",
		tostring(state.map), d.nm, tostring(id), tostring(d.key), tostring(d.sv), tostring(d.keys), tostring(d.st))
	-- the states the host's chest went through before this PC had it
	local reached = TROVE_ORDER[d.st or "locked"] or 0
	for _, k in ipairs({ "avail", "start", "end", "open" }) do
		if TROVE_ORDER[k] <= reached then TroveStep(k, d, true) end
	end
	if d.st == "start" then TroveStep("val", d, true) end
end

local function ApplyTrove(d)
	if d.k == "new" then
		local map = state.map
		thread(function()
			wait(0.5) -- after the room's own start
			if state.map ~= map or not IsGuest() then return end
			local ok, err = pcall(TroveNew, d)
			if not ok then log("guest: the host's trove could not be made here: %s", tostring(err)) end
		end)
		return
	end
	if d.k == "deny" then
		if d.to ~= Online.LocalPlayerId() then return end
		local sw = GuestTrove()
		local hero = CurrentRun and CurrentRun.Hero
		if sw and hero and sw.CannotAffordText then thread(InCombatText, hero.ObjectId, sw.CannotAffordText, 1) end
		log("guest: the host's save has too few keys for the trove")
		return
	end
	local ok, err = pcall(TroveStep, d.k, d, false)
	if not ok then
		log("guest: trove %s failed: %s", tostring(d.k), tostring(err))
	elseif d.k ~= "val" or Count("troveValGot") <= 3 then
		log("guest: the host's trove: %s%s", tostring(d.k), d.v ~= nil and (" " .. tostring(d.v)) or "")
	end
end

---------------------------------------------------------------- messages

local function Apply(kind, d)
	if kind == "Objective" then ApplyObjective(d) elseif kind == "Trove" then ApplyTrove(d) else ApplyPres(d) end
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
	-- the Infernal Trove
	Wrap("HandleSecretSpawns", function(base, ...)
		local r = { base(...) }
		if IsHost() then
			local ok, err = pcall(HostSendTrove, "room start")
			if not ok then log("host: the trove could not be sent: %s", tostring(err)) end
		end
		return table.unpack(r)
	end)
	Wrap("DoUnlockRoomExits", function(base, ...)
		local r = { base(...) }
		if IsHost() and state.trove == state.map then
			local sw, _, st = HostTroveState()
			if sw and st == "avail" then HostTrove("avail", { sv = sw.StartingValue }) end
		end
		return table.unpack(r)
	end)
	Wrap("StartChallengeEncounter", function(base, challengeSwitch, ...)
		local room = CurrentRun and CurrentRun.CurrentRoom
		if IsHost() and type(challengeSwitch) == "table" and room and type(room.ChallengeEncounter) == "table" then
			HostTrove("start", { sv = challengeSwitch.StartingValue })
			HostWatchValue(challengeSwitch, room.ChallengeEncounter, state.map)
		end
		return base(challengeSwitch, ...)
	end)
	Wrap("ChallengeEncounterStartPresentation", function(base, ...)
		HostPres({ k = "chs" })
		state.nested = true -- (its own call of the survival presentation is part of it)
		return base(...)
	end)
	Wrap("ChallengeEncounterEndPresentation", function(base, ...)
		HostPres({ k = "che" })
		return base(...)
	end)
	Wrap("EndChallengeEncounter", function(base, eventSource, ...)
		local r = { base(eventSource, ...) }
		if type(eventSource) == "table" and not eventSource.EndedEarly then HostTrove("end") end
		return table.unpack(r)
	end)
	Wrap("HandleChallengeLoot", function(base, challengeSwitch, challengeEncounter, ...)
		if type(challengeSwitch) == "table" and challengeEncounter ~= nil then
			HostTrove("open", { ty = challengeSwitch.RewardType, v = challengeSwitch.CurrentValue })
		end
		-- Darkness, gems and the chance drop come out as pickups next to the HOST's hero. With guests in the session
		-- they are taken at once (1.2 s later, if the host did not walk into them first): whoever opened the chest,
		-- they go to the host's save and to everybody's counter in the same moment (the host's "ResGain").
		if not (IsHost() and InRunRoom() and state.trove == state.map and type(CreateConsumableItem) == "function") then
			return base(challengeSwitch, challengeEncounter, ...)
		end
		local items, baseCreate, map = {}, CreateConsumableItem, state.map
		CreateConsumableItem = function(...)
			local item = baseCreate(...)
			if type(item) == "table" then items[#items + 1] = item end
			return item
		end
		local r = { pcall(base, challengeSwitch, challengeEncounter, ...) }
		CreateConsumableItem = baseCreate
		if #items > 0 then
			thread(function()
				wait(1.2, RoomThreadName)
				if state.map ~= map then return end
				for _, item in ipairs(items) do
					local there = item.ObjectId and select(2, pcall(IsAlive, { Id = item.ObjectId })) == true
					if there and not (CurrentRun.Hero and CurrentRun.Hero.HandlingDeath) then
						local ok, err = pcall(PurchaseConsumableItem, CurrentRun, item, { AttachedTable = item })
						log("host: the trove's drop %s taken for the party: %s", tostring(item.Name), ok and "ok" or tostring(err))
					end
				end
			end)
		end
		if not r[1] then error(r[2], 0) end
		return table.unpack(r, 2)
	end)
	log("installed: encounter objectives and presentations for guests, Erebus for the party, "
		.. "Thanatos' heart, the Infernal Trove")
end

function SyncEncounter.Init(syncRoom)
	SyncRoom = syncRoom
	Online.Handlers.Objective = function(d, s) OnHostMessage("Objective", d, s) end
	Online.Handlers.EncPres = function(d, s) OnHostMessage("EncPres", d, s) end
	Online.Handlers.EncHurt = OnEncHurt
	Online.Handlers.Trove = function(d, s) OnHostMessage("Trove", d, s) end
	Online.Handlers.TroveUse = OnTroveUse
	-- a player who comes into the host's room later gets the trove as it is now
	local previousPlayers = Online.OnPlayersChanged
	Online.OnPlayersChanged = function(session, players, added, removed, why)
		if previousPlayers then previousPlayers(session, players, added, removed, why) end
		if session.role == "host" and added and #added > 0 and state.trove == state.map then
			pcall(HostSendTrove, "a player joined")
		end
	end
	Online.Deferred.WhenDefined("encounter install", { "OnPreThingCreation" }, function()
		OnPreThingCreation { function() pcall(Install) end }
	end)
	Online.Deferred.WhenDefined("encounter", { "OnAnyLoad" }, function()
		OnAnyLoad {
			function(triggerArgs)
				state.map = triggerArgs and triggerArgs.name
				state.partyHit, state.hurtSent, state.nested, state.fromHost = nil, nil, false, nil
				state.trove, state.troveBusy, state.troveAsked = nil, false, nil
				pcall(Install)
				if Session().role == "guest" then pcall(ReplayEarly, state.map) end
			end
		}
	end)
	log("initialised (role %s)", tostring(Session().role))
end

return SyncEncounter
