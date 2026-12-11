--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Joining through Steam (DESIGN.md 6.1 decisions 17 and 20, 0.5.0).
--
-- Join requests are collected natively (net/SteamLobby.h, they survive Lua
-- state rebuilds): an accepted invitation or "Join game" in the friends list
-- (GameLobbyJoinRequested_t / rich presence), the command line "+connect_lobby
-- <id>" (Steam started the game for it), the dev switch lobby.flag, and the
-- "friends hosting" buttons of the Online page. Here, in every Lua state:
--   * at the main menu: the Online page opens by itself and joins: enter the
--     host's lobby -> check the lobby's version data (ho_ver / ho_proto) -> if
--     they differ, leave the lobby and say who must update; else connect to the
--     lobby owner with "steam:<owner>" (Session:Join). Every failure is shown on
--     the page in words (Steam not available, lobby full, lobby gone, version
--     mismatch, host not reachable);
--   * while playing an own save: a hint on the screen ("return to the main menu
--     to join ..."); the request is handled when the main menu is shown;
--   * already in a session: the request is ignored (logged).
-- Friends' names are shown on the screen only, never logged.
--

local Online = ModRequire "Online.lua"
local Session = ModRequire "Session.lua"

local SteamJoin = {}

local MENU_SETTLE_MS = 2500  -- the main menu must have been shown this long before the page opens by itself
local LOBBY_TIMEOUT_MS = 20000
local HINT_MS = 9000

local J = nil -- the join in progress on this page: { phase = "lobby"|"session"|"error", since, text, source, friend }
SteamJoin.atMainMenu = false
SteamJoin.menuSince = 0
SteamJoin.map = nil
local hint = nil
local hintShownFor = nil

local function log(fmt, ...)
	OnlineLog("[steamjoin] " .. string.format(fmt, ...))
end

local function now() return OnlineTimeMs() end

local function SteamInfo()
	if type(OnlineSteamInfo) ~= "function" then return nil end
	local ok, si = pcall(OnlineSteamInfo)
	return ok and si or nil
end
SteamJoin.SteamInfo = SteamInfo

-- The page's words for a lobby that could not be entered.
function SteamJoin.LobbyErrorText(code, detail, steamWhy)
	-- at most two lines of <= 38 characters: the page box shows no more (details go to the log)
	code = tostring(code or "")
	if code == "steam" and steamWhy and steamWhy ~= "" then
		return "Error: no Steam on this PC.\nStart Hades from Steam; IP join works."
	end
	if code == "full" then return "Error: the host's lobby is full.\nTry again when a player has left." end
	if code == "gone" then
		return "Error: that Steam lobby is gone.\nHost stopped, or the invite is old."
	end
	if code == "not allowed" or code == "banned" or code == "limited" then
		return "Error: Steam refused the lobby entry\n(" .. code .. ")."
	end
	return "Error: could not enter the lobby\n(" .. tostring(detail ~= "" and detail or code):sub(1, 34) .. ")."
end

-- A session that a join request must not interrupt.
function SteamJoin.Busy(session)
	local S = Session.State
	if session.offlineTest then return true end
	if session.state == S.Idle or session.state == S.Error then return false end
	if session.state == S.Lost and session.role == "guest" then return false end
	return true
end

function SteamJoin.Clear()
	J = nil
end

-- lobby: decimal id string ("" = invalid id from the command line / flag)
function SteamJoin.Start(lobby, source, friendName)
	local session = Online.Session
	-- leave a finished session first, so that leaving it cannot take the new lobby with it
	if session.state ~= Session.State.Idle then session:Leave("steam join") end
	Online.RefreshName()
	J = { phase = "lobby", since = now(), source = source, friend = friendName }
	local si = SteamInfo()
	if not si or not si.available then
		J.phase, J.text = "error", SteamJoin.LobbyErrorText("steam", nil, si and si.why or "no Steam functions")
		log("join request (%s): Steam not available (%s)", tostring(source), tostring(si and si.why))
		return false
	end
	local ok, err = OnlineSteamJoinLobby(lobby or "", source)
	if not ok then
		local code = tostring(err):find("not valid", 1, true) and "gone" or "error"
		J.phase, J.text = "error", SteamJoin.LobbyErrorText(code, tostring(err))
		log("join request (%s): %s", tostring(source), tostring(err))
		return false
	end
	log("join request (%s): entering the host's lobby", tostring(source))
	return true
end

local function LobbyTick()
	if not J then return end
	local session = Online.Session
	if J.phase == "error" and session.state ~= Session.State.Idle and session.state ~= Session.State.Error then
		J = nil -- the player started something else (Host, Join, loopback)
		return
	end
	if J.phase == "lobby" then
		local si = SteamInfo()
		local lb = si and si.lobby or {}
		if lb.state == "in" then
			if lb.isOwner then
				OnlineSteamLeaveLobby("joined our own lobby")
				J.phase, J.text = "error", "Error: that is this PC's own lobby."
				return
			end
			local why = Session.CheckLobbyVersion({ ver = lb.ver, proto = lb.proto }, session.info)
			if why then
				OnlineSteamLeaveLobby("version mismatch")
				J.phase, J.text = "error", why
				log("lobby version data ho_ver=%s ho_proto=%s, this PC %s/%s: not connecting, lobby left", tostring(lb.ver),
					tostring(lb.proto), tostring(session.info.mod), tostring(session.info.protocol))
				return
			end
			log("lobby version data matches (ho_ver %s, ho_proto %s): connecting to the lobby owner through Steam",
				tostring(lb.ver), tostring(lb.proto))
			J.phase = "session"
			session:Join("steam:" .. tostring(lb.owner))
		elseif lb.state == "failed" then
			J.phase, J.text = "error", SteamJoin.LobbyErrorText(lb.errorCode, lb.error, si and si.why)
			log("could not enter the lobby: %s", tostring(lb.error))
		elseif now() - J.since > LOBBY_TIMEOUT_MS then
			OnlineSteamLeaveLobby("no answer")
			J.phase, J.text = "error", "Error: Steam did not answer in time.\nTry again."
			log("lobby request timed out (state %s)", tostring(lb.state))
		end
	elseif J.phase == "session" then
		local S = Session.State
		if session.state == S.Connected or session.state == S.Error or session.state == S.Idle or session.state == S.Lost then
			J = nil -- the session's own texts from here on
		end
	end
end

function SteamJoin.Phase() return J and J.phase or nil end

-- Page text while a Steam join is under way or failed before the session (nil = none).
function SteamJoin.StatusText()
	if not J then return nil end
	if J.phase == "lobby" then return "Joining the host's Steam lobby..." end
	if J.phase == "error" then return J.text end
	return nil
end

---------------------------------------------------------------- hint in an own save

local function HideHint()
	if hint and hint.id then pcall(Destroy, { Id = hint.id }) end
	hint = nil
end

local function ShowHint(p)
	if type(CreateScreenObstacle) ~= "function" or type(CreateTextBox) ~= "function" then return end
	HideHint()
	local who = (p["friend"] and p["friend"] ~= "") and (p["friend"] .. "'s") or "the host's"
	local ok, err = pcall(function()
		local id = CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_UI", X = ScreenCenterX or 960, Y = 150 })
		CreateTextBox({ Id = id, Text = "Hades Online: return to the main menu to join " .. who .. " game.",
			FontSize = 26, Font = "AlegreyaSansSCBold", Color = { 1, 0.85, 0.55, 1 }, ShadowColor = { 0, 0, 0, 1 },
			ShadowOffset = { 0, 2 }, ShadowBlur = 0, OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 },
			Justification = "Center" })
		hint = { id = id, untilMs = now() + HINT_MS }
	end)
	if ok then
		log("join request (%s) while playing an own save: on-screen hint shown; it is handled at the main menu",
			tostring(p.source))
	else
		log("could not show the hint: %s", tostring(err))
	end
