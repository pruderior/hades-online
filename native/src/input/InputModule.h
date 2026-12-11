// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Remote-input coordinator (DESIGN.md 6.1 decisions 4 and 5). Engine-agnostic:
// the engine layer (EngineInput.cpp) calls Tick() once per engine frame right
// after sgg::GamePadState::Update, with the engine's GamePadState and the local
// player's keyboard/mouse readings. net_selftest drives the same code with a
// fake GamePadState.
//
// Per tick:
//   1. capture (if enabled): local frame = local pad slot copy, merged with the
//      keyboard/mouse synthesis; seq+1; packet with the last 3 frames goes to
//      the session peer (source Network) or into the echo loop (source Echo);
//   2. calibration log (if enabled): slot 0 changes and the synthesized frame;
//   3. receive: pump the session transport (raw packets come back through
//      OnRawPacket) or the echo loop, into the jitter buffer;
//   4. inject (if enabled): one frame from the jitter buffer (or the demo driver)
//      into mCurrent[V] + mCurrentPressedButtonCount[V]. mStateOverrided is
//      never touched.
#pragma once

#include <cstdint>
#include <string>

#include "input/DemoDriver.h"
#include "input/EchoLoop.h"
#include "input/JitterBuffer.h"
#include "input/VirtualPad.h"

namespace ho::input {

enum class Source : uint8_t { Network, Demo, Echo };
const char *ToString(Source s);

// Local player's non-pad input, filled by the engine layer (only while capture
// or calibration is on, so the engine is not touched otherwise).
struct LocalInput {
    int padSlot = -1; // physical slot of the local player's gamepad, -1 = none
    bool kbValid = false;
    float kbMoveX = 0, kbMoveY = 0; // canonical, y up
    uint32_t kbButtons = 0;         // GamepadButtonId bits of the controls held on keyboard/mouse
    // Facing of the local hero unit (decision 7), read at the start of the
    // engine frame, i.e. as the engine left it after handling the previous
    // frame's input and aim assist. Radians, 0 = right, pi/2 = up.
    bool facingValid = false;
    float facing = 0;
};

struct InputStats {
    Source source = Source::Network;
    bool capture = false, inject = false, calibrate = false;
    int slot = kDefaultVirtualSlot;
    uint8_t localPlayerId = 0;
    uint64_t ticks = 0;          // GamePadState::Update calls seen
    uint64_t framesCaptured = 0; // == last sent seq
    uint64_t packetsSent = 0;
    uint64_t packetsReceived = 0;
    uint64_t badPackets = 0;
    uint64_t injected = 0;
    bool echoConnected = false;
    uint64_t echoDropped = 0;
    const char *demoPhase = "none";
    JitterStats jitter;
};

class InputModule {
  public:
    static InputModule &Instance();

    // Selected once from the switch files (demo.flag / echo.flag) at startup.
    void SetSource(Source s, const EchoOptions &echo = {});
    Source GetSource() const { return m_source; }

    void Enable(bool capture, bool inject);
    bool SetSlot(int slot); // 0..3; false if out of range
    void SetAxisConfig(const AxisConfig &cfg) { m_axes = cfg; }
    const AxisConfig &GetAxisConfig() const { return m_axes; }
    void SetCalibrate(bool on);
    void SetLocalPlayerId(uint8_t id) { m_localPlayerId = id; }
    void SetDemoButtons(const DemoButtons &b) { m_demo.SetButtons(b); }
    void SetJitterDepth(int target) { m_jitter.SetTargetDepth(target); }
    // Buttons never sent to the peer (the lock-on control: the owner's facing
    // already contains its effect; on the puppet it would lock onto this PC's
    // enemies and turn it away from the owner's facing).
    void SetDroppedButtons(uint32_t mask) { m_droppedButtons = mask; }
    // DESIGN.md 6.1 decision 11 rule 3: while the game runs with its window in
    // the background, the frames sent to the peer carry no buttons and centred
    // sticks (only the facing), whatever the engine reports.
    void SetLocalNeutral(bool on) { m_localNeutral = on; }
    bool LocalNeutral() const { return m_localNeutral; }
    // Which angle of the local hero is sent as the facing (read by the engine
    // layer): the goal angle (default; the direction the engine is turning the
    // hero to, e.g. the mouse direction the moment an attack is clicked) or the
    // current direction vector. See docs/M1-results.md "Facing (decision 7)".
    void SetFacingFromGoal(bool goal);
    bool FacingFromGoal() const { return m_facingFromGoal; }

    bool WantsLocalInput() const { return m_capture || m_calibrate; }

    void Tick(GamePadStateLayout *state, const LocalInput *local, uint64_t nowMs);
    void OnRawPacket(int slot, uint32_t peer, const uint8_t *data, size_t size);

    InputStats GetStats() const;
    // The frame injected by the last Tick (false if none was injected then).
    bool LastInjected(Frame &out) const {
        if (!m_lastInjectedValid)
            return false;
        out = m_lastInjected;
        return true;
    }
    // Builds the local frame (exposed for tests).
    Frame BuildLocalFrame(const GamePadStateLayout &state, const LocalInput &local) const;
    // Frame to send this tick: the PREVIOUS tick's input with this tick's
    // facing (the facing that input produced). Exposed for tests.
    Frame PairWithFacing(const Frame &current);
    void Shutdown();
    void ResetForTest();

  private:
    void Capture(GamePadStateLayout &state, const LocalInput &local, uint64_t nowMs);
    void Receive(uint64_t nowMs);
    void Inject(GamePadStateLayout &state, const LocalInput *local, uint64_t nowMs);
    void CalibrationLog(const GamePadStateLayout &state, uint64_t nowMs);
    void PeriodicLog(uint64_t nowMs);
    void AcceptPacket(const uint8_t *data, size_t size);

    Source m_source = Source::Network;
    EchoOptions m_echoOptions;
    EchoLoop m_echo;
    bool m_capture = false, m_inject = false, m_calibrate = false;
    int m_slot = kDefaultVirtualSlot;
    uint8_t m_localPlayerId = 0;
    AxisConfig m_axes;
    uint32_t m_droppedButtons = 0;
    bool m_localNeutral = false;
    bool m_facingFromGoal = true;
    JitterBuffer m_jitter{2, 8, 2};
    DemoDriver m_demo;
    uint64_t m_demoStartMs = 0;

    Frame m_prevInput{}; // last tick's local input (sent with this tick's facing)
    bool m_hasPrevInput = false;
    Frame m_history[kRedundancy]{}; // newest first
    int m_historyCount = 0;
    uint32_t m_seq = 0;

    // stats
    uint64_t m_ticks = 0, m_packetsSent = 0, m_packetsReceived = 0, m_badPackets = 0, m_injected = 0;
    uint64_t m_lastLogMs = 0, m_lastLogTicks = 0;
    bool m_warnedSlotClash = false;
    uint64_t m_loggedBursts = 0;
    Frame m_lastInjected{};
    bool m_lastInjectedValid = false;

    // calibration
    Button m_calSnapshot[kButtonsPerSlot]{};
    Frame m_calLastFrame{};
    bool m_calHasSnapshot = false;
};

} // namespace ho::input
