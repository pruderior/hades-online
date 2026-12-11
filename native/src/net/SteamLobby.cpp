// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "net/SteamLobby.h"

#include <windows.h>

#include <atomic>
#include <map>
#include <mutex>

#include "Log.h"
#include "net/SteamApi.h"
#include "net/SteamTransport.h"

namespace ho::steam {

namespace {

constexpr int kMaxMembers = 4;

std::recursive_mutex gMutex;
bool (*gReadFlag)(const std::string &, std::string &) = nullptr;
bool gInitDone = false;
bool gCallbacksRegistered = false;
bool gPrivate = false;

enum class St { None, Creating, Joining, In, Failed };
St gState = St::None;
SteamAPICall_t gCall = 0;
std::atomic<uint64_t> gLobby{0}; // read by the gate provider on network threads
uint64_t gOwner = 0;
int gMembers = 0;
bool gJoinable = true;
bool gRichPresence = false;
int gProtocol = 0;
std::string gError, gErrorCode;
std::string gJoinSource;
ULONGLONG gLastPoll = 0, gLastRelayPoll = 0;
int gRelay = 0;
bool gRelayLogged = false;
std::atomic<int> gGateMode{static_cast<int>(GateMode::Lobby)};
uint64_t gLeftLobby = 0; // verify a while after leaving that we are no longer a member
ULONGLONG gLeftCheckAt = 0;

std::vector<PendingJoin> gPending; // at most one kept (the newest)
uint64_t gOverlayActivations = 0;
bool gOverlayActive = false;
bool gExitDone = false;

// friends hosting
std::vector<FriendHosting> gHosting;
ULONGLONG gHostingAt = 0;
std::map<uint64_t, ULONGLONG> gRequested;
size_t gHostingLogged = static_cast<size_t>(-1);

std::string Dec(uint64_t v) { return v ? std::to_string(v) : std::string(); }

// ---- CCallbackBase-compatible objects (layout: vptr, uint8 flags, int32 id;
// vtable order taken from the game's own callback objects: Run(p, io, call),
// Run(p), GetCallbackSizeBytes(), scalar deleting destructor).
struct CallbackObj {
    void **vtbl;
    uint8_t flags;
    int32_t id;
};
static_assert(sizeof(CallbackObj) == 16);

void OnJoinRequested(void *p);
void OnRichJoinRequested(void *p);
void OnOverlay(void *p);

template <void (*Fn)(void *), int Size> struct CallbackVt {
    static void RunIo(CallbackObj *, void *p, bool, uint64_t) { Fn(p); }
    static void Run(CallbackObj *, void *p) { Fn(p); }
    static int SizeBytes(CallbackObj *) { return Size; }
    static void *Dtor(CallbackObj *self, unsigned) { return self; }
    static void *table[4];
};
template <void (*Fn)(void *), int Size>
void *CallbackVt<Fn, Size>::table[4] = {reinterpret_cast<void *>(&CallbackVt::RunIo),
                                       reinterpret_cast<void *>(&CallbackVt::Run),
                                       reinterpret_cast<void *>(&CallbackVt::SizeBytes),
                                       reinterpret_cast<void *>(&CallbackVt::Dtor)};

CallbackObj gCbJoin{CallbackVt<OnJoinRequested, sizeof(GameLobbyJoinRequested)>::table, 0, 0};
CallbackObj gCbRich{CallbackVt<OnRichJoinRequested, sizeof(GameRichPresenceJoinRequested)>::table, 0, 0};
CallbackObj gCbOverlay{CallbackVt<OnOverlay, sizeof(GameOverlayActivated)>::table, 0, 0};

std::string FriendName(uint64_t id) {
    const Api *api = Get();
    if (!api || !id)
        return {};
    const char *n = api->Friends_GetFriendPersonaName(Friends(), id);
    return n ? n : "";
}

void AddPending(uint64_t lobby, const std::string &source, const std::string &friendName) {
    std::lock_guard lock(gMutex);
    gPending.clear();
    gPending.push_back({lobby, source, friendName});
    Logf("[steam] join request (%s) for a lobby%s; handled when the main menu is shown", source.c_str(),
         friendName.empty() ? "" : " of a friend");
}

void OnJoinRequested(void *p) {
    const auto *d = static_cast<const GameLobbyJoinRequested *>(p);
    if (!d || !d->lobby)
        return;
    AddPending(d->lobby, "invite", FriendName(d->friendId));
}

void OnRichJoinRequested(void *p) {
    auto *d = static_cast<GameRichPresenceJoinRequested *>(p);
    if (!d)
        return;
    d->connect[sizeof(d->connect) - 1] = 0;
    const uint64_t lobby = ParseConnectLobby(d->connect);
    if (!lobby) {
        Logf("[steam] rich-presence join request without +connect_lobby: ignored");
        return;
    }
    AddPending(lobby, "rich presence", FriendName(d->friendId));
}

void OnOverlay(void *p) {
    const auto *d = static_cast<const GameOverlayActivated *>(p);
    if (!d)
        return;
    std::lock_guard lock(gMutex);
    gOverlayActive = d->active != 0;
    if (gOverlayActive)
        ++gOverlayActivations;
    Logf("[steam] GameOverlayActivated: overlay %s (activations so far %llu)", gOverlayActive ? "OPEN" : "closed",
         static_cast<unsigned long long>(gOverlayActivations));
}

void RegisterCallbacksLocked(const Api *api) {
    if (gCallbacksRegistered)
        return;
    api->RegisterCallback(&gCbJoin, kCallbackGameLobbyJoinRequested);
    api->RegisterCallback(&gCbRich, kCallbackGameRichPresenceJoinRequested);
    api->RegisterCallback(&gCbOverlay, kCallbackGameOverlayActivated);
    gCallbacksRegistered = true;
    const char *me = api->Friends_GetPersonaName(Friends());
    Logf("[steam] callbacks registered (GameLobbyJoinRequested_t, GameRichPresenceJoinRequested_t, "
         "GameOverlayActivated_t; dispatched by the game's SteamAPI_RunCallbacks); persona '%s'; overlay %s; lobbies "
         "%s",
         me ? me : "", api->Utils_IsOverlayEnabled(Utils()) ? "enabled" : "NOT enabled",
         gPrivate ? "PRIVATE (dev switch lobbyprivate.flag)" : "friends-only");
}

void GateProvider(GateInput &in) {
    in.mode = static_cast<GateMode>(gGateMode.load());
    const uint64_t lobby = gLobby.load();
    in.lobby = lobby;
    const Api *api = Get();
    if (!api || !lobby)
        return;
    void *mm = Matchmaking();
    const int n = api->Mm_GetNumLobbyMembers(mm, lobby);
    for (int i = 0; i < n && i < 16; ++i)
        in.members.push_back(api->Mm_GetLobbyMemberByIndex(mm, lobby, i));
}

const char *EnterResponseCode(uint32_t r) {
    switch (r) {
    case 2: return "gone";
    case 3: return "not allowed";
    case 4: return "full";
    case 6: return "banned";
    case 7: return "limited";
    default: return "error";
    }
}

void SetDataLocked(const Api *api, uint64_t lobby) {
    void *mm = Matchmaking();
    api->Mm_SetLobbyData(mm, lobby, "ho_ver", HO_VERSION);
    api->Mm_SetLobbyData(mm, lobby, "ho_proto", std::to_string(gProtocol).c_str());
    api->Mm_SetLobbyData(mm, lobby, "ho_host", Dec(LocalSteamId()).c_str());
}

void PollCallLocked(const Api *api) {
    bool failed = false;
    if (!api->Utils_IsAPICallCompleted(Utils(), gCall, &failed))
        return;
    if (gState == St::Creating) {
        LobbyCreated r{};
        const bool ok = api->Utils_GetAPICallResult(Utils(), gCall, &r, sizeof(r), kCallResultLobbyCreated, &failed);
        gCall = 0;
        if (!ok || failed || r.result != kEResultOK || !r.lobby) {
            gState = St::Failed;
            gErrorCode = "steam";
            gError = "Steam could not create the lobby (EResult " + std::to_string(r.result) + ")";
            Logf("[steam] %s", gError.c_str());
            return;
        }
        gLobby = r.lobby;
        gOwner = LocalSteamId();
        gState = St::In;
        gJoinable = true;
        SetDataLocked(api, r.lobby);
        if (!gPrivate) {
            const std::string connect = "+connect_lobby " + Dec(r.lobby);
            gRichPresence = api->Friends_SetRichPresence(Friends(), "connect", connect.c_str());
        }
        gMembers = api->Mm_GetNumLobbyMembers(Matchmaking(), r.lobby);
        Logf("[steam] lobby %llu created (%s, up to %d members; data ho_ver=%s ho_proto=%d); members %d%s",
             static_cast<unsigned long long>(r.lobby), gPrivate ? "PRIVATE: invite only, invisible to friends" : "friends-only",
             kMaxMembers, HO_VERSION, gProtocol, gMembers, gRichPresence ? "; rich presence 'connect' set" : "");
    } else if (gState == St::Joining) {
        LobbyEnter r{};
        const bool ok = api->Utils_GetAPICallResult(Utils(), gCall, &r, sizeof(r), kCallResultLobbyEnter, &failed);
        gCall = 0;
        if (!ok || failed || r.response != 1) {
            const uint32_t resp = ok && !failed ? r.response : 0;
            gState = St::Failed;
            gErrorCode = resp ? EnterResponseCode(resp) : "gone";
            gError = "could not enter the lobby (" + gErrorCode + ", response " + std::to_string(resp) + ")";
            gLobby = 0;
            Logf("[steam] %s (request from %s)", gError.c_str(), gJoinSource.c_str());
            return;
        }
        gLobby = r.lobby;
        gOwner = api->Mm_GetLobbyOwner(Matchmaking(), r.lobby);
        gMembers = api->Mm_GetNumLobbyMembers(Matchmaking(), r.lobby);
        gState = St::In;
        Logf("[steam] entered the host's lobby (request from %s): %d member(s), data ho_ver=%s ho_proto=%s",
             gJoinSource.c_str(), gMembers, api->Mm_GetLobbyData(Matchmaking(), r.lobby, "ho_ver"),
             api->Mm_GetLobbyData(Matchmaking(), r.lobby, "ho_proto"));
    }
}

void PollLobbyLocked(const Api *api) {
    const uint64_t lobby = gLobby;
    if (gState != St::In || !lobby)
        return;
    void *mm = Matchmaking();
    const int n = api->Mm_GetNumLobbyMembers(mm, lobby);
    const uint64_t owner = api->Mm_GetLobbyOwner(mm, lobby);
    if (n != gMembers) {
        Logf("[steam] lobby members: %d -> %d", gMembers, n);
        gMembers = n;
    }
    gOwner = owner;
    if (owner == LocalSteamId()) {
        const bool want = n < kMaxMembers;
        if (want != gJoinable) {
            api->Mm_SetLobbyJoinable(mm, lobby, want);
            gJoinable = want;
            Logf("[steam] lobby %s (%d members)", want ? "joinable again" : "full: set not joinable", n);
        }
    }
}

void LeaveLocked(const Api *api, const std::string &why) {
    const uint64_t lobby = gLobby;
    if (api && lobby) {
        api->Mm_LeaveLobby(Matchmaking(), lobby);
        const int visible = api->Mm_GetNumLobbyMembers(Matchmaking(), lobby);
        Logf("[steam] left lobby%s%s (%s); members visible to us afterwards: %d (0 = no longer a member)",
             gOwner == LocalSteamId() ? " " : "", gOwner == LocalSteamId() ? Dec(lobby).c_str() : " of the host",
             why.c_str(), visible);
        gLeftLobby = lobby;
        gLeftCheckAt = GetTickCount64() + 3000;
    }
    if (api && gRichPresence) {
        api->Friends_ClearRichPresence(Friends());
        gRichPresence = false;
    }
    if (gState == St::Creating && gCall)
        Logf("[steam] lobby creation abandoned (%s); a lobby created later is left at once", why.c_str());
    gLobby = 0;
    gOwner = 0;
    gMembers = 0;
    gJoinable = true;
    if (gState != St::Creating)
        gCall = 0;
    gState = gState == St::Creating ? St::Creating : St::None;
    if (gState == St::Creating)
        gErrorCode = "abandon";
}

} // namespace

void LobbyInit(bool (*readFlag)(const std::string &, std::string &)) {
    std::lock_guard lock(gMutex);
    if (gInitDone)
        return;
    gInitDone = true;
    gReadFlag = readFlag;
    std::string content;
    gPrivate = readFlag && readFlag("lobbyprivate", content);
    // command line (Steam starts the game with "+connect_lobby <id>")
    const wchar_t *cmd = GetCommandLineW();
    const std::string line = cmd ? ToUtf8(std::filesystem::path(std::wstring(cmd))) : std::string();
    if (line.find("+connect_lobby") != std::string::npos) {
        const uint64_t id = ParseConnectLobby(line);
        if (id) {
            gPending.push_back({id, "command line", ""});
            Logf("[steam] command line has +connect_lobby: join request (handled when the main menu is shown)");
        } else {
            gPending.push_back({0, "command line", ""});
            Logf("[steam] command line has +connect_lobby without a valid lobby id");
        }
    }
    if (readFlag && readFlag("lobby", content)) {
        const uint64_t id = ParseId(content);
        gPending.clear();
        gPending.push_back({id, "lobby.flag", ""});
        Logf("[steam] lobby.flag present (dev switch): join request for %s", id ? "a lobby" : "an INVALID lobby id");
    }
    net::SetSteamGateProvider(&GateProvider);
    if (gPrivate)
        Logf("[steam] lobbyprivate.flag present (dev switch): lobbies are created PRIVATE (invite only, invisible to "
             "friends), no rich presence");
}

void LobbyTick() {
    std::lock_guard lock(gMutex);
    const ULONGLONG now = GetTickCount64();
    if (now - gLastPoll < 50)
        return;
    if (gLastPoll == 0)
        Logf("[steam] lobby tick running (every frame from the input hook, throttled to 50 ms)");
    gLastPoll = now;
    const Api *api = GetRetry();
    if (!api)
        return;
    RegisterCallbacksLocked(api);
    if (now - gLastRelayPoll >= 1000) {
        gLastRelayPoll = now;
        const int r = api->Nu_GetRelayNetworkStatus(NetUtils(), nullptr);
        if (r != gRelay || !gRelayLogged) {
            Logf("[steam] relay network: %s", RelayStatusText(r).c_str());
            gRelay = r;
            gRelayLogged = true;
        }
    }
    if (gCall) {
        const St before = gState;
        PollCallLocked(api);
        if (before == St::Creating && gErrorCode == "abandon" && gState == St::In) {
            gErrorCode.clear();
            LeaveLocked(api, "created after it was abandoned");
        }
    }
    PollLobbyLocked(api);
    if (gLeftCheckAt && now >= gLeftCheckAt) {
        gLeftCheckAt = 0;
        const int n = api->Mm_GetNumLobbyMembers(Matchmaking(), gLeftLobby);
        uint64_t me = LocalSteamId();
        bool still = false;
        for (int i = 0; i < n; ++i)
            still = still || api->Mm_GetLobbyMemberByIndex(Matchmaking(), gLeftLobby, i) == me;
        Logf("[steam] 3 s after leaving: members visible %d, this account %s", n,
             still ? "STILL LISTED as a member" : "not a member (left)");
    }
}

LobbyStatus Status() {
    std::lock_guard lock(gMutex);
    LobbyStatus s;
    s.privateLobby = gPrivate;
    const Api *api = GetRetry();
    s.steam = api != nullptr;
    s.steamWhy = api ? "" : UnavailableReason();
    if (api) {
        const char *p = api->Friends_GetPersonaName(Friends());
        s.persona = p ? p : "";
        s.steamId = Dec(LocalSteamId());
        s.appId = AppId();
        s.relay = RelayStatusText(gRelay);
        s.overlayEnabled = api->Utils_IsOverlayEnabled(Utils());
    }
    s.overlayActivations = gOverlayActivations;
    s.overlayActive = gOverlayActive;
    switch (gState) {
    case St::None: s.state = "none"; break;
    case St::Creating: s.state = gErrorCode == "abandon" ? "none" : "creating"; break;
    case St::Joining: s.state = "joining"; break;
    case St::In: s.state = "in"; break;
    case St::Failed: s.state = "failed"; break;
    }
    const uint64_t lobby = gLobby;
    s.id = Dec(lobby);
    s.owner = Dec(gOwner);
    s.isOwner = gOwner && gOwner == LocalSteamId();
    s.members = gMembers;
    s.joinable = gJoinable;
    if (gState == St::Failed) {
        s.error = gError;
        s.errorCode = gErrorCode;
    }
    if (api && lobby && gState == St::In) {
        void *mm = Matchmaking();
        s.ver = api->Mm_GetLobbyData(mm, lobby, "ho_ver");
        s.proto = api->Mm_GetLobbyData(mm, lobby, "ho_proto");
        s.host = api->Mm_GetLobbyData(mm, lobby, "ho_host");
    }
    return s;
}

bool CreateLobby(int protocol, std::string &error) {
    std::lock_guard lock(gMutex);
    const Api *api = GetRetry();
    if (!api) {
        error = "Steam not available: " + UnavailableReason();
        return false;
    }
    RegisterCallbacksLocked(api);
    if (gState == St::In && gOwner == LocalSteamId())
        return true; // already hosting a lobby
    if (gState == St::Creating && gErrorCode != "abandon")
        return true;
    if (gState == St::Creating) {
        error = "the previous Steam lobby is still being created; press Host again in a moment";
        return false;
    }
    if (gLobby)
        LeaveLocked(api, "a new lobby is created");
    gProtocol = protocol;
    gError.clear();
    gErrorCode.clear();
    gCall = api->Mm_CreateLobby(Matchmaking(), gPrivate ? kLobbyTypePrivate : kLobbyTypeFriendsOnly, kMaxMembers);
    if (!gCall) {
        gState = St::Failed;
        gErrorCode = "steam";
        gError = error = "CreateLobby failed";
        return false;
    }
    gState = St::Creating;
    Logf("[steam] creating a %s lobby (up to %d members)", gPrivate ? "PRIVATE" : "friends-only", kMaxMembers);
    return true;
}

bool JoinLobby(uint64_t lobby, const std::string &source, std::string &error) {
    std::lock_guard lock(gMutex);
    const Api *api = GetRetry();
    if (!api) {
        error = "Steam not available: " + UnavailableReason();
        gState = St::Failed;
        gErrorCode = "steam";
        gError = error;
        return false;
    }
    RegisterCallbacksLocked(api);
    if (!lobby) {
        error = "the lobby id is not valid";
        gState = St::Failed;
        gErrorCode = "gone";
        gError = error;
        Logf("[steam] join (%s): %s", source.c_str(), error.c_str());
        return false;
    }
    if (gLobby)
        LeaveLocked(api, "joining another lobby");
    gJoinSource = source;
    gError.clear();
    gErrorCode.clear();
    gCall = api->Mm_JoinLobby(Matchmaking(), lobby);
    if (!gCall) {
        gState = St::Failed;
        gErrorCode = "steam";
        gError = error = "JoinLobby failed";
        return false;
    }
    gState = St::Joining;
    Logf("[steam] joining a lobby (request from %s)", source.c_str());
    return true;
}

void LeaveLobby(const std::string &why) {
    std::lock_guard lock(gMutex);
    const Api *api = Get();
    if (gState == St::Failed) {
        gState = St::None;
        gError.clear();
        gErrorCode.clear();
    }
    if (gState == St::None && !gLobby)
        return;
    if (gState == St::Joining) {
        gCall = 0; // a late LobbyEnter is ignored; if it entered, Steam keeps us until we leave below
        gState = St::None;
        Logf("[steam] lobby join abandoned (%s)", why.c_str());
        return;
    }
    LeaveLocked(api, why);
}

bool OpenInviteDialog(std::string &error) {
    std::lock_guard lock(gMutex);
    const Api *api = Get();
    if (!api) {
        error = "Steam not available";
        return false;
    }
    const uint64_t lobby = gLobby;
    if (gState != St::In || !lobby) {
        error = gState == St::Creating ? "the Steam lobby is still being created" : "no Steam lobby";
        return false;
    }
    const bool overlay = api->Utils_IsOverlayEnabled(Utils());
    api->Friends_ActivateGameOverlayInviteDialog(Friends(), lobby);
    Logf("[steam] invite dialog requested (overlay enabled: %s)", overlay ? "yes" : "NO");
    if (!overlay) {
        error = "the Steam overlay is off: friends can still join from their friends list (Join game)";
        return false;
    }
    return true;
}

std::vector<FriendHosting> FriendsHosting() {
    std::lock_guard lock(gMutex);
    const Api *api = Get();
    if (!api)
        return {};
    const ULONGLONG now = GetTickCount64();
    if (now - gHostingAt < 2000 && gHostingAt)
        return gHosting;
    gHostingAt = now;
    gHosting.clear();
    void *fr = Friends();
    void *mm = Matchmaking();
    const uint32_t app = AppId();
    const int n = api->Friends_GetFriendCount(fr, kFriendFlagImmediate);
    int inGame = 0;
    for (int i = 0; i < n && i < 2000; ++i) {
        const uint64_t f = api->Friends_GetFriendByIndex(fr, i, kFriendFlagImmediate);
        FriendGameInfo gi{};
        if (!f || !api->Friends_GetFriendGamePlayed(fr, f, &gi))
            continue;
        if ((gi.gameId & 0xFFFFFF) != app)
            continue;
        ++inGame;
        if (!gi.lobby)
            continue;
        const char *ver = api->Mm_GetLobbyData(mm, gi.lobby, "ho_ver");
        if (!ver || !*ver) {
            auto &at = gRequested[gi.lobby];
            if (now - at > 10000) {
                at = now;
                api->Mm_RequestLobbyData(mm, gi.lobby);
            }
            continue;
        }
        const char *name = api->Friends_GetFriendPersonaName(fr, f);
        gHosting.push_back({gi.lobby, name ? name : "", ver});
    }
    if (gHosting.size() != gHostingLogged) {
        gHostingLogged = gHosting.size();
        Logf("[steam] friends list: %d friend(s) in Hades, %zu hosting Hades Online (names not logged)", inGame,
             gHosting.size());
    }
    return gHosting;
}

bool PeekPendingJoin(PendingJoin &out) {
    std::lock_guard lock(gMutex);
    if (gPending.empty())
        return false;
    out = gPending.back();
    return true;
}

bool TakePendingJoin(PendingJoin &out) {
    std::lock_guard lock(gMutex);
    if (gPending.empty())
        return false;
    out = gPending.back();
    gPending.clear();
    return true;
}

void SetPendingJoin(const PendingJoin &p) {
    std::lock_guard lock(gMutex);
    gPending.clear();
    gPending.push_back(p);
}

void SetDevGateMode(GateMode mode) {
    gGateMode = static_cast<int>(mode);
    Logf("[steam] dev: lobby member check %s", mode == GateMode::Deny ? "FORCED TO FAIL" : "normal");
}

void LeaveOnExit() {
    std::lock_guard lock(gMutex);
    if (gExitDone)
        return;
    gExitDone = true;
    const Api *api = Get();
    if (gLobby && api) {
        LeaveLocked(api, "the game exits");
    } else if (gState == St::Creating && api) {
        Logf("[steam] game exits while the lobby is being created: Steam drops it with the process");
    }
    if (api && gCallbacksRegistered) {
        api->UnregisterCallback(&gCbJoin);
        api->UnregisterCallback(&gCbRich);
        api->UnregisterCallback(&gCbOverlay);
        gCallbacksRegistered = false;
    }
}

void ResetLobbyForTest() {
    std::lock_guard lock(gMutex);
    gInitDone = false;
    gPending.clear();
    gState = St::None;
    gLobby = 0;
    gCall = 0;
    gGateMode = static_cast<int>(GateMode::Lobby);
}

} // namespace ho::steam
