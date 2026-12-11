# M0 results: S1, S2, S5 (2026-12-09)

Machine: Windows 11, VS Build Tools 2022 17.14 (MSVC 14.44, cl 19.44.35230), Windows SDK 10.0.26100,
CMake 3.31.6 (bundled with Build Tools). Game: Steam build 10929685, menu shows `v1.38290`.
Steam was running during all tests; the game was started directly (`Start-Process x64\Hades.exe`,
working directory = the exe folder).

| Item | Result |
|---|---|
| S1 build upstream | **PASS**: all three build with no patches |
| S1 load in game | **PASS** for x64 and x64Vk: loader and all mod DLLs loaded, `init.lua` ran, main menu reached, process responding after 100 s, clean exit. The Co-op entry itself was **not observed** (see S1.4) |
| S2 HadesOnline | **PASS**: native test 50254 checks, 0 failed; in-game loopback self-test PASS on x64 and x64Vk |
| S5 two instances | **Not possible**: the second `Hades.exe` (x64+x64 and x64+x64Vk) shows a "Hades Already Running" message box and does not start the game |

## Versions

| Component | Commit | Notes |
|---|---|---|
| upstream/HadesModLoader | `ee0e788f54596e6d31d3899abeefb3bced36d53c` (2025-10-22, v1.3) | submodules: libs/json `90d69ad`, Detours `b2bf32a` |
| upstream/HadesMainMenuAPI | `34df701506d9b832303f34312e126c34f02d6e48` (2025-07-11, v1.2) | submodule lua `c8e96d6` (v5.2.2) |
| upstream/HadesCoopMod | `f2617ac63ffe7eb375f160deb659a1356f0426fd` (2026-04-27, v0.4.3+1) | |
| native/third_party/enet | `5a9c537fd464b3c6d3c55e1d3bd47588faf71b42` (master, 2026-06-23, after v1.3.18) | new submodule |

All four are registered as git submodules of the root repo (`.gitmodules` plus gitlinks are staged by
`git submodule add`; nothing is committed, nothing pushed).

**Upstream patches: none.** All three projects build unmodified with this toolchain. The only noise
is a CMake deprecation warning from `HadesModLoader/libs/libdetours/CMakeLists.txt`
(`cmake_minimum_required` < 3.10).

## Build

`powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 [-Test] [-Clean]` configures each
project into `<project>\build` (gitignored in every upstream repo), builds Release x64, runs the
upstream `install` target (outputs go to `upstream\<repo>\bin`, also gitignored upstream), then
builds `native\` into `native\build\bin\Release`. Full build from scratch takes about 40 s.

```
upstream\HadesModLoader\bin\Xinput9_1_0.dll                103936 bytes
upstream\HadesModLoader\bin\HadesModCore.dll               333824 bytes
upstream\HadesMainMenuAPI\bin\HadesMainMenuApiLib.dll      149504 bytes
upstream\HadesCoopMod\bin\HadesCoopGame.dll                129024 bytes
native\build\bin\Release\HadesOnline.dll                   265728 bytes
native\build\bin\Release\net_selftest.exe                  300032 bytes
```

Upstream note: the CoopMod README omits `--target install`. Without it, the DLL is not copied into
`bin`. The CMakeLists does define the install rule.

## Install layout (tools\deploy.ps1)

How each part is found or named:
* `loader-dllhook` sets `OUTPUT_NAME "Xinput9_1_0"`. The engine DLLs (`EngineWin64s.dll`,
  `EngineWin64sv.dll`) import `XINPUT9_1_0.dll`, and the game folder does not ship one, so the proxy
  in the exe folder is picked up. Its `DllMain` does `LoadLibraryA("HadesModCore.dll")`.
* HadesModCore scans `fs::current_path().parent_path() / "Content/Mods"` (so the working directory
  must be `x64` or `x64Vk`, which is what Steam does). It loads each `<dir>\meta.sjson`.
  `Library = ...` is loaded with `LoadLibraryW(<dir>\<lib>)`, and its imports such as `lua52.dll`
  resolve from the exe folder. `<dir>\init.lua` runs on every Lua state (re)creation.
* Mod folder names: `TN_CoopMod` is required because `CoopMenu.lua` hard-codes
  `../Mods/TN_CoopMod/ControllerSelectionMenuScreen.sjson`. No code in HadesMainMenuAPI
  depends on its folder name. We use `TN_MainMenuAPI` to match the author's prefix. Its
  `Priority = 10000` makes it load first.

```
<Game>\x64\Xinput9_1_0.dll            <Game>\x64Vk\Xinput9_1_0.dll        (proxy)
<Game>\x64\HadesModCore.dll           <Game>\x64Vk\HadesModCore.dll
<Game>\Content\Mods\TN_MainMenuAPI\   HadesMainMenuApiLib.dll, meta.sjson, init.lua, types.lua, Localizations.sjson
<Game>\Content\Mods\TN_CoopMod\       HadesCoopGame.dll, meta.sjson, *.lua, hooks\*.lua, loot\*.lua, *.sjson (46 files)
<Game>\Content\Mods\HadesOnline\      HadesOnline.dll, meta.sjson, init.lua, SelfTest.lua [, selftest.flag with -SelfTest]
<Game>\Content\Mods\HadesOnline.deploy-manifest.json   (path + SHA-256 of every installed file, created dirs)
```

`Content\Mods` does not exist in the vanilla game. The script creates it, records that it did, and
removes it on uninstall. Safety checks (tested):
* If a target file exists and is not in our manifest, the script lists it and stops before copying
  anything. This was tested against a fake game folder containing a pre-existing
  `x64Vk\HadesModCore.dll`: the script exited 1, and the file and folder were left unchanged.
* The script refuses to run while `Hades.exe` is running.
* `-Uninstall` removes only manifest files, then only the directories it created, and only if they
  are empty.

Pristine check: we listed every file in the game folder (path, size and mtime; 4765 files) before
the first deploy. After `deploy` → three game runs → `-Uninstall`, the only difference was one new
file, `x64Vk\fossilize.cb580fd52ed66255.1.foz` (1.8 MB). That is a Vulkan pipeline cache written
whenever the Vulkan build runs, not one of our files, so uninstall leaves it alone.

## S1 evidence

### 1. Save backup (before the first modded launch)
The Documents folder on this PC is redirected to OneDrive, so the real save folder is
`C:\Users\89718\OneDrive\文档\Saved Games\Hades`; `%USERPROFILE%\Documents\Saved Games` does not
exist. The backup was copied next to the real saves, and SHA-256 matched for every file:
```
C:\Users\89718\OneDrive\文档\Saved Games\Hades.backup-20261209-181802
Profile1.sav 605450 same=True / Profile1.v.sav 9 same=True / Profile1_Temp.sav 711167 same=True / steam_autocloud.vdf same=True
```
After all runs, `Profile1.sav`, `Profile1_Temp.sav` and `Profile1.v.sav` are still hash-identical to
the backup. The game itself created or updated its normal non-save files in that folder:
`Hades.log`, `Profile1.sjson(.bak)` (settings), `activeProfile(.bak)`, and the empty dirs
`Data Dumps`, `Data Records`, `Screenshots` and `Temp`.

### 2. Modules in the process (x64, pid 9572)
`(Get-Process -Id 9572).Modules`, filtered:
```
EngineWin64s.dll        ...\Hades\x64\EngineWin64s.dll
XINPUT9_1_0.dll         ...\Hades\x64\XINPUT9_1_0.dll          <- our proxy (not System32)
HadesModCore.dll        ...\Hades\x64\HadesModCore.dll
lua52.dll               ...\Hades\x64\lua52.dll
HadesMainMenuApiLib.dll ...\Hades\Content\Mods\TN_MainMenuAPI\HadesMainMenuApiLib.dll
dbghelp.dll             ...\Hades\x64\dbghelp.dll
HadesOnline.dll         ...\Hades\Content\Mods\HadesOnline\HadesOnline.dll
HadesCoopGame.dll       ...\Hades\Content\Mods\TN_CoopMod\HadesCoopGame.dll
XInput1_4.dll           C:\Windows\SYSTEM32\XInput1_4.dll
```
x64Vk (pid 19020) shows the same set from `x64Vk\` with `EngineWin64sv.dll`.

### 3. init.lua executed (HadesOnline.log)
```
18:18:18.940 [ 8176] HadesOnline 0.0.1: HadesModInit (mod API v2)
18:18:19.656 [ 8176] HadesOnline 0.0.1 loaded; game variant DirectX (x64); pid 9572; mod dir C:\Program Files (x86)\Steam\steamapps\common\Hades\Content\Mods\HadesOnline
18:18:19.713 [ 8176] Lua state #1 created (L=0000026518355D10): Online* functions registered
18:18:19.713 [ 8176] [lua] init.lua executed: HadesOnline 0.0.1, game variant DirectX (x64), Lua 5.2
18:18:21.377 [ 8176] Lua state #2 created (L=0000026518355D10): Online* functions registered
18:18:21.377 [ 8176] [lua] init.lua executed: HadesOnline 0.0.1, game variant DirectX (x64), Lua 5.2
...
18:20:04.557 [12960] HadesOnline 0.0.1 loaded; game variant Vulkan (x64Vk); pid 19020; ...
18:20:04.621 [12960] [lua] init.lua executed: HadesOnline 0.0.1, game variant Vulkan (x64Vk), Lua 5.2
```
The game creates its Lua state twice before the main menu (about 1.6 s apart on DX, 4.5 s on
Vulkan), so `init.lua` runs twice.

### 4. Main menu, stability, shutdown
* x64: the process was alive and `Responding=True` at 30 s and 101 s (1.39 GB working set). A window
  capture (`Graphics.CopyFromScreen`, DPI-aware, 3840x2160) shows the **main menu**: Play / Options /
  **Select gamemode** / Quit, version `v1.38290`. "Select gamemode" is the item HadesMainMenuAPI
  adds, so that mod is working.
* x64Vk: alive and responding at 45 s; same main menu.
* Both closed cleanly via `WM_CLOSE`. The game's own `Hades.log` ends with `Shutting down` /
  `Lua interface destroyed`. There were no crash dumps (`%LOCALAPPDATA%\CrashDumps` does not exist)
  and no Application event-log entries about Hades. `Hades.log` contains only the same `ERR| Error
  opening file` lines for optional files (gamecontrollerdb.txt, LaunchScreen.sjson, ...) that look
  like vanilla behaviour; there was no assert.
* No Steam dialog appeared: the process we started stayed the game process, with no relaunch
  through Steam.
* **Co-op entry: not observed.** CoopMod registers it with `MainMenuAPIAddGamemode("Coop", ...)`,
  which lists it inside the "Select gamemode" screen, not on the main menu. To look, we sent
  synthetic input to the game (`SendKeys` Down,Down,Enter, then one mouse click). The arrow keys were
  ignored, and the Enter (or the click) opened the **Play / save-slot** screen instead. No slot was
  chosen. We stopped interacting and closed the game with `WM_CLOSE`. The `.sav` files were verified
  unchanged afterwards. `HadesCoopGame.dll` is loaded, but nobody has yet looked at the Co-op entry
  on screen. A human should check that by clicking "Select gamemode".

## S2: HadesOnline

### Code
* `native/CMakeLists.txt` builds:
  * `ho_lua52`: `lua52.dll` plus its import library, from the Lua 5.2.2 sources vendored in
    HadesModLoader. This is the upstream approach. Only the import library is linked into the mod;
    the game's own `x64\lua52.dll` satisfies it at runtime. The built DLL is used only by the test
    executable.
  * `ho_enet`: static ENet.
  * `ho_core`: shared code.
  * `HadesOnline.dll` and `net_selftest.exe`.
  * Settings: C++20, `/MT`, `/W4 /permissive- /utf-8`. Our code compiles with zero warnings.
* `src/net/ITransport.h`: `Host(port, maxPeers, bindAddr) / Connect / Send(peer, channel, reliable,
  bytes) / Poll / Close / GetState / GetLastError`.
  `src/net/EnetTransport.cpp` gives each transport its own network thread. Every ENet call for a host
  happens on that thread (connect and DNS resolution included). The game thread only touches
  mutex-protected outgoing and incoming queues. Channel 0 is reliable, channel 1 unreliable.
  Graceful disconnect on `Close()` waits at most 300 ms.
* `src/lua/LuaCodec.cpp`: msgpack subset covering nil, bool, int (fixint through int64/uint64),
  float64 (float32 on decode), str and bin, and array/map (fix, 16, 32). Integral doubles go out as
  ints; other numbers as float64. A table whose keys are exactly 1..n becomes an array, anything else
  a map, and the empty table an empty map. Limits: nesting depth 32 (which also catches cycles),
  1 MiB per value. Decoding is bounds-checked and rejects nil/NaN keys.
* `src/lua/LuaBindings.cpp` exports:
  * `OnlineLog(...)`, `OnlineHost(port [,slot [,bindAddr]])`, `OnlineConnect(addr, port [,slot])`,
    `OnlineDisconnect([slot])`, `OnlineState([slot])`, `OnlineSend(msgType, reliable, table
    [,slot [,peer]])`, `OnlinePoll([slot])`.
  * `OnlinePoll` returns an array of `{kind="connected"|"disconnected"|"msg", peer, channel, msgType,
    data}`.
  * Helpers: `OnlineTimeMs`, `OnlineSleep`, `OnlineSelfTestPending`, `OnlineGameVariant`,
    `OnlineModVersion`, `OnlineCodecRoundTrip`.
  * Slot 1 is the real session. Slots 2 to 4 exist so one process can run several transports, which
    the self-test needs. The functions never raise Lua errors; they return `false, "message"`
    instead (see Finding 1).
* Wire format of one message: `msgpack(msgType) .. msgpack(table)`.
* Log: `<Documents known folder>\Saved Games\Hades\HadesOnline.log`, which on this PC is
  `C:\Users\89718\OneDrive\文档\Saved Games\Hades\HadesOnline.log`. Each line has a timestamp and
  thread id, is flushed immediately, and is written in UTF-8. Lines logged in `HadesModInit` are
  buffered until the first `HadesModLuaCreated`, because HadesModCore calls `HadesModInit` from its
  `DllMain` (under the loader lock).
* `mod/HadesOnline/`: `meta.sjson`, `init.lua` (startup line, then the self-test if pending), and
  `SelfTest.lua`. The game runs that same `SelfTest.lua` file, and so does the native test executable.
* The self-test is off by default. It runs only if `Content\Mods\HadesOnline\selftest.flag` exists
  (`deploy.ps1 -SelfTest` creates it), at most once per process. Slot 2 hosts on
  **127.0.0.1**:27016 and slot 3 connects to it. Binding loopback only should avoid a Windows
  Firewall prompt; none was visible in the screen captures.

### Native test (`native\build\bin\Release\net_selftest.exe`, exit code 0)
```
[1] codec
  exact-byte vectors: 24 checks, all match
  ok: cyclic table rejected (table nesting deeper than 32 (cyclic table?))
  ok: function rejected (unsupported value type 'function')
  ok: empty input / reserved tag 0xc1 / truncated uint16 / truncated fixstr / array32 of 4G elements /
      nil map key / NaN map key / 100 nested arrays   -> all rejected, stack balanced
  ok: 50000 random buffers decoded without crash (39076 happened to be valid msgpack)
  ok: 9 Lua round-trip cases equal (incl. 70000-element array, 218553 bytes)
