# S3: Input injection points for the puppet hero (player 2)

Status: **offline PDB survey done** (2026-12-09). Nothing here has been run in the game. Items marked *(inferred)* come from reading the call graph, not from a test.

## 0. Method and tools

- `tools/pdbsurvey/pdbsurvey.ps1` + `PdbSurvey.cs`: PowerShell `Add-Type` P/Invoke on `C:\Windows\System32\dbghelp.dll`. It loads `EngineWin64s.dll` from disk at fake base `0x180000000` (that is also the PE ImageBase, so RVA = address - base). It runs `SymEnumSymbols("*")` and gets UDT layouts through `SymGetTypeInfo` (TI_FINDCHILDREN / TI_GET_OFFSET / TI_GET_LENGTH / TI_GET_SYMNAME). Type info is complete: the private PDB has members, method lists, statics and enums.
- `tools/pdbsurvey/xref.ps1` + `XRef.cs`: a static scan of the DLL bytes for direct `E8/E9 rel32` calls and RIP-relative `disp32` references to chosen symbols. It then maps each hit to the function that contains it. This is not a disassembler. It misses indirect calls and code inlined from other functions, but because it matches exact RVAs, false positives are rare (a few obvious ones are left in the output).
- Raw output is in `tools/pdbsurvey/out/x64/` and `out/x64Vk/`:
  - `all_symbols.tsv` (RVA, size, SymTag 5=function/7=data/10=public, name, signature)
  - `sym_input_classes.tsv`, `sym_input_backend.tsv`, `sym_script_actions.tsv`
  - `types*.txt` (layouts and enums)
  - `xref.txt`, `xref_frame.txt`, `hexdumps.txt`, `lua_script_actions_enum.txt`
- Convention in `types*.txt`: a method name printed with its full `sgg::Class::` prefix has an out-of-line function symbol, so it can be hooked. A bare method name exists only in type info: it was inlined or not linked into this DLL.

## 1. Size cross-check against upstream static_asserts

| Type | PDB sizeof | Upstream | OK |
|---|---|---|---|
| `sgg::GamePadHandler` | 0x14 | 0x14 | yes |
| `sgg::InputHandler` | 0x88 | 0x88 | yes |
| `sgg::Player` | 0xD0 | 0xD0 | yes |
| `sgg::PlayerManager` | 0x30 | 0x30 | yes |

All member offsets that upstream uses match the PDB. The only cosmetic difference: upstream's `DeadZoneIndex` at +4 is really `float DeadZoneSize`.

## 2. Layouts (DX12 `x64` and Vulkan `x64Vk` are identical for every type below)

