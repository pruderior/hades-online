--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- 0.6.17: the teammates' boons in the game's own boon details screen (the trait tray, B / the pad's button). Loaded
-- in the "Online" gamemode after Teamplay.
--
--   * Every PC sends its hero's traits as they are ("HeroTraits", one message per changed trait, relayed between
--     the guests like the other Hero* messages): the whole trait table (name, rarity, the processed numbers the
--     tooltips read), without the ids of its HUD pieces. Hidden traits too (the game hides them itself).
--   * The trait tray gets one tab per player (the game's own tab button, ButtonGhostAdminTab). The own tab is
--     the screen as it always was. Another player's tab closes the screen and opens it again for a "display
--     hero": a table with that player's traits (Traits, TraitDictionary, RecentTraits) that reads everything else
--     from that player's puppet. The coop fork's CombinedTraitsUI already shows the tray for whichever hero is
--     in the hero context (made for the second local player); the display hero is that context here.
--   * Closing the screen puts the HUD's trait column back to this PC's own hero.
--   * DEV: "boontabs=1" in autopilot.flag / devdown.flag: 30 s into a run room, open the first teammate's tab,
--     then the own tab, then close; what was built goes to the log (a background game has no clicks).
--

local Online = ModRequire "Online.lua"
local CoopPlayers = ModRequire "../coop/CoopPlayers.lua"
local HeroContext = ModRequire "../coop/HeroContext.lua"
local CombinedTraitsUI = ModRequire "../coop/CombinedTraitsUI.lua"
local CoopControl = ModRequire "../coop/CoopControl.lua"
local HookUtils = ModRequire "../coop/HookUtils.lua"

local BoonTabs = {}

local SEND_MS = 500
local MAX_PER_TICK = 6
local TAB_Y = 1022
local TAB_X0 = 640
local TAB_DX = 250
local COLOR_ON = { 255, 205, 70, 255 }
local COLOR_OFF = { 150, 150, 150, 255 }
-- a trait's HUD pieces on its owner's PC: not sent
local STRIP = { AnchorId = true, TraitIconOverlay = true, TraitActiveOverlay = true, TraitInfoCardId = true,
	TraitInfoChargeId = true, AdditionalDataAnchorId = true, OldLevel = true }

local state = {
	sent = {},        -- [index] = signature of the trait last sent at that place
	sentN = nil, sentRecent = nil,
	sendAt = 0,
	remote = {},      -- [playerId] = { n = count, traits = { [index] = trait table }, recent = { ... } }
	viewing = nil,    -- the player whose tab is open (nil: this PC's own)
	switching = false,
	dev = false, devMap = nil,
}
BoonTabs.state = state

local SyncRoom

local function log(fmt, ...)
	OnlineLog(string.format("[boons] " .. fmt, ...))
end

local function Session() return Online.Session end
local function Me() return Session().localPlayerId or 1 end

local function Copy(v, depth)
	local t = type(v)
	if t == "number" then
		if v ~= v or v == math.huge or v == -math.huge then return nil end
		return v
	end
	if t == "string" or t == "boolean" then return v end
	if t ~= "table" or depth > 12 then return nil end
	local out = {}
	for k, x in pairs(v) do
		local kt = type(k)
		if (kt == "string" or kt == "number") and not (depth == 0 and STRIP[k]) then
			local c = Copy(x, depth + 1)
			if c ~= nil then out[k] = c end
		end
	end
	return out
end

-- cheap: the fields a change shows in, and the sum of the numbers in it
local function Signature(trait)
	local sum, count = 0, 0
	local function Walk(v, depth)
		if type(v) == "number" then
			sum = sum + v
			count = count + 1
		elseif type(v) == "table" and depth < 5 then
			for k, x in pairs(v) do
				if not (depth == 0 and STRIP[k]) then Walk(x, depth + 1) end
			end
		end
	end
	Walk(trait, 0)
	return string.format("%s|%s|%s|%s|%d|%.3f", tostring(trait.Name), tostring(trait.Rarity), tostring(trait.RemainingUses),
		tostring(trait.Uses), count, sum)
end

local function LocalTraits()
	local hero = CoopPlayers.GetMainHero()
	local list = {}
	if not hero or type(hero.Traits) ~= "table" then return list, hero end
	local keys = {}
	for k in pairs(hero.Traits) do if type(k) == "number" then keys[#keys + 1] = k end end
	table.sort(keys)
	for _, k in ipairs(keys) do
		local tr = hero.Traits[k]
		if type(tr) == "table" and type(tr.Name) == "string" then list[#list + 1] = tr end
	end
	return list, hero
end

local function SendTick(now)
	local s = Session()
	if not s:IsConnected() or #s:RemotePlayerIds() == 0 or not CurrentRun then return end
	if now - state.sendAt < SEND_MS then return end
	state.sendAt = now
	local list, hero = LocalTraits()
	if not hero then return end
	local sentNow = 0
	for i, tr in ipairs(list) do
		local sig = Signature(tr)
		if state.sent[i] ~= sig then
			if sentNow >= MAX_PER_TICK then return end -- the rest on the next ticks (the count goes last)
			local ok, err = pcall(s.Send, s, "HeroTraits", { n = #list, i = i, t = Copy(tr, 0) }, true)
			if not ok then
				log("trait %d %s not sent: %s", i, tostring(tr.Name), tostring(err))
			end
			state.sent[i] = sig
			sentNow = sentNow + 1
		end
	end
	for i = #list + 1, #state.sent do state.sent[i] = nil end
	local recent = {}
	for _, r in ipairs(type(hero.RecentTraits) == "table" and hero.RecentTraits or {}) do
		if type(r) == "table" then recent[#recent + 1] = tostring(r.Name) .. ":" .. tostring(r.RemainingUses) end
	end
	local recentSig = table.concat(recent, ",")
	if state.sentN ~= #list or state.sentRecent ~= recentSig then
		s:Send("HeroTraits", { n = #list, rt = Copy(hero.RecentTraits or {}, 0) }, true)
		if state.sentN ~= #list then log("this PC's hero has %d trait(s): sent to the others", #list) end
		state.sentN, state.sentRecent = #list, recentSig
	end
end

local function OnHeroTraits(d, session)
	if not Online.IsRemoteId(d.p) or not tonumber(d.n) then return end
	local r = state.remote[d.p]
	if not r then
		r = { n = 0, traits = {}, recent = {} }
		state.remote[d.p] = r
	end
	local n = math.floor(tonumber(d.n))
	if n ~= r.n then
		r.n = n
		for i in pairs(r.traits) do if i > n then r.traits[i] = nil end end
		r.logged = nil
	end
	if tonumber(d.i) and type(d.t) == "table" and type(d.t.Name) == "string" and TraitData and TraitData[d.t.Name] then
		r.traits[math.floor(tonumber(d.i))] = d.t
	end
	if type(d.rt) == "table" then
		r.recent = d.rt
		local have = 0
		for i = 1, r.n do if r.traits[i] then have = have + 1 end end
		if r.logged ~= have then
			r.logged = have
			log("player %d has %d trait(s) (%d known here)", d.p, r.n, have)
		end
	end
end

---------------------------------------------------------------- the display hero

local function DisplayHero(p)
	local r = state.remote[p]
	if not r then return nil end
	local puppet = CoopPlayers.GetHero(Online.CoopIndexOf(p))
	local main = CoopPlayers.GetMainHero()
	local traits, dict = {}, {}
	for i = 1, r.n do
		local t = r.traits[i]
		if t then
			-- (a fresh copy: the screen hangs its own ids on the tables)
			local c = Copy(t, 0)
			traits[#traits + 1] = c
			dict[c.Name] = dict[c.Name] or {}
			table.insert(dict[c.Name], c)
		end
	end
	-- everything but the traits is this PC's own hero (its unit, its input freeze): the screen is opened HERE
	local hero = { Traits = traits, TraitDictionary = dict, RecentTraits = Copy(r.recent or {}, 0) or {}, HadesOnlineDisplayOf = p }
	setmetatable(hero, { __index = main or puppet })
	return hero
end

local function PlayerIds()
	local s = Session()
	local ids = { Me() }
	for _, id in ipairs(s:RemotePlayerIds()) do ids[#ids + 1] = id end
	table.sort(ids)
	return ids
end

local function TabsWanted()
	local s = Session()
	return s and s:IsConnected() and #s:RemotePlayerIds() > 0
end

---------------------------------------------------------------- the tabs

local function AddTabs()
	local screen = ScreenAnchors and ScreenAnchors.TraitTrayScreen
	if not screen or screen.HadesOnlineTabs or not TabsWanted() then return end
	-- (the victory screen shows the tray beside its own panel: no tabs there)
	if IsScreenOpen and IsScreenOpen("RunClear") then return end
	screen.HadesOnlineTabs = true
	local components = screen.Components
	local shown = state.viewing or Me()
	local made = 0
	for i, p in ipairs(PlayerIds()) do
		local tab = CreateScreenComponent({ Name = "ButtonGhostAdminTab", X = TAB_X0 + (i - 1) * TAB_DX, Y = TAB_Y, Scale = 1.0,
			Sound = "/SFX/Menu Sounds/GeneralWhooshMENU", Group = "Combat_Menu_TraitTray" })
		tab.OnPressedFunctionName = "HadesOnlineBoonTab"
		tab.HadesOnlinePlayer = p
		local name = Online.PlayerName and Online.PlayerName(p) or ("Player " .. p)
		local known = p == Me() or state.remote[p] ~= nil
		pcall(SetInteractProperty, { DestinationId = tab.Id, Property = "FreeFormSelectable", Value = true })
		CreateTextBox({ Id = tab.Id, Text = string.format("P%d %s%s", p, tostring(name), known and "" or " (?)"), FontSize = 18,
			Color = p == shown and COLOR_ON or COLOR_OFF, Font = "AlegreyaSansSCBold", ShadowBlur = 0, ShadowColor = { 0, 0, 0, 1 },
			ShadowOffset = { 0, 2 }, Justification = "Center" })
		AddToGroup({ Id = tab.Id, Name = "TraitTrayTraits" })
		AddToGroup({ Id = tab.Id, Name = "TraitTrayShrineUpgrades" })
		AddToGroup({ Id = tab.Id, Name = "TraitTrayMetaUpgrades" })
		components["HadesOnlineTab" .. p] = tab
		made = made + 1
	end
	state.tabsMade = (state.tabsMade or 0) + 1
	if state.tabsMade <= 5 or state.dev then
		log("trait tray: %d player tab(s), showing player %d%s", made, shown, shown == Me() and " (this PC's)" or "")
	end
end

-- While a teammate's tab is open the HUD's trait column is that teammate's (the screen builds on it), and the
-- fork's switch (any trait UI call under another hero's context) is held off with its own "in progress" flag.
local function Lock(on)
	CombinedTraitsUI.isTraitsContextSwithInFrogress = on and true or false
end

local function RestoreHud(why)
	local main = CoopPlayers.GetMainHero()
	if not main then return end
	Lock(false)
	if CombinedTraitsUI.GetCurrentTraitHero() == main then return end
	HeroContext.RunWithHeroContext(main, CombinedTraitsUI.ChangeHeroInTraitsMenu)
	log("the HUD's trait column is this PC's hero's again (%s)", tostring(why))
end

local function OpenFor(p)
	local main = CoopPlayers.GetMainHero()
	if not main then return end
	Lock(false)
	if p == Me() then
		state.viewing = nil
		HeroContext.RunWithHeroContext(main, function()
			CombinedTraitsUI.ChangeHeroInTraitsMenu()
			ShowAdvancedTooltip({ AutoPin = false })
		end)
		return
	end
	local hero = DisplayHero(p)
	if not hero then
		log("player %d's traits are not known here yet", p)
		if SyncRoom and SyncRoom.ShowText then SyncRoom.ShowText(string.format("P%d's boons are not here yet.", p), 2000) end
		OpenFor(Me())
		return
	end
	state.viewing = p
	log("trait tray for player %d: %d trait(s)", p, #hero.Traits)
	-- The game's ShowAdvancedTooltip, step by step (the fork's wrapper around it hands the menu to a local player
	-- by number, and the display hero has none): the menu control as that wrapper sets it, the HUD column, the screen.
	HeroContext.RunWithHeroContext(hero, function()
		if CombatUI.ShowingTraitDescription then
			state.viewing = nil
			return
		end
		CombinedTraitsUI.ChangeHeroInTraitsMenu()
		Lock(true)
		ShowCombatUI()
		ShowResourceUIs()
		if not IsEmpty(CombatUI.Hide) and not GameState.WaitingForChoice then
			log("trait tray for player %d: the combat UI is hidden: not opened", p)
			state.viewing = nil
			RestoreHud("the combat UI is hidden")
			return
		end
		if pcall(CoopControl.SwitchControlForMenu, 1) then
			HookUtils.onPreFunctionOnce("UnfreezePlayerUnit", function() CoopControl.DisableMenuMode() end)
		end
		CombatUI.ShowingTraitDescription = true
		ShowAdvancedTooltipScreen({ AutoPin = false })
	end)
end

-- the tab buttons' handler (the game's screen input calls it by name)
function HadesOnlineBoonTab(screen, button)
	local p = button and button.HadesOnlinePlayer
	if not p or state.switching then return end
	if p == (state.viewing or Me()) then return end
	state.switching = true
	local ok, err = pcall(CloseAdvancedTooltipScreen)
	if not ok then log("tab: closing failed: %s", tostring(err)) end
	thread(function()
		-- (the game's close fades the screen out for a quarter of a second before it is gone)
		for _ = 1, 60 do
			if ScreenAnchors.TraitTrayScreen == nil then break end
			wait(0.05)
		end
		wait(0.05)
		state.switching = false
		if ScreenAnchors.TraitTrayScreen ~= nil then
			log("tab: the screen did not close: player %s's tab not opened", tostring(p))
			return
		end
		local okO, errO = pcall(OpenFor, p)
		if not okO then
			log("tab: opening player %s failed: %s", tostring(p), tostring(errO))
			state.viewing = nil
			pcall(RestoreHud, "an error")
		end
	end)
end

---------------------------------------------------------------- DEV

local function DevTick()
	local map = SyncRoom and SyncRoom.state and SyncRoom.state.map
	if not map or state.devMap == map or not (SyncRoom.InRunRoom and SyncRoom.InRunRoom()) then return end
	if not TabsWanted() then return end
	state.devMap = map
	thread(function()
		wait(20)
		if (SyncRoom.state and SyncRoom.state.map) ~= map then return end
		local other
		for _, p in ipairs(PlayerIds()) do if p ~= Me() and state.remote[p] then other = other or p end end
		if not other then
			log("DEV boontabs: no teammate's traits known on %s", tostring(map))
			return
		end
		local function Report(what)
			local screen = ScreenAnchors and ScreenAnchors.TraitTrayScreen
			local icons, tabs, names = 0, 0, {}
			for _, icon in pairs(screen and screen.Icons or {}) do
				icons = icons + 1
				if icon.TraitData and #names < 8 then names[#names + 1] = tostring(icon.TraitData.Name) end
			end
			for k in pairs(screen and screen.Components or {}) do
				if type(k) == "string" and k:find("^HadesOnlineTab") then tabs = tabs + 1 end
			end
			log("DEV boontabs: %s: screen %s, %d icon(s), %d tab(s), viewing %s, tray hero %s; icons: %s", what,
				screen and "open" or "CLOSED", icons, tabs, tostring(state.viewing),
				tostring(CombinedTraitsUI.GetCurrentTraitHero() == CoopPlayers.GetMainHero() and "own" or "another"),
				table.concat(names, ","))
		end
		log("DEV boontabs: %s: opening player %d's tab", tostring(map), other)
		local ok, err = pcall(OpenFor, other)
		if not ok then log("DEV boontabs: OpenFor failed: %s", tostring(err)) end
		wait(state.devHold or 2)
		Report("teammate's tab")
		local screen = ScreenAnchors and ScreenAnchors.TraitTrayScreen
		local mine = screen and screen.Components and screen.Components["HadesOnlineTab" .. Me()]
		if mine then
			HadesOnlineBoonTab(screen, mine)
			wait(2)
			Report("own tab")
		end
		pcall(CloseAdvancedTooltipScreen)
		wait(1)
		Report("closed")
	end)
end

---------------------------------------------------------------- init

function BoonTabs.Tick()
	local now = OnlineTimeMs()
	local ok, err = pcall(SendTick, now)
	if not ok then
		state.sendErrors = (state.sendErrors or 0) + 1
		if state.sendErrors <= 5 then log("send: %s", tostring(err)) end
	end
	if state.dev then pcall(DevTick) end
	local screen = ScreenAnchors and ScreenAnchors.TraitTrayScreen
	-- the number keys 1..4 choose a player's tab while the screen is open (the tabs can be clicked too)
	if screen and screen.HadesOnlineTabs and screen.KeepOpen and type(OnlineKeyDown) == "function" then
		for p = 1, 4 do
			local down = OnlineKeyDown(0x30 + p) and true or false
			local was = state.keys and state.keys[p]
			state.keys = state.keys or {}
			state.keys[p] = down
			local tab = screen.Components["HadesOnlineTab" .. p]
			if down and not was and tab then
				HadesOnlineBoonTab(screen, tab)
				break
			end
		end
	end
	-- the screen is gone without its close (a map change) or the HUD's column is somebody else's with no screen
	-- open: back to this PC's hero
	if not screen and not state.switching then
		if state.viewing or CombinedTraitsUI.GetCurrentTraitHero() ~= CoopPlayers.GetMainHero() then
			state.strayAt = state.strayAt or now
			if now - state.strayAt > 1500 then
				state.strayAt = nil
				local why = state.viewing and "the screen went without its close" or "the column was another hero's"
				state.viewing = nil
				pcall(RestoreHud, why)
			end
		else
			state.strayAt = nil
		end
	else
		state.strayAt = nil
	end
end

local function Wrap(name, fn)
	local base = _G[name]
	if type(base) ~= "function" then
		log("cannot wrap %s: not defined", name)
		return false
	end
	_G[name] = function(...) return fn(base, ...) end
	return true
end

local function Install()
	if state.installed or type(CreatePrimaryBacking) ~= "function" or type(CloseAdvancedTooltipScreen) ~= "function" then return end
	state.installed = true
	-- the screen's last step before it waits for input: the tabs go on here
	Wrap("CreatePrimaryBacking", function(base, ...)
		local r = { base(...) }
		local ok, err = pcall(AddTabs)
		if not ok then log("tabs: %s", tostring(err)) end
		return table.unpack(r)
	end)
	Wrap("CloseAdvancedTooltipScreen", function(base, ...)
		local was = state.viewing
		local r = { base(...) }
		if was and not state.closing then
			state.closing = true
			thread(function()
				for _ = 1, 60 do
					if ScreenAnchors.TraitTrayScreen == nil then break end
					wait(0.05)
				end
				state.closing = false
				-- (not closed: the game refused; a tab switch: the next tab's opening takes over)
				if ScreenAnchors.TraitTrayScreen ~= nil or state.switching then return end
				if state.viewing == was then
					state.viewing = nil
					pcall(RestoreHud, "the screen closed")
				end
			end)
		end
		return table.unpack(r)
	end)
	-- The HUD's trait column on this PC is this PC's hero's. The fork switches it to whichever hero's context a
	-- trait UI call runs in (made for two players on one screen), so a teammate's new boon put the PUPPET's traits
	-- into the column here. A puppet's trait gets no HUD piece; a whole-column refresh runs as this PC's hero.
	local function IsPuppetContext()
		local hero = HeroContext.GetCurrentHeroContext()
		local index = hero and CoopPlayers.GetPlayerByHero(hero)
		return index ~= nil and index > 1
	end
	local function Seen(name)
		state.puppetHud = (state.puppetHud or 0) + 1
		if state.puppetHud <= 3 then
			log("%s in a puppet's context: its traits stay out of this PC's HUD column (%d so far)", name, state.puppetHud)
		end
	end
	for _, name in ipairs({ "TraitUIAdd", "TraitUIRemove", "TraitUIUpdateText", "TraitUICreateText", "TraitUICreateComponent",
		"UpdateTraitNumber", "TraitUIActivateTrait", "TraitUIDeactivateTrait" }) do
		Wrap(name, function(base, ...)
			if IsPuppetContext() then
				Seen(name)
				return
			end
			return base(...)
		end)
	end
	for _, name in ipairs({ "TraitUIActivateTraits", "UpdateAdditionalTraitHint" }) do
		Wrap(name, function(base, ...)
			if IsPuppetContext() then
				Seen(name)
				local main = CoopPlayers.GetMainHero()
				if main then HeroContext.RunWithHeroContext(main, base, ...) end
				return
			end
			return base(...)
		end)
	end
	log("installed: every player's traits are sent (HeroTraits); the trait tray has a tab per player")
end

function BoonTabs.Init(syncRoom)
	SyncRoom = syncRoom
	Online.Handlers.HeroTraits = OnHeroTraits
	local previousPlayers = Online.OnPlayersChanged
	Online.OnPlayersChanged = function(session, players, added, removed, why)
		if previousPlayers then previousPlayers(session, players, added, removed, why) end
		-- somebody new: everything again
		if added and #added > 0 then
			state.sent, state.sentN, state.sentRecent = {}, nil, nil
		end
		for _, id in ipairs(removed or {}) do state.remote[id] = nil end
	end
	local flags = (OnlineFlag and (OnlineFlag("autopilot") or "") or "") .. " " .. (OnlineFlag and (OnlineFlag("devdown") or "") or "")
	state.dev = flags:find("boontabs=1", 1, true) ~= nil
	state.devHold = tonumber(flags:match("tabshold=(%d+)"))
	Online.Ticker.Add("boontabs", function()
		if not state.installed then pcall(Install) end
		BoonTabs.Tick()
	end)
end

return BoonTabs
