// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// ENet implementation of ITransport. All ENet calls for one host happen on that
// transport's network thread (ENet hosts are not thread-safe); the game thread
// only touches the mutex-protected queues.
#include "net/ITransport.h"

#include <enet/enet.h>

#include <atomic>
#include <deque>
#include <mutex>
#include <thread>
#include <unordered_map>

#include "Log.h"

namespace ho::net {

const char *ToString(TransportState state) {
    switch (state) {
    case TransportState::Idle: return "idle";
    case TransportState::Listening: return "listening";
    case TransportState::Connecting: return "connecting";
    case TransportState::Connected: return "connected";
    case TransportState::Disconnected: return "disconnected";
    case TransportState::Failed: return "failed";
    }
    return "unknown";
}

namespace {

std::mutex gEnetInitMutex;
int gEnetUsers = 0;

bool AcquireEnet() {
    std::lock_guard lock(gEnetInitMutex);
    if (gEnetUsers == 0 && enet_initialize() != 0)
        return false;
    ++gEnetUsers;
    return true;
}

void ReleaseEnet() {
    std::lock_guard lock(gEnetInitMutex);
    if (gEnetUsers > 0 && --gEnetUsers == 0)
        enet_deinitialize();
}

constexpr enet_uint32 kServiceTimeoutMs = 2;
constexpr enet_uint32 kConnectTimeoutMs = 5000;

struct Outgoing {
    uint32_t peer;
    uint8_t channel;
    bool reliable;
    std::vector<uint8_t> bytes;
    bool disconnect = false; // DisconnectPeer: enet_peer_disconnect_later(peer)
};

class EnetTransport final : public ITransport {
  public:
    explicit EnetTransport(size_t incomingLimit) : m_incomingLimit(incomingLimit ? incomingLimit : 1) {}
    ~EnetTransport() override { Close(); }

    uint64_t DroppedIncoming() const override { return m_droppedIncoming; }

    bool Host(uint16_t port, size_t maxPeers, const std::string &bindAddr) override {
        Close();
        if (!AcquireEnet())
            return Fail("enet_initialize failed");
        m_enetAcquired = true;

        ENetAddress address{};
        address.host = ENET_HOST_ANY;
        if (!bindAddr.empty() && enet_address_set_host_ip(&address, bindAddr.c_str()) != 0)
            return Fail("invalid bind address '" + bindAddr + "'");
        address.port = port;
        m_host = enet_host_create(&address, maxPeers ? maxPeers : 1, kChannelCount, 0, 0);
        if (!m_host)
            return Fail("enet_host_create failed for UDP port " + std::to_string(port) + " (port in use?)");

        m_isServer = true;
        m_state = TransportState::Listening;
        Logf("[net] hosting on %s:%u (max %zu peers)", bindAddr.empty() ? "*" : bindAddr.c_str(), port, maxPeers);
        StartThread();
        return true;
    }

    bool Connect(const std::string &addr, uint16_t port) override {
        Close();
        if (!AcquireEnet())
            return Fail("enet_initialize failed");
        m_enetAcquired = true;

        m_host = enet_host_create(nullptr, 1, kChannelCount, 0, 0);
        if (!m_host)
            return Fail("enet_host_create (client) failed");

        m_isServer = false;
        m_connectAddr = addr;
        m_connectPort = port;
        m_state = TransportState::Connecting;
        Logf("[net] connecting to %s:%u", addr.c_str(), port);
        StartThread(); // name resolution + connect happen on the network thread
        return true;
    }

    bool Send(uint32_t peer, uint8_t channel, bool reliable, std::vector<uint8_t> bytes) override {
        if (m_state != TransportState::Connected || channel >= kChannelCount)
            return false;
        std::lock_guard lock(m_queueMutex);
        m_outgoing.push_back(Outgoing{peer, channel, reliable, std::move(bytes)});
        return true;
    }

