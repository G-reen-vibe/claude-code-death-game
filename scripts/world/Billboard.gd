class_name Billboard
extends Node3D
## A 2.5D character: an upright camera-facing quad running the Octopath
## billboard shader, a soft ground shadow, and a floating status bar.

var sprite: MeshInstance3D
var shadow: MeshInstance3D
var bar_back: MeshInstance3D
var bar_fill: MeshInstance3D
var material: ShaderMaterial

var _height: float = 2.4
var _width: float = 1.6
var _flash: float = 0.0
var _flash_decay: float = 2.2
var _bar_visible: bool = true


func setup(texture: Texture2D, width: float, height: float, tint: Color = Color.WHITE) -> void:
	_width = width
	_height = height

	var shader: Shader = load("res://shaders/octopath_billboard.gdshader")
	material = ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter("sprite_texture", texture)
	material.set_shader_parameter("modulate", tint)
	material.set_shader_parameter("outline_width", 1.0)
	material.set_shader_parameter("rim_strength", 0.85)
	material.set_shader_parameter("alpha_cut", 0.4)
	material.set_shader_parameter("bob_amount", 0.045)
	material.set_shader_parameter("bob_speed", 2.6)

	var quad := QuadMesh.new()
	quad.size = Vector2(width, height)
	sprite = MeshInstance3D.new()
	sprite.name = "Sprite"
	sprite.mesh = quad
	sprite.material_override = material
	sprite.position = Vector3(0.0, height * 0.5, 0.0)
	sprite.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(sprite)

	_build_shadow(width)
	_build_bar(width)


func _build_shadow(width: float) -> void:
	var quad := QuadMesh.new()
	quad.size = Vector2(width * 0.85, width * 0.55)
	quad.orientation = PlaneMesh.FACE_Y
	shadow = MeshInstance3D.new()
	shadow.name = "Shadow"
	shadow.mesh = quad
	var mat := StandardMaterial3D.new()
	mat.albedo_texture = SpriteFactory.shadow_texture()
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.no_depth_test = false
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	shadow.material_override = mat
	shadow.position = Vector3(0.0, 0.03, 0.0)
	shadow.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(shadow)


func _build_bar(width: float) -> void:
	bar_back = _make_bar_quad(width * 0.9, 0.10, Color(0.06, 0.05, 0.09, 0.85))
	bar_back.position = Vector3(0.0, _height + 0.24, 0.0)
	add_child(bar_back)

	bar_fill = _make_bar_quad(width * 0.86, 0.07, Color(0.36, 0.85, 0.40, 1.0))
	bar_fill.position = Vector3(0.0, _height + 0.24, 0.01)
	add_child(bar_fill)


func _make_bar_quad(w: float, h: float, color: Color) -> MeshInstance3D:
	var quad := QuadMesh.new()
	quad.size = Vector2(w, h)
	var mi := MeshInstance3D.new()
	mi.mesh = quad
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	mat.disable_receive_shadows = true
	mat.no_depth_test = true
	mi.material_override = mat
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	return mi


func _process(delta: float) -> void:
	if _flash > 0.0:
		_flash = maxf(0.0, _flash - delta * _flash_decay)
		if material != null:
			material.set_shader_parameter("flash", _flash)


## Pulse the sprite, e.g. when a battle starts or a Pokemon is stolen.
func flash(strength: float = 1.0, color: Color = Color(1.0, 0.35, 0.25)) -> void:
	_flash = clampf(strength, 0.0, 1.0)
	if material != null:
		material.set_shader_parameter("flash_color", color)
		material.set_shader_parameter("flash", _flash)


func set_tint(color: Color) -> void:
	if material != null:
		material.set_shader_parameter("modulate", color)


func set_outline(color: Color, width: float = 1.0) -> void:
	if material != null:
		material.set_shader_parameter("outline_color", color)
		material.set_shader_parameter("outline_width", width)


## `value` in [0, 1]; the bar recolours from green through amber to red.
func set_bar(value: float) -> void:
	if bar_fill == null:
		return
	var v: float = clampf(value, 0.0, 1.0)
	bar_fill.scale = Vector3(maxf(0.001, v), 1.0, 1.0)
	bar_fill.position.x = -(_width * 0.86) * 0.5 * (1.0 - v)
	var mat: StandardMaterial3D = bar_fill.material_override
	if mat != null:
		var color: Color = Color(0.86, 0.24, 0.22).lerp(Color(0.94, 0.76, 0.24), clampf(v * 2.0, 0.0, 1.0))
		if v > 0.5:
			color = Color(0.94, 0.76, 0.24).lerp(Color(0.36, 0.85, 0.40), (v - 0.5) * 2.0)
		mat.albedo_color = color


func set_bar_visible(visible_state: bool) -> void:
	_bar_visible = visible_state
	if bar_back != null:
		bar_back.visible = visible_state
	if bar_fill != null:
		bar_fill.visible = visible_state


func set_sprite_visible(visible_state: bool) -> void:
	if sprite != null:
		sprite.visible = visible_state
	if shadow != null:
		shadow.visible = visible_state
	set_bar_visible(visible_state and _bar_visible)


func height() -> float:
	return _height
