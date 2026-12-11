// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// [11] M2 stage 2 (DESIGN.md 6.1 decisions 21, 22): the pure-logic parts of the
// enemy mirroring, scripts/net/EnemyLogic.lua (real file, real Lua 5.2):
//   11a net id table (host assigns, guest maps, never reused after a new map);
//   11b EnemySnap encode / decode (rounding, malformed payloads refused) and its
//       size through the real codec (OnlineSend's byte count path is the same
//       encoder);
//   11c interpolation track + host clock estimate: a host enemy moving on a
//       known path, snapshots at 15 Hz with 0..40 ms network jitter, the guest
//       renders 100 ms behind: position error stays small; out-of-order and
//       duplicate samples; extrapolation and hold;
//   11d EnemyHit ledger and the value distribution used in the logs;
//   11e SyncEnemy.lua and the changed SyncRoom.lua compile.
#include <windows.h>

#include <lua.hpp>

#include <cstring>
#include <string>

#include "Log.h"
#include "TestUtil.h"
#include "lua/LuaBindings.h"

using ho::test::Check;

namespace {

lua_State *NewState() {
    lua_State *L = luaL_newstate();
    luaL_openlibs(L);
    ho::lua::Register(L);
    return L;
}

bool RunChunk(lua_State *L, const char *name, const char *code) {
    if (luaL_loadbuffer(L, code, std::strlen(code), name) != LUA_OK || lua_pcall(L, 0, 2, 0) != LUA_OK) {
        const char *err = lua_tostring(L, -1);
        Check(false, std::string(name) + " Lua error: " + (err ? err : "?"));
        ho::Logf("  FAIL: %s: Lua error: %s", name, err ? err : "?");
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

const char *kLoad = R"LUA(
    EL = assert(loadfile(OnlineModDir() .. "/scripts/net/EnemyLogic.lua"))()
    return true, "EnemyLogic.lua loaded"
)LUA";

const char *kIds = R"LUA(
    local ids = EL.NewIds()
    local a, na = ids:Assign(1001)
    local b = ids:Assign(1002)
    local a2, na2 = ids:Assign(1001)
    if not (a == 1 and na and b == 2 and a2 == 1 and not na2) then return false, "assign" end
    if ids:Local(2) ~= 1002 or ids:Net(1001) ~= 1 or ids:Count() ~= 2 then return false, "lookup" end
    if ids:Remove(1) ~= 1001 or ids:Net(1001) ~= nil or ids:Count() ~= 1 then return false, "remove" end
    ids:Clear()
    local c = ids:Assign(1001)
    if c ~= 3 or ids:Count() ~= 1 then return false, "after Clear the counter goes on: got " .. tostring(c) end
    -- guest side: map, remap a net id to another unit, a unit to another net id
    local g = EL.NewIds()
    g:Map(7, 500) g:Map(8, 501)
    g:Map(7, 502)              -- net 7 is now unit 502 (500 forgotten)
    g:Map(9, 501)              -- unit 501 is now net 9 (8 forgotten)
    if g:Net(500) ~= nil or g:Local(7) ~= 502 or g:Local(8) ~= nil or g:Local(9) ~= 501 or g:Count() ~= 2 then
        return false, "guest remap"
    end
    local nets = table.concat(g:Nets(), ",")
    if nets ~= "7,9" then return false, "nets " .. nets end
    return true, "host assigns 1,2, same unit -> same id, removed / cleared ids are never reused (next 3); guest remaps both ways"
)LUA";

const char *kCodec = R"LUA(
    local list = {
        { n = 1, x = 100.4, y = -200.6, a = 361.2, h = 157.5, hb = 0 },
        { n = 2, x = 0, y = 0, a = -90, h = 12.34, hb = 45 },
    }
    local flat = EL.EncodeSnap(list)
    if #flat ~= 12 then return false, "length " .. #flat end
    local back = assert(EL.DecodeSnap(flat))
    local e = back[1]
    if not (e.n == 1 and e.x == 100 and e.y == -201 and e.a == 1 and e.h == 157.5 and e.hb == 0) then
        return false, string.format("entry 1: %s %s %s %s %s %s", e.n, e.x, e.y, e.a, e.h, e.hb)
    end
    e = back[2]
    if not (e.a == 270 and e.h == 12.3 and e.hb == 45) then return false, "entry 2: angle/health rounding" end
    local bad1 = { EL.DecodeSnap({ 1, 2, 3 }) }
    local bad2 = { EL.DecodeSnap({ 1, 2, 3, 4, 5, "x" }) }
    local bad3 = { EL.DecodeSnap("nope") }
    if bad1[1] or bad2[1] or bad3[1] then return false, "malformed payload accepted" end
    -- size of a realistic batch (20 enemies) through the real codec
    local many = {}
    for i = 1, 20 do many[i] = { n = i + 300, x = 1500 + i * 37.3, y = -900 + i * 11.1, a = i * 17, h = 240 - i, hb = i % 3 == 0 and 60 or 0 } end
    local size = OnlineEncodedSize({ t = 123456789, r = 12, s = EL.EncodeSnap(many), p = 1 })
    if not size or size > 600 then return false, "20 enemies encode to " .. tostring(size) .. " bytes" end
    return true, string.format("6 numbers per enemy, whole units/degrees, health 0.1; 3 malformed payloads refused (%s | %s | %s); "
        .. "20 enemies = %d bytes msgpack", tostring(bad1[2]), tostring(bad2[2]), tostring(bad3[2]), size)
)LUA";

