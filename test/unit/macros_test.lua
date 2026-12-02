-- test/unit/macros_test.lua
-- The macros (lib/macros.lua, S.lib.macros, 3.4 design §4): the sixteen
-- params macro_1..macro_16 in four banks, each moving up to eight targets
-- between their min and max, applied by one clock at most 30 times a
-- second inside the deferrable budget, set silently by scenes and morph;
-- an LFO on a macro; learn; the shown bank; the LFO destinations and
-- modulation sources; and the targets' storage in scenes, PSETs and the
-- live file
-- Run alone: lua test/run.lua macros

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, local_value, finish_startup = h.load_strata, h.local_value, h.finish_startup

local function loaded(options)
  local context = load_strata(options); finish_startup(context)
  local S = local_value("S")
  return context, S, S.lib.macros
end

-- Long enough for the macro clock to apply what waits: its next tick, at
-- most 1/30 s after the last apply
local function settle(context) context.clock.run_for(0.05) end

-- A stand-in for the matrix: the test's own set_fast_extra, or none. The
-- pages drawn meanwhile read affects (MAIN's mark) and learning (MOD's
-- learn notice in the header): it answers them as a matrix with no routing
-- (it keeps the LFOs' home routings, which S.lib.lfos reads, as the matrix does)
local function matrix_stand_in(set_fast_extra)
  local homes = {}
  return { set_fast_extra = set_fast_extra, affects = function() return false end,
    learning = function() return nil end, home = function(n) return homes[n] or "" end,
    set_home = function(n, id)
      homes[n] = id
      local_value("S").lib.lfos.home_changed(n)
      return true
    end }
end

-- The value the engine has for a param, LFO offsets and extras included
local function engine_value(S, id)
  return S.lib.engine_sync.with_lfo_offsets(id, params:get(id))
end

local function data_dir_name(context) return context.data_dir:match("([^/]+)/$") end

local function printed_with(context, text)
  for _, line in ipairs(context.printed) do
    if line:find(text, 1, true) then return line end
  end
  return nil
end

local function target_count(block)
  local count = 0
  for _, row in pairs(block or {}) do
    for _ in pairs(row) do count = count + 1 end
  end
  return count
end

test("the macro params are a group of sixteen controls, 0-1 at 0, shown in percent", function()
  local context, S, macros = loaded()
  assert_true(macros ~= nil, "S.lib.macros is the module's table")
  local group = params:lookup_param("strata_macros")
  assert_equal(group.t, params.tGROUP, "strata_macros is a group")
  assert_equal(group.n, 16, "of sixteen params")
  local index = params.lookup["strata_macros"]
  for m = 1, 16 do
    local id = "macro_" .. m
    assert_equal(params.params[index + m].id, id, "macro " .. m .. " in order")
    assert_equal(params:lookup_param(id).t, params.tCONTROL, id .. " is a control")
    local low, high = param_range(id)
    assert_equal(low, 0); assert_equal(high, 1)
    assert_equal(params:get(id), 0, id .. " starts at 0")
  end
  params:set("macro_3", 0.42)
  assert_equal(params:string("macro_3"), "42 %", "shown in whole percents")
  for m = 1, 16 do
    for k = 1, 8 do
      local target = macros.targets(m)[k]
      assert_equal(target.id, "", "no targets by default: macro " .. m .. " row " .. k)
      assert_equal(target.min, 0); assert_equal(target.max, 1)
    end
    assert_equal(S.macros[m].targets[1].id, "", "S.macros holds the rows")
  end
end)

test("a macro sets each target between its min and max", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "reverb_mix", 0.2, 0.9)
  params:set("macro_1", 0.5)
  assert_near(params:get("reverb_mix"), 0.43, 1e-9, "the apply waits for the clock's next tick")
  settle(context)
  assert_near(params:get("reverb_mix"), 0.55, 1e-9, "0.2 + 0.5 x 0.7")
  macros.set_target(1, 1, "reverb_mix", 0.9, 0.2)
  params:set("macro_1", 0.25); settle(context)
  -- 0.9 - 0.25 x 0.7 = 0.725, stored on reverb_mix's 0.01 grid
  assert_near(params:get("reverb_mix"), util.round(0.725, 0.01), 1e-9, "min above max inverts")
  macros.set_target(2, 1, "filter_freq", 0, 1)
  params:set("macro_2", 0.5); settle(context)
  assert_near(params:get("filter_freq"), 632.46, 0.1, "along the exponential warp: 20 x 1000 ^ 0.5")
  -- several targets of one macro; a voice's main entry follows its source
  macros.set_target(3, 1, "delay_mix", 0, 1)
  macros.set_target(3, 2, "v2_main", 0, 1)
  params:set("macro_3", 1); settle(context)
  assert_near(params:get("delay_mix"), 1, 1e-9, "target 1 at its max")
  local main = main_param_id(2)
  local low, high = param_range(main)
  assert_near(params:get(main), high, 1e-6, "target 2, v2's main param, at its max")
  params:set("v2_source", S.constants.SOURCE_SYNTH + 1)  -- a buffer: the main param is the position
  params:set("macro_3", 0.25); settle(context)
  assert_near(params:get("v2_buf_pos"), 0.25, 1e-9, "the main entry resolves as the macro applies")
  assert_near(params:get(main), high, 1e-6, "the synth param stays")
  -- a macro with no target does nothing
  local reverb = params:get("reverb_mix")
  params:set("macro_9", 0.7); settle(context)
  assert_near(params:get("reverb_mix"), reverb, 1e-9, "macro 9 has no target")
  -- apply(m) applies at once, for code that must not wait, and drops m's waiting apply
  macros.set_target(4, 1, "reverb_size", 0, 0.5)
  params:set("macro_4", 0.5)
  assert_true(S.macro_clock ~= nil, "the move waits for the clock")
  macros.apply(4)
  assert_near(params:get("reverb_size"), 0.25, 1e-9, "applied at once")
  assert_equal(S.macro_clock, nil, "nothing waits any more")
  macros.apply(17)  -- no macro: nothing happens
end)

