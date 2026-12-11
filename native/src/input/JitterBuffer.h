// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Receive-side buffer for virtual pad frames, played by the SENDER's time
// (DESIGN.md 6.1 decision 16). 0.3.x played one received frame per local
// engine frame; with different frame rates on the two PCs (60/90/144 Hz, or a
// minimised game stepping at ~61 Hz) frames piled up and were dropped, and a
// one-frame tap inside a dropped frame was lost.
//
// Every frame carries the sender's capture time (Frame::timeMs). The receiver
// estimates the clock offset as the smallest (arrival - send time) seen in the
// last 2-4 s (the fastest transit; network delay above it is jitter) and plays
// a frame when
//     now >= timeMs + offset + delayMs.
// Once per local engine frame, Pop() takes ALL frames that are due and merges
// them into the one frame to inject:
//   * sticks, triggers, facing and held buttons: the newest due frame;
//   * press edges: the union over the merged span. A button pressed and
//     released inside the span is injected as pressed for this frame and
//     released on the next (a tap is never lost). A tap that needs a fresh
//     press while the previous injected frame still shows that button down is
//     deferred by one frame (released now, pressed next), so the engine sees a
//     new press edge for every press the sender made;
//   * no frame due (the receiver runs faster than the sender, or a frame is
//     late): the newest frame's real state is repeated - held buttons stay
//     held, a merged tap is released, no new press edge appears;
//   * frames whose due time is more than staleMs in the past (our own game
//     loop was paused, decision 8) are skipped without their press edges: the
//     buffer jumps to the newest input instead of replaying old taps.
// Stats keep "merged" (frames combined into one engine frame - nothing lost)
// apart from "lost" (sequence numbers that never arrived, beyond the 3x
// redundancy of the wire format) and "stale".
#pragma once

#include <cstdint>
#include <map>
#include <set>

#include "input/VirtualPad.h"

namespace ho::input {

struct JitterStats {
    uint64_t pushed = 0;     // unique frames accepted
    uint64_t duplicates = 0; // frames already buffered or played (redundant copies)
    uint64_t late = 0;       // frames that arrived after a newer frame was played
    uint64_t played = 0;     // frames consumed (one per due frame, merged or not)
    uint64_t merged = 0;     // frames consumed in an engine frame that consumed more than one (played - ticks with a frame)
    uint64_t held = 0;       // engine frames that repeated the newest state (no frame due)
    uint64_t lost = 0;       // sequence numbers skipped because they never arrived
    uint64_t stale = 0;      // frames skipped without their press edges (due > staleMs ago)
    uint64_t bursts = 0;     // engine frames that skipped stale frames (our loop was paused)
    uint64_t resets = 0;     // sender restarted (sequence far behind/ahead)
    uint64_t pressEdges = 0; // press edges in the frames consumed (what the sender pressed)
    uint64_t taps = 0;       // press edges injected (0 -> 1 in the injected stream)
    uint64_t deferred = 0;   // presses moved one engine frame later to get a fresh edge
    uint32_t lastPlayedSeq = 0;
    uint32_t lastReceivedSeq = 0;
    size_t depth = 0;        // frames buffered, not due yet
    double offsetMs = 0;     // estimated arrival - send time (minimum)
    double delayMs = 0;      // playout delay on top of it
};

class JitterBuffer {
  public:
    explicit JitterBuffer(double delayMs = 34.0, double staleMs = 500.0);

    // arrivalMs: the receiver's clock (input/Clock.h) when the frame arrived.
    void Push(const Frame &f, double arrivalMs);
    // Once per local engine frame. false before the first frame was due (nothing
    // to inject yet); otherwise `out` is the frame to inject.
    bool Pop(double nowMs, Frame &out);
    void Reset();

    const JitterStats &Stats() const { return m_stats; }
    bool Started() const { return m_started; }
    void SetDelayMs(double ms) { m_delay = ms < 0 ? 0 : ms; m_stats.delayMs = m_delay; }
    double DelayMs() const { return m_delay; }
    // 0.4.1 (HeroFire pairing): when a frame with sender time timeMs is (or was)
    // due on this clock; false before the first frame arrived.
    bool LocalTimeOf(uint32_t timeMs, double &local) const {
        if (!m_haveOffset)
            return false;
        local = SenderTime(timeMs) + m_offset + m_delay;
        return true;
    }

  private:
    double SenderTime(uint32_t timeMs) const; // unwrapped to the newest seen time
    double DueMs(const Frame &f) const { return SenderTime(f.timeMs) + m_offset + m_delay; }
    void Sample(double arrivalMs, uint32_t timeMs);

    double m_delay;
    double m_stale;
    std::map<uint32_t, Frame> m_frames; // not yet played, by seq
    std::set<uint32_t> m_seen;          // recent seqs ever accepted (dup vs late)
    // clock offset (windowed minimum of arrival - send time)
    bool m_haveTime = false;
    uint32_t m_newestRaw = 0;
    double m_newest = 0; // m_newestRaw unwrapped
    bool m_haveOffset = false;
    double m_offset = 0;
    double m_winMin[2] = {0, 0};
    double m_winStart = 0;
    // playback
    bool m_started = false;
    uint32_t m_lastSeq = 0;      // last consumed seq
    Frame m_lastReal{};          // newest consumed frame, as sent
    uint32_t m_lastInjected = 0; // buttons of the last injected frame
    uint32_t m_pending = 0;      // presses deferred to the next engine frame
    JitterStats m_stats;
};

} // namespace ho::input
