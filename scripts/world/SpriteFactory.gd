class_name SpriteFactory
extends RefCounted
## Generates every sprite in the game at runtime.
##
## A hundred trainers need a hundred readable, distinguishable silhouettes, and
## the Pokemon data we ship is statistics, not artwork. So both are drawn
## procedurally: trainers as pixel-art figures assembled from a small set of
## archetypes with seeded palettes, and rampagers as mirrored creature masses
## whose colour comes from the species' own Color field and whose accent and
## spines come from its types. Nothing is loaded from disk, and the same seed
## always produces the same character.

const TRAINER_W: int = 32
const TRAINER_H: int = 48
const MON_W: int = 48
const MON_H: int = 48

## Archetypes give each trainer a distinct silhouette at arena zoom.
enum Head { CAP, LONG_HAIR, HOOD, SPIKED, BANDANA, TOPKNOT }

const SKIN_TONES: Array[Color] = [
	Color(0.98, 0.82, 0.69), Color(0.92, 0.73, 0.57), Color(0.80, 0.60, 0.44),
	Color(0.64, 0.45, 0.32), Color(0.47, 0.32, 0.23), Color(0.34, 0.23, 0.17),
]

const HAIR_TONES: Array[Color] = [
	Color(0.14, 0.11, 0.10), Color(0.32, 0.20, 0.12), Color(0.55, 0.36, 0.18),
	Color(0.82, 0.68, 0.36), Color(0.72, 0.22, 0.18), Color(0.30, 0.44, 0.72),
	Color(0.52, 0.28, 0.62), Color(0.86, 0.86, 0.88), Color(0.24, 0.56, 0.46),
]

const CLOTH_TONES: Array[Color] = [
	Color(0.78, 0.24, 0.24), Color(0.24, 0.42, 0.76), Color(0.22, 0.58, 0.36),
	Color(0.86, 0.62, 0.18), Color(0.52, 0.26, 0.66), Color(0.90, 0.90, 0.92),
	Color(0.18, 0.19, 0.24), Color(0.84, 0.44, 0.62), Color(0.24, 0.62, 0.68),
	Color(0.60, 0.36, 0.20),
]

const SPECIES_COLORS: Dictionary = {
	"Red": Color(0.82, 0.24, 0.22), "Blue": Color(0.28, 0.45, 0.80),
	"Yellow": Color(0.92, 0.80, 0.26), "Green": Color(0.34, 0.68, 0.36),
	"Black": Color(0.22, 0.21, 0.26), "Brown": Color(0.54, 0.38, 0.24),
	"Purple": Color(0.55, 0.34, 0.68), "Gray": Color(0.58, 0.58, 0.62),
	"White": Color(0.90, 0.90, 0.92), "Pink": Color(0.92, 0.62, 0.72),
}

static var _shadow_texture: ImageTexture = null


