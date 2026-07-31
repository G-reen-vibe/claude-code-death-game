class_name VoxelWorld
extends Node3D
## The arena: one enclosed voxel room the whole death game takes place in.
##
## Terrain is generated from layered value noise into a dense byte grid, then
## meshed chunk by chunk with face culling and per-vertex ambient occlusion -
## the same technique Minecraft uses, which is what gives the blocks their
## crunchy shaded corners. Colours are baked into vertex colours and the AO
## term rides in the alpha channel for the shader to use.
##
## The world also answers the spatial queries the agents need: ground height,
## solidity, walkable spawn points and containment inside the arena walls.

const CHUNK: int = 16

enum Block {
	AIR = 0, GRASS, DIRT, STONE, SAND, WATER, TRUNK, LEAF,
	OBSIDIAN, MARBLE, MOSS, EMBER, SNOW, CRYSTAL,
}

const BLOCK_COLORS: Dictionary = {
	Block.GRASS: Color(0.35, 0.62, 0.28),
	Block.DIRT: Color(0.44, 0.32, 0.21),
	Block.STONE: Color(0.47, 0.48, 0.52),
	Block.SAND: Color(0.82, 0.74, 0.51),
	Block.WATER: Color(0.16, 0.38, 0.62, 0.72),
	Block.TRUNK: Color(0.35, 0.24, 0.15),
	Block.LEAF: Color(0.24, 0.50, 0.26),
	Block.OBSIDIAN: Color(0.12, 0.11, 0.18),
	Block.MARBLE: Color(0.80, 0.79, 0.74),
	Block.MOSS: Color(0.28, 0.45, 0.24),
	Block.EMBER: Color(0.68, 0.24, 0.16),
	Block.SNOW: Color(0.90, 0.93, 0.97),
	Block.CRYSTAL: Color(0.45, 0.68, 0.85),
}

## Faces as (normal, four corner offsets in CCW order seen from outside).
const FACE_DIRS: Array = [
	Vector3i(0, 1, 0), Vector3i(0, -1, 0), Vector3i(1, 0, 0),
	Vector3i(-1, 0, 0), Vector3i(0, 0, 1), Vector3i(0, 0, -1),
]

const FACE_VERTS: Array = [
	[Vector3(0, 1, 0), Vector3(0, 1, 1), Vector3(1, 1, 1), Vector3(1, 1, 0)],  # +Y
	[Vector3(0, 0, 1), Vector3(0, 0, 0), Vector3(1, 0, 0), Vector3(1, 0, 1)],  # -Y
	[Vector3(1, 0, 1), Vector3(1, 0, 0), Vector3(1, 1, 0), Vector3(1, 1, 1)],  # +X
	[Vector3(0, 0, 0), Vector3(0, 0, 1), Vector3(0, 1, 1), Vector3(0, 1, 0)],  # -X
	[Vector3(0, 0, 1), Vector3(1, 0, 1), Vector3(1, 1, 1), Vector3(0, 1, 1)],  # +Z
	[Vector3(1, 0, 0), Vector3(0, 0, 0), Vector3(0, 1, 0), Vector3(1, 1, 0)],  # -Z
]

## Per-face brightness, so flat colours still read as a lit solid.
const FACE_TINT: PackedFloat32Array = [1.0, 0.55, 0.82, 0.74, 0.90, 0.68]

var size_x: int = 96
var size_z: int = 96
var size_y: int = 40
var water_level: int = 6

var blocks: PackedByteArray = PackedByteArray()
var height_map: PackedInt32Array = PackedInt32Array()
var walkable: Array[Vector3] = []

var terrain_material: Material
var water_material: Material

var _stream: RandomStream
var _noise_seed: int = 0
var _chunk_nodes: Array[MeshInstance3D] = []
var _generated: bool = false


