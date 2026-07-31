extends CanvasLayer
## The observer's interface: round clock, roster, agent inspector and the live
## chronicle feed with category filtering and text search.

const CATEGORY_COLORS: Dictionary = {
	"WORLD": Color(0.68, 0.72, 0.80), "ROUND": Color(1.00, 0.84, 0.42),
	"SPAWN": Color(0.60, 0.80, 0.70), "PARTY": Color(0.66, 0.82, 0.94),
	"MOVE": Color(0.46, 0.50, 0.58), "SENSE": Color(0.52, 0.66, 0.76),
	"MEMORY": Color(0.70, 0.66, 0.90), "SHARE": Color(0.58, 0.86, 0.80),
	"DECEIT": Color(0.96, 0.44, 0.68), "TRUST": Color(0.82, 0.62, 0.92),
	"BATTLE": Color(1.00, 0.56, 0.32), "TURN": Color(0.72, 0.66, 0.56),
	"DAMAGE": Color(0.92, 0.60, 0.48), "STATUS": Color(0.74, 0.80, 0.44),
	"FAINT": Color(0.86, 0.36, 0.34), "GROWTH": Color(0.56, 0.90, 0.52),
	"STEAL": Color(1.00, 0.78, 0.30), "ELIMINATE": Color(1.00, 0.30, 0.30),
	"WILD": Color(0.94, 0.42, 0.24), "PLAGUE": Color(0.78, 0.34, 0.96),
	"BRAIN": Color(0.44, 0.78, 0.96), "OUTCOME": Color(1.00, 0.92, 0.60),
	"ECONOMY": Color(0.98, 0.82, 0.36), "LINEAGE": Color(0.62, 1.00, 0.78),
}

## Categories shown by default: everything except the two highest-volume feeds.
const DEFAULT_MUTED: PackedStringArray = ["MOVE", "SENSE"]

var director: GameDirector
var main: Node

var _last_event_id: int = 0
var _visible_categories: Dictionary = {}
var _text_filter: String = ""
var _selected_id: int = -1
var _log_lines: Array[String] = []
var _paused: bool = false
var _autoscroll: bool = true
var _refresh_accum: float = 0.0

@onready var round_label: Label = $Root/Top/TopBar/Cols/Left/RoundLabel
@onready var phase_label: Label = $Root/Top/TopBar/Cols/Left/PhaseLabel
@onready var stats_label: Label = $Root/Top/TopBar/Cols/Middle/StatsLabel
@onready var timer_bar: ProgressBar = $Root/Top/TopBar/Cols/Middle/TimerBar
@onready var speed_label: Label = $Root/Top/TopBar/Cols/Right/SpeedLabel
@onready var pause_button: Button = $Root/Top/TopBar/Cols/Right/PauseButton
@onready var slower_button: Button = $Root/Top/TopBar/Cols/Right/Slower
@onready var faster_button: Button = $Root/Top/TopBar/Cols/Right/Faster

@onready var roster_list: ItemList = $Root/Body/LeftPanel/LeftBox/RosterList
@onready var roster_header: Label = $Root/Body/LeftPanel/LeftBox/RosterHeader
@onready var inspector: RichTextLabel = $Root/Body/RightPanel/RightBox/Inspector
@onready var inspector_header: Label = $Root/Body/RightPanel/RightBox/InspectorHeader

@onready var event_log: RichTextLabel = $Root/Bottom/LogPanel/LogBox/EventLog
@onready var filter_edit: LineEdit = $Root/Bottom/LogPanel/LogBox/Controls/FilterEdit
@onready var category_list: ItemList = $Root/Bottom/LogPanel/LogBox/Controls/CategoryList
@onready var log_stats: Label = $Root/Bottom/LogPanel/LogBox/Controls/LogStats
@onready var autoscroll_check: CheckBox = $Root/Bottom/LogPanel/LogBox/Controls/AutoScroll

@onready var headline: Label = $Root/Headline
@onready var report_panel: PanelContainer = $Root/ReportPanel
@onready var report_text: RichTextLabel = $Root/ReportPanel/ReportBox/ReportText
@onready var report_close: Button = $Root/ReportPanel/ReportBox/CloseButton
@onready var help_label: Label = $Root/Help


