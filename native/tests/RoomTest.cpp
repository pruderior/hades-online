// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// [10] M2 stage 1 (DESIGN.md 6.1 decision 21): follow the host's map.
//   10a the lenient codec (functions left out, heroes dropped at the top level,
//       deep tables) and IsExcludedRunKey;
//   10b the real scripts/net/SyncRoom.lua (with Online.lua, Session.lua) and
//       stubbed game / coop functions, over real ENet transports:
//       host: LoadMap captures CurrentRun, the map load sends RoomState + the
//       run to every guest (a second guest included), RoomRequest re-sends to
//       that guest only, enemy health +50% per extra player;
//       guest: the received run replaces CurrentRun and keeps this PC's hero and
//       the puppets, LoadMap with the host's map, gates (doors, window, House
//       doors, encounter), downed rule (KillHero -> down, next map -> 50%),
//       new run (StartNewRun's own hero), the host's death (run over).
#include <windows.h>

#include <lua.hpp>

#include <cstring>
#include <string>

#include "Log.h"
#include "TestUtil.h"
#include "lua/LuaBindings.h"
#include "lua/LuaCodec.h"
#include "net/Slots.h"
#include "save/RunTransfer.h"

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

// 10a: the codec options on a CurrentRun-like table.
const char *kCodec = R"LUA(
    local deep = {}
    local t = deep
    for i = 1, 60 do t.next = { i = i } t = t.next end
    local run = {
        Hero = { Name = "me" }, Hero2 = { Name = "puppet" }, CoopWorkaroundMainHero = {},
        LootTypeHistory = {}, LootTypeHistoryCoopPlayer1 = { Zeus = 1 }, LootTypeHistoryCoopPlayer3 = {},
        CurrentRoom = { Name = "A_Combat01", Encounter = { Name = "Generated", SpawnWaves = { { Spawns = { 1, 2, 3 } } } },
            OnUsed = function() end },
        RoomHistory = { { Name = "RoomOpening" }, { Name = "A_Combat02" } },
        Money = 120, Deep = deep, Fn = print, [print] = 1,
    }
    local info, err = OnlineRunCapture(run)
    if not info then return false, "capture: " .. tostring(err) end
    -- round trip through the codec with the same options as the guest
    local cyc = {} cyc.self = cyc
    local bad = { OnlineRunCapture({ Loop = cyc }) }
    if bad[1] then return false, "cyclic table accepted" end
    return true, string.format("capture %d bytes, %d values left out (functions, function keys; the heroes and "
        .. "*CoopPlayerN tables are dropped too), %.2f ms; a cyclic table is refused: %s", info.size, info.skipped, info.ms,
        tostring(bad[2]))
)LUA";

