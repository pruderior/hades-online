// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Remote-input coordinator (DESIGN.md 6.1 decisions 4, 5, 12 and 16).
// Engine-agnostic: the engine layer (EngineInput.cpp) calls Tick() once per
// engine frame right after sgg::GamePadState::Update, with the engine's
// GamePadState and the local player's keyboard/mouse readings. net_selftest
// drives the same code with a fake GamePadState.
//
// Up to 3 remote players (decision 12). Each one Lua registers (SetRemote) has
// its own virtual pad slot, its own time-based jitter buffer (decision 16) and
// its own inject switch; a packet is routed by the player id it carries.
//
// Per tick:
//   1. capture (if enabled): local frame = local pad slot copy, merged with the
//      keyboard/mouse synthesis, stamped with the local clock; seq+1; packet
//      with the last 3 frames goes to the session (the host's relay forwards it
//      to the other guests) or into the echo loop (source Echo);
//   2. calibration log (if enabled): slot 0 changes and the synthesized frame;
//   3. receive: pump every transport slot (raw packets come back through
//      OnRawPacket; the host relays here) or the echo loop;
//   4. inject (if enabled): per remote player, the frames due by the sender's
//      time merged into one (JitterBuffer.h), or the demo driver, into
//      mCurrent[slot] + mCurrentPressedButtonCount[slot]. mStateOverrided is
//      never touched.
#pragma once

#include <cstdint>
#include <functional>
#include <map>
#include <string>
#include <vector>

#include "input/DemoDriver.h"
#include "input/EchoLoop.h"
#include "input/JitterBuffer.h"
#include "input/VirtualPad.h"

namespace ho::input {

enum class Source : uint8_t { Network, Demo, Echo };
const char *ToString(Source s);

constexpr int kMaxRemotes = 3;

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

struct RemoteStats {
    uint8_t playerId = 0;
    int slot = -1;
    bool inject = false;
    uint64_t packetsReceived = 0;
    uint64_t notInjecting = 0; // packets dropped while its injection was off
    uint64_t injected = 0;     // engine frames written into its slot
    JitterStats jitter;
};

struct PerfStats {
    uint64_t frames = 0;     // engine frames (GamePadState::Update calls) in the window
    double windowMs = 0;
    double avgMs = 0, p95Ms = 0, maxMs = 0;
    uint64_t over20 = 0, over33 = 0; // frames longer than 20 / 33 ms
};

struct InputStats {
    Source source = Source::Network;
    bool capture = false, inject = false, calibrate = false;
    int slot = kDefaultVirtualSlot; // default virtual slot (offline test)
    uint8_t localPlayerId = 0;
    uint64_t ticks = 0;          // GamePadState::Update calls seen
    uint64_t framesCaptured = 0; // == last sent seq
    uint64_t packetsSent = 0;
    uint64_t packetsReceived = 0;
    uint64_t badPackets = 0;
    uint64_t unknownPlayer = 0; // packets of a player id with no registered remote
    uint64_t injected = 0;
    bool echoConnected = false;
    uint64_t echoDropped = 0;
    const char *demoPhase = "none";
    std::vector<RemoteStats> remotes;
    PerfStats perf; // the last complete 5 s window
};

class InputModule {
  public:
    static InputModule &Instance();

    // Selected once from the switch files (demo.flag / echo.flag) at startup.
    void SetSource(Source s, const EchoOptions &echo = {});
    Source GetSource() const { return m_source; }

    // Master switches: capture this PC's input; inject remote frames at all.
    void Enable(bool capture, bool inject);
    // Default virtual slot (config Input.VirtualSlot), used by Lua to pick slots.
    bool SetSlot(int slot); // 0..3; false if out of range
    void SetAxisConfig(const AxisConfig &cfg) { m_axes = cfg; }
    const AxisConfig &GetAxisConfig() const { return m_axes; }
    void SetCalibrate(bool on);
    void SetLocalPlayerId(uint8_t id) { m_localPlayerId = id; }
    uint8_t LocalPlayerId() const { return m_localPlayerId; }
    void SetDemoButtons(const DemoButtons &b) { m_demo.SetButtons(b); }
    // Playout delay of the jitter buffers (decision 16), milliseconds.
    void SetJitterDelayMs(double ms);
    double JitterDelayMs() const { return m_delayMs; }

    // ---- remote players (decision 12)
    // Registers (or moves) a remote player's virtual pad slot 0..3. A new remote
    // starts with injection off. false if the id/slot is invalid, the slot is
    // used by another remote, or kMaxRemotes are registered.
    bool SetRemote(uint8_t playerId, int slot, std::string *error = nullptr);
    void RemoveRemote(uint8_t playerId);
    // Turning injection on restarts that player's jitter buffer (no old input is replayed).
    void SetRemoteInject(uint8_t playerId, bool on);
    bool IsVirtualSlot(int slot) const;
    std::vector<uint8_t> RemoteIds() const;
    int RemoteSlot(uint8_t playerId) const;
    // The frame injected for that player by the last Tick (false if none).
    bool LastInjected(uint8_t playerId, Frame &out) const;
    // 0.4.1 (HeroFire): the time on this clock (input/Clock.h) at which a frame of
    // that player with sender time senderMs is played; false if unknown.
    bool ExpectedLocalMs(uint8_t playerId, uint32_t senderMs, double &out) const;

