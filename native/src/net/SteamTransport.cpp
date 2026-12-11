// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "net/SteamTransport.h"

#include <windows.h>

#include <atomic>
#include <deque>
#include <map>
#include <mutex>
#include <thread>
#include <unordered_map>

#include "Log.h"
#include "net/SteamApi.h"

namespace ho::net {

namespace {

using steam::HSteamListenSocket;
using steam::HSteamNetConnection;

constexpr ULONGLONG kGateWaitMs = 3000;     // a joiner's lobby membership may reach us a little later
constexpr ULONGLONG kGateRecheckMs = 100;
constexpr ULONGLONG kOrphanKeepMs = 5000;
constexpr DWORD kLoopSleepMs = 1;

// ---------------------------------------------------------------- status callbacks
// Connection-status callbacks arrive on whichever thread runs the callbacks (our
// network threads; possibly the game's SteamAPI_RunCallbacks). They are routed
// by listen socket / connection handle into the owner's inbox.
struct StatusEvent {
    HSteamNetConnection conn = 0;
    HSteamListenSocket listen = 0;
    int state = 0;
    int oldState = 0;
    int endReason = 0;
    std::string debug;
    uint64_t remote = 0;
    ULONGLONG at = 0;
};

std::mutex gRegMutex;
std::unordered_map<HSteamListenSocket, uint32_t> gListenOwner;
std::unordered_map<HSteamNetConnection, uint32_t> gConnOwner;
std::unordered_map<uint32_t, std::vector<StatusEvent>> gInbox;
std::vector<StatusEvent> gOrphans;
std::atomic<uint32_t> gNextTransportId{1};

SteamGateProvider gGate;
std::mutex gGateMutex;
std::atomic<uint64_t> gAccepted{0}, gRefused{0}, gSendFailed{0};

void __cdecl OnStatusChanged(steam::NetConnectionStatusChanged *p) {
    if (!p)
        return;
    StatusEvent e;
    e.conn = p->conn;
    e.listen = p->info.listenSocket;
    e.state = p->info.state;
    e.oldState = p->oldState;
    e.endReason = p->info.endReason;
    p->info.endDebug[sizeof(p->info.endDebug) - 1] = 0;
    e.debug = p->info.endDebug;
    if (p->info.identityRemote.type == steam::kIdentityTypeSteamID)
        e.remote = p->info.identityRemote.steamId64;
    e.at = GetTickCount64();
    std::lock_guard lock(gRegMutex);
    uint32_t owner = 0;
    if (auto it = gConnOwner.find(e.conn); it != gConnOwner.end())
        owner = it->second;
    else if (auto il = gListenOwner.find(e.listen); e.listen && il != gListenOwner.end())
        owner = il->second;
    if (owner)
        gInbox[owner].push_back(std::move(e));
    else
        gOrphans.push_back(std::move(e));
}

steam::NetConfigValue StatusCallbackOption() {
    steam::NetConfigValue v{};
    v.value = steam::kConfigCallbackConnectionStatusChanged;
    v.dataType = steam::kConfigDataTypePtr;
    v.val.ptr = reinterpret_cast<void *>(&OnStatusChanged);
    return v;
}

const char *StateName(int s) {
    switch (s) {
    case steam::kConnNone: return "none";
    case steam::kConnConnecting: return "connecting";
    case steam::kConnFindingRoute: return "finding route";
    case steam::kConnConnected: return "connected";
    case steam::kConnClosedByPeer: return "closed by peer";
    case steam::kConnProblemDetectedLocally: return "problem detected locally";
    }
    return "other";
}

constexpr int kEResultLimitExceeded = 25; // k_EResultLimitExceeded: the connection's send buffer is full
constexpr size_t kBacklogLimitBytes = 64u * 1024u * 1024u;
std::atomic<uint64_t> gHeld{0};

struct Outgoing {
    uint32_t peer = 0;
    bool reliable = false;
    std::vector<uint8_t> bytes;
    bool disconnect = false;
};

struct Peer {
    uint32_t id = 0; // transport peer id once announced (Connected event)
    HSteamNetConnection conn = 0;
    bool incoming = false;
    bool accepted = false; // host: AcceptConnection done
    uint64_t remote = 0;
    ULONGLONG gateDeadline = 0;
    ULONGLONG nextGateCheck = 0;
};

class SteamTransport final : public ITransport {
  public:
    explicit SteamTransport(size_t incomingLimit)
        : m_tid(gNextTransportId++), m_incomingLimit(incomingLimit ? incomingLimit : 1) {}
    ~SteamTransport() override { Close(); }

