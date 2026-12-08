-- test/unit/arc_pages_test.lua
-- The arc's rings on each page (lib/arc/main.lua, voice.lua, seq.lua,
-- fx.lua, lfo.lua, buffer.lua, scenes.lua): mappings, sweeps, whole-step
-- rings, MAIN's ALT rings and drawing
-- Run alone: lua test/run.lua arc_pages

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, find_upvalue, local_value, next_frame = h.load_strata, h.find_upvalue, h.local_value, h.next_frame
local finish_startup, PAGE_TITLES, show_page = h.finish_startup, h.PAGE_TITLES, h.show_page
local read_lua_sources, hint_text = h.read_lua_sources, h.hint_text

-- The angle a whole-step position ring's fill ends at for fraction
-- (arc_ring_fill_position): LED 1 is the first position, the other 63 LEDs
-- the range
local function position_angle(fraction)
  return (1 + fraction * 63) / 64 * math.pi * 2
end

test("arc rings follow the page; MAIN mapping unchanged", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  context.arc.turn(1, 1, 20); assert_true(params:get("master_density") > 1.0, "ring 1 density on MAIN")
  -- rings drawn (with at least one segment) on each page: SETUP none;
  -- a position ring at its first position is a segment over LED 1 (SEQ's
  -- rings, SCENES ring 1, VOICE's type row, #1952's round 1); BUFFER's
  -- scan ring (bipolar, at 0) lights one LED without a segment; MOD's
  -- four macros
  local expected_rings = { MAIN = 4, VOICE = 4, SEQ = 4, FX = 4, LFO = 4, MOD = 4, BUFFER = 3, SCENES = 4, SETUP = 0, IO = 4 }
  for page = 1, #PAGE_TITLES do
    show_page(page); arc_redraw()
    local drawn = 0
    for ring in pairs(device.segments) do
      assert_true(ring >= 1 and ring <= 4, "ring " .. tostring(ring) .. " exists (" .. PAGE_TITLES[page] .. ")")
      drawn = drawn + 1
    end
    assert_equal(drawn, expected_rings[PAGE_TITLES[page]], PAGE_TITLES[page] .. " rings drawn")
  end
end)

test("every arc ring lights all 64 LEDs at its maximum, about half at half, none at its minimum", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local function set_fraction(param_id, fraction)
    local spec = params:lookup_param(param_id).controlspec
    if spec then
      params:set(param_id, spec:map(fraction))
    else
      local minval, maxval = param_range(param_id)
      params:set(param_id, util.linlin(0, 1, minval, maxval, fraction))
    end
  end
  local function lit(ring)
    local count = 0
    for led = 1, 64 do
      if device:get_led(ring, led) > 0 then count = count + 1 end
    end
    return count
  end
  local function check(page, ring_params, where)
    show_page(page)
    for ring, param_id in pairs(ring_params) do
      local label = where .. " ring " .. ring .. " (" .. param_id .. ")"
      set_fraction(param_id, 1); arc_redraw()
      assert_equal(lit(ring), 64, label .. " at maximum")
      set_fraction(param_id, 0.5); arc_redraw()
      assert_true(math.abs(lit(ring) - 32) <= 1, label .. " at half lights about 32, got " .. lit(ring))
      set_fraction(param_id, 0); arc_redraw()
      assert_equal(lit(ring), 0, label .. " at minimum")
    end
  end
  local voice = local_value("selected_voice")
  check("MAIN", { "master_density", main_param_id(voice),
             "v" .. voice .. "_grain_size", "v" .. voice .. "_grain_density" }, "MAIN")
  check("FX", { "filter_freq", "filter_res", "delay_time", "delay_mix" }, "FX")
  -- rings 1-3 the depths of the window's three LFOs (LFOs 1-3 with LFO 1
  -- selected), ring 4 the selected LFO's rate
  local lfo = {}
  for n = 1, 3 do lfo[n] = "strata_lfo" .. n .. "_depth" end
  local selected_lfo = local_value("selected_lfo")
  lfo[4] = "strata_lfo" .. selected_lfo .. "_rate"
  check("LFO", lfo, "LFO")
  -- in clocked mode ring 4 shows the division: an option param with an even
  -- number of divisions has no middle index, so only its ends are checked
  params:set("strata_lfo" .. selected_lfo .. "_mode", 2)
  local clocked_id = "strata_lfo" .. selected_lfo .. "_division"
  local _, slowest_rate = param_range(clocked_id)
  params:set(clocked_id, slowest_rate); arc_redraw()
  assert_equal(lit(4), 64, "LFO ring 4 (" .. clocked_id .. ") at maximum")
  -- a whole-step ring: the first division lights LED 1 (#1952)
  params:set(clocked_id, 1); arc_redraw()
  assert_equal(lit(4), 1, "LFO ring 4 (" .. clocked_id .. ") at minimum")
  check("BUFFER", { "v" .. voice .. "_buf_pos", "v" .. voice .. "_loop_start", "v" .. voice .. "_loop_length" }, "BUFFER")
end)

test("MAIN rings 1, 3 and 4 are drawn from the param spec, like the other rings", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  show_page("MAIN")
  local voice = local_value("selected_voice")
  local function lit(ring)
    local count = 0
    for _, level in ipairs(device.segments[ring].leds) do
      if level > 0 then count = count + 1 end
    end
    return count
  end
  local rings = { [1] = "master_density", [3] = "v" .. voice .. "_grain_size", [4] = "v" .. voice .. "_grain_density" }
  for ring, param_id in pairs(rings) do
    local param = params:lookup_param(param_id)
    -- a different range: a ring with its own hardcoded range would not follow
    param.controlspec = controlspec.new(0, 10, "lin", 0.01, 5)
    for _, value in ipairs({0, 2.5, 5, 7.5, 10}) do
      params:set(param_id, value); arc_redraw()
      local expected = param_fraction(param_id) >= 1 and 64 or math.floor(param_fraction(param_id) * 64 + 0.5)
      assert_true(math.abs(lit(ring) - expected) <= 1,
        param_id .. " = " .. value .. " lights " .. expected .. " LEDs, got " .. lit(ring))
    end
  end
end)

test("every continuous arc ring sweeps its param's range in a full turn, following the warp", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  local _, set_selected = find_upvalue("selected_voice")
  local function sweep(page, ring, param_id, where)
    show_page(page)
    local spec = params:lookup_param(param_id).controlspec
    -- the param's step quantizes the value; step-0 params land within float error
    local tolerance = spec.step + 1e-6 * (spec.maxval - spec.minval)
    params:set(param_id, spec.minval)
    local sweep_ticks = local_value("UI_PAGES").ARC_TICKS_PER_SWEEP
    for _ = 1, sweep_ticks / 2 do context.arc.turn(1, ring, 1) end
    assert_near(params:get(param_id), spec:map(0.5), tolerance, where .. ": half a turn reaches the warp's midpoint")
    for _ = 1, sweep_ticks / 2 do context.arc.turn(1, ring, 1) end
    assert_near(params:get(param_id), spec.maxval, tolerance, where .. ": a full turn reaches the maximum")
    for _ = 1, sweep_ticks do context.arc.turn(1, ring, -1) end
    assert_near(params:get(param_id), spec.minval, tolerance, where .. ": a full turn back reaches the minimum")
  end
  assert_equal(local_value("UI_PAGES").ARC_TICKS_PER_SWEEP, 1024, "a full turn of the arc's 1024 ticks per revolution")
  -- MAIN: density, every voice's main param, grain size and density
  sweep("MAIN", 1, "master_density", "MAIN ring 1")
  for voice_idx = 1, local_value("S").constants.NUM_VOICES do
    set_selected(voice_idx)
    sweep("MAIN", 2, main_param_id(voice_idx), "MAIN ring 2, voice " .. voice_idx)
    sweep("MAIN", 3, "v" .. voice_idx .. "_grain_size", "MAIN ring 3, voice " .. voice_idx)
    sweep("MAIN", 4, "v" .. voice_idx .. "_grain_density", "MAIN ring 4, voice " .. voice_idx)
  end
  set_selected(1)
  params:set("v1_source", 3); sweep("MAIN", 2, "v1_buf_pos", "MAIN ring 2, buffer source")
  params:set("v1_source", 10); sweep("MAIN", 2, "v1_grain_size", "MAIN ring 2, input source")
  params:set("v1_source", 1)
  for ring, param_id in ipairs({ "filter_freq", "filter_res", "delay_time", "delay_mix" }) do
    sweep("FX", ring, param_id, "FX ring " .. ring)
  end
  for ring, param_id in ipairs({ "v1_buf_pos" }) do
    sweep("BUFFER", ring, param_id, "BUFFER ring " .. ring)
  end
  -- LFO ring 4 in free mode (the selected LFO's rate); its depth rings and
  -- clocked division keep their whole steps (the arc LFO page test)
  sweep("LFO", 4, "strata_lfo1_rate", "LFO ring 4, free rate")
end)

test("IO's rings sweep the tape's level, speed, feedback and wear", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  show_page("IO")
  local ids = { "tapeloop_level", "tapeloop_rate", "tapeloop_feedback", "tapeloop_wear" }
  local ticks = local_value("UI_PAGES").ARC_TICKS_PER_SWEEP
  params:set("tapeloop_rate", -2)
  for _ = 1, ticks + local_value("DETENT").arc_ticks do context.arc.turn(1, 2, 1) end  -- the range crosses 0: a detent holds there
  assert_near(params:get("tapeloop_rate"), 2, 1e-6, "1024 ticks on ring 2 take the speed from -2 to 2")
  for ring, id in ipairs(ids) do
    local spec = params:lookup_param(id).controlspec
    params:set(id, spec:map(0.25))
    context.arc.turn(1, ring, 100)
    assert_true(params:get(id) > spec:map(0.25), "ring " .. ring .. " raises " .. id)
    next_frame(context)
    if ring ~= 2 then
      assert_near(device.segments[ring].to, spec:unmap(params:get(id)) * math.pi * 2, 1e-9, "ring " .. ring .. " shows " .. id)
    end
  end
  for _, speed in ipairs({0, 1, -1}) do
    params:set("tapeloop_rate", speed)
    arc_redraw()
    for led = 1, 64 do
      local level = 0
      if speed == 0 and led == 1 then level = 3 end
      if speed == 1 and led <= 16 then level = 12 end
      if speed == -1 and led > 48 then level = 12 end
      assert_equal(device:get_led(2, led), level, "tape speed " .. speed .. ", LED " .. led)
    end
  end
end)

test("arc FX page: rings adjust filter freq/res, delay time/mix and show them", function()
  local context = load_strata()
  local device = context.arc.plug(1)
  show_page("FX")
  local density = params:get("master_density")
  for ring, param_id in ipairs({ "filter_freq", "filter_res", "delay_time", "delay_mix" }) do
    local before = params:get(param_id)
    context.arc.turn(1, ring, 100)
    next_frame(context)
    assert_true(params:get(param_id) > before, "ring " .. ring .. " raises " .. param_id)
    local spec = params:lookup_param(param_id).controlspec
    assert_near(device.segments[ring].to, spec:unmap(params:get(param_id)) * math.pi * 2, 1e-9,
      "ring " .. ring .. " shows " .. param_id)
  end
  assert_equal(params:get("master_density"), density, "density is not on the FX rings")
end)

-- 3.8 (package 4a, design §7.6): with ALT the FX rings turn the delay's
-- feedback, the reverb's level and the two shimmer amounts
test("arc FX with ALT turns delay feedback, reverb level and shimmer delay and reverb, drawn at 12", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  show_page("FX")
  local ids = { "delay_feedback", "reverb_mix", "shimmer_delay", "shimmer_reverb" }
  local plain = {}
  for _, id in ipairs({ "filter_freq", "filter_res", "delay_time", "delay_mix" }) do plain[id] = params:get(id) end
  key(1, 1)
  for ring, id in ipairs(ids) do
    local spec = params:lookup_param(id).controlspec
    params:set(id, spec:map(0.25))
    context.arc.turn(1, ring, 100)
    assert_true(params:get(id) > spec:map(0.25), "ALT ring " .. ring .. " raises " .. id)
    next_frame(context)
    assert_near(device.segments[ring].to, spec:unmap(params:get(id)) * math.pi * 2, 1e-9,
      "ALT ring " .. ring .. " shows " .. id)
    assert_equal(device.segments[ring].level, 12, "ALT ring " .. ring .. " at level 12")
  end
  for id, value in pairs(plain) do assert_equal(params:get(id), value, id .. " is not turned with ALT") end
  -- a full turn sweeps each range
  local ticks = local_value("UI_PAGES").ARC_TICKS_PER_SWEEP
  for ring, id in ipairs(ids) do
    params:set(id, 0)
    context.arc.turn(1, ring, ticks)
    assert_near(params:get(id), params:lookup_param(id).controlspec.maxval, 1e-6, "1024 ticks sweep " .. id)
  end
  key(1, 0)
  local feedback = params:get("delay_feedback")
  context.arc.turn(1, 1, -50)
  assert_equal(params:get("delay_feedback"), feedback, "without ALT ring 1 is the filter's freq again")
end)

test("arc FX ring 3 turns the delay's division while it is synced, and shows it", function()
  local context = load_strata()
  local device = context.arc.plug(1)
  show_page("FX")
  params:set("delay_sync", 1)
  local time = params:get("delay_time")
  context.arc.turn(1, 3, 10)
  next_frame(context)
  assert_equal(params:get("delay_division"), 7, "a turn under a step moves nothing")
  context.arc.turn(1, 3, 10)
  next_frame(context)
  assert_equal(params:get("delay_division"), 8, "the carried ticks make a whole step")
  context.arc.turn(1, 3, 200)
  next_frame(context)
  assert_equal(params:get("delay_division"), 12, "and stop at the last division")
  assert_near(params:get("delay_time"), time, 1e-9, "delay_time is left alone")
  assert_near(device.segments[3].to, math.pi * 2 - local_value("UI_PAGES").ARC_FULL_TURN_MARGIN, 1e-9,
    "the ring shows the last division full")
  context.arc.turn(1, 3, -40 * 11)
  next_frame(context)
  assert_equal(params:get("delay_division"), 1, "turned back to the first")
  -- #1960: the first division is a position, lighting LED 1 (#510), never dark
  local first_lit = 0
  for led = 1, 64 do if device:get_led(3, led) > 0 then first_lit = first_lit + 1 end end
  assert_equal(first_lit, 1, "the first division lights one LED")
  assert_true(device:get_led(3, 1) > 0, "LED 1")
  params:set("delay_division", 7)
  next_frame(context)
  assert_near(device.segments[3].to, position_angle(6 / 11), 1e-9, "the ring shows the division's place")
  params:set("delay_sync", 0)
  context.arc.turn(1, 3, 100)
  next_frame(context)
  assert_true(params:get("delay_time") > time, "unsynced, ring 3 is delay_time again")
  assert_equal(params:get("delay_division"), 7)
end)

-- ring 3's carry belongs to the division alone: a turn while the delay is
-- unsynced sweeps delay_time and forgets it
test("arc FX ring 3's unsynced turn forgets the division's carry", function()
  local context = load_strata()
  context.arc.plug(1)
  show_page("FX")
  params:set("delay_sync", 1)
  context.arc.turn(1, 3, 15)
  assert_equal(params:get("delay_division"), 7, "15 ticks carried on the division")
  params:set("delay_sync", 0)
  local time = params:get("delay_time")
  context.arc.turn(1, 3, 5)
  assert_true(params:get("delay_time") > time, "unsynced, the turn sweeps delay_time")
  params:set("delay_sync", 1)
  context.arc.turn(1, 3, 5)
  assert_equal(params:get("delay_division"), 7, "the carry is gone: 5 ticks step nothing")
  context.arc.turn(1, 3, 15)
  assert_equal(params:get("delay_division"), 8, "20 of the division's own ticks step it")
end)

-- the setGrainParam sends of one name: {voice, value}
local function grain_sends(context, name)
  local sent = {}
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    if call.args[2] == name then table.insert(sent, {voice = call.args[1], value = call.args[3]}) end
  end
  return sent
end

local function raw_fraction(id) return params:get_raw(id) end

-- BUFFER's rings, plain and with ALT: [ring] = param id for voice 1
local BUFFER_RING_PARAMS = {
  plain = { "v1_buf_pos", "v1_loop_start", "v1_loop_length", "v1_buf_scan" },
  alt = { "v1_buf_pos", "v1_buf_rate", "scrub_friction", "record_feedback" },
}

test("every BUFFER ring sweeps its param's range in a full turn, plain and with ALT", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1); show_page("BUFFER")
  params:set("v1_source", 2)
  -- raw fractions follow the warp (loop_length and buf_rate are exp specs);
  -- loop_start's top stops short of 1, so its end is the value's own maximum
  local function sweep(ring, param_id, where)
    local function raw() return params:get_raw(param_id) end
    local sweep_ticks = local_value("UI_PAGES").ARC_TICKS_PER_SWEEP
    params:set_raw(param_id, 0)
    -- loop_start sits at 0 with a whole-slot loop; loop_length starts from its minimum
    for _ = 1, sweep_ticks / 2 do context.arc.turn(1, ring, 1) end
    assert_near(raw(), 0.5, 2e-3, where .. ": half a turn reaches the middle")
    for _ = 1, sweep_ticks / 2 do context.arc.turn(1, ring, 1) end
    local reached = raw()
    if param_id == "v1_loop_start" then
      assert_true(reached > 0.99, where .. ": a full turn reaches loop_start's top, got " .. reached)
    elseif param_id == "v1_buf_scan" then
      -- the range runs through 0, which holds for 24 ticks (docs/notes/lua/ui/detents-and-fine.md)
      assert_near(reached, 1 - 24 / sweep_ticks, 4e-3, where .. ": a full turn reaches the maximum less the 0 detent's hold")
    else
      assert_near(reached, 1, 2e-3, where .. ": a full turn reaches the maximum")
    end
    for _ = 1, sweep_ticks do context.arc.turn(1, ring, -1) end
    assert_near(raw(), 0, 2e-3, where .. ": a full turn back reaches the minimum")
  end
  for ring, param_id in ipairs(BUFFER_RING_PARAMS.plain) do
    params:set("v1_loop_start", 0); params:set("v1_loop_length", 1)
    sweep(ring, param_id, "BUFFER ring " .. ring)
  end
  key(1, 1)
  for ring = 2, 4 do sweep(ring, BUFFER_RING_PARAMS.alt[ring], "BUFFER ALT ring " .. ring) end
  key(1, 0)
end)

