class_name WildAgent
extends Node3D
## A Rampaging Wild Pokemon.
##
## No belief store, no negotiation, no network: a rampager senses everything in
## a wide radius and charges the nearest living thing, which is exactly the
## pressure the round structure needs. Defeating one adds it to the victor's
## party; losing to one costs a Pokemon outright.
##
## Round-ten plague spawns are the same class, flagged `from_plague`, and carry
## the identity of the trainer they turned on.

signal state_changed(agent: WildAgent)

var id: int = -1
var display_name: String = "Rampager"
var mon: PokemonInstance
var world: VoxelWorld
var director: Node
var stream: RandomStream

var alive: bool = true
var in_battle: bool = false
var spawned_round: int = 0
var from_plague: bool = false
var former_owner: int = -1
var kills: int = 0
var battles: int = 0

var billboard: Billboard
var _target: Node3D = null
var _target_id: int = -1
var battle_cooldown: float = 0.0
var _wander_dir: Vector3 = Vector3.FORWARD
var _wander_timer: float = 0.0


func setup(agent_id: int, pokemon: PokemonInstance, voxel_world: VoxelWorld,
		game_director: Node, rng: RandomStream, round_index: int) -> void:
	id = agent_id
	mon = pokemon
	mon.owner_id = agent_id
	world = voxel_world
	director = game_director
	stream = rng
	spawned_round = round_index
	display_name = "Rampaging %s" % Dex.species_name(mon.species_id)

	billboard = Billboard.new()
	billboard.name = "Billboard"
	# The species' own artwork, sized by how much of a problem it is.
	var size: float = SpeciesSprites.display_scale(mon.species_id, 2.1, 1.7)
	billboard.setup(SpeciesSprites.texture_or_fallback(mon.species_id, agent_id * 40503 + 7),
		size, size)
	billboard.set_outline(Color(0.45, 0.05, 0.06), 1.4)
	billboard.set_tint(Color(1.08, 0.92, 0.90))
	add_child(billboard)
	billboard.set_bar(1.0)
	_wander_dir = Vector3(rng.randf_range(-1.0, 1.0), 0.0, rng.randf_range(-1.0, 1.0)).normalized()


## Plague beasts come for the trainer they were taken from.
func set_initial_target(node: Node3D) -> void:
	_target = node
	_target_id = int(node.id) if node != null and "id" in node else -1


## A rampager moves at a speed derived from its actual Speed stat, so a
## Ninjask genuinely runs a party down and a Snorlax genuinely can be outpaced.
## Knowing which is which - and that it is knowable at all - is information
## worth trading.
func overworld_speed() -> float:
	if mon == null:
		return Cfg.wild_move_speed
	return clampf(Cfg.wild_speed_base + Cfg.wild_speed_per_stat * float(mon.base_stat("spe")),
		2.2, 16.0)


func mark_plague(previous_owner: int) -> void:
	from_plague = true
	former_owner = previous_owner
	display_name = "Plagued %s" % Dex.species_name(mon.species_id)
	if billboard != null:
		billboard.set_outline(Color(0.30, 0.02, 0.34), 1.6)
		billboard.set_tint(Color(1.10, 0.80, 1.05))


# ------------------------------------------------------------------- queries
func alive_party() -> Array:
	return [] if mon == null or mon.is_fainted() else [mon]


func party_size() -> int:
	return 0 if mon == null or mon.is_fainted() else 1


func party_hp_fraction() -> float:
	return 0.0 if mon == null else mon.hp_fraction()


func party_power() -> float:
	return 0.0 if mon == null else mon.power_score()


func average_level() -> float:
	return 1.0 if mon == null else float(mon.level)


func strongest() -> PokemonInstance:
	return mon


func is_available() -> bool:
	return alive and not in_battle and mon != null and not mon.is_fainted()


## Move if we can, and if the direct line is blocked by a step too tall, slide
## along it instead of pressing into it forever.
func _try_step(from: Vector3, dir: Vector3, speed: float, delta: float) -> Vector3:
	var options: Array = [dir,
		dir.rotated(Vector3.UP, PI * 0.33), dir.rotated(Vector3.UP, -PI * 0.33),
		dir.rotated(Vector3.UP, PI * 0.6), dir.rotated(Vector3.UP, -PI * 0.6)]
	for candidate in options:
		var next: Vector3 = world.clamp_to_arena(from + candidate.normalized() * speed * delta)
		if world.ground_height(next.x, next.z) - from.y <= 1.6:
			return next
	return from


