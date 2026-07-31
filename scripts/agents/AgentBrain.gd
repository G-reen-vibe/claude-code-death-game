class_name AgentBrain
extends RefCounted
## The decision-maker behind one simulated player.
##
## Pipeline, once per decision tick (Cfg.decision_hz):
##
##   perception  ->  feature vector (104 floats)
##                     |
##                     v
##               neural network  ->  policy bias (15)  +  gene offsets (30)
##                     |                    |                   |
##                     |                    |                   v
##                     |                    |          effective genome
##                     |                    |          (base + offset + ES noise)
##                     |                    |                   |
##                     |                    |                   v
##                     |                    +------->  basal algorithm scores
##                     |                                        |
##                     +----------------> logits = basal + bias -+
##                                                |
##                                       softmax sample -> (action, target)
##
## On turn one the output layer is initialised near zero, so the logits are the
## basal algorithm's scores and nothing else: the agent behaves exactly as the
## hand-written policy dictates. Reward then flows backwards through the trace
## of recent decisions, and the network's contribution grows as it finds
## structure the fixed algorithm was missing.

enum Action {
	APPROACH,   ## close distance on a chosen target
	WITHDRAW,   ## increase distance from a chosen target
	WANDER,     ## explore
	SHARE,      ## tell a target something true
	DECEIVE,    ## tell a target something false
	ATTACK,     ## initiate a Pokemon battle
	REGROUP,    ## hold still, watch, wait out the round
	SEEK_WELL,  ## head for the wishing well at the centre
	SACRIFICE,  ## give a Pokemon to the well for money
	PURCHASE,   ## spend money on an item
	GIFT,        ## hand money to a nearby trainer
	INTERJECT,   ## join somebody else's fight, and pick your own target in it
	CALL_HELP,   ## broadcast from inside a battle - honestly or otherwise
	PLEDGE,      ## promise a Pokemon to draw someone into range
	GIVE_MON,    ## actually hand a Pokemon over
}

const ACTION_COUNT: int = 15
const ACTION_NAMES: PackedStringArray = [
	"approach", "withdraw", "wander", "share", "deceive", "attack", "regroup",
	"seek_well", "sacrifice", "purchase", "gift",
	"interject", "call_help", "pledge", "give_mon",
]

const NEIGHBOR_SLOTS: int = 4
const NEIGHBOR_FEATURES: int = 11
const SELF_FEATURES: int = 30
const FEATURE_SIZE: int = SELF_FEATURES + NEIGHBOR_SLOTS * NEIGHBOR_FEATURES + Genome.COUNT

## How strongly the network is allowed to shift a basal score, and to offset a
## gene. Both are meaningful but neither can completely erase the algorithm.
const POLICY_GAIN: float = 45.0
const GENE_GAIN: float = 0.35
const ES_SIGMA: float = 0.06
const TRACE_LIMIT: int = 24

var agent_id: int = -1
var genome: Genome
var net: NeuralNet
var beliefs: BeliefStore
var stream: RandomStream

var exploration: float = 0.0
var baseline: float = 0.0
var total_reward: float = 0.0
var decisions: int = 0
var reward_events: int = 0
var last_features: PackedFloat32Array = PackedFloat32Array()
var last_action: int = Action.WANDER
var last_target: int = -1
var last_scores: PackedFloat32Array = PackedFloat32Array()
var effective_genes: PackedFloat32Array = PackedFloat32Array()

## [{x, action, noise, weight}] newest last.
var _trace: Array = []
var _action_counts: PackedInt32Array = PackedInt32Array()
var _reward_log: Array = []

## Self-adaptive mutation strength, carried in the genotype and mutated
## log-normally each generation, so a converged lineage can quieten its own
## search while a struggling one widens it.
var mutation_sigma: float = 0.0
## Which generation this brain descends from, and how it was made.
var generation: int = 0
var lineage_tag: String = "founder"


func _init(id: int, rng: RandomStream) -> void:
	agent_id = id
	stream = rng
	genome = Genome.new(rng)
	net = NeuralNet.new(FEATURE_SIZE, Cfg.nn_hidden_a, Cfg.nn_hidden_b,
		ACTION_COUNT, Genome.COUNT, rng)
	beliefs = BeliefStore.new(id)
	beliefs.set_stream(rng)
	exploration = Cfg.nn_exploration
	mutation_sigma = Cfg.mutation_sigma
	effective_genes = genome.values.duplicate()
	_action_counts.resize(ACTION_COUNT)


func gene(name: String) -> float:
	var i: int = Genome.index_of(name)
	if i < 0 or i >= effective_genes.size():
		return 0.5
	return effective_genes[i]


