// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Demo driver (DESIGN.md 6.1 decision 5): a scripted virtual pad that walks a
// circle, dashes, attacks, uses the special and casts, in a 24 s loop. It feeds
// the puppet's virtual slot directly (no network) so a human can watch the
// puppet and read the log to calibrate stick range, direction and buttons.
// Every phase change is reported with its time so log and video can be matched.
#pragma once

#include <cstdint>
#include <string>

#include "input/VirtualPad.h"

namespace ho::input {

// GamepadButtonIds of the game controls. The engine layer fills these from
// sgg::Controls::<Name>.GamepadButton at runtime; the defaults are only used
// when that lookup fails (and are then a guess).
struct DemoButtons {
    int rush = PadA;
    int attack = PadX;
    int special = PadY;
    int cast = PadB;
};

struct DemoPhase {
    const char *name;
    double seconds;
};

class DemoDriver {
  public:
    static constexpr int kPhaseCount = 7;
    static const DemoPhase kPhases[kPhaseCount];
    static double CycleSeconds();

    void SetButtons(const DemoButtons &b) { m_buttons = b; }
    // tSec: seconds since the demo started. Returns the frame for that time.
    // If the phase changed since the previous call, phaseChanged is set and
    // phaseName/phaseIndex describe the new phase.
    Frame Generate(double tSec, bool &phaseChanged);
    int PhaseIndex() const { return m_phase; }
    const char *PhaseName() const { return m_phase >= 0 ? kPhases[m_phase].name : "none"; }
    uint32_t Cycle() const { return m_cycle; }

  private:
    DemoButtons m_buttons;
    int m_phase = -1;
    uint32_t m_cycle = 0;
    uint32_t m_seq = 0;
};

} // namespace ho::input
