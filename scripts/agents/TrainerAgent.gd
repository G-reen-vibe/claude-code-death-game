class_name TrainerAgent
extends Node3D
## One simulated player.
##
## Owns a party, a brain (AgentBrain), a body in the arena and a personal
## history. Every decision tick it is handed the entities it can currently
## sense, writes what it perceives into its belief store, asks the brain what
## to do, and carries the answer out: move towards or away from a target, talk
## to it (honestly or otherwise), attack it, or hold position and recover.

const NAME_PREFIX: PackedStringArray = [
	"Ash", "Bre", "Cor", "Dara", "Eli", "Fen", "Gale", "Hara", "Idris", "Jun",
	"Kai", "Lys", "Mira", "Nox", "Orin", "Pell", "Quen", "Rhea", "Sable", "Tor",
	"Ume", "Vale", "Wren", "Xan", "Yara", "Zeph", "Bran", "Cael", "Dell", "Ever",
]
const NAME_SUFFIX: PackedStringArray = [
	"ley", "wick", "mar", "ton", "ris", "dan", "por", "veil", "thorn", "quist",
	"hale", "vane", "lock", "rune", "shaw", "fell", "burn", "crest", "mont", "reed",
]

## Hard party cap. There is no reserve any more: six is all a trainer can hold,
## so every prize is a decision about who to let go of.
const PARTY_SLOTS: int = 6

signal state_changed(agent: TrainerAgent)

var id: int = -1
var display_name: String = "?"
var brain: AgentBrain
var party: Array[PokemonInstance] = []
var world: VoxelWorld
var director: Node

var alive: bool = true
var in_battle: bool = false
## The battle this trainer is currently inside, if any.
var battle_ref = null
## Out of Pokemon but not out of the game: a downed trainer has until the end of
## the round to buy one at the well or be handed one by somebody else.
var downed: bool = false
var downed_at_round: int = -1
var recoveries: int = 0
## Promises made to us, and by us, so a broken one can be caught.
var pledges_received: Dictionary = {}
var pledges_made: Dictionary = {}
var pledges_kept: int = 0
var pledges_broken: int = 0
var help_calls_heard: int = 0
var help_calls_made: int = 0
var _help_cooldown: float = 0.0
var interjections: int = 0
var kills_stolen: int = 0
var eliminated_at_round: int = -1
var eliminated_by: int = -1

var billboard: Billboard
var followers: FollowerTrail
var stream: RandomStream

# --- movement -------------------------------------------------------------
var move_mode: String = "wander"      ## wander | toward | away | hold
var move_target_id: int = -1
var move_target_pos: Vector3 = Vector3.ZERO
var wander_dir: Vector3 = Vector3.FORWARD
var speed_scale: float = 1.0
var _wander_timer: float = 0.0

# --- timing ---------------------------------------------------------------
var decision_phase: float = 0.0
var _decision_timer: float = 0.0
var battle_cooldown: float = 0.0
var _share_cooldowns: Dictionary = {}
var _last_distance: Dictionary = {}
var _known_contacts: Dictionary = {}

# --- record ---------------------------------------------------------------
var battles: int = 0
var wins: int = 0
var losses: int = 0
var steals: int = 0
var pokemon_lost: int = 0
var rampagers_felled: int = 0
var lies_told: int = 0
var truths_told: int = 0
var lies_detected: int = 0
var messages_received: int = 0
var distance_travelled: float = 0.0
var rounds_survived: int = 0
var last_decision: Dictionary = {}

# --- economy --------------------------------------------------------------
var money: int = 0
## item id -> count
var bag: Dictionary = {}
var money_earned: int = 0
var money_spent: int = 0
var money_given: int = 0
var money_received: int = 0
var sacrifices: int = 0
var purchases: int = 0
var releases: int = 0
var recruits_declined: int = 0
var items_used: int = 0
var well_visits: int = 0
var well_ticks: int = 0
var _at_well_last_tick: bool = false


static func generate_name(index: int, rng: RandomStream) -> String:
	var a: String = NAME_PREFIX[rng.randi_range(0, NAME_PREFIX.size() - 1)]
	var b: String = NAME_SUFFIX[rng.randi_range(0, NAME_SUFFIX.size() - 1)]
	return "%s%s-%02d" % [a, b, index]


func setup(agent_id: int, agent_name: String, starting_party: Array,
		voxel_world: VoxelWorld, game_director: Node, rng: RandomStream) -> void:
	id = agent_id
	display_name = agent_name
	world = voxel_world
	director = game_director
	stream = rng
	party.clear()
	for p in starting_party:
		p.owner_id = id
		if p.original_owner_id < 0:
			p.original_owner_id = id
		party.append(p)

	money = Cfg.start_money
	brain = AgentBrain.new(id, rng.fork(id))
	decision_phase = rng.randf()
	speed_scale = rng.randf_range(0.88, 1.14)
	wander_dir = Vector3(rng.randf_range(-1.0, 1.0), 0.0, rng.randf_range(-1.0, 1.0)).normalized()

	billboard = Billboard.new()
	billboard.name = "Billboard"
	billboard.setup(SpriteFactory.trainer_texture(agent_id * 2654435761 + 17), 1.7, 2.5)
	add_child(billboard)
	billboard.set_bar(1.0)

	# The party walks behind its trainer, drawn with the species' own artwork.
	followers = FollowerTrail.new()
	followers.name = "Followers"
	followers.owner_id = agent_id
	add_child(followers)
	followers.sync_party(party, global_position)


# ------------------------------------------------------------------- queries
## Every Pokemon this trainer owns, including the reserve.
func alive_party() -> Array:
	var out: Array = []
	for p in party:
		if not p.is_fainted():
			out.append(p)
	return out


## The party is the whole party - the cap is enforced on acquisition, not here.
func battle_party() -> Array:
	return party.duplicate()


func party_is_full() -> bool:
	return party.size() >= PARTY_SLOTS


## How badly this trainer needs healing, in [0, 1]. Drives well-seeking and
## purchase choices, and matters because nothing heals until the round ends.
func heal_need() -> float:
	if party.is_empty():
		return 0.0
	var need: float = 0.0
	for p in party:
		need += 1.0 - p.hp_fraction()
	return clampf(need / float(party.size()), 0.0, 1.0)


func weakest_member() -> PokemonInstance:
	var worst: PokemonInstance = null
	for p in party:
		if worst == null or p.power_score() < worst.power_score():
			worst = p
	return worst


func bag_count() -> int:
	var total: int = 0
	for k in bag.keys():
		total += int(bag[k])
	return total


