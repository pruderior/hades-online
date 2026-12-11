// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "save/RunTransfer.h"

#include <windows.h>

#include <array>

#include "Log.h"
#include "lua/LuaApi.h"
#include "lua/LuaCodec.h"
#include "net/ITransport.h"
#include "net/Slots.h"

namespace ho::run {

namespace {

std::vector<uint8_t> gBytes;
CaptureInfo gInfo;
bool gHave = false;
uint32_t gNextId = 0;
std::array<save::Receiver, net::kSlotCount> gReceivers;

double NowMs() {
    LARGE_INTEGER f, c;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&c);
    return static_cast<double>(c.QuadPart) * 1000.0 / static_cast<double>(f.QuadPart);
}

uint32_t NextId() {
    if (gNextId == 0)
        gNextId = static_cast<uint32_t>((GetTickCount64() & 0xffff) << 8) + 0x40000001u;
    return gNextId++;
}

codec::Options RunOptions() {
    codec::Options o;
    o.maxDepth = 96;
    o.maxEncodedSize = save::kMaxSaveSize;
    o.skipUnsupported = true;
    o.skipTopKey = &IsExcludedRunKey;
    return o;
}

} // namespace

bool IsExcludedRunKey(const std::string &key) {
    if (key == "Hero" || key == "CoopWorkaroundMainHero")
        return true;
    if (key.size() == 5 && key.compare(0, 4, "Hero") == 0 && key[4] >= '2' && key[4] <= '4')
        return true;
    static const std::string kCoop = "CoopPlayer";
    if (key.size() > kCoop.size() + 1) {
        const size_t at = key.size() - kCoop.size() - 1;
        const char d = key.back();
        if (key.compare(at, kCoop.size(), kCoop) == 0 && d >= '1' && d <= '4')
            return true;
    }
    return false;
}

bool CaptureRun(lua_State *L, int idx, CaptureInfo &info, std::string &error) {
    if (lua_type(L, idx) != LUA_TTABLE) {
        error = "CurrentRun is not a table";
        return false;
    }
    std::vector<uint8_t> bytes;
    const double t0 = NowMs();
    size_t skipped = 0;
    if (!codec::EncodeWith(L, idx, bytes, error, RunOptions(), &skipped))
        return false;
    info.encodeMs = NowMs() - t0;
    info.id = NextId();
    info.size = bytes.size();
    info.skipped = skipped;
    info.sha256 = save::Sha256Hex(bytes.data(), bytes.size());
    gBytes = std::move(bytes);
    gInfo = info;
    gHave = true;
    return true;
}

bool HasCapture() { return gHave; }
CaptureInfo LastCapture() { return gInfo; }

bool SendCapturedRun(int slot, uint32_t peer, SendStats &stats, std::string &error) {
    if (!gHave) {
        error = "no CurrentRun captured yet";
        return false;
    }
    if (!net::ValidSlot(slot)) {
        error = "invalid transport slot";
        return false;
    }
    auto *t = net::FindSlotTransport(slot);
    if (!t || t->GetState() != net::TransportState::Connected) {
        error = "not connected";
        return false;
    }
    const double t0 = NowMs();
    const save::Offer offer = save::MakeOffer(gInfo.id, gBytes, "CurrentRun", save::Options{});
    const auto messages = save::EncodeTransfer(offer, gBytes, 1, "RunOffer", "RunChunk");
    for (const auto &m : messages) {
        if (!t->Send(peer, net::kChannelReliable, true, m)) {
            error = "transport refused the message (state " + std::string(net::ToString(t->GetState())) + ")";
            return false;
        }
    }
    stats.id = offer.id;
    stats.size = gBytes.size();
    stats.messages = messages.size();
    stats.sendMs = NowMs() - t0;
    return true;
}

save::Receiver &RunReceiver(int slot) { return gReceivers[net::ValidSlot(slot) ? slot - 1 : 0]; }

bool TakeRun(lua_State *L, int slot, double &decodeMs, std::string &error) {
    save::Receiver &r = RunReceiver(slot);
    if (r.GetState() != save::Receiver::State::Complete) {
        error = std::string("no complete run transfer (") + save::ToString(r.GetState()) + ")";
        return false;
    }
    const double t0 = NowMs();
    size_t pos = 0;
    const auto &bytes = r.Bytes();
    const bool ok = codec::DecodeWith(L, bytes.data(), bytes.size(), pos, error, RunOptions());
    decodeMs = NowMs() - t0;
    if (ok && pos != bytes.size()) {
        lua_pop(L, 1);
        error = "trailing bytes after the run table";
        r.Reset();
        return false;
    }
    r.Reset();
    return ok;
}

void ResetForTest() {
    gBytes.clear();
    gInfo = {};
    gHave = false;
    for (auto &r : gReceivers)
        r.Reset();
}

} // namespace ho::run
