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
| 12 | Story NPCs (Sisyphus, Eurydice, Patroclus, Bouldy) | DONE 0.6.19: by design each player talks to them on their own PC and takes their own gift (as every room reward); the others get one line of text saying what was taken. Sisyphus' obols are the taker's alone (no longer shared on top); a guest's Darkness from him goes to the host's save and from there to everybody's counter. Gifts of nectar: host only (the save is the host's), a guest's is refused with a text; Bouldy is the exception, the host's save pays. Open: the host's conversation itself is not shown to the others; Eurydice and Patroclus were not exercised | Sisyphus confirmed in a test, rest by code |
| 13 | Thanatos encounter | FIXED in 0.6.18: his arrival, the kill race panel and a Centaur Heart of each guest's own when the party wins. The camera pan of his arrival is the host's | - |
| 14 | Infernal Trove | DONE 0.6.19: every PC has the same chest on the same pedestal; any player starts it (the host's save pays the key) and opens it; the alarm, the timer panel, the falling value and the end show for everybody; obols and health are one share per player, Darkness and gems go to the host's save and everybody's counter. Open: a trove in a room a player joins late shows only from its next state change | confirmed in tests (a health trove) |
| 15 | Survival rooms | FIXED in 0.6.18 (countdown panel, start presentation, done / failed) | - |
| 16 | Erebus gate "don't get hit" | FIXED in 0.6.18: a hit on any player's hero fails it for the party; the consolation prize is one per player. The butterfly keepsake's bonus stays per PC | - |
| 17 | Enemy death explosions (on-death weapons) | FIXED in 0.6.18 for the nine that only deal damage (grenadier, pitcher, self-destruct, chariot, rat puddle, naked elite shade's trap, blast cube, both mines); the ones that make units were already mirrored as spawns | - |
| 18 | Other boss stage scripts | DONE 0.6.19: an enemy's invulnerability (bubble, blocked-hit effect, no hits sent meanwhile), Alecto's rage meter and rage, Theseus' and Asterius' rage presentation, Theseus' chariot dismount and god wrath presentation, the Hydra's neck in its last stage, a stage's words over the boss, StopAnimation on enemies, Charon's cover pillars, the bell when Asterius leaves early or Charon gives up. Open: Hades' Cerberus assist portrait, crowd reactions, the camera and input block of the early exits, a guest's hits still pass a frontal shield (Theseus, shield bearers) | Alecto, Theseus, Asterius and the Hydra confirmed in tests; Charon and the early exits by code |
| 19 | Trap chains | FIXED in 0.6.15 (the host's fires are mirrored); not exercised | - |
| 20 | A guest's on-kill boon effects | FIXED in 0.6.18: the host names the killer, the killer's PC fires its on-kill boons (Ares' and Poseidon's kill buffs, Aphrodite's death weaken, the fists' kill buff, on-kill weapons, kill heal drops) | - |

## Gaps: low

| # | What the player notices | Now | Sure |
|---|---|---|---|
| 21 | Status effects from the host's traps or other enemies on mirrors | PARTLY in 0.6.20: the damage numbers of those effects now show on guests (row 29). The effect's own look on a mirror (the green of Styx poison, lava, a stun) is still not shown: these are engine effects without a script part, and putting them on a mirror would also deal their damage there. Left open, cosmetic | confirmed |
| 22 | Asterius retreating early | FIXED in 0.6.20: confirmed first (the guest ran the boss-defeat presentation while he only walks out); the host's silent kill is now a quiet removal on guests | - |
| 23 | Tight Deadline timer | FIXED in 0.6.20: the run time and the countdown are the host's (sent twice a second with "runs / stands"; a guest's clocks run exactly while the host's do). Found on the way: a guest's run time often did not run at all | - |
| 24 | Asphodel healing urn food | CHANGED in 0.6.20: the food drops on every PC when the urn breaks, one per player (like the fountain) | - |
| 25 | Health fountain | BY DESIGN: each player drinks from their own (health is per player) | - |
| 26 | Fishing spot | FIXED in 0.6.20: the host's spot stands on every PC; the first player to cast takes the room's catch (the spot goes for the others); a guest's fish is recorded in the host's save | - |
| 27 | Chaos and Erebus gates | FIXED in 0.6.20: guests see the closed gate from the room's start | - |
| 28 | Darkness, gems, keys, nectar and boss rewards lying on the floor | FIXED in 0.6.20: a copy lies on every guest's floor; whoever takes theirs first takes it for the party (the host's save, every counter), the other copies go | - |
| 29 | Other players' damage numbers | FIXED in 0.6.20: the host sends every damage number of an enemy; a guest shows those that are not its own | - |
| 30 | Which urns are valuable, optional extra exit doors | FIXED in 0.6.20 (urns): the host's roll of the looks and of the valuable urns is everybody's; a guest no longer rolls its own. Extra exit doors: not a gap (the game sets that chance in no room) | - |

## Could not determine

- Whether a guest's Call (God's Aid) does real damage to the host's enemies and whether the other PCs see it
  (companions: answered in 0.6.16, see gap 7).
- Whether a guest has the art of the god Theseus calls.
- Cerberus' attack in the Hades fight on guests (Hades' darkness: answered and fixed in 0.6.16).
- Whether a guest sees the victory screen (run clear) at the same moment as the host, and what it shows there.