test("BUFFER's rings light 64 LEDs at the maximum, none at the minimum; scan is bipolar; plain and ALT", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local device = context.arc.plug(1)
  params:set("v1_source", 2)
  local function lit(ring)
    local count = 0
    for x = 1, 64 do if device:get_led(ring, x) > 0 then count = count + 1 end end
    return count
  end
  local function check(ring, param_id, where)
    params:set("v1_loop_start", 0); params:set("v1_loop_length", 1)
    params:set_raw(param_id, 1); arc_redraw()
    local label = where .. " ring " .. ring .. " (" .. param_id .. ")"
    if param_id == "v1_loop_start" then
      assert_true(lit(ring) >= 63, label .. " at maximum, got " .. lit(ring))
    elseif param_id == "v1_buf_scan" then
      assert_equal(lit(ring), 32, label .. " at maximum fills a half turn clockwise")
    else
      assert_equal(lit(ring), 64, label .. " at maximum")
    end
    params:set_raw(param_id, 0.5); arc_redraw()
    if param_id == "v1_buf_scan" then
      assert_equal(lit(ring), 1, label .. " at 0 lights only the zero LED")
    else
      assert_true(math.abs(lit(ring) - 32) <= 1, label .. " at half lights about 32, got " .. lit(ring))
    end
    params:set_raw(param_id, 0); arc_redraw()
    if param_id == "v1_buf_scan" then
      assert_equal(lit(ring), 32, label .. " at minimum fills a half turn counter-clockwise")
    else
      assert_equal(lit(ring), 0, label .. " at minimum")
    end
  end
  for ring, param_id in ipairs(BUFFER_RING_PARAMS.plain) do check(ring, param_id, "BUFFER") end
  key(1, 1)
  for ring = 1, 3 do check(ring, BUFFER_RING_PARAMS.alt[ring], "BUFFER ALT") end
  -- ALT ring 4 is record_feedback at its fixed level 12
  params:set("record_feedback", 100); arc_redraw()
  assert_equal(lit(4), 64, "BUFFER ALT ring 4 at maximum")
  assert_equal(device.segments[4].level, 12)
  key(1, 0)
end)

