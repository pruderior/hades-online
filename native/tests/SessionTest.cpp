// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Session handshake between two in-process transports, running the mod's own
// scripts/net/Session.lua: success, app messages, heartbeat RTT, restore after a
// Lua state is recreated, peer loss, version mismatch (incl. 0.2.0 vs 0.2.1),
// handshake timeout, connect timeout; decision 8: peer stall / timeout, own
// main-loop pause, late Hello, and the Loadout message in every Lua state
// (scripts/net/Online.lua with a ModRequire stand-in).
#include <windows.h>

#include <lua.hpp>

#include <string>

#include "Log.h"
#include "TestUtil.h"
#include "lua/LuaBindings.h"

using ho::test::Check;

namespace {

lua_State *NewStateWithSession(const std::string &path) {
    lua_State *L = luaL_newstate();
    luaL_openlibs(L);
    ho::lua::Register(L);
    if (luaL_loadfile(L, path.c_str()) != LUA_OK || lua_pcall(L, 0, 1, 0) != LUA_OK) {
        Check(false, std::string("cannot load Session.lua: ") + lua_tostring(L, -1));
        lua_close(L);
        return nullptr;
    }
    lua_setglobal(L, "Session");
    return L;
}

// Runs a chunk; the chunk returns (ok, message). Every message line is logged.
bool RunChunk(lua_State *L, const char *name, const char *code) {
    if (luaL_loadbuffer(L, code, strlen(code), name) != LUA_OK || lua_pcall(L, 0, 2, 0) != LUA_OK) {
        const char *err = lua_tostring(L, -1);
        Check(false, std::string(name) + " Lua error: " + (err ? err : "?"));
        lua_settop(L, 0);
        return false;
    }
    const bool ok = lua_toboolean(L, -2) != 0;
    const char *msg = lua_tostring(L, -1);
    Check(ok, std::string(name) + ": " + (msg ? msg : ""));
    ho::Logf("  %s: %s: %s", ok ? "ok" : "FAIL", name, msg ? msg : "");
    lua_settop(L, 0);
    return ok;
}

const char *kHelpers = R"LUA(
function pump(sessions, ms, cond)
    local deadline = OnlineTimeMs() + ms
    while OnlineTimeMs() < deadline do
        for _, s in ipairs(sessions) do s:Tick() end
        if cond and cond() then return true end
        OnlineSleep(2)
    end
    return cond == nil
end
function silentInfo(over)
    local i = Session.LocalInfo()
    for k, v in pairs(over or {}) do i[k] = v end
    return i
end
)LUA";

const char *kConnect = R"LUA(
    host = Session.new{ slot = 2, tag = "host", stashKey = "test.host" }
    guest = Session.new{ slot = 3, tag = "guest", stashKey = "test.guest" }
    local t0 = OnlineTimeMs()
    assert(host:Host(27021, "127.0.0.1"))
    assert(guest:Join("127.0.0.1", 27021))
    local ok = pump({ host, guest }, 4000, function() return host:IsConnected() and guest:IsConnected() end)
    if not ok then return false, "not connected: host " .. host.state .. " guest " .. guest.state .. " " .. tostring(guest.error) end
    if host.localPlayerId ~= 1 or guest.localPlayerId ~= 2 then return false, "bad player ids" end
    return true, string.format("Hosting/Connecting -> Handshake -> Connected in %d ms; player ids host=%d guest=%d; status: %s",
        OnlineTimeMs() - t0, host.localPlayerId, guest.localPlayerId, guest:StatusText())
)LUA";

const char *kMessages = R"LUA(
    local got
    host.onMessage = function(s, t, d) got = { t = t, d = d } end
    guest:Send("HeroSnap", { x = 1.5, y = -2, a = 90 }, false)
    pump({ host, guest }, 2000, function() return got ~= nil end)
    if not got or got.t ~= "HeroSnap" or got.d.x ~= 1.5 or got.d.p ~= 2 then return false, "app message not delivered" end
    pump({ host, guest }, 1500, function() return guest.rttMs ~= nil and host.rttMs ~= nil end)
    if not guest.rttMs then return false, "no heartbeat RTT" end
    return true, string.format("HeroSnap delivered with p=%d; heartbeat RTT guest %d ms, host %d ms", got.d.p, guest.rttMs, host.rttMs or -1)
)LUA";

