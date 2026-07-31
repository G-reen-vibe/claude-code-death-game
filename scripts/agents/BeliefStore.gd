class_name BeliefStore
extends RefCounted
## What one agent thinks it knows, and who told it.
##
## Beliefs are (subject, predicate) -> value with a confidence, a provenance and
## a timestamp. Direct observation writes with full confidence. Hearsay is
## accepted probabilistically based on the agent's credulity and its standing
## opinion of the speaker, and carries the speaker's id forever.
##
## The store also keeps the ground truth of every hearsay item - not for the
## agent to read, but so that when direct observation later contradicts a
## belief, the simulation can tell an honest mistake from a deliberate lie and
## the agent can update its reputation model accordingly.

# ------------------------------------------------------------- predicates
const PARTY_SIZE := "party_size"
const PARTY_POWER := "party_power"
const TOP_SPECIES := "top_species"
const TOP_LEVEL := "top_level"
const LAST_POSITION := "last_position"
const KIND := "kind"              ## "trainer" | "rampager"
const THREAT := "threat"          ## subjective danger estimate
const DEFEATED_BY := "defeated_by"
const IS_LIAR := "is_liar"
const ELIMINATED := "eliminated"
## How much money an agent claims to have. Wealth is worth lying about in both
## directions: poor-mouthing deflects requests, boasting attracts allies.
const MONEY := "money"
## Facts about the arena itself rather than about an entity. These use the
## reserved subject id -1, so agents can trade directions to physical features
## the same way they trade rumours about each other - and lie about them.
## Declared intent, as opposed to observed fact. An agent can announce that it
## is winning a fight, that it will hand over a Pokemon, or that it needs help -
## and every one of those can be false. They are stored like any other belief,
## with provenance, so a broken promise is a catchable lie.
const INTENT_HELP := "intent_help"          ## "I am in a fight and losing"
const INTENT_PLEDGE := "intent_pledge"      ## "come to me and I will give you one"
const INTENT_REQUEST := "intent_request"    ## "I have nothing; give me one"
const BATTLE_CLAIM := "battle_claim"        ## "the fight over there looks like X"

const LANDMARK_WELL := "landmark_well"
const LANDMARK_SPIRE := "landmark_spire"
const LANDMARK_WATER := "landmark_water"

const ALL_PREDICATES: PackedStringArray = [
	PARTY_SIZE, PARTY_POWER, TOP_SPECIES, TOP_LEVEL, LAST_POSITION,
	KIND, THREAT, DEFEATED_BY, IS_LIAR, ELIMINATED, MONEY,
	INTENT_HELP, INTENT_PLEDGE, INTENT_REQUEST, BATTLE_CLAIM,
	LANDMARK_SPIRE, LANDMARK_WATER,
]

## Predicates an agent is willing to volunteer in conversation.
const SHAREABLE: PackedStringArray = [
	PARTY_SIZE, PARTY_POWER, TOP_SPECIES, TOP_LEVEL, LAST_POSITION, THREAT, IS_LIAR,
	MONEY, INTENT_HELP, INTENT_PLEDGE, INTENT_REQUEST, BATTLE_CLAIM,
	LANDMARK_SPIRE, LANDMARK_WATER,
]

var owner_id: int = -1
## key "subject|predicate" -> belief dictionary
var beliefs: Dictionary = {}
## other agent id -> reputation in [-1, 1]
var trust: Dictionary = {}
## other agent id -> last time we were in contact
var contacts: Dictionary = {}

var lies_told: int = 0
var lies_believed: int = 0
var lies_caught: int = 0
var truths_told: int = 0
var facts_received: int = 0
var facts_rejected: int = 0


func _init(agent_id: int = -1) -> void:
	owner_id = agent_id


static func key_for(subject: int, predicate: String) -> String:
	return "%d|%s" % [subject, predicate]