func _ready() -> void:
	for c in Chronicle.ALL_CATEGORIES:
		_visible_categories[c] = not DEFAULT_MUTED.has(c)
	_populate_categories()
	report_panel.visible = false
	headline.visible = false

	pause_button.pressed.connect(_on_pause)
	slower_button.pressed.connect(func(): _set_speed(Cfg.time_scale * 0.5))
	faster_button.pressed.connect(func(): _set_speed(Cfg.time_scale * 2.0))
	filter_edit.text_changed.connect(func(t: String):
		_text_filter = t.to_lower()
		_rebuild_log())
	category_list.multi_selected.connect(_on_category_toggled)
	roster_list.item_selected.connect(_on_roster_selected)
	report_close.pressed.connect(func(): report_panel.visible = false)
	autoscroll_check.toggled.connect(func(v: bool): _autoscroll = v)

	help_label.text = "RMB orbit  WASD pan  wheel zoom  LMB select  F follow  " \
		+ "TAB cycle  G well  SPACE pause  [ ] speed  L headlines  R report"


func bind(game_director: GameDirector, main_node: Node) -> void:
	director = game_director
	main = main_node
	director.round_changed.connect(_on_round_changed)
	director.roster_changed.connect(_refresh_roster)
	director.run_finished.connect(_on_run_finished)


func _populate_categories() -> void:
	category_list.clear()
	for c in Chronicle.ALL_CATEGORIES:
		var idx: int = category_list.add_item(c)
		category_list.set_item_custom_fg_color(idx, CATEGORY_COLORS.get(c, Color.WHITE))
		if bool(_visible_categories[c]):
			category_list.select(idx, false)


func _on_category_toggled(_index: int, _selected: bool) -> void:
	for i in category_list.item_count:
		_visible_categories[category_list.get_item_text(i)] = category_list.is_selected(i)
	_rebuild_log()


func _process(delta: float) -> void:
	_pump_log()
	_refresh_accum += delta
	if _refresh_accum >= 0.25:
		_refresh_accum = 0.0
		_refresh_top()
		_refresh_roster()
		_refresh_inspector()


# ------------------------------------------------------------------ top bar
func _refresh_top() -> void:
	if director == null:
		return
	var phase_names: Dictionary = {
		GameDirector.Phase.BOOT: "booting",
		GameDirector.Phase.ROUND: "round in progress",
		GameDirector.Phase.INTERMISSION: "intermission",
		GameDirector.Phase.EPILOGUE: "epilogue",
		GameDirector.Phase.DONE: "complete",
	}
	# Round one is not a truce - it is simply the round before the rampagers.
	var grace: String = "  [NO RAMPAGERS YET]" if director.round_index <= 1 \
		and director.phase == GameDirector.Phase.ROUND else ""
	var plague: String = "  [PLAGUE ACTIVE]" if director._plague_fired else ""
	round_label.text = "GEN %d   -   ROUND %d / %d%s%s" % [Lineage.generation,
		maxi(1, director.round_index), Cfg.round_count, grace, plague]
	phase_label.text = "%s   |   run %s   |   seed %d" % [
		String(phase_names.get(director.phase, "?")), Cfg.run_id, Cfg.seed_value]

	timer_bar.value = director.round_progress() * 100.0
	var purse: int = 0
	for t in director.alive_trainers():
		purse += t.money
	var downed: int = 0
	for t in director.alive_trainers():
		if t.downed:
			downed += 1
	stats_label.text = "trainers %d/%d%s   rampagers %d   fights %d live / %d   interject %d (%d stolen)   purse %d   champ %.0f   events %d" % [
		director.alive_trainers().size(), Cfg.trainer_count,
		"  [%d DOWNED]" % downed if downed > 0 else "",
		director.alive_wilds().size(), director.active_battles.size(),
		director.battles_run, director.interjections_total,
		director.kills_stolen_total, purse,
		Lineage.champion_fitness if Lineage.champion_fitness > -1e11 else 0.0,
		Chronicle.total_written]
	speed_label.text = "x%.2f" % Cfg.time_scale
	pause_button.text = "Resume" if _paused else "Pause"


