// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// M2 stage 1 (DESIGN.md 6.1 decision 21): a guest cannot leave the host's map by
// itself. The pause menu's "Give Up" is engine code (sgg::PauseScreen::
// GiveUpToMainMenu: confirm dialog, then SaveValidCheckpoint and back to the main
// menu), not Lua, so it is gated natively: while Lua has the gate on, the call is
// skipped and counted; Lua shows the on-screen text. HadesOnline.dll only.
#pragma once

#include <cstdint>

namespace ho::app {

bool InstallGiveUpGate(uint64_t (*resolve)(const char *));
void SetGiveUpGate(bool on);
bool GiveUpGate();
// Number of blocked Give Up presses since the process started.
uint32_t GiveUpBlocked();

} // namespace ho::app
