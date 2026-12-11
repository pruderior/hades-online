//
// Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for details.
//
// HadesOnline: ported from HadesCoopMod game/src/HookTable.cpp (adds the
// missing-symbol report).

#include "HookTable.h"

static HookTable g_HookTable{};

HookTable& HookTable::Instance() {
    return g_HookTable; }

bool HookTable::Init(GetSymbolAddress_t GetSymbolAddress, std::vector<std::string> &missing) {
    // HadesOnline: resolve through a helper that records missing names.
    auto get = [&](const char *name) -> uint64_t {
        const uint64_t a = GetSymbolAddress ? GetSymbolAddress(name) : 0;
        if (!a)
            missing.emplace_back(name);
        return a;
    };

    PlayerManager_Instance = get("sgg::PlayerManager::Instance");
    PlayerManager_AddPlayer = get("sgg::PlayerManager::AddPlayer");
    PlayerManager_AssignController = get("sgg::PlayerManager::AssignController");
    Player_Player = get("sgg::Player::Player");
    PlayerUnit_PlayerUnit = get("sgg::PlayerUnit::PlayerUnit");

    UnitManager_ENTITY_MANAGER = get("sgg::UnitManager::ENTITY_MANAGER");
    UnitManager_Add = get("sgg::UnitManager::Add");
    UnitManager_Get = get("sgg::UnitManager::Get");
    UnitManager_CreatePlayerUnit = get("sgg::UnitManager::CreatePlayerUnit");

    Unit_Delete = get("sgg::Unit::Delete");
    Interact_Use = get("sgg::Interact::Use");

    World_Instance = get("sgg::World::Instance");
    World_GetActiveThing = get("sgg::World::GetActiveThing");

    GameDataManager_GetUnitData = get("sgg::GameDataManager::GetUnitData");

    getGamePadNameForIndex = get("getGamePadNameForIndex");

    ready = missing.empty();

    // HadesOnline: optional, not part of `ready`. The decorated name first (no
    // spaces / template punctuation for dbghelp), then the undecorated one.
    PlayerVector_Resize = GetSymbolAddress
                              ? GetSymbolAddress("?resize@?$vector@PEAVAnimationData@sgg@@Vallocator_forge@eastl@@@eastl@@QEAAX_K@Z")
                              : 0;
    if (!PlayerVector_Resize && GetSymbolAddress)
        PlayerVector_Resize = GetSymbolAddress("eastl::vector<sgg::AnimationData *,eastl::allocator_forge>::resize");
    return ready;
}