# ---------------------------------------------------------------- deciding
## `ctx` is assembled by TrainerAgent each decision tick:
##   self: {hp, party_size, avg_level, power, alive_ratio, kos}
##   neighbours: [{id, distance, is_wild, power, approaching, eliminated}]
##   round: {index, progress, grace, plague}
##   legal: {attack: bool, share: bool}
## Returns {action, action_name, target, score, logits}.
func decide(ctx: Dictionary) -> Dictionary:
	decisions += 1
	var neighbours: Array = ctx.get("neighbours", [])

	var x: PackedFloat32Array = _build_features(ctx, neighbours)
	var out: PackedFloat32Array = net.forward(x)

	# Effective genome for this decision: base + learned offset + ES probe.
	var noise := PackedFloat32Array()
	noise.resize(Genome.COUNT)
	effective_genes.resize(Genome.COUNT)
	for g in Genome.COUNT:
		var n: float = stream.gauss() * ES_SIGMA
		noise[g] = n
		var offset: float = tanh(out[ACTION_COUNT + g]) * GENE_GAIN
		effective_genes[g] = clampf(genome.values[g] + offset + n, 0.0, 1.0)

	var scored: Array = _score_actions(ctx, neighbours)
	var logits := PackedFloat32Array()
	logits.resize(ACTION_COUNT)
	# Sticking with the previous choice is worth something. Without it an agent
	# re-deciding four times a second oscillates between approach and withdraw
	# and never actually arrives anywhere - it walks to the well and turns back
	# the moment anything looks dangerous. `patience` sets how committed it is.
	var commitment: float = 26.0 * gene("patience")
	for a in ACTION_COUNT:
		var basal: float = float(scored[a]["score"])
		if a == last_action:
			# A journey to a fixed destination is worth more commitment than a
			# reflex is: the well is a long walk across open ground and it pays
			# nothing until you arrive, so abandoning it halfway is the worst of
			# both options.
			basal += commitment * (2.4 if a == Action.SEEK_WELL else 1.0)
		if not bool(scored[a]["legal"]):
			logits[a] = -1e6
		else:
			logits[a] = basal + tanh(out[a]) * POLICY_GAIN
	last_scores = logits

	var temp: float = maxf(4.0, 26.0 * exploration + 6.0)
	var choice: int = stream.sample_softmax(logits, temp)
	if choice < 0 or not bool(scored[choice]["legal"]):
		choice = Action.WANDER
	exploration = maxf(0.02, exploration * Cfg.nn_exploration_decay)

	last_features = x
	last_action = choice
	last_target = int(scored[choice]["target"])
	_action_counts[choice] += 1

	_trace.append({"x": x, "action": choice, "noise": noise})
	if _trace.size() > TRACE_LIMIT:
		_trace.pop_front()

	return {
		"action": choice,
		"action_name": ACTION_NAMES[choice],
		"target": last_target,
		"score": logits[choice],
		"basal": float(scored[choice]["score"]),
		"nn_bias": tanh(out[choice]) * POLICY_GAIN,
		"reason": String(scored[choice].get("reason", "")),
	}


