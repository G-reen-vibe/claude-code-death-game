extends Node
## Chronicle (autoload)
##
## The record of the death game. Every discrete thing that happens - a spawn, a
## sensed neighbour, a belief written, a lie told, a lie caught, every battle
## turn, every point of damage, every level-up, every theft, every elimination,
## every neural weight update - lands here.
##
## Storage is a flat Array of Dictionaries plus per-category indices, capped by
## Cfg.log_capacity. When capacity is exceeded the oldest entries are dropped in
## blocks, and `dropped` records how many were lost so the UI can say so rather
## than silently lying about completeness. If Cfg.log_to_disk is on, entries are
## also streamed as JSON Lines to user://logs/<run_id>.jsonl, which is never
## truncated - the file is the authoritative record, memory is the fast index.

# ---------------------------------------------------------------- categories
const WORLD := "WORLD"          ## arena generation, run start/end
const ROUND := "ROUND"          ## round transitions, grace period, plague
const SPAWN := "SPAWN"          ## trainers and rampagers entering the arena
const PARTY := "PARTY"          ## party composition changes
const MOVE := "MOVE"            ## spatial intents: approach / withdraw / wander
const SENSE := "SENSE"          ## perception: gained/lost contact, approach detection
const MEMORY := "MEMORY"        ## a belief was written, revised or decayed
const SHARE := "SHARE"          ## information exchanged between agents
const DECEIT := "DECEIT"        ## a lie was told, or a lie was caught
const TRUST := "TRUST"          ## reputation adjustments
const BATTLE := "BATTLE"        ## battle start / end / forfeits
const TURN := "TURN"            ## individual battle turns and move usage
const DAMAGE := "DAMAGE"        ## hp deltas, crits, effectiveness
const STATUS := "STATUS"        ## status conditions, stat stages, weather
const FAINT := "FAINT"          ## a Pokemon fainted
const GROWTH := "GROWTH"        ## exp, level-ups, moves learned, evolutions
const STEAL := "STEAL"          ## the victor takes a Pokemon
const ELIMINATE := "ELIMINATE"  ## a trainer left the game
const WILD := "WILD"            ## rampager behaviour
const PLAGUE := "PLAGUE"        ## round-ten tribulation
const ECONOMY := "ECONOMY"      ## the wishing well: sacrifices, purchases, gifts
const LINEAGE := "LINEAGE"      ## generations, breeding, fitness, champions
const BRAIN := "BRAIN"          ## neural updates, gene drift, reward signals
const OUTCOME := "OUTCOME"      ## survivals, victories, final standings

const ALL_CATEGORIES: PackedStringArray = [
	WORLD, ROUND, SPAWN, PARTY, MOVE, SENSE, MEMORY, SHARE, DECEIT, TRUST,
	BATTLE, TURN, DAMAGE, STATUS, FAINT, GROWTH, STEAL, ELIMINATE, WILD,
	PLAGUE, ECONOMY, LINEAGE, BRAIN, OUTCOME,
]

## Categories worth surfacing in the always-on headline feed.
const HEADLINE_CATEGORIES: PackedStringArray = [
	WORLD, ROUND, BATTLE, STEAL, ELIMINATE, PLAGUE, OUTCOME, DECEIT, LINEAGE,
]

# ------------------------------------------------------------------- state
var entries: Array[Dictionary] = []
var headlines: Array[Dictionary] = []
var counts: Dictionary = {}
var dropped: int = 0
var total_written: int = 0

var tick: int = 0
var sim_time: float = 0.0
var current_round: int = 0
var phase: String = "boot"

var _file: FileAccess = null
var _file_path: String = ""
var _muted: Dictionary = {}
var _next_id: int = 1


func _ready() -> void:
	for c in ALL_CATEGORIES:
		counts[c] = 0


## Called once by the director when a run actually begins.
func begin_run() -> void:
	entries.clear()
	headlines.clear()
	dropped = 0
	total_written = 0
	tick = 0
	sim_time = 0.0
	current_round = 0
	phase = "init"
	_next_id = 1
	for c in ALL_CATEGORIES:
		counts[c] = 0
	_open_file()
	write(WORLD, "run_begin", "Run %s begins." % Cfg.run_id, Cfg.as_dict())
	for c in _muted.keys():
		write(WORLD, "muted", "Category %s is muted for this run." % c, {"category": c})


func _open_file() -> void:
	_close_file()
	if not Cfg.log_to_disk:
		return
	DirAccess.make_dir_recursive_absolute("user://logs")
	_file_path = "user://logs/%s.jsonl" % Cfg.run_id
	_prune_old_logs()
	_file = FileAccess.open(_file_path, FileAccess.WRITE)
	if _file == null:
		push_warning("Chronicle: could not open %s (%s)" % [_file_path, FileAccess.get_open_error()])