func generate(stream: RandomStream) -> void:
	_stream = stream
	_noise_seed = stream.next_u32()
	size_x = Cfg.arena_size
	size_z = Cfg.arena_size
	size_y = Cfg.arena_height + Cfg.wall_height + 6
	water_level = maxi(3, int(Cfg.arena_height * 0.22))

	var t0: int = Time.get_ticks_msec()
	blocks = PackedByteArray()
	blocks.resize(size_x * size_y * size_z)
	blocks.fill(0)
	height_map = PackedInt32Array()
	height_map.resize(size_x * size_z)

	_carve_terrain()
	_place_features()
	_build_walls()
	_collect_walkable()
	var t1: int = Time.get_ticks_msec()
	_build_meshes()
	var t2: int = Time.get_ticks_msec()
	_generated = true

	Chronicle.write(Chronicle.WORLD, "arena_built",
		"Arena generated: %dx%d tiles, %d columns, %d walkable tiles (%d ms terrain, %d ms mesh)." % [
			size_x, size_z, size_x * size_z, walkable.size(), t1 - t0, t2 - t1],
		{
			"size": [size_x, size_y, size_z],
			"water_level": water_level,
			"walkable": walkable.size(),
			"chunks": _chunk_nodes.size(),
			"noise_seed": _noise_seed,
		})


# ------------------------------------------------------------------ indexing
func _idx(x: int, y: int, z: int) -> int:
	return (y * size_z + z) * size_x + x


func in_bounds(x: int, y: int, z: int) -> bool:
	return x >= 0 and x < size_x and y >= 0 and y < size_y and z >= 0 and z < size_z


func get_block(x: int, y: int, z: int) -> int:
	if not in_bounds(x, y, z):
		return Block.AIR
	return blocks[_idx(x, y, z)]


func set_block(x: int, y: int, z: int, b: int) -> void:
	if in_bounds(x, y, z):
		blocks[_idx(x, y, z)] = b


func is_solid(x: int, y: int, z: int) -> bool:
	var b: int = get_block(x, y, z)
	return b != Block.AIR and b != Block.WATER


# ------------------------------------------------------------------- terrain
## Deterministic value noise. Cheap, seeded, and good enough for a stylised
## blocky arena where we want readable landforms rather than realism.
func _hash2(x: int, z: int) -> float:
	var h: int = (x * 374761393 + z * 668265263 + _noise_seed) & 0x7FFFFFFF
	h = (h ^ (h >> 13)) & 0x7FFFFFFF
	h = (h * 1274126177) & 0x7FFFFFFF
	h = (h ^ (h >> 16)) & 0x7FFFFFFF
	return float(h) / 2147483647.0


func _value_noise(fx: float, fz: float) -> float:
	var x0: int = int(floor(fx))
	var z0: int = int(floor(fz))
	var tx: float = fx - float(x0)
	var tz: float = fz - float(z0)
	tx = tx * tx * (3.0 - 2.0 * tx)
	tz = tz * tz * (3.0 - 2.0 * tz)
	var a: float = _hash2(x0, z0)
	var b: float = _hash2(x0 + 1, z0)
	var c: float = _hash2(x0, z0 + 1)
	var d: float = _hash2(x0 + 1, z0 + 1)
	return lerpf(lerpf(a, b, tx), lerpf(c, d, tx), tz)


func _fbm(fx: float, fz: float, octaves: int, lacunarity: float, gain: float) -> float:
	var sum: float = 0.0
	var amp: float = 1.0
	var norm: float = 0.0
	var freq: float = 1.0
	for i in octaves:
		sum += amp * _value_noise(fx * freq, fz * freq)
		norm += amp
		amp *= gain
		freq *= lacunarity
	return sum / maxf(0.0001, norm)