const char *kRestore = R"LUA(
    -- fresh Lua state, as after the game reloads: only the stash and the native transport survive
    local g = Session.new{ slot = 3, tag = "guest'", stashKey = "test.guest" }
    g:Restore()
    if g.state ~= "Connected" or g.localPlayerId ~= 2 or OnlineState(3) ~= "connected" then
        return false, "restore gave " .. tostring(g.state)
    end
    -- and it keeps working: tick a bit (heartbeats) without losing the connection
    pump({ g }, 300)
    if g.state ~= "Connected" then return false, "lost after restore: " .. tostring(g.error) end
    return true, "new Lua state restored state Connected, player 2, transport still connected"
)LUA";

const char *kLost = R"LUA(
    host:Leave("test over")
    pump({ guest }, 3000, function() return guest.state == "Lost" end)
    if guest.state ~= "Lost" then return false, "guest state " .. guest.state end
    local err = guest.error
    guest:Leave()
    return true, "host Leave() -> guest Lost (" .. tostring(err) .. "), host " .. host.state
)LUA";

const char *kMismatch = R"LUA(
    local results = {}
    local texts = {}
    -- protocol 1 = a build from before decision 7 (input frames without the facing)
    -- protocol 2 = 0.2.x (each PC used its own save): rejected since 0.3.0 (decision 9)
    for _, case in ipairs({ { protocol = 1 }, { protocol = 2 }, { protocol = 999 }, { mod = "9.9.9" }, { build = "scripts-0000000000000000" } }) do
        local h = Session.new{ slot = 2, tag = "host", stashKey = false }
        local g = Session.new{ slot = 3, tag = "guest", stashKey = false, info = silentInfo(case) }
        h:Host(27022, "127.0.0.1")
        g:Join("127.0.0.1", 27022)
        pump({ h, g }, 4000, function() return h.state == "Error" and g.state == "Error" end)
        if h.state ~= "Error" or g.state ~= "Error" then
            return false, "mismatch not detected: host " .. h.state .. " guest " .. g.state
        end
        results[#results + 1] = g.error
        local gt, ht = g:StatusText(), h:StatusText()
        if not gt:find("version mismatch", 1, true) or not gt:find("refused us", 1, true)
            or not ht:find("version mismatch", 1, true) or not ht:find("Press Host", 1, true) then
            return false, "status texts: guest '" .. gt .. "' host '" .. ht .. "'"
        end
        texts[#texts + 1] = gt
        h:Leave() g:Leave()
    end
    return true, "rejected 5 mismatches (incl. protocol 1 = pre-facing build, protocol 2 = 0.2.x without the host save); guest errors: " .. table.concat(results, " | ")
        .. "; guest page text e.g. '" .. texts[1] .. "'"
)LUA";

// M1 in-run finding: the offline test (demo/echo) has no transport; after the
// save loads (new Lua state) it must stay Connected, not become Lost.
const char *kOfflineRestore = R"LUA(
    local s = Session.new{ slot = 4, tag = "offline", stashKey = "test.offline" }
    s:StartOfflineTest()
    if not s:IsConnected() then return false, "offline test not Connected" end
    local r = Session.new{ slot = 4, tag = "offline'", stashKey = "test.offline" }
    r:Restore()
    if r.state ~= "Connected" or not r.offlineTest then return false, "restored offline test: " .. tostring(r.state) end
    pump({ r }, 100)
    if r.state ~= "Connected" then return false, "offline test lost after tick: " .. tostring(r.error) end
    r:Leave("test over")
    return true, "offline test restored in a new Lua state: still Connected (transport " .. OnlineState(4) .. ")"
)LUA";

