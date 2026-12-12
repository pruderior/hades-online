// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// DESIGN.md 6.1 decision 11 rule 3: while an online session exists, the game
// keeps simulating when its window is not the active window.
//
// Engine facts (EngineWin64s.dll / EngineWin64sv.dll, by symbol; see Focus.h):
//   sgg::App::INSTANCE          -> sgg::App*; byte +0x18 = window active
//                                  (WinSubProc: WM_ACTIVATE / WM_ENTERSIZEMOVE)
//   sgg::ConfigOptions::RequireFocusToUpdate (bool, default true)
//   sgg::ScreenManager::Update(this, float): returns right after CheckToasts when
//     !App+0x18 && RequireFocusToUpdate (and no screen 0x2003), i.e. no game
//     update, no Lua update(), no input handling for the world.
// The detour lowers RequireFocusToUpdate for the duration of that call only, and
// only while a session exists and the window is inactive. App::Update (audio
// pause on focus loss) and the render thread keep reading the shipped value
// outside that window of time.
#include "app/EngineFocus.h"

#include <windows.h>

#include <detours.h>

#include <atomic>
#include <cstdio>
#include <cstring>

#include "Log.h"
#include "app/Focus.h"
#include "net/SteamApi.h"
#include "net/SteamLobby.h"

namespace ho::app::engine {

namespace {

using ScreenUpdateFn = void(__fastcall *)(void *self, float dt);
ScreenUpdateFn gOrigScreenUpdate = nullptr;
volatile bool *gRequireFocus = nullptr; // sgg::ConfigOptions::RequireFocusToUpdate
void **gAppInstance = nullptr;          // sgg::App::INSTANCE
constexpr size_t kAppWindowActive = 0x18;
bool gFaultLogged = false;
volatile bool gFaulted = false;

int ReadWindowActive() {
    if (!gAppInstance || gFaulted)
        return -1;
    __try {
        const auto *app = static_cast<const uint8_t *>(*gAppInstance);
        if (!app)
            return -1;
        return app[kAppWindowActive] ? 1 : 0;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        gFaulted = true;
        return -1;
    }
}

// No C++ objects with destructors in here (__try/__finally).
void CallOriginal(void *self, float dt, bool lowered) {
    __try {
        gOrigScreenUpdate(self, dt);
    } __finally {
        if (lowered)
            *gRequireFocus = true;
    }
}

// ---- pause menu during a session (DESIGN.md 6.1 decision 19, 0.4.1) -----------
// Engine facts (EngineWin64s.dll, disassembly by symbol; same in EngineWin64sv.dll):
//   * Player::HandleInput opens the pause menu (ShouldOpenPauseScreen) with
//     new PauseScreen + ScreenManager::AddScreen; the PauseScreen constructor
//     stops the world inline (World::Stop: World.mRunning (+0x00) = 0).
//   * World::Update returns at once while mRunning == 0, and World::Update is
//     what calls ScriptManager::Update (Lua update()): no simulation, no Lua,
//     no session messages ("own main loop paused" in 0.4.0).
//   * PauseScreen::OnExit sets World.mRequestResume (+0x0A); the next
//     Player::HandleInput without a menu on top sets mRunning = 1 again.
//   * Player::HandleInput skips ALL unit input of a player while the top menu
//     screen (ScreenManager::GetTopMenuScreen) has its data byte +0x413 == 0:
//     the local hero gets no input under the pause menu (neutral) - nor would
//     the puppets.
//   * MessageDialog::Update (e.g. a confirmation over the pause menu) calls
//     World::Stop every frame while it is active.
// While a session exists and a PauseScreen (type 0x100003) is on the stack:
// mRunning is set to 1 before every ScreenManager::Update, World::Stop is
// skipped, and Player::HandleInput of a puppet (not engine player 0) runs with
// the top menu's +0x413 = 1 for that call. Without a session nothing changes.
using WorldInstanceFn = void *(__fastcall *)();
using WorldStopFn = void(__fastcall *)(void *world);
using PlayerHandleInputFn = void(__fastcall *)(void *player, float dt, void *handler);
using PmInstanceFn = void *(__fastcall *)();
using GetTypeFn = int(__fastcall *)(void *screen);
WorldInstanceFn gWorldInstance = nullptr;
WorldStopFn gOrigWorldStop = nullptr;
PlayerHandleInputFn gOrigPlayerHandleInput = nullptr;
PmInstanceFn gPmInstance = nullptr;
void *gScreenManager = nullptr; // `this` of ScreenManager::Update
volatile bool gPauseFaulted = false;
bool gPauseFaultLogged = false;
bool gPauseReady = false;
constexpr size_t kWorldRunning = 0x00, kWorldFrame = 0x0C;
constexpr size_t kSmScreensBegin = 0x48, kSmScreensEnd = 0x50;
constexpr size_t kVtGetType = 0x68;
constexpr int kPauseScreenType = 0x100003;
constexpr size_t kMenuAllowsGameplayInput = 0x413;
constexpr size_t kPmPlayers = 0x18;
uint64_t gPuppetInputCalls = 0;

int ScreenType(void *screen) {
    void **vt = *static_cast<void ***>(screen);
    return reinterpret_cast<GetTypeFn>(vt[kVtGetType / sizeof(void *)])(screen);
}

// No C++ objects in here (SEH).
bool PauseScreenPresentUnsafe(void *sm) {
    void **b = *reinterpret_cast<void ***>(static_cast<uint8_t *>(sm) + kSmScreensBegin);
    void **e = *reinterpret_cast<void ***>(static_cast<uint8_t *>(sm) + kSmScreensEnd);
    if (!b || e < b || e - b > 64)
        return false;
    for (void **p = b; p < e; ++p)
        if (*p && ScreenType(*p) == kPauseScreenType)
            return true;
    return false;
}

// The top menu screen as ScreenManager::GetTopMenuScreen(false) finds it.
uint8_t *TopMenuScreenUnsafe(void *sm) {
    void **b = *reinterpret_cast<void ***>(static_cast<uint8_t *>(sm) + kSmScreensBegin);
    void **e = *reinterpret_cast<void ***>(static_cast<uint8_t *>(sm) + kSmScreensEnd);
    if (!b || e < b || e - b > 64)
        return nullptr;
    for (void **p = e; p > b;) {
        --p;
        if (*p && (ScreenType(*p) & 3) == 3)
            return static_cast<uint8_t *>(*p);
    }
    return nullptr;
}

void PausePreUpdate(void *sm) {
    if (!gPauseReady || gPauseFaulted)
        return;
    gScreenManager = sm;
    __try {
        const bool pause = PauseScreenPresentUnsafe(sm);
        auto *world = static_cast<uint8_t *>(gWorldInstance());
        if (!world)
            return;
        int frame = 0;
        std::memcpy(&frame, world + kWorldFrame, sizeof(frame));
        const PauseAction a = NotePauseFrame(pause, world[kWorldRunning] != 0, frame > 0, GetTickCount64());
        if (a == PauseAction::KeepRunning)
            world[kWorldRunning] = 1;
        else if (a == PauseAction::StopShipped)
            gOrigWorldStop(world);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        gPauseFaulted = true;
    }
}

void __fastcall HookedWorldStop(void *world) {
    if (!gPauseFaulted && ShouldBlockWorldStop())
        return;
    gOrigWorldStop(world);
}

uint8_t *PuppetMenuOverride(void *player) {
    __try {
        auto *pm = static_cast<uint8_t *>(gPmInstance());
        if (!pm || !gScreenManager)
            return nullptr;
        void **players = *reinterpret_cast<void ***>(pm + kPmPlayers);
        if (!players || players[0] == player)
            return nullptr; // the local player: no unit input under the menu (as shipped)
        uint8_t *menu = TopMenuScreenUnsafe(gScreenManager);
        if (!menu || menu[kMenuAllowsGameplayInput] != 0)
            return nullptr;
        menu[kMenuAllowsGameplayInput] = 1;
        return menu;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        gPauseFaulted = true;
        return nullptr;
    }
}

void RestoreMenu(uint8_t *menu) {
    __try {
        menu[kMenuAllowsGameplayInput] = 0;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        gPauseFaulted = true;
    }
}

void __fastcall HookedPlayerHandleInput(void *player, float dt, void *handler) {
    uint8_t *menu = nullptr;
    if (!gPauseFaulted && PausedInSession())
        menu = PuppetMenuOverride(player);
    if (menu)
        ++gPuppetInputCalls;
    gOrigPlayerHandleInput(player, dt, handler);
    if (menu)
        RestoreMenu(menu);
}

// ---- back to the main menu (0.6.0) -------------------------------------------
// Engine facts (EngineWin64s.dll disassembly): ScreenManager::GoToMainMenu(this):
// returns at once if a LaunchScreen (0x2003) exists; with a MainMenuScreen
// (0x20003) on the stack it only removes the screens above it; otherwise
// AudioManager::Reset, World::Reset(true), new MainMenuScreen + AddScreen - the
// same steps the pause menu's Give Up lambda takes after its SaveValidCheckpoint.
using GoToMainMenuFn = void(__fastcall *)(void *screenManager);
GoToMainMenuFn gGoToMainMenu = nullptr;
std::atomic<int> gMenuRequest{0}; // 0 none, 1 pending, 2 done
char gMenuWhy[160] = {};
constexpr int kLoadScreenType = 0x4003, kLoadSaveScreenType = 0x10003, kLaunchScreenType = 0x2003,
              kMainMenuScreenType = 0x20003;

// No C++ objects in here (SEH). Returns 1 = called, 0 = not now (retry), -1 = fault.
int TryGoToMainMenuUnsafe(void *sm) {
    __try {
        void **b = *reinterpret_cast<void ***>(static_cast<uint8_t *>(sm) + kSmScreensBegin);
        void **e = *reinterpret_cast<void ***>(static_cast<uint8_t *>(sm) + kSmScreensEnd);
        if (!b || e < b || e - b > 64)
            return 0;
        for (void **p = b; p < e; ++p) {
            if (!*p)
                continue;
            const int t = ScreenType(*p);
            if (t == kLoadScreenType || t == kLoadSaveScreenType || t == kLaunchScreenType)
                return 0;
            if (t == kMainMenuScreenType)
                return 2; // already there
        }
        gGoToMainMenu(sm);
        return 1;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return -1;
    }
}

void MenuPreUpdate(void *sm) {
    if (gMenuRequest.load() != 1 || !gGoToMainMenu)
        return;
    const int r = TryGoToMainMenuUnsafe(sm);
    if (r == 0)
        return;
    gMenuRequest = 2;
    if (r == 1)
        Logf("[focus] back to the main menu (%s): sgg::ScreenManager::GoToMainMenu called", gMenuWhy);
    else if (r == 2)
        Logf("[focus] back to the main menu (%s): the main menu is already open", gMenuWhy);
    else
        Logf("[focus] FAULT in sgg::ScreenManager::GoToMainMenu (%s)", gMenuWhy);
}

void __fastcall HookedScreenUpdate(void *self, float dt) {
    MenuPreUpdate(self);
    PausePreUpdate(self);
    if (gPauseFaulted && !gPauseFaultLogged) {
        gPauseFaultLogged = true;
        Logf("[focus] FAULT in the pause-menu handling; the pause menu pauses the game as shipped from now on");
    }
    const int active = ReadWindowActive();
    bool lowered = false;
    if (active == 0 && SessionActive() && gRequireFocus && *gRequireFocus) {
        *gRequireFocus = false;
        lowered = true;
    }
    NoteFrame(active, lowered, GetTickCount64());
    if (gFaulted && !gFaultLogged) {
        gFaultLogged = true;
        Logf("[focus] FAULT reading sgg::App::INSTANCE; background running DISABLED (the game behaves as shipped)");
    }
    CallOriginal(self, dt, lowered);
}

// ---- minimized window ---------------------------------------------------------
// The Forge's WindowsMain loop (EngineWin64s.dll): handleMessages(); then
//   if (gWindow->minimized) Sleep(1); else pApp->Update(dt) (-> HadesMainApp::Update
//   -> App::UpdateAndDraw -> App::Update + App::Draw, render-thread hand-off).
// gWindow->minimized (WindowsDesc +0x40) is set by WinProc on WM_SIZE/SIZE_MINIMIZED;
// a full-screen game minimises itself on WM_KILLFOCUS (WinSubProc), so a guest
// that clicks another program stops completely (0.3.0 two-PC test). While a
// session exists and the window is minimised, this hook runs the SIMULATION
// part only - sgg::App::Update(dt) - at most every 16 ms after handleMessages:
// screens, world, Lua update(), input (our pad hook), audio manager. Nothing is
// drawn and nothing is handed to the render thread (App::Draw is not called;
// App +0x52 "last sub-step" is cleared for the call so World::StartPreDraw is
// skipped). App +0x4F (running) and +0x54 (initialised) must be set.
using HandleMessagesFn = bool(__cdecl *)();
HandleMessagesFn gOrigHandleMessages = nullptr;
using AppUpdateFn = void(__fastcall *)(void *app, float dt);
AppUpdateFn gAppUpdate = nullptr; // sgg::App::Update (private)
void **gWindowDesc = nullptr;     // gWindow (WindowsDesc*)
constexpr size_t kWindowMinimized = 0x40;
constexpr size_t kAppRunning = 0x4F, kAppLastSubStep = 0x52, kAppInitialized = 0x54, kAppTimeScale = 0x74;
constexpr uint64_t kMinimizedStepMs = 16;
uint64_t gLastMinimizedStepMs = 0;
volatile bool gMinFaulted = false;
bool gMinFaultLogged = false;
bool gWasMinimized = false;
uint64_t gMinimizedSteps = 0;

uint64_t NowMs() {
    static LARGE_INTEGER freq{};
    if (!freq.QuadPart)
        QueryPerformanceFrequency(&freq);
    LARGE_INTEGER c;
    QueryPerformanceCounter(&c);
    return static_cast<uint64_t>(c.QuadPart * 1000 / freq.QuadPart);
}

int ReadMinimized() {
    if (!gWindowDesc || gMinFaulted)
        return -1;
    __try {
        const auto *w = static_cast<const uint8_t *>(*gWindowDesc);
        return w ? (w[kWindowMinimized] ? 1 : 0) : -1;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        gMinFaulted = true;
        return -1;
    }
}

// Returns false if the app is not ready (nothing called).
bool CallAppUpdate(float dtSeconds) {
    __try {
        auto *app = static_cast<uint8_t *>(*gAppInstance);
        if (!app || !app[kAppRunning] || !app[kAppInitialized])
            return false;
        float scale = 1.0f;
        std::memcpy(&scale, app + kAppTimeScale, sizeof(scale));
        if (!(scale > 0.0f && scale < 100.0f))
            scale = 1.0f;
        const uint8_t subStep = app[kAppLastSubStep];
        app[kAppLastSubStep] = 0;
        gAppUpdate(app, dtSeconds * scale);
        app[kAppLastSubStep] = subStep;
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        gMinFaulted = true;
        return false;
    }
}

// 0.5.2: Steam callbacks while minimised. The game calls SteamAPI_RunCallbacks from
// HadesMainApp::Update, which WindowsMain skips while the window is minimised. A
// friend's Steam connection request (P2P signalling) is delivered through that call:
// with the host alone and minimised it never arrived and the friend's join timed out
// after 10 s (two-PC test, 2026-12-11; a full-screen game minimises itself as soon as
// the host switches to another window, e.g. to Steam). So while this PC is in a Steam
// lobby or an online session and minimised, this hook (main thread, like the game's
// own call) runs the callbacks every 50 ms.
using SteamRunCallbacksFn = void(__cdecl *)();
SteamRunCallbacksFn gSteamRunCallbacks = nullptr;
bool gSteamLookupDone = false;
bool gSteamPumping = false;
uint64_t gLastSteamPumpMs = 0;
uint64_t gSteamPumps = 0;
constexpr uint64_t kSteamPumpMs = 50;

bool CallSteamRunCallbacks() {
    __try {
        gSteamRunCallbacks();
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

void PumpSteamWhileMinimised(uint64_t now) {
    if (now - gLastSteamPumpMs < kSteamPumpMs)
        return;
    gLastSteamPumpMs = now;
    if (!steam::Get())
        return;
    if (!SessionActive() && steam::Status().state == "none") {
        gSteamPumping = false;
        return;
    }
    if (!gSteamLookupDone) {
        gSteamLookupDone = true;
        HMODULE m = GetModuleHandleW(L"steam_api64.dll");
        gSteamRunCallbacks = m ? reinterpret_cast<SteamRunCallbacksFn>(GetProcAddress(m, "SteamAPI_RunCallbacks")) : nullptr;
        if (!gSteamRunCallbacks)
            Logf("[focus] SteamAPI_RunCallbacks not found: while minimised, a friend's Steam connection request waits "
                 "until the window is restored");
    }
    if (!gSteamRunCallbacks)
        return;
    if (!CallSteamRunCallbacks()) {
        gSteamRunCallbacks = nullptr;
        Logf("[focus] FAULT in SteamAPI_RunCallbacks while minimised; not called again");
        return;
    }
    ++gSteamPumps;
    if (!gSteamPumping) {
        gSteamPumping = true;
        Logf("[focus] minimised with a Steam lobby or an online session: SteamAPI_RunCallbacks runs every %llu ms from "
             "here (the game's loop skips it while minimised), so a friend's connection request still arrives (%llu "
             "calls so far)",
             static_cast<unsigned long long>(kSteamPumpMs), static_cast<unsigned long long>(gSteamPumps));
    }
}

bool __cdecl HookedHandleMessages() {
    const bool quit = gOrigHandleMessages();
    if (quit || gMinFaulted)
        return quit;
    const int minimized = ReadMinimized();
    const uint64_t now = NowMs(); // QueryPerformanceCounter: GetTickCount64 ticks in ~15.6 ms steps
    if (minimized == 1)
        PumpSteamWhileMinimised(now);
    else
        gSteamPumping = false;
    if (minimized == 1 && SessionActive()) {
        if (!gWasMinimized) {
            gWasMinimized = true;
            gLastMinimizedStepMs = now;
            Logf("[focus] window minimised during an online session: the game keeps simulating (sgg::App::Update every "
                 "%llu ms, nothing drawn)",
                 static_cast<unsigned long long>(kMinimizedStepMs));
        }
        if (now - gLastMinimizedStepMs >= kMinimizedStepMs) {
            float dt = (now - gLastMinimizedStepMs) / 1000.0f;
            if (dt > 0.05f)
                dt = 0.05f; // as WindowsMain clamps long frames
            gLastMinimizedStepMs = now;
            if (CallAppUpdate(dt))
                ++gMinimizedSteps;
        }
    } else if (gWasMinimized && minimized != 1) {
        gWasMinimized = false;
        Logf("[focus] window no longer minimised: %llu simulation steps were run while it was",
             static_cast<unsigned long long>(gMinimizedSteps));
    } else if (gWasMinimized && !SessionActive()) {
        gWasMinimized = false;
        Logf("[focus] session over while minimised: the game pauses as shipped (%llu steps were run)",
             static_cast<unsigned long long>(gMinimizedSteps));
    }
    if (gMinFaulted && !gMinFaultLogged) {
        gMinFaultLogged = true;
        Logf("[focus] FAULT in the minimised-window step; simulation while minimised DISABLED");
    }
    return quit;
}

bool AttachDetour(PVOID *orig, PVOID hook) {
    LONG rc = DetourTransactionBegin();
    if (rc == NO_ERROR)
        rc = DetourUpdateThread(GetCurrentThread());
    if (rc == NO_ERROR)
        rc = DetourAttach(orig, hook);
    if (rc == NO_ERROR)
        rc = DetourTransactionCommit();
    else
        DetourTransactionAbort();
    return rc == NO_ERROR;
}

} // namespace


bool Install(SymbolResolver resolve) {
    const uint64_t update = resolve ? resolve("sgg::ScreenManager::Update") : 0;
    gRequireFocus = reinterpret_cast<volatile bool *>(resolve ? resolve("sgg::ConfigOptions::RequireFocusToUpdate") : 0);
    gAppInstance = reinterpret_cast<void **>(resolve ? resolve("sgg::App::INSTANCE") : 0);
    if (!update || !gRequireFocus || !gAppInstance) {
        Logf("[focus] MISSING symbol(s) (ScreenManager::Update %p, RequireFocusToUpdate %p, App::INSTANCE %p): the game "
             "pauses in the background as shipped",
             reinterpret_cast<void *>(update), const_cast<bool *>(gRequireFocus), static_cast<void *>(gAppInstance));
        return false;
    }
    gOrigScreenUpdate = reinterpret_cast<ScreenUpdateFn>(update);
    LONG rc = DetourTransactionBegin();
    if (rc == NO_ERROR)
        rc = DetourUpdateThread(GetCurrentThread());
    if (rc == NO_ERROR)
        rc = DetourAttach(reinterpret_cast<PVOID *>(&gOrigScreenUpdate), reinterpret_cast<PVOID>(&HookedScreenUpdate));
    if (rc == NO_ERROR)
        rc = DetourTransactionCommit();
    else
        DetourTransactionAbort();
    if (rc != NO_ERROR) {
        gOrigScreenUpdate = nullptr;
        Logf("[focus] could not hook sgg::ScreenManager::Update (error %ld): the game pauses in the background as shipped",
             rc);
        return false;
    }
    SetWindowActiveReader(&ReadWindowActive);
    SetHooked(true);
    gGoToMainMenu = reinterpret_cast<GoToMainMenuFn>(resolve("sgg::ScreenManager::GoToMainMenu"));
    if (!gGoToMainMenu)
        Logf("[focus] sgg::ScreenManager::GoToMainMenu not found: a guest whose host left stays in its game");
    Logf("[focus] detour on sgg::ScreenManager::Update; RequireFocusToUpdate = %s, window active = %d: while an online "
         "session exists the game keeps running in the background",
         *gRequireFocus ? "true" : "false", ReadWindowActive());

    // Decision 19 (optional: without it the pause menu pauses the game as shipped).
    gWorldInstance = reinterpret_cast<WorldInstanceFn>(resolve("sgg::World::Instance"));
    gOrigWorldStop = reinterpret_cast<WorldStopFn>(resolve("sgg::World::Stop"));
    gOrigPlayerHandleInput = reinterpret_cast<PlayerHandleInputFn>(resolve("sgg::Player::HandleInput"));
    gPmInstance = reinterpret_cast<PmInstanceFn>(resolve("sgg::PlayerManager::Instance"));
    if (!gWorldInstance || !gOrigWorldStop || !gOrigPlayerHandleInput || !gPmInstance) {
        Logf("[focus] MISSING World::Instance %p / World::Stop %p / Player::HandleInput %p / PlayerManager::Instance %p: "
             "the pause menu pauses the game as shipped (also online)",
             reinterpret_cast<void *>(gWorldInstance), reinterpret_cast<void *>(gOrigWorldStop),
             reinterpret_cast<void *>(gOrigPlayerHandleInput), reinterpret_cast<void *>(gPmInstance));
    } else if (!AttachDetour(reinterpret_cast<PVOID *>(&gOrigWorldStop), reinterpret_cast<PVOID>(&HookedWorldStop)) ||
               !AttachDetour(reinterpret_cast<PVOID *>(&gOrigPlayerHandleInput),
                             reinterpret_cast<PVOID>(&HookedPlayerHandleInput))) {
        Logf("[focus] could not hook World::Stop / Player::HandleInput: the pause menu pauses the game as shipped");
    } else {
        gPauseReady = true;
        Logf("[focus] detours on World::Stop and Player::HandleInput: during an online session the pause menu does not "
             "stop the world (decision 19); without a session it pauses as shipped");
    }

    // Minimised window (optional: without it a minimised game pauses as shipped).
    const uint64_t hm = resolve("handleMessages");
    gAppUpdate = reinterpret_cast<AppUpdateFn>(resolve("sgg::App::Update"));
    gWindowDesc = reinterpret_cast<void **>(resolve("gWindow"));
    if (!hm || !gAppUpdate || !gWindowDesc) {
        Logf("[focus] MISSING handleMessages %p / sgg::App::Update %p / gWindow %p: a MINIMISED game pauses as shipped",
             reinterpret_cast<void *>(hm), reinterpret_cast<void *>(gAppUpdate), static_cast<void *>(gWindowDesc));
        return true;
    }
    gOrigHandleMessages = reinterpret_cast<HandleMessagesFn>(hm);
    if (!AttachDetour(reinterpret_cast<PVOID *>(&gOrigHandleMessages), reinterpret_cast<PVOID>(&HookedHandleMessages))) {
        gOrigHandleMessages = nullptr;
        Logf("[focus] could not hook handleMessages: a MINIMISED game pauses as shipped");
        return true;
    }
    Logf("[focus] detour on handleMessages (The Forge main loop); minimised now = %d: while an online session exists a "
         "minimised game keeps simulating without drawing",
         ReadMinimized());
    return true;
}

bool RequestMainMenu(const char *why) {
    if (!gGoToMainMenu)
        return false;
    snprintf(gMenuWhy, sizeof(gMenuWhy), "%s", why ? why : "?");
    gMenuRequest = 1;
    Logf("[focus] back to the main menu requested (%s): at the start of the next frame", gMenuWhy);
    return true;
}

int MainMenuRequestState() { return gGoToMainMenu ? gMenuRequest.load() : -1; }

} // namespace ho::app::engine