    uint64_t DroppedIncoming() const override { return m_droppedIncoming; }

    bool Host(uint16_t, size_t, const std::string &) override {
        Close();
        const steam::Api *api = steam::GetRetry();
        if (!api)
            return Fail("Steam not available: " + steam::UnavailableReason());
        const auto opt = StatusCallbackOption();
        // not under gRegMutex: early callbacks wait in gOrphans until the handle is registered
        const HSteamListenSocket s = api->Ns_CreateListenSocketP2P(steam::Sockets(), 0, 1, &opt);
        if (s) {
            std::lock_guard lock(gRegMutex);
            gListenOwner[s] = m_tid;
        }
        if (!s)
            return Fail("CreateListenSocketP2P failed");
        m_listen = s;
        m_isServer = true;
        m_state = TransportState::Listening;
        Logf("[steam-net] listening for Steam P2P connections (virtual port 0); only members of our lobby are accepted");
        StartThread();
        return true;
    }

    bool Connect(const std::string &addr, uint16_t) override {
        Close();
        const uint64_t id = steam::ParseSteamAddress(addr) ? steam::ParseSteamAddress(addr) : steam::ParseId(addr);
        if (!id)
            return Fail("not a Steam address: '" + addr + "'");
        const steam::Api *api = steam::GetRetry();
        if (!api)
            return Fail("Steam not available: " + steam::UnavailableReason());
        steam::NetIdentity ident{};
        api->Identity_SetSteamID64(&ident, id);
        const auto opt = StatusCallbackOption();
        const HSteamNetConnection c = api->Ns_ConnectP2P(steam::Sockets(), &ident, 0, 1, &opt);
        if (c) {
            std::lock_guard lock(gRegMutex);
            gConnOwner[c] = m_tid;
        }
        if (!c)
            return Fail("ConnectP2P failed");
        Peer p;
        p.conn = c;
        p.remote = id;
        m_peers[c] = p;
        m_isServer = false;
        m_state = TransportState::Connecting;
        Logf("[steam-net] connecting to the host through Steam (P2P, relayed)");
        StartThread();
        return true;
    }

    bool Send(uint32_t peer, uint8_t channel, bool reliable, std::vector<uint8_t> bytes) override {
        if (m_state != TransportState::Connected || channel >= kChannelCount)
            return false;
        std::lock_guard lock(m_queueMutex);
        Outgoing o;
        o.peer = peer;
        o.reliable = reliable;
        o.bytes = std::move(bytes);
        m_outgoing.push_back(std::move(o));
        return true;
    }

    bool DisconnectPeer(uint32_t peer) override {
        if (m_state != TransportState::Connected || peer == kAllPeers)
            return false;
        std::lock_guard lock(m_queueMutex);
        Outgoing o;
        o.peer = peer;
        o.disconnect = true;
        m_outgoing.push_back(std::move(o));
        return true;
    }

    size_t Poll(std::vector<NetEvent> &out) override {
        std::lock_guard lock(m_queueMutex);
        const size_t n = m_incoming.size();
        for (auto &e : m_incoming)
            out.push_back(std::move(e));
        m_incoming.clear();
        return n;
    }

