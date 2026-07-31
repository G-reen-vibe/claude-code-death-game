extends Node
## Cfg (autoload)
##
## Every tunable knob for a run lives here so the simulation can be reproduced
## exactly from a seed plus this struct. The HUD mutates a few of these live
## (time scale, log verbosity); the rest are read once at world generation.

signal time_scale_changed(value: float)

# ---------------------------------------------------------------- run shape
## Simulated players placed at initialization.
var trainer_count: int = 100
## Rounds in a full game. Round 1 is the grace period.
var round_count: int = 10
## Wall-clock seconds a round lasts at time_scale 1.0.
var round_seconds: float = 60.0
## Seconds of "aftermath" once round 10 ends, before the run is sealed.
var epilogue_seconds: float = 12.0
## Hard party cap. Owning a seventh Pokemon is impossible: a full trainer who
## wins a battle must decide whether the prize is worth releasing someone for.
var party_slots: int = 6

# ------------------------------------------------------------------- arena
## Arena is a square voxel room ARENA_SIZE x ARENA_SIZE tiles.
var arena_size: int = 96
## Height budget for terrain columns (walls go higher).
var arena_height: int = 24
## Edge wall height above the highest terrain.
var wall_height: int = 7
## World units per voxel.
var voxel_size: float = 1.0

# ------------------------------------------------------------------ agents
var start_party_min: int = 2
var start_party_max: int = 3
var start_level_min: int = 18
var start_level_max: int = 32
## Agents re-evaluate their policy this many times per second.
var decision_hz: float = 4.0
## How far an agent can sense entities, in world units.
var sense_radius: float = 26.0
## Range within which SHARE / ATTACK become legal.
var interact_range: float = 5.0
## Base movement speed in world units per second.
var move_speed: float = 6.0
## Pokemon do not heal during a round. Damage, status and spent PP all persist
## until the round ends, which is what makes shop-bought healing worth money.
var heal_between_rounds: bool = true
## Fraction of max HP restored at a round boundary (1.0 = full heal).
var round_end_heal: float = 1.0
## Cooldown after any battle before an agent may start another, in seconds.
var battle_cooldown: float = 0.0
## Cooldown between two info exchanges with the same partner.
var share_cooldown: float = 4.0

# ------------------------------------------------------------- wild threats
## Wild spawns in round r (r >= 2).
var wild_base_count: int = 2
var wild_count_growth: float = 1.35
## BST band a round-r rampager is drawn from.
var wild_bst_start: float = 400.0
var wild_bst_end: float = 720.0
## Rampagers are levelled relative to the median surviving trainer, and they
## are meant to be a genuine threat rather than free experience: perfect IVs,
## invested EVs, and a level lead that widens sharply as the rounds go on.
var wild_level_bonus_start: int = 6
var wild_level_bonus_end: int = 38
var wild_perfect_ivs: bool = true
var wild_ev_investment: int = 168
## Rampagers with no quarry drift toward the well, where the trainers gather.
var wild_well_attraction: float = 0.45
var wild_sense_radius: float = 30.0
var wild_move_speed: float = 7.2

# -------------------------------------------------------------- the plagues
## Round at which the leader is singled out: whoever is ahead loses their
## highest-statted Pokemon, which turns and hunts them.
var leader_plague_round: int = 5
var leader_plague_at: float = 0.35
## Fraction of the way through the final round at which the full plague hits.
var plague_at: float = 0.45
## Chance each party member turns wild when the final plague lands.
var plague_chance: float = 0.34

# ------------------------------------------------------------------ economy
## The wishing well sits at the centre of the arena. Everything to do with
## money happens inside this radius - and so does everything else, because the
## centre is the most dangerous open ground on the map.
var well_radius: float = 9.0
## Money granted per point of a sacrificed Pokemon's true stat total.
var sacrifice_rate: float = 1.0
## Bonus multiplier for sacrificing a Pokemon you originally owned.
var sacrifice_loyalty_bonus: float = 1.15
## Starting purse.
var start_money: int = 900
## Largest single gift, as a fraction of the giver's purse.
var max_gift_fraction: float = 0.6
## The purse size an agent stops feeling poor at. Drives how hard the basal
## algorithm pushes toward the well and toward sacrificing.
var comfortable_purse: int = 2400

# ------------------------------------------------------------------ neural
var nn_hidden_a: int = 32
var nn_hidden_b: int = 20
var nn_learning_rate: float = 0.035
var nn_gene_learning_rate: float = 0.012
var nn_discount: float = 0.92
var nn_trace_decay: float = 0.85
## Initial output-layer weight scale. Near zero => agents start out obeying the
## basal algorithm exactly, and the network's influence grows as it learns.
var nn_output_init: float = 0.02
var nn_exploration: float = 0.16
var nn_exploration_decay: float = 0.965

