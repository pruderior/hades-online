// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// The process-wide transport slots. Slot 1 is the real session; slots 2..6 are
// used by tests and the dev loopback (several transports in one process). They
// are native, so a connection survives the game recreating its Lua state
// (DESIGN.md 6.1, decision 6).
//
// Routing: every packet whose first byte is kRawInputTag is a native input-frame
// packet (input/VirtualPad.h) and goes to the registered raw sink; everything
// else (msgpack, first byte is a valid msgpack tag) is kept for OnlinePoll.
// 0xC1 is the one byte msgpack never uses, so the two cannot be confused.
//
// Star topology (DESIGN.md 6.1 decision 12): on a slot that hosts, Lua tells
// which transport peer is which network player (SetPeerPlayer, after the
// handshake). Every message of such a peer is checked: a raw input packet must
// carry the sender's own player id, a Lua message with a "p" field likewise;
// anything else is dropped and counted (a guest cannot speak for another
// player). With relaying on, raw input packets and hero messages (net/MsgPeek.h
// IsRelayedType) are forwarded unchanged - same bytes, same player id, same
// sequence numbers and timestamps - to every other identified peer, on the same
// channel, before they are delivered locally. Relaying happens whenever the
// slot is pumped (every engine frame from the input hook), not at the Lua tick.
// On a slot that joined a host, a message that claims to come from our own
// player id is dropped.
//
// Game-thread only (the transports themselves do their socket work on their own
// network threads).
#pragma once

#include <cstdint>
#include <functional>
#include <map>
#include <string>
#include <vector>

#include "net/ITransport.h"

namespace ho::net {

constexpr int kSlotCount = 6;
constexpr int kSessionSlot = 1;
constexpr uint8_t kRawInputTag = 0xC1;

// slot, transport peer, and the network player id the slot knows for that peer
// (0 = unknown: a guest slot, or a host's peer before its handshake).
using RawSink = std::function<void(int slot, uint32_t peer, const uint8_t *data, size_t size)>;

// Lazily creates the slot's transport (ENet by default).
ITransport &SlotTransport(int slot);
// Null if the slot was never used.
ITransport *FindSlotTransport(int slot);
bool ValidSlot(int slot);

// Polls the transport and routes packets: raw input packets to the sink,
// everything else into the slot's pending queue (relaying first, see above).
void PumpSlot(int slot);
// Pumps every slot that has a transport.
void PumpAllSlots();
// Pumps, then moves the pending (non-raw) events into `out`.
void TakeSlotEvents(int slot, std::vector<NetEvent> &out);

void SetRawSink(RawSink sink);

// ---- star topology (decision 12)
// Host side: peer -> network player id (0 removes). Removed automatically when
// the peer disconnects.
void SetPeerPlayer(int slot, uint32_t peer, int playerId);
int PeerPlayer(int slot, uint32_t peer);
std::map<uint32_t, int> PeerPlayers(int slot);
// Host side: forward raw input and hero messages between identified peers.
void SetHostRelay(int slot, bool on);
// Our own network player id on this slot (0 = unknown). Used to drop messages
// that claim to be ours, and for the Bye sent when the game exits.
void SetLocalPlayer(int slot, int playerId);
int LocalPlayer(int slot);

struct RelayStats {
    uint64_t relayedRaw = 0;     // raw input packets forwarded (counted once per destination)
    uint64_t relayedMsgs = 0;    // hero messages forwarded (counted once per destination)
    uint64_t spoofDropped = 0;   // a peer used another player's id (host)
    uint64_t ownIdDropped = 0;   // a message claimed our own id (guest)
    uint64_t unknownDropped = 0; // raw input from a host's peer before its handshake
};
RelayStats GetRelayStats(int slot);

// Sends a Bye (msgpack, reliable) with our player id on the slot, if it is
// connected and our id is known, then closes the slot gracefully. Used when the
// game process exits normally (app/ExitHook), so the others read "player left"
// instead of a lost connection. Returns true if a Bye was queued.
bool SayByeAndClose(int slot, const std::string &reason);

// Test hook: replace the factory used for new slot transports.
void SetTransportFactory(std::function<std::unique_ptr<ITransport>()> factory);

// Pending (non-raw) events per slot are limited like the transport queue:
// when full, only unreliable messages are dropped (ITransport.h). Test hook to
// shrink the limit (0 = default), and the number dropped so far.
void SetPendingLimitForTest(size_t limit);
uint64_t PendingDropped();

void CloseSlot(int slot);
void CloseAllSlots();

} // namespace ho::net
