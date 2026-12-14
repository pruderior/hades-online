// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// 0.6.7: a "Multiplayer settings" button in the game's ESC pause menu
// (sgg::PauseScreen, a native engine screen). While the Lua global
// OnlinePauseMenuEnabled is true when the pause screen is built, one button is
// added at the Exit button's row (Exit and the last-save hint move one row down);
// a click closes the pause screen like its Resume button (ExitScreen) and then
// calls the Lua global OnlinePauseMenuSettings() (protected). See
// PauseMenuButton.cpp for the engine objects used and what is borrowed from
// upstream HadesMainMenuAPI. HadesOnline.dll only.
#pragma once

#include <cstdint>

struct lua_State;

namespace ho::menu {

// Returns the game's Lua state if it may be used from the calling thread right
// now (the game thread, state not closed), otherwise nullptr.
using LuaStateGetter = lua_State *(*)();

// Resolves the engine symbols and installs the detour on
// sgg::PauseScreen::PauseScreen. If anything is missing it logs why and leaves
// the pause menu untouched. Call once, on the game thread, after the engine-Lua
// shim is bound.
bool InstallPauseMenuButton(uint64_t (*resolve)(const char *), LuaStateGetter getLuaState);

} // namespace ho::menu
