class_name GameDirector
extends Node3D
## Runs the death game.
##
## Owns the arena, the roster, the round clock and every battle. Agents ask it
## for things (start a fight, deliver a message) and it decides what actually
## happens, applies the consequences, pays out the reward signals that train the
## agents, and writes the whole thing to the Chronicle.
##
## Round structure:
##   round 1        grace period - no attacks, but sensing, movement and
##                  information exchange (truthful or not) are all live
##   rounds 2..9    a wave of Rampaging Wild Pokemon spawns at round start;
##                  their count and their BST band both climb each round
##   round 10       the final tribulation: a full wave, plus the plague, which
##                  turns a fraction of every surviving party feral
##   after round 10 everyone still standing wins

signal round_changed(index: int, phase: String)
signal roster_changed()
signal battle_resolved(result: Dictionary)
signal run_finished(report: Dictionary)
signal generation_started(index: int)

enum Phase { BOOT, ROUND, INTERMISSION, EPILOGUE, DONE }

const WILD_ID_BASE: int = 100000

var world: VoxelWorld
var trainers: Array[TrainerAgent] = []
var wilds: Array[WildAgent] = []

var phase: int = Phase.BOOT
var round_index: int = 0
var round_timer: float = 0.0
var round_length: float = 60.0
var elapsed: float = 0.0

var battles_run: int = 0
var _next_wild_id: int = WILD_ID_BASE
var _plague_fired: bool = false
var _leader_plague_fired: bool = false
var _stream: RandomStream
var _decision_accumulator: float = 0.0
var _step_accumulator: float = 0.0
var _decision_cursor: int = 0
var _report: Dictionary = {}

## Battles this frame, so one agent cannot be dragged into several at once.
var _busy: Dictionary = {}
## Every fight currently happening in the world.
var active_battles: Array = []
var interjections_total: int = 0
var kills_stolen_total: int = 0
var help_calls_total: int = 0
var pledges_total: int = 0
var pledges_broken_total: int = 0


func _ready() -> void:
	set_process(false)


# --------------------------------------------------------------------- setup
## Begin the whole training run. Called once; every subsequent game is started
## by _start_next_generation().
func start_run() -> void:
	if Cfg.training_mode:
		# A thousand generations of per-decision movement logs would bury the
		# disk. The headline record stays complete; the firehose is silenced.
		for c in [Chronicle.MOVE, Chronicle.SENSE, Chronicle.TURN, Chronicle.DAMAGE]:
			Chronicle.set_muted(c, true)
	_begin_game()


func _begin_game() -> void:
	# Order matters: Rng.reset() derives a default run id from the seed, so the
	# generation-qualified name has to be applied after it.
	Rng.reset(Lineage.seed_for_generation(Lineage.generation))
	Cfg.run_id = "run_%d_g%04d" % [Lineage.master_seed, Lineage.generation]
	Chronicle.begin_run()
	Chronicle.write(Chronicle.LINEAGE, "game_begin",
		"Generation %d begins (pool of %d inherited genotypes, champion fitness %.1f)." % [
			Lineage.generation, Lineage.pool.size(), Lineage.champion_fitness],
		Lineage.summary())
	Chronicle.phase = "worldgen"
	_stream = Rng.named("director")

	world = VoxelWorld.new()
	world.name = "VoxelWorld"
	add_child(world)
	world.generate(Rng.named("worldgen"))

	_spawn_trainers()

	phase = Phase.INTERMISSION
	round_index = 0
	round_timer = 1.5
	round_length = Cfg.round_seconds
	battles_run = 0
	elapsed = 0.0
	_plague_fired = false
	_leader_plague_fired = false
	_next_wild_id = WILD_ID_BASE
	_decision_cursor = 0
	_decision_accumulator = 0.0
	_step_accumulator = 0.0
	set_process(true)
	generation_started.emit(Lineage.generation)
	roster_changed.emit()


func _spawn_trainers() -> void:
	Chronicle.phase = "init"
	var rng: RandomStream = Rng.named("spawn")
	var placed: Array = []
	for i in Cfg.trainer_count:
		var party: Array = []
		var count: int = rng.randi_range(Cfg.start_party_min, Cfg.start_party_max)
		for k in count:
			var level: int = rng.randi_range(Cfg.start_level_min, Cfg.start_level_max)
			# Starters are drawn from a mid BST band so nobody opens the game
			# holding a legendary, but the spread is wide enough to matter.
			var sid: String = Dex.random_species_near_bst(rng,
				rng.randf_range(300.0, 480.0), 70.0)
			party.append(PokemonInstance.create(sid, level, rng, "starter"))

		var agent := TrainerAgent.new()
		agent.name = "Trainer_%03d" % i
		add_child(agent)
		agent.setup(i, TrainerAgent.generate_name(i, rng), party, world, self, rng.fork(i * 31 + 5))

		# Inherit a brain from the previous generation. An empty genotype - the
		# whole pool in generation zero, and the immigrant slots after that -
		# leaves the freshly randomised brain in place.
		var inherited: Dictionary = Lineage.genotype_for(i)
		if not inherited.is_empty():
			if not agent.brain.load_genotype(inherited):
				push_warning("Lineage: genotype %d rejected; using a fresh brain." % i)
		agent.brain.generation = Lineage.generation
		agent.global_position = world.random_spawn_away_from(rng, placed, 6.0)
		placed.append(agent.global_position)
		trainers.append(agent)

		var species: PackedStringArray = []
		for p in party:
			species.append("%s Lv%d" % [Dex.species_name(p.species_id), p.level])
		Chronicle.write(Chronicle.SPAWN, "trainer",
			"%s enters the arena with %s." % [agent.display_name, ", ".join(species)],
			{
				"agent": i, "name": agent.display_name,
				"party": species,
				"party_power": snappedf(agent.party_power(), 0.1),
				"position": [snappedf(agent.global_position.x, 0.1),
					snappedf(agent.global_position.z, 0.1)],
				"genes": agent.brain.genome.as_dict(),
				"money": agent.money,
				"lineage": agent.brain.lineage_tag,
				"generation": agent.brain.generation,
			}, [i])

	Chronicle.write(Chronicle.WORLD, "roster",
		"%d simulated players initialised." % trainers.size(),
		{"count": trainers.size(), "rounds": Cfg.round_count})


# ------------------------------------------------------------------ main loop
## Frames only meter how fast the clock is turned; they never set the step size.
func _process(_frame_delta: float) -> void:
	if phase == Phase.DONE:
		return
	_step_accumulator += Cfg.time_scale
	var steps: int = int(_step_accumulator)
	_step_accumulator -= float(steps)
	for i in steps:
		if phase == Phase.DONE:
			return
		_advance(Cfg.SIM_STEP)


