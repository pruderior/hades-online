// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Save-file guard. Detours on the kernelbase file functions the game's save code
// uses (CreateFile*, DeleteFile*, MoveFile*, ReplaceFileW, CopyFileExW) and on
// sgg::ProfileManager::MarkAsLastLoaded (the function that writes the
// "activeProfile" file with sgg::ProfileManager::ACTIVE_PROFILE).
//
// Release (always installed, inactive until needed): guest protection, DESIGN.md
// 6.1 decision 9. While this PC plays the host's save as the guest
// (SetGuestProtection(true)):
//   * any operation that could modify or delete one of this PC's own profile
//     files (Profile1..4*, see dev/SaveGuardRules.h IsOwnProfileFile) or
//     activeProfile is REFUSED before it reaches the file system: the call fails
//     with ERROR_ACCESS_DENIED and a "[guard] guest: REFUSED ..." line is logged.
//     The game is not stopped; the engine treats it like any failed write.
//   * MarkAsLastLoaded is skipped (activeProfile keeps the guest's own profile).
// With Option A (docs/M1-results.md 0.3.0) nothing should ever hit these refusals:
// the guest's engine profile is "HadesOnline\Guest". They are the safety net.
//
// Dev (a dev switch file is present, devKill): additionally every save-file
// operation is logged ("[guard] ..."), any write to a slot-1 save file
// terminates the game BEFORE the call reaches the OS, and MarkAsLastLoaded with
// ACTIVE_PROFILE = Profile1 terminates the game once Lua armed the guard.
#include "dev/SlotGuard.h"

#include <windows.h>

#include <detours.h>

#include <atomic>
#include <cstdio>
#include <cstring>
#include <string>

#include "Log.h"
#include "dev/SaveGuardRules.h"

namespace ho::dev {

namespace {

constexpr UINT kKillCode = 0x5107D1E;
bool gInstalled = false;
bool gDevKill = false;
volatile bool gArmed = false;
std::atomic<bool> gGuest{false};
std::atomic<bool> gForced{false};
std::string gForcedWhy;
std::function<void(const std::string &)> gForcedMarkHook;
std::atomic<uint64_t> gRefusals{0};
int gProtectedSlot = 1;
thread_local int tDepth = 0;
std::function<std::string()> gActiveProfile;

using CreateFileWFn = HANDLE(WINAPI *)(LPCWSTR, DWORD, DWORD, LPSECURITY_ATTRIBUTES, DWORD, DWORD, HANDLE);
using CreateFileAFn = HANDLE(WINAPI *)(LPCSTR, DWORD, DWORD, LPSECURITY_ATTRIBUTES, DWORD, DWORD, HANDLE);
using CreateFile2Fn = HANDLE(WINAPI *)(LPCWSTR, DWORD, DWORD, DWORD, LPCREATEFILE2_EXTENDED_PARAMETERS);
using DeleteFileWFn = BOOL(WINAPI *)(LPCWSTR);
using DeleteFileAFn = BOOL(WINAPI *)(LPCSTR);
using MoveFileExWFn = BOOL(WINAPI *)(LPCWSTR, LPCWSTR, DWORD);
using MoveFileWithProgressWFn = BOOL(WINAPI *)(LPCWSTR, LPCWSTR, LPPROGRESS_ROUTINE, LPVOID, DWORD);
using ReplaceFileWFn = BOOL(WINAPI *)(LPCWSTR, LPCWSTR, LPCWSTR, DWORD, LPVOID, LPVOID);
using CopyFileExWFn = BOOL(WINAPI *)(LPCWSTR, LPCWSTR, LPPROGRESS_ROUTINE, LPVOID, LPBOOL, DWORD);
using MarkFn = void(__fastcall *)(void *self, void *name);

CreateFileWFn oCreateFileW = nullptr;
CreateFileAFn oCreateFileA = nullptr;
CreateFile2Fn oCreateFile2 = nullptr;
DeleteFileWFn oDeleteFileW = nullptr;
DeleteFileAFn oDeleteFileA = nullptr;
MoveFileExWFn oMoveFileExW = nullptr;
MoveFileWithProgressWFn oMoveFileWithProgressW = nullptr;
ReplaceFileWFn oReplaceFileW = nullptr;
CopyFileExWFn oCopyFileExW = nullptr;
MarkFn oMark = nullptr;

std::string Narrow(LPCWSTR w) { return w ? ToUtf8(std::filesystem::path(w)) : std::string("(null)"); }

// Return addresses of the caller chain as module+offset (diagnostics for a VIOLATION).
std::string CallerChain() {
    void *frames[24] = {};
    const USHORT n = CaptureStackBackTrace(2, 24, frames, nullptr);
    std::string out;
    for (USHORT i = 0; i < n; ++i) {
        HMODULE mod = nullptr;
        char name[MAX_PATH] = "?";
        if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                               static_cast<LPCSTR>(frames[i]), &mod) &&
            mod) {
            char full[MAX_PATH] = {};
            GetModuleFileNameA(mod, full, MAX_PATH);
            const char *slash = std::strrchr(full, '\\');
            strncpy_s(name, slash ? slash + 1 : full, _TRUNCATE);
        }
        char buf[96];
        snprintf(buf, sizeof(buf), "%s%s+0x%llX", i ? " <- " : "", name,
                 static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(frames[i]) - reinterpret_cast<uintptr_t>(mod)));
        out += buf;
    }
    return out;
}