    void Close() override {
        if (m_thread.joinable()) {
            m_stop = true;
            m_thread.join();
        }
        m_stop = false;
        const steam::Api *api = steam::Get();
        if (api) {
            for (auto &[h, p] : m_peers)
                api->Ns_CloseConnection(steam::Sockets(), h, steam::kEndAppMin, "Hades Online: closed", true);
            if (m_listen)
                api->Ns_CloseListenSocket(steam::Sockets(), m_listen);
        }
        {
            std::lock_guard lock(gRegMutex);
            for (auto &[h, p] : m_peers)
                gConnOwner.erase(h);
            if (m_listen)
                gListenOwner.erase(m_listen);
            gInbox.erase(m_tid);
        }
        if (!m_peers.empty() || m_listen)
            Logf("[steam-net] closed (%zu connection(s)%s)", m_peers.size(), m_listen ? ", listen socket" : "");
        m_peers.clear();
        // 0.5.2: also the id table and the send backlog. A guest that left and joined again in the same
        // process kept the old connection handle here and every send to "all peers" also went to it
        // (EResult 8, about once per frame in the log; the new connection was not affected).
        m_byId.clear();
        m_backlog.clear();
        m_backlogBytes = 0;
        m_listen = 0;
        {
            std::lock_guard lock(m_queueMutex);
            m_outgoing.clear();
            m_incoming.clear();
        }
        if (m_state != TransportState::Failed)
            m_state = TransportState::Idle;
    }

    TransportState GetState() const override { return m_state; }

    std::string GetLastError() const override {
        std::lock_guard lock(m_errorMutex);
        return m_lastError;
    }

  private:
    bool Fail(const std::string &message) {
        SetError(message);
        Logf("[steam-net] error: %s", message.c_str());
        m_state = TransportState::Failed;
        return false;
    }

    void SetError(const std::string &message) {
        std::lock_guard lock(m_errorMutex);
        m_lastError = message;
    }

    void StartThread() {
        m_stop = false;
        m_thread = std::thread([this] { ThreadMain(); });
    }

    void Push(NetEvent &&e) {
        uint64_t dropped = 0;
        {
            std::lock_guard lock(m_queueMutex);
            if (m_incoming.size() >= m_incomingLimit && DroppableWhenFull(e))
                dropped = ++m_droppedIncoming;
            else
                m_incoming.push_back(std::move(e));
        }
        if (dropped == 1 || (dropped && dropped % 10000 == 0))
            Logf("[steam-net] incoming queue full (%zu events, nobody polls): dropped %llu unreliable message(s) so far",
                 m_incomingLimit, static_cast<unsigned long long>(dropped));
    }

    void Announce(Peer &p) {
        p.id = m_nextPeerId++;
        m_byId[p.id] = p.conn;
        m_state = TransportState::Connected;
        NetEvent e;
        e.type = NetEvent::Type::Connected;
        e.peer = p.id;
        Push(std::move(e));
        Logf("[steam-net] peer %u connected (%s)", p.id, p.incoming ? "incoming, lobby member" : "to the host");
    }

    // The connection is gone (closed by the peer, a local problem, or closed by us).
    void Gone(HSteamNetConnection h, const char *why) {
        auto it = m_peers.find(h);
        if (it == m_peers.end())
            return;
        const Peer p = it->second;
        m_peers.erase(it);
        {
            std::lock_guard lock(gRegMutex);
            gConnOwner.erase(h);
        }
        if (p.id) {
            m_byId.erase(p.id);
            Logf("[steam-net] peer %u disconnected (%s)", p.id, why);
            NetEvent e;
            e.type = NetEvent::Type::Disconnected;
            e.peer = p.id;
            Push(std::move(e));
        }
        if (m_isServer) {
            if (m_byId.empty() && m_state == TransportState::Connected)
                m_state = TransportState::Listening;
        } else if (!p.id) {
            SetError(std::string("the host is not reachable through Steam (") + why + ")");
            Logf("[steam-net] connection to the host failed: %s", why);
            m_state = TransportState::Disconnected;
        } else {
            m_state = TransportState::Disconnected;
        }
    }

    bool CheckGate(Peer &p, std::string &why) {
        steam::GateInput in;
        in.remote = p.remote;
        {
            std::lock_guard lock(gGateMutex);
            if (!gGate) {
                why = "refused: no lobby gate (Steam lobby code not initialised)";
                return false;
            }
            gGate(in);
        }
        in.remote = p.remote;
        return steam::GateAllows(in, why);
    }