## The basal algorithm. Everything here is hand-written and driven purely by
## the effective genome - no network output enters this function.
func _score_actions(ctx: Dictionary, neighbours: Array) -> Array:
	var me: Dictionary = ctx.get("self", {})
	var rnd: Dictionary = ctx.get("round", {})
	var legal: Dictionary = ctx.get("legal", {})

	var hp: float = float(me.get("hp", 1.0))
	var my_power: float = maxf(1.0, float(me.get("power", 1.0)))
	var party_size: int = int(me.get("party_size", 1))
	# Round one is a grace period only in the sense that no rampagers have been
	# released yet. Every action, attacking included, is on the table from the
	# first tick - which is exactly what makes the opening round tense.
	var grace: bool = bool(rnd.get("grace", false))
	var can_attack: bool = bool(legal.get("attack", false))
	var can_share: bool = bool(legal.get("share", false))

	var g_agg: float = gene("aggression")
	var g_cau: float = gene("caution")
	var g_soc: float = gene("sociability")
	var g_hon: float = gene("honesty")
	var g_greed: float = gene("greed")
	var g_cur: float = gene("curiosity")
	var g_ven: float = gene("vengefulness")
	var g_herd: float = gene("herd_affinity")
	var g_risk: float = gene("risk_tolerance")
	var g_prey: float = gene("prey_bias")
	var g_apex: float = gene("apex_bias")
	var g_flee: float = gene("flee_threshold")
	var g_share: float = gene("share_rate")
	var g_lie: float = gene("deceit_rate")
	var g_avarice: float = gene("avarice")
	var g_thrift: float = gene("thrift")
	var g_attach: float = gene("attachment")
	var g_generous: float = gene("generosity")
	var g_material: float = gene("materialism")
	var g_opp: float = gene("opportunism")
	var g_solid: float = gene("solidarity")
	var g_pledge: float = gene("pledge_rate")
	var g_self: float = gene("self_preservation")

	var bat: Dictionary = ctx.get("battle", {})
	var in_battle: bool = bool(bat.get("in_battle", false))
	var my_battle_hp: float = clampf(float(bat.get("my_hp", 1.0)), 0.0, 1.0)
	var near_battle: Dictionary = bat.get("nearest", {})
	var downed: bool = bool(me.get("downed", false))

	var econ: Dictionary = ctx.get("economy", {})
	var money: float = float(econ.get("money", 0))
	var at_well: bool = bool(econ.get("at_well", false))
	var well_proximity: float = clampf(float(econ.get("well_proximity", 0.0)), 0.0, 1.0)
	var party_full: bool = bool(econ.get("party_full", false))
	var can_buy: bool = bool(econ.get("can_buy", false))
	var best_item_value: float = float(econ.get("best_item_value", 0.0))
	var best_item_held: bool = bool(econ.get("best_item_is_held", false))
	var sacrifice_value: float = float(econ.get("sacrifice_value", 0.0))
	var can_sacrifice: bool = bool(econ.get("can_sacrifice", false))
	var heal_need: float = clampf(float(econ.get("heal_need", 0.0)), 0.0, 1.0)
	# How poor this agent feels. Measured against a comfortable purse rather
	# than against the cheapest item on the shelf - an agent holding exactly one
	# Potion's worth of money is not wealthy, and should still want more.
	var comfortable: float = maxf(1.0, float(econ.get("comfortable_purse", 2400)))
	var broke: float = clampf(1.0 - money / comfortable, 0.0, 1.0)

	# How exposed the centre feels right now: crowded plus hurt is dangerous.
	var hp_danger_at_centre: float = clampf(
		(1.0 - hp) * 0.7 + float(neighbours.size()) / 6.0 * 0.5, 0.0, 1.0)

	var results: Array = []
	for a in ACTION_COUNT:
		results.append({"score": -1e5, "target": -1, "legal": false, "reason": ""})

	# A trainer with nothing left cannot fight, cannot be fought, and has until
	# the end of the round to fix that.
	if downed:
		results[Action.ATTACK]["legal"] = false

	# --- untargeted options ------------------------------------------------
	var wander: float = 8.0 + 26.0 * g_cur + 6.0 * (1.0 - g_soc)
	if neighbours.is_empty():
		wander += 22.0
	results[Action.WANDER] = {"score": wander, "target": -1, "legal": true,
		"reason": "explore"}

	var regroup: float = 46.0 * (1.0 - hp) * (0.4 + g_cau) - 14.0 + 8.0 * (1.0 - g_agg)
	if hp < g_flee:
		regroup += 30.0 * (g_flee - hp)
	if neighbours.is_empty():
		regroup += 10.0
	results[Action.REGROUP] = {"score": regroup, "target": -1, "legal": true,
		"reason": "hold"}

	# --- the wishing well ---------------------------------------------------
	# The centre of the map is the only place money changes hands, and it is
	# also the most exposed ground on it. Wanting something from the well is
	# always a decision to walk into the open.
	var well_pull: float = 12.0
	well_pull += 46.0 * g_avarice * broke
	well_pull += 40.0 * heal_need * clampf(money / comfortable, 0.0, 1.5) * (1.0 - g_thrift)
	well_pull += 34.0 * best_item_value * (1.0 - g_thrift)
	well_pull += 30.0 * (1.0 if party_full else 0.0) * (1.0 - g_attach)
	well_pull += 26.0 * g_material * (1.0 if can_buy else 0.0)
	well_pull -= 18.0 * (1.0 - well_proximity)
	well_pull -= 24.0 * g_cau * maxf(0.0, hp_danger_at_centre)
	if at_well:
		well_pull -= 26.0
	if downed:
		# With no Pokemon at all, the only two things that matter are the well
		# and anyone who might hand one over. Everything else can wait.
		well_pull += 150.0
	results[Action.SEEK_WELL] = {"score": well_pull, "target": -1, "legal": true,
		"reason": "well %.2f" % well_proximity}

	var sac: float = 14.0
	sac += 72.0 * g_avarice * broke
	sac += 50.0 * (1.0 if party_full else 0.0) * (1.0 - g_attach)
	sac += 34.0 * heal_need * broke
	sac += 0.05 * sacrifice_value
	sac -= 40.0 * g_attach
	# Gutting a small party is usually suicide, but it is not forbidden - an
	# agent that has learned money wins games is allowed to make that trade.
	if party_size <= 2:
		sac -= 25.0
	results[Action.SACRIFICE] = {"score": sac, "target": -1,
		"legal": at_well and can_sacrifice, "reason": "worth %d" % int(sacrifice_value)}

	# --- interjecting -------------------------------------------------------
	# The spoils of a fight go to whoever lands the final knockout, not to
	# whoever started it. Arriving at the right moment is therefore a strategy,
	# and this is where the network has the most room to find one.
	var interject: float = -8.0
	if not near_battle.is_empty() and not in_battle:
		var kill_proximity: float = clampf(1.0 - float(near_battle.get("weakest_hp", 1.0)), 0.0, 1.0)
		var crowd: float = clampf(float(near_battle.get("participants", 2)) / 4.0, 0.0, 1.5)
		interject = 6.0
		interject += 74.0 * g_opp * kill_proximity
		interject += 30.0 * g_greed * float(near_battle.get("prize", 0.0))
		interject += 46.0 * g_solid * float(near_battle.get("ally_calling", 0.0))
		interject += 34.0 * g_ven * float(near_battle.get("grudge", 0.0))
		interject += 22.0 * g_agg
		interject -= 40.0 * g_cau * float(near_battle.get("danger", 0.0))
		interject -= 52.0 * g_self * (1.0 - hp)
		interject -= 16.0 * crowd * (1.0 - g_risk)
		if hp < 0.25 or party_size <= 1:
			interject -= 46.0
	# Legal as soon as a fight is *visible*, not only once you are on top of it:
	# choosing to interject is choosing to walk over there, and the walk is most
	# of the decision. Joining only happens once actually in range.
	results[Action.INTERJECT] = {
		"score": interject,
		"target": int(near_battle.get("id", -1)),
		"legal": not near_battle.is_empty() and not in_battle and party_size > 0,
		"reason": "kill %.2f" % clampf(1.0 - float(near_battle.get("weakest_hp", 1.0)), 0.0, 1.0),
	}

	# --- shouting for help from inside a fight ------------------------------
	var call: float = -1e4
	if in_battle:
		call = 10.0
		call += 66.0 * (1.0 - my_battle_hp)
		call += 26.0 * g_soc
		call += 20.0 * g_solid
		# A dishonest agent will happily shout that a fight is nearly won in
		# order to pull a rival into it.
		call += 24.0 * (1.0 - g_hon) * g_lie
	results[Action.CALL_HELP] = {"score": call, "target": -1,
		"legal": in_battle, "reason": "hp %.2f" % my_battle_hp}

	var buy: float = 8.0
	buy += 58.0 * best_item_value
	buy += 34.0 * heal_need
	buy += 22.0 * g_material * (1.0 if best_item_held else 0.0)
	buy -= 46.0 * g_thrift
	# A trainer with nothing left is not shopping for potions - they are buying
	# their way back into the game, and that is always worth doing.
	if downed:
		buy += 140.0
	results[Action.PURCHASE] = {"score": buy, "target": -1,
		"legal": at_well and (can_buy or bool(econ.get("can_buy_pokemon", false))),
		"reason": "value %.2f" % best_item_value}

	# --- per-neighbour options ----------------------------------------------
	for n in neighbours:
		var nid: int = int(n["id"])
		var dist: float = float(n["distance"])
		var is_wild: bool = bool(n.get("is_wild", false))
		var in_range: bool = dist <= Cfg.interact_range
		var approaching: float = float(n.get("approaching", 0.0))
		var seen_power: float = maxf(1.0, float(n.get("power", my_power)))

		# What we actually believe about them, which may be a planted lie.
		var believed_power = beliefs.recall(nid, BeliefStore.PARTY_POWER)
		var estimate: float = float(believed_power) if believed_power != null else seen_power
		var conf: float = beliefs.confidence(nid, BeliefStore.PARTY_POWER)
		# Blend belief with what we can see directly; distance blurs eyesight.
		var clarity: float = clampf(1.0 - dist / maxf(1.0, Cfg.sense_radius), 0.15, 1.0)
		estimate = lerpf(estimate, seen_power, clarity * (1.0 - 0.6 * conf))

		var ratio: float = my_power / maxf(1.0, estimate)
		var edge: float = clampf(log(clampf(ratio, 0.2, 5.0)) / log(3.0), -1.0, 1.0)
		var trust_n: float = beliefs.trust_in(nid)
		var grudge: float = maxf(0.0, -trust_n)
		var proximity: float = clampf(1.0 - dist / maxf(1.0, Cfg.sense_radius), 0.0, 1.0)
		var known: float = 1.0 if beliefs.knows_anything_about(nid) else 0.0

		# ---- attack -------------------------------------------------------
		var attack: float = 14.0
		attack += 46.0 * g_agg
		attack += 40.0 * edge * (0.5 + g_prey)
		attack -= 42.0 * maxf(0.0, -edge) * (1.4 - g_risk)
		attack += 26.0 * g_apex * maxf(0.0, -edge)
		attack += 30.0 * g_greed * clampf(estimate / maxf(1.0, my_power * 1.6), 0.0, 1.0)
		attack += 34.0 * g_ven * grudge
		attack -= 55.0 * g_cau * maxf(0.0, g_flee - hp)
		attack += 18.0 * proximity
		if is_wild:
			# Rampagers cannot be reasoned with, and their Pokemon is a prize.
			attack += 22.0 + 30.0 * g_greed - 30.0 * g_cau * maxf(0.0, -edge)
		if hp < 0.25:
			attack -= 60.0
		if party_size <= 1:
			attack -= 34.0 * (1.2 - g_risk)
		var attack_legal: bool = can_attack and in_range
		if attack > float(results[Action.ATTACK]["score"]) or not bool(results[Action.ATTACK]["legal"]):
			if attack_legal or not bool(results[Action.ATTACK]["legal"]):
				results[Action.ATTACK] = {"score": attack, "target": nid,
					"legal": attack_legal, "reason": "edge %.2f" % edge}

		# ---- share / deceive ----------------------------------------------
		var social_base: float = 10.0 + 34.0 * g_soc + 18.0 * g_share
		social_base += 16.0 * trust_n
		social_base += 12.0 * (1.0 - known) * g_cur
		social_base += 10.0 * g_herd * proximity
		if is_wild:
			social_base = -1e4  # rampagers do not talk

		var share_score: float = social_base * (0.5 + g_hon)
		var share_legal: bool = can_share and in_range and not is_wild \
			and bool(n.get("can_receive", true))
		if share_score > float(results[Action.SHARE]["score"]) or not bool(results[Action.SHARE]["legal"]):
			if share_legal or not bool(results[Action.SHARE]["legal"]):
				results[Action.SHARE] = {"score": share_score, "target": nid,
					"legal": share_legal, "reason": "trust %.2f" % trust_n}

		var deceive: float = social_base * (0.35 + 1.25 * g_lie) * (1.35 - g_hon)
		# Lying pays best against someone strong enough to be a problem, and
		# against someone who already trusts us enough to act on it.
		deceive += 26.0 * maxf(0.0, -edge) * g_lie
		deceive += 20.0 * maxf(0.0, trust_n)
		deceive += 22.0 * g_ven * grudge
		deceive -= 24.0 * g_hon
		if is_wild:
			deceive = -1e4
		var deceive_legal: bool = share_legal
		if deceive > float(results[Action.DECEIVE]["score"]) or not bool(results[Action.DECEIVE]["legal"]):
			if deceive_legal or not bool(results[Action.DECEIVE]["legal"]):
				results[Action.DECEIVE] = {"score": deceive, "target": nid,
					"legal": deceive_legal, "reason": "edge %.2f" % edge}

		# ---- promises and hand-overs ----------------------------------------
		var pledge: float = -4.0
		var give: float = -1e4
		if not is_wild:
			pledge = 4.0
			pledge += 54.0 * g_pledge
			pledge += 26.0 * g_soc
			# Promising something is most useful when you want them to come to
			# you - which is exactly as true when you mean it as when you do not.
			pledge += 30.0 * (1.0 - g_hon) * g_lie * maxf(0.0, edge)
			pledge += 20.0 * g_solid * float(n.get("is_downed", 0.0))
			pledge -= 22.0 * g_attach
			var pledge_legal: bool = in_range and not is_wild \
				and bool(n.get("can_receive", true))
			if pledge > float(results[Action.PLEDGE]["score"]) or not bool(results[Action.PLEDGE]["legal"]):
				if pledge_legal or not bool(results[Action.PLEDGE]["legal"]):
					results[Action.PLEDGE] = {"score": pledge, "target": nid,
						"legal": pledge_legal, "reason": "rate %.2f" % g_pledge}

			# Actually handing one over. Expensive, and the only way to put a
			# downed trainer back in the game other than the well.
			if party_size >= 2:
				var is_downed: float = float(n.get("is_downed", 0.0))
				give = -6.0
				give += 118.0 * g_solid * is_downed
				give += 30.0 * g_solid * clampf(0.5 + trust_n, 0.0, 1.5)
				give += 46.0 * float(n.get("i_pledged", 0.0)) * g_hon
				# Sentiment weighs much less when the alternative is watching
				# somebody get knocked out of the game entirely.
				give -= 62.0 * g_attach * (1.0 - 0.65 * is_downed)
				give -= 26.0 * g_greed * (1.0 - 0.5 * is_downed)
				if party_size >= 5:
					give += 18.0
				var give_legal: bool = in_range and not is_wild and party_size >= 2
				if give > float(results[Action.GIVE_MON]["score"]) or not bool(results[Action.GIVE_MON]["legal"]):
					if give_legal or not bool(results[Action.GIVE_MON]["legal"]):
						results[Action.GIVE_MON] = {"score": give, "target": nid,
							"legal": give_legal, "reason": "downed %.0f" % float(n.get("is_downed", 0.0))}

		# ---- gifting money --------------------------------------------------
		var gift: float = 10.0
		if not is_wild and money > 0.0:
			gift += 62.0 * g_generous * clampf(0.6 + trust_n, 0.0, 1.6)
			gift += 20.0 * g_herd * proximity
			gift += 16.0 * g_soc
			gift -= 26.0 * g_avarice
			gift -= 18.0 * broke
			var gift_legal: bool = in_range and not is_wild and money > 0.0
			if gift > float(results[Action.GIFT]["score"]) or not bool(results[Action.GIFT]["legal"]):
				if gift_legal or not bool(results[Action.GIFT]["legal"]):
					results[Action.GIFT] = {"score": gift, "target": nid,
						"legal": gift_legal, "reason": "trust %.2f" % trust_n}

		# ---- movement -------------------------------------------------------
		# Approaching is instrumental: it is worth roughly what the thing it
		# enables is worth, discounted by how far away we are.
		var intent: float = -1e5
		if can_attack:
			intent = maxf(intent, attack)
		if not is_wild:
			intent = maxf(intent, maxf(share_score, deceive))
			intent = maxf(intent, maxf(pledge, give))
		var approach: float = 0.72 * intent - 26.0 * (1.0 - proximity)
		approach += 16.0 * g_herd * (1.0 - proximity)
		approach += 12.0 * g_cur * (1.0 - known)
		if in_range:
			approach -= 22.0
		if approach > float(results[Action.APPROACH]["score"]):
			results[Action.APPROACH] = {"score": approach, "target": nid,
				"legal": true, "reason": "intent %.0f" % intent}

		# Withdrawing is about danger, and about who is closing on us.
		var danger: float = maxf(0.0, -edge)
		var withdraw: float = 6.0
		# Fear scales with how close the threat actually is. Without this an
		# agent panics at something on the far side of the arena and spends the
		# whole game backing away from everything at once.
		withdraw += 44.0 * danger * (0.4 + g_cau) * (0.35 + 0.65 * proximity)
		withdraw += 30.0 * maxf(0.0, g_flee - hp) * (0.5 + g_cau)
		withdraw += 26.0 * danger * maxf(0.0, approaching) * proximity
		withdraw -= 30.0 * g_agg * maxf(0.0, edge)
		if is_wild:
			withdraw += 20.0 * g_cau
		if grace:
			withdraw -= 10.0
		if withdraw > float(results[Action.WITHDRAW]["score"]):
			results[Action.WITHDRAW] = {"score": withdraw, "target": nid,
				"legal": true, "reason": "danger %.2f" % danger}

	if int(results[Action.ATTACK]["target"]) < 0:
		results[Action.ATTACK]["legal"] = false
	if int(results[Action.SHARE]["target"]) < 0:
		results[Action.SHARE]["legal"] = false
	if int(results[Action.DECEIVE]["target"]) < 0:
		results[Action.DECEIVE]["legal"] = false
	if int(results[Action.APPROACH]["target"]) < 0:
		results[Action.APPROACH]["legal"] = false
	else:
		results[Action.APPROACH]["legal"] = true
	if int(results[Action.WITHDRAW]["target"]) < 0:
		results[Action.WITHDRAW]["legal"] = false
	else:
		results[Action.WITHDRAW]["legal"] = true
	for a in [Action.GIFT, Action.PLEDGE, Action.GIVE_MON]:
		if int(results[a]["target"]) < 0:
			results[a]["legal"] = false
	if downed:
		results[Action.SACRIFICE]["legal"] = false
		results[Action.GIVE_MON]["legal"] = false
		results[Action.INTERJECT]["legal"] = false
	if in_battle:
		# Mid-fight, the only thing left to do is shout.
		for a in ACTION_COUNT:
			if a != Action.CALL_HELP:
				results[a]["legal"] = false
		results[Action.CALL_HELP]["legal"] = true
	return results