[[noreturn]] void Kill(const std::string &what) {
    Logf("[guard] VIOLATION: %s touches save slot %d; terminating the game NOW (exit code 0x%X) before the call "
         "reaches the file system",
         what.c_str(), gProtectedSlot, kKillCode);
    Logf("[guard] VIOLATION call chain: %s", CallerChain().c_str());
    TerminateProcess(GetCurrentProcess(), kKillCode);
    for (;;)
        Sleep(1000);
}

// Guest protection: true = refuse the call.
template <typename C> bool Refuse(const char *op, const C *path) {
    if (!gGuest.load() || !path || !IsOwnProfileFile(path))
        return false;
    const uint64_t n = ++gRefusals;
    if (n <= 50 || n % 1000 == 0) {
        std::string p;
        if constexpr (sizeof(C) == sizeof(wchar_t))
            p = Narrow(path);
        else
            p = path;
        Logf("[guard] guest: REFUSED %s %s (this PC plays the host's save: its own profile files and activeProfile "
             "are never written; refusal #%llu)",
             op, p.c_str(), static_cast<unsigned long long>(n));
        if (n <= 3)
            Logf("[guard] guest: refusal #%llu call chain: %s", static_cast<unsigned long long>(n), CallerChain().c_str());
    }
    return true;
}

void CheckW(const char *op, LPCWSTR path, bool write) {
    if (!gDevKill)
        return;
    const int slot = SaveSlotOfPath(path);
    if (!slot)
        return;
    if (slot == gProtectedSlot && write)
        Kill(std::string(op) + " " + Narrow(path));
    Logf("[guard] %s %s %s", op, write ? "WRITE" : "read", Narrow(path).c_str());
}

void CheckA(const char *op, LPCSTR path, bool write) {
    if (!gDevKill)
        return;
    const int slot = SaveSlotOfPath(path);
    if (!slot)
        return;
    if (slot == gProtectedSlot && write)
        Kill(std::string(op) + " " + (path ? path : "(null)"));
    Logf("[guard] %s %s %s", op, write ? "WRITE" : "read", path ? path : "(null)");
}

struct Depth {
    bool outer;
    Depth() : outer(tDepth++ == 0) {}
    ~Depth() { --tDepth; }
};

HANDLE Denied() {
    SetLastError(ERROR_ACCESS_DENIED);
    return INVALID_HANDLE_VALUE;
}
BOOL DeniedBool() {
    SetLastError(ERROR_ACCESS_DENIED);
    return FALSE;
}

