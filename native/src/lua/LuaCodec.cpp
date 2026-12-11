// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "lua/LuaCodec.h"

#include "lua/LuaApi.h"

#include <cmath>
#include <cstring>

namespace ho::codec {

namespace {

// Encode/Decode options of the current call (nullptr = the defaults of LuaCodec.h).
thread_local const Options *tOpt = nullptr;
thread_local size_t tSkipped = 0;
int MaxDepth() { return tOpt ? tOpt->maxDepth : kMaxDepth; }
size_t MaxSize() { return tOpt ? tOpt->maxEncodedSize : kMaxEncodedSize; }
bool Lenient() { return tOpt && tOpt->skipUnsupported; }
bool EncodableValue(int type) {
    return type == LUA_TNIL || type == LUA_TBOOLEAN || type == LUA_TNUMBER || type == LUA_TSTRING || type == LUA_TTABLE;
}
bool EncodableKey(int type) { return type == LUA_TSTRING || type == LUA_TNUMBER || type == LUA_TBOOLEAN; }

// ----------------------------------------------------------------- encoding

void PutBE(std::vector<uint8_t> &out, uint64_t v, int bytes) {
    for (int i = bytes - 1; i >= 0; --i)
        out.push_back(static_cast<uint8_t>(v >> (8 * i)));
}

void PutInt(std::vector<uint8_t> &out, int64_t v) {
    if (v >= 0) {
        const uint64_t u = static_cast<uint64_t>(v);
        if (u <= 0x7f) {
            out.push_back(static_cast<uint8_t>(u));
        } else if (u <= 0xff) {
            out.push_back(0xcc);
            PutBE(out, u, 1);
        } else if (u <= 0xffff) {
            out.push_back(0xcd);
            PutBE(out, u, 2);
        } else if (u <= 0xffffffffull) {
            out.push_back(0xce);
            PutBE(out, u, 4);
        } else {
            out.push_back(0xcf);
            PutBE(out, u, 8);
        }
    } else {
        if (v >= -32) {
            out.push_back(static_cast<uint8_t>(0xe0 | (v & 0x1f)));
        } else if (v >= INT8_MIN) {
            out.push_back(0xd0);
            PutBE(out, static_cast<uint64_t>(v), 1);
        } else if (v >= INT16_MIN) {
            out.push_back(0xd1);
            PutBE(out, static_cast<uint64_t>(v), 2);
        } else if (v >= INT32_MIN) {
            out.push_back(0xd2);
            PutBE(out, static_cast<uint64_t>(v), 4);
        } else {
            out.push_back(0xd3);
            PutBE(out, static_cast<uint64_t>(v), 8);
        }
    }
}

void PutNumber(std::vector<uint8_t> &out, double d) {
    // -2^63 <= d < 2^63, integral, and not negative zero
    if (std::isfinite(d) && d == std::floor(d) && d >= -9223372036854775808.0 && d < 9223372036854775808.0 &&
        !(d == 0.0 && std::signbit(d))) {
        PutInt(out, static_cast<int64_t>(d));
        return;
    }
    uint64_t bits;
    static_assert(sizeof(bits) == sizeof(d));
    std::memcpy(&bits, &d, sizeof(d));
    out.push_back(0xcb);
    PutBE(out, bits, 8);
}

void PutContainerHeader(std::vector<uint8_t> &out, size_t n, uint8_t fixBase, uint8_t fixMax, uint8_t tag16,
                        uint8_t tag32) {
    if (n <= fixMax) {
        out.push_back(static_cast<uint8_t>(fixBase | n));
    } else if (n <= 0xffff) {
        out.push_back(tag16);
        PutBE(out, n, 2);
    } else {
        out.push_back(tag32);
        PutBE(out, n, 4);
    }
}

void PutString(std::vector<uint8_t> &out, const char *s, size_t len) {
    if (len < 32) {
        out.push_back(static_cast<uint8_t>(0xa0 | len));
    } else if (len <= 0xff) {
        out.push_back(0xd9);
        PutBE(out, len, 1);
    } else if (len <= 0xffff) {
        out.push_back(0xda);
        PutBE(out, len, 2);
    } else {
        out.push_back(0xdb);
        PutBE(out, len, 4);
    }
    out.insert(out.end(), reinterpret_cast<const uint8_t *>(s), reinterpret_cast<const uint8_t *>(s) + len);
}

bool EncodeAt(lua_State *L, int idx, std::vector<uint8_t> &out, std::string &error, int depth, bool isKey);

// Lenient mode: a pair is kept if its key and value can be encoded and (at the
// top level) the key is not excluded.
bool KeepPair(lua_State *L, int keyIdx, int valIdx, int depth) {
    if (!Lenient())
        return true;
    if (!EncodableKey(lua_type(L, keyIdx)) || !EncodableValue(lua_type(L, valIdx)))
        return false;
    if (depth == 0 && tOpt->skipTopKey && lua_type(L, keyIdx) == LUA_TSTRING) {
        size_t len = 0;
        const char *k = lua_tolstring(L, keyIdx, &len);
        if (tOpt->skipTopKey(std::string(k, len)))
            return false;
    }
    return true;
}

// Returns n > 0 if the table at idx has exactly the keys 1..n, 0 otherwise.
// pairCount: the pairs that will be written (lenient mode: without skipped ones).
size_t ArrayLength(lua_State *L, int idx, size_t &pairCount, int depth) {
    const size_t n = lua_rawlen(L, idx);
    bool sequential = true;
    size_t all = 0;
    pairCount = 0;
    lua_pushnil(L);
    while (lua_next(L, idx) != 0) {
        ++all;
        const int top = lua_gettop(L);
        if (KeepPair(L, top - 1, top, depth))
            ++pairCount;
        else
            sequential = false;
        if (sequential) {
            if (lua_type(L, -2) != LUA_TNUMBER) {
                sequential = false;
            } else {
                const double k = lua_tonumber(L, -2);
                if (!(k >= 1 && k <= static_cast<double>(n) && k == std::floor(k)))
                    sequential = false;
            }
        }
        lua_pop(L, 1);
    }
    if (Lenient())
        tSkipped += all - pairCount;
    return (sequential && n > 0 && pairCount == n) ? n : 0;
}

bool EncodeTable(lua_State *L, int idx, std::vector<uint8_t> &out, std::string &error, int depth) {
    if (depth >= MaxDepth()) {
        error = "table nesting deeper than " + std::to_string(MaxDepth()) + " (cyclic table?)";
        return false;
    }
    if (!lua_checkstack(L, 4)) {
        error = "Lua stack overflow while encoding";
        return false;
    }

    size_t pairCount = 0;
    const size_t n = ArrayLength(L, idx, pairCount, depth);
    if (n > 0) {
        PutContainerHeader(out, n, 0x90, 15, 0xdc, 0xdd);
        for (size_t i = 1; i <= n; ++i) {
            lua_rawgeti(L, idx, static_cast<int>(i));
            const bool ok = EncodeAt(L, lua_gettop(L), out, error, depth + 1, false);
            lua_pop(L, 1);
            if (!ok)
                return false;
        }
        return true;
    }

    PutContainerHeader(out, pairCount, 0x80, 15, 0xde, 0xdf);
    lua_pushnil(L);
    while (lua_next(L, idx) != 0) {
        const int top = lua_gettop(L);
        if (!KeepPair(L, top - 1, top, depth)) {
            lua_pop(L, 1);
            continue;
        }
        if (!EncodeAt(L, top - 1, out, error, depth + 1, true) || !EncodeAt(L, top, out, error, depth + 1, false)) {
            lua_pop(L, 2);
            return false;
        }
        lua_pop(L, 1);
    }
    return true;
}
bool EncodeAt(lua_State *L, int idx, std::vector<uint8_t> &out, std::string &error, int depth, bool isKey) {
    if (out.size() > MaxSize()) {
        error = "encoded value larger than " + std::to_string(MaxSize()) + " bytes";
        return false;
    }
    const int type = lua_type(L, idx);
    if (isKey && type != LUA_TSTRING && type != LUA_TNUMBER && type != LUA_TBOOLEAN) {
        error = std::string("unsupported table key type '") + lua_typename(L, type) + "'";
        return false;
    }
    switch (type) {
    case LUA_TNIL:
        out.push_back(0xc0);
        return true;
    case LUA_TBOOLEAN:
        out.push_back(lua_toboolean(L, idx) ? 0xc3 : 0xc2);
        return true;
    case LUA_TNUMBER:
        PutNumber(out, lua_tonumber(L, idx));
        return true;
    case LUA_TSTRING: {
        size_t len = 0;
        const char *s = lua_tolstring(L, idx, &len); // already a string: no conversion
        PutString(out, s, len);
        return true;
    }
    case LUA_TTABLE:
        return EncodeTable(L, lua_absindex(L, idx), out, error, depth);
    default:
        error = std::string("unsupported value type '") + lua_typename(L, type) + "'";
        return false;
    }
}

// ----------------------------------------------------------------- decoding

struct Reader {
    const uint8_t *data;
    size_t size;
    size_t &pos;

