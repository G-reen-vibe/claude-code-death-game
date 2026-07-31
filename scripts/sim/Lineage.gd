extends Node
## Lineage (autoload)
##
## The thing that makes this a training run rather than a game. One game is one
## generation; when it ends, the survivors are ranked, bred, and their offspring
## play the next game. It never stops.
##
## The design problem is preserving what an agent learned. A network that spent
## ten rounds discovering when to fight and when to walk away has that knowledge
## distributed across three thousand weights, and almost anything you do to
## those weights destroys it. Five mechanisms protect it:
##
## 1. LAMARCKIAN INHERITANCE. Agents learn online during a game (REINFORCE on
##    the policy head, an evolution-strategy update on the basal genes). What
##    gets inherited is the connectome as it stands at the *end* of the game,
##    not the one the agent was born with. Nothing a survivor learned is thrown
##    away. This is biologically false and computationally excellent: it turns
##    every game into both an evaluation and a training epoch.
##
## 2. VERBATIM ELITISM. The top slice by fitness is copied bit-for-bit into the
##    next generation - no crossover, no mutation, no noise. The best-known
##    connectome cannot be degraded by bad luck in the breeding step, so the
##    population's best-ever behaviour is monotonically preserved.
##
## 3. NEURON-WISE CROSSOVER. Two networks that learned independently have no
##    reason to have put the same concept in the same hidden unit, so mixing
##    individual weights splices halves of unrelated features together and
##    ruins both parents. Offspring instead inherit whole neurons - a unit's
##    entire incoming weight vector plus its bias - which is the smallest piece
##    that still computes something on its own.
##
## 4. CHAMPION ARCHIVE. The single best genotype ever seen is persisted apart
##    from the population. If the pool regresses for several generations - a
##    run of unlucky arenas, a collapse into some degenerate strategy - the
##    champion is re-injected. Long-run progress cannot be undone by a bad week.
##
## 5. SELF-ADAPTIVE MUTATION. Each genotype carries its own mutation sigma,
##    itself mutated log-normally. Lineages that have converged quieten their
##    own search; lineages that are struggling widen it. Nobody has to tune a
##    global mutation schedule by hand.
##
## The whole pool, the archive and the generation counter are written to
## user://lineage/pool.json after every generation, so "forever" survives the
## process being killed. Restarting resumes from the last completed generation.

signal generation_completed(summary: Dictionary)

const POOL_VERSION: int = 3

var generation: int = 0
## Array of genotype dictionaries, one per roster slot.
var pool: Array = []
var champion: Dictionary = {}
var champion_fitness: float = -1e12
var champion_generation: int = -1
var history: Array = []          ## compact per-generation summaries
var stagnant_generations: int = 0

var master_seed: int = 0
var _stream: RandomStream
var _loaded_from_disk: bool = false
var _debug_checksums: bool = false


func _ready() -> void:
	set_master_seed(Cfg.seed_value)


## Anchor the whole training run. Re-seeds the breeding stream, which is why
## this is a function and not a bare assignment: the autoloads run before the
## command line is parsed, so the seed arrives after _ready().
func set_master_seed(value: int) -> void:
	master_seed = value
	_reseed_for_generation()


## Breeding randomness is derived from (master_seed, generation) alone. It does
## not carry state forward from the previous generation, so a run resumed from
## disk at generation N breeds exactly as an uninterrupted run would.
func _reseed_for_generation() -> void:
	_stream = RandomStream.new(master_seed ^ 0x5EED11FE ^ (generation * 0x9E3779B1))


## Seed for game number `g`. Derived from the master seed so an entire training
## run - every generation of it - is reproducible from one number.
func seed_for_generation(g: int) -> int:
	var h: int = (master_seed ^ (g * 0x9E3779B1)) & 0x7FFFFFFF
	h = (h ^ (h >> 15)) & 0x7FFFFFFF
	h = (h * 0x2545F491) & 0x7FFFFFFF
	return (h ^ (h >> 13)) & 0x7FFFFFFF


