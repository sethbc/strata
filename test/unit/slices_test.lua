-- test/unit/slices_test.lua
-- Slices (3.7, design §3.1-§3.6; package 2b): lib/slices.lua's markers from
-- equal parts or the transients pass (analyzeBuffer, the bufferOnsets poll,
-- buf<n>.onsets), the v<i>_slices option, and a slice played as a note
-- through S.lib.notes: its region on the own note (regionStart and
-- regionLength) or on an extra slot (noteRegion), and a one-shot note that
-- plays to its end. S.lib.scan (package 2a) is a double of its one function
-- the slices consume, pass_seconds
-- Run alone: lua test/run.lua slices

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, local_value, finish_startup, write_text = h.load_strata, h.local_value, h.finish_startup,
  h.write_text

local function slices() return local_value("S").lib.slices end

-- The engine's bufferState report of the slot's newest load, holding seconds
local function report(context, slot, seconds)
  local S = local_value("S")
  context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent, seconds))
end

-- Load path into the slot and let it take effect with seconds of audio
local function settle_load(context, slot, path, seconds)
  local S = local_value("S")
  load_buffer(slot, path)
  if S.buffers[slot].awaiting_zero then report(context, slot, 0) end
  report(context, slot, seconds)
  assert_equal(S.lib.buffers.status(slot), "loaded", "slot " .. slot .. " holds " .. path)
end

-- The slot's peaks file as the engine writes it (frames at 48 kHz)
local function write_peaks(slot, seconds)
  local folder = local_value("S").lib.scenes.scene_data_dir
  util.make_dir(folder)
  local parts = {}
  for index = 1, 64 do parts[index] = "0.500" end
  write_text(folder .. "buf" .. slot .. ".peaks", string.format("strata-peaks 1\nslot %d\nframes %d\nrate 48000\n"
    .. "generation 1\npeaks %s\n", slot, math.floor(seconds * 48000 + 0.5), table.concat(parts, " ")))
end

local function tick(context, ticks)
  context.clock.run_for((ticks or 2) / local_value("UI_PAGES").FRAMES_PER_SECOND + 0.001)
end

local function lfo_step(context, count)
  for _ = 1, count or 1 do context.clock.advance_until(local_value("S").lfo_clock) end
end

-- S.lib.scan's pass_seconds (package 2a) as a double: fraction x full while
-- full is a number (one shot with a moving scan), else nil (wrap)
local function scan_double(S, full)
  local double = {full = full}
  local scan = S.lib.scan
  function scan.pass_seconds(_, fraction) return double.full and fraction * double.full or nil end
  return double
end

-- A started script: voice 1 (running) reads buffer 1, which holds seconds
-- of audio (default 2 s: 96000 frames) with its peaks read; count equal
-- slices when count is given; v1_slices set to option (1 off, 2 one, 3
-- overlap) when given
local function sliced(seconds, count, option)
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  seconds = seconds or 2
  settle_load(context, 1, context.audio_dir .. "loop.wav", seconds)
  write_peaks(1, seconds); tick(context)
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  if count then
    assert_true(S.lib.samples.set(1, "mode", 2)); assert_true(S.lib.samples.set(1, "count", count))
    S.lib.slices.make(1)
  end
  if option then params:set("v1_slices", option) end
  context.clear_engine_calls()
  return context, S
end

local function list_text(list)
  local parts = {}
  for index, value in ipairs(list or {}) do parts[index] = tostring(value) end
  return "{" .. table.concat(parts, ", ") .. "}"
end

-- An engine call as "name(arg, ...)", numbers to 4 decimals
local function call_text(call)
  local args = {}
  for index, value in ipairs(call.args) do
    args[index] = type(value) == "number" and (string.format("%.4f", value):gsub("%.?0+$", "")) or tostring(value)
    if args[index] == "-0" or args[index] == "" then args[index] = "0" end
  end
  return call.name .. "(" .. table.concat(args, ", ") .. ")"
end

local function call_texts(context, only)
  local texts = {}
  for _, call in ipairs(context.engine_calls) do
    if not only or only[call.name] then table.insert(texts, call_text(call)) end
  end
  return table.concat(texts, " ")
end

-- A real bound stereo buffer and a clock at 90 against the file's 120 BPM.
local function stretch_ready()
  local context, S = sliced(2, 4, 3)
  S.locked[1] = true
  params:set("clock_tempo", 90)
  S.lib.samples.set(1, "tempo", 120)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  params:set("v1_grain_spread", 0)
  params:set("v1_grain_shape", 0.5)
  params:set("v1_grain_size", 0.02)
  params:set("v1_grain_density", 100)
  params:set("v1_follow", 2)
  return context, S
end

-- #1892: the engine values sliced Stretch's eligibility copies, read from
-- the engine source: the window bank, its Hann shape and skew middle, the
-- density prepareStretch keeps and scatter's Stretch destinations
test("sliced Stretch's copies of engine values match the engine source (#1892)", function()
  load_strata()
  local STRETCH = slices().STRETCH
  local source = h.stubs.strip_sc_comments(h.engine_sources())
  local function method(name)
    local value = tonumber(source:match(name .. "%s*{%s*%^%s*(%d+)%s*}"))
    assert_true(value ~= nil, "the engine source has " .. name .. " { ^N }")
    return value
  end
  assert_equal(STRETCH.window_shapes, method("windowShapes"), "windowShapes")
  assert_equal(STRETCH.window_skews, method("windowSkews"), "windowSkews")
  assert_equal(STRETCH.hann_shape, method("windowHannShape"), "windowHannShape")
  assert_true(source:find("windowSkewMiddle%s*{%s*%^%s*%(this%.windowSkews%s*%-%s*1%)%s*div:%s*2%s*}") ~= nil,
    "windowSkewMiddle is (windowSkews - 1) div: 2")
  local low, high = source:match("density:%s*density%.clip%(%s*([%d%.]+)%s*,%s*([%d%.]+)%s*%)")
  assert_equal(STRETCH.density_min, tonumber(low), "prepareStretch's density floor")
  assert_equal(STRETCH.density_max, tonumber(high), "prepareStretch's density ceiling")
  local mask = source:match("destinations%.bitAnd%((%d+)%)")
  assert_equal(STRETCH.scatter_destinations, tonumber(mask), "stretchScatterChanged's destinations")
end)