    bool Need(size_t n) const { return size - pos >= n && pos <= size; }
    uint64_t BE(int bytes) {
        uint64_t v = 0;
        for (int i = 0; i < bytes; ++i)
            v = (v << 8) | data[pos++];
        return v;
    }
};

bool DecodeAt(lua_State *L, Reader &r, std::string &error, int depth);

bool DecodeString(lua_State *L, Reader &r, size_t len, std::string &error) {
    if (!r.Need(len)) {
        error = "truncated string";
        return false;
    }
    lua_pushlstring(L, reinterpret_cast<const char *>(r.data + r.pos), len);
    r.pos += len;
    return true;
}

bool DecodeArray(lua_State *L, Reader &r, size_t n, std::string &error, int depth) {
    if (depth >= MaxDepth()) {
        error = "nesting too deep";
        return false;
    }
    if (n > r.size - r.pos) { // every element needs at least one byte
        error = "array length exceeds input";
        return false;
    }
    if (!lua_checkstack(L, 4)) {
        error = "Lua stack overflow while decoding";
        return false;
    }
    lua_createtable(L, static_cast<int>(n), 1); // never a dummy hash part, see header
    const int t = lua_gettop(L);
    for (size_t i = 1; i <= n; ++i) {
        if (!DecodeAt(L, r, error, depth + 1)) {
            lua_settop(L, t - 1);
            return false;
        }
        if (lua_isnil(L, -1)) {
            lua_pop(L, 1); // nil holes are simply absent
            continue;
        }
        lua_rawseti(L, t, static_cast<int>(i));
    }
    return true;
}

bool DecodeMap(lua_State *L, Reader &r, size_t n, std::string &error, int depth) {
    if (depth >= MaxDepth()) {
        error = "nesting too deep";
        return false;
    }
    if (n > (r.size - r.pos) / 2) {
        error = "map length exceeds input";
        return false;
    }
    if (!lua_checkstack(L, 4)) {
        error = "Lua stack overflow while decoding";
        return false;
    }
    lua_createtable(L, 0, n > 0 ? static_cast<int>(n) : 1);
    const int t = lua_gettop(L);
    for (size_t i = 0; i < n; ++i) {
        if (!DecodeAt(L, r, error, depth + 1)) {
            lua_settop(L, t - 1);
            return false;
        }
        const int kt = lua_type(L, -1);
        if (kt == LUA_TNIL || (kt == LUA_TNUMBER && std::isnan(lua_tonumber(L, -1)))) {
            error = "nil or NaN map key";
            lua_settop(L, t - 1);
            return false;
        }
        if (kt != LUA_TSTRING && kt != LUA_TNUMBER && kt != LUA_TBOOLEAN) {
            error = "unsupported map key type";
            lua_settop(L, t - 1);
            return false;
        }
        if (!DecodeAt(L, r, error, depth + 1)) {
            lua_settop(L, t - 1);
            return false;
        }
        lua_rawset(L, t);
    }
    return true;
}

bool DecodeAt(lua_State *L, Reader &r, std::string &error, int depth) {
    if (!r.Need(1)) {
        error = "truncated input";
        return false;
    }
    const uint8_t tag = r.data[r.pos++];

    if (tag <= 0x7f) {
        lua_pushnumber(L, tag);
        return true;
    }
    if (tag >= 0xe0) {
        lua_pushnumber(L, static_cast<int8_t>(tag));
        return true;
    }
    if ((tag & 0xf0) == 0x80)
        return DecodeMap(L, r, tag & 0x0f, error, depth);
    if ((tag & 0xf0) == 0x90)
        return DecodeArray(L, r, tag & 0x0f, error, depth);
    if ((tag & 0xe0) == 0xa0)
        return DecodeString(L, r, tag & 0x1f, error);

    static constexpr int kWidth[] = {1, 2, 4, 8};
    switch (tag) {
    case 0xc0: lua_pushnil(L); return true;
    case 0xc2: lua_pushboolean(L, 0); return true;
    case 0xc3: lua_pushboolean(L, 1); return true;
    case 0xc4: case 0xc5: case 0xc6:   // bin 8/16/32
    case 0xd9: case 0xda: case 0xdb: { // str 8/16/32
        const int w = (tag >= 0xd9) ? kWidth[tag - 0xd9] : kWidth[tag - 0xc4];
        if (!r.Need(w)) break;
        return DecodeString(L, r, static_cast<size_t>(r.BE(w)), error);
    }
    case 0xca: { // float32
        if (!r.Need(4)) break;
        const uint32_t bits = static_cast<uint32_t>(r.BE(4));
        float f;
        std::memcpy(&f, &bits, 4);
        lua_pushnumber(L, f);
        return true;
    }
    case 0xcb: { // float64
        if (!r.Need(8)) break;
        const uint64_t bits = r.BE(8);
        double d;
        std::memcpy(&d, &bits, 8);
        lua_pushnumber(L, d);
        return true;
    }
    case 0xcc: case 0xcd: case 0xce: case 0xcf: { // uint 8..64
        const int w = kWidth[tag - 0xcc];
        if (!r.Need(w)) break;
        lua_pushnumber(L, static_cast<double>(r.BE(w)));
        return true;
    }
    case 0xd0: case 0xd1: case 0xd2: case 0xd3: { // int 8..64
        const int w = kWidth[tag - 0xd0];
        if (!r.Need(w)) break;
        uint64_t u = r.BE(w);
        if (w < 8 && (u >> (8 * w - 1)) & 1) // sign-extend
            u |= ~0ull << (8 * w);
        lua_pushnumber(L, static_cast<double>(static_cast<int64_t>(u)));
        return true;
    }
    case 0xdc: case 0xdd: { // array 16/32
        const int w = tag == 0xdc ? 2 : 4;
        if (!r.Need(w)) break;
        return DecodeArray(L, r, static_cast<size_t>(r.BE(w)), error, depth);
    }
    case 0xde: case 0xdf: { // map 16/32
        const int w = tag == 0xde ? 2 : 4;
        if (!r.Need(w)) break;
        return DecodeMap(L, r, static_cast<size_t>(r.BE(w)), error, depth);
    }
    default: {
        char buf[64];
        snprintf(buf, sizeof(buf), "unsupported msgpack tag 0x%02x", tag);
        error = buf;
        return false;
    }
    }
    error = "truncated input";
    return false;
}

} // namespace

bool Encode(lua_State *L, int idx, std::vector<uint8_t> &out, std::string &error) {
    const int top = lua_gettop(L);
    const bool ok = EncodeAt(L, lua_absindex(L, idx), out, error, 0, false);
    lua_settop(L, top);
    return ok;
}

bool Decode(lua_State *L, const uint8_t *data, size_t size, size_t &pos, std::string &error) {
    const int top = lua_gettop(L);
    if (!lua_checkstack(L, 4)) {
        error = "Lua stack overflow while decoding";
        return false;
    }
    Reader r{data, size, pos};
    if (!DecodeAt(L, r, error, 0)) {
        lua_settop(L, top);
        return false;
    }
    return true;
}

} // namespace ho::codec

namespace ho::codec {

bool EncodeWith(lua_State *L, int idx, std::vector<uint8_t> &out, std::string &error, const Options &options,
                size_t *skipped) {
    const Options *saved = tOpt;
    tOpt = &options;
    tSkipped = 0;
    const bool ok = Encode(L, idx, out, error);
    if (skipped)
        *skipped = tSkipped;
    tOpt = saved;
    return ok;
}

bool DecodeWith(lua_State *L, const uint8_t *data, size_t size, size_t &pos, std::string &error,
                const Options &options) {
    const Options *saved = tOpt;
    tOpt = &options;
    const bool ok = Decode(L, data, size, pos, error);
    tOpt = saved;
    return ok;
}

} // namespace ho::codec
