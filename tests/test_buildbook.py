import os
from bridge import buildbook, planner


ALL_PROVEN = {k: {"ok": True, "ever_ok": True} for k in (
    "power:bus", "stamp:bus_head@0", "stamp:tap_inner@4", "stamp:tap_outer@8", "stamp:bus_segment@10",
    "stamp:bus_segment@24", "stamp:bus_buffer@38", "trunk:in_fe", "trunk:in_cu", "stamp:gear_red@9",
    "stamp:red_feed@6", "stamp:lab_row@23", "cell:gear_red", "labs:lab_row")}


def test_buildbook_toggle():
    p_off = {"buildbook_enabled": False}
    assert not buildbook.is_enabled(p_off)

    p_on = {"buildbook_enabled": True}
    assert buildbook.is_enabled(p_on)

    os.environ["AI_BUILDBOOK"] = "1"
    try:
        assert buildbook.is_enabled(p_off)
    finally:
        del os.environ["AI_BUILDBOOK"]


def test_buildbook_bootstrap_moves():
    # Support dict format
    p = {
        "buildbook_enabled": True,
        "factory": {"miners_by_resource": {}},
        "inventory": {"main": {"iron-plate": 20, "stone": 10}},
    }
    moves = list(buildbook.candidates(p))
    assert len(moves) > 0
    # First missing is coal burner drill
    assert moves[0][0]["skill"] == "craft_for"
    assert moves[0][0]["item"] == "burner-mining-drill"

    # Support live perception list format
    p_list = {
        "buildbook_enabled": True,
        "factory": {"miners_by_resource": {}},
        "inventory": [{"name": "iron-plate", "count": 20}, {"name": "stone", "count": 10}],
    }
    moves_list = list(buildbook.candidates(p_list))
    assert len(moves_list) > 0
    assert moves_list[0][0]["skill"] == "craft_for"
    assert moves_list[0][0]["item"] == "burner-mining-drill"


def test_buildbook_power_step():
    p = {
        "buildbook_enabled": True,
        "factory": {
            "miners_by_resource": {"coal": 1, "iron-ore": 2, "copper-ore": 1, "stone": 1},
            "by_type": {},
        },
        "power": {"has_grid": False},
        "landmarks": {"water": {"x": 10, "y": 10, "distance": 15}},
    }
    moves = list(buildbook.candidates(p))
    assert len(moves) == 1
    assert moves[0][0]["skill"] == "build_power"


def test_buildbook_research_bootstrap_step():
    p = {
        "buildbook_enabled": True,
        "factory": {
            "miners_by_resource": {"coal": 1, "iron-ore": 2, "copper-ore": 1, "stone": 1},
            "by_type": {"boiler": 1, "steam-engine": 2, "lab": 1},
        },
        "power": {"has_grid": True},
        "research": {"done": {}, "current": None},
        "inventory": {"main": {"automation-science-pack": 20}},
    }
    moves = list(buildbook.candidates(p))
    assert any(m[0].get("skill") == "research" and m[0].get("tech") == "automation" for m in moves)


def test_buildbook_fields_step():
    p = {
        "buildbook_enabled": True,
        "factory": {
            "miners_by_resource": {"coal": 3, "iron-ore": 2, "copper-ore": 1, "stone": 1},
            "by_type": {"boiler": 1, "steam-engine": 2, "lab": 1},
        },
        "power": {"has_grid": True},
        "research": {"done": {"automation": True, "electric-mining-drill": True, "logistics": True}},
        "fields": [],
        "inventory": {"main": {"copper-plate": 50, "coal": 50}},  # supplied: no _keep_supply moves
    }
    moves = list(buildbook.candidates(p))
    assert [m[0]["skill"] for m in moves] == ["build_miner", "tend"]
    assert moves[0][0]["skill"] == "build_miner"
    assert moves[0][0]["resource"] == "iron-ore"
    assert moves[0][0]["output"] == "field"
    assert moves[0][0]["plate_belt"] is True

    p["fields"].append({"resource": "iron-ore", "has_output": True})
    moves = list(buildbook.candidates(p))
    assert [m[0]["skill"] for m in moves] == ["build_miner", "tend"]
    assert moves[0][0]["skill"] == "build_miner"
    assert moves[0][0]["resource"] == "copper-ore"
    assert moves[0][0]["output"] == "field"
    assert moves[0][0]["plate_belt"] is True


