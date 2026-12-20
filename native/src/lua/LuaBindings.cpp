// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Lua functions exported to the game. Rules for everything in here:
//  * called only on the game thread (the network thread never sees lua_State);
//  * every Lua C API call goes through the engine-Lua shim (lua/LuaApi.h);
//  * never raise a Lua error (no luaL_check*, no luaL_error). Failures are
//    returned as `false|nil, "message"`.
//  * tables we create always get a non-empty hash part (see LuaCodec.h).
#include "lua/LuaBindings.h"

#include <windows.h>

#include <algorithm>
#include <fstream>
#include <iterator>
#include <map>
#include <sstream>
#include <thread>

#include "Log.h"
#include "app/Focus.h"
#include "app/Instance.h"
#include "input/FakePeer.h"
#include "input/Clock.h"
#include "input/InputModule.h"
#include "lua/LuaApi.h"
#include "lua/LuaCodec.h"
#include "net/ITransport.h"
#include "net/CompositeTransport.h"
#include "net/Slots.h"
#include "net/SteamLobby.h"
#include "net/SteamLogic.h"
#include "net/SteamTransport.h"
#include "save/SaveBindings.h"
#include "save/SaveShare.h"

namespace ho::lua {

namespace {

BindingConfig gConfig;
bool gSelfTestClaimed = false;
std::map<std::string, std::vector<uint8_t>> gStash; // survives Lua state recreation

int PushFail(lua_State *L, const std::string &message) {
    lua_pushboolean(L, 0);
    lua_pushlstring(L, message.data(), message.size());
    return 2;
}

// Optional slot argument (1..kSlotCount, default 1). Returns 0 if invalid.
int SlotArg(lua_State *L, int idx) {
    if (lua_type(L, idx) != LUA_TNUMBER)
        return 1;
    const int slot = static_cast<int>(lua_tonumber(L, idx));
    return net::ValidSlot(slot) ? slot : 0;
}

bool PortArg(lua_State *L, int idx, uint16_t &port) {
    if (lua_type(L, idx) != LUA_TNUMBER)
        return false;
    const double p = lua_tonumber(L, idx);
    if (!(p >= 1 && p <= 65535))
        return false;
    port = static_cast<uint16_t>(p);
    return true;
}

std::string ArgToString(lua_State *L, int idx) {
    switch (lua_type(L, idx)) {
    case LUA_TSTRING:
    case LUA_TNUMBER: {
        size_t len = 0;
        const char *s = lua_tolstring(L, idx, &len); // converts numbers in place (fine: it is our arg slot)
        return std::string(s, len);
    }
    case LUA_TBOOLEAN: return lua_toboolean(L, idx) ? "true" : "false";
    case LUA_TNIL: return "nil";
    default: return std::string("<") + lua_typename(L, lua_type(L, idx)) + ">";
    }
}

std::string StringArg(lua_State *L, int idx) {
    if (lua_type(L, idx) != LUA_TSTRING)
        return {};
    size_t len = 0;
    const char *s = lua_tolstring(L, idx, &len);
    return std::string(s, len);
}

void SetNumberField(lua_State *L, int t, const char *key, double v) {
    lua_pushnumber(L, v);
    lua_setfield(L, t, key);
}
void SetBoolField(lua_State *L, int t, const char *key, bool v) {
    lua_pushboolean(L, v ? 1 : 0);
    lua_setfield(L, t, key);
}
void SetStringField(lua_State *L, int t, const char *key, const char *v) {
    lua_pushstring(L, v);
    lua_setfield(L, t, key);
}

// Reads a number field of the table at idx; returns false if absent.
bool NumberField(lua_State *L, int idx, const char *key, double &out) {
    lua_getfield(L, idx, key);
    const bool ok = lua_type(L, -1) == LUA_TNUMBER;
    if (ok)
        out = lua_tonumber(L, -1);
    lua_pop(L, 1);
    return ok;
}

// OnlineLog(...) -- joins all arguments with a tab
int L_OnlineLog(lua_State *L) {
    const int n = lua_gettop(L);
    std::string line = "[lua] ";
    for (int i = 1; i <= n; ++i) {
        if (i > 1)
            line += '\t';
        line += ArgToString(L, i);
    }
    Log::Write(line);
    return 0;
}

// OnlineHost(port [, slot [, bindAddr [, steam]]]) -> true | false, err
// steam (0.5.0, composite transport only): true = also listen through Steam, false = IP only;
// default: Steam too, except for a loopback-only bind ("127.0.0.1", dev).
int L_OnlineHost(lua_State *L) {
    uint16_t port = 0;
    if (!PortArg(L, 1, port))
        return PushFail(L, "OnlineHost: port must be a number 1..65535");
    const int slot = SlotArg(L, 2);
    if (!slot)
        return PushFail(L, "OnlineHost: invalid slot");
    const std::string bind = StringArg(L, 3);
    auto &t = net::SlotTransport(slot);
    if (auto *c = dynamic_cast<net::CompositeTransport *>(&t))
        c->SetChildEnabled("steam", lua_type(L, 4) == LUA_TBOOLEAN ? lua_toboolean(L, 4) != 0 : bind != "127.0.0.1");
    if (!t.Host(port, 8, bind))
        return PushFail(L, t.GetLastError());
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineConnect(addr, port [, slot]) -> true | false, err
int L_OnlineConnect(lua_State *L) {
    if (lua_type(L, 1) != LUA_TSTRING)
        return PushFail(L, "OnlineConnect: address must be a string");
    uint16_t port = 0;
    // 0.5.0: "steam:<SteamID64>" needs no port
    if (!PortArg(L, 2, port) && !steam::IsSteamAddress(StringArg(L, 1)))
        return PushFail(L, "OnlineConnect: port must be a number 1..65535");
    const int slot = SlotArg(L, 3);
    if (!slot)
        return PushFail(L, "OnlineConnect: invalid slot");
    auto &t = net::SlotTransport(slot);
    if (!t.Connect(StringArg(L, 1), port))
        return PushFail(L, t.GetLastError());
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineDisconnect([slot])
int L_OnlineDisconnect(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (slot)
        net::CloseSlot(slot);
    return 0;
}

// OnlineDisconnectPeer(slot, peer) -> true | false  (host: gracefully drop one peer)
int L_OnlineDisconnectPeer(lua_State *L) {
    const int slot = SlotArg(L, 1);
    net::ITransport *t = slot ? net::FindSlotTransport(slot) : nullptr;
    const bool ok = t && lua_type(L, 2) == LUA_TNUMBER && t->DisconnectPeer(static_cast<uint32_t>(lua_tonumber(L, 2)));
    lua_pushboolean(L, ok ? 1 : 0);
    return 1;
}

// OnlineSayBye(slot, reason) -> true | false -- what a normal quit of the game does
// (app/ExitHook): Bye with our player id, then a graceful close. Tests and dev.
int L_OnlineSayBye(lua_State *L) {
    const int slot = SlotArg(L, 1);
    const bool sent = slot && net::SayByeAndClose(slot, lua_type(L, 2) == LUA_TSTRING ? StringArg(L, 2) : "quit");
    lua_pushboolean(L, sent ? 1 : 0);
    return 1;
}

// ---- star topology (DESIGN.md 6.1 decision 12, net/Slots.h)

// OnlineRelayPeer(slot, peer, playerId) -- host: this transport peer is that
// network player (0 forgets it)
int L_OnlineRelayPeer(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (slot && lua_type(L, 2) == LUA_TNUMBER)
        net::SetPeerPlayer(slot, static_cast<uint32_t>(lua_tonumber(L, 2)),
                           lua_type(L, 3) == LUA_TNUMBER ? static_cast<int>(lua_tonumber(L, 3)) : 0);
    return 0;
}

// OnlineRelayHost(slot, on) -- host: forward input and hero messages between guests
int L_OnlineRelayHost(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (slot)
        net::SetHostRelay(slot, lua_toboolean(L, 2) != 0);
    return 0;
}

// OnlineSetLocalPlayer(slot, playerId) -- our player id on that slot (Bye on exit, own-id check)
int L_OnlineSetLocalPlayer(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (slot)
        net::SetLocalPlayer(slot, lua_type(L, 2) == LUA_TNUMBER ? static_cast<int>(lua_tonumber(L, 2)) : 0);
    return 0;
}

// OnlineRelayStats(slot) -> { relayedRaw, relayedMsgs, spoofDropped, ownIdDropped, unknownDropped, local,
//                             peers = { [peer] = playerId } }
int L_OnlineRelayStats(lua_State *L) {
    const int slot = SlotArg(L, 1);
    const net::RelayStats s = slot ? net::GetRelayStats(slot) : net::RelayStats{};
    lua_createtable(L, 0, 8);
    const int t = lua_gettop(L);
    SetNumberField(L, t, "relayedRaw", static_cast<double>(s.relayedRaw));
    SetNumberField(L, t, "relayedMsgs", static_cast<double>(s.relayedMsgs));
    SetNumberField(L, t, "spoofDropped", static_cast<double>(s.spoofDropped));
    SetNumberField(L, t, "ownIdDropped", static_cast<double>(s.ownIdDropped));
    SetNumberField(L, t, "unknownDropped", static_cast<double>(s.unknownDropped));
    SetNumberField(L, t, "local", slot ? net::LocalPlayer(slot) : 0);
    lua_createtable(L, 0, 4);
    if (slot)
        for (const auto &[peer, pid] : net::PeerPlayers(slot)) {
            lua_pushnumber(L, pid);
            lua_rawseti(L, -2, static_cast<int>(peer));
        }
    lua_setfield(L, t, "peers");
    return 1;
}

// OnlineState([slot]) -> "idle"|"listening"|"connecting"|"connected"|"disconnected"|"failed", lastError
int L_OnlineState(lua_State *L) {
    const int slot = SlotArg(L, 1);
    net::ITransport *t = slot ? net::FindSlotTransport(slot) : nullptr;
    if (!t) {
        lua_pushstring(L, "idle");
        return 1;
    }
    lua_pushstring(L, net::ToString(t->GetState()));
    const std::string err = t->GetLastError();
    if (err.empty())
        return 1;
    lua_pushlstring(L, err.data(), err.size());
    return 2;
}

// OnlineSend(msgType, reliable, table [, slot [, peer]]) -> true, encodedBytes | false, err
// Wire format: msgpack(msgType) .. msgpack(table)
int L_OnlineSend(lua_State *L) {
    const int mt = lua_type(L, 1);
    if (mt != LUA_TSTRING && mt != LUA_TNUMBER)
        return PushFail(L, "OnlineSend: msgType must be a string or number");
    const bool reliable = lua_toboolean(L, 2) != 0;
    const int pt = lua_type(L, 3);
    if (pt != LUA_TTABLE && pt != LUA_TNIL && pt != LUA_TNONE)
        return PushFail(L, "OnlineSend: payload must be a table or nil");
    const int slot = SlotArg(L, 4);
    if (!slot)
        return PushFail(L, "OnlineSend: invalid slot");
    uint32_t peer = net::kAllPeers;
    if (lua_type(L, 5) == LUA_TNUMBER)
        peer = static_cast<uint32_t>(lua_tonumber(L, 5));

    std::vector<uint8_t> bytes;
    std::string error;
    if (!codec::Encode(L, 1, bytes, error))
        return PushFail(L, "OnlineSend: " + error);
    if (pt == LUA_TNONE)
        bytes.push_back(0xc0);
    else if (!codec::Encode(L, 3, bytes, error))
        return PushFail(L, "OnlineSend: " + error);

    auto &t = net::SlotTransport(slot);
    const size_t size = bytes.size();
    if (!t.Send(peer, reliable ? net::kChannelReliable : net::kChannelUnreliable, reliable, std::move(bytes)))
        return PushFail(L, std::string("OnlineSend: not connected (state ") + net::ToString(t.GetState()) + ")");
    lua_pushboolean(L, 1);
    // 0.6.0 stage 2: the encoded message size (msgpack bytes, type + payload) for the logs.
    lua_pushnumber(L, static_cast<double>(size));
    return 2;
}

// OnlineEncodedSize(table) -> bytes of its msgpack encoding (what OnlineSend puts on
// the wire for the payload) | false, err. 0.6.0 stage 2 (sizes in the self-test).
int L_OnlineEncodedSize(lua_State *L) {
    std::vector<uint8_t> bytes;
    std::string error;
    if (!codec::Encode(L, 1, bytes, error))
        return PushFail(L, "OnlineEncodedSize: " + error);
    lua_pushnumber(L, static_cast<double>(bytes.size()));
    return 1;
}

// OnlinePoll([slot]) -> array of
//   { kind = "connected" | "disconnected", peer = n }
//   { kind = "msg", peer = n, channel = c, msgType = <string|number>, data = <table|nil> }
// Native input-frame packets never show up here (see net/Slots.h).
int L_OnlinePoll(lua_State *L) {
    const int slot = SlotArg(L, 1);
    std::vector<net::NetEvent> events;
    if (slot)
        net::TakeSlotEvents(slot, events);

    lua_createtable(L, static_cast<int>(events.size()), 1);
    const int result = lua_gettop(L);
    int index = 0;
    for (auto &e : events) {
        lua_createtable(L, 0, 6);
        const int item = lua_gettop(L);
        lua_pushnumber(L, e.peer);
        lua_setfield(L, item, "peer");
        switch (e.type) {
        case net::NetEvent::Type::Connected:
            SetStringField(L, item, "kind", "connected");
            break;
        case net::NetEvent::Type::Disconnected:
            SetStringField(L, item, "kind", "disconnected");
            break;
        case net::NetEvent::Type::Message: {
            size_t pos = 0;
            std::string error;
            if (!codec::Decode(L, e.data.data(), e.data.size(), pos, error)) {
                Logf("[net] dropped undecodable message from peer %u (%zu bytes): %s", e.peer, e.data.size(),
                     error.c_str());
                lua_settop(L, item - 1);
                continue;
            }
            lua_setfield(L, item, "msgType");
            if (pos < e.data.size()) {
                if (!codec::Decode(L, e.data.data(), e.data.size(), pos, error)) {
                    Logf("[net] dropped message with bad payload from peer %u: %s", e.peer, error.c_str());
                    lua_settop(L, item - 1);
                    continue;
                }
                lua_setfield(L, item, "data");
            }
            SetStringField(L, item, "kind", "msg");
            lua_pushnumber(L, e.channel);
            lua_setfield(L, item, "channel");
            break;
        }
        }
        lua_rawseti(L, result, ++index);
    }
    return 1;
}

// OnlineSleep(ms) -- dev helper for synchronous tests, clamped to 0..1000
int L_OnlineSleep(lua_State *L) {
    double ms = lua_type(L, 1) == LUA_TNUMBER ? lua_tonumber(L, 1) : 0;
    ms = ms < 0 ? 0 : (ms > 1000 ? 1000 : ms);
    Sleep(static_cast<DWORD>(ms));
    return 0;
}

// OnlineTimeMs() -> monotonic milliseconds (game Lua has no os.clock)
int L_OnlineTimeMs(lua_State *L) {
    lua_pushnumber(L, static_cast<double>(GetTickCount64()));
    return 1;
}

// OnlineInstance() -> n (1 = the first game on this PC; 2+ = a dev guest-only
// instance started with multiinstance.flag, app/Instance.h)
int L_OnlineInstance(lua_State *L) {
    lua_pushnumber(L, instance::Number());
    return 1;
}

// OnlineFlag(name) -> content string if <modDir>\<name>.flag exists, else nil.
// name: letters, digits, '_' and '-' only.
int L_OnlineFlag(lua_State *L) {
    const std::string name = StringArg(L, 1);
    if (name.empty() || name.size() > 32 || name.find_first_not_of(
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-") != std::string::npos) {
        lua_pushnil(L);
        return 1;
    }
    std::string content;
    if (!ReadFlag(name, content)) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushlstring(L, content.data(), content.size());
    return 1;
}

// OnlineSelfTestPending() -> true once per process if <modDir>\selftest.flag exists
int L_OnlineSelfTestPending(lua_State *L) {
    std::string content;
    const bool pending = ReadFlag("selftest", content) && !gSelfTestClaimed;
    if (pending)
        gSelfTestClaimed = true;
    lua_pushboolean(L, pending ? 1 : 0);
    return 1;
}

int L_OnlineGameVariant(lua_State *L) {
    lua_pushstring(L, gConfig.gameVariant.c_str());
    return 1;
}

// OnlineModDir() -> absolute path of the mod folder (UTF-8, forward slashes)
int L_OnlineModDir(lua_State *L) {
    std::string s = ToUtf8(gConfig.modDir);
    for (auto &c : s)
        if (c == '\\')
            c = '/';
    lua_pushstring(L, s.c_str());
    return 1;
}

int L_OnlineModVersion(lua_State *L) {
    lua_pushstring(L, HO_VERSION);
    return 1;
}

int L_OnlineGameBuild(lua_State *L) {
    lua_pushstring(L, gConfig.gameBuild.c_str());
    return 1;
}

// OnlineCodecRoundTrip(value) -> copy, byteCount | false, err  (codec test helper)
int L_OnlineCodecRoundTrip(lua_State *L) {
    std::vector<uint8_t> bytes;
    std::string error;
    if (!codec::Encode(L, 1, bytes, error))
        return PushFail(L, error);
    size_t pos = 0;
    if (!codec::Decode(L, bytes.data(), bytes.size(), pos, error))
        return PushFail(L, error);
    if (pos != bytes.size()) {
        lua_pop(L, 1);
        return PushFail(L, "trailing bytes after decode");
    }
    lua_pushnumber(L, static_cast<double>(bytes.size()));
    return 2;
}

// OnlineLoadModFile(relPath) -> function | nil, err
// Compiles <modDir>\relPath with the engine's luaL_loadbufferx (status code, no
// Lua error). Use this for user-editable files such as config.lua: ModRequire
// raises its errors with the loader's own Lua copy, which terminates the game
// (see docs/M1-results.md). relPath must be relative and must not contain "..".
int L_OnlineLoadModFile(lua_State *L) {
    const std::string rel = StringArg(L, 1);
    if (rel.empty() || rel.find("..") != std::string::npos || rel.find(':') != std::string::npos || rel[0] == '/' ||
        rel[0] == '\\') {
        lua_pushnil(L);
        lua_pushstring(L, "OnlineLoadModFile: path must be relative to the mod folder");
        return 2;
    }
    const auto path = gConfig.modDir / std::filesystem::path(std::u8string(rel.begin(), rel.end()));
    std::ifstream in(path, std::ios::binary);
    if (!in) {
        lua_pushnil(L);
        lua_pushstring(L, ("cannot open " + rel).c_str());
        return 2;
    }
    std::ostringstream ss;
    ss << in.rdbuf();
    std::string code = ss.str();
    // Editors such as Notepad may save UTF-8 with a BOM; the Lua parser rejects it.
    if (code.size() >= 3 && static_cast<unsigned char>(code[0]) == 0xEF &&
        static_cast<unsigned char>(code[1]) == 0xBB && static_cast<unsigned char>(code[2]) == 0xBF)
        code.erase(0, 3);
    std::string chunkName = "@Content\\Mods\\" + ToUtf8(gConfig.modDir.filename()) + "\\" + rel;
    for (auto &c : chunkName)
        if (c == '/')
            c = '\\';
    if (luaL_loadbufferx(L, code.data(), code.size(), chunkName.c_str(), "t") != LUA_OK) {
        lua_pushnil(L);
        lua_insert(L, -2); // nil, message
        return 2;
    }
    return 1;
}

// 0.6.6: the player's multiplayer settings (Online page): a small key=value text file next to the
// guest's save copy, <Saved Games>\Hades\HadesOnline\settings[.<instance>].txt. Read as plain text and
// parsed by Lua (never run). OnlineSettingsRead() -> text | nil; OnlineSettingsWrite(text) -> true |
// false, err (written to a temporary file first, then renamed over the old one).
static std::filesystem::path SettingsPath() {
    return Log::DefaultPath().parent_path() / L"HadesOnline" / (L"settings" + instance::Suffix() + L".txt");
}

int L_OnlineSettingsRead(lua_State *L) {
    std::ifstream in(SettingsPath(), std::ios::binary);
    if (!in) {
        lua_pushnil(L);
        return 1;
    }
    std::ostringstream ss;
    ss << in.rdbuf();
    const std::string text = ss.str();
    if (text.size() > 16384) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushlstring(L, text.data(), text.size());
    return 1;
}

int L_OnlineSettingsWrite(lua_State *L) {
    const std::string text = StringArg(L, 1);
    if (text.size() > 16384)
        return PushFail(L, "OnlineSettingsWrite: text too long");
    const auto path = SettingsPath();
    std::error_code ec;
    std::filesystem::create_directories(path.parent_path(), ec);
    auto tmp = path;
    tmp += L".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (!out)
            return PushFail(L, "cannot write " + ToUtf8(tmp));
        out.write(text.data(), static_cast<std::streamsize>(text.size()));
        if (!out)
            return PushFail(L, "cannot write " + ToUtf8(tmp));
    }
    std::filesystem::rename(tmp, path, ec);
    if (ec)
        return PushFail(L, "cannot rename " + ToUtf8(tmp) + ": " + ec.message());
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineStash(key, value) -> true | false, err
// Keeps an encoded copy of value (table/number/string/bool) natively, so it
// survives the game recreating its Lua state. value nil deletes the key.
int L_OnlineStash(lua_State *L) {
    const std::string key = StringArg(L, 1);
    if (key.empty())
        return PushFail(L, "OnlineStash: key must be a non-empty string");
    if (lua_type(L, 2) == LUA_TNIL || lua_type(L, 2) == LUA_TNONE) {
        gStash.erase(key);
        lua_pushboolean(L, 1);
        return 1;
    }
    std::vector<uint8_t> bytes;
    std::string error;
    if (!codec::Encode(L, 2, bytes, error))
        return PushFail(L, "OnlineStash: " + error);
    gStash[key] = std::move(bytes);
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineUnstash(key) -> value | nil
int L_OnlineUnstash(lua_State *L) {
    const auto it = gStash.find(StringArg(L, 1));
    if (it == gStash.end()) {
        lua_pushnil(L);
        return 1;
    }
    size_t pos = 0;
    std::string error;
    if (!codec::Decode(L, it->second.data(), it->second.size(), pos, error)) {
        lua_pushnil(L);
        return 1;
    }
    return 1;
}

// 0.6.8: a stash entry kept on disk too (a guest's own hero for resuming an escape after its game
// crashed or was closed): <Saved Games>\Hades\HadesOnline\stash-<key>[.<instance>].bin, the codec's
// bytes. OnlineStashSave(key) -> true | false, err (written to a temporary file first, then renamed;
// no entry = the file removed); OnlineStashLoad(key) -> true (the file's bytes are the entry now) |
// false, err.
static bool StashKeyOk(const std::string &key) {
    if (key.empty() || key.size() > 64)
        return false;
    for (const char c : key)
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '_' ||
              c == '-'))
            return false;
    return true;
}

static std::filesystem::path StashPath(const std::string &key) {
    return Log::DefaultPath().parent_path() / L"HadesOnline" /
           (L"stash-" + std::wstring(key.begin(), key.end()) + instance::Suffix() + L".bin");
}

int L_OnlineStashSave(lua_State *L) {
    const std::string key = StringArg(L, 1);
    if (!StashKeyOk(key))
        return PushFail(L, "OnlineStashSave: bad key");
    const auto path = StashPath(key);
    std::error_code ec;
    const auto it = gStash.find(key);
    if (it == gStash.end()) {
        std::filesystem::remove(path, ec);
        lua_pushboolean(L, 1);
        return 1;
    }
    std::filesystem::create_directories(path.parent_path(), ec);
    auto tmp = path;
    tmp += L".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (!out)
            return PushFail(L, "cannot write " + ToUtf8(tmp));
        out.write(reinterpret_cast<const char *>(it->second.data()), static_cast<std::streamsize>(it->second.size()));
        if (!out)
            return PushFail(L, "cannot write " + ToUtf8(tmp));
    }
    std::filesystem::rename(tmp, path, ec);
    if (ec)
        return PushFail(L, "cannot rename " + ToUtf8(tmp) + ": " + ec.message());
    lua_pushboolean(L, 1);
    return 1;
}

int L_OnlineStashLoad(lua_State *L) {
    const std::string key = StringArg(L, 1);
    if (!StashKeyOk(key))
        return PushFail(L, "OnlineStashLoad: bad key");
    std::ifstream in(StashPath(key), std::ios::binary);
    if (!in)
        return PushFail(L, "no file");
    std::vector<uint8_t> bytes((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    if (bytes.empty() || bytes.size() > 64u * 1024u * 1024u)
        return PushFail(L, "empty or too big");
    // only bytes the codec can read become the entry
    size_t pos = 0;
    std::string error;
    const int top = lua_gettop(L);
    const bool ok = codec::Decode(L, bytes.data(), bytes.size(), pos, error);
    lua_settop(L, top);
    if (!ok)
        return PushFail(L, "cannot decode: " + error);
    gStash[key] = std::move(bytes);
    lua_pushboolean(L, 1);
    return 1;
}

// ------------------------------------------------------------ input control

// OnlineInputEnable(capture, inject) -> true
int L_OnlineInputEnable(lua_State *L) {
    input::InputModule::Instance().Enable(lua_toboolean(L, 1) != 0, lua_toboolean(L, 2) != 0);
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineInputConfigure{ slot=3, playerId=1, axisScale=1, axisYSign=1, triggerAxisL=4,
//                       triggerAxisR=5, triggerScale=1, jitterDepth=2, facingSource=1 } -> true | false, err
int L_OnlineInputConfigure(lua_State *L) {
    if (lua_type(L, 1) != LUA_TTABLE)
        return PushFail(L, "OnlineInputConfigure: argument must be a table");
    auto &m = input::InputModule::Instance();
    double v = 0;
    if (NumberField(L, 1, "slot", v) && !m.SetSlot(static_cast<int>(v)))
        return PushFail(L, "OnlineInputConfigure: slot must be 0..3");
    if (NumberField(L, 1, "playerId", v))
        m.SetLocalPlayerId(static_cast<uint8_t>(v));
    // Decision 16: frames are played by the sender's time; the playout delay is
    // jitterMs, or jitterDepth frames of 60 Hz (17 ms each).
    if (NumberField(L, 1, "jitterMs", v) && v >= 0 && v <= 500)
        m.SetJitterDelayMs(v);
    else if (NumberField(L, 1, "jitterDepth", v) && v >= 1 && v <= 8)
        m.SetJitterDelayMs(v * 17.0);
    // facingSource: 1 = the hero's goal angle (default), 0 = its current direction
    if (NumberField(L, 1, "facingSource", v))
        m.SetFacingFromGoal(v != 0);
    if (NumberField(L, 1, "tapLog", v))
        m.SetTapLog(v != 0);
    input::AxisConfig cfg = m.GetAxisConfig();
    if (NumberField(L, 1, "axisScale", v) && v != 0)
        cfg.scale = static_cast<float>(v);
    if (NumberField(L, 1, "axisYSign", v))
        cfg.ySign = v < 0 ? -1.0f : 1.0f;
    if (NumberField(L, 1, "triggerAxisL", v))
        cfg.triggerAxisL = static_cast<int>(v);
    if (NumberField(L, 1, "triggerAxisR", v))
        cfg.triggerAxisR = static_cast<int>(v);
    if (NumberField(L, 1, "triggerScale", v) && v != 0)
        cfg.triggerScale = static_cast<float>(v);
    m.SetAxisConfig(cfg);
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineInputSetRemote(playerId, slot) -> true | false, err   (a puppet exists: its frames go to that pad slot)
int L_OnlineInputSetRemote(lua_State *L) {
    if (lua_type(L, 1) != LUA_TNUMBER || lua_type(L, 2) != LUA_TNUMBER)
        return PushFail(L, "OnlineInputSetRemote(playerId, slot)");
    std::string error;
    if (!input::InputModule::Instance().SetRemote(static_cast<uint8_t>(lua_tonumber(L, 1)),
                                                  static_cast<int>(lua_tonumber(L, 2)), &error))
        return PushFail(L, error);
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineInputRemoveRemote(playerId)
int L_OnlineInputRemoveRemote(lua_State *L) {
    if (lua_type(L, 1) == LUA_TNUMBER)
        input::InputModule::Instance().RemoveRemote(static_cast<uint8_t>(lua_tonumber(L, 1)));
    return 0;
}

// OnlineInputInject(playerId, on) -- per remote player (decision 8 gating: stalled, other map)
int L_OnlineInputInject(lua_State *L) {
    if (lua_type(L, 1) == LUA_TNUMBER)
        input::InputModule::Instance().SetRemoteInject(static_cast<uint8_t>(lua_tonumber(L, 1)),
                                                       lua_toboolean(L, 2) != 0);
    return 0;
}

// OnlineInputCalibrate(on) -> true
int L_OnlineInputCalibrate(lua_State *L) {
    input::InputModule::Instance().SetCalibrate(lua_toboolean(L, 1) != 0);
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineInputStats() -> table
int L_OnlineInputStats(lua_State *L) {
    const auto s = input::InputModule::Instance().GetStats();
    lua_createtable(L, 0, 24);
    const int t = lua_gettop(L);
    SetStringField(L, t, "source", input::ToString(s.source));
    SetBoolField(L, t, "hooked", gConfig.inputHooked);
    SetBoolField(L, t, "capture", s.capture);
    SetBoolField(L, t, "inject", s.inject);
    SetBoolField(L, t, "calibrate", s.calibrate);
    SetNumberField(L, t, "slot", s.slot);
    SetNumberField(L, t, "remoteCount", static_cast<double>(s.remotes.size()));
    SetNumberField(L, t, "playerId", s.localPlayerId);
    SetNumberField(L, t, "ticks", static_cast<double>(s.ticks));
    SetNumberField(L, t, "framesSent", static_cast<double>(s.framesCaptured));
    SetNumberField(L, t, "packetsSent", static_cast<double>(s.packetsSent));
    SetNumberField(L, t, "packetsReceived", static_cast<double>(s.packetsReceived));
    SetNumberField(L, t, "badPackets", static_cast<double>(s.badPackets));
    SetNumberField(L, t, "unknownPlayer", static_cast<double>(s.unknownPlayer));
    SetNumberField(L, t, "injected", static_cast<double>(s.injected));
    SetBoolField(L, t, "echoConnected", s.echoConnected);
    SetStringField(L, t, "demoPhase", s.demoPhase);
    // Sums over the remote players (0.3.x names kept for the logs).
    input::JitterStats sum;
    for (const auto &r : s.remotes) {
        sum.pushed += r.jitter.pushed;
        sum.duplicates += r.jitter.duplicates;
        sum.late += r.jitter.late;
        sum.lost += r.jitter.lost;
        sum.merged += r.jitter.merged;
        sum.stale += r.jitter.stale;
        sum.held += r.jitter.held;
        sum.played += r.jitter.played;
        sum.depth = std::max(sum.depth, r.jitter.depth);
    }
    SetNumberField(L, t, "framesReceived", static_cast<double>(sum.pushed));
    SetNumberField(L, t, "duplicates", static_cast<double>(sum.duplicates));
    SetNumberField(L, t, "late", static_cast<double>(sum.late));
    SetNumberField(L, t, "lost", static_cast<double>(sum.lost));
    SetNumberField(L, t, "merged", static_cast<double>(sum.merged));
    SetNumberField(L, t, "stale", static_cast<double>(sum.stale));
    SetNumberField(L, t, "held", static_cast<double>(sum.held));
    SetNumberField(L, t, "played", static_cast<double>(sum.played));
    SetNumberField(L, t, "bufferDepth", static_cast<double>(sum.depth));
    lua_createtable(L, 0, 4);
    for (const auto &r : s.remotes) {
        lua_createtable(L, 0, 20);
        const int rt = lua_gettop(L);
        SetNumberField(L, rt, "slot", r.slot);
        SetBoolField(L, rt, "inject", r.inject);
        SetNumberField(L, rt, "packets", static_cast<double>(r.packetsReceived));
        SetNumberField(L, rt, "notInjecting", static_cast<double>(r.notInjecting));
        SetNumberField(L, rt, "injected", static_cast<double>(r.injected));
        SetNumberField(L, rt, "frames", static_cast<double>(r.jitter.pushed));
        SetNumberField(L, rt, "played", static_cast<double>(r.jitter.played));
        SetNumberField(L, rt, "merged", static_cast<double>(r.jitter.merged));
        SetNumberField(L, rt, "held", static_cast<double>(r.jitter.held));
        SetNumberField(L, rt, "lost", static_cast<double>(r.jitter.lost));
        SetNumberField(L, rt, "stale", static_cast<double>(r.jitter.stale));
        SetNumberField(L, rt, "duplicates", static_cast<double>(r.jitter.duplicates));
        SetNumberField(L, rt, "late", static_cast<double>(r.jitter.late));
        SetNumberField(L, rt, "depth", static_cast<double>(r.jitter.depth));
        SetNumberField(L, rt, "presses", static_cast<double>(r.jitter.pressEdges));
        SetNumberField(L, rt, "taps", static_cast<double>(r.jitter.taps));
        SetNumberField(L, rt, "deferred", static_cast<double>(r.jitter.deferred));
        SetNumberField(L, rt, "offsetMs", r.jitter.offsetMs);
        SetNumberField(L, rt, "delayMs", r.jitter.delayMs);
        SetNumberField(L, rt, "lastSeq", static_cast<double>(r.jitter.lastPlayedSeq));
        lua_rawseti(L, -2, r.playerId);
    }
    lua_setfield(L, t, "remotes");
    lua_createtable(L, 0, 8);
    {
        const int pt = lua_gettop(L);
        SetNumberField(L, pt, "frames", static_cast<double>(s.perf.frames));
        SetNumberField(L, pt, "windowMs", s.perf.windowMs);
        SetNumberField(L, pt, "avgMs", s.perf.avgMs);
        SetNumberField(L, pt, "p95Ms", s.perf.p95Ms);
        SetNumberField(L, pt, "maxMs", s.perf.maxMs);
        SetNumberField(L, pt, "over20", static_cast<double>(s.perf.over20));
        SetNumberField(L, pt, "over33", static_cast<double>(s.perf.over33));
    }
    lua_setfield(L, t, "perf");
    return 1;
}

// ---- dev fake players (loopback.flag only, input/FakePeer.h)

// OnlineDevFakeInput{ slot, playerId, hz, pattern, periodMs, phase, tapEveryMs, tapButton } -> true | false, err
int L_OnlineDevFakeInput(lua_State *L) {
    std::string flag;
    if (!ReadFlag("loopback", flag))
        return PushFail(L, "dev only (loopback.flag)");
    if (lua_type(L, 1) != LUA_TTABLE)
        return PushFail(L, "argument must be a table");
    input::FakePeerConfig c;
    double v = 0;
    if (NumberField(L, 1, "slot", v))
        c.slot = static_cast<int>(v);
    if (NumberField(L, 1, "playerId", v))
        c.playerId = static_cast<uint8_t>(v);
    if (NumberField(L, 1, "hz", v))
        c.hz = v;
    if (NumberField(L, 1, "periodMs", v))
        c.periodMs = v;
    if (NumberField(L, 1, "phase", v))
        c.phase = v;
    if (NumberField(L, 1, "stick", v) && v >= 0 && v <= 1)
        c.stick = v;
    if (NumberField(L, 1, "tapEveryMs", v))
        c.tapEveryMs = v;
    if (NumberField(L, 1, "tapButton", v))
        c.tapButton = static_cast<int>(v);
    if (NumberField(L, 1, "tapHoldMs", v) && v >= 0)
        c.tapHoldMs = v;
    lua_getfield(L, 1, "pattern");
    if (lua_type(L, -1) == LUA_TSTRING)
        c.pattern = lua_tostring(L, -1);
    lua_pop(L, 1);
    std::string error;
    if (!input::StartFakePeer(c, error))
        return PushFail(L, error);
    lua_pushboolean(L, 1);
    return 1;
}

int L_OnlineDevFakeInputStop(lua_State *L) {
    if (lua_type(L, 1) == LUA_TNUMBER)
        input::StopFakePeer(static_cast<uint8_t>(lua_tonumber(L, 1)));
    return 0;
}

int L_OnlineDevFakeInputDead(lua_State *L) {
    if (lua_type(L, 1) == LUA_TNUMBER)
        input::SetFakePeerDead(static_cast<uint8_t>(lua_tonumber(L, 1)), lua_toboolean(L, 2) != 0);
    return 0;
}

// OnlineDevFakeInputStats() -> { [playerId] = { slot, hz, frames, packets, taps, dead } }
int L_OnlineDevFakeInputStats(lua_State *L) {
    const auto all = input::GetFakePeerStats();
    lua_createtable(L, 0, 4);
    for (const auto &s : all) {
        lua_createtable(L, 0, 6);
        const int t = lua_gettop(L);
        SetNumberField(L, t, "slot", s.slot);
        SetNumberField(L, t, "hz", s.hz);
        SetNumberField(L, t, "frames", static_cast<double>(s.frames));
        SetNumberField(L, t, "packets", static_cast<double>(s.packets));
        SetNumberField(L, t, "taps", static_cast<double>(s.taps));
        SetBoolField(L, t, "dead", s.dead);
        // 0.4.1: sender times (input clock) of the last presses, oldest first: [k] = { n, t }
        lua_createtable(L, static_cast<int>(s.recentTaps.size()), 0);
        for (size_t k = 0; k < s.recentTaps.size(); ++k) {
            lua_createtable(L, 0, 2);
            SetNumberField(L, lua_gettop(L), "n", static_cast<double>(s.recentTaps[k].first));
            SetNumberField(L, lua_gettop(L), "t", s.recentTaps[k].second);
            lua_rawseti(L, -2, static_cast<int>(k + 1));
        }
        lua_setfield(L, t, "recentTaps");
        lua_rawseti(L, -2, s.playerId);
    }
    return 1;
}

// ------------------------------------------------------------ background running

// OnlineBackgroundRun(on [, why]) -- decision 11 rule 3: keep the game running
// while its window is in the background (on while the session is Connected).
int L_OnlineBackgroundRun(lua_State *L) {
    app::SetSessionActive(lua_toboolean(L, 1) != 0, lua_type(L, 2) == LUA_TSTRING ? StringArg(L, 2) : "lua");
    return 0;
}

// OnlineFocusInfo() -> { session, hooked, window (-1 unknown | 0 inactive | 1 active), backgroundFrames,
//                        backgroundSpells, pausedSpells, neutralFrames }
int L_OnlineFocusInfo(lua_State *L) {
    const auto s = app::GetStats();
    lua_createtable(L, 0, 8);
    const int t = lua_gettop(L);
    SetBoolField(L, t, "session", s.session);
    SetBoolField(L, t, "hooked", s.hooked);
    SetNumberField(L, t, "window", s.window);
    SetNumberField(L, t, "backgroundFrames", static_cast<double>(s.backgroundFrames));
    SetNumberField(L, t, "backgroundSpells", static_cast<double>(s.backgroundSpells));
    SetNumberField(L, t, "pausedSpells", static_cast<double>(s.pausedSpells));
    SetNumberField(L, t, "neutralFrames", static_cast<double>(s.neutralFrames));
    SetBoolField(L, t, "paused", s.paused);
    SetNumberField(L, t, "pauseSpells", static_cast<double>(s.pauseSpells));
    SetNumberField(L, t, "pauseFrames", static_cast<double>(s.pauseFrames));
    SetNumberField(L, t, "pauseResumes", static_cast<double>(s.pauseResumes));
    SetNumberField(L, t, "pauseStopsBlocked", static_cast<double>(s.pauseStopsBlocked));
    SetNumberField(L, t, "pauseShipped", static_cast<double>(s.pauseShipped));
    return 1;
}

// 0.6.16: OnlineKeyDown(vk) -> true while that key (a Windows virtual-key code) is held and this game's
// window is the one in front. For the mod's own keys (the damage panel on the backquote key): the engine's
// key names are not documented, and a key held in another window must not count.
int L_OnlineKeyDown(lua_State *L) {
    bool down = false;
    if (lua_type(L, 1) == LUA_TNUMBER) {
        const int vk = static_cast<int>(lua_tonumber(L, 1));
        if (vk > 0 && vk < 256) {
            const HWND front = GetForegroundWindow();
            DWORD pid = 0;
            if (front != nullptr) GetWindowThreadProcessId(front, &pid);
            if (pid == GetCurrentProcessId()) down = (GetAsyncKeyState(vk) & 0x8000) != 0;
        }
    }
    lua_pushboolean(L, down ? 1 : 0);
    return 1;
}

// 0.4.1 (HeroFire, decision 18): the input clock (input/Clock.h, the clock of the
// input frames' sender time) in ms.
int L_OnlineInputClockMs(lua_State *L) {
    lua_pushnumber(L, input::NowMs());
    return 1;
}

// OnlineInputExpectedMs(playerId, senderMs) -> local input-clock ms at which that
// player's frame with this sender time is played, or nil (no input from it yet).
int L_OnlineInputExpectedMs(lua_State *L) {
    if (lua_type(L, 1) != LUA_TNUMBER || lua_type(L, 2) != LUA_TNUMBER) {
        lua_pushnil(L);
        return 1;
    }
    double out = 0;
    const double t = lua_tonumber(L, 2);
    if (!input::InputModule::Instance().ExpectedLocalMs(static_cast<uint8_t>(lua_tonumber(L, 1)),
                                                        static_cast<uint32_t>(static_cast<int64_t>(t)), out)) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushnumber(L, out);
    return 1;
}

// ---- dev: a transport connect that happens later (loopback.flag only)
// OnlineDevConnectLater(addr, port, slot, delayMs) -> true | false, err
int L_OnlineDevConnectLater(lua_State *L) {
    std::string flag;
    if (!ReadFlag("loopback", flag))
        return PushFail(L, "dev only (loopback.flag)");
    uint16_t port = 0;
    const int slot = SlotArg(L, 3);
    if (lua_type(L, 1) != LUA_TSTRING || !PortArg(L, 2, port) || !slot || lua_type(L, 4) != LUA_TNUMBER)
        return PushFail(L, "OnlineDevConnectLater(addr, port, slot, delayMs)");
    // On a timer thread, not the game loop: a real joiner connects from another PC whether or
    // not this game's loop runs (pause menu, minimised window). The slot's transport is
    // created here on the game thread; only Connect() runs on the timer thread.
    net::ITransport *t = &net::SlotTransport(slot);
    const std::string addr = StringArg(L, 1);
    const DWORD delay = static_cast<DWORD>(lua_tonumber(L, 4));
    std::thread([t, addr, port, delay, slot] {
        Sleep(delay);
        const bool ok = t->Connect(addr, port);
        Logf("[loopback] native connect of slot %d to %s:%u now (scheduled by joinlater, timer thread): %s", slot,
             addr.c_str(), port, ok ? "started" : t->GetLastError().c_str());
    }).detach();
    lua_pushboolean(L, 1);
    return 1;
}

// ------------------------------------------------------------ Steam (0.5.0, DESIGN.md 6.1 decision 20)
// Ids (SteamIDs, lobby ids) are passed as decimal strings: they do not fit a
// Lua number exactly.

void PushLobbyStatus(lua_State *L, const steam::LobbyStatus &s) {
    lua_createtable(L, 0, 24);
    const int t = lua_gettop(L);
    SetBoolField(L, t, "available", s.steam);
    SetStringField(L, t, "why", s.steamWhy.c_str());
    SetStringField(L, t, "persona", s.persona.c_str());
    SetStringField(L, t, "steamId", s.steamId.c_str());
    SetNumberField(L, t, "appId", s.appId);
    SetStringField(L, t, "relay", s.relay.c_str());
    SetBoolField(L, t, "overlayEnabled", s.overlayEnabled);
    SetBoolField(L, t, "overlayActive", s.overlayActive);
    SetNumberField(L, t, "overlayActivations", static_cast<double>(s.overlayActivations));
    SetBoolField(L, t, "privateLobby", s.privateLobby);
    lua_createtable(L, 0, 12);
    const int lb = lua_gettop(L);
    SetStringField(L, lb, "state", s.state.c_str());
    SetStringField(L, lb, "id", s.id.c_str());
    SetStringField(L, lb, "owner", s.owner.c_str());
    SetBoolField(L, lb, "isOwner", s.isOwner);
    SetNumberField(L, lb, "members", s.members);
    SetBoolField(L, lb, "joinable", s.joinable);
    SetStringField(L, lb, "error", s.error.c_str());
    SetStringField(L, lb, "errorCode", s.errorCode.c_str());
    SetStringField(L, lb, "ver", s.ver.c_str());
    SetStringField(L, lb, "proto", s.proto.c_str());
    SetStringField(L, lb, "host", s.host.c_str());
    lua_setfield(L, t, "lobby");
    const auto ts = net::GetSteamTransportStats();
    SetNumberField(L, t, "accepted", static_cast<double>(ts.accepted));
    SetNumberField(L, t, "refused", static_cast<double>(ts.refused));
    SetNumberField(L, t, "sendFailed", static_cast<double>(ts.sendFailed));
}

// OnlineSteamInfo() -> { available, why, persona, steamId, appId, relay, overlayEnabled, overlayActive,
//   overlayActivations, privateLobby, accepted, refused, sendFailed,
//   lobby = { state, id, owner, isOwner, members, joinable, error, errorCode, ver, proto, host } }
int L_OnlineSteamInfo(lua_State *L) {
    PushLobbyStatus(L, steam::Status());
    return 1;
}

// OnlineSteamCreateLobby(protocol) -> true | false, err (asynchronous: watch OnlineSteamInfo().lobby.state)
int L_OnlineSteamCreateLobby(lua_State *L) {
    std::string err;
    const int proto = lua_type(L, 1) == LUA_TNUMBER ? static_cast<int>(lua_tonumber(L, 1)) : 0;
    if (!steam::CreateLobby(proto, err))
        return PushFail(L, err);
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineSteamLeaveLobby([why])
int L_OnlineSteamLeaveLobby(lua_State *L) {
    steam::LeaveLobby(lua_type(L, 1) == LUA_TSTRING ? StringArg(L, 1) : "lua");
    return 0;
}

// OnlineSteamJoinLobby(lobbyId [, source]) -> true | false, err
int L_OnlineSteamJoinLobby(lua_State *L) {
    std::string err;
    const uint64_t id = steam::ParseId(lua_type(L, 1) == LUA_TSTRING ? StringArg(L, 1) : std::string());
    const std::string source = lua_type(L, 2) == LUA_TSTRING ? StringArg(L, 2) : "lua";
    if (!steam::JoinLobby(id, source, err))
        return PushFail(L, err);
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineSteamInvite() -> true | false, err  (opens the Steam overlay's invite dialog for our lobby)
int L_OnlineSteamInvite(lua_State *L) {
    std::string err;
    if (!steam::OpenInviteDialog(err))
        return PushFail(L, err);
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineSteamFriendsHosting() -> { { lobby = "id", name = "persona", ver = "0.5.0" }, ... }
// (polls the friends list at most every 2 s; names are for the page only, never log them)
int L_OnlineSteamFriendsHosting(lua_State *L) {
    const auto list = steam::FriendsHosting();
    lua_createtable(L, static_cast<int>(list.size()), 1);
    int i = 0;
    for (const auto &f : list) {
        lua_createtable(L, 0, 3);
        const int t = lua_gettop(L);
        SetStringField(L, t, "lobby", std::to_string(f.lobby).c_str());
        SetStringField(L, t, "name", f.name.c_str());
        SetStringField(L, t, "ver", f.ver.c_str());
        lua_rawseti(L, -2, ++i);
    }
    return 1;
}

int PushPending(lua_State *L, bool take) {
    steam::PendingJoin p;
    if (!(take ? steam::TakePendingJoin(p) : steam::PeekPendingJoin(p))) {
        lua_pushnil(L);
        return 1;
    }
    lua_createtable(L, 0, 3);
    const int t = lua_gettop(L);
    SetStringField(L, t, "lobby", p.lobby ? std::to_string(p.lobby).c_str() : "");
    SetStringField(L, t, "source", p.source.c_str());
    SetStringField(L, t, "friend", p.friendName.c_str());
    return 1;
}

// OnlineSteamPendingJoin() -> { lobby = "id" ("" = invalid id), source, friend } | nil   (peek)
int L_OnlineSteamPendingJoin(lua_State *L) { return PushPending(L, false); }
// OnlineSteamTakePendingJoin() -> same, and forgets it
int L_OnlineSteamTakePendingJoin(lua_State *L) { return PushPending(L, true); }

// Dev (steamtest.flag only): OnlineSteamDevGate("deny" | "lobby")
int L_OnlineSteamDevGate(lua_State *L) {
    std::string flag;
    if (!ReadFlag("steamtest", flag))
        return PushFail(L, "dev only (steamtest.flag)");
    steam::SetDevGateMode(StringArg(L, 1) == "deny" ? steam::GateMode::Deny : steam::GateMode::Lobby);
    lua_pushboolean(L, 1);
    return 1;
}

// Dev (steamtest.flag only): OnlineSteamDevPendingJoin(lobbyId, source) - as if a request came in
int L_OnlineSteamDevPendingJoin(lua_State *L) {
    std::string flag;
    if (!ReadFlag("steamtest", flag))
        return PushFail(L, "dev only (steamtest.flag)");
    steam::PendingJoin p;
    p.lobby = steam::ParseId(StringArg(L, 1));
    p.source = lua_type(L, 2) == LUA_TSTRING ? StringArg(L, 2) : "dev";
    steam::SetPendingJoin(p);
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineTransportInfo([slot]) -> { kind = "composite"|"other"|"none", enet = {state, hosting, error},
//                                  steam = {state, hosting, error}, peers = { [peer] = "enet"|"steam" } }
int L_OnlineTransportInfo(lua_State *L) {
    const int slot = SlotArg(L, 1);
    net::ITransport *t = slot ? net::FindSlotTransport(slot) : nullptr;
    auto *c = dynamic_cast<net::CompositeTransport *>(t);
    lua_createtable(L, 0, 4);
    const int r = lua_gettop(L);
    SetStringField(L, r, "kind", c ? "composite" : (t ? "other" : "none"));
    if (c) {
        for (const auto &ci : c->ChildInfo()) {
            lua_createtable(L, 0, 3);
            const int ct = lua_gettop(L);
            SetStringField(L, ct, "state", net::ToString(ci.state));
            SetBoolField(L, ct, "hosting", ci.hosting);
            SetStringField(L, ct, "error", ci.error.c_str());
            lua_setfield(L, r, ci.name.c_str());
        }
        lua_createtable(L, 0, 4);
        for (const auto &[peer, pid] : net::PeerPlayers(slot)) {
            (void)pid;
            lua_pushstring(L, c->PeerChild(peer).c_str());
            lua_rawseti(L, -2, static_cast<int>(peer));
        }
        lua_setfield(L, r, "peers");
    }
    return 1;
}

struct Fn {
    const char *name;
    lua_CFunction fn;
};
constexpr Fn kFunctions[] = {
    {"OnlineLog", L_OnlineLog},
    {"OnlineHost", L_OnlineHost},
    {"OnlineConnect", L_OnlineConnect},
    {"OnlineDisconnect", L_OnlineDisconnect},
    {"OnlineDisconnectPeer", L_OnlineDisconnectPeer},
    {"OnlineSayBye", L_OnlineSayBye},
    {"OnlineRelayPeer", L_OnlineRelayPeer},
    {"OnlineRelayHost", L_OnlineRelayHost},
    {"OnlineSetLocalPlayer", L_OnlineSetLocalPlayer},
    {"OnlineRelayStats", L_OnlineRelayStats},
    {"OnlineState", L_OnlineState},
    {"OnlineSend", L_OnlineSend},
    {"OnlineEncodedSize", L_OnlineEncodedSize},
    {"OnlinePoll", L_OnlinePoll},
    {"OnlineSleep", L_OnlineSleep},
    {"OnlineTimeMs", L_OnlineTimeMs},
    {"OnlineFlag", L_OnlineFlag},
    {"OnlineInstance", L_OnlineInstance},
    {"OnlineSelfTestPending", L_OnlineSelfTestPending},
    {"OnlineGameVariant", L_OnlineGameVariant},
    {"OnlineGameBuild", L_OnlineGameBuild},
    {"OnlineModVersion", L_OnlineModVersion},
    {"OnlineModDir", L_OnlineModDir},
    {"OnlineCodecRoundTrip", L_OnlineCodecRoundTrip},
    {"OnlineLoadModFile", L_OnlineLoadModFile},
    {"OnlineSettingsRead", L_OnlineSettingsRead},
    {"OnlineSettingsWrite", L_OnlineSettingsWrite},
    {"OnlineStash", L_OnlineStash},
    {"OnlineUnstash", L_OnlineUnstash},
    {"OnlineStashSave", L_OnlineStashSave},
    {"OnlineStashLoad", L_OnlineStashLoad},
    {"OnlineInputEnable", L_OnlineInputEnable},
    {"OnlineInputConfigure", L_OnlineInputConfigure},
    {"OnlineInputCalibrate", L_OnlineInputCalibrate},
    {"OnlineInputStats", L_OnlineInputStats},
    {"OnlineInputSetRemote", L_OnlineInputSetRemote},
    {"OnlineInputRemoveRemote", L_OnlineInputRemoveRemote},
    {"OnlineInputInject", L_OnlineInputInject},
    {"OnlineDevFakeInput", L_OnlineDevFakeInput},
    {"OnlineDevFakeInputStop", L_OnlineDevFakeInputStop},
    {"OnlineDevFakeInputDead", L_OnlineDevFakeInputDead},
    {"OnlineDevFakeInputStats", L_OnlineDevFakeInputStats},
    {"OnlineBackgroundRun", L_OnlineBackgroundRun},
    {"OnlineFocusInfo", L_OnlineFocusInfo},
    {"OnlineKeyDown", L_OnlineKeyDown},
    {"OnlineInputClockMs", L_OnlineInputClockMs},
    {"OnlineInputExpectedMs", L_OnlineInputExpectedMs},
    {"OnlineSteamInfo", L_OnlineSteamInfo},
    {"OnlineSteamCreateLobby", L_OnlineSteamCreateLobby},
    {"OnlineSteamLeaveLobby", L_OnlineSteamLeaveLobby},
    {"OnlineSteamJoinLobby", L_OnlineSteamJoinLobby},
    {"OnlineSteamInvite", L_OnlineSteamInvite},
    {"OnlineSteamFriendsHosting", L_OnlineSteamFriendsHosting},
    {"OnlineSteamPendingJoin", L_OnlineSteamPendingJoin},
    {"OnlineSteamTakePendingJoin", L_OnlineSteamTakePendingJoin},
    {"OnlineSteamDevGate", L_OnlineSteamDevGate},
    {"OnlineSteamDevPendingJoin", L_OnlineSteamDevPendingJoin},
    {"OnlineTransportInfo", L_OnlineTransportInfo},
    {"OnlineDevConnectLater", L_OnlineDevConnectLater},
};

} // namespace

bool ReadFlag(const std::string &name, std::string &content) {
    // Instance 2+ reads <name>.<n>.flag (app/Instance.h).
    const auto path = gConfig.modDir / instance::FlagFileName(name);
    std::error_code ec;
    if (!std::filesystem::is_regular_file(path, ec))
        return false;
    std::ifstream in(path, std::ios::binary);
    std::ostringstream ss;
    if (in)
        ss << in.rdbuf();
    content = ss.str();
    if (content.size() > 4096)
        content.resize(4096);
    return true;
}

void Unstash(const std::string &key) { gStash.erase(key); }
bool HasStash(const std::string &key) { return gStash.count(key) != 0; }

void SetConfig(const BindingConfig &config) { gConfig = config; }
const BindingConfig &GetConfig() { return gConfig; }
void SetInputHooked(bool hooked) { gConfig.inputHooked = hooked; }

void Register(lua_State *L) {
    for (const auto &f : kFunctions)
        lua_register(L, f.name, f.fn);
    save::RegisterSaveFunctions(L);
    // Decision 11 item 5: when native code ends the guest session (the guest loads
    // its own save), the next Lua state must not restore it from the stash.
    save::SetGuestLeaveHook([](const std::string &why) {
        for (const char *key : {"HadesOnline.Session", "HadesOnline.RemoteLoadout", "HadesOnline.RemoteLoadouts",
                                "HadesOnline.SaveShare"})
            gStash.erase(key);
        Logf("[save] guest: stashed session, remote loadout and save-transfer state dropped (%s)", why.c_str());
    });
}

void Shutdown() {
    input::StopAllFakePeers();
    input::InputModule::Instance().Shutdown();
    net::CloseAllSlots();
}

void ResetForTest() {
    gSelfTestClaimed = false;
    gStash.clear();
    save::ResetForTest();
    app::ResetForTest();
}

} // namespace ho::lua
