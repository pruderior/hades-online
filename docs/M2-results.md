# M2 results

## 0.6.0 stage 2: enemy mirroring (0.6.0-dev, protocol 7; 2026-12-11, 08:13-09:49, this PC)

Two game instances on this PC (instance 1 = host on save slot 2, instance 2 = guest, IP
127.0.0.1, no Steam). Logs, screenshots and the self-test log are in
`docs/evidence/m2-stage2/` (`<session>-host-HadesOnline.log`, `<session>-guest-HadesOnline.2.log`).
Facts about the game found on the way: `docs/M2-notes.md` section 10.

### Summary

* Works: every host enemy of a run room gets a mirror on the guest (encounter spawns,
  pre-placed map units, enemies spawned by enemies, units made by projectiles, minibosses with
  armour, the first boss); mirrors walk, play the host's animations and fire the host's weapons
  at the guest's own hero; they die with the host's enemies; at every room end 0 mirrors and 0
  host enemies were left over. A guest's own hits (real mouse input) reach the host as
  `EnemyHit` and are the only damage the host's enemies take from that guest; sent =
  applied + unknown in every room; the same weapon hit deals the same number on both PCs.
  Puppets' hits deal 0 on both PCs. Mirror attacks hurt the guest's hero on the guest; the host
  sees it through HeroSnap. Downed rule: guest down -> stands at the encounter end; host down
  with the guest up -> encounter goes on, the guest finishes it, the host stands; everybody down
  -> the shipped death flow, both in the House; a second run follows. Late join in the middle of
  a combat room gets the live enemies; a guest leaving mid-combat does not disturb the host. The
  room-start seed is the same on both PCs in every followed room.
* Does not work / not done: the guest's own cast ammo lodged in a mirror (not tested: no cast
  key found for the real-input test); status effects, knockback and boon effects of the guest on
  enemies are not transferred (by design for M2); puppets' weapons still knock the host's enemies
  back; after the host's Give Up the guest stays in the room alone with no message; the guest's
  boss intro presentation fails (caught) because the boss table is the host's.
* Bugs found by the tests and fixed in this stage (each seen in a log, fixed, then not seen
  again): traps / blast cubes mirrored; a guest Lua update stopped by a script crash (mirrored
  MineToss -> BloodMine without a table); rubble damage reported twice; reported hits that took
  an enemy to 0 health without killing it; engine-made units taken for map units; per-room
  counters falling back to the totals; a late joiner's Lua update stopped by a follow 0.5 s after
  its save loaded; a log flood of the stall reason (stage 1 code).

### Sessions

| session | dev switches (host `autopilot.flag` / guest `devdown.2.flag`) | what drove the fight | used for |
|---|---|---|---|
| A | `mode=fight god=1 weapon=SwordWeapon timeout=150` / `nodown=1 god=1` | host: autopilot fires the host hero's sword (`FireWeaponFromUnit` on the hero, engine projectiles, `OnHit` -> `Damage`) every 0.3 s at the nearest required enemy; guest idle | A |
| B0, B | `mode=idle god=1 kill=1 timeout=200` / `nodown=1 approach=1 weapon=SwordWeapon` | guest: **real mouse input** (hd.ps1 into instance 2: 100 x left button 80 ms down / 220 ms up per burst, cursor right of centre); dev: the guest's hero is teleported 110 units left of the nearest mirror every 0.8 s; host idle and invulnerable, `Kill()` after 200 s | B, C, F |
| D | `mode=fight god=0 hostdown=3 alldown=5 runs=2` / `nodown=1 fight=1 dieonhostdown=1 dieroom=5` | both heroes by the autopilot's weapon fire; host not invulnerable | A (more rooms), D, E (2 runs), boss |
| E0, E | `mode=idle god=1 kill=1 timeout=120` / `room=2 delay=8 approach=1` | host idle, `Kill()` after 120 s; guest stands next to mirrors without attacking | C, D (guest), E |
| G | `mode=idle god=1 timeout=60` / `nodown=1 approach=1 god=1` | real keys into instance 2 (Q, right button) for the cast test | (cast not found) |

The first session A attempt (08:16-08:30) found the trap and per-room counter defects and is
not in the evidence; the second (08:31) found the BloodMine script crash; A is the third.

### Item by item

