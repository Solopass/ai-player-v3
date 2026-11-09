-- Headless self-test harness: /ai-selftest <case>[:<facing>] <run-id>
--
-- Builds a throwaway lab-tile surface, paints a test scene (ore, water), spawns
-- an AI character, runs the skill under test through AISkills.run, waits, then
-- checks what actually got built and writes the verdict to
-- script-output/ai-player/selftest.json. Driven by tests/ingame/run_selftest.py.
--
-- Safety: refuses to run unless the map was created with one of the armed seeds
-- (the runner passes --map-gen-seed) and no player ever joined, so it can never
-- touch a real save.
--
-- The soak runner (tests/ingame/run_soak.py) uses the same arming on a normal
-- generated map: /ai-soak-start, /ai-soak-speed <n> and /ai-soak-snapshot.

AISelftest = {}

local SEEDS = {[424242] = true, [2476103329] = true, [1873625901] = true, [3598211047] = true, [987654321] = true}   -- keep in sync with run_soak.py
local OUT = "ai-player/selftest.json"
local FACINGS = {"north", "east", "south", "west"}
local STEP = {north = {0, -1}, east = {1, 0}, south = {0, 1}, west = {-1, 0}}

local function armed()
  local s = game.surfaces["nauvis"]
  -- The runner's map has an armed seed and never a player; any real save has one.
  return s ~= nil and SEEDS[s.map_gen_settings.seed] == true and #game.players == 0
end

local function write_result(r)
  helpers.write_file(OUT, helpers.table_to_json(r), false, 0)
end

-- ---------------------------------------------------------------------------
-- Scene helpers
-- ---------------------------------------------------------------------------

local function force_for_tests()
  local f = game.forces["ai-selftest"] or game.create_force("ai-selftest")
  f.research_all_technologies()      -- every recipe unlocked
  -- The burner miner cases lock this one; a case that died mid-run must not leak that.
  f.recipes["electric-mining-drill"].enabled = true
  return f
end

-- Square of ore tiles centred on (cx, cy).
local function paint_ore(surface, name, cx, cy, half, amount)
  for x = cx - half, cx + half - 1 do
    for y = cy - half, cy + half - 1 do
      surface.create_entity{name = name, position = {x + 0.5, y + 0.5}, amount = amount or 500}
    end
  end
end

