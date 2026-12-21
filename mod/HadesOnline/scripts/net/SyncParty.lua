--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- 0.6.0 (M3 part 1): the party. Loaded in the "Online" gamemode after SyncRoom and
-- SyncEnemy (init.lua).
--
-- Player list (every PC): at the top right of the screen one line per player of the
-- session, in player order: name and health ("(down)", "(paused)"), this PC's own
-- line marked; while the exit doors are open, each player's door vote next to it.
-- Health of the others comes from their HeroSnap (SyncHero), this PC's from its hero.
--
-- Door vote (run rooms with at least one guest): when the host's exits unlock, the
-- host sends the doors and what lies behind them ("DoorsOpen"); every PC shows them
-- unlocked with the reward preview. Using a door is a vote ("DoorVote" to the host;
-- the host's own use counts the same), a player may change it until the end. When
-- every player of the session has voted, the host draws one vote at random (so a
-- door two players chose is twice as likely), sends "DoorChosen" and goes through
-- that door; the others follow its map as before. Nobody can use a door before their
-- own room reward is taken (the game's own CheckRoomExitsReady).
--
-- Room rewards per player: when the host's room reward appears ("RoomReward": the
-- reward type and the god), every guest gets its own copy of a personal reward (boon,
-- Pom, Daedalus hammer, Hermes, Chaos, Centaur heart) next to its hero, spawned by the
-- game's own SpawnRoomReward on that PC: the choices are rolled there from that
-- player's own boons. Run-wide and save rewards (obols, Darkness, gems, keys, nectar,
-- the shop) stay the host's.
--

local Online = ModRequire "Online.lua"

local SyncParty = {}
local SyncRoom, SyncHero -- set in Init
local CoopPlayers = ModRequire "../coop/CoopPlayers.lua"
local Settings = ModRequire "Settings.lua" -- 0.6.6: damage meter on/off

local PER_PLAYER = {
	Boon = true, StackUpgrade = true, WeaponUpgrade = true, HermesUpgrade = true, TrialUpgrade = true,
	RoomRewardMaxHealthDrop = true,
	-- 0.6.18: the onion of a failed Erebus encounter (the party failed it together: every player gets one)
	RoomRewardConsolationPrize = true,
	-- 0.6.0: obols and Charon's shop too: each player buys from their own shop with their own obols
	RoomRewardMoneyDrop = true, Shop = true,
}

local state = {
	-- door vote (both roles)
	doors = nil,        -- [doorId] = { id, room, rt, loot, store } of the current room (host: sent; guest: received)
	doorsMap = nil,     -- map the doors belong to
	votes = {},         -- [playerId] = doorId
	chosen = nil,       -- doorId drawn (host) / announced (guest)
	leaving = false,    -- host: going through the drawn door
	applied = false,    -- guest: the host's doors are set up on this PC
	myVote = nil,
	-- player list
	panel = nil,        -- { rows = { { name = id, vote = id } }, lastText = {} }
	panelAt = 0,
	map = nil,
	installed = false,
}
SyncParty.state = state

local function log(fmt, ...)
	OnlineLog("[party] " .. string.format(fmt, ...))
end

local function Session() return Online.Session end

local function IsHost()
	local s = Session()
	return s.role == "host" and not s.offlineTest and (s.state == "Connected" or s.state == "Hosting" or s.state == "Handshake")
end

local function Following() return SyncRoom and SyncRoom.Following() end

local function InRunRoom(map)
	map = map or state.map
	if type(map) ~= "string" then return false end
	return not (map == "DeathArea" or map == "DeathAreaBedroom" or map == "DeathAreaOffice" or map == "RoomPreRun"
		or map:find("^DeathArea") or map:find("^E_Story") or map == "MainMenu")
end

local function PlayerIds()
	local ids = {}
	for id in pairs(Session().players or {}) do ids[#ids + 1] = id end
	table.sort(ids)
	return ids
end

local function GuestCount()
	local n = 0
	for id in pairs(Session().players or {}) do
		if id ~= 1 then n = n + 1 end
	end
	return n
end

local function Send(msgType, d, reliable, peer)
	local s = Session()
	if not s:IsConnected() then return false end
	return s:Send(msgType, d, reliable, peer)
end

-- What a door leads to, as a text key the game can show (localised where the key exists).
local REWARD_TEXT = {
	StackUpgrade = "Pom", WeaponUpgrade = "Hammer", HermesUpgrade = "Hermes", TrialUpgrade = "Chaos",
	RoomRewardMoneyDrop = "Obols", RoomRewardMaxHealthDrop = "Heart", RoomRewardMetaPointDrop = "Darkness",
	GemDrop = "Gems", LockKeyDrop = "Key", RoomRewardConsolationPrize = "Consolation", Shop = "Shop",
	Story = "Story", SuperGemDrop = "Diamond", SuperLockKeyDrop = "Titan Blood", GiftDrop = "Nectar",
	SuperGiftDrop = "Ambrosia", Boss = "Boss",
}
local function DoorText(info)
	if not info then return "?" end
	if info.rt == "Boon" and info.loot then return (info.loot:gsub("Upgrade$", "")) end
	if info.room and info.room:find("^%a_Boss") then return "Boss" end
	local rt = tostring(info.rt or ""):gsub("RunProgress$", "")
	return REWARD_TEXT[rt] or (rt ~= "" and rt ~= "nil" and rt) or "Onward"
end
SyncParty.DoorText = DoorText

---------------------------------------------------------------- player list

local PANEL_X = 1890
local PANEL_Y = 62
local ROW_H = 58         -- 0.6.6: name line + health bar per player
local ROW_H_STATS = 96   -- 0.6.7: + damage bar (total, share) + this room's damage and DPS
local DMG_DY = 54        -- the damage bar under the health bar
local STATS_DY = 76      -- the room / DPS line under it
local COLOR_DMG = { 240, 150, 40, 255 }
local function MeterOn() return Settings.Get("damageMeter") == 1 end
local function RowHeight() return MeterOn() and ROW_H_STATS or ROW_H end
local BAR_W = 236        -- the bar's width on screen (EnemyHealthBar art scaled)
local BAR_SCALE = 2.0
local BAR_DY = 27        -- the bar under the name line
-- 0.6.10: the health bar is the game's own player bar (the HUD's "HealthBar" frame with the black
-- "HealthBarFill" over the lost part, as ShowHealthUI does), scaled down to the old bar's size
local HP_SCALE = 0.724   -- the HUD bar (its frame about 326 px wide) at the old bar's 236 px
local HP_DX = -261       -- its anchor: the frame starts about 25 px right of it (at this scale)
local HP_DY = 6
local HP_TEXT_DX = 143   -- the numbers in the middle of the frame
local HP_TEXT_DY = -8    -- the art sits above its anchor
local COLOR_LOST = { 0, 0, 0, 255 } -- Color.Black: the HUD's lost health
local COLOR_ME = { 255, 230, 150, 255 }
local COLOR_OK = { 255, 255, 255, 255 }
local COLOR_LOW = { 240, 170, 60, 255 }
local COLOR_DOWN = { 150, 150, 150, 255 }
local COLOR_VOTE = { 140, 210, 255, 255 }

-- DEV: panelpreview.flag (e.g. "scale=0.724 dx=-261 dy=6 tx=143 ty=-8"): the list with made-up players on a game
-- without a session (one game to look at it); the numbers override the bar's layout, read again every second
local preview = { at = -1e9, flag = nil }
local function Preview()
	local now = OnlineTimeMs()
	if now - preview.at >= 1000 then
		preview.at = now
		local f = OnlineFlag and OnlineFlag("panelpreview") or nil
		if f ~= preview.flag then
			preview.flag = f
			local function n(k, d) return tonumber(f and f:match(k .. "=(%-?[%d%.]+)")) or d end
			HP_SCALE, HP_DX, HP_DY = n("scale", 0.724), n("dx", -261), n("dy", 6)
			HP_TEXT_DX, HP_TEXT_DY = n("tx", 143), n("ty", -8)
			preview.changed = true
			if f then log("panel preview: %s", f) end
		end
	end
	return preview.flag ~= nil
end
local PREVIEW_PLAYERS = {
	[2] = { name = "Megaera", hp = 24, mhp = 80 }, [3] = { name = "Thanatos", hp = 0, mhp = 120, down = true },
	[4] = { name = "Dusa", hp = 95, mhp = 100, paused = true },
}