func _advance(delta: float) -> void:
	Chronicle.advance(delta)
	elapsed += delta
	_busy.clear()

	_advance_battles(delta)

	for t in trainers:
		if t.alive:
			t.advance(delta)
	for w in wilds:
		if w.alive:
			w.advance(delta)

	match phase:
		Phase.INTERMISSION:
			round_timer -= delta
			if round_timer <= 0.0:
				_begin_round(round_index + 1)
		Phase.ROUND:
			round_timer -= delta
			_run_decisions(delta)
			_check_leader_plague()
			_check_plague()
			if round_timer <= 0.0:
				_end_round()
		Phase.EPILOGUE:
			round_timer -= delta
			_run_decisions(delta)
			if round_timer <= 0.0:
				_finish()


func round_progress() -> float:
	if round_length <= 0.0:
		return 0.0
	return clampf(1.0 - round_timer / round_length, 0.0, 1.0)


func round_info() -> Dictionary:
	return {
		"index": round_index,
		"progress": round_progress(),
		"grace": round_index <= 1 and phase == Phase.ROUND,
		"plague": _plague_fired,
	}


# ------------------------------------------------------------------ battles
## Battles are live: each one takes a turn every Cfg.battle_turn_seconds, and
## anyone nearby can walk over and join while it is still running.
func _advance_battles(delta: float) -> void:
	if active_battles.is_empty():
		return
	var finished_now: Array = []
	for battle in active_battles:
		if battle.advance(delta):
			finished_now.append(battle)
	for battle in finished_now:
		active_battles.erase(battle)
		_settle_battle(battle)


## Close out every running fight - used when a round ends.
func _force_resolve_battles(reason: String) -> void:
	var running: Array = active_battles.duplicate()
	active_battles.clear()
	for battle in running:
		battle.force_resolve(reason)
		_settle_battle(battle)


func battle_position(battle_id: int) -> Vector3:
	for battle in active_battles:
		if battle.battle_id == battle_id:
			return battle.position
	return world.well_position() if world != null else Vector3.ZERO


## What `who` can make out of the nearest fight without being in it. Numbers
## here are impressions - how many bodies, roughly how far along - not the
## concrete state, which only joining (or believing somebody) provides.
func nearest_battle_for(who) -> Dictionary:
	var best: Dictionary = {}
	var best_d: float = 1e9
	for battle in active_battles:
		if battle.finished:
			continue
		var d: float = who.global_position.distance_to(battle.position)
		if d > Cfg.sense_radius or d >= best_d:
			continue
		if battle.has_participant(who.id):
			continue
		best_d = d
		var impression: Dictionary = battle.public_impression()
		var joined: bool = false

		# Only a participant sees real HP. Everyone else gets what they were
		# told, or a guess from the noise of it.
		var weakest: float = 0.5
		var prize: float = 0.4
		var danger: float = 0.5
		var grudge: float = 0.0
		var ally_calling: float = 0.0
		if who is TrainerAgent:
			var claim = who.brain.beliefs.recall(battle.battle_id, BeliefStore.BATTLE_CLAIM)
			if claim != null and typeof(claim) == TYPE_DICTIONARY:
				weakest = float((claim as Dictionary).get("weakest_hp", 0.5))
				joined = true
			for pid in impression["ids"]:
				var trust: float = who.brain.beliefs.trust_in(int(pid))
				grudge = maxf(grudge, maxf(0.0, -trust))
				if who.brain.beliefs.recall(int(pid), BeliefStore.INTENT_HELP) != null:
					ally_calling = maxf(ally_calling, clampf(0.5 + trust, 0.0, 1.0))
				var entity = entity_by_id(int(pid))
				if entity != null:
					prize = maxf(prize, clampf(entity.party_power() / 3000.0, 0.0, 1.0))
					danger = maxf(danger, clampf(entity.party_power()
						/ maxf(1.0, who.party_power()) - 1.0, 0.0, 1.0))

		best = {
			"id": battle.battle_id,
			"distance": d,
			"in_range": d <= Cfg.interject_range,
			"participants": int(impression["participants"]),
			"turn": int(impression["turn"]),
			"weakest_hp": weakest,
			"prize": prize,
			"danger": danger,
			"grudge": grudge,
			"ally_calling": ally_calling,
			"informed": joined,
		}
	return best


## An agent asks to join a fight already in progress.
func request_interjection(who, battle_id: int) -> bool:
	if who == null or not who.is_available():
		return false
	for battle in active_battles:
		if battle.battle_id != battle_id or battle.finished:
			continue
		if who.global_position.distance_to(battle.position) > Cfg.interject_range:
			return false
		if battle.has_participant(who.id):
			return false
		var joined: bool = battle.join({
			"label": who.display_name, "entity_id": who.id, "entity": who,
			"party": who.battle_party() if who is TrainerAgent else [who.mon],
			"is_wild": who is WildAgent,
			"policy": who.brain.battle_policy() if who is TrainerAgent else _wild_policy(),
		})
		if joined:
			interjections_total += 1
			who.begin_battle()
			if who is TrainerAgent:
				who.battle_ref = battle
				# Being here is the only way to learn what is actually going on.
				_record_observation(who, battle)
		return joined
	return false


## Write the true state of a fight into the joiner's beliefs. This is the point
## of the whole mechanic: hearsay about a battle is cheap and often wrong, and
## walking into it is what makes the information concrete.
func _record_observation(who: TrainerAgent, battle) -> void:
	var state: Dictionary = battle.observed_state(who.id)
	var weakest: float = 1.0
	for row in state["participants"]:
		weakest = minf(weakest, float(row["hp"]))
		var pid: int = int(row["id"])
		if pid == who.id:
			continue
		who.brain.beliefs.observe(pid, BeliefStore.PARTY_SIZE, int(row["party"]),
			Chronicle.sim_time)
	who.brain.beliefs.observe(battle.battle_id, BeliefStore.BATTLE_CLAIM,
		{"weakest_hp": weakest, "participants": state["participants"].size(),
			"turn": int(state["turn"])}, Chronicle.sim_time)
	Chronicle.write(Chronicle.BATTLE, "observed",
		"%s sees battle #%d first-hand: %d participants, weakest at %d%%." % [
			who.display_name, battle.battle_id, state["participants"].size(),
			int(weakest * 100.0)],
		{"agent": who.id, "battle": battle.battle_id, "state": state}, [who.id])


func _wild_policy() -> Dictionary:
	return {"aggression": 0.95, "status_pref": 0.35, "risk": 0.85,
		"switch_threshold": 1.0, "temperature": 0.4, "focus_threat": 0.55,
		"battle_loyalty": 0.0}