    void HandleStatus(const steam::Api *api, const StatusEvent &e) {
        void *ns = steam::Sockets();
        auto it = m_peers.find(e.conn);
        if (e.state == steam::kConnConnecting && m_isServer && it == m_peers.end()) {
            Peer p;
            p.conn = e.conn;
            p.incoming = true;
            p.remote = e.remote;
            p.gateDeadline = e.at + kGateWaitMs;
            m_peers[e.conn] = p;
            {
                std::lock_guard lock(gRegMutex);
                gConnOwner[e.conn] = m_tid;
            }
            Logf("[steam-net] incoming Steam connection: checking lobby membership");
            TryAccept(api, m_peers[e.conn], e.at);
            return;
        }
        if (it == m_peers.end())
            return;
        Peer &p = it->second;
        switch (e.state) {
        case steam::kConnConnected:
            if (!p.id)
                Announce(p);
            break;
        case steam::kConnClosedByPeer:
        case steam::kConnProblemDetectedLocally: {
            char why[200];
            snprintf(why, sizeof(why), "%s, reason %d%s%s", StateName(e.state), e.endReason,
                     (!m_isServer && !e.debug.empty()) ? ": " : "", (!m_isServer) ? e.debug.c_str() : "");
            api->Ns_CloseConnection(ns, e.conn, 0, nullptr, false);
            Gone(e.conn, why);
            break;
        }
        default:
            break;
        }
    }

    void TryAccept(const steam::Api *api, Peer &p, ULONGLONG now) {
        std::string why;
        if (CheckGate(p, why)) {
            const int r = api->Ns_AcceptConnection(steam::Sockets(), p.conn);
            p.accepted = true;
            ++gAccepted;
            Logf("[steam-net] incoming connection %s; AcceptConnection -> %d", why.c_str(), r);
            if (r != steam::kEResultOK) {
                api->Ns_CloseConnection(steam::Sockets(), p.conn, 0, nullptr, false);
                Gone(p.conn, "accept failed");
            }
            return;
        }
        if (now < p.gateDeadline && why.find("forced") == std::string::npos) {
            p.nextGateCheck = now + kGateRecheckMs;
            return; // check again shortly (lobby membership may still be on its way)
        }
        ++gRefused;
        Logf("[steam-net] incoming connection %s: closed (%llu refused so far)", why.c_str(),
             static_cast<unsigned long long>(gRefused.load()));
        api->Ns_CloseConnection(steam::Sockets(), p.conn, steam::kEndAppMin + 1, "Hades Online: not in the host's lobby",
                                false);
        const HSteamNetConnection h = p.conn;
        m_peers.erase(h);
        std::lock_guard lock(gRegMutex);
        gConnOwner.erase(h);
    }

    // 0.5.1: a reliable message Steam could not take yet (send buffer full) waits here, in order.
    void Hold(HSteamNetConnection h, const std::vector<uint8_t> &bytes) {
        auto &q = m_backlog[h];
        if (m_backlogBytes + bytes.size() > kBacklogLimitBytes) {
            const uint64_t n = ++gSendFailed;
            if (n <= 5 || n % 1000 == 0)
                Logf("[steam-net] send backlog full (%zu bytes waiting): a reliable message of %zu bytes is DROPPED "
                     "(%llu failures so far)",
                     m_backlogBytes, bytes.size(), static_cast<unsigned long long>(n));
            return;
        }
        if (q.empty()) {
            const uint64_t n = ++gHeld;
            if (n <= 5 || n % 100 == 0)
                Logf("[steam-net] Steam's send buffer is full: reliable messages wait in order and go out as it "
                     "drains (%llu time(s) so far)",
                     static_cast<unsigned long long>(n));
        }
        m_backlogBytes += bytes.size();
        q.push_back(bytes);
    }

