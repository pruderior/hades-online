// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// A clean quit says Bye (0.4.0). HadesModStop is never called by the loader,
// so 0.3.x simply died on exit: the other PCs saw "peer disconnected" (Lost)
// once ENet timed out. Every normal exit of the process (the game's Quit, the
// window's close button, exit()) ends in ntdll!RtlExitUserProcess while the
// other threads still run; a detour there sends a Bye on the session slot and
// closes the connection gracefully before the process goes. A crash or
// TerminateProcess never gets here, so the others still see Lost for those.
#include "app/ExitHook.h"

#include <windows.h>

#include <detours.h>

#include <atomic>

#include "Log.h"
#include "input/FakePeer.h"
#include "net/Slots.h"
#include "net/SteamLobby.h"
#include "save/SaveShare.h"

namespace ho::app {

namespace {

using ExitFn = void(NTAPI *)(LONG status);
ExitFn gOrigExit = nullptr;
std::atomic<bool> gExiting{false};

void ByeNow() {
    SayByeOnExit("the game was closed");
    ho::steam::LeaveOnExit();
    // 0.6.0: a guest copy leaves no engine side files (Guest.v.sav*, Guest_Temp.sav*) behind.
    if (save::GetGuestStats().mode)
        save::RemoveGuestExtras("process exit");
}

// 0.5.0: the game calls SteamAPI_Shutdown (sgg::HadesMainApp::Exit) before the
// process exits; Steam connections and the lobby must be closed before that.
using SteamShutdownFn = void(__cdecl *)();
SteamShutdownFn gOrigSteamShutdown = nullptr;

void SafeByeNow() {
    __try {
        ByeNow();
    } __except (EXCEPTION_EXECUTE_HANDLER) {
    }
}

void SafeCloseAll() {
    __try {
        net::CloseAllSlots();
    } __except (EXCEPTION_EXECUTE_HANDLER) {
    }
}

void __cdecl HookedSteamShutdown() {
    if (!gExiting.exchange(true))
        SafeByeNow();
    SafeCloseAll(); // the dev slots too: no Steam call may follow the shutdown
    Logf("[steam] SteamAPI_Shutdown: session closed and lobby left before Steam shuts down");
    gOrigSteamShutdown();
}

void NTAPI HookedExit(LONG status) {
    if (!gExiting.exchange(true))
        SafeByeNow();
    gOrigExit(status);
}

} // namespace

bool SayByeOnExit(const std::string &reason) {
    input::StopAllFakePeers();
    const bool sent = net::SayByeAndClose(net::kSessionSlot, reason);
    Logf("[net] process exit: %s", sent ? "Bye sent on the session, connection closed"
                                        : "no connected session (nothing to say Bye on)");
    return sent;
}

void InstallExitHook() {
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    gOrigExit = ntdll ? reinterpret_cast<ExitFn>(GetProcAddress(ntdll, "RtlExitUserProcess")) : nullptr;
    if (!gOrigExit) {
        Logf("[net] RtlExitUserProcess not found: no Bye on exit");
        return;
    }
    LONG rc = DetourTransactionBegin();
    if (rc == NO_ERROR)
        rc = DetourUpdateThread(GetCurrentThread());
    if (rc == NO_ERROR)
        rc = DetourAttach(reinterpret_cast<PVOID *>(&gOrigExit), reinterpret_cast<PVOID>(&HookedExit));
    if (rc == NO_ERROR)
        rc = DetourTransactionCommit();
    else
        DetourTransactionAbort();
    if (rc != NO_ERROR) {
        Logf("[net] could not hook RtlExitUserProcess (error %ld): no Bye on exit", rc);
        gOrigExit = nullptr;
        return;
    }
    Logf("[net] exit hook installed: a normal quit sends Bye to the other players");

    HMODULE steamApi = GetModuleHandleW(L"steam_api64.dll");
    gOrigSteamShutdown = steamApi ? reinterpret_cast<SteamShutdownFn>(GetProcAddress(steamApi, "SteamAPI_Shutdown")) : nullptr;
    if (!gOrigSteamShutdown) {
        Logf("[steam] SteamAPI_Shutdown not found (Steam not loaded): the lobby is left at process exit only");
        return;
    }
    rc = DetourTransactionBegin();
    if (rc == NO_ERROR)
        rc = DetourUpdateThread(GetCurrentThread());
    if (rc == NO_ERROR)
        rc = DetourAttach(reinterpret_cast<PVOID *>(&gOrigSteamShutdown), reinterpret_cast<PVOID>(&HookedSteamShutdown));
    if (rc == NO_ERROR)
        rc = DetourTransactionCommit();
    else
        DetourTransactionAbort();
    if (rc != NO_ERROR) {
        Logf("[steam] could not hook SteamAPI_Shutdown (error %ld): the lobby is left at process exit only", rc);
        gOrigSteamShutdown = nullptr;
        return;
    }
    Logf("[steam] SteamAPI_Shutdown hooked: Bye, Steam connections closed and lobby left before Steam shuts down");
}

} // namespace ho::app
