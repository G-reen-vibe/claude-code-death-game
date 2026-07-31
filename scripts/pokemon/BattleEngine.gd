class_name BattleEngine
extends RefCounted
## A live, deterministic, multi-participant battle in the Essentials mould.
##
## Battles are not instant. One is created when two entities engage, it then
## takes a turn every Cfg.battle_turn_seconds of simulation time, and it sits in
## the world at a position where anyone nearby can see it happening. **Any
## entity in range may interject**, joining as a third, fourth or fifth
## participant and attacking whichever target it likes.
##
## The fight ends when one of the two *original* participants can no longer
## battle. The spoils go to whoever landed the final knockout - which may well
## be an interjector who waited for the two openers to wear each other down.
## That is the whole point: it makes arriving late a strategy the network can
## discover, and it makes announcing "I am winning, come help me" a lie worth
## telling.
##
## Implemented: full stat pipeline (IV/EV/nature/stages/status/ability/weather),
## gen-5+ damage formula, criticals, accuracy and evasion, STAB, the complete
## type chart, priority and speed ordering, switching with AI, all six major
## statuses plus confusion/flinch/binding/leech-seed/substitute/protect, weather
## with residual damage, screens, entry hazards, multi-hit, recoil, drain,
## charge and recharge moves, locking moves, OHKO and fixed damage, Counter,
## Pain Split, Endeavor, Belly Drum, self-destruct, experience, level-ups,
## move learning and level-driven evolution mid-battle.
##
## A meaningful subset of abilities is modelled (see _ABILITY notes inline);
## unmodelled abilities are inert rather than wrong. Items are not modelled at
## all - nothing in the arena grants them.

const STAGE_KEYS: PackedStringArray = ["atk", "def", "spa", "spd", "spe", "acc", "eva"]
const CRIT_CHANCE: Array = [0.0417, 0.125, 0.5, 1.0]

## Weather-immune types for residual damage.
const SANDSTORM_IMMUNE: PackedStringArray = ["ROCK", "GROUND", "STEEL"]
const HAIL_IMMUNE: PackedStringArray = ["ICE"]


class Combatant extends RefCounted:
	var label: String = "?"
	var entity_id: int = -1
	var is_wild: bool = false
	var party: Array = []
	var active: int = 0
	var stages: Dictionary = {}
	var vol: Dictionary = {}
	var cond: Dictionary = {}
	var policy: Dictionary = {}
	## uids that were on the field and therefore share experience.
	var participants: Dictionary = {}
	var last_damage_taken: int = 0
	var last_damage_category: String = ""
	var acted_this_turn: bool = false

	## One of the two who started this fight. The battle ends when one of them
	## can no longer battle; everybody else is an interjector.
	var is_original: bool = false
	var joined_turn: int = 0
	var defeated: bool = false
	var entity = null
	## Running tally, used to decide the spoils and to reward interjectors.
	var kos_dealt: int = 0
	var damage_dealt: int = 0
	var damage_taken: int = 0
	## Who this participant last chose to hit, and who last hit them.
	var last_attacker: int = -1

	func alive() -> Array:
		var out: Array = []
		for p in party:
			if not p.is_fainted():
				out.append(p)
		return out

	func has_usable() -> bool:
		for p in party:
			if not p.is_fainted():
				return true
		return false

	func mon() -> PokemonInstance:
		if active < 0 or active >= party.size():
			return null
		return party[active]

	## Rough "how dangerous is this participant right now", used for targeting.
	func threat_rating() -> float:
		var total: float = 0.0
		for p in party:
			if not p.is_fainted():
				total += p.power_score()
		return maxf(1.0, total)

	func total_hp_fraction() -> float:
		if party.is_empty():
			return 0.0
		var sum: float = 0.0
		for p in party:
			sum += p.hp_fraction()
		return sum / float(party.size())


# ------------------------------------------------------------------- state
var stream: RandomStream
var battle_id: int = 0
## Every participant, originals first. Interjectors are appended as they join.
var sides: Array = []
var weather: String = ""
var weather_turns: int = 0
var turn: int = 0
var transcript: Array[String] = []
var exp_awarded: Dictionary = {}
var growth_reports: Array = []
var finished: bool = false
var winner: int = -1
var _verbose: bool = true

## Where the fight is happening, so agents can see it and walk to it.
var position: Vector3 = Vector3.ZERO
var round_index: int = 0
## Seconds until the next turn resolves.
var _turn_clock: float = 0.0
## Resolved once per turn: who each participant is swinging at.
var _targets: PackedInt32Array = PackedInt32Array()
## Entity id of whoever landed the last knockout, and of the original who fell.
var last_ko_by: int = -1
var loser_index: int = -1
var result_cache: Dictionary = {}
## Help calls raised from inside this battle, and by whom.
var help_calls: Array = []


## Start a fight between two entities. It does not resolve here - it begins.
## `a` and `b` are {label, entity_id, entity, party, is_wild, policy}.
static func open(a: Dictionary, b: Dictionary, rng: RandomStream, id: int,
		where: Vector3, round_no: int) -> BattleEngine:
	var battle := BattleEngine.new()
	battle.stream = rng
	battle.battle_id = id
	battle.position = where
	battle.round_index = round_no
	battle._verbose = Cfg.log_battle_turns
	battle._begin(a, b)
	return battle


func _begin(a: Dictionary, b: Dictionary) -> void:
	sides = [_make_side(a, true), _make_side(b, true)]
	_turn_clock = Cfg.battle_turn_seconds

	Chronicle.write(Chronicle.BATTLE, "start",
		"Battle #%d opens: %s (%s) vs %s (%s)." % [
			battle_id, sides[0].label, _party_brief(sides[0]),
			sides[1].label, _party_brief(sides[1])],
		{
			"battle": battle_id, "round": round_index,
			"position": [snappedf(position.x, 0.1), snappedf(position.z, 0.1)],
			"a": {"id": sides[0].entity_id, "party": _party_summary(sides[0])},
			"b": {"id": sides[1].entity_id, "party": _party_summary(sides[1])},
		},
		[sides[0].entity_id, sides[1].entity_id])

	_resolve_targets()
	_on_send_out(0)
	_on_send_out(1)
	_refresh_defeated()


## An interjector joins. Returns false if the fight is over, they are already in
## it, or they have nothing to send out.
func join(cfg: Dictionary) -> bool:
	if finished:
		return false
	var entity_id: int = int(cfg.get("entity_id", -1))
	for c in sides:
		if c.entity_id == entity_id:
			return false
	var joiner: Combatant = _make_side(cfg, false)
	if not joiner.has_usable():
		return false
	joiner.joined_turn = turn
	sides.append(joiner)
	var index: int = sides.size() - 1

	Chronicle.write(Chronicle.BATTLE, "interject",
		"%s interjects in battle #%d on turn %d - now %d in the fight (%s)." % [
			joiner.label, battle_id, turn, sides.size(), _participant_brief()],
		{
			"battle": battle_id, "joiner": entity_id, "turn": turn,
			"participants": participant_ids(),
			"party": _party_summary(joiner),
		}, participant_ids())

	_resolve_targets()
	_on_send_out(index)
	_refresh_defeated()
	_check_end()
	return true


## Advance the fight by `delta` seconds of simulation time. Returns true on the
## step that ends it.
func advance(delta: float) -> bool:
	if finished:
		return false
	_turn_clock -= delta
	var guard: int = 0
	while _turn_clock <= 0.0 and not finished and guard < 8:
		guard += 1
		_turn_clock += Cfg.battle_turn_seconds
		_run_turn()
		if turn >= Cfg.battle_max_turns:
			_finish("turn limit")
			return true
	return finished


## Force the fight to end now - used when a round closes with battles running.
func force_resolve(reason: String) -> void:
	if not finished:
		_finish(reason)


func participant_ids() -> Array:
	var out: Array = []
	for c in sides:
		out.append(c.entity_id)
	return out


func active_participants() -> int:
	var n: int = 0
	for c in sides:
		if not c.defeated:
			n += 1
	return n


func _participant_brief() -> String:
	var parts: PackedStringArray = []
	for c in sides:
		parts.append("%s%s" % [c.label, "" if c.is_original else "*"])
	return ", ".join(parts)


## What an agent learns by actually being here. Concrete, unlike hearsay.
func observed_state(viewer_id: int) -> Dictionary:
	var rows: Array = []
	for c in sides:
		var mon: PokemonInstance = c.mon()
		rows.append({
			"id": c.entity_id, "label": c.label, "original": c.is_original,
			"defeated": c.defeated, "is_wild": c.is_wild,
			"alive": c.alive().size(), "party": c.party.size(),
			"hp": snappedf(c.total_hp_fraction(), 0.01),
			"active": mon.species_id if mon != null else "",
			"active_level": mon.level if mon != null else 0,
			"damage_dealt": c.damage_dealt, "kos": c.kos_dealt,
		})
	return {
		"battle": battle_id, "turn": turn, "weather": weather,
		"participants": rows, "viewer": viewer_id,
		"position": position,
	}


## What can be guessed from outside: how many bodies, and roughly how loud it
## is. Everything else has to be joined - or taken on somebody's word.
func public_impression() -> Dictionary:
	return {
		"battle": battle_id, "turn": turn,
		"participants": sides.size(),
		"still_standing": active_participants(),
		"position": position,
		"ids": participant_ids(),
	}


func index_of_entity(entity_id: int) -> int:
	for i in sides.size():
		if sides[i].entity_id == entity_id:
			return i
	return -1


func has_participant(entity_id: int) -> bool:
	return index_of_entity(entity_id) >= 0


func _make_side(cfg: Dictionary, original: bool) -> Combatant:
	var s := Combatant.new()
	s.label = String(cfg.get("label", "?"))
	s.entity_id = int(cfg.get("entity_id", -1))
	s.is_wild = bool(cfg.get("is_wild", false))
	s.party = cfg.get("party", [])
	s.policy = cfg.get("policy", {})
	s.entity = cfg.get("entity")
	s.is_original = original
	s.active = 0
	for i in s.party.size():
		if not s.party[i].is_fainted():
			s.active = i
			break
	_reset_stages(s)
	_reset_volatiles(s)
	s.cond = {"reflect": 0, "light_screen": 0, "veil": 0, "spikes": 0,
		"stealth_rock": 0, "toxic_spikes": 0}
	return s


func _reset_stages(s: Combatant) -> void:
	s.stages = {}
	for k in STAGE_KEYS:
		s.stages[k] = 0


func _reset_volatiles(s: Combatant) -> void:
	s.vol = {
		"confusion": 0, "flinch": false, "substitute": 0, "leech_seed": false,
		"bind": 0, "bind_damage": 0.125, "trapped": false, "protect": false,
		"protect_streak": 0, "charging": "", "invulnerable": "",
		"recharge": false, "locked": "", "lock_turns": 0, "lock_confuse": false,
		"rollout": 0, "focus_energy": false, "lock_on": false,
		"heal_each_turn": false, "attract": false, "minimize": false,
		"curl": false, "first_turn": true, "moved": false,
		"flash_fire": false, "took_damage_this_turn": false,
	}


