# M1 in-run test plan (for the architect)

Everything here needs a running game **inside a save profile**, which the
implementation session was not allowed to enter. Each part says what to enable,
what to do, and which log lines / visuals mean pass or fail.

Log: `<Documents>\Saved Games\Hades\HadesOnline.log` (on the dev PC
`C:\Users\89718\OneDrive\文档\Saved Games\Hades\HadesOnline.log`). Game log:
`Hades.log` in the same folder.

## 0. Preparation (every part)

1. **Back up the saves** (copy the whole `Saved Games\Hades` folder). Per
   DESIGN 6.1 only **profile slot 2** (the test copy of slot 1) may be used;
   never open slot 1. Note: the coop fork writes the puppet into the save
   (`CurrentRun.Hero2`), so expect slot 2 to change.
2. Build and deploy with the dev switch you need (they are exclusive where noted):
   ```
   powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Test
   powershell -NoProfile -ExecutionPolicy Bypass -File tools\deploy.ps1 [-Demo | -Echo -EchoDelayMs 150 [-EchoLossPct 10]] [-Calibrate]
   ```
   `deploy.ps1` without switches removes every `*.flag` again (end state).
   `-NoLoadout` (with `-Demo`/`-Echo`): the offline test does not mirror the local
   loadout, i.e. the puppet sees "no remote loadout yet" as on a real network
   (0.2.1 regression check: no `puppet re-equipped` line at all).
3. Start `x64\Hades.exe` (working directory `x64`). Expected startup lines:
   ```
   [shim] engine Lua API: all 33 symbols resolved from the engine PDB
   [coop] all 15 engine symbols resolved
   [input] frame source for the virtual slot: demo|echo|network
   [input] keyboard/mouse synthesis available (... 14/14 controls)
   [input] detour installed on sgg::GamePadState::Update at 0x...
   [input] facing (wire v2): owner facing from Unit.mGoalAngle ..., puppet set via Unit::SetCompleteAngle=...
   [input] detour installed on sgg::Weapon::Fire at 0x... (puppet fire angle = owner facing)
   [tick] lua_close hooked; native tick every 30 ms via HadesOnlineNativeTick() while Lua enables it (main menu only)
   [guard] DEV slot guard ACTIVE: 9 kernelbase file functions hooked ...   (only with a dev switch)
   [input] GamePadState::Update hook active: first call
   [tick] native tick ON (main menu)
   ```
   Any `FATAL`, `MISSING`, `FAULT`, `VIOLATION` line = stop and report.
   With any dev switch (except `-SelfTest`) the native save-slot guard is on: a
   write to `Profile1*.sav*` terminates the game before it reaches the disk
   (`[guard] VIOLATION ...`). Every save-file operation is logged as `[guard] ...`.
4. The Online page layout works since the sjson root-key fix (M1-results,
   "Resolution of finding 5"; verified with the mouse on x64 and x64Vk).
   Unattended: `deploy.ps1 -MenuTest` opens the page 10 s after the main menu and
   presses Host, or "Offline test" when `-Demo`/`-Echo` is also given (then the
   profile screen opens; the slot is still chosen by hand).
