// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "save/SaveTransfer.h"

#include <algorithm>
#include <cstring>

namespace ho::save {

// ------------------------------------------------------------------ SHA-256
// FIPS 180-4, straightforward implementation (no dependency, same result in the
// game and in net_selftest).
namespace {

constexpr uint32_t kK[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};

inline uint32_t Rotr(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }

void Block(uint32_t h[8], const uint8_t *p) {
    uint32_t w[64];
    for (int i = 0; i < 16; ++i)
        w[i] = (uint32_t(p[4 * i]) << 24) | (uint32_t(p[4 * i + 1]) << 16) | (uint32_t(p[4 * i + 2]) << 8) |
               uint32_t(p[4 * i + 3]);
    for (int i = 16; i < 64; ++i) {
        const uint32_t s0 = Rotr(w[i - 15], 7) ^ Rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
        const uint32_t s1 = Rotr(w[i - 2], 17) ^ Rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
    for (int i = 0; i < 64; ++i) {
        const uint32_t S1 = Rotr(e, 6) ^ Rotr(e, 11) ^ Rotr(e, 25);
        const uint32_t ch = (e & f) ^ (~e & g);
        const uint32_t t1 = hh + S1 + ch + kK[i] + w[i];
        const uint32_t S0 = Rotr(a, 2) ^ Rotr(a, 13) ^ Rotr(a, 22);
        const uint32_t mj = (a & b) ^ (a & c) ^ (b & c);
        const uint32_t t2 = S0 + mj;
        hh = g;
        g = f;
        f = e;
        e = d + t1;
        d = c;
        c = b;
        b = a;
        a = t1 + t2;
    }
    h[0] += a, h[1] += b, h[2] += c, h[3] += d, h[4] += e, h[5] += f, h[6] += g, h[7] += hh;
}

// ------------------------------------------------------------------ msgpack writer
void PutBE(std::vector<uint8_t> &out, uint64_t v, int bytes) {
    for (int i = bytes - 1; i >= 0; --i)
        out.push_back(static_cast<uint8_t>(v >> (8 * i)));
}

void PutUInt(std::vector<uint8_t> &out, uint64_t u) {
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
}

void PutStr(std::vector<uint8_t> &out, const std::string &s) {
    const size_t n = s.size();
    if (n < 32) {
        out.push_back(static_cast<uint8_t>(0xa0 | n));
    } else if (n <= 0xff) {
        out.push_back(0xd9);
        PutBE(out, n, 1);
    } else {
        out.push_back(0xda);
        PutBE(out, n, 2);
    }
    out.insert(out.end(), s.begin(), s.end());
}

void PutBin(std::vector<uint8_t> &out, const uint8_t *data, size_t n) {
    if (n <= 0xff) {
        out.push_back(0xc4);
        PutBE(out, n, 1);
    } else if (n <= 0xffff) {
        out.push_back(0xc5);
        PutBE(out, n, 2);
    } else {
        out.push_back(0xc6);
        PutBE(out, n, 4);
    }
    if (n)
        out.insert(out.end(), data, data + n);
}

void PutMap(std::vector<uint8_t> &out, size_t n) { out.push_back(static_cast<uint8_t>(0x80 | n)); } // n <= 15

bool IsHex64(const std::string &s) {
    if (s.size() != 64)
        return false;
    for (char c : s)
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')))
            return false;
    return true;
}

} // namespace

std::string Sha256Hex(const uint8_t *data, size_t size) {
    uint32_t h[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
    size_t i = 0;
    for (; i + 64 <= size; i += 64)
        Block(h, data + i);
    uint8_t tail[128]{};
    const size_t rest = size - i;
    if (rest)
        std::memcpy(tail, data + i, rest);
    tail[rest] = 0x80;
    const size_t tailLen = rest + 1 + 8 <= 64 ? 64 : 128;
    const uint64_t bits = static_cast<uint64_t>(size) * 8;
    for (int b = 0; b < 8; ++b)
        tail[tailLen - 1 - b] = static_cast<uint8_t>(bits >> (8 * b));
    Block(h, tail);
    if (tailLen == 128)
        Block(h, tail + 64);
    static const char *hex = "0123456789abcdef";
    std::string out;
    out.reserve(64);
    for (uint32_t v : h)
        for (int s = 28; s >= 0; s -= 4)
            out.push_back(hex[(v >> s) & 0xf]);
    return out;
}

Offer MakeOffer(uint32_t id, const std::vector<uint8_t> &bytes, const std::string &source, const Options &options,
                size_t chunkSize) {
    Offer o;
    o.id = id;
    o.size = bytes.size();
    o.sha256 = Sha256Hex(bytes.data(), bytes.size());
    o.chunkSize = static_cast<uint32_t>(chunkSize);
    o.chunks = chunkSize ? static_cast<uint32_t>((bytes.size() + chunkSize - 1) / chunkSize) : 0;
    o.source = source;
    o.options = options;
    return o;
}

std::string ValidateOffer(const Offer &o) {
    if (o.size == 0)
        return "the save is empty";
    if (o.size > kMaxSaveSize)
        return "the save is larger than " + std::to_string(kMaxSaveSize / (1024 * 1024)) + " MiB";
    if (o.chunkSize == 0 || o.chunkSize > kMaxChunkSize)
        return "bad chunk size " + std::to_string(o.chunkSize);
    const uint64_t expect = (o.size + o.chunkSize - 1) / o.chunkSize;
    if (o.chunks != expect)
        return "chunk count " + std::to_string(o.chunks) + " does not match size " + std::to_string(o.size);
    if (!IsHex64(o.sha256))
        return "bad SHA-256 '" + o.sha256 + "'";
    return {};
}

std::vector<uint8_t> EncodeOfferMessage(const Offer &o, int playerId, const char *msgType) {
    std::vector<uint8_t> out;
    PutStr(out, msgType);
    PutMap(out, 8);
    PutStr(out, "p");
    PutUInt(out, static_cast<uint64_t>(playerId));
    PutStr(out, "id");
    PutUInt(out, o.id);
    PutStr(out, "size");
    PutUInt(out, o.size);
    PutStr(out, "sha256");
    PutStr(out, o.sha256);
    PutStr(out, "chunks");
    PutUInt(out, o.chunks);
    PutStr(out, "chunkSize");
    PutUInt(out, o.chunkSize);
    PutStr(out, "source");
    PutStr(out, o.source);
    PutStr(out, "options");
    if (o.options.hasEasyMode) {
        PutMap(out, 1);
        PutStr(out, "EasyMode");
        out.push_back(o.options.easyMode ? 0xc3 : 0xc2);
    } else {
        PutMap(out, 0);
    }
    return out;
}

std::vector<uint8_t> EncodeChunkMessage(uint32_t id, uint32_t index, const uint8_t *data, size_t size, int playerId,
                                        const char *msgType) {
    std::vector<uint8_t> out;
    out.reserve(size + 48);
    PutStr(out, msgType);
    PutMap(out, 4);
    PutStr(out, "p");
    PutUInt(out, static_cast<uint64_t>(playerId));
    PutStr(out, "id");
    PutUInt(out, id);
    PutStr(out, "i");
    PutUInt(out, index);
    PutStr(out, "data");
    PutBin(out, data, size);
    return out;
}

std::vector<uint8_t> EncodeByeMessage(int playerId, const std::string &reason) {
    std::vector<uint8_t> out;
    PutStr(out, "Bye");
    PutMap(out, 2);
    PutStr(out, "p");
    PutUInt(out, static_cast<uint64_t>(playerId));
    PutStr(out, "reason");
    PutStr(out, reason);
    return out;
}

std::vector<std::vector<uint8_t>> EncodeTransfer(const Offer &offer, const std::vector<uint8_t> &bytes, int playerId,
                                                 const char *offerType, const char *chunkType) {
    std::vector<std::vector<uint8_t>> out;
    out.push_back(EncodeOfferMessage(offer, playerId, offerType));
    for (uint32_t i = 0; i < offer.chunks; ++i) {
        const size_t at = static_cast<size_t>(i) * offer.chunkSize;
        const size_t n = std::min<size_t>(offer.chunkSize, bytes.size() - at);
        out.push_back(EncodeChunkMessage(offer.id, i, bytes.data() + at, n, playerId, chunkType));
    }
    return out;
}

// ------------------------------------------------------------------ receiver

std::string Receiver::Fail(const std::string &why) {
    m_state = State::Failed;
    m_error = why;
    m_bytes.clear();
    m_bytes.shrink_to_fit();
    return why;
}

void Receiver::Reset() {
    m_state = State::Idle;
    m_offer = Offer{};
    m_bytes.clear();
    m_bytes.shrink_to_fit();
    m_next = 0;
    m_error.clear();
}

std::string Receiver::Begin(const Offer &offer) {
    Reset();
    m_offer = offer;
    const std::string why = ValidateOffer(offer);
    if (!why.empty())
        return Fail("offer refused: " + why);
    m_bytes.reserve(static_cast<size_t>(offer.size));
    m_state = State::Receiving;
    return {};
}

std::string Receiver::AddChunk(uint32_t id, uint32_t index, const uint8_t *data, size_t size) {
    if (m_state != State::Receiving)
        return "no transfer in progress (chunk " + std::to_string(index) + " of transfer " + std::to_string(id) + ")";
    if (id != m_offer.id)
        return Fail("chunk of transfer " + std::to_string(id) + " while receiving transfer " + std::to_string(m_offer.id));
    if (index != m_next)
        return Fail("chunk " + std::to_string(index) + " arrived, expected chunk " + std::to_string(m_next));
    const uint64_t at = static_cast<uint64_t>(index) * m_offer.chunkSize;
    const uint64_t expect = std::min<uint64_t>(m_offer.chunkSize, m_offer.size - at);
    if (size != expect)
        return Fail("chunk " + std::to_string(index) + " has " + std::to_string(size) + " bytes, expected " +
                    std::to_string(expect));
    m_bytes.insert(m_bytes.end(), data, data + size);
    ++m_next;
    if (m_next < m_offer.chunks)
        return {};
    if (m_bytes.size() != m_offer.size)
        return Fail("received " + std::to_string(m_bytes.size()) + " bytes, offer said " + std::to_string(m_offer.size));
    const std::string sha = Sha256Hex(m_bytes.data(), m_bytes.size());
    if (sha != m_offer.sha256)
        return Fail("SHA-256 mismatch: received " + sha + ", offer said " + m_offer.sha256);
    m_state = State::Complete;
    return {};
}

int Receiver::Percent() const {
    if (m_state == State::Complete)
        return 100;
    if (!m_offer.chunks)
        return 0;
    return static_cast<int>((100ull * m_next) / m_offer.chunks);
}

const char *ToString(Receiver::State state) {
    switch (state) {
    case Receiver::State::Idle: return "idle";
    case Receiver::State::Receiving: return "receiving";
    case Receiver::State::Complete: return "complete";
    case Receiver::State::Failed: return "failed";
    }
    return "?";
}

// ------------------------------------------------------------------ options file

std::string MergeOptions(const std::string &guestSjson, const Options &options) {
    const std::string line = options.hasEasyMode ? std::string("  EasyMode = ") + (options.easyMode ? "true" : "false")
                                                 : std::string();
    const size_t open = guestSjson.find('{');
    const size_t close = guestSjson.rfind('}');
    if (open == std::string::npos || close == std::string::npos || close < open)
        return line.empty() ? std::string("{\n}\n") : "{\n" + line + "\n}\n";
    // Copy every line except an existing EasyMode entry.
    std::string out;
    size_t pos = 0;
    bool inserted = false;
    while (pos < guestSjson.size()) {
        size_t end = guestSjson.find('\n', pos);
        if (end == std::string::npos)
            end = guestSjson.size();
        std::string ln = guestSjson.substr(pos, end - pos);
        pos = end + 1;
        size_t k = ln.find_first_not_of(" \t");
        const bool isEasy = k != std::string::npos && ln.compare(k, 8, "EasyMode") == 0 &&
                            ln.find('=', k + 8) != std::string::npos &&
                            ln.find_first_not_of(" \t", k + 8) == ln.find('=', k + 8);
        if (isEasy)
            continue;
        if (!ln.empty() && ln.back() == '\r')
            ln.pop_back();
        out += ln;
        out += '\n';
        if (!inserted && ln.find('{') != std::string::npos && !line.empty()) {
            out += line;
            out += '\n';
            inserted = true;
        }
    }
    return out;
}

Options OptionsFromSjson(const std::string &sjson) {
    Options o;
    o.hasEasyMode = true;
    size_t pos = 0;
    while ((pos = sjson.find("EasyMode", pos)) != std::string::npos) {
        const bool lineStart = pos == 0 || sjson[pos - 1] == '\n' || sjson[pos - 1] == ' ' || sjson[pos - 1] == '\t' ||
                               sjson[pos - 1] == '{';
        size_t k = sjson.find_first_not_of(" \t", pos + 8);
        if (lineStart && k != std::string::npos && sjson[k] == '=') {
            k = sjson.find_first_not_of(" \t", k + 1);
            o.easyMode = k != std::string::npos && sjson.compare(k, 4, "true") == 0;
            return o;
        }
        pos += 8;
    }
    return o;
}

} // namespace ho::save
