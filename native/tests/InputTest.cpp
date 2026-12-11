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

    // version 1 packets (aim vector instead of facing) are rejected
    Frame f = MakeFrame(10);
    auto b = EncodePacket(1, &f, 1);
    Check(b[1] == 2 && kWireVersion == 2, "wire version is 2");
    b[1] = 1;
    Packet p;
    std::string err;
    Check(!DecodePacket(b.data(), b.size(), p, &err) && err.find("version") != std::string::npos,
          "a version-1 packet is rejected with a version error");
    // the input module counts and logs it instead of injecting it
    auto &m = InputModule::Instance();
    m.ResetForTest();
    m.SetSource(Source::Network);
    m.Enable(false, true);
    const uint64_t badBefore = m.GetStats().badPackets;
    m.OnRawPacket(1, 0, b.data(), b.size());
    Check(m.GetStats().badPackets == badBefore + 1 && m.GetStats().packetsReceived == 0,
          "input module rejects a version-1 packet (counted as bad, nothing buffered)");
    m.ResetForTest();
    ho::Logf("  ok: %zu angles round-trip within %.4f deg (limit 0.0055), wrap at 0/360 and negatives; version 1 "
             "rejected (\"%s\")",
             sizeof(deg) / sizeof(deg[0]), maxErr, err.c_str());

    // redundancy: the facing of every frame survives 2 lost packets in a row
    {
        JitterBuffer jb(2, 8, 2);
        Frame hist[3];
        int hc = 0;
        bool facingOk = true;
        int checked = 0;
        uint32_t lastSeq = 0;
        for (uint32_t s = 1; s <= 600; ++s) {
            Frame fr = MakeFrame(s);
            fr.flags |= kFlagFacing;
            for (int i = 2; i > 0; --i)
                hist[i] = hist[i - 1];
            hist[0] = fr;
            hc = std::min(hc + 1, 3);
            const bool drop = (s % 10) == 3 || (s % 10) == 4; // 2 consecutive packets lost every 10
            if (!drop) {
                auto pk = EncodePacket(1, hist, hc);
                Packet q;
                DecodePacket(pk.data(), pk.size(), q);
                for (int k = q.count - 1; k >= 0; --k)
                    jb.Push(q.frames[k]);
            }
            Frame out;
            if (jb.Pop(out) && out.seq != lastSeq) {
                facingOk = facingOk && AngleDiff(out.facing, MakeFrame(out.seq).facing) <= kAngleQ;
                lastSeq = out.seq;
                ++checked;
            }
        }
        Check(facingOk && jb.Stats().lost == 0 && checked > 500,
              "redundancy: every played frame has its own facing; 2 lost packets in a row lose nothing");
        ho::Logf("  ok: redundancy with 2 of every 10 packets lost: %d frames played, facing exact, lost %llu", checked,
                 static_cast<unsigned long long>(jb.Stats().lost));
    }
    // jitter hold keeps the newest facing; a skipped (dropped) frame never wins over a newer one
    {
        JitterBuffer jb(1, 8, 3);
        Frame a;
        a.seq = 1;
        a.facing = 1.0f;
        a.flags = kFlagFacing;
        a.buttons = ButtonBit(PadX);
        jb.Push(a);
        Frame out;
        jb.Pop(out); // plays 1
        Frame c; // seq 2 is missing, 3 arrives with a newer facing
        c.seq = 3;
        c.facing = 2.5f;
        c.flags = kFlagFacing;
        jb.Push(c);
        jb.Pop(out); // gap wait: hold
        const bool holdOk = out.seq == 1 && out.buttons == ButtonBit(PadX) && AngleDiff(out.facing, 2.5f) < 1e-6f;
        jb.Pop(out); // still waiting
        jb.Pop(out);
        jb.Pop(out); // gap declared lost: plays 3
        const bool playOk = out.seq == 3 && AngleDiff(out.facing, 2.5f) < 1e-6f;
        jb.Pop(out); // underrun: hold the newest facing
        const bool underrunOk = out.seq == 3 && AngleDiff(out.facing, 2.5f) < 1e-6f;
        // skip: a fast sender makes the buffer drop old frames; the played facing is the newest
        JitterBuffer jb2(2, 4, 2);
        for (uint32_t s = 1; s <= 12; ++s) {
            Frame f2;
            f2.seq = s;
            f2.facing = s * 0.1f;
            f2.flags = kFlagFacing;
            jb2.Push(f2);
        }
        jb2.Pop(out);
        const bool skipOk = jb2.Stats().skipped > 0 && AngleDiff(out.facing, out.seq * 0.1f) < 1e-6f && out.seq >= 9;
        Check(holdOk, "gap hold repeats movement/buttons but uses the newest received facing");
        Check(playOk && underrunOk, "after the gap the newer frame plays; underrun hold keeps its facing");
        Check(skipOk, "skipping frames to catch up plays the newer frame's facing");
        ho::Logf("  ok: hold uses the newest facing (%.2f rad), skip keeps the played frame's facing (seq %u, skipped "
                 "%llu)",
                 2.5, out.seq, static_cast<unsigned long long>(jb2.Stats().skipped));
    }
}