const char *kHandshakeTimeout = R"LUA(
    local h = Session.new{ slot = 2, tag = "host", stashKey = false, testSilent = true }
    local g = Session.new{ slot = 3, tag = "guest", stashKey = false, timeouts = { HandshakeTimeoutMs = 600 } }
    h:Host(27023, "127.0.0.1")
    g:Join("127.0.0.1", 27023)
    local t0 = OnlineTimeMs()
    pump({ h, g }, 3000, function() return g.state == "Error" end)
    local dt = OnlineTimeMs() - t0
    local err = g.error
    h:Leave()
    if g.state ~= "Error" then return false, "guest state " .. g.state end
    local text = g:StatusText()
    g:Leave()
    if not text:find("handshake timeout", 1, true) then return false, "status text: " .. text end
    return true, string.format("host never answers Hello -> guest Error after %d ms (%s); page text '%s'", dt, tostring(err), text)
)LUA";

const char *kConnectTimeout = R"LUA(
    local g = Session.new{ slot = 3, tag = "guest", stashKey = false, timeouts = { ConnectTimeoutMs = 800 } }
    local t0 = OnlineTimeMs()
    g:Join("127.0.0.1", 27029) -- nobody listens
    pump({ g }, 3000, function() return g.state == "Error" end)
    local dt = OnlineTimeMs() - t0
    local err = g.error
    local text = g:StatusText()
    g:Leave()
    if not err then return false, "no error" end
    if not text:find("no answer from the host at 127.0.0.1:27029", 1, true) or not text:find("firewall", 1, true) then
        return false, "status text: " .. text
    end
    return true, string.format("no host -> Error after %d ms (%s); page text '%s'", dt, err, text)
)LUA";

// 0.3.0 (decision 9): 0.2.1 and 0.3.0 reject each other (protocol 2 vs 3 and the
// mod version), whichever side runs the older build. 0.3.1: protocol 3 is
// unchanged, so 0.3.0 is refused by the mod-version check (both ways).
const char *kModVersion = R"LUA(
    if OnlineModVersion() ~= "0.3.1" then return false, "OnlineModVersion() = " .. tostring(OnlineModVersion()) end
    if Session.PROTOCOL_VERSION ~= 3 then return false, "protocol " .. tostring(Session.PROTOCOL_VERSION) end
    local out = {}
    for _, case in ipairs({ { who = "guest", mod = "0.2.1", protocol = 2, expect = "protocol mismatch" },
                            { who = "host", mod = "0.2.1", protocol = 2, expect = "protocol mismatch" },
                            { who = "guest", mod = "0.3.0", protocol = 3, expect = "mod version mismatch" },
                            { who = "host", mod = "0.3.0", protocol = 3, expect = "mod version mismatch" } }) do
        local old = silentInfo{ mod = case.mod, protocol = case.protocol }
        local h = Session.new{ slot = 2, tag = "host", stashKey = false, info = case.who == "host" and old or nil }
        local g = Session.new{ slot = 3, tag = "guest", stashKey = false, info = case.who == "guest" and old or nil }
        h:Host(27024, "127.0.0.1")
        g:Join("127.0.0.1", 27024)
        pump({ h, g }, 4000, function() return h.state == "Error" and g.state == "Error" end)
        local ok = h.state == "Error" and g.state == "Error" and tostring(h.error):find(case.expect, 1, true)
            and tostring(g.error):find(case.expect, 1, true) and g:StatusText():find("version mismatch", 1, true)
        out[#out + 1] = string.format("%s %s: host '%s' guest '%s'", case.who, case.mod, tostring(h.error), tostring(g.error))
        h:Leave() g:Leave()
        if not ok then return false, table.concat(out, "; ") end
    end
    return true, "0.3.1 <-> 0.3.0 / 0.2.1 rejected both ways with the version-mismatch text: " .. table.concat(out, "; ")
)LUA";