1. **Net ids and spawn.** `SyncEnemy.OnHostEnemySetup` after the stage-1 scaling (SyncRoom's
   `SetupEnemyObject` wrapper): net id, `EnemySpawn` with name, position, angle, health / max,
   `HealthBuffer`, the weapon `SelectWeapon` chose, elite attributes, `FlipHorizontal` seen
   during the setup, speed, scale, activation presentation, and the map ObjectId for a unit
   that `SpawnUnit` did not return and whose id is below 1000000. Guest: `SpawnUnit` (or this
   map's own unit, `Activate`d) + `SetupEnemyObject(e, run, { IgnoreAI = true,
   SkipSpawnVoiceLines = true })` on a copy of `EnemyData` with 48 spawn / death / AI script
   fields removed, `RequiredKill = false`, `CanBeAggroed = false`, the host's rolls applied after;
   `GameState.EnemySpawns` put back. Late / re-entering guests: `EnemySyncReq` after the
   followed map loads (and `EnemyRoom` when the guest loaded the save on the host's map).
   `host: EnemySpawn 44 HeavyRangedSplitterMiniboss (unit 1000001) at 7243,8663 health 1275/1275 armour 1325 ...`,
   `guest: mirror 173 Harpy3 = unit 510595 (this map's pre-placed unit) [sync] at 6330,3969 health 8400/8400`.
2. **EnemySnap.** 15.0 Hz, one unreliable message, 6 numbers per enemy; 31-114 bytes on
   average per room, p95 up to 148 (A_Combat10, ~12 enemies at once), 297 bytes for 20 enemies
   (self-test). Guest: host clock offset from the messages (min filter), 100 ms render delay,
   linear interpolation, engine locomotion toward the interpolated point (table A/B/D column
   "pos. error").
3. **EnemyAnim.** `SetAnimation` / `CreateAnimation` with an enemy as destination; played at
   the guest's render time. sent = played in every room (tables).
4. **EnemyFire.** `FireWeaponFromUnit` with an enemy `Id`: weapon, where the enemy stands and
   faces, the target as player / net id / itself / map object or point, the scalar arguments.
   `guest: EnemyFire 173 Harpy3 HarpyLassoLunge at puppet of player 1`,
   `guest: EnemyFire 2 Swarmer SwarmerMelee at this PC's hero`. sent = played in every room.
5. **Damage.** Guest: `Damage` runs as shipped up to `ProcessHealthBuffer`, which records the
   amount and leaves the mirror's health / armour alone; `EnemyHit {n, d, w, pj, c}` only for the
   hero's own weapons. Host: `Damage` in the puppet's hero context with the multiplier functions
   neutral, `SourceProjectile` / `AttackerWeaponData` set, `Kill` fallback. Puppets: `Damage`
   with a puppet attacker and a non-player victim returns at once on every PC; puppet units are
   `SetInvulnerable` on every PC (`player 2: puppet unit 39999 made invulnerable on this PC (ok)`),
   the fork's player (in)vulnerability calls no longer touch puppets; `OnHit` on a puppet victim
   was already dropped by the fork (`P2GodMode`).
6. **EnemyDeath.** `KillEnemy` on the host (and `g=1` for enemies that left without a kill);
   guest: death animation, `KillPresentation`, `Destroy` after `DestroyDelay`; no loot, money,
   records. Cast ammo lodged in a mirror is dropped by `CheckAmmoDrop` in the code - **not
   verified** (see "Not verified").
7. **Encounter start / end.** `EncounterStart` from the host's `StartEncounter` for the room's
   encounter, `EncounterEnd` from its `EndEncounterEffects` (with the list of live net ids);
   guest: `StartEncounterEffects` / `EndEncounterEffects` for its own hero (`guest:
   EndEncounterEffects for this PC's hero: done`), downed hero stands up, exits stay closed.
8. **Downed rule.** Table D.
9. **Seed.** RoomState `seed` = the host's `NextSeeds[1]` at its LoadMap; the guest's
   `RandomInit` used the same seed in every followed room (session D: 5 of 5 compared,
   e.g. -547256415, -713127156, 973070686). Pots and traps are set up on the guest (its own).
10. **Out of scope.** Shop (A_Shop01: no enemies; the autopilot's door wait fixed), NPC room
    A_Story01 (dialogue waits for the host's click; done by hand with hd.ps1 clicks on instance
    1), Chaos rooms RoomSecret01/02 (no enemies, followed), Infernal trove RoomChallenge01
    (11 enemies, all mirrored), miniboss A_MiniBoss04 (armour, engine-made fragments), first boss
    A_Boss03 Tisiphone: intro dialogue clicked through on the host; boss and its support unit
    mirrored (pre-placed map unit 510595), 46 fires mirrored, the host's hero died there by the
    boss's real damage -> down (guest up) -> guest downed itself (dev) -> run over, both in the
    House. On the guest the boss intro presentation raised a caught error
    (`RoomPresentation.lua:5316: attempt to index local 'boss'`); the boss fight itself ran.
11. **Measurements.** `[enemy]` lines: `ROOM host ...` / `ROOM guest ...` per room, `stats host`
    / `stats guest` every 5 s, the first 25-40 spawns / fires / hits / deaths per room, every
    refusal, `EncounterEnd` with the left-over comparison.
12. **Self-test.** `[11]` in net_selftest (EnemyLogic.lua: id table, snapshot codec and size,
    interpolation + host clock under jitter and loss, hit ledger, compile) and the protocol test
    (stage-1 0.6.0-dev / protocol 6 refused both ways with the version-mismatch text):
    `RESULT: PASS (50574 checks, 0 failed)` (`docs/evidence/m2-stage2/net_selftest.log`).

### Test A: host fights, guest idle (session A; B and D below add rooms)

Host: autopilot weapon fire (not keyboard input). Guest: idle, invulnerable (dev).
"spawns" = EnemySpawn sent / mirrors made; "deaths" = EnemyDeath sent / mirrors removed (despawn
in brackets); "fires", "anims" = sent / played; snapshots = sent / received, mean bytes;
"pos. error" = mirror vs. interpolated stream on every guest frame (mean / p95 / max, units);
"left" = host enemies alive / mirrors left at the room end.

| room | spawns (pre, by enemies, sync) | deaths | fires | anims | snaps, bytes | pos. error | left |
|---|---|---|---|---|---|---|---|
| RoomOpening | 2/2 (0,0,0) | 2/2 | 0/0 | 2/2 | 392/392, 31.5 | 29.8 / 53.9 / 65.5 | 0/0 |
| A_Combat14 | 3/3 (0,0,2) | 3/3 | 64/64 | 193/193 | 2166/2165, 53.7 | 20.5 / 57.6 / 65.4 | 0/0 |
| A_Combat13 | 6/6 (0,0,2) | 6/6 | 5/5 | 42/42 | 430/430, 46.5 | 28.7 / 57.4 / 67.1 | 0/0 |
| A_Combat04 | 7/7 (0,0,3) | 7/7 | 17/17 | 10/10 | 841/840, 57.7 | 13.7 / 55.0 / 67.8 | 0/0 |
| RoomSecret01 (Chaos) | 0/0 | 0/0 | 0/0 | 0/0 | 163/163, 31.0 | - | 0/0 |
| A_Combat12 | 10/10 (0,0,0) | 10/10 | 5/5 | 12/12 | 357/357, 59.1 | 16.3 / 57.3 / 65.5 | 0/0 |

Session D (both heroes fight; enemies spawned by enemies, engine-made units, armour, boss):

| room | spawns (pre, by enemies, engine-made, sync) | deaths | fires | anims | snaps, bytes | pos. error | left |
|---|---|---|---|---|---|---|---|
| RoomOpening | 2/2 (0,1,0,0) | 2/2 | 0/0 | 6/6 | 383/383, 31.8 | 8.6 / 27.9 / 27.9 | 0/0 |
| A_Combat14 | 4/4 (0,0,0,2) | 4/4 | 0/0 | 4/4 | 212/212, 38.3 | 7.5 / 43.9 / 63.3 | 0/0 |
| A_Combat15 | 8/8 (0,0,0,2) | 8/8 | 3/3 | 14/14 | 296/296, 44.4 | 15.1 / 56.3 / 78.2 | 0/0 |
| RoomSimple01 | 7/7 | 7/7 | 24/24 | 65/65 | 1379/1378, 53.2 | 16.2 / 59.0 / 66.8 | 0/0 |
| A_Combat07 | 6/6 (0,0,0,3) | 6/6 | 0/0 | 13/13 | 285/285, 44.0 | 23.1 / 56.8 / 65.2 | 0/0 |
| A_MiniBoss04 | 4/4 (0,0,3,1) | 4/4 | 45/45 | 43/43 | 288/288, 45.9 | 23.4 / 63.3 / 69.2 | 0/0 |
| A_Combat10 | 82/82 (0,35,0,0) | 82/82 | 28/28 | 300/300 | 939/939, 93.6 | 11.1 / 44.6 / 156.2 | 0/0 |
| RoomChallenge01 | 11/11 | 11/11 | 41/41 | 51/51 | 1452/1451, 70.6 | 10.3 / 32.0 / 121.9 | 0/0 |
| A_Combat20 | 15/15 (0,0,0,8) | 15/15 | 8/8 | 38/38 | 1461/1461, 49.2 | 31.8 / 43.3 / 93.9 | 0/0 |
| A_Combat18 | 33/33 (0,0,0,12) | 33/33 | 8/8 | 45/45 | 1432/1431, 59.8 | 19.4 / 16.8* / 74.8 | 0/0 |
| A_Boss03 (Tisiphone) | 2/2 (1,0,0,1) | 2/2 | 46/46 | 181/181 | 1607/1606, 49.3 | 12.0 / 56.1 / 407.9 | run over |
| run 2: A_Combat19 | 6/6 | 6/6 | 0/0 | 0/0 | 1416/1415, 51.4 | 27.8 / 51.9 / 65.2 | 0/0 |
| run 2: A_Combat13 | 13/13 (0,0,6,3) | 13/13 | 7/7 | 25/25 | 240/240, 57.4 | 18.8 / 60.0 / 71.2 | 0/0 |
| run 2: A_Combat21 | 8/8 (0,0,1,2) | 7/7 (+1 despawn / +1) | 3/3 | 13/13 | 370/370, 41.8 | 17.3 / 58.8 / 65.6 | run over |

\* p95 is over the last 2048 samples of the room, the mean over all of them.
Armour: `HeavyRangedSplitterMiniboss` health 1275 + armour 1325 (B, D), fragments armour 20;
guest hits took the armour first (`health+armour 2600 -> 2250 -> ... 1530`). No elite
(`EliteAttributes`) enemy appeared in these Tartarus rooms (the save's heat had none): elite
mirroring is in the code, **not verified**.

### Test B: guest fights by real input, host idle (session B)

Host idle and invulnerable (dev); enemies lose health only from `EnemyHit` (host `own hero hit`
lines: none in session B) and the 200 s `Kill()` fallback (only in A_MiniBoss04, see below).

| room | hits sent (dmg) | applied | refused | unknown | puppet hits on the host (dealt 0) | other hits on mirrors (dealt 0) |
|---|---|---|---|---|---|---|
| RoomOpening | 5 (500) | 5 | 0 | 0 | 94 | 0 |
| A_Combat14 | 11 (1495) | 11 | 0 | 0 | 201 | 3 |
| A_Combat07 | 8 (1415) | 8 | 0 | 0 | 26 | 0 |
| A_Combat16 | 9 (1725) | 9 | 0 | 0 | 44 | 1 |
| A_Combat19 | 8 (1120) | 8 | 0 | 0 | 78 | 0 |
| A_Combat01 | 17 (2060) | 17 | 0 | 0 | 104 | 2 |
| A_Combat03 | 21 (2630) | 21 | 0 | 0 | 108 | 4 |
| A_MiniBoss04 | 7 (1070) | 7 | 0 | 0 | 1350 | 0 |

In A_MiniBoss04 (before the engine-made-unit fix) the guest stood next to wrong units; the
host's `Kill()` fallback ended the room after 200 s. Session D (autopilot weapon fire on both)
adds 236 hits sent = 228 applied + 8 unknown (hits that arrived after the enemy reached 0
health), 0 refused. Session B0 (before the `DisplayDamageText` fix): 8 hits applied to 0 health,
enemies did not die, 382 later hits "unknown" - the defect described in M2-notes 10.3.

Damage per hit, same weapon (Stygian Blade, same save), host's own hits (session D,
`own hero hit`) vs. the guest's reported hits (B, D): SwordWeapon 60 (host 89x, guest 89x) and
105 (host 38x, guest 91x); SwordWeapon2 80 (host 3x, guest 24x). The guest also sent
SwordWeapon2 140 and SwordWeapon3 200 / 350 (dash-strike and third swing; the host's autopilot
does not use them).

### Test C: enemy attacks

* Session E, RoomOpening: the guest's hero (standing next to mirrors, no attacks, not
  invulnerable) went from 100/100 to 27/100 by mirror attacks; in A_Combat14 it had 6 when the
  dev downing hit it. Session B screenshot `B0-roomopening-guest-fights-instance2.jpg`: guest
  131/150 while the host's hero is at 150/150. The host's bar for the guest follows HeroSnap
  (`D-guest-down-seen-on-host-instance1.jpg`: "Player 2 (down)").
* Puppets: no damage line for a puppet victim on either PC (the fork drops `OnHit` for puppets;
  the new `Damage` wrapper never saw one); puppet units are engine-invulnerable on both PCs.
  Whether enemy effects (slow, knockback) reach a puppet unit was not measured.

### Test D: downed rule

| case | evidence |
|---|---|
| guest down -> stands at the encounter end | E, A_Combat14: `devdown: health 6 -> 0, KillHero` (dev call) 09:38:43 -> `the local hero went DOWN`; host: `player 2 is DOWN: its puppet lies down, the enemies stop targeting it`; 09:40:40 `EncounterEnd` -> `stands up with 50/100 health (encounter end)` |
| host down with the guest up -> encounter goes on, host stands | D, A_Combat15 (dev `hostdown=3`): `host: the local hero went DOWN` 09:10:00, guest kept fighting, 09:10:04 `stands up with 75/150 health (encounter end)`; same in A_Combat07 09:12:08 -> 09:12:09 |
| host down by real enemy damage | D, A_Boss03: Tisiphone took the host's hero to 0 (last Death Defiance used) -> `went DOWN` 09:22:58 (guest up) |
| all down -> run over for everybody | D, A_Boss03: guest `dieonhostdown` (dev) 3 s later -> host `every player is down: the shipped death flow` 09:23:01 -> both followed to DeathArea (`follow done: map DeathArea ... (run over)`); again in run 2, A_Combat21 09:27:53 |

### Test E: regression

| case | result |
|---|---|
| map follow over 2 runs | D: run 1 (14 rooms, death) -> DeathArea -> RoomPreRun -> run 2 (`new run: new hero`) -> 5 rooms -> death -> DeathArea; every map followed |
| late join in a combat room | E: guest started while the host's RoomOpening encounter ran; `EnemySyncReq ... 1 live enemies sent`, mirror made `[sync]`. E0 (before the fix): the guest followed 0.5 s after its save loaded and the courtyard's `UpdateWeaponKits` thread crashed its Lua update; fixed (no follow in the first 2 s of a map) |
| re-join on the host's map | E: the guest loaded the host's save on A_Combat21 (host there, enemies alive): `EnemyRoom` -> 5 buffered + 3 live enemies made `[sync]` with their current health (30/120, 120/120, 90/120) |
| guest leaves mid-combat | E, A_Combat21: instance 2 closed 6 s after the wave spawned (`x1.50 for 2 players` on those 3); host: `player 2 left ... its puppet removed`, room went on, `Kill()` at the timeout, exits opened; no further scaling lines (1 player) |
| host Give Up | E: pause menu -> Give Up -> OK on the host: host at the main menu, session still hosting; guest: its 3 mirrors removed as despawns, it stays in the room alone, the host shown as stalled, no text on screen (`E-host-gave-up-*.jpg`) |

### Test F: screenshots

`F-A_Combat14-enemies-instance{1-host,2-guest}.jpg`, `F-A_Combat14-after-instance*.jpg`,
`A-roomopening-spawn-instance*.jpg`, `D-house-after-alldown-instance*.jpg`,
`D-A_Boss03-tisiphone-instance1-host.jpg`, `B0-roomopening-guest-fights-instance2.jpg`,
`D-guest-down-seen-on-host-instance1.jpg`. The pairs are taken one after the other (focus
switch, about 2 s apart), so enemies in a pair are at different moments.

### Deviations from the design

* Pots and **traps** (`DamageType == "Neutral"`: spike traps, blast cubes) are each PC's own,
  like pots; not mirrored and not scaled.
* Pre-placed = not returned by `SpawnUnit` **and** ObjectId < 1000000 (engine-made units are
  spawned as new mirrors).
* Mirror movement uses the engine's `Move` toward a waypoint (walk animation) with pulls /
  teleports, not a teleport per frame; anims, fires and deaths are played at the same render
  delay as the positions.
* The guest reports the amount at `ProcessHealthBuffer` (after multipliers, before armour);
  the mirror's health is never changed locally (not "computed then put back").
* Only hits with one of the hero's own weapons are reported (rubble etc. run on both PCs).
* New messages beyond the design: `EnemySyncReq` (guest -> host, after each followed map) and
  `EnemyRoom` (host -> a guest that is on the host's map without a follow).
* `OnlineSend` returns the encoded size as a second value; new `OnlineEncodedSize`.
* Host stands up at `EndEncounterEffects` of the room's encounter (also its `EncounterEnd`).

### Known defects

* Host Give Up: the guest stays in the room with no host and no message (follows again only
  when the host loads a map in a session).
* Puppets' weapons still knock enemies back / interrupt them on the host (engine), although
  their damage is 0.
* Guest boss intro: caught error `RoomPresentation.lua:5316` (boss table) - no bar/intro text.
* Snapshot positions of flying / teleporting bosses: up to 408 units off for a moment
  (A_Boss03, teleport above 250 then).
* NPC / boss dialogue on the host needs the host's input (shipped); the guest waits.
* The guest's devdown test used a dev `KillHero` call; a guest going down by real damage alone
  was not reached (it had 6 health left).
* A guest instance created `HadesOnline\Guest.v.sav.bak` during the session (removed at the end;
  it is not in the backup).

### Not verified

* Guest's cast ammo lodged in a mirror coming back (item 6): Q fired the bow's special
  (BowSplitShot, 3 hits sent / applied), right button fired nothing; no cast happened.
* Elite (`EliteAttributes`) mirrors; `RandomFlipHorizontal` / speed / scale rolls (sent when
  rolled; not checked on screen).
* Pots / props matching between the PCs beyond the equal seeds (no per-object comparison).
* Enemy status effects / knockback on puppets; 3-4 players; two PCs over a real network.
* Real keyboard / mouse input on the host's side (the host always fought by autopilot weapon
  fire or stood idle).

### Files changed

`mod/HadesOnline/init.lua`, `config.lua`, `scripts/net/{SyncEnemy.lua (new), EnemyLogic.lua (new),
SyncRoom.lua, SyncHero.lua, Session.lua, DevAutopilot.lua}`, `scripts/coop/HeroContextWrapper.lua`,
`scripts/coop/hooks/{EnemyAiHooks.lua, VulnerabilityHooks.lua}`,
`native/src/lua/LuaBindings.cpp`, `native/tests/{EnemyTest.cpp (new), SessionTest.cpp,
TestUtil.h, net_selftest.cpp}`, `native/CMakeLists.txt`, `docs/M2-notes.md`, `docs/M2-results.md`,
`docs/evidence/m2-stage2/*`.

### End state

All Hades processes closed; `tools\deploy.ps1` without switches ("dev switches: none"), 0
`*.flag` in `Content\Mods\HadesOnline`, deployed `config.lua` equal to the repo's;
`net_selftest.exe` `RESULT: PASS (50574 checks, 0 failed)`. Saves: slot 2, `HadesOnline\Guest.*`
and `activeProfile` restored from `C:\Users\89718\workspace\m2s2-backup-20261211` and equal to
the hashes taken before the tests; `Profile1.sav`
228274ee360401312845673b15d42f6ee39fa36d589fac4a7a222122fa3ea7d1, `Profile1_Temp.sav`
68d6f2bcb95cdaf2e9c3130a237a480642c74d4a10ae7c808f235b54869d9aac, `Profile1.v.sav` unchanged
(2023-05-28 20:09:33), `activeProfile` `53 47 42 31 08 00 00 00 50 72 6F 66 69 6C 65 31`, no
slot 3/4 files.

## 0.6.0 party (DESIGN 6.1 decision 23; 2026-12-11 21:00 - 2026-12-12 02:35, this PC)

All tests: games on one PC (`deploy.ps1 -MultiInstance`, instances 3 and 4 with their own
guest copies `HadesOnline\Guest3` / `Guest4`), slot 2, private lobby / IP, host autopilot,
guests `devdown "nodown=1 god=1 vote=random|host"`.

### Defects found and fixed

| Defect | Cause | Fix |
|---|---|---|
| Guests saw no boss in a boss room ("the same Fury twice standing", reported by the user: only the sisters' figures) | the guest destroyed the map's own boss unit when its room start set it up; the host's EnemySpawn named the same ObjectId, so the mirror pointed at a destroyed unit (`mirror unit 50002 name  at nil,nil`) | map units (ObjectId < 1000000) are kept for the host's mirror and destroyed only if no mirror takes them within 6 s; a mirror whose map unit is gone spawns a new one |
| Guests activated both sisters' figures in every Fury fight and never removed them | the guest wrapper activated every figure of the room | the host sends its boss's `SupportAINames` with the EnemySpawn; the guest shows only those and removes them with the boss |
| Guest camera stood still in boss rooms | the guest's BossIntro skipped the game's final `LockCamera` | the guest locks the camera on its hero |
| Boss dialogue only on the host (user) | by design until now | `BossText` / `BossTextEnd`: the guest shows the host's set and closes it when the host's closes |
| Host's boon god random instead of the door's god (online) | the coop fork set `ForceLootName = nil` when no per-player loot had been chosen | kept online |

### Results

| Check | Result |
|---|---|
| Player list, 2 and 4 players | top right on every PC: `P1 Player 150/150`, ... own line gold with `*`; votes next to the names while the doors are open |
| Door vote, 4 players, a full Tartarus (13 rooms to A_PreBoss01) | every room: 4 votes, one drawn at random (e.g. `1:Hammer 2:Hammer 3:Obols 4:Obols` drew Hammer; `1:Artemis 2:Artemis 3:Chaos 4:Artemis` drew Chaos, the Chaos gate the guests spawned themselves, and all four went through) |
| Per-player rewards, 4 players | each guest got its own 7 rewards (boons, hammer, Centaur hearts); Darkness, keys, gems and the shop the host's alone |
| Independent boon options, 4 players, the same Ares room | host `AresRanged AresRush AresSecondary`; P2 `AresRanged AresRush AresSecondary`; P3 `AresRanged AresRush AresSecondary(Rare)`; P4 `AresRanged(Rare) AresSecondary AresWeapon(Rare)` - rolled on each PC from its own boons and its own offset |
| Boss room, 4 players (jump to A_Boss02) | Alecto exists on all three guests (unit 510595), the host's dialogue `Fury2WinStreak02` on all three, closed on all three 3 s after the host's |
| Lua errors | 0 on all four instances in every run |
| Slot 1 | unchanged after every session |

### Not verified

- A boss fought to its end with 4 players (defeat dialogue, sisters' attacks on guests).
- Real hands: a guest choosing a boon in the menu (the autopilot rolls the options and drops the reward).
- Elysium and later (doors, rewards and bosses there), Styx temple doors.
- Two or more PCs (all tests on one PC).

### Later the same night (02:35 - 02:50)

| Check | Result |
|---|---|
| 4 players, Megaera fought (host sword, 40 s, then Kill()), then on into Elysium | Megaera and the sisters' support unit mirrored on all guests; after her death all four voted the post-boss doors and went on to B_Intro and two Elysium combat rooms (every room voted: e.g. `1:Hammer 2:Hammer 3:Heart 4:Heart` drew Heart); 0 Lua errors |
| A guest choosing its boon in the game's menu (devdown `take=1` opens it with the game's HandleLootPickup, then real mouse clicks) | the guest's own Ares spoke to the guest about its bow; the menu offered the guest's own roll; the guest took `AresRangedTrait`, the host took nothing; the guest could vote only after taking it |

## 0.6.1: per-player shop, bosses to their end (2026-12-12 03:00 - 04:00, this PC, 4 games)

| Check | Result |
|---|---|
| Charon's shop, 4 players (jump to A_Shop01) | every guest got its own shop (own items, e.g. Aphrodite / Hermes with each player's own options, a hammer with each player's own bow options); each guest bought an item with a real E press (hd.ps1) and spent its own obols (101 -> 76) |
| Own purse | the guests kept their 76 obols in the next room (`Money=76`); the host's purse unchanged |
| Megaera fought to her death by real attacks, 4 players (host sword, 3 guests bows; no Kill()) | 65 guest hits applied on the host (714 damage), killed by the host's sword; on all three guests her own defeat presentation (camera, black backdrop, "FURIES VANQUISHED" banner); then all four voted on and went to Asphodel |
| Theseus and the Minotaur, 4 players (Kill() after 60 s of fighting) | intro dialogue on all guests and closed with the host's; both bosses' own defeat presentation on all guests; on into Styx; 0 Lua errors |
| Hades, 4 players (the hero steps onto his trigger point; Kill() after 40 s) | intro `LordHadesNoBoonsReaction01` and defeat `LordHadesMiscDefeat13` shown on all three guests and closed with the host's; the line each guest's own presentation would have picked (`LordHadesMiscDefeat11`) suppressed |
| Player list during a boss defeat | hidden while the game hides its HUD |

Bosses' words after a defeat: in the game only Hades, Charon and the Minotaur's early exit
have defeat dialogue; the Furies, the Hydra and Theseus have the banner and a voice line.

Not verified: Hades fought to the end through both phases and the escape's end (the surface)
with guests (Kill() skips his second phase, so his room never completed in these tests);
the Charon boss fight; the purging pool and Charon's well bought from by a guest.

## 0.6.2 (2026-12-12 evening): first two-PC test of 0.6.1, guest doors by hand

Two PCs over Steam (pc1 host on autopilot, pc2 played by the user): pc2 joined in 1 s, save
verified, the guest got and took its own Ares boon by hand. The host waited for player 2's vote
(the guest's log has the door set up, no vote) until the user quit. On one PC with two games a
real E press at the guest's door votes (`guest: votes door 410022`, again `430006` after the
window had focus). Changes: a refused guest door use is logged with its reason and shown
("Take your reward first, then choose a door"); obol logs skip free pickups (ammo); dev: the
host autopilot takes its boons through the menu (first option) instead of removing them,
guest `take=1` chooses the first option itself, guest `door=1` stands at the door for a real E.
Earlier in that session a slot-1 selection on pc1's slot screen (not by the test scripts) was
stopped by the guard (game terminated before the call reached the file system); slot 1 checked
unchanged.

## 0.6.3 (2026-12-12 evening): two-PC test of 0.6.2

pc1 host (autopilot, now taking its boons through the menu), pc2 guest played by its session,
over Steam. Rooms 1-9 of Tartarus: the guest took its own boon, Centaur heart and Pom (each
rolled on its own PC), voted by pressing E at the door every room; with different votes the
draw picked one of them (`1:Key 2:Gems` drew Key, `1:Zeus 2:Obols` drew Zeus). The player list
showed the 9-character Chinese name in full. Defects found and fixed in 0.6.3:

| Defect | Cause | Fix |
|---|---|---|
| Black screen for the guest in Charon's shop (A_Shop01), `StoreScripts.lua:388 bad argument #1 to 'insert'` | the shop room's start event CheckForbiddenShopItem puts an item into the room's shop list, which on the guest only exists once its own shop has spawned (RoomReward); the error cut the guest's room start short (no fade-in) | the guest runs it after its own shop has spawned |
| After a session, the host's `EasyMode = true` / `ValidCheckpoint = false` were written into the guest's own `Profile2.sjson` when it closed the game | guest mode restored the profile name but not the two engine options the host's save had set | the guest keeps its own values at guest mode on and puts them back at guest mode off |
| "(down)" on players in the House / courtyard | the hero table says IsDead there | shown only in a run |
| Vote texts over long names | column too close | moved left |

pc2's `Profile2.sjson` (options only, no save) still has the host's EasyMode/ValidCheckpoint from
that test: restoring it is the user's decision.

## 0.6.4 (2026-12-13): the user's 3-player test of 0.6.3

| Report | Finding | Fix |
|---|---|---|
| The third player could not join; the game started by itself after two joined | pc1 still had a test install (lobbyprivate.flag: private lobby, invisible to friends; menutest/autopilot started the run) left by an interrupted test | plain release reinstalled; rule: no test install is ever left on pc1 |
| First room: after P1 took its boon the enemies came and P2 could not take its own | the game refuses a boon while enemies are around; the guests' enemies are the host's | a per-player reward handed out before the fight: the host starts the fight when every player who got one has taken it (RewardTaken), at most 60 s, with a text for everybody; tested: fight starts 3-4 s after the guests' picks |
| P2 first, then P1: no enemies | the host ran the unfinished fix, the friend 0.6.3 (no RewardTaken): the host waited the 60 s | same fix, both on 0.6.4 |
| Guests' slows / stuns / poison do not reach the host's enemies | only damage was sent | EnemyEffect: an effect on a mirror right after this player's own hit is sent; the host applies it from that player's puppet (ApplyEffectFromWeapon); tested: Doom (DelayedDamage), OnHitStun, DemeterSlow, ReduceDamageOutput, ZeusAttackPenalty, IncreaseDamageTaken applied on the host; a few (CasterOnHitStun) cannot be applied |
| Red gems: everybody should collect only their own; a gem stuck on another player | a puppet's casts lodged in this PC's enemies dropped as real ammo here; dropped ammo flew to the nearest hero, a puppet, which may not take it | only this PC's own hero's ammo drops (CheckAmmoDrop by AttackerId); ammo a puppet touches goes to this PC's hero (not at full ammo); tested: other players' ammo refused on host and guest, the guest's own ammo back (3/3), no ammo stuck on puppets |

Two code-review passes (7 + 4 findings: late joiner in the reward wait, effects of other sources sent as own, ammo ping-pong at full ammo, delayed effect sent for the next room, ...) all fixed; a third pass found nothing significant. Tests on one PC with 3 games, 0 Lua errors.

## 0.6.5 (2026-12-13): review of the door vote and the per-player rewards

A review of SyncParty.lua found 11 problems; fixed:

| Problem | Fix | Tested (3 games, one PC) |
|---|---|---|
| DoorChosen carried the drawn player in `p`, the sender field: guests dropped it unless the host's own vote was drawn (old logs: 26 of 94 votes) | drawn player in `who` | guests received all draws, also of guest votes (players 2, 3) |
| DoorsOpen before the guest's map load: the load cleared the doors, the guest could never vote | ApplyDoors sets the doors again | - |
| a downed / AFK / never-reached player blocked the vote forever | downed players do not vote; a guest that has not set the doors up (DoorsApplied) within 15 s does not vote; 2 min after the first vote it closes (warning at 90 s) | downed guest: drawn at once; never-voting guest: closed at the deadline; acks 15 ms after DoorsOpen |
| a host door press after the draw: second LeaveRoom | swallowed | - |
| a guest vote for a door the host cannot use (Chaos cost, Erebus Heat, the well): forced through for free 6 s later | only usable doors drawn, others dropped with "choose again"; the well blocks the draw; no forced exit through a door with a cost; guests pay the Chaos gate's health | Erebus door drawn from a guest vote: host went through |
| door rerolls (Fated Persuasion) not synced | host's reroll sent (DoorReroll), votes for that door dropped; guests cannot reroll the host's doors | - |
| the guests' reward gate open by a global flag while SpawnRoomReward waits | the own copy passes by its args | first-room wait 3.0 s |
| ForceLootName not restored; a broken player list stayed on screen | restored; destroyed | - |

## 0.6.6 (2026-12-13/14): the user's 3-game test (host by hand, two bots) and a review of SyncRoom

The user's list (16 points) and what the logs showed:

| Report | Finding | Change | Tested (3 games, one PC) |
|---|---|---|---|
| Final boss: only P1 fought, P2/P3 stuck | the Hades room's entrance walks the hero to its end point and gives the input back there (`WithinDistance<end>`); on the guests it never arrived: no input and no hit counted for the whole fight | guests take the host's entrance (RoomStart, waited for up to 1.5 s before the load); a guest's entrance wait ends 6 s after the intro should be over | guests' damage on Hades 0 -> 18k/16k; "wait ended (input back)" logged |
| Players other than P1 at the fountain instead of the entrance (after each boss) | guests picked their own entrance; the test bots also teleported onto the fountain (it counts as an object to use) | host's entrance used (all rooms); bots skip non-rewards | 5-6 of 5-6 rooms "the host's" |
| Bots stuck in fountain rooms | the fountain must be used before the exits open (vanilla); the bot could not use it | bot: skips it | - |
| Other players drift into the door | a puppet's owner walked by the game's own script (entrance/exit: no input) slid without animation | HeroSnap `sm` (input not allowed): the puppet runs with ZagreusRun; puppets start at the room's start point | no errors (visual) |
| P1's real death ends the game | the host goes down like everybody (down rule); new: revive | revive: hold Interact 3 s next to a downed player | real E hold: player 3 up with 10/150 |
| Gamepad did nothing | player 1 got ControllerId -1 in keyboard mode | keyboard + own pad slot, AllowControlHotSwap | log "Keyboard (pad slot 0)" (no pad here) |
| Bow pose kept when not moving | vanilla (ZagreusBowFire chains to ZagreusBowFireEndLoop, CancelOnOwnerMove) | - | - |
| Chaos debuff not on P2/P3 | each player has its own Chaos boon and curse | - | - |
| P2 at 1 health | its own Chaos curse (damage on attack, MinHealth 1) and a bot attacking every 0.3 s | - | - |
| Pom room: no bot reward | the bots took theirs in under 2 s | - | - |

New: settings (Online page, Saved Games\Hades\HadesOnline\settings.txt; host's rules sent to the guests), enemy damage per extra player, revive, boss targets by DPS (8 s), damage share, player list with health bars and Death Defiances, test bots with the sword.

Review of SyncRoom (11 findings): SurfaceKillHero (end of an escape) no longer turns into the down rule; a downed host no longer stops its encounter's spawns / timers; down outside a fight stands up after 3 s; guests still loading count as up for 20 s; main menu clears the down state; a failed follow asks again; no double follow while the host loads; the God gauge resets per room on guests; an open boon menu is closed before a follow. Not changed: a rejoining guest gets the host's hero copy (#4), a guest's own House scenes can load a map (#11).

Tests: Hades fight (jump), 6-room and 4-room runs with 3 games, revive by a real E hold, settings sync (host +25% -> guests), Online page settings click (file written); 0 Lua errors.

## 0.6.7 (2026-12-14): the user's second 3-game test (host by hand, two bots)

| Report / finding | Cause | Change | Tested |
|---|---|---|---|
| "Corrupt" message, player 2 left | the dev bot's ModRequire call inside a running thread failed ("attempt to call a string value"); the engine's script-crash path showed the save message and went to the main menu | the bot loads SyncParty once at file load | - |
| Player 3 saw no boss (and no enemies) in Styx | GameState.ActiveMutators held a string on that guest: every SetupEnemyObject failed (RoomManager.lua:3190); the failed setup then destroyed the map's own Hades unit for good | non-table entries removed and logged at every follow; a map unit is never destroyed for a failed setup | - |
| Both after the same run transfer | 0.6.6's wait for the host's entrance ran after CurrentRun was replaced (the old map ran on with the new run) | the wait is before anything changes | 0 errors in 3 runs |
| Theseus: guests' hits stopped counting | this PC's copy of the boss's scripts made the mirror invulnerable in the engine (hits dealt 0, Damage never called) | boss mirrors kept vulnerable on guests (the host's boss decides) | - |
| Thanatos hits failed on a guest (MaxHealth nil) | 0.6.6's lifted invulnerability on a unit without health | never for units without health; bots skip them | - |
| The host waited 60 s for a crashed player's reward / kept it 3.5 min | a silent player counted as present | silent players skipped in the reward wait; the hold (below) | - |
| Settings in the ESC menu | - | native button on sgg::PauseScreen (native/src/menu/PauseMenuButton.cpp) closes the pause menu and opens a game Lua screen; a MainMenuAPI screen opened over the pause menu crashed the engine (HadesMainMenuApiLib) | button, page, click, change: no crash |
| Disconnect: hold and rejoin | - | host holds (simulation 0.005) up to reconnectWait s for a lost / silent player; the guest stashes its own hero and gets it back on a rejoin into the same escape (run token; forced RoomRequest) | drop in room 2: hold, rejoin after 9 s, own hero back, hold over |
| Stats | - | damage total / share / room / DPS (window: setting) per player in the list; summary back in the House; bosses by DPS | summary on host and the rejoined guest; list checked on screen |

Not changed: a guest whose game crashes is "stalled" until the host's hold ends (then dropped); pressing ESC on the in-game settings screen opens the pause menu first.

## 0.6.8 (2026-12-14): resume after a crash

The user asked for a checkpoint: after a crash, everybody goes on from the room where it happened with
everything before it kept, saved at each room's end.

| Case | Change | Tested (one PC, host bot + 2 guest bots) |
|---|---|---|
| A guest's game crashes / is closed | each guest writes its own hero (plus obols, the host's run token, the host's room nonce, room name and count) to `Saved Games\Hades\HadesOnline\stash-HadesOnline.resumeStart[.N].bin` 2 s into each room and `...resumeLatest...` every 10 s (native OnlineStashSave / OnlineStashLoad, the codec's bytes, about 65 KB, under 1 ms). Started again and joined, it sends a forced RoomRequest and the follow puts its own hero in | P3 killed and started again: back in 27 s with "latest" (the host still in that room), 66/150 health, own boons; the host held meanwhile |
| The host's game crashes | the host's save (made at the room's start) starts the room again with a new room nonce; a guest then takes its "room start" hero (same room name and count) | host killed, started again, save loaded, guests joined: both "room start (the host starts this room again)" |
| Everybody's game closed (go on another day) | the same, from disk | all 3 killed and started again: both guests got their own heroes back |
| Damage stats | the run's totals live in CurrentRun.HadesOnlineStats, so the host's save keeps them | code only: the bots ran in kill mode (no damage counted), then stopped at Sisyphus |
| Hold time | reconnectWait default 120 -> 180 s (a restart of the game takes about 30-60 s) | - |

Found and fixed during the test: reading the files at SyncRoom.lua's load called HeroState, which needs WeaponSets (not
defined yet at that point): the game mode failed to load on a restarted guest. Also: a guest back in a room it had started before no longer
overwrites that room's start hero with its mid-room state.

Not changed: when the host's game crashes, the guests go to the main menu and must press Join again (they do not retry by
themselves); dev "rejoin=1" retries every 10 s.

## 0.6.9 (2026-12-14): the user's test of 0.6.8 (host by hand, two bots)

| Report / finding | Cause | Change | Tested |
|---|---|---|---|
| P2 and P3 came back mid-escape with P1's gun and P1's boons | the guest's kept heroes carried the previous escape's run token (a "newrun" follow did not take the new one), and the host gave the escape its token only at the first LoadMap, after the game had saved: the rejoin was not recognised | the token on every follow; the host's StartNewRun sets the token before the save; a guest that was not in the escape until now looks for its own kept hero on every follow (a "newrun" follow too: the host's save may still be from the House) and drops kept heroes only of older escapes | host bot (spear) + guest bot (sword), guest killed in the first room and in a later room: both times back with its own sword and boons |
| Less smooth with the player outlines | the outline costs frame rate (side by side: smoother without) | setting "Player outlines": normal / thin / thick / off, each player's own, applied at once | toggled in game, every hero updated |
| No "Multiplayer settings" in the ESC menu in the courtyard | shown only with a guest connected | also while hosting alone | button shown with nobody joined |
| Choppy on the new monitor | Windows ran the 4K monitor at 59 Hz (60 fps cap; the game ticks 90/s) | the user's display set to 120 Hz (not a mod change) | 120 frames per 1 s in the foreground |
| Self-test failed on this PC | the tests read the player's own settings file (enemy health +0%) | the tests use their own values | all checks pass |