def test_buildbook_base_frame_steps():
    # 1. Base site needed
    p = {
        "buildbook_enabled": True,
        "inventory": {"coal": 50},
        "factory": {
            "miners_by_resource": {"coal": 3, "stone": 1, "iron-ore": 4, "copper-ore": 3},
            "by_type": {"boiler": 1, "steam-engine": 2, "lab": 1},
        },
        "power": {"has_grid": True},
        "research": {"done": {"automation": True, "electric-mining-drill": True, "logistics": True}},
        "fields": [{"resource": "iron-ore", "has_output": True}, {"resource": "copper-ore", "has_output": True}],
        "base": None,
        "placed_stamps": [],
    }
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "build_base"

    # 2. Base established -> bus_head stamp needed
    p["base"] = {"origin": {"x": 0, "y": 0}, "dir": "east", "length": 60, "slots": {}}
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "place_stamp"
    assert moves[0][0]["stamp"] == "bus_head"
    assert moves[0][0]["at_u"] == 0

    # 3. bus_head placed -> tap_inner at u=4
    p["placed_stamps"].append({"name": "bus_head", "at_u": 0})
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "place_stamp"
    assert moves[0][0]["stamp"] == "tap_inner"
    assert moves[0][0]["at_u"] == 4

    # 4. tap_inner placed -> tap_outer at u=8
    p["placed_stamps"].append({"name": "tap_inner", "at_u": 4})
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "place_stamp"
    assert moves[0][0]["stamp"] == "tap_outer"
    assert moves[0][0]["at_u"] == 8

    # 5. tap_outer placed -> bus_segment 1 at u=10
    p["placed_stamps"].append({"name": "tap_outer", "at_u": 8})
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "place_stamp"
    assert moves[0][0]["stamp"] == "bus_segment"
    assert moves[0][0]["at_u"] == 10

    # 6. bus_segment 1 placed -> bus_segment 2 at u=24
    p["placed_stamps"].append({"name": "bus_segment", "at_u": 10})
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "place_stamp"
    assert moves[0][0]["stamp"] == "bus_segment"
    assert moves[0][0]["at_u"] == 24


def test_buildbook_trunks_step():
    p = {
        "buildbook_enabled": True,
        "inventory": {"coal": 50},
        "factory": {
            "miners_by_resource": {"coal": 3, "stone": 1, "iron-ore": 4, "copper-ore": 3},
            "by_type": {"boiler": 1, "steam-engine": 2, "lab": 1},
        },
        "power": {"has_grid": True},
        "research": {"done": {"automation": True, "electric-mining-drill": True, "logistics": True}},
        "fields": [{"resource": "iron-ore", "has_output": True}, {"resource": "copper-ore", "has_output": True}],
        "base": {"origin": {"x": 0, "y": 0}, "dir": "east", "length": 60, "slots": {}},
        "base_powered": True,
        "checks": ALL_PROVEN,
        "placed_stamps": [
            {"name": "bus_head", "at_u": 0},
            {"name": "tap_inner", "at_u": 4},
            {"name": "tap_outer", "at_u": 8},
            {"name": "bus_segment", "at_u": 10},
            {"name": "bus_segment", "at_u": 24},
            {"name": "bus_buffer", "at_u": 38},
        ],
        "base_links": [],
    }
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "connect_ports"
    assert moves[0][0]["from_bp"] == "field:iron-ore"
    assert moves[0][0]["from_port"] == "plate_output"
    assert moves[0][0]["to_port"] == "in_fe"

    p["base_links"].append("field:iron-ore:plate_output->base:in_fe")
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "connect_ports"
    assert moves[0][0]["from_bp"] == "field:copper-ore"
    assert moves[0][0]["from_port"] == "plate_output"
    assert moves[0][0]["to_port"] == "in_cu"


