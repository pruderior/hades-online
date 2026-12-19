// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// [8] The host's save is the only save (DESIGN.md 6.1 decision 9):
//   8a SHA-256, offer validation, chunking, receiver (order, sizes, hash,
//      truncated / corrupt / foreign transfers), options merge, file-name rules;
//   8b the wire messages decode through LuaCodec (what OnlinePoll gives Lua);
//   8c host -> guest over real ENet transports: SendSaveFile, pick-time send,
//      SendCurrentSave, store + load with a fake engine, own profile files never
//      written;
//   8d the Lua state machine (Online.lua + SaveShare.lua + Menu.lua with stubbed
//      game functions): the guest never opens the save-slot screen, shows
//      waiting / loading, re-asks after a damaged transfer and loads; the host
//      opens the save-slot screen and arms the pick-time send.
#include <windows.h>

#include <lua.hpp>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <fstream>
#include <random>
#include <sstream>
#include <string>

#include "Log.h"
#include "TestUtil.h"
#include "dev/SaveGuardRules.h"
#include "lua/LuaBindings.h"
#include "lua/LuaCodec.h"
#include "net/Slots.h"
#include "save/SaveShare.h"
#include "save/SaveTransfer.h"

using ho::test::Check;
namespace fs = std::filesystem;
using namespace ho::save;