```
sgg::GamePadHandler (0x14)
  +0x00 bool bIsConnected   +0x01 bool HasRecievedInput   +0x02 EControllerIndex::Enum(u8) mControllerIndex
  +0x04 float DeadZoneSize  +0x08 int Directions  +0x0C int PrevDirections  +0x10 bool mStateOverrided
sgg::InputHandler (0x88)
  +0x00 Vector2 _prevSearchDirection  +0x08 KeyboardHandler(1)  +0x09 MouseHandler(1)  +0x0C GamePadHandler _gamePadHandler
  +0x20 float _repeatDelay  +0x24 bool UsingMouse  +0x25 bool UsingDirectControl  +0x28 sgg::Cursor _Cursor (0x2C)
  +0x54 EControllerIndex mControllerIndex  +0x58 Vector2 LeftStickLocation  +0x60 Vector2 CursorTarget
  +0x68 Vector2 PrevRightStickLocation  +0x70 eastl::vector<RemappableControlState> State
  static EControllerIndex MouseControllerIndex (data, x64 RVA 0x6B1E1F)
sgg::Player (0xD0)
  +0x00 mWasAnyInputGiven +0x01 mAllowInput +0x02 mIsConnected +0x03 mPauseRequested +0x04 mControllerIndex
  +0x08 u64 mIndex  +0x10 Vector2 mCursorLocation  +0x18 PlayerUnit* pActiveUnit  +0x20 sgg::PlayerAI* pAI
  +0x28 EntityLinkedObject<Thing> mUseTarget  +0x38 hash_set<string> mInputBlocks  +0x68 mSecondsUntilNextLoad ... (rumble)
sgg::PlayerManager (0x30): +0x00 vector<InputHandler*> mInputs, +0x18 vector<Player*> mPlayers; static INSTANCE
sgg::PlayerUnit (0x570) : sgg::Unit (0x560); +0x560 unique_ptr<sgg::PlayerUnitInput> pUnitInput
sgg::PlayerUnitInput (0x88): +0x00 PlayerUnit* pOwner, +0x08 bool mCanMove, +0x0A mUsingMouse, +0x0B mUsingDirectControl,
  +0x20 Vector2 mMoveTarget, +0x28 PlayerPathfinding*, +0x30 Target mAttackTarget, +0x50 mLockTarget, ...
sgg::Unit: +0x380 Player* pPlayer, +0x388 bool mAllowInput, +0x3B8 float mGoalAngle, +0x3E8 UnitAI mAI, +0x3F8 WeaponArsenal mArsenal
sgg::InputSystemImplSDL (0x20): +0x00 KeyBoardState*, +0x08 MouseState*, +0x10 sgg::GamePadState* mGamepadSate, +0x18/+0x1C w/h
sgg::GamePadState (0x17E8)         <-- per-frame gamepad state for ALL controller slots (SDL backend)
  +0x000 int  mCurrentPressedButtonCount[5]
  +0x014 int  mPreviousPressedButtonCount[5]
  +0x028 sgg::Button mCurrent [5][76]     // [controllerSlot][GamepadButtonId]  (PDB prints it as Button[76][5])
  +0xC08 sgg::Button mPrevious[5][76]
sgg::Button (8): +0 bool mState, +4 float mValue
sgg::PlayerAI (0x110, has vtable): pOwner, mMoveTarget, mCursorTarget, mEnemyTarget, ... (type info only, see 4c)
```

Enums:
- `sgg::GamepadButtonId`: 0 LeftStickX, 1 LeftStickY, 2 RightStickX, 3 RightStickY, 4..31 Axis4..31, 44 Start, 45 Select, 46 Left, 47 Right, 48 Up, 49 Down, 50 A, 51 B, 52 X, 53 Y, 54 L1, 55 R1, 56 L2, 57 R2, 58 L3, 59 R3, 60 Home, ... 76 Max.
- `EControllerIndex`: One=0, Two=1, Three=2, Four=3, None=4, Max=5.
- `RemappableControlState`: IsDown=2, WasPressed=4, WasReleased=8.
- `DeviceType`: Mouse=0, KeyBoard=1, GamePad=2.

Game controls are `sgg::Controls::<Name>` statics of type `RemappableControl` (0xB0). Each carries `+0xA0 GamepadButtonId GamepadButton`. The controls are Up/Down/Left/Right, AutoLock, Use, Gift, Reload, Emote, Pause, Codex, Rush, Attack1/2/3, Shout, AdvancedTooltip, Assist, Select, Confirm, Cancel, Menu*.

## 3. Evidence: the per-frame input path

Backend: **SDL2 GameController** (`sgg::SDL2_GamePad` holds `_SDL_GameController*`; imports `SDL_GameControllerGetButton/GetAxis/Update/...`). The engine also links The Forge's **gainput** path (`InputSystemImpl`, `getBoolForCurrentStateTF`, imports `XInputGetState`), selected by `sgg::ConfigOptions::UseNativeGaInput`. In that mode the setter only accepts controller index 0 (`setBoolForCurrentState`: `cmp r9d,1; jge ret`). So multi-pad coop requires the SDL path. No Rewired and no SteamInput API (only `s_steamControllerHandles` statics).

Call graph, from direct-call xrefs (`out/x64/xref*.txt`):