test("target ids leave out macros, morph and discrete params", function()
  local context, S, macros = loaded()
  local ids = macros.target_ids()
  local listed = {}
  for index, id in ipairs(ids) do
    assert_equal(listed[id], nil, id .. " listed once")
    listed[id] = index
  end
  for m = 1, 16 do assert_equal(listed["macro_" .. m], nil, "no macro_" .. m) end
  for _, id in ipairs({ "morph", "morph_a", "morph_b" }) do assert_equal(listed[id], nil, "no " .. id) end
  for _, id in ipairs({ "filter_type", "v1_source", "strata_lfo1", "scatter", "tempo" }) do
    assert_equal(listed[id], nil, "no discrete " .. id)
  end
  for _, id in ipairs(ids) do
    if not id:match("^v%d+_main$") then
      assert_equal(params:lookup_param(id).t, params.tCONTROL, id .. " is a control param")
    end
  end
  -- every LFO destination but none and the macros, in their order; then
  -- each LFO's rate and depth; then each matrix routing's depth (1h)
  assert_equal(ids[1], "master_density", "the LFO destinations first, without none")
  assert_equal(ids[11], "reverb_damp")
  assert_equal(ids[12], "delay_to_reverb", "the registered global (3.8, 1a)")
  assert_equal(ids[13], "shimmer_delay", "2a's"); assert_equal(ids[14], "shimmer_reverb")
  assert_equal(ids[15], "v1_main", "a voice's main entry")
  assert_equal(listed["v3_grain_pitch"], 14 + 2 * 15 + 4, "v3 pitch (14 globals with 1a's dly>rev and 2a's shimmers, 15 destinations a voice with 1c's shape and skew)")
  -- (the LFO destinations but none and the sixteen macros: read from the
  -- list, so a release that adds a destination moves nothing here)
  local destinations = #S.LFO_DESTINATIONS - 1 - 16
  assert_equal(ids[destinations], "v7_amp", "the registered destinations, to v7 amp")
  assert_equal(ids[destinations + 1], "strata_lfo1_rate", "then the LFOs' rates and depths")
  assert_equal(ids[destinations + 2], "strata_lfo1_depth")
  assert_equal(ids[destinations + 12], "strata_lfo6_depth")
  for k = 1, 16 do
    assert_equal(listed["matrix_" .. k .. "_depth"], destinations + 12 + k, "then routing " .. k .. "'s depth")
  end
  assert_equal(#ids, destinations + 12 + 16 + #S.registry.macro_targets, "and nothing after them but the registered targets")
  -- set_target takes only these ids
  assert_equal(macros.set_target(1, 1, "macro_2", 0, 1), false, "a macro is no target")
  assert_equal(macros.set_target(1, 1, "morph", 0, 1), false, "nor the morph")
  assert_equal(macros.set_target(1, 1, "filter_type", 0, 1), false, "nor a discrete param")
  assert_equal(macros.targets(1)[1].id, "", "and the row stays empty")
  assert_equal(macros.set_target(1, 1, "reverb_mix", 0, 1), true, "a listed id is taken")
  assert_equal(macros.set_target(17, 1, "reverb_mix", 0, 1), false, "no macro 17")
  assert_equal(macros.set_target(1, 9, "reverb_mix", 0, 1), false, "no row 9")
  -- min and max are clamped to 0..1; "" empties a row
  macros.set_target(1, 2, "delay_mix", -1, 2)
  assert_equal(macros.targets(1)[2].min, 0); assert_equal(macros.targets(1)[2].max, 1)
  macros.set_target(1, 2, "", 0.3, 0.4)
  local row = macros.targets(1)[2]
  assert_equal(row.id, ""); assert_equal(row.min, 0); assert_equal(row.max, 1)
  -- targets(m) is a copy
  macros.targets(1)[1].id = "delay_time"
  assert_equal(macros.targets(1)[1].id, "reverb_mix", "editing the copy changes nothing")
end)

test("one coroutine applies every macro, each at most 30 times a second", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  context.clear_engine_calls()
  for step = 1, 100 do
    params:set("macro_1", step / 100)
    context.clock.run_for(0.01)
  end
  settle(context)
  -- each apply moves reverb_mix, whose action sends one setReverb
  local applies = #context.calls_named("setReverb")
  assert_true(applies <= 31, "at most 31 applies in 1 s: " .. applies)
  assert_true(applies >= 25, "and it keeps applying while the macro moves: " .. applies)
  assert_near(params:get("reverb_mix"), 1, 1e-9, "the last value is applied")
  assert_equal(S.macro_clock, nil, "the clock ends once nothing waits")
  -- sixteen macros moving share one clock
  local ids = macros.target_ids()
  for m = 1, 16 do macros.set_target(m, 1, ids[m], 0, 1) end
  local before = clock.pending_count()
  for m = 1, 16 do params:set("macro_" .. m, 0.5) end
  assert_equal(clock.pending_count() - before, 1, "one clock for all sixteen")
  assert_true(S.macro_clock ~= nil, "S.macro_clock")
  settle(context)
  for m = 1, 16 do
    local id = ids[m]:match("^v(%d+)_main$") and main_param_id(tonumber(ids[m]:match("^v(%d+)"))) or ids[m]
    local spec = params:lookup_param(id).controlspec
    assert_near(params:get(id), util.round(spec:map(0.5), spec.step), 1e-6, "macro " .. m .. " applied")
  end
end)

test("every apply's sends are deferrable, and 16 full macros moving stay inside the budget", function()
  local context, S, macros = loaded()
  for voice = 1, S.constants.NUM_VOICES do
    if not S.voices[voice].active then toggle_voice(voice) end
  end
  S.drift_metro:stop()  -- the drift's own sends are never deferred: leave the window to the macros
  local ids = macros.target_ids()
  local index = 0
  for m = 1, 16 do
    for k = 1, 8 do
      index = index % #ids + 1
      assert_true(macros.set_target(m, k, ids[index], 0, 1), "target " .. ids[index])
    end
  end
  local window_seconds = S.constants.ENGINE_BUDGET.window_seconds
  local per_window = {}
  for id, sender in pairs(S.engine_senders) do
    S.engine_senders[id] = function(value)
      local window = math.floor(util.time() / window_seconds + S.constants.ENGINE_GATE.window_tolerance)
      per_window[window] = (per_window[window] or 0) + 1
      return sender(value)
    end
  end
  local final
  for step = 1, 30 do
    final = step % 2 == 0 and 0.2 or 0.8
    for m = 1, 16 do params:set("macro_" .. m, final) end
    context.clock.run_for(1 / 30)
  end
  context.clock.run_for(1)  -- what waits for the budget goes out
  local busiest = 0
  for _, count in pairs(per_window) do busiest = math.max(busiest, count) end
  assert_true(busiest <= S.constants.ENGINE_BUDGET.messages_per_window, "a window sent " .. busiest)
  assert_equal(S.lib.engine_sync.budget_state().pending, 0, "nothing waits at the end")
  while #ids > 16 * 8 do table.remove(ids) end  -- the ids the 128 rows took (the last matrix depths took none)
  for _, target_id in ipairs(ids) do
    local voice = target_id:match("^v(%d+)_main$")
    local id = voice and main_param_id(tonumber(voice)) or target_id
    local spec = params:lookup_param(id).controlspec
    assert_near(params:get(id), spec:map(final), math.max(spec.step, 1e-9), id .. " holds the last value")
    if S.engine_senders[id] then
      assert_near(S.engine_param_values[id], params:get(id), 1e-9, "the engine got " .. id)
    end
  end
end)

test("scenes and morph set a macro silently", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  params:set("reverb_mix", 0.3)
  macros.set_silently(1, 0.8); settle(context)
  assert_near(params:get("macro_1"), 0.8, 1e-9, "the macro moves")
  assert_near(params:get("reverb_mix"), 0.3, 1e-9, "no target does")
  assert_equal(S.macro_clock, nil, "nothing waits")
  -- a recall: the scene's own target values stand
  params:set("macro_1", 0.6); settle(context)
  params:set("reverb_mix", 0.1)  -- a hand edit of the target afterward
  capture_scene(1)
  params:set("macro_1", 0.9); settle(context)
  assert_near(params:get("reverb_mix"), 0.9, 1e-9)
  recall_scene(1, 0); settle(context)
  assert_near(params:get("macro_1"), 0.6, 1e-9, "the recall sets the macro")
  assert_near(params:get("reverb_mix"), 0.1, 1e-9, "and the scene's reverb mix stands")
  -- a transition's step and morph's setter
  S.lib.scenes.set_value("macro_1", 0.4); settle(context)
  assert_near(params:get("macro_1"), 0.4, 1e-9)
  assert_near(params:get("reverb_mix"), 0.1, 1e-9, "a fade step sets it silently")
  -- a hand move waiting for the clock is dropped by a silent set
  params:set("macro_1", 0.7)
  macros.set_silently(1, 0.2); settle(context)
  assert_near(params:get("reverb_mix"), 0.1, 1e-9, "the waiting apply is dropped")
  assert_near(params:get("macro_1"), 0.2, 1e-9)
  -- morph between two scenes that hold different macro and reverb values
  params:set("macro_1", 0.2); settle(context); params:set("reverb_mix", 0.1)
  capture_scene(1)
  params:set("macro_1", 0.8); settle(context); params:set("reverb_mix", 0.3)
  capture_scene(2)
  params:set("morph", 0.5)
  context.clock.run_for(0.5)
  assert_near(params:get("macro_1"), 0.5, 1e-9, "morph blends the macro")
  assert_near(params:get("reverb_mix"), 0.2, 1e-9, "and its target from the scenes, not the macro's mapping")
end)

test("an LFO on a macro moves the targets' engine values and no param", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  macros.set_target(1, 2, "v3_grain_pitch", 0, 1)
  params:set("macro_1", 0.5); settle(context)
  local pitch = params:get("v3_grain_pitch")
  local matrix = S.lib.matrix
  local fast = {}
  S.lib.matrix = matrix_stand_in(function(key, id, m) table.insert(fast, { key = key, id = id, m = m }) end)
  context.clear_engine_calls()
  S.engine_senders.macro_1(0.7)
  assert_near(engine_value(S, "reverb_mix"), 0.7, 1e-9, "an extra offset of +0.2 on reverb_mix")
  context.clock.run_for(0.05)  -- the LFO clock's round robin sends it
  local reverbs = context.calls_named("setReverb")
  assert_true(#reverbs >= 1, "reverb_mix is sent")
  assert_near(reverbs[#reverbs].args[1], 0.7, 1e-9, "with the extra")
  assert_near(params:get("macro_1"), 0.5, 1e-9, "the macro param is unchanged")
  assert_near(params:get("reverb_mix"), 0.5, 1e-9, "and so is reverb_mix's stored value")
  assert_near(params:get("v3_grain_pitch"), pitch, 1e-9, "and the pitch's")
  assert_equal(#fast, 1, "the fast target goes to the matrix's sum")
  assert_equal(fast[1].key, "macro1"); assert_equal(fast[1].id, "v3_grain_pitch")
  -- 2.875 - 2.125 (0.7 and 0.5 along 0.25-4) is 0.4 of the pitch's half range 1.875
  assert_near(fast[1].m, 0.4, 1e-9, "in half ranges, by the pitch's law")
  -- the stored value clears every extra
  context.clear_engine_calls()
  S.engine_senders.macro_1(0.5)
  assert_near(engine_value(S, "reverb_mix"), 0.5, 1e-9, "the extra is cleared")
  context.clock.run_for(0.05)
  reverbs = context.calls_named("setReverb")
  assert_near(reverbs[#reverbs].args[1], 0.5, 1e-9, "and the engine gets the stored value back")
  assert_equal(#fast, 2, "the fast extra is cleared too")
  assert_equal(fast[2].id, "v3_grain_pitch"); assert_equal(fast[2].m, nil)
  -- a real LFO on the destination macro 1, with the real matrix: square at
  -- 100 % puts the macro at 1
  S.lib.matrix = matrix
  local lfos = S.lib.lfos
  local destination
  for index, entry in ipairs(S.LFO_DESTINATIONS) do
    if entry.label == "macro 1" then destination = index end
  end
  local_value("S").lib.matrix.set_home(1, local_value("S").lib.lfos.destination_id(destination))
  params:set(lfos.param_id(1, "shape"), 3)
  params:set(lfos.param_id(1, "depth"), 100)
  params:set(lfos.param_id(1), 1)
  context.clock.run_for(0.1)
  assert_near(engine_value(S, "reverb_mix"), 1, 1e-9, "the LFO moves the target's engine value")
  -- 4 - 2.125 (1 and 0.5 along 0.25-4) is 1 of the pitch's half range 1.875
  assert_near(matrix.offset("v3_grain_pitch"), 1, 1e-9, "and the fast target's, through the matrix")
  assert_near(params:get("macro_1"), 0.5, 1e-9, "and never the macro")
  assert_near(params:get("reverb_mix"), 0.5, 1e-9, "nor the target")
  params:set(lfos.param_id(1), 0)
  context.clock.run_for(0.1)
  assert_near(engine_value(S, "reverb_mix"), 0.5, 1e-9, "turned off, the target is back on its value")
  assert_near(matrix.offset("v3_grain_pitch"), 0, 1e-12, "and the fast one")
end)

test("a target that changes or loads drops the extra an LFO on its macro gave the old one", function()
  local context, S, macros = loaded()
  capture_scene(2)  -- no targets
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  macros.set_target(1, 2, "v2_main", 0, 1)
  params:set("macro_1", 0.5); settle(context)
  local main = main_param_id(2)
  local function extra(id) return engine_value(S, id) - params:get(id) end
  S.engine_senders.macro_1(0.7)
  assert_true(math.abs(extra("reverb_mix")) > 0.1 and math.abs(extra(main)) > 0, "both targets hold an extra")
  -- a new id for a row: the old one's extra goes
  macros.set_target(1, 1, "delay_mix", 0, 1)
  assert_near(extra("reverb_mix"), 0, 1e-9, "set_target drops the row's extra")
  -- a main entry that resolves elsewhere: the old param's extra goes at the
  -- next LFO value, and the position it resolves to now is a fast target
  local fast = {}
  S.lib.matrix = matrix_stand_in(function(key, id, m) fast[#fast + 1] = { key = key, id = id, m = m } end)
  params:set("v2_source", S.constants.SOURCE_SYNTH + 1)
  S.engine_senders.macro_1(0.7)
  assert_near(extra(main), 0, 1e-9, "the synth param the main entry left")
  assert_true(math.abs(extra("delay_mix")) > 0.1, "the new row 1 takes the LFO")
  context.clock.run_for(0.05)
  assert_equal(fast[#fast].id, "v2_buf_pos", "the position it resolves to now")
  assert_near(fast[#fast].m, 0.4, 1e-9, "0.2 of the position's half range 0.5")
  -- a load of the targets (here a recall of a scene with none) drops them all
  recall_scene(2, 0)
  assert_near(extra("delay_mix"), 0, 1e-9, "a recall's targets drop the extras")
  context.clock.run_for(0.05)
  assert_equal(fast[#fast].id, "v2_buf_pos"); assert_equal(fast[#fast].m, nil, "the fast one too")
end)

-- #636: the bookkeeping of an LFO on a macro reaches no engine, so it takes
-- no round-robin slot and no budget message: the macro's own value is
-- worked out once a step, and its fast extras go to the matrix at once
test("an LFO on a macro with eight fast targets sends all eight every step, and the macro itself goes through no budget (#636)", function()
  local context, S, macros = loaded()
  S.drift_metro:stop()
  local lfos = S.lib.lfos
  local targets = { "v1_grain_pitch", "v2_grain_pitch", "v3_grain_pitch", "v4_grain_pitch", "v5_grain_pitch",
    "v6_grain_pitch", "v7_grain_pitch", "v1_grain_size" }
  for k, id in ipairs(targets) do assert_true(macros.set_target(1, k, id, 0, 1), "row " .. k .. ": " .. id) end
  params:set("macro_1", 0.5); settle(context)
  -- LFO 1 up at 10 Hz, depth 50 %, on macro 1: the macro plays 0.25-0.75, a new value every step
  for _, entry in ipairs(S.LFO_DESTINATIONS) do
    if entry.label == "macro 1" then S.lib.matrix.set_home(1, entry.key) end
  end
  params:set(lfos.param_id(1, "shape"), 4)
  params:set(lfos.param_id(1, "rate"), 10); params:set(lfos.param_id(1, "depth"), 50)
  params:set(lfos.param_id(1), 1)
  local function lfo_step() context.clock.advance_until(S.lfo_clock) end
  for _ = 1, 4 do lfo_step() end
  local handed = {}
  local real_send = S.lib.engine_sync.send_engine_value
  S.lib.engine_sync.send_engine_value = function(id, value)
    table.insert(handed, id)
    return real_send(id, value)
  end
  local steps = {}
  local ok, problem = pcall(function()
    for _ = 1, 12 do
      handed = {}
      context.clear_engine_calls()
      lfo_step()
      table.insert(steps, { fast = #context.calls_named("setFastOffset"), handed = handed })
    end
  end)
  S.lib.engine_sync.send_engine_value = real_send
  if not ok then error(problem, 0) end
  for index, step in ipairs(steps) do
    assert_equal(step.fast, 8, "step " .. index .. " sends every moved fast target")
    for _, id in ipairs(step.handed) do
      assert_true(id ~= "macro_1", "step " .. index .. ": the macro's own value is handed to no budget")
    end
    assert_equal(#step.handed, 8, "step " .. index .. ": the budget counts the eight sends that reach the engine")
  end
  -- turned off, every target gets its value back
  params:set(lfos.param_id(1), 0)
  lfo_step(); lfo_step()
  for k, id in ipairs(targets) do
    assert_near(S.lib.matrix.offset(id), 0, 1e-12, "row " .. k .. "'s extra is gone")
  end
end)

test("an LFO on a macro skips LFO-param targets", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "strata_lfo2_depth", 0, 1)
  macros.set_target(1, 2, "reverb_mix", 0, 1)
  macros.set_target(1, 3, "strata_lfo4_rate", 0, 1)
  params:set("macro_1", 0.5); settle(context)
  assert_near(params:get("strata_lfo2_depth"), 50, 1e-9, "the macro's own value moves an LFO's depth")
  local rate = params:get("strata_lfo4_rate")
  S.engine_senders.macro_1(0.9)
  assert_near(engine_value(S, "reverb_mix"), 0.9, 1e-9, "a destination target takes the LFO's offset")
  assert_near(engine_value(S, "strata_lfo2_depth"), 50, 1e-9, "an LFO's depth does not")
  assert_near(engine_value(S, "strata_lfo4_rate"), rate, 1e-9, "nor its rate")
  context.clock.run_for(0.05)
  assert_near(params:get("strata_lfo2_depth"), 50, 1e-9, "and its param stays")
end)

-- LFO 1 on macro m, square (u = 1 for its first 2 s at the default 0.25 Hz)
-- at depth percent: the macro plays at its value + depth / 200, clamped to 1
local function square_lfo_on_macro(S, m, depth)
  local lfos = S.lib.lfos
  for _, entry in ipairs(S.LFO_DESTINATIONS) do
    if entry.label == "macro " .. m then S.lib.matrix.set_home(1, entry.key) end
  end
  params:set(lfos.param_id(1, "shape"), 3)
  params:set(lfos.param_id(1, "depth"), depth)
  params:set(lfos.param_id(1), 1)
end

-- The last value of reverb_mix the engine got (setReverb's first argument)
local function sent_reverb(context)
  local calls = context.calls_named("setReverb")
  return calls[#calls] and calls[#calls].args[1]
end

test("an LFO on a macro follows its stored value, even while the LFO's clamp holds the macro still", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  params:set("macro_1", 0.6); settle(context)
  square_lfo_on_macro(S, 1, 100)  -- 0.6 + 0.5, clamped: the macro plays at 1
  context.clock.run_for(0.1)
  assert_near(engine_value(S, "reverb_mix"), 1, 1e-9, "+0.4 on the target's 0.6")
  params:set("macro_1", 0.9); settle(context)  -- still 1 under the LFO's clamp
  context.clear_engine_calls()
  params:set("reverb_mix", 0.5)                -- a hand edit of the target
  context.clock.run_for(0.1)
  assert_near(engine_value(S, "reverb_mix"), 0.6, 1e-9, "the extra is +0.1 now, from the new stored value")
  assert_near(sent_reverb(context), 0.6, 1e-9, "and the engine has it")
  -- a silent set (a recall, a fade, morph) is followed the same way
  macros.set_silently(1, 0.7)
  context.clock.run_for(0.1)
  assert_near(engine_value(S, "reverb_mix"), 0.8, 1e-9, "+0.3 from 0.7")
end)

test("an LFO on a macro follows a range edit of a target", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  params:set("macro_1", 0.5); settle(context)
  square_lfo_on_macro(S, 1, 50)  -- the macro plays at 0.75
  context.clock.run_for(0.1)
  assert_near(engine_value(S, "reverb_mix"), 0.75, 1e-9, "+0.25")
  context.clear_engine_calls()
  macros.set_target(1, 1, "reverb_mix", 0, 0.4)  -- 0.2 at the stored 0.5, 0.3 at 0.75
  context.clock.run_for(0.1)
  assert_near(engine_value(S, "reverb_mix"), 0.6, 1e-9, "the new range's extra, +0.1")
  assert_near(sent_reverb(context), 0.6, 1e-9, "sent")
  -- a new id for the row takes the LFO at once too
  macros.set_target(1, 1, "delay_mix", 0, 1)
  context.clock.run_for(0.1)
  assert_near(engine_value(S, "delay_mix"), params:get("delay_mix") + 0.25, 1e-9, "the new target")
  assert_near(engine_value(S, "reverb_mix"), params:get("reverb_mix"), 1e-9, "and none on the old one")
end)

-- Macro 1 at 0.5 on reverb_mix 0-1, under LFO 1 square at 50 % (the macro
-- plays at 0.75), then its row emptied: no extra
local function lfo_on_macro_without_targets(context, S, macros, before_emptying)
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  params:set("macro_1", 0.5); settle(context)
  square_lfo_on_macro(S, 1, 50)
  context.clock.run_for(0.1)
  before_emptying()
  macros.set_target(1, 1, "", 0, 1)
  context.clock.run_for(0.1)
  assert_near(engine_value(S, "reverb_mix"), params:get("reverb_mix"), 1e-9, "no target, no extra")
end

test("an LFO on a macro follows a scene recall of the targets", function()
  local context, S, macros = loaded()
  lfo_on_macro_without_targets(context, S, macros, function() capture_scene(1) end)
  recall_scene(1, 0)
  context.clear_engine_calls()
  context.clock.run_for(0.1)
  assert_near(engine_value(S, "reverb_mix"), params:get("reverb_mix") + 0.25, 1e-9, "the recalled target takes the LFO")
  assert_near(sent_reverb(context), params:get("reverb_mix") + 0.25, 1e-9, "sent")
end)

test("an LFO on a macro follows a PSET load of the targets", function()
  local context, S, macros = loaded()
  local path = context.data_dir .. "strata-07.pset"
  lfo_on_macro_without_targets(context, S, macros, function() params:write(path) end)
  params:read(path)
  context.clear_engine_calls()
  context.clock.run_for(0.1)
  assert_near(engine_value(S, "reverb_mix"), params:get("reverb_mix") + 0.25, 1e-9, "the loaded target takes the LFO")
  assert_near(sent_reverb(context), params:get("reverb_mix") + 0.25, 1e-9, "sent")
end)

test("an LFO on a macro follows a main entry that resolves elsewhere after a source change", function()
  local context, S, macros = loaded()
  local fast = {}
  S.lib.matrix = matrix_stand_in(function(key, id, m) fast[#fast + 1] = { key = key, id = id, m = m } end)
  macros.set_target(1, 1, "v2_main", 0, 1)
  params:set("macro_1", 0.5); settle(context)
  local main = main_param_id(2)
  square_lfo_on_macro(S, 1, 50)
  context.clock.run_for(0.1)
  assert_true(engine_value(S, main) ~= params:get(main), "the synth param takes the LFO")
  params:set("v2_source", S.constants.SOURCE_SYNTH + 1)  -- a buffer: the main entry is the position now
  context.clock.run_for(0.1)
  assert_near(engine_value(S, main), params:get(main), 1e-9, "the param it left has no extra")
  assert_equal(fast[#fast] and fast[#fast].id, "v2_buf_pos", "the position takes it, as a fast target")
  assert_near(fast[#fast].m, 0.5, 1e-9, "0.25 of the position's half range 0.5")
end)

test("moving a main row preserves a fixed row's offset on their former shared target", function()
  local context, S, macros = loaded()
  params:set("v2_source", S.constants.SOURCE_INPUT)
  macros.set_target(1, 1, "v2_grain_size", 0, 1)
  macros.set_target(1, 2, "v2_main", 0, 1)
  params:set("macro_1", 0.5)
  square_lfo_on_macro(S, 1, 50)
  context.clock.run_for(0.1)
  local size = S.lib.matrix.offset("v2_grain_size")
  assert_true(size > 0, "both rows initially drive grain size")
  params:set("v2_source", S.constants.SOURCE_SYNTH + 1)
  context.clock.run_for(0.1)
  assert_near(S.lib.matrix.offset("v2_grain_size"), size, 1e-9, "the fixed row stays on grain size")
  assert_near(S.lib.matrix.offset("v2_buf_pos"), 0.5, 1e-9, "the main row now drives position")
end)

test("a target whose set raises leaves the macro's other rows applied, and prints once", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  macros.set_target(1, 2, "delay_mix", 0, 1)
  local param = params:lookup_param("reverb_mix")
  local real_action = param.action
  param.action = function() error("boom") end
  params:set("macro_1", 0.4); settle(context)
  assert_near(params:get("delay_mix"), 0.4, 1e-9, "row 2 is applied")
  params:set("macro_1", 0.6); settle(context)
  assert_near(params:get("delay_mix"), 0.6, 1e-9, "at every apply")
  param.action = real_action
  h.claim_script_errors(context, 1, "strata: macro 1 row 1 apply failed: ", "boom")
end)

test("a PSET load cancels every pending apply before it loads the targets", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  params:set("macro_1", 0.9); settle(context)
  params:set("reverb_mix", 0.2)
  local path = context.data_dir .. "strata-01.pset"
  params:write(path)
  params:set("macro_1", 0.3)
  assert_true(S.macro_clock ~= nil, "an apply waits")
  params:read(path)
  assert_equal(S.macro_clock, nil, "the read canceled it")
  settle(context)
  assert_near(params:get("macro_1"), 0.9, 1e-9, "the PSET's macro value")
  assert_near(params:get("reverb_mix"), 0.2, 1e-9, "the PSET's own reverb mix, not the macro's mapping of 0.9")
  assert_equal(macros.targets(1)[1].id, "reverb_mix", "the PSET's targets")
  -- a silent read sets nothing waiting either
  params:set("macro_1", 0.4)
  params:read(path, true)
  settle(context)
  assert_near(params:get("reverb_mix"), 0.2, 1e-9, "a silent read applies nothing")
end)

-- #626 (the macros' part): norns delivers every resume it posted, so a
-- clock canceled after its resume is posted raises in clock.resume
-- (maiden prints `bad argument #1 to 'resume'`). The apply clock is
-- retired instead, and ends at its next wake
test("a PSET load or a silent set while the apply clock's resume is posted retires the clock, never cancels it (#626)", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  params:set("macro_1", 0.9); settle(context)
  params:set("reverb_mix", 0.2)
  local path = context.data_dir .. "strata-03.pset"
  params:write(path)
  params:set("macro_1", 0.3)  -- the clock sleeps 0 to its first apply
  context.clock.advance_until(S.macro_clock, function() params:read(path) end)  -- the read falls after its post
  local errors = context.clock.take_errors()
  assert_equal(#errors, 0, "no resume reaches a canceled clock: " .. table.concat(errors, "; "))
  assert_equal(S.macro_clock, nil, "nothing waits")
  settle(context)
  assert_near(params:get("reverb_mix"), 0.2, 1e-9, "the PSET's own reverb mix: the retired clock applied nothing")
  -- a recall's silent set, the same way
  params:set("macro_1", 0.6)
  context.clock.advance_until(S.macro_clock, function() macros.set_silently(1, 0.4) end)
  errors = context.clock.take_errors()
  assert_equal(#errors, 0, "set_silently cancels no posted clock: " .. table.concat(errors, "; "))
  settle(context)
  assert_near(params:get("reverb_mix"), 0.2, 1e-9, "nothing applied")
  -- the clock starts again with the next move
  params:set("macro_1", 0.5); settle(context)
  assert_near(params:get("reverb_mix"), 0.5, 1e-9, "the next move applies")
  -- cleanup ends a clock left to finish too
  params:set("macro_1", 0.7)
  local retired = S.macro_clock
  macros.set_silently(1, 0.7)
  assert_true(clock.threads[retired] ~= nil, "a retired clock waits for its wake")
  cleanup()
  assert_equal(clock.threads[retired], nil, "cleanup cancels it")
end)

-- 3.9 (#870): the apply clock is the clock helper's, which retires it
test("the macro apply clock stopped as its wake is posted: no clock error, and nothing more happens", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  params:set("macro_1", 0.9); settle(context)
  params:set("macro_1", 0.3)  -- the clock waits for its first apply
  local id = S.macro_clock
  context.clock.advance_until(id, function()
    macros.set_silently(1, 0.3)  -- nothing waits any more: the clock stops
    assert_true(S.lib.clocks.retired[id] ~= nil, "the helper retired it: its resume is posted")
    -- a move at once: a new clock, and work waiting that a stopped clock
    -- running on would find (review of 1q)
    params:set("macro_1", 0.6)
  end)
  local errors = context.clock.take_errors()
  assert_equal(#errors, 0, "no resume reaches a canceled clock: " .. table.concat(errors, "; "))
  -- a stopped clock's waits return false at once: one that ran on would
  -- apply the waiting move at its own wake, before the new clock's tick
  assert_near(params:get("reverb_mix"), 0.9, 1e-9, "nothing applied at the stopped clock's wake")
  assert_equal(clock.threads[id], nil, "it ended at its wake, though a macro waits")
  assert_equal(S.lib.clocks.retired[id], nil, "and the helper forgot it")
  assert_true(S.macro_clock ~= nil and S.macro_clock ~= id, "the move waits on its own clock")
  settle(context)
  assert_near(params:get("reverb_mix"), 0.6, 1e-9, "the move applies")
  assert_equal(S.macro_clock, nil, "and nothing waits")
end)

-- A stop from the apply clock's own body (review of 1q): the target `id`'s
-- action, once armed, sets its own macro `own` silently (nothing waits:
-- the clock stops inside its own apply, so the helper neither retires nor
-- cancels it) and moves macro `next` to `value` (a new clock, with work
-- waiting). No shipped target does this; the test stands in for one
local function stop_from_own_apply(macros, id, own, next, value)
  local param = params:lookup_param(id)
  local action, hook = param.action, {armed = false}
  param.action = function(v)
    if action then action(v) end
    if hook.armed then
      hook.armed = false
      macros.set_silently(own, params:get("macro_" .. own))
      params:set("macro_" .. next, value)
    end
  end
  return hook
end

-- After that stop nothing waits before the loop's next pass: only its
-- check of its own handle keeps it from applying the new clock's macro
test("an apply clock stopped from its own body makes no further pass", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "reverb_mix", 0, 1)
  macros.set_target(2, 1, "delay_mix", 0, 1)
  local hook = stop_from_own_apply(macros, "delay_mix", 2, 1, 0.6)
  params:set("macro_1", 0.9); settle(context)
  hook.armed = true
  params:set("macro_2", 0.5)  -- the clock waits for its first apply
  local id = S.macro_clock
  context.clock.advance_until(id, function() end)
  assert_near(params:get("delay_mix"), 0.5, 1e-9, "macro 2 applied, and its target's action ran")
  assert_near(params:get("reverb_mix"), 0.9, 1e-9, "the stopped clock applied nothing of the new clock's")
  assert_equal(clock.threads[id], nil, "it ended")
  assert_true(S.macro_clock ~= nil and S.macro_clock ~= id, "macro 1 waits on its own clock")
  settle(context)
  assert_near(params:get("reverb_mix"), 0.6, 1e-9, "which applies it")
  assert_equal(#context.clock.take_errors(), 0, "no clock error")
end)

-- ... and the rest of the pass it was stopped in applies nothing either: a
-- higher-numbered macro the new clock waits to apply is the new clock's
test("an apply clock stopped from its own body applies nothing more in that pass", function()
  local context, S, macros = loaded()
  macros.set_target(1, 1, "delay_mix", 0, 1)
  macros.set_target(3, 1, "reverb_mix", 0, 1)
  local hook = stop_from_own_apply(macros, "delay_mix", 1, 3, 0.6)
  params:set("macro_3", 0.9); settle(context)
  hook.armed = true
  params:set("macro_1", 0.5)  -- the clock waits for its first apply
  local id = S.macro_clock
  context.clock.advance_until(id, function() end)
  assert_near(params:get("delay_mix"), 0.5, 1e-9, "macro 1 applied, and its target's action ran")
  assert_near(params:get("reverb_mix"), 0.9, 1e-9, "the rest of the stopped clock's pass applied nothing")
  assert_equal(clock.threads[id], nil, "it ended")
  assert_true(S.macro_clock ~= nil and S.macro_clock ~= id, "macro 3 waits on its own clock")
  settle(context)
  assert_near(params:get("reverb_mix"), 0.6, 1e-9, "which applies it")
  assert_equal(#context.clock.take_errors(), 0, "no clock error")
end)

test("writing a PSET always writes its side file, so an overwritten PSET never keeps a stale one", function()
  local context, S, macros = loaded()
  local path = context.data_dir .. "strata-02.pset"
  local side = context.data_dir .. "strata-02.macros.data"
  macros.set_target(1, 1, "reverb_mix", 0.1, 0.9)
  params:write(path)
  assert_true(util.file_exists(side), "the PSET's side file")
  macros.set_target(1, 1, "", 0, 1)
  params:write(path)  -- saved over with no targets
  assert_true(util.file_exists(side), "an empty side file is written too")
  macros.set_target(2, 3, "delay_mix", 0, 1)
  params:read(path)
  assert_equal(macros.targets(1)[1].id, "", "the empty save replaced the targets")
  assert_equal(macros.targets(2)[3].id, "", "and nothing of the moment before stays")
  params:delete(path)
  assert_true(not util.file_exists(side), "deleted with its PSET")
end)

test("learn takes the next hand-touched target", function()
  local context, S, macros = loaded()
  local flash = S.lib.ui_flash
  macros.learn(12, 1)
  local m, k = macros.learning()
  assert_equal(m, 12); assert_equal(k, 1)
  enc_param_delta(3, "v3_grain_pitch", 1)
  local target = macros.targets(12)[1]
  assert_equal(target.id, "v3_grain_pitch", "the touched param")
  assert_equal(target.min, 0); assert_equal(target.max, 1)
  assert_equal(flash.text("header"), "M12 > v3 pitch")
  assert_equal(macros.learning(), nil, "learn ends")
  assert_equal(S.macro_learn_clock, nil, "its clock with it")
  -- a param that is no target flashes, and learn waits on
  macros.learn(12, 2)
  enc_param_delta(3, "macro_2", 1)
  assert_equal(flash.text("header"), "not a target")
  assert_equal(macros.targets(12)[2].id, "", "the row stays empty")
  enc_param_delta(3, "filter_type", 1)
  assert_equal(flash.text("header"), "not a target", "an option is no target")
  m, k = macros.learning()
  assert_equal(m, 12, "still learning"); assert_equal(k, 2)
  -- a voice's main param learns the voice's main entry
  enc_param_delta(3, main_param_id(4), 1)
  assert_equal(macros.targets(12)[2].id, "v4_main")
  assert_equal(flash.text("header"), "M12 > v4 main")
  -- 10 s without a touch cancels
  macros.learn(12, 3)
  context.clock.run_for(10.1)
  assert_equal(macros.learning(), nil, "canceled after 10 s")
  enc_param_delta(3, "reverb_mix", 1)
  assert_equal(macros.targets(12)[3].id, "", "a later touch learns nothing")
  macros.learn(5, 8)
  macros.cancel_learn()
  assert_equal(macros.learning(), nil, "cancel_learn")
  assert_equal(S.macro_learn_clock, nil)
  enc_param_delta(3, "reverb_mix", 1)
  assert_equal(macros.targets(5)[8].id, "")
end)

-- Every flash learn and the banks raise fits the header's flash room
-- (S.constants.HEADER.flash_width) whole: the refusal and the bank as they
-- are, a learned row's label cut to fit after its macro
test("every flash of macro learn and the banks fits the header's flash room", function()
  local context, S, macros = loaded()
  local room, flash = S.constants.HEADER.flash_width, S.lib.ui_flash
  local flashes = {}
  -- the param a touch of a target id moves: a main entry's resolved param
  local function touched(id)
    local voice = id:match("^v(%d+)_main$")
    return voice and main_param_id(tonumber(voice)) or id
  end
  local function learned(m, id)
    macros.learn(m, 8)
    enc_param_delta(3, touched(id), 1)
    table.insert(flashes, flash.text("header"))
  end
  local widest_id, widest_m
  for _, id in ipairs(macros.target_ids()) do
    if not widest_id or h.text_width(macros.target_label(id)) > h.text_width(macros.target_label(widest_id)) then
      widest_id = id
    end
  end
  for m = 1, 16 do
    if not widest_m or h.text_width("M" .. m) > h.text_width("M" .. widest_m) then widest_m = m end
  end
  for m = 1, 16 do learned(m, widest_id) end
  for _, id in ipairs(macros.target_ids()) do learned(widest_m, id) end
  -- the refusal
  macros.learn(1, 1)
  enc_param_delta(3, "macro_2", 1)
  table.insert(flashes, flash.text("header"))
  macros.cancel_learn()
  -- the banks
  for b = 1, 4 do
    macros.set_bank(b)
    table.insert(flashes, flash.text("header"))
  end
  for _, text in ipairs(flashes) do
    assert_true(h.text_width(text) <= room, text .. " (" .. h.text_width(text) .. " px) fits the header's " .. room .. " px")
  end
  context.clock.run_for(2)
end)

-- #626: learn's timeout clock is retired, never canceled, so learn ending
-- (K2, a touch, a new learn) as its 10 s resume is posted raises nothing
-- and the old clock ends nothing a newer learn armed
test("learn ending as its timeout's resume is posted retires the clock, never cancels it (#626)", function()
  local context, S, macros = loaded()
  local function at_timeout(fn)
    context.clock.advance_until(S.macro_learn_clock, fn)
    local errors = context.clock.take_errors()
    assert_equal(#errors, 0, "no resume reaches a canceled clock: " .. table.concat(errors, "; "))
  end
  macros.learn(1, 1)
  at_timeout(function() macros.cancel_learn() end)                       -- K2
  assert_equal(macros.learning(), nil)
  macros.learn(1, 2)
  at_timeout(function() enc_param_delta(3, "reverb_mix", 1) end)          -- a touch
  assert_equal(macros.targets(1)[2].id, "reverb_mix", "the touch learned")
  macros.learn(1, 3)
  at_timeout(function() macros.learn(2, 4) end)                          -- a new learn
  local m, k = macros.learning()
  assert_equal(m, 2, "the new learn still waits"); assert_equal(k, 4)
  assert_true(S.macro_learn_clock ~= nil, "on its own clock")
  context.clock.run_for(10.1)
  assert_equal(macros.learning(), nil, "and times out 10 s after it was armed")
  -- long before its wake no resume can be posted: the clock is canceled,
  -- so a burst of learns holds no clock slots
  macros.learn(3, 1)
  local early = S.macro_learn_clock
  macros.cancel_learn()
  assert_equal(clock.threads[early], nil, "an early end cancels the clock")
  -- cleanup cancels a retired clock still waiting
  macros.learn(3, 1)
  local retired = S.macro_learn_clock
  context.clock.run_for(9.95)
  macros.cancel_learn()
  assert_true(clock.threads[retired] ~= nil, "near its wake the clock is retired, and waits for its wake")
  cleanup()
  assert_equal(clock.threads[retired], nil, "cleanup cancels it")
end)

-- 3.9 (#870): learn's timeout clock is the clock helper's, which retires it
test("the macro learn clock stopped as its wake is posted: no clock error, and nothing more happens", function()
  local context, S, macros = loaded()
  macros.learn(1, 1)
  local id = S.macro_learn_clock
  context.clock.advance_until(id, function()
    macros.learn(2, 4)  -- a new learn ends the old one
    assert_true(S.lib.clocks.retired[id] ~= nil, "the helper retired the old clock: its resume is posted")
  end)
  local errors = context.clock.take_errors()
  assert_equal(#errors, 0, "no resume reaches a canceled clock: " .. table.concat(errors, "; "))
  assert_equal(clock.threads[id], nil, "the old clock ended at its wake")
  assert_equal(S.lib.clocks.retired[id], nil, "and the helper forgot it")
  local m, k = macros.learning()
  assert_equal(m, 2, "the newer learn still waits"); assert_equal(k, 4)
  assert_true(S.macro_learn_clock ~= nil and S.macro_learn_clock ~= id, "on its own clock")
end)

test("the shown bank is shared and changing it sends nothing", function()
  local context, S, macros = loaded()
  assert_equal(macros.bank(), 1, "bank 1 at the start")
  local sources = S.lib.mod_sources
  local function shown()
    local keys = {}
    for _, record in ipairs(sources.list("macros")) do keys[#keys + 1] = record.key end
    return table.concat(keys, " ")
  end
  assert_equal(shown(), "macro1 macro2 macro3 macro4", "the sources of bank 1 show")
  context.clear_engine_calls()
  macros.set_bank(2)
  assert_equal(macros.bank(), 2)
  assert_equal(S.lib.ui_flash.text("header"), "macros 5-8")
  assert_equal(#context.engine_calls, 0, "a bank change sends nothing")
  assert_equal(shown(), "macro5 macro6 macro7 macro8")
  assert_equal(table.concat(macros.bank_macros(2), " "), "5 6 7 8")
  assert_equal(table.concat(macros.bank_macros(4), " "), "13 14 15 16")
  for _, bank in ipairs({ 0, 5, 1.5 }) do
    macros.set_bank(bank)
    assert_equal(macros.bank(), 2, "no bank " .. bank)
  end
  assert_equal(macros.bank_has_targets(2), false, "an empty bank")
  macros.set_target(6, 3, "reverb_mix", 0, 1)
  assert_equal(macros.bank_has_targets(2), true, "a bank with a target")
  assert_equal(macros.bank_has_targets(1), false)
  for m = 1, 16 do assert_equal(params:get("macro_" .. m), 0, "no macro moved") end
end)

test("unknown target ids are kept verbatim through a load and a save, with a console line, and do nothing", function()
  local context, S, macros = loaded()
  local path = context.data_dir .. "strata-03.pset"
  local side = context.data_dir .. "strata-03.macros.data"
  params:write(path)
  assert_true(S.lib.data_files.write(side, { version = 1, macros = {
    [1] = { [1] = { id = "future_param", min = 0.1, max = 0.9 }, [2] = { id = "reverb_mix", min = 0, max = 1 } },
    [5] = { [4] = { id = "v9_grain_pitch", min = 0, max = 1 } } } }))
  params:read(path)
  local unknown = macros.targets(1)[1]
  assert_equal(unknown.id, "future_param", "kept")
  assert_equal(unknown.min, 0.1); assert_equal(unknown.max, 0.9)
  assert_true(printed_with(context, "future_param") ~= nil, "a console line names it")
  assert_true(printed_with(context, "v9_grain_pitch") ~= nil, "and the other")
  assert_equal(macros.bank_has_targets(2), false, "an unknown target is no target for the bank's mark")
  params:set("macro_1", 0.5); settle(context)
  assert_near(params:get("reverb_mix"), 0.5, 1e-9, "the known target applies")
  S.engine_senders.macro_1(0.7)
  context.clock.run_for(0.05)
  assert_near(engine_value(S, "reverb_mix"), 0.7, 1e-9, "an LFO skips it too")
  params:write(path)
  local saved = S.lib.data_files.read(side)
  assert_equal(saved.macros[1][1].id, "future_param", "saved again as it was")
  assert_equal(saved.macros[5][4].id, "v9_grain_pitch")
  -- the live file keeps it across a restart
  cleanup()
  local _, next_S, next_macros = loaded({ data_subdir = data_dir_name(context) })
  assert_equal(next_macros.targets(1)[1].id, "future_param", "through the live file")
end)

test("the live file, the PSET side file and the scene block round-trip, sparse", function()
  local context, S, macros = loaded()
  local function fill()
    macros.set_target(1, 1, "reverb_mix", 0.2, 0.9)
    macros.set_target(1, 3, "v2_grain_size", 0, 0.5)
    macros.set_target(7, 8, "v4_main", 1, 0)
  end
  local function assert_filled(where)
    local row = macros.targets(1)[1]
    assert_equal(row.id, "reverb_mix", where)
    assert_near(row.min, 0.2, 1e-9, where); assert_near(row.max, 0.9, 1e-9, where)
    assert_equal(macros.targets(1)[3].id, "v2_grain_size", where)
    assert_near(macros.targets(1)[3].max, 0.5, 1e-9, where)
    assert_equal(macros.targets(7)[8].id, "v4_main", where)
    assert_equal(macros.targets(7)[8].min, 1, where); assert_equal(macros.targets(7)[8].max, 0, where)
    assert_equal(macros.targets(1)[2].id, "", where .. ": an empty row stays empty")
    local count = 0
    for m = 1, 16 do
      for k = 1, 8 do if macros.targets(m)[k].id ~= "" then count = count + 1 end end
    end
    assert_equal(count, 3, where .. ": three targets")
  end
  local function clear()
    for m = 1, 16 do for k = 1, 8 do macros.set_target(m, k, "", 0, 1) end end
  end
  fill()
  -- the scene block: only the rows with an id
  capture_scene(1)
  local block = S.scenes[1].data.macros
  assert_equal(target_count(block), 3, "three entries")
  assert_equal(block[1][2], nil, "no empty row")
  assert_equal(block[2], nil, "no macro without targets")
  assert_equal(block[1][1].id, "reverb_mix")
  clear()
  capture_scene(2)
  assert_equal(next(S.scenes[2].data.macros), nil, "a scene with no targets stores an empty table")
  recall_scene(1, 0)
  assert_filled("recalled")
  recall_scene(2, 0)
  assert_equal(macros.targets(1)[1].id, "", "the empty scene empties them")
  -- the PSET side file
  fill()
  local path = context.data_dir .. "strata-04.pset"
  params:write(path)
  local side = S.lib.data_files.read(context.data_dir .. "strata-04.macros.data")
  assert_equal(target_count(side.macros), 3, "the side file is sparse too")
  clear()
  params:read(path)
  assert_filled("from the PSET")
  -- the live file: saved as the targets change and at cleanup, loaded at the start
  context.clock.run_for(0.2)  -- its write after the PSET load's change
  local live = S.lib.data_files.read(context.data_dir .. "strata/macros.data")
  assert_equal(target_count(live.macros), 3, "saved as the targets were edited")
  cleanup()
  local _, next_S, next_macros = loaded({ data_subdir = data_dir_name(context) })
  macros = next_macros
  assert_filled("after a restart")
end)

test("a burst of target edits writes the live file once, with the newest targets", function()
  local context, S, macros = loaded()
  local live_path = context.data_dir .. "strata/macros.data"
  local writes = 0
  local real_write = S.lib.data_files.write
  S.lib.data_files.write = function(path, value)
    if path == live_path then writes = writes + 1 end
    return real_write(path, value)
  end
  for step = 1, 20 do macros.set_target(1, 1, "reverb_mix", step / 20, 1) end  -- MOD's E3, a detent each
  assert_equal(writes, 0, "nothing is written during the burst")
  context.clock.run_for(0.2)
  assert_equal(writes, 1, "one write after it")
  S.lib.data_files.write = real_write
  local live = S.lib.data_files.read(live_path)
  assert_near(live.macros[1][1].min, 1, 1e-9, "with the newest targets")
  -- cleanup writes at once what still waits
  macros.set_target(2, 1, "delay_mix", 0, 1)
  cleanup()
  live = S.lib.data_files.read(live_path)
  assert_equal(live.macros[2][1].id, "delay_mix", "saved at cleanup")
end)

test("a live file that can be neither read nor set aside is never written over", function()
  local first = loaded()
  cleanup()
  local live_path = first.data_dir .. "strata/macros.data"
  local bad = "return {\n  {1},\n"
  h.write_text(live_path, bad)
  local context = load_strata({ data_subdir = data_dir_name(first), before_init = function()
    local_value("S").lib.data_files.set_aside = function() return nil, "permission denied" end
  end })
  finish_startup(context)
  local S = local_value("S")
  S.lib.macros.set_target(1, 1, "reverb_mix", 0, 1)
  context.clock.run_for(0.2)
  assert_equal(h.file_text(live_path), bad, "not written over after a change")
  cleanup()
  assert_equal(h.file_text(live_path), bad, "nor at cleanup")
  local lines = 0
  for _, line in ipairs(context.printed) do
    if line:find("targets will not be saved", 1, true) then lines = lines + 1 end
  end
  assert_equal(lines, 1, "one console line says saves are off")
end)

test("a damaged live file that is set aside loads empty and saves normally", function()
  local first = loaded()
  cleanup()
  local live_path = first.data_dir .. "strata/macros.data"
  h.write_text(live_path, "return {\n  {1},\n")
  local context = load_strata({ data_subdir = data_dir_name(first) })
  finish_startup(context)
  local S = local_value("S")
  assert_true(util.file_exists(live_path .. ".bak"), "kept as a backup")
  assert_equal(S.lib.macros.targets(1)[1].id, "", "loaded empty")
  S.lib.macros.set_target(1, 1, "reverb_mix", 0, 1)
  context.clock.run_for(0.2)
  assert_equal(S.lib.data_files.read(live_path).macros[1][1].id, "reverb_mix", "saved normally afterward")
end)

test("a PSET without a side file loads empty", function()
  local context, S, macros = loaded()
  local path = context.data_dir .. "strata-05.pset"
  params:write(path)
  os.remove(context.data_dir .. "strata-05.macros.data")
  macros.set_target(3, 2, "reverb_mix", 0, 1)
  params:read(path)
  assert_equal(macros.targets(3)[2].id, "", "a PSET from before 3.4 held no targets")
end)

test("an unreadable side file is set aside and the PSET still loads", function()
  local contents = {
    "return {\n  {1},\n",                                                   -- not a data file
    { version = 2, macros = {} },                                            -- another version
    { version = 1, macros = { [17] = { [1] = { id = "reverb_mix", min = 0, max = 1 } } } },  -- no macro 17
    { version = 1, macros = { [1] = { [9] = { id = "reverb_mix", min = 0, max = 1 } } } },   -- no row 9
    { version = 1, macros = { [1] = { [1] = { id = "reverb_mix", min = 2, max = 1 } } } },   -- a min past 1
    { version = 1, macros = { [1] = { [1] = { id = 4, min = 0, max = 1 } } } },              -- an id that is no string
  }
  for index, content in ipairs(contents) do
    local context, S, macros = loaded()
    params:set("reverb_mix", 0.7)
    local path = context.data_dir .. "strata-06.pset"
    params:write(path)
    local side = context.data_dir .. "strata-06.macros.data"
    h.write_text(side, type(content) == "table" and S.lib.data_files.encode(content) or content)
    macros.set_target(1, 1, "delay_mix", 0, 1)
    params:set("reverb_mix", 0.2)
    params:read(path)
    assert_near(params:get("reverb_mix"), 0.7, 1e-9, "case " .. index .. ": the PSET loaded")
    assert_equal(macros.targets(1)[1].id, "", "case " .. index .. ": the targets are empty")
    assert_true(not util.file_exists(side), "case " .. index .. ": the file is moved")
    assert_true(util.file_exists(side .. ".bak"), "case " .. index .. ": to its first free backup name")
    local line = printed_with(context, ".bak")
    assert_true(line ~= nil and line:find("macros", 1, true) ~= nil, "case " .. index .. ": a console line names it")
  end
end)

test("a scenes file with 16 scenes of 16 full macros loads", function()
  local context, S, macros = loaded()
  local ids = macros.target_ids()
  -- every row of every macro, the longest ids first
  table.sort(ids, function(a, b) return #a > #b end)
  local index = 0
  for m = 1, 16 do
    for k = 1, 8 do
      index = index % #ids + 1
      macros.set_target(m, k, ids[index], 0.123456789, 0.987654321)
    end
  end
  for slot = 1, S.constants.NUM_SCENES do capture_scene(slot) end
  cleanup()  -- writes scenes.data
  local text = h.file_text(context.data_dir .. "strata/scenes.data")
  local tables = select(2, text:gsub("%-%- Table: ", ""))
  assert_true(tables <= S.lib.data_files.DATA_FILES.max_tables, tables .. " tables fit the reader's bound")
  local _, next_S, next_macros = loaded({ data_subdir = data_dir_name(context) })
  for slot = 1, next_S.constants.NUM_SCENES do
    assert_true(next_S.scenes[slot].populated, "scene " .. slot .. " loaded")
    assert_equal(target_count(next_S.scenes[slot].data.macros), 128, "scene " .. slot .. " holds every target")
  end
  for m = 1, 16 do for k = 1, 8 do next_macros.set_target(m, k, "", 0, 1) end end
  recall_scene(16, 0)
  assert_equal(next_macros.targets(16)[8].id, ids[index], "the last scene recalls the last target")
  assert_near(next_macros.targets(16)[8].min, 0.123456789, 1e-9)
end)

test("the 16 macros register as destinations and sources", function()
  local context, S, macros = loaded()
  local destinations = S.LFO_DESTINATIONS
  assert_equal(#destinations, 136, "after v7 amp, 120 (3.8: 1a's dly>rev and 2a's shim dly and shim rev among the globals, 1c's shape and skew in each voice)")
  for m = 1, 16 do
    local entry = destinations[120 + m]
    assert_equal(entry.label, "macro " .. m, "destination " .. (120 + m))
    assert_equal(entry.resolve(), "macro_" .. m)
    assert_equal(entry.group, "macros", "the macros' group")
    assert_equal(entry.fast, nil, "run in Lua")
  end
  local sources = S.lib.mod_sources
  for m = 1, 16 do
    local source = sources.get("macro" .. m)
    assert_true(source ~= nil, "macro" .. m .. " is a source")
    assert_equal(source.name, "M" .. m)
    assert_equal(source.section, "macros")
    assert_equal(source.range[1], 0); assert_equal(source.range[2], 1)
    assert_equal(source.visible(), m <= 4, "macro " .. m .. " shows in bank 1 only")
  end
  params:set("macro_2", 0.25)
  assert_near(sources.get("macro2").value(), 0.25, 1e-9, "the value is the param's")
  assert_near(sources.normalized("macro2"), 0.25, 1e-9, "a unipolar source")
  assert_equal(sources.get("macro2").describe(), "-", "no targets")
  macros.set_target(2, 2, "reverb_mix", 0, 1)
  assert_equal(sources.get("macro2").describe(), "rev mix", "the first target's label")
  macros.set_target(2, 5, "v3_grain_pitch", 0, 1)
  macros.set_target(2, 7, "strata_lfo3_depth", 0, 1)
  assert_equal(sources.get("macro2").describe(), "rev mix +2", "and how many more")
  -- the row's E3 moves the value by a percent a detent
  sources.get("macro2").row.enc(1)
  assert_near(params:get("macro_2"), 0.26, 1e-9, "E3 the value")
  sources.get("macro2").row.fine_enc(1)
  assert_near(params:get("macro_2"), 0.261, 1e-9, "fine E3 a tenth of a percent")
  assert_equal(sources.get("macro2").row.hints(false), "K3:targets E3:value")
  assert_equal(sources.get("macro2").row.press, nil, "MOD opens the target view itself")
  -- an index that is no macro or bank reads nothing
  assert_equal(macros.targets(0), nil); assert_equal(macros.targets(17), nil)
  assert_equal(#macros.bank_macros(5), 0, "no bank 5")
end)

-- 3.6 (plan ruling 4): a module's own control params, registered as targets
test("a registered macro target follows the matrix depths", function()
  local context, S, macros = loaded()
  params:add{ type = "control", id = "x_level", name = "x level", controlspec = controlspec.new(0, 1, "lin", 0, 0.5) }
  params:add{ type = "option", id = "z_mode", name = "z mode", options = { "a", "b" } }
  local before = macros.target_ids()
  -- (the LFO destinations but none and the macros, the LFOs' twelve, then the sixteen depths: read from the list)
  assert_equal(before[#S.LFO_DESTINATIONS - 1 - 16 + 12 + 16], "matrix_16_depth", "read before the registration (3.6's own targets follow it)")
  S.register_macro_target("x_level", "x level")
  local ids = macros.target_ids()
  assert_equal(#ids, #before + 1, "one more")
  assert_equal(ids[#ids], "x_level", "after the matrix depths and the modules' own targets")
  assert_equal(macros.target_label("x_level"), "x level", "with its label")
  S.register_macro_target("y_level", "y level")  -- no such param
  S.register_macro_target("z_mode", "z mode")    -- an option param
  ids = macros.target_ids()
  assert_equal(ids[#ids], "x_level", "a target without a control param is left out")
  assert_equal(macros.set_target(1, 1, "x_level", 0.2, 0.4), true, "a row takes it")
  params:set("macro_1", 0.5); settle(context)
  assert_near(params:get("x_level"), 0.3, 1e-9, "and the macro moves it")
end)

end