    // Buttons never sent to the peers (the lock-on control: the owner's facing
    // already contains its effect; on the puppet it would lock onto this PC's
    // enemies and turn it away from the owner's facing).
    void SetDroppedButtons(uint32_t mask) { m_droppedButtons = mask; }
    // DESIGN.md 6.1 decision 11 rule 3: while the game runs with its window in
    // the background, the frames sent to the peer carry no buttons and centred
    // sticks (only the facing), whatever the engine reports.
    void SetLocalNeutral(bool on) { m_localNeutral = on; }
    bool LocalNeutral() const { return m_localNeutral; }
    // Which angle of the local hero is sent as the facing (read by the engine
    // layer): the goal angle (default) or the current direction vector.
    void SetFacingFromGoal(bool goal);
    bool FacingFromGoal() const { return m_facingFromGoal; }
    // Dev (diag/loopback): one log line per change of the buttons injected for a remote player.
    void SetTapLog(bool on) { m_tapLog = on; }

    bool WantsLocalInput() const { return m_capture || m_calibrate; }

    // nowMs: input/Clock.h NowMs() (the engine layer) or a test clock.
    void Tick(GamePadStateLayout *state, const LocalInput *local, double nowMs);
    void OnRawPacket(int slot, uint32_t peer, const uint8_t *data, size_t size);

    InputStats GetStats() const;
    // Builds the local frame (exposed for tests).
    Frame BuildLocalFrame(const GamePadStateLayout &state, const LocalInput &local) const;
    // Frame to send this tick: the PREVIOUS tick's input with this tick's
    // facing (the facing that input produced). Exposed for tests.
    Frame PairWithFacing(const Frame &current);
    // Test hook: clock used for the arrival time of packets that come in
    // outside Tick (default input/Clock.h NowMs).
    void SetClockForTest(std::function<double()> clock) { m_clock = std::move(clock); }
    void Shutdown();
    void ResetForTest();

  private:
    struct Remote {
        uint8_t playerId = 0;
        int slot = -1;
        bool inject = false;
        JitterBuffer jitter;
        uint64_t packetsReceived = 0, notInjecting = 0, injected = 0;
        uint64_t loggedBursts = 0, loggedLost = 0;
        bool warnedClash = false;
        Frame lastInjected{};
        uint32_t loggedButtons = 0;
        bool lastInjectedValid = false;
    };

    void Capture(GamePadStateLayout &state, const LocalInput &local, double nowMs);
    void Receive(double nowMs);
    void Inject(GamePadStateLayout &state, const LocalInput *local, double nowMs);
    void CalibrationLog(const GamePadStateLayout &state);
    void PeriodicLog(double nowMs);
    void NoteFrameTime(double nowMs);
    void AcceptPacket(const uint8_t *data, size_t size, bool echo);
    Remote *FirstRemote();
    double ArrivalNow() const;

    Source m_source = Source::Network;
    EchoOptions m_echoOptions;
    EchoLoop m_echo;
    bool m_capture = false, m_inject = false, m_calibrate = false;
    int m_slot = kDefaultVirtualSlot;
    uint8_t m_localPlayerId = 0;
    AxisConfig m_axes;
    uint32_t m_droppedButtons = 0;
    bool m_localNeutral = false;
    mutable bool m_releaseGuardArmed = false; // a neutral spell ended: latch the buttons still held
    mutable uint32_t m_releaseGuard = 0;      // buttons held since then (not sent until released)
    bool m_facingFromGoal = true;
    bool m_tapLog = false;
    double m_delayMs = 34.0;
    std::map<uint8_t, Remote> m_remotes;
    DemoDriver m_demo;
    double m_demoStartMs = -1;

    Frame m_prevInput{}; // last tick's local input (sent with this tick's facing)
    bool m_hasPrevInput = false;
    Frame m_history[kRedundancy]{}; // newest first
    int m_historyCount = 0;
    uint32_t m_seq = 0;

    bool m_inTick = false;
    double m_tickNow = 0;
    std::function<double()> m_clock;

    // stats
    uint64_t m_ticks = 0, m_packetsSent = 0, m_packetsReceived = 0, m_badPackets = 0, m_unknownPlayer = 0,
             m_injected = 0;
    double m_lastLogMs = -1;
    uint64_t m_lastLogTicks = 0;
    // frame times (performance, 0.4.0)
    double m_lastTickMs = -1;
    std::vector<float> m_frameMs;
    double m_perfWindowStart = -1;
    PerfStats m_perf;

    // calibration
    Button m_calSnapshot[kButtonsPerSlot]{};
    Frame m_calLastFrame{};
    bool m_calHasSnapshot = false;
};

} // namespace ho::input