```
sgg::App::Update (0x3AF50)
 ├─ +0x1D0 sgg::InputSystemImplSDL::Update (0x363E60)
 │     ├─ +0x43D sgg::KeyBoardState::Update
 │     └─ +0x546 sgg::GamePadState::Update (0x362AF0)  -> per pad: ReadButtons(_SDL_GameController*, slot)
 └─ +0x307 sgg::ScreenManager::Update (0x191140)
       └─ +0x105 sgg::PlayerManager::HandleInput(float) (0x2101D0)
             ├─ +0xA8  sgg::InputHandler::HandleInput(float) (0x17DDD0)   [per input handler]
             │     ├─ HandleCursor -> FreeFormSelect
             │     ├─ +0x46 sgg::GamePadHandler::Handle(EControllerIndex) (0x17D2A0)
             │     └─ +0x11F sgg::InputHandler::GetState(RemappableControl*) (0x17EFC0)
             └─ +0x123 sgg::Player::HandleInput(float, InputHandler*) (0x20CB90)   [per player]
                   ├─ CheckControlHotSwap, ShouldOpenPauseScreen, GetStickValue, Unit::MoveInput(Vector2*,...)
                   └─ +0x8B7 sgg::PlayerUnitInput::HandleInput(float, InputHandler*) (0x2E3310)
                         ├─ CheckWeaponControl, CheckWeaponInput
                         ├─ AttemptFireWeapon -> ReticleMovement, CalcTargetInfo, UpdateLock, Unit::SetGoalAngle
                         └─ DirectMovement (uses InputHandler::GetDirection) -> Unit::MoveInput(float,float,bool,float)
```

Hand-decoded functions (bytes in `out/x64/hexdumps.txt`):

- **`sgg::GamePadState::Update`** begins with `memcpy(mPrevious, mCurrent, 0xBE0)` and copies the counts. It then does `memset(mCurrent, 0, 0xBE0)`, zeroes the current counts, and loops over `sgg::GamePad::s_gamePads` calling `ReadButtons(pad, i)`. The result: every frame, all 5 slots roll Current into Previous and are cleared. Only slots that belong to a physical pad get refilled.
- **`getBoolForCurrentStateSDL(DeviceType, uint32 button, int32 slot)`**: for GamePad with `slot < 5` it returns `((InputSystemImplSDL*)pInputSystem)->mGamepadSate->mCurrent[slot][button].mState`. The float variant reads `.mValue` (`[state + (slot*76+btn)*8 + 0x2C]`). The Previous variants read `+0xC08`.
- **`getAnyKeyDownInCurrentState(GamePad, slot)`** returns `mCurrentPressedButtonCount[slot]`.
- **`sgg::GamePadHandler::Handle(this, idx)`**:
  ```
  if (mStateOverrided) { mStateOverrided = false; ResetValues(); }
  if (!IgnoreGamepads && !HasRecievedInput)
      HasRecievedInput = getAnyKeyDownInCurrentState(GamePad, mControllerIndex) > 0
                         || GetStickValue(...) != 0
  ```
- **`sgg::GamePadHandler::ResetValues`** is the only direct caller of `setBoolForCurrentState` (buttons 50..64) and `setFloatForCurrentState` (axes 0..5). LTCG specialised `setBoolForCurrentState` to always store `false`, so it cannot be used to press a button.
- **Where `mStateOverrided` is read or written:** read and cleared only in `GamePadHandler::Handle`. The writers are `InputHandler::OverrideGamePadState(GamepadButtonId, bool|float)`, `OverrideGamePadState(void*)`, `OverrideControlState(RemappableControl*, RemappableControlState)`, `OverrideCursorLocation(Vector2*)` and `GamePadHandler::SetState/SetValue/OverrideGamePadState`. **None of them has a function symbol in the shipping DLL**: they are inlined or dead-stripped. Their only visible client was `sgg::PlayerAI::CreateInput(float, InputHandler*)`, which is also absent. The engine's own design is "an AI writes the gamepad state of its handler's slot, and `Handle()` wipes it the next frame". That validates the approach, but the helpers are not callable.
- `gamePadConnectedForIndex` always returns false on the SDL path (it is a gainput-only check). `getGamePadNameForIndex` and `InputHandler::SetVibrationEffect` bounds-check `slot < 5` and `slot < s_gamePads.size()` and null-check the pad. So a slot with no physical pad is safe for them: they return the default name / false.

## 4. Answers