# ------------------------------------------------------------------ trainers
## Build one trainer's sprite. `seed_value` fully determines the appearance.
static func trainer_texture(seed_value: int) -> ImageTexture:
	var rng := RandomStream.new(seed_value)
	var img := Image.create(TRAINER_W, TRAINER_H, false, Image.FORMAT_RGBA8)
	img.fill(Color(0, 0, 0, 0))

	var skin: Color = SKIN_TONES[rng.randi_range(0, SKIN_TONES.size() - 1)]
	var hair: Color = HAIR_TONES[rng.randi_range(0, HAIR_TONES.size() - 1)]
	var shirt: Color = CLOTH_TONES[rng.randi_range(0, CLOTH_TONES.size() - 1)]
	var trousers: Color = CLOTH_TONES[rng.randi_range(0, CLOTH_TONES.size() - 1)].darkened(0.28)
	var accent: Color = CLOTH_TONES[rng.randi_range(0, CLOTH_TONES.size() - 1)]
	var boots: Color = Color(0.20, 0.16, 0.14).lerp(accent, 0.25)
	var head_style: int = rng.randi_range(0, 5)
	var bulk: int = rng.randi_range(0, 1)

	var cx: int = TRAINER_W / 2

	# --- legs -----------------------------------------------------------
	_rect(img, cx - 5, 34, 4, 10, trousers)
	_rect(img, cx + 1, 34, 4, 10, trousers)
	_rect(img, cx - 6, 44, 6, 3, boots)
	_rect(img, cx + 1, 44, 6, 3, boots)

	# --- torso ----------------------------------------------------------
	var tw: int = 12 + bulk * 2
	_rect(img, cx - tw / 2, 20, tw, 15, shirt)
	# Jacket panel and belt read at a distance and vary the silhouette.
	_rect(img, cx - tw / 2, 20, 3, 15, accent)
	_rect(img, cx - tw / 2, 31, tw, 2, trousers.darkened(0.2))

	# --- arms -----------------------------------------------------------
	_rect(img, cx - tw / 2 - 3, 21, 3, 12, shirt.darkened(0.12))
	_rect(img, cx + tw / 2, 21, 3, 12, shirt.darkened(0.12))
	_rect(img, cx - tw / 2 - 3, 32, 3, 3, skin)
	_rect(img, cx + tw / 2, 32, 3, 3, skin)

	# --- head -----------------------------------------------------------
	_rect(img, cx - 5, 9, 10, 11, skin)
	_rect(img, cx - 4, 20, 8, 2, skin.darkened(0.15))   # neck
	# eyes
	_px(img, cx - 3, 14, Color(0.10, 0.09, 0.12))
	_px(img, cx - 3, 15, Color(0.10, 0.09, 0.12))
	_px(img, cx + 2, 14, Color(0.10, 0.09, 0.12))
	_px(img, cx + 2, 15, Color(0.10, 0.09, 0.12))

	# --- head style -----------------------------------------------------
	match head_style:
		Head.CAP:
			_rect(img, cx - 6, 7, 12, 4, hair)
			_rect(img, cx - 6, 6, 12, 2, accent)
			_rect(img, cx - 9, 10, 5, 2, accent)      # brim
		Head.LONG_HAIR:
			_rect(img, cx - 6, 6, 12, 6, hair)
			_rect(img, cx - 7, 10, 2, 14, hair)
			_rect(img, cx + 5, 10, 2, 14, hair)
		Head.HOOD:
			_rect(img, cx - 7, 5, 14, 9, accent)
			_rect(img, cx - 5, 11, 10, 4, skin)
			_rect(img, cx - 7, 13, 3, 8, accent)
			_rect(img, cx + 4, 13, 3, 8, accent)
			_px(img, cx - 3, 14, Color(0.10, 0.09, 0.12))
			_px(img, cx + 2, 14, Color(0.10, 0.09, 0.12))
		Head.SPIKED:
			_rect(img, cx - 6, 7, 12, 4, hair)
			for i in 5:
				var sx: int = cx - 6 + i * 3
				_rect(img, sx, 4 - (i % 2), 2, 4, hair)
		Head.BANDANA:
			_rect(img, cx - 6, 7, 12, 3, accent)
			_rect(img, cx - 6, 10, 12, 1, accent.darkened(0.3))
			_rect(img, cx + 5, 8, 4, 2, accent)
		Head.TOPKNOT:
			_rect(img, cx - 6, 8, 12, 3, hair)
			_rect(img, cx - 2, 3, 4, 5, hair)
			_rect(img, cx - 3, 2, 6, 2, hair.darkened(0.2))

	_shade_right_half(img, cx, 0.82)
	_dither_edges(img, rng)

	var tex := ImageTexture.create_from_image(img)
	return tex


# ---------------------------------------------------------------- rampagers
## A wild Pokemon's sprite: a mirrored mass grown from the centre, tinted by
## the species' own Color field with type-coloured accents and spines.
static func rampager_texture(species_id: String, seed_value: int) -> ImageTexture:
	var sp: Dictionary = Dex.get_species(species_id)
	var rng := RandomStream.new(seed_value ^ Dex.bst_of(species_id) * 7919)
	var img := Image.create(MON_W, MON_H, false, Image.FORMAT_RGBA8)
	img.fill(Color(0, 0, 0, 0))

	var body: Color = SPECIES_COLORS.get(String(sp.get("color", "Gray")), Color(0.55, 0.55, 0.58))
	var types: Array = sp.get("types", ["NORMAL"])
	var accent: Color = Dex.type_color(String(types[0]))
	var second: Color = Dex.type_color(String(types[types.size() - 1]))
	var bst: int = int(sp.get("bst", 400))
	var scale: float = clampf(float(bst) / 720.0, 0.35, 1.0)

	var cx: int = MON_W / 2
	var base_y: int = MON_H - 6
	var mass_h: int = int(lerpf(16.0, 34.0, scale))
	var mass_w: int = int(lerpf(7.0, 13.0, scale))

	# Core body: a stack of mirrored horizontal bands of varying width.
	var widths: PackedInt32Array = PackedInt32Array()
	widths.resize(mass_h)
	var w: float = float(mass_w) * 0.55
	for i in mass_h:
		var t: float = float(i) / float(maxi(1, mass_h - 1))
		var target: float = float(mass_w) * (0.55 + 0.75 * sin(t * PI))
		w = lerpf(w, target, 0.55) + rng.randf_range(-1.1, 1.1)
		widths[i] = clampi(int(w), 2, mass_w + 2)

	for i in mass_h:
		var y: int = base_y - i
		var half: int = widths[i]
		var shade: float = 1.0 - 0.30 * (1.0 - float(i) / float(maxi(1, mass_h)))
		var row: Color = body * shade
		row.a = 1.0
		_rect(img, cx - half, y, half * 2, 1, row)

	# Legs.
	var legs: int = 2 if rng.chance(0.7) else 4
	for l in legs:
		var lx: int = cx - widths[0] + int(float(l) * float(widths[0] * 2) / float(maxi(1, legs - 1)) if legs > 1 else 0)
		lx = clampi(lx, 2, MON_W - 4)
		_rect(img, lx, base_y + 1, 3, 5, body.darkened(0.35))

	# Type-coloured spines / fins along the back, scaled by raw power.
	var spines: int = clampi(int(scale * 7.0), 2, 7)
	for s in spines:
		var sy: int = base_y - int(float(mass_h) * (0.35 + 0.55 * float(s) / float(spines)))
		var sw: int = rng.randi_range(2, 4)
		_rect(img, cx - widths[clampi(base_y - sy, 0, mass_h - 1)] - sw, sy, sw, 2, accent)
		_rect(img, cx + widths[clampi(base_y - sy, 0, mass_h - 1)], sy, sw, 2, second)

	# Head mass and eyes.
	var head_y: int = base_y - mass_h - 4
	var hr: int = clampi(int(float(mass_w) * 0.85), 4, 12)
	_rect(img, cx - hr, head_y, hr * 2, 9, body)
	_rect(img, cx - hr, head_y, hr * 2, 2, body.lightened(0.12))
	var eye_off: int = maxi(2, hr - 3)
	_rect(img, cx - eye_off, head_y + 3, 3, 3, Color(0.97, 0.97, 1.0))
	_rect(img, cx + eye_off - 3, head_y + 3, 3, 3, Color(0.97, 0.97, 1.0))
	# Rampagers are enraged: the pupils glow with the primary type colour.
	_rect(img, cx - eye_off + 1, head_y + 4, 2, 2, accent.lightened(0.25))
	_rect(img, cx + eye_off - 2, head_y + 4, 2, 2, accent.lightened(0.25))
	# Mouth line.
	_rect(img, cx - 3, head_y + 7, 6, 1, Color(0.12, 0.10, 0.14))

	# Horns for the heavy hitters.
	if scale > 0.62:
		_rect(img, cx - hr - 1, head_y - 3, 2, 4, second)
		_rect(img, cx + hr - 1, head_y - 3, 2, 4, second)

	_shade_right_half(img, cx, 0.86)
	return ImageTexture.create_from_image(img)