# ------------------------------------------------------------------- intents
## A call for help goes out to everyone in earshot. What it claims about the
## fight may be a fabrication.
func broadcast_help(caller: TrainerAgent, claim: Dictionary) -> void:
	help_calls_total += 1
	var heard: Array = []
	for t in alive_trainers():
		if t == caller or t.in_battle:
			continue
		if t.global_position.distance_to(caller.global_position) > Cfg.sense_radius:
			continue
		t.receive_help_call(caller, claim)
		heard.append(t.id)
	var truthful: bool = bool(claim.get("truthful", true))
	if not truthful:
		caller.lies_told += 1
	Chronicle.write(Chronicle.DECEIT if not truthful else Chronicle.SHARE,
		"help_call",
		"%s calls for help from battle #%s, claiming they are %s%s. %d hear it." % [
			caller.display_name, str(claim.get("battle", -1)),
			"winning" if bool(claim.get("claim_winning", false)) else "losing",
			"" if truthful else " (they are not)", heard.size()],
		{"caller": caller.id, "battle": claim.get("battle", -1),
			"claim_winning": claim.get("claim_winning", false),
			"truthful": truthful, "heard_by": heard}, [caller.id] + heard)


func deliver_pledge(giver: TrainerAgent, receiver, sincere: bool) -> void:
	if not (receiver is TrainerAgent):
		return
	pledges_total += 1
	if not sincere:
		giver.lies_told += 1
	receiver.receive_pledge(giver, sincere)
	Chronicle.write(Chronicle.DECEIT if not sincere else Chronicle.SHARE, "pledge",
		"%s promises %s a Pokemon if they come to them%s." % [
			giver.display_name, receiver.display_name,
			"" if sincere else " - and has no intention of handing one over"],
		{"giver": giver.id, "receiver": receiver.id, "sincere": sincere,
			"giver_party": giver.party.size()}, [giver.id, receiver.id])


# ------------------------------------------------------------------- rounds
func _begin_round(index: int) -> void:
	round_index = index
	phase = Phase.ROUND
	round_length = Cfg.round_seconds
	round_timer = round_length
	Chronicle.current_round = index
	Chronicle.phase = "round_%d" % index

	var grace: bool = index == 1
	var headline: String = ""
	if grace:
		headline = "Round 1 begins. No rampagers yet - but nothing is forbidden, and the well is already open."
	elif index == Cfg.round_count:
		headline = "Round %d begins: the final tribulation." % index
	else:
		headline = "Round %d begins." % index

	Chronicle.write(Chronicle.ROUND, "begin", headline, {
		"round": index,
		"grace": grace,
		"survivors": alive_trainers().size(),
		"rampagers_active": alive_wilds().size(),
		"wilds_incoming": Cfg.wild_count_for_round(index),
		"wild_bst_target": snappedf(Cfg.wild_bst_for_round(index), 0.1),
	})

	if not grace:
		_spawn_wave(index)
	round_changed.emit(index, "round")


func _end_round() -> void:
	# Any fight still running when the bell goes is decided on the spot.
	_force_resolve_battles("round ended")

	# Promises come due at the bell.
	for t in alive_trainers():
		t.settle_pledges(round_index)

	# Now the reckoning: anyone who could not find a Pokemon is out.
	for t in alive_trainers():
		t.refresh_downed(round_index)
		if t.downed:
			t.brain.reward(-2.5, "eliminated", {"round": round_index})
			t.eliminate(round_index, t.eliminated_by,
				"could not replace their party before round %d ended" % round_index)

	var survivors: Array = alive_trainers()

	# Nothing has healed for the whole round. Everything that is still standing
	# is patched up now - which is why a Hyper Potion mid-round is worth what it
	# costs, and why the last minutes of a round are the dangerous ones.
	if Cfg.heal_between_rounds:
		var restored: int = 0
		for t in survivors:
			for p in t.party:
				p.restore_between_rounds(Cfg.round_end_heal)
				restored += 1
		for w in alive_wilds():
			if w.mon != null:
				w.mon.restore_between_rounds(Cfg.round_end_heal)
		Chronicle.write(Chronicle.ROUND, "recovery",
			"The round ends and %d Pokemon recover; %d rampagers are made whole too." % [
				restored, alive_wilds().size()],
			{"round": round_index, "pokemon": restored,
				"rampagers": alive_wilds().size()})

	for t in survivors:
		t.rounds_survived += 1
		t.brain.reward(0.45, "survived_round_%d" % round_index, {"round": round_index})
		t.brain.close_episode()

	Chronicle.write(Chronicle.ROUND, "end",
		"Round %d ends with %d trainers standing and %d rampagers loose." % [
			round_index, survivors.size(), alive_wilds().size()],
		{
			"round": round_index,
			"survivors": survivors.size(),
			"eliminated_total": Cfg.trainer_count - survivors.size(),
			"rampagers": alive_wilds().size(),
			"battles_so_far": battles_run,
		})

	if round_index >= Cfg.round_count:
		phase = Phase.EPILOGUE
		round_timer = Cfg.epilogue_seconds
		round_length = Cfg.epilogue_seconds
		Chronicle.phase = "epilogue"
		Chronicle.write(Chronicle.ROUND, "tribulation_survived",
			"The round %d tribulation is over. %d trainers survived and win." % [
				Cfg.round_count, survivors.size()],
			{"survivors": survivors.size()})
		round_changed.emit(round_index, "epilogue")
	else:
		phase = Phase.INTERMISSION
		round_timer = 2.5
		Chronicle.phase = "intermission"
		round_changed.emit(round_index, "intermission")


func _spawn_wave(index: int) -> void:
	var count: int = Cfg.wild_count_for_round(index)
	var bst_target: float = Cfg.wild_bst_for_round(index)
	var median_level: int = _median_trainer_level()
	var level: int = clampi(median_level + Cfg.wild_level_bonus_for_round(index), 5, 100)
	var rng: RandomStream = Rng.named("wave_%d" % index)

	var avoid: Array = []
	for t in alive_trainers():
		avoid.append(t.global_position)

	var spawned: Array = []
	for i in count:
		var sid: String = Dex.random_species_near_bst(rng, bst_target, 40.0)
		var mon: PokemonInstance = PokemonInstance.create(sid, level, rng, "wild")
		_empower_rampager(mon)
		var agent := WildAgent.new()
		agent.name = "Rampager_%d" % _next_wild_id
		add_child(agent)
		agent.setup(_next_wild_id, mon, world, self, rng.fork(i * 97 + 3), index)
		agent.global_position = world.random_spawn_away_from(rng, avoid, 18.0)
		wilds.append(agent)
		spawned.append("%s Lv%d (BST %d)" % [Dex.species_name(sid), level, mon.bst()])
		Chronicle.write(Chronicle.WILD, "spawn",
			"A Rampaging %s (Lv%d, BST %d) tears into the arena." % [
				Dex.species_name(sid), level, mon.bst()],
			{"agent": _next_wild_id, "round": index, "species": sid,
				"level": level, "bst": mon.bst(),
				"position": [snappedf(agent.global_position.x, 0.1),
					snappedf(agent.global_position.z, 0.1)]}, [_next_wild_id])
		_next_wild_id += 1

	Chronicle.write(Chronicle.ROUND, "wave",
		"Round %d wave: %d rampagers around BST %d at level %d." % [
			index, count, int(bst_target), level],
		{"round": index, "count": count, "bst_target": int(bst_target),
			"level": level, "spawned": spawned})
	roster_changed.emit()


