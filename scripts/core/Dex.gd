extends Node
## Dex (autoload)
##
## Loads the baked dataset in res://data (see tools/bake_data.py) and provides
## every lookup the simulation needs: species, moves, abilities, natures, the
## type chart, experience curves, and compiled move-effect specs.

const DATA_DIR := "res://data"

var species: Dictionary = {}
var moves: Dictionary = {}
var abilities: Dictionary = {}
var natures: Dictionary = {}
var type_data: Dictionary = {}
var chart: Dictionary = {}
var growth: Dictionary = {}
var manifest: Dictionary = {}

var species_ids: Array[String] = []
var nature_ids: Array[String] = []
var type_ids: Array[String] = []

## [bst, species_id] pairs sorted ascending, for banded random draws.
var _bst_index: Array = []
var _effects: Dictionary = {}
var _coverage: Dictionary = {}

var loaded: bool = false


func _ready() -> void:
	load_all()


func load_all() -> void:
	if loaded:
		return
	type_data = _read("types.json")
	moves = _read("moves.json")
	abilities = _read("abilities.json")
	species = _read("species.json")
	natures = _read("natures.json")
	growth = _read("growth.json")
	manifest = _read("manifest.json")

	chart = type_data.get("chart", {})
	for t in type_data.get("order", []):
		type_ids.append(String(t))
	for k in species.keys():
		species_ids.append(String(k))
	species_ids.sort()
	for k in natures.keys():
		nature_ids.append(String(k))
	nature_ids.sort()

	_bst_index.clear()
	for sid in species_ids:
		_bst_index.append([int(species[sid]["bst"]), sid])
	_bst_index.sort_custom(func(a, b): return a[0] < b[0])

	_compile_effects()
	loaded = true

	Chronicle.write(Chronicle.WORLD, "dex_loaded",
		"Dex loaded: %d species, %d moves, %d abilities, %d types, %d natures." % [
			species_ids.size(), moves.size(), abilities.size(),
			type_ids.size(), nature_ids.size()],
		{"coverage": _coverage, "manifest": manifest})


func _read(name: String) -> Dictionary:
	var path: String = "%s/%s" % [DATA_DIR, name]
	if not FileAccess.file_exists(path):
		push_error("Dex: missing %s - run `python3 tools/bake_data.py`." % path)
		return {}
	var text: String = FileAccess.get_file_as_string(path)
	var parsed = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		push_error("Dex: %s is not a JSON object." % path)
		return {}
	return parsed


func _compile_effects() -> void:
	var recognized: int = 0
	var trivial: int = 0
	for mid in moves.keys():
		var m: Dictionary = moves[mid]
		var spec: Dictionary = MoveEffects.compile(m)
		_effects[mid] = spec
		if String(m.get("func", "None")) == "None":
			trivial += 1
		elif spec["recognized"]:
			recognized += 1
	var total: int = moves.size()
	var covered: int = recognized + trivial
	_coverage = {
		"total_moves": total,
		"no_special_effect": trivial,
		"effect_implemented": recognized,
		"covered": covered,
		"fallback_to_plain_damage": total - covered,
		"percent": snappedf(100.0 * float(covered) / maxf(1.0, float(total)), 0.1),
	}


func effect_coverage() -> Dictionary:
	return _coverage.duplicate()


# ------------------------------------------------------------------ lookups
func get_species(sid: String) -> Dictionary:
	return species.get(sid, {})


func has_species(sid: String) -> bool:
	return species.has(sid)


func get_move(mid: String) -> Dictionary:
	return moves.get(mid, {})


func get_effect(mid: String) -> Dictionary:
	return _effects.get(mid, MoveEffects.blank())


func get_ability(aid: String) -> Dictionary:
	return abilities.get(aid, {"id": aid, "name": aid.capitalize(), "desc": ""})


func get_nature(nid: String) -> Dictionary:
	return natures.get(nid, {"id": nid, "name": nid.capitalize(), "up": null, "down": null})


func species_name(sid: String) -> String:
	var s: Dictionary = species.get(sid, {})
	return String(s.get("name", sid.capitalize()))


func move_name(mid: String) -> String:
	var m: Dictionary = moves.get(mid, {})
	return String(m.get("name", mid.capitalize()))


func ability_name(aid: String) -> String:
	return String(get_ability(aid).get("name", aid))


# --------------------------------------------------------------- type chart
## Multiplier for `atk_type` against a defender with `def_types`.
func type_multiplier(atk_type: String, def_types: Array) -> float:
	var row: Dictionary = chart.get(atk_type, {})
	if row.is_empty():
		return 1.0
	var mult: float = 1.0
	for dt in def_types:
		mult *= float(row.get(String(dt), 1.0))
	return mult


