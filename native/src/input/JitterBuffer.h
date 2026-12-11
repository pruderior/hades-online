// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Small receive-side jitter buffer for virtual pad frames.
//
// The sender produces one frame per engine frame (seq +1 each). The receiver
// plays one frame per local engine frame:
//   * playback starts once `targetDepth` frames are buffered;
//   * the next expected seq is played if present;
//   * a missing seq (lost beyond the 3x redundancy, or not yet arrived) holds
//     the last frame for up to `gapWaitTicks` ticks, then is skipped as lost;
//   * if more than `maxDepth` frames pile up (sender runs faster, or a burst
//     arrives), the oldest frames are dropped at once; if more than
//     targetDepth+1 frames stay queued for ~1/3 s (after an underrun), one frame
//     is dropped, so latency returns to the target. Dropped frames' buttons are
//     OR-ed into the next played frame so short taps are not lost;
//   * an empty buffer repeats (holds) the last frame: held buttons stay held;
//     while holding for a gap, the facing (decision 7) is taken from the
//     newest buffered frame; skipped frames never overwrite a newer facing;
//   * a seq far behind/ahead of the expected one (sender restarted) resets;
//   * a burst (more than maxDepth + 30 frames queued at once: our main loop was
//     paused while the peer kept sending, DESIGN.md 6.1 decision 8) jumps to the
//     newest targetDepth frames; the stale frames' buttons are discarded, not
//     merged, so no old input is replayed.
#pragma once

#include <cstdint>
#include <map>
#include <set>

#include "input/VirtualPad.h"

namespace ho::input {

struct JitterStats {
    uint64_t pushed = 0;     // unique frames accepted
    uint64_t duplicates = 0; // frames already buffered (redundant copies)
    uint64_t late = 0;       // frames that arrived after their slot was played or skipped
    uint64_t played = 0;     // frames popped in order
    uint64_t held = 0;       // ticks that repeated the last frame (underrun or gap)
    uint64_t lost = 0;       // seqs skipped because they never arrived
    uint64_t skipped = 0;    // frames dropped to catch up (buttons merged)
    uint64_t resets = 0;
    uint64_t bursts = 0;       // bursts after a pause (jumped to the newest frames)
    uint64_t burstDropped = 0; // stale frames discarded by those jumps (also in skipped)
    uint32_t lastPlayedSeq = 0;
    uint32_t lastReceivedSeq = 0;
    size_t depth = 0;
};

class JitterBuffer {
  public:
    explicit JitterBuffer(int targetDepth = 2, int maxDepth = 8, int gapWaitTicks = 2);

    void Push(const Frame &f);
    // One call per local tick. Returns false only before playback started (no
    // frame to inject yet); otherwise `out` is the frame to inject.
    bool Pop(Frame &out);
    void Reset();

    const JitterStats &Stats() const { return m_stats; }
    bool Started() const { return m_started; }
    void SetTargetDepth(int depth) { m_target = depth < 1 ? 1 : depth; }

  private:
    int m_target;
    int m_max;
    int m_gapWait;
    std::map<uint32_t, Frame> m_frames;
    std::set<uint32_t> m_seen; // recent seqs ever accepted (dup vs late)
    bool m_started = false;
    uint32_t m_next = 0;
    int m_waited = 0;
    int m_aboveTarget = 0;
    uint32_t m_carryButtons = 0;
    Frame m_last{};
    JitterStats m_stats;
};

} // namespace ho::input