// 10b helpers: stubbed game and coop functions, the real Online.lua / SyncRoom.lua.
const char *kStubs = R"LUA(
    local base = OnlineModDir() .. "/scripts/net/"
    calls = { loadMap = {}, blocks = {}, text = {}, base = {} }
    -- coop fakes (the real ones need the whole game)
    CP = { main = nil }
    function CP.GetMainHero() return CP.main end
    function CP.SetMainHero(h) CP.main = h end
    HC = { default = nil }
    local RunMT = { __index = function(t, k) if k == "Hero" then return HC.default end end }
    function HC.InitRunHook()
        HC.default = rawget(CurrentRun, "Hero")
        rawset(CurrentRun, "Hero", nil)
        setmetatable(CurrentRun, RunMT)
    end
    function HC.GetDefaultHero() return HC.default end
    local fakes = {
        ["../coop/CoopPlayers.lua"] = CP, ["../coop/HeroContext.lua"] = HC,
        ["../coop/HeroEx.lua"] = { GetWeapon = function(h) for k in pairs(h.Weapons or {}) do return k end end },
        ["../coop/hooks/LootHooks.lua"] = { InitRunHooks = function() calls.lootInit = (calls.lootInit or 0) + 1 end },
    }
    local cache = {}
    function ModRequire(p)
        if fakes[p] then return fakes[p] end
        if cache[p] == nil then cache[p] = assert(loadfile(base .. p))() end
        return cache[p]
    end
    -- 0.6.8: the tests' own rules (defaults), never this PC's multiplayer settings file
    function OnlineSettingsRead() return nil end
    function OnlineSettingsWrite() return true end
    -- trigger registration (Deferred.WhenDefined needs these as functions)
    handlers = { load = {}, pre = {} }
    function OnAnyLoad(t) table.insert(handlers.load, t[1]) end
    function OnPreThingCreation(t) table.insert(handlers.pre, t[1]) end
    function OnMenuOpened(t) end
    function MainMenuAPIAddGamemode() end
    function SetTempRuntimeData() end
    function GetTempRuntimeData() return true, nil end
    function GetConfigOptionValue() return false end
    -- game functions
    thread = function(f, ...) return f(...) end
    wait = function() end
    RoomThreadName = "RoomThread"
    GameState = {}
    RoomData = { RoomOpening = {}, A_Combat01 = {}, A_Combat02 = {} }
    DeathLoopData = { DeathArea = {}, RoomPreRun = {} }
    for _, n in ipairs({ "ClearEffect", "StopCurrentStatusAnimation", "RemoveRallyHealth", "CheckDoorHealTrait",
        "ResetObjectives", "killTaggedThreads", "killWaitUntilThreads", "SetPlayerVulnerable", "SetPlayerInvulnerable",
        "SetAnimation", "StopSound", "Destroy" }) do
        _G[n] = function() end
    end
    function GetEquippedWeaponTraitIndex() return 1 end
    function AddInputBlock(a) calls.blocks[a.Name] = true end
    function RemoveInputBlock(a) calls.blocks[a.Name] = nil end
    function CreateScreenObstacle() return 77 end
    function CreateTextBox(a) table.insert(calls.text, a.Text) end
    function LoadMap(a) table.insert(calls.loadMap, a.Name) end
    function EndRun(run) calls.endRun = (calls.endRun or 0) + 1 CurrentRun = nil end
    function StartNewRun(prev)
        calls.startNewRun = (calls.startNewRun or 0) + 1
        CurrentRun = { Hero = { Name = "fresh", Health = 50, MaxHealth = 50, Weapons = { SwordWeapon = true }, Traits = {} },
            Hero2 = { Name = "puppet (recreated)" } }
        HC.InitRunHook()
        CP.SetMainHero(HC.default)
        return CurrentRun
    end
    -- the functions SyncRoom wraps: record base calls
    for _, n in ipairs({ "StartOver", "HandleDeath", "LeaveRoom", "DeathAreaSwitchRoom", "AttemptUseDoor", "UseEscapeDoor",
        "LeaveRoomWithNoDoor", "StartEncounter", "SetupPreActivatedEnemies", "HandleSecretSpawns", "DoUnlockRoomExits",
        "UnlockRoomExits", "SpawnRoomReward", "KillHero" }) do
        _G[n] = function() calls.base[n] = (calls.base[n] or 0) + 1 end
    end
    function SetupEnemyObject(e) calls.base.SetupEnemyObject = (calls.base.SetupEnemyObject or 0) + 1 e.Health = e.MaxHealth end
    Online = ModRequire "Online.lua"
    SyncRoom = ModRequire "SyncRoom.lua"
    SyncRoom.Init()
    function fireLoad(map) for _, h in ipairs(handlers.load) do h({ name = map }) end end
    function firePre() for _, h in ipairs(handlers.pre) do h({}) end end
    function tick() Online.Ticker.Run("test") end
    function pump(sessions, ms, cond)
        local deadline = OnlineTimeMs() + ms
        while OnlineTimeMs() < deadline do
            for _, s in ipairs(sessions) do if type(s) == "function" then s() else s:Tick() end end
            if cond and cond() then return true end
            OnlineSleep(2)
        end
        return cond == nil
    end
    Session = ModRequire "Session.lua"
    return true, "Online.lua + SyncRoom.lua loaded with stubbed game and coop functions"
)LUA";

