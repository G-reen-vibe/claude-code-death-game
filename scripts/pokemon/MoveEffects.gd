class_name MoveEffects
extends RefCounted
## Compiles Essentials `FunctionCode` strings into executable effect specs.
##
## Essentials ships 401 distinct function codes across 740 moves. Rather than
## hand-writing 401 branches, most of them decompose into a handful of regular
## families that we parse structurally:
##
##   Raise/Lower + User/Target + <stat tokens> + <magnitude>   (144 moves)
##   <Status>Target with arbitrary qualifier suffixes           (101 moves)
##   HitNTimes / Recoil* / HealUserBy* / TwoTurnAttack* / Start*Weather / ...
##
## plus explicit handling for the mechanically distinctive ones (OHKO, Counter,
## Pain Split, Belly Drum, Substitute, Protect, hazards, screens, and so on).
##
## Anything still unrecognised is marked `recognized = false`: a damaging move
## falls back to plain damage and a status move fails, which is the safe
## degradation. BattleEngine reports the covered fraction at load time via
## Dex.effect_coverage().

# Longest-first so "SpAtk" wins over "Speed"-style prefixes.
const STAT_TOKENS: Array = [
	["MainStats", ["atk", "def", "spa", "spd", "spe"]],
	["AllStats", ["atk", "def", "spa", "spd", "spe"]],
	["SpAtk", ["spa"]],
	["SpDef", ["spd"]],
	["Attack", ["atk"]],
	["Defense", ["def"]],
	["Speed", ["spe"]],
	["Accuracy", ["acc"]],
	["Evasion", ["eva"]],
	["Acc", ["acc"]],
	["Eva", ["eva"]],
	["Atk", ["atk"]],
	["Def", ["def"]],
	["Spd", ["spe"]],
]

const STATUS_PREFIXES: Array = [
	["BadPoisonTarget", "toxic"],
	["BurnTarget", "burn"],
	["ParalyzeTarget", "paralysis"],
	["PoisonTarget", "poison"],
	["SleepTarget", "sleep"],
	["FreezeTarget", "freeze"],
]


static func blank() -> Dictionary:
	return {
		"func": "None",
		"recognized": true,
		# flag-derived
		"contact": false, "high_crit": false, "sound": false, "punch": false,
		"bite": false, "powder": false, "can_protect": true, "bypass_sub": false,
		# stat stages: [{who, stat, delta}]
		"stat_changes": [],
		# primary/secondary status
		"status": "", "status_who": "target",
		# volatiles
		"confuse": false, "confuse_who": "target",
		"flinch": false, "attract": false, "leech_seed": false,
		"bind": false, "trap": false, "substitute": false, "protect": false,
		"heal_each_turn": false, "negate_evasion": false, "lock_on": false,
		"redirect": false, "curl": false, "minimize": false,
		# damage shaping
		"hits_min": 1, "hits_max": 1, "hits_ramp": false, "hits_per_party": false,
		"recoil": 0.0, "crash": 0.0, "drain": 0.0, "drain_needs_sleep": false,
		"heal_frac": 0.0, "heal_weather": false, "rest": false,
		"self_hp_cost": 0.0, "self_faint": false, "belly_drum": false,
		"always_crit": false, "crit_stage": 0,
		"ohko": false, "fixed_kind": "", "fixed_value": 0,
		"endeavor": false, "pain_split": false, "cant_faint": false,
		"counter": "", "counter_mult": 2.0,
		"charge_turns": 0, "charge_skip_in_sun": false, "invulnerable": "",
		"recharge": false, "lock_turns": 0, "confuse_after_lock": false,
		"ramp_power": false,
		# targeting / calc overrides
		"use_target_def_for_special": false, "use_user_def_as_attack": false,
		"ignore_target_stages": false, "ignore_ability": false,
		"power_scale": "", "double_if": "", "type_from_weather": false,
		"always_hit_in": "",
		# field
		"weather": "", "screen": "", "remove_screens": false, "hazard": "",
		"switch_out": "", "party_cure": false,
		# conditional gates
		"only_if_target_faints": false, "fails_if_target_acted": false,
		"first_turn_only": false,
	}


