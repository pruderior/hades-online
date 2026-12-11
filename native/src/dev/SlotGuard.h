// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Save-file guard (see SlotGuard.cpp). Only built into HadesOnline.dll.
//  * release: guest protection (DESIGN.md 6.1 decision 9) - while this PC plays
//    the host's save as the guest, writes to its own Profile1..4 files and to
//    activeProfile are refused and logged, and MarkAsLastLoaded is skipped;
//  * dev (a dev switch file is present): additionally every save-file operation
//    is logged and a write to a slot-1 file terminates the game.
#pragma once

#include <cstdint>
#include <functional>
#include <string>

namespace ho::dev {

// Installs the file hooks (kernelbase) and the MarkAsLastLoaded hook. Called once
// at start-up; devKill = dev switches present.
bool InstallFileGuard(uint64_t (*resolve)(const char *), bool devKill);
// Engine profile name, for the MarkAsLastLoaded checks (sgg::ProfileManager::ACTIVE_PROFILE).
void SetActiveProfileReader(std::function<std::string()> reader);
// Guest protection on/off.
void SetGuestProtection(bool on);
bool GuestProtection();
// Instance 2+ (app/Instance.h): protection on for the whole process; SetGuestProtection(false) is ignored.
void ForceGuestProtection(const std::string &why);
bool GuestProtectionForced();
// Forced protection: MarkAsLastLoaded (start-up, LoadDefault) calls this instead (instance 2 switches the engine
// profile to the guest copy's name there, so the options file it writes later is HadesOnline\Guest.sjson).
void SetForcedMarkHook(std::function<void(const std::string &active)> hook);
// All 9 file hooks and the MarkAsLastLoaded hook are in place (required before
// this PC may play a host's save).
bool FileGuardInstalled();
uint64_t GuestRefusals();

// Dev: from now on choosing profile slot 1 terminates the game.
void ArmSlotGuard();
// true if the dev guard (kill on slot 1) is active.
bool SlotGuardActive();

} // namespace ho::dev
