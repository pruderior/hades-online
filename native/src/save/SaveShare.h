// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// "The host's save is the only save" (DESIGN.md 6.1 decision 9), per process:
//  * host: reads the chosen save file and sends it (save/SaveTransfer.h wire),
//    at the moment the host picks a slot (engine hook, see save/EngineSave.cpp)
//    or on request (late join);
//  * guest: assembles and verifies the transfer, stores the copy under a
//    mod-owned name and asks the engine to load it.
//
// The guest's copy lives in <Saved Games>\Hades\HadesOnline\ (a folder the
// game's save-slot screen never enumerates; Steam Cloud syncs only
// "Profile*.sav" in the save folder itself):
//   HadesOnline\Guest.sav     the host's save (later autosaves of the guest's
//                             game go here and to Guest_Temp.sav, Guest.sav.bak*)
//   HadesOnline\Guest.sjson   options: the guest's own ProfileN.sjson + the
//                             host's gameplay options (EasyMode)
// The engine's active profile name is "HadesOnline\Guest" while the guest plays.
//
// Engine access goes through the Engine callbacks (set by HadesOnline.dll;
// net_selftest installs fakes), so this file is shared with the self-test.
#pragma once

#include <cstdint>
#include <filesystem>
#include <functional>
#include <string>
#include <vector>

#include "save/SaveTransfer.h"

namespace ho::save {

struct Engine {
    // Current engine profile name (sgg::ProfileManager::ACTIVE_PROFILE), "" if unknown.
    std::function<std::string()> activeProfile;
    // sgg::ConfigOptions::EasyMode; false if unavailable.
    std::function<bool(bool &easyMode)> easyMode;
    // Makes the engine load `file` (relative to the save folder) as profile `profile`.
    std::function<bool(const std::string &profile, const std::string &file, std::string &error)> load;
    // DEV (autoslot.flag): the same for a slot 2..4 of this PC, allowed only while the dev slot guard is active.
    std::function<bool(const std::string &profile, const std::string &file, std::string &error)> devLoad;
    // Guest protection on/off (no write to Profile1..4 files / activeProfile, no
    // MarkAsLastLoaded); `restoreProfile` = profile name to put back when turning off.
    std::function<void(bool on, const std::string &restoreProfile)> guestMode;
    // One diagnostic line (engine profile, pending load name, ...).
    std::function<std::string()> debugState;
};
const Engine &GetEngine();
void SetEngine(Engine engine);

void SetSaveDir(const std::filesystem::path &dir); // <Documents>\Saved Games\Hades
std::filesystem::path SaveDir();

constexpr const char *kGuestFolder = "HadesOnline";
constexpr const char *kGuestBase = "Guest";
std::string GuestBase();                    // "Guest" (dev instances 3 and 4: "Guest3", "Guest4")
std::string GuestProfileName();             // "HadesOnline\Guest"
std::string GuestSaveFileName();            // "HadesOnline\Guest.sav" (relative to SaveDir)
std::filesystem::path GuestDir();           // <SaveDir>\HadesOnline

// File names the host may send: Profile1..4 (.sav | _Temp.sav), no folders.
bool IsSendableSaveName(const std::string &name);
// "Profile2" / "Profile2.sav" -> "Profile2.sav"
std::string NormalizeSaveName(const std::string &name);

// ------------------------------------------------------------------ host
struct SendInfo {
    Offer offer;
    size_t messages = 0;
    std::string reason;
};
// Reads <SaveDir>\fileName and queues SaveOffer + SaveChunks on transport `slot`.
// Gameplay options: the engine's current ones (the host has that slot's options
// loaded), or with optionsFromFile those written in the slot's ProfileN.sjson
// (dev loopback host: the process runs another profile).
// peer: the transport peer to send to (0 = every connected peer: the host's
// pick-time send). A guest that joins later is sent its own copy (decision 12).
bool SendSaveFile(int slot, const std::string &fileName, const std::string &reason, SendInfo &info,
                  std::string &error, bool optionsFromFile = false, uint32_t peer = 0);
// The newest of <active>.sav / <active>_Temp.sav of the engine's active profile.
bool SendCurrentSave(int slot, const std::string &reason, SendInfo &info, std::string &error, uint32_t peer = 0);

// Pick-time send: while armed and transport `slot` is connected, the slot the
// host chooses on the save-slot screen is sent the moment the engine is told to
// load it (OnEngineLoadName, called from the engine hook).
void ArmHostPick(bool on, int slot);
void OnEngineLoadName(const std::string &doLoadName);

struct HostStats {
    bool armed = false;
    int picks = 0;      // pick-time sends
    int sent = 0;       // transfers queued (any reason)
    std::string lastSource, lastReason, lastError;
    uint64_t lastSize = 0;
    std::string lastSha256;
    uint32_t lastId = 0;
};
HostStats GetHostStats();

// ------------------------------------------------------------------ guest
Receiver &SlotReceiver(int slot); // one receiver per transport slot

struct StoreInfo {
    std::filesystem::path saveFile, optionsFile;
    std::string baseProfile; // whose ProfileN.sjson the options came from
    uint64_t size = 0;
    std::string sha256;
};
// Writes the completed transfer of `slot` to the guest folder (Guest.sav,
// Guest.sjson) and removes older guest files (Guest_Temp.sav, Guest.v.sav).
bool StoreGuestSave(int slot, StoreInfo &info, std::string &error);
// 0.6.0: the engine's side files of the guest copy (checkpoint marker Guest.v.sav and
// its backup Guest.v.sav.bak - written on every InvalidateCheckpoint, i.e. any damage -,
// the room checkpoint Guest_Temp.sav and its backups). Removed when a new copy is stored
// and when the guest mode ends, so only Guest.sav / Guest.sjson and their .bak stay.
// Returns the number of files removed.
int RemoveGuestExtras(const std::string &why);
// Guest protection on (from the moment this PC is the guest of a session):
// remembers the engine's current profile (this PC's own) to put it back later.
void BeginGuestMode();
// Protection on (if not yet), then asks the engine to load the stored copy.
bool LoadGuestSave(std::string &error);
bool DevLoadProfile(int slot, std::string &error); // DEV (autoslot.flag): slot 2..4 without the save-slot screen
// Protection off; puts the engine's previous profile name back.
void EndGuestMode(const std::string &why);

struct GuestStats {
    bool mode = false;
    int stores = 0, loads = 0;
    std::string previousProfile; // the guest's own profile before the switch (never written)
    std::string lastError;
    int leftForOwnSave = 0;      // guest sessions ended because this PC loaded its own save
    std::string leftWhy;         // ... the last reason (Lua acknowledges it, see OnlineGuestLeftAck)
};
GuestStats GetGuestStats();
void AckGuestLeft(); // clears leftWhy

// DESIGN.md 6.1 decision 11 item 5. Called from OnEngineLoadName when the engine
// is told to load a save while this PC is in guest mode: anything but the guest
// copy ends the guest session first (Bye on the session transport slot,
// disconnect, `hook` (Lua bindings: forget the stashed session), guest mode off).
bool IsGuestCopyName(const std::string &doLoadName);
void LeaveGuestSessionForOwnSave(const std::string &file);
void SetGuestLeaveHook(std::function<void(const std::string &why)> hook);

void ResetForTest();

} // namespace ho::save