def test_buildbook_red_and_lab_step():
    p = {
        "buildbook_enabled": True,
        "inventory": {"iron-plate": 500, "copper-plate": 200, "coal": 50},
        "factory": {
            "miners_by_resource": {"coal": 3, "stone": 1, "iron-ore": 4, "copper-ore": 3},
            "by_type": {"boiler": 1, "steam-engine": 2, "lab": 1},
        },
        "power": {"has_grid": True},
        "research": {"done": {"automation": True, "electric-mining-drill": True, "logistics": True}},
        "fields": [{"resource": "iron-ore", "has_output": True}, {"resource": "copper-ore", "has_output": True}],
        "base": {"origin": {"x": 0, "y": 0}, "dir": "east", "length": 60, "slots": {}},
        "base_powered": True,
        "checks": ALL_PROVEN,
        "placed_stamps": [
            {"name": "bus_head", "at_u": 0},
            {"name": "tap_inner", "at_u": 4},
            {"name": "tap_outer", "at_u": 8},
            {"name": "bus_segment", "at_u": 10},
            {"name": "bus_segment", "at_u": 24},
            {"name": "bus_buffer", "at_u": 38},
        ],
        "base_links": [
            "field:iron-ore:plate_output->base:in_fe",
            "field:copper-ore:plate_output->base:in_cu",
        ],
    }
    # 1. red_feed at u=6 comes first, so iron can't fill both lanes of gear_red's feed
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "place_stamp"
    assert moves[0][0]["stamp"] == "red_feed"
    assert moves[0][0]["at_u"] == 6

    # 2. gear_red at u=9
    p["placed_stamps"].append({"name": "red_feed", "at_u": 6})
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "place_stamp"
    assert moves[0][0]["stamp"] == "gear_red"
    assert moves[0][0]["at_u"] == 9

    # 3. lab_row at u=23
    p["placed_stamps"].append({"name": "gear_red", "at_u": 9})
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "place_stamp"
    assert moves[0][0]["stamp"] == "lab_row"
    assert moves[0][0]["at_u"] == 23

    # 4. connect science out to lab row
    p["placed_stamps"].append({"name": "lab_row", "at_u": 23})
    moves = list(buildbook.candidates(p))
    assert moves[0][0]["skill"] == "connect_ports"
    assert moves[0][0]["from_bp"] == "gear_red"
    assert moves[0][0]["to_bp"] == "lab_row"

    # 5. done once science feed is recorded
    p["base_links"].append("gear_red:out_science->lab_row:in_science")
    assert buildbook._step_red_and_lab_done(p) is True


def test_planner_candidates_delegates_to_buildbook():
    p = {
        "buildbook_enabled": True,
        "factory": {
            "miners_by_resource": {"coal": 1, "iron-ore": 2, "copper-ore": 1, "stone": 1},
            "by_type": {},
        },
        "power": {"has_grid": False},
        "landmarks": {"water": {"x": 10, "y": 10, "distance": 15}},
    }
    moves = list(planner._candidates(p))
    assert len(moves) == 1
    assert moves[0][0]["skill"] == "build_power"


def test_bootstrap_walks_to_far_ore_before_placing_drill():
    from bridge import buildbook
    p = {
        "buildbook_enabled": True,
        "inventory": {"main": {"burner-mining-drill": 2, "stone": 20}},
        "factory": {"miners_by_resource": {"coal": 1}},
        "landmarks": {"resources": [{"name": "iron-ore", "x": 20, "y": 19, "distance": 70}]},
    }
    moves = [m for m, _, _ in buildbook.candidates(p)]
    gi = next(i for i, m in enumerate(moves) if m.get("skill") == "goto")
    bi = next(i for i, m in enumerate(moves) if m.get("skill") == "build_miner")
    assert moves[gi]["position"] == {"x": 20, "y": 19}
    assert gi < bi


def test_bootstrap_no_goto_when_ore_is_near():
    from bridge import buildbook
    p = {
        "buildbook_enabled": True,
        "inventory": {"main": {"burner-mining-drill": 2, "stone": 20}},
        "factory": {"miners_by_resource": {"coal": 1}},
        "landmarks": {"resources": [{"name": "iron-ore", "x": 5, "y": 5, "distance": 20}]},
    }
    moves = [m for m, _, _ in buildbook.candidates(p)]
    assert not any(m.get("skill") == "goto" for m in moves[:3])


