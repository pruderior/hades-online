// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Native self-test, no game needed:
//   1. codec: exact msgpack bytes for known values, Lua round-trips, malformed
//      and random input must be rejected without crashing;
//   2. transport: two ENet transports on 127.0.0.1 exchange bytes (ordering,
//      both directions, disconnect detection, port-in-use error); 2b. a full
//      incoming queue drops only unreliable messages (decision 8);
//   3. the mod's own SelfTest.lua, run against the same Online* bindings the
//      game gets;
//   0. the engine-Lua shim: binding by symbol name (all-or-nothing), using a
//      resolver over the real lua52.dll exports;
//   4. input frames: wire format, redundancy, jitter buffer, injection, demo
//      driver, echo loop, routing over the session slot (tests/InputTest.cpp);
//   5. session handshake with scripts/net/Session.lua (tests/SessionTest.cpp);
//   6. every mod Lua file compiles; OnlineLoadModFile;
//   7. dev save-slot guard rules (dev/SaveGuardRules.cpp).
// The shim table (lua/LuaApi.h) is bound to the real Lua 5.2 library here; in
// the game the same table is bound to the engine's Lua by PDB symbol.
// Usage: net_selftest.exe [path\to\SelfTest.lua]
#include <winsock2.h>
#include <windows.h>

#include <lua.hpp>

#include <cstdio>
#include <cmath>
#include <cstring>
#include <memory>
#include <random>
#include <string>
#include <vector>

#include "Log.h"
#include "app/Focus.h"
#include "input/InputModule.h"
#include "TestUtil.h"
#include "dev/SaveGuardRules.h"
#include "lua/LuaApi.h"
#include "lua/LuaBindings.h"
#include "lua/LuaCodec.h"
#include "net/ITransport.h"
#include "net/Slots.h"

namespace {
int gFailures = 0;
int gChecks = 0;
} // namespace

namespace ho::test {
void Check(bool cond, const std::string &what) {
    ++gChecks;
    if (!cond) {
        ++gFailures;
        ho::Logf("  FAIL: %s", what.c_str());
    }
}
int Failures() { return gFailures; }
int Checks() { return gChecks; }
} // namespace ho::test