func _on_pause() -> void:
	_paused = not _paused
	get_tree().paused = _paused


func _set_speed(value: float) -> void:
	Cfg.time_scale = clampf(value, 0.125, 16.0)


func _on_round_changed(index: int, phase: String) -> void:
	var text: String = ""
	match phase:
		"round":
			if index == Cfg.leader_plague_round:
				text = "ROUND %d - THE LEADER IS MARKED" % index
			elif index == 1:
				text = "ROUND 1 - NO RAMPAGERS YET"
			elif index == Cfg.round_count:
				text = "ROUND %d - FINAL TRIBULATION" % index
			else:
				text = "ROUND %d" % index
		"intermission":
			text = "ROUND %d COMPLETE" % index
		"epilogue":
			text = "THE TRIBULATION IS OVER"
	_show_headline(text)


func _show_headline(text: String) -> void:
	headline.text = text
	headline.visible = true
	headline.modulate.a = 1.0
	var tween: Tween = create_tween()
	tween.set_pause_mode(Tween.TWEEN_PAUSE_PROCESS)
	tween.tween_interval(2.0)
	tween.tween_property(headline, "modulate:a", 0.0, 1.2)
	tween.tween_callback(func(): headline.visible = false)


# ------------------------------------------------------------------- roster
func _refresh_roster() -> void:
	if director == null:
		return
	var entries: Array = []
	for t in director.trainers:
		entries.append({"agent": t, "power": t.party_power(), "alive": t.alive})
	entries.sort_custom(func(a, b):
		if bool(a["alive"]) != bool(b["alive"]):
			return bool(a["alive"])
		return float(a["power"]) > float(b["power"]))

	var previous: int = roster_list.get_selected_items()[0] if not roster_list.get_selected_items().is_empty() else -1
	roster_list.clear()
	for e in entries:
		var t: TrainerAgent = e["agent"]
		var label: String = ""
		if t.alive:
			var tag: String = ""
			if t.downed:
				tag = " DOWN!"
			elif t.in_battle:
				tag = " FIGHT"
			label = "%-13s %d/%d pw %5d $%-5d W%d/L%d%s" % [
				t.display_name, t.party.size(), Cfg.party_slots,
				int(t.party_power()), t.money, t.wins, t.losses, tag]
		else:
			label = "%-14s  OUT (r%d)  W%d/L%d" % [t.display_name,
				t.eliminated_at_round, t.wins, t.losses]
		var idx: int = roster_list.add_item(label)
		roster_list.set_item_metadata(idx, t.id)
		if not t.alive:
			roster_list.set_item_custom_fg_color(idx, Color(0.45, 0.42, 0.46))
		elif t.downed:
			roster_list.set_item_custom_fg_color(idx, Color(1.0, 0.35, 0.38))
		elif t.in_battle:
			roster_list.set_item_custom_fg_color(idx, Color(1.0, 0.62, 0.34))
		if t.id == _selected_id:
			roster_list.select(idx, true)

	for w in director.alive_wilds():
		var idx2: int = roster_list.add_item("%-14s  Lv%d  BST %d  kills %d" % [
			w.display_name.substr(0, 22), w.mon.level if w.mon != null else 0,
			w.mon.bst() if w.mon != null else 0, w.kills])
		roster_list.set_item_metadata(idx2, w.id)
		roster_list.set_item_custom_fg_color(idx2, Color(0.96, 0.42, 0.26))
		if w.id == _selected_id:
			roster_list.select(idx2, true)

	roster_header.text = "ROSTER  (%d alive, %d rampagers)" % [
		director.alive_trainers().size(), director.alive_wilds().size()]
	if previous >= 0 and previous < roster_list.item_count and _selected_id < 0:
		pass


func _on_roster_selected(index: int) -> void:
	var id_value = roster_list.get_item_metadata(index)
	if id_value == null:
		return
	select_entity(int(id_value))
	if main != null and main.has_method("focus_entity"):
		main.focus_entity(int(id_value))