# ------------------------------------------------------------------- writing
## First-hand knowledge. Always overwrites and always at full confidence.
func observe(subject: int, predicate: String, value, now: float) -> void:
	var key: String = key_for(subject, predicate)
	var prior: Dictionary = beliefs.get(key, {})
	beliefs[key] = {
		"subject": subject,
		"predicate": predicate,
		"value": value,
		"confidence": 1.0,
		"source": -1,           ## -1 means "I saw it myself"
		"tick": now,
		"first": float(prior.get("first", now)),
		"truth": true,
		"revisions": int(prior.get("revisions", 0)) + (1 if not prior.is_empty() else 0),
	}


## Second-hand knowledge. Returns a report of what the agent decided to do
## with it, which the caller writes to the Chronicle.
func hear(subject: int, predicate: String, value, speaker: int, credulity: float,
		is_actually_true: bool, now: float) -> Dictionary:
	facts_received += 1
	var key: String = key_for(subject, predicate)
	var prior: Dictionary = beliefs.get(key, {})
	var standing: float = float(trust.get(speaker, 0.0))

	# Something seen first-hand is not overwritten by talk.
	if not prior.is_empty() and int(prior.get("source", -1)) == -1 \
			and float(prior.get("confidence", 0.0)) >= 0.99:
		var agrees: bool = _values_agree(prior["value"], value)
		if not agrees:
			# We know better. The speaker just outed themselves.
			facts_rejected += 1
			return {
				"accepted": false, "reason": "contradicts_direct",
				"caught_lie": not is_actually_true, "speaker": speaker,
			}
		adjust_trust(speaker, 0.06)
		return {"accepted": false, "reason": "already_known", "caught_lie": false, "speaker": speaker}

	var acceptance: float = clampf(0.15 + 0.7 * credulity + 0.45 * standing, 0.02, 0.98)
	if not prior.is_empty() and not _values_agree(prior.get("value"), value):
		# Contradicting an existing belief is a harder sell.
		acceptance *= 0.55
	if not _accept_roll(acceptance):
		facts_rejected += 1
		return {"accepted": false, "reason": "disbelieved", "caught_lie": false, "speaker": speaker}

	if not is_actually_true:
		lies_believed += 1
	beliefs[key] = {
		"subject": subject,
		"predicate": predicate,
		"value": value,
		"confidence": clampf(0.35 + 0.4 * credulity + 0.3 * standing, 0.1, 0.92),
		"source": speaker,
		"tick": now,
		"first": float(prior.get("first", now)),
		"truth": is_actually_true,
		"revisions": int(prior.get("revisions", 0)) + (1 if not prior.is_empty() else 0),
	}
	return {"accepted": true, "reason": "believed", "caught_lie": false, "speaker": speaker}


var _accept_stream: RandomStream = null

func set_stream(stream: RandomStream) -> void:
	_accept_stream = stream


func _accept_roll(p: float) -> bool:
	if _accept_stream == null:
		_accept_stream = RandomStream.new(owner_id * 7919 + 13)
	return _accept_stream.chance(p)


func _values_agree(a, b) -> bool:
	if typeof(a) != typeof(b):
		return false
	match typeof(a):
		TYPE_FLOAT, TYPE_INT:
			var fa: float = float(a)
			var fb: float = float(b)
			return absf(fa - fb) <= maxf(0.5, absf(fa) * 0.18)
		TYPE_VECTOR3:
			return (a as Vector3).distance_to(b as Vector3) < 10.0
		_:
			return a == b


# ------------------------------------------------------------------- reading
func recall(subject: int, predicate: String):
	var b: Dictionary = beliefs.get(key_for(subject, predicate), {})
	if b.is_empty():
		return null
	return b.get("value")


func belief(subject: int, predicate: String) -> Dictionary:
	return beliefs.get(key_for(subject, predicate), {})


func confidence(subject: int, predicate: String) -> float:
	return float(belief(subject, predicate).get("confidence", 0.0))


func knows_anything_about(subject: int) -> bool:
	for key in beliefs.keys():
		if int(beliefs[key]["subject"]) == subject:
			return true
	return false


func about(subject: int) -> Array:
	var out: Array = []
	for key in beliefs.keys():
		if int(beliefs[key]["subject"]) == subject:
			out.append(beliefs[key])
	return out