Not changed: a guest whose game crashed before its first kept hero of an escape still gets a copy of the host's hero.

## 0.6.10 (2026-12-14): downed look, everybody down, player list bars

| Question / finding | Cause | Change | Tested |
|---|---|---|---|
| Does P1 dying in the final boss fight end the game? | no: the Hades room (D_Boss01) is a run room; the hero's death has one way in (KillHero), the downed rule catches it | none | host bot jumped to D_Boss01, down 8 s into the fight: no death flow, Hades kept attacking P2, P2's hits went on (19009 -> 16266) |
| A downed player was invisible (only the name label was left), on its own PC and on the others' | the downed animation was the game's death animation (ZagreusDeadStartBlood: Zagreus sinks into the blood and is gone) | the surface's injured animation: he clutches his wound and kneels, and stays kneeling (ZagreusInjured_IdleToSickKneeling -> SickKneeling_Loop); its videos are loaded in every run room of a session (PreLoadBinks) | 3 games: P2, P1, P3 down one after the other: each kneels, seen on every PC |
| When everybody was down, only the host saw the death presentation; the guests saw the room until the House loaded | the death presentation runs only in the host's HandleDeath | the host sends "RunDeath"; each guest plays the game's DeathPresentation (an invisible stand-in as the killer) | 3 games: black-out, Zagreus in the blood pool, "God Mode" text on every PC, then the House |
| The summary in the House did not show when nobody had dealt damage | shown only with damage counted | also when somebody went down | 3 games, nobody hit: summary on every PC |
| The player list stayed on top of the death presentation | | hidden while every player is down | 3 games |
| Top-right health bars should look like the game's own | the list used the enemy bar art | the HUD's player bar (HealthBar + HealthBarFill, black for lost health), scaled to the old bar's width (236 px); down = all black | one game with dev panelpreview.flag (made-up players) |

