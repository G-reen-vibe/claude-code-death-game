class_name PokemonInstance
extends RefCounted
## One concrete Pokemon: species, level, IVs/EVs/nature, moves with PP, current
## HP and status. Stat formulas, experience curves, level-up learnsets and
## level-driven evolution all follow mainline/Essentials behaviour.

const STAT_KEYS: PackedStringArray = ["hp", "atk", "def", "spa", "spd", "spe"]
const MAX_MOVES: int = 4

static var _next_uid: int = 1

var uid: int = 0
var species_id: String = ""
var nickname: String = ""
var level: int = 1
var exp_points: int = 0
var ivs: Dictionary = {}
var evs: Dictionary = {}
var nature_id: String = "HARDY"
var ability_id: String = ""
var gender: String = "genderless"
var shiny: bool = false
var friendship: int = 70

## Move slots: [{ "id": String, "pp": int, "max_pp": int }]
var move_slots: Array[Dictionary] = []

var stats: Dictionary = {}
var hp: int = 0
var status: String = ""          ## "", burn, poison, toxic, paralysis, sleep, freeze
var status_counter: int = 0      ## sleep turns remaining / toxic counter
## Held item id from ItemCatalog, or "" for none. Bought at the wishing well.
var held_item: String = ""

## Bookkeeping for the death game itself.
var owner_id: int = -1
var original_owner_id: int = -1
var origin: String = "starter"   ## starter | wild | stolen | plague
var battles_won: int = 0
var battles_lost: int = 0
var times_stolen: int = 0
var kos_dealt: int = 0


# --------------------------------------------------------------------- build
static func create(sid: String, lvl: int, stream: RandomStream, source: String = "starter") -> PokemonInstance:
	var p := PokemonInstance.new()
	p.uid = _next_uid
	_next_uid += 1
	p.species_id = sid if Dex.has_species(sid) else Dex.species_ids[0]
	p.level = clampi(lvl, 1, 100)
	p.origin = source
	p.nickname = Dex.species_name(p.species_id)

	for k in STAT_KEYS:
		p.ivs[k] = stream.randi_range(0, 31)
		p.evs[k] = 0
	p.nature_id = Dex.random_nature(stream)

	var sp: Dictionary = Dex.get_species(p.species_id)
	var ab: Array = sp.get("abilities", [])
	var hidden: Array = sp.get("hidden_abilities", [])
	if not hidden.is_empty() and stream.chance(0.08):
		p.ability_id = String(hidden[stream.randi_range(0, hidden.size() - 1)])
	elif not ab.is_empty():
		p.ability_id = String(ab[stream.randi_range(0, ab.size() - 1)])

	var ratio: float = float(sp.get("gender", 0.5))
	if ratio < 0.0:
		p.gender = "genderless"
	else:
		p.gender = "female" if stream.chance(ratio) else "male"
	p.shiny = stream.chance(1.0 / 512.0)

	p.exp_points = Dex.exp_for_level(String(sp.get("growth", "medium")), p.level)
	p.assign_default_moves(stream)
	p.recalculate_stats()
	p.hp = p.max_hp()
	return p


## Give the four most recently learnable level-up moves, mainline style.
func assign_default_moves(stream: RandomStream) -> void:
	move_slots.clear()
	var pool: Array[String] = Dex.learnable_by(species_id, level)
	if pool.is_empty():
		pool = ["TACKLE"] if Dex.get_move("TACKLE").size() > 0 else [Dex.moves.keys()[0]]
	# Later entries win; de-duplicate keeping the last occurrence.
	var chosen: Array[String] = []
	for i in range(pool.size() - 1, -1, -1):
		var mid: String = pool[i]
		if chosen.has(mid):
			continue
		chosen.push_front(mid)
		if chosen.size() >= MAX_MOVES:
			break
	# A pure-status moveset gets one attacking move grafted on so the AI can act.
	var has_attack: bool = false
	for mid in chosen:
		if String(Dex.get_move(mid).get("category", "Status")) != "Status":
			has_attack = true
			break
	if not has_attack:
		for i in range(pool.size() - 1, -1, -1):
			var mid: String = pool[i]
			if String(Dex.get_move(mid).get("category", "Status")) != "Status":
				if chosen.size() >= MAX_MOVES:
					chosen[MAX_MOVES - 1] = mid
				else:
					chosen.append(mid)
				break
	for mid in chosen:
		add_move_slot(mid)


func add_move_slot(mid: String) -> void:
	var m: Dictionary = Dex.get_move(mid)
	if m.is_empty():
		return
	var pp: int = int(m.get("pp", 5))
	move_slots.append({"id": mid, "pp": pp, "max_pp": pp})


func knows_move(mid: String) -> bool:
	for slot in move_slots:
		if String(slot["id"]) == mid:
			return true
	return false