func party_size() -> int:
	return party.size()


func party_hp_fraction() -> float:
	if party.is_empty():
		return 0.0
	var total: float = 0.0
	for p in party:
		total += p.hp_fraction()
	return total / float(party.size())


func party_power() -> float:
	var total: float = 0.0
	for p in party:
		total += p.power_score()
	return total


func average_level() -> float:
	if party.is_empty():
		return 1.0
	var total: float = 0.0
	for p in party:
		total += float(p.level)
	return total / float(party.size())


func strongest() -> PokemonInstance:
	var best: PokemonInstance = null
	for p in party:
		if best == null or p.power_score() > best.power_score():
			best = p
	return best


func total_kos() -> int:
	var total: int = 0
	for p in party:
		total += p.kos_dealt
	return total


func is_available() -> bool:
	return alive and not in_battle and not downed and not alive_party().is_empty()


## Nothing left to send out. Called by the director whenever the party changes.
func refresh_downed(round_index: int) -> bool:
	var empty: bool = party.is_empty()
	if empty and not downed:
		downed = true
		downed_at_round = round_index
		if billboard != null:
			billboard.set_tint(Color(0.55, 0.52, 0.62))
			billboard.set_outline(Color(0.5, 0.1, 0.12), 1.6)
		Chronicle.write(Chronicle.PARTY, "downed",
			"%s has no Pokemon left and must find one before round %d ends." % [
				display_name, round_index],
			{"agent": id, "round": round_index, "money": money}, [id])
		brain.reward(-1.4, "lost_last_pokemon", {"round": round_index})
		state_changed.emit(self)
	elif not empty and downed:
		downed = false
		recoveries += 1
		if billboard != null:
			billboard.set_tint(Color.WHITE)
			billboard.set_outline(Color(0.05, 0.04, 0.09), 1.0)
		Chronicle.write(Chronicle.PARTY, "recovered",
			"%s is back in the game with %s." % [display_name, party[0].short()],
			{"agent": id, "round": round_index, "species": party[0].species_id,
				"recoveries": recoveries}, [id])
		brain.reward(1.6, "recovered_from_downed", {"round": round_index})
		state_changed.emit(self)
	return downed


## Move if we can, and if the direct line is blocked by a step too tall, try
## sliding along it. Without this an agent that wants to reach something behind
## a rise simply presses into the rise for the rest of the game.
func _try_step(from: Vector3, dir: Vector3, speed: float, delta: float) -> Vector3:
	var options: Array = [dir,
		dir.rotated(Vector3.UP, PI * 0.33), dir.rotated(Vector3.UP, -PI * 0.33),
		dir.rotated(Vector3.UP, PI * 0.6), dir.rotated(Vector3.UP, -PI * 0.6)]
	for candidate in options:
		var next: Vector3 = world.clamp_to_arena(from + candidate.normalized() * speed * delta)
		if world.ground_height(next.x, next.z) - from.y <= 1.4:
			return next
	return from


# ------------------------------------------------------------------ movement
## Advanced by GameDirector on the fixed simulation clock.
func advance(delta: float) -> void:
	if not alive or world == null:
		return
	if in_battle:
		return

	_wander_timer -= delta
	if move_mode == "wander" and _wander_timer <= 0.0:
		_wander_timer = stream.randf_range(1.5, 4.0)
		wander_dir = wander_dir.rotated(Vector3.UP, stream.randf_range(-1.4, 1.4)).normalized()

	var dir := Vector3.ZERO
	match move_mode:
		"toward":
			dir = (move_target_pos - global_position)
			dir.y = 0.0
			if dir.length() < Cfg.interact_range * 0.55:
				dir = Vector3.ZERO
		"away":
			dir = (global_position - move_target_pos)
			dir.y = 0.0
		"wander":
			dir = wander_dir
		"hold":
			dir = Vector3.ZERO

	if dir.length_squared() > 0.0001:
		dir = dir.normalized()
		var speed: float = Cfg.move_speed * speed_scale
		if world.is_water_at(global_position.x, global_position.z):
			speed *= 0.55
		var next: Vector3 = _try_step(global_position, dir, speed, delta)
		if next.is_equal_approx(global_position):
			wander_dir = wander_dir.rotated(Vector3.UP, PI * 0.5)
		distance_travelled += global_position.distance_to(next)
		global_position = next

	global_position.y = lerpf(global_position.y,
		world.ground_height(global_position.x, global_position.z), clampf(delta * 9.0, 0.0, 1.0))

	if billboard != null:
		billboard.set_bar(party_hp_fraction())
	if followers != null:
		followers.sync_party(party, global_position)
		followers.advance(delta, global_position)


# ------------------------------------------------------------------ decisions
## Called by the director at Cfg.decision_hz, staggered by decision_phase.
func decision_tick(neighbours: Array, round_info: Dictionary, delta: float) -> void:
	if not alive:
		return
	# Being in a fight does not make you mute. A trainer mid-battle still gets a
	# decision tick - it is just that almost nothing is legal except shouting,
	# which is exactly the situation in which shouting is worth something.
	battle_cooldown = maxf(0.0, battle_cooldown - delta)
	_help_cooldown = maxf(0.0, _help_cooldown - delta)
	for key in _share_cooldowns.keys():
		_share_cooldowns[key] = maxf(0.0, float(_share_cooldowns[key]) - delta)
	brain.beliefs.decay(delta, brain.gene("trust_decay"))
	_use_items_if_needed()

	var observed: Array = _perceive(neighbours)
	var ctx: Dictionary = _build_context(observed, round_info)
	var decision: Dictionary = brain.decide(ctx)
	last_decision = decision
	_execute(decision, observed, round_info)


