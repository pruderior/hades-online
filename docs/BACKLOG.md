# Backlog

Design principle (the user, 2026-12-19): every player must feel they are in ONE map fighting the SAME enemies.
Anything that exists only on the host's PC, separately on each PC, or that one player does and the others do not
see, is a defect to fix, not a limit to document.

Source: a read-only audit of the mod and the game's scripts on 2026-12-19 (after 0.6.12, with the 0.6.13 work in
the tree). "Sure" says how the finding was reached: confirmed = read in the code, inferred = follows from the code
but not seen in a game. Nothing here was reproduced in a game for this list.

Two root causes cover most rows:

- Not mirrored at all: everything with `DamageType "Neutral"` is each PC's own (SyncRoom.lua `IsNotMirrored`,
  SyncEnemy.lua): every trap, blood mines, Hades' heal tombstones, lava splashes, story NPCs.
- Partly mirrored: of a mirrored enemy only `SetAnimation`, `CreateAnimation` and `FireWeaponFromUnit` are copied.
  Whatever else a boss or AI script does (arena changes, alpha, invulnerability, text, sound) runs on the host only.

## Requested features

| Feature | Notes |
|---|---|
| See the teammates' boons during online play (user, 2026-12-19) | DONE in 0.6.16: the game's boon details screen has a tab per player (click, or keys 1-4); a teammate's tab is the same screen built from that player's real trait tables (`HeroTraits`). Open: the tab is a snapshot (reopen to refresh); no tabs on the victory screen; pad navigation to the tabs was not tried. |
| Damage breakdown per player, toggled by a key (user, 2026-12-19) | DONE in 0.6.16: backquote key, under the player list; attack / special / cast / dash / each effect and boon source / Call / companion, numbers and shares, for the escape. Open: damage that reaches an enemy without a source weapon or effect name is "Other"; a source's label is its group (e.g. every Zeus effect is "Lightning"). |
| Chinese text for the mod's own UI | The damage panel has Chinese labels (0.6.16). The rest (menu, player list notes, door vote texts, settings, summary) is English: not done. |

## Gaps: high

| # | What the player notices | Now | Sure |
|---|---|---|---|
| 1 | Tisiphone's arena shrinking | FIXED in 0.6.14 | - |
| 2 | Hades' phase changes | FIXED in 0.6.14 | - |
| 3 | Hades' heal tombstones | FIXED in 0.6.14 (mirrored) | - |
| 4 | Traps and hazards (spike, dart, saw, axe, phalanx, archer, gas, poison traps, blast and spike cubes, lava splashes) | FIXED in 0.6.15: the host's, mirrored (EnemyData types inheriting BaseTrap); a fused unit's blast is fired on guests too. A regenerating blast cube is gone for guests after its first blast | - |
| 5 | Wretched Sneak blood mines | FIXED in 0.6.15 by the same change; not exercised in a game (the thief died before laying one) | - |
| 6 | Invisible enemies (Hades, elites that vanish) | FIXED in 0.6.14 (the thief going up into the air is another script: not covered) | - |
| 7 | Keepsake companions (Dusa, Skelly, ...) | FIXED in 0.6.16: a call is told to the others (`HeroAssist`) and played from the puppet; a summoned Dusa or Skelly is the host's unit, mirrored; a guest's companion damage counts. Seen in a game: Thanatos, Skelly, Dusa. Not seen: Megaera, Achilles, Sisyphus | - |
| 8 | A guest steals Charon's forbidden item | FIXED in 0.6.16: the host's game decides whether the shop has the bag (one bag for everybody); whoever takes it, the whole party goes to the fight; the host's card gives everybody the discount. Seen in a game (2 bots): bag on both PCs, a guest's theft, the fight, the card | - |

## Gaps: medium