# ------------------------------------------------------------------ helpers
## Who participant `i` is swinging at. With only two in the fight this is
## forced; with more, it is a choice, and it is the choice that makes
## interjection interesting.
func _foe(i: int) -> int:
	if i < _targets.size():
		var t: int = _targets[i]
		if _is_valid_target(i, t):
			return t
	var picked: int = _pick_target(i)
	while _targets.size() <= i:
		_targets.append(-1)
	_targets[i] = picked
	return picked


func _is_valid_target(attacker: int, t: int) -> bool:
	if t < 0 or t >= sides.size() or t == attacker:
		return false
	return not sides[t].defeated and sides[t].mon() != null


## Target choice. The basal rule is "hit whoever is hitting me, else whoever is
## closest to going down" - a finisher's instinct, because the spoils go to
## whoever lands the last knockout. `focus_threat` in the policy pulls it the
## other way, toward the biggest danger on the field.
func _pick_target(attacker: int) -> int:
	var me: Combatant = sides[attacker]
	var candidates: Array = []
	for t in sides.size():
		if _is_valid_target(attacker, t):
			candidates.append(t)
	if candidates.is_empty():
		return -1
	if candidates.size() == 1:
		return candidates[0]

	var focus_threat: float = float(me.policy.get("focus_threat", 0.4))
	var loyalty: float = float(me.policy.get("battle_loyalty", 0.0))
	var protect_id: int = int(me.policy.get("protect_entity", -1))
	var best: int = candidates[0]
	var best_score: float = -1e12
	for t in candidates:
		var other: Combatant = sides[t]
		var mon: PokemonInstance = other.mon()
		var score: float = 0.0
		# Nearly-finished opponents are worth the most: the kill takes the prize.
		score += 60.0 * (1.0 - other.total_hp_fraction())
		score += 40.0 * (1.0 - (mon.hp_fraction() if mon != null else 1.0))
		# ... unless this participant would rather remove the biggest threat.
		score += focus_threat * 55.0 * clampf(other.threat_rating() / maxf(1.0, me.threat_rating()), 0.0, 2.0)
		if other.last_attacker == attacker:
			score += 10.0
		if me.last_attacker == t:
			score += 30.0  # answer whoever is hitting us
		if other.entity_id == protect_id:
			score -= 200.0 * loyalty  # do not shoot the one we came to help
		if other.is_original and not me.is_original:
			score += 8.0
		score += stream.randf_range(-6.0, 6.0)
		if score > best_score:
			best_score = score
			best = t
	return best


func _resolve_targets() -> void:
	_targets.resize(sides.size())
	for i in sides.size():
		_targets[i] = -1
	for i in sides.size():
		if sides[i].defeated or sides[i].mon() == null:
			continue
		_targets[i] = _pick_target(i)


func _living_indices() -> Array:
	var out: Array = []
	for i in sides.size():
		if not sides[i].defeated and sides[i].mon() != null:
			out.append(i)
	return out


func _refresh_defeated() -> void:
	for c in sides:
		if not c.defeated and not c.has_usable():
			c.defeated = true


func _party_brief(s: Combatant) -> String:
	var parts: PackedStringArray = []
	for p in s.party:
		parts.append(p.short())
	return ", ".join(parts)


func _party_summary(s: Combatant) -> Array:
	var out: Array = []
	for p in s.party:
		out.append(p.summary())
	return out


func _say(text: String, kind: String = "turn", data: Dictionary = {}, cat: String = "") -> void:
	transcript.append(text)
	if not _verbose:
		return
	var category: String = cat if cat != "" else Chronicle.TURN
	var payload: Dictionary = data.duplicate()
	payload["battle"] = battle_id
	payload["turn"] = turn
	Chronicle.write(category, kind, text, payload, participant_ids())


func _stage_mult(stage: int) -> float:
	var n: int = clampi(stage, -6, 6)
	if n >= 0:
		return float(2 + n) / 2.0
	return 2.0 / float(2 - n)


func _acc_stage_mult(stage: int) -> float:
	var n: int = clampi(stage, -6, 6)
	if n >= 0:
		return float(3 + n) / 3.0
	return 3.0 / float(3 - n)


## Effective stat for the active Pokemon of `side`, with every modifier applied.
func _live_stat(i: int, key: String, ignore_stages: bool = false) -> int:
	var s: Combatant = sides[i]
	var p: PokemonInstance = s.mon()
	if p == null:
		return 1
	var v: float = float(p.base_stat(key))
	if not ignore_stages:
		v *= _stage_mult(int(s.stages.get(key, 0)))

	# Held items bought at the wishing well.
	match p.held_item:
		"CHOICEBAND":
			if key == "atk":
				v *= 1.5
		"CHOICESPECS":
			if key == "spa":
				v *= 1.5
		"ASSAULTVEST":
			if key == "spd":
				v *= 1.5
		"EVIOLITE":
			if (key == "def" or key == "spd") and p.can_still_evolve():
				v *= 1.5

	var ab: String = p.ability_id
	match key:
		"atk":
			if ab == "HUGEPOWER" or ab == "PUREPOWER":
				v *= 2.0
			if ab == "HUSTLE":
				v *= 1.5
			if p.status != "" and ab == "GUTS":
				v *= 1.5
			elif p.status == "burn" and ab != "GUTS":
				v *= 0.5
			if ab == "DEFEATIST" and p.hp_fraction() <= 0.5:
				v *= 0.5
		"spa":
			if ab == "SOLARPOWER" and weather == "sun":
				v *= 1.5
			if ab == "DEFEATIST" and p.hp_fraction() <= 0.5:
				v *= 0.5
		"def":
			if ab == "MARVELSCALE" and p.status != "":
				v *= 1.5
			if ab == "FURCOAT":
				v *= 2.0
		"spd":
			if weather == "sandstorm" and p.types().has("ROCK"):
				v *= 1.5
		"spe":
			if p.status == "paralysis" and ab != "QUICKFEET":
				v *= 0.5
			if p.status != "" and ab == "QUICKFEET":
				v *= 1.5
			if ab == "CHLOROPHYLL" and weather == "sun":
				v *= 2.0
			if ab == "SWIFTSWIM" and weather == "rain":
				v *= 2.0
			if ab == "SANDRUSH" and weather == "sandstorm":
				v *= 2.0
			if ab == "SLUSHRUSH" and weather == "hail":
				v *= 2.0
			if ab == "SLOWSTART" and turn <= 5:
				v *= 0.5
	return maxi(1, int(v))


func _on_send_out(i: int) -> void:
	var s: Combatant = sides[i]
	var p: PokemonInstance = s.mon()
	if p == null:
		return
	s.participants[p.uid] = true
	_reset_volatiles(s)

	# Entry hazards laid by the opponent.
	if int(s.cond.get("stealth_rock", 0)) > 0 and not _is_grounded_immune(p):
		var mult: float = Dex.type_multiplier("ROCK", p.types())
		var dmg: int = maxi(1, int(float(p.max_hp()) * 0.125 * mult))
		p.take_damage(dmg)
		_say("%s is hurt by stealth rock (%d)." % [p.short(), dmg], "hazard",
			{"damage": dmg}, Chronicle.DAMAGE)
	if int(s.cond.get("spikes", 0)) > 0 and _is_grounded(p):
		var layers: int = clampi(int(s.cond["spikes"]), 1, 3)
		var frac: float = [0.125, 0.1667, 0.25][layers - 1]
		var dmg2: int = maxi(1, int(float(p.max_hp()) * frac))
		p.take_damage(dmg2)
		_say("%s is hurt by spikes (%d)." % [p.short(), dmg2], "hazard",
			{"damage": dmg2}, Chronicle.DAMAGE)
	if int(s.cond.get("toxic_spikes", 0)) > 0 and _is_grounded(p) and p.status == "":
		if not p.types().has("POISON") and not p.types().has("STEEL"):
			_apply_status(i, "poison", "toxic spikes")

	# Switch-in abilities.
	match p.ability_id:
		"INTIMIDATE":
			var f: int = _foe(i)
			if sides[f].mon() != null:
				_change_stage(f, "atk", -1, "Intimidate")
		"DROUGHT":
			_set_weather("sun", 5, "%s's Drought" % p.short())
		"DRIZZLE":
			_set_weather("rain", 5, "%s's Drizzle" % p.short())
		"SANDSTREAM":
			_set_weather("sandstorm", 5, "%s's Sand Stream" % p.short())
		"SNOWWARNING":
			_set_weather("hail", 5, "%s's Snow Warning" % p.short())

	if p.is_fainted():
		_handle_faint(i, _foe(i))


func _is_grounded(p: PokemonInstance) -> bool:
	return not p.types().has("FLYING") and p.ability_id != "LEVITATE"


func _is_grounded_immune(p: PokemonInstance) -> bool:
	return false


func _set_weather(kind: String, turns: int, source: String) -> void:
	if weather == kind:
		return
	weather = kind
	weather_turns = turns
	_say("The weather turned to %s (%s)." % [kind, source], "weather",
		{"weather": kind}, Chronicle.STATUS)


# --------------------------------------------------------------------- turn
func _run_turn() -> void:
	turn += 1
	for c in sides:
		c.acted_this_turn = false
		c.vol["moved"] = false
		c.vol["took_damage_this_turn"] = false
		c.vol["protect"] = false

	_resolve_targets()

	var actions: Dictionary = {}
	for i in _living_indices():
		actions[i] = _choose_action(i)

	# Switches resolve before any move.
	for i in actions.keys():
		if String((actions[i] as Dictionary).get("kind", "move")) == "switch":
			_do_switch(i, int((actions[i] as Dictionary)["index"]), false)
			actions[i] = {"kind": "none"}

	for i in _order_of_action(actions):
		if finished:
			break
		if not actions.has(i):
			continue
		if String((actions[i] as Dictionary).get("kind", "none")) != "move":
			continue
		var c: Combatant = sides[i]
		if c.defeated:
			continue
		var p: PokemonInstance = c.mon()
		if p == null or p.is_fainted():
			continue
		_take_turn(i, String((actions[i] as Dictionary)["move"]))
		c.acted_this_turn = true
		c.vol["moved"] = true

	_end_of_turn()
	_refresh_defeated()
	for c in sides:
		c.vol["first_turn"] = false
	_check_end()


