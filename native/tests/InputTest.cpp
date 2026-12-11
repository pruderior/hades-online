// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Input-path tests that run without the game: wire format, redundancy under
// loss, jitter buffer (reorder, delay, rate mismatch), injection into a fake
// sgg::GamePadState, the demo driver, the echo loop, and routing of raw input
// packets over the session slot.
#include <windows.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <deque>
#include <memory>
#include <random>
#include <set>
#include <vector>

#include "Log.h"
#include "TestUtil.h"
#include "app/Focus.h"
#include "input/Clock.h"
#include "input/DemoDriver.h"
#include "input/InputModule.h"
#include "input/JitterBuffer.h"
#include "input/VirtualPad.h"
#include "net/Slots.h"

using namespace ho::input;
using ho::test::Check;

namespace {

Frame MakeFrame(uint32_t seq) {
    Frame f;
    f.seq = seq;
    f.moveX = std::sin(seq * 0.1f);
    f.moveY = std::cos(seq * 0.1f);
    f.facing = WrapAngle(seq * 0.37f); // covers the whole circle, wraps often
    f.trigL = (seq % 3) / 2.0f;
    f.trigR = 1.0f;
    f.buttons = (seq * 2654435761u) & 0x1FFFFu; // ids 44..60
    f.flags = static_cast<uint8_t>(seq & 3);
    return f;
}

bool Near(float a, float b, float eps) { return std::fabs(a - b) <= eps; }

// Smallest difference of two angles in radians (handles the wrap at 0 / 2pi).
float AngleDiff(float a, float b) {
    float d = std::fabs(WrapAngle(a) - WrapAngle(b));
    return d > 3.14159265f ? 6.28318531f - d : d;
}

constexpr float kAngleQ = 6.28318531f / 65536.0f; // one wire unit = 0.0055 deg

bool SameFrame(const Frame &a, const Frame &b) {
    const float q = 1.5f / 32767.0f;
    return a.seq == b.seq && Near(a.moveX, b.moveX, q) && Near(a.moveY, b.moveY, q) &&
           AngleDiff(a.facing, b.facing) <= kAngleQ && Near(a.trigL, b.trigL, 1.0f / 255) &&
           Near(a.trigR, b.trigR, 1.0f / 255) && a.buttons == b.buttons && a.flags == b.flags;
}

// A sender at `hz`: frame k is captured at startMs + k * 1000 / hz; every packet
// carries the newest 3 frames (as InputModule::Capture).
struct Sender {
    double hz = 60, startMs = 1000;
    uint8_t playerId = 2;
    uint32_t seq = 0;
    Frame hist[3]{};
    int hc = 0;
    double TimeOf(uint32_t k) const { return startMs + (k - 1) * 1000.0 / hz; }
    // Produces frame seq+1 (buttons/move from the caller) and returns its packet.
    std::vector<uint8_t> Next(Frame f) {
        f.seq = ++seq;
        f.timeMs = static_cast<uint32_t>(static_cast<int64_t>(TimeOf(f.seq)));
        for (int i = 2; i > 0; --i)
            hist[i] = hist[i - 1];
        hist[0] = f;
        hc = std::min(hc + 1, 3);
        return EncodePacket(playerId, hist, hc);
    }
};

void PushPacket(JitterBuffer &jb, const std::vector<uint8_t> &bytes, double arrival) {
    Packet p;
    if (!DecodePacket(bytes.data(), bytes.size(), p))
        return;
    for (int k = p.count - 1; k >= 0; --k)
        jb.Push(p.frames[k], arrival);
}

void TestFacingWire() {
    ho::Log::Write("  [4j] facing on the wire (decision 7): quantization, wrap-around at 0/360, version");
    const double deg[] = {0.0, 0.004, 0.01, 45.0, 90.0, 179.99, 180.0, 270.0, 359.99, 359.997, 360.0, 360.004,
                          -0.003, -0.01, -90.0, 720.5, -725.25};
    double maxErr = 0;
    bool inRange = true, ok = true;
    for (double d : deg) {
        Frame f;
        f.seq = 1;
        f.facing = static_cast<float>(d / 57.29577951308232);
        f.flags = kFlagFacing;
        auto b = EncodePacket(1, &f, 1);
        Packet p;
        if (!DecodePacket(b.data(), b.size(), p)) {
            ok = false;
            continue;
        }
        const float got = p.frames[0].facing;
        inRange = inRange && got >= 0.0f && got < 6.2831853f;
        double want = std::fmod(d, 360.0);
        if (want < 0)
            want += 360.0;
        double err = std::fabs(got * 57.29577951308232 - want);
        if (err > 180.0)
            err = 360.0 - err;
        maxErr = std::max(maxErr, err);
        ok = ok && (p.frames[0].flags & kFlagFacing);
    }
    Check(ok && inRange, "facing decodes into [0, 2pi) with its flag");
    Check(maxErr <= 0.0056, "facing error <= 1 wire unit (0.0055 deg) incl. wrap-around at 0/360 and negatives");
    Check(QuantizeAngle(0.0f) == 0 && QuantizeAngle(6.2831853f) == 0 && QuantizeAngle(-1e-6f) == 0 &&
              QuantizeAngle(3.14159265f) == 32768 && QuantizeAngle(NAN) == 0,
          "QuantizeAngle: 0 and 2pi -> 0, pi -> 32768, tiny negative wraps to 0 (rounding), NaN -> 0");
    Check(WrapAngle(-0.5f) > 5.78f && WrapAngle(-0.5f) < 5.79f && WrapAngle(7.0f) > 0.716f && WrapAngle(7.0f) < 0.717f,
          "WrapAngle(-0.5) = 2pi-0.5, WrapAngle(7) = 7-2pi");

    // version 2 (0.3.x: no time stamps) and 1 packets are rejected
    Frame f = MakeFrame(10);
    auto b = EncodePacket(1, &f, 1);
    Check(b[1] == 3 && kWireVersion == 3, "wire version is 3 (decision 16: frames carry the sender's time)");
    std::string err;
    for (uint8_t old : {uint8_t{1}, uint8_t{2}}) {
        b[1] = old;
        Packet p;
        Check(!DecodePacket(b.data(), b.size(), p, &err) && err.find("version") != std::string::npos,
              "a version-" + std::to_string(old) + " packet is rejected with a version error");
    }
    // the input module counts and logs it instead of injecting it
    auto &m = InputModule::Instance();
    m.ResetForTest();
    m.SetSource(Source::Network);
    m.SetRemote(1, 3);
    m.Enable(false, true);
    m.SetRemoteInject(1, true);
    const uint64_t badBefore = m.GetStats().badPackets;
    m.OnRawPacket(1, 0, b.data(), b.size());
    Check(m.GetStats().badPackets == badBefore + 1 && m.GetStats().packetsReceived == 0,
          "input module rejects a version-2 packet (counted as bad, nothing buffered)");
    m.ResetForTest();
    ho::Logf("  ok: %zu angles round-trip within %.4f deg (limit 0.0055), wrap at 0/360 and negatives; versions 1 and 2 "
             "rejected (\"%s\")",
             sizeof(deg) / sizeof(deg[0]), maxErr, err.c_str());

    // redundancy: the facing of every frame survives 2 lost packets in a row
    {
        JitterBuffer jb(34);
        Sender s;
        bool facingOk = true;
        int checked = 0;
        uint32_t lastSeq = 0;
        for (uint32_t k = 1; k <= 600; ++k) {
            Frame fr = MakeFrame(k);
            fr.flags |= kFlagFacing;
            const auto pk = s.Next(fr);
            const double t = s.TimeOf(k);
            const bool drop = (k % 10) == 3 || (k % 10) == 4; // 2 consecutive packets lost every 10
            if (!drop)
                PushPacket(jb, pk, t + 6);
            Frame out;
            if (jb.Pop(t + 6.5, out) && out.seq != lastSeq) {
                facingOk = facingOk && AngleDiff(out.facing, MakeFrame(out.seq).facing) <= kAngleQ;
                lastSeq = out.seq;
                ++checked;
            }
        }
        Check(facingOk && jb.Stats().lost == 0 && checked > 350,
              "redundancy: every played frame has its own facing; 2 lost packets in a row lose nothing");
        ho::Logf("  ok: redundancy with 2 of every 10 packets lost: %d frames played, facing exact, lost %llu, merged %llu",
                 checked, static_cast<unsigned long long>(jb.Stats().lost),
                 static_cast<unsigned long long>(jb.Stats().merged));
    }
    // nothing due: the newest state (and its facing) repeats; merged frames play the newest facing
    {
        JitterBuffer jb(20);
        Frame a;
        a.seq = 1;
        a.timeMs = 1000;
        a.facing = 1.0f;
        a.flags = kFlagFacing;
        a.buttons = ButtonBit(PadA);
        jb.Push(a, 1005);
        Frame out;
        const bool early = jb.Pop(1010, out); // due at 1000 + 5 + 20
        jb.Pop(1026, out);
        const bool first = out.seq == 1 && out.buttons == ButtonBit(PadA);
        jb.Pop(1040, out); // nothing due: hold
        const bool holdOk = out.seq == 1 && out.buttons == ButtonBit(PadA) && AngleDiff(out.facing, 1.0f) < 1e-6f &&
                            jb.Stats().held == 1;
        for (uint32_t s = 2; s <= 4; ++s) {
            Frame f2;
            f2.seq = s;
            f2.timeMs = 1000 + (s - 1) * 7;
            f2.facing = s * 0.5f;
            f2.flags = kFlagFacing;
            jb.Push(f2, 1060);
        }
        jb.Pop(1100, out); // 3 due at once: merged, newest facing
        const bool mergedOk = out.seq == 4 && AngleDiff(out.facing, 2.0f) < 1e-6f && jb.Stats().merged == 2;
        Check(!early && first, "a frame plays only once it is due (sender time + offset + delay)");
        Check(holdOk, "no frame due: the newest state repeats (held buttons stay held, facing kept)");
        Check(mergedOk, "three due frames merge into one with the newest facing (merged 2, not lost)");
        ho::Logf("  ok: due-time playout, hold repeats the newest state, merge keeps the newest facing (merged %llu)",
                 static_cast<unsigned long long>(jb.Stats().merged));
    }
}

void TestWire() {
    ho::Log::Write("  [4a] wire format");
    Frame fr[3] = {MakeFrame(102), MakeFrame(101), MakeFrame(100)};
    fr[0].timeMs = 4000000123u;
    fr[1].timeMs = 4000000116u;
    fr[2].timeMs = 7u;
    auto bytes = EncodePacket(2, fr, 3);
    Check(bytes.size() == kWirePacketSize && bytes.size() == 76, "input packet is 76 bytes");
    Check(bytes[0] == 0xC1 && bytes[0] == ho::net::kRawInputTag, "input packet starts with the raw tag 0xC1");
    Packet p;
    std::string err;
    Check(DecodePacket(bytes.data(), bytes.size(), p, &err), "decode valid packet: " + err);
    Check(p.playerId == 2 && p.count == 3, "decode playerId/count");
    bool same = true;
    for (int i = 0; i < 3; ++i)
        same = same && SameFrame(p.frames[i], fr[i]) && p.frames[i].timeMs == fr[i].timeMs;
    Check(same, "3 frames round-trip within quantization, sender times exact");

    // extremes are clamped, NaN becomes 0
    Frame ext;
    ext.seq = 7;
    ext.moveX = 5.0f;
    ext.moveY = -5.0f;
    ext.facing = NAN;
    ext.trigL = NAN;
    ext.buttons = 0xFFFFFFFFu;
    auto eb = EncodePacket(1, &ext, 1);
    Check(DecodePacket(eb.data(), eb.size(), p) && p.frames[0].moveX == 1.0f && p.frames[0].moveY == -1.0f &&
              p.frames[0].facing == 0.0f && p.frames[0].trigL == 0.0f && p.frames[0].buttons == 0xFFFFFFFFu,
          "clamping of out-of-range axes and NaN");

    int rejected = 0;
    auto reject = [&](std::vector<uint8_t> b, const char *what) {
        Packet q;
        const bool ok = DecodePacket(b.data(), b.size(), q);
        Check(!ok, std::string("decode must reject: ") + what);
        rejected += ok ? 0 : 1;
    };
    reject({}, "empty");
    reject(std::vector<uint8_t>(bytes.begin(), bytes.end() - 1), "75 bytes");
    reject(std::vector<uint8_t>(64, 0xC1), "a 64-byte (version 2 sized) packet");
    {
        auto b = bytes;
        b[0] = 0x92;
        reject(b, "msgpack first byte");
    }
    {
        auto b = bytes;
        b[1] = 99;
        reject(b, "unknown version");
    }
    {
        auto b = bytes;
        b[3] = 0;
        reject(b, "count 0");
    }
    {
        auto b = bytes;
        b[3] = 4;
        reject(b, "count 4");
    }
    {
        Frame bad[2] = {MakeFrame(5), MakeFrame(5)};
        reject(EncodePacket(1, bad, 2), "non-decreasing seqs");
    }
    std::mt19937 rng(99);
    int fuzzAccepted = 0;
    for (int i = 0; i < 20000; ++i) {
        std::vector<uint8_t> b(kWirePacketSize);
        for (auto &x : b)
            x = static_cast<uint8_t>(rng());
        b[0] = 0xC1;
        b[1] = kWireVersion;
        Packet q;
        fuzzAccepted += DecodePacket(b.data(), b.size(), q) ? 1 : 0;
    }
    ho::Logf("  ok: encode/decode, clamping; %d malformed packets rejected; 20000 fuzzed packets decoded without "
             "crash (%d structurally valid)",
             rejected, fuzzAccepted);
}

// Sender and receiver at 60 Hz; packets carry the last 3 frames.
struct LossResult {
    uint64_t played = 0, lost = 0, expectedLost = 0;
    bool ordered = true;
};

LossResult RunLoss(const std::vector<bool> &dropPacket, int frames) {
    JitterBuffer jb(34);
    Sender s;
    LossResult r;
    uint32_t lastPlayed = 0;
    for (int k = 1; k <= frames; ++k) {
        const auto pk = s.Next(MakeFrame(static_cast<uint32_t>(k)));
        const double t = s.TimeOf(static_cast<uint32_t>(k));
        if (!dropPacket[k - 1])
            PushPacket(jb, pk, t + 9);
        Frame out;
        if (jb.Pop(t + 9.5, out) && out.seq != lastPlayed) {
            if (out.seq < lastPlayed)
                r.ordered = false;
            lastPlayed = out.seq;
        }
    }
    for (int k = 1; k <= frames - 2; ++k) // a frame is lost if packets k, k+1, k+2 are all lost
        if (dropPacket[k - 1] && dropPacket[k] && dropPacket[k + 1])
            ++r.expectedLost;
    r.played = jb.Stats().played;
    r.lost = jb.Stats().lost;
    return r;
}

void TestRedundancy() {
    ho::Log::Write("  [4b] 3x redundancy under packet loss");
    const int n = 3000;
    {
        std::vector<bool> drop(n, false);
        for (int s = 100; s < n; s += 50) { // bursts of 2 lost packets: no frame may be lost
            drop[s] = true;
            drop[s + 1] = true;
        }
        auto r = RunLoss(drop, n);
        Check(r.lost == 0 && r.ordered, "bursts of 2 lost packets lose no frame");
        ho::Logf("  ok: %d frames, bursts of 2 lost packets every 50: played %llu, lost %llu (expected 0), in order",
                 n, static_cast<unsigned long long>(r.played), static_cast<unsigned long long>(r.lost));
    }
    {
        std::vector<bool> drop(n, false);
        int bursts = 0;
        for (int s = 100; s < n - 3; s += 60, ++bursts) { // bursts of 3: exactly one frame lost each
            drop[s] = drop[s + 1] = drop[s + 2] = true;
        }
        auto r = RunLoss(drop, n);
        Check(r.lost == r.expectedLost && r.lost == static_cast<uint64_t>(bursts) && r.ordered,
              "bursts of 3 lost packets lose exactly one frame each");
        ho::Logf("  ok: bursts of 3 lost packets (%d bursts): lost %llu frames (expected %llu)", bursts,
                 static_cast<unsigned long long>(r.lost), static_cast<unsigned long long>(r.expectedLost));
    }
    {
        std::vector<bool> drop(n, false);
        std::mt19937 rng(7);
        for (auto &&d : drop)
            d = (rng() % 100) < 20;
        auto r = RunLoss(drop, n);
        Check(r.lost == r.expectedLost && r.ordered, "20% random loss: only unrecoverable frames lost");
        ho::Logf("  ok: 20%% random packet loss: lost %llu frames == unrecoverable %llu, played %llu, in order",
                 static_cast<unsigned long long>(r.lost), static_cast<unsigned long long>(r.expectedLost),
                 static_cast<unsigned long long>(r.played));
    }
}

// Decision 16: a sender at sHz, a receiver at rHz (both 60 / 90 / 144), random
// network delay 3..20 ms, 3x redundancy. The sender makes one-frame taps of X
// every ~137 ms, double taps of B (two one-frame taps 60 ms apart) every 1.1 s
// and holds A for 200 ms every 700 ms. The injected stream must show exactly
// as many press edges as the sender made, per button: no tap lost, no phantom
// press.
struct MatrixResult {
    int sentX = 0, sentA = 0, sentB = 0, gotX = 0, gotA = 0, gotB = 0;
    uint64_t merged = 0, held = 0, lost = 0, deferred = 0, played = 0;
    bool ordered = true;
};

MatrixResult RunRates(double sHz, double rHz, double seconds, unsigned seed) {
    std::mt19937 rng(seed);
    JitterBuffer jb(34);
    Sender s;
    s.hz = sHz;
    struct InFlight {
        double arrive;
        std::vector<uint8_t> bytes;
    };
    std::vector<InFlight> net;
    MatrixResult r;
    uint32_t prevSent = 0, prevOut = 0, lastSeq = 0;
    double nextRx = s.startMs + 0.37;
    const double end = s.startMs + seconds * 1000;
    double lastTapX = -1e9, lastB = -1e9;
    int bPhase = 0;
    for (uint32_t k = 1;; ++k) {
        // after the last frame the receiver keeps ticking 300 ms (everything in flight is played)
        const double t = s.TimeOf(k) <= end ? s.TimeOf(k) : end + 300;
        // receiver ticks that happen before this frame is captured
        while (nextRx < t) {
            for (auto it = net.begin(); it != net.end();) {
                if (it->arrive <= nextRx) {
                    PushPacket(jb, it->bytes, nextRx);
                    it = net.erase(it);
                } else {
                    ++it;
                }
            }
            Frame out;
            if (jb.Pop(nextRx, out)) {
                const uint32_t rise = out.buttons & ~prevOut;
                r.gotX += (rise & ButtonBit(PadX)) ? 1 : 0;
                r.gotA += (rise & ButtonBit(PadA)) ? 1 : 0;
                r.gotB += (rise & ButtonBit(PadB)) ? 1 : 0;
                prevOut = out.buttons;
                r.ordered = r.ordered && out.seq >= lastSeq;
                lastSeq = out.seq;
            }
            nextRx += 1000.0 / rHz;
        }
        if (t > end)
            break;
        Frame f;
        f.moveX = 0.5f;
        f.flags = kFlagFacing;
        const double u = t - s.startMs;
        if (u - lastTapX >= 137) { // one-frame tap of X
            lastTapX = u;
            f.buttons |= ButtonBit(PadX);
        }
        if (std::fmod(u, 700.0) < 200.0) // A held 200 ms of every 700
            f.buttons |= ButtonBit(PadA);
        if (bPhase == 0 && u - lastB >= 1100) { // B: two one-frame taps 60 ms apart
            lastB = u;
            bPhase = 1;
            f.buttons |= ButtonBit(PadB);
        } else if (bPhase == 1 && u - lastB >= 60) {
            bPhase = 0;
            f.buttons |= ButtonBit(PadB);
        }
        const uint32_t rise = f.buttons & ~prevSent;
        r.sentX += (rise & ButtonBit(PadX)) ? 1 : 0;
        r.sentA += (rise & ButtonBit(PadA)) ? 1 : 0;
        r.sentB += (rise & ButtonBit(PadB)) ? 1 : 0;
        prevSent = f.buttons;
        net.push_back({t + 3 + static_cast<double>(rng() % 1700) / 100.0, s.Next(f)});
    }
    const auto &st = jb.Stats();
    r.merged = st.merged;
    r.held = st.held;
    r.lost = st.lost;
    r.deferred = st.deferred;
    r.played = st.played;
    return r;
}

void TestRateMatrix() {
    ho::Log::Write("  [4l] decision 16: one-frame taps at 60/90/144 Hz sender x 60/90/144 Hz receiver");
    const double rates[] = {60, 90, 144};
    unsigned seed = 1;
    for (double sHz : rates) {
        for (double rHz : rates) {
            const MatrixResult r = RunRates(sHz, rHz, 30, seed++);
            const bool ok = r.ordered && r.lost == 0 && r.gotX == r.sentX && r.gotA == r.sentA && r.gotB == r.sentB &&
                            r.sentX > 150 && r.sentB > 40;
            Check(ok, "sender " + std::to_string(static_cast<int>(sHz)) + " Hz -> receiver " +
                          std::to_string(static_cast<int>(rHz)) + " Hz: every tap injected exactly once");
            const bool mergedOk = sHz > rHz ? r.merged > 0 : true;
            const bool heldOk = sHz < rHz ? r.held > 0 : true;
            Check(mergedOk && heldOk, "faster sender -> frames merged; faster receiver -> state repeated");
            ho::Logf("  %s: %3.0f Hz -> %3.0f Hz: taps X sent %d injected %d, A presses %d/%d, B double taps %d/%d; "
                     "frames played %llu merged %llu, repeats %llu, lost %llu, presses deferred %llu",
                     ok ? "ok" : "FAIL", sHz, rHz, r.sentX, r.gotX, r.sentA, r.gotA, r.sentB, r.gotB,
                     static_cast<unsigned long long>(r.played), static_cast<unsigned long long>(r.merged),
                     static_cast<unsigned long long>(r.held), static_cast<unsigned long long>(r.lost),
                     static_cast<unsigned long long>(r.deferred));
        }
    }
    // A tap that needs a fresh edge while the previous injected frame still
    // shows the button: released now, pressed next frame (deferred, not lost).
    {
        JitterBuffer jb(0);
        auto push = [&](uint32_t seq, uint32_t t, uint32_t buttons) {
            Frame f;
            f.seq = seq;
            f.timeMs = t;
            f.buttons = buttons;
            jb.Push(f, t);
        };
        Frame o1, o2, o3, o4;
        push(1, 1000, 0);
        push(2, 1002, ButtonBit(PadX)); // tap 1 (one frame)
        push(3, 1004, 0);
        jb.Pop(1005, o1); // tap 1 merged: pressed
        push(4, 1010, ButtonBit(PadX)); // tap 2 (one frame)
        push(5, 1012, 0);
        jb.Pop(1013, o2); // tap 2 merged, but X was down in o1: released now
        jb.Pop(1030, o3); // ... pressed now
        jb.Pop(1050, o4); // released
        const bool ok = (o1.buttons & ButtonBit(PadX)) && !(o2.buttons & ButtonBit(PadX)) &&
                        (o3.buttons & ButtonBit(PadX)) && !(o4.buttons & ButtonBit(PadX)) && jb.Stats().deferred == 1 &&
                        jb.Stats().taps == 2;
        Check(ok, "two taps in consecutive merged spans: the second is deferred one frame, both injected");
        ho::Logf("  %s: tap, tap in back-to-back merged frames -> X %d,%d,%d,%d (deferred %llu, taps injected %llu)",
                 ok ? "ok" : "FAIL", (o1.buttons & ButtonBit(PadX)) ? 1 : 0, (o2.buttons & ButtonBit(PadX)) ? 1 : 0,
                 (o3.buttons & ButtonBit(PadX)) ? 1 : 0, (o4.buttons & ButtonBit(PadX)) ? 1 : 0,
                 static_cast<unsigned long long>(jb.Stats().deferred),
                 static_cast<unsigned long long>(jb.Stats().taps));
    }
    // A button held across the merged span is no new press; released and
    // pressed again inside it is one.
    {
        JitterBuffer jb(0);
        uint32_t seq = 0, t = 1000;
        auto push = [&](uint32_t buttons) {
            Frame f;
            f.seq = ++seq;
            f.timeMs = t += 2;
            f.buttons = buttons;
            jb.Push(f, t);
        };
        Frame o;
        push(ButtonBit(PadA));
        jb.Pop(t + 1, o); // A down
        push(ButtonBit(PadA));
        push(ButtonBit(PadA));
        jb.Pop(t + 1, o);
        const uint64_t tapsHeld = jb.Stats().taps;
        push(0);
        push(ButtonBit(PadA)); // release + press inside one span
        jb.Pop(t + 1, o);      // deferred: released now
        Frame o2;
        jb.Pop(t + 20, o2); // pressed
        const bool ok = tapsHeld == 1 && !(o.buttons & ButtonBit(PadA)) && (o2.buttons & ButtonBit(PadA)) &&
                        jb.Stats().taps == 2;
        Check(ok, "held button = one press; release+press inside a span = a second press (no phantom, none lost)");
        ho::Logf("  %s: held A: 1 press; release+press in one span: released one frame, then pressed (taps %llu)",
                 ok ? "ok" : "FAIL", static_cast<unsigned long long>(jb.Stats().taps));
    }
}

void TestJitter() {
    ho::Log::Write("  [4c] jitter buffer (played by sender time)");
    // Random network delay 0..60 ms (reordering), 60 Hz on both sides, playout delay 70 ms.
    {
        JitterBuffer jb(70);
        std::mt19937 rng(11);
        Sender s;
        struct InFlight {
            double arrive;
            std::vector<uint8_t> bytes;
        };
        std::vector<InFlight> net;
        uint32_t last = 0;
        bool ordered = true;
        int playedUnique = 0;
        for (uint32_t k = 1; k <= 2000; ++k) {
            const double t = s.TimeOf(k);
            net.push_back({t + static_cast<double>(rng() % 61), s.Next(MakeFrame(k))});
            for (auto it = net.begin(); it != net.end();) {
                if (it->arrive <= t) {
                    PushPacket(jb, it->bytes, t);
                    it = net.erase(it);
                } else {
                    ++it;
                }
            }
            Frame out;
            if (jb.Pop(t, out) && out.seq != last) {
                ordered = ordered && out.seq > last;
                last = out.seq;
                ++playedUnique;
            }
        }
        const auto &st = jb.Stats();
        Check(ordered && st.lost == 0 && st.late == 0, "reordered/delayed packets played in order without loss");
        ho::Logf("  ok: 0..60 ms random delay: played %d unique frames in order (consumed %llu, merged %llu), repeats "
                 "%llu, lost %llu, dup %llu, late %llu, offset %.1f ms, final depth %zu",
                 playedUnique, static_cast<unsigned long long>(st.played), static_cast<unsigned long long>(st.merged),
                 static_cast<unsigned long long>(st.held), static_cast<unsigned long long>(st.lost),
                 static_cast<unsigned long long>(st.duplicates), static_cast<unsigned long long>(st.late), st.offsetMs,
                 st.depth);
    }
    // A sender that restarts (seq far behind) resets the buffer; the last state repeats until its frames are due.
    {
        JitterBuffer jb(10);
        Frame f;
        f.seq = 20000;
        f.timeMs = 1000;
        f.buttons = ButtonBit(PadA);
        jb.Push(f, 1000);
        Frame out;
        jb.Pop(1020, out);
        Frame restart;
        restart.seq = 1;
        restart.timeMs = 900; // another process, another clock
        jb.Push(restart, 1030);
        Frame again;
        const bool popped = jb.Pop(1031, again);
        Check(jb.Stats().resets == 1 && popped && again.seq == 20000, "sender restart resets; the last state repeats");
        jb.Pop(1045, again);
        Check(again.seq == 1, "the restarted sender's frames play once due");
        ho::Logf("  ok: sender restart (seq 20000 -> 1, new clock): reset %llu, then its frame seq %u plays",
                 static_cast<unsigned long long>(jb.Stats().resets), again.seq);
    }
    // Decision 8: our main loop was paused while the sender kept sending; every
    // queued packet arrives in one tick. The buffer must jump to the newest
    // frames and must not replay the stale frames' presses. 5 s and 50 s.
    for (const uint32_t burst : {300u, 3000u}) {
        JitterBuffer jb(34);
        Sender s;
        Frame out;
        uint32_t k = 0;
        for (int i = 0; i < 100; ++i) { // steady state
            Frame f;
            f.moveX = 0.25f;
            const auto pk = s.Next(f);
            ++k;
            PushPacket(jb, pk, s.TimeOf(k) + 5);
            jb.Pop(s.TimeOf(k) + 5.5, out);
        }
        // the pause: every stale frame has a tap (dash) - alternating, so each is a press - the last 40 are neutral
        std::vector<std::vector<uint8_t>> queued;
        for (uint32_t i = 0; i < burst; ++i) {
            Frame f;
            f.moveX = 0.25f;
            f.buttons = (i + 40 < burst && (i % 2) == 0) ? ButtonBit(PadA) : 0;
            queued.push_back(s.Next(f));
            ++k;
        }
        const double now = s.TimeOf(k) + 5;
        for (auto &pk : queued)
            PushPacket(jb, pk, now);
        const uint64_t tapsBefore = jb.Stats().taps;
        const bool popped = jb.Pop(now, out);
        const auto &st = jb.Stats();
        const bool jumped = popped && out.seq + 3 >= s.seq && out.buttons == 0 && st.bursts == 1 &&
                            st.stale + 40 >= burst && st.taps == tapsBefore;
        Frame f;
        const auto pk = s.Next(f);
        ++k;
        PushPacket(jb, pk, s.TimeOf(k) + 5);
        Frame after;
        jb.Pop(s.TimeOf(k) + 40, after);
        Check(jumped, "burst of " + std::to_string(burst) + " frames: the newest frame plays (" + std::to_string(out.seq) +
                          " of " + std::to_string(s.seq) + "), stale presses not replayed");
        Check(after.buttons == 0 && after.seq > out.seq, "after the burst playback continues in order");
        ho::Logf("  %s: burst of %u frames queued during a pause: played seq %u (newest %u), buttons 0x%x, bursts %llu, "
                 "stale frames skipped %llu, taps injected %llu (before %llu); then seq %u",
                 (jumped && after.seq > out.seq) ? "ok" : "FAIL", burst, out.seq, s.seq, out.buttons,
                 static_cast<unsigned long long>(st.bursts), static_cast<unsigned long long>(st.stale),
                 static_cast<unsigned long long>(st.taps), static_cast<unsigned long long>(tapsBefore), after.seq);
    }
    // A short hiccup (our frame took 330 ms, below the stale limit) still merges the tap.
    {
        JitterBuffer jb(34);
        Sender s;
        Frame out;
        uint32_t k = 0;
        for (int t = 0; t < 50; ++t) {
            Frame f;
            const auto pk = s.Next(f);
            ++k;
            PushPacket(jb, pk, s.TimeOf(k) + 5);
            jb.Pop(s.TimeOf(k) + 5.5, out);
        }
        for (int i = 0; i < 20; ++i) {
            Frame f;
            f.buttons = (i == 3) ? ButtonBit(PadX) : 0;
            const auto pk = s.Next(f);
            ++k;
            PushPacket(jb, pk, s.TimeOf(k) + 5);
        }
        jb.Pop(s.TimeOf(k) + 5.5, out);
        Check(jb.Stats().bursts == 0 && (out.buttons & ButtonBit(PadX)) && jb.Stats().merged >= 15,
              "330 ms hiccup: frames merged, the one tap survives");
        ho::Logf("  ok: 20 frames due at once after a 330 ms hiccup: merged %llu, bursts %llu, the tap survives",
                 static_cast<unsigned long long>(jb.Stats().merged), static_cast<unsigned long long>(jb.Stats().bursts));
    }
}

void TestInjection() {
    ho::Log::Write("  [4d] injection into a fake sgg::GamePadState");
    auto state = std::make_unique<GamePadStateLayout>();
    std::memset(state.get(), 0, sizeof(GamePadStateLayout));
    AxisConfig cfg;
    Frame f = MakeFrame(77);
    f.trigL = 0.5f;
    InjectIntoSlot(*state, 3, f, cfg);
    const int pressed = __popcnt(f.buttons);
    Check(state->mCurrentPressedButtonCount[3] == pressed, "pressed count = popcount(buttons)");
    Check(state->mCurrent[3][PadX].mState == ((f.buttons & ButtonBit(PadX)) != 0), "button state written");
    Check(state->mCurrent[3][LeftStickX].mValue == f.moveX && state->mCurrent[3][LeftStickY].mValue == f.moveY,
          "stick values written (default config)");
    Check(state->mCurrent[3][Axis4].mValue == 0.5f, "trigger L written to Axis4 (default config)");
    bool otherSlotsUntouched = true;
    for (int s = 0; s < kPadSlots; ++s)
        for (int b = 0; b < kButtonsPerSlot && s != 3; ++b)
            otherSlotsUntouched = otherSlotsUntouched && !state->mCurrent[s][b].mState && state->mCurrent[s][b].mValue == 0;
    for (int b = 0; b < kButtonsPerSlot; ++b)
        otherSlotsUntouched = otherSlotsUntouched && !state->mPrevious[3][b].mState;
    Check(otherSlotsUntouched, "other slots and mPrevious untouched");
    Frame back = CaptureFromSlot(*state, 3, cfg);
    back.seq = f.seq;
    back.flags = f.flags;
    Check(back.buttons == f.buttons && Near(back.moveX, f.moveX, 1e-6f) && Near(back.trigL, 0.5f, 1e-6f),
          "capture(inject(f)) == f");
    // raw-SDL-like convention: scale 32767, Y down
    AxisConfig sdl;
    sdl.scale = 32767.0f;
    sdl.ySign = -1.0f;
    InjectIntoSlot(*state, 2, f, sdl);
    Frame back2 = CaptureFromSlot(*state, 2, sdl);
    Check(Near(state->mCurrent[2][LeftStickY].mValue, -f.moveY * 32767.0f, 0.01f) && Near(back2.moveY, f.moveY, 1e-5f),
          "scaled / Y-flipped config round-trips");
    ho::Logf("  ok: slot 3 written (pressed=%d), other slots and mPrevious untouched, capture/inject round-trip with "
             "default and SDL-style axis configs",
             pressed);
}

void TestDemo() {
    ho::Log::Write("  [4e] demo driver");
    DemoDriver d;
    DemoButtons b;
    b.rush = PadA;
    b.attack = PadX;
    b.special = PadY;
    b.cast = PadB;
    d.SetButtons(b);
    std::vector<std::string> phases;
    uint32_t seen[DemoDriver::kPhaseCount]{};
    bool upOk = true, idleOk = true;
    const double cycle = DemoDriver::CycleSeconds();
    for (double t = 0; t < cycle * 2; t += 1.0 / 60) {
        bool changed = false;
        Frame f = d.Generate(t, changed);
        if (changed)
            phases.push_back(d.PhaseName());
        seen[d.PhaseIndex()] |= f.buttons;
        if (d.PhaseIndex() == 1)
            upOk = upOk && f.moveY == 1.0f && f.moveX == 0.0f;
        if (d.PhaseIndex() == 0)
            idleOk = idleOk && f.buttons == 0 && f.moveX == 0 && f.moveY == 0;
    }
    Check(phases.size() == DemoDriver::kPhaseCount * 2, "demo: every phase reported once per cycle");
    Check(upOk && idleOk, "demo: idle is neutral, walk-up is +Y");
    Check(seen[3] == ButtonBit(PadA) && seen[4] == ButtonBit(PadX) && seen[5] == ButtonBit(PadY) &&
              seen[6] == ButtonBit(PadB),
          "demo: dash/attack/special/cast press the configured buttons");
    std::string list;
    for (int i = 0; i < DemoDriver::kPhaseCount; ++i)
        list += std::string(i ? ", " : "") + DemoDriver::kPhases[i].name;
    ho::Logf("  ok: %.0f s cycle, phases: %s", cycle, list.c_str());
}

// Fake engine frames: slot 0 is the local pad; its LeftStickX encodes the tick.
void FillLocalPad(GamePadStateLayout &st, int tick) {
    std::memset(st.mCurrent, 0, sizeof(st.mCurrent));
    st.mCurrent[0][LeftStickX].mValue = (tick % 1000) / 1000.0f;
    st.mCurrent[0][PadX].mState = (tick % 4) == 0;
    st.mCurrent[0][PadX].mValue = st.mCurrent[0][PadX].mState ? 1.0f : 0.0f;
}

void TestEcho() {
    ho::Log::Write("  [4f] echo mode end-to-end (capture -> ENet loopback with delay/loss -> jitter -> slot 3)");
    auto &m = InputModule::Instance();
    m.ResetForTest();
    EchoOptions opt;
    opt.port = 27031;
    opt.delayMs = 80;
    opt.lossPercent = 10;
    m.SetSource(Source::Echo, opt);
    m.SetRemote(2, 3); // the puppet: echoed frames play the first remote player
    m.Enable(true, true);
    m.SetRemoteInject(2, true);
    auto st = std::make_unique<GamePadStateLayout>();
    std::memset(st.get(), 0, sizeof(GamePadStateLayout));
    LocalInput local;
    local.padSlot = 0;
    std::vector<uint64_t> sentAt(4000, 0);
    int matched = 0, mismatched = 0, injectedTicks = 0;
    double latencySum = 0;
    const uint64_t t0 = GetTickCount64();
    for (int tick = 1; tick <= 240; ++tick) { // ~4 s at 60 Hz
        FillLocalPad(*st, tick);
        sentAt[tick] = GetTickCount64();
        m.Tick(st.get(), &local, NowMs());
        const Button *v = st->mCurrent[3];
        if (st->mCurrentPressedButtonCount[3] > 0 || v[LeftStickX].mValue != 0) {
            ++injectedTicks;
            const int echoed = static_cast<int>(std::lround(v[LeftStickX].mValue * 1000.0f));
            if (echoed > 0 && echoed < tick) {
                // frames are merged by time now: X of the newest frame always shows (a
                // merged older tap may show too)
                const bool padX = v[PadX].mState;
                if (padX || (echoed % 4) != 0) {
                    ++matched;
                    latencySum += static_cast<double>(GetTickCount64() - sentAt[echoed]);
                } else {
                    ++mismatched;
                }
            }
        }
        Sleep(16);
    }
    const auto s = m.GetStats();
    const double avgLatency = matched ? latencySum / matched : 0;
    Check(s.packetsSent > 200 && s.packetsReceived > 100 && s.injected > 100, "echo: frames went round trip");
    Check(mismatched <= matched / 50 && matched > 100, "echo: injected frames equal earlier local frames");
    const JitterStats js = s.remotes.empty() ? JitterStats{} : s.remotes[0].jitter;
    Check(avgLatency >= 70 && avgLatency < 400, "echo: latency about the configured delay");
    ho::Logf("  ok: %llu packets sent (%llu dropped artificially), %llu received, %llu frames injected; %d injected "
             "frames matched an earlier local frame; average latency %.0f ms (configured %u ms); "
             "jitter played %llu held %llu lost %llu dup %llu; %.1f s",
             static_cast<unsigned long long>(s.packetsSent), static_cast<unsigned long long>(s.echoDropped),
             static_cast<unsigned long long>(s.packetsReceived), static_cast<unsigned long long>(s.injected), matched,
             avgLatency, opt.delayMs, static_cast<unsigned long long>(js.played),
             static_cast<unsigned long long>(js.held), static_cast<unsigned long long>(js.lost),
             static_cast<unsigned long long>(js.duplicates), (GetTickCount64() - t0) / 1000.0);
    m.ResetForTest();
}

void TestSessionRouting() {
    ho::Log::Write("  [4g] raw input packets over the session slot (slot 1 host <-> slot 4 client)");
    using namespace ho::net;
    auto &m = InputModule::Instance();
    m.ResetForTest();
    m.SetSource(Source::Network);
    std::vector<std::vector<uint8_t>> rawAtClient;
    SetRawSink([&](int slot, uint32_t, const uint8_t *data, size_t size) {
        if (slot == 4)
            rawAtClient.emplace_back(data, data + size);
        else
            InputModule::Instance().OnRawPacket(slot, 0, data, size);
    });
    Check(SlotTransport(1).Host(27032, 2, "127.0.0.1"), "slot 1 hosts");
    Check(SlotTransport(4).Connect("127.0.0.1", 27032), "slot 4 connects");
    const ULONGLONG deadline = GetTickCount64() + 3000;
    while (GetTickCount64() < deadline && (SlotTransport(1).GetState() != TransportState::Connected ||
                                           SlotTransport(4).GetState() != TransportState::Connected))
        Sleep(5);
    std::vector<NetEvent> ev;
    TakeSlotEvents(1, ev);
    TakeSlotEvents(4, ev);
    ev.clear();

    m.SetLocalPlayerId(1);
    m.SetRemote(2, 3);
    m.Enable(true, true);
    m.SetRemoteInject(2, true);
    auto st = std::make_unique<GamePadStateLayout>();
    std::memset(st.get(), 0, sizeof(GamePadStateLayout));
    LocalInput local;
    local.padSlot = 0;
    Frame remoteHist[3];
    int rh = 0;
    int injectedMatches = 0;
    for (int tick = 1; tick <= 120; ++tick) {
        // the "remote" (slot 4) sends its frames to the host's input module
        Frame rf;
        rf.seq = static_cast<uint32_t>(tick);
        rf.timeMs = static_cast<uint32_t>(NowMs());
        rf.moveY = 0.5f;
        rf.buttons = (tick % 2) ? ButtonBit(PadB) : 0;
        for (int i = 2; i > 0; --i)
            remoteHist[i] = remoteHist[i - 1];
        remoteHist[0] = rf;
        rh = std::min(rh + 1, 3);
        SlotTransport(4).Send(kAllPeers, kChannelUnreliable, false, EncodePacket(2, remoteHist, rh));
        // a Lua message on the same transport must still reach OnlinePoll
        if (tick == 60)
            SlotTransport(4).Send(kAllPeers, kChannelReliable, true, {0xa5, 'H', 'e', 'l', 'l', 'o', 0xc0});
        FillLocalPad(*st, tick);
        m.Tick(st.get(), &local, NowMs());
        if (Near(st->mCurrent[3][LeftStickY].mValue, 0.5f, 1e-3f))
            ++injectedMatches;
        PumpSlot(4);
        Sleep(10);
    }
    Sleep(50);
    std::vector<NetEvent> hostLua, clientLua;
    TakeSlotEvents(1, hostLua);
    TakeSlotEvents(4, clientLua);
    int hostMsgs = 0;
    for (auto &e : hostLua)
        hostMsgs += (e.type == NetEvent::Type::Message) ? 1 : 0;
    bool rawOk = !rawAtClient.empty();
    for (auto &r : rawAtClient) {
        Packet p;
        rawOk = rawOk && DecodePacket(r.data(), r.size(), p) && p.playerId == 1;
    }
    const auto s = m.GetStats();
    Check(hostMsgs == 1, "exactly the one Lua message reaches OnlinePoll on the host (raw packets filtered)");
    Check(rawOk && rawAtClient.size() > 90, "client received the host's captured frames as raw packets");
    Check(s.packetsReceived > 90 && injectedMatches > 90, "host injected the client's frames into slot 3");
    ho::Logf("  ok: host sent %llu input packets (client got %zu raw, playerId 1); host received %llu, injected %d "
             "frames with the remote stick value; Lua messages seen by OnlinePoll: %d (raw packets filtered)",
             static_cast<unsigned long long>(s.packetsSent), rawAtClient.size(),
             static_cast<unsigned long long>(s.packetsReceived), injectedMatches, hostMsgs);
    m.ResetForTest();
    SetRawSink(nullptr);
    CloseSlot(4);
    CloseSlot(1);
}

// Decision 8, end to end: the receiving game's loop is paused (no Tick) while
// the peer sends 3000 input packets over ENet; the first Tick afterwards must
// inject the newest frame, not stale input.
void TestPauseBurst() {
    ho::Log::Write("  [4k] 3000 input packets queued during a paused game loop (slot 1 host <- slot 4 client)");
    using namespace ho::net;
    auto &m = InputModule::Instance();
    m.ResetForTest();
    m.SetSource(Source::Network);
    SetRawSink([](int slot, uint32_t, const uint8_t *data, size_t size) {
        if (slot == 1)
            InputModule::Instance().OnRawPacket(slot, 0, data, size);
    });
    Check(SlotTransport(1).Host(27034, 2, "127.0.0.1"), "burst: slot 1 hosts");
    Check(SlotTransport(4).Connect("127.0.0.1", 27034), "burst: slot 4 connects");
    const ULONGLONG deadline = GetTickCount64() + 3000;
    while (GetTickCount64() < deadline && (SlotTransport(1).GetState() != TransportState::Connected ||
                                           SlotTransport(4).GetState() != TransportState::Connected))
        Sleep(5);
    std::vector<NetEvent> ev;
    TakeSlotEvents(1, ev);
    TakeSlotEvents(4, ev);
    m.SetLocalPlayerId(1);
    m.SetRemote(2, 3);
    m.Enable(false, true);
    m.SetRemoteInject(2, true);
    auto st = std::make_unique<GamePadStateLayout>();
    std::memset(st.get(), 0, sizeof(GamePadStateLayout));
    // The peer's clock runs at 60 Hz frames (simulated sender time); our ticks
    // are told the matching time, so the 3000 frames sent "during the pause"
    // span 50 s of the sender's time.
    Sender sender;
    auto send = [&](uint32_t buttons) {
        Frame f;
        f.moveY = 0.5f;
        f.buttons = buttons;
        SlotTransport(4).Send(kAllPeers, kChannelUnreliable, false, sender.Next(f));
    };
    for (int t = 0; t < 30; ++t) { // both running
        send(0);
        Sleep(5);
        m.Tick(st.get(), nullptr, sender.TimeOf(sender.seq) + 5);
    }
    // host loop paused: 3000 packets, every other stale frame with the dash button
    for (int i = 0; i < 3000; ++i) {
        send(i < 2950 && (i % 2) == 0 ? ButtonBit(PadA) : 0);
        if (i % 50 == 0)
            Sleep(1);
    }
    Sleep(300);
    m.Tick(st.get(), nullptr, sender.TimeOf(sender.seq) + 5); // first frame after the pause
    Frame f;
    const bool injected = m.LastInjected(2, f);
    const auto s = m.GetStats();
    const JitterStats js = s.remotes.empty() ? JitterStats{} : s.remotes[0].jitter;
    const bool ok = injected && f.buttons == 0 && f.seq + 3 >= js.lastReceivedSeq && js.bursts >= 1 &&
                    !st->mCurrent[3][PadA].mState && js.taps == 0;
    Check(ok, "after 3000 queued packets the first injected frame is the newest, without stale presses");
    ho::Logf("  %s: received %llu packets in one tick; injected seq %u (newest received %u, sent %u), buttons 0x%x, "
             "bursts %llu, stale frames skipped %llu, presses injected %llu",
             ok ? "ok" : "FAIL", static_cast<unsigned long long>(s.packetsReceived), f.seq, js.lastReceivedSeq,
             sender.seq, f.buttons, static_cast<unsigned long long>(js.bursts), static_cast<unsigned long long>(js.stale),
             static_cast<unsigned long long>(js.taps));
    m.ResetForTest();
    SetRawSink(nullptr);
    CloseSlot(4);
    CloseSlot(1);
}

void TestBuildLocalFrame() {
    ho::Log::Write("  [4h] keyboard/mouse merge (synthesis inputs as the engine layer provides them)");
    auto &m = InputModule::Instance();
    m.ResetForTest();
    auto st = std::make_unique<GamePadStateLayout>();
    std::memset(st.get(), 0, sizeof(GamePadStateLayout));
    LocalInput kb;
    kb.padSlot = -1;
    kb.kbValid = true;
    kb.kbMoveX = 0.7071f;
    kb.kbMoveY = 0.7071f;
    kb.kbButtons = ButtonBit(PadX);
    kb.facingValid = true;
    kb.facing = -1.5707963f; // facing down, given as a negative angle
    Frame f = m.BuildLocalFrame(*st, kb);
    Check(f.moveX == 0.7071f && f.buttons == ButtonBit(PadX) && std::fabs(f.facing - 4.712389f) < 1e-4f &&
              (f.flags & (kFlagKeyboard | kFlagFacing)) == (kFlagKeyboard | kFlagFacing),
          "keyboard move/buttons and the hero facing (wrapped to 0..2pi) used when no pad input");
    m.SetDroppedButtons(ButtonBit(PadX));
    f = m.BuildLocalFrame(*st, kb);
    Check(f.buttons == 0, "dropped (lock-on) button is not sent");
    m.SetDroppedButtons(0);
    kb.facingValid = false;
    f = m.BuildLocalFrame(*st, kb);
    Check(!(f.flags & kFlagFacing), "no hero unit -> no facing flag");
    kb.facingValid = true;
    // a deflected pad stick wins over keyboard movement; buttons are OR-ed
    st->mCurrent[0][LeftStickX].mValue = -1.0f;
    st->mCurrent[0][PadA].mState = true;
    kb.padSlot = 0;
    f = m.BuildLocalFrame(*st, kb);
    Check(f.moveX == -1.0f && f.buttons == (ButtonBit(PadX) | ButtonBit(PadA)), "pad stick wins, buttons OR-ed");
    // the local pad on a virtual slot is never read back
    m.SetRemote(2, 3);
    kb.padSlot = 3;
    st->mCurrent[3][LeftStickX].mValue = 1.0f;
    f = m.BuildLocalFrame(*st, kb);
    Check(f.moveX == 0.7071f, "virtual slot is never captured as local input");
    ho::Log::Write("  ok: keyboard/mouse merge rules");

    // Pairing (decision 7): each sent frame = previous tick's input + this tick's facing
    m.ResetForTest();
    Frame a; // tick 1: click (X) while facing 0.1 rad (facing from before the click)
    a.buttons = ButtonBit(PadX);
    a.moveX = 0.5f;
    a.facing = 0.1f;
    a.flags = kFlagFacing | kFlagKeyboard;
    Frame b; // tick 2: button released; facing 2.0 = the angle the click produced
    b.facing = 2.0f;
    b.flags = kFlagFacing;
    const Frame s1 = m.PairWithFacing(a);
    const Frame s2 = m.PairWithFacing(b);
    Check(s1.buttons == 0 && s1.moveX == 0 && s1.facing == 0.1f, "first sent frame: neutral input, current facing");
    Check(s2.buttons == ButtonBit(PadX) && s2.moveX == 0.5f && s2.facing == 2.0f &&
              (s2.flags & (kFlagFacing | kFlagKeyboard)) == (kFlagFacing | kFlagKeyboard),
          "the click is sent together with the facing it produced");
    ho::Log::Write("  ok: input of tick N is sent with the facing read at tick N+1");
    m.ResetForTest();
}

// M1 in-run calibration: keyboard diagonals are isometric.
// Decision 12 + 16 in the input module: three remote players at 60, 144 and 90
// Hz, each on its own virtual slot, packets routed by the player id they carry;
// one-frame taps per player counted on that player's slot only.
void TestMultiRemote() {
    ho::Log::Write("  [4m] three remote players (60/144/90 Hz) on their own virtual slots, receiver at 60 Hz");
    auto &m = InputModule::Instance();
    m.ResetForTest();
    m.SetSource(Source::Network);
    m.SetLocalPlayerId(1);
    double now = 0;
    m.SetClockForTest([&now] { return now; });
    const int slots[3] = {3, 2, 1};
    const uint8_t ids[3] = {2, 3, 4};
    const double hz[3] = {60, 144, 90};
    const float stick[3] = {0.2f, 0.5f, 0.8f};
    std::string err;
    bool regOk = true;
    for (int i = 0; i < 3; ++i)
        regOk = regOk && m.SetRemote(ids[i], slots[i], &err);
    Check(regOk, "three remotes registered: " + err);
    Check(!m.SetRemote(5, 0, &err), "a fourth remote player is refused (" + err + ")");
    Check(!m.SetRemote(2, 2, &err), "a slot used by another remote is refused (" + err + ")");
    m.Enable(false, true);
    for (uint8_t id : ids)
        m.SetRemoteInject(id, true);
    auto st = std::make_unique<GamePadStateLayout>();
    Sender snd[3];
    int sentTaps[3] = {}, gotTaps[3] = {};
    bool prevX[3] = {};
    double lastTap[3] = {-1e9, -1e9, -1e9};
    bool stickOk = true;
    for (int i = 0; i < 3; ++i) {
        snd[i].hz = hz[i];
        snd[i].playerId = ids[i];
        snd[i].startMs = 1000 + i * 3.1;
    }
    for (double rx = 1000.5; rx < 21000; rx += 1000.0 / 60) {
        // every sender's frames captured before this tick arrive 7 ms later
        for (int i = 0; i < 3; ++i) {
            while (snd[i].TimeOf(snd[i].seq + 1) + 7 <= rx) {
                const double t = snd[i].TimeOf(snd[i].seq + 1);
                Frame f;
                f.moveX = stick[i];
                if (t - lastTap[i] >= 300 + 70 * i) {
                    lastTap[i] = t;
                    f.buttons = ButtonBit(PadX);
                    ++sentTaps[i];
                }
                now = t + 7;
                const auto pk = snd[i].Next(f);
                m.OnRawPacket(1, 1, pk.data(), pk.size());
            }
        }
        std::memset(st.get(), 0, sizeof(GamePadStateLayout)); // the engine clears the slots every frame
        m.Tick(st.get(), nullptr, rx);
        for (int i = 0; i < 3; ++i) {
            const Button *b = st->mCurrent[slots[i]];
            const bool x = b[PadX].mState;
            if (x && !prevX[i])
                ++gotTaps[i];
            prevX[i] = x;
            if (rx > 1200 && std::fabs(b[LeftStickX].mValue - stick[i]) > 1e-3f)
                stickOk = false;
        }
    }
    // an unknown player id is counted, never injected
    Sender stranger;
    stranger.playerId = 7;
    const auto spk = stranger.Next(Frame{});
    m.OnRawPacket(1, 1, spk.data(), spk.size());
    const auto s = m.GetStats();
    bool tapsOk = true;
    for (int i = 0; i < 3; ++i)
        tapsOk = tapsOk && sentTaps[i] > 20 && gotTaps[i] == sentTaps[i];
    Check(stickOk, "every player's stick value appears on its own slot only");
    Check(tapsOk, "every player's one-frame taps are injected on its own slot, none lost, none extra");
    Check(s.unknownPlayer == 1, "a packet of a player without a puppet is counted and dropped");
    std::string line;
    for (const auto &r : s.remotes)
        line += "player " + std::to_string(r.playerId) + " slot " + std::to_string(r.slot) + ": frames " +
                std::to_string(r.jitter.pushed) + " merged " + std::to_string(r.jitter.merged) + " repeats " +
                std::to_string(r.jitter.held) + " lost " + std::to_string(r.jitter.lost) + "; ";
    ho::Logf("  %s: taps sent/injected %d/%d (60 Hz), %d/%d (144 Hz), %d/%d (90 Hz); %s unknown player packets %llu",
             (stickOk && tapsOk) ? "ok" : "FAIL", sentTaps[0], gotTaps[0], sentTaps[1], gotTaps[1], sentTaps[2],
             gotTaps[2], line.c_str(), static_cast<unsigned long long>(s.unknownPlayer));
    // a player who leaves: its slot is no longer written, the others continue
    m.RemoveRemote(3);
    std::memset(st.get(), 0, sizeof(GamePadStateLayout));
    m.Tick(st.get(), nullptr, 21100);
    Check(st->mCurrent[2][LeftStickX].mValue == 0 && std::fabs(st->mCurrent[3][LeftStickX].mValue - 0.2f) < 1e-3f,
          "after player 3 left its slot stays empty, player 2's slot is still driven");
    m.ResetForTest();
}

void TestKeyboardAndAim() {
    ho::Log::Write("  [4i] keyboard move vector (isometric diagonals)");
    auto approx = [](float a, float b) { return std::fabs(a - b) < 1e-3f; };
    float x = 9, y = 9;
    KeyboardMoveVector(true, false, false, false, x, y);
    Check(x == 0 && y == 1, "W = (0,1)");
    KeyboardMoveVector(false, false, true, false, x, y);
    Check(x == -1 && y == 0, "A = (-1,0)");
    KeyboardMoveVector(true, false, false, true, x, y);
    Check(approx(x, 0.8944f) && approx(y, 0.4472f), "W+D = isometric (0.894,0.447), 26.57 deg");
    Check(approx(std::atan2(y, x) * 57.29578f, 26.565f), "W+D angle 26.57 deg");
    KeyboardMoveVector(false, true, true, false, x, y);
    Check(approx(x, -0.8944f) && approx(y, -0.4472f), "S+A");
    KeyboardMoveVector(true, true, true, true, x, y);
    Check(x == 0 && y == 0, "opposite keys cancel");
    KeyboardMoveVector(true, true, false, true, x, y);
    Check(x == 1 && y == 0, "W+S+D = D");
    ho::Log::Write("  ok: W/A/S/D axes, isometric diagonals");
}

} // namespace

