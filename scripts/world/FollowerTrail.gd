class_name FollowerTrail
extends Node3D
## The party, walking behind its trainer.
##
## Each party member gets a billboard using the species' own sprite, strung out
## along a short history of where the trainer has been so they file after it
## rather than sitting on top of each other. The trail rebuilds itself whenever
## the party changes, which - given that Pokemon are stolen, sacrificed,
## released and plagued out of parties constantly - is often.

## World-space spacing between consecutive followers.
const SPACING: float = 1.15
## How much of the leader's path to remember, in samples.
const HISTORY: int = 96
const SAMPLE_INTERVAL: float = 0.06

var owner_id: int = -1
var followers: Array[Billboard] = []
var _species: PackedStringArray = PackedStringArray()
var _history: Array[Vector3] = []
var _sample_timer: float = 0.0
var _fainted: Array[bool] = []


func _ready() -> void:
	set_as_top_level(true)


## Rebuild if the party's composition changed. Cheap to call every tick.
func sync_party(party: Array, leader_position: Vector3) -> void:
	var ids := PackedStringArray()
	for p in party:
		ids.append(p.species_id)
	if ids != _species:
		_rebuild(party, leader_position)
		_species = ids

	# Followers dim when their Pokemon is down, so a struggling party reads at a
	# glance without opening the inspector.
	for i in mini(followers.size(), party.size()):
		var down: bool = party[i].is_fainted()
		if i >= _fainted.size():
			continue
		if _fainted[i] != down:
			_fainted[i] = down
			followers[i].set_tint(Color(0.42, 0.40, 0.48) if down else Color.WHITE)
			followers[i].set_bar_visible(not down)
		if not down:
			followers[i].set_bar(party[i].hp_fraction())


func _rebuild(party: Array, leader_position: Vector3) -> void:
	for f in followers:
		if is_instance_valid(f):
			remove_child(f)
			f.queue_free()
	followers.clear()
	_fainted.clear()

	for i in party.size():
		var mon: PokemonInstance = party[i]
		var tex: Texture2D = SpeciesSprites.texture_or_fallback(
			mon.species_id, mon.uid * 2654435761)
		var size: float = SpeciesSprites.display_scale(mon.species_id, 1.05, 0.95)
		var bb := Billboard.new()
		bb.name = "Follower_%d" % i
		add_child(bb)
		bb.setup(tex, size, size)
		bb.set_outline(Color(0.06, 0.05, 0.10), 0.9)
		bb.global_position = leader_position
		bb.set_bar(mon.hp_fraction())
		followers.append(bb)
		_fainted.append(mon.is_fainted())


func advance(delta: float, leader_position: Vector3) -> void:
	_sample_timer -= delta
	if _sample_timer <= 0.0:
		_sample_timer = SAMPLE_INTERVAL
		_history.push_front(leader_position)
		if _history.size() > HISTORY:
			_history.resize(HISTORY)

	if _history.is_empty():
		return
	# Walk back along the remembered path, dropping a follower every SPACING
	# world units. Distance-based rather than index-based, so the line does not
	# concertina when the trainer stops.
	var target_gap: float = SPACING
	var travelled: float = 0.0
	var slot: int = 0
	var previous: Vector3 = _history[0]
	for i in range(1, _history.size()):
		if slot >= followers.size():
			break
		travelled += previous.distance_to(_history[i])
		previous = _history[i]
		while slot < followers.size() and travelled >= target_gap * float(slot + 1):
			var f: Billboard = followers[slot]
			if is_instance_valid(f):
				f.global_position = f.global_position.lerp(_history[i],
					clampf(delta * 12.0, 0.0, 1.0))
			slot += 1

	# Anyone the path was too short for bunches up behind the leader.
	var tail: Vector3 = _history[_history.size() - 1]
	while slot < followers.size():
		var f2: Billboard = followers[slot]
		if is_instance_valid(f2):
			f2.global_position = f2.global_position.lerp(tail,
				clampf(delta * 8.0, 0.0, 1.0))
		slot += 1


func set_visible_trail(state: bool) -> void:
	for f in followers:
		if is_instance_valid(f):
			f.set_sprite_visible(state)


func flash_all(strength: float, color: Color) -> void:
	for f in followers:
		if is_instance_valid(f):
			f.flash(strength, color)
