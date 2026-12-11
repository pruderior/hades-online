// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "net/MsgPeek.h"

namespace ho::net {

namespace {

constexpr int kMaxDepth = 32;

struct Reader {
    const uint8_t *d;
    size_t n;
    size_t pos = 0;

    bool Has(size_t k) const { return pos <= n && n - pos >= k; }
    uint64_t BE(int bytes) {
        uint64_t v = 0;
        for (int i = 0; i < bytes; ++i)
            v = (v << 8) | d[pos++];
        return v;
    }
    bool Skip(size_t k) {
        if (!Has(k))
            return false;
        pos += k;
        return true;
    }
};

bool ReadLen(Reader &r, int bytes, uint64_t &len) {
    if (!r.Has(static_cast<size_t>(bytes)))
        return false;
    len = r.BE(bytes);
    return true;
}

// Reads a string at the current position (false if it is not a string).
bool ReadStr(Reader &r, std::string &out) {
    if (!r.Has(1))
        return false;
    const uint8_t t = r.d[r.pos];
    uint64_t len = 0;
    if ((t & 0xe0) == 0xa0) {
        ++r.pos;
        len = t & 0x1f;
    } else if (t == 0xd9 || t == 0xda || t == 0xdb) {
        ++r.pos;
        if (!ReadLen(r, t == 0xd9 ? 1 : t == 0xda ? 2 : 4, len))
            return false;
    } else {
        return false;
    }
    if (!r.Has(static_cast<size_t>(len)))
        return false;
    out.assign(reinterpret_cast<const char *>(r.d + r.pos), static_cast<size_t>(len));
    r.pos += static_cast<size_t>(len);
    return true;
}

// Reads an integer at the current position (false if it is not an integer).
bool ReadInt(Reader &r, int64_t &v) {
    if (!r.Has(1))
        return false;
    const uint8_t t = r.d[r.pos];
    if (t <= 0x7f) {
        ++r.pos;
        v = t;
        return true;
    }
    if (t >= 0xe0) {
        ++r.pos;
        v = static_cast<int8_t>(t);
        return true;
    }
    int bytes = 0;
    bool sign = false;
    switch (t) {
    case 0xcc: bytes = 1; break;
    case 0xcd: bytes = 2; break;
    case 0xce: bytes = 4; break;
    case 0xcf: bytes = 8; break;
    case 0xd0: bytes = 1; sign = true; break;
    case 0xd1: bytes = 2; sign = true; break;
    case 0xd2: bytes = 4; sign = true; break;
    case 0xd3: bytes = 8; sign = true; break;
    default: return false;
    }
    ++r.pos;
    if (!r.Has(static_cast<size_t>(bytes)))
        return false;
    const uint64_t u = r.BE(bytes);
    if (sign) {
        const int shift = 64 - bytes * 8;
        v = shift ? (static_cast<int64_t>(u << shift) >> shift) : static_cast<int64_t>(u);
    } else {
        v = static_cast<int64_t>(u);
    }
    return true;
}

bool SkipValue(Reader &r, int depth) {
    if (depth > kMaxDepth || !r.Has(1))
        return false;
    const uint8_t t = r.d[r.pos++];
    uint64_t len = 0;
    if (t <= 0x7f || t >= 0xe0 || t == 0xc0 || t == 0xc2 || t == 0xc3)
        return true;
    if ((t & 0xe0) == 0xa0)
        return r.Skip(t & 0x1f);
    if ((t & 0xf0) == 0x90) {
        for (unsigned i = 0; i < (t & 0x0fu); ++i)
            if (!SkipValue(r, depth + 1))
                return false;
        return true;
    }
    if ((t & 0xf0) == 0x80) {
        for (unsigned i = 0; i < 2u * (t & 0x0fu); ++i)
            if (!SkipValue(r, depth + 1))
                return false;
        return true;
    }
    switch (t) {
    case 0xcc: case 0xd0: return r.Skip(1);
    case 0xcd: case 0xd1: return r.Skip(2);
    case 0xce: case 0xd2: case 0xca: return r.Skip(4);
    case 0xcf: case 0xd3: case 0xcb: return r.Skip(8);
    case 0xd9: case 0xc4: return ReadLen(r, 1, len) && r.Skip(static_cast<size_t>(len));
    case 0xda: case 0xc5: return ReadLen(r, 2, len) && r.Skip(static_cast<size_t>(len));
    case 0xdb: case 0xc6: return ReadLen(r, 4, len) && r.Skip(static_cast<size_t>(len));
    case 0xdc: case 0xdd:
        if (!ReadLen(r, t == 0xdc ? 2 : 4, len))
            return false;
        for (uint64_t i = 0; i < len; ++i)
            if (!SkipValue(r, depth + 1))
                return false;
        return true;
    case 0xde: case 0xdf:
        if (!ReadLen(r, t == 0xde ? 2 : 4, len))
            return false;
        for (uint64_t i = 0; i < 2 * len; ++i)
            if (!SkipValue(r, depth + 1))
                return false;
        return true;
    default: return false; // ext types and 0xc1 are never produced by our codec
    }
}

} // namespace

bool PeekNetMessage(const uint8_t *data, size_t size, MsgInfo &out) {
    out = MsgInfo{};
    if (!data || size == 0)
        return false;
    Reader r{data, size};
    const size_t typeStart = r.pos;
    if (!ReadStr(r, out.type)) {
        r.pos = typeStart;
        out.type.clear();
        if (!SkipValue(r, 0))
            return false;
    }
    if (r.pos == size)
        return true; // no payload
    const uint8_t t = r.d[r.pos];
    uint64_t pairs = 0;
    if ((t & 0xf0) == 0x80) {
        ++r.pos;
        pairs = t & 0x0f;
    } else if (t == 0xde || t == 0xdf) {
        ++r.pos;
        if (!ReadLen(r, t == 0xde ? 2 : 4, pairs))
            return false;
    } else {
        return SkipValue(r, 0) && r.pos == size; // payload is not a map: no "p"
    }
    for (uint64_t i = 0; i < pairs; ++i) {
        std::string key;
        const size_t keyStart = r.pos;
        const bool isStr = ReadStr(r, key);
        if (!isStr) {
            r.pos = keyStart;
            if (!SkipValue(r, 1))
                return false;
        }
        if (isStr && key == "p") {
            const size_t valStart = r.pos;
            int64_t v = 0;
            if (ReadInt(r, v)) {
                out.hasP = true;
                out.p = v;
                continue;
            }
            r.pos = valStart;
        }
        if (!SkipValue(r, 1))
            return false;
    }
    return r.pos == size;
}

bool IsRelayedType(const std::string &type) {
    return type == "Loadout" || (type.size() > 4 && type.compare(0, 4, "Hero") == 0);
}

std::vector<uint8_t> EncodeBye(int playerId, const std::string &reason) {
    std::vector<uint8_t> out;
    auto str = [&](const std::string &s) {
        const size_t n = s.size() < 255 ? s.size() : 255;
        if (n < 32) {
            out.push_back(static_cast<uint8_t>(0xa0 | n));
        } else {
            out.push_back(0xd9);
            out.push_back(static_cast<uint8_t>(n));
        }
        out.insert(out.end(), s.begin(), s.begin() + static_cast<std::ptrdiff_t>(n));
    };
    str("Bye");
    out.push_back(0x82);
    str("p");
    out.push_back(static_cast<uint8_t>(playerId & 0x7f));
    str("reason");
    str(reason);
    return out;
}

} // namespace ho::net