## Turn raw neighbour data into beliefs, and notice who is closing on us.
func _perceive(neighbours: Array) -> Array:
	var now: float = Chronicle.sim_time
	var observed: Array = []
	var seen_ids: Dictionary = {}

	for n in neighbours:
		var other = n["entity"]
		var nid: int = int(n["id"])
		var dist: float = float(n["distance"])
		seen_ids[nid] = true

		var previous: float = float(_last_distance.get(nid, dist))
		var closing: float = clampf((previous - dist) / maxf(0.05, Cfg.move_speed * (1.0 / Cfg.decision_hz)), -1.0, 1.0)
		_last_distance[nid] = dist

		# Perception degrades with distance: a far-off trainer's strength is a
		# guess, a nearby one is measured.
		var clarity: float = clampf(1.0 - dist / maxf(1.0, Cfg.sense_radius), 0.05, 1.0)
		var true_power: float = float(n["power"])
		var noise: float = stream.gauss() * true_power * 0.30 * (1.0 - clarity)
		var estimate: float = maxf(1.0, true_power + noise)

		if not _known_contacts.has(nid):
			_known_contacts[nid] = now
			Chronicle.write(Chronicle.SENSE, "first_contact",
				"%s sensed %s for the first time at %.1fm." % [display_name, String(n["name"]), dist],
				{"agent": id, "other": nid, "distance": snappedf(dist, 0.1),
					"kind": String(n["kind"])}, [id, nid])

		brain.beliefs.note_contact(nid, now)
		brain.beliefs.observe(nid, BeliefStore.KIND, String(n["kind"]), now)

		# Close enough to actually count their party: verify what we were told.
		if dist <= Cfg.interact_range * 1.8:
			var report: Dictionary = brain.beliefs.verify(nid, BeliefStore.PARTY_POWER,
				true_power, brain.gene("grudge_weight"), now)
			brain.beliefs.verify(nid, BeliefStore.PARTY_SIZE, int(n["party_size"]),
				brain.gene("grudge_weight"), now)
			if bool(report.get("was_lie", false)):
				lies_detected += 1
				var liar: int = int(report["speaker"])
				Chronicle.write(Chronicle.DECEIT, "lie_caught",
					"%s caught agent %d in a lie about %s's strength." % [
						display_name, liar, String(n["name"])],
					{"agent": id, "liar": liar, "subject": nid,
						"trust_now": snappedf(brain.beliefs.trust_in(liar), 0.01)},
					[id, liar, nid])
				brain.reward(0.30, "caught_a_lie", {"liar": liar})
			elif bool(report.get("was_wrong", false)):
				Chronicle.write(Chronicle.MEMORY, "belief_corrected",
					"%s corrected a mistaken belief about %s." % [display_name, String(n["name"])],
					{"agent": id, "subject": nid}, [id, nid])
		else:
			brain.beliefs.observe(nid, BeliefStore.PARTY_POWER, estimate, now)
			brain.beliefs.observe(nid, BeliefStore.PARTY_SIZE, int(n["party_size"]), now)

		if String(n["kind"]) == "trainer" and dist <= Cfg.interact_range * 1.2:
			# Close enough to see the purse, which settles any boasting.
			brain.beliefs.verify(nid, BeliefStore.MONEY, int(other.money),
				brain.gene("grudge_weight"), now)
		if String(n["kind"]) == "trainer" and dist <= Cfg.interact_range * 1.8:
			var top: PokemonInstance = other.strongest() if other.has_method("strongest") else null
			if top != null:
				brain.beliefs.observe(nid, BeliefStore.TOP_SPECIES, top.species_id, now)
				brain.beliefs.observe(nid, BeliefStore.TOP_LEVEL, top.level, now)
		brain.beliefs.observe(nid, BeliefStore.LAST_POSITION, other.global_position, now)

		var entry: Dictionary = n.duplicate()
		entry["approaching"] = closing
		entry["estimate"] = estimate
		entry["can_receive"] = float(_share_cooldowns.get(nid, 0.0)) <= 0.0
		observed.append(entry)

		if Cfg.log_movement and absf(closing) > 0.55:
			Chronicle.write(Chronicle.SENSE, "vector",
				"%s registers %s %s (%.1fm)." % [display_name, String(n["name"]),
					"closing" if closing > 0.0 else "withdrawing", dist],
				{"agent": id, "other": nid, "closing": snappedf(closing, 0.01),
					"distance": snappedf(dist, 0.1)}, [id, nid])

	# Forget the range of anything we can no longer see.
	for key in _last_distance.keys():
		if not seen_ids.has(key):
			_last_distance.erase(key)

	# Physical surroundings, not just other agents.
	_sense_terrain()
	return observed


func _sense_terrain() -> void:
	if world == null:
		return
	var now: float = Chronicle.sim_time
	var on_water: bool = world.is_water_at(global_position.x, global_position.z)
	var centre: Vector3 = world.world_center()
	var to_centre: float = Vector2(global_position.x - centre.x, global_position.z - centre.z).length()
	var high: bool = global_position.y > world.ground_height(centre.x, centre.z) + 3.0
	brain.beliefs.observe(-1, "terrain_water", on_water, now)
	brain.beliefs.observe(-1, "terrain_high_ground", high, now)
	brain.beliefs.observe(-1, "terrain_spire_distance", to_centre, now)

	# The spire is visible from anywhere; walking within sight of it settles any
	# directions we were given - including ones we were deliberately misled with.
	if to_centre <= Cfg.sense_radius * 1.5:
		var report: Dictionary = brain.beliefs.verify(-1, BeliefStore.LANDMARK_SPIRE,
			centre, brain.gene("grudge_weight"), now)
		if bool(report.get("was_lie", false)):
			lies_detected += 1
			var liar: int = int(report["speaker"])
			Chronicle.write(Chronicle.DECEIT, "lie_caught",
				"%s reaches the spire and realises agent %d misdirected them." % [
					display_name, liar],
				{"agent": id, "liar": liar, "about": "landmark_spire",
					"trust_now": snappedf(brain.beliefs.trust_in(liar), 0.01)}, [id, liar])
			brain.reward(0.30, "caught_a_lie", {"liar": liar, "about": "landmark"})
			if director != null and director.has_method("penalize_liar"):
				director.penalize_liar(liar, id)
	if on_water:
		brain.beliefs.observe(-1, BeliefStore.LANDMARK_WATER, global_position, now)


