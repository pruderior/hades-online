// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Game instance number on this PC (DESIGN.md 6.1 decision 21, step 0 / S5).
//
// The shipped game refuses a second process: InitWindow (EngineWin64s.dll)
// calls CreateMutexA(NULL, FALSE, "Local\sg_hades") and, when GetLastError()
// is ERROR_ALREADY_EXISTS, logs "Showing MessageBox: Duplicate E...", shows
// "Hades Already Running" and returns 1 (the process ends). Steam and the
// window class are not involved.
//
// Every HadesOnline.dll claims the lowest free number 1..4 with its own named
// mutex "Local\HadesOnline.Instance.<n>" (held for the process lifetime), so the
// first game on the PC is instance 1 and everything behaves as before. A second
// game (instance >= 2) only gets past the engine's check with the dev switch
// multiinstance.flag: then the engine's CreateMutexA("Local\sg_hades") is
// redirected (in memory, in this process only) to "Local\sg_hades.HadesOnline.<n>".
// Instance >= 2 is a dev-only guest: its log is HadesOnline.<n>.log, it reads the
// dev switches <name>.<n>.flag instead of <name>.flag, its save-file guard is on
// with guest protection forced (its own Profile1..4 files and activeProfile are
// never written), and it never loads a save other than the guest copy.
#pragma once

#include <string>

namespace ho::instance {

// Claims the instance number (idempotent). Called first thing in HadesModInit.
int Claim();
// 1 if Claim() was never called (net_selftest) or this is the first game.
int Number();
// "" for instance 1, ".<n>" otherwise (log and flag file suffix).
std::wstring Suffix();
// Instance >= 2 and multiinstance.flag present: the engine's single-instance
// mutex was redirected. Returns a line for the log.
std::string InstallSecondInstanceBypass(const std::wstring &modDir);
bool BypassActive();
// How often the engine asked for "Local\sg_hades" since the bypass was installed.
int BypassRedirects();
// The flag file name for dev switch `name` in this instance ("loopback" ->
// "loopback.flag" or "loopback.2.flag"); "multiinstance" is shared.
std::wstring FlagFileName(const std::string &name);

// Test helper.
void SetNumberForTest(int n);

} // namespace ho::instance
