--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Main menu: "Select gamemode" -> "Online" (HadesMainMenuAPI), a page with a
-- status line and Host / Join / Back (plus "Offline test" when the demo.flag or
-- echo.flag dev switch is present). The join address and the ports come from
-- the mod's config.lua (no text entry yet in M1).
--
-- When the session reaches Connected, we proceed like upstream's coop menu:
-- remember the gamemode and the control scheme in temp runtime data. Engine
-- player 1 = the local hero (this PC's keyboard/mouse or gamepad), engine
-- player 2 = the puppet, driven by the remote player's input through the
-- virtual gamepad slot. Then (DESIGN.md 6.1 decision 9, the host's save is the
-- only save):
--   * host (and the offline test): the profile (save slot) screen opens; the
--     slot the host picks is sent to the guest (SaveShare.lua / native);
--   * guest: NO save-slot screen. The page stays and shows "waiting for the
--     host's save" / "receiving N%" / "loading"; the copy loads by itself.
--

local Online = ModRequire "Online.lua"
local DevLoopback = ModRequire "DevLoopback.lua" -- empty table without loopback.flag

local Menu = {}
Menu.screen = nil

local GAMEMODE_NAME = "Online"

-- Same device detection as upstream CoopMenu.lua (GetCurrentControl).
local function LocalControl()
	local isMouseVisible = GetConfigOptionValue { Name = "UseMouse" } or
		not GetConfigOptionValue { Name = "UseGamepadGlyphs" }
	if isMouseVisible then
		return { Device = "Keyboard", ControllerId = -1 }
	end
	return { Device = "Gamepad", ControllerId = CoopGetPlayerGamepad(1) }
end

local CloseForLoad -- defined below (guest: close the page and the main menu for the load)

-- The page's text box draws a line that the engine wraps over the line above it
-- (0.4.0: "(up to 4 players)" on top of "Hosting", the guest's player list cut
-- off). Lines are therefore wrapped here, at word boundaries, before SetText.
local WRAP_COLUMNS = 52

local function WrapText(text)
	local out = {}
	for line in (tostring(text) .. "\n"):gmatch("(.-)\n") do
		-- words are joined by one space (0.4.1 in game: a line with a double
		-- space, "1  Fake A (host) - connected", was broken by the engine too)
		local cur = ""
		for word in line:gmatch("%S+") do
			if cur == "" then
				cur = word
			elseif #cur + 1 + #word <= WRAP_COLUMNS then
				cur = cur .. " " .. word
			else
				out[#out + 1] = cur
				cur = word
			end
		end
		out[#out + 1] = cur
	end
	return table.concat(out, "\n")
end
Menu.WrapText = WrapText

local PLAYER_LINES = 4

-- One player per text box (Player1Text..Player4Text in the screen definitions).
local function SetPlayers(lines)
	local s = Menu.screen
	if not s or not s.players then return end
	local changed = false
	for i = 1, PLAYER_LINES do
		local t = WrapText(lines[i] or ""):match("^[^\n]*") -- one line each
		if s.playerTexts[i] ~= t then
			s.playerTexts[i] = t
			s.players[i]:SetText(t)
			changed = true
		end
	end
	if changed then OnlineLog("[menu] players: " .. table.concat(lines, " | ")) end
end

local function SetStatus(text)
	local s = Menu.screen
	if not s or s.lastText == text then
		return
	end
	s.lastText = text
	s.status:SetText(WrapText(text))
	OnlineLog("[menu] status: " .. text)
end

local function Proceed()
	local s = Menu.screen
	if not s or s.proceeded then
		return
	end
	s.proceeded = true
	local session = Online.Session
	local guest = session.role == "guest"
	-- Decision 12: one virtual pad slot per puppet (coop players 2..4), never the
	-- local player's pad slot.
	local localControl = LocalControl()
	local localPad = localControl.Device == "Gamepad" and tonumber(localControl.ControllerId) or -1
	local slots, busy = Online.ComputePuppetSlots(localPad)
	Online.SetPuppetSlots(slots)
	local control = { localControl }
	for coop = 2, 4 do
		control[coop] = { Device = "Gamepad", ControllerId = slots[coop] }
	end
	OnlineLog(string.format("[menu] session ready (%s, role %s): local hero uses %s%s; puppets use virtual gamepad "
		.. "slots %s/%s/%s (coop players 2/3/4)%s; %s",
		session.offlineTest and "offline test" or "connected", tostring(session.role), localControl.Device,
		localPad >= 0 and (" (pad slot " .. localPad .. ")") or "", tostring(slots[2]), tostring(slots[3]),
		tostring(slots[4]), #busy > 0 and (", connected pads seen on slot(s) " .. table.concat(busy, ",")) or "",
		guest and "guest: no save-slot screen, the host's save is used" or "opening profiles"))
	SetTempRuntimeData("Gamemode", GAMEMODE_NAME)
	SetTempRuntimeData("TN_Coop:control", control) -- read by coop/CoopControl.lua
	-- Dev switches only: from here on, choosing save slot 1 terminates the game
	-- (native dev/SlotGuard.cpp; the function returns false without dev switches).
	if OnlineDevArmSlotGuard and OnlineDevArmSlotGuard() then
		OnlineLog("[menu] dev save-slot guard armed (slot 1 must not be chosen)")
	end
	if guest then
		-- The page stays: Menu.Tick shows the transfer and the copy loads by itself.
		Online.SaveShare.GuestStart(session)
		return
	end
	if session.role == "host" then
		Online.SaveShare.HostArm(true)
	end
	-- Stop touching this page's components: the profile screen takes over and
	-- may close it.
	Menu.screen = nil
	MainMenuOpenProfiles()
end
Menu.Proceed = Proceed

-- Dev switch menutest.flag: once per process, a few seconds after the main menu
-- opened, open the Online page and press Host without any keyboard/mouse input
-- (lets an unattended test check the page and the "waiting for peer" state).
-- Never proceeds further: nobody joins.
Menu.autoTest = nil

local function AutoTestTick()
	local a = Menu.autoTest
	if not a or a.done then return end
	local t = OnlineTimeMs()
	if a.step == 0 and t >= a.at then
		a.step = 1
		a.at = t + 3000
		OnlineLog("[menu] menutest: opening the Online page")
		Menu.OpenPage("Online (menutest)")
	elseif a.step == 1 and t >= a.at then
		a.done = true
		-- With demo.flag / echo.flag the offline test is started instead, which
		-- opens the profile screen (the slot is still chosen by hand).
		if Menu.PressOfflineTest then
			OnlineLog("[menu] menutest: pressing Offline test")
			Menu.PressOfflineTest()
		else
			OnlineLog("[menu] menutest: pressing Host")
			if Menu.PressHost then Menu.PressHost() end
		end
	end
end

function Menu.Tick()
	AutoTestTick()
	if Menu.closeForLoadAt and OnlineTimeMs() >= Menu.closeForLoadAt then
		CloseForLoad()
	end
	-- Diagnostics while the game should be loading the host's save (this Lua
	-- state ends when the load starts).
	local w = Menu.watchLoad
	if w and OnlineTimeMs() < w.untilMs and OnlineTimeMs() >= w.nextMs then
		w.nextMs = OnlineTimeMs() + 1000
		local gi = OnlineGuestInfo()
		OnlineLog(string.format("[menu] waiting for the load: %s; top screen %s", tostring(gi.engine),
			type(GetTopScreenName) == "function" and tostring(GetTopScreenName()) or "?"))
	end
	if not Menu.screen then
		return
	end
	local session = Online.Session
	if session:IsConnected() then
		Proceed()
	end
	if not Menu.screen then
		return
	end
	local text
	if session.role == "guest" and Menu.screen.proceeded and session:IsConnected() then
		text = Online.SaveShare.GuestStatusText()
	else
		text = session:StatusText()
	end
	-- Decision 12: who is in the session (name, host / you, state). 0.4.1: one
	-- text box per player line (the engine drew the lines of one multi-line box
	-- over each other, docs/M1-results.md "0.4.1").
	local players = {}
	if session:PlayerCount() > 0 and not session.offlineTest then
		for line in (session:PlayersText() .. "\n"):gmatch("(.-)\n") do
			if line ~= "" then players[#players + 1] = line end
		end
	end
	SetStatus(text)
	SetPlayers(players)
end

-- Guest: the host's save was handed to the game (SaveShare.lua). The game loads
-- it only after the main menu has gone, so close this page and the main menu
-- the way the save-slot screen does (it exits MainMenuScreen after choosing).
CloseForLoad = function()
	local s = Menu.screen
	Menu.screen = nil
	Menu.closeForLoadAt = nil
	if s and s.menu then
		s.menu:ExitScreen()
	end
	if type(ExitMenu) == "function" then
		ExitMenu({ Name = "MainMenuScreen" })
	end
	OnlineLog("[menu] guest: Online page and main menu closed, the game loads the host's save")
	Menu.watchLoad = { untilMs = OnlineTimeMs() + 15000, nextMs = 0 }
end

Online.SaveShare.onLoadStarted = function()
	if not Menu.screen then
		CloseForLoad()
		return
	end
	-- Show "Loading the host's save..." for a moment, then close (Menu.Tick).
	SetStatus(Online.SaveShare.GuestStatusText())
	Menu.closeForLoadAt = OnlineTimeMs() + 400
end

function Menu.OpenPage(name)
	Online.Ticker.Install("gamemode page")
	Online.Ticker.EnableNative("gamemode page")
	local menu = CreateMenuScreen()
	menu:CreateBack(0.8)
	menu:CreateBackground("")
	menu:CreateTitleText()
	menu:SetLowerInputBlock(true)

	menu:CreateCancelButton(function()
		-- Back: drop a half-open session, forget the gamemode.
		if not Online.Session:IsConnected() then
			Online.Session:Leave("back")
		end
		SetTempRuntimeData("Gamemode", nil)
		Menu.screen = nil
		menu:ExitScreen()
	end)

	local status = CreateGUIComponentTextBox(menu)
	menu:AddReflection("mMessageText", status)
	local playerBoxes = {}
	for i = 1, PLAYER_LINES do
		playerBoxes[i] = CreateGUIComponentTextBox(menu)
		menu:AddReflection("mPlayer" .. i .. "Text", playerBoxes[i])
	end

	local cfg = Online.Config
	local hostBtn = CreateGUIComponentButton(menu)
	hostBtn:SetText(string.format("Host (UDP port %d)", cfg.Host.Port))
	Menu.PressHost = function()
		-- 0.3.1: Host while hosting / connected is a no-op (Session:Host logs it once).
		local _, ignored = Online.Session:Host(cfg.Host.Port, cfg.Host.BindAddress ~= "" and cfg.Host.BindAddress or nil)
		if not ignored then OnlineLog("[menu] Host pressed") end
		Menu.Tick()
	end
	hostBtn:AddActivationHandler(Menu.PressHost)
	menu:AddReflection("mHostButton", hostBtn)

	local joinBtn = CreateGUIComponentButton(menu)
	joinBtn:SetText(string.format("Join %s:%d", tostring(cfg.Join.Address), cfg.Join.Port))
	joinBtn:AddActivationHandler(function()
		OnlineLog("[menu] Join pressed")
		Online.Session:Join(cfg.Join.Address, cfg.Join.Port)
		Menu.Tick()
	end)
	menu:AddReflection("mJoinButton", joinBtn)

	local dev = Online.DevMode()
	Menu.PressOfflineTest = nil
	if DevLoopback.Start then
		-- Dev switch loopback.flag: the test button starts the in-process peer.
		local testBtn = CreateGUIComponentButton(menu)
		testBtn:SetText(DevLoopback.ButtonText)
		Menu.PressOfflineTest = function()
			OnlineLog("[menu] Loopback test pressed (" .. tostring(DevLoopback.role) .. ")")
			DevLoopback.Start()
			Menu.Tick()
		end
		testBtn:AddActivationHandler(Menu.PressOfflineTest)
		menu:AddReflection("mTestButton", testBtn)
		dev = dev or "loopback"
	elseif dev then
		local testBtn = CreateGUIComponentButton(menu)
		testBtn:SetText("Offline test (" .. dev .. ".flag)")
		Menu.PressOfflineTest = function()
			OnlineLog("[menu] Offline test pressed (" .. dev .. ")")
			Online.Session:StartOfflineTest()
			Menu.Tick()
		end
		testBtn:AddActivationHandler(Menu.PressOfflineTest)
		menu:AddReflection("mTestButton", testBtn)
	end

	-- Every component in the definitions file has a reflected component, so the
	-- dev variant (with TestButton) is a separate file.
	-- sgg::ScreenData::ReadXml resolves the path against Content\Game\ (Hades.log
	-- shows failed opens there). The file opens, but in M1 testing the layout was
	-- NOT applied: see docs/M1-results.md "Menu page layout".
	local defs = dev and "OnlineMenuScreenDev.sjson" or "OnlineMenuScreen.sjson"
	menu:LoadDefenitions("../Mods/HadesOnline/scripts/net/" .. defs)

	Menu.screen = { menu = menu, status = status, players = playerBoxes, playerTexts = {}, proceeded = false, lastText = nil }
	-- A session that is still connected from before (e.g. back from a run) stays;
	-- an old error is shown until the next Host/Join.
	Menu.Tick()
	OnlineLog("[menu] Online page opened (" .. tostring(name) .. "), dev switch: " .. tostring(dev))
end

MainMenuAPIAddGamemode(GAMEMODE_NAME, Menu.OpenPage)
OnlineLog("[menu] gamemode '" .. GAMEMODE_NAME .. "' registered with MainMenuAPIAddGamemode")

Online.Ticker.Add("menu", Menu.Tick)

-- Arm the unattended menu test in the Lua state that shows the main menu
-- (the first, short-lived Lua state has no OnMenuOpened; see below).
if OnlineFlag("menutest") and not OnlineUnstash("HadesOnline.menutestDone") and type(OnMenuOpened) == "function" then
	OnlineStash("HadesOnline.menutestDone", true)
	Menu.autoTest = { step = 0, at = OnlineTimeMs() + 10000 }
	OnlineLog("[menu] menutest.flag present: the Online page opens and Host is pressed in about 10 s (dev switch)")
end

-- update() is defined by Main.lua after init.lua ran: wrap it as soon as it
-- exists (Online.lua arranges that through Deferred). Re-check whenever the
-- main menu opens. OnMenuOpened itself does not exist yet when init.lua runs.
Online.Deferred.WhenDefined("main menu hook", { "OnMenuOpened" }, function()
	OnMenuOpened {
		"MainMenuScreen",
		function(triggerArgs)
			Online.Ticker.Install("main menu opened")
			Online.Ticker.EnableNative("main menu opened")
		end
	}
end)

return Menu
