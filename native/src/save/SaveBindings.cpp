// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Lua functions of the save transfer (save/SaveShare.h). Same rules as
// lua/LuaBindings.cpp: game thread only, engine-Lua shim, never raise.
//
//   OnlineSaveSendFile(slot, "Profile2.sav" [, reason [, optionsFromFile [, peer]]]) -> info | false, err   host / dev loopback host
//   OnlineSaveSendCurrent(slot [, reason [, peer]]) -> info | false, err   host in a run (late join; peer = that guest only)
//   OnlineSaveHostArm(on [, slot])                                   pick-time send on/off
//   OnlineSaveHostInfo()                     -> { armed, picks, sent, lastSource, lastId, lastSize, lastSha256, lastError }
//   OnlineSaveReceive(slot, msgType, data)   -> status                guest: SaveOffer / SaveChunk
//   OnlineSaveStatus(slot)                   -> status { state, percent, received, chunks, id, size, sha256, source, easyMode, error }
//   OnlineSaveReset(slot)
//   OnlineGuestStore(slot)                   -> { file, options, base, size, sha256 } | false, err
//   OnlineGuestLoad()                        -> true | false, err
//   OnlineGuestBegin()                                               guest protection on
//   OnlineGuestEnd(why)                                              guest protection off
//   OnlineGuestInfo()                        -> { mode, stores, loads, previousProfile, activeProfile, folder, lastError,
//                                                 leftForOwnSave, leftWhy }
//   OnlineGuestLeftAck()                                             Lua saw leftWhy (decision 11 item 5)
#include "save/SaveBindings.h"

#include "Log.h"
#include "lua/LuaApi.h"
#include "lua/LuaBindings.h"
#include "net/Slots.h"
#include "save/RunTransfer.h"
#include "save/SaveShare.h"