func select_entity(entity_id: int) -> void:
	_selected_id = entity_id
	_refresh_inspector()


func selected_id() -> int:
	return _selected_id


# ---------------------------------------------------------------- inspector
func _refresh_inspector() -> void:
	if director == null:
		return
	if _selected_id < 0:
		inspector_header.text = "INSPECTOR"
		inspector.text = "[color=#8a8f9a]Click a trainer in the arena or the roster.\n\n" \
			+ "The inspector shows the agent's party, its belief store, who it " \
			+ "trusts, how far its basal algorithm has drifted, and what its " \
			+ "network has been rewarded for.[/color]"
		return
	var entity = director.entity_by_id(_selected_id)
	if entity == null:
		inspector.text = "[color=#8a8f9a]Entity %d is gone.[/color]" % _selected_id
		return
	if entity is TrainerAgent:
		inspector_header.text = "INSPECTOR - %s" % entity.display_name
		inspector.text = _describe_trainer(entity)
	else:
		inspector_header.text = "INSPECTOR - %s" % entity.display_name
		inspector.text = _describe_wild(entity)


func _describe_trainer(t: TrainerAgent) -> String:
	var lines: Array[String] = []
	var status: String = "ALIVE" if t.alive else "ELIMINATED round %d" % t.eliminated_at_round
	if t.in_battle:
		status = "IN BATTLE"
	if t.downed:
		status = "DOWNED - must find a Pokemon before round %d ends" % director.round_index
	lines.append("[b]%s[/b]  [color=#9aa0ab]agent %d[/color]  -  %s" % [
		t.display_name, t.id, status])
	lines.append("record  [color=#c8cdd6]%d battles, %d won, %d lost, %d stolen, %d rampagers felled[/color]"
		% [t.battles, t.wins, t.losses, t.steals, t.rampagers_felled])
	lines.append("speech  [color=#f070ad]%d lies[/color], %d truths, %d lies caught, %d messages heard"
		% [t.lies_told, t.truths_told, t.lies_detected, t.messages_received])
	lines.append("purse   [color=#fad25c]%d money[/color]  (earned %d, spent %d, gifted %d, received %d)"
		% [t.money, t.money_earned, t.money_spent, t.money_given, t.money_received])
	lines.append("combat  %d interjections, %d kills stolen, %d help calls made / %d heard, %d recoveries"
		% [t.interjections, t.kills_stolen, t.help_calls_made, t.help_calls_heard,
			t.recoveries])
	lines.append("promise %d pledges made, %d kept, %d received"
		% [t.pledges_made.size() + t.pledges_kept, t.pledges_kept,
			t.pledges_received.size()])
	lines.append("well    %d visits, %d sacrifices, %d purchases, %d items used, %d released, %d prizes declined"
		% [t.well_visits, t.sacrifices, t.purchases, t.items_used, t.releases,
			t.recruits_declined])
	if not t.bag.is_empty():
		var bag_parts: PackedStringArray = []
		for item_id in t.bag.keys():
			bag_parts.append("%s x%d" % [ItemCatalog.item_name(String(item_id)),
				int(t.bag[item_id])])
		lines.append("bag     [color=#8fd6ff]%s[/color]" % ", ".join(bag_parts))
	lines.append("lineage [color=#9ef5c6]%s[/color], generation %d, mutation sigma %.4f"
		% [t.brain.lineage_tag, t.brain.generation, t.brain.mutation_sigma])

	lines.append("\n[b]PARTY[/b] (power %d, %d of %d slots)" % [
		int(t.party_power()), t.party.size(), Cfg.party_slots])
	if t.party.is_empty():
		lines.append("  [color=#8a8f9a]empty[/color]")
	for p in t.party:
		var types: PackedStringArray = []
		for ty in p.types():
			types.append(String(ty).capitalize())
		var moves: PackedStringArray = []
		for slot in p.move_slots:
			moves.append("%s %d/%d" % [Dex.move_name(String(slot["id"])),
				int(slot["pp"]), int(slot["max_pp"])])
		var hp_color: String = "#5ed46a" if p.hp_fraction() > 0.5 else \
			("#e8c15a" if p.hp_fraction() > 0.2 else "#e05a52")
		lines.append("  [b]%s[/b] Lv%d  [color=%s]%d/%d HP[/color]  %s  BST %d  %s%s" % [
			Dex.species_name(p.species_id), p.level, hp_color, p.hp, p.max_hp(),
			"/".join(types), p.bst(), Dex.ability_name(p.ability_id),
			"  [color=#e05a52][%s][/color]" % p.status.to_upper() if p.status != "" else ""])
		lines.append("    [color=#9aa0ab]%s[/color]" % ", ".join(moves))
		lines.append("    [color=#7d8390]nature %s   origin %s   KOs %d   sacrifice value %d[/color]%s" % [
			Dex.get_nature(p.nature_id).get("name", p.nature_id), p.origin,
			p.kos_dealt, p.total_true_stats(),
			"   [color=#fad25c]@%s[/color]" % ItemCatalog.item_name(p.held_item)
				if p.held_item != "" else ""])

	var b: AgentBrain = t.brain
	lines.append("\n[b]BRAIN[/b]")
	lines.append("  decisions %d   nn updates %d   reward total %+.2f   exploration %.3f" % [
		b.decisions, b.net.updates(), b.total_reward, b.exploration])
	lines.append("  network influence over the basal algorithm: [color=#6fc3f5]%.4f[/color]  (started at %.3f)"
		% [b.net.output_influence(), Cfg.nn_output_init])
	lines.append("  last action: [color=#ffd27a]%s[/color] -> %s   (basal %.0f, nn %+.0f)" % [
		String(b.last_action_name()), _entity_name(int(t.last_decision.get("target", -1))),
		float(t.last_decision.get("basal", 0.0)), float(t.last_decision.get("nn_bias", 0.0))])

	lines.append("\n[b]BASAL ALGORITHM[/b]  [color=#8a8f9a]effective value (drift since spawn)[/color]")
	for i in Genome.COUNT:
		var name: String = Genome.NAMES[i]
		var drift: float = b.genome.drift[i]
		var drift_txt: String = ""
		if absf(drift) > 0.0005:
			var col: String = "#5ed46a" if drift > 0.0 else "#e07a70"
			drift_txt = "  [color=%s]%+.3f[/color]" % [col, drift]
		lines.append("  %-18s %.3f%s" % [name, b.effective_genes[i] if i < b.effective_genes.size() else b.genome.values[i], drift_txt])

	var actions: Dictionary = b.action_histogram()
	var act_parts: PackedStringArray = []
	for key in actions.keys():
		act_parts.append("%s %d" % [key, int(actions[key])])
	lines.append("\n[b]ACTIONS TAKEN[/b]  [color=#9aa0ab]%s[/color]" % "  ".join(act_parts))

	var stats: Dictionary = b.beliefs.stats()
	lines.append("\n[b]BELIEFS[/b]  %d held about %d entities; %d heard, %d disbelieved" % [
		int(stats["beliefs"]), int(stats["subjects"]),
		int(stats["facts_received"]), int(stats["facts_rejected"])])
	lines.append("  believed %d falsehoods, exposed %d liars" % [
		int(stats["lies_believed"]), int(stats["lies_caught"])])
	var known_liars: Array = stats["known_liars"]
	if not known_liars.is_empty():
		var liar_names: PackedStringArray = []
		for l in known_liars:
			liar_names.append(_entity_name(int(l)))
		lines.append("  [color=#f070ad]known liars: %s[/color]" % ", ".join(liar_names))

	var trust: Dictionary = b.beliefs.trust_summary()
	if not trust.is_empty():
		var keys: Array = trust.keys()
		keys.sort_custom(func(a, c): return absf(float(trust[a])) > absf(float(trust[c])))
		var trust_parts: PackedStringArray = []
		for k in keys.slice(0, 8):
			var v: float = float(trust[k])
			var col: String = "#5ed46a" if v > 0.0 else "#e07a70"
			trust_parts.append("[color=%s]%s %+.2f[/color]" % [col, _entity_name(int(k)), v])
		lines.append("  reputations: %s" % "  ".join(trust_parts))

	var beliefs_about_others: Array = []
	for key in b.beliefs.beliefs.keys():
		var bel: Dictionary = b.beliefs.beliefs[key]
		if int(bel["subject"]) < 0:
			continue
		beliefs_about_others.append(bel)
	beliefs_about_others.sort_custom(func(a, c): return float(a["tick"]) > float(c["tick"]))
	if not beliefs_about_others.is_empty():
		lines.append("\n[b]MOST RECENT BELIEFS[/b]")
		for bel in beliefs_about_others.slice(0, 10):
			var src: String = "seen" if int(bel["source"]) == -1 else \
				"told by %s" % _entity_name(int(bel["source"]))
			var suspect: String = "" if bool(bel.get("truth", true)) else \
				"  [color=#f070ad](false)[/color]"
			lines.append("  %s.%s = %s  [color=#7d8390](%s, conf %.2f)[/color]%s" % [
				_entity_name(int(bel["subject"])), String(bel["predicate"]),
				_short_value(bel["value"]), src, float(bel["confidence"]), suspect])

	var rewards: Array = b.summary()["recent_rewards"]
	if not rewards.is_empty():
		lines.append("\n[b]RECENT REWARD SIGNALS[/b]")
		for r in rewards:
			var col2: String = "#5ed46a" if float(r["value"]) > 0.0 else "#e07a70"
			lines.append("  [color=%s]%+.2f[/color]  %s" % [col2, float(r["value"]), String(r["tag"])])

	return "\n".join(lines)