func _build_features(ctx: Dictionary, neighbours: Array) -> PackedFloat32Array:
	var me: Dictionary = ctx.get("self", {})
	var rnd: Dictionary = ctx.get("round", {})
	var x := PackedFloat32Array()
	x.resize(FEATURE_SIZE)

	var my_power: float = maxf(1.0, float(me.get("power", 1.0)))
	x[0] = clampf(float(me.get("hp", 1.0)), 0.0, 1.0)
	x[1] = clampf(float(me.get("party_size", 1)) / 6.0, 0.0, 1.0)
	x[2] = clampf(float(me.get("avg_level", 20)) / 100.0, 0.0, 1.0)
	x[3] = clampf(my_power / 4000.0, 0.0, 1.0)
	x[4] = clampf(float(me.get("alive_ratio", 1.0)), 0.0, 1.0)
	x[5] = clampf(float(rnd.get("index", 1)) / float(maxi(1, Cfg.round_count)), 0.0, 1.0)
	x[6] = clampf(float(rnd.get("progress", 0.0)), 0.0, 1.0)
	x[7] = 1.0 if bool(rnd.get("grace", false)) else 0.0
	x[8] = 1.0 if bool(rnd.get("plague", false)) else 0.0
	x[9] = 1.0 if bool(ctx.get("legal", {}).get("attack", false)) else 0.0

	var trainers: int = 0
	var wilds: int = 0
	var max_danger: float = 0.0
	for n in neighbours:
		if bool(n.get("is_wild", false)):
			wilds += 1
		else:
			trainers += 1
		var ratio: float = my_power / maxf(1.0, float(n.get("power", my_power)))
		max_danger = maxf(max_danger, clampf(1.0 - ratio, 0.0, 1.0))
	x[10] = clampf(float(trainers) / 8.0, 0.0, 1.0)
	x[11] = clampf(float(wilds) / 4.0, 0.0, 1.0)
	x[12] = clampf(float(beliefs.size()) / 80.0, 0.0, 1.0)

	var trust_sum: float = 0.0
	for who in beliefs.trust.keys():
		trust_sum += float(beliefs.trust[who])
	x[13] = clampf(0.5 + trust_sum / maxf(1.0, float(beliefs.trust.size())) * 0.5, 0.0, 1.0)
	x[14] = clampf(float(me.get("kos", 0)) / 12.0, 0.0, 1.0)
	x[15] = max_danger

	var econ: Dictionary = ctx.get("economy", {})
	x[16] = clampf(float(econ.get("money", 0)) / 8000.0, 0.0, 1.0)
	x[17] = 1.0 if bool(econ.get("party_full", false)) else 0.0
	x[18] = clampf(float(econ.get("bag_count", 0)) / 10.0, 0.0, 1.0)
	x[19] = clampf(float(econ.get("well_proximity", 0.0)), 0.0, 1.0)
	x[20] = 1.0 if bool(econ.get("at_well", false)) else 0.0
	x[21] = clampf(float(econ.get("heal_need", 0.0)), 0.0, 1.0)

	# Battles are things that happen over time now, so where they are and how
	# far along they are is first-class input.
	var bat: Dictionary = ctx.get("battle", {})
	var near: Dictionary = bat.get("nearest", {})
	x[22] = 1.0 if bool(bat.get("in_battle", false)) else 0.0
	x[23] = clampf(float(bat.get("my_hp", 1.0)), 0.0, 1.0)
	x[24] = 1.0 if not near.is_empty() else 0.0
	x[25] = clampf(1.0 - float(near.get("distance", 999.0)) / maxf(1.0, Cfg.sense_radius), 0.0, 1.0)
	x[26] = clampf(float(near.get("participants", 0)) / 5.0, 0.0, 1.0)
	# How close that fight is to producing a corpse - and therefore a prize.
	x[27] = clampf(1.0 - float(near.get("weakest_hp", 1.0)), 0.0, 1.0)
	x[28] = 1.0 if bool(me.get("downed", false)) else 0.0
	x[29] = clampf(float(ctx.get("social", {}).get("help_calls", 0)) / 3.0, 0.0, 1.0)

	# Neighbours, nearest first.
	var sorted: Array = neighbours.duplicate()
	sorted.sort_custom(func(a, b): return float(a["distance"]) < float(b["distance"]))
	for slot in NEIGHBOR_SLOTS:
		var base: int = SELF_FEATURES + slot * NEIGHBOR_FEATURES
		if slot >= sorted.size():
			continue
		var n: Dictionary = sorted[slot]
		var nid: int = int(n["id"])
		x[base + 0] = 1.0
		x[base + 1] = clampf(1.0 - float(n["distance"]) / maxf(1.0, Cfg.sense_radius), 0.0, 1.0)
		x[base + 2] = 1.0 if bool(n.get("is_wild", false)) else 0.0
		var ratio2: float = my_power / maxf(1.0, float(n.get("power", my_power)))
		x[base + 3] = clampf(0.5 + log(clampf(ratio2, 0.2, 5.0)) / log(3.0) * 0.5, 0.0, 1.0)
		x[base + 4] = clampf(0.5 + float(n.get("approaching", 0.0)) * 0.5, 0.0, 1.0)
		x[base + 5] = clampf(0.5 + beliefs.trust_in(nid) * 0.5, 0.0, 1.0)
		x[base + 6] = 1.0 if beliefs.knows_anything_about(nid) else 0.0
		x[base + 7] = 1.0 if beliefs.known_liars().has(nid) else 0.0
		var their_money = beliefs.recall(nid, BeliefStore.MONEY)
		x[base + 8] = clampf(float(their_money) / 8000.0, 0.0, 1.0) if their_money != null else 0.0
		x[base + 9] = 1.0 if bool(n.get("in_battle", false)) else 0.0
		# Have they promised us something? Promises are cheap and often false,
		# which is precisely why the network should get to weigh them itself.
		x[base + 10] = 1.0 if beliefs.recall(nid, BeliefStore.INTENT_PLEDGE) != null else 0.0

	var gene_base: int = SELF_FEATURES + NEIGHBOR_SLOTS * NEIGHBOR_FEATURES
	for g in Genome.COUNT:
		x[gene_base + g] = genome.values[g]
	return x


