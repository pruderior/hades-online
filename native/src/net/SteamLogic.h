// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Pure helpers of the Steam path (no Steam calls), so net_selftest covers them:
// command-line parsing (+connect_lobby), Steam addresses, and the host's
// lobby-member gate (DESIGN.md 6.1 decision 20: the host accepts a Steam
// connection only from a current member of its own lobby).
#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace ho::steam {

// A SteamID / lobby id in decimal ("109775241234567890"). 0 = invalid. Strict:
// digits only (surrounding spaces allowed), no overflow, not 0.
uint64_t ParseId(const std::string &text);

// "+connect_lobby <id>" anywhere in a command line (Steam appends it when a
// friend's lobby is joined while the game is not running). 0 = none / invalid.
uint64_t ParseConnectLobby(const std::string &commandLine);

// "steam:<SteamID64>" -> id; anything else -> 0 (that address is for ENet).
uint64_t ParseSteamAddress(const std::string &address);
bool IsSteamAddress(const std::string &address);

enum class GateMode : uint8_t {
    Lobby, // shipped: only current members of our lobby
    Deny,  // dev (forced failure test): refuse everyone
};

struct GateInput {
    uint64_t remote = 0;            // the connecting SteamID
    uint64_t lobby = 0;             // our lobby (0 = none)
    std::vector<uint64_t> members;  // the lobby's current members
    GateMode mode = GateMode::Lobby;
};

// true = accept. why: the reason in words either way (no ids in it).
bool GateAllows(const GateInput &in, std::string &why);

} // namespace ho::steam
