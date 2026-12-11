// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "input/DemoDriver.h"

#include <cmath>

namespace ho::input {

const DemoPhase DemoDriver::kPhases[kPhaseCount] = {
    {"idle", 3.0},         // nothing pressed: puppet must stand still
    {"walk-up", 2.0},      // left stick straight up (canonical +Y): tells the Y sign
    {"walk-circle", 6.0},  // left stick rotates counter-clockwise, one turn per 3 s
    {"dash", 3.0},         // Rush tapped every 0.75 s while walking right
    {"attack", 3.0},       // Attack tapped every 0.5 s
    {"special", 3.0},      // Special tapped every 1.0 s
    {"cast", 4.0},         // Cast tapped twice (1.0 s and 2.5 s into the phase)
};

double DemoDriver::CycleSeconds() {
    double s = 0;
    for (const auto &p : kPhases)
        s += p.seconds;
    return s;
}

namespace {
// true while a tap of `len` seconds every `period` seconds is held
bool Tap(double t, double period, double len) { return std::fmod(t, period) < len; }
constexpr double kPi = 3.14159265358979323846;
} // namespace

Frame DemoDriver::Generate(double tSec, bool &phaseChanged) {
    const double cycle = CycleSeconds();
    if (tSec < 0)
        tSec = 0;
    const uint32_t cycleIndex = static_cast<uint32_t>(tSec / cycle);
    double t = std::fmod(tSec, cycle);
    int phase = 0;
    while (phase < kPhaseCount - 1 && t >= kPhases[phase].seconds) {
        t -= kPhases[phase].seconds;
        ++phase;
    }
    phaseChanged = phase != m_phase || cycleIndex != m_cycle;
    m_phase = phase;
    m_cycle = cycleIndex;

    Frame f;
    f.seq = ++m_seq;
    f.flags = kFlagDemo;
    switch (phase) {
    case 1: // walk-up
        f.moveY = 1.0f;
        break;
    case 2: { // walk-circle
        const double a = 2.0 * kPi * t / 3.0;
        f.moveX = static_cast<float>(std::cos(a));
        f.moveY = static_cast<float>(std::sin(a));
        break;
    }
    case 3: // dash
        f.moveX = 1.0f;
        if (Tap(t, 0.75, 0.1))
            f.buttons |= ButtonBit(m_buttons.rush);
        break;
    case 4: // attack
        if (Tap(t, 0.5, 0.1))
            f.buttons |= ButtonBit(m_buttons.attack);
        break;
    case 5: // special
        if (Tap(t, 1.0, 0.1))
            f.buttons |= ButtonBit(m_buttons.special);
        break;
    case 6: // cast
        if ((t >= 1.0 && t < 1.1) || (t >= 2.5 && t < 2.6))
            f.buttons |= ButtonBit(m_buttons.cast);
        break;
    default:
        break;
    }
    // Right stick stays centred: gamepad players aim with the facing direction.
    return f;
}

} // namespace ho::input