# --------------------------------------------------------------- evolution
## Games are not the unit of work - generations are. A run plays game after
## game forever, breeding each generation from the last one's survivors.
var train_forever: bool = true
## Stop after this many generations (0 = never stop).
var max_generations: int = 0
## Copied into the next generation bit-for-bit, as a fraction of the roster.
var elite_fraction: float = 0.12
## Fresh random genotypes per generation, to keep the pool from collapsing.
var immigrant_fraction: float = 0.06
## Offspring produced by neuron-wise crossover rather than cloning.
var crossover_fraction: float = 0.55
## Tournament size for parent selection.
var tournament_size: int = 4
## Starting per-weight mutation sigma; each genotype then adapts its own.
var mutation_sigma: float = 0.035
var mutation_sigma_min: float = 0.002
var mutation_sigma_max: float = 0.25
## Probability a given weight is touched at all when a genotype mutates.
var mutation_rate: float = 0.18
## Generations of regression before the archived champion is re-injected.
var champion_patience: int = 6
## Inherited exploration is annealed each generation.
var inherited_exploration_decay: float = 0.97
## Persist the pool here after every generation so training survives restarts.
var lineage_path: String = "user://lineage/pool.json"
## Keep only this many per-generation chronicle files on disk (0 = keep all).
var keep_generation_logs: int = 6
## In training mode the highest-volume feeds are muted so a thousand
## generations do not fill the disk.
var training_mode: bool = true

# --------------------------------------------------------------- chronicle
## Hard cap on in-memory events. Older entries are dropped from the head.
var log_capacity: int = 500000
## Mirror every event to user://logs/<run>.jsonl as it happens.
var log_to_disk: bool = true
## Log per-decision movement intents. Very verbose (~4 Hz x 100 agents).
var log_movement: bool = true
## Log every individual battle turn.
var log_battle_turns: bool = true
## Log neural-network weight updates.
var log_learning: bool = true

# ------------------------------------------------------------------ battle
## Battles are live: one turn resolves every this many seconds of simulation
## time, so a fight is a thing that happens in the world over ten or twenty
## seconds rather than an instant result. That window is what gives anyone else
## the chance to walk over and interject.
var battle_turn_seconds: float = 0.55
## Safety valve: battles longer than this are decided on remaining HP.
var battle_max_turns: int = 90
## How close an entity must be to an ongoing fight to join it.
var interject_range: float = 12.0
## Minimum seconds between one trainer's calls for help.
var help_call_cooldown: float = 5.0
## A downed trainer has until the end of the round to find a Pokemon.
var downed_grace_rounds: int = 1
## Money per point of BST when buying a Pokemon from the well.
var pokemon_price_per_bst: float = 3.2
var pokemon_price_floor: int = 700
## Rampager overworld speed = base + factor * (true Speed stat).
var wild_speed_base: float = 3.2
var wild_speed_per_stat: float = 0.028
## Multiplier on exp from beating another trainer's Pokemon.
var trainer_exp_bonus: float = 1.5

# ------------------------------------------------------------- presentation
## The simulation advances in fixed steps of this length. Everything that can
## affect an outcome - movement, decisions, round timing, battles - is driven
## from this clock and never from the frame delta, which is what makes a run
## reproducible from its seed rather than from the machine it ran on.
const SIM_STEP: float = 1.0 / 60.0

## Simulation steps per rendered frame. Fractions accumulate exactly, so 0.5
## runs half speed and 16.0 runs sixteen steps a frame. Changing this mid-run
## changes the step interleaving, so reproducing a run means keeping it fixed.
var _time_scale: float = 1.0
var time_scale: float:
	get:
		return _time_scale
	set(value):
		_time_scale = clampf(value, 0.0, 16.0)
		time_scale_changed.emit(_time_scale)

var show_billboards: bool = true
var camera_follow_action: bool = true

# ------------------------------------------------------------------- seed
var seed_value: int = 0
var run_id: String = ""


func _ready() -> void:
	if seed_value == 0:
		seed_value = int(Time.get_unix_time_from_system()) & 0x7FFFFFFF
	run_id = "run_%d" % seed_value


## Number of rampagers spawned at the start of round `r`.
func wild_count_for_round(r: int) -> int:
	if r < 2:
		return 0
	return int(round(wild_base_count * pow(wild_count_growth, float(r - 2))))


## BST target for a rampager spawned in round `r`.
func wild_bst_for_round(r: int) -> float:
	var t: float = clampf(float(r - 2) / maxf(1.0, float(round_count - 2)), 0.0, 1.0)
	return lerpf(wild_bst_start, wild_bst_end, t)


## Extra levels a round-`r` rampager gets over the median trainer level.
func wild_level_bonus_for_round(r: int) -> int:
	var t: float = clampf(float(r - 2) / maxf(1.0, float(round_count - 2)), 0.0, 1.0)
	return int(round(lerpf(float(wild_level_bonus_start), float(wild_level_bonus_end), t)))


func as_dict() -> Dictionary:
	return {
		"seed": seed_value,
		"trainer_count": trainer_count,
		"round_count": round_count,
		"round_seconds": round_seconds,
		"arena_size": arena_size,
		"start_party": [start_party_min, start_party_max],
		"start_level": [start_level_min, start_level_max],
		"decision_hz": decision_hz,
		"sense_radius": sense_radius,
		"interact_range": interact_range,
		"nn": {
			"hidden": [nn_hidden_a, nn_hidden_b],
			"lr": nn_learning_rate,
			"gene_lr": nn_gene_learning_rate,
			"discount": nn_discount,
		},
		"plague": {"at": plague_at, "chance": plague_chance,
			"leader_round": leader_plague_round},
		"economy": {"start_money": start_money, "well_radius": well_radius},
		"evolution": {
			"elite": elite_fraction, "immigrant": immigrant_fraction,
			"crossover": crossover_fraction, "sigma": mutation_sigma,
		},
	}
