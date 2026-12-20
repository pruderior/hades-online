// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "save/SaveShare.h"
#include "app/Instance.h"

#include <windows.h>

#include <array>
#include <fstream>
#include <sstream>

#include "Log.h"
#include "net/ITransport.h"
#include "net/Slots.h"

namespace ho::save {

namespace {

Engine gEngine;
std::filesystem::path gSaveDir;
uint32_t gNextId = 0;

bool gHostArmed = false;
int gHostSlot = 1;
HostStats gHost;

std::array<Receiver, net::kSlotCount> gReceivers;
GuestStats gGuest;
std::function<void(const std::string &)> gGuestLeaveHook;

uint32_t NextId() {
    if (gNextId == 0)
        gNextId = static_cast<uint32_t>((GetTickCount64() & 0xffff) << 8) + 1;
    return gNextId++;
}

bool ReadFile(const std::filesystem::path &path, std::vector<uint8_t> &out, std::string &error) {
    std::error_code ec;
    const auto size = std::filesystem::file_size(path, ec);
    if (ec) {
        error = "cannot read " + ToUtf8(path) + ": " + ec.message();
        return false;
    }
    if (size == 0 || size > kMaxSaveSize) {
        error = ToUtf8(path) + " has " + std::to_string(size) + " bytes";
        return false;
    }
    std::ifstream in(path, std::ios::binary);
    if (!in) {
        error = "cannot open " + ToUtf8(path);
        return false;
    }
    out.resize(static_cast<size_t>(size));
    in.read(reinterpret_cast<char *>(out.data()), static_cast<std::streamsize>(out.size()));
    if (static_cast<uint64_t>(in.gcount()) != size) {
        error = "short read of " + ToUtf8(path);
        return false;
    }
    return true;
}

// Write to <file>.tmp, then replace <file>.
bool WriteFileAtomic(const std::filesystem::path &path, const void *data, size_t size, std::string &error) {
    auto tmp = path;
    tmp += L".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (!out) {
            error = "cannot create " + ToUtf8(tmp);
            return false;
        }
        out.write(static_cast<const char *>(data), static_cast<std::streamsize>(size));
        if (!out) {
            error = "cannot write " + ToUtf8(tmp);
            return false;
        }
    }
    if (!MoveFileExW(tmp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        error = "cannot replace " + ToUtf8(path) + " (error " + std::to_string(GetLastError()) + ")";
        DeleteFileW(tmp.c_str());
        return false;
    }
    return true;
}

std::string Lower(std::string s) {
    for (auto &c : s)
        if (c >= 'A' && c <= 'Z')
            c = static_cast<char>(c - 'A' + 'a');
    return s;
}

Options CurrentOptions() {
    Options o;
    bool easy = false;
    if (gEngine.easyMode && gEngine.easyMode(easy)) {
        o.hasEasyMode = true;
        o.easyMode = easy;
    }
    return o;
}

} // namespace

void SetEngine(Engine engine) { gEngine = std::move(engine); }
const Engine &GetEngine() { return gEngine; }
void SetSaveDir(const std::filesystem::path &dir) { gSaveDir = dir; }
std::filesystem::path SaveDir() { return gSaveDir; }

std::string GuestBase() {
    // 0.6.0: dev-only games 3 and 4 on one PC (four-player tests) each keep their own copy;
    // the first two (and every real PC) use "Guest" as before.
    const int n = ho::instance::Number();
    return n >= 3 ? std::string(kGuestBase) + std::to_string(n) : std::string(kGuestBase);
}
std::string GuestProfileName() { return std::string(kGuestFolder) + "\\" + GuestBase(); }
std::string GuestSaveFileName() { return GuestProfileName() + ".sav"; }
std::filesystem::path GuestDir() { return gSaveDir / kGuestFolder; }

bool IsSendableSaveName(const std::string &name) {
    const std::string n = Lower(name);
    if (n.size() < 12 || n.compare(0, 7, "profile") != 0 || n[7] < '1' || n[7] > '4')
        return false;
    const std::string rest = n.substr(8);
    return rest == ".sav" || rest == "_temp.sav";
}

std::string NormalizeSaveName(const std::string &name) {
    if (Lower(name).find(".sav") != std::string::npos)
        return name;
    return name + ".sav";
}

// ------------------------------------------------------------------ host

