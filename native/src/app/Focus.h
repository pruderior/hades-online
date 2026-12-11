// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Background running while an online session exists (DESIGN.md 6.1 decision
// 11, rule 3). Pure state shared by the engine hook (app/EngineFocus.cpp, in
// HadesOnline.dll), the input hook and the Lua bindings; no engine access here,
// so net_selftest can test it.
//
// What the shipped game does on focus loss (EngineWin64s.dll, static analysis,
// docs/M1-results.md "0.3.1"): WinSubProc handles WM_ACTIVATE(WA_INACTIVE) by
// logging "Window Inactive" and clearing sgg::App +0x18 (window active); with
// sgg::ConfigOptions::RequireFocusToUpdate (default true)
//   * sgg::ScreenManager::Update returns early: no game update, no Lua update();
//   * sgg::App::Update pauses all FMOD event instances (resumed on activation);
//   * sgg::RenderCommands::Run draws nothing;
// and WM_KILLFOCUS minimises a full-screen window. While a session exists the
// hook lets ScreenManager::Update run (RequireFocusToUpdate is lowered for the
// duration of that one call only), so audio pause and rendering behave as
// shipped apart from frames drawn while the flag is lowered.
#pragma once

#include <cstdint>
#include <functional>
#include <string>

namespace ho::app {

// Lua (Online.lua): on while the session is Connected (also while the peer is
// stalled, and in the offline test), off otherwise.
void SetSessionActive(bool on, const std::string &why);
bool SessionActive();

// -1 = unknown (hook not installed), 0 = the game window is not the active
// window, 1 = active. Read from the engine by app/EngineFocus.cpp.
void SetWindowActiveReader(std::function<int()> reader);
int WindowActive();

// True while the game keeps simulating in the background: a session exists and
// the window is known to be inactive. Local input is neutral then.
bool RunInBackground();

// Called by the engine hook once per ScreenManager::Update: logs every change of
// (window active, session) and counts the frames simulated in the background.
void NoteFrame(int windowActive, bool ranInBackground, uint64_t nowMs);

struct FocusStats {
    bool session = false;
    bool hooked = false;
    int window = -1;
    uint64_t backgroundFrames = 0;  // ScreenManager::Update calls run although the window was inactive
    uint64_t backgroundSpells = 0;  // how often the window went inactive during a session
    uint64_t pausedSpells = 0;      // ... without a session (the game paused as shipped)
    uint64_t neutralFrames = 0;     // input frames sent neutral because the window was inactive
};
FocusStats GetStats();
void SetHooked(bool hooked);
void CountNeutralFrame();

void ResetForTest();

} // namespace ho::app
