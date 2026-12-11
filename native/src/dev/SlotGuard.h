// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Dev-only save-slot guard (only installed when a dev switch file is present).
// See SlotGuard.cpp. Only built into HadesOnline.dll.
#pragma once

#include <cstdint>

namespace ho::dev {

bool InstallSlotGuard(uint64_t (*resolve)(const char *));
void ArmSlotGuard();
bool SlotGuardActive();

} // namespace ho::dev
