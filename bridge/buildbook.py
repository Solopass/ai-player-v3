"""
bridge/buildbook.py: Deterministic Build Book State Machine behind ai-buildbook.

Implements the Round 20 modular factory progression:
1. Bootstrap: burner phase (drills on coal, iron, copper, stone).
2. Power: steam power on shoreline (build_power).
3. Research bootstrap: automation, then electric-mining-drill.
4. Mining fields: electric iron field, then electric copper field.
5. Base frame: base site corridor, bus head, 2 bus segments.
6. Resource trunks: iron to bus in_fe, copper to bus in_cu.
7. Cells & Lab row: tap_outer, tap_inner, gear_red in L1, lab_row in L2, science busing.
8. Research logistics & green science.
9. Expansion loop.
"""

from __future__ import annotations

import os
from typing import Any, Callable, Iterator

from . import goals


def is_enabled(p: dict) -> bool:
    """Check if the Build Book state machine is active."""
    env = os.environ.get("AI_BUILDBOOK", "").strip().lower()
    if env in ("1", "true", "yes", "on"):
        return True
    return bool(p.get("buildbook_enabled"))


# ---------------------------------------------------------------------------
# Perception helpers
# ---------------------------------------------------------------------------

def _tech(p: dict, name: str) -> bool:
    res = p.get("research") or {}
    done = res.get("done") or {}
    if isinstance(done, dict):
        return bool(done.get(name))
    elif isinstance(done, list):
        return name in done
    return False


def _by_type(p: dict, typ: str) -> int:
    return int((p.get("factory") or {}).get("by_type", {}).get(typ, 0))


def _lab_count(p: dict) -> int:
    return _by_type(p, "lab")


def _inv(p: dict) -> dict[str, int]:
    inv = p.get("inventory") or {}
    if isinstance(inv, list):
        out = {}
        for item in inv:
            if isinstance(item, dict) and "name" in item:
                out[item["name"]] = out.get(item["name"], 0) + (item.get("count") or 0)
        return out
    if isinstance(inv, dict):
        if "main" in inv and isinstance(inv["main"], dict):
            return inv["main"]
        return inv
    return {}


def _fields(p: dict) -> list[dict]:
    return p.get("fields") or []


def _has_field(p: dict, resource: str) -> bool:
    for f in _fields(p):
        if (f.get("resource") == resource or f.get("name") == resource) and f.get("has_output"):
            return True
    return False


def _placed_stamps(p: dict) -> list[dict]:
    return p.get("placed_stamps") or []


def _has_stamp(p: dict, name: str, at_u: int | None = None) -> bool:
    for s in _placed_stamps(p):
        if s.get("name") == name:
            if at_u is None or s.get("at_u") == at_u:
                return True
    return False


def _check(p: dict, key: str) -> dict:
    return (p.get("checks") or {}).get(key) or {}


def _proven(p: dict, *keys: str) -> bool:
    """Every check has passed at least once. Latched in the mod, so finished steps stay finished."""
    return all(_check(p, k).get("ever_ok") for k in keys)


def _base_links(p: dict) -> list[str]:
    return p.get("base_links") or []


def _has_trunk(p: dict, to_port: str) -> bool:
    for link in _base_links(p):
        if "->" in link:
            _, right = link.split("->", 1)
            parts = right.rsplit(":", 1)
            if len(parts) == 2 and parts[1] == to_port:
                return True
    return False


def _has_feed(p: dict, from_bp: str, to_bp: str) -> bool:
    for link in _base_links(p):
        if "->" in link:
            left, right = link.split("->", 1)
            f_bp = left.rsplit(":", 1)[0]
            t_bp = right.rsplit(":", 1)[0]
            if f_bp == from_bp and t_bp == to_bp:
                return True
    return False


# ---------------------------------------------------------------------------
# Step definitions
# ---------------------------------------------------------------------------