## Speed order across everyone in the fight, priority first.
func _order_of_action(actions: Dictionary) -> Array:
	var rows: Array = []
	for i in actions.keys():
		var entry: Dictionary = actions[i]
		var pri: int = 0
		if String(entry.get("kind", "none")) == "move":
			var m: Dictionary = Dex.get_move(String(entry["move"]))
			pri = int(m.get("priority", 0))
			var p: PokemonInstance = sides[i].mon()
			if p != null and p.ability_id == "PRANKSTER" and String(m.get("category", "")) == "Status":
				pri += 1
			if p != null and p.held_item == "QUICKCLAW" and stream.chance(0.2):
				pri += 1
				_say("%s's Quick Claw let it move first." % p.short(), "quick_claw",
					{"side": i}, Chronicle.STATUS)
		rows.append({"i": i, "pri": pri, "spe": _live_stat(i, "spe"),
			"tie": stream.next_u32()})
	rows.sort_custom(func(a, b):
		if int(a["pri"]) != int(b["pri"]):
			return int(a["pri"]) > int(b["pri"])
		if int(a["spe"]) != int(b["spe"]):
			return int(a["spe"]) > int(b["spe"])
		return int(a["tie"]) < int(b["tie"]))
	var out: Array = []
	for r in rows:
		out.append(int(r["i"]))
	return out


## The fight is over when one of the two who started it can no longer battle.
## Interjectors dropping out does not end anything.
func _check_end() -> void:
	if finished:
		return
	for i in sides.size():
		var c: Combatant = sides[i]
		if c.is_original and c.defeated:
			loser_index = i
			_finish("knockout")
			return
	if _living_indices().size() <= 1:
		_finish("last one standing")


# ------------------------------------------------------------- action choice
func _choose_action(i: int) -> Dictionary:
	var s: Combatant = sides[i]
	var p: PokemonInstance = s.mon()
	if p == null or p.is_fainted():
		var repl: int = _best_replacement(i)
		if repl >= 0:
			return {"kind": "switch", "index": repl}
		return {"kind": "none"}

	# Forced continuations.
	if bool(s.vol.get("recharge", false)):
		return {"kind": "move", "move": String(s.vol.get("locked", "")) if s.vol.get("locked", "") != "" else _first_move(p)}
	if String(s.vol.get("charging", "")) != "":
		return {"kind": "move", "move": String(s.vol["charging"])}
	if String(s.vol.get("locked", "")) != "" and int(s.vol.get("lock_turns", 0)) > 0:
		return {"kind": "move", "move": String(s.vol["locked"])}

	# Should we switch? Wild Pokemon never do; nor can a trapped mon.
	if not s.is_wild and not bool(s.vol.get("trapped", false)):
		var sw: int = _consider_switch(i)
		if sw >= 0:
			return {"kind": "switch", "index": sw}

	return {"kind": "move", "move": _choose_move(i)}


func _first_move(p: PokemonInstance) -> String:
	if p.move_slots.is_empty():
		return "STRUGGLE"
	return String(p.move_slots[0]["id"])


func _usable_moves(p: PokemonInstance) -> Array:
	var out: Array = []
	for slot in p.move_slots:
		if int(slot["pp"]) > 0:
			out.append(String(slot["id"]))
	return out


## Estimated damage of `mid` from side i onto its foe, without the random roll.
func _estimate_damage(i: int, mid: String) -> float:
	var m: Dictionary = Dex.get_move(mid)
	if m.is_empty():
		return 0.0
	var cat: String = String(m.get("category", "Status"))
	if cat == "Status":
		return 0.0
	var attacker: PokemonInstance = sides[i].mon()
	var defender: PokemonInstance = sides[_foe(i)].mon()
	if attacker == null or defender == null:
		return 0.0
	var spec: Dictionary = Dex.get_effect(mid)
	var mtype: String = String(m.get("type", "NORMAL"))
	var eff: float = Dex.type_multiplier(mtype, defender.types())
	if eff <= 0.0:
		return 0.0
	if defender.ability_id == "LEVITATE" and mtype == "GROUND":
		return 0.0
	if defender.ability_id == "WONDERGUARD" and eff <= 1.0:
		return 0.0

	var power: float = float(m.get("power", 0))
	if spec["fixed_kind"] != "" or spec["ohko"]:
		power = 60.0
	var atk_key: String = "atk" if cat == "Physical" else "spa"
	var def_key: String = "def" if cat == "Physical" else "spd"
	if spec["use_target_def_for_special"]:
		def_key = "def"
	if spec["use_user_def_as_attack"]:
		atk_key = "def"
	var a: float = float(_live_stat(i, atk_key))
	var d: float = float(_live_stat(_foe(i), def_key))
	var base: float = (((2.0 * float(attacker.level) / 5.0 + 2.0) * power * a / maxf(1.0, d)) / 50.0) + 2.0
	if attacker.types().has(mtype):
		base *= 2.0 if attacker.ability_id == "ADAPTABILITY" else 1.5
	base *= eff
	var hits: float = float(spec["hits_min"] + spec["hits_max"]) * 0.5
	base *= maxf(1.0, hits)
	var acc: float = float(m.get("accuracy", 100))
	if acc <= 0.0:
		acc = 100.0
	return base * (acc / 100.0) * 0.925


## Score every legal move and sample one. The trainer's neural policy shifts
## the weights, so a brain that has learned to value status or to gamble on
## high-power/low-accuracy moves genuinely fights differently.
func _choose_move(i: int) -> String:
	var s: Combatant = sides[i]
	var p: PokemonInstance = s.mon()
	var foe: PokemonInstance = sides[_foe(i)].mon()
	var options: Array = _usable_moves(p)
	if options.is_empty():
		return "STRUGGLE"

	var aggression: float = float(s.policy.get("aggression", 0.5))
	var status_pref: float = float(s.policy.get("status_pref", 0.5))
	var risk: float = float(s.policy.get("risk", 0.5))
	var temperature: float = clampf(float(s.policy.get("temperature", 0.55)), 0.08, 2.0)

	var scores := PackedFloat32Array()
	scores.resize(options.size())
	for idx in options.size():
		var mid: String = options[idx]
		var m: Dictionary = Dex.get_move(mid)
		var spec: Dictionary = Dex.get_effect(mid)
		var score: float = 0.0
		if String(m.get("category", "Status")) == "Status":
			score = 10.0 * (0.4 + status_pref)
			if not spec["recognized"]:
				score = 1.0
			if spec["status"] != "" and foe != null:
				score += 24.0 if foe.status == "" else -25.0
			if spec["confuse"] and foe != null:
				score += 13.0 if int(sides[_foe(i)].vol.get("confusion", 0)) == 0 else -20.0
			if spec["heal_frac"] > 0.0 or spec["rest"]:
				score += 55.0 * (1.0 - p.hp_fraction()) - 18.0
			for ch in spec["stat_changes"]:
				var who: int = i if String(ch["who"]) == "user" else _foe(i)
				var cur: int = int(sides[who].stages.get(String(ch["stat"]), 0))
				var delta: int = int(ch["delta"])
				var after: int = clampi(cur + delta, -6, 6)
				if after == cur:
					score -= 12.0
					continue
				# Each further stage in the same direction is worth less, so an
				# agent does not spam Scary Face while it is being beaten down.
				var saturation: float = 1.0 - absf(float(cur)) / 7.0
				var gain: float = absf(float(after - cur)) * saturation
				score += 7.0 * gain * (1.0 if delta > 0 else 1.0)
			if spec["weather"] != "" and weather == spec["weather"]:
				score -= 30.0
			if spec["protect"]:
				score += 6.0 if int(s.vol.get("protect_streak", 0)) == 0 else -25.0
			if spec["substitute"]:
				score += 10.0 if p.hp_fraction() > 0.55 and int(s.vol["substitute"]) == 0 else -30.0
			score *= (1.35 - 0.7 * aggression)
			# Setup is a luxury; a Pokemon on its last legs should be swinging.
			score *= clampf(0.35 + 1.1 * p.hp_fraction(), 0.35, 1.0)
		else:
			var dmg: float = _estimate_damage(i, mid)
			# Score damage as a share of what is left to chew through, so a big
			# number against a big Pokemon is not automatically the best play.
			var pct: float = 100.0 * dmg / maxf(1.0, float(foe.max_hp())) if foe != null else dmg
			score = pct * (0.7 + 0.8 * aggression)
			if foe != null and dmg >= float(foe.hp):
				score += 95.0
			if spec["recoil"] > 0.0:
				score -= pct * spec["recoil"] * (1.4 - risk)
			if spec["self_faint"]:
				score -= 60.0 * (1.4 - risk)
			if spec["charge_turns"] > 0:
				score *= 0.62 + 0.2 * risk
			if spec["recharge"]:
				score *= 0.78 + 0.15 * risk
			var acc: float = float(m.get("accuracy", 100))
			if acc > 0.0 and acc < 85.0:
				score *= lerpf(0.7, 1.05, risk)
			if int(m.get("priority", 0)) > 0 and foe != null and foe.hp_fraction() < 0.3:
				score += 25.0
		scores[idx] = score

	var pick: int = stream.sample_softmax(scores, temperature * 22.0)
	if pick < 0:
		pick = 0
	return options[pick]


## Matchup quality of party member `index` against the current foe, in [-1, 1].
func _matchup(i: int, index: int) -> float:
	var p: PokemonInstance = sides[i].party[index]
	var foe: PokemonInstance = sides[_foe(i)].mon()
	if foe == null or p.is_fainted():
		return -1.0
	var offense: float = 0.0
	for t in p.types():
		offense = maxf(offense, Dex.type_multiplier(String(t), foe.types()))
	var defense: float = 0.0
	for t in foe.types():
		defense = maxf(defense, Dex.type_multiplier(String(t), p.types()))
	var score: float = (log(maxf(0.25, offense)) - log(maxf(0.25, defense))) / log(4.0)
	score += 0.55 * (p.hp_fraction() - 0.5)
	score += 0.0009 * float(p.bst() - foe.bst())
	score += 0.012 * float(p.level - foe.level)
	return clampf(score, -1.0, 1.0)


func _consider_switch(i: int) -> int:
	var s: Combatant = sides[i]
	if s.alive().size() <= 1:
		return -1
	var current: float = _matchup(i, s.active)
	var threshold: float = float(s.policy.get("switch_threshold", 0.35))
	if current > -threshold:
		return -1
	var best: int = -1
	var best_score: float = current + 0.25
	for idx in s.party.size():
		if idx == s.active or s.party[idx].is_fainted():
			continue
		var m: float = _matchup(i, idx)
		if m > best_score:
			best_score = m
			best = idx
	if best >= 0 and stream.chance(clampf(0.35 + 0.6 * (best_score - current), 0.1, 0.95)):
		return best
	return -1


func _best_replacement(i: int) -> int:
	var s: Combatant = sides[i]
	var best: int = -1
	var best_score: float = -99.0
	for idx in s.party.size():
		if s.party[idx].is_fainted():
			continue
		var m: float = _matchup(i, idx)
		if m > best_score:
			best_score = m
			best = idx
	return best


func _do_switch(i: int, index: int, forced: bool) -> void:
	var s: Combatant = sides[i]
	if index < 0 or index >= s.party.size() or s.party[index].is_fainted():
		return
	var out_mon: PokemonInstance = s.mon()
	s.active = index
	_reset_stages(s)
	var label: String = "was sent out" if forced else "was withdrawn for"
	if out_mon != null and not forced:
		_say("%s %s %s." % [s.label, label, s.party[index].short()], "switch",
			{"side": i, "in": s.party[index].uid, "out": out_mon.uid})
	else:
		_say("%s sent out %s." % [s.label, s.party[index].short()], "switch",
			{"side": i, "in": s.party[index].uid})
	_on_send_out(i)


