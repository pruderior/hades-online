// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "net/Slots.h"

#include <array>
#include <memory>

namespace ho::net {

namespace {

struct Slot {
    std::unique_ptr<ITransport> transport;
    std::vector<NetEvent> pending;
};

std::array<Slot, kSlotCount> gSlots;
RawSink gRawSink;
std::function<std::unique_ptr<ITransport>()> gFactory;

constexpr size_t kMaxPending = 65536;

} // namespace

bool ValidSlot(int slot) { return slot >= 1 && slot <= kSlotCount; }

ITransport &SlotTransport(int slot) {
    auto &s = gSlots[slot - 1];
    if (!s.transport)
        s.transport = gFactory ? gFactory() : CreateEnetTransport();
    return *s.transport;
}

ITransport *FindSlotTransport(int slot) { return ValidSlot(slot) ? gSlots[slot - 1].transport.get() : nullptr; }

void PumpSlot(int slot) {
    if (!ValidSlot(slot))
        return;
    auto &s = gSlots[slot - 1];
    if (!s.transport)
        return;
    std::vector<NetEvent> events;
    s.transport->Poll(events);
    for (auto &e : events) {
        if (e.type == NetEvent::Type::Message && !e.data.empty() && e.data[0] == kRawInputTag) {
            if (gRawSink)
                gRawSink(slot, e.peer, e.data.data(), e.data.size());
            continue;
        }
        if (s.pending.size() < kMaxPending)
            s.pending.push_back(std::move(e));
    }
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

void SetTransportFactory(std::function<std::unique_ptr<ITransport>()> factory) { gFactory = std::move(factory); }

void CloseSlot(int slot) {
    if (!ValidSlot(slot))
        return;
    auto &s = gSlots[slot - 1];
    if (s.transport)
        s.transport->Close();
    s.pending.clear();
}

void CloseAllSlots() {
    for (auto &s : gSlots) {
        if (s.transport)
            s.transport->Close();
        s.transport.reset();
        s.pending.clear();
    }
}

} // namespace ho::net