namespace {

using ho::test::Check;

HMODULE gLuaDll = nullptr;
const char *gHideSymbol = nullptr;

uint64_t __cdecl DllResolver(const char *name) {
    if (gHideSymbol && strcmp(name, gHideSymbol) == 0)
        return 0;
    return reinterpret_cast<uint64_t>(GetProcAddress(gLuaDll, name));
}

void TestShim() {
    ho::Log::Write("[0] engine-Lua shim binding");
    gLuaDll = GetModuleHandleW(L"lua52.dll");
    Check(gLuaDll != nullptr, "lua52.dll loaded");
    std::vector<std::string> missing;
    gHideSymbol = "lua_next";
    const bool partial = ho::lua::BindApi(&DllResolver, missing);
    Check(!partial && !ho::lua::IsApiBound() && missing.size() == 1 && missing[0] == "lua_next",
          "a missing symbol leaves the shim unbound and is reported");
    Check(ho::lua::g_api.gettop == nullptr, "failed bind leaves the table untouched");
    ho::Logf("  ok: hiding lua_next -> bind refused, missing = {%s}", missing.empty() ? "" : missing[0].c_str());
    gHideSymbol = nullptr;
    const bool full = ho::lua::BindApi(&DllResolver, missing);
    Check(full && ho::lua::IsApiBound() && missing.empty(), "all shim symbols resolve by name");
    ho::Logf("  ok: all %zu shim symbols resolved by name from lua52.dll exports", ho::lua::ApiSlots().size());
    // a call through the table works
    lua_State *L = luaL_newstate();
    ho::lua::g_api.pushnumber(L, 42);
    Check(ho::lua::g_api.gettop(L) == 1 && ho::lua::g_api.tonumberx(L, -1, nullptr) == 42, "call through the shim");
    lua_close(L);
    // From here on the shim is bound to the same library as a static table.
    ho::lua::BindApi(ho::test::RealLuaApi());
    Check(ho::lua::IsApiBound(), "static table bind");
}

std::string Hex(const std::vector<uint8_t> &v) {
    std::string s;
    char b[4];
    for (uint8_t x : v) {
        snprintf(b, sizeof(b), "%02x ", x);
        s += b;
    }
    if (!s.empty())
        s.pop_back();
    return s;
}

// Evaluates a Lua expression, encodes the result, compares with expected hex.
void ExpectBytes(lua_State *L, const char *expr, const char *expectedHex) {
    const std::string chunk = std::string("return ") + expr;
    if (luaL_loadstring(L, chunk.c_str()) != LUA_OK || lua_pcall(L, 0, 1, 0) != LUA_OK) {
        Check(false, std::string("lua error for ") + expr + ": " + lua_tostring(L, -1));
        lua_settop(L, 0);
        return;
    }
    std::vector<uint8_t> out;
    std::string err;
    const bool ok = ho::codec::Encode(L, -1, out, err);
    const std::string got = ok ? Hex(out) : ("error: " + err);
    Check(got == expectedHex, std::string("encode ") + expr + " -> [" + got + "], expected [" + expectedHex + "]");
    lua_settop(L, 0);
}

void ExpectDecodeError(lua_State *L, std::vector<uint8_t> bytes, const char *what) {
    size_t pos = 0;
    std::string err;
    const int top = lua_gettop(L);
    const bool ok = ho::codec::Decode(L, bytes.data(), bytes.size(), pos, err);
    Check(!ok, std::string("decode must fail: ") + what);
    Check(lua_gettop(L) == top, std::string("stack balanced after failed decode: ") + what);
    if (!ok)
        ho::Logf("  ok: %-28s rejected (%s)", what, err.c_str());
    lua_settop(L, top);
}

void TestCodec() {
    ho::Log::Write("[1] codec");
    lua_State *L = luaL_newstate();
    luaL_openlibs(L);

    const int before = gFailures;
    ExpectBytes(L, "nil", "c0");
    ExpectBytes(L, "false", "c2");
    ExpectBytes(L, "true", "c3");
    ExpectBytes(L, "0", "00");
    ExpectBytes(L, "127", "7f");
    ExpectBytes(L, "128", "cc 80");
    ExpectBytes(L, "65535", "cd ff ff");
    ExpectBytes(L, "65536", "ce 00 01 00 00");
    ExpectBytes(L, "2^53", "cf 00 20 00 00 00 00 00 00");
    ExpectBytes(L, "-1", "ff");
    ExpectBytes(L, "-32", "e0");
    ExpectBytes(L, "-33", "d0 df");
    ExpectBytes(L, "-129", "d1 ff 7f");
    ExpectBytes(L, "-2^31", "d2 80 00 00 00");
    ExpectBytes(L, "1.5", "cb 3f f8 00 00 00 00 00 00");
    ExpectBytes(L, "-0.0", "cb 80 00 00 00 00 00 00 00");
    ExpectBytes(L, "'a'", "a1 61");
    ExpectBytes(L, "''", "a0");
    std::string str8 = "d9 20";
    for (int i = 0; i < 32; ++i)
        str8 += " 7a";
    ExpectBytes(L, "string.rep('z', 32)", str8.c_str());
    ExpectBytes(L, "{}", "80");
    ExpectBytes(L, "{1, 2}", "92 01 02");
    ExpectBytes(L, "{a = 1}", "81 a1 61 01");
    ExpectBytes(L, "{[2] = 'x'}", "81 02 a1 78");          // not 1..n -> map
    ExpectBytes(L, "{{}, {true}}", "92 80 91 c3");
    ho::Logf("  exact-byte vectors: %d checks, %s", gChecks, gFailures == before ? "all match" : "MISMATCH");

    // unsupported values
    {
        luaL_loadstring(L, "local t = {} t.self = t return t");
        lua_pcall(L, 0, 1, 0);
        std::vector<uint8_t> out;
        std::string err;
        Check(!ho::codec::Encode(L, -1, out, err), "cyclic table must be rejected");
        ho::Logf("  ok: cyclic table rejected (%s)", err.c_str());
        lua_settop(L, 0);
        lua_pushcfunction(L, [](lua_State *) { return 0; });
        out.clear();
        Check(!ho::codec::Encode(L, -1, out, err), "function must be rejected");
        ho::Logf("  ok: function rejected (%s)", err.c_str());
        lua_settop(L, 0);
    }

    // malformed input
    ExpectDecodeError(L, {}, "empty input");
    ExpectDecodeError(L, {0xc1}, "reserved tag 0xc1");
    ExpectDecodeError(L, {0xcd, 0x01}, "truncated uint16");
    ExpectDecodeError(L, {0xa5, 'a', 'b'}, "truncated fixstr");
    ExpectDecodeError(L, {0xdd, 0xff, 0xff, 0xff, 0xff}, "array32 of 4G elements");
    ExpectDecodeError(L, {0x81, 0xc0, 0x01}, "nil map key");
    ExpectDecodeError(L, {0x81, 0xcb, 0x7f, 0xf8, 0, 0, 0, 0, 0, 0, 0x01}, "NaN map key");
    {
        std::vector<uint8_t> deep(100, 0x91);
        deep.push_back(0xc0);
        ExpectDecodeError(L, deep, "100 nested arrays");
    }

    // random garbage must never crash
    std::mt19937 rng(12345);
    int accepted = 0;
    for (int i = 0; i < 50000; ++i) {
        std::vector<uint8_t> buf(rng() % 64);
        for (auto &b : buf)
            b = static_cast<uint8_t>(rng());
        size_t pos = 0;
        std::string err;
        if (ho::codec::Decode(L, buf.data(), buf.size(), pos, err)) {
            ++accepted;
            lua_pop(L, 1);
        }
        Check(lua_gettop(L) == 0, "stack balanced after random decode");
        if (lua_gettop(L) != 0)
            break;
    }
    ho::Logf("  ok: 50000 random buffers decoded without crash (%d happened to be valid msgpack)", accepted);

    // Lua-level round-trips through the same path the game uses
    ho::lua::Register(L);
    const char *roundTrip = R"(
        local function eq(a, b)
            if type(a) ~= type(b) then return false end
            if type(a) ~= 'table' then return a == b end
            for k, v in pairs(a) do if not eq(v, b[k]) then return false end end
            for k in pairs(b) do if a[k] == nil then return false end end
            return true
        end
        local cases = {
            { 1, 2, 3 }, { x = 1.25, y = -3, name = 'n' }, { 1, nil, 3 }, { [1] = 'a', [3] = 'c' },
            { 1e300, -1e-300, 2^63, -2^63, 2^64, 0.1 }, { true, false, { {}, { {} } } },
            { [true] = 'yes', [false] = 'no', [-1] = 'neg', [0] = 'zero' },
            { s = string.rep('\0\1\255', 30000) },
        }
        local n = 0
        for i, c in ipairs(cases) do
            local copy, bytes = OnlineCodecRoundTrip(c)
            if not copy or not eq(c, copy) then return 'case ' .. i .. ' failed: ' .. tostring(bytes) end
            n = n + 1
        end
        local big = {} for i = 1, 70000 do big[i] = i end
        local copy, bytes = OnlineCodecRoundTrip(big)
        if not copy or #copy ~= 70000 or copy[70000] ~= 70000 then return 'array32 case failed' end
        return 'ok: ' .. (n + 1) .. ' Lua round-trip cases equal (incl. 70000-element array, ' .. bytes .. ' bytes)'
    )";
    if (luaL_loadstring(L, roundTrip) != LUA_OK || lua_pcall(L, 0, 1, 0) != LUA_OK) {
        Check(false, std::string("round-trip script error: ") + lua_tostring(L, -1));
    } else {
        const std::string res = lua_tostring(L, -1);
        Check(res.rfind("ok:", 0) == 0, res);
        ho::Logf("  %s", res.c_str());
    }
    lua_close(L);
}