    bool DisconnectPeer(uint32_t peer) override {
        if (m_state != TransportState::Connected || peer == kAllPeers)
            return false;
        std::lock_guard lock(m_queueMutex);
        Outgoing o{peer, 0, true, {}};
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
        if (m_host) { // thread never started or already destroyed it
            enet_host_destroy(m_host);
            m_host = nullptr;
        }
        if (m_enetAcquired) {
            ReleaseEnet();
            m_enetAcquired = false;
        }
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
        {
            std::lock_guard lock(m_errorMutex);
            m_lastError = message;
        }
        Logf("[net] error: %s", message.c_str());
        if (m_host) {
            enet_host_destroy(m_host);
            m_host = nullptr;
        }
        if (m_enetAcquired) {
            ReleaseEnet();
            m_enetAcquired = false;
        }
        m_state = TransportState::Failed;
        return false;
    }

    void StartThread() {
        m_stop = false;
        m_thread = std::thread([this] { ThreadMain(); });
    }

    // Network thread. Nobody polls while the game's main loop is paused (window
    // in the background): when the queue is full, unreliable messages are
    // dropped, reliable ones and connect/disconnect events are kept (decision 8).
    void Push(NetEvent &&e) {
        uint64_t dropped = 0;
        {
            std::lock_guard lock(m_queueMutex);
            if (m_incoming.size() >= m_incomingLimit && DroppableWhenFull(e)) {
                dropped = ++m_droppedIncoming;
            } else {
                m_incoming.push_back(std::move(e));
            }
        }
        if (dropped == 1 || (dropped && dropped % 10000 == 0))
            Logf("[net] incoming queue full (%zu events, nobody polls: game loop paused?): dropped %llu unreliable "
                 "message(s) so far; reliable messages are kept",
                 m_incomingLimit, static_cast<unsigned long long>(dropped));
    }

    void SetErrorFromThread(const std::string &message) {
        std::lock_guard lock(m_errorMutex);
        m_lastError = message;
    }

    void ThreadMain() {
        if (!m_isServer) {
            ENetAddress address{};
            if (enet_address_set_host(&address, m_connectAddr.c_str()) != 0) {
                SetErrorFromThread("cannot resolve address '" + m_connectAddr + "'");
                Logf("[net] cannot resolve '%s'", m_connectAddr.c_str());
                m_state = TransportState::Failed;
                DestroyHost();
                return;
            }
            address.port = m_connectPort;
            ENetPeer *peer = enet_host_connect(m_host, &address, kChannelCount, 0);
            if (!peer) {
                SetErrorFromThread("enet_host_connect failed");
                m_state = TransportState::Failed;
                DestroyHost();
                return;
            }
            enet_peer_timeout(peer, 0, kConnectTimeoutMs, kConnectTimeoutMs);
        }

        std::deque<Outgoing> batch;
        while (!m_stop) {
            {
                std::lock_guard lock(m_queueMutex);
                batch.swap(m_outgoing);
            }
            for (auto &o : batch)
                SendNow(o);
            batch.clear();

            ENetEvent ev{};
            enet_uint32 timeout = kServiceTimeoutMs;
            while (!m_stop && enet_host_service(m_host, &ev, timeout) > 0) {
                timeout = 0;
                HandleEvent(ev);
            }
        }

        // Graceful shutdown: ask every peer to disconnect, give it a moment.
        for (auto &[id, peer] : m_peers)
            enet_peer_disconnect(peer, 0);
        if (!m_peers.empty()) {
            ENetEvent ev{};
            const DWORD deadline = GetTickCount() + 300;
            while (!m_peers.empty() && GetTickCount() < deadline && enet_host_service(m_host, &ev, 20) >= 0) {
                if (ev.type == ENET_EVENT_TYPE_DISCONNECT)
                    m_peers.erase(static_cast<uint32_t>(reinterpret_cast<uintptr_t>(ev.peer->data)));
                else if (ev.type == ENET_EVENT_TYPE_RECEIVE)
                    enet_packet_destroy(ev.packet);
                ev = {};
            }
            for (auto &[id, peer] : m_peers)
                enet_peer_reset(peer);
        }
        m_peers.clear();
        DestroyHost();
    }