# ------------------------------------------------------------------- attacks
func _take_turn(i: int, mid: String) -> void:
	var s: Combatant = sides[i]
	var p: PokemonInstance = s.mon()

	if bool(s.vol.get("recharge", false)):
		s.vol["recharge"] = false
		s.vol["locked"] = ""
		_say("%s must recharge." % p.short(), "recharge", {"side": i})
		return

	if bool(s.vol.get("flinch", false)):
		s.vol["flinch"] = false
		_say("%s flinched." % p.short(), "flinch", {"side": i})
		return

	# Pre-move status gates.
	match p.status:
		"freeze":
			if stream.chance(0.2) or String(Dex.get_move(mid).get("type", "")) == "FIRE":
				p.status = ""
				_say("%s thawed out." % p.short(), "thaw", {"side": i}, Chronicle.STATUS)
			else:
				_say("%s is frozen solid." % p.short(), "frozen", {"side": i})
				return
		"sleep":
			p.status_counter -= 1
			if p.status_counter <= 0:
				p.status = ""
				_say("%s woke up." % p.short(), "wake", {"side": i}, Chronicle.STATUS)
			else:
				_say("%s is fast asleep." % p.short(), "asleep", {"side": i})
				return
		"paralysis":
			if stream.chance(0.25):
				_say("%s is paralysed and cannot move." % p.short(), "paralysed", {"side": i})
				return

	if int(s.vol.get("confusion", 0)) > 0:
		s.vol["confusion"] = int(s.vol["confusion"]) - 1
		if int(s.vol["confusion"]) <= 0:
			_say("%s snapped out of confusion." % p.short(), "confusion_end", {"side": i}, Chronicle.STATUS)
		elif stream.chance(1.0 / 3.0):
			var a: float = float(_live_stat(i, "atk"))
			var d: float = float(_live_stat(i, "def"))
			var self_dmg: int = maxi(1, int((((2.0 * float(p.level) / 5.0 + 2.0) * 40.0 * a / maxf(1.0, d)) / 50.0) + 2.0))
			p.take_damage(self_dmg)
			_say("%s hurt itself in confusion (%d)." % [p.short(), self_dmg], "confusion_hit",
				{"side": i, "damage": self_dmg}, Chronicle.DAMAGE)
			if p.is_fainted():
				_handle_faint(i, _foe(i))
			return

	if bool(s.vol.get("attract", false)) and stream.chance(0.5):
		_say("%s is immobilised by infatuation." % p.short(), "attract", {"side": i})
		return

	_use_move(i, mid)


func _spend_pp(p: PokemonInstance, mid: String) -> void:
	for slot in p.move_slots:
		if String(slot["id"]) == mid:
			slot["pp"] = maxi(0, int(slot["pp"]) - 1)
			return


func _struggle_move() -> Dictionary:
	if Dex.get_move("STRUGGLE").size() > 0:
		return Dex.get_move("STRUGGLE")
	return {"id": "STRUGGLE", "name": "Struggle", "type": "NORMAL",
		"category": "Physical", "power": 50, "accuracy": 0, "pp": 1,
		"priority": 0, "func": "None", "flags": ["Contact"], "effect_chance": 0}


func _use_move(i: int, mid: String) -> void:
	var s: Combatant = sides[i]
	var f: int = _foe(i)
	var opp: Combatant = sides[f]
	var user: PokemonInstance = s.mon()
	var target: PokemonInstance = opp.mon()
	if user == null or target == null:
		return

	var m: Dictionary = Dex.get_move(mid)
	var is_struggle: bool = false
	if m.is_empty() or (mid != "STRUGGLE" and not _has_pp(user, mid) and String(s.vol.get("charging", "")) == ""):
		m = _struggle_move()
		mid = "STRUGGLE"
		is_struggle = true
	var spec: Dictionary = Dex.get_effect(mid) if not is_struggle else MoveEffects.blank()
	var category: String = String(m.get("category", "Status"))
	var mtype: String = String(m.get("type", "NORMAL"))

	# ---- charge turn -------------------------------------------------------
	if spec["charge_turns"] > 0 and String(s.vol.get("charging", "")) == "":
		var skip: bool = spec["charge_skip_in_sun"] and weather == "sun"
		if not skip:
			s.vol["charging"] = mid
			s.vol["invulnerable"] = String(spec["invulnerable"])
			_spend_pp(user, mid)
			_say("%s began charging %s." % [user.short(), Dex.move_name(mid)], "charge",
				{"side": i, "move": mid})
			return
	if String(s.vol.get("charging", "")) == mid:
		s.vol["charging"] = ""
		s.vol["invulnerable"] = ""
	elif not is_struggle:
		_spend_pp(user, mid)

	_say("%s used %s." % [user.short(), Dex.move_name(mid)], "move_used",
		{"side": i, "move": mid, "type": mtype, "category": category})

	# ---- gates that make the move fail outright ----------------------------
	if spec["first_turn_only"] and not bool(s.vol.get("first_turn", true)):
		_say("But it failed.", "fail", {"side": i, "move": mid})
		return
	if spec["fails_if_target_acted"] and opp.vol.get("moved", false):
		_say("But it failed.", "fail", {"side": i, "move": mid})
		return
	if bool(opp.vol.get("protect", false)) and spec["can_protect"] and category != "Status":
		_say("%s protected itself." % target.short(), "protected", {"side": f})
		if spec["crash"] > 0.0:
			var crash: int = maxi(1, int(float(user.max_hp()) * spec["crash"]))
			user.take_damage(crash)
			_say("%s kept going and crashed (%d)." % [user.short(), crash], "crash",
				{"side": i, "damage": crash}, Chronicle.DAMAGE)
		return
	if String(opp.vol.get("invulnerable", "")) != "" and category != "Status":
		_say("%s avoided the attack." % target.short(), "avoided", {"side": f})
		return

	# ---- pure field / self effects (status moves) ---------------------------
	if category == "Status":
		_apply_status_move(i, mid, spec)
		return

	# ---- accuracy ----------------------------------------------------------
	if not _accuracy_check(i, mid, m, spec):
		_say("%s's attack missed." % user.short(), "miss", {"side": i, "move": mid})
		if spec["crash"] > 0.0:
			var crash2: int = maxi(1, int(float(user.max_hp()) * spec["crash"]))
			user.take_damage(crash2)
			_say("%s crashed (%d)." % [user.short(), crash2], "crash",
				{"side": i, "damage": crash2}, Chronicle.DAMAGE)
			if user.is_fainted():
				_handle_faint(i, f)
		return

	# ---- absorbing abilities ------------------------------------------------
	if not spec["ignore_ability"]:
		var absorb: String = _ability_absorbs(target, mtype)
		if absorb != "":
			match absorb:
				"immune":
					_say("%s's %s makes it immune." % [target.short(), Dex.ability_name(target.ability_id)],
						"ability_immune", {"side": f}, Chronicle.STATUS)
				"heal":
					var healed: int = target.heal(maxi(1, int(float(target.max_hp()) * 0.25)))
					_say("%s absorbed the attack (+%d)." % [target.short(), healed],
						"ability_absorb", {"side": f, "heal": healed}, Chronicle.STATUS)
				"flash_fire":
					opp.vol["flash_fire"] = true
					_say("%s's Flash Fire activated." % target.short(), "ability_absorb",
						{"side": f}, Chronicle.STATUS)
				"boost_atk":
					_change_stage(f, "atk", 1, Dex.ability_name(target.ability_id))
				"boost_spa":
					_change_stage(f, "spa", 1, Dex.ability_name(target.ability_id))
				"boost_spe":
					_change_stage(f, "spe", 1, Dex.ability_name(target.ability_id))
			return

	# ---- special damage kinds ----------------------------------------------
	var eff: float = Dex.type_multiplier(mtype, target.types())
	if eff <= 0.0:
		_say("It has no effect on %s." % target.short(), "immune",
			{"side": f, "effectiveness": 0.0})
		return
	if target.ability_id == "WONDERGUARD" and eff <= 1.0 and not spec["ignore_ability"]:
		_say("%s's Wonder Guard blocked it." % target.short(), "ability_immune", {"side": f})
		return

	if spec["ohko"]:
		var odds: float = clampf(float(user.level - target.level + 30) / 100.0, 0.0, 1.0)
		if target.level > user.level or target.ability_id == "STURDY":
			_say("But it failed.", "fail", {"side": i})
			return
		if stream.chance(odds):
			_deal_damage(i, f, target.hp, "one-hit KO", eff, false)
		else:
			_say("%s's attack missed." % user.short(), "miss", {"side": i})
		return

	if spec["counter"] != "":
		var ok: bool = spec["counter"] == "any" or s.last_damage_category == spec["counter"]
		if not ok or s.last_damage_taken <= 0:
			_say("But it failed.", "fail", {"side": i})
			return
		_deal_damage(i, f, int(float(s.last_damage_taken) * spec["counter_mult"]), "counter", 1.0, false)
		return

	if spec["endeavor"]:
		if target.hp <= user.hp:
			_say("But it failed.", "fail", {"side": i})
			return
		_deal_damage(i, f, target.hp - user.hp, "endeavor", 1.0, false)
		return

	if spec["fixed_kind"] != "":
		var fixed: int = 0
		match spec["fixed_kind"]:
			"level": fixed = user.level
			"half_target_hp": fixed = maxi(1, int(target.hp / 2))
			"flat": fixed = int(spec["fixed_value"])
		_deal_damage(i, f, fixed, "fixed damage", 1.0, false)
		_after_hit_effects(i, f, mid, spec, m, fixed)
		return

	# ---- normal damage ------------------------------------------------------
	var hits: int = 1
	if spec["hits_per_party"]:
		hits = maxi(1, sides[i].alive().size())
	elif spec["hits_max"] > 1:
		if spec["hits_min"] == 2 and spec["hits_max"] == 5:
			var roll: int = stream.randi_range(1, 100)
			hits = 2 if roll <= 35 else (3 if roll <= 70 else (4 if roll <= 85 else 5))
			if user.ability_id == "SKILLLINK":
				hits = 5
		else:
			hits = stream.randi_range(spec["hits_min"], spec["hits_max"])

	var total: int = 0
	var landed: int = 0
	for h in hits:
		if target.is_fainted() or user.is_fainted():
			break
		var power_mult: float = 1.0
		if spec["hits_ramp"]:
			power_mult = float(h + 1)
		var dealt: int = _compute_and_apply(i, f, mid, m, spec, eff, power_mult)
		total += dealt
		landed += 1
		if target.is_fainted():
			break
	if hits > 1:
		_say("Hit %d time(s) for %d total." % [landed, total], "multihit",
			{"side": i, "hits": landed, "damage": total}, Chronicle.DAMAGE)

	_after_hit_effects(i, f, mid, spec, m, total)


