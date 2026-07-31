#!/usr/bin/env python3
"""
bake_data.py -- builds the offline dataset used by the Death Game simulation.

Two upstream sources are merged:

  * Maruno17/pokemon-essentials (PBS text files)
      species base stats, types, abilities, level-up learnsets, evolutions,
      the full move table (power/accuracy/PP/function code/flags) and the
      type effectiveness chart.

  * PokeAPI (https://pokeapi.co/api/v2)
      natures (Essentials keeps these in Ruby source, not in PBS), the exact
      per-level experience tables for each growth rate, and an independent
      copy of the type chart which we use to cross-validate the PBS one.

Output lands in ../data/*.json and is committed alongside the project so the
game runs completely offline.

    python3 tools/bake_data.py            # fetch + bake
    python3 tools/bake_data.py --offline  # bake from tools/.cache only
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA = os.path.join(ROOT, "data")
CACHE = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".cache")

PBS_BASE = "https://raw.githubusercontent.com/Maruno17/pokemon-essentials/master/PBS"
POKEAPI = "https://pokeapi.co/api/v2"
SPRITES_BASE = "https://raw.githubusercontent.com/PokeAPI/sprites/master/sprites/pokemon"
SPRITE_DIR = os.path.join(ROOT, "assets", "sprites", "pokemon")

PBS_FILES = ["pokemon", "moves", "types", "abilities"]

# Essentials writes BaseStats/EVs in this order.
ESS_STAT_ORDER = ["hp", "atk", "def", "spe", "spa", "spd"]
ESS_STAT_KEY = {
    "HP": "hp",
    "ATTACK": "atk",
    "DEFENSE": "def",
    "SPEED": "spe",
    "SPECIAL_ATTACK": "spa",
    "SPECIAL_DEFENSE": "spd",
}

# Essentials growth rate name -> PokeAPI growth-rate resource name.
GROWTH_MAP = {
    "Fast": "fast",
    "Medium": "medium",
    "Slow": "slow",
    "Parabolic": "medium-slow",
    "Erratic": "erratic",
    "Fluctuating": "fluctuating",
}

GENDER_RATIO = {
    "AlwaysMale": 0.0,
    "FemaleOneEighth": 0.125,
    "Female25Percent": 0.25,
    "Female50Percent": 0.5,
    "Female75Percent": 0.75,
    "FemaleSevenEighths": 0.875,
    "AlwaysFemale": 1.0,
    "Genderless": -1.0,
}


# --------------------------------------------------------------------------
# fetching
# --------------------------------------------------------------------------

def fetch(url: str, cache_name: str, offline: bool = False) -> str:
    os.makedirs(CACHE, exist_ok=True)
    path = os.path.join(CACHE, cache_name)
    if os.path.exists(path):
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read()
    if offline:
        raise SystemExit("offline mode but %s is not cached" % cache_name)
    for attempt in range(4):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "death-game-baker/1.0"})
            with urllib.request.urlopen(req, timeout=60) as resp:
                text = resp.read().decode("utf-8")
            break
        except (urllib.error.URLError, TimeoutError) as exc:
            if attempt == 3:
                raise SystemExit("failed to fetch %s: %s" % (url, exc))
            time.sleep(1.5 * (attempt + 1))
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)
    return text


def fetch_json(url: str, cache_name: str, offline: bool = False):
    return json.loads(fetch(url, cache_name, offline))


# --------------------------------------------------------------------------
# PBS parsing
# --------------------------------------------------------------------------

def parse_pbs(text: str):
    """Yield (section_id, {key: value}) for an Essentials PBS file."""
    text = text.lstrip("﻿")
    section = None
    fields: dict[str, str] = {}
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("[") and line.endswith("]"):
            if section is not None:
                yield section, fields
            section = line[1:-1].strip()
            fields = {}
            continue
        if "=" not in line or section is None:
            continue
        key, _, value = line.partition("=")
        fields[key.strip()] = value.strip()
    if section is not None:
        yield section, fields


def csv(value: str) -> list[str]:
    if not value:
        return []
    return [p.strip() for p in value.split(",") if p.strip()]


# --------------------------------------------------------------------------
# builders
# --------------------------------------------------------------------------

def build_types(text: str) -> dict:
    """Build an attacker -> defender multiplier chart from defender-side PBS data."""
    defs = {}
    order = []
    for tid, f in parse_pbs(text):
        defs[tid] = {
            "id": tid,
            "name": f.get("Name", tid.title()),
            "special": f.get("IsSpecialType", "").lower() in ("true", "yes"),
            "pseudo": f.get("IsPseudoType", "").lower() in ("true", "yes"),
            "weak_to": csv(f.get("Weaknesses", "")),
            "resists": csv(f.get("Resistances", "")),
            "immune_to": csv(f.get("Immunities", "")),
        }
        order.append(tid)

    real = [t for t in order if not defs[t]["pseudo"]]
    chart = {atk: {dfn: 1.0 for dfn in real} for atk in real}
    for dfn in real:
        d = defs[dfn]
        for atk in d["weak_to"]:
            if atk in chart:
                chart[atk][dfn] = 2.0
        for atk in d["resists"]:
            if atk in chart:
                chart[atk][dfn] = 0.5
        for atk in d["immune_to"]:
            if atk in chart:
                chart[atk][dfn] = 0.0
    return {"order": real, "types": {t: defs[t] for t in real}, "chart": chart}


def validate_chart(chart: dict, order: list[str], offline: bool) -> int:
    """Cross-check the PBS chart against PokeAPI. Returns the mismatch count."""
    mismatches = 0
    for atk in order:
        slug = atk.lower()
        try:
            payload = fetch_json("%s/type/%s" % (POKEAPI, slug), "api_type_%s.json" % slug, offline)
        except SystemExit:
            print("  ! PokeAPI has no type '%s' (Essentials-only type), skipped" % atk)
            continue
        rel = payload["damage_relations"]
        expect = {d: 1.0 for d in order}
        for entry in rel["double_damage_to"]:
            key = entry["name"].upper()
            if key in expect:
                expect[key] = 2.0
        for entry in rel["half_damage_to"]:
            key = entry["name"].upper()
            if key in expect:
                expect[key] = 0.5
        for entry in rel["no_damage_to"]:
            key = entry["name"].upper()
            if key in expect:
                expect[key] = 0.0
        for dfn in order:
            if abs(chart[atk][dfn] - expect[dfn]) > 1e-6:
                mismatches += 1
                print("  ! %s->%s PBS=%s PokeAPI=%s" % (atk, dfn, chart[atk][dfn], expect[dfn]))
    return mismatches


def build_moves(text: str) -> dict:
    out = {}
    for mid, f in parse_pbs(text):
        out[mid] = {
            "id": mid,
            "name": f.get("Name", mid.title()),
            "type": f.get("Type", "NORMAL"),
            "category": f.get("Category", "Status"),
            "power": int(f.get("Power", "0") or 0),
            "accuracy": int(f.get("Accuracy", "0") or 0),
            "pp": int(f.get("TotalPP", "5") or 5),
            "priority": int(f.get("Priority", "0") or 0),
            "target": f.get("Target", "NearOther"),
            "func": f.get("FunctionCode", "None"),
            "effect_chance": int(f.get("EffectChance", "0") or 0),
            "flags": csv(f.get("Flags", "")),
            "desc": f.get("Description", ""),
        }
    return out


def build_abilities(text: str) -> dict:
    out = {}
    for aid, f in parse_pbs(text):
        out[aid] = {
            "id": aid,
            "name": f.get("Name", aid.title()),
            "desc": f.get("Description", ""),
        }
    return out


def build_species(text: str, move_ids: set[str]) -> dict:
    out = {}
    dex = 0
    for sid, f in parse_pbs(text):
        if "," in sid:  # alternate form, skipped
            continue
        dex += 1

        stats_raw = [int(v) for v in csv(f.get("BaseStats", "0,0,0,0,0,0"))]
        stats_raw += [1] * (6 - len(stats_raw))
        base = {ESS_STAT_ORDER[i]: stats_raw[i] for i in range(6)}

        ev_tokens = csv(f.get("EVs", ""))
        evs = {}
        for i in range(0, len(ev_tokens) - 1, 2):
            key = ESS_STAT_KEY.get(ev_tokens[i])
            if key:
                evs[key] = int(ev_tokens[i + 1])

        learn_tokens = csv(f.get("Moves", ""))
        learnset = []
        for i in range(0, len(learn_tokens) - 1, 2):
            try:
                lvl = int(learn_tokens[i])
            except ValueError:
                continue
            mv = learn_tokens[i + 1]
            if mv in move_ids:
                learnset.append([lvl, mv])
        learnset.sort(key=lambda e: e[0])

        evo_tokens = csv(f.get("Evolutions", f.get("Evolution", "")))
        evolutions = []
        for i in range(0, len(evo_tokens) - 2, 3):
            evolutions.append([evo_tokens[i], evo_tokens[i + 1], evo_tokens[i + 2]])

        out[sid] = {
            "id": sid,
            "dex": dex,
            "name": f.get("Name", sid.title()),
            "types": csv(f.get("Types", "NORMAL")),
            "base": base,
            "bst": sum(base.values()),
            "evs": evs,
            "growth": GROWTH_MAP.get(f.get("GrowthRate", "Medium"), "medium"),
            "base_exp": int(f.get("BaseExp", "60") or 60),
            "catch_rate": int(f.get("CatchRate", "45") or 45),
            "gender": GENDER_RATIO.get(f.get("GenderRatio", "Female50Percent"), 0.5),
            "abilities": csv(f.get("Abilities", "")),
            "hidden_abilities": csv(f.get("HiddenAbilities", "")),
            "learnset": learnset,
            "evolutions": evolutions,
            "color": f.get("Color", "Gray"),
            "shape": f.get("Shape", "Head"),
            "height": float(f.get("Height", "1.0") or 1.0),
            "weight": float(f.get("Weight", "10.0") or 10.0),
            "gen": int(f.get("Generation", "1") or 1),
            "category": f.get("Category", ""),
        }
    return out


def build_natures(offline: bool) -> dict:
    index = fetch_json("%s/nature?limit=100" % POKEAPI, "api_nature_index.json", offline)
    stat_key = {
        "attack": "atk",
        "defense": "def",
        "speed": "spe",
        "special-attack": "spa",
        "special-defense": "spd",
    }
    out = {}
    for entry in index["results"]:
        slug = entry["name"]
        payload = fetch_json(entry["url"], "api_nature_%s.json" % slug, offline)
        up = payload.get("increased_stat")
        down = payload.get("decreased_stat")
        out[slug.upper()] = {
            "id": slug.upper(),
            "name": slug.title(),
            "up": stat_key.get(up["name"]) if up else None,
            "down": stat_key.get(down["name"]) if down else None,
        }
    return out


# Our internal curve name -> PokeAPI growth-rate resource slug. PokeAPI calls
# erratic/fluctuating by their shape instead of their name.
GROWTH_SLUG = {
    "slow": "slow",
    "medium": "medium",
    "fast": "fast",
    "medium-slow": "medium-slow",
    "erratic": "slow-then-very-fast",
    "fluctuating": "fast-then-very-slow",
}


def build_growth(offline: bool) -> dict:
    out = {}
    for name, slug in GROWTH_SLUG.items():
        payload = fetch_json("%s/growth-rate/%s" % (POKEAPI, slug), "api_growth_%s.json" % slug, offline)
        table = [0] * 101
        for row in payload["levels"]:
            lvl = row["level"]
            if 1 <= lvl <= 100:
                table[lvl] = row["experience"]
        out[name] = table
    return out


# --------------------------------------------------------------------------

def fetch_sprites(species: dict, offline: bool = False) -> dict:
    """Pull front-facing sprites from the PokeAPI sprites repository.

    These are the little 96x96 PNGs the games' own data set ships, which is
    exactly what a 2.5D billboard wants. They are tiny - the whole national dex
    is well under a megabyte - so the entire set is committed and the game never
    needs the network. Species whose sprite is missing fall back to the
    procedural creature generator at runtime.
    """
    os.makedirs(SPRITE_DIR, exist_ok=True)
    got, skipped, failed = 0, 0, []
    for sid, entry in sorted(species.items(), key=lambda kv: kv[1]["dex"]):
        dex = int(entry["dex"])
        path = os.path.join(SPRITE_DIR, "%d.png" % dex)
        if os.path.exists(path) and os.path.getsize(path) > 0:
            skipped += 1
            continue
        if offline:
            failed.append(sid)
            continue
        url = "%s/%d.png" % (SPRITES_BASE, dex)
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "death-game-baker/1.0"})
            with urllib.request.urlopen(req, timeout=30) as resp:
                data = resp.read()
            if not data:
                raise ValueError("empty")
            with open(path, "wb") as fh:
                fh.write(data)
            got += 1
        except Exception as exc:  # noqa: BLE001 - any failure just means fallback art
            failed.append("%s(%d): %s" % (sid, dex, exc))
        if (got + skipped) % 100 == 0:
            print("    %d/%d ..." % (got + skipped, len(species)))
    total = sum(1 for f in os.listdir(SPRITE_DIR) if f.endswith(".png"))
    return {"downloaded": got, "already_present": skipped,
            "failed": len(failed), "on_disk": total,
            "examples_failed": failed[:5]}


def write_json(name: str, payload) -> None:
    os.makedirs(DATA, exist_ok=True)
    path = os.path.join(DATA, name)
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(payload, fh, separators=(",", ":"), sort_keys=True)
    print("  wrote %-16s %8.1f KB" % (name, os.path.getsize(path) / 1024.0))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--offline", action="store_true", help="use tools/.cache only")
    ap.add_argument("--skip-validate", action="store_true", help="skip PokeAPI type cross-check")
    ap.add_argument("--skip-sprites", action="store_true", help="do not fetch sprite art")
    args = ap.parse_args()

    print("fetching Pokemon Essentials PBS ...")
    pbs = {}
    for name in PBS_FILES:
        pbs[name] = fetch("%s/%s.txt" % (PBS_BASE, name), "pbs_%s.txt" % name, args.offline)

    print("building type chart ...")
    types = build_types(pbs["types"])
    print("  %d battle types" % len(types["order"]))

    if not args.skip_validate:
        print("cross-validating type chart against PokeAPI ...")
        bad = validate_chart(types["chart"], types["order"], args.offline)
        print("  %d mismatches" % bad)

    print("building moves ...")
    moves = build_moves(pbs["moves"])
    print("  %d moves, %d distinct function codes"
          % (len(moves), len({m["func"] for m in moves.values()})))

    print("building abilities ...")
    abilities = build_abilities(pbs["abilities"])
    print("  %d abilities" % len(abilities))

    print("building species ...")
    species = build_species(pbs["pokemon"], set(moves.keys()))
    print("  %d species, BST range %d..%d"
          % (len(species),
             min(s["bst"] for s in species.values()),
             max(s["bst"] for s in species.values())))

    print("fetching natures from PokeAPI ...")
    natures = build_natures(args.offline)
    print("  %d natures" % len(natures))

    print("fetching growth rate tables from PokeAPI ...")
    growth = build_growth(args.offline)
    print("  %d curves" % len(growth))

    # Integrity pass: every learnset move and ability must resolve.
    missing_ab = set()
    for s in species.values():
        for a in s["abilities"] + s["hidden_abilities"]:
            if a not in abilities:
                missing_ab.add(a)
        if not s["learnset"]:
            s["learnset"] = [[1, "TACKLE" if "TACKLE" in moves else sorted(moves)[0]]]
    if missing_ab:
        print("  ! %d unknown abilities referenced: %s" % (len(missing_ab), sorted(missing_ab)[:6]))

    sprites = {"skipped": True}
    if not args.skip_sprites:
        print("fetching sprites from the PokeAPI sprites repository ...")
        sprites = fetch_sprites(species, args.offline)
        print("  %s" % sprites)

    print("writing data/ ...")
    write_json("types.json", types)
    write_json("moves.json", moves)
    write_json("abilities.json", abilities)
    write_json("species.json", species)
    write_json("natures.json", natures)
    write_json("growth.json", growth)
    write_json("manifest.json", {
        "generated_by": "tools/bake_data.py",
        "sources": {
            "essentials": PBS_BASE,
            "pokeapi": POKEAPI,
        },
        "sprites": sprites,
        "counts": {
            "species": len(species),
            "moves": len(moves),
            "abilities": len(abilities),
            "types": len(types["order"]),
            "natures": len(natures),
        },
    })
    print("done.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
