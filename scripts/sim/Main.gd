extends Node3D
## Entry point. Parses command-line overrides, starts the run, wires the camera
## and HUD to the director, and handles the observer's input.
##
## Command line (everything after a bare `--`):
##   --seed=N            reproduce an exact run
##   --trainers=N        roster size            (default 100)
##   --rounds=N          number of rounds       (default 10)
##   --round-seconds=F   length of each round   (default 60)
##   --speed=F           initial time scale
##   --arena=N           arena edge in tiles
##   --quiet             suppress the movement and sense feeds
##   --generations=N     stop after N generations (0 = never stop)
##   --no-train          play a single game instead of training forever
##   --fresh             ignore any saved lineage pool and start from scratch
##   --verbose           keep the high-volume log feeds on during training
##   --selftest          run headless, print a report per generation, and quit
##   --shot=N[:path]     render N frames, save a PNG, and quit (visual check)

@onready var director: GameDirector = $Simulation
@onready var rig: CameraRig = $CameraRig
@onready var hud: CanvasLayer = $HUD
@onready var world_env: WorldEnvironment = $WorldEnvironment
@onready var key_light: DirectionalLight3D = $KeyLight

var selftest: bool = false
var _finished: bool = false
var _cycle_index: int = 0
var _shot_frames: int = -1
var _shot_path: String = "user://shot.png"
var _fresh_start: bool = false
var _verbose_report: bool = false


func _ready() -> void:
	_apply_cmdline()

	if selftest:
		hud.visible = false

	director.run_finished.connect(_on_run_finished)
	director.battle_resolved.connect(_on_battle_resolved)
	Lineage.generation_completed.connect(_on_generation_completed)

	if hud.has_method("bind"):
		hud.bind(director, self)

	# Resume a previous training run unless told otherwise. This is what makes
	# "run forever" survive the process being killed.
	if not _fresh_start:
		Lineage.load_pool()

	director.start_run()
	rig.configure_for_world(director.world)

	if selftest:
		print("[selftest] seed=%d trainers=%d rounds=%d round_seconds=%.1f speed=%.1f" % [
			Cfg.seed_value, Cfg.trainer_count, Cfg.round_count,
			Cfg.round_seconds, Cfg.time_scale])
		print("[selftest] dex: %d species / %d moves; move-effect coverage %s%%" % [
			Dex.species_ids.size(), Dex.moves.size(),
			str(Dex.effect_coverage()["percent"])])
		print("[selftest] arena: %s" % JSON.stringify(director.world.stats()))
		print("[selftest] training: forever=%s max_generations=%d resumed=%s" % [
			str(Cfg.train_forever), Cfg.max_generations,
			str(Lineage.summary()["resumed_from_disk"])])



func _apply_cmdline() -> void:
	var args: PackedStringArray = OS.get_cmdline_user_args()
	if args.is_empty():
		args = OS.get_cmdline_args()
	var seed_value: int = 0
	for raw in args:
		var arg: String = raw.strip_edges()
		if arg == "--selftest":
			selftest = true
		elif arg == "--quiet":
			Cfg.log_movement = false
			Cfg.log_battle_turns = false
		elif arg == "--no-train":
			Cfg.train_forever = false
			Cfg.max_generations = 1
		elif arg == "--checksums":
			Lineage._debug_checksums = true
		elif arg == "--fresh":
			_fresh_start = true
		elif arg == "--verbose":
			Cfg.training_mode = false
		elif arg.begins_with("--generations="):
			Cfg.max_generations = maxi(0, arg.substr(14).to_int())
		elif arg.begins_with("--seed="):
			seed_value = arg.substr(7).to_int()
		elif arg.begins_with("--trainers="):
			Cfg.trainer_count = clampi(arg.substr(11).to_int(), 2, 400)
		elif arg.begins_with("--rounds="):
			Cfg.round_count = clampi(arg.substr(9).to_int(), 1, 50)
		elif arg.begins_with("--round-seconds="):
			Cfg.round_seconds = maxf(1.0, arg.substr(16).to_float())
		elif arg.begins_with("--speed="):
			Cfg.time_scale = clampf(arg.substr(8).to_float(), 0.125, 16.0)
		elif arg.begins_with("--arena="):
			Cfg.arena_size = clampi(arg.substr(8).to_int(), 32, 256)
		elif arg.begins_with("--shot="):
			var spec: String = arg.substr(7)
			var bits: PackedStringArray = spec.split(":")
			_shot_frames = maxi(1, String(bits[0]).to_int())
			if bits.size() > 1:
				_shot_path = String(bits[1])
	if seed_value != 0:
		Rng.reset(seed_value)
	# The master seed anchors the whole training run: generation g plays the
	# arena given by seed_for_generation(g), so a thousand-generation run is
	# reproducible from this one number.
	Lineage.set_master_seed(Cfg.seed_value)


func _process(_delta: float) -> void:
	if _shot_frames > 0:
		_shot_frames -= 1
		if _shot_frames == 0:
			_capture_and_quit()
	if selftest and _finished:
		return


## Render one frame to a PNG. Used to eyeball the arena without a human at the
## keyboard - the whole scene is procedural, so a screenshot is the only way to
## confirm the shaders, billboards and lighting actually assemble.
func _capture_and_quit() -> void:
	await RenderingServer.frame_post_draw
	var image: Image = get_viewport().get_texture().get_image()
	var err: int = image.save_png(_shot_path)
	print("[shot] %s -> %s (%dx%d)" % [
		"saved" if err == OK else "failed", _shot_path,
		image.get_width(), image.get_height()])
	get_tree().quit(0 if err == OK else 1)


