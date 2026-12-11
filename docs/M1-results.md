# M1 results: connection + puppet hero (implementation, 2026-12-09)

Same machine and game build as M0 (Steam build 10929685, menu `v1.38290`).
In-run behaviour was verified later the same day: see "In-run verification" at the end;
the in-run test plan is `docs/M1-test-plan.md`.

## Summary

| Item | State | Evidence |
|---|---|---|
| 1 Engine-Lua shim | done, verified | `[shim] engine Lua API: all 33 symbols resolved from the engine PDB` on x64 and x64Vk; `HadesOnline.dll` imports no Lua DLL (dumpbin: WS2_32, WINMM, SHELL32, ole32, KERNEL32); net_selftest binds the same table to real Lua 5.2 and checks the all-or-nothing bind |
| 2 CoopMod port | done; native verified at load, in-run NOT verified | `[coop] all 15 engine symbols resolved`; `Coop*` registered in every Lua state; TN_CoopMod removed by deploy (`removing previous deployment (55 files; 42 of them TN_CoopMod)`) |
| 3 Remote input | done; hook verified at the main menu, injection/capture NOT verified in a run | `detour installed on sgg::GamePadState::Update at 0x7ffb12bc2af0` (x64) / `0x7ffb2d740650` (x64Vk); `calls=... (+450 in 5.0 s)` every 5 s; net_selftest [4] covers wire format, redundancy, jitter, injection into a fake GamePadState, demo driver, echo loop, routing |
| 4 Session + menu | partial | handshake/version/timeout/restore pass in net_selftest [5]; in game "Online" is listed in Select gamemode and Host reaches `Hosting on UDP port 27016: waiting for peer...` on x64 and x64Vk; **the Online page renders without its layout** (see below) |
| 5 Tooling | done | `package.ps1` builds `dist\HadesOnline-0.1.0.zip` (68 files, no flags); its `install.ps1` installed/uninstalled a fake game folder cleanly and refused to overwrite a foreign `x64Vk\HadesModCore.dll` |

## 1. Engine-Lua shim

* `native/src/lua/LuaApi.{h,cpp}`: table of 33 function pointers (`lua_gettop` ...
  `lua_pcallk`, `luaL_loadbufferx`). The header redefines every API name we use as a
  macro that calls through the table, so code keeps the usual spelling; any Lua
  function not in the table is a link error (HadesOnline.dll links no Lua library).
* Bound in the first `HadesModLuaCreated` from `IModApi::GetSymbolAddress`.
  All-or-nothing: if a symbol is missing, the log lists it (`[shim] FATAL ...`),
  no Lua function is registered, no hook is installed, the game runs vanilla
  (tested in net_selftest by hiding `lua_next`).
* `net_selftest` binds the table to the real `lua52.dll` (`tests/LuaApiReal.cpp`)
  and also binds by name through `GetProcAddress`.

## 2. CoopMod merged

* Native `native/src/coop/` (copyright headers kept, changes marked `HadesOnline:`):
  `HookTable` reports missing symbols; `LuaFunctionDefs` uses the shim and never
  raises (bad argument / missing symbols -> `false, "message"`); the EASTL vector is
  replaced by a 3-pointer layout view (`interface/EastlVector.h`, static_assert
  0x18) instead of vendoring EASTL. `Coop*` names and results unchanged.
* Lua `mod/HadesOnline/scripts/coop/` = upstream `game/scripts` with these
  `-- HadesOnline:` changes:
  * `init.lua`, `CoopMenu.lua`: header note only (not loaded);
  * `GamemodeInit.lua`: `CoopCamera.InitHooks()` disabled (each PC follows its own hero);
  * `config.lua`: `P2GodMode = true` (puppet takes no damage here);
  * `CoopPlayers.lua`: puppet heroes are created through `HadesOnlineCreatePuppetHero`
    (remote loadout) when present;
  * `hooks/MenuHooks.lua`: menus opened in the puppet's context are skipped
    (dialogue still runs, without handing menu control to the virtual pad);
  * `hooks/UseHooks.lua`: the puppet never picks up loot/consumables (no item sync in M1).
* The control schema keeps upstream's `TN_Coop:control` temp data: player 1 = this
  PC's device, player 2 = `Gamepad` on virtual slot 3.

## 3. Remote input (native `native/src/input/`)

* `EngineInput.cpp`: Detours hook on `sgg::GamePadState::Update`, resolved by name.
  After the original: optional frame callback (native tick, see 4), capture,
  calibration log, receive, inject. Fault-isolated with SEH (a fault disables
  remote input and is logged once; the original always runs).
* Frame `{seq, move, aim, triggers, buttons (GamepadButtonId 44..75), flags}`.
  Wire: 64 bytes, first byte 0xC1 (never a msgpack first byte, so
  `net/Slots.cpp` routes it natively and OnlinePoll never sees it), version,
  playerId, count, 3 frames newest first (20 bytes each).
* Jitter buffer: start at depth 2, hold on underrun, skip lost after 2 ticks,
  hard cap 8, soft drain back to target, taps of dropped frames OR-ed in.
* Capture: gamepad player = copy of the local handler's pad slot; keyboard/mouse
  = `sgg::InputHandler::GetState` on the local handler for Up/Down/Left/Right and 10
  action controls, buttons mapped through `RemappableControl.GamepadButton`
  (+0xA0); mouse aim = `Player.mCursorLocation - hero location` when
  `InputHandler.UsingMouse`. **Needs in-run calibration**: axis scale/Y sign,
  trigger ids, mouse-aim coordinate space (`kMouseAimYSign`).
* Injection writes `mCurrent[V]` + `mCurrentPressedButtonCount[V]` only;
  `mStateOverrided` is never touched; a local pad on slot V is refused.
* Demo driver (`demo.flag`): 24 s cycle idle / walk-up / walk-circle / dash /
  attack / special / cast, buttons from `sgg::Controls::*`, each phase logged.
  Echo mode (`echo.flag`, `delay_ms=`, `loss_pct=`, `port=`): ENet on 127.0.0.1:27019
  inside the process. Calibration (`calibrate.flag` or `OnlineInputCalibrate`).
  Both demo and echo only inject after Lua enables input (puppet exists).
* Lua surface: `OnlineInputEnable(capture, inject)`, `OnlineInputConfigure{slot,
  playerId, axisScale, axisYSign, triggerAxisL/R, triggerScale, jitterDepth}`,
  `OnlineInputCalibrate(on)`, `OnlineInputStats()`.

## 4. Session and menu

* `scripts/net/Session.lua`: Idle -> Hosting/Connecting -> Handshake -> Connected
  -> Lost / Error; Hello/Welcome/Reject with protocol, mod version, game build
  (FNV-1a of `Content\Scripts\checksums.txt`, so DX and Vulkan players match),
  variant (informative); timeouts (connect 10 s, handshake 5 s, heartbeat 1 s,
  peer 20 s); state saved with `OnlineStash` and restored after a Lua rebuild.
* `scripts/net/Menu.lua`: "Online" via `MainMenuAPIAddGamemode`; Host / Join (from
  `config.lua`) / Back (cancel button) / status text; "Offline test" button only
  with demo/echo flags; on Connected -> `SetTempRuntimeData("Gamemode","Online")`,
  `TN_Coop:control`, `MainMenuOpenProfiles()`.
* `scripts/net/SyncHero.lua` (Online gamemode only): input on/off, Loadout
  (reliable), HeroSnap 20 Hz, drift correction (deadband 24, factor 0.3, teleport
  above 300; all in `config.lua Sync`). **Not verified in a run.**

### Findings in game (these changed the design; DESIGN.md 6.1 has a dated note)

1. **Loader-Lua errors kill the game.** A first build called `pcall(ModRequire,
   "../../config.lua")`; ModRequire saw a C caller, raised `luaL_error` from the
   loader's Lua copy, and the game died: `Faulting module HadesModCore.dll,
   0xc0000409, offset 0x1ebec`. Fix: never call loader functions in a way that can
   raise; user-editable files go through `OnlineLoadModFile` (engine
   `luaL_loadbufferx`, returns errors). A runtime error inside a ModRequire'd file
   instead shows the game's **Bug Reporter** window (seen once with
   `Menu.lua:142: attempt to call global 'OnMenuOpened' (a nil value)`).
2. **Engine trigger functions are missing in the first Lua state.** Log:
   state #1 `OnMenuOpened=no OnAnyLoad=no OnPreThingCreation=no OnUsed=no`,
   state #2 (the one that shows the menu) `=yes`; `update=no` in both (Main.lua
   defines it later). `scripts/net/Deferred.lua` runs such calls when the global
   gets defined (temporary `__newindex` on `_G`, chained, removed when idle).
3. **`update()` is not called at the main menu.** The wrapper was installed
   (`[tick] installed on update() (update() defined)`) but in ~100 s at the menu
   it never ran. Now `HadesOnline.dll` calls the Lua global
   `HadesOnlineNativeTick()` from the input hook every >=30 ms; a Detours hook on
   the engine's `lua_close` drops the state pointer first
   (`[tick] engine lua_close(...): native tick paused until the next Lua state`,
   seen between state #1 and #2). Evidence: `[tick] alive: 950 ticks so far
   (calls from update(): 0, native: 950)`.
4. **Globals are saved.** The game's `Save()` serializes every non-function
   global; all mod state lives in module-local tables, only functions are global.
5. **Menu page layout (open).** Both via the real path (mouse clicks on
   Select gamemode -> Online, foreground-checked SendInput) and via `menutest.flag`,
   the page is created, buttons/status exist and work from Lua, but the
   definitions are not applied: texts appear at the top-left corner, no backdrop,
   title or positions, and the Gamemode box stays visible. `Hades.log` shows that
   `ScreenData::ReadXml` resolves the path against `Content\Game\` (failed opens
   for `../Content/Mods/...` and absolute paths were logged; `../Mods/...` was not,
   so that file is found). The sjson is a copy of upstream's
   `ControllerSelectionMenuScreen.sjson` structure. Upstream's own Co-op page was
   never seen working on this build either (M0). Not resolved; for the architect.
   Workaround for tests: `deploy.ps1 -MenuTest` (opens the page and presses Host
   10 s after start, no input needed). A real Join needs the page to be usable or
   a similar switch.
6. **Firewall**: no prompt appeared when hosting on `*:27016`; Windows already has
   inbound Allow rules (Domain, Private, Public) for `x64\Hades.exe`,
   `x64Vk\Hades.exe` and `x86\Hades.exe` (read with `Get-NetFirewallApplicationFilter`,
   probably created by Steam). On another PC the user may have to allow Hades.exe
   (private network) when hosting.
7. Computer-use input could not be used with Hades focused (every action aborted
   as "user interrupt", likely because the game moves the cursor); clicks were sent
   with a PowerShell `SendInput` script that checks the foreground window before
   every event. M0's "arrow keys ignored" is consistent with this.
8. Using `open_application` on the Steam URL closed the running game cleanly
   (`Shutting down` in Hades.log) — do not use it while a test instance runs.

### Resolution of finding 5 (architect, 2026-12-09 19:15)

Cause: the root key of a screen-definition sjson must equal the file's base name.
`OnlineMenuScreen.sjson` still had upstream's root key `ControllerSelectionMenuScreen`,
so the engine found the file but applied nothing. After renaming the root keys to
`OnlineMenuScreen` / `OnlineMenuScreenDev`, a `-MenuTest` run on x64 shows the page
laid out correctly: backdrop panel, title "HADES ONLINE", status text
"Hosting on UDP port 27016: waiting for peer...", Host and Join buttons at their
positions (screenshot checked). Not yet re-checked on x64Vk or through real mouse
clicks on Select gamemode -> Online.

## Game runs (both clean, main menu only)

```
x64 (pid 9748 / 12220 / 9432 / 384), x64Vk (pid 2980):
[shim] engine Lua API: all 33 symbols resolved from the engine PDB (e.g. lua_pcallk=00007FFB12BD8440)
[coop] all 15 engine symbols resolved
[input] keyboard/mouse synthesis available (PlayerManager::Instance=... InputHandler::GetState=..., 14/14 controls)
[input] detour installed on sgg::GamePadState::Update at 0x7ffb12bc2af0 (trampoline ...)        (Vk: 0x7ffb2d740650)
[tick] lua_close hooked; native tick every 30 ms via HadesOnlineNativeTick()
[lua] [menu] gamemode 'Online' registered with MainMenuAPIAddGamemode
[input] GamePadState::Update calls=4494 (+450 in 5.0 s) source=network capture=0 inject=0 slot=3 ...
[lua] [menu] Host pressed / [net] hosting on *:27016 (max 8 peers) / [session] Idle -> Hosting
[lua] [menu] status: Hosting on UDP port 27016: waiting for peer...
```
Every process was closed with `WM_CLOSE` (clean `Shutting down`); `Profile1*.sav`
and `Profile2*.sav` hashes unchanged (228274EE..., 68D6F2BC...). No profile was
entered.

## net_selftest (exit 0)

```
[0] engine-Lua shim: hiding lua_next -> bind refused; all 33 symbols resolved by name
[1] codec ... [2] ENet transport ... [3] SelfTest.lua PASS          (as in M0)
[4a] wire: 64-byte packet, 7 malformed rejected, 20000 fuzzed packets without crash
[4b] bursts of 2 lost packets: lost 0; bursts of 3: lost 49 (expected 49);
     20% random loss: lost 29 == unrecoverable 29, in order
[4c] 0..3 ticks random delay: 1997 frames in order, lost 0; sender 2x faster: max depth 5,
     taps 199/200; underrun holds; seq jump resets
[4d] injection: slot 3 written, other slots and mPrevious untouched, round-trip with 2 axis configs
[4e] demo: 24 s cycle, 7 phases, buttons per phase
[4f] echo: 240 packets (23 dropped artificially), 232 frames injected, all equal to earlier
     local frames, avg latency 133 ms for 80 ms configured
[4g] session slot: 120 raw packets each way, 118 injected, exactly 1 Lua message reaches OnlinePoll
[4h] keyboard/mouse merge rules
[5] session: Connected in 15 ms (host=1, guest=2); HeroSnap delivered; RTT; restore in a new
    Lua state -> Connected; host Leave -> guest Lost (peer left); 3 mismatches rejected
    (protocol / mod / build); handshake timeout 610 ms; connect timeout 812 ms