func _describe_wild(w: WildAgent) -> String:
	var lines: Array[String] = []
	lines.append("[b]%s[/b]  [color=#9aa0ab]entity %d[/color]  -  %s" % [
		w.display_name, w.id, "RAMPAGING" if w.alive else "FELLED"])
	if w.from_plague:
		lines.append("[color=#c85af5]Turned by the round %d plague; formerly %s's.[/color]" % [
			w.spawned_round, _entity_name(w.former_owner)])
	else:
		lines.append("Spawned in round %d." % w.spawned_round)
	lines.append("battles %d   trainers mauled %d" % [w.battles, w.kills])
	if w.mon != null:
		var p: PokemonInstance = w.mon
		var types: PackedStringArray = []
		for ty in p.types():
			types.append(String(ty).capitalize())
		lines.append("\n[b]%s[/b] Lv%d   %d/%d HP   %s   BST %d   %s" % [
			Dex.species_name(p.species_id), p.level, p.hp, p.max_hp(),
			"/".join(types), p.bst(), Dex.ability_name(p.ability_id)])
		for slot in p.move_slots:
			var m: Dictionary = Dex.get_move(String(slot["id"]))
			lines.append("  %s  [color=#9aa0ab]%s %s  pw %s  acc %s  %d/%d PP[/color]" % [
				Dex.move_name(String(slot["id"])), String(m.get("type", "")).capitalize(),
				String(m.get("category", "")), str(m.get("power", 0)),
				str(m.get("accuracy", 0)), int(slot["pp"]), int(slot["max_pp"])])
	return "\n".join(lines)


