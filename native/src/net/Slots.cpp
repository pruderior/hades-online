// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "net/Slots.h"

#include <windows.h>

#include <array>
#include <memory>

#include "Log.h"
#include "net/MsgPeek.h"

namespace ho::net {

namespace {

struct Slot {
    std::unique_ptr<ITransport> transport;
    std::vector<NetEvent> pending;
    // star topology (decision 12)
    std::map<uint32_t, int> peerPlayers;
    bool hostRelay = false;
    int localPlayer = 0;
    RelayStats stats;
    uint64_t spoofLogged = 0;
};

std::array<Slot, kSlotCount> gSlots;
RawSink gRawSink;
std::function<std::unique_ptr<ITransport>()> gFactory;

size_t gPendingLimit = kDefaultIncomingLimit;
uint64_t gPendingDropped = 0;

Slot *Get(int slot) { return ValidSlot(slot) ? &gSlots[slot - 1] : nullptr; }

void LogSpoof(int slotNo, Slot &s, uint32_t peer, const char *what, int64_t claimed, int real) {
    ++s.stats.spoofDropped;
    if (++s.spoofLogged <= 10 || s.spoofLogged % 1000 == 0)
        Logf("[relay] slot %d: dropped %s from peer %u (player %d) claiming player %lld (%llu dropped so far)", slotNo,
             what, peer, real, static_cast<long long>(claimed), static_cast<unsigned long long>(s.stats.spoofDropped));
}

// Forward bytes to every identified peer except `from`.
void Forward(Slot &s, uint32_t from, uint8_t channel, const std::vector<uint8_t> &bytes, uint64_t &counter) {
    if (!s.transport)
        return;
    for (const auto &[peer, player] : s.peerPlayers) {
        if (peer == from || player <= 0)
            continue;
        if (s.transport->Send(peer, channel, channel == kChannelReliable, bytes))
            ++counter;
    }
}

} // namespace

void SetPendingLimitForTest(size_t limit) { gPendingLimit = limit ? limit : kDefaultIncomingLimit; }
uint64_t PendingDropped() { return gPendingDropped; }

bool ValidSlot(int slot) { return slot >= 1 && slot <= kSlotCount; }

ITransport &SlotTransport(int slot) {
    auto &s = gSlots[slot - 1];
    if (!s.transport)
        s.transport = gFactory ? gFactory() : CreateEnetTransport();
    return *s.transport;
}

ITransport *FindSlotTransport(int slot) { return ValidSlot(slot) ? gSlots[slot - 1].transport.get() : nullptr; }

void PumpSlot(int slot) {
    Slot *sp = Get(slot);
    if (!sp || !sp->transport)
        return;
    Slot &s = *sp;
    std::vector<NetEvent> events;
    s.transport->Poll(events);
    for (auto &e : events) {
        if (e.type == NetEvent::Type::Disconnected) {
            s.peerPlayers.erase(e.peer);
        } else if (e.type == NetEvent::Type::Message && !e.data.empty()) {
            const auto known = s.peerPlayers.find(e.peer);
            const int sender = known != s.peerPlayers.end() ? known->second : 0;
            if (e.data[0] == kRawInputTag) {
                // byte 2 of an input packet is the sender's player id (input/VirtualPad.h)
                const int claimed = e.data.size() > 2 ? e.data[2] : -1;
                if (s.hostRelay) {
                    if (sender <= 0) {
                        ++s.stats.unknownDropped; // before its handshake nobody plays its frames
                        continue;
                    }
                    if (claimed != sender) {
                        LogSpoof(slot, s, e.peer, "an input packet", claimed, sender);
                        continue;
                    }
                    Forward(s, e.peer, e.channel, e.data, s.stats.relayedRaw);
                } else if (s.localPlayer > 0 && claimed == s.localPlayer) {
                    ++s.stats.ownIdDropped;
                    continue;
                }
                if (gRawSink)
                    gRawSink(slot, e.peer, e.data.data(), e.data.size());
                continue;
            }
            MsgInfo info;
            if (PeekNetMessage(e.data.data(), e.data.size(), info)) {
                if (sender > 0 && info.hasP && info.p != sender) {
                    LogSpoof(slot, s, e.peer, ("a " + info.type + " message").c_str(), info.p, sender);
                    continue;
                }
                if (s.hostRelay && sender <= 0 && info.hasP && info.p != 0 && IsRelayedType(info.type)) {
                    ++s.stats.unknownDropped; // hero messages before the handshake
                    continue;
                }
                if (!s.hostRelay && s.localPlayer > 0 && info.hasP && info.p == s.localPlayer) {
                    ++s.stats.ownIdDropped;
                    continue;
                }
                if (s.hostRelay && sender > 0 && info.hasP && IsRelayedType(info.type))
                    Forward(s, e.peer, e.channel, e.data, s.stats.relayedMsgs);
            }
        }
        // Same policy as the transport queue (net/ITransport.h DroppableWhenFull):
        // the input hook pumps every frame, but Lua may not poll (main menu
        // without native tick, loading), so only unreliable messages are dropped.
        if (s.pending.size() >= gPendingLimit && DroppableWhenFull(e)) {
            ++gPendingDropped;
            continue;
        }
        s.pending.push_back(std::move(e));
    }
}

void PumpAllSlots() {
    for (int i = 1; i <= kSlotCount; ++i)
        PumpSlot(i);
}

void TakeSlotEvents(int slot, std::vector<NetEvent> &out) {
    if (!ValidSlot(slot))
        return;
    PumpSlot(slot);
    auto &s = gSlots[slot - 1];
    for (auto &e : s.pending)
        out.push_back(std::move(e));
    s.pending.clear();
}

void SetRawSink(RawSink sink) { gRawSink = std::move(sink); }

void SetPeerPlayer(int slot, uint32_t peer, int playerId) {
    Slot *s = Get(slot);
    if (!s)
        return;
    if (playerId > 0)
        s->peerPlayers[peer] = playerId;
    else
        s->peerPlayers.erase(peer);
}

int PeerPlayer(int slot, uint32_t peer) {
    Slot *s = Get(slot);
    if (!s)
        return 0;
    const auto it = s->peerPlayers.find(peer);
    return it == s->peerPlayers.end() ? 0 : it->second;
}

std::map<uint32_t, int> PeerPlayers(int slot) {
    Slot *s = Get(slot);
    return s ? s->peerPlayers : std::map<uint32_t, int>{};
}

void SetHostRelay(int slot, bool on) {
    if (Slot *s = Get(slot))
        s->hostRelay = on;
}

void SetLocalPlayer(int slot, int playerId) {
    if (Slot *s = Get(slot))
        s->localPlayer = playerId;
}

int LocalPlayer(int slot) {
    Slot *s = Get(slot);
    return s ? s->localPlayer : 0;
}

RelayStats GetRelayStats(int slot) {
    Slot *s = Get(slot);
    return s ? s->stats : RelayStats{};
}

bool SayByeAndClose(int slot, const std::string &reason) {
    Slot *s = Get(slot);
    if (!s || !s->transport)
        return false;
    bool sent = false;
    if (s->transport->GetState() == TransportState::Connected && s->localPlayer > 0) {
        sent = s->transport->Send(kAllPeers, kChannelReliable, true, EncodeBye(s->localPlayer, reason));
        if (sent)
            Sleep(30); // the network thread sends it before the graceful disconnect of Close()
    }
    CloseSlot(slot);
    return sent;
}

void SetTransportFactory(std::function<std::unique_ptr<ITransport>()> factory) { gFactory = std::move(factory); }

void CloseSlot(int slot) {
    Slot *s = Get(slot);
    if (!s)
        return;
    if (s->transport)
        s->transport->Close();
    s->pending.clear();
    s->peerPlayers.clear();
    s->hostRelay = false;
    s->localPlayer = 0;
}

void CloseAllSlots() {
    for (auto &s : gSlots) {
        if (s.transport)
            s.transport->Close();
        s.transport.reset();
        s.pending.clear();
        s.peerPlayers.clear();
        s.hostRelay = false;
        s.localPlayer = 0;
        s.stats = {};
        s.spoofLogged = 0;
    }
}

} // namespace ho::net
