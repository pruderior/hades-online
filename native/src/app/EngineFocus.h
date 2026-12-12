// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Engine side of the background running (app/Focus.h): a detour on
// sgg::ScreenManager::Update and the engine's own "window active" flag.
#pragma once

#include <cstdint>

namespace ho::app::engine {

using SymbolResolver = uint64_t(__cdecl *)(const char *);

// Resolves sgg::ScreenManager::Update, sgg::ConfigOptions::RequireFocusToUpdate
// and sgg::App::INSTANCE and installs the detour. False (and the game behaves
// as shipped) if anything is missing.
bool Install(SymbolResolver resolve);

// 0.6.0: back to the main menu from a game (a guest whose host left). The engine's
// sgg::ScreenManager::GoToMainMenu (what the corrupt-save warning uses; the same
// steps as the pause menu's Give Up without its checkpoint save: audio reset, world
// reset, new MainMenuScreen) is called from the ScreenManager::Update detour at the
// start of the next frame, outside any Lua call, and not while a load screen is up.
// Returns false if the engine function was not found.
bool RequestMainMenu(const char *why);
// 0 = nothing pending, 1 = pending, 2 = done (since the last request), -1 = not available.
int MainMenuRequestState();

} // namespace ho::app::engine