// Decision 8: peer silent > PeerStallMs = soft "stalled" flag (still Connected,
// callback once on enter and once on resume); Lost only after PeerTimeoutMs.
// The host's main loop "pauses" = it is simply not ticked (its ENet thread runs).
const char *kStall = R"LUA(
    local T = { PeerStallMs = 300, PeerTimeoutMs = 1500, HeartbeatIntervalMs = 100 }
    local h = Session.new{ slot = 2, tag = "host", stashKey = false, timeouts = T }
    local calls = {}
    local g = Session.new{ slot = 3, tag = "guest", stashKey = false, timeouts = T,
        onPeerStall = function(s, stalled, ms) calls[#calls + 1] = { stalled = stalled, ms = ms } end }
    h:Host(27025, "127.0.0.1")
    g:Join("127.0.0.1", 27025)
    if not pump({ h, g }, 4000, function() return h:IsConnected() and g:IsConnected() end) then
        return false, "not connected: " .. h.state .. "/" .. g.state
    end
    pump({ h, g }, 300)
    if g.peerStalled then return false, "stalled while both tick" end
    -- host paused 800 ms: guest stalled, still Connected
    pump({ g }, 800)
    if not g.peerStalled or g.state ~= "Connected" or #calls ~= 1 or calls[1].stalled ~= true then
        return false, string.format("after 800 ms host pause: stalled %s state %s calls %d", tostring(g.peerStalled), g.state, #calls)
    end
    local text = g:StatusText()
    if not text:find("not responding", 1, true) then return false, "status text while stalled: " .. text end
    -- host resumes: guest un-stalls, exactly one more callback
    pump({ h, g }, 400, function() return not g.peerStalled end)
    if g.peerStalled or #calls ~= 2 or calls[2].stalled ~= false then
        return false, "no resume: calls " .. #calls
    end
    pump({ h, g }, 200)
    -- host paused again: no Lost before PeerTimeoutMs (1500), Lost after
    local t0 = OnlineTimeMs()
    pump({ g }, 1200)
    local before = g.state
    pump({ g }, 2000, function() return g.state == "Lost" end)
    local dt = OnlineTimeMs() - t0
    local err = g.error
    h:Leave() g:Leave()
    if before ~= "Connected" then return false, "state before PeerTimeoutMs: " .. before end
    if g.state ~= "Idle" or not tostring(err):find("heartbeat timeout", 1, true) or dt < 1500 then
        return false, string.format("expected Lost by heartbeat timeout after >= 1500 ms: %s after %d ms", tostring(err), dt)
    end
    return true, string.format("host not ticked: guest stalled (callback %d ms), still Connected; resumed (callback); "
        .. "Connected at 1200 ms of silence, Lost (%s) after %d ms; stall callbacks: %d; status while stalled: '%s'",
        calls[1].ms, err, dt, #calls, text)
)LUA";

// Decision 10: PeerTimeoutMs = 0 (the default): a silent peer whose transport
// stays connected is only "stalled", however long; Lost comes from the
// transport (here: the host's game closes the connection without a Bye).
const char *kNoPeerTimeout = R"LUA(
    local T = { PeerStallMs = 300, HeartbeatIntervalMs = 100 } -- PeerTimeoutMs: default (0)
    local h = Session.new{ slot = 2, tag = "host", stashKey = false, timeouts = T }
    local g = Session.new{ slot = 3, tag = "guest", stashKey = false, timeouts = T }
    if g.t.PeerTimeoutMs ~= 0 then return false, "default PeerTimeoutMs " .. tostring(g.t.PeerTimeoutMs) end
    h:Host(27030, "127.0.0.1")
    g:Join("127.0.0.1", 27030)
    if not pump({ h, g }, 4000, function() return h:IsConnected() and g:IsConnected() end) then
        return false, "not connected"
    end
    pump({ h, g }, 300)
    -- host silent for 4 s (13x the stall time, 2.7x the old shortened timeout of the kStall test)
    local t0 = OnlineTimeMs()
    pump({ g }, 4000, function() return g.state ~= "Connected" end)
    local silentMs = OnlineTimeMs() - t0
    if g.state ~= "Connected" or not g.peerStalled then
        return false, string.format("after %d ms of silence: %s stalled %s (%s)", silentMs, g.state, tostring(g.peerStalled), tostring(g.error))
    end
    pump({ h, g }, 600, function() return not g.peerStalled end)
    if g.peerStalled then return false, "no resume" end
    -- the host's transport closes without a Bye
    OnlineDisconnect(2)
    local t1 = OnlineTimeMs()
    pump({ g }, 5000, function() return g.state == "Lost" end)
    local err = g.error
    g:Leave() h:Leave()
    if not tostring(err):find("peer disconnected", 1, true) and not tostring(err):find("transport", 1, true) then
        return false, "Lost reason: " .. tostring(err)
    end
    return true, string.format("PeerTimeoutMs 0: %d ms of silence -> still Connected (stalled), resumed; transport closed -> Lost "
        .. "(%s) after %d ms", silentMs, tostring(err), OnlineTimeMs() - t1)
)LUA";

// 0.3.0: a host whose guest left (Lost) keeps listening; a guest that joins
// again (late join while the host plays) gets a new handshake.
const char *kRejoin = R"LUA(
    local h = Session.new{ slot = 2, tag = "host", stashKey = false }
    local g = Session.new{ slot = 3, tag = "guest", stashKey = false }
    h:Host(27036, "127.0.0.1")
    g:Join("127.0.0.1", 27036)
    if not pump({ h, g }, 4000, function() return h:IsConnected() and g:IsConnected() end) then return false, "not connected" end
    g:Leave("test")
    pump({ h }, 3000, function() return h.state == "Lost" end)
    if h.state ~= "Lost" then return false, "host state after guest left: " .. h.state end
    local lostText = h:StatusText()
    local g2 = Session.new{ slot = 4, tag = "guest2", stashKey = false }
    g2:Join("127.0.0.1", 27036)
    local ok = pump({ h, g2 }, 4000, function() return h:IsConnected() and g2:IsConnected() end)
    local st = h.state .. "/" .. g2.state
    h:Leave() g2:Leave()
    if not ok then return false, "rejoin: " .. st end
    if not lostText:find("can join again", 1, true) then return false, "host page while Lost: " .. lostText end
    return true, "guest left -> host Lost ('" .. lostText .. "'), a guest joined again -> Connected"
)LUA";

// 0.3.1 (decision 11): Host while Hosting / Handshake / Connected is a no-op
// (0.3.0 restarted the host on every press: "Hosting -> Idle -> Hosting").
// The connected guest must not notice anything; Host after the session ended
// (Lost / Idle) hosts again as before.
const char *kHostNoop = R"LUA(
    local h = Session.new{ slot = 2, tag = "host", stashKey = false }
    local changes = 0
    h.onStateChanged = function() changes = changes + 1 end
    local ok1, why1 = h:Host(27037, "127.0.0.1")
    if h.state ~= "Hosting" or why1 ~= nil then return false, "first Host: " .. h.state end
    local c0 = changes
    for i = 1, 12 do h:Host(27037, "127.0.0.1") end
    local _, why2 = h:Host(27037, "127.0.0.1")
    if h.state ~= "Hosting" or changes ~= c0 or why2 ~= "ignored" or OnlineState(2) ~= "listening" then
        return false, string.format("13 presses while Hosting: state %s, %d state changes, transport %s",
            h.state, changes - c0, OnlineState(2))
    end
    local g = Session.new{ slot = 3, tag = "guest", stashKey = false }
    g:Join("127.0.0.1", 27037)
    if not pump({ h, g }, 4000, function() return h:IsConnected() and g:IsConnected() end) then
        return false, "not connected: " .. h.state .. "/" .. g.state
    end
    local c1 = changes
    for i = 1, 5 do h:Host(27037, "127.0.0.1") end
    pump({ h, g }, 600)
    if not (h:IsConnected() and g:IsConnected()) or changes ~= c1 then
        return false, string.format("Host while Connected: host %s guest %s, %d state changes", h.state, g.state, changes - c1)
    end
    -- the guest pressing Host while connected does not drop its session either
    local _, why3 = g:Host(27038, "127.0.0.1")
    pump({ h, g }, 300)
    if why3 ~= "ignored" or not g:IsConnected() or not h:IsConnected() then return false, "guest Host while Connected" end
    g:Leave("test")
    pump({ h }, 3000, function() return h.state == "Lost" end)
    if h.state ~= "Lost" then return false, "host state after the guest left: " .. h.state end
    local _, why4 = h:Host(27037, "127.0.0.1")
    local st = h.state
    h:Leave()
    if why4 == "ignored" or st ~= "Hosting" then return false, "Host after Lost: " .. st .. " " .. tostring(why4) end
    return true, "13 presses while Hosting and 5 while Connected: no state change, transport kept listening, guest "
        .. "stayed Connected; guest's own Host press ignored; after Lost Host hosts again"
)LUA";

