// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "app/BugReportGate.h"

#include <windows.h>

#include <detours.h>

#include <atomic>
#include <cstring>
#include <string>

#include "Log.h"

namespace ho::app {

namespace {

using HandleAssertFn = int(__cdecl *)(const char *, const char *, int);
using ReportBugFn = void(__cdecl *)(void *info);
using AppReportBugFn = void *(__fastcall *)(void *self, void *ret, const char *a, const char *b, const char *c, bool d,
                                            bool e);
HandleAssertFn oHandleAssert = nullptr;
ReportBugFn oReportBug = nullptr;
AppReportBugFn oAppReportBug = nullptr;
std::function<bool()> gSuppress;
std::atomic<int> gAsserts{0}, gReports{0}, gSuppressed{0};

size_t SafeLen(const char *s) {
    __try {
        size_t n = 0;
        while (n < 400 && s[n])
            ++n;
        return n;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return static_cast<size_t>(-1);
    }
}

std::string Safe(const char *s) {
    if (!s)
        return "(null)";
    const size_t n = SafeLen(s);
    if (n == static_cast<size_t>(-1))
        return "(unreadable)";
    return std::string(s, n);
}

std::string Chain() {
    void *frames[16] = {};
    const USHORT n = CaptureStackBackTrace(2, 16, frames, nullptr);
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

bool Suppress() { return gSuppress && gSuppress(); }

int __cdecl HHandleAssert(const char *a, const char *b, int line) {
    const int n = ++gAsserts;
    const bool drop = Suppress();
    if (n <= 20)
        Logf("[bugreport] engine assert #%d '%s' (%s:%d)%s; call chain %s", n, Safe(a).c_str(), Safe(b).c_str(), line,
             drop ? ": the bug reporter is NOT called (online session / dev)" : "", Chain().c_str());
    if (drop) {
        ++gSuppressed;
        return 0;
    }
    return oHandleAssert(a, b, line);
}

void __cdecl HReportBug(void *info) {
    const int n = ++gReports;
    const bool drop = Suppress();
    Logf("[bugreport] bug report #%d%s; call chain %s", n,
         drop ? " suppressed (online session / dev: the bug reporter touches the save folder)" : "", Chain().c_str());
    if (drop) {
        ++gSuppressed;
        return;
    }
    oReportBug(info);
}

void *__fastcall HAppReportBug(void *self, void *ret, const char *a, const char *b, const char *c, bool d, bool e) {
    Logf("[bugreport] sgg::App::ReportBug('%s', '%s', '%s', %d, %d); call chain %s", Safe(a).c_str(), Safe(b).c_str(),
         Safe(c).c_str(), d ? 1 : 0, e ? 1 : 0, Chain().c_str());
    return oAppReportBug(self, ret, a, b, c, d, e);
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
        Logf("[bugreport] could not hook %s (error %ld)", name, rc);
        orig = nullptr;
        return false;
    }
    return true;
}

} // namespace

void InstallBugReportGate(uint64_t (*resolve)(const char *), std::function<bool()> suppress) {
    gSuppress = std::move(suppress);
    HMODULE nat = GetModuleHandleW(L"BasecampBugReporter.Native.dll");
    oHandleAssert = nat ? reinterpret_cast<HandleAssertFn>(
                              GetProcAddress(nat, "?HandleAssert@BasecampBugReporterNative@@YAHPEBD0H@Z"))
                        : nullptr;
    oReportBug = nat ? reinterpret_cast<ReportBugFn>(
                           GetProcAddress(nat, "?ReportBug@BasecampBugReporterNative@@YAXPEAUBugReportInfo@sgg@@@Z"))
                     : nullptr;
    oAppReportBug = reinterpret_cast<AppReportBugFn>(resolve("sgg::App::ReportBug"));
    const bool a = Attach(oHandleAssert, reinterpret_cast<void *>(&HHandleAssert), "BasecampBugReporterNative::HandleAssert");
    const bool r = Attach(oReportBug, reinterpret_cast<void *>(&HReportBug), "BasecampBugReporterNative::ReportBug");
    const bool p = Attach(oAppReportBug, reinterpret_cast<void *>(&HAppReportBug), "sgg::App::ReportBug");
    Logf("[bugreport] bug reporter gate: HandleAssert %s, ReportBug %s, App::ReportBug %s (calls are logged; while an "
         "online session or a dev switch is active the reporter is not called)",
         a ? "hooked" : "NOT hooked", r ? "hooked" : "NOT hooked", p ? "hooked" : "NOT hooked");
}

} // namespace ho::app
