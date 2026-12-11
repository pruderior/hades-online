// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Engine side of the input module: the Detours hook on
// sgg::GamePadState::Update (resolved by symbol name, works for EngineWin64s.dll
// and EngineWin64sv.dll), plus reading the local player's keyboard/mouse state
// through engine functions. Only built into HadesOnline.dll.
#pragma once

#include <cstdint>

namespace ho::input::engine {

using SymbolResolver = uint64_t (*)(const char *name);

// Resolves the symbols and installs the detour. Must run on the game thread.
// Returns false (and logs why) if the hook cannot be installed; the rest of the
// mod keeps working without remote input then.
bool Install(SymbolResolver resolve, uintptr_t playerManagerInstanceFn);
bool IsInstalled();
void Uninstall();

// Called once per engine frame from the hook, before the input tick (game
// thread, outside any Lua call made by the engine's script update).
using FrameCallback = void (*)();
void SetFrameCallback(FrameCallback cb);

} // namespace ho::input::engine
