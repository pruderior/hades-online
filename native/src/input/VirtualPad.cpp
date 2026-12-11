// Hades Online - MIT License, Copyright (c) Hades Online contributors
#include "input/VirtualPad.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstring>

namespace ho::input {

const char *ButtonName(int id) {
    switch (id) {
    case LeftStickX: return "LeftStickX";
    case LeftStickY: return "LeftStickY";
    case RightStickX: return "RightStickX";
    case RightStickY: return "RightStickY";
    case PadStart: return "Start";
    case PadSelect: return "Select";
    case PadLeft: return "DPadLeft";
    case PadRight: return "DPadRight";
    case PadUp: return "DPadUp";
    case PadDown: return "DPadDown";
    case PadA: return "A";
    case PadB: return "B";
    case PadX: return "X";
    case PadY: return "Y";
    case PadL1: return "L1";
    case PadR1: return "R1";
    case PadL2: return "L2";
    case PadR2: return "R2";
    case PadL3: return "L3";
    case PadR3: return "R3";
    case PadHome: return "Home";
    default: break;
    }
    static thread_local char buf[16];
    snprintf(buf, sizeof(buf), id < kFirstButtonId ? "Axis%d" : "Button%d", id);
    return buf;
}

namespace {
float Clamp(float v, float lo, float hi) { return std::isfinite(v) ? std::min(hi, std::max(lo, v)) : 0.0f; }
float SafeDiv(float v, float d) { return d != 0.0f ? v / d : 0.0f; }
} // namespace

Frame CaptureFromSlot(const GamePadStateLayout &state, int slot, const AxisConfig &cfg) {
    Frame f;
    if (slot < 0 || slot >= kPadSlots)
        return f;
    const Button *b = state.mCurrent[slot];
    f.moveX = Clamp(SafeDiv(b[LeftStickX].mValue, cfg.scale), -1, 1);
    f.moveY = Clamp(SafeDiv(b[LeftStickY].mValue, cfg.scale * cfg.ySign), -1, 1);
    if (cfg.triggerAxisL >= 0 && cfg.triggerAxisL < kFirstButtonId)
        f.trigL = Clamp(SafeDiv(b[cfg.triggerAxisL].mValue, cfg.triggerScale), 0, 1);
    if (cfg.triggerAxisR >= 0 && cfg.triggerAxisR < kFirstButtonId)
        f.trigR = Clamp(SafeDiv(b[cfg.triggerAxisR].mValue, cfg.triggerScale), 0, 1);
    for (int i = 0; i < kButtonBits; ++i) {
        const int id = kFirstButtonId + i;
        if (id < kButtonsPerSlot && b[id].mState)
            f.buttons |= 1u << i;
    }
    return f;
}

void InjectIntoSlot(GamePadStateLayout &state, int slot, const Frame &frame, const AxisConfig &cfg) {
    if (slot < 0 || slot >= kPadSlots)
        return;
    Button *b = state.mCurrent[slot];
    // The engine cleared this slot at the start of GamePadState::Update (no
    // physical pad refills it), so start from a clean slot as well.
    std::memset(b, 0, sizeof(Button) * kButtonsPerSlot);
    b[LeftStickX].mValue = frame.moveX * cfg.scale;
    b[LeftStickY].mValue = frame.moveY * cfg.scale * cfg.ySign;
    // Right stick stays neutral: the facing is applied directly to the puppet.
    if (cfg.triggerAxisL >= 0 && cfg.triggerAxisL < kFirstButtonId)
        b[cfg.triggerAxisL].mValue = frame.trigL * cfg.triggerScale;
    if (cfg.triggerAxisR >= 0 && cfg.triggerAxisR < kFirstButtonId)
        b[cfg.triggerAxisR].mValue = frame.trigR * cfg.triggerScale;
    int pressed = 0;
    for (int i = 0; i < kButtonBits; ++i) {
        const int id = kFirstButtonId + i;
        if (id >= kButtonsPerSlot)
            break;
        const bool down = (frame.buttons >> i) & 1u;
        b[id].mState = down;
        b[id].mValue = down ? 1.0f : 0.0f;
        pressed += down ? 1 : 0;
    }
    state.mCurrentPressedButtonCount[slot] = pressed;
}

void KeyboardMoveVector(bool up, bool down, bool left, bool right, float &x, float &y) {
    const int ix = (right ? 1 : 0) - (left ? 1 : 0);
    const int iy = (up ? 1 : 0) - (down ? 1 : 0);
    if (ix != 0 && iy != 0) {
        constexpr float kIsoX = 0.89442719f, kIsoY = 0.44721360f; // (2, 1) / sqrt(5)
        x = ix * kIsoX;
        y = iy * kIsoY;
    } else {
        x = static_cast<float>(ix);
        y = static_cast<float>(iy);
    }
}

namespace {
constexpr double kTwoPiD = 6.283185307179586;
}

float WrapAngle(float rad) {
    if (!std::isfinite(rad))
        return 0.0f;
    double a = std::fmod(static_cast<double>(rad), kTwoPiD);
    if (a < 0)
        a += kTwoPiD;
    float r = static_cast<float>(a);
    if (r >= static_cast<float>(kTwoPiD)) // rounding of values just below 2pi
        r = 0.0f;
    return r;
}

int16_t QuantizeAxis(float v) { return static_cast<int16_t>(std::lround(Clamp(v, -1, 1) * 32767.0f)); }
float DequantizeAxis(int16_t q) { return std::max(-1.0f, static_cast<float>(q) / 32767.0f); }
uint8_t QuantizeTrigger(float v) { return static_cast<uint8_t>(std::lround(Clamp(v, 0, 1) * 255.0f)); }
uint16_t QuantizeAngle(float rad) {
    const double units = static_cast<double>(WrapAngle(rad)) / kTwoPiD * 65536.0;
    return static_cast<uint16_t>(static_cast<uint32_t>(std::llround(units)) & 0xFFFFu); // 2pi wraps to 0
}
float DequantizeAngle(uint16_t q) { return static_cast<float>(q * (kTwoPiD / 65536.0)); }

namespace {

void Put16(uint8_t *p, uint16_t v) {
    p[0] = static_cast<uint8_t>(v);
    p[1] = static_cast<uint8_t>(v >> 8);
}
void Put32(uint8_t *p, uint32_t v) {
    for (int i = 0; i < 4; ++i)
        p[i] = static_cast<uint8_t>(v >> (8 * i));
}
uint16_t Get16(const uint8_t *p) { return static_cast<uint16_t>(p[0] | (p[1] << 8)); }
uint32_t Get32(const uint8_t *p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) | (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

} // namespace

std::vector<uint8_t> EncodePacket(uint8_t playerId, const Frame *frames, int count) {
    std::vector<uint8_t> out(kWirePacketSize, 0);
    count = std::clamp(count, 0, kRedundancy);
    out[0] = kWireTag;
    out[1] = kWireVersion;
    out[2] = playerId;
    out[3] = static_cast<uint8_t>(count);
    for (int k = 0; k < count; ++k) {
        const Frame &f = frames[k];
        uint8_t *p = out.data() + 4 + kWireFrameSize * k;
        Put32(p + 0, f.seq);
        Put32(p + 4, f.timeMs);
        Put16(p + 8, static_cast<uint16_t>(QuantizeAxis(f.moveX)));
        Put16(p + 10, static_cast<uint16_t>(QuantizeAxis(f.moveY)));
        Put16(p + 12, QuantizeAngle(f.facing));
        p[14] = QuantizeTrigger(f.trigL);
        p[15] = QuantizeTrigger(f.trigR);
        Put32(p + 16, f.buttons);
        p[20] = f.flags;
        // p[21..23]: reserved, zero
    }
    return out;
}

bool DecodePacket(const uint8_t *data, size_t size, Packet &out, std::string *error) {
    auto fail = [&](const char *msg) {
        if (error)
            *error = msg;
        return false;
    };
    if (!data || size != kWirePacketSize)
        return fail("bad input packet size");
    if (data[0] != kWireTag)
        return fail("not an input packet");
    if (data[1] != kWireVersion)
        return fail("unsupported input packet version");
    const int count = data[3];
    if (count < 1 || count > kRedundancy)
        return fail("bad frame count");
    out.playerId = data[2];
    out.count = count;
    for (int k = 0; k < count; ++k) {
        const uint8_t *p = data + 4 + kWireFrameSize * k;
        Frame &f = out.frames[k];
        f.seq = Get32(p + 0);
        f.timeMs = Get32(p + 4);
        f.moveX = DequantizeAxis(static_cast<int16_t>(Get16(p + 8)));
        f.moveY = DequantizeAxis(static_cast<int16_t>(Get16(p + 10)));
        f.facing = DequantizeAngle(Get16(p + 12));
        f.trigL = p[14] / 255.0f;
        f.trigR = p[15] / 255.0f;
        f.buttons = Get32(p + 16);
        f.flags = p[20];
    }
    // frames must be strictly decreasing (newest first)
    for (int k = 1; k < count; ++k)
        if (!(out.frames[k].seq < out.frames[k - 1].seq))
            return fail("frames not in newest-first order");
    return true;
}

} // namespace ho::input