test("sliced Stretch warms the current source before a note and reuses its marker list", function()
  local context, S = stretch_ready()
  local function calls() return context.calls_named("prepareStretch") end
  assert_equal(#calls(), 1, "prepare at configuration, before any note")
  assert_equal(call_text(calls()[1]), "prepareStretch(0, 0, 96000, 0.75, 0.02, 100, 0,24000,48000,72000)")
  context.clear_engine_calls()
  S.lib.slices.play(1, 2, {owner = "grid", key = "first", velocity = 1})
  lfo_step(context, 2)
  assert_equal(#calls(), 0, "stable ticks and notes request no further work")
  S.lib.slices.nudge_marker(1, 2, 480)
  S.lib.slices.play(1, 2, {owner = "grid", key = "changed", velocity = 1})
  local changed = calls()
  assert_equal(#changed, 1, "a marker edit before the next clock tick")
  assert_equal(changed[1].args[7], "0,24480,48000,72000")
  local sent = call_texts(context, {prepareStretch=true, noteOn=true, noteRegion=true})
  assert_true(sent:find("prepareStretch", 1, true) ~= nil)
  params:set("clock_tempo", 160)
  lfo_step(context, 2)
  assert_near(calls()[2].args[4], 160/120, 1e-6, "new effective scan")
  params:set("clock_tempo", 120)
  lfo_step(context, 2)
  assert_equal(calls()[3].args[3], 96000, "original tempo keeps the source analysis warm")
  assert_equal(calls()[3].args[4], 1, "unity playback")
end)

test("a stopped voice prewarms after scene recall and invalidates an equal-length replacement", function()
  local context, S = stretch_ready()
  local function last()
    local calls = context.calls_named("prepareStretch")
    assert_true(#calls > 0, "a preparation command exists")
    return calls[#calls].args
  end
  toggle_voice(1)
  capture_scene(1)
  params:set("v1_source", S.constants.SOURCE_SYNTH)
  assert_equal(last()[3], 0, "source switch explicitly clears previous table")
  context.clear_engine_calls()
  recall_scene_instant(1)
  assert_true(not S.voices[1].active)
  assert_equal(last()[3], 96000, "original stopped buffer has a warm request")
  context.clear_engine_calls()
  settle_load(context, 1, context.audio_dir .. "loop.wav", 2)
  tick(context) -- the peaks read: Stretch prepares on its frames
  lfo_step(context, 2)
  assert_equal(last()[3], 96000, "same file, frames and settings, new source generation")
  context.clear_engine_calls()
  params:set("v1_follow", 3)
  assert_equal(last()[3], 0, "Repitch clears the existing preparation")
  lfo_step(context, 2)
  assert_equal(#context.calls_named("prepareStretch"), 1)
end)

test("explicit sequencer slices warm while MIDI slice mapping is off, and repair follows source selection", function()
  local context, S = stretch_ready()
  params:set("v1_slices", 1)
  context.clear_engine_calls()
  S.lib.sequencer.set_level(1, 1, 15)
  S.lib.sequencer.set_step_attr(1, 1, "slice", 2)
  lfo_step(context)
  local requests = context.calls_named("prepareStretch")
  assert_equal(#requests, 1, "a programmed slice can warm before the sequencer starts")
  assert_equal(requests[1].args[3], 96000)
  context.clear_engine_calls()
  params:set("clock_tempo", 160)
  pattern_clock_start()
  local prep, hit
  for i, call in ipairs(context.engine_calls) do
    if call.name == "prepareStretch" then prep = i end
    if call.name == "setGrainParam" and call.args[1] == 0 and call.args[2] == "regionLength"
      and call.args[3] > 0 then hit = i end
  end
  assert_true(prep and hit and prep < hit, "the new tempo's request precedes the first own-note region")
  pattern_clock_stop()
  context.clear_engine_calls()
  S.lib.engine_sync.resend_voice(1)
  local source, repair
  for i, call in ipairs(context.engine_calls) do
    if call.name == "setGrainSource" then source = i end
    if call.name == "prepareStretch" and call.args[3] > 0 then repair = i end
  end
  assert_true(source and repair and source < repair, "repair reinstates source before the preparation")
end)

test("only a stable forward one-shot warms, including the default centered Hann window", function()
  local context, S = stretch_ready()
  local function check(id, value, expected)
    context.clear_engine_calls()
    params:set(id, value)
    lfo_step(context, 2)
    local calls = context.calls_named("prepareStretch")
    if expected == nil then assert_equal(#calls, 0, id)
    else assert_equal(#calls, 1, id); assert_equal(calls[1].args[3], expected, id) end
  end
  check("v1_grain_shape", 0.57, nil)
  check("v1_grain_skew", 0.5, 0)
  check("v1_grain_skew", 0, 96000)
  check("v1_reverse", 100, 0)
  check("v1_reverse", 0, 96000)
  check("v1_grain_cloud", 2, 0)
  check("v1_grain_cloud", 1, 96000)
  check("v1_buf_scan", -1, 0)
  check("v1_buf_scan", 1, 96000)
  check("v1_scan_mode", 1, 0)
  check("v1_scan_mode", 3, 96000)
  context.clear_engine_calls()
  S.locked[1] = false
  set_drifted_param("v1_grain_pitch", 1.02)
  assert_equal(context.calls_named("prepareStretch")[1].args[3], 0, "the first actual drift edit withdraws the map")
end)

test("a sequenced own pitch change keeps the held extra slice's source prepared", function()
  local context, S = stretch_ready()
  local slot = S.lib.slices.play(1, 2, {owner = "midi", key = 61, velocity = 1, extra_only = true})
  assert_true(slot and slot > 1, "the held slice has its own extra reader")
  local seq = S.lib.sequencer
  seq.set_level(1, 1, 15)
  seq.set_step_attr(1, 1, "notes", {12})
  context.clear_engine_calls()
  pattern_clock_start()
  lfo_step(context)
  local rate
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    if call.args[1] == 0 and call.args[2] == "bufRate" then rate = call.args[3] end
  end
  assert_near(rate, 2, 1e-6, "the own reader plays an octave up")
  assert_equal(S.lib.notes.find(1, "midi", 61), slot, "the original extra is still held")
  assert_equal(params:get("v1_buf_rate"), 1, "the step left the stored rate alone")
  assert_equal(#context.calls_named("prepareStretch"), 0, "an own pitch change leaves the source hint alone")
  pattern_clock_stop()
  lfo_step(context)
  assert_equal(#context.calls_named("prepareStretch"), 0, "returning the own reader to unity keeps the same hint")
  params:set("v1_grain_pitch", 1.25)
  assert_equal(context.calls_named("prepareStretch")[1].args[3], 0, "shared grain pitch withdraws the hint")
end)

test("a dynamic pitch route, writer or pending load withdraws an old Stretch request", function()
  local context, S = stretch_ready()
  context.clear_engine_calls()
  S.lib.matrix.set_home(1, "v1_grain_pitch")
  params:set("strata_lfo1_depth", 0.5)
  params:set("strata_lfo1", 1)
  S.lib.slices.play(1, 2, {owner = "midi", key = "modulated", velocity = 1})
  assert_equal(context.calls_named("prepareStretch")[1].args[3], 0, "new fast LFO before its first note")
  context.clear_engine_calls()
  params:set("strata_lfo1", 0)
  lfo_step(context, 2)
  assert_equal(context.calls_named("prepareStretch")[1].args[3], 96000, "static state resumes")
  context.clear_engine_calls()
  record_buffer(1)
  lfo_step(context)
  assert_equal(context.calls_named("prepareStretch")[1].args[3], 0, "writer withdraws the old preparation")
  settle_load(context, 1, context.audio_dir .. "loop.wav", 2)
  tick(context)
  lfo_step(context, 2)
  context.clear_engine_calls()
  load_buffer(1, context.audio_dir .. "other.wav")
  lfo_step(context)
  assert_equal(context.calls_named("prepareStretch")[1].args[3], 0, "a load over same-sized audio is pending")
end)

-- #1891: the engine binds only a reader whose size and density match the
-- request (readyStretchInfo), so each change re-prepares; a type edit
-- changes neither, and a clear withdraws
test("a size, density or master density change re-prepares; a type edit does not; a clear withdraws (#1891)", function()
  local context, S = stretch_ready()
  local function after(label, change)
    context.clear_engine_calls()
    change()
    lfo_step(context, 2)
    local calls = context.calls_named("prepareStretch")
    assert_equal(#calls, label == "type" and 0 or 1, label)
    return calls[1]
  end
  assert_equal(call_text(after("size", function() params:set("v1_grain_size", 0.05) end)),
    "prepareStretch(0, 0, 96000, 0.75, 0.05, 100, 0,24000,48000,72000)", "the new size")
  assert_equal(call_text(after("density", function() params:set("v1_grain_density", 50) end)),
    "prepareStretch(0, 0, 96000, 0.75, 0.05, 50, 0,24000,48000,72000)", "the new density")
  assert_equal(call_text(after("master density", function() params:set("master_density", 2) end)),
    "prepareStretch(0, 0, 96000, 0.75, 0.05, 100, 0,24000,48000,72000)", "density x master density")
  after("type", function() params:set("v1_type", 2) end)
  assert_equal(call_text(after("clear", function() clear_buffer(1) end)), "prepareStretch(0, 0, 0, 0, 0, 0, 0)",
    "a clear withdraws with frames 0")
end)

-- The engine ignores a prepareStretch it cannot use and keeps the older
-- request (#1784), so Lua withdraws with frames 0 on every path that takes
-- a prepared voice off its slot or out of eligibility, never counting on a
-- mismatched request to replace the old one
test("every way a prepared voice leaves its slot or eligibility withdraws with frames 0", function()
  local leaves = {
    {"source to synth", function(S) params:set("v1_source", S.constants.SOURCE_SYNTH) end},
    {"source to input", function(S) params:set("v1_source", S.constants.SOURCE_INPUT) end},
    {"slices option off", function() params:set("v1_slices", 1) end},
    {"slice mode off", function(S)
      assert_true(S.lib.samples.set(1, "mode", 1))
      S.lib.slices.make(1)
    end},
    {"follow off", function() params:set("v1_follow", 1) end},
    {"file tempo removed", function(S) S.lib.samples.set(1, "tempo", nil) end},
    {"freeze", function(S) S.lib.freeze.toggle(1) end},
    {"density below 1 Hz", function()
      params:set("v1_grain_density", 5)
      params:set("master_density", 0.1)
    end},
    {"crossmod frequency", function()
      params:set("v1_mod_source_1", 3)
      params:set("v1_mod_freq_amt_1", 0.5)
    end},
    {"grain position", function() params:set("v1_buf_pos", 0.25) end},
  }
  for _, leave in ipairs(leaves) do
    local context, S = stretch_ready()
    context.clear_engine_calls()
    leave[2](S)
    lfo_step(context, 2)
    local calls = context.calls_named("prepareStretch")
    assert_true(#calls > 0, leave[1] .. ": something was sent")
    assert_equal(call_text(calls[1]), "prepareStretch(0, 0, 0, 0, 0, 0, 0)", leave[1] .. " withdraws")
  end
end)

-- Question 4 of F02's round 1: the engine ignores a request whose frames
-- are not its bufferFrames. Only the peaks file's frames line is written
-- with exactly those (writeSlotPeaks, in the action that sets them); the
-- stored record's frames pass the 0.01 s length check up to 480 frames
-- away, so with no peaks read the voice is not prepared on them, and the
-- row names the peaks (fix round 2); once they are read it is prepared
test("sliced Stretch prepares only on the peaks file's frames, never the stored record's", function()
  local context, S = stretch_ready()
  lfo_step(context, 2)
  assert_equal(S.lib.slices.stretch_state(1), "prepared", "prepared on the peaks file's 96000")
  S.buffers[1].peaks_unavailable = true
  S.lib.waveforms.stale(1); tick(context)
  assert_equal(S.lib.waveforms.frames(1), nil, "no peaks read")
  assert_true(S.lib.samples.set(1, "frames", 96100), "a record 100 frames off, inside the length check")
  context.clear_engine_calls()
  lfo_step(context, 2)
  for _, call in ipairs(context.calls_named("prepareStretch")) do
    assert_true(call.args[3] == 0 or call.args[3] == 96000, "no request on the record's " .. call.args[3])
  end
  local state, cause = S.lib.slices.stretch_state(1)
  assert_equal(state .. " " .. tostring(cause), "refused peaks", "not prepared, and the row names the peaks")
  -- the peaks file read later: prepared on its frames, the cause gone
  S.buffers[1].peaks_unavailable = nil
  context.clear_engine_calls()
  S.lib.waveforms.stale(1); tick(context)
  assert_equal(S.lib.waveforms.frames(1), 96000, "the peaks read")
  lfo_step(context, 2)
  local calls = context.calls_named("prepareStretch")
  assert_equal(calls[#calls] and calls[#calls].args[3], 96000, "prepared on the peaks file's frames")
  state, cause = S.lib.slices.stretch_state(1)
  assert_equal(state .. " " .. tostring(cause), "prepared nil", "the cause gone")
end)

-- A voice moved to another prepared-eligible slot withdraws the old request
-- first, then prepares the new slot
test("a prepared voice switched to another eligible slot withdraws before it prepares the new one", function()
  local context, S = stretch_ready()
  settle_load(context, 2, context.audio_dir .. "loop.wav", 2)
  write_peaks(2, 2); tick(context)
  assert_equal(S.lib.slices.count(2), 4, "the same file's slices")
  context.clear_engine_calls()
  params:set("v1_source", S.constants.SOURCE_SYNTH + 2)
  lfo_step(context, 2)
  local calls = context.calls_named("prepareStretch")
  assert_equal(#calls, 2, "a withdrawal and a request")
  assert_equal(call_text(calls[1]), "prepareStretch(0, 0, 0, 0, 0, 0, 0)", "the old slot's request is withdrawn first")
  assert_equal(call_text(calls[2]), "prepareStretch(0, 1, 96000, 0.75, 0.02, 100, 0,24000,48000,72000)", "then slot 2's")
end)

test("a slot of 64 equal slices sends 64 markers the engine stub accepts (#1891)", function()
  local context, S = stretch_ready()
  context.clear_engine_calls()
  assert_true(S.lib.samples.set(1, "count", S.lib.slices.SLICES.max))
  S.lib.slices.make(1)
  assert_equal(S.lib.slices.count(1), S.lib.slices.SLICES.max)
  local calls = context.calls_named("prepareStretch")
  assert_equal(#calls, 1, "the new cuts prepare at once")
  local fields = 0
  for _ in (calls[1].args[7] .. ","):gmatch("[^,]*,") do fields = fields + 1 end
  assert_equal(fields, S.lib.slices.SLICES.max, "one field per slice")
end)

-- #1893: a missing slice plays nothing and sends nothing, the preparation
-- included, even when a tempo change since the last step would prepare
test("a slice past the count sends no preparation; the next real slice does (#1893)", function()
  local context, S = stretch_ready()
  params:set("clock_tempo", 160)
  context.clear_engine_calls()
  assert_equal(S.lib.slices.play(1, S.lib.slices.count(1) + 1, {owner = "midi", key = "past", velocity = 1}), false)
  assert_equal(#context.calls_named("prepareStretch"), 0, "nothing for a slice that does not exist")
  S.lib.slices.play(1, 2, {owner = "midi", key = "real", velocity = 1})
  local calls = context.calls_named("prepareStretch")
  assert_equal(#calls, 1, "a real slice prepares the new tempo before its note")
  assert_near(calls[1].args[4], 160 / 120, 1e-6)
end)

-- #1894: the engine takes 1 to 64 markers from 0 (stretchFrameMarkers) and
-- binds the whole slot's region, so a slot cut to one slice is prepared too
test("a slot with one slice is prepared for Stretch with the marker 0 (#1894)", function()
  local context, S = stretch_ready()
  context.clear_engine_calls()
  assert_true(S.lib.slices.set_markers(1, {0}, true))
  assert_equal(S.lib.slices.count(1), 1)
  assert_true(S.lib.slices.takes_notes(1), "one slice still takes notes")
  local calls = context.calls_named("prepareStretch")
  assert_equal(#calls, 1, "the edit prepares at once")
  assert_equal(call_text(calls[1]), "prepareStretch(0, 0, 96000, 0.75, 0.02, 100, 0)")
  context.clear_engine_calls()
  S.lib.slices.play(1, 1, {owner = "grid", key = "whole", velocity = 1})
  lfo_step(context, 2)
  assert_equal(#context.calls_named("prepareStretch"), 0, "its note and the steps keep the one-slice request")
end)

-- #1848: the engine's stretchScatterChanged marks a voice only for scatter
-- on pitch, position or size (destinations.bitAnd(7)): cutoff and amp move
-- no grain start, so an unlocked voice under them alone stays prepared
test("scatter on pitch, position or size withdraws Stretch; on cutoff or amp alone it prepares (#1848)", function()
  local refuses = {scatter_pitch = true, scatter_pos = true, scatter_size = true, scatter_cutoff = false, scatter_amp = false}
  for id, refused in pairs(refuses) do
    local context, S = stretch_ready()
    for _, destination in ipairs(S.lib.scatter.SCATTER.destinations) do params:set(destination.id, 0) end
    params:set(id, 1)
    params:set("scatter_depth", 10)
    params:set("scatter", 1)
    S.locked[1] = false
    lfo_step(context, 2)
    assert_true(S.lib.scatter.affects(1), id .. ": scatter moves the unlocked voice")
    local calls = context.calls_named("prepareStretch")
    assert_true(#calls > 0, id .. ": a preparation was sent")
    assert_equal(calls[#calls].args[3], refused and 0 or 96000, id .. (refused and " withdraws" or " keeps the preparation"))
  end
end)

-- #1845: the engine binds at any pan wander, so the default 50 % prepares
test("an eligible voice at the default pan wander is prepared (#1845)", function()
  local context = stretch_ready()
  assert_equal(params:get("v1_pan_wander"), 50, "pan wander stays at its default")
  local calls = context.calls_named("prepareStretch")
  assert_equal(#calls, 1)
  assert_equal(calls[1].args[3], 96000, "prepared at pan wander 50")
end)

-- #1895: an LFO on a macro moves its targets' engine values (a matrix fast
-- extra on the size) and crosses 0 twice a cycle: the macro's LFO is
-- modulation for as long as it plays, never a flip at its rate
test("an LFO on a macro that targets the grain size withdraws Stretch once while it runs (#1895)", function()
  local context, S = stretch_ready()
  assert_true(S.lib.macros.set_target(1, 1, "v1_grain_size", 0.02, 0.1), "macro 1 moves v1's size")
  params:set("macro_1", 0)
  context.clock.run_for(0.2)
  assert_true(S.lib.matrix.set_home(1, "macro_1"), "LFO 1's home is macro 1")
  params:set("strata_lfo1_shape", 1)
  params:set("strata_lfo1_rate", 10)
  params:set("strata_lfo1_depth", 100)
  context.clear_engine_calls()
  params:set("strata_lfo1", 1)
  context.clock.run_for(1)
  local clears, prepares = 0, 0
  for _, call in ipairs(context.calls_named("prepareStretch")) do
    if call.args[3] == 0 then clears = clears + 1 else prepares = prepares + 1 end
  end
  assert_true(clears <= 1, "at most one clear in a second of a 10 Hz LFO, got " .. clears)
  assert_equal(prepares, 0, "no preparation while the LFO runs")
  params:set("strata_lfo1", 0)
  lfo_step(context, 2)
  local calls = context.calls_named("prepareStretch")
  assert_equal(calls[#calls].args[3], 96000, "the LFO's end prepares again")
end)

-- #1901 (round 1): the engine binds no reader whose bufRate is not 1, so
-- the voice's own note and every note started at another buffer rate play
-- plain; a slice note already sounding keeps its rate 1 and stays bound,
-- so the request stays. The
-- state names the rate, for a stored rate and for a step's base override
test("a voice's own buffer rate off 1 keeps the request and names the rate (#1901)", function()
  for _, set in ipairs({{"the stored rate", function() params:set("v1_buf_rate", 2) end},
      {"a step lock", function(S) S.lib.engine_sync.set_base_override("v1_buf_rate", 2) end}}) do
    local context, S = stretch_ready()
    lfo_step(context, 2)
    assert_equal(S.lib.slices.stretch_state(1), "prepared", set[1] .. ": prepared at rate 1")
    context.clear_engine_calls()
    set[2](S)
    lfo_step(context, 2)
    local state, cause = S.lib.slices.stretch_state(1)
    assert_equal(state .. " " .. tostring(cause), "refused rate", set[1] .. ": the row names the rate")
    for _, call in ipairs(context.calls_named("prepareStretch")) do
      assert_true(call.args[3] ~= 0, set[1] .. ": the request is never withdrawn")
    end
  end
end)

-- #1895's second clause: a scene fade or the morph moving a macro that
-- targets a Stretch input is modulation while it moves. Scene 1 holds
-- macro 1 at 0, scene 2 at 1 (its row spans 2-10% of v1's grain size
-- range); the voice is prepared at scene 1's values, the calls cleared.
-- Returns the context, S and scene 2's grain size
local function macro_scenes()
  local context, S = stretch_ready()
  assert_true(S.lib.macros.set_target(1, 1, "v1_grain_size", 0.02, 0.1), "macro 1 moves v1's size")
  params:set("macro_1", 1)
  context.clock.run_for(0.2)
  local size = params:get("v1_grain_size")
  capture_scene(2)
  params:set("macro_1", 0)
  context.clock.run_for(0.2)
  assert_true(params:get("v1_grain_size") < size, "the macro moves the size")
  capture_scene(1)
  lfo_step(context, 2)
  assert_equal(S.lib.slices.stretch_state(1), "prepared", "prepared at scene 1's values")
  context.clear_engine_calls()
  return context, S, size
end

-- The clears and preparations among the prepareStretch calls first..last
local function stretch_counts(context, first, last)
  local calls, clears, prepares = context.calls_named("prepareStretch"), 0, 0
  for index = first or 1, last or #calls do
    if calls[index].args[3] == 0 then clears = clears + 1 else prepares = prepares + 1 end
  end
  return clears, prepares
end

-- LFO steps while moving() holds; then the calls made while it held (the
-- step that saw it end is after it): at most one clear, no preparation,
-- the row's cause mod; and, from the step it ended through two more LFO
-- steps, exactly one preparation, at the settled size
local function assert_withheld_while(context, S, moving, size, what, step)
  local steps, cause, during = 0, nil, 0
  while moving() and steps < 200 do
    during = #context.calls_named("prepareStretch")
    if step then step(steps) end
    context.clock.advance_until(S.lfo_clock)
    steps = steps + 1
    if moving() then cause = cause or select(2, S.lib.slices.stretch_state(1)) end
  end
  assert_true(not moving(), what .. " ended")
  local clears, prepares = stretch_counts(context, 1, during)
  assert_true(clears <= 1, "at most one clear while " .. what .. " moves the macro, got " .. clears)
  assert_equal(prepares, 0, "no preparation while " .. what .. " moves it")
  assert_equal(cause, "mod", what .. ": the row names the modulation meanwhile")
  lfo_step(context, 2)
  local _, after = stretch_counts(context, during + 1)
  assert_equal(after, 1, what .. ": one preparation once it has ended")
  local calls = context.calls_named("prepareStretch")
  assert_near(calls[#calls].args[5], size, 1e-6, what .. ": at the settled size")
  assert_equal(S.lib.slices.stretch_state(1), "prepared", what .. ": prepared")
end

test("a scene fade moving a macro on the grain size withholds Stretch until it ends (#1895)", function()
  local context, S, size = macro_scenes()
  recall_scene(2, 1)
  assert_withheld_while(context, S, function() return S.scene_transition_active end, size, "the fade")
end)

test("the morph moving a macro on the grain size withholds Stretch until it rests (#1895)", function()
  local context, S, size = macro_scenes()
  -- moved each LFO step for 1 s (48 steps), then left to rest
  local moves = 48
  assert_withheld_while(context, S, function() return S.morph_clock ~= nil or moves > 0 end, size, "the morph",
    function(steps)
      if moves > 0 then params:set("morph", (steps + 1) / 48); moves = moves - 1 end
    end)
end)

test("a macro on the grain size set once and left prepares again at the next settle (#1895)", function()
  local context, S = macro_scenes()
  for _, set in ipairs({{"a hand set", function() params:set("macro_1", 0.5) end},
      {"an instant recall", function() recall_scene(2, 0) end}}) do
    context.clear_engine_calls()
    set[2]()
    context.clock.run_for(0.5)
    local clears, prepares = stretch_counts(context)
    assert_equal(clears .. " " .. prepares, "0 1", set[1] .. ": one preparation, no clear")
    assert_true(params:get("v1_grain_size") > 0.02, set[1] .. ": the macro moved the size")
    assert_near(context.calls_named("prepareStretch")[1].args[5], params:get("v1_grain_size"), 1e-6,
      set[1] .. ": at the new size")
    assert_equal(S.lib.slices.stretch_state(1), "prepared", set[1] .. ": prepared")
  end
end)

-- Fix round 2 (#1895): the standing value is the macro's, whatever any
-- voice's prepare reached: macro 1 set by hand while voice 1 is frozen (no
-- prepare reaches the macros), then a fade that leaves macro 1 where it
-- stands, voice 1 unfrozen during it: it is prepared, never `mod`
test("a macro set while no voice looked and left standing through a fade does not count (#1895)", function()
  local context, S = macro_scenes()
  S.lib.freeze.toggle(1)
  lfo_step(context, 2)
  assert_equal(select(2, S.lib.slices.stretch_state(1)), "frozen", "frozen: prepare stops before the macros")
  params:set("macro_1", 0.5)
  context.clock.run_for(0.5)
  local pan = params:get("v1_pan")
  params:set("v1_pan", pan > 0 and -0.5 or 0.5)
  capture_scene(3)
  params:set("v1_pan", pan)
  recall_scene(3, 1)
  assert_true(S.scene_transition_active, "the fade runs")
  S.lib.freeze.toggle(1)
  lfo_step(context, 3)
  assert_true(S.scene_transition_active, "still fading")
  assert_equal(params:get("macro_1"), 0.5, "the fade leaves macro 1 standing")
  local state, cause = S.lib.slices.stretch_state(1)
  assert_equal(state .. " " .. tostring(cause), "prepared nil", "prepared during the fade, never mod")
end)

-- #1935: a scene fade or the morph moving a Stretch input itself, no
-- macro involved, is modulation while it moves, as #1895's macro is: each
-- input a request carries (the size, the density, the master density,
-- the scan). Scene 1 holds stretch_ready's values, scene 2 the input at
-- value; the voice is prepared at scene 1's, the calls cleared
local STRETCH_INPUTS = {{"v1_grain_size", 0.1}, {"v1_grain_density", 50}, {"master_density", 0.5},
  {"v1_buf_scan", 0.5}}
local function input_scenes(id, value)
  local context, S = stretch_ready()
  local before = params:get(id)
  params:set(id, value)
  capture_scene(2)
  params:set(id, before)
  capture_scene(1)
  lfo_step(context, 2)
  assert_equal(S.lib.slices.stretch_state(1), "prepared", id .. ": prepared at scene 1's values")
  context.clear_engine_calls()
  return context, S
end

test("a scene fade moving a Stretch input sends no prepareStretch while it moves, one after it ends (#1935)", function()
  for _, input in ipairs(STRETCH_INPUTS) do
    local context, S = input_scenes(input[1], input[2])
    local size = input[1] == "v1_grain_size" and input[2] or params:get("v1_grain_size")
    recall_scene(2, 1)
    assert_withheld_while(context, S, function() return S.scene_transition_active end, size, "the fade of " .. input[1])
    assert_near(params:get(input[1]), input[2], 1e-6, input[1] .. " landed on scene 2's")
  end
end)

test("the morph moving a Stretch input sends no prepareStretch while it moves, one once it rests (#1935)", function()
  for _, input in ipairs(STRETCH_INPUTS) do
    local context, S = input_scenes(input[1], input[2])
    local size = input[1] == "v1_grain_size" and input[2] or params:get("v1_grain_size")
    local moves = 48
    assert_withheld_while(context, S, function() return S.morph_clock ~= nil or moves > 0 end,
      size, "the morph of " .. input[1], function(steps)
        if moves > 0 then params:set("morph", (steps + 1) / 48); moves = moves - 1 end
      end)
  end
end)

test("a fade of a Stretch input cut short by an instant recall prepares once at the recalled values (#1935)", function()
  local context, S = input_scenes("v1_grain_size", 0.1)
  recall_scene(2, 1)
  lfo_step(context, 12)
  assert_true(S.scene_transition_active, "still fading")
  assert_equal(select(2, S.lib.slices.stretch_state(1)), "mod", "withheld while it moves")
  local during = #context.calls_named("prepareStretch")
  recall_scene(1, 0)
  assert_true(not S.scene_transition_active, "the instant recall ends the fade")
  lfo_step(context, 2)
  local _, prepares = stretch_counts(context, during + 1)
  assert_equal(prepares, 1, "one preparation once the fade is cut short")
  local calls = context.calls_named("prepareStretch")
  assert_near(calls[#calls].args[5], 0.02, 1e-6, "at scene 1's size")
  assert_equal(S.lib.slices.stretch_state(1), "prepared", "prepared")
  lfo_step(context, 4)
  assert_equal(#context.calls_named("prepareStretch"), #calls, "nothing more owed")
end)

test("a fade that leaves the Stretch inputs where they stand keeps the voice prepared (#1935)", function()
  local context, S = input_scenes("v1_grain_size", 0.1)
  local pan = params:get("v1_pan")
  params:set("v1_pan", pan > 0 and -0.5 or 0.5)
  capture_scene(3)
  params:set("v1_pan", pan)
  context.clear_engine_calls()
  recall_scene(3, 1)
  lfo_step(context, 12)
  assert_true(S.scene_transition_active, "still fading")
  local state, cause = S.lib.slices.stretch_state(1)
  assert_equal(state .. " " .. tostring(cause), "prepared nil", "prepared during the fade, never mod")
  assert_equal(#context.calls_named("prepareStretch"), 0, "nothing sent")
end)

-- #2129: only the fade's or the morph's own writes of an input count, the
-- stored values they set. A change of the sent value from another cause
-- during one that holds every input (a pan-only fade, a morph between
-- scenes 1 and 3) is taken as it is with neither running: a clock tempo
-- change (internal or external: the follow factor on the sent scan) or a
-- step's base override on the size prepares the voice once at the new
-- value, while it runs, with no clear and no step reading mod. (A fade's
-- landing then switches the scene's own tempo, a discrete field, back in:
-- with the internal clock that is one more preparation, at the landed
-- tempo's scan, after the fade, as an instant recall's would be)
local function one_preparation_while(context, S, moving, what, step, check, landed_scan)
  local steps, mods, during = 0, 0, 0
  while moving() and steps < 400 do
    step(steps)
    context.clock.advance_until(S.lfo_clock)
    steps = steps + 1
    if moving() then during = #context.calls_named("prepareStretch") end
    if select(2, S.lib.slices.stretch_state(1)) == "mod" then mods = mods + 1 end
  end
  assert_true(steps > 12 and not moving(), what .. ": it ran and ended")
  assert_equal(mods, 0, what .. ": steps reading mod")
  lfo_step(context, 2)
  local clears, prepares = stretch_counts(context)
  assert_equal(clears .. " " .. prepares, "0 " .. (landed_scan and 2 or 1), what .. ": no clear, the preparations")
  assert_equal(during, 1, what .. ": one preparation while it ran")
  local calls = context.calls_named("prepareStretch")
  check(calls[1], what)
  if landed_scan then assert_near(calls[2].args[4], landed_scan, 1e-6, what .. ": the landing's tempo") end
  assert_equal(S.lib.slices.stretch_state(1), "prepared", what .. ": prepared")
end

test("a tempo change or a step's size override during a fade or the morph that holds the Stretch inputs prepares once at once (#2129)", function()
  local function at_scan(scan)
    return function(call, what) assert_near(call.args[4], scan, 1e-6, what .. ": at the new scan") end
  end
  local function internal_tempo() params:set("clock_tempo", 100) end
  local cases = {
    {"the internal tempo, a fade", internal_tempo, at_scan(100 / 120), landed_scan = 90 / 120},
    {"an external tempo, a fade", function() clock.tempo = 100 end, at_scan(100 / 120), external = true},
    {"a size override, a fade", function(S) S.lib.engine_sync.set_base_override("v1_grain_size", 0.05) end,
      function(call, what) assert_near(call.args[5], 0.05, 1e-6, what .. ": at the overridden size") end},
    {"the internal tempo, the morph", internal_tempo, at_scan(100 / 120), morph = true},
  }
  for _, case in ipairs(cases) do
    local what, change, check, external, morph = case[1], case[2], case[3], case.external, case.morph
    local context, S = input_scenes("v1_grain_size", 0.1)
    local pan = params:get("v1_pan")
    params:set("v1_pan", pan > 0 and -0.5 or 0.5)
    capture_scene(3)
    params:set("v1_pan", pan)
    if external then
      params:set("clock_source", 2)  -- midi: the clock's tempo is the external one
      clock.tempo = 90
    end
    if morph then
      params:set("morph_a", 1)
      params:set("morph_b", 3)
      params:set("morph", 0)
      context.clock.run_for(0.5)
    end
    lfo_step(context, 4)
    assert_equal(S.lib.slices.stretch_state(1), "prepared", what .. ": prepared before")
    context.clear_engine_calls()
    local moves = 48
    if not morph then recall_scene(3, 2) end
    one_preparation_while(context, S, function()
      if morph then return S.morph_clock ~= nil or moves > 0 end
      return S.scene_transition_active
    end, what, function(steps)
      if morph and moves > 0 then params:set("morph", (49 - moves) / 48); moves = moves - 1 end
      if steps == 6 then change(S) end
    end, check, case.landed_scan)
  end
end)

-- #2129's follow-up: the other way round, a base override held through a
-- fade or the morph that moves the input's stored value keeps the value
-- as sent still (a fade never clears an override: only a hand edit's
-- touch does), so nothing changes for the engine: the voice stays
-- prepared, with no send and no step reading mod
test("a base override held through a fade or the morph moving the input's stored value keeps Stretch prepared (#2129)", function()
  for _, case in ipairs({{"v1_grain_size", 0.1, 0.05}, {"v1_buf_scan", 0.5, 1}, {"v1_grain_size", 0.1, 0.05, true}}) do
    local id, value, held, morph = case[1], case[2], case[3], case[4]
    local what = id .. (morph and ", the morph" or ", a fade")
    local context, S = input_scenes(id, value)
    S.lib.engine_sync.set_base_override(id, held)
    if morph then
      params:set("morph_a", 1)
      params:set("morph_b", 2)
      params:set("morph", 0)
      context.clock.run_for(0.5)
    end
    lfo_step(context, 4)
    assert_equal(S.lib.slices.stretch_state(1), "prepared", what .. ": prepared under the override")
    context.clear_engine_calls()
    local moves, steps, mods = 48, 0, 0
    local function moving() return S.scene_transition_active or (morph and (S.morph_clock ~= nil or moves > 0)) end
    if not morph then recall_scene(2, 1) end
    while moving() and steps < 400 do
      if morph and moves > 0 then params:set("morph", (49 - moves) / 48); moves = moves - 1 end
      context.clock.advance_until(S.lfo_clock)
      steps = steps + 1
      if select(2, S.lib.slices.stretch_state(1)) == "mod" then mods = mods + 1 end
    end
    lfo_step(context, 2)
    assert_true(steps > 12 and not moving(), what .. ": it ran and ended")
    assert_near(params:get(id), value, 1e-6, what .. ": the stored value moved to scene 2's")
    assert_equal(mods, 0, what .. ": steps reading mod")
    assert_equal(#context.calls_named("prepareStretch"), 0, what .. ": nothing sent")
    assert_equal(S.lib.slices.stretch_state(1), "prepared", what .. ": prepared")
  end
end)

-- #1935: a hand turn of a Stretch input during a fade cannot be told
-- from the fade's moves. While the fade moves that input, the turn waits
-- with the fade's moves until its end; while the fade holds it (the same
-- value at both ends), the fade's next step writes it back: one clear,
-- one preparation at the held value, then prepared to the end. The morph
-- never writes an input it holds: a turn waits until it rests
test("a hand turn of a Stretch input during a fade or the morph waits for their end, or is written back by a fade that holds it (#1935)", function()
  local context, S = input_scenes("v1_grain_size", 0.1)
  recall_scene(2, 1)
  local turned = false
  assert_withheld_while(context, S, function() return S.scene_transition_active end, 0.1, "the fade moving the size",
    function(steps)
      if steps == 12 and not turned then params:set("v1_grain_size", 0.06); turned = true end
    end)
  context, S = input_scenes("v1_grain_size", 0.1)
  local pan = params:get("v1_pan")
  params:set("v1_pan", pan > 0 and -0.5 or 0.5)
  capture_scene(3)
  params:set("v1_pan", pan)
  context.clear_engine_calls()
  recall_scene(3, 1)
  lfo_step(context, 6)
  params:set("v1_grain_size", 0.06)
  lfo_step(context, 12)
  assert_true(S.scene_transition_active, "still fading")
  assert_near(params:get("v1_grain_size"), 0.02, 1e-6, "the held fade wrote the size back")
  local clears, prepares = stretch_counts(context)
  assert_equal(clears .. " " .. prepares, "1 1", "one clear, one preparation")
  assert_near(context.calls_named("prepareStretch")[2].args[5], 0.02, 1e-6, "prepared at the held size")
  local state, cause = S.lib.slices.stretch_state(1)
  assert_equal(state .. " " .. tostring(cause), "prepared nil", "prepared through the rest of the fade")
  -- the morph between scenes 1 and 3 holds the size and never writes it:
  -- the turn waits until the morph rests, then prepares at the turned size
  context.clock.run_for(2)
  assert_true(not S.scene_transition_active, "the fade ended")
  params:set("morph_b", 3)
  context.clock.run_for(0.5)
  context.clear_engine_calls()
  local moves = 48
  assert_withheld_while(context, S, function() return S.morph_clock ~= nil or moves > 0 end, 0.04,
    "the morph holding the size", function(steps)
      if moves > 0 then params:set("morph", (steps + 1) / 48); moves = moves - 1 end
      if steps == 12 then params:set("v1_grain_size", 0.04) end
    end)
end)

-- The standing inputs are looked at every LFO step, whatever a voice's
-- prepare reached: the size set by hand while voice 1 is frozen (prepare
-- stops before the inputs), then a fade that leaves it standing, voice 1
-- unfrozen during it: prepared, never `mod`
test("a Stretch input set while the voice's prepare stopped early and left standing through a fade does not count (#1935)", function()
  local context, S = input_scenes("v1_grain_size", 0.1)
  S.lib.freeze.toggle(1)
  lfo_step(context, 2)
  assert_equal(select(2, S.lib.slices.stretch_state(1)), "frozen", "frozen: prepare stops before the inputs")
  params:set("v1_grain_size", 0.05)
  context.clock.run_for(0.5)
  local pan = params:get("v1_pan")
  params:set("v1_pan", pan > 0 and -0.5 or 0.5)
  capture_scene(3)
  params:set("v1_pan", pan)
  recall_scene(3, 1)
  assert_true(S.scene_transition_active, "the fade runs")
  S.lib.freeze.toggle(1)
  lfo_step(context, 3)
  assert_true(S.scene_transition_active, "still fading")
  assert_near(params:get("v1_grain_size"), 0.05, 1e-6, "the fade leaves the size standing")
  local state, cause = S.lib.slices.stretch_state(1)
  assert_equal(state .. " " .. tostring(cause), "prepared nil", "prepared during the fade, never mod")
end)

-- #2070: the standing values are looked at as a fade or the morph begins,
-- before its first write, so a hand set less than one LFO step before it
-- stands: a fade (or a morph between two scenes) that holds the value
-- there keeps the voice prepared on every step, never `mod`: no clear, one
-- preparation at the value set. Each case sets the value by hand (a
-- macro's apply run at once, as its clock would before the LFO's), then,
-- with no clock between, starts the fade or the morph's move. (A macro
-- whose apply has not run when a fade begins never reaches its targets:
-- the fade moves them from where they stand, which is #1935's modulation)
local function never_mod_while(context, S, moving, what, step)
  local steps, mods = 0, 0
  while moving() and steps < 200 do
    if step then step(steps) end
    context.clock.advance_until(S.lfo_clock)
    steps = steps + 1
    if select(2, S.lib.slices.stretch_state(1)) == "mod" then mods = mods + 1 end
  end
  assert_true(steps > 2, what .. ": it ran")
  assert_equal(mods, 0, what .. ": steps reading mod")
  local clears, prepares = stretch_counts(context)
  assert_equal(clears .. " " .. prepares, "0 1", what .. ": no clear, one preparation")
  local calls = context.calls_named("prepareStretch")
  assert_near(calls[1].args[5], params:get("v1_grain_size"), 1e-6, what .. ": at the size set")
  assert_equal(S.lib.slices.stretch_state(1), "prepared", what .. ": prepared")
end

local function set_by_hand(S, id, value)
  params:set(id, value)
  if id == "macro_1" then S.lib.macros.apply(1) end
end

test("a macro or a Stretch input set by hand just before a fade or the morph that holds it there keeps the voice prepared (#2070)", function()
  for _, case in ipairs({{"macro_1", 0.5, 0}, {"v1_grain_size", 0.05, nil}}) do
    local id, value, before = case[1], case[2], case[3]
    -- a fade that holds the value (scene 3 at it, its pan apart)
    local context, S = macro_scenes()
    before = before or params:get(id)
    params:set(id, value)
    context.clock.run_for(0.5)
    local pan = params:get("v1_pan")
    params:set("v1_pan", pan > 0 and -0.5 or 0.5)
    capture_scene(3)
    params:set("v1_pan", pan)
    params:set(id, before)
    context.clock.run_for(0.5)
    lfo_step(context, 2)
    assert_equal(S.lib.slices.stretch_state(1), "prepared", id .. ": prepared before")
    context.clear_engine_calls()
    set_by_hand(S, id, value)
    recall_scene(3, 1)
    never_mod_while(context, S, function() return S.scene_transition_active end, id .. ", the fade")
    -- the morph between scenes 3 and 4, both holding the value
    params:set("v1_pan", 0)
    capture_scene(4)
    params:set("morph_a", 3)
    params:set("morph_b", 4)
    params:set("morph", 0)
    context.clock.run_for(0.5)
    params:set(id, before)
    context.clock.run_for(0.5)
    lfo_step(context, 2)
    assert_equal(S.lib.slices.stretch_state(1), "prepared", id .. ": prepared before the morph")
    context.clear_engine_calls()
    set_by_hand(S, id, value)
    local moves = 24
    params:set("morph", 1 / 24)
    moves = moves - 1
    never_mod_while(context, S, function() return S.morph_clock ~= nil or moves > 0 end, id .. ", the morph",
      function()
        if moves > 0 then params:set("morph", (25 - moves) / 24); moves = moves - 1 end
      end)
  end
end)

-- Lua is stricter than the engine here, and on purpose: a playing
-- modulation of the scan, the window or the density withholds sliced
-- Stretch at any depth, though the engine binds at any bufScan above 0 and
-- reads the window and density only when it binds, so a moving value never
-- resends the request every step (docs/notes/lua/slices.md, #1901's
-- conditions). Each LFO below keeps its input where the engine binds.
local function withheld_while_playing(context, S, aim, n)
  context.clear_engine_calls()
  aim(S)
  params:set("strata_lfo" .. n .. "_depth", 1)
  params:set("strata_lfo" .. n, 1)
  lfo_step(context, 3)
  local calls = context.calls_named("prepareStretch")
  assert_true(#calls > 0, "something was sent")
  assert_equal(calls[1].args[3], 0, "the LFO's start withdraws")
  for index = 2, #calls do assert_equal(calls[index].args[3], 0, "no preparation while it plays") end
  local state, cause = S.lib.slices.stretch_state(1)
  assert_equal(state .. " " .. tostring(cause), "refused mod", "VOICE names the modulation")
end

test("an LFO on the scan withholds sliced Stretch while it plays, though the engine would bind", function()
  local context, S = stretch_ready()
  withheld_while_playing(context, S, function() assert_true(S.lib.matrix.set_home(1, "v1_buf_scan")) end, 1)
end)

test("an LFO on the grain or master density withholds sliced Stretch while it plays, though the engine would bind",
  function()
  for _, id in ipairs({"v1_grain_density", "master_density"}) do
    local context, S = stretch_ready()
    withheld_while_playing(context, S, function() assert_true(S.lib.matrix.set_home(2, id), id) end, 2)
  end
end)

test("an LFO on a macro that moves the window shape inside the Hann withholds sliced Stretch while it plays",
  function()
  local context, S = stretch_ready()
  withheld_while_playing(context, S, function()
    -- 0.5-0.57 rounds to the bank's Hann (STRETCH.hann_shape) everywhere
    assert_true(S.lib.macros.set_target(1, 1, "v1_grain_shape", 0.5, 0.57), "macro 1 moves v1's shape")
    params:set("macro_1", 0)
    context.clock.run_for(0.2)
    assert_true(S.lib.matrix.set_home(3, "macro_1"))
  end, 3)
end)

test("new file tempo and markers warm before the next clock tick", function()
  local context, S = stretch_ready()
  S.lib.samples.set(1, "tempo", nil)
  lfo_step(context)
  context.clear_engine_calls()
  S.lib.samples.set(1, "tempo", 120)
  assert_true(S.lib.slices.set_markers(1, {0, 12000.0, 24000.0}, true))
  local calls = context.calls_named("prepareStretch")
  assert_equal(#calls, 1, "file tempo followed by the marker commit prewarms immediately")
  assert_equal(calls[1].args[7], "0,12000,24000", "whole float frames travel as decimal integers")
  assert_near(calls[1].args[4], 0.75, 1e-6)
  assert_true(S.lib.slices.set_markers(1, {0, 12000, 24000}, true))
  assert_equal(#context.calls_named("prepareStretch"), 1, "equivalent markers do not restart preparation")
end)

test("original-tempo Stretch can warm a stopped voice ahead of its first tempo change", function()
  local context, S = sliced(2, 4, 2)
  toggle_voice(1)
  S.locked[1] = true
  params:set("clock_tempo", 120)
  params:set("v1_scan_mode", 3)
  params:set("v1_grain_spread", 0)
  params:set("v1_buf_scan", 1)
  params:set("v1_follow", 2)
  assert_equal(#context.calls_named("prepareStretch"), 0, "a file without a tempo never prewarms")
  S.lib.samples.set(1, "tempo", 120)
  lfo_step(context)
  local function requests() return context.calls_named("prepareStretch") end
  assert_equal(#requests(), 1)
  assert_equal(requests()[1].args[3], 96000)
  assert_equal(requests()[1].args[4], 1, "an analysis hint at unity")
  assert_equal(S.lib.scan.rate(1), 1)
  assert_equal(engine_param_value("v1_buf_scan"), 1)
  lfo_step(context, 3)
  assert_equal(#requests(), 1, "steady source tempo is deduplicated")
  params:set("clock_tempo", 90)
  S.lib.slices.play(1, 3, {owner = "midi", key = "surprise", velocity = 1})
  assert_equal(requests()[2].args[4], 0.75, "the first hit observes the new ratio")
  assert_equal(requests()[2].args[7], requests()[1].args[7], "same source markers")
  S.lib.positions.hold_scan(1, true)
  lfo_step(context)
  assert_equal(requests()[#requests()].args[3], 0, "a held scan withdraws preparation")
  S.lib.positions.hold_scan(1, false)
  lfo_step(context)
  assert_equal(requests()[#requests()].args[4], 0.75, "release prepares the current scan again")
  assert_equal(S.lib.scan.rate(1), 1, "Stretch keeps its read rate")
  params:set("clock_tempo", 120)
  params:set("v1_buf_scan", 2)
  lfo_step(context)
  assert_equal(requests()[#requests()].args[3], 0, "manual scan at file tempo retains original placement")
  params:set("clock_tempo", 60)
  lfo_step(context)
  assert_equal(engine_param_value("v1_buf_scan"), 1, "the manual speed exactly cancels tempo follow")
  assert_equal(requests()[#requests()].args[3], 0, "no correction for canceled scan")
  S.lib.samples.set(1, "tempo", nil)
  params:set("v1_buf_scan", 1)
  lfo_step(context)
  assert_equal(requests()[#requests()].args[3], 0, "an unknown file tempo cannot rearm the hint")
end)

-- The text of an onsets file (design §3.3); fields replaces any line's value
local function onsets_text(slot, frames, onsets, strengths, fields)
  fields = fields or {}
  local lines = {fields.magic or "strata-onsets 1", "slot " .. (fields.slot or slot), "frames " .. (fields.frames or frames),
    "rate " .. (fields.rate or 48000), "onsets " .. table.concat(onsets, " "), "strengths " .. table.concat(strengths, " ")}
  return table.concat(lines, "\n") .. "\n"
end

local function onsets_path(slot) return local_value("S").lib.scenes.scene_data_dir .. "buf" .. slot .. ".onsets" end

-- The bufferOnsets report of the slot's count-th analysis
local function onsets_value(slot, count, failed)
  return ((count * 2) + (failed and 1 or 0)) * local_value("S").constants.NUM_BUFFERS + slot - 1
end

-- The count-th analysis of the slot ends with text written as its file
local function answer(context, slot, count, text)
  write_text(onsets_path(slot), text)
  context.polls.fire("bufferOnsets", onsets_value(slot, count))
  context.clock.run_for(0.05)
end

local CANDIDATES = {onsets = {10000, 20000, 30000}, strengths = {"1.000", "0.400", "0.700"}}

-- Slot 1 (2 s) in transients mode with the three candidates read
local function transients(sensitivity)
  local context, S = sliced(2)
  S.lib.samples.set(1, "sensitivity", sensitivity or 50)
  S.lib.samples.set(1, "mode", 3)
  S.lib.slices.make(1)
  assert_equal(#context.calls_named("analyzeBuffer"), 1, "no candidates held: an analysis")
  assert_true(S.lib.slices.analyzing(1), "analyzing")
  answer(context, 1, 1, onsets_text(1, 96000, CANDIDATES.onsets, CANDIDATES.strengths))
  assert_true(not S.lib.slices.analyzing(1), "its report came")
  context.clear_engine_calls()
  return context, S
end

-------------------------------------------------------------------------------
-- Making them
-------------------------------------------------------------------------------

test("equal parts cut a slot into count slices", function()
  local _, S = sliced(2, 4)
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 24000, 48000, 72000}")
  assert_equal(S.lib.slices.count(1), 4)
  local region = S.lib.slices.region(1, 2)
  assert_near(region[1], 0.25, 1e-12, "slice 2's start"); assert_near(region[2], 0.25, 1e-12, "and length")
  assert_near(S.lib.slices.region(1, 4)[2], 0.25, 1e-12, "the last runs to the region's end")
  assert_equal(S.lib.slices.region(1, 5), nil, "no fifth slice")
  assert_equal(S.lib.slices.region(1, 0), nil)
  assert_equal(S.lib.slices.count(2), 0, "an empty slot has none")
  -- the markers are a copy
  S.lib.slices.markers(1)[2] = 1
  assert_equal(S.lib.slices.markers(1)[2], 24000, "a copy")
  assert_equal(S.lib.samples.settings(1).frames, 96000, "the record keeps the frames they were made on")
  assert_equal(S.lib.samples.settings(1).edited, false)
end)

-- The final review's M-2: slices made and then set back to off leave the
-- file's record at its defaults, so samples.data keeps no entry for it
test("a file's slices set back to off leave no entry in samples.data", function()
  local context, S = sliced(2, 8)
  context.clock.run_for(0.11)
  local path = context.data_dir .. "strata/samples.data"
  assert_equal(#context.tab.load(path).files, 1, "the slices are kept")
  assert_true(S.lib.samples.set(1, "mode", 1), "off")
  S.lib.slices.make(1)
  context.clock.run_for(0.11)
  local record = S.lib.samples.settings(1)
  assert_equal(record.markers, nil); assert_equal(record.frames, nil, "no frames"); assert_equal(record.rate, nil, "no rate")
  assert_equal(#context.tab.load(path).files, 0, "back at its defaults: no entry")
end)

test("transients take the candidates at or above the sensitivity's threshold, and frame 0", function()
  local context, S = transients(50)
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000, 30000}", "sensitivity 50")
  S.lib.samples.set(1, "sensitivity", 100); S.lib.slices.make(1)
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000, 20000, 30000}", "100: all four")
  S.lib.samples.set(1, "sensitivity", 0); S.lib.slices.make(1)
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000}", "0: the strongest")
  local held = S.lib.slices.candidates(1)
  assert_equal(list_text(held.frames), "{10000, 20000, 30000}")
  assert_near(held.strengths[2], 0.4, 1e-9)
  assert_equal(#context.calls_named("analyzeBuffer"), 0, "nothing analyzed again")
end)

test("an onsets file that does not match the slot is ignored", function()
  local context, S = sliced(2)
  S.lib.samples.set(1, "mode", 3)
  local onsets, strengths = CANDIDATES.onsets, CANDIDATES.strengths
  local cases = {
    {"another slot's number", onsets_text(1, 96000, onsets, strengths, {slot = 2})},
    {"a length 0.02 s off", onsets_text(1, 96000 + 960, onsets, strengths)},
    {"a frame past the end", onsets_text(1, 96000, {10000, 96000}, {"1.000", "0.500"})},
    {"unequal counts", onsets_text(1, 96000, onsets, {"1.000", "0.400"})},
    {"a wrong first line", onsets_text(1, 96000, onsets, strengths, {magic = "strata-peaks 1"})},
    {"frames out of order", onsets_text(1, 96000, {20000, 10000}, {"1.000", "0.500"})},
    {"a strength above 1", onsets_text(1, 96000, {10000}, {"1.500"})},
    {"a frame that is not whole", onsets_text(1, 96000, {10000.5}, {"1.000"})},
    {"garbage", "return {}"},
  }
  for index, case in ipairs(cases) do
    S.lib.slices.analyze(1)
    local printed = #context.printed
    answer(context, 1, index, case[2])
    assert_equal(S.lib.slices.candidates(1), nil, case[1] .. ": no candidates")
    assert_true(#context.printed - printed <= 1, case[1] .. ": at most one line")
    assert_equal(S.lib.slices.count(1), 0, case[1] .. ": no markers made")
  end
end)

-- #872: while a pass of the audio the slot holds now is awaited, another
-- would only run beside it (the engine runs every pass): none is sent
test("five sensitivity detents while a pass is awaited send no further analyzeBuffer", function()
  local context, S = sliced(2)
  S.lib.samples.set(1, "mode", 3)
  S.lib.slices.make(1)
  assert_equal(#context.calls_named("analyzeBuffer"), 1, "make with no candidates: one pass")
  local editor = S.lib.ui_slice_editor
  h.show_page("BUFFER")
  assert_true(editor.open(1), "the editor opens on slot 1")
  editor.pick_row("amount")
  for _ = 1, 5 do editor.turn_row("amount", 1) end
  assert_equal(S.lib.samples.settings(1).sensitivity, 55, "each detent was taken")
  assert_equal(#context.calls_named("analyzeBuffer"), 1, "no pass sent while one is awaited")
  assert_true(S.lib.slices.analyzing(1), "the first is still awaited")
  -- its report makes the markers at the sensitivity the detents left
  answer(context, 1, 1, onsets_text(1, 96000, CANDIDATES.onsets, CANDIDATES.strengths))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000, 30000}", "made at sensitivity 55")
end)

test("a new analysis is sent once the audio's generation moves", function()
  local context, S = sliced(2)
  S.lib.samples.set(1, "mode", 3)
  S.lib.slices.make(1)
  assert_equal(#context.calls_named("analyzeBuffer"), 1)
  -- new audio in the slot: the awaited pass is the old audio's
  settle_load(context, 1, context.audio_dir .. "other.wav", 2)
  S.lib.samples.set(1, "mode", 3); S.lib.slices.make(1)
  assert_equal(#context.calls_named("analyzeBuffer"), 2, "a pass for the new audio")
  -- the old pass's report changes nothing; the new one's makes the markers
  answer(context, 1, 1, onsets_text(1, 96000, {40000}, {"1.000"}))
  assert_equal(S.lib.slices.candidates(1), nil, "the old audio's pass is not read")
  assert_true(S.lib.slices.analyzing(1), "the new one is still awaited")
  answer(context, 1, 2, onsets_text(1, 96000, CANDIDATES.onsets, CANDIDATES.strengths))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000, 30000}", "made from the new audio's pass")
end)

-- #872: a pass whose report is lost stops blocking after a named timeout;
-- a detent then sends again, and the lost pass's report, should it come,
-- is refused by its count
test("an awaited pass stops blocking after its timeout: a detent sends again", function()
  local context, S = sliced(2)
  local timeout = S.lib.slices.SLICES.analysis_timeout_seconds
  assert_equal(timeout, 30, "the timeout is a named setting")
  S.lib.samples.set(1, "mode", 3)
  S.lib.slices.make(1)
  assert_equal(#context.calls_named("analyzeBuffer"), 1)
  context.clock.run_for(timeout - 0.5)
  S.lib.samples.set(1, "sensitivity", 60); S.lib.slices.make(1)
  assert_equal(#context.calls_named("analyzeBuffer"), 1, "inside the timeout: nothing sent")
  context.clock.run_for(0.6)
  assert_true(S.lib.slices.analyzing(1), "still awaited")
  S.lib.samples.set(1, "sensitivity", 70); S.lib.slices.make(1)
  assert_equal(#context.calls_named("analyzeBuffer"), 2, "past the timeout a detent sends again")
  S.lib.samples.set(1, "sensitivity", 80); S.lib.slices.make(1)
  assert_equal(#context.calls_named("analyzeBuffer"), 2, "and the new pass blocks in its turn")
  -- the lost pass's report comes after all: refused by its count
  answer(context, 1, 1, onsets_text(1, 96000, {40000}, {"1.000"}))
  assert_equal(S.lib.slices.candidates(1), nil, "the older pass is not read")
  assert_true(S.lib.slices.analyzing(1), "the new one is still awaited")
  answer(context, 1, 2, onsets_text(1, 96000, CANDIDATES.onsets, CANDIDATES.strengths))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000, 20000, 30000}", "made from the new pass, at 80")
end)

test("only the newest analysis of a slot is read, and never in the poll's callback", function()
  local context, S = sliced(2)
  S.lib.samples.set(1, "mode", 3)
  -- (#872: a second pass is sent only once the slot's audio changed)
  S.lib.slices.analyze(1)
  settle_load(context, 1, context.audio_dir .. "other.wav", 2)
  S.lib.samples.set(1, "mode", 3)
  S.lib.slices.analyze(1)
  assert_equal(#context.calls_named("analyzeBuffer"), 2)
  assert_equal(context.calls_named("analyzeBuffer")[1].args[1], 0, "engine slot 0")
  -- the first analysis's report: not the newest, so nothing is read
  answer(context, 1, 1, onsets_text(1, 96000, CANDIDATES.onsets, CANDIDATES.strengths))
  assert_equal(S.lib.slices.candidates(1), nil, "an older analysis's report changes nothing")
  assert_true(S.lib.slices.analyzing(1), "the newest is still awaited")
  -- the newest: the file is read by a clock, after the callback
  local opened = 0
  local real_open = io.open
  io.open = function(path, ...)
    if tostring(path):find("buf1.onsets", 1, true) then opened = opened + 1 end
    return real_open(path, ...)
  end
  context.polls.fire("bufferOnsets", onsets_value(1, 2))
  local in_callback = opened
  context.clock.run_for(0.05)
  io.open = real_open
  assert_equal(in_callback, 0, "nothing read in the poll's callback")
  assert_equal(opened, 1, "read once, by the clock")
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000, 30000}", "made from the newest")
  -- a failed report of a later analysis reads nothing and makes nothing
  S.lib.slices.analyze(1)
  context.polls.fire("bufferOnsets", onsets_value(1, 3, true))
  context.clock.run_for(0.05)
  assert_true(not S.lib.slices.analyzing(1), "failed: no longer analyzing")
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000, 30000}", "the markers stay")
end)

test("turning the sensitivity with candidates held analyzes nothing", function()
  local context, S = transients(50)
  for _, sensitivity in ipairs({20, 80, 100}) do
    S.lib.samples.set(1, "sensitivity", sensitivity); S.lib.slices.make(1)
  end
  assert_equal(#context.calls_named("analyzeBuffer"), 0, "no analysis")
  -- a bind drops them: the next make analyzes
  settle_load(context, 1, context.audio_dir .. "other.wav", 2)
  assert_equal(S.lib.slices.candidates(1), nil, "dropped at the bind")
  S.lib.samples.set(1, "mode", 3); S.lib.slices.make(1)
  assert_equal(#context.calls_named("analyzeBuffer"), 1, "analyzed for the new audio")
end)

test("new candidates never replace hand-edited markers", function()
  local context, S = transients(50)
  assert_true(S.lib.slices.add_marker(1, 50000), "added")
  assert_equal(S.lib.samples.settings(1).edited, true, "a hand edit")
  S.lib.slices.analyze(1)
  answer(context, 1, 2, onsets_text(1, 96000, {40000}, {"1.000"}))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000, 30000, 50000}", "the edits stay")
  assert_equal(list_text(S.lib.slices.candidates(1).frames), "{40000}", "the new candidates are held")
  -- make drops the edits (and clears the mark)
  S.lib.slices.make(1)
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 40000}")
  assert_equal(S.lib.samples.settings(1).edited, false)
end)

test("a take's end on a transients slot analyzes again; a load does not", function()
  local context, S = transients(50)
  -- an overdub's end: the slot's audio changed in place
  params:set("record_feedback", 50)
  record_buffer(1)
  local number = S.buffers[1].records_sent
  local function record_state(state) return ((number * 4) + state) * 8 end
  context.polls.fire("recordState", -(record_state(1)))
  context.polls.fire("recordState", -(record_state(2)))
  params:set("record_feedback", 0)
  assert_equal(S.lib.slices.candidates(1), nil, "the old audio's candidates dropped")
  assert_equal(S.lib.samples.settings(1).mode, 3, "the take keeps the file's transients")
  lfo_step(context, 2)
  assert_equal(#context.calls_named("analyzeBuffer"), 1, "analyzed again")
  -- a load of a file whose settings are transients analyzes nothing
  context.clear_engine_calls()
  settle_load(context, 2, context.audio_dir .. "loop.wav", 2)
  assert_equal(S.lib.samples.settings(2).mode, 3, "the file's settings")
  lfo_step(context, 2)
  assert_equal(#context.calls_named("analyzeBuffer"), 0, "a load never analyzes")
  assert_equal(S.lib.slices.count(2), 3, "its stored markers play without it")
end)

test("markers stay sorted, 10 ms apart and at most 64, and the first cannot be deleted", function()
  local _, S = sliced(2)
  local many = {30000, 10000, 10100, 0, 10479, 10480}
  S.lib.slices.set_markers(1, many, true)
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000, 10480, 30000}",
    "sorted, none within 480 frames (10 ms) of the one before")
  assert_equal(S.lib.samples.settings(1).edited, true)
  S.lib.slices.set_markers(1, {5000, 96000, 200000}, false)
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 5000}", "the 0 added, none past the frames")
  local list = {}
  for k = 1, 70 do list[k] = (k - 1) * 1000 end
  S.lib.slices.set_markers(1, list, false)
  assert_equal(S.lib.slices.count(1), 64, "at most 64")
  assert_equal(S.lib.slices.add_marker(1, 90000), false, "an add at 64")
  assert_equal(S.lib.slices.markers(1)[64], 63000, "the last cut stays")
  assert_equal(S.lib.samples.settings(1).edited, false, "refusal leaves generated cuts unedited")
  assert_equal(S.lib.slices.delete_marker(1, 1), false, "never the first")
  assert_true(S.lib.slices.delete_marker(1, 64), "the last")
  assert_equal(S.lib.slices.count(1), 63)
  assert_true(S.lib.slices.add_marker(1, 90000), "room again")
  S.lib.slices.set_markers(1, {0, 10000, 20000}, false)
  assert_true(S.lib.slices.nudge_marker(1, 2, 48))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10048, 20000}")
  assert_equal(S.lib.samples.settings(1).edited, true, "a nudge is a hand edit")
  S.lib.slices.nudge_marker(1, 2, 20000)
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 19520, 20000}", "it stops 10 ms before the next")
  assert_equal(S.lib.slices.nudge_marker(1, 1, 100), false, "the first stays at 0")
  assert_equal(S.lib.slices.SLICES.max, 64); assert_equal(S.lib.slices.SLICES.first_note, 36)
end)

-- A refused add can fall before a cut (displacing it in the sorted list),
-- or on a shorter load that only plays the first two of the four saved cuts.
for _, seconds in ipairs({2, 1}) do
  test("a refused insertion keeps every saved cut with " .. seconds .. " s loaded", function()
    local context, S = sliced(2, 4)
    local path = context.audio_dir .. "loop.wav"
    local side_file = context.data_dir .. "strata/samples.data"
    local function reload(length)
      settle_load(context, 1, path, length)
      write_peaks(1, length)
      tick(context)
    end
    if seconds == 1 then reload(1) end
    context.clock.run_for(0.12)
    local before = context.tab.load(side_file).files[1].settings
    local original = "{0, 24000, 48000, 72000}"
    assert_equal(list_text(before.markers), original)
    assert_equal(before.edited, false)
    assert_equal(S.lib.slices.count(1), seconds * 2)
    assert_equal(S.lib.slices.add_marker(1, 23904), false)
    context.clock.run_for(0.12)
    local after = context.tab.load(side_file).files[1].settings
    assert_equal(list_text(after.markers), original, "saved cut positions")
    assert_equal(after.edited, false, "saved edits flag")
    assert_equal(after.frames, 96000, "the length the cuts were made on")
    if seconds == 1 then reload(2) end
    assert_equal(S.lib.slices.count(1), 4, "all four slices play at full length")
    assert_equal(S.lib.slices.region(1, 2)[1], 0.25)
  end)
end

-- Exercise the editor and physical controls against the actual marker store.
for _, control in ipairs({"E3", "arc"}) do
  test(control .. " keeps nudging the selected cut after hitting its neighbor", function()
    local context, S = sliced(2, 4)
    h.show_page("BUFFER")
    context.arc.plug(1)
    assert_true(S.lib.ui_slice_editor.open(1))
    enc(2, 1)
    local function turn(delta)
      if control == "E3" then enc(3, delta) else context.arc.turn(1, 2, delta) end
    end
    turn(600)
    assert_equal(S.lib.slices.markers(1)[2], 47520)
    turn(-1)
    assert_equal(list_text(S.lib.slices.markers(1)), "{0, 47472, 48000, 72000}")
    assert_equal(S.lib.ui_slice_editor.state().marker, 2)
  end)
end

test("the editor and arc select only playable cuts after a shorter load", function()
  local context, S = sliced(2, 4)
  local editor, path = S.lib.ui_slice_editor, context.audio_dir .. "loop.wav"
  h.show_page("BUFFER")
  settle_load(context, 1, path, 1)
  write_peaks(1, 1); tick(context)
  assert_true(editor.open(1))
  enc(2, 10)
  assert_equal(editor.state().marker, 2)
  assert_equal(editor.ring_fractions().position, 0.5)
  local starts = editor.starts(1)
  assert_equal(#starts, 2); assert_equal(starts[1], 0); assert_equal(starts[2], 0.5)
  enc(3, 1)
  assert_true(S.lib.slices.add_marker(1, 12000))
  assert_true(S.lib.slices.delete_marker(1, 2))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 24048, 48000, 72000}", "hidden cuts survive hand edits")
  settle_load(context, 1, path, 2)
  write_peaks(1, 2); tick(context)
  assert_true(editor.open(1))
  enc(2, 10)
  assert_equal(editor.state().marker, 4)
  assert_equal(editor.ring_fractions().position, 0.75)
end)

test("a hand or generated cut leaves at least ten milliseconds at the end", function()
  local context, S = sliced(2, 2)
  assert_equal(S.lib.slices.add_marker(1, 95521), false)
  assert_true(S.lib.slices.add_marker(1, 95520))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 48000, 95520}")
  S.lib.samples.set(1, "mode", 3)
  S.lib.slices.make(1)
  answer(context, 1, 1, onsets_text(1, 96000, {95521}, {"1.0"}))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0}")
  S.lib.slices.analyze(1)
  answer(context, 1, 2, onsets_text(1, 96000, {95520}, {"1.0"}))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 95520}")
end)

-- #1290: a cut stored 2 ms from the end (3.9.0 data, or made on a longer
-- load) is the player's and still plays; it never blocks another edit
local function stored_end_cut()
  local context, S = sliced(2)
  assert_true(S.lib.samples.set(1, "mode", 2))
  S.lib.samples.set(1, "markers", {0, 48000, 95900})
  S.lib.samples.set(1, "frames", 96000); S.lib.samples.set(1, "rate", 48000)
  assert_equal(S.lib.slices.count(1), 3, "all three cuts play")
  return context, S
end

for _, case in ipairs({
  {"an add mid-file", function(slices) return slices.add_marker(1, 24000) end, "{0, 24000, 48000, 95900}"},
  {"deleting the middle cut", function(slices) return slices.delete_marker(1, 2) end, "{0, 95900}"},
  {"nudging the middle cut", function(slices) return slices.nudge_marker(1, 2, 100) end, "{0, 48100, 95900}"},
}) do
  test("a cut stored within 10 ms of the end survives " .. case[1] .. " (#1290)", function()
    local _, S = stored_end_cut()
    assert_true(case[2](S.lib.slices), case[1] .. " succeeds")
    assert_equal(list_text(S.lib.slices.markers(1)), case[3], "the stored end cut stays")
    local last = S.lib.slices.count(1)
    assert_equal(S.lib.slices.playable_markers(1)[last], 95900, "and still plays")
    assert_equal(S.lib.slices.region(1, last)[1], 95900 / 96000, "as the last slice")
    assert_equal(S.lib.samples.settings(1).edited, true, "a hand edit")
  end)
end

test("a cut stored within 10 ms of the end can itself be deleted; a new one there is refused (#1290)", function()
  local _, S = stored_end_cut()
  assert_true(S.lib.slices.delete_marker(1, 3), "deleting the stored end cut")
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 48000}")
  assert_equal(S.lib.slices.add_marker(1, 95900), false, "a new cut 2 ms from the end")
  assert_equal(S.lib.slices.add_marker(1, 95521), false, "a new cut 479 frames from the end")
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 48000}", "nothing added")
  _, S = stored_end_cut()
  assert_equal(S.lib.slices.add_marker(1, 95500), false, "a new cut within 10 ms of the stored end cut")
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 48000, 95900}", "the stored cuts stay")
end)

test("a cut stored within 10 ms of the end leaves it only by its own nudge toward the start, for good (#1290)", function()
  local _, S = stored_end_cut()
  assert_true(S.lib.slices.nudge_marker(1, 3, -48), "a nudge of the stored end cut toward the start")
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 48000, 95520}", "it lands 10 ms from the end")
  assert_equal(S.lib.slices.nudge_marker(1, 3, 48), false, "and cannot go back into the last 10 ms")
  assert_true(S.lib.slices.add_marker(1, 24000), "another cut's edit")
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 24000, 48000, 95520}", "keeps it where it is")
end)

-- #1312: a nudge moves a cut its own way or not at all
test("a nudge toward the end of a cut stored 2 ms from the end is refused as too close (#1312)", function()
  local context, S = stored_end_cut()
  local refused = S.lib.slices.nudge_marker(1, 3, 48)
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 48000, 95900}", "the cut stays where it is")
  assert_equal(refused, false, "no room toward the end")
  h.show_page("BUFFER")
  assert_true(S.lib.ui_slice_editor.open(1))
  enc(2, 2)
  enc(3, 1); redraw()
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 48000, 95900}", "E3 to the right moves nothing")
  assert_equal(h.hint_text(context), "too close", "the editor says why")
end)

test("a nudge toward the start of a cut stored 2 ms from the end lands at most 10 ms from the end (#1312)", function()
  local _, S = stored_end_cut()
  assert_true(S.lib.slices.nudge_marker(1, 3, -100))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 48000, 95520}", "the earlier of 95800 and 95520")
  _, S = stored_end_cut()
  assert_true(S.lib.slices.nudge_marker(1, 3, -1000))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 48000, 94900}", "the nudged place, when earlier")
end)

test("a nudge into a neighbor's 10 ms is refused, never turned around (#1312)", function()
  local _, S = sliced(2)
  S.lib.slices.set_markers(1, {0, 10000, 20000}, false)
  assert_true(S.lib.slices.nudge_marker(1, 2, 20000))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 19520, 20000}", "it stops 10 ms before the next")
  assert_equal(S.lib.slices.nudge_marker(1, 2, 48), false, "at the limit: refused")
  S.lib.slices.set_markers(1, {0, 480, 20000}, false)
  assert_equal(S.lib.slices.nudge_marker(1, 2, -48), false, "at the limit after the one before: refused")
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 480, 20000}", "nothing moved")
end)

-- #1313: Strata's own set_markers never stores two cuts within 10 ms, but
-- samples.data's reader checks only their order (S.lib.samples'
-- valid_markers, 3.9.0's too), so a file written elsewhere, or a file
-- replaced at its path by one at a higher rate (the same frames, a wider
-- gap), holds them. Like #1290's, they stand through edits of other cuts
local function stored_close_cuts()
  local context, S = sliced(2)
  assert_true(S.lib.samples.set(1, "mode", 2))
  assert_true(S.lib.samples.set(1, "markers", {0, 24000, 24096, 72000}), "the store takes cuts 2 ms apart")
  S.lib.samples.set(1, "frames", 96000); S.lib.samples.set(1, "rate", 48000)
  assert_equal(S.lib.slices.count(1), 4, "all four cuts play")
  return context, S
end

for _, case in ipairs({
  {"an add elsewhere", function(slices) return slices.add_marker(1, 48000) end, "{0, 24000, 24096, 48000, 72000}"},
  {"deleting another cut", function(slices) return slices.delete_marker(1, 4) end, "{0, 24000, 24096}"},
  {"nudging another cut", function(slices) return slices.nudge_marker(1, 4, 100) end, "{0, 24000, 24096, 72100}"},
}) do
  test("stored cuts 2 ms apart survive " .. case[1] .. " (#1313)", function()
    local _, S = stored_close_cuts()
    assert_true(case[2](S.lib.slices), case[1] .. " succeeds")
    assert_equal(list_text(S.lib.slices.markers(1)), case[3], "the close cuts stay")
    local playable = S.lib.slices.playable_markers(1)
    assert_equal(playable[2], 24000); assert_equal(playable[3], 24096, "and both still play")
  end)
end

test("a new cut within 10 ms of stored close cuts is refused, and either of them can be deleted (#1313)", function()
  local _, S = stored_close_cuts()
  assert_equal(S.lib.slices.add_marker(1, 24400), false, "within 10 ms of 24096")
  assert_equal(S.lib.slices.add_marker(1, 24096), false, "on a stored cut")
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 24000, 24096, 72000}", "nothing added")
  assert_true(S.lib.slices.delete_marker(1, 3), "deleting the second of the two")
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 24000, 72000}")
end)

-- Each of the two moves only away from the other, to the first place clear of its 10 ms (#1312, #1313)
for _, case in ipairs({
  {3, -48, false, "{0, 24000, 24096, 72000}", "24096 toward 24000: refused"},
  {3, 48, true, "{0, 24000, 24480, 72000}", "24096 away: to 10 ms after 24000"},
  {2, -48, true, "{0, 23616, 24096, 72000}", "24000 away: to 10 ms before 24096"},
  {2, 48, false, "{0, 24000, 24096, 72000}", "24000 toward 24096: refused"},
}) do
  test("a nudge of a stored close cut: " .. case[5] .. " (#1313)", function()
    local _, S = stored_close_cuts()
    assert_equal(S.lib.slices.nudge_marker(1, case[1], case[2]), case[3], case[5])
    assert_equal(list_text(S.lib.slices.markers(1)), case[4])
  end)
end

test("selecting Equal while peaks are pending cuts the confirmed file when they arrive", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local path = context.audio_dir .. "late.wav"
  settle_load(context, 1, path, 2)
  assert_true(S.lib.ui_slice_editor.open(1))
  S.lib.ui_slice_editor.turn_row("mode", 1)
  assert_equal(S.lib.slices.count(1), 0, "metadata pending")
  write_peaks(1, 2); tick(context)
  assert_equal(S.lib.slices.count(1), 8, "equal slices after the peaks")
  assert_equal(S.lib.slices.region(1, 8)[1], 0.875)
end)

test("a deferred Equal request cannot recut a newer file or a later manual edit", function()
  local context = load_strata(); finish_startup(context)
  local S, old, new = local_value("S"), context.audio_dir .. "old.wav", context.audio_dir .. "new.wav"
  settle_load(context, 1, old, 2)
  S.lib.samples.set(1, "mode", 2)
  S.lib.slices.make(1)
  settle_load(context, 1, new, 2)
  S.lib.samples.set(1, "mode", 2)
  write_peaks(1, 2); tick(context)
  assert_equal(S.lib.slices.count(1), 0, "a replacement inherits no request")
  -- Slot 2 can edit the same file before slot 1 receives its own waveform.
  assert(os.remove(S.lib.scenes.scene_data_dir .. "buf1.peaks"))
  settle_load(context, 1, old, 2)
  S.lib.slices.make(1)
  assert_equal(S.lib.waveforms.frames(1), nil)
  settle_load(context, 2, old, 2)
  write_peaks(2, 2); tick(context)
  assert_true(S.lib.slices.add_marker(2, 10000))
  write_peaks(1, 2); S.lib.waveforms.changed(1); tick(context)
  assert_equal(S.lib.waveforms.frames(1), 96000)
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000}")
  assert_true(S.lib.samples.settings(1).edited)
end)

test("switching off cancels pending Equal cuts", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  settle_load(context, 1, context.audio_dir .. "late.wav", 2)
  assert_true(S.lib.ui_slice_editor.open(1))
  S.lib.ui_slice_editor.turn_row("mode", 1)
  S.lib.ui_slice_editor.turn_row("mode", -1)
  write_peaks(1, 2); tick(context)
  assert_equal(S.lib.slices.count(1), 0)
  assert_equal(S.lib.samples.settings(1).markers, nil)
end)

for _, back in ipairs({false, true}) do
  test("ring 3 discards partial steps after " .. (back and "a round trip" or "a change") .. " of slice mode", function()
    local context, S = sliced(2, 4)
    h.show_page("BUFFER")
    context.arc.plug(1)
    local editor = S.lib.ui_slice_editor
    assert_true(editor.open(1))
    context.arc.turn(1, 3, 15)
    editor.turn_row("mode", 1)
    if back then editor.turn_row("mode", -1) end
    local field = back and "count" or "sensitivity"
    local expected = back and 4 or 50
    context.arc.turn(1, 3, 2)
    assert_equal(S.lib.samples.settings(1)[field], expected)
    context.arc.turn(1, 3, back and 15 or 9)
    assert_equal(S.lib.samples.settings(1)[field], expected + 1)
  end)
end

-------------------------------------------------------------------------------
-- Playing them
-------------------------------------------------------------------------------

local function note(key, fields)
  local played = {owner = "midi", key = key, velocity = 0.5, park = true}
  for name, value in pairs(fields or {}) do played[name] = value end
  return played
end

test("a slice that does not exist plays nothing", function()
  local context, S = sliced(2, 12, 2)
  assert_equal(S.lib.slices.play(1, 40, note(1)), false, "slice 40 of 12")
  assert_equal(S.lib.slices.play(1, 0, note(1)), false)
  assert_equal(S.lib.slices.play(2, 1, note(1)), false, "voice 2 reads no buffer")
  assert_equal(#context.engine_calls, 0, "no engine call")
  assert_equal(S.lib.notes.held(1), 0)
  assert_true(S.lib.slices.takes_notes(1), "a buffer voice with slices and its option on")
  assert_true(not S.lib.slices.takes_notes(2), "a synth voice")
  params:set("v1_slices", 1)
  assert_true(not S.lib.slices.takes_notes(1), "off")
end)

-- #2017: a sliced voice plays its slices at its own pitch, so a held MIDI
-- own key (a plain key held through the switch to the sliced source, its
-- note with no slice's region) never pitches the voice's rate: neither the
-- switch nor a change of the slot's root moves it (S.lib.midi_in's
-- rate_follows)
test("a held own key never moves a sliced voice's buffer rate, at the switch or a root change (#2017)", function()
  local context, S = sliced(2, 4, 3)
  assert_true(S.lib.samples.set(1, "key", 60))
  params:set("midi_channel_mode", 1)
  params:set("midi_note_off", 2)
  params:set("v1_source", S.constants.SOURCE_SYNTH)
  midi_event({144, 64, 90})
  local rate = params:get("v1_buf_rate")
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  assert_true(S.lib.slices.takes_notes(1), "sliced")
  local own = S.lib.notes.slots(1)[1]
  assert_true(own and own.held and own.region == nil, "the key holds the own note, no slice's region")
  assert_near(params:get("v1_buf_rate"), rate, 1e-12, "the switch leaves the rate")
  assert_true(S.lib.samples.set(1, "key", 67))
  assert_near(params:get("v1_buf_rate"), rate, 1e-12, "the root change leaves the rate")
end)

test("one: every slice note takes the own note and creates no node", function()
  local context, S = sliced(2, 4, 2)
  local resets = 0
  local real_reset = S.lib.playheads.reset
  S.lib.playheads.reset = function(voice) if voice == 1 then resets = resets + 1 end; return real_reset(voice) end
  assert_equal(S.lib.slices.play(1, 3, note(1)), 1, "the own note")
  assert_equal(call_texts(context), "setGrainParam(0, regionStart, 0.5) setGrainParam(0, regionLength, 0.25) "
    .. "retrigger(0, 0.5)")
  assert_equal(resets, 1, "the playhead restarts with the scan")
  context.clear_engine_calls()
  assert_equal(S.lib.slices.play(1, 4, note(2)), 1, "a second slice replaces the first")
  assert_equal(#context.calls_named("noteOn"), 0, "no node")
  assert_equal(call_texts(context, {setGrainParam = true}),
    "setGrainParam(0, regionStart, 0.75) setGrainParam(0, regionLength, 0.25)")
  assert_equal(S.lib.notes.held(1), 1, "one note")
  assert_equal(list_text(S.lib.slices.playing(1)), "{4}")
  assert_equal(list_text(S.lib.notes.own_region(1)), "{0.75, 0.25}")
  -- 2b's review, the controller's ruling: a hit of the same slice restarts
  -- its region's scan in every mode (here wrap, the scan moving): the
  -- region is sent again, the playhead restarts with it
  params:set("v1_buf_scan", 0.5)
  context.clear_engine_calls()
  resets = 0
  S.lib.slices.play(1, 4, note(3))
  assert_equal(call_texts(context, {setGrainParam = true}),
    "setGrainParam(0, regionStart, 0.75) setGrainParam(0, regionLength, 0.25)", "a re-hit restarts the scan")
  assert_equal(resets, 1, "and the playhead")
  assert_equal(#context.calls_named("retrigger"), 1, "the hit")
  -- a send that is no hit (the option's clear of nothing, a set to the same region) sends only a change
  context.clear_engine_calls()
  S.lib.notes.set_own_region(1, {0.75, 0.25})
  assert_equal(#context.engine_calls, 0, "not a hit, unchanged: nothing")
  S.lib.playheads.reset = real_reset
end)

-- The Wave 2 landing: a slice hit restarts the engine's scan once and the
-- playhead once, in every scan mode. The engine restarts the own scan at
-- every regionLength (a region sent) and, on a one-shot voice, at every
-- retrigger (positionsHit), which every hit sends; the playhead resets at
-- each (set_own_region, the voice_hit hook)
test("a slice hit restarts the scan once and the playhead once, in every mode", function()
  for mode, name in ipairs({"wrap", "bounce", "one shot"}) do
    local context, S = sliced(2, 4, 2)
    params:set("v1_scan_mode", mode)
    params:set("v1_buf_scan", 0.5)
    local resets = 0
    local real_reset = S.lib.playheads.reset
    S.lib.playheads.reset = function(voice) if voice == 1 then resets = resets + 1 end; return real_reset(voice) end
    local function restarts()
      local count = 0
      for _, call in ipairs(context.calls_named("setGrainParam")) do
        if call.args[2] == "regionLength" or call.args[2] == "t_scanReset" then count = count + 1 end
      end
      if name == "one shot" then count = count + #context.calls_named("retrigger") end
      return count
    end
    S.lib.slices.play(1, 3, note(1))
    context.clear_engine_calls(); resets = 0
    S.lib.slices.play(1, 3, note(2))
    assert_equal(restarts(), 1, name .. ": a re-hit of the same slice restarts the engine's scan once")
    assert_equal(resets, 1, name .. ": and the playhead once")
    assert_equal(#context.calls_named("retrigger"), 1, name .. ": the hit")
    assert_equal(list_text(S.lib.notes.own_region(1)), "{0.5, 0.25}", name .. ": on its slice")
    context.clear_engine_calls(); resets = 0
    S.lib.slices.play(1, 4, note(3))
    assert_equal(resets, 1, name .. ": another slice restarts the playhead once")
    assert_equal(call_texts(context, {setGrainParam = true}),
      "setGrainParam(0, regionStart, 0.75) setGrainParam(0, regionLength, 0.25)", name .. ": its region sent")
    S.lib.playheads.reset = real_reset
  end
end)

test("editing synth type preserves the playing slice and buffer scan phase", function()
  local context, S = sliced(2, 4, 2)
  S.lib.slices.play(1, 3, note(1))
  params:set("v1_buf_scan", 1)
  context.clock.run_for(0.125)
  assert_near(S.lib.playheads.phase(1), 0.25, 1e-6, "the scan has advanced")
  context.clear_engine_calls()
  params:set("v1_type", 2)
  assert_equal(#context.calls_named("setVoiceType"), 1)
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    assert_true(call.args[2] ~= "regionLength" and call.args[2] ~= "t_scanReset",
      "type edit reset the audio scan via " .. call.args[2])
  end
  assert_near(S.lib.playheads.phase(1), 0.25, 1e-6, "the screen keeps the same phase")
  assert_equal(list_text(S.lib.notes.own_region(1)), "{0.5, 0.25}")
  cleanup()
end)

-- #1347 (A): a recall that changes only a running buffer voice's type
-- runs a full voice sync; its own region is unchanged, so the sync resends
-- no regionLength (which would restart the engine's own scan with no
-- playhead or pass restart) and the scan runs on. A source switch, whose
-- grain restart forgets the region, still sends the clear
test("a type-only recall resends no unchanged own region and keeps the scan (#1347)", function()
  local context, S = sliced(2, 4, 2)
  capture_scene(1)  -- the voice's first type
  params:set("v1_type", 2)
  S.lib.slices.play(1, 3, note(1))
  params:set("v1_buf_scan", 1)
  context.clock.run_for(0.125)
  assert_near(S.lib.playheads.phase(1), 0.25, 1e-6, "the scan has advanced")
  context.clear_engine_calls()
  recall_scene(1, 0)
  assert_equal(params:get("v1_type"), 1, "the recall's type")
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    assert_true(call.args[2] ~= "regionLength" and call.args[2] ~= "t_scanReset",
      "the recall restarted the own scan via " .. call.args[2])
  end
  assert_near(S.lib.playheads.phase(1), 0.25, 1e-6, "the playhead runs on, as the engine's scan does")
  local function switch_lengths(slot)
    context.clear_engine_calls()
    params:set("v1_source", S.constants.SOURCE_SYNTH + slot)
    local lengths = {}
    for _, call in ipairs(context.calls_named("setGrainParam")) do
      if call.args[2] == "regionLength" then lengths[#lengths + 1] = tostring(call.args[3]) end
    end
    return table.concat(lengths, " ")
  end
  assert_equal(switch_lengths(2), "0", "a switch forgets the region: its sync sends the clear")
  assert_equal(switch_lengths(1), "", "a switch with no region to clear sends none")
  cleanup()
end)

test("overlap: each note takes a slot with its own region", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_note_cap", 3)  -- slots 1-3: the next note takes the slot let go
  for key = 1, 3 do assert_equal(S.lib.slices.play(1, key, note(key)), key, "slice " .. key .. "'s slot") end
  local texts = call_texts(context, {noteRegion = true, noteOn = true, setGrainParam = true})
  assert_equal(texts, "setGrainParam(0, regionStart, 0) setGrainParam(0, regionLength, 0.25) "
    .. "noteRegion(0, 1, 0.25, 0.25) noteOn(0, 1, 60, 261.6256, 1, 0.5) "
    .. "noteRegion(0, 2, 0.5, 0.25) noteOn(0, 2, 60, 261.6256, 1, 0.5)",
    "the own note's region, then each extra slot's before its noteOn, at the voice's own pitch")
  assert_equal(list_text(S.lib.slices.playing(1)), "{1, 2, 3}")
  -- a note off releases it (wrap: no pass)
  context.clear_engine_calls()
  S.lib.slices.note_off(1, "midi", 3)
  assert_equal(call_texts(context, {noteOff = true}), "noteOff(0, 2, 0)")
  -- a plain note in the slot after it clears the slot's region
  context.clear_engine_calls()
  S.lib.notes.play(1, {owner = "midi", key = 9, pitch = 60, velocity = 0.5, set_own = function() end})
  assert_equal(call_texts(context, {noteRegion = true, noteOn = true}), "noteRegion(0, 2, 0, 0) noteOn(0, 2, 60, 261.6256, 1, 0.5)")
end)

for _, stop in ipairs({"freeze", "hold"}) do
  test("a " .. stop .. " at the hit keeps a stationary slice until key up (#1263)", function()
    local context, S = sliced(2, 4, 3)
    params:set("v1_scan_mode", 3)
    params:set("v1_buf_scan", 1)
    if stop == "freeze" then params:set("v1_freeze", 1) else S.lib.positions.hold_scan(1, true) end
    S.lib.slices.play(1, 1, note(1))
    S.lib.slices.play(1, 2, note(2))
    context.clock.run_for(0.6)
    assert_equal(S.lib.notes.find(1, "midi", 2), 2)
    S.lib.slices.note_off(1, "midi", 2)
    assert_equal(S.lib.notes.find(1, "midi", 2), nil, "the stationary key releases")
  end)
end

test("slices held through thaw finish their pass (#1263)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  params:set("v1_freeze", 1)
  S.lib.slices.play(1, 1, note(1))
  S.lib.slices.play(1, 2, note(2))
  context.clock.run_for(0.6)
  assert_true(not S.lib.notes.plays_to_end(1), "a key lifted before thaw can release")
  params:set("v1_freeze", 0)
  S.lib.slices.note_off(1, "midi", 1)
  assert_equal(S.lib.notes.find(1, "midi", 1), 1, "a lift just after thaw leaves the moving pass playing")
  context.clock.run_for(0.2)
  assert_true(S.lib.notes.plays_to_end(1), "both scans now move")
  context.clock.run_for(0.4)
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "the extra pass ended under the held key")
  assert_equal(S.lib.notes.find(1, "midi", 1), nil, "the own pass ended too")
end)

test("a moving slice resumes its remaining pass after freeze (#1263)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  S.lib.slices.play(1, 1, note(1))
  S.lib.slices.play(1, 2, note(2))
  context.clock.run_for(0.2)
  params:set("v1_freeze", 1)
  context.clock.run_for(0.6)
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "the scan stood still")
  params:set("v1_freeze", 0)
  context.clock.run_for(0.24)
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "still inside the slice")
  context.clock.run_for(0.12)
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "the remaining pass finished")
end)

test("a reversing scrub retraces the moving slice before expiry (#1263)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  params:set("v1_freeze", 1)
  local rate = 2  -- spans per second, supplied by the glide
  S.lib.positions.scrub_rate = function() return rate end
  S.lib.slices.play(1, 1, note(1))
  S.lib.slices.play(1, 2, note(2))
  context.clock.run_for(0.25)
  rate = -2
  context.clock.run_for(0.2)
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "back near its start")
  -- #1288: back past its start (buf_pos 0 + the pass below 0) the engine's
  -- level is 0, so the note ends within a step, not after a whole pass back
  context.clock.run_for(0.05 + 1 / 48 + 0.002)
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "ended back past its start")
  assert_equal(S.lib.notes.find(1, "midi", 1), nil, "the own pass too")
end)

-- #1288: a one-shot pass ends where the engine's level does (oneShotLevel:
-- buf_pos + the pass outside 0-1), as S.lib.playheads.finished says, for the
-- own note and an extra note; a slice is a quarter of 2 s, a pass 0.5 s
for _, case in ipairs({
  {name = "forward from position 0.5", scan = 1, position = 0.5, silent_at = 0.25},
  {name = "backward from position 0", scan = -1, position = 0, silent_at = 0},
}) do
  test("a lifted one-shot slice ends where the engine's level does: " .. case.name .. " (#1288)", function()
    local context, S = sliced(2, 4, 3)
    params:set("v1_scan_mode", 3)
    params:set("v1_buf_pos", case.position)
    params:set("v1_buf_scan", case.scan)
    S.lib.slices.play(1, 1, note(1))
    S.lib.slices.play(1, 2, note(2))
    S.lib.slices.note_off(1, "midi", 1)
    S.lib.slices.note_off(1, "midi", 2)
    if case.silent_at > 0 then
      context.clock.run_for(case.silent_at - 0.01)
      assert_true(not S.lib.playheads.finished(1), case.name .. ": the engine still sounds")
      assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": the extra note plays on")
      assert_equal(S.lib.notes.find(1, "midi", 1), 1, case.name .. ": the own note plays on")
      context.clock.run_for(0.01)
    end
    context.clock.run_for(1 / 48 + 0.002)
    assert_true(S.lib.playheads.finished(1), case.name .. ": the engine's level is 0")
    assert_equal(S.lib.notes.find(1, "midi", 2), nil, case.name .. ": the extra note released within a step")
    assert_equal(S.lib.notes.find(1, "midi", 1), nil, case.name .. ": the own note ended within a step")
    assert_true(not S.lib.notes.plays_to_end(1), case.name .. ": nothing plays to its end")
  end)
end

-- #1314: the engine's one-shot level reads the position with its fast
-- offset and the note's own position added (fastModPosition: buf_pos +
-- 0.5 x (the offset + notePos), clipped to 0-1, before the phase), so the
-- Lua end adds what Lua sends: the matrix's fast offset on the position,
-- a voice-wide half range of +1 here (+0.5), and each note's position
-- expression. Forward from buf_pos 0 at 2 spans a second, +0.5 is silent at
-- 0.25 s
test("a matrix offset on the position moves the one-shot end (#1314)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  S.lib.engine_sync.send_engine_value("matrix fast 1 " .. S.lib.lfos.FAST_DESTINATIONS.buf_pos, 1)
  S.lib.slices.play(1, 1, note(1))
  S.lib.slices.play(1, 2, note(2))
  context.clock.run_for(0.24)
  assert_true(not S.lib.playheads.finished(1), "the engine still sounds")
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "the extra note plays on")
  context.clock.run_for(0.01 + 1 / 48 + 0.002)
  assert_true(S.lib.playheads.finished(1), "past 1 with the offset")
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "the extra note released within a step")
  assert_equal(S.lib.notes.find(1, "midi", 1), nil, "the own note ended within a step")
end)

for _, moved in ipairs({"extra", "own"}) do
  test("the " .. moved .. " note's position expression moves its own one-shot end (#1314)", function()
    local context, S = sliced(2, 4, 3)
    params:set("v1_scan_mode", 3)
    params:set("v1_buf_scan", 1)
    local ahead = {expression = {position = 1}}  -- +0.5
    S.lib.slices.play(1, 1, note(1, moved == "own" and ahead or nil))
    S.lib.slices.play(1, 2, note(2, moved == "extra" and ahead or nil))
    context.clock.run_for(0.24)
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, moved .. ": the extra note plays on")
    assert_equal(S.lib.notes.find(1, "midi", 1), 1, moved .. ": the own note plays on")
    assert_true(not S.lib.playheads.finished(1), moved .. ": the voice's own scan sounds")
    context.clock.run_for(0.01 + 1 / 48 + 0.002)
    local moved_key, other_key = moved == "own" and 1 or 2, moved == "own" and 2 or 1
    assert_equal(S.lib.notes.find(1, "midi", moved_key), nil, moved .. ": its own position ended it")
    assert_true(S.lib.notes.find(1, "midi", other_key) ~= nil, moved .. ": the other note plays on")
    assert_equal(S.lib.playheads.finished(1), moved == "own", moved .. ": the own scan follows the own note's position")
  end)
end

-- #1337: an engine LFO on the position writes ((2u - 1) x depth + offset)
-- on the channel fastModPosition reads, and Lua models it (home_m): at
-- depth 1% and offset +50% (+1 half range, +0.5) the pass from buf_pos 0 at
-- 2 spans a second is silent near 0.25 s. A random shape's draws are the
-- engine's own: its offset alone counts
local function aim_lfo(S, n, key, shape, depth, offset)
  local index
  for i, destination in ipairs(local_value("LFO_DESTINATIONS")) do
    if destination.key == key then index = i end
  end
  assert_true(S.lib.matrix.set_home(n, S.lib.lfos.destination_id(index)), "LFO " .. n .. " aimed at " .. key)
  params:set("strata_lfo" .. n .. "_shape", shape)
  params:set("strata_lfo" .. n .. "_depth", depth)
  params:set("strata_lfo" .. n .. "_offset", offset)
  params:set("strata_lfo" .. n, 1)
end
local function lfo_on_position(context, S, shape, depth, offset)
  aim_lfo(S, 1, "v1_buf_pos", shape, depth, offset)
  lfo_step(context, 3)
end

test("an engine LFO's offset on the position moves the one-shot end (#1337)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  -- LFOs on another voice's position and on this voice's size: not in the sum
  aim_lfo(S, 2, "v2_buf_pos", 1, 1, 50)
  aim_lfo(S, 3, "v1_grain_size", 1, 1, 50)
  lfo_on_position(context, S, 1, 1, 50)
  assert_true(S.lib.lfos.place(1) == "engine", "the LFO runs in the engine")
  assert_true(S.lib.lfos.place(2) == "engine" and S.lib.lfos.place(3) == "engine", "the other two run in the engine")
  assert_near(S.lib.playheads.gate_position(1), 0.5 * S.lib.lfos.home_m(1), 1e-9,
    "LFO 1 alone counts: none on another voice or another destination")
  S.lib.slices.play(1, 1, note(1))
  S.lib.slices.play(1, 2, note(2))
  S.lib.slices.note_off(1, "midi", 1)
  S.lib.slices.note_off(1, "midi", 2)
  context.clock.run_for(0.24)
  assert_true(not S.lib.playheads.finished(1), "the engine still sounds")
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "the extra note plays on")
  context.clock.run_for(0.02 + 1 / 48 + 0.002)
  assert_true(S.lib.playheads.finished(1), "past 1 with the LFO's offset")
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "the extra note released within a step")
  assert_equal(S.lib.notes.find(1, "midi", 1), nil, "the own note ended within a step")
end)

test("a random-shape engine LFO on the position adds its offset alone (#1337)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  lfo_on_position(context, S, 6, 100, 50)  -- s&h
  assert_true(S.lib.lfos.place(1) == "engine", "the LFO runs in the engine")
  assert_near(S.lib.playheads.gate_position(1), 0.5, 1e-9, "buf_pos 0 + 0.5 x its offset of +1 half range")
end)

-- #1337: an envelope route on the position (a playing routing from env1,
-- the engine's: S.lib.envelopes.owns) writes the envelope x its depth,
-- which Lua models (S.lib.envelopes.value). At depth +100% (+1 half range)
-- and a 10 s linear decay the gate is 0.5 x (1 - t / 10): the pass from
-- buf_pos 0 at 2 spans a second is silent near 0.256 s
test("an envelope route on the position moves the one-shot end (#1337)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  params:set("v1_env_decay", 10)
  params:set("v1_env_curve", 0)
  assert_true(S.lib.matrix.set_routing(3, "env1", "v1_buf_pos"))
  params:set("matrix_3_depth", 100)
  -- routes from the same envelope to another voice's position and to this
  -- voice's size: not in the sum
  assert_true(S.lib.matrix.set_routing(4, "env1", "v2_buf_pos"))
  params:set("matrix_4_depth", 100)
  assert_true(S.lib.matrix.set_routing(5, "env1", "v1_grain_size"))
  params:set("matrix_5_depth", 100)
  lfo_step(context, 3)
  assert_true(S.lib.envelopes.owns(3) and S.lib.envelopes.owns(4) and S.lib.envelopes.owns(5), "the routes are the engine's")
  S.lib.slices.play(1, 1, note(1))
  S.lib.slices.play(1, 2, note(2))
  S.lib.slices.note_off(1, "midi", 1)
  S.lib.slices.note_off(1, "midi", 2)
  context.clock.run_for(0.245)
  assert_near(S.lib.playheads.gate_position(1), 0.5 * S.lib.envelopes.value(1), 1e-9,
    "route 3 alone counts: none to another voice or another destination")
  assert_true(not S.lib.playheads.finished(1), "the engine still sounds")
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "the extra note plays on")
  context.clock.run_for(0.02 + 1 / 48 + 0.002)
  assert_true(S.lib.playheads.finished(1), "past 1 with the route")
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "the extra note released within a step")
  assert_equal(S.lib.notes.find(1, "midi", 1), nil, "the own note ended within a step")
end)

-- #1314: a step's slice that still sounds when its step hits again (here
-- because the matrix's offset on the position moved its end later) is
-- played again in its live slot, as the sequencer plays it (its owner and
-- key, extra_only): the slot's noteOn again with its region kept, no other
-- slot, no node for the voice's own note, the held count and the cap as
-- they were. buf_pos 0.5 alone ends the slice at 0.25 s; the offset of -1
-- half range (-0.5) moves its gate to 0, so it sounds to 0.5 s
test("a step's slice still sounding when its step hits again is played again in its live slot (#1314)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  params:set("v1_buf_pos", 0.5)
  S.lib.engine_sync.send_engine_value("matrix fast 1 " .. S.lib.lfos.FAST_DESTINATIONS.buf_pos, -1)
  local SEQ = S.lib.sequencer.SEQ
  local function step_hit()
    return S.lib.slices.play(1, 2, {owner = SEQ.note_owner, key = SEQ.slice_key_prefix .. 2, velocity = 0.5,
      park = false, extra_only = true})
  end
  S.lib.slices.play(1, 1, note(1))  -- the own note holds slice 1
  local slot = step_hit()
  assert_true(slot and slot > 1, "the step's slice in a slot of its own")
  local held, cap = S.lib.notes.held(1), params:get("v1_note_cap")
  context.clock.run_for(0.4)
  assert_true(not S.lib.playheads.finished(1), "the voice still sounds")
  assert_equal(S.lib.notes.find(1, SEQ.note_owner, SEQ.slice_key_prefix .. 2), slot, "the slice still sounds")
  context.clear_engine_calls()
  assert_equal(step_hit(), slot, "the step's next hit takes its live slot again")
  assert_equal(call_texts(context, {noteOn = true, noteOff = true, noteRegion = true, voiceOn = true}),
    "noteOn(0, " .. (slot - 1) .. ", 60, 261.6256, 1, 0.5)", "one noteOn in that slot, its region kept, nothing else")
  assert_equal(S.lib.notes.held(1), held, "no note more")
  assert_equal(params:get("v1_note_cap"), cap, "the cap as it was")
  context.clock.run_for(0.5 + 1 / 48 + 0.002)
  assert_equal(S.lib.notes.find(1, SEQ.note_owner, SEQ.slice_key_prefix .. 2), nil, "its new pass ends in its turn")
end)

-- #1302: a pass is advanced at the old rate before a freeze, a hold or the
-- glide changes it, so a change the LFO clock wakes late after still splits
-- the interval where it landed. The slice moves for 0.2 s, the clock stalls
-- 0.2 s (the slice still moving: 0.8 of its pass gone), the stop lands, and
-- after a still stretch the thaw leaves 0.2 of the pass: 0.1 s
for _, stop in ipairs({"freeze", "hold"}) do
  test("a " .. stop .. " in a stalled clock splits the pass where it landed (#1302)", function()
    local context, S = sliced(2, 4, 3)
    params:set("v1_scan_mode", 3)
    params:set("v1_buf_scan", 1)
    S.lib.slices.play(1, 1, note(1))
    S.lib.slices.play(1, 2, note(2))
    context.clock.run_for(0.2)
    context.set_time(util.time() + 0.2)  -- no step runs: the clock stalls
    local function set_stop(on)
      if stop == "freeze" then
        params:set("v1_freeze", on and 1 or 0)
      else
        S.lib.positions.hold_scan(1, on, "test")
      end
    end
    set_stop(true)
    context.clock.run_for(0.3)
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, stop .. ": still")
    set_stop(false)
    context.clock.run_for(0.08)
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, stop .. ": inside its last 0.1 s")
    assert_true(not S.lib.playheads.finished(1), stop .. ": the engine sounds")
    context.clock.run_for(0.02 + 1 / 48 + 0.002)
    assert_true(S.lib.playheads.finished(1), stop .. ": the engine's level is 0")
    assert_equal(S.lib.notes.find(1, "midi", 2), nil, stop .. ": released within a step of it")
  end)
end

-- #1302 (fix round 1): every other change of the scan's rate splits the pass
-- where it landed too, and the playhead with it. The slices move at 2 spans
-- a second for 0.1 s, the clock stalls 0.2 s (0.6 of the pass gone), and
-- the change halves the rate: the last 0.4 takes 0.4 s
local function clock_tempo() return 60 / local_value("S").lib.params_setup.beat_seconds_now() end
for _, case in ipairs({
  {name = "a scan edit", change = function() params:set("v1_buf_scan", 0.5) end},
  -- the matrix's and the LFOs' path: an extra offset, then the param's send
  {name = "an offset on the scan", change = function(S)
    S.lib.engine_sync.set_extra_offset("test", "v1_buf_scan", -0.5)
    send_param_to_engine("v1_buf_scan", params:get("v1_buf_scan"))
  end},
  -- a file at twice the clock's tempo: stretch halves the scan
  {name = "a follow change", setup = function(S)
    local tempo = clock_tempo()
    S.lib.samples.tempo = function() return 2 * tempo end
  end, change = function() params:set("v1_follow", 2) end},
  -- a following voice whose clock halves its tempo (its next step settles)
  {name = "a tempo change", setup = function(S)
    local tempo = clock_tempo()
    S.lib.samples.tempo = function() return tempo end
    params:set("v1_follow", 2)
  end, change = function() params:set("clock_tempo", clock_tempo() / 2) end},
}) do
  test(case.name .. " in a stalled clock splits the pass where it landed (#1302)", function()
    local context, S = sliced(2, 4, 3)
    params:set("v1_scan_mode", 3)
    params:set("v1_buf_scan", 1)
    if case.setup then case.setup(S) end
    S.lib.slices.play(1, 1, note(1))
    S.lib.slices.play(1, 2, note(2))
    context.clock.run_for(0.1)
    context.set_time(util.time() + 0.2)  -- no step runs: the clock stalls
    case.change(S)
    context.clock.run_for(0.38)
    assert_true(not S.lib.playheads.finished(1), case.name .. ": the engine sounds")
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": inside its last 0.4 s")
    context.clock.run_for(0.02 + 1 / 48 + 0.002)
    assert_true(S.lib.playheads.finished(1), case.name .. ": the engine's level is 0")
    assert_equal(S.lib.notes.find(1, "midi", 2), nil, case.name .. ": released within a step of it")
    assert_equal(S.lib.notes.find(1, "midi", 1), nil, case.name .. ": the own note too")
  end)
end

-- #1302 (fix round 1): a pass over the loop (a plain extra note on a
-- one-shot voice) follows the loop the engine has: its length changes the
-- span, so the rate. The whole 2 s slot at scan 1 is 0.5 spans a second:
-- 0.2 s, then a stall of 0.6 s (0.4 gone), then the loop halves, 1 span a
-- second: the last 0.6 takes 0.6 s
test("a loop length change in a stalled clock splits a loop pass where it landed (#1302)", function()
  local context, S = sliced(2)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
  S.lib.notes.play(1, {owner = "midi", key = 2, pitch = 64, velocity = 0.5, set_own = function() end})
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "an extra note")
  context.clock.run_for(0.2)
  context.set_time(util.time() + 0.6)
  params:set("v1_loop_length", 0.5)
  context.clock.run_for(0.58)
  assert_true(not S.lib.playheads.finished(1), "the engine sounds")
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "inside its last 0.6 s")
  context.clock.run_for(0.02 + 1 / 48 + 0.002)
  assert_true(S.lib.playheads.finished(1), "the engine's level is 0")
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "released within a step of it")
end)

-- #1336: the slot's length is a span_rate input (the engine's slotScanSpeed
-- reads its frames), so a load's new length splits a loop pass where it
-- landed, and the playhead with it. The whole 2 s slot at scan 1 is 0.5
-- spans a second: 0.2 s, then a stall of 0.6 s (0.4 gone), then a 4 s
-- file's report, 0.25 spans a second: the last 0.6 takes 2.4 s
test("a slot's new length in a stalled clock splits a loop pass where it landed (#1336)", function()
  local context, S = sliced(2)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
  S.lib.notes.play(1, {owner = "midi", key = 2, pitch = 64, velocity = 0.5, set_own = function() end})
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "an extra note")
  context.clock.run_for(0.2)
  context.set_time(util.time() + 0.6)
  load_buffer(1, context.audio_dir .. "longer.wav")
  if S.buffers[1].awaiting_zero then report(context, 1, 0) end
  report(context, 1, 4)
  assert_equal(S.buffers[1].seconds, 4, "the slot holds 4 s now")
  context.clock.run_for(2.38)
  assert_true(not S.lib.playheads.finished(1), "the engine sounds")
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "inside its last 2.4 s")
  context.clock.run_for(0.02 + 1 / 48 + 0.002)
  assert_true(S.lib.playheads.finished(1), "the engine's level is 0")
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "released within a step of it")
end)

-- #1368: while a slot reads 0 s the engine's live readers scan on at the
-- last valid length (slotGrainReader's validFrames, a Gate on bufFrames >
-- 0; bufferChanged sends them bufFrames 0 without bufRateScale, so they
-- keep theirs), silent (the level is bufFrames > 0): so the pass and the
-- playhead count the gap at the old length. A one-shot pass over the whole 2 s slot at
-- scan 1; 0.2 s in, the slot reads 0 s: a load's zero report (its 2 s come
-- back 0.5 s later), a clear, or a replace take (silent until it ends);
-- the playhead moves through the gap and the note ends 2 s from its start
for _, case in ipairs({
  {name = "a load's gap", gap = function(context)
    load_buffer(1, context.audio_dir .. "loop.wav")
    report(context, 1, 0)
  end, back = 2},
  {name = "a clear", gap = function() clear_buffer(1) end},
  {name = "a replace take", gap = function() record_buffer(1) end},
}) do
  test("a one-shot pass counts " .. case.name .. " at the slot's last length, as the engine scans (#1368)", function()
    local context, S = sliced(2)
    params:set("v1_scan_mode", 3)
    params:set("v1_buf_scan", 1)
    S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
    S.lib.notes.play(1, {owner = "midi", key = 2, pitch = 64, velocity = 0.5, set_own = function() end})
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": an extra note")
    context.clock.run_for(0.2)
    case.gap(context)
    assert_equal(S.buffers[1].seconds, 0, case.name .. ": the slot reads 0 s")
    local before = S.lib.playheads.phase(1)
    context.clock.run_for(0.5)
    assert_near(S.lib.playheads.phase(1) - before, 0.25, 0.02, case.name .. ": the playhead moves through the gap")
    if case.back then report(context, 1, case.back) end
    context.clock.run_for(1.28)
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": inside its last 0.02 s")
    context.clock.run_for(0.02 + 1 / 48 + 0.002)
    if case.back then assert_true(S.lib.playheads.finished(1), case.name .. ": the engine's level is 0") end
    assert_equal(S.lib.notes.find(1, "midi", 2), nil, case.name .. ": released within a step of 2 s")
  end)
end

-- #1379: an extra note the engine starts while its slot reads 0 s is a
-- reader with no valid length (slotGrainReader's validFrames 0), and its
-- scan waits for one: its pass starts when the length arrives. A one-shot
-- extra note struck in each gap over the 2 s slot at scan 1, the own reader
-- live from before it (#1368): held through 2.2 s of gap, longer than a
-- pass at the old length; then 2 s arrive (the load's report; a load after
-- the clear; the take's length, as lib/record.lua writes it) and the note
-- ends one pass, 2 s, after their arrival
for _, case in ipairs({
  {name = "a load's gap", gap = function(context)
    load_buffer(1, context.audio_dir .. "loop.wav")
    report(context, 1, 0)
  end, back = function(context) report(context, 1, 2) end},
  {name = "a clear", gap = function() clear_buffer(1) end,
    back = function(context) settle_load(context, 1, context.audio_dir .. "loop.wav", 2) end},
  {name = "a replace take", gap = function() record_buffer(1) end, back = function()
    local S = local_value("S")
    S.buffers[1].seconds = 2
    S.lib.scan.slot_length_changed(1)
  end},
}) do
  test("a one-shot extra note struck in " .. case.name .. " plays its pass from the length's arrival (#1379)", function()
    local context, S = sliced(2)
    params:set("v1_scan_mode", 3)
    params:set("v1_buf_scan", 1)
    S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
    case.gap(context)
    assert_equal(S.buffers[1].seconds, 0, case.name .. ": the slot reads 0 s")
    S.lib.notes.play(1, {owner = "midi", key = 2, pitch = 64, velocity = 0.5, set_own = function() end})
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": an extra note")
    local before = S.lib.playheads.phase(1)
    context.clock.run_for(2.2)
    assert_near(S.lib.playheads.phase(1) - before, 1.1, 0.02, case.name .. ": the own reader scans on at 2 s's")
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": held through the gap, its pass waiting")
    case.back(context)
    context.clock.run_for(1.98)
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": inside its last 0.02 s")
    context.clock.run_for(0.02 + 1 / 48 + 0.002)
    assert_equal(S.lib.notes.find(1, "midi", 2), nil, case.name .. ": released within a step of 2 s after the length")
  end)
end

-- #1379: an unchecked load over audio zeroes the slot in the engine's
-- command, and Lua knows that window until the zero report (the slot's
-- awaiting_zero): an extra note struck in it is a reader with no length, as
-- one struck after the report is, so it waits for the length too
test("a one-shot extra note struck before a load's zero report waits for the length too (#1379)", function()
  local context, S = sliced(2)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
  load_buffer(1, context.audio_dir .. "loop.wav")
  assert_true(S.buffers[1].awaiting_zero, "the load waits for its zero report")
  assert_equal(S.buffers[1].seconds, 2, "Lua still reads the old length")
  S.lib.notes.play(1, {owner = "midi", key = 2, pitch = 64, velocity = 0.5, set_own = function() end})
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "an extra note")
  report(context, 1, 0)
  context.clock.run_for(2.2)
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "held through the gap, its pass waiting")
  report(context, 1, 2)
  context.clock.run_for(1.98)
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "inside its last 0.02 s")
  context.clock.run_for(0.02 + 1 / 48 + 0.002)
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "released within a step of 2 s after the length")
end)

-- #1379: a load that fails before the engine zeroes the slot (not emptied)
-- leaves the slot its audio and length, so a note struck in its zeroing
-- window plays one pass at that length from its start once the failure
-- ends the window
test("a one-shot extra note struck before a load fails unemptied plays at the kept length (#1379)", function()
  local context, S = sliced(2)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
  load_buffer(1, context.audio_dir .. "loop.wav")
  assert_true(S.buffers[1].awaiting_zero, "the load waits for its zero report")
  S.lib.notes.play(1, {owner = "midi", key = 2, pitch = 64, velocity = 0.5, set_own = function() end})
  context.polls.fire("bufferLoadFailed", (S.buffers[1].loads_sent * 2) * S.constants.NUM_BUFFERS)
  assert_true(not S.buffers[1].awaiting_zero, "the failure ends the window")
  assert_equal(S.buffers[1].seconds, 2, "the slot keeps its length")
  context.clock.run_for(1.98)
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "inside its last 0.02 s")
  context.clock.run_for(0.02 + 1 / 48 + 0.002)
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "released within a step of 2 s, at the kept length")
end)

-- #1349: a running voice's source switch restarts every live extra note in
-- the engine (restartNotes: a buffer note's scan at 0), so each held extra
-- note's pass starts again there, over the loop: from slot 1 to slot 2
-- (2 s each, scan 1: 2 s a pass) 1 s into the pass, and from the synth
-- source, where the note had no pass, to slot 1; either way the note now
-- plays 2 s from the switch
for _, case in ipairs({
  {name = "from slot 1 to slot 2", from = 1, to = 2, before = 1},
  {name = "from the synth to slot 1", from = 0, to = 1, before = 0.3},
}) do
  test("a running voice's switch " .. case.name .. " restarts a held extra note's pass with the engine's note (#1349)",
    function()
      local context, S = sliced(2)
      settle_load(context, 2, context.audio_dir .. "other.wav", 2)
      params:set("v1_source", S.constants.SOURCE_SYNTH + case.from)
      params:set("v1_scan_mode", 3)
      params:set("v1_buf_scan", 1)
      S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
      S.lib.notes.play(1, {owner = "midi", key = 2, pitch = 64, velocity = 0.5, set_own = function() end})
      assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": an extra note")
      context.clock.run_for(case.before)
      params:set("v1_source", S.constants.SOURCE_SYNTH + case.to)
      assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": the switch keeps the plain note")
      context.clock.run_for(1.98)
      assert_true(not S.lib.playheads.finished(1), case.name .. ": the engine sounds")
      assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": the restarted note plays on")
      context.clock.run_for(0.02 + 1 / 48 + 0.002)
      assert_true(S.lib.playheads.finished(1), case.name .. ": the engine's level is 0")
      assert_equal(S.lib.notes.find(1, "midi", 2), nil, case.name .. ": released within a step of it")
    end)
end

-- #1379: the switch's restart of every live extra note makes each a new
-- reader on the new slot, so onto a slot that reads 0 s (slot 2: it held
-- 1 s, then a clear) a held extra note's pass waits for that slot's length
-- (counted at slot 2's last 1 s it would end 1 s after the switch); 2 s
-- come 2.2 s later and the note ends 2 s after them
test("a running voice's switch onto a slot that reads 0 s makes a held extra note wait for its length (#1379)", function()
  local context, S = sliced(2)
  settle_load(context, 2, context.audio_dir .. "other.wav", 1)
  clear_buffer(2)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
  S.lib.notes.play(1, {owner = "midi", key = 2, pitch = 64, velocity = 0.5, set_own = function() end})
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "an extra note")
  context.clock.run_for(0.3)
  params:set("v1_source", S.constants.SOURCE_SYNTH + 2)
  context.clock.run_for(2.2)
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "held: the restarted note waits for slot 2's length")
  settle_load(context, 2, context.audio_dir .. "other.wav", 2)
  context.clock.run_for(1.98)
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "inside its last 0.02 s")
  context.clock.run_for(0.02 + 1 / 48 + 0.002)
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "released within a step of 2 s after the length")
end)

-- #1379: a note that steals in place (the cap reached: the voice's oldest
-- extra note under it) reaches the engine's live synth, which restarts its
-- scan and keeps the length it holds: an extra note struck with audio, then
-- a clear, then a note that takes its slot in place plays one pass at the
-- slot's last length (2 s) from its start, as the engine's reader does
test("a one-shot note stolen in place inside a gap keeps the live reader's length (#1379)", function()
  local context, S = sliced(2)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  params:set("v1_note_cap", 2)
  S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
  S.lib.notes.play(1, {owner = "midi", key = 2, pitch = 64, velocity = 0.5, set_own = function() end})
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "an extra note")
  clear_buffer(1)
  context.clock.run_for(0.1)  -- (a steal takes a note at least NOTES.cut_seconds old)
  S.lib.notes.play(1, {owner = "midi", key = 3, pitch = 67, velocity = 0.5, set_own = function() end})
  assert_equal(S.lib.notes.find(1, "midi", 3), 2, "the new note took slot 2 in place")
  context.clock.run_for(1.98)
  assert_equal(S.lib.notes.find(1, "midi", 3), 2, "inside its last 0.02 s")
  context.clock.run_for(0.02 + 1 / 48 + 0.002)
  assert_equal(S.lib.notes.find(1, "midi", 3), nil, "released within a step of 2 s, at the live reader's length")
end)

