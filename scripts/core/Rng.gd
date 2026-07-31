extends Node
## Rng (autoload)
##
## Owns the run's root random stream and hands out named child streams so that
## world generation, each agent brain and each battle advance independently.
## Two runs with the same Cfg.seed_value produce byte-identical chronicles.

var root: RandomStream
var _named: Dictionary = {}
var _fork_counter: int = 0


func _ready() -> void:
	reset(Cfg.seed_value)


func reset(seed_value: int) -> void:
	Cfg.seed_value = seed_value
	Cfg.run_id = "run_%d" % seed_value
	root = RandomStream.new(seed_value)
	_named.clear()
	_fork_counter = 0


## A stable stream for a subsystem, e.g. named("worldgen") or named("agent:37").
## Calling it twice with the same name returns the same stream object.
func named(key: String) -> RandomStream:
	if _named.has(key):
		return _named[key]
	var stream := RandomStream.new(Cfg.seed_value ^ _hash_string(key))
	_named[key] = stream
	return stream


## A fresh stream that is deterministic in call order (battles, spawn rolls).
func fork(tag: String = "") -> RandomStream:
	_fork_counter += 1
	return RandomStream.new(Cfg.seed_value ^ (_fork_counter * 0x27D4EB2F) ^ _hash_string(tag))


func _hash_string(s: String) -> int:
	var h: int = 0x811C9DC5
	for i in s.length():
		h = (h ^ s.unicode_at(i)) & 0xFFFFFFFF
		h = (h * 0x01000193) & 0xFFFFFFFF
	return h


# ------------------------------------------------------------- convenience
func randf() -> float:
	return root.randf()


func randf_range(a: float, b: float) -> float:
	return root.randf_range(a, b)


func randi_range(a: int, b: int) -> int:
	return root.randi_range(a, b)


func chance(p: float) -> bool:
	return root.chance(p)


func pick(items: Array):
	return root.pick(items)
