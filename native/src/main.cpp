// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Entry points called by HadesModCore (upstream HadesModLoader, MIT).
// Note: HadesModCore loads mods from its own DllMain, so HadesModInit runs
// under the loader lock: keep it trivial (no threads, no shell calls). All real
// initialisation happens on the first HadesModLuaCreated (game thread):
//   1. bind the engine-Lua shim from the engine PDB (all-or-nothing);
//   2. resolve the ported CoopMod engine symbols;
//   3. select the input frame source from the switch files and install the
//      sgg::GamePadState::Update detour.
#include <windows.h>

#include <cstdint>
#include <fstream>
#include <sstream>
#include <string>

#include "lua/LuaApi.h" // declares `struct lua_State` before HadesModApi.h's `class lua_State`

#include <detours.h>

#pragma warning(push)
#pragma warning(disable : 4099) // HadesModApi.h forward-declares lua_State as class
#include "HadesModApi.h"
#pragma warning(pop)

#pragma warning(push)
#pragma warning(disable : 4100 4245) // ported upstream CoopMod headers (kept close to upstream)
#include "HookTable.h"
#include "CoopContext.h"
#pragma warning(pop)
#include "Log.h"
#include "app/EngineFocus.h"
#include "app/Focus.h"
#include "app/ExitHook.h"
#include "app/BugReportGate.h"
#include "app/GiveUpGate.h"
#include "app/Instance.h"
#include "dev/SlotGuard.h"
#include "input/EngineInput.h"
#include "input/InputModule.h"
#include "lua/LuaBindings.h"
#include "menu/PauseMenuButton.h"
#include "net/CompositeTransport.h"
#include "net/Slots.h"
#include "net/SteamApi.h"
#include "net/SteamLobby.h"
#include "net/SteamTransport.h"
#include "save/EngineSave.h"
#include "save/SaveShare.h"

namespace {

const IModApi *gModApi = nullptr;
std::string gInstanceLine;
int gLuaStateCount = 0;
bool gLuaShimOk = false;

std::filesystem::path OwnDirectory() {
    HMODULE self = nullptr;
    GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                       reinterpret_cast<LPCWSTR>(&OwnDirectory), &self);
    wchar_t buf[MAX_PATH * 2]{};
    GetModuleFileNameW(self, buf, static_cast<DWORD>(std::size(buf)));
    return std::filesystem::path(buf).parent_path();
}

const char *VariantName(eGameVariant v) {
    switch (v) {
    case eGameVariant::VULKAN: return "Vulkan (x64Vk)";
    case eGameVariant::DX12: return "DirectX (x64)";
    case eGameVariant::x86: return "x86";
    default: return "unknown";
    }
}

// Game build fingerprint for the session handshake, independent of the
// renderer (DX and Vulkan players can play together): FNV-1a 64 of
// Content\Scripts\checksums.txt, which ships with every game update.
std::string GameBuildFingerprint(const std::filesystem::path &modDir) {
    const auto file = modDir.parent_path().parent_path() / L"Scripts" / L"checksums.txt";
    std::ifstream in(file, std::ios::binary);
    if (!in)
        return "unknown";
    std::ostringstream ss;
    ss << in.rdbuf();
    const std::string data = ss.str();
    uint64_t h = 1469598103934665603ull;
    for (unsigned char c : data) {
        h ^= c;
        h *= 1099511628211ull;
    }
    char buf[48];
    snprintf(buf, sizeof(buf), "scripts-%016llx", static_cast<unsigned long long>(h));
    return buf;
}

uint64_t __cdecl Resolve(const char *name) {
    return (gModApi && gModApi->GetSymbolAddress) ? gModApi->GetSymbolAddress(name) : 0;
}

