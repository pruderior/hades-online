// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Dev only (multiinstance.flag): lets a second game process past the engine's
// single-instance check (see app/Instance.h). Runs from HadesModInit, i.e. under
// the loader lock before the engine's InitWindow: one Detours transaction on
// kernelbase!CreateMutexA (kernel32!CreateMutexA forwards to it) and
// kernelbase!CreateFileW/A, no threads.
//  * CreateMutexA("Local\sg_hades") -> "Local\sg_hades.HadesOnline.<n>";
//  * the engine's own log: a path whose last component is "Hades.log" is opened
//    as "Hades.<n>.log" in the same folder (without this, instance 2 cannot open
//    Hades.log, which instance 1 holds, and writes no engine log at all).
#include "app/Instance.h"

#include <windows.h>

#include <detours.h>

#include <atomic>
#include <cstdio>
#include <cstring>
#include <cwchar>
#include <string>

namespace ho::instance {

namespace {

using CreateMutexAFn = HANDLE(WINAPI *)(LPSECURITY_ATTRIBUTES, BOOL, LPCSTR);
using CreateFileWFn = HANDLE(WINAPI *)(LPCWSTR, DWORD, DWORD, LPSECURITY_ATTRIBUTES, DWORD, DWORD, HANDLE);
using CreateFileAFn = HANDLE(WINAPI *)(LPCSTR, DWORD, DWORD, LPSECURITY_ATTRIBUTES, DWORD, DWORD, HANDLE);
CreateMutexAFn oCreateMutexA = nullptr;
CreateFileWFn oCreateFileW = nullptr;
CreateFileAFn oCreateFileA = nullptr;
std::atomic<bool> gActive{false};
std::atomic<int> gRedirected{0};
std::atomic<int> gLogRedirects{0};
char gNewName[64] = {};

HANDLE WINAPI HCreateMutexA(LPSECURITY_ATTRIBUTES sa, BOOL owner, LPCSTR name) {
    if (name && std::strcmp(name, "Local\\sg_hades") == 0) {
        ++gRedirected;
        HANDLE h = oCreateMutexA(sa, owner, gNewName);
        if (h && GetLastError() == ERROR_ALREADY_EXISTS)
            return h; // a second game with the same number: let the engine refuse it
        SetLastError(ERROR_SUCCESS);
        return h;
    }
    return oCreateMutexA(sa, owner, name);
}

template <typename C> size_t LastComponent(const std::basic_string<C> &p) {
    const size_t k = p.find_last_of(static_cast<C>('\\')) == std::basic_string<C>::npos
                         ? std::basic_string<C>::npos
                         : p.find_last_of(static_cast<C>('\\'));
    const size_t s = p.find_last_of(static_cast<C>('/'));
    size_t best = std::basic_string<C>::npos;
    if (k != std::basic_string<C>::npos)
        best = k;
    if (s != std::basic_string<C>::npos && (best == std::basic_string<C>::npos || s > best))
        best = s;
    return best == std::basic_string<C>::npos ? 0 : best + 1;
}

bool IsEngineLog(const wchar_t *path) {
    if (!path)
        return false;
    std::wstring p(path);
    return _wcsicmp(p.c_str() + LastComponent(p), L"Hades.log") == 0;
}
bool IsEngineLog(const char *path) {
    if (!path)
        return false;
    std::string p(path);
    return _stricmp(p.c_str() + LastComponent(p), "Hades.log") == 0;
}

HANDLE WINAPI HCreateFileW(LPCWSTR p, DWORD a, DWORD s, LPSECURITY_ATTRIBUTES sa, DWORD d, DWORD f, HANDLE t) {
    if (IsEngineLog(p)) {
        std::wstring w(p);
        w = w.substr(0, LastComponent(w)) + L"Hades" + Suffix() + L".log";
        ++gLogRedirects;
        return oCreateFileW(w.c_str(), a, s, sa, d, f, t);
    }
    return oCreateFileW(p, a, s, sa, d, f, t);
}
HANDLE WINAPI HCreateFileA(LPCSTR p, DWORD a, DWORD s, LPSECURITY_ATTRIBUTES sa, DWORD d, DWORD f, HANDLE t) {
    if (IsEngineLog(p)) {
        std::string w(p);
        w = w.substr(0, LastComponent(w)) + "Hades." + std::to_string(Number()) + ".log";
        ++gLogRedirects;
        return oCreateFileA(w.c_str(), a, s, sa, d, f, t);
    }
    return oCreateFileA(p, a, s, sa, d, f, t);
}

} // namespace

std::string InstallSecondInstanceBypass(const std::wstring &modDir) {
    const int n = Number();
    if (n < 2)
        return "instance 1: the engine's single-instance check is untouched";
    const std::wstring flag = modDir + L"\\multiinstance.flag";
    if (GetFileAttributesW(flag.c_str()) == INVALID_FILE_ATTRIBUTES)
        return "instance " + std::to_string(n) +
               ": no multiinstance.flag, the engine shows 'Hades Already Running' as shipped";
    HMODULE kb = GetModuleHandleW(L"kernelbase.dll");
    oCreateMutexA = kb ? reinterpret_cast<CreateMutexAFn>(GetProcAddress(kb, "CreateMutexA")) : nullptr;
    oCreateFileW = kb ? reinterpret_cast<CreateFileWFn>(GetProcAddress(kb, "CreateFileW")) : nullptr;
    oCreateFileA = kb ? reinterpret_cast<CreateFileAFn>(GetProcAddress(kb, "CreateFileA")) : nullptr;
    if (!oCreateMutexA || !oCreateFileW || !oCreateFileA)
        return "instance " + std::to_string(n) + ": kernelbase functions not found; bypass NOT installed";
    std::snprintf(gNewName, sizeof(gNewName), "Local\\sg_hades.HadesOnline.%d", n);
    LONG rc = DetourTransactionBegin();
    if (rc == NO_ERROR)
        rc = DetourAttach(reinterpret_cast<PVOID *>(&oCreateMutexA), reinterpret_cast<PVOID>(&HCreateMutexA));
    if (rc == NO_ERROR)
        rc = DetourAttach(reinterpret_cast<PVOID *>(&oCreateFileW), reinterpret_cast<PVOID>(&HCreateFileW));
    if (rc == NO_ERROR)
        rc = DetourAttach(reinterpret_cast<PVOID *>(&oCreateFileA), reinterpret_cast<PVOID>(&HCreateFileA));
    if (rc == NO_ERROR)
        rc = DetourTransactionCommit();
    else
        DetourTransactionAbort();
    if (rc != NO_ERROR)
        return "instance " + std::to_string(n) + ": could not hook CreateMutexA/CreateFile (error " +
               std::to_string(rc) + "); bypass NOT installed";
    gActive = true;
    return "instance " + std::to_string(n) + " (DEV multiinstance.flag): the engine's mutex 'Local\\sg_hades' is "
                                             "redirected to '" +
           std::string(gNewName) + "' and its log Hades.log to Hades." + std::to_string(n) +
           ".log in this process (in memory only)";
}

bool BypassActive() { return gActive.load(); }
int BypassRedirects() { return gRedirected.load(); }

} // namespace ho::instance