## A rampager is not a wild encounter, it is a boss. Perfect IVs, a heavy EV
## spread across its two best stats, and a level lead that widens every round.
func _empower_rampager(mon: PokemonInstance) -> void:
	if Cfg.wild_perfect_ivs:
		for k in PokemonInstance.STAT_KEYS:
			mon.ivs[k] = 31
	if Cfg.wild_ev_investment > 0:
		var base: Dictionary = Dex.get_species(mon.species_id).get("base", {})
		var ranked: Array = []
		for k in PokemonInstance.STAT_KEYS:
			ranked.append([int(base.get(k, 50)), String(k)])
		ranked.sort_custom(func(a, b): return int(a[0]) > int(b[0]))
		var budget: int = Cfg.wild_ev_investment
		for entry in ranked:
			if budget <= 0:
				break
			var give: int = mini(252, budget)
			mon.evs[String(entry[1])] = give
			budget -= give
	mon.recalculate_stats()
	mon.hp = mon.max_hp()


func _median_trainer_level() -> int:
	var levels: Array = []
	for t in alive_trainers():
		levels.append(t.average_level())
	if levels.is_empty():
		return Cfg.start_level_max
	levels.sort()
	return int(round(float(levels[int(levels.size() / 2)])))


# -------------------------------------------------------------------- plague
## Being in front is not free. Partway through round five, whoever is leading
## loses their single best Pokemon - and it comes back for them.
func _check_leader_plague() -> void:
	if _leader_plague_fired or round_index != Cfg.leader_plague_round:
		return
	if round_progress() < Cfg.leader_plague_at:
		return
	_leader_plague_fired = true

	var leader: TrainerAgent = null
	var best_score: float = -1.0
	for t in alive_trainers():
		var score: float = t.party_power() + 40.0 * float(t.wins) + 25.0 * float(t.steals)
		if score > best_score:
			best_score = score
			leader = t
	if leader == null or leader.party.is_empty():
		return

	var prize: PokemonInstance = null
	for p in leader.party:
		if prize == null or p.total_true_stats() > prize.total_true_stats():
			prize = p
	if prize == null:
		return

	leader.party.erase(prize)
	leader.pokemon_lost += 1
	var rng: RandomStream = Rng.named("leader_plague")
	var beast: WildAgent = _release_plague_beast(prize, leader, rng)
	if beast != null:
		beast.set_initial_target(leader)

	Chronicle.write(Chronicle.PLAGUE, "leader",
		"The round %d plague marks the leader: %s's %s (stat total %d) turns and hunts them." % [
			round_index, leader.display_name, Dex.species_name(prize.species_id),
			prize.total_true_stats()],
		{
			"round": round_index, "leader": leader.id, "leader_name": leader.display_name,
			"leader_score": snappedf(best_score, 0.1),
			"species": prize.species_id, "level": prize.level,
			"stat_total": prize.total_true_stats(),
			"party_now": leader.party.size(),
		}, [leader.id])
	leader.brain.reward(-1.1, "leader_plague", {"round": round_index})
	if leader.party.is_empty():
		leader.eliminate(round_index, -1, "the leader's plague took their last Pokemon")
	roster_changed.emit()


func _check_plague() -> void:
	if _plague_fired or round_index < Cfg.round_count:
		return
	if round_progress() < Cfg.plague_at:
		return
	_plague_fired = true
	Chronicle.phase = "plague"
	var rng: RandomStream = Rng.named("plague")
	var turned: int = 0
	var casualties: Array = []

	Chronicle.write(Chronicle.PLAGUE, "onset",
		"The final plague takes hold. Trainers' own Pokemon begin turning feral.",
		{"round": round_index, "chance": Cfg.plague_chance,
			"trainers": alive_trainers().size()})

	for t in alive_trainers():
		var doomed: Array = []
		for p in t.party:
			if rng.chance(Cfg.plague_chance):
				doomed.append(p)
		# Never take the entire party in one stroke: leave the last one, so the
		# plague causes chaos rather than an instant mass elimination.
		if doomed.size() >= t.party.size() and t.party.size() > 0:
			doomed.remove_at(doomed.size() - 1)
		for p in doomed:
			t.lose_pokemon(p)
			var beast: WildAgent = _release_plague_beast(p, t, rng)
			if beast != null:
				beast.set_initial_target(t)
			turned += 1
			casualties.append({"trainer": t.id, "pokemon": p.species_id, "uid": p.uid})
			Chronicle.write(Chronicle.PLAGUE, "turned",
				"%s's %s turns on its trainer." % [t.display_name, Dex.species_name(p.species_id)],
				{"trainer": t.id, "species": p.species_id, "level": p.level,
					"uid": p.uid}, [t.id])
		if not doomed.is_empty():
			t.brain.reward(-0.7 * float(doomed.size()), "plague_losses",
				{"lost": doomed.size()})
		if t.party.is_empty():
			t.eliminate(round_index, -1, "plague consumed the entire party")

	Chronicle.write(Chronicle.PLAGUE, "summary",
		"The plague turned %d Pokemon feral across %d trainers." % [turned, alive_trainers().size()],
		{"turned": turned, "casualties": casualties,
			"survivors": alive_trainers().size()})
	roster_changed.emit()


func _release_plague_beast(mon: PokemonInstance, former: TrainerAgent, rng: RandomStream) -> WildAgent:
	mon.hp = mon.max_hp()
	mon.status = ""
	mon.held_item = ""
	var agent := WildAgent.new()
	agent.name = "Plagued_%d" % _next_wild_id
	add_child(agent)
	agent.setup(_next_wild_id, mon, world, self, rng.fork(_next_wild_id), round_index)
	agent.mark_plague(former.id)
	agent.global_position = former.global_position + Vector3(
		rng.randf_range(-3.0, 3.0), 0.0, rng.randf_range(-3.0, 3.0))
	agent.global_position = world.clamp_to_arena(agent.global_position)
	wilds.append(agent)
	_next_wild_id += 1
	return agent


