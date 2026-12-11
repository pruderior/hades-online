// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "app/Instance.h"

#include <windows.h>

#include <atomic>

namespace ho::instance {

namespace {
std::atomic<int> gNumber{0};
HANDLE gMutex = nullptr;
} // namespace

int Claim() {
    if (gNumber.load() > 0)
        return gNumber.load();
    for (int n = 1; n <= 4; ++n) {
        wchar_t name[64];
        swprintf_s(name, L"Local\\HadesOnline.Instance.%d", n);
        HANDLE h = CreateMutexW(nullptr, FALSE, name);
        if (!h)
            continue;
        if (GetLastError() == ERROR_ALREADY_EXISTS) {
            CloseHandle(h);
            continue;
        }
        gMutex = h; // held until the process ends
        gNumber = n;
        return n;
    }
    gNumber = 5; // more than 4 games: treated like any instance >= 2
    return 5;
}

int Number() {
    const int n = gNumber.load();
    return n > 0 ? n : 1;
}

std::wstring Suffix() {
    const int n = Number();
    return n == 1 ? std::wstring() : L"." + std::to_wstring(n);
}

std::wstring FlagFileName(const std::string &name) {
    std::wstring w(name.begin(), name.end());
    if (name == "multiinstance")
        return w + L".flag";
    return w + Suffix() + L".flag";
}

void SetNumberForTest(int n) { gNumber = n; }

} // namespace ho::instance
