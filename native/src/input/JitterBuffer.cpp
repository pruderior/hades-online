// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "input/JitterBuffer.h"

namespace ho::input {

namespace {
constexpr uint32_t kResyncDistance = 600; // ~10 s at 60 fps
constexpr int kDrainTicks = 20;           // ~1/3 s above target before one frame is dropped
constexpr int kBurstFrames = 30;          // more than maxDepth + this queued = a burst after a pause (~0.5 s)
} // namespace

JitterBuffer::JitterBuffer(int targetDepth, int maxDepth, int gapWaitTicks)
    : m_target(targetDepth < 1 ? 1 : targetDepth), m_max(maxDepth < targetDepth ? targetDepth : maxDepth),
      m_gapWait(gapWaitTicks < 0 ? 0 : gapWaitTicks) {}

void JitterBuffer::Reset() {
    m_frames.clear();
    m_seen.clear();
    m_started = false;
    m_next = 0;
    m_waited = 0;
    m_aboveTarget = 0;
    m_carryButtons = 0;
    m_last = Frame{};
    m_stats.depth = 0;
}

void JitterBuffer::Push(const Frame &f) {
    if (m_started) {
        const bool farBehind = f.seq + kResyncDistance < m_next;
        const bool farAhead = f.seq > m_next + kResyncDistance;
        if (farBehind || farAhead) { // sender restarted or we fell hopelessly behind
            ++m_stats.resets;
            const Frame keep = m_last;
            Reset();
            m_last = keep;
        } else if (f.seq < m_next) {
            if (m_seen.count(f.seq))
                ++m_stats.duplicates; // redundant copy of a frame we already played
            else
                ++m_stats.late;
            return;
        }
    }
    if (m_frames.count(f.seq)) {
        ++m_stats.duplicates;
        return;
    }
    m_seen.insert(f.seq);
    while (m_seen.size() > 256)
        m_seen.erase(m_seen.begin());
    m_frames.emplace(f.seq, f);
    ++m_stats.pushed;
    if (f.seq > m_stats.lastReceivedSeq || m_stats.pushed == 1)
        m_stats.lastReceivedSeq = f.seq;
    m_stats.depth = m_frames.size();
}

bool JitterBuffer::Pop(Frame &out) {
    if (!m_started) {
        if (static_cast<int>(m_frames.size()) < m_target) {
            m_stats.depth = m_frames.size();
            return false;
        }
        m_started = true;
        m_next = m_frames.begin()->first;
        m_waited = 0;
    }

    // Latency control. Every underrun (hold) leaves one extra frame queued
    // afterwards, so without this the delay would only ever grow:
    //   * hard limit: more than m_max frames -> drop the oldest at once;
    //   * soft limit: more than target+1 frames for kDrainTicks ticks -> drop one.
    // Dropped frames keep their taps (buttons OR-ed into the next played frame).
    auto dropOldest = [this] {
        auto it = m_frames.begin();
        m_carryButtons |= it->second.buttons;
        if (it->first > m_next)
            m_stats.lost += it->first - m_next; // a gap we skip over was never received
        if (it->first >= m_next)
            m_next = it->first + 1;
        m_frames.erase(it);
        ++m_stats.skipped;
    };
    // A burst (decision 8): our main loop was paused (window in the background)
    // while the peer kept sending, and every queued packet arrived at once.
    // Jump straight to the newest frames: keep only targetDepth of them, and do
    // NOT carry the buttons of the stale frames (seconds of old taps would fire
    // together in one frame).
    const int excess = static_cast<int>(m_frames.size()) - m_max;
    if (excess > kBurstFrames) {
        const size_t keep = static_cast<size_t>(m_target);
        size_t dropped = 0;
        while (m_frames.size() > keep) {
            m_frames.erase(m_frames.begin());
            ++dropped;
        }
        const uint32_t first = m_frames.begin()->first;
        if (first > m_next)
            m_next = first;
        m_carryButtons = 0;
        m_aboveTarget = 0;
        m_waited = 0;
        m_stats.skipped += dropped;
        m_stats.burstDropped += dropped;
        ++m_stats.bursts;
    }
    while (static_cast<int>(m_frames.size()) > m_max)
        dropOldest();
    if (static_cast<int>(m_frames.size()) > m_target + 1) {
        if (++m_aboveTarget >= kDrainTicks) {
            dropOldest();
            m_aboveTarget = 0;
        }
    } else {
        m_aboveTarget = 0;
    }

    auto it = m_frames.find(m_next);
    if (it == m_frames.end() && !m_frames.empty() && m_frames.begin()->first > m_next) {
        // A gap: wait a little for a late/reordered frame, then declare it lost.
        if (m_waited >= m_gapWait) {
            const uint32_t first = m_frames.begin()->first;
            m_stats.lost += first - m_next;
            m_next = first;
            it = m_frames.begin();
        } else {
            ++m_waited;
        }
    }

    if (it != m_frames.end()) {
        out = it->second;
        out.buttons |= m_carryButtons;
        m_carryButtons = 0;
        m_frames.erase(it);
        m_last = out;
        m_stats.lastPlayedSeq = out.seq;
        ++m_stats.played;
        ++m_next;
        m_waited = 0;
    } else {
        // Hold: underrun or waiting for a gap. Movement and buttons repeat the
        // last played frame, but the facing is the newest one received
        // (decision 7: the owner's facing is authoritative, never stale).
        if (!m_frames.empty()) {
            const Frame &newest = m_frames.rbegin()->second;
            if (newest.flags & kFlagFacing) {
                m_last.facing = newest.facing;
                m_last.flags |= kFlagFacing;
            }
        }
        out = m_last;
        ++m_stats.held;
    }
    m_stats.depth = m_frames.size();
    return true;
}

} // namespace ho::input