// Decision 8: our own main-loop pause (no Tick for > OwnPauseMs) is not the
// peer's silence. Both sides "paused" (not ticked) for 1500 ms with
// PeerTimeoutMs = 1000: without the compensation both would be Lost at once.
const char *kOwnPause = R"LUA(
    local T = { PeerStallMs = 300, PeerTimeoutMs = 1000, OwnPauseMs = 500, HeartbeatIntervalMs = 100 }
    local h = Session.new{ slot = 2, tag = "host", stashKey = false, timeouts = T }
    local g = Session.new{ slot = 3, tag = "guest", stashKey = false, timeouts = T }
    h:Host(27026, "127.0.0.1")
    g:Join("127.0.0.1", 27026)
    if not pump({ h, g }, 4000, function() return h:IsConnected() and g:IsConnected() end) then
        return false, "not connected"
    end
    pump({ h, g }, 300)
    OnlineSleep(1000) OnlineSleep(500) -- both main loops paused
    h:Tick() g:Tick()
    local ok1 = h.state == "Connected" and g.state == "Connected" and not g.peerStalled and not h.peerStalled
        and g.ownPauses == 1 and h.ownPauses == 1
    pump({ h, g }, 500)
    local ok2 = h.state == "Connected" and g.state == "Connected" and not g.peerStalled
    -- control: the same silence WITHOUT our own pause is the peer's (guest ticks alone)
    pump({ g }, 1600, function() return g.state == "Lost" end)
    local lostWithoutPause = g.state == "Lost"
    local pauses = g.ownPauses
    h:Leave() g:Leave()
    if not (ok1 and ok2) then return false, string.format("after a 1500 ms own pause: host %s guest %s, own pauses %d/%d",
        h.state, g.state, h.ownPauses, g.ownPauses) end
    if not lostWithoutPause then return false, "control: guest ticking alone was not Lost" end
    return true, string.format("1500 ms pause of both loops (PeerTimeoutMs 1000): both stay Connected, not stalled, "
        .. "own pauses counted %d; control without own pause -> Lost", pauses)
)LUA";

