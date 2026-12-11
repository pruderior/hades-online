// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// M2 (0.6.0 finding): the game's bug reporter (BasecampBugReporter.Native.dll /
// BasecampBugReporter.dll, .NET) ran during room loads of an online session and
// deleted <save folder>\Profile1.v.sav - slot 1's checkpoint marker - while slot 2
// was played (both game instances; stopped by the dev guard before it reached
// the disk). The calls into it are logged with their texts here, and (see
// BugReportGate.cpp) suppressed while an online session or a dev switch is
// active. HadesOnline.dll only.
#pragma once

#include <cstdint>
#include <functional>

namespace ho::app {

// suppress(): true = drop the call (online session / dev guard).
void InstallBugReportGate(uint64_t (*resolve)(const char *), std::function<bool()> suppress);

} // namespace ho::app