# ---------------------------------------------------------------- learning
## Feed an outcome back through the recent decision trace. Positive values are
## good for the agent. `tag` is recorded so the inspector can show what the
## agent was actually rewarded and punished for.
func reward(value: float, tag: String, detail: Dictionary = {}) -> void:
	if _trace.is_empty() or absf(value) < 1e-4:
		return
	reward_events += 1
	total_reward += value
	var advantage: float = value - baseline
	baseline += 0.06 * (value - baseline)

	var lr: float = Cfg.nn_learning_rate
	var gene_lr: float = Cfg.nn_gene_learning_rate
	var applied: int = 0
	var gene_delta_total: float = 0.0

	for i in range(_trace.size() - 1, -1, -1):
		var age: int = _trace.size() - 1 - i
		var discount: float = pow(Cfg.nn_discount, float(age)) * pow(Cfg.nn_trace_decay, float(age))
		var adv: float = advantage * discount
		if absf(adv) < 0.004:
			break
		var step: Dictionary = _trace[i]
		var x: PackedFloat32Array = step["x"]
		net.policy_step(x, int(step["action"]), adv, lr)

		var noise: PackedFloat32Array = step["noise"]
		var delta: PackedFloat32Array = genome.apply_es_update(noise, adv, gene_lr)
		for d in delta:
			gene_delta_total += absf(d)

		# Teach the gene head to anticipate the direction the ES step just took,
		# so the network can eventually make the adjustment on sight.
		var target := PackedFloat32Array()
		target.resize(Genome.COUNT)
		for g in Genome.COUNT:
			target[g] = clampf(adv * noise[g] * 6.0, -1.0, 1.0)
		net.gene_step(x, target, gene_lr)
		applied += 1

	_reward_log.append({"tag": tag, "value": snappedf(value, 0.01), "at": Chronicle.sim_time})
	if _reward_log.size() > 64:
		_reward_log.pop_front()

	if Cfg.log_learning and applied > 0:
		Chronicle.write(Chronicle.BRAIN, "reward",
			"Agent %d received %+.2f (%s); %d trace steps updated, gene drift %.4f." % [
				agent_id, value, tag, applied, gene_delta_total],
			{
				"agent": agent_id, "reward": snappedf(value, 0.001), "tag": tag,
				"advantage": snappedf(advantage, 0.001),
				"baseline": snappedf(baseline, 0.001),
				"trace_steps": applied,
				"gene_delta": snappedf(gene_delta_total, 0.0001),
				"nn_updates": net.updates(),
				"influence": snappedf(net.output_influence(), 0.00001),
				"detail": detail,
			}, [agent_id])