// 10b host: two raw guests (slots 3, 4) receive the run; RoomRequest goes to one.
const char *kHost = R"LUA(
    local got = { [3] = {}, [4] = {} }
    local guests = {}
    for _, slot in ipairs({ 3, 4 }) do
        local g = Session.new{ slot = slot, tag = "guest " .. slot, stashKey = false }
        g.onMessage = function(s, t, d)
            if t == "RoomState" then got[slot].meta = d end
            if t == "RunOffer" or t == "RunChunk" then
                local st = OnlineRunReceive(slot, t, d)
                if st.state == "complete" then got[slot].run = OnlineRunTake(slot) got[slot].n = (got[slot].n or 0) + 1 end
            end
        end
        guests[slot] = g
    end
    assert(Online.Session:Host(39151, "127.0.0.1"))
    guests[3]:Join("127.0.0.1", 39151)
    guests[4]:Join("127.0.0.1", 39151)
    if not pump({ tick, guests[3], guests[4] }, 4000, function() return guests[3]:IsConnected() and guests[4]:IsConnected()
        and #Online.Session:RemotePlayerIds() == 2 end) then return false, "guests not connected" end
    -- the host is in a run; its CurrentRun with the fork's context metatable
    CurrentRun = { Hero = { Name = "host hero" }, Hero2 = { Name = "puppet" }, LootTypeHistoryCoopPlayer1 = { Zeus = 1 },
        CurrentRoom = { Name = "A_Combat01", Encounter = { Name = "Generated" } }, RoomHistory = { { Name = "RoomOpening" } },
        Money = 77 }
    HC.InitRunHook()
    firePre() -- installs the wrappers (after the "fork's" hooks)
    fireLoad("RoomOpening")
    -- enemy health: 3 players -> x2
    local e = { Name = "PunchingBagUnit", MaxHealth = 100 }
    fireLoad("A_Combat01")
    SetupEnemyObject(e, CurrentRun)
    local pot = { Name = "Breakable", MaxHealth = 1 }
    SetupEnemyObject(pot, CurrentRun)
    -- a door: RoomLeave, then LoadMap captures, the map load sends
    LeaveRoom(CurrentRun, { Room = { Name = "A_Combat02" } })
    CurrentRun.CurrentRoom = { Name = "A_Combat02", Encounter = { Name = "Generated" } }
    table.insert(CurrentRun.RoomHistory, { Name = "A_Combat01" })
    LoadMap({ Name = "A_Combat02", ResetBinks = true })
    fireLoad("A_Combat02")
    pump({ tick, guests[3], guests[4] }, 3000, function() return got[3].run and got[4].run end)
    local r = got[3].run
    if not (r and got[4].run) then return false, "a guest got no run" end
    if got[3].meta.map ~= "A_Combat02" or got[3].meta.kind ~= "room" then
        return false, "meta " .. tostring(got[3].meta.map) .. " " .. tostring(got[3].meta.kind)
    end
    if r.Hero ~= nil or r.Hero2 ~= nil or r.LootTypeHistoryCoopPlayer1 ~= nil or r.Money ~= 77
        or r.CurrentRoom.Name ~= "A_Combat02" or #r.RoomHistory ~= 2 then
        return false, "run content wrong"
    end
    -- RoomRequest from guest 4 (on another map): only guest 4 gets it again
    local n3, n4 = got[3].n, got[4].n
    guests[4]:Send("RoomRequest", { map = "RoomOpening" }, true)
    pump({ tick, guests[3], guests[4] }, 2000, function() return got[4].n == n4 + 1 end)
    pump({ tick, guests[3], guests[4] }, 200)
    local reqOk = got[4].n == n4 + 1 and got[3].n == n3
    guests[3]:Send("RoomRequest", { map = "A_Combat02" }, true) -- same map: nothing
    pump({ tick, guests[3], guests[4] }, 300)
    local sameOk = got[3].n == n3
    for _, g in pairs(guests) do g:Leave() end
    Online.Session:Leave("test")
    if calls.base.LeaveRoom ~= 1 or calls.base.SetupEnemyObject ~= 2 then return false, "base functions not called" end
    if e.MaxHealth ~= 200 or e.Health ~= 200 or pot.MaxHealth ~= 1 then
        return false, string.format("enemy health %s/%s, pot %s", tostring(e.Health), tostring(e.MaxHealth), tostring(pot.MaxHealth))
    end
    if not reqOk or not sameOk then return false, "RoomRequest: " .. tostring(reqOk) .. " / same map " .. tostring(sameOk) end
    return true, string.format("2 guests got RoomState A_Combat02 [room] + run (%s bytes; no Hero/Hero2/CoopPlayer1 keys, "
        .. "2 rooms in history); RoomRequest -> resent to that guest only, same map -> nothing; enemy 100 -> 200 HP "
        .. "(3 players), pot unchanged", tostring(got[3].meta.size))
)LUA";