    void DestroyHost() {
        if (m_host) {
            enet_host_flush(m_host);
            enet_host_destroy(m_host);
            m_host = nullptr;
        }
    }

    void SendNow(const Outgoing &o) {
        if (o.disconnect) {
            auto it = m_peers.find(o.peer);
            if (it != m_peers.end())
                enet_peer_disconnect_later(it->second, 0);
            return;
        }
        ENetPacket *packet = enet_packet_create(o.bytes.data(), o.bytes.size(),
                                                o.reliable ? ENET_PACKET_FLAG_RELIABLE : 0);
        if (!packet)
            return;
        if (o.peer == kAllPeers) {
            enet_host_broadcast(m_host, o.channel, packet); // takes ownership
            return;
        }
        auto it = m_peers.find(o.peer);
        if (it == m_peers.end() || enet_peer_send(it->second, o.channel, packet) != 0)
            enet_packet_destroy(packet);
    }

    void HandleEvent(ENetEvent &ev) {
        switch (ev.type) {
        case ENET_EVENT_TYPE_CONNECT: {
            const uint32_t id = m_nextPeerId++;
            ev.peer->data = reinterpret_cast<void *>(static_cast<uintptr_t>(id));
            m_peers[id] = ev.peer;
            enet_peer_timeout(ev.peer, 0, 10000, 30000);
            char ip[64] = "?";
            enet_address_get_host_ip(&ev.peer->address, ip, sizeof(ip));
            Logf("[net] peer %u connected from %s:%u", id, ip, ev.peer->address.port);
            m_state = TransportState::Connected;
            NetEvent e;
            e.type = NetEvent::Type::Connected;
            e.peer = id;
            Push(std::move(e));
            break;
        }
        case ENET_EVENT_TYPE_RECEIVE: {
            NetEvent e;
            e.type = NetEvent::Type::Message;
            e.peer = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(ev.peer->data));
            e.channel = ev.channelID;
            e.data.assign(ev.packet->data, ev.packet->data + ev.packet->dataLength);
            enet_packet_destroy(ev.packet);
            Push(std::move(e));
            break;
        }
        case ENET_EVENT_TYPE_DISCONNECT: {
            const uint32_t id = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(ev.peer->data));
            ev.peer->data = nullptr;
            if (id == 0) {
                // never got CONNECT: the connection attempt failed / timed out
                SetErrorFromThread("connection attempt failed or timed out");
                Logf("[net] connection to %s:%u failed or timed out", m_connectAddr.c_str(), m_connectPort);
                m_state = TransportState::Disconnected;
                break;
            }
            m_peers.erase(id);
            Logf("[net] peer %u disconnected", id);
            NetEvent e;
            e.type = NetEvent::Type::Disconnected;
            e.peer = id;
            Push(std::move(e));
            if (m_peers.empty())
                m_state = m_isServer ? TransportState::Listening : TransportState::Disconnected;
            break;
        }
        default:
            break;
        }
    }

    ENetHost *m_host = nullptr;
    bool m_enetAcquired = false;
    bool m_isServer = false;
    std::string m_connectAddr;
    uint16_t m_connectPort = 0;

    std::thread m_thread;
    std::atomic<bool> m_stop{false};
    std::atomic<TransportState> m_state{TransportState::Idle};

    // network-thread only
    std::unordered_map<uint32_t, ENetPeer *> m_peers;
    uint32_t m_nextPeerId = 1;

    std::mutex m_queueMutex;
    std::deque<Outgoing> m_outgoing;
    std::vector<NetEvent> m_incoming;
    const size_t m_incomingLimit;
    std::atomic<uint64_t> m_droppedIncoming{0};

    mutable std::mutex m_errorMutex;
    std::string m_lastError;
};

} // namespace

std::unique_ptr<ITransport> CreateEnetTransport(size_t incomingLimit) {
    return std::make_unique<EnetTransport>(incomingLimit);
}

} // namespace ho::net