## 0.6.11 (2026-12-18): the user's full run with a friend (Steam), host to the Hades fight

| Report | Cause | Change | Tested |
|---|---|---|---|
| The players do not see each other's boons | a puppet had the owner's weapon, aspect and keepsake only: it fired plain weapons | each PC sends the boons of its attack, special, cast and dash ("Boons"); the puppet's weapons get their visible property changes (projectile, fire effects, curse switches; no numbers). Its hits still deal 0 | 2 games: both puppets got the other's Ares boons (logs); not looked at on screen |
| Stuck on the Asphodel boat (B_Wrapping01) and at Cerberus (D_Hub) | the boat's start / landing (encounter events) and Cerberus leaving (his dialogue's ExitNPCPresentation) run only on the host: the walls between boat and exit, and the block in front of the boss door, stayed on the guests | a guest runs the boat's start and landing on the host's EncounterStart / EncounterEnd; the host sends "NPCExit" (object moved, block deleted) | 2 games: the boat's start and landing ran on the guest; Cerberus not run |
| After Hades' white shield P2 had no boss bar and no curse icons | not reproduced (2 games, bosscut=20: the guest's bar stayed through the shields); the curses of the other players were never on a guest's mirror | a guest rebuilds a living boss's bar missing for 1.5 s (logged with the call stack of its removal); the other players' curses now come with their puppets' boons | bar watch made a bar again once (before the intro: fixed to bars it had) |
| Are P2's damage and curses counted? | yes: 853 hits applied, 47 refused (invulnerable), 164 on dead enemies; Dionysus' curses and stuns applied on the host | none | host log |
| Steam: the host's game started when P2 joined; P3 could not join | the Online page went on for the host too once connected; in the game there was no invite button (P3's side unknown: no log) | the host stays on the page until "Start game"; ESC -> Multiplayer settings -> "Invite Steam friends" | 2 games: P2 joined, the host stayed on the page |
| Installing over an older version | a lost or unreadable install record stopped the install; running install.cmd from inside the zip gave a missing-file error | an old Hades Online install without its record is taken over (its mod folder backed up next to install.cmd); identical loader files are taken over; a clear message for the zip case; Chinese messages; "old -> new" version shown | upgrades from every release 0.1.0..0.6.9 to 0.6.10 in a fake game folder (before this change); the new code not run |

