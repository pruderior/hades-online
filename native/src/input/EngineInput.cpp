// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Offsets below come from the engine PDB (docs/S3-input-injection.md, identical
// in x64 and x64Vk). Everything that reads the keyboard/mouse is marked
// "needs in-run calibration": it follows from the static survey only.
#include "input/EngineInput.h"

#include <windows.h>

#include <detours.h>

#include <cmath>
#include <cstring>

#include "Log.h"
#include "app/Focus.h"
#include "input/Clock.h"
#include "input/InputModule.h"

namespace ho::input::engine {

namespace {

// ---- engine layout (PDB) ----
// sgg::PlayerManager (0x30): +0x00 vector<InputHandler*> mInputs, +0x18 vector<Player*> mPlayers
constexpr size_t kPmInputs = 0x00;
constexpr size_t kPmPlayers = 0x18;
// sgg::Player (0xD0): +0x04 u8 mControllerIndex (index into mInputs), +0x10 Vector2 mCursorLocation,
//                     +0x18 PlayerUnit* pActiveUnit
constexpr size_t kPlayerControllerIndex = 0x04;
constexpr size_t kPlayerCursorLocation = 0x10;
constexpr size_t kPlayerActiveUnit = 0x18;
// sgg::InputHandler (0x88): +0x0C GamePadHandler (+0x02 u8 mControllerIndex = pad slot), +0x24 bool UsingMouse
constexpr size_t kHandlerPadSlot = 0x0C + 0x02;
constexpr size_t kHandlerUsingMouse = 0x24;
// sgg::Thing: +0x70 Vector2 location
constexpr size_t kThingLocation = 0x70;
// sgg::RemappableControl (0xB0): +0xA0 GamepadButtonId GamepadButton
constexpr size_t kControlGamepadButton = 0xA0;
// RemappableControlState::IsDown
constexpr int kStateIsDown = 2;

// sgg::Thing +0x90 Vectormath::SSE::Vector3 mDirection (unit facing vector);
// sgg::Unit +0x3B8 float mGoalAngle (radians). World Y grows downwards, engine
// angles count counter-clockwise on screen (0 = right, 90 = up).
constexpr size_t kThingDirection = 0x90;
constexpr size_t kUnitGoalAngle = 0x3B8;
constexpr size_t kThingId = 0x54; // sgg::Thing int mId
constexpr float kDirectionYSign = -1.0f;

struct Vec2 {
    float x, y;
};

struct EVector {
    void **begin, **end, **cap;
    size_t size() const { return begin && end >= begin ? static_cast<size_t>(end - begin) : 0; }
};

using UpdateFn = void(__fastcall *)(void *self);
using PlayerManagerInstanceFn = void *(__fastcall *)();
using GetStateFn = int(__fastcall *)(void *handler, void *control);

UpdateFn gOrigUpdate = nullptr;
bool gInstalled = false;
volatile bool gFaulted = false;
volatile bool gKbFaulted = false;
DWORD gFaultCode = 0;
bool gFaultLogged = false;
bool gKbFaultLogged = false;

PlayerManagerInstanceFn gPmInstance = nullptr;
GetStateFn gGetState = nullptr;
// sgg::Cursor::GetWorldLocation(this) -> Vector2: MSVC returns a class from a
// member function through a hidden pointer (rdx); if it came back in rax
// instead, the returned bits are the vector. Both are handled.
using CursorWorldFn = uint64_t(__fastcall *)(void *cursor, Vec2 *out);
using SetAngleFn = void(__fastcall *)(void *unit, float angleRad);
CursorWorldFn gCursorWorld = nullptr;
SetAngleFn gSetCompleteAngle = nullptr;
// sgg::InputHandler +0x28 sgg::Cursor _Cursor
constexpr size_t kHandlerCursor = 0x28;

enum ControlIdx { cUp, cDown, cLeft, cRight, cAttack1, cAttack2, cAttack3, cRush, cUse, cShout, cReload, cGift,
                  cAssist, cAutoLock, cCount };
const char *kControlSymbols[cCount] = {
    "sgg::Controls::Up",      "sgg::Controls::Down",    "sgg::Controls::Left",    "sgg::Controls::Right",
    "sgg::Controls::Attack1", "sgg::Controls::Attack2", "sgg::Controls::Attack3", "sgg::Controls::Rush",
    "sgg::Controls::Use",     "sgg::Controls::Shout",   "sgg::Controls::Reload",  "sgg::Controls::Gift",
    "sgg::Controls::Assist",  "sgg::Controls::AutoLock",
};
uint8_t *gControls[cCount]{};
bool gKbReady = false;
bool gDemoButtonsSet = false;
bool gControlsLogged = false;
// Mouse players: facing latched at the attack press (see GatherLocal).
constexpr uint64_t kMouseFireWindowMs = 400;
constexpr uint64_t kMouseHoldLatchMs = 150;
uint64_t gMousePressMs = 0;
uint32_t gMousePrevFire = 0;
bool gMouseLatchPending = false, gMouseLatchValid = false;
float gMouseLatch = 0;
uint64_t gMouseFireFacings = 0;

template <typename T> T Read(const void *base, size_t off) {
    T v;
    std::memcpy(&v, static_cast<const uint8_t *>(base) + off, sizeof(T));
    return v;
}

int ControlButton(int idx) {
    return gControls[idx] ? Read<int>(gControls[idx], kControlGamepadButton) : -1;
}

void *LocalHandler(void *&player0) {
    player0 = nullptr;
    if (!gPmInstance)
        return nullptr;
    uint8_t *pm = static_cast<uint8_t *>(gPmInstance());
    if (!pm)
        return nullptr;
    const EVector players = Read<EVector>(pm, kPmPlayers);
    const EVector inputs = Read<EVector>(pm, kPmInputs);
    if (players.size() == 0 || !players.begin[0])
        return nullptr;
    player0 = players.begin[0];
    const uint8_t idx = Read<uint8_t>(player0, kPlayerControllerIndex);
    if (idx >= inputs.size())
        return nullptr;
    return inputs.begin[idx];
}

// Keyboard/mouse synthesis. Calls sgg::InputHandler::GetState for the local
// handler (the game itself calls it for that handler later in the same frame).
// Calibrated in M1 (docs/M1-results.md "Calibration facts").
void GatherKeyboard(void *handler, LocalInput &out) {
    if (!gKbReady || gKbFaulted)
        return;
    __try {
        bool down[cCount]{};
        for (int i = 0; i < cCount; ++i)
            down[i] = gControls[i] && (gGetState(handler, gControls[i]) & kStateIsDown) != 0;
        float x = 0, y = 0;
        KeyboardMoveVector(down[cUp], down[cDown], down[cLeft], down[cRight], x, y);
        out.kbMoveX = x;
        out.kbMoveY = y;
        uint32_t buttons = 0;
        for (int i = cAttack1; i < cCount; ++i)
            if (down[i] && i != cAutoLock) // lock-on is not forwarded (decision 7, see SetDroppedButtons)
                buttons |= ButtonBit(ControlButton(i));
        out.kbButtons = buttons;
        out.kbValid = true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        gKbFaulted = true;
        out.kbValid = false;
    }
}

// Facing angle of a unit in engine radians [0, 2pi), from its direction vector.
bool UnitFacing(const void *unit, float &rad) {
    const float dx = Read<float>(unit, kThingDirection);
    const float dy = Read<float>(unit, kThingDirection + 4) * kDirectionYSign;
    if (!std::isfinite(dx) || !std::isfinite(dy) || dx * dx + dy * dy < 0.25f)
        return false;
    rad = WrapAngle(std::atan2(dy, dx));
    return true;
}

// The unit of the engine player whose input handler reads pad slot `slot`
// (each puppet's handler is assigned its virtual slot, decision 12), or null.
void *UnitForPadSlot(int slot) {
    if (!gPmInstance || slot < 0)
        return nullptr;
    uint8_t *pm = static_cast<uint8_t *>(gPmInstance());
    if (!pm)
        return nullptr;
    const EVector players = Read<EVector>(pm, kPmPlayers);
    const EVector inputs = Read<EVector>(pm, kPmInputs);
    for (size_t i = 1; i < players.size() && i < 8; ++i) {
        const void *player = players.begin[i];
        if (!player)
            continue;
        const uint8_t idx = Read<uint8_t>(player, kPlayerControllerIndex);
        if (idx >= inputs.size() || !inputs.begin[idx])
            continue;
        if (Read<uint8_t>(inputs.begin[idx], kHandlerPadSlot) == slot)
            return Read<void *>(player, kPlayerActiveUnit);
    }
    return nullptr;
}

void *PlayerUnit(size_t playerIndex) {
    if (!gPmInstance)
        return nullptr;
    uint8_t *pm = static_cast<uint8_t *>(gPmInstance());
    if (!pm)
        return nullptr;
    const EVector players = Read<EVector>(pm, kPmPlayers);
    if (players.size() <= playerIndex || !players.begin[playerIndex])
        return nullptr;
    return Read<void *>(players.begin[playerIndex], kPlayerActiveUnit);
}

void GatherLocal(LocalInput &out) {
    void *player0 = nullptr;
    void *handler = LocalHandler(player0);
    if (!handler)
        return;
    const uint8_t padSlot = Read<uint8_t>(handler, kHandlerPadSlot);
    out.padSlot = padSlot < kPadSlots ? padSlot : -1;
    GatherKeyboard(handler, out);
    // Decision 7: the local hero's facing, as the engine left it after handling
    // the previous frame (local input + local aim assist). Default: the goal
    // angle, i.e. where the engine is turning the hero.
    const void *unit = Read<void *>(player0, kPlayerActiveUnit);
    if (!unit)
        return;
    if (InputModule::Instance().FacingFromGoal()) {
        const float goal = Read<float>(unit, kUnitGoalAngle);
        out.facingValid = std::isfinite(goal);
        out.facing = out.facingValid ? WrapAngle(goal) : 0.0f;
    } else {
        out.facingValid = UnitFacing(unit, out.facing);
    }
    // Mouse players, attack clicks: the facing is latched to the hero's goal
    // angle on the first frame after the press (the engine's mouse aim at
    // trigger-down) for kMouseFireWindowMs. M1 in-run measurement (sword, cursor
    // straight above the hero): goal 90.0 on the click frame, then 81.5-82.3
    // while the swing winds up (the engine turns the hero towards the cursor's
    // world point, which moves while the camera leans), then the weapon fires at
    // the trigger-down aim, 90, ~230 ms after the click. The gamepad-driven
    // puppet fires ~130 ms after the press, inside that wind-up, so with the
    // live angle it fired 3-9 deg off. A press held longer than
    // kMouseHoldLatchMs (charge/hold weapons, e.g. the bow) is not latched: the
    // hero tracks the cursor and fires along the live goal angle on release.
    const uint32_t fireBits = ButtonBit(ControlButton(cAttack1)) | ButtonBit(ControlButton(cAttack2)) |
                              ButtonBit(ControlButton(cAttack3));
    const uint64_t now = GetTickCount64();
    const uint32_t fireNow = out.kbValid ? (out.kbButtons & fireBits) : 0u;
    const bool usingMouse = out.kbValid && Read<bool>(handler, kHandlerUsingMouse);
    if (usingMouse && (fireNow & ~gMousePrevFire)) {
        gMousePressMs = now; // the press is handled by the engine after this capture
        gMouseLatchPending = true;
        gMouseLatchValid = false;
    } else if (gMouseLatchPending && out.facingValid) {
        gMouseLatch = out.facing; // goal after the engine handled the press frame
        gMouseLatchPending = false;
        gMouseLatchValid = true;
    }
    gMousePrevFire = fireNow;
    const bool heldLong = fireNow && now - gMousePressMs > kMouseHoldLatchMs;
    if (usingMouse && gMouseLatchValid && now - gMousePressMs <= kMouseFireWindowMs && !heldLong) {
        out.facing = gMouseLatch;
        out.facingValid = true;
        ++gMouseFireFacings;
    }
}

// Calibration (calibrate.flag): the local hero's direction vector, goal angle
// and the facing we send, twice a second while capturing.
uint64_t gLastFacingLogMs = 0;
void FacingCalibrationLog(uint64_t now) {
    if (now - gLastFacingLogMs < 500)
        return;
    gLastFacingLogMs = now;
    for (size_t i = 0; i < 2; ++i) {
        const void *unit = PlayerUnit(i);
        if (!unit)
            continue;
        float rad = -1;
        const bool ok = UnitFacing(unit, rad);
        Logf("[calib] facing player %zu: direction (%.3f,%.3f,%.3f) goalAngle %.1f deg -> facing %s%.1f deg", i,
             Read<float>(unit, kThingDirection), Read<float>(unit, kThingDirection + 4),
             Read<float>(unit, kThingDirection + 8), Read<float>(unit, kUnitGoalAngle) * 57.2957795f,
             ok ? "" : "INVALID ", rad * 57.2957795f);
    }
}

void SetDemoButtonsFromControls() {
    DemoButtons b;
    auto pick = [](int idx, int fallback) {
        const int id = ControlButton(idx);
        return (id >= kFirstButtonId && id < kFirstButtonId + kButtonBits) ? id : fallback;
    };
    // M1 in-run calibration (fire log in echo mode): the engine's control names do
    // not follow the button order. Attack2 fires the attack (SwordWeapon, pad X),
    // Attack3 the special (SwordParry, pad Y), Attack1 the cast (RangedWeapon,
    // pad B), Rush the dash (pad A).
    b.rush = pick(cRush, b.rush);
    b.attack = pick(cAttack2, b.attack);
    b.special = pick(cAttack3, b.special);
    b.cast = pick(cAttack1, b.cast);
    InputModule::Instance().SetDemoButtons(b);
    Logf("[demo] buttons from sgg::Controls: dash=Rush %d(%s) attack=Attack2 %d(%s) special=Attack3 %d(%s) "
         "cast=Attack1 %d(%s)",
         b.rush, ButtonName(b.rush), b.attack, ButtonName(b.attack), b.special, ButtonName(b.special), b.cast,
         ButtonName(b.cast));
}

// ---- diagnostics: player / input handler state (every 5 s while injecting) ----
// sgg::Player: +0x00 mWasAnyInputGiven +0x01 mAllowInput +0x02 mIsConnected +0x03 mPauseRequested
//              +0x04 mControllerIndex +0x08 mIndex +0x38 mInputBlocks (hash_set, element count at +0x10?)
// sgg::InputHandler: +0x0C bIsConnected +0x0D HasRecievedInput +0x0E pad slot +0x10 DeadZoneSize
//                    +0x14 Directions +0x18 PrevDirections +0x1C mStateOverrided +0x24 UsingMouse
//                    +0x25 UsingDirectControl +0x54 mControllerIndex +0x58 LeftStickLocation
// sgg::Unit: +0x380 Player* pPlayer +0x388 bool mAllowInput +0x3B8 float mGoalAngle
uint64_t gLastDiagMs = 0;

void DumpPlayersUnsafe(const GamePadStateLayout *state, int slot) {
    uint8_t *pm = static_cast<uint8_t *>(gPmInstance());
    if (!pm)
        return;
    const EVector players = Read<EVector>(pm, kPmPlayers);
    const EVector inputs = Read<EVector>(pm, kPmInputs);
    for (size_t i = 0; i < players.size() && i < 4; ++i) {
        const uint8_t *p = static_cast<const uint8_t *>(players.begin[i]);
        if (!p) {
            Logf("[diag] player %zu: null", i);
            continue;
        }
        const uint8_t ci = Read<uint8_t>(p, 0x04);
        const uint8_t *unit = static_cast<const uint8_t *>(Read<void *>(p, kPlayerActiveUnit));
        const uint64_t blocks0 = Read<uint64_t>(p, 0x38 + 0x08), blocks1 = Read<uint64_t>(p, 0x38 + 0x10);
        char ubuf[160] = "no unit";
        if (unit)
            snprintf(ubuf, sizeof(ubuf), "unit %p pPlayer %p allowInput %d goalAngle %.1f loc (%.1f,%.1f)",
                     static_cast<const void *>(unit), Read<void *>(unit, 0x380), Read<uint8_t>(unit, 0x388),
                     Read<float>(unit, 0x3B8), Read<float>(unit, kThingLocation), Read<float>(unit, kThingLocation + 4));
        const Vec2 cur = Read<Vec2>(p, kPlayerCursorLocation);
        Logf("[diag] player %zu: anyInput %d allowInput %d connected %d pause %d controllerIndex %u blocks(+8=%llu "
             "+16=%llu) cursor (%.1f,%.1f) %s",
             i, Read<uint8_t>(p, 0), Read<uint8_t>(p, 1), Read<uint8_t>(p, 2), Read<uint8_t>(p, 3), ci,
             static_cast<unsigned long long>(blocks0), static_cast<unsigned long long>(blocks1), cur.x, cur.y, ubuf);
    }
    for (size_t i = 0; i < inputs.size() && i < 4; ++i) {
        const uint8_t *h = static_cast<const uint8_t *>(inputs.begin[i]);
        if (!h)
            continue;
        const Vec2 ls = Read<Vec2>(h, 0x58);
        Logf("[diag] input %zu: pad{connected %d received %d slot %u deadzone %.2f dirs 0x%x prev 0x%x overrided %d} "
             "usingMouse %d directControl %d handler.mControllerIndex %u leftStickLocation (%.2f,%.2f)",
             i, Read<uint8_t>(h, 0x0C), Read<uint8_t>(h, 0x0D), Read<uint8_t>(h, 0x0E), Read<float>(h, 0x10),
             Read<uint32_t>(h, 0x14), Read<uint32_t>(h, 0x18), Read<uint8_t>(h, 0x1C), Read<uint8_t>(h, 0x24),
             Read<uint8_t>(h, 0x25), Read<uint8_t>(h, 0x54), ls.x, ls.y);
        // sgg::Cursor _Cursor (+0x28, 0x2C bytes) and CursorTarget (+0x60): raw floats, to find the
        // coordinate space of the mouse cursor.
        char fl[400];
        int n = 0;
        for (size_t off = 0x28; off < 0x70 && n < static_cast<int>(sizeof(fl)) - 24; off += 4)
            n += snprintf(fl + n, sizeof(fl) - n, "%zx:%.1f ", off, Read<float>(h, off));
        Logf("[diag] input %zu floats %s", i, fl);
        if (gCursorWorld && Read<uint8_t>(h, kHandlerUsingMouse)) {
            Vec2 w{0, 0};
            const uint64_t rax = gCursorWorld(const_cast<uint8_t *>(h) + kHandlerCursor, &w);
            const bool viaPtr = rax == reinterpret_cast<uint64_t>(&w);
            if (!viaPtr)
                std::memcpy(&w, &rax, sizeof(w));
            Logf("[diag] input %zu cursor world (%.1f,%.1f) (returned %s)", i, w.x, w.y,
                 viaPtr ? "through the hidden pointer" : "in rax");
        }
    }
    if (state && slot >= 0 && slot < kPadSlots) {
        const Button *b = state->mCurrent[slot];
        uint32_t bits = 0;
        for (int i = 0; i < kButtonBits; ++i)
            if (b[kFirstButtonId + i].mState)
                bits |= 1u << i;
        Logf("[diag] GamePadState slot %d: LS (%.2f,%.2f) RS (%.2f,%.2f) buttons 0x%08x pressedCount %d", slot,
             b[0].mValue, b[1].mValue, b[2].mValue, b[3].mValue, bits, state->mCurrentPressedButtonCount[slot]);
    }
}

void DumpPlayers(const GamePadStateLayout *state, int slot) {
    __try {
        DumpPlayersUnsafe(state, slot);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        Logf("[diag] fault while dumping player state");
    }
}

// Decision 7: every injected frame that carries the owner's facing sets the
// puppet (engine player index 1) to it with Unit::SetCompleteAngle, before the
// engine handles this frame's input (PlayerManager::HandleInput runs later in
// the same App::Update). Also measures how far the engine turned the puppet
// between two of our sets (input turning / aim assist fighting the owner's
// facing): logged every 5 s.
struct FacingStats {
    uint64_t sets = 0, frames = 0, turned = 0; // turned: frames where the engine moved it by > 1 deg
    double sumTurnDeg = 0, maxTurnDeg = 0;
    uint64_t lastLogMs = 0;
} gFacing;

// Per puppet (remote player id 1..8): the facing last set on its unit.
struct PuppetFacing {
    float lastSet = 0;
    const void *lastUnit = nullptr;
    uint64_t lastSetMs = 0;
    int puppetId = -1; // sgg::Thing id of its unit
};
PuppetFacing gPuppets[9];

// Puppet weapon fires corrected to the owner's facing (HookedWeaponFire).
struct FireStats {
    uint64_t overrides = 0, logged = 0;
    double sumDeg = 0, maxDeg = 0;
    bool faulted = false;
} gFire;

float AngleDiffDeg(float a, float b) {
    float d = std::fabs(a - b) * 57.2957795f;
    d = std::fmod(d, 360.0f);
    return d > 180.0f ? 360.0f - d : d;
}

void ApplyRemoteFacingFor(const InputModule &module, uint8_t playerId, uint64_t now) {
    Frame f;
    if (playerId >= std::size(gPuppets) || !module.LastInjected(playerId, f) || !(f.flags & kFlagFacing))
        return;
    void *unit = UnitForPadSlot(module.RemoteSlot(playerId));
    if (!unit)
        return;
    PuppetFacing &pf = gPuppets[playerId];
    // `before` is the puppet's facing after its engine handled the previous
    // frame; f.facing is the owner's facing after the owner's engine handled
    // the same frame. They differ only where the two engines disagree.
    float before = 0;
    bool haveBefore = false;
    if (module.FacingFromGoal()) {
        before = Read<float>(unit, kUnitGoalAngle);
        haveBefore = std::isfinite(before);
    } else {
        haveBefore = UnitFacing(unit, before);
    }
    if (unit == pf.lastUnit && haveBefore) {
        const double turn = AngleDiffDeg(before, f.facing);
        ++gFacing.frames;
        gFacing.sumTurnDeg += turn;
        if (turn > gFacing.maxTurnDeg)
            gFacing.maxTurnDeg = turn;
        if (turn > 1.0)
            ++gFacing.turned;
    }
    gSetCompleteAngle(unit, f.facing);
    pf.lastSet = f.facing;
    if (pf.lastUnit != unit)
        Logf("[input] player %u: puppet unit %d follows the owner's facing (pad slot %d)", playerId,
             Read<int>(unit, kThingId), module.RemoteSlot(playerId));
    pf.lastUnit = unit;
    pf.lastSetMs = now;
    pf.puppetId = Read<int>(unit, kThingId);
    if (++gFacing.sets <= 3)
        Logf("[input] puppet facing set #%llu: %.1f deg (player %u, frame seq %u)",
             static_cast<unsigned long long>(gFacing.sets), f.facing * 57.2957795f, playerId, f.seq);
}

void ApplyRemoteFacing(const InputModule &module, uint64_t now) {
    if (!gSetCompleteAngle || !gPmInstance)
        return;
    for (uint8_t id : module.RemoteIds())
        ApplyRemoteFacingFor(module, id, now);
    if (now - gFacing.lastLogMs >= 5000 && gFacing.sets > 0) {
        Logf("[input] puppet facing: %llu sets; puppet's own result differed from the owner's by > 1 deg in %llu of "
             "%llu frames, avg %.2f deg, max %.1f deg; sent with the latched press aim (mouse attacks): %llu frames; "
             "puppet fires corrected: %llu (avg %.1f, max %.1f deg)",
             static_cast<unsigned long long>(gFacing.sets), static_cast<unsigned long long>(gFacing.turned),
             static_cast<unsigned long long>(gFacing.frames), gFacing.frames ? gFacing.sumTurnDeg / gFacing.frames : 0.0,
             gFacing.maxTurnDeg, static_cast<unsigned long long>(gMouseFireFacings),
             static_cast<unsigned long long>(gFire.overrides), gFire.overrides ? gFire.sumDeg / gFire.overrides : 0.0,
             gFire.maxDeg);
        gFacing.lastLogMs = now;
        gFacing.frames = gFacing.turned = 0;
        gFacing.sumTurnDeg = gFacing.maxTurnDeg = 0;
    }
}

// Decision 7, fire time: detour on sgg::Weapon::Fire(Weapon*, FireRequest*).
// M1 in-run measurement: even with the owner's facing set before every frame,
// the puppet's sword attack fired 3-9 deg off (90 -> 82, 270 -> 261): the
// engine rotates the attacker during the swing wind-up, and a gamepad attack
// fires along that rotated angle, while a mouse attack re-aims at the cursor
// when it fires. So when a weapon of the puppet that is bound to an attack
// control (not the dash) fires, its request angle and the puppet's facing are
// set to the owner's latest facing. Weapons fired without a control (trait
// effects, scripted FireWeaponFromUnit) are left alone.
// sgg::FireRequest (0x28): +0x10 mFromLocation, +0x18 mTargetLocation, +0x20 float mAngle (radians)
// sgg::Weapon: +0x30 int mOwnerId, +0x48 RemappableControl* pControl
// sgg::Thing: +0x54 int mId
using WeaponFireFn = int(__fastcall *)(void *weapon, void *request);
WeaponFireFn gOrigWeaponFire = nullptr;
bool gFireHooked = false;
constexpr size_t kWeaponOwnerId = 0x30;
constexpr size_t kWeaponControl = 0x48;
constexpr size_t kFireRequestAngle = 0x20;

void PuppetFireFixup(void *weapon, void *request) {
    if (!request)
        return;
    const int owner = Read<int>(weapon, kWeaponOwnerId);
    PuppetFacing *pf = nullptr;
    for (auto &p : gPuppets)
        if (p.puppetId >= 0 && p.puppetId == owner && GetTickCount64() - p.lastSetMs <= 250)
            pf = &p;
    if (!pf || !pf->lastUnit)
        return; // not a puppet, or no owner facing applied recently (remote input off)
    const void *control = Read<void *>(weapon, kWeaponControl);
    if (!control || control == gControls[cRush])
        return; // dash, or not fired through a control
    void *unit = const_cast<void *>(pf->lastUnit);
    if (Read<int>(unit, kThingId) != owner)
        return;
    const float before = Read<float>(request, kFireRequestAngle);
    const float facing = pf->lastSet;
    const double diff = AngleDiffDeg(before, facing);
    std::memcpy(static_cast<uint8_t *>(request) + kFireRequestAngle, &facing, sizeof(facing));
    gSetCompleteAngle(unit, facing);
    ++gFire.overrides;
    gFire.sumDeg += diff;
    if (diff > gFire.maxDeg)
        gFire.maxDeg = diff;
    if (gFire.logged < 20 || diff > 5.0) {
        ++gFire.logged;
        Logf("[input] puppet fire #%llu: request angle %.1f -> owner facing %.1f deg (corrected %.1f deg)",
             static_cast<unsigned long long>(gFire.overrides), WrapAngle(before) * 57.2957795f,
             facing * 57.2957795f, diff);
    }
}

int __fastcall HookedWeaponFire(void *weapon, void *request) {
    if (!gFire.faulted && !gFaulted && weapon && gSetCompleteAngle) {
        __try {
            PuppetFireFixup(weapon, request);
        } __except (EXCEPTION_EXECUTE_HANDLER) {
            gFire.faulted = true; // logged by the next AfterUpdate
        }
    }
    return gOrigWeaponFire(weapon, request);
}

FrameCallback gFrameCallback = nullptr;
bool gFireFaultLogged = false;

void AfterUpdate(void *self) {
    if (gFire.faulted && !gFireFaultLogged) {
        gFireFaultLogged = true;
        Logf("[input] FAULT in the Weapon::Fire fix-up; puppet fire-angle correction DISABLED (the original runs)");
    }
    if (gFrameCallback)
        gFrameCallback();
    auto &module = InputModule::Instance();
    if (!gDemoButtonsSet && module.GetSource() == Source::Demo && module.GetStats().inject) {
        SetDemoButtonsFromControls();
        gDemoButtonsSet = true;
    }
    if (!gControlsLogged && module.GetStats().capture && gKbReady) {
        // Bindings are loaded by now (capture starts in a run). Drop the lock-on
        // control's pad button from the frames we send, unless another forwarded
        // control shares it.
        gControlsLogged = true;
        char map[512];
        int n = 0;
        const int lockButton = ControlButton(cAutoLock);
        bool shared = false;
        for (int i = 0; i < cCount; ++i) {
            const int b = ControlButton(i);
            n += snprintf(map + n, sizeof(map) - n, "%s=%d(%s) ", kControlSymbols[i] + 15, b, ButtonName(b));
            if (i != cAutoLock && i >= cAttack1 && b == lockButton)
                shared = true;
        }
        const uint32_t drop = shared ? 0u : ButtonBit(lockButton);
        module.SetDroppedButtons(drop);
        Logf("[input] control -> pad button: %s; lock-on button %s", map,
             drop ? "dropped from sent frames" : "NOT dropped (shared with another control or unbound)");
    }
    // DESIGN.md 6.1 decision 11 rule 3: the game keeps running in the background
    // while a session exists. The engine sets SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS,
    // so a local gamepad would still drive the local hero then (keyboard/mouse
    // events only reach the focused window): clear every physical pad slot (not
    // the puppet's virtual one) and send neutral frames to the peer.
    const bool background = app::RunInBackground();
    if (background) {
        auto *pads = static_cast<GamePadStateLayout *>(self);
        for (int s = 0; s < kPadSlots; ++s) {
            if (module.IsVirtualSlot(s))
                continue;
            std::memset(pads->mCurrent[s], 0, sizeof(pads->mCurrent[s]));
            pads->mCurrentPressedButtonCount[s] = 0;
        }
    }
    // Decision 19: the pause menu is open during a session: the world runs on,
    // the frames sent are neutral (the menu's clicks and keys are not the hero's).
    const bool paused = app::PausedInSession();
    const bool neutral = background || paused;
    if (neutral != module.LocalNeutral()) {
        module.SetLocalNeutral(neutral);
        Logf("[input] %s: %s",
             background ? "window in the background (session active)"
                        : (paused ? "pause menu open (session active)" : "window active, no pause menu"),
             neutral ? (background ? "local gamepad slots cleared each frame, neutral input frames sent to the peer"
                                   : "neutral input frames sent to the peers (the local hero gets no input under the "
                                     "menu)")
                     : "local input as usual (buttons still held from then are sent after their release)");
    }
    if (neutral && module.GetStats().capture)
        app::CountNeutralFrame();
    LocalInput local;
    const bool want = module.WantsLocalInput();
    if (want)
        GatherLocal(local);
    const uint64_t now = GetTickCount64();
    module.Tick(static_cast<GamePadStateLayout *>(self), want ? &local : nullptr, NowMs());
    ApplyRemoteFacing(module, now);
    const bool calibrate = module.GetStats().calibrate;
    if (calibrate && module.GetStats().capture)
        FacingCalibrationLog(now);
    if (gPmInstance && calibrate && now - gLastDiagMs >= 1000u) {
        gLastDiagMs = now;
        const auto ids = module.RemoteIds();
        DumpPlayers(static_cast<GamePadStateLayout *>(self), ids.empty() ? -1 : module.RemoteSlot(ids[0]));
    }
}

void SafeAfterUpdate(void *self) {
    if (gFaulted) {
        if (!gFaultLogged) {
            gFaultLogged = true;
            Logf("[input] FAULT 0x%08lx inside the GamePadState::Update hook; remote input DISABLED for this "
                 "session (the original function still runs)",
                 gFaultCode);
        }
        return;
    }
    __try {
        AfterUpdate(self);
    } __except (gFaultCode = GetExceptionCode(), EXCEPTION_EXECUTE_HANDLER) {
        gFaulted = true;
    }
    if (gKbFaulted && !gKbFaultLogged) {
        gKbFaultLogged = true;
        Logf("[input] FAULT while reading keyboard/mouse through sgg::InputHandler::GetState; keyboard/mouse "
             "synthesis DISABLED (gamepad capture still works)");
    }
}

void __fastcall HookedGamePadStateUpdate(void *self) {
    gOrigUpdate(self);
    SafeAfterUpdate(self);
}

} // namespace

bool Install(SymbolResolver resolve, uintptr_t playerManagerInstanceFn) {
    if (gInstalled)
        return true;
    if (!resolve) {
        Logf("[input] no symbol resolver; remote input disabled");
        return false;
    }
    const uint64_t update = resolve("sgg::GamePadState::Update");
    if (!update) {
        Logf("[input] MISSING symbol sgg::GamePadState::Update; remote input disabled");
        return false;
    }

    gPmInstance = reinterpret_cast<PlayerManagerInstanceFn>(playerManagerInstanceFn);
    gGetState = reinterpret_cast<GetStateFn>(resolve("sgg::InputHandler::GetState"));
    int controlsFound = 0;
    for (int i = 0; i < cCount; ++i) {
        gControls[i] = reinterpret_cast<uint8_t *>(resolve(kControlSymbols[i]));
        if (gControls[i])
            ++controlsFound;
        else
            Logf("[input] missing symbol %s (keyboard synthesis will ignore it)", kControlSymbols[i]);
    }
    gKbReady = gPmInstance && gGetState && gControls[cUp] && gControls[cDown] && gControls[cLeft] && gControls[cRight];
    gCursorWorld = reinterpret_cast<CursorWorldFn>(resolve("sgg::Cursor::GetWorldLocation"));
    gSetCompleteAngle = reinterpret_cast<SetAngleFn>(resolve("sgg::Unit::SetCompleteAngle"));
    Logf("[input] facing (wire v%d): owner facing from Unit.mGoalAngle (or Thing.mDirection), puppet set via "
         "Unit::SetCompleteAngle=%p "
         "(Cursor::GetWorldLocation=%p for diagnostics)",
         static_cast<int>(kWireVersion), reinterpret_cast<void *>(gSetCompleteAngle),
         reinterpret_cast<void *>(gCursorWorld));
    if (!gSetCompleteAngle)
        Logf("[input] MISSING symbol sgg::Unit::SetCompleteAngle: the puppet will not follow the owner's facing");
    Logf("[input] keyboard/mouse synthesis %s (PlayerManager::Instance=%p InputHandler::GetState=%p, %d/%d controls)",
         gKbReady ? "available" : "UNAVAILABLE", reinterpret_cast<void *>(gPmInstance),
         reinterpret_cast<void *>(gGetState), controlsFound, static_cast<int>(cCount));

    gOrigUpdate = reinterpret_cast<UpdateFn>(update);
    LONG rc = DetourTransactionBegin();
    if (rc == NO_ERROR)
        rc = DetourUpdateThread(GetCurrentThread());
    if (rc == NO_ERROR)
        rc = DetourAttach(reinterpret_cast<PVOID *>(&gOrigUpdate), reinterpret_cast<PVOID>(&HookedGamePadStateUpdate));
    if (rc == NO_ERROR) {
        rc = DetourTransactionCommit();
    } else {
        DetourTransactionAbort();
    }
    if (rc != NO_ERROR) {
        Logf("[input] Detours could not hook sgg::GamePadState::Update at 0x%llx (error %ld); remote input disabled",
             static_cast<unsigned long long>(update), rc);
        gOrigUpdate = nullptr;
        return false;
    }
    gInstalled = true;
    Logf("[input] detour installed on sgg::GamePadState::Update at 0x%llx (trampoline %p)",
         static_cast<unsigned long long>(update), reinterpret_cast<void *>(gOrigUpdate));

    // Optional: puppet fire-angle correction (decision 7). Without it remote
    // input still works; only the attack angle may differ by a few degrees.
    const uint64_t fire = resolve("sgg::Weapon::Fire");
    if (fire && gSetCompleteAngle) {
        gOrigWeaponFire = reinterpret_cast<WeaponFireFn>(fire);
        LONG frc = DetourTransactionBegin();
        if (frc == NO_ERROR)
            frc = DetourUpdateThread(GetCurrentThread());
        if (frc == NO_ERROR)
            frc = DetourAttach(reinterpret_cast<PVOID *>(&gOrigWeaponFire), reinterpret_cast<PVOID>(&HookedWeaponFire));
        if (frc == NO_ERROR)
            frc = DetourTransactionCommit();
        else
            DetourTransactionAbort();
        if (frc == NO_ERROR) {
            gFireHooked = true;
            Logf("[input] detour installed on sgg::Weapon::Fire at 0x%llx (puppet fire angle = owner facing)",
                 static_cast<unsigned long long>(fire));
        } else {
            gOrigWeaponFire = nullptr;
            Logf("[input] could not hook sgg::Weapon::Fire (error %ld); puppet attacks may be a few degrees off", frc);
        }
    } else {
        Logf("[input] MISSING symbol sgg::Weapon::Fire; puppet attacks may be a few degrees off");
    }
    return true;
}

bool IsInstalled() { return gInstalled; }

void SetFrameCallback(FrameCallback cb) { gFrameCallback = cb; }

void Uninstall() {
    if (!gInstalled)
        return;
    DetourTransactionBegin();
    DetourUpdateThread(GetCurrentThread());
    DetourDetach(reinterpret_cast<PVOID *>(&gOrigUpdate), reinterpret_cast<PVOID>(&HookedGamePadStateUpdate));
    if (gFireHooked)
        DetourDetach(reinterpret_cast<PVOID *>(&gOrigWeaponFire), reinterpret_cast<PVOID>(&HookedWeaponFire));
    DetourTransactionCommit();
    gFireHooked = false;
    gInstalled = false;
}

} // namespace ho::input::engine