test("ALT ring 1 holds the scan of the voice selected at each tick, once per voice", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  context.arc.plug(1)
  local S = local_value("S")
  params:set("v1_source", 2); params:set("v2_source", 2)
  context.clear_engine_calls()
  key(1, 1)
  context.arc.turn(1, 1, 1)
  S.selected_voice = 2
  context.arc.turn(1, 1, 1)
  context.arc.turn(1, 1, 1)
  local sent = grain_sends(context, "scanHold")
  assert_equal(#sent, 3, "voice 1 held, voice 1 released, voice 2 held")
  assert_equal(sent[2].voice, 0); assert_equal(sent[2].value, 0)
  assert_equal(sent[3].voice, 1); assert_equal(sent[3].value, 1)
  key(1, 0)
  sent = grain_sends(context, "scanHold")
  assert_equal(#sent, 4); assert_equal(sent[4].voice, 1, "K1 up releases the voice held now")
  assert_equal(sent[4].value, 0)
  S.selected_voice = 1
end)

test("BUFFER's rings are position, loop start, loop length and scan", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  context.arc.plug(1)
  params:set("v1_source", 2)
  params:set("v1_buf_pos", 0); params:set("v1_loop_start", 0); params:set("v1_loop_length", 1)
  local scan_low = params:get("v1_buf_scan")
  context.arc.turn(1, 1, 128); assert_near(params:get("v1_buf_pos"), 0.125, 1e-6, "ring 1 buf_pos")
  context.arc.turn(1, 2, 128); assert_near(params:get("v1_loop_start"), 0.125, 1e-6, "ring 2 loop_start")
  local length_before = raw_fraction("v1_loop_length")
  context.arc.turn(1, 3, -128)
  assert_near(raw_fraction("v1_loop_length"), length_before - 0.125, 1e-6, "ring 3 loop_length (raw fraction)")
  local scan_before = raw_fraction("v1_buf_scan")
  context.arc.turn(1, 4, 128)
  assert_near(raw_fraction("v1_buf_scan"), scan_before + 0.125, 1e-6, "ring 4 buf_scan")
  assert_true(params:get("v1_buf_scan") ~= scan_low, "buf_scan moved")
end)

test("BUFFER's ALT rings are rate, friction and record feedback", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local device = context.arc.plug(1)
  params:set("v1_source", 2)
  key(1, 1)
  local rate_before = raw_fraction("v1_buf_rate")
  context.arc.turn(1, 2, 128)
  assert_near(raw_fraction("v1_buf_rate"), rate_before + 0.125, 1e-6, "ALT ring 2 buf_rate")
  assert_equal(params:get("scrub_friction"), 100)
  context.arc.turn(1, 3, -128); assert_near(params:get("scrub_friction"), 87.5, 1e-6, "ALT ring 3 friction")
  params:set("record_feedback", 0)
  context.arc.turn(1, 4, 512); assert_near(params:get("record_feedback"), 50, 1e-6, "ALT ring 4 feedback")
  next_frame(context)
  assert_near(device.segments[4].to, math.pi, 1e-6, "half the ring")
  assert_equal(device.segments[4].level, 12, "ALT ring 4 always 12")
  assert_equal(device.segments[2].level, 15, "ALT ring 2 bright for a buffer voice")
  params:set("v1_source", 1); next_frame(context)
  assert_equal(device.segments[2].level, 4, "dim for a synth voice")
  assert_equal(device.segments[4].level, 12)
  key(1, 0)
end)

test("ring 1 with ALT holds the scan until K1 comes up, and ALT+K2 or ALT+K3 never does", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  context.arc.plug(1)
  local S = local_value("S")
  params:set("v1_source", 2); params:set("v2_source", 2)
  context.clear_engine_calls()
  key(1, 1)
  context.arc.turn(1, 1, 1)
  local holds = grain_sends(context, "scanHold")
  assert_equal(#holds, 1, "one scanHold")
  assert_equal(holds[1].voice, 0); assert_equal(holds[1].value, 1)
  context.arc.turn(1, 1, 1)
  assert_equal(#grain_sends(context, "scanHold"), 1, "a second tick sends nothing more")
  S.selected_voice = 2
  key(1, 0)
  holds = grain_sends(context, "scanHold")
  assert_equal(#holds, 2); assert_equal(holds[2].voice, 0, "released on the voice it was held on")
  assert_equal(holds[2].value, 0)
  S.selected_voice = 1
  context.clear_engine_calls()
  key(1, 1); key(2, 1); key(2, 0); key(3, 1); key(3, 0); key(1, 0)
  assert_equal(#grain_sends(context, "scanHold"), 0, "ALT+K2 and ALT+K3 never hold")
end)

test("BUFFER's ALT ring 1 holds again after the voice restarted", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  context.arc.plug(1)
  local S = local_value("S")
  params:set("v1_source", 2)
  assert_true(S.voices[1].active, "voice 1 runs")
  context.clear_engine_calls()
  key(1, 1)
  context.arc.turn(1, 1, 1)
  local holds = grain_sends(context, "scanHold")
  assert_equal(#holds, 1); assert_equal(holds[1].voice, 0); assert_equal(holds[1].value, 1, "scanHold 1")
  toggle_voice(1); toggle_voice(1)
  context.clear_engine_calls()
  context.arc.turn(1, 1, 1)
  holds = grain_sends(context, "scanHold")
  assert_equal(#holds, 1, "the restart dropped the hold: the next turn holds again")
  assert_equal(holds[1].voice, 0); assert_equal(holds[1].value, 1)
  key(1, 0)
  holds = grain_sends(context, "scanHold")
  assert_equal(#holds, 2); assert_equal(holds[2].voice, 0); assert_equal(holds[2].value, 0, "K1 up releases it")
end)

test("BUFFER's ALT ring 1 joins a grid's hold after a restart, and keeps it when the grid lets go", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  context.arc.plug(1)
  local S = local_value("S")
  local positions = S.lib.positions
  params:set("v1_source", 2)
  assert_true(S.voices[1].active, "voice 1 runs")
  key(1, 1)
  context.arc.turn(1, 1, 1)
  assert_true(positions.holds_scan(1, "arc"), "the arc holds")
  toggle_voice(1); toggle_voice(1)
  assert_true(not positions.holds_scan(1, "arc"), "the sync dropped the arc's hold")
  positions.hold_scan(1, true, "grid:1")
  context.clear_engine_calls()
  context.arc.turn(1, 1, 1)
  assert_true(positions.holds_scan(1, "arc"), "the arc joins again")
  assert_equal(#grain_sends(context, "scanHold"), 0, "no second scanHold 1")
  positions.hold_scan(1, false, "grid:1")
  assert_equal(positions.scan_held(1), true, "the grid let go: the arc still holds")
  assert_equal(#grain_sends(context, "scanHold"), 0, "no scanHold 0")
  key(1, 0)
  local holds = grain_sends(context, "scanHold")
  assert_equal(#holds, 1); assert_equal(holds[1].voice, 0); assert_equal(holds[1].value, 0, "K1 up: scanHold 0")
  assert_equal(positions.holds_scan(8, "arc"), false, "a bad voice holds nothing")
end)

test("ring 1 starts a glide below 100% friction", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  context.arc.plug(1)
  params:set("v1_source", 2); params:set("v1_buf_pos", 0.2)
  params:set("scrub_friction", 50)
  context.clear_engine_calls()
  for _ = 1, 10 do context.clock.run_for(0.01); context.arc.turn(1, 1, 8) end
  context.clock.run_for(0.1)
  local rates = grain_sends(context, "scrubRate")
  local peak = 0
  for _, each in ipairs(rates) do peak = math.max(peak, each.value) end
  assert_true(peak > 0, "a scrubRate above 0 was sent")
  params:set("scrub_friction", 100); context.clock.run_for(5); context.clear_engine_calls()
  for _ = 1, 10 do context.clock.run_for(0.01); context.arc.turn(1, 1, 8) end
  context.clock.run_for(0.2)
  assert_equal(#grain_sends(context, "scrubRate"), 0, "100%: none sent")
end)

test("ring fills follow the params' ranges; scan is bipolar", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local device = context.arc.plug(1)
  local function lit(ring)
    local count = 0
    for x = 1, 64 do if device:get_led(ring, x) > 0 then count = count + 1 end end
    return count
  end
  params:set("v1_source", 2)
  params:set("v1_buf_pos", 0.5); params:set("v1_buf_scan", 0)
  next_frame(context)
  for ring = 1, 3 do assert_equal(device.segments[ring].level, 15, "ring " .. ring .. " bright") end
  assert_equal(device:get_led(4, 1), local_value("ARC_BIPOLAR_ZERO_LEVEL"), "ring 4 at 0: the zero LED")
  assert_near(device.segments[1].to, math.pi, 1e-6, "buf_pos 0.5 fills half ring 1")
  assert_equal(lit(4), 1, "scan 0 lights only the zero LED")
  params:set("v1_buf_scan", 2); next_frame(context)
  assert_true(lit(4) > 30, "positive scan fills clockwise")
  params:set("v1_source", 1); next_frame(context)
  for ring = 1, 4 do assert_equal(device.segments[ring].level, 4, "synth voice: ring " .. ring .. " dim") end
  assert_true(lit(4) > 30)
end)

test("arc LFO page: rings 1-3 the window's depths, ring 4 the selected LFO's rate or division", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local function depth(n) return "strata_lfo" .. n .. "_depth" end
  show_page("LFO"); for n = 1, 6 do params:set(depth(n), 0) end   -- LFOs start at 25%
  context.arc.turn(1, 1, 100); assert_equal(params:get(depth(1)), 10, "ring 1: 10 ticks per percent")
  context.arc.turn(1, 3, 55); assert_equal(params:get(depth(3)), 5, "whole percents only")
  context.arc.turn(1, 3, 5); assert_equal(params:get(depth(3)), 6, "remainder carried")
  next_frame(context)
  assert_near(device.segments[1].to, 0.1 * math.pi * 2, 1e-9, "ring 1 shows depth")
  key(3, 1); key(3, 0)   -- LFO 2
  local rate = params:get("strata_lfo2_rate")
  context.arc.turn(1, 4, 100); assert_true(params:get("strata_lfo2_rate") > rate, "ring 4: the free rate")
  assert_near(params:get("strata_lfo1_rate"), 0.25, 1e-9, "only the selected LFO")
  next_frame(context)
  assert_near(device.segments[4].to, param_fraction("strata_lfo2_rate") * math.pi * 2, 1e-9, "ring 4 shows the rate")
  params:set("strata_lfo2_mode", 2)   -- clocked
  local division = params:get("strata_lfo2_division")
  context.arc.turn(1, 4, -40)
  assert_equal(params:get("strata_lfo2_division"), division - 2, "ring 4: the division, 20 ticks a step")
  next_frame(context)
  assert_near(device.segments[4].to, position_angle(param_fraction("strata_lfo2_division")), 1e-9)
  -- LFO 5 selected: the window is LFOs 4-6, and so are rings 1-3
  for _ = 1, 3 do key(3, 1); key(3, 0) end
  assert_equal(local_value("selected_lfo"), 5)
  for ring = 1, 3 do context.arc.turn(1, ring, 10 * ring) end
  for n = 4, 6 do assert_equal(params:get(depth(n)), n - 3, "ring " .. (n - 3) .. " is LFO " .. n .. "'s depth") end
  assert_equal(params:get(depth(1)), 10, "LFO 1 is left alone")
  params:set("strata_lfo5", 1); next_frame(context)
  assert_equal(device.segments[2].level, 15, "ring 2 bright: LFO 5 runs")
  assert_equal(device.segments[1].level, 4, "ring 1 dim: LFO 4 is off")
end)

test("arc LFO ring 4 forgets its carried ticks when the selected LFO or its mode changes", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1); show_page("LFO")
  local function division(n) return "strata_lfo" .. n .. "_division" end
  for n = 1, 3 do params:set("strata_lfo" .. n .. "_mode", 2) end   -- clocked: 20 ticks a division step
  local rate_1, rate_2 = params:get(division(1)), params:get(division(2))
  context.arc.turn(1, 4, 15); assert_equal(params:get(division(1)), rate_1, "15 ticks carried for LFO 1")
  key(3, 1); key(3, 0)   -- LFO 2
  context.arc.turn(1, 4, 5)
  assert_equal(params:get(division(2)), rate_2, "LFO 1's carried ticks do not step LFO 2")
  context.arc.turn(1, 4, 15); assert_equal(params:get(division(2)), rate_2 + 1, "20 of its own ticks do")
  -- away and back again also forgets them
  context.arc.turn(1, 4, 15); key(2, 1); key(2, 0); key(3, 1); key(3, 0)
  context.arc.turn(1, 4, 5); assert_equal(params:get(division(2)), rate_2 + 1, "reselecting forgets the carry")
  -- the selected LFO's mode changing forgets them
  context.arc.turn(1, 4, 10)   -- 15 carried
  params:set("strata_lfo2_mode", 1); params:set("strata_lfo2_mode", 2)
  context.arc.turn(1, 4, 5); assert_equal(params:get(division(2)), rate_2 + 1, "a mode change forgets the carry")
  -- another LFO's mode changing does not
  context.arc.turn(1, 4, 10)   -- 15 carried
  params:set("strata_lfo3_mode", 1)
  context.arc.turn(1, 4, 5); assert_equal(params:get(division(2)), rate_2 + 2, "LFO 3's mode leaves LFO 2's carry")
  -- the depth rings keep their remainders while the window stays, and
  -- forget them when it moves
  context.arc.turn(1, 1, 5); key(2, 1); key(2, 0); context.arc.turn(1, 1, 5)
  assert_equal(params:get("strata_lfo1_depth"), 26, "ring 1's carry survives a selection inside the window")
  context.arc.turn(1, 1, 5)
  key(3, 1); key(3, 0); key(3, 1); key(3, 0)   -- LFO 3: the window is LFOs 2-4
  context.arc.turn(1, 1, 5)
  assert_equal(params:get("strata_lfo2_depth"), 25, "a new window forgets the carry")
end)

-- LEDs lit on a ring of the arc stub
local function lit(device, ring)
  local count = 0
  for led = 1, 64 do
    if device.rings[ring][led] > 0 then count = count + 1 end
  end
  return count
end

-- A ring drawn from 0 to fraction of a turn (arc_ring_fill)
-- position: a whole-step position ring, whose first position lights LED 1
-- and whose fill ends at position_angle(fraction)
local function assert_ring_fraction(device, ring, fraction, where, position)
  if fraction <= 0 and position then
    assert_equal(lit(device, ring), 1, where .. ": only LED 1 at the first position")
    assert_true(device:get_led(ring, 1) > 0, where .. ": LED 1 lit")
  elseif fraction >= 1 then
    assert_equal(lit(device, ring), 64, where .. ": all 64 LEDs at fraction 1")
  elseif fraction <= 0 then
    assert_equal(lit(device, ring), 0, where .. ": no LED at fraction 0")
  else
    assert_true(device.segments[ring], where .. ": drawn")
    assert_near(device.segments[ring].from, 0, 1e-9, where .. ": from the top")
    local angle = position and position_angle(fraction) or fraction * math.pi * 2
    assert_near(device.segments[ring].to, angle, 1e-9, where .. ": to fraction " .. fraction)
  end
end

local function assert_ring_dark(device, ring, where)
  assert_true(device.segments[ring] == nil, where .. ": no segment")
  assert_equal(lit(device, ring), 0, where .. ": every LED dark")
end

-- Put the VOICE cursor on row index through the VOICE page's place_cursor
-- (which moves its anchor, so sync_cursor keeps it there)
local function place_voice_cursor(index)
  local_value("S").lib.pages_voice.place_cursor(index)
end

-- A ring file's constants table, an upvalue of one of its functions
local function upvalue_of(fn, wanted)
  for index = 1, math.huge do
    local name, value = debug.getupvalue(fn, index)
    if name == nil then return nil end
    if name == wanted then return value end
  end
end

-- 3.4's touch hooks (S.register_param_touch) name an arc ring's edit "arc",
-- the whole-step rings' too (they call delta_with_detent with opts.source)
test("an arc ring's whole-step turn is an arc touch", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  local S = local_value("S")
  local log = {}
  S.register_param_touch(function(param_id, source) log[#log + 1] = param_id .. ":" .. source end)
  local function take()
    local text = table.concat(log, " ")
    for index in pairs(log) do log[index] = nil end
    return text
  end
  -- LFO: a depth ring (whole percents) and ring 4 on a clocked rate
  show_page("LFO")
  params:set("strata_lfo1_depth", 0)
  context.arc.turn(1, 1, 10)
  assert_equal(take(), "strata_lfo1_depth:arc", "LFO's depth ring")
  params:set("strata_lfo1_mode", 2)  -- clocked
  context.arc.turn(1, 4, 20)
  assert_equal(take(), "strata_lfo1_division:arc", "LFO ring 4 on a clocked division")
  -- SEQ: ring 3, the tempo
  show_page("SEQ")
  context.arc.turn(1, 3, 10)
  assert_equal(take(), "tempo:arc", "SEQ's tempo ring")
  -- VOICE: a whole-step row (an option param)
  show_page("VOICE")
  local rows = voice_page_rows(S.selected_voice)
  local option_index
  for index, row in ipairs(rows) do
    if row.kind == "option" and row.param_id:match("_grain_mode$") then option_index = index end
  end
  assert_true(option_index ~= nil, "VOICE has the grain mode row")
  S.lib.ui_cursors.place("voice", option_index)
  local _, row_indices = voice_page_group(rows, option_index)
  local ring
  for n, index in ipairs(row_indices) do if index == option_index then ring = n end end
  local before = params:get(rows[option_index].param_id)
  context.arc.turn(1, ring, before < #S.constants.GRAIN_MODE_OPTIONS and 20 or -20)
  assert_true(params:get(rows[option_index].param_id) ~= before, "the ring stepped the mode")
  assert_equal(take(), rows[option_index].param_id .. ":arc", "VOICE's whole-step ring")
end)

test("VOICE's rings read the cursor from the cursor module, not the page", function()
  local file = assert(io.open(h.repo_root .. "/lib/arc/voice.lua", "r")); local source = file:read("*a"); file:close()
  assert_true(not source:find("pages_voice", 1, true), "lib/arc/voice.lua never calls into lib/pages/voice.lua")
  assert_true(source:find('S.lib.ui_cursors.sync("voice")', 1, true), "it syncs through S.lib.ui_cursors")
end)

test("MAIN's ALT rings are pitch, spread, level and pan", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  show_page("MAIN")
  S.selected_voice = 1
  local density = params:get("v1_grain_density")
  local master_density = params:get("master_density")
  key(1, 1)
  assert_true(S.alt_held, "K1 held is ALT")
  for ring, param_id in ipairs({ "v1_grain_pitch", "v1_grain_spread", "v1_amp", "v1_pan" }) do
    local before = params:get(param_id)
    context.arc.turn(1, ring, 10)
    assert_true(params:get(param_id) > before, "ALT ring " .. ring .. " raises " .. param_id)
  end
  assert_equal(params:get("v1_grain_density"), density, "ALT ring 4 leaves grain density")
  assert_equal(params:get("master_density"), master_density, "ALT ring 1 leaves master density")
  -- pan spans 0: ring 4 draws bipolar, counter-clockwise below 0
  params:set("v1_pan", -0.5); arc_redraw()
  assert_near(device.segments[4].from, math.pi * 1.5, 1e-9, "pan -0.5 fills from three quarters")
  assert_near(device.segments[4].to, math.pi * 2, 1e-9, "up to the top")
  assert_ring_fraction(device, 3, param_fraction("v1_amp"), "ALT ring 3 shows the level")
  assert_ring_fraction(device, 1, param_fraction("v1_grain_pitch"), "ALT ring 1 shows the pitch")
  key(1, 0)
  assert_true(not S.alt_held, "K1 released")
  local pan = params:get("v1_pan")
  context.arc.turn(1, 4, 40)
  assert_true(params:get("v1_grain_density") > density, "without ALT ring 4 is grain density again")
  assert_equal(params:get("v1_pan"), pan, "and not pan")
  arc_redraw()
  assert_ring_fraction(device, 4, param_fraction("v1_grain_density"), "ring 4 shows grain density")
end)

test("MAIN's ALT pan ring is dark and ignored for Sub", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  show_page("MAIN")
  S.selected_voice = 4
  assert_true(not S.lib.voices.is_synth_key(4, "pan"), "Sub has no pan")
  key(1, 1)
  local before = {}
  for _, row in ipairs(voice_page_rows(4)) do
    if row.param_id then before[row.param_id] = params:get(row.param_id) end
  end
  context.arc.turn(1, 4, 100)
  for param_id, value in pairs(before) do
    assert_equal(params:get(param_id), value, "ALT ring 4 on Sub leaves " .. param_id)
  end
  arc_redraw()
  assert_ring_dark(device, 4, "Sub's ALT ring 4")
  assert_true(device.segments[3], "ALT ring 3 (level) still drawn")
  key(1, 0)
end)

test("an input voice's MAIN ring 3 is grain pitch", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  show_page("MAIN")
  S.selected_voice = 1
  params:set("v1_source", 10)   -- input
  local size, pitch = params:get("v1_grain_size"), params:get("v1_grain_pitch")
  context.arc.turn(1, 3, 40)
  assert_true(params:get("v1_grain_pitch") > pitch, "ring 3 raises grain pitch")
  assert_equal(params:get("v1_grain_size"), size, "and leaves grain size (ring 2's)")
  arc_redraw()
  assert_ring_fraction(device, 3, param_fraction("v1_grain_pitch"), "ring 3 shows grain pitch")
  -- back to the synth: ring 3 is grain size again
  params:set("v1_source", 1)
  pitch = params:get("v1_grain_pitch")
  context.arc.turn(1, 3, 40)
  assert_true(params:get("v1_grain_size") > size, "a synth voice's ring 3 is grain size")
  assert_equal(params:get("v1_grain_pitch"), pitch)
end)

test("VOICE rings follow the cursor's group of four", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  S.selected_voice = 1
  show_page("VOICE")
  local function row_of(param_id)
    for index, row in ipairs(voice_page_rows(S.selected_voice)) do
      if row.param_id == param_id then return index end
    end
  end
  place_voice_cursor(row_of("v1_grain_density"))
  -- (3.8: the type row is the first field, so the groups start one key earlier)
  local group = { "v1_mod1", "v1_mod2", "v1_grain_size", "v1_grain_density" }
  for ring, param_id in ipairs(group) do
    local before = {}
    for _, other in ipairs(group) do before[other] = params:get(other) end
    context.arc.turn(1, ring, 40)
    for _, other in ipairs(group) do
      if other == param_id then
        assert_true(params:get(other) > before[other], "ring " .. ring .. " raises " .. other)
      else
        assert_equal(params:get(other), before[other], "ring " .. ring .. " leaves " .. other)
      end
    end
  end
  arc_redraw()
  for ring, param_id in ipairs(group) do
    assert_ring_fraction(device, ring, param_fraction(param_id), "VOICE ring " .. ring .. " (" .. param_id .. ")")
  end
  -- an option row in the next group: one whole value per 20 ticks
  place_voice_cursor(row_of("v1_grain_mode"))
  local env = params:get("v1_grain_mode")
  context.arc.turn(1, 3, 19)
  assert_equal(params:get("v1_grain_mode"), env, "19 ticks do not step the mode")
  context.arc.turn(1, 3, 1)
  assert_equal(params:get("v1_grain_mode"), env + 1, "the 20th steps it once")
  context.arc.turn(1, 3, -20)
  assert_equal(params:get("v1_grain_mode"), env, "20 back step it back")
  -- a number row (a mod source) steps the same way
  local function ring_of(param_id)
    place_voice_cursor(row_of(param_id))
    local rows = voice_page_rows(S.selected_voice)
    local _, row_indices = voice_page_group(rows, S.cursors.voice)
    for ring, index in ipairs(row_indices) do
      if rows[index].param_id == param_id then return ring end
    end
  end
  local ring = ring_of("v1_mod_source_1")
  local source = params:get("v1_mod_source_1")
  context.arc.turn(1, ring, 45)
  assert_equal(params:get("v1_mod_source_1"), source + 2, "45 ticks: two whole steps")
  -- the carry belongs to its param: another voice's row on the same ring
  -- never takes it (voice 1's second mod source and voice 2's first share a
  -- ring, since voice 2's rows sit one place earlier)
  ring = ring_of("v1_mod_source_2")
  context.arc.turn(1, ring, 15)   -- 15 carried for v1_mod_source_2
  S.selected_voice = 2
  assert_equal(ring_of("v2_mod_source_1"), ring, "voice 2's first mod source is on the same ring")
  local other = params:get("v2_mod_source_1")
  context.arc.turn(1, ring, 5)
  assert_equal(params:get("v2_mod_source_1"), other, "voice 1's carried ticks never step voice 2")
  context.arc.turn(1, ring, 15)
  assert_equal(params:get("v2_mod_source_1"), other + 1, "20 of its own ticks do")
end)

-- #933: one ring, two params. Ring 3 is the grain mode in its group of four
-- and the grain cloud in the next, so its carry (under "voice:3") belongs to
-- the param it was turned on
test("a VOICE ring's ticks carried on one row never step the row the cursor moves to", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  local S = local_value("S")
  S.selected_voice = 1
  show_page("VOICE")
  local function ring_on(param_id)
    local rows = voice_page_rows(1)
    for index, row in ipairs(rows) do
      if row.param_id == param_id then place_voice_cursor(index) end
    end
    local rows_now = voice_page_rows(1)
    local _, row_indices = voice_page_group(rows_now, S.cursors.voice)
    for ring, index in ipairs(row_indices) do
      if rows_now[index].param_id == param_id then return ring end
    end
  end
  assert_equal(ring_on("v1_grain_mode"), 3, "the grain mode is on ring 3")
  local mode, cloud = params:get("v1_grain_mode"), params:get("v1_grain_cloud")
  context.arc.turn(1, 3, 10)
  assert_equal(params:get("v1_grain_mode"), mode, "half a step on the grain mode")
  assert_equal(ring_on("v1_grain_cloud"), 3, "the grain cloud is on ring 3 in the next group")
  context.arc.turn(1, 3, 10)
  assert_equal(params:get("v1_grain_cloud"), cloud, "half a step more: the mode's ticks do not step the cloud")
  context.arc.turn(1, 3, 10)
  assert_equal(params:get("v1_grain_cloud"), cloud + 1, "20 of its own ticks do")
  assert_equal(params:get("v1_grain_mode"), mode, "and the mode never moved")
end)

-- 3.8 (package 0d): a ring on the type row moves its pending choice, a
-- step per 20 ticks, and the type applies once the ring rests
test("an arc ring on VOICE's type row turns the pending choice, never the param", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  local S = local_value("S")
  S.selected_voice = 1
  show_page("VOICE")
  place_voice_cursor(1)
  context.clear_engine_calls()
  context.arc.turn(1, 1, 45)
  assert_equal(S.lib.types.pending(1), 3, "45 ticks: two types on")
  assert_equal(params:get("v1_type"), 1, "the param unchanged")
  assert_equal(#context.calls_named("setVoiceType"), 0, "nothing sent while it turns")
  context.clock.run_for(S.lib.types.TYPES.settle_seconds)
  assert_equal(params:get("v1_type"), 3, "applied once at rest")
  assert_equal(#context.calls_named("setVoiceType"), 1, "one setVoiceType")
end)

-- #1953: the ring shows what the row shows while the turn is pending
test("VOICE's type-row ring shows the pending choice while it turns, dim, then the applied type", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  S.selected_voice = 1
  show_page("VOICE")
  place_voice_cursor(1)
  params:set("v1_type", 1)
  local ARC_VOICE = upvalue_of(S.registry.pages[S.constants.UI_PAGES.index.VOICE].arc_redraw, "ARC_VOICE")
  assert_true(ARC_VOICE, "VOICE's ring constants")
  context.arc.turn(1, 1, 45)
  assert_equal(S.lib.types.pending(1), 3, "two types on, pending")
  assert_equal(params:get("v1_type"), 1, "the param unchanged")
  arc_redraw()
  assert_ring_fraction(device, 1, param_value_fraction("v1_type", 3), "before the settle: at the pending type", true)
  assert_equal(device.segments[1].level, ARC_VOICE.pending_level, "dim, as the screen dims the pending name")
  context.clock.run_for(S.lib.types.TYPES.settle_seconds)
  assert_equal(params:get("v1_type"), 3, "applied once at rest")
  arc_redraw()
  assert_ring_fraction(device, 1, param_fraction("v1_type"), "after the settle: at the applied type", true)
  assert_equal(device.segments[1].level, ARC_VOICE.cursor_level, "at the cursor row's level again")
end)

-- #1953's round 1: the pending choice is the selected voice's, and only the
-- type row's ring shows it
test("VOICE's pending type ring follows the selected voice's choice and leaves the other rows' rings", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  S.selected_voice = 2
  show_page("VOICE")
  place_voice_cursor(1)
  params:set("v2_type", 1)
  arc_redraw()
  local others = {}
  for ring = 2, 4 do
    local segment = device.segments[ring]
    others[ring] = segment and (segment.to .. " " .. segment.level) or "none"
  end
  context.arc.turn(1, 1, 45)
  assert_equal(S.lib.types.pending(2), 3, "voice 2: two types on, pending")
  assert_equal(S.lib.types.pending(1), nil, "voice 1 has no pending choice")
  arc_redraw()
  assert_ring_fraction(device, 1, param_value_fraction("v2_type", 3), "voice 2's pending type", true)
  for ring = 2, 4 do
    local segment = device.segments[ring]
    assert_equal(segment and (segment.to .. " " .. segment.level) or "none", others[ring],
      "ring " .. ring .. " unmoved while the type is pending")
  end
  S.lib.types.cancel(2)
end)

test("an arc ring on a binary VOICE row toggles it once per whole step", function()
  -- a registered binary row, "v<i>_probe_switch", at the end of the mix section
  local context = load_strata({ before_init = function()
    local S = local_value("S")
    local record = { name = "probe", count = 1, scene_defaults = { probe_switch = 0 },
      discrete = { probe_switch = { 0, 1 } }, voice_rows = { section = "mix", rows = { "probe_switch" } },
      fader = false }
    function record.add(voice_idx)
      S.lib.params_setup.add_voice_param(voice_idx, record, "probe_switch",
        { type = "binary", name = "probe switch", behavior = "toggle", default = 0 })
    end
    S.register_voice_params(record)
  end })
  finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  S.selected_voice = 1
  show_page("VOICE")
  local rows = voice_page_rows(1)
  local index = S.lib.pages_voice.row_of("v1_probe_switch")
  assert_equal(rows[index].kind, "binary")
  place_voice_cursor(index)
  local ring
  local _, row_indices = voice_page_group(rows, S.cursors.voice)
  for n, row_index in ipairs(row_indices) do
    if row_index == index then ring = n end
  end
  assert_true(ring, "the binary row has a ring")
  arc_redraw()
  assert_ring_fraction(device, ring, 0, "off: dark")
  context.arc.turn(1, ring, 19)
  assert_equal(params:get("v1_probe_switch"), 0, "19 ticks do not switch it")
  context.arc.turn(1, ring, 1)
  assert_equal(params:get("v1_probe_switch"), 1, "the 20th turns it on")
  context.arc.turn(1, ring, 60)
  assert_equal(params:get("v1_probe_switch"), 1, "more steps up keep it on")
  arc_redraw()
  assert_ring_fraction(device, ring, 1, "on: the whole ring")
  context.arc.turn(1, ring, -20)
  assert_equal(params:get("v1_probe_switch"), 0, "a step down turns it off")
  context.arc.turn(1, ring, -40)
  assert_equal(params:get("v1_probe_switch"), 0, "and keeps it off")
end)

test("an arc ring on a binary VOICE row echoes its value to a MIDI-mapped controller (#519)", function()
  local context = load_strata({ before_init = function()
    local S = local_value("S")
    local record = { name = "probe", count = 1, scene_defaults = { probe_switch = 0 },
      discrete = { probe_switch = { 0, 1 } }, voice_rows = { section = "mix", rows = { "probe_switch" } },
      fader = false }
    function record.add(voice_idx)
      S.lib.params_setup.add_voice_param(voice_idx, record, "probe_switch",
        { type = "binary", name = "probe switch", behavior = "toggle", default = 0 })
    end
    S.register_voice_params(record)
  end })
  finish_startup(context)
  context.arc.plug(1)
  local controller = context.midi.plug(1)
  norns.pmap.data["v1_probe_switch"] = { dev = 1, ch = 1, cc = 30, in_lo = 0, in_hi = 127,
    out_lo = 0, out_hi = 1, echo = true, value = 0 }
  local S = local_value("S")
  S.selected_voice = 1
  show_page("VOICE")
  local rows = voice_page_rows(1)
  local index = S.lib.pages_voice.row_of("v1_probe_switch")
  place_voice_cursor(index)
  local ring
  local _, row_indices = voice_page_group(rows, S.cursors.voice)
  for n, row_index in ipairs(row_indices) do
    if row_index == index then ring = n end
  end
  context.arc.turn(1, ring, 20)
  assert_equal(#controller.sent, 1, "one message to the controller")
  assert_equal(controller.sent[1][3], 127, "on")
  context.arc.turn(1, ring, -20)
  assert_equal(controller.sent[2][3], 0, "off")
end)

test("VOICE rings past the last row are dark and ignored", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  show_page("VOICE")
  -- the voices and sources whose last ring group is short (from the rows,
  -- so registered rows may move it): 3.1's buffer voice 1 has two rows
  local sources = { S.constants.SOURCE_SYNTH, 2, S.constants.SOURCE_INPUT }
  local short = {}
  for voice_idx = 1, S.constants.NUM_VOICES do
    for _, source in ipairs(sources) do
      params:set("v" .. voice_idx .. "_source", source)
      local rows = voice_page_rows(voice_idx)
      local _, group = voice_page_group(rows, #rows)
      if #group < 4 then table.insert(short, { voice = voice_idx, source = source, size = #group }) end
    end
    params:set("v" .. voice_idx .. "_source", S.constants.SOURCE_SYNTH)
  end
  assert_true(#short > 0, "some voice has a short last group")
  for _, case in ipairs(short) do
    local where = "voice " .. case.voice .. " source " .. case.source
    S.selected_voice = case.voice
    params:set("v" .. case.voice .. "_source", case.source)
    local rows = voice_page_rows(case.voice)
    place_voice_cursor(#rows)
    local _, group = voice_page_group(rows, S.cursors.voice)
    assert_equal(#group, case.size, where .. ": the last group")
    local before = {}
    for _, row in ipairs(rows) do
      if row.param_id then before[row.param_id] = params:get(row.param_id) end
    end
    local density = params:get("master_density")
    for ring = case.size + 1, 4 do context.arc.turn(1, ring, 100) end
    for param_id, value in pairs(before) do
      assert_equal(params:get(param_id), value, where .. ": rings past the group leave " .. param_id)
    end
    assert_equal(params:get("master_density"), density)
    arc_redraw()
    for ring = case.size + 1, 4 do assert_ring_dark(device, ring, where .. ": VOICE ring " .. ring) end
    params:set("v" .. case.voice .. "_source", S.constants.SOURCE_SYNTH)
  end
  -- the rows shrinking under the cursor (buffer -> input on voice 1: the
  -- synth section goes) move the group with it
  S.selected_voice = 1
  params:set("v1_source", 2)
  place_voice_cursor(#voice_page_rows(1))
  params:set("v1_source", S.constants.SOURCE_INPUT)
  context.arc.turn(1, 4, 40)
  arc_redraw()
  local rows = voice_page_rows(1)
  local _, group = voice_page_group(rows, S.cursors.voice)
  local holds_cursor = false
  for _, index in ipairs(group) do holds_cursor = holds_cursor or index == S.cursors.voice end
  assert_true(holds_cursor, "input: the group holds the cursor")
  assert_true(rows[S.cursors.voice].selectable, "on a selectable row")
  for ring = #group + 1, 4 do assert_ring_dark(device, ring, "input: ring " .. ring .. " dark") end
end)

test("SEQ rings move the step, set its level, the tempo and the voice row", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  local S = local_value("S")
  local C = S.constants
  S.selected_voice = 1
  show_page("SEQ")
  S.cursors.seq_step = 1
  context.arc.turn(1, 1, 10)
  assert_equal(S.cursors.seq_step, 2, "ring 1: 10 ticks a step")
  context.arc.turn(1, 1, 5); context.arc.turn(1, 1, 4)
  assert_equal(S.cursors.seq_step, 2, "9 ticks carried")
  context.arc.turn(1, 1, -9)
  assert_equal(S.cursors.seq_step, 2)
  context.arc.turn(1, 1, 1000)
  assert_equal(S.cursors.seq_step, C.PATTERN_LENGTH, "the step stops at the last")
  context.arc.turn(1, 1, -1000)
  assert_equal(S.cursors.seq_step, 1, "and at the first")
  context.arc.turn(1, 1, 10)
  -- ring 2: the step's level, with the grid following
  local grid_redraws = 0
  local real_grid_redraw = grid_redraw
  grid_redraw = function(...) grid_redraws = grid_redraws + 1; return real_grid_redraw(...) end
  S.patterns[1][2] = 0
  context.arc.turn(1, 2, 30)
  grid_redraw = real_grid_redraw
  assert_equal(S.patterns[1][2], 3, "ring 2: 10 ticks a level")
  assert_true(grid_redraws > 0, "a level edit redraws the grid")
  context.arc.turn(1, 2, 1000)
  assert_equal(S.patterns[1][2], C.MAX_STEP_LEVEL, "levels stop at MAX_STEP_LEVEL")
  context.arc.turn(1, 2, -1000)
  assert_equal(S.patterns[1][2], 0, "and at 0 (off)")
  assert_equal(S.patterns[1][1], 0, "only the cursor's step changes")
  -- the level carry belongs to its step
  context.arc.turn(1, 2, 9)
  context.arc.turn(1, 1, 10)   -- step 3
  context.arc.turn(1, 2, 1)
  assert_equal(S.patterns[1][3], 0, "step 2's carried ticks never set step 3")
  -- ring 3: tempo, one BPM per 10 ticks
  local tempo = params:get("tempo")
  context.arc.turn(1, 3, 20)
  assert_equal(params:get("tempo"), tempo + 2, "ring 3: 10 ticks a BPM")
  -- ring 4: the voice row, 20 ticks a voice
  context.arc.turn(1, 4, 19)
  assert_equal(S.selected_voice, 1, "19 ticks keep the voice")
  context.arc.turn(1, 4, 1)
  assert_equal(S.selected_voice, 2, "ring 4: 20 ticks a voice")
  context.arc.turn(1, 4, 1000)
  assert_equal(S.selected_voice, C.NUM_VOICES, "the voice stops at the last")
  S.patterns[C.NUM_VOICES][3] = 0
  context.arc.turn(1, 2, 10)
  assert_equal(S.patterns[C.NUM_VOICES][3], 1, "ring 2 edits the selected voice's row")
end)

-- 3.9's grid sequencer, package 1b: SEQ's level ring writes through the
-- sequencer's one writer of a level, which asks the gate rule
test("SEQ's level ring writes through set_level, which asks the gate rule", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  local S = local_value("S")
  local seq = S.lib.sequencer
  local writes = {}
  local real_set_level = seq.set_level
  seq.set_level = function(voice_idx, step, level)
    writes[#writes + 1] = voice_idx .. ":" .. step .. ":" .. level
    return real_set_level(voice_idx, step, level)
  end
  S.selected_voice = 1
  show_page("SEQ")
  S.cursors.seq_step = 4
  pattern_clock_start()
  context.clear_engine_calls()
  context.arc.turn(1, 2, 30)
  assert_equal(table.concat(writes, " "), "1:4:3", "ring 2 sets voice 1's step 4 to 3 through set_level")
  context.arc.turn(1, 2, -1000)
  seq.set_level = real_set_level
  assert_equal(writes[#writes], "1:4:0", "and back to 0")
  local gates = {}
  for _, call in ipairs(context.engine_calls) do
    if call.name == "setGrainParam" and call.args[1] == 0 and call.args[2] == "seqGate" then gates[#gates + 1] = call.args[3] end
  end
  assert_equal(table.concat(gates, " "), "1 0", "the pulse voice closed by its only step, opened when it is gone")
  pattern_clock_stop()
end)

test("SEQ and SCENES rings draw their position fractions", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  local C = S.constants
  S.selected_voice = 1
  show_page("SEQ")
  S.cursors.seq_step = C.PATTERN_LENGTH
  S.patterns[1][C.PATTERN_LENGTH] = C.MAX_STEP_LEVEL
  arc_redraw()
  assert_ring_fraction(device, 1, 1, "SEQ ring 1 at the last step")
  assert_ring_fraction(device, 2, 1, "SEQ ring 2 at level 15")
  assert_ring_fraction(device, 3, param_fraction("tempo"), "SEQ ring 3 tempo", true)
  assert_ring_fraction(device, 4, 0, "SEQ ring 4 at voice 1", true)
  S.cursors.seq_step = 9
  S.selected_voice = 4
  S.patterns[4][9] = 5
  arc_redraw()
  assert_ring_fraction(device, 1, 8 / (C.PATTERN_LENGTH - 1), "SEQ ring 1 at step 9", true)
  assert_ring_fraction(device, 2, 5 / C.MAX_STEP_LEVEL, "SEQ ring 2 at level 5", true)
  assert_ring_fraction(device, 4, 3 / (C.NUM_VOICES - 1), "SEQ ring 4 at voice 4", true)
  show_page("SCENES")
  local stops = C.NUM_SCENES + #C.SCENES_FIELDS
  assert_equal(stops, 23, "ring 1 runs over the sixteen slots and the seven fields")
  S.cursors.scene = stops
  arc_redraw()
  assert_ring_fraction(device, 1, 1, "SCENES ring 1 at the last field")
  assert_ring_fraction(device, 2, param_fraction("scene_transition_time"), "SCENES ring 2 transition time")
  assert_ring_fraction(device, 3, param_fraction("morph"), "SCENES ring 3 the morph")
  assert_ring_fraction(device, 4, param_fraction("morph_b"), "SCENES ring 4 morph B", true)
  S.cursors.scene = 4
  arc_redraw()
  assert_ring_fraction(device, 1, 3 / (stops - 1), "SCENES ring 1 at slot 4", true)
  S.cursors.scene = 1
  arc_redraw()
  assert_ring_fraction(device, 1, 0, "SCENES ring 1 at slot 1", true)
end)

test("SCENES ring 1 moves the cursor and ring 2 the transition time", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  local S = local_value("S")
  local C = S.constants
  show_page("SCENES")
  S.cursors.scene = 1
  context.arc.turn(1, 1, 10)
  assert_equal(S.cursors.scene, 2, "ring 1: 10 ticks a stop")
  context.arc.turn(1, 1, 25)
  assert_equal(S.cursors.scene, 4, "25 ticks: two stops, 5 carried")
  context.arc.turn(1, 1, 5)
  assert_equal(S.cursors.scene, 5, "the carry counts")
  context.arc.turn(1, 1, 1000)
  assert_equal(S.cursors.scene, 23, "past the slots into the fields, to the last")
  context.arc.turn(1, 1, -1000)
  assert_equal(S.cursors.scene, 1, "back to slot 1")
  local transition = params:get("scene_transition_time")
  context.arc.turn(1, 2, 100)
  assert_true(params:get("scene_transition_time") > transition, "ring 2 raises the transition time")
  local before = params:get("scene_transition_time")
  for _, ring in ipairs({ 3, 4 }) do context.arc.turn(1, ring, 100) end
  assert_equal(params:get("scene_transition_time"), before, "rings 3-4 leave the transition time")
  assert_equal(S.cursors.scene, 1, "and the cursor")
  -- a cursor move disarms an overwrite confirmation, as E2 does
  S.scenes_page.armed_slot = 1
  S.scenes_page.armed_until = util.time() + 10
  context.arc.turn(1, 1, 5)
  assert_equal(S.scenes_page.armed_slot, 1, "a part-turn leaves it armed")
  context.arc.turn(1, 1, 5)
  assert_true(S.scenes_page.armed_slot == nil, "moving the cursor disarms")
  redraw()
  assert_true(hint_text(context) ~= "ALT+K3: overwrite S1", "the hint row no longer asks")
end)

test("SCENES ring 1 moves the cursor through the page's move_cursor", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  local S = local_value("S")
  show_page("SCENES")
  local real = S.lib.pages_scenes.move_cursor
  local targets = {}
  S.lib.pages_scenes.move_cursor = function(slot) table.insert(targets, slot); real(slot) end
  context.arc.turn(1, 1, 20)
  S.lib.pages_scenes.move_cursor = real
  assert_equal(table.concat(targets, ","), "3", "two stops from slot 1: move_cursor(3)")
  assert_equal(S.cursors.scene, 3, "the cursor moved")
end)

-- 3.4 (design §9.4): ring 1 runs over the 16 slots and the fields (seven since 3.7)
test("SCENES ring 1 runs over 23 stops, ring 2 is the transition time, the button recalls through the quantizer", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  show_page("SCENES")
  S.lib.pages_scenes.move_cursor(1)
  context.arc.turn(1, 1, 150)
  assert_equal(S.cursors.scene, 16, "150 ticks from slot 1: slot 16, in bank 2")
  context.arc.turn(1, 1, 10)
  assert_equal(S.cursors.scene, 17, "then the first field")
  context.arc.turn(1, 1, 1000)
  assert_equal(S.cursors.scene, 23, "and the last of the 23 stops")
  S.lib.pages_scenes.move_cursor(9); arc_redraw()
  assert_ring_fraction(device, 1, 8 / 22, "slot 9 is 8/22 of the way", true)
  assert_ring_fraction(device, 2, param_fraction("scene_transition_time"), "ring 2 the transition time")
  capture_scene(9)
  local scheduled = {}
  local real_schedule = S.lib.quantize.schedule
  S.lib.quantize.schedule = function(action_key, fn, label)
    table.insert(scheduled, action_key .. " " .. label); fn(); return true
  end
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  S.lib.quantize.schedule = real_schedule
  assert_equal(table.concat(scheduled, ","), "scene S9", "the button schedules the recall of slot 9")
  assert_equal(S.current_scene, 9, "which recalls it at once")
end)

test("page and arc files keep to their record fields", function()
  local ARC_FIELDS = { arc_delta = true, arc_redraw = true, arc_alt_delta = true, arc_alt_redraw = true }
  local PAGE_FIELDS = { "name", "draw", "hints", "enc", "key", "alt_enc", "alt_key", "key_release",
    "alt_key_release", "enter", "leave", "arc_button", "header_status", "layout_states" }
  local files = { ["lib/arc/main.lua"] = true, ["lib/arc/voice.lua"] = true,
    ["lib/arc/seq.lua"] = true, ["lib/arc/scenes.lua"] = true }
  local seen = 0
  for _, source in ipairs(read_lua_sources()) do
    if files[source.path] then
      seen = seen + 1
      local sanitized = h.sync_check.sanitize_lua(source.text)
      local fields = {}
      for field in sanitized:gmatch("%.([%a_][%w_]*)%s*=[^=]") do fields[field] = true end
      for field in sanitized:gmatch("[{,]%s*([%a_][%w_]*)%s*=[^=]") do fields[field] = true end
      for _, field in ipairs(PAGE_FIELDS) do
        assert_true(not fields[field], source.path .. " sets the page field " .. field)
      end
      assert_true(fields.arc_delta and fields.arc_redraw, source.path .. " sets arc_delta and arc_redraw")
    end
  end
  assert_equal(seen, 4, "the four ring files this package owns")
  load_strata()
  local S = local_value("S")
  for _, name in ipairs({ "MAIN", "VOICE", "SEQ", "SCENES" }) do
    local record = S.registry.pages[S.constants.UI_PAGES.index[name]]
    for field in pairs(ARC_FIELDS) do
      local wanted = name == "MAIN" or (field ~= "arc_alt_delta" and field ~= "arc_alt_redraw")
      assert_equal(type(record[field]), wanted and "function" or "nil", name .. "." .. field)
    end
  end
end)

-- #439: the LED level of every ring in each state the notes list
test("ring brightness: MAIN, VOICE, SEQ, SCENES, FX, LFO, BUFFER and MOD draw the levels the notes give", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  local function levels() local out = {} for n = 1, 4 do out[n] = device.segments[n] and device.segments[n].level end return out end
  local function assert_levels(expected, where)
    local got = levels()
    for n = 1, 4 do assert_equal(got[n], expected[n], where .. " ring " .. n) end
  end
  S.selected_voice = 1
  -- MAIN: running 15/15/12/12, stopped 15/4/3/3; ALT 12 running, 3 stopped
  show_page("MAIN")
  S.voices[1].active = true; arc_redraw()
  assert_levels({15, 15, 12, 12}, "MAIN running")
  S.voices[1].active = false; arc_redraw()
  assert_levels({15, 4, 3, 3}, "MAIN stopped")
  params:set("v1_pan", 0.5)  -- at 0 the pan ring is one dim LED, not a segment
  key(1, 1)
  S.voices[1].active = true; arc_redraw()
  assert_levels({12, 12, 12, 12}, "MAIN ALT running")
  S.voices[1].active = false; arc_redraw()
  assert_levels({3, 3, 3, 3}, "MAIN ALT stopped")
  key(1, 0)
  -- VOICE: the cursor row's ring 15, the others 12 (read at LED 1, which a
  -- ring at its first value lights alone)
  show_page("VOICE"); arc_redraw()
  local cursor_ring
  for n = 1, 4 do if device:get_led(n, 1) == 15 then cursor_ring = n end end
  assert_true(cursor_ring ~= nil, "VOICE has a ring at 15")
  for n = 1, 4 do
    if device:get_led(n, 1) > 0 then assert_equal(device:get_led(n, 1), n == cursor_ring and 15 or 12, "VOICE ring " .. n) end
  end
  -- SEQ, SCENES, FX
  show_page("SEQ")
  S.cursors.seq_step = 2; S.patterns[2][2] = 3; S.selected_voice = 2
  arc_redraw()
  assert_levels({15, 15, 12, 12}, "SEQ")
  S.selected_voice = 1
  show_page("SCENES"); S.cursors.scene = 2; arc_redraw()
  assert_levels({12, 12, 12, 12}, "SCENES")
  show_page("FX"); arc_redraw()
  assert_levels({12, 12, 12, 12}, "FX")
  params:set("shimmer_delay", 0.5); params:set("shimmer_reverb", 0.5)  -- at 0 a ring draws no segment
  key(1, 1); arc_redraw()
  assert_levels({12, 12, 12, 12}, "FX ALT")
  key(1, 0)
  -- LFO: depth rings 15 while running, 4 off; ring 4 at 12
  show_page("LFO")
  params:set("strata_lfo1", 1); params:set("strata_lfo2", 0); params:set("strata_lfo3", 0)
  arc_redraw()
  assert_levels({15, 4, 4, 12}, "LFO")
  -- BUFFER: 15 for a buffer source, 4 otherwise; ALT ring 4 always 12, ALT ring 3 follows the voice
  show_page("BUFFER")
  params:set_raw("v1_buf_scan", 1)  -- at 0 the scan ring is one dim LED, not a segment
  params:set("v1_source", 2); arc_redraw()
  assert_levels({15, 15, 15, 15}, "BUFFER buffer source")
  key(1, 1); arc_redraw()
  assert_levels({15, 15, 15, 12}, "BUFFER ALT buffer source")
  key(1, 0)
  params:set("v1_source", 1); arc_redraw()
  assert_levels({4, 4, 4, 4}, "BUFFER synth source")
  key(1, 1); arc_redraw()
  assert_levels({4, 4, 4, 12}, "BUFFER ALT synth source")
  key(1, 0)
  -- MOD (2a): 12, a routing's depth ring 4 while it is off or incomplete
  params:set("v1_source", 1)
  show_page("MOD")
  local pages_mod = S.lib.pages_mod
  for macro = 1, 4 do params:set("macro_" .. macro, 0.5) end
  pages_mod.place("bank"); arc_redraw()
  assert_levels({12, 12, 12, 12}, "MOD's macros")
  key(1, 1); params:set("morph_b", 3); arc_redraw()
  assert_levels({12, 12, 12, 12}, "MOD ALT")
  key(1, 0)
  for k = 5, 8 do
    S.lib.matrix.set_routing(k, "lfo1", "reverb_mix"); params:set("matrix_" .. k .. "_depth", 30)
  end
  params:set("matrix_6", 0)                                     -- off
  S.lib.matrix.set_routing(8, "lfo1", "")                       -- incomplete
  pages_mod.place("routing:5"); arc_redraw()
  assert_levels({12, 4, 12, 4}, "MOD's routings: R6 off, R8 incomplete")
  key(3, 1); key(3, 0)                                          -- the routing view of R5
  S.lib.matrix.set_routing(5, "lfo2", "reverb_mix"); arc_redraw()
  assert_levels({12, 12, 12, 12}, "MOD's routing view")
  key(2, 1); key(2, 0)
  S.lib.macros.set_target(1, 2, "reverb_mix", 0.25, 0.75)
  pages_mod.place("source:macro1"); key(3, 1); key(3, 0)      -- the target view of M1
  enc(2, 1); arc_redraw()
  assert_levels({12, 12, 12, 12}, "MOD's target view")
end)

-- #439: reconcile's redraw
test("the menu closing after an arc moved draws its rings on the next frame", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  show_page("MAIN"); next_frame(context)
  _menu.set_mode(true)
  context.arc.reassign(1, 3)
  next_frame(context)  -- nothing but reconcile (the menu's close hook) may ask for the next draw
  local moved = context.arc.vports[3].device
  local refreshes = moved.refresh_count
  next_frame(context)
  assert_equal(moved.refresh_count, refreshes, "nothing draws before the hook runs")
  local_value("S").lib.arc_core.reconcile()
  next_frame(context)
  assert_equal(moved.refresh_count, refreshes + 1, "the moved arc's rings draw on the next frame")
  assert_true(moved.segments[1] ~= nil, "ring 1 is drawn")
  _menu.set_mode(false)
end)

-- #510: a position at its first stop is not a ring that is off
test("a whole-step position ring at its first position lights at least one LED", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  local function lit(ring)
    local count = 0
    for x = 1, 64 do if device:get_led(ring, x) > 0 then count = count + 1 end end
    return count
  end
  S.selected_voice = 1
  show_page("SEQ")
  S.cursors.seq_step = 1
  S.patterns[1][1] = 0
  arc_redraw()
  assert_true(lit(1) >= 1, "SEQ ring 1 at step 1")
  assert_true(lit(2) >= 1, "SEQ ring 2 at level 0")
  assert_true(lit(4) >= 1, "SEQ ring 4 at voice 1")
  S.patterns[1][1] = 5; S.cursors.seq_step = 2; arc_redraw()
  assert_true(lit(1) > lit(4), "later positions still light more")
  show_page("SCENES")
  S.cursors.scene = 1
  arc_redraw()
  assert_true(lit(1) >= 1, "SCENES ring 1 at slot 1")
  -- #1952: every ring stepping whole values of an option or number param
  -- lights LED 1 at the param's first value, and only LED 1
  local function at_first(ring, where)
    assert_equal(lit(ring), 1, where .. ": one LED at the first value")
    assert_true(device:get_led(ring, 1) > 0, where .. ": LED 1 lit")
  end
  params:set("morph_b", 1); arc_redraw()
  at_first(4, "SCENES ring 4 at morph B scene 1")
  show_page("MOD"); key(1, 1); arc_redraw()
  at_first(4, "MOD's ALT ring 4 at morph B scene 1")
  key(1, 0)
  local selected_lfo = S.selected_lfo
  params:set("strata_lfo" .. selected_lfo .. "_mode", 2)
  params:set("strata_lfo" .. selected_lfo .. "_division", 1)
  show_page("LFO"); arc_redraw()
  at_first(4, "LFO ring 4 at the first clocked division")
  local min_tempo = param_range("tempo")
  params:set("tempo", min_tempo)
  show_page("SEQ"); arc_redraw()
  at_first(3, "SEQ ring 3 at the slowest tempo")
  local slowest = device:get_led(3, 1)
  params:set("tempo", min_tempo + 1); arc_redraw()
  assert_equal(device:get_led(3, 1), slowest, "SEQ ring 3 a BPM above the slowest: LED 1 no dimmer (round 1)")
  -- VOICE: the type row (an option of its own), an option row and a number row
  show_page("VOICE")
  local function voice_ring(param_id)
    local index = S.lib.pages_voice.row_of(param_id)
    place_voice_cursor(index)
    local _, row_indices = voice_page_group(voice_page_rows(1), S.cursors.voice)
    for n, row_index in ipairs(row_indices) do
      if row_index == index then return n end
    end
  end
  params:set("v1_type", 1)
  local ring = voice_ring("v1_type"); arc_redraw()
  at_first(ring, "VOICE's type row at the first type")
  params:set("v1_grain_mode", 1)
  ring = voice_ring("v1_grain_mode"); arc_redraw()
  at_first(ring, "VOICE's grain mode row at continuous")
  params:set("v1_mod_source_1", 0)
  ring = voice_ring("v1_mod_source_1"); arc_redraw()
  at_first(ring, "VOICE's mod source row at none")
end)

---------------------------------------------------------------------------
-- 3.4 (design 8.6, 8.7; task 2b): SEQ's edit view and the step editor's rings

-- ALT+K2 held past the hold time on SEQ: the edit view opens
local function open_seq_edit_view(context)
  key(1, 1); key(2, 1)
  context.clock.run_for(local_value("S").constants.ALT_HOLD_SECONDS + 0.05)
  key(2, 0); key(1, 0)
end

test("the step editor's rings edit pos, pitch, size and prob, and with ALT ratchet, note, bookmark and level", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  local seq = S.lib.sequencer
  S.buffers[1].seconds = 8
  params:set("v2_source", S.constants.SOURCE_SYNTH + 1)  -- a buffer voice: its bookmarks are set
  params:set("v2_buf_pos", 0.5); params:set("v2_grain_pitch", 1); params:set("v2_grain_size", 0.2)
  show_page("SEQ")
  S.cursors.seq_step = 1
  local tempo = params:get("tempo")
  assert_true(S.lib.pages_seq.open_step_editor(2, 7, 1))
  -- ring 1: pos, from off at the stored 0.5; a full turn is the whole range
  context.arc.turn(1, 1, 256)
  assert_near(seq.step_attr(2, 7, "pos"), 0.75, 1e-9, "a quarter turn from the stored 0.5")
  assert_near(params:get("v2_buf_pos"), 0.5, 1e-9, "the stored position stays")
  assert_equal(S.cursors.seq_step, 1, "SEQ's ring 1 is not reached")
  context.arc.turn(1, 1, -2000)
  assert_near(seq.step_attr(2, 7, "pos"), 0, 1e-9, "down to the range's start")
  context.arc.turn(1, 1, -1)
  assert_equal(seq.step_attr(2, 7, "pos"), nil, "a turn below it: off")
  -- ring 2: pitch (0.25-4): a quarter turn from the stored 1 adds 0.9375
  context.arc.turn(1, 2, 256)
  assert_near(seq.step_attr(2, 7, "pitch"), 1.9375, 1e-9)
  -- ring 3: size (0.01-0.5 in steps of 0.01): a quarter turn from the stored
  -- 0.2 is 0.3225, 0.32 on the step; single ticks add up to a step
  context.arc.turn(1, 3, 256)
  assert_near(seq.step_attr(2, 7, "size"), 0.32, 1e-9)
  for _ = 1, 21 do context.arc.turn(1, 3, 1) end
  assert_near(seq.step_attr(2, 7, "size"), 0.33, 1e-9, "21 single ticks add 0.01005: one step, to 0.33")
  assert_equal(params:get("tempo"), tempo, "SEQ's ring 3 is not reached")
  -- ring 4: prob in whole percents (a turn for 0-100), from off (100 %)
  context.arc.turn(1, 4, -205)
  assert_equal(seq.step_attr(2, 7, "prob"), 80, "205 ticks down: 20 percent")
  context.arc.turn(1, 4, 1000)
  assert_equal(seq.step_attr(2, 7, "prob"), nil, "back up to 100 %: it plays always")
  -- with ALT: ratchet, note, bookmark and level, 20 ticks a step
  key(1, 1)
  context.arc.turn(1, 1, 19)
  assert_equal(seq.step_attr(2, 7, "ratchet"), nil, "19 ticks: no step yet")
  context.arc.turn(1, 1, 1)
  assert_equal(seq.step_attr(2, 7, "ratchet"), 2, "20 ticks: two hits")
  context.arc.turn(1, 2, 60)
  assert_equal(seq.step_attr(2, 7, "notes")[1], 3, "a note from off starts at 0")
  context.arc.turn(1, 2, -400)
  assert_equal(seq.step_attr(2, 7, "notes")[1], -14)
  context.arc.turn(1, 2, -20)
  assert_equal(seq.step_attr(2, 7, "notes"), nil, "below -14: off")
  context.arc.turn(1, 3, 40)
  assert_equal(seq.step_attr(2, 7, "bookmark"), 2)
  context.arc.turn(1, 4, 100)
  assert_equal(S.patterns[2][7], 5, "100 ticks: level 5")
  assert_equal(S.selected_voice, 1, "SEQ's ring 4 is not reached")
  key(1, 0)
  -- the rings: a set lock bright at param_value_fraction, an off one dim at
  -- the stored value
  arc_redraw()
  assert_near(device.segments[2].to, 0.45 * math.pi * 2, 1e-9, "pitch 1.9375 is 0.45 of 0.25-4")
  assert_equal(device.segments[2].level, 15, "a set lock is bright")
  assert_near(device.segments[1].to, 0.5 * math.pi * 2, 1e-9, "pos off: at the stored 0.5")
  assert_equal(device.segments[1].level, 4, "and dim")
  key(1, 1); arc_redraw()
  assert_near(device.segments[3].to, position_angle((2 - 1) / (4 - 1)), 1e-9, "ALT ring 3: bookmark 2 of 1-4")
  assert_near(device.segments[4].to, position_angle(5 / 15), 1e-9, "ALT ring 4: level 5 of 15")
  key(1, 0)
  S.lib.pages_seq.close_step_editor(1)
end)

test("the step editor's bookmark ring is dark and ignored without a set bookmark", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  S.lib.pages_seq.open_step_editor(1, 1, 1)  -- voice 1 plays its synth
  key(1, 1)
  context.arc.turn(1, 3, 100)
  assert_equal(S.lib.sequencer.step_attr(1, 1, "bookmark"), nil, "no bookmark set")
  arc_redraw()
  assert_ring_dark(device, 3, "ALT ring 3 without bookmarks")
  key(1, 0)
  S.lib.pages_seq.close_step_editor(1)
end)

-- #1960: an off attribute's ring dim, a set one bright, on the whole-step
-- rings (prob, and with ALT ratchet) as on the locks
test("the step editor's whole-step rings are drawn dim while off and bright while set", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  local ARC_SEQ = upvalue_of(S.lib.pages_seq.step_editor_owner.arc_redraw, "ARC_SEQ")
  assert_true(ARC_SEQ, "SEQ's ring constants")
  assert_true(ARC_SEQ.editor_off_level ~= ARC_SEQ.editor_set_level, "two levels to tell apart")
  assert_true(S.lib.pages_seq.open_step_editor(1, 3, 1))
  arc_redraw()
  assert_equal(device.segments[4].level, ARC_SEQ.editor_off_level, "prob off (100 %): dim")
  context.arc.turn(1, 4, -205)
  assert_equal(S.lib.sequencer.step_attr(1, 3, "prob"), 80)
  arc_redraw()
  assert_equal(device.segments[4].level, ARC_SEQ.editor_set_level, "prob set: bright")
  key(1, 1); arc_redraw()
  assert_equal(device:get_led(1, 1), ARC_SEQ.editor_off_level, "ratchet off: LED 1, dim")
  context.arc.turn(1, 1, 20)
  assert_equal(S.lib.sequencer.step_attr(1, 3, "ratchet"), 2)
  arc_redraw()
  assert_equal(device.segments[1].level, ARC_SEQ.editor_set_level, "ratchet set: bright")
  key(1, 0)
  S.lib.pages_seq.close_step_editor(1)
end)

test("the step editor's carried ticks belong to its step", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  local S = local_value("S")
  S.lib.pages_seq.open_step_editor(3, 2, 1)
  key(1, 1)
  context.arc.turn(1, 4, 15)                          -- ALT ring 4, the level: 15 ticks carried
  enc(2, 1)                                           -- ALT+E2: step 3
  context.arc.turn(1, 4, 5)
  assert_equal(S.patterns[3][3], 0, "step 2's carried ticks never set step 3")
  assert_equal(S.patterns[3][2], 0)
  key(1, 0)
  S.lib.pages_seq.close_step_editor(1)
end)

test("the edit view on SEQ keeps SEQ's rings", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  local S = local_value("S")
  S.selected_voice = 1
  show_page("SEQ")
  open_seq_edit_view(context)
  S.cursors.seq_step = 1
  context.arc.turn(1, 1, 10)
  assert_equal(S.cursors.seq_step, 2, "ring 1 moves the edited step")
  context.arc.turn(1, 2, 30)
  assert_equal(S.patterns[1][2], 3, "ring 2 its level")
  context.screen.clear(); redraw()
  assert_true(h.screen_shows(context, "v1 step 2"), "the edit view follows the step")
end)

-- 3.4 (package 2a): MOD's rings (lib/arc/mod.lua) and SCENES rings 3-4
---------------------------------------------------------------------------

local tap = h.tap

-- A fresh script on MOD with an arc, the cursor on the list row `id`
local function mod_with_arc(id)
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  show_page("MOD")
  if id then assert_true(S.lib.pages_mod.place(id), "MOD has a row " .. id) end
  return context, device, S
end

test("MOD's rings follow the shown bank, the section and the view", function()
  local context, device, S = mod_with_arc("bank")
  local macros = S.lib.macros
  -- the list view: the shown bank's four macros
  for ring = 1, 4 do
    context.arc.turn(1, ring, 512)
    assert_near(params:get("macro_" .. ring), 0.5, 1e-6, "ring " .. ring .. ": macro " .. ring .. " in bank 1")
  end
  arc_redraw()
  assert_ring_fraction(device, 1, param_fraction("macro_1"), "ring 1 shows macro 1")
  macros.set_bank(4)
  context.arc.turn(1, 1, 256)
  assert_near(params:get("macro_13"), 0.25, 1e-6, "bank 4: ring 1 is macro 13")
  context.arc.turn(1, 4, 1024)
  assert_near(params:get("macro_16"), 1, 1e-6, "ring 4 is macro 16")
  -- ALT: morph, scatter depth and rate, morph B in whole steps
  key(1, 1)
  context.arc.turn(1, 1, 512)
  assert_near(params:get("morph"), 0.5, 1e-6, "ALT ring 1 the morph")
  context.arc.turn(1, 2, 1024)
  assert_equal(params:get("scatter_depth"), 100, "ALT ring 2 the scatter depth")
  local rate = params:get("scatter_rate")
  context.arc.turn(1, 3, 100)
  assert_true(params:get("scatter_rate") > rate, "ALT ring 3 the scatter rate")
  context.arc.turn(1, 4, 19)
  assert_equal(params:get("morph_b"), 2, "19 ticks keep morph B")
  context.arc.turn(1, 4, 1)
  assert_equal(params:get("morph_b"), 3, "20 ticks a scene")
  arc_redraw()
  assert_ring_fraction(device, 1, param_fraction("morph"), "ALT ring 1 shows the morph")
  key(1, 0)
  -- the matrix section: the four routings around the cursor's depths
  S.lib.pages_mod.place("routing:6")
  context.arc.turn(1, 1, 256)
  assert_equal(params:get("matrix_5_depth"), 50, "ring 1 R5's depth (R5-R8)")
  context.arc.turn(1, 4, -256)
  assert_equal(params:get("matrix_8_depth"), -50, "ring 4 R8's")
  arc_redraw()
  assert_true(device.segments[4].from > math.pi, "a negative depth fills from the top, counter-clockwise")
  -- the button there toggles the cursor's routing
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  assert_equal(params:get("matrix_6"), 0, "the button turns R6 off")
  -- elsewhere it toggles scatter, presses a recorder, shows the next bank
  S.lib.pages_mod.place("scatter_rate")
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  assert_equal(params:get("scatter"), 1, "the button toggles scatter")
  S.lib.pages_mod.place("source:gesture2")
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  assert_equal(S.lib.gestures.state(2), "recording", "on a gesture row it presses the recorder")
  S.lib.gestures.clear(2)
  S.lib.pages_mod.place("bank")
  macros.set_bank(4)
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  assert_equal(macros.bank(), 1, "on the bank row it shows the next bank, 4 wrapping to 1")
  S.lib.pages_mod.place("source:macro3")
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  assert_equal(macros.bank(), 2, "and on a macro row")
  -- the target view: min, max, the macro and the row
  macros.set_bank(1)
  S.lib.pages_mod.place("source:macro1")
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  tap(3)
  context.arc.turn(1, 1, 256)
  assert_near(S.macros[1].targets[1].min, 0.25, 1e-9, "ring 1 the row's min, 1024 ticks for 0-1")
  context.arc.turn(1, 2, -512)
  assert_near(S.macros[1].targets[1].max, 0.5, 1e-9, "ring 2 its max")
  arc_redraw()
  assert_ring_fraction(device, 1, 0.25, "ring 1 shows the min itself")
  assert_ring_fraction(device, 2, 0.5, "ring 2 the max")
  local macro = params:get("macro_1")
  context.arc.turn(1, 3, 100)
  assert_true(params:get("macro_1") > macro, "ring 3 the macro")
  context.arc.turn(1, 4, 40)
  context.arc.turn(1, 1, 102)
  assert_equal(S.macros[1].targets[1].min, 0.25, "ring 4 moved the row: row 1 is left alone")
  assert_equal(S.macros[1].targets[3].id, "", "an empty row takes no bound")
  tap(2)
  -- the routing view: depth, source, destination, the routing
  local matrix = S.lib.matrix
  S.lib.pages_mod.place("routing:2")
  tap(3)
  context.arc.turn(1, 1, 256)
  assert_equal(params:get("matrix_2_depth"), 50, "ring 1 the depth")
  context.arc.turn(1, 2, 20)
  assert_equal(matrix.routing(2).source, S.lib.mod_sources.list()[1].key, "ring 2 steps the source")
  context.arc.turn(1, 3, 40)
  assert_equal(matrix.routing(2).dest, matrix.destination_ids()[2], "ring 3 steps the destination")
  context.arc.turn(1, 4, 20)
  assert_equal(S.lib.pages_mod.routing(), 3, "ring 4 steps the routing")
  arc_redraw()
  assert_ring_fraction(device, 4, 2 / 15, "ring 4 at R3", true)
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  assert_equal(params:get("matrix_3"), 0, "the button toggles the routing shown")
end)

test("MOD's whole-step rings carry their ticks and forget them on a row, view or bank change", function()
  local context, device, S = mod_with_arc("scatter")
  -- ALT ring 4 (morph B): the carry, then a bank change forgets it
  key(1, 1)
  context.arc.turn(1, 4, 15); context.arc.turn(1, 4, 5)
  assert_equal(params:get("morph_b"), 3, "15 + 5 ticks: one scene")
  context.arc.turn(1, 4, 15)
  S.lib.macros.set_bank(2)
  context.arc.turn(1, 4, 5)
  assert_equal(params:get("morph_b"), 3, "a bank change forgot the 15")
  S.lib.pages_mod.place("source:gesture1")
  context.arc.turn(1, 4, 15)
  assert_equal(params:get("morph_b"), 3, "a section change forgot the 5 left")
  context.arc.turn(1, 4, 5)
  assert_equal(params:get("morph_b"), 4, "kept ticks step it")
  key(1, 0)
  -- the routing view: ring 2's carry belongs to its routing and its view
  S.lib.pages_mod.place("routing:1")
  tap(3)
  local matrix = S.lib.matrix
  context.arc.turn(1, 2, 15)
  context.arc.turn(1, 4, 20)                   -- R2
  context.arc.turn(1, 2, 5)
  assert_equal(matrix.routing(2).source, "", "a routing change forgot ring 2's ticks")
  assert_equal(matrix.routing(1).source, "", "and they stepped nothing")
  context.arc.turn(1, 3, 15)
  tap(2); tap(3)                               -- out of the view and back
  context.arc.turn(1, 3, 5)
  assert_equal(matrix.routing(2).dest, "", "a view change forgot ring 3's ticks")
  context.arc.turn(1, 3, 15); context.arc.turn(1, 3, 5)
  assert_equal(matrix.routing(2).dest, matrix.destination_ids()[1], "kept ticks step it")
  -- the target view: ring 4 (the row) forgets on a view change
  tap(2)
  S.lib.pages_mod.place("source:macro1")
  tap(3)
  context.arc.turn(1, 4, 15)
  tap(2); tap(3)
  context.arc.turn(1, 4, 5)
  assert_equal(S.lib.pages_mod.target_row(), 1, "the row ring's carry is gone")
  assert_true(device ~= nil)
end)

test("MOD's routing ring cancels learn armed for the routing it leaves", function()
  local context, _, S = mod_with_arc("routing:1")
  local matrix = S.lib.matrix
  tap(3); enc(2, 1)                           -- the routing view's dest row
  key(1, 1); tap(3); key(1, 0)
  assert_equal(matrix.learning(), 1, "learn armed for R1")
  context.arc.turn(1, 4, 19)
  assert_equal(matrix.learning(), 1, "part of a step: still R1, still armed")
  context.arc.turn(1, 4, 1)
  assert_equal(S.lib.pages_mod.routing(), 2, "ring 4 shows R2")
  assert_equal(matrix.learning(), nil, "R1's learn is canceled")
  delta_with_detent("v2_grain_size", 1, { source = "arc" })
  assert_equal(matrix.routing(1).dest, "", "a touch then sets nothing")
end)

-- #1960: the views keep their own rings with ALT (only the list view has
-- the morph and scatter rings)
test("MOD's routing view keeps its rings with ALT: ring 2 steps the source, morph and scatter stay", function()
  local context, _, S = mod_with_arc("routing:2")
  tap(3)                                       -- the routing view of R2
  assert_equal(S.lib.pages_mod.view(), "routing")
  local matrix = S.lib.matrix
  local morph, depth = params:get("morph"), params:get("scatter_depth")
  key(1, 1)
  context.arc.turn(1, 1, 256)
  context.arc.turn(1, 2, 20)
  key(1, 0)
  assert_equal(params:get("matrix_2_depth"), 50, "ALT ring 1 the routing's depth")
  assert_equal(matrix.routing(2).source, S.lib.mod_sources.list()[1].key, "ALT ring 2 steps the source")
  assert_equal(params:get("morph"), morph, "morph is left alone")
  assert_equal(params:get("scatter_depth"), depth, "and the scatter depth")
end)

-- #1960's round 1: the redraw with ALT keeps the view's rings too
test("MOD's routing view draws the same rings with ALT held as without", function()
  local _, device, S = mod_with_arc("routing:2")
  tap(3)
  assert_equal(S.lib.pages_mod.view(), "routing")
  params:set("morph", 0.75); params:set("morph_b", 5)
  local function drawn()
    arc_redraw()
    local rings = {}
    for ring = 1, 4 do
      local levels = {}
      for led = 1, 64 do levels[led] = device:get_led(ring, led) end
      rings[ring] = table.concat(levels, " ")
    end
    return rings
  end
  local plain = drawn()
  key(1, 1)
  local held = drawn()
  key(1, 0)
  for ring = 1, 4 do
    assert_equal(held[ring], plain[ring], "ring " .. ring .. ": the routing view's, not the list's ALT ring")
  end
end)

-- #1960: the routing ring's carry leaves out the routing it steps, so a
-- slow turn steps evenly
test("MOD's routing ring keeps its part-turn across the routing it moves to", function()
  local context, _, S = mod_with_arc("routing:1")
  tap(3)
  context.arc.turn(1, 4, 30)
  assert_equal(S.lib.pages_mod.routing(), 2, "30 ticks: one routing, 10 carried")
  context.arc.turn(1, 4, 15)
  assert_equal(S.lib.pages_mod.routing(), 3, "15 more and the 10 carried: a second routing")
end)

test("SCENES ring 3 sweeps morph and ring 4 steps morph_b", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  show_page("SCENES")
  context.arc.turn(1, 3, 512)
  assert_near(params:get("morph"), 0.5, 1e-6, "half a turn of ring 3: morph 50 %")
  context.arc.turn(1, 3, 512)
  assert_near(params:get("morph"), 1, 1e-6, "a full turn: 100 %")
  context.arc.turn(1, 4, 19)
  assert_equal(params:get("morph_b"), 2, "19 ticks keep morph B")
  context.arc.turn(1, 4, 21)
  assert_equal(params:get("morph_b"), 4, "40 ticks: two scenes")
  context.arc.turn(1, 4, 1000)
  assert_equal(params:get("morph_b"), local_value("S").constants.NUM_SCENES, "stops at the last scene")
  params:set("morph", 0.25); params:set("morph_b", 5); arc_redraw()
  assert_ring_fraction(device, 3, param_fraction("morph"), "ring 3 shows the morph")
  assert_ring_fraction(device, 4, param_fraction("morph_b"), "ring 4 morph B", true)
  -- a page change forgets ring 4's ticks
  context.arc.turn(1, 4, 15)
  show_page("FX"); show_page("SCENES")
  context.arc.turn(1, 4, 5)
  assert_equal(params:get("morph_b"), 5, "the carry is gone")
end)


test("the step editor's ALT ring 2 turns the note under the cursor", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  local seq = S.lib.sequencer
  show_page("SEQ")
  seq.set_step_attr(2, 7, "notes", {0, 4, 7})
  assert_true(S.lib.pages_seq.open_step_editor(2, 7, 1))
  local function enc(n, d) _G.enc(n, d) end
  -- the cursor opens on level, off the note rows: ring 2 turns the first note
  key(1, 1)
  context.arc.turn(1, 2, 20)
  assert_equal(seq.step_attr(2, 7, "notes")[1], 1, "the first note off the note rows")
  -- the cursor on note 3
  key(1, 0)
  for _ = 1, 40 do
    enc(2, 1)
    context.screen.clear(); redraw()
    local cursor = S.lib.pages_seq.editor_note_index()
    if cursor == 3 then break end
  end
  assert_equal(S.lib.pages_seq.editor_note_index(), 3, "the cursor reached note 3")
  key(1, 1)
  context.arc.turn(1, 2, 20)
  local notes = seq.step_attr(2, 7, "notes")
  assert_equal(notes[1], 1); assert_equal(notes[2], 4); assert_equal(notes[3], 8, "note 3 turned")
  -- ticks carried on note 3 never turn another note after the cursor moves
  context.arc.turn(1, 2, 10)
  key(1, 0); enc(2, -1); key(1, 1)
  assert_equal(S.lib.pages_seq.editor_note_index(), 2)
  context.arc.turn(1, 2, 10)
  assert_equal(seq.step_attr(2, 7, "notes")[2], 4, "the carried ticks were forgotten")
  context.arc.turn(1, 2, 10)
  assert_equal(seq.step_attr(2, 7, "notes")[2], 5, "twenty fresh ticks on note 2")
  -- the ring draws that note: 5 of -14..14
  arc_redraw()
  assert_near(device.segments[2].to, position_angle((5 + 14) / 28), 1e-9)
  key(1, 0)
  S.lib.pages_seq.close_step_editor(1)
end)

-- 3.7 (design §0.4, plan ruling 14): MOD's settings view on the arc
test("MOD's settings view: ring 1 the row, ring 2 the value, rings 3 and 4 dark", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  local log = {}
  local fields = {}
  for k = 1, 3 do
    fields[k] = { label = "f" .. k, value = function() return tostring(k) end,
      enc = function(d) log[#log + 1] = "f" .. k .. " " .. d end }
  end
  S.register_mod_source({ key = "probe", name = "PRB", section = "probes", range = { 0, 1 },
    value = function() return 0 end, fields = fields })
  show_page("MOD")
  assert_true(S.lib.pages_mod.open_settings("probe"))
  local function lit(ring)
    local count = 0
    for x = 1, 64 do if device:get_led(ring, x) > 0 then count = count + 1 end end
    return count
  end
  arc_redraw()
  assert_true(lit(1) > 0, "ring 1 shows the row")
  assert_equal(lit(3), 0, "ring 3 dark"); assert_equal(lit(4), 0, "ring 4 dark")
  context.arc.turn(1, 1, 20)
  assert_equal(S.mod_page.settings_row, 2, "ring 1: 20 ticks a row")
  context.arc.turn(1, 1, 100)
  assert_equal(S.mod_page.settings_row, 3, "the row stops at the last")
  context.arc.turn(1, 2, 45)
  assert_equal(table.concat(log, "; "), "f3 2", "ring 2: the row's enc, in whole steps")
  context.arc.turn(1, 2, 15)
  assert_equal(table.concat(log, "; "), "f3 2; f3 1", "the ticks carried")
  context.arc.turn(1, 2, 15)                  -- 15 carried on f3
  context.arc.turn(1, 1, -20)
  assert_equal(S.mod_page.settings_row, 2)
  context.arc.turn(1, 2, 5)
  assert_equal(#log, 2, "another row forgets the carry")
  context.arc.turn(1, 1, 20)
  context.arc.turn(1, 3, 100); context.arc.turn(1, 4, 100)
  assert_equal(#log, 2, "rings 3 and 4 do nothing")
  assert_equal(S.mod_page.view, "settings")
  key(1, 1); context.arc.turn(1, 2, 20); key(1, 0)
  assert_equal(log[#log], "f3 1", "with ALT the view keeps its rings")
  arc_redraw()
  assert_equal(lit(3), 0); assert_equal(lit(4), 0)
end)

-- The slice editor's rings (lib/arc/buffer.lua). Its slices and the
-- file's settings are packages 2b's and 2d's: doubles of the functions the
-- editor reads (h.slice_doubles' editor ones), set as fields of the real
-- modules after startup; slot 1 holds 2 s (96000 frames) in four equal
-- slices at 120 BPM
test("with the editor open the four rings pick, nudge, turn the amount and the tempo", function()
  local context = load_strata()
  finish_startup(context)
  local fake = h.slice_doubles(local_value("S"), nil, { editor = true })
  local device = context.arc.plug(1)
  local S = local_value("S")
  show_page("BUFFER")
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 2))
  fake.markers[1] = { 0, 12000, 24000, 48000 }
  local settings = S.lib.samples.settings(1)
  settings.mode, settings.count, settings.tempo = 2, 4, 120
  local editor = S.lib.ui_slice_editor
  assert_true(editor.open(1))
  local position = params:get("v1_buf_pos")
  -- ring 1 picks a marker, 20 ticks a step
  context.arc.turn(1, 1, 19)
  assert_equal(editor.state().marker, 1, "19 ticks: no step yet")
  context.arc.turn(1, 1, 1)
  assert_equal(editor.state().marker, 2, "20 ticks: marker 2")
  assert_equal(params:get("v1_buf_pos"), position, "BUFFER's ring 1 is not reached")
  -- ring 2 nudges it, a millisecond a tick, with ALT a tenth
  context.arc.turn(1, 2, 1)
  assert_equal(fake.log[#fake.log], "nudge 1 2 48")
  key(1, 1); context.arc.turn(1, 2, -1); key(1, 0)
  assert_equal(fake.log[#fake.log], "nudge 1 2 -5", "with ALT 4.8 frames, rounded")
  -- ring 3 turns the amount (count 2-64 in a turn), then makes the slices
  context.arc.turn(1, 3, 17)
  assert_equal(settings.count, 5, "17 ticks: one count of 62 in 1024 ticks")
  assert_equal(fake.made, 1, "the slices made again")
  -- ring 4 the tempo, 20-300 in a turn, in 0.1 steps
  context.arc.turn(1, 4, 11)
  assert_near(settings.tempo, 123, 1e-9, "11 ticks: 30 steps of 0.1")
  -- the rings
  arc_redraw()
  local turn = math.pi * 2
  -- (count 5 made five equal slices: markers 0, 19200, ...)
  assert_equal(table.concat(fake.markers[1], " "), "0 19200 38400 57600 76800")
  assert_near(device.segments[1].to, position_angle(1 / 4), 1e-9, "ring 1: marker 2 of 5")
  assert_near(device.segments[2].to, 19200 / 96000 * turn, 1e-6, "ring 2: the marker's place in the slot")
  assert_near(device.segments[3].to, position_angle(3 / 62), 1e-9, "ring 3: count 5 of 2-64")
  assert_near(device.segments[4].to, position_angle(103 / 280), 1e-9, "ring 4: 123 BPM of 20-300")
  -- closed: BUFFER's rings again
  editor.close()
  context.arc.turn(1, 1, 64)
  assert_true(params:get("v1_buf_pos") ~= position, "BUFFER's ring 1 turns the position again")
end)

-- #1952: the amount and tempo rings show a stepped value, so their first
-- value lights LED 1; only a file with no tempo leaves ring 4 dark
test("the slice editor's amount and tempo rings light LED 1 at their first value, and ring 4 is dark only with no tempo", function()
  local context = load_strata()
  finish_startup(context)
  local fake = h.slice_doubles(local_value("S"), nil, { editor = true })
  local device = context.arc.plug(1)
  local S = local_value("S")
  show_page("BUFFER")
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 2))
  fake.markers[1] = { 0, 48000 }
  local settings = S.lib.samples.settings(1)
  local SAMPLES = S.lib.samples.SAMPLES
  settings.mode, settings.count, settings.tempo = 2, SAMPLES.count_min, SAMPLES.tempo_min
  assert_true(S.lib.ui_slice_editor.open(1))
  local function lit(ring)
    local count = 0
    for led = 1, 64 do
      if device:get_led(ring, led) > 0 then count = count + 1 end
    end
    return count
  end
  arc_redraw()
  assert_equal(lit(3), 1, "count 2, the least: one LED"); assert_equal(device:get_led(3, 1), 15, "LED 1")
  assert_equal(lit(4), 1, "20 BPM, the least: one LED"); assert_equal(device:get_led(4, 1), 15, "LED 1")
  -- round 1: a value above the first is never dark or dimmer, and the
  -- next count (62 steps, fewer than the LEDs) looks different
  local function leds(ring)
    local levels = {}
    for led = 1, 64 do levels[led] = device:get_led(ring, led) end
    return table.concat(levels, " ")
  end
  local count_2 = leds(3)
  settings.count = SAMPLES.count_min + 1
  settings.tempo = SAMPLES.tempo_min + 0.1
  arc_redraw()
  assert_true(leds(3) ~= count_2, "count 3 looks different from count 2")
  assert_equal(device:get_led(3, 1), 15, "count 3: LED 1 at full")
  assert_equal(device:get_led(4, 1), 15, "20.1 BPM: LED 1 at full, not dark")
  settings.mode, settings.sensitivity = 3, 0
  arc_redraw()
  assert_equal(lit(3), 1, "sensitivity 0, the least: one LED")
  settings.sensitivity = 1
  arc_redraw()
  assert_equal(device:get_led(3, 1), 15, "sensitivity 1: LED 1 at full, as at 0")
  assert_true(lit(3) > 1, "sensitivity 1 looks different from 0")
  settings.tempo = nil
  arc_redraw()
  assert_equal(lit(4), 0, "no tempo: dark")
  S.lib.ui_slice_editor.close()
end)

-- 3.8 (package 1d): a voice-source voice's rings are an input voice's
test("MAIN ring 3 is grain pitch on a voice source", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  local S = local_value("S")
  show_page("MAIN")
  S.selected_voice = 1
  params:set("v1_source", S.constants.SOURCE_VOICE_FIRST + 2)   -- voice 3's ring
  local size, pitch = params:get("v1_grain_size"), params:get("v1_grain_pitch")
  context.arc.turn(1, 3, 40)
  assert_true(params:get("v1_grain_pitch") > pitch, "ring 3 raises grain pitch")
  assert_equal(params:get("v1_grain_size"), size, "and leaves grain size (ring 2's)")
  arc_redraw()
  assert_ring_fraction(device, 3, param_fraction("v1_grain_pitch"), "ring 3 shows grain pitch")
end)


-- #934: with ALT held, BUFFER's ring 1 shows the selected voice's scan hold
-- at its held level, whoever holds it (the ring's own turn or a grid's HD
-- key); unheld, and without ALT, it shows at the voice's level
test("BUFFER's ring 1 shows the scan hold under ALT", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local device = context.arc.plug(1)
  local S = local_value("S")
  params:set("v1_source", 2)
  params:set_raw("v1_buf_pos", 0.5)
  local held = S.lib.arc_buffer.ARC_BUFFER_LEVELS.held
  assert_true(held ~= 15 and held ~= 4, "the held level is neither of the voice's levels")
  key(1, 1)
  arc_redraw()
  assert_equal(device.segments[1].level, 15, "ALT, not held: the buffer voice's level")
  context.arc.turn(1, 1, 1)
  assert_true(S.lib.positions.scan_held(1), "the turn holds the scan")
  arc_redraw()
  assert_equal(device.segments[1].level, held, "ALT, held by the arc: the held level")
  key(1, 0)
  arc_redraw()
  assert_equal(device.segments[1].level, 15, "ALT up: released, plain ring 1 at 15")
  S.lib.positions.hold_scan(1, true, "grid:1")
  arc_redraw()
  assert_equal(device.segments[1].level, 15, "plain ring 1 never shows the hold")
  key(1, 1)
  arc_redraw()
  assert_equal(device.segments[1].level, held, "ALT, held by a grid's HD: the held level")
  -- a hold that ends or begins off the arc reaches the rings at the next frame
  S.lib.positions.hold_scan(1, false, "grid:1")
  context.clock.run_for(0.1)
  assert_equal(device.segments[1].level, 15, "the grid let go: the ring follows by itself")
  S.lib.positions.hold_scan(1, true, "grid:1")
  context.clock.run_for(0.1)
  assert_equal(device.segments[1].level, held, "the grid held again: the ring follows by itself")
  key(1, 0)
  S.lib.positions.hold_scan(1, false, "grid:1")
end)

end