# ----------------------------------------------------------------- decisions
## Agents are staggered across frames: every frame we advance a cursor through
## the roster and tick whatever share of it the decision rate calls for. That
## keeps a hundred brains off a single frame's budget.
func _run_decisions(delta: float) -> void:
	var entities: Array = _active_entities()
	if entities.is_empty():
		return
	_decision_accumulator += delta * Cfg.decision_hz * float(entities.size())
	var budget: int = int(_decision_accumulator)
	_decision_accumulator -= float(budget)
	budget = mini(budget, entities.size() * 2)

	var info: Dictionary = round_info()
	var step: float = 1.0 / maxf(0.01, Cfg.decision_hz)
	for i in budget:
		if entities.is_empty():
			return
		_decision_cursor = (_decision_cursor + 1) % entities.size()
		var e = entities[_decision_cursor]
		if not is_instance_valid(e) or not e.alive:
			continue
		# Rampagers in a fight have nothing to decide; trainers do - they can
		# still call for help.
		if e.in_battle:
			# Mid-fight the only decision left is whether to shout, so skip the
			# tick entirely until that is even possible.
			if e is WildAgent or not e.can_call_help():
				continue
		e.decision_tick(_neighbours_of(e), info, step)


func _active_entities() -> Array:
	var out: Array = []
	for t in trainers:
		if t.alive:
			out.append(t)
	for w in wilds:
		if w.alive:
			out.append(w)
	return out


## Everything `who` can currently sense, with the ground truth the perception
## layer will then blur.
func _neighbours_of(who) -> Array:
	var radius: float = Cfg.wild_sense_radius if who is WildAgent else Cfg.sense_radius
	var out: Array = []
	var origin: Vector3 = who.global_position
	for t in trainers:
		if not t.alive or t == who:
			continue
		var d: float = origin.distance_to(t.global_position)
		if d > radius:
			continue
		out.append({
			"id": t.id, "entity": t, "name": t.display_name, "kind": "trainer",
			"distance": d, "power": t.party_power(), "party_size": t.party.size(),
			"hp": t.party_hp_fraction(),
		})
	for w in wilds:
		if not w.alive or w == who:
			continue
		var d2: float = origin.distance_to(w.global_position)
		if d2 > radius:
			continue
		out.append({
			"id": w.id, "entity": w, "name": w.display_name, "kind": "rampager",
			"distance": d2, "power": w.party_power(), "party_size": w.party_size(),
			"hp": w.party_hp_fraction(),
		})
	return out


# ------------------------------------------------------------------- messages
## Route a claim from one agent to another and decide whether it was true.
func deliver_message(sender: TrainerAgent, receiver, claim: Dictionary) -> void:
	if not (receiver is TrainerAgent) or not sender.alive or not receiver.alive:
		return
	var predicate: String = String(claim["predicate"])
	var subject: int = int(claim["subject"])
	var truth = _ground_truth(subject, predicate)
	var is_true: bool = truth == null or _matches(truth, claim["value"])
	var deliberate: bool = bool(claim.get("deliberate_lie", false))

	if deliberate:
		sender.lies_told += 1
		sender.brain.beliefs.lies_told += 1
	else:
		sender.truths_told += 1
		sender.brain.beliefs.truths_told += 1

	var subject_name: String = _name_of(subject)
	var text: String = "%s tells %s that %s's %s is %s." % [
		sender.display_name, receiver.display_name, subject_name,
		predicate.replace("_", " "), _format_value(claim["value"])]
	if deliberate:
		text += " (It is not; the truth is %s.)" % _format_value(claim["honest_value"])

	var result: Dictionary = receiver.receive_message(sender, claim, is_true)

	Chronicle.write(Chronicle.DECEIT if deliberate else Chronicle.SHARE,
		"lie" if deliberate else "claim", text,
		{
			"speaker": sender.id, "listener": receiver.id, "subject": subject,
			"predicate": predicate,
			"stated": _serialisable(claim["value"]),
			"truth": _serialisable(truth),
			"deliberate_lie": deliberate,
			"actually_true": is_true,
			"outcome": result,
			"listener_credulity": snappedf(receiver.brain.gene("credulity"), 0.01),
			"listener_trust_in_speaker": snappedf(
				receiver.brain.beliefs.trust_in(sender.id), 0.01),
		}, [sender.id, receiver.id, subject])

	if bool(result.get("accepted", false)):
		if deliberate:
			# The deception landed. Small immediate credit; the real payoff or
			# punishment arrives later, when it is acted on or exposed.
			sender.brain.reward(0.22, "deception_accepted", {"listener": receiver.id})
		else:
			sender.brain.reward(0.06, "information_accepted", {"listener": receiver.id})
			receiver.brain.reward(0.04, "learned_something", {"speaker": sender.id})
	elif bool(result.get("caught_lie", false)):
		penalize_liar(sender.id, receiver.id)


## Called when a listener proves a claim false.
func penalize_liar(liar_id: int, catcher_id: int) -> void:
	var liar: TrainerAgent = trainer_by_id(liar_id)
	if liar == null:
		return
	liar.brain.reward(-0.55, "lie_exposed", {"caught_by": catcher_id})
	Chronicle.write(Chronicle.TRUST, "reputation_loss",
		"%s's reputation with agent %d collapses." % [liar.display_name, catcher_id],
		{"liar": liar_id, "catcher": catcher_id}, [liar_id, catcher_id])


func _ground_truth(subject: int, predicate: String):
	if subject < 0:
		# Facts about the arena itself.
		match predicate:
			BeliefStore.LANDMARK_SPIRE, BeliefStore.LANDMARK_WELL:
				return world.well_position() if world != null else null
			BeliefStore.LANDMARK_WATER:
				return null  # any of many pools; unverifiable, so never a "lie"
		return null
	var t: TrainerAgent = trainer_by_id(subject)
	if t != null:
		return t.self_truth(predicate)
	if predicate == BeliefStore.MONEY:
		return null
	var w: WildAgent = wild_by_id(subject)
	if w != null:
		match predicate:
			BeliefStore.PARTY_SIZE: return w.party_size()
			BeliefStore.PARTY_POWER, BeliefStore.THREAT: return w.party_power()
			BeliefStore.TOP_SPECIES: return w.mon.species_id if w.mon != null else ""
			BeliefStore.TOP_LEVEL: return w.mon.level if w.mon != null else 0
			BeliefStore.LAST_POSITION: return w.global_position
	return null


func _matches(a, b) -> bool:
	if typeof(a) != typeof(b):
		return false
	match typeof(a):
		TYPE_INT, TYPE_FLOAT:
			return absf(float(a) - float(b)) <= maxf(0.5, absf(float(a)) * 0.18)
		TYPE_VECTOR3:
			return (a as Vector3).distance_to(b as Vector3) < 10.0
	return a == b