func has_pool() -> bool:
	return not pool.is_empty()


## Genotype for roster slot `index`, or {} if the pool has not been seeded yet
## (generation zero, where every agent starts from a fresh random brain).
func genotype_for(index: int) -> Dictionary:
	if index < 0 or index >= pool.size():
		return {}
	return pool[index]


# ------------------------------------------------------------------ fitness
## What the population is being selected for.
##
## Survival dominates - it is the actual objective - but a flat survive/die
## signal gives almost no gradient in a game where most agents die, so the
## score also rewards how far they got, what they did on the way, and what they
## were holding at the end. Money and item use are in there because otherwise
## the whole economy would be invisible to selection.
func fitness_of(record: Dictionary) -> float:
	var score: float = 0.0
	score += 26.0 * float(record.get("rounds_survived", 0))
	if bool(record.get("alive", false)):
		score += 180.0
	score += 14.0 * float(record.get("wins", 0))
	score -= 5.0 * float(record.get("losses", 0))
	score += 9.0 * float(record.get("steals", 0))
	score += 18.0 * float(record.get("rampagers_felled", 0))
	score += 0.045 * float(record.get("party_power", 0.0))
	score += 6.0 * float(record.get("party_size", 0))
	# Money is only worth anything if it moved: hoarding to the end is worth
	# less than having converted it into Pokemon that survived.
	score += 0.004 * float(record.get("money", 0))
	score += 0.010 * float(record.get("money_earned", 0))
	score += 3.0 * float(record.get("items_used", 0))
	score += 2.0 * float(record.get("purchases", 0))
	# Deception is not rewarded or punished directly - only through what it wins
	# or costs. Getting caught is already priced into losses and reputation.
	return score