func _build_context(observed: Array, round_info: Dictionary) -> Dictionary:
	var neighbours: Array = []
	for n in observed:
		var other = n["entity"]
		neighbours.append({
			"id": int(n["id"]),
			"distance": float(n["distance"]),
			"is_wild": String(n["kind"]) == "rampager",
			"power": float(n["estimate"]),
			"approaching": float(n["approaching"]),
			"can_receive": bool(n["can_receive"]),
			"in_battle": bool(other.in_battle) if "in_battle" in other else false,
			"is_downed": 1.0 if ("downed" in other and other.downed) else 0.0,
			"i_pledged": 1.0 if pledges_made.has(int(n["id"])) else 0.0,
		})
	var living: int = alive_party().size()
	var at_well: bool = world != null and world.at_well(global_position)
	var affordable: Array = ItemCatalog.affordable(money)
	var wanted: String = brain.choose_purchase(affordable, party, money)
	var sac_target: PokemonInstance = brain.choose_sacrifice(party)
	var well_distance: float = world.distance_to_well(global_position) if world != null else 999.0
	var span: float = float(Cfg.arena_size) * Cfg.voxel_size * 0.75

	if at_well and not _at_well_last_tick:
		well_visits += 1
		Chronicle.write(Chronicle.ECONOMY, "arrive",
			"%s reaches the wishing well with %d money." % [display_name, money],
			{"agent": id, "money": money, "party": party.size(),
				"heal_need": snappedf(heal_need(), 0.01)}, [id])
	if at_well:
		well_ticks += 1
	_at_well_last_tick = at_well

	var nearest_battle: Dictionary = {}
	if director != null and director.has_method("nearest_battle_for"):
		nearest_battle = director.nearest_battle_for(self)

	return {
		"battle": {
			"in_battle": in_battle,
			"my_hp": party_hp_fraction(),
			"nearest": nearest_battle,
		},
		"social": {
			"help_calls": help_calls_heard,
			"pledges": pledges_received.size(),
		},
		"economy": {
			"money": money,
			"bag_count": bag_count(),
			"at_well": at_well,
			"well_proximity": clampf(1.0 - well_distance / maxf(1.0, span), 0.0, 1.0),
			"party_full": party_is_full(),
			"can_buy": wanted != "",
			"best_item_value": 0.0 if wanted == "" else ItemCatalog.usefulness(wanted, party),
			"best_item_is_held": wanted != "" and ItemCatalog.is_held(wanted),
			"can_sacrifice": sac_target != null and party.size() >= 2,
			"sacrifice_value": 0.0 if sac_target == null else float(sac_target.total_true_stats()),
			"heal_need": heal_need(),
			"cheapest_price": ItemCatalog.cheapest_price(),
			"comfortable_purse": Cfg.comfortable_purse,
			"can_buy_pokemon": money >= Cfg.pokemon_price_floor and not party_is_full(),
		},
		"self": {
			"downed": downed,
			"hp": party_hp_fraction(),
			"party_size": party.size(),
			"avg_level": average_level(),
			"power": party_power(),
			"alive_ratio": float(living) / maxf(1.0, float(party.size())),
			"kos": total_kos(),
		},
		"neighbours": neighbours,
		"round": round_info,
		"legal": {
			# Round one bans nothing. It is a grace period only in that no
			# rampagers have been released yet.
			"attack": battle_cooldown <= 0.0 and living > 0 and not in_battle,
			"share": not in_battle,
		},
	}


func _execute(decision: Dictionary, observed: Array, round_info: Dictionary) -> void:
	var action: int = int(decision["action"])
	var target_id: int = int(decision["target"])
	var target: Dictionary = {}
	for n in observed:
		if int(n["id"]) == target_id:
			target = n
			break

	match action:
		AgentBrain.Action.WANDER:
			move_mode = "wander"
			move_target_id = -1
			if Cfg.log_movement:
				Chronicle.write(Chronicle.MOVE, "wander",
					"%s wanders." % display_name,
					{"agent": id, "basal": snappedf(float(decision["basal"]), 0.1),
						"nn_bias": snappedf(float(decision["nn_bias"]), 0.1)}, [id])

		AgentBrain.Action.REGROUP:
			move_mode = "hold"
			move_target_id = -1
			if Cfg.log_movement:
				Chronicle.write(Chronicle.MOVE, "regroup",
					"%s holds position to recover (party at %d%%)." % [
						display_name, int(party_hp_fraction() * 100.0)],
					{"agent": id, "hp": snappedf(party_hp_fraction(), 0.01)}, [id])

		AgentBrain.Action.APPROACH:
			if target.is_empty():
				move_mode = "wander"
				return
			move_mode = "toward"
			move_target_id = target_id
			move_target_pos = target["entity"].global_position
			if Cfg.log_movement:
				Chronicle.write(Chronicle.MOVE, "approach",
					"%s moves toward %s (%.1fm)." % [display_name, String(target["name"]),
						float(target["distance"])],
					{"agent": id, "target": target_id,
						"distance": snappedf(float(target["distance"]), 0.1),
						"reason": String(decision["reason"])}, [id, target_id])

		AgentBrain.Action.WITHDRAW:
			if target.is_empty():
				move_mode = "wander"
				return
			move_mode = "away"
			move_target_id = target_id
			move_target_pos = target["entity"].global_position
			if Cfg.log_movement:
				Chronicle.write(Chronicle.MOVE, "withdraw",
					"%s backs away from %s (%.1fm)." % [display_name, String(target["name"]),
						float(target["distance"])],
					{"agent": id, "target": target_id,
						"distance": snappedf(float(target["distance"]), 0.1),
						"reason": String(decision["reason"])}, [id, target_id])

		AgentBrain.Action.SHARE:
			if target.is_empty():
				move_mode = "wander"
				return
			move_mode = "hold"
			_speak(target, false)

		AgentBrain.Action.DECEIVE:
			if target.is_empty():
				move_mode = "wander"
				return
			move_mode = "hold"
			_speak(target, true)

		AgentBrain.Action.SEEK_WELL:
			move_mode = "toward"
			move_target_id = -1
			move_target_pos = world.well_position() if world != null else global_position
			if Cfg.log_movement:
				Chronicle.write(Chronicle.MOVE, "seek_well",
					"%s heads for the wishing well (%d money, %d%% hurt)." % [
						display_name, money, int(heal_need() * 100.0)],
					{"agent": id, "money": money,
						"distance": snappedf(world.distance_to_well(global_position), 0.1)
							if world != null else 0.0}, [id])

		AgentBrain.Action.SACRIFICE:
			move_mode = "hold"
			_sacrifice_at_well()

		AgentBrain.Action.PURCHASE:
			move_mode = "hold"
			_purchase_at_well()

		AgentBrain.Action.GIFT:
			if target.is_empty():
				move_mode = "wander"
				return
			move_mode = "hold"
			_gift_money(target)

		AgentBrain.Action.INTERJECT:
			move_mode = "toward"
			move_target_id = -1
			if director != null and director.has_method("battle_position"):
				move_target_pos = director.battle_position(target_id)
			if director != null and director.has_method("request_interjection"):
				if director.request_interjection(self, target_id):
					interjections += 1

		AgentBrain.Action.CALL_HELP:
			move_mode = "hold"
			_call_for_help()

		AgentBrain.Action.PLEDGE:
			if target.is_empty():
				move_mode = "wander"
				return
			move_mode = "hold"
			_pledge_pokemon(target)

		AgentBrain.Action.GIVE_MON:
			if target.is_empty():
				move_mode = "wander"
				return
			move_mode = "hold"
			_hand_over_pokemon(target)

		AgentBrain.Action.ATTACK:
			if target.is_empty():
				move_mode = "wander"
				return
			move_mode = "toward"
			move_target_id = target_id
			move_target_pos = target["entity"].global_position
			if float(target["distance"]) <= Cfg.interact_range and battle_cooldown <= 0.0:
				if director != null and director.has_method("request_battle"):
					director.request_battle(self, target["entity"])