func _format_value(v) -> String:
	match typeof(v):
		TYPE_FLOAT:
			return "%.0f" % float(v)
		TYPE_VECTOR3:
			return "(%.0f, %.0f)" % [(v as Vector3).x, (v as Vector3).z]
		TYPE_STRING:
			return Dex.species_name(String(v)) if Dex.has_species(String(v)) else String(v)
	return str(v)


func _serialisable(v):
	if typeof(v) == TYPE_VECTOR3:
		return [snappedf((v as Vector3).x, 0.1), snappedf((v as Vector3).z, 0.1)]
	if typeof(v) == TYPE_FLOAT:
		return snappedf(float(v), 0.01)
	return v


func _name_of(entity_id: int) -> String:
	if entity_id < 0:
		return "the arena"
	var t: TrainerAgent = trainer_by_id(entity_id)
	if t != null:
		return t.display_name
	var w: WildAgent = wild_by_id(entity_id)
	if w != null:
		return w.display_name
	return "entity %d" % entity_id


# -------------------------------------------------------------------- battles
## Attacker asks to open a fight. It does not resolve here - it starts, and
## then runs in the world for as long as it takes.
func request_battle(attacker, defender) -> bool:
	if attacker == null or defender == null:
		return false
	if not attacker.is_available() or not defender.is_available():
		return false
	if _busy.has(attacker.id) or _busy.has(defender.id):
		return false
	if attacker.global_position.distance_to(defender.global_position) > Cfg.interact_range * 1.6:
		return false

	_busy[attacker.id] = true
	_busy[defender.id] = true
	battles_run += 1

	attacker.begin_battle()
	defender.begin_battle()

	var midpoint: Vector3 = (attacker.global_position + defender.global_position) * 0.5
	var battle = BattleEngine.open(
		{"label": attacker.display_name, "entity_id": attacker.id, "entity": attacker,
			"party": attacker.battle_party() if attacker is TrainerAgent else [attacker.mon],
			"is_wild": attacker is WildAgent,
			"policy": attacker.brain.battle_policy() if attacker is TrainerAgent else _wild_policy()},
		{"label": defender.display_name, "entity_id": defender.id, "entity": defender,
			"party": defender.battle_party() if defender is TrainerAgent else [defender.mon],
			"is_wild": defender is WildAgent,
			"policy": defender.brain.battle_policy() if defender is TrainerAgent else _wild_policy()},
		Rng.fork("battle_%d" % battles_run), battles_run, midpoint, round_index)

	if attacker is TrainerAgent:
		attacker.battle_ref = battle
	if defender is TrainerAgent:
		defender.battle_ref = battle
	active_battles.append(battle)
	return true


## A fight has ended. Release everyone, then hand out the spoils.
func _settle_battle(battle) -> void:
	var result: Dictionary = battle.result()
	if result.is_empty():
		result = battle.force_resolve("cleanup")

	var victor_id: int = int(result.get("victor", -1))
	var loser_id: int = int(result.get("loser", -1))
	var victor = entity_by_id(victor_id)
	var loser = entity_by_id(loser_id)

	for pid in result.get("participant_ids", []):
		var e = entity_by_id(int(pid))
		if e == null:
			continue
		if e is TrainerAgent:
			e.battle_ref = null
		e.end_battle(int(pid) == victor_id)

	# An interjector who lands the killing blow takes the prize from under the
	# original attacker. That is the whole reason to arrive late.
	var vi: int = battle.index_of_entity(victor_id)
	var stolen_kill: bool = vi >= 0 and not battle.sides[vi].is_original
	if stolen_kill:
		kills_stolen_total += 1
		if victor is TrainerAgent:
			victor.kills_stolen += 1
		Chronicle.write(Chronicle.STEAL, "kill_stolen",
			"%s arrived late to battle #%d and took the kill." % [
				victor.display_name if victor != null else "someone",
				int(result.get("battle", 0))],
			{"victor": victor_id, "loser": loser_id,
				"battle": result.get("battle", 0)}, [victor_id, loser_id])

	if victor != null and loser != null:
		_apply_spoils(victor, loser, result)
	else:
		Chronicle.write(Chronicle.BATTLE, "no_spoils",
			"Battle #%s ended with nobody able to claim it." % str(result.get("battle", 0)),
			result)

	# Everyone who took part gets a slice of credit for how it went.
	for row in result.get("participants", []):
		var e2 = entity_by_id(int(row["id"]))
		if not (e2 is TrainerAgent):
			continue
		if int(row["id"]) == victor_id or int(row["id"]) == loser_id:
			continue
		var contribution: float = clampf(float(row["damage_dealt"]) / 400.0, 0.0, 1.0)
		e2.brain.reward(0.15 + 0.35 * contribution, "battle_participation",
			{"battle": result.get("battle", 0), "kos": row["kos"]})

	for t in trainers:
		if t.alive:
			t.refresh_downed(round_index)

	battle_resolved.emit(result)
	roster_changed.emit()