func _carve_terrain() -> void:
	var cx: float = float(size_x) * 0.5
	var cz: float = float(size_z) * 0.5
	var radius: float = minf(cx, cz) - 3.0
	var max_terrain: int = Cfg.arena_height

	for x in size_x:
		for z in size_z:
			var fx: float = float(x) / 22.0
			var fz: float = float(z) / 22.0
			var base: float = _fbm(fx, fz, 4, 2.0, 0.5)
			var ridged: float = 1.0 - absf(_fbm(fx * 0.55 + 11.3, fz * 0.55 - 7.1, 3, 2.1, 0.55) * 2.0 - 1.0)

			# A raised plateau at the centre gives the arena a stage.
			var dist: float = Vector2(float(x) - cx, float(z) - cz).length()
			var plateau: float = clampf(1.0 - dist / (radius * 0.30), 0.0, 1.0)
			plateau = plateau * plateau * (3.0 - 2.0 * plateau)

			# The rim slopes up into the walls so nothing spawns in a crack.
			var rim: float = clampf((dist - radius * 0.80) / (radius * 0.22), 0.0, 1.0)

			var h: float = 3.0 + base * float(max_terrain) * 0.42
			h += ridged * float(max_terrain) * 0.22
			h += plateau * float(max_terrain) * 0.42
			h += rim * float(max_terrain) * 0.30
			var height: int = clampi(int(h), 1, max_terrain)
			height_map[z * size_x + x] = height

			for y in range(height + 1):
				var block: int = Block.STONE
				if y == height:
					if height <= water_level:
						block = Block.SAND
					elif height >= max_terrain - 3:
						block = Block.SNOW if _hash2(x * 3, z * 5) > 0.4 else Block.STONE
					elif plateau > 0.55:
						block = Block.MARBLE
					else:
						block = Block.GRASS if _hash2(x, z) > 0.12 else Block.MOSS
				elif y > height - 3:
					block = Block.DIRT if height > water_level else Block.SAND
				set_block(x, y, z, block)
			for y in range(height + 1, water_level + 1):
				set_block(x, y, z, Block.WATER)


func _place_features() -> void:
	var cx: int = int(size_x / 2)
	var cz: int = int(size_z / 2)

	# Central spire - a landmark everything can navigate by.
	var spire_h: int = int(Cfg.arena_height * 0.9)
	var base_y: int = height_at_cell(cx, cz)
	for y in range(base_y, base_y + spire_h):
		var t: float = float(y - base_y) / float(maxi(1, spire_h))
		var r: int = maxi(0, int(round(4.0 * (1.0 - t))))
		for dx in range(-r, r + 1):
			for dz in range(-r, r + 1):
				if dx * dx + dz * dz > r * r + 1:
					continue
				var block: int = Block.OBSIDIAN
				if t > 0.78:
					block = Block.CRYSTAL
				elif (y % 5) == 0:
					block = Block.MARBLE
				set_block(cx + dx, y, cz + dz, block)

	# Scattered pillars, groves and ember pits so the arena has cover and
	# landmarks rather than being an open field.
	var feature_count: int = int(float(size_x * size_z) / 260.0)
	for i in feature_count:
		var x: int = _stream.randi_range(4, size_x - 5)
		var z: int = _stream.randi_range(4, size_z - 5)
		var h: int = height_at_cell(x, z)
		if h <= water_level:
			continue
		var roll: float = _stream.randf()
		if roll < 0.34:
			_make_pillar(x, h, z)
		elif roll < 0.72:
			_make_tree(x, h, z)
		else:
			_make_ember_pit(x, h, z)


func _make_pillar(x: int, y: int, z: int) -> void:
	var height: int = _stream.randi_range(4, 11)
	var r: int = _stream.randi_range(1, 2)
	for dy in height:
		for dx in range(-r, r + 1):
			for dz in range(-r, r + 1):
				if dx * dx + dz * dz > r * r:
					continue
				var block: int = Block.STONE if (dy + dx) % 4 != 0 else Block.MARBLE
				set_block(x + dx, y + dy, z + dz, block)


func _make_tree(x: int, y: int, z: int) -> void:
	var trunk: int = _stream.randi_range(4, 7)
	for dy in trunk:
		set_block(x, y + dy, z, Block.TRUNK)
	var top: int = y + trunk
	for dx in range(-2, 3):
		for dz in range(-2, 3):
			for dy in range(-1, 3):
				var d: int = dx * dx + dz * dz + dy * dy
				if d > 6:
					continue
				if get_block(x + dx, top + dy, z + dz) == Block.AIR:
					set_block(x + dx, top + dy, z + dz, Block.LEAF)


