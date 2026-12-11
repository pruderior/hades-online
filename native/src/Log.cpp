// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "Log.h"
#include "app/Instance.h"

#include <windows.h>
#include <shlobj.h>

#include <cstdarg>
#include <cstdio>
#include <mutex>
#include <vector>

namespace ho {

namespace {
std::mutex gMutex;
FILE *gFile = nullptr;
std::filesystem::path gPath;
bool gEcho = false;
bool gEverOpened = false;
std::vector<std::string> gPending; // lines written before Open(), flushed on Open()
} // namespace

bool Log::Open(const std::filesystem::path &file) {
    std::lock_guard lock(gMutex);
    if (gFile) {
        fclose(gFile);
        gFile = nullptr;
    }
    std::error_code ec;
    std::filesystem::create_directories(file.parent_path(), ec);
    gFile = _wfsopen(file.c_str(), L"ab", _SH_DENYNO);
    gPath = file;
    gEverOpened = true;
    if (gFile) {
        for (const auto &line : gPending)
            fwrite(line.data(), 1, line.size(), gFile);
        fflush(gFile);
    }
    gPending.clear();
    return gFile != nullptr;
}

std::filesystem::path Log::DefaultPath() {
    std::filesystem::path docs;
    PWSTR raw = nullptr;
    if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_Documents, 0, nullptr, &raw)) && raw) {
        docs = raw;
    } else {
        wchar_t buf[MAX_PATH]{};
        if (GetEnvironmentVariableW(L"USERPROFILE", buf, MAX_PATH))
            docs = std::filesystem::path(buf) / L"Documents";
    }
    if (raw)
        CoTaskMemFree(raw);
    // Instance 2+ (dev multiinstance.flag, app/Instance.h): HadesOnline.<n>.log
    return docs / L"Saved Games" / L"Hades" / (L"HadesOnline" + instance::Suffix() + L".log");
}

std::filesystem::path Log::CurrentPath() {
    std::lock_guard lock(gMutex);
    return gPath;
}

void Log::SetEcho(bool echo) { gEcho = echo; }

void Log::Write(const std::string &text) {
    SYSTEMTIME st;
    GetLocalTime(&st);
    char stamp[64];
    snprintf(stamp, sizeof(stamp), "%04u-%02u-%02u %02u:%02u:%02u.%03u [%5lu] ", st.wYear, st.wMonth, st.wDay,
             st.wHour, st.wMinute, st.wSecond, st.wMilliseconds, GetCurrentThreadId());

    std::lock_guard lock(gMutex);
    if (gFile) {
        fputs(stamp, gFile);
        fwrite(text.data(), 1, text.size(), gFile);
        fputs("\r\n", gFile);
        fflush(gFile);
    } else if (!gEverOpened && gPending.size() < 256) {
        gPending.push_back(std::string(stamp) + text + "\r\n");
    }
    if (gEcho) {
        fputs(stamp, stdout);
        fwrite(text.data(), 1, text.size(), stdout);
        fputs("\n", stdout);
        fflush(stdout);
    }
}

std::string ToUtf8(const std::filesystem::path &p) {
    const std::wstring &w = p.native();
    if (w.empty())
        return {};
    const int n = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
    std::string s(static_cast<size_t>(n), '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), s.data(), n, nullptr, nullptr);
    return s;
}

void Logf(const char *fmt, ...) {
    char buf[2048];
    va_list args;
    va_start(args, fmt);
    vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    Log::Write(buf);
}

} // namespace ho