func _has_pp(p: PokemonInstance, mid: String) -> bool:
	for slot in p.move_slots:
		if String(slot["id"]) == mid:
			return int(slot["pp"]) > 0
	return false


func _accuracy_check(i: int, mid: String, m: Dictionary, spec: Dictionary) -> bool:
	var acc: int = int(m.get("accuracy", 100))
	if acc <= 0:
		return true
	if bool(sides[i].vol.get("lock_on", false)):
		sides[i].vol["lock_on"] = false
		return true
	if spec["always_hit_in"] != "" and weather == spec["always_hit_in"]:
		return true
	var user: PokemonInstance = sides[i].mon()
	var target: PokemonInstance = sides[_foe(i)].mon()
	if user.ability_id == "NOGUARD" or target.ability_id == "NOGUARD":
		return true
	var stage: int = int(sides[i].stages.get("acc", 0)) - int(sides[_foe(i)].stages.get("eva", 0))
	if spec["ignore_target_stages"]:
		stage = int(sides[i].stages.get("acc", 0))
	var value: float = float(acc) * _acc_stage_mult(stage)
	if user.ability_id == "COMPOUNDEYES":
		value *= 1.3
	if user.ability_id == "HUSTLE" and String(m.get("category", "")) == "Physical":
		value *= 0.8
	if weather == "sun" and target.ability_id == "SANDVEIL":
		value *= 1.0
	if weather == "sandstorm" and target.ability_id == "SANDVEIL":
		value *= 0.8
	if weather == "hail" and target.ability_id == "SNOWCLOAK":
		value *= 0.8
	return float(stream.randi_range(1, 100)) <= value


func _ability_absorbs(target: PokemonInstance, mtype: String) -> String:
	match target.ability_id:
		"LEVITATE":
			if mtype == "GROUND":
				return "immune"
		"VOLTABSORB":
			if mtype == "ELECTRIC":
				return "heal"
		"WATERABSORB", "DRYSKIN":
			if mtype == "WATER":
				return "heal"
		"FLASHFIRE":
			if mtype == "FIRE":
				return "flash_fire"
		"SAPSIPPER":
			if mtype == "GRASS":
				return "boost_atk"
		"LIGHTNINGROD":
			if mtype == "ELECTRIC":
				return "boost_spa"
		"STORMDRAIN":
			if mtype == "WATER":
				return "boost_spa"
		"MOTORDRIVE":
			if mtype == "ELECTRIC":
				return "boost_spe"
	return ""


## The damage formula plus every multiplier, then application.
func _compute_and_apply(i: int, f: int, mid: String, m: Dictionary, spec: Dictionary,
		eff: float, power_mult: float) -> int:
	var user: PokemonInstance = sides[i].mon()
	var target: PokemonInstance = sides[f].mon()
	var category: String = String(m.get("category", "Physical"))
	var mtype: String = String(m.get("type", "NORMAL"))

	# Weather Ball retypes and doubles.
	var power: float = float(m.get("power", 0)) * power_mult
	if spec["type_from_weather"] and weather != "":
		power *= 2.0
		match weather:
			"sun": mtype = "FIRE"
			"rain": mtype = "WATER"
			"sandstorm": mtype = "ROCK"
			"hail": mtype = "ICE"
		eff = Dex.type_multiplier(mtype, target.types())
		if eff <= 0.0:
			_say("It has no effect.", "immune", {"side": f})
			return 0

	match String(spec["power_scale"]):
		"user_hp_high":
			power = maxf(1.0, power * user.hp_fraction())
		"user_hp_low":
			var frac: float = user.hp_fraction()
			power = 200.0 if frac < 0.042 else (150.0 if frac < 0.104 else
				(100.0 if frac < 0.208 else (80.0 if frac < 0.354 else (40.0 if frac < 0.688 else 20.0))))
		"target_hp_high":
			power = maxf(1.0, 120.0 * target.hp_fraction())
		"user_stages":
			var boosts: int = 0
			for k in STAGE_KEYS:
				boosts += maxi(0, int(sides[i].stages.get(k, 0)))
			power = 20.0 * float(1 + boosts)
		"target_weight":
			var w: float = float(Dex.get_species(target.species_id).get("weight", 10.0))
			power = 20.0 if w < 10.0 else (40.0 if w < 25.0 else (60.0 if w < 50.0 else
				(80.0 if w < 100.0 else (100.0 if w < 200.0 else 120.0))))
		"weight_ratio":
			var wu: float = float(Dex.get_species(user.species_id).get("weight", 10.0))
			var wt: float = maxf(0.1, float(Dex.get_species(target.species_id).get("weight", 10.0)))
			var ratio: float = wu / wt
			power = 120.0 if ratio >= 5.0 else (100.0 if ratio >= 4.0 else
				(80.0 if ratio >= 3.0 else (60.0 if ratio >= 2.0 else 40.0)))
		"speed_ratio":
			var su: float = float(_live_stat(i, "spe"))
			var st: float = maxf(1.0, float(_live_stat(f, "spe")))
			power = clampf(floor(25.0 * su / st) + 1.0, 1.0, 150.0)

	match String(spec["double_if"]):
		"UserPoisonedBurnedParalyzed":
			if user.status in ["poison", "toxic", "burn", "paralysis"]:
				power *= 2.0
		"TargetHPLessThanHalf":
			if target.hp_fraction() < 0.5:
				power *= 2.0
		"UserLostHPThisTurn":
			if bool(sides[i].vol.get("took_damage_this_turn", false)):
				power *= 2.0
		"TargetLostHPThisTurn":
			if bool(sides[f].vol.get("took_damage_this_turn", false)):
				power *= 2.0
		"TargetNotActed":
			if not bool(sides[f].vol.get("moved", false)):
				power *= 2.0
		"TargetStatusProblem":
			if target.status != "":
				power *= 2.0
		"TargetAsleep":
			if target.status == "sleep":
				power *= 2.0

	if spec["ramp_power"]:
		power *= pow(2.0, float(clampi(int(sides[i].vol.get("rollout", 0)), 0, 4)))
		if bool(sides[i].vol.get("curl", false)):
			power *= 2.0

	# Ability power boosts.
	var ab: String = user.ability_id
	if ab == "TECHNICIAN" and power <= 60.0:
		power *= 1.5
	if user.hp_fraction() <= 1.0 / 3.0:
		if (ab == "OVERGROW" and mtype == "GRASS") or (ab == "BLAZE" and mtype == "FIRE") \
				or (ab == "TORRENT" and mtype == "WATER") or (ab == "SWARM" and mtype == "BUG"):
			power *= 1.5
	if bool(sides[i].vol.get("flash_fire", false)) and mtype == "FIRE":
		power *= 1.5
	if ab == "IRONFIST" and spec["punch"]:
		power *= 1.2
	if ab == "STRONGJAW" and spec["bite"]:
		power *= 1.5
	if ab == "RECKLESS" and spec["recoil"] > 0.0:
		power *= 1.2

	var crit_stage: int = int(spec["crit_stage"])
	if bool(sides[i].vol.get("focus_energy", false)):
		crit_stage += 2
	if ab == "SUPERLUCK":
		crit_stage += 1
	var crit: bool = spec["always_crit"] or (target.ability_id not in ["SHELLARMOR", "BATTLEARMOR"] \
		and stream.randf() < CRIT_CHANCE[clampi(crit_stage, 0, 3)])

	var atk_key: String = "atk" if category == "Physical" else "spa"
	var def_key: String = "def" if category == "Physical" else "spd"
	if spec["use_target_def_for_special"]:
		def_key = "def"
	if spec["use_user_def_as_attack"]:
		atk_key = "def"

	# On a crit the attacker ignores its own drops and the defender's boosts.
	var a: float
	var d: float
	if crit:
		var a_stage: int = maxi(0, int(sides[i].stages.get(atk_key, 0)))
		var d_stage: int = mini(0, int(sides[f].stages.get(def_key, 0)))
		a = float(sides[i].mon().base_stat(atk_key)) * _stage_mult(a_stage)
		d = float(sides[f].mon().base_stat(def_key)) * _stage_mult(d_stage)
		# Re-apply the non-stage modifiers by scaling from the plain value.
		a *= float(_live_stat(i, atk_key)) / maxf(1.0, float(sides[i].mon().base_stat(atk_key)) * _stage_mult(int(sides[i].stages.get(atk_key, 0))))
		d *= float(_live_stat(f, def_key)) / maxf(1.0, float(sides[f].mon().base_stat(def_key)) * _stage_mult(int(sides[f].stages.get(def_key, 0))))
	else:
		a = float(_live_stat(i, atk_key))
		d = float(_live_stat(f, def_key, spec["ignore_target_stages"]))

	var damage: float = floor(floor(floor(2.0 * float(user.level) / 5.0 + 2.0) * power * a / maxf(1.0, d)) / 50.0) + 2.0

	if crit:
		damage *= 1.5
	if user.types().has(mtype):
		damage *= 2.0 if ab == "ADAPTABILITY" else 1.5
	damage *= eff
	if eff > 1.0 and ab == "TINTEDLENS":
		pass
	if eff < 1.0 and ab == "TINTEDLENS":
		damage *= 2.0
	if eff > 1.0 and target.ability_id in ["FILTER", "SOLIDROCK", "PRISMARMOR"]:
		damage *= 0.75
	if user.status == "burn" and category == "Physical" and ab != "GUTS":
		pass  # already folded into the attack stat
	if weather == "sun":
		if mtype == "FIRE":
			damage *= 1.5
		elif mtype == "WATER":
			damage *= 0.5
	elif weather == "rain":
		if mtype == "WATER":
			damage *= 1.5
		elif mtype == "FIRE":
			damage *= 0.5
	if not crit:
		if category == "Physical" and int(sides[f].cond.get("reflect", 0)) > 0:
			damage *= 0.5
		if category == "Special" and int(sides[f].cond.get("light_screen", 0)) > 0:
			damage *= 0.5
		if int(sides[f].cond.get("veil", 0)) > 0:
			damage *= 0.5
	if target.ability_id == "THICKFAT" and mtype in ["FIRE", "ICE"]:
		damage *= 0.5
	if target.ability_id == "HEATPROOF" and mtype == "FIRE":
		damage *= 0.5
	if target.ability_id == "MULTISCALE" and target.hp_fraction() >= 1.0:
		damage *= 0.5
	if user.held_item == "LIFEORB":
		damage *= 1.3
	damage *= stream.randf_range(0.85, 1.0)

	var final: int = maxi(1, int(damage))
	if spec["cant_faint"]:
		final = mini(final, maxi(0, target.hp - 1))
	if target.ability_id == "STURDY" and target.hp_fraction() >= 1.0 and final >= target.hp:
		final = target.hp - 1
		_say("%s endured with Sturdy." % target.short(), "sturdy", {"side": f}, Chronicle.STATUS)
	if target.held_item == "FOCUSSASH" and target.hp_fraction() >= 1.0 and final >= target.hp:
		final = target.hp - 1
		target.held_item = ""
		_say("%s hung on with its Focus Sash." % target.short(), "focus_sash",
			{"side": f}, Chronicle.STATUS)

	var descriptor: String = "critical hit" if crit else ""
	var dealt: int = _deal_damage(i, f, final, descriptor, eff, spec["bypass_sub"])
	sides[f].last_damage_taken = dealt
	sides[f].last_damage_category = category.to_lower()

	if dealt > 0 and not user.is_fainted():
		if user.held_item == "SHELLBELL":
			var bell: int = user.heal(maxi(1, int(float(dealt) / 8.0)))
			if bell > 0:
				_say("%s's Shell Bell restored %d HP." % [user.short(), bell],
					"shell_bell", {"side": i, "heal": bell}, Chronicle.DAMAGE)
		if user.held_item == "LIFEORB" and user.ability_id != "MAGICGUARD":
			var orb: int = maxi(1, int(float(user.max_hp()) / 10.0))
			user.take_damage(orb)
			_say("%s was hurt by its Life Orb (%d)." % [user.short(), orb],
				"life_orb", {"side": i, "damage": orb}, Chronicle.DAMAGE)
			if user.is_fainted():
				_handle_faint(i, f)
				return dealt

	# Contact side effects on the attacker.
	if spec["contact"] and dealt > 0 and not user.is_fainted():
		_contact_effects(i, f)
	return dealt


