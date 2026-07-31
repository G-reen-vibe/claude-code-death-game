class_name Genome
extends RefCounted
## The basal mutable algorithm's parameters.
##
## Every agent starts with the same hand-written decision procedure (see
## AgentBrain._score_actions) whose behaviour is entirely determined by these
## twenty scalars. They are the "basal algorithm" the brief asks for: a working
## policy on turn one, before any learning has happened.
##
## They are also mutable. Two forces move them:
##   * an evolution-strategy update - the brain perturbs the genes slightly at
##     each decision, remembers the perturbation, and when reward arrives it
##     shifts the genes along whichever perturbations preceded good outcomes;
##   * the neural network's gene head, which learns to predict a context
##     dependent offset on top of the drifting base values.
##
## So the network really does end up tuning the algorithm it was handed, rather
## than replacing it.

const NAMES: PackedStringArray = [
	"aggression",        ## willingness to open a battle at all
	"caution",           ## weight on retreating from stronger entities
	"sociability",       ## desire to approach other trainers to talk
	"honesty",           ## inverse pressure on lying
	"credulity",         ## how readily hearsay is believed
	"greed",             ## attraction to targets with valuable parties
	"curiosity",         ## drive to explore unseen parts of the arena
	"vengefulness",      ## priority given to entities that wronged it
	"herd_affinity",     ## preference for staying near others
	"risk_tolerance",    ## acceptance of unfavourable odds
	"patience",          ## resistance to switching plans every tick
	"prey_bias",         ## targets weaker entities
	"apex_bias",         ## targets stronger entities
	"flee_threshold",    ## party health at which it disengages
	"share_rate",        ## frequency of volunteering information
	"deceit_rate",       ## frequency of fabricating it
	"status_pref",       ## in-battle taste for status moves
	"switch_readiness",  ## in-battle switching
	"trust_decay",       ## how fast reputations fade back to neutral
	"grudge_weight",     ## how long a betrayal is remembered
	"avarice",           ## pull toward money and toward wealthy agents
	"thrift",            ## hoard rather than spend at the well
	"attachment",        ## reluctance to release or sacrifice a Pokemon
	"generosity",        ## willingness to hand money to others
	"materialism",       ## taste for held items over consumables
	"opportunism",       ## appetite for interjecting into other people's fights
	"solidarity",        ## answering help calls and honouring pledges
	"pledge_rate",       ## frequency of promising things to draw others in
	"focus_threat",      ## in-battle: hit the danger rather than the wounded
	"self_preservation", ## bailing out of a fight that has turned
]

const COUNT: int = 30

var values: PackedFloat32Array = PackedFloat32Array()
## Cumulative drift per gene since spawn, for the inspector.
var drift: PackedFloat32Array = PackedFloat32Array()


func _init(stream: RandomStream = null) -> void:
	values.resize(COUNT)
	drift.resize(COUNT)
	var rng: RandomStream = stream if stream != null else RandomStream.new(7)
	for i in COUNT:
		# Centred on 0.5 with real individual variation, so a founding
		# population is diverse without anyone starting degenerate.
		values[i] = clampf(0.5 + rng.gauss() * 0.17, 0.05, 0.95)
		drift[i] = 0.0


static func index_of(name: String) -> int:
	for i in NAMES.size():
		if NAMES[i] == name:
			return i
	return -1


func get_gene(name: String) -> float:
	var i: int = index_of(name)
	return values[i] if i >= 0 else 0.5


func set_gene(name: String, v: float) -> void:
	var i: int = index_of(name)
	if i >= 0:
		values[i] = clampf(v, 0.02, 0.98)


## Apply an evolution-strategy step: shift each gene along the perturbation
## that preceded this advantage. Returns the applied delta for logging.
func apply_es_update(noise: PackedFloat32Array, advantage: float, lr: float) -> PackedFloat32Array:
	var delta := PackedFloat32Array()
	delta.resize(COUNT)
	if noise.size() != COUNT:
		return delta
	for i in COUNT:
		var d: float = lr * advantage * noise[i]
		d = clampf(d, -0.05, 0.05)
		values[i] = clampf(values[i] + d, 0.02, 0.98)
		drift[i] += d
		delta[i] = d
	return delta


func as_dict() -> Dictionary:
	var d: Dictionary = {}
	for i in COUNT:
		d[NAMES[i]] = snappedf(values[i], 0.001)
	return d


func drift_dict() -> Dictionary:
	var d: Dictionary = {}
	for i in COUNT:
		if absf(drift[i]) > 0.0005:
			d[NAMES[i]] = snappedf(drift[i], 0.0001)
	return d


## Total absolute movement away from the starting point - the headline number
## for "has this agent's algorithm actually changed".
func total_drift() -> float:
	var total: float = 0.0
	for v in drift:
		total += absf(v)
	return total


func duplicate_genome() -> Genome:
	var g := Genome.new(null)
	g.values = values.duplicate()
	g.drift = drift.duplicate()
	return g


# ------------------------------------------------------------- inheritance
## Uniform crossover. Genes are semantically aligned across every agent - gene
## 3 is always honesty - so unlike neural weights they can safely be mixed one
## at a time without destroying meaning.
static func crossover(a: Genome, b: Genome, stream: RandomStream) -> Genome:
	var child := Genome.new(null)
	child.values.resize(COUNT)
	child.drift.resize(COUNT)
	for i in COUNT:
		child.values[i] = a.values[i] if stream.chance(0.5) else b.values[i]
		child.drift[i] = 0.0
	return child


func mutate(sigma: float, rate: float, stream: RandomStream) -> void:
	for i in COUNT:
		if stream.chance(rate):
			values[i] = clampf(values[i] + stream.gauss() * sigma, 0.02, 0.98)


func to_array() -> Array:
	var out: Array = []
	for v in values:
		out.append(snappedf(v, 0.0001))
	return out


static func from_array(data: Array) -> Genome:
	var g := Genome.new(null)
	g.values.resize(COUNT)
	g.drift.resize(COUNT)
	for i in COUNT:
		g.values[i] = clampf(float(data[i]) if i < data.size() else 0.5, 0.0, 1.0)
		g.drift[i] = 0.0
	return g