// 10b guest: a raw host (slot 2) sends RoomState + runs; Online.Session (slot 1) follows.
const char *kGuest = R"LUA(
    host = Session.new{ slot = 2, tag = "raw host", stashKey = false }
    assert(host:Host(39152, "127.0.0.1"))
    assert(Online.Session:Join("127.0.0.1", 39152))
    if not pump({ tick, host }, 4000, function() return Online.Session:IsConnected() and host:IsConnected() end) then
        return false, "not connected"
    end
    local me = { Name = "guest hero", Health = 40, MaxHealth = 50, Weapons = { SwordWeapon = true },
        Traits = { { Name = "SwordConsecrationTrait" } } }
    CurrentRun = { Hero = me, Hero2 = { Name = "puppet of the host" }, LootTypeHistoryCoopPlayer1 = { Ares = 1 },
        CurrentRoom = { Name = "RoomOpening" }, RoomHistory = {} }
    HC.InitRunHook()
    CP.SetMainHero(me)
    firePre()
    fireLoad("RoomOpening") -- the guest's own first map: asks the host (RoomRequest)
    -- gates while following
    AttemptUseDoor({}) UseEscapeDoor({}) DeathAreaSwitchRoom({}, { Name = "RoomPreRun" }) LeaveRoom(CurrentRun, {})
    StartEncounter(CurrentRun, CurrentRun.CurrentRoom) SpawnRoomReward() DoUnlockRoomExits()
    local gated = (calls.base.AttemptUseDoor or 0) + (calls.base.UseEscapeDoor or 0) + (calls.base.DeathAreaSwitchRoom or 0)
        + (calls.base.LeaveRoom or 0) + (calls.base.StartEncounter or 0) + (calls.base.SpawnRoomReward or 0)
        + (calls.base.DoUnlockRoomExits or 0)
    if gated ~= 0 then return false, "a gated function ran " .. gated .. " time(s)" end
    local texts = #calls.text
    -- downed rule
    me.Health = 0
    KillHero(me, {})
    if calls.base.KillHero or not me.IsDead or not calls.blocks.HadesOnlineDowned then
        return false, "downed: base " .. tostring(calls.base.KillHero) .. " dead " .. tostring(me.IsDead)
    end
    -- the host goes to the next room
    local function send(kind, map, room)
        local run = { CurrentRoom = { Name = room or map, LocationText = "Location_Tartarus" }, RoomHistory = { { Name = "RoomOpening" } },
            Money = 5, Hero = { Name = "host hero" }, Hero2 = { Name = "puppet of the guest on the host" } }
        local info = assert(OnlineRunCapture(run))
        host:Send("RoomState", { id = info.id, map = map, kind = kind, room = room or map, size = info.size }, true)
        assert(OnlineRunSend(2))
        local before = #calls.loadMap
        pump({ tick, host }, 3000, function() return #calls.loadMap > before end)
        fireLoad(map)
        return calls.loadMap[#calls.loadMap]
    end
    host:Send("RoomLeave", { kind = "room", map = "A_Combat01" }, true)
    pump({ tick, host }, 300)
    local leaveText = calls.text[#calls.text]
    local m1 = send("room", "A_Combat01")
    local hero1 = HC.GetDefaultHero()
    local stood = hero1 == me and not me.IsDead and me.Health == 25 and not calls.blocks.HadesOnlineDowned
    local kept = rawget(CurrentRun, "Hero2") and rawget(CurrentRun, "Hero2").Name == "puppet of the host"
        and rawget(CurrentRun, "LootTypeHistoryCoopPlayer1").Ares == 1 and CurrentRun.Money == 5
        and CurrentRun.Hero == me and rawget(CurrentRun, "Hero") == nil
    -- a new run: this PC's own hero from StartNewRun
    local m2 = send("newrun", "RoomOpening")
    local fresh = HC.GetDefaultHero()
    local newOk = calls.startNewRun == 1 and calls.endRun == 1 and fresh ~= me and fresh.Name == "fresh"
        and CurrentRun.Hero == fresh and rawget(CurrentRun, "Hero2").Name == "puppet (recreated)"
    -- the host died: run over
    local m3 = send("death", "DeathArea", "A_Combat01")
    local deadOk = fresh.IsDead == true and fresh.Health == fresh.MaxHealth
    -- the House: doors still gated
    DeathAreaSwitchRoom({}, { Name = "RoomPreRun" })
    host:Leave()
    pump({ tick }, 300)
    local after = Online.Session.state
    Online.Session:Leave("test")
    if leaveText ~= "The host is moving to the next room..." then return false, "RoomLeave text " .. tostring(leaveText) end
    if not (m1 == "A_Combat01" and m2 == "RoomOpening" and m3 == "DeathArea") then
        return false, string.format("LoadMap %s %s %s", tostring(m1), tostring(m2), tostring(m3))
    end
    if not stood then return false, string.format("stand up: health %s dead %s", tostring(me.Health), tostring(me.IsDead)) end
    if not kept then return false, "run adoption kept the wrong keys" end
    if not newOk then return false, "new run: StartNewRun " .. tostring(calls.startNewRun) end
    if not deadOk then return false, "host death: hero dead " .. tostring(fresh.IsDead) end
    if (calls.base.DeathAreaSwitchRoom or 0) ~= 0 then return false, "House door not gated" end
    return true, string.format("gates: 7 calls blocked (%d text(s) '%s'); KillHero -> down; RoomLeave text; follows "
        .. "A_Combat01 (stood up 25/50, hero/puppet/loot history kept, the host's Money), RoomOpening [newrun] (own "
        .. "StartNewRun hero), DeathArea [death] (run over); session %s after the host left", texts,
        tostring(calls.text[1]), after)
)LUA";

} // namespace

namespace ho::test {

void TestRoom() {
    ho::Logf("[10] M2 stage 1: follow the host's map (lenient codec, SyncRoom.lua host and guest over ENet)");
    Check(ho::run::IsExcludedRunKey("Hero") && ho::run::IsExcludedRunKey("Hero3") &&
              ho::run::IsExcludedRunKey("CoopWorkaroundMainHero") &&
              ho::run::IsExcludedRunKey("LootTypeHistoryCoopPlayer1") && !ho::run::IsExcludedRunKey("Heroes") &&
              !ho::run::IsExcludedRunKey("Hero5") && !ho::run::IsExcludedRunKey("LootTypeHistory") &&
              !ho::run::IsExcludedRunKey("CurrentRoom"),
          "IsExcludedRunKey: Hero, Hero2..4, CoopWorkaroundMainHero, *CoopPlayerN; not Heroes/Hero5/LootTypeHistory");
    ho::lua::ResetForTest();
    ho::run::ResetForTest();
    lua_State *L = NewState();
    RunChunk(L, "lenient codec on a CurrentRun-like table", kCodec);
    lua_close(L);

    ho::net::CloseAllSlots();
    lua_State *H = NewState();
    if (RunChunk(H, "load scripts (host)", kStubs))
        RunChunk(H, "host: capture at LoadMap, send after the load, RoomRequest, enemy health", kHost);
    lua_close(H);
    ho::lua::Shutdown();
    ho::lua::ResetForTest();
    ho::run::ResetForTest();

    lua_State *G = NewState();
    if (RunChunk(G, "load scripts (guest)", kStubs))
        RunChunk(G, "guest: follow, keep the hero, gates, downed, new run, host death", kGuest);
    lua_close(G);
    ho::lua::Shutdown();
    ho::lua::ResetForTest();
    ho::run::ResetForTest();
}

} // namespace ho::test
