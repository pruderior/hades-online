--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- 0.6.6: playing together.
--
--   * Revive: next to a downed player (its puppet lies on the ground), hold
--     Interact (E / the pad's interact button) for the settings' time
--     (Settings reviveHold, 3 s): "HeroRevive" (relayed to everybody like the
--     other Hero* messages); the downed player's PC stands its hero up with the
--     settings' health (reviveHealth, 10).
--   * Damage: the host counts every player's damage to the enemies (its own
--     hits and the guests' hits it applies, the game's Damage with that
--     player's hero as the attacker): "Dmg" to the guests every second, the
--     share per player in the player list (SyncParty) when the damage meter is
--     on; the last 8 s are each player's DPS.
--   * Boss targets: a boss (enemy.IsBoss) goes for the player with the highest
--     DPS (the other enemies keep the nearest player, coop fork).
--   * Enemy damage: an enemy's hit on this PC's hero x (1 + enemyDamage% per
--     extra player) (each player's PC judges the hits on its own hero).
--

local Online = ModRequire "Online.lua"
local Settings = ModRequire "Settings.lua"
local CoopPlayers = ModRequire "../coop/CoopPlayers.lua"
local EnemyAiHooks = ModRequire "../coop/hooks/EnemyAiHooks.lua"
local SyncHero = ModRequire "SyncHero.lua"

local Teamplay = {}

local REVIVE_RANGE = 200
local DMG_SEND_MS = 1000

local state = {
	run = nil,            -- CurrentRun the damage totals belong to (host)
	total = {},           -- [playerId] = damage this run (host)
	room = {}, roomMap = nil, -- [playerId] = damage in the current room (host)
	recent = {},          -- { t, p, a } of the last DPS window (host)
	peak = {},            -- [playerId] = highest DPS this run (host)
	downs = {}, revives = {}, -- [playerId] = times down / players revived this run (host)
	downNow = {},         -- [playerId] = down right now (host, for counting)
	shown = {},           -- [playerId] = { a = run, r = room, d = dps }, as last known on this PC
	dmgSentAt = 0, dmgChanged = false,
	revive = nil,         -- { target, since, unit, prompt, at } while next to a downed player
	reviveCooldown = {},  -- [playerId] = time until which no new revive of it starts
	summary = nil,        -- the end-of-escape summary on screen { ids, until }
}
Teamplay.state = state

local SyncRoom, SyncParty

local function log(fmt, ...)
	OnlineLog(string.format("[team] " .. fmt, ...))
end

local function Session() return Online.Session end

local function DpsWindowMs()
	return (tonumber(Settings.Get("dpsWindow")) or 10) * 1000
end

local function PlayerCount()
	local s = Session()
	if not s or not s:IsConnected() then return 1 end
	return #s:RemotePlayerIds() + 1
end

local function InRun()
	return SyncRoom and SyncRoom.InRunRoom and SyncRoom.InRunRoom() or false
end

-- the network player id of a hero table on this PC (its own hero or a puppet), nil for anything else
local function PlayerOfHero(hero)
	local coop = hero and CoopPlayers.GetPlayerByHero(hero)
	return coop and Online.NetIdOfCoop(coop) or nil
end

local function Text(text, ms)
	if SyncRoom and SyncRoom.ShowText then SyncRoom.ShowText(text, ms or 2500) end
end

---------------------------------------------------------------- damage (host)

local function ResetIfNewRun()
	if state.run ~= CurrentRun then
		state.run = CurrentRun
		state.recent, state.room, state.downNow = {}, {}, {}
		-- 0.6.8: the run's totals live in the run itself, so the host's save keeps them (its game crashed:
		-- the save starts the room again with the totals up to that room)
		local kept = type(CurrentRun) == "table" and rawget(CurrentRun, "HadesOnlineStats")
		if type(kept) == "table" and type(kept.total) == "table" and type(kept.peak) == "table"
			and type(kept.downs) == "table" and type(kept.revives) == "table" then
			local n = 0
			for _ in pairs(kept.total) do n = n + 1 end
			if n > 0 then log("host: damage totals of %d player(s) from this run's save", n) end
		else
			kept = { total = {}, peak = {}, downs = {}, revives = {} }
			if type(CurrentRun) == "table" then rawset(CurrentRun, "HadesOnlineStats", kept) end
		end
		state.total, state.peak, state.downs, state.revives = kept.total, kept.peak, kept.downs, kept.revives
		state.summarized = false
		state.dmgChanged = true
	end
end

local skipped = {}
local function Skip(why)
	skipped[why] = (skipped[why] or 0) + 1
	if skipped[why] <= 3 then log("host: a hit not counted: %s", why) end
end

-- lost: the health + armour the hit really took (not its amount: a hit on a corpse or one bigger than
-- what was left would count too much)
local function Track(victim, triggerArgs, lost)
	local s = Session()
	if not s or s.role ~= "host" or not s:IsConnected() or type(victim) ~= "table" or type(triggerArgs) ~= "table" then return end
	if not victim.ObjectId or CoopPlayers.GetPlayerByHero(victim) or victim.IsHero then return end
	local amount = tonumber(lost) or 0
	if amount <= 0 then return end
	local attacker = triggerArgs.AttackerTable
	local p = PlayerOfHero(attacker)
	if not p and attacker and attacker.ObjectId then
		-- the attacker's table may be another table of the same unit (hero context): by unit id
		for coop, hero in CoopPlayers.PlayersIterator() do
			if hero and hero.ObjectId == attacker.ObjectId then p = Online.NetIdOfCoop(coop) end
		end
	end
	if not p then return Skip("attacker " .. tostring(attacker and (attacker.Name or attacker.ObjectId)) .. " is no player") end
	state.counted = (state.counted or 0) + 1
	ResetIfNewRun()
	state.total[p] = (state.total[p] or 0) + amount
	state.room[p] = (state.room[p] or 0) + amount
	state.recent[#state.recent + 1] = { t = OnlineTimeMs(), p = p, a = amount }
	state.dmgChanged = true
	-- 0.6.16: the hit's source (DamagePanel)
	if Teamplay.OnCount then
		local ok, err = pcall(Teamplay.OnCount, p, triggerArgs, amount)
		if not ok then Skip("source count: " .. tostring(err)) end
	end
end

local function Dps(p, now)
	local win = DpsWindowMs()
	local sum = 0
	for _, e in ipairs(state.recent) do
		if e.p == p and now - e.t <= win then sum = sum + e.a end
	end
	return sum * 1000 / win
end
Teamplay.Dps = function(p) return Dps(p, OnlineTimeMs()) end

-- the players' down / up changes, counted for the summary (host)
local function CountDowns()
	local ids = { Session().localPlayerId or 1 }
	for _, id in ipairs(Session():RemotePlayerIds()) do ids[#ids + 1] = id end
	for _, id in ipairs(ids) do
		local down
		if id == Session().localPlayerId then
			down = SyncRoom and SyncRoom.IsDown and SyncRoom.IsDown() or false
		else
			local hero = CoopPlayers.GetHero(Online.CoopIndexOf(id))
			down = hero and hero.HadesOnlineDown or false
		end
		if down and not state.downNow[id] then state.downs[id] = (state.downs[id] or 0) + 1 end
		state.downNow[id] = down or nil
	end
end

local function HostDamageTick(now)
	if now - (state.statsAt or 0) >= 10000 then
		state.statsAt = now
		local parts = {}
		for p, a in pairs(state.total) do parts[#parts + 1] = string.format("P%d %.0f", p, a) end
		table.sort(parts)
		if #parts > 0 or (state.counted or 0) > 0 then
			log("host: damage this run: %s (%d hits counted)", table.concat(parts, ", "), state.counted or 0)
		end
	end
	if state.run ~= CurrentRun then ResetIfNewRun() end
	-- a new room: its damage starts at 0
	local map = CurrentRun and CurrentRun.CurrentRoom and CurrentRun.CurrentRoom.Name
	if map ~= state.roomMap then
		state.roomMap = map
		state.room = {}
		state.dmgChanged = true
	end
	pcall(CountDowns)
	-- drop old entries; DPS and its peak
	local win = DpsWindowMs()
	local keep = {}
	for _, e in ipairs(state.recent) do
		if now - e.t <= win then keep[#keep + 1] = e end
	end
	if #keep ~= #state.recent then state.dmgChanged = true end
	state.recent = keep
	if state.dmgChanged and now - state.dmgSentAt >= DMG_SEND_MS then
		state.dmgSentAt = now
		state.dmgChanged = false
		local t, shown = {}, {}
		local ids = {}
		for p in pairs(state.total) do ids[p] = true end
		for p in pairs(state.room) do ids[p] = true end
		for p in pairs(ids) do
			local d = Dps(p, now)
			if d > (state.peak[p] or 0) then state.peak[p] = d end
			local e = { p = p, a = math.floor((state.total[p] or 0) + 0.5), r = math.floor((state.room[p] or 0) + 0.5),
				d = math.floor(d + 0.5) }
			t[#t + 1] = e
			shown[p] = e
		end
		Session():Send("Dmg", { t = t }, false)
		state.shown = shown
	end
end

local function OnDmg(d, session)
	if session.role ~= "guest" or d.p ~= 1 or type(d.t) ~= "table" then return end
	local shown = {}
	for _, e in ipairs(d.t) do
		if type(e) == "table" and tonumber(e.p) and tonumber(e.a) then
			shown[tonumber(e.p)] = { a = tonumber(e.a), r = tonumber(e.r) or 0, d = tonumber(e.d) or 0 }
		end
	end
	state.shown = shown
end

-- One player's damage on this PC: { total, share (0..100), room, dps }, nil before any damage.
function Teamplay.DamageStats(p)
	local sum = 0
	for _, e in pairs(state.shown) do sum = sum + (e.a or 0) end
	local e = state.shown[p]
	if sum <= 0 and not e then return nil end
	return { total = e and e.a or 0, share = sum > 0 and math.floor((e and e.a or 0) * 100 / sum + 0.5) or 0,
		room = e and e.r or 0, dps = e and e.d or 0 }
end

-- Each player's share of the damage this run (0..100), nil without any damage yet.
function Teamplay.DamageShare(p)
	local st = Teamplay.DamageStats(p)
	return st and st.share or nil
end

---------------------------------------------------------------- boss targets (host)

-- EnemyAiHooks.getNearestHero asks this for a boss: the living player with the highest DPS;
-- the current target stays while it does at least 80% of the best DPS (no flip-flopping).
local function BossTarget(enemy)
	if not enemy.HadesOnlineAsked then
		enemy.HadesOnlineAsked = true
		log("boss %s %s: its targets are picked by DPS (host)", tostring(enemy.Name), tostring(enemy.ObjectId))
	end
	local s = Session()
	if not s or s.role ~= "host" or not s:IsConnected() or PlayerCount() < 2 then return nil end
	local now = OnlineTimeMs()
	local best, bestDps, current, currentDps
	for _, hero in CoopPlayers.PlayersIterator() do
		if hero and not hero.IsDead and not hero.HadesOnlineDown and hero.ObjectId then
			local p = PlayerOfHero(hero)
			local dps = p and Dps(p, now) or 0
			if not best or dps > bestDps then best, bestDps = hero, dps end
			if hero == enemy.HadesOnlineTarget then current, currentDps = hero, dps end
		end
	end
	if not best or bestDps <= 0 then return nil end
	if current and currentDps >= bestDps * 0.8 then return current end
	if enemy.HadesOnlineTarget ~= best then
		enemy.HadesOnlineTarget = best
		log("host: boss %s %s now targets player %s (DPS %.0f, the highest of the last %d s)", tostring(enemy.Name),
			tostring(enemy.ObjectId), tostring(PlayerOfHero(best)), bestDps, DpsWindowMs() / 1000)
	end
	return best
end

---------------------------------------------------------------- revive (every PC)

local function DestroyPrompt()
	local r = state.revive
	if r and r.prompt then pcall(Destroy, { Id = r.prompt }) end
	state.revive = nil
end

local function SetPrompt(r, text)
	if r.text == text then return end
	r.text = text
	if not r.prompt then
		local ok, id = pcall(SpawnObstacle, { Name = "BlankObstacle", Group = "Combat_UI_World", DestinationId = r.unit,
			Attach = true, OffsetY = -240, TriggerOnSpawn = false })
		if not ok or not id then return end
		r.prompt = id
		pcall(CreateTextBox, { Id = id, Text = text, FontSize = 20, Font = "AlegreyaSansSCBold", Color = { 255, 230, 150, 255 },
			ShadowColor = { 0, 0, 0, 240 }, ShadowOffset = { 0, 2 }, ShadowBlur = 0, OutlineThickness = 2,
			OutlineColor = { 0, 0, 0, 1 }, Justification = "Center" })
		return
	end
	pcall(ModifyTextBox, { Id = r.prompt, Text = text, AutoSetDataProperties = false })
end

-- the nearest downed puppet within reach of this PC's living hero
local function DownedNearby(me)
	local best, bestD
	for coop, puppet in CoopPlayers.AdditionalHeroesIterator() do
		if puppet and puppet.HadesOnlineDown and puppet.ObjectId then
			local ok, d = pcall(GetDistance, { Id = me.ObjectId, DestinationId = puppet.ObjectId })
			if ok and d and d <= REVIVE_RANGE and (not bestD or d < bestD) then
				best, bestD = { p = Online.NetIdOfCoop(coop), unit = puppet.ObjectId }, d
			end
		end
	end
	return best
end

local function ReviveTick(now)
	local s = Session()
	local me = CoopPlayers.GetMainHero()
	if not s or not s:IsConnected() or not InRun() or not me or not me.ObjectId or me.IsDead
		or (SyncRoom.IsDown and SyncRoom.IsDown()) then
		DestroyPrompt()
		return
	end
	local near = DownedNearby(me)
	if not near or (state.reviveCooldown[near.p] or 0) > now then
		DestroyPrompt()
		return
	end
	local r = state.revive
	if not r or r.target ~= near.p or r.unit ~= near.unit then
		DestroyPrompt()
		r = { target = near.p, unit = near.unit, held = 0, at = now }
		state.revive = r
	end
	local hold = (tonumber(Settings.Get("reviveHold")) or 3) * 1000
	local dt = math.min(200, math.max(0, now - (r.at or now)))
	r.at = now
	local ok, down = pcall(IsControlDown, { Name = "Use" })
	if ok and down then
		r.held = r.held + dt
	else
		r.held = 0
	end
	if r.held >= hold then
		local hp = tonumber(Settings.Get("reviveHealth")) or 10
		s:Send("HeroRevive", { t = r.target, hp = hp }, true)
		if s.role == "host" then state.revives[s.localPlayerId] = (state.revives[s.localPlayerId] or 0) + 1 end
		log("revive: held Interact %.1f s next to player %d: HeroRevive sent (%d health)", r.held / 1000, r.target, hp)
		Text(string.format("You revived P%d", r.target))
		state.reviveCooldown[r.target] = now + 3000
		DestroyPrompt()
		return
	end
	if r.held > 0 then
		SetPrompt(r, string.format("Reviving P%d  %.1f / %.0f s", r.target, r.held / 1000, hold / 1000))
	else
		SetPrompt(r, string.format("Hold Interact (E) to revive P%d", r.target))
	end
end

local function OnHeroRevive(d, session)
	if type(d.t) ~= "number" then return end
	local me = session.localPlayerId
	if session.role == "host" and type(d.p) == "number" then state.revives[d.p] = (state.revives[d.p] or 0) + 1 end
	if d.t == me then
		local hp = tonumber(d.hp) or tonumber(Settings.Get("reviveHealth")) or 10
		if SyncRoom and SyncRoom.ReviveLocal and SyncRoom.ReviveLocal(hp, "revived by player " .. tostring(d.p)) then
			log("revive: player %s revived this PC's hero (%d health)", tostring(d.p), hp)
			Text(string.format("P%s revived you", tostring(d.p)))
		else
			log("revive: HeroRevive from player %s, but this PC's hero is not down", tostring(d.p))
		end
	elseif d.p ~= me then
		Text(string.format("P%s revived P%d", tostring(d.p), d.t))
		state.reviveCooldown[d.t] = OnlineTimeMs() + 3000
	end
end

---------------------------------------------------------------- 0.6.7: a player drops out (host)

-- A player lost its connection (not a "back" / quit) or stopped answering (its Lua is silent, e.g. a
-- crashed script) during an escape: the game holds (the host's simulation nearly stops, the guests'
-- too) until that player is back on the host's map or Settings reconnectWait seconds passed. A player
-- still silent then is dropped (it can join again; its own hero comes back, SyncRoom MY_HERO_STASH).
local hold = nil       -- { p, reason, untilMs, shownS }
local lostAt = {}      -- [playerId] = time it was lost during an escape (host)
local stallSince = {}  -- [playerId] = since when it is silent (host)

local function HoldSpeed(on)
	if on then
		pcall(AddSimSpeedChange, "HadesOnlineHold", { Fraction = 0.005, LerpTime = 0.2, Priority = true })
	else
		pcall(RemoveSimSpeedChange, "HadesOnlineHold", { LerpTime = 0.3 })
	end
end

local function HoldText(h, now)
	local left = math.max(0, math.ceil((h.untilMs - now) / 1000))
	return string.format("P%d %s - waiting for them (%d s)", h.p, h.reason, left), left
end

local function StartHold(p, reason, untilMs)
	hold = { p = p, reason = reason, untilMs = untilMs }
	HoldSpeed(true)
	log("host: hold: player %d %s; the game waits up to %.0f s", p, reason, (untilMs - OnlineTimeMs()) / 1000)
	Session():Send("Hold", { on = true, who = p, why = reason, left = math.floor((untilMs - OnlineTimeMs()) / 1000) }, true)
end

local function EndHold(why)
	if not hold then return end
	log("host: hold over (%s)", why)
	Session():Send("Hold", { on = false, why = why }, true)
	Text("Game on: " .. why, 2500)
	hold = nil
	HoldSpeed(false)
end

-- a remote player is back: answering again and its hero on this map
local function PlayerBack(p)
	local pl = Session().players[p]
	if not pl or pl.state == "stalled" then return false end
	local ps = SyncHero and SyncHero.state and SyncHero.state.players and SyncHero.state.players[p]
	local snap = ps and ps.remoteSnap
	local map = SyncRoom and SyncRoom.state and SyncRoom.state.map
	return snap and map and snap.map == map and OnlineTimeMs() - (ps.snapAt or 0) < 3000 or false
end

local function HostHoldTick(now)
	local s = Session()
	local waitMs = (tonumber(Settings.Get("reconnectWait")) or 0) * 1000
	if waitMs <= 0 or not InRun() then
		if hold then EndHold("not in an escape any more") end
		return
	end
	for _, p in ipairs(s:RemotePlayerIds()) do
		local pl = s.players[p]
		if pl and pl.state == "stalled" then stallSince[p] = stallSince[p] or now else stallSince[p] = nil end
	end
	if not hold then
		for p, at in pairs(lostAt) do
			if now - at < waitMs and not s.players[p] then
				StartHold(p, "lost the connection", at + waitMs)
				return
			end
		end
		for p, since in pairs(stallSince) do
			if now - since > 4000 then
				StartHold(p, "is not answering", since + waitMs)
				return
			end
		end
		return
	end
	local p = hold.p
	if PlayerBack(p) then
		lostAt[p], stallSince[p] = nil, nil
		EndHold(string.format("P%d is back", p))
		return
	end
	if now >= hold.untilMs then
		lostAt[p] = nil
		if s.players[p] and stallSince[p] then
			s:DropPlayer(p, "not answering for the whole hold")
			stallSince[p] = nil
		end
		EndHold(string.format("waited %d s for P%d", math.floor(waitMs / 1000), p))
		return
	end
	local text, left = HoldText(hold, now)
	if hold.shownS ~= left then
		hold.shownS = left
		Text(text, 1500)
		if left % 5 == 0 then s:Send("Hold", { on = true, who = p, why = hold.reason, left = left }, true) end
	end
end

-- guests: the host holds the game
local guestHold = nil
local function OnHold(d, session)
	if session.role ~= "guest" or d.p ~= 1 then return end
	if d.on then
		if not guestHold then
			HoldSpeed(true)
			log("guest: the host holds the game (player %s %s)", tostring(d.who), tostring(d.why))
		end
		guestHold = { who = d.who, why = d.why, untilMs = OnlineTimeMs() + (tonumber(d.left) or 0) * 1000 }
	elseif guestHold then
		guestHold = nil
		HoldSpeed(false)
		log("guest: the hold is over (%s)", tostring(d.why))
		Text("Game on: " .. tostring(d.why), 2500)
	end
end

local function GuestHoldTick(now)
	if not guestHold then return end
	local s = Session()
	if not s:IsConnected() then
		guestHold = nil
		HoldSpeed(false)
		return
	end
	local left = math.max(0, math.ceil((guestHold.untilMs - now) / 1000))
	if guestHold.shownS ~= left then
		guestHold.shownS = left
		Text(string.format("P%s %s - waiting for them (%d s)", tostring(guestHold.who), tostring(guestHold.why), left), 1500)
	end
end

---------------------------------------------------------------- the escape's summary

local function HideSummary()
	local sm = state.summary
	state.summary = nil
	if sm then pcall(Destroy, { Ids = sm.ids }) end
end

local function ShowSummary(lines)
	HideSummary()
	local ids = {}
	for i, line in ipairs(lines) do
		local ok, id = pcall(CreateScreenObstacle, { Name = "BlankObstacle", Group = "Combat_Menu_Overlay", X = 960, Y = 260 + (i - 1) * 40 })
		if ok and id then
			ids[#ids + 1] = id
			pcall(CreateTextBox, { Id = id, Text = line, FontSize = i == 1 and 30 or 22, Font = "AlegreyaSansSCBold",
				Color = i == 1 and { 255, 230, 150, 255 } or { 255, 255, 255, 255 }, ShadowColor = { 0, 0, 0, 240 },
				ShadowOffset = { 0, 2 }, ShadowBlur = 0, OutlineThickness = 3, OutlineColor = { 0, 0, 0, 1 }, Justification = "Center" })
		end
	end
	state.summary = { ids = ids, untilMs = OnlineTimeMs() + 30000 }
	log("summary shown (%d lines): %s", #lines, table.concat(lines, " | "))
end

-- Host: back in the House after an escape with damage counted: every player's numbers to everybody.
local function HostSummaryTick()
	-- 0.6.10: also with no damage counted when somebody went down (an escape lost at once)
	if state.summarized or InRun() or not state.run or (next(state.total) == nil and next(state.downs) == nil) then return end
	if not (CurrentRun and CurrentRun.CurrentRoom) then return end
	state.summarized = true
	local ids, seen = {}, {}
	for _, t in ipairs({ state.total, state.downs }) do
		for p in pairs(t) do
			if not seen[p] then seen[p] = true; ids[#ids + 1] = p end
		end
	end
	local sum = 0
	for _, p in ipairs(ids) do sum = sum + (state.total[p] or 0) end
	table.sort(ids, function(a, b)
		local ta, tb = state.total[a] or 0, state.total[b] or 0
		if ta ~= tb then return ta > tb end
		return a < b
	end)
	local rooms = CurrentRun.RoomHistory and #CurrentRun.RoomHistory or 0
	local lines = { string.format("Escape summary: %d rooms", rooms) }
	for _, p in ipairs(ids) do
		local name = Online.PlayerName and Online.PlayerName(p) or ("Player " .. p)
		lines[#lines + 1] = string.format("P%d %s: damage %d (%d%%), peak DPS %d, down %d, revived %d", p, tostring(name),
			math.floor((state.total[p] or 0) + 0.5), sum > 0 and math.floor((state.total[p] or 0) * 100 / sum + 0.5) or 0,
			math.floor((state.peak[p] or 0) + 0.5), state.downs[p] or 0, state.revives[p] or 0)
	end
	Session():Send("RunSummary", { lines = lines }, true)
	ShowSummary(lines)
end

local function OnRunSummary(d, session)
	if session.role ~= "guest" or d.p ~= 1 or type(d.lines) ~= "table" then return end
	local lines = {}
	for _, l in ipairs(d.lines) do if type(l) == "string" then lines[#lines + 1] = l end end
	if #lines > 0 then ShowSummary(lines) end
end

---------------------------------------------------------------- enemy damage (every PC)

local function ScaleHeroDamage(multiplier, attacker, victim)
	if type(multiplier) ~= "number" or type(victim) ~= "table" or type(attacker) ~= "table" then return multiplier end
	if CoopPlayers.GetPlayerByHero(victim) ~= 1 or CoopPlayers.GetPlayerByHero(attacker) then return multiplier end
	local n = PlayerCount()
	if n < 2 or not InRun() then return multiplier end
	local pct = tonumber(Settings.Get("enemyDamage")) or 0
	if pct <= 0 then return multiplier end
	return multiplier * (1 + pct / 100 * (n - 1))
end

---------------------------------------------------------------- init

-- The game's Combat.lua is loaded after this module's Init: the wrappers go on once its functions exist.
local function InstallWrappers()
	if state.wrapped or type(Damage) ~= "function" or type(CalculateDamageMultipliers) ~= "function" then return end
	state.wrapped = true
	local baseDamage = Damage
	Damage = function(victim, triggerArgs, ...)
		local before = type(victim) == "table" and not victim.IsDead and ((tonumber(victim.Health) or 0) + (tonumber(victim.HealthBuffer) or 0)) or nil
		local r = { baseDamage(victim, triggerArgs, ...) }
		local after = type(victim) == "table" and ((tonumber(victim.Health) or 0) + (tonumber(victim.HealthBuffer) or 0)) or nil
		local ok, err = pcall(Track, victim, triggerArgs, (before and after) and math.max(0, before - math.max(0, after)) or 0)
		if not ok then log("damage count: %s", tostring(err)) end
		return table.unpack(r)
	end
	local baseMult = CalculateDamageMultipliers
	CalculateDamageMultipliers = function(attacker, victim, weaponData, triggerArgs, ...)
		local m = baseMult(attacker, victim, weaponData, triggerArgs, ...)
		local ok, scaled = pcall(ScaleHeroDamage, m, attacker, victim)
		return ok and scaled or m
	end
	log("wrappers on: Damage (damage count), CalculateDamageMultipliers (enemy damage +%s%% per extra player)",
		tostring(Settings.Get("enemyDamage")))
end

function Teamplay.Tick()
	local now = OnlineTimeMs()
	-- 0.6.7: the ESC menu shows "Multiplayer settings" during an online session (native PauseMenu reads this)
	local sess = Session()
	-- (0.6.9: also while hosting with nobody joined yet: the host sets the rules before the others come)
	OnlinePauseMenuEnabled = (sess and (sess:IsConnected() or sess.state == "Hosting")) and true or false
	if not state.wrapped then pcall(InstallWrappers) end
	local s = Session()
	if s and s.role == "host" and s:IsConnected() then
		local ok, err = pcall(HostDamageTick, now)
		if not ok then log("damage tick: %s", tostring(err)) end
	end
	if s and s.role == "host" then
		local okH, errH = pcall(HostHoldTick, now)
		if not okH then log("hold: %s", tostring(errH)) end
	elseif s and s.role == "guest" then
		pcall(GuestHoldTick, now)
	end
	if s and s.role == "host" and s:IsConnected() then
		local okS, errS = pcall(HostSummaryTick)
		if not okS then log("summary: %s", tostring(errS)) end
	end
	if state.summary and now > state.summary.untilMs then pcall(HideSummary) end
	local ok, err = pcall(ReviveTick, now)
	if not ok then
		log("revive tick: %s", tostring(err))
		pcall(DestroyPrompt)
	end
	Settings.Tick()
end

function Teamplay.Init(syncRoom, syncParty)
	SyncRoom, SyncParty = syncRoom, syncParty
	if SyncParty then SyncParty.Teamplay = Teamplay end
	Settings.Load()
	Online.Handlers.Settings = Settings.OnMessage
	Online.Handlers.Dmg = OnDmg
	Online.Handlers.HeroRevive = OnHeroRevive
	Online.Handlers.RunSummary = OnRunSummary
	Online.Handlers.Hold = OnHold
	-- 0.6.7: who was lost during an escape (a "back" / quit is no reason to wait)
	local previousPlayers = Online.OnPlayersChanged
	Online.OnPlayersChanged = function(session, players, added, removed, why)
		if previousPlayers then previousPlayers(session, players, added, removed, why) end
		if session.role ~= "host" then return end
		for _, id in ipairs(removed or {}) do
			if InRun() and tostring(why):find("^lost") then
				lostAt[id] = OnlineTimeMs()
				log("host: player %d lost during the escape (%s): the game will wait for it", id, tostring(why))
			end
		end
	end
	EnemyAiHooks.BossTarget = BossTarget
	-- the host's rules to the guests as soon as the run starts
	Settings.Broadcast("run start")
	Online.Ticker.Add("team", Teamplay.Tick)
	log("installed: revive (hold %s s, %s health), damage count%s, boss targets by DPS, enemy damage +%s%% per extra player",
		tostring(Settings.Get("reviveHold")), tostring(Settings.Get("reviveHealth")),
		Settings.Get("damageMeter") == 1 and " (meter on)" or " (meter off)", tostring(Settings.Get("enemyDamage")))
end

return Teamplay
