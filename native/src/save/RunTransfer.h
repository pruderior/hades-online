// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// M2 stage 1 (DESIGN.md 6.1 decision 21, "follow the host's map"): the host's
// CurrentRun (without its hero) travels to the guests on the save-transfer wire
// (save/SaveTransfer.h) as "RunOffer" + "RunChunk" messages, reliable and
// chunked, encoded natively with the lenient codec (lua/LuaCodec.h Options:
// functions and other unencodable values are left out, the heroes are dropped at
// the top level). Shared with net_selftest.
//
// Host: CaptureRun at the moment the game calls LoadMap (the state the map is
// loaded with), SendCapturedRun after its own load completed (to every guest),
// and again to a single guest that asks (RoomRequest).
// Guest: RunReceiver(slot) assembles and checks the transfer (length, SHA-256);
// TakeRun decodes it into a Lua table.
#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "save/SaveTransfer.h"

struct lua_State;

namespace ho::run {

// Top-level keys of CurrentRun that are never sent: this PC's hero and the
// puppets (Hero, Hero2..Hero4, CoopWorkaroundMainHero, <name>CoopPlayer2..4).
bool IsExcludedRunKey(const std::string &key);

struct CaptureInfo {
    uint32_t id = 0;
    size_t size = 0;
    size_t skipped = 0;     // pairs left out (functions, userdata, ...)
    double encodeMs = 0;
    std::string sha256;
};
// Encodes the table at idx as the current snapshot (replaces the previous one).
bool CaptureRun(lua_State *L, int idx, CaptureInfo &info, std::string &error);
bool HasCapture();
CaptureInfo LastCapture();

struct SendStats {
    uint32_t id = 0;
    size_t size = 0;
    size_t messages = 0;
    double sendMs = 0;
};
// Sends the current snapshot on transport `slot` to `peer` (net::kAllPeers = every guest).
bool SendCapturedRun(int slot, uint32_t peer, SendStats &stats, std::string &error);

// Guest side.
save::Receiver &RunReceiver(int slot);
// Decodes the completed transfer of `slot` and pushes the table; resets the receiver.
bool TakeRun(lua_State *L, int slot, double &decodeMs, std::string &error);

void ResetForTest();

} // namespace ho::run