// ---------------------------------------------------------------- native tick
// The game's Lua update() is not called while the main menu is shown (M1
// finding), so the session would never be ticked there. The input hook calls
// the Lua global HadesOnlineNativeTick() at most kNativeTickMs apart instead.
// The state pointer comes from HadesModLuaCreated and is dropped by a detour on
// the engine's lua_close, so a destroyed state is never touched.
constexpr ULONGLONG kNativeTickMs = 30;
lua_State *gTickState = nullptr;
bool gNativeTickEnabled = false; // see NativeTick()
ULONGLONG gLastNativeTick = 0;
bool gNativeTickLoggedError = false;
DWORD gLuaThreadId = 0; // thread of the last HadesModLuaCreated (the game thread)

using LuaCloseFn = void(__cdecl *)(lua_State *);
LuaCloseFn gOrigLuaClose = nullptr;

void __cdecl HookedLuaClose(lua_State *L) {
    if (L == gTickState) {
        gTickState = nullptr;
        gNativeTickEnabled = false;
        ho::Logf("[tick] engine lua_close(%p): native tick paused until the next Lua state", static_cast<void *>(L));
    }
    gOrigLuaClose(L);
}

void InstallLuaCloseHook() {
    gOrigLuaClose = reinterpret_cast<LuaCloseFn>(Resolve("lua_close"));
    if (!gOrigLuaClose) {
        ho::Logf("[tick] lua_close not found: native tick DISABLED");
        return;
    }
    LONG rc = DetourTransactionBegin();
    if (rc == NO_ERROR)
        rc = DetourUpdateThread(GetCurrentThread());
    if (rc == NO_ERROR)
        rc = DetourAttach(reinterpret_cast<PVOID *>(&gOrigLuaClose), reinterpret_cast<PVOID>(&HookedLuaClose));
    if (rc == NO_ERROR)
        rc = DetourTransactionCommit();
    else
        DetourTransactionAbort();
    if (rc != NO_ERROR) {
        ho::Logf("[tick] could not hook lua_close (error %ld): native tick DISABLED", rc);
        gOrigLuaClose = nullptr;
        return;
    }
    ho::Logf("[tick] lua_close hooked; native tick every %llu ms via HadesOnlineNativeTick() while Lua enables it "
             "(main menu only)",
             kNativeTickMs);
}

// M1 in-run finding: while a save loads, the engine runs Lua on its map-loading
// thread; a native tick on the main thread at the same time corrupted the Lua
// state (crash in luaH_set). So the native tick is OFF for every new Lua state
// and only runs while Lua switched it on with OnlineNativeTick(true) - done when
// the main menu screen opens, where update() is not called. In a run update()
// drives the ticker (and switches the native tick off).

void NativeTick() {
    lua_State *L = gTickState;
    if (!L || !gOrigLuaClose || !gNativeTickEnabled)
        return;
    const ULONGLONG now = GetTickCount64();
    if (now - gLastNativeTick < kNativeTickMs)
        return;
    gLastNativeTick = now;
    const int top = lua_gettop(L);
    lua_getglobal(L, "HadesOnlineNativeTick");
    if (lua_type(L, -1) == LUA_TFUNCTION) {
        if (lua_pcall(L, 0, 0, 0) != LUA_OK && !gNativeTickLoggedError) {
            gNativeTickLoggedError = true;
            const char *msg = lua_tostring(L, -1);
            ho::Logf("[tick] HadesOnlineNativeTick error: %s", msg ? msg : "?");
        }
    }
    lua_settop(L, top);
}

// 0.6.7 pause menu button (menu/PauseMenuButton.h): the game's Lua state, only
// on the thread that created it and only while the lua_close detour can tell us
// that it was closed (same rule as the native tick).
lua_State *PauseMenuLuaState() {
    if (!gOrigLuaClose || !gTickState || GetCurrentThreadId() != gLuaThreadId)
        return nullptr;
    return gTickState;
}

void FrameTick() {
    ho::steam::LobbyTick(); // 0.5.0: lobby call results, joinable, relay status (throttled inside)
    NativeTick();
}

