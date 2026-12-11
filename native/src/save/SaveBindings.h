// Hades Online - MIT License, Copyright (c) Hades Online contributors
#pragma once

struct lua_State;

namespace ho::save {

// Registers the OnlineSave* / OnlineGuest* functions (called by lua::Register).
void RegisterSaveFunctions(lua_State *L);

} // namespace ho::save
