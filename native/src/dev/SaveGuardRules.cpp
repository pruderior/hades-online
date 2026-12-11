// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "dev/SaveGuardRules.h"

#include <cstring>

namespace ho::dev {

namespace {

constexpr uint32_t kGenericWrite = 0x40000000, kGenericAll = 0x10000000, kFileWriteData = 0x2, kFileAppendData = 0x4,
                   kDelete = 0x10000, kWriteDac = 0x40000, kWriteOwner = 0x80000, kFileWriteEa = 0x10,
                   kFileWriteAttributes = 0x100;
constexpr uint32_t kCreateNew = 1, kCreateAlways = 2, kTruncateExisting = 5;
constexpr uint32_t kFlagDeleteOnClose = 0x04000000;

char Lower(char c) { return (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : c; }

template <typename C> std::string LastComponentLower(const C *path) {
    std::string out;
    if (!path)
        return out;
    for (const C *p = path; *p; ++p) {
        const auto c = *p;
        if (c == '\\' || c == '/' || c == ':') {
            out.clear();
            continue;
        }
        out.push_back(c < 0x80 ? Lower(static_cast<char>(c)) : '?');
        if (out.size() > 260)
            break;
    }
    return out;
}

// "profile<digit>" at the start, then the digit must not be followed by another digit.
int SlotPrefix(const std::string &name) {
    static const char kPrefix[] = "profile";
    if (name.size() < 8 || name.compare(0, 7, kPrefix) != 0)
        return 0;
    const char d = name[7];
    if (d < '1' || d > '4')
        return 0;
    if (name.size() > 8 && name[8] >= '0' && name[8] <= '9')
        return 0;
    return d - '0';
}

int SaveSlotOfName(const std::string &name) {
    const int slot = SlotPrefix(name);
    if (!slot)
        return 0;
    return name.find(".sav", 8) != std::string::npos ? slot : 0;
}

bool OwnProfileName(const std::string &name) {
    if (SlotPrefix(name))
        return true;
    static const char kActive[] = "activeprofile";
    return name.size() >= 13 && name.compare(0, 13, kActive) == 0;
}

} // namespace

bool IsOwnProfileFile(const wchar_t *path) { return OwnProfileName(LastComponentLower(path)); }
bool IsOwnProfileFile(const char *path) {
    return OwnProfileName(LastComponentLower(reinterpret_cast<const unsigned char *>(path)));
}

int SaveSlotOfPath(const wchar_t *path) { return SaveSlotOfName(LastComponentLower(path)); }
int SaveSlotOfPath(const char *path) { return SaveSlotOfName(LastComponentLower(reinterpret_cast<const unsigned char *>(path))); }

int ProfileSlotOfName(const std::string &name) {
    return SlotPrefix(LastComponentLower(reinterpret_cast<const unsigned char *>(name.c_str())));
}

bool IsWriteOpen(uint32_t access, uint32_t disposition, uint32_t flags) {
    if (access & (kGenericWrite | kGenericAll | kFileWriteData | kFileAppendData | kDelete | kWriteDac | kWriteOwner |
                  kFileWriteEa | kFileWriteAttributes))
        return true;
    if (disposition == kCreateNew || disposition == kCreateAlways || disposition == kTruncateExisting)
        return true;
    return (flags & kFlagDeleteOnClose) != 0;
}

bool ReadEastlString(const void *str, std::string &out, size_t maxLen) {
    out.clear();
    if (!str)
        return false;
    uint8_t raw[24];
    std::memcpy(raw, str, sizeof(raw));
    // Old EASTL layout {begin, end, capacity}: three user-space pointers in order.
    uint64_t q[3];
    std::memcpy(q, raw, sizeof(q));
    constexpr uint64_t kUserMin = 0x10000, kUserMax = 0x7FFFFFFFFFFFull;
    if (q[0] >= kUserMin && q[0] <= kUserMax && q[0] <= q[1] && q[1] <= q[2] && q[2] <= kUserMax &&
        q[1] - q[0] <= maxLen) {
        out.assign(reinterpret_cast<const char *>(q[0]), static_cast<size_t>(q[1] - q[0]));
        return true;
    }
    const bool heap = (raw[23] & 0x80) != 0;
    const char *data;
    size_t size;
    if (heap) {
        std::memcpy(&data, raw, sizeof(data));
        std::memcpy(&size, raw + 8, sizeof(size));
        if (!data || size > maxLen)
            return false;
    } else {
        const size_t remaining = raw[23];
        if (remaining > 23)
            return false;
        data = static_cast<const char *>(str);
        size = 23 - remaining;
    }
    out.assign(data, size);
    return true;
}

} // namespace ho::dev