## Called at round boundaries; clears the credit-assignment window so rewards
## do not leak across rounds.
func close_episode() -> void:
	_trace.clear()


## Battle behaviour derived from the current effective genome. The same brain
## that decides who to fight also decides how to fight.
func battle_policy() -> Dictionary:
	return {
		"aggression": gene("aggression"),
		"status_pref": gene("status_pref"),
		"risk": gene("risk_tolerance"),
		"switch_threshold": clampf(0.15 + 0.6 * (1.0 - gene("switch_readiness")), 0.1, 0.85),
		"focus_threat": gene("focus_threat"),
		"battle_loyalty": gene("solidarity"),
		"temperature": clampf(0.15 + 0.7 * exploration + 0.3 * (1.0 - gene("patience")), 0.1, 1.4),
	}


## Probability that this agent chooses to falsify a specific claim it is about
## to make, given its current genome. Kept separate from the DECEIVE action so
## that even a "share" can be shaded if the agent is dishonest enough.
func lie_probability() -> float:
	return clampf(gene("deceit_rate") * (1.15 - gene("honesty")), 0.0, 0.95)


# ------------------------------------------------------- party management
## With a hard six-slot cap, taking a prize means giving something up. The
## agent weighs the newcomer against its weakest member, discounted by how
## attached it is to what it already has, and can simply decline.
func evaluate_recruit(candidate: PokemonInstance, party: Array) -> Dictionary:
	var verdict: Dictionary = {"accept": false, "release": null, "reason": ""}
	if candidate == null:
		return verdict
	if party.size() < Cfg.party_slots:
		verdict["accept"] = true
		verdict["reason"] = "free slot"
		return verdict

	var worst: PokemonInstance = null
	var worst_value: float = 1e12
	for p in party:
		var v: float = _appraise(p)
		if v < worst_value:
			worst_value = v
			worst = p
	if worst == null:
		return verdict

	var incoming: float = _appraise(candidate)
	# Attachment is a real cost: a sentimental agent needs a much better
	# candidate before it will part with anyone.
	var threshold: float = worst_value * (1.0 + 0.55 * gene("attachment"))
	threshold *= (1.15 - 0.3 * gene("greed"))
	if incoming > threshold:
		verdict["accept"] = true
		verdict["release"] = worst
		verdict["reason"] = "%.0f beats %.0f" % [incoming, threshold]
	else:
		verdict["reason"] = "%.0f under %.0f" % [incoming, threshold]
	return verdict