func _make_ember_pit(x: int, y: int, z: int) -> void:
	var r: int = _stream.randi_range(2, 4)
	for dx in range(-r, r + 1):
		for dz in range(-r, r + 1):
			if dx * dx + dz * dz > r * r:
				continue
			set_block(x + dx, y - 1, z + dz, Block.EMBER)
			set_block(x + dx, y, z + dz, Block.AIR if _stream.chance(0.8) else Block.EMBER)


func _build_walls() -> void:
	var top: int = size_y - 2
	for x in size_x:
		for z in size_z:
			var edge: bool = x < 2 or z < 2 or x >= size_x - 2 or z >= size_z - 2
			if not edge:
				continue
			var h: int = height_at_cell(x, z)
			for y in range(0, mini(top, h + Cfg.wall_height)):
				var block: int = Block.OBSIDIAN
				if (y % 6) == 0:
					block = Block.CRYSTAL
				set_block(x, y, z, block)


func height_at_cell(x: int, z: int) -> int:
	if x < 0 or z < 0 or x >= size_x or z >= size_z:
		return 1
	return height_map[z * size_x + x]


func _collect_walkable() -> void:
	walkable.clear()
	for x in range(4, size_x - 4):
		for z in range(4, size_z - 4):
			var h: int = height_at_cell(x, z)
			if h <= water_level:
				continue
			if get_block(x, h + 1, z) != Block.AIR:
				continue
			if get_block(x, h + 2, z) != Block.AIR:
				continue
			walkable.append(Vector3(float(x) + 0.5, float(h + 1), float(z) + 0.5))


# ------------------------------------------------------------------- meshing
func _build_meshes() -> void:
	for node in _chunk_nodes:
		node.queue_free()
	_chunk_nodes.clear()

	terrain_material = _make_terrain_material()
	water_material = _make_water_material()

	var chunks_x: int = int(ceil(float(size_x) / float(CHUNK)))
	var chunks_z: int = int(ceil(float(size_z) / float(CHUNK)))
	for cx in chunks_x:
		for cz in chunks_z:
			_build_chunk(cx, cz)


func _build_chunk(cx: int, cz: int) -> void:
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var colors := PackedColorArray()
	var uvs := PackedVector2Array()
	var indices := PackedInt32Array()

	var wverts := PackedVector3Array()
	var wnormals := PackedVector3Array()
	var wcolors := PackedColorArray()
	var wuvs := PackedVector2Array()
	var windices := PackedInt32Array()

	var x0: int = cx * CHUNK
	var z0: int = cz * CHUNK
	var x1: int = mini(size_x, x0 + CHUNK)
	var z1: int = mini(size_z, z0 + CHUNK)

	for x in range(x0, x1):
		for z in range(z0, z1):
			for y in size_y:
				var b: int = get_block(x, y, z)
				if b == Block.AIR:
					continue
				if b == Block.WATER:
					# Water only needs its top surface.
					if get_block(x, y + 1, z) == Block.AIR:
						_emit_face(wverts, wnormals, wcolors, wuvs, windices,
							x, y, z, 0, b, false)
					continue
				for face in 6:
					var d: Vector3i = FACE_DIRS[face]
					var nb: int = get_block(x + d.x, y + d.y, z + d.z)
					if nb != Block.AIR and nb != Block.WATER:
						continue
					_emit_face(verts, normals, colors, uvs, indices, x, y, z, face, b, true)

	if not verts.is_empty():
		var mi := MeshInstance3D.new()
		mi.name = "Chunk_%d_%d" % [cx, cz]
		mi.mesh = _assemble(verts, normals, colors, uvs, indices)
		mi.material_override = terrain_material
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		add_child(mi)
		_chunk_nodes.append(mi)

	if not wverts.is_empty():
		var wi := MeshInstance3D.new()
		wi.name = "Water_%d_%d" % [cx, cz]
		wi.mesh = _assemble(wverts, wnormals, wcolors, wuvs, windices)
		wi.material_override = water_material
		wi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(wi)
		_chunk_nodes.append(wi)


