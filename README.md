# claude-code-death-game

## Voxel Death Game — Trainer Protocol

A Danganronpa-style death game played by 100 neural-network Pokémon Trainers inside a
Minecraft-esque voxel arena, rendered as an Octopath-style 2.5D diorama — run as an
**endless evolutionary training loop**, with an exhaustive written record of everything
that happens.

Built for **Godot 4.7** (Forward+). Runs offline; no assets or network access needed at
play time.

```
godot                                              # watch it train, forever
godot --headless --quit-after 9000000 -- --selftest --generations=20
```

---

## 1. What actually happens

100 simulated players spawn in an enclosed voxel arena, each holding 2–3 Pokémon at
level 18–32 and a purse of 900, drawn from Pokémon Essentials' species table.

* **Round 1.** No rampagers have been released yet — that is the *only* sense in which
  it is a grace period. Every action is available from the first tick: agents attack,
  ally, trade information, lie, and trade money exactly as they will in round ten.
* **Rounds 2–9.** Each round opens with a wave of **Rampaging Wild Pokémon**. They are
  bosses, not encounters: perfect IVs, 168 EVs invested in their best stats, a BST band
  climbing from ~400 to ~720, and a level lead over the median trainer that widens from
  +6 to +38. Beat one and it is offered to your party; lose and it takes one of your
  Pokémon for good.
* **Round 5 — the leader is marked.** Partway through, whoever is ahead loses their
  single highest-statted Pokémon, which turns feral and hunts them specifically.
* **Round 10 — the final tribulation.** A full wave, plus the plague: 45% of the way
  through the round each surviving trainer's Pokémon has a 34% chance of turning feral.
  It never takes a whole party in one stroke.
* **Everyone still standing when round 10 ends wins** — and their brains become the
  parents of the next generation.

**Pokémon do not heal during a round.** Damage, status and spent PP all persist until the
round boundary. That single rule is what gives the economy teeth.

**Losing your last Pokémon is not the end.** You are *downed*: still on the map, still
able to talk and walk, with until the end of the round to buy a Pokémon at the well or
persuade somebody to hand you one. Only trainers still empty when the bell goes are
eliminated. A typical game sees ten recoveries.

---

## 2. The six-slot party, and giving Pokémon up

A trainer can hold **six Pokémon, hard cap**. Winning a battle still entitles you to one
of the loser's — but if you are full, the brain has to decide whether the prize is worth
releasing someone for. `AgentBrain.evaluate_recruit()` appraises the newcomer against the
weakest current member, discounted by the agent's `attachment` gene and tilted by `greed`,
and it is free to refuse. A declined prize leaves the game; the loser does not get it back.

There are two ways to let a Pokémon go:

* **Release** — automatic, when a better candidate arrives and the party is full.
* **Sacrifice** — deliberate, and only at the wishing well.

---

## 3. Battles happen in the world, and anyone can join

A battle is not an instant result. When two entities engage, a fight **opens** at that
spot and then takes a turn every `Cfg.battle_turn_seconds` (0.55 s) while everyone
watches it happen. It is a thing in the world with a position, a duration and a crowd.

**Any entity within `interject_range` may interject.** Joining makes you a third, fourth
or fifth participant, free to attack whichever target you like — `BattleEngine._pick_target()`
scores every opponent per turn, and the basal instinct is to finish whoever is closest to
going down, pulled the other way by the `focus_threat` gene.

**The fight ends when one of the two *originals* can no longer battle** — interjectors
dropping out changes nothing. And the spoils go to **whoever landed the final knockout**,
not to whoever started it. That one rule is the whole design: waiting at the edge of
someone else's fight and taking the kill is a real, learnable strategy, and it is why
`opportunism` is a gene.

**What you know about a fight depends on whether you are in it.** From outside you get an
impression — how many bodies, roughly how far along. The concrete state (who is at what
HP, who is nearly finished) only exists once you join, at which point
`GameDirector._record_observation()` writes it into your beliefs as first-hand fact.
Everything else is hearsay, and hearsay can be manufactured.

### Intents: help, promises, and hand-overs

Three things an agent can say, each of which can be false:

* **Call for help** (`CALL_HELP`, legal only from inside a fight). The request is real;
  the description attached to it need not be. An agent that has learned to bait rivals
  will shout that it is *winning* — "come and take the kill" — when it is being beaten.
  Mid-battle the only legal action is shouting, on a five-second cooldown, so a call
  costs a turn of silence.
* **Pledge** (`PLEDGE`). "Come to me and I will give you a Pokémon." Sincere or not; a
  pledge is stored in the listener's belief store with provenance, so a broken one is a
  catchable lie.
* **Hand over** (`GIVE_MON`). Actually transferring a Pokémon. The only route back for a
  downed trainer other than the well, and the only thing that makes a pledge worth
  anything. `solidarity` drives it, and attachment weighs 65% less when the recipient is
  about to be eliminated.

---

## 4. The Wishing Well

A gold-rimmed marble basin at the centre of the arena, with a crystal column above it
visible from anywhere, standing on a levelled plaza ringed by a stepped glacis. It is
built into the voxel terrain by `VoxelWorld._build_wishing_well()`.

It is the only place money changes hands, and it sits on the most exposed ground on the
map — which is the point. Rampagers with no current quarry drift toward it
(`Cfg.wild_well_attraction`), so every trip to spend money is a decision to walk into the
open.

**Sacrifice.** Feeding a Pokémon to the well pays its **total true stats** — the sum of
its six computed stats, so species, level, IVs, EVs and nature are all folded into the
price. A raised Pokémon is worth real money; a fodder pick is worth little. Sacrificing
one you originally owned pays a 15% loyalty bonus. You may never sacrifice your last.

**Buy a Pokémon.** For `Cfg.pokemon_price_per_bst` × BST (floor 700), the well will hand
over a Pokémon scaled to what the purse can reach. This is the primary way a downed
trainer gets back into the game, and the reason money is worth having at all when you
have nothing left to sacrifice.

**Purchase.** 26 items, in two kinds:

| Held (equipped, read by the battle engine) | Consumable (spent out of battle) |
|---|---|
| Leftovers, Choice Band, Choice Specs, Life Orb, Focus Sash, Assault Vest, Eviolite, Rocky Helmet, Shell Bell, Quick Claw, Black Sludge | Potion / Super / Hyper / Full Restore, Revive, Max Revive, Ether, Max Elixir, Rare Candy, and the six vitamins |

Prices are tuned against what the well pays: a sacrifice buys a couple of potions early
or a good held item later. `ItemCatalog.usefulness()` keeps agents from buying a Revive
with nobody fainted, and the `thrift` and `materialism` genes decide how freely they
spend and whether they prefer durable goods to consumables.

**Money is social.** It is a belief predicate like any other, so agents can tell each
other how rich they are — and lie about it in either direction, since poor-mouthing
deflects requests and boasting attracts allies. Standing close enough settles the
question and exposes the liar. Agents can also simply **hand money over**: the `GIFT`
action transfers up to `generosity × 60%` of the purse, costs the giver a small immediate
penalty, and pays the receiver +0.30 reward and +0.22 trust. Whether generosity is ever
worth it is left to selection to decide.

---

## 4. Training forever: how neural connections are preserved

One game is one generation. When it ends the survivors are ranked, bred, and their
offspring play the next game. It never stops.

The hard part is not the loop — it is not *destroying* what an agent learned. A network
that spent ten rounds discovering when to fight and when to walk away has that knowledge
spread across ~3,400 weights, and almost anything you do to those weights ruins it. Five
mechanisms protect it (`scripts/sim/Lineage.gd`):

1. **Lamarckian inheritance.** Agents learn online during the game (REINFORCE on the
   policy head, evolution-strategy updates on the basal genes). What gets inherited is
   the connectome as it stands at the **end** of the game, not the one the agent was born
   with. Nothing a survivor learned is thrown away — every game is simultaneously an
   evaluation and a training epoch.
2. **Verbatim elitism.** The top 12% by fitness are copied bit-for-bit — no crossover, no
   mutation, no noise. The best-known connectome cannot be degraded by an unlucky
   breeding roll.
3. **Neuron-wise crossover.** Two networks that learned independently have no reason to
   have put the same concept in hidden unit 7, so per-weight crossover splices halves of
   unrelated features together and ruins both parents. Offspring inherit **whole
   neurons** — a unit's entire incoming weight vector plus its bias — the smallest piece
   that still computes something on its own.
