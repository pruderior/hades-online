// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// The process-wide transport slots. Slot 1 is the real session; slots 2..4 are
// used by tests (two transports in one process). They are native, so a
// connection survives the game recreating its Lua state (DESIGN.md 6.1,
// decision 6).
//
// Routing: every packet whose first byte is kRawInputTag is a native input-frame
// packet (input/VirtualPad.h) and goes to the registered raw sink; everything
// else (msgpack, first byte is a valid msgpack tag) is kept for OnlinePoll.
// 0xC1 is the one byte msgpack never uses, so the two cannot be confused.
//
// Game-thread only (the transports themselves do their socket work on their own
// network threads).
#pragma once

#include <cstdint>
#include <functional>
#include <vector>

#include "net/ITransport.h"

namespace ho::net {

constexpr int kSlotCount = 4;
constexpr int kSessionSlot = 1;
constexpr uint8_t kRawInputTag = 0xC1;

using RawSink = std::function<void(int slot, uint32_t peer, const uint8_t *data, size_t size)>;

// Lazily creates the slot's transport (ENet by default).
ITransport &SlotTransport(int slot);
// Null if the slot was never used.
ITransport *FindSlotTransport(int slot);
bool ValidSlot(int slot);

// Polls the transport and routes packets: raw input packets to the sink,
// everything else into the slot's pending queue.
void PumpSlot(int slot);
// Pumps, then moves the pending (non-raw) events into `out`.
void TakeSlotEvents(int slot, std::vector<NetEvent> &out);

void SetRawSink(RawSink sink);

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
