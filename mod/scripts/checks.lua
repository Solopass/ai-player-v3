-- Checks that prove a build works, not just that it was placed (Round 22).
--
-- storage.ai_player.checks[key] = {ok, why, where, since_tick, built_tick, fresh}
--   why:   plain words, names the exact fault
--   where: "x,y" of the fault when there is one
--   fresh: still inside the grace period after the build (not a failure yet)
--
-- AIChecks.scan() runs once a second at most CHECKS_PER_PASS checks, round-robin. The build book
-- reads the results through perception.checks. Does nothing until a base frame exists.

local Base = require("scripts.baseplan")

AIChecks = {}

local CHECKS_PER_PASS = 2
local GRACE_TICKS = 5400         -- 90 s for ghosts to be built and the first plates to arrive
local CELL_WINDOW = 10800        -- gear_red must have finished something in the last 3 minutes
local WALK_LIMIT = 400
local STEP = {[defines.direction.north] = {0, -1}, [defines.direction.east] = {1, 0},
              [defines.direction.south] = {0, 1}, [defines.direction.west] = {-1, 0}}
local PLATE_FOR_PORT = {in_fe = "iron-plate", in_cu = "copper-plate"}
local BELT_TYPES = {"transport-belt", "underground-belt", "splitter"}

local status_names
local function status_name(s)
  if not status_names then
    status_names = {}
    for name, v in pairs(defines.entity_status) do status_names[v] = name end
  end
  return status_names[s] or tostring(s)
end

local function pos_str(p) return string.format("%.1f,%.1f", p.x, p.y) end

local function checks_table()
  local ap = storage.ai_player
  ap.checks = ap.checks or {}
  ap.check_state = ap.check_state or {}
  return ap.checks
end

local function belt_at(surface, pos)
  return surface.find_entities_filtered{type = BELT_TYPES, position = pos, radius = 0.3, limit = 1}[1]
end

local function line_items(belt, i)
  local names = {}
  for _, it in pairs(belt.get_transport_line(i).get_contents()) do names[it.name] = true end
  return names
end

local function stamp_record(name, at_u)
  for i = #(storage.ai_player.placed_stamps or {}), 1, -1 do
    local s = storage.ai_player.placed_stamps[i]
    if s.name == name and (at_u == nil or s.at_u == at_u) then return s end
  end
end