-- #1367: a scan mode change restarts the engine's scan of every extra note
-- (t_scanReset, setGrainSynths) and scanMode reaches each one's synth, so
-- a held extra note started in wrap or bounce (no pass) plays one pass from
-- a switch to one shot and goes silent: its pass starts there, as a note
-- started in one shot gets one (set_note_end). A plain note over the loop
-- (2 s slot, scan 1: 2 s), with the playhead's end; a slice in an extra
-- slot over its region (a quarter: 0.5 s)
for _, case in ipairs({
  {name = "from wrap", mode = 1, pass = 2},
  {name = "from bounce", mode = 2, pass = 2},
  {name = "a slice's region from wrap", mode = 1, pass = 0.5, slice = true},
}) do
  test("a switch to one shot " .. case.name .. " gives a held extra note a pass with the engine's (#1367)", function()
    local context, S = sliced(2, 4, 3)
    params:set("v1_scan_mode", case.mode)
    params:set("v1_buf_scan", 1)
    if case.slice then
      S.lib.slices.play(1, 1, note(1))
      assert_equal(S.lib.slices.play(1, 2, note(2)), 2, case.name .. ": slice 2 in an extra slot")
    else
      params:set("v1_slices", 1)
      S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
      S.lib.notes.play(1, {owner = "midi", key = 2, pitch = 64, velocity = 0.5, set_own = function() end})
    end
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": an extra note")
    context.clock.run_for(0.5)
    params:set("v1_scan_mode", 3)
    context.clock.run_for(case.pass - 0.02)
    if not case.slice then assert_true(not S.lib.playheads.finished(1), case.name .. ": the engine sounds") end
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": the note plays its pass")
    context.clock.run_for(0.02 + 1 / 48 + 0.002)
    if not case.slice then assert_true(S.lib.playheads.finished(1), case.name .. ": the engine's level is 0") end
    assert_equal(S.lib.notes.find(1, "midi", 2), nil, case.name .. ": released within a step of it")
  end)