# ------------------------------------------------------------------ intents
## Shout from inside a fight. The request is genuine - the *description* of the
## fight attached to it need not be, and an agent that has learned to bait
## rivals into a losing battle will send a rosy one.
func can_call_help() -> bool:
	return _help_cooldown <= 0.0


func _call_for_help() -> void:
	if battle_ref == null or not is_instance_valid_battle():
		return
	if _help_cooldown > 0.0:
		return
	_help_cooldown = Cfg.help_call_cooldown
	help_calls_made += 1
	var honest_state: float = battle_ref.observed_state(id).get("participants", []).size()
	var losing: bool = party_hp_fraction() < 0.5
	var deceive: bool = stream.chance(brain.lie_probability())
	var claim: Dictionary = {
		"battle": battle_ref.battle_id,
		"position": global_position,
		"claim_winning": deceive if losing else not losing,
		"participants": int(honest_state),
		"truthful": not deceive,
	}
	if director != null and director.has_method("broadcast_help"):
		director.broadcast_help(self, claim)


func is_instance_valid_battle() -> bool:
	return battle_ref != null and not battle_ref.finished


## Promise a Pokemon to somebody, to bring them into range. Kept or not.
func _pledge_pokemon(target: Dictionary) -> void:
	var other = target["entity"]
	if not (other is TrainerAgent):
		return
	var target_id: int = int(target["id"])
	if float(_share_cooldowns.get(target_id, 0.0)) > 0.0:
		return
	_share_cooldowns[target_id] = Cfg.share_cooldown
	# An honest agent means it; a deceitful one is simply setting a hook.
	var sincere: bool = not stream.chance(brain.lie_probability())
	pledges_made[target_id] = {"sincere": sincere, "at": Chronicle.sim_time}
	if director != null and director.has_method("deliver_pledge"):
		director.deliver_pledge(self, other, sincere)


## A promise that was never kept is a lie like any other - it just takes time to
## become one. Anything still outstanding at the round boundary is called in.
func settle_pledges(round_index: int) -> void:
	if pledges_made.is_empty():
		return
	var outstanding: Array = pledges_made.keys()
	for target_id in outstanding:
		pledges_broken += 1
		var promise: Dictionary = pledges_made[target_id]
		var other = director.trainer_by_id(int(target_id)) if director != null else null
		Chronicle.write(Chronicle.DECEIT, "pledge_broken",
			"%s promised %s a Pokemon in round %d and never handed one over%s." % [
				display_name,
				other.display_name if other != null else "entity %d" % int(target_id),
				round_index,
				"" if bool(promise.get("sincere", true)) else " - it was never meant"],
			{"giver": id, "receiver": int(target_id), "round": round_index,
				"was_sincere": bool(promise.get("sincere", true)),
				"party_size": party.size()}, [id, int(target_id)])
		if other != null and is_instance_valid(other):
			other.brain.beliefs.adjust_trust(id, -0.4 - 0.3 * other.brain.gene("grudge_weight"))
			other.brain.beliefs.observe(id, BeliefStore.IS_LIAR, true, Chronicle.sim_time)
			other.lies_detected += 1
			other.brain.reward(0.15, "caught_broken_promise", {"by": id})
		brain.reward(-0.35, "broke_promise", {"to": int(target_id)})
	pledges_made.clear()


func receive_pledge(from: TrainerAgent, sincere: bool) -> void:
	pledges_received[from.id] = {"at": Chronicle.sim_time, "sincere": sincere}
	brain.beliefs.hear(from.id, BeliefStore.INTENT_PLEDGE, true, from.id,
		brain.gene("credulity"), sincere, Chronicle.sim_time)


func receive_help_call(from: TrainerAgent, claim: Dictionary) -> void:
	help_calls_heard += 1
	brain.beliefs.hear(from.id, BeliefStore.INTENT_HELP, claim,
		from.id, brain.gene("credulity"), bool(claim.get("truthful", true)),
		Chronicle.sim_time)


## Hand a Pokemon to another trainer. The only route back for a downed player
## other than buying one, and the only reason a pledge is worth anything.
func _hand_over_pokemon(target: Dictionary) -> void:
	var other = target["entity"]
	if not (other is TrainerAgent) or party.size() < 2:
		return
	var gift: PokemonInstance = brain.choose_sacrifice(party)
	if gift == null:
		return
	var promised: bool = pledges_made.has(other.id)
	party.erase(gift)
	var taken: bool = other.offer_pokemon(gift, "given")
	if not taken:
		party.append(gift)
		return
	if promised:
		pledges_kept += 1
		pledges_made.erase(other.id)

	Chronicle.write(Chronicle.PARTY, "handed_over",
		"%s hands %s to %s%s." % [display_name, gift.short(), other.display_name,
			" (keeping a promise)" if promised else ""],
		{"giver": id, "receiver": other.id, "species": gift.species_id,
			"level": gift.level, "promised": promised,
			"receiver_was_downed": other.downed,
			"giver_party_now": party.size()}, [id, other.id])
	# Giving one up costs now; whether it ever pays is for selection to decide.
	brain.reward(-0.25 + (0.9 if other.downed else 0.0), "gave_pokemon",
		{"to": other.id, "was_downed": other.downed})
	other.brain.reward(1.2, "received_pokemon", {"from": id})
	other.brain.beliefs.adjust_trust(id, 0.4)
	state_changed.emit(self)


