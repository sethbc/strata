-- test/unit/mutation_test.lua
-- Drift, randomize and gentle mutation (lib/mutation.lua)
-- Run alone: lua test/run.lua mutation

return function(h)
-- A voice's values of the given keys
local function values_of(voice, keys)
  local out = {}
  for _, key in ipairs(keys) do out[key] = voice.values[key] end
  return out
end
local GRAIN_VALUE_KEYS = { "grain_size", "grain_density", "grain_pitch", "grain_spread", "grain_mode", "buf_pos", "buf_rate", "buf_scan" }
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, local_value, finish_startup = h.load_strata, h.local_value, h.finish_startup
local deep_copy, show_page = h.deep_copy, h.show_page

test("grain pitch drift wanders subtly around the user-set pitch (C4)", function()
  local context = load_strata()
  local drift_metro = local_value("S").drift_metro
  assert_true(drift_metro.running and drift_metro.event == drift_update, "drift metro running")
  params:set("v1_grain_pitch", 1.5)
  math.randomseed(3)
  local max_offset = 0
  for _ = 1, 20000 do
    drift_metro.event()
    max_offset = math.max(max_offset, math.abs(params:get("v1_grain_pitch") - 1.5))
  end
  assert_true(max_offset > 0.001, "pitch actually drifts (" .. max_offset .. ")")
  assert_true(max_offset < 0.06, "drift stays within a few percent (" .. max_offset .. ")")
  -- a new user value becomes the new center
  params:set("v1_grain_pitch", 0.5)
  for _ = 1, 2000 do drift_metro.event() end
  assert_near(params:get("v1_grain_pitch"), 0.5, 0.06, "walk re-centers on the new value")
  -- locked voices do not drift
  toggle_lock(1)
  local locked_pitch = params:get("v1_grain_pitch")
  for _ = 1, 100 do drift_metro.event() end
  assert_equal(params:get("v1_grain_pitch"), locked_pitch, "locked voice pitch unchanged")
end)

-- X22, fix round 2: the drift tick is a continuous source (10 Hz, a grain
-- pitch a running voice and a buffer voice's position: up to 140 sends a
-- second), so its writes are deferrable: with the budget's window full
-- they wait there, the newest value winning, never straight to the gate
test("the drift tick's sends are deferrable: with the window full they wait in the budget (X22 round 2)", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  S.drift_metro:stop()
  local sync = S.lib.engine_sync
  assert_true(S.voices[1].active, "voice 1 runs")
  params:set("v1_grain_pitch", 1.5)
  local window = S.constants.ENGINE_BUDGET.window_seconds
  context.clock.run_for(window - util.time() % window + window / 2)
  sync.count_sends(S.constants.ENGINE_BUDGET.messages_per_window)
  context.clear_engine_calls()
  drift_update()
  local function pitches()
    local sent = 0
    for _, call in ipairs(context.engine_calls) do
      if call.args[1] == 0 and (call.args[2] == "grainPitch" or call.args[2] == "pitchShift") then sent = sent + 1 end
    end
    return sent
  end
  assert_equal(pitches(), 0, "the drifted pitch waits in the budget")
  assert_true(sync.budget_state().pending >= 1, "pending: " .. sync.budget_state().pending)
  context.clock.run_for(4 * window)
  assert_equal(pitches(), 1, "and goes at a later window")
end)

-- drift_writing tells the param actions a write is the drift's: left set
-- after an error, every later edit would stop re-centering the walk
test("drift_update clears drift_writing when a param action raises (#48)", function()
  load_strata()                                                 -- voice 1 starts at once
  local centers = { v1_grain_pitch = "grain_pitch_base", v1_buf_pos = "buf_pos_base" }
  for _, id in ipairs({ "v1_grain_pitch", "v1_buf_pos" }) do
    params:set("v1_source", id == "v1_buf_pos" and 2 or 1)     -- buffer 1: its position drifts too
    params:set(id, 0.5)                                          -- clear of the rails: every step moves it
    local param = params:lookup_param(id)
    local real_action = param.action
    param.action = function() error(id .. " failed") end
    local ok, message = pcall(drift_update)
    assert_true(not ok and tostring(message):find(id .. " failed", 1, true), id .. ": the error is raised")
    assert_true(tostring(message):find("stack traceback:", 1, true), id .. ": with its traceback")
    assert_equal(local_value("drift_writing"), false, id .. ": drift_writing cleared")
    param.action = real_action
    params:set(id, 0.6)
    assert_equal(local_value(centers[id])[1], 0.6, id .. ": a later edit is the drift's new center")
  end
end)

test("randomize and mutate touch buffer params, never source", function()
  local context = load_strata(); finish_startup(context)
  params:set("v1_source", 2); local freq = params:get("v1_freq")
  local synth_before = values_of(local_value("voices")[1], local_value("voices")[1].param_order)
  math.randomseed(7); randomize_voice(1)
  assert_equal(params:get("v1_freq"), freq, "synth params untouched for a buffer voice")
  assert_true(params:get("v1_buf_rate") ~= 1 or params:get("v1_buf_pos") ~= 0, "buffer params randomized")
  for _ = 1, 20 do
    randomize_voice(1)
    assert_true(params:get("v1_buf_rate") >= 0.5 - 1e-9 and params:get("v1_buf_rate") <= 2 + 1e-9, "rate 0.5-2")
    assert_true(math.abs(params:get("v1_buf_scan")) <= 0.5 + 1e-9, "scan -0.5..0.5")
  end
  params:set("mutation_probability", 1); params:set("mutation_amount", 1)
  local pos_before = params:get("v1_buf_pos")
  gentle_mutate()
  assert_equal(params:get("v1_source"), 2)
  assert_true(params:get("v1_buf_pos") ~= pos_before, "mutation moves buf_pos")
  for key, value in pairs(synth_before) do
    assert_equal(local_value("voices")[1].values[key], value, "mutation leaves synth " .. key .. " alone")
  end
  -- synth-sourced voices keep mutating synth params, never the source
  params:set("v1_source", 1); local mutated = false
  for _ = 1, 5 do gentle_mutate(); if params:get("v1_freq") ~= freq then mutated = true end end
  assert_true(mutated, "synth source mutates synth params again")
  for _ = 1, 20 do randomize_voice(1); gentle_mutate() end
  assert_equal(params:get("v1_source"), 1, "source never randomized or mutated")
  -- the lock covers buffer params
  params:set("v1_source", 5); toggle_lock(1)
  local locked_state = values_of(local_value("voices")[1], GRAIN_VALUE_KEYS)
  randomize_voice(1); gentle_mutate(); for _ = 1, 10 do drift_update() end
  for key, value in pairs(locked_state) do
    assert_equal(local_value("voices")[1].values[key], value, "locked buffer voice keeps " .. key)
  end
end)

test("randomize and mutation work in normalized space for exponential params", function()
  local context = load_strata(); finish_startup(context)   -- voice 1 (synth source) running
  local spec = params:lookup_param("v1_freq").controlspec
  assert_true(spec.minval == 20 and spec.maxval == 2000 and spec.warp_name == "exp",
    "voice 1 freq is the 20-2000 Hz exponential spec this test covers")
  local midpoint = math.sqrt(spec.minval * spec.maxval)
  math.randomseed(11)
  local below, draws = 0, 2000
  for _ = 1, draws do
    randomize_voice(1)
    if params:get("v1_freq") < midpoint then below = below + 1 end
  end
  local share = below / draws
  assert_true(share > 0.35 and share < 0.65,
    "freq randomize (20-2000 Hz exp) lands below the geometric midpoint about half the time (" .. share .. ")")
  -- a mutation step moves freq by at most amount in normalized distance
  params:set("mutation_probability", 1); params:set("mutation_amount", 0.25)
  local max_step = 0
  for _ = 1, 300 do
    params:set("v1_freq", spec:map(math.random()))
    local before = spec:unmap(params:get("v1_freq"))
    gentle_mutate()
    max_step = math.max(max_step, math.abs(spec:unmap(params:get("v1_freq")) - before))
  end
  assert_true(max_step <= 0.25 + 1e-6, "normalized mutation step within amount (" .. max_step .. ")")
  assert_true(max_step > 0.05, "mutation actually moves freq (" .. max_step .. ")")
end)

-- The grain record's mutate groups (lib/voices.lua) are what mutates of
-- the grain and buffer keys
local function grain_record()
  for _, record in ipairs(local_value("S").registry.voice_params) do
    if record.name == "grain" then return record end
  end
end

test("gentle_mutate touches only the grain keys the grain record's mutate groups name", function()
  local context = load_strata(); finish_startup(context)   -- voice 1 running
  params:set("mutation_probability", 1); params:set("mutation_amount", 1)
  params:set("v1_grain_shape", 0.3); params:set("v1_grain_mode", 2)
  math.randomseed(13)
  for _ = 1, 50 do gentle_mutate() end
  assert_equal(params:get("v1_grain_shape"), 0.3, "the window shape never mutates")
  assert_equal(params:get("v1_grain_mode"), 2, "grain mode never mutates")
  -- the groups are the guard: with none, no grain or buffer key mutates
  local record = grain_record()
  local groups = record.mutate
  record.mutate = {}
  for _, source in ipairs({ 1, 2, 10 }) do   -- synth, buffer, input
    params:set("v1_source", source)
    local before = values_of(local_value("voices")[1], GRAIN_VALUE_KEYS)
    for _ = 1, 20 do gentle_mutate() end
    for key, value in pairs(before) do
      assert_equal(local_value("voices")[1].values[key], value, "source " .. source .. ": grain " .. key .. " skipped")
    end
  end
  record.mutate = groups
end)

