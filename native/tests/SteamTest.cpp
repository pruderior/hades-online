// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// [9] 0.5.0 (DESIGN.md 6.1 decision 20), everything testable without Steam:
//   a. "+connect_lobby <id>" command-line parsing, Steam addresses, ids;
//   b. the host's lobby-member gate;
//   c. Steam absent (this process never loads steam_api64.dll): the Steam
//      transport, the lobby functions and the composite fail cleanly;
//   d. CompositeTransport peer mapping with two fake children;
//   e. the composite with the real ENet child and the absent Steam child, and a
//      session over it (host / guest, "steam:" join without Steam);
//   f. a transport-level connection wakes the world under the pause menu even
//      before the Lua session is Connected (app/Focus probe);
//   g. Lua: name choice, lobby version-data check, version compare;
//   h. 0.4.1 interoperation over IP with the real 0.4.1 Session.lua from
//      dist\HadesOnline-0.4.1 (both roles).
#include <windows.h>

#include <lua.hpp>

#include <deque>
#include <filesystem>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <vector>

#include "Log.h"
#include "TestUtil.h"
#include "app/Focus.h"
#include "lua/LuaBindings.h"
#include "net/CompositeTransport.h"
#include "net/Slots.h"
#include "net/SteamApi.h"
#include "net/SteamLobby.h"
#include "net/SteamLogic.h"
#include "net/SteamTransport.h"

using ho::test::Check;