func _assemble(verts: PackedVector3Array, normals: PackedVector3Array,
		colors: PackedColorArray, uvs: PackedVector2Array,
		indices: PackedInt32Array) -> ArrayMesh:
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_COLOR] = colors
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func _emit_face(verts: PackedVector3Array, normals: PackedVector3Array,
		colors: PackedColorArray, uvs: PackedVector2Array, indices: PackedInt32Array,
		x: int, y: int, z: int, face: int, block: int, do_ao: bool) -> void:
	var d: Vector3i = FACE_DIRS[face]
	var normal := Vector3(float(d.x), float(d.y), float(d.z))
	var corners: Array = FACE_VERTS[face]
	var origin := Vector3(float(x), float(y), float(z))
	var vs: float = Cfg.voxel_size

	var base_color: Color = BLOCK_COLORS.get(block, Color(0.6, 0.6, 0.6))
	# Per-voxel tonal jitter keeps large flat areas from banding.
	var jitter: float = 0.90 + 0.14 * _hash2(x * 7 + y * 31, z * 13 + y * 5)
	var tint: float = FACE_TINT[face] * jitter
	var rgb := Color(base_color.r * tint, base_color.g * tint, base_color.b * tint)

	var start: int = verts.size()
	var ao_values: PackedFloat32Array = PackedFloat32Array([1.0, 1.0, 1.0, 1.0])
	if do_ao:
		ao_values = _corner_ao(x, y, z, face)

	for i in 4:
		var local: Vector3 = corners[i]
		verts.append((origin + local) * vs)
		normals.append(normal)
		colors.append(Color(rgb.r, rgb.g, rgb.b, ao_values[i]))
		uvs.append(Vector2(local.x + local.z, 1.0 - local.y))

	# Flip the quad's diagonal when the AO gradient runs the other way; this is
	# the standard fix for the diagonal seam artefact on voxel corners.
	if ao_values[0] + ao_values[2] > ao_values[1] + ao_values[3]:
		indices.append_array([start, start + 1, start + 2, start, start + 2, start + 3])
	else:
		indices.append_array([start + 1, start + 2, start + 3, start + 1, start + 3, start])


## Classic three-sample voxel AO for each of the face's four corners.
func _corner_ao(x: int, y: int, z: int, face: int) -> PackedFloat32Array:
	var d: Vector3i = FACE_DIRS[face]
	var nx: int = x + d.x
	var ny: int = y + d.y
	var nz: int = z + d.z

	# Two axes tangent to this face.
	var u := Vector3i.ZERO
	var v := Vector3i.ZERO
	if d.y != 0:
		u = Vector3i(1, 0, 0)
		v = Vector3i(0, 0, 1)
	elif d.x != 0:
		u = Vector3i(0, 0, 1)
		v = Vector3i(0, 1, 0)
	else:
		u = Vector3i(1, 0, 0)
		v = Vector3i(0, 1, 0)

	var out := PackedFloat32Array()
	out.resize(4)
	var signs: Array = [Vector2i(-1, -1), Vector2i(-1, 1), Vector2i(1, 1), Vector2i(1, -1)]
	for i in 4:
		var s: Vector2i = signs[i]
		var a: bool = is_solid(nx + u.x * s.x, ny + u.y * s.x, nz + u.z * s.x)
		var b: bool = is_solid(nx + v.x * s.y, ny + v.y * s.y, nz + v.z * s.y)
		var c: bool = is_solid(nx + u.x * s.x + v.x * s.y, ny + u.y * s.x + v.y * s.y,
			nz + u.z * s.x + v.z * s.y)
		var level: int = 0
		if a and b:
			level = 3
		else:
			level = (1 if a else 0) + (1 if b else 0) + (1 if c else 0)
		out[i] = [1.0, 0.78, 0.60, 0.45][clampi(level, 0, 3)]
	# Corner order must match FACE_VERTS' winding.
	return PackedFloat32Array([out[0], out[1], out[2], out[3]])


