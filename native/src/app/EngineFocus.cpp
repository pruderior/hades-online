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

#include <cstring>

#include "Log.h"
#include "app/Focus.h"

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

void __fastcall HookedScreenUpdate(void *self, float dt) {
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

bool __cdecl HookedHandleMessages() {
    const bool quit = gOrigHandleMessages();
    if (quit || gMinFaulted)
        return quit;
    const int minimized = ReadMinimized();
    const uint64_t now = NowMs(); // QueryPerformanceCounter: GetTickCount64 ticks in ~15.6 ms steps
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
    Logf("[focus] detour on sgg::ScreenManager::Update; RequireFocusToUpdate = %s, window active = %d: while an online "
         "session exists the game keeps running in the background",
         *gRequireFocus ? "true" : "false", ReadWindowActive());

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

} // namespace ho::app::engine
