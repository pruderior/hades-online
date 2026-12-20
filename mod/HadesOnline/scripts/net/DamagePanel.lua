--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- 0.6.16: where each player's damage comes from. Loaded in the "Online" gamemode after Teamplay.
--
--   * The host's damage count (Teamplay.Track: its own hits and the guests' hits it applies) also files every
--     hit under its source: the attack, the special, the cast, the dash (the hero's weapon sets), or the name of
--     whatever else dealt it: a status effect's own damage (hangover, doom: triggerArgs.EffectName) or a boon's
--     own weapon (chain lightning, a blade rift, a Call, a companion: triggerArgs.SourceWeapon).
--   * "DmgSplit" (host -> guests, every 2 s while it changes): each player's sources with their damage.
--   * The backquote key (` / ~, under ESC) shows / hides a panel under the player list on the right: per player
--     its total and share, and its sources with their damage and their share of that player's damage. Any time,
--     also in the middle of a fight. The numbers are this escape's (they live in the run, as Teamplay's totals).
--   * DEV: "dmgpanel=1" in autopilot.flag / devdown.flag: the panel is on from the start (no key in a
--     background game), and what it shows goes to the log every 10 s.
--

local Online = ModRequire "Online.lua"

local DamagePanel = {}

local VK_BACKQUOTE = 0xC0
local SEND_MS = 2000
local MAX_KEYS_SENT = 16
local MAX_ROWS_PER_PLAYER = 8
local PANEL_X = 1890
local LABEL_DX = 150      -- the label ends this far left of the numbers' right edge
local LINE_H = 19
local HEAD_H = 24
local BOTTOM_Y = 1062
local COLOR_HEAD = { 255, 230, 150, 255 }
local COLOR_ROW = { 235, 235, 235, 255 }
local COLOR_HINT = { 170, 170, 170, 255 }

local state = {
	on = false,
	keyWas = false,
	shown = {},      -- [playerId] = { [key] = damage }, as last known on this PC
	changed = false, sentAt = 0,
	rows = {},       -- { label = id, num = id, lText, nText, color }
	map = nil,
	sets = nil,      -- [weapon name] = "Attack" | "Special" | "Cast" | "Dash"
	dev = false, devLogAt = 0,
}
DamagePanel.state = state

local SyncRoom, SyncParty

local function log(fmt, ...)
	OnlineLog(string.format("[dmg] " .. fmt, ...))
end

local function Session() return Online.Session end

---------------------------------------------------------------- the source of a hit (host)

local SPECIAL_EXTRA = { "ShieldThrowDash", "FistWeaponSpecialDash", "ChaosShieldThrow", "GunBombWeapon", "GunBombImmolation",
	"SpearWeaponThrowReturn", "SpearWeaponThrowInvisibleReturn", "SpearThrowImmolation", "SpearRushWeapon" }

local function Sets()
	if state.sets then return state.sets end
	local sets = {}
	local ws = type(WeaponSets) == "table" and WeaponSets or {}
	local linked = type(ws.LinkedWeaponUpgrades) == "table" and ws.LinkedWeaponUpgrades or {}
	local function Put(list, what, keep)
		for _, name in pairs(type(list) == "table" and list or {}) do
			if type(name) == "string" and not (keep and sets[name]) then sets[name] = what end
			for _, l in pairs(type(linked[name]) == "table" and linked[name] or {}) do
				if type(l) == "string" and not (keep and sets[l]) then sets[l] = what end
			end
		end
	end
	Put(ws.HeroSecondaryWeapons, "Special")
	Put(SPECIAL_EXTRA, "Special")
	Put(ws.HeroPhysicalWeapons, "Attack", true)
	Put(ws.HeroDashWeapons, "Attack", true)
	-- the rest of each weapon's own set is its attack (charged shots, spins, ...)
	for _, list in pairs(type(ws.HeroWeaponSets) == "table" and ws.HeroWeaponSets or {}) do Put(list, "Attack", true) end
	Put(ws.HeroRangedWeapons, "Cast", true)
	Put(ws.HeroRushWeapons, "Dash", true)
	state.sets = sets
	return sets
end

local function KeyOf(args)
	local eff, w = args.EffectName, args.SourceWeapon
	if type(eff) == "string" and eff ~= "" then return "E:" .. eff end
	if type(w) ~= "string" or w == "" then
		local pj = args.SourceProjectile
		if type(pj) == "string" and pj ~= "" then return Sets()[pj] or pj end
		return "?"
	end
	return Sets()[w] or w
end

local function Split()
	local st = type(CurrentRun) == "table" and rawget(CurrentRun, "HadesOnlineStats") or nil
	if type(st) ~= "table" then return nil end
	if type(st.split) ~= "table" then st.split = {} end
	return st.split
end

-- Host: one counted hit of player p (Teamplay.Track calls this with what the hit really took).
function DamagePanel.Count(p, triggerArgs, amount)
	local split = Split()
	if not split or type(triggerArgs) ~= "table" then return end
	local key = KeyOf(triggerArgs)
	local mine = split[p]
	if type(mine) ~= "table" then
		mine = {}
		split[p] = mine
	end
	if mine[key] == nil then
		state.keysSeen = (state.keysSeen or 0) + 1
		if state.keysSeen <= 60 then log("host: P%d: a new damage source: %s", p, key) end
	end
	mine[key] = (mine[key] or 0) + amount
	state.changed = true
end

local function HostTick(now)
	local split = Split()
	if not split then
		if next(state.shown) ~= nil then state.shown = {} end
		return
	end
	if state.splitRef ~= split then
		-- another run: its own numbers (also none)
		state.splitRef = split
		state.changed = true
	end
	if not state.changed or now - state.sentAt < SEND_MS then return end
	state.changed = false
	state.sentAt = now
	local t, shown = {}, {}
	for p, mine in pairs(split) do
		local keys = {}
		for k in pairs(mine) do keys[#keys + 1] = k end
		table.sort(keys, function(a, b)
			if mine[a] ~= mine[b] then return mine[a] > mine[b] end
			return a < b
		end)
		local s, mineShown, rest = {}, {}, 0
		for i, k in ipairs(keys) do
			local a = math.floor(mine[k] + 0.5)
			if i <= MAX_KEYS_SENT then
				s[#s + 1] = k
				s[#s + 1] = a
				mineShown[k] = a
			else
				rest = rest + a
			end
		end
		if rest > 0 then
			s[#s + 1] = "Other"
			s[#s + 1] = rest
			mineShown.Other = rest
		end
		t[#t + 1] = { p = p, s = s }
		shown[p] = mineShown
	end
	state.shown = shown
	local s = Session()
	if #s:RemotePlayerIds() > 0 then s:Send("DmgSplit", { t = t }, false) end
end

local function OnDmgSplit(d, session)
	if session.role ~= "guest" or d.p ~= 1 or type(d.t) ~= "table" then return end
	local shown = {}
	for _, e in ipairs(d.t) do
		if type(e) == "table" and tonumber(e.p) and type(e.s) == "table" then
			local mine = {}
			for i = 1, #e.s - 1, 2 do
				if type(e.s[i]) == "string" and tonumber(e.s[i + 1]) then mine[e.s[i]] = tonumber(e.s[i + 1]) end
			end
			shown[tonumber(e.p)] = mine
		end
	end
	state.shown = shown
end

---------------------------------------------------------------- names

local function Chinese()
	if state.zh == nil then
		local ok, lang = pcall(GetLanguage, {})
		state.zh = ok and type(lang) == "string" and lang:sub(1, 2) == "zh" or false
	end
	return state.zh
end

-- { English, Chinese }
local NAMES = {
	Attack = { "Attack", "攻击" }, Special = { "Special", "特殊攻击" }, Cast = { "Cast", "魔弹" }, Dash = { "Dash", "冲刺" },
	Call = { "Call", "神力召唤" }, Companion = { "Companion", "伙伴" }, Revenge = { "Revenge", "复仇" },
	Hangover = { "Hangover", "宿醉" }, Doom = { "Doom", "厄运" }, Rupture = { "Rupture", "撕裂" },
	Share = { "Shared damage", "伤害共享" }, Poison = { "Poison", "中毒" },
	Lightning = { "Lightning (Zeus)", "闪电（宙斯）" }, Rift = { "Blade rift (Ares)", "刃旋（阿瑞斯）" },
	Poseidon = { "Poseidon", "波塞冬" }, Athena = { "Athena", "雅典娜" }, Aphrodite = { "Aphrodite", "阿芙洛狄忒" },
	Artemis = { "Artemis", "阿尔忒弥斯" }, Dionysus = { "Dionysus", "狄俄尼索斯" }, Demeter = { "Demeter", "德墨忒尔" },
	Hermes = { "Hermes", "赫尔墨斯" }, Chaos = { "Chaos", "混沌" }, Other = { "Other", "其他" }, Unknown = { "Unknown", "未知" },
	Scenery = { "Scenery", "场景" },
	Total = { "Damage sources (` to hide)", "伤害来源（按 ` 关闭）" }, None = { "no damage yet", "还没有伤害" },
}
local EFFECTS = { DamageOverTime = "Hangover", DelayedDamage = "Doom", DamageShare = "Share", MarkRuptureTarget = "Rupture",
	StyxPoison = "Poison" }
-- the first pattern that matches a weapon's name names its group
local PATTERNS = {
	{ "Shout", "Call" }, { "Super", "Call" }, { "Surge", "Call" }, { "Surf", "Call" }, { "Wrath", "Call" },
	{ "Assist", "Companion" }, { "^Summon", "Companion" }, { "Retaliate", "Revenge" }, { "Rupture", "Rupture" },
	{ "Lightning", "Lightning" }, { "^Zeus", "Lightning" }, { "^Ares", "Rift" }, { "^Poseidon", "Poseidon" },
	{ "WaterBlast", "Poseidon" }, { "^Athena", "Athena" }, { "MagicShield", "Athena" }, { "Aphrodite", "Aphrodite" },
	{ "^Artemis", "Artemis" }, { "^Dionysus", "Dionysus" }, { "^Demeter", "Demeter" }, { "IceSpark", "Demeter" },
	{ "Chill", "Demeter" }, { "^Hermes", "Hermes" }, { "^Chaos", "Chaos" }, { "Rubble", "Scenery" }, { "Trap", "Scenery" },
	{ "Lava", "Scenery" },
}

local function Name(id)
	local n = NAMES[id]
	if not n then return id end
	return Chinese() and n[2] or n[1]
end

-- the group a source key is shown under
local function GroupOf(key)
	if NAMES[key] then return key end
	if key == "?" then return "Unknown" end
	if key:sub(1, 2) == "E:" then
		local e = key:sub(3)
		return EFFECTS[e] or e
	end
	for _, pt in ipairs(PATTERNS) do
		if key:find(pt[1]) then return pt[2] end
	end
	return key
end

local function Thousands(n)
	local s = tostring(math.floor((tonumber(n) or 0) + 0.5))
	local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
	return (out:gsub("^,", ""))
end

---------------------------------------------------------------- the panel

local function PlayerIds()
	local s = Session()
	local ids = { s.localPlayerId or 1 }
	for _, id in ipairs(s:RemotePlayerIds()) do ids[#ids + 1] = id end
	table.sort(ids)
	return ids
end

-- what the panel shows: { { head = bool, label, num } }
local function Lines(maxLines)
	local ids = PlayerIds()
	local all = 0
	local per = {}
	for _, p in ipairs(ids) do
		local groups, sum = {}, 0
		for k, a in pairs(state.shown[p] or {}) do
			local g = GroupOf(k)
			groups[g] = (groups[g] or 0) + a
			sum = sum + a
		end
		per[p] = { groups = groups, sum = sum }
		all = all + sum
	end
	-- as many sources per player as fit
	local rowsEach = MAX_ROWS_PER_PLAYER
	while rowsEach > 2 and 1 + #ids * (1 + rowsEach) > maxLines do rowsEach = rowsEach - 1 end
	local lines = { { head = true, hint = true, label = Name("Total"), num = " " } }
	for _, p in ipairs(ids) do
		local e = per[p]
		local name = Online.PlayerName and Online.PlayerName(p) or ("Player " .. p)
		lines[#lines + 1] = { head = true, label = string.format("P%d %s", p, tostring(name)),
			num = string.format("%s  %d%%", Thousands(e.sum), all > 0 and math.floor(e.sum * 100 / all + 0.5) or 0) }
		local keys = {}
		for g in pairs(e.groups) do keys[#keys + 1] = g end
		table.sort(keys, function(a, b)
			if e.groups[a] ~= e.groups[b] then return e.groups[a] > e.groups[b] end
			return a < b
		end)
		if #keys == 0 then
			lines[#lines + 1] = { label = Name("None"), num = " " }
		end
		local rest = 0
		for i, g in ipairs(keys) do
			if i < rowsEach or #keys == rowsEach then
				lines[#lines + 1] = { label = Name(g), num = string.format("%s  %d%%", Thousands(e.groups[g]),
					e.sum > 0 and math.floor(e.groups[g] * 100 / e.sum + 0.5) or 0) }
			else
				rest = rest + e.groups[g]
			end
		end
		if rest > 0 then
			lines[#lines + 1] = { label = Name("Other"), num = string.format("%s  %d%%", Thousands(rest),
				e.sum > 0 and math.floor(rest * 100 / e.sum + 0.5) or 0) }
		end
	end
	return lines
end

local function DestroyRows(why)
	if #state.rows == 0 then return end
	local ids = {}
	for _, r in ipairs(state.rows) do
		ids[#ids + 1] = r.label
		ids[#ids + 1] = r.num
	end
	state.rows = {}
	if why ~= "map" then pcall(Destroy, { Ids = ids }) end
end

local function NewRow()
	local function Box(justify)
		local id = CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_UI", X = PANEL_X, Y = 0 })
		CreateTextBox({ Id = id, Text = " ", FontSize = 15, Font = "AlegreyaSansSCBold", Color = COLOR_ROW,
			ShadowColor = { 0, 0, 0, 240 }, ShadowOffset = { 0, 1 }, ShadowBlur = 0, OutlineThickness = 2,
			OutlineColor = { 0, 0, 0, 1 }, Justification = justify })
		return id
	end
	return { label = Box("Right"), num = Box("Right") }
end

local function HudHidden()
	return type(CombatUI) == "table" and type(CombatUI.Hide) == "table" and next(CombatUI.Hide) ~= nil
end

local function UpdatePanel(now)
	local s = Session()
	local map = SyncRoom and SyncRoom.state and SyncRoom.state.map
	if map ~= state.map then
		-- the previous map's screen obstacles are gone
		state.map = map
		DestroyRows("map")
	end
	local want = state.on and s:IsConnected() and map ~= nil and CurrentRun ~= nil and CurrentRun.Hero ~= nil and not HudHidden()
	if not want then
		DestroyRows("off")
		return
	end
	local top = (SyncParty and SyncParty.PanelBottom and SyncParty.PanelBottom() or 360) + 16
	local lines = Lines(math.max(6, math.floor((BOTTOM_Y - top) / LINE_H)))
	local y = top
	for i, line in ipairs(lines) do
		local row = state.rows[i]
		if not row then
			local ok, r = pcall(NewRow)
			if not ok then
				log("panel: cannot create row %d: %s", i, tostring(r))
				return
			end
			state.rows[i], row = r, r
		end
		if line.head and i > 1 then y = y + (HEAD_H - LINE_H) end
		local color = line.hint and COLOR_HINT or (line.head and COLOR_HEAD or COLOR_ROW)
		local key = string.format("%s|%s|%d|%s", line.label, line.num, y, line.head and "h" or "r")
		if row.key ~= key then
			row.key = key
			pcall(Teleport, { Id = row.label, OffsetX = PANEL_X - (line.hint and 0 or LABEL_DX), OffsetY = y })
			pcall(Teleport, { Id = row.num, OffsetX = PANEL_X, OffsetY = y })
			pcall(ModifyTextBox, { Id = row.label, Text = line.label, Color = color, AutoSetDataProperties = false })
			pcall(ModifyTextBox, { Id = row.num, Text = line.num, Color = color, AutoSetDataProperties = false })
		end
		y = y + LINE_H
	end
	for i = #lines + 1, #state.rows do
		pcall(Destroy, { Ids = { state.rows[i].label, state.rows[i].num } })
		state.rows[i] = nil
	end
	if state.dev and now - state.devLogAt >= 10000 then
		state.devLogAt = now
		local parts = {}
		for _, line in ipairs(lines) do parts[#parts + 1] = line.label .. " " .. line.num end
		log("panel (%d rows, top %d): %s", #lines, top, table.concat(parts, " | "))
	end
end

function DamagePanel.Toggle(why)
	state.on = not state.on
	log("panel %s (%s)", state.on and "on" or "off", tostring(why))
end

function DamagePanel.Tick()
	local now = OnlineTimeMs()
	local s = Session()
	if not s then return end
	if s.role == "host" and s:IsConnected() then
		local ok, err = pcall(HostTick, now)
		if not ok then log("host tick: %s", tostring(err)) end
	end
	if type(OnlineKeyDown) == "function" then
		local down = OnlineKeyDown(VK_BACKQUOTE) and true or false
		if down and not state.keyWas and s:IsConnected() then DamagePanel.Toggle("the backquote key") end
		state.keyWas = down
	end
	local ok, err = pcall(UpdatePanel, now)
	if not ok then
		log("panel: %s", tostring(err))
		DestroyRows("error")
	end
end

function DamagePanel.Init(syncRoom, syncParty, teamplay)
	SyncRoom, SyncParty = syncRoom, syncParty
	if teamplay then teamplay.OnCount = DamagePanel.Count end
	Online.Handlers.DmgSplit = OnDmgSplit
	local flags = (OnlineFlag and (OnlineFlag("autopilot") or "") or "") .. " " .. (OnlineFlag and (OnlineFlag("devdown") or "") or "")
	if flags:find("dmgpanel=1", 1, true) then
		state.dev = true
		state.on = true
	end
	Online.Ticker.Add("dmgpanel", DamagePanel.Tick)
	log("installed: damage by source (host counts, DmgSplit every %d ms), panel on the backquote key%s%s", SEND_MS,
		type(OnlineKeyDown) == "function" and "" or " (no OnlineKeyDown in this native build: no key)",
		state.dev and " (DEV: on from the start)" or "")
end

return DamagePanel