### a. How a gamepad is read each frame
`App::Update` → `InputSystemImplSDL::Update` → `GamePadState::Update` rolls Current into Previous, clears, then fills slot *i* from `s_gamePads[i]` via SDL (`ReadButtons`). Later in the same `App::Update`, `ScreenManager::Update` → `PlayerManager::HandleInput` → for each handler, `InputHandler::HandleInput` → `GamePadHandler::Handle(slot)`. All consumers (`GetState`, `GetStickValue`, `CheckDirectionsAndApplyDeadZone`, `GetDirection`, `PlayerUnitInput::*`) read the global `sgg::GamePadState` at `[slot = GamePadHandler.mControllerIndex]`. Some reads go through `get{Bool,Float}For{Current,Previous}StateSDL`. Others are inlined directly on `pInputSystem` (for example `InputHandler::GetState+0x5A`, `GamePadHandler::GetStickValue+0x22`).

`mStateOverrided` is read and cleared only in `GamePadHandler::Handle`. Every writer was inlined or stripped (see section 3).

### b. Recommended injection point
**Write the remote player's state directly into an unused controller slot of `sgg::GamePadState`, from a post-hook on `sgg::GamePadState::Update`, and point P2's handler at that slot.**

1. Pick a *virtual slot* `V` that no physical pad occupies. Use `3` (`EControllerIndex::Four`), or `max(connected pads, 1)` up to 3. Do not use 4 (`None`). Assign it with the upstream mechanism: `PlayerManagerExtension::AssignGamepad(1, V)` sets `InputHandler._gamePadHandler.mControllerIndex` (+0x0C+0x02). Also check `InputHandler.mControllerIndex` (+0x54), which upstream does not touch.
2. Detour **`sgg::GamePadState::Update`** — `void __fastcall (sgg::GamePadState* this)`; x64 RVA `0x362AF0`, x64Vk RVA `0x390650`; it has one caller. After calling the original:
   ```
   Button* cur = (Button*)((u8*)this + 0x28) + V*76;
   cur[0].mValue = lx; cur[1].mValue = ly; cur[2].mValue = rx; cur[3].mValue = ry;  // + Axis4/5 = triggers (to verify)
   for each button b in 44..60: cur[b].mState = bit(b); cur[b].mValue = bit ? 1.f : 0.f;
   *(int*)((u8*)this + 4*V) = number of pressed buttons;   // mCurrentPressedButtonCount[V]
   ```
   Previous state and edge detection (WasPressed/WasReleased) come for free, because the next `Update` memcpy's Current into Previous for all 5 slots before clearing.
3. Leave `mStateOverrided` **false**. If it is set, `Handle()` would `ResetValues()` and wipe the injected values before the reads.

Why this point:
- It is the single source that every inlined and non-inlined reader uses.
- It runs strictly before `PlayerManager::HandleInput` within the same `App::Update` (call offsets +0x1D0 vs +0x307).
- The hook receives the `GamePadState*` as `this`. That avoids `SymFromName("pInputSystem")`, which is **ambiguous**: there are two data symbols with that name (`InputSystemImpl*` and `sgg::InputSystemImplSDL*`).
- It is the same mechanism the engine's own PlayerAI used.
- The charge, dash, weapon-aspect and boon logic all run unmodified.

The symbol exists in both builds with identical layouts (section 5).

Alternatives:
- **Pre-hook `sgg::PlayerManager::HandleInput(this, float)`** (x64 `0x2101D0`, Vk `0x2103C0`) and write the same slot there. Equivalent ordering, but you then have to find the state through `pInputSystem` (the `sgg::InputSystemImplSDL*` one, +0x10).
- **Hook `get{Bool,Float}For{Current,Previous}StateSDL` for slot V.** Not sufficient on its own, because several readers inline the array access.
- **Hook `sgg::Player::HandleInput` / `sgg::PlayerUnitInput::HandleInput` for P2's player** to adjust aim. Use this together with the main approach, not instead of it (see risks).