end

-- #1378: a held own slice follows its voice's scan mode, as #1367's extra
-- notes do. Into one shot (t_scanReset restarts the own scan over its
-- region, a quarter of the 2 s slot: 0.5 s) it gets a pass and ends where
-- the engine's level does, with its hooks' end, as a slice started in one
-- shot is; out of one shot its pass goes and it holds until its key lifts
for _, mode in ipairs({1, 2}) do
  test("a held own slice switched from " .. ({"wrap", "bounce"})[mode] .. " to one shot ends with the engine's pass (#1378)",
    function()
      local context, S = sliced(2, 4, 2)
      local ended = {}
      S.register_note_hook({name = "probe 1378", ended = function(voice, slot, note)
        table.insert(ended, string.format("%d:%d:%s", voice, slot, tostring(note.key)))
      end})
      params:set("v1_scan_mode", mode)
      params:set("v1_buf_scan", 1)
      assert_equal(S.lib.slices.play(1, 1, note(1)), 1, "slice 1 is the own note")
      context.clock.run_for(0.3)
      params:set("v1_scan_mode", 3)
      context.clock.run_for(0.48)
      assert_true(not S.lib.playheads.finished(1), "the engine's restarted scan sounds")
      assert_equal(S.lib.notes.find(1, "midi", 1), 1, "the own slice plays its pass")
      context.clock.run_for(0.02 + 1 / 48 + 0.002)
      assert_true(S.lib.playheads.finished(1), "the engine's level is 0")
      assert_equal(S.lib.notes.find(1, "midi", 1), nil, "the own slice ended within a step of it")
      assert_equal(table.concat(ended, " "), "1:1:1", "its end reported once")
    end)