func _entity_name(entity_id: int) -> String:
	if entity_id < 0:
		return "-"
	if director == null:
		return str(entity_id)
	var e = director.entity_by_id(entity_id)
	return e.display_name if e != null else "entity %d" % entity_id


func _short_value(v) -> String:
	match typeof(v):
		TYPE_FLOAT:
			return "%.0f" % float(v)
		TYPE_VECTOR3:
			return "(%.0f, %.0f)" % [(v as Vector3).x, (v as Vector3).z]
		TYPE_STRING:
			return Dex.species_name(String(v)) if Dex.has_species(String(v)) else String(v)
		TYPE_BOOL:
			return "yes" if bool(v) else "no"
	return str(v)


# ---------------------------------------------------------------- event log
func _pump_log() -> void:
	var fresh: Array[Dictionary] = Chronicle.since(_last_event_id, 300)
	if fresh.is_empty():
		return
	_last_event_id = int(fresh[fresh.size() - 1]["id"])
	var appended: bool = false
	for e in fresh:
		if not _passes(e):
			continue
		_log_lines.append(_format_event(e))
		appended = true
	if _log_lines.size() > 900:
		_log_lines = _log_lines.slice(_log_lines.size() - 700)
		_redraw_log()
	elif appended:
		for e in fresh:
			if _passes(e):
				event_log.append_text(_format_event(e) + "\n")
		if _autoscroll:
			event_log.scroll_to_line(maxi(0, event_log.get_line_count() - 1))
	_update_log_stats()


