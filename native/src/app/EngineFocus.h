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

} // namespace ho::app::engine
