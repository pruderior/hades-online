// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "app/GiveUpGate.h"

#include <windows.h>

#include <detours.h>

#include <atomic>

#include "Log.h"

namespace ho::app {

namespace {

using GiveUpFn = void(__fastcall *)(void *self);
GiveUpFn oGiveUp = nullptr;
std::atomic<bool> gOn{false};
std::atomic<uint32_t> gBlocked{0};

void __fastcall HGiveUp(void *self) {
    if (gOn.load()) {
        const uint32_t n = ++gBlocked;
        Logf("[room] pause menu Give Up pressed on a guest: blocked (the host decides when the run ends; #%u)", n);
        return;
    }
    oGiveUp(self);
}

} // namespace

bool InstallGiveUpGate(uint64_t (*resolve)(const char *)) {
    oGiveUp = reinterpret_cast<GiveUpFn>(resolve("sgg::PauseScreen::GiveUpToMainMenu"));
    if (!oGiveUp) {
        Logf("[room] sgg::PauseScreen::GiveUpToMainMenu not found: Give Up is NOT gated on a guest");
        return false;
    }
    LONG rc = DetourTransactionBegin();
    if (rc == NO_ERROR)
        rc = DetourUpdateThread(GetCurrentThread());
    if (rc == NO_ERROR)
        rc = DetourAttach(reinterpret_cast<PVOID *>(&oGiveUp), reinterpret_cast<PVOID>(&HGiveUp));
    if (rc == NO_ERROR)
        rc = DetourTransactionCommit();
    else
        DetourTransactionAbort();
    if (rc != NO_ERROR) {
        Logf("[room] could not hook PauseScreen::GiveUpToMainMenu (error %ld): Give Up is NOT gated", rc);
        oGiveUp = nullptr;
        return false;
    }
    Logf("[room] detour on sgg::PauseScreen::GiveUpToMainMenu: a guest following the host cannot give up");
    return true;
}

void SetGiveUpGate(bool on) {
    if (on != gOn.load())
        Logf("[room] Give Up gate %s", on ? "ON (guest follows the host)" : "OFF");
    gOn = on;
}

bool GiveUpGate() { return gOn.load(); }
uint32_t GiveUpBlocked() { return gBlocked.load(); }

} // namespace ho::app
