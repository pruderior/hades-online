--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- 0.6.12: the things of a room that the players share. Loaded in the "Online" gamemode after SyncParty.
--
--   * Charon's well and the purging pool ("RoomSecrets"): the game makes them in HandleSecretSpawns, which is
--     the host's (a guest's copy is gated: the Chaos gate, the trove and the fishing spot are the host's). A
--     guest never had them, also not in the rooms between the biomes. The host sends the two object ids (map
--     objects, the same on every PC); a guest makes its own well and its own pool there: its own shop offers,
--     its own boons to sell, its own obols. They open with the exits (SyncParty.ApplyDoors) or at once.
--   * obols picked up from the floor ("HeroMoney"): coins out of an urn or dropped by an enemy go to every
--     player. The PC that picks them up tells the others the amount. Not for a player's own room reward, sold
--     boons or other own income.
--   * urns and pillars ("HeroBreak"): an urn (Breakable*) broken on one PC breaks on the others (without coins
--     there: the breaker's coins go to everybody, see above); a pillar or stalagmite knocked to its next stage
--     (the game's DoReaction with SwapData) goes to that stage on the others.
--   * resources ("ResGain"): Darkness, gems, keys, nectar and the bosses' rewards that the host gains in a run
--     room are added on every guest too (their counters and the gain text). They are the host's save's: a
--     guest's copy of the save is replaced by the host's the next time anyway.
-- "Hero*" messages are forwarded between the guests by the host natively (net/MsgPeek.cpp IsRelayedType).
--

local Online = ModRequire "Online.lua"
local CoopPlayers = ModRequire "../coop/CoopPlayers.lua"

local SyncWorld = {}
local SyncRoom

local state = {
	installed = false,
	map = nil,
	relay = false,   -- applying another player's gain: not sent again
	broken = {},     -- [object id] = true: this urn's break was sent or received (per map)
	stage = {},      -- [object id] = "SwapData|Animation" of the last stage change (per map)
	secrets = nil,   -- host: what it sent for this map; guest: what it got
	reactions = nil, -- ["SwapData|Animation"] = the ObstacleData reaction
	counts = {},
}
SyncWorld.state = state

local function log(fmt, ...)
	OnlineLog("[world] " .. string.format(fmt, ...))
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
local function Send(msgType, d) return Session():Send(msgType, d, true) end
local function Me() return Session().localPlayerId end

local function IsBreakable(e)
	return type(e) == "table" and tostring(e.Name):find("Breakable", 1, true) ~= nil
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

---------------------------------------------------------------- Charon's well, the purging pool

local SHOPS = { { key = "WellShop", id = "well", anim = "WellShop" }, { key = "SellTraitShop", id = "sell", anim = "SellTraitShop" } }

local function HostSendSecrets(why, peer)
	local room = CurrentRun and CurrentRun.CurrentRoom
	if not room or not IsHost() or not InRunRoom() then return end
	local d = { map = state.map }
	for _, s in ipairs(SHOPS) do
		local shop = room[s.key]
		if type(shop) == "table" and shop.ObjectId then d[s.id] = shop.ObjectId end
	end
	state.secrets = d
	if not d.well and not d.sell then return end
	Session():Send("RoomSecrets", d, true, peer)
	log("host: %s: Charon's well %s, purging pool %s (sent to the guests, %s): each player gets their own", tostring(state.map),
		tostring(d.well or "-"), tostring(d.sell or "-"), why)
end

local function GuestMakeShops(d)
	local room = CurrentRun and CurrentRun.CurrentRoom
	if not room then return end
	for _, s in ipairs(SHOPS) do
		local id = d[s.id]
		local have = room[s.key]
		if id and not (type(have) == "table" and have.HadesOnlineLocal and have.ObjectId == id) then
			local ok, err = pcall(function()
				local shop = DeepCopyTable(ObstacleData[s.key])
				shop.ObjectId = id
				shop.HadesOnlineLocal = true
				room[s.key] = shop
				SetupObstacle(shop)
				SetAnimation({ DestinationId = id, Name = s.anim .. "Locked" })
				UseableOn({ Id = id })
				if shop.SpawnPropertyChanges ~= nil then ApplyUnitPropertyChanges(shop, shop.SpawnPropertyChanges, true) end
				if s.key == "SellTraitShop" then
					-- this PC's hero's own boons to sell (never the host's list from the run it sent)
					room.SellOptions, room.SellValues, room.SoldTrait = nil, nil, nil
					GenerateSellTraitShop(CurrentRun, room)
				else
					room.Store = nil -- the well's offers are rolled when this player opens it
				end
				-- the host's exits are open already (this PC came late): open at once
				if room.ExitsUnlocked then
					shop.ReadyToUse = true
					shop.UseText = shop.AvailableUseText
					RefreshUseButton(id, shop)
					SetAnimation({ Name = s.anim .. "Unlocked", DestinationId = id })
				end
			end)
			log("guest: %s: this PC's own %s on object %s: %s%s", tostring(state.map), s.key, tostring(id), ok and "made" or tostring(err),
				ok and room.ExitsUnlocked and " (open)" or "")
		end
	end
end

local function OnRoomSecrets(d, session)
	if session.role ~= "guest" or d.p ~= 1 or type(d.map) ~= "string" then return end
	state.secrets = d
	thread(function()
		-- this PC may still be loading that map (the host is a moment ahead)
		local waited = 0
		while (state.map ~= d.map or not (CurrentRun and CurrentRun.CurrentRoom) or (SyncRoom.state and SyncRoom.state.following))
			and waited < 60 do
			wait(0.25)
			waited = waited + 0.25
		end
		if state.map ~= d.map or state.secrets ~= d or not IsGuest() then return end
		wait(0.5) -- after the room's own start
		if state.map ~= d.map or state.secrets ~= d then return end
		GuestMakeShops(d)
	end)
end

---------------------------------------------------------------- obols from the floor

-- coins from an urn, an enemy, a trove (their names are EnemyData / ObstacleData names) or from a host-only
-- character (Sisyphus); not a player's own room reward (its coins carry the reward's name)
local SHARED_SOURCES = { Sisyphus = true, GiveRandomConsumables = true }
local function WorldMoneySource(source)
	return type(source) == "string" and (SHARED_SOURCES[source] or (EnemyData and EnemyData[source] ~= nil)
		or (ObstacleData and ObstacleData[source] ~= nil)) and true or false
end

local function OnHeroMoney(d, session)
	if d.p == Me() or type(d.a) ~= "number" or d.a <= 0 or d.a > 5000 then return end
	if session.role == "guest" and not IsGuest() then return end
	if not (CurrentRun and CurrentRun.Hero) or not InRunRoom() then return end
	state.relay = true
	local ok, err = pcall(AddMoney, d.a, "HadesOnlineShare")
	state.relay = false
	if Count("moneyGot") <= 10 or not ok then
		log("player %s picked up %d obols (%s): this PC's hero gets them too: %s (now %s)", tostring(d.p), d.a, tostring(d.src),
			ok and "ok" or tostring(err), tostring(CurrentRun.Money))
	end
end

---------------------------------------------------------------- urns, pillars

local function Reactions()
	if state.reactions then return state.reactions end
	local t = {}
	for _, data in pairs(ObstacleData or {}) do
		local r = type(data) == "table" and data.ImpactReaction
		if type(r) == "table" and (r.SwapData or r.KillSelf) then
			t[tostring(r.SwapData) .. "|" .. tostring(r.Animation)] = r
		end
	end
	state.reactions = t
	return t
end

local function OnHeroBreak(d, session)
	if d.p == Me() or d.map ~= state.map or not InRunRoom() then return end
	if session.role == "guest" and not IsGuest() then return end
	if d.id then
		local e = ActiveEnemies and ActiveEnemies[d.id]
		if state.broken[d.id] or not IsBreakable(e) or e.IsDead then return end
		state.broken[d.id] = true
		-- no coins or food here: the breaker's are everybody's (HeroMoney)
		e.MoneyDropOnDeath, e.HealDropOnDeath = nil, nil
		thread(function()
			local ok, err = pcall(Kill, e, {})
			if not ok then log("urn %s broken by player %s: Kill failed: %s", tostring(d.id), tostring(d.p), tostring(err)) end
		end)
		if Count("urnGot") <= 5 then log("player %s broke %s %s: broken here too", tostring(d.p), tostring(e.Name), tostring(d.id)) end
	elseif d.o then
		local key = tostring(d.sw) .. "|" .. tostring(d.an)
		if state.stage[d.o] == key then return end
		local reaction = Reactions()[key]
		if not reaction then return end
		state.stage[d.o] = key
		local copy = {}
		for k, v in pairs(reaction) do copy[k] = v end
		copy.DropMoney = nil
		local victim = (MapState and MapState.ActiveObstacles and MapState.ActiveObstacles[d.o]) or { ObjectId = d.o }
		thread(function()
			local ok, err = pcall(DoReaction, victim, copy)
			if not ok then log("obstacle %s (%s) by player %s: DoReaction failed: %s", tostring(d.o), key, tostring(d.p), tostring(err)) end
		end)
		if Count("obstacleGot") <= 5 then log("player %s knocked obstacle %s to %s: the same here", tostring(d.p), tostring(d.o), key) end
	end
end

---------------------------------------------------------------- resources (the host's save's)

local function OnResGain(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not IsGuest() then return end
	if type(d.nm) ~= "string" or type(d.a) ~= "number" or d.a <= 0 or not (ResourceData and ResourceData[d.nm]) then return end
	if not (CurrentRun and CurrentRun.Hero) then return end
	local ok, err = pcall(AddResource, d.nm, d.a, "HadesOnlineShare")
	log("the host gained %s %s: added here too (%s; the host's save keeps it)", tostring(d.a), d.nm, ok and "ok" or tostring(err))
end

---------------------------------------------------------------- wrappers

local function Install()
	if state.installed then return end
	if type(Kill) ~= "function" or type(AddMoney) ~= "function" or type(DoReaction) ~= "function" then return end
	state.installed = true
	Wrap("HandleSecretSpawns", function(base, currentRun, ...)
		local r = { base(currentRun, ...) }
		if IsHost() then
			local ok, err = pcall(HostSendSecrets, "room start")
			if not ok then log("host: RoomSecrets failed: %s", tostring(err)) end
		end
		return table.unpack(r)
	end)
	Wrap("AddMoney", function(base, amount, source, ...)
		local r = { base(amount, source, ...) }
		if Connected() and not state.relay and InRunRoom() and type(amount) == "number" and amount >= 1 and WorldMoneySource(source) then
			local a = math.floor(amount + 0.5)
			if Send("HeroMoney", { a = a, src = source }) and Count("moneySent") <= 10 then
				log("this PC's hero picked up %d obols (%s): every player gets them", a, tostring(source))
			end
		end
		return table.unpack(r)
	end)
	Wrap("Kill", function(base, victim, triggerArgs, ...)
		if type(victim) == "table" and victim.ObjectId and not victim.IsDead and IsBreakable(victim) and not state.broken[victim.ObjectId]
			and Connected() and InRunRoom() then
			state.broken[victim.ObjectId] = true
			local attacker = type(triggerArgs) == "table" and triggerArgs.AttackerTable or nil
			if IsHost() or (attacker ~= nil and attacker == CoopPlayers.GetHero(1)) then
				-- this PC's hero broke it (or, on the host, anything did): its coins drop here, the others break theirs
				Send("HeroBreak", { map = state.map, id = victim.ObjectId })
				Count("urnSent")
			else
				-- a guest's copy broken by something else (an enemy's attack played here): the host's copy has the coins
				victim.MoneyDropOnDeath, victim.HealDropOnDeath = nil, nil
				Count("urnLocalNoCoins")
			end
		end
		return base(victim, triggerArgs, ...)
	end)
	Wrap("DoReaction", function(base, victim, reaction, ...)
		if type(victim) == "table" and victim.ObjectId and type(reaction) == "table" and reaction == victim.ImpactReaction
			and (reaction.SwapData or reaction.KillSelf) and Connected() and InRunRoom() then
			local key = tostring(reaction.SwapData) .. "|" .. tostring(reaction.Animation)
			if state.stage[victim.ObjectId] ~= key then
				state.stage[victim.ObjectId] = key
				Send("HeroBreak", { map = state.map, o = victim.ObjectId, sw = reaction.SwapData, an = reaction.Animation })
				Count("obstacleSent")
			end
		end
		return base(victim, reaction, ...)
	end)
	Wrap("AddResource", function(base, name, amount, source, ...)
		local r = { base(name, amount, source, ...) }
		if IsHost() and InRunRoom() and type(name) == "string" and type(amount) == "number" and amount > 0 then
			if Send("ResGain", { nm = name, a = amount }) then
				log("host: gained %s %s (%s): added on every guest too", tostring(amount), name, tostring(source))
			end
		end
		return table.unpack(r)
	end)
	log("installed: wells and pools per player, shared floor obols, urns and pillars, resource gains")
end

function SyncWorld.Init(syncRoom)
	SyncRoom = syncRoom
	Online.Handlers.RoomSecrets = OnRoomSecrets
	Online.Handlers.HeroMoney = OnHeroMoney
	Online.Handlers.HeroBreak = OnHeroBreak
	Online.Handlers.ResGain = OnResGain
	-- a player who comes into the host's room later gets the wells too
	local previousPlayers = Online.OnPlayersChanged
	Online.OnPlayersChanged = function(session, players, added, removed, why)
		if previousPlayers then previousPlayers(session, players, added, removed, why) end
		if session.role == "host" and added and #added > 0 and state.secrets and state.secrets.map == state.map then
			pcall(HostSendSecrets, "a player joined")
		end
	end
	Online.Deferred.WhenDefined("world install", { "OnPreThingCreation" }, function()
		OnPreThingCreation { function() pcall(Install) end }
	end)
	Online.Deferred.WhenDefined("world", { "OnAnyLoad" }, function()
		OnAnyLoad {
			function(triggerArgs)
				state.map = triggerArgs and triggerArgs.name
				state.broken, state.stage = {}, {}
				if Session().role == "host" then state.secrets = nil end
				pcall(Install)
			end
		}
	end)
	log("initialised (role %s)", tostring(Session().role))
end

return SyncWorld
