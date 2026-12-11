// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Two transports behind one ITransport (DESIGN.md 6.1 decision 20): an ENet
// child (IP join, LAN, 0.4.1 compatibility) and a Steam child (Steam lobby
// join). The session layer, the relay and the protocol see one set of peer ids.
//   * Host: every child listens. The first child (ENet) is required; a later
//     child that cannot listen (Steam not available: no Steam, offline, missing
//     symbols) is reported (ChildInfo) but is not a failure.
//   * Connect: "steam:<SteamID64>" goes to the child that takes Steam addresses,
//     anything else to the first child.
//   * Peer ids are the composite's own (1, 2, ...), mapped to (child, child peer);
//     Send(kAllPeers) goes to every connected child.
// Game-thread only, like the slots (the children do their own threading).
#pragma once

#include <memory>
#include <string>
#include <vector>

#include "net/ITransport.h"

namespace ho::net {

struct CompositeChild {
    std::string name;                     // "enet", "steam" (logs, Lua)
    std::unique_ptr<ITransport> transport;
    bool steamAddresses = false;          // takes "steam:..." addresses
};

struct CompositeChildInfo {
    std::string name;
    TransportState state = TransportState::Idle;
    std::string error;
    bool hosting = false; // listening (or connected) as a host
};

class CompositeTransport final : public ITransport {
  public:
    explicit CompositeTransport(std::vector<CompositeChild> children);
    ~CompositeTransport() override;

    bool Host(uint16_t port, size_t maxPeers, const std::string &bindAddr = {}) override;
    bool Connect(const std::string &addr, uint16_t port) override;
    bool Send(uint32_t peer, uint8_t channel, bool reliable, std::vector<uint8_t> bytes) override;
    size_t Poll(std::vector<NetEvent> &out) override;
    void Close() override;
    bool DisconnectPeer(uint32_t peer) override;
    TransportState GetState() const override;
    std::string GetLastError() const override;
    uint64_t DroppedIncoming() const override;

    // Optional children (index >= 1) host only when enabled (default on).
    // Disabled e.g. for a dev loopback host bound to 127.0.0.1.
    void SetChildEnabled(const std::string &name, bool on);
    std::vector<CompositeChildInfo> ChildInfo() const;
    // The child a composite peer lives on ("" if unknown).
    std::string PeerChild(uint32_t peer) const;

  private:
    struct Child {
        std::string name;
        std::unique_ptr<ITransport> t;
        bool steam = false;
        bool enabled = true;
        bool hosting = false;
        std::string hostError;
    };
    struct Route {
        size_t child;
        uint32_t peer;
    };
    std::vector<Child> m_children;
    std::vector<std::pair<uint32_t, Route>> m_routes; // composite peer -> (child, child peer)
    uint32_t m_nextPeer = 1;
    bool m_hostMode = false;
    int m_active = -1; // client: the child that connects
    std::string m_error;
    bool m_failed = false;

    uint32_t FindComposite(size_t child, uint32_t peer) const;
    const Route *FindRoute(uint32_t peer) const;
};

// The game's session transport: ENet + Steam.
std::unique_ptr<ITransport> CreateCompositeTransport(std::unique_ptr<ITransport> enet,
                                                     std::unique_ptr<ITransport> steam);

} // namespace ho::net