[2] ENet transport on 127.0.0.1:27017
  ok: second Host() on the same port fails: enet_host_create failed for UDP port 27017 (port in use?)
  connected in 0 ms; host=connected client=connected
  ok: 200/200 reliable client->host messages, in order
  ok: host->client unreliable message on channel 1
  ok: host noticed disconnect; host state now listening
  ok: connect to closed port -> state disconnected (connection attempt failed or timed out)   [7.5 s]
[3] mod SelfTest.lua
  [lua] SELFTEST codec round-trip: 571 bytes, equal=true
  [lua] SELFTEST connected: host state=connected, client state=connected, 16 ms
  [lua] SELFTEST host received SelfTestPing from peer 1, equal=true
  [lua] SELFTEST client received 1001, reply equal=true, echoed sample equal=true
  [lua] SELFTEST unreliable message: received on channel 1, x=1.5
  [lua] SELFTEST client disconnected; host noticed=true, host state=listening
  [lua] SELFTEST PASS (31 ms)
RESULT: PASS (50254 checks, 0 failed)
```

### In-game self-test (x64, pid 9572; x64Vk gave the same result in 15 ms)
```
18:18:19.713 [ 8176] [lua] SELFTEST start: host 127.0.0.1:27016 (slot 2), client slot 3
18:18:19.714 [ 8176] [lua] SELFTEST codec round-trip: 571 bytes, equal=true
18:18:19.714 [ 8176] [lua] SELFTEST codec rejects function values: unsupported value type 'function'
18:18:19.714 [ 8176] [net] hosting on 127.0.0.1:27016 (max 8 peers)
18:18:19.714 [ 8176] [net] connecting to 127.0.0.1:27016
18:18:19.719 [19124] [net] peer 1 connected from 127.0.0.1:27016
18:18:19.719 [19336] [net] peer 1 connected from 127.0.0.1:57802
18:18:19.720 [ 8176] [lua] SELFTEST connected: host state=connected, client state=connected, 15 ms
18:18:19.726 [ 8176] [lua] SELFTEST host received SelfTestPing from peer 1, equal=true
18:18:19.732 [ 8176] [lua] SELFTEST client received 1001, reply equal=true, echoed sample equal=true
18:18:19.738 [ 8176] [lua] SELFTEST unreliable message: received on channel 1, x=1.5
18:18:19.741 [19336] [net] peer 1 disconnected
18:18:19.741 [ 8176] [lua] SELFTEST client disconnected; host noticed=true, host state=listening
18:18:19.744 [ 8176] [lua] SELFTEST PASS (31 ms)
```
The thread ids show the Lua work on the game thread (8176) and the ENet work on the two network
threads (19124, 19336). The sample table covered nested tables four levels deep, UTF-8 strings,
a 300-byte string, ints, floats, negative numbers, 2^40, booleans, a mixed array, an empty table,
and integer and float keys.

## S5: two instances on one PC

```
start x64\Hades.exe (pid 9572) -> main menu
start x64\Hades.exe (pid 2892) -> after 15 s: alive, MainWindowTitle "Hades Already Running", 62 MB,
     message box text "Please close any other instances of Hades.exe ..."
