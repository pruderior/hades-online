// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Steam access layer (DESIGN.md 6.1 decisions 13 and 20, 0.5.0).
//
// The game ships steam_api64.dll (Steamworks SDK of about version 1.53:
// SteamFriends017, SteamMatchMaking009, SteamUser021, SteamUtils010,
// SteamNetworkingSockets012, SteamNetworkingUtils004) and loads it itself
// (EngineWin64s.dll imports SteamAPI_Init / RunCallbacks / RegisterCallback).
// We never load another copy: the flat C API is resolved from the module the
// game has ALREADY loaded (GetModuleHandle). Every missing symbol, a module that
// is not loaded, or a Steam API the game did not initialise degrades to "Steam
// not available" with one log line; nothing here may crash without Steam.
//
// Struct layouts: own minimal declarations. Networking types follow Valve's
// open-source GameNetworkingSockets headers (BSD-3, steamnetworkingtypes.h):
// SteamNetworkingIPAddr and SteamNetworkingIdentity are packed to 1 byte, the
// rest uses the Windows callback packing (8). Lobby / friends callbacks follow
// the public Steamworks API documentation. No Steamworks SDK header is used.
//
// How the game dispatches callbacks (EngineWin64s.dll, disassembly by symbol,
// docs/M1-results.md "0.5.0"): sgg::HadesMainApp::Update calls
// SteamAPI_RunCallbacks on the main thread (throttled by a timer, only when the
// launcher is Steam and sgg::SteamWrapper is initialised); the game registers
// its own callbacks with SteamAPI_RegisterCallback (GameOverlayActivated_t,
// UserStatsReceived_t) - classic dispatch, no ManualDispatch. So:
//   * lobby / friends callbacks: SteamAPI_RegisterCallback with an object that
//     has the binary layout of CCallbackBase (vtable order as MSVC lays out the
//     SDK class: Run(p, bIOFailure, hCall), Run(p), GetCallbackSizeBytes, dtor -
//     read from the game's own callback vtable), dispatched by the game;
//   * call results (CreateLobby, JoinLobby): polled with ISteamUtils
//     IsAPICallCompleted / GetAPICallResult (no registration);
//   * networking: the connection-status callback is a plain function pointer set
//     per listen socket / connection (k_ESteamNetworkingConfig_Callback_
//     ConnectionStatusChanged); our transport thread calls
//     ISteamNetworkingSockets::RunCallbacks itself, so it does not depend on the
//     game's main loop (pause menu, minimised window).
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace ho::steam {

using HSteamNetConnection = uint32_t;
using HSteamListenSocket = uint32_t;
using SteamAPICall_t = uint64_t;

constexpr int kIdentityTypeSteamID = 16;

#pragma pack(push, 1)
struct NetIPAddr { // SteamNetworkingIPAddr
    uint8_t ipv6[16];
    uint16_t port;
};
struct NetIdentity { // SteamNetworkingIdentity
    int32_t type;
    int32_t cbSize;
    union {
        uint64_t steamId64;
        char raw[128];
    };
};
#pragma pack(pop)
static_assert(sizeof(NetIPAddr) == 18);
static_assert(sizeof(NetIdentity) == 136);
static_assert(offsetof(NetIdentity, steamId64) == 8);

#pragma pack(push, 8)
struct NetConnectionInfo { // SteamNetConnectionInfo_t
    NetIdentity identityRemote;
    int64_t userData;
    HSteamListenSocket listenSocket;
    NetIPAddr addrRemote;
    uint16_t pad1;
    uint32_t popRemote;
    uint32_t popRelay;
    int32_t state; // ESteamNetworkingConnectionState
    int32_t endReason;
    char endDebug[128];
    char description[128];
    int32_t flags;
    uint32_t reserved[63];
};
static_assert(offsetof(NetConnectionInfo, userData) == 136);
static_assert(offsetof(NetConnectionInfo, listenSocket) == 144);
static_assert(offsetof(NetConnectionInfo, addrRemote) == 148);
static_assert(offsetof(NetConnectionInfo, state) == 176);
static_assert(offsetof(NetConnectionInfo, endDebug) == 184);
static_assert(sizeof(NetConnectionInfo) == 696);

struct NetConnectionStatusChanged { // SteamNetConnectionStatusChangedCallback_t (id 1221)
    HSteamNetConnection conn;
    NetConnectionInfo info;
    int32_t oldState;
};
static_assert(offsetof(NetConnectionStatusChanged, info) == 8);
static_assert(sizeof(NetConnectionStatusChanged) == 712);

struct NetMessage { // SteamNetworkingMessage_t
    void *data;
    int32_t size;
    HSteamNetConnection conn;
    NetIdentity identityPeer;
    int64_t connUserData;
    int64_t usecTimeReceived;
    int64_t messageNumber;
    void (*freeData)(NetMessage *);
    void (*release)(NetMessage *);
    int32_t channel;
    int32_t flags; // received messages: only the Reliable bit (8) is valid
    int64_t userData;
    uint16_t lane;
    uint16_t pad;
};
static_assert(offsetof(NetMessage, conn) == 12);
static_assert(offsetof(NetMessage, identityPeer) == 16);
static_assert(offsetof(NetMessage, connUserData) == 152);
static_assert(offsetof(NetMessage, channel) == 192);
static_assert(offsetof(NetMessage, flags) == 196);
static_assert(offsetof(NetMessage, lane) == 208);

struct NetConfigValue { // SteamNetworkingConfigValue_t
    int32_t value;    // ESteamNetworkingConfigValue
    int32_t dataType; // ESteamNetworkingConfigDataType
    union {
        int32_t i32;
        int64_t i64;
        float f;
        const char *str;
        void *ptr;
    } val;
};
static_assert(sizeof(NetConfigValue) == 16);

struct LobbyCreated { // LobbyCreated_t (513)
    int32_t result;   // EResult, 1 = OK
    uint64_t lobby;
};
static_assert(sizeof(LobbyCreated) == 16);

struct LobbyEnter { // LobbyEnter_t (504)
    uint64_t lobby;
    uint32_t chatPermissions;
    bool locked;
    uint32_t response; // EChatRoomEnterResponse, 1 = success
};
static_assert(offsetof(LobbyEnter, response) == 16);
static_assert(sizeof(LobbyEnter) == 24);

struct GameLobbyJoinRequested { // GameLobbyJoinRequested_t (333)
    uint64_t lobby;
    uint64_t friendId;
};
static_assert(sizeof(GameLobbyJoinRequested) == 16);

struct GameRichPresenceJoinRequested { // GameRichPresenceJoinRequested_t (337)
    uint64_t friendId;
    char connect[256];
};
static_assert(sizeof(GameRichPresenceJoinRequested) == 264);

struct GameOverlayActivated { // GameOverlayActivated_t (331), SDK 1.53 layout
    uint8_t active;
    bool userInitiated;
    uint32_t appId;
};
static_assert(sizeof(GameOverlayActivated) == 8);

struct FriendGameInfo { // FriendGameInfo_t
    uint64_t gameId; // CGameID: low 24 bits = app id
    uint32_t gameIp;
    uint16_t gamePort;
    uint16_t queryPort;
    uint64_t lobby;
};
static_assert(offsetof(FriendGameInfo, lobby) == 16);
static_assert(sizeof(FriendGameInfo) == 24);
#pragma pack(pop)

// Constants (steamnetworkingtypes.h, isteammatchmaking.h, isteamfriends.h)
constexpr int kCallbackGameOverlayActivated = 331;
constexpr int kCallbackGameLobbyJoinRequested = 333;
constexpr int kCallbackGameRichPresenceJoinRequested = 337;
constexpr int kCallResultLobbyEnter = 504;
constexpr int kCallResultLobbyCreated = 513;

constexpr int kConfigCallbackConnectionStatusChanged = 201;
constexpr int kConfigDataTypePtr = 5;

constexpr int kSendUnreliableNoNagle = 1;
constexpr int kSendReliableNoNagle = 9;
constexpr int kSendReliableFlag = 8;

enum NetConnState : int32_t {
    kConnNone = 0,
    kConnConnecting = 1,
    kConnFindingRoute = 2,
    kConnConnected = 3,
    kConnClosedByPeer = 4,
    kConnProblemDetectedLocally = 5,
};

constexpr int kRelayCurrent = 100;
constexpr int kLobbyTypePrivate = 0;
constexpr int kLobbyTypeFriendsOnly = 1;
constexpr int kFriendFlagImmediate = 0x04;
constexpr int kEResultOK = 1;
constexpr int kEndAppMin = 1000; // k_ESteamNetConnectionEnd_App_Min

// The flat API, resolved from the game's steam_api64.dll. The interface pointer
// is the first argument everywhere ("self").
struct Api {
    // core
    int32_t (*GetHSteamUser)();
    void (*RegisterCallback)(void *callback, int id);
    void (*UnregisterCallback)(void *callback);
    void *(*SteamUser)();
    void *(*SteamFriends)();
    void *(*SteamMatchmaking)();
    void *(*SteamUtils)();
    void *(*SteamNetworkingSockets)();
    void *(*SteamNetworkingUtils)();
    // ISteamUser / ISteamUtils
    uint64_t (*User_GetSteamID)(void *self);
    bool (*User_BLoggedOn)(void *self);
    uint32_t (*Utils_GetAppID)(void *self);
    bool (*Utils_IsAPICallCompleted)(void *self, SteamAPICall_t call, bool *failed);
    bool (*Utils_GetAPICallResult)(void *self, SteamAPICall_t call, void *out, int size, int expectedId, bool *failed);
    bool (*Utils_IsOverlayEnabled)(void *self);
    // ISteamFriends
    const char *(*Friends_GetPersonaName)(void *self);
    const char *(*Friends_GetFriendPersonaName)(void *self, uint64_t friendId);
    void (*Friends_ActivateGameOverlayInviteDialog)(void *self, uint64_t lobby);
    int (*Friends_GetFriendCount)(void *self, int flags);
    uint64_t (*Friends_GetFriendByIndex)(void *self, int index, int flags);
    bool (*Friends_GetFriendGamePlayed)(void *self, uint64_t friendId, FriendGameInfo *out);
    bool (*Friends_SetRichPresence)(void *self, const char *key, const char *value);
    void (*Friends_ClearRichPresence)(void *self);
    // ISteamMatchmaking
    SteamAPICall_t (*Mm_CreateLobby)(void *self, int lobbyType, int maxMembers);
    SteamAPICall_t (*Mm_JoinLobby)(void *self, uint64_t lobby);
    void (*Mm_LeaveLobby)(void *self, uint64_t lobby);
    bool (*Mm_InviteUserToLobby)(void *self, uint64_t lobby, uint64_t invitee); // resolved, never called in tests
    int (*Mm_GetNumLobbyMembers)(void *self, uint64_t lobby);
    uint64_t (*Mm_GetLobbyMemberByIndex)(void *self, uint64_t lobby, int index);
    const char *(*Mm_GetLobbyData)(void *self, uint64_t lobby, const char *key);
    bool (*Mm_SetLobbyData)(void *self, uint64_t lobby, const char *key, const char *value);
    bool (*Mm_SetLobbyJoinable)(void *self, uint64_t lobby, bool joinable);
    uint64_t (*Mm_GetLobbyOwner)(void *self, uint64_t lobby);
    bool (*Mm_RequestLobbyData)(void *self, uint64_t lobby);
    // ISteamNetworkingSockets
    HSteamListenSocket (*Ns_CreateListenSocketP2P)(void *self, int virtualPort, int nOptions, const NetConfigValue *opts);
    HSteamNetConnection (*Ns_ConnectP2P)(void *self, const NetIdentity *remote, int virtualPort, int nOptions,
                                         const NetConfigValue *opts);
    int (*Ns_AcceptConnection)(void *self, HSteamNetConnection conn);
    bool (*Ns_CloseConnection)(void *self, HSteamNetConnection conn, int reason, const char *debug, bool linger);
    bool (*Ns_CloseListenSocket)(void *self, HSteamListenSocket sock);
    int (*Ns_SendMessageToConnection)(void *self, HSteamNetConnection conn, const void *data, uint32_t size, int flags,
                                      int64_t *outMessageNumber);
    int (*Ns_ReceiveMessagesOnConnection)(void *self, HSteamNetConnection conn, NetMessage **out, int max);
    bool (*Ns_GetConnectionInfo)(void *self, HSteamNetConnection conn, NetConnectionInfo *out);
    void (*Ns_RunCallbacks)(void *self);
    // ISteamNetworkingUtils
    void (*Nu_InitRelayNetworkAccess)(void *self);
    int (*Nu_GetRelayNetworkStatus)(void *self, void *details);
    // helpers
    void (*Identity_SetSteamID64)(NetIdentity *self, uint64_t id);
    void (*Message_Release)(NetMessage *self);
};

// Resolves the API once (thread-safe) and checks that the game initialised it
// (a Steam user exists). Returns null if Steam is not available; then
// UnavailableReason() says why (also logged once per distinct reason).
const Api *Get();
std::string UnavailableReason();
// Checks again later (Steam may finish logging on after the game started).
// Cheap: at most once per 2 s re-resolves when not yet available.
const Api *GetRetry();

// Interface pointers (null if unavailable).
void *Sockets();
void *NetUtils();
void *Matchmaking();
void *Friends();
void *Utils();
uint64_t LocalSteamId();
uint32_t AppId();

// The relay network status as text ("current", "attempting", ...) and the raw value.
std::string RelayStatusText(int status);

// Test hook (net_selftest): pretend steam_api64.dll is not loaded.
void ResetForTest();
// Test hook (net_selftest, 0.6.0): a fake flat API (only the functions a test fills in are
// called) and a fake sockets interface pointer; Get() returns it until ResetForTest().
void UseApiForTest(const Api &api, void *sockets);

} // namespace ho::steam