5. One-PC session tests (dev only): `deploy.ps1 -Loopback guest` (this game is the
   guest of an in-process host on 127.0.0.1 that sends `-LoopbackSource`, default
   `Profile2.sav`, read only) or `-Loopback host` (an in-process guest verifies what
   this game sends when it picks a slot); with `-MenuTest` the Online page and the
   loopback button are pressed automatically. `-SaveTest -SaveTestCount 2` makes two
   autosaves (door function) in the House/courtyard.
   0.4.0: `-LoopbackPeers 1..3` fake players (A, B, C on transport slots 2..4; with
   `-Loopback guest` A is the host and B, C its other guests, whose traffic reaches this
   game through A's relay). Each sends its own loadout (`-LoopbackWeapons`), HeroSnaps
   and native input at its own rate (`-LoopbackHz 60,144,90`, `-LoopbackPatterns
   circle,eight,line`, one-frame attack taps every `-LoopbackTaps 0,900,0` ms), and
   `-LoopbackEvents "hp:A@25=15;dead:C@40;leave:B@55;join:B@70;alive:C@85"` scripts
   health, death and leaving/joining (seconds after the first courtyard load).
   `-PuppetPos` now moves every puppet. Results: docs/M1-results.md "0.4.0".
6. Tools for one-PC tests (dev only): `tools\dev\hd.ps1 start [-Vk] | capture
   -Out x.jpg | script -File steps.txt | close` (SendInput only while Hades is the
   foreground window; DPI-aware capture). `tools\dev\echo-kbm.txt` is the
   keyboard/mouse sequence used for part B.

## A. Demo driver (puppet driven by a scripted pad; one PC)

Enable: `deploy.ps1 -Demo`.

1. Main menu -> Select gamemode -> Online. Expected: an extra button
   "Offline test (demo.flag)". Press it. Log: `[session] Idle -> Connected`,
   `[menu] session ready (offline test): local hero uses <Keyboard|Gamepad>,
   puppet uses virtual gamepad slot 3; opening profiles`.
2. Pick profile **slot 2** (second card from the left; on this PC it shows "Last
   played 09 Dec 2026", slot 1 shows "01 Jun 2023" and "God Mode"). The first
   click makes the card active (gold marker), the second click loads it. The copy
   loaded into the House bedroom the first time; it now resumes in the courtyard
   (RoomPreRun), where the puppet is created. From the House, `deploy.ps1 -Goto
   RoomPreRun` switches to the courtyard automatically once the hero accepts input.
3. Expected log after the map loads:
   `Online gamemode: loading the coop fork ...`, `[session] restored: state Connected, role offline`
   (must NOT become Lost), `[sync] initialised`,
   `[sync] remote input ON (source demo, slot 3, player id 1, hook true)`,
   `[demo] buttons from sgg::Controls: dash=Rush 50(A) attack=Attack2 52(X) special=Attack3 53(Y) cast=Attack1 51(B)`,
   `[fire] ... puppet <Weapon> angle=..` for every weapon the puppet fires (offline test only),
   `[drift] ... hero=(x,y,angle) puppet=(x,y,angle) d=..` at 10 Hz (offline test only),
   then every 24 s a cycle of
   `[demo] cycle N phase 0 'idle' ... 1 'walk-up' ... 2 'walk-circle' ... 3 'dash'
   ... 4 'attack' ... 5 'special' ... 6 'cast'` with timestamps.
4. Visuals, per phase (record a video and compare timestamps):
   | phase | pass | fail / what it tells |
   |---|---|---|
   | idle 3 s | puppet (green outline) stands still | moves: axes not neutral -> check `AxisScale` |
   | walk-up 2 s | puppet walks **up the screen** | walks down: set `Input.AxisYSign = -1` in config.lua; doesn't move: injection not read (check slot assignment, `[calib]`) |
   | walk-circle 6 s | counter-clockwise circle, ~3 s per turn | square/diagonal only: stick read as digital; tiny circle: scale too small |
   | dash 3 s | dashes to the right 4 times (`[fire] puppet RushWeapon` x4) | no dash: Rush mapped to a trigger axis (see part C) |
   | attack 3 s | 6 attacks (`SwordWeapon` with the sword) | `RangedWeapon` here = attack/cast mapping swapped |
   | special 3 s | 3 specials (`SwordParry`) | |
   | cast 4 s | 2 casts (`RangedWeapon`, if the hero has ammo) | |
   Verified 2026-12-09 on x64 and x64Vk (M1-results "In-run verification").
5. Also watch: no "controller disconnected" pause for player 2, the local hero
   keeps its own controls (keyboard/mouse is not handed to the puppet), the
   puppet takes no damage (P2GodMode).
6. Periodic line every 5 s: `[input] ... source=demo capture=1 inject=1 slot=3 ...
   injected=<growing>`.

## B. Echo mode (puppet copies the local hero with a delay; one PC)

Enable: `deploy.ps1 -Echo -EchoDelayMs 150` (optionally `-EchoLossPct 10`).

1. As in A.1 ("Offline test (echo.flag)"), A.2.
2. Expected: `[echo] loopback on 127.0.0.1:27019, delay 150 ms, artificial loss 0%`,
   `[sync] remote input ON (source echo, ...)`.
3. Play with a **gamepad** first: the puppet repeats every move/dash/attack about
   150 ms + 2 frames later. Pass: same path and actions, no stuck buttons.
4. Then keyboard + mouse (no pad on the dev PC: `hd.ps1 script -File
   tools\dev\echo-kbm.txt`): WASD movement and attacks are mirrored (synthesis
   from `sgg::InputHandler::GetState`). Compare the `[fire]` lines of `hero` and
   `puppet`: same control, angle within ~10 deg for attacks thanks to the
   owner facing (decision 7, `[input] puppet facing ...`); verified <= 2 deg on
   2026-12-09 (M1-results, "Decision 7").
   Note: a mouse attack fires ~300 ms after the click, a pad attack ~130 ms after
   the press, so at ~150 ms delay hero and puppet `[fire]` times coincide; use
   `-EchoDelayMs 1500` to tell them apart.
5. Periodic `[input]` line: `sent` ≈ `recv` (minus frames in flight),
   `jitter{depth=1..4 ... lost=<small>}`, `dup` = 2 x frames (redundancy),
   `injected` growing. With `-EchoLossPct 10`, `lost` stayed at 1 of 2250 frames.
6. HeroSnap path in echo mode: `deploy.ps1 -Echo -EchoSnap`: the local hero's own
   positions are fed back with the echo delay; `[sync] offline map ...; snaps N
   applied M; corrections smooth a teleport b, last drift d` should show d < ~30
   and no teleports.
7. Leaving: pause -> Quit -> OK returns to the main menu in the SAME Lua state;
   expect `[sync] main menu opened from a run: remote input off until the next map`
   and no `[tick] sync error` lines. Online -> slot 2 must load again.

## C. Calibration with a physical pad (one PC)

Enable: `deploy.ps1 -Calibrate` (can be combined with `-Echo`).

1. At the main menu already, with a pad in slot 0, the log shows
   `[calib] slot 0 snapshot taken` and then one line per change:
   `[calib] slot0 id=<n> (<name>) state a->b value x->y pressedCount=k`.
2. Do, slowly, and note the log lines for each:
   1. Left stick full right, full left, full up, full down (ids 0/1): gives the
      **range** (1.0 or 32767) and the **Y sign** -> `config.lua Input.AxisScale /
      AxisYSign`.
   2. Right stick the same (ids 2/3).
   3. L2 and R2 slowly: which ids change (4/5 as axes? 56/57 as buttons? both?)
      -> `TriggerAxisL/R`. If triggers only appear as axes, the frame's `buttons`
      will not carry L2/R2 and the injection must set them (code change).
   4. A, B, X, Y, L1, R1, D-pad, Start, Back: ids 44..60 expected; check `state`
      flips and `value` 0/1.
   5. Whether stick deflection also sets `state` on ids 0..3 (S3 open question).
3. In a run (with `-Echo`), keyboard only: `[calib] synthesized frame ... kb=1`
   lines; W must give `move=(0,1)`, D `(1,0)`, W+D the isometric `(0.894,0.447)`;
   the attack sets the bit of `sgg::Controls::Attack2.GamepadButton` (X, 0x100),
   cast = Attack1 (B, 0x80), special = Attack3 (Y, 0x200), dash = Rush (A, 0x40).
   Mouse: cursor right of the hero -> `aim=(1,0) ... mouseAim=1`; above ->
   `aim=(0,1)`. All verified 2026-12-09 (the cursor world position comes from
   `sgg::Cursor::GetWorldLocation`; `Player.mCursorLocation` is screen space).
   With `-Calibrate` a `[diag]` dump of both players and input handlers is
   logged every second (every 5 s otherwise while injecting).
4. Pass criteria for the axis config: the demo driver (A.4) walks up and in a
   counter-clockwise circle with the chosen values.

## D. Two-PC session (exact steps; both PCs, about 30 minutes)

PC 1 = host, PC 2 = guest. Both: Steam running, Hades V1.38290, no dev switches,
the same package `dist\HadesOnline-0.4.0.zip` (`HadesOnline 0.4.0 loaded` in the log;
0.3.x and 0.2.x refuse it with `protocol mismatch`).
0.4.0 (DESIGN 6.1 decisions 12, 14, 16): up to 4 players (with two PCs: 2); the Online
page lists the players; the other hero has a thin **health bar with the player's name
above its head** (no second-player HUD in the bottom-right corner any more; your own HUD
is unchanged); input is played by the sender's clock, so different frame rates (60 vs
144 Hz, a minimised game) lose no taps; closing the game makes the other PC read "left",
not "lost".
0.3.1 (DESIGN 6.1 decision 11): the puppet never uses anything on the other PC (doors,
racks, NPCs: `[use] ignored: ... by unit <puppet> (online puppet)`), equipping it never
changes the local hero (`[sync] invariant ok after ...`; an `[sync] ERROR: ... changed
the LOCAL hero/GameState` line is a failure), and a game window in the background or
minimised keeps running while the session exists (`[focus] ...` lines).
0.3.0: only the HOST has a save (DESIGN 6.1 decision 9). The guest has no save-slot
screen; its game plays a copy of the host's save, stored in
`Documents\Saved Games\Hades\HadesOnline\Guest.sav`; the guest's own Profile1..4 files
and `activeProfile` must not change.
Keep the Hades window of both PCs in the foreground while connecting: before the
session is Connected a window in the background still stops the game's main loop
(decision 8; from Connected on it keeps running, decision 11). A guest waiting more
than 3 s sees `Reached the host, waiting for its answer... The host's game window may
be in the background`; it gives up after 60 s. Pressing Host again while hosting does
nothing (`[session] Host pressed while Hosting (role host): ignored`, once).
Log lines below are from `Documents\Saved Games\Hades\HadesOnline.log`; note the
clock time of every step.

1. **Both: back up** `Documents\Saved Games\Hades` (whole folder). The host decides
   which save slot is played (a copy or an empty slot; never the only real save).
   **PC 2 (guest): note the SHA-256** of every `Profile*` file and of `activeProfile`
   (PowerShell: `Get-FileHash "C:\Users\89718\OneDrive\文档\Saved Games\Hades\*"`).
2. **Both: install.** Unzip, double-click `install.cmd` (dev PC: `deploy.ps1` with no
   switches is equivalent). Pass: `deploy OK`. Fail: `refusing to overwrite` -> another
   mod loader is installed; stop.
3. **PC 1: find the IP** (`ipconfig`, IPv4 of the shared network) and tell PC 2.
4. **PC 2: edit** `<Hades>\Content\Mods\HadesOnline\config.lua` with Notepad:
   `Address = "<PC 1 IP>",` (quotes kept), save. **Both (0.4.0):** set a name,
   `Player = { Name = "Anna" }` on PC 1 and `"Ben"` on PC 2 (any short name; the default
   "Player" is shown as "Player 1" / "Player 2").
5. **PC 1: Host.** Start Hades -> Select gamemode -> Online -> Host. Pass: page
   `Hosting on UDP port 27016 (up to 4 players).` / `Waiting for players...` (0.4.1); log `[session] Idle
   -> Hosting`. If Windows Firewall asks: allow Hades, **Private networks**.
6. **PC 2: Join.** Start Hades -> Select gamemode -> Online; the button must read
   `Join <PC 1 IP>:27016`. Press it. Pass within ~1 s on both:
   `[session] ... -> Handshake`, `-> Connected`. PC 1: `[menu] session ready (connected,
   role host) ... opening profiles`, `[save] host: pick-time save sending ON`, the
   save-slot screen opens. PC 2: `[menu] session ready (connected, role guest) ... guest:
   no save-slot screen`, `[guard] guest protection ON`, `[save] guest: asked the host for
   its save (connected, try 1)`; the page says `Connected. Waiting for the host's save...`
   and NO save-slot screen opens.
   0.4.0: PC 1 logs `[session] player 2 'Ben' joined (peer 1, mod 0.4.0, ...); 2
   player(s) in the session`; PC 2's page lists `Players: 1  Anna (host) - connected` and
   `2  Ben (you) - connected` (PC 1's page shows the same list when Online is opened again).
   The puppet slots: `[menu] session ready ... puppets use virtual gamepad slots 3/2/1
   (coop players 2/3/4)` (never the slot of the local player's own pad).
   Fail texts on the page / log:
   * `Error: no answer from the host at ...` (`Connecting -> Error (connect timeout)` or
     `could not connect`): PC 1 not hosting, wrong IP, or firewall. Fix, Back, Host /
     Join again.
   * `version mismatch` (`protocol mismatch` / `mod version mismatch` / `game build
     mismatch`): different package or Hades version.
   * `the host refused us`: reason in brackets.
7. **PC 1 picks the slot** (first click marks it, second loads). PC 1: `[save] engine:
   SetDoLoadName('ProfileN.sav')`, `[save] host: sent ProfileN.sav (<bytes>, SHA-256 <h>,
   EasyMode <x>) ... (host picked a slot)`, later `[save] host: the guest verified save
   transfer <id> ... and loads it`. PC 2, within a few seconds and without any input:
   page `Receiving the host's save: N%` / `Loading the host's save...`; log `[save]
   guest: transfer <id> complete: <bytes>, SHA-256 verified (<h>)` (same <h> as on PC 1),
   `[save] guest: stored ... HadesOnline\Guest.sav`, `[save] engine: profile 'ProfileK'
   -> 'HadesOnline\Guest' ...`, `[guard] guest: MarkAsLastLoaded(...) skipped`, `[online]
   map <map> loaded; config option EasyMode (God Mode) = <same as the host's slot>`. Both
   games show the same map; PC 2's House/courtyard shows the host's progress (darkness,
   unlocks). Any `[guard] guest: REFUSED` line on PC 2 = report it (the guard blocked a
   write that should not have been attempted). Also expected after loading: `[session]
   restored: state Connected, role host|guest`, `[sync] remote input ON (source network,
   slot 3, player id 1|2, hook true)`, `[sync] sent loadout <weapon>|...`, `[online]
   received remote loadout ... (stashed)`,
   `[sync] puppet hero created with remote loadout ...` or exactly one `puppet
   re-equipped` per change, then `[sync] puppet <id> auto-lock off: N properties changed: ...
   puppet false hero ...`. Any `FATAL`, `FAULT`, `rejected input packet` = fail.
   0.3.1: both PCs send ONE loadout after loading (the save's hero, e.g. `BowWeapon|3|...`
   for the dev slot 2; 0.3.0 first sent `SwordWeapon|4` = the saved puppet's), `[coop]
   CoopInit: main hero ... (CurrentRun.CoopWorkaroundMainHero ...)` for saves made by
   0.3.0, and `[sync] invariant ok after puppet hero creation / puppet unit setup / puppet
   re-equip #n`. Both heroes with the same weapon and aspect is normal. Neither PC changes
   room by itself (0.3.0: the host went to the bedroom 3 s after loading); if the guest's
   hero walks out of the bedroom door, the host may log `[use] ignored: OnUsed
   DeathAreaSwitchRoom by unit <puppet> (online puppet)` - that is the fix working.
   0.4.0, **what each PC should see above the other hero**: the other player's **name**
   (PC 1 sees "Ben", PC 2 sees "Anna") and under it a **thin green health bar**, both
   following that hero as it moves; nothing new in the bottom-right corner; your own
   health bottom left as always. Log: `[coop] engine player 2 created (engine players
   vector: 2 entries)`, `[sync] puppet of player N (coop player 2) created with loadout ...`,
   `[input] remote player N: virtual pad slot 3`, `[bars] player N: health bar '<name>' on
   unit 39999`, `[bars] player N: health 50/50` (the other player's real health/max).
   A save made online never contains the puppet: `[coop] save: puppet data not saved
   (Hero2...; decision 15)` (and a 0.3.x save with one: `[coop] CoopInit: puppet data in
   the save dropped (Hero2)`).
8. **Courtyard (RoomPreRun), 5 minutes.** Each player moves, dashes, attacks, uses the
   special and casts in several directions; also stand still and walk in circles.
   Look for: the other hero (green outline) follows with ~RTT/2 delay, faces the same
   way while idle/walking without jitter, and attacks/specials/casts go in the same
   direction as on the owner's screen (also near the training dummy).
   Logs every 5 s: `[sync] map RoomPreRun; HeroSnap sent N recv M; ... last drift d; ...
   RTT x ms` (pass: recv grows ~20/s, d mostly < 50, few teleports) and `[input] puppet
   facing: ... differed from the owner's by > 1 deg in k of 450 frames` (pass: k small,
   only at direction changes) and `... puppet fires corrected: n (avg a, max m deg)`
   (pass: m < 5).
9. **Weapon change:** PC 2 changes weapon at the weapon rack. Pass on PC 1 within ~1 s:
   `[online] received remote loadout ...`, `[sync] puppet re-equipped: A -> B`, followed by
   an `auto-lock off` line; the puppet uses the new weapon.
10. **First chamber:** both leave the courtyard to the first chamber. Enemies are NOT
   synchronised (each sees their own). Pass: puppet takes no damage, no boon/shop menu
   opens for it (`[coop] puppet opened <fn>: skipped on this PC`), no crash.
   **Health bar (0.4.0):** PC 2 lets its own enemies hit Ben a few times. Pass on PC 1:
   the bar above Ben shrinks with every hit (orange at 30% or less), log `[bars] player 2:
   health 37/50` etc. (the numbers = PC 2's own HUD). If Ben dies: PC 1 shows the bar and
   the name **grey**, "Ben (down)" (`[bars] player 2: health 0/50 DEAD (bar greyed)`); PC 2
   handles its death alone (`[coop] the local hero died: handled on this PC only`), the
   context is never handed to PC 1's puppet.
   **Taps at different frame rates (0.4.0, decision 16):** PC 2 taps attack 20 times
   quickly (one tap = press and release). Pass on PC 1, `[sync]   player 2 ...: presses N
   taps injected N (deferred d), puppet fired F`: N grows by 20, F by 20 (melee weapon: one
   fire per tap); `lost 0`; with PC 2 at a higher frame rate `merged` grows (frames
   combined, not lost). Repeat with PC 1 minimised (step 11).
10b. **Autosave on PC 2:** walk through a House door and back (or enter a chamber).
   `HadesOnline\Guest.sav` (and in a run `Guest_Temp.sav`) on PC 2 get a new time;
   PC 2's own `Profile*` files and `activeProfile` keep their hashes from step 1.
11. **Background window (0.3.1, decision 11 rule 3):** PC 2 clicks another window (or
   minimises Hades) for ~60 s, then back; also once with a key held on PC 2 when it
   loses focus, and with PC 2's gamepad touched while in the background. Pass on PC 2:
   `Window Inactive` in Hades.log, `[focus] window inactive: online session active, the
   game keeps running in the background ...` (a full-screen game also minimises itself:
   `[focus] window minimised during an online session: the game keeps simulating`),
   `[input] window in the background (session active): ... neutral input frames sent`,
   `[tick] alive` and the `[sync] map ...; HeroSnap sent N` line every 5 s continue, NO
   `[session] own main loop paused` line; back in front: `[focus] window active again
   after ... ms in the background (N frames simulated meanwhile)` / `window no longer
   minimised: N simulation steps`. Pass on PC 1: NO `peer stalled` line, the guest's hero
   keeps standing (neutral input; it does not walk on with the held key, and PC 2's
   gamepad does not move it) and comes back to life the moment PC 2 plays again.
   Audio on PC 2 pauses in the background as in the unmodified game. Without a session
   (main menu, Idle) the game pauses in the background as before.
   If a PC's game process is stopped another way (crash, debugger), the 0.2.1/0.3.0 path
   still applies: PC 1 `[session] peer stalled ...`, `peer resumed`, the session stays
   Connected; PC 2 `own main loop paused ...` and possibly `[input] burst of queued input`.
11b. **Guest plays its own save while connected (decision 11 item 5):** PC 2 quits to the
   main menu (still Connected), then Play -> one of its own slots. Pass on PC 2: `[save]
   guest: this PC loads its own save ProfileN.sav while in guest mode: ending the guest
   session first`, `[save] guest mode OFF (...)`, no `[guard] guest: REFUSED` line, its
   own save loads and later saves as usual. PC 1: `[session] Connected -> Lost (peer left:
   the guest loads its own save)`, still hosting (`The guest can join again`).
12. **Quit to the main menu on PC 2** (pause -> Quit -> OK): main menu, still Connected;
   Select gamemode -> Online on PC 2: `guest: already played the host's save in this
   session: loading the copy again` and the copy loads (no slot screen).
12b. **Disconnect:** PC 2 closes the game normally (pause -> Quit -> Quit game, or the
   window's close button). Pass on PC 2: `[net] process exit: Bye sent on the session,
   connection closed`. Pass on PC 1 (0.4.0): `[session] player 2 'Ben' left (the game was
   closed)`, `Connected -> Lost (peer left: the game was closed)`, the puppet and its bar
   disappear (`[sync] player 2 left: its puppet ... removed`), and the page says `The last
   player left (...). Players can join again.` (A crash or pulled cable still reads
   `lost (connection closed)` / `peer disconnected`.) **Late join:** PC 2 starts Hades again -> Online -> Join while PC 1 is in
   the courtyard: PC 1 `[session] a guest connects again ...`, `-> Connected`, `[save]
   host: sent the current save ProfileN.sav ... (guest asked: connected)`; PC 2 loads the
   host's last save (the state of the host's last House visit / chamber entry).
13. **Collect:** both close Hades and send `HadesOnline.log` and `Hades.log` plus the
   noted times. **PC 2:** compare the hashes of step 1 (all `Profile*` files and
   `activeProfile` must be equal; `activeProfile.bak` may have a new time: the game
   rewrites it with the same name at every start) and the Play screen must show the same
   cards as before. Check the save backups; restore if anything looks wrong. Uninstall
   with `uninstall.cmd` if wanted.
## E. Two-PC checks for 0.4.1 (DESIGN 6.1 decisions 18, 19; about 15 minutes)

Both PCs: `dist\HadesOnline-0.4.1.zip` installed (`HadesOnline 0.4.1 loaded`). 0.4.0 is
refused with `version mismatch: protocol mismatch (ours 5, peer 4)` on both pages. Do part D
steps 1-8 first (connect, the host picks the slot, both in the courtyard). Note the clock
time of every step on both PCs (the two PCs' clocks are NOT synchronised: compare counters,
not times across PCs).

Fact behind decision 18 (one-PC result, `M1-results.md` "0.4.1"): the bow fires only when the
attack is held at least MinChargeToFire 0.2 x ChargeTime 0.6 s = 0.12 s, in the unmodded
game too; a shorter press (an `hd.ps1 click` is ~0 ms) fires nothing on the owner's own PC
either, and a press of about 0.12 s fires on one PC and not on the other (one frame more or
less of charge). Since 0.4.1 every shot of the owner is also sent as `HeroFire`; the other
PCs pair it with their puppet's own shot or fire it themselves.

1. **Bow, pc1 shoots, pc2 watches.** Both heroes with the bow (`BowWeapon`). pc2 may be
   minimised. On pc1, with the mouse over the courtyard (not over the HUD):
   * 10 clicks held 300 ms, about 1 s apart (`hd.ps1 script -Steps "ldown;wait 300;lup;wait 1000"`
     x10, or by hand: press, count "one", release);
   * 10 clicks held about 120 ms (`ldown;wait 120;lup;wait 1000` x10);
   * 10 zero-length clicks (`click;wait 1000` x10).
   pc1 log, after each set: `[sync] map RoomPreRun; ...; HeroFire sent N` grows by the number
   of arrows pc1's hero really shot (300 ms: +10; 120 ms: 0..10; 0 ms: +0, the unmodded bow
   does not shoot). pc2 log, 5 s later: `[sync]   player 1 <name>: HeroFire received N: paired
   P (...), forced F, not forced 0, stale 0, ...; puppet fires Q, extra E`. Pass: the growth of
   N on pc2 equals the growth of `HeroFire sent` on pc1, the growth of P + F equals it too,
   `not forced` and `stale` stay 0, and E grows only in the 120 ms set (a shot pc2's puppet made
   with one frame more charge than pc1's hero; it cannot be taken back). On pc2's screen the
   puppet shoots once for every arrow pc1's hero shot (a forced shot comes about 0.3 s later than
   a paired one).
2. **Bow, pc2 shoots, pc1 watches**: the same with the roles swapped (pc1 in front).
3. **Pause menu (decision 19), pc1 = host.** pc1 presses ESC and keeps the pause menu open for
   20 s (pressing W/S and the arrow keys in the menu is fine; do not confirm Quit), then ESC
   again. Meanwhile pc2 walks around and attacks.
   pc1 log: `[focus] pause menu opened during an online session: the world keeps running and
   the session keeps sending; local input is neutral while it is open (decision 19)`,
   `[input] pause menu open (session active): neutral input frames sent to the peers`, then
   `[focus] pause menu closed after ~20000 ms: the world ran N frames under it` (N about 90
   per second at 90 fps), the `[sync] map ...` line keeps appearing every 5 s during the pause,
   and NO `own main loop paused` line. pc2 log: NO `peer stalled` and NO `input of player 1 not
   injected` line; `[bars] player 1: health x/y PAUSED (pause menu open on that PC)` when the
   menu opens and `[bars] player 1: health x/y` when it closes. pc2's screen: above pc1's hero
   "<name> (paused)", the hero stands still (the keys pressed in pc1's menu do not move it), pc2's
   own puppet on pc1 keeps moving (visible on pc1 after closing the menu, at the place pc2's hero
   is). The click on "Continue" (mouse) does not make pc1's hero attack on either PC.
4. **Pause menu, pc2 = guest**: the same on pc2; pc1 shows "<name> (paused)".
5. **Pause without a session**: after the guest has closed its game (pc1 reads `left (the game
   was closed)`), pc1 presses ESC for 10 s: `[focus] pause menu opened without an online
   session: the game pauses as shipped`, on closing `[session] own main loop paused for ~10000
   ms` - the unmodded behaviour.
6. **Online page (edits b, c)**: pc1 Online -> Host: two lines `Hosting on UDP port 27016 (up
   to 4 players).` / `Waiting for players...`, readable, nothing drawn over another line. pc2
   Join: `Connected. Waiting for the host's save...`, `Players:` and one line per player, all
   above the buttons. **Bars (edit a)**: in the courtyard both bars are green with the bare
   name (no "(down)"), also right after loading.

## F. Two-PC Steam test for 0.5.0 (DESIGN 6.1 decision 20; about 40 minutes)

What one PC could not test (docs/M1-results.md "0.5.0"): a connection between two Steam
accounts (relay route, NAT), the lobby seen by a friend (friends-only lobby, friends list,
"Join Game", invitations), `GameLobbyJoinRequested_t` / `GameRichPresenceJoinRequested_t`
from a real invitation, Steam starting a not-running game with `+connect_lobby`, a lobby
with more than one member, the joinable flag at 4 members, and the lobby version check
against another version. Everything below is about those.

Setup. Both PCs: `dist\HadesOnline-0.5.0.zip` installed (no dev switches; pc1's account and
pc2's account are **Steam friends** - otherwise ways a-c cannot work, see step 9). Slot
choice on pc1 as in part D. **Start Hades from Steam on both PCs** (Steam library -> Play;
started any other way the page says `Error: no Steam on this PC.`). Note the clock time of
every step on both PCs. Logs: `HadesOnline.log` of both PCs after the test (capture BEFORE
starting Hades again).

0. **Startup, both PCs** (log, within ~10 s of the main menu):
   `[steam] Steam API available: app 1145360, ...`,
   `[steam] callbacks registered (... dispatched by the game's SteamAPI_RunCallbacks); persona
   '<own name>'; overlay enabled; lobbies friends-only`, `[steam] relay network: current`.
   FAIL if `Steam not available` appears more than 10 s after the start, or `overlay NOT
   enabled` (then ways a and the invite button cannot work; b and c still must).
1. **pc1 hosts.** Main menu -> 游戏模式/Select gamemode -> Online -> `Host (Steam + IP)`.
   Page: `Hosting (0 guests), up to 4 players.` / `Creating the Steam lobby...` then
   `Steam lobby ready (IP: UDP 27016).`, player line `1 <pc1 name> (host, you)` (the Steam
   name, since Player.Name is the default), buttons `Invite friends` / `Start game`.
   pc1 log: `[net] hosting on: enet + steam`, `[steam] creating a friends-only lobby (up to 4
   members)`, `[steam] lobby <id> created (friends-only, up to 4 members; data ho_ver=0.5.0
   ho_proto=5); members 1; rich presence 'connect' set`. Write down `<id>`.
2. **Way c - the friends list on the Online page (pc2).** pc2: Online page. Within 2 s a button
   `Join <pc1 name>'s game` appears (pc2 log: `[steam] friends list: N friend(s) in Hades, 1
   hosting Hades Online (names not logged)`, `[menu] friends-hosting buttons: 1`). Click it.
   pc2 log in this order: `[menu] friends-hosting button 1 pressed`, `[steamjoin] join request
   (friends list): entering the host's lobby`, `[steam] joining a lobby (request from friends
   list)`, `[steam] entered the host's lobby (request from friends list): 2 member(s), data
   ho_ver=0.5.0 ho_proto=5`, `[steamjoin] lobby version data matches (ho_ver 0.5.0, ho_proto
   5): connecting to the lobby owner through Steam`, `[steam-net] connecting to the host through
   Steam (P2P, relayed)`, `[steam-net] peer 1 connected (to the host)`, `[session] Connecting ->
   Handshake -> Connected`, page `Connected. Waiting for the host's save...`.
   pc1 log: `[steam] lobby members: 1 -> 2`, `[steam-net] incoming Steam connection: checking
   lobby membership`, `[steam-net] incoming connection accepted: a member of our lobby;
   AcceptConnection -> 1`, `[steam-net] peer 1 connected (incoming, lobby member)`, `[session]
   player 2 '<pc2 name>' joined (peer 1, mod 0.5.0, ...)`; pc1 page lists `2 <pc2 name>`.
   Time from the click to pc2 `Connected`: note it (relay route; expected < 10 s).
3. **Start with a guest waiting, then play.** pc1 `Start game` -> slot. pc2 receives and loads
   the save as in part D (`[save] guest: transfer ... complete`, both in the courtyard, each
   sees the other's hero with name bar). Walk/attack 30 s on both. pc1 `[sync] map RoomPreRun;
   1 remote player(s) ... RTT n ms`: note RTT (Steam relay); pc2 the same. Check `[steam-net]
   send of ... failed` does not appear on either PC.
4. **Guest leaves, host keeps hosting.** pc2 closes Hades (window X). pc1 log: `[session]
   player 2 '<pc2 name>' left (the game was closed)`, `[session] Connected -> Hosting` (NOT
   `Lost`), `[steam] lobby members: 2 -> 1`; pc1's hero still plays alone.
5. **Way b - "Join Game" in the Steam friends list while pc2's Hades is NOT running.** pc2:
   Steam friends list -> right-click pc1 -> Join Game (加入游戏). Steam starts Hades with
   `+connect_lobby <id>`. pc2 log: `[steam] command line has +connect_lobby: join request
   (handled when the main menu is shown)`, ~2.5 s after the main menu `[steamjoin] join request
   (command line) at the main menu: opening the Online page`, then the lines of step 2 with
   `(request from command line)`. pc2 does not see a save-slot screen; it gets pc1's CURRENT save
   (`[save] host: sent the current save ... to player 2 (peer n) only` on pc1) and its hero
   appears next to pc1's (a puppet on pc1: `[sync] puppet of player 2 ... created`).
   If Steam instead shows "Join Game" only while Hades runs: start pc2's Hades first and do the
   same; pc2 log then `[steam] join request (invite) for a lobby of a friend` (or `(rich
   presence)`), handled the same way.
6. **Way a - invitation.** pc2: quit to the main menu (pause menu -> Quit -> confirm): pc1
   `left`, `Connected -> Hosting`. pc2 loads ITS OWN slot (Play -> a slot of pc2). pc1: Shift+Tab
   -> Friends -> right-click pc2 -> Invite to game (or, from pc1's Online page before Start, the
   `Invite friends` button: the Steam invite window; pc1 log `[steam] invite dialog requested
   (overlay enabled: yes)` and `[steam] GameOverlayActivated: overlay OPEN`). pc2 accepts the
   invitation in the Steam notification/chat. pc2 log: `[steam] join request (invite) for a
   lobby of a friend; handled when the main menu is shown`, then `[steamjoin] join request
   (invite) while playing an own save: on-screen hint shown`; pc2's screen shows at the top
   `Hades Online: return to the main menu to join <pc1 name>'s game.` pc2 quits to the main
   menu: the Online page opens by itself and joins (lines of step 2, `(request from invite)`).
7. **Host alone under the pause menu / minimised (the wake-up, decision 20).** Make pc1 alone
   again (pc2 closes Hades; pc1 `Connected -> Hosting`). pc1 presses ESC and leaves the pause
   menu open. pc1 log: `[focus] pause menu opened without an online session: the game pauses
   as shipped`. pc2 starts Hades from Steam and joins by way c. pc1 log, while the menu is still
   open: `[focus] session slot has a transport-level connection (Lua session not Connected yet)
   ...`, `[focus] session active while the pause menu is open: the world runs again from now on`,
   `[session] peer n connected: handshake`, `Hosting -> Handshake -> Connected`, `[save] host:
   sent the current save ...`; pc2 loads it. pc1 closes the menu: `[focus] pause menu closed
   after N ms: the world ran M frames under it`. Repeat with pc1 MINIMISED (click another window;
   the full-screen game minimises): pc1 log `[focus] window minimised during an online session:
   the game keeps simulating` right after the transport connection, then the handshake and the
   save transfer, all before pc1 is restored.
8. **Errors on pc2's page.** (a) pc1 presses Back on its Online page (hosting ends: pc1 log
   `[steam] left lobby <id> (session Hosting -> Idle); ... 3 s after leaving: ... this account
   not a member (left)`); pc2 then uses an OLD invitation or `deploy.ps1 -Lobby <id>` (dev
   switch, step 9): page `Error: that Steam lobby is gone.` / `Host stopped, or the invite is
   old.` (b) pc2 starts Hades directly from `x64\Hades.exe` (not from Steam) with
   `+connect_lobby <id>`: page `Error: no Steam on this PC.` (c) pc1 hosts, pc2 enters the
   lobby by way c and pc1 quits Hades at once (before pc2 connects): pc2 page `Error: host not
   reachable via Steam.` or `The host left the session ...`. (d) Version mismatch: only with a
   different Hades Online build on one PC (e.g. a 0.5.1 test build): pc2 page `Version mismatch:
   host <v1>, here <v2>.` / `Update THIS PC to Hades Online <v>.` or `HOST must update: ...`,
   pc2 log `[steamjoin] lobby version data ho_ver=... : not connecting, lobby left`.
9. **Accounts that are not friends** (only if ways a-c are impossible): pc2 deploys with the dev
   switch `deploy.ps1 -Lobby <id from step 1>` (lobby.flag; turns on the dev slot guard) and
   starts from Steam: log `[steam] lobby.flag present (dev switch): join request for a lobby`;
   a friends-only lobby may refuse a non-friend: page `Error: Steam refused the lobby entry (not
   allowed).` - then the two accounts must become friends for 0.5.0 Steam join.
10. **IP join and 0.4.1 over IP still work.** pc1 0.5.0 hosts (`Host (Steam + IP)`), pc2 with
   **0.4.1** joins by IP (`Join <address>`): pc1 log `[session] peer n runs Hades Online 0.4.1
   (same protocol 5): the Welcome says 0.4.1-compatible (modReal 0.5.0)`, both Connected, play
   as in part D. Then the reverse (pc2 0.4.1 hosts, pc1 0.5.0 joins by IP): pc1 log `[session]
   the host runs Hades Online 0.4.1 (same protocol 5) and refuses other version strings:
   connecting again as 0.4.1-compatible (real version 0.5.0)`, then Connected (pc2's 0.4.1 page
   shows one refused attempt first; that is expected).
11. **Exit.** pc1 quits Hades while pc2 is connected: pc1 log `[net] process exit: Bye sent on
   the session`, `[steam] left lobby <id> (the game exits)`, `[steam] SteamAPI_Shutdown: session
   closed and lobby left before Steam shuts down`; pc2 page `The host left the session (the game
   was closed)...`, pc2 log `[steam] left lobby of the host (session Connected -> Lost)`.
Pass: every step's lines appear; no `FAULT`/`FATAL`/crash; Steam friends list on pc2 no longer
shows pc1 in a joinable game after step 11.