# --------------------------------------------------------------------- stats
func recalculate_stats() -> void:
	var sp: Dictionary = Dex.get_species(species_id)
	var base: Dictionary = sp.get("base", {})
	var nat: Dictionary = Dex.get_nature(nature_id)
	var up = nat.get("up")
	var down = nat.get("down")

	var old_max: int = int(stats.get("hp", 0))
	for k in STAT_KEYS:
		var b: int = int(base.get(k, 50))
		var iv: int = int(ivs.get(k, 0))
		var ev: int = int(evs.get(k, 0))
		if k == "hp":
			stats[k] = int(floor(float((2 * b + iv + int(ev / 4.0)) * level) / 100.0)) + level + 10
		else:
			var raw: int = int(floor(float((2 * b + iv + int(ev / 4.0)) * level) / 100.0)) + 5
			var mod: float = 1.0
			if up != null and String(up) == k:
				mod += 0.1
			if down != null and String(down) == k:
				mod -= 0.1
			stats[k] = maxi(1, int(floor(float(raw) * mod)))
	stats["hp"] = maxi(1, int(stats["hp"]))
	# Growing keeps the HP the mon already had plus the increase, as in-game.
	if old_max > 0:
		hp = clampi(hp + (int(stats["hp"]) - old_max), 0, int(stats["hp"]))


func max_hp() -> int:
	return int(stats.get("hp", 1))


func base_stat(key: String) -> int:
	return int(stats.get(key, 1))


func hp_fraction() -> float:
	return float(hp) / maxf(1.0, float(max_hp()))


func is_fainted() -> bool:
	return hp <= 0


func types() -> Array:
	return Dex.get_species(species_id).get("types", ["NORMAL"])


func bst() -> int:
	return Dex.bst_of(species_id)


## A single scalar for "how good is this Pokemon", used by agents to appraise
## parties and by the theft logic to decide what is worth taking.
func power_score() -> float:
	var total: float = 0.0
	for k in STAT_KEYS:
		total += float(stats.get(k, 1))
	return total * (0.55 + 0.45 * hp_fraction())


## The sum of the six computed stats. This is what the wishing well pays for a
## sacrifice, so it prices a Pokemon by what it actually is right now - species,
## level, IVs, EVs and nature all folded in - rather than by base stats alone.
func total_true_stats() -> int:
	var total: int = 0
	for k in STAT_KEYS:
		total += int(stats.get(k, 0))
	return total


func display_name() -> String:
	var n: String = Dex.species_name(species_id)
	return "%s Lv%d" % [n, level]


# -------------------------------------------------------------------- damage
func take_damage(amount: int) -> int:
	var dealt: int = clampi(amount, 0, hp)
	hp -= dealt
	return dealt


func heal(amount: int) -> int:
	var before: int = hp
	hp = clampi(hp + amount, 0, max_hp())
	return hp - before


func full_restore() -> void:
	hp = max_hp()
	status = ""
	status_counter = 0
	for slot in move_slots:
		slot["pp"] = slot["max_pp"]


## Recovery happens only at a round boundary. Nothing heals mid-round, which
## is what gives shop-bought potions and revives their value.
func restore_between_rounds(fraction: float) -> void:
	if fraction >= 1.0:
		full_restore()
		return
	var target: int = maxi(1, int(float(max_hp()) * fraction))
	hp = clampi(maxi(hp, target), 0, max_hp())
	if hp > 0:
		status = ""
		status_counter = 0
	for slot in move_slots:
		slot["pp"] = mini(int(slot["max_pp"]),
			int(slot["pp"]) + maxi(1, int(float(slot["max_pp"]) * fraction)))


# ----------------------------------------------------------------- progression
## Award experience. Returns a report of everything that changed, which the
## caller writes to the Chronicle.
func gain_experience(amount: int, stream: RandomStream) -> Dictionary:
	var report: Dictionary = {
		"exp": amount, "levels": [], "moves_learned": [],
		"moves_forgotten": [], "evolved": "",
	}
	if amount <= 0 or level >= 100:
		return report
	var curve: String = String(Dex.get_species(species_id).get("growth", "medium"))
	exp_points += amount
	var cap: int = Dex.exp_for_level(curve, 100)
	exp_points = mini(exp_points, cap)

	while level < 100 and exp_points >= Dex.exp_for_level(curve, level + 1):
		level += 1
		recalculate_stats()
		report["levels"].append(level)
		for mid in Dex.learned_at(species_id, level):
			var learn: Dictionary = try_learn(mid, stream)
			if learn["learned"]:
				report["moves_learned"].append(mid)
				if learn["replaced"] != "":
					report["moves_forgotten"].append(learn["replaced"])
		var evo: String = Dex.evolution_for(species_id, level, friendship)
		if evo != "":
			var from: String = species_id
			evolve_into(evo)
			report["evolved"] = "%s>%s" % [from, evo]
	return report