end

test("a held own slice switched out of one shot holds until its key lifts (#1378)", function()
  local context, S = sliced(2, 4, 2)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  assert_equal(S.lib.slices.play(1, 1, note(1)), 1, "slice 1 is the own note")
  context.clock.run_for(0.2)
  params:set("v1_scan_mode", 1)
  context.clock.run_for(1)
  assert_equal(S.lib.notes.find(1, "midi", 1), 1, "wrap: held past the pass's end")
  -- back into one shot: a fresh pass from the switch
  params:set("v1_scan_mode", 3)
  context.clock.run_for(0.48)
  assert_equal(S.lib.notes.find(1, "midi", 1), 1, "one shot again: the pass plays")
  context.clock.run_for(0.02 + 1 / 48 + 0.002)
  assert_equal(S.lib.notes.find(1, "midi", 1), nil, "one shot again: ended with the engine's pass")
  assert_equal(S.lib.slices.play(1, 1, note(2)), 1, "a new hit")
  params:set("v1_scan_mode", 2)
  context.clock.run_for(1)
  assert_equal(S.lib.notes.find(1, "midi", 2), 1, "bounce: held")
  assert_true(S.lib.slices.note_off(1, "midi", 2), "its key's release releases it")
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "gone at the key's release")
end)

test("a held own note that is not a slice has no pass after a switch to one shot (#1378)", function()
  local context, S = sliced(2, 4, 2)
  params:set("v1_scan_mode", 1)
  params:set("v1_buf_scan", 1)
  S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
  context.clock.run_for(0.3)
  params:set("v1_scan_mode", 3)
  context.clock.run_for(3)
  assert_true(S.lib.playheads.finished(1), "the engine's pass is over")
  assert_equal(S.lib.notes.find(1, "midi", 1), 1, "the own note holds: no pass by design")
end)