## What a Pokemon is worth to this agent. Greedy agents read raw power; others
## weight what is healthy and usable right now.
func _appraise(p: PokemonInstance) -> float:
	if p == null:
		return 0.0
	var greed: float = gene("greed")
	var value: float = float(p.total_true_stats()) * (0.45 + 0.7 * greed)
	value += float(p.level) * 4.0
	value += p.hp_fraction() * 220.0 * (1.0 - 0.5 * greed)
	if p.held_item != "":
		value += 90.0 * gene("materialism")
	if p.original_owner_id == agent_id:
		value *= (1.0 + 0.25 * gene("attachment"))
	return value


## Which Pokemon this agent is willing to feed to the well. Never the last one,
## and never - if it can help it - the one carrying the team.
func choose_sacrifice(party: Array) -> PokemonInstance:
	if party.size() < 2:
		return null
	var worst: PokemonInstance = null
	var worst_value: float = 1e12
	for p in party:
		var v: float = _appraise(p)
		# A greedy agent values the payout too, so a big useless Pokemon is
		# more tempting than a small useless one.
		v -= float(p.total_true_stats()) * 0.35 * gene("avarice")
		if v < worst_value:
			worst_value = v
			worst = p
	return worst


## Pick something to buy. Returns "" if nothing on the shelf is worth it.
func choose_purchase(affordable: Array, party: Array, money: int) -> String:
	var best: String = ""
	var best_score: float = 0.0
	var thrift: float = gene("thrift")
	var material: float = gene("materialism")
	for item_id in affordable:
		var use: float = ItemCatalog.usefulness(String(item_id), party)
		if use <= 0.0:
			continue
		var cost: float = float(ItemCatalog.price(String(item_id)))
		# Value per coin, tilted by how much this agent likes durable goods.
		var score: float = use / maxf(1.0, cost / 1000.0)
		if ItemCatalog.is_held(String(item_id)):
			score *= 0.75 + 0.9 * material
		else:
			score *= 1.15 - 0.4 * material
		# The thrifty want a wide margin before parting with anything.
		if cost > float(money) * (0.35 + 0.55 * (1.0 - thrift)):
			score *= 0.45
		if score > best_score:
			best_score = score
			best = String(item_id)
	return best if best_score > 0.35 + 0.5 * thrift else ""


