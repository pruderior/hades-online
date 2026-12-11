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

#include <filesystem>
#include <fstream>
#include <map>
#include <string>
#include <vector>

#include "Log.h"
#include "TestUtil.h"
#include "input/VirtualPad.h"
#include "lua/LuaBindings.h"
#include "net/Slots.h"
#include "save/SaveShare.h"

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
    for _, case in ipairs({ { protocol = 1 }, { protocol = 2 }, { protocol = 999 }, { build = "scripts-0000000000000000" } }) do
        local h = Session.new{ slot = 2, tag = "host", stashKey = false }
        local g = Session.new{ slot = 3, tag = "guest", stashKey = false, info = silentInfo(case) }
        h:Host(27022, "127.0.0.1")
        g:Join("127.0.0.1", 27022)
        pump({ h, g }, 4000, function() return h.lastRefusal ~= nil and g.state == "Error" end)
        -- 0.4.0 (decision 12): a refused peer never ends the host's session; the host keeps waiting
        if h.state ~= "Hosting" or g.state ~= "Error" or not h.lastRefusal then
            return false, "mismatch not detected: host " .. h.state .. " guest " .. g.state
        end
        results[#results + 1] = g.error
        local gt, ht = g:StatusText(), h:StatusText()
        if not gt:find("version mismatch", 1, true) or not gt:find("refused us", 1, true)
            or not ht:find("version mismatch", 1, true) or not ht:find("Waiting for players", 1, true) then
            return false, "status texts: guest '" .. gt .. "' host '" .. ht .. "'"
        end
        texts[#texts + 1] = gt
        h:Leave() g:Leave()
    end
    return true, "rejected 4 mismatches (0.5.0: another mod version with the same protocol is accepted; incl. protocol 1 = pre-facing build, protocol 2 = 0.2.x without the host save); the host keeps hosting; guest errors: " .. table.concat(results, " | ")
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

// 0.4.1 (decision 18, HeroFire): protocol 5. 0.4.0 (protocol 4), 0.3.x (protocol 3)
// and 0.2.1 (protocol 2) are refused with the version-mismatch text, whichever side runs the older
// build; the same protocol with another mod version too.
const char *kModVersion = R"LUA(
    if OnlineModVersion() ~= "0.6.0-dev" then return false, "OnlineModVersion() = " .. tostring(OnlineModVersion()) end
    if Session.PROTOCOL_VERSION ~= 7 then return false, "protocol " .. tostring(Session.PROTOCOL_VERSION) end
    local out = {}
    for _, case in ipairs({ { who = "guest", mod = "0.2.1", protocol = 2, expect = "protocol mismatch" },
                            { who = "host", mod = "0.2.1", protocol = 2, expect = "protocol mismatch" },
                            { who = "guest", mod = "0.3.1", protocol = 3, expect = "protocol mismatch" },
                            { who = "host", mod = "0.3.1", protocol = 3, expect = "protocol mismatch" },
                            { who = "guest", mod = "0.4.0", protocol = 4, expect = "protocol mismatch" },
                            { who = "host", mod = "0.4.0", protocol = 4, expect = "protocol mismatch" },
                            { who = "guest", mod = "0.5.0", protocol = 5, expect = "protocol mismatch" },
                            { who = "host", mod = "0.5.0", protocol = 5, expect = "protocol mismatch" },
                            { who = "guest", mod = "0.6.0-dev", protocol = 6, expect = "protocol mismatch" },
                            { who = "host", mod = "0.6.0-dev", protocol = 6, expect = "protocol mismatch" },
                          }) do
        local old = silentInfo{ mod = case.mod, protocol = case.protocol }
        local h = Session.new{ slot = 2, tag = "host", stashKey = false, info = case.who == "host" and old or nil }
        local g = Session.new{ slot = 3, tag = "guest", stashKey = false, info = case.who == "guest" and old or nil }
        h:Host(27024, "127.0.0.1")
        g:Join("127.0.0.1", 27024)
        pump({ h, g }, 4000, function() return h.lastRefusal ~= nil and g.state == "Error" end)
        local ok = h.state == "Hosting" and g.state == "Error" and tostring(h.lastRefusal):find(case.expect, 1, true)
            and tostring(g.error):find(case.expect, 1, true) and g:StatusText():find("version mismatch", 1, true)
        out[#out + 1] = string.format("%s %s: host refused '%s' guest '%s'", case.who, case.mod, tostring(h.lastRefusal),
            tostring(g.error))
        h:Leave() g:Leave()
        if not ok then return false, table.concat(out, "; ") end
    end
    -- 0.5.0: the same protocol with another mod version is accepted (decision 20)
    for _, who in ipairs({ "guest", "host" }) do
        local other = silentInfo{ mod = "0.6.1", protocol = 7 }
        local h = Session.new{ slot = 2, tag = "host", stashKey = false, info = who == "host" and other or nil }
        local g = Session.new{ slot = 3, tag = "guest", stashKey = false, info = who == "guest" and other or nil }
        h:Host(27024, "127.0.0.1")
        g:Join("127.0.0.1", 27024)
        local ok = pump({ h, g }, 4000, function() return h:IsConnected() and g:IsConnected() end)
        out[#out + 1] = string.format("%s 0.6.1 (protocol 7): %s/%s", who, h.state, g.state)
        h:Leave() g:Leave()
        if not ok then return false, table.concat(out, "; ") end
    end
    return true, "0.6.0-dev (protocol 7) <-> stage-1 0.6.0-dev (protocol 6) / 0.5.0 / 0.4.0 / 0.3.1 / 0.2.1 refused both ways with the version-mismatch text; same protocol 7 with "
        .. "another mod version accepted: " .. table.concat(out, "; ")
)LUA";

// 0.4.1 (decision 18): HeroFire pairing / forcing (scripts/net/FirePairing.lua).
const char *kFirePairing = R"LUA(
    local FP = assert(loadfile(OnlineModDir() .. "/scripts/net/FirePairing.lua"))()
    local out = {}
    -- 1. owner fires 10 bow shots 900 ms apart; the puppet fires 7 of them by itself
    --    (40 ms after the expected time), 1 shot the owner never fired (extra)
    local p = FP.new()
    local forcedAt = {}
    local t = 0
    for i = 1, 10 do
        local exp = t + 100
        p:OwnerFire(i, "BowWeapon", 45, exp, t, 5000 + i)
        if i ~= 2 and i ~= 5 and i ~= 9 then p:PuppetFire("BowWeapon", exp + 40) end
        if i == 7 then p:PuppetFire("BowWeapon", exp + 450) end -- no owner fire near it: extra
        for _, e in ipairs(p:Due(exp + 40)) do p:Forced(e, true, exp + 40) forcedAt[#forcedAt + 1] = e.n end
        t = t + 900
        for _, e in ipairs(p:Due(t)) do p:Forced(e, true, t) forcedAt[#forcedAt + 1] = e.n
            p:PuppetFire("BowWeapon", t + 5) end -- the forced fire's own OnWeaponFired (echo)
    end
    for _, e in ipairs(p:Due(t + 5000)) do p:Forced(e, true, t + 5000) forcedAt[#forcedAt + 1] = e.n end
    local s = p.stats
    if not (s.received == 10 and s.paired == 7 and s.forced == 3 and s.extra == 1 and table.concat(forcedAt, ",") == "2,5,9"
            and s.puppetFires == 8) then
        return false, "case 1: " .. p:StatsText() .. " forced " .. table.concat(forcedAt, ",")
    end
    out[#out + 1] = "10 owner fires, puppet 7 own + 1 extra -> paired 7, forced #2,#5,#9, extra 1"
    -- 2. the puppet fires before the HeroFire arrives (message late): paired, not forced
    p = FP.new()
    p:PuppetFire("SwordWeapon", 1000)
    if p:OwnerFire(1, "SwordWeapon", 0, 1050, 1200, 77) ~= "paired" then return false, "late message not paired" end
    -- other weapon name / outside the window: not paired
    p:PuppetFire("SwordWeapon", 3000)
    if p:OwnerFire(2, "SpearWeapon", 0, 3000, 3000, 78) ~= "pending" then return false, "other weapon paired" end
    if p:OwnerFire(3, "SwordWeapon", 0, 3400, 3000, 79) ~= "pending" then return false, "400 ms apart paired" end
    if p:OwnerFire(3, "SwordWeapon", 0, 3400, 3000, 79) ~= "duplicate" then return false, "duplicate not detected" end
    if p:OwnerFire(3, "SwordWeapon", 0, 9400, 9000, 99) ~= "pending" then
        return false, "restarted fire numbers (new t) taken for duplicates"
    end
    local due = p:Due(3800)
    if #due ~= 2 then return false, "due after the window: " .. #due end
    for _, e in ipairs(due) do p:Forced(e, false, 3800) end -- e.g. the puppet is on another map
    p:Due(4000)
    if p.stats.notForced ~= 2 or p.stats.extra ~= 1 then return false, "case 2: " .. p:StatsText() end
    out[#out + 1] = "late HeroFire paired; other weapon / 400 ms apart not paired; duplicate n+t ignored, restarted n kept; "
        .. "unforceable counted"
    -- 3. stale announced fires (injection blocked for long) are dropped, not forced
    p = FP.new()
    p:OwnerFire(1, "BowWeapon", 0, 0, 0, 1)
    if #p:Due(10000) ~= 0 or p.stats.stale ~= 1 then return false, "stale: " .. p:StatsText() end
    out[#out + 1] = "a fire older than 3 s is dropped as stale"
    return true, table.concat(out, "; ")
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
    pump({ h }, 3000, function() return h.state == "Hosting" end)
    if h.state ~= "Hosting" then return false, "host state after guest left: " .. h.state end
    local lostText = h:StatusText()
    local g2 = Session.new{ slot = 4, tag = "guest2", stashKey = false }
    g2:Join("127.0.0.1", 27036)
    local ok = pump({ h, g2 }, 4000, function() return h:IsConnected() and g2:IsConnected() end)
    local st = h.state .. "/" .. g2.state
    h:Leave() g2:Leave()
    if not ok then return false, "rejoin: " .. st end
    if not lostText:find("Hosting (0 guests): last player left", 1, true) then return false, "host page: " .. lostText end
    return true, "0.5.0: guest left -> host Hosting, not Lost ('" .. lostText .. "'), a guest joined again -> Connected"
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
    pump({ h }, 3000, function() return h.state == "Hosting" end)
    if h.state ~= "Hosting" then return false, "host state after the guest left: " .. h.state end
    local _, why4 = h:Host(27037, "127.0.0.1")
    local st = h.state
    h:Leave()
    local _, why5 = h:Host(27037, "127.0.0.1")
    local st5 = h.state
    h:Leave()
    if why4 ~= "ignored" or st ~= "Hosting" or why5 == "ignored" or st5 ~= "Hosting" then
        return false, "Host after the last guest left: " .. st .. " " .. tostring(why4) .. "; after Leave: " .. st5
    end
    return true, "13 presses while Hosting and 5 while Connected: no state change, transport kept listening, guest "
        .. "stayed Connected; guest's own Host press ignored; last guest gone -> Hosting (Host ignored); after Leave "
        .. "Host hosts again"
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
    OnlineStash("HadesOnline.RemoteLoadouts", nil)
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
    local st = OnlineUnstash("HadesOnline.RemoteLoadouts")
    if not lo or lo.weapon ~= "BowWeapon" or not st or not st[1] or st[1].aspect ~= 2 then return false, "loadout not stored/stashed" end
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
    if Online.RemoteLoadout() ~= nil or OnlineUnstash("HadesOnline.RemoteLoadouts") ~= nil then
        return false, "loadout not cleared on Lost"
    end
    -- again via Leave: a loadout received, then Leave
    Online.Handlers.Loadout({ p = Online.RemotePlayerId(), weapon = "SpearWeapon", aspect = 1 })
    if not Online.RemoteLoadout() or not OnlineUnstash("HadesOnline.RemoteLoadouts") then return false, "handler did not store" end
    Online.Session:Leave("test")
    if Online.RemoteLoadout() ~= nil or OnlineUnstash("HadesOnline.RemoteLoadouts") ~= nil then
        return false, "loadout not cleared on Leave"
    end
    -- a stale stash without a session is dropped when the next Lua state starts
    OnlineStash("HadesOnline.RemoteLoadouts", { [1] = { weapon = "FistWeapon" } })
    return true, "cleared on Lost and on Leave"
)LUA";

const char *kLoadoutStale = R"LUA(
    local Online = ModRequire "Online.lua"
    if Online.RemoteLoadout() ~= nil or OnlineUnstash("HadesOnline.RemoteLoadouts") ~= nil then
        return false, "stale stash survived into a Lua state without a session"
    end
    return true, "stale stash (no session) cleared when a new Lua state loads Online.lua"
)LUA";


// ---------------------------------------------------------------- 0.4.0: four players (decision 12)

// Host (slot 2) + 3 guests (slots 3, 4, 5), all with names; a 5th (slot 6).
const char *kFourConnect = R"LUA(
    local T = { HeartbeatIntervalMs = 200 }
    events = {}
    function track(tag)
        return function(s, players, added, removed, why)
            events[#events + 1] = string.format("%s +{%s} -{%s} %s", tag, table.concat(added, ","), table.concat(removed, ","), tostring(why))
        end
    end
    H = Session.new{ slot = 2, tag = "host", name = "Hana", stashKey = false, timeouts = T, onPlayersChanged = track("H") }
    got = { [1] = {}, [2] = {}, [3] = {}, [5] = {} }
    hostGot = {}
    H.onMessage = function(s, t, d, peer) hostGot[#hostGot + 1] = { t = t, p = d.p, seq = d.seq } end
    local names = { "Ann", "Bob", "Player" }
    G = {}
    for i = 1, 3 do
        local gi = i
        G[i] = Session.new{ slot = 2 + i, tag = "guest" .. i, name = names[i], stashKey = false, timeouts = T,
            onPlayersChanged = track("G" .. i),
            onMessage = function(s, t, d) table.insert(got[gi], { t = t, p = d.p, seq = d.seq }) end }
    end
    all = { H, G[1], G[2], G[3] }
    assert(H:Host(27040, "127.0.0.1"))
    for i = 1, 3 do
        assert(G[i]:Join("127.0.0.1", 27040))
        if not pump(all, 4000, function() return G[i]:IsConnected() end) then
            return false, "guest " .. i .. " not connected: " .. G[i].state .. " " .. tostring(G[i].error)
        end
    end
    pump(all, 1000, function() return G[1]:PlayerCount() == 4 and G[2]:PlayerCount() == 4 and G[3]:PlayerCount() == 4 end)
    local ids = G[1].localPlayerId .. "," .. G[2].localPlayerId .. "," .. G[3].localPlayerId
    if ids ~= "2,3,4" then return false, "player ids " .. ids end
    for i = 1, 3 do
        if G[i]:PlayerCount() ~= 4 then return false, "guest " .. i .. " roster has " .. G[i]:PlayerCount() .. " players" end
        if G[i].players[1].name ~= "Hana" or not G[i].players[1].host or G[i].players[2].name ~= "Ann" then
            return false, "roster names on guest " .. i
        end
    end
    local list = G[2]:PlayersText()
    if not list:find("Hana (host)", 1, true) or not list:find("Bob (you)", 1, true) or not list:find("Player 4", 1, true) then
        return false, "player list: " .. list
    end
    if H.state ~= "Connected" or H:PlayerCount() ~= 4 then return false, "host " .. H.state .. " " .. H:PlayerCount() end
    return true, "host + 3 guests: ids 2,3,4; every roster has 4 players; guest 2's page: " .. list:gsub("\n", " | ")
)LUA";

// Hero messages from guest 1 (player 2) reach guests 2 and 3 through the host,
// with player 2's id and its own sequence numbers; the host gets them once.
const char *kFourRelay = R"LUA(
    for _, k in ipairs({ 1, 2, 3 }) do got[k] = {} end
    hostGot = {}
    G[1]:Send("HeroSnap", { seq = 7, map = "RoomPreRun", hp = 30, mhp = 50 }, false)
    G[1]:Send("Loadout", { seq = 8, weapon = "SpearWeapon", aspect = 2 }, true)
    G[1]:Send("HeroEvent", { seq = 9, kind = "test" }, true)
    local function has(list, t, p, seq)
        for _, m in ipairs(list) do if m.t == t and m.p == p and m.seq == seq then return true end end
        return false
    end
    local function all3(list) return has(list, "HeroSnap", 2, 7) and has(list, "Loadout", 2, 8) and has(list, "HeroEvent", 2, 9) end
    pump(all, 3000, function() return all3(got[2]) and all3(got[3]) and all3(hostGot) end)
    if not (all3(got[2]) and all3(got[3])) then return false, "relay to the other guests incomplete" end
    if not all3(hostGot) then return false, "host did not get them" end
    if #got[1] > 0 then
        for _, m in ipairs(got[1]) do if m.p == 2 then return false, "the sender got its own message back" end end
    end
    -- spoofing: guest 1 claims to be player 3 (and player 1)
    local r0 = OnlineRelayStats(2)
    OnlineSend("HeroSnap", false, { p = 3, seq = 99 }, 3)
    OnlineSend("Loadout", true, { p = 1, seq = 98, weapon = "BowWeapon" }, 3)
    G[1]:Send("HeroSnap", { seq = 10 }, false) -- an honest one after them
    pump(all, 2000, function() return has(got[2], "HeroSnap", 2, 10) and has(got[3], "HeroSnap", 2, 10) end)
    local r1 = OnlineRelayStats(2)
    for _, k in ipairs({ 2, 3 }) do
        for _, m in ipairs(got[k]) do
            if m.seq == 99 or m.seq == 98 then return false, "a spoofed message reached guest " .. k end
        end
    end
    for _, m in ipairs(hostGot) do if m.seq == 99 or m.seq == 98 then return false, "a spoofed message reached the host" end end
    if r1.spoofDropped - r0.spoofDropped ~= 2 then return false, "spoof drops " .. (r1.spoofDropped - r0.spoofDropped) end
    return true, string.format("HeroSnap/Loadout/HeroEvent of player 2 reached players 3 and 4 with p=2 and seq 7/8/9 "
        .. "(relayed %d messages so far), the host once; spoofed p=3 and p=1 dropped at the host (%d), never delivered",
        r1.relayedMsgs, r1.spoofDropped - r0.spoofDropped)
)LUA";

// A 5th player is refused; player 3 leaves (Bye), the others stay; a new player
// joins mid-session, gets the free id 3 and its own copy of the save.
const char *kFourFullLeaveJoin = R"LUA(
    X = Session.new{ slot = 6, tag = "fifth", name = "Xia", stashKey = false,
        onMessage = function(s, t, d) table.insert(got[5], { t = t, p = d.p, seq = d.seq })
            if t == "SaveOffer" or t == "SaveChunk" then OnlineSaveReceive(6, t, d) end end }
    X:Join("127.0.0.1", 27040)
    pump({ H, G[1], G[2], G[3], X }, 4000, function() return X.state == "Error" end)
    local fullText = X:StatusText()
    if X.state ~= "Error" or not fullText:find("session is full", 1, true) then return false, "5th: " .. X.state .. " '" .. fullText .. "'" end
    if H.state ~= "Connected" or H:PlayerCount() ~= 4 or not tostring(H.lastRefusal):find("session full", 1, true) then
        return false, "host after the 5th: " .. H.state .. " " .. tostring(H.lastRefusal)
    end
    for _, k in ipairs({ 1, 2, 3 }) do got[k] = {} end
    events = {}
    G[2]:Leave("test leave")
    pump(all, 3000, function() return H.players[3] == nil and G[1].players[3] == nil and G[3].players[3] == nil end)
    if H.players[3] or G[1].players[3] or G[3].players[3] then return false, "player 3 still in a roster" end
    if not (H:IsConnected() and G[1]:IsConnected() and G[3]:IsConnected()) then return false, "another player was disturbed" end
    local why = table.concat(events, " / ")
    if not why:find("G1 +{} -{3} left (test leave)", 1, true) then return false, "guest 1 saw: " .. why end
    -- X joins mid-session: lowest free id = 3
    X:Join("127.0.0.1", 27040)
    pump({ H, G[1], G[3], X }, 4000, function() return X:IsConnected() and G[1].players[3] ~= nil and G[3].players[3] ~= nil end)
    if not X:IsConnected() or X.localPlayerId ~= 3 then return false, "rejoin: " .. X.state .. " id " .. tostring(X.localPlayerId) end
    if G[1].players[3].name ~= "Xia" then return false, "roster name of the new player 3" end
    -- the save goes to the newcomer only
    local peerOfX
    for peer, p in pairs(H.peers) do if p.playerId == 3 then peerOfX = peer end end
    for _, k in ipairs({ 1, 3 }) do got[k] = {} end
    local info, err = OnlineSaveSendFile(2, "Profile3.sav", "late join (test)", true, peerOfX)
    if not info then return false, "send: " .. tostring(err) end
    pump({ H, G[1], G[3], X }, 3000, function() return OnlineSaveStatus(6).state == "complete" end)
    local st = OnlineSaveStatus(6)
    local others = 0
    for _, k in ipairs({ 1, 3 }) do
        for _, m in ipairs(got[k]) do if m.t == "SaveOffer" or m.t == "SaveChunk" then others = others + 1 end end
    end
    if st.state ~= "complete" or st.sha256 ~= info.sha256 then return false, "newcomer's copy: " .. tostring(st.state) end
    if others ~= 0 then return false, others .. " save messages reached the players already in the session" end
    return true, string.format("5th player refused ('%s'); player 3 left -> removed from every roster, the others stayed "
        .. "Connected; Xia joined mid-session as player 3 and alone received the save (%d bytes, %d messages, SHA-256 %s verified)",
        fullText, st.size, info.messages, st.sha256:sub(1, 12))
)LUA";

// A normal quit says Bye (native, as the exit hook): "left"; a connection that
// just goes away: "lost". The host quitting: guests read "The host left".
const char *kFourByeLost = R"LUA(
    events = {}
    OnlineSayBye(5, "the game was closed")        -- player 4 quits its game
    pump({ H, G[1], X }, 3000, function() return H.players[4] == nil end)
    OnlineDisconnect(3)                           -- player 2: transport gone without a Bye
    pump({ H, X }, 4000, function() return H.players[2] == nil end)
    local why = table.concat(events, " / ")
    local leftOk = why:find("H +{} -{4} left (the game was closed)", 1, true)
    local lostOk = why:find("H +{} -{2} lost", 1, true)
    if not (leftOk and lostOk) then return false, "host saw: " .. why end
    if not X:IsConnected() then return false, "player 3 was disturbed" end
    -- the host quits: its guest reads "the host left", not a lost connection
    OnlineSayBye(2, "the game was closed")
    pump({ X }, 3000, function() return X.state == "Lost" end)
    local text = X:StatusText()
    local ok = X.state == "Lost" and text:find("The host left the session", 1, true) ~= nil
    X:Leave() H:Leave() G[1]:Leave() G[2]:Leave() G[3]:Leave()
    if not ok then return false, "guest after the host quit: " .. X.state .. " '" .. text .. "'" end
    return true, "player 4 quit -> host: '" .. why:match("H [^/]*%-{4}[^/]*") .. "'; player 2's connection dropped -> '"
        .. why:match("H [^/]*%-{2}[^/]*") .. "'; host quit -> guest: '" .. text .. "'"
)LUA";} // namespace

namespace ho::test {

// [5c] 0.4.0: host + 3 guests in one process (decision 12).
void TestFourPlayers(const std::string &sessionLuaPath) {
    ho::Logf("[5c] four players: host + 3 guests, roster, relay, spoofing, 5th refused, leave/join, save to a late "
             "joiner, Bye vs Lost");
    namespace fs = std::filesystem;
    const fs::path dir = fs::temp_directory_path() / ("ho_four_" + std::to_string(GetCurrentProcessId()));
    fs::create_directories(dir);
    {
        std::vector<char> bytes(70000);
        for (size_t i = 0; i < bytes.size(); ++i)
            bytes[i] = static_cast<char>((i * 2654435761u) >> 13);
        std::ofstream(dir / "Profile3.sav", std::ios::binary).write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
    }
    ho::save::SetSaveDir(dir);
    lua_State *L = NewStateWithSession(sessionLuaPath);
    if (!L)
        return;
    RunChunk(L, "helpers", (std::string(kHelpers) + " return true, 'loaded'").c_str());
    if (RunChunk(L, "host + 3 guests", kFourConnect)) {
        RunChunk(L, "relay of hero messages, spoofing", kFourRelay);
        // Raw input packets (native, never in Lua): player 2's frames reach players
        // 3 and 4 byte for byte; a packet claiming player 4 sent by player 2 does not.
        std::map<int, std::vector<std::vector<uint8_t>>> raw;
        ho::net::SetRawSink([&](int slot, uint32_t, const uint8_t *data, size_t size) {
            raw[slot].emplace_back(data, data + size);
        });
        ho::input::Frame fr;
        fr.seq = 4242;
        fr.timeMs = 123456;
        fr.moveX = 0.5f;
        fr.buttons = ho::input::ButtonBit(52);
        const auto good = ho::input::EncodePacket(2, &fr, 1);
        fr.seq = 4243;
        const auto spoof = ho::input::EncodePacket(4, &fr, 1);
        const auto before = ho::net::GetRelayStats(2);
        ho::net::SlotTransport(3).Send(ho::net::kAllPeers, ho::net::kChannelUnreliable, false, good);
        ho::net::SlotTransport(3).Send(ho::net::kAllPeers, ho::net::kChannelUnreliable, false, spoof);
        const ULONGLONG deadline = GetTickCount64() + 2000;
        while (GetTickCount64() < deadline && (raw[4].empty() || raw[5].empty() || raw[2].empty())) {
            ho::net::PumpAllSlots();
            Sleep(2);
        }
        Sleep(50);
        ho::net::PumpAllSlots();
        const auto after = ho::net::GetRelayStats(2);
        const bool same = raw[4].size() == 1 && raw[5].size() == 1 && raw[2].size() == 1 && raw[4][0] == good &&
                          raw[5][0] == good && raw[2][0] == good && raw[3].empty();
        Check(same, "player 2's input packet reached the host and players 3 and 4 unchanged (seq, time, id), not player 2");
        Check(after.spoofDropped == before.spoofDropped + 1 && after.relayedRaw == before.relayedRaw + 2,
              "an input packet with another player's id is dropped at the host, not relayed");
        ho::Logf("  %s: raw input relay: host got %zu, player 3 got %zu, player 4 got %zu (byte-identical: %s), sender got "
                 "%zu; spoofed packet dropped (%llu), relayed %llu",
                 same ? "ok" : "FAIL", raw[2].size(), raw[4].size(), raw[5].size(), same ? "yes" : "no", raw[3].size(),
                 static_cast<unsigned long long>(after.spoofDropped - before.spoofDropped),
                 static_cast<unsigned long long>(after.relayedRaw - before.relayedRaw));
        ho::net::SetRawSink(nullptr);
        RunChunk(L, "5th refused, leave, join mid-session, save to the joiner", kFourFullLeaveJoin);
        RunChunk(L, "Bye (normal quit) vs Lost", kFourByeLost);
    }
    lua_close(L);
    ho::lua::Shutdown();
    std::error_code ec;
    fs::remove_all(dir, ec);
}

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
    RunChunk(A, "0.6.0-dev (protocol 7) vs stage-1 0.6.0-dev, 0.5.0, 0.4.0, 0.3.1, 0.2.1 (refused) and 0.6.1 (same protocol, accepted)", kModVersion);
    RunChunk(A, "handshake timeout", kHandshakeTimeout);
    RunChunk(A, "connect timeout", kConnectTimeout);
    RunChunk(A, "peer stall (soft) and timeout (PeerTimeoutMs non-zero)", kStall);
    RunChunk(A, "no peer timeout (PeerTimeoutMs 0, decision 10)", kNoPeerTimeout);
    RunChunk(A, "0.5.0: last guest gone -> host Hosting (0 guests) -> guest joins again", kRejoin);
    RunChunk(A, "own main-loop pause", kOwnPause);
    RunChunk(A, "HeroFire pairing and forcing (0.4.1, decision 18)", kFirePairing);
    RunChunk(A, "late Hello (host loop paused)", kLateHello);
    RunChunk(A, "Host while hosting / connected = no-op (0.3.1)", kHostNoop);
    lua_close(A);

    TestFourPlayers(sessionLuaPath);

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