func _deal_damage(i: int, f: int, amount: int, descriptor: String, eff: float, bypass_sub: bool) -> int:
	var target: PokemonInstance = sides[f].mon()
	if target == null or amount <= 0:
		return 0

	var sub: int = int(sides[f].vol.get("substitute", 0))
	if sub > 0 and not bypass_sub:
		var absorbed: int = mini(sub, amount)
		sides[f].vol["substitute"] = sub - absorbed
		var msg: String = "The substitute absorbed %d damage." % absorbed
		if int(sides[f].vol["substitute"]) <= 0:
			msg += " The substitute broke."
		_say(msg, "substitute_hit", {"side": f, "damage": absorbed}, Chronicle.DAMAGE)
		return 0

	var dealt: int = target.take_damage(amount)
	sides[f].vol["took_damage_this_turn"] = true
	sides[f].damage_taken += dealt
	sides[f].last_attacker = i
	if i >= 0 and i < sides.size():
		sides[i].damage_dealt += dealt
	var eff_word: String = ""
	if eff > 1.5:
		eff_word = " It is super effective!"
	elif eff > 1.0:
		eff_word = " It is super effective."
	elif eff < 1.0 and eff > 0.0:
		eff_word = " It is not very effective."
	var crit_word: String = " A %s!" % descriptor if descriptor != "" else ""
	_say("%s took %d damage (%d/%d).%s%s" % [target.short(), dealt, target.hp,
		target.max_hp(), crit_word, eff_word], "damage",
		{"side": f, "damage": dealt, "effectiveness": eff, "descriptor": descriptor},
		Chronicle.DAMAGE)

	if target.is_fainted():
		_handle_faint(f, i)
	return dealt


func _contact_effects(i: int, f: int) -> void:
	var attacker: PokemonInstance = sides[i].mon()
	var defender: PokemonInstance = sides[f].mon()
	if defender == null or attacker == null:
		return
	if defender.held_item == "ROCKYHELMET":
		var helm: int = maxi(1, int(float(attacker.max_hp()) / 6.0))
		attacker.take_damage(helm)
		_say("%s was hurt by the Rocky Helmet (%d)." % [attacker.short(), helm],
			"rocky_helmet", {"side": i, "damage": helm}, Chronicle.DAMAGE)
		if attacker.is_fainted():
			_handle_faint(i, f)
			return

	match defender.ability_id:
		"STATIC":
			if stream.chance(0.3):
				_apply_status(i, "paralysis", "Static")
		"FLAMEBODY":
			if stream.chance(0.3):
				_apply_status(i, "burn", "Flame Body")
		"POISONPOINT":
			if stream.chance(0.3):
				_apply_status(i, "poison", "Poison Point")
		"EFFECTSPORE":
			if stream.chance(0.3):
				_apply_status(i, ["poison", "paralysis", "sleep"][stream.randi_range(0, 2)], "Effect Spore")
		"ROUGHSKIN", "IRONBARBS", "_ability_only":
			var dmg: int = maxi(1, int(float(attacker.max_hp()) / 8.0))
			attacker.take_damage(dmg)
			_say("%s was hurt by %s (%d)." % [attacker.short(),
				Dex.ability_name(defender.ability_id), dmg], "ability_recoil",
				{"side": i, "damage": dmg}, Chronicle.DAMAGE)
			if attacker.is_fainted():
				_handle_faint(i, f)


## Everything that happens after damage lands: recoil, drain, secondaries.
func _after_hit_effects(i: int, f: int, mid: String, spec: Dictionary,
		m: Dictionary, damage_done: int) -> void:
	var user: PokemonInstance = sides[i].mon()
	var target: PokemonInstance = sides[f].mon()
	if user == null:
		return

	if spec["drain"] > 0.0 and damage_done > 0:
		var allowed: bool = not spec["drain_needs_sleep"] or (target != null and target.status == "sleep")
		if allowed:
			var healed: int = user.heal(maxi(1, int(float(damage_done) * spec["drain"])))
			_say("%s drained %d HP." % [user.short(), healed], "drain",
				{"side": i, "heal": healed}, Chronicle.DAMAGE)

	if spec["recoil"] > 0.0 and damage_done > 0 and user.ability_id != "ROCKHEAD":
		var recoil: int = maxi(1, int(float(damage_done) * spec["recoil"]))
		user.take_damage(recoil)
		_say("%s is hit by recoil (%d)." % [user.short(), recoil], "recoil",
			{"side": i, "damage": recoil}, Chronicle.DAMAGE)
		if user.is_fainted():
			_handle_faint(i, f)
			return

	if spec["self_faint"]:
		user.take_damage(user.hp)
		_say("%s fainted from the blast." % user.short(), "self_faint", {"side": i}, Chronicle.FAINT)
		_handle_faint(i, f)
		return

	if damage_done <= 0 or target == null or target.is_fainted():
		if spec["only_if_target_faints"] and target != null and target.is_fainted():
			for ch in spec["stat_changes"]:
				if String(ch["who"]) == "user":
					_change_stage(i, String(ch["stat"]), int(ch["delta"]), Dex.move_name(mid))
		_post_move_bookkeeping(i, mid, spec)
		return

	# Secondary effects roll against EffectChance (0 means "always" for status
	# moves, and Essentials treats 0 on a damaging move as no secondary at all
	# unless the function code has no chance field - we use 100 for those).
	var chance: int = int(m.get("effect_chance", 0))
	var roll_ok: bool = true
	if chance > 0:
		roll_ok = stream.randi_range(1, 100) <= chance
	if roll_ok and target.ability_id != "SHIELDDUST":
		if spec["status"] != "" and not spec["only_if_target_faints"]:
			_apply_status(f, String(spec["status"]), Dex.move_name(mid))
		if spec["confuse"]:
			_apply_confusion(f, Dex.move_name(mid))
		if spec["flinch"]:
			sides[f].vol["flinch"] = true
			_say("%s flinched." % target.short(), "flinch_set", {"side": f}, Chronicle.STATUS)
		if spec["attract"]:
			sides[f].vol["attract"] = true
		if not spec["only_if_target_faints"]:
			for ch in spec["stat_changes"]:
				var who: int = i if String(ch["who"]) == "user" else f
				_change_stage(who, String(ch["stat"]), int(ch["delta"]), Dex.move_name(mid))

	if spec["bind"]:
		sides[f].vol["bind"] = stream.randi_range(4, 5)
		_say("%s was trapped." % target.short(), "bind", {"side": f}, Chronicle.STATUS)
	if spec["trap"]:
		sides[f].vol["trapped"] = true
	if spec["leech_seed"] and not target.types().has("GRASS"):
		sides[f].vol["leech_seed"] = true
		_say("%s was seeded." % target.short(), "leech_seed", {"side": f}, Chronicle.STATUS)
	if spec["switch_out"] == "target" and sides[f].alive().size() > 1:
		var repl: int = _best_replacement(f)
		if repl >= 0 and repl != sides[f].active:
			_do_switch(f, repl, true)
	elif spec["switch_out"] == "user" and sides[i].alive().size() > 1:
		var repl2: int = _best_replacement(i)
		if repl2 >= 0 and repl2 != sides[i].active:
			_do_switch(i, repl2, true)

	if user.ability_id == "MOXIE" and target.is_fainted():
		_change_stage(i, "atk", 1, "Moxie")

	_post_move_bookkeeping(i, mid, spec)


func _post_move_bookkeeping(i: int, mid: String, spec: Dictionary) -> void:
	var s: Combatant = sides[i]
	if spec["recharge"]:
		s.vol["recharge"] = true
	if spec["lock_turns"] > 0:
		if String(s.vol.get("locked", "")) == mid:
			s.vol["lock_turns"] = int(s.vol["lock_turns"]) - 1
			if int(s.vol["lock_turns"]) <= 0:
				s.vol["locked"] = ""
				if spec["confuse_after_lock"]:
					_apply_confusion(i, "fatigue")
		else:
			s.vol["locked"] = mid
			s.vol["lock_turns"] = stream.randi_range(1, 2) if spec["confuse_after_lock"] else 4
	if spec["ramp_power"]:
		s.vol["rollout"] = int(s.vol.get("rollout", 0)) + 1
		s.vol["curl"] = false
	else:
		s.vol["rollout"] = 0