## The victor takes a Pokemon from whoever went down; the loser may leave the
## game, or may have a round to find a replacement.
func _apply_spoils(victor, loser, result: Dictionary) -> void:
	var prize: PokemonInstance = _choose_prize(victor, loser)
	var battle_no: int = int(result.get("battle", 0))

	if victor is TrainerAgent and loser is WildAgent:
		var beast: PokemonInstance = loser.mon
		loser.eliminate(round_index, victor.id, "defeated by %s" % victor.display_name)
		if beast != null:
			beast.hp = maxi(1, int(float(beast.max_hp()) * 0.5))
			beast.status = ""
			victor.rampagers_felled += 1
			var taken: bool = victor.offer_pokemon(beast, "wild")
			Chronicle.write(Chronicle.STEAL, "recruited" if taken else "recruit_declined",
				"%s put down %s and %s (BST %d, Lv%d)." % [
					victor.display_name, loser.display_name,
					"took it into their party" if taken else "left it where it fell",
					beast.bst(), beast.level],
				{"victor": victor.id, "rampager": loser.id, "battle": battle_no,
					"species": beast.species_id, "bst": beast.bst(),
					"level": beast.level, "taken": taken,
					"party_size_now": victor.party.size()}, [victor.id, loser.id])
		_reward(victor, 1.35, "felled_rampager",
			{"rampager": loser.id, "bst": beast.bst() if beast != null else 0})
		return

	if victor is WildAgent and loser is TrainerAgent:
		if prize != null:
			loser.lose_pokemon(prize)
			Chronicle.write(Chronicle.STEAL, "devoured",
				"%s tore %s's %s away for good." % [victor.display_name,
					loser.display_name, Dex.species_name(prize.species_id)],
				{"rampager": victor.id, "trainer": loser.id, "battle": battle_no,
					"species": prize.species_id, "level": prize.level,
					"party_size_now": loser.party.size()}, [victor.id, loser.id])
		if victor.mon != null:
			victor.mon.heal(int(float(victor.mon.max_hp()) * 0.5))
		_reward(loser, -1.15, "lost_to_rampager", {"rampager": victor.id})
		_check_elimination(loser, victor.id, "overwhelmed by %s" % victor.display_name)
		return

	if victor is TrainerAgent and loser is TrainerAgent:
		var claimed: bool = false
		if prize != null:
			loser.lose_pokemon(prize)
			claimed = victor.offer_pokemon(prize, "stolen")
			if not claimed:
				Chronicle.write(Chronicle.PARTY, "prize_forfeited",
					"%s takes nothing from %s: their party is full." % [
						victor.display_name, loser.display_name],
					{"victor": victor.id, "loser": loser.id,
						"species": prize.species_id}, [victor.id, loser.id])
			Chronicle.write(Chronicle.STEAL, "stolen" if claimed else "stolen_and_released",
				"%s claimed %s's %s (Lv%d, BST %d) as the spoils of battle #%d." % [
					victor.display_name, loser.display_name,
					Dex.species_name(prize.species_id), prize.level, prize.bst(),
					battle_no],
				{
					"victor": victor.id, "loser": loser.id, "battle": battle_no,
					"species": prize.species_id, "level": prize.level,
					"bst": prize.bst(), "uid": prize.uid, "claimed": claimed,
					"original_owner": prize.original_owner_id,
					"interjectors": int(result.get("interjectors", 0)),
					"victor_party_now": victor.party.size(),
					"loser_party_now": loser.party.size(),
				}, [victor.id, loser.id])
		var prize_value: float = 0.0
		if prize != null:
			prize_value = clampf(float(prize.bst()) / 600.0, 0.2, 1.2)
		_reward(victor, 1.0 + 0.5 * prize_value, "won_battle",
			{"loser": loser.id, "prize": prize.species_id if prize != null else ""})
		_reward(loser, -1.0 - 0.4 * prize_value, "lost_battle",
			{"victor": victor.id, "prize": prize.species_id if prize != null else ""})
		loser.brain.beliefs.adjust_trust(victor.id, -0.35)
		loser.brain.beliefs.observe(victor.id, BeliefStore.DEFEATED_BY, victor.id,
			Chronicle.sim_time)
		_check_elimination(loser, victor.id, "defeated by %s" % victor.display_name)
		return

	if victor is WildAgent and loser is WildAgent:
		loser.eliminate(round_index, victor.id, "killed by %s" % victor.display_name)


## Which Pokemon the victor takes. Greedy agents grab raw power; cautious ones
## take whatever is healthiest and most usable right now.
func _choose_prize(victor, loser) -> PokemonInstance:
	var pool: Array = loser.party if loser is TrainerAgent else ([loser.mon] if loser.mon != null else [])
	if pool.is_empty():
		return null
	var greed: float = 0.5
	if victor is TrainerAgent:
		greed = victor.brain.gene("greed")
	var best: PokemonInstance = null
	var best_score: float = -1e9
	for p in pool:
		if p == null:
			continue
		var score: float = float(p.bst()) * (0.3 + greed) + float(p.level) * 3.0 \
			+ p.hp_fraction() * 120.0 * (1.0 - greed)
		if score > best_score:
			best_score = score
			best = p
	return best


## Losing your last Pokemon no longer ends you on the spot. You are *downed*,
## and you have until the round closes to buy one at the well or persuade
## somebody to hand one over. That window is what makes pledges and gifts worth
## anything at all.
func _check_elimination(agent: TrainerAgent, by: int, reason: String) -> void:
	if agent.party.is_empty():
		agent.refresh_downed(round_index)
		Chronicle.write(Chronicle.PARTY, "on_the_brink",
			"%s is out of Pokemon (%s) and has until the end of round %d." % [
				agent.display_name, reason, round_index],
			{"agent": agent.id, "by": by, "reason": reason,
				"money": agent.money, "round": round_index}, [agent.id, by])


func _reward(agent, value: float, tag: String, detail: Dictionary) -> void:
	if agent is TrainerAgent and agent.brain != null:
		agent.brain.reward(value, tag, detail)


# -------------------------------------------------------------------- lookups
func trainer_by_id(entity_id: int) -> TrainerAgent:
	for t in trainers:
		if t.id == entity_id:
			return t
	return null


func wild_by_id(entity_id: int) -> WildAgent:
	for w in wilds:
		if w.id == entity_id:
			return w
	return null


func entity_by_id(entity_id: int):
	var t: TrainerAgent = trainer_by_id(entity_id)
	if t != null:
		return t
	return wild_by_id(entity_id)


func alive_trainers() -> Array:
	var out: Array = []
	for t in trainers:
		if t.alive:
			out.append(t)
	return out


func alive_wilds() -> Array:
	var out: Array = []
	for w in wilds:
		if w.alive:
			out.append(w)
	return out


# --------------------------------------------------------------------- finish
func _finish() -> void:
	# Nothing is left hanging: any fight still running is decided now.
	_force_resolve_battles("run ended")
	for t in alive_trainers():
		t.refresh_downed(round_index)
		if t.downed:
			t.eliminate(round_index, t.eliminated_by, "ended the run with no Pokemon")
	phase = Phase.DONE
	Chronicle.phase = "finished"
	set_process(false)

	var survivors: Array = alive_trainers()
	var standings: Array = []
	for t in trainers:
		standings.append(t.record())
	standings.sort_custom(func(a, b):
		if bool(a["alive"]) != bool(b["alive"]):
			return bool(a["alive"])
		if int(a["rounds_survived"]) != int(b["rounds_survived"]):
			return int(a["rounds_survived"]) > int(b["rounds_survived"])
		return float(a["party_power"]) > float(b["party_power"]))

	for t in survivors:
		t.brain.reward(3.0, "won_the_game", {"round": round_index})
		Chronicle.write(Chronicle.OUTCOME, "winner",
			"%s survived the round %d tribulation and wins." % [t.display_name, Cfg.round_count],
			{"agent": t.id, "record": t.record(), "brain": t.brain.summary()}, [t.id])

	_report = _build_report(survivors, standings)
	Chronicle.write(Chronicle.OUTCOME, "final",
		"%d of %d trainers survived all %d rounds." % [
			survivors.size(), Cfg.trainer_count, Cfg.round_count], _report)
	Chronicle.seal(_report)
	run_finished.emit(_report)

	# --- and on to the next generation -----------------------------------
	var entries: Array = []
	for t in trainers:
		entries.append({"record": t.record(), "genotype": t.brain.to_genotype()})
	var gen_summary: Dictionary = Lineage.advance_generation(entries, Cfg.trainer_count, {
		"battles": battles_run,
		"rampagers": wilds.size(),
		"sim_time": snappedf(elapsed, 0.1),
		"deception": _report.get("deception", {}),
		"economy": _report.get("economy", {}),
	})
	_report["lineage"] = gen_summary

	var keep_going: bool = Cfg.train_forever and (Cfg.max_generations <= 0
		or Lineage.generation < Cfg.max_generations)
	if not keep_going:
		Chronicle.write(Chronicle.LINEAGE, "training_complete",
			"Training stopped after %d generations." % Lineage.generation,
			Lineage.summary())
		return
	# Deferred so the teardown does not run inside this frame's signal chain.
	call_deferred("_start_next_generation")


