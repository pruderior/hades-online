// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Dev only (loopback.flag, deploy.ps1 -Loopback ... -LoopbackPeers N): input
// streams of in-process fake players. Each fake player has its own thread that
// produces virtual pad frames at its own frame rate (e.g. 60, 90 or 144 Hz),
// stamps them with the sender clock exactly like a real game (Frame::timeMs,
// decision 16), and sends them as raw input packets (3x redundancy) on the
// transport slot of its in-process session - to the host, which relays them,
// or, for the fake host, to its guests. So the game under test receives
// several players' input at frame rates other than its own, through the real
// transport, relay and jitter buffers.
//
// Patterns (move vector, canonical y up): circle (period), line (left/right
// every half period), eight (figure eight), still. Taps: every tapEveryMs the
// tap button is pressed for tapHoldMs (0 = exactly ONE frame of the sender: a
// one-frame tap at 144 Hz lasts 6.9 ms; otherwise every frame whose time is
// less than tapHoldMs after the press frame). The facing follows the movement
// (and stays when standing). "dead" sends neutral frames (no movement, no
// buttons).
#pragma once

#include <cstdint>
#include <string>
#include <utility>
#include <vector>

namespace ho::input {

struct FakePeerConfig {
    int slot = 2;          // transport slot of the fake player's session
    uint8_t playerId = 2;  // network player id it sends as
    double hz = 60;        // sender frame rate
    std::string pattern = "circle";
    double periodMs = 6000;
    double phase = 0;      // 0..1 of the period
    double stick = 1.0;    // stick deflection of the movement (0..1)
    double tapEveryMs = 0; // 0 = no taps
    double tapHoldMs = 0;  // 0 = one sender frame
    int tapButton = 52;    // GamepadButtonId (52 = X = Attack2 = attack, M1 calibration)
};

struct FakePeerStats {
    uint8_t playerId = 0;
    int slot = 0;
    double hz = 0;
    uint64_t frames = 0;  // frames produced
    uint64_t packets = 0; // packets the transport accepted
    uint64_t taps = 0;    // taps produced while alive
    std::vector<std::pair<uint64_t, double>> recentTaps; // 0.4.1: the last 32 presses: { tap number, sender time ms }
    bool dead = false;
    bool running = false;
};

// Starts (or restarts) the fake player's stream.
bool StartFakePeer(const FakePeerConfig &cfg, std::string &error);
void StopFakePeer(uint8_t playerId);
void StopAllFakePeers();
void SetFakePeerDead(uint8_t playerId, bool dead);
std::vector<FakePeerStats> GetFakePeerStats();

} // namespace ho::input
