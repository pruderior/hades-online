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
local SteamJoin = ModRequire "SteamJoin.lua"
local Session = ModRequire "Session.lua"
local Settings = ModRequire "Settings.lua" -- 0.6.6: multiplayer settings (right column of the page)

local Menu = {}
Menu.screen = nil

local GAMEMODE_NAME = "Online"

-- M2 stage 0 (S5): a second game on this PC is a guest-only dev instance.
function Menu.GuestOnly()
	return type(OnlineInstance) == "function" and OnlineInstance() >= 2
end

-- Same device detection as upstream CoopMenu.lua (GetCurrentControl).
local function LocalControl()
	local isMouseVisible = GetConfigOptionValue { Name = "UseMouse" } or
		not GetConfigOptionValue { Name = "UseGamepadGlyphs" }
	-- 0.6.6: the local player keeps its gamepad in keyboard/mouse mode too (before: ControllerId -1, the
	-- pad did nothing for the whole session); the game swaps between the two as in single player
	-- (AllowControlHotSwap, CoopControl). The puppets' virtual pads never use this slot.
	local pad = tonumber(CoopGetPlayerGamepad(1)) or 0
	if pad < 0 or pad > 3 then pad = 0 end
	if isMouseVisible then
		return { Device = "Keyboard", ControllerId = pad, HotSwap = true }
	end
	return { Device = "Gamepad", ControllerId = pad, HotSwap = true }
end

local CloseForLoad -- defined below (guest: close the page and the main menu for the load)

