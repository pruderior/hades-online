//
// Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for details.
//

#include "PlayerManagerExtension.h"
#include "../interface/PlayerManager.h"

bool PlayerManagerExtension::AssignGamepad(size_t playerIndex, uint8_t gamepadIndex) {
    // HadesOnline: players may have gaps (decision 12): check the index, not the count
    if (!HasPlayer(playerIndex))
        return false;

    auto *player = SGG::PlayerManager::Instance()->GetPlayer(playerIndex);

    if (!player)
        return false;

    auto *input = GetInput(player->GetControllerIndex());

    if (!input)
        return false;

    input->SetGamepadId(gamepadIndex);

    return true;
}

uint8_t PlayerManagerExtension::GetGamepad(size_t playerIndex) {
    if (!HasPlayer(playerIndex))
        return -1;

    auto *player = SGG::PlayerManager::Instance()->GetPlayer(playerIndex);

    if (!player)
        return -1;

    auto *input = GetInput(player->GetControllerIndex());

    if (!input)
        return -1;

    return input->GetGamepadId();
}

bool PlayerManagerExtension::AssignController(SGG::Player *player, uint8_t ccontroler) {
    SGG::PlayerManager::Instance()->AssignController(player, ccontroler);
    return false;
}

bool PlayerManagerExtension::HasPlayer(size_t index) {
    auto *instance = SGG::PlayerManager::Instance();
    if (instance->m_palyers.size() <= index)
        return false;

    return instance->m_palyers[index];
}

// TODO use RemovePlayer from the game
void PlayerManagerExtension::RemovePlayer(size_t index) {
    auto *instance = SGG::PlayerManager::Instance();
    if (instance->m_palyers.size() <= index)
        return;

    auto *player = instance->m_palyers[index];

    if (player) {
        delete player;
        instance->m_palyers[index] = nullptr;
    }
}

SGG::Player *PlayerManagerExtension::CreatePlayer(size_t index) {
    auto *instance = SGG::PlayerManager::Instance();

    if (index >= MAX_PLAYERS)
        return nullptr;

    // This struct has size 2 in the game
    if (instance->m_palyers.size() <= index)
        return nullptr;

    if (instance->m_palyers[index] != nullptr)
        return nullptr;

    // HadesOnline: every player needs its own input handler. Upstream gave every
    // added player controller 1; AssignController takes the index away from any
    // other player that has it (sets it to None), so a second puppet would have
    // left the first one without input. Take an index no player uses.
    const int free = FreeControllerIndex();
    if (free < 0)
        return nullptr;
    uint8_t controller = static_cast<uint8_t>(free);

    auto player = instance->AddPlayer(index);

    AssignController(player, controller);

    return player;
}

// HadesOnline
bool PlayerManagerExtension::EnsurePlayerCapacity(size_t count) {
    auto *instance = SGG::PlayerManager::Instance();
    if (instance->m_palyers.size() >= count)
        return true;
    const size_t resize = HookTable::Instance().PlayerVector_Resize;
    if (!resize)
        return false;
    // eastl::vector<T*, allocator_forge>::resize(size_t): grows with the engine's
    // allocator (_aligned_malloc), new entries are zero (null players).
    ((void(__fastcall *)(void *, uint64_t))resize)(&instance->m_palyers, count);
    return instance->m_palyers.size() >= count;
}

size_t PlayerManagerExtension::PlayerCapacity() const noexcept {
    return SGG::PlayerManager::Instance()->m_palyers.size();
}

int PlayerManagerExtension::FreeControllerIndex() const noexcept {
    auto *instance = SGG::PlayerManager::Instance();
    bool used[5] = {};
    for (auto *player : instance->m_palyers)
        if (player && player->GetControllerIndex() < 5)
            used[player->GetControllerIndex()] = true;
    for (int i = 1; i < 4; ++i) // 0 is normally this PC's own player; 4 = None
        if (!used[i])
            return i;
    return used[0] ? -1 : 0;
}

SGG::Player *PlayerManagerExtension::GetPlayer(size_t index) {
    // HadesOnline: bounds-checked (the vector has 2 entries until it is grown)
    auto *instance = SGG::PlayerManager::Instance();
    return index < instance->m_palyers.size() ? instance->m_palyers[index] : nullptr;
}
SGG::InputHandler *PlayerManagerExtension::GetInput(size_t index) {
    auto *instance = SGG::PlayerManager::Instance();
    return index < instance->m_inputMethods.size() ? instance->m_inputMethods[index] : nullptr;
};

size_t PlayerManagerExtension::GetPlayersCount() const noexcept {
    size_t size = 0;
    for (auto *player : SGG::PlayerManager::Instance()->m_palyers)
        if (player)
            size++;

    return size;
}
