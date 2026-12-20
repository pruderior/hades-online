// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "save/EngineSave.h"

#include <windows.h>

#include <detours.h>

#include <cstring>

#include "Log.h"
#include "app/Instance.h"
#include "dev/SlotGuard.h"
#include "save/SaveShare.h"

namespace ho::save::engine {

namespace {

// eastl::basic_string<char, allocator_forge>, 24 bytes (disassembly of
// GetActiveProfile / SetDoLoadName): byte 23 bit 7 set = heap {char*, size,
// capacity|flag}; clear = in place, chars at 0, byte 23 = 23 - size.
constexpr size_t kSso = 23;

uint8_t *gActive = nullptr;          // sgg::ProfileManager::ACTIVE_PROFILE
bool *gValidCheckpoint = nullptr;    // sgg::ConfigOptions::ValidCheckpoint
bool *gEasyMode = nullptr;           // sgg::ConfigOptions::EasyMode
// 0.6.3: this PC's own values of the two options a guest takes over from the host's save, put
// back when guest mode ends (two-PC test 0.6.2: after a session the host's EasyMode = true and
// ValidCheckpoint = false stayed in the engine and the game's exit wrote them into the guest's
// own Profile<n>.sjson).
bool gOwnSaved = false, gOwnEasyMode = false, gOwnValidCheckpoint = false;
void **gDefaultLoadDevice = nullptr; // sgg::ProgressManager::DefaultLoadDevice (set by the save-slot screen)
void **gLocalSaveDevice = nullptr;   // sgg::PlatformService::LocalSaveDevice
using SetDoLoadNameFn = void(__fastcall *)(void *nameByValue);
SetDoLoadNameFn oSetDoLoadName = nullptr; // static sgg::ScriptManager::SetDoLoadName(eastl::string)
bool gReady = false;

bool ReadString(const uint8_t *s, std::string &out) {
    __try {
        if (s[23] & 0x80) {
            const char *p = nullptr;
            uint64_t n = 0;
            std::memcpy(&p, s, 8);
            std::memcpy(&n, s + 8, 8);
            if (!p || n > 4096)
                return false;
            out.assign(p, static_cast<size_t>(n));
            return true;
        }
        if (s[23] > kSso)
            return false;
        out.assign(reinterpret_cast<const char *>(s), kSso - s[23]);
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

void MakeSso(uint8_t *s, const std::string &text) {
    std::memset(s, 0, 24);
    std::memcpy(s, text.data(), text.size());
    s[23] = static_cast<uint8_t>(kSso - text.size());
}

// Only an in-place string is replaced (profile names are short); a heap string
// would need the engine's allocator.
bool WriteActive(const std::string &text) {
    if (!gActive || text.size() > kSso || (gActive[23] & 0x80))
        return false;
    MakeSso(gActive, text);
    return true;
}

bool CallSetDoLoadName(uint8_t *tmp) {
    __try {
        oSetDoLoadName(tmp); // takes ownership of the by-value string (frees the previous name)
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

// Diagnostics: the pending load name (GameplayScreen::Update consumes it).
uint8_t *gDoLoadName = nullptr; // sgg::ScriptManager::DO_LOAD_NAME

void __fastcall HSetDoLoadName(void *nameByValue) {
    std::string name;
    if (ReadString(static_cast<const uint8_t *>(nameByValue), name) && !name.empty()) {
        Logf("[save] engine: SetDoLoadName('%s') (ACTIVE_PROFILE '%s')", name.c_str(), ActiveProfile().c_str());
        if (instance::Number() >= 2 && !IsGuestCopyName(name)) {
            // S5: a second game on this PC is guest-only; it never plays a profile of its own.
            Logf("[guard] VIOLATION: game instance %d is guest-only and was told to load '%s'; terminating the game "
                 "NOW before the load",
                 instance::Number(), name.c_str());
            TerminateProcess(GetCurrentProcess(), 0x5107D1F);
        }
        OnEngineLoadName(name);
    }
    oSetDoLoadName(nameByValue);
}

bool LoadImpl(const std::string &profile, const std::string &file, std::string &error, bool devSlot) {
    if (!gReady) {
        error = "the game's save functions were not found (see HadesOnline.log)";
        return false;
    }
    // (dev slot load, autoslot.flag: the dev slot guard instead, which kills the game on slot 1)
    if (devSlot ? !(dev::FileGuardInstalled() && dev::SlotGuardActive()) : (!dev::FileGuardInstalled() || !dev::GuestProtection())) {
        error = "the save-file guard is not active; refusing to load (this PC's own saves could be written)";
        return false;
    }
    if (profile.size() > kSso || file.size() > kSso) {
        error = "name too long";
        return false;
    }
    const std::string before = ActiveProfile();
    if (!*gLocalSaveDevice) {
        error = "the game has no local save device";
        return false;
    }
    if (!WriteActive(profile)) {
        error = "cannot set the engine profile name (current '" + before + "')";
        return false;
    }
    *gValidCheckpoint = true;
    // The save-slot screen chooses the device it loads from; without it the engine's
    // LoadAsync has none and silently does nothing (found in game, 0.3.0).
    void *const previousDevice = *gDefaultLoadDevice;
    *gDefaultLoadDevice = *gLocalSaveDevice;
    alignas(16) uint8_t tmp[24];
    MakeSso(tmp, file);
    if (!CallSetDoLoadName(tmp)) {
        WriteActive(before);
        error = "SetDoLoadName faulted";
        return false;
    }
    Logf("[save] engine: profile '%s' -> '%s', ValidCheckpoint = true, DefaultLoadDevice %p -> local %p, SetDoLoadName('%s'): "
         "the game loads the copy once the main menu has gone (as after the save-slot screen)",
         before.c_str(), ActiveProfile().c_str(), previousDevice, *gDefaultLoadDevice, file.c_str());
    return true;
}

bool Load(const std::string &profile, const std::string &file, std::string &error) { return LoadImpl(profile, file, error, false); }
bool DevLoad(const std::string &profile, const std::string &file, std::string &error) { return LoadImpl(profile, file, error, true); }

} // namespace

bool UseGuestProfileName(const std::string &why) {
    const std::string before = ActiveProfile();
    if (before == GuestProfileName())
        return true;
    const bool ok = WriteActive(GuestProfileName());
    Logf("[save] engine: profile '%s' -> '%s' (%s)%s", before.c_str(), ActiveProfile().c_str(), why.c_str(),
         ok ? "" : ": FAILED");
    return ok;
}

namespace {

void GuestMode(bool on, const std::string &restore) {
    dev::SetGuestProtection(on);
    if (on && !gOwnSaved && gEasyMode && gValidCheckpoint) {
        gOwnSaved = true;
        gOwnEasyMode = *gEasyMode;
        gOwnValidCheckpoint = *gValidCheckpoint;
        Logf("[save] engine: this PC's own options kept for after the session: EasyMode %s, ValidCheckpoint %s",
             gOwnEasyMode ? "true" : "false", gOwnValidCheckpoint ? "true" : "false");
    }
    if (!on && gOwnSaved && gEasyMode && gValidCheckpoint) {
        gOwnSaved = false;
        Logf("[save] engine: guest mode off: EasyMode %s -> %s, ValidCheckpoint %s -> %s (this PC's own again)",
             *gEasyMode ? "true" : "false", gOwnEasyMode ? "true" : "false", *gValidCheckpoint ? "true" : "false",
             gOwnValidCheckpoint ? "true" : "false");
        *gEasyMode = gOwnEasyMode;
        *gValidCheckpoint = gOwnValidCheckpoint;
    }
    if (on) {
        // 0.6.0 (two-PC finding): a guest that quit the game before the host's save had
        // loaded left the engine's temp file "<own profile>xxxx.tmp" of the options write
        // at exit (ProfileManager::SaveProfile -> ACTIVE_PROFILE.sjson through a temp file;
        // the guard refused the rename, not the temp write). From the moment this PC is a
        // guest the engine profile is the guest copy's, so that write goes to
        // HadesOnline\Guest.sjson; guest mode off puts this PC's own name back.
        UseGuestProfileName("guest mode on");
        return;
    }
    if (!on && dev::GuestProtectionForced()) {
        // Instance 2+: the engine profile stays the guest copy's (its own options file is never written).
        UseGuestProfileName("guest mode off on a guest-only instance");
        return;
    }
    if (!on && !restore.empty() && ActiveProfile() == GuestProfileName()) {
        if (WriteActive(restore))
            Logf("[save] engine: profile '%s' -> '%s'", GuestProfileName().c_str(), restore.c_str());
    }
}

} // namespace

std::string DebugState() {
    std::string dl;
    if (gDoLoadName)
        ReadString(gDoLoadName, dl);
    return "ACTIVE_PROFILE '" + ActiveProfile() + "' DO_LOAD_NAME '" + dl + "' DefaultLoadDevice " +
           (gDefaultLoadDevice && *gDefaultLoadDevice ? "set" : "none");
}

std::string ActiveProfile() {
    std::string s;
    if (gActive && ReadString(gActive, s))
        return s;
    return {};
}

bool Install(uint64_t (*resolve)(const char *)) {
    gActive = reinterpret_cast<uint8_t *>(resolve("sgg::ProfileManager::ACTIVE_PROFILE"));
    gValidCheckpoint = reinterpret_cast<bool *>(resolve("sgg::ConfigOptions::ValidCheckpoint"));
    gEasyMode = reinterpret_cast<bool *>(resolve("sgg::ConfigOptions::EasyMode"));
    gDefaultLoadDevice = reinterpret_cast<void **>(resolve("sgg::ProgressManager::DefaultLoadDevice"));
    gLocalSaveDevice = reinterpret_cast<void **>(resolve("sgg::PlatformService::LocalSaveDevice"));
    oSetDoLoadName = reinterpret_cast<SetDoLoadNameFn>(resolve("sgg::ScriptManager::SetDoLoadName"));
    bool hooked = false;
    if (oSetDoLoadName) {
        LONG rc = DetourTransactionBegin();
        if (rc == NO_ERROR)
            rc = DetourUpdateThread(GetCurrentThread());
        if (rc == NO_ERROR)
            rc = DetourAttach(reinterpret_cast<PVOID *>(&oSetDoLoadName), reinterpret_cast<PVOID>(&HSetDoLoadName));
        if (rc == NO_ERROR)
            rc = DetourTransactionCommit();
        else
            DetourTransactionAbort();
        hooked = rc == NO_ERROR;
        if (!hooked)
            Logf("[save] engine: could not hook SetDoLoadName (error %ld)", rc);
    }
    gReady = gActive && gValidCheckpoint && gEasyMode && gDefaultLoadDevice && gLocalSaveDevice && oSetDoLoadName && hooked;
    gDoLoadName = reinterpret_cast<uint8_t *>(resolve("sgg::ScriptManager::DO_LOAD_NAME"));

    Engine e;
    e.activeProfile = [] { return ActiveProfile(); };
    e.easyMode = [](bool &v) {
        if (!gEasyMode)
            return false;
        v = *gEasyMode;
        return true;
    };
    e.load = &Load;
    e.devLoad = &DevLoad;
    e.guestMode = &GuestMode;
    e.debugState = [] { return DebugState(); };
    SetEngine(std::move(e));
    dev::SetActiveProfileReader([] { return ActiveProfile(); });

    Logf("[save] engine save functions %s: ACTIVE_PROFILE=%p ('%s') ValidCheckpoint=%p EasyMode=%p (%s) "
         "SetDoLoadName=%s; save folder %s",
         gReady ? "ready" : "MISSING (no host save transfer on this PC)", static_cast<void *>(gActive),
         ActiveProfile().c_str(), static_cast<void *>(gValidCheckpoint), static_cast<void *>(gEasyMode),
         gEasyMode ? (*gEasyMode ? "true" : "false") : "?", hooked ? "hooked" : "NOT hooked",
         ToUtf8(SaveDir()).c_str());
    return gReady;
}

} // namespace ho::save::engine
