// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "input/JitterBuffer.h"

#include <algorithm>
#include <bit>
#include <vector>

namespace ho::input {

namespace {
constexpr double kOffsetWindowMs = 2000;     // the offset is the minimum over the last 2-4 s
constexpr uint32_t kRestartDistance = 10000; // a seq this far behind: the sender restarted
constexpr uint32_t kJumpDistance = 1000000;  // a seq this far ahead: nonsense / restart
constexpr size_t kMaxBuffered = 4096;        // frames kept (about 28 s at 144 Hz)
int Bits(uint32_t v) { return std::popcount(v); }
} // namespace

JitterBuffer::JitterBuffer(double delayMs, double staleMs)
    : m_delay(delayMs < 0 ? 0 : delayMs), m_stale(staleMs < 50 ? 50 : staleMs) {
    m_stats.delayMs = m_delay;
}

void JitterBuffer::Reset() {
    m_frames.clear();
    m_seen.clear();
    m_haveTime = false;
    m_newestRaw = 0;
    m_newest = 0;
    m_haveOffset = false;
    m_offset = 0;
    m_winMin[0] = m_winMin[1] = 0;
    m_winStart = 0;
    m_started = false;
    m_lastSeq = 0;
    m_lastReal = Frame{};
    m_lastInjected = 0;
    m_pending = 0;
    m_stats.depth = 0;
}

double JitterBuffer::SenderTime(uint32_t timeMs) const {
    return m_newest + static_cast<double>(static_cast<int32_t>(timeMs - m_newestRaw));
}

void JitterBuffer::Sample(double arrivalMs, uint32_t timeMs) {
    if (!m_haveTime) {
        m_haveTime = true;
        m_newestRaw = timeMs;
        m_newest = static_cast<double>(timeMs);
    } else {
        const int32_t delta = static_cast<int32_t>(timeMs - m_newestRaw);
        if (delta > 0) {
            m_newest += delta;
            m_newestRaw = timeMs;
        }
    }
    const double s = arrivalMs - SenderTime(timeMs);
    if (!m_haveOffset) {
        m_haveOffset = true;
        m_winMin[0] = m_winMin[1] = s;
        m_winStart = arrivalMs;
    } else if (arrivalMs - m_winStart > kOffsetWindowMs) {
        m_winMin[1] = m_winMin[0];
        m_winMin[0] = s;
        m_winStart = arrivalMs;
    } else if (s < m_winMin[0]) {
        m_winMin[0] = s;
    }
    m_offset = std::min(m_winMin[0], m_winMin[1]);
    m_stats.offsetMs = m_offset;
}

void JitterBuffer::Push(const Frame &f, double arrivalMs) {
    if (m_started) {
        // A restarted sender counts from 1 again. Far behind = restart; also an
        // older seq whose sender time is NEWER than the last frame played (a
        // late or duplicate frame always has an older or equal time). 0.4.1: a
        // stream restarted after 2334 frames was taken for late duplicates and
        // never played again.
        const bool restarted =
            f.seq + kRestartDistance < m_lastSeq ||
            (f.seq < m_lastSeq && static_cast<int32_t>(f.timeMs - m_lastReal.timeMs) > 0);
        const bool jumped = f.seq > m_lastSeq + kJumpDistance;
        if (restarted || jumped) {
            ++m_stats.resets;
            const Frame keep = m_lastReal;
            const uint32_t injected = m_lastInjected;
            Reset();
            m_lastReal = keep; // until the restarted sender's frames are due, repeat the last state
            m_lastInjected = injected;
            m_started = true;
            m_lastSeq = f.seq ? f.seq - 1 : 0;
        } else if (f.seq <= m_lastSeq) {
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
    while (m_seen.size() > 512)
        m_seen.erase(m_seen.begin());
    m_frames.emplace(f.seq, f);
    while (m_frames.size() > kMaxBuffered)
        m_frames.erase(m_frames.begin()); // nobody pops (should not happen): keep memory bounded
    ++m_stats.pushed;
    if (f.seq > m_stats.lastReceivedSeq || m_stats.pushed == 1)
        m_stats.lastReceivedSeq = f.seq;
    Sample(arrivalMs, f.timeMs);
    m_stats.depth = m_frames.size();
}

bool JitterBuffer::Pop(double nowMs, Frame &out) {
    std::vector<const Frame *> due;
    for (const auto &[seq, f] : m_frames) {
        if (DueMs(f) > nowMs)
            break; // frames are played in sequence order; later ones are not due either
        due.push_back(&f);
    }
    if (due.empty()) {
        if (!m_started) {
            m_stats.depth = m_frames.size();
            return false;
        }
        // Nothing due: repeat the newest real state (held buttons stay held, a
        // merged tap is released now). Deferred presses go out now.
        out = m_lastReal;
        out.buttons = m_lastReal.buttons | m_pending;
        m_pending = 0;
        m_stats.taps += Bits(out.buttons & ~m_lastInjected);
        m_lastInjected = out.buttons;
        ++m_stats.held;
        m_stats.depth = m_frames.size();
        return true;
    }

    // Stale prefix: due more than m_stale ms ago (our loop was paused).
    size_t stale = 0;
    while (stale < due.size() && DueMs(*due[stale]) < nowMs - m_stale)
        ++stale;
    const bool allStale = stale == due.size();
    uint32_t prev = m_lastReal.buttons;
    if (stale > 0) {
        ++m_stats.bursts;
        // The skipped frames' state is the baseline: their presses are not
        // replayed, and a button they held is not a new press either.
        prev = due[stale - 1]->buttons;
        m_stats.stale += allStale ? stale - 1 : stale;
    }
    // Lost sequence numbers (never arrived).
    for (const Frame *f : due) {
        if (m_started && f->seq > m_lastSeq + 1)
            m_stats.lost += f->seq - m_lastSeq - 1;
        m_lastSeq = f->seq;
        m_started = true;
    }
    // Press edges of the fresh frames.
    uint32_t edges = 0;
    size_t fresh = 0;
    for (size_t i = stale; i < due.size(); ++i) {
        const uint32_t e = due[i]->buttons & ~prev;
        m_stats.pressEdges += Bits(e);
        edges |= e;
        prev = due[i]->buttons;
        ++fresh;
    }
    const size_t consumed = allStale ? 1 : fresh;
    m_stats.played += consumed;
    if (consumed > 1)
        m_stats.merged += consumed - 1;

    const Frame newest = *due.back();
    out = newest;
    const uint32_t want = newest.buttons | edges | m_pending;
    // A press the engine would not see as a new edge (the button is still down
    // in the frame injected last): release it now, press it next frame.
    const uint32_t conflict = (edges | m_pending) & m_lastInjected;
    out.buttons = want & ~conflict;
    m_pending = conflict;
    m_stats.deferred += Bits(conflict);
    m_stats.taps += Bits(out.buttons & ~m_lastInjected);
    m_lastInjected = out.buttons;
    m_lastReal = newest;
    m_stats.lastPlayedSeq = newest.seq;
    // `due` is a prefix of m_frames (sequence order)
    m_frames.erase(m_frames.begin(), std::next(m_frames.begin(), static_cast<std::ptrdiff_t>(due.size())));
    m_stats.depth = m_frames.size();
    return true;
}

} // namespace ho::input