# --------------------------------------------------------------- decorations
## A soft radial blob used as a fake contact shadow under every character.
static func shadow_texture() -> ImageTexture:
	if _shadow_texture != null:
		return _shadow_texture
	var size: int = 32
	var img := Image.create(size, size, false, Image.FORMAT_RGBA8)
	var c: float = float(size) * 0.5
	for y in size:
		for x in size:
			var d: float = Vector2(float(x) - c + 0.5, float(y) - c + 0.5).length() / c
			var a: float = clampf(1.0 - d, 0.0, 1.0)
			a = a * a * 0.62
			img.set_pixel(x, y, Color(0.04, 0.03, 0.08, a))
	_shadow_texture = ImageTexture.create_from_image(img)
	return _shadow_texture


## A flat coloured bar used for HP pips above characters.
static func bar_texture(fill: Color) -> ImageTexture:
	var img := Image.create(16, 4, false, Image.FORMAT_RGBA8)
	img.fill(fill)
	return ImageTexture.create_from_image(img)


# -------------------------------------------------------------------- pixels
static func _px(img: Image, x: int, y: int, color: Color) -> void:
	if x < 0 or y < 0 or x >= img.get_width() or y >= img.get_height():
		return
	img.set_pixel(x, y, color)


static func _rect(img: Image, x: int, y: int, w: int, h: int, color: Color) -> void:
	for dy in h:
		for dx in w:
			_px(img, x + dx, y + dy, color)


## Darken everything right of centre so the figure reads as lit from the left,
## matching the terrain shader's key direction.
static func _shade_right_half(img: Image, cx: int, factor: float) -> void:
	for y in img.get_height():
		for x in range(cx + 2, img.get_width()):
			var c: Color = img.get_pixel(x, y)
			if c.a <= 0.0:
				continue
			var t: float = clampf(float(x - cx - 2) / float(maxi(1, img.get_width() - cx - 2)), 0.0, 1.0)
			var f: float = lerpf(1.0, factor, t)
			img.set_pixel(x, y, Color(c.r * f, c.g * f, c.b * f, c.a))


## Knock a few corner pixels out so silhouettes are not perfectly rectangular.
static func _dither_edges(img: Image, rng: RandomStream) -> void:
	for y in img.get_height():
		for x in img.get_width():
			var c: Color = img.get_pixel(x, y)
			if c.a <= 0.0:
				continue
			var neighbours: int = 0
			for d in [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1)]:
				var nx: int = x + d.x
				var ny: int = y + d.y
				if nx < 0 or ny < 0 or nx >= img.get_width() or ny >= img.get_height():
					continue
				if img.get_pixel(nx, ny).a > 0.0:
					neighbours += 1
			if neighbours <= 1 and rng.chance(0.5):
				img.set_pixel(x, y, Color(0, 0, 0, 0))