def test_power_done_uses_real_entity_names():
    from bridge import buildbook
    p = {"power": {"has_grid": True}, "factory": {"by_type": {"boiler": 1, "steam-engine": 2}}}
    assert buildbook._step_power_done(p)
    p["factory"]["by_type"] = {"boiler": 1, "generator": 2}
    assert not buildbook._step_power_done(p)


def test_buildbook_research_bootstrap_handles_craft_trigger():
    p = {
        "buildbook_enabled": True,
        "factory": {
            "miners_by_resource": {"coal": 1, "iron-ore": 2, "copper-ore": 1, "stone": 1},
            "by_type": {"boiler": 1, "steam-engine": 2, "lab": 1},
        },
        "power": {"has_grid": True},
        "research": {"done": {}, "current": None,
                     "triggers": [{"tech": "automation-science-pack", "type": "craft-item",
                                   "target": "lab", "count": 1}]},
        "inventory": {"main": {"lab": 0, "copper-plate": 50, "coal": 50}},
    }
    moves = list(buildbook.candidates(p))
    assert moves[0][0] == {"skill": "craft_for", "item": "lab", "count": 1}
    assert not any(m[0].get("skill") == "research" for m in moves)
    assert not any(m[0].get("item") == "automation-science-pack" for m in moves)


def test_fields_step_adds_copper_burner_when_copper_starved():
    from bridge import buildbook
    p = {"inventory": {"main": {"copper-plate": 0, "coal": 50}},
         "factory": {"miners_by_resource": {"copper-ore": 1, "coal": 1}}, "fields": []}
    moves = [m for m, _, _ in buildbook._step_fields_moves(p)]
    assert moves[0] == {"skill": "build_miner", "resource": "copper-ore", "output": "furnace"}


def test_bootstrap_stays_done_once_power_is_up():
    from bridge import buildbook
    p = {"power": {"has_grid": True}, "factory": {"by_type": {"boiler": 1, "steam-engine": 2},
                                                   "miners_by_resource": {}}}
    assert buildbook._step_bootstrap_done(p)


def test_research_step_gets_logistics_before_fields():
    p = {"research": {"done": {"automation": True, "electric-mining-drill": True}},
         "inventory": {"main": {"copper-plate": 50, "coal": 50, "automation-science-pack": 20}},
         "factory": {"by_type": {"lab": 1}}}
    assert not buildbook._step_research_bootstrap_done(p)
    assert {"skill": "research", "tech": "logistics"} in [m for m, _, _ in buildbook._step_research_bootstrap_moves(p)]


def _red_step_state(**inv):
    return {
        "buildbook_enabled": True,
        "inventory": {"coal": 50, **inv},
        "factory": {"miners_by_resource": {"coal": 3, "stone": 1, "iron-ore": 4, "copper-ore": 3},
                    "by_type": {"boiler": 1, "steam-engine": 2, "lab": 1}},
        "power": {"has_grid": True},
        "research": {"done": {"automation": True, "electric-mining-drill": True, "logistics": True}},
        "fields": [{"resource": "iron-ore", "has_output": True}, {"resource": "copper-ore", "has_output": True}],
        "base": {"origin": {"x": 0, "y": 0}, "dir": "east", "length": 60, "slots": {}},
        "base_powered": True,
        "checks": ALL_PROVEN,
        "placed_stamps": [{"name": n, "at_u": u} for n, u in [
            ("bus_head", 0), ("tap_inner", 4), ("tap_outer", 8), ("bus_segment", 10),
            ("bus_segment", 24), ("bus_buffer", 38), ("red_feed", 6)]],
        "base_links": ["field:iron-ore:plate_output->base:in_fe", "field:copper-ore:plate_output->base:in_cu"],
    }


def test_buffer_placed_before_trunks():
    p = _red_step_state()
    p["placed_stamps"] = [s for s in p["placed_stamps"] if s["name"] != "bus_buffer"]
    p["base_links"] = []
    move = next(buildbook.candidates(p))[0]
    assert (move["stamp"], move["at_u"]) == ("bus_buffer", 38)


def test_gear_red_collects_plates_when_short():
    assert next(buildbook.candidates(_red_step_state(**{"iron-plate": 30})))[0]["skill"] == "tend"