// Decision 8: the host's main loop is paused while the guest joins. The guest
// waits (HandshakeTimeoutMs, default 60 s; the page then says the host's window
// may be in the background); when the host's loop runs again it finds connect
// + Hello queued and answers in the same Tick.
const char *kLateHello = R"LUA(
    if Session.Defaults.HandshakeTimeoutMs ~= 60000 or Session.Defaults.PeerStallMs ~= 3000
        or Session.Defaults.PeerTimeoutMs ~= 0 or Session.Defaults.OwnPauseMs ~= 2000 then
        return false, "defaults differ from decisions 8 and 10"
    end
    local h = Session.new{ slot = 2, tag = "host", stashKey = false }
    local g = Session.new{ slot = 3, tag = "guest", stashKey = false, timeouts = { HandshakeTimeoutMs = 6000, HandshakeHintMs = 300 } }
    h:Host(27027, "127.0.0.1")
    h:Tick()
    g:Join("127.0.0.1", 27027)
    -- host not ticked for 1500 ms (its window in the background)
    pump({ g }, 1500)
    if g.state ~= "Handshake" then return false, "guest state while host paused: " .. g.state .. " " .. tostring(g.error) end
    local hint = g:StatusText()
    if hint ~= Session.HandshakeWaitText or not hint:find("background", 1, true) then return false, "page text: " .. hint end
    local before = h.state
    h:Tick() -- one host tick: connect + Hello were queued
    local after = h.state
    pump({ h, g }, 2000, function() return g:IsConnected() end)
    local ok = before == "Hosting" and after == "Connected" and g:IsConnected()
    local gs = g.state
    h:Leave() g:Leave()
    if not ok then return false, string.format("host %s -> %s in one Tick, guest %s", before, after, gs) end
    return true, "host paused 1500 ms during Join: guest waited in Handshake (page: '" .. hint
        .. "'); one host Tick answered the queued connect + Hello (Hosting -> Connected), guest Connected"
)LUA";

