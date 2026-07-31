class_name CameraRig
extends Node3D
## Diorama camera.
##
## Orbits a focus point at a fixed-ish pitch, which is the framing HD-2D scenes
## want: high enough to read the voxel terrain as a model, low enough that the
## billboards keep their height. It can free-roam, lock onto an agent, or chase
## whatever battle just started.

@export var camera_path: NodePath = ^"Camera3D"

var camera: Camera3D
var focus: Vector3 = Vector3.ZERO
var target_focus: Vector3 = Vector3.ZERO

var yaw: float = 0.7
var pitch: float = -0.80
var distance: float = 42.0
var target_distance: float = 42.0

var follow_target: Node3D = null
var free_look: bool = false

var _dragging: bool = false
var _bounds_min: Vector3 = Vector3(-1000, -1000, -1000)
var _bounds_max: Vector3 = Vector3(1000, 1000, 1000)


func _ready() -> void:
	camera = get_node_or_null(camera_path) as Camera3D
	if camera == null:
		camera = Camera3D.new()
		camera.name = "Camera3D"
		add_child(camera)
	set_process(true)


func configure_for_world(world: VoxelWorld) -> void:
	var centre: Vector3 = world.world_center()
	var extent: Vector3 = world.world_extent()
	focus = centre
	target_focus = centre
	distance = maxf(extent.x, extent.z) * 0.95
	target_distance = distance
	_bounds_min = Vector3(0.0, 0.0, 0.0)
	_bounds_max = Vector3(extent.x, extent.y, extent.z)


func focus_on(node: Node3D, lock: bool = true) -> void:
	if node == null:
		return
	follow_target = node if lock else null
	target_focus = node.global_position


func clear_follow() -> void:
	follow_target = null


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP and mb.pressed:
			target_distance = clampf(target_distance * 0.88, 8.0, 260.0)
		elif mb.button_index == MOUSE_BUTTON_WHEEL_DOWN and mb.pressed:
			target_distance = clampf(target_distance * 1.14, 8.0, 260.0)
		elif mb.button_index == MOUSE_BUTTON_RIGHT or mb.button_index == MOUSE_BUTTON_MIDDLE:
			_dragging = mb.pressed
	elif event is InputEventMouseMotion and _dragging:
		var mm := event as InputEventMouseMotion
		yaw -= mm.relative.x * 0.006
		pitch = clampf(pitch - mm.relative.y * 0.005, -1.45, -0.10)
		follow_target = null


func _process(delta: float) -> void:
	# Keyboard panning breaks any lock, which is what a viewer expects.
	var pan := Vector3.ZERO
	if Input.is_key_pressed(KEY_W):
		pan.z -= 1.0
	if Input.is_key_pressed(KEY_S):
		pan.z += 1.0
	if Input.is_key_pressed(KEY_A):
		pan.x -= 1.0
	if Input.is_key_pressed(KEY_D):
		pan.x += 1.0
	if Input.is_key_pressed(KEY_Q):
		yaw += delta * 1.2
	if Input.is_key_pressed(KEY_E):
		yaw -= delta * 1.2

	if pan.length_squared() > 0.0:
		follow_target = null
		var speed: float = distance * 0.9 * (3.0 if Input.is_key_pressed(KEY_SHIFT) else 1.0)
		var basis_yaw := Basis(Vector3.UP, yaw)
		target_focus += basis_yaw * pan.normalized() * speed * delta

	if follow_target != null and is_instance_valid(follow_target):
		target_focus = follow_target.global_position

	target_focus.x = clampf(target_focus.x, _bounds_min.x, _bounds_max.x)
	target_focus.z = clampf(target_focus.z, _bounds_min.z, _bounds_max.z)

	# The camera lives on real time; the simulation clock never touches it, so
	# framing stays smooth whether the sim is at 0.5x or 16x.
	var blend: float = clampf(delta * 6.0, 0.0, 1.0)
	focus = focus.lerp(target_focus, blend)
	distance = lerpf(distance, target_distance, blend)

	var offset := Vector3(
		cos(pitch) * sin(yaw),
		-sin(pitch),
		cos(pitch) * cos(yaw)) * distance
	global_position = focus + offset
	look_at(focus, Vector3.UP)

	if camera != null:
		# Tilt-shift focus tracks the zoom, so a wide shot always reads as a
		# miniature and a close shot keeps the subject sharp.
		var attrs := camera.attributes as CameraAttributesPractical
		if attrs != null:
			# Keep the subject band sharp and let only the far background and
			# the extreme foreground fall away - a miniature-photography look,
			# not a smeared frame.
			if attrs.dof_blur_far_enabled:
				attrs.dof_blur_far_distance = distance * 1.55
			if attrs.dof_blur_near_enabled:
				attrs.dof_blur_near_distance = maxf(0.5, distance * 0.34)


## Nearest entity to the ray under `screen_pos`, within a screen-space radius.
func pick(screen_pos: Vector2, candidates: Array) -> Node3D:
	if camera == null:
		return null
	var best: Node3D = null
	var best_d: float = 46.0
	for c in candidates:
		if not is_instance_valid(c) or not c.visible:
			continue
		var head: Vector3 = c.global_position + Vector3(0.0, 1.2, 0.0)
		if camera.is_position_behind(head):
			continue
		var p: Vector2 = camera.unproject_position(head)
		var d: float = p.distance_to(screen_pos)
		if d < best_d:
			best_d = d
			best = c
	return best
