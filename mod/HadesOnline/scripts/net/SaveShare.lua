--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- "The host's save is the only save" (DESIGN.md 6.1 decision 9).
--
-- Host: picks a save slot as usual. The moment the game is told to load that
-- slot, HadesOnline.dll reads the slot's save file and sends it (SaveOffer +
-- SaveChunk messages, native save/SaveTransfer.h) to every connected guest -
-- armed here when the session is Connected. A guest that joins while the host
-- already plays (any of up to 3, decision 12) gets its own copy of the newest
-- save of the host's slot (the state of the last room entry / House visit) when
-- it asks (SaveRequest); the other guests are not sent anything.
--
-- Guest: no save-slot screen. On Connected it asks for the host's save, shows
-- "waiting" / "receiving N%" / "loading" on the Online page, checks length and
-- SHA-256 natively, stores the copy in <Saved Games>\Hades\HadesOnline\Guest.sav
-- and makes the game load it. While the guest plays, the game's profile is
-- "HadesOnline\Guest": every autosave goes to that folder; this PC's own
-- Profile1..4 files and activeProfile are never written (native guard).
-- The guest keeps no progress of its own.
--
-- Loaded by Online.lua in every Lua state; state that must survive a Lua state
-- rebuild is kept in the native stash.
--

local SaveShare = {}

local SLOT = 1          -- the session's transport slot
local MAX_RETRIES = 3   -- guest: re-ask after a damaged transfer
local STASH = "HadesOnline.SaveShare"

local function log(fmt, ...)
	OnlineLog("[save] " .. string.format(fmt, ...))
end

-- Survives Lua state rebuilds (cleared when the session ends).
--   guest: phase ("waiting" | "receiving" | "loading" | "loaded" | "failed"), tries, loadedId, error
--   host:  requests = { [transport peer] = { playerId, reason, sentAtRequest, retryAt } }
local s = OnlineUnstash(STASH) or {}

local function Save()
	OnlineStash(STASH, s)
end

function SaveShare.Clear(why)
	if next(s) == nil then return end
	s = {}
	OnlineStash(STASH, nil)
	OnlineSaveReset(SLOT)
	log("save transfer state cleared (%s)", tostring(why))
end

-- Set by init.lua in the Lua state of a run (Online gamemode), where the host
-- can send its current save at any time.
SaveShare.inRun = false

---------------------------------------------------------------- guest

local function GuestFail(session, text)
	s.phase = "failed"
	s.error = text
	Save()
	log("guest: %s", text)
end

local function Request(session, reason)
	s.tries = (s.tries or 0) + 1
	Save()
	session:Send("SaveRequest", { reason = reason, try = s.tries }, true)
	log("guest: asked the host for its save (%s, try %d)", reason, s.tries)
end