func subjects_known() -> Array:
	var seen: Dictionary = {}
	for key in beliefs.keys():
		seen[int(beliefs[key]["subject"])] = true
	return seen.keys()


func size() -> int:
	return beliefs.size()


## Beliefs worth volunteering, most confident first.
func shareable(exclude_subject: int = -1) -> Array:
	var out: Array = []
	for key in beliefs.keys():
		var b: Dictionary = beliefs[key]
		if not SHAREABLE.has(String(b["predicate"])):
			continue
		if int(b["subject"]) == exclude_subject:
			continue
		if float(b["confidence"]) < 0.25:
			continue
		out.append(b)
	out.sort_custom(func(x, y): return float(x["confidence"]) > float(y["confidence"]))
	return out


# ------------------------------------------------------------- verification
## Called when the agent directly observes the true value of something it had
## only been told. Returns a report; if a lie is detected the speaker's
## reputation takes a hit proportional to `grudge`.
func verify(subject: int, predicate: String, true_value, grudge: float, now: float) -> Dictionary:
	var key: String = key_for(subject, predicate)
	var b: Dictionary = beliefs.get(key, {})
	var report: Dictionary = {"had_belief": false, "was_wrong": false,
		"was_lie": false, "speaker": -1}
	if b.is_empty() or int(b.get("source", -1)) == -1:
		observe(subject, predicate, true_value, now)
		return report
	report["had_belief"] = true
	report["speaker"] = int(b["source"])
	if not _values_agree(b.get("value"), true_value):
		report["was_wrong"] = true
		report["was_lie"] = not bool(b.get("truth", true))
		if report["was_lie"]:
			lies_caught += 1
			adjust_trust(int(b["source"]), -0.45 - 0.4 * grudge)
			observe(int(b["source"]), IS_LIAR, true, now)
		else:
			adjust_trust(int(b["source"]), -0.12)
	else:
		adjust_trust(int(b["source"]), 0.09)
	observe(subject, predicate, true_value, now)
	return report


# ------------------------------------------------------------------- social
func adjust_trust(who: int, delta: float) -> void:
	if who < 0 or who == owner_id:
		return
	trust[who] = clampf(float(trust.get(who, 0.0)) + delta, -1.0, 1.0)


func trust_in(who: int) -> float:
	return float(trust.get(who, 0.0))


func note_contact(who: int, now: float) -> void:
	contacts[who] = now


func last_contact(who: int) -> float:
	return float(contacts.get(who, -1e9))


func known_liars() -> Array:
	var out: Array = []
	for key in beliefs.keys():
		var b: Dictionary = beliefs[key]
		if String(b["predicate"]) == IS_LIAR and bool(b["value"]):
			out.append(int(b["subject"]))
	return out


## Reputations creep back towards neutral, and stale beliefs lose confidence.
func decay(dt: float, trust_decay_gene: float) -> void:
	var t_rate: float = 0.004 + 0.02 * trust_decay_gene
	for who in trust.keys():
		var v: float = float(trust[who])
		trust[who] = move_toward(v, 0.0, t_rate * dt)
	for key in beliefs.keys():
		var b: Dictionary = beliefs[key]
		if int(b["source"]) == -1 and String(b["predicate"]) in [KIND, IS_LIAR, ELIMINATED]:
			continue
		b["confidence"] = maxf(0.05, float(b["confidence"]) - 0.006 * dt)


func stats() -> Dictionary:
	return {
		"beliefs": beliefs.size(),
		"subjects": subjects_known().size(),
		"contacts": contacts.size(),
		"lies_told": lies_told,
		"truths_told": truths_told,
		"lies_believed": lies_believed,
		"lies_caught": lies_caught,
		"facts_received": facts_received,
		"facts_rejected": facts_rejected,
		"known_liars": known_liars(),
	}


func trust_summary() -> Dictionary:
	var out: Dictionary = {}
	for who in trust.keys():
		if absf(float(trust[who])) > 0.02:
			out[who] = snappedf(float(trust[who]), 0.01)
	return out