local function PlayerLine(id)
	local s = Session()
	local p = s.players[id]
	local me = id == (s.localPlayerId or (preview.flag and 1))
	local fake = preview.flag and not me and PREVIEW_PLAYERS[id] or nil
	local name = fake and fake.name or (p and p.name) or ("Player " .. tostring(id))
	local hp, mhp, down, paused, lives
	if fake then
		hp, mhp, down, paused, lives = fake.hp, fake.mhp, fake.down or false, fake.paused, 1
	elseif me then
		local hero = CurrentRun and CurrentRun.Hero
		hp, mhp = hero and hero.Health, hero and hero.MaxHealth
		lives = hero and TableLength and TableLength(hero.LastStands or {}) or nil
		-- the hero table says IsDead in the House (the shipped death flow); "down" only means something in a run
		down = InRunRoom() and ((hero and hero.IsDead) or (SyncRoom and SyncRoom.state and SyncRoom.state.downed)) or false
	else
		local ps = SyncHero and SyncHero.state and SyncHero.state.players and SyncHero.state.players[id]
		local snap = ps and ps.remoteSnap
		if snap then hp, mhp, down, paused, lives = snap.hp, snap.mhp, InRunRoom() and snap.dead or false, snap.pz, snap.ls end
	end
	-- 0.6.6: name, lives (Death Defiance) and damage share on the line; health as a bar with numbers under it
	local text = string.format("P%d %s%s", id, name, me and " *" or "")
	if down then text = text .. " (down)" elseif paused then text = text .. " (paused)" end
	if tonumber(lives) then text = text .. string.format("   {!Icons.ExtraChance}%d", tonumber(lives)) end
	local color = me and COLOR_ME or COLOR_OK
	if down then color = COLOR_DOWN
	elseif hp and mhp and mhp > 0 and hp / mhp <= 0.3 then color = COLOR_LOW end
	local hpText = (hp and mhp) and string.format("%d/%d", math.floor(hp + 0.5), math.floor(mhp + 0.5)) or "-"
	local fraction = (hp and mhp and mhp > 0) and math.max(0, math.min(1, hp / mhp)) or 0
	return text, color, hpText, fraction, down
end

-- 0.6.16: where the player list ends on screen (the damage panel goes under it)
function SyncParty.PanelBottom()
	local n = state.panel and #state.panel.rows or 0
	return PANEL_Y + n * RowHeight()
end

local function DestroyPanel()
	local panel = state.panel
	state.panel = nil
	if not panel then return end
	for _, r in ipairs(panel.rows) do
		pcall(Destroy, { Ids = { r.name, r.vote, r.back, r.fill, r.hp, r.dBack, r.dFill, r.dText, r.stats } })
	end
end

-- 0.6.7: numbers with thousands separators
local function Thousands(n)
	local s = tostring(math.floor((tonumber(n) or 0) + 0.5))
	local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
	return (out:gsub("^,", ""))
end