## 0.6.12 (2026-12-18): the user's 3-player run on 0.6.11 (Steam; P3 joined: the 0.6.11 start fix works)

| Report | Cause | Change | Tested |
|---|---|---|---|
| After a boss's stage change the other players deal no damage | a mirror kept the boss's FIRST stage threshold (AIEndHealthThreshold; no AI runs on it): past it the game's Damage cut every guest hit to <= 0, nothing was sent. Host log: P2/P3 totals flat after the first stage change in all three boss fights | the threshold is lifted for a guest's hit on a mirror (the host's boss applies its own) | 2 games, Hades cut to 20%: the guest's hits applied 8611 -> 1200 |
| Curse stacks (chill, hangover) differ between the players | each PC counted what it saw | the host sends its enemy's count ("EnemyStack": hangover, chill, rupture mark); a guest's own count on a mirror is hidden; every stack is reported (90 ms window) and applied at once from the weapon that worked before; curses a guest has no boon for are not reported as its own; the host's puppets do not add curses themselves | not run with these boons (bots take the first boon) |
| The host's Dionysus special looked plain for P2/P3 | 0.6.11 put the boons on a puppet only when they changed; the puppet's unit is new on every map. Also "Boons" was not forwarded between guests, and TraitName conditions were stripped (every aspect's variant applied) | on every map (1.2 s after the load); message "HeroBoons" (forwarded natively); TraitName checked against the puppet | 2 games, 4 rooms: boons on again after every map on both PCs |
| Guests have no well / purging pool | HandleSecretSpawns is the host's (gated on guests) | the host sends the two object ids ("RoomSecrets"); a guest makes its own there | 2 games, A_PostBoss01: both made and opened on the guest |
| Coins from urns should go to everybody | each PC's own | obols picked up from the floor (source an enemy / obstacle name, Sisyphus) go to every player ("HeroMoney") | 2 games: host picked up 3, guest got 3 |
| Broken urns / pillars not shared | each PC's own | "HeroBreak": an urn broken by a player's hero (or anything on the host) breaks elsewhere without coins; a pillar's stage change (DoReaction with SwapData) is repeated elsewhere | 2 games: urns and pillars both ways |
| Other players get nothing from non-boon rewards | Darkness, gems, keys, nectar are the save's (the host's) | the host's AddResource in a run room is repeated on the guests ("ResGain") | not run |

## 0.6.13 (2026-12-19): a guest's curses on the host's enemies, without guessing

Design principle stated by the user: every player must feel they are in ONE map fighting the SAME enemies. Host-only
things and per-PC copies are defects, not limits.

| Before | Change | Tested |
|---|---|---|
| The host tried the puppet's weapons one by one for a guest's effect (0.15 s each); effects of a boon's own projectile (Ares' rift: 75 of 75 failed on 2026-12-18) had no weapon on the puppet | the guest names the weapon of its last hit on that mirror (EnemyEffect.w): the host applies from it first; a weapon the puppet lacks is equipped on it | 2 games, 4 rooms: Doom applied from the named weapon at once; no failures logged |
| A puppet had only the visible string/switch changes of the slot boons: curses applied from it had default strength | every trait with weapon changes (all boons, hammer upgrades) is sent with its processed numbers (ChangeValue per index); the puppet gets them all in the owner's order, with the trait's own weapons equipped; once per map, new traits at once | 2 games: AresWeaponTrait 43 changes, AthenaWeaponTrait 50, on again after every map; strength not measured |

