// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Reads the two things the host's relay needs from a session message without
// a Lua state (DESIGN.md 6.1 decision 12): the message type and the top-level
// "p" (player id) field. Wire format of every Lua message (lua/LuaBindings.cpp
// OnlineSend): msgpack(msgType) .. msgpack(payload map).
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace ho::net {

struct MsgInfo {
    std::string type;  // empty if the type is not a string
    bool hasP = false; // payload is a map with an integer "p"
    int64_t p = 0;
};

// false if the bytes are not a well-formed msgType + payload pair.
bool PeekNetMessage(const uint8_t *data, size_t size, MsgInfo &out);

// Message types the host forwards between guests: hero messages ("Hero*", e.g.
// HeroSnap, HeroEvent) and "Loadout". Session/save messages are never relayed.
bool IsRelayedType(const std::string &type);

// msgpack("Bye") .. msgpack({p = playerId, reason = reason})
std::vector<uint8_t> EncodeBye(int playerId, const std::string &reason);

} // namespace ho::net