namespace {

std::vector<uint8_t> RandomBytes(size_t n, uint32_t seed) {
    std::mt19937 rng(seed);
    std::vector<uint8_t> v(n);
    for (auto &b : v)
        b = static_cast<uint8_t>(rng());
    return v;
}

std::string FileSha(const fs::path &p) {
    std::ifstream in(p, std::ios::binary);
    std::ostringstream ss;
    ss << in.rdbuf();
    const std::string s = ss.str();
    return Sha256Hex(reinterpret_cast<const uint8_t *>(s.data()), s.size());
}

std::string ReadText(const fs::path &p) {
    std::ifstream in(p, std::ios::binary);
    std::ostringstream ss;
    ss << in.rdbuf();
    return ss.str();
}

void WriteBytes(const fs::path &p, const std::vector<uint8_t> &b) {
    std::ofstream out(p, std::ios::binary | std::ios::trunc);
    out.write(reinterpret_cast<const char *>(b.data()), static_cast<std::streamsize>(b.size()));
}

std::string Sha(const std::string &s) { return Sha256Hex(reinterpret_cast<const uint8_t *>(s.data()), s.size()); }

// ------------------------------------------------------------------ 8a
void TestPure() {
    ho::Log::Write("[8a] SHA-256, offer, chunking, receiver, options merge, file-name rules");
    // FIPS 180-4 / NIST test vectors
    Check(Sha("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "sha256('')");
    Check(Sha("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "sha256('abc')");
    Check(Sha("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
              "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
          "sha256(56-byte vector, two-block padding)");
    Check(Sha(std::string(1000000, 'a')) == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0",
          "sha256(10^6 x 'a')");
    int sizes = 0;
    for (size_t n : {size_t(55), size_t(56), size_t(63), size_t(64), size_t(65), size_t(119), size_t(120)}) {
        // incremental reference: hash of n bytes differs from n-1 and is stable
        const std::string a(n, 'x');
        Check(Sha(a).size() == 64 && Sha(a) == Sha(std::string(n, 'x')) && Sha(a) != Sha(std::string(n - 1, 'x')),
              "sha256 padding boundary " + std::to_string(n));
        ++sizes;
    }

    // a save-sized buffer: 621273 bytes (Profile2.sav on the dev PC) -> 19 chunks of 32 KiB
    const auto save = RandomBytes(621273, 1);
    Options opt;
    opt.hasEasyMode = true;
    opt.easyMode = true;
    const Offer offer = MakeOffer(77, save, "Profile2.sav", opt);
    Check(offer.chunks == 19 && offer.chunkSize == kChunkSize && offer.size == save.size() &&
              offer.sha256 == Sha256Hex(save.data(), save.size()) && ValidateOffer(offer).empty(),
          "offer for 621273 bytes: 19 chunks of 32768");
    const auto msgs = EncodeTransfer(offer, save, 1);
    size_t largest = 0, total = 0;
    for (const auto &m : msgs) {
        largest = std::max(largest, m.size());
        total += m.size();
    }
    Check(msgs.size() == 20 && largest < 33 * 1024 && total > save.size(), "20 messages, each < 33 KiB");

    // receiver: whole transfer
    Receiver r;
    Check(r.Begin(offer).empty() && r.GetState() == Receiver::State::Receiving, "receiver accepts the offer");
    bool ok = true;
    for (uint32_t i = 0; i < offer.chunks; ++i) {
        const size_t at = size_t(i) * offer.chunkSize;
        const size_t n = std::min<size_t>(offer.chunkSize, save.size() - at);
        ok = ok && r.AddChunk(offer.id, i, save.data() + at, n).empty();
        if (i == 9)
            Check(r.Percent() == 52 && r.GetState() == Receiver::State::Receiving, "progress 10/19 = 52%");
    }
    Check(ok && r.GetState() == Receiver::State::Complete && r.Bytes() == save && r.Percent() == 100,
          "19 chunks -> complete, bytes equal, SHA-256 verified");
    Check(!r.AddChunk(offer.id, 19, save.data(), 1).empty() && r.GetState() == Receiver::State::Complete,
          "chunk after completion ignored");

    auto feed = [&](Receiver &rx, const Offer &o, const std::vector<uint8_t> &bytes, int corruptChunk, int skipChunk,
                    int shortChunk, uint32_t foreignIdChunk, int stopAfter) {
        rx.Begin(o);
        for (uint32_t i = 0; i < o.chunks; ++i) {
            if (int(i) == stopAfter)
                return;
            if (int(i) == skipChunk)
                continue;
            const size_t at = size_t(i) * o.chunkSize;
            size_t n = std::min<size_t>(o.chunkSize, bytes.size() - at);
            std::vector<uint8_t> c(bytes.begin() + at, bytes.begin() + at + n);
            if (int(i) == corruptChunk)
                c[100] ^= 0x01;
            if (int(i) == shortChunk)
                c.pop_back();
            rx.AddChunk(int(i) == int(foreignIdChunk) ? o.id + 1 : o.id, i, c.data(), c.size());
            if (rx.GetState() == Receiver::State::Failed)
                return;
        }
    };
    Receiver c1, c2, c3, c4, c5;
    feed(c1, offer, save, 5, -1, -1, ~0u, -1);
    Check(c1.GetState() == Receiver::State::Failed && c1.Error().find("SHA-256 mismatch") != std::string::npos &&
              c1.Bytes().empty(),
          "one flipped bit in chunk 5 -> failed: " + c1.Error());
    feed(c2, offer, save, -1, 7, -1, ~0u, -1);
    Check(c2.GetState() == Receiver::State::Failed && c2.Error().find("expected chunk 7") != std::string::npos,
          "missing chunk 7 -> failed: " + c2.Error());
    feed(c3, offer, save, -1, -1, 18, ~0u, -1);
    Check(c3.GetState() == Receiver::State::Failed && c3.Error().find("bytes, expected") != std::string::npos,
          "truncated last chunk -> failed: " + c3.Error());
    feed(c4, offer, save, -1, -1, -1, 3, -1);
    Check(c4.GetState() == Receiver::State::Failed && c4.Error().find("while receiving transfer") != std::string::npos,
          "chunk of another transfer -> failed: " + c4.Error());
    feed(c5, offer, save, -1, -1, -1, ~0u, 12);
    Check(c5.GetState() == Receiver::State::Receiving && c5.Percent() == 63 && c5.Bytes().size() == 12 * kChunkSize,
          "transfer cut after 12 chunks stays incomplete (never complete, never loaded)");
    // a lying offer: right chunks, wrong size / hash
    Offer lie = offer;
    lie.sha256 = std::string(64, '0');
    Receiver c6;
    feed(c6, lie, save, -1, -1, -1, ~0u, -1);
    Check(c6.GetState() == Receiver::State::Failed && c6.Error().find("SHA-256 mismatch") != std::string::npos,
          "offer with a wrong SHA-256 -> failed");
    // offers that are refused outright
    Offer bad = offer;
    bad.size = 0;
    Offer big = offer;
    big.size = kMaxSaveSize + 1;
    big.chunks = static_cast<uint32_t>((big.size + big.chunkSize - 1) / big.chunkSize);
    Offer cnt = offer;
    cnt.chunks = 18;
    Offer hex = offer;
    hex.sha256 = "XYZ";
    Offer cs = offer;
    cs.chunkSize = 70000;
    Receiver c7;
    int refused = 0;
    for (const Offer *o : {&bad, &big, &cnt, &hex, &cs})
        refused += !c7.Begin(*o).empty() && c7.GetState() == Receiver::State::Failed;
    Check(refused == 5, "5 malformed offers refused (empty, > 16 MiB, chunk count, SHA-256 text, chunk size)");
    // edge sizes
    int edges = 0;
    for (size_t n : {size_t(1), kChunkSize - 1, kChunkSize, kChunkSize + 1, 2 * kChunkSize}) {
        const auto b = RandomBytes(n, static_cast<uint32_t>(n));
        const Offer o = MakeOffer(5, b, "Profile3.sav", {});
        Receiver rx;
        feed(rx, o, b, -1, -1, -1, ~0u, -1);
        edges += rx.GetState() == Receiver::State::Complete && rx.Bytes() == b &&
                 o.chunks == (n + kChunkSize - 1) / kChunkSize;
    }
    Check(edges == 5, "sizes 1, 32767, 32768, 32769, 65536 bytes round-trip");

    // options merge
    const std::string guest = "{\n  WindowHeight = 2160\n  UseMouse = true\n  EasyMode = false\n  X = 3840\n}\n";
    Options on;
    on.hasEasyMode = true;
    on.easyMode = true;
    const std::string m1 = MergeOptions(guest, on);
    Check(m1.find("EasyMode = true") != std::string::npos && m1.find("EasyMode = false") == std::string::npos &&
              m1.find("WindowHeight = 2160") != std::string::npos && m1.find("X = 3840") != std::string::npos,
          "MergeOptions replaces EasyMode, keeps this PC's other options");
    const std::string m2 = MergeOptions("{\r\n  UseMouse = true\r\n}\r\n", on);
    Check(m2 == "{\n  EasyMode = true\n  UseMouse = true\n}\n", "MergeOptions adds EasyMode (CRLF input): " + m2);
    Check(MergeOptions("", on) == "{\n  EasyMode = true\n}\n" && MergeOptions("garbage", {}) == "{\n}\n",
          "MergeOptions without a usable file");
    Options off;
    off.hasEasyMode = true;
    Check(MergeOptions(guest, off).find("EasyMode = false") != std::string::npos &&
              MergeOptions(guest, {}).find("EasyMode") == std::string::npos,
          "MergeOptions: host God Mode off; no option known -> none written");

    Check(OptionsFromSjson("{\n  WindowHeight = 2160\n  EasyMode = true\n}").easyMode &&
              !OptionsFromSjson("{\n  UseMouse = true\n}").easyMode && OptionsFromSjson("{}").hasEasyMode &&
              !OptionsFromSjson("{\n  NotEasyMode = true\n  EasyMode = false\n}").easyMode,
          "OptionsFromSjson (EasyMode absent = false)");

    // file-name rules
    using ho::dev::IsOwnProfileFile;
    int own = 0;
    for (const wchar_t *p : {L"C:\\x\\Profile1.sav", L"Profile2.sav.bak3", L"PROFILE3_Temp.sav", L"x/Profile4.v.sav",
                             L"Profile1.sjson", L"Profile2.ctrls", L"x\\activeProfile", L"activeProfile.bak",
                             L"Profile1.sav.tmp"})
        own += IsOwnProfileFile(p);
    int notOwn = 0;
    for (const wchar_t *p : {L"C:\\x\\HadesOnline\\Guest.sav", L"Guest.sjson", L"Profile5.sav", L"Profile12.sav",
                             L"HadesOnline.log", L"Hades.log", L"steam_autocloud.vdf", L"", (const wchar_t *)nullptr})
        notOwn += !IsOwnProfileFile(p);
    Check(own == 9 && notOwn == 9 && IsOwnProfileFile("activeProfile") && !IsOwnProfileFile("Guest_Temp.sav"),
          "IsOwnProfileFile: 9 own profile files protected, guest copy / logs / other names not");
    Check(IsSendableSaveName("Profile2.sav") && IsSendableSaveName("Profile4_Temp.sav") &&
              !IsSendableSaveName("Profile5.sav") && !IsSendableSaveName("..\\Profile2.sav") &&
              !IsSendableSaveName("Profile2.sjson") && !IsSendableSaveName("HadesOnline\\Guest.sav") &&
              NormalizeSaveName("Profile2") == "Profile2.sav" && NormalizeSaveName("Profile2_Temp.sav") == "Profile2_Temp.sav",
          "sendable save names (only Profile1..4 .sav / _Temp.sav)");
    ho::Logf("  ok: SHA-256 vectors, 621273-byte save in 19 chunks, 6 damaged transfers rejected, 5 bad offers refused, "
             "5 edge sizes, options merge, %d own-file names", own);
}

// ------------------------------------------------------------------ 8b
void TestWireDecode() {
    ho::Log::Write("[8b] SaveOffer / SaveChunk decode through LuaCodec (as OnlinePoll delivers them)");
    lua_State *L = luaL_newstate();
    const auto bytes = RandomBytes(40000, 9);
    Options opt;
    opt.hasEasyMode = true;
    opt.easyMode = true;
    const Offer o = MakeOffer(4242, bytes, "Profile2_Temp.sav", opt);
    const auto msgs = EncodeTransfer(o, bytes, 1);
    bool ok = msgs.size() == 3;
    std::string why;
    for (size_t k = 0; k < msgs.size() && ok; ++k) {
        size_t pos = 0;
        std::string err;
        ok = ho::codec::Decode(L, msgs[k].data(), msgs[k].size(), pos, err) &&
             ho::codec::Decode(L, msgs[k].data(), msgs[k].size(), pos, err) && pos == msgs[k].size();
        if (!ok) {
            why = err;
            break;
        }
        // stack: msgType, table
        const std::string type = lua_tostring(L, -2);
        lua_getfield(L, -1, "id");
        const bool idOk = lua_tonumber(L, -1) == 4242;
        lua_pop(L, 1);
        lua_getfield(L, -1, "p");
        const bool pOk = lua_tonumber(L, -1) == 1;
        lua_pop(L, 1);
        if (k == 0) {
            lua_getfield(L, -1, "sha256");
            const bool sha = std::string(lua_tostring(L, -1)) == o.sha256;
            lua_pop(L, 1);
            lua_getfield(L, -1, "options");
            lua_getfield(L, -1, "EasyMode");
            const bool easy = lua_toboolean(L, -1) != 0;
            lua_pop(L, 2);
            lua_getfield(L, -1, "size");
            const bool size = lua_tonumber(L, -1) == 40000;
            lua_pop(L, 1);
            ok = type == "SaveOffer" && idOk && pOk && sha && easy && size;
        } else {
            lua_getfield(L, -1, "i");
            const bool idx = lua_tonumber(L, -1) == double(k - 1);
            lua_pop(L, 1);
            lua_getfield(L, -1, "data");
            size_t len = 0;
            const char *d = lua_tolstring(L, -1, &len);
            const size_t at = (k - 1) * kChunkSize;
            const bool data = d && len == std::min<size_t>(kChunkSize, bytes.size() - at) &&
                              std::memcmp(d, bytes.data() + at, len) == 0;
            lua_pop(L, 1);
            ok = type == "SaveChunk" && idOk && pOk && idx && data;
        }
        lua_settop(L, 0);
    }
    lua_close(L);
    Check(ok, "offer + 2 chunks decode to Lua tables with the right fields and binary data " + why);
    ho::Logf("  %s: SaveOffer {p,id,size,sha256,chunks,chunkSize,source,options{EasyMode}} and SaveChunk {p,id,i,data(bin)}",
             ok ? "ok" : "FAIL");
}

// ------------------------------------------------------------------ fake engine + files
struct Fake {
    std::string active = "Profile1";
    bool easy = true;
    int loads = 0;
    std::string loadProfile, loadFile;
    bool guest = false;
    int guestOn = 0, guestOff = 0;
};
Fake gFake;

void InstallFakeEngine() {
    Engine e;
    e.activeProfile = [] { return gFake.active; };
    e.easyMode = [](bool &v) {
        v = gFake.easy;
        return true;
    };
    e.load = [](const std::string &profile, const std::string &file, std::string &err) {
        if (!gFake.guest) {
            err = "guard off";
            return false;
        }
        ++gFake.loads;
        gFake.loadProfile = profile;
        gFake.loadFile = file;
        gFake.active = profile;
        return true;
    };
    e.guestMode = [](bool on, const std::string &restore) {
        gFake.guest = on;
        (on ? gFake.guestOn : gFake.guestOff)++;
        if (!on && gFake.active == GuestProfileName())
            gFake.active = restore;
    };
    SetEngine(std::move(e));
}

struct OwnFiles {
    fs::path dir;
    std::vector<std::pair<fs::path, std::string>> hashes;
    void Snapshot() {
        hashes.clear();
        for (const auto &e : fs::directory_iterator(dir))
            if (e.is_regular_file())
                hashes.emplace_back(e.path(), FileSha(e.path()));
    }
    bool Unchanged(std::string &why) const {
        size_t n = 0;
        for (const auto &e : fs::directory_iterator(dir))
            n += e.is_regular_file();
        if (n != hashes.size()) {
            why = "file count " + std::to_string(n) + " vs " + std::to_string(hashes.size());
            return false;
        }
        for (const auto &[p, h] : hashes)
            if (!fs::exists(p) || FileSha(p) != h) {
                why = ho::ToUtf8(p.filename()) + " changed";
                return false;
            }
        return true;
    }
};

fs::path MakeSaveDir() {
    const fs::path dir = fs::temp_directory_path() / ("hades-online-savetest-" + std::to_string(GetCurrentProcessId()));
    std::error_code ec;
    fs::remove_all(dir, ec);
    fs::create_directories(dir);
    WriteBytes(dir / "Profile1.sav", RandomBytes(605450, 11));
    WriteBytes(dir / "Profile1_Temp.sav", RandomBytes(7111, 12));
    WriteBytes(dir / "Profile2.sav", RandomBytes(621273, 21));
    WriteBytes(dir / "Profile2_Temp.sav", RandomBytes(71116, 22));
    std::ofstream(dir / "Profile1.sjson") << "{\n  WindowHeight = 2160\n  UseMouse = true\n  X = 3840\n}\n";
    std::ofstream(dir / "activeProfile", std::ios::binary) << std::string("SGB1\x08\0\0\0Profile1", 16);
    // Profile2_Temp.sav older than Profile2.sav
    const auto now = fs::file_time_type::clock::now();
    fs::last_write_time(dir / "Profile2_Temp.sav", now - std::chrono::hours(24));
    fs::last_write_time(dir / "Profile2.sav", now - std::chrono::hours(1));
    return dir;
}

// ------------------------------------------------------------------ Lua helpers
lua_State *NewState() {
    lua_State *L = luaL_newstate();
    luaL_openlibs(L);
    ho::lua::Register(L);
    return L;
}

bool RunChunk(lua_State *L, const char *name, const std::string &code) {
    if (luaL_loadbuffer(L, code.data(), code.size(), name) != LUA_OK || lua_pcall(L, 0, 2, 0) != LUA_OK) {
        const char *err = lua_tostring(L, -1);
        Check(false, std::string(name) + " Lua error: " + (err ? err : "?"));
        lua_settop(L, 0);
        return false;
    }
    const bool ok = lua_toboolean(L, -2) != 0;
    const char *msg = lua_tostring(L, -1);
    Check(ok, std::string(name) + ": " + (msg ? msg : ""));
    ho::Logf("  %s: %s: %s", ok ? "ok" : "FAIL", name, msg ? msg : "");
    lua_settop(L, 0);
    return ok;
}

const char *kPump = R"LUA(
function pump(sessions, ms, cond)
    local deadline = OnlineTimeMs() + ms
    while OnlineTimeMs() < deadline do
        for _, s in ipairs(sessions) do if type(s) == "function" then s() else s:Tick() end end
        if cond and cond() then return true end
        OnlineSleep(2)
    end
    return cond == nil
end
Session = dofile(OnlineModDir() .. "/scripts/net/Session.lua")
return true, "helpers"
)LUA";

// 8c: two raw sessions (slots 2 = host, 3 = guest); guest assembles natively.
const char *kTransfer = R"LUA(
    host = Session.new{ slot = 2, tag = "host", stashKey = false }
    guest = Session.new{ slot = 3, tag = "guest", stashKey = false }
    statuses = {}
    guest.onMessage = function(s, t, d)
        if t == "SaveOffer" or t == "SaveChunk" then
            local st = OnlineSaveReceive(3, t, d)
            statuses[#statuses + 1] = st.state .. ":" .. st.percent
        end
    end
    assert(host:Host(39133, "127.0.0.1"))
    assert(guest:Join("127.0.0.1", 39133))
    if not pump({ host, guest }, 4000, function() return host:IsConnected() and guest:IsConnected() end) then
        return false, "not connected"
    end
    local info, err = OnlineSaveSendFile(2, "Profile2.sav", "test")
    if not info then return false, "send: " .. tostring(err) end
    pump({ host, guest }, 4000, function() return OnlineSaveStatus(3).state == "complete" end)
    local st = OnlineSaveStatus(3)
    if st.state ~= "complete" or st.size ~= 621273 or st.sha256 ~= info.sha256 or st.easyMode ~= true then
        return false, "guest status " .. tostring(st.state) .. " " .. tostring(st.error)
    end
    local bad = { OnlineSaveSendFile(2, "Profile5.sav") } -- not a slot
    local bad2 = { OnlineSaveSendFile(2, "..\\Profile2.sav") }
    local bad3 = { OnlineSaveSendFile(4, "Profile2.sav") } -- not connected
    if bad[1] or bad2[1] or bad3[1] then return false, "bad send accepted" end
    return true, string.format("Profile2.sav (%d bytes) sent in %d messages over ENet, guest verified SHA-256 %s..., "
        .. "EasyMode %s; %d statuses (%s ... %s); refused: %s | %s | %s", info.size, info.messages, info.sha256:sub(1, 12),
        tostring(st.easyMode), #statuses, statuses[1], statuses[#statuses], bad[2], bad2[2], bad3[2])
)LUA";

const char *kStore = R"LUA(
    local stored, err = OnlineGuestStore(3)
    if not stored then return false, "store: " .. tostring(err) end
    local ok, lerr = OnlineGuestLoad()
    if not ok then return false, "load: " .. tostring(lerr) end
    local gi = OnlineGuestInfo()
    return true, string.format("stored %s (%d bytes, options from %s), loaded as profile %s; guest mode %s, own profile %s",
        stored.file, stored.size, stored.base, gi.profile, tostring(gi.mode), gi.previousProfile)
)LUA";

const char *kCurrentAndPick = R"LUA(
    local info, err = OnlineSaveSendCurrent(2, "test current")
    if not info then return false, "current: " .. tostring(err) end
    pump({ host, guest }, 3000, function() return OnlineSaveStatus(3).id == info.id and OnlineSaveStatus(3).state == "complete" end)
    if OnlineSaveStatus(3).state ~= "complete" then return false, "current not received" end
    return true, "SendCurrentSave picked " .. info.source .. " (the newer of Profile2.sav / Profile2_Temp.sav)"
)LUA";

const char *kPickReceived = R"LUA(
    pump({ host, guest }, 3000, function() return OnlineSaveStatus(3).state == "complete" and OnlineSaveStatus(3).source == "Profile2_Temp.sav" end)
    local st = OnlineSaveStatus(3)
    local hi = OnlineSaveHostInfo()
    if st.state ~= "complete" or st.source ~= "Profile2_Temp.sav" or hi.picks ~= 1 then
        return false, string.format("pick: %s %s picks %d", st.state, tostring(st.source), hi.picks)
    end
    host:Leave() guest:Leave()
    return true, "engine told to load 'Profile2_Temp' while armed -> that file was sent and verified (picks " .. hi.picks .. ")"
)LUA";

// 8d: the menu/session state machine with stubbed game functions.
const char *kStubs = R"LUA(
    local base = OnlineModDir() .. "/scripts/net/"
    local cache = {}
    function ModRequire(p)
        if cache[p] == nil then cache[p] = assert(loadfile(base .. p))() end
        return cache[p]
    end
    -- 0.6.8: the tests' own rules (defaults), never this PC's multiplayer settings file
    function OnlineSettingsRead() return nil end
    function OnlineSettingsWrite() return true end
    calls = { profiles = 0 }
    temp = {}
    function MainMenuAPIAddGamemode(name, fn) gamemodePage = fn end
    function SetTempRuntimeData(k, v) temp[k] = v end
    function GetTempRuntimeData(k) return true, temp[k] end
    function MainMenuOpenProfiles() calls.profiles = calls.profiles + 1 end
    local function stub()
        return setmetatable({}, { __index = function(t, k)
            return function(self, a)
                if k == "SetText" then rawset(self, "text", a) end
                if k == "AddActivationHandler" then rawset(self, "handler", a) end
            end
        end })
    end
    function CreateMenuScreen() return stub() end
    function CreateGUIComponentTextBox() return stub() end
    function CreateGUIComponentButton() return stub() end
    function GetConfigOptionValue(t) return t.Name == "UseMouse" end
    function CoopGetPlayerGamepad() return 0 end
    Online = ModRequire "Online.lua"
    Menu = ModRequire "Menu.lua"
    texts = {}
    function tickAll() Online.Ticker.Run("test") if Menu.screen then texts[Menu.screen.lastText or ""] = true end end
    function seen(pat) for t in pairs(texts) do if t:find(pat, 1, true) then return true end end return false end
    return true, "Online.lua + Menu.lua loaded with stubbed game functions"
)LUA";

// 0.4.1: Menu.WrapText (a line the engine wraps is drawn over the line above it).
const char *kWrapText = R"LUA(
    local W = Menu.WrapText
    if type(W) ~= "function" then return false, "Menu.WrapText missing" end
    local function lines(s) local n, max = 0, 0 for l in (s .. "\n"):gmatch("(.-)\n") do n = n + 1 if #l > max then max = #l end end return n, max end
    local long = "Connected. Waiting for the host's save... (the host picks a save slot; your own saves are not used)"
    local w = W(long)
    local n, max = lines(w)
    if n < 2 or max > 38 or w:gsub("\n", " ") ~= long then return false, "long line: " .. w end
    local two = "Hosting (0 guests), up to 4 players.\nJoin via Steam or IP (UDP 27016)."
    if W(two) ~= two then return false, "short lines changed: " .. W(two) end
    if W("1  Anna (host) - connected") ~= "1 Anna (host) - connected" then return false, "double space kept" end
    if W("") ~= "" or W("a\n\nb") ~= "a\n\nb" then return false, "empty lines: '" .. W("a\n\nb") .. "'" end
    local word = string.rep("x", 60)
    if W(word) ~= word then return false, "a word longer than the line is kept whole" end
    if W(nil) ~= "nil" then return false, "nil" end
    return true, string.format("100-character status -> %d lines of <= 38 (0.5.0); short lines, empty lines and long words unchanged", n)
)LUA";

const char *kGuestMenu = R"LUA(
    requests = 0
    local damaged = true
    fakeHost = Session.new{ slot = 2, tag = "fake host", stashKey = false }
    fakeHost.onMessage = function(s, t, d)
        if t == "SaveRequest" then
            requests = requests + 1
            if damaged then
                damaged = false
                -- a transfer whose bytes do not match its SHA-256
                local data = string.rep("x", 40000)
                OnlineSend("SaveOffer", true, { p = 1, id = 9, size = 40000, sha256 = string.rep("ab", 32), chunks = 2,
                    chunkSize = 32768, source = "Profile2.sav", options = { EasyMode = true } }, 2)
                OnlineSend("SaveChunk", true, { p = 1, id = 9, i = 0, data = data:sub(1, 32768) }, 2)
                OnlineSend("SaveChunk", true, { p = 1, id = 9, i = 1, data = data:sub(32769) }, 2)
            else
                assert(OnlineSaveSendFile(2, "Profile2.sav", "fake host"))
            end
        elseif t == "SaveResult" then
            results = (results or "") .. tostring(d.ok) .. ";"
        end
    end
    assert(fakeHost:Host(39134, "127.0.0.1"))
    assert(Online.Session:Join("127.0.0.1", 39134))
    gamemodePage("test")      -- the Online page
    pump({ fakeHost, tickAll }, 4000, function() return Online.Session:IsConnected() and requests >= 1 end)
    if not Online.Session:IsConnected() then return false, "guest not connected: " .. Online.Session.state end
    local waiting = seen("Waiting for the host's save")
    pump({ fakeHost, tickAll }, 5000, function() return Online.SaveShare.GuestPhase() == "loaded" end)
    local gi = OnlineGuestInfo()
    if Online.SaveShare.GuestPhase() ~= "loaded" or requests ~= 2 then
        return false, string.format("phase %s, requests %d, results %s", tostring(Online.SaveShare.GuestPhase()), requests, tostring(results))
    end
    if calls.profiles ~= 0 then return false, "the guest opened the save-slot screen" end
    if not waiting or not seen("Loading the host's save") then
        local all = {} for t in pairs(texts) do all[#all + 1] = t end
        return false, "page texts: " .. table.concat(all, " | ")
    end
    if temp.Gamemode ~= "Online" then return false, "gamemode not set for the run" end
    return true, string.format("guest: Connected -> 'Waiting for the host's save' -> damaged transfer (results %s) -> asked "
        .. "again (requests %d) -> verified, stored, loaded (profile %s); save-slot screen opened %d times",
        results, requests, gi.profile, calls.profiles)
)LUA";

// [8e] after OnEngineLoadName("Profile2.sav") in guest mode (native): the host
// got the Bye (0.5.0: back to Hosting, keeps listening), this Lua state notices and goes Idle.
const char *kGuestOwnSave = R"LUA(
    pump({ fakeHost }, 3000, function() return fakeHost.state == "Hosting" end)
    local hostState, hostErr, listening = fakeHost.state, tostring(fakeHost.lastLeft), OnlineState(2)
    if hostState ~= "Hosting" or not hostErr:find("the guest loads its own save", 1, true) then
        return false, "host: " .. hostState .. " (" .. hostErr .. ")"
    end
    if listening ~= "listening" then return false, "host transport " .. tostring(listening) end
    local before = Online.Session.state
    tickAll()
    local gi = OnlineGuestInfo()
    if Online.Session.state ~= "Idle" or gi.mode or gi.leftWhy ~= nil or gi.leftForOwnSave ~= 1 then
        return false, string.format("guest Lua session %s -> %s, mode %s, leftWhy %s", before, Online.Session.state,
            tostring(gi.mode), tostring(gi.leftWhy))
    end
    if OnlineState(1) ~= "idle" then return false, "guest transport " .. OnlineState(1) end
    return true, string.format("host: Hosting again (last player %s), still listening; guest: Lua session %s -> Idle after one tick, "
        .. "transport idle, guest mode off", hostErr, before)
)LUA";

