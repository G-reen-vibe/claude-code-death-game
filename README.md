# claude-code-death-game

## Voxel Death Game — Trainer Protocol

A Danganronpa-style death game played by 100 neural-network Pokémon Trainers inside a
Minecraft-esque voxel arena, rendered as an Octopath-style 2.5D diorama, with an
exhaustive written record of everything that happens.

Built for **Godot 4.7** (Forward+). Runs offline; no assets or network access needed at
play time.

```
godot                      # play it
godot --headless --quit-after 3000000 -- --selftest --seed=42
```

---

## 1. What actually happens

100 simulated players spawn in an enclosed voxel arena, each holding 2–3 Pokémon at
level 18–32, drawn from Pokémon Essentials' species table.

* **Round 1 — grace period.** Nobody may attack. Everything else is live: agents sense
  each other, move toward or away from anyone, and exchange information — truthfully or
  not. Alliances and grudges form here, before a single punch is thrown.
* **Rounds 2–9.** Each round opens with a wave of **Rampaging Wild Pokémon**. Their
  count grows geometrically (`2 × 1.35^(r-2)`) and their BST band climbs from ~320 to
  ~690. They attack anything they can see. Beat one and it joins your party; lose and it
  takes one of your Pokémon for good.
* **Round 10 — the final tribulation.** A full wave, plus **the plague**: 45% of the way
  through the round, each surviving trainer's Pokémon has a 34% chance of turning feral
  and joining the rampagers. It never takes a trainer's whole party in one stroke, so it
  causes chaos rather than a mass extinction.
* **Everyone still standing when round 10 ends wins.**

Trainer-vs-trainer battles are full Pokémon battles. The winner **steals one of the
loser's Pokémon**; a trainer reduced to zero Pokémon is eliminated.

A representative 100-trainer run (seed 90210): 779 battles, 149 rampagers, 940 lies told
of which 870 were eventually exposed, 8 survivors, 319,193 recorded events.

---

## 2. Running it

| | |
|---|---|
| Play | `godot` (or open the project and press F5) |
| Headless verification | `godot --headless --quit-after 3000000 -- --selftest` |
| Screenshot | `godot -- --shot=600:/tmp/frame.png` |

Command-line flags go after a bare `--`:

```
--seed=N            reproduce an exact run
--trainers=N        roster size            (default 100)
--rounds=N          number of rounds       (default 10)
--round-seconds=F   length of a round      (default 60)
--speed=F           simulation steps per frame (0.125 – 16)
--arena=N           arena edge in tiles    (default 96)
--quiet             drop the movement and battle-turn feeds
--selftest          run headless, print the report as JSON, quit
--shot=N[:path]     render N frames, save a PNG, quit
```

**Controls:** RMB-drag orbit · WASD pan · wheel zoom · LMB select an agent · `F` follow ·
`TAB` cycle · `SPACE` pause · `[` `]` speed · `L` headlines only · `K` all categories ·
`R` final report · `Esc` quit.

---

## 3. Data: PokéAPI + Maruno's Pokémon Essentials

`tools/bake_data.py` merges two upstream sources into `data/*.json` (872 KB, committed,
so the game never touches the network):

