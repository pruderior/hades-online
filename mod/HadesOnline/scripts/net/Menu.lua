--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Main menu: "Select gamemode" -> "Online" (HadesMainMenuAPI), a page with a
-- status line and Host / Join / Back (plus "Offline test" when the demo.flag or
-- echo.flag dev switch is present). The join address and the ports come from
-- the mod's config.lua (no text entry yet in M1).
--
-- When the session reaches Connected, we proceed like upstream's coop menu:
-- remember the gamemode and the control scheme in temp runtime data and open the
-- profile (save slot) screen. Engine player 1 = the local hero (this PC's
-- keyboard/mouse or gamepad), engine player 2 = the puppet, driven by the
-- remote player's input through the virtual gamepad slot.
--

local Online = ModRequire "Online.lua"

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

local function SetStatus(text)
	local s = Menu.screen
	if not s or s.lastText == text then
		return
	end
	s.lastText = text
	s.status:SetText(text)
	OnlineLog("[menu] status: " .. text)
end

local function Proceed()
	local s = Menu.screen
	if not s or s.proceeded then
		return
	end
	s.proceeded = true
	local slot = Online.Config.Input.VirtualSlot or 3
	local control = { LocalControl(), { Device = "Gamepad", ControllerId = slot } }
	OnlineLog(string.format("[menu] session ready (%s): local hero uses %s, puppet uses virtual gamepad slot %d; opening profiles",
		Online.Session.offlineTest and "offline test" or "connected", control[1].Device, slot))
	SetTempRuntimeData("Gamemode", GAMEMODE_NAME)
	SetTempRuntimeData("TN_Coop:control", control) -- read by coop/CoopControl.lua
	-- Dev switches only: from here on, choosing save slot 1 terminates the game
	-- (native dev/SlotGuard.cpp; the function returns false without dev switches).
	if OnlineDevArmSlotGuard and OnlineDevArmSlotGuard() then
		OnlineLog("[menu] dev save-slot guard armed (slot 1 must not be chosen)")
	end
	-- Stop touching this page's components: the profile screen takes over and
	-- may close it.
	Menu.screen = nil
	MainMenuOpenProfiles()
end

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
	if not Menu.screen then
		return
	end
	local session = Online.Session
	SetStatus(session:StatusText())
	if session:IsConnected() then
		Proceed()
	end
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

	local cfg = Online.Config
	local hostBtn = CreateGUIComponentButton(menu)
	hostBtn:SetText(string.format("Host (UDP port %d)", cfg.Host.Port))
	Menu.PressHost = function()
		OnlineLog("[menu] Host pressed")
		Online.Session:Host(cfg.Host.Port, cfg.Host.BindAddress ~= "" and cfg.Host.BindAddress or nil)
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
	if dev then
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

	Menu.screen = { menu = menu, status = status, proceeded = false, lastText = nil }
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