[6] 47 mod Lua files compile; OnlineLoadModFile loads config.lua and rejects bad paths
RESULT: PASS (50313 checks, 0 failed)
```

## Deployed state

`deploy.ps1` (no switches): loader in `x64` and `x64Vk`, `Content\Mods\TN_MainMenuAPI`,
`Content\Mods\HadesOnline` (64 files incl. manifest), no `*.flag`. TN_CoopMod is gone.

## In-run verification (2026-12-09, 19:22-19:49, this PC)

Test engineer session on save slot 2 only, x64 (5 game sessions) and x64Vk (1).
Synthetic input: `tools\dev\hd.ps1` (SendInput, foreground window checked before
every event; DPI-aware capture of the game window). Evidence: `docs\evidence\m1\`.
Slot 1 (`Profile1.sav`, `Profile1_Temp.sav`) hashes equal the 18:18 backup after
every session (last check 19:49).

| # | Item | Result | Evidence |
|---|---|---|---|
| 1 | Select gamemode -> Online page with the mouse | **verified** x64 and x64Vk; Host/Join/Offline test/Back all clickable; dev page buttons moved inside the panel (Offline test overlapped the frame) | `s1-*.jpg`, `s12-onlinepage-x64Vk.jpg`, `s12-after-back.jpg` |
| 2 | Slot 2 through the Online gamemode | **verified**; the game accepts the byte copy (shown with 95 escapes, same darkness). First click on the panel makes it active (`activeProfile` -> `Profile2`), second click loads. Loads into `DeathAreaBedroom` (House; Thanatos dialogue), the `_Temp` save is not used. After one House->courtyard transition the slot resumes in `RoomPreRun` | `s2-profiles.jpg`, `s2-after-select.jpg`, `s3-house.jpg` |
| 3 | Puppet creation | **verified after 2 fixes** (load crash, Lost session, below): second PlayerUnit created in RoomPreRun with green outline and its own HUD bar, game keeps running (20+ min total, no softlock), camera centred on the local hero (cursor at screen centre = hero world position exactly). Puppet damage not tested (no enemies in the courtyard) | `s5-demo-puppet-circle.jpg`, `echo-kbm-calib-frames.txt` |
| 4 | Demo driver | **verified after fix** (button mapping): walk-up moves up the screen (angle 90), circle is counter-clockwise analog (angle 38->77->116->158->197->236->278..., ~3 s/turn, ~500 units wide), 4 dashes, 6 attacks (SwordWeapon), 3 specials (SwordParry), 2 casts (RangedWeapon) | `demo-fire-log.txt`, `[drift]` lines 19:33:24-36 |
| 5 | No side effects of slot 3 | **verified**: no "controller disconnected" pause in any session; the local hero kept its keyboard/mouse (it moved independently of the demo puppet); the pause menu and Quit dialog work with the local keyboard/mouse | `s8-pause-menu.jpg`, `s9-quit-confirm.jpg` |
| 6 | Echo mode, keyboard/mouse synthesis | **verified after 3 fixes** (mouse aim space, iso diagonals, aim assist), with open aim issues (below). 120 ms and 150 ms/10 % loss: movement, dash, attack, special, cast all reproduced; jitter `lost` 1 of 2250 frames at 10 % loss, 0 at 0 % | `echo-kbm-fire-log.txt`, `echo-150ms-loss10-snap.txt` |
| 7 | Drift | **measured** (below); HeroSnap correction path exercised in echo mode (`-EchoSnap`): drift held at 12-25 units, 44 smooth corrections, 0 teleports | `echo-drift-120ms.tsv`, `echo-150ms-loss10-snap.txt` |
| 8 | Leaving | **verified after fix**: pause -> Quit -> OK returns to the main menu (puppet present); Online -> slot 2 loads again in the same process with a new puppet; WM_CLOSE from inside the run shuts down cleanly and the next start loads slot 2 | `s9-*.jpg` |

### Bugs found and fixed

1. **Crash while a save loads** (`FATAL EXCEPTION ... 0xc0000005`, Bug Reporter;
   `EngineWin64s.dll` RVA 0x3838B0 = `luaH_set`, reported from the map-loading
   thread right after `PreScriptLoad`; `crash1-load-race.txt`). Cause: the native
   tick (`HadesOnlineNativeTick` from the input hook, main thread) ran Lua in the new
   state while the engine's loader thread ran Lua in it. Fix: the native tick is
   OFF for every new Lua state; Lua switches it on with `OnlineNativeTick(true)`
   when `MainMenuScreen` opens or the Online page opens, the first `update()` call
   switches it off (`main.cpp`, `Ticker.lua`, `Menu.lua`). No crash in the 11 save loads after the fix (x64 and x64Vk).
2. **Offline test became `Lost` after the save loaded** (transport idle), so the
   puppet never got input. `Session:Restore()` keeps an offline test Connected
   (net_selftest [5] "offline restore").
3. **Demo/control mapping**: `sgg::Controls::Attack1` is the CAST (pad B, 51),
   `Attack2` the ATTACK (pad X, 52), `Attack3` the SPECIAL (pad Y, 53), `Rush` pad A
   (50). The demo's attack phase used to cast. Fixed in `EngineInput.cpp`.
4. **Mouse aim was constant** (`aim=(-0.82,0.57)` wherever the cursor was):
   `Player.mCursorLocation` is in screen space (1920x1080 virtual, e.g. (840,525)).
   Now `sgg::Cursor::GetWorldLocation` (on `InputHandler+0x28`, returns through the
   hidden pointer) is used: cursor right/up/left/down of the hero gives
   aim (1,0)/(0,1)/(-1,0)/(0,-1). World and screen axes are parallel (1 px = 1.108 units).
5. **Keyboard diagonals**: the engine walks a keyboard player at 26.57 deg for W+D
   (isometric), the synthesis sent 45 deg. `KeyboardMoveVector` now sends
   (0.894, 0.447) (net_selftest [4i]).
6. **The puppet ignores the right stick** and attacks in its facing direction.
   Added a receiver-side aim assist: while attack/special/cast is held in a frame
   with mouse aim, `sgg::Unit::SetCompleteAngle(puppet, angle)` before the engine
   handles input (`MouseAimFacing`, net_selftest [4i]).
7. **Quit to main menu keeps the run's Lua state**: SyncHero kept capturing and
   logged `GetLocation` errors every tick. Now remote input goes off when
   `MainMenuScreen` opens and stays off until the next map loads.
8. Smaller: Offline test button overlapped the dev page's frame; deploy `-EchoSnap`
   (HeroSnap path in echo mode), `-Goto <HouseMap>` and `-SlotGuard` dev switches.

### Calibration facts (engine values, x64 = x64Vk)

* Sticks: `mValue` in [-1, 1] (AxisScale 1.0); LS Y +1 = up on screen (AxisYSign +1).
  Stick reads are analog (circle is smooth). The engine copies LS into
  `InputHandler.LeftStickLocation` (+0x58) with the same sign.
* Buttons: dash = A(50), attack = X(52), special = Y(53), cast = B(51) (from
  `sgg::Controls::*.GamepadButton`; puppet weapons confirmed by `OnWeaponFired`).
  The cast fired from a pad button; triggers were not needed (no pad here to see
  whether L2/R2 also map).
* Keyboard/mouse synthesis (`[calib]`): W (0,1), D (1,0), S (0,-1), A (-1,0),
  W+D (0.894,0.447); LMB -> 0x100 (X), RMB -> 0x80 (B, this profile casts with RMB),
  Q -> 0x200 (Y), Space -> 0x40 (A). The puppet fires the same control as the
  local hero (weapon names differ only through upgrades: `LoadAmmoApplicator` vs
  `RangedWeapon`).
* World Y grows downwards; engine angle 0 = right, 90 = up; `Unit.mGoalAngle` is in radians.
* A mouse attack fires ~300 ms after the click on the local hero, a pad attack
  ~130 ms after the injected press; so at ~150 ms echo delay both fire together.

### Drift with input replication alone (echo 120 ms, no correction)

Offset hero - puppet at rest (`echo-drift-120ms.tsv`): start 124.5 units; after
walks W, D, A, W+D in open floor the offset changed 7-8 units each; walking S along
a wall changed it by 115 (the puppet, 124 units away, collided differently); a cast
moved only the puppet (different cast weapon) by ~50 each; dashes ~1. After 25 s:
offset 304. So: replication alone is accurate to <10 units per movement in open
space, but collisions and loadout differences cause 50-120 unit jumps. With the
HeroSnap path (deadband 24, factor 0.3) the drift stayed at 12-25 with 0 teleports;
the thresholds look right. While moving, the lag offset is ~speed x delay
(~80 units at 120 ms), below the 300 teleport distance.

### Open problems (for the architect)

* **Aim fidelity for mouse players** is only partly fixed: with the assist, sword
  attacks matched the hero within 0-10 deg in one run (0/90/174/270/27 -> 360/80/175/261/25)
  but in another run the first two attacks came out at 44 deg; the cast went to
  16/25/45 deg when the hero cast at 78/0 deg. Likely the pad auto-aim / lock-on
  (the Skelly dummy is a target) overrides the facing. Needs a decision: disable
  pad aim assist for the puppet, or a `RequestFire`/`AttemptFireWeapon` hook.
* `sgg::ProfileManager::MarkAsLastLoaded` does not get an `eastl::string*` in rdx
  (value 0x17) nor in rcx; the slot-guard's name check there never matched. The
  file-level guard (any write to `Profile1*.sav*` kills the game first) is what
  protected slot 1.
* After the first save written by this mod build, slot 2's profile card no longer
  shows "God Mode" (slot 1 still does). Not investigated (coop fork or the
  hero/puppet state in the save).
* Quit-to-menu keeps the run's Lua state with the coop hooks loaded; starting a
  vanilla game from that menu without a new Lua state was not tested.
* Puppet invulnerability (P2GodMode) not tested (no enemies in RoomPreRun).

### What the mod wrote into slot 2

The game's own save routine (`[guard]` log): `Profile2.sav` rewritten through a
temp file + `MoveFileExW`, with `Profile2.sav.bak`, `.bak1`, `.bak2` copies;
`Profile2.sjson(.bak)` (options). `Profile2_Temp.sav` untouched (2023). The save
now starts in `RoomPreRun` and contains `CurrentRun.Hero2` (puppet). `activeProfile`
was switched to `Profile2` by selecting the slot and restored to `Profile1` (original
bytes) at the end.

## Decision 7, God Mode label, Join path, package 0.2.0 (2026-12-09, 19:55-20:38, this PC)

Test engineer session, save slot 2 only (x64, 8 game sessions), dev slot guard on in
every session with a profile; `Profile1.sav` / `Profile1_Temp.sav` equal to the
18:18 backup after every session; `activeProfile` restored to `Profile1`. No sign of
anybody else using the PC (no input I did not send).

### Facing is owner-authoritative (DESIGN 6.1 decision 7)

* Wire version 2 (`VirtualPad.h`): the 20-byte frame carries `u16 facing`
  (2pi/65536, wraps) and flag `kFlagFacing` instead of the right-stick/mouse aim
  vector (dropped: the puppet ignores the right stick, nothing else used it).
  Still 64 bytes, 3x redundancy. Session protocol 2 (`Session.lua`): a 0.1.0 peer is
  rejected at the handshake; a version-1 input packet is rejected and logged
  (`[input] rejected input packet ... version byte 1, ours 2`).
* Sender (`EngineInput.cpp GatherLocal`): the local hero's `Unit.mGoalAngle`
  (+0x3B8, radians) read before the engine handles input, i.e. after its own input
  and aim assist. Each frame pairs the PREVIOUS tick's input with this facing
  (`InputModule::PairWithFacing`), so a press travels with the angle it produced.
  Mouse players: on an attack/special/cast press the facing is latched to the goal
  angle of the first frame after the press for 400 ms (not for presses held > 150 ms).
  Found in game: a mouse sword click sets the goal to the cursor aim (90.0), the
  engine then turns the hero to 81.5-82.3 during the wind-up and fires at 90 ~230 ms
  after the click; the pad-driven puppet fires ~130 ms after the press, inside that
  wind-up (3-9 deg off before the latch). The cursor world point
  (`Cursor::GetWorldLocation`) is NOT the engine's melee aim (82.7 vs 90), so it is
  not used.
* Receiver: every injected frame with a facing -> `Unit::SetCompleteAngle(puppet)`
  before `PlayerManager::HandleInput`. Safety net: detour on `sgg::Weapon::Fire`
  sets `FireRequest.mAngle` (+0x20) of puppet weapons fired through an attack
  control (not the dash) to the owner facing; with the latch it corrected 0.0-0.2 deg.
  The old mouse-aim assist (`MouseAimFacing`) is removed.
* Jitter buffer: a gap hold repeats movement/buttons but takes the facing of the
  newest received frame; skipping keeps the played frame's facing.
* Lock-on control: not forwarded for keyboard; on this profile's pad bindings it
  shares L2 with Assist, so it is not dropped for pad players (log line
  `lock-on button NOT dropped (shared ...)`).
* Puppet auto-lock (`SyncHero.lua`): `AutoLock`/`AutoLockWithMouse` set false with
  `SetWeaponProperty{DestinationId = puppet}` on creation, after every re-equip and
  re-checked every second. Per-unit proven by log: `SwordWeapon.AutoLock puppet false
  hero true` (same weapon names, `GetWeaponDataValue` per unit), also for the bow set.
* Echo/demo: the puppet now mirrors the local loadout through the same path as a
  received `Loadout` (`puppet re-equipped: SwordWeapon -> BowWeapon|3|...`, first
  in-run proof of the re-equip path).
* `net_selftest` [4j]: 17 angles incl. 0/359.99/360/-0.003/-725 deg round-trip within
  0.0025 deg, facing exact under 2-of-10 packet loss, hold/skip keep the newest
  facing, version-1 packet rejected; [4h] pairing; [5] protocol-1 peer rejected.
  RESULT: PASS (50343 checks).

Acceptance (echo 600 ms, keyboard+mouse, fire log `[fire]`, hero vs puppet, deg):

| weapon | direction | hero | puppet | | weapon | direction | hero | puppet |
|---|---|---|---|---|---|---|---|---|
| Sword attack | right | 6 | 6 | | Bow attack (hold) | right | 5 | 5 |
| | up | 90 | 90 | | | up | 85 | 85 |
| | left | 168 | 168 | | | left | 171 | 171 |
| | down | 270 | 270 | | | down | 265 | 265 |
| | to dummy | 27 | 27 | | | to dummy | 25 | 25 |
| | away from dummy | 207 | 207 | | | away from dummy | 204 | 204 |
| | next to dummy x5 | 354/112/180/248/37 | same | | | next to dummy x2 | 335/37 | 335/37 |
| Sword special | 5 dirs | 1/81/167/260/23 | 1/81/167/259/23 | | Bow special | 4 dirs + near | 1/82/168/261/351 | 1/81/166/259/352 |
| | next to dummy x4 | 350/110/180/240 | 351/109/179/239 | | Cast | far x3 (final) | 5/82/199 | 5/82/199 |
| Cast (sword build) | 3 dirs | 8/206/28 | 9/206/28 | | Cast | next to dummy x3 | 119/180/240 | 119/180/240 |

Max difference 2 deg (bow special, 168/166 and 261/259). Sword rows are from the
build before the input/facing pairing (identical facing code; attacks fire >= 4
frames after the press, so the pairing cannot change them); the final-build sword
attack re-run was not possible because the save's Lua hero table says Bow while the
resumed unit holds the Sword, so the mirrored puppet got a bow. Without the pairing
the near-dummy casts were off by one cast (puppet 27/119/180 for 119/180/240): the
cast fires on the press frame. Evidence: `evidence/m1/d7-fire-*.txt`.

Movement/idle: walk W/D/S/A/diagonals and 2 dashes reproduced (`RushWeapon angle=27`
hero and puppet), drift log normal. `[input] puppet facing: ... differed from the
owner's by > 1 deg in 0-4 of 450 frames` while walking (only at direction reversals,
one frame); no oscillation; screenshots `d7-walk.jpg`, `d7-idle.jpg`.
Demo driver (`-Demo`): all 7 phases, 4 dashes, 3 specials, 2 casts; the attack taps
no longer fire because the puppet mirrors this save's Bow (needs a held charge).