void TestWire() {
    ho::Log::Write("  [4a] wire format");
    Frame fr[3] = {MakeFrame(102), MakeFrame(101), MakeFrame(100)};
    auto bytes = EncodePacket(2, fr, 3);
    Check(bytes.size() == kWirePacketSize && bytes.size() == 64, "input packet is 64 bytes");
    Check(bytes[0] == 0xC1 && bytes[0] == ho::net::kRawInputTag, "input packet starts with the raw tag 0xC1");
    Packet p;
    std::string err;
    Check(DecodePacket(bytes.data(), bytes.size(), p, &err), "decode valid packet: " + err);
    Check(p.playerId == 2 && p.count == 3, "decode playerId/count");
    bool same = true;
    for (int i = 0; i < 3; ++i)
        same = same && SameFrame(p.frames[i], fr[i]);
    Check(same, "3 frames round-trip within quantization");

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
    reject(std::vector<uint8_t>(bytes.begin(), bytes.end() - 1), "63 bytes");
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
        std::vector<uint8_t> b(64);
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

// Sender at 60 Hz, receiver ticks at 60 Hz; packets carry the last 3 frames.
struct LossResult {
    uint64_t played = 0, lost = 0, expectedLost = 0;
    bool ordered = true, buttonsOk = true;
};

LossResult RunLoss(const std::vector<bool> &dropPacket, int frames) {
    JitterBuffer jb(2, 8, 2);
    Frame hist[3];
    int hc = 0;
    LossResult r;
    uint32_t lastPlayed = 0;
    std::vector<Frame> sent;
    for (int s = 1; s <= frames; ++s) {
        Frame f = MakeFrame(static_cast<uint32_t>(s));
        sent.push_back(f);
        for (int i = 2; i > 0; --i)
            hist[i] = hist[i - 1];
        hist[0] = f;
        hc = std::min(hc + 1, 3);
        if (!dropPacket[s - 1]) {
            auto b = EncodePacket(1, hist, hc);
            Packet p;
            DecodePacket(b.data(), b.size(), p);
            for (int k = p.count - 1; k >= 0; --k)
                jb.Push(p.frames[k]);
        }
        Frame out;
        if (jb.Pop(out) && out.seq != lastPlayed) {
            if (out.seq < lastPlayed)
                r.ordered = false;
            if (out.seq > 0 && out.seq <= sent.size() && (out.buttons & sent[out.seq - 1].buttons) != sent[out.seq - 1].buttons)
                r.buttonsOk = false;
            lastPlayed = out.seq;
        }
    }
    for (int s = 1; s <= frames - 2; ++s) // a frame is lost if packets s, s+1, s+2 are all lost
        if (dropPacket[s - 1] && dropPacket[s] && dropPacket[s + 1])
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
        Check(r.lost == 0 && r.ordered && r.buttonsOk, "bursts of 2 lost packets lose no frame");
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
        Check(r.lost == r.expectedLost && r.ordered && r.buttonsOk, "20% random loss: only unrecoverable frames lost");
        ho::Logf("  ok: 20%% random packet loss: lost %llu frames == unrecoverable %llu, played %llu, in order",
                 static_cast<unsigned long long>(r.lost), static_cast<unsigned long long>(r.expectedLost),
                 static_cast<unsigned long long>(r.played));
    }
}

