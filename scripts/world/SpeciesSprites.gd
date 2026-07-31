class_name SpeciesSprites
extends RefCounted
## Shared cache of the official species artwork.
##
## `tools/bake_data.py` pulls the front-facing sprites from the PokeAPI sprites
## repository into res://assets/sprites/pokemon/<dex>.png - 898 files, under two
## megabytes all told, committed so the game never needs the network.
##
## Textures are loaded on first use and shared by every consumer: a hundred
## trainers with six followers each is six hundred billboards, but only as many
## textures as there are distinct species on the field. Anything missing falls
## back to SpriteFactory's procedural creature, so a partial download degrades
## into stand-in art rather than into a crash.

const SPRITE_DIR := "res://assets/sprites/pokemon"

static var _cache: Dictionary = {}
static var _missing: Dictionary = {}
static var _hits: int = 0
static var _misses: int = 0


## Texture for a species, or null if there is no artwork on disk for it.
static func texture_for(species_id: String) -> Texture2D:
	if _cache.has(species_id):
		_hits += 1
		return _cache[species_id]
	if _missing.has(species_id):
		return null

	var dex: int = int(Dex.get_species(species_id).get("dex", 0))
	if dex <= 0:
		_missing[species_id] = true
		return null

	var path: String = "%s/%d.png" % [SPRITE_DIR, dex]
	if not ResourceLoader.exists(path):
		_missing[species_id] = true
		return null

	var tex: Texture2D = load(path)
	if tex == null:
		_missing[species_id] = true
		return null
	_cache[species_id] = tex
	_misses += 1
	return tex


## Artwork if we have it, procedural creature if we do not. Always returns
## something drawable.
static func texture_or_fallback(species_id: String, seed_value: int) -> Texture2D:
	var tex: Texture2D = texture_for(species_id)
	if tex != null:
		return tex
	return SpriteFactory.rampager_texture(species_id, seed_value)


static func has_art(species_id: String) -> bool:
	return texture_for(species_id) != null


## Billboard size for a species, so a Wailord does not stand the same height as
## a Joltik. Driven by BST rather than the height field, because BST is what the
## player is actually being asked to judge.
static func display_scale(species_id: String, base: float, span: float) -> float:
	var bst: float = float(Dex.bst_of(species_id))
	return lerpf(base, base + span, clampf((bst - 200.0) / 520.0, 0.0, 1.0))


static func stats() -> Dictionary:
	return {
		"cached": _cache.size(),
		"missing": _missing.size(),
		"lookups": _hits + _misses,
	}


## Drop everything. Called between generations so a long training run does not
## keep every species it has ever seen resident.
static func clear() -> void:
	_cache.clear()
	_missing.clear()
	_hits = 0
	_misses = 0
