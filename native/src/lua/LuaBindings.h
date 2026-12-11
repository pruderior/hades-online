// Hades Online - MIT License, Copyright (c) Hades Online contributors
#pragma once

#include <filesystem>
#include <string>

struct lua_State;

namespace ho::lua {

struct BindingConfig {
    std::filesystem::path modDir; // folder that contains HadesOnline.dll (*.flag switch files live here)
    std::string gameVariant = "unknown";
    std::string gameBuild = "unknown"; // engine DLL file version + size, compared in the session handshake
    bool inputHooked = false;
};

void SetConfig(const BindingConfig &config);
const BindingConfig &GetConfig();
void SetInputHooked(bool hooked);

// true if <modDir>\<name>.flag exists; content = its first 4 KiB.
bool ReadFlag(const std::string &name, std::string &content);

// Registers the Online* global functions. Must run on the thread that owns L
// (the game thread) and only after the Lua shim is bound (lua/LuaApi.h).
// Can be called again after the game recreates its state.
void Register(lua_State *L);

// Removes a key of the native stash (OnlineStash), e.g. when native code ends a
// session that Lua would otherwise restore in the next Lua state.
void Unstash(const std::string &key);
bool HasStash(const std::string &key);

// Closes every transport and stops input capture (mod stop / process exit).
void Shutdown();

// Test helper: forget per-process state (self-test claim, stash).
void ResetForTest();

} // namespace ho::lua