-- #1302 (fix round 1): a recall that changes only a running buffer voice's
-- type clears the hold (no grain restarts): the stall before it counts as
-- held. 0.1 s at 2 spans a second, the hold, a stall of 0.2 s, the recall:
-- the last 0.8 takes 0.4 s
test("a type-only recall's release of the hold splits the pass where it landed (#1302)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  capture_scene(1)  -- the voice's first type
  params:set("v1_type", 2)
  S.lib.slices.play(1, 1, note(1))
  S.lib.slices.play(1, 2, note(2))
  context.clock.run_for(0.1)
  S.lib.positions.hold_scan(1, true, "grid:1")
  context.set_time(util.time() + 0.2)
  recall_scene(1, 0)
  assert_equal(params:get("v1_type"), 1, "the recall's type")
  assert_true(not S.lib.positions.scan_held(1), "the recall let go of the hold")
  context.clock.run_for(0.38)
  assert_true(not S.lib.playheads.finished(1), "the engine sounds")
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "inside its last 0.4 s")
  context.clock.run_for(0.02 + 1 / 48 + 0.002)
  assert_true(S.lib.playheads.finished(1), "the engine's level is 0")
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "released within a step of it")
end)

-- #1334: a jump restarts the engine's scan of the own note and of every
-- extra note (t_scanReset reaches them all) and the playhead, so it
-- restarts the notes' passes too: each lifted slice ends within a step of
-- S.lib.playheads.finished, forward and back. A pass is 0.5 s; the jump
-- comes 0.15 s in; from 0.8 the rest takes 0.1 s, from 0.1 it takes 0.45 s
for _, case in ipairs({
  {name = "forward", from = 0, to = 0.8, silent_after = 0.1},
  {name = "back", from = 0.5, to = 0.1, silent_after = 0.45},
}) do
  test("a jump " .. case.name .. " restarts the lifted one-shot slices' passes with the engine's scan (#1334)", function()
    local context, S = sliced(2, 4, 3)
    params:set("v1_scan_mode", 3)
    params:set("v1_buf_pos", case.from)
    params:set("v1_buf_scan", 1)
    S.lib.slices.play(1, 1, note(1))
    S.lib.slices.play(1, 2, note(2))
    S.lib.slices.note_off(1, "midi", 1)
    S.lib.slices.note_off(1, "midi", 2)
    context.clock.run_for(0.15)
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": the extra note plays before the jump")
    S.lib.positions.jump(1, case.to)
    context.clock.run_for(case.silent_after - 0.01)
    assert_true(not S.lib.playheads.finished(1), case.name .. ": the engine's restarted scan sounds")
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, case.name .. ": the extra note plays on")
    assert_equal(S.lib.notes.find(1, "midi", 1), 1, case.name .. ": the own note plays on")
    context.clock.run_for(0.01 + 1 / 48 + 0.002)
    assert_true(S.lib.playheads.finished(1), case.name .. ": the engine's level is 0")
    assert_equal(S.lib.notes.find(1, "midi", 2), nil, case.name .. ": the extra note released within a step")
    assert_equal(S.lib.notes.find(1, "midi", 1), nil, case.name .. ": the own note ended within a step")
  end)
