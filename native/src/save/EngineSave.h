// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Engine side of the save transfer (DESIGN.md 6.1 decision 9; evidence in
// docs/M1-results.md "0.3.0"). Only built into HadesOnline.dll.
//
//  * sgg::ProfileManager::ACTIVE_PROFILE (eastl::string) is the base name of
//    every save the engine writes (SaveCheckpoint: ACTIVE_PROFILE + SaveName,
//    ProfileManager::SaveProfile: ACTIVE_PROFILE.sjson) and of the options file it
//    reads on every load (App::Reset -> LoadDefault(GetActiveProfile())).
//  * sgg::ScriptManager::SetDoLoadName(name) makes GameplayScreen::Update load
//    <name>.sav (LoadAsync + Restore), exactly what the save-slot screen does
//    (RemoteProfileScreen::StartOrContinueGame). LoadAsync needs
//    sgg::ProgressManager::DefaultLoadDevice, which only the save-slot screen
//    sets: we set it to sgg::PlatformService::LocalSaveDevice. Lua then exits
//    the main menu (ExitMenu{Name="MainMenuScreen"}), as the slot screen does.
//  * The guest never goes through MarkAsLastLoaded (dev/SlotGuard.cpp skips it
//    in guest mode), so "activeProfile" keeps naming this PC's own profile.
//  * Detour on SetDoLoadName: the name the HOST's slot screen chose (pick-time send).
#pragma once

#include <cstdint>
#include <string>

namespace ho::save::engine {

// Resolves the symbols, installs the SetDoLoadName detour and connects the
// save/SaveShare.h Engine callbacks. Returns false if anything is missing (then
// the guest cannot load a host's save; the host still works without pick-time send).
bool Install(uint64_t (*resolve)(const char *));

std::string ActiveProfile();
// Sets the engine profile name to the guest copy's ("HadesOnline\\Guest"); used by a guest-only instance (S5).
bool UseGuestProfileName(const std::string &why);
std::string DebugState();

} // namespace ho::save::engine
