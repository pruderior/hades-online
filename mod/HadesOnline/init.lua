--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Executed by HadesModCore every time the game (re)creates its Lua state,
-- before Content\Scripts\Main.lua is loaded. Game helpers such as thread()/wait()
-- and update() do not exist yet at this point; engine functions (OnAnyLoad,
-- OnMenuOpened, ...) and the mod API (ModRequire, MainMenuAPIAddGamemode,
-- Get/SetTempRuntimeData) do.
--
-- Never put tables into Lua globals here: the game saves every non-function
-- global into the save file.
--

if type(OnlineLog) ~= "function" then
	-- HadesOnline.dll was not loaded, or it disabled itself (see HadesOnline.log).
	return
end

OnlineLog("init.lua executed: HadesOnline " .. tostring(OnlineModVersion()) .. ", game variant "
	.. tostring(OnlineGameVariant()) .. ", " .. tostring(_VERSION))

-- Dev-only loopback self-test. Runs once per process, only if the file
-- selftest.flag exists next to HadesOnline.dll (deploy.ps1 -SelfTest creates it).
if OnlineSelfTestPending() then
	local runSelfTest = ModRequire "SelfTest.lua"
	local ok, err = pcall(runSelfTest)
	if not ok then
		OnlineLog("SELFTEST FAIL (Lua error): " .. tostring(err))
	end
end

-- Which game globals exist at this point (they decide what must be deferred).
local probe = {}
for _, name in ipairs({ "update", "thread", "OnMenuOpened", "OnAnyLoad", "OnPreThingCreation", "OnUsed",
	"GetLocation", "Teleport", "ModRequire", "MainMenuAPIAddGamemode", "CoopCreatePlayer" }) do
	probe[#probe + 1] = name .. "=" .. (type(rawget(_G, name)) == "function" and "yes" or "no")
end
OnlineLog("init.lua: globals at init time: " .. table.concat(probe, " "))

-- Engine trigger functions the coop fork calls at the top level of its files.
local COOP_NEEDS = { "OnPreThingCreation", "OnAnyLoad", "OnMenuOpened", "OnUsed" }

local function Load()
	-- Session (restored from the native stash), ticker, config.
	local Online = ModRequire "scripts/net/Online.lua"
	-- "Online" entry in "Select gamemode".
	ModRequire "scripts/net/Menu.lua"

	-- Same switch as upstream coop/init.lua, for our gamemode.
	local _, gamemode = GetTempRuntimeData("Gamemode")
	if gamemode ~= "Online" then
		return
	end
	-- Disable the gamemode for the next Lua state (back to the main menu = vanilla).
	SetTempRuntimeData("Gamemode", nil)
	-- This Lua state plays a save: the host can send its current save from here.
	Online.SaveShare.inRun = true
	OnlineLog("Online gamemode: loading the coop fork (scripts/coop) and hero sync; session "
		.. tostring(Online.Session.state))
	-- Loaded as soon as the engine trigger functions it uses at top level exist
	-- (immediately if they already do, as upstream assumes).
	Online.Deferred.WhenDefined("online gamemode", COOP_NEEDS, function()
		ModRequire "scripts/coop/GamemodeInit.lua"
		local SyncHero = ModRequire "scripts/net/SyncHero.lua"
		SyncHero.Init()
		-- M2 stage 1 (decision 21): follow the host's map.
		local SyncRoom = ModRequire "scripts/net/SyncRoom.lua"
		SyncRoom.Init()
		-- M2 stage 2 (decisions 21, 22): enemy mirroring.
		local SyncEnemy = ModRequire "scripts/net/SyncEnemy.lua"
		SyncEnemy.Init(SyncRoom, SyncHero)
		-- 0.6.0 (M3 part 1): player list, door vote, per-player room rewards.
		local SyncParty = ModRequire "scripts/net/SyncParty.lua"
		SyncParty.Init(SyncRoom, SyncHero)
		-- 0.6.12: what the players share in a room: wells and pools, floor obols, urns and pillars, resource gains.
		local SyncWorld = ModRequire "scripts/net/SyncWorld.lua"
		SyncWorld.Init(SyncRoom)
		-- 0.6.18: an encounter's own scripts for every player: fight start, objectives, presentations, Erebus, Thanatos.
		local SyncEncounter = ModRequire "scripts/net/SyncEncounter.lua"
		SyncEncounter.Init(SyncRoom)
		-- 0.6.6: revive, damage count / boss targets by DPS, the multiplayer settings.
		local Teamplay = ModRequire "scripts/net/Teamplay.lua"
		Teamplay.Init(SyncRoom, SyncParty)
		-- 0.6.16: each player's damage by source, on the backquote key.
		local DamagePanel = ModRequire "scripts/net/DamagePanel.lua"
		DamagePanel.Init(SyncRoom, SyncParty, Teamplay)
		-- 0.6.16: every player's boons in the game's boon details screen, one tab per player.
		local BoonTabs = ModRequire "scripts/net/BoonTabs.lua"
		BoonTabs.Init(SyncRoom)
		-- Dev switches autopilot.flag / devdown.flag (one-PC tests only).
		local DevAutopilot = ModRequire "scripts/net/DevAutopilot.lua"
		DevAutopilot.Init()
	end)
end

local ok, err = pcall(Load)
if not ok then
	OnlineLog("init.lua ERROR: " .. tostring(err))
end