func type_color(tid: String) -> Color:
	match tid:
		"NORMAL": return Color(0.66, 0.65, 0.55)
		"FIGHTING": return Color(0.76, 0.18, 0.16)
		"FLYING": return Color(0.66, 0.56, 0.95)
		"POISON": return Color(0.64, 0.24, 0.63)
		"GROUND": return Color(0.88, 0.75, 0.41)
		"ROCK": return Color(0.71, 0.63, 0.21)
		"BUG": return Color(0.65, 0.73, 0.10)
		"GHOST": return Color(0.44, 0.34, 0.59)
		"STEEL": return Color(0.72, 0.72, 0.81)
		"FIRE": return Color(0.94, 0.50, 0.19)
		"WATER": return Color(0.39, 0.56, 0.94)
		"GRASS": return Color(0.48, 0.78, 0.30)
		"ELECTRIC": return Color(0.97, 0.82, 0.17)
		"PSYCHIC": return Color(0.98, 0.34, 0.53)
		"ICE": return Color(0.59, 0.85, 0.84)
		"DRAGON": return Color(0.44, 0.21, 0.99)
		"DARK": return Color(0.44, 0.34, 0.28)
		"FAIRY": return Color(0.93, 0.60, 0.67)
	return Color(0.7, 0.7, 0.7)


# ------------------------------------------------------------------- growth
func exp_for_level(curve: String, level: int) -> int:
	var table: Array = growth.get(curve, growth.get("medium", []))
	if table.is_empty():
		return level * level * level
	return int(table[clampi(level, 1, 100)])


func level_for_exp(curve: String, exp_points: int) -> int:
	var table: Array = growth.get(curve, growth.get("medium", []))
	if table.is_empty():
		return 1
	var lvl: int = 1
	for l in range(1, 101):
		if int(table[l]) <= exp_points:
			lvl = l
		else:
			break
	return lvl


# ------------------------------------------------------------------ picking
## Species ids whose BST falls inside [lo, hi].
func species_in_bst_band(lo: float, hi: float) -> Array[String]:
	var out: Array[String] = []
	for pair in _bst_index:
		var bst: int = pair[0]
		if bst < lo:
			continue
		if bst > hi:
			break
		out.append(pair[1])
	return out


## Random species near a BST target, widening the band until something matches.
func random_species_near_bst(stream: RandomStream, target: float, tolerance: float = 45.0) -> String:
	var band: float = tolerance
	for attempt in 6:
		var pool: Array[String] = species_in_bst_band(target - band, target + band)
		if not pool.is_empty():
			return pool[stream.randi_range(0, pool.size() - 1)]
		band *= 1.9
	return species_ids[stream.randi_range(0, species_ids.size() - 1)]


func random_species(stream: RandomStream) -> String:
	return species_ids[stream.randi_range(0, species_ids.size() - 1)]


func random_nature(stream: RandomStream) -> String:
	return nature_ids[stream.randi_range(0, nature_ids.size() - 1)]


# ----------------------------------------------------------------- learnsets
## Every move learnable by level-up at or below `level`, in learn order.
func learnable_by(sid: String, level: int) -> Array[String]:
	var out: Array[String] = []
	var s: Dictionary = species.get(sid, {})
	for entry in s.get("learnset", []):
		if int(entry[0]) <= level:
			out.append(String(entry[1]))
	return out


## Moves learned exactly at `level`.
func learned_at(sid: String, level: int) -> Array[String]:
	var out: Array[String] = []
	var s: Dictionary = species.get(sid, {})
	for entry in s.get("learnset", []):
		if int(entry[0]) == level:
			out.append(String(entry[1]))
	return out


## The evolution a species at `level` should undergo, or "" for none.
## Only level-driven methods are honoured; the arena has no items or trades.
func evolution_for(sid: String, level: int, friendship: int = 70) -> String:
	var s: Dictionary = species.get(sid, {})
	for evo in s.get("evolutions", []):
		var target: String = String(evo[0])
		var method: String = String(evo[1])
		var param: String = String(evo[2])
		if not species.has(target):
			continue
		match method:
			"Level":
				if level >= param.to_int():
					return target
			"LevelMale", "LevelFemale", "LevelDay", "LevelNight", "LevelRain":
				if level >= param.to_int():
					return target
			"Happiness", "HappinessDay", "HappinessNight":
				if friendship >= 160 and level >= 20:
					return target
			"LevelDarkInParty", "LevelUpholdingRelic":
				if level >= param.to_int():
					return target
	return ""


func bst_of(sid: String) -> int:
	return int(species.get(sid, {}).get("bst", 0))