# ----------------------------------------------------------------- breeding
## Rank this generation, archive the champion, and build the next pool.
## `entries` is [{record, genotype}] - one per roster slot.
func advance_generation(entries: Array, roster_size: int, extra: Dictionary = {}) -> Dictionary:
	_reseed_for_generation()
	var scored: Array = []
	for e in entries:
		var record: Dictionary = e.get("record", {})
		scored.append({
			"fitness": fitness_of(record),
			"genotype": e.get("genotype", {}),
			"record": record,
		})
	scored.sort_custom(func(a, b): return float(a["fitness"]) > float(b["fitness"]))

	var best: float = float(scored[0]["fitness"]) if not scored.is_empty() else 0.0
	var worst: float = float(scored[scored.size() - 1]["fitness"]) if not scored.is_empty() else 0.0
	var mean: float = 0.0
	for s in scored:
		mean += float(s["fitness"])
	mean /= maxf(1.0, float(scored.size()))

	# --- champion archive ---------------------------------------------------
	var new_champion: bool = false
	if not scored.is_empty() and best > champion_fitness:
		champion = (scored[0]["genotype"] as Dictionary).duplicate(true)
		champion_fitness = best
		champion_generation = generation
		stagnant_generations = 0
		new_champion = true
	else:
		stagnant_generations += 1

	var survivors: Array = []
	for s in scored:
		if bool((s["record"] as Dictionary).get("alive", false)):
			survivors.append(s)

	# --- build the next pool ------------------------------------------------
	var elites: int = clampi(int(round(float(roster_size) * Cfg.elite_fraction)), 1, roster_size)
	var immigrants: int = clampi(int(round(float(roster_size) * Cfg.immigrant_fraction)),
		0, roster_size - elites)
	var next_pool: Array = []
	var composition: Dictionary = {"elite": 0, "crossover": 0, "clone": 0,
		"immigrant": 0, "champion": 0}

	# Elites, untouched. This is the guarantee that the best connectome found
	# so far survives the generation boundary exactly as it was.
	for i in mini(elites, scored.size()):
		var g: Dictionary = (scored[i]["genotype"] as Dictionary).duplicate(true)
		g["lineage"] = "elite"
		g["generation"] = generation + 1
		g["exploration"] = maxf(0.02, float(g.get("exploration", Cfg.nn_exploration))
			* Cfg.inherited_exploration_decay)
		next_pool.append(g)
		composition["elite"] += 1

	# If the population has been going backwards, put the archived champion
	# back on the board.
	if stagnant_generations >= Cfg.champion_patience and not champion.is_empty():
		var revived: Dictionary = champion.duplicate(true)
		revived["lineage"] = "champion_revival"
		revived["generation"] = generation + 1
		next_pool.append(revived)
		composition["champion"] += 1
		stagnant_generations = 0

	# Parents: survivors if there are any, otherwise the best of a wipeout.
	var parents: Array = survivors if survivors.size() >= 2 else scored.slice(0,
		maxi(2, mini(scored.size(), elites * 2)))
	if parents.is_empty():
		parents = scored

	while next_pool.size() < roster_size - immigrants and not parents.is_empty():
		var a: Dictionary = _tournament(parents)
		var child: Dictionary
		if parents.size() >= 2 and _stream.chance(Cfg.crossover_fraction):
			var b: Dictionary = _tournament(parents)
			child = _breed(a, b)
			composition["crossover"] += 1
		else:
			child = _clone_and_mutate(a)
			composition["clone"] += 1
		child["generation"] = generation + 1
		next_pool.append(child)

	while next_pool.size() < roster_size:
		next_pool.append({})  # empty genotype = fresh random brain
		composition["immigrant"] += 1

	# Shuffle so lineage does not correlate with spawn position.
	_stream.shuffle(next_pool)
	pool = next_pool
	generation += 1

	var summary: Dictionary = {
		"generation": generation - 1,
		"next_generation": generation,
		"roster": roster_size,
		"survivors": survivors.size(),
		"fitness": {
			"best": snappedf(best, 0.01),
			"mean": snappedf(mean, 0.01),
			"worst": snappedf(worst, 0.01),
		},
		"champion": {
			"fitness": snappedf(champion_fitness, 0.01),
			"generation": champion_generation,
			"new": new_champion,
		},
		"stagnant_generations": stagnant_generations,
		"composition": composition,
		"best_agent": scored[0]["record"] if not scored.is_empty() else {},
	}
	for k in extra.keys():
		summary[k] = extra[k]

	history.append({
		"g": summary["generation"],
		"best": summary["fitness"]["best"],
		"mean": summary["fitness"]["mean"],
		"survivors": survivors.size(),
		"champion": snappedf(champion_fitness, 0.01),
	})
	if history.size() > 20000:
		history = history.slice(history.size() - 10000)

	Chronicle.write(Chronicle.LINEAGE, "generation",
		"Generation %d complete: %d survivors, best fitness %.1f (mean %.1f)%s. Next pool: %s." % [
			int(summary["generation"]), survivors.size(), best, mean,
			", NEW CHAMPION" if new_champion else "", JSON.stringify(composition)],
		summary)

	if _debug_checksums:
		# --checksums prints a digest of the bred pool. Two runs of the same
		# master seed must print the same sequence; it is the cheapest way to
		# confirm a training run actually reproduced.
		print("[pool] g%d in=%s out=%s fitsum=%.4f" % [generation,
			_genotype_list_checksum(entries, "genotype"), pool_checksum(),
			_fitness_sum(scored)])
	save()
	generation_completed.emit(summary)
	return summary


## Order-sensitive digest of the entire pool, for verifying that breeding is
## reproducible. Cheap enough to leave in.
func pool_checksum() -> String:
	var acc: int = 1469598103
	for i in pool.size():
		var g: Dictionary = pool[i]
		var genes: Array = g.get("genes", [])
		for v in genes:
			acc = (acc * 31 + int(round(float(v) * 100000.0))) & 0x7FFFFFFF
		for blob in g.get("net", {}).get("blobs", []):
			var w: String = String(blob.get("w", ""))
			acc = (acc * 31 + w.length()) & 0x7FFFFFFF
			acc = (acc * 31 + w.hash()) & 0x7FFFFFFF
	return "%08x" % acc