## Not verified in a real game (released on logs or code only)

- 0.6.21: a click on the new setting (its line was seen on the Online page; the tests switched the rule on with a dev
  switch); the ESC settings screen with nine buttons (its spacing went from 80 to 72, not looked at);
  a trove with the rule on (code only); the rule switched on in the middle of an escape; the
  region cutscene after Asphodel, Elysium and with 3 or 4 players (Tartarus to Asphodel ran, two players).
- 0.6.20: everything of this version on screen (other players' damage numbers, the closed gate, the party's
  reward copy, the urn looks, the fishing spot on a guest); the healing urn's food (code only); the Tight Deadline
  pact itself (only the clocks' sync ran); a key, nectar or boss reward as the party's (Darkness and gems ran);
  Charon's silent end of his fight; 3 or 4 players.
- 0.6.19: everything of this version on screen (the trove chest and its value text on a guest, the bubble and the
  blocked-hit effect on a mirror, Alecto's rage meter, Theseus on foot, the Hydra's neck, the "who took what"
  line); Eurydice, Patroclus, a gift to Bouldy; Charon's fight; a money trove; 3 or 4 players.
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

## 0.6.21

Found by the user in a game on 0.6.20 (host + one bot guest, courtyard to the final boss):

- FIXED: the black bars of the damage share stayed on the screen at every fade and map load. The bar's frame is the
  game's "EnemyHealthBar" art, which ignores its owner's colour and alpha (`ColorFromOwner = "Ignore"`): the list's
  SetAlpha hid everything but the frames. They are moved off the screen while the list is hidden. Seen in captures
  of a room change before and after the fix.
- FIXED: guests had no cutscene between two regions (the map of the Underworld after a boss's reward room). It is the
  game's DoBiomePresentation inside the host's leave presentation; a guest stood in the old room for those 9 s. The
  host tells the guests when its own starts ("BiomeMap"), a guest plays the game's same presentation and follows to
  the next map when it is over.
- NEW (requested): the host's rule "Room rewards: only run growth" (Settings `growthOnly`, off by default): the
  game's MetaProgress reward store (Darkness, gems, keys, nectar) is not dealt to the rooms, RunProgress is used in
  its place; a trove offers only obols or health. Left as they are, by choice: a boss's own reward (the room forces
  its store), shops (a purchase is the player's choice; taking the meta items out of a weighted shop group can leave
  the game's pick loop without options), fishing, Chaos, story rooms.
- Open (low): Charon's shop and the Styx shop still sell Darkness, gems, keys and nectar with the rule on.

## 0.6.20

- DONE: the low rows 22, 23, 24, 26, 27, 28, 29, 30 (see the table); 25 is by design; 21 is partly done and stays
  open as cosmetic.
- The 0.6.19 note about frontal shields was wrong: checked with a shield bearer, a hit into the front of a shield
  comes from the engine without damage and the game's hit code never calls Damage for it, so it was never sent to
  the host. Nothing to fix (a guard written for it was taken out again before the release).
- Found and fixed: a guest's run time often did not run at all (its own game kept a timer block); the run summary
  of a guest showed a different time.
- Open (low): the look of engine-only status effects on mirrors (row 21); Alecto's rage meter message rate (0.6.19).

## 0.6.19

- DONE: medium rows 12, 14 and 18 (see the table). No medium row is open.
- Found while reading the hit code, open (low): a guest's hit that the engine marks as blocked by a frontal
  shield (Theseus, shield bearers) is sent to the host anyway and counts there. The engine's mark is lifted on
  purpose since 0.6.6 (a mirror's own scripts left it set and no guest hit counted in the Hades fight); with the
  host's invulnerability known since 0.6.19 this can be narrowed.
- Open: Alecto's rage meter sends one message per 1% (173 in one fight). Not a problem seen, but it could be
  sent less often.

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