# ------------------------------------------------------------------- events
func _on_battle_resolved(result: Dictionary) -> void:
	if selftest or not Cfg.camera_follow_action:
		return
	# Snap the camera to a fight only if the viewer is not busy watching someone.
	if rig.follow_target != null:
		return
	var victor_id: int = int(result["a"]["id"]) if int(result["winner"]) == 0 \
		else int(result["b"]["id"])
	var entity = director.entity_by_id(victor_id)
	if entity != null and entity.visible:
		rig.target_focus = entity.global_position


func _on_run_finished(report: Dictionary) -> void:
	_finished = true
	if not selftest:
		return
	var econ: Dictionary = report.get("economy", {})
	print("[game] g%d survivors=%s/%s battles=%s | sacrifices=%s purchases=%s items=%s gifted=%s | released=%s declined=%s | events=%d" % [
		Lineage.generation, str(report.get("survivors", 0)), str(report.get("trainers", 0)),
		str(report.get("battles", 0)), str(econ.get("sacrifices", 0)),
		str(econ.get("purchases", 0)), str(econ.get("items_used", 0)),
		str(econ.get("money_gifted", 0)), str(econ.get("pokemon_released", 0)),
		str(econ.get("prizes_declined", 0)), Chronicle.total_written])
	print("       well: %s visits, %s ticks spent there" % [
		str(econ.get("well_visits", 0)), str(econ.get("well_ticks", 0))])
	print("       actions: %s" % JSON.stringify(report.get("actions", {})))
	if _verbose_report:
		print(JSON.stringify(_trim_report(report), "  "))


func _on_generation_completed(summary: Dictionary) -> void:
	if not selftest:
		return
	var fit: Dictionary = summary.get("fitness", {})
	var champ: Dictionary = summary.get("champion", {})
	print("[gen ] %3d  best=%8.1f  mean=%8.1f  survivors=%2s  champion=%8.1f%s  mix=%s" % [
		int(summary.get("generation", 0)), float(fit.get("best", 0.0)),
		float(fit.get("mean", 0.0)), str(summary.get("survivors", 0)),
		float(champ.get("fitness", 0.0)),
		"  *NEW*" if bool(champ.get("new", false)) else "       ",
		JSON.stringify(summary.get("composition", {}))])

	var target: int = Cfg.max_generations
	if target > 0 and Lineage.generation >= target:
		print("[selftest] ---- FINAL REPORT ----")
		print(JSON.stringify(_trim_report(director.report()), "  "))
		print("[selftest] lineage: %s" % JSON.stringify(Lineage.summary()))
		print("[selftest] chronicle: %s (%d events this generation)" % [
			Chronicle.log_file_path(), Chronicle.total_written])
		print("[selftest] events by category: %s" % JSON.stringify(Chronicle.counts))
		print("[selftest] OK")
		get_tree().quit(0)


func _trim_report(report: Dictionary) -> Dictionary:
	var out: Dictionary = report.duplicate(true)
	var standings: Array = out.get("standings", [])
	out["standings"] = standings.slice(0, 10)
	out["standings_truncated_to"] = 10
	out.erase("chronicle")
	return out


# -------------------------------------------------------------------- input
func focus_entity(entity_id: int) -> void:
	var e = director.entity_by_id(entity_id)
	if e != null:
		rig.focus_on(e, true)


func _unhandled_input(event: InputEvent) -> void:
	if selftest:
		return
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_LEFT and mb.pressed:
			var candidates: Array = []
			for t in director.trainers:
				if t.alive:
					candidates.append(t)
			for w in director.wilds:
				if w.alive:
					candidates.append(w)
			var picked: Node3D = rig.pick(mb.position, candidates)
			if picked != null and hud.has_method("select_entity"):
				hud.select_entity(picked.id)
				rig.target_focus = picked.global_position
		return

	if not (event is InputEventKey) or not event.is_pressed() or event.is_echo():
		return
	var key: int = (event as InputEventKey).keycode
	match key:
		KEY_SPACE:
			get_tree().paused = not get_tree().paused
		KEY_BRACKETLEFT:
			Cfg.time_scale = clampf(Cfg.time_scale * 0.5, 0.125, 16.0)
		KEY_BRACKETRIGHT:
			Cfg.time_scale = clampf(Cfg.time_scale * 2.0, 0.125, 16.0)
		KEY_F:
			if hud.has_method("selected_id"):
				focus_entity(hud.selected_id())
		KEY_C:
			rig.clear_follow()
		KEY_G:
			# Jump the camera to the wishing well, where the money is.
			if director.world != null:
				rig.clear_follow()
				rig.target_focus = director.world.well_position()
		KEY_TAB:
			_cycle_selection()
		KEY_L:
			if hud.has_method("show_headlines_only"):
				hud.show_headlines_only()
		KEY_K:
			if hud.has_method("show_all_categories"):
				hud.show_all_categories()
		KEY_R:
			if hud.has_method("show_report"):
				hud.show_report(director.report())
		KEY_ESCAPE:
			get_tree().quit()


func _cycle_selection() -> void:
	var alive: Array = director.alive_trainers()
	if alive.is_empty():
		return
	_cycle_index = (_cycle_index + 1) % alive.size()
	var t: TrainerAgent = alive[_cycle_index]
	if hud.has_method("select_entity"):
		hud.select_entity(t.id)
	rig.focus_on(t, true)