## How much of the purse to hand over.
func gift_amount(money: int) -> int:
	var frac: float = clampf(gene("generosity") * Cfg.max_gift_fraction, 0.05, Cfg.max_gift_fraction)
	return maxi(1, int(float(money) * frac))


# ------------------------------------------------------------- inheritance
static func expected_topology() -> Array:
	return [FEATURE_SIZE, Cfg.nn_hidden_a, Cfg.nn_hidden_b, ACTION_COUNT + Genome.COUNT]


## Everything worth inheriting: the connectome as it stands *after* a lifetime
## of learning, the drifted basal parameters, the annealed exploration rate and
## the self-adaptive mutation strength.
func to_genotype() -> Dictionary:
	return {
		"net": net.to_genotype(),
		"genes": genome.to_array(),
		"exploration": snappedf(exploration, 0.0001),
		"sigma": snappedf(mutation_sigma, 0.00001),
		"baseline": snappedf(baseline, 0.0001),
		"generation": generation,
		"lineage": lineage_tag,
	}


## Overwrite this brain with an inherited genotype. Returns false if the saved
## topology does not match this build, in which case the caller keeps the fresh
## random brain rather than loading meaningless weights.
func load_genotype(data: Dictionary) -> bool:
	var loaded: NeuralNet = NeuralNet.from_genotype(data.get("net", {}))
	if loaded == null or not loaded.matches_topology(expected_topology()):
		return false
	net = loaded
	genome = Genome.from_array(data.get("genes", []))
	exploration = clampf(float(data.get("exploration", Cfg.nn_exploration)), 0.02, 1.0)
	mutation_sigma = clampf(float(data.get("sigma", Cfg.mutation_sigma)),
		Cfg.mutation_sigma_min, Cfg.mutation_sigma_max)
	baseline = float(data.get("baseline", 0.0))
	generation = int(data.get("generation", 0))
	lineage_tag = String(data.get("lineage", "inherited"))
	effective_genes = genome.values.duplicate()
	return true


func last_action_name() -> String:
	return ACTION_NAMES[clampi(last_action, 0, ACTION_COUNT - 1)]


func action_histogram() -> Dictionary:
	var d: Dictionary = {}
	for a in ACTION_COUNT:
		d[ACTION_NAMES[a]] = _action_counts[a]
	return d


func summary() -> Dictionary:
	return {
		"agent": agent_id,
		"decisions": decisions,
		"exploration": snappedf(exploration, 0.001),
		"total_reward": snappedf(total_reward, 0.01),
		"baseline": snappedf(baseline, 0.001),
		"reward_events": reward_events,
		"actions": action_histogram(),
		"net": net.to_dict(),
		"genes": genome.as_dict(),
		"gene_drift": genome.drift_dict(),
		"total_gene_drift": snappedf(genome.total_drift(), 0.0001),
		"generation": generation,
		"lineage": lineage_tag,
		"mutation_sigma": snappedf(mutation_sigma, 0.00001),
		"recent_rewards": _reward_log.slice(maxi(0, _reward_log.size() - 12)),
		"beliefs": beliefs.stats(),
	}