namespace ho::save {

namespace {

int PushFail(lua_State *L, const std::string &message) {
    lua_pushboolean(L, 0);
    lua_pushlstring(L, message.data(), message.size());
    return 2;
}

int SlotArg(lua_State *L, int idx) {
    if (lua_type(L, idx) != LUA_TNUMBER)
        return 1;
    const int slot = static_cast<int>(lua_tonumber(L, idx));
    return net::ValidSlot(slot) ? slot : 0;
}

std::string StringAt(lua_State *L, int idx) {
    if (lua_type(L, idx) != LUA_TSTRING)
        return {};
    size_t len = 0;
    const char *s = lua_tolstring(L, idx, &len);
    return std::string(s, len);
}

void SetNum(lua_State *L, int t, const char *k, double v) {
    lua_pushnumber(L, v);
    lua_setfield(L, t, k);
}
void SetStr(lua_State *L, int t, const char *k, const std::string &v) {
    lua_pushlstring(L, v.data(), v.size());
    lua_setfield(L, t, k);
}
void SetBool(lua_State *L, int t, const char *k, bool v) {
    lua_pushboolean(L, v ? 1 : 0);
    lua_setfield(L, t, k);
}

bool NumField(lua_State *L, int t, const char *k, double &out) {
    lua_getfield(L, t, k);
    const bool ok = lua_type(L, -1) == LUA_TNUMBER;
    if (ok)
        out = lua_tonumber(L, -1);
    lua_pop(L, 1);
    return ok;
}
std::string StrField(lua_State *L, int t, const char *k) {
    lua_getfield(L, t, k);
    std::string s = StringAt(L, -1);
    lua_pop(L, 1);
    return s;
}

int PushInfo(lua_State *L, const SendInfo &i) {
    lua_createtable(L, 0, 8);
    const int t = lua_gettop(L);
    SetNum(L, t, "id", i.offer.id);
    SetNum(L, t, "size", static_cast<double>(i.offer.size));
    SetStr(L, t, "sha256", i.offer.sha256);
    SetNum(L, t, "chunks", i.offer.chunks);
    SetNum(L, t, "messages", static_cast<double>(i.messages));
    SetStr(L, t, "source", i.offer.source);
    if (i.offer.options.hasEasyMode)
        SetBool(L, t, "easyMode", i.offer.options.easyMode);
    return 1;
}

int PushStatus(lua_State *L, int slot) {
    const Receiver &r = SlotReceiver(slot);
    lua_createtable(L, 0, 12);
    const int t = lua_gettop(L);
    SetStr(L, t, "state", ToString(r.GetState()));
    SetNum(L, t, "percent", r.Percent());
    SetNum(L, t, "received", r.ChunksReceived());
    SetNum(L, t, "chunks", r.CurrentOffer().chunks);
    SetNum(L, t, "id", r.CurrentOffer().id);
    SetNum(L, t, "size", static_cast<double>(r.CurrentOffer().size));
    SetStr(L, t, "sha256", r.CurrentOffer().sha256);
    SetStr(L, t, "source", r.CurrentOffer().source);
    if (r.CurrentOffer().options.hasEasyMode)
        SetBool(L, t, "easyMode", r.CurrentOffer().options.easyMode);
    if (!r.Error().empty())
        SetStr(L, t, "error", r.Error());
    return 1;
}

int L_SendFile(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (!slot)
        return PushFail(L, "invalid slot");
    SendInfo info;
    std::string error;
    const uint32_t peer = lua_type(L, 5) == LUA_TNUMBER ? static_cast<uint32_t>(lua_tonumber(L, 5)) : net::kAllPeers;
    if (!SendSaveFile(slot, StringAt(L, 2), lua_type(L, 3) == LUA_TSTRING ? StringAt(L, 3) : "requested", info, error,
                      lua_toboolean(L, 4) != 0, peer))
        return PushFail(L, error);
    return PushInfo(L, info);
}

int L_SendCurrent(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (!slot)
        return PushFail(L, "invalid slot");
    SendInfo info;
    std::string error;
    const uint32_t peer = lua_type(L, 3) == LUA_TNUMBER ? static_cast<uint32_t>(lua_tonumber(L, 3)) : net::kAllPeers;
    if (!SendCurrentSave(slot, lua_type(L, 2) == LUA_TSTRING ? StringAt(L, 2) : "requested", info, error, peer))
        return PushFail(L, error);
    return PushInfo(L, info);
}

int L_HostArm(lua_State *L) {
    const int slot = SlotArg(L, 2);
    ArmHostPick(lua_toboolean(L, 1) != 0, slot ? slot : 1);
    return 0;
}

int L_HostInfo(lua_State *L) {
    const HostStats h = GetHostStats();
    lua_createtable(L, 0, 9);
    const int t = lua_gettop(L);
    SetBool(L, t, "armed", h.armed);
    SetNum(L, t, "picks", h.picks);
    SetNum(L, t, "sent", h.sent);
    SetStr(L, t, "lastSource", h.lastSource);
    SetStr(L, t, "lastReason", h.lastReason);
    SetNum(L, t, "lastId", h.lastId);
    SetNum(L, t, "lastSize", static_cast<double>(h.lastSize));
    SetStr(L, t, "lastSha256", h.lastSha256);
    if (!h.lastError.empty())
        SetStr(L, t, "lastError", h.lastError);
    return 1;
}

// OnlineSaveReceive(slot, msgType, data): the decoded SaveOffer / SaveChunk table.
int L_Receive(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (!slot)
        return PushFail(L, "invalid slot");
    const std::string type = StringAt(L, 2);
    if (lua_type(L, 3) != LUA_TTABLE)
        return PushFail(L, "data must be a table");
    Receiver &r = SlotReceiver(slot);
    double v = 0;
    if (type == "SaveOffer") {
        Offer o;
        o.id = NumField(L, 3, "id", v) ? static_cast<uint32_t>(v) : 0;
        o.size = NumField(L, 3, "size", v) && v >= 0 ? static_cast<uint64_t>(v) : 0;
        o.chunks = NumField(L, 3, "chunks", v) && v >= 0 ? static_cast<uint32_t>(v) : 0;
        o.chunkSize = NumField(L, 3, "chunkSize", v) && v >= 0 ? static_cast<uint32_t>(v) : 0;
        o.sha256 = StrField(L, 3, "sha256");
        o.source = StrField(L, 3, "source");
        lua_getfield(L, 3, "options");
        if (lua_type(L, -1) == LUA_TTABLE) {
            lua_getfield(L, -1, "EasyMode");
            if (lua_type(L, -1) == LUA_TBOOLEAN) {
                o.options.hasEasyMode = true;
                o.options.easyMode = lua_toboolean(L, -1) != 0;
            }
            lua_pop(L, 1);
        }
        lua_pop(L, 1);
        const std::string err = r.Begin(o);
        Logf("[save] guest: offer %u from the host: %s, %llu bytes in %u chunks, SHA-256 %s%s%s", o.id, o.source.c_str(),
             static_cast<unsigned long long>(o.size), o.chunks, o.sha256.c_str(), err.empty() ? "" : ": REFUSED ",
             err.c_str());
    } else if (type == "SaveChunk") {
        const uint32_t id = NumField(L, 3, "id", v) ? static_cast<uint32_t>(v) : 0;
        const uint32_t index = NumField(L, 3, "i", v) && v >= 0 ? static_cast<uint32_t>(v) : 0xffffffffu;
        lua_getfield(L, 3, "data");
        size_t len = 0;
        const char *data = lua_type(L, -1) == LUA_TSTRING ? lua_tolstring(L, -1, &len) : nullptr;
        const Receiver::State before = r.GetState();
        const std::string err = data ? r.AddChunk(id, index, reinterpret_cast<const uint8_t *>(data), len)
                                     : (before == Receiver::State::Receiving
                                            ? r.AddChunk(id, index, nullptr, 0)
                                            : std::string("chunk without data"));
        lua_pop(L, 1);
        if (!err.empty() && before == Receiver::State::Receiving)
            Logf("[save] guest: transfer %u FAILED at chunk %u: %s", id, index, err.c_str());
        else if (!err.empty())
            Logf("[save] guest: chunk %u of transfer %u ignored: %s", index, id, err.c_str());
        else if (r.GetState() == Receiver::State::Complete)
            Logf("[save] guest: transfer %u complete: %llu bytes, SHA-256 verified (%s)", id,
                 static_cast<unsigned long long>(r.Bytes().size()), r.CurrentOffer().sha256.c_str());
    } else {
        return PushFail(L, "not a save message: " + type);
    }
    return PushStatus(L, slot);
}

int L_Status(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (!slot)
        return PushFail(L, "invalid slot");
    return PushStatus(L, slot);
}

int L_Reset(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (slot)
        SlotReceiver(slot).Reset();
    return 0;
}

int L_GuestStore(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (!slot)
        return PushFail(L, "invalid slot");
    StoreInfo info;
    std::string error;
    if (!StoreGuestSave(slot, info, error))
        return PushFail(L, error);
    lua_createtable(L, 0, 6);
    const int t = lua_gettop(L);
    SetStr(L, t, "file", ToUtf8(info.saveFile));
    SetStr(L, t, "options", ToUtf8(info.optionsFile));
    SetStr(L, t, "base", info.baseProfile);
    SetNum(L, t, "size", static_cast<double>(info.size));
    SetStr(L, t, "sha256", info.sha256);
    return 1;
}

int L_GuestLoad(lua_State *L) {
    std::string error;
    if (!LoadGuestSave(error))
        return PushFail(L, error);
    lua_pushboolean(L, 1);
    return 1;
}

// OnlineDevLoadProfile(slot) -> true | false, err. DEV: only with autoslot.flag, slots 2..4.
int L_DevLoadProfile(lua_State *L) {
    std::string content, error;
    if (!ho::lua::ReadFlag("autoslot", content))
        return PushFail(L, "no autoslot.flag");
    if (!DevLoadProfile(static_cast<int>(lua_tonumber(L, 1)), error))
        return PushFail(L, error);
    lua_pushboolean(L, 1);
    return 1;
}

int L_GuestBegin(lua_State *) {
    BeginGuestMode();
    return 0;
}

int L_GuestEnd(lua_State *L) {
    EndGuestMode(lua_type(L, 1) == LUA_TSTRING ? StringAt(L, 1) : "session over");
    return 0;
}

int L_GuestLeftAck(lua_State *) {
    AckGuestLeft();
    return 0;
}

int L_GuestInfo(lua_State *L) {
    const GuestStats g = GetGuestStats();
    lua_createtable(L, 0, 8);
    const int t = lua_gettop(L);
    SetBool(L, t, "mode", g.mode);
    SetNum(L, t, "stores", g.stores);
    SetNum(L, t, "loads", g.loads);
    SetStr(L, t, "previousProfile", g.previousProfile);
    SetNum(L, t, "leftForOwnSave", g.leftForOwnSave);
    if (!g.leftWhy.empty())
        SetStr(L, t, "leftWhy", g.leftWhy);
    SetStr(L, t, "profile", GuestProfileName());
    SetStr(L, t, "folder", ToUtf8(GuestDir()));
    if (GetEngine().debugState)
        SetStr(L, t, "engine", GetEngine().debugState());
    if (!g.lastError.empty())
        SetStr(L, t, "lastError", g.lastError);
    return 1;
}


// ------------------------------------------------------------------ M2: the host's CurrentRun (save/RunTransfer.h)

// OnlineRunCapture(tbl) -> { id, size, skipped, ms, sha256 } | false, err
int L_RunCapture(lua_State *L) {
    run::CaptureInfo info;
    std::string error;
    if (!run::CaptureRun(L, 1, info, error))
        return PushFail(L, error);
    lua_createtable(L, 0, 5);
    const int t = lua_gettop(L);
    SetNum(L, t, "id", info.id);
    SetNum(L, t, "size", static_cast<double>(info.size));
    SetNum(L, t, "skipped", static_cast<double>(info.skipped));
    SetNum(L, t, "ms", info.encodeMs);
    SetStr(L, t, "sha256", info.sha256);
    return 1;
}

// OnlineRunSend(slot [, peer]) -> { id, size, messages, ms } | false, err
int L_RunSend(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (!slot)
        return PushFail(L, "invalid slot");
    const uint32_t peer = lua_type(L, 2) == LUA_TNUMBER ? static_cast<uint32_t>(lua_tonumber(L, 2)) : net::kAllPeers;
    run::SendStats st;
    std::string error;
    if (!run::SendCapturedRun(slot, peer, st, error))
        return PushFail(L, error);
    lua_createtable(L, 0, 4);
    const int t = lua_gettop(L);
    SetNum(L, t, "id", st.id);
    SetNum(L, t, "size", static_cast<double>(st.size));
    SetNum(L, t, "messages", static_cast<double>(st.messages));
    SetNum(L, t, "ms", st.sendMs);
    return 1;
}

int PushRunStatus(lua_State *L, int slot) {
    const Receiver &r = run::RunReceiver(slot);
    lua_createtable(L, 0, 8);
    const int t = lua_gettop(L);
    SetStr(L, t, "state", ToString(r.GetState()));
    SetNum(L, t, "percent", r.Percent());
    SetNum(L, t, "received", r.ChunksReceived());
    SetNum(L, t, "chunks", r.CurrentOffer().chunks);
    SetNum(L, t, "id", r.CurrentOffer().id);
    SetNum(L, t, "size", static_cast<double>(r.CurrentOffer().size));
    if (!r.Error().empty())
        SetStr(L, t, "error", r.Error());
    return 1;
}

// OnlineRunReceive(slot, msgType, data) -> status    guest: RunOffer / RunChunk
int L_RunReceive(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (!slot)
        return PushFail(L, "invalid slot");
    const std::string type = StringAt(L, 2);
    if (lua_type(L, 3) != LUA_TTABLE)
        return PushFail(L, "data must be a table");
    Receiver &r = run::RunReceiver(slot);
    double v = 0;
    if (type == "RunOffer") {
        Offer o;
        o.id = NumField(L, 3, "id", v) ? static_cast<uint32_t>(v) : 0;
        o.size = NumField(L, 3, "size", v) && v >= 0 ? static_cast<uint64_t>(v) : 0;
        o.chunks = NumField(L, 3, "chunks", v) && v >= 0 ? static_cast<uint32_t>(v) : 0;
        o.chunkSize = NumField(L, 3, "chunkSize", v) && v >= 0 ? static_cast<uint32_t>(v) : 0;
        o.sha256 = StrField(L, 3, "sha256");
        o.source = StrField(L, 3, "source");
        const std::string err = r.Begin(o);
        if (!err.empty())
            Logf("[room] guest: run offer %u (%llu bytes, %u chunks) REFUSED: %s", o.id,
                 static_cast<unsigned long long>(o.size), o.chunks, err.c_str());
    } else if (type == "RunChunk") {
        const uint32_t id = NumField(L, 3, "id", v) ? static_cast<uint32_t>(v) : 0;
        const uint32_t index = NumField(L, 3, "i", v) && v >= 0 ? static_cast<uint32_t>(v) : 0xffffffffu;
        lua_getfield(L, 3, "data");
        size_t len = 0;
        const char *data = lua_type(L, -1) == LUA_TSTRING ? lua_tolstring(L, -1, &len) : nullptr;
        const Receiver::State before = r.GetState();
        const std::string err = data ? r.AddChunk(id, index, reinterpret_cast<const uint8_t *>(data), len)
                                     : std::string("chunk without data");
        lua_pop(L, 1);
        if (!err.empty() && before == Receiver::State::Receiving)
            Logf("[room] guest: run transfer %u FAILED at chunk %u: %s", id, index, err.c_str());
    } else {
        return PushFail(L, "not a run message: " + type);
    }
    return PushRunStatus(L, slot);
}

// OnlineRunTake(slot) -> table, decodeMs | false, err   (the completed transfer; the receiver is reset)
int L_RunTake(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (!slot)
        return PushFail(L, "invalid slot");
    double ms = 0;
    std::string error;
    if (!run::TakeRun(L, slot, ms, error))
        return PushFail(L, error);
    lua_pushnumber(L, ms);
    return 2;
}

int L_RunStatus(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (!slot)
        return PushFail(L, "invalid slot");
    return PushRunStatus(L, slot);
}

int L_RunReset(lua_State *L) {
    const int slot = SlotArg(L, 1);
    if (slot)
        run::RunReceiver(slot).Reset();
    return 0;
}

} // namespace

void RegisterSaveFunctions(lua_State *L) {
    lua_register(L, "OnlineSaveSendFile", L_SendFile);
    lua_register(L, "OnlineSaveSendCurrent", L_SendCurrent);
    lua_register(L, "OnlineSaveHostArm", L_HostArm);
    lua_register(L, "OnlineSaveHostInfo", L_HostInfo);
    lua_register(L, "OnlineSaveReceive", L_Receive);
    lua_register(L, "OnlineSaveStatus", L_Status);
    lua_register(L, "OnlineSaveReset", L_Reset);
    lua_register(L, "OnlineGuestStore", L_GuestStore);
    lua_register(L, "OnlineGuestLoad", L_GuestLoad);
    lua_register(L, "OnlineDevLoadProfile", L_DevLoadProfile);
    lua_register(L, "OnlineGuestBegin", L_GuestBegin);
    lua_register(L, "OnlineGuestEnd", L_GuestEnd);
    lua_register(L, "OnlineGuestInfo", L_GuestInfo);
    lua_register(L, "OnlineGuestLeftAck", L_GuestLeftAck);
    lua_register(L, "OnlineRunCapture", L_RunCapture);
    lua_register(L, "OnlineRunSend", L_RunSend);
    lua_register(L, "OnlineRunReceive", L_RunReceive);
    lua_register(L, "OnlineRunTake", L_RunTake);
    lua_register(L, "OnlineRunStatus", L_RunStatus);
    lua_register(L, "OnlineRunReset", L_RunReset);
}

} // namespace ho::save