BUS_BUFFER_U = 38   # first tile past bus_segment@24
PROOF = {  # what must have passed in the mod's checks before a step counts as done
    "base_frame": ["power:bus", "stamp:bus_head@0", "stamp:tap_inner@4", "stamp:tap_outer@8",
                   "stamp:bus_segment@10", "stamp:bus_segment@24", f"stamp:bus_buffer@{BUS_BUFFER_U}"],
    "resource_trunks": ["trunk:in_fe", "trunk:in_cu"],
    "red_and_lab": ["stamp:gear_red@9", "stamp:red_feed@6", "stamp:lab_row@23", "cell:gear_red", "labs:lab_row"],
}
FIELD_FURNACES = 4  # 75 plates/min per field; without a count build_miner makes 1 drill, 1 furnace

BOOTSTRAP_WANT = [
    ("coal", 1, "chest"),
    ("iron-ore", 2, "furnace"),
    ("copper-ore", 1, "furnace"),
    ("stone", 1, "chest"),
]


def _step_bootstrap_done(p: dict) -> bool:
    if _step_power_done(p):
        return True  # never fall back to bootstrap once the grid is up; _keep_supply covers depletion
    cur = goals.current(p)
    if cur and cur[1].id != "bootstrap":
        return True
    miners = (p.get("factory") or {}).get("miners_by_resource") or {}
    for res, want, _ in BOOTSTRAP_WANT:
        if miners.get(res, 0) < want:
            return False
    return True


def _goto_ore(p: dict, resource: str, limit: int | None = None) -> Iterator[tuple[dict, str, bool]]:
    """Walk to a patch first when it is beyond build_miner/gather reach (they search ~64/40 tiles
    around the character and fail with "goto it first" otherwise)."""
    from . import planner  # lazy: planner imports this module
    yield from planner._goto_far(p, planner._landmark(p, resource), resource,
                                 planner.FAR if limit is None else limit)


def _step_bootstrap_moves(p: dict) -> Iterator[tuple[dict, str, bool]]:
    inv = _inv(p)
    factory = p.get("factory") or {}
    miners = factory.get("miners_by_resource") or {}

    for resource, want, output in BOOTSTRAP_WANT:
        if miners.get(resource, 0) >= want:
            continue
        if inv.get("burner-mining-drill", 0) == 0:
            if inv.get("iron-plate", 0) < 9:
                yield {"skill": "tend"}, "collect plates for crafting drills", True
            yield ({"skill": "craft_for", "item": "burner-mining-drill", "count": 1},
                   f"craft burner drill for {resource}", True)
        if inv.get("stone", 0) < 5 and output == "furnace":
            from . import planner
            yield from _goto_ore(p, "stone", planner.GATHER_NEAR)
            yield {"skill": "gather", "item": "stone", "count": 20}, "stone for furnace", True
        yield from _goto_ore(p, resource)
        yield ({"skill": "build_miner", "resource": resource, "output": output},
               f"place burner drill on {resource}", True)
    yield {"skill": "tend"}, "keep drills and furnaces fed", True


def _step_power_done(p: dict) -> bool:
    power = p.get("power") or {}
    return bool(power.get("has_grid") and _by_type(p, "boiler") >= 1 and _by_type(p, "steam-engine") >= 2)


def _step_power_moves(p: dict) -> Iterator[tuple[dict, str, bool]]:
    water_lm = (p.get("landmarks") or {}).get("water")
    if water_lm and water_lm.get("distance", 0) > 35:
        yield ({"skill": "goto", "position": {"x": water_lm["x"], "y": water_lm["y"]}},
               f"water is {water_lm['distance']} tiles away", True)
    yield {"skill": "build_power"}, "build steam power on shoreline", True


def _step_research_bootstrap_done(p: dict) -> bool:
    return _tech(p, "automation") and _tech(p, "electric-mining-drill") and _tech(p, "logistics")  # taps need splitters and undergrounds