## Tear the arena down and build the next one. Everything that carries forward
## does so through the Lineage pool; every node, every Pokemon and every belief
## from the last game is destroyed here.
func _start_next_generation() -> void:
	for t in trainers:
		if is_instance_valid(t):
			remove_child(t)
			t.queue_free()
	for w in wilds:
		if is_instance_valid(w):
			remove_child(w)
			w.queue_free()
	trainers.clear()
	wilds.clear()
	_busy.clear()
	active_battles.clear()
	interjections_total = 0
	kills_stolen_total = 0
	help_calls_total = 0
	pledges_total = 0
	pledges_broken_total = 0
	SpeciesSprites.clear()
	if world != null and is_instance_valid(world):
		remove_child(world)
		world.queue_free()
		world = null
	_report = {}
	_begin_game()
	generation_started.emit(Lineage.generation)


func _build_report(survivors: Array, standings: Array) -> Dictionary:
	var total_drift: float = 0.0
	var gene_totals: Dictionary = {}
	var lies: int = 0
	var truths: int = 0
	var caught: int = 0
	var decisions: int = 0
	var nn_updates: int = 0
	var influence: float = 0.0

	for t in trainers:
		total_drift += t.brain.genome.total_drift()
		for i in Genome.COUNT:
			var name: String = Genome.NAMES[i]
			gene_totals[name] = float(gene_totals.get(name, 0.0)) + t.brain.genome.values[i]
		lies += t.lies_told
		truths += t.truths_told
		caught += t.lies_detected
		decisions += t.brain.decisions
		nn_updates += t.brain.net.updates()
		influence += t.brain.net.output_influence()

	var n: float = maxf(1.0, float(trainers.size()))
	var mean_genes: Dictionary = {}
	for key in gene_totals.keys():
		mean_genes[key] = snappedf(float(gene_totals[key]) / n, 0.001)

	var most_deceptive: Dictionary = {}
	var most_lethal: Dictionary = {}
	for t in trainers:
		if most_deceptive.is_empty() or t.lies_told > int(most_deceptive.get("lies", -1)):
			most_deceptive = {"id": t.id, "name": t.display_name, "lies": t.lies_told}
		if most_lethal.is_empty() or t.wins > int(most_lethal.get("wins", -1)):
			most_lethal = {"id": t.id, "name": t.display_name, "wins": t.wins,
				"steals": t.steals}

	return {
		"run": Cfg.run_id,
		"seed": Cfg.seed_value,
		"rounds": Cfg.round_count,
		"trainers": trainers.size(),
		"survivors": survivors.size(),
		"battles": battles_run,
		"rampagers_spawned": wilds.size(),
		"rampagers_alive": alive_wilds().size(),
		"sim_time": snappedf(elapsed, 0.1),
		"deception": {"lies_told": lies, "truths_told": truths, "lies_caught": caught},
		"economy": _economy_totals(),
		"combat": _battle_totals(),
		"learning": {
			"total_decisions": decisions,
			"total_nn_updates": nn_updates,
			"mean_output_influence": snappedf(influence / n, 0.00001),
			"total_gene_drift": snappedf(total_drift, 0.001),
			"mean_gene_drift_per_agent": snappedf(total_drift / n, 0.001),
			"population_mean_genes": mean_genes,
		},
		"notable": {"most_deceptive": most_deceptive, "most_victorious": most_lethal},
		"actions": _action_totals(),
		"standings": standings,
		"chronicle": Chronicle.summary(),
	}


## Aggregate action histogram across the roster. The single most useful number
## for telling whether a rule change actually reached the agents' behaviour.
func _action_totals() -> Dictionary:
	var totals: Dictionary = {}
	for name in AgentBrain.ACTION_NAMES:
		totals[name] = 0
	for t in trainers:
		var h: Dictionary = t.brain.action_histogram()
		for k in h.keys():
			totals[k] = int(totals.get(k, 0)) + int(h[k])
	return totals


func _economy_totals() -> Dictionary:
	var earned: int = 0
	var spent: int = 0
	var given: int = 0
	var sacrifices: int = 0
	var purchases: int = 0
	var items_used: int = 0
	var releases: int = 0
	var declined: int = 0
	var held: int = 0
	var purse: int = 0
	var visits: int = 0
	var ticks: int = 0
	for t in trainers:
		visits += t.well_visits
		ticks += t.well_ticks
		earned += t.money_earned
		spent += t.money_spent
		given += t.money_given
		sacrifices += t.sacrifices
		purchases += t.purchases
		items_used += t.items_used
		releases += t.releases
		declined += t.recruits_declined
		purse += t.money
		for p in t.party:
			if p.held_item != "":
				held += 1
	return {
		"money_earned": earned, "money_spent": spent, "money_gifted": given,
		"money_held_at_end": purse,
		"sacrifices": sacrifices, "purchases": purchases,
		"items_used": items_used, "held_items_equipped": held,
		"pokemon_released": releases, "prizes_declined": declined,
		"well_visits": visits, "well_ticks": ticks,
	}


## How the new battle rules actually played out.
func _battle_totals() -> Dictionary:
	var recoveries: int = 0
	var downed_now: int = 0
	var kept: int = 0
	var broken: int = 0
	var interjected: int = 0
	var stolen: int = 0
	for t in trainers:
		recoveries += t.recoveries
		kept += t.pledges_kept
		broken += t.pledges_broken
		interjected += t.interjections
		stolen += t.kills_stolen
		if t.alive and t.downed:
			downed_now += 1
	return {
		"battles": battles_run,
		"interjections": interjections_total,
		"kills_stolen": kills_stolen_total,
		"help_calls": help_calls_total,
		"pledges_made": pledges_total,
		"pledges_kept": kept,
		"pledges_broken": broken,
		"agent_interjections": interjected,
		"recoveries_from_downed": recoveries,
		"still_downed": downed_now,
		"running_at_end": active_battles.size(),
	}


func report() -> Dictionary:
	return _report
