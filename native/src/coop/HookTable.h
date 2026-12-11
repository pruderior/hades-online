//
// Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for details.
//
// HadesOnline: ported from HadesCoopMod game/src/HookTable.h.
// Changes: no dependency on HadesModApi.h (plain resolver typedef); Init()
// reports which symbols are missing instead of leaving zero addresses silently.

#pragma once

#include <cstdint>
#include <string>
#include <vector>

struct HookTable {
    // HadesOnline: same signature as IModApi::GetSymbolAddress_t
    using GetSymbolAddress_t = uint64_t(__cdecl *)(const char *symbolName);

    static HookTable& Instance();
    // HadesOnline: returns false and fills `missing` if a symbol is not found.
    bool Init(GetSymbolAddress_t GetSymbolAddress, std::vector<std::string> &missing);
    // HadesOnline: true after a successful Init().
    bool ready = false;

	size_t PlayerManager_Instance;
    size_t PlayerManager_AddPlayer;
    size_t PlayerManager_AssignController;

    size_t Player_Player;

    size_t PlayerUnit_PlayerUnit;

    size_t UnitManager_ENTITY_MANAGER;
    size_t UnitManager_Add;
    size_t UnitManager_Get;
    size_t UnitManager_CreatePlayerUnit;

    size_t Unit_Delete;

    size_t Interact_Use;

    size_t World_Instance;
    size_t World_GetActiveThing;

    size_t GameDataManager_GetUnitData;

    uintptr_t getGamePadNameForIndex;

    // HadesOnline (decision 12, optional: without it at most 2 players):
    // eastl::vector<T*, eastl::allocator_forge>::resize, the function
    // PlayerManager::Instance() itself uses to size the players vector.
    size_t PlayerVector_Resize = 0;
};