const char *kInterp = R"LUA(
    -- the host's enemy: a figure path, 250 units/s, turning
    local function pos(t)
        local s = t / 1000
        return 1000 + 400 * math.cos(s * 0.625), 500 + 250 * math.sin(s * 1.25), (s * 36) % 360
    end
    local clock = EL.NewClock()
    local track = EL.NewTrack(12, 120)
    local hostOffset = 54321      -- the guest's clock runs this far ahead of the host's
    local seed = 12345
    local function rnd() seed = (seed * 1103515245 + 12345) % 2147483648 return seed / 2147483648 end
    local inflight = {}
    local errs = EL.NewDist(4096)
    local modes = {}
    local maxErr = 0
    for hostT = 0, 20000, 1000 / 15 do
        local x, y, a = pos(hostT)
        -- one-way delay 30 ms + jitter 0..40 ms, 2% loss
        if rnd() > 0.02 then
            inflight[#inflight + 1] = { arrive = hostT + hostOffset + 30 + rnd() * 40, t = hostT, x = x, y = y, a = a }
        end
    end
    table.sort(inflight, function(p, q) return p.arrive < q.arrive end)
    local i = 1
    for now = hostOffset, hostOffset + 20000, 16 do
        while inflight[i] and inflight[i].arrive <= now do
            local m = inflight[i]
            clock:Update(m.t, now)
            track:Push(clock:Local(m.t, now), m.x, m.y, m.a)
            i = i + 1
        end
        local rt = now - 100
        local x, y, a, mode = track:Sample(rt)
        if x and now > hostOffset + 1000 then
            modes[mode] = (modes[mode] or 0) + 1
            -- the error against where the host's enemy really was at the rendered host time
            local hx, hy = pos(rt - (clock.offset or hostOffset))
            local e = math.sqrt((x - hx) ^ 2 + (y - hy) ^ 2)
            errs:Add(e)
        end
    end
    local offErr = math.abs((clock.offset or 0) - (hostOffset + 30))
    if errs:Pct(0.95) > 6 or errs.max > 25 or offErr > 15 then
        return false, string.format("error %s, clock offset off by %.1f ms", errs:Text(), offErr)
    end
    -- out of order, duplicates, extrapolation, hold, before
    local tr = EL.NewTrack(4, 100)
    tr:Push(100, 10, 0, 350) tr:Push(0, 0, 0, 340) tr:Push(200, 20, 10, 10) tr:Push(100, 10, 0, 350)
    if tr:Count() ~= 3 then return false, "duplicate sample kept" end
    local x, y, a, m = tr:Sample(150)
    if not (math.abs(x - 15) < 1e-9 and math.abs(y - 5) < 1e-9 and math.abs(a - 0) < 1e-9 and m == "interp") then
        return false, string.format("interp %s %s %s %s", x, y, a, m)
    end
    x, y, a, m = tr:Sample(250)
    if not (math.abs(x - 25) < 1e-9 and m == "extrap") then return false, "extrap " .. tostring(x) .. " " .. tostring(m) end
    x, y, a, m = tr:Sample(400)
    if not (x == 20 and m == "hold") then return false, "hold" end
    x, y, a, m = tr:Sample(-5)
    if not (x == 0 and m == "before") then return false, "before" end
    for k = 1, 10 do tr:Push(1000 + k, k, 0, 0) end
    if tr:Count() ~= 4 then return false, "track not capped" end
    return true, string.format("15 Hz, 30..70 ms delay, 2%% loss, render 100 ms behind: error vs the host's path %s "
        .. "(modes interp %d extrap %d hold %d); host clock offset within %.1f ms; out-of-order / duplicate / "
        .. "extrapolate / hold / before / cap", errs:Text(), modes.interp or 0, modes.extrap or 0, modes.hold or 0, offErr)
)LUA";