HANDLE WINAPI HCreateFileW(LPCWSTR p, DWORD a, DWORD s, LPSECURITY_ATTRIBUTES sa, DWORD d, DWORD f, HANDLE t) {
    Depth g;
    if (g.outer) {
        const bool write = IsWriteOpen(a, d, f);
        if (write && Refuse("CreateFileW", p))
            return Denied();
        CheckW("CreateFileW", p, write);
    }
    return oCreateFileW(p, a, s, sa, d, f, t);
}
HANDLE WINAPI HCreateFileA(LPCSTR p, DWORD a, DWORD s, LPSECURITY_ATTRIBUTES sa, DWORD d, DWORD f, HANDLE t) {
    Depth g;
    if (g.outer) {
        const bool write = IsWriteOpen(a, d, f);
        if (write && Refuse("CreateFileA", p))
            return Denied();
        CheckA("CreateFileA", p, write);
    }
    return oCreateFileA(p, a, s, sa, d, f, t);
}
HANDLE WINAPI HCreateFile2(LPCWSTR p, DWORD a, DWORD s, DWORD d, LPCREATEFILE2_EXTENDED_PARAMETERS x) {
    Depth g;
    if (g.outer) {
        const bool write = IsWriteOpen(a, d, x ? x->dwFileFlags : 0);
        if (write && Refuse("CreateFile2", p))
            return Denied();
        CheckW("CreateFile2", p, write);
    }
    return oCreateFile2(p, a, s, d, x);
}
BOOL WINAPI HDeleteFileW(LPCWSTR p) {
    Depth g;
    if (g.outer) {
        if (Refuse("DeleteFileW", p))
            return DeniedBool();
        CheckW("DeleteFileW", p, true);
    }
    return oDeleteFileW(p);
}
BOOL WINAPI HDeleteFileA(LPCSTR p) {
    Depth g;
    if (g.outer) {
        if (Refuse("DeleteFileA", p))
            return DeniedBool();
        CheckA("DeleteFileA", p, true);
    }
    return oDeleteFileA(p);
}
BOOL WINAPI HMoveFileExW(LPCWSTR a, LPCWSTR b, DWORD f) {
    Depth g;
    if (g.outer) {
        if (Refuse("MoveFileExW(from)", a) || Refuse("MoveFileExW(to)", b))
            return DeniedBool();
        CheckW("MoveFileExW(from)", a, true);
        CheckW("MoveFileExW(to)", b, true);
    }
    return oMoveFileExW(a, b, f);
}
BOOL WINAPI HMoveFileWithProgressW(LPCWSTR a, LPCWSTR b, LPPROGRESS_ROUTINE r, LPVOID d, DWORD f) {
    Depth g;
    if (g.outer) {
        if (Refuse("MoveFileWithProgressW(from)", a) || Refuse("MoveFileWithProgressW(to)", b))
            return DeniedBool();
        CheckW("MoveFileWithProgressW(from)", a, true);
        CheckW("MoveFileWithProgressW(to)", b, true);
    }
    return oMoveFileWithProgressW(a, b, r, d, f);
}
BOOL WINAPI HReplaceFileW(LPCWSTR a, LPCWSTR b, LPCWSTR c, DWORD f, LPVOID x, LPVOID y) {
    Depth g;
    if (g.outer) {
        if (Refuse("ReplaceFileW(replaced)", a) || Refuse("ReplaceFileW(replacement)", b) ||
            Refuse("ReplaceFileW(backup)", c))
            return DeniedBool();
        CheckW("ReplaceFileW(replaced)", a, true);
        CheckW("ReplaceFileW(replacement)", b, true);
        CheckW("ReplaceFileW(backup)", c, true);
    }
    return oReplaceFileW(a, b, c, f, x, y);
}
BOOL WINAPI HCopyFileExW(LPCWSTR a, LPCWSTR b, LPPROGRESS_ROUTINE r, LPVOID d, LPBOOL c, DWORD f) {
    Depth g;
    if (g.outer) {
        if (Refuse("CopyFileExW(to)", b))
            return DeniedBool();
        CheckW("CopyFileExW(from)", a, false);
        CheckW("CopyFileExW(to)", b, true);
    }
    return oCopyFileExW(a, b, r, d, c, f);
}

// MarkAsLastLoaded writes sgg::ProfileManager::ACTIVE_PROFILE into the
// "activeProfile" file (local and remote save device). The PDB gives it a
// parameter, but its only caller (ProfileManager::LoadDefault) passes nothing
// usable (rdx was 0x17 in game, M1); the name it writes is ACTIVE_PROFILE.
void __fastcall HMark(void *self, void *name) {
    const std::string active = gActiveProfile ? gActiveProfile() : std::string("?");
    if (gForced.load() && gForcedMarkHook) {
        gForcedMarkHook(active);
        return;
    }
    if (gGuest.load()) {
        Logf("[guard] guest: MarkAsLastLoaded('%s') skipped: activeProfile is not written while this PC plays the host's "
             "save",
             active.c_str());
        return;
    }
    if (gDevKill) {
        const int slot = ProfileSlotOfName(active);
        Logf("[guard] sgg::ProfileManager::MarkAsLastLoaded: ACTIVE_PROFILE '%s' slot %d%s", active.c_str(), slot,
             gArmed ? " (guard armed)" : "");
        if (gArmed && slot == gProtectedSlot)
            Kill("MarkAsLastLoaded('" + active + "')");
    }
    oMark(self, name);
}

