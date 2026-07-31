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
## Out-of-battle passive healing, fraction of max HP per second.
var regen_rate: float = 0.018
## Cooldown after any battle before an agent may start another, in seconds.
var battle_cooldown: float = 6.0
## Cooldown between two info exchanges with the same partner.
var share_cooldown: float = 4.0

# ------------------------------------------------------------- wild threats
## Wild spawns in round r (r >= 2).
var wild_base_count: int = 2
var wild_count_growth: float = 1.35
## BST band a round-r rampager is drawn from.
var wild_bst_start: float = 320.0
var wild_bst_end: float = 690.0
## Rampagers are levelled relative to the median surviving trainer.
var wild_level_bonus_start: int = 2
var wild_level_bonus_end: int = 18
var wild_sense_radius: float = 30.0
var wild_move_speed: float = 7.2

# -------------------------------------------------------------- final plague
## Fraction of the way through round 10 at which the plague hits.
var plague_at: float = 0.45
## Chance each party member turns wild when the plague lands.
var plague_chance: float = 0.34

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
## Safety valve: battles longer than this are decided on remaining HP.
var battle_max_turns: int = 300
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
		"plague": {"at": plague_at, "chance": plague_chance},
	}