## Digest of a list of {genotype: ...} entries, so the breeding input can be
## compared against the breeding output when hunting reproducibility bugs.
func _genotype_list_checksum(entries: Array, key: String) -> String:
	var acc: int = 1469598103
	for e in entries:
		var g: Dictionary = e.get(key, {})
		for v in g.get("genes", []):
			acc = (acc * 31 + int(round(float(v) * 100000.0))) & 0x7FFFFFFF
		for blob in g.get("net", {}).get("blobs", []):
			acc = (acc * 31 + String(blob.get("w", "")).hash()) & 0x7FFFFFFF
	return "%08x" % acc


func _fitness_sum(scored: Array) -> float:
	var total: float = 0.0
	for s in scored:
		total += float(s["fitness"])
	return total


func _tournament(candidates: Array) -> Dictionary:
	var best: Dictionary = {}
	var best_fit: float = -1e12
	var n: int = mini(Cfg.tournament_size, candidates.size())
	for i in maxi(1, n):
		var pick: Dictionary = candidates[_stream.randi_range(0, candidates.size() - 1)]
		if float(pick["fitness"]) > best_fit:
			best_fit = float(pick["fitness"])
			best = pick
	return best


func _clone_and_mutate(parent: Dictionary) -> Dictionary:
	var genotype: Dictionary = (parent["genotype"] as Dictionary).duplicate(true)
	if genotype.is_empty():
		return {}
	var sigma: float = _adapt_sigma(float(genotype.get("sigma", Cfg.mutation_sigma)))
	var net: NeuralNet = NeuralNet.from_genotype(genotype.get("net", {}))
	var genes: Genome = Genome.from_array(genotype.get("genes", []))
	if net == null:
		return {}
	net.mutate(sigma, Cfg.mutation_rate, _stream)
	genes.mutate(sigma * 1.6, Cfg.mutation_rate, _stream)
	return {
		"net": net.to_genotype(),
		"genes": genes.to_array(),
		"exploration": maxf(0.03, float(genotype.get("exploration", Cfg.nn_exploration))
			* Cfg.inherited_exploration_decay),
		"sigma": sigma,
		"baseline": float(genotype.get("baseline", 0.0)),
		"lineage": "mutant",
	}


func _breed(pa: Dictionary, pb: Dictionary) -> Dictionary:
	var ga: Dictionary = pa["genotype"]
	var gb: Dictionary = pb["genotype"]
	if ga.is_empty() or gb.is_empty():
		return _clone_and_mutate(pa if not ga.is_empty() else pb)

	var na: NeuralNet = NeuralNet.from_genotype(ga.get("net", {}))
	var nb: NeuralNet = NeuralNet.from_genotype(gb.get("net", {}))
	if na == null or nb == null:
		return _clone_and_mutate(pa)

	var child_net: NeuralNet = NeuralNet.crossover(na, nb, _stream)
	var child_genes: Genome = Genome.crossover(
		Genome.from_array(ga.get("genes", [])),
		Genome.from_array(gb.get("genes", [])), _stream)

	var sigma: float = _adapt_sigma(0.5 * (float(ga.get("sigma", Cfg.mutation_sigma))
		+ float(gb.get("sigma", Cfg.mutation_sigma))))
	child_net.mutate(sigma, Cfg.mutation_rate, _stream)
	child_genes.mutate(sigma * 1.6, Cfg.mutation_rate, _stream)

	return {
		"net": child_net.to_genotype(),
		"genes": child_genes.to_array(),
		"exploration": maxf(0.03, 0.5 * (float(ga.get("exploration", Cfg.nn_exploration))
			+ float(gb.get("exploration", Cfg.nn_exploration))) * Cfg.inherited_exploration_decay),
		"sigma": sigma,
		"baseline": 0.5 * (float(ga.get("baseline", 0.0)) + float(gb.get("baseline", 0.0))),
		"lineage": "offspring",
	}