def test_gear_red_places_when_plates_on_hand():
    p = _red_step_state(**{"iron-plate": 300, "copper-plate": 100})
    assert next(buildbook.candidates(p))[0]["stamp"] == "gear_red"


def test_gear_red_places_once_parts_made_despite_low_plates():
    p = _red_step_state(**{"iron-plate": 5, "assembling-machine-1": 6})
    assert next(buildbook.candidates(p))[0]["stamp"] == "gear_red"


def test_coal_hand_mined_when_out():
    p = _red_step_state()
    p["inventory"] = {}
    assert next(buildbook.candidates(p))[0] == {"skill": "gather", "item": "coal", "count": 50}


def test_coal_drills_added_until_three():
    p = _red_step_state()
    p["factory"]["miners_by_resource"]["coal"] = 1
    move = next(buildbook.candidates(p))[0]
    assert (move["skill"], move["resource"]) == ("build_miner", "coal")


def test_periodic_tend_refuels():
    p = _red_step_state(**{"iron-plate": 300, "copper-plate": 100})
    p["tick"] = 3700
    assert next(buildbook.candidates(p))[0]["skill"] == "tend"
    p["tick"] = 5000
    assert next(buildbook.candidates(p))[0]["stamp"] == "gear_red"


def test_bus_wired_to_grid_before_trunks():
    p = _red_step_state()
    p["base_powered"] = False
    p["base_links"] = []
    p["inventory"]["wood"] = 20
    move = next(buildbook.candidates(p))[0]
    assert move == {"skill": "connect_power", "to": {"x": 0, "y": 0}}


def test_wood_gathered_before_wiring_when_short():
    p = _red_step_state()
    p["base_powered"] = False
    moves = [m[0]["skill"] for m in buildbook.candidates(p)]
    assert moves[:2] == ["gather", "connect_power"]


def test_placed_trunks_are_not_done_until_proven():
    p = _red_step_state()
    p["checks"] = dict(ALL_PROVEN, **{"trunk:in_fe": {"ok": False, "fresh": True, "why": "gap in the belt route at 1,1"}})
    assert buildbook._step_trunks_done(p) is False


def test_trunk_gap_gets_repair_link():
    p = _red_step_state()
    p["checks"] = dict(ALL_PROVEN, **{"trunk:in_fe": {"ok": False, "ever_ok": True, "why": "gap in the belt route at 1,1"}})
    assert next(buildbook.candidates(p))[0] == {"skill": "repair_link", "link": "in_fe"}


def test_repairs_stop_after_three():
    p = _red_step_state(**{"iron-plate": 300, "copper-plate": 100})
    p["checks"] = dict(ALL_PROVEN, **{"trunk:in_fe": {"ok": False, "ever_ok": True, "repairs": 3, "why": "gap at 1,1"}})
    assert next(buildbook.candidates(p))[0]["skill"] != "repair_link"


def test_fresh_fault_is_not_repaired():
    p = _red_step_state(**{"iron-plate": 300, "copper-plate": 100})
    p["checks"] = dict(ALL_PROVEN, **{"trunk:in_fe": {"ok": False, "fresh": True, "why": "gap at 1,1"}})
    assert all(m[0]["skill"] != "repair_link" for m in buildbook.candidates(p))


def test_missing_stamp_entity_gets_repair_stamp():
    p = _red_step_state()
    p["checks"] = dict(ALL_PROVEN, **{"stamp:bus_buffer@38": {"ok": False, "why": "missing inserter at 1,1"}})
    assert next(buildbook.candidates(p))[0] == {"skill": "repair_stamp", "stamp": "bus_buffer", "at_u": 38}


def test_ghosts_built_before_moving_on():
    p = _red_step_state(**{"iron-plate": 300, "copper-plate": 100})
    p["ghosts"] = {"count": 3}
    assert next(buildbook.candidates(p))[0] == {"skill": "build_ghosts"}


def test_expansion_skips_techs_not_available():
    p = {"research": {"done": {"steel-processing": True}, "available": ["military"]}}
    assert next(buildbook._step_expansion_moves(p))[0] == {"skill": "research", "tech": "military"}
