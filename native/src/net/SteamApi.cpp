// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "net/SteamApi.h"

#include <windows.h>

#include <mutex>
#include <vector>

#include "Log.h"

namespace ho::steam {

namespace {

std::mutex gMutex;
Api gApi{};
bool gResolved = false;  // all symbols found
bool gAvailable = false; // ... and the game initialised the API with a user
std::string gReason = "not checked yet";
std::string gLoggedReason;
ULONGLONG gLastTry = 0;
ULONGLONG gFirstTry = 0;
void *gUser = nullptr, *gFriends = nullptr, *gMm = nullptr, *gUtils = nullptr, *gSockets = nullptr,
     *gNetUtils = nullptr;
uint64_t gSteamId = 0;
uint32_t gAppId = 0;

template <typename T> bool Bind(HMODULE m, const char *name, T &slot, std::vector<std::string> &missing) {
    slot = reinterpret_cast<T>(GetProcAddress(m, name));
    if (!slot)
        missing.emplace_back(name);
    return slot != nullptr;
}

bool ResolveLocked(std::string &reason) {
    HMODULE m = GetModuleHandleW(L"steam_api64.dll");
    if (!m) {
        reason = "steam_api64.dll is not loaded in this process";
        return false;
    }
    std::vector<std::string> missing;
    Api a{};
    Bind(m, "SteamAPI_GetHSteamUser", a.GetHSteamUser, missing);
    Bind(m, "SteamAPI_RegisterCallback", a.RegisterCallback, missing);
    Bind(m, "SteamAPI_UnregisterCallback", a.UnregisterCallback, missing);
    Bind(m, "SteamAPI_SteamUser_v021", a.SteamUser, missing);
    Bind(m, "SteamAPI_SteamFriends_v017", a.SteamFriends, missing);
    Bind(m, "SteamAPI_SteamMatchmaking_v009", a.SteamMatchmaking, missing);
    Bind(m, "SteamAPI_SteamUtils_v010", a.SteamUtils, missing);
    Bind(m, "SteamAPI_SteamNetworkingSockets_SteamAPI_v012", a.SteamNetworkingSockets, missing);
    Bind(m, "SteamAPI_SteamNetworkingUtils_SteamAPI_v004", a.SteamNetworkingUtils, missing);
    Bind(m, "SteamAPI_ISteamUser_GetSteamID", a.User_GetSteamID, missing);
    Bind(m, "SteamAPI_ISteamUser_BLoggedOn", a.User_BLoggedOn, missing);
    Bind(m, "SteamAPI_ISteamUtils_GetAppID", a.Utils_GetAppID, missing);
    Bind(m, "SteamAPI_ISteamUtils_IsAPICallCompleted", a.Utils_IsAPICallCompleted, missing);
    Bind(m, "SteamAPI_ISteamUtils_GetAPICallResult", a.Utils_GetAPICallResult, missing);
    Bind(m, "SteamAPI_ISteamUtils_IsOverlayEnabled", a.Utils_IsOverlayEnabled, missing);
    Bind(m, "SteamAPI_ISteamFriends_GetPersonaName", a.Friends_GetPersonaName, missing);
    Bind(m, "SteamAPI_ISteamFriends_GetFriendPersonaName", a.Friends_GetFriendPersonaName, missing);
    Bind(m, "SteamAPI_ISteamFriends_ActivateGameOverlayInviteDialog", a.Friends_ActivateGameOverlayInviteDialog, missing);
    Bind(m, "SteamAPI_ISteamFriends_GetFriendCount", a.Friends_GetFriendCount, missing);
    Bind(m, "SteamAPI_ISteamFriends_GetFriendByIndex", a.Friends_GetFriendByIndex, missing);
    Bind(m, "SteamAPI_ISteamFriends_GetFriendGamePlayed", a.Friends_GetFriendGamePlayed, missing);
    Bind(m, "SteamAPI_ISteamFriends_SetRichPresence", a.Friends_SetRichPresence, missing);
    Bind(m, "SteamAPI_ISteamFriends_ClearRichPresence", a.Friends_ClearRichPresence, missing);
    Bind(m, "SteamAPI_ISteamMatchmaking_CreateLobby", a.Mm_CreateLobby, missing);
    Bind(m, "SteamAPI_ISteamMatchmaking_JoinLobby", a.Mm_JoinLobby, missing);
    Bind(m, "SteamAPI_ISteamMatchmaking_LeaveLobby", a.Mm_LeaveLobby, missing);
    Bind(m, "SteamAPI_ISteamMatchmaking_InviteUserToLobby", a.Mm_InviteUserToLobby, missing);
    Bind(m, "SteamAPI_ISteamMatchmaking_GetNumLobbyMembers", a.Mm_GetNumLobbyMembers, missing);
    Bind(m, "SteamAPI_ISteamMatchmaking_GetLobbyMemberByIndex", a.Mm_GetLobbyMemberByIndex, missing);
    Bind(m, "SteamAPI_ISteamMatchmaking_GetLobbyData", a.Mm_GetLobbyData, missing);
    Bind(m, "SteamAPI_ISteamMatchmaking_SetLobbyData", a.Mm_SetLobbyData, missing);
    Bind(m, "SteamAPI_ISteamMatchmaking_SetLobbyJoinable", a.Mm_SetLobbyJoinable, missing);
    Bind(m, "SteamAPI_ISteamMatchmaking_GetLobbyOwner", a.Mm_GetLobbyOwner, missing);
    Bind(m, "SteamAPI_ISteamMatchmaking_RequestLobbyData", a.Mm_RequestLobbyData, missing);
    Bind(m, "SteamAPI_ISteamNetworkingSockets_CreateListenSocketP2P", a.Ns_CreateListenSocketP2P, missing);
    Bind(m, "SteamAPI_ISteamNetworkingSockets_ConnectP2P", a.Ns_ConnectP2P, missing);
    Bind(m, "SteamAPI_ISteamNetworkingSockets_AcceptConnection", a.Ns_AcceptConnection, missing);
    Bind(m, "SteamAPI_ISteamNetworkingSockets_CloseConnection", a.Ns_CloseConnection, missing);
    Bind(m, "SteamAPI_ISteamNetworkingSockets_CloseListenSocket", a.Ns_CloseListenSocket, missing);
    Bind(m, "SteamAPI_ISteamNetworkingSockets_SendMessageToConnection", a.Ns_SendMessageToConnection, missing);
    Bind(m, "SteamAPI_ISteamNetworkingSockets_ReceiveMessagesOnConnection", a.Ns_ReceiveMessagesOnConnection, missing);
    Bind(m, "SteamAPI_ISteamNetworkingSockets_GetConnectionInfo", a.Ns_GetConnectionInfo, missing);
    Bind(m, "SteamAPI_ISteamNetworkingSockets_RunCallbacks", a.Ns_RunCallbacks, missing);
    Bind(m, "SteamAPI_ISteamNetworkingUtils_InitRelayNetworkAccess", a.Nu_InitRelayNetworkAccess, missing);
    Bind(m, "SteamAPI_ISteamNetworkingUtils_GetRelayNetworkStatus", a.Nu_GetRelayNetworkStatus, missing);
    Bind(m, "SteamAPI_SteamNetworkingIdentity_SetSteamID64", a.Identity_SetSteamID64, missing);
    Bind(m, "SteamAPI_SteamNetworkingMessage_t_Release", a.Message_Release, missing);
    if (!missing.empty()) {
        std::string list;
        for (const auto &n : missing)
            list += (list.empty() ? "" : ", ") + n;
        reason = "steam_api64.dll lacks " + std::to_string(missing.size()) + " symbol(s): " + list;
        return false;
    }
    gApi = a;
    gResolved = true;
    return true;
}

// The game called SteamAPI_Init successfully: there is a user and interfaces.
bool CheckInitialisedLocked(std::string &reason) {
    __try {
        if (gApi.GetHSteamUser() == 0) {
            reason = "the game did not initialise the Steam API (started without Steam?)";
            return false;
        }
        gUser = gApi.SteamUser();
        gFriends = gApi.SteamFriends();
        gMm = gApi.SteamMatchmaking();
        gUtils = gApi.SteamUtils();
        gSockets = gApi.SteamNetworkingSockets();
        gNetUtils = gApi.SteamNetworkingUtils();
        if (!gUser || !gFriends || !gMm || !gUtils || !gSockets || !gNetUtils) {
            reason = "a Steam interface is missing (user/friends/matchmaking/utils/sockets/netutils)";
            return false;
        }
        gSteamId = gApi.User_GetSteamID(gUser);
        if (gSteamId == 0) {
            reason = "no Steam user (not logged on)";
            return false;
        }
        gAppId = gApi.Utils_GetAppID(gUtils);
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        reason = "fault while querying the Steam API";
        return false;
    }
}

void InitRelaySafe() {
    __try {
        gApi.Nu_InitRelayNetworkAccess(gNetUtils);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
    }
}

void TryLocked() {
    std::string reason;
    if (!gResolved && !ResolveLocked(reason)) {
        gReason = reason;
    } else if (gResolved && !CheckInitialisedLocked(reason)) {
        gReason = reason;
    } else {
        gAvailable = true;
        gReason.clear();
        Logf("[steam] Steam API available: app %u, local account known (persona logged by the session), interfaces "
             "SteamFriends017 SteamMatchMaking009 SteamUser021 SteamUtils010 SteamNetworkingSockets012 "
             "SteamNetworkingUtils004",
             gAppId);
        InitRelaySafe();
        return;
    }
    // The game initialises the Steam API a second or two after our first look: a "not
    // initialised" reason is only logged once it lasts (10 s); a missing module or symbol at once.
    if (!gFirstTry)
        gFirstTry = GetTickCount64();
    const bool settled = gResolved == false || GetTickCount64() - gFirstTry >= 10000;
    if (settled && gReason != gLoggedReason) {
        gLoggedReason = gReason;
        Logf("[steam] Steam not available: %s (Steam lobby and Steam join are off; IP join still works)",
             gReason.c_str());
    }
}

} // namespace

const Api *Get() {
    std::lock_guard lock(gMutex);
    if (!gAvailable && gLastTry == 0) {
        gLastTry = GetTickCount64();
        TryLocked();
    }
    return gAvailable ? &gApi : nullptr;
}

const Api *GetRetry() {
    std::lock_guard lock(gMutex);
    if (!gAvailable) {
        const ULONGLONG now = GetTickCount64();
        if (gLastTry == 0 || now - gLastTry >= 2000) {
            gLastTry = now;
            TryLocked();
        }
    }
    return gAvailable ? &gApi : nullptr;
}

std::string UnavailableReason() {
    std::lock_guard lock(gMutex);
    return gAvailable ? std::string() : gReason;
}

void *Sockets() { return Get() ? gSockets : nullptr; }
void *NetUtils() { return Get() ? gNetUtils : nullptr; }
void *Matchmaking() { return Get() ? gMm : nullptr; }
void *Friends() { return Get() ? gFriends : nullptr; }
void *Utils() { return Get() ? gUtils : nullptr; }
uint64_t LocalSteamId() { return Get() ? gSteamId : 0; }
uint32_t AppId() { return Get() ? gAppId : 0; }

std::string RelayStatusText(int s) {
    switch (s) {
    case -102: return "cannot try";
    case -101: return "failed";
    case -100: return "previously worked";
    case -10: return "retrying";
    case 1: return "never tried";
    case 2: return "waiting";
    case 3: return "attempting";
    case 100: return "current";
    case 0: return "unknown";
    }
    return "status " + std::to_string(s);
}

void UseApiForTest(const Api &api, void *sockets) {
    std::lock_guard lock(gMutex);
    gApi = api;
    gSockets = sockets;
    gResolved = gAvailable = true;
    gReason.clear();
    gLastTry = 1;
}

void ResetForTest() {
    std::lock_guard lock(gMutex);
    gApi = {};
    gSockets = nullptr;
    gResolved = gAvailable = false;
    gReason = "not checked yet";
    gLoggedReason.clear();
    gLastTry = 0;
}

} // namespace ho::steam