## Log-normal drift of the mutation strength itself.
func _adapt_sigma(current: float) -> float:
	var s: float = current * exp(_stream.gauss() * 0.22)
	return clampf(s, Cfg.mutation_sigma_min, Cfg.mutation_sigma_max)


# --------------------------------------------------------------- persistence
func save() -> bool:
	DirAccess.make_dir_recursive_absolute("user://lineage")
	var payload: Dictionary = {
		"version": POOL_VERSION,
		"master_seed": master_seed,
		"generation": generation,
		"topology": AgentBrain.expected_topology(),
		"gene_count": Genome.COUNT,
		"champion": champion,
		"champion_fitness": champion_fitness,
		"champion_generation": champion_generation,
		"stagnant_generations": stagnant_generations,
		"pool": pool,
	}
	var f := FileAccess.open(Cfg.lineage_path, FileAccess.WRITE)
	if f == null:
		push_warning("Lineage: cannot write %s" % Cfg.lineage_path)
		return false
	f.store_string(JSON.stringify(payload))
	f.close()

	# A tiny append-only record of every generation ever run. This one is never
	# pruned - it is the permanent training curve.
	var h := FileAccess.open("user://lineage/history.jsonl",
		FileAccess.READ_WRITE if FileAccess.file_exists("user://lineage/history.jsonl")
		else FileAccess.WRITE)
	if h != null:
		h.seek_end()
		if not history.is_empty():
			h.store_line(JSON.stringify(history[history.size() - 1]))
		h.close()
	return true


## Restore a previous training run. Refuses a pool whose network topology does
## not match this build - stale weights would be meaningless rather than merely
## suboptimal.
func load_pool() -> bool:
	if not FileAccess.file_exists(Cfg.lineage_path):
		return false
	var text: String = FileAccess.get_file_as_string(Cfg.lineage_path)
	var parsed = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return false
	var data: Dictionary = parsed

	var expected: Array = AgentBrain.expected_topology()
	var saved: Array = data.get("topology", [])
	if saved.size() != expected.size():
		push_warning("Lineage: saved pool has a different network shape; starting fresh.")
		return false
	for i in expected.size():
		if int(saved[i]) != int(expected[i]):
			push_warning("Lineage: saved pool topology %s != %s; starting fresh."
				% [str(saved), str(expected)])
			return false
	if int(data.get("gene_count", 0)) != Genome.COUNT:
		push_warning("Lineage: saved pool has a different genome length; starting fresh.")
		return false

	generation = int(data.get("generation", 0))
	master_seed = int(data.get("master_seed", master_seed))
	champion = data.get("champion", {})
	champion_fitness = float(data.get("champion_fitness", -1e12))
	champion_generation = int(data.get("champion_generation", -1))
	stagnant_generations = int(data.get("stagnant_generations", 0))
	pool = data.get("pool", [])
	_reseed_for_generation()
	_loaded_from_disk = true

	Chronicle.write(Chronicle.LINEAGE, "resumed",
		"Resumed training at generation %d with a pool of %d genotypes (champion fitness %.1f from generation %d)." % [
			generation, pool.size(), champion_fitness, champion_generation],
		{"generation": generation, "pool": pool.size(),
			"champion_fitness": snappedf(champion_fitness, 0.01)})
	return true


func reset() -> void:
	generation = 0
	pool.clear()
	champion = {}
	champion_fitness = -1e12
	champion_generation = -1
	history.clear()
	stagnant_generations = 0
	_reseed_for_generation()


func summary() -> Dictionary:
	var recent: Array = history.slice(maxi(0, history.size() - 12))
	return {
		"generation": generation,
		"pool": pool.size(),
		"champion_fitness": snappedf(champion_fitness, 0.01),
		"champion_generation": champion_generation,
		"stagnant": stagnant_generations,
		"resumed_from_disk": _loaded_from_disk,
		"recent": recent,
	}


## Best/mean fitness over the last `n` generations, for the HUD's curve.
func trend(n: int = 40) -> Array:
	return history.slice(maxi(0, history.size() - n))