-- The page's text box draws a line that the engine wraps over the line above it
-- (0.4.0: "(up to 4 players)" on top of "Hosting", the guest's player list cut
-- off). Lines are therefore wrapped here, at word boundaries, before SetText.
local WRAP_COLUMNS = 38 -- 0.5.0: the page box wraps Latin text after about 40 characters (less in the Chinese UI)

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
	-- 0.6.0: one text box per line (a box with three or more lines drew its lines over each other)
	local lines = {}
	for line in (Menu.FitStatus(text) .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
	for i, box in ipairs(s.statusLines) do box:SetText(lines[i] or "") end
	OnlineLog("[menu] status: " .. text)
end

-- 0.6.0: the status has STATUS_LINES text boxes above the player list (a longer text
-- was drawn over the players and the buttons). Longer texts are cut
-- with "..." (the whole text is in HadesOnline.log).
local STATUS_LINES = 4
Menu.STATUS_LINES = STATUS_LINES

function Menu.FitStatus(text)
	local lines = {}
	for line in (WrapText(text) .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
	if #lines > STATUS_LINES then
		local last = lines[STATUS_LINES]
		if #last > WRAP_COLUMNS - 3 then last = last:sub(1, WRAP_COLUMNS - 3):gsub("[\128-\191]+$", ""):gsub("[\192-\255]$", "") end
		lines[STATUS_LINES] = last .. "..."
		for i = #lines, STATUS_LINES + 1, -1 do lines[i] = nil end
	end
	return table.concat(lines, "\n")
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
	local localPad = tonumber(localControl.ControllerId) or -1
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
	-- DEV (autoslot.flag "2"): load that slot without the save-slot screen (no click, no window in front)
	local auto = type(OnlineFlag) == "function" and OnlineFlag("autoslot") or nil
	if auto and type(OnlineDevLoadProfile) == "function" then
		local slot = tonumber(auto:match("%d")) or 2
		local ok, err = OnlineDevLoadProfile(slot)
		OnlineLog("[menu] DEV autoslot: slot " .. slot .. ": " .. (ok and "the game loads it" or tostring(err)))
		if ok then
			if s.menu then pcall(function() s.menu:ExitScreen() end) end
			if type(ExitMenu) == "function" then ExitMenu({ Name = "MainMenuScreen" }) end
			return
		end
	end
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
	elseif a.step == 2 and t >= a.at then
		a.done = true
		OnlineLog("[menu] menutest: pressing Start game (session " .. tostring(Online.Session.state) .. ")")
		if Menu.PressStart then Menu.PressStart() end
	elseif a.step == 1 and t >= a.at then
		a.done = true
		-- 0.5.0: menutest.flag "start=<s>": press Start game that many seconds later
		if a.startS then
			a.done = false
			a.step = 2
			a.at = t + a.startS * 1000
		end
		-- With demo.flag / echo.flag the offline test is started instead, which
		-- opens the profile screen (the slot is still chosen by hand).
		if Menu.PressOfflineTest then
			OnlineLog("[menu] menutest: pressing Offline test")
			Menu.PressOfflineTest()
		elseif a.join then
			-- M2 stage 0: menutest.2.flag "join" (a second game on this PC joins 127.0.0.1)
			OnlineLog("[menu] menutest: pressing Join")
			if Menu.PressJoinIp then Menu.PressJoinIp() end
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
	-- 0.6.11: only a guest goes on by itself once connected (to the host's save). The host stays on this page
	-- until it presses "Start game": before, the first guest's arrival started the host's game, and the others
	-- had to join a game already running.
	if session:IsConnected() and session.role == "guest" then
		Proceed()
	end
	if not Menu.screen then
		return
	end
	local text
	if session.role == "guest" and Menu.screen.proceeded and session:IsConnected() then
		text = Online.SaveShare.GuestStatusText()
	else
		text = SteamJoin.StatusText() or Menu.HostText(session) or session:StatusText()
	end
	Menu.UpdateButtons(session)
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

---------------------------------------------------------------- 0.5.0 page state

local FRIEND_BUTTONS = 3

-- "host": this PC hosts (Hosting / Handshake / Connected); "guest": a guest
-- session or a Steam join is under way (or the offline test); "idle": neither.
function Menu.Mode(s)
	local S = Session.State
	if s.offlineTest then return "guest" end
	if s.role == "host" and (s.state == S.Hosting or s.state == S.Handshake or s.state == S.Connected) then
		return "host"
	end
	if s.role == "guest" and (s.state == S.Connecting or s.state == S.Handshake or s.state == S.Connected) then
		return "guest"
	end
	local ph = SteamJoin.Phase()
	if ph == "lobby" or ph == "session" then return "guest" end
	return "idle"
end

-- Host: the Steam lobby for friends (asynchronous; the page shows its state).
function Menu.CreateLobby()
	local si = SteamJoin.SteamInfo()
	if not si or not si.available then
		OnlineLog("[menu] no Steam lobby: Steam not available (" .. tostring(si and si.why) .. "); IP join only")
		return
	end
	local ok, err = OnlineSteamCreateLobby(Session.PROTOCOL_VERSION)
	if not ok then
		Menu.notice, Menu.noticeUntil = "Steam lobby: " .. tostring(err), OnlineTimeMs() + 8000
		OnlineLog("[menu] Steam lobby not created: " .. tostring(err))
	end
end

-- Host page with Steam: line 1 from the session, line 2 the lobby.
function Menu.HostText(s)
	if Menu.Mode(s) ~= "host" then return nil end
	local si = SteamJoin.SteamInfo()
	if not si or not si.available then return nil end
	local ti = OnlineTransportInfo(s.slot)
	if not (ti and ti.steam and ti.steam.hosting) then return nil end
	local first = s:StatusText():match("^[^\n]*")
	local lb = si.lobby or {}
	local line
	if Menu.notice and OnlineTimeMs() < (Menu.noticeUntil or 0) then
		line = Menu.notice
	elseif lb.state == "creating" then
		line = "Creating the Steam lobby..."
	elseif lb.state == "in" and lb.isOwner then
		line = string.format("Steam lobby ready (IP: UDP %s).", tostring(s.port))
	elseif lb.state == "failed" then
		line = "Steam lobby failed; IP: UDP " .. tostring(s.port) .. "."
	else
		line = s:HostReachText()
	end
	local text = first .. "\n" .. line
	if s.lastRefusal then
		text = text .. " A player was refused: " .. Session.RefusalText(s.lastRefusal, s.info)
	end
	return text
end

local function SetButton(sc, key, btn, text)
	if sc.btnTexts[key] == text then return false end
	sc.btnTexts[key] = text
	btn:SetText(text)
	return true
end

function Menu.UpdateButtons(s)
	local sc = Menu.screen
	if not sc or not sc.hostBtn then return end
	local mode = Menu.Mode(s)
	local si = SteamJoin.SteamInfo()
	local steam = si and si.available
	local cfg = Online.Config
	local h, j
	if mode == "host" then
		local lb = si and si.lobby or {}
		h = (steam and lb.state == "in") and "Invite friends"
			or (steam and lb.state == "creating") and "Invite friends (lobby not ready)" or "Invite friends (no Steam lobby)"
		j = "Start game"
	elseif mode == "guest" then
		h, j = "", ""
	else
		h = steam and "Host (Steam + IP)" or string.format("Host (IP, UDP %d)", cfg.Host.Port)
		j = string.format("Join %s:%d (IP)", tostring(cfg.Join.Address), cfg.Join.Port)
		-- M2 stage 0: a second game on this PC (multiinstance.flag) is guest-only.
		if Menu.GuestOnly() then h = "" end
	end
	local changed = SetButton(sc, "host", sc.hostBtn, h)
	changed = SetButton(sc, "join", sc.joinBtn, j) or changed
	if changed then OnlineLog(string.format("[menu] buttons: '%s' / '%s' (%s)", h, j, mode)) end
	-- 0.6.6: the multiplayer settings; a connected guest sees the host's rules (and cannot change them)
	if sc.settingBtns then
		local guest = s.role == "guest" and s:IsConnected()
		for i, key in ipairs(Settings.ORDER) do
			local b = sc.settingBtns[i]
			if b then
				local text = Settings.Label(key)
				if guest and Settings.IsShared(key) then text = text .. " (host)" end
				SetButton(sc, "set" .. i, b, text)
			end
		end
		if sc.settingsTitle and not sc.settingsTitleSet then
			sc.settingsTitleSet = true
			sc.settingsTitle:SetText("Multiplayer settings")
		end
	end
	local list = {}
	if mode == "idle" and steam and type(OnlineSteamFriendsHosting) == "function" then
		if OnlineTimeMs() - (sc.friendsAt or 0) > 1000 then
			sc.friendsAt = OnlineTimeMs()
			sc.friends = OnlineSteamFriendsHosting() or {}
		end
		list = sc.friends
	else
		sc.friends = {}
	end
	local shown = 0
	for i = 1, FRIEND_BUTTONS do
		local f = list[i]
		local text = ""
		if f then
			shown = shown + 1
			text = "Join " .. tostring(f.name) .. "'s game" .. (f.ver ~= tostring(s.info.mod) and (" (" .. tostring(f.ver) .. ")") or "")
		end
		SetButton(sc, "f" .. i, sc.friendBtns[i], text)
	end
	if sc.friendsShown ~= shown then
		sc.friendsShown = shown
		OnlineLog("[menu] friends-hosting buttons: " .. shown .. " (names not logged)")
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
		-- Back: leave the session, whatever its state (0.5.0: also "Hosting (0
		-- guests)", which leaves the Steam lobby), forget the gamemode.
		-- 0.5.1: also when Connected. A guest waiting for the host's save (or
		-- looking at a save-transfer error that says "Press Back and Join again")
		-- stayed connected after Back and asked for the save again (two-PC test).
		if Online.Session.state ~= "Idle" then
			Online.Session:Leave("back")
		end
		SteamJoin.Clear()
		SetTempRuntimeData("Gamemode", nil)
		Menu.screen = nil
		menu:ExitScreen()
	end)

	local status = CreateGUIComponentTextBox(menu)
	menu:AddReflection("mMessageText", status)
	local statusLines = { status }
	for i = 2, STATUS_LINES do
		statusLines[i] = CreateGUIComponentTextBox(menu)
		menu:AddReflection("mMessage" .. i .. "Text", statusLines[i])
	end
	local playerBoxes = {}
	for i = 1, PLAYER_LINES do
		playerBoxes[i] = CreateGUIComponentTextBox(menu)
		menu:AddReflection("mPlayer" .. i .. "Text", playerBoxes[i])
	end

	-- 0.5.0: the first two buttons change with the state (UpdateButtons):
	--   no session: "Host (Steam + IP)" / "Join <address> (IP)"
	--   hosting:    "Invite friends"    / "Start game"
	--   guest:      (empty)             / (empty)
	local cfg = Online.Config
	local hostBtn = CreateGUIComponentButton(menu)
	Menu.PressHost = function()
		if Menu.GuestOnly() then
			OnlineLog("[menu] Host pressed on game instance " .. tostring(OnlineInstance()) .. ": ignored (guest-only)")
			return
		end
		-- 0.3.1: Host while hosting / connected is a no-op (Session:Host logs it once).
		SteamJoin.Clear()
		Online.RefreshName()
		local _, ignored = Online.Session:Host(cfg.Host.Port, cfg.Host.BindAddress ~= "" and cfg.Host.BindAddress or nil)
		if not ignored then
			OnlineLog("[menu] Host pressed")
			if Online.Session.state == Session.State.Hosting then Menu.CreateLobby() end
		end
		Menu.Tick()
	end
	Menu.PressInvite = function()
		local ok, err = OnlineSteamInvite()
		OnlineLog("[menu] Invite friends pressed: " .. (ok and "Steam invite dialog opened" or tostring(err)))
		Menu.notice = not ok and ("Invite: " .. tostring(err)) or nil
		Menu.Tick()
	end
	hostBtn:AddActivationHandler(function()
		if Menu.Mode(Online.Session) == "host" then Menu.PressInvite() elseif Menu.Mode(Online.Session) == "idle" then
			Menu.PressHost() end
	end)
	menu:AddReflection("mHostButton", hostBtn)

	local joinBtn = CreateGUIComponentButton(menu)
	Menu.PressJoinIp = function()
		OnlineLog("[menu] Join pressed")
		SteamJoin.Clear()
		Online.RefreshName()
		Online.Session:Join(cfg.Join.Address, cfg.Join.Port)
		Menu.Tick()
	end
	Menu.PressStart = function()
		local s = Online.Session
		if s.role ~= "host" or Menu.Mode(s) ~= "host" then return end
		OnlineLog(string.format("[menu] Start game pressed (%s, %d guest(s))", tostring(s.state),
			Session.CountConnectedGuests(s)))
		Proceed()
	end
	joinBtn:AddActivationHandler(function()
		local mode = Menu.Mode(Online.Session)
		if mode == "host" then Menu.PressStart() elseif mode == "idle" then Menu.PressJoinIp() end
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

	-- 0.5.0: friends who host Hades Online right now (Steam friends list, no
	-- overlay needed): one button each, up to 3.
	local friendBtns = {}
	for i = 1, FRIEND_BUTTONS do
		local b = CreateGUIComponentButton(menu)
		b:AddActivationHandler(function()
			local f = Menu.screen and Menu.screen.friends and Menu.screen.friends[i]
			if not f or Menu.Mode(Online.Session) ~= "idle" then return end
			OnlineLog("[menu] friends-hosting button " .. i .. " pressed")
			SteamJoin.Start(f.lobby, "friends list", f.name)
			Menu.Tick()
		end)
		menu:AddReflection("mFriend" .. i .. "Button", b)
		friendBtns[i] = b
	end

	-- 0.6.6: the multiplayer settings (Settings.lua): each button cycles its value
	local settingsTitle = CreateGUIComponentTextBox(menu)
	menu:AddReflection("mSettingsTitleText", settingsTitle)
	local settingBtns = {}
	for i, key in ipairs(Settings.ORDER) do
		local b = CreateGUIComponentButton(menu)
		b:AddActivationHandler(function()
			local s = Online.Session
			if Settings.IsShared(key) and s.role == "guest" and s:IsConnected() then
				OnlineLog("[menu] setting " .. key .. " pressed on a guest: the host's rule")
				return
			end
			local v = Settings.Cycle(key)
			OnlineLog("[menu] setting " .. key .. " -> " .. tostring(v))
			Menu.Tick()
		end)
		menu:AddReflection("mSetting" .. i .. "Button", b)
		settingBtns[i] = b
	end
	Settings.Load()

	-- Every component in the definitions file has a reflected component, so the
	-- dev variant (with TestButton) is a separate file.
	-- sgg::ScreenData::ReadXml resolves the path against Content\Game\ (Hades.log
	-- shows failed opens there).
	local defs = dev and "OnlineMenuScreenDev.sjson" or "OnlineMenuScreen.sjson"
	menu:LoadDefenitions("../Mods/HadesOnline/scripts/net/" .. defs)

	Menu.screen = { menu = menu, status = status, statusLines = statusLines, players = playerBoxes, playerTexts = {}, proceeded = false, lastText = nil,
		hostBtn = hostBtn, joinBtn = joinBtn, friendBtns = friendBtns, btnTexts = {}, friends = {}, friendsAt = 0,
		settingBtns = settingBtns, settingsTitle = settingsTitle }
	Menu.notice = nil
	-- A session that is still connected from before (e.g. back from a run) stays;
	-- an old error is shown until the next Host/Join.
	Menu.Tick()
	OnlineLog("[menu] Online page opened (" .. tostring(name) .. "), dev switch: " .. tostring(dev))
end

-- 0.6.7: the multiplayer settings during a game: the ESC menu's "Multiplayer settings" button (native,
-- native/src/menu/PauseMenuButton.cpp) calls OnlinePauseMenuSettings while OnlinePauseMenuEnabled is true (an online session).
-- A guest sees the host's rules; it can change only its own damage meter.
function Menu.OpenSettingsPage()
	if Menu.settingsPage then return end
	local menu = CreateMenuScreen()
	menu:CreateBack(0.8)
	menu:CreateBackground("")
	menu:CreateTitleText()
	menu:SetLowerInputBlock(true)
	local page = { menu = menu, btns = {}, texts = {} }
	local function Refresh()
		local s = Online.Session
		local guest = s.role == "guest" and s:IsConnected()
		for i, key in ipairs(Settings.ORDER) do
			local text = Settings.Label(key)
			if guest and Settings.IsShared(key) then text = text .. " (host)" end
			if page.texts[i] ~= text and page.btns[i] then
				page.texts[i] = text
				page.btns[i]:SetText(text)
			end
		end
	end
	menu:CreateCancelButton(function()
		Menu.settingsPage = nil
		menu:ExitScreen()
	end)
	local title = CreateGUIComponentTextBox(menu)
	menu:AddReflection("mSettingsTitleText", title)
	for i, key in ipairs(Settings.ORDER) do
		local b = CreateGUIComponentButton(menu)
		b:AddActivationHandler(function()
			local s = Online.Session
			if Settings.IsShared(key) and s.role == "guest" and s:IsConnected() then return end
			local v = Settings.Cycle(key)
			OnlineLog("[menu] in-game setting " .. key .. " -> " .. tostring(v))
			Refresh()
		end)
		menu:AddReflection("mSetting" .. i .. "Button", b)
		page.btns[i] = b
	end
	menu:LoadDefenitions("../Mods/HadesOnline/scripts/net/OnlineSettingsScreen.sjson")
	title:SetText("Multiplayer settings")
	Menu.settingsPage = page
	Refresh()
	OnlineLog("[menu] in-game multiplayer settings opened")
end

-- 0.6.7: in a game the settings are a plain game Lua screen (as the game's SeedControlScreen): a MainMenuAPI
-- menu screen (Menu.OpenSettingsPage) opened over the pause menu crashed the engine.
local function GameSettingLabel(key)
	local s = Online.Session
	local text = Settings.Label(key)
	if s.role == "guest" and s:IsConnected() and Settings.IsShared(key) then text = text .. " (host)" end
	return text
end

function HadesOnlineSettingPress(screen, button)
	local key = button and button.SettingKey
	if not key then return end
	local s = Online.Session
	if Settings.IsShared(key) and s.role == "guest" and s:IsConnected() then return end
	local v = Settings.Cycle(key)
	OnlineLog("[menu] in-game setting " .. key .. " -> " .. tostring(v))
	pcall(ModifyTextBox, { Id = button.Id, Text = GameSettingLabel(key), AutoSetDataProperties = false })
end

function HadesOnlineInvitePress(screen, button)
	local ok, err = OnlineSteamInvite()
	OnlineLog("[menu] in-game Invite Steam friends pressed: " .. (ok and "Steam invite dialog opened" or tostring(err)))
end

function HadesOnlineSettingsClose(screen, button)
	DisableShopGamepadCursor()
	PlaySound({ Name = "/SFX/Menu Sounds/FatedListClose" })
	CloseScreen(GetAllIds(screen.Components), 0.1)
	UnfreezePlayerUnit()
	screen.KeepOpen = false
	OnScreenClosed({ Flag = screen.Name })
	Menu.gameSettings = nil
	OnlineLog("[menu] in-game multiplayer settings closed")
end

function Menu.OpenGameSettings()
	if Menu.gameSettings then return end
	local screen = { Name = "HadesOnlineSettings", Components = {} }
	Menu.gameSettings = screen
	local c = screen.Components
	OnScreenOpened({ Flag = screen.Name, PersistCombatUI = true })
	FreezePlayerUnit()
	EnableShopGamepadCursor()
	c.ShopBackgroundDim = CreateScreenComponent({ Name = "rectangle01", Group = "Combat_Menu" })
	c.ShopBackground = CreateScreenComponent({ Name = "rectangle01", Group = "Combat_Menu" })
	SetAnimation({ DestinationId = c.ShopBackground.Id, Name = "QuestLogBackground_In", OffsetY = 30 })
	SetScale({ Id = c.ShopBackgroundDim.Id, Fraction = 4 })
	SetColor({ Id = c.ShopBackgroundDim.Id, Color = { 0.090, 0.055, 0.157, 0.8 } })
	PlaySound({ Name = "/SFX/Menu Sounds/FatedListOpen" })
	CreateTextBox({ Id = c.ShopBackground.Id, Text = "Multiplayer settings", FontSize = 34, OffsetX = 0, OffsetY = -400,
		Color = Color.White, Font = "SpectralSCLightTitling", ShadowBlur = 0, ShadowColor = { 0, 0, 0, 1 },
		ShadowOffset = { 0, 2 }, Justification = "Center" })
	for i, key in ipairs(Settings.ORDER) do
		local b = CreateScreenComponent({ Name = "ButtonDefault", Scale = 1.0, Group = "Combat_Menu", X = 960, Y = 250 + i * 72 }) -- 0.6.21: 9 settings
		SetScaleX({ Id = b.Id, Fraction = 2.2 })
		b.OnPressedFunctionName = "HadesOnlineSettingPress"
		b.SettingKey = key
		c["Setting" .. i] = b
		CreateTextBox({ Id = b.Id, Text = GameSettingLabel(key), OffsetX = 0, OffsetY = 0, FontSize = 22, Color = Color.White,
			Font = "AlegreyaSansSCRegular", ShadowBlur = 0, ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 },
			Justification = "Center", DataProperties = { OpacityWithOwner = true } })
	end
	-- 0.6.11: the host can invite more Steam friends during the game (before, "Invite friends" was only on the
	-- Online page, before the game started: a friend not invited then had no way in)
	local s = Online.Session
	local ti = type(OnlineSteamInfo) == "function" and OnlineSteamInfo() or nil
	local lb = type(ti) == "table" and type(ti.lobby) == "table" and ti.lobby or nil
	if s.role == "host" and type(OnlineSteamInvite) == "function" and lb and lb.isOwner and lb.id ~= "" and lb.id ~= "0" then
		local b = CreateScreenComponent({ Name = "ButtonDefault", Scale = 1.0, Group = "Combat_Menu", X = 960,
			Y = 250 })
		SetScaleX({ Id = b.Id, Fraction = 2.2 })
		b.OnPressedFunctionName = "HadesOnlineInvitePress"
		c.InviteButton = b
		CreateTextBox({ Id = b.Id, Text = "Invite Steam friends", OffsetX = 0, OffsetY = 0, FontSize = 22, Color = Color.White,
			Font = "AlegreyaSansSCRegular", ShadowBlur = 0, ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 },
			Justification = "Center", DataProperties = { OpacityWithOwner = true } })
	end
	c.CloseButton = CreateScreenComponent({ Name = "ButtonClose", Scale = 0.7, Group = "Combat_Menu" })
	Attach({ Id = c.CloseButton.Id, DestinationId = c.ShopBackground.Id, OffsetX = -6, OffsetY = 456 })
	c.CloseButton.OnPressedFunctionName = "HadesOnlineSettingsClose"
	c.CloseButton.ControlHotkey = "Cancel"
	screen.KeepOpen = true
	OnlineLog("[menu] in-game multiplayer settings opened")
	HandleScreenInput(screen)
