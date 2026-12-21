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
local HeroContext = ModRequire "../coop/HeroContext.lua"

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
	guestGain = {},  -- host: [player] = the map in which its Darkness from Sisyphus was added
	fishGot = {},    -- host: [player] = the map in which its catch was recorded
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
	if room.FishingPointId then d.fish = room.FishingPointId end -- (0.6.20)
	state.secrets = d
	if not d.well and not d.sell and not d.fish then return end
	Session():Send("RoomSecrets", d, true, peer)
	log("host: %s: Charon's well %s, purging pool %s, fishing spot %s (sent to the guests, %s)", tostring(state.map),
		tostring(d.well or "-"), tostring(d.sell or "-"), tostring(d.fish or "-"), why)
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
	-- 0.6.20: the room's fishing spot (the host's pick), on this PC too
	if d.fish and room.FishingPointId ~= d.fish and not room.CompletedFishing then
		local ok, err = pcall(function()
			room.ForceFishing, room.FishingPointId = true, d.fish
			Activate({ Id = d.fish })
			if room.ExitsUnlocked then thread(FishingPointAvailablePresentation, room) end
		end)
		log("guest: %s: the room's fishing spot %s stands here too: %s", tostring(state.map), tostring(d.fish), ok and "ok" or tostring(err))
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