const char *kGuestLeave = R"LUA(
    Online.Session:Leave("test")
    fakeHost:Leave()
    local gi = OnlineGuestInfo()
    if gi.mode then return false, "guest mode still on after Leave" end
    return true, "Leave at the main menu: guest mode off, profile back to " .. gi.previousProfile
)LUA";

const char *kHostMenu = R"LUA(
    fakeGuest = Session.new{ slot = 2, tag = "fake guest", stashKey = false }
    fakeGuest.onMessage = function(s, t, d)
        if t == "SaveOffer" or t == "SaveChunk" then OnlineSaveReceive(2, t, d) end
    end
    assert(Online.Session:Host(39135, "127.0.0.1"))
    assert(fakeGuest:Join("127.0.0.1", 39135))
    gamemodePage("test")
    -- 0.6.11: the host stays on the Online page when a guest connects; "Start game" opens the save-slot screen
    pump({ fakeGuest, tickAll }, 1500, function() return Online.Session:IsConnected() end)
    pump({ fakeGuest, tickAll }, 500)
    if calls.profiles ~= 0 then return false, "host: the save-slot screen opened when the guest connected (no Start game)" end
    if not Menu.PressStart then return false, "host: no Menu.PressStart" end
    Menu.PressStart()
    pump({ fakeGuest, tickAll }, 4000, function() return calls.profiles > 0 end)
    local hi = OnlineSaveHostInfo()
    if calls.profiles ~= 1 or not hi.armed then return false, string.format("host: profiles %d armed %s", calls.profiles, tostring(hi.armed)) end
    -- the guest asks while the host is still on the save-slot screen: nothing is sent yet
    fakeGuest:Send("SaveRequest", { reason = "connected" }, true)
    pump({ fakeGuest, tickAll }, 300)
    if OnlineSaveHostInfo().sent ~= hi.sent then return false, "host sent before picking a slot" end
    return true, "host: stays on the Online page when the guest connects; Start game opens the save-slot screen once, pick-time send armed; a SaveRequest before the pick sends nothing"
)LUA";