def _step_research_bootstrap_moves(p: dict) -> Iterator[tuple[dict, str, bool]]:
    yield from _keep_supply(p)
    inv = _inv(p)
    research = p.get("research") or {}

    if _lab_count(p) == 0:
        if inv.get("lab", 0) > 0 and (p.get("home") or {}).get("position"):
            home = p["home"]["position"]
            yield ({"action": "place", "item": "lab", "position": {"x": home["x"] + 4, "y": home["y"] + 4}},
                   "place lab near home", True)
        else:
            yield {"skill": "craft_for", "item": "lab", "count": 1}, "craft a lab for research", True

    # 2.x trigger techs (e.g. automation-science-pack: hand-craft 1 NEW lab) are unlocked by doing
    # something, not by research; until that is done, packs are locked and research can't queue.
    triggers = [t for t in research.get("triggers") or [] if isinstance(t, dict) and t.get("target")]
    for t in triggers:
        target, n = t["target"], int(t.get("count") or 1)
        if t.get("type") == "craft-item" and not str(target).endswith(("-plate", "-brick")):
            yield ({"skill": "craft_for", "item": target, "count": inv.get(target, 0) + n},
                   f"crafting {n} new {target} unlocks {t.get('tech')}", True)
        elif t.get("type") == "mine-entity":
            yield ({"skill": "gather", "item": str(target).split("/")[0], "count": n},
                   f"mining {target} unlocks {t.get('tech')}", True)
    if triggers:
        yield {"skill": "tend"}, "collect plates while a trigger tech is pending", True
        return

    if not _tech(p, "automation"):
        if research.get("current") != "automation":
            yield {"skill": "research", "tech": "automation"}, "research automation", True
    elif not _tech(p, "electric-mining-drill"):
        if research.get("current") != "electric-mining-drill":
            yield {"skill": "research", "tech": "electric-mining-drill"}, "research electric-mining-drill", True
    elif not _tech(p, "logistics"):
        if research.get("current") != "logistics":
            yield {"skill": "research", "tech": "logistics"}, "research logistics for bus taps", True

    if inv.get("automation-science-pack", 0) < 10:
        yield ({"skill": "craft_for", "item": "automation-science-pack", "count": 10},
               "craft red science packs for research", True)
    yield {"skill": "tend"}, "feed science packs to labs", True


def _step_fields_done(p: dict) -> bool:
    return _has_field(p, "iron-ore") and _has_field(p, "copper-ore")


def _keep_supply(p: dict) -> Iterator[tuple[dict, str, bool]]:
    """Burner drills run dry before the electric fields exist; without copper there are no poles
    or cable, so the fields can never be built (soak f882d68: copper 0/min from minute 16)."""
    inv = _inv(p)
    miners = (p.get("factory") or {}).get("miners_by_resource") or {}
    if inv.get("coal", 0) < 5 and miners.get("coal", 0) < 1:
        yield from _goto_ore(p, "coal")
        yield {"skill": "build_miner", "resource": "coal", "output": "chest"}, "coal for burners", True
    if not _has_field(p, "copper-ore") and inv.get("copper-plate", 0) < 20 and miners.get("copper-ore", 0) < 3:
        yield from _goto_ore(p, "copper-ore")
        yield ({"skill": "build_miner", "resource": "copper-ore", "output": "furnace"},
               "copper is short: another burner copper drill", True)


COAL_DRILLS = 3      # 90 coal/min electric, for the boiler and the field furnaces
COAL_MIN = 10        # below this, hand-mine: with the grid dead, electric drills can't help
REFUEL_TICKS = 1800  # tend once per this period; only tend moves coal to boilers and furnaces
REFUEL_WINDOW = 400  # longer than one turn, so a turn always lands inside it


def _keep_coal(p: dict) -> Iterator[tuple[dict, str, bool]]:
    """One burner drill can't run the base, and once the coal is gone the grid dies and nothing
    recovers (soak bb-stump: OUT OF COAL on every tend from minute 21)."""
    from . import planner
    inv = _inv(p)
    miners = (p.get("factory") or {}).get("miners_by_resource") or {}
    if inv.get("coal", 0) < COAL_MIN:
        yield from _goto_ore(p, "coal", planner.GATHER_NEAR)
        yield {"skill": "gather", "item": "coal", "count": 50}, "out of coal: mine some by hand", True
    tick = int(p.get("tick") or 0)
    if tick and tick % REFUEL_TICKS < REFUEL_WINDOW:
        yield {"skill": "tend"}, "refuel boilers and furnaces", True
    if miners.get("coal", 0) < COAL_DRILLS:
        yield from _goto_ore(p, "coal")
        yield {"skill": "build_miner", "resource": "coal", "output": "chest"}, "more coal drills", True


