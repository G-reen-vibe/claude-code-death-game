class_name ItemCatalog
extends RefCounted
## Everything money can buy at the wishing well.
##
## Two kinds. **Held** items are attached to a single Pokemon and change how it
## fights; BattleEngine reads them. **Consumables** are spent out of battle by
## the owning agent, and they matter precisely because Pokemon no longer heal
## during a round - a Hyper Potion at the right moment is the difference
## between fighting the next rampager and being eaten by it.
##
## Prices are tuned against what the well actually pays. A sacrifice returns the
## Pokemon's true stat total one-for-one - roughly 260 for an early-game level
## 25, and 700+ for something raised - so one sacrifice buys a couple of potions
## early or a good held item later. Nothing here is out of reach, and nothing is
## free.

const HELD := "held"
const HEAL := "heal"
const REVIVE := "revive"
const PP := "pp"
const LEVEL := "level"
const VITAMIN := "vitamin"

## id -> {name, price, kind, ...}
const ITEMS: Dictionary = {
	# ---- held ------------------------------------------------------------
	"LEFTOVERS": {"name": "Leftovers", "price": 620, "kind": HELD,
		"desc": "Restores 1/16 max HP at the end of each turn."},
	"CHOICEBAND": {"name": "Choice Band", "price": 900, "kind": HELD,
		"desc": "Physical attacks hit 1.5x harder."},
	"CHOICESPECS": {"name": "Choice Specs", "price": 900, "kind": HELD,
		"desc": "Special attacks hit 1.5x harder."},
	"LIFEORB": {"name": "Life Orb", "price": 820, "kind": HELD,
		"desc": "Damage x1.3, but the holder loses 1/10 max HP per attack."},
	"FOCUSSASH": {"name": "Focus Sash", "price": 700, "kind": HELD,
		"desc": "Survives one otherwise fatal hit taken at full HP."},
	"ASSAULTVEST": {"name": "Assault Vest", "price": 760, "kind": HELD,
		"desc": "Special Defense x1.5."},
	"EVIOLITE": {"name": "Eviolite", "price": 660, "kind": HELD,
		"desc": "Defense and Sp. Def x1.5 for a Pokemon that can still evolve."},
	"ROCKYHELMET": {"name": "Rocky Helmet", "price": 560, "kind": HELD,
		"desc": "Attackers making contact lose 1/6 of their max HP."},
	"SHELLBELL": {"name": "Shell Bell", "price": 520, "kind": HELD,
		"desc": "Heals 1/8 of the damage the holder deals."},
	"QUICKCLAW": {"name": "Quick Claw", "price": 460, "kind": HELD,
		"desc": "20% chance to strike first regardless of Speed."},
	"BLACKSLUDGE": {"name": "Black Sludge", "price": 420, "kind": HELD,
		"desc": "Heals Poison types 1/16 a turn; hurts everyone else."},

	# ---- consumable ------------------------------------------------------
	"POTION": {"name": "Potion", "price": 150, "kind": HEAL, "amount": 60,
		"desc": "Restores 60 HP."},
	"SUPERPOTION": {"name": "Super Potion", "price": 320, "kind": HEAL, "amount": 150,
		"desc": "Restores 150 HP."},
	"HYPERPOTION": {"name": "Hyper Potion", "price": 600, "kind": HEAL, "amount": 300,
		"desc": "Restores 300 HP."},
	"FULLRESTORE": {"name": "Full Restore", "price": 950, "kind": HEAL, "amount": -1,
		"desc": "Fully restores HP and cures any status."},
	"REVIVE": {"name": "Revive", "price": 800, "kind": REVIVE, "amount": 0.5,
		"desc": "Revives a fainted Pokemon with half its HP."},
	"MAXREVIVE": {"name": "Max Revive", "price": 1500, "kind": REVIVE, "amount": 1.0,
		"desc": "Revives a fainted Pokemon at full HP."},
	"ETHER": {"name": "Ether", "price": 240, "kind": PP, "amount": 10,
		"desc": "Restores 10 PP to one move."},
	"MAXELIXIR": {"name": "Max Elixir", "price": 700, "kind": PP, "amount": -1,
		"desc": "Fully restores the PP of every move."},
	"RARECANDY": {"name": "Rare Candy", "price": 1100, "kind": LEVEL, "amount": 1,
		"desc": "Raises one Pokemon's level by one."},
	"PROTEIN": {"name": "Protein", "price": 380, "kind": VITAMIN, "stat": "atk",
		"desc": "+10 Attack EVs."},
	"IRON": {"name": "Iron", "price": 380, "kind": VITAMIN, "stat": "def",
		"desc": "+10 Defense EVs."},
	"CALCIUM": {"name": "Calcium", "price": 380, "kind": VITAMIN, "stat": "spa",
		"desc": "+10 Sp. Atk EVs."},
	"ZINC": {"name": "Zinc", "price": 380, "kind": VITAMIN, "stat": "spd",
		"desc": "+10 Sp. Def EVs."},
	"CARBOS": {"name": "Carbos", "price": 380, "kind": VITAMIN, "stat": "spe",
		"desc": "+10 Speed EVs."},
	"HPUP": {"name": "HP Up", "price": 380, "kind": VITAMIN, "stat": "hp",
		"desc": "+10 HP EVs."},
}

