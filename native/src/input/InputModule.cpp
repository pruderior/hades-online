// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "input/InputModule.h"

#include <cmath>
#include <cstring>

#include "Log.h"
#include "net/Slots.h"

namespace ho::input {

namespace {
constexpr uint64_t kPeriodicLogMs = 5000;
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
    Logf("[input] frame source for the virtual slot: %s", ToString(s));
}

void InputModule::Enable(bool capture, bool inject) {
    if (capture != m_capture || inject != m_inject)
        Logf("[input] capture %s, inject %s (source %s, slot %d)", capture ? "on" : "off", inject ? "on" : "off",
             ToString(m_source), m_slot);
    if (inject && !m_inject) {
        m_jitter.Reset();
        m_loggedBursts = m_jitter.Stats().bursts;
        m_demoStartMs = 0;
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
        Logf("[input] virtual slot %d -> %d", m_slot, slot);
    m_slot = slot;
    return true;
}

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
    // Never read our own injection back (a local pad on slot V is refused anyway).
    if (local.padSlot >= 0 && local.padSlot < kPadSlots && local.padSlot != m_slot)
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
    f.buttons &= ~m_droppedButtons;
    if (m_localNeutral) {
        // Window in the background (decision 11 rule 3): nothing of what the
        // player types or clicks in other programs reaches the peer.
        const Frame neutral;
        f.moveX = neutral.moveX;
        f.moveY = neutral.moveY;
        f.trigL = neutral.trigL;
        f.trigR = neutral.trigR;
        f.buttons = 0;
        f.flags = 0;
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
    // M1 in-run: without this pairing the puppet's instant casts used the
    // facing from before the click (27 deg instead of 119).
    Frame out = m_hasPrevInput ? m_prevInput : Frame{};
    out.facing = current.facing;
    out.flags = static_cast<uint8_t>((out.flags & ~kFlagFacing) | (current.flags & kFlagFacing));
    m_prevInput = current;
    m_hasPrevInput = true;
    return out;
}

void InputModule::Capture(GamePadStateLayout &state, const LocalInput &local, uint64_t nowMs) {
    (void)nowMs;
    Frame f = PairWithFacing(BuildLocalFrame(state, local));
    f.seq = ++m_seq;
    for (int i = kRedundancy - 1; i > 0; --i)
        m_history[i] = m_history[i - 1];
    m_history[0] = f;
    if (m_historyCount < kRedundancy)
        ++m_historyCount;
    auto packet = EncodePacket(m_localPlayerId, m_history, m_historyCount);

    if (m_calibrate && (f.buttons != m_calLastFrame.buttons || std::fabs(f.moveX - m_calLastFrame.moveX) > kCalAxisDelta ||
                        std::fabs(f.moveY - m_calLastFrame.moveY) > kCalAxisDelta ||
                        std::fabs(f.facing - m_calLastFrame.facing) > 0.05f || f.flags != m_calLastFrame.flags)) {
        Logf("[calib] synthesized frame seq=%u move=(%.3f,%.3f) facing=%.1f trig=(%.2f,%.2f) buttons=0x%08x "
             "flags=0x%02x padSlot=%d kb=%d",
             f.seq, f.moveX, f.moveY, f.facing * 57.2957795f, f.trigL, f.trigR, f.buttons, f.flags, local.padSlot,
             local.kbValid ? 1 : 0);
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

void InputModule::AcceptPacket(const uint8_t *data, size_t size) {
    Packet p;
    std::string error;
    if (!DecodePacket(data, size, p, &error)) {
        if (++m_badPackets <= 3)
            Logf("[input] rejected input packet (%zu bytes, version byte %d, ours %d): %s", size,
                 size > 1 ? data[1] : -1, kWireVersion, error.c_str());
        return;
    }
    ++m_packetsReceived;
    for (int k = p.count - 1; k >= 0; --k) // oldest first
        m_jitter.Push(p.frames[k]);
}

void InputModule::OnRawPacket(int slot, uint32_t peer, const uint8_t *data, size_t size) {
    (void)peer;
    if (slot != net::kSessionSlot || m_source != Source::Network || !m_inject)
        return; // frames that nobody will play are dropped (no stale backlog)
    AcceptPacket(data, size);
}

void InputModule::Receive(uint64_t nowMs) {
    if (m_source == Source::Network) {
        net::PumpSlot(net::kSessionSlot); // raw packets arrive in OnRawPacket
    } else if (m_source == Source::Echo && m_echo.Running()) {
        std::vector<std::vector<uint8_t>> released;
        m_echo.Poll(nowMs, released);
        if (m_inject)
            for (auto &pkt : released)
                AcceptPacket(pkt.data(), pkt.size());
    }
}

void InputModule::Inject(GamePadStateLayout &state, const LocalInput *local, uint64_t nowMs) {
    if (m_slot < 0 || m_slot >= kPadSlots)
        return;
    if (local && local->padSlot == m_slot) {
        if (!m_warnedSlotClash) {
            Logf("[input] NOT injecting: the local player's gamepad uses slot %d, which is the virtual slot", m_slot);
            m_warnedSlotClash = true;
        }
        return;
    }
    Frame f;
    if (m_source == Source::Demo) {
        if (m_demoStartMs == 0)
            m_demoStartMs = nowMs;
        bool changed = false;
        f = m_demo.Generate((nowMs - m_demoStartMs) / 1000.0, changed);
        if (changed)
            Logf("[demo] cycle %u phase %d '%s' starts at t=%.3f s (slot %d)", m_demo.Cycle(), m_demo.PhaseIndex(),
                 m_demo.PhaseName(), (nowMs - m_demoStartMs) / 1000.0, m_slot);
    } else {
        const bool popped = m_jitter.Pop(f);
        const auto &js = m_jitter.Stats();
        if (js.bursts != m_loggedBursts) {
            m_loggedBursts = js.bursts;
            Logf("[input] burst of queued input (game loop was paused?): jumped to the newest frame seq %u, %llu stale "
                 "frames discarded so far in %llu burst(s), their buttons not replayed",
                 popped ? f.seq : 0u, static_cast<unsigned long long>(js.burstDropped),
                 static_cast<unsigned long long>(js.bursts));
        }
        if (!popped)
            return; // nothing received yet: leave the slot as the engine cleared it
    }
    InjectIntoSlot(state, m_slot, f, m_axes);
    ++m_injected;
    m_lastInjected = f;
    m_lastInjectedValid = true;
}

void InputModule::CalibrationLog(const GamePadStateLayout &state, uint64_t nowMs) {
    (void)nowMs;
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

void InputModule::PeriodicLog(uint64_t nowMs) {
    if (m_lastLogMs == 0) {
        m_lastLogMs = nowMs;
        m_lastLogTicks = m_ticks;
        Logf("[input] GamePadState::Update hook active: first call");
        return;
    }
    if (nowMs - m_lastLogMs < kPeriodicLogMs)
        return;
    const auto &j = m_jitter.Stats();
    Logf("[input] GamePadState::Update calls=%llu (+%llu in %.1f s) source=%s capture=%d inject=%d slot=%d "
         "sent=%llu recv=%llu bad=%llu injected=%llu jitter{depth=%zu played=%llu held=%llu lost=%llu skipped=%llu "
         "dup=%llu late=%llu lastSeq=%u}",
         static_cast<unsigned long long>(m_ticks), static_cast<unsigned long long>(m_ticks - m_lastLogTicks),
         (nowMs - m_lastLogMs) / 1000.0, ToString(m_source), m_capture ? 1 : 0, m_inject ? 1 : 0, m_slot,
         static_cast<unsigned long long>(m_packetsSent), static_cast<unsigned long long>(m_packetsReceived),
         static_cast<unsigned long long>(m_badPackets), static_cast<unsigned long long>(m_injected), j.depth,
         static_cast<unsigned long long>(j.played), static_cast<unsigned long long>(j.held),
         static_cast<unsigned long long>(j.lost), static_cast<unsigned long long>(j.skipped),
         static_cast<unsigned long long>(j.duplicates), static_cast<unsigned long long>(j.late), j.lastPlayedSeq);
    m_lastLogMs = nowMs;
    m_lastLogTicks = m_ticks;
}

void InputModule::Tick(GamePadStateLayout *state, const LocalInput *local, uint64_t nowMs) {
    ++m_ticks;
    m_lastInjectedValid = false;
    PeriodicLog(nowMs);
    if (!state)
        return;
    if (m_calibrate)
        CalibrationLog(*state, nowMs);
    if (m_capture && local)
        Capture(*state, *local, nowMs);
    Receive(nowMs);
    if (m_inject)
        Inject(*state, local, nowMs);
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
    s.injected = m_injected;
    s.echoConnected = m_echo.Connected();
    s.echoDropped = m_echo.DroppedArtificially();
    s.demoPhase = m_demo.PhaseName();
    s.jitter = m_jitter.Stats();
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
    m_jitter = JitterBuffer{2, 8, 2};
    m_demo = DemoDriver{};
    m_demoStartMs = 0;
    m_historyCount = 0;
    m_hasPrevInput = false;
    m_seq = 0;
    m_ticks = m_packetsSent = m_packetsReceived = m_badPackets = m_injected = 0;
    m_lastLogMs = m_lastLogTicks = 0;
    m_warnedSlotClash = false;
    m_loggedBursts = 0;
    m_droppedButtons = 0;
    m_facingFromGoal = true;
}

} // namespace ho::input