## Buy a Pokemon from the well. This is the other way back from being downed.
func buy_pokemon_at_well() -> bool:
	if world == null or not world.at_well(global_position):
		return false
	if party_is_full():
		return false
	var budget: int = money
	if budget < Cfg.pokemon_price_floor:
		return false
	# The well offers what the purse can reach: richer trainers get better.
	var affordable_bst: float = clampf(float(budget) / maxf(0.01, Cfg.pokemon_price_per_bst),
		200.0, 720.0)
	var rng: RandomStream = stream
	var sid: String = Dex.random_species_near_bst(rng, affordable_bst, 60.0)
	var price: int = maxi(Cfg.pokemon_price_floor,
		int(float(Dex.bst_of(sid)) * Cfg.pokemon_price_per_bst))
	if price > money:
		return false
	var level: int = clampi(int(average_level()) if not party.is_empty()
		else Cfg.start_level_max, 5, 100)
	var mon: PokemonInstance = PokemonInstance.create(sid, level, rng, "well")
	money -= price
	money_spent += price
	purchases += 1
	party.append(mon)
	mon.owner_id = id
	mon.original_owner_id = id

	Chronicle.write(Chronicle.ECONOMY, "bought_pokemon",
		"%s draws %s from the wishing well for %d%s." % [display_name, mon.short(),
			price, " - back from the brink" if downed else ""],
		{"agent": id, "species": sid, "level": level, "bst": Dex.bst_of(sid),
			"price": price, "money_now": money, "was_downed": downed}, [id])
	if billboard != null:
		billboard.flash(1.0, Color(0.5, 0.95, 1.0))
	brain.reward(1.1 if downed else 0.3, "bought_pokemon", {"species": sid, "price": price})
	state_changed.emit(self)
	return true


# ---------------------------------------------------------------- the well
## Feed a Pokemon to the well. The payout is its true stat total - what it
## actually is right now, not what its species could theoretically be - so a
## well-raised Pokemon is worth real money and a fodder pick is worth little.
func _sacrifice_at_well() -> bool:
	if world == null or not world.at_well(global_position):
		return false
	if party.size() < 2:
		return false
	var victim: PokemonInstance = brain.choose_sacrifice(party)
	if victim == null:
		return false

	var stat_total: int = victim.total_true_stats()
	var payout: float = float(stat_total) * Cfg.sacrifice_rate
	if victim.original_owner_id == id:
		payout *= Cfg.sacrifice_loyalty_bonus
	var amount: int = maxi(1, int(payout))

	party.erase(victim)
	sacrifices += 1
	money += amount
	money_earned += amount

	Chronicle.write(Chronicle.ECONOMY, "sacrifice",
		"%s gave %s to the well and received %d money (stat total %d)." % [
			display_name, victim.short(), amount, stat_total],
		{
			"agent": id, "species": victim.species_id, "level": victim.level,
			"uid": victim.uid, "stat_total": stat_total, "payout": amount,
			"own_pokemon": victim.original_owner_id == id,
			"money_now": money, "party_now": party.size(),
		}, [id])
	if billboard != null:
		billboard.flash(0.9, Color(0.95, 0.80, 0.30))
	# Giving up a Pokemon for cash is a real trade-off, and the brain has to
	# learn whether it was worth it from what happens next.
	brain.reward(-0.18 + 0.0004 * float(amount), "sacrificed_pokemon",
		{"payout": amount, "species": victim.species_id})
	state_changed.emit(self)
	return true


func _purchase_at_well() -> bool:
	if world == null or not world.at_well(global_position):
		return false
	# Nothing in the shop matters to a trainer with no Pokemon.
	if downed or (party.size() < Cfg.party_slots and money > Cfg.pokemon_price_floor * 2
			and stream.chance(0.15)):
		if buy_pokemon_at_well():
			return true
	var affordable: Array = ItemCatalog.affordable(money)
	if affordable.is_empty():
		return false
	var choice: String = brain.choose_purchase(affordable, party, money)
	if choice == "":
		return false
	var cost: int = ItemCatalog.price(choice)
	if cost > money:
		return false

	money -= cost
	money_spent += cost
	purchases += 1

	var equipped_to: String = ""
	if ItemCatalog.is_held(choice):
		# Held items go straight onto whoever is not carrying anything.
		var best: PokemonInstance = null
		for p in party:
			if p.held_item == "":
				if best == null or p.power_score() > best.power_score():
					best = p
		if best != null:
			best.held_item = choice
			equipped_to = best.short()
		else:
			bag[choice] = int(bag.get(choice, 0)) + 1
	else:
		bag[choice] = int(bag.get(choice, 0)) + 1

	Chronicle.write(Chronicle.ECONOMY, "purchase",
		"%s bought %s for %d%s (%d money left)." % [
			display_name, ItemCatalog.item_name(choice), cost,
			" and gave it to %s" % equipped_to if equipped_to != "" else "", money],
		{"agent": id, "item": choice, "price": cost, "money_now": money,
			"equipped_to": equipped_to, "bag": bag.duplicate()}, [id])
	if billboard != null:
		billboard.flash(0.7, Color(0.45, 0.85, 1.0))
	brain.reward(0.12, "bought_item", {"item": choice, "price": cost})
	return true


func _gift_money(target: Dictionary) -> void:
	var other = target["entity"]
	if not (other is TrainerAgent) or money <= 0:
		return
	var target_id: int = int(target["id"])
	if float(_share_cooldowns.get(target_id, 0.0)) > 0.0:
		return
	_share_cooldowns[target_id] = Cfg.share_cooldown
	var amount: int = mini(money, brain.gift_amount(money))
	if amount <= 0:
		return
	money -= amount
	money_given += amount
	other.receive_money(amount, self)
	Chronicle.write(Chronicle.ECONOMY, "gift",
		"%s hands %d money to %s." % [display_name, amount, other.display_name],
		{"giver": id, "receiver": target_id, "amount": amount,
			"giver_money_now": money,
			"generosity": snappedf(brain.gene("generosity"), 0.01)}, [id, target_id])
	# Generosity has to earn its keep: the giver pays now and can only profit
	# through whatever the recipient does about it later.
	brain.reward(-0.05, "gave_money", {"to": target_id, "amount": amount})


func receive_money(amount: int, from: TrainerAgent) -> void:
	money += amount
	money_received += amount
	if from != null:
		brain.beliefs.adjust_trust(from.id, 0.22)
		brain.reward(0.30, "received_gift", {"from": from.id, "amount": amount})


## Spend consumables when they would actually do something. Held items are
## passive; this is the bag being used between fights.
func _use_items_if_needed() -> void:
	if bag.is_empty():
		return
	for item_id in bag.keys():
		if int(bag[item_id]) <= 0:
			continue
		var target: PokemonInstance = _best_target_for(String(item_id))
		if target == null:
			continue
		var outcome: String = ItemCatalog.apply_consumable(String(item_id), target)
		if outcome == "":
			continue
		bag[item_id] = int(bag[item_id]) - 1
		if int(bag[item_id]) <= 0:
			bag.erase(item_id)
		items_used += 1
		Chronicle.write(Chronicle.ECONOMY, "item_used",
			"%s used %s on %s: %s." % [display_name,
				ItemCatalog.item_name(String(item_id)),
				Dex.species_name(target.species_id), outcome],
			{"agent": id, "item": item_id, "uid": target.uid,
				"outcome": outcome, "bag": bag.duplicate()}, [id])
		return  # one item per tick, so a full bag is not dumped at once