test("buffer position drifts subtly and reverts to the user-set position", function()
  local context = load_strata(); finish_startup(context)   -- voice 1 running
  assert_true(local_value("voices")[1].active, "voice 1 on")
  params:set("v1_source", 2); params:set("v1_buf_pos", 0.4)
  local synth_freq = params:get("v1_freq")
  math.randomseed(3)
  local max_offset = 0
  for _ = 1, 3000 do
    drift_update()
    max_offset = math.max(max_offset, math.abs(params:get("v1_buf_pos") - 0.4))
  end
  assert_true(max_offset > 0, "buf_pos drifts")
  assert_true(max_offset < 0.05, "drift stays subtle (max " .. max_offset .. ")")
  assert_equal(params:get("v1_freq"), synth_freq, "drift leaves synth params alone")
  params:set("v1_buf_pos", 0.8)
  for _ = 1, 3000 do drift_update() end
  assert_true(math.abs(params:get("v1_buf_pos") - 0.8) < 0.05, "a new user position becomes the center")
  -- a synth-sourced voice's position does not drift
  params:set("v1_source", 1); local pos = params:get("v1_buf_pos")
  for _ = 1, 100 do drift_update() end
  assert_equal(params:get("v1_buf_pos"), pos, "synth source: no position drift")
end)

test("mean_reverting_step: one random step plus a pull toward the base, used by both drifts", function()
  local context = load_strata(); finish_startup(context)   -- voice 1 running
  math.randomseed(5); local random = math.random()
  math.randomseed(5)
  assert_near(mean_reverting_step(1.2, 1.0, 0.004, 0.01), 1.2 + (random - 0.5) * 0.004 - 0.2 * 0.01, 1e-12,
    "current + (random - 0.5) * step - (current - base) * reversion")
  -- drift_update's grain pitch and buffer position steps are exactly that
  params:set("v1_source", 2); params:set("v1_grain_pitch", 1.5); params:set("v1_buf_pos", 0.4)
  for _ = 1, 50 do drift_update() end
  local pitch, position = params:get("v1_grain_pitch"), params:get("v1_buf_pos")
  math.randomseed(9); local pitch_random = math.random(); local position_random = math.random()
  math.randomseed(9); drift_update()
  assert_near(params:get("v1_grain_pitch"), pitch + (pitch_random - 0.5) * 0.004 - (pitch - 1.5) * 0.01, 1e-12,
    "grain pitch drift step")
  assert_near(params:get("v1_buf_pos"), position + (position_random - 0.5) * 0.002 - (position - 0.4) * 0.01, 1e-12,
    "buffer position drift step")
end)

-- Randomize undo (one level, UNDO_SECONDS): S.undo holds the values the last
-- randomize replaced, and undo_randomize puts them back through params:set