template <typename F> bool Attach(F &orig, void *hook, const char *name) {
    if (!orig)
        return false;
    LONG rc = DetourTransactionBegin();
    if (rc == NO_ERROR)
        rc = DetourUpdateThread(GetCurrentThread());
    if (rc == NO_ERROR)
        rc = DetourAttach(reinterpret_cast<PVOID *>(&orig), hook);
    if (rc == NO_ERROR)
        rc = DetourTransactionCommit();
    else
        DetourTransactionAbort();
    if (rc != NO_ERROR) {
        Logf("[guard] could not hook %s (error %ld)", name, rc);
        orig = nullptr;
        return false;
    }
    return true;
}

template <typename F> void HookExport(HMODULE m, F &orig, void *hook, const char *name, int &count) {
    orig = reinterpret_cast<F>(GetProcAddress(m, name));
    if (Attach(orig, hook, name))
        ++count;
}

} // namespace

bool InstallFileGuard(uint64_t (*resolve)(const char *), bool devKill) {
    if (gInstalled)
        return true;
    gDevKill = devKill;
    HMODULE kb = GetModuleHandleW(L"kernelbase.dll");
    if (!kb) {
        Logf("[guard] kernelbase.dll not found; save-file guard NOT active");
        return false;
    }
    int n = 0;
    HookExport(kb, oCreateFileW, reinterpret_cast<void *>(&HCreateFileW), "CreateFileW", n);
    HookExport(kb, oCreateFileA, reinterpret_cast<void *>(&HCreateFileA), "CreateFileA", n);
    HookExport(kb, oCreateFile2, reinterpret_cast<void *>(&HCreateFile2), "CreateFile2", n);
    HookExport(kb, oDeleteFileW, reinterpret_cast<void *>(&HDeleteFileW), "DeleteFileW", n);
    HookExport(kb, oDeleteFileA, reinterpret_cast<void *>(&HDeleteFileA), "DeleteFileA", n);
    HookExport(kb, oMoveFileExW, reinterpret_cast<void *>(&HMoveFileExW), "MoveFileExW", n);
    HookExport(kb, oMoveFileWithProgressW, reinterpret_cast<void *>(&HMoveFileWithProgressW), "MoveFileWithProgressW", n);
    HookExport(kb, oReplaceFileW, reinterpret_cast<void *>(&HReplaceFileW), "ReplaceFileW", n);
    HookExport(kb, oCopyFileExW, reinterpret_cast<void *>(&HCopyFileExW), "CopyFileExW", n);
    oMark = resolve ? reinterpret_cast<MarkFn>(resolve("sgg::ProfileManager::MarkAsLastLoaded")) : nullptr;
    const bool mark = Attach(oMark, reinterpret_cast<void *>(&HMark), "sgg::ProfileManager::MarkAsLastLoaded");
    gInstalled = n == 9 && mark;
    Logf("[guard] save-file guard %s: %d/9 kernelbase file functions hooked, MarkAsLastLoaded %s; guest protection "
         "off until this PC loads a host's save%s",
         gInstalled ? "installed" : "INCOMPLETE", n, mark ? "hooked" : "NOT hooked",
         devKill ? "; DEV: every save-file operation is logged and any write to a Profile1*.sav* file terminates the "
                   "game"
                 : "");
    return gInstalled;
}

void SetActiveProfileReader(std::function<std::string()> reader) { gActiveProfile = std::move(reader); }

void SetGuestProtection(bool on) {
    if (!on && gForced.load()) {
        Logf("[guard] guest protection stays ON (forced: %s)", gForcedWhy.c_str());
        return;
    }
    if (on != gGuest.load())
        Logf("[guard] guest protection %s%s", on ? "ON" : "OFF",
             gInstalled ? "" : " (WARNING: the save-file guard is not fully installed)");
    gGuest = on;
}

void ForceGuestProtection(const std::string &why) {
    gForcedWhy = why;
    gForced = true;
    gGuest = true;
    Logf("[guard] guest protection ON for the whole process (%s)%s", why.c_str(),
         gInstalled ? "" : " (WARNING: the save-file guard is not fully installed)");
}

bool GuestProtectionForced() { return gForced.load(); }
void SetForcedMarkHook(std::function<void(const std::string &active)> hook) { gForcedMarkHook = std::move(hook); }

bool GuestProtection() { return gGuest.load(); }
bool FileGuardInstalled() { return gInstalled; }
uint64_t GuestRefusals() { return gRefusals.load(); }

void ArmSlotGuard() {
    if (!gArmed)
        Logf("[guard] armed: choosing profile slot %d now terminates the game", gProtectedSlot);
    gArmed = true;
}

bool SlotGuardActive() { return gInstalled && gDevKill; }

} // namespace ho::dev