| Source | Provides |
|---|---|
| [Maruno17/pokemon-essentials](https://github.com/Maruno17/pokemon-essentials) PBS | 898 species (base stats, types, abilities, level-up learnsets, evolutions), 740 moves (power/accuracy/PP/function code/flags), 267 abilities, the type chart |
| [PokéAPI](https://pokeapi.co) | 25 natures (Essentials keeps these in Ruby, not PBS), exact per-level experience tables for all six growth curves, and an independent copy of the type chart used to **cross-validate** the PBS one |

The type-chart cross-check passes with **0 mismatches** across all 18×18 matchups.

```
python3 tools/bake_data.py             # fetch and rebake
python3 tools/bake_data.py --offline   # rebake from tools/.cache
```

Note that Essentials writes `BaseStats` in HP/Atk/Def/**Speed**/SpAtk/SpDef order — not
the mainline order — which the baker normalises.

---

## 4. The battle engine

`scripts/pokemon/BattleEngine.gd` runs a complete party-vs-party fight synchronously in
one call, because a hundred agents can start battles far faster than any animation
budget allows. Every fight still emits a full turn-by-turn transcript to the chronicle.

Implemented: the full stat pipeline (IVs, EVs, natures, stat stages, status, abilities,
weather), the gen-5+ damage formula, criticals with stage-based rates and the correct
stat-ignoring rule, accuracy/evasion, STAB, the complete type chart, priority and speed
ordering, AI switching, all six major statuses plus confusion / flinch / binding /
leech seed / substitute / protect, weather with residual damage, screens, entry hazards,
multi-hit, recoil, drain, charge and recharge moves, locking moves, OHKO and fixed
damage, Counter, Pain Split, Endeavor, Belly Drum, self-destruct, and experience with
level-ups, move learning and level-driven evolution mid-battle.

### Move effects

Essentials ships **401 distinct function codes across 740 moves**. Rather than 401
hand-written branches, `MoveEffects.gd` parses the regular families structurally —
`Raise/Lower` + `User/Target` + stat tokens + magnitude (144 moves), `<Status>Target`
with arbitrary qualifier suffixes (101 moves), `HitNTimes`, `Recoil*`, `HealUserBy*`,
`TwoTurnAttack*`, `Start*Weather` — and adds explicit handling for the mechanically
distinctive ones.

**Coverage: 551 of 740 moves (74.5%)** have their effect fully implemented or have no
effect to implement. The remaining 189 fall back to plain damage (or fail, if they are
status moves), which is the safe degradation. `Dex.effect_coverage()` reports this at
load time and the self-test prints it — the number is not hidden.

**Not modelled:** held items (nothing in the arena grants them), abilities outside the
~45 implemented (they are inert rather than wrong), and doubles/multi-battle targeting.

### Party size

A trainer may **own** any number of Pokémon — the winners above ended with 20–50 — but
only the best six ever take the field, as in the mainline games. Without that cap the
leaders snowball into unfightable twenty-Pokémon walls.

---

## 5. The agents

Each trainer owns an `AgentBrain`, which is a **basal algorithm the neural network
gradually tunes** — the structure the brief asks for, wired so that both halves are real.

```
perception ──▶ feature vector (68 floats)
                    │
                    ▼
             neural network ──▶ policy bias (7)  +  gene offsets (20)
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

**The basal algorithm** (`AgentBrain._score_actions`) is hand-written and driven entirely
by 20 scalar genes: aggression, caution, sociability, honesty, credulity, greed,
curiosity, vengefulness, herd affinity, risk tolerance, patience, prey bias, apex bias,
flee threshold, share rate, deceit rate, status preference, switch readiness, trust decay
and grudge weight. It is a working policy on turn one.

**The network** starts with an output layer initialised near zero (`Cfg.nn_output_init =
0.02`), so a fresh agent's logits *are* the basal scores and nothing else. Two forces
then move things:

* the **policy head** is trained by REINFORCE — log-policy gradient scaled by advantage,
  applied backwards through a 24-step decision trace with discounting;
* the **genes** are moved by an **evolution-strategy** update: the brain perturbs them
  slightly at each decision, remembers the perturbation, and when reward arrives shifts
  the genes along whichever perturbations preceded good outcomes. The network's **gene
  head** is then regressed onto that direction, so it learns to anticipate the adjustment
  from context.

Over a full run the network's mean influence over the basal algorithm grows from 0.020 to
**0.055** (2.8×) and the mean per-agent gene drift reaches **0.102** — the algorithm each
agent was handed is measurably not the one it dies with.

The seven actions are approach, withdraw, wander, share, deceive, attack and regroup.
Approach and withdraw target any sensed entity; the brain scores approaching as
instrumental — worth roughly what the thing it enables is worth, discounted by distance.

Rewards: winning (+1.0, scaled by the prize's BST), losing (−1.0), being eliminated
(−2.5), felling a rampager (+1.35), losing to one (−1.15), surviving a round (+0.45),
plague losses (−0.7 each), winning the game (+3.0), a deception being accepted (+0.22),
a lie being exposed (−0.55), catching someone else's lie (+0.30).

The same genome also drives how an agent *fights*: `battle_policy()` feeds aggression,
status preference, risk tolerance and switch readiness straight into the battle AI, so a
brain that has learned to gamble genuinely plays differently.

### Senses, memory and lies

Agents sense entities within 26 m and know whether each is **closing or withdrawing**
(from the per-target distance delta). Perception degrades with distance: a far-off
trainer's strength is a noisy guess, a nearby one is measured.

Beliefs are `(subject, predicate) → value` with a confidence, a provenance and a
timestamp — party size, party power, top species, top level, last position, threat,
"is a liar", and **landmark facts about the arena itself** (subject `-1`). Direct
observation writes at full confidence. Hearsay is accepted probabilistically from the
listener's *credulity* and its standing opinion of the speaker, and carries the speaker's
id forever.

Any agent may **lie about anything it chooses to share**. A lie stays inside the range a
listener would find credible — party power inflated 1.5–2.4× or deflated to 0.35–0.66×,
a level shifted ±14, a plausible wrong species, a position displaced 40 m — which is what
makes it worth telling. The store separately records the ground truth of every hearsay
item, so when direct observation later contradicts a belief the simulation can distinguish
an honest relay of a falsehood from a deliberate deception. Getting caught costs the liar
reputation with that agent, a `−0.55` reward signal, and a permanent `is_liar` mark.

This produces real selection pressure. Across the reference run, 870 of 940 lies were
eventually exposed — and the population's mean **honesty gene rose** while **share rate
fell**. The agents learned that lying does not pay here.

---

## 6. The arena

`VoxelWorld.gd` generates a 96×96 voxel room from layered value noise: a raised central
plateau, a rim that slopes up into the walls, water pools, and scattered pillars, groves
and ember pits for cover — plus an obsidian-and-crystal spire at the centre that
everything can navigate by (and that agents give each other directions to, sometimes
false ones).

Meshing is chunked (16×16) with face culling and **per-vertex ambient occlusion** using
the classic three-sample voxel technique, including the quad-diagonal flip that removes
the corner seam artefact. Colours are baked into vertex colours with the AO term riding
in the alpha channel.

### Octopath-style presentation

* `voxel_terrain.gdshader` — flat saturated albedo carried by baked AO, with lit and
  shadowed areas separated **in hue** (warm key, cool shadow) rather than just in value.
* `octopath_billboard.gdshader` — Y-axis billboards built from the camera's
  ground-flattened right vector, so characters stay perfectly upright even in a
  near-top-down shot. The normal is bent outward into a shallow cylinder so the scene's
  directional light *wraps* the sprite and it reads as volume rather than a decal. Plus
  an alpha-ring outline, a silhouette rim light, and a flash channel the simulation
  drives during battles.
* `voxel_water.gdshader` — crossing sine swells with hard stepped specular glints.
* The `WorldEnvironment` supplies ACES tonemapping, SSAO, heavy bloom, height fog and a
  tilt-shift depth of field whose focal band tracks the camera's zoom, so a wide shot
  always reads as a miniature.

**All sprites are generated procedurally at runtime** (`SpriteFactory.gd`) — 100
distinguishable pixel-art trainers assembled from six head archetypes with seeded
palettes, and rampagers drawn as mirrored creature masses whose colour comes from the
species' own `Color` field and whose spines and horns scale with its BST. Nothing is
loaded from disk, and the same seed always produces the same character.

---

## 7. The chronicle

`Chronicle.gd` records **every discrete thing that happens** across 22 categories: world
generation, round transitions, spawns, party changes, movement intents, perception
(including first contact and closing/withdrawing detection), belief writes and revisions,
information exchanges, lies told and lies caught, reputation changes, battle start/end,
every battle turn, every point of damage, statuses and stat stages, faints, experience and
level-ups and moves learned and evolutions, thefts, eliminations, rampager behaviour, the
plague, every neural weight update with its reward and gene drift, and the final standings.

Events are held in memory (capped, with the number rolled out reported rather than
silently dropped) and streamed to `user://logs/<run_id>.jsonl` as JSON Lines, which is
never truncated. A full 100-trainer game produces ~319,000 events / ~82 MB. A
`<run_id>_summary.json` is written alongside it at the end.

```json
{"id":1,"tick":0,"t":0.0,"round":0,"phase":"init","cat":"WORLD","kind":"run_begin",
 "text":"Run run_90210 begins.","actors":[],"data":{...}}
```

The in-game log panel filters live by category and free text; the inspector reconstructs
any single agent's entire personal history from the `actors` field.

---

## 8. Reproducibility

**A run is byte-identical given its seed** — verified by running the same seed twice and
diffing both the final report and the per-category event counts.

Two things make that true, and both were bugs first:

1. **The simulation clock is fixed-step.** Everything that can affect an outcome —
   movement, decisions, round timing, battles — advances in `Cfg.SIM_STEP` (1/60 s)
   increments driven by `GameDirector`, never from the frame delta. `time_scale` only
   meters how many steps a frame turns.
2. **Every consumer owns a seeded stream.** `RandomStream` is a xorshift32+Weyl generator
   with no signed-shift hazards in GDScript; world gen, each agent brain and each battle
   fork their own. Note the comment on `RandomStream._unit()`: an unqualified `randf()`
   *inside* that class silently resolves to GDScript's **global** `randf()`, which draws
   from the engine's own unseeded generator — that one shadowing mistake had most of the
   simulation's randomness bypassing the seeded streams entirely.

Changing `time_scale` mid-run changes the step interleaving, so reproducing a run means
leaving it fixed.

---

## 9. Layout

```
project.godot              autoloads: Cfg, Rng, Dex, Chronicle
scenes/Main.tscn           the whole pre-wired scene: environment, three-point
                           lighting, camera rig, simulation node, full HUD
data/*.json                baked dataset (species, moves, abilities, types,
                           natures, growth curves, manifest)
tools/bake_data.py         PokéAPI + Essentials -> data/
shaders/
  voxel_terrain.gdshader   HD-2D voxel shading with baked AO
  voxel_water.gdshader     stylised stepped-specular water
  octopath_billboard.gdshader   upright 2.5D character billboards
scripts/
  core/Cfg.gd              every tunable, plus the fixed-step constant
  core/RandomStream.gd     deterministic PRNG
  core/Rng.gd              named/forked stream registry
  core/Dex.gd              dataset loader, type chart, exp curves, learnsets
  core/Chronicle.gd        the record
  pokemon/PokemonInstance.gd   stats, exp, learnsets, evolution
  pokemon/MoveEffects.gd       function-code compiler
  pokemon/BattleEngine.gd      the battle engine
  agents/NeuralNet.gd      MLP with hand-written forward/backward
  agents/Genome.gd         the basal algorithm's 20 mutable parameters
  agents/BeliefStore.gd    beliefs, provenance, trust, lie detection
  agents/AgentBrain.gd     perception -> features -> policy -> learning
  agents/TrainerAgent.gd   a simulated player
  agents/WildAgent.gd      a rampager
  world/VoxelWorld.gd      generation, meshing, spatial queries
  world/SpriteFactory.gd   procedural trainer and creature sprites
  world/Billboard.gd       sprite + shadow + status bar
  world/CameraRig.gd       diorama camera
  sim/GameDirector.gd      rounds, waves, battles, spoils, plague, report
  sim/Main.gd              entry point, CLI, input
  ui/HUD.gd                clock, roster, inspector, chronicle feed, report
```

---

## 10. Known scope limits

Stated plainly rather than buried:

* **189 of 740 moves** (25.5%) fall back to plain damage instead of their special effect.
* **Held items are not modelled at all**, so item-dependent moves and abilities no-op.
* Roughly **45 abilities** are implemented; the rest are inert.
* Movement is direct steering with a step-height check, not pathfinding — an agent can
  stall against a tall pillar for a moment before its wander vector rotates it away.
* Battles resolve instantly rather than playing out on screen; the billboards flash and
  the chronicle carries the turn-by-turn text.
* `MOVE` and `SENSE` are hidden in the log panel by default (they are ~85% of all events);
  press `K` to show every category.
