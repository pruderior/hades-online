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
| See the teammates' boons during online play (user, 2026-12-19, via a side chat) | The game's boon tray (B) and Codex show the local hero only. `HeroBoons` (0.6.13) sends the weapon-changing traits with their numbers. Missing: traits without weapon changes (health, dodge, Death Defiance, passives), rarity and level as such, and a screen. Two options, not chosen yet: a "teammates' boons" page in ESC -> Multiplayer settings (name, rarity, level per player), or a row of boon icons under each player in the top-right list. Ask the user which. |
| Chinese text for the mod's own UI | Offered on 2026-12-14, not done. |

## Gaps: high

| # | What the player notices | Now | Sure |
|---|---|---|---|
| 1 | Tisiphone's arena shrinking (fade, rubble, teleport to the middle, new walls) | host only; guests keep the phase-1 arena and are not teleported (`Harpy3MapTransition`) | confirmed |
| 2 | Hades' phase changes (arena groups switched, lighting, casts and obstacles cleared, invulnerable during the change) | host only (`HadesPhaseTransition`) | confirmed |
| 3 | Hades' heal tombstones | each PC's own; guests cannot break the host's, so cannot stop him healing | confirmed (guest copies inferred) |
| 4 | Traps and hazards: spike, dart, saw, axe, phalanx/archer, gas/poison traps, blast cubes, lava splashes | each PC's own: other timing and targets; a guest's trap deals 0 to the real enemy; a cube blown on one PC stays on the others | confirmed |
| 5 | Wretched Sneak blood mines | host only; guests never see them | confirmed |
| 6 | Invisible / blended enemies (Hades, Sneaks) | guests see them fully visible; their hits are refused on the host | confirmed |
| 7 | Keepsake companions (Dusa, Skelly, ...) | a guest's own companion is destroyed on its PC; nobody sees a guest's companion | confirmed in code |
| 8 | A guest steals Charon's forbidden item | the scene plays, then the map change is blocked: probably a black screen for that guest | inferred |

## Gaps: medium

| # | What the player notices | Now | Sure |
|---|---|---|---|
| 9 | Traps keep firing after the fight | guests only | confirmed |
| 10 | The fight starts only when the HOST walks into the trigger area | host only | confirmed |
| 11 | Enemy attack warnings (white flash, shake, tint, wind-up sound) | host only (the wind-up animation is mirrored) | confirmed |
| 12 | Story NPCs (Sisyphus, Eurydice, Patroclus, Charon, Cerberus) | each PC's own copy; the host's conversation is not shown; a guest's own conversation gives it its own benefit; coins from a guest's Sisyphus are shared too (0.6.12 "Sisyphus" source), so they may double | copy confirmed, rest inferred |
| 13 | Thanatos encounter | his intro, the kill race and its UI, and the Centaur Heart are host only | confirmed |
| 14 | Infernal Trove | guests do not see it, its countdown or its fight start; trove coins are shared, other trove rewards the host's | confirmed |
| 15 | Survival rooms | countdown, start presentation and objective host only | confirmed |
| 16 | Erebus gate "don't get hit" | judged on the host's hero only | confirmed |
| 17 | Enemy death explosions (elite on-death weapons) | probably host only | inferred |
| 18 | Other boss stage scripts (stage text, invulnerable bubble, Theseus' dismount, Asterius' armour colour, Hydra neck) | host only except animations and fires | inferred |
| 19 | Trap chains | host only | inferred |
| 20 | A guest's on-kill boon effects | never fire | confirmed |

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

- Whether a guest's Call (God's Aid) and the companions that fire weapons do real damage to the host's enemies,
  and whether the other PCs see them.
- Whether a guest has the art of the god Theseus calls.
- Hades' darkness and Cerberus' attack in the Hades fight on guests.

## Not verified in a real game (released on logs or code only)

- 0.6.12: the shared curse stack numbers; the host's resource gains on guests.
- 0.6.11: Cerberus leaving on guests; the in-game "Invite Steam friends" button.
- 0.6.13: that a curse applied from a puppet has the owner's strength (the property changes are applied; not measured).