Network payload to match: a 17-bit digital mask (GamepadButtonId 44..60), plus LS x/y, RS x/y and L2/R2 as floats or int16. Apply one remote frame per local frame from a small jitter buffer. Latch press-release pairs that fall between local frames, so short taps are not lost. If the remote player uses keyboard/mouse, have the *sender* resolve its `Controls::*` states into the gamepad buttons those controls map to, plus its move vector (`InputHandler::GetDirection`) and aim angle.

### c. AI / "move to" / "fire" command paths without input
- `sgg::Player::pAI` (`sgg::PlayerAI*`, +0x20) and `sgg::PlayerAIRandom` exist **only as type info and static data**. None of `PlayerAI::*` (`CreateInput`, `SetStickVectors`, ...) is in the shipping DLL. Not usable.
- Usable engine paths with symbols:
  - `sgg::PlayerUnit::MoveTo(Vector2*, Thing*, float, float, bool, float, float, TargetMode, ScriptArgs*, float)` (x64 0x2E2810) and `sgg::Unit::MoveTo` — pathing move (PlayerPathfinding).
  - `sgg::Unit::MoveInput(Vector2*, float, bool, float)` (0x2EB690) and `(float, float, bool, float)` (0x2EB7B0) — what DirectMovement feeds.
  - `sgg::PlayerUnit::StopMoving` (0x2E27F0), `sgg::Unit::Stop`.
  - `sgg::Unit::SetGoalAngle(float)` (0x2EDA70), `sgg::Thing::TeleportTo(Vector2*, bool, bool)` / `sgg::Unit::TeleportTo`.
  - `sgg::Weapon::RequestFire(float, Vector2, Thing*, bool, Vector2)` (0x81250), `sgg::Weapon::Fire(FireRequest*)`.
  - `sgg::PlayerUnitInput::AttemptFireWeapon(InputHandler*, Weapon*, bool, float)`.

  These bypass input, but you would have to reproduce the charge, dash and combo logic yourself. That is the "event replication" fallback done natively.

### d. Lua-level fallback (engine script functions)
The Lua globals are the names of `enum sgg::ScriptEnums::Action` (full list in `out/x64/lua_script_actions_enum.txt`). Usage in `Content/Scripts/*.lua` confirms this (e.g. `FireWeaponFromUnit({ Weapon=..., Id=..., DestinationId=..., FireFromTarget=true })`).

Relevant ones:
- **Movement:** `Move`, `Track`, `Stop`, `Halt`, `Shift`, `Teleport`, `ApplyForce`, `ApplyUpwardForce`, `LockMovement`, `UnlockMovement`, `ToggleMove`, `SetGoalAngle`, `SetAngle`, `AngleTowardTarget`, `IsMoving`, `CanMove`, `GetLocation`, `GetAngle`, `GetVelocity`.
- **Weapons:** `FireWeaponFromUnit`, `ReloadWeapon`, `OverrideWeaponFire`, `CancelWeaponFireRequests`, `EndRamWeapons`, `EquipWeapon`, `UnequipWeapon`, `SwapWeapon`, `RunWeaponMethod`, `SetWeaponProperty`, `GetWeaponChargeFraction`, `ApplyEffectFromWeapon`.
- **Input and control:** `IsControlDown`, `ToggleControl`, `AddInputBlock`, `RemoveInputBlock`, `IsInputAllowed`, `NotifyOnControlPressed`, `NotifyOnControlReleased`, `NotifyOnPlayerInput`, `GetControllerIndex`, `GetMouseControllerIndex`, `SwitchActiveUnit`.
- **Other:** `SetAnimation`, `SetUnitProperty`, `SetThingProperty`, `SpawnObstacle` (a target object for `Teleport`/`Move` by coordinates).

`sgg::PlayerUnit::RunScriptAction(Action, ScriptArgs*)` overrides action handling for player units.