bool SendSaveFile(int slot, const std::string &fileName, const std::string &reason, SendInfo &info,
                  std::string &error, bool optionsFromFile, uint32_t peer) {
    if (!IsSendableSaveName(fileName)) {
        error = "not a save slot file: '" + fileName + "'";
        return false;
    }
    if (!net::ValidSlot(slot)) {
        error = "invalid transport slot";
        return false;
    }
    auto *t = net::FindSlotTransport(slot);
    if (!t || t->GetState() != net::TransportState::Connected) {
        error = "not connected";
        return false;
    }
    std::vector<uint8_t> bytes;
    if (!ReadFile(gSaveDir / std::filesystem::path(std::u8string(fileName.begin(), fileName.end())), bytes, error))
        return false;
    Options options = CurrentOptions();
    if (optionsFromFile) {
        std::ifstream in(gSaveDir / (fileName.substr(0, 8) + ".sjson"), std::ios::binary);
        std::ostringstream ss;
        if (in)
            ss << in.rdbuf();
        options = OptionsFromSjson(ss.str());
    }
    info.offer = MakeOffer(NextId(), bytes, fileName, options);
    info.reason = reason;
    const auto messages = EncodeTransfer(info.offer, bytes, 1);
    info.messages = messages.size();
    for (const auto &m : messages) {
        if (!t->Send(peer, net::kChannelReliable, true, m)) {
            error = "transport refused the message (state " + std::string(net::ToString(t->GetState())) + ")";
            gHost.lastError = error;
            return false;
        }
    }
    ++gHost.sent;
    gHost.lastSource = fileName;
    gHost.lastReason = reason;
    gHost.lastSize = info.offer.size;
    gHost.lastSha256 = info.offer.sha256;
    gHost.lastId = info.offer.id;
    gHost.lastError.clear();
    Logf("[save] host: sent %s (%llu bytes, SHA-256 %s, EasyMode %s) as transfer %u in %zu messages on slot %d to %s "
         "(%s)",
         fileName.c_str(), static_cast<unsigned long long>(info.offer.size), info.offer.sha256.c_str(),
         info.offer.options.hasEasyMode ? (info.offer.options.easyMode ? "true" : "false") : "n/a", info.offer.id,
         info.messages, slot, peer == net::kAllPeers ? "every peer" : ("peer " + std::to_string(peer)).c_str(),
         reason.c_str());
    return true;
}

bool SendCurrentSave(int slot, const std::string &reason, SendInfo &info, std::string &error, uint32_t peer) {
    const std::string active = gEngine.activeProfile ? gEngine.activeProfile() : std::string();
    if (active.size() != 8 || !IsSendableSaveName(active + ".sav")) {
        error = "the active profile is '" + active + "', not a save slot";
        return false;
    }
    // The newest of the main save (House) and the room checkpoint (in a run).
    std::string best;
    std::filesystem::file_time_type bestTime{};
    for (const std::string name : {active + ".sav", active + "_Temp.sav"}) {
        std::error_code ec;
        const auto t = std::filesystem::last_write_time(gSaveDir / name, ec);
        if (!ec && (best.empty() || t > bestTime)) {
            best = name;
            bestTime = t;
        }
    }
    if (best.empty()) {
        error = "no save file of " + active + " yet";
        return false;
    }
    return SendSaveFile(slot, best, reason, info, error, false, peer);
}

void ArmHostPick(bool on, int slot) {
    if (on != gHostArmed)
        Logf("[save] host: pick-time save sending %s (transport slot %d)", on ? "ON" : "OFF", slot);
    gHostArmed = on;
    gHostSlot = slot;
    gHost.armed = on;
}

void SetGuestLeaveHook(std::function<void(const std::string &why)> hook) { gGuestLeaveHook = std::move(hook); }

bool IsGuestCopyName(const std::string &doLoadName) {
    return Lower(NormalizeSaveName(doLoadName)) == Lower(GuestSaveFileName());
}