close it (WM_CLOSE); start x64Vk\Hades.exe (pid 19608) -> same "Hades Already Running" box
```
* The second process does not exit by itself. It waits on the message box. It had already loaded
  `HadesModCore.dll` and `HadesOnline.dll`, but never created a Lua state, so it wrote no log
  lines and did not touch port 27016.
* The first instance stayed healthy throughout.
* We did not work around the check.

Conclusion for the workflow:
* Game-to-game testing needs a second PC (`package.ps1`).
* On one PC, network code is tested with `net_selftest.exe` and the in-process two-transport
  self-test.

## Findings and open problems

1. **Two Lua runtimes in one process (important for M1+).**
   * The engine links Lua 5.2 **statically**: `EngineWin64s.dll` does not import `lua52.dll`, and it
     contains Lua's own error strings. The upstream mods, and ours, call the separate `lua52.dll`
     (loaded from `x64\`) on the engine's `lua_State`.
   * Most of the API works across the two copies, because both use the same struct layout and the
     allocator and string seed stored in the state. Two things are private to each copy, though:
     * Lua 5.2's static `dummynode_` (`ltable.c`). If code in `lua52.dll` adds a key to an
       engine-created table whose hash part is empty, it writes into the engine's read-only dummy
       node. If its GC frees such a table, it frees that static node.
     * The `longjmp` target of `lua_error`.
   * Upstream evidently lives with this. Our code is defensive:
     * every table we create gets a non-empty hash part;
     * we never call `luaL_error`/`luaL_check*`;
     * we never add keys to game tables.
   * The probe in `HadesOnline.dll` shows that the engine PDB exposes the public C API.
     `GetSymbolAddress` resolves `lua_pushlstring`, `lua_createtable`, `lua_setfield`,
     `lua_rawseti`, `lua_next`, `lua_tolstring`, `lua_settop`, `lua_type`, `lua_pcallk` and
     `luaL_loadbufferx`, for example `lua_pushlstring engine=0x7ffb2ba586c0`. Internal `luaH_*`
     symbols do not resolve.
   * **Recommendation:** in M1, route our Lua calls through a function-pointer table filled from
     the engine symbols. The test executable would keep the `lua52.dll` table. That removes the
     problem for our code.
2. The Documents folder is redirected to OneDrive (`...\OneDrive\文档`). The game uses that folder,
   and so do our log and the save backup. Paths in DESIGN.md that say
   `%USERPROFILE%\Documents` are wrong on this PC.
3. HadesModCore loads mods from its `DllMain`, under the loader lock. `HadesModInit` must stay
   trivial (no threads, no shell calls). At that point `IModApi::gameVariant` may still be
   `UNKNOWN`, because `HooksSystem` sets it when it is constructed; we read it later.
4. The ENet connect timeout to a dead address is about 7.5 s (`enet_peer_timeout(0, 5000, 5000)`
   plus retransmit timing). This is fine for M1; make it configurable later.
5. Not verified: the Co-op entry inside "Select gamemode", and any actual co-op gameplay. Neither
   was exercised.
6. The concurrent S3 work in `tools\pdbsurvey\` was not touched.

## Current state of the game folder

**Mods are deployed** (deploy without `-SelfTest`, 55 files):
* the loader in `x64` and `x64Vk`;
* `Content\Mods\{TN_MainMenuAPI, TN_CoopMod, HadesOnline}`;
* the manifest `Content\Mods\HadesOnline.deploy-manifest.json`.

`selftest.flag` is not present. To remove everything:
`powershell -NoProfile -ExecutionPolicy Bypass -File tools\deploy.ps1 -Uninstall`.