local function NewRow(i)
	local y = PANEL_Y + (i - 1) * RowHeight()
	local row = {}
	row.name = CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_UI", X = PANEL_X, Y = y })
	CreateTextBox({ Id = row.name, Text = " ", FontSize = 20, Font = "AlegreyaSansSCBold", Color = COLOR_OK,
		ShadowColor = { 0, 0, 0, 240 }, ShadowOffset = { 0, 2 }, ShadowBlur = 0, OutlineThickness = 2,
		OutlineColor = { 0, 0, 0, 1 }, Justification = "Right" })
	row.vote = CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_UI", X = PANEL_X - 560, Y = y })
	CreateTextBox({ Id = row.vote, Text = " ", FontSize = 18, Font = "AlegreyaSansSCBold", Color = COLOR_VOTE,
		ShadowColor = { 0, 0, 0, 240 }, ShadowOffset = { 0, 2 }, ShadowBlur = 0, OutlineThickness = 2,
		OutlineColor = { 0, 0, 0, 1 }, Justification = "Right" })
	-- 0.6.6: the health bar and the numbers on it; 0.6.10: the game's own player bar (ShowHealthUI's art)
	local barX = PANEL_X - BAR_W / 2
	local hpX, hpY = PANEL_X + HP_DX, y + BAR_DY + HP_DY
	row.back = CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_UI", X = hpX, Y = hpY })
	row.fill = CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_UI", X = hpX, Y = hpY })
	SetAnimation({ Name = "HealthBar", DestinationId = row.back })
	SetAnimation({ Name = "HealthBarFill", DestinationId = row.fill, FrameTarget = 0, Instant = true, Color = COLOR_LOST })
	SetScale({ Ids = { row.back, row.fill }, Fraction = HP_SCALE })
	row.hp = CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_UI", X = hpX + HP_TEXT_DX, Y = hpY + HP_TEXT_DY })
	CreateTextBox({ Id = row.hp, Text = " ", FontSize = 15, Font = "AlegreyaSansSCBold", Color = COLOR_OK,
		ShadowColor = { 0, 0, 0, 240 }, ShadowOffset = { 0, 1 }, ShadowBlur = 0, OutlineThickness = 2,
		OutlineColor = { 0, 0, 0, 1 }, Justification = "Center", OffsetY = 0 })
	-- 0.6.7: damage: a bar (share of this escape's damage) with total and share on it, room damage and DPS
	if MeterOn() then
		row.dBack = CreateScreenObstacle({ Name = "EnemyHealthBar", Group = "Combat_UI", X = barX, Y = y + DMG_DY })
		row.dX, row.dY = barX, y + DMG_DY
		row.dFill = CreateScreenObstacle({ Name = "EnemyHealthBarFill", Group = "Combat_UI", X = barX, Y = y + DMG_DY })
		SetScaleX({ Ids = { row.dBack, row.dFill }, Fraction = BAR_SCALE })
		SetScaleY({ Ids = { row.dBack, row.dFill }, Fraction = 1.2 })
		pcall(SetColor, { Id = row.dFill, Color = COLOR_DMG })
		row.dText = CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_UI", X = barX, Y = y + DMG_DY })
		CreateTextBox({ Id = row.dText, Text = " ", FontSize = 14, Font = "AlegreyaSansSCBold", Color = COLOR_OK,
			ShadowColor = { 0, 0, 0, 240 }, ShadowOffset = { 0, 1 }, ShadowBlur = 0, OutlineThickness = 2,
			OutlineColor = { 0, 0, 0, 1 }, Justification = "Center", OffsetY = 0 })
		row.stats = CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_UI", X = PANEL_X, Y = y + STATS_DY })
		CreateTextBox({ Id = row.stats, Text = " ", FontSize = 15, Font = "AlegreyaSansSCBold", Color = { 230, 230, 230, 255 },
			ShadowColor = { 0, 0, 0, 240 }, ShadowOffset = { 0, 1 }, ShadowBlur = 0, OutlineThickness = 2,
			OutlineColor = { 0, 0, 0, 1 }, Justification = "Right", OffsetY = 0 })
	end
	row.text, row.voteText = nil, nil
	return row
end

local function UpdatePanel()
	local s = Session()
	local ids = PlayerIds()
	if Preview() and not s:IsConnected() then
		ids = { 1, 2, 3, 4 }
		if preview.changed then
			preview.changed = false
			DestroyPanel()
		end
	end
	if (not s:IsConnected() and not preview.flag) or #ids < 2 or not CurrentRun or not CurrentRun.Hero or not state.map then
		DestroyPanel()
		return
	end
	-- the damage meter switched on/off: the rows are built anew (other height)
	if state.panel and state.panel.meter ~= MeterOn() then DestroyPanel() end
	if not state.panel then
		state.panel = { rows = {}, meter = MeterOn() }
		log("player list on (%d players, map %s)", #ids, tostring(state.map))
	end
	local rows = state.panel.rows
	local allDown = InRunRoom() and not preview.flag -- 0.6.10: every player down: the death presentation plays
	for i, id in ipairs(ids) do
		local row = rows[i]
		if not row then
			local ok, r = pcall(NewRow, i)
			if not ok then
				log("player list: cannot create row %d: %s", i, tostring(r))
				return
			end
			rows[i], row = r, r
			state.panel.hidden = nil -- (a row made while the list is hidden is hidden below too)
		end
		local text, color, hpText, fraction, down = PlayerLine(id)
		if not down then allDown = false end
		if row.text ~= text or row.color ~= color then
			row.text, row.color = text, color
			pcall(ModifyTextBox, { Id = row.name, Text = text, Color = color, AutoSetDataProperties = false })
		end
		local barKey = string.format("%s|%.3f|%s", hpText, fraction, tostring(down))
		if row.barKey ~= barKey then
			row.barKey = barKey
			-- as the HUD: frame target = the lost part (down: all of it)
			pcall(SetAnimationFrameTarget, { Name = "HealthBarFill", Fraction = down and 1 or (1 - fraction),
				DestinationId = row.fill, Instant = true })
			pcall(ModifyTextBox, { Id = row.hp, Text = down and "down" or hpText, AutoSetDataProperties = false })
		end
		if row.dFill then
			local tp = SyncParty.Teamplay
			local st = tp and tp.DamageStats and tp.DamageStats(id) or nil
			local dKey = st and string.format("%d|%d|%d|%d", st.total, st.share, st.room, st.dps) or "-"
			if row.dKey ~= dKey then
				row.dKey = dKey
				pcall(SetAnimationFrameTarget, { Name = "EnemyHealthBarFill", Fraction = 1 - (st and st.share / 100 or 0),
					DestinationId = row.dFill, Instant = true })
				pcall(ModifyTextBox, { Id = row.dText, Text = st and string.format("%s  %d%%", Thousands(st.total), st.share) or "0",
					AutoSetDataProperties = false })
				pcall(ModifyTextBox, { Id = row.stats, Text = st and string.format("Room %s   DPS %s", Thousands(st.room), Thousands(st.dps))
					or " ", AutoSetDataProperties = false })
			end
		end
		local voteText = " "
		if state.doors and not state.chosen then
			local v = state.votes[id]
			voteText = v and ("> " .. DoorText(state.doors[v])) or "..."
		elseif state.chosen and state.doors then
			voteText = state.votes[id] == state.chosen and ("> " .. DoorText(state.doors[state.chosen])) or " "
		end
		if row.voteText ~= voteText then
			row.voteText = voteText
			pcall(ModifyTextBox, { Id = row.vote, Text = voteText, AutoSetDataProperties = false })
		end
	end
	for i = #ids + 1, #rows do
		pcall(Destroy, { Ids = { rows[i].name, rows[i].vote, rows[i].back, rows[i].fill, rows[i].hp, rows[i].dBack, rows[i].dFill,
			rows[i].dText, rows[i].stats } })
		rows[i] = nil
	end
	-- hidden while the game hides its own combat HUD (a boss's defeat, a full-screen moment)
	local hide = (type(CombatUI) == "table" and type(CombatUI.Hide) == "table" and next(CombatUI.Hide) ~= nil) or allDown
	if hide ~= state.panel.hidden then
		state.panel.hidden = hide
		local all = {}
		for _, r in ipairs(rows) do
			for _, k in ipairs({ "name", "vote", "back", "fill", "hp", "dBack", "dFill", "dText", "stats" }) do
				if r[k] then all[#all + 1] = r[k] end
			end
		end
		pcall(SetAlpha, { Ids = all, Fraction = hide and 0 or 1, Duration = 0.2 })
		-- 0.6.21: the damage bar's frame (the game's "EnemyHealthBar" art, black inside) ignores its owner's colour
		-- and alpha (ColorFromOwner = "Ignore"): SetAlpha left it on the screen, alone, in every fade and at every
		-- map load. It is moved off the screen instead.
		for _, r in ipairs(rows) do
			if r.dBack and r.dX then
				pcall(Teleport, { Id = r.dBack, OffsetX = r.dX, OffsetY = hide and -2000 or r.dY })
			end
		end
		-- 0.6.10: SetAlpha leaves the text boxes on the obstacles: they fade on their own
		for _, r in ipairs(rows) do
			for _, k in ipairs({ "name", "vote", "hp", "dText", "stats" }) do
				if r[k] then
					pcall(ModifyTextBox, { Id = r[k], FadeTarget = hide and 0 or 1, FadeDuration = 0.2, AutoSetDataProperties = false })
				end
			end
		end
		log("player list %s%s", hide and "hidden" or "shown again", allDown and " (every player is down)" or "")
	end
end

---------------------------------------------------------------- door vote: host

local baseAttemptUseDoor -- the game's AttemptUseDoor under our wrapper

local function DoorInfo(door)
	local r = door.Room
	local okL, l = pcall(GetLocation, { Id = door.ObjectId })
	return { id = door.ObjectId, room = r and r.Name, rt = r and r.ChosenRewardType, loot = r and r.ForceLootName,
		store = r and r.RewardStoreName, cost = door.Cost, hcost = door.HealthCost, spr = door.ShrinePointReq,
		nm = door.Name, x = okL and l and l.X or nil, y = okL and l and l.Y or nil }
end

local function BroadcastVotes()
	local list = {}
	for pid, doorId in pairs(state.votes) do list[#list + 1] = { p = pid, d = doorId } end
	Send("DoorVotes", { v = list, map = state.doorsMap }, true)
end

local function SendDoors(why, peer)
	if not state.doors then return end
	local list = {}
	for _, info in pairs(state.doors) do list[#list + 1] = info end
	table.sort(list, function(a, b) return a.id < b.id end)
	Send("DoorsOpen", { doors = list, map = state.doorsMap }, true, peer)
	local names = {}
	for _, info in ipairs(list) do names[#names + 1] = tostring(info.id) .. "=" .. DoorText(info) end
	log("host: DoorsOpen sent (%s): %d door(s) %s", why, #list, table.concat(names, " "))
end

-- Host: the exits of the current room are open.
local function HostDoorsOpen()
	state.doors, state.votes, state.chosen, state.leaving = {}, {}, nil, false
	-- who votes: the players in the session now (one who joins later sits this vote out)
	state.voters = {}
	for _, id in ipairs(PlayerIds()) do state.voters[id] = true end
	-- 0.6.5: the guests that have set the doors up (DoorsApplied); the vote deadline
	state.acked, state.voteAt, state.firstVoteAt, state.warned, state.blockedSaid = {}, OnlineTimeMs(), nil, false, nil
	state.doorsMap = state.map
	for id, door in pairs(OfferedExitDoors or {}) do
		if door.Room and door.ReadyToUse ~= false then state.doors[id] = DoorInfo(door) end
	end
	Online.DoorVoteActive = GuestCount() > 0
	SendDoors("exits unlocked")
end

local VOTE_ACK_MS = 15000      -- a guest that has not set the doors up by then does not vote
local VOTE_WARN_MS = 90000     -- after the first vote: "the vote closes in 30 s"
local VOTE_DEADLINE_MS = 120000 -- after the first vote: drawn from the votes there are (a shop takes time)

local function PartyText(text)
	Send("PartyText", { text = text, map = state.map }, true)
	if SyncRoom and SyncRoom.ShowText then SyncRoom.ShowText(text, 3000) end
end

-- A player who is down (or whose hero is dead) does not vote: the others go on without them.
local function IsDown(id)
	local s = Session()
	if id == s.localPlayerId then
		local hero = CurrentRun and CurrentRun.Hero
		return (hero and hero.IsDead) or (SyncRoom and SyncRoom.state and SyncRoom.state.downed) and true or false
	end
	local ps = SyncHero and SyncHero.state and SyncHero.state.players and SyncHero.state.players[id]
	return ps and ps.remoteSnap and ps.remoteSnap.dead and true or false
end

-- The game's "sell a boon at the well first" block (AttemptUseDoor; the Heat condition)
local function SellWellBlocks()
	local room = CurrentRun and CurrentRun.CurrentRoom
	return room and room.SellTraitShrineUpgrade and room.SellTraitShop ~= nil
		and GetNumMetaUpgrades("ForceSellShrineUpgrade") > 0 and not room.SoldTrait and not IsEmpty(room.SellOptions or {})
		or false
end

-- a door the host's hero can go through now (the game's own checks in AttemptUseDoor)
local function HostCanUse(door)
	return door and door.ReadyToUse ~= false and CheckSpecialDoorRequirement(door) == nil
end

local function Decide()
	local s = Session()
	local now = OnlineTimeMs()
	local need = {}
	for _, id in ipairs(PlayerIds()) do
		local voter = not state.voters or state.voters[id]
		-- a guest that never set the doors up (still loading, joined just now) cannot vote
		local reached = id == s.localPlayerId or (state.acked and state.acked[id])
			or now - (state.voteAt or now) < VOTE_ACK_MS
		if voter and reached and not IsDown(id) then need[#need + 1] = id end
	end
	local missing = 0
	for _, id in ipairs(need) do
		if not state.votes[id] then missing = missing + 1 end
	end
	local late = state.firstVoteAt and now - state.firstVoteAt
	if missing > 0 then
		if not late then return false end
		if late >= VOTE_WARN_MS and not state.warned then
			state.warned = true
			PartyText("Choose a door: the vote closes in 30 s")
		end
		if late < VOTE_DEADLINE_MS then return false end
	end
	if SellWellBlocks() then
		if not state.blockedSaid then
			state.blockedSaid = true
			log("host: the vote is complete but the host must sell a boon at the well first")
			if SyncRoom and SyncRoom.ShowText then SyncRoom.ShowText("Sell a boon at the well first", 3000) end
		end
		return false
	end
	-- the votes of the players here, for a door the host's hero can go through
	local pool, dropped = {}, {}
	for _, id in ipairs(PlayerIds()) do
		local v = state.votes[id]
		if v then
			local door = OfferedExitDoors and OfferedExitDoors[v]
			if HostCanUse(door) then pool[#pool + 1] = { p = id, d = v }
			else dropped[#dropped + 1] = id end
		end
	end
	if #dropped > 0 then
		for _, id in ipairs(dropped) do
			log("host: player %d's vote for door %s: that door cannot be used now (gone, or its cost): dropped", id,
				tostring(state.votes[id]))
			state.votes[id] = nil
		end
		BroadcastVotes()
		PartyText("A chosen door cannot be used (its cost): choose again")
		return false
	end
	if #pool == 0 then return false end
	local pick = pool[math.random(#pool)]
	local door = OfferedExitDoors[pick.d]
	state.chosen, state.leaving = pick.d, true
	local summary = {}
	for _, v in ipairs(pool) do summary[#summary + 1] = string.format("%d:%s", v.p, DoorText(state.doors[v.d])) end
	log("host: %s (%s): drew player %d's vote, door %s (%s)", missing > 0 and
		string.format("vote closed after %d s, %d player(s) without a vote", math.floor(late / 1000), missing)
		or "every player voted", table.concat(summary, " "), pick.p, tostring(pick.d), DoorText(state.doors[pick.d]))
	-- 0.6.5: the drawn player is "who": "p" is the sender (Session:Send keeps a given p, and the
	-- guests drop a message whose p is not the host's)
	Send("DoorChosen", { d = pick.d, who = pick.p, map = state.doorsMap }, true)
	if SyncRoom and SyncRoom.ShowText then
		SyncRoom.ShowText(string.format("Next: %s (drawn from %d votes)", DoorText(state.doors[pick.d]), #pool), 2500)
	end
	local map = state.map
	local room = CurrentRun and CurrentRun.CurrentRoom
	thread(function()
		wait(1.2)
		if state.map ~= map then return end
		Online.DoorVoteActive = false
		local ok, err = pcall(baseAttemptUseDoor, door)
		if not ok then log("host: AttemptUseDoor on the drawn door failed: %s", tostring(err)) end
		wait(6)
		-- LeaveRoom replaces CurrentRoom: the flag is on the room this vote was in
		if state.map == map and not (room and room.HadesOnlineLeft) then
			if door.Cost or door.HealthCost or door.ShrinePointReq then
				log("host: still here 6 s after AttemptUseDoor on a door with a cost: not forced")
				state.chosen, state.leaving = nil, false
				state.votes, state.firstVoteAt, state.warned = {}, nil, false
				Online.DoorVoteActive = true
				BroadcastVotes() -- the guests' vote opens again with it (OnDoorVotes)
				PartyText("The drawn door refused the host: choose again")
				return
			end
			log("host: still here 6 s after AttemptUseDoor (the door refused this hero?): LeaveRoom")
			pcall(LeaveRoom, CurrentRun, door)
		end
	end)
	return true
end

local function HostVote(pid, doorId, why)
	if not state.doors or state.leaving then return end
	if not state.doors[doorId] then
		log("host: vote of player %d for door %s: not a door of this room", pid, tostring(doorId))
		return
	end
	local before = state.votes[pid]
	state.votes[pid] = doorId
	state.firstVoteAt = state.firstVoteAt or OnlineTimeMs()
	log("host: player %d votes door %s (%s)%s (%s)", pid, tostring(doorId), DoorText(state.doors[doorId]),
		before and before ~= doorId and (" instead of " .. tostring(before)) or "", why)
	BroadcastVotes()
	Decide()
end

---------------------------------------------------------------- door vote: guest

-- A door the host's game spawned at run time (the Chaos gate "SecretDoor", the Erebus gate
-- "ShrinePointDoor": HandleSecretSpawns, which does not run on a guest) has an ObjectId of
-- its own on each PC: the guest spawns the same door on the secret point nearest to the
-- host's, as the game does, and maps its id to the host's.
local RUNTIME_DOORS = { SecretDoor = "SecretDoorUsedPresentation", ShrinePointDoor = "ShrinePointDoorUsedPresentation" }

local function SpawnRuntimeDoor(info)
	if not (info.nm and RUNTIME_DOORS[info.nm] and ObstacleData and ObstacleData[info.nm] and info.x) then return nil end
	-- (0.6.20: the closed gate that came with "DoorsEarly" is this door)
	local old = state.runtimeDoors and state.runtimeDoors[info.id]
	if type(old) == "table" and old.ObjectId and state.hostToLocal and state.hostToLocal[info.id] == old.ObjectId then
		old.HealthCost, old.ShrinePointReq = info.hcost, info.spr
		return old
	end
	local best, bestD
	for _, id in pairs(GetIdsByType({ Name = "SecretPoint" }) or {}) do
		local okL, l = pcall(GetLocation, { Id = id })
		if okL and l and l.X then
			local dd = (l.X - info.x) ^ 2 + (l.Y - info.y) ^ 2
			if not bestD or dd < bestD then best, bestD = id, dd end
		end
	end
	if not best then return nil end
	local door = DeepCopyTable(ObstacleData[info.nm])
	door.ObjectId = SpawnObstacle({ Name = info.nm, Group = "FX_Terrain", DestinationId = best, AttachedTable = door })
	SetupObstacle(door)
	door.HealthCost = info.hcost
	door.ShrinePointReq = info.spr
	door.OnUsedPresentationFunctionName = RUNTIME_DOORS[info.nm]
	state.localToHost[door.ObjectId] = info.id
	state.hostToLocal[info.id] = door.ObjectId
	state.runtimeDoors = state.runtimeDoors or {}
	state.runtimeDoors[info.id] = door
	log("guest: %s of the host (%s) spawned here as %s on secret point %s (%.0f units from the host's)", info.nm,
		tostring(info.id), tostring(door.ObjectId), tostring(best), math.sqrt(bestD))
	return door
end

-- 0.6.20: the Chaos gate and the Erebus gate stand in the host's room from its start (closed, until the exits
-- unlock). A guest got them only with "DoorsOpen": through the fight it saw an empty spot. The host sends them when
-- its game has spawned them ("DoorsEarly"); the guest spawns the same closed gate, which DoorsOpen later opens.
local function HostDoorsEarly()
	local list = {}
	for _, door in pairs(OfferedExitDoors or {}) do
		if type(door) == "table" and door.ObjectId and RUNTIME_DOORS[door.Name or ""] then list[#list + 1] = DoorInfo(door) end
	end
	if #list == 0 then return end
	table.sort(list, function(a, b) return a.id < b.id end)
	Send("DoorsEarly", { doors = list, map = state.map }, true)
	local names = {}
	for _, info in ipairs(list) do names[#names + 1] = tostring(info.nm) .. " " .. tostring(info.id) end
	log("host: %s: closed gate(s) of this room sent to the guests at its start: %s", tostring(state.map), table.concat(names, ", "))
end

local function OnDoorsEarly(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not Following() or type(d.doors) ~= "table" then return end
	thread(function()
		local waited = 0
		while (state.map ~= d.map or not (CurrentRun and CurrentRun.CurrentRoom)) and waited < 60 do
			wait(0.25)
			waited = waited + 0.25
		end
		if state.map ~= d.map then return end
		wait(0.5) -- (this PC's own room start first)
		if state.map ~= d.map or state.applied then return end
		state.localToHost, state.hostToLocal = state.localToHost or {}, state.hostToLocal or {}
		for _, info in ipairs(d.doors) do
			if type(info) == "table" and info.id and not state.hostToLocal[info.id] then
				local ok, r = pcall(SpawnRuntimeDoor, info)
				if ok and r then
					r.ReadyToUse = false
					log("guest: the host's %s stands here closed from the room's start (opens with the exits)", tostring(info.nm))
				elseif not ok then
					log("guest: cannot spawn the host's closed %s: %s", tostring(info.nm), tostring(r))
				end
			end
		end
	end)
end

function SyncParty.LocalDoor(hostId)
	local id = state.hostToLocal[hostId] or hostId
	return OfferedExitDoors and OfferedExitDoors[id]
end

-- the room behind one door, as the host's (also after the host rerolled that door)
local function SetupDoorRoom(door, info)
	local room = CreateRoom(RoomData[info.room], { SkipChooseReward = true, SkipChooseEncounter = true })
	room.ChosenRewardType = info.rt
	room.ForceLootName = info.loot
	room.RewardStoreName = info.store
	room.NeedsReward = false
	AssignRoomToExitDoor(door, room)
	-- the host rerolls doors (Fated Persuasion); a guest's own reroll would change only its own preview
	door.CanBeRerolled = false
	CreateDoorRewardPreview(door)
	RefreshUseButton(door.ObjectId, door)
end

-- Guest: the host rerolled a door: its new room and reward preview here too.
local function OnDoorReroll(d, session)
	if session.role ~= "guest" or d.p ~= 1 or d.map ~= state.doorsMap or not state.doors then return end
	local info = d.door
	if type(info) ~= "table" or not info.id then return end
	state.doors[info.id] = info
	for pid, v in pairs(state.votes) do
		if v == info.id then state.votes[pid] = nil end
	end
	local mine = state.myVote == info.id
	if mine then state.myVote = nil end
	local door = SyncParty.LocalDoor(info.id)
	if not (state.applied and door and info.room and RoomData and RoomData[info.room]) then return end
	local ok, err = pcall(function()
		-- the old preview goes (the game's PreRerollPresentation, without the host's screen effects)
		if door.AdditionalIcons then Destroy({ Ids = door.AdditionalIcons }) end
		door.AdditionalIcons = nil
		if door.DoorIconId then
			Destroy({ Id = door.DoorIconId })
			if door.DoorIconFront then
				RemoveFromGroup({ Name = "Standing", Id = door.DoorIconFront })
				AddToGroup({ Name = "FX_Standing", Id = door.DoorIconFront, DrawGroup = true })
				SetAnimation({ Name = "RoomRewardShatterReRoll", DestinationId = door.DoorIconFront, Scale = 1 })
				StopAnimation({ Names = { "RoomRewardAvailableRareSparkles", "RoomRewardAvailableGlow", "RoomRewardStreaks" },
					DestinationId = door.DoorIconFront })
			end
		end
		SetupDoorRoom(door, info)
	end)
	log("guest: the host rerolled door %s: now %s: %s", tostring(info.id), DoorText(info), ok and "ok" or tostring(err))
	if SyncRoom and SyncRoom.ShowText then
		SyncRoom.ShowText("The host rerolled a door: " .. DoorText(info) .. (mine and " - your vote was for it: choose again" or ""), 3500)
	end
end

local function ApplyDoors(d)
	-- the doors of this map on this PC, set up like the host's: same room behind each, same reward preview
	local n, missing = 0, {}
	-- 0.6.5: the map load may have come after DoorsOpen (OnAnyLoad clears the doors): set again
	state.doorsMap = d.map
	state.doors = {}
	for _, info in ipairs(d.doors or {}) do state.doors[info.id] = info end
	state.localToHost, state.hostToLocal = state.localToHost or {}, state.hostToLocal or {}
	for _, info in ipairs(d.doors or {}) do
		local door = SyncParty.LocalDoor(info.id)
		if not door and MapState and MapState.ActiveObstacles and info.id < 1000000 then
			door = MapState.ActiveObstacles[info.id]
			if door then pcall(Activate, { Id = info.id }) end
		end
		if not door then
			local ok, r = pcall(SpawnRuntimeDoor, info)
			if ok then door = r else log("guest: cannot spawn the host's %s: %s", tostring(info.nm), tostring(r)) end
		end
		if door and info.room and RoomData and RoomData[info.room] then
			local ok, err = pcall(function()
				SetupDoorRoom(door, info)
				thread(ExitDoorUnlockedPresentation, door)
				door.ReadyToUse = true
			end)
			if ok then n = n + 1 else missing[#missing + 1] = tostring(info.id) .. ":" .. tostring(err) end
		else
			missing[#missing + 1] = tostring(info.id) .. (door and ":no room" or ":no door here")
		end
	end
	local room = CurrentRun and CurrentRun.CurrentRoom
	if room then
		room.ExitsUnlocked = true
		-- the host's room is done (a room without a fight sends no EncounterEnd)
		if room.Encounter then
			room.Encounter.Completed = true
			room.Encounter.InProgress = false
		end
		-- Charon's well and the purging pool of this room open for this PC's hero too (the game
		-- does this in DoUnlockRoomExits, which runs on the host only): each player uses their own
		for _, k in ipairs({ { "WellShop", "WellShopUnlocked" }, { "SellTraitShop", "SellTraitShopUnlocked" } }) do
			local shop = room[k[1]]
			if type(shop) == "table" and shop.ObjectId and not shop.ReadyToUse then
				local ok, err = pcall(function()
					shop.ReadyToUse = true
					shop.UseText = shop.AvailableUseText
					RefreshUseButton(shop.ObjectId, shop)
					SetAnimation({ Name = k[2], DestinationId = shop.ObjectId })
				end)
				log("guest: %s of this room opened for this PC's hero: %s", k[1], ok and "ok" or tostring(err))
			end
		end
	end
	-- 0.6.20: the room's fishing spot (it came with RoomSecrets) becomes available with the exits, as on the host
	if room and room.ForceFishing and room.FishingPointId and not room.CompletedFishing then
		pcall(function()
			if IsUseable({ Id = room.FishingPointId }) then thread(FishingPointAvailablePresentation, room) end
		end)
	end
	state.applied = true
	log("guest: the host's %d door(s) set up here (%d ok%s); using one is a vote", #(d.doors or {}), n,
		#missing > 0 and (", not: " .. table.concat(missing, " ")) or "")
	-- 0.6.5: the host counts this PC's vote only once its doors are set up here
	Send("DoorsApplied", { map = d.map }, true)
end

local function OnDoorsOpen(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not Following() then return end
	state.doors, state.votes, state.chosen, state.applied, state.myVote = {}, {}, nil, false, nil
	state.doorsMap = d.map
	for _, info in ipairs(d.doors or {}) do state.doors[info.id] = info end
	thread(function()
		local waited = 0
		-- a slow load: up to a minute (the host counts this PC's vote once the doors are set up)
		while (state.map ~= d.map or not (CurrentRun and CurrentRun.CurrentRoom)) and waited < 60 do
			wait(0.25)
			waited = waited + 0.25
		end
		if state.map ~= d.map then
			log("guest: DoorsOpen for %s but this PC is on %s: ignored", tostring(d.map), tostring(state.map))
			return
		end
		ApplyDoors(d)
	end)
end

local function OnDoorVotes(d, session)
	if session.role ~= "guest" or d.p ~= 1 then return end
	if d.map ~= state.doorsMap then return end
	-- votes come only before the draw, or when the host opens the vote again (a drawn door refused it)
	state.chosen = nil
	state.votes = {}
	for _, v in ipairs(d.v or {}) do state.votes[v.p] = v.d end
	if SyncParty.OnVotesChanged then pcall(SyncParty.OnVotesChanged) end
end

local function OnDoorChosen(d, session)
	if session.role ~= "guest" or d.p ~= 1 or d.map ~= state.doorsMap then return end
	state.chosen = d.d
	local info = state.doors and state.doors[d.d]
	log("guest: the host drew player %s's vote: door %s (%s)", tostring(d.who), tostring(d.d), DoorText(info))
	if SyncRoom and SyncRoom.ShowText then SyncRoom.ShowText("Next: " .. DoorText(info), 2500) end
	-- 0.6.5: a door with a health cost (the Chaos gate) costs every player who goes through it
	local hero = CurrentRun and CurrentRun.Hero
	if info and info.hcost and hero and not hero.IsDead and (hero.Health or 0) > info.hcost then
		local ok, err = pcall(SacrificeHealth, { SacrificeHealthMin = info.hcost, SacrificeHealthMax = info.hcost, Silent = true })
		log("guest: the drawn door costs %s health: %s", tostring(info.hcost), ok and "paid" or tostring(err))
	end
end

-- Host side: a guest's vote.
local function OnDoorVote(d, session, peer)
	if session.role ~= "host" or not IsHost() then return end
	if d.map ~= state.doorsMap then return end
	HostVote(d.p, d.d, "guest")
end

---------------------------------------------------------------- room rewards per player

-- 0.6.20: a room reward that is not per player (Darkness, gems, a key, nectar, a boss's reward: the host's save's)
-- lay on the host's floor only; a guest saw an empty room and its counter rise when the host took it. Now every
-- guest has a copy of it on its floor ("the party's"): whoever takes theirs first takes it for the party. A guest's
-- take goes to the host ("RewardGrab"), whose game takes its own item (its save, and every counter through
-- "ResGain"); the host tells the others, whose copies go ("RewardGone").
local function PartyItems(map)
	local list = {}
	for id, item in pairs(state.partyItems or {}) do
		if item.HadesOnlineParty == map then list[#list + 1] = item end
	end
	return list
end

local function OnRewardGone(d, session)
	if session.role ~= "guest" or d.p ~= 1 or d.map ~= state.map then return end
	local n = 0
	for _, item in ipairs(PartyItems(state.map)) do
		state.partyItems[item.ObjectId] = nil
		if not item.HadesOnlineGrabbed then
			pcall(Destroy, { Id = item.ObjectId })
			n = n + 1
		end
	end
	log("guest: the party's room reward %s was taken (by player %s): %d copy(ies) removed here", tostring(d.rt), tostring(d.by), n)
end

-- host: its own item of the room's reward
local function HostPartyItem(rt)
	for _, item in pairs(ActivatedObjects or {}) do
		if type(item) == "table" and item.Name == rt and item.ObjectId and item.AddResources ~= nil then return item end
	end
end

local function OnRewardGrab(d, session)
	if session.role ~= "host" or d.map ~= state.map or not InRunRoom() then return end
	local pr = state.partyReward
	if not pr or pr.map ~= state.map or pr.taken or pr.rt ~= d.rt then return end
	local item = HostPartyItem(d.rt)
	if not item then
		log("host: player %s takes the party's %s: the host's item is not there (taken already?)", tostring(d.p), tostring(d.rt))
		return
	end
	pr.by = d.p
	log("host: player %s takes the party's room reward %s: the host's game takes its item", tostring(d.p), tostring(d.rt))
	thread(function()
		local ok, err = pcall(PurchaseConsumableItem, CurrentRun, item, { AttachedTable = item })
		if not ok then log("host: taking the party's %s failed: %s", tostring(d.rt), tostring(err)) end
	end)
end

local function OnRoomReward(d, session)
	if session.role ~= "guest" or d.p ~= 1 or not Following() then return end
	local party = not PER_PLAYER[d.rt or ""]
	if party and not (ConsumableData and ConsumableData[d.rt or ""] and type(ConsumableData[d.rt].AddResources) == "table") then
		log("guest: the host's room reward %s/%s is the host's (not per player)", tostring(d.rt), tostring(d.loot))
		return
	end
	thread(function()
		local waited = 0
		while (state.map ~= d.map or not (CurrentRun and CurrentRun.CurrentRoom and CurrentRun.Hero)) and waited < 20 do
			wait(0.25)
			waited = waited + 0.25
		end
		if state.map ~= d.map then
			log("guest: RoomReward for %s but this PC is on %s: not spawned", tostring(d.map), tostring(state.map))
			return
		end
		wait(0.5)
		local room = CurrentRun.CurrentRoom
		if room.HadesOnlineRewardSpawned then return end
		room.HadesOnlineRewardSpawned = true
		local beforeType, beforeLoot = room.ChangeReward, room.ForceLootName
		if d.rt ~= room.ChosenRewardType then room.ChangeReward = d.rt end
		room.ForceLootName = d.loot
		local before = {}
		for id in pairs(ActivatedObjects or {}) do before[id] = true end
		-- 0.6.5: the guests' encounter gate (SyncRoom) lets this call through by its args, not by a
		-- flag: SpawnRoomReward waits inside, and another (the game's own) must not pass meanwhile
		local ok, err = pcall(SpawnRoomReward, room.Encounter or room, { HadesOnlineOwnCopy = true })
		room.ChangeReward = beforeType
		log("guest: %s of the room reward %s%s spawned for this PC's hero: %s", party and "the party's copy" or "own copy", tostring(d.rt),
			d.loot and ("/" .. d.loot) or "", ok and "ok" or tostring(err))
		room.ForceLootName = beforeLoot
		-- 0.6.4: tell the host once this PC's own copy has been taken (a reward given before the
		-- fight: the host starts the fight only when every player has taken theirs; the game
		-- refuses a boon while enemies are around, and here the enemies are the host's)
		local mine = {}
		for id in pairs(ActivatedObjects or {}) do
			if not before[id] then mine[#mine + 1] = id end
		end
		if party then
			-- (not this PC's own to take before a vote: the host's game holds the exits until somebody takes it)
			state.partyItems = state.partyItems or {}
			for _, id in ipairs(mine) do
				local item = ActivatedObjects[id]
				if type(item) == "table" then
					item.HadesOnlineParty = state.map
					state.partyItems[id] = item
				end
				ActivatedObjects[id] = nil
			end
			return
		end
		local map = state.map
		thread(function()
			for _ = 1, 1200 do
				if state.map ~= map then return end
				local left = false
				for _, id in ipairs(mine) do
					if ActivatedObjects and ActivatedObjects[id] then left = true end
				end
				if not left then break end
				wait(0.25)
			end
			if state.map ~= map then return end
			Send("RewardTaken", { map = map, rt = d.rt }, true)
			log("guest: own room reward %s taken (or none here): RewardTaken sent", tostring(d.rt))
		end)
		local fp = state.forbiddenPending
		if fp and fp.map == state.map and state.baseForbidden and room.Store and room.Store.SpawnedStoreItems then
			state.forbiddenPending = nil
			local okF, errF = pcall(state.baseForbidden, fp.eventSource, fp.args)
			log("guest: Charon's forbidden item for this PC's shop: %s", okF and "ok" or tostring(errF))
		end
	end)
end

---------------------------------------------------------------- hooks

local function Wrap(name, fn)
	local base = _G[name]
	if type(base) ~= "function" then
		log("cannot wrap %s: not defined", name)
		return nil
	end
	_G[name] = function(...) return fn(base, ...) end
	return base
end

local function Install()
	if state.installed then return end
	state.installed = true
	Wrap("HandleSecretSpawns", function(base, ...)
		local r = { base(...) }
		if IsHost() and InRunRoom() and GuestCount() > 0 then
			local ok, err = pcall(HostDoorsEarly)
			if not ok then log("host: DoorsEarly failed: %s", tostring(err)) end
		end
		return table.unpack(r)
	end)
	Wrap("DoUnlockRoomExits", function(base, run, room, ...)
		local r = { base(run, room, ...) }
		if IsHost() and InRunRoom() and GuestCount() > 0 then
			local ok, err = pcall(HostDoorsOpen)
			if not ok then log("host: DoorsOpen failed: %s", tostring(err)) end
		end
		return table.unpack(r)
	end)
	baseAttemptUseDoor = Wrap("AttemptUseDoor", function(base, door, ...)
		if type(door) ~= "table" or not InRunRoom() then return base(door, ...) end
		local hostId = (state.localToHost and state.localToHost[door.ObjectId]) or door.ObjectId
		local voting = state.doors and state.doors[hostId] and not state.chosen
		-- 0.6.5: the host's door is drawn and the host is leaving through it: another press of a
		-- door of this vote would be a second LeaveRoom
		if IsHost() and GuestCount() > 0 and state.doors and state.doors[hostId] and (state.chosen or state.leaving) then
			return
		end
		if IsHost() and GuestCount() > 0 and voting then
			if not door.ReadyToUse or not CheckRoomExitsReady(CurrentRun.CurrentRoom)
				or CheckSpecialDoorRequirement(door) ~= nil or SellWellBlocks() then
				return base(door, ...) -- the game's own refusal (reward not taken, cost, the well, ...)
			end
			HostVote(Session().localPlayerId or 1, door.ObjectId, "host")
			return
		end
		if Following() and voting and state.applied then
			local room = CurrentRun.CurrentRoom
			local why = (not door.ReadyToUse and "door not ready")
				or (CurrentRun.Hero and CurrentRun.Hero.IsDead and "hero dead")
				or (not IsEmpty(ActivatedObjects or {}) and "own room reward not taken yet")
				or (IsScreenOpen and IsScreenOpen("BoonMenu") and "boon menu open")
				or (room.Encounter and not room.Encounter.ExitsDontRequireCompleted and not room.Encounter.Completed and "fight not over")
				or CheckSpecialDoorRequirement(door)
			if why then
				log("guest: door %s refused (%s)", tostring(hostId), tostring(why))
				thread(CannotUseDoorPresentation, door)
				if why == "own room reward not taken yet" and SyncRoom and SyncRoom.ShowText then
					SyncRoom.ShowText("Take your reward first, then choose a door", 2500)
				end
				return
			end
			local me = Session().localPlayerId
			state.myVote = hostId
			state.votes[me] = hostId
			Send("DoorVote", { d = hostId, map = state.doorsMap }, true)
			log("guest: votes door %s (%s)", tostring(hostId), DoorText(state.doors[hostId]))
			if SyncRoom and SyncRoom.ShowText then
				SyncRoom.ShowText("Voted: " .. DoorText(state.doors[hostId]) .. " - waiting for the others", 2500)
			end
			return
		end
		return base(door, ...)
	end)
	-- 0.6.5: the host rerolled a door during the vote: the guests see the new reward, and the votes
	-- for that door go (they were for the old reward)
	Wrap("AttemptRerollDoor", function(base, run, door, ...)
		local r = { base(run, door, ...) }
		if IsHost() and GuestCount() > 0 and type(door) == "table" and state.doors and state.doors[door.ObjectId]
			and not state.chosen and state.doorsMap == state.map then
			local info = DoorInfo(door)
			state.doors[door.ObjectId] = info
			for pid, v in pairs(state.votes) do
				if v == door.ObjectId then state.votes[pid] = nil end
			end
			Send("DoorReroll", { door = info, map = state.doorsMap }, true)
			BroadcastVotes()
			log("host: door %s rerolled during the vote: now %s", tostring(door.ObjectId), DoorText(info))
		end
		return table.unpack(r)
	end)
	Wrap("LeaveRoom", function(base, currentRun, door, ...)
		if currentRun and currentRun.CurrentRoom then currentRun.CurrentRoom.HadesOnlineLeft = true end
		return base(currentRun, door, ...)
	end)
	-- 0.6.20: the party's room reward (see OnRoomReward)
	Wrap("PurchaseConsumableItem", function(base, run, item, args, ...)
		if type(item) == "table" and item.HadesOnlineParty and not IsHost() then
			if not item.HadesOnlineGrabbed and item.HadesOnlineParty == state.map then
				item.HadesOnlineGrabbed = true
				Send("RewardGrab", { map = state.map, rt = item.Name }, true)
				log("guest: this PC's hero takes the party's room reward %s: asked the host", tostring(item.Name))
				pcall(ConsumableUsedPresentation, run, item, args)
				pcall(Destroy, { Id = item.ObjectId })
			end
			return
		end
		local pr = state.partyReward
		local mine = pr and not pr.taken and pr.map == state.map and type(item) == "table" and item.Name == pr.rt and IsHost()
			and ActivatedObjects and ActivatedObjects[item.ObjectId] == item
		if mine then
			pr.taken = true
			Send("RewardGone", { map = state.map, rt = pr.rt, by = pr.by or (Session().localPlayerId or 1) }, true)
			log("host: the party's room reward %s was taken (by player %s): the guests' copies go", tostring(pr.rt), tostring(pr.by or 1))
		end
		return base(run, item, args, ...)
	end)
	Wrap("SpawnRoomReward", function(base, eventSource, args, ...)
		if IsHost() and InRunRoom() and GuestCount() > 0 then
			local room = CurrentRun and CurrentRun.CurrentRoom
			local rt = room and (room.ChangeReward or room.ChosenRewardType)
			if rt and not (room.HadesOnlineRewardSent) then
				room.HadesOnlineRewardSent = true
				-- 0.6.4: a per-player reward handed out before the room's fight (the first room): the
				-- fight waits until every player has taken theirs (StartEncounter below)
				local enc = room.Encounter
				if PER_PLAYER[rt] and not (enc and (enc.InProgress or enc.Completed)) then
					-- only the guests in the session now get a copy (one who joins later is not waited for)
					local who = {}
					for _, id in ipairs(PlayerIds()) do
						if id ~= (Session().localPlayerId or 1) then who[id] = true end
					end
					state.rewardWait = { map = state.map, taken = {}, who = who, at = OnlineTimeMs() }
				end
				Send("RoomReward", { rt = rt, loot = room.ForceLootName, map = state.map }, true)
				state.partyReward = (not PER_PLAYER[rt] and ConsumableData and ConsumableData[rt] and type(ConsumableData[rt].AddResources) == "table") and { map = state.map, rt = rt } or nil
				log("host: RoomReward %s%s sent (%s)", tostring(rt), room.ForceLootName and ("/" .. room.ForceLootName) or "",
					PER_PLAYER[rt] and "every player gets their own" or (state.partyReward and "the party's: a copy on every floor" or "the host's alone"))
			end
		end
		return base(eventSource, args, ...)
	end)
	-- host: the room's fight starts only when every guest has taken its own copy of a reward that
	-- was handed out before the fight (the game refuses a boon while enemies are around: in the
	-- first room the guests' enemies appeared as soon as the host had taken its boon and their
	-- boons stayed locked until the fight was over, two-PC test 0.6.3). At most 60 s.
	Wrap("StartEncounter", function(base, currentRun, currentRoom, currentEncounter, ...)
		local w = state.rewardWait
		if IsHost() and InRunRoom() and w and w.map == state.map and currentRoom and currentEncounter == currentRoom.Encounter then
			local function Missing()
				local m = {}
				local players = Session().players
				for _, id in ipairs(PlayerIds()) do
					-- 0.6.7: not a player that stopped answering (its game crashed: the host waited 60 s)
					local silent = players[id] and players[id].state == "stalled"
					if w.who[id] and not w.taken[id] and not silent then m[#m + 1] = id end
				end
				return m
			end
			local waited, shown = 0, false
			while #Missing() > 0 and waited < 60 and state.map == w.map do
				if not shown then
					shown = true
					log("host: the fight waits for player(s) %s to take their reward", table.concat(Missing(), ","))
					if SyncRoom and SyncRoom.ShowText then
						SyncRoom.ShowText("Waiting for the others to take their reward...", 3000)
					end
					Send("PartyText", { text = "Take your reward - the fight starts when everybody has", map = w.map }, true)
				end
				wait(0.25)
				waited = waited + 0.25
			end
			state.rewardWait = nil
			if shown then
				log("host: fight starts after %.1f s (%s)", waited,
					#Missing() == 0 and "every player took their reward" or "60 s passed")
			end
		end
		return base(currentRun, currentRoom, currentEncounter, ...)
	end)
	-- every PC: the options a boon / Pom / hammer offers this PC's hero (rolled here, from its own boons)
	Wrap("SetTraitsOnLoot", function(base, lootData, args, ...)
		-- a guest loads each room with the host's seed: without this, two players with the same
		-- boons would be offered the very same options. Each guest rolls from its own point of
		-- the room's sequence (the game's RandomSynchronize, offset by the player id).
		if Following() then
			state.rolls = (state.rolls or 0) + 1
			pcall(RandomSynchronize, 101 * (Session().localPlayerId or 2) + state.rolls)
		end
		local r = { base(lootData, args, ...) }
		if Session():IsConnected() and type(lootData) == "table" then
			local names = {}
			for _, o in ipairs(lootData.UpgradeOptions or {}) do
				names[#names + 1] = tostring(o.ItemName or o.SecondaryItemName) .. (o.Rarity and ("(" .. o.Rarity .. ")") or "")
			end
			log("player %s: %s offers %s", tostring(Session().localPlayerId), tostring(lootData.Name),
				#names > 0 and table.concat(names, " ") or "nothing")
		end
		return table.unpack(r)
	end)
	-- 0.6.3: Charon's "forbidden" item (a shop room's start event) goes into the room's shop list,
	-- which on a guest exists only once its own shop has spawned (RoomReward). Run at room start
	-- it failed there (StoreScripts.lua:388, table expected, got nil), cut the guest's room start
	-- short and left the screen black (two-PC test 0.6.2). The guest runs it after its shop.
	-- 0.6.16: one bag for everybody. Until 0.6.15 every PC rolled its own 22 %: one player saw a bag the
	-- others did not have. Now only the host's game rolls; it tells the guests ("ShopBag"), whose bag appears
	-- once their own shop stands. Who takes it: SyncWorld.
	state.baseForbidden = Wrap("CheckForbiddenShopItem", function(base, eventSource, args, ...)
		if Following() and InRunRoom() then
			log("guest: Charon's forbidden item: this PC does not roll its own (the host's shop decides)")
			return
		end
		local before = CurrentRun and CurrentRun.ForbiddenShopItemOffered
		local r = { base(eventSource, args, ...) }
		if IsHost() and InRunRoom() and not before and CurrentRun and CurrentRun.ForbiddenShopItemOffered then
			Send("ShopBag", { map = state.map }, true)
			log("host: this shop has Charon's forbidden item: told to the guests (one bag for everybody)")
		end
		return table.unpack(r)
	end)
	-- 0.6.4: cast ammo (Bloodstones) belongs to the player who cast it. A puppet's cast (the
	-- replay of another player's attack) lodged in this PC's enemies and dropped here as real
	-- ammo that this PC's hero could pick up; that player's real ammo lives on their own PC.
	-- On every PC only this PC's own hero's ammo drops (the game records the caster: AttackerId).
	Wrap("CheckAmmoDrop", function(base, currentRun, targetId, ammoDropData, ...)
		local attacker = type(ammoDropData) == "table" and ammoDropData.AttackerId
		local main = CoopPlayers and CoopPlayers.CoopHeroes and CoopPlayers.CoopHeroes[1]
		if attacker and CoopPlayers.OnlinePuppets and main and attacker ~= main.ObjectId
			and CoopPlayers.PlayerUnitIdToHero and CoopPlayers.PlayerUnitIdToHero[attacker] then
			state.puppetAmmo = (state.puppetAmmo or 0) + 1
			if state.puppetAmmo <= 5 or state.puppetAmmo % 50 == 0 then
				log("another player's cast ammo (unit %s) not dropped on this PC (it is theirs; #%d)", tostring(attacker),
					state.puppetAmmo)
			end
			return
		end
		return base(currentRun, targetId, ammoDropData, ...)
	end)
	-- every PC: obols this PC's hero spends (its own purse)
	Wrap("SpendMoney", function(base, amount, source, ...)
		local before = CurrentRun and CurrentRun.Money
		local r = { base(amount, source, ...) }
		if Session():IsConnected() and type(amount) == "number" and amount > 0 then
			log("player %s spends %s obols on %s (%s -> %s)", tostring(Session().localPlayerId), tostring(amount),
				tostring(source), tostring(before), tostring(CurrentRun and CurrentRun.Money))
		end
		return table.unpack(r)
	end)
	-- every PC: what this PC's hero takes (its own choice)
	Wrap("AddTraitToHero", function(base, args, ...)
		local r = { base(args, ...) }
		-- boons, Poms, hammers (they have a rarity), taken by this PC's own hero (not a puppet's set-up)
		local td = type(args) == "table" and args.TraitData
		if Session():IsConnected() and type(td) == "table" and td.Rarity and CurrentRun
			and (not CoopPlayers or CurrentRun.Hero == CoopPlayers.GetHero(1)) then
			local name = args.TraitName or (type(args.TraitData) == "table" and args.TraitData.Name)
			log("player %s takes %s%s", tostring(Session().localPlayerId), tostring(name),
				type(args.TraitData) == "table" and args.TraitData.Rarity and (" (" .. args.TraitData.Rarity .. ")") or "")
		end
		return table.unpack(r)
	end)
	log("installed: player list, door vote, per-player room rewards")
end

---------------------------------------------------------------- tick, init

local function Tick()
	local now = OnlineTimeMs()
	if now - state.panelAt >= 200 then
		state.panelAt = now
		local ok, err = pcall(UpdatePanel)
		if not ok then
			log("player list update failed: %s", tostring(err))
			pcall(DestroyPanel)
		end
	end
	-- the vote: a guest left, went down, or the deadline came while the host waited for votes
	if IsHost() and state.doors and not state.leaving and not state.chosen and state.doorsMap == state.map then
		local players = Session().players or {}
		for pid in pairs(state.votes) do
			if not players[pid] then state.votes[pid] = nil end
		end
		-- one who left is no voter any more (a new player may get the same id)
		for pid in pairs(state.voters or {}) do
			if not players[pid] then state.voters[pid] = nil; if state.acked then state.acked[pid] = nil end end
		end
		if next(state.votes) ~= nil and now - (state.decideAt or 0) >= 250 then
			state.decideAt = now
			Decide()
		end
	end
end

function SyncParty.Init(syncRoom, syncHero)
	SyncRoom, SyncHero = syncRoom, syncHero
	-- 0.6.9: "Player outlines" on/off takes effect on every hero at once
	Settings.OnChange = function(key, v)
		if key ~= "outlines" then return end
		local PVH = ModRequire "../coop/PlayerVisibilityHelper.lua"
		local n = 0
		for coop, hero in CoopPlayers.PlayersIterator() do
			if type(hero) == "table" and hero.ObjectId then
				local ok, err = pcall(PVH.SetOutline, coop, hero.ObjectId, true)
				if ok then n = n + 1 else log("outline of player %s: %s", tostring(coop), tostring(err)) end
			end
		end
		log("player outlines: width %s (0 = off): %d hero(es) updated", tostring(v), n)
	end
	-- 0.6.16: the host's shop has Charon's forbidden item: here too, once this PC's own shop stands
	Online.Handlers.ShopBag = function(d, session)
		if session.role ~= "guest" or type(d.map) ~= "string" then return end
		local room = CurrentRun and CurrentRun.CurrentRoom
		if d.map == state.map and state.baseForbidden and room and room.Store and room.Store.SpawnedStoreItems then
			local ok, err = pcall(state.baseForbidden, nil, nil)
			log("guest: the host's shop has Charon's forbidden item: spawned here too: %s", ok and "ok" or tostring(err))
		else
			state.forbiddenPending = { map = d.map }
			log("guest: the host's shop has Charon's forbidden item: here once this PC's own shop stands (%s)", tostring(d.map))
		end
	end
	Online.Handlers.DoorsOpen = OnDoorsOpen
	Online.Handlers.DoorsEarly = OnDoorsEarly
	Online.Handlers.RewardGrab = OnRewardGrab
	Online.Handlers.RewardGone = OnRewardGone
	Online.Handlers.DoorVote = OnDoorVote
	Online.Handlers.DoorVotes = OnDoorVotes
	Online.Handlers.DoorChosen = OnDoorChosen
	Online.Handlers.RoomReward = OnRoomReward
	Online.Handlers.DoorReroll = OnDoorReroll
	-- host: a guest has set the doors of this vote up (its vote counts from now on)
	Online.Handlers.DoorsApplied = function(d, session)
		if session.role ~= "host" or not state.acked or d.map ~= state.doorsMap then return end
		state.acked[d.p] = true
		log("host: player %s has the doors of %s", tostring(d.p), tostring(d.map))
	end
	-- host: a guest has taken its own copy of the room reward
	Online.Handlers.RewardTaken = function(d, session)
		if session.role ~= "host" then return end
		local w = state.rewardWait
		if w and w.map == d.map then w.taken[d.p] = true end
		log("host: player %s took its own %s (%s)", tostring(d.p), tostring(d.rt), tostring(d.map))
	end
	-- guest: a short text from the host
	Online.Handlers.PartyText = function(d, session)
		if session.role ~= "guest" or d.p ~= 1 then return end
		if d.map ~= state.map then
			state.pendingText = d -- still loading that map: shown once it has loaded
			return
		end
		if SyncRoom and SyncRoom.ShowText then SyncRoom.ShowText(tostring(d.text), 3000) end
	end
	Online.Deferred.WhenDefined("party install", { "OnPreThingCreation" }, function()
		OnPreThingCreation { function() pcall(Install) end }
	end)
	Online.Deferred.WhenDefined("party", { "OnAnyLoad" }, function()
		OnAnyLoad {
			function(triggerArgs)
				state.map = triggerArgs and triggerArgs.name
				pcall(Install)
				state.panel = nil -- the screen obstacles went with the old map
				state.doors, state.votes, state.chosen, state.leaving, state.applied, state.myVote = nil, {}, nil, false, false, nil
				state.localToHost, state.hostToLocal = {}, {}
				state.partyItems, state.partyReward, state.runtimeDoors = nil, nil, nil
				state.firstVoteAt, state.warned, state.acked = nil, false, nil
				local pt = state.pendingText
				if pt and pt.map == state.map then
					state.pendingText = nil
					thread(function()
						wait(1)
						if SyncRoom and SyncRoom.ShowText then SyncRoom.ShowText(tostring(pt.text), 3000) end
					end)
				end
				Online.DoorVoteActive = false
			end
		}
	end)
	Online.Ticker.Add("party", Tick)
	log("initialised (role %s)", tostring(Session().role))
end

SyncParty.DoorText = DoorText
return SyncParty