## 0.6.14 (2026-12-19): boss fights the same for everybody; tests without a window in front

From the audit (docs/BACKLOG.md, gaps 1, 2, 3, 6).

| Gap | Cause | Change | Tested |
|---|---|---|---|
| Tisiphone's arena shrinks only for the host | `Harpy3MapTransition` is a stage function of the host's boss AI | the host sends "BossScript"; a guest runs the game's function with its mirror (fade, teleport to the middle, walls, rubble) | 2 games, A_Boss03: twice on the host, twice "done" on the guest |
| Hades' phase changes only for the host | `HadesPhaseTransition` runs in the host's boss AI | the host sends "BossPhase" at its start and end; a guest does the player's and the room's part (invulnerable, casts cleared, arena groups, lights, health bar, phase number), not the boss's (dialogue is BossText; health, casts, tombstones are the host's); 40 s fallback | 2 games, D_Boss01: phase 1 -> 2 and 2 -> 3 "done" on the guest |
| Hades' heal tombstones are each PC's own | `HadesTombstone` is a neutral unit | `SyncRoom.SHARED_NEUTRAL`: mirrored like an enemy; a guest's own copies are destroyed | 2 games: the guest broke the host's tombstones ("killer puppet of player 2") |
| Invisible enemies are visible on guests | alpha, colour and `IsInvisible` are set by the host's AI only | the host sends "EnemyVis" when `IsInvisible` changes; the mirror fades and loses / gets its health bar | 2 games: Hades invisible / visible again on the guest; a non-boss elite after the thread fix: see the last run |

Found on the way: a tombstone Hades consumed leaves the host's snapshots (its unit is gone) but stays in
ActiveEnemies until the phase change; the guest removes its mirror after 5 s (orphan). Not changed.

Test harness (dev switches, not in a plain install): `bgrun.flag` (the game runs in the background from the start,
also at the main menu), `autoslot.flag` (the host loads slot 2..4 without the save-slot screen; never slot 1, only
with the dev slot guard), the autopilot advances dialogue lines that wait for a key, `mute.flag` (master volume 0).
A test now needs no window in front, no mouse and makes no sound; each game's window shows for a few seconds at
its start (the game cannot start minimised: its renderer fails on a zero-size window).

## 0.6.15 (2026-12-19): traps and hazards are the host's (audit gaps 4, 5, 9, 19)

