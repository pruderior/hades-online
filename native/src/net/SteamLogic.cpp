// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "net/SteamLogic.h"

#include <cctype>

namespace ho::steam {

uint64_t ParseId(const std::string &text) {
    size_t b = 0, e = text.size();
    while (b < e && std::isspace(static_cast<unsigned char>(text[b])))
        ++b;
    while (e > b && std::isspace(static_cast<unsigned char>(text[e - 1])))
        --e;
    if (b == e || e - b > 20)
        return 0;
    uint64_t v = 0;
    for (size_t i = b; i < e; ++i) {
        const char c = text[i];
        if (c < '0' || c > '9')
            return 0;
        const uint64_t d = static_cast<uint64_t>(c - '0');
        if (v > (UINT64_MAX - d) / 10)
            return 0;
        v = v * 10 + d;
    }
    return v;
}

uint64_t ParseConnectLobby(const std::string &cmd) {
    static const std::string key = "+connect_lobby";
    size_t pos = 0;
    while ((pos = cmd.find(key, pos)) != std::string::npos) {
        // must be a token of its own
        if (pos > 0 && !std::isspace(static_cast<unsigned char>(cmd[pos - 1])) && cmd[pos - 1] != '"') {
            pos += key.size();
            continue;
        }
        size_t i = pos + key.size();
        if (i < cmd.size() && cmd[i] == '"')
            ++i;
        if (i >= cmd.size() || !(std::isspace(static_cast<unsigned char>(cmd[i])) || cmd[i] == '"'))
            return 0; // "+connect_lobbyX"
        while (i < cmd.size() && (std::isspace(static_cast<unsigned char>(cmd[i])) || cmd[i] == '"'))
            ++i;
        size_t j = i;
        while (j < cmd.size() && !std::isspace(static_cast<unsigned char>(cmd[j])) && cmd[j] != '"')
            ++j;
        return ParseId(cmd.substr(i, j - i));
    }
    return 0;
}

bool IsSteamAddress(const std::string &address) { return address.rfind("steam:", 0) == 0; }

uint64_t ParseSteamAddress(const std::string &address) {
    if (!IsSteamAddress(address))
        return 0;
    return ParseId(address.substr(6));
}

bool GateAllows(const GateInput &in, std::string &why) {
    if (in.mode == GateMode::Deny) {
        why = "refused: the member check is forced to fail (dev switch)";
        return false;
    }
    if (in.remote == 0) {
        why = "refused: the connection has no SteamID";
        return false;
    }
    if (in.lobby == 0) {
        why = "refused: this PC has no Steam lobby";
        return false;
    }
    for (uint64_t m : in.members) {
        if (m == in.remote) {
            why = "accepted: a member of our lobby";
            return true;
        }
    }
    why = "refused: not a member of our lobby";
    return false;
}

} // namespace ho::steam
