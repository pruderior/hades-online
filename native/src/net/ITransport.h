// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Transport abstraction (DESIGN.md section 3). Implementations do their socket
// work on a background thread; every public method is safe to call from the
// game thread and never blocks on the network.
#pragma once

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace ho::net {

enum class TransportState : uint8_t {
    Idle,         // nothing open
    Listening,    // hosting, no peer connected yet
    Connecting,   // client, handshake in progress
    Connected,    // at least one peer connected
    Disconnected, // was connected / connecting, now closed by the remote side or a timeout
    Failed,       // could not open the socket / resolve the address
};

const char *ToString(TransportState state);

// Channel numbers used by the protocol (DESIGN.md section 4).
constexpr uint8_t kChannelReliable = 0;
constexpr uint8_t kChannelUnreliable = 1;
constexpr uint8_t kChannelCount = 2;

// Peer id 0 means "all connected peers" for Send().
constexpr uint32_t kAllPeers = 0;

struct NetEvent {
    enum class Type : uint8_t { Connected, Disconnected, Message };
    Type type = Type::Message;
    uint32_t peer = 0; // transport-local peer id, starts at 1
    uint8_t channel = 0;
    std::vector<uint8_t> data;
};

class ITransport {
  public:
    virtual ~ITransport() = default;

    // Start listening for up to maxPeers peers on the UDP port. bindAddr empty =
    // all interfaces; "127.0.0.1" = loopback only (no firewall prompt).
    virtual bool Host(uint16_t port, size_t maxPeers, const std::string &bindAddr = {}) = 0;
    // Start connecting to addr:port (hostname or dotted IPv4).
    virtual bool Connect(const std::string &addr, uint16_t port) = 0;
    // Queue bytes for sending. Reliable sends are ordered per channel.
    virtual bool Send(uint32_t peer, uint8_t channel, bool reliable, std::vector<uint8_t> bytes) = 0;
    // Move every event received since the last call into `out` (appends).
    virtual size_t Poll(std::vector<NetEvent> &out) = 0;
    // Disconnect everything and stop the network thread. Idempotent.
    virtual void Close() = 0;

    virtual TransportState GetState() const = 0;
    virtual std::string GetLastError() const = 0;
};

std::unique_ptr<ITransport> CreateEnetTransport();

} // namespace ho::net
