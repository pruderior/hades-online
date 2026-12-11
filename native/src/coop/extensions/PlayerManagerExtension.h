//
// Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for details.
//

#pragma once

#include "interface/Player.h"
#include "interface/InputHandler.h"

// HadesOnline (DESIGN.md 6.1 decision 12): up to 4 players (this PC's hero + 3
// puppets). The engine's sgg::PlayerManager::Instance() sizes its players vector
// to 2 (and its input handlers to 5 = EControllerIndex One..Four + None);
// EnsurePlayerCapacity grows the players vector with the engine's own
// eastl::vector resize (engine allocator), resolved by PDB symbol.
constexpr size_t MAX_PLAYERS = 4;

class PlayerManagerExtension {
  public:
    PlayerManagerExtension() = default;
    ~PlayerManagerExtension() = default;


    bool AssignGamepad(size_t playerIndex, uint8_t gamepad);
    uint8_t GetGamepad(size_t playerIndex);

    bool AssignController(SGG::Player *player, uint8_t controler);

    bool HasPlayer(size_t index);
    void RemovePlayer(size_t index);

    SGG::Player *CreatePlayer(size_t index);
    // HadesOnline: grows the engine's players vector to `count` entries (new
    // entries null). false if the engine resize function is not available.
    bool EnsurePlayerCapacity(size_t count);
    size_t PlayerCapacity() const noexcept;
    // HadesOnline: a controller (input handler) index 0..3 that no player uses.
    int FreeControllerIndex() const noexcept;
    SGG::Player *GetPlayer(size_t index);

    SGG::InputHandler *GetInput(size_t index);

    size_t GetPlayersCount() const noexcept;
};
