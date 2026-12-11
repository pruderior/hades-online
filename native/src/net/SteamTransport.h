// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// ITransport over ISteamNetworkingSockets (DESIGN.md 6.1 decision 20):
// CreateListenSocketP2P(0) / ConnectP2P by SteamID, relayed by Steam (no IP, no
// port forwarding). Reliable messages are sent Reliable|NoNagle, unreliable ones
// Unreliable|NoNagle; the channel is restored from that (the protocol always
// sends reliable on channel 0 and unreliable on channel 1, net/ITransport.h), so
// the wire format is unchanged.
//
// Host: an incoming connection is accepted only if its SteamID is a current
// member of our lobby (GateProvider, net/SteamLogic.h GateAllows); a joiner
// whose lobby membership has not reached us yet is re-checked for up to 3 s,
// then closed. Anyone else who knows the host's SteamID is refused (otherwise
// they would receive the host's save).
//
// Threading: Host/Connect create the socket / connection on the calling (game)
// thread, then a network thread owns every Steam networking call: it runs
// ISteamNetworkingSockets::RunCallbacks itself (connection-status callbacks are
// function pointers set per socket/connection), so connecting, accepting and
// receiving go on while the game's main loop is stopped (pause menu, minimised
// window). Public methods only touch mutex-protected queues and never block.
#pragma once

#include <functional>
#include <memory>

#include "net/ITransport.h"
#include "net/SteamLogic.h"

namespace ho::net {

std::unique_ptr<ITransport> CreateSteamTransport(size_t incomingLimit = kDefaultIncomingLimit);

// Fills lobby, members and mode of the gate input (remote is set by the
// transport). Called on a transport's network thread. Without a provider every
// incoming Steam connection is refused.
using SteamGateProvider = std::function<void(steam::GateInput &)>;
void SetSteamGateProvider(SteamGateProvider provider);

struct SteamTransportStats {
    uint64_t accepted = 0;  // incoming connections that passed the gate
    uint64_t refused = 0;   // incoming connections closed by the gate
    uint64_t sendFailed = 0;
};
SteamTransportStats GetSteamTransportStats();

} // namespace ho::net