| Gap | Change | Tested (2 games, background harness) |
|---|---|---|
| Every trap and hazard was each PC's own: other timing and targets, a guest's trap dealt nothing to the real enemy, a blown cube stood on the others | the 23 EnemyData types that inherit BaseTrap and the dart emitters are mirrored like enemies (`SyncRoom.IsSharedNeutral`): the host's trap has the AI (triggered by any hero, puppet or enemy), a guest's is a mirror playing the host's animations and fires. Never health-scaled. Not the hero's own bomb (GunBombUnit) | A_Combat14: 10 spike traps and 4 blast cubes mirrored from the map's own units; SpikeTrapWeapon fires played on the guest (at its hero, at the puppet, at a mirror); no errors over 5 rooms |
| A mine / blast cube blew up on the host only (the unit's death weapon; a mirror is just removed) | EnemyDeath carries `fz` when the fuse had burnt down; the guest fires the unit's FuseWarningWeapon from the mirror | two BlastCubeExplosion fired on the guest |
| Blood mines never seen by guests | the same two changes (a unit spawned by the host's enemy is mirrored; its blast as above) | not exercised: the thief died within 3 s both times |

Not covered: a regenerating blast cube (BlastCubeFusedRegenerating) is gone for guests after its first blast; whether a
guest's own hit lights a cube's fuse on the host was not seen in a game (the path is the one of every guest hit).

## 0.6.16 (2026-12-20): the user's 3-player clear on 0.6.15, two requested screens, companions, Charon's bag

From the host's log of the user's session (2026-12-19 evening, 3 players, Extreme Measures 4, clear):

| Reported / found | Cause | Change | Tested (2 games, background harness, Hades fight with EM4, a guest's hit kills) |
|---|---|---|---|
| After the boss fight P1's view followed another player | a guest's hit is applied on the host under that guest's puppet as `CurrentRun.Hero`; when it kills a boss, the game's kill presentation (`HadesKillPresentation`, `HarpyKillPresentation`, ...) locks the camera on "the player" = the puppet | the five boss kill presentations run as this PC's hero; `LockCamera` on another player's unit is turned to this PC's hero | log: "HadesKillPresentation ... was started as another player's hero: run as this PC's hero" in 4 of 4 runs; the camera itself was not looked at |
| P1 saw black for the whole third phase | Extreme Measures 4: `HadesReverseDarkness` is a vignette the game puts on unit 40000, i.e. only the host's hero; and the kill presentation stopped it on the puppet, so the host stayed dark after the kill | every guest gets the same vignette around its own hero (BossPhase `dk`), it ends when the boss mirror dies or the map changes; the kill presentation (now as the local hero) ends the host's | guest: "darkness ... on" at the phase change, "ends (the boss is gone)" at the kill, 4 of 4 runs |
| (log only) After the door of the last room nothing loaded; the host "went down", stood up, the party was stuck | a save that has seen the true ending ends the escape with an outro and a scripted `Kill` of the hero (`CheckRunEndPresentation`), which the downed rule turned into "down, revived" | the outro marks the death as scripted; guests play the same outro (`RunOutro`) and the death goes to everybody (`RunDeath`) | host "the outro Outro_Demises starts", guest "outro ... here too", both in the House with the summary 25 s later (1 run) |
| (found in these tests) The host's game stopped for good 0.7 s after a guest's hit killed Hades | `ClearStoredAmmoHero` clears the one HUD list of lodged bloodstones for the hero it runs as; the other hero's stones stay, and their drop reads the cleared list: a script crash in Combat.lua, which stops every script | the clearing runs for every hero on the PC, the list is never nil, a failed drop only removes its stone | crash seen once (run 3); with the change "2 stone(s) lodged in another hero ... cleared too" and the run went on to the House (run 4) |
| (found) A teammate's new boon put the puppet's traits into this PC's HUD trait column until the next own change | the coop fork switches the column to whichever hero's context a trait UI call runs in | a puppet's trait gets no HUD piece here; a whole-column refresh in a puppet's context runs as this PC's hero | "UpdateAdditionalTraitHint in a puppet's context ..." logged; before the change the column was put back 4-6 times per run by the new watchdog |

New:

| Feature | How | Tested |
|---|---|---|
| Damage sources panel (backquote key) | the host files every counted hit under attack / special / cast / dash (weapon sets), the effect name, or the weapon / projectile name; `DmgSplit` every 2 s; rows under the player list, Chinese labels when the game is Chinese; native `OnlineKeyDown` reads the key while the game window is in front | dev `dmgpanel=1`: panel rows logged on both PCs with the same numbers ("P2 ... 攻击 1,554 100%"); the key itself not pressed in a test |
| Teammates' boons in the boon details screen | every PC sends its hero's trait tables (`HeroTraits`, relayed); the tray gets a tab per player (click or 1-4); a teammate's tab opens the game's own screen for a display hero with that player's traits | see the table below |

Boon tabs and damage panel, 2 games (dev `boontabs=1`: 20 s into a room each PC opens the teammate's tab, then its own, then closes):

| Check | Result |
|---|---|
| Trait tables arrive | "player 2 has 6 trait(s) (6 known here)" on both PCs, counts follow every boon taken |
| A teammate's tab | "screen open, 6 icon(s), 2 tab(s), viewing 2 ... icons: DusaAssistTrait, SwordConsecrationTrait, ..., AresWeaponTrait": the teammate's traits, not this PC's (5 openings per PC) |
| Back to the own tab, close | "own tab: screen open, 7 icon(s) ... SpearSpinTravel, ..." then "closed"; the HUD column is this PC's again; no script error |
| Looked at once (host window in front for 3 s, 2 screenshots) | the teammate's tab shows that player's icons with the pinned detail card in Chinese; two tabs at the bottom centre; the damage panel under the player list reads "P1 Player 1 1,415 36% / 攻击 1,254 89% / 厄运 158 11% / RubbleFall 3 0% / P2 Player 2 2,554 64% / 攻击 2,554 100%" |
| Not tried | a click on a tab and the keys 1-4 (the dev switch calls the tab's own handler); a pad; 3 or 4 tabs; a teammate with more than 20 boons |

After the screenshots: the tab text "[1] Player 1" lost its brackets in the game's text boxes: now "P1 Player 1"; scenery damage (falling rubble, traps, lava) is one row "Scenery".

Companions (dev `assist=`), Charon's bag (dev `bag=1 steal=1 card=1`):

| Check | Result |
|---|---|
| A guest's Thanatos | "HeroAssist" both ways; the host applied `NPC_Thanatos_01_Assist` 3500 damage from the guest |
| Host's Skelly, guest's Dusa | host "EnemySpawn 53 DusaSummon" (the guest's call) and "EnemySpawn 54 TrainingMeleeSummon"; both mirrored on the guest |
| (found) The party's Dusa died to a guest's sword in 2 s | the guest's engine marks a hit on her invulnerable; the rule "the host decides" sent it and the host's Damage took her health. Hits on a mirrored companion are not sent and the host refuses them (Skelly takes the game's own small damage as before) |
| Charon's bag: host decides, a guest takes it | host "this shop has Charon's forbidden item: told to the guests", guest "spawned here too: ok"; guest's theft -> host "the theft plays here too, then everybody goes to the fight"; both in CharonFight01, BossCharon started and ended on both; the host's card -> the guest's traits hold DiscountTrait; both in the next room |

## 0.6.17 (2026-12-20)

Two reports from the user's 3-player clear of 2026-12-19 (through a side chat).

| Report | Cause | Fix | Test (2 games, background) |
|---|---|---|---|
| A downed player still dealt damage: the host was down for 40 s in the Hades fight and its total rose by 64 a second | "Down" is the mod's state, not the game's death. The game's chill aura loop (`MaximumChillThread`) ends when it sees `hero.IsDead` and never clears the `DemeterWorldChill` effect it had put on the enemies (100 s, 32 damage every 0.5 s); the game does not need to: for it the run is over | Every PC: a hit whose attacker is this PC's downed hero deals 0 on the host and is not sent by a guest; the host refuses hits and effects from a player it knows is down. The game's hero loops that end at `IsDead` (chill aura, auto retaliation, spear immolation, the two regenerations, the biome timer) are started again when the hero stands up in the same room | dev `hostdown=2 chill=1`, Megaera: "DemeterWorldChill put on 1 enemies right before the host's hero goes down", then "this PC's hero is down: its hit on Harpy (DemeterWorldChill, 20 dmg) deals 0" every 0.5 s; "damage this run" P1 675 from the fall to the end of the fight (P2 1700 -> 3008); at the stand-up "loop(s) that had ended while it was down run again: MaximumChillThread" |
| "In the shop before the last boss P1 bought the 450 boon and P2 no longer saw it" | The Styx hub is entered again after every wing and builds its shop from what the last visit left (`GetPreviousStore`); a bought item is taken out of the room's `Store.StoreOptions` (`RemoveStoreItem`). The Store is the host's (it goes to the guests with every room): what the host bought was gone for everybody at the next visit, and what a guest bought stood there again | The Store keeps its full stock; each PC keeps the list of what its own hero bought (the host's in its save, a guest's for the escape) and leaves those out of its own shop | dev `buyshop=first` (host) / `buyshop=last` (guest), D_Hub three times: visit 1 the host buys DemeterUpgrade, the guest a Pom; visit 2 host "the shop of D_Hub for this PC's hero: AresUpgrade, ChaosWeaponUpgrade, StackUpgradeDropRare x2, SuperGemDrop", guest "AresUpgrade, ChaosWeaponUpgrade, DemeterUpgrade, StackUpgradeDropRare, SuperGemDrop"; visit 3 each PC lacks its own two; "stock in the room's Store: 6" throughout |

Not exercised: the dev purchase calls the game's `RemoveStoreItem` and removes the item, without the boon menu and the obols (a real purchase with E was not made); 3 or 4 players; a guest that leaves and joins again in the hub (its list is gone: its bought items stand there again).

Seen once, not explained: in the first room of one run (LightSpawner and five Swarmers) neither PC's own hero hit an enemy for 150 s (the puppet's swings did reach them on the host, which count nowhere by rule; the enemies did not move or attack); the bot's timeout ended the room, the next room and three later runs were normal.

## 0.6.18 (2026-12-20)

The medium gaps of the backlog (rows 10, 11, 13, 15, 16, 17, 20). Two games on one PC in the background (slot 2,
muted, bots), logs only: nothing of this version was looked at on screen.

| What | Result |
|---|---|
| Survival room (`enc=SurvivalTartarus`) | host "encounter presentation sv sent", "objective set SurvivalChallenge sent", "objective upd SurvivalChallenge = 45 sent", "objective ok SurvivalChallenge sent"; guest "the host's encounter objectives SurvivalChallenge are shown here", "the host's SurvivalEncounterStartPresentation here: done" |
| Erebus (`enc=ShrineChallengeTartarus`), the guest's hero is hit | guest "this PC's hero was hit in the Erebus encounter: told the host"; host "player 2's hero was hit ...: failed for the party", "objective fail PerfectClear sent"; at the end host "the Erebus encounter was failed by a guest's hero: the consolation prize", "RoomReward RoomRewardConsolationPrize sent (every player gets their own)"; guest "own copy ... spawned" and taken |
| Thanatos (`enc=ThanatosTartarus`) | guest "the host's ThanatosPreSpawnPresentation here: done", "ThanatosEncounterStartPresentation here: done", "encounter objectives ThanatosChallenge are shown here"; the party won: guest "a Centaur Heart of this PC's own: spawned", "the host's objective ThanatosKills failed" |
| Death weapons | host "EnemyDeath 8 ChariotSuicide (..., death weapon ChariotRamDeathWeapon)", "EnemyDeath 11 BloodlessGrenadier (..., death weapon BloodlessGrenadierDeathDrop)"; guest "mirror 8 ChariotSuicide died: its death weapon ChariotRamDeathWeapon fired here: ok", the same for the grenadier (spawned with `elite=BloodlessGrenadier@2`); 3 fired in the room |
| A guest's on-kill boon (`trait=OnEnemyDeathDamageInstanceBuffTrait` on the guest) | host "EnemyDeath ... (killer puppet of player 2, weapon SwordWeapon, ...)"; guest "mirror 1 LightSpawner was this PC's hero's kill (SwordWeapon): its on-kill effects here: AresKillBuff" |
| Attack warnings | Erebus room: host "attack warnings sent 25" (Flash, Shake and attack sounds among the logged ones), guest "attack warnings played 25 (failed 0)" |
| (found) every hit of an enemy sent a Shake | the hit reaction shakes the victim for 0.15 s without a direction; only a shake longer than 0.2 s is sent now |
| (found) the consolation prize was the host's alone | it is a per-player reward now |
| Megaera (regression, `boss-bg.sh A_Boss01`) | killed 70 s after the fight began, her kill presentation on both PCs; 163 guest hits applied; no script error in either log |

Row 10 (the fight starts only when the host walks in) was read again in the game's scripts: `StartTriggerDistance`
is read in RoomManager.lua and set by no room or encounter, so every fight starts with its room. Nothing was changed.

A stall seen in the first room of one run (and once in 0.6.17): the spawner stood between pillar stumps, each bot
fired along one line from where it stood, and 400 fires of each hit nothing but the stumps; the other PC's puppet,
facing another way, did reach the enemies. The test bot now stands a quarter turn further round a target that is
alive after 40 fires. The spawner's Swarmers did not attack in those 150 s (the guest's hero, not invulnerable, kept
150/150): not explained.

Not exercised: the Infernal Trove; a survival room that is failed; Thanatos winning the race (no heart); Erebus in
the other two biomes; 3 or 4 players; a guest that joins in the middle of an encounter.

## 0.6.19 (2026-12-20)

The last medium gaps of the backlog (rows 12, 14, 18). Two games on one PC in the background (slot 2, muted, bots),
logs only: nothing of this version was looked at on screen.

| What | Result |
|---|---|
| Trove, the host starts and opens it (`jump=A_Combat14 trove=host`, a health trove) | host "the trove HealthChallengeSwitch3 on object 430084 (locked, ..., value 150, encounter TimeChallengeTartarus) sent to the guests (room start)", then avail, start, "encounter presentation chs", "objective set TimeChallenge", val 150 → 148 ..., "objective ok TimeChallenge", "presentation che", end, "open 58"; guest "the host's trove HealthChallengeSwitch3 on object 430084 made here", every state in the same order, "the trove's alarm here: done", "the host's encounter objectives TimeChallenge are shown here", "the trove was opened (Health 58): this PC's hero gets 58 health" |
| Trove, the guest starts and opens it (`trove=guest`, devdown `trove=1`; a gem trove) | guest "this PC's hero uses the trove: asked the host"; host "player 2 uses the trove (avail)", the fight ran, "player 2 uses the trove (end)", "open 8" |
| (found) a gem or Darkness trove's pickup lay next to the host's hero, for the host to fetch | with guests in the session the host's game takes the trove's pickups 1.2 s after the chest opens; test with `trovetype=Darkness`, opened by the guest: host "gained 118 MetaPoints (RoomRewardMetaPointDrop): added on every guest too", "the trove's drop RoomRewardMetaPointDrop taken for the party: ok"; guest "the host gained 118 MetaPoints: added here too" |
| Sisyphus (`jump=A_Story01`, host `npc=SisyphusMoney`, guest `npc=SisyphusMetaPoints`) | host's obols 104 → 211, the guest's stayed 104 (not shared any more); guest "a gift to NPC_Sisyphus_01 refused: the save is the host's"; guest "took 52 Darkness from Sisyphus: sent to the host's save", host "player 2 took 52 Darkness from Sisyphus: added to the host's save (ok)", both copies of the save at the same Darkness afterwards (not added twice on the guest); each PC "player N took ... from Sisyphus (shown as a text)" |
| Alecto (`boss-bg.sh A_Boss02 35`) | host "Harpy2 26 is invulnerable: sent to the guests" / "vulnerable again" (4 changes), "boss effect rage HarpyEnragedPresentation" ×3, "calm" ×1, 173 boss effects sent (the meter, 1% each); guest "invulnerability changes applied 4 (hits blocked here 8)", "boss effect meter ... here: done", "rage ... here: done", "calm ... here: done", failed 0; killed, her kill presentation on both PCs |
| Theseus and Asterius, Extreme Measures (`boss-bg.sh C_Boss01 30`) | host "Theseus2 2: boss effect dismount", "Minotaur2 3 is invulnerable", "boss effect rage TheseusEnragedPresentation", "Theseus2 2: boss effect wrath"; guest each of them "here: done", the invulnerability changes applied; killed, the kill presentation on both PCs |
| Hydra (`boss-bg.sh B_Boss01 15`) | first run: host "HydraHeadImmortalWavemaker 26 is invulnerable: sent to the guests", guest "a hit on mirror 26 ... is blocked: the host's is invulnerable now (not sent)"; the bot kept hitting the main head and the fight did not go on. The bot now picks a target that takes hits first. Second run: 4 invulnerability changes sent and applied (58 hits blocked on the guest meanwhile), host "HydraHeadImmortal 27: boss effect neck sent to the guests", guest "boss effect neck ... here: done"; killed, its kill presentation on both PCs |
| Script errors | none in either log of any of these runs ("Script Crash", "attempt to", "cannot wrap": 0) |

Not exercised: Eurydice, Patroclus, a gift to Bouldy, Charon's fight (cover pillars, his giving up), Asterius leaving
early (the Elysium mini-boss), a money trove, a trove with 3 or 4 players.

## 0.6.20 (2026-12-20)

The low gaps of the backlog (rows 21 to 30). Two games on one PC in the background (slot 2, muted, bots), logs only:
nothing of this version was looked at on screen.

| What | Result |
|---|---|
| Chaos gate from the room's start (`jump=A_Combat03 gate`) | host "A_Combat03 ... closed gate(s) of this room sent to the guests at its start"; guest "SecretDoor of the host (2000086) spawned here as 2000147 on secret point 487924 (0 units from the host's)", "stands here closed from the room's start"; at the exits "the host's 2 door(s) set up here (2 ok)" with no second spawn. The next room had an Erebus gate of the game's own roll: the same lines for ShrinePointDoor |
| Urn looks and valuable urns (`goldurn`: the host rolls with the chance x1000) | host "A_Combat03: the looks of 15 urn(s) sent to the guests, 4 of them valuable"; guest "the host's urn looks set here: 15 of 15 (4 valuable, 0 failed)"; the same in 4 more rooms |
| The party's room reward, taken by the guest (`reward=RoomRewardMetaPointDrop party=guest`, devdown `party=1`) | guest "the party's copy of the room reward ... spawned", "takes the party's room reward: asked the host"; host "player 2 takes the party's room reward ...: the host's game takes its item", "gained 12 MetaPoints ...: added on every guest too"; guest "the host gained 12 MetaPoints: added here too" |
| The party's room reward, taken by the host (`reward=GemDrop party=host`) | host "the party's room reward GemDrop was taken (by player 1): the guests' copies go", "gained 6 Gems"; guest "1 copy(ies) removed here", "the host gained 6 Gems: added here too" |
| Fishing by the guest (`fish=guest`, devdown `fish=1`) | host "fishing spot 507320 (sent to the guests, room start)"; guest "the room's fishing spot 507320 stands here too: ok", "this PC's hero fishes at the room's spot", "caught Fish_Tartarus_Legendary_01: sent to the host's save"; host "player 2 fishes at this room's spot: gone here", "player 2 caught Fish_Tartarus_Legendary_01: recorded in the host's save (ok)" |
| The run's clocks | host "the run's clocks go to the guests every 500 ms". First version (set only, every 2 s): the guest was off by 1.3 to 2.0 s at every message, its own run time did not run. With the guest's clocks driven by the host's "runs / stands": 5 corrections of 0.3 to 0.5 s in the first minute |
| Other players' damage numbers | host "damage numbers sent 282" (the Theseus fight; all were the guest's own hits, which it shows itself), guest "other players' damage numbers shown" 4, 2 and 1 in rooms where the host's hero or a trap did damage, 0 failed |
| Asterius leaving (`boss-bg.sh C_MiniBoss01`) | before the fix: guest "mirror 2 Minotaur2 died: the boss's own TheseusMinotaurKillPresentation" (row 22 confirmed). After: guest "boss effect exit MinotaurEarlyExitPresentation ... here: done", "mirror 2 Minotaur2 was taken away silently on the host (no defeat presentation): removed" |
| Frontal shield (`elite=ShadeShieldUnit@2`, only the guest attacks) | about 100 attacks at the shield bearer in 22 s, the bot turning round it; the hits that counted went to the host, and for the others the guest's hit code was never called (no line of the invulnerability path): a hit into the shield has no damage from the engine. Nothing to fix |
| Script errors | one in a first run (the guest's clock function was named before it was defined: "attempt to call global 'GuestTimers'"), fixed and rerun; none in either log of the runs after ("Script Crash", "attempt to", "cannot wrap": 0) |

Not exercised: the food of an Asphodel healing urn (code only), the Tight Deadline pact itself, a key, nectar or a
boss's reward as the party's reward, Charon's end of his fight, 3 or 4 players.

## 0.6.21 (2026-12-20)

Two things the user saw in a game on 0.6.20 and one requested setting. Two games on one PC in the background (slot 2,
muted, bots); for the two screen bugs one window was brought to the front for a few seconds and captured (no input).

| What | Result |
|---|---|
| The damage share bars at a room change, before the fix (captures of the host every 0.3 s) | the list fades at "RoomLeave"; the two bar frames (white outline, black inside) stay alone on the screen until the map goes black: the user's report |
| The same after the fix | no frame in the captures between the leave and the black screen; in the next room the list and both bars are back in place |
| Region cutscene on a guest (`jump=A_Boss01`, the bots go on to Asphodel) | host "the region cutscene starts (A_PostBoss01): told to the guests"; guest "the host's region cutscene (the Underworld map) starts: played here too", "the region cutscene here: done (8078 ms)", then "follow done: map B_Intro" 0.5 s later; "player list on ... shown again" in B_Intro (the HUD is back); 4 more rooms without an error |
| "Room rewards: only run growth" (`growth`: the rule on in memory, the settings file untouched), 7 rooms from the start and 5 rooms of Asphodel | host "only run growth: the next rooms' reward store is RunProgress (the game chose MetaProgress)" at every room; the doors offered: Heart, Hammer, Demeter, Pom, Obols, Shop, Zeus, Chaos, Heart, Ares, Pom, Zeus, Obols, Pom, Story. No Darkness, gems, key or nectar (the same start without the rule offered Darkness at the first door) |
| Errors | 0 "Script Crash" / "attempt to" / "cannot wrap" in every run |

The guest's window was captured through the cutscene: the Underworld map scrolls from Tartarus to Asphodel with the
pin, as on the host. The Online page shows the ninth setting "Room rewards: all kinds" (one capture in the lobby).

Not run: a trove with the rule on, the rule switched on in the middle of an escape, a click on the setting, the ESC
settings screen with nine buttons, the cutscene after Asphodel and Elysium, 3 or 4 players.