void TestJitter() {
    ho::Log::Write("  [4c] jitter buffer");
    // Random network delay 0..60 ms (reordering), 16 ms ticks on both sides.
    {
        JitterBuffer jb(3, 8, 2);
        std::mt19937 rng(11);
        struct InFlight {
            int arriveTick;
            Frame frames[3];
            int count;
        };
        std::vector<InFlight> net;
        Frame hist[3];
        int hc = 0;
        uint32_t last = 0;
        bool ordered = true;
        int playedUnique = 0;
        for (int tick = 1; tick <= 2000; ++tick) {
            Frame f = MakeFrame(static_cast<uint32_t>(tick));
            for (int i = 2; i > 0; --i)
                hist[i] = hist[i - 1];
            hist[0] = f;
            hc = std::min(hc + 1, 3);
            InFlight inf;
            inf.arriveTick = tick + static_cast<int>(rng() % 4); // 0..3 ticks late
            inf.count = hc;
            std::copy(hist, hist + 3, inf.frames);
            net.push_back(inf);
            for (auto it = net.begin(); it != net.end();) {
                if (it->arriveTick <= tick) {
                    for (int k = it->count - 1; k >= 0; --k)
                        jb.Push(it->frames[k]);
                    it = net.erase(it);
                } else {
                    ++it;
                }
            }
            Frame out;
            if (jb.Pop(out) && out.seq != last) {
                ordered = ordered && out.seq > last;
                last = out.seq;
                ++playedUnique;
            }
        }
        const auto &s = jb.Stats();
        Check(ordered && s.lost == 0, "reordered/delayed packets played in order without loss");
        ho::Logf("  ok: 0..3 ticks random delay: played %d unique frames in order, held %llu, lost %llu, dup %llu, "
                 "late %llu, final depth %zu",
                 playedUnique, static_cast<unsigned long long>(s.held), static_cast<unsigned long long>(s.lost),
                 static_cast<unsigned long long>(s.duplicates), static_cast<unsigned long long>(s.late), s.depth);
    }
    // Sender twice as fast as the receiver: buffer must not grow without bound,
    // and taps of skipped frames must survive (OR-merged).
    {
        JitterBuffer jb(2, 6, 2);
        uint32_t seq = 0;
        int tapsSent = 0, tapsSeen = 0;
        size_t maxDepth = 0;
        for (int tick = 0; tick < 1000; ++tick) {
            for (int k = 0; k < 2; ++k) {
                Frame f;
                f.seq = ++seq;
                if (seq % 10 == 0) { // a one-frame tap every 10 frames
                    f.buttons = ButtonBit(PadX);
                    ++tapsSent;
                }
                jb.Push(f);
            }
            Frame out;
            if (jb.Pop(out) && (out.buttons & ButtonBit(PadX)))
                ++tapsSeen;
            maxDepth = std::max(maxDepth, jb.Stats().depth);
        }
        Check(maxDepth <= 6 && jb.Stats().skipped > 0, "fast sender: depth bounded, frames skipped");
        Check(tapsSeen >= tapsSent - 1, "fast sender: one-frame taps survive skipping");
        ho::Logf("  ok: sender 2x faster: max depth %zu (limit 6), skipped %llu frames, taps sent %d / seen %d",
                 maxDepth, static_cast<unsigned long long>(jb.Stats().skipped), tapsSent, tapsSeen);
    }
    // Underrun holds the last frame (a held button stays held), restart resets.
    {
        JitterBuffer jb(1, 8, 0);
        Frame f;
        f.seq = 1;
        f.buttons = ButtonBit(PadA);
        jb.Push(f);
        Frame out;
        jb.Pop(out);
        Frame held;
        const bool popped = jb.Pop(held);
        Check(popped && held.seq == 1 && held.buttons == ButtonBit(PadA) && jb.Stats().held == 1,
              "underrun repeats the last frame");
        Frame restart;
        restart.seq = 5; // sender restarted? no: small jump, gap
        jb.Push(restart);
        jb.Pop(out);
        Frame again;
        again.seq = 100000; // far ahead -> resync
        jb.Push(again);
        Check(jb.Stats().resets == 1, "far-ahead seq resets the buffer");
        ho::Logf("  ok: underrun holds the last frame; seq jump of 100000 resets (resets=%llu)",
                 static_cast<unsigned long long>(jb.Stats().resets));
    }
    // Decision 8: our main loop was paused while the peer kept sending; every
    // queued packet (3 frames each, oldest first) arrives in one tick. The
    // buffer must jump to the newest frames and must not replay or merge the
    // stale frames' buttons. Bursts of 300 (5 s, < resync distance) and 3000.
    for (const uint32_t burst : {300u, 3000u}) {
        JitterBuffer jb(2, 8, 2);
        uint32_t seq = 0;
        Frame hist[3];
        int hc = 0;
        auto send = [&](uint32_t buttons) {
            Frame f;
            f.seq = ++seq;
            f.moveX = 0.25f;
            f.buttons = buttons;
            for (int i = 2; i > 0; --i)
                hist[i] = hist[i - 1];
            hist[0] = f;
            hc = std::min(hc + 1, 3);
            for (int k = hc - 1; k >= 0; --k)
                jb.Push(hist[k]);
        };
        Frame out;
        for (int t = 0; t < 100; ++t) { // steady state
            send(0);
            jb.Pop(out);
        }
        // the pause: every stale frame has a tap (dash), the last 5 are neutral
        for (uint32_t i = 0; i < burst; ++i)
            send(i + 5 < burst ? ButtonBit(PadA) : 0);
        const uint32_t newest = seq;
        const bool popped = jb.Pop(out);
        const auto &s = jb.Stats();
        const bool jumped = popped && out.seq >= newest - 1 && out.buttons == 0 && s.bursts == 1 && s.depth <= 2;
        Frame next;
        jb.Pop(next);
        const bool continues = next.seq == out.seq + 1 || (next.seq == out.seq && s.held > 0);
        send(0);
        Frame after;
        jb.Pop(after);
        Check(jumped, "burst of " + std::to_string(burst) + " frames: first frame played is the newest (" +
                          std::to_string(out.seq) + " of " + std::to_string(newest) + "), no stale buttons");
        Check(continues && after.buttons == 0 && after.seq > out.seq, "after the burst playback continues in order");
        ho::Logf("  %s: burst of %u queued frames (%u packets) after a pause: played seq %u (newest %u), buttons 0x%x, "
                 "depth %zu, bursts %llu, stale frames discarded %llu, resets %llu; then %u, %u",
                 (jumped && continues) ? "ok" : "FAIL", burst, burst, out.seq, newest, out.buttons, s.depth,
                 static_cast<unsigned long long>(s.bursts), static_cast<unsigned long long>(s.burstDropped),
                 static_cast<unsigned long long>(s.resets), next.seq, after.seq);
    }
    // Normal catch-up (a short hiccup well below a burst) still merges taps.
    {
        JitterBuffer jb(2, 8, 2);
        Frame out;
        uint32_t seq = 0;
        for (int t = 0; t < 50; ++t) {
            Frame f;
            f.seq = ++seq;
            jb.Push(f);
            jb.Pop(out);
        }
        for (int i = 0; i < 20; ++i) { // 20 frames at once, one tap among the dropped ones
            Frame f;
            f.seq = ++seq;
            f.buttons = (i == 3) ? ButtonBit(PadX) : 0;
            jb.Push(f);
        }
        jb.Pop(out);
        Check(jb.Stats().bursts == 0 && (out.buttons & ButtonBit(PadX)), "20-frame hiccup: no burst jump, tap kept");
        ho::Logf("  ok: 20-frame hiccup handled by the normal limit (bursts %llu), the one tap survives",
                 static_cast<unsigned long long>(jb.Stats().bursts));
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
    m.Enable(true, true);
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
        m.Tick(st.get(), &local, GetTickCount64());
        const Button *v = st->mCurrent[3];
        if (st->mCurrentPressedButtonCount[3] > 0 || v[LeftStickX].mValue != 0) {
            ++injectedTicks;
            const int echoed = static_cast<int>(std::lround(v[LeftStickX].mValue * 1000.0f));
            if (echoed > 0 && echoed < tick) {
                const bool padX = v[PadX].mState;
                if (padX == ((echoed % 4) == 0)) {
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
    Check(mismatched == 0 && matched > 100, "echo: injected frames equal earlier local frames");
    Check(avgLatency >= 70 && avgLatency < 400, "echo: latency about the configured delay");
    ho::Logf("  ok: %llu packets sent (%llu dropped artificially), %llu received, %llu frames injected; %d injected "
             "frames matched an earlier local frame, 0 mismatched; average latency %.0f ms (configured %u ms); "
             "jitter played %llu held %llu lost %llu dup %llu; %.1f s",
             static_cast<unsigned long long>(s.packetsSent), static_cast<unsigned long long>(s.echoDropped),
             static_cast<unsigned long long>(s.packetsReceived), static_cast<unsigned long long>(s.injected), matched,
             avgLatency, opt.delayMs, static_cast<unsigned long long>(s.jitter.played),
             static_cast<unsigned long long>(s.jitter.held), static_cast<unsigned long long>(s.jitter.lost),
             static_cast<unsigned long long>(s.jitter.duplicates), (GetTickCount64() - t0) / 1000.0);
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
    m.Enable(true, true);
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
        m.Tick(st.get(), &local, GetTickCount64());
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
    m.Enable(false, true);
    auto st = std::make_unique<GamePadStateLayout>();
    std::memset(st.get(), 0, sizeof(GamePadStateLayout));
    Frame hist[3];
    int hc = 0;
    uint32_t seq = 0;
    auto send = [&](uint32_t buttons) {
        Frame f;
        f.seq = ++seq;
        f.moveY = 0.5f;
        f.buttons = buttons;
        for (int i = 2; i > 0; --i)
            hist[i] = hist[i - 1];
        hist[0] = f;
        hc = std::min(hc + 1, 3);
        SlotTransport(4).Send(kAllPeers, kChannelUnreliable, false, EncodePacket(2, hist, hc));
    };
    for (int t = 0; t < 30; ++t) { // both running
        send(0);
        Sleep(5);
        m.Tick(st.get(), nullptr, GetTickCount64());
    }
    // host loop paused: 3000 packets, every stale frame with the dash button
    for (int i = 0; i < 3000; ++i) {
        send(i < 2990 ? ButtonBit(PadA) : 0);
        if (i % 50 == 0)
            Sleep(1);
    }
    Sleep(300);
    m.Tick(st.get(), nullptr, GetTickCount64()); // first frame after the pause
    Frame f;
    const bool injected = m.LastInjected(f);
    const auto s = m.GetStats();
    const bool ok = injected && f.buttons == 0 && f.seq + 2 >= s.jitter.lastReceivedSeq && s.jitter.bursts >= 1 &&
                    !st->mCurrent[3][PadA].mState;
    Check(ok, "after 3000 queued packets the first injected frame is the newest, without stale buttons");
    ho::Logf("  %s: received %llu packets in one tick; injected seq %u (newest received %u, sent %u), buttons 0x%x, "
             "bursts %llu, stale frames discarded %llu",
             ok ? "ok" : "FAIL", static_cast<unsigned long long>(s.packetsReceived), f.seq, s.jitter.lastReceivedSeq,
             seq, f.buttons, static_cast<unsigned long long>(s.jitter.bursts),
             static_cast<unsigned long long>(s.jitter.burstDropped));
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
    // the local pad on the virtual slot is never read back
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

void TestInput() {
    ho::Log::Write("[4] input frames (no game)");
    TestKeyboardAndAim();
    TestWire();
    TestFacingWire();
    TestRedundancy();
    TestJitter();
    TestInjection();
    TestDemo();
    TestBuildLocalFrame();
    TestEcho();
    TestSessionRouting();
    TestPauseBurst();
}

} // namespace ho::test
