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
// 0.5.0 (DESIGN.md 6.1 decision 20): the session also counts as active while the
// session slot has a transport-level connection (a joiner connecting to a host
// that waits in "Hosting (0 guests)", even before its handshake), so the world
// stopped by the pause menu or a background window wakes up without Lua. The
// probe is read on the game thread; changes are logged.
void SetConnectionProbe(std::function<bool()> probe);
bool LuaSessionActive();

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
    // DESIGN.md 6.1 decision 19 (0.4.1): the pause menu during a session
    bool paused = false;            // the pause menu is open while a session exists (world kept running)
    uint64_t pauseSpells = 0;       // pause menus opened during a session
    uint64_t pauseFrames = 0;       // engine frames run with the pause menu open during a session
    uint64_t pauseResumes = 0;      // times the world was set running again under the pause menu
    uint64_t pauseStopsBlocked = 0; // World::Stop calls skipped under the pause menu (dialogs over it)
    uint64_t pauseShipped = 0;      // pause menus opened without a session (paused as shipped)
};

// Decision 19: what the engine hook must do with the world this frame.
enum class PauseAction {
    None,         // nothing (no pause menu, or the world already runs / is stopped as it should)
    KeepRunning,  // a session exists and the pause menu stopped the world: set it running again
    StopShipped,  // the session ended while the pause menu is open and we had kept the world running:
                  // stop it again (the game pauses as shipped)
};
// Called by the engine hook once per ScreenManager::Update, before it runs.
// pauseScreen: a PauseScreen is on the screen stack; worldRunning: World.mRunning;
// worldLoaded: World.mFrame > 0 (a map is running).
PauseAction NotePauseFrame(bool pauseScreen, bool worldRunning, bool worldLoaded, uint64_t nowMs);
// The pause menu is open while a session exists: local input is neutral, the
// world keeps running, a World::Stop is skipped.
bool PausedInSession();
// World::Stop detour: true = skip this stop (counted).
bool ShouldBlockWorldStop();
FocusStats GetStats();
void SetHooked(bool hooked);
void CountNeutralFrame();

void ResetForTest();

} // namespace ho::app