## Build the spec for one move record from data/moves.json.
static func compile(move: Dictionary) -> Dictionary:
	var spec: Dictionary = blank()
	var fn: String = String(move.get("func", "None"))
	var flags: Array = move.get("flags", [])
	spec["func"] = fn
	spec["contact"] = flags.has("Contact")
	spec["high_crit"] = flags.has("HighCriticalHitRate")
	spec["sound"] = flags.has("Sound")
	spec["punch"] = flags.has("Punching")
	spec["bite"] = flags.has("Biting")
	spec["powder"] = flags.has("Powder")
	spec["can_protect"] = flags.has("CanProtect")
	spec["bypass_sub"] = flags.has("Sound") or flags.has("BypassesSubstitute")
	if spec["high_crit"]:
		spec["crit_stage"] = 1
	if fn == "" or fn == "None":
		return spec
	_apply(spec, fn)
	return spec


static func _apply(spec: Dictionary, fn: String) -> void:
	var handled: bool = false
	var rest: String = fn

	# --- stat stage family, possibly chained (LowerUserX1RaiseUserY2) --------
	var guard: int = 0
	while guard < 4:
		guard += 1
		var consumed: int = _parse_stat_clause(spec, rest)
		if consumed <= 0:
			break
		handled = true
		rest = rest.substr(consumed)

	# --- status family ------------------------------------------------------
	for pair in STATUS_PREFIXES:
		var prefix: String = pair[0]
		if fn.begins_with(prefix) or fn.contains(prefix):
			spec["status"] = pair[1]
			handled = true
			break
	if fn.contains("ConfuseTarget") or fn.contains("ConfuseUser"):
		spec["confuse"] = true
		spec["confuse_who"] = "user" if fn.contains("ConfuseUser") else "target"
		handled = true
	if fn.begins_with("FlinchTarget"):
		spec["flinch"] = true
		handled = true
	if fn.begins_with("AttractTarget"):
		spec["attract"] = true
		handled = true

	# --- accuracy qualifiers riding on other codes --------------------------
	if fn.contains("AlwaysHitsInRain"):
		spec["always_hit_in"] = "rain"
	elif fn.contains("AlwaysHitsInHail"):
		spec["always_hit_in"] = "hail"

	# --- multi-hit ----------------------------------------------------------
	if fn.begins_with("HitTwoToFiveTimes"):
		spec["hits_min"] = 2
		spec["hits_max"] = 5
		handled = true
	elif fn.begins_with("HitTwoTimes"):
		spec["hits_min"] = 2
		spec["hits_max"] = 2
		handled = true
	elif fn.begins_with("HitThreeTimes"):
		spec["hits_min"] = 3
		spec["hits_max"] = 3
		spec["hits_ramp"] = fn.contains("PowersUpWithEachHit")
		handled = true
	elif fn.begins_with("HitOncePerUserTeamMember"):
		spec["hits_per_party"] = true
		handled = true

	# --- recoil / crash / drain / heal --------------------------------------
	if fn.begins_with("RecoilThirdOfDamageDealt"):
		spec["recoil"] = 1.0 / 3.0
		handled = true
	elif fn.begins_with("RecoilQuarterOfDamageDealt"):
		spec["recoil"] = 0.25
		handled = true
	elif fn.begins_with("RecoilHalfOfDamageDealt"):
		spec["recoil"] = 0.5
		handled = true
	if fn.begins_with("CrashDamageIfFails"):
		spec["crash"] = 0.5
		handled = true
	if fn.begins_with("HealUserByHalfOfDamageDone"):
		spec["drain"] = 0.5
		spec["drain_needs_sleep"] = fn.contains("IfTargetAsleep")
		handled = true
	elif fn.begins_with("HealUserByThreeQuartersOfDamageDone"):
		spec["drain"] = 0.75
		handled = true
	if fn.begins_with("HealUserHalfOfTotalHP"):
		spec["heal_frac"] = 0.5
		handled = true
	elif fn.begins_with("HealUserDependingOnWeather"):
		spec["heal_weather"] = true
		handled = true
	elif fn.begins_with("HealUserFullyAndFallAsleep"):
		spec["rest"] = true
		handled = true
	elif fn.begins_with("StartHealUserEachTurn"):
		spec["heal_each_turn"] = true
		handled = true
	if fn.contains("LoseThirdOfTotalHP"):
		spec["self_hp_cost"] = 1.0 / 3.0
	if fn.contains("LoseHalfOfTotalHP"):
		spec["self_hp_cost"] = 0.5

	# --- charge / recharge / lock -------------------------------------------
	if fn.begins_with("TwoTurnAttack"):
		spec["charge_turns"] = 1
		handled = true
		if fn.contains("InvulnerableInSky"):
			spec["invulnerable"] = "sky"
		elif fn.contains("InvulnerableUnderground"):
			spec["invulnerable"] = "underground"
		elif fn.contains("InvulnerableUnderwater"):
			spec["invulnerable"] = "underwater"
		if fn.contains("OneTurnInSun"):
			spec["charge_skip_in_sun"] = true
	if fn.begins_with("AttackAndSkipNextTurn"):
		spec["recharge"] = true
		handled = true
	if fn.begins_with("MultiTurnAttackConfuseUserAtEnd"):
		spec["lock_turns"] = 3
		spec["confuse_after_lock"] = true
		handled = true
	elif fn.begins_with("MultiTurnAttackPowersUpEachTurn"):
		spec["ramp_power"] = true
		spec["lock_turns"] = 5
		handled = true

	# --- one-shot / fixed damage --------------------------------------------
	if fn.begins_with("OHKO"):
		spec["ohko"] = true
		handled = true
	if fn.begins_with("FixedDamage"):
		var tail: String = fn.substr("FixedDamage".length())
		handled = true
		if tail.begins_with("UserLevel"):
			spec["fixed_kind"] = "level"
		elif tail.begins_with("HalfTargetHP"):
			spec["fixed_kind"] = "half_target_hp"
		elif tail.is_valid_int():
			spec["fixed_kind"] = "flat"
			spec["fixed_value"] = tail.to_int()
		else:
			spec["fixed_kind"] = "level"
	if fn.begins_with("LowerTargetHPToUserHP"):
		spec["endeavor"] = true
		handled = true
	if fn.begins_with("UserTargetAverageHP"):
		spec["pain_split"] = true
		handled = true
	if fn.begins_with("CannotMakeTargetFaint"):
		spec["cant_faint"] = true
		handled = true
	if fn.begins_with("MaxUserAttackLoseHalfOfTotalHP"):
		spec["belly_drum"] = true
		spec["self_hp_cost"] = 0.5
		handled = true
	if fn.begins_with("UserFaintsExplosive") or fn.begins_with("UserFaints"):
		spec["self_faint"] = true
		handled = true
	if fn.begins_with("CounterPhysicalDamage"):
		spec["counter"] = "physical"
		handled = true
	elif fn.begins_with("CounterSpecialDamage"):
		spec["counter"] = "special"
		handled = true
	elif fn.begins_with("CounterDamagePlusHalf"):
		spec["counter"] = "any"
		spec["counter_mult"] = 1.5
		handled = true

	# --- crit / calc overrides ----------------------------------------------
	if fn.contains("AlwaysCriticalHit"):
		spec["always_crit"] = true
		handled = true
	if fn.begins_with("RaiseUserCriticalHitRate"):
		spec["crit_stage"] = 2
		handled = true
	if fn.begins_with("UseTargetDefenseInsteadOfTargetSpDef"):
		spec["use_target_def_for_special"] = true
		handled = true
	if fn.begins_with("UseUserDefenseInsteadOfUserAttack"):
		spec["use_user_def_as_attack"] = true
		handled = true
	if fn.begins_with("IgnoreTargetDefSpDefEvaStatStages"):
		spec["ignore_target_stages"] = true
		handled = true
	if fn.begins_with("IgnoreTargetAbility"):
		spec["ignore_ability"] = true
		handled = true

	# --- variable power ------------------------------------------------------
	if fn.begins_with("PowerHigherWithUserHP"):
		spec["power_scale"] = "user_hp_high"
		handled = true
	elif fn.begins_with("PowerLowerWithUserHP"):
		spec["power_scale"] = "user_hp_low"
		handled = true
	elif fn.begins_with("PowerHigherWithTargetHP"):
		spec["power_scale"] = "target_hp_high"
		handled = true
	elif fn.begins_with("PowerHigherWithUserPositiveStatStages"):
		spec["power_scale"] = "user_stages"
		handled = true
	elif fn.begins_with("PowerHigherWithTargetWeight"):
		spec["power_scale"] = "target_weight"
		handled = true
	elif fn.begins_with("PowerHigherWithUserHeavierThanTarget"):
		spec["power_scale"] = "weight_ratio"
		handled = true
	elif fn.begins_with("PowerHigherWithUserSpeed"):
		spec["power_scale"] = "speed_ratio"
		handled = true
	if fn.begins_with("DoublePowerIf"):
		spec["double_if"] = fn.substr("DoublePowerIf".length())
		handled = true
	if fn.begins_with("TypeAndPowerDependOnWeather"):
		spec["type_from_weather"] = true
		handled = true

	# --- field effects -------------------------------------------------------
	if fn.begins_with("StartSunWeather"):
		spec["weather"] = "sun"
		handled = true
	elif fn.begins_with("StartRainWeather"):
		spec["weather"] = "rain"
		handled = true
	elif fn.begins_with("StartSandstormWeather"):
		spec["weather"] = "sandstorm"
		handled = true
	elif fn.begins_with("StartHailWeather"):
		spec["weather"] = "hail"
		handled = true
	if fn.begins_with("StartWeakenPhysicalDamageAgainstUserSide"):
		spec["screen"] = "reflect"
		handled = true
	elif fn.begins_with("StartWeakenSpecialDamageAgainstUserSide"):
		spec["screen"] = "light_screen"
		handled = true
	elif fn.begins_with("StartWeakenDamageAgainstUserSide"):
		spec["screen"] = "veil"
		handled = true
	if fn.begins_with("RemoveScreens"):
		spec["remove_screens"] = true
		handled = true
	if fn.begins_with("AddSpikesToFoeSide"):
		spec["hazard"] = "spikes"
		handled = true
	elif fn.begins_with("AddStealthRocksToFoeSide"):
		spec["hazard"] = "stealth_rock"
		handled = true
	elif fn.begins_with("AddPoisonSpikesToFoeSide"):
		spec["hazard"] = "toxic_spikes"
		handled = true

	# --- volatiles / positioning ---------------------------------------------
	if fn.begins_with("StartLeechSeedTarget"):
		spec["leech_seed"] = true
		handled = true
	if fn.begins_with("UserMakeSubstitute"):
		spec["substitute"] = true
		spec["self_hp_cost"] = 0.25
		handled = true
	if fn.begins_with("ProtectUser"):
		spec["protect"] = true
		handled = true
	if fn.begins_with("BindTarget"):
		spec["bind"] = true
		handled = true
	if fn.begins_with("TrapTargetInBattle"):
		spec["trap"] = true
		handled = true
	if fn.begins_with("SwitchOutUser"):
		spec["switch_out"] = "user"
		handled = true
	elif fn.begins_with("SwitchOutTarget"):
		spec["switch_out"] = "target"
		handled = true
	if fn.begins_with("CureUserPartyStatus"):
		spec["party_cure"] = true
		handled = true
	if fn.begins_with("EnsureNextMoveAlwaysHits"):
		spec["lock_on"] = true
		handled = true
	if fn.begins_with("RedirectAllMovesToUser"):
		spec["redirect"] = true
		handled = true
	if fn.begins_with("StartNegateTargetEvasionStatStageAndGhostImmunity"):
		spec["negate_evasion"] = true
		handled = true

	# --- conditional gates ---------------------------------------------------
	if fn.contains("IfTargetFaints"):
		spec["only_if_target_faints"] = true
	if fn.begins_with("FailsIfTargetActed"):
		spec["fails_if_target_acted"] = true
		handled = true
	if fn.contains("FailsIfNotUserFirstTurn"):
		spec["first_turn_only"] = true
		handled = true
	if fn.contains("CurlUpUser"):
		spec["curl"] = true
	if fn.contains("MinimizeUser"):
		spec["minimize"] = true

	# Outrage-likes read as "ConfuseUser" above, but the confusion is the *exit*
	# condition of the lock, not a per-hit effect.
	if spec["confuse_after_lock"]:
		spec["confuse"] = false

	spec["recognized"] = handled