# ------------------------------------------------------------- status moves
func _apply_status_move(i: int, mid: String, spec: Dictionary) -> void:
	var f: int = _foe(i)
	var user: PokemonInstance = sides[i].mon()
	var target: PokemonInstance = sides[f].mon()
	var did_something: bool = false

	if not spec["recognized"] and spec["stat_changes"].is_empty() and spec["status"] == "":
		_say("But nothing happened.", "unimplemented",
			{"side": i, "move": mid, "func": spec["func"]})
		return

	# Accuracy applies to status moves aimed at the foe.
	var m: Dictionary = Dex.get_move(mid)
	var targets_foe: bool = spec["status"] != "" or spec["confuse"] or spec["leech_seed"] \
		or spec["bind"] or spec["trap"] or spec["attract"] or spec["switch_out"] == "target"
	for ch in spec["stat_changes"]:
		if String(ch["who"]) == "target":
			targets_foe = true
	if targets_foe and not _accuracy_check(i, mid, m, spec):
		_say("%s's %s missed." % [user.short(), Dex.move_name(mid)], "miss", {"side": i})
		return
	if targets_foe and target != null and spec["powder"] and target.types().has("GRASS"):
		_say("It had no effect on %s." % target.short(), "immune", {"side": f})
		return

	if spec["status"] != "" and target != null:
		if _apply_status(f, String(spec["status"]), Dex.move_name(mid)):
			did_something = true
	if spec["confuse"] and target != null:
		if _apply_confusion(f if spec["confuse_who"] == "target" else i, Dex.move_name(mid)):
			did_something = true
	for ch in spec["stat_changes"]:
		var who: int = i if String(ch["who"]) == "user" else f
		if _change_stage(who, String(ch["stat"]), int(ch["delta"]), Dex.move_name(mid)):
			did_something = true

	if spec["heal_frac"] > 0.0:
		var healed: int = user.heal(int(float(user.max_hp()) * spec["heal_frac"]))
		did_something = healed > 0
		_say("%s recovered %d HP." % [user.short(), healed], "heal",
			{"side": i, "heal": healed}, Chronicle.DAMAGE)
	if spec["heal_weather"]:
		var frac: float = 0.5
		if weather == "sun":
			frac = 0.667
		elif weather != "":
			frac = 0.25
		var h2: int = user.heal(int(float(user.max_hp()) * frac))
		did_something = h2 > 0
		_say("%s recovered %d HP." % [user.short(), h2], "heal",
			{"side": i, "heal": h2}, Chronicle.DAMAGE)
	if spec["rest"]:
		user.hp = user.max_hp()
		user.status = "sleep"
		user.status_counter = 2
		did_something = true
		_say("%s went to sleep and became healthy." % user.short(), "rest",
			{"side": i}, Chronicle.STATUS)
	if spec["belly_drum"]:
		if user.hp_fraction() > 0.5:
			user.take_damage(int(float(user.max_hp()) * 0.5))
			sides[i].stages["atk"] = 6
			did_something = true
			_say("%s maximised its Attack." % user.short(), "belly_drum",
				{"side": i}, Chronicle.STATUS)
	if spec["pain_split"] and target != null:
		var avg: int = int((user.hp + target.hp) / 2)
		user.hp = clampi(avg, 0, user.max_hp())
		target.hp = clampi(avg, 0, target.max_hp())
		did_something = true
		_say("The pain was split (both to %d)." % avg, "pain_split", {}, Chronicle.DAMAGE)
	if spec["substitute"]:
		if user.hp_fraction() > 0.25 and int(sides[i].vol.get("substitute", 0)) == 0:
			var cost: int = int(float(user.max_hp()) * 0.25)
			user.take_damage(cost)
			sides[i].vol["substitute"] = cost
			did_something = true
			_say("%s put up a substitute." % user.short(), "substitute", {"side": i}, Chronicle.STATUS)
	if spec["protect"]:
		var streak: int = int(sides[i].vol.get("protect_streak", 0))
		if stream.randf() < pow(0.5, float(streak)):
			sides[i].vol["protect"] = true
			sides[i].vol["protect_streak"] = streak + 1
			did_something = true
			_say("%s braced itself." % user.short(), "protect", {"side": i}, Chronicle.STATUS)
	if spec["weather"] != "":
		_set_weather(String(spec["weather"]), 5, Dex.move_name(mid))
		did_something = true
	if spec["screen"] != "":
		sides[i].cond[String(spec["screen"])] = 5
		did_something = true
		_say("%s raised a screen." % sides[i].label, "screen",
			{"side": i, "screen": spec["screen"]}, Chronicle.STATUS)
	if spec["remove_screens"]:
		for key in ["reflect", "light_screen", "veil"]:
			sides[f].cond[key] = 0
		did_something = true
	if spec["hazard"] != "":
		var key2: String = String(spec["hazard"])
		sides[f].cond[key2] = int(sides[f].cond.get(key2, 0)) + 1
		did_something = true
		_say("Hazards were scattered around %s." % sides[f].label, "hazard_set",
			{"side": f, "hazard": key2}, Chronicle.STATUS)
	if spec["leech_seed"] and target != null and not target.types().has("GRASS"):
		sides[f].vol["leech_seed"] = true
		did_something = true
		_say("%s was seeded." % target.short(), "leech_seed", {"side": f}, Chronicle.STATUS)
	if spec["bind"] and target != null:
		sides[f].vol["bind"] = stream.randi_range(4, 5)
		did_something = true
	if spec["trap"] and target != null:
		sides[f].vol["trapped"] = true
		did_something = true
	if spec["attract"] and target != null:
		sides[f].vol["attract"] = true
		did_something = true
	if spec["heal_each_turn"]:
		sides[i].vol["heal_each_turn"] = true
		did_something = true
	if spec["lock_on"]:
		sides[i].vol["lock_on"] = true
		did_something = true
	if spec["negate_evasion"]:
		sides[f].stages["eva"] = 0
		did_something = true
	if spec["crit_stage"] >= 2:
		sides[i].vol["focus_energy"] = true
		did_something = true
	if spec["curl"]:
		sides[i].vol["curl"] = true
	if spec["party_cure"]:
		for p in sides[i].party:
			p.status = ""
			p.status_counter = 0
		did_something = true
		_say("%s's party was cured." % sides[i].label, "party_cure", {"side": i}, Chronicle.STATUS)
	if spec["switch_out"] == "target" and sides[f].alive().size() > 1:
		var repl: int = _best_replacement(f)
		if repl >= 0 and repl != sides[f].active:
			_do_switch(f, repl, true)
			did_something = true
	if spec["self_hp_cost"] > 0.0 and not spec["substitute"] and not spec["belly_drum"]:
		user.take_damage(int(float(user.max_hp()) * spec["self_hp_cost"]))
		if user.is_fainted():
			_handle_faint(i, f)
			return

	if not did_something:
		_say("But it failed.", "fail", {"side": i, "move": mid})


func _apply_status(i: int, kind: String, source: String) -> bool:
	var p: PokemonInstance = sides[i].mon()
	if p == null or p.is_fainted():
		return false
	if p.status != "":
		return false
	var t: Array = p.types()
	match kind:
		"burn":
			if t.has("FIRE") or p.ability_id in ["WATERVEIL", "WATERBUBBLE"]:
				return false
		"freeze":
			if t.has("ICE") or p.ability_id == "MAGMAARMOR" or weather == "sun":
				return false
		"paralysis":
			if t.has("ELECTRIC") or p.ability_id == "LIMBER":
				return false
		"poison", "toxic":
			if t.has("POISON") or t.has("STEEL") or p.ability_id == "IMMUNITY":
				return false
		"sleep":
			if p.ability_id in ["INSOMNIA", "VITALSPIRIT"]:
				return false
	if p.ability_id == "COMATOSE" or int(sides[i].cond.get("safeguard", 0)) > 0:
		return false

	p.status = kind
	p.status_counter = stream.randi_range(2, 4) if kind == "sleep" else (1 if kind == "toxic" else 0)
	_say("%s was afflicted with %s (%s)." % [p.short(), kind, source], "status_applied",
		{"side": i, "status": kind, "source": source}, Chronicle.STATUS)
	return true


func _apply_confusion(i: int, source: String) -> bool:
	var p: PokemonInstance = sides[i].mon()
	if p == null or p.is_fainted() or p.ability_id == "OWNTEMPO":
		return false
	if int(sides[i].vol.get("confusion", 0)) > 0:
		return false
	sides[i].vol["confusion"] = stream.randi_range(2, 5)
	_say("%s became confused (%s)." % [p.short(), source], "confused",
		{"side": i, "source": source}, Chronicle.STATUS)
	return true


func _change_stage(i: int, stat: String, delta: int, source: String) -> bool:
	if delta == 0 or not STAGE_KEYS.has(stat):
		return false
	var p: PokemonInstance = sides[i].mon()
	if p == null or p.is_fainted():
		return false
	if delta < 0:
		match p.ability_id:
			"CLEARBODY", "WHITESMOKE", "FULLMETALBODY":
				return false
			"KEENEYE":
				if stat == "acc":
					return false
			"HYPERCUTTER":
				if stat == "atk":
					return false
			"BIGPECKS":
				if stat == "def":
					return false
	var cur: int = int(sides[i].stages.get(stat, 0))
	if p.ability_id == "SIMPLE":
		delta *= 2
	if p.ability_id == "CONTRARY":
		delta = -delta
	var next: int = clampi(cur + delta, -6, 6)
	if next == cur:
		_say("%s's %s cannot go %s." % [p.short(), stat.to_upper(),
			"higher" if delta > 0 else "lower"], "stage_capped",
			{"side": i, "stat": stat}, Chronicle.STATUS)
		return false
	sides[i].stages[stat] = next
	var word: String = "rose" if delta > 0 else "fell"
	var amount: String = "" if absi(delta) == 1 else (" sharply" if absi(delta) == 2 else " drastically")
	_say("%s's %s %s%s (%s)." % [p.short(), stat.to_upper(), word, amount, source],
		"stage_change", {"side": i, "stat": stat, "delta": delta, "value": next},
		Chronicle.STATUS)
	if p.ability_id == "DEFIANT" and delta < 0:
		sides[i].stages["atk"] = clampi(int(sides[i].stages.get("atk", 0)) + 2, -6, 6)
	return true