## Learn a move, replacing the least useful known move if the slots are full.
func try_learn(mid: String, stream: RandomStream) -> Dictionary:
	if knows_move(mid) or Dex.get_move(mid).is_empty():
		return {"learned": false, "replaced": ""}
	if move_slots.size() < MAX_MOVES:
		add_move_slot(mid)
		return {"learned": true, "replaced": ""}

	var incoming: float = _move_value(mid)
	var worst_index: int = -1
	var worst_value: float = incoming
	for i in move_slots.size():
		var v: float = _move_value(String(move_slots[i]["id"]))
		if v < worst_value:
			worst_value = v
			worst_index = i
	if worst_index < 0:
		return {"learned": false, "replaced": ""}
	var replaced: String = String(move_slots[worst_index]["id"])
	var m: Dictionary = Dex.get_move(mid)
	var pp: int = int(m.get("pp", 5))
	move_slots[worst_index] = {"id": mid, "pp": pp, "max_pp": pp}
	return {"learned": true, "replaced": replaced}


## Rough utility of a move to this Pokemon: power with STAB, plus a flat value
## for status moves so a mon does not end up with four attacking clones.
func _move_value(mid: String) -> float:
	var m: Dictionary = Dex.get_move(mid)
	if m.is_empty():
		return 0.0
	var cat: String = String(m.get("category", "Status"))
	var power: float = float(m.get("power", 0))
	var acc: float = float(m.get("accuracy", 100))
	if acc <= 0.0:
		acc = 100.0
	if cat == "Status":
		var spec: Dictionary = Dex.get_effect(mid)
		var v: float = 42.0
		if spec["status"] != "" or spec["confuse"]:
			v = 62.0
		if not spec["stat_changes"].is_empty():
			v = 58.0
		if spec["heal_frac"] > 0.0 or spec["rest"]:
			v = 60.0
		if not spec["recognized"]:
			v = 12.0
		return v
	var stab: float = 1.2 if types().has(String(m.get("type", "NORMAL"))) else 1.0
	return power * (acc / 100.0) * stab


func evolve_into(new_species: String) -> void:
	if not Dex.has_species(new_species):
		return
	var was_default_name: bool = nickname == Dex.species_name(species_id)
	species_id = new_species
	if was_default_name:
		nickname = Dex.species_name(new_species)
	var sp: Dictionary = Dex.get_species(new_species)
	var ab: Array = sp.get("abilities", [])
	if not ab.is_empty() and not ab.has(ability_id):
		var hidden: Array = sp.get("hidden_abilities", [])
		if not hidden.has(ability_id):
			ability_id = String(ab[0])
	recalculate_stats()


# ---------------------------------------------------------------- serialising
func summary() -> Dictionary:
	var mv: Array = []
	for slot in move_slots:
		mv.append({"id": slot["id"], "pp": slot["pp"], "max": slot["max_pp"]})
	return {
		"uid": uid,
		"species": species_id,
		"name": Dex.species_name(species_id),
		"level": level,
		"hp": hp,
		"max_hp": max_hp(),
		"status": status,
		"types": types(),
		"bst": bst(),
		"ability": ability_id,
		"held_item": held_item,
		"true_stat_total": total_true_stats(),
		"nature": nature_id,
		"gender": gender,
		"shiny": shiny,
		"stats": stats.duplicate(),
		"moves": mv,
		"origin": origin,
		"owner": owner_id,
		"original_owner": original_owner_id,
		"record": {"won": battles_won, "lost": battles_lost, "kos": kos_dealt, "stolen": times_stolen},
	}


func short() -> String:
	var tag: String = ""
	if status != "":
		tag = " [%s]" % status.substr(0, 3).to_upper()
	if held_item != "":
		tag += " @%s" % ItemCatalog.item_name(held_item)
	return "%s Lv%d (%d/%d)%s" % [Dex.species_name(species_id), level, hp, max_hp(), tag]


## Can this species still evolve? Eviolite needs to know.
func can_still_evolve() -> bool:
	return not Dex.get_species(species_id).get("evolutions", []).is_empty()


func clone() -> PokemonInstance:
	var p := PokemonInstance.new()
	p.uid = uid
	p.species_id = species_id
	p.nickname = nickname
	p.level = level
	p.exp_points = exp_points
	p.ivs = ivs.duplicate()
	p.evs = evs.duplicate()
	p.nature_id = nature_id
	p.ability_id = ability_id
	p.gender = gender
	p.shiny = shiny
	p.friendship = friendship
	p.move_slots = []
	for slot in move_slots:
		p.move_slots.append(slot.duplicate())
	p.stats = stats.duplicate()
	p.hp = hp
	p.status = status
	p.status_counter = status_counter
	p.held_item = held_item
	p.owner_id = owner_id
	p.original_owner_id = original_owner_id
	p.origin = origin
	return p