bool WaitFor(ho::net::ITransport &t, std::vector<ho::net::NetEvent> &log, ho::net::NetEvent::Type type,
             DWORD timeoutMs, ho::net::NetEvent *out = nullptr) {
    const ULONGLONG deadline = GetTickCount64() + timeoutMs;
    size_t seen = log.size();
    while (GetTickCount64() < deadline) {
        t.Poll(log);
        for (; seen < log.size(); ++seen) {
            if (log[seen].type == type) {
                if (out)
                    *out = log[seen];
                return true;
            }
        }
        Sleep(2);
    }
    return false;
}

void TestTransport() {
    ho::Log::Write("[2] ENet transport on 127.0.0.1:39117");
    using namespace ho::net;
    auto host = CreateEnetTransport();
    auto client = CreateEnetTransport();
    std::vector<NetEvent> hostLog, clientLog;

    Check(host->Host(39117, 4, "127.0.0.1"), "host on 39117: " + host->GetLastError());
    {
        auto clash = CreateEnetTransport();
        Check(!clash->Host(39117, 4, "127.0.0.1"), "second host on the same port must fail");
        ho::Logf("  ok: second Host() on the same port fails: %s", clash->GetLastError().c_str());
    }
    const ULONGLONG t0 = GetTickCount64();
    Check(client->Connect("127.0.0.1", 39117), "connect: " + client->GetLastError());
    NetEvent hostConn, clientConn;
    Check(WaitFor(*host, hostLog, NetEvent::Type::Connected, 3000, &hostConn), "host sees connect");
    Check(WaitFor(*client, clientLog, NetEvent::Type::Connected, 3000, &clientConn), "client sees connect");
    ho::Logf("  connected in %llu ms; host=%s client=%s", GetTickCount64() - t0, ToString(host->GetState()),
             ToString(client->GetState()));

    // 200 reliable messages client->host must arrive complete and in order
    constexpr int kCount = 200;
    for (int i = 0; i < kCount; ++i) {
        std::vector<uint8_t> payload(4 + (i % 50) * 37);
        memcpy(payload.data(), &i, 4);
        Check(client->Send(kAllPeers, kChannelReliable, true, std::move(payload)), "client send");
    }
    const ULONGLONG deadline = GetTickCount64() + 5000;
    std::vector<NetEvent> received;
    while (received.size() < kCount && GetTickCount64() < deadline) {
        std::vector<NetEvent> evs;
        host->Poll(evs);
        for (auto &e : evs)
            if (e.type == NetEvent::Type::Message)
                received.push_back(std::move(e));
        Sleep(1);
    }
    bool inOrder = received.size() == kCount;
    for (int i = 0; inOrder && i < kCount; ++i) {
        int v = -1;
        memcpy(&v, received[i].data.data(), 4);
        inOrder = v == i && received[i].data.size() == 4 + (i % 50) * 37u && received[i].channel == kChannelReliable;
    }
    Check(inOrder, "200 reliable messages complete and ordered (got " + std::to_string(received.size()) + ")");
    ho::Logf("  %s: %zu/%d reliable client->host messages, in order", inOrder ? "ok" : "FAIL", received.size(),
             kCount);

    // host -> specific peer, unreliable channel
    Check(host->Send(hostConn.peer, kChannelUnreliable, false, {1, 2, 3}), "host send unreliable");
    NetEvent got;
    const bool gotIt = WaitFor(*client, clientLog, NetEvent::Type::Message, 2000, &got);
    Check(gotIt && got.data == std::vector<uint8_t>{1, 2, 3} && got.channel == kChannelUnreliable,
          "host->client unreliable message");
    ho::Logf("  %s: host->client unreliable message on channel %u", gotIt ? "ok" : "FAIL", got.channel);

    client->Close();
    const bool noticed = WaitFor(*host, hostLog, NetEvent::Type::Disconnected, 3000);
    Check(noticed, "host notices client Close()");
    ho::Logf("  %s: host noticed disconnect; host state now %s", noticed ? "ok" : "FAIL",
             ToString(host->GetState()));
    host->Close();

    // connecting to a port nobody listens on must end up "disconnected"
    auto lonely = CreateEnetTransport();
    lonely->Connect("127.0.0.1", 39118);
    const ULONGLONG d2 = GetTickCount64() + 8000;
    while (lonely->GetState() == TransportState::Connecting && GetTickCount64() < d2)
        Sleep(10);
    Check(lonely->GetState() == TransportState::Disconnected, "connect to closed port ends disconnected");
    ho::Logf("  ok: connect to closed port -> state %s (%s)", ToString(lonely->GetState()),
             lonely->GetLastError().c_str());
}