| # | What the player notices | Now | Sure |
|---|---|---|---|
| 9 | Traps keep firing after the fight | FIXED in 0.6.15 (a guest's trap is a mirror without AI) | - |
| 10 | The fight starts only when the HOST walks into the trigger area | NOT A GAP (checked in 0.6.18): no shipped room or encounter sets `StartTriggerDistance`, every fight starts with the room; the enemies' aggro was already "any hero". What stays the host's: a room's distance triggers (voice lines; one pre-placed group in one room) | - |
| 11 | Enemy attack warnings (white flash, shake, tint, wind-up sound) | FIXED in 0.6.18 (the host's Flash / Shake / SetColor / StopFlashing and attack sounds on an enemy are played on the guests' mirror); counted in the logs, not looked at | - |
| 12 | Story NPCs (Sisyphus, Eurydice, Patroclus, Charon, Cerberus) | each PC's own copy; the host's conversation is not shown; a guest's own conversation gives it its own benefit; coins from a guest's Sisyphus are shared too (0.6.12 "Sisyphus" source), so they may double | copy confirmed, rest inferred |
| 13 | Thanatos encounter | FIXED in 0.6.18: his arrival, the kill race panel and a Centaur Heart of each guest's own when the party wins. The camera pan of his arrival is the host's | - |
| 14 | Infernal Trove | guests do not see it or its fight start; its alarm and timer panel go through the 0.6.18 code (not exercised); trove coins are shared, other trove rewards the host's | confirmed |
| 15 | Survival rooms | FIXED in 0.6.18 (countdown panel, start presentation, done / failed) | - |
| 16 | Erebus gate "don't get hit" | FIXED in 0.6.18: a hit on any player's hero fails it for the party; the consolation prize is one per player. The butterfly keepsake's bonus stays per PC | - |
| 17 | Enemy death explosions (on-death weapons) | FIXED in 0.6.18 for the nine that only deal damage (grenadier, pitcher, self-destruct, chariot, rat puddle, naked elite shade's trap, blast cube, both mines); the ones that make units were already mirrored as spawns | - |
| 18 | Other boss stage scripts (stage text, invulnerable bubble, Theseus' dismount, Asterius' armour colour, Hydra neck) | host only except animations and fires | inferred |
| 19 | Trap chains | FIXED in 0.6.15 (the host's fires are mirrored); not exercised | - |
| 20 | A guest's on-kill boon effects | FIXED in 0.6.18: the host names the killer, the killer's PC fires its on-kill boons (Ares' and Poseidon's kill buffs, Aphrodite's death weaken, the fists' kill buff, on-kill weapons, kill heal drops) | - |

## Gaps: low

| # | What the player notices | Now | Sure |
|---|---|---|---|
| 21 | Status effects from the host's traps or other enemies on mirrors | not shown (only hangover, chill, rupture counts are sent) | confirmed |
| 22 | Asterius retreating early | guests may see the boss-defeat presentation | inferred |
| 23 | Tight Deadline timer | each PC's own countdown | confirmed (drift inferred) |
| 24 | Asphodel healing urn food | only the breaker's PC | confirmed |
| 25 | Health fountain | each PC's own | confirmed |
| 26 | Fishing spot | host only | confirmed |
| 27 | Chaos and Erebus gates | guests see them only once the exits open | confirmed |
| 28 | Darkness, gems, keys, nectar and boss rewards lying on the floor | only on the host's floor (the gain is copied) | confirmed |
| 29 | Other players' damage numbers | not shown | confirmed |
| 30 | Which urns are valuable, optional extra exit doors | may differ (a random re-sync inside the host-only secret-spawn step) | inferred |

## Could not determine

- Whether a guest's Call (God's Aid) does real damage to the host's enemies and whether the other PCs see it
  (companions: answered in 0.6.16, see gap 7).
- Whether a guest has the art of the god Theseus calls.
- Cerberus' attack in the Hades fight on guests (Hades' darkness: answered and fixed in 0.6.16).
- Whether a guest sees the victory screen (run clear) at the same moment as the host, and what it shows there.

## Not verified in a real game (released on logs or code only)

- 0.6.18: everything of this version on screen (the panels, the alarm and Thanatos' arrival on a guest, the attack
  warnings on a mirror, a death explosion hurting a guest's hero); the Infernal Trove; Erebus in Asphodel and
  Elysium; 3 or 4 players.
- 0.6.12: the shared curse stack numbers; the host's resource gains on guests.
- 0.6.11: Cerberus leaving on guests; the in-game "Invite Steam friends" button.
- 0.6.13: that a curse applied from a puppet has the owner's strength (the property changes are applied; not measured).
- 0.6.16: the camera after a boss kill by a guest's hit (the log shows the presentation running as the local hero; not
  looked at); a click or the keys 1-4 on the boon tabs and the backquote key (dev calls and one screenshot only); the
  escape's outro on a guest (logged, not looked at); Megaera's, Achilles' and Sisyphus' companions; 3 or 4 players in
  any of the 0.6.16 changes.

## 0.6.18

- DONE: medium rows 11, 13, 15, 16, 17 and 20 (see the table). Row 10 turned out not to be a gap.
- Open (medium): row 12 (story NPCs), row 14 (the trove itself), row 18 (other boss stage scripts).
- Open: the camera pan and the input block of Thanatos' arrival are the host's; a guest sees the green screen, the
  text and hears the music, and keeps its controls.
- Open: of the game's kill code these run on a guest's PC for its own hero's kill: the last kill time, the
  traits' on-kill weapons and functions, the hero's on-kill weapons, the weapons' kill drops. Whatever else
  `KillEnemy` does for the killer still runs for the host's puppet only (not listed).
- Open: the encounter panel of a guest that joins or reconnects in the middle of an encounter is not shown (only
  the next value change brings it up).
- Explained (was "seen once" in 0.6.17): a first room where neither test bot hit anything for 150 s. The spawner
  stood between pillar stumps and each bot fired along one fixed line that a stump blocked; a puppet's swings from
  another direction did reach the enemies. The bot now moves a quarter turn round a target that survives 40 fires.
  Not explained: the spawner's Swarmers did not attack in that time.

## 0.6.17

- DONE: a downed player deals no damage; the hero loops that end at IsDead run again after a stand-up in the same room.
- DONE: the Styx hub shop's stock is per player across visits.
- Open: a guest that reconnects in the hub loses its list of bought items (they stand there again).
- Explained in 0.6.18: the first room where neither PC's own hero could hit the enemies (the test bot's fixed line of fire).
- Open: effects a downed guest had put on the host's enemies before it fell (a slow, a mark) stay until they run out; only their damage is stopped.

## Found in the 0.6.16 tests, open

- The escape summary counts the scripted death at the end of a clear as "down 1" for a guest.
- A script error in any game thread stops every script of that game for good (the engine's rule; the mod only keeps
  the bug reporter away from the save folder). Each such error must be fixed at its cause; there is no general net.
- At a map change the HUD's trait column was once put back by the watchdog ("the column was another hero's") although
  the puppet guard was installed: some path still switches it for about a second.
- Scenery damage (falling rubble) that the game credits to the host's hero still counts in the host's total while the host is down (it does hurt the enemies: the world is shared).