-- Menu.lua, when the session is Connected and this PC is the guest. Never opens
-- the save-slot screen.
function SaveShare.GuestStart(session)
	OnlineGuestBegin()
	if s.phase == "loaded" then
		-- Back on the Online page in the same session (quit to the main menu from
		-- the host's save): continue with the copy, which has this game's latest
		-- autosave.
		log("guest: already played the host's save in this session: loading the copy again")
		SaveShare.GuestLoad(session)
		return
	end
	if s.phase == "waiting" or s.phase == "receiving" or s.phase == "loading" then
		return
	end
	s.phase = "waiting"
	s.tries = 0
	s.error = nil
	Save()
	Request(session, "connected")
end

function SaveShare.GuestLoad(session)
	s.phase = "loading"
	Save()
	local ok, err = OnlineGuestLoad()
	if not ok then
		GuestFail(session, "could not load the host's save: " .. tostring(err))
		return false
	end
	s.phase = "loaded"
	Save()
	-- The game starts loading once the main menu is gone (as after the save-slot
	-- screen: RemoteProfileScreen exits MainMenuScreen); Menu.lua closes it.
	if SaveShare.onLoadStarted then
		local okHook, hookErr = pcall(SaveShare.onLoadStarted)
		if not okHook then log("guest: closing the menus failed: %s", tostring(hookErr)) end
	end
	return true
end

local function OnTransferStatus(session, st, d)
	if st.state == "receiving" then
		if s.phase ~= "receiving" then
			s.phase = "receiving"
			s.hostLeft = nil
			Save()
		end
		s.percent = st.percent
	elseif st.state == "complete" then
		local stored, err = OnlineGuestStore(SLOT)
		if not stored then
			session:Send("SaveResult", { id = st.id, ok = false, error = "store: " .. tostring(err) }, true)
			GuestFail(session, "could not store the host's save: " .. tostring(err))
			return
		end
		session:Send("SaveResult", { id = st.id, ok = true, sha256 = st.sha256 }, true)
		s.loadedId = st.id
		if SaveShare.GuestLoad(session) then
			log("guest: loading the host's save %s (%d bytes, SHA-256 %s, EasyMode %s) from %s", tostring(st.source),
				st.size, st.sha256, tostring(st.easyMode), tostring(stored.file))
		end
	elseif st.state == "failed" then
		session:Send("SaveResult", { id = st.id, ok = false, error = st.error }, true)
		if (s.tries or 0) < MAX_RETRIES then
			s.phase = "waiting"
			s.error = st.error
			Save()
			Request(session, "the last transfer was damaged: " .. tostring(st.error))
		else
			GuestFail(session, "the host's save arrived damaged " .. tostring(s.tries) .. " times: " .. tostring(st.error))
		end
	end
end

local function GuestReceive(msgType, d, session)
	if session.role ~= "guest" or d.p ~= 1 then return end
	if s.phase == "loading" or s.phase == "loaded" then
		if msgType == "SaveOffer" then
			log("guest: ignored save offer %s from the host (this PC already plays the host's save; 0.3.0 takes it once "
				.. "per session)", tostring(d.id))
		end
		return
	end
	if SaveShare.inRun then return end -- only the main menu's Lua state loads a save
	local st, err = OnlineSaveReceive(SLOT, msgType, d)
	if not st then
		log("guest: %s rejected: %s", msgType, tostring(err))
		return
	end
	OnTransferStatus(session, st, d)
end

-- One line for the Online page while this PC is the guest.
function SaveShare.GuestStatusText()
	local p = s.phase
	if p == "receiving" then
		local st = OnlineSaveStatus(SLOT)
		return string.format("Receiving the host's save: %d%%", st and st.percent or s.percent or 0)
	elseif p == "loading" or p == "loaded" then
		return "Loading the host's save..."
	elseif p == "failed" then
		-- 0.6.0: the reason's first part only (the detail is in the log), the action on its own line
		local short = tostring(s.error):match("^(.-):%s") or tostring(s.error)
		return "Error: " .. short .. ".\nPress Back and Join again."
	end
	if s.error then
		return "The host's save arrived damaged.\nAsking the host again..."
	end
	if s.hostLeft then
		return s.hostLeft .. "\nWaiting for the host to start again..."
	end
	-- 0.4.1: one short line (the page also lists up to 4 players under it)
	return "Connected. Waiting for the host's save..."
end

-- 0.6.0: the host left its game while this guest played its save (SyncRoom). The
-- copy is done with: the next "Start game" of the host sends a new save, which this
-- PC takes like the first one (phase back to nothing; the page asks again).
function SaveShare.GuestHostLeft(text)
	s.phase = nil
	s.tries = 0
	s.error = nil
	s.loadedId = nil
	s.hostLeft = text or "The host left the game."
	Save()
	log("guest: the host left its game: the copy is closed; the next save of the host is taken again")
end

function SaveShare.GuestPhase()
	return s.phase
end

---------------------------------------------------------------- host

local function HostSendCurrent(session, peer, reason)
	local r = s.requests and s.requests[peer]
	local info, err = OnlineSaveSendCurrent(SLOT, reason, peer)
	if info then
		if s.requests then s.requests[peer] = nil end
		Save()
		log("host: sent the current save %s (%d bytes) to player %s (peer %s) only (%s)", info.source, info.size,
			tostring(r and r.playerId), tostring(peer), reason)
		return true
	end
	log("host: cannot send the current save yet: %s", tostring(err))
	return false
end

local function HostRequest(d, session, peer)
	if session.role ~= "host" or type(d.p) ~= "number" or d.p < 2 or not peer then return end
	s.requests = s.requests or {}
	s.requests[peer] = { playerId = d.p, reason = tostring(d.reason), picksAtRequest = OnlineSaveHostInfo().picks }
	Save()
	if SaveShare.inRun then
		HostSendCurrent(session, peer, "player " .. tostring(d.p) .. " asked: " .. tostring(d.reason))
	else
		log("host: player %s asked for the save (%s): it is sent when you pick a save slot", tostring(d.p),
			tostring(d.reason))
	end
end

local function HostResult(d, session)
	if session.role ~= "host" then return end
	if d.ok then
		log("host: player %s verified save transfer %s (SHA-256 %s) and loads it", tostring(d.p), tostring(d.id),
			tostring(d.sha256))
	else
		log("host: player %s could not use save transfer %s: %s", tostring(d.p), tostring(d.id), tostring(d.error))
	end
end

function SaveShare.HostArm(on)
	OnlineSaveHostArm(on and true or false, SLOT)
end

---------------------------------------------------------------- wiring

function SaveShare.Init(Online)
	Online.Handlers.SaveOffer = function(d, session) GuestReceive("SaveOffer", d, session) end
	Online.Handlers.SaveChunk = function(d, session) GuestReceive("SaveChunk", d, session) end
	Online.Handlers.SaveRequest = HostRequest
	Online.Handlers.SaveResult = HostResult
end

-- Session state changes (all Lua states).
function SaveShare.OnSessionState(session, old, new)
	-- 0.6.0: guest protection from the moment a join starts (not only once the save is
	-- asked for): an exit before the save has loaded must not write this PC's own profile
	-- files either (the engine's options write at exit left a ProfileN*.tmp behind).
	if session.role == "guest" and not session.offlineTest and not SaveShare.inRun
		and (new == "Connecting" or new == "Handshake" or new == "Connected") and type(OnlineGuestBegin) == "function" then
		OnlineGuestBegin()
	end
	if new == "Connected" and session.role == "host" then
		SaveShare.HostArm(true)
	elseif new == "Idle" or new == "Error" then
		SaveShare.HostArm(false)
		SaveShare.Clear("session " .. tostring(old) .. " -> " .. tostring(new))
		-- Leaving the session at the main menu ends the guest mode (back to this
		-- PC's own profile; nothing of the host's save is kept in use).
		if not SaveShare.inRun then OnlineGuestEnd("session " .. tostring(new)) end
	elseif new == "Lost" and session.role == "guest" then
		-- The copy stays in use until the main menu (see Online.lua); a new
		-- session starts from scratch.
		s.phase = s.phase == "loaded" and "loaded" or nil
		Save()
	end
end

-- Ticker (all Lua states): the host in a run retries a requested save every
-- 2 s (e.g. a new game whose first save does not exist yet), per guest.
function SaveShare.Tick(session)
	if session.role ~= "host" or not s.requests or next(s.requests) == nil or not session:IsConnected() then return end
	local picks = OnlineSaveHostInfo().picks
	local t = OnlineTimeMs()
	for peer, r in pairs(s.requests) do
		local p = session.peers[peer]
		if not p or p.state ~= "Connected" then
			s.requests[peer] = nil -- that guest is gone
			Save()
		elseif picks > (r.picksAtRequest or 0) then
			s.requests[peer] = nil -- a pick-time send (to every guest) happened since the request
			Save()
		elseif SaveShare.inRun and (not r.retryAt or t >= r.retryAt) then
			r.retryAt = t + 2000
			HostSendCurrent(session, peer, "player " .. tostring(r.playerId) .. " asked, retry")
		end
	end
end

return SaveShare