// Decision 8: while the game's main loop is paused nobody polls. A full queue
// drops only unreliable-channel messages; reliable messages and
// connect/disconnect events are never dropped (transport queue and slot queue).
class FakeTransport final : public ho::net::ITransport {
  public:
    std::vector<ho::net::NetEvent> queued;
    bool Host(uint16_t, size_t, const std::string &) override { return true; }
    bool Connect(const std::string &, uint16_t) override { return true; }
    bool Send(uint32_t, uint8_t, bool, std::vector<uint8_t>) override { return true; }
    size_t Poll(std::vector<ho::net::NetEvent> &out) override {
        const size_t n = queued.size();
        for (auto &e : queued)
            out.push_back(std::move(e));
        queued.clear();
        return n;
    }
    void Close() override {}
    ho::net::TransportState GetState() const override { return ho::net::TransportState::Connected; }
    std::string GetLastError() const override { return {}; }
};

void TestQueuePolicy() {
    ho::Log::Write("[2b] incoming queue full: only unreliable messages are dropped");
    using namespace ho::net;
    // (a) ENet transport with an incoming limit of 20; the host does not poll
    // (its game loop is "paused") while the client sends 300 unreliable and 30
    // reliable messages, then disconnects.
    {
        auto host = CreateEnetTransport(20);
        auto client = CreateEnetTransport();
        Check(host->Host(39133, 2, "127.0.0.1"), "queue test host");
        Check(client->Connect("127.0.0.1", 39133), "queue test connect");
        const ULONGLONG d = GetTickCount64() + 3000;
        while (GetTickCount64() < d && client->GetState() != TransportState::Connected)
            Sleep(2);
        for (int i = 0; i < 300; ++i) {
            client->Send(kAllPeers, kChannelUnreliable, false, {0x01, static_cast<uint8_t>(i)});
            if (i % 10 == 0) {
                const uint8_t r = static_cast<uint8_t>(i / 10);
                client->Send(kAllPeers, kChannelReliable, true, {0x02, r});
            }
            if (i % 30 == 0)
                Sleep(5);
        }
        Sleep(300);
        client->Close(); // disconnect event after the queue is long full
        Sleep(300);
        std::vector<NetEvent> got;
        host->Poll(got);
        int unreliable = 0, reliable = 0, connects = 0, disconnects = 0;
        bool ordered = true;
        for (const auto &e : got) {
            if (e.type == NetEvent::Type::Connected)
                ++connects;
            else if (e.type == NetEvent::Type::Disconnected)
                ++disconnects;
            else if (e.channel == kChannelReliable) {
                ordered = ordered && e.data.size() == 2 && e.data[1] == reliable;
                ++reliable;
            } else
                ++unreliable;
        }
        const bool lastIsDisconnect = !got.empty() && got.back().type == NetEvent::Type::Disconnected;
        Check(connects == 1 && disconnects == 1 && lastIsDisconnect, "connect and disconnect events kept");
        Check(reliable == 30 && ordered, "all 30 reliable messages kept, in order (got " + std::to_string(reliable) + ")");
        Check(unreliable <= 20 && host->DroppedIncoming() > 0, "unreliable messages dropped beyond the limit");
        ho::Logf("  %s: limit 20, nobody polling: kept %d connect, %d/30 reliable (ordered %d), %d unreliable, "
                 "%d disconnect; %llu unreliable dropped",
                 (connects == 1 && disconnects == 1 && reliable == 30 && ordered) ? "ok" : "FAIL", connects, reliable,
                 ordered ? 1 : 0, unreliable, disconnects, static_cast<unsigned long long>(host->DroppedIncoming()));
        host->Close();
    }
    // (b) slot pending queue (PumpSlot with Lua not polling), fake transport
    {
        FakeTransport *fake = nullptr;
        CloseAllSlots();
        SetTransportFactory([&fake]() {
            auto t = std::make_unique<FakeTransport>();
            fake = t.get();
            return t;
        });
        SetPendingLimitForTest(10);
        SlotTransport(2);
        if (!fake) {
            Check(false, "fake transport not created");
            return;
        }
        const uint64_t dropped0 = PendingDropped();
        auto msg = [](uint8_t channel, uint8_t v) {
            NetEvent e;
            e.type = NetEvent::Type::Message;
            e.peer = 1;
            e.channel = channel;
            e.data = {0xa1, v}; // msgpack fixstr, never the raw input tag
            return e;
        };
        NetEvent c;
        c.type = NetEvent::Type::Connected;
        c.peer = 1;
        fake->queued.push_back(c);
        for (int round = 0; round < 5; ++round) { // five frames of the input hook, Lua not polling
            for (int i = 0; i < 20; ++i)
                fake->queued.push_back(msg(kChannelUnreliable, static_cast<uint8_t>(i)));
            fake->queued.push_back(msg(kChannelReliable, static_cast<uint8_t>(round)));
            PumpSlot(2);
        }
        NetEvent dc;
        dc.type = NetEvent::Type::Disconnected;
        dc.peer = 1;
        fake->queued.push_back(dc);
        std::vector<NetEvent> out;
        TakeSlotEvents(2, out);
        int rel = 0, unrel = 0;
        bool ordered = true;
        for (const auto &e : out) {
            if (e.type != NetEvent::Type::Message)
                continue;
            if (e.channel == kChannelReliable) {
                ordered = ordered && e.data[1] == rel;
                ++rel;
            } else {
                ++unrel;
            }
        }
        const bool ok = out.size() >= 2 && out.front().type == NetEvent::Type::Connected &&
                        out.back().type == NetEvent::Type::Disconnected && rel == 5 && ordered && unrel <= 10 &&
                        PendingDropped() - dropped0 == 100 - static_cast<uint64_t>(unrel);
        Check(ok, "slot pending queue: control events and reliable kept, unreliable dropped when full");
        ho::Logf("  %s: slot queue limit 10: connect first, %d/5 reliable in order, %d unreliable kept, %llu dropped, "
                 "disconnect last",
                 ok ? "ok" : "FAIL", rel, unrel, static_cast<unsigned long long>(PendingDropped() - dropped0));
        CloseSlot(2);
        CloseAllSlots();
        SetPendingLimitForTest(0);
        SetTransportFactory(nullptr);
    }
}