-- coins from an urn or an enemy (their names are EnemyData / ObstacleData names) or from a host-only event;
-- not a player's own room reward (its coins carry the reward's name)
-- (0.6.19: not Sisyphus' own obols any more: every player takes their own from him, see "story characters")
local SHARED_SOURCES = { GiveRandomConsumables = true }
local function WorldMoneySource(source)
	-- (0.6.19: not a trove's coins: every PC pays its own hero the chest's value, see SyncEncounter)
	if type(source) == "string" and source:find("ChallengeSwitch", 1, true) then return false end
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
		-- no coins here: the breaker's are everybody's (HeroMoney). 0.6.20: the food of a healing urn (Asphodel)
		-- does drop here: it lay on the breaker's floor only, where no other player could take it; one per player now
		e.MoneyDropOnDeath = nil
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
	if d.from == Me() then return end -- (this PC's own gain, sent on by the host: here already)
	if type(d.nm) ~= "string" or type(d.a) ~= "number" or d.a <= 0 or not (ResourceData and ResourceData[d.nm]) then return end
	if not (CurrentRun and CurrentRun.Hero) then return end
	local ok, err = pcall(AddResource, d.nm, d.a, "HadesOnlineShare")
	log("the host gained %s %s: added here too (%s; the host's save keeps it)", tostring(d.a), d.nm, ok and "ok" or tostring(err))
end

---------------------------------------------------------------- the keepsake companions (0.6.16)

-- A player calls its companion (the Assist control; the game's DoAssist on that PC). Until 0.6.15 only the
-- caller's PC knew: the others saw nothing, a guest's companion weapon dealt nothing (not "its hero's weapon":
-- fixed in SyncEnemy HeroWeapon), and a guest's summoned companion (Dusa, Skelly: a unit with its own AI) was
-- destroyed on its PC as "an enemy the host does not have".
--   * "HeroAssist" tells the others. A companion that fires a weapon (Megaera, Thanatos, Achilles and Patroclus,
--     Sisyphus): the caller's puppet fires it on the other PCs, for the look (a puppet's hits deal nothing; the
--     caller's count).
--   * A summoned companion is the HOST's unit: the host spawns it at the caller's hero (its own or the puppet),
--     with the game's own function, and it is mirrored to every guest like an enemy (SyncEnemy ALLY_MIRRORS).
local SUMMONS = { SkellyAssist = true, DusaAssist = true }

local function PuppetFires(puppet, w, x, y)
	local at = GetLocation({ Id = puppet.ObjectId })
	local target = SpawnObstacle({ Name = "BlankObstacle", Group = "FX_Terrain", DestinationId = puppet.ObjectId,
		OffsetX = (tonumber(x) or at.X) - at.X, OffsetY = (tonumber(y) or at.Y) - at.Y })
	EquipWeapon({ DestinationId = puppet.ObjectId, Name = w, LoadPackages = true })
	FireWeaponFromUnit({ Weapon = w, Id = puppet.ObjectId, DestinationId = target, FireFromTarget = true })
	Destroy({ Id = target })
end

local function OnHeroAssist(d, session)
	if not Online.IsRemoteId(d.p) or not InRunRoom() then return end
	if session.role == "guest" and not IsGuest() then return end
	local puppet = CoopPlayers.GetHero(Online.CoopIndexOf(d.p))
	if not puppet or not puppet.ObjectId then return end
	local raw = type(d.tr) == "string" and TraitData and TraitData[d.tr]
	local assist = raw and raw.AddAssist
	if type(assist) ~= "table" then return end
	local fname = tostring(assist.FunctionName)
	if SUMMONS[fname] then
		if session.role ~= "host" then return end
		local fn = _G[fname]
		if type(fn) ~= "function" then return end
		local data = DeepCopyTable(assist)
		data.TraitName = d.tr
		data.Duration = tonumber(d.du) or (type(data.Duration) == "number" and data.Duration) or 30
		log("host: player %s called its companion (%s): %s at its puppet (the host's unit, mirrored to the guests)", tostring(d.p),
			tostring(d.tr), fname)
		-- (its own coroutine, with the caller's puppet as "the hero": spawned there)
		HeroContext.RunWithHeroContext(puppet, fn, data)
		return
	end
	local ok, err = pcall(function()
		if type(assist.WeaponName) == "string" then
			PuppetFires(puppet, assist.WeaponName, d.x, d.y)
		elseif type(assist.SisyphusWeapon) == "string" then
			PuppetFires(puppet, assist.SisyphusWeapon, d.x, d.y)
		elseif type(assist.AssistWeapons) == "table" and type(_G[fname]) == "function" then
			for _, w in ipairs(assist.AssistWeapons) do
				EquipWeapon({ DestinationId = puppet.ObjectId, Name = w, LoadPackages = true })
			end
			HeroContext.RunWithHeroContext(puppet, _G[fname], DeepCopyTable(assist))
		end
	end)
	log("player %s called its companion (%s): its puppet fires it here (for the look): %s", tostring(d.p), tostring(d.tr),
		ok and "ok" or tostring(err))
end

---------------------------------------------------------------- Charon's forbidden item (0.6.16)

-- One bag for everybody: the host's game decides whether the shop has it (SyncParty "ShopBag"). Whoever takes it,
-- the whole party goes to the fight with Charon:
--   * the host's hero: the game's own flow; "ShopSteal" removes the bag on the guests.
--   * a guest: its game plays the theft and would then leave (LeaveRoomWithNoDoor), which a guest cannot do (the
--     host changes rooms): until 0.6.15 it stood on a black screen with its hero invisible. Now the guest asks the
--     host ("StealRequest"); the host's game plays the theft too and leaves, and everybody follows as into any room.
-- After the fight the card (Charon's discount) drops on the host only (the boss' own script): when the host takes
-- it, every guest's hero gets the same trait ("CharonCard").
local function RemoveBag()
	local n = 0
	for _, id in pairs(GetIdsByType({ Name = "ForbiddenShopItem" }) or {}) do
		pcall(Destroy, { Id = id })
		n = n + 1
	end
	return n
end

local function OnStealRequest(d, session)
	if session.role ~= "host" or not Online.IsRemoteId(d.p) or d.map ~= state.map or not InRunRoom() then return end
	if state.stealing == state.map then return end
	log("host: player %s took Charon's forbidden item on %s: the theft plays here too, then everybody goes to the fight", tostring(d.p),
		tostring(state.map))
	state.thief = d.p
	RemoveBag()
	thread(function()
		local ok, err = pcall(ForbiddenShopItemTaken, nil, {})
		if not ok then
			log("host: the theft failed: %s", tostring(err))
			pcall(RemoveInputBlock, { Name = "LeaveRoomPresentation" })
			pcall(RemoveTimerBlock, CurrentRun, "StealPresentation")
			pcall(FullScreenFadeInAnimation)
			state.stealing = nil
		end
	end)
end

local function OnShopSteal(d, session)
	if not IsGuest() or d.map ~= state.map then return end
	local n = RemoveBag()
	if d.th == Me() then return end
	log("guest: player %s took Charon's forbidden item: the bag is gone here too (%d removed); the host leaves for the fight",
		tostring(d.th), n)
	if SyncRoom.ShowText then pcall(SyncRoom.ShowText, "P" .. tostring(d.th) .. " took Charon's forbidden item", 5000) end
end

local function OnCharonCard(d, session)
	if not IsGuest() then return end
	local hero = CoopPlayers.GetHero(1)
	if not hero then return end
	for _, tr in pairs(hero.Traits or {}) do
		if tr.Name == "DiscountTrait" then return end
	end
	thread(function()
		local ok, err = pcall(AddTraitToHero, { TraitName = "DiscountTrait" })
		log("guest: the host took Charon's card: this PC's hero gets the discount too: %s", ok and "ok" or tostring(err))
	end)
end

---------------------------------------------------------------- wrappers

---------------------------------------------------------------- the shop's stock is each player's own (0.6.17)

-- The game takes a bought item out of the room's Store.StoreOptions (RemoveStoreItem), and a room that is entered
-- again (the Styx hub, D_Hub) builds its shop from what the last visit left (GetPreviousStore). The Store is the
-- host's (CurrentRun goes to the guests with every room), so what the host had bought was gone for everybody at the
-- next visit (seen by the user: "P1 bought the 450 boon, P2 no longer sees it"), and what a guest had bought stood
-- there again. Now the Store keeps its full stock and each PC keeps the list of what its own hero bought, per room
-- name, and leaves those out when its own shop is set up. The host's list is in CurrentRun (in its save); a guest's
-- is this table (for one escape).
local function BoughtList(create)
	local room = CurrentRun and CurrentRun.CurrentRoom
	if not room or not room.Name then return nil end
	local all
	if Session().role == "guest" then
		state.bought = state.bought or {}
		all = state.bought
	else
		if not CurrentRun.HadesOnlineShopBought and create then CurrentRun.HadesOnlineShopBought = {} end
		all = CurrentRun.HadesOnlineShopBought
	end
	if not all then return nil end
	if not all[room.Name] and create then all[room.Name] = {} end
	return all[room.Name]
end

local function StoreNames(options)
	local names = {}
	for _, data in pairs(options or {}) do
		names[#names + 1] = tostring(data.Type == "Boon" and data.Args and data.Args.ForceLootName or data.Name)
	end
	table.sort(names)
	return table.concat(names, ",")
end

---------------------------------------------------------------- urn looks, valuable urns, the fishing spot (0.6.20)

-- Which urn has which look and which ones are the valuable (golden) ones was rolled by every PC for itself (the
-- game's RandomizeBreakables and HandleBreakableSwap run in each PC's room start): a guest saw a golden urn where
-- the host had a plain one. The host's roll is the room's: it sends every urn's look and the valuable ones
-- ("Urns"); a guest does not roll valuable urns itself and sets the host's.
local function HostSendUrns(map)
	local room = CurrentRun and CurrentRun.CurrentRoom
	if not room or not IsHost() or not InRunRoom() or state.map ~= map then return end
	local states, list, gold = room.ObjectStates or {}, {}, 0
	for id, e in pairs(ActiveEnemies or {}) do
		local st = states[id]
		if IsBreakable(e) and not e.IsDead and type(st) == "table" and type(st.Animation) == "string" then
			local v = st.MoneyDropOnDeath ~= nil and e.ValueOptions ~= nil
			if v then gold = gold + 1 end
			list[#list + 1] = { i = id, a = st.Animation, f = st.FlipHorizontal and 1 or nil, v = v and 1 or nil }
		end
	end
	if #list == 0 then return end
	if Send("Urns", { map = map, u = list }) then
		log("host: %s: the looks of %d urn(s) sent to the guests, %d of them valuable", tostring(map), #list, gold)
	end
end

local function OnUrns(d, session)
	if session.role ~= "guest" or d.p ~= 1 or type(d.map) ~= "string" or type(d.u) ~= "table" then return end
	thread(function()
		local waited = 0
		while (state.map ~= d.map or not (CurrentRun and CurrentRun.CurrentRoom) or (SyncRoom.state and SyncRoom.state.following))
			and waited < 60 do
			wait(0.25)
			waited = waited + 0.25
		end
		if state.map ~= d.map or not IsGuest() then return end
		wait(0.5) -- after the room's own start (its own roll of the looks)
		if state.map ~= d.map then return end
		local room = CurrentRun.CurrentRoom
		local set, gold, bad = 0, 0, 0
		for _, u in ipairs(d.u) do
			local e = type(u) == "table" and ActiveEnemies and ActiveEnemies[u.i]
			if IsBreakable(e) and not e.IsDead and not state.broken[u.i] and type(u.a) == "string" then
				local ok = pcall(function()
					local own = room.ObjectStates and room.ObjectStates[u.i] or {}
					local opt
					if u.v then
						for _, o in ipairs(e.ValueOptions or {}) do
							if o.Animation == u.a then opt = o end
						end
					end
					if opt then
						SetAnimation({ DestinationId = u.i, Name = u.a, OffsetY = opt.OffsetY or 0 })
						e.MoneyDropOnDeath = opt.MoneyDropOnDeath
						if opt.DataOverrides then OverwriteTableKeys(e, opt.DataOverrides) end
						gold = gold + 1
					elseif own.Animation ~= u.a then
						SetAnimation({ DestinationId = u.i, Name = u.a })
					end
					if (own.FlipHorizontal and true or false) ~= (u.f == 1) then FlipHorizontal({ Id = u.i }) end
					RecordObjectState(room, u.i, "Animation", u.a)
					RecordObjectState(room, u.i, "FlipHorizontal", u.f == 1 or nil)
				end)
				if ok then set = set + 1 else bad = bad + 1 end
			end
		end
		log("guest: %s: the host's urn looks set here: %d of %d (%d valuable, %d failed)", tostring(d.map), set, #d.u, gold, bad)
	end)
end

-- The fishing spot: the host's game picks it (HandleSecretSpawns); it comes with "RoomSecrets" and stands on every
-- PC. One catch per room: the first player to cast takes it (the spot goes for the others, "HeroFish" start); a
-- guest's catch is recorded in the host's save ("HeroFish" catch).
local function OnHeroFish(d, session)
	if d.p == Me() or d.map ~= state.map or not InRunRoom() then return end
	if session.role == "guest" and not IsGuest() then return end
	local name = Online.PlayerName(d.p) or ("Player " .. tostring(d.p))
	local room = CurrentRun and CurrentRun.CurrentRoom
	if d.k == "start" then
		local id = room and room.FishingPointId
		if id and not room.CompletedFishing and not (CurrentRun.Hero and CurrentRun.Hero.FishingStarted) then
			room.CompletedFishing = true
			pcall(UseableOff, { Id = id })
			pcall(Destroy, { Id = id })
		end
		pcall(SyncRoom.ShowText, string.format("%s is fishing", tostring(name)), 4000)
		log("player %s fishes at this room's spot: gone here", tostring(d.p))
	elseif d.k == "catch" and type(d.f) == "string" then
		if session.role == "host" and FishingData and FishingData.FishValues and FishingData.FishValues[d.f]
			and state.fishGot[d.p] ~= state.map then
			state.fishGot[d.p] = state.map
			state.fishRelay = true
			local ok, err = pcall(RecordFish, d.f)
			state.fishRelay = false
			log("host: player %s caught %s: recorded in the host's save (%s)", tostring(d.p), d.f, ok and "ok" or tostring(err))
		end
		pcall(SyncRoom.ShowText, string.format("%s caught a fish", tostring(name)), 4000)
	end
end

---------------------------------------------------------------- story characters (0.6.19)

-- Sisyphus, Eurydice and Patroclus (and Bouldy) stand on every PC: each player talks to them on their own PC and
-- takes their own gift from them, as with every room reward. What was wrong around that:
--   * Sisyphus' obols were shared on top (the "Sisyphus" source): three players who each chose obols got three
--     shares each. They are each player's own now.
--   * a guest that chose his Darkness got it in its copy of the save only, which is thrown away. A guest's pick
--     now goes to the host's save ("GuestGain") and from there to everybody's counter, as every gain of the host.
--   * giving nectar changes the save, which is the host's alone: a guest's gift to anybody is refused with a text.
--     Bouldy is the exception (his answer to a gift is a blessing for this run): the host's save pays the nectar
--     ("GuestSpend").
--   * the others did not know what a player took: one line of text on their screens ("HeroNpc").

local NPC_BENEFITS = {
	SisyphusHealing = { "Sisyphus", "health" }, SisyphusMetaPoints = { "Sisyphus", "Darkness" },
	SisyphusMoney = { "Sisyphus", "obols" }, PatroclusBuff = { "Patroclus", "a blessing" },
	EurydiceBuff = { "Eurydice", "a blessing" }, AddRandomBouldyBlessing = { "Bouldy", "a blessing" },
}
local TEXT_NO_GIFT = "Only the host can give gifts: the save is the host's."

local function BenefitText(fnName, args)
	local b = NPC_BENEFITS[fnName]
	local what = b[2]
	if type(args) == "table" then
		if fnName == "PatroclusBuff" then
			local trait = tostring(args.TraitName)
			what = (args.LastStand and "a Death Defiance") or (trait:find("LastStandHeal", 1, true) and "Death Defiance refilled")
				or (trait:find("DoorHeal", 1, true) and "healing between rooms")
				or (trait:find("ImprovedWeapon", 1, true) and "a stronger attack") or what
		elseif fnName == "EurydiceBuff" then
			what = (args.BoonRarity and "2 boons made rarer") or (args.StackTraits and "4 boons +1 level")
				or (args.BuffFutureRarity and "rarer boons to come") or what
		end
	end
	return b[1], what
end

local function OnHeroNpc(d, session)
	if d.p == Me() or d.map ~= state.map or type(d.who) ~= "string" or type(d.what) ~= "string" then return end
	if session.role == "guest" and not IsGuest() then return end
	local name = Online.PlayerName(d.p) or ("Player " .. tostring(d.p))
	pcall(SyncRoom.ShowText, string.format("%s: %s gave %s", tostring(name), d.who:sub(1, 20), d.what:sub(1, 40)), 5000)
	log("player %s took %s from %s (shown as a text)", tostring(d.p), d.what, d.who)
end

-- host: a guest took Sisyphus' Darkness
local function OnGuestGain(d, session)
	if session.role ~= "host" or d.map ~= state.map or not InRunRoom() then return end
	if d.nm ~= "MetaPoints" or type(d.a) ~= "number" or d.a <= 0 or d.a > 2000 then return end
	if state.guestGain[d.p] == state.map then return end -- (once per player and room)
	state.guestGain[d.p] = state.map
	state.gainFrom = d.p
	local ok, err = pcall(AddResource, d.nm, math.floor(d.a + 0.5), "HadesOnlineGuest")
	state.gainFrom = nil
	log("host: player %s took %s Darkness from Sisyphus: added to the host's save (%s)", tostring(d.p), tostring(d.a),
		ok and "ok" or tostring(err))
end

-- host: a guest gave Bouldy nectar
local function OnGuestSpend(d, session)
	if session.role ~= "host" or d.map ~= state.map or not InRunRoom() then return end
	if (d.nm ~= "GiftPoints" and d.nm ~= "SuperGiftPoints") or type(d.a) ~= "number" or d.a <= 0 or d.a > 5 then return end
	local has = HasResource(d.nm, d.a)
	if has then pcall(SpendResource, d.nm, d.a, "HadesOnlineGuest") end
	log("host: player %s gave Bouldy %s %s: %s", tostring(d.p), tostring(d.a), d.nm,
		has and "taken from the host's save" or "the host's save has none (not taken)")
end

local function Install()
	if state.installed then return end
	if type(Kill) ~= "function" or type(AddMoney) ~= "function" or type(DoReaction) ~= "function" then return end
	state.installed = true
	Wrap("HandleSecretSpawns", function(base, currentRun, ...)
		local r = { base(currentRun, ...) }
		if IsHost() then
			local ok, err = pcall(HostSendSecrets, "room start")
			if not ok then log("host: RoomSecrets failed: %s", tostring(err)) end
			-- 0.6.20: the urns' looks, once the game's room start has rolled the valuable ones (right after this)
			local map = state.map
			thread(function()
				wait(0.2)
				local okU, errU = pcall(HostSendUrns, map)
				if not okU then log("host: Urns failed: %s", tostring(errU)) end
			end)
		end
		return table.unpack(r)
	end)
	-- 0.6.20: a guest does not roll valuable urns itself (the host's come with "Urns")
	Wrap("HandleBreakableSwap", function(base, ...)
		if IsGuest() and InRunRoom() then return end
		return base(...)
	end)
	-- 0.6.20: the fishing spot
	Wrap("StartFishing", function(base, fishingPointId, ...)
		if Connected() and InRunRoom() then
			Send("HeroFish", { map = state.map, k = "start" })
			log("this PC's hero fishes at the room's spot %s: it goes for the other players", tostring(fishingPointId))
		end
		return base(fishingPointId, ...)
	end)
	Wrap("RecordFish", function(base, fishName, ...)
		local r = { base(fishName, ...) }
		if not state.fishRelay and Connected() and InRunRoom() and type(fishName) == "string" then
			Send("HeroFish", { map = state.map, k = "catch", f = fishName })
			log("this PC's hero caught %s: %s", fishName, IsHost() and "in the host's save" or "sent to the host's save")
		end
		return table.unpack(r)
	end)
	-- 0.6.20: a guest's clocks run while the host's do (see OnRunClock)
	Wrap("UpdateTimers", function(base, elapsed, ...)
		local c = state.clock
		if c and CurrentRun and CurrentRun.Hero and OnlineTimeMs() - c.at < 3000 and IsGuest() and InRunRoom() then
			if not CurrentRun.Hero.IsDead then SyncWorld.GuestTimers(elapsed) end
			return
		end
		return base(elapsed, ...)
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
				victim.MoneyDropOnDeath = nil -- (0.6.20: the food of a healing urn does drop: one per player)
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
			if Send("ResGain", { nm = name, a = amount, from = state.gainFrom }) then
				log("host: gained %s %s (%s): added on every guest too", tostring(amount), name, tostring(source))
			end
		elseif IsGuest() and InRunRoom() and name == "MetaPoints" and source == "RoomRewardMetaPointDrop"
			and state.sisyphusMeta == state.map and type(amount) == "number" and amount > 0 then
			-- this PC's hero picked up the Darkness it chose from Sisyphus: the host's save gets it
			state.sisyphusMeta = nil
			Send("GuestGain", { map = state.map, nm = name, a = amount })
			log("guest: this PC's hero took %s Darkness from Sisyphus: sent to the host's save", tostring(amount))
		end
		return table.unpack(r)
	end)
	-- 0.6.19: story characters
	for fnName in pairs(NPC_BENEFITS) do
		Wrap(fnName, function(base, source, args, ...)
			if Connected() and InRunRoom() then
				local who, what = BenefitText(fnName, args)
				Send("HeroNpc", { map = state.map, who = who, what = what })
				log("this PC's hero takes %s from %s (%s): told to the others", what, who, fnName)
				if fnName == "SisyphusMetaPoints" and IsGuest() then state.sisyphusMeta = state.map end
			end
			return base(source, args, ...)
		end)
	end
	Wrap("AttemptGift", function(base, run, target, ...)
		if IsGuest() and InRunRoom() and type(target) == "table" then
			if tostring(target.Name) ~= "NPC_Bouldy_01" then
				local now = OnlineTimeMs()
				if now - (state.giftText or 0) > 3000 then
					state.giftText = now
					pcall(SyncRoom.ShowText, TEXT_NO_GIFT)
					log("guest: a gift to %s refused: the save is the host's", tostring(target.Name))
				end
				return
			end
			state.giftSpend = state.map
		end
		return base(run, target, ...)
	end)
	Wrap("SpendResource", function(base, name, amount, source, ...)
		local r = { base(name, amount, source, ...) }
		if state.giftSpend == state.map and IsGuest() and (name == "GiftPoints" or name == "SuperGiftPoints")
			and type(amount) == "number" and amount > 0 then
			state.giftSpend = nil
			Send("GuestSpend", { map = state.map, nm = name, a = amount })
			log("guest: this PC's hero gave Bouldy %s %s: the host's save pays", tostring(amount), name)
		end
		return table.unpack(r)
	end)
	-- 0.6.16: a player calls its companion
	Wrap("DoAssist", function(base, unit, ...)
		if Connected() and InRunRoom() and type(unit) == "table" and unit == CoopPlayers.GetHero(1) then
			local assist
			for _, a in pairs(unit.AssistWeapons or {}) do assist = a break end
			if type(assist) == "table" and assist.TraitName then
				local x, y
				pcall(function()
					local id = GetClosest({ Id = unit.ObjectId, DestinationName = "EnemyTeam", IgnoreInvulnerable = true,
						IgnoreHomingIneligible = true, Distance = 1200 })
					if not id or id == 0 then id = unit.ObjectId end
					local l = GetLocation({ Id = id })
					x, y = l.X, l.Y
				end)
				Send("HeroAssist", { tr = assist.TraitName, x = x, y = y, du = type(assist.Duration) == "number" and assist.Duration or nil })
				log("this PC's hero calls its companion (%s, %s): told to the others", tostring(assist.TraitName),
					tostring(assist.FunctionName or assist.WeaponName))
			end
		end
		return base(unit, ...)
	end)
	-- a guest's summoned companion is the host's unit (HeroAssist): nothing spawned here
	for name in pairs(SUMMONS) do
		Wrap(name, function(base, ...)
			if IsGuest() and InRunRoom() then
				log("guest: %s: the companion is spawned by the host (mirrored here)", name)
				return
			end
			return base(...)
		end)
	end
	-- 0.6.16: Charon's forbidden item is taken
	Wrap("ForbiddenShopItemTaken", function(base, source, args, ...)
		if IsHost() and InRunRoom() then
			if state.stealing == state.map then return end
			state.stealing = state.map
			local thief = state.thief or Me()
			state.thief = nil
			Send("ShopSteal", { map = state.map, th = thief })
			log("host: Charon's forbidden item taken by player %s: told to the guests; everybody goes to the fight", tostring(thief))
			if thief ~= Me() and SyncRoom.ShowText then
				pcall(SyncRoom.ShowText, "P" .. tostring(thief) .. " took Charon's forbidden item", 5000)
			end
			return base(source, args, ...)
		end
		if IsGuest() and InRunRoom() then
			local map = state.map
			Send("StealRequest", { map = map })
			log("guest: Charon's forbidden item taken: the host is asked to go to the fight (everybody follows)")
			-- (the game's own theft scene here; its room change at the end is the host's)
			local r = { pcall(base, source, args, ...) }
			if not r[1] then log("guest: the theft scene failed: %s", tostring(r[2])) end
			pcall(RemoveInputBlock, { Name = "LeaveRoomPresentation" })
			pcall(RemoveTimerBlock, CurrentRun, "StealPresentation")
			-- the host did not leave (it could not): not on a black screen for good
			thread(function()
				wait(12)
				if state.map == map and CurrentRun and CurrentRun.Hero and CurrentRun.Hero.ObjectId then
					log("guest: the host did not leave for the fight within 12 s: this PC's screen and hero back")
					pcall(FullScreenFadeInAnimation)
					pcall(SetAlpha, { Id = CurrentRun.Hero.ObjectId, Fraction = 1.0, Duration = 0.3 })
					pcall(ShowCombatUI)
				end
			end)
			return
		end
		return base(source, args, ...)
	end)
	-- the card after the fight with Charon (the host's only)
	Wrap("LeaveCharonFight", function(base, ...)
		if IsGuest() and InRunRoom() then
			log("guest: LeaveCharonFight: the host leaves the fight (it takes its card)")
			return
		end
		if IsHost() and InRunRoom() then
			Send("CharonCard", { map = state.map })
			log("host: Charon's card taken: every guest's hero gets the discount too")
		end
		return base(...)
	end)
	-- 0.6.17: see BoughtList
	state.baseRemoveStoreItem = Wrap("RemoveStoreItem", function(base, args, ...)
		local room = CurrentRun and CurrentRun.CurrentRoom
		if type(args) ~= "table" or not InRunRoom() or Session().role == nil or not room or not room.Store
			or IsEmpty(room.Store.StoreOptions) then
			return base(args, ...)
		end
		local list = BoughtList(true)
		if not list then return base(args, ...) end
		list[#list + 1] = { Name = args.Name, IsBoon = args.IsBoon, StackNum = args.StackNum,
			BoonRaritiesOverride = args.BoonRaritiesOverride and ShallowCopyTable(args.BoonRaritiesOverride) or nil }
		room.StoreItemsPurchased = (room.StoreItemsPurchased or 0) + 1
		log("%s: this PC's hero bought %s in the shop of %s: left out of this PC's shop from now on (%d bought here); the "
			.. "shop's stock stays as it is for the other players (%d item(s))", Session().role == "host" and "host" or "guest",
			tostring(args.Name), tostring(room.Name), #list, TableLength(room.Store.StoreOptions))
	end)
	Wrap("SpawnStoreItemsInWorld", function(base, ...)
		local room = CurrentRun and CurrentRun.CurrentRoom
		local list = BoughtList(false)
		if not state.baseRemoveStoreItem or not list or #list == 0 or not room.Store or IsEmpty(room.Store.StoreOptions) then
			return base(...)
		end
		local full, purchased = room.Store.StoreOptions, room.StoreItemsPurchased
		room.Store.StoreOptions = DeepCopyTable(full)
		for _, a in ipairs(list) do pcall(state.baseRemoveStoreItem, a) end -- the game's own matching, on the copy
		room.StoreItemsPurchased = purchased
		local mine = StoreNames(room.Store.StoreOptions)
		local results = { pcall(base, ...) }
		room.Store.StoreOptions = full
		log("%s: the shop of %s for this PC's hero: %s (stock: %s; %d bought here earlier)", Session().role == "host" and "host" or "guest",
			tostring(room.Name), mine, StoreNames(full), #list)
		if not results[1] then error(results[2], 0) end
		return table.unpack(results, 2)
	end)
	log("installed: wells and pools per player, shared floor obols, urns and pillars, resource gains, companions, Charon's bag")
end

---------------------------------------------------------------- the run's clocks (0.6.20)

-- The run's time and the Tight Deadline countdown ran on every PC by itself (each game stops them for its own
-- blocks: a menu, a dialogue, a boss's intro; a guest's often did not run at all), so the countdown of one player
-- could be far from another's. The host's are the party's: it sends them twice a second with whether they run; a
-- guest's clocks run exactly while the host's do and are set to the host's when off (the penalty at 0 stays each
-- player's own hero's).
local CLOCK_MS = 500

local function OnRunClock(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not IsGuest() or not InRunRoom() or not CurrentRun then return end
	state.clock = { at = OnlineTimeMs(), run = d.run == 1, brun = d.brun == 1 }
	local off = 0
	if type(d.g) == "number" and type(CurrentRun.GameplayTime) == "number" and math.abs(CurrentRun.GameplayTime - d.g) > 0.3 then
		off = math.max(off, math.abs(CurrentRun.GameplayTime - d.g))
		CurrentRun.GameplayTime = d.g
	end
	if type(d.b) == "number" and type(CurrentRun.BiomeTime) == "number" and math.abs(CurrentRun.BiomeTime - d.b) > 0.3 then
		off = math.max(off, math.abs(CurrentRun.BiomeTime - d.b))
		CurrentRun.BiomeTime = d.b
	end
	if d.act ~= nil then CurrentRun.ActiveBiomeTimer = d.act == 1 end
	if off > 0 and (Count("clockSet") <= 5 or off > 5) then
		log("guest: the run's clocks set to the host's (run time %s, countdown %s; this PC's was off by %.1f s; set %d time(s))",
			tostring(d.g), tostring(d.b), off, state.counts and state.counts.clockSet or 0)
	end
end

-- guest: the game's own clock update, driven by the host's "runs / stands"
function SyncWorld.GuestTimers(elapsed)
	local c = state.clock
	if not c.run or type(elapsed) ~= "number" or type(CurrentRun.GameplayTime) ~= "number" then return end
	CurrentRun.GameplayTime = CurrentRun.GameplayTime + elapsed
	if c.brun and CurrentRun.ActiveBiomeTimer and type(CurrentRun.BiomeTime) == "number" then
		CurrentRun.BiomeTime = CurrentRun.BiomeTime - elapsed
		if CurrentRun.BiomeTime <= 30 and (CurrentRun.BiomeTime + elapsed) > 30 then
			BiomeTimerAboutToExpirePresentation()
		elseif CurrentRun.BiomeTime <= 0 and (CurrentRun.BiomeTime + elapsed) > 0 then
			BiomeTimerExpiredPresentation()
		end
	end
end

function SyncWorld.Tick()
	if not IsHost() or not InRunRoom() or not CurrentRun or type(CurrentRun.GameplayTime) ~= "number" then return end
	local now = OnlineTimeMs()
	if now - (state.clockAt or 0) < CLOCK_MS then return end
	state.clockAt = now
	local run = IsEmpty(CurrentRun.BlockTimerFlags or {}) and not (CurrentRun.Hero and CurrentRun.Hero.IsDead)
	local okP, paused = pcall(IsBiomeTimerPaused)
	local ok = Session():Send("RunClock", { g = math.floor(CurrentRun.GameplayTime * 10 + 0.5) / 10,
		b = type(CurrentRun.BiomeTime) == "number" and math.floor(CurrentRun.BiomeTime * 10 + 0.5) / 10 or nil,
		act = CurrentRun.ActiveBiomeTimer and 1 or 0, run = run and 1 or 0,
		brun = (CurrentRun.ActiveBiomeTimer and not (okP and paused)) and 1 or 0 }, false)
	if ok and Count("clockSent") == 1 then log("host: the run's clocks go to the guests every %d ms", CLOCK_MS) end
end

function SyncWorld.Init(syncRoom)
	SyncRoom = syncRoom
	Online.Handlers.RunClock = OnRunClock
	Online.Ticker.Add("world", SyncWorld.Tick)
	Online.Handlers.RoomSecrets = OnRoomSecrets
	Online.Handlers.Urns = OnUrns
	Online.Handlers.HeroFish = OnHeroFish
	Online.Handlers.HeroMoney = OnHeroMoney
	Online.Handlers.HeroBreak = OnHeroBreak
	Online.Handlers.ResGain = OnResGain
	Online.Handlers.HeroNpc = OnHeroNpc
	Online.Handlers.GuestGain = OnGuestGain
	Online.Handlers.GuestSpend = OnGuestSpend
	Online.Handlers.HeroAssist = OnHeroAssist
	Online.Handlers.StealRequest = OnStealRequest
	Online.Handlers.ShopSteal = OnShopSteal
	Online.Handlers.CharonCard = OnCharonCard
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
				state.broken, state.stage, state.stealing, state.thief = {}, {}, nil, nil
				state.sisyphusMeta, state.giftSpend, state.gainFrom = nil, nil, nil
				if state.map == "RoomOpening" or state.map == "DeathArea" or state.map == "RoomPreRun" then state.bought = nil end
				if Session().role == "host" then state.secrets = nil end
				pcall(Install)
			end
		}
	end)
	log("initialised (role %s)", tostring(Session().role))
end

return SyncWorld
