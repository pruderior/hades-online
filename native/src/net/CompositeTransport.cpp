// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "net/CompositeTransport.h"

#include "Log.h"
#include "net/SteamLogic.h"

namespace ho::net {

CompositeTransport::CompositeTransport(std::vector<CompositeChild> children) {
    for (auto &c : children) {
        Child ch;
        ch.name = c.name;
        ch.t = std::move(c.transport);
        ch.steam = c.steamAddresses;
        m_children.push_back(std::move(ch));
    }
}

CompositeTransport::~CompositeTransport() { Close(); }

uint32_t CompositeTransport::FindComposite(size_t child, uint32_t peer) const {
    for (const auto &[id, r] : m_routes)
        if (r.child == child && r.peer == peer)
            return id;
    return 0;
}

const CompositeTransport::Route *CompositeTransport::FindRoute(uint32_t peer) const {
    for (const auto &[id, r] : m_routes)
        if (id == peer)
            return &r;
    return nullptr;
}

bool CompositeTransport::Host(uint16_t port, size_t maxPeers, const std::string &bindAddr) {
    Close();
    m_hostMode = true;
    m_failed = false;
    m_error.clear();
    std::string listening;
    for (size_t i = 0; i < m_children.size(); ++i) {
        Child &c = m_children[i];
        c.hosting = false;
        c.hostError.clear();
        if (i > 0 && !c.enabled) {
            c.hostError = "off for this host";
            continue;
        }
        if (c.t->Host(port, maxPeers, bindAddr)) {
            c.hosting = true;
            listening += (listening.empty() ? "" : " + ") + c.name;
        } else {
            c.hostError = c.t->GetLastError();
            if (m_error.empty())
                m_error = c.hostError;
            Logf("[net] host: %s does not listen (%s); the others do", c.name.c_str(), c.hostError.c_str());
        }
    }
    if (listening.empty()) {
        m_failed = true;
        Logf("[net] host failed: no transport could listen (%s)", m_error.c_str());
        return false;
    }
    m_error.clear();
    Logf("[net] hosting on: %s", listening.c_str());
    return true;
}

bool CompositeTransport::Connect(const std::string &addr, uint16_t port) {
    Close();
    m_hostMode = false;
    m_failed = false;
    m_error.clear();
    const bool steamAddr = steam::IsSteamAddress(addr);
    int pick = 0;
    if (steamAddr) {
        pick = -1;
        for (size_t i = 0; i < m_children.size(); ++i)
            if (m_children[i].steam)
                pick = static_cast<int>(i);
        if (pick < 0) {
            m_error = "no Steam transport in this build";
            m_failed = true;
            return false;
        }
    }
    m_active = pick;
    Child &c = m_children[static_cast<size_t>(pick)];
    if (!c.t->Connect(addr, port)) {
        m_error = c.t->GetLastError();
        m_failed = true;
        return false;
    }
    return true;
}

bool CompositeTransport::Send(uint32_t peer, uint8_t channel, bool reliable, std::vector<uint8_t> bytes) {
    if (peer == kAllPeers) {
        bool any = false;
        size_t connected = 0;
        for (const auto &c : m_children)
            if (c.t->GetState() == TransportState::Connected)
                ++connected;
        for (auto &c : m_children) {
            if (c.t->GetState() != TransportState::Connected)
                continue;
            // the last one takes the buffer, the others a copy
            if (--connected == 0)
                any = c.t->Send(kAllPeers, channel, reliable, std::move(bytes)) || any;
            else
                any = c.t->Send(kAllPeers, channel, reliable, bytes) || any;
        }
        return any;
    }
    const Route *r = FindRoute(peer);
    if (!r)
        return false;
    return m_children[r->child].t->Send(r->peer, channel, reliable, std::move(bytes));
}

size_t CompositeTransport::Poll(std::vector<NetEvent> &out) {
    size_t n = 0;
    std::vector<NetEvent> tmp;
    for (size_t i = 0; i < m_children.size(); ++i) {
        tmp.clear();
        m_children[i].t->Poll(tmp);
        for (auto &e : tmp) {
            uint32_t id = FindComposite(i, e.peer);
            if (e.type == NetEvent::Type::Connected) {
                if (!id) {
                    id = m_nextPeer++;
                    m_routes.push_back({id, Route{i, e.peer}});
                }
            } else if (!id) {
                continue; // a message / disconnect of a peer we never saw connect
            }
            if (e.type == NetEvent::Type::Disconnected) {
                for (auto it = m_routes.begin(); it != m_routes.end(); ++it)
                    if (it->first == id) {
                        m_routes.erase(it);
                        break;
                    }
            }
            e.peer = id;
            out.push_back(std::move(e));
            ++n;
        }
    }
    return n;
}

void CompositeTransport::Close() {
    for (auto &c : m_children) {
        c.t->Close();
        c.hosting = false;
    }
    m_routes.clear();
    m_active = -1;
}

bool CompositeTransport::DisconnectPeer(uint32_t peer) {
    const Route *r = FindRoute(peer);
    return r && m_children[r->child].t->DisconnectPeer(r->peer);
}

TransportState CompositeTransport::GetState() const {
    if (m_failed)
        return TransportState::Failed;
    if (!m_hostMode) {
        if (m_active < 0)
            return TransportState::Idle;
        return m_children[static_cast<size_t>(m_active)].t->GetState();
    }
    bool listening = false, any = false;
    for (const auto &c : m_children) {
        const auto s = c.t->GetState();
        if (s == TransportState::Connected)
            return TransportState::Connected;
        if (s == TransportState::Listening)
            listening = true;
        if (c.hosting)
            any = true;
    }
    if (listening)
        return TransportState::Listening;
    return any ? TransportState::Disconnected : TransportState::Idle;
}

std::string CompositeTransport::GetLastError() const {
    if (!m_error.empty())
        return m_error;
    if (!m_hostMode && m_active >= 0)
        return m_children[static_cast<size_t>(m_active)].t->GetLastError();
    for (const auto &c : m_children) {
        const auto s = c.t->GetState();
        if (c.hosting && s != TransportState::Listening && s != TransportState::Connected) {
            const std::string e = c.t->GetLastError();
            if (!e.empty())
                return c.name + ": " + e;
        }
    }
    return {};
}

uint64_t CompositeTransport::DroppedIncoming() const {
    uint64_t n = 0;
    for (const auto &c : m_children)
        n += c.t->DroppedIncoming();
    return n;
}

void CompositeTransport::SetChildEnabled(const std::string &name, bool on) {
    for (auto &c : m_children)
        if (c.name == name)
            c.enabled = on;
}

std::vector<CompositeChildInfo> CompositeTransport::ChildInfo() const {
    std::vector<CompositeChildInfo> out;
    for (size_t i = 0; i < m_children.size(); ++i) {
        const auto &c = m_children[i];
        CompositeChildInfo ci;
        ci.name = c.name;
        ci.state = c.t->GetState();
        ci.hosting = c.hosting && (ci.state == TransportState::Listening || ci.state == TransportState::Connected);
        ci.error = c.hostError.empty() ? c.t->GetLastError() : c.hostError;
        out.push_back(std::move(ci));
    }
    return out;
}

std::string CompositeTransport::PeerChild(uint32_t peer) const {
    const Route *r = FindRoute(peer);
    return r ? m_children[r->child].name : std::string();
}

std::unique_ptr<ITransport> CreateCompositeTransport(std::unique_ptr<ITransport> enet,
                                                     std::unique_ptr<ITransport> steam) {
    std::vector<CompositeChild> c;
    c.push_back({"enet", std::move(enet), false});
    c.push_back({"steam", std::move(steam), true});
    return std::make_unique<CompositeTransport>(std::move(c));
}

} // namespace ho::net