end

function OnlinePauseMenuSettings()
	-- the native button closed the pause menu first; the screen waits for input in its own thread
	thread(function()
		wait(0.25)
		local ok, err = pcall(Menu.OpenGameSettings)
		if not ok then
			Menu.gameSettings = nil
			OnlineLog("[menu] in-game multiplayer settings failed: " .. tostring(err))
		end
	end)
end

MainMenuAPIAddGamemode(GAMEMODE_NAME, Menu.OpenPage)
OnlineLog("[menu] gamemode '" .. GAMEMODE_NAME .. "' registered with MainMenuAPIAddGamemode")

Online.Ticker.Add("menu", Menu.Tick)
-- 0.6.6: the host's rules reach a guest already at the Online page
Online.Handlers.Settings = Settings.OnMessage
Online.Ticker.Add("settings", Settings.Tick)
SteamJoin.Init(Menu)

-- Arm the unattended menu test in the Lua state that shows the main menu
-- (the first, short-lived Lua state has no OnMenuOpened; see below).
if OnlineFlag("menutest") and not OnlineUnstash("HadesOnline.menutestDone") and type(OnMenuOpened) == "function" then
	OnlineStash("HadesOnline.menutestDone", true)
	local mt = OnlineFlag("menutest") or ""
	Menu.autoTest = { step = 0, at = OnlineTimeMs() + 10000, startS = tonumber(mt:match("start=(%d+)")),
		join = mt:match("^join") ~= nil }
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
			-- 0.6.0: a guest whose host left came back here (SyncRoom.HostGone): open
			-- the Online page by itself once the main menu has settled.
			if OnlineUnstash("HadesOnline.HostGone") then
				Menu.hostGoneOpenAt = OnlineTimeMs() + 1500
			end
		end
	}