### God Mode label on slot 2 (root cause: game behaviour, not the mod)

* The label is byte 49 of the save header (after location, runs, darkness, chthonic
  keys): `Profile2.sav.bak1` (pristine copy) `01`, the saves written today `00`.
* Static: the engine writes it from `sgg::ConfigOptions::EasyMode` in
  `ProgressManager::Save`; nothing in the load path sets EasyMode from the save
  (xref: only reflection/`GetPropertyInfo`, the Misc settings screen and the save).
  EasyMode is a per-profile option in `Saved Games\Hades\ProfileN.sjson`.
* Runtime (new log lines): `config option EasyMode (God Mode) = false` at the main
  menu and after loading slot 2. `Profile2.sjson` was created by the game today
  without `EasyMode` (the 2023 options file was never on this PC; the backup has
  none), so the first save wrote 0. With `EasyMode = true` added to `Profile2.sjson`:
  `EasyMode = true` at load, `Save(): ... = true`, header byte 1 after the next save,
  and the game kept the line when it rewrote the file. Slot 2 shows God Mode again.
* **Slot 1 is affected the same way:** `Profile1.sjson` (also created today) has no
  `EasyMode`; the next time the user plays slot 1 on this PC the game will save it
  without God Mode unless God Mode is switched on in Options. Not changed by me.
* The mod never sets EasyMode; every Lua state, map load and Save() now logs it.

### Join path

* `config.lua` header in English and Chinese (host steps, guest address, firewall,
  log); UTF-8 BOM tolerated by `OnlineLoadModFile`.
* Page texts for failures (`Session.ErrorText`): no answer (connect timeout),
  version mismatch (guest and host side), refused, handshake timeout, port in use.
  In game: Join to 127.0.0.1 with no host -> after 7.5 s `Error: no answer from the
  host at 127.0.0.1:27016 ...` (`d7-join-noanswer.jpg`); Host -> `Hosting on UDP port
  27016: waiting for peer...`. Both sides open the profile screen on Connected
  (`Menu.Tick` -> `Proceed`, unchanged). A real join needs a second PC.

### Package 0.2.0

`dist\HadesOnline-0.2.0.zip` (68 files, 613,822 bytes, no `*.flag`); INSTALL.txt
rewritten (requirements V1.38290 + Steam, install/uninstall, backup, slot choice,
host/firewall/guest address, errors, M1 scope, logs). Its `install.ps1` on a fake
game folder: install 68 files, uninstall removes all of them, a foreign
`x64Vk\HadesModCore.dll` -> "refusing to overwrite ... nothing was changed".

### Other findings

* `DeathAreaSwitchRoom` into the same RoomPreRun (dev `-SaveTest`) reloads the hero
  with the save's Lua weapon (Bow) although the resumed unit had the Sword.
* New dev switch `deploy.ps1 -SaveTest [-SaveTestDelayS n]` (save + reload once).

Deployed state: `deploy.ps1` without switches (67 files, no flags); slot 2 =
God Mode, Bow-in-Lua save from 20:33; backups of the earlier slot-2 files in the
session scratch only.

## 0.2.1 (DESIGN 6.1 decision 8; 2026-12-10, 23:20-23:55, this PC)

Fixes after the first two-PC test of 0.2.0. Save slot 2 only, x64, 4 game sessions,
dev slot guard on in each; `Profile1.sav` / `Profile1_Temp.sav` equal to the 18:18
backup after every session; `activeProfile` restored to `Profile1`.

Changes:
* A. `SyncHero.lua ApplyLoadoutToPuppet`: nothing happens without a sanitized remote
  loadout that has a weapon; the key is written on the hero before the re-equip and
  on every hero `HadesOnlineCreatePuppetHero` returns (also the fallback hero), so
  each key is tried once; at most one re-equip per second; called under pcall.
* B. `Online.lua`: `Handlers.Loadout` in every Lua state (main menu too), stored and
  `OnlineStash`ed, read through `Online.RemoteLoadout()`; cleared on Idle / Lost /
  Error and when a new Lua state starts without a session. No new message type,
  protocol 2 unchanged.
* C. `Session.lua`: `PeerStallMs` 3000 -> `peerStalled` (still Connected, logged and
  `onPeerStall` once on enter / resume); `PeerTimeoutMs` 120000 or transport down ->
  Lost; a gap > `OwnPauseMs` 2000 between our own ticks moves `lastRecv` and
  `stateSince` forward; guest `HandshakeTimeoutMs` 60000, after 3 s the page says the
  host's window may be in the background. A host whose loop resumes handles the
  queued connect + Hello in one Tick. `SyncHero.lua`: capture and inject are separate;
  no injection while the peer is stalled (puppet slot stays neutral).
* D. `EnetTransport.cpp` / `Slots.cpp`: a full incoming queue drops only
  unreliable-channel messages (`ITransport.h DroppableWhenFull`). `JitterBuffer.cpp`:
  more than maxDepth + 30 queued frames = a burst -> jump to the newest targetDepth
  frames, stale buttons discarded (0.2.0 OR-ed the buttons of every dropped frame
  into one frame). Logged `[input] burst of queued input ...`.
* E. `SyncHero.lua`: no injection without a HeroSnap or while its `map` differs from
  this PC's map (logged once per change); own input and HeroSnaps are still sent.
* F. Version 0.2.1 (`meta.sjson`, `native/CMakeLists.txt` -> `HO_VERSION`).
* G. `deploy.ps1 -NoLoadout` -> `noloadout.flag` (git-ignored by `*.flag`, arms the
  slot guard): the offline test does not mirror the local loadout.

`net_selftest`: RESULT: PASS (50372 checks, 0 failed), was 50343. New: [2b] queue
policy (ENet limit 20: 1 connect, 30/30 reliable in order, 17 unreliable kept, 283
dropped, disconnect kept; slot queue limit 10 the same); [4c] bursts of 300 and 3000
frames (plays seq newest-1, buttons 0) and a 20-frame hiccup (tap kept); [4k] 3000
packets over ENet while the receiver does not tick (injected seq 3029 of 3030, no
stale button); [5] 0.2.0 vs 0.2.1 rejected both ways, stall/resume/Lost (Connected at
1200 ms of silence, Lost after 1500 ms with shortened timeouts), own pause of 1500 ms
with PeerTimeoutMs 1000 (no Lost; control without the pause -> Lost), late Hello
(host not ticked 1500 ms, one Tick: Hosting -> Connected); [5b] Online.lua in three
Lua states: Loadout received in the menu state, found after the restore, cleared on
Lost, on Leave, and a stale stash dropped by a new state.

In game:
* Reproduction with the 0.2.0 re-equip code temporarily restored, `-Echo -NoLoadout`:
  416 lines `[sync] puppet re-equipped: SwordWeapon -> none` from 23:39:54 to
  23:40:01.867 (one per frame, 13-20 ms apart); game closed with WM_CLOSE. No render
  errors yet in that process's Hades.log (64,367 bytes; the window went inactive at
  23:40:01, which stopped the loop). Note: slot 2 was selected at 23:39:53 by
  somebody else (not by the test), and the Claude window came to the front at
  23:40:01.
* Fix, `-Echo -NoLoadout`, run 1 23:41:44-23:43:10 (86 s; the walk script went
  through the courtyard/bedroom doors 7 times, a new puppet each time) and run 2
  23:44:33-23:46:26 (113 s in RoomPreRun): `puppet re-equips 0`, no `puppet
  re-equipped` line, Hades.log 92,649 and 62,987 bytes, no `per-batch descriptor`,
  no `CmdList ran out`, no FATAL.
* Window inactive (run 2, minimized 23:45:26.775 - 23:45:36.794): `[session] own main
  loop paused for 10047 ms (state Connected): not counted as the peer's silence`; the
  puppet did not move during or after the pause (drift line constant at d=49.1), the
  first input after it moved hero and puppet alike (5740 -> 6058 / 5781 -> 6102); the
  jitter buffer dropped 5 frames through the normal limit, no burst (in echo mode the
  sender pauses too). The peer-stall flag and the burst path need a real peer: unit
  tests only. After the restore the Chinese IME of this PC caught the keys (candidate
  bar); Esc + Shift switched it to English.
* `-Echo` (mirrored loadout): 23:47:11.258 `puppet re-equipped: SwordWeapon ->
  BowWeapon|3|ShopDurationTrait|ThanatosAssistTrait (re-equip #1)`; sword taken from
  the rack at 23:48:18 -> `puppet re-equipped: BowWeapon -> SwordWeapon|4|... (re-equip
  #2)`, 2 in total. Fire log e.g. `hero SwordWeapon angle=198` / `puppet SwordWeapon
  angle=198`, `hero RushWeapon angle=263` / `puppet RushWeapon angle=263`. Hades.log
  63,172 bytes.

Package `dist\HadesOnline-0.2.1.zip` (617,755 bytes, 68 files, no `*.flag`), SHA-256
`2BAD9FF887AC291918B1A95A76F7D2390C1CC0C66EEA79E7B6F11CB77F54D3C5`. Deployed state:
`deploy.ps1` without switches (64 files, no flags).

## 0.3.0 (DESIGN 6.1 decisions 9 and 10; 2026-12-11, 00:13-00:55, this PC)

The host's save is the only save; peer silence never ends a session. Save slot 2
only, x64, 6 game sessions, dev slot guard on in each; `Profile1.sav` /
`Profile1_Temp.sav` equal to the 18:18 backup after every session. Backup of the
whole save folder before the first experiment: `Saved Games\Hades.backup-20261211-003545`.

### Phase 1: how the engine picks the files (static: PDB + dumpbin, dynamic: logs)

* **Profile name.** `sgg::ProfileManager::ACTIVE_PROFILE` (eastl::string, 24 bytes,
  in place up to 23 chars) is the base name of everything profile-related:
  `ScriptAction::SaveCheckpoint` saves `ACTIVE_PROFILE + NEXT_SAVE_NAME` (`SaveName`
  from Lua: "" = `ProfileN.sav`, "_Temp" = `ProfileN_Temp.sav`, RoomManager.lua 4819/5094);
  `SaveValidCheckpoint` writes `ACTIVE_PROFILE + ".v.sav"`; `ProfileManager::SaveProfile`
  writes `ACTIVE_PROFILE.sjson` (+ `.ctrls`); `App::Reset` (every save load) calls
  `LoadDefault(GetActiveProfile())` -> `ProfileManager::Load(ACTIVE_PROFILE)` (reads the
  `.sjson` options) and `MarkAsLastLoaded`, which writes ACTIVE_PROFILE into
  `activeProfile` (local and remote device; "Writing 16 bytes" in Hades.log). At boot
  `LoadDefault("")` reads `activeProfile` (`getLastLoaded`). `activeProfile` =
  `SGB1` + u32 length + name.
* **Loading.** The slot screen (`RemoteProfileScreen::StartOrContinueGame`) sets
  `ConfigOptions::ValidCheckpoint`, calls `ScriptManager::SetDoLoadName(name)` and then
  exits `MainMenuScreen`; `GameplayScreen::Update` sees `DO_LOAD_NAME`, appends ".sav",
  calls `ProgressManager::LoadAsync(ACTIVE_PROFILE, name, DefaultLoadDevice)` + `App::Reset`
  + `Restore(BinaryLoadData*)` (Restore reads the header and the next map from the
  in-memory data; it does not touch file names). `LoadAsync` silently does nothing
  without `ProgressManager::DefaultLoadDevice`, which only the slot screen sets.
* **Which file is authoritative.** `ProfileN.sav` = last House save, `ProfileN_Temp.sav`
  = room checkpoint in a run, `ProfileN.v.sav` (9 bytes: `SGB1`, u32 16, bool) = "the
  _Temp checkpoint is valid" (`VALID_TEMP_SAVE_EXTENSION` ".v.sav";
  `ValidateCheckpoint{Value=true}` after a room save, false at the end of a run,
  RunManager.lua 5628). "Getting Preferred Save" (`ProgressManager::GetPreferredSave`)
  on the slot screen chooses between the two; the screen passes the chosen file to
  SetDoLoadName. Slot 1: `.v.sav` = 0 -> `Profile1.sav`. The host sends exactly the file
  the engine is told to load (detour on SetDoLoadName: `SetDoLoadName('Profile2.sav')`).
* **Enumeration.** `ProgressManager::SAVE_PATTERN` = "*.sav" (dynamic initializer) is
  used by the dev LoadSaveScreen and the Epic cloud dialogs; the slot screen showed
  "Total saves :5" = the `Profile*` files in the save folder itself and fills only the
  four `ProfileN` cards. A sub-folder is never enumerated.
* **Option A works** (in game, below): `ACTIVE_PROFILE = "HadesOnline\Guest"` +
  `DefaultLoadDevice = LocalSaveDevice` + `SetDoLoadName("HadesOnline\Guest.sav")` +
  `ExitMenu{Name="MainMenuScreen"}` loads `<save folder>\HadesOnline\Guest.sav`, reads
  `HadesOnline\Guest.sjson`, and every later save of that game goes to
  `HadesOnline\Guest.sav` / `.sav.bak` (and in a run `Guest_Temp.sav`, `Guest.v.sav`).
  The only remaining write to this PC's own files would be `MarkAsLastLoaded`, which the
  guard skips in guest mode. Option B (a marked slot) was not needed.
* **Steam Cloud.** Steam's app info for 1145360 (read from `appcache\appinfo.vdf`)
  has one Auto-Cloud rule: root `WinMyDocuments`, path `Saved Games/Hades`, pattern
  `Profile*.sav` (Mac: `MacAppSupport` / `Supergiant Games/Hades`). `remotecache.vdf`
  lists only `Profile1.sav`, `Profile1.v.sav`, `Profile1_Temp.sav` (2023 times, synced);
  nothing of slot 2 (written since 2026-12-09) is listed, so on this PC nothing was
  uploaded since 2023 (the game is started directly, not through Steam; Steam's
  LastPlayed is 2023-06-02). `HadesOnline\Guest.sav` does not match `Profile*.sav`
  (and is in a sub-folder), so it would not be uploaded even by a Steam launch. NOT
  known: whether the rule is recursive (irrelevant for the name), and what the game's
  own cloud code (Epic cross-save: `EOSSaveDevice`, `PlatformService::RemoteSaveDevice`)
  would do on a guest that has Epic cloud saves connected: `Save` also writes to the
  remote device under ACTIVE_PROFILE, so the copy could be uploaded there as
  "HadesOnline\Guest". Not active here (no RemoteDevice lines in Hades.log).