local function machines_of(record, typ)
  local out = {}
  for _, e in ipairs(record and record.entities or {}) do
    if e.valid and e.type == typ then out[#out + 1] = e end
  end
  return out
end

-- Walk a belt route from `from` to `to`. Returns true, or false, why, where (the first gap).
local function walk_route(surface, from, to)
  local cur = belt_at(surface, from)
  if not cur then return false, "no belt at the route start", pos_str(from) end
  for _ = 1, WALK_LIMIT do
    if math.abs(cur.position.x - to.x) < 0.6 and math.abs(cur.position.y - to.y) < 0.6 then return true end
    local nxt
    if cur.type == "underground-belt" and cur.belt_to_ground_type == "input" then
      nxt = cur.underground_belt_neighbour
      if not nxt then return false, "underground belt has no exit", pos_str(cur.position) end
    else
      nxt = cur.belt_neighbours.outputs[1]
    end
    if not nxt then
      local d = STEP[cur.direction] or {0, 0}
      local gap = {x = cur.position.x + d[1], y = cur.position.y + d[2]}
      local ghost = surface.find_entities_filtered{type = "entity-ghost", position = gap, radius = 0.3, limit = 1}[1]
      return false, (ghost and "unbuilt ghost in the belt route at " or "gap in the belt route at ") .. pos_str(gap),
        pos_str(gap)
    end
    cur = nxt
  end
  return false, "belt route longer than the walk limit", pos_str(cur.position)
end

local CHECK = {}

function CHECK.power(character)
  local base = storage.ai_player.base
  if AISkills.is_powered_at(character.surface, character.force, base.origin) then return true end
  return false, "bus not on generator network", pos_str(base.origin)
end

function CHECK.trunk(character, port)
  local link
  for _, l in pairs(storage.ai_player.base_links or {}) do
    if l.to_port == port and l.to_pos then link = l end
  end
  if not link then
    -- Linked by a save from before routes were stored: nothing to walk, so don't stall on it.
    for _, l in pairs(storage.ai_player.base_links or {}) do
      if l.to_port == port then return true end
    end
    return false, "no trunk recorded for " .. port
  end
  local ok, why, where = walk_route(character.surface, link.from_pos, link.to_pos)
  if not ok then return false, why, where end

  local state = storage.ai_player.check_state
  local plate = PLATE_FOR_PORT[port]
  local key = "seen:" .. port
  if not state[key] then
    local belt = belt_at(character.surface, link.to_pos)
    if belt then
      for i = 1, 2 do
        local names = line_items(belt, i)
        if names[plate] then state[key] = true end
        for name in pairs(names) do
          if name ~= plate then return false, "wrong item on the trunk: " .. name, pos_str(link.to_pos) end
        end
      end
    end
  end
  if not state[key] then return false, "route is complete but no " .. plate .. " has arrived", pos_str(link.to_pos) end
  return true
end

function CHECK.stamp(character, name, at_u)
  local rec = stamp_record(name, at_u)
  if not rec then return false, "stamp not placed" end
  local plan = Stamps.plan(storage.ai_player.base, name, at_u, rec.side)
  if not plan then return false, "stamp has no plan" end
  local surface = character.surface
  for _, item in ipairs(plan.place) do
    local e = surface.find_entities_filtered{name = item.name, position = item.position, radius = 0.6, limit = 1}[1]
    if not e then return false, "missing " .. item.name .. " at " .. pos_str(item.position), pos_str(item.position) end
    if (e.type == "inserter" or e.type == "assembling-machine" or e.type == "lab")
       and (e.status == defines.entity_status.no_power or e.status == defines.entity_status.not_plugged_in_anywhere) then
      return false, e.name .. " has no power at " .. pos_str(item.position), pos_str(item.position)
    end
  end
  return true
end

function CHECK.feed(character)
  local wx, wy = Base.to_world(storage.ai_player.base, 9 + 0.5, -4.5)
  local belt = belt_at(character.surface, {x = wx, y = wy})
  if not belt then return false, "no feed belt at gear_red's first tile", pos_str({x = wx, y = wy}) end
  local a, b = line_items(belt, 1), line_items(belt, 2)
  local function describe(t) local n = {} for k in pairs(t) do n[#n + 1] = k end table.sort(n) return table.concat(n, "+") end
  local both = function(t) return t["iron-plate"] and t["copper-plate"] end
  if both(a) or both(b) or (next(a) and next(a) == next(b)) then
    return false, string.format("feed lanes mixed: %s | %s", describe(a), describe(b)), pos_str({x = wx, y = wy})
  end
  return true
end

function CHECK.cell(character)
  local rec = stamp_record("gear_red", 9)
  local machines = machines_of(rec, "assembling-machine")
  if #machines == 0 then return false, "no gear_red machines" end
  local total, full = 0, false
  for _, m in ipairs(machines) do
    total = total + m.products_finished
    if m.status == defines.entity_status.full_output then full = true end
  end
  local state = storage.ai_player.check_state
  local c = state.cell or {count = 0, tick = 0}
  if total > c.count then c = {count = total, tick = game.tick} end
  state.cell = c
  if full or (c.tick > 0 and game.tick - c.tick <= CELL_WINDOW) then return true end
  for _, m in ipairs(machines) do
    if m.status ~= defines.entity_status.working then
      local r = m.get_recipe()
      return false, string.format("%s is %s", r and r.name or m.name, status_name(m.status)), pos_str(m.position)
    end
  end
  return false, "gear_red has produced nothing recently"
end

function CHECK.labs(character)
  local rec = stamp_record("lab_row", 23)
  local labs = machines_of(rec, "lab")
  if #labs == 0 then return false, "no labs in lab_row" end
  for _, lab in ipairs(labs) do
    local inv = lab.get_inventory(defines.inventory.lab_input)
    if lab.status == defines.entity_status.working or (inv and not inv.is_empty()) then return true end
  end
  return false, "no lab has science packs (first lab " .. status_name(labs[1].status) .. ")", pos_str(labs[1].position)
end

function CHECK.coal(character)
  local surface = character.surface
  local drills = 0
  for _, d in ipairs(AIRegistry.owned(surface, {"mining-drill"})) do
    if d.valid and AISkills.drill_resource(d) == "coal" then drills = drills + 1 end
  end
  if drills == 0 then return false, "no coal drills" end
  for _, b in ipairs(AIRegistry.owned(surface, {"boiler"})) do
    local fuel = b.valid and b.get_fuel_inventory()
    if fuel and fuel.get_item_count("coal") > 0 then return true end
  end
  return false, "boilers are out of coal"
end

-- Which checks apply right now: key -> {fn, arg1, arg2, built_tick}.
local function applicable()
  local ap = storage.ai_player
  local out = {}
  if not ap.base then return out end
  local stamps = {}
  for _, s in ipairs(ap.placed_stamps or {}) do
    stamps[s.name] = s
    out[string.format("stamp:%s@%d", s.name, s.at_u)] = {fn = CHECK.stamp, a = s.name, b = s.at_u, built = s.tick}
  end
  if stamps.bus_head then out["power:bus"] = {fn = CHECK.power, built = stamps.bus_head.tick} end
  for _, l in pairs(ap.base_links or {}) do
    if PLATE_FOR_PORT[l.to_port] then
      out["trunk:" .. l.to_port] = {fn = CHECK.trunk, a = l.to_port, built = l.tick}
    end
  end
  if stamps.gear_red and stamps.red_feed then
    out["feed:gear_red"] = {fn = CHECK.feed, built = math.max(stamps.gear_red.tick, stamps.red_feed.tick)}
  end
  if stamps.gear_red then out["cell:gear_red"] = {fn = CHECK.cell, built = stamps.gear_red.tick} end
  if stamps.lab_row then out["labs:lab_row"] = {fn = CHECK.labs, built = stamps.lab_row.tick} end
  out["coal:supply"] = {fn = CHECK.coal, built = stamps.bus_head and stamps.bus_head.tick or 0}
  return out
end

--- Run one check now. Returns its stored result (nil when the key doesn't apply).
function AIChecks.run(character, key)
  local spec = applicable()[key]
  if not spec then return nil end
  local checks = checks_table()
  local ok, why, where = spec.fn(character, spec.a, spec.b)
  local prev = checks[key]
  local since = (prev and prev.ok == (ok == true)) and prev.since_tick or game.tick
  local built = spec.built or 0
  local entry = {
    ok = ok == true, why = why, where = where, since_tick = since, built_tick = built,
    fresh = ok ~= true and game.tick - built < GRACE_TICKS,
    -- Latched: a later stall (research ends, science backs up) must not send the book backwards.
    ever_ok = ok == true or (prev ~= nil and prev.ever_ok == true),
    repairs = (storage.ai_player.check_state.repairs or {})[key] or 0,
  }
  checks[key] = entry
  return entry
end

--- A repair was attempted for `key`: count it (the build book stops at 3) and re-check soon.
function AIChecks.note_repair(key)
  checks_table()
  local state = storage.ai_player.check_state
  state.repairs = state.repairs or {}
  state.repairs[key] = (state.repairs[key] or 0) + 1
  AIChecks.recheck(key)
end

--- Check `key` on the next scan, ahead of the round-robin (used right after a repair).
function AIChecks.recheck(key)
  checks_table()
  local q = storage.ai_player.check_state.front or {}
  q[#q + 1] = key
  storage.ai_player.check_state.front = q
end

function AIChecks.scan()
  local character = AICharacter.get_character()
  if not (character and character.valid) then return end
  local base = storage.ai_player.base
  if base and base.surface and base.surface ~= character.surface.name then return end  -- AI is off-planet
  checks_table()
  local state = storage.ai_player.check_state
  local keys = {}
  for k in pairs(applicable()) do keys[#keys + 1] = k end
  if #keys == 0 then return end
  table.sort(keys)
  for _ = 1, CHECKS_PER_PASS do
    local key
    if state.front and #state.front > 0 then
      key = table.remove(state.front, 1)
    else
      state.cursor = ((state.cursor or 0) % #keys) + 1
      key = keys[state.cursor]
    end
    AIChecks.run(character, key)
  end
end

return AIChecks