namespace {

void TestParsing() {
    using namespace ho::steam;
    struct Case {
        const char *cmd;
        uint64_t want;
    };
    const Case cases[] = {
        {"\"C:\\Games\\Hades\\x64\\Hades.exe\" +connect_lobby 109775241234567890", 109775241234567890ull},
        {"Hades.exe -foo +connect_lobby 109775241234567890 -bar", 109775241234567890ull},
        {"Hades.exe +connect_lobby  42", 42},
        {"Hades.exe +connect_lobby \"77\"", 77},
        {"Hades.exe", 0},
        {"Hades.exe +connect_lobby", 0},
        {"Hades.exe +connect_lobby abc", 0},
        {"Hades.exe +connect_lobby 0", 0},
        {"Hades.exe +connect_lobby 99999999999999999999999", 0}, // overflow
        {"Hades.exe x+connect_lobby 5", 0},                       // not a token of its own
        {"Hades.exe +connect_lobbyX 5", 0},
        {"Hades.exe +connect_lobby 12a", 0},
    };
    int ok = 0;
    for (const auto &c : cases) {
        const uint64_t got = ParseConnectLobby(c.cmd);
        Check(got == c.want, std::string("ParseConnectLobby(") + c.cmd + ") = " + std::to_string(got));
        ok += got == c.want;
    }
    Check(ParseSteamAddress("steam:76561197960287930") == 76561197960287930ull, "steam: address parsed");
    Check(ParseSteamAddress("192.168.1.2") == 0 && !IsSteamAddress("192.168.1.2"), "an IP is not a Steam address");
    Check(ParseSteamAddress("steam:") == 0 && ParseSteamAddress("steam:x1") == 0, "bad steam: addresses rejected");
    Check(ParseId(" 18446744073709551615 ") == 18446744073709551615ull && ParseId("18446744073709551616") == 0,
          "ParseId: uint64 max accepted, max+1 rejected");
    ho::Logf("  %s: command line: %d/%zu cases; steam: addresses and ids", ok == static_cast<int>(std::size(cases)) ? "ok" : "FAIL",
             ok, std::size(cases));
}

void TestGate() {
    using namespace ho::steam;
    std::string why;
    GateInput in;
    in.remote = 5;
    in.lobby = 0;
    Check(!GateAllows(in, why) && why.find("no Steam lobby") != std::string::npos, "gate: no lobby -> refused: " + why);
    in.lobby = 900;
    in.members = {1, 2, 3};
    Check(!GateAllows(in, why) && why.find("not a member") != std::string::npos, "gate: non-member refused: " + why);
    in.members = {1, 5};
    Check(GateAllows(in, why), "gate: member accepted: " + why);
    in.mode = GateMode::Deny;
    Check(!GateAllows(in, why) && why.find("forced") != std::string::npos, "gate: forced failure refuses a member: " + why);
    in.mode = GateMode::Lobby;
    in.remote = 0;
    Check(!GateAllows(in, why), "gate: no SteamID refused");
    // no provider installed in this process for the transport: covered in the game (steamtest)
    ho::Logf("  ok: gate: member accepted; non-member, no lobby, no SteamID, forced failure refused");
}

void TestSteamAbsent() {
    ho::steam::ResetForTest();
    Check(ho::steam::Get() == nullptr, "Steam API not available in net_selftest");
    const std::string why = ho::steam::UnavailableReason();
    Check(why.find("not loaded") != std::string::npos, "reason names the missing module: " + why);
    auto st = ho::net::CreateSteamTransport();
    Check(!st->Host(0, 4, {}) && st->GetState() == ho::net::TransportState::Failed &&
              st->GetLastError().find("Steam not available") == 0,
          "SteamTransport::Host without Steam fails cleanly: " + st->GetLastError());
    Check(!st->Connect("steam:76561197960287930", 0) && st->GetLastError().find("Steam not available") == 0,
          "SteamTransport::Connect without Steam fails cleanly");
    Check(!st->Send(ho::net::kAllPeers, 0, true, {1, 2}), "Send while failed: false");
    std::vector<ho::net::NetEvent> ev;
    Check(st->Poll(ev) == 0, "Poll while failed: nothing");
    st->Close();
    st->Close();
    std::string err;
    Check(!ho::steam::CreateLobby(5, err) && err.find("Steam not available") == 0, "CreateLobby without Steam: " + err);
    Check(!ho::steam::JoinLobby(42, "test", err), "JoinLobby without Steam fails");
    const auto s = ho::steam::Status();
    Check(!s.steam && s.state == "failed" && s.errorCode == "steam", "lobby status after a failed join: " + s.state);
    ho::steam::LeaveLobby("test");
    Check(ho::steam::Status().state == "none", "LeaveLobby clears a failed state");
    Check(!ho::steam::OpenInviteDialog(err), "invite dialog without Steam fails: " + err);
    Check(ho::steam::FriendsHosting().empty(), "friends hosting: empty without Steam");
    ho::steam::LobbyTick();
    ho::steam::LeaveOnExit();
    // join requests: no +connect_lobby on this command line; a request set and taken once
    ho::steam::ResetLobbyForTest();
    ho::steam::LobbyInit([](const std::string &, std::string &) { return false; });
    ho::steam::PendingJoin p;
    Check(!ho::steam::PeekPendingJoin(p), "no join request without +connect_lobby / lobby.flag");
    ho::steam::SetPendingJoin({123, "invite", "x"});
    Check(ho::steam::PeekPendingJoin(p) && p.lobby == 123 && ho::steam::TakePendingJoin(p) && !ho::steam::PeekPendingJoin(p),
          "a join request is peeked, taken once, then gone");
    ho::steam::ResetLobbyForTest();
    ho::steam::LobbyInit([](const std::string &name, std::string &content) {
        if (name != "lobby")
            return false;
        content = "4242\r\n";
        return true;
    });
    Check(ho::steam::TakePendingJoin(p) && p.lobby == 4242 && p.source == "lobby.flag", "lobby.flag -> join request");
    ho::steam::ResetLobbyForTest();
    ho::Logf("  ok: Steam absent: '%s'; Steam transport, lobby, invite, friends list fail cleanly; join requests",
             why.c_str());
}

// ---- 0.6.0 (hardening G): SteamTransport against a fake flat Steam API ----------
// The transport's own network thread runs; the fake records every send it accepts and
// refuses reliable sends with EResult 25 (send buffer full) while "full" is set for a
// connection, as Steam did between two PCs with a 628 KB save (0.5.1 defect 1).
namespace fakesteam {
std::mutex mu;
std::map<uint32_t, std::vector<uint8_t>> accepted; // connection -> first payload byte of each accepted reliable send
std::map<uint32_t, int> refused25;
std::map<uint32_t, int> capacity;                  // reliable sends still accepted before EResult 25 (-1 = unlimited)
std::vector<uint32_t> closed;
std::vector<uint32_t> sendsAfterClose;             // sends to a handle that was closed before
uint32_t nextConn = 100;
void *callback = nullptr;

void SetIdentity(ho::steam::NetIdentity *self, uint64_t id) {
    self->type = ho::steam::kIdentityTypeSteamID;
    self->cbSize = 8;
    self->steamId64 = id;
}
uint32_t ConnectP2P(void *, const ho::steam::NetIdentity *, int, int n, const ho::steam::NetConfigValue *opts) {
    std::lock_guard lock(mu);
    if (n > 0)
        callback = opts[0].val.ptr;
    const uint32_t c = nextConn++;
    capacity[c] = -1;
    return c;
}
bool CloseConnection(void *, uint32_t c, int, const char *, bool) {
    std::lock_guard lock(mu);
    closed.push_back(c);
    return true;
}
bool CloseListen(void *, uint32_t) { return true; }
int Send(void *, uint32_t c, const void *data, uint32_t size, int flags, int64_t *) {
    std::lock_guard lock(mu);
    for (uint32_t x : closed)
        if (x == c)
            sendsAfterClose.push_back(c);
    if (!(flags & ho::steam::kSendReliableFlag))
        return 1;
    int &cap = capacity[c];
    if (cap == 0) {
        ++refused25[c];
        return 25;
    }
    if (cap > 0)
        --cap;
    accepted[c].push_back(size ? static_cast<const uint8_t *>(data)[0] : 0);
    return 1;
}
int Receive(void *, uint32_t, ho::steam::NetMessage **, int) { return 0; }
void RunCallbacks(void *) {}

void Status(uint32_t conn, int state) {
    void *cb = nullptr;
    {
        std::lock_guard lock(mu);
        cb = callback;
    }
    auto *p = new ho::steam::NetConnectionStatusChanged{};
    p->conn = conn;
    p->info.state = state;
    p->info.identityRemote.type = ho::steam::kIdentityTypeSteamID;
    p->info.identityRemote.steamId64 = 76561197960287930ull;
    reinterpret_cast<void(__cdecl *)(ho::steam::NetConnectionStatusChanged *)>(cb)(p);
    delete p;
}
} // namespace fakesteam

bool WaitFor(const std::function<bool()> &cond, int ms) {
    for (int i = 0; i < ms / 2; ++i) {
        if (cond())
            return true;
        Sleep(2);
    }
    return cond();
}

void TestSteamTransportFake() {
    using namespace fakesteam;
    using ho::net::NetEvent;
    ho::steam::Api api{};
    api.Identity_SetSteamID64 = &SetIdentity;
    api.Ns_ConnectP2P = &ConnectP2P;
    api.Ns_CloseConnection = &CloseConnection;
    api.Ns_CloseListenSocket = &CloseListen;
    api.Ns_SendMessageToConnection = &Send;
    api.Ns_ReceiveMessagesOnConnection = &Receive;
    api.Ns_RunCallbacks = &RunCallbacks;
    static int fakeSockets = 0;
    ho::steam::UseApiForTest(api, &fakeSockets);
    auto t = ho::net::CreateSteamTransport();
    std::vector<NetEvent> ev;
    auto connected = [&](uint32_t &peer) {
        return WaitFor([&] {
            t->Poll(ev);
            for (auto &e : ev)
                if (e.type == NetEvent::Type::Connected)
                    peer = e.peer;
            return peer != 0;
        }, 2000);
    };
    // 1. backlog: 5 reliable sends fit, then EResult 25 until the buffer "drains"
    bool ok = t->Connect("steam:76561197960287930", 0);
    const uint32_t c1 = 100;
    Status(c1, ho::steam::kConnConnected);
    uint32_t peer1 = 0;
    ok = ok && connected(peer1);
    Check(ok && t->GetState() == ho::net::TransportState::Connected, "fake Steam: connected");
    {
        std::lock_guard lock(mu);
        capacity[c1] = 5;
    }
    constexpr int kN = 21; // like the 21 save chunks
    for (int i = 1; i <= kN; ++i) {
        t->Send(ho::net::kAllPeers, 0, true, {static_cast<uint8_t>(i), 0, 0});
        if (i % 4 == 0)
            t->Send(ho::net::kAllPeers, 1, false, {0xEE}); // unreliable in between: never held
    }
    WaitFor([&] {
        std::lock_guard lock(mu);
        return refused25[c1] >= 1 && accepted[c1].size() == 5;
    }, 1000);
    Sleep(30);
    size_t whileFull = 0;
    int refusedWhileFull = 0;
    {
        std::lock_guard lock(mu);
        whileFull = accepted[c1].size();
        refusedWhileFull = refused25[c1];
        capacity[c1] = 7; // some room: the oldest waiting ones go first
    }
    WaitFor([&] {
        std::lock_guard lock(mu);
        return accepted[c1].size() >= 12;
    }, 1000);
    Sleep(30);
    {
        std::lock_guard lock(mu);
        capacity[c1] = -1; // drained
    }
    WaitFor([&] {
        std::lock_guard lock(mu);
        return accepted[c1].size() >= static_cast<size_t>(kN);
    }, 2000);
    std::string order;
    bool inOrder = true;
    {
        std::lock_guard lock(mu);
        for (size_t i = 0; i < accepted[c1].size(); ++i) {
            order += (i ? "," : "") + std::to_string(accepted[c1][i]);
            if (accepted[c1][i] != i + 1)
                inOrder = false;
        }
        inOrder = inOrder && accepted[c1].size() == static_cast<size_t>(kN);
    }
    Check(whileFull == 5 && refusedWhileFull >= 1, "backlog: 5 sent, then held while Steam refuses with EResult 25");
    Check(inOrder, "backlog: every reliable message sent exactly once, in order: " + order);
    // 2. Close leaves no stale id: a new connection in the same transport gets the sends, the old handle none
    t->Close();
    Check(t->GetState() == ho::net::TransportState::Idle, "Close -> Idle");
    ok = t->Connect("steam:76561197960287930", 0);
    const uint32_t c2 = 101;
    Status(c2, ho::steam::kConnConnected);
    uint32_t peer2 = 0;
    ev.clear();
    ok = ok && connected(peer2);
    for (int i = 1; i <= 3; ++i) {
        t->Send(ho::net::kAllPeers, 0, true, {static_cast<uint8_t>(50 + i)});
        t->Send(ho::net::kAllPeers, 1, false, {0xEE});
    }
    WaitFor([&] {
        std::lock_guard lock(mu);
        return accepted[c2].size() >= 3;
    }, 1000);
    Sleep(30);
    size_t oldAfter = 0, newCount = 0, stale = 0;
    bool closedOld = false;
    {
        std::lock_guard lock(mu);
        oldAfter = accepted[c1].size();
        newCount = accepted[c2].size();
        stale = sendsAfterClose.size();
        for (uint32_t x : closed)
            if (x == c1)
                closedOld = true;
    }
    Check(ok && closedOld && newCount == 3 && oldAfter == static_cast<size_t>(kN) && stale == 0,
          "Close + new connection: old handle closed, " + std::to_string(stale) + " send(s) to it afterwards, new one got " +
              std::to_string(newCount));
    t->Close();
    t.reset();
    ho::steam::ResetForTest();
    ho::Logf("  %s: SteamTransport with a fake Steam API: %d reliable messages, buffer full after 5 (EResult 25 x%d), "
             "then room for 7, then drained: sent once each in order (%s); unreliable ones never held; after Close and a "
             "new connection: %zu send(s) to the closed handle, %zu to the new one (peer ids %u then %u)",
             inOrder && stale == 0 && newCount == 3 ? "ok" : "FAIL", kN, refusedWhileFull, order.c_str(), stale, newCount,
             peer1, peer2);
}

// A child transport whose events the test injects and whose sends it records.
class FakeTransport final : public ho::net::ITransport {
  public:
    std::string name;
    ho::net::TransportState state = ho::net::TransportState::Idle;
    bool hostOk = true;
    std::string error;
    std::deque<ho::net::NetEvent> inbox;
    struct Sent {
        uint32_t peer;
        uint8_t channel;
        bool reliable;
        std::vector<uint8_t> bytes;
    };
    std::vector<Sent> sent;
    std::vector<uint32_t> dropped;
    std::string connectedTo;

