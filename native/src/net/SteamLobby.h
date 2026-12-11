// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// The Steam lobby (DESIGN.md 6.1 decision 20): discovery and invitations only,
// no game data. Native state: it survives the game recreating its Lua state.
//   * host: CreateLobby (friends-only by default, PRIVATE with the dev switch
//     lobbyprivate.flag; at most 4 members), lobby data ho_ver / ho_proto /
//     ho_host; set not joinable while 4 members are in it; left on Leave and
//     when the game exits.
//   * guest: JoinLobby; Lua reads the version data, then connects to the owner
//     with "steam:<owner>" (or leaves and explains who must update).
//   * join requests (PendingJoin): GameLobbyJoinRequested_t (invite accepted /
//     "Join game" while running), GameRichPresenceJoinRequested_t with a
//     "+connect_lobby" string, the command line "+connect_lobby <id>" (game was
//     not running), the dev switch lobby.flag (content: a lobby id); the Online
//     page's "friends hosting" list joins directly.
// Game thread only (LobbyTick from the input hook every frame, the Lua
// bindings), except the gate provider (network threads, see SteamTransport.h).
// Logs never contain a friend's name or SteamID (counts only); the own lobby id
// is logged.
#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "net/SteamLogic.h"

namespace ho::steam {

struct LobbyStatus {
    bool steam = false;            // Steam API available
    std::string steamWhy;          // why not
    std::string persona;           // own persona name ("" without Steam)
    std::string steamId;           // own SteamID64 as decimal text
    uint32_t appId = 0;
    std::string relay;             // relay network status text
    bool overlayEnabled = false;
    uint64_t overlayActivations = 0; // GameOverlayActivated_t with active = 1 since start
    bool overlayActive = false;
    // lobby
    std::string state = "none";    // none | creating | joining | in | failed
    std::string id;                // lobby id (decimal) while creating/joining/in
    std::string owner;             // owner SteamID64 (decimal)
    bool isOwner = false;
    int members = 0;
    bool joinable = true;
    bool privateLobby = false;
    std::string error;             // failed: text
    std::string errorCode;         // failed: full | gone | not allowed | steam | error
    std::string ver, proto, host;  // lobby data ho_ver / ho_proto / ho_host
};

struct PendingJoin {
    uint64_t lobby = 0;
    std::string source;     // invite | rich presence | command line | lobby.flag | friends list
    std::string friendName; // the inviting friend (page only, never logged)
};

struct FriendHosting {
    uint64_t lobby = 0;
    std::string name; // page only, never logged
    std::string ver;
};

// Once, on the game thread (first Lua state): command line, lobby.flag,
// lobbyprivate.flag; callbacks are registered as soon as Steam is available.
// readFlag: the mod's dev-switch reader (lua/LuaBindings ReadFlag).
void LobbyInit(bool (*readFlag)(const std::string &name, std::string &content));
// Every frame (throttled inside).
void LobbyTick();

LobbyStatus Status();
bool CreateLobby(int protocol, std::string &error);
bool JoinLobby(uint64_t lobby, const std::string &source, std::string &error);
void LeaveLobby(const std::string &why);
bool OpenInviteDialog(std::string &error);
std::vector<FriendHosting> FriendsHosting();

bool PeekPendingJoin(PendingJoin &out);
bool TakePendingJoin(PendingJoin &out);
// Tests: inject a request as if it came from that source.
void SetPendingJoin(const PendingJoin &p);

// Dev (steamtest.flag): force the host's member check to fail.
void SetDevGateMode(GateMode mode);

// Process exit (app/ExitHook): leave the lobby before Steam shuts down.
void LeaveOnExit();

void ResetLobbyForTest();

} // namespace ho::steam