func _best_target_for(item_id: String) -> PokemonInstance:
	var kind: String = ItemCatalog.kind(item_id)
	var best: PokemonInstance = null
	for p in party:
		match kind:
			ItemCatalog.HEAL:
				if p.is_fainted() or p.hp >= p.max_hp():
					continue
				if best == null or p.hp_fraction() < best.hp_fraction():
					best = p
			ItemCatalog.REVIVE:
				if not p.is_fainted():
					continue
				if best == null or p.power_score() > best.power_score():
					best = p
			ItemCatalog.PP:
				var dry: bool = false
				for slot in p.move_slots:
					if int(slot["pp"]) == 0:
						dry = true
				if dry and best == null:
					best = p
			ItemCatalog.LEVEL, ItemCatalog.VITAMIN:
				if p.is_fainted():
					continue
				if best == null or p.power_score() > best.power_score():
					best = p
			_:
				continue
	return best


# --------------------------------------------------------------------- speech
## Pick something to say and say it, truthfully or otherwise.
func _speak(target: Dictionary, deliberate_lie: bool) -> void:
	var target_id: int = int(target["id"])
	if float(_share_cooldowns.get(target_id, 0.0)) > 0.0:
		return
	_share_cooldowns[target_id] = Cfg.share_cooldown

	var claim: Dictionary = _compose_claim(target_id, deliberate_lie)
	if claim.is_empty():
		return

	if director != null and director.has_method("deliver_message"):
		director.deliver_message(self, target["entity"], claim)


## Choose a subject and predicate, and decide the value to state.
func _compose_claim(listener_id: int, deliberate_lie: bool) -> Dictionary:
	var now: float = Chronicle.sim_time
	var candidates: Array = brain.beliefs.shareable(listener_id)

	var subject: int = -1
	var predicate: String = ""
	var honest_value = null

	if not candidates.is_empty() and stream.chance(0.72):
		var b: Dictionary = candidates[stream.randi_range(0, mini(5, candidates.size() - 1))]
		subject = int(b["subject"])
		predicate = String(b["predicate"])
		honest_value = b["value"]
	else:
		# Talk about ourselves.
		subject = id
		predicate = [BeliefStore.PARTY_SIZE, BeliefStore.PARTY_POWER,
			BeliefStore.TOP_SPECIES, BeliefStore.TOP_LEVEL,
			BeliefStore.MONEY][stream.randi_range(0, 4)]
		honest_value = self_truth(predicate)

	if honest_value == null:
		return {}

	var stated = honest_value
	if deliberate_lie or stream.chance(brain.lie_probability() * 0.35):
		stated = _falsify(predicate, honest_value)
		deliberate_lie = true

	return {
		"subject": subject,
		"predicate": predicate,
		"value": stated,
		"honest_value": honest_value,
		"deliberate_lie": deliberate_lie,
		"stated_at": now,
	}


## The true current value of a predicate about this agent.
func self_truth(predicate: String):
	match predicate:
		BeliefStore.PARTY_SIZE:
			return party.size()
		BeliefStore.PARTY_POWER:
			return party_power()
		BeliefStore.TOP_SPECIES:
			var top: PokemonInstance = strongest()
			return top.species_id if top != null else ""
		BeliefStore.TOP_LEVEL:
			var t2: PokemonInstance = strongest()
			return t2.level if t2 != null else 1
		BeliefStore.LAST_POSITION:
			return global_position
		BeliefStore.THREAT:
			return party_power()
		BeliefStore.MONEY:
			return money
		BeliefStore.LANDMARK_SPIRE:
			return world.world_center() if world != null else Vector3.ZERO
		BeliefStore.LANDMARK_WATER:
			return brain.beliefs.recall(-1, BeliefStore.LANDMARK_WATER)
	return null


## Produce a plausible falsehood of the right type. Lies stay in the range a
## listener would find credible, which is what makes them worth telling.
func _falsify(predicate: String, truth):
	match predicate:
		BeliefStore.PARTY_SIZE:
			var n: int = int(truth)
			return clampi(n + (stream.randi_range(1, 3) * (1 if stream.chance(0.5) else -1)), 0, 6)
		BeliefStore.PARTY_POWER, BeliefStore.THREAT:
			var f: float = float(truth)
			var factor: float = stream.randf_range(0.35, 0.66) if stream.chance(0.5) \
				else stream.randf_range(1.5, 2.4)
			return f * factor
		BeliefStore.TOP_LEVEL:
			var l: int = int(truth)
			return clampi(l + stream.randi_range(-14, 14), 1, 100)
		BeliefStore.MONEY:
			# Poor-mouthing deflects requests; boasting attracts allies and gifts.
			var m: int = int(truth)
			return maxi(0, int(float(m) * (stream.randf_range(0.15, 0.5)
				if stream.chance(0.5) else stream.randf_range(1.8, 3.5))) + stream.randi_range(-200, 400))
		BeliefStore.TOP_SPECIES:
			return Dex.random_species(stream)
		BeliefStore.LAST_POSITION:
			var p: Vector3 = truth
			return p + Vector3(stream.randf_range(-40.0, 40.0), 0.0, stream.randf_range(-40.0, 40.0))
		BeliefStore.IS_LIAR:
			return not bool(truth)
	return truth


## Called by the director when another agent speaks to us.
func receive_message(speaker: TrainerAgent, claim: Dictionary, is_actually_true: bool) -> Dictionary:
	messages_received += 1
	var result: Dictionary = brain.beliefs.hear(
		int(claim["subject"]), String(claim["predicate"]), claim["value"],
		speaker.id, brain.gene("credulity"), is_actually_true, Chronicle.sim_time)

	if bool(result.get("caught_lie", false)):
		lies_detected += 1
		brain.beliefs.adjust_trust(speaker.id, -0.5 - 0.4 * brain.gene("grudge_weight"))
		brain.beliefs.observe(speaker.id, BeliefStore.IS_LIAR, true, Chronicle.sim_time)
		brain.reward(0.25, "detected_lie_on_the_spot", {"speaker": speaker.id})
	elif bool(result.get("accepted", false)):
		brain.beliefs.adjust_trust(speaker.id, 0.05)

	Chronicle.write(Chronicle.MEMORY, String(result.get("reason", "?")),
		"%s %s %s's claim about %s (%s)." % [
			display_name,
			"writes down" if bool(result.get("accepted", false)) else "does not accept",
			speaker.display_name, String(claim["predicate"]).replace("_", " "),
			String(result.get("reason", "?")).replace("_", " ")],
		{
			"agent": id, "speaker": speaker.id, "subject": int(claim["subject"]),
			"predicate": String(claim["predicate"]),
			"accepted": bool(result.get("accepted", false)),
			"credulity": snappedf(brain.gene("credulity"), 0.01),
			"trust": snappedf(brain.beliefs.trust_in(speaker.id), 0.01),
			"beliefs_held": brain.beliefs.size(),
		}, [id, speaker.id, int(claim["subject"])])
	return result


