// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Session handshake between two in-process transports, running the mod's own
// scripts/net/Session.lua: success, app messages, heartbeat RTT, restore after a
// Lua state is recreated, peer loss, version mismatch, handshake timeout,
// connect timeout.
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
    for _, case in ipairs({ { protocol = 1 }, { protocol = 999 }, { mod = "9.9.9" }, { build = "scripts-0000000000000000" } }) do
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
    return true, "rejected 4 mismatches (incl. protocol 1 = pre-facing build); guest errors: " .. table.concat(results, " | ")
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
    RunChunk(A, "handshake timeout", kHandshakeTimeout);
    RunChunk(A, "connect timeout", kConnectTimeout);
    lua_close(A);
    ho::lua::Shutdown();
}

} // namespace ho::test
