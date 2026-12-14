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

local Teamplay = {}

local REVIVE_RANGE = 200
local DPS_WINDOW_MS = 8000
local DMG_SEND_MS = 1000

local state = {
	run = nil,            -- CurrentRun the damage totals belong to (host)
	total = {},           -- [playerId] = damage this run
	recent = {},          -- { t, p, a } of the last DPS_WINDOW_MS (host)
	shown = {},           -- [playerId] = damage this run, as last known on this PC
	dmgSentAt = 0, dmgChanged = false,
	revive = nil,         -- { target, since, unit, prompt, at } while next to a downed player
	reviveCooldown = {},  -- [playerId] = time until which no new revive of it starts
	lastTick = nil,
}
Teamplay.state = state

local SyncRoom, SyncParty

local function log(fmt, ...)
	OnlineLog(string.format("[team] " .. fmt, ...))
end

local function Session() return Online.Session end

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
		state.total, state.recent = {}, {}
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
	state.recent[#state.recent + 1] = { t = OnlineTimeMs(), p = p, a = amount }
	state.dmgChanged = true
end

local function Dps(p, now)
	local sum = 0
	for _, e in ipairs(state.recent) do
		if e.p == p and now - e.t <= DPS_WINDOW_MS then sum = sum + e.a end
	end
	return sum * 1000 / DPS_WINDOW_MS
end
Teamplay.Dps = function(p) return Dps(p, OnlineTimeMs()) end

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
	-- drop old entries
	local keep = {}
	for _, e in ipairs(state.recent) do
		if now - e.t <= DPS_WINDOW_MS then keep[#keep + 1] = e end
	end
	state.recent = keep
	if state.run ~= CurrentRun then ResetIfNewRun() end
	if state.dmgChanged and now - state.dmgSentAt >= DMG_SEND_MS then
		state.dmgSentAt = now
		state.dmgChanged = false
		local t = {}
		for p, a in pairs(state.total) do t[#t + 1] = { p = p, a = math.floor(a + 0.5) } end
		Session():Send("Dmg", { t = t }, false)
		for p, a in pairs(state.total) do state.shown[p] = a end
		for p in pairs(state.shown) do
			if not state.total[p] then state.shown[p] = nil end
		end
	end
end

local function OnDmg(d, session)
	if session.role ~= "guest" or d.p ~= 1 or type(d.t) ~= "table" then return end
	local shown = {}
	for _, e in ipairs(d.t) do
		if type(e) == "table" and tonumber(e.p) and tonumber(e.a) then shown[tonumber(e.p)] = tonumber(e.a) end
	end
	state.shown = shown
end

-- Each player's share of the damage this run (0..100), nil without any damage yet.
function Teamplay.DamageShare(p)
	local sum = 0
	for _, a in pairs(state.shown) do sum = sum + a end
	if sum <= 0 then return nil end
	return math.floor((state.shown[p] or 0) * 100 / sum + 0.5)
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
			tostring(enemy.ObjectId), tostring(PlayerOfHero(best)), bestDps, DPS_WINDOW_MS / 1000)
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
	if not state.wrapped then pcall(InstallWrappers) end
	local s = Session()
	if s and s.role == "host" and s:IsConnected() then
		local ok, err = pcall(HostDamageTick, now)
		if not ok then log("damage tick: %s", tostring(err)) end
	end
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
	EnemyAiHooks.BossTarget = BossTarget
	-- the host's rules to the guests as soon as the run starts
	Settings.Broadcast("run start")
	Online.Ticker.Add("team", Teamplay.Tick)
	log("installed: revive (hold %s s, %s health), damage count%s, boss targets by DPS, enemy damage +%s%% per extra player",
		tostring(Settings.Get("reviveHold")), tostring(Settings.Get("reviveHealth")),
		Settings.Get("damageMeter") == 1 and " (meter on)" or " (meter off)", tostring(Settings.Get("enemyDamage")))
end

return Teamplay