# ------------------------------------------------------------------ behaviour
## Advanced by GameDirector on the fixed simulation clock.
func advance(delta: float) -> void:
	if not alive or in_battle or world == null:
		return
	battle_cooldown = maxf(0.0, battle_cooldown - delta)

	var dir := Vector3.ZERO
	if _target != null and is_instance_valid(_target):
		dir = _target.global_position - global_position
		dir.y = 0.0
	else:
		_wander_timer -= delta
		if _wander_timer <= 0.0:
			_wander_timer = stream.randf_range(1.2, 3.0)
			_wander_dir = _wander_dir.rotated(Vector3.UP, stream.randf_range(-1.6, 1.6)).normalized()
		dir = _wander_dir
		# With nothing to chase, a rampager drifts toward the well - which is
		# exactly where the trainers have to go to spend anything.
		if Cfg.wild_well_attraction > 0.0:
			var to_well: Vector3 = world.well_position() - global_position
			to_well.y = 0.0
			if to_well.length() > 4.0:
				dir = (dir + to_well.normalized() * Cfg.wild_well_attraction).normalized()

	if dir.length_squared() > 0.0001:
		dir = dir.normalized()
		var speed: float = overworld_speed()
		if world.is_water_at(global_position.x, global_position.z):
			speed *= 0.6
		var next: Vector3 = _try_step(global_position, dir, speed, delta)
		if next.is_equal_approx(global_position):
			_wander_dir = _wander_dir.rotated(Vector3.UP, PI * 0.6)
		global_position = next

	global_position.y = lerpf(global_position.y,
		world.ground_height(global_position.x, global_position.z), clampf(delta * 9.0, 0.0, 1.0))
	if billboard != null:
		billboard.set_bar(party_hp_fraction())


## Called by the director on the shared decision cadence.
## Called by the director on the shared decision cadence.
## Called by the director on the shared decision cadence.
func decision_tick(neighbours: Array, _round_info: Dictionary, delta: float) -> void:
	if not alive or in_battle:
		return
	
	# Filter out other wild agents (rampagers) - we only want to attack trainers/players
	var filtered_neighbours: Array = []
	for n in neighbours:
		# Skip if this neighbour is a rampager (wild Pokemon)
		if n.get("kind") == "rampager" or int(n.get("hp")<1):
			continue
		filtered_neighbours.append(n)
	
	# If no valid targets after filtering, just wander
	if filtered_neighbours.is_empty():
		if _target != null:
			Chronicle.write(Chronicle.WILD, "lost_target",
				"%s lost its quarry." % display_name, {"agent": id}, [id])
		_target = null
		_target_id = -1
		return
	
	var best: Dictionary = {}
	var best_dist: float = 1e9
	for n in filtered_neighbours:
		var d: float = float(n["distance"])
		if d < best_dist:
			best_dist = d
			best = n
	
	if best.is_empty():
		if _target != null:
			Chronicle.write(Chronicle.WILD, "lost_target",
				"%s lost its quarry." % display_name, {"agent": id}, [id])
		_target = null
		_target_id = -1
		return

	var tid: int = int(best["id"])
	if tid != _target_id:
		_target_id = tid
		_target = best["entity"]
		Chronicle.write(Chronicle.WILD, "acquire",
			"%s locks onto %s at %.1fm." % [display_name, String(best["name"]), best_dist],
			{"agent": id, "target": tid, "distance": snappedf(best_dist, 0.1)}, [id, tid])
	else:
		_target = best["entity"]

	if best_dist <= Cfg.interact_range and battle_cooldown <= 0.0:
		if director != null and director.has_method("request_battle"):
			director.request_battle(self, best["entity"])

func begin_battle() -> void:
	in_battle = true
	if billboard != null:
		billboard.flash(1.0, Color(1.0, 0.25, 0.2))
	state_changed.emit(self)


func end_battle(won: bool) -> void:
	in_battle = false
	battles += 1
	battle_cooldown = Cfg.battle_cooldown * 0.6
	if won:
		kills += 1
	state_changed.emit(self)


func eliminate(round_index: int, by: int, reason: String) -> void:
	if not alive:
		return
	alive = false
	in_battle = false
	if billboard != null:
		billboard.set_sprite_visible(false)
	visible = false
	Chronicle.write(Chronicle.WILD, "felled",
		"%s was put down in round %d (%s)." % [display_name, round_index, reason],
		{"agent": id, "round": round_index, "by": by, "reason": reason,
			"species": mon.species_id if mon != null else "",
			"bst": mon.bst() if mon != null else 0}, [id, by])
	state_changed.emit(self)


func record() -> Dictionary:
	return {
		"id": id,
		"name": display_name,
		"alive": alive,
		"species": mon.species_id if mon != null else "",
		"level": mon.level if mon != null else 0,
		"bst": mon.bst() if mon != null else 0,
		"spawned_round": spawned_round,
		"from_plague": from_plague,
		"former_owner": former_owner,
		"battles": battles,
		"kills": kills,
		"speed_stat": mon.base_stat("spe") if mon != null else 0,
		"overworld_speed": snappedf(overworld_speed(), 0.01),
	}


func full_report() -> Dictionary:
	return {
		"record": record(),
		"party": [mon.summary()] if mon != null else [],
		"position": [snappedf(global_position.x, 0.1), snappedf(global_position.y, 0.1),
			snappedf(global_position.z, 0.1)],
	}