-- The param ids randomize_voice sets for voice 1 with its current source
local function randomized_ids()
  local ids = {}
  if voice_uses_synth(1) then
    for _, key in ipairs(local_value("voices")[1].param_order) do
      if key ~= "amp" then ids[#ids + 1] = "v1_" .. key end
    end
  elseif voice_uses_buffer(1) then
    ids = { "v1_buf_pos", "v1_buf_rate", "v1_buf_scan" }
  end
  ids[#ids + 1] = "v1_grain_size"; ids[#ids + 1] = "v1_grain_pitch"
  table.sort(ids)
  return ids
end

local function stored_ids()
  local ids = {}
  for id in pairs(local_value("undo").values) do ids[#ids + 1] = id end
  table.sort(ids)
  return ids
end

test("undo restores the values a randomize changed", function()
  local context = load_strata(); finish_startup(context)   -- voice 1 (synth source) running
  assert_equal(local_value("UNDO_SECONDS"), 5, "UNDO_SECONDS")
  assert_true(not undo_available(1), "no undo before a randomize")
  assert_equal(undo_randomize(), false, "nothing to undo")
  local before = {}
  for _, id in ipairs(randomized_ids()) do before[id] = params:get(id) end
  local amp = params:get("v1_amp")
  math.randomseed(21); randomize_voice(1)
  assert_true(undo_available(1), "undo available for voice 1")
  assert_true(not undo_available(2), "and for no other voice")
  local undo = local_value("undo")
  assert_equal(undo.voice, 1, "S.undo.voice")
  assert_near(undo.until_time, util.time() + 5, 1e-9, "S.undo.until_time")
  assert_equal(table.concat(stored_ids(), " "), table.concat(randomized_ids(), " "),
    "every param randomize sets is stored, amp is not")
  for id, value in pairs(before) do assert_equal(undo.values[id], value, id .. " stored before the change") end
  assert_true(params:get("v1_freq") ~= before.v1_freq, "the randomize changed freq")
  local engine_calls = #context.engine_calls
  assert_equal(undo_randomize(), true, "undo_randomize reports the undo")
  for id, value in pairs(before) do assert_near(params:get(id), value, 1e-9, id .. " restored") end
  assert_equal(params:get("v1_amp"), amp, "amp untouched")
  assert_true(#context.engine_calls > engine_calls, "the restore reaches the engine (params:set)")
  assert_equal(local_value("undo"), nil, "the undo is cleared")
  assert_true(not undo_available(1), "no second undo")
  assert_equal(undo_randomize(), false, "undo_randomize after the undo does nothing")
end)

test("undo expires after 5 s and requests a redraw", function()
  local context = load_strata(); finish_startup(context)
  randomize_voice(1)
  local start = util.time()
  local real_request_redraw = request_redraw
  local requests = {}
  request_redraw = function() requests[#requests + 1] = util.time(); real_request_redraw() end
  context.clock.run_for(4.9)
  assert_true(undo_available(1), "still available at 4.9 s")
  context.clock.run_for(0.11)
  request_redraw = real_request_redraw
  assert_true(not undo_available(1), "expired after 5 s")
  assert_equal(local_value("undo"), nil, "the expiry clears S.undo")
  local at_expiry = false
  for _, time in ipairs(requests) do
    if math.abs(time - (start + 5)) < 1e-6 then at_expiry = true end
  end
  assert_true(at_expiry, "a redraw is requested at until_time, without input")
  assert_equal(local_value("undo_clock"), nil, "the expiry clock is done")
  -- availability follows util.time() even before the clock runs
  randomize_voice(1)
  context.set_time(util.time() + 5)
  assert_true(not undo_available(1), "not available at until_time")
  assert_equal(undo_randomize(), false, "and not undone")
end)

test("a manual edit of a stored param clears the undo, an edit of another param does not", function()
  local context = load_strata(); finish_startup(context)
  randomize_voice(1)
  params:set("v1_grain_density", 77)                 -- not stored
  assert_true(undo_available(1), "an edit of a param randomize left alone keeps the undo")
  params:set("v1_rq", params:get("v1_rq") == 0.5 and 0.4 or 0.5)
  assert_equal(local_value("undo"), nil, "an edit of a stored param clears it")
  assert_equal(local_value("undo_clock"), nil, "and cancels its expiry clock")
  -- every param a randomize stores reports its edits, for each kind of source
  for _, source in ipairs({ 1, 2, 10 }) do            -- synth, buffer, input
    params:set("v1_source", source)
    for _, id in ipairs(randomized_ids()) do
      randomize_voice(1)
      assert_true(local_value("undo").values[id] ~= nil, "source " .. source .. ": " .. id .. " stored")
      local spec = params:lookup_param(id).controlspec
      params:set(id, spec:map(spec:unmap(params:get(id)) < 0.5 and 0.9 or 0.1))
      assert_equal(local_value("undo"), nil, "source " .. source .. ": an edit of " .. id .. " clears the undo")
    end
  end
end)

test("the drift's pitch writes do not clear the undo; undo restores the stored pitch", function()
  local context = load_strata(); finish_startup(context)
  params:set("v1_source", 2)                           -- buffer: the position drifts too
  local pitch, position = params:get("v1_grain_pitch"), params:get("v1_buf_pos")
  math.randomseed(4); randomize_voice(1)
  for _ = 1, 20 do drift_update() end
  assert_true(undo_available(1), "drift writes keep the undo")
  assert_true(undo_randomize(), "undo")
  assert_near(params:get("v1_grain_pitch"), pitch, 1e-9, "the stored pitch is back")
  assert_near(params:get("v1_buf_pos"), position, 1e-9, "the stored position is back")
  assert_near(local_value("grain_pitch_base")[1], pitch, 1e-9, "the drift carries on from the restored pitch")
  assert_near(local_value("buf_pos_base")[1], position, 1e-9, "and the restored position")
end)

test("a randomize of another voice, a recall or a mutation of the voice clears the undo", function()
  local context = load_strata(); finish_startup(context)   -- voices 1 and 2 running
  -- another voice's randomize replaces it (one level)
  randomize_voice(1); randomize_voice(2)
  assert_true(not undo_available(1), "voice 1's undo is gone")
  assert_true(undo_available(2), "voice 2's randomize holds the undo")
  -- a second randomize of the same voice stores the values it replaced
  local first = params:get("v2_grain_size")
  randomize_voice(2)
  assert_equal(local_value("undo").values.v2_grain_size, first, "the latest randomize's previous values")
  -- scene recalls: instant, faded, and recall_scene_instant directly
  capture_scene(1)
  for _, recall in ipairs({
    function() recall_scene(1) end,
    function() recall_scene(1, 2) end,
    function() recall_scene_instant(1) end,
  }) do
    randomize_voice(1); assert_true(undo_available(1), "undo before the recall")
    recall()
    assert_equal(local_value("undo"), nil, "a recall clears the undo")
    cancel_scene_transition()
  end
  -- a mutation step on another voice keeps it; one on the undo's voice clears it
  params:set("mutation_probability", 1); params:set("mutation_amount", 0.5)
  randomize_voice(2); toggle_lock(2)   -- voice 2 locked: only voice 1 mutates
  gentle_mutate()
  assert_true(undo_available(2), "a mutation of another voice keeps the undo")
  toggle_lock(2)
  gentle_mutate()
  assert_equal(local_value("undo"), nil, "a mutation step on the undo's voice clears it")
  -- a mutation step that changes only an unstored param of the voice clears it too
  params:set("v2_source", 10)                           -- input: grain params only
  randomize_voice(2)
  local record = grain_record()
  local groups = record.mutate
  record.mutate = {}                                    -- only grain spread may mutate
  for _, group in ipairs(groups) do
    if group.keys[1] == "grain_spread" then record.mutate[1] = group end
  end
  assert_equal(#record.mutate, 1, "grain spread's own group")
  local spread = params:get("v2_grain_spread")
  for _ = 1, 200 do                                     -- spread mutates in a fifth of the steps
    gentle_mutate()
    if params:get("v2_grain_spread") ~= spread then break end
    assert_true(undo_available(2), "a step that changes nothing on the voice keeps the undo")
  end
  record.mutate = groups
  assert_true(params:get("v2_grain_spread") ~= spread, "grain spread mutated")
  assert_equal(local_value("undo"), nil, "a mutation of grain spread on the voice clears it")
end)

test("a locked voice is not randomized and keeps an earlier undo", function()
  local context = load_strata(); finish_startup(context)
  randomize_voice(1)
  local undo = local_value("undo")
  toggle_lock(2)
  local size = params:get("v2_grain_size")
  randomize_voice(2)
  assert_equal(params:get("v2_grain_size"), size, "locked voice unchanged")
  assert_true(local_value("undo") == undo and undo_available(1), "voice 1's undo stays")
  assert_true(not undo_available(2), "nothing stored for the locked voice")
  randomize_voice(0); randomize_voice(8)                 -- out of range: ignored
  assert_true(local_value("undo") == undo, "out-of-range voices leave the undo alone")
end)

test("an input voice's undo holds only grain size and pitch", function()
  local context = load_strata(); finish_startup(context)
  params:set("v1_source", 10)
  randomize_voice(1)
  assert_equal(table.concat(stored_ids(), " "), "v1_grain_pitch v1_grain_size", "only grain size and pitch")
  params:set("v1_source", 2)
  randomize_voice(1)
  assert_equal(table.concat(stored_ids(), " "), "v1_buf_pos v1_buf_rate v1_buf_scan v1_grain_pitch v1_grain_size",
    "a buffer voice's undo: buffer params, grain size and pitch")
end)

test("the undo flag clears after an error in a param action, and cleanup cancels the expiry clock", function()
  local context = load_strata(); finish_startup(context)
  local param = params:lookup_param("v1_grain_size")
  local real_action = param.action
  param.action = function() error("grain size failed") end
  local ok, message = pcall(randomize_voice, 1)
  assert_true(not ok and tostring(message):find("grain size failed", 1, true), "the error is raised")
  assert_true(tostring(message):find("stack traceback:", 1, true), "with its traceback")
  param.action = real_action
  assert_equal(local_value("undo_writing"), false, "undo_writing cleared")
  randomize_voice(1)
  params:set("v1_grain_size", params:get("v1_grain_size") == 0.2 and 0.3 or 0.2)
  assert_equal(local_value("undo"), nil, "a later edit clears the undo again")
  randomize_voice(1)
  local clock_id = local_value("undo_clock")
  assert_true(clock_id ~= nil, "expiry clock running")
  cleanup()
  assert_equal(local_value("undo_clock"), nil, "cleanup cancels the expiry clock")
  assert_equal(context.clock.threads[clock_id], nil, "the clock is gone")
end)

-- The mutation metro's tick never raises: an error in a step is printed
-- once with its traceback, and the next tick mutates again (#517)
test("an error inside a mutation tick is printed once and the next tick mutates (#517)", function()
  local context = load_strata(); finish_startup(context)   -- voice 1 (synth source) running
  local S = local_value("S")
  params:set("mutation_probability", 1); params:set("mutation_amount", 1)
  -- the tick draws math.random for every param it considers, whatever it caches
  local real_random = math.random
  local failure = "mutation boom"
  math.random = function(...)
    if failure then error(failure) end
    return real_random(...)
  end
  local function reports()
    local count, traced = 0, false
    for _, line in ipairs(context.printed) do
      if line:find("strata: mutation failed: ", 1, true) == 1 then
        count = count + 1
        traced = traced or line:find("stack traceback", 1, true) ~= nil
      end
    end
    return count, traced
  end
  context.printed = {}
  local ok, problem = pcall(function()
    for _ = 1, 3 do S.mutation_metro.event() end
    local count, traced = reports()
    assert_equal(count, 1, "the same error on every tick prints once")
    assert_true(traced, "with its traceback")
    failure = nil
    math.randomseed(4)
    local freq = params:get("v1_freq")
    S.mutation_metro.event()
    assert_true(params:get("v1_freq") ~= freq, "the next good tick mutates")
    failure = "mutation boom"
    S.mutation_metro.event()
    assert_equal(reports(), 2, "the error after a good tick prints again")
    failure = "another mutation boom"
    S.mutation_metro.event()
    assert_equal(reports(), 3, "a different message prints at once")
  end)
  math.random = real_random
  if not ok then error(problem, 0) end
  h.claim_script_errors(context, 3, "strata: mutation failed: ", "another mutation boom")  -- the three it caused (#473)
end)

-- #318: a mutation step moves a param from its stored value, so it is a
-- turn: a quantized freq walks by scale tones even when each step is less
-- than half a scale step (as a set, each would snap back to its tone)
test("mutation steps walk a quantized freq by scale tones (#318)", function()
  local context = load_strata(); finish_startup(context)   -- voices 1 and 2 run
  local variation = local_value("S").lib.variation
  params:set("scale", 2)                                    -- musicutil's first scale (Major)
  params:set("v1_quantize", 1)
  params:set("v1_freq", 300); params:set("v1_freq", 440)
  params:set("mutation_probability", 1); params:set("mutation_amount", 0.01)  -- steps under 0.8 st
  math.randomseed(5)
  local tones = {}
  for _ = 1, 200 do
    gentle_mutate()
    local note = 69 + 12 * math.log(params:get("v1_freq") / 440) / math.log(2)
    local whole = math.floor(note + 0.5)
    assert_near(note, whole, 1e-6, "every mutated freq is a whole note")
    assert_equal(variation.snap_note(whole), whole, "and a tone of the scale (" .. whole .. ")")
    tones[whole] = true
  end
  local count = 0
  for _ in pairs(tones) do count = count + 1 end
  assert_true(count > 2, "the walk reaches more than two tones (" .. count .. ")")
  assert_equal(local_value("S").turning_param, nil, "no turn is left marked")
end)

-- #410: what the review's mutations of lib/mutation.lua survived
test("mutations never move amp or pan, nor any value of a stopped voice (#410)", function()
  local context = load_strata(); finish_startup(context)   -- voices 1 and 2 run
  local voices = local_value("voices")
  assert_true(voices[1].active and voices[2].active and not voices[3].active, "voices 1 and 2 run, 3 is stopped")
  params:set("v4_source", 2)                                -- a stopped buffer voice too
  local stopped = {}
  for _, voice_idx in ipairs({ 3, 4 }) do stopped[voice_idx] = deep_copy(voices[voice_idx]) end
  local levels = {}
  for voice_idx = 1, 2 do levels[voice_idx] = { amp = voices[voice_idx].values.amp, pan = voices[voice_idx].values.pan } end
  params:set("mutation_probability", 1); params:set("mutation_amount", 1)
  math.randomseed(9)
  local moved = false
  for _ = 1, 50 do
    local before = voices[1].values.freq
    gentle_mutate()
    if voices[1].values.freq ~= before then moved = true end
  end
  assert_true(moved, "the running voices mutate")
  for voice_idx = 1, 2 do
    assert_equal(voices[voice_idx].values.amp, levels[voice_idx].amp, "voice " .. voice_idx .. "'s amp never mutates")
    assert_equal(voices[voice_idx].values.pan, levels[voice_idx].pan, "voice " .. voice_idx .. "'s pan never mutates")
  end
  for voice_idx, before in pairs(stopped) do
    for key, value in pairs(before.values) do
      assert_equal(voices[voice_idx].values[key], value, "stopped voice " .. voice_idx .. "'s " .. key)
    end
  end
end)

test("the drift leaves a stopped voice's grain pitch and buffer position (#410)", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  params:set("v3_source", 2)                                -- buffer 1, stopped
  params:set("v3_grain_pitch", 1.5); params:set("v3_buf_pos", 0.5)
  params:set("v1_source", 2)                                -- a running buffer voice drifts both
  params:set("v1_grain_pitch", 1.5); params:set("v1_buf_pos", 0.5)
  math.randomseed(4)
  for _ = 1, 50 do drift_update() end
  assert_equal(voices[3].values.grain_pitch, 1.5, "a stopped voice's grain pitch does not drift")
  assert_equal(voices[3].values.buf_pos, 0.5, "nor its buffer position")
  assert_true(voices[1].values.grain_pitch ~= 1.5 and voices[1].values.buf_pos ~= 0.5, "a running voice's do")
end)

test("the undo's expiry clock forgets its id before it clears the undo, so it never cancels itself (#410)", function()
  local context = load_strata(); finish_startup(context)
  randomize_voice(1)
  local expiry_id = local_value("undo_clock")
  local expiry = context.clock.threads[expiry_id]
  assert_true(expiry ~= nil, "an expiry clock runs")
  local real_cancel, self_canceled = clock.cancel, false
  clock.cancel = function(coro_id, ...)
    if coro_id == expiry_id and coroutine.running() == expiry then self_canceled = true end
    return real_cancel(coro_id, ...)
  end
  context.clock.run_for(5.1)
  clock.cancel = real_cancel
  assert_true(not undo_available(1), "the undo expired")
  assert_true(not self_canceled, "the expiry clock never canceled itself")
  assert_equal(local_value("undo_clock"), nil, "its id is forgotten")
end)

-- #557: one randomize and undo for every page, S.lib.mutation.randomize(spec)
-- and S.lib.mutation.undo(), with the one S.undo naming its page, section
-- and voice

-- A value of param_id other than its current one, so a set runs its action
local function other_value(param_id)
  local param = params:lookup_param(param_id)
  if param.t == params.tOPTION then return param.selected % param.count + 1 end
  if param.t == params.tBINARY then return 1 - params:get(param_id) end
  if param.t == params.tNUMBER then
    return params:get(param_id) < param.max and params:get(param_id) + 1 or params:get(param_id) - 1
  end
  local spec = param.controlspec
  return spec:map(spec:unmap(params:get(param_id)) < 0.5 and 0.9 or 0.1)
end

local function page_index(name) return local_value("S").constants.UI_PAGES.index[name] end

test("randomize records the old values and undo restores them (#557)", function()
  local context = load_strata(); finish_startup(context)
  local mutation = local_value("S").lib.mutation
  local FX = page_index("FX")
  assert_near(params:get("reverb_mix"), 0.43, 1e-9, "reverb mix at its default")
  assert_near(params:get("reverb_size"), 0.8, 1e-9, "reverb size at its default")
  local size_saw_mix
  local engine_calls = #context.engine_calls
  assert_equal(mutation.randomize({ page = FX, section = "reverb", draws = {
    { id = "reverb_mix", draw = function() return 0.45 end },
    { id = "reverb_size", draw = function() size_saw_mix = params:get("reverb_mix"); return 0.9 end },
  } }), true, "randomize reports the randomize")
  assert_near(params:get("reverb_mix"), 0.45, 1e-9, "the first draw is set")
  assert_near(params:get("reverb_size"), 0.9, 1e-9, "the second draw is set")
  assert_near(size_saw_mix, 0.45, 1e-9, "a later draw reads an earlier one's new value")
  assert_true(#context.engine_calls > engine_calls, "the draws reach the engine through the actions")
  local undo = local_value("undo")
  assert_equal(undo.page, FX, "S.undo.page")
  assert_equal(undo.section, "reverb", "S.undo.section")
  assert_equal(undo.voice, nil, "S.undo.voice: FX has none")
  assert_near(undo.values.reverb_mix, 0.43, 1e-9, "the old mix is held")
  assert_near(undo.values.reverb_size, 0.8, 1e-9, "the old size is held")
  assert_near(undo.until_time, util.time() + 5, 1e-9, "S.undo.until_time")
  assert_true(local_value("undo_clock") ~= nil, "the expiry clock runs")
  assert_equal(mutation.undo(), true, "undo reports the undo")
  assert_near(params:get("reverb_mix"), 0.43, 1e-9, "the mix is back")
  assert_near(params:get("reverb_size"), 0.8, 1e-9, "the size is back")
  assert_equal(local_value("undo"), nil, "the undo ends")
  assert_equal(local_value("undo_clock"), nil, "with its expiry clock")
  assert_equal(mutation.undo(), false, "nothing more to undo")
end)

-- A set's action may change a param drawn later: a loop start's cuts a
-- length the new start leaves no room for. randomize holds every drawn
-- param's value before its first set, so the undo restores the length as it
-- was before the randomize, not as the start's action cut it
test("randomize holds every old value before its first set, so undo restores a pair an action changed (#557)", function()
  local context = load_strata(); finish_startup(context)
  local mutation = local_value("S").lib.mutation
  params:set("v2_loop_start", 0); params:set("v2_loop_length", 1)
  assert_true(mutation.randomize({ page = page_index("VOICE"), section = "probe", voice = 2, draws = {
    { id = "v2_loop_start", draw = function() return 0.6 end },    -- its action cuts the length to 0.4
    { id = "v2_loop_length", draw = function() return 0.25 end },
  } }), "randomized")
  assert_near(params:get("v2_loop_start"), 0.6, 1e-9, "the start is set")
  assert_near(params:get("v2_loop_length"), 0.25, 1e-9, "the length is set")
  assert_near(local_value("undo").values.v2_loop_length, 1, 1e-9, "the length held is the one before the randomize")
  assert_true(mutation.undo(), "undo")
  assert_near(params:get("v2_loop_start"), 0, 1e-9, "the start is back")
  assert_near(params:get("v2_loop_length"), 1, 1e-9, "the length is back whole, not cut")
end)

test("a locked voice's spec changes nothing (#557)", function()
  local context = load_strata(); finish_startup(context)
  local mutation = local_value("S").lib.mutation
  local VOICE = page_index("VOICE")
  mutation.randomize({ page = page_index("FX"), section = "delay",
    draws = { { id = "delay_mix", draw = function() return 0.2 end } } })
  local earlier = local_value("undo")
  toggle_lock(2)
  local size = params:get("v2_grain_size")
  local drawn = false
  assert_equal(mutation.randomize({ page = VOICE, section = "grain", voice = 2,
    draws = { { id = "v2_grain_size", draw = function() drawn = true; return 0.4 end } } }), false,
    "a locked voice's randomize reports nothing done")
  assert_equal(params:get("v2_grain_size"), size, "its param is unchanged")
  assert_true(not drawn, "nothing is drawn")
  assert_true(local_value("undo") == earlier, "the earlier undo stays")
  assert_equal(mutation.randomize({ page = VOICE, section = "mix", voice = 1, draws = {} }), false,
    "an empty section reports nothing done")
  assert_true(local_value("undo") == earlier, "and keeps the earlier undo")
end)

test("undo_for is true only on the same page, section and voice within 5 s (#557)", function()
  local context = load_strata(); finish_startup(context)
  local mutation = local_value("S").lib.mutation
  local VOICE, MAIN = page_index("VOICE"), page_index("MAIN")
  assert_true(not mutation.undo_for(VOICE, "grain", 2), "nothing held before a randomize")
  mutation.randomize({ page = VOICE, section = "grain", voice = 2,
    draws = { { id = "v2_grain_size", draw = function() return 0.4 end } } })
  assert_true(mutation.undo_for(VOICE, "grain", 2), "the same page, section and voice")
  assert_true(not mutation.undo_for(VOICE, "crossmod", 2), "another section")
  assert_true(not mutation.undo_for(VOICE, "grain", 1), "another voice")
  assert_true(not mutation.undo_for(MAIN, "grain", 2), "another page")
  assert_true(not undo_available(2), "MAIN's undo_available is MAIN's whole-voice undo only")
  context.set_time(util.time() + 4.9)
  assert_true(mutation.undo_for(VOICE, "grain", 2), "still at 4.9 s")
  context.set_time(util.time() + 0.1)
  assert_true(not mutation.undo_for(VOICE, "grain", 2), "not at 5 s")
  assert_equal(mutation.undo(), false, "and undo does nothing then")
  -- randomize_voice is MAIN's whole-voice spec
  randomize_voice(3)
  assert_true(mutation.undo_for(MAIN, "voice", 3) and undo_available(3), "randomize_voice holds MAIN's undo")
end)

-- The params a page randomize may set besides randomize_voice's (VOICE's
-- grain and crossmod sections, FX's), each ending the undo when edited
local PAGE_RANDOMIZED_IDS = { "v1_grain_density", "v1_grain_spread", "v1_mod_speed",
  "v1_mod_amp_amt_1", "v1_mod_amp_amt_2", "v1_mod_amp_amt_3", "v1_mod_freq_amt_1", "v1_mod_freq_amt_2",
  "v1_mod_freq_amt_3", "master_density", "drift_amount", "filter_type", "filter_freq", "filter_res",
  "delay_time", "delay_feedback", "delay_mix", "reverb_mix", "reverb_size", "reverb_damp" }

test("an edit of a held param ends the undo (#557)", function()
  local context = load_strata(); finish_startup(context)
  local mutation = local_value("S").lib.mutation
  local FX = page_index("FX")
  for _, id in ipairs(PAGE_RANDOMIZED_IDS) do
    mutation.randomize({ page = FX, section = "probe", draws = { { id = id, draw = function() return other_value(id) end } } })
    local other = id == "reverb_damp" and "reverb_size" or "reverb_damp"
    params:set(other, other_value(other))
    assert_true(mutation.undo_for(FX, "probe", nil), id .. ": an edit of a param the undo does not hold keeps it")
    params:set(id, other_value(id))
    assert_equal(local_value("undo"), nil, "an edit of " .. id .. " ends the undo")
  end
end)

-- #538: norns' Binary:set sends no MIDI-map CC, so a binary draw goes
-- through set_binary_param and a controller mapped to it follows
test("a binary draw goes through set_binary_param, echoing to a mapped CC (#557)", function()
  local context = load_strata(); finish_startup(context)
  local mutation = local_value("S").lib.mutation
  local controller = context.midi.plug(1)
  norns.pmap.data.v1_quantize = { dev = 1, ch = 1, cc = 31, in_lo = 0, in_hi = 127, out_lo = 0, out_hi = 1,
    echo = true, value = 0 }
  local function echoes()
    local values = {}
    for _, message in ipairs(controller.sent) do
      if message[2] == 31 then table.insert(values, message[3]) end
    end
    return table.concat(values, ",")
  end
  assert_equal(params:get("v1_quantize"), 0, "quantize starts off")
  mutation.randomize({ page = page_index("VOICE"), section = "variation", voice = 1,
    draws = { { id = "v1_quantize", draw = function() return 1 end } } })
  assert_equal(params:get("v1_quantize"), 1, "the draw is set")
  assert_equal(echoes(), "127", "the controller hears the randomize")
  assert_true(mutation.undo(), "undo")
  assert_equal(params:get("v1_quantize"), 0, "the old value is back")
  assert_equal(echoes(), "127,0", "and the controller hears the undo")
end)

test("a pattern spec restores the exact old steps (#557)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local mutation, SEQ = S.lib.mutation, page_index("SEQ")
  local old = { 15, 0, 8, 0, 12, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0, 10 }
  S.lib.sequencer.replace_pattern(3, old)
  toggle_lock(3)                                       -- lock covers params, not patterns
  math.randomseed(12)
  assert_equal(mutation.randomize({ page = SEQ, section = "pattern", voice = 3, pattern = 3 }), true,
    "a pattern spec randomizes a locked voice's pattern")
  assert_true(table.concat(S.patterns[3], ",") ~= table.concat(old, ","), "the pattern changed")
  assert_true(mutation.undo_for(SEQ, "pattern", 3), "its undo is held")
  assert_true(mutation.undo(), "undo")
  assert_equal(table.concat(S.patterns[3], ","), table.concat(old, ","), "the exact old steps are back")
  -- a pattern edit of the held voice ends the undo, one of another voice does not
  mutation.randomize({ page = SEQ, section = "pattern", voice = 3, pattern = 3 })
  mutation.note_pattern_edit(2)
  assert_true(mutation.undo_for(SEQ, "pattern", 3), "an edit of another voice's pattern keeps it")
  mutation.note_pattern_edit(3)
  assert_equal(local_value("undo"), nil, "an edit of the held voice's pattern ends it")
end)

-- The first selectable row of a section in voice 1's VOICE rows
local function first_row_of(section)
  for index, row in ipairs(voice_page_rows(1)) do
    if row.section == section and row.selectable ~= false then return index end
  end
end

-- VOICE's walk: the first row of each section of voice 1 as a synth voice
-- and as a buffer voice, with the spec section each must give (a buffer
-- voice's synth section holds its own undo: "synth (buffer)")
local function voice_walk_cases(S)
  local buffer_source
  for option, name in ipairs(S.constants.SOURCE_OPTIONS) do
    if name == "buf 1" then buffer_source = option end
  end
  local cases = {}
  for _, source in ipairs({ { name = "synth", option = S.constants.SOURCE_SYNTH }, { name = "buf 1", option = buffer_source } }) do
    params:set("v1_source", source.option)
    local seen = {}
    for _, row in ipairs(voice_page_rows(1)) do
      if row.selectable ~= false and not seen[row.section] then
        seen[row.section] = true
        local expected = row.section
        if expected == "synth" and source.option ~= S.constants.SOURCE_SYNTH then expected = "synth (buffer)" end
        cases[#cases + 1] = { name = "v1 " .. source.name .. ", " .. row.section .. "'s first row",
          source = source.option, section = row.section, expected = expected }
      end
    end
  end
  return cases
end

-- Every page record with randomize_section: in each of its layout states,
-- and on VOICE with the cursor on the first row of each section of a synth
-- voice and of a buffer voice, every param its spec draws reports an edit
-- to note_param_edit, so an edit ends the undo and never comes back on it
-- (AGENTS.md, Randomize undo). The pages that randomize add the field; this
-- test covers each one. Each case runs on a fresh load, and a layout state
-- is taken from that load's own record: a state's setup acts on the script
-- it was built in, so one from an earlier load would move that load's
-- cursor and leave the fresh one's where it starts
test("every drawn param of every page's randomize_section calls note_param_edit (#557)", function()
  load_strata()
  local S = local_value("S")
  local pages = {}
  for index, name in ipairs(S.constants.UI_PAGES) do
    local record = S.registry.pages[index]
    if record.randomize_section then
      local cases = { { name = "as loaded" } }
      for state_index, state in ipairs(record.layout_states or {}) do
        cases[#cases + 1] = { name = state.name, state = state_index }
      end
      if name == "VOICE" then
        for _, case in ipairs(voice_walk_cases(S)) do cases[#cases + 1] = case end
      end
      pages[#pages + 1] = { index = index, name = name, cases = cases }
    end
  end
  assert_true(#pages >= 1 and pages[1].name == "MAIN", "MAIN randomizes")
  local voice_sections = {}
  for _, page in ipairs(pages) do
    -- per page: one whose sections draw params must have some checked; a
    -- pattern page (its spec a pattern, SEQ) draws none
    local checked, pattern_page = 0, false
    for _, case in ipairs(page.cases) do
      local context = load_strata(); finish_startup(context)
      show_page(page.name)
      local fresh = local_value("S")
      local record = fresh.registry.pages[page.index]
      local where = page.name .. ", " .. case.name
      if case.state then
        local state = record.layout_states[case.state]
        assert_equal(state.name, case.name, where .. ": the fresh load's own state")
        if state.setup then state.setup(context) end
      elseif case.section then
        params:set("v1_source", case.source)
        fresh.lib.pages_voice.place_cursor(first_row_of(case.section))  -- VOICE's own cursor API
      end
      local spec = record.randomize_section()
      if spec and spec.pattern ~= nil then pattern_page = true end
      if case.expected then assert_equal(spec and spec.section, case.expected, where .. ": the cursor's section") end
      if page.name == "VOICE" and spec then voice_sections[spec.section] = true end
      local real_note = note_param_edit
      local noted = {}
      note_param_edit = function(param_id) noted[param_id] = true; return real_note(param_id) end
      local ok, problem = pcall(function()
        for _, entry in ipairs(spec and spec.draws or {}) do
          params:set(entry.id, other_value(entry.id))
          assert_true(noted[entry.id], where .. ": an edit of " .. entry.id .. " calls note_param_edit")
          checked = checked + 1
        end
      end)
      note_param_edit = real_note
      if not ok then error(problem, 0) end
    end
    assert_true(pattern_page or checked > 0,
      page.name .. ": a page that randomizes params draws some in one of its states (" .. checked .. " checked)")
  end
  for _, section in ipairs({ "synth", "synth (buffer)", "input", "grain", "crossmod", "mix", "variation",
    "filter & sends", "bookmarks" }) do
    assert_true(voice_sections[section], "VOICE's " .. section .. " section is checked")
  end
end)

-- The groundwork before 3.8 (package 2a): MAIN's randomize and the
-- mutations read the records' main_randomize and mutate groups, which hold
-- 3.7's sets
local function sorted_ids(ids)
  local copy = {}
  for index, id in ipairs(ids) do copy[index] = id end
  table.sort(copy)
  return table.concat(copy, ",")
end
local function with_prefix(voice, keys)
  local ids = {}
  for index, key in ipairs(keys) do ids[index] = "v" .. voice .. "_" .. key end
  return ids
end

test("MAIN's randomize draws 3.7's sets on every voice and source", function()
  load_strata()
  local S = local_value("S")
  local function drawn(voice)
    local ids = {}
    for index, entry in ipairs(S.lib.mutation.voice_spec(voice).draws) do ids[index] = entry.id end
    return ids
  end
  for _, voice in ipairs({ 1, 4 }) do
    -- synth: every synth key but amp, in param_order, then grain size and pitch
    local synth = {}
    for _, key in ipairs(S.voices[voice].param_order) do
      if key ~= "amp" then synth[#synth + 1] = key end
    end
    synth[#synth + 1] = "grain_size"; synth[#synth + 1] = "grain_pitch"
    params:set("v" .. voice .. "_source", 1)
    assert_equal(table.concat(drawn(voice), ","), table.concat(with_prefix(voice, synth), ","), "voice " .. voice .. " synth")
    params:set("v" .. voice .. "_source", 2)
    assert_equal(table.concat(drawn(voice), ","),
      table.concat(with_prefix(voice, { "buf_pos", "buf_rate", "buf_scan", "grain_size", "grain_pitch" }), ","),
      "voice " .. voice .. " buffer, in order")
    params:set("v" .. voice .. "_source", 10)
    assert_equal(table.concat(drawn(voice), ","), table.concat(with_prefix(voice, { "grain_size", "grain_pitch" }), ","),
      "voice " .. voice .. " input")
  end
  -- every voice and source: the draws land inside each param's range
  math.randomseed(21)
  for voice = 1, S.constants.NUM_VOICES do
    for _, source in ipairs({ 1, 3, 10 }) do
      params:set("v" .. voice .. "_source", source)
      for _, entry in ipairs(S.lib.mutation.voice_spec(voice).draws) do
        local minval, maxval = param_range(entry.id)
        local value = entry.draw()
        assert_true(value >= minval and value <= maxval, entry.id .. " draws inside its range")
      end
    end
  end
end)

test("mutations reach 3.7's sets; amp, pan, env, mode and source are never touched", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  for voice = 1, S.constants.NUM_VOICES do
    if not S.voices[voice].active then toggle_voice(voice) end
  end
  params:set("mutation_probability", 1); params:set("mutation_amount", 1)
  local function mutated(voice)
    local seen, ids = {}, {}
    local set = params.set
    params.set = function(self, id, ...)
      if id:match("^v" .. voice .. "_") and not seen[id] then seen[id] = true; ids[#ids + 1] = id end
      return set(self, id, ...)
    end
    local ok, problem = pcall(function() for _ = 1, 40 do gentle_mutate() end end)
    params.set = set
    assert_true(ok, tostring(problem))
    return ids
  end
  math.randomseed(23)
  for _, voice in ipairs({ 1, 4 }) do
    local synth = {}
    for _, key in ipairs(S.voices[voice].param_order) do
      if key ~= "amp" and key ~= "pan" then synth[#synth + 1] = key end
    end
    for _, key in ipairs({ "grain_size", "grain_pitch", "grain_spread" }) do synth[#synth + 1] = key end
    params:set("v" .. voice .. "_source", 1)
    assert_equal(sorted_ids(mutated(voice)), sorted_ids(with_prefix(voice, synth)), "voice " .. voice .. " synth")
    params:set("v" .. voice .. "_source", 2)
    assert_equal(sorted_ids(mutated(voice)), sorted_ids(with_prefix(voice, { "buf_pos", "buf_rate", "buf_scan",
      "grain_size", "grain_pitch", "grain_spread" })), "voice " .. voice .. " buffer")
    params:set("v" .. voice .. "_source", 10)
    assert_equal(sorted_ids(mutated(voice)), sorted_ids(with_prefix(voice, { "grain_size", "grain_pitch", "grain_spread" })),
      "voice " .. voice .. " input")
  end
  -- never amp, pan, the window shape, the mode or the source, on any voice and source
  for voice = 1, S.constants.NUM_VOICES do
    for _, source in ipairs({ 1, 3, 10 }) do
      params:set("v" .. voice .. "_source", source)
      for _, id in ipairs(mutated(voice)) do
        local key = id:match("^v%d+_(.+)$")
        assert_true(key ~= "amp" and key ~= "pan" and key ~= "grain_shape" and key ~= "grain_mode" and key ~= "source"
          and not key:match("^mod_"), id .. " is never mutated")
      end
    end
  end
end)


-- 3.8 (package 3b, ruling 46): a voice preset's load or copy holds the
-- voice's capture from before it, undone by a quick ALT+K2 on VOICE
local function preset_session()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  return context, S, S.lib.voice_presets
end

local function quick_alt_k2()
  key(1, 1); key(2, 1); key(2, 0); key(1, 0)
end

-- Whether VOICE's held voice undo of voice_idx stands (undo_for is true on
-- any VOICE section of its voice for a held load or copy)
local function voice_undo_held(S, voice_idx)
  return S.lib.mutation.undo_for(S.constants.UI_PAGES.index.VOICE, "voice", voice_idx)
end

-- VOICE on voice_idx, the cursor on the first row of section
local function voice_page_on(S, voice_idx, section)
  show_page("VOICE")
  S.selected_voice = voice_idx
  for index, row in ipairs(voice_page_rows(voice_idx)) do
    if row.section == section and row.selectable ~= false then
      S.lib.pages_voice.place_cursor(index)
      return
    end
  end
  error("no section " .. section)
end

test("a held voice undo puts the voice back", function()
  local _, S, presets = preset_session()
  params:set("v2_grain_size", 0.21)
  assert_true(presets.save(2, 1, "fm"), "an fm preset")
  params:set("v4_grain_size", 0.33)
  local before = deep_copy(S.lib.scenes.capture_voice(4))
  assert_true(presets.load(4, 1), "loaded")
  assert_equal(S.voices[4].name, "fm", "voice 4 on fm")
  assert_true(voice_undo_held(S, 4), "the load is held")
  voice_page_on(S, 4, "mix")
  quick_alt_k2()
  assert_equal(S.undo, nil, "the undo is used")
  assert_equal(S.voices[4].name, before.type, "the type from before")
  for key, value in pairs(before.values) do
    assert_near(S.voices[4].values[key], value, 1e-9 * math.max(1, math.abs(value)), key .. " from before")
  end
end)

test("an edit after a load ends its undo", function()
  local _, S, presets = preset_session()
  assert_true(presets.save(2, 1, "fm"), "an fm preset")
  assert_true(presets.load(4, 1), "loaded")
  assert_true(voice_undo_held(S, 4), "held")
  params:set("v4_grain_size", 0.12)
  assert_true(not voice_undo_held(S, 4), "the edit ends it")
  assert_equal(S.undo, nil, "no undo")
end)

test("an edit of a key the load brought ends its undo", function()
  local _, S, presets = preset_session()
  assert_true(presets.save(2, 1, "fm"), "an fm preset")
  assert_equal(S.voices[4].name, "sub", "voice 4 on sub, which has no ratio")
  assert_true(presets.load(4, 1), "loaded")
  assert_true(voice_undo_held(S, 4), "held")
  params:set("v4_ratio", params:lookup_param("v4_ratio").controlspec:map(0.9))
  assert_true(not voice_undo_held(S, 4), "an edit of fm's ratio ends it")
end)

-- ruling 46 amended (3b's fix round): the undo puts back what a load can
-- change (the type, its synth keys, the In keys) and leaves every Out key
-- at its present value
test("the undo leaves an Out key the drift moved where it is", function()
  local _, S, presets = preset_session()
  assert_true(presets.save(2, 1, "fm"), "an fm preset")
  params:set("v4_source", S.constants.SOURCE_SYNTH + 1)
  toggle_voice(4)
  params:set("v4_buf_pos", 0.5)
  assert_true(presets.load(4, 1), "loaded")
  set_drifted_param("v4_buf_pos", 0.4938)  -- the drift's write, no edit
  assert_true(voice_undo_held(S, 4), "the drift ends nothing")
  assert_true(S.lib.mutation.undo(), "undone")
  assert_equal(S.voices[4].name, "sub", "the type from before")
  assert_near(S.voices[4].values.buf_pos, 0.4938, 1e-9, "the position stays where the drift left it")
end)

test("the undo leaves an Out key a scene step set where it is", function()
  local _, S, presets = preset_session()
  assert_true(presets.save(2, 1, "fm"), "an fm preset")
  params:set("v4_grain_size", 0.33)
  assert_true(presets.load(4, 1), "loaded")
  S.lib.scenes.set_value("v4_seq_length", 9)  -- as a fade's step sets a param
  S.lib.scenes.set_value("v4_mute", 1)
  assert_true(voice_undo_held(S, 4), "an Out key's write ends nothing")
  assert_true(S.lib.mutation.undo(), "undone")
  assert_equal(S.voices[4].name, "sub", "the type from before")
  assert_near(S.voices[4].values.grain_size, 0.33, 1e-9, "an In key from before")
  assert_equal(S.voices[4].values.seq_length, 9, "the Out keys keep their present values")
  assert_equal(S.voices[4].values.mute, 1, "the mute too")
end)

test("the undo keeps the voice's present active and source", function()
  local _, S, presets = preset_session()
  assert_true(presets.save(2, 1, "fm"), "an fm preset")
  assert_true(not S.voices[4].active, "voice 4 stopped")
  local own_type = S.voices[4].name
  assert_true(presets.load(4, 1), "loaded")
  toggle_voice(4)
  params:set("v4_source", S.constants.SOURCE_SYNTH + 1)
  local source = S.voices[4].source
  assert_true(voice_undo_held(S, 4), "a start and a source switch are no sound edit")
  voice_page_on(S, 4, "grain")
  quick_alt_k2()
  assert_equal(S.undo, nil, "undone")
  assert_true(S.voices[4].active, "still running")
  assert_equal(S.voices[4].source, source, "the present source")
  assert_equal(S.voices[4].name, own_type, "the type from before")
end)

test("a held voice undo lapses after UNDO_SECONDS", function()
  local context, S, presets = preset_session()
  assert_true(presets.save(2, 1, "fm"), "an fm preset")
  assert_true(presets.load(4, 1), "loaded")
  local VOICE = S.constants.UI_PAGES.index.VOICE
  assert_true(S.lib.mutation.undo_for(VOICE, "grain", 4), "any VOICE section of voice 4")
  assert_true(S.lib.mutation.undo_for(VOICE, "voice", 4), "the type row's section too")
  assert_true(not S.lib.mutation.undo_for(VOICE, "grain", 3), "not another voice")
  assert_true(not S.lib.mutation.undo_for(S.constants.UI_PAGES.index.MAIN, "voice", 4), "not another page")
  context.clock.run_for(S.constants.UNDO_SECONDS + 0.01)
  assert_true(not voice_undo_held(S, 4), "lapsed")
  assert_equal(S.undo, nil, "cleared")
  voice_page_on(S, 4, "grain")
  local name = S.voices[4].name
  quick_alt_k2()
  assert_equal(S.voices[4].name, name, "no undo after the window")
end)

test("a copy made through copy() is undone by ALT+K2 on VOICE", function()
  local _, S, presets = preset_session()
  local before = deep_copy(S.lib.scenes.capture_voice(5))
  assert_true(presets.copy(2, 5), "copied")
  assert_equal(S.voices[5].name, "fm", "voice 5 on voice 2's type")
  voice_page_on(S, 5, "grain")
  quick_alt_k2()
  assert_equal(S.voices[5].name, before.type, "voice 5's own type")
  for key, value in pairs(before.values) do
    assert_near(S.voices[5].values[key], value, 1e-9 * math.max(1, math.abs(value)), key .. " from before")
  end
end)

test("a load's type stands over a pending type choice", function()
  local context, S, presets = preset_session()
  assert_true(presets.save(2, 1, "fm"), "an fm preset")
  voice_page_on(S, 1, "voice")
  local pulse = S.lib.types.record("pulse").index
  for _ = 1, pulse - S.lib.types.of(1).index do enc(3, 1) end
  assert_equal(S.lib.types.pending(1), pulse, "the choice is pulse")
  context.clear_engine_calls()
  assert_true(presets.load(1, 1), "loaded before the settle")
  assert_equal(S.lib.types.pending(1), nil, "the choice is canceled")
  context.clock.run_for(S.lib.types.TYPES.settle_seconds + 0.1)
  assert_equal(S.voices[1].name, "fm", "voice 1 is fm")
  for _, call in ipairs(context.calls_named("setVoiceType")) do
    assert_true(not (call.args[1] == 0 and call.args[2] == pulse - 1), "no setVoiceType for pulse")
  end
end)

-- #892: a writer flag restores the value it found, so a write nested in
-- another (here a randomize inside a randomize's draw) leaves the outer
-- write's flag set until the outer write ends
test("a nested undo write leaves the flag as it found it (#892)", function()
  local context = load_strata(); finish_startup(context)
  local mutation = local_value("S").lib.mutation
  local FX = page_index("FX")
  local nested_ran, after_nested
  assert_true(mutation.randomize({ page = FX, section = "reverb", draws = {
    { id = "reverb_mix", draw = function()
      nested_ran = mutation.randomize({ page = FX, section = "size", draws = {
        { id = "reverb_size", draw = function() return 0.7 end } } })
      return 0.45
    end },
    { id = "reverb_damp", draw = function() after_nested = local_value("undo_writing"); return 0.3 end },
  } }), "the outer randomize ran")
  assert_true(nested_ran, "the nested randomize ran")
  assert_equal(after_nested, true, "the outer write's flag stands after the nested write")
  assert_equal(local_value("undo_writing"), false, "and clears when the outer write ends")
end)

-- A new undo stops the expiry clock of the one it replaces, even when that
-- one was held inside its own write (a nested randomize): an orphaned
-- clock would clear the new undo at its own, earlier, wake
test("a new undo stops the clock of the one it replaces, a nested one's too", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local mutation = S.lib.mutation
  local FX = page_index("FX")
  local inner_clock
  assert_true(mutation.randomize({ page = FX, section = "reverb", draws = {
    { id = "reverb_mix", draw = function()
      mutation.randomize({ page = FX, section = "size", draws = {
        { id = "reverb_size", draw = function() return 0.7 end } } })
      inner_clock = local_value("undo_clock")
      context.set_time(util.time() + 1)  -- the outer undo is held a second after the inner one
      return 0.45
    end },
  } }), "the outer randomize ran")
  assert_true(inner_clock ~= nil and inner_clock ~= local_value("undo_clock"), "two clocks were started")
  assert_equal(context.clock.threads[inner_clock], nil, "the inner undo's clock is stopped as the outer is held")
  context.clock.run_for(S.constants.UNDO_SECONDS - 0.5)  -- past the inner undo's window, inside the outer's
  assert_true(mutation.undo_for(FX, "reverb", nil), "the outer undo is still held")
  assert_true(local_value("undo_clock") ~= nil, "with its clock")
  context.clock.run_for(1)
  assert_true(not mutation.undo_for(FX, "reverb", nil), "and ends at its own time")
  assert_equal(#context.clock.take_errors(), 0, "no clock error")
end)

test("a nested drift write leaves the flag as it found it (#892)", function()
  load_strata()
  local S = local_value("S")
  local param = params:lookup_param("v1_grain_pitch")
  local real_action = param.action
  local after_nested
  param.action = function(value)
    set_drifted_param("v1_buf_pos", 0.5)
    after_nested = S.drift_writing
    real_action(value)
  end
  set_drifted_param("v1_grain_pitch", 1.2)
  param.action = real_action
  assert_equal(after_nested, true, "the outer write's flag stands after the nested write")
  assert_equal(S.drift_writing, false, "and clears when the outer write ends")
  -- an error in a nested write puts back the outer write's flag, then the
  -- outer's own puts back false
  local position = params:lookup_param("v1_buf_pos")
  local real_position_action = position.action
  position.action = function() error("buffer position failed") end
  local nested_ok
  param.action = function(value)
    nested_ok = pcall(set_drifted_param, "v1_buf_pos", 0.25)
    after_nested = S.drift_writing
    real_action(value)
  end
  set_drifted_param("v1_grain_pitch", 1.3)
  param.action, position.action = real_action, real_position_action
  assert_equal(nested_ok, false, "the nested write raised")
  assert_equal(after_nested, true, "the outer flag after a nested write's error")
  assert_equal(S.drift_writing, false, "cleared at the outer write's end")
end)

-- #870: the undo's expiry clock on the clock helper. An edit that ends
-- the undo as the clock's wake is posted retires the clock: its wake
-- prints no clock error and clears nothing (a new undo held since stands)
test("the undo clock stopped as its wake is posted: no clock error, and nothing more happens (#870)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  randomize_voice(1)
  local expiry_id = local_value("undo_clock")
  assert_equal(type(expiry_id), "number", "the expiry clock's id")
  context.clock.advance_until(expiry_id, function()
    clear_undo()
    randomize_voice(2)  -- a new undo, held before the old clock's wake is delivered
  end)
  local errors = context.clock.take_errors()
  assert_equal(#errors, 0, "no clock error at the wake: " .. tostring(errors[1]))
  assert_true(undo_available(2), "the old clock's wake does not end the new undo")
  assert_true(local_value("undo_clock") ~= expiry_id, "the new undo has its own clock")
  assert_equal(S.lib.clocks.retired[expiry_id], nil, "the old clock ended at its wake")
  assert_equal(context.clock.threads[expiry_id], nil, "and is gone")
  context.clock.run_for(S.constants.UNDO_SECONDS + 0.01)
  assert_true(not undo_available(2), "the new undo ends at its own time")
  assert_equal(local_value("undo_clock"), nil, "with its clock")
  assert_equal(#context.clock.take_errors(), 0, "no clock error")
end)


-- #922, #927: the holds the undo takes beyond a page randomize's, each made
-- as a player makes it; each returns where the undo is held (page, section,
-- a voice of it)
local HOLDS = {
  chain = function(S)
    for voice_idx = 1, S.constants.NUM_VOICES do
      for step = 1, 16 do S.patterns[voice_idx][step] = 0 end
    end
    S.patterns[1][1] = 15
    capture_scene(1)
    S.patterns[1][1], S.patterns[1][2] = 0, 9
    params:set("seq_chain", 1); params:set("seq_chain_from", 1); params:set("seq_chain_scenes", 1)
    pattern_clock_start(); pattern_clock_stop()
    return S.constants.UI_PAGES.index.SEQ, "pattern", 4
  end,
  new = function(S)
    capture_scene(1)
    params:set("rseq2_new", 1)
    return S.constants.UI_PAGES.index.MOD, "rseq2", nil
  end,
  learn = function(S)
    capture_scene(1)
    S.lib.matrix.set_routing(3, "macro1", "")
    S.lib.matrix.learn(3)
    enc_param_delta(3, "v3_grain_pitch", 1)
    return S.constants.UI_PAGES.index.MOD, "matrix", nil
  end,
}

-- What ends each hold besides the three every hold has (a randomize, a
-- recall, the window): an edit of what it holds. And what keeps it
local HOLD_EDITS = {
  chain = {
    ends = {
      ["a step toggled"] = function() toggle_pattern_step(5, 3) end,
      ["a step's attribute"] = function(S) S.lib.sequencer.set_step_attr(2, 1, "prob", 30) end,
      ["a length"] = function() params:set("v6_seq_length", 7) end,
    },
    keeps = {["an edit of a param it does not hold"] = function() params:set("v1_grain_density", 77) end},
  },
  new = {
    ends = {
      ["a value of the sequence set by hand"] = function(S) S.lib.random_sequences.set_value(2, 3, 0.5) end,
      ["a PSET's lists loaded"] = function(_, context)
        local path = context.data_dir .. "strata-01.pset"
        params:write(path)
        params:read(path)
      end,
    },
    keeps = {["a value of another"] = function(S) S.lib.random_sequences.set_value(1, 3, 0.5) end},
  },
  learn = {
    ends = {
      ["the routing edited"] = function(S) S.lib.matrix.edit_routing(3, "macro2", "v3_grain_pitch") end,
      ["its depth"] = function() params:set("matrix_3_depth", 40) end,
      ["the touched param set"] = function() params:set("v3_grain_pitch", 2.5) end,
      ["the touched param's grid fader"] = function() set_param_from_column("v3_grain_pitch", 1, 8) end,
    },
    keeps = {["the touched param's turn going on"] = function() enc_param_delta(3, "v3_grain_pitch", 1) end},
  },
}

-- 3.9's 2c (ruling 2c-3): a chain start's hold takes every voice's lane
-- lengths (S.lib.lanes) with the patterns, and its undo puts them back
local function chain_on_scene_1(S)
  S.lib.sequencer.set_level(1, 1, 15)
  capture_scene(1)
  params:set("seq_chain", 1); params:set("seq_chain_from", 1); params:set("seq_chain_scenes", 1)
end

test("a chain start's undo puts the lane lengths back (2c)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local lanes, mutation = S.lib.lanes, S.lib.mutation
  lanes.set_length(1, "a", 5)
  chain_on_scene_1(S)
  lanes.set_length(1, "a", nil); lanes.set_length(2, "chance", 3)
  pattern_clock_start(); pattern_clock_stop()
  assert_equal(lanes.length(1, "a"), 5, "the link applied the scene's lane A")
  assert_equal(lanes.length(2, "chance"), nil, "and made the live chance lane follow")
  assert_true(mutation.undo_for(S.constants.UI_PAGES.index.SEQ, "pattern", 1), "the start's undo is held")
  assert_true(mutation.undo(), "and used")
  assert_equal(lanes.length(1, "a"), nil, "the undo puts lane A back to following")
  assert_equal(lanes.length(2, "chance"), 3, "and the chance lane's 3")
end)

test("a chain start that changes only a lane length holds its undo (2c)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local lanes, mutation = S.lib.lanes, S.lib.mutation
  chain_on_scene_1(S)
  lanes.set_length(1, "gate", 2)
  pattern_clock_start(); pattern_clock_stop()
  assert_equal(lanes.length(1, "gate"), nil, "the link made the gate lane follow")
  assert_true(mutation.undo_for(S.constants.UI_PAGES.index.SEQ, "pattern", 1), "a lane length alone holds the undo")
end)

-- 3.9's 4a (rulings 2c-3, 4a-1): the hold takes every voice's letters too
-- (S.lib.pattern_letters: the playing one, the others' patterns, the
-- order), and its undo puts them back
test("a chain start's undo puts the letters back (4a)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local letters, mutation = S.lib.pattern_letters, S.lib.mutation
  chain_on_scene_1(S)  -- the scene: every voice on A alone
  S.lib.sequencer.set_level(1, 4, 15)
  letters.switch_now(1, "C")
  S.lib.sequencer.set_level(1, 9, 15)
  local c = S.lib.sequencer.whole(1)
  pattern_clock_start(); pattern_clock_stop()
  assert_equal(letters.current(1), "A", "the link applied the scene's letters")
  assert_true(not letters.used(1, "C"), "and C is unused in it")
  assert_true(mutation.undo_for(S.constants.UI_PAGES.index.SEQ, "pattern", 1), "the start's undo is held")
  assert_true(mutation.undo(), "and used")
  assert_equal(letters.current(1), "C", "the undo puts C back playing")
  assert_equal(S.patterns[1][9], 15, "with its pattern")
  assert_true(letters.used(1, "A"), "and A stored")
  letters.switch_now(1, "A")
  assert_equal(S.patterns[1][4], 15, "A as it was before the start")
  assert_equal(S.patterns[1][9], 0)
  letters.switch_now(1, "C")
  assert_equal(S.patterns[1][9], c.levels[9], "C again")
end)

test("a chain start that changes only the letters holds its undo (4a)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local letters, mutation = S.lib.pattern_letters, S.lib.mutation
  chain_on_scene_1(S)
  letters.switch_now(2, "B")  -- B a copy of A: the playing pattern is the scene's
  pattern_clock_start(); pattern_clock_stop()
  assert_equal(letters.current(2), "A", "the link put voice 2 back on A")
  assert_true(mutation.undo_for(S.constants.UI_PAGES.index.SEQ, "pattern", 2), "the letters alone hold the undo")
end)

test("each hold ends as a page randomize's does (#922, #927)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local mutation = S.lib.mutation
  local MAIN_PAGE = S.constants.UI_PAGES.index.MAIN
  for _, kind in ipairs({"chain", "new", "learn"}) do
    local function held(page, section, voice) return mutation.undo_for(page, section, voice) end
    local ends = {
      ["a randomize"] = function()
        randomize_voice(1)
        assert_true(mutation.undo_for(MAIN_PAGE, "voice", 1), kind .. ": the randomize holds its own")
      end,
      ["a recall"] = function() recall_scene_instant(1) end,
      ["the window"] = function() context.clock.run_for(S.constants.UNDO_SECONDS + 0.1) end,
    }
    for name, edit in pairs(HOLD_EDITS[kind].ends) do ends[name] = function() edit(S, context) end end
    for name, event in pairs(ends) do
      local page, section, voice = HOLDS[kind](S)
      assert_true(held(page, section, voice), kind .. " is held before " .. name)
      event()
      assert_true(not held(page, section, voice), kind .. ": " .. name .. " ends it")
      if name ~= "a randomize" then
        assert_equal(mutation.undo(), false, kind .. ": after " .. name .. " there is nothing to undo")
      end
      clear_undo()
    end
    for name, edit in pairs(HOLD_EDITS[kind].keeps) do
      local page, section, voice = HOLDS[kind](S)
      edit(S)
      assert_true(held(page, section, voice), kind .. ": " .. name .. " keeps it")
      clear_undo()
    end
    -- a hold replaces whatever is held, as a randomize does
    randomize_voice(1)
    local page, section, voice = HOLDS[kind](S)
    assert_true(not mutation.undo_for(MAIN_PAGE, "voice", 1), kind .. " replaces MAIN's undo")
    assert_true(held(page, section, voice), kind .. " holds its own")
    clear_undo()
  end
end)


-- #1015: filter_mix was the one matrix destination whose action did not
-- call note_param_edit, so a set of it after a learn that touched it kept
-- the learn's hold, and an undo then put back the value from before the
-- learn over the user's later edit. Fails if filter_mix's action stops
-- calling note_param_edit
test("a set of filter_mix after a learn that touched it ends the learn's hold (#1015)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local MOD = S.constants.UI_PAGES.index.MOD
  S.lib.matrix.set_routing(3, "macro1", "")
  S.lib.matrix.learn(3)
  enc_param_delta(3, "filter_mix", 1)                  -- the turn that learns
  assert_true(S.lib.mutation.undo_for(MOD, "matrix", nil), "the learn holds its undo")
  assert_equal(S.undo.routing.param, "filter_mix", "the learn touched filter_mix")
  params:set("filter_mix", 0.5)                        -- PARAMS, MIDI or a script set
  assert_true(not S.lib.mutation.undo_for(MOD, "matrix", nil), "a set of filter_mix ends the learn's hold")
  assert_equal(S.lib.mutation.undo(), false, "there is nothing to undo")
  assert_near(params:get("filter_mix"), 0.5, 1e-9, "the user's edit stays")
end)

-- #1015: every matrix destination's action calls note_param_edit with its
-- own id (v<i>_main resolved to its voice's main param, as the matrix
-- resolves it at each step), so a learn's hold ends at any edit of the
-- param it touched, and a new destination cannot miss the call. Fails if
-- the call is removed from any one destination's action
test("every matrix destination's action calls note_param_edit (#1015)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local destinations = S.lib.matrix.destination_ids()
  assert_true(#destinations > 0, "the matrix has destinations")
  local real_note = note_param_edit
  local noted
  note_param_edit = function(param_id) noted[param_id] = true; return real_note(param_id) end
  local checked, silent = 0, {}
  local ok, problem = pcall(function()
    for _, dest in ipairs(destinations) do
      local voice = dest:match("^v(%d+)_main$")
      local id = voice and main_param_id(tonumber(voice)) or dest
      assert_true(params.lookup[id] ~= nil, dest .. " resolves to a param (" .. tostring(id) .. ")")
      noted = {}
      local before = params:get(id)
      params:set(id, other_value(id))
      assert_true(params:get(id) ~= before, id .. ": the set changed its value")
      if not noted[id] then silent[#silent + 1] = id end
      checked = checked + 1
    end
  end)
  note_param_edit = real_note
  if not ok then error(problem, 0) end
  assert_equal(table.concat(silent, ", "), "", "every destination's action calls note_param_edit")
  assert_equal(checked, #destinations, "every destination was checked (" .. checked .. " of " .. #destinations .. ")")
end)

end