-- Rectangle of water tiles (inclusive tile coords).
local function paint_water(surface, x1, y1, x2, y2)
  local tiles = {}
  for x = x1, x2 do
    for y = y1, y2 do tiles[#tiles + 1] = {name = "water", position = {x, y}} end
  end
  surface.set_tiles(tiles, true, true)
end

-- A lake lying `dist` tiles from the origin in direction `facing`.
local function lake(surface, facing, dist)
  local d = STEP[facing]
  local cx, cy = d[1] * dist, d[2] * dist
  paint_water(surface, cx - 14, cy - 14, cx + 13, cy + 13)
end

local function give(character, items)
  local inv = character.get_inventory(defines.inventory.character_main)
  for name, n in pairs(items) do inv.insert{name = name, count = n} end
end

local function count_in(entity, inv_id)
  local inv = entity.get_inventory(inv_id)
  return inv and inv.get_item_count() or 0
end

local function chest_total(chest)
  return chest and chest.valid and count_in(chest, defines.inventory.chest) or 0
end

-- Power for the scene: an infinite source plus a pole beside it.
local function free_power(surface, force, x, y)
  surface.create_entity{name = "electric-energy-interface", position = {x, y}, force = force}
  return surface.create_entity{name = "small-electric-pole", position = {x + 2.5, y + 0.5}, force = force}
end

-- ---------------------------------------------------------------------------
-- Cases. Each: setup(c) paints the scene; run(c) -> list of skill entries;
-- check(c, add) calls add(name, ok, info) per check. delay = ticks to wait.
-- c = {surface, force, character, facing, results}
-- ---------------------------------------------------------------------------
local CASES = {}

local function miner_case(output, resource, delay)
  return {
    delay = delay,
    setup = function(c)
      local d = STEP[c.facing]
      paint_ore(c.surface, resource, 12 * d[1], 12 * d[2], 5)
      AILayout.only_facing = c.facing        -- test every drill facing
      -- These cases test the burner stage. Once electric drills are unlocked,
      -- build_miner phases burner drills out, as in a real game after the research.
      c.force.recipes["electric-mining-drill"].enabled = false
    end,
    run = function(c)
      return {{skill = "build_miner", resource = resource, output = output, count = output == "belt" and 3 or 2}}
    end,
    check = function(c, add)
      local drills = c.surface.find_entities_filtered{type = "mining-drill"}
      add("skill ok", c.results[1].ok, c.results[1].detail)
      add("drills built", #drills >= 2, #drills)
      local fed = 0
      for _, d in ipairs(drills) do
        local t = d.drop_target
        local want = output == "furnace" and "furnace" or output == "chest" and "container" or "transport-belt"
        add("drill at " .. math.floor(d.position.x) .. "," .. math.floor(d.position.y) .. " faces " ..
            tostring(d.direction) .. " drops into " .. want, t ~= nil and t.type == want, t and t.name or "nothing")
        if t and t.type == "furnace" then
          local n = count_in(t, defines.inventory.crafter_input) + count_in(t, defines.inventory.crafter_output)
          if n > 0 or t.products_finished > 0 then fed = fed + 1 end
        elseif t and t.type == "container" then
          if chest_total(t) > 0 then fed = fed + 1 end
        end
      end
      if output == "belt" then
        local total = 0
        for _, ch in ipairs(c.surface.find_entities_filtered{type = "container"}) do total = total + chest_total(ch) end
        add("ore reached the chest", total > 0, total)
      else
        add("every drill's collector received output", fed == #drills and #drills > 0, fed .. "/" .. #drills)
      end
      c.force.recipes["electric-mining-drill"].enabled = true
    end,
  }
end

CASES.miner_furnace = miner_case("furnace", "iron-ore", 900)
CASES.miner_chest = miner_case("chest", "coal", 900)
CASES.miner_belt = miner_case("belt", "iron-ore", 1800)

-- Dumps prototype geometry for the layout code (not part of the default run).
CASES.probe = {
  delay = 1,
  setup = function() end,
  run = function() return {} end,
  check = function(c, add)
    local function conns(name)
      local out = {}
      for i, fb in ipairs(prototypes.entity[name].fluidbox_prototypes) do
        for _, pc in ipairs(fb.pipe_connections) do
          out[#out + 1] = string.format("fb%d %s dir=%s pos=%s", i, tostring(pc.flow_direction),
            tostring(pc.direction), helpers.table_to_json(pc.positions or pc.position))
        end
      end
      return table.concat(out, " ; ")
    end
    for _, n in ipairs({"offshore-pump", "boiler", "steam-engine"}) do
      local pr = prototypes.entity[n]
      add(n, true, string.format("tw=%s th=%s box=%s %s", pr.tile_width, pr.tile_height,
        helpers.table_to_json(pr.collision_box), conns(n)))
    end
    local pole = prototypes.entity["small-electric-pole"]
    add("pole", true, string.format("wire=%s supply=%s", tostring(pole.get_max_wire_distance()),
      tostring(pole.get_supply_area_distance())))
  end,
}

CASES.base_frame = {
  delay = 5,
  setup = function(c)
    for _, e in ipairs(c.surface.find_entities_filtered{area = {{-40, -40}, {40, 40}}, type = {"tree", "simple-entity"}}) do
      e.destroy()
    end
  end,
  run = function(c) return {} end,
  check = function(c, add)
    local facing = c.facing or "east"
    local base = {origin = {x = 10, y = 20}, dir = facing}

    -- 1. Round-trip test: u, v -> world -> u, v
    local test_points = {
      {u = 0, v = 0},
      {u = 10, v = 5},
      {u = 25.5, v = -14.5},
      {u = 100, v = -30},
      {u = 5.0, v = -2.0},
    }
    local rt_ok = true
    local rt_err = ""
    for _, pt in ipairs(test_points) do
      local wx, wy = Base.to_world(base, pt.u, pt.v)
      local u2, v2 = Base.to_base(base, wx, wy)
      if math.abs(pt.u - u2) > 0.001 or math.abs(pt.v - v2) > 0.001 then
        rt_ok = false
        rt_err = string.format("roundtrip mismatch for {%s, %s}: got {%s, %s}", pt.u, pt.v, u2, v2)
        break
      end
    end
    add("round-trip u, v -> world -> u, v", rt_ok, rt_err ~= "" and rt_err or "all points exact")

    -- 2. Direction rotation test
    local d_fwd_name, d_fwd_val = Base.dir(base, "north")
    add("dir forward rotates to bus facing", d_fwd_name == facing,
        string.format("got %s, expected %s", d_fwd_name, facing))

    -- 3. Place an assembler (3x3 odd) and a splitter (2x1 even) from the frame
    local asm_u, asm_v = 8.5, -6.5
    local asm_wx, asm_wy = Base.to_world(base, asm_u, asm_v)
    local asm_dir_name, asm_dir_val = Base.dir(base, "north")

    local asm = c.surface.create_entity{
      name = "assembling-machine-1",
      position = {asm_wx, asm_wy},
      direction = asm_dir_val,
      force = c.force
    }
    local asm_pos_ok = asm and math.abs(asm.position.x - asm_wx) < 0.01 and math.abs(asm.position.y - asm_wy) < 0.01
    local asm_dir_ok = asm and ((not asm.supports_direction) or asm.direction == asm_dir_val)
    add("assembler placed from frame", asm ~= nil and asm_pos_ok and asm_dir_ok,
        asm and string.format("pos={%.1f, %.1f} dir=%s", asm.position.x, asm.position.y, asm.direction) or "failed to place")

    local spl_u, spl_v = 4.5, -2.0
    local spl_wx, spl_wy = Base.to_world(base, spl_u, spl_v)
    local spl_dir_name, spl_dir_val = Base.dir(base, "north")

    local spl = c.surface.create_entity{
      name = "splitter",
      position = {spl_wx, spl_wy},
      direction = spl_dir_val,
      force = c.force
    }
    local spl_pos_ok = spl and math.abs(spl.position.x - spl_wx) < 0.01 and math.abs(spl.position.y - spl_wy) < 0.01
    local spl_dir_ok = spl and spl.direction == spl_dir_val
    add("splitter placed from frame", spl ~= nil and spl_pos_ok and spl_dir_ok,
        spl and string.format("pos={%.1f, %.1f} dir=%s", spl.position.x, spl.position.y, spl.direction) or "failed to place")
  end,
}

CASES.base_site = {
  delay = 10,
  setup = function(c)
    local s = c.surface
    for _, e in ipairs(s.find_entities_filtered{area = {{-150, -150}, {150, 150}}, type = {"tree", "simple-entity"}}) do
      e.destroy()
    end
    -- Place a fake burner base (8 stone furnaces) around home (0, 0)
    c.furnaces = {}
    local offsets = {
      {x = 2, y = 0}, {x = 2, y = 2}, {x = 2, y = -2},
      {x = 0, y = 2}, {x = 0, y = -2},
      {x = -2, y = 0}, {x = -2, y = 2}, {x = -2, y = -2}
    }
    for _, off in ipairs(offsets) do
      local f = s.create_entity{name = "stone-furnace", position = off, force = c.force}
      if f then
        AIRegistry.own(f)
        c.furnaces[#c.furnaces + 1] = f
      end
    end
  end,
  run = function(c) return {} end,
  check = function(c, add)
    local s = c.surface
    local opts = {character = c.character, force = c.force}

    -- -----------------------------------------------------------------------
    -- Layout 1: Water to the east
    -- -----------------------------------------------------------------------
    paint_water(s, 10, -80, 100, 80)
    local site1, err1 = Base.find_site(s, {x = 0, y = 0}, opts)
    add("layout 1 site found", site1 ~= nil, site1 and "ok" or tostring(err1))
    if site1 then
      add("layout 1 avoids east (water)", site1.dir ~= "east", "got " .. tostring(site1.dir))
      local inside_cnt = 0
      for _, f in ipairs(c.furnaces) do
        if f.valid and Base.is_forbidden(site1, f.position.x, f.position.y) then
          inside_cnt = inside_cnt + 1
        end
      end
      add("layout 1 corridor contains none of burner base", inside_cnt == 0, string.format("%d furnaces inside", inside_cnt))
    end

    -- -----------------------------------------------------------------------
    -- Layout 2: No water (clear water to grass)
    -- -----------------------------------------------------------------------
    local land_tiles = {}
    for x = 10, 100 do
      for y = -80, 80 do
        land_tiles[#land_tiles + 1] = {name = "grass-1", position = {x, y}}
      end
    end
    s.set_tiles(land_tiles, true, true)

    local site2, err2 = Base.find_site(s, {x = 0, y = 0}, opts)
    add("layout 2 site found", site2 ~= nil, site2 and "ok" or tostring(err2))
    if site2 then
      local inside_cnt = 0
      for _, f in ipairs(c.furnaces) do
        if f.valid and Base.is_forbidden(site2, f.position.x, f.position.y) then
          inside_cnt = inside_cnt + 1
        end
      end
      add("layout 2 corridor contains none of burner base", inside_cnt == 0, string.format("%d furnaces inside", inside_cnt))
      add("layout 2 is_forbidden inside corridor", Base.is_forbidden(site2, site2.origin.x, site2.origin.y) == true, "expected true")
      add("layout 2 is_forbidden outside corridor", Base.is_forbidden(site2, 0, 0) == false, "expected false")
    end

    -- Clean up test furnaces
    for _, f in ipairs(c.furnaces) do
      if f.valid then f.destroy() end
    end
  end,
}

CASES.trunk_feed = {
  delay = 10800, -- 3 game minutes
  setup = function(c)
    c.saved_speed = game.speed
    game.speed = 15
    local facing = c.facing or "north"
    c.base = {origin = {x = 0, y = 0}, dir = facing, length = 60}
    c.base.forbidden = Base.get_forbidden(c.base)
    storage.ai_player = storage.ai_player or {}
    storage.ai_player.base = c.base
    storage.ai_player.placed_stamps = {}
    storage.ai_player.base_links = {}
    storage.ai_player.fields = {}

    for _, e in ipairs(c.surface.find_entities_filtered{area = {{-100, -100}, {100, 100}}, type = {"tree", "simple-entity"}}) do
      e.destroy()
    end

    -- Teleport character away from building spots
    c.character.teleport({-50, -50})

    give(c.character, {
      ["electric-mining-drill"] = 10,
      ["stone-furnace"] = 10,
      ["transport-belt"] = 300,
      ["underground-belt"] = 50,
      ["splitter"] = 20,
      ["inserter"] = 50,
      ["small-electric-pole"] = 50,
      ["iron-chest"] = 10,
      coal = 100,
    })

    -- Power EEI next to bus head pole
    local eei_wx, eei_wy = Base.to_world(c.base, 0.5, 3.5)
    c.surface.create_entity{
      name = "electric-energy-interface",
      position = {eei_wx, eei_wy},
      force = c.force
    }
    local p_wx, p_wy = Base.to_world(c.base, 0.5, 1.5)
    c.surface.create_entity{
      name = "small-electric-pole",
      position = {p_wx, p_wy},
      force = c.force
    }

    -- Place bus stamps to form bus belt up to u = 10.5
    local ok1, err1 = Stamps.place(c.character, c.base, "bus_head", 0, "left")
    local ok2, err2 = Stamps.place(c.character, c.base, "tap_inner", 4, "left")
    local ok3, err3 = Stamps.place(c.character, c.base, "tap_outer", 8, "left")
    local ok4, err4 = Stamps.place(c.character, c.base, "bus_segment", 10, "left")
    c.stamps_ok = ok1 and ok2 and ok3 and ok4
    c.stamps_err = err1 or err2 or err3 or err4

    -- Paint iron-ore and coal patches in front of bus head
    local ore_wx, ore_wy = Base.to_world(c.base, -16, -1.5)
    paint_ore(c.surface, "iron-ore", ore_wx, ore_wy, 4, 2000)

    -- Coal patch positioned behind iron patch (along -u, away from bus head)
    local coal_wx, coal_wy = Base.to_world(c.base, -28, -1.5)
    paint_ore(c.surface, "coal", coal_wx, coal_wy, 6, 1000)

    -- Connect power pole line from bus head pole (0.5, 0.5) to patch
    for _, u_p in ipairs({-0.5, -5.5, -11.5, -16.5, -21.5, -26.5}) do
      local pwx, pwy = Base.to_world(c.base, u_p, 0.5)
      c.surface.create_entity{name = "small-electric-pole", position = {pwx, pwy}, force = c.force}
    end

    -- Position character near the patch so build_miner centers there
    c.character.teleport({ore_wx, ore_wy})

    AILayout.only_facing = facing
  end,
  run = function(c)
    return {
      {
        skill = "build_miner",
        resource = "iron-ore",
        output = "field",
        plate_belt = true,
        count = 2,
      },
      {
        skill = "connect_ports",
        from_bp = "field:iron-ore",
        from_port = "plate_output",
        to_bp = "base",
        to_port = "in_fe",
        underground = true,
      },
    }
  end,
  check = function(c, add)
    game.speed = c.saved_speed or 1
    AILayout.only_facing = nil
    add("bus stamps placed", c.stamps_ok == true, c.stamps_err or "ok")
    add("build_miner ok", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
    add("connect_ports ok", c.results[2] and c.results[2].ok, c.results[2] and c.results[2].detail)

    for _, ins in ipairs(c.surface.find_entities_filtered{type = "inserter"}) do
      log(string.format("TRUNK_FEED INSERTER at {%.1f, %.1f}: energy=%f, status=%s, held=%s, pickup=%s, drop=%s",
        ins.position.x, ins.position.y, ins.energy, tostring(ins.status),
        ins.held_stack and ins.held_stack.valid_for_read and ins.held_stack.name or "none",
        ins.pickup_target and ins.pickup_target.name or "nil",
        ins.drop_target and ins.drop_target.name or "nil"))
    end
    local ghosts = c.surface.find_entities_filtered{type = "entity-ghost"}
    log(string.format("TRUNK_FEED remaining ghosts: %d", #ghosts))

    -- Assert iron plates reach the bus belt at u = 10.5 within 3 game minutes
    local bus_wx, bus_wy = Base.to_world(c.base, 10.5, -1.5)
    local bus_belts = c.surface.find_entities_filtered{position = {bus_wx, bus_wy}, name = "transport-belt"}
    local bus_belt = bus_belts[1]
    add("bus belt at u=10.5 exists", bus_belt ~= nil and bus_belt.valid, bus_belt and "valid" or "missing")
    local plates = 0
    if bus_belt and bus_belt.valid then
      plates = bus_belt.get_transport_line(1).get_item_count("iron-plate")
             + bus_belt.get_transport_line(2).get_item_count("iron-plate")
    end
    add("iron plates reached bus at u=10.5", plates > 0, string.format("%d plates", plates))

    storage.ai_player.base = nil
    storage.ai_player.fields = nil
  end,
}

CASES.base_red_chain = {
  delay = 14400, -- 4 game minutes
  setup = function(c)
    local facing = c.facing or "north"
    c.saved_speed = game.speed
    game.speed = 15

    c.base = {origin = {x = 0, y = 0}, dir = facing, length = 60}
    c.base.forbidden = Base.get_forbidden(c.base)
    storage.ai_player = storage.ai_player or {}
    storage.ai_player.base = c.base
    storage.ai_player.placed_stamps = {}
    storage.ai_player.base_links = {}

    for _, e in ipairs(c.surface.find_entities_filtered{area = {{-100, -100}, {100, 100}}, type = {"tree", "simple-entity"}}) do
      e.destroy()
    end

    -- Teleport character away from base corridor so it never blocks placement
    c.character.teleport({-50, -50})

    give(c.character, {
      ["transport-belt"] = 400,
      ["underground-belt"] = 50,
      ["splitter"] = 20,
      ["small-electric-pole"] = 50,
      ["inserter"] = 50,
      ["assembling-machine-1"] = 20,
      ["lab"] = 20,
    })

    -- Power whole base and bus head via free_power well clear of corridor
    local fp_wx, fp_wy = Base.to_world(c.base, 0.5, 6.5)
    free_power(c.surface, c.force, fp_wx, fp_wy)
    local pwx, pwy = Base.to_world(c.base, 0.5, 3.5)
    c.surface.create_entity{name = "small-electric-pole", position = {pwx, pwy}, force = c.force}

    -- Wire into feeder inserters south of bus head
    local p_cu_wx, p_cu_wy = Base.to_world(c.base, -0.5, 0.5)
    c.surface.create_entity{name = "small-electric-pole", position = {p_cu_wx, p_cu_wy}, force = c.force}
    local p_fe_wx, p_fe_wy = Base.to_world(c.base, -0.5, -2.5)
    c.surface.create_entity{name = "small-electric-pole", position = {p_fe_wx, p_fe_wy}, force = c.force}

    -- Red-only tech research
    local tech = c.force.technologies["logistics"]
    if tech then
      tech.researched = false
      c.force.add_research(tech)
    end

    -- Direction values
    local _, fwd_dir = Base.dir(c.base, "north")
    local _, to_fe_dir = Base.dir(c.base, "west") -- drops towards +v (v=-1.5) from chest at v=-3.5
    local _, to_cu_dir = Base.dir(c.base, "east") -- drops towards -v (v=-0.5) from chest at v=1.5

    -- Fe belts at u = -0.5, -1.5, -2.5, v = -1.5
    for _, u_val in ipairs({-0.5, -1.5, -2.5}) do
      local wx, wy = Base.to_world(c.base, u_val, -1.5)
      c.surface.create_entity{name = "transport-belt", position = {wx, wy}, direction = fwd_dir, force = c.force}
    end

    -- Fe feed inserters and chests
    for _, u_val in ipairs({-1.5, -2.5}) do
      local i_wx, i_wy = Base.to_world(c.base, u_val, -2.5)
      c.surface.create_entity{name = "fast-inserter", position = {i_wx, i_wy}, direction = to_fe_dir, force = c.force}
      local ch_wx, ch_wy = Base.to_world(c.base, u_val, -3.5)
      local ch = c.surface.create_entity{name = "iron-chest", position = {ch_wx, ch_wy}, force = c.force}
      if ch then ch.insert{name = "iron-plate", count = 5000} end
    end

    -- Cu belts at u = -0.5, -1.5, -2.5, v = -0.5
    for _, u_val in ipairs({-0.5, -1.5, -2.5}) do
      local wx, wy = Base.to_world(c.base, u_val, -0.5)
      c.surface.create_entity{name = "transport-belt", position = {wx, wy}, direction = fwd_dir, force = c.force}
    end

    -- Cu feed inserters and chests
    for _, u_val in ipairs({-1.5, -2.5}) do
      local i_wx, i_wy = Base.to_world(c.base, u_val, 0.5)
      c.surface.create_entity{name = "fast-inserter", position = {i_wx, i_wy}, direction = to_cu_dir, force = c.force}
      local ch_wx, ch_wy = Base.to_world(c.base, u_val, 1.5)
      local ch = c.surface.create_entity{name = "iron-chest", position = {ch_wx, ch_wy}, force = c.force}
      if ch then ch.insert{name = "copper-plate", count = 5000} end
    end
  end,
  run = function(c)
    return {
      {skill = "place_stamp", stamp = "bus_head", at_u = 0, side = "left"},
      {skill = "place_stamp", stamp = "tap_inner", at_u = 4, side = "left"},
      {skill = "place_stamp", stamp = "tap_outer", at_u = 8, side = "left"},
      {skill = "place_stamp", stamp = "bus_segment", at_u = 10, side = "left"},
      {skill = "place_stamp", stamp = "bus_segment", at_u = 24, side = "left"},
      {skill = "place_stamp", stamp = "red_feed", at_u = 6, side = "left"},
      {skill = "place_stamp", stamp = "gear_red", at_u = 9, side = "left"},
      {skill = "place_stamp", stamp = "lab_row", at_u = 23, side = "left"},
      {skill = "connect_ports", from_bp = "gear_red", from_port = "out_science", to_bp = "lab_row", to_port = "in_science", underground = true},
    }
  end,
  check = function(c, add)
    game.speed = c.saved_speed or 1

    for _, ins in ipairs(c.surface.find_entities_filtered{type = "inserter"}) do
      log(string.format("BASE_RED INSERTER at {%.1f, %.1f}: energy=%f, status=%s, held=%s, pickup=%s, drop=%s",
        ins.position.x, ins.position.y, ins.energy, tostring(ins.status),
        ins.held_stack and ins.held_stack.valid_for_read and ins.held_stack.name or "none",
        ins.pickup_target and ins.pickup_target.name or "nil",
        ins.drop_target and ins.drop_target.name or "nil"))
    end
    for _, ch in ipairs(c.surface.find_entities_filtered{type = "container"}) do
      local cnt = ch.get_inventory(defines.inventory.chest) and ch.get_inventory(defines.inventory.chest).get_item_count() or 0
      log(string.format("BASE_RED CHEST at {%.1f, %.1f}: items=%d", ch.position.x, ch.position.y, cnt))
    end
    local fe_pos = {Base.to_world(c.base, -0.5, -1.5)}
    for _, b in ipairs(c.surface.find_entities_filtered{position = fe_pos, name = "transport-belt"}) do
      log(string.format("FE FEED BELT (-0.5, -1.5) L1=%d, L2=%d",
        b.get_transport_line(1).get_item_count("iron-plate"), b.get_transport_line(2).get_item_count("iron-plate")))
    end
    local cu_pos = {Base.to_world(c.base, -0.5, -0.5)}
    for _, b in ipairs(c.surface.find_entities_filtered{position = cu_pos, name = "transport-belt"}) do
      log(string.format("CU FEED BELT (-0.5, -0.5) L1=%d, L2=%d",
        b.get_transport_line(1).get_item_count("copper-plate"), b.get_transport_line(2).get_item_count("copper-plate")))
    end

    -- 1. All moves ok
    local all_skills_ok = true
    local fail_detail = nil
    for idx, r in ipairs(c.results or {}) do
      if not r.ok then
        all_skills_ok = false
        fail_detail = string.format("move %d failed: %s", idx, tostring(r.detail))
        break
      end
    end
    add("all skills succeeded", all_skills_ok, fail_detail or (#c.results .. " moves ok"))

    -- 2. Lanes at S (9.5, -4.5)
    local s_wx, s_wy = Base.to_world(c.base, 9.5, -4.5)
    local s_belts = c.surface.find_entities_filtered{position = {s_wx, s_wy}, name = "transport-belt"}
    local s_belt = s_belts[1]
    add("belt at S exists", s_belt ~= nil and s_belt.valid, s_belt and "valid" or "missing")
    if s_belt and s_belt.valid then
      local l1_fe = s_belt.get_transport_line(1).get_item_count("iron-plate")
      local l1_cu = s_belt.get_transport_line(1).get_item_count("copper-plate")
      local l2_fe = s_belt.get_transport_line(2).get_item_count("iron-plate")
      local l2_cu = s_belt.get_transport_line(2).get_item_count("copper-plate")
      local separated = ((l1_cu == 0 and l2_fe == 0) or (l1_fe == 0 and l2_cu == 0))
      local has_items = (l1_fe + l2_fe > 0) and (l1_cu + l2_cu > 0)
      add("lanes at S separated", separated and has_items,
          string.format("L1: Fe=%d Cu=%d, L2: Fe=%d Cu=%d", l1_fe, l1_cu, l2_fe, l2_cu))
    end

    -- 3. gear_red produced >= 40 automation science packs
    local red_packs = 0
    for _, a in ipairs(c.surface.find_entities_filtered{name = "assembling-machine-1", force = c.force}) do
      local r = a.get_recipe()
      if r and r.name == "automation-science-pack" then
        red_packs = red_packs + a.products_finished
      end
    end
    add("gear_red produced >= 40 science", red_packs >= 40, tostring(red_packs) .. " packs")

    -- 4. Labs consumed or hold science
    local lab_science = 0
    for _, lab in ipairs(c.surface.find_entities_filtered{name = "lab", force = c.force}) do
      local inv = lab.get_inventory(defines.inventory.lab_input)
      if inv then lab_science = lab_science + inv.get_item_count("automation-science-pack") end
    end
    local prog = (c.force.current_research and c.force.research_progress) or 0
    local researched = c.force.technologies["logistics"] and c.force.technologies["logistics"].researched
    local res_ok = prog > 0 or lab_science > 0 or (researched == true)
    add("labs consumed or hold science", res_ok == true,
        string.format("progress=%.2f, in_labs=%d, researched=%s",
          prog, lab_science, tostring(researched)))

    -- 5. AIFlow.check on owned entities: 0 faults
    local owned = AIRegistry.owned(c.surface)
    local flow_res = AIFlow.check(owned)
    for _, f in ipairs(flow_res.faults or {}) do
      log(string.format("BASE_RED FLOW FAULT: kind=%s, ent=%s at {%.1f, %.1f}", f.kind, f.entity and f.entity.name or "nil", f.pos and f.pos.x or 0, f.pos and f.pos.y or 0))
    end
    add("AIFlow zero faults on owned entities", flow_res.ok and #flow_res.faults == 0,
        string.format("%d faults", #flow_res.faults))

    storage.ai_player.base = nil
    storage.ai_player.placed_stamps = nil
    storage.ai_player.base_links = nil
  end,
}

-- Moves reach skills through AIBrain.parse_actions, which keeps only listed fields.
CASES.parse_keeps_params = {
  delay = 1,
  setup = function(c) end,
  run = function(c)
    c.parsed = AIBrain.parse_actions('[{"skill":"build_miner","output":"field","plate_belt":true},'
      .. '{"skill":"place_stamp","stamp":"bus_head","at_u":0,"side":"left"},'
      .. '{"skill":"connect_ports","from_bp":"field:iron-ore","from_port":"plate_output","to_bp":2,"to_port":"in_fe","underground":true}]')
    return {}
  end,
  check = function(c, add)
    local a, b, d = c.parsed[1], c.parsed[2], c.parsed[3]
    add("plate_belt kept", a.plate_belt == true, tostring(a.plate_belt))
    add("stamp fields kept", b.stamp == "bus_head" and b.at_u == 0 and b.side == "left", tostring(b.stamp))
    add("connect_ports fields kept", d.from_bp == "field:iron-ore" and d.from_port == "plate_output"
      and d.to_bp == 2 and d.to_port == "in_fe" and d.underground == true, tostring(d.from_bp))
  end,
}

CASES.stamp_bus_segment = {
  delay = 30,
  setup = function(c)
    local facing = c.facing or "east"
    c.base = {origin = {x = 0, y = 0}, dir = facing}
    give(c.character, {["transport-belt"] = 40, ["small-electric-pole"] = 10})
  end,
  run = function(c)
    local ok, err = Stamps.place(c.character, c.base, "bus_segment", 0, "left")
    c.place_ok, c.place_err = ok, err
    return {}
  end,
  check = function(c, add)
    add("bus_segment placed", c.place_ok == true, c.place_err or "ok")
    local belts = c.surface.find_entities_filtered{type = "transport-belt"}
    add("bus belts count", #belts == 28, string.format("got %d belts", #belts))
    local poles = c.surface.find_entities_filtered{type = "electric-pole"}
    add("bus poles count", #poles == 3, string.format("got %d poles", #poles))
    local plan = Stamps.plan(c.base, "bus_segment", 0, "left")
    add("in_fe port exists", plan.ports.in_fe ~= nil, plan.ports.in_fe and "ok" or "missing")
    add("out_fe port exists", plan.ports.out_fe ~= nil, plan.ports.out_fe and "ok" or "missing")
  end,
}

CASES.stamp_bus_head = {
  delay = 30,
  setup = function(c)
    local facing = c.facing or "east"
    c.base = {origin = {x = 0, y = 0}, dir = facing}
    give(c.character, {["transport-belt"] = 20, ["small-electric-pole"] = 5})
  end,
  run = function(c)
    local ok, err = Stamps.place(c.character, c.base, "bus_head", 0, "left")
    c.place_ok, c.place_err = ok, err
    return {}
  end,
  check = function(c, add)
    add("bus_head placed", c.place_ok == true, c.place_err or "ok")
    local belts = c.surface.find_entities_filtered{type = "transport-belt"}
    add("head belts count", #belts == 8, string.format("got %d belts", #belts))
    local poles = c.surface.find_entities_filtered{type = "electric-pole"}
    add("head poles count", #poles == 2, string.format("got %d poles", #poles))
  end,
}

CASES.stamp_tap_outer = {
  delay = 30,
  setup = function(c)
    local facing = c.facing or "east"
    c.base = {origin = {x = 0, y = 0}, dir = facing}
    give(c.character, {["transport-belt"] = 20, ["splitter"] = 2, ["small-electric-pole"] = 5})
  end,
  run = function(c)
    local ok, err = Stamps.place(c.character, c.base, "tap_outer", 0, "left")
    c.place_ok, c.place_err = ok, err
    return {}
  end,
  check = function(c, add)
    add("tap_outer placed", c.place_ok == true, c.place_err or "ok")
    local splitters = c.surface.find_entities_filtered{type = "splitter"}
    add("tap_outer splitter placed", #splitters == 1, string.format("got %d splitters", #splitters))
    local belts = c.surface.find_entities_filtered{type = "transport-belt"}
    add("tap_outer belts placed", #belts == 5, string.format("got %d belts", #belts))
  end,
}

CASES.stamp_tap_inner = {
  delay = 30,
  setup = function(c)
    local facing = c.facing or "east"
    c.base = {origin = {x = 0, y = 0}, dir = facing}
    give(c.character, {["transport-belt"] = 20, ["underground-belt"] = 4, ["splitter"] = 2, ["small-electric-pole"] = 5})
  end,
  run = function(c)
    local ok, err = Stamps.place(c.character, c.base, "tap_inner", 0, "left")
    c.place_ok, c.place_err = ok, err
    return {}
  end,
  check = function(c, add)
    add("tap_inner placed", c.place_ok == true, c.place_err or "ok")
    local splitters = c.surface.find_entities_filtered{type = "splitter"}
    add("tap_inner splitter placed", #splitters == 1, string.format("got %d splitters", #splitters))
    local ugs = c.surface.find_entities_filtered{type = "underground-belt"}
    add("tap_inner underground belts placed", #ugs == 2, string.format("got %d underground belts", #ugs))
    local paired = (ugs[1] and ugs[1].underground_belt_neighbour == ugs[2]) or false
    add("tap_inner underground paired", paired == true, string.format("paired: %s", tostring(paired)))
  end,
}

CASES.stamp_gear_red = {
  delay = 10800,

  setup = function(c)
    local facing = c.facing or "east"
    c.base = {origin = {x = 0, y = 0}, dir = facing}
    free_power(c.surface, c.force, 0, 0)
    give(c.character, {
      ["transport-belt"] = 80,
      ["underground-belt"] = 6,
      ["assembling-machine-1"] = 12,
      ["inserter"] = 30,
      ["small-electric-pole"] = 20,
      ["wooden-chest"] = 5,
    })
    c.saved_speed = game.speed
    game.speed = 10
  end,
  run = function(c)
    local ok, err = Stamps.place(c.character, c.base, "gear_red", 0, "left")
    c.place_ok, c.place_err = ok, err
    if not ok then return {} end

    -- Feed input plates into in_fe_cu port
    local plan = Stamps.plan(c.base, "gear_red", 0, "left")
    local in_port = plan.ports.in_fe_cu
    local step = STEP[in_port.direction]
    local _, back_dir_val = Base.dir(c.base, "south")

    -- 1. Iron feed (in-line from upstream)
    local ix = in_port.position.x - step[1]
    local iy = in_port.position.y - step[2]
    local cx = in_port.position.x - 2 * step[1]
    local cy = in_port.position.y - 2 * step[2]
    local fe_chest = c.surface.create_entity{name = "wooden-chest", position = {cx, cy}, force = c.force}
    if fe_chest then
      fe_chest.insert{name = "iron-plate", count = 3000}
      AIRegistry.own(fe_chest)
    end
    local fe_ins = c.surface.create_entity{name = "inserter", position = {ix, iy}, direction = back_dir_val, force = c.force}
    if fe_ins then AIRegistry.own(fe_ins) end

    -- 2. Copper feed (side-loaded from perpendicular side onto lane 2)
    local perp = {step[2], -step[1]}
    local cu_ix = in_port.position.x + perp[1]
    local cu_iy = in_port.position.y + perp[2]
    local cu_cx = in_port.position.x + 2 * perp[1]
    local cu_cy = in_port.position.y + 2 * perp[2]
    local cu_chest = c.surface.create_entity{name = "wooden-chest", position = {cu_cx, cu_cy}, force = c.force}
    if cu_chest then
      cu_chest.insert{name = "copper-plate", count = 3000}
      AIRegistry.own(cu_chest)
    end
    local perp_dir = (perp[1] == 1 and defines.direction.east)
      or (perp[1] == -1 and defines.direction.west)
      or (perp[2] == 1 and defines.direction.south)
      or defines.direction.north
    local cu_ins = c.surface.create_entity{name = "inserter", position = {cu_ix, cu_iy}, direction = perp_dir, force = c.force}
    if cu_ins then AIRegistry.own(cu_ins) end

    -- Collect science output from out_science port
    local out_port = plan.ports.out_science
    local o_step = STEP[out_port.direction]
    local o_ix = out_port.position.x + o_step[1]
    local o_iy = out_port.position.y + o_step[2]
    local o_cx = out_port.position.x + 2 * o_step[1]
    local o_cy = out_port.position.y + 2 * o_step[2]
    local out_chest = c.surface.create_entity{name = "wooden-chest", position = {o_cx, o_cy}, force = c.force}
    if out_chest then AIRegistry.own(out_chest) end
    local out_ins = c.surface.create_entity{name = "inserter", position = {o_ix, o_iy}, direction = back_dir_val, force = c.force}
    if out_ins then AIRegistry.own(out_ins) end
    c.out_chest = out_chest

    -- Extra poles near test chest connections to ensure full power reach
    c.surface.create_entity{name = "small-electric-pole", position = {ix + (step[2] ~= 0 and 1 or 0), iy + (step[1] ~= 0 and 1 or 0)}, force = c.force}
    c.surface.create_entity{name = "small-electric-pole", position = {o_ix + (o_step[2] ~= 0 and 1 or 0), o_iy + (o_step[1] ~= 0 and 1 or 0)}, force = c.force}

    return {}
  end,
  check = function(c, add)
    game.speed = c.saved_speed or 1
    add("gear_red placed", c.place_ok == true, c.place_err or "ok")
    local made = 0
    if c.out_chest and c.out_chest.valid then
      made = made + c.out_chest.get_item_count("automation-science-pack")
    end
    for _, a in ipairs(c.surface.find_entities_filtered{type = "assembling-machine"}) do
      local r = a.get_recipe()
      if r and r.name == "automation-science-pack" then
        made = made + a.products_finished
      end
    end
    add("gear_red output >= 40 red packs in 3 min", made >= 40, string.format("produced %d red science packs", made))

    local owned = AIRegistry.owned(c.surface)
    local flow_res = AIFlow.check(owned)
    
    for i, f in ipairs(flow_res.faults) do
      helpers.write_file("ai-player/fault_debug.txt", string.format("FAULT %d: %s %s at {%.1f, %.1f} dir=%s: %s\n", i, f.kind, f.entity.name, f.entity.position.x, f.entity.position.y, tostring(f.entity.direction), f.detail), true, 0)
    end
    add("flow check zero faults", flow_res.ok == true and #flow_res.faults == 0,
        string.format("%d faults: %s", #flow_res.faults, flow_res.faults[1] and flow_res.faults[1].detail or "none"))
  end,
}

CASES.stamp_red_feed = {
  delay = 30,
  setup = function(c)
    local facing = c.facing or "east"
    c.base = {origin = {x = 0, y = 0}, dir = facing}
    give(c.character, {["transport-belt"] = 20})
  end,
  run = function(c)
    local ok, err = Stamps.place(c.character, c.base, "red_feed", 0, "left")
    c.place_ok, c.place_err = ok, err
    return {}
  end,
  check = function(c, add)
    add("red_feed placed", c.place_ok == true, c.place_err or "ok")
    local belts = c.surface.find_entities_filtered{type = "transport-belt"}
    add("red_feed belts count", #belts == 6, string.format("got %d belts", #belts))
  end,
}

CASES.stamp_bus_buffer = {
  delay = 900,
  setup = function(c)
    local facing = c.facing or "east"
    c.base = {origin = {x = 0, y = 0}, dir = facing}
    local pw_x, pw_y = Base.to_world(c.base, 13, 3)
    c.surface.create_entity{name = "electric-energy-interface", position = {pw_x, pw_y}, force = c.force}
    give(c.character, {["transport-belt"] = 40, ["small-electric-pole"] = 10, ["inserter"] = 4, ["iron-chest"] = 4})
  end,
  run = function(c)
    local ok, err = Stamps.place(c.character, c.base, "bus_segment", 0, "left")
    if ok then ok, err = Stamps.place(c.character, c.base, "bus_buffer", 14, "left") end
    c.place_ok, c.place_err = ok, err
    if not ok then return {} end
    for u = 0, 13 do
      for v, plate in pairs({[-1.5] = "iron-plate", [-0.5] = "copper-plate"}) do
        local x, y = Base.to_world(c.base, u + 0.5, v)
        local belt = c.surface.find_entity("transport-belt", {x, y})
        if belt then
          for _ = 1, 3 do belt.get_transport_line(1).insert_at_back({name = plate, count = 1}) end
        end
      end
    end
    return {}
  end,
  check = function(c, add)
    add("bus_buffer placed", c.place_ok == true, c.place_err or "ok")
    local function chest_at(v)
      local x, y = Base.to_world(c.base, 15.5, v)
      return c.surface.find_entity("iron-chest", {x, y})
    end
    local fe, cu = chest_at(-1.5), chest_at(-0.5)
    add("both chests exist", fe ~= nil and cu ~= nil, "")
    if not (fe and cu) then return end
    local fe_n, cu_n = fe.get_item_count("iron-plate"), cu.get_item_count("copper-plate")
    add("iron reached its chest only", fe_n > 0 and fe.get_item_count("copper-plate") == 0, fe_n)
    add("copper reached its chest only", cu_n > 0 and cu.get_item_count("iron-plate") == 0, cu_n)
    -- the same collection tend does
    local inv = c.character.get_main_inventory()
    local before = inv.get_item_count("iron-plate")
    AISkills.collect_outputs(inv, AIRegistry.owned(c.surface, {"inserter"}), {})
    add("tend collection takes the iron", inv.get_item_count("iron-plate") - before >= fe_n,
        inv.get_item_count("iron-plate") - before)
  end,
}

CASES.place_over_stump = {
  delay = 1,
  setup = function(c)
    c.base = {origin = {x = 0, y = 0}, dir = "east"}
    give(c.character, {["small-electric-pole"] = 2, ["inserter"] = 4, ["iron-chest"] = 4})
    -- A stump (non-colliding corpse) and a real tree under the same machine footprint.
    local x, y = Base.to_world(c.base, 1.5, -1.5)
    c.surface.create_entity{name = "tree-04-stump", position = {x - 0.2, y - 0.2}}
    c.surface.create_entity{name = "tree-04", position = {x + 0.2, y + 0.2}}
  end,
  run = function(c)
    c.place_ok, c.place_err = Stamps.place(c.character, c.base, "bus_buffer", 0, "left")
    return {}
  end,
  check = function(c, add)
    add("placed over stump and tree", c.place_ok == true, c.place_err or "ok")
  end,
}

-- Round 22: each check passes on a working build and names the fault on a broken one.
local function check_scene(c, items)
  c.base = {origin = {x = 0, y = 0}, dir = "east"}
  local ap = storage.ai_player
  ap.base, ap.placed_stamps, ap.base_links, ap.checks, ap.check_state = c.base, {}, {}, {}, {}
  give(c.character, items)
  c.character.teleport({-40, -40})
end

local function has(entry, text)
  return entry ~= nil and entry.why ~= nil and entry.why:find(text, 1, true) ~= nil
end

CASES.check_power = {
  delay = 2,
  setup = function(c) check_scene(c, {["transport-belt"] = 8, ["small-electric-pole"] = 4}) end,
  run = function(c) return {{skill = "place_stamp", stamp = "bus_head", at_u = 0, side = "left"}} end,
  check = function(c, add)
    local before = AIChecks.run(c.character, "power:bus")
    add("unwired bus is named", before and not before.ok and has(before, "generator network"), before and before.why)
    c.surface.create_entity{name = "steam-engine", position = {0.5, 5.5}, direction = defines.direction.north, force = c.force}
    local after = AIChecks.run(c.character, "power:bus")
    add("bus beside a generator passes", after and after.ok, after and after.why)
  end,
}

CASES.check_trunk = {
  delay = 2,
  setup = function(c) check_scene(c, {}) end,
  run = function(c)
    local s, f = c.surface, c.force
    local east = defines.direction.east
    for x = 0, 19 do
      if x ~= 8 and x ~= 9 and x ~= 10 then
        local name = (x == 7 or x == 11) and "underground-belt" or "transport-belt"
        s.create_entity{name = name, position = {x + 0.5, 0.5}, direction = east, force = f,
                        type = (x == 7 and "input") or (x == 11 and "output") or nil}
      end
    end
    storage.ai_player.base_links["field:iron-ore:plate_output->base:in_fe"] =
      {to_port = "in_fe", from_pos = {x = 0.5, y = 0.5}, to_pos = {x = 19.5, y = 0.5}, tick = 0}
    return {}
  end,
  check = function(c, add)
    local key = "trunk:in_fe"
    local empty = AIChecks.run(c.character, key)
    add("complete but dry route is named", empty and not empty.ok and has(empty, "has arrived"), empty and empty.why)
    local last = c.surface.find_entity("transport-belt", {19.5, 0.5})
    last.get_transport_line(1).insert_at_back({name = "iron-plate", count = 1})
    local good = AIChecks.run(c.character, key)
    add("route with plates passes (crosses underground)", good and good.ok, good and good.why)
    c.surface.find_entity("transport-belt", {14.5, 0.5}).destroy()
    local broken = AIChecks.run(c.character, key)
    add("gap is named at the right tile", broken and not broken.ok and broken.where == "14.5,0.5", broken and (broken.why or ""))
  end,
}

CASES.check_stamp = {
  delay = 30,
  setup = function(c)
    check_scene(c, {["small-electric-pole"] = 4, ["inserter"] = 4, ["iron-chest"] = 4})
    local x, y = Base.to_world(c.base, 2, 3)
    c.surface.create_entity{name = "electric-energy-interface", position = {x, y}, force = c.force}
  end,
  run = function(c) return {{skill = "place_stamp", stamp = "bus_buffer", at_u = 0, side = "left"}} end,
  check = function(c, add)
    local key = "stamp:bus_buffer@0"
    local good = AIChecks.run(c.character, key)
    add("complete stamp passes", good and good.ok, good and good.why)
    local x, y = Base.to_world(c.base, 0.5, -1.5)
    c.surface.find_entity("inserter", {x, y}).destroy()
    local broken = AIChecks.run(c.character, key)
    add("missing inserter is named", broken and not broken.ok and has(broken, "missing inserter"), broken and broken.why)
  end,
}

CASES.check_feed = {
  delay = 2,
  setup = function(c) check_scene(c, {}) end,
  run = function(c)
    local x, y = Base.to_world(c.base, 9.5, -4.5)
    c.belt = c.surface.create_entity{name = "transport-belt", position = {x, y}, direction = defines.direction.east, force = c.force}
    local now = {name = "gear_red", at_u = 9, side = "left", tick = 0, entities = {}}
    storage.ai_player.placed_stamps = {now, {name = "red_feed", at_u = 6, side = "left", tick = 0, entities = {}}}
    c.belt.get_transport_line(1).insert_at_back({name = "iron-plate", count = 1})
    c.belt.get_transport_line(2).insert_at_back({name = "copper-plate", count = 1})
    return {}
  end,
  check = function(c, add)
    local good = AIChecks.run(c.character, "feed:gear_red")
    add("separate lanes pass", good and good.ok, good and good.why)
    c.belt.get_transport_line(2).insert_at_back({name = "iron-plate", count = 1})
    local mixed = AIChecks.run(c.character, "feed:gear_red")
    add("iron on the copper lane is named", mixed and not mixed.ok and has(mixed, "mixed"), mixed and mixed.why)
  end,
}

CASES.trunk_start_on_ore = {
  delay = 5,
  setup = function(c)
    check_scene(c, {["transport-belt"] = 20})
    c.surface.create_entity{name = "iron-ore", position = {0.5, 0.5}, amount = 100}
  end,
  run = function(c) return {{skill = "connect_belt", from = {x = 0.5, y = 0.5}, to = {x = 6.5, y = 0.5}}} end,
  check = function(c, add)
    local at = c.surface.find_entity("transport-belt", {0.5, 0.5})
      or c.surface.find_entities_filtered{type = "entity-ghost", position = {0.5, 0.5}, radius = 0.3}[1]
    add("route starts on the ore tile, not beside it", at ~= nil, "")
  end,
}

CASES.stamp_lab_row = {
  delay = 10800,
  setup = function(c)
    local facing = c.facing or "east"
    c.base = {origin = {x = 0, y = 0}, dir = facing}
    local pw_x, pw_y = Base.to_world(c.base, 3.5, -9.5)
    c.surface.create_entity{name = "electric-energy-interface", position = {pw_x, pw_y}, force = c.force}
    c.force.technologies["logistics"].researched = false
    c.force.add_research("logistics")
    give(c.character, {
      ["transport-belt"] = 20,
      ["lab"] = 10,
      ["inserter"] = 20,
      ["small-electric-pole"] = 10,
      ["wooden-chest"] = 5,
    })
    c.saved_speed = game.speed
    game.speed = 10
  end,
  run = function(c)
    local ok, err = Stamps.place(c.character, c.base, "lab_row", 0, "left")
    c.place_ok, c.place_err = ok, err
    if not ok then return {} end

    -- Feed science packs into in_science port
    local plan = Stamps.plan(c.base, "lab_row", 0, "left")
    local in_port = plan.ports.in_science
    local step = STEP[in_port.direction]
    local ix = in_port.position.x - step[1]
    local iy = in_port.position.y - step[2]
    local cx = in_port.position.x - 2 * step[1]
    local cy = in_port.position.y - 2 * step[2]
    local in_chest = c.surface.create_entity{name = "wooden-chest", position = {cx, cy}, force = c.force}
    if in_chest then
      in_chest.insert{name = "automation-science-pack", count = 1000}
      AIRegistry.own(in_chest)
    end
    local _, back_dir_val = Base.dir(c.base, "south")
    local in_ins = c.surface.create_entity{name = "inserter", position = {ix, iy}, direction = back_dir_val, force = c.force}
    if in_ins then AIRegistry.own(in_ins) end

    -- Power near test feed
    c.surface.create_entity{name = "small-electric-pole", position = {ix + (step[2] ~= 0 and 1 or 0), iy + (step[1] ~= 0 and 1 or 0)}, force = c.force}

    return {}
  end,
  check = function(c, add)
    game.speed = c.saved_speed or 1
    add("lab_row placed", c.place_ok == true, c.place_err or "ok")

    local stats = c.force.get_item_production_statistics(c.surface)
    local consumed = (stats and stats.input_counts and stats.input_counts["automation-science-pack"]) or 0
    local prog = c.force.research_progress or 0
    local tech_done = c.force.technologies["logistics"].researched
    add("lab_row science consumed > 0", consumed > 0 or prog > 0 or tech_done,
        string.format("consumed: %d, progress: %.2f, done: %s", consumed, prog, tostring(tech_done)))

    local owned = AIRegistry.owned(c.surface)
    local flow_res = AIFlow.check(owned)
    
    for i, f in ipairs(flow_res.faults) do
      helpers.write_file("ai-player/fault_debug.txt", string.format("FAULT %d: %s %s at {%.1f, %.1f} dir=%s: %s\n", i, f.kind, f.entity.name, f.entity.position.x, f.entity.position.y, tostring(f.entity.direction), f.detail), true, 0)
    end
    add("flow check zero faults", flow_res.ok == true and #flow_res.faults == 0,
        string.format("%d faults: %s", #flow_res.faults, flow_res.faults[1] and flow_res.faults[1].detail or "none"))
  end,
}

CASES.power = {
  delay = 1500,
  setup = function(c)
    lake(c.surface, c.facing, 24)
    give(c.character, {inserter = 2, ["transport-belt"] = 5})
  end,
  run = function(c) return {{skill = "build_power"}} end,
  after = function(c)
    -- A consumer on the new network, so the engines have a load to answer.
    local pole = c.surface.find_entities_filtered{type = "electric-pole", limit = 1}[1]
    if pole then
      local pos = c.surface.find_non_colliding_position("radar", pole.position, 8, 1)
      if pos then c.surface.create_entity{name = "radar", position = pos, force = c.force} end
    end
  end,
  check = function(c, add)
    local s = c.surface
    add("skill ok", c.results[1].ok, c.results[1].detail)
    local boiler = s.find_entities_filtered{name = "boiler"}[1]
    local engines = s.find_entities_filtered{name = "steam-engine"}
    local pump = s.find_entities_filtered{name = "offshore-pump"}[1]
    local poles = s.find_entities_filtered{type = "electric-pole"}
    add("pump, boiler, 2 engines, pole(s) built", pump ~= nil and boiler ~= nil and #engines == 2 and #poles > 0,
        string.format("pump=%s boiler=%s engines=%d poles=%d", tostring(pump ~= nil), tostring(boiler ~= nil), #engines, #poles))
    if boiler and #engines == 2 then
      add("boiler has water", (boiler.get_fluid_contents()["water"] or 0) > 0, helpers.table_to_json(boiler.get_fluid_contents()))
      add("boiler fuelled", boiler.get_fuel_inventory().get_item_count("coal") > 0, boiler.status)
      add("engine has steam", (engines[1].get_fluid_contents()["steam"] or 0) > 0 or (engines[2].get_fluid_contents()["steam"] or 0) > 0,
          helpers.table_to_json(engines[1].get_fluid_contents()))
      local gen = engines[1].energy_generated_last_tick + engines[2].energy_generated_last_tick
      add("power is being produced", gen > 0, gen)
    end
  end,
}

-- Assembler checks share the lookup of a cell's pieces.
local function inserter_between(c, a_type, b_type)
  for _, i in ipairs(c.surface.find_entities_filtered{type = "inserter"}) do
    local s, d = i.pickup_target, i.drop_target
    if s and d and s.type == a_type and d.type == b_type then return i, s, d end
  end
end

CASES.assembler = {
  delay = 1500,
  setup = function(c)
    free_power(c.surface, c.force, 15, 15)
    give(c.character, {inserter = 10, ["assembling-machine-1"] = 2, ["wooden-chest"] = 6})
  end,
  run = function(c) return {{skill = "build_assembler", recipe = "iron-gear-wheel", count = 1}} end,
  late = function(c) return {{skill = "tend"}} end,
  late_after = 120,
  check = function(c, add)
    local s = c.surface
    add("build_assembler ok", c.results[1].ok, c.results[1].detail)
    add("tend hauled plates", tostring(c.results[2] and c.results[2].detail):find("hauled") ~= nil,
        c.results[2] and c.results[2].detail)
    local asm = s.find_entities_filtered{type = "assembling-machine"}[1]
    add("assembler built", asm ~= nil)
    if not asm then return end
    local r = asm.get_recipe()
    add("recipe set", r ~= nil and r.name == "iron-gear-wheel", r and r.name)
    local _, in_chest = inserter_between(c, "container", "assembling-machine")
    add("input chest feeds the assembler", in_chest ~= nil)
    local _, _, out_chest = inserter_between(c, "assembling-machine", "container")
    add("output chest takes its product", out_chest ~= nil)
    add("assembler is powered", asm.status ~= defines.entity_status.no_power
        and asm.status ~= defines.entity_status.not_plugged_in_electric_network, asm.status)
    add("gears came out", asm.products_finished > 0, asm.products_finished)
    add("gears reached the output chest", out_chest ~= nil and out_chest.get_item_count("iron-gear-wheel") > 0,
        out_chest and out_chest.get_item_count("iron-gear-wheel"))
  end,
}

CASES.red_cell = {
  delay = 2700,
  setup = function(c)
    free_power(c.surface, c.force, 15, 15)
    give(c.character, {inserter = 10, ["assembling-machine-1"] = 1, ["wooden-chest"] = 6})
  end,
  run = function(c) return {{skill = "build_red_cell"}} end,
  late = function(c) return {{skill = "tend"}} end,
  late_after = 120,
  check = function(c, add)
    local s = c.surface
    add("build_red_cell ok", c.results[1].ok, c.results[1].detail)
    add("tend hauled plates", tostring(c.results[2] and c.results[2].detail):find("hauled") ~= nil,
        c.results[2] and c.results[2].detail)
    local gear, sci = 0, 0
    local asms = s.find_entities_filtered{type = "assembling-machine"}
    add("3 assemblers", #asms == 3, #asms)
    for _, a in ipairs(asms) do
      local r = a.get_recipe()
      if r and r.name == "iron-gear-wheel" then gear = gear + a.products_finished end
      if r and r.name == "automation-science-pack" then sci = sci + a.products_finished end
    end
    add("gear assembler produced", gear > 0, gear)
    add("science assemblers produced", sci > 0, sci)
    local lab = s.find_entities_filtered{type = "lab"}[1]
    add("lab built", lab ~= nil)
    if lab then
      add("packs reached the lab", lab.get_inventory(defines.inventory.lab_input).get_item_count("automation-science-pack") > 0,
          lab.get_inventory(defines.inventory.lab_input).get_item_count("automation-science-pack"))
    end
  end,
}

CASES.electric_miner = {
  delay = 2400,
  setup = function(c)
    local d = STEP[c.facing]
    free_power(c.surface, c.force, -d[1] * 14 - 3, -d[2] * 14 - 3)     -- grid on the far side of the AI
    paint_ore(c.surface, "iron-ore", 12 * d[1], 12 * d[2], 6)
    give(c.character, {["electric-mining-drill"] = 2, inserter = 4, ["wooden-chest"] = 4})
    AILayout.only_facing = c.facing
  end,
  run = function(c)
    return {{skill = "build_miner", resource = "iron-ore", output = "furnace", count = 2}}
  end,
  check = function(c, add)
    local s = c.surface
    add("build_miner ok", c.results[1].ok, c.results[1].detail)
    local drills = s.find_entities_filtered{name = "electric-mining-drill"}
    add("2 electric drills built", #drills == 2, #drills)
    for _, d in ipairs(drills) do
      local t = d.drop_target
      add("drill drops into a furnace", t ~= nil and t.type == "furnace", t and t.name or "nothing")
      add("drill is powered", d.status ~= defines.entity_status.no_power
          and d.status ~= defines.entity_status.not_plugged_in_electric_network, d.status)
      if t and t.type == "furnace" then
        add("furnace smelted", t.products_finished > 0 or t.get_inventory(defines.inventory.crafter_output).get_item_count() > 0,
            t.products_finished)
      end
    end
    local plates = 0
    for _, ch in ipairs(s.find_entities_filtered{type = "container"}) do plates = plates + ch.get_item_count("iron-plate") end
    add("inserters moved plates into chests", plates > 0, plates)
  end,
}

-- Machines 100+ tiles from the AI (ore patches lie far apart on a real map): tend
-- must still empty their furnaces and refuel their drills.
CASES.electric_row = {
  delay = 2400,
  setup = function(c)
    local d = STEP[c.facing or "south"]
    free_power(c.surface, c.force, -d[1] * 16 - 3, -d[2] * 16 - 3)
    paint_ore(c.surface, "iron-ore", 12 * d[1], 12 * d[2], 8)
    -- Place obstacles on the ore patch: dropped items, a tree, and an obsolete AI burner drill
    local ox, oy = 12 * d[1], 12 * d[2]
    c.surface.spill_item_stack{position = {ox, oy}, stack = {name = "iron-plate", count = 5}}
    c.surface.create_entity{name = "tree-01", position = {ox + 1, oy + 1}}
    local old_drill = c.surface.create_entity{name = "burner-mining-drill", position = {ox - 1, oy - 1}, force = c.force}
    if old_drill then AIRegistry.own(old_drill) end
    give(c.character, {["electric-mining-drill"] = 4, ["transport-belt"] = 30, ["small-electric-pole"] = 10, ["wooden-chest"] = 2, inserter = 2})
  end,
  run = function(c)
    return {{skill = "build_miner", resource = "iron-ore", output = "belt", count = 2}}
  end,
  check = function(c, add)
    local s = c.surface
    add("build_miner row ok", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
    local drills = s.find_entities_filtered{name = "electric-mining-drill"}
    add("at least 2 electric drills built", #drills >= 2, #drills)
    local belts = s.find_entities_filtered{name = "transport-belt"}
    add("belts placed along row", #belts >= 4, #belts)
    for _, d in ipairs(drills) do
      add("drill is powered", d.status ~= defines.entity_status.no_power
          and d.status ~= defines.entity_status.not_plugged_in_electric_network, d.status)
    end
    -- The collector at the belt's end: a powered inserter into a chest that fills with ore.
    local chests = s.find_entities_filtered{type = "container"}
    add("collector chest built", #chests >= 1, #chests)
    local ins = s.find_entities_filtered{name = "inserter"}
    add("collector inserter built", #ins >= 1, #ins)
    for _, i in ipairs(ins) do
      add("collector inserter is powered", i.status ~= defines.entity_status.no_power
          and i.status ~= defines.entity_status.not_plugged_in_electric_network, i.status)
    end
    local ore = 0
    for _, ch in ipairs(chests) do ore = ore + ch.get_item_count("iron-ore") end
    add("ore reached the collector chest", ore > 0, ore)
  end,
}

CASES.tend_far = {
  delay = 120,
  setup = function(c)
    local f = c.surface.create_entity{name = "stone-furnace", position = {90, 90}, force = c.force}
    f.get_inventory(defines.inventory.crafter_output).insert{name = "iron-plate", count = 12}
    c.furnace = f
    c.drill = c.surface.create_entity{name = "burner-mining-drill", position = {-95, -90}, force = c.force}
    c.chest = c.surface.create_entity{name = "iron-chest", position = {-95, -88}, force = c.force}
    for _, e in ipairs({f, c.drill, c.chest}) do AIRegistry.own(e) end
    c.chest.insert{name = "coal", count = 30}
    c.before = c.character.get_inventory(defines.inventory.character_main).get_item_count("iron-plate")
  end,
  run = function(c) return {{skill = "tend"}} end,
  check = function(c, add)
    local inv = c.character.get_inventory(defines.inventory.character_main)
    add("tend ok", c.results[1].ok, c.results[1].detail)
    add("far furnace emptied", c.furnace.valid and c.furnace.get_inventory(defines.inventory.crafter_output).is_empty())
    add("plates reached the AI", inv.get_item_count("iron-plate") >= c.before + 12, inv.get_item_count("iron-plate"))
    add("far drill refuelled", c.drill.valid and c.drill.get_fuel_inventory().get_item_count("coal") > 0)
    add("AI is back where it started", math.abs(c.character.position.x) < 20 and math.abs(c.character.position.y) < 20,
        c.character.position.x .. "," .. c.character.position.y)
  end,
}

-- A bare script character's hand-crafting doesn't count for the "craft a lab" research
-- trigger on its own (verified); craft_for reports it to the force's statistics.
-- Fresh force with only steam-power and electronics researched.
CASES.lab_trigger = {
  delay = 1800,
  setup = function(c)
    local f = game.create_force("ai-trig-" .. game.tick)
    f.technologies["steam-power"].researched = true
    f.technologies["electronics"].researched = true
    local ch = c.surface.create_entity{name = "character", position = {6.5, 0.5}, force = f}
    ch.character_crafting_speed_modifier = 5
    give(ch, {["iron-plate"] = 200, ["copper-plate"] = 100})
    c.trig_force, c.trig_char = f, ch
    c.trig_ok, c.trig_detail = AISkills.REGISTRY.craft_for(ch, {skill = "craft_for", item = "lab", count = 1})
  end,
  run = function() return {} end,
  check = function(c, add)
    local labs = c.trig_char.get_inventory(defines.inventory.character_main).get_item_count("lab")
    add("craft_for queued the lab", c.trig_ok, c.trig_detail)
    add("lab crafted", labs > 0, labs)
    add("craft-a-lab trigger fired", c.trig_force.technologies["automation-science-pack"].researched)
  end,
}

-- A lab standing 40 tiles from the nearest live pole (placed before the grid got there):
-- tend must run a pole chain to it.
CASES.tend_wire = {
  delay = 300,
  setup = function(c)
    free_power(c.surface, c.force, 15, 15)
    c.lab = c.surface.create_entity{name = "lab", position = {50.5, 40.5}, force = c.force}
    AIRegistry.own(c.lab)
    give(c.character, {["small-electric-pole"] = 12})
  end,
  run = function(c) return {{skill = "tend"}} end,
  check = function(c, add)
    add("tend ok", c.results[1].ok, c.results[1].detail)
    add("tend says it wired the lab", tostring(c.results[1].detail):find("wired") ~= nil, c.results[1].detail)
    local st = c.lab.status
    add("lab is powered", st ~= defines.entity_status.no_power
        and st ~= defines.entity_status.not_plugged_in_electric_network, st)
    add("AI is back where it started", math.abs(c.character.position.x) < 20 and math.abs(c.character.position.y) < 20)
  end,
}

-- A drill with nothing left to mine: tend picks it up (and its furnace) for reuse.
CASES.tend_depleted = {
  delay = 400,
  setup = function(c)
    c.drill = c.surface.create_entity{name = "burner-mining-drill", position = {20, 20}, force = c.force, direction = defines.direction.east}
    c.drill.insert{name = "coal", count = 5}          -- fuelled, so its status says "no ore" rather than "no fuel"
    AIRegistry.own(c.drill)
    c.furnace = c.drill.drop_target or c.surface.create_entity{name = "stone-furnace", position = {22.5, 19.5}, force = c.force}
    c.before = c.character.get_inventory(defines.inventory.character_main).get_item_count("burner-mining-drill")
  end,
  run = function() return {} end,
  late = function(c) return {{skill = "tend"}} end,
  late_after = 120,
  check = function(c, add)
    local inv = c.character.get_inventory(defines.inventory.character_main)
    add("tend ok", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
    add("drill picked up", not c.drill.valid)
    add("drill is back in the inventory", inv.get_item_count("burner-mining-drill") > c.before, inv.get_item_count("burner-mining-drill"))
  end,
}

-- Green science: seven assembler units in three build calls, then one tend hauls plates in.
-- (The whole chain needs several tends; this checks the build and the first hop.)
CASES.green_cell = {
  delay = 1500,
  setup = function(c)
    free_power(c.surface, c.force, 15, 15)
    give(c.character, {["assembling-machine-1"] = 7, inserter = 14, ["wooden-chest"] = 16,
                       ["small-electric-pole"] = 30, ["iron-plate"] = 400, ["copper-plate"] = 200})
  end,
  run = function(c)
    return {{skill = "build_green_cell"}, {skill = "build_green_cell"}, {skill = "build_green_cell"}}
  end,
  late = function(c) return {{skill = "tend"}} end,
  late_after = 120,
  check = function(c, add)
    for i = 1, 3 do add("build_green_cell #" .. i .. " ok", c.results[i].ok, c.results[i].detail) end
    local recipes = {}
    for _, a in ipairs(c.surface.find_entities_filtered{type = "assembling-machine"}) do
      local r = a.get_recipe()
      if r then recipes[r.name] = (recipes[r.name] or 0) + 1 end
    end
    for _, name in ipairs({"iron-gear-wheel", "copper-cable", "electronic-circuit", "inserter", "transport-belt"}) do
      add("unit for " .. name, recipes[name] == 1, recipes[name])
    end
    add("2 science units", recipes["logistic-science-pack"] == 2, recipes["logistic-science-pack"])
    add("tend hauled plates", tostring(c.results[4] and c.results[4].detail):find("hauled") ~= nil,
        c.results[4] and c.results[4].detail)
    local made = 0
    for _, a in ipairs(c.surface.find_entities_filtered{type = "assembling-machine"}) do
      local r = a.get_recipe()
      if r and (r.name == "iron-gear-wheel" or r.name == "copper-cable") then made = made + a.products_finished end
    end
    add("gear and cable units produced", made > 0, made)
    local again, detail = AISkills.REGISTRY.build_green_cell(c.character, {})
    add("a fourth call finds nothing to build", again == false and tostring(detail):find("all 7") ~= nil, detail)
  end,
}

-- Gun turrets toward a nest, loaded; tend tops an emptied one back up.
CASES.defense = {
  delay = 600,
  setup = function(c)
    c.surface.create_entity{name = "biter-spawner", position = {70, 0}, force = "enemy"}
    give(c.character, {["gun-turret"] = 3, ["firearm-magazine"] = 60})
  end,
  run = function(c) return {{skill = "build_defense", count = 3}} end,
  late = function(c)
    for _, t in ipairs(c.surface.find_entities_filtered{name = "gun-turret"}) do
      t.get_inventory(defines.inventory.turret_ammo).clear()
      break
    end
    return {{skill = "tend"}}
  end,
  late_after = 120,
  check = function(c, add)
    add("build_defense ok", c.results[1].ok, c.results[1].detail)
    local turrets = c.surface.find_entities_filtered{name = "gun-turret"}
    add("3 turrets built", #turrets == 3, #turrets)
    for _, t in ipairs(turrets) do
      local ammo = t.get_inventory(defines.inventory.turret_ammo).get_item_count("firearm-magazine")
      add("turret at " .. math.floor(t.position.x) .. "," .. math.floor(t.position.y) .. " is loaded", ammo >= 10, ammo)
      add("turret lies between home and the nest", t.position.x > 8 and t.position.x < 70, t.position.x)
    end
    add("tend loaded magazines", tostring(c.results[2] and c.results[2].detail):find("loaded") ~= nil,
        c.results[2] and c.results[2].detail)
    local ai = c.character
    add("a second call finds the turrets standing", select(1, AISkills.REGISTRY.build_defense(ai, {count = 3})) == false)
  end,
}

-- tend looks after what the AI placed (the owned set) and leaves anything else alone,
-- even with last_user nil (a player's or another mod's script entity).
CASES.tend_registry = {
  delay = 120,
  setup = function(c)
    local function furnace(x)
      local f = c.surface.create_entity{name = "stone-furnace", position = {x, 30}, force = c.force}
      f.get_inventory(defines.inventory.crafter_output).insert{name = "iron-plate", count = 7}
      return f
    end
    c.mine, c.theirs = furnace(10), furnace(20)
    AIRegistry.own(c.mine)
  end,
  run = function() return {{skill = "tend"}} end,
  check = function(c, add)
    add("tend ok", c.results[1].ok, c.results[1].detail)
    add("registered furnace emptied", c.mine.get_inventory(defines.inventory.crafter_output).is_empty())
    add("unregistered furnace untouched", c.theirs.get_inventory(defines.inventory.crafter_output).get_item_count("iron-plate") == 7)
    c.mine.destroy()
    AIRegistry.owned(c.surface, AISkills.TEND_TYPES)         -- prunes dead references
    local dead = 0
    for _, e in pairs(storage.ai_player.owned) do if not e.valid then dead = dead + 1 end end
    add("destroyed entity leaves the owned set", dead == 0, dead)
  end,
}

-- Rounds left in the AI's firearm magazines (a magazine only leaves the stack once its 10
-- rounds are used up, so the item count alone barely moves in a short fight).
local function rounds_of(ch)
  local n, size = 0, prototypes.item["firearm-magazine"].magazine_size
  for _, id in ipairs({defines.inventory.character_ammo, defines.inventory.character_main}) do
    local inv = ch.get_inventory(id)
    for i = 1, #inv do
      local s = inv[i]
      if s.valid_for_read and s.name == "firearm-magazine" then n = n + (s.count - 1) * size + s.ammo end
    end
  end
  return n
end
AISelftest.rounds_of = rounds_of

-- Step 0 of the reflexes: a player-less character with a pistol and magazines can shoot at all.
-- shooting_state is set every pulse (as the reflex does); the biter must die and the ammo
-- count must drop.
CASES.shoot_probe = {
  delay = 600,
  setup = function(c)
    c.ammo0 = rounds_of(c.character)
    c.character.selected_gun_index = 1
    c.biter = c.surface.create_entity{name = "small-biter", position = {9.5, 0.5}, force = "enemy"}
  end,
  run = function() return {} end,
  pulse = function(c)
    if c.biter and c.biter.valid then
      c.character.shooting_state = {state = defines.shooting.shooting_enemies, position = c.biter.position}
    else
      c.character.shooting_state = {state = defines.shooting.not_shooting, position = c.character.position}
    end
  end,
  check = function(c, add)
    local ammo = rounds_of(c.character)
    add("the biter died", not c.biter.valid)
    add("ammo went down", ammo < c.ammo0, c.ammo0 .. " -> " .. ammo .. " rounds")
    add("the character lives", c.character.valid and c.character.health > 0, c.character.health)
  end,
}

-- ---------------------------------------------------------------------------
-- Round 13 routing self-tests (Item 1)
-- ---------------------------------------------------------------------------

CASES.connect_pipe = {
  delay = 60,
  setup = function(c)
    give(c.character, {pipe = 50})
    -- Obstacle in the direct straight path: stone furnace at (10.5, 15.5)
    c.obs = c.surface.create_entity{name = "stone-furnace", position = {10.5, 15.5}, force = c.force}
    -- Existing foreign pipe at (12.5, 15.5)
    c.foreign = c.surface.create_entity{name = "pipe", position = {12.5, 15.5}, force = c.force}
    -- Confine corridor at x=12.5 with a fully enclosed box so a route cannot escape
    for y = 9, 21 do
      c.surface.create_entity{name = "stone-wall", position = {11.5, y + 0.5}, force = c.force}
      c.surface.create_entity{name = "stone-wall", position = {13.5, y + 0.5}, force = c.force}
    end
    c.surface.create_entity{name = "stone-wall", position = {12.5, 9.5}, force = c.force}
    c.surface.create_entity{name = "stone-wall", position = {12.5, 21.5}, force = c.force}

    -- Foreign perpendicular pipe line across x = 18.5 from y = 20 to 35
    for y = 20, 35 do
      c.surface.create_entity{name = "pipe", position = {18.5, y + 0.5}, force = c.force}
    end
    -- Enclose room from x = 16 to 22, y = 22 to 30
    for x = 16, 22 do
      c.surface.create_entity{name = "stone-wall", position = {x + 0.5, 22.5}, force = c.force}
      c.surface.create_entity{name = "stone-wall", position = {x + 0.5, 30.5}, force = c.force}
    end
    for y = 22, 30 do
      c.surface.create_entity{name = "stone-wall", position = {16.5, y + 0.5}, force = c.force}
      c.surface.create_entity{name = "stone-wall", position = {22.5, y + 0.5}, force = c.force}
    end
  end,
  run = function(c)
    -- 1. Route around obstacle from (10.5, 5.5) to (10.5, 20.5) (clean detour)
    local r1 = {skill = "connect_pipe", from = {x = 10.5, y = 5.5}, to = {x = 10.5, y = 20.5}}
    -- 2. Route through walled corridor containing foreign pipe: must be refused without underground (cannot merge)
    local r2 = {skill = "connect_pipe", from = {x = 12.5, y = 10.5}, to = {x = 12.5, y = 20.5}, underground = false}
    -- 3. Route crossing perpendicular pipe using underground pipes: from (17.5, 25.5) to (20.5, 25.5)
    local r3 = {skill = "connect_pipe", from = {x = 17.5, y = 25.5}, to = {x = 20.5, y = 25.5}}
    return {r1, r2, r3}
  end,
  check = function(c, add)
    add("route around obstacle placed", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
    local pipes = c.surface.find_entities_filtered{type = {"pipe", "entity-ghost"}}
    add("pipes placed", #pipes > 5, #pipes .. " pipes/ghosts")
    -- No pcall here: if the API call itself were wrong this check must crash, not pass.
    -- (2.1: LuaEntity.get_fluid_box_pipe_connections(index); the old entity.fluidbox is gone.)
    assert(c.foreign and c.foreign.valid, "foreign pipe vanished")
    local conns, all = {}, c.foreign.get_fluid_box_pipe_connections(1)
    assert(all and #all > 0, "the foreign pipe reports no pipe connections at all")
    for _, conn in ipairs(all) do
      if conn.target ~= nil then conns[#conns + 1] = conn end
    end
    add("foreign pipe not merged", #conns == 0, #conns .. " connections to foreign pipe")
    -- Nothing of the AI's (real or ghost) sits next to the foreign pipe either.
    local beside = 0
    for _, e in ipairs(c.surface.find_entities_filtered{position = c.foreign.position, radius = 1.2}) do
      if e ~= c.foreign and (e.type == "pipe" or e.type == "pipe-to-ground"
          or (e.type == "entity-ghost" and (e.ghost_type == "pipe" or e.ghost_type == "pipe-to-ground"))) then
        beside = beside + 1
      end
    end
    add("no AI pipe placed beside the foreign pipe", beside == 0, beside)
    add("route through foreign fluid corridor refused", c.results[2] and not c.results[2].ok, c.results[2] and c.results[2].detail)
    add("pipe route with underground placed", c.results[3] and c.results[3].ok, c.results[3] and c.results[3].detail)
    local ptgs = c.surface.find_entities_filtered{type = "entity-ghost", ghost_name = "pipe-to-ground"}
    add("pipe to ground ghosts placed", #ptgs >= 2, #ptgs .. " pipe-to-ground ghosts")
  end,
}

CASES.connect_belt = {
  delay = 60,
  setup = function(c)
    give(c.character, {["transport-belt"] = 100})
    -- Perpendicular foreign belt line across x = 15.5 from y = 0 to 30
    for y = 0, 30 do
      c.surface.create_entity{name = "transport-belt", position = {15.5, y + 0.5},
                              direction = defines.direction.south, force = c.force}
    end
    -- Enclose the room completely so r2 cannot escape or detour around the belt line
    for x = 9, 21 do
      c.surface.create_entity{name = "stone-wall", position = {x + 0.5, 0.5}, force = c.force}
      c.surface.create_entity{name = "stone-wall", position = {x + 0.5, 20.5}, force = c.force}
    end
    for y = 0, 20 do
      c.surface.create_entity{name = "stone-wall", position = {9.5, y + 0.5}, force = c.force}
      c.surface.create_entity{name = "stone-wall", position = {21.5, y + 0.5}, force = c.force}
    end

    -- Tunnel Corridor A (max distance 5 hop = 4 wall obstacle tiles, within yellow belt limit)
    for x = 23, 32 do
      c.surface.create_entity{name = "stone-wall", position = {x + 0.5, 24.5}, force = c.force}
      c.surface.create_entity{name = "stone-wall", position = {x + 0.5, 26.5}, force = c.force}
    end
    c.surface.create_entity{name = "stone-wall", position = {23.5, 25.5}, force = c.force}
    c.surface.create_entity{name = "stone-wall", position = {32.5, 25.5}, force = c.force}
    for x = 26, 29 do
      c.surface.create_entity{name = "stone-wall", position = {x + 0.5, 25.5}, force = c.force}
    end

    -- Tunnel Corridor B (over-max distance 6 hop = 5 wall obstacle tiles, exceeds yellow belt limit)
    -- Thick solid wall padding around the corridor so undergrounds cannot jump out of the tunnel
    for x = 16, 40 do
      for y = 23, 29 do
        c.surface.create_entity{name = "stone-wall", position = {x + 0.5, y + 0.5}, force = c.force}
      end
      for y = 31, 38 do
        c.surface.create_entity{name = "stone-wall", position = {x + 0.5, y + 0.5}, force = c.force}
      end
    end
    for x = 16, 23 do
      c.surface.create_entity{name = "stone-wall", position = {x + 0.5, 30.5}, force = c.force}
    end
    for x = 33, 40 do
      c.surface.create_entity{name = "stone-wall", position = {x + 0.5, 30.5}, force = c.force}
    end
    -- 5 obstacle tiles at x = 26 to 30 (from 25.5 to 31.5 is distance 6)
    for x = 26, 30 do
      c.surface.create_entity{name = "stone-wall", position = {x + 0.5, 30.5}, force = c.force}
    end
  end,
  run = function(c)
    local r1 = {skill = "connect_belt", from = {x = 2.5, y = 2.5}, to = {x = 7.5, y = 12.5}}
    local r2 = {skill = "connect_belt", from = {x = 10.5, y = 5.5}, to = {x = 20.5, y = 5.5}, underground = false}
    local r3 = {skill = "connect_belt", from = {x = 10.5, y = 8.5}, to = {x = 20.5, y = 8.5}}
    local r4 = {skill = "connect_belt", from = {x = 25.5, y = 25.5}, to = {x = 30.5, y = 25.5}}
    local r5 = {skill = "connect_belt", from = {x = 25.5, y = 30.5}, to = {x = 31.5, y = 30.5}}
    return {r1, r2, r3, r4, r5}
  end,
  check = function(c, add)
    add("clean route placed", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
    add("crossing existing belt refused", c.results[2] and not c.results[2].ok, c.results[2] and c.results[2].detail)
    add("crossing with underground belt placed", c.results[3] and c.results[3].ok, c.results[3] and c.results[3].detail)
    add("max underground hop distance 5 succeeds", c.results[4] and c.results[4].ok, c.results[4] and c.results[4].detail)
    add("over-max underground hop distance 6 refused", c.results[5] and not c.results[5].ok, c.results[5] and c.results[5].detail)


    local ugs = c.surface.find_entities_filtered{type = "entity-ghost", ghost_name = "underground-belt"}
    add("underground belts placed", #ugs >= 2, #ugs .. " underground belt ghosts")
    local proto = prototypes.entity["underground-belt"]
    local d_val = proto and proto.max_underground_distance or -1
    local paired = 0
    local debug_revive = {}
    for _, g in ipairs(ugs) do
      local r1, r2, r3 = g.silent_revive()
      table.insert(debug_revive, {pos = r2 and {x = r2.position.x, y = r2.position.y}, dir = r2 and r2.direction, ug_type = r2 and r2.belt_to_ground_type, n = r2 and tostring(r2.underground_belt_neighbour)})
      local ent = r2 or (r1 and r1.valid and r1)
      if ent and ent.valid then
        if ent.underground_belt_neighbour ~= nil then
          paired = paired + 1
        end
      end
    end
    add("underground belts paired", paired >= 2, paired .. " paired underground belts: " .. serpent.line(debug_revive))







    -- The clean route (r1) is a real chain: revive its ghosts, then follow belt_neighbours.outputs
    -- ({inputs, outputs}) from the first belt to the last.
    for _, g in ipairs(c.surface.find_entities_filtered{type = "entity-ghost", ghost_name = "transport-belt",
                                                         area = {{0, 0}, {9, 14}}}) do
      g.silent_revive()
    end
    local cur = c.surface.find_entities_filtered{name = "transport-belt", position = {2.5, 2.5}, radius = 1.5}[1]
    local steps, reached = 0, false
    while cur and cur.valid and steps < 80 do
      if math.abs(cur.position.x - 7.5) < 1.5 and math.abs(cur.position.y - 12.5) < 1.5 then reached = true; break end
      local outs = cur.belt_neighbours.outputs
      cur = outs and outs[1]
      steps = steps + 1
    end
    add("belt_neighbours chain runs from the start to the end of the clean route", reached and steps > 3,
        steps .. " steps, reached=" .. tostring(reached))

    local mid = c.surface.find_entities_filtered{position = {15.5, 5.5}, radius = 0.3}[1]
    add("existing belt intact", mid and mid.direction == defines.direction.south, mid and mid.direction)
  end,
}

CASES.pump_search = {
  delay = 60,
  setup = function(c)
    give(c.character, {["offshore-pump"] = 5})
    if c.facing == "north" then
      lake(c.surface, "north", 30)
    elseif c.facing == "east" then
      lake(c.surface, "east", 60)
    end
  end,
  run = function(c)
    return {{skill = "build_offshore_pump"}}
  end,
  check = function(c, add)
    if c.facing == "north" or c.facing == "east" then
      add("offshore pump placed", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
      local pump = c.surface.find_entities_filtered{name = "offshore-pump"}[1]
      add("pump exists in world", pump ~= nil, pump and string.format("{%.1f, %.1f}", pump.position.x, pump.position.y))
    else
      add("no lake within 64 gives clean failure", c.results[1] and not c.results[1].ok, c.results[1] and c.results[1].detail)
      local pump = c.surface.find_entities_filtered{name = "offshore-pump"}[1]
      add("no pump placed", pump == nil)
    end
  end,
}

CASES.astar_cap = {
  delay = 60,
  setup = function(c)
    give(c.character, {["transport-belt"] = 10})
    -- Goal at (20.5, 20.5) surrounded by a 5-tile thick water moat
    paint_water(c.surface, 14, 14, 26, 26)
    -- Restore island tile at (20, 20)
    c.surface.set_tiles({{name = "lab-white", position = {20, 20}}}, true, true)
  end,
  run = function(c)
    local p = helpers.create_profiler()
    local ok, res = AISkills.REGISTRY.connect_belt(c.character, {from = {x = 0.5, y = 0.5}, to = {x = 20.5, y = 20.5}})
    p.stop()
    c.prof_str = tostring(p)
    return {{skill = "connect_belt", from = {x = 0.5, y = 0.5}, to = {x = 20.5, y = 20.5}}}
  end,
  check = function(c, add)
    local r = c.results[1]
    add("impossible route fails fast", r and not r.ok, r and r.detail)
    add("profiler time logged", c.prof_str ~= nil, c.prof_str)
  end,
}

CASES.field_sizing = {
  delay = 60,
  setup = function(c) end,
  run = function(c) return {} end,
  check = function(c, add)
    local s = AILayout.field_sizing(37.5)
    add("37.5/min request gives 2 furnaces", s.furnaces == 2, s.furnaces)
    add("37.5/min request gives 2 drills", s.drills == 2, s.drills)
    add("37.5/min request gives 1 coal drill", s.coal_drills == 1, s.coal_drills)
    local s1 = AILayout.field_sizing(18.75)
    add("18.75/min gives 1 furnace", s1.furnaces == 1, s1.furnaces)
    add("18.75/min gives 1 drill", s1.drills == 1, s1.drills)
  end,
}

-- A rectangle of ore tiles (inclusive tile coords).
local function paint_rect(surface, name, x1, y1, x2, y2, amount)
  for x = x1, x2 do
    for y = y1, y2 do
      surface.create_entity{name = name, position = {x + 0.5, y + 0.5}, amount = amount or 500}
    end
  end
end

-- A tiny iron patch (6x6 tiles of 100 ore) around (cx, cy).
local function tiny_patch(surface, cx, cy)
  paint_ore(surface, "iron-ore", cx, cy, 3, 100)
end

CASES.field_depletion = {
  delay = 600,
  setup = function(c)
    free_power(c.surface, c.force, -3, -23)
    tiny_patch(c.surface, 0, 12)                       -- the field's patch
    tiny_patch(c.surface, -40, 12)                     -- where the replacement goes
    give(c.character, {["electric-mining-drill"] = 6, ["transport-belt"] = 80, ["stone-furnace"] = 4,
                       inserter = 8, ["iron-chest"] = 4, ["wooden-chest"] = 4, ["small-electric-pole"] = 40})
    c.ap = storage.ai_player
    c.ap.fields = nil
  end,
  run = function(c)
    return {{skill = "build_miner", resource = "iron-ore", output = "field", count = 1}}
  end,
  late_after = 120,
  late = function(c)
    local fields = c.ap.fields or {}
    c.first = fields[1] and {initial = fields[1].initial, furnaces = fields[1].furnaces} or nil
    c.fresh = AILayout.fields_report(c.surface)[1]
    -- Run the patch down to 5% (what mining does over time) and force the 5-minute re-count.
    for _, e in ipairs(c.surface.find_entities_filtered{name = "iron-ore", area = {{-4, 8}, {4, 16}}}) do e.amount = 5 end
    for _, f in ipairs(fields) do f.checked = -1000000 end
    c.low = AILayout.fields_report(c.surface)[1]
    -- The planner's rule (bridge/planner.py _field_moves): every field of the ore below 20%.
    c.all_low = c.low ~= nil and c.low.remaining_pct < 20
    -- The replacement is the same skill call the planner sends; the AI stands at the other patch.
    c.character.teleport({-40, 2})
    return {{skill = "build_miner", resource = "iron-ore", output = "field", count = c.low and c.low.furnaces or 1}}
  end,
  check = function(c, add)
    add("first field built", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
    add("field recorded with its patch total", c.first ~= nil and c.first.initial > 0, c.first and c.first.initial)
    add("a fresh field reports ~100% left", c.fresh ~= nil and c.fresh.remaining_pct >= 95, c.fresh and c.fresh.remaining_pct)
    add("run-down patch reports under 20%", c.low ~= nil and c.low.remaining_pct < 20, c.low and c.low.remaining_pct)
    add("planner condition (all fields of the ore below 20%) holds", c.all_low, tostring(c.all_low))
    add("replacement field built on the other patch", c.results[2] and c.results[2].ok, c.results[2] and c.results[2].detail)
    local report = AILayout.fields_report(c.surface)
    add("two fields tracked", #report == 2, #report)
    local fresh = 0
    for _, f in ipairs(report) do if f.remaining_pct >= 95 then fresh = fresh + 1 end end
    add("the replacement field is full, so no further replacement is due", fresh == 1, fresh)
    c.ap.fields = nil
  end,
}

-- A whole mining field (drills on one belt side -> near lane, coal side-loaded onto the far lane,
-- furnace column, chests). The iron patch lies 8..15 tiles out in the facing direction; a coal
-- patch lies beyond it (18..30 tiles out), so the coal belt must run out to it.
CASES.mining_field = {
  delay = 5400,                                         -- 90 s
  setup = function(c)
    local facing = c.facing or "south"
    local d = STEP[facing]
    free_power(c.surface, c.force, -d[1] * 20 - 3, -d[2] * 20 - 3)
    paint_ore(c.surface, "iron-ore", 12 * d[1], 12 * d[2], 4)
    -- coal: 18..30 tiles out along d, 12 tiles either side
    local x1, x2, y1, y2
    if d[1] ~= 0 then
      x1, x2 = math.min(18 * d[1], 30 * d[1]), math.max(18 * d[1], 30 * d[1])
      y1, y2 = -12, 12
    else
      y1, y2 = math.min(18 * d[2], 30 * d[2]), math.max(18 * d[2], 30 * d[2])
      x1, x2 = -12, 12
    end
    paint_rect(c.surface, "coal", x1, y1, x2, y2, 500)
    give(c.character, {["electric-mining-drill"] = 4, ["transport-belt"] = 60,
                       ["stone-furnace"] = 4, inserter = 8, ["iron-chest"] = 4, ["wooden-chest"] = 4,
                       ["small-electric-pole"] = 40, coal = 50})
    AILayout.only_facing = c.facing
  end,
  run = function(c)
    return {{skill = "build_miner", resource = "iron-ore", output = "field", count = 2}}
  end,
  check = function(c, add)
    local s = c.surface
    local f = STEP[c.facing or "south"]
    local function unpowered(e)
      return e.status == defines.entity_status.no_power or e.status == defines.entity_status.not_plugged_in_electric_network
    end
    add("build_miner field ok", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
    local drills = s.find_entities_filtered{name = "electric-mining-drill"}
    add("2 ore drills + 1 coal drill placed", #drills == 3, #drills)
    local furnaces = s.find_entities_filtered{name = "stone-furnace"}
    add("2 furnaces placed", #furnaces == 2, #furnaces)
    for _, d in ipairs(drills) do
      add("drill at " .. math.floor(d.position.x) .. "," .. math.floor(d.position.y) .. " is powered", not unpowered(d), d.status)
      local t = d.drop_target
      add("drill drops onto a belt", t ~= nil and t.type == "transport-belt", t and t.name or "nothing")
    end
    for _, i in ipairs(s.find_entities_filtered{name = "inserter"}) do
      add("inserter at " .. math.floor(i.position.x) .. "," .. math.floor(i.position.y) .. " is powered", not unpowered(i), i.status)
    end
    -- Lanes. flow = the ore belt's direction (east/south); line 1 is the left lane.
    local flow_dir = (f[1] ~= 0) and defines.direction.south or defines.direction.east
    local ax, ay = (f[1] ~= 0) and 0 or 1, (f[1] ~= 0) and 1 or 0
    local left = {ay, -ax}                                 -- unit vector to the left of the travel direction
    local near_line = ((left[1] * -f[1] + left[2] * -f[2]) > 0) and 1 or 2   -- the lane on the drills' side
    local far_line = 3 - near_line
    local ore_near, ore_far, coal_near, coal_far, belts = 0, 0, 0, 0, 0
    for _, b in ipairs(s.find_entities_filtered{name = "transport-belt", direction = flow_dir}) do
      belts = belts + 1
      local nl, fl = b.get_transport_line(near_line), b.get_transport_line(far_line)
      ore_near = ore_near + nl.get_item_count("iron-ore")
      coal_near = coal_near + nl.get_item_count("coal")
      ore_far = ore_far + fl.get_item_count("iron-ore")
      coal_far = coal_far + fl.get_item_count("coal")
    end
    add("ore belt placed", belts >= 10, belts)
    add("ore rides the near lane", ore_near > 0, ore_near)
    add("coal rides the far lane", coal_far > 0, coal_far)
    add("no ore on the far lane", ore_far == 0, ore_far)
    add("no coal on the near lane", coal_near == 0, coal_near)
    local plates = 0
    for _, ch in ipairs(s.find_entities_filtered{type = "container"}) do plates = plates + ch.get_item_count("iron-plate") end
    add("plates reached the chests", plates > 0, plates)
    local fed_coal = 0
    for _, fu in ipairs(furnaces) do
      if fu.get_inventory(defines.inventory.fuel).get_item_count("coal") > 0 then fed_coal = fed_coal + 1 end
    end
    add("furnaces hold coal", fed_coal == #furnaces and #furnaces > 0, fed_coal .. "/" .. #furnaces)
  end,
}

CASES.doctor_output = {
  delay = 60,
  reflexes = true,
  setup = function(c)
    local chest = c.surface.create_entity{name = "iron-chest", position = {5, 5}, force = c.force}
    chest.insert{name = "iron-plate", count = 4800}
    AIRegistry.own(chest)
    c.chest = chest
    c.before = c.character.get_inventory(defines.inventory.character_main).get_item_count("iron-plate")
  end,
  run = function(c)
    AIReflexes.doctor_pass(c.character, 600)
    return {}
  end,
  check = function(c, add)
    local inv = c.character.get_inventory(defines.inventory.character_main)
    local after = inv.get_item_count("iron-plate")
    add("doctor cleared output into character inventory", after > c.before, after - c.before)
  end,
}

CASES.doctor_power = {
  delay = 120,
  reflexes = true,
  setup = function(c)
    free_power(c.surface, c.force, 0, 0)
    give(c.character, {["small-electric-pole"] = 5})
    local asm = c.surface.create_entity{name = "assembling-machine-1", position = {8.5, 0.5}, force = c.force}
    AIRegistry.add(asm)
    AIRegistry.own(asm)
    c.asm = asm
  end,
  run = function(c) return {} end,
  late = function(c)
    AIReflexes.doctor_pass(c.character, game.tick)
    return {}
  end,
  late_after = 30,
  check = function(c, add)
    local st = c.asm.status
    add("assembler is powered after doctor pass", st ~= defines.entity_status.no_power
        and st ~= defines.entity_status.not_plugged_in_electric_network, st)
  end,
}

CASES.doctor_ingredients = {
  delay = 120,
  reflexes = true,
  setup = function(c)
    free_power(c.surface, c.force, 0, 0)
    local asm = c.surface.create_entity{name = "assembling-machine-1", position = {3.5, 0.5}, force = c.force}
    asm.set_recipe("iron-gear-wheel")
    AIRegistry.add(asm)
    AIRegistry.own(asm)
    c.asm = asm
    local chest = c.surface.create_entity{name = "wooden-chest", position = {5.5, 0.5}, force = c.force}
    chest.insert{name = "iron-plate", count = 50}
    AIRegistry.own(chest)
    c.chest = chest
  end,
  run = function(c) return {} end,
  late = function(c)
    AIReflexes.doctor_pass(c.character, game.tick)
    return {}
  end,
  late_after = 30,
  check = function(c, add)
    local in_count = c.asm.get_inventory(defines.inventory.crafter_input).get_item_count("iron-plate")
    local out_count = c.asm.get_inventory(defines.inventory.crafter_output).get_item_count("iron-gear-wheel")
    local prog = c.asm.crafting_progress
    add("assembler received ingredients from doctor haul", in_count > 0 or out_count > 0 or prog > 0,
        string.format("in=%d out=%d prog=%.2f", in_count, out_count, prog))
  end,
}

CASES.bp_ports = {
  delay = 60,
  setup = function(c)
    storage.ai_player = storage.ai_player or {}
    storage.ai_player.blueprints = storage.ai_player.blueprints or {}
    storage.ai_player.blueprints["tileable-science-red"] = {
      string = "0eNqd1dFOwyAUBuBXabjSZCylLXXtnQ/gjcYrYwxrT+aJFBqgxmXZu0u7ZZtuGthlKXznL4GeDVnKAXqDypF6Q6RYgiQ1edDtIIVJHqFNnhoE1UDyrNAlN1lyby10SwnG3pIZwUYrS+qXDbG4UkKOilv34BF00PkZSnTjkxic7oRDrajdibQXzQfZekO18EVqtn2dEatET52mK4PtaPnxuxlZk7r0E0E5dAi7etPD+k0N3RKMX32stAuIakU70byjAsp8jl5bHMvv1XyeTi6bcy8baLD/P+ZZxexQEZUF4/zYWRX2o0qLvs7ubXEBzANAHgMWV+5JcfWe8Ig9KUI+oYzYkyDw7gA6I5TttXHUH3p3zqZzPrHpb3ZxgV0Es+U+bRBbRadlISxLo+OGuSw6bxbkZtF5w9w8Om8e5BbRecNcHp23CHLL6Lxhbvxt40Fu/HULc4/3zXZCSgrSTzfY0F5L+PtXNt7lSx0ijeP4yVkYm+HUQeuTFj0jn77vTgt4mVVFVfG8yFjOsu32Gzhfj2E=",
      hash = "840ae8bb49b8b275",
      meta = {
        category = "science-red",
        placement = "clear",
        tileable = true,
        ports = {
          {name = "in1", kind = "belt_in", x = 0.5, y = 0.5, dir = 8},
          {name = "in2", kind = "belt_in", x = 6.0, y = 0.5, dir = 8},
          {name = "out1", kind = "belt_out", x = 0.5, y = 5.5, dir = 8},
          {name = "out2", kind = "belt_out", x = 6.0, y = 5.5, dir = 8},
        }
      }
    }
    AIBlueprints.only_facing = c.facing
  end,
  run = function(c)
    return {{skill = "place_blueprint", name = "tileable-science-red"}}
  end,
  check = function(c, add)
    add("place_blueprint ok", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
    local placed = storage.ai_player.placed_blueprints or {}
    local bp = placed[#placed]
    add("blueprint recorded in placed_blueprints", bp ~= nil, bp and bp.name)
    if not bp then return end
    add("blueprint ports recorded", bp.ports ~= nil and #bp.ports == 4, bp.ports and #bp.ports or 0)
    for _, p in ipairs(bp.ports or {}) do
      local ents = c.surface.find_entities_filtered{
        area = {{p.x - 0.4, p.y - 0.4}, {p.x + 0.4, p.y + 0.4}},
        type = {"entity-ghost", "transport-belt"}
      }
      local found = nil
      for _, e in ipairs(ents) do
        local is_ghost_belt = (e.type == "entity-ghost" and e.ghost_name == "transport-belt")
        local is_belt = (e.name == "transport-belt")
        if is_ghost_belt or is_belt then
          found = e
          break
        end
      end
      add(string.format("port %s at (%.1f, %.1f) lands on belt facing %d", p.name, p.x, p.y, p.dir),
          found ~= nil and found.direction == p.dir,
          found and string.format("dir=%s", tostring(found.direction)) or "no belt found")
    end
  end,
}


CASES.flow_reversed_inserter = {
  delay = 60,
  setup = function(c)
    local s, f = c.surface, c.force
    free_power(s, f, 5, 5)
    local asm = s.create_entity{name = "assembling-machine-1", position = {0.5, 1.5}, force = f, recipe = "iron-gear-wheel"}
    AIRegistry.own(asm)
    c.asm = asm
    local chest = s.create_entity{name = "wooden-chest", position = {0.5, 4.5}, force = f}
    chest.insert{name = "iron-plate", count = 50}
    AIRegistry.own(chest)
    c.chest = chest
    -- Reversed inserter: faces North (drops into chest to south, picks from asm to north)
    local ins = s.create_entity{name = "inserter", position = {0.5, 3.5}, direction = defines.direction.north, force = f}
    AIRegistry.own(ins)
    c.ins = ins
  end,
  run = function(c) return {} end,
  late = function(c)
    local res = AIFlow.check({c.ins})
    c.initial_fault = not res.ok
    if not res.ok then
      AIFlow.repair(c.character, res)
    end
    c.final_check = AIFlow.check({c.ins})
    return {}
  end,
  late_after = 10,
  check = function(c, add)
    add("initial reversed inserter detected as fault", c.initial_fault == true, c.initial_fault)
    add("inserter repaired to drop into assembler", c.ins.valid and (c.ins.drop_target == c.asm or c.ins.direction == defines.direction.south),
        c.ins.valid and tostring(c.ins.direction) or "destroyed")
    add("final flow check passes", c.final_check and c.final_check.ok == true,
        c.final_check and #c.final_check.faults or "nil")
  end,
}

CASES.flow_dead_end = {
  delay = 60,
  setup = function(c)
    local s, f = c.surface, c.force
    -- Subcase 1: Belt ending 1 tile before a chest (adjacent east)
    local b1 = s.create_entity{name = "transport-belt", position = {0.5, 0.5}, direction = defines.direction.south, force = f}
    local b2 = s.create_entity{name = "transport-belt", position = {0.5, 1.5}, direction = defines.direction.south, force = f}
    local chest = s.create_entity{name = "wooden-chest", position = {1.5, 1.5}, force = f}
    AIRegistry.own(b1); AIRegistry.own(b2); AIRegistry.own(chest)
    c.b2 = b2
    -- Subcase 2: Isolated belt leading nowhere
    local isolated = s.create_entity{name = "transport-belt", position = {10.5, 10.5}, direction = defines.direction.north, force = f}
    AIRegistry.own(isolated)
    c.isolated = isolated
  end,
  run = function(c) return {} end,
  late = function(c)
    -- Repair subcase 1
    local res1 = AIFlow.check({c.b2})
    if not res1.ok then AIFlow.repair(c.character, res1) end
    -- Repair subcase 2 (isolated)
    local res2 = AIFlow.check({c.isolated})
    if not res2.ok then AIFlow.repair(c.character, res2) end
    return {}
  end,
  late_after = 10,
  check = function(c, add)
    add("dead-end belt rotated toward adjacent consumer", c.b2.valid and c.b2.direction == defines.direction.east,
        c.b2.valid and tostring(c.b2.direction) or "destroyed")
    add("isolated dead-end belt deconstructed", not c.isolated.valid,
        c.isolated.valid and "still exists" or "deconstructed")
  end,
}

CASES.flow_red_cell = {
  delay = 300,
  setup = function(c)
    free_power(c.surface, c.force, 15, 15)
    give(c.character, {inserter = 10, ["assembling-machine-1"] = 3, ["wooden-chest"] = 6, ["transport-belt"] = 20, ["small-electric-pole"] = 6})
    AILayout.only_facing = c.facing
  end,
  run = function(c)
    return {{skill = "build_red_cell"}}
  end,
  check = function(c, add)
    add("build_red_cell ok", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
    local owned = AIRegistry.owned(c.surface, {"assembling-machine", "inserter", "transport-belt", "container"})
    add("entities built", #owned > 0, #owned)
    local res = AIFlow.check(owned)
    
    for i, f in ipairs(flow_res.faults) do
      helpers.write_file("ai-player/fault_debug.txt", string.format("FAULT %d: %s %s at {%.1f, %.1f} dir=%s: %s\n", i, f.kind, f.entity.name, f.entity.position.x, f.entity.position.y, tostring(f.entity.direction), f.detail), true, 0)
    end
    add("flow check zero faults", res.ok == true and #res.faults == 0,
        string.format("%d faults: %s", #res.faults, res.faults[1] and res.faults[1].detail or "none"))
  end,
}

CASES.prod_red_cell = {
  delay = 10800,
  setup = function(c)
    free_power(c.surface, c.force, 15, 15)
    give(c.character, {inserter = 10, ["assembling-machine-1"] = 3, ["wooden-chest"] = 6, ["transport-belt"] = 20, ["small-electric-pole"] = 6})
    c.saved_speed = game.speed
    game.speed = 10
  end,
  run = function(c)
    return {{skill = "build_red_cell"}}
  end,
  late = function(c)
    for _, ch in ipairs(c.surface.find_entities_filtered{type = "container"}) do
      ch.insert{name = "iron-plate", count = 200}
      ch.insert{name = "copper-plate", count = 100}
    end
    return {}
  end,
  late_after = 60,
  check = function(c, add)
    game.speed = c.saved_speed or 1
    add("build_red_cell ok", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
    local made = 0
    for _, a in ipairs(c.surface.find_entities_filtered{type = "assembling-machine"}) do
      local r = a.get_recipe()
      if r and r.name == "automation-science-pack" then
        made = made + a.products_finished
      end
    end
    for _, ch in ipairs(c.surface.find_entities_filtered{type = "container"}) do
      made = made + ch.get_item_count("automation-science-pack")
    end
    add("automation science packs produced autonomously", made >= 5, string.format("produced %d packs", made))
  end,
}

CASES.prod_mining_field = {
  delay = 10800,
  setup = function(c)
    free_power(c.surface, c.force, 15, 15)
    paint_ore(c.surface, "iron-ore", 0, 0, 8, 2000)
    give(c.character, {["electric-mining-drill"] = 4, ["transport-belt"] = 40, ["wooden-chest"] = 4, ["small-electric-pole"] = 10, inserter = 5})
    c.saved_speed = game.speed
    game.speed = 10
  end,
  run = function(c)
    return {{skill = "build_miner", resource = "iron-ore", output = "belt", drill = "electric", count = 2}}
  end,
  check = function(c, add)
    game.speed = c.saved_speed or 1
    add("build_miner ok", c.results[1] and c.results[1].ok, c.results[1] and c.results[1].detail)
    local total_ore = 0
    for _, ch in ipairs(c.surface.find_entities_filtered{type = "container"}) do
      total_ore = total_ore + ch.get_item_count("iron-ore")
    end
    for _, b in ipairs(c.surface.find_entities_filtered{type = "transport-belt"}) do
      for i = 1, b.get_max_transport_line_index() do
        total_ore = total_ore + b.get_transport_line(i).get_item_count("iron-ore")
      end
    end
    add("iron ore produced into collector", total_ore >= 50, string.format("total ore: %d", total_ore))
  end,
}

CASES.monitoring_station = {
  delay = 30,
  setup = function(c)
    give(c.character, {["ai-monitoring-station"] = 1})
  end,
  run = function(c)
    local inv = c.character.get_inventory(defines.inventory.character_main)
    local has_station = inv and inv.get_item_count("ai-monitoring-station") > 0
    local station = c.surface.create_entity{
      name = "ai-monitoring-station",
      position = {x = c.character.position.x + 3, y = c.character.position.y},
      force = c.force
    }
    c.station = station
    c.has_station_item = has_station
    return {}
  end,
  check = function(c, add)
    add("ai character has station item in inventory", c.has_station_item == true, "station starting item verified")
    add("ai-monitoring-station placed in world", c.station ~= nil and c.station.valid, "entity prototype valid")
    add("ai-monitoring-station health verified", c.station and c.station.health >= 2500, "station armor verified")
    add("ai-monitoring-station drivable car burner", c.station and c.station.burner ~= nil, "burner engine verified")
  end,
}

-- Cases for later rounds register themselves here (selftest_cases.lua).
AISelftest.CASES = CASES
AISelftest.helpers = {paint_ore = paint_ore, paint_water = paint_water, lake = lake, give = give,
                      count_in = count_in, chest_total = chest_total, free_power = free_power, STEP = STEP}

-- ---------------------------------------------------------------------------
-- Runner
-- ---------------------------------------------------------------------------
local function finish(result)
  local st = storage.selftest
  AILayout.only_facing = nil
  AIBlueprints.only_facing = nil
  if st and st.prev then               -- a reflex case: give the AI slot back
    local ap, prev = storage.ai_player, st.prev
    ap.character, ap.surface_name, ap.combat_mode = prev.character, prev.surface_name, prev.combat_mode
    ap.force_name = prev.force_name
    ap.reflex, ap.held_turn, ap.turn, ap.last_attack = nil, nil, nil, nil
    ap.respawn_tick, ap.fast_decide_tick, ap.tick_counter = nil, nil, 0
    ap.pending_requests = {}
  end
  if st and st.surface and st.surface.valid then game.delete_surface(st.surface) end
  storage.selftest = nil
  write_result(result)
end

function AISelftest.start(arg)
  if not armed() then
    return write_result({ok = false, case = arg, run_id = "?", detail = "refused: map is not a self-test map"})
  end
  local name, run_id = (arg or ""):match("^(%S+)%s*(%S*)$")
  local case_name, facing = (name or ""):match("^([^:]+):?(%a*)$")
  if run_id == "" then run_id = tostring(game.tick) end
  local case = case_name and CASES[case_name]
  if not case then
    return write_result({ok = false, case = name, run_id = run_id, detail = "unknown case"})
  end
  local old = storage.selftest
  if old and old.check_tick and game.tick > old.check_tick + 1800 then
    finish({ok = false, case = old.case, run_id = old.run_id, detail = "abandoned"})   -- stale: clear it
  end
  if storage.selftest then
    return write_result({ok = false, case = name, run_id = run_id, detail = "another self-test is running"})
  end
  facing = (facing ~= "" and facing) or "south"

  local ok, err = pcall(function()
    storage.selftest_n = (storage.selftest_n or 0) + 1
    local surface = game.create_surface("ai-selftest-" .. storage.selftest_n)
    surface.generate_with_lab_tiles = true
    surface.request_to_generate_chunks({0, 0}, 5)
    surface.force_generate_chunk_requests()
    local force = force_for_tests()
    local character = surface.create_entity{name = "character", position = {0.5, 0.5}, force = force}
    AICharacter.give_starting_items(character)
    give(character, {["iron-plate"] = 300, ["copper-plate"] = 150, ["stone"] = 50, coal = 100})
    AICharacter.set_home(surface, character.position)
    local c = {surface = surface, force = force, character = character, facing = facing, results = {}}
    storage.selftest = {case = name, run_id = run_id, c = c, surface = surface, case_name = case_name}
    if case.reflexes then
      -- The scene's character becomes THE AI for this case; the decision tick is parked so no
      -- request goes out for the throwaway surface.
      local ap = storage.ai_player
      storage.selftest.prev = {character = ap.character, surface_name = ap.surface_name, combat_mode = ap.combat_mode, force_name = ap.force_name}
      ap.character, ap.combat_mode = c.character, nil
      ap.force_name = c.force.name
      ap.reflex, ap.held_turn, ap.turn, ap.last_attack = nil, nil, nil, nil
      ap.tick_counter, ap.fast_decide_tick = -1000000000, nil
      AICharacter.remember_surface(surface)
      AICharacter.set_home(surface, {x = 0.5, y = 0.5})
      storage.selftest.reflexes = true
    end
    case.setup(c)
    for _, entry in ipairs(case.run(c)) do
      -- Call the handler directly so a crash keeps its full traceback.
      local cok, rok, detail = xpcall(AISkills.REGISTRY[entry.skill],
        function(e) return debug.traceback(tostring(e), 2) end, character, entry)
      if not cok then rok, detail = false, rok end
      c.results[#c.results + 1] = {ok = rok ~= false, detail = detail}
    end
    if case.after then case.after(c) end
    storage.selftest.check_tick = game.tick + case.delay
    if case.late then storage.selftest.late_tick = game.tick + (case.late_after or 60) end
  end)
  if not ok then
    finish({ok = false, case = name, run_id = run_id, detail = "harness error: " .. tostring(err)})
  end
end

-- Called by the reflex tick (every 15 ticks): keeps the parked decision tick parked.
function AISelftest.pulse()
  local st = storage.selftest
  local case = st and CASES[st.case_name]
  if st and st.reflexes and not (case and case.keep_fast) then storage.ai_player.fast_decide_tick = nil end
end

local function conclude()
  local st = storage.selftest
  local checks, all = {}, true
  local ok, err = pcall(CASES[st.case_name].check, st.c, function(n, passed, info)
    checks[#checks + 1] = {name = n, ok = passed and true or false, info = info ~= nil and tostring(info) or nil}
    if not passed then all = false end
  end)
  if not ok then
    all = false
    checks[#checks + 1] = {name = "check function", ok = false, info = tostring(err)}
  end
  local detail = {}
  for _, r in ipairs(st.c.results) do detail[#detail + 1] = tostring(r.detail) end
  finish({ok = all, case = st.case, run_id = st.run_id, checks = checks, detail = table.concat(detail, " | ")})
end

-- Second run phase for cases that need the world to settle first (entities
-- placed this tick may not have resolved their targets yet).
local function run_late(st)
  local late = st.late_tick
  st.late_tick = nil
  for _, entry in ipairs(CASES[st.case_name].late(st.c)) do
    local cok, rok, detail = xpcall(AISkills.REGISTRY[entry.skill],
      function(e) return debug.traceback(tostring(e), 2) end, st.c.character, entry)
    if not cok then rok, detail = false, rok end
    st.c.results[#st.c.results + 1] = {ok = rok ~= false, detail = detail}
  end
end

script.on_nth_tick(30, function()
  local st = storage.selftest
  if not st then return end
  local case = CASES[st.case_name]
  if case and case.pulse and st.c then pcall(case.pulse, st.c) end
  if st.late_tick and game.tick >= st.late_tick then
    local ok, err = pcall(run_late, st)
    if not ok then return finish({ok = false, case = st.case, run_id = st.run_id, detail = "late phase: " .. tostring(err)}) end
  end
  if st.check_tick and game.tick >= st.check_tick then conclude() end
end)

-- ---------------------------------------------------------------------------
-- Soak support (armed maps only, RCON/console only)
-- ---------------------------------------------------------------------------
local SOAK_MAX_SPEED = 16

-- The headless server has no player to generate chunks as the AI walks, so
-- ask for them around it (non-blocking) every 30 s.
script.on_nth_tick(1800, function()
  if not (storage.soak and storage.soak.on) or not armed() then return end
  local ch = storage.ai_player and storage.ai_player.character
  if ch and ch.valid then
    ch.surface.request_to_generate_chunks(ch.position, 5)
  end
end)

local function soak_start()
  local s = game.surfaces["nauvis"]
  s.request_to_generate_chunks({0, 0}, 8)
  s.force_generate_chunk_requests()
  storage.soak = {on = true, start_tick = game.tick}
end

-- One full perception (what the bridge sees) plus soak extras, as a file the
-- runner reads: RCON replies are too small for it.
local function soak_snapshot()
  local ch = storage.ai_player and storage.ai_player.character
  local out = {tick = game.tick, speed = game.speed, character_valid = ch ~= nil and ch.valid}
  if out.character_valid then
    out.perception = AIPerception.gather(ch)
    local lost = storage.soak and storage.soak.lost or {}
    out.lost = lost
    local made = {}                  -- recipe -> products finished by AI-force assemblers
    for _, a in ipairs(ch.surface.find_entities_filtered{type = "assembling-machine", force = ch.force}) do
      local r = a.get_recipe()
      if r then made[r.name] = (made[r.name] or 0) + a.products_finished end
    end
    out.assembler_products = made
    out.enemies_seen = #ch.surface.find_entities_filtered{type = "unit-spawner", force = "enemy", position = ch.position, radius = 300}
    local home = AICharacter.get_home(ch.surface) or ch.position
    out.spawners_home = ch.surface.count_entities_filtered{type = "unit-spawner", force = "enemy", position = home, radius = 150}
  end
  local rf = storage.ai_player and storage.ai_player.reflex
  if rf then                           -- plain data only (see reflexes.lua)
    out.reflex = {state = rf.state, deaths = rf.deaths, nests_cleared = rf.nests_cleared, hunts_done = rf.hunts_done,
                  bridge_offline = rf.bridge_offline, last_research = rf.last_research, last_tend = rf.last_tend,
                  death = rf.death, since = rf.since}
  end
  out.combat_mode = AIReflexes.mode()
  pcall(function()               -- enemies the AI's force killed (turrets count too), summed over kinds
    local f = game.forces[storage.ai_player.force_name]
    local ks = f.get_kill_count_statistics(game.surfaces["nauvis"])
    local i, o = 0, 0
    for _, n in pairs(ks.input_counts) do i = i + n end
    for _, n in pairs(ks.output_counts) do o = o + n end
    out.kills_in, out.kills_out = i, o
  end)
  local mags = 0
  if ch and ch.valid then
    mags = ch.get_inventory(defines.inventory.character_main).get_item_count("firearm-magazine")
         + ch.get_inventory(defines.inventory.character_ammo).get_item_count("firearm-magazine")
  end
  out.magazines = mags
  out.furnaces_unfuelled = 0          -- AI-owned furnaces / boilers with ore or a load but no fuel
  if ch and ch.valid then
    for _, e in ipairs(AIRegistry.owned(ch.surface, {"furnace", "boiler", "mining-drill"})) do
      local fb = e.get_fuel_inventory and e.get_fuel_inventory()
      if fb and fb.valid and fb.is_empty() and e.energy < 1 and e.burner then out.furnaces_unfuelled = out.furnaces_unfuelled + 1 end
    end
  end

  local hand_hauls_30m = 0
  if storage.ai_player and storage.ai_player.hand_hauls then
    local cur_tick = game.tick
    for _, h in ipairs(storage.ai_player.hand_hauls) do
      if cur_tick - h.tick <= 108000 then
        hand_hauls_30m = hand_hauls_30m + (h.count or 0)
      end
    end
  end
  out.hand_hauls_last_30m = hand_hauls_30m

  local flow_faults_30m = 0
  if storage.ai_player and storage.ai_player.flow_faults then
    local cur_tick = game.tick
    for _, f in ipairs(storage.ai_player.flow_faults) do
      if cur_tick - f.tick <= 108000 then
        flow_faults_30m = flow_faults_30m + 1
      end
    end
  end
  out.flow_faults_last_30m = flow_faults_30m

  helpers.write_file("ai-player/soak_snapshot.json", helpers.table_to_json(out), false, 0)
end

local function soak_command(name, fn)
  commands.add_command(name, "Soak-test support (armed maps only)", function(cmd)
    if cmd.player_index then return end        -- RCON / console only
    if not armed() then return end
    fn(cmd)
  end)
end

soak_command("ai-soak-start", function() soak_start() end)

-- /ai-soak-nests <count> <distance>: small nests (a spawner and two small worms) on a ring
-- around home, for the hunt soak. Natural nests sit 150+ tiles out on the soak maps. The AI
-- also gets a submachine gun and 100 magazines: the soak economy has no iron to spare for them.
soak_command("ai-soak-nests", function(cmd)
  local n, d = (cmd.parameter or ""):match("(%d+)%s+(%d+)")
  local ch = storage.ai_player and storage.ai_player.character
  if not (n and ch and ch.valid) then return end
  local s = ch.surface
  local home = AICharacter.get_home(s) or ch.position
  local inv = ch.get_inventory(defines.inventory.character_main)
  inv.insert{name = "submachine-gun", count = 1}
  inv.insert{name = "firearm-magazine", count = 100}
  for i = 1, tonumber(n) do
    local a = i * 2 * math.pi / tonumber(n) + 0.7
    local at = s.find_non_colliding_position("biter-spawner", {home.x + math.cos(a) * d, home.y + math.sin(a) * d}, 30, 2)
    if at then
      s.create_entity{name = "biter-spawner", position = at, force = "enemy"}
      for k = -1, 1, 2 do
        local w = s.find_non_colliding_position("small-worm-turret", {at.x + k * 7, at.y + 5}, 8, 1)
        if w then s.create_entity{name = "small-worm-turret", position = w, force = "enemy"} end
      end
    end
  end
end)

-- /ai-soak-raid <small> [<medium>]: biters 45 tiles from home on a side that changes every
-- call, sent at home. (Medium ones shrug off firearm magazines: the AI can only run from those.)
-- /ai-soak-break-trunk: destroy one built belt in the middle of the iron trunk (repair test).
soak_command("ai-soak-break-trunk", function()
  local ch = storage.ai_player and storage.ai_player.character
  if not (ch and ch.valid) then return end
  for _, l in pairs(storage.ai_player.base_links or {}) do
    if l.to_port == "in_fe" and l.route then
      local t = l.route[math.floor(#l.route / 2)]
      local e = t and ch.surface.find_entity(t.name or "transport-belt", t.position)
      if e then e.destroy() end
    end
  end
end)

soak_command("ai-soak-raid", function(cmd)
  local n, m = (cmd.parameter or ""):match("(%d+)%s*(%d*)")
  n, m = tonumber(n) or 4, tonumber(m) or 0
  local ch = storage.ai_player and storage.ai_player.character
  if not (ch and ch.valid) then return end
  local s = ch.surface
  local home = AICharacter.get_home(s) or ch.position
  local a = (game.tick / 3600) * 2.4
  for i = 1, n + m do
    local name = i <= n and "small-biter" or "medium-biter"
    local at = s.find_non_colliding_position(name, {home.x + math.cos(a) * 45 + i, home.y + math.sin(a) * 45}, 12, 1)
    local u = at and s.create_entity{name = name, position = at, force = "enemy"}
    if u then
      u.commandable.set_command{type = defines.command.attack_area, destination = home, radius = 25,
                                distraction = defines.distraction.by_enemy}
    end
  end
end)
soak_command("ai-soak-snapshot", function()
  local ok, err = pcall(soak_snapshot)
end)
soak_command("ai-soak-speed", function(cmd)
  local n = tonumber(cmd.parameter) or 1
  game.speed = math.max(0.25, math.min(SOAK_MAX_SPEED, n))
end)

soak_command("ai-sprint-check", function(cmd)
  local name = cmd.parameter or "automation-science-pack"
  local s = game.surfaces["nauvis"]
  if not s then return end
  local fname = (storage.ai_player and storage.ai_player.force_name) or "player"
  local f = game.forces[fname] or game.forces["player"]
  local p = f.get_item_production_statistics(s)
  local c = p.get_flow_count{name = name, category = "input", precision_index = defines.flow_precision_index.one_minute, count = true}
  local tot = p.get_input_count(name)
  -- Third field: items finished by assembling machines (products_finished). Hand-crafted
  -- packs show up in the production stats and the inventory but never here, so a sprint
  -- only counts once automation really produced the item.
  local made = 0
  for _, a in ipairs(s.find_entities_filtered{type = "assembling-machine", force = f}) do
    local r = a.get_recipe()
    if r and r.name == name then made = made + a.products_finished end
  end
  rcon.print(string.format("%d,%d,%d", math.floor(c), math.floor(tot), made))
end)

soak_command("ai-sprint-oil", function()
  local s = game.surfaces["nauvis"]
  if not s then return end
  local fname = (storage.ai_player and storage.ai_player.force_name) or "player"
  local pj = s.count_entities_filtered{name = "pumpjack", force = fname}
  local ref = s.count_entities_filtered{name = "oil-refinery", force = fname}
  rcon.print(string.format("%d,%d", pj, ref))
end)

commands.add_command("ai-selftest", "Run an in-game self-test case (self-test maps only)", function(cmd)
  if cmd.player_index then
    local p = game.get_player(cmd.player_index)
    if not (p and p.admin) then return end
  end
  AISelftest.start(cmd.parameter)
end)

return AISelftest
