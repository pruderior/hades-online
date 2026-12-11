--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Dev switch loopback.flag (deploy.ps1 -Loopback guest|host): one game plays
-- against a second session that runs inside the same process, on transport slot
-- 2 over 127.0.0.1 (two Hades cannot run on one PC). Everything goes through the
-- real ENet transport, the real messages and the real native code.
--
--   role=guest (this game is the GUEST): the in-process peer is a host that
--     answers the guest's SaveRequest with the bytes of <source> (default
--     Profile2.sav, read from disk, never written). This game receives,
--     verifies, stores the copy in HadesOnline\Guest.sav and loads it, exactly
--     as on a second PC.
--   role=host (this game is the HOST): the in-process peer is a guest that
--     receives and verifies the save the host sends when it picks a slot (it
--     does not load it).
--
-- The peer session is stashed natively and restored in every Lua state, so it
-- keeps answering heartbeats while this game loads saves. Off without the file.
--

local Online = ModRequire "Online.lua"
local Session = ModRequire "Session.lua"

local DevLoopback = {}

local flag = OnlineFlag("loopback")
if not flag then
	return DevLoopback
end

local PEER_SLOT = 2
local STASH = "HadesOnline.LoopbackPeer"
local role = flag:match("role=(%a+)") or "guest"
local port = tonumber(flag:match("port=(%d+)")) or 27018
local source = flag:match("source=([%w_%.]+)") or "Profile2.sav"
DevLoopback.role = role

local function log(fmt, ...)
	OnlineLog("[loopback] " .. string.format(fmt, ...))
end

local function OnPeerMessage(peer, msgType, d)
	if role == "guest" then
		-- the peer is the host
		if msgType == "SaveRequest" then
			-- options from the source slot's own ProfileN.sjson (a real host has them loaded)
			local info, err = OnlineSaveSendFile(PEER_SLOT, source, "loopback host: the guest asked (" .. tostring(d.reason) .. ")", true)
			if info then
				log("host peer: sent %s (%d bytes, SHA-256 %s, EasyMode %s) in %d messages", info.source, info.size, info.sha256,
					tostring(info.easyMode), info.messages)
			else
				log("host peer: cannot send %s: %s", source, tostring(err))
			end
		elseif msgType == "SaveResult" then
			log("host peer: the guest reports transfer %s ok=%s %s", tostring(d.id), tostring(d.ok), tostring(d.error or d.sha256))
		end
	else
		-- the peer is the guest
		if msgType == "SaveOffer" or msgType == "SaveChunk" then
			local st, err = OnlineSaveReceive(PEER_SLOT, msgType, d)
			if not st then
				log("guest peer: %s rejected: %s", msgType, tostring(err))
			elseif st.state == "complete" then
				log("guest peer: received and verified %s: %d bytes, SHA-256 %s, EasyMode %s (not loaded: loopback)",
					tostring(st.source), st.size, st.sha256, tostring(st.easyMode))
				peer:Send("SaveResult", { id = st.id, ok = true, sha256 = st.sha256 }, true)
			elseif st.state == "failed" then
				log("guest peer: transfer failed: %s", tostring(st.error))
				peer:Send("SaveResult", { id = st.id, ok = false, error = st.error }, true)
			end
		end
	end
end

DevLoopback.peer = Session.new {
	slot = PEER_SLOT,
	tag = role == "guest" and "loopback host" or "loopback guest",
	stashKey = STASH,
	timeouts = { PeerTimeoutMs = 0 },
	onMessage = OnPeerMessage,
	onStateChanged = function(peer, old, new)
		if role == "host" and new == "Connected" then
			peer:Send("SaveRequest", { reason = "connected" }, true)
		end
	end,
}
if DevLoopback.peer:Restore() then
	log("peer restored in this Lua state: %s", tostring(DevLoopback.peer.state))
end
Online.Ticker.Add("loopback peer", function()
	DevLoopback.peer:Tick()
end)

DevLoopback.ButtonText = role == "guest" and "Loopback: join as guest (loopback.flag)" or "Loopback: host + test guest (loopback.flag)"

function DevLoopback.Start()
	log("start: this game is the %s, in-process peer on transport slot %d, 127.0.0.1:%d, source %s", role, PEER_SLOT, port, source)
	if role == "guest" then
		DevLoopback.peer:Host(port, "127.0.0.1")
		Online.Session:Join("127.0.0.1", port)
	else
		Online.Session:Host(port, "127.0.0.1")
		DevLoopback.peer:Join("127.0.0.1", port)
	end
end

log("loopback.flag present (%s): role %s, port %d, source %s", flag, role, port, source)

return DevLoopback