func _passes(e: Dictionary) -> bool:
	if not bool(_visible_categories.get(String(e["cat"]), true)):
		return false
	if _text_filter != "" and not String(e["text"]).to_lower().contains(_text_filter):
		return false
	return true


func _format_event(e: Dictionary) -> String:
	var cat: String = String(e["cat"])
	var color: Color = CATEGORY_COLORS.get(cat, Color(0.8, 0.8, 0.8))
	return "[color=#5f6672]%7.1f[/color] [color=#%s]%-9s[/color] %s" % [
		float(e["t"]), color.to_html(false), cat, String(e["text"])]


func _rebuild_log() -> void:
	_log_lines.clear()
	for e in Chronicle.entries:
		if _passes(e):
			_log_lines.append(_format_event(e))
	if _log_lines.size() > 900:
		_log_lines = _log_lines.slice(_log_lines.size() - 700)
	_redraw_log()


func _redraw_log() -> void:
	event_log.clear()
	event_log.append_text("\n".join(_log_lines))
	if _autoscroll:
		event_log.scroll_to_line(maxi(0, event_log.get_line_count() - 1))
	_update_log_stats()


func _update_log_stats() -> void:
	var dropped: String = "" if Chronicle.dropped == 0 else \
		"   [%d rolled out of memory - see the .jsonl]" % Chronicle.dropped
	log_stats.text = "%d events recorded, %d shown%s   ->  %s" % [
		Chronicle.total_written, _log_lines.size(), dropped, Chronicle.log_file_path()]


func show_headlines_only() -> void:
	for c in Chronicle.ALL_CATEGORIES:
		_visible_categories[c] = Chronicle.HEADLINE_CATEGORIES.has(c)
	_populate_categories()
	_rebuild_log()


func show_all_categories() -> void:
	for c in Chronicle.ALL_CATEGORIES:
		_visible_categories[c] = true
	_populate_categories()
	_rebuild_log()


# ------------------------------------------------------------------- report
func _on_run_finished(report: Dictionary) -> void:
	show_report(report)