    // Sends what waits, oldest first, until Steam's buffer is full again.
    void FlushBacklog(const steam::Api *api) {
        void *ns = steam::Sockets();
        for (auto it = m_backlog.begin(); it != m_backlog.end();) {
            auto &q = it->second;
            if (m_peers.find(it->first) == m_peers.end()) {
                for (const auto &b : q)
                    m_backlogBytes -= b.size();
                it = m_backlog.erase(it);
                continue;
            }
            size_t sent = 0;
            while (!q.empty()) {
                const auto &b = q.front();
                const int r = api->Ns_SendMessageToConnection(ns, it->first, b.data(), static_cast<uint32_t>(b.size()),
                                                              steam::kSendReliableNoNagle, nullptr);
                if (r == kEResultLimitExceeded)
                    break;
                if (r != steam::kEResultOK) {
                    const uint64_t n = ++gSendFailed;
                    if (n <= 5 || n % 1000 == 0)
                        Logf("[steam-net] send of %zu waiting bytes (reliable) failed: EResult %d (%llu failures so far)",
                             b.size(), r, static_cast<unsigned long long>(n));
                }
                m_backlogBytes -= b.size();
                q.pop_front();
                ++sent;
            }
            if (q.empty() && sent > 0)
                Logf("[steam-net] send backlog drained (%zu message(s) sent late)", sent);
            if (q.empty())
                it = m_backlog.erase(it);
            else
                ++it;
        }
    }

    void SendNow(const steam::Api *api, const Outgoing &o) {
        void *ns = steam::Sockets();
        if (o.disconnect) {
            auto it = m_byId.find(o.peer);
            if (it == m_byId.end())
                return;
            const HSteamNetConnection h = it->second;
            api->Ns_CloseConnection(ns, h, steam::kEndAppMin, "Hades Online: disconnected by the host", true);
            Gone(h, "disconnected by us");
            return;
        }
        const int flags = o.reliable ? steam::kSendReliableNoNagle : steam::kSendUnreliableNoNagle;
        auto one = [&](HSteamNetConnection h) {
            // 0.5.1: reliable messages keep their order. While earlier ones wait for room in Steam's
            // send buffer (512 KB; a 628 KB save in 21 chunks overflowed it between two PCs: chunks
            // 15-18 were dropped with EResult 25), later ones queue behind them.
            if (o.reliable) {
                auto b = m_backlog.find(h);
                if (b != m_backlog.end() && !b->second.empty()) {
                    Hold(h, o.bytes);
                    return;
                }
            }
            const int r = api->Ns_SendMessageToConnection(ns, h, o.bytes.data(), static_cast<uint32_t>(o.bytes.size()),
                                                          flags, nullptr);
            if (r == kEResultLimitExceeded && o.reliable) {
                Hold(h, o.bytes);
                return;
            }
            if (r != steam::kEResultOK) {
                const uint64_t n = ++gSendFailed;
                if (n <= 5 || n % 1000 == 0)
                    Logf("[steam-net] send of %zu bytes (%s) failed: EResult %d (%llu failures so far)", o.bytes.size(),
                         o.reliable ? "reliable" : "unreliable", r, static_cast<unsigned long long>(n));
            }
        };
        if (o.peer == kAllPeers) {
            for (auto &[id, h] : m_byId)
                one(h);
        } else if (auto it = m_byId.find(o.peer); it != m_byId.end()) {
            one(it->second);
        }
    }

    void Receive(const steam::Api *api) {
        void *ns = steam::Sockets();
        steam::NetMessage *msgs[64];
        for (auto &[id, h] : m_byId) {
            for (int round = 0; round < 8; ++round) {
                const int n = api->Ns_ReceiveMessagesOnConnection(ns, h, msgs, 64);
                if (n <= 0)
                    break;
                for (int i = 0; i < n; ++i) {
                    NetEvent e;
                    e.type = NetEvent::Type::Message;
                    e.peer = id;
                    e.channel = (msgs[i]->flags & steam::kSendReliableFlag) ? kChannelReliable : kChannelUnreliable;
                    const auto *d = static_cast<const uint8_t *>(msgs[i]->data);
                    e.data.assign(d, d + (msgs[i]->size > 0 ? msgs[i]->size : 0));
                    api->Message_Release(msgs[i]);
                    Push(std::move(e));
                }
                if (n < 64)
                    break;
            }
        }
    }