// Online.lua (loaded with a ModRequire stand-in): the Loadout handler exists in
// every Lua state, stashes the loadout, a new Lua state finds it, and it is
// cleared when the session is lost or left (decision 8).
const char *kModRequire = R"LUA(
    local base = OnlineModDir() .. "/scripts/net/"
    local cache = {}
    function ModRequire(p)
        if cache[p] == nil then
            local f = assert(loadfile(base .. p))
            cache[p] = f()
        end
        return cache[p]
    end
    return true, "ModRequire stand-in for " .. base
)LUA";

const char *kLoadoutMenu = R"LUA(
    OnlineStash("HadesOnline.RemoteLoadout", nil)
    Online = ModRequire "Online.lua"
    local Session = ModRequire "Session.lua"
    if type(Online.Handlers.Loadout) ~= "function" then return false, "no Loadout handler in the menu Lua state" end
    host = Session.new{ slot = 2, tag = "peer", stashKey = false }
    host:Host(27028, "127.0.0.1")
    Online.Session:Join("127.0.0.1", 27028)
    if not pump({ host, Online.Session }, 4000, function() return host:IsConnected() and Online.Session:IsConnected() end) then
        return false, "not connected: " .. host.state .. "/" .. Online.Session.state
    end
    host:Send("Loadout", { weapon = "BowWeapon", aspect = 2, keepsake = "MaxHealthKeepsakeTrait", assist = "FuryAssistTrait" }, true)
    pump({ host, Online.Session }, 2000, function() return Online.RemoteLoadout() ~= nil end)
    local lo = Online.RemoteLoadout()
    local st = OnlineUnstash("HadesOnline.RemoteLoadout")
    if not lo or lo.weapon ~= "BowWeapon" or not st or st.aspect ~= 2 then return false, "loadout not stored/stashed" end
    return true, "Loadout received while on the main menu (no SyncHero): stored and stashed, key " .. Online.LoadoutKey(lo)
)LUA";

const char *kLoadoutRestore = R"LUA(
    -- the run's Lua state: Online.lua again, session restored from the stash
    local Online = ModRequire "Online.lua"
    local lo = Online.RemoteLoadout()
    if Online.Session.state ~= "Connected" then return false, "session not restored: " .. Online.Session.state end
    if not lo or Online.LoadoutKey(lo) ~= "BowWeapon|2|MaxHealthKeepsakeTrait|FuryAssistTrait" then
        return false, "loadout after restore: " .. Online.LoadoutKey(lo)
    end
    RunOnline = Online
    return true, "new Lua state: session Connected, Online.RemoteLoadout() = " .. Online.LoadoutKey(lo)
        .. " (what SyncHero gives the puppet)"
)LUA";

const char *kLoadoutLost = R"LUA(
    host:Leave("test over")
    return true, "peer left"
)LUA";

