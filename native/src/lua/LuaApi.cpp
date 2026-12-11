// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "lua/LuaApi.h"

namespace ho::lua {

Api g_api{};

namespace {
bool gBound = false;
}

std::vector<ApiSlot> ApiSlots() {
    auto s = [](auto &field) { return reinterpret_cast<void **>(&field); };
    return {
        {"lua_gettop", s(g_api.gettop)},
        {"lua_settop", s(g_api.settop)},
        {"lua_absindex", s(g_api.absindex)},
        {"lua_checkstack", s(g_api.checkstack)},
        {"lua_pushvalue", s(g_api.pushvalue)},
        {"lua_remove", s(g_api.remove)},
        {"lua_insert", s(g_api.insert)},
        {"lua_type", s(g_api.type)},
        {"lua_typename", s(g_api.typename_)},
        {"lua_tonumberx", s(g_api.tonumberx)},
        {"lua_toboolean", s(g_api.toboolean)},
        {"lua_tolstring", s(g_api.tolstring)},
        {"lua_rawlen", s(g_api.rawlen)},
        {"lua_touserdata", s(g_api.touserdata)},
        {"lua_pushnil", s(g_api.pushnil)},
        {"lua_pushnumber", s(g_api.pushnumber)},
        {"lua_pushlstring", s(g_api.pushlstring)},
        {"lua_pushstring", s(g_api.pushstring)},
        {"lua_pushboolean", s(g_api.pushboolean)},
        {"lua_pushcclosure", s(g_api.pushcclosure)},
        {"lua_pushlightuserdata", s(g_api.pushlightuserdata)},
        {"lua_createtable", s(g_api.createtable)},
        {"lua_getfield", s(g_api.getfield)},
        {"lua_setfield", s(g_api.setfield)},
        {"lua_rawget", s(g_api.rawget)},
        {"lua_rawset", s(g_api.rawset)},
        {"lua_rawgeti", s(g_api.rawgeti)},
        {"lua_rawseti", s(g_api.rawseti)},
        {"lua_next", s(g_api.next)},
        {"lua_getglobal", s(g_api.getglobal)},
        {"lua_setglobal", s(g_api.setglobal)},
        {"lua_pcallk", s(g_api.pcallk)},
        {"luaL_loadbufferx", s(g_api.loadbufferx)},
    };
}

bool BindApi(SymbolResolver resolve, std::vector<std::string> &missing) {
    missing.clear();
    const Api saved = g_api;
    // Resolve into the global table's slots, then roll back if incomplete.
    for (const auto &slot : ApiSlots()) {
        const uint64_t addr = resolve ? resolve(slot.symbol) : 0;
        if (!addr)
            missing.emplace_back(slot.symbol);
        *slot.slot = reinterpret_cast<void *>(static_cast<uintptr_t>(addr));
    }
    if (!missing.empty()) {
        g_api = saved;
        gBound = false;
        return false;
    }
    gBound = true;
    return true;
}

void BindApi(const Api &api) {
    g_api = api;
    gBound = true;
    for (const auto &slot : ApiSlots())
        if (!*slot.slot)
            gBound = false;
}

bool IsApiBound() { return gBound; }

} // namespace ho::lua