* **Per-PC gameplay options.** `ProfileN.sjson` holds `EasyMode` (God Mode, used by
  Combat.lua 764 and DeathLoop.lua 64 through `ConfigOptionCache`) - it travels with the
  save (`options.EasyMode` in the offer, written into `Guest.sjson`). `HardMode` is read
  only when a new game starts (RunManager.lua 199) and then lives in the save
  (`GameState.Flags.HardMode`). The other options there are display/audio/input.

### Phase 2: implementation

* Protocol 3 (`Session.lua`): `SaveRequest` (guest), `SaveOffer` / `SaveChunk` (host),
  `SaveResult` (guest). 0.2.x (protocol 2) is refused with the usual "version mismatch"
  text. Mod version 0.3.0 (`meta.sjson`, `native/CMakeLists.txt`).
* Wire (reliable channel 0, msgpack like every message; `native/src/save/SaveTransfer.*`):
  `SaveOffer {p, id, size, sha256 (hex), chunks, chunkSize = 32768, source, options =
  {EasyMode}}`, then `SaveChunk {p, id, i, data (bin)}` in order. ENet here allows 32 MiB
  per packet; 32 KiB chunks give progress steps and stay far below the 1 MiB codec limit.
  The guest checks order, chunk sizes, total length and SHA-256 (own implementation,
  FIPS vectors in the self-test) before anything is stored; it stores, reads the file
  back and compares the hash again before the engine loads it. A failed transfer is
  answered with `SaveResult{ok=false}` and a new `SaveRequest` (3 tries).
* Host: `SaveShare.lua` arms the pick-time send when the session is Connected;
  `save/EngineSave.cpp HSetDoLoadName` -> `SaveShare.cpp OnEngineLoadName` reads that
  exact file and queues the transfer. A `SaveRequest` in a run (late join) sends the
  newer of `<profile>.sav` / `<profile>_Temp.sav` (retried every 2 s, e.g. a new game
  without a file yet); at the menu it waits for the pick. `Session.lua`: a host whose
  guest left (Lost) keeps listening and accepts a new guest (handshake again).