func show_report(report: Dictionary) -> void:
	if report.is_empty():
		return
	var lines: Array[String] = []
	lines.append("[b]FINAL REPORT - %s[/b]" % String(report.get("run", "?")))
	lines.append("seed %s   %s rounds   %s battles   %.1f simulated seconds" % [
		str(report.get("seed", 0)), str(report.get("rounds", 0)),
		str(report.get("battles", 0)), float(report.get("sim_time", 0.0))])
	lines.append("[b]%s of %s trainers survived and win.[/b]" % [
		str(report.get("survivors", 0)), str(report.get("trainers", 0))])

	var dec: Dictionary = report.get("deception", {})
	lines.append("\n[b]DECEPTION[/b]  %s lies told, %s truths told, %s lies exposed" % [
		str(dec.get("lies_told", 0)), str(dec.get("truths_told", 0)),
		str(dec.get("lies_caught", 0))])

	var learn: Dictionary = report.get("learning", {})
	lines.append("\n[b]LEARNING[/b]")
	lines.append("  %s decisions, %s network updates" % [
		str(learn.get("total_decisions", 0)), str(learn.get("total_nn_updates", 0))])
	lines.append("  mean network influence over the basal algorithm: %s (init %.3f)" % [
		str(learn.get("mean_output_influence", 0.0)), Cfg.nn_output_init])
	lines.append("  mean basal-parameter drift per agent: %s" % str(
		learn.get("mean_gene_drift_per_agent", 0.0)))
	var means: Dictionary = learn.get("population_mean_genes", {})
	var mean_parts: PackedStringArray = []
	for key in means.keys():
		mean_parts.append("%s %.2f" % [key, float(means[key])])
	lines.append("  population mean genome: [color=#9aa0ab]%s[/color]" % "  ".join(mean_parts))

	var econ: Dictionary = report.get("economy", {})
	lines.append("\n[b]THE WELL[/b]  %s visits, %s sacrifices, %s purchases, %s items used" % [
		str(econ.get("well_visits", 0)), str(econ.get("sacrifices", 0)),
		str(econ.get("purchases", 0)), str(econ.get("items_used", 0))])
	lines.append("  %s earned, %s spent, %s gifted, %s still held; %s Pokemon released, %s prizes declined" % [
		str(econ.get("money_earned", 0)), str(econ.get("money_spent", 0)),
		str(econ.get("money_gifted", 0)), str(econ.get("money_held_at_end", 0)),
		str(econ.get("pokemon_released", 0)), str(econ.get("prizes_declined", 0))])

	var combat: Dictionary = report.get("combat", {})
	if not combat.is_empty():
		lines.append("\n[b]THE FIGHTING[/b]  %s battles, %s interjections, %s kills stolen by latecomers" % [
			str(combat.get("battles", 0)), str(combat.get("interjections", 0)),
			str(combat.get("kills_stolen", 0))])
		lines.append("  %s help calls, %s pledges made / %s kept, %s recoveries from being downed" % [
			str(combat.get("help_calls", 0)), str(combat.get("pledges_made", 0)),
			str(combat.get("pledges_kept", 0)),
			str(combat.get("recoveries_from_downed", 0))])

	var lin: Dictionary = report.get("lineage", {})
	if not lin.is_empty():
		var fit: Dictionary = lin.get("fitness", {})
		var champ: Dictionary = lin.get("champion", {})
		lines.append("\n[b]GENERATION %s[/b]  best %s, mean %s, %s survivors%s" % [
			str(lin.get("generation", 0)), str(fit.get("best", 0)),
			str(fit.get("mean", 0)), str(lin.get("survivors", 0)),
			"   [color=#9ef5c6]NEW CHAMPION[/color]" if bool(champ.get("new", false)) else ""])
		lines.append("  next pool: [color=#9aa0ab]%s[/color]" % JSON.stringify(
			lin.get("composition", {})))
		var trend: Array = Lineage.trend(14)
		if trend.size() > 1:
			var curve: PackedStringArray = []
			for row in trend:
				curve.append("g%s:%s" % [str(row["g"]), str(int(float(row["best"])))])
			lines.append("  best-fitness trend: [color=#6fc3f5]%s[/color]" % "  ".join(curve))

	var notable: Dictionary = report.get("notable", {})
	var md: Dictionary = notable.get("most_deceptive", {})
	var mv: Dictionary = notable.get("most_victorious", {})
	lines.append("\n[b]NOTABLE[/b]")
	lines.append("  most deceptive: %s (%s lies)" % [str(md.get("name", "-")), str(md.get("lies", 0))])
	lines.append("  most victorious: %s (%s wins, %s stolen)" % [
		str(mv.get("name", "-")), str(mv.get("wins", 0)), str(mv.get("steals", 0))])

	lines.append("\n[b]STANDINGS[/b]")
	var standings: Array = report.get("standings", [])
	for i in mini(24, standings.size()):
		var s: Dictionary = standings[i]
		var mark: String = "[color=#ffd27a]WIN [/color]" if bool(s["alive"]) else \
			"[color=#7d8390]r%-3s[/color]" % str(s["eliminated_round"])
		lines.append("  %2d. %s %-14s  %s mon  pw %5d  W%s/L%s  lies %s" % [
			i + 1, mark, String(s["name"]), str(s["party_size"]),
			int(float(s["party_power"])), str(s["wins"]), str(s["losses"]),
			str(s["lies_told"])])

	lines.append("\n[color=#8a8f9a]Full chronicle: %s[/color]" % Chronicle.log_file_path())
	report_text.text = "\n".join(lines)
	report_panel.visible = true
