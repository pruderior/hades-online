//
// Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for details.
//
// HadesOnline: ported from HadesCoopMod game/src/extensions/LuaFunctionDefs.cpp.
// Changes (function names and results are unchanged):
//  * Lua calls go through the engine-Lua shim (lua/LuaApi.h), never lua52.dll;
//  * no luaL_error: a bad argument or missing engine symbols return
//    `false, "message"` instead of raising (no longjmp across Lua runtimes);
//  * every function refuses to touch the engine if HookTable::Init failed.

#include "pch.h"
#include "LuaFunctionDefs.h"
#include "CoopContext.h"
#include "lua/LuaApi.h"
#include "interface/Gamepad.h"

#include <windows.h>

// HadesOnline: error helper replacing luaL_error
static int CoopFail(lua_State *L, const char *message) {
    lua_pushboolean(L, 0);
    lua_pushstring(L, message);
    return 2;
}

#define COOP_REQUIRE_ENGINE(L)                                                                                         \
    if (!HookTable::Instance().ready)                                                                                  \
    return CoopFail(L, "HadesOnline: coop engine symbols are missing (see HadesOnline.log)")

#define COOP_REQUIRE_NUMBER(L, idx)                                                                                    \
    if (lua_type(L, idx) != LUA_TNUMBER)                                                                               \
    return CoopFail(L, "Argument " #idx " must be a number")

// bool CoopSetPlayerGamepad(number playerIndex, number controllerIndex)
static int CoopSetPlayerGamepad(lua_State *L) {
    COOP_REQUIRE_ENGINE(L);
    COOP_REQUIRE_NUMBER(L, 1);
    COOP_REQUIRE_NUMBER(L, 2);

    size_t playerIndex = static_cast<size_t>(lua_tonumber(L, 1)) - 1;
    // HadesOnline: -1 (keyboard) wraps to 255 exactly like upstream's uint8_t cast
    uint8_t controllerIndex = static_cast<uint8_t>(static_cast<int>(lua_tonumber(L, 2)));

    bool result = CoopContext::GetInstance()->GetPlayerManager().AssignGamepad(playerIndex, controllerIndex);

    lua_pushboolean(L, result);
    return 1;
}

// number CoopGetPlayerGamepad(number playerIndex)
static int CoopGetPlayerGamepad(lua_State *L) {
    COOP_REQUIRE_ENGINE(L);
    COOP_REQUIRE_NUMBER(L, 1);

    size_t playerIndex = static_cast<size_t>(lua_tonumber(L, 1)) - 1;
    size_t result = CoopContext::GetInstance()->GetPlayerManager().GetGamepad(playerIndex);

    lua_pushnumber(L, static_cast<lua_Number>(result));
    return 1;
}

// number CoopGetGamepadName(number controllerIndex)
static int CoopGetGamepadName(lua_State *L) {
    COOP_REQUIRE_ENGINE(L);
    COOP_REQUIRE_NUMBER(L, 1);

    uint8_t index = static_cast<uint8_t>(lua_tonumber(L, 1));
    const char *name = SGG::getGamePadNameForIndex(index);
    lua_pushstring(L, name ? name : "");
    return 1;
}

// number CoopGetPlayersCount()
static int CoopGetPlayersCount(lua_State *L) {
    COOP_REQUIRE_ENGINE(L);
    size_t playersCount = CoopContext::GetInstance()->GetPlayerManager().GetPlayersCount();

    lua_pushnumber(L, static_cast<lua_Number>(playersCount));
    return 1;
}

// number CoopCreatePlayer()
static int CoopCreatePlayer(lua_State *L) {
    COOP_REQUIRE_ENGINE(L);
    size_t playerIndex = CoopContext::GetInstance()->CreatePlayer();

    if (playerIndex != INVALID_PLAYER_INDEX)
        lua_pushnumber(L, static_cast<lua_Number>(playerIndex + 1));
    else
        lua_pushboolean(L, false);

    return 1;
}

// HadesOnline (decision 12): number | false, err CoopCreatePlayerAt(number playerIndex)
// Creates engine player `playerIndex` (1-based, 2..4) with its own input handler.
static int CoopCreatePlayerAt(lua_State *L) {
    COOP_REQUIRE_ENGINE(L);
    COOP_REQUIRE_NUMBER(L, 1);
    const size_t playerIndex = static_cast<size_t>(lua_tonumber(L, 1)) - 1;
    const char *why = "";
    const size_t created = CoopContext::GetInstance()->CreatePlayerAt(playerIndex, &why);
    if (created == INVALID_PLAYER_INDEX)
        return CoopFail(L, why);
    lua_pushnumber(L, static_cast<lua_Number>(created + 1));
    return 1;
}

// HadesOnline: number CoopPlayerCapacity() - size of the engine's players vector
// (2 as shipped; up to 4 after CoopCreatePlayerAt grew it).
static int CoopPlayerCapacity(lua_State *L) {
    COOP_REQUIRE_ENGINE(L);
    lua_pushnumber(L, static_cast<lua_Number>(CoopContext::GetInstance()->GetPlayerManager().PlayerCapacity()));
    return 1;
}

// bool CoopRemovePlayer(number playerIndex)
static int CoopRemovePlayer(lua_State *L) {
    COOP_REQUIRE_ENGINE(L);
    COOP_REQUIRE_NUMBER(L, 1);

    size_t playerIndex = static_cast<size_t>(lua_tonumber(L, 1)) - 1;

    bool result = CoopContext::GetInstance()->RemovePlayer(playerIndex);
    lua_pushboolean(L, result);

    return 1;
}

// bool CoopHasPlayer(number playerIndex)
static int CoopHasPlayer(lua_State *L) {
    COOP_REQUIRE_ENGINE(L);
    COOP_REQUIRE_NUMBER(L, 1);

    size_t playerIndex = static_cast<size_t>(lua_tonumber(L, 1)) - 1;
    bool status = CoopContext::GetInstance()->GetPlayerManager().HasPlayer(playerIndex);

    lua_pushboolean(L, status);

    return 1;
}

// number/false CoopCreatePlayerUnit(number playerIndex)
static int CoopCreatePlayerUnit(lua_State* L) {
    COOP_REQUIRE_ENGINE(L);
    COOP_REQUIRE_NUMBER(L, 1);

    size_t playerIndex = static_cast<size_t>(lua_tonumber(L, 1)) - 1;

    size_t unitId = CoopContext::GetInstance()->CreatePlayerUnit(playerIndex);

    if (unitId != INVALID_UNIT_INDEX)
        lua_pushnumber(L, static_cast<lua_Number>(unitId));
    else
        lua_pushboolean(L, false);

    return 1;
}

// bool CoopRemovePlayerUnit(number playerIndex)
static int CoopRemovePlayerUnit(lua_State *L) {
    COOP_REQUIRE_ENGINE(L);
    COOP_REQUIRE_NUMBER(L, 1);

    size_t playerIndex = static_cast<size_t>(lua_tonumber(L, 1)) - 1;

    bool result = CoopContext::GetInstance()->RemovePlayerUnit(playerIndex);
    lua_pushboolean(L, result);

    return 1;
}

// bool CoopUseItem(number playerUnit, number lootUnit)
static int CoopUseItem(lua_State* L) {
    COOP_REQUIRE_ENGINE(L);
    COOP_REQUIRE_NUMBER(L, 1);
    COOP_REQUIRE_NUMBER(L, 2);

    size_t playerUnit = static_cast<size_t>(lua_tonumber(L, 1));
    size_t thingUnit = static_cast<size_t>(lua_tonumber(L, 2));

    bool result = CoopContext::GetInstance()->UseItem(playerUnit, thingUnit);
    lua_pushboolean(L, result);

    return 1;
}

void LuaFunctionDefs::Load(lua_State* L) {
    #define REGISTER(fun) lua_register(L, #fun, fun)

    REGISTER(CoopSetPlayerGamepad);
    REGISTER(CoopGetPlayerGamepad);
    REGISTER(CoopGetGamepadName);

    REGISTER(CoopGetPlayersCount);
    REGISTER(CoopCreatePlayer);
    REGISTER(CoopRemovePlayer);
    REGISTER(CoopCreatePlayerAt);
    REGISTER(CoopPlayerCapacity);
    REGISTER(CoopHasPlayer);

    REGISTER(CoopCreatePlayerUnit);
    REGISTER(CoopRemovePlayerUnit);
    REGISTER(CoopUseItem);

    #undef REGISTER
}