    explicit FakeTransport(std::string n) : name(std::move(n)) {}
    bool Host(uint16_t, size_t, const std::string &) override {
        if (!hostOk) {
            error = name + " cannot listen";
            state = ho::net::TransportState::Failed;
            return false;
        }
        state = ho::net::TransportState::Listening;
        return true;
    }
    bool Connect(const std::string &addr, uint16_t) override {
        connectedTo = addr;
        state = ho::net::TransportState::Connecting;
        return true;
    }
    bool Send(uint32_t peer, uint8_t channel, bool reliable, std::vector<uint8_t> bytes) override {
        if (state != ho::net::TransportState::Connected)
            return false;
        sent.push_back({peer, channel, reliable, std::move(bytes)});
        return true;
    }
    size_t Poll(std::vector<ho::net::NetEvent> &out) override {
        const size_t n = inbox.size();
        for (auto &e : inbox)
            out.push_back(std::move(e));
        inbox.clear();
        return n;
    }
    void Close() override {
        state = ho::net::TransportState::Idle;
        inbox.clear();
    }
    bool DisconnectPeer(uint32_t peer) override {
        dropped.push_back(peer);
        return true;
    }
    ho::net::TransportState GetState() const override { return state; }
    std::string GetLastError() const override { return error; }

    void Inject(ho::net::NetEvent::Type t, uint32_t peer, std::vector<uint8_t> data = {}, uint8_t ch = 0) {
        ho::net::NetEvent e;
        e.type = t;
        e.peer = peer;
        e.channel = ch;
        e.data = std::move(data);
        inbox.push_back(std::move(e));
    }
};

void TestComposite() {
    using ho::net::NetEvent;
    using ho::net::TransportState;
    auto a = std::make_unique<FakeTransport>("enet");
    auto b = std::make_unique<FakeTransport>("steam");
    FakeTransport *A = a.get(), *B = b.get();
    std::vector<ho::net::CompositeChild> children;
    children.push_back({"enet", std::move(a), false});
    children.push_back({"steam", std::move(b), true});
    ho::net::CompositeTransport c(std::move(children));

    Check(c.Host(27016, 8, {}) && c.GetState() == TransportState::Listening, "composite hosts on both children");
    // the same child peer number on both children must become two composite peers
    A->state = B->state = TransportState::Connected;
    A->Inject(NetEvent::Type::Connected, 1);
    B->Inject(NetEvent::Type::Connected, 1);
    A->Inject(NetEvent::Type::Message, 1, {0xA1}, 1);
    B->Inject(NetEvent::Type::Message, 1, {0xB1}, 0);
    std::vector<NetEvent> ev;
    c.Poll(ev);
    const bool mapped = ev.size() == 4 && ev[0].peer == 1 && ev[1].peer == 1 && ev[2].peer == 2 && ev[3].peer == 2 &&
                        ev[1].data == std::vector<uint8_t>{0xA1} && ev[1].channel == 1 &&
                        ev[3].data == std::vector<uint8_t>{0xB1} && ev[3].channel == 0;
    Check(mapped, "two children's peer 1 -> composite peers 1 and 2, messages keep their peer and channel");
    Check(c.PeerChild(1) == "enet" && c.PeerChild(2) == "steam" && c.PeerChild(3).empty(), "PeerChild");
    Check(c.GetState() == TransportState::Connected, "composite Connected while a child is");
    // sends
    c.Send(2, 0, true, {7});
    c.Send(1, 1, false, {8});
    c.Send(ho::net::kAllPeers, 0, true, {9});
    const bool routed = A->sent.size() == 2 && B->sent.size() == 2 && B->sent[0].peer == 1 &&
                        B->sent[0].bytes == std::vector<uint8_t>{7} && A->sent[0].peer == 1 && !A->sent[0].reliable &&
                        A->sent[1].peer == ho::net::kAllPeers && B->sent[1].peer == ho::net::kAllPeers &&
                        A->sent[1].bytes == std::vector<uint8_t>{9} && B->sent[1].bytes == std::vector<uint8_t>{9};
    Check(routed, "Send(peer) goes to that peer's child and child peer; Send(all) to every connected child");
    Check(!c.Send(7, 0, true, {1}), "Send to an unknown composite peer fails");
    Check(c.DisconnectPeer(2) && B->dropped.size() == 1 && B->dropped[0] == 1 && A->dropped.empty(),
          "DisconnectPeer(composite 2) -> steam child peer 1");
    // disconnect of steam peer 1, then a new steam peer 1 gets a NEW composite id
    B->Inject(NetEvent::Type::Disconnected, 1);
    B->Inject(NetEvent::Type::Connected, 1);
    B->Inject(NetEvent::Type::Message, 9, {1}); // never connected: dropped
    ev.clear();
    c.Poll(ev);
    const bool remap = ev.size() == 2 && ev[0].type == NetEvent::Type::Disconnected && ev[0].peer == 2 &&
                       ev[1].type == NetEvent::Type::Connected && ev[1].peer == 3;
    Check(remap, "disconnect removes the mapping; a reconnect gets a new id (3); a message of an unknown peer is dropped");
    // state: steam peers gone, enet peer still there
    B->state = TransportState::Listening;
    Check(c.GetState() == TransportState::Connected, "Connected while the ENet child still has a peer");
    A->state = TransportState::Listening;
    Check(c.GetState() == TransportState::Listening, "Listening when no child has a peer");
    c.Close();
    Check(c.GetState() == TransportState::Idle || c.GetState() == TransportState::Disconnected,
          "Close -> no listening child");

    // a child that cannot host is reported but not a failure; both failing is one
    B->hostOk = false;
    Check(c.Host(27016, 8, {}), "Steam child cannot host: composite still hosts (ENet)");
    const auto info = c.ChildInfo();
    Check(info.size() == 2 && info[0].hosting && !info[1].hosting && info[1].error == "steam cannot listen",
          "ChildInfo reports the child that does not listen");
    A->hostOk = false;
    Check(!c.Host(27016, 8, {}) && c.GetState() == TransportState::Failed, "no child can host -> failed");
    A->hostOk = B->hostOk = true;
    c.SetChildEnabled("steam", false);
    Check(c.Host(27016, 8, {}) && B->state == TransportState::Idle && c.ChildInfo()[1].error == "off for this host",
          "steam child disabled -> only ENet hosts");
    c.SetChildEnabled("steam", true);
    // client: address decides the child
    Check(c.Connect("steam:123", 0) && B->connectedTo == "steam:123" && c.GetState() == TransportState::Connecting,
          "steam: address -> Steam child");
    Check(c.Connect("192.168.1.2", 27016) && A->connectedTo == "192.168.1.2", "IP address -> ENet child");
    A->state = TransportState::Connected;
    A->Inject(NetEvent::Type::Connected, 1);
    ev.clear();
    c.Poll(ev);
    Check(ev.size() == 1 && c.GetState() == TransportState::Connected, "client connected through the ENet child");
    c.Close();
    ho::Logf("  ok: composite: peer mapping (same child peer number on two children), routing, Send(all), "
             "DisconnectPeer, remap after reconnect, state aggregation, a child that cannot host, address choice");
}

void TestFocusProbe() {
    namespace app = ho::app;
    app::ResetForTest();
    bool conn = false;
    app::SetConnectionProbe([&] { return conn; });
    Check(!app::SessionActive(), "no Lua session, no connection: not active");
    Check(app::NotePauseFrame(true, false, true, 1000) == app::PauseAction::None,
          "Hosting (0 guests), pause menu, no connection: paused as shipped");
    conn = true; // a joiner's transport connects while the world is stopped
    Check(app::SessionActive(), "transport-level connection: active without Lua");
    Check(app::NotePauseFrame(true, false, true, 1100) == app::PauseAction::KeepRunning,
          "a connection under the pause menu wakes the world");
    Check(app::NotePauseFrame(true, true, true, 1120) == app::PauseAction::None && app::PausedInSession(),
          "world runs under the menu while the joiner connects");
    conn = false; // the joiner went away again
    Check(app::NotePauseFrame(true, true, true, 1200) == app::PauseAction::StopShipped,
          "connection gone under the menu, no Lua session: stopped again (as shipped)");
    app::SetWindowActiveReader([] { return 0; });
    Check(!app::RunInBackground(), "window inactive, no connection: pauses as shipped");
    conn = true;
    Check(app::RunInBackground(), "window inactive + connection: keeps running in the background");
    app::ResetForTest();
    ho::Logf("  ok: a transport-level connection (before any handshake) makes the session active: the pause menu's "
             "stopped world is set running again, the background runs; without it as shipped");
}

bool RunChunk(lua_State *L, const char *name, const std::string &code) {
    if (luaL_loadbuffer(L, code.data(), code.size(), name) != LUA_OK || lua_pcall(L, 0, 2, 0) != LUA_OK) {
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
return true, "helpers"
)LUA";

const char *kPure = R"LUA(
    local S = Session
    local n = {}
    local function eq(a, b, what) if a ~= b then error(what .. ": got " .. tostring(a) .. ", want " .. tostring(b)) end n[#n+1] = what end
    eq(S.ChooseName("Anna", "SteamAnna"), "Anna", "config name wins")
    eq(S.ChooseName("Player", "SteamAnna"), "SteamAnna", "default config name -> persona")
    eq(S.ChooseName("  ", "SteamAnna"), "SteamAnna", "blank config name -> persona")
    eq(S.ChooseName(nil, "SteamAnna"), "SteamAnna", "no config name -> persona")
    eq(S.ChooseName("Player", nil), "Player", "no persona -> Player")
    eq(S.ChooseName("Player", ""), "Player", "empty persona -> Player")
    eq(S.ChooseName("Player", "A very long Steam persona name here"), "A very long Steam pe", "persona cut to 20 characters")
    -- 0.6.0 (item D): a 9-character CJK name (27 bytes) is kept whole; longer names are cut
    -- between whole UTF-8 characters (20 characters, at most 64 bytes)
    local cjk9 = "\229\188\160\228\184\137\230\157\142\229\155\155\231\142\139\228\186\148\232\181\181\229\133\173\229\173\153"
    eq(#cjk9, 27, "9 CJK characters are 27 bytes")
    eq(S.CleanName(cjk9), cjk9, "9-character CJK name kept whole")
    eq(S.ChooseName("Player", cjk9), cjk9, "9-character CJK persona kept whole")
    local cjk25 = cjk9 .. cjk9 .. cjk9:sub(1, 21)
    local cut = S.CleanName(cjk25)
    eq(#cut, 60, "25 CJK characters cut to 20 characters (60 bytes)")
    eq(cut, cjk25:sub(1, 60), "cut on a character boundary")
    eq(S.CleanName("ab" .. cjk9 .. cjk9 .. cjk9), ("ab" .. cjk9 .. cjk9):sub(1, 2 + 18 * 3), "mixed: 2 ASCII + 18 CJK = 20 characters")
    local emoji = string.rep("\240\159\152\128", 20) -- 20 four-byte characters = 80 bytes
    eq(#S.CleanName(emoji), 64, "4-byte characters: at most 64 bytes, whole characters")
    eq(S.CleanName("abc\228\184"), "abc", "a truncated character at the end is dropped")
    eq(S.ChooseName(" Player ", "X"), "X", "spaces around the default")
    eq(S.CompareVersions("0.5.0", "0.4.1"), 1, "0.5.0 > 0.4.1")
    eq(S.CompareVersions("0.4.10", "0.4.9"), 1, "0.4.10 > 0.4.9")
    eq(S.CompareVersions("0.5", "0.5.0"), 0, "0.5 == 0.5.0")
    eq(S.CompareVersions("0.5.0", "1.0.0"), -1, "0.5.0 < 1.0.0")
    local info = { mod = "0.5.0", protocol = 5 }
    eq(S.CheckLobbyVersion({ ver = "0.5.0", proto = "5" }, info), nil, "same lobby version -> nil")
    local newer = S.CheckLobbyVersion({ ver = "0.5.1", proto = "5" }, info)
    eq(newer ~= nil and newer:find("Update THIS PC to Hades Online 0.5.1", 1, true) ~= nil, true, "host newer -> this PC must update")
    local older = S.CheckLobbyVersion({ ver = "0.4.9", proto = "5" }, info)
    eq(older ~= nil and older:find("HOST must update: Hades Online 0.5.0", 1, true) ~= nil, true, "host older -> host must update")
    local proto = S.CheckLobbyVersion({ ver = "0.5.0", proto = "6" }, info)
    eq(proto ~= nil and proto:find("protocol 6 vs 5", 1, true) ~= nil, true, "same version other protocol")
    local none = S.CheckLobbyVersion({ ver = "", proto = "" }, info)
    eq(none ~= nil and none:find("not a Hades Online lobby", 1, true) ~= nil, true, "no lobby data")
    eq(S.IsSteamAddress("steam:1"), true, "steam: address")
    eq(S.IsSteamAddress("10.0.0.1"), false, "IP is not")
    eq(S.StrictModPeer({ mod = "0.4.1", protocol = 5 }), true, "0.4.1 checks versions strictly")
    eq(S.StrictModPeer({ mod = "0.4.1", protocol = 5, modReal = "0.5.0" }), false, "a mimicking 0.5.0 is not")
    eq(S.StrictModPeer({ mod = "0.5.0", protocol = 5 }), false, "0.5.0 is not strict")
    -- page texts for the Steam path
    local t1 = S.ErrorText("cannot connect to the host through Steam: Steam not available: steam_api64.dll is not loaded",
        "steam:1", nil, info)
    eq(t1:find("no Steam on this PC", 1, true) ~= nil, true, "Steam not available text")
    local t2 = S.ErrorText("connect timeout", "steam:765", nil, info)
    eq(t2:find("not reachable via Steam", 1, true) ~= nil and t2:find("765", 1, true) == nil, true,
        "host not reachable text (no SteamID in it)")
    local t3 = S.ErrorText("could not connect: the host is not reachable through Steam (problem detected locally)", "steam:765", nil, info)
    eq(t3:find("not reachable via Steam", 1, true) ~= nil, true, "transport failure text")
    return true, #n .. " checks: name choice (" .. S.ChooseName("Player", "SteamAnna") .. "), version compare, lobby "
        .. "version data (host newer: '" .. newer .. "'; host older: '" .. older .. "'), strict 0.4.1 peers, Steam page texts"
)LUA";

// Session over the game's composite transport (ENet child + absent Steam child).
const char *kCompositeSession = R"LUA(
    local h = Session.new{ slot = 2, tag = "host", stashKey = false }
    local g = Session.new{ slot = 3, tag = "guest", stashKey = false }
    h:Host(39141, "127.0.0.1")
    local ti = OnlineTransportInfo(2)
    if ti.kind ~= "composite" or not ti.enet.hosting or ti.steam.hosting then
        return false, "transport info: " .. tostring(ti.kind) .. " enet " .. tostring(ti.enet and ti.enet.hosting)
    end
    local hostingText = h:StatusText()
    h.bindAddr = nil -- as if bound to all interfaces: the page names the missing Steam
    local noSteamText = h:StatusText()
    h.bindAddr = "127.0.0.1"
    -- a forced Steam listen fails without Steam, ENet still hosts
    local ok4 = OnlineHost(39142, 4, "127.0.0.1", true)
    local t4 = OnlineTransportInfo(4)
    OnlineDisconnect(4)
    if not ok4 or not t4.enet.hosting or t4.steam.hosting or not tostring(t4.steam.error):find("Steam not available", 1, true) then
        return false, "forced steam host: " .. tostring(ok4) .. " " .. tostring(t4.steam and t4.steam.error)
    end
    g:Join("127.0.0.1", 39141)
    if not pump({ h, g }, 4000, function() return h:IsConnected() and g:IsConnected() end) then
        return false, "not connected over the composite: " .. h.state .. "/" .. g.state
    end
    local peers = OnlineTransportInfo(2).peers
    local child = peers and peers[next(peers)]
    g:Leave("test")
    pump({ h }, 3000, function() return h.state == "Hosting" end)
    local afterText = h:StatusText()
    -- a guest that joins through Steam on a PC without Steam
    local s = Session.new{ slot = 3, tag = "steam guest", stashKey = false }
    s:Join("steam:76561197960287930")
    local errText = s:StatusText()
    h:Leave() s:Leave()
    if not noSteamText:find("No Steam: IP join only (UDP 39141)", 1, true) then return false, noSteamText end
    if h.state ~= "Idle" or not afterText:find("Hosting (0 guests): last player left", 1, true) then return false, afterText end
    if s.state ~= "Idle" or not errText:find("no Steam on this PC", 1, true) then return false, errText end
    return true, string.format("composite: ENet hosts, Steam child off for a loopback bind; forced Steam host -> ENet "
        .. "only ('%s'); guest connected (peer on child %s); pages: '%s' | without Steam: '%s' | after the guest left: "
        .. "'%s' | steam: join without Steam: '%s'", tostring(t4.steam.error), tostring(child), hostingText:gsub("\n", " / "),
        noSteamText:gsub("\n", " / "), afterText:gsub("\n", " / "), errText)
)LUA";

// The host state machine with 0 guests: Hosting is a session, a guest joins later
// (gets the save, see [5c]), leaves -> Hosting, joins again; a lost guest too.
const char *kZeroGuests = R"LUA(
    local h = Session.new{ slot = 2, tag = "host", stashKey = false }
    local changes = {}
    h.onStateChanged = function(_, old, new) changes[#changes + 1] = old .. ">" .. new end
    h:Host(39143, "127.0.0.1")
    if h.state ~= "Hosting" or h:PlayerCount() ~= 1 then return false, "host " .. h.state end
    pump({ h }, 300)
    local t0 = h:StatusText()
    local g = Session.new{ slot = 3, tag = "guest", stashKey = false }
    g:Join("127.0.0.1", 39143)
    if not pump({ h, g }, 4000, function() return h:IsConnected() and g:IsConnected() end) then return false, "join 1" end
    g:Leave("quit")
    pump({ h }, 3000, function() return h.state == "Hosting" end)
    local t1 = h:StatusText()
    g:Join("127.0.0.1", 39143)
    if not pump({ h, g }, 4000, function() return h:IsConnected() and g:IsConnected() end) then return false, "join 2" end
    -- the guest's connection drops without a Bye
    OnlineDisconnect(3)
    g.state = "Idle"
    pump({ h }, 4000, function() return h.state == "Hosting" end)
    local t2 = h:StatusText()
    local lost = h.state
    g:Join("127.0.0.1", 39143)
    local ok3 = pump({ h, g }, 4000, function() return h:IsConnected() and g:IsConnected() end)
    h:Leave() g:Leave()
    local seq = table.concat(changes, " ")
    if not ok3 or lost ~= "Hosting" or seq:find("Lost", 1, true) then return false, seq .. " | " .. t2 end
    return true, string.format("host states: %s; pages: '%s' | '%s' | '%s'", seq, t0:gsub("\n", " / "),
        t1:gsub("\n", " / "), t2:gsub("\n", " / "))
)LUA";

// 0.4.1 <-> 0.6.0 over IP with the real 0.4.1 Session.lua (dist\HadesOnline-0.4.1):
// protocol 6 (M2) no longer talks to protocol 5, in both directions, with the
// version-mismatch text (0.5.0 accepted 0.4.1 through its 0.4.1-compatible Hello).
const char *kInterop041 = R"LUA(
    local path = ...
    local Old = assert(loadfile(path))()
    local oldInfo = Old.LocalInfo()
    oldInfo.mod = "0.4.1" -- OnlineModVersion() is this build's
    local out = {}
    -- 0.4.1 host, new guest
    local h = Old.new{ slot = 2, tag = "0.4.1 host", stashKey = false, info = oldInfo }
    local g = Session.new{ slot = 3, tag = "new guest", stashKey = false }
    h:Host(39144, "127.0.0.1")
    g:Join("127.0.0.1", 39144)
    pump({ h, g }, 6000, function() return g.state == "Error" or (h:IsConnected() and g:IsConnected()) end)
    local ok1 = g.state == "Error" and not h:IsConnected() and tostring(g.error):find("protocol mismatch", 1, true) ~= nil
    out[#out + 1] = string.format("0.4.1 host %s / new guest %s ('%s'; host refusal '%s')", h.state, g.state,
        tostring(g.error), tostring(h.lastRefusal))
    h:Leave() g:Leave()
    -- new host, 0.4.1 guest
    local H = Session.new{ slot = 2, tag = "new host", stashKey = false }
    local G = Old.new{ slot = 3, tag = "0.4.1 guest", stashKey = false, info = oldInfo }
    H:Host(39145, "127.0.0.1")
    G:Join("127.0.0.1", 39145)
    pump({ H, G }, 6000, function() return G.state == "Error" or (H:IsConnected() and G:IsConnected()) end)
    local ok2 = G.state == "Error" and not H:IsConnected() and tostring(H.lastRefusal):find("protocol mismatch", 1, true) ~= nil
    out[#out + 1] = string.format("new host %s / 0.4.1 guest %s ('%s'; host refusal '%s')", H.state, G.state,
        tostring(G.error), tostring(H.lastRefusal))
    H:Leave() G:Leave()
    if not (ok1 and ok2) then return false, table.concat(out, "; ") end
    return true, "refused both ways: " .. table.concat(out, "; ")
)LUA";

} // namespace

namespace ho::test {

void TestSteam(const std::string &sessionLuaPath) {
    ho::Logf("[9] 0.5.0 Steam layer without Steam: parsing, gate, Steam absent, composite transport, focus probe, Lua "
             "helpers, 0-guest host, 0.4.1 interop");
    TestParsing();
    TestGate();
    TestSteamAbsent();
    TestSteamTransportFake();
    TestComposite();
    TestFocusProbe();

    // Lua parts over the game's transport (composite ENet + Steam) on test slots
    ho::net::CloseAllSlots();
    ho::net::SetTransportFactory([] {
        return ho::net::CreateCompositeTransport(ho::net::CreateEnetTransport(), ho::net::CreateSteamTransport());
    });
    lua_State *L = luaL_newstate();
    luaL_openlibs(L);
    ho::lua::Register(L);
    if (luaL_loadfile(L, sessionLuaPath.c_str()) != LUA_OK || lua_pcall(L, 0, 1, 0) != LUA_OK) {
        Check(false, std::string("cannot load Session.lua: ") + lua_tostring(L, -1));
        lua_close(L);
        return;
    }
    lua_setglobal(L, "Session");
    RunChunk(L, "helpers", kHelpers);
    RunChunk(L, "name choice, version data, page texts", kPure);
    RunChunk(L, "session over the composite transport (ENet + absent Steam)", kCompositeSession);
    RunChunk(L, "host state machine with 0 guests, leave, lost, rejoin", kZeroGuests);

    // 0.4.1 interop with the shipped 0.4.1 Session.lua, if the zip's folder is there
    const std::filesystem::path old = std::filesystem::path(sessionLuaPath).parent_path() / ".." / ".." / ".." / ".." /
                                      "dist" / "HadesOnline-0.4.1" / "Mods" / "HadesOnline" / "scripts" / "net" /
                                      "Session.lua";
    std::error_code ec;
    if (std::filesystem::exists(old, ec)) {
        if (luaL_loadbuffer(L, kInterop041, strlen(kInterop041), "0.4.1 interop") == LUA_OK) {
            const std::string p = old.lexically_normal().string();
            lua_pushstring(L, p.c_str());
            if (lua_pcall(L, 1, 2, 0) != LUA_OK) {
                Check(false, std::string("0.4.1 interop Lua error: ") + lua_tostring(L, -1));
            } else {
                const bool ok = lua_toboolean(L, -2) != 0;
                const char *msg = lua_tostring(L, -1);
                Check(ok, std::string("0.4.1 <-> 0.6.0 over IP refused: ") + (msg ? msg : ""));
                ho::Logf("  %s: 0.4.1 <-> 0.6.0 over IP refused (real 0.4.1 Session.lua): %s", ok ? "ok" : "FAIL",
                         msg ? msg : "");
            }
            lua_settop(L, 0);
        }
    } else {
        ho::Logf("  skipped: 0.4.1 interop (%s not found)", old.string().c_str());
    }
    lua_close(L);
    ho::net::CloseAllSlots();
    ho::net::SetTransportFactory(nullptr);
    ho::lua::Shutdown();
}

} // namespace ho::test