def _step_fields_moves(p: dict) -> Iterator[tuple[dict, str, bool]]:
    yield from _keep_supply(p)
    if not _has_field(p, "iron-ore"):
        yield from _goto_ore(p, "iron-ore")
        yield ({"skill": "build_miner", "resource": "iron-ore", "output": "field", "count": FIELD_FURNACES,
                "plate_belt": True},
               "build electric iron mining field with smelting", True)
    elif not _has_field(p, "copper-ore"):
        yield from _goto_ore(p, "copper-ore")
        yield ({"skill": "build_miner", "resource": "copper-ore", "output": "field", "count": FIELD_FURNACES,
                "plate_belt": True},
               "build electric copper mining field with smelting", True)


def _step_base_frame_done(p: dict) -> bool:
    return (
        p.get("base") is not None
        and _has_stamp(p, "bus_head", 0)
        and _has_stamp(p, "tap_inner", 4)
        and _has_stamp(p, "tap_outer", 8)
        and _has_stamp(p, "bus_segment", 10)
        and _has_stamp(p, "bus_segment", 24)
        and _has_stamp(p, "bus_buffer", BUS_BUFFER_U)
        and bool(p.get("base_powered"))
        and _proven(p, *PROOF["base_frame"])
    )


def _step_base_frame_moves(p: dict) -> Iterator[tuple[dict, str, bool]]:
    if not p.get("base"):
        yield {"skill": "build_base"}, "establish base frame site and bus corridor", True
        return
    if not _has_stamp(p, "bus_head", 0):
        yield ({"skill": "place_stamp", "stamp": "bus_head", "at_u": 0, "side": "left"},
               "place bus head stamp at u=0", True)
        return
    if not _has_stamp(p, "tap_inner", 4):
        yield ({"skill": "place_stamp", "stamp": "tap_inner", "at_u": 4, "side": "left"},
               "place tap_inner at u=4", True)
        return
    if not _has_stamp(p, "tap_outer", 8):
        yield ({"skill": "place_stamp", "stamp": "tap_outer", "at_u": 8, "side": "left"},
               "place tap_outer at u=8", True)
        return
    if not _has_stamp(p, "bus_segment", 10):
        yield ({"skill": "place_stamp", "stamp": "bus_segment", "at_u": 10, "side": "left"},
               "place bus segment 1 at u=10", True)
        return
    if not _has_stamp(p, "bus_segment", 24):
        yield ({"skill": "place_stamp", "stamp": "bus_segment", "at_u": 24, "side": "left"},
               "place bus segment 2 at u=24", True)
        return
    if not _has_stamp(p, "bus_buffer", BUS_BUFFER_U):
        yield ({"skill": "place_stamp", "stamp": "bus_buffer", "at_u": BUS_BUFFER_U, "side": "left"},
               "place plate buffer chests at the end of the bus", True)
        return
    if not p.get("base_powered"):
        inv = _inv(p)
        if inv.get("wood", 0) < 10 and inv.get("small-electric-pole", 0) < 10:
            yield {"skill": "gather", "item": "wood", "count": 20}, "wood for the poles to the bus", True
        yield ({"skill": "connect_power", "to": p["base"]["origin"]},
               "wire the bus to the steam engines", True)
        return


def _step_trunks_done(p: dict) -> bool:
    return _has_trunk(p, "in_fe") and _has_trunk(p, "in_cu") and _proven(p, *PROOF["resource_trunks"])


def _step_trunks_moves(p: dict) -> Iterator[tuple[dict, str, bool]]:
    if not _has_trunk(p, "in_fe"):
        yield ({"skill": "connect_ports", "from_bp": "field:iron-ore", "from_port": "plate_output",
                "to_bp": "base", "to_port": "in_fe", "underground": True},
               "route iron trunk into bus head in_fe", True)
    elif not _has_trunk(p, "in_cu"):
        yield ({"skill": "connect_ports", "from_bp": "field:copper-ore", "from_port": "plate_output",
                "to_bp": "base", "to_port": "in_cu", "underground": True},
               "route copper trunk into bus head in_cu", True)