end

-- #1347 (C): a retrigger of a one-shot voice restarts the engine's own scan
-- (positionsHit) and the playhead (its voice_hit hook) though it makes no
-- new own record (a step's hit while MIDI holds a lifted slice), so the own
-- note's pass restarts there too: 0.15 s into slice 1's 0.5 s pass, a hit;
-- the slice plays 0.5 s from it
for _, source in ipairs({"step", "note"}) do
  test("a " .. source .. " retrigger restarts a lifted own one-shot slice's pass with the engine's scan (#1347)",
    function()
      local context, S = sliced(2, 4, 3)
      params:set("v1_scan_mode", 3)
      params:set("v1_buf_scan", 1)
      S.lib.slices.play(1, 1, note(1))
      S.lib.slices.note_off(1, "midi", 1)
      context.clock.run_for(0.15)
      S.lib.engine_sync.retrigger(1, 0.5, source)
      assert_equal(S.lib.notes.find(1, "midi", 1), 1, source .. ": the retrigger made no new own record")
      context.clock.run_for(0.48)
      assert_true(not S.lib.playheads.finished(1), source .. ": the engine's restarted scan sounds")
      assert_equal(S.lib.notes.find(1, "midi", 1), 1, source .. ": the own note plays on")
      context.clock.run_for(0.02 + 1 / 48 + 0.002)
      assert_true(S.lib.playheads.finished(1), source .. ": the engine's level is 0")
      assert_equal(S.lib.notes.find(1, "midi", 1), nil, source .. ": the own note ended within a step")
    end)
end

-- #1347: an extra note's start is a hit too (slot 2), but the engine
-- restarts only that note's scan, so the own note's pass runs on: a lifted
-- slice 1, slice 2 struck 0.15 s in, slice 1 still ends at 0.5 s
test("an extra note's hit leaves the own one-shot pass running (#1347)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  S.lib.slices.play(1, 1, note(1))
  S.lib.slices.note_off(1, "midi", 1)
  context.clock.run_for(0.15)
  assert_equal(S.lib.slices.play(1, 2, note(2)), 2, "slice 2 in an extra slot")
  context.clock.run_for(0.33)
  assert_equal(S.lib.notes.find(1, "midi", 1), 1, "the own note plays on")
  context.clock.run_for(0.02 + 1 / 48 + 0.002)
  assert_equal(S.lib.notes.find(1, "midi", 1), nil, "the own pass ended where it would have")
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "slice 2 plays its own pass")
end)