void FirstLuaStateInit() {
    ho::Log::Open(ho::Log::DefaultPath());
    ho::lua::BindingConfig cfg;
    cfg.modDir = OwnDirectory();
    cfg.gameVariant = gModApi ? VariantName(gModApi->gameVariant) : "unknown";
    cfg.gameBuild = GameBuildFingerprint(cfg.modDir);
    ho::lua::SetConfig(cfg);
    ho::Logf("HadesOnline %s loaded; game variant %s; game build %s; pid %lu; mod dir %s", HO_VERSION,
             cfg.gameVariant.c_str(), cfg.gameBuild.c_str(), GetCurrentProcessId(), ho::ToUtf8(cfg.modDir).c_str());
    ho::Logf("log file: %s", ho::ToUtf8(ho::Log::CurrentPath()).c_str());
    ho::Logf("[instance] game instance %d on this PC: %s%s", ho::instance::Number(), gInstanceLine.c_str(),
             ho::instance::BypassActive()
                 ? (" (engine asked for the mutex " + std::to_string(ho::instance::BypassRedirects()) + " time(s))").c_str()
                 : "");

    // 1. engine-Lua shim (DESIGN.md 6.1 decision 1)
    std::vector<std::string> missing;
    gLuaShimOk = ho::lua::BindApi(&Resolve, missing);
    if (gLuaShimOk) {
        ho::Logf("[shim] engine Lua API: all %zu symbols resolved from the engine PDB (e.g. lua_pcallk=%p)",
                 ho::lua::ApiSlots().size(), reinterpret_cast<void *>(ho::lua::g_api.pcallk));
    } else {
        std::string list;
        for (const auto &m : missing)
            list += (list.empty() ? "" : ", ") + m;
        ho::Logf("[shim] FATAL: %zu engine Lua symbol(s) missing: %s", missing.size(), list.c_str());
        ho::Logf("[shim] HadesOnline is DISABLED for this game session (no Lua functions registered, no hooks)");
        return;
    }

    // 2. ported CoopMod engine symbols
    missing.clear();
    if (HookTable::Instance().Init(&Resolve, missing)) {
        ho::Logf("[coop] all %d engine symbols resolved; players vector resize %s (%s)", 15,
                 HookTable::Instance().PlayerVector_Resize ? "found" : "MISSING",
                 HookTable::Instance().PlayerVector_Resize ? "up to 4 players" : "at most 2 players");
    } else {
        std::string list;
        for (const auto &m : missing)
            list += (list.empty() ? "" : ", ") + m;
        ho::Logf("[coop] ERROR: missing engine symbol(s): %s; Coop* functions will return false", list.c_str());
    }

    // 3. remote input: frame source from the switch files, then the detour
    auto &input = ho::input::InputModule::Instance();
    std::string content;
    if (ho::lua::ReadFlag("demo", content)) {
        input.SetSource(ho::input::Source::Demo);
        ho::Logf("[input] demo.flag present: DEMO DRIVER feeds the virtual slot (dev switch)");
    } else if (ho::lua::ReadFlag("echo", content)) {
        const auto opt = ho::input::ParseEchoOptions(content);
        input.SetSource(ho::input::Source::Echo, opt);
        ho::Logf("[input] echo.flag present: ECHO MODE (delay %u ms, loss %u%%, port %u) (dev switch)", opt.delayMs,
                 opt.lossPercent, opt.port);
    } else {
        input.SetSource(ho::input::Source::Network);
    }
    if (ho::lua::ReadFlag("calibrate", content))
        input.SetCalibrate(true);
    // Save-file guard (dev/SlotGuard.cpp): always installed for the guest
    // protection of DESIGN.md 6.1 decision 9 (inactive until this PC plays a
    // host's save). Whenever any dev switch is present (automated tests), slot 1
    // (the user's real save) must also never be written or chosen.
    bool devKill = false;
    for (const char *flag : {"demo", "echo", "calibrate", "menutest", "slotguard", "goto", "savetest", "noloadout",
                             "loopback", "diag", "puppetpos", "steamtest", "lobbyprivate", "lobby", "multiinstance",
                             "autopilot", "devdown", "bgrun", "autoslot"}) {
        if (ho::lua::ReadFlag(flag, content)) {
            devKill = true;
            break;
        }
    }
    // A second game on this PC only exists with the dev switch multiinstance.flag:
    // its guard always kills on a slot-1 write, and it is guest-only (S5).
    const bool guestOnly = ho::instance::Number() >= 2;
    if (guestOnly)
        devKill = true;
    ho::dev::InstallFileGuard(&Resolve, devKill);
    if (guestOnly)
        ho::dev::ForceGuestProtection(
            "game instance " + std::to_string(ho::instance::Number()) +
            " is a guest-only dev instance: its own Profile1..4 files and activeProfile are never written");
    // Save transfer: the guest's copy lives next to the game's own saves.
    ho::save::SetSaveDir(ho::Log::DefaultPath().parent_path());
    ho::save::engine::Install(&Resolve);
    if (guestOnly) {
        // The engine's start-up LoadDefault names this PC's last profile (activeProfile); a guest-only
        // instance switches to the guest copy's name there, so every options/save file it writes later is
        // HadesOnline\Guest.* (0.5.0 test: the options write at exit to Profile1*.tmp was refused and the
        // process hung on exit).
        ho::dev::SetForcedMarkHook([](const std::string &active) {
            ho::Logf("[guard] guest-only instance: MarkAsLastLoaded('%s') skipped (activeProfile not written)",
                     active.c_str());
            ho::save::engine::UseGuestProfileName("guest-only instance at start-up");
        });
    }
    ho::net::SetRawSink([](int slot, uint32_t peer, const uint8_t *data, size_t size) {
        ho::input::InputModule::Instance().OnRawPacket(slot, peer, data, size);
    });
    const bool hooked = ho::input::engine::Install(&Resolve, HookTable::Instance().PlayerManager_Instance);
    ho::lua::SetInputHooked(hooked);
    if (hooked) {
        InstallLuaCloseHook();
        ho::input::engine::SetFrameCallback(&FrameTick);
    }
    // 0.5.0 (DESIGN.md 6.1 decision 20): every slot gets ENet + Steam behind one
    // transport; the Steam lobby state is native. The session counts as active
    // while the session slot has a transport-level connection (wakes the world
    // under the pause menu / in the background for a joiner).
    ho::net::SetTransportFactory([] {
        return ho::net::CreateCompositeTransport(ho::net::CreateEnetTransport(), ho::net::CreateSteamTransport());
    });
    ho::steam::LobbyInit(&ho::lua::ReadFlag);
    ho::steam::Get(); // logs "Steam API available" or why not
    ho::app::SetConnectionProbe([] {
        const ho::net::ITransport *t = ho::net::FindSlotTransport(ho::net::kSessionSlot);
        return t && t->GetState() == ho::net::TransportState::Connected;
    });
    // DESIGN.md 6.1 decision 11 rule 3: keep running in the background while an
    // online session exists (Lua switches it with OnlineBackgroundRun).
    ho::app::engine::Install(&Resolve);
    // DEV (bgrun.flag, one-PC tests): keep running in the background from the start, also at the main menu, so
    // a test needs no window in front (before, the main menu stood still until the window was focused).
    if (ho::lua::ReadFlag("bgrun", content)) {
        ho::app::SetSessionActive(true, "dev bgrun.flag");
        ho::Log::Write("DEV switch active: bgrun.flag (the game runs in the background from the start)");
    }
    // 0.4.0: a normal quit sends Bye (the others read "player left", not "lost").
    ho::app::InstallExitHook();
    // M2 stage 1: a guest cannot give up (the host decides when the run ends).
    ho::app::InstallGiveUpGate(&Resolve);
    // 0.6.7: "Multiplayer settings" in the ESC pause menu while Lua sets OnlinePauseMenuEnabled.
    ho::menu::InstallPauseMenuButton(&Resolve, &PauseMenuLuaState);
    // M2 (0.6.0 finding): the bug reporter deleted Profile1.v.sav during room loads; not while online / dev.
    ho::app::InstallBugReportGate(&Resolve, [] {
        return ho::app::SessionActive() || ho::app::LuaSessionActive() || ho::dev::SlotGuardActive();
    });
}

} // namespace