4. **Champion archive.** The best genotype ever seen is persisted separately. After
   `Cfg.champion_patience` (6) stagnant generations it is re-injected, so long-run
   progress cannot be erased by a bad week.
5. **Self-adaptive mutation.** Each genotype carries its own mutation sigma, mutated
   log-normally. Converged lineages quieten their own search; struggling ones widen it.
   No global mutation schedule to hand-tune.

Plus a small **immigrant** fraction (6%) of fresh random genotypes each generation, so the
pool cannot collapse to a single line.

The pool, the archive and the generation counter are written to `user://lineage/pool.json`
after **every** generation, so "forever" survives the process being killed — restart
without `--fresh` and it resumes at the generation it left off. Weights are stored as
base64 of the raw float32 buffer (~650 KB for a 30-agent pool; ~1.8 MB for 100), and a
saved pool whose network topology does not match the current build is **refused** rather
than loaded as meaningless numbers. A permanent, never-pruned training curve accumulates
in `user://lineage/history.jsonl`.

### Fitness

Survival dominates, because it is the actual objective — but a flat survive/die signal
gives almost no gradient in a game where most agents die, so the score also rewards how
far they got and what they did on the way: rounds survived (×26), still alive (+180),
wins (×14), losses (−5), steals (×9), rampagers felled (×18), party power, party size,
money earned, items used, purchases. Deception is deliberately *not* scored directly —
only through what it wins or costs.

### It works

25-generation run, 30 trainers, 8 rounds (seed 4242):

```
gen   best    mean   survivors        gen   best    mean   survivors
  0   456.6   120.2      1              5   658.3   203.6      6
  1   758.5   204.7      5              6   741.2   201.6      5
  2   882.9   215.3      4              7   767.7   203.9      5
  3  1081.8   228.4      7              8  1027.1   241.5      7
  4   753.1   209.1      5              9   936.3   224.9      6
```

Mean fitness roughly doubled (120 → 241) and survivors went from 1 to a steady 5–7. Best
fitness is noisy generation to generation — arenas differ, and one lucky run is not a
better brain — which is exactly what the champion archive is for; at generation 9 it
re-injected the gen-3 champion after six stagnant generations (`"champion":1` in the
composition).

---

## 5. Running it

| | |
|---|---|
| Watch it train | `godot` |
| Headless training | `godot --headless --quit-after 9000000 -- --selftest --generations=20` |
| One game only | `godot -- --no-train` |
| Resume training | `godot` (resumes automatically; use `--fresh` to start over) |
| Screenshot | `godot -- --shot=600:/tmp/frame.png --no-train` |

Flags go after a bare `--`:

```
--seed=N            master seed; anchors the entire training run
--generations=N     stop after N generations (0 = never stop)
--no-train          play a single game instead of training
--fresh             ignore any saved lineage pool and start from scratch
--trainers=N        roster size            (default 100)
--rounds=N          rounds per game        (default 10)
--round-seconds=F   length of a round      (default 60)
--speed=F           simulation steps per frame (0.125 – 16)
--arena=N           arena edge in tiles    (default 96)
--verbose           keep the high-volume log feeds on during training
--quiet             drop the movement and battle-turn feeds
--checksums         print a digest of each bred pool (reproducibility check)
--selftest          run headless, print a report per generation, and quit
--shot=N[:path]     render N frames, save a PNG, and quit
```

**Controls:** RMB-drag orbit · WASD pan · wheel zoom · LMB select · `F` follow ·
`TAB` cycle · `G` jump to the well · `SPACE` pause · `[` `]` speed · `L` headlines ·
`K` all categories · `R` report · `Esc` quit.

---

## 6. Data: PokéAPI + Maruno's Pokémon Essentials

`tools/bake_data.py` merges two upstream sources into `data/*.json` (884 KB, committed,
so the game never touches the network):