## Training runs forever, so old per-generation chronicles are rotated out.
## Only the most recent Cfg.keep_generation_logs files survive; the compact
## lineage record in user://lineage/ is the permanent history.
func _prune_old_logs() -> void:
	if Cfg.keep_generation_logs <= 0:
		return
	var dir := DirAccess.open("user://logs")
	if dir == null:
		return
	var files: Array[String] = []
	for f in dir.get_files():
		if f.ends_with(".jsonl"):
			files.append(f)
	if files.size() <= Cfg.keep_generation_logs:
		return
	files.sort()
	for i in range(files.size() - Cfg.keep_generation_logs):
		dir.remove(files[i])


func _close_file() -> void:
	if _file != null:
		_file.flush()
		_file.close()
		_file = null


func _exit_tree() -> void:
	_close_file()


func advance(delta: float) -> void:
	tick += 1
	sim_time += delta


## Suppress a category entirely (used for the very high-volume ones).
func set_muted(category: String, muted: bool) -> void:
	if muted:
		_muted[category] = true
	else:
		_muted.erase(category)


func is_muted(category: String) -> bool:
	return _muted.has(category)


# --------------------------------------------------------------------- write
## The single entry point. `actors` is a list of entity ids the event concerns,
## which is what the inspector uses to reconstruct one agent's personal history.
func write(category: String, kind: String, text: String, data: Dictionary = {},
		actors: Array = []) -> int:
	if _muted.has(category):
		return -1
	var id: int = _next_id
	_next_id += 1
	var e: Dictionary = {
		"id": id,
		"tick": tick,
		"t": snappedf(sim_time, 0.001),
		"round": current_round,
		"phase": phase,
		"cat": category,
		"kind": kind,
		"text": text,
		"actors": actors,
		"data": data,
	}
	entries.append(e)
	total_written += 1
	counts[category] = int(counts.get(category, 0)) + 1

	if HEADLINE_CATEGORIES.has(category):
		headlines.append(e)
		if headlines.size() > 4096:
			headlines = headlines.slice(2048)

	if _file != null:
		_file.store_line(JSON.stringify(e))

	if entries.size() > Cfg.log_capacity:
		var cut: int = maxi(1, Cfg.log_capacity / 8)
		entries = entries.slice(cut)
		dropped += cut
	return id


# --------------------------------------------------------------------- query
## Entries appended after `last_id`, newest last. The log panel polls this.
func since(last_id: int, limit: int = 256) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for i in range(entries.size() - 1, -1, -1):
		var e: Dictionary = entries[i]
		if int(e["id"]) <= last_id:
			break
		out.push_front(e)
		if out.size() >= limit:
			break
	return out


func last_id() -> int:
	if entries.is_empty():
		return 0
	return int(entries[entries.size() - 1]["id"])


## Filtered scan from the newest entry backwards.
func query(categories: PackedStringArray = PackedStringArray(), actor: int = -1,
		text_filter: String = "", limit: int = 400) -> Array[Dictionary]:
	var needle: String = text_filter.to_lower()
	var out: Array[Dictionary] = []
	for i in range(entries.size() - 1, -1, -1):
		var e: Dictionary = entries[i]
		if not categories.is_empty() and not categories.has(e["cat"]):
			continue
		if actor >= 0 and not (e["actors"] as Array).has(actor):
			continue
		if not needle.is_empty() and not String(e["text"]).to_lower().contains(needle):
			continue
		out.push_front(e)
		if out.size() >= limit:
			break
	return out


## Everything that ever mentioned this entity, oldest first.
func history_of(entity_id: int, limit: int = 500) -> Array[Dictionary]:
	return query(PackedStringArray(), entity_id, "", limit)


func summary() -> Dictionary:
	var d: Dictionary = {
		"run": Cfg.run_id,
		"tick": tick,
		"sim_time": snappedf(sim_time, 0.01),
		"round": current_round,
		"phase": phase,
		"total_events": total_written,
		"in_memory": entries.size(),
		"dropped": dropped,
		"file": _file_path,
	}
	d["by_category"] = counts.duplicate()
	return d


## Flush and write a machine-readable footer. Safe to call more than once.
func seal(final_report: Dictionary) -> void:
	write(OUTCOME, "run_end", "Run %s sealed." % Cfg.run_id, final_report)
	if _file != null:
		_file.flush()
	var path: String = "user://logs/%s_summary.json" % Cfg.run_id
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f != null:
		var payload: Dictionary = summary()
		payload["report"] = final_report
		f.store_string(JSON.stringify(payload, "  "))
		f.close()


func log_file_path() -> String:
	return _file_path
