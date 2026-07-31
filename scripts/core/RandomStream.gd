class_name RandomStream
extends RefCounted
## A small, fully deterministic PRNG.
##
## Godot's own RandomNumberGenerator is fine, but a run has many independent
## consumers (world gen, each agent's brain, each battle) and we want each of
## them to be reproducible in isolation - so every consumer owns a stream forked
## from the run seed. This is xorshift32 combined with a Weyl sequence, which is
## cheap, has no signed-shift hazards in GDScript, and passes well beyond what a
## game simulation needs.

const _MASK: int = 0xFFFFFFFF
const _WEYL: int = 0x9E3779B9

var _s: int = 1
var _w: int = 0
var _calls: int = 0

## Cached spare from the Box-Muller pair used by gauss().
var _spare: float = 0.0
var _has_spare: bool = false


func _init(seed_value: int = 0) -> void:
	reseed(seed_value)


func reseed(seed_value: int) -> void:
	# Mix the seed so nearby seeds produce very different streams.
	var x: int = (seed_value ^ 0x5DEECE66) & _MASK
	x = (x ^ (x >> 16)) & _MASK
	x = (x * 0x7FEB352D) & _MASK
	x = (x ^ (x >> 15)) & _MASK
	x = (x * 0x846CA68B) & _MASK
	x = (x ^ (x >> 16)) & _MASK
	_s = x if x != 0 else 0x1D872B41
	_w = (seed_value * 0x2545F491) & _MASK
	_calls = 0
	_has_spare = false


## Fork a child stream. Deterministic given this stream's state and `salt`.
func fork(salt: int = 0) -> RandomStream:
	return RandomStream.new(((next_u32() ^ (salt * 0x9E3779B1)) & _MASK))


func next_u32() -> int:
	_calls += 1
	var s: int = _s
	s = (s ^ ((s << 13) & _MASK)) & _MASK
	s = s ^ (s >> 17)
	s = (s ^ ((s << 5) & _MASK)) & _MASK
	_s = s
	_w = (_w + _WEYL) & _MASK
	return (s ^ _w) & _MASK


## Uniform float in [0, 1). Internal callers must use _unit() instead: an
## unqualified `randf()` inside this class resolves to GDScript's *global*
## randf(), which draws from the engine's own unseeded generator and would
## silently take the simulation off this stream entirely.
func _unit() -> float:
	return float(next_u32()) / 4294967296.0


func randf() -> float:
	return _unit()


## Uniform float in [a, b).
func randf_range(a: float, b: float) -> float:
	return a + (b - a) * _unit()


## Uniform int in [a, b] inclusive. Internal callers must use _int_range() for
## the same reason they must use _unit(): an unqualified `randi_range()` inside
## this class binds to GDScript's *global* builtin, which draws from the
## engine's unseeded generator. That is how shuffle() silently stopped using
## this stream at all.
func _int_range(a: int, b: int) -> int:
	if b <= a:
		return a
	return a + int(next_u32() % (b - a + 1))


func randi_range(a: int, b: int) -> int:
	return _int_range(a, b)


## True with probability `p`.
func chance(p: float) -> bool:
	return _unit() < p


## Roll an N-sided die, 1..n. Mirrors Essentials' 1..100 accuracy rolls.
func die(n: int) -> int:
	return _int_range(1, maxi(1, n))


func pick(items: Array):
	if items.is_empty():
		return null
	return items[_int_range(0, items.size() - 1)]


## Pick an index from a weight array. Returns -1 for an empty/zero-sum array.
func pick_weighted(weights: PackedFloat32Array) -> int:
	var total: float = 0.0
	for w in weights:
		total += maxf(0.0, w)
	if total <= 0.0:
		return -1 if weights.is_empty() else _int_range(0, weights.size() - 1)
	var roll: float = _unit() * total
	var acc: float = 0.0
	for i in weights.size():
		acc += maxf(0.0, weights[i])
		if roll < acc:
			return i
	return weights.size() - 1


## Softmax sample over logits with a temperature. Used for action selection.
func sample_softmax(logits: PackedFloat32Array, temperature: float = 1.0) -> int:
	if logits.is_empty():
		return -1
	var t: float = maxf(0.02, temperature)
	var top: float = logits[0]
	for v in logits:
		top = maxf(top, v)
	var weights := PackedFloat32Array()
	weights.resize(logits.size())
	for i in logits.size():
		weights[i] = exp((logits[i] - top) / t)
	return pick_weighted(weights)


func shuffle(items: Array) -> void:
	for i in range(items.size() - 1, 0, -1):
		var j: int = _int_range(0, i)
		var tmp = items[i]
		items[i] = items[j]
		items[j] = tmp


## Standard normal deviate (Box-Muller, polar form).
func gauss() -> float:
	if _has_spare:
		_has_spare = false
		return _spare
	var u: float = 0.0
	var v: float = 0.0
	var s: float = 0.0
	var guard: int = 0
	while true:
		u = _unit() * 2.0 - 1.0
		v = _unit() * 2.0 - 1.0
		s = u * u + v * v
		guard += 1
		if s > 0.0 and s < 1.0:
			break
		if guard > 32:
			return 0.0
	var mul: float = sqrt(-2.0 * log(s) / s)
	_spare = v * mul
	_has_spare = true
	return u * mul


func gauss_scaled(sigma: float) -> float:
	return gauss() * sigma


func state() -> Dictionary:
	return {"s": _s, "w": _w, "calls": _calls}