extern "C" {

__declspec(dllexport) bool __cdecl HadesModInit(const IModApi *modApi) {
    if (!modApi || modApi->version < MOD_API_VERSION)
        return false;
    gModApi = modApi;
    // S5 (DESIGN.md 6.1 decision 21 step 0): which game on this PC this is, and
    // (dev multiinstance.flag only) the second game's way past the engine's
    // single-instance mutex. Must run before the engine's InitWindow.
    const int instance = ho::instance::Claim();
    gInstanceLine = ho::instance::InstallSecondInstanceBypass(OwnDirectory().native());
    ho::Logf("HadesOnline %s: HadesModInit (mod API v%llu); game instance %d on this PC", HO_VERSION,
             static_cast<unsigned long long>(modApi->version), instance);
    return true;
}

__declspec(dllexport) void __cdecl HadesModLuaCreated(lua_State *L) {
    ++gLuaStateCount;
    if (gLuaStateCount == 1)
        FirstLuaStateInit();
    if (!gLuaShimOk) {
        ho::Logf("Lua state #%d created (L=%p): HadesOnline disabled (engine Lua shim not bound)", gLuaStateCount,
                 static_cast<void *>(L));
        return;
    }
    ho::lua::Register(L);
    // OnlineDevArmSlotGuard() -> true if the dev save-slot guard is active (it is
    // armed from then on), false otherwise. Harmless without dev switches.
    lua_register(L, "OnlineDevArmSlotGuard", [](lua_State *Ls) -> int {
        const bool active = ho::dev::SlotGuardActive();
        if (active)
            ho::dev::ArmSlotGuard();
        lua_pushboolean(Ls, active ? 1 : 0);
        return 1;
    });
    // OnlineNativeTick(on): HadesOnlineNativeTick() is called from the input hook
    // only while this is on (reset to off for every new Lua state, see NativeTick).
    // M2 stage 1: OnlineGiveUpGate(on) -> number of Give Up presses blocked so far
    // (on = nil: only read the count).
    lua_register(L, "OnlineGiveUpGate", [](lua_State *Ls) -> int {
        if (lua_type(Ls, 1) == LUA_TBOOLEAN)
            ho::app::SetGiveUpGate(lua_toboolean(Ls, 1) != 0);
        lua_pushnumber(Ls, ho::app::GiveUpBlocked());
        return 1;
    });
    // 0.6.0: OnlineReturnToMainMenu(why) -> true if the engine goes back to the main menu
    // at the start of the next frame (app/EngineFocus.h); OnlineReturnToMainMenu() with no
    // argument -> the request state (0 none, 1 pending, 2 done, -1 not available).
    lua_register(L, "OnlineReturnToMainMenu", [](lua_State *Ls) -> int {
        if (lua_type(Ls, 1) == LUA_TSTRING) {
            lua_pushboolean(Ls, ho::app::engine::RequestMainMenu(lua_tostring(Ls, 1)) ? 1 : 0);
            return 1;
        }
        lua_pushnumber(Ls, ho::app::engine::MainMenuRequestState());
        return 1;
    });
    lua_register(L, "OnlineNativeTick", [](lua_State *Ls) -> int {
        const bool on = lua_toboolean(Ls, 1) != 0;
        if (on != gNativeTickEnabled)
            ho::Logf("[tick] native tick %s", on ? "ON (main menu)" : "OFF");
        gNativeTickEnabled = on;
        return 0;
    });
    CoopContext::GetInstance()->InitLua(L); // Coop* functions (ported from HadesCoopMod)
    gTickState = L;
    gLuaThreadId = GetCurrentThreadId();
    gNativeTickEnabled = false;
    gNativeTickLoggedError = false;
    ho::Logf("Lua state #%d created (L=%p): Online* and Coop* functions registered", gLuaStateCount,
             static_cast<void *>(L));
}

__declspec(dllexport) bool __cdecl HadesModStart() { return true; }

__declspec(dllexport) bool __cdecl HadesModStop() {
    // The detour stays installed (the DLL is never unloaded while the game runs);
    // with capture and injection off it only forwards to the original.
    ho::lua::Shutdown();
    return true;
}

} // extern "C"