const EV_PER_VITAMIN: int = 10
const EV_STAT_CAP: int = 252
const EV_TOTAL_CAP: int = 510


static func ids() -> Array:
	return ITEMS.keys()


static func has(item_id: String) -> bool:
	return ITEMS.has(item_id)


static func get_item(item_id: String) -> Dictionary:
	return ITEMS.get(item_id, {})


static func item_name(item_id: String) -> String:
	return String(ITEMS.get(item_id, {}).get("name", item_id.capitalize()))


static func price(item_id: String) -> int:
	return int(ITEMS.get(item_id, {}).get("price", 0))


static func kind(item_id: String) -> String:
	return String(ITEMS.get(item_id, {}).get("kind", ""))


static func is_held(item_id: String) -> bool:
	return kind(item_id) == HELD


static func cheapest_price() -> int:
	var best: int = 1 << 30
	for id in ITEMS.keys():
		best = mini(best, price(String(id)))
	return best


static func affordable(money: int) -> Array:
	var out: Array = []
	for id in ITEMS.keys():
		if price(String(id)) <= money:
			out.append(String(id))
	out.sort()
	return out


## Whether this item would do anything useful for `party` right now. Keeps
## agents from buying a Revive with nobody fainted.
static func usefulness(item_id: String, party: Array) -> float:
	var k: String = kind(item_id)
	if party.is_empty():
		return 0.0
	match k:
		HELD:
			var unheld: int = 0
			for p in party:
				if p.held_item == "":
					unheld += 1
			return 0.0 if unheld == 0 else 0.55 + 0.25 * float(unheld) / float(party.size())
		HEAL:
			var missing: float = 0.0
			for p in party:
				if not p.is_fainted():
					missing += 1.0 - p.hp_fraction()
			return clampf(missing / float(party.size()) * 2.2, 0.0, 1.4)
		REVIVE:
			var down: int = 0
			for p in party:
				if p.is_fainted():
					down += 1
			return 0.0 if down == 0 else clampf(0.7 + 0.4 * float(down), 0.0, 1.6)
		PP:
			var dry: float = 0.0
			for p in party:
				for slot in p.move_slots:
					if int(slot["pp"]) == 0:
						dry += 1.0
			return clampf(dry * 0.35, 0.0, 1.2)
		LEVEL:
			return 0.7
		VITAMIN:
			return 0.45
	return 0.3


## Apply a consumable. Returns a human-readable outcome, or "" if it did
## nothing (in which case the caller should not spend the item).
static func apply_consumable(item_id: String, target: PokemonInstance) -> String:
	var item: Dictionary = get_item(item_id)
	if item.is_empty() or target == null:
		return ""
	match String(item.get("kind", "")):
		HEAL:
			if target.is_fainted() or target.hp >= target.max_hp():
				if String(item.get("amount", 0)) == "-1" and target.status != "":
					pass
				elif target.is_fainted() or target.hp >= target.max_hp():
					return ""
			var amount: int = int(item.get("amount", 0))
			if amount < 0:
				var healed_full: int = target.heal(target.max_hp())
				var had: String = target.status
				target.status = ""
				target.status_counter = 0
				return "restored %d HP%s" % [healed_full,
					" and cured %s" % had if had != "" else ""]
			var healed: int = target.heal(amount)
			return "" if healed <= 0 else "restored %d HP" % healed
		REVIVE:
			if not target.is_fainted():
				return ""
			target.hp = maxi(1, int(float(target.max_hp()) * float(item.get("amount", 0.5))))
			target.status = ""
			target.status_counter = 0
			return "revived with %d HP" % target.hp
		PP:
			var restored: int = 0
			var amount_pp: int = int(item.get("amount", 10))
			if amount_pp < 0:
				for slot in target.move_slots:
					restored += int(slot["max_pp"]) - int(slot["pp"])
					slot["pp"] = slot["max_pp"]
			else:
				for slot in target.move_slots:
					if int(slot["pp"]) < int(slot["max_pp"]):
						var before: int = int(slot["pp"])
						slot["pp"] = mini(int(slot["max_pp"]), before + amount_pp)
						restored = int(slot["pp"]) - before
						break
			return "" if restored <= 0 else "restored %d PP" % restored
		LEVEL:
			if target.level >= 100:
				return ""
			var curve: String = String(Dex.get_species(target.species_id).get("growth", "medium"))
			target.exp_points = Dex.exp_for_level(curve, target.level + 1)
			target.level += 1
			target.recalculate_stats()
			var evo: String = Dex.evolution_for(target.species_id, target.level, target.friendship)
			if evo != "":
				target.evolve_into(evo)
				return "reached Lv%d and evolved into %s" % [target.level,
					Dex.species_name(target.species_id)]
			return "reached Lv%d" % target.level
		VITAMIN:
			var stat: String = String(item.get("stat", "hp"))
			var current: int = int(target.evs.get(stat, 0))
			var total: int = 0
			for k in target.evs.keys():
				total += int(target.evs[k])
			if current >= EV_STAT_CAP or total >= EV_TOTAL_CAP:
				return ""
			var gain: int = mini(EV_PER_VITAMIN,
				mini(EV_STAT_CAP - current, EV_TOTAL_CAP - total))
			target.evs[stat] = current + gain
			target.recalculate_stats()
			return "gained %d %s EVs" % [gain, stat.to_upper()]
	return ""