def _step_red_and_lab_done(p: dict) -> bool:
    return (
        _has_stamp(p, "gear_red", 9)
        and _has_stamp(p, "red_feed", 6)
        and _has_stamp(p, "lab_row", 23)
        and _has_feed(p, "gear_red", "lab_row")
        and _proven(p, *PROOF["red_and_lab"])
    )


def _collect_for(p: dict, item: str, want: int, iron: int, copper: int) -> Iterator[tuple[dict, str, bool]]:
    """Field plates go to the bus, so hand-crafting draws on the bus_buffer chests via tend.
    Skipped once the stamp's main item is made, so finished parts don't wait on more plates."""
    inv = _inv(p)
    if inv.get(item, 0) < want and (inv.get("iron-plate", 0) < iron or inv.get("copper-plate", 0) < copper):
        yield {"skill": "tend"}, f"collect plates from the bus buffer for {want}x {item}", True


def _step_red_and_lab_moves(p: dict) -> Iterator[tuple[dict, str, bool]]:
    # red_feed first: its belt behind gear_red's first tile keeps that tile straight. Without it
    # the tile is a curve, iron from the tap fills both lanes and jams the copper lane for good.
    if not _has_stamp(p, "red_feed", 6):
        yield ({"skill": "place_stamp", "stamp": "red_feed", "at_u": 6, "side": "left"},
               "place red_feed stamp at u=6", True)
        return
    if not _has_stamp(p, "gear_red", 9):
        yield from _collect_for(p, "assembling-machine-1", 6, 250, 60)
        yield ({"skill": "place_stamp", "stamp": "gear_red", "at_u": 9, "side": "left"},
               "place gear_red stamp in L1 at u=9", True)
        return
    if not _has_stamp(p, "lab_row", 23):
        yield from _collect_for(p, "lab", 6, 220, 100)
        yield ({"skill": "place_stamp", "stamp": "lab_row", "at_u": 23, "side": "left"},
               "place lab_row stamp in L2 at u=23", True)
        return
    if not _has_feed(p, "gear_red", "lab_row"):
        yield ({"skill": "connect_ports", "from_bp": "gear_red", "from_port": "out_science",
                "to_bp": "lab_row", "to_port": "in_science"},
               "connect science output to lab row", True)
        return


def _step_logistics_and_green_done(p: dict) -> bool:
    return _tech(p, "logistic-science-pack") and sum(_by_type(p, n) for n in ("assembling-machine-1", "assembling-machine-2", "assembling-machine-3")) >= 8


def _step_logistics_and_green_moves(p: dict) -> Iterator[tuple[dict, str, bool]]:
    research = p.get("research") or {}
    if not _tech(p, "logistics"):
        if research.get("current") != "logistics":
            yield {"skill": "research", "tech": "logistics"}, "research logistics", True
    elif not _tech(p, "logistic-science-pack"):
        if research.get("current") != "logistic-science-pack":
            yield {"skill": "research", "tech": "logistic-science-pack"}, "research logistic-science-pack", True
    else:
        yield {"skill": "build_green_cell"}, "build green science cell", True


def _step_expansion_moves(p: dict) -> Iterator[tuple[dict, str, bool]]:
    research = p.get("research") or {}
    if not research.get("current"):
        available = research.get("available")
        for tech in ["steel-processing", "military", "optics", "electronics", "fast-inserter"]:
            if not _tech(p, tech) and (available is None or tech in available):
                yield {"skill": "research", "tech": tech}, f"expansion research: {tech}", True
                break
    yield {"skill": "tend"}, "maintain factory expansion and bus throughput", True


# ---------------------------------------------------------------------------
# Ordered Build Book Sequence
# ---------------------------------------------------------------------------