end

---------------------------------------------------------------- pending requests

local function PendingTick()
	if type(OnlineSteamPendingJoin) ~= "function" then return end
	local p = OnlineSteamPendingJoin()
	if not p then
		if hint then HideHint() end
		return
	end
	local session = Online.Session
	if SteamJoin.Busy(session) then
		OnlineSteamTakePendingJoin()
		log("join request (%s) ignored: already in a session (%s, %s)", tostring(p.source), tostring(session.state),
			tostring(session.role))
		return
	end
	if SteamJoin.atMainMenu then
		if now() - SteamJoin.menuSince < MENU_SETTLE_MS then return end
		OnlineSteamTakePendingJoin()
		HideHint()
		if not (SteamJoin.Menu and SteamJoin.Menu.screen) then
			log("join request (%s) at the main menu: opening the Online page", tostring(p.source))
			SteamJoin.Menu.OpenPage("Steam join (" .. tostring(p.source) .. ")")
		end
		SteamJoin.Start(p.lobby, p.source, p["friend"])
		if SteamJoin.Menu.Tick then SteamJoin.Menu.Tick() end
		return
	end
	if SteamJoin.map then
		local key = tostring(p.source) .. ":" .. tostring(p.lobby) .. ":" .. tostring(SteamJoin.map)
		if hintShownFor ~= key then
			hintShownFor = key
			ShowHint(p)
		end
	end
	if hint and now() > hint.untilMs then HideHint() end
end

function SteamJoin.Tick()
	local ok, err = pcall(PendingTick)
	if not ok then log("pending join: %s", tostring(err)) end
	ok, err = pcall(LobbyTick)
	if not ok then log("lobby join: %s", tostring(err)) end
end

function SteamJoin.Init(Menu)
	SteamJoin.Menu = Menu
	Online.Ticker.Add("steam join", SteamJoin.Tick)
	Online.Deferred.WhenDefined("steam join: main menu", { "OnMenuOpened" }, function()
		OnMenuOpened {
			"MainMenuScreen",
			function(triggerArgs)
				SteamJoin.atMainMenu = true
				SteamJoin.menuSince = now()
				SteamJoin.map = nil
			end
		}
	end)
	Online.Deferred.WhenDefined("steam join: map", { "OnAnyLoad" }, function()
		OnAnyLoad {
			function(triggerArgs)
				SteamJoin.atMainMenu = false
				SteamJoin.map = triggerArgs and triggerArgs.name or "?"
				hint = nil -- obstacles of the previous map are gone
			end
		}
	end)
end

return SteamJoin