// DESIGN.md 6.1 decision 11 item 5: this PC is the guest and its own save-slot
// screen loads a save that is not the guest copy (Play -> a slot while the
// session is still connected). The guest session ends first, so that the
// player's own game saves as usual: Bye to the host, disconnect, guest mode off
// (guard off, profile name restored), Lua's session forgotten.
void LeaveGuestSessionForOwnSave(const std::string &file) {
    const std::string why = "this PC loads its own save " + file;
    Logf("[save] guest: %s while in guest mode: ending the guest session first (Bye to the host, disconnect, guest "
         "mode off), then the game loads it as usual",
         why.c_str());
    bool byeSent = false;
    if (auto *t = net::FindSlotTransport(net::kSessionSlot); t && t->GetState() == net::TransportState::Connected) {
        const int me = net::LocalPlayer(net::kSessionSlot);
        byeSent = t->Send(net::kAllPeers, net::kChannelReliable, true,
                          EncodeByeMessage(me > 0 ? me : 2, "the guest loads its own save"));
        if (byeSent)
            Sleep(20); // let the Bye leave before the graceful disconnect (as Session:Leave)
    }
    net::CloseSlot(net::kSessionSlot);
    SlotReceiver(net::kSessionSlot).Reset();
    ++gGuest.leftForOwnSave;
    gGuest.leftWhy = why;
    if (gGuestLeaveHook)
        gGuestLeaveHook(why);
    EndGuestMode(why);
    Logf("[save] guest: session ended (%s); guest mode %s; the engine profile is '%s'",
         byeSent ? "Bye sent" : "no connection to say Bye on", gGuest.mode ? "STILL ON" : "off",
         gEngine.activeProfile ? gEngine.activeProfile().c_str() : "?");
}

void OnEngineLoadName(const std::string &doLoadName) {
    if (gGuest.mode && !doLoadName.empty()) {
        if (!IsGuestCopyName(doLoadName))
            LeaveGuestSessionForOwnSave(NormalizeSaveName(doLoadName));
        return; // a guest never sends a save
    }
    if (!gHostArmed || doLoadName.empty())
        return;
    const std::string file = NormalizeSaveName(doLoadName);
    if (!IsSendableSaveName(file)) {
        Logf("[save] host: the engine loads '%s': not a save slot file, nothing sent", doLoadName.c_str());
        return;
    }
    SendInfo info;
    std::string error;
    if (SendSaveFile(gHostSlot, file, "host picked a slot", info, error)) {
        ++gHost.picks;
    } else {
        gHost.lastError = error;
        Logf("[save] host: picked %s but could not send it: %s", file.c_str(), error.c_str());
    }
}

HostStats GetHostStats() { return gHost; }

// ------------------------------------------------------------------ guest

Receiver &SlotReceiver(int slot) { return gReceivers[net::ValidSlot(slot) ? slot - 1 : 0]; }

int RemoveGuestExtras(const std::string &why) {
    if (gSaveDir.empty())
        return 0;
    std::error_code ec;
    if (!std::filesystem::is_directory(GuestDir(), ec))
        return 0;
    const std::string vsav = Lower(GuestBase() + ".v.sav");
    const std::string temp = Lower(GuestBase() + "_Temp.sav");
    int removed = 0;
    std::string names;
    for (const auto &e : std::filesystem::directory_iterator(GuestDir(), ec)) {
        if (!e.is_regular_file(ec))
            continue;
        const std::string name = ToUtf8(e.path().filename());
        const std::string low = Lower(name);
        if (low.rfind(vsav, 0) != 0 && low.rfind(temp, 0) != 0)
            continue;
        if (DeleteFileW(e.path().c_str())) {
            ++removed;
            names += (names.empty() ? "" : ", ") + name;
        }
    }
    if (removed > 0)
        Logf("[save] guest: removed %d side file(s) of the guest copy (%s): %s", removed, why.c_str(), names.c_str());
    return removed;
}