* Guest: no save-slot screen (`Menu.lua Proceed`); page texts "Connected. Waiting for
  the host's save... (the host picks a save slot; your own saves are not used)",
  "Receiving the host's save: N%", "Loading the host's save...", errors in words. The
  copy: `<Saved Games>\Hades\HadesOnline\Guest.sav` + `Guest.sjson` (this PC's own
  active `ProfileN.sjson` + the host's EasyMode). Quit to the main menu keeps the
  session; opening Online again continues the copy (its latest autosave). Back/Leave
  at the menu or the main menu without a session ends the guest mode and puts the
  engine profile name back.
* Guest protection (`dev/SlotGuard.cpp`, now installed in release too, inactive until
  guest mode): while this PC is the guest, any write/delete/move/replace/copy-onto a
  file named `Profile1..4*` or `activeProfile*` is refused with ERROR_ACCESS_DENIED and
  logged (`[guard] guest: REFUSED ...`), the game keeps running; `MarkAsLastLoaded` is
  skipped. `EngineSave.cpp Load` refuses to start if the guard is not fully installed.
* Decision 10: `config.lua Session.PeerTimeoutMs` (default 0 = no limit); with 0 silence
  only sets "peer stalled"; Lost comes from the transport or Bye.
* Dev: `deploy.ps1 -Loopback guest|host [-LoopbackSource Profile2.sav]`
  (`loopback.flag`, arms the slot guard; `DevLoopback.lua`): an in-process peer on
  transport slot 2 over 127.0.0.1. `-SaveTestCount n`.

`net_selftest`: RESULT: PASS (50427 checks, 0 failed), was 50372. New: [8a] SHA-256
vectors, 621273-byte save in 19 chunks, flipped bit / missing / truncated / foreign /
lying-hash transfers rejected, 5 malformed offers refused, edge sizes, options merge,
own-file name rules; [8b] the messages decode through LuaCodec; [8c] transfer over
ENet, store + load with a fake engine (Guest.sav == Profile2.sav, Guest.sjson = own
options + EasyMode), late-join "newest of", pick-time send, own files unchanged;
[8d] Online.lua + SaveShare.lua + Menu.lua with stubbed game functions: guest never
opens the slot screen, damaged transfer -> asks again -> loads, Leave ends guest
mode; host opens the slot screen, sends only after the pick; [5] protocol 2 and
0.2.1 rejected both ways, PeerTimeoutMs 0 (4 s silence: still Connected, stalled;
transport closed -> Lost), non-zero keeps the old timeout, host Lost -> guest
joins again.

### In game (loopback, one PC)

Guest (`-Loopback guest -MenuTest -SaveTest -SaveTestCount 2`, pid 35176):
```
00:47:58.373 [session] Handshake -> Connected ... guest: no save-slot screen
00:47:58.373 [guard] guest protection ON
00:47:58.409 [save] host: sent Profile2.sav (621273 bytes, SHA-256 bf2116ab...db8b, EasyMode true) ... in 20 messages on slot 2
00:47:58.441 [save] guest: transfer 7445505 complete: 621273 bytes, SHA-256 verified
00:47:58.450 [save] guest: stored ... as ...\Saved Games\Hades\HadesOnline\Guest.sav; options ...\Guest.sjson (this PC's Profile1 options + host EasyMode true)
00:47:58.450 [save] engine: profile 'Profile1' -> 'HadesOnline\Guest', ValidCheckpoint = true, DefaultLoadDevice 0000000000000000 -> local ..., SetDoLoadName('HadesOnline\Guest.sav')
00:47:58.616 [guard] guest: MarkAsLastLoaded('HadesOnline\Guest') skipped
00:47:59.190 [online] map RoomPreRun loaded; config option EasyMode (God Mode) = true
00:47:59.338 [sync] sent loadout SwordWeapon|4|ShopDurationTrait|ThanatosAssistTrait   (then BowWeapon|3, as slot 2 itself)
00:48:10.530 / 00:48:22.094 [online] Save(): ... (two autosaves, savetest 1/2 and 2/2)
Hades.log: ProgressManager.load HadesOnline\Guest.sav / Opening save file for reading: HadesOnline\Guest.sav /
           ProfileManager::Load(): HadesOnline\Guest.sjson / World::Begin() -> RoomPreRun
```
Courtyard with darkness 9,919,359 unspent and the HUD of slot 2 (`evidence/m1-030/guest-courtyard.jpg`).
`HadesOnline\Guest.sav` 621273 -> 621009 bytes (00:48:22), `Guest.sav.bak` 629377 (00:48:10).
Own files: SHA-256 before (00:35:51) = after (00:49:5x) for Profile1.sav (228274EE...),
Profile1_Temp.sav (68D6F2BC...), Profile2.sav (BF2116AB...), Profile2_Temp.sav
(68D6F2BC...), activeProfile (4429...; "Profile1"), Profile1/2.sjson, all Profile2.sav.bak*.
Only `activeProfile.bak` changed: the game rewrites `activeProfile` (same content) and its
`.bak` once at every start (boot `MarkAsLastLoaded`, before any session; vanilla).
No `REFUSED` line in any session. Quit to main menu (pause -> Quit -> OK): main menu,
session stays Connected, guest mode stays; Play showed the same four cards as before
(`slots-during-guest-mode.jpg` = `slots-before.jpg`); Select gamemode -> Online ->
"already played the host's save in this session: loading the copy again" -> courtyard.

Host (`-Loopback host -MenuTest`, pid 31708): Online -> Host -> the in-process guest
connects -> slot screen -> slot 2:
`00:50:52.764 [save] engine: SetDoLoadName('Profile2.sav') (ACTIVE_PROFILE 'Profile2')`,
`00:50:52.766 [save] host: sent Profile2.sav (621273 bytes, ...) ... (host picked a slot)`,
`00:50:53.657 [loopback] guest peer: received and verified Profile2.sav ... EasyMode true`,
host in RoomPreRun (`host-courtyard.jpg`).

Echo (`-Echo -NoLoadout -MenuTest`): offline test -> slot 2 -> courtyard; `puppet
re-equips 0` for 60 s, `hero RushWeapon angle=29` / `puppet RushWeapon angle=29`,
`own main loop paused for 6172 ms (state Connected)`, no render errors in Hades.log.

Not verifiable on one PC: a real second PC (two processes), Steam/Epic cloud uploads,
a guest whose own active profile differs from slot 1, the stall/burst paths with a
real peer (unit tests only), a host that starts a new game (no file at pick time).

Package `dist\HadesOnline-0.3.0.zip` (667,893 bytes, 70 files, no `*.flag`), SHA-256
`388BAE11D1F468752BF6F8E4404CC83012BC5908768C11609CF968985D7A06C9`. Deployed state: `deploy.ps1`
without switches (no flags); `activeProfile` = Profile1; the loopback guest copy is left in
`Saved Games\Hades\HadesOnline\` (Guest.sav 621009, Guest.sav.bak 629377, Guest.sjson 237, Guest.sjson.bak 237 bytes).

## 0.3.1 (DESIGN 6.1 decision 11; 2026-12-11, 02:00-02:35, this PC)

Fixes after the first two-PC test of 0.3.0 (host log `hades-online-logs/pc1/20261211-015207`).
Save slot 2 only, x64, 6 game sessions, dev slot guard on in each; `Profile1.sav` /
`Profile1_Temp.sav` equal to the 18:18 backup after every session. For the reproductions
`Profile2.sav` was set to `Profile2.sav.bak2` (SHA-256 `bf2116ab...db8b`), the save both
PCs loaded in the two-PC test. Log excerpts: `evidence/m1-031/*.txt`.

### Defect A: "re-equipping the puppet changes the local hero's weapon" - cause

Not the re-equip. Reproduced with the 0.3.0 code + diagnostics (`deploy.ps1 -Echo -Diag
noguard`; `diag.flag` logs every weapon function with the hero it acts on, the local
loadout on every change and the table behind it):

```
02:05:27.867 [diag] local hero loadout nil -> SwordWeapon|4|... (table 0000022210921AC0 NEW; weapons ...SwordWeapon; raw CurrentRun.Hero nil; ctx hero other(00000222D1F1E5A0))
02:05:28.022 [diag] EquipWeaponUpgrade(DefaultHero) ctx hero other(00000222D1F1E5A0) weapons BowSplitShot,BowWeapon,...   (DeathAreaRoomTransition events)
02:05:28.883 [diag] local hero loadout SwordWeapon|4|... -> BowWeapon|3|... (table 00000222D1F1E5A0 NEW ...)
02:08:57.624 [coop] CoopInit: CurrentRun 0000023C55F8B1D0, CurrentRun.Hero 0000023B9C1824C0
02:08:59.325 [coop] RoomPreRun transition: CurrentRun 0000023C55F8B1D0, default hero 0000023C55F91C50, main hero 0000023B9C1824C0
```
The local hero TABLE changes, not its weapon. The coop fork's `SaveHooks.SaveWrapper`
saves, when the main hero `IsDead` (always so in the House after a run, also in vanilla),
the first alive hero - the puppet - as `CurrentRun.Hero` and the real hero as
`CurrentRun.CoopWorkaroundMainHero`; `DoPatches` swaps them back on load, but
`CoopPlayers.CoopInit` (OnPreThingCreation) runs before and takes `CurrentRun.Hero`. So
after loading, this PC's "main hero" was the previous session's puppet table (the default
`SwordWeapon`; aspect from this save's `LastWeaponUpgradeData.SwordWeapon` = 4) until
GamemodeInit's post-`DeathAreaRoomTransition` hook set the real hero (`BowWeapon`, aspect
3 = `LastWeaponUpgradeData.BowWeapon`). `SetupHeroObject` ran with the stale table as
context, so the local UNIT was equipped with the sword (the 0.2.1 note "the save's Lua
hero says Bow while the resumed unit holds the Sword") until the next House transition
(on pc1: the bedroom). Both PCs loaded the same save, hence both sent `SwordWeapon|4`
first and `BowWeapon|3` ~2 s later (pc1 56.121 / 58.114; pc2 the same), and each puppet
got whatever loadout the other PC had sent last. The 0.3.0 loopback guest showed the same
sequence without any remote loadout (`sent loadout SwordWeapon|4 ... (then BowWeapon|3)`).

A real leak was found on the way: the puppet hero is created during the load (CoopInit)
before the hero context exists, so `RunWithHeroContext` leaves `CurrentRun.Hero` = the
local hero and `EquipWeaponUpgrade/AddTraitToHero` acted on it:
`[sync] ERROR: puppet hero creation changed the LOCAL hero/GameState: ... traits
'GodModeTrait,ShopDurationTrait,ThanatosAssistTrait' -> '...,SwordConsecrationTrait,...';
lastInteracted 'BowWeapon/3' -> 'SwordWeapon/4'` (02:05:27.191, 02:08:57.627).

Fix (rule 2): `CoopPlayers.CoopInit` takes `CoopWorkaroundMainHero` when present;
`RunHooks.DeathAreaRoomTransitionPreHook` corrects a main hero that is not the run's hero;
`SaveHooks` never saves the puppet as `CurrentRun.Hero` in online mode;
`HeroContext.RunAsHero` (used by `HeroEx.CreateFreshHero`) swaps `CurrentRun.Hero` itself
when the context metatable is not installed yet; `SyncHero.PuppetScope` restores
`LastWeaponUpgradeData[w]`, `LastInteractedWeaponUpgrade`, `LastPickedTraitName`,
`LastAwardTrait`, `LastAssistTrait`, `CurrentRun.TraitCache/InvulnerableFlags/PhasingFlags`,
`CurrentRoom.AcquiredSlot` on every path (pcall); the default puppet takes no keepsake/assist
from this PC (`noDefaults`); invariant check after every creation, unit setup and re-equip.
After (02:18-02:24, same save):
```
02:18:54.652 [coop] CoopInit: main hero 0000026633375110 (CurrentRun.CoopWorkaroundMainHero of a save made while the main hero was dead)
02:18:54.653 [sync] invariant ok after puppet hero creation: local loadout BowWeapon|3|ShopDurationTrait|ThanatosAssistTrait unchanged
02:18:55.304 [diag] local hero loadout nil -> BowWeapon|3|... (table 0000026633375110 NEW ...)   (no further change)
02:18:56.300 [sync] invariant ok after puppet unit setup: ...
02:18:56.304 [sync] puppet re-equipped: SwordWeapon -> BowWeapon|3|... (re-equip #1)   (same weapon and aspect as the local hero)
02:18:56.304 [sync] invariant ok after puppet re-equip #1: local loadout BowWeapon|3|... unchanged
02:26:35.683 [sync] sent loadout BowWeapon|3|ShopDurationTrait|ThanatosAssistTrait   (loopback guest: one loadout, the right one)
```

### Defect B: pc1 switched to the bedroom - cause

The puppet auto-used the courtyard bedroom door. `DeathLoopData.RoomPreRun` obstacle 421119
(`OnUsedFunctionName = "DeathAreaSwitchRoom"`, Name DeathAreaBedroom, `AutoActivate`,
`InteractDistance` 140) at (5429,4596). The engine fires `OnUsed` for any player unit in
range; the fork's UseHooks only refused `UseEscapeDoor`, so `DeathAreaSwitchRoom` ran in the
puppet's context: `SaveCheckpoint` + `LoadMap`. In the two-PC test pc1's puppet stood at
(5315,4585) (115 from the door) at 57.399: pc2 had loaded the same save ~1 s later and its
hero entered the courtyard from the bedroom door (HeroStartPoint 40009 -> HeroEndPoint
40012); its HeroSnaps teleported pc1's puppet there (`teleport 1`), DeathAreaSwitchRoom at
~57.45, Save() 1.3 s later (58.751) - the same 1.3 s as in the reproduction:
```
02:09:10.206 [use] NOT blocked (dev noguard): OnUsed DeathAreaSwitchRoom by unit 39999 (main hero unit 40000)
02:09:10.206 [diag] DeathAreaSwitchRoom(...) ctx hero puppet ... <- Content/Scripts/Interactables.lua:563
02:09:11.514 [online] Save(): ...
02:09:11.839 [online] map DeathAreaBedroom loaded
```
(`deploy.ps1 -PuppetPos "12:door:421119"` teleports the puppet, not the local hero; the local
hero stood 355 away.) Walking back into the courtyard later did nothing because the puppet
stood still elsewhere. Defect A was not involved.

Fix (rule 1): one gate, `CoopPlayers.InteractionAllowed(unitId)`, used by every
`OnUsed` / `OnActiveUseTarget` / `OnActiveUseTargetLost` branch of UseHooks and by
ControlHooks for non-combat controls (Gift, Codex, AdvancedTooltip ...). Online mode
(SyncHero.Init) allows only this PC's main hero's unit; same-screen mode is unchanged.
After:
```
02:19:07.190 [use] ignored: OnActiveUseTarget DeathAreaSwitchRoom (auto-use) by unit 39999 (online puppet), not this PC's hero 40000
02:19:07.190 [use] ignored: OnUsed DeathAreaSwitchRoom by unit 39999 (online puppet) ...      (no Save, no map change)
02:24:01.552 [use] ignored: OnActiveUseTarget SpearWeapon by unit 39999 (online puppet) ...    (no use prompt for the puppet)
02:24:02.868 [use] ignored: OnUsed WeaponKit01 SpearWeapon by unit 39999 (online puppet) ...  (E pressed on this PC at 02:24:02.70,
02:24:02.868 [use] ignored: OnUsed SpearWeapon by unit 39999 (online puppet) ...               echoed to the puppet standing on the rack)
```
No PickupWeaponKit / EquipPlayerWeapon call, local loadout unchanged.

### Rule 3: running in the background

What the shipped game does (EngineWin64s.dll and EngineWin64sv.dll, disassembly by symbol):
* `WinSubProc` WM_ACTIVATE(WA_INACTIVE): logs `Window Inactive` (program.cpp:369), sets
  `sgg::App` +0x18 (window active) = 0; WM_KILLFOCUS with a full-screen window:
  `ShowWindow(SW_MINIMIZE)`.
* `sgg::ConfigOptions::RequireFocusToUpdate` (default true; only the dev AutoPlaySaveQueue
  mode clears it): `ScreenManager::Update` returns right after CheckToasts (no screens, no
  world, no Lua `update()`) when the window is inactive; `App::Update` pauses all FMOD event
  instances on the change; `RenderCommands::Run` draws nothing.
* The Forge's `WindowsMain` loop: `handleMessages(); if (gWindow->minimized) Sleep(1); else
  pApp->Update(dt)`; `minimized` (WindowsDesc +0x40) is set by `WinProc` on WM_SIZE /
  SIZE_MINIMIZED. A minimised game therefore runs NOTHING (not even our input hook).
* Input: SDL keyboard/mouse events reach only the focused window, but the engine sets
  `SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS = 1`: a gamepad keeps working in the background.

0.3.1 (`native/src/app/EngineFocus.cpp`, state in `app/Focus.cpp`; Lua `Online.lua` calls
`OnlineBackgroundRun(state == Connected)` on every session change and in every new Lua state):
* detour `sgg::ScreenManager::Update`: while a session exists and the window is inactive,
  `RequireFocusToUpdate` is false for the duration of that call only (audio pause in
  App::Update and the render thread keep the shipped value except during that call);
* detour `handleMessages`: while a session exists and `gWindow->minimized`, it calls
  `sgg::App::Update(dt)` (simulation only: input, screens, Lua, audio manager) at most
  every 16 ms (QueryPerformanceCounter), with App +0x52 cleared so World::StartPreDraw is
  skipped; App::Draw and the render-thread hand-off are NOT called (nothing drawn while
  minimised); App +0x4F / +0x54 must be set;
* `EngineInput.cpp` AfterUpdate: while running in the background, every physical pad slot
  (not the puppet's virtual slot) is cleared each frame and the frames sent to the peer are
  neutral (`InputModule::SetLocalNeutral`: no buttons, centred sticks, facing kept).

In game: the first attempt (only the ScreenManager hook) did not run while minimised
(`own main loop paused for 27250 ms (state Connected)`, 02:19:56), which found the
WindowsMain path. With both hooks:
```
echo session, minimised 02:24:14-02:24:50:
02:24:14.387 [focus] window minimised during an online session: the game keeps simulating (sgg::App::Update every 16 ms, nothing drawn)
02:24:14.404 [input] window in the background (session active): local gamepad slots cleared each frame, neutral input frames sent to the peer
02:24:14.404 [focus] window inactive: online session active, the game keeps running in the background (...)
02:24:21.687 / 31.686 / 41.687 [tick] alive ...;  offline stats every 5 s, input sent 2087 -> 3287
02:24:50.140 [focus] window no longer minimised: 1430 simulation steps were run while it was   (GetTickCount64 timing, then QPC)
loopback guest session (ENet, Connected), minimised 02:26:47-02:27:23:
02:26:50.674 [sync] map RoomPreRun; HeroSnap sent 239 ... input sent 1174 ... RTT 31 ms; peer ok
02:27:20.672 [sync] map RoomPreRun; HeroSnap sent 711 ... input sent 2995 ... RTT 47 ms; peer ok
02:27:23.411 [focus] window no longer minimised: 2167 simulation steps were run while it was   (61 per second)
no "own main loop paused" line in either spell.
session Idle (after the guest left), minimised 02:28:34-02:28:50:
02:28:49.966 [session] own main loop paused for 15687 ms (state Idle)     (pauses as shipped)
```
Memory (private bytes) while minimised 35 s: 4599 -> 4607 MB; in the foreground afterwards
35 s: 4612 -> 4625 MB (the same slow growth, not caused by the background steps). Audio:
the engine's own pause (App::Update) is untouched; not listened to. Not verified on one PC:
a WINDOWED game behind another window (this PC's game is full screen and minimises itself;
the ScreenManager hook is the same code path and ran in every minimised step), Vulkan
(offsets checked statically: WindowsMain/WinProc +0x40, App +0x18/+0x52/+0x54/+0x74,
ScreenManager +0x160/+0x18 identical in EngineWin64sv.dll), a held key or gamepad at the
moment of focus loss (SendInput only goes to the foreground Hades window), a real peer
seeing the guest's hero stand still.

### Items 4 and 5

* Host while Hosting / Handshake / Connected is ignored (`Session:Host` returns `true,
  "ignored"`, logged once per state): 12 clicks on Host at 02:29:30 -> `[session] Idle ->
  Hosting`, one `[session] Host pressed while Hosting (role host): ignored`, no restart.
* Guest loads its own save while connected (`SaveShare.cpp OnEngineLoadName` ->
  `LeaveGuestSessionForOwnSave`): loopback guest, quit to the main menu (still Connected,
  guest mode on), Play -> slot 2:
```
02:28:06.692 [guard] guest: MarkAsLastLoaded('Profile2') skipped ...   (slot card activated while still the guest)
02:28:13.157 [save] engine: SetDoLoadName('Profile2.sav') (ACTIVE_PROFILE 'Profile2')
02:28:13.157 [save] guest: this PC loads its own save Profile2.sav while in guest mode: ending the guest session first (Bye to the host, disconnect, guest mode off) ...
02:28:13.181 [guard] guest protection OFF
02:28:13.181 [save] guest: session ended (Bye sent); guest mode off; the engine profile is 'Profile2'
02:28:13.214 [online] guest session ended natively (...); session Idle -> Idle   (new Lua state: nothing restored)
02:28:13.335 [guard] sgg::ProfileManager::MarkAsLastLoaded: ACTIVE_PROFILE 'Profile2' slot 2 (guard armed)   (written, not skipped)
02:28:13.591 [online] map RoomPreRun loaded
```
  No `REFUSED` line. The in-process loopback host lost the connection while the game loaded
  (`Connected -> Lost (connection lost while loading)`: it is part of the same process, its
  Lua state was rebuilt before it could read the Bye); with a real host the Bye arrives:
  self-test [8e] `host: Lost ('peer left: the guest loads its own save'), still listening`.

### Offline

`net_selftest`: RESULT: PASS (50439 checks, 0 failed), was 50427. New: [5] 0.3.1 vs 0.3.0
(mod version mismatch) and 0.2.1 (protocol mismatch) both ways; Host while Hosting (13
presses) / Connected (5) / as a connected guest: no state change, transport listening, then
Host after Lost hosts again; [8e] guest mode + `OnEngineLoadName("HadesOnline\Guest.sav")`
keeps the session, `OnEngineLoadName("Profile2.sav")` -> Bye, host Lost (keeps listening),
guest mode off, profile name back, stash dropped, Lua session Idle after one tick; [9]
`app/Focus` state (session x window -> run in background, stats), `OnlineBackgroundRun` /
`OnlineFocusInfo`, neutral frames (buttons 0x100 -> 0, move 1 -> 0, facing kept); [10] the
gate with stubbed engine triggers: 8 handlers (generic obstacle, rack, loot, item, NPC, use
prompt, Gift, combat controls): same-screen puppet -> all, online puppet -> combat only,
unknown unit -> none, local hero -> all. [8c] was reordered (the test process plays guest
and host; guest mode now ends before the host part).

Dev: `deploy.ps1 -Diag [noguard]` (`diag.flag`), `-PuppetPos "<s>:door:<id> <s>:kit:<Weapon>
<s>:id:<id>"` (`puppetpos.flag`), both arm the slot guard; `hd.ps1 focus | minimize`
(window calls, no input).

Protocol 3 unchanged (no message added or changed); mod 0.3.1 (`meta.sjson`,
`native/CMakeLists.txt`).

## 0.4.0 (DESIGN 6.1 decisions 12, 14, 15, 16; 2026-12-11, 03:24-03:43, this PC)

Up to 4 players, remote health bars, input played by the sender's time, Bye on exit.
Save slot 2 only, x64, 6 game sessions, dev slot guard on in each; `Profile1.sav` /
`Profile1_Temp.sav` equal to the 18:18 backup after every session; slot 2's files were
copied aside before and the changed ones (`activeProfile`, `Profile2.sjson.bak`,
`HadesOnline\Guest.*`) restored at the end; `activeProfile` = `SGB1`, 8, `Profile1`.
Evidence: `evidence/m1-040/*.jpg` and `*.log.txt` (log excerpts; `[guard] CreateFileW`
lines and most `[use]` lines removed).

### What changed

* **Protocol 4** (`Session.lua`), mod 0.4.0 (`meta.sjson`, `native/CMakeLists.txt`); 0.3.x
  (protocol 3) and 0.2.x are refused with the version-mismatch text.
* **Session for N players** (`Session.lua`): the host keeps one record per transport peer
  (`peers`: handshake, player id, name, liveness, RTT, Bye) and a roster (`players`). Welcome
  assigns the lowest free id 2..4 and carries the roster; `Roster {p=1, players, gone}` goes to
  every guest on every change. A refused peer (version, `session full (4 players)`) never
  changes the host's state (0.3.x went to Error); the host's page shows the refusal. The host
  is Connected while >= 1 guest is, Lost when the last one is gone (keeps listening). Hello
  carries the player's name (`config.lua Player.Name`, `Online.LocalPlayerName()` is the one
  function that decides it). Stash/Restore keep peers and roster across Lua states.
* **Relay** (`net/Slots.cpp`, `net/MsgPeek.cpp`): on a hosting slot Lua names each peer's
  player id (`OnlineRelayPeer`). Every pump (each engine frame from the input hook, also while
  minimised) checks each message of an identified peer: a raw input packet's byte 2 and a Lua
  message's top-level `p` must be the sender's id, otherwise it is dropped and counted
  (`spoofDropped`). Raw input and hero messages (`Loadout`, `Hero*`) are forwarded byte-identical
  (same id, seq, timestamps) on the same channel to every other identified peer. A guest slot
  drops anything that claims its own id. `ITransport::DisconnectPeer` (ENet
  `enet_peer_disconnect_later`) for refused peers. Save transfers to one peer only
  (`OnlineSaveSendFile/SendCurrent(..., peer)`): a late joiner gets its own copy.
* **Input by time (decision 16)**: wire version 3 (`input/VirtualPad.*`): frames carry
  `u32 timeMs` of the sender (QueryPerformanceCounter ms, `input/Clock.h`), 76-byte packets.
  `JitterBuffer` rewritten: offset = windowed minimum of arrival - send time (2-4 s), a frame is
  due at `timeMs + offset + delay` (delay = `JitterDepth` x 17 ms = 34 ms, or `JitterMs`); each
  engine frame takes all due frames and merges them (newest sticks/facing/held buttons, union of
  press edges; a press that needs a fresh edge while the last injected frame still shows the
  button is deferred one frame); no frame due = repeat the newest real state; frames due more
  than 0.5 s ago are skipped without their presses (decision 8). Stats: played, merged, held
  (repeats), lost, stale, presses, taps injected, deferred.
* **Per remote player natively** (`input/InputModule.*`): up to 3 remotes, each with its own
  pad slot, jitter buffer, inject switch and stats; packets routed by player id; per-puppet
  facing and fire-angle correction (`EngineInput.cpp UnitForPadSlot`: the engine player whose
  input handler reads that slot). Background clearing skips every virtual slot.
* **Engine players 3 and 4** (`coop/`): `sgg::PlayerManager::Instance()` sizes its players
  vector to 2 (`resize(2)`, input handlers `resize(5)`; disassembly). `CoopCreatePlayerAt(i)`
  grows it with the engine's own `eastl::vector<T*,allocator_forge>::resize` (PDB symbol,
  optional; without it at most 2 players) and gives every added player its own input handler
  (upstream gave every added player controller 1, and `AssignController` takes an index away
  from the player that had it: a second puppet would have stolen the first one's input).
  `AssignGamepad/GetGamepad/GetPlayer` are index-checked (gaps are possible).
* **Pad slots**: Menu.lua Proceed picks one slot per puppet (coop players 2/3/4):
  `Input.VirtualSlot` (3), then 2, 1, 0, never the local player's pad slot, slots with a
  connected pad last. The engine has 4 pad slots; the local player uses at most one, so 3
  puppets always fit. Limit: a further physical pad on a puppet's slot is overwritten every
  frame (it does nothing while that puppet exists); nothing else is affected.
* **Lua, coop fork**: fixed coop index per player (`Online.CoopIndexOf`: other players keep
  their index when someone joins/leaves), every `for 2, GetPlayersCount()` / `GetHero(2)` /
  `#CoopHeroes` place turned into gap-safe iteration over 1..4 (CoopPlayers, CoopControl,
  HeroContextProxy, ControlHooks, EnemyAiHooks, ResourceLoadingHooks, LootQuery, RunHooks,
  UIHooks, DamageHooks, GamemodeInit). `CoopPlayers.InitPuppets/RemovePuppet`; SyncHero adds or
  removes exactly one puppet when the roster changes (on maps where the fork made puppets).
* **SyncHero per player**: loadout, HeroSnap (adds `dead`; `mhp` was already sent), correction,
  re-equip rate limit, injection gating (no HeroSnap for 3 s = stalled, other map), stats, fire
  counts per puppet.
* **Decision 15**: online, a dying local hero is handled locally (`KillHeroHook`), the context
  never goes to a puppet (also `RestoreUnlockRoomExits`); `SaveHooks` takes `CurrentRun.Hero2..4`
  and `*CoopPlayer2..4` out for the save and puts them back; `CoopInit` drops puppet data of a
  save (`[coop] CoopInit: puppet data in the save dropped (Hero2)`, seen on the dev slot 2 save
  written by 0.3.x) and makes fresh puppets.
* **Health bars (decision 14)**: `scripts/net/HealthBars.lua` (EnemyHealthBar + Fill + a name
  text box attached to the puppet unit, green, orange at <= 30 %, grey + "(down)" when dead).
  The fork's second-player HUD calls go through `CoopPlayers.LocalOnlyUi` (no-op online).
* **Bye on exit**: `app/ExitHook.cpp` detours `ntdll!RtlExitUserProcess`: Bye with our id on
  the session slot, graceful close; the others read `left (the game was closed)`.
* **Enemy health multiplier**: the fork does not scale enemy health anywhere (searched
  `scripts/coop`); nothing to change, no enemy sync started.
* **Dev**: `deploy.ps1 -Loopback host|guest -LoopbackPeers 1..3 -LoopbackHz/-Weapons/-Patterns/
  -Taps/-TapButtons/-Events` (`DevLoopback.lua`, `input/FakePeer.cpp`: one thread per fake player
  sending input at its own rate with exact timestamps); `-PuppetPos` moves every puppet;
  `[perf]` line every 5 s (engine frame time avg / p95 / max).

### Offline

`net_selftest`: RESULT: PASS (50473 checks, 0 failed), was 50439. New/changed: [4a] wire v3
(76 bytes, times exact, v1/v2 rejected); [4j]/[4b] redundancy by time; [4c] reorder 0..60 ms,
sender restart, 5 s / 50 s bursts (newest plays, stale presses not replayed), 330 ms hiccup;
**[4l] 60/90/144 Hz sender x 60/90/144 Hz receiver, 30 s each, 3..20 ms random delay**: one-frame
X taps every 137 ms (201/208/217 sent), A held 200 ms of 700 (43), B double taps 60 ms apart
(56): injected press edges equal the sent ones for every button in all 9 combinations, lost 0
(e.g. 144 -> 60 Hz: 4321 frames played, 2520 merged, X 217/217); deferral and held-button
cases; [4m] three remotes at 60/144/90 Hz on slots 3/2/1, taps per player 67/67, 54/54, 45/45,
unknown player dropped, a removed player's slot stays empty; [4k] 3000 packets during a pause;
[5] mismatch: the host keeps hosting, 0.3.1/0.2.1/0.4.1 refused both ways; **[5c] host + 3
guests**: ids 2,3,4, every roster has 4 named players; HeroSnap/Loadout/HeroEvent of player 2
reach players 3 and 4 with p=2 and their seq, the host once; spoofed p=3 / p=1 dropped at the
host; a raw input packet of player 2 reaches the host and players 3, 4 byte-identical, a spoofed
one is dropped; the 5th player gets `the session is full (4 players)`; player 3 leaves -> gone
from every roster, the others stay Connected; a new player joins mid-session as id 3 and alone
receives the save (70000 bytes verified); Bye vs Lost: `H +{} -{4} left (the game was closed)`,
`H +{} -{2} lost (connection closed)`, guest after the host quit: `The host left the session
(the game was closed)`.

### In game (one PC, fake players)

Host with 3 fake players (A 60 Hz spear circle, B 144 Hz sword figure-eight with one-frame
attack taps every 900 ms, C 90 Hz shield line), `host-3-fakes.log.txt`:
```
03:24:56.920 [session] player 2 'Fake A' joined (peer 1, mod 0.4.0, DirectX (x64)); 2 player(s) in the session
03:24:58.320 [session] player 4 'Fake C' joined (peer 3, ...); 4 player(s) in the session
03:26:47.772 [save] host: sent Profile2.sav (628033 bytes, SHA-256 a44ac1c5...) ... on slot 1 to every peer (host picked a slot)
03:26:48.043 [coop] engine player 2 created (engine players vector: 2 entries)
03:26:48.043 [coop] engine player 3 created (engine players vector: 3 entries)
03:26:48.043 [coop] engine player 4 created (engine players vector: 4 entries)
03:26:48.043 [coop] CoopInit: puppet data in the save dropped (Hero2): puppets are never read from a save online (decision 15)
03:26:48.044 [sync] puppet of player 2 (coop player 2) created with loadout SpearWeapon|1|nil|nil
03:26:48.045 [sync] puppet of player 3 (coop player 3) created with loadout SwordWeapon|1|nil|nil
03:26:48.045 [sync] puppet of player 4 (coop player 4) created with loadout ShieldWeapon|1|nil|nil
03:26:48.704 [loopback] fake A (player 2): received and verified Profile2.sav: 628033 bytes ...   (B, C the same)
03:26:49.765 [input] remote player 2: virtual pad slot 3 / player 3: slot 2 / player 4: slot 1
03:26:49.765 [bars] player 2: health bar 'Fake A' on unit 39999 (obstacles 2000142/2000143/2000144)
```
`host-3-puppets-courtyard.jpg` (03:27:12): three puppets, each with its own weapon, name and
green bar, each on its own path; the local HUD (100/100, bottom left) unchanged; nothing in the
bottom-right corner. Health from the fake stream: `03:27:13.605 [bars] player 2: health 15/50`
(orange bar, `host-health-A-15of50.jpg`), `03:27:28.606 [bars] player 4: health 0/50 DEAD (bar
greyed)` ("Fake C (DOWN)", grey, `host-dead-C-greyed.jpg`). (The screenshot file times are 15 s
after the log lines: the log reaches the disk with a delay; each image shows the state named.)
Leave / join (`host-B-left.jpg`, `host-B-joined-again.jpg`):
```
03:27:43.564 [session] player 3 'Fake B' left (loopback test leave); 3 player(s) in the session
03:27:43.564 [input] remote player 3 removed (slot 2; packets 7744, frames played 7745 merged 4118 lost 0, taps injected 59)
03:27:43.564 [sync] player 3 left: its puppet (coop player 3, unit 39998) removed; 2 puppet(s) remain
03:27:43.588 [session fake A] roster: 3 player(s); joined {}, gone {3}
03:27:58.573 [session] player 3 'Fake B' joined (peer 4, ...); 4 player(s) in the session
03:27:58.573 [sync] player 3 (Fake B) joined: creating its puppet (coop player 3)
03:27:58.591 [save] host: sent the current save Profile2.sav (628033 bytes) to player 3 (peer 4) only (player 3 asked: connected)
03:27:58.611 [loopback] fake B (player 3): received and verified Profile2.sav ...
```
A and C kept moving (their `[sync]   player 2/4` input counters and HeroSnap counts kept
growing between 03:27:43 and 03:27:58). All three leaving at once and joining again
(03:29:08 / 03:29:38) gave ids by Hello order (B 2, C 3, A 4), as designed.

Taps, 144 Hz sender, this game minimised 03:28:14-03:29:03 (3002 simulation steps = 60.6/s):
```
03:28:13.589 [loopback] fake B player 3: 144 Hz input frames 2163 ... one-frame taps sent 17
03:28:13.708 [sync]   player 3 Fake B: ... played 2175 merged 1160 held 344 lost 0 stale 0, presses 17 taps injected 17 (deferred 0), puppet fired 17
03:28:48.576 [loopback] fake B player 3: 144 Hz input frames 7201 ... one-frame taps sent 56
03:28:48.708 [sync]   player 3 Fake B: ... played 7215 merged 4074 held 358 lost 0 stale 0, presses 56 taps injected 56 (deferred 0), puppet fired 56
```
(+39 sent, +39 injected, +39 fired while minimised; foreground at 90 Hz before: equal too.)
Guest side, B's taps relayed through the fake host, this game minimised 03:32:43-03:33:24:
sent 34 -> 73, presses/injected 32 -> 71, puppet fired 32 -> 71 (`guest-3-fakes.log.txt`).

Decision 11 with 3 puppets: no `[sync] ERROR` line in any session; every creation and unit
setup logs `invariant ok`. The puppets walked over the courtyard's bedroom door and the racks by
themselves: 675 `[use] ignored` lines in the first session, e.g.
`03:26:50.187 [use] ignored: OnUsed DeathAreaSwitchRoom by unit 39999 (online puppet), not this
PC's hero 40000`, also by 39998 and 39997; no Save(), no map change. With fake A and C pressing
Use (R1) every 1.5 s and `-PuppetPos` putting every puppet on the spear rack, the bow rack and
the bedroom door (`host-racks-use-taps.log.txt`):
`03:41:27.499 [use] ignored: OnUsed WeaponKit01 SpearWeapon by unit 39999 (online puppet)`,
`03:41:30.330 ... by unit 39997`, `03:41:47.215 [use] ignored: OnUsed WeaponKit01 BowWeapon by
unit 39999`; no PickupWeaponKit / EquipPlayerWeapon, the only loadout sent stayed
`BowWeapon|3|ShopDurationTrait|ThanatosAssistTrait`.

Guest with a fake host A and fake guests B, C (`guest-3-fakes.log.txt`,
`guest-3-puppets-courtyard.jpg`): `[guard] guest protection ON`, `MarkAsLastLoaded
('HadesOnline\Guest') skipped`, the copy loaded; B and C joined the fake host after this game
was already in the courtyard and appeared through the roster (`[session] roster: 4 player(s);
joined {4}`), their input reached this game through A's native relay (`player 3 slot 2 ...
lost 0`). The first guest attempt (`guest-3-fakes-first-attempt.log.txt`) found a dev bug: the
staggered joins of the fake guests were kept in a Lua table and lost when the game loaded the
save; now stashed.

Normal 2-player loopback: guest (`guest-2player.log.txt`, `guest-2player-loopback.jpg`):
`03:34:00.051 Handshake -> Connected`, `guest protection ON`, minimised 03:34:16-03:34:46 (1809
steps), taps 20 -> 62 sent/injected/fired; host (`host-2player.log.txt`,
`host-2player-loopback.jpg`): `03:35:26.690 [save] host: sent Profile2.sav ... to every peer`,
`03:35:27.628 player 2 verified save transfer`, puppet on slot 3, injected.

Bye on exit: every session closed with WM_CLOSE logged `[net] process exit: Bye sent on the
session, connection closed` (03:30:59.995, 03:31:54.312, 03:33:35.352, 03:42:22.481). The
receiving side of that Bye is a self-test item only (the fake players die with the process).

Performance (`[perf]`, 5 s windows, courtyard, foreground): 3 puppets 03:29:38-03:30:28 and
0 puppets 03:29:13-03:29:33 (all three left): both `450 engine frames, frame time avg 11.11 ms
(90.0 fps), p95 16.67 ms, max 16.68 ms` - the game runs at its 90 fps frame cap either way, so
the cost of 3 puppets is below what this measure can show. Minimised: 60.6 steps/s with 3
puppets. One-off spikes (max 200 ms) only at the map load.

Not verifiable on one PC / with fake players: a real second, third and fourth game (real
heroes, real HeroSnap positions; the fakes send no position, their puppets move by input only),
NAT/Internet latency and loss for 3 guests through one host's upstream, two real PCs at 60 vs
144 Hz (simulated in [4l] and with the 144 Hz fake), a guest whose own physical pad is on slot
1..3, the receiving side of the exit Bye across processes, Vulkan (x64Vk not started this time),
4 engine players in a run with enemies (only the courtyard was used).

## 0.4.1 (DESIGN 6.1 decisions 18, 19 and the designer's edits a-c; 2026-12-11, 04:00-04:55, this PC)

Save slot 2 only, x64, 11 game sessions, dev slot guard on in each; `Profile1.sav` /
`Profile1_Temp.sav` equal to the 18:18 backup after every session; slot 2's files and the guest
copy were copied aside before and the changed ones (`activeProfile`, `Profile2.sjson(.bak)`,
`HadesOnline\Guest.sav`, `Guest.sjson(.bak)`) restored at the end. Evidence:
`evidence/m1-041/` (`*.log.txt` are excerpts).

### Decision 18: why the bow under-fired on the puppet

Cause: the game's own minimum charge, not the transport. `BowWeapon` has `FireOnRelease`,
`ChargeTime 0.6`, `MinChargeToFire 0.2` (a fraction: 0.12 s). `sgg::Weapon::Update` calls
`HandleTriggerRelease` once, on the release; it returns without firing when
`GetFractionCharged() < MinChargeToFire` (disassembly), so a press shorter than ~0.12 s fires
nothing - on the owner's own hero too:
* local hero (keyboard/mouse), 5 clicks each, held 0 / 30 / 60 / 100 / 120 / 140 / 300 ms:
  **0, 0, 0, 0, 2, 5, 5 arrows** (`bow-local-hero-and-first-repro.log.txt`). The pc1 round "10
  zero-length clicks -> puppet 0" therefore matches pc1's own hero (0 shots; the arrow in pc1's
  screenshot came from another click). Around 120 ms both heroes are at the threshold: the charge
  is counted per engine frame, so the hero that sees the press one frame longer (11-16 ms) shoots
  and the other does not - the 7 of 10 of the 120 ms round. The two-PC times ("last shot 1.7 s
  after the last click") compare two unsynchronised clocks.
* the puppet (fakes at 60/90/144 Hz, one-frame / 60 / 120 / 300 ms holds, foreground and
  minimised, run 2 in `herofire-matrix.log.txt`): own shots 0 / 0 / 0..29 of 29 / 29 of 29 -
  the same threshold, nothing lost on the way (presses = taps injected, lost 0, stale 0).
* `FireWeaponFromUnit` is `Weapon::RequestFire`, a one-frame trigger: it hits the same threshold
  (the first forced shots did not fire); a forced shot sets the puppet's `MinChargeToFire` to 0
  for that weapon for 250 ms.
Found on the way and fixed: `JitterBuffer` took a sender whose sequence restarted at a small
number (< 10000) for late duplicates and never played it again (a fake stream restarted after
2334 frames); a frame with an older seq but a NEWER sender time is now a restart.

### What changed

* **HeroFire** (decision 18, protocol 5): the owner sends `HeroFire {p, n, w, a, t}` (reliable,
  relayed by the host like every `Hero*` message) for every fire of its own hero with a weapon of
  its equipped set (equipped weapons + linked weapons; script-fired effect weapons such as
  `ChargeBowWeapon1` are neither sent nor forced); `t` = input clock of the sender
  (`OnlineInputClockMs`). The receiver maps `t` to its own clock with that player's jitter buffer
  (`OnlineInputExpectedMs` = t + measured offset + playout delay) and pairs (`FirePairing.lua`,
  pure Lua): same weapon name, puppet shot within 300 ms of that time (closest first); unpaired
  after the window -> forced (`SetAngle` to `a`, `FireWeaponFromUnit`), only while that player's
  input is injected (same map, not stalled), else counted "not forced"; a puppet shot nobody
  claims within 300 + 500 ms -> "extra"; the forced shot's own `OnWeaponFired` is not counted;
  announced shots older than 3 s are dropped ("stale"); duplicate key = n + t (fire numbers
  restart with a new Lua state). Log every 5 s: `[sync]   player N <name>: HeroFire received R:
  paired P (avg, max ms), forced F, not forced X, stale S, duplicates D; puppet fires Q, extra E`,
  and `HeroFire sent N` in the summary line.
* **Pause menu** (decision 19, full variant, `app/EngineFocus.cpp`, `app/Focus.*`): engine facts
  (disassembly, identical in x64Vk): the PauseScreen constructor stops the world inline
  (`World.mRunning` +0x00 = 0); `World::Update` returns at once while it is 0 and it is the caller
  of `ScriptManager::Update` (Lua `update()`), hence 0.4.0's `own main loop paused`;
  `PauseScreen::OnExit` sets `mRequestResume`; `Player::HandleInput` skips all unit input of every
  player while the top menu screen's data byte +0x413 is 0; `MessageDialog::Update` (the Quit
  confirmation) calls `World::Stop` every frame. With a session and a PauseScreen (type 0x100003)
  on the stack: `mRunning` is set to 1 before every `ScreenManager::Update`, `World::Stop` is
  skipped, `Player::HandleInput` of a puppet runs with the top menu's +0x413 = 1 for that call
  (the puppets keep playing), the local hero gets no input (engine, as shipped); the frames sent
  are neutral and buttons still held when the menu closes (the click on Continue) are not sent
  until released; HeroSnap carries `pz` and the other PCs' bars read "<name> (paused)". The
  session ending under the menu stops the world again; without a session nothing changes.
* **Start is never forwarded** (sent frames and injection): `Player::ShouldOpenPauseScreen` reads
  the Start button of every player's pad slot, so a gamepad owner's Start would have opened the
  pause menu on the other PCs.
* **Edits a-c** kept. a: verified (below). b: `WrapText` kept (words joined by one space; the
  "keep a line that fits" variant I tried still broke). c: kept. In addition the page's player
  list is no longer part of the multi-line status: the engine drew the lines of one text box over
  each other even when no line was longer than the box (`guest-page-before-fix-overlap.jpg`,
  `guest-page-2nd-attempt-overlap.jpg`: lines broken at "-" and "(host)" and drawn one line up).
  0.4.1 has one single-line text box per player (`Player1Text..Player4Text` in both screen
  files), short lines (`1 Anna (host)`, the state only when not connected: `2 Ben: not
  responding`), the status box at Y 450 (2 lines), font 24, buttons moved down 10-20 px. Guest
  waiting text shortened to `Connected. Waiting for the host's save...`.
* Version 0.4.1, protocol 5 (0.4.0 refused: `protocol mismatch (ours 5, peer 4)`).
* Dev: `deploy.ps1 -LoopbackHolds/-LoopbackStills/-LoopbackHeroFire/-LoopbackFireWeapons
  (Short:Long:ms)/-LoopbackSaveDelayMs`, events `hold/hz/still/pause/unpause`; fakes log the
  `dead`/`pz` they receive; `[taps]` (each injected button change) and `[fire]` lines with
  `diag.flag`/`loopback.flag`; `[sync] local hero: HeroSnap dead=...` on every change.

### Offline

`net_selftest`: RESULT: PASS (50495 checks, 0 failed; was 50473). New: [4n] pause rule (no
session: never resumed / never blocked; session: resumed, `World::Stop` blocked, not resumed with
no map; session ends under the menu -> stopped again), neutral frames + release guard + Start
dropped, sender restart with a small seq (4 taps of the restarted stream injected),
`LocalTimeOf` = t + offset + delay; HeroFire pairing (10 owner shots, 7 own puppet shots + 1
extra -> paired 7, forced #2 #5 #9, extra 1; late message paired; other weapon / 400 ms apart not
paired; duplicates; restarted numbers; unforceable; stale); protocol 5 refuses 0.4.0 / 0.3.1 /
0.2.1 both ways and 0.4.2 (same protocol) with "mod version mismatch"; `Menu.WrapText`. (Run
while a game with a loopback session was open, two timing tests failed on port/timing
contention; without the game: pass.)

### In game: bow matrix (run 3, `herofire-matrix.log.txt`)

3 fakes, still, bow, a tap every 900 ms, HeroFire for every tap (the fake claims a shot even
where the real owner would not have shot: it tests the forcing), ~29 taps per cell (first cell
includes shots queued before the map load):

| hold | rate | foreground: owner / puppet own / forced / extra | minimised: owner / own / forced / extra |
|---|---|---|---|
| 1 frame | 60 Hz | 33 / 0 / 34* / 0 | 28 / 0 / 29* / 0 |
| 1 frame | 90 Hz | 35 / 0 / 34* / 0 | 29 / 0 / 29 / 0 |
| 1 frame | 144 Hz | 34 / 0 / 35* / 0 | 29 / 0 / 29 / 0 |
| 60 ms | 60 / 90 / 144 | 29 / 0 / 29 / 0 each | 28-29 / 0 / 29 / 0 each |
| 120 ms | 60 Hz | 29 / 29 / 0 / 0 | 28 / 28 / 0 / 0 |
| 120 ms | 90 Hz | 28 / 9 / 20* / 0 | 29 / 9 / 19* / 0 |
| 120 ms | 144 Hz | 29 / 13 / 16 / 0 | 29 / 15 / 14 / 0 |
| 300 ms | 60 / 90 / 144 | 28-29 / 28-29 / 0 / 0 | 28-29 / 29 / 0 / 0 |

(* +-1 from the 3 s cut at the cell edges.) Every forced shot fired (`[fire] puppet pN BowWeapon:
echo`, 0 "not forced"). Totals at the end (A/B/C): HeroFire received 279 / 282 / 283 = paired
136 / 95 / 105 + forced 143 / 186 / 178 (+1 waiting); extra 0; paired within avg 11-22 ms, max
34 ms. Owner shots == puppet shots shown (paired + forced) in every cell.

Shield (`ShieldWeapon`, attack, run 4b): the puppet bashes (`ShieldWeapon`) once per press for
every hold 1 frame..300 ms, 60/90/144 Hz, foreground and minimised (21-26 per cell); no Bull Rush
within 300 ms. The fake claimed `ShieldWeaponRush` for holds >= 160 ms: those claims were forced
(rush) and the bashes counted as extra - a wrong claim of the test, not a defect; with a correct
claim (`ShieldWeapon`, holds 1 frame / 120 ms) every announced shot was paired, forced 0, extra 0.
Real owner announcements come from the owner's own `OnWeaponFired` (local hero, 3 presses of
300 ms -> `HeroFire #1..#3 BowWeapon sent`, 2 zero-length clicks -> none).

### In game: pause menu (decision 19, full variant)

```
04:26:46.704 [focus] pause menu opened during an online session: the world keeps running and the session keeps sending; local input is neutral while it is open (decision 19)
04:26:46.718 [input] pause menu open (session active): neutral input frames sent to the peers (the local hero gets no input under the menu)
04:26:47 .. 04:27:12 [sync] map RoomPreRun ... HeroSnap sent 4048 -> 4128 -> 4208 ... (every 5 s), [fire] puppet p2 BowWeapon: paired every 0.9 s
04:27:14.155 [focus] pause menu closed after 27453 ms: the world ran 2471 frames under it (decision 19)
```
No `own main loop paused`, no `stalled`; the Quit confirmation opened over the menu (a click)
did not stop the world either (`host-pause-dialog-world-running.jpg`); D held 1.5 s and W 0.8 s
in the menu did not move the local hero (same place before and after); the puppets kept
shooting under the menu. Guest role: `pause menu closed after 10219 ms: the world ran 920
frames`, the fakes logged `player 2 has the pause menu open (HeroSnap pz)` / `plays again`; a
fake's pause shows `Fake A (paused)` on its bar (`guest-bar-A-paused.jpg`). Without a session
(fake left): `pause menu opened without an online session: the game pauses as shipped`, then
`own main loop paused for 8250 ms` - as shipped.

### In game: edits a-c

* a: `[sync] local hero: HeroSnap dead=false (IsDead true, map RoomPreRun, CurrentDeathAreaRoom
  set)`; the fake receiving it: `player 1 on map RoomPreRun is not down`. Remote bars in the
  courtyard green with the bare name, host role (fakes A-C) and guest role
  (`guest-bars-courtyard-green.jpg`); a fake's `dead` -> `Fake C (down)` grey
  (`guest-bar-C-down.jpg`), alive again -> green. A real death in a run was not done.
* b/c: host page `Hosting on UDP port 27016 (up to 4 players).` / `Waiting for players...` /
  `1 Player 1 (host, you)` (`host-page-hosting.jpg`); guest page with 4 players
  (`guest-page-4-players.jpg`): status line, then `1 Fake A (host)`, `2 Player 2 (you)`,
  `3 Fake B`, `4 Fake C`, all readable and above the buttons.

Not verifiable on one PC: a real owner on another PC (the fakes' HeroFire is synthetic), the
pause menu seen from a real second game (the bar text was shown with a fake's `pz`), a gamepad
owner's Start, Vulkan (offsets checked statically only), a real death in a run.

## 0.5.0 (DESIGN 6.1 decision 20: Steam lobby, Steam transport, host with 0 guests; 2026-12-11, 05:05-06:05, this PC)

Save slot 2 only, x64, 9 game sessions (dev slot guard on in every one); `Profile1.sav` /
`Profile1_Temp.sav` SHA-256 checked after every session (unchanged); slot 2's files and the
guest copy were copied aside before and restored at the end. One Steam account (this PC's).
Every lobby created by a test was PRIVATE (`lobbyprivate.flag`), nobody was invited, no rich
presence was set. Evidence: `evidence/m1-050/` (`*.log.txt` are excerpts).

### How the game uses Steam (static, EngineWin64s.dll by symbol)

* `steam_api64.dll` (FileVersion 06.91.21.57) is imported by `EngineWin64s.dll` (SteamAPI_Init,
  RunCallbacks, RegisterCallback, UnregisterCallback, Shutdown, ...). Interfaces in the DLL:
  SteamFriends017, SteamMatchMaking009, SteamUser021, SteamUtils010, SteamNetworkingSockets012,
  SteamNetworkingUtils004, SteamNetworkingMessages002 (SDK about 1.53). Flat accessors used:
  `SteamAPI_SteamFriends_v017`, `SteamAPI_SteamMatchmaking_v009`, `SteamAPI_SteamUser_v021`,
  `SteamAPI_SteamUtils_v010`, `SteamAPI_SteamNetworkingSockets_SteamAPI_v012`,
  `SteamAPI_SteamNetworkingUtils_SteamAPI_v004`.
* Callback dispatch: `sgg::HadesMainApp::Update` calls `SteamAPI_RunCallbacks` on the main
  thread, behind a timer and only when the launcher is Steam and `sgg::SteamWrapper` is
  initialised; no ManualDispatch. The game registers `GameOverlayActivated_t` (331) and
  `UserStatsReceived_t` itself with `SteamAPI_RegisterCallback`; its callback objects are
  `{ vptr, uint8 flags, int32 id }` with the vtable `Run(p, bIOFailure, hCall)`, `Run(p)`,
  `GetCallbackSizeBytes()`, destructor (read from its vtable). The game's own overlay handler
  sets a PlayerManager flag (pause) when the overlay opens.
* The game gets the Steam API only when Steam starts it: `x64\Hades.exe` started directly
  (hd.ps1 `start`) -> `SteamAPI_GetHSteamUser() == 0` ("the game did not initialise the Steam
  API"); started with `steam.exe -applaunch 1145360` (hd.ps1 `start -Steam`) -> available
  about 2 s after our DLL loads (Steam UI language: the game then runs in Chinese on this PC).

### What was built

* `net/SteamApi.*`: resolves the flat API from the already loaded `steam_api64.dll`
  (GetModuleHandle, never LoadLibrary); own struct declarations with static_asserts (networking
  types after GameNetworkingSockets' headers, lobby/friends callbacks after the public docs).
  Missing module / symbol / uninitialised API -> one `[steam] Steam not available: <why>` line
  (the "not initialised" reason only after 10 s, because the game initialises Steam after our
  DLL), re-checked every 2 s.
* `net/SteamTransport.*` (ITransport): `CreateListenSocketP2P(0)` / `ConnectP2P(SteamID)`;
  reliable = Reliable|NoNagle, unreliable = Unreliable|NoNagle, the channel is restored from the
  reliable bit (the protocol always uses channel 0 / 1 for them, so no extra header). The
  connection-status callback is a function pointer set per socket/connection
  (`k_ESteamNetworkingConfig_Callback_ConnectionStatusChanged`); the transport's own network
  thread calls `ISteamNetworkingSockets::RunCallbacks`, so accepting and receiving do not need
  the game's main loop. The host accepts a connection only from a current member of its lobby
  (re-checked up to 3 s for a joiner whose membership is on its way), otherwise
  `CloseConnection(reason 1001)`.
* `net/CompositeTransport.*`: ENet + Steam behind one ITransport and one set of peer ids; Host
  listens on both (Steam failing is reported, not an error); `steam:<id>` addresses go to the
  Steam child. Every transport slot of the game uses it (`main.cpp` factory).
* `net/SteamLobby.*` (native, survives Lua state rebuilds): create (friends-only, PRIVATE with
  `lobbyprivate.flag`, max 4, data `ho_ver`/`ho_proto`/`ho_host`, not joinable at 4 members,
  rich presence `connect` only for friends-only lobbies), join (LobbyEnter polled with
  IsAPICallCompleted/GetAPICallResult), leave (Lua on Leave/Back/Error and a guest's Lost; the
  process exit via a detour on `SteamAPI_Shutdown`, which the game calls in
  `HadesMainApp::Exit`, plus the RtlExitUserProcess hook), invite dialog, friends-hosting list
  (`GetFriendGamePlayed` + lobby data, polled at most every 2 s), join requests from
  `GameLobbyJoinRequested_t`, `GameRichPresenceJoinRequested_t` ("+connect_lobby" in the connect
  string), the command line, `lobby.flag`; callbacks registered with `SteamAPI_RegisterCallback`
  (CCallbackBase-compatible objects).
* Lua: `SteamJoin.lua` (join requests, lobby -> version check -> `Session:Join("steam:<owner>")`,
  page texts, the hint in an own save), `Menu.lua` (Host -> lobby; buttons Invite friends /
  Start game; up to 3 "Join <name>'s game" buttons), `Session.lua` (Hosting (0 guests) is a
  normal state, the last guest gone -> Hosting; Steam texts; name choice; lobby version check;
  0.4.1 interop), `Online.lua` (lobby follows the session; name = Player.Name, else persona,
  else "Player"), `SteamSelfTest.lua` (dev).
* `app/Focus`: the session counts as active while the session slot has a transport-level
  connection (probe, natively), so the pause menu's stopped world and a background/minimised
  game wake up for a joiner before any Lua runs.
* 0.4.1 interop (decision 20 says 0.4.1 and 0.5.0 connect by IP): 0.4.1 refuses any other mod
  version string, so 0.5.0 accepts a different mod version with the same protocol and presents
  `mod = "0.4.1"` (real version in `modReal`) to a 0.4.1 peer; as a guest it reconnects once
  after 0.4.1's "mod version mismatch" refusal. Protocol stays 5 (no wire change).
* Version 0.5.0; lobby data is checked strictly (another `ho_ver` -> not connecting).
* Page texts at most two lines of 38 characters (the page box wraps Latin text at about 40
  characters, earlier in the Chinese UI); the status box is top-aligned (Y 420) so a third line
  goes down, not over the title.

### Offline

`net_selftest`: RESULT: PASS (50562 checks, 0 failed). New `[9]`: command-line parsing (12
cases), Steam addresses/ids, the lobby-member gate (member accepted; non-member, no lobby, no
SteamID, forced failure refused), Steam absent (transport/lobby/invite/friends fail cleanly,
join requests from lobby.flag), CompositeTransport with two fake children (peer mapping with the
same child peer number on both, routing, Send(all), DisconnectPeer, remap after reconnect, state,
a child that cannot host, address choice), the focus probe (connection under the pause menu ->
KeepRunning, gone -> StopShipped; background), name choice, version compare, lobby version texts,
Steam page texts, a session over the composite (ENet child, Steam child absent), the host state
machine with 0 guests (Bye and lost guest -> Hosting, rejoin), and 0.4.1 <-> 0.5.0 over IP with
the real 0.4.1 `Session.lua` from `dist\HadesOnline-0.4.1` (both roles Connected; a HeroSnap of
the 0.5.0 guest reached the 0.4.1 host). Changed: host Lost -> Hosting expectations, the
same-protocol mod-version case (now accepted), WrapText 38 columns.

### In game (one PC)

* **Steam self-test** (`deploy.ps1 -SteamTest -SteamTestInvite`, started through Steam;
  `steam-selftest-run1.log.txt`, run 2 in `steam-selftest-run2-own-save-hint-lobby-gone.log.txt`):
  RESULT: PASS (17 passed / run 2: 16 passed). Relay `waiting -> attempting -> current` in ~4 s;
  PRIVATE lobby created in 200-250 ms, data read back (`ho_ver 0.5.0`, `ho_proto 5`, `ho_host` =
  own id), members 1. **Self-connection works**: slot 5 listens (Steam + ENet 127.0.0.1), slot 6
  `ConnectP2P(own SteamID)` -> both connected in 16-31 ms; 20/20 reliable both ways in order on
  channel 0; 200/200 unreliable both ways on channel 1; Profile2.sav (628033 bytes, 20 chunks of
  32 KB as SaveShare sends) in 16-31 ms, SHA-256 equal; DisconnectPeer -> both sides
  `disconnected` (client: `closed by peer, reason 1000`); reconnect; Close -> host saw the
  disconnect; the member check forced to fail -> `incoming connection refused ... closed (1
  refused so far)`, client `closed by peer, reason 1001: Hades Online: not in the host's lobby`,
  no Connected event on the host; a guest session to a SteamID nobody listens on -> page
  `Error: host not reachable via Steam.` (ConnectP2P to self without a listener fails at once).
  Invite dialog: `GameOverlayActivated: overlay OPEN` 10 ms after the call (the game's
  RunCallbacks delivered our registered callback). ESC sent with SendInput did NOT close the
  invite overlay; Shift+Tab (the overlay's own toggle) closed it -> `overlay closed`; nothing was
  clicked in it, no screenshot of it was taken. Lobby left: state none; 3 s later `this account
  not a member (left)`.
* **Regression through the composite (ENet child)**, 3 fake guests, bow, still, taps every 900 ms,
  HeroFire on (`regression-composite-enet-3fakes.log.txt`): A 300 ms @ 60 Hz `received 79: paired
  75, forced 3, waiting 1`; B 120 ms @ 90 Hz (after leave @40 s / join @50 s) `received 23: paired
  6, forced 16, waiting 1`; C 120 ms @ 144 Hz `received 79: paired 37, forced 42`; not forced 0,
  stale 0, extra 0 everywhere (0.4.1 cell: 120 ms 90 Hz 9/20, 144 Hz 13/16 - same picture). B's
  leave/join: `Connected` kept, rejoin got the save (`sent the current save ... to player 3 (peer
  4) only`) and a puppet. Pause menu with the session: `pause menu closed after 12265 ms: the
  world ran 1104 frames under it`, no `own main loop paused`, no `stalled`.
* **New host flow** (started through Steam, real `Host (Steam + IP)` button, PRIVATE lobby,
  `host-flow-0-guests-pause-wake.log.txt`): Host -> `Idle -> Hosting`, `[net] hosting on: enet +
  steam`, lobby created in 200 ms, buttons `Invite friends` / `Start game`; Start with 0 guests
  -> slot 2 -> courtyard (`restored: state Hosting ... transport listening`). Pause alone: `pause
  menu opened without an online session: the game pauses as shipped`, `own main loop paused for
  8265 ms` (as shipped). Fake A joins @25 s: save sent to it only, puppet created; leaves ->
  `Connected -> Hosting` (not Lost); joins again; leaves. **Wake under the pause menu**: the
  pause menu open since 05:44:48 (`opened without an online session`), the fake's transport
  connects at 05:44:55.675 -> `.690 session slot has a transport-level connection (Lua session
  not Connected yet)`, `.690 session active while the pause menu is open: the world runs again`,
  `.690 Hosting -> Handshake`, `.708 Connected`, `.726 sent the current save`, `.757 verified`,
  all with the menu still open (`pause menu closed after 24266 ms: the world ran 1501 frames`).
  Back on the page -> `Hosting -> Idle`, `left lobby`. Game exit while hosting -> `left lobby ...
  (the game exits)`, `SteamAPI_Shutdown: session closed and lobby left`; in the next run a join
  of that lobby id returned `gone, response 2` (the lobby no longer exists).
* **Minimised host wakes** (`no-steam-connect-lobby-and-minimised-host-wake.log.txt`): host alone
  in the courtyard, minimised; the fake connects at 05:49:58.351 (timer thread, the game loop
  does not run) -> `.358 transport-level connection`, `.358 window minimised during an online
  session: the game keeps simulating`, `.374 Hosting -> Handshake`, `.391 Connected`, `.410 save
  sent`, `.441 verified`; after the fake left: `session over while minimised: the game pauses as
  shipped (2000 steps were run)`. (A first attempt with the dev connect scheduled from the input
  hook could not fire while minimised - a test-tool limit, fixed by the timer thread.)
* **Command line** (`connect-lobby-bogus-and-host-back.log.txt`, `page-connect-lobby-bogus-id.jpg`):
  through Steam with `+connect_lobby 12345` -> `[steam] command line has +connect_lobby`, the
  Online page opened by itself 2.5 s after the main menu, `could not enter the lobby (gone,
  response 2)`, page `Error: that Steam lobby is gone.` / `Host stopped, or the invite is old.`
  Started directly (no Steam) with `+connect_lobby <id>` -> page `Error: no Steam on this PC.` (in
  0.5.0 wording; the run used the longer first wording) and the menu worked on (loopback host
  from that page). No crash in either.
* **Own save + join request** (`own-save-join-hint.jpg`): slot 2 played normally (not Online),
  a request 20 s after the House loaded -> `[steamjoin] join request (invite) while playing an own
  save: on-screen hint shown`; quit to the main menu -> the page opened by itself and tried the
  lobby (`gone`).
* **Name**: `1 pruderior (host, you)` (Steam persona; config Player.Name default)
  (`host-page-hosting-0-guests.jpg`). The first Host press of the session still showed
  `Player 1` because the main menu's Lua state was created before Steam was up; fixed
  (`Online.RefreshName` before Host/Join/Steam join), verified in the next run.
* **IP guest path** (`ip-guest-loopback-3-fakes.log.txt`): Join by address to a fake host over the
  composite's ENet child: Connected in 84 ms, save received/verified/loaded (guest mode), 3
  remote players, input/HeroSnaps flowing.
* No session and no Steam request: Play -> own slot 2 -> House -> quit to the main menu worked as
  in 0.4.1 (apart from the requested hint).

Not verified on one PC (part F of the test plan): two Steam accounts (relay route between
PCs, RTT), friends-only visibility, the friends-hosting buttons with a real friend,
`GameLobbyJoinRequested_t` / `GameRichPresenceJoinRequested_t` from a real invitation, Steam
starting a not-running game for "Join Game", lobby full / joinable flag at 4 members, the lobby
version mismatch with another build, rich presence, 0.4.1 <-> 0.5.0 between two real games
(offline only, with the real 0.4.1 Session.lua), Vulkan (x64Vk) with Steam.

## 0.5.1 and 0.5.2: first test between two PCs over Steam (2026-12-11, 10:00-10:50)

pc1 (host, this PC) and pc2 (guest, a second Steam account that is a Steam friend of pc1's), both started
through Steam, both on DirectX x64. pc2 was driven by its own session; the numbers of pc2 are the ones it
reported from its log. Friends-only lobby. Steam "Join Game" and invitations were **not** tested (they need a
person at the Steam UI); the "friends hosting" button on the Online page was.

### Defects found, and what was done

| # | Defect | Cause | Fixed in |
|---|---|---|---|
| 1 | 0.5.0: the save never arrived over Steam; the guest reported "chunk 19 arrived, expected chunk 15" on every retry | Steam's send buffer per connection is 512 KB. The 628,033-byte save went out as 21 reliable messages in one frame; `SendMessageToConnection` returned EResult 25 (limit exceeded) for chunks 15-18 and they were dropped. The one-PC test did not show it: a connection to the own account does not have this limit in practice. | 0.5.1: `SteamTransport` keeps a backlog per connection, in order, and sends it as the buffer drains |
| 2 | 0.5.0: Back on the waiting page did not leave a session that was already connected | the callback only left when not connected | 0.5.1 |
| 3 | The first 0.5.1 package did not load (no "game mode" entry on the main menu) | packaged from a checkout with `core.autocrlf=true`: `init.lua` and 60 other files had CRLF, and the mod loader does not run such a file | repo: `core.autocrlf=false`, `.gitattributes` `* -text`; package replaced |
| 4 | 0.5.1: a host that is alone and minimised cannot be joined: the guest enters the lobby, the connection times out after 10 s (reason 5003), nothing in the host's log | the game calls `SteamAPI_RunCallbacks` from `HadesMainApp::Update`, which the main loop skips while minimised; the friend's P2P connection request is delivered by that call. A full-screen game minimises itself when the host switches to another window. | 0.5.2: while in a lobby or session and minimised, the `handleMessages` hook calls `SteamAPI_RunCallbacks` every 50 ms |
| 5 | 0.5.1: after Back and a second join in the same process, "send of 76 bytes (unreliable) failed: EResult 8" once per frame (5000 in a minute) on the guest; play was not affected | `Close()` did not clear the id table, so "send to all" also went to the closed handle | 0.5.2 |

Open (go into 0.6.0): a guest who is in the game gets no text when the host quits (the session goes to
`Lost` and the puppet and bar are removed, but nothing is shown); player names are cut at 20 bytes (6 CJK
characters); the second line of long error texts overlaps the line below; a guest that exits before the
save has loaded leaves a `Profile2xxxx.tmp` of the engine behind (the guard refuses the rename, not the
temp write); on pc2 the Steam overlay was "NOT enabled" when the game was started with
`steam://rungameid/...`.

### Results

| Check | Version | Result |
|---|---|---|
| Steam available, relay status current | 0.5.0 | pc1 and pc2: yes, relay current after about 7 s |
| Host page with 0 guests, lobby created | 0.5.0-0.5.2 | yes every time |
| "Friends hosting" button on pc2 | 0.5.0 | appeared 2.07 s after the page opened |
| Click to Connected | 0.5.0 / 0.5.1 | 1.17 s / 0.63 s, 0.75 s, 0.80 s |
| Save over Steam (628,033 bytes) | 0.5.0 | **failed** (defect 1) |
| Save over Steam | 0.5.1 | 3 of 3: 2.45 s, 2.52 s, 2.50 s; SHA-256 verified; the host log shows "send buffer is full" then "backlog drained" each time |
| Save over IP (same session, 0.5.0) | 0.5.0 | 0.57 s |
| Bars | 0.5.0 / 0.5.1 | green bar with the name on both PCs; "PAUSED" while the other PC's pause menu was open |
| Bow, 10 held shots each way, over IP | 0.5.0 | 10 of 10 paired both ways, 0 forced, 0 extra |
| Bow over Steam | 0.5.1 | pc1 to pc2: 10 of 10 paired (avg 14 ms, max 22), 0 extra; pc2 to pc1: 5 of 5 paired (avg 10 ms, max 16) |
| RTT | 0.5.1, Steam relay | 15-47 ms |
| Pause menu 20 s on either PC | 0.5.0 | 1821 and 1838 frames under it; no "peer stalled" |
| Back on the waiting page | 0.5.1 | host: "player 2 left (back)", `Connected -> Hosting`, lobby 2 -> 1; guest: `Idle`, protection off |
| Guest closes the game | 0.5.1 | host: "left (the game was closed)", `Connected -> Hosting`, twice |
| Guest joins while the host is alone with the pause menu open | 0.5.1 | host woke up 4 ms after the connection (own loop had been paused 43.7 s), Connected 33 ms later, save verified 2.5 s later |
| Guest joins while the host is alone and minimised | 0.5.1 | **failed** (defect 4) |
| Guest joins while the host is alone and minimised | 0.5.2 | **not verified between two PCs**: pc1 hosted minimised for 48 min, the log shows the callback calls started and no fault, the lobby stayed up and the game closed normally; pc2 did not come back for the join. To be repeated in the two-PC test of 0.6.0. |
| Host quits while the guest is in its game | 0.5.1 | host: Bye sent, lobby left; guest: `Connected -> Lost (peer left: the game was closed)`, lobby left, puppet and bar removed; **no text on screen** |
| Slot 1 of pc1 | all | `Profile1.sav`, `Profile1_Temp.sav`, `Profile1.v.sav` equal to the backup after the session |
