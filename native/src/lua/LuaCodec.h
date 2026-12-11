// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Lua value <-> bytes, using a subset of MessagePack:
//   nil, false/true, integers (fixint, uint8..64, int8..64), float64 (float32 on
//   decode), str (fix/8/16/32; bin8/16/32 decode to strings), array and map
//   (fix/16/32).
// Lua 5.2 numbers are doubles: integral values in int64 range are written as
// msgpack ints, everything else as float64. A table is written as an array if
// its keys are exactly 1..n (n >= 1), otherwise as a map; the empty table is an
// empty map. Functions, userdata, threads and cyclic tables are rejected.
//
// Lua-runtime note (see docs/M0-results.md): the game links Lua statically into
// EngineWin64s*.dll while mods call the separate lua52.dll. Every table this
// codec creates therefore gets a real (non-dummy) hash part, so game code that
// later adds keys never sees lua52.dll's private `dummynode`. The codec never
// raises Lua errors (no longjmp across the two runtimes); it reports failures
// through the return value.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

struct lua_State;

namespace ho::codec {

constexpr int kMaxDepth = 32;
constexpr size_t kMaxEncodedSize = 1u << 20; // 1 MiB per value

// Appends the encoding of the value at stack index `idx` to `out`.
bool Encode(lua_State *L, int idx, std::vector<uint8_t> &out, std::string &error);

// Decodes one value starting at data[pos], pushes it, advances pos.
// On failure nothing is left on the stack.
bool Decode(lua_State *L, const uint8_t *data, size_t size, size_t &pos, std::string &error);

} // namespace ho::codec