### e. Risks and unknowns (need a running game)
1. Axis conventions: value range and Y sign of `mValue` for LS/RS, whether stick and trigger directions are also mirrored into `mState`, and which `Axis4`/`Axis5` are the triggers. Calibrate by logging `mCurrent[0][0..76]` while using a real pad in slot 0.
2. Whether `PadButtonL2/R2` (56/57) or the trigger axes drive Hades' controls. Check `Controls::*.GamepadButton` at runtime, or default-map from the sender.
3. **Aiming with mouse:** the gamepad path aims by facing/left stick plus auto-lock (`FindLockTarget`, magnetism). A mouse-aiming remote player may need an extra hook, for example calling `Unit::SetGoalAngle` before `PlayerUnitInput::AttemptFireWeapon` for P2, or driving P2's handler in `UsingMouse` mode through cursor fields (`InputHandler+0x24/+0x28/+0x60`, `Player+0x10`).
4. `Player::CheckControlHotSwap` and the static `InputHandler::MouseControllerIndex` could hand the local keyboard/mouse to P2, or flip P2 to mouse mode. Make sure P2 is never the mouse handler.
5. `GamePadHandler.bIsConnected` and `Player.mIsConnected` for a slot with no `s_gamePads` entry: what sets them, and whether a "controller disconnected" pause appears for P2. Pad name/vibration helpers are bounds-safe (see section 3).
6. Physical pads occupy slots by `s_gamePads` order *(inferred)*. Plugging in a 4th pad would collide with V=3.
7. That `App::Update` calls the input update and `ScreenManager::Update` in this order on every path (it is called twice from `UpdateAndDraw`) *(inferred from call offsets)*.
8. Determinism: the same input on two machines diverges (RNG, hit timing). This is why DESIGN keeps the 20 Hz position/facing correction.
9. `UseNativeGaInput=true` (gainput path) would break the approach, because that path supports pad index 0 only. Verify that the flag is false on the target installs (RVA in section 5).

## 5. Vulkan build (`x64Vk/EngineWin64sv.dll` + `.pdb`)
All recommended symbols exist and every layout above is identical (`sgg::GamePadHandler`, `sgg::InputHandler`, `sgg::Player`, `sgg::PlayerAI`, `sgg::PlayerManager`, `sgg::PlayerUnit`, `sgg::PlayerUnitInput`, `sgg::GamePadState`, `sgg::InputSystemImplSDL`, `sgg::Button`). Function sizes are identical. Only the RVAs differ, so always resolve by name.

| Symbol | x64 RVA | x64Vk RVA |
|---|---|---|
| sgg::GamePadState::Update | 0x362AF0 | 0x390650 |
| sgg::InputSystemImplSDL::Update | 0x363E60 | 0x3919C0 |
| sgg::PlayerManager::HandleInput | 0x2101D0 | 0x2103C0 |
| sgg::Player::HandleInput | 0x20CB90 | 0x20CD80 |
| sgg::PlayerUnitInput::HandleInput | 0x2E3310 | 0x2E41F0 |
| sgg::PlayerUnitInput::AttemptFireWeapon | 0x2E4BF0 | 0x2E5AD0 |
| sgg::GamePadHandler::Handle | 0x17D2A0 | 0x17D490 |
| sgg::InputHandler::HandleInput | 0x17DDD0 | 0x17DFC0 |
| sgg::PlayerManager::AssignController | 0x210130 | 0x210320 |
| sgg::Unit::MoveInput (Vector2*) | 0x2EB690 | 0x2EC570 |
| sgg::Unit::SetGoalAngle | 0x2EDA70 | 0x2EE950 |
| getBoolForCurrentStateSDL | 0x364660 | 0x3921C0 |
| sgg::ConfigOptions::UseNativeGaInput (bool) | 0x1A18996 | 0x1A58A66 |
| pInputSystem (sgg::InputSystemImplSDL*) — name is ambiguous | 0x2523458 | 0x25637A0 |

## 6. Recommendation
Implement `input/` as follows:
- One Detour on `sgg::GamePadState::Update`. After the original runs, write the remote frame into `mCurrent[V]` and `mCurrentPressedButtonCount[V]`.
- P2's `InputHandler` gets gamepad slot `V`. Keep `mStateOverrided` false.
- Add a debug dump of slot 0, used in the first runtime test to calibrate axes and buttons (risks 1 and 2).
- Then test aim fidelity (risk 3) and add the `SetGoalAngle`-before-fire hook only if it is needed.

Keep the Lua event-replication path (section 4d) as the fallback if the runtime test fails.