STEPS: list[dict[str, Any]] = [
    {
        "id": "bootstrap",
        "prereqs": [],
        "done": _step_bootstrap_done,
        "moves": _step_bootstrap_moves,
    },
    {
        "id": "power",
        "prereqs": ["bootstrap"],
        "done": _step_power_done,
        "moves": _step_power_moves,
    },
    {
        "id": "research_bootstrap",
        "prereqs": ["power"],
        "done": _step_research_bootstrap_done,
        "moves": _step_research_bootstrap_moves,
    },
    {
        "id": "mining_fields",
        "prereqs": ["research_bootstrap"],
        "done": _step_fields_done,
        "moves": _step_fields_moves,
    },
    {
        "id": "base_frame",
        "prereqs": ["mining_fields"],
        "done": _step_base_frame_done,
        "moves": _step_base_frame_moves,
    },
    {
        "id": "resource_trunks",
        "prereqs": ["base_frame"],
        "done": _step_trunks_done,
        "moves": _step_trunks_moves,
    },
    {
        "id": "red_and_lab",
        "prereqs": ["resource_trunks"],
        "done": _step_red_and_lab_done,
        "moves": _step_red_and_lab_moves,
    },
    {
        "id": "logistics_and_green",
        "prereqs": ["red_and_lab"],
        "done": _step_logistics_and_green_done,
        "moves": _step_logistics_and_green_moves,
    },
    {
        "id": "expansion",
        "prereqs": ["logistics_and_green"],
        "done": lambda p: False,
        "moves": _step_expansion_moves,
    },
]


MAX_REPAIRS = 3


def _repairs(p: dict) -> Iterator[tuple[dict, str, bool]]:
    """Named fixes for what the checks say is broken. Faults with no fix stay visible in the checks."""
    for key, c in sorted((p.get("checks") or {}).items()):
        if c.get("ok") or c.get("fresh") or int(c.get("repairs") or 0) >= MAX_REPAIRS:
            continue
        why = str(c.get("why") or "")
        kind, _, what = key.partition(":")
        if kind == "trunk" and why.startswith(("gap", "no belt")):
            yield {"skill": "repair_link", "link": what}, f"{key}: {why}", True
        elif kind == "stamp" and why.startswith("missing"):
            stamp, _, at_u = what.partition("@")
            yield {"skill": "repair_stamp", "stamp": stamp, "at_u": int(at_u)}, f"{key}: {why}", True
        elif key == "power:bus" and p.get("base"):
            yield {"skill": "connect_power", "to": p["base"]["origin"]}, f"{key}: {why}", True


COAL_STEPS = {"mining_fields", "base_frame", "resource_trunks", "red_and_lab", "logistics_and_green", "expansion"}


def candidates(p: dict, blocked=frozenset()) -> Iterator[tuple[dict, str, bool]]:
    """Yield candidates from the first not-done step whose prerequisites are done."""
    done_ids: set[str] = set()

    for step in STEPS:
        sid = step["id"]
        is_done = step["done"](p)
        if is_done:
            done_ids.add(sid)
            continue

        # Check prerequisites
        prereqs_met = all(pr in done_ids for pr in step["prereqs"])
        if not prereqs_met:
            continue

        # Yield moves for this active step
        if sid in COAL_STEPS:
            yield from _keep_coal(p)
            if int((p.get("ghosts") or {}).get("count") or 0) > 0:
                yield {"skill": "build_ghosts"}, "finish the belts already laid out", True
            yield from _repairs(p)
        yield from step["moves"](p)
        if sid in COAL_STEPS:
            yield {"skill": "tend"}, "keep the base running while the checks prove this step", True
        return


def status(p: dict) -> tuple[str | None, list[str]]:
    """The active step and what is holding it up, for reports."""
    done: set[str] = set()
    for step in STEPS:
        if step["done"](p):
            done.add(step["id"])
        elif all(pr in done for pr in step["prereqs"]):
            faults = []
            for key in PROOF.get(step["id"], []):
                c = _check(p, key)
                if not c:
                    faults.append(f"{key}: not checked yet")
                elif not c.get("ever_ok"):
                    faults.append(f"{key}: {c.get('why')}")
            return step["id"], faults
    return None, []