    std::vector<StatusEvent> TakeEvents() {
        std::vector<StatusEvent> out;
        std::lock_guard lock(gRegMutex);
        if (auto it = gInbox.find(m_tid); it != gInbox.end()) {
            out.swap(it->second);
        }
        // orphans: events that arrived before the handle was registered
        const ULONGLONG now = GetTickCount64();
        for (size_t i = 0; i < gOrphans.size();) {
            const auto &e = gOrphans[i];
            const auto own = gConnOwner.find(e.conn);
            const bool mine = (m_listen && e.listen == m_listen) || (own != gConnOwner.end() && own->second == m_tid);
            if (mine) {
                out.push_back(e);
                gOrphans.erase(gOrphans.begin() + static_cast<long long>(i));
            } else if (now - e.at > kOrphanKeepMs) {
                gOrphans.erase(gOrphans.begin() + static_cast<long long>(i));
            } else {
                ++i;
            }
        }
        return out;
    }

    void Step(const steam::Api *api) {
        api->Ns_RunCallbacks(steam::Sockets());
        for (const auto &e : TakeEvents())
            HandleStatus(api, e);
        const ULONGLONG now = GetTickCount64();
        std::vector<HSteamNetConnection> waiting;
        for (auto &[h, p] : m_peers)
            if (p.incoming && !p.accepted && p.nextGateCheck && now >= p.nextGateCheck)
                waiting.push_back(h);
        for (HSteamNetConnection h : waiting)
            if (auto it = m_peers.find(h); it != m_peers.end())
                TryAccept(api, it->second, now);
        FlushBacklog(api);
        std::deque<Outgoing> batch;
        {
            std::lock_guard lock(m_queueMutex);
            batch.swap(m_outgoing);
        }
        for (const auto &o : batch)
            SendNow(api, o);
        Receive(api);
    }

    void ThreadMain() {
        const steam::Api *api = steam::Get();
        if (!api)
            return;
        while (!m_stop) {
            Step(api);
            Sleep(kLoopSleepMs);
        }
        Step(api); // last outgoing (a Bye queued right before Close)
    }

    const uint32_t m_tid;
    HSteamListenSocket m_listen = 0;
    bool m_isServer = false;
    std::thread m_thread;
    std::atomic<bool> m_stop{false};
    std::atomic<TransportState> m_state{TransportState::Idle};

    // network thread (and Host/Connect/Close while it does not run)
    std::map<HSteamNetConnection, Peer> m_peers;
    std::map<uint32_t, HSteamNetConnection> m_byId;
    uint32_t m_nextPeerId = 1;
    // 0.5.1: reliable messages waiting for room in Steam's send buffer, per connection, in order
    std::map<HSteamNetConnection, std::deque<std::vector<uint8_t>>> m_backlog;
    size_t m_backlogBytes = 0;

    std::mutex m_queueMutex;
    std::deque<Outgoing> m_outgoing;
    std::vector<NetEvent> m_incoming;
    const size_t m_incomingLimit;
    std::atomic<uint64_t> m_droppedIncoming{0};

    mutable std::mutex m_errorMutex;
    std::string m_lastError;
};

} // namespace

std::unique_ptr<ITransport> CreateSteamTransport(size_t incomingLimit) {
    return std::make_unique<SteamTransport>(incomingLimit);
}

void SetSteamGateProvider(SteamGateProvider provider) {
    std::lock_guard lock(gGateMutex);
    gGate = std::move(provider);
}

SteamTransportStats GetSteamTransportStats() {
    SteamTransportStats s;
    s.accepted = gAccepted;
    s.refused = gRefused;
    s.sendFailed = gSendFailed;
    return s;
}

} // namespace ho::net