bool StoreGuestSave(int slot, StoreInfo &info, std::string &error) {
    Receiver &r = SlotReceiver(slot);
    if (r.GetState() != Receiver::State::Complete) {
        error = std::string("no complete save (transfer ") + ToString(r.GetState()) + ")";
        return false;
    }
    if (gSaveDir.empty()) {
        error = "save folder unknown";
        return false;
    }
    std::error_code ec;
    std::filesystem::create_directories(GuestDir(), ec);
    if (ec) {
        error = "cannot create " + ToUtf8(GuestDir()) + ": " + ec.message();
        return false;
    }
    // Options: this PC's own options file (read only) + the host's gameplay options.
    std::string base = gGuest.mode ? gGuest.previousProfile
                                   : (gEngine.activeProfile ? gEngine.activeProfile() : std::string());
    if (base == GuestProfileName())
        base = gGuest.previousProfile;
    std::string sjson;
    if (!base.empty() && base.find_first_of("\\/") == std::string::npos) {
        std::ifstream in(gSaveDir / (base + ".sjson"), std::ios::binary);
        if (in) {
            std::ostringstream ss;
            ss << in.rdbuf();
            sjson = ss.str();
        }
    }
    const std::string merged = MergeOptions(sjson, r.CurrentOffer().options);
    info.saveFile = GuestDir() / (GuestBase() + ".sav");
    info.optionsFile = GuestDir() / (GuestBase() + ".sjson");
    info.baseProfile = base;
    info.size = r.Bytes().size();
    info.sha256 = r.CurrentOffer().sha256;
    // Earlier guest files: the engine must not see an older checkpoint next to the new copy.
    RemoveGuestExtras("a new copy is stored");
    if (!WriteFileAtomic(info.saveFile, r.Bytes().data(), r.Bytes().size(), error) ||
        !WriteFileAtomic(info.optionsFile, merged.data(), merged.size(), error)) {
        gGuest.lastError = error;
        return false;
    }
    // Read back and compare with the offer before anything loads it.
    std::vector<uint8_t> check;
    if (!ReadFile(info.saveFile, check, error))
        return false;
    if (Sha256Hex(check.data(), check.size()) != info.sha256) {
        error = "the stored copy differs from the received save";
        gGuest.lastError = error;
        return false;
    }
    ++gGuest.stores;
    Logf("[save] guest: stored the host's save (%llu bytes, SHA-256 %s, from %s) as %s; options %s (this PC's %s "
         "options + host EasyMode %s)",
         static_cast<unsigned long long>(info.size), info.sha256.c_str(), r.CurrentOffer().source.c_str(),
         ToUtf8(info.saveFile).c_str(), ToUtf8(info.optionsFile).c_str(), base.empty() ? "(none)" : base.c_str(),
         r.CurrentOffer().options.hasEasyMode ? (r.CurrentOffer().options.easyMode ? "true" : "false") : "n/a");
    return true;
}

void BeginGuestMode() {
    if (gGuest.mode)
        return;
    const std::string active = gEngine.activeProfile ? gEngine.activeProfile() : std::string();
    if (active != GuestProfileName())
        gGuest.previousProfile = active;
    gGuest.mode = true;
    if (gEngine.guestMode)
        gEngine.guestMode(true, gGuest.previousProfile);
    Logf("[save] guest mode ON: this PC's own profile files ('%s' is the active one) and activeProfile are not written "
         "while this PC is the guest",
         gGuest.previousProfile.c_str());
}

bool LoadGuestSave(std::string &error) {
    if (!gEngine.load || !gEngine.guestMode) {
        error = "engine functions not available";
        return false;
    }
    std::error_code ec;
    if (!std::filesystem::is_regular_file(GuestDir() / (GuestBase() + ".sav"), ec)) {
        error = "no stored guest save";
        return false;
    }
    BeginGuestMode();
    if (!gEngine.load(GuestProfileName(), GuestSaveFileName(), error)) {
        gGuest.lastError = error;
        return false;
    }
    ++gGuest.loads;
    return true;
}

// DEV (autoslot.flag, one-PC tests): the host's game loads save slot 2..4 without the save-slot screen (no mouse
// click, no window in front). Never slot 1 (the user's real save). The engine goes through SetDoLoadName as after
// the screen, so the pick-time save sending and the slot guard see the same load.
bool DevLoadProfile(int slot, std::string &error) {
    if (slot < 2 || slot > 4) {
        error = "dev load: only slots 2..4";
        return false;
    }
    if (!gEngine.devLoad) {
        error = "engine functions not available";
        return false;
    }
    const std::string profile = "Profile" + std::to_string(slot);
    std::error_code ec;
    if (!std::filesystem::is_regular_file(GuestDir().parent_path() / (profile + ".sav"), ec)) {
        error = "no save in slot " + std::to_string(slot);
        return false;
    }
    Logf("[save] DEV autoslot: loading %s without the save-slot screen", profile.c_str());
    return gEngine.devLoad(profile, profile + ".sav", error);
}

void EndGuestMode(const std::string &why) {
    if (!gGuest.mode)
        return;
    gGuest.mode = false;
    if (gEngine.guestMode)
        gEngine.guestMode(false, gGuest.previousProfile);
    Logf("[save] guest mode OFF (%s): engine profile back to '%s'", why.c_str(), gGuest.previousProfile.c_str());
    RemoveGuestExtras("guest mode off");
}

GuestStats GetGuestStats() { return gGuest; }
void AckGuestLeft() { gGuest.leftWhy.clear(); }

void ResetForTest() {
    gHostArmed = false;
    gHost = {};
    gGuest = {};
    for (auto &r : gReceivers)
        r.Reset();
}

} // namespace ho::save