const char *kLoadoutCleared = R"LUA(
    local Online = RunOnline
    pump({ Online.Session }, 3000, function() return Online.Session.state == "Lost" end)
    if Online.Session.state ~= "Lost" then return false, "not Lost: " .. Online.Session.state end
    if Online.RemoteLoadout() ~= nil or OnlineUnstash("HadesOnline.RemoteLoadout") ~= nil then
        return false, "loadout not cleared on Lost"
    end
    -- again via Leave: a loadout received, then Leave
    Online.Handlers.Loadout({ p = Online.RemotePlayerId(), weapon = "SpearWeapon", aspect = 1 })
    if not Online.RemoteLoadout() or not OnlineUnstash("HadesOnline.RemoteLoadout") then return false, "handler did not store" end
    Online.Session:Leave("test")
    if Online.RemoteLoadout() ~= nil or OnlineUnstash("HadesOnline.RemoteLoadout") ~= nil then
        return false, "loadout not cleared on Leave"
    end
    -- a stale stash without a session is dropped when the next Lua state starts
    OnlineStash("HadesOnline.RemoteLoadout", { weapon = "FistWeapon" })
    return true, "cleared on Lost and on Leave"
)LUA";

const char *kLoadoutStale = R"LUA(
    local Online = ModRequire "Online.lua"
    if Online.RemoteLoadout() ~= nil or OnlineUnstash("HadesOnline.RemoteLoadout") ~= nil then
        return false, "stale stash survived into a Lua state without a session"
    end
    return true, "stale stash (no session) cleared when a new Lua state loads Online.lua"
)LUA";

} // namespace

namespace ho::test {

void TestSession(const std::string &sessionLuaPath) {
    ho::Logf("[5] session handshake (%s)", sessionLuaPath.c_str());
    lua_State *A = NewStateWithSession(sessionLuaPath);
    if (!A)
        return;
    RunChunk(A, "helpers", (std::string(kHelpers) + " return true, 'loaded'").c_str());
    if (RunChunk(A, "connect", kConnect)) {
        RunChunk(A, "messages", kMessages);
        lua_State *B = NewStateWithSession(sessionLuaPath);
        if (B) {
            RunChunk(B, "helpers", (std::string(kHelpers) + " return true, 'loaded in a second Lua state'").c_str());
            RunChunk(B, "restore", kRestore);
            lua_close(B);
        }
        RunChunk(A, "lost", kLost);
    }
    RunChunk(A, "offline restore", kOfflineRestore);
    RunChunk(A, "version mismatch", kMismatch);
    RunChunk(A, "0.3.1 vs 0.3.0 and 0.2.1", kModVersion);
    RunChunk(A, "handshake timeout", kHandshakeTimeout);
    RunChunk(A, "connect timeout", kConnectTimeout);
    RunChunk(A, "peer stall (soft) and timeout (PeerTimeoutMs non-zero)", kStall);
    RunChunk(A, "no peer timeout (PeerTimeoutMs 0, decision 10)", kNoPeerTimeout);
    RunChunk(A, "host Lost -> guest joins again", kRejoin);
    RunChunk(A, "own main-loop pause", kOwnPause);
    RunChunk(A, "late Hello (host loop paused)", kLateHello);
    RunChunk(A, "Host while hosting / connected = no-op (0.3.1)", kHostNoop);
    lua_close(A);

    // Online.lua in three Lua states (main menu, run, a later one), sharing the
    // native stash and the slot-1 transport exactly like the game's states.
    ho::Logf("[5b] Loadout in every Lua state (Online.lua)");
    lua_State *M = NewStateWithSession(sessionLuaPath);
    lua_State *R = NewStateWithSession(sessionLuaPath);
    lua_State *S = NewStateWithSession(sessionLuaPath);
    if (M && R && S) {
        for (lua_State *L : {M, R, S}) {
            RunChunk(L, "helpers", (std::string(kHelpers) + " return true, 'loaded'").c_str());
            RunChunk(L, "ModRequire", kModRequire);
        }
        if (RunChunk(M, "loadout in the menu state", kLoadoutMenu) &&
            RunChunk(R, "loadout after Lua-state restore", kLoadoutRestore)) {
            RunChunk(M, "peer leaves", kLoadoutLost);
            RunChunk(R, "loadout cleared on Lost / Leave", kLoadoutCleared);
            RunChunk(S, "stale loadout dropped", kLoadoutStale);
        }
    }
    for (lua_State *L : {M, R, S})
        if (L)
            lua_close(L);
    ho::lua::Shutdown();
}

} // namespace ho::test