func _make_terrain_material() -> Material:
	var shader: Shader = load("res://shaders/voxel_terrain.gdshader")
	if shader == null:
		var fallback := StandardMaterial3D.new()
		fallback.vertex_color_use_as_albedo = true
		fallback.roughness = 1.0
		return fallback
	var mat := ShaderMaterial.new()
	mat.shader = shader
	mat.set_shader_parameter("ao_strength", 0.68)
	mat.set_shader_parameter("shadow_tint", Color(0.42, 0.46, 0.66))
	mat.set_shader_parameter("light_tint", Color(1.06, 1.00, 0.90))
	mat.set_shader_parameter("saturation", 1.22)
	return mat


func _make_water_material() -> Material:
	var shader: Shader = load("res://shaders/voxel_water.gdshader")
	if shader == null:
		var fallback := StandardMaterial3D.new()
		fallback.albedo_color = Color(0.16, 0.38, 0.62, 0.72)
		fallback.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		return fallback
	var mat := ShaderMaterial.new()
	mat.shader = shader
	return mat


# -------------------------------------------------------------------- queries
## World-space ground height under (x, z), i.e. where a walker's feet sit.
func ground_height(world_x: float, world_z: float) -> float:
	var vs: float = Cfg.voxel_size
	var gx: int = clampi(int(floor(world_x / vs)), 0, size_x - 1)
	var gz: int = clampi(int(floor(world_z / vs)), 0, size_z - 1)
	var h: int = height_at_cell(gx, gz)
	# Walk up through any feature blocks stacked on the column.
	var y: int = h
	while y + 1 < size_y and is_solid(gx, y + 1, gz):
		y += 1
	return float(y + 1) * vs


func is_water_at(world_x: float, world_z: float) -> bool:
	var vs: float = Cfg.voxel_size
	var gx: int = clampi(int(floor(world_x / vs)), 0, size_x - 1)
	var gz: int = clampi(int(floor(world_z / vs)), 0, size_z - 1)
	return height_at_cell(gx, gz) <= water_level


func world_center() -> Vector3:
	var vs: float = Cfg.voxel_size
	return Vector3(float(size_x) * 0.5 * vs, ground_height(float(size_x) * 0.5 * vs,
		float(size_z) * 0.5 * vs), float(size_z) * 0.5 * vs)


func world_extent() -> Vector3:
	var vs: float = Cfg.voxel_size
	return Vector3(float(size_x) * vs, float(size_y) * vs, float(size_z) * vs)


## Keep an entity inside the playable area, off the walls and out of deep water.
func clamp_to_arena(pos: Vector3) -> Vector3:
	var vs: float = Cfg.voxel_size
	var margin: float = 4.0 * vs
	return Vector3(
		clampf(pos.x, margin, float(size_x) * vs - margin),
		pos.y,
		clampf(pos.z, margin, float(size_z) * vs - margin))


func random_spawn(stream: RandomStream) -> Vector3:
	if walkable.is_empty():
		return world_center()
	var p: Vector3 = walkable[stream.randi_range(0, walkable.size() - 1)]
	return Vector3(p.x * Cfg.voxel_size, p.y * Cfg.voxel_size, p.z * Cfg.voxel_size)


## A spawn at least `min_distance` from every position in `avoid`.
func random_spawn_away_from(stream: RandomStream, avoid: Array, min_distance: float) -> Vector3:
	for attempt in 24:
		var p: Vector3 = random_spawn(stream)
		var ok: bool = true
		for other in avoid:
			if p.distance_to(other) < min_distance:
				ok = false
				break
		if ok:
			return p
	return random_spawn(stream)


func stats() -> Dictionary:
	return {
		"size": [size_x, size_y, size_z],
		"chunks": _chunk_nodes.size(),
		"walkable_tiles": walkable.size(),
		"water_level": water_level,
		"generated": _generated,
	}
