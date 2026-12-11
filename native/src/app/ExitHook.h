// Hades Online - MIT License, Copyright (c) Hades Online contributors
#pragma once

#include <string>

namespace ho::app {

// Detours ntdll!RtlExitUserProcess (HadesOnline.dll only).
void InstallExitHook();
// What the hook does (also called by net_selftest): stop the dev fake players,
// Bye on the session slot, graceful close. true if a Bye was sent.
bool SayByeOnExit(const std::string &reason);

} // namespace ho::app