const char *kLedger = R"LUA(
    local L = EL.NewLedger()
    L:Count(2, "sent", 20) L:Count(2, "sent", 25.5) L:Count(2, "applied", 20) L:Count(2, "refused", 25.5)
    L:Count(3, "puppet", 0) L:Count(3, "unknown", 7)
    local n, amt = L:Get(2, "sent")
    local tn = L:Get(nil, "sent")
    if n ~= 2 or amt ~= 45.5 or tn ~= 2 then return false, "sent" end
    local an = L:Get(2, "applied")
    local rn = L:Get(2, "refused")
    if an + rn ~= n then return false, "sent = applied + refused" end
    local text = L:Text(2)
    if text ~= "sent 2 (45.5), applied 1 (20), refused 1 (25.5)" then return false, "text: " .. text end
    local d = EL.NewDist(8)
    for v = 1, 100 do d:Add(v) end
    if d.n ~= 100 or d.max ~= 100 or math.abs(d:Mean() - 50.5) > 1e-9 then return false, "dist" end
    -- the kept window is the last 8 values (93..100)
    if d:Pct(0.95) ~= 100 or d:Pct(0.01) ~= 93 then return false, "dist window " .. d:Pct(0.01) end
    local delta = EL.AngleDelta(350, 10)
    if delta ~= 20 or EL.AngleDelta(10, 350) ~= -20 or EL.AngleDelta(0, 180) ~= 180 then return false, "angle delta" end
    return true, "per player and total: " .. L:Text() .. "; distribution n/mean/p95/max over a window; angle deltas"
)LUA";

const char *kCompile = R"LUA(
    local base = OnlineModDir() .. "/scripts/net/"
    for _, f in ipairs({ "SyncEnemy.lua", "SyncRoom.lua", "EnemyLogic.lua" }) do
        local chunk, err = loadfile(base .. f)
        if not chunk then return false, f .. ": " .. tostring(err) end
    end
    return true, "SyncEnemy.lua, SyncRoom.lua, EnemyLogic.lua compile"
)LUA";

} // namespace

namespace ho::test {

void TestEnemy() {
    ho::Logf("[11] M2 stage 2: enemy mirroring logic (EnemyLogic.lua)");
    lua_State *L = NewState();
    if (RunChunk(L, "load", kLoad)) {
        RunChunk(L, "11a net id table", kIds);
        RunChunk(L, "11b EnemySnap codec", kCodec);
        RunChunk(L, "11c interpolation + host clock", kInterp);
        RunChunk(L, "11d hit ledger, distribution", kLedger);
        RunChunk(L, "11e compile", kCompile);
    }
    lua_close(L);
}

} // namespace ho::test
