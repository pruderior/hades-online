// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "input/InputModule.h"

#include <windows.h>

#include <algorithm>
#include <cmath>
#include <cstring>

#include "Log.h"
#include "input/Clock.h"
#include "net/Slots.h"

namespace ho::input {

namespace {
constexpr double kPeriodicLogMs = 5000;
constexpr float kStickDeadzone = 0.2f;
constexpr float kCalAxisDelta = 0.05f;

float Len(float x, float y) { return std::sqrt(x * x + y * y); }
} // namespace

const char *ToString(Source s) {
    switch (s) {
    case Source::Network: return "network";
    case Source::Demo: return "demo";
    case Source::Echo: return "echo";
    }
    return "?";
}

InputModule &InputModule::Instance() {
    static InputModule instance;
    return instance;
}

void InputModule::SetSource(Source s, const EchoOptions &echo) {
    m_source = s;
    m_echoOptions = echo;
    Logf("[input] frame source for the virtual slots: %s", ToString(s));
}

void InputModule::Enable(bool capture, bool inject) {
    if (capture != m_capture || inject != m_inject)
        Logf("[input] capture %s, inject %s (source %s, %zu remote player(s))", capture ? "on" : "off",
             inject ? "on" : "off", ToString(m_source), m_remotes.size());
    if (inject && !m_inject) {
        for (auto &[id, r] : m_remotes) {
            r.jitter.Reset();
            r.loggedBursts = r.jitter.Stats().bursts;
        }
        m_demoStartMs = -1;
    }
    if (capture && !m_capture) {
        m_historyCount = 0;
        m_hasPrevInput = false;
    }
    m_capture = capture;
    m_inject = inject;
    if (m_source == Source::Echo) {
        if ((capture || inject) && !m_echo.Running()) {
            std::string error;
            if (!m_echo.Start(m_echoOptions, error))
                Logf("[echo] cannot start: %s", error.c_str());
        } else if (!capture && !inject && m_echo.Running()) {
            m_echo.Stop();
        }
    }
}

bool InputModule::SetSlot(int slot) {
    if (slot < 0 || slot > 3)
        return false;
    if (slot != m_slot)
        Logf("[input] default virtual slot %d -> %d", m_slot, slot);
    m_slot = slot;
    return true;
}

void InputModule::SetJitterDelayMs(double ms) {
    ms = std::clamp(ms, 0.0, 500.0);
    if (ms != m_delayMs)
        Logf("[input] jitter buffer playout delay %.0f -> %.0f ms (frames are played by the sender's time)", m_delayMs, ms);
    m_delayMs = ms;
    for (auto &[id, r] : m_remotes)
        r.jitter.SetDelayMs(ms);
}

bool InputModule::SetRemote(uint8_t playerId, int slot, std::string *error) {
    auto fail = [&](const std::string &why) {
        if (error)
            *error = why;
        return false;
    };
    if (playerId == 0 || playerId > 8)
        return fail("bad player id");
    if (slot < 0 || slot > 3)
        return fail("slot must be 0..3");
    for (const auto &[id, r] : m_remotes)
        if (id != playerId && r.slot == slot)
            return fail("slot " + std::to_string(slot) + " is used by player " + std::to_string(id));
    auto it = m_remotes.find(playerId);
    if (it == m_remotes.end()) {
        if (static_cast<int>(m_remotes.size()) >= kMaxRemotes)
            return fail("already " + std::to_string(kMaxRemotes) + " remote players");
        Remote r;
        r.playerId = playerId;
        r.slot = slot;
        r.jitter.SetDelayMs(m_delayMs);
        m_remotes.emplace(playerId, std::move(r));
        Logf("[input] remote player %u: virtual pad slot %d (injection off until enabled)", playerId, slot);
        return true;
    }
    if (it->second.slot != slot) {
        Logf("[input] remote player %u: virtual pad slot %d -> %d", playerId, it->second.slot, slot);
        it->second.slot = slot;
        it->second.jitter.Reset();
    }
    return true;
}

void InputModule::RemoveRemote(uint8_t playerId) {
    auto it = m_remotes.find(playerId);
    if (it == m_remotes.end())
        return;
    const auto &s = it->second.jitter.Stats();
    Logf("[input] remote player %u removed (slot %d; packets %llu, frames played %llu merged %llu lost %llu, taps "
         "injected %llu)",
         playerId, it->second.slot, static_cast<unsigned long long>(it->second.packetsReceived),
         static_cast<unsigned long long>(s.played), static_cast<unsigned long long>(s.merged),
         static_cast<unsigned long long>(s.lost), static_cast<unsigned long long>(s.taps));
    m_remotes.erase(it);
}

void InputModule::SetRemoteInject(uint8_t playerId, bool on) {
    auto it = m_remotes.find(playerId);
    if (it == m_remotes.end() || it->second.inject == on)
        return;
    if (on) {
        it->second.jitter.Reset();
        it->second.loggedBursts = it->second.jitter.Stats().bursts;
    }
    it->second.inject = on;
    it->second.lastInjectedValid = false;
    Logf("[input] remote player %u: injection into slot %d %s", playerId, it->second.slot, on ? "ON" : "off");
}

bool InputModule::IsVirtualSlot(int slot) const {
    for (const auto &[id, r] : m_remotes)
        if (r.slot == slot)
            return true;
    return false;
}

std::vector<uint8_t> InputModule::RemoteIds() const {
    std::vector<uint8_t> out;
    for (const auto &[id, r] : m_remotes)
        out.push_back(id);
    return out;
}

int InputModule::RemoteSlot(uint8_t playerId) const {
    auto it = m_remotes.find(playerId);
    return it == m_remotes.end() ? -1 : it->second.slot;
}

bool InputModule::LastInjected(uint8_t playerId, Frame &out) const {
    auto it = m_remotes.find(playerId);
    if (it == m_remotes.end() || !it->second.lastInjectedValid)
        return false;
    out = it->second.lastInjected;
    return true;
}

bool InputModule::ExpectedLocalMs(uint8_t playerId, uint32_t senderMs, double &out) const {
    auto it = m_remotes.find(playerId);
    return it != m_remotes.end() && it->second.jitter.LocalTimeOf(senderMs, out);
}

InputModule::Remote *InputModule::FirstRemote() { return m_remotes.empty() ? nullptr : &m_remotes.begin()->second; }

void InputModule::SetFacingFromGoal(bool goal) {
    if (goal != m_facingFromGoal)
        Logf("[input] facing source: %s", goal ? "goal angle" : "current direction");
    m_facingFromGoal = goal;
}

void InputModule::SetCalibrate(bool on) {
    if (on != m_calibrate)
        Logf("[calib] calibration logging %s", on ? "ON: slot 0 changes and synthesized frames are logged" : "off");
    m_calibrate = on;
    m_calHasSnapshot = false;
}

Frame InputModule::BuildLocalFrame(const GamePadStateLayout &state, const LocalInput &local) const {
    Frame f;
    // Never read an injected slot back (a local pad on a virtual slot is refused anyway).
    if (local.padSlot >= 0 && local.padSlot < kPadSlots && !IsVirtualSlot(local.padSlot))
        f = CaptureFromSlot(state, local.padSlot, m_axes);
    if (local.kbValid) {
        if (Len(f.moveX, f.moveY) < kStickDeadzone && (local.kbMoveX != 0 || local.kbMoveY != 0)) {
            f.moveX = local.kbMoveX;
            f.moveY = local.kbMoveY;
            f.flags |= kFlagKeyboard;
        }
        if (local.kbButtons & ~f.buttons)
            f.flags |= kFlagKeyboard;
        f.buttons |= local.kbButtons;
    }
    // 0.4.1: Start (the pause menu button) is never forwarded: a puppet must not
    // open the pause menu on another PC (Player::ShouldOpenPauseScreen reads
    // the Start button of every player's pad slot).
    f.buttons &= ~(m_droppedButtons | ButtonBit(PadStart));
    if (m_localNeutral) {
        // Window in the background (decision 11 rule 3), or the pause menu is
        // open (decision 19): nothing of what the player types or clicks in
        // other programs or in the menu reaches the peer.
        m_releaseGuardArmed = true;
        const Frame neutral;
        f.moveX = neutral.moveX;
        f.moveY = neutral.moveY;
        f.trigL = neutral.trigL;
        f.trigR = neutral.trigR;
        f.buttons = 0;
        f.flags = 0;
    } else {
        // After a neutral spell, buttons that are still held from it (e.g. the
        // click on "Resume") are not sent until they are released once.
        if (m_releaseGuardArmed) {
            m_releaseGuardArmed = false;
            m_releaseGuard = f.buttons;
        }
        m_releaseGuard &= f.buttons;
        f.buttons &= ~m_releaseGuard;
    }
    if (local.facingValid) {
        f.facing = WrapAngle(local.facing);
        f.flags |= kFlagFacing;
    }
    return f;
}

Frame InputModule::PairWithFacing(const Frame &current) {
    // The engine layer runs before the engine handles this frame's input, so
    // `current.facing` is the hero's facing AFTER the previous frame's input
    // was handled. Send that input together with it: on the receiver the
    // facing is set, then the same input is handled, so a weapon that fires on
    // the press frame (e.g. a cast) uses the owner's angle for that press.
    Frame out = m_hasPrevInput ? m_prevInput : Frame{};
    out.facing = current.facing;
    out.flags = static_cast<uint8_t>((out.flags & ~kFlagFacing) | (current.flags & kFlagFacing));
    m_prevInput = current;
    m_hasPrevInput = true;
    return out;
}

void InputModule::Capture(GamePadStateLayout &state, const LocalInput &local, double nowMs) {
    Frame f = PairWithFacing(BuildLocalFrame(state, local));
    f.seq = ++m_seq;
    f.timeMs = static_cast<uint32_t>(static_cast<int64_t>(nowMs));
    for (int i = kRedundancy - 1; i > 0; --i)
        m_history[i] = m_history[i - 1];
    m_history[0] = f;
    if (m_historyCount < kRedundancy)
        ++m_historyCount;
    auto packet = EncodePacket(m_localPlayerId, m_history, m_historyCount);

    if (m_calibrate && (f.buttons != m_calLastFrame.buttons || std::fabs(f.moveX - m_calLastFrame.moveX) > kCalAxisDelta ||
                        std::fabs(f.moveY - m_calLastFrame.moveY) > kCalAxisDelta ||
                        std::fabs(f.facing - m_calLastFrame.facing) > 0.05f || f.flags != m_calLastFrame.flags)) {
        Logf("[calib] synthesized frame seq=%u t=%u move=(%.3f,%.3f) facing=%.1f trig=(%.2f,%.2f) buttons=0x%08x "
             "flags=0x%02x padSlot=%d kb=%d",
             f.seq, f.timeMs, f.moveX, f.moveY, f.facing * 57.2957795f, f.trigL, f.trigR, f.buttons, f.flags,
             local.padSlot, local.kbValid ? 1 : 0);
        m_calLastFrame = f;
    }

    if (m_source == Source::Echo) {
        m_echo.Send(std::move(packet));
        ++m_packetsSent;
        return;
    }
    if (m_source == Source::Network) {
        net::ITransport *t = net::FindSlotTransport(net::kSessionSlot);
        if (t && t->GetState() == net::TransportState::Connected &&
            t->Send(net::kAllPeers, net::kChannelUnreliable, false, std::move(packet)))
            ++m_packetsSent;
    }
}

double InputModule::ArrivalNow() const {
    if (m_inTick)
        return m_tickNow;
    return m_clock ? m_clock() : NowMs();
}

void InputModule::AcceptPacket(const uint8_t *data, size_t size, bool echo) {
    Packet p;
    std::string error;
    if (!DecodePacket(data, size, p, &error)) {
        if (++m_badPackets <= 3)
            Logf("[input] rejected input packet (%zu bytes, version byte %d, ours %d): %s", size,
                 size > 1 ? data[1] : -1, kWireVersion, error.c_str());
        return;
    }
    ++m_packetsReceived;
    // Echo mode: our own frames come back and play the first remote (the puppet).
    Remote *r = nullptr;
    if (echo) {
        r = FirstRemote();
    } else {
        auto it = m_remotes.find(p.playerId);
        r = it == m_remotes.end() ? nullptr : &it->second;
    }
    if (!r) {
        if (++m_unknownPlayer <= 3 || m_unknownPlayer % 10000 == 0)
            Logf("[input] input packet of player %u, which has no puppet here (%llu so far): dropped", p.playerId,
                 static_cast<unsigned long long>(m_unknownPlayer));
        return;
    }
    ++r->packetsReceived;
    if (!m_inject || !r->inject) {
        ++r->notInjecting; // frames that nobody will play are dropped (no stale backlog)
        return;
    }
    const double arrival = ArrivalNow();
    for (int k = p.count - 1; k >= 0; --k) // oldest first
        r->jitter.Push(p.frames[k], arrival);
}

void InputModule::OnRawPacket(int slot, uint32_t peer, const uint8_t *data, size_t size) {
    (void)peer;
    if (slot != net::kSessionSlot || m_source != Source::Network)
        return;
    AcceptPacket(data, size, false);
}

void InputModule::Receive(double nowMs) {
    (void)nowMs;
    if (m_source == Source::Network) {
        // Every slot: the session's raw packets arrive in OnRawPacket; a slot
        // that hosts relays guests' packets to each other here (decision 12).
        net::PumpAllSlots();
    } else if (m_source == Source::Echo && m_echo.Running()) {
        std::vector<std::vector<uint8_t>> released;
        m_echo.Poll(GetTickCount64(), released);
        if (m_inject)
            for (auto &pkt : released)
                AcceptPacket(pkt.data(), pkt.size(), true);
    }
}

void InputModule::Inject(GamePadStateLayout &state, const LocalInput *local, double nowMs) {
    bool first = true;
    for (auto &[id, r] : m_remotes) {
        const bool isFirst = first;
        first = false;
        r.lastInjectedValid = false;
        if (!r.inject || r.slot < 0 || r.slot >= kPadSlots)
            continue;
        if (local && local->padSlot == r.slot) {
            if (!r.warnedClash) {
                Logf("[input] NOT injecting player %u: the local player's gamepad uses slot %d, which is its virtual "
                     "slot",
                     id, r.slot);
                r.warnedClash = true;
            }
            continue;
        }
        Frame f;
        if (m_source == Source::Demo) {
            if (!isFirst)
                continue;
            if (m_demoStartMs < 0)
                m_demoStartMs = nowMs;
            bool changed = false;
            f = m_demo.Generate((nowMs - m_demoStartMs) / 1000.0, changed);
            if (changed)
                Logf("[demo] cycle %u phase %d '%s' starts at t=%.3f s (slot %d)", m_demo.Cycle(), m_demo.PhaseIndex(),
                     m_demo.PhaseName(), (nowMs - m_demoStartMs) / 1000.0, r.slot);
        } else {
            const bool popped = r.jitter.Pop(nowMs, f);
            const auto &js = r.jitter.Stats();
            if (js.bursts != r.loggedBursts) {
                r.loggedBursts = js.bursts;
                Logf("[input] player %u: frames due more than 0.5 s ago (our game loop was paused?): jumped to the "
                     "newest input seq %u, %llu stale frames skipped so far, their presses not replayed",
                     id, popped ? f.seq : 0u, static_cast<unsigned long long>(js.stale));
            }
            if (!popped)
                continue; // nothing due yet: leave the slot as the engine cleared it
        }
        f.buttons &= ~ButtonBit(PadStart); // 0.4.1: a puppet never opens the pause menu here
        InjectIntoSlot(state, r.slot, f, m_axes);
        if (m_tapLog && f.buttons != r.loggedButtons) {
            Logf("[taps] player %u: injected buttons 0x%08x -> 0x%08x at %.1f ms (frame seq %u, sender time %u)", id,
                 r.loggedButtons, f.buttons, nowMs, f.seq, f.timeMs);
            r.loggedButtons = f.buttons;
        }
        ++r.injected;
        ++m_injected;
        r.lastInjected = f;
        r.lastInjectedValid = true;
    }
}

void InputModule::CalibrationLog(const GamePadStateLayout &state) {
    const Button *cur = state.mCurrent[0];
    if (!m_calHasSnapshot) {
        std::memcpy(m_calSnapshot, cur, sizeof(m_calSnapshot));
        m_calHasSnapshot = true;
        Logf("[calib] slot 0 snapshot taken; pressed count %d", state.mCurrentPressedButtonCount[0]);
        return;
    }
    for (int id = 0; id < kButtonsPerSlot; ++id) {
        const Button &a = m_calSnapshot[id];
        const Button &b = cur[id];
        const bool stateChanged = a.mState != b.mState;
        const bool valueChanged = std::fabs(a.mValue - b.mValue) > (id < kFirstButtonId ? kCalAxisDelta : 0.0f);
        if (!stateChanged && !valueChanged)
            continue;
        Logf("[calib] slot0 id=%d (%s) state %d->%d value %.4f->%.4f pressedCount=%d", id, ButtonName(id),
             a.mState ? 1 : 0, b.mState ? 1 : 0, a.mValue, b.mValue, state.mCurrentPressedButtonCount[0]);
        m_calSnapshot[id] = b;
    }
}

void InputModule::NoteFrameTime(double nowMs) {
    if (m_lastTickMs >= 0) {
        const double dt = nowMs - m_lastTickMs;
        if (dt >= 0 && dt < 10000)
            m_frameMs.push_back(static_cast<float>(dt));
    }
    m_lastTickMs = nowMs;
    if (m_perfWindowStart < 0)
        m_perfWindowStart = nowMs;
    if (nowMs - m_perfWindowStart < kPeriodicLogMs || m_frameMs.empty())
        return;
    PerfStats p;
    p.frames = m_frameMs.size();
    p.windowMs = nowMs - m_perfWindowStart;
    double sum = 0;
    for (float v : m_frameMs) {
        sum += v;
        p.maxMs = std::max(p.maxMs, static_cast<double>(v));
        p.over20 += v > 20.0f ? 1 : 0;
        p.over33 += v > 33.4f ? 1 : 0;
    }
    p.avgMs = sum / static_cast<double>(m_frameMs.size());
    std::vector<float> sorted = m_frameMs;
    const size_t k = static_cast<size_t>(0.95 * static_cast<double>(sorted.size() - 1));
    std::nth_element(sorted.begin(), sorted.begin() + static_cast<std::ptrdiff_t>(k), sorted.end());
    p.p95Ms = sorted[k];
    m_perf = p;
    m_frameMs.clear();
    m_perfWindowStart = nowMs;
    Logf("[perf] %.1f s: %llu engine frames, frame time avg %.2f ms (%.1f fps), p95 %.2f ms, max %.2f ms, >20 ms %llu, "
         ">33 ms %llu; remote players %zu",
         p.windowMs / 1000.0, static_cast<unsigned long long>(p.frames), p.avgMs, p.avgMs > 0 ? 1000.0 / p.avgMs : 0.0,
         p.p95Ms, p.maxMs, static_cast<unsigned long long>(p.over20), static_cast<unsigned long long>(p.over33),
         m_remotes.size());
}

void InputModule::PeriodicLog(double nowMs) {
    if (m_lastLogMs < 0) {
        m_lastLogMs = nowMs;
        m_lastLogTicks = m_ticks;
        Logf("[input] GamePadState::Update hook active: first call");
        return;
    }
    if (nowMs - m_lastLogMs < kPeriodicLogMs)
        return;
    Logf("[input] GamePadState::Update calls=%llu (+%llu in %.1f s) source=%s capture=%d inject=%d sent=%llu recv=%llu "
         "bad=%llu unknownPlayer=%llu injected=%llu",
         static_cast<unsigned long long>(m_ticks), static_cast<unsigned long long>(m_ticks - m_lastLogTicks),
         (nowMs - m_lastLogMs) / 1000.0, ToString(m_source), m_capture ? 1 : 0, m_inject ? 1 : 0,
         static_cast<unsigned long long>(m_packetsSent), static_cast<unsigned long long>(m_packetsReceived),
         static_cast<unsigned long long>(m_badPackets), static_cast<unsigned long long>(m_unknownPlayer),
         static_cast<unsigned long long>(m_injected));
    for (const auto &[id, r] : m_remotes) {
        const auto &j = r.jitter.Stats();
        Logf("[input]   player %u slot %d inject=%d packets=%llu (not injecting %llu) injected=%llu frames{played=%llu "
             "merged=%llu held=%llu lost=%llu stale=%llu dup=%llu late=%llu depth=%zu} presses %llu taps injected %llu "
             "deferred %llu; offset %.1f ms delay %.0f ms; lastSeq %u",
             id, r.slot, r.inject ? 1 : 0, static_cast<unsigned long long>(r.packetsReceived),
             static_cast<unsigned long long>(r.notInjecting), static_cast<unsigned long long>(r.injected),
             static_cast<unsigned long long>(j.played), static_cast<unsigned long long>(j.merged),
             static_cast<unsigned long long>(j.held), static_cast<unsigned long long>(j.lost),
             static_cast<unsigned long long>(j.stale), static_cast<unsigned long long>(j.duplicates),
             static_cast<unsigned long long>(j.late), j.depth, static_cast<unsigned long long>(j.pressEdges),
             static_cast<unsigned long long>(j.taps), static_cast<unsigned long long>(j.deferred), j.offsetMs,
             j.delayMs, j.lastPlayedSeq);
    }
    m_lastLogMs = nowMs;
    m_lastLogTicks = m_ticks;
}

void InputModule::Tick(GamePadStateLayout *state, const LocalInput *local, double nowMs) {
    ++m_ticks;
    m_inTick = true;
    m_tickNow = nowMs;
    NoteFrameTime(nowMs);
    PeriodicLog(nowMs);
    if (state) {
        if (m_calibrate)
            CalibrationLog(*state);
        if (m_capture && local)
            Capture(*state, *local, nowMs);
        Receive(nowMs);
        if (m_inject)
            Inject(*state, local, nowMs);
        else
            for (auto &[id, r] : m_remotes)
                r.lastInjectedValid = false;
    }
    m_inTick = false;
}

InputStats InputModule::GetStats() const {
    InputStats s;
    s.source = m_source;
    s.capture = m_capture;
    s.inject = m_inject;
    s.calibrate = m_calibrate;
    s.slot = m_slot;
    s.localPlayerId = m_localPlayerId;
    s.ticks = m_ticks;
    s.framesCaptured = m_seq;
    s.packetsSent = m_packetsSent;
    s.packetsReceived = m_packetsReceived;
    s.badPackets = m_badPackets;
    s.unknownPlayer = m_unknownPlayer;
    s.injected = m_injected;
    s.echoConnected = m_echo.Connected();
    s.echoDropped = m_echo.DroppedArtificially();
    s.demoPhase = m_demo.PhaseName();
    for (const auto &[id, r] : m_remotes) {
        RemoteStats rs;
        rs.playerId = id;
        rs.slot = r.slot;
        rs.inject = r.inject;
        rs.packetsReceived = r.packetsReceived;
        rs.notInjecting = r.notInjecting;
        rs.injected = r.injected;
        rs.jitter = r.jitter.Stats();
        s.remotes.push_back(rs);
    }
    s.perf = m_perf;
    return s;
}

void InputModule::Shutdown() {
    m_capture = m_inject = false;
    m_echo.Stop();
}

void InputModule::ResetForTest() {
    Shutdown();
    m_source = Source::Network;
    m_calibrate = false;
    m_slot = kDefaultVirtualSlot;
    m_remotes.clear();
    m_delayMs = 34.0;
    m_demo = DemoDriver{};
    m_demoStartMs = -1;
    m_historyCount = 0;
    m_hasPrevInput = false;
    m_seq = 0;
    m_localPlayerId = 0;
    m_ticks = m_packetsSent = m_packetsReceived = m_badPackets = m_unknownPlayer = m_injected = 0;
    m_lastLogMs = -1;
    m_lastLogTicks = 0;
    m_lastTickMs = -1;
    m_frameMs.clear();
    m_perfWindowStart = -1;
    m_perf = {};
    m_droppedButtons = 0;
    m_facingFromGoal = true;
    m_localNeutral = false;
    m_releaseGuardArmed = false;
    m_releaseGuard = 0;
    m_clock = nullptr;
}

} // namespace ho::input