end)

-- 0.6.0: see above (ticker; also runs at the main menu through the native tick)
Online.Ticker.Add("menu: host gone", function()
	if not Menu.hostGoneOpenAt or OnlineTimeMs() < Menu.hostGoneOpenAt then return end
	Menu.hostGoneOpenAt = nil
	local hg = OnlineUnstash("HadesOnline.HostGone")
	OnlineStash("HadesOnline.HostGone", nil)
	OnlineLog(string.format("[menu] back at the main menu after '%s' (%s); session %s: opening the Online page",
		tostring(hg and hg.text), tostring(hg and hg.why), tostring(Online.Session.state)))
	if not Menu.screen then Menu.OpenPage("the host left") end
	-- dev (devdown.flag "rejoin=1", one-PC tests): join the same host again by itself
	local dd = OnlineFlag("devdown")
	if dd and dd:find("rejoin=1") then
		Menu.devRejoinAt = OnlineTimeMs() + 4000
		-- 0.6.8: again every 10 s while not connected (a host whose game is starting again), for 5 min
		Menu.devRejoinUntil = OnlineTimeMs() + 300000
		-- (a game in the background pauses at the menu: kept running while it tries)
		Online.devKeepRunning = true
		if type(OnlineBackgroundRun) == "function" then OnlineBackgroundRun(true, "dev rejoin") end
		OnlineLog("[menu] dev rejoin=1: Join in 4 s")
	end
end)

Online.Ticker.Add("menu: dev rejoin", function()
	if not Menu.devRejoinAt or OnlineTimeMs() < Menu.devRejoinAt then return end
	Menu.devRejoinAt = nil
	if Menu.screen and Menu.PressJoinIp and Menu.Mode(Online.Session) == "idle" then
		OnlineLog("[menu] dev rejoin=1: pressing Join")
		Menu.PressJoinIp()
	end
	if Menu.devRejoinUntil and OnlineTimeMs() < Menu.devRejoinUntil and not Online.Session:IsConnected() then
		Menu.devRejoinAt = OnlineTimeMs() + 10000
		if type(OnlineBackgroundRun) == "function" then OnlineBackgroundRun(true, "dev rejoin") end
	else
		Online.devKeepRunning = false
	end
end)

-- Dev switch steamtest.flag: the one-PC Steam self-test at the main menu.
ModRequire "SteamSelfTest.lua"

return Menu
