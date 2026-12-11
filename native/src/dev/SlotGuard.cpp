// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Dev-only save-slot guard. Active only when a dev switch file is present
// (demo/echo/calibrate/menutest/slotguard .flag). Automated tests on the dev PC
// may use save slot 2 only; slot 1 holds the user's real save.
//
//  * Every file operation on a save file (Profile<N>*.sav*) is logged
//    ("[guard] ..."), which also documents what the game writes into slot 2.
//  * Any operation that could modify or delete a slot-1 save file (CreateFile with
//    write access, DeleteFile, MoveFile*, ReplaceFile, CopyFile onto it) terminates
//    the game BEFORE the call reaches the OS.
//  * sgg::ProfileManager::MarkAsLastLoaded("Profile1") (= slot 1 chosen) also
//    terminates the game once Lua armed the guard (OnlineDevArmSlotGuard(), called
//    when the Online offline test opens the profile screen).
#include "dev/SlotGuard.h"

#include <windows.h>

#include <detours.h>

#include <cstdio>
#include <cstring>
#include <string>

#include "Log.h"
#include "dev/SaveGuardRules.h"

namespace ho::dev {

namespace {

constexpr UINT kKillCode = 0x5107D1E;
bool gInstalled = false;
volatile bool gArmed = false;
int gProtectedSlot = 1;
thread_local int tDepth = 0;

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

[[noreturn]] void Kill(const std::string &what) {
    Logf("[guard] VIOLATION: %s touches save slot %d; terminating the game NOW (exit code 0x%X) before the call "
         "reaches the file system",
         what.c_str(), gProtectedSlot, kKillCode);
    TerminateProcess(GetCurrentProcess(), kKillCode);
    for (;;)
        Sleep(1000);
}

// true = go on with the call
void CheckW(const char *op, LPCWSTR path, bool write) {
    const int slot = SaveSlotOfPath(path);
    if (!slot)
        return;
    if (slot == gProtectedSlot && write)
        Kill(std::string(op) + " " + Narrow(path));
    Logf("[guard] %s %s %s", op, write ? "WRITE" : "read", Narrow(path).c_str());
}

void CheckA(const char *op, LPCSTR path, bool write) {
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

HANDLE WINAPI HCreateFileW(LPCWSTR p, DWORD a, DWORD s, LPSECURITY_ATTRIBUTES sa, DWORD d, DWORD f, HANDLE t) {
    Depth g;
    if (g.outer)
        CheckW("CreateFileW", p, IsWriteOpen(a, d, f));
    return oCreateFileW(p, a, s, sa, d, f, t);
}
HANDLE WINAPI HCreateFileA(LPCSTR p, DWORD a, DWORD s, LPSECURITY_ATTRIBUTES sa, DWORD d, DWORD f, HANDLE t) {
    Depth g;
    if (g.outer)
        CheckA("CreateFileA", p, IsWriteOpen(a, d, f));
    return oCreateFileA(p, a, s, sa, d, f, t);
}
HANDLE WINAPI HCreateFile2(LPCWSTR p, DWORD a, DWORD s, DWORD d, LPCREATEFILE2_EXTENDED_PARAMETERS x) {
    Depth g;
    if (g.outer)
        CheckW("CreateFile2", p, IsWriteOpen(a, d, x ? x->dwFileFlags : 0));
    return oCreateFile2(p, a, s, d, x);
}
BOOL WINAPI HDeleteFileW(LPCWSTR p) {
    Depth g;
    if (g.outer)
        CheckW("DeleteFileW", p, true);
    return oDeleteFileW(p);
}
BOOL WINAPI HDeleteFileA(LPCSTR p) {
    Depth g;
    if (g.outer)
        CheckA("DeleteFileA", p, true);
    return oDeleteFileA(p);
}
BOOL WINAPI HMoveFileExW(LPCWSTR a, LPCWSTR b, DWORD f) {
    Depth g;
    if (g.outer) {
        CheckW("MoveFileExW(from)", a, true);
        CheckW("MoveFileExW(to)", b, true);
    }
    return oMoveFileExW(a, b, f);
}
BOOL WINAPI HMoveFileWithProgressW(LPCWSTR a, LPCWSTR b, LPPROGRESS_ROUTINE r, LPVOID d, DWORD f) {
    Depth g;
    if (g.outer) {
        CheckW("MoveFileWithProgressW(from)", a, true);
        CheckW("MoveFileWithProgressW(to)", b, true);
    }
    return oMoveFileWithProgressW(a, b, r, d, f);
}
BOOL WINAPI HReplaceFileW(LPCWSTR a, LPCWSTR b, LPCWSTR c, DWORD f, LPVOID x, LPVOID y) {
    Depth g;
    if (g.outer) {
        CheckW("ReplaceFileW(replaced)", a, true);
        CheckW("ReplaceFileW(replacement)", b, true);
        CheckW("ReplaceFileW(backup)", c, true);
    }
    return oReplaceFileW(a, b, c, f, x, y);
}
BOOL WINAPI HCopyFileExW(LPCWSTR a, LPCWSTR b, LPPROGRESS_ROUTINE r, LPVOID d, LPBOOL c, DWORD f) {
    Depth g;
    if (g.outer) {
        CheckW("CopyFileExW(from)", a, false);
        CheckW("CopyFileExW(to)", b, true);
    }
    return oCopyFileExW(a, b, r, d, c, f);
}

bool SafeReadName(void *name, std::string &out) {
    __try {
        return ReadEastlString(name, out);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

void SafeCopy(void *dst, const void *src, size_t n) {
    __try {
        std::memcpy(dst, src, n);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
    }
}

void __fastcall HMark(void *self, void *name) {
    std::string s;
    // The PDB says (this, eastl::string*), but in game the second register held
    // 0x17: the function may be static (string in rcx). Try both.
    bool ok = SafeReadName(name, s) && ProfileSlotOfName(s) != 0;
    if (!ok)
        ok = SafeReadName(self, s);
    const int slot = ok ? ProfileSlotOfName(s) : 0;
    if (!ok) {
        uint8_t raw[32]{};
        SafeCopy(raw, name, sizeof(raw));
        char hex[3 * 32 + 1]{};
        for (int i = 0; i < 32; ++i)
            snprintf(hex + 3 * i, 4, "%02x ", raw[i]);
        Logf("[guard] MarkAsLastLoaded: unreadable name argument %p: %s", name, hex);
    }
    Logf("[guard] sgg::ProfileManager::MarkAsLastLoaded('%s') slot %d%s", ok ? s.c_str() : "?", slot,
         gArmed ? " (guard armed)" : "");
    if (gArmed && slot == gProtectedSlot)
        Kill("MarkAsLastLoaded('" + s + "')");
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

bool InstallSlotGuard(uint64_t (*resolve)(const char *)) {
    if (gInstalled)
        return true;
    HMODULE kb = GetModuleHandleW(L"kernelbase.dll");
    if (!kb) {
        Logf("[guard] kernelbase.dll not found; slot guard NOT active");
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
    gInstalled = n > 0;
    Logf("[guard] DEV slot guard %s: %d kernelbase file functions hooked, MarkAsLastLoaded %s; any write to a "
         "Profile%d*.sav* file terminates the game",
         gInstalled ? "ACTIVE" : "NOT active", n, mark ? "hooked" : "NOT hooked", gProtectedSlot);
    return gInstalled;
}

void ArmSlotGuard() {
    if (!gArmed)
        Logf("[guard] armed: choosing profile slot %d now terminates the game", gProtectedSlot);
    gArmed = true;
}

bool SlotGuardActive() { return gInstalled; }

} // namespace ho::dev