const char *kHostPicked = R"LUA(
    pump({ fakeGuest, tickAll }, 3000, function() return OnlineSaveStatus(2).state == "complete" end)
    local st = OnlineSaveStatus(2)
    if st.state ~= "complete" or st.source ~= "Profile2.sav" then return false, "fake guest: " .. tostring(st.state) .. " " .. tostring(st.error) end
    fakeGuest:Leave()
    Online.Session:Leave("test")
    return true, "host picked slot 2 -> fake guest received and verified Profile2.sav (" .. st.size .. " bytes)"
)LUA";

void TestOverNetwork() {
    ho::Log::Write("[8c] host -> guest over ENet (slots 2/3), fake engine");
    const fs::path dir = MakeSaveDir();
    SetSaveDir(dir);
    InstallFakeEngine();
    gFake = Fake{};
    OwnFiles own{dir, {}};
    own.Snapshot();

    lua_State *L = NewState();
    RunChunk(L, "helpers", kPump);
    if (RunChunk(L, "transfer", kTransfer)) {
        RunChunk(L, "store + load", kStore);
        const std::string guestSave = ReadText(dir / "HadesOnline" / "Guest.sav");
        const std::string guestOpt = ReadText(dir / "HadesOnline" / "Guest.sjson");
        Check(Sha(guestSave) == FileSha(dir / "Profile2.sav"), "Guest.sav == host's Profile2.sav");
        Check(guestOpt.find("EasyMode = true") != std::string::npos && guestOpt.find("WindowHeight = 2160") != std::string::npos,
              "Guest.sjson = this PC's Profile1.sjson + host EasyMode: " + guestOpt);
        Check(gFake.loads == 1 && gFake.loadProfile == "HadesOnline\\Guest" && gFake.loadFile == "HadesOnline\\Guest.sav" &&
                  gFake.guestOn == 1 && GetGuestStats().previousProfile == "Profile1",
              "engine asked to load HadesOnline\\Guest.sav as profile HadesOnline\\Guest; guest mode on, own profile Profile1");
        // This process played the guest above; the host part below needs the
        // guest mode off (0.3.1: a save picked in guest mode ends the guest session).
        gFake.active = GuestProfileName();
        EndGuestMode("test");
        Check(!gFake.guest && gFake.active == "Profile1", "EndGuestMode: protection off, engine profile back to Profile1");
        // newest-of rule and pick-time send
        fs::last_write_time(dir / "Profile2_Temp.sav", fs::file_time_type::clock::now());
        gFake.active = "Profile2";
        RunChunk(L, "send current (late join)", kCurrentAndPick);
        ArmHostPick(true, 2);
        OnEngineLoadName("Profile2_Temp");
        OnEngineLoadName("Profile9"); // not a save slot: nothing sent
        RunChunk(L, "pick-time send", kPickReceived);
        ArmHostPick(false, 2);
        gFake.active = "Profile1";
    }
    lua_close(L);
    // own profile files: the transfer only read them (Profile2_Temp.sav: only its time was changed, by the test itself)
    std::string why;
    Check(own.Unchanged(why), "Profile1/2 files and activeProfile unchanged by the transfer: " + why);
    ho::lua::Shutdown();

    ho::Log::Write("[8d] Online page state machine (Online.lua + SaveShare.lua + Menu.lua, stubbed game)");
    ho::lua::ResetForTest();
    SetSaveDir(dir);
    InstallFakeEngine();
    gFake = Fake{};
    lua_State *G = NewState();
    RunChunk(G, "helpers", kPump);
    if (RunChunk(G, "load scripts", kStubs) && RunChunk(G, "Menu.WrapText (0.4.1)", kWrapText) &&
        RunChunk(G, "guest: no save-slot screen", kGuestMenu)) {
        // [8e] decision 11 item 5: the guest's own save-slot screen loads a save.
        ho::Log::Write("[8e] guest mode: this PC's own save-slot screen loads a save (decision 11 item 5)");
        const bool stashed = ho::lua::HasStash("HadesOnline.Session");
        OnEngineLoadName("HadesOnline\\Guest.sav"); // the copy itself (quit + Online again): nothing ends
        Check(GetGuestStats().mode && GetGuestStats().leftForOwnSave == 0 && ho::net::FindSlotTransport(1) &&
                  ho::net::FindSlotTransport(1)->GetState() == ho::net::TransportState::Connected,
              "loading the guest copy keeps the guest session and guest mode");
        OnEngineLoadName("Profile2.sav"); // Play -> slot 2 while still connected
        const auto gs = GetGuestStats();
        Check(stashed && !gs.mode && gs.leftForOwnSave == 1 && !gFake.guest && gFake.active == "Profile1" &&
                  !ho::lua::HasStash("HadesOnline.Session") && !ho::lua::HasStash("HadesOnline.SaveShare"),
              "own save while guest: guest mode off, profile name back to Profile1, stashed session/save state dropped");
        ho::Logf("  %s: own save picked in guest mode: guest mode %s, left %d ('%s'), engine profile %s, stash dropped",
                 !gs.mode ? "ok" : "FAIL", gs.mode ? "on" : "off", gs.leftForOwnSave, gs.leftWhy.c_str(),
                 gFake.active.c_str());
        RunChunk(G, "host sees the guest leave, guest Lua session Idle", kGuestOwnSave);
        RunChunk(G, "guest leaves", kGuestLeave);
    }
    lua_close(G);
    Check(gFake.loads == 1 && !gFake.guest && gFake.active == "Profile1",
          "state machine: one load of the copy, guest mode off at the end");

    lua_State *H = NewState();
    RunChunk(H, "helpers", kPump);
    if (RunChunk(H, "load scripts (host)", kStubs) && RunChunk(H, "host: save-slot screen + armed", kHostMenu)) {
        OnEngineLoadName("Profile2"); // the host picked slot 2
        RunChunk(H, "host picked slot 2", kHostPicked);
    }
    lua_close(H);
    Check(own.Unchanged(why), "own profile files unchanged after the state-machine tests: " + why);
    ho::lua::Shutdown();
    std::error_code ec;
    fs::remove_all(dir, ec);
}

} // namespace

namespace ho::test {

void TestSave() {
    TestPure();
    TestWireDecode();
    TestOverNetwork();
}

} // namespace ho::test