namespace ho::test {

// 0.4.1: decision 19 (pause rule, app/Focus), the neutral frames under the pause
// menu with the release guard, Start never forwarded, a restarted sender whose
// seq is still small, and the HeroFire time mapping of the jitter buffer.
void Test041() {
    ho::Log::Write("  [4n] 0.4.1: pause rule (decision 19), release guard, Start dropped, sender restart, expected time");
    // --- pause rule
    ho::app::ResetForTest();
    using ho::app::PauseAction;
    // without a session: as shipped (never resumed, never blocked)
    Check(ho::app::NotePauseFrame(true, false, true, 1000) == PauseAction::None && !ho::app::PausedInSession() &&
              !ho::app::ShouldBlockWorldStop(),
          "pause menu without a session: the world stays stopped, World::Stop not blocked");
    Check(ho::app::NotePauseFrame(false, true, true, 1100) == PauseAction::None, "menu closed: nothing to do");
    Check(ho::app::GetStats().pauseShipped == 1, "counted as a shipped pause");
    // with a session: kept running, stops blocked, local input neutral flag
    ho::app::SetSessionActive(true, "test");
    Check(ho::app::NotePauseFrame(true, false, true, 2000) == PauseAction::KeepRunning && ho::app::PausedInSession(),
          "session + pause menu + stopped world -> set it running");
    Check(ho::app::NotePauseFrame(true, true, true, 2016) == PauseAction::None, "already running: nothing");
    Check(ho::app::ShouldBlockWorldStop(), "World::Stop under the pause menu in a session is skipped");
    Check(ho::app::NotePauseFrame(true, false, false, 2032) == PauseAction::None,
          "no map running (mFrame 0): the world is not started by us");
    // the session ends while the menu is open: stop as shipped
    ho::app::SetSessionActive(false, "test");
    Check(ho::app::NotePauseFrame(true, true, true, 2048) == PauseAction::StopShipped && !ho::app::PausedInSession(),
          "session over under the menu -> the world is stopped again (shipped behaviour)");
    Check(!ho::app::ShouldBlockWorldStop(), "no session: World::Stop runs");
    Check(ho::app::NotePauseFrame(false, false, true, 2100) == PauseAction::None, "menu closed");
    // menu closed in a session: no longer paused
    ho::app::SetSessionActive(true, "test");
    ho::app::NotePauseFrame(true, false, true, 3000);
    ho::app::NotePauseFrame(false, true, true, 3016);
    Check(!ho::app::PausedInSession() && !ho::app::ShouldBlockWorldStop(), "menu closed in a session: not paused");
    const auto fs = ho::app::GetStats();
    Check(fs.pauseSpells == 2 && fs.pauseResumes == 2 && fs.pauseStopsBlocked == 1,
          "pause statistics (spells 2, resumes 2, stops blocked 1)");
    ho::app::ResetForTest();
    ho::Log::Write("  ok: pause rule: kept running only with a session; stopped again when the session ends");

    // --- neutral frames + release guard + Start
    auto &m = InputModule::Instance();
    m.ResetForTest();
    auto st = std::make_unique<GamePadStateLayout>();
    std::memset(st.get(), 0, sizeof(GamePadStateLayout));
    LocalInput kb;
    kb.padSlot = -1;
    kb.kbValid = true;
    kb.kbButtons = ButtonBit(PadX) | ButtonBit(PadStart);
    Frame f = m.BuildLocalFrame(*st, kb);
    Check(f.buttons == ButtonBit(PadX), "Start is never sent");
    m.SetLocalNeutral(true); // pause menu open
    kb.kbMoveX = 1.0f;
    f = m.BuildLocalFrame(*st, kb);
    Check(f.buttons == 0 && f.moveX == 0, "pause menu open: neutral frame");
    m.SetLocalNeutral(false); // menu closed while X (the click on Resume) is still held
    kb.kbButtons = ButtonBit(PadX) | ButtonBit(PadA);
    f = m.BuildLocalFrame(*st, kb);
    Check(f.buttons == 0 && f.moveX == 1.0f, "buttons held from the menu are not sent after it closes");
    kb.kbButtons = ButtonBit(PadA);
    f = m.BuildLocalFrame(*st, kb);
    Check(f.buttons == 0, "A still held from the menu: still not sent");
    kb.kbButtons = 0;
    f = m.BuildLocalFrame(*st, kb);
    kb.kbButtons = ButtonBit(PadX);
    f = m.BuildLocalFrame(*st, kb);
    Check(f.buttons == ButtonBit(PadX), "after the release a new press is sent");
    m.ResetForTest();
    ho::Log::Write("  ok: neutral under the menu, release guard, Start dropped");

    // --- sender restart with a small seq (0.4.1 loopback finding)
    JitterBuffer jb(34.0);
    double now = 0;
    uint32_t seq = 0;
    Frame out;
    for (int i = 0; i < 2334; ++i, now += 16.7) {
        Frame x;
        x.seq = ++seq;
        x.timeMs = static_cast<uint32_t>(now);
        jb.Push(x, now + 5);
        jb.Pop(now + 50, out);
    }
    const uint64_t playedBefore = jb.Stats().played;
    seq = 0; // the sender restarts its stream; its clock goes on
    int taps = 0;
    for (int i = 0; i < 120; ++i, now += 16.7) {
        Frame x;
        x.seq = ++seq;
        x.timeMs = static_cast<uint32_t>(now);
        x.buttons = (i % 30 == 0) ? ButtonBit(PadX) : 0;
        jb.Push(x, now + 5);
        if (jb.Pop(now + 50, out) && (out.buttons & ButtonBit(PadX)))
            ++taps;
    }
    Check(jb.Stats().resets >= 1 && jb.Stats().played - playedBefore >= 110 && taps == 4,
          "a restarted sender (seq from 1 after 2334 frames, clock running on) is played, its 4 taps injected");
    // HeroFire mapping: sender time -> local play time = t + offset + delay
    double local = 0;
    Check(jb.LocalTimeOf(static_cast<uint32_t>(now - 100), local) && std::fabs(local - (now - 100 + 5 + 34)) < 2.0,
          "LocalTimeOf(t) = t + measured offset (5 ms) + delay (34 ms)");
    JitterBuffer empty;
    Check(!empty.LocalTimeOf(1000, local), "LocalTimeOf unknown before the first frame");
    ho::Log::Write("  ok: sender restart by time, HeroFire expected play time");
}

void TestInput() {
    ho::Log::Write("[4] input frames (no game)");
    Test041();
    TestKeyboardAndAim();
    TestWire();
    TestFacingWire();
    TestRedundancy();
    TestJitter();
    TestRateMatrix();
    TestInjection();
    TestDemo();
    TestBuildLocalFrame();
    TestEcho();
    TestSessionRouting();
    TestPauseBurst();
    TestMultiRemote();
}

} // namespace ho::test