# --------------------------------------------------------------- end of turn
func _end_of_turn() -> void:
	# Weather residual.
	if weather != "":
		weather_turns -= 1
		for i in _living_indices():
			var p: PokemonInstance = sides[i].mon()
			if p == null or p.is_fainted():
				continue
			var dmg: int = 0
			if weather == "sandstorm" and not _weather_immune(p, SANDSTORM_IMMUNE):
				dmg = maxi(1, int(float(p.max_hp()) / 16.0))
			elif weather == "hail" and not _weather_immune(p, HAIL_IMMUNE):
				dmg = maxi(1, int(float(p.max_hp()) / 16.0))
			if p.ability_id in ["OVERCOAT", "MAGICGUARD", "SANDVEIL", "SNOWCLOAK",
					"SANDFORCE", "SANDRUSH", "ICEBODY"]:
				dmg = 0
			if dmg > 0:
				p.take_damage(dmg)
				_say("%s is buffeted by the %s (%d)." % [p.short(), weather, dmg],
					"weather_damage", {"side": i, "damage": dmg}, Chronicle.DAMAGE)
				if p.is_fainted():
					_handle_faint(i, _foe(i))
			if p.ability_id == "DRYSKIN" and weather == "rain":
				p.heal(maxi(1, int(float(p.max_hp()) / 8.0)))
			if p.ability_id == "SOLARPOWER" and weather == "sun":
				p.take_damage(maxi(1, int(float(p.max_hp()) / 8.0)))
		if weather_turns <= 0:
			_say("The %s subsided." % weather, "weather_end", {}, Chronicle.STATUS)
			weather = ""

	for i in _living_indices():
		var s: Combatant = sides[i]
		var p: PokemonInstance = s.mon()
		if p == null or p.is_fainted():
			continue
		var magic_guard: bool = p.ability_id == "MAGICGUARD"

		match p.held_item:
			"LEFTOVERS":
				var lo: int = p.heal(maxi(1, int(float(p.max_hp()) / 16.0)))
				if lo > 0:
					_say("%s restored %d HP with its Leftovers." % [p.short(), lo],
						"leftovers", {"side": i, "heal": lo}, Chronicle.DAMAGE)
			"BLACKSLUDGE":
				if p.types().has("POISON"):
					p.heal(maxi(1, int(float(p.max_hp()) / 16.0)))
				elif not magic_guard:
					var bs: int = maxi(1, int(float(p.max_hp()) / 8.0))
					p.take_damage(bs)
					_say("%s was hurt by the Black Sludge (%d)." % [p.short(), bs],
						"black_sludge", {"side": i, "damage": bs}, Chronicle.DAMAGE)
					if p.is_fainted():
						_handle_faint(i, _foe(i))
						continue

		if bool(s.vol.get("heal_each_turn", false)):
			var h: int = p.heal(maxi(1, int(float(p.max_hp()) / 16.0)))
			if h > 0:
				_say("%s recovered %d HP." % [p.short(), h], "residual_heal",
					{"side": i, "heal": h}, Chronicle.DAMAGE)

		if not magic_guard:
			match p.status:
				"burn":
					var d: int = maxi(1, int(float(p.max_hp()) / 16.0))
					p.take_damage(d)
					_say("%s is hurt by its burn (%d)." % [p.short(), d], "status_damage",
						{"side": i, "damage": d, "status": "burn"}, Chronicle.DAMAGE)
				"poison":
					var d2: int = maxi(1, int(float(p.max_hp()) / 8.0))
					if p.ability_id == "POISONHEAL":
						p.heal(d2)
					else:
						p.take_damage(d2)
						_say("%s is hurt by poison (%d)." % [p.short(), d2], "status_damage",
							{"side": i, "damage": d2, "status": "poison"}, Chronicle.DAMAGE)
				"toxic":
					p.status_counter = mini(15, p.status_counter + 1)
					var d3: int = maxi(1, int(float(p.max_hp()) * float(p.status_counter) / 16.0))
					p.take_damage(d3)
					_say("%s is hurt badly by poison (%d)." % [p.short(), d3], "status_damage",
						{"side": i, "damage": d3, "status": "toxic"}, Chronicle.DAMAGE)
			if p.is_fainted():
				_handle_faint(i, _foe(i))
				continue

		if bool(s.vol.get("leech_seed", false)) and not magic_guard:
			var drain: int = maxi(1, int(float(p.max_hp()) / 8.0))
			var taken: int = p.take_damage(drain)
			var other: PokemonInstance = sides[_foe(i)].mon()
			if other != null:
				other.heal(taken)
			_say("%s's health was sapped by leech seed (%d)." % [p.short(), taken],
				"leech", {"side": i, "damage": taken}, Chronicle.DAMAGE)
			if p.is_fainted():
				_handle_faint(i, _foe(i))
				continue

		if int(s.vol.get("bind", 0)) > 0 and not magic_guard:
			s.vol["bind"] = int(s.vol["bind"]) - 1
			var bd: int = maxi(1, int(float(p.max_hp()) * float(s.vol.get("bind_damage", 0.125))))
			p.take_damage(bd)
			_say("%s is hurt by the bind (%d)." % [p.short(), bd], "bind_damage",
				{"side": i, "damage": bd}, Chronicle.DAMAGE)
			if p.is_fainted():
				_handle_faint(i, _foe(i))
				continue

		if p.ability_id == "SPEEDBOOST":
			_change_stage(i, "spe", 1, "Speed Boost")

		for key in ["reflect", "light_screen", "veil"]:
			if int(s.cond.get(key, 0)) > 0:
				s.cond[key] = int(s.cond[key]) - 1

		if not bool(s.vol.get("protect", false)):
			s.vol["protect_streak"] = 0


func _weather_immune(p: PokemonInstance, immune_types: PackedStringArray) -> bool:
	for t in p.types():
		if immune_types.has(String(t)):
			return true
	return false


# ------------------------------------------------------------------- fainting
func _handle_faint(fainted_side: int, victor_side: int) -> void:
	var s: Combatant = sides[fainted_side]
	var p: PokemonInstance = s.mon()
	if p == null or not p.is_fainted():
		return
	p.status = ""
	p.status_counter = 0
	Chronicle.write(Chronicle.FAINT, "faint",
		"%s's %s fainted (battle #%d, turn %d)." % [
			s.label, Dex.species_name(p.species_id), battle_id, turn],
		{"battle": battle_id, "turn": turn, "uid": p.uid, "side": fainted_side,
			"species": p.species_id, "level": p.level,
			"felled_by": sides[victor_side].entity_id if victor_side >= 0
				and victor_side < sides.size() else -1},
		participant_ids())
	transcript.append("%s fainted." % p.short())

	if victor_side >= 0 and victor_side < sides.size():
		_award_experience(victor_side, fainted_side, p)
		sides[victor_side].kos_dealt += 1
		var winner_mon: PokemonInstance = sides[victor_side].mon()
		if winner_mon != null and not winner_mon.is_fainted():
			winner_mon.kos_dealt += 1

	if s.has_usable():
		var repl: int = _best_replacement(fainted_side)
		if repl >= 0:
			_do_switch(fainted_side, repl, true)
	else:
		s.defeated = true
		# Whoever removed this participant is on the hook for the spoils if the
		# participant was one of the two who opened the fight.
		if victor_side >= 0 and victor_side < sides.size():
			last_ko_by = sides[victor_side].entity_id
		Chronicle.write(Chronicle.BATTLE, "downed",
			"%s can no longer battle (battle #%d)." % [s.label, battle_id],
			{"battle": battle_id, "entity": s.entity_id,
				"original": s.is_original, "by": last_ko_by}, participant_ids())
		if s.is_original:
			loser_index = fainted_side


func _award_experience(victor_side: int, fainted_side: int, fainted: PokemonInstance) -> void:
	var s: Combatant = sides[victor_side]
	var base_exp: int = int(Dex.get_species(fainted.species_id).get("base_exp", 60))
	var bonus: float = 1.0 if sides[fainted_side].is_wild else Cfg.trainer_exp_bonus
	var participants: Array = []
	for p in s.party:
		if s.participants.has(p.uid) and not p.is_fainted():
			participants.append(p)
	if participants.is_empty():
		var active: PokemonInstance = s.mon()
		if active != null and not active.is_fainted():
			participants.append(active)
	if participants.is_empty():
		return
	var share: int = maxi(1, int(float(base_exp * fainted.level) / 5.0 * bonus / float(participants.size())))
	for p in participants:
		var report: Dictionary = p.gain_experience(share, stream)
		exp_awarded[p.uid] = int(exp_awarded.get(p.uid, 0)) + share
		if not report["levels"].is_empty() or report["evolved"] != "" \
				or not report["moves_learned"].is_empty():
			growth_reports.append({"uid": p.uid, "report": report})
			var bits: PackedStringArray = []
			if not report["levels"].is_empty():
				bits.append("reached Lv%d" % int(report["levels"][-1]))
			for mv in report["moves_learned"]:
				bits.append("learned %s" % Dex.move_name(String(mv)))
			for mv in report["moves_forgotten"]:
				bits.append("forgot %s" % Dex.move_name(String(mv)))
			if report["evolved"] != "":
				var parts: PackedStringArray = String(report["evolved"]).split(">")
				bits.append("evolved into %s" % Dex.species_name(parts[1]))
			Chronicle.write(Chronicle.GROWTH, "growth",
				"%s's %s gained %d exp and %s." % [s.label,
					Dex.species_name(p.species_id), share, ", ".join(bits)],
				{"battle": battle_id, "uid": p.uid, "exp": share, "report": report},
				[s.entity_id])
		elif Cfg.log_battle_turns:
			Chronicle.write(Chronicle.GROWTH, "exp",
				"%s's %s gained %d exp." % [s.label, Dex.species_name(p.species_id), share],
				{"battle": battle_id, "uid": p.uid, "exp": share}, [s.entity_id])


# --------------------------------------------------------------------- result
## Close the fight and work out who gets what.
##
## The loser is the original who went down. The victor is whoever landed the
## final knockout on them - which may be the other original, or may be an
## interjector who arrived late and took the kill. That is deliberate: it makes
## waiting at the edge of someone else's fight a real strategy, and it is the
## single richest thing the network has to learn about.
func _finish(reason: String) -> Dictionary:
	if finished:
		return result_cache
	finished = true
	_refresh_defeated()

	if loser_index < 0:
		# Timed out or everyone but one dropped: the original in worse shape loses.
		var worst: int = -1
		var worst_frac: float = 1e9
		for i in sides.size():
			if not sides[i].is_original:
				continue
			var frac: float = sides[i].total_hp_fraction()
			if sides[i].defeated:
				frac = -1.0
			if frac < worst_frac:
				worst_frac = frac
				worst = i
		loser_index = worst

	var loser_id: int = sides[loser_index].entity_id if loser_index >= 0 else -1
	var victor_id: int = last_ko_by
	if victor_id == loser_id or victor_id < 0:
		# Nobody claimed the kill (a timeout, or a self-destruct): the healthiest
		# other original takes it.
		victor_id = -1
		var best_frac: float = -1.0
		for i in sides.size():
			if i == loser_index or sides[i].defeated:
				continue
			var frac2: float = sides[i].total_hp_fraction()
			if sides[i].is_original:
				frac2 += 0.5
			if frac2 > best_frac:
				best_frac = frac2
				victor_id = sides[i].entity_id
	winner = index_of_entity(victor_id)

	for c in sides:
		for p in c.party:
			if c.entity_id == victor_id:
				p.battles_won += 1
			elif c.entity_id == loser_id:
				p.battles_lost += 1

	var rows: Array = []
	for c in sides:
		rows.append({
			"id": c.entity_id, "label": c.label, "original": c.is_original,
			"joined_turn": c.joined_turn, "defeated": c.defeated,
			"is_wild": c.is_wild, "survivors": c.alive().size(),
			"damage_dealt": c.damage_dealt, "damage_taken": c.damage_taken,
			"kos": c.kos_dealt, "party": _party_summary(c),
		})

	result_cache = {
		"battle": battle_id,
		"round": round_index,
		"reason": reason,
		"turns": turn,
		"weather": weather,
		"loser": loser_id,
		"victor": victor_id,
		"last_ko_by": last_ko_by,
		"participants": rows,
		"participant_ids": participant_ids(),
		"interjectors": sides.size() - 2,
		"transcript": transcript,
		"exp": exp_awarded,
		"growth": growth_reports,
		"help_calls": help_calls,
	}

	var victor_label: String = "nobody"
	var vi: int = index_of_entity(victor_id)
	if vi >= 0:
		victor_label = sides[vi].label
	var loser_label: String = "nobody"
	if loser_index >= 0:
		loser_label = sides[loser_index].label
	var stolen_note: String = ""
	if vi >= 0 and not sides[vi].is_original:
		stolen_note = " - the kill was taken by an interjector"

	Chronicle.write(Chronicle.BATTLE, "end",
		"Battle #%d ended after %d turns: %s put down %s%s (%d in the fight, %s)." % [
			battle_id, turn, victor_label, loser_label, stolen_note,
			sides.size(), reason],
		result_cache, participant_ids())
	return result_cache


func result() -> Dictionary:
	return result_cache