-- #1347: the hook acts only on a one-shot buffer voice: in wrap or bounce
-- (no pass) and on a voice with no buffer (its synth) a retrigger leaves the
-- held own note as it was, still held a second later
local function slots_text(S)
  local parts = {}
  for _, entry in ipairs(S.lib.notes.slots(1)) do
    parts[#parts + 1] = string.format("%d:%s:%s:%s:%s", entry.slot, tostring(entry.key), tostring(entry.held),
      tostring(entry.parked), tostring(entry.hold_to_end))
  end
  return table.concat(parts, " ")
end
for _, case in ipairs({
  {name = "wrap", mode = 1}, {name = "bounce", mode = 2}, {name = "a voice with no buffer", mode = 3, synth = true},
}) do
  test("a retrigger leaves the held own note alone in " .. case.name .. " (#1347)", function()
    local context, S = sliced(2, 4, 3)
    params:set("v1_buf_scan", 1)
    params:set("v1_scan_mode", case.mode)
    if case.synth then
      params:set("v1_source", S.constants.SOURCE_SYNTH)
      S.lib.notes.play(1, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
    else
      S.lib.slices.play(1, 1, note(1))
    end
    context.clock.run_for(0.15)
    local before = slots_text(S)
    assert_true(before ~= "", case.name .. ": an own note held")
    S.lib.engine_sync.retrigger(1, 0.5, "note")
    assert_equal(slots_text(S), before, case.name .. ": the retrigger changed no record")
    context.clock.run_for(1)
    assert_equal(S.lib.notes.find(1, "midi", 1), 1, case.name .. ": the key still holds its note")
    assert_true(not S.lib.notes.plays_to_end(1), case.name .. ": nothing plays to an end")
  end)
end

-- #1344: a change of the own note's region (regionLength) restarts the
-- engine's own scan and the playhead, so the own note's pass restarts
-- there over the span the engine now plays. A lifted slice 1 (a pass of
-- 0.5 s), 0.15 s in: the option off clears the region (the whole 2 s slot,
-- 0.5 spans a second: 2 s from buf_pos 0); a set of {0.5, 0.5} plays a
-- 1 s span at 1 span a second: 1 s
for _, case in ipairs({
  {name = "cleared", change = function() params:set("v1_slices", 1) end, silent_after = 2},
  {name = "set", change = function(S) S.lib.notes.set_own_region(1, {0.5, 0.5}) end, silent_after = 1},
}) do
  test("the own region " .. case.name .. " mid-pass restarts the own note's pass with the engine's scan (#1344)",
    function()
      local context, S = sliced(2, 4, 3)
      params:set("v1_scan_mode", 3)
      params:set("v1_buf_scan", 1)
      S.lib.slices.play(1, 1, note(1))
      S.lib.slices.note_off(1, "midi", 1)
      context.clock.run_for(0.15)
      assert_equal(S.lib.notes.find(1, "midi", 1), 1, case.name .. ": the own note plays before the change")
      case.change(S)
      context.clock.run_for(case.silent_after - 0.02)
      assert_true(not S.lib.playheads.finished(1), case.name .. ": the engine's restarted scan sounds")
      assert_equal(S.lib.notes.find(1, "midi", 1), 1, case.name .. ": the own note plays on")
      assert_true(S.lib.notes.plays_to_end(1), case.name .. ": it still plays to its end")
      context.clock.run_for(0.02 + 1 / 48 + 0.002)
      assert_true(S.lib.playheads.finished(1), case.name .. ": the engine's level is 0")
      assert_equal(S.lib.notes.find(1, "midi", 1), nil, case.name .. ": the own note ended within a step")
    end)
end

test("switching to wrap releases a lifted one-shot slice (#1263)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  S.lib.slices.play(1, 1, note(1))
  S.lib.slices.play(1, 2, note(2))
  S.lib.slices.note_off(1, "midi", 2)
  params:set("v1_scan_mode", 1)
  context.clock.run_for(0.6)
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "wrap no longer has a pass to wait for")
  assert_equal(S.lib.notes.find(1, "midi", 1), 1, "the held key continues in wrap")
  S.lib.slices.note_off(1, "midi", 1)
  assert_equal(S.lib.notes.find(1, "midi", 1), nil, "its ordinary key-up releases")
end)

test("a played-out one-shot note is released within two steps of its slice's end", function()
  local context, S = sliced(2, 4, 3)
  scan_double(S, 2)  -- the slot's whole valid region in 2 s: a quarter in 0.5 s
  local start = util.time()
  S.lib.slices.play(1, 1, note(1))
  S.lib.slices.play(1, 2, note(2))
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "an extra slot")
  context.clear_engine_calls()
  S.lib.slices.note_off(1, "midi", 2)
  S.lib.slices.note_off(1, "midi", 1)
  assert_equal(#context.engine_calls, 0, "its key's release sends nothing")
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "it plays on")
  context.clock.run_for(0.45)
  assert_equal(#context.calls_named("noteOff"), 0, "not before its end")
  context.clock.run_for(0.05 + 2 / 48)
  local offs = context.calls_named("noteOff")
  assert_equal(#offs, 1, "released once")
  assert_equal(call_text(offs[1]), "noteOff(0, 1, 0)")
  assert_true(util.time() - start <= 0.5 + 2 / 48 + 0.01, "within two steps of 0.5 s")
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "its slot free")
  assert_equal(S.lib.notes.held(1), 0, "the own slice ended at its time too")
  -- a chord's or a pitched note's extra note on a one-shot voice takes the pass over its loop
  S.lib.notes.play(1, {owner = "midi", key = 6, pitch = 60, velocity = 0.5, set_own = function() end})
  context.clear_engine_calls()
  S.lib.notes.play(1, {owner = "midi", key = 7, pitch = 64, velocity = 0.5, set_own = function() end})
  assert_true(S.lib.notes.find(1, "midi", 7) > 1, "an extra note")
  context.clock.run_for(2 + 2 / 48)
  assert_equal(#context.calls_named("noteOff"), 1, "released after the loop's pass, 2 s")
end)

test("in wrap a slice note sounds while it is held", function()
  local context, S = sliced(2, 4, 3)
  scan_double(S, nil)
  S.lib.slices.play(1, 1, note(1)); S.lib.slices.play(1, 2, note(2))
  context.clock.run_for(3)
  assert_equal(S.lib.notes.find(1, "midi", 2), 2, "it sounds on")
  context.clear_engine_calls()
  S.lib.slices.note_off(1, "midi", 2)
  assert_equal(call_texts(context, {noteOff = true}), "noteOff(0, 1, 0)", "its key's release ends it")
end)

test("every way a slice note ends frees its slot", function()
  local cases = {
    {"a steal", function(context, S)
      S.lib.notes.set_pool(1)
      params:set("v2_note_cap", 8)
      context.set_time(util.time() + 0.1)
      S.lib.notes.play(2, {owner = "midi", key = 1, pitch = 60, velocity = 0.5, set_own = function() end})
      S.lib.notes.play(2, {owner = "midi", key = 2, pitch = 64, velocity = 0.5, set_own = function() end})
    end},
    {"the voice's stop", function() toggle_voice(1) end},
    {"a source switch", function(_, S) params:set("v1_source", S.constants.SOURCE_SYNTH + 2) end},
    {"a bind of the slot", function(context)
      settle_load(context, 1, context.audio_dir .. "other.wav", 2)
      lfo_step(context, 2)
    end},
    -- the final review's I-1: release_owner (latch's next chord) leaves a
    -- one-shot slice to its time, which ends it
    {"release_owner, then its time", function(context, S)
      S.lib.notes.release_owner(1, "midi")
      assert_equal(S.lib.notes.find(1, "midi", 2), 2, "release_owner: the one-shot slice plays on")
      context.clock.run_for(0.25 * 20 + 0.1)
    end},
    {"cleanup", function() cleanup() end},
  }
  for _, case in ipairs(cases) do
    local context, S = sliced(2, 4, 3)
    scan_double(S, 20)
    S.lib.slices.play(1, 1, note(1)); S.lib.slices.play(1, 2, note(2))
    assert_equal(S.lib.notes.find(1, "midi", 2), 2, case[1] .. ": an extra slot held")
    case[2](context, S)
    assert_equal(S.lib.notes.find(1, "midi", 2), nil, case[1] .. ": its slot is free")
    local held = 0
    for _, used in ipairs(S.lib.notes.slots(1)) do if used.slot > 1 then held = held + 1 end end
    assert_equal(held, 0, case[1] .. ": no extra slot held")
  end
end)

test("a new hit before a bind's cleanup belongs to the new audio (#1248)", function()
  local context, S = sliced(2, 4, 3)
  params:set("v1_scan_mode", 3)
  params:set("v1_buf_scan", 1)
  S.lib.slices.play(1, 1, note(1))
  S.lib.slices.play(1, 2, note(2))
  settle_load(context, 1, context.audio_dir .. "loop.wav", 2)
  assert_equal(S.lib.slices.play(1, 1, note(9)), 1, "the new first hit owns the voice")
  local extra = S.lib.slices.play(1, 2, note(2))
  assert_true(extra and extra > 1)
  lfo_step(context, 2)
  assert_equal(S.lib.notes.find(1, "midi", 9), 1, "the new own slice")
  assert_equal(S.lib.notes.find(1, "midi", 2), extra, "the new extra slice")
  local region = S.lib.notes.own_region(1)
  assert_equal(region[1], 0)
  assert_equal(region[2], 0.25, "the new file's first slice")
end)

test("a bind clears the own region of every voice reading the slot", function()
  local context, S = sliced(2, 4, 2)
  params:set("v2_source", S.constants.SOURCE_SYNTH + 1)
  params:set("v2_slices", 2)
  S.lib.slices.play(1, 2, note(1)); S.lib.slices.play(2, 3, note(1))
  assert_equal(list_text(S.lib.notes.own_region(2)), "{0.5, 0.25}")
  context.clear_engine_calls()
  settle_load(context, 1, context.audio_dir .. "other.wav", 2)
  assert_equal(call_texts(context, {setGrainParam = true}):find("region") == nil, true, "the listener sends nothing")
  lfo_step(context, 2)
  assert_equal(S.lib.notes.own_region(1), nil, "voice 1's cleared")
  assert_equal(S.lib.notes.own_region(2), nil, "voice 2's cleared")
  local cleared = {}
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    if call.args[2] == "regionLength" then cleared[#cleared + 1] = call.args[1] .. ":" .. call.args[3] end
  end
  assert_equal(table.concat(cleared, " "), "0:0 1:0", "each running voice gets the clear")
end)

test("a voice sync sends the own region as it is, before voiceOn", function()
  local context, S = sliced(2, 4)
  assert_true(not S.voices[3].active, "voice 3 is stopped")
  params:set("v3_source", S.constants.SOURCE_SYNTH + 1)
  params:set("v3_slices", 2)
  S.patterns[3][1] = 15
  S.lib.sequencer.set_step_attr(3, 1, "slice", 2)
  context.clear_engine_calls()
  pattern_clock_start()
  local before, on = {}, nil
  for index, call in ipairs(context.engine_calls) do
    if call.name == "voiceOn" and call.args[1] == 2 then on = index; break end
    if call.name == "setGrainParam" and call.args[1] == 2 and call.args[2]:find("^region") then
      before[#before + 1] = call.args[2] .. " " .. call.args[3]
    end
  end
  assert_true(on ~= nil, "the step started voice 3")
  assert_equal(table.concat(before, ", "), "regionStart 0.25, regionLength 0.25", "slice 2's region before voiceOn")
  pattern_clock_stop()
  toggle_voice(3)
  assert_equal(S.lib.notes.own_region(3), nil, "the stop cleared it")
  context.clear_engine_calls()
  toggle_voice(3)
  local sent = {}
  for _, call in ipairs(context.engine_calls) do
    if call.name == "voiceOn" then break end
    if call.name == "setGrainParam" and call.args[2]:find("^region") then sent[#sent + 1] = call.args[2] .. " " .. call.args[3] end
  end
  assert_equal(table.concat(sent, ", "), "regionStart 0, regionLength 0", "a start by hand: both 0")
end)

test("the slices option is off by default, a discrete scene field and a buffer voice's VOICE row", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  for voice = 1, S.constants.NUM_VOICES do
    assert_equal(params:get("v" .. voice .. "_slices"), 1, "voice " .. voice .. ": off")
  end
  assert_equal(params:string("v1_slices"), "off")
  params:set("v1_slices", 3)
  assert_equal(params:string("v1_slices"), "overlap")
  assert_equal(S.lib.slices.SLICES.options[2], "one")
end)

-- 2b's review, Minor 3: a strength printed at the threshold is taken
test("a strength exactly at the sensitivity's threshold is taken", function()
  local context, S = sliced(2)
  S.lib.samples.set(1, "sensitivity", 70)
  S.lib.samples.set(1, "mode", 3)
  S.lib.slices.make(1)
  answer(context, 1, 1, onsets_text(1, 96000, {10000, 20000}, {"1.000", "0.300"}))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 10000, 20000}", "0.300 at sensitivity 70")
end)

-- 2b's review, Minor 4: a read that raises is contained and never leaves the reader stuck
test("a read that raises prints once and the next report is read", function()
  local context, S = sliced(2)
  S.lib.samples.set(1, "mode", 3)
  S.lib.slices.make(1)
  local real_settings = S.lib.samples.settings
  S.lib.samples.settings = function() error("boom") end
  answer(context, 1, 1, onsets_text(1, 96000, {10000}, {"1.000"}))
  S.lib.samples.settings = real_settings
  h.claim_script_errors(context, 1, "strata: onsets read failed: ", "boom")
  S.lib.slices.analyze(1)
  answer(context, 1, 2, onsets_text(1, 96000, {30000}, {"1.000"}))
  assert_equal(list_text(S.lib.slices.markers(1)), "{0, 30000}", "the next report was read")
end)

-- #870: the read clock is the clock helper's; only cleanup ends it, at once
test("cleanup ends the onsets read clock before it reads", function()
  local context, S = sliced(2)
  S.lib.samples.set(1, "mode", 3)
  S.lib.slices.make(1)
  write_text(onsets_path(1), onsets_text(1, 96000, CANDIDATES.onsets, CANDIDATES.strengths))
  context.polls.fire("bufferOnsets", onsets_value(1, 1))  -- the read waits for its clock
  cleanup()
  assert_equal(context.clock.pending_count(), 0, "cleanup canceled the read clock: no clock left")
  context.clock.run_for(0.05)
  assert_equal(#context.clock.take_errors(), 0, "no clock error")
  assert_equal(S.lib.slices.candidates(1), nil, "nothing was read")
end)

-- 2b's review, Minor 5: the own note's slice is playing only while its record is held
test("playing names the own slice only while its note is held", function()
  local context, S = sliced(2, 4, 3)
  S.lib.slices.play(1, 1, note(1)); S.lib.slices.play(1, 2, note(2))
  assert_equal(list_text(S.lib.slices.playing(1)), "{1, 2}")
  S.lib.slices.note_off(1, "midi", 1)  -- wrap: the own note parks under slice 2
  assert_equal(list_text(S.lib.slices.playing(1)), "{2}", "a parked own slice is not playing")
  -- one shot: played out, the own slice is no longer playing
  context, S = sliced(2, 4, 2)
  scan_double(S, 2)
  S.lib.slices.play(1, 3, note(1))
  assert_equal(list_text(S.lib.slices.playing(1)), "{3}")
  context.clock.run_for(0.5 + 2 / 48)
  assert_equal(list_text(S.lib.slices.playing(1)), "{}", "played out")
end)

-- The final review's M-1: playing runs once per grid cell, so it reads the
-- slot's markers once, not once per slice (64 slices: 130 reads before)
test("playing reads the slot's settings once, whatever the count", function()
  local context, S = sliced(2, 64, 3)
  assert_equal(S.lib.slices.count(1), 64, "64 slices")
  S.lib.slices.play(1, 40, note(1)); S.lib.slices.play(1, 7, note(2))
  local samples, reads = S.lib.samples, 0
  local real = samples.settings
  samples.settings = function(...) reads = reads + 1; return real(...) end
  local playing = S.lib.slices.playing(1)
  samples.settings = real
  assert_equal(list_text(playing), "{7, 40}", "the two slices sounding")
  assert_equal(reads, 1, "one read of the slot's settings")
end)

end