void TestLuaSelfTest(const std::string &path) {
    ho::Logf("[3] mod SelfTest.lua (%s)", path.c_str());
    lua_State *L = luaL_newstate();
    luaL_openlibs(L);
    ho::lua::Register(L);
    if (luaL_loadfile(L, path.c_str()) != LUA_OK || lua_pcall(L, 0, 1, 0) != LUA_OK) {
        Check(false, std::string("cannot load SelfTest.lua: ") + lua_tostring(L, -1));
        lua_close(L);
        return;
    }
    if (lua_pcall(L, 0, 1, 0) != LUA_OK) {
        Check(false, std::string("SelfTest.lua error: ") + lua_tostring(L, -1));
    } else {
        Check(lua_toboolean(L, -1) != 0, "SelfTest.lua returned false");
    }
    lua_close(L);
    ho::lua::Shutdown();
}

} // namespace

int main(int argc, char **argv) {
    SetConsoleOutputCP(CP_UTF8);
    ho::Log::SetEcho(true);
    wchar_t exe[MAX_PATH]{};
    GetModuleFileNameW(nullptr, exe, MAX_PATH);
    ho::Log::Open(std::filesystem::path(exe).parent_path() / L"net_selftest.log");

    const std::string selfTest = argc > 1 ? argv[1] : HO_SELFTEST_LUA;
    ho::Logf("net_selftest (HadesOnline %s, %s)", HO_VERSION, LUA_RELEASE);
    ho::lua::BindingConfig cfg;
    cfg.modDir = HO_MOD_DIR;
    cfg.gameVariant = "test";
    cfg.gameBuild = "scripts-test";
    ho::lua::SetConfig(cfg);

    // 0.6.0 (hardening F): the tests bind UDP 127.0.0.1:39117-39152. Until 0.6.0 they used
    // 27017-27052, inside the Steam client's own range (27015-27036: game traffic, Remote Play):
    // with Steam running (and a game hosting) one of them could be taken and a test failed.
    // Say which test port is taken by another program, if any (the test that needs it fails).
    {
        WSADATA wsa;
        WSAStartup(MAKEWORD(2, 2), &wsa);
        std::string busy;
        for (int port = 39117; port <= 39152; ++port) {
            SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
            sockaddr_in a{};
            a.sin_family = AF_INET;
            a.sin_port = htons(static_cast<u_short>(port));
            a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            if (s != INVALID_SOCKET && bind(s, reinterpret_cast<sockaddr *>(&a), sizeof(a)) != 0)
                busy += (busy.empty() ? "" : ",") + std::to_string(port);
            if (s != INVALID_SOCKET)
                closesocket(s);
        }
        ho::Logf("[0] test ports UDP 127.0.0.1:39117-39152: %s", busy.empty() ? "all free" : ("IN USE by another program: " + busy).c_str());
    }
    TestShim();
    TestCodec();
    TestTransport();
    TestQueuePolicy();
    TestLuaSelfTest(selfTest);
    ho::test::TestInput();
    ho::test::TestSession(std::string(HO_MOD_DIR) + "/scripts/net/Session.lua");
    ho::test::TestSave();
    ho::test::TestSteam(std::string(HO_MOD_DIR) + "/scripts/net/Session.lua");
    ho::test::TestRoom();
    ho::test::TestEnemy();

    // [6] every Lua file of the mod must at least compile (Lua 5.2 syntax).
    {
        ho::Log::Write("[6] mod Lua files compile");
        lua_State *L = luaL_newstate();
        int n = 0, bad = 0;
        for (const auto &e : std::filesystem::recursive_directory_iterator(HO_MOD_DIR)) {
            if (!e.is_regular_file() || e.path().extension() != ".lua")
                continue;
            ++n;
            const std::string p = ho::ToUtf8(e.path());
            if (luaL_loadfile(L, p.c_str()) != LUA_OK) {
                ++bad;
                Check(false, std::string("compile ") + lua_tostring(L, -1));
            }
            lua_settop(L, 0);
        }
        lua_close(L);
        Check(bad == 0 && n > 40, "all mod Lua files compile");
        ho::Logf("  %s: %d Lua files, %d failed to compile", bad ? "FAIL" : "ok", n, bad);

        // OnlineLoadModFile: loads config.lua through the shim, never raises
        L = luaL_newstate();
        luaL_openlibs(L);
        ho::lua::Register(L);
        const char *code = R"LUA(
            local f, e = OnlineLoadModFile("config.lua")
            if not f then return false, "load failed: " .. tostring(e) end
            local c = f()
            if type(c) ~= "table" or c.Host.Port ~= 27016 or c.Input.VirtualSlot ~= 3 then return false, "bad config" end
            local g1, e1 = OnlineLoadModFile("../meta.sjson")
            local g2, e2 = OnlineLoadModFile("C:/Windows/win.ini")
            local g3, e3 = OnlineLoadModFile("does-not-exist.lua")
            local g4, e4 = OnlineLoadModFile("meta.sjson") -- not Lua: syntax error returned, not raised
            if g1 or g2 or g3 or g4 then return false, "bad path accepted" end
            return true, "config.lua loaded (Host.Port 27016, VirtualSlot 3); rejected: " .. e1 .. " | " .. e3 .. " | " .. e4
        )LUA";
        if (luaL_loadstring(L, code) != LUA_OK || lua_pcall(L, 0, 2, 0) != LUA_OK) {
            Check(false, std::string("OnlineLoadModFile test error: ") + lua_tostring(L, -1));
        } else {
            Check(lua_toboolean(L, -2) != 0, std::string("OnlineLoadModFile: ") + lua_tostring(L, -1));
            ho::Logf("  ok: OnlineLoadModFile: %s", lua_tostring(L, -1));
        }
        lua_close(L);
    }

    // [7] dev save-slot guard rules (dev/SaveGuardRules.cpp)
    {
        ho::Log::Write("[7] dev save-slot guard rules");
        using namespace ho::dev;
        struct C { const wchar_t *path; int slot; };
        const C cases[] = {
            {L"C:\\Users\\x\\OneDrive\\\x6587\x6863\\Saved Games\\Hades\\Profile1.sav", 1},
            {L"C:/a/Profile1_Temp.sav", 1}, {L"PROFILE1.V.SAV", 1}, {L"x\\profile1.sav.tmp", 1},
            {L"x\\Profile2.sav", 2}, {L"x\\Profile2_Temp.sav", 2}, {L"x\\Profile4.sav", 4},
            {L"x\\Profile1.sjson", 0}, {L"x\\Profile1.sjson.bak", 0}, {L"x\\Profile12.sav", 0},
            {L"x\\Profile5.sav", 0}, {L"x\\activeProfile", 0}, {L"x\\Profile1\\other.txt", 0},
            {L"Profile1.sav\\..\\HadesOnline.log", 0}, {L"", 0}, {nullptr, 0},
        };
        int bad = 0;
        for (const auto &c : cases) {
            const int got = SaveSlotOfPath(c.path);
            if (got != c.slot) {
                ++bad;
                Check(false, "SaveSlotOfPath(" + ho::ToUtf8(c.path ? c.path : L"(null)") + ") = " + std::to_string(got));
            }
        }
        Check(SaveSlotOfPath("C:\\x\\Profile1_Temp.sav") == 1 && SaveSlotOfPath("Profile3.sav") == 3 &&
                  SaveSlotOfPath("Profile1.sjson") == 0,
              "SaveSlotOfPath(char)");
        Check(ProfileSlotOfName("Profile1") == 1 && ProfileSlotOfName("Profile2") == 2 &&
                  ProfileSlotOfName("C:/x/Profile2.sav") == 2 && ProfileSlotOfName("Profile12") == 0 &&
                  ProfileSlotOfName("activeProfile") == 0 && ProfileSlotOfName("") == 0,
              "ProfileSlotOfName");
        // GENERIC_READ + OPEN_EXISTING is a read; write access / truncating dispositions are writes
        Check(!IsWriteOpen(0x80000000u, 3, 0x80) && IsWriteOpen(0x40000000u, 3, 0) && IsWriteOpen(0x80000000u, 2, 0) &&
                  IsWriteOpen(0x80000000u, 5, 0) && IsWriteOpen(0x10000u, 3, 0) && IsWriteOpen(0x80000000u, 3, 0x04000000) &&
                  !IsWriteOpen(0x80000000u, 4, 0),
              "IsWriteOpen");
        // eastl::basic_string<char> layouts
        uint8_t sso[24]{};
        std::memcpy(sso, "Profile2", 8);
        sso[23] = 23 - 8;
        uint8_t heap[24]{};
        const char *longName = "C:/some/long/path/to/Profile1.sav";
        const char *ptr = longName;
        const size_t len = std::strlen(longName), cap = 0x8000000000000000ull | 40;
        std::memcpy(heap, &ptr, 8);
        std::memcpy(heap + 8, &len, 8);
        std::memcpy(heap + 16, &cap, 8);
        uint8_t junk[24]{};
        junk[23] = 60; // remaining size > 23: not a string
        const char *buf3 = "Profile2xxxx";
        const uint64_t three[3] = {reinterpret_cast<uint64_t>(buf3), reinterpret_cast<uint64_t>(buf3) + 8,
                                   reinterpret_cast<uint64_t>(buf3) + 12};
        std::string s1, s2, s3, s4;
        Check(ReadEastlString(three, s4) && s4 == "Profile2", "eastl begin/end/capacity string: '" + s4 + "'");
        Check(ReadEastlString(sso, s1) && s1 == "Profile2", "eastl SSO string: '" + s1 + "'");
        Check(ReadEastlString(heap, s2) && s2 == longName, "eastl heap string: '" + s2 + "'");
        Check(!ReadEastlString(junk, s3) && !ReadEastlString(nullptr, s3), "eastl junk rejected");
        ho::Logf("  %s: %zu path cases, profile names, write-open rules, eastl SSO/heap strings", bad ? "FAIL" : "ok",
                 std::size(cases));
    }

    // [9] background running state (app/Focus.h, decision 11 rule 3) and its Lua side
    {
        ho::Log::Write("[9] background running while a session exists (decision 11 rule 3)");
        ho::app::ResetForTest();
        int window = -1;
        Check(!ho::app::RunInBackground() && ho::app::WindowActive() == -1, "focus: no reader -> unknown, not in background");
        ho::app::SetWindowActiveReader([&window] { return window; });
        window = 1;
        ho::app::SetSessionActive(true, "test");
        Check(!ho::app::RunInBackground(), "focus: session + active window -> runs normally");
        window = 0;
        Check(ho::app::RunInBackground(), "focus: session + inactive window -> runs in the background");
        ho::app::NoteFrame(1, false, 1000);
        ho::app::NoteFrame(0, true, 1016);
        ho::app::NoteFrame(0, true, 1032);
        ho::app::NoteFrame(1, false, 1048);
        ho::app::SetSessionActive(false, "test");
        Check(!ho::app::RunInBackground(), "focus: no session + inactive window -> paused as shipped");
        ho::app::NoteFrame(0, false, 2000);
        const auto st = ho::app::GetStats();
        Check(st.backgroundFrames == 2 && st.backgroundSpells == 1 && st.pausedSpells == 1 && !st.session,
              "focus stats: 2 background frames, 1 background spell, 1 paused spell");
        // Lua: Online.lua drives it from the session state (Connected = on).
        lua_State *L = luaL_newstate();
        luaL_openlibs(L);
        ho::lua::Register(L);
        const char *code = R"LUA(
            OnlineBackgroundRun(true, "test on")
            local a = OnlineFocusInfo()
            OnlineBackgroundRun(false, "test off")
            local b = OnlineFocusInfo()
            if not a.session or b.session or b.window ~= 0 then return false, "OnlineFocusInfo: " .. tostring(a.session) .. "/" .. tostring(b.session) end
            return true, "OnlineBackgroundRun / OnlineFocusInfo: session on/off seen, window " .. b.window
        )LUA";
        if (luaL_loadstring(L, code) != LUA_OK || lua_pcall(L, 0, 2, 0) != LUA_OK) {
            Check(false, std::string("focus Lua test error: ") + lua_tostring(L, -1));
        } else {
            Check(lua_toboolean(L, -2) != 0, std::string("focus Lua: ") + lua_tostring(L, -1));
            ho::Logf("  %s: %s", lua_toboolean(L, -2) ? "ok" : "FAIL", lua_tostring(L, -1));
        }
        lua_close(L);
        ho::app::ResetForTest();
        ho::Logf("  ok: RunInBackground only with a session and an inactive window; frames/spells counted");

        // Neutral input frames while in the background: buttons and sticks cleared, facing kept.
        {
            auto &m = ho::input::InputModule::Instance();
            auto pads = std::make_unique<ho::input::GamePadStateLayout>();
            std::memset(pads.get(), 0, sizeof(*pads));
            ho::input::LocalInput local;
            local.kbValid = true;
            local.kbMoveX = 1.0f;
            local.kbButtons = ho::input::ButtonBit(52);
            local.facingValid = true;
            local.facing = 1.0f;
            const auto a = m.BuildLocalFrame(*pads, local);
            m.SetLocalNeutral(true);
            const auto b = m.BuildLocalFrame(*pads, local);
            m.SetLocalNeutral(false);
            const bool ok = a.buttons != 0 && a.moveX == 1.0f && b.buttons == 0 && b.moveX == 0.0f && b.moveY == 0.0f &&
                            b.trigL == 0.0f && b.trigR == 0.0f && std::fabs(b.facing - 1.0f) < 1e-6f;
            Check(ok, "neutral frame in the background: buttons/sticks cleared, facing kept");
            ho::Logf("  %s: frame normally buttons 0x%08x move %.1f; in the background buttons 0x%08x move %.1f, facing %.2f kept",
                     ok ? "ok" : "FAIL", a.buttons, a.moveX, b.buttons, b.moveX, b.facing);
        }
    }

    // [10] decision 11 rule 1: the interaction gate of the coop fork (CoopPlayers +
    // hooks/UseHooks.lua + hooks/ControlHooks.lua) with stubbed engine triggers.
    {
        ho::Log::Write("[10] puppet interaction gate (decision 11 rule 1)");
        lua_State *L = luaL_newstate();
        luaL_openlibs(L);
        ho::lua::Register(L);
        const char *code = R"LUA(
            local root = OnlineModDir() .. "/scripts/coop/"
            local cache, stack = {}, { root }
            function ModRequire(p)
                local full = stack[#stack] .. p
                local n
                repeat full, n = full:gsub("/[^/%.][^/]*/%.%./", "/", 1) until n == 0
                if cache[full] == nil then
                    stack[#stack + 1] = full:match("^(.*/)")
                    local f = assert(loadfile(full))
                    local r = f()
                    stack[#stack] = nil
                    cache[full] = r == nil and true or r
                end
                return cache[full]
            end
            -- engine triggers: remember the handlers the game would register
            local reg = {}
            local function trigger(kind)
                return function(args) reg[#reg + 1] = { kind = kind, name = type(args[1]) == "string" and args[1] or nil,
                    fn = type(args[1]) == "function" and args[1] or args[2] } end
            end
            OnUsed, OnActiveUseTarget, OnActiveUseTargetLost, OnControlPressed = trigger("OnUsed"), trigger("OnActiveUseTarget"),
                trigger("OnActiveUseTargetLost"), trigger("OnControlPressed")
            for _, n in ipairs({ "AddInputBlock", "RemoveInputBlock", "NotifyOnControlPressed" }) do _G[n] = function() end end
            _threads = {}
            function resume(co, t) return coroutine.resume(co) end
            local CoopPlayers = ModRequire "CoopPlayers.lua"
            ModRequire "hooks/UseHooks.lua"
            ModRequire "hooks/ControlHooks.lua"
            -- what the game registers (after the fork wrapped the triggers)
            local calls = {}
            local function h(tag) return function(t) calls[#calls + 1] = tag end end
            OnUsed { h("generic") }                        -- obstacles: doors (DeathAreaSwitchRoom), statues, ...
            OnUsed { "WeaponKit01", h("rack") }
            OnUsed { "Loot", h("loot") }
            OnUsed { "ConsumableItems", h("item") }
            OnUsed { "NPCs", h("npc") }
            OnActiveUseTarget { h("prompt") }
            OnControlPressed { "Gift", h("gift") }
            OnControlPressed { "Rush Attack1 Attack2 Attack3 AutoLock Shout", h("combat") }
            local main, puppet = { ObjectId = 40000, Weapons = {} }, { ObjectId = 39999, Weapons = {} }
            CoopPlayers.CoopHeroes[1], CoopPlayers.CoopHeroes[2] = main, puppet
            CoopPlayers.PlayerUnitIdToHero[40000], CoopPlayers.PlayerUnitIdToHero[39999] = main, puppet
            local LootDelivery = ModRequire "loot/LootInterface.lua"
            LootDelivery.CanUseHeroLoot = function() return true end
            local function fire(user, playerIndex)
                calls = {}
                for _, r in ipairs(reg) do
                    local args = { UserId = user, mPlayerIndex = playerIndex,
                        AttachedTable = { Name = r.name or "Obstacle", OnUsedFunctionName = r.name == nil and "DeathAreaSwitchRoom" or nil } }
                    r.fn(args)
                end
                table.sort(calls)
                return table.concat(calls, ",")
            end
            local sameScreen = fire(39999, 2)               -- upstream same-screen coop: everyone may act
            CoopPlayers.OnlinePuppets = true                -- SyncHero.Init (online session)
            local byPuppet = fire(39999, 2)
            local byUnknown = fire(12345, 3)
            local byMain = fire(40000, 1)
            local all = "combat,generic,gift,item,loot,npc,prompt,rack"
            if sameScreen ~= all then return false, "same-screen: " .. sameScreen end
            if byPuppet ~= "combat" then return false, "online puppet triggered: " .. byPuppet end
            if byUnknown ~= "" then return false, "unknown unit triggered: " .. byUnknown end
            if byMain ~= all then return false, "local hero: " .. byMain end
            return true, string.format("%d engine handlers: same-screen puppet -> %s; online puppet -> '%s' only (blocked %d, "
                .. "logged); unknown unit -> none; this PC's hero -> all", #reg, sameScreen, byPuppet, CoopPlayers.BlockedCount)
        )LUA";
        if (luaL_loadstring(L, code) != LUA_OK || lua_pcall(L, 0, 2, 0) != LUA_OK) {
            Check(false, std::string("gate Lua test error: ") + lua_tostring(L, -1));
            ho::Logf("  FAIL: gate test error: %s", lua_tostring(L, -1));
        } else {
            Check(lua_toboolean(L, -2) != 0, std::string("gate: ") + lua_tostring(L, -1));
            ho::Logf("  %s: %s", lua_toboolean(L, -2) ? "ok" : "FAIL", lua_tostring(L, -1));
        }
        lua_close(L);
    }

    ho::Logf("RESULT: %s (%d checks, %d failed)", gFailures ? "FAIL" : "PASS", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