## Parse one Raise/Lower clause at the head of `text`.
## Returns how many characters were consumed, or 0 if it does not start one.
static func _parse_stat_clause(spec: Dictionary, text: String) -> int:
	var sign: int = 0
	var head: int = 0
	if text.begins_with("Raise"):
		sign = 1
		head = 5
	elif text.begins_with("Lower"):
		sign = -1
		head = 5
	else:
		return 0

	var who: String = ""
	if text.substr(head).begins_with("User"):
		who = "user"
		head += 4
	elif text.substr(head).begins_with("Target"):
		who = "target"
		head += 6
	else:
		return 0

	var pending: Array = []
	var changes: Array = []
	var i: int = head
	while i < text.length():
		var matched: bool = false
		for pair in STAT_TOKENS:
			var tok: String = pair[0]
			if text.substr(i).begins_with(tok):
				for st in pair[1]:
					pending.append(st)
				i += tok.length()
				matched = true
				break
		if matched:
			continue
		var ch: String = text.substr(i, 1)
		if ch.is_valid_int():
			var amount: int = ch.to_int()
			for st in pending:
				changes.append({"who": who, "stat": st, "delta": sign * amount})
			pending.clear()
			i += 1
			continue
		break

	if changes.is_empty():
		return 0
	var existing: Array = spec["stat_changes"]
	existing.append_array(changes)
	spec["stat_changes"] = existing
	return i