| Source | Provides |
|---|---|
| [Maruno17/pokemon-essentials](https://github.com/Maruno17/pokemon-essentials) PBS | 898 species (base stats, types, abilities, level-up learnsets, evolutions), 740 moves, 267 abilities, the type chart |
| [PokéAPI](https://pokeapi.co) | 25 natures (Essentials keeps these in Ruby, not PBS), exact per-level experience tables for all six growth curves, and an independent copy of the type chart used to **cross-validate** the PBS one |

The type-chart cross-check passes with **0 mismatches** across all 18×18 matchups.
Note that Essentials writes `BaseStats` in HP/Atk/Def/**Speed**/SpAtk/SpDef order — not
the mainline order — which the baker normalises.

```
python3 tools/bake_data.py             # fetch and rebake
python3 tools/bake_data.py --offline   # rebake from tools/.cache
```

---

## 7. The battle engine

`scripts/pokemon/BattleEngine.gd` runs a complete party-vs-party fight synchronously in
one call, because a hundred agents can start battles faster than any animation budget
allows. Every fight still emits a full turn-by-turn transcript to the chronicle.

Implemented: the full stat pipeline (IVs, EVs, natures, stat stages, status, abilities,
**held items**, weather), the gen-5+ damage formula, criticals with stage-based rates and
the correct stat-ignoring rule, accuracy/evasion, STAB, the complete type chart, priority
and speed ordering (including Quick Claw), AI switching, all six major statuses plus
confusion / flinch / binding / leech seed / substitute / protect, weather with residual
damage, screens, entry hazards, multi-hit, recoil, drain, charge and recharge moves,
locking moves, OHKO and fixed damage, Counter, Pain Split, Endeavor, Belly Drum,
self-destruct, and experience with level-ups, move learning and level-driven evolution
mid-battle.

**Move effects.** Essentials ships **401 distinct function codes across 740 moves**.
Rather than 401 hand-written branches, `MoveEffects.gd` parses the regular families
structurally — `Raise/Lower` + `User/Target` + stat tokens + magnitude (144 moves),
`<Status>Target` with arbitrary qualifier suffixes (101 moves), `HitNTimes`, `Recoil*`,
`HealUserBy*`, `TwoTurnAttack*`, `Start*Weather` — plus explicit handling for the
mechanically distinctive ones.

**Coverage: 551 of 740 moves (74.5%)** have their effect fully implemented or have no
effect to implement. The remaining 189 fall back to plain damage (or fail, for status
moves), which is the safe degradation. `Dex.effect_coverage()` reports this at load time
and the self-test prints it — the number is not hidden.

---

## 8. The agents

Each trainer owns an `AgentBrain`: a **basal algorithm the neural network gradually
tunes**, wired so both halves are real.

```
perception ──▶ feature vector (83 floats)
                    │
                    ▼
             neural network ──▶ policy bias (11)  +  gene offsets (25)
                    │                  │                    │
                    │                  │                    ▼
                    │                  │           effective genome
                    │                  │        (base + offset + ES probe)
                    │                  │                    │
                    │                  │                    ▼
                    │                  └────────▶  basal algorithm scores
                    │                                       │
                    └──────────────▶ logits = basal + bias ──┘
                                            │
                                   softmax sample ──▶ (action, target)
```

**Fifteen actions:** approach, withdraw, wander, share, deceive, attack, regroup,
seek-well, sacrifice, purchase, gift, **interject, call-help, pledge, give-Pokémon**.

**30 genes** drive the hand-written policy: aggression, caution, sociability, honesty,
credulity, greed, curiosity, vengefulness, herd affinity, risk tolerance, patience, prey
bias, apex bias, flee threshold, share rate, deceit rate, status preference, switch
readiness, trust decay, grudge weight, avarice, thrift, attachment, generosity,
materialism, **opportunism, solidarity, pledge-rate, focus-threat, self-preservation**.

Interjection gets the heaviest feature support of anything in the vector: whether a fight
is visible, how far away it is, how many are in it, **how close it is to producing a
corpse**, whether anyone in it has called for help, whether anyone in it is owed a grudge,
and what the prize looks like. `INTERJECT` becomes legal as soon as a fight is *visible*
rather than only once you are on top of it — choosing to interject is choosing to walk
over there, and the walk is most of the decision.

The output layer is initialised near zero (`Cfg.nn_output_init = 0.02`), so a fresh
agent's logits *are* the basal scores. The policy head then learns by REINFORCE through a
24-step decision trace; the genes move by an evolution-strategy update (perturb, remember,
shift along whatever preceded reward); and the network's gene head is regressed onto that
direction so it learns to anticipate the adjustment from context.

Repeating the previous action carries a `patience`-scaled **commitment bonus**, ×2.4 for
seek-well. Without it an agent re-deciding four times a second oscillates between approach
and withdraw and never arrives anywhere — it walks halfway to the well and turns back.

**Senses, memory and lies.** Agents sense entities within 26 m and know whether each is
closing or withdrawing. Perception degrades with distance. Beliefs are
`(subject, predicate) → value` with confidence, provenance and timestamp — party size,
party power, top species, top level, last position, threat, money, "is a liar", and
landmark facts about the arena itself. Hearsay is accepted probabilistically from
`credulity` × standing opinion of the speaker, and carries the speaker's id forever.

Any agent may lie about anything it shares, and lies stay inside the range a listener
would find credible. The store separately records the ground truth of every hearsay item,
so when observation later contradicts a belief the simulation can distinguish an honest
relay of a falsehood from a deliberate deception. Getting caught costs reputation, a
−0.55 reward, and a permanent `is_liar` mark.

---

## 9. The arena and its look

`VoxelWorld.gd` generates a 96×96 voxel room from layered value noise — a raised central
plateau carrying the wishing well, water pools, pillars, groves and ember pits for cover.
Meshing is chunked (16×16) with face culling and **per-vertex ambient occlusion** using
the classic three-sample voxel technique, including the quad-diagonal flip that removes
the corner seam artefact.

* `voxel_terrain.gdshader` — flat saturated albedo carried by baked AO, with lit and
  shadowed areas separated **in hue** (warm key, cool shadow) rather than just in value.
* `octopath_billboard.gdshader` — Y-axis billboards built from the camera's
  ground-flattened right vector, so characters stay upright even in a near-top-down shot.
  The normal is bent into a shallow cylinder so light *wraps* the sprite and it reads as
  volume, not a decal. Plus an alpha-ring outline, rim light, and a flash channel the
  simulation drives.
* `voxel_water.gdshader` — crossing sine swells with hard stepped specular glints.
* The `WorldEnvironment` supplies ACES tonemapping, SSAO, bloom, height fog and a
  tilt-shift depth of field whose focal band tracks the camera's zoom.

**Pokémon use their own artwork.** `tools/bake_data.py` pulls the front-facing sprites
from the [PokéAPI sprites repository](https://github.com/PokeAPI/sprites) — all 898, under
two megabytes, committed so the game never needs the network. Rampagers are drawn from it
and sized by BST, and every trainer's **party walks behind them as followers**
(`FollowerTrail.gd`), strung along a remembered path so they file after their trainer
rather than stacking up, dimming when they faint. `SpeciesSprites.gd` caches textures
across every consumer, so six hundred follower billboards cost only as many textures as
there are distinct species on the field.

**Trainers are still procedural** (`SpriteFactory.gd`) — 100 distinguishable pixel-art
figures from six head archetypes with seeded palettes — and any species whose sprite is
missing falls back to the procedural creature generator, so a partial download degrades
into stand-in art rather than a crash.

**Rampagers move at a speed derived from their true Speed stat**
(`Cfg.wild_speed_base + Cfg.wild_speed_per_stat × Speed`), so a Ninjask genuinely runs a
party down and a Snorlax can genuinely be outpaced — and knowing which is which is
information worth trading.

Movement is direct steering with a step-height limit and **wall sliding**: a blocked agent
tries ±60° before giving up, instead of pressing into the obstacle forever.

---

## 10. The chronicle

`Chronicle.gd` records every discrete thing that happens across **24 categories** —
including `ECONOMY` (arrivals, sacrifices, purchases, gifts, item use) and `LINEAGE`
(generations, breeding composition, fitness, champions).

Events are held in memory (capped, with the number rolled out reported rather than
silently dropped) and streamed to `user://logs/<run>_g<NNNN>.jsonl` as JSON Lines. In
training mode the four highest-volume feeds (`MOVE`, `SENSE`, `TURN`, `DAMAGE`) are muted
and only the most recent `Cfg.keep_generation_logs` (6) generation files are kept, so an
endless run cannot fill the disk — the permanent history lives in the tiny
`user://lineage/history.jsonl`.

---

## 11. Reproducibility

**A whole training run is reproducible from one master seed.** Generation *g* plays the
arena given by `Lineage.seed_for_generation(g)`, and breeding randomness is derived from
`(master_seed, generation)` alone — it carries no state forward, so a run resumed from
disk at generation N breeds exactly as an uninterrupted one would. Verified by running
four generations twice and diffing both the per-generation fitness table and the bred-pool
checksums (`--checksums`).

Three things make that true, and all three were bugs first:

1. **The simulation clock is fixed-step.** Everything that can affect an outcome advances
   in `Cfg.SIM_STEP` (1/60 s) increments driven by `GameDirector`, never from the frame
   delta. `time_scale` only meters how many steps a frame turns.
2. **`RandomStream._unit()`.** An unqualified `randf()` *inside* that class resolves to
   GDScript's **global** `randf()`, which draws from the engine's own unseeded generator.
   That one shadowing mistake had `randf_range`, `chance` and `gauss` — most of the
   simulation's randomness — bypassing the seeded streams entirely.
3. **`RandomStream._int_range()`.** The identical trap, one method down: `shuffle()`,
   `pick()`, `die()` and `pick_weighted()` all called `randi_range()` unqualified and
   silently used the global generator. This one was invisible in a single game and only
   showed up as non-reproducible *breeding* — the pool checksum diverged while the
   stream's call counter never moved, which is what gave it away.

---

## 12. Layout

```
project.godot              autoloads: Cfg, Rng, Dex, Chronicle, Lineage
scenes/Main.tscn           the whole pre-wired scene
data/*.json                baked dataset
tools/bake_data.py         PokéAPI + Essentials -> data/
shaders/                   terrain, water, billboard
scripts/
  core/Cfg.gd              every tunable, plus the fixed-step constant
  core/RandomStream.gd     deterministic PRNG (read the _unit/_int_range notes)
  core/Rng.gd              named/forked stream registry
  core/Dex.gd              dataset loader, type chart, exp curves, learnsets
  core/ItemCatalog.gd      the well's stock, and what consumables do
  core/Chronicle.gd        the record, with per-generation rotation
  pokemon/PokemonInstance.gd   stats, exp, learnsets, evolution, held item
  pokemon/MoveEffects.gd       function-code compiler
  pokemon/BattleEngine.gd      the battle engine
  agents/NeuralNet.gd      MLP, genotype serialisation, neuron-wise crossover
  agents/Genome.gd         the basal algorithm's 25 mutable parameters
  agents/BeliefStore.gd    beliefs, provenance, trust, lie detection
  agents/AgentBrain.gd     perception -> features -> policy -> learning
  agents/TrainerAgent.gd   a simulated player, its purse and its bag
  agents/WildAgent.gd      a rampager
  world/VoxelWorld.gd      generation, the wishing well, meshing, queries
  world/SpriteFactory.gd   procedural trainer and creature sprites
  world/Billboard.gd       sprite + shadow + status bar
  world/CameraRig.gd       diorama camera
  sim/Lineage.gd           fitness, selection, breeding, persistence
  sim/GameDirector.gd      rounds, waves, battles, spoils, plagues, generations
  sim/Main.gd              entry point, CLI, input
  ui/HUD.gd                clock, roster, inspector, chronicle feed, report
```

---

## 13. Known scope limits

Stated plainly rather than buried:

* **189 of 740 moves** (25.5%) fall back to plain damage instead of their special effect.
* Roughly **45 abilities** are implemented; the rest are inert rather than wrong.
* **Choice items do not lock the holder into one move** — they give the damage bonus
  without the drawback, because the battle AI has no move-lock concept.
* Interjection is free-for-all: there are no formal teams, so "allies" exist only as
  targeting preferences (`battle_loyalty` keeps you off someone you came to help) and
  reputations, not as an enforced side.
* A trainer in a fight is frozen in place for its duration and can only call for help.
* Movement is steering with wall-sliding, not pathfinding. It reliably gets agents up the
  well's glacis from any direction, but it is not A*.
* Battles resolve instantly rather than playing out on screen; billboards flash and the
  chronicle carries the turn-by-turn text.
* A generation of 100 trainers × 10 rounds takes roughly 90 s at 16× on a mid-range GPU,
  so a long training run is measured in hours. Smaller rosters train much faster and the
  pool transfers to a larger roster only if the roster size matches.
* `MOVE` and `SENSE` are hidden in the log panel by default (they are ~85% of all events);
  press `K` to show every category.
