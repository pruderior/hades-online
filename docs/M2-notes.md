# M2 notes: the game's run / room / encounter flow (facts for stage 2)

Written during M2 stage 1 (0.6.0-dev, 2026-12-11). Script references are to the
shipped `Content\Scripts\*.lua` (V1.38290); engine references to
`x64\EngineWin64s.dll` by PDB symbol (RVA). Everything below was read in the
scripts or seen in game on this PC (two game instances, `docs/evidence/m2-stage1`).

## 1. Map changes (what stage 1 hooks)

| Host action | Script path | Ends in |
|---|---|---|
| run start (courtyard window, or the pact screen's start) | `UseEscapeDoor` (DeathLoop.lua 312) -> `StartOver` (322) or `UseShrineObject` -> `CloseShrineUpgradeScreenAndStartOver` (MetaUpgrades.lua 1788) -> `StartOver` | `EndRun`, `StartNewRun(prev)` (RunManager.lua 217: new CurrentRun, `CreateNewHero`, keepsake/assist/aspect from GameState, `InitHeroLastStands`, `ChooseStartingRoom`), `LoadMap{Name = CurrentRoom.Name}` |
| exit door in a run | `AttemptUseDoor(door)` (RoomManager.lua 1769: `door.ReadyToUse`, `CheckRoomExitsReady`, door presentation) -> `LeaveRoom(run, door)` (4991) | hero part (ClearEffect, trait uses `UsesAsRooms`, `CheckDoorHealTrait`), exit presentation (walks the hero into the door), `CleanupEnemies`, `RoomHistory` += room, `CurrentRoom = door.Room`, `SaveCheckpoint{_Temp}` + `ValidateCheckpoint{true}`, `LoadMap{Name = nextRoom.Name}` |
| death | engine kill -> `Kill` (Combat.lua 3043) -> `KillHero` (DeathLoop.lua 2) -> `HandleDeath` (47) or `CurrentRun.DeathFunctionName` | `SaveCheckpoint{StartNextMap = "DeathArea"}`, `LoadMap{DeathArea}` |
| House doors (bedroom, courtyard, office) | `DeathAreaSwitchRoom(source, args)` (DeathLoop.lua) with `NextHeroStartPoint/EndPoint` globals | `SaveCheckpoint`, `LoadMap{args.Name}` |
| Give Up (pause menu) | engine only: `sgg::PauseScreen::GiveUpToMainMenu` (confirm dialog, `SaveValidCheckpoint`, main menu) | no Lua |
| others | `LeaveRoomWithNoDoor` (RunManager.lua 5644), Narrative `LoadMap`, ending (`DeathAreaBedroom`) | `LoadMap` |

`LoadMap` (Main.lua 669) = `KillMapThreads()` + `LoadMapInternal` + `wait(0.01, "MapLoad")`:
it must run in a coroutine (`thread`). After the load the engine fires
`OnPreThingCreation` (RoomManager.lua ~140: random prop swaps, `PreThingCreationUnthreadedEvents`,
`FlipMapThings` from `CurrentRoom.Flipped`) and `OnAnyLoad`: RoomManager.lua 219 calls
`StartRoom(CurrentRun, CurrentRun.CurrentRoom)` for a `RoomData` map, or
`RestoreUnlockRoomExits` when `CurrentRoom.ExitsUnlocked`; DeathLoop.lua 110/131 call
`StartDeathLoop` / `DeathAreaRoomTransition` for House maps. The Lua state survives
`LoadMap` (it is rebuilt only when a save is loaded).

The Lua state is the same across rooms, so the guest can replace `CurrentRun`
and call `LoadMap` itself: the normal `StartRoom` then runs for the host's room
object (stage 1 does exactly that). Random parts of a room start that differ per
PC: `OnPreThingCreation`'s `RandomSwaps` (props), `RandomizeBreakables`,
`ChooseNextRewardStore` (RNG), `HandleSecretSpawns` (gated on the guest). The host
calls `RandomSetNextInitSeed()` before every `LoadMap` (`GetGlobalRng().seed` is
printed by `StartRoom`); sending that seed would make the guest's room start
deterministic too.

## 2. Where enemies are created and set up

* Encounter spawns: `StartRoom` -> `StartEncounter(run, room, encounter)` (RoomManager.lua 2500)
  -> `RunEvents(encounter)` -> `EncounterSets.EncounterEventsDefault`:
  `HandleEnemySpawns` (RoomEvents.lua 402; waves, `HandleNextSpawn`) ->
  `SpawnUnit({ Name, Group = "Standing", DestinationId = spawnPoint, OffsetX/Y, ForceToValidLocation, DoActivatePresentation })`
  (engine, returns the ObjectId; RoomEvents.lua ~620) -> `SetupEnemyObject(newEnemy, CurrentRun, args)`.
  `newEnemy` is `DeepCopyTable(EnemyData[name])` plus spawn data.
* Pre-placed enemies (map editor): `StartRoom` -> `SetupPreActivatedEnemies(run)` (2226) ->
  `SetupEnemyObject` for each; room/encounter events `ActivatePrePlaced` / `ActivatePrePlacedUnits`
  (RoomEvents.lua 22 / 102) -> `Activate` + `SetupEnemyObject(s)`.
* Spawned by enemies: EnemyAI.lua 2754 (spawner), 3283 (transform), 3390, 3571 (summons), 4020
  (support unit) - all `SpawnUnit` + `SetupEnemyObject`.
* `SetupEnemyObject(newEnemy, run, args)` (RoomManager.lua 3990): shrine overrides, weapon
  choice (`SelectWeapon`, `EquipWeapon`), elite attributes, `ApplyEnemyModifiers`, health
  (`MaxHealth * HealthMultiplier`, shrine), `HealthBuffer` (armour), `RequiredKillEnemies[id]`,
  `ActiveEnemies[id]`, `AttachLua({ Id, Table = newEnemy })`. Health lives in the Lua table
  (`newEnemy.Health`); damage is Lua (`Damage`). The stage-1 health scaling multiplies
  `MaxHealth` and `Health` after `SetupEnemyObject` on the host (x1.5 per extra player,
  config `Room.EnemyHealthPerPlayer`; pots `Breakable*` and maps outside a run excluded).

## 3. AI threads, and an enemy without AI

* AI starts when the unit's activation presentation ends: `OnActivationFinished`
  (RoomManager.lua 4317) -> `SetupAI(CurrentRun, unit)` unless `unit.SkipAISetupOnActivate`.
  `SetupEnemyObject` sets `SkipAISetupOnActivate = true` when `args.IgnoreAI`.
* `SetupAI` (4367): `GroupAI` (one thread per group), `AIStages` (`StagedAI`), else
  `PickEnemyAI` -> `thread(SetAI, aiBehavior, enemy, run)` with `enemy.AIThreadName =
  "EnemyAIThread"..id`; `ActivateDumbFireWeapons` (`DumbFireAttack` threads).
* **An enemy without AI on the guest:** `SpawnUnit` + `SetupEnemyObject(newEnemy, CurrentRun,
  { IgnoreAI = true })`, then drive it from snapshots. Also do not run its
  `DistanceTriggers` / `SpawnUnthreadedEvents` / `OnSpawnVoiceLines` if they have side effects
  (they start in `SetupEnemyObject`), and keep it out of `RequiredKillEnemies` (or the guest's
  own `CheckForAllEnemiesDead` would end its encounter): set `RequiredKill = false` on the
  copy, or call `SetupEnemyObject` with the encounter gated as in stage 1.
* `CleanupEnemy` / `CleanupEnemies` (Combat.lua 2564) kill the AI threads by tag.

## 4. Enemy weapons

* AI loops (`AttackerAI` EnemyAI.lua 729 / `DoAttackerAILoop` 750 and the other behaviours)
  aim and call `FireWeaponFromUnit({ Weapon = enemy.WeaponName, Id = enemy.ObjectId,
  DestinationId = target })` (EnemyAI.lua 27, 132, 187, 235, 324, ...); dumb-fire weapons in
  `DumbFireAttack`; `FireWeaponOnActivationFinished` in RoomManager.lua 4322.
* Hook point for `EnemyFire`: wrap `FireWeaponFromUnit` on the host and send when `Id` is in
  `ActiveEnemies` (weapon, target id -> net id, angle `GetAngle{Id}`); on the guest call
  `FireWeaponFromUnit` on the mirror with the same weapon (the weapon must be equipped:
  `EquipWeapon` in `SetupEnemyObject` already does that for `WeaponOptions`).
* Animations: `SetAnimation({ Name, DestinationId })` from the AI scripts.

## 5. How damage reaches Damage() / Kill()

* The engine resolves hits and calls the Lua trigger `OnHit` (Combat.lua 2614) with
  `triggerArgs` (`AttackerTable/Id/Name`, `SourceWeapon`, `TriggeredByTable` = victim,
  `DamageAmount`, ...). `OnHit` -> `Damage(victim, triggerArgs)` (723): multipliers
  (`CalculateDamageMultipliers`), shields, `HealthBuffer`, `victim.Health -= amount`,
  `InvalidateCheckpoint()` when DamageAmount > 0 (Combat.lua 1248) -> `ValidateCheckpoint{false}`
  -> engine `SaveValidCheckpoint(ACTIVE_PROFILE, false)` (deletes `<profile>.v.sav`), and when
  `Health <= 0`: `thread(Kill, victim, triggerArgs)`.
* `Kill(victim, triggerArgs)` (3043): `KillEnemy` (1757: IsDead, records, loot/money drops,
  `RequiredKillEnemies[id] = nil`, `notifyExistingWaiters("RequiredKillEnemyKilledOrSpawned")`),
  presentation, `Destroy`. For the hero (`victim == CurrentRun.Hero`): `KillHero`.
* Hook points for stage 2: on the guest wrap `Damage` for victims that are mirrors (report
  `EnemyHit` with the computed amount, then restore the mirror's health from the snapshot);
  on the host apply reported hits with `Damage(enemy, { DamageAmount = n, AttackerTable =
  puppet, SourceWeapon = w, PureDamage = true })` or by subtracting and calling `Kill`.

## 6. How an encounter completes and unlocks the exits

* `StartEncounter` (2500): `StartEncounterEffects` (not for `NonCombat`), `InProgress = true`,
  `RunEvents(encounter)` - for generated encounters `HandleEnemySpawns` then
  `CheckForAllEnemiesDead` (RoomEvents.lua 877: `NotifyOnAllDead{ Names = {"RequiredKillEnemies"} }`
  + `waitUntil("AllRequiredKillEnemiesDead")`, then `InProgress = false`), then `Completed =
  true`, `EndEncounterEffects`, `wait(0.2)`, `if CheckRoomExitsReady(room) then
  UnlockRoomExits(run, room)`.
* `CheckRoomExitsReady` (3740): hero alive, **`ActivatedObjects` empty** (the room reward is an
  activated object until taken), no BoonMenu open, encounter completed. So with a reward on the
  floor the exits stay closed; the reward pickup (`UpgradeChoice.lua` 940,
  `Interactables.lua` 608/703/895/1152) calls `UnlockRoomExits` again.
* `UnlockRoomExits(run, room, delay)` (4792): `ExitsUnlocked = true`, room checkpoint
  (`SaveCheckpoint{_Temp}` + `ValidateCheckpoint`), `DoUnlockRoomExits` (4853: rewards for the
  next doors, `RandomSynchronize`, door activation, `ReadyToUse`). Both are gated on the guest.
* Rewards: `SpawnRoomReward` (RoomEvents.lua 1385) is a room/encounter event; with
  `WaitUntilPickup` (RoomOpening) the room start WAITS (`waitUntil(BoonMenu)` or `OnUsed<id>`)
  until the boon is taken, before the encounter starts.
* Stage 2: the guest must not run any of this; `EncounterEnd` from the host should set
  `Encounter.Completed`, then `UnlockRoomExits` can run on the guest only for the door visuals
  (`DoUnlockRoomExits` creates the door rewards with the guest's RNG: take the doors' rooms
  from the host's next RoomState instead).

## 7. What a guest must not run (stage 1 gates, `scripts/net/SyncRoom.lua`)

`StartEncounter`, `SetupPreActivatedEnemies`, `HandleSecretSpawns` (Chaos gate, well, shop,
fishing), `SpawnRoomReward`, `DoUnlockRoomExits`, `UnlockRoomExits` (in run rooms); any
`SetupEnemyObject` that still happens in a run room destroys the unit (logged; none seen);
map changes: `AttemptUseDoor`, `LeaveRoom`, `UseEscapeDoor`, `StartOver`,
`DeathAreaSwitchRoom`, `LeaveRoomWithNoDoor`, engine Give Up; `KillHero` in a run (downed
rule). What still runs on the guest: `StartRoom` up to the encounter (hero setup, camera,
music/ambience, entrance presentation, locked exit doors, room art, trait threads), the
fork's puppet creation at the entrance.

Also found (fixed in stage 1, they would hit stage 2 too):
* the coop fork ran `StartEncounterEffects` / `EndEncounterEffects` and spawned a room reward
  for every hero (puppets included); a puppet's reward waited for a pickup that never comes and
  held the host's room start forever -> online, only for this PC's hero;
* `HeroContext.RunWithHeroContext(Await)` lost errors (Await then waited forever) -> pcall + log;
* a remote player's health bar was attached (`SpawnObstacle{ Attach = true }`) to the previous
  map's unit id right after a map load -> engine crash in `sgg::Thing::AttachTo`
  (`ScriptAction::SpawnObstacle` -> `Obstacle::AttachTo`), then the engine's crash handler ran
  the bug reporter (BasecampBugReporter, .NET), which deleted `Profile1.v.sav` (slot 1!) -
  stopped by the dev guard both times -> bars only after the fork made the map's puppets
  (`PuppetsReady`), and the bug reporter is not called during an online session or with dev
  switches (`app/BugReportGate.cpp`).

## 8. Measurements (this PC, two instances, 127.0.0.1)

From `docs/evidence/m2-stage1/s1-session-A-*` (2 runs, 3 players: host, guest instance, dev
fake player) and `s1-session-B-*`:

| | value |
|---|---|
| CurrentRun on the wire at run start (`RoomOpening`, encoded, heroes dropped) | 26.9 KB (2 messages) |
| after 1 / 2 / 3 / 4 rooms | 35.4 / 44.4 / 39.8 / 43.4 KB (3 messages); second run 35.5 / 44.5 / 41.1 / 42.6 KB |
| after 5 rooms (death -> DeathArea) | 51.1 KB (run 1), 46.7 KB (run 2); in the House 48.9 KB |
| values left out by the codec | 5-6 (functions inside CurrentRun) |
| host: encode at LoadMap | 0.2-0.4 ms |
| host: send (RoomState + RunOffer + 2-3 RunChunk of 32 KB) | 0.1-0.2 ms |
| guest: RoomState -> run complete | 0 ms (16 ms once; same PC, no network delay) |
| guest: decode | 0.3-0.5 ms |
| host: LoadMap -> its OnAnyLoad | 250-625 ms (RoomOpening after StartOver the longest) |
| guest: its LoadMap -> its OnAnyLoad | 297-656 ms; the guest stands in the new room ~0.3-0.7 s after the host |
| save transfer for a late join (0.3.0 path, unchanged) | 628 KB in 20 chunks, < 10 ms on 127.0.0.1 |

On a real network add the RTT and ~45 KB per room change; the per-room cost is small
compared to the map load. The run grows slowly because rooms in `RoomHistory` are small
(the size even drops when the current room is a small one).

## 9. Recommendations for stage 2

* **Enemy mirrors**: hook `SetupEnemyObject` on the host (after the stage-1 health scaling)
  to assign a net id and send `EnemySpawn`; on the guest create the mirror with
  `SpawnUnit` + `SetupEnemyObject(e, CurrentRun, { IgnoreAI = true })` with `RequiredKill =
  false` (not in `RequiredKillEnemies`) and the stage-1 `SetupEnemyObject` gate opened only for
  these calls. `SkipAISetupOnActivate` keeps `OnActivationFinished` from starting the AI.
* **Snapshots**: `GetLocation` / `GetAngle` / `Health` / `HealthBuffer` of `ActiveEnemies`
  at ~15 Hz unreliable; teleport-correct like the puppets (deadband) - enemies move fast
  (dashes), so interpolate on the guest rather than teleporting every snapshot.
* **Fire**: wrap `FireWeaponFromUnit` on the host (Id in `ActiveEnemies`) -> `EnemyFire`;
  the guest fires the same weapon from the mirror; projectiles then hit the guest's own hero
  through the normal `OnHit` -> `Damage` path (decision 21: the hit PC decides).
* **Damage by guests**: wrap `Damage` on the guest for mirror victims: compute as usual
  (numbers, hit effects), send `EnemyHit`, restore `Health`; never call `Kill` for a mirror
  (only on `EnemyDeath`). On the host apply with `Damage(...)` so shields, armour and boss
  thresholds keep working. Puppet hits on the host must stop dealing damage then.
* **Encounter end**: send `EncounterEnd` when the host's `StartEncounter` returns (after
  `Completed = true`); the guest then only needs the door visuals (`UnlockRoomExits` /
  `DoUnlockRoomExits` gated today; door rewards must come from the host's data).
* **Risks**: (1) `SetupEnemyObject` side effects that use the guest's RNG (weapon choice,
  elite attributes, `RandomFlipHorizontal`, speed) - copy the host's choices in `EnemySpawn`;
  (2) bosses and `AIStages`/`GroupAI` enemies (M3); (3) enemies spawned by enemies (spawners,
  transforms at EnemyAI.lua 2754/3283) need the same mirror path; (4) the guest's
  `CheckForAllEnemiesDead` must never see mirrors (or it ends the guest's encounter);
  (5) any `SpawnObstacle{Attach}` on a unit that may be gone crashes the engine (see 7);
  (6) `RandomSetNextInitSeed` / `GetGlobalRng` - send the host's seed with RoomState so room
  starts that use RNG (breakables, props, reward stores) agree.
