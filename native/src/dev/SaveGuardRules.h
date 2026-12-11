// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Dev-only save-slot guard (see dev/SlotGuard.cpp): pure rules, shared with
// net_selftest.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace ho::dev {

// Profile slot (1..4) of a Hades save file name, or 0 if the path is not a save
// file. Save files are "Profile<N>*.sav*" (Profile1.sav, Profile1_Temp.sav,
// Profile1.v.sav, Profile1.sav.tmp ...); "Profile1.sjson" (window settings) is
// NOT a save file. Only the last path component is looked at; case-insensitive.
int SaveSlotOfPath(const wchar_t *path);
int SaveSlotOfPath(const char *path);

// Profile slot (1..4) of a profile name as the engine passes it around
// ("Profile2", "Profile2.sav", a full path ...), or 0.
int ProfileSlotOfName(const std::string &name);

// CreateFile access/disposition that can modify or delete the file.
bool IsWriteOpen(uint32_t desiredAccess, uint32_t creationDisposition, uint32_t flags);

// Reads an eastl::basic_string<char>. Accepts the old EASTL layout {char* begin,
// end, capacity} and the newer 24-byte one (heap {char*, size, capacity with top
// bit set} or SSO {char[23], remaining size in the last byte}).
// Returns false if the bytes do not look like a string. No SEH here: callers
// guard the memory access.
bool ReadEastlString(const void *str, std::string &out, size_t maxLen = 512);

} // namespace ho::dev