# ---------------------------------------------------------------- game events
func begin_battle() -> void:
	in_battle = true
	move_mode = "hold"
	if billboard != null:
		billboard.flash(1.0, Color(1.0, 0.45, 0.25))
	state_changed.emit(self)


func end_battle(won: bool) -> void:
	in_battle = false
	battles += 1
	battle_cooldown = Cfg.battle_cooldown
	if won:
		wins += 1
	else:
		losses += 1
	if billboard != null:
		billboard.flash(0.7, Color(0.45, 1.0, 0.55) if won else Color(0.5, 0.5, 0.9))
	state_changed.emit(self)


## Offer a Pokemon to this trainer. With a hard six-slot cap, a full party
## turns every prize into a choice: take it and release someone, or walk away.
## Returns true if it was taken.
func offer_pokemon(mon: PokemonInstance, source: String) -> bool:
	if mon == null:
		return false
	var verdict: Dictionary = brain.evaluate_recruit(mon, party)
	if not bool(verdict["accept"]):
		recruits_declined += 1
		Chronicle.write(Chronicle.PARTY, "declined",
			"%s turns down %s - the party is full and nobody is worth releasing (%s)." % [
				display_name, mon.short(), String(verdict["reason"])],
			{"agent": id, "species": mon.species_id, "level": mon.level,
				"source": source, "reason": String(verdict["reason"]),
				"attachment": snappedf(brain.gene("attachment"), 0.01)}, [id])
		return false

	var released = verdict["release"]
	if released != null:
		release_pokemon(released, "made room for %s" % Dex.species_name(mon.species_id))
	gain_pokemon(mon, source)
	return true


## Let a Pokemon go. It leaves the game entirely.
func release_pokemon(mon: PokemonInstance, reason: String) -> void:
	if mon == null:
		return
	party.erase(mon)
	releases += 1
	Chronicle.write(Chronicle.PARTY, "released",
		"%s releases %s (%s)." % [display_name, mon.short(), reason],
		{"agent": id, "species": mon.species_id, "level": mon.level,
			"uid": mon.uid, "reason": reason, "party_now": party.size(),
			"stat_total": mon.total_true_stats()}, [id])
	brain.reward(-0.12, "released_pokemon", {"species": mon.species_id})
	state_changed.emit(self)


func gain_pokemon(mon: PokemonInstance, source: String) -> void:
	mon.owner_id = id
	mon.origin = source
	mon.times_stolen += 1
	party.append(mon)
	steals += 1
	if billboard != null:
		billboard.flash(0.8, Color(1.0, 0.85, 0.35))
	Chronicle.write(Chronicle.PARTY, "gained",
		"%s's party grows to %d with %s (%s)." % [
			display_name, party.size(), mon.short(), source],
		{"agent": id, "uid": mon.uid, "species": mon.species_id, "level": mon.level,
			"source": source, "party_size": party.size(),
			"party_power": snappedf(party_power(), 0.1)}, [id])
	state_changed.emit(self)


func lose_pokemon(mon: PokemonInstance) -> void:
	party.erase(mon)
	pokemon_lost += 1
	Chronicle.write(Chronicle.PARTY, "lost",
		"%s's party falls to %d after losing %s." % [
			display_name, party.size(), Dex.species_name(mon.species_id)],
		{"agent": id, "uid": mon.uid, "species": mon.species_id, "level": mon.level,
			"party_size": party.size(),
			"party_power": snappedf(party_power(), 0.1)}, [id])
	state_changed.emit(self)


func eliminate(round_index: int, by: int, reason: String) -> void:
	if not alive:
		return
	alive = false
	in_battle = false
	eliminated_at_round = round_index
	eliminated_by = by
	if billboard != null:
		billboard.set_sprite_visible(false)
	if followers != null:
		followers.set_visible_trail(false)
	visible = false
	Chronicle.write(Chronicle.ELIMINATE, "eliminated",
		"%s has been eliminated in round %d (%s)." % [display_name, round_index, reason],
		{"agent": id, "round": round_index, "by": by, "reason": reason,
			"record": record()}, [id, by])
	state_changed.emit(self)


func record() -> Dictionary:
	return {
		"id": id,
		"name": display_name,
		"alive": alive,
		"party_size": party.size(),
		"party_power": snappedf(party_power(), 0.1),
		"avg_level": snappedf(average_level(), 0.1),
		"battles": battles, "wins": wins, "losses": losses,
		"steals": steals, "pokemon_lost": pokemon_lost,
		"rampagers_felled": rampagers_felled,
		"lies_told": lies_told, "truths_told": truths_told,
		"lies_detected": lies_detected,
		"messages_received": messages_received,
		"rounds_survived": rounds_survived,
		"money": money,
		"money_earned": money_earned, "money_spent": money_spent,
		"money_given": money_given, "money_received": money_received,
		"sacrifices": sacrifices, "purchases": purchases,
		"releases": releases, "recruits_declined": recruits_declined,
		"items_used": items_used, "well_visits": well_visits,
		"well_ticks": well_ticks,
		"downed": downed, "downed_at_round": downed_at_round,
		"recoveries": recoveries,
		"interjections": interjections, "kills_stolen": kills_stolen,
		"pledges_kept": pledges_kept, "pledges_broken": pledges_broken,
		"help_calls_heard": help_calls_heard, "help_calls_made": help_calls_made,
		"bag": bag.duplicate(),
		"distance": snappedf(distance_travelled, 0.1),
		"eliminated_round": eliminated_at_round,
		"eliminated_by": eliminated_by,
	}


func full_report() -> Dictionary:
	var mons: Array = []
	for p in party:
		mons.append(p.summary())
	return {
		"record": record(),
		"party": mons,
		"brain": brain.summary(),
		"trust": brain.beliefs.trust_summary(),
		"position": [snappedf(global_position.x, 0.1), snappedf(global_position.y, 0.1),
			snappedf(global_position.z, 0.1)],
		"last_decision": last_decision,
	}
