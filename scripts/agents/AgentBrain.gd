class_name AgentBrain
extends RefCounted
## The decision-maker behind one simulated player.
##
## Pipeline, once per decision tick (Cfg.decision_hz):
##
##   perception  ->  feature vector (68 floats)
##                     |
##                     v
##               neural network  ->  policy bias (7)  +  gene offsets (20)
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
	REGROUP,    ## hold still, recover, watch
}

const ACTION_COUNT: int = 7
const ACTION_NAMES: PackedStringArray = [
	"approach", "withdraw", "wander", "share", "deceive", "attack", "regroup",
]

const NEIGHBOR_SLOTS: int = 4
const NEIGHBOR_FEATURES: int = 8
const SELF_FEATURES: int = 16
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


func _init(id: int, rng: RandomStream) -> void:
	agent_id = id
	stream = rng
	genome = Genome.new(rng)
	net = NeuralNet.new(FEATURE_SIZE, Cfg.nn_hidden_a, Cfg.nn_hidden_b,
		ACTION_COUNT, Genome.COUNT, rng)
	beliefs = BeliefStore.new(id)
	beliefs.set_stream(rng)
	exploration = Cfg.nn_exploration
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
	for a in ACTION_COUNT:
		var basal: float = float(scored[a]["score"])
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
	var grace: bool = bool(rnd.get("grace", false))
	var can_attack: bool = bool(legal.get("attack", false)) and not grace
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

	var results: Array = []
	for a in ACTION_COUNT:
		results.append({"score": -1e5, "target": -1, "legal": false, "reason": ""})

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
		"reason": "recover"}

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

		# ---- movement -------------------------------------------------------
		# Approaching is instrumental: it is worth roughly what the thing it
		# enables is worth, discounted by how far away we are.
		var intent: float = -1e5
		if can_attack:
			intent = maxf(intent, attack)
		if not is_wild:
			intent = maxf(intent, maxf(share_score, deceive))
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
		withdraw += 60.0 * danger * (0.4 + g_cau)
		withdraw += 34.0 * maxf(0.0, g_flee - hp) * (0.5 + g_cau)
		withdraw += 26.0 * danger * maxf(0.0, approaching)
		withdraw -= 30.0 * g_agg * maxf(0.0, edge)
		withdraw += 14.0 * proximity * danger
		if is_wild:
			withdraw += 20.0 * g_cau
		if grace:
			withdraw -= 25.0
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
		"temperature": clampf(0.15 + 0.7 * exploration + 0.3 * (1.0 - gene("patience")), 0.1, 1.4),
	}


## Probability that this agent chooses to falsify a specific claim it is about
## to make, given its current genome. Kept separate from the DECEIVE action so
## that even a "share" can be shaded if the agent is dishonest enough.
func lie_probability() -> float:
	return clampf(gene("deceit_rate") * (1.15 - gene("honesty")), 0.0, 0.95)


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
		"recent_rewards": _reward_log.slice(maxi(0, _reward_log.size() - 12)),
		"beliefs": beliefs.stats(),
	}
