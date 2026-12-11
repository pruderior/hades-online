// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Millisecond clock for input frames (DESIGN.md 6.1 decision 16). Input frames
// carry the sender's capture time; GetTickCount64 has a 15.6 ms resolution,
// which is coarser than one frame at 144 Hz, so frames use the performance
// counter. Milliseconds since the first call in this process (any origin is
// fine: the receiver only uses differences and estimates the offset).
#pragma once

#include <windows.h>

#include <cstdint>

namespace ho::input {

inline double NowMs() {
    static const LARGE_INTEGER freq = [] {
        LARGE_INTEGER f;
        QueryPerformanceFrequency(&f);
        return f;
    }();
    static const LARGE_INTEGER origin = [] {
        LARGE_INTEGER c;
        QueryPerformanceCounter(&c);
        return c;
    }();
    LARGE_INTEGER c;
    QueryPerformanceCounter(&c);
    return static_cast<double>(c.QuadPart - origin.QuadPart) * 1000.0 / static_cast<double>(freq.QuadPart);
}

} // namespace ho::input
