-- test/unit/variation_test.lua
-- Per-grain variation and scales (lib/variation.lua): the variation params
-- (reverse, pitch, pan and size jitter, interval sets, interval probability,
-- quantize, the custom intervals), their grain keys and sync, scaleNote, the
-- global scale and root (setScale), the freq quantize filter on the encoder
-- and the arc, scenes, the VOICE rows, and what randomize, mutation and the
-- faders leave.
-- Run alone: lua test/run.lua variation

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, local_value, finish_startup, wake = h.load_strata, h.local_value, h.finish_startup, h.wake

-- The setGrainParam values of one name sent to an engine voice since the
-- engine calls were cleared
local function sent_grain(context, engine_voice, name)
  local sent = {}
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    if call.args[1] == engine_voice and call.args[2] == name then table.insert(sent, call.args[3]) end
  end
  return sent
end

local function last_grain(context, engine_voice, name)
  local sent = sent_grain(context, engine_voice, name)
  return sent[#sent]
end

-- The intervals last sent to an engine voice: {interval1..intervalCount}
local function sent_intervals(context, engine_voice)
  local count = last_grain(context, engine_voice, "intervalCount")
  if count == nil then return nil end
  local intervals = {}
  for index = 1, count do table.insert(intervals, last_grain(context, engine_voice, "interval" .. index)) end
  return intervals
end

local function option_index(param_id, name)
  for index, option in ipairs(params:lookup_param(param_id).options) do
    if option == name then return index end
  end
  error(param_id .. " has no option " .. name)
end

-- MIDI note number of a frequency (fractional)
local function note_of(freq) return 69 + 12 * math.log(freq / 440) / math.log(2) end
local function freq_of(note) return 440 * 2 ^ ((note - 69) / 12) end

local C_MAJOR = { [0] = true, [2] = true, [4] = true, [5] = true, [7] = true, [9] = true, [11] = true }
local function in_c_major(note) return C_MAJOR[note % 12] == true end

-- The C major tone nearest a fractional note (a tie goes down)
local function nearest_c_major(note)
  local best
  for candidate = math.floor(note) - 2, math.ceil(note) + 2 do
    if in_c_major(candidate) then
      local distance = math.abs(candidate - note)
      if best == nil or distance < best.distance - 1e-9 then best = { note = candidate, distance = distance } end
    end
  end
  return best.note
end

-- The C major tones from low to high, as an index per tone
local function c_major_step(note)
  local step = 0
  for candidate = 0, note do if in_c_major(candidate) then step = step + 1 end end
  return step
end

local VARIATION_DEFAULTS = {
  reverse = 0, pitch_jitter = 0, pan_jitter = 0, size_jitter = 0, intervals = 1, interval_prob = 100,
  quantize = 0, custom_interval_1 = -12, custom_interval_2 = 0, custom_interval_3 = 7, custom_interval_4 = 12,
  custom_interval_5 = 19,
}

test("variation params default to 3.1's sound and reach the engine", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  assert_true(S.lib.variation ~= nil, "S.lib.variation is the module's table")
  for voice_idx = 1, S.constants.NUM_VOICES do
    for key, default in pairs(VARIATION_DEFAULTS) do
      local id = "v" .. voice_idx .. "_" .. key
      assert_equal(params:get(id), default, id .. " defaults to " .. default)
      assert_equal(S.voices[voice_idx].values[key], default, "voice " .. voice_idx .. " stores " .. key)
    end
  end
  assert_equal(params:lookup_param("v1_intervals").options[1], "off")
  assert_equal(#params:lookup_param("v1_intervals").options, 5, "off, octaves, fifths, chord, custom")
  assert_equal(params:get("scale"), 1, "scale off"); assert_equal(params:get("root"), 1, "root C")
  -- a starting voice gets the neutral values after its source
  context.clear_engine_calls()
  toggle_voice(3)
  local expected = { reverseProb = 0, pitchJitter = 0, panJitter = 0, sizeJitter = 0, intervalProb = 1, quantize = 0,
    intervalCount = 0 }
  for name, value in pairs(expected) do
    assert_equal(last_grain(context, 2, name), value, name .. " " .. value .. " on start")
  end
  for index = 1, 8 do assert_equal(last_grain(context, 2, "interval" .. index), 0, "interval" .. index .. " 0") end
  assert_near(last_grain(context, 2, "scaleNote"), note_of(S.voices[3].values.freq), 1e-9, "scaleNote is the freq's note")
  -- the controls reach a running voice as fractions where the param is a percentage
  context.clear_engine_calls()
  params:set("v3_reverse", 50); params:set("v3_interval_prob", 25); params:set("v3_pitch_jitter", 7)
  params:set("v3_pan_jitter", 0.4); params:set("v3_size_jitter", 0.6); params:set("v3_quantize", 1)
  assert_near(last_grain(context, 2, "reverseProb"), 0.5, 1e-9)
  assert_near(last_grain(context, 2, "intervalProb"), 0.25, 1e-9)
  assert_near(last_grain(context, 2, "pitchJitter"), 7, 1e-9)
  assert_near(last_grain(context, 2, "panJitter"), 0.4, 1e-9)
  assert_near(last_grain(context, 2, "sizeJitter"), 0.6, 1e-9)
  assert_equal(last_grain(context, 2, "quantize"), 1)
  -- a stopped voice stores them and gets nothing
  context.clear_engine_calls()
  params:set("v5_reverse", 30)
  assert_equal(#context.calls_named("setGrainParam"), 0, "nothing for a stopped voice")
  assert_equal(S.voices[5].values.reverse, 30)
end)

test("interval sets send their semitones and count", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  assert_true(S.voices[1].active, "voice 1 runs")
  context.clear_engine_calls()
  params:set("v1_intervals", option_index("v1_intervals", "octaves"))
  assert_equal(table.concat(sent_intervals(context, 0), ","), "-12,0,12", "octaves")
  for index = 4, 8 do assert_equal(last_grain(context, 0, "interval" .. index), 0, "the rest 0") end
  params:set("v1_intervals", option_index("v1_intervals", "fifths"))
  assert_equal(table.concat(sent_intervals(context, 0), ","), "-12,-5,0,7,12", "fifths")
  params:set("v1_intervals", option_index("v1_intervals", "custom"))
  assert_equal(table.concat(sent_intervals(context, 0), ","), "-12,0,7,12,19", "custom: its five intervals")
  params:set("v1_custom_interval_3", -24)
  assert_equal(table.concat(sent_intervals(context, 0), ","), "-12,0,-24,12,19", "a custom interval resends")
  params:set("v1_intervals", 1)
  assert_equal(last_grain(context, 0, "intervalCount"), 0, "off -> intervalCount 0")
  -- a custom interval with another set chosen sends nothing new
  context.clear_engine_calls()
  params:set("v1_custom_interval_1", 5)
  assert_equal(#sent_grain(context, 0, "intervalCount"), 0, "not custom: no resend")
  -- the sync sends the set
  params:set("v4_intervals", option_index("v4_intervals", "octaves"))
  context.clear_engine_calls()
  toggle_voice(4)
  assert_equal(table.concat(sent_intervals(context, 3), ","), "-12,0,12", "sent when the voice starts")
end)

test("chord follows the scale's degrees", function()
  local context = load_strata()
  finish_startup(context)
  context.clear_engine_calls()
  params:set("v1_intervals", option_index("v1_intervals", "chord"))
  assert_equal(table.concat(sent_intervals(context, 0), ","), "0,4,7,11", "scale off: 0, 4, 7, 11")
  params:set("scale", option_index("scale", "Natural Minor"))
  assert_equal(table.concat(sent_intervals(context, 0), ","), "0,3,7,10", "minor: 0, 3, 7, 10")
  params:set("scale", option_index("scale", "Major"))
  assert_equal(table.concat(sent_intervals(context, 0), ","), "0,4,7,11", "major")
  params:set("scale", option_index("scale", "Major Pentatonic"))
  assert_equal(table.concat(sent_intervals(context, 0), ","), "0,4,9,14", "pentatonic: its 1st, 3rd, 5th and 7th")
  params:set("root", option_index("root", "D"))
  assert_equal(table.concat(sent_intervals(context, 0), ","), "0,4,9,14", "from the root: the root changes nothing")
end)

test("a quantized freq moves by scale tones on slow encoder and arc turns", function()
  local context = load_strata()
  finish_startup(context)
  params:set("scale", option_index("scale", "Major"))
  params:set("root", 1)
  params:set("v1_quantize", 1)
  params:set("v1_freq", 440)
  assert_near(params:get("v1_freq"), 440, 1e-6, "A4 is in C major")
  local low, high = param_range("v1_freq")
  local octaves = math.log(high / low) / math.log(2)
  -- one detent moves the raw value one quantum, one arc tick 1/ARC_TICKS_PER_SWEEP
  local cases = {
    { name = "E3", step = params:lookup_param("v1_freq").controlspec.quantum * 12 * octaves, turns = 30,
      turn = function(d) enc_param_delta(3, "v1_freq", d) end },
    { name = "arc", step = 12 * octaves / local_value("UI_PAGES").ARC_TICKS_PER_SWEEP, turns = 300,
      turn = function(d) arc_sweep_param("v1_freq", d) end },
  }
  for _, case in ipairs(cases) do
    params:set("v1_freq", 300); params:set("v1_freq", 440)  -- a fresh start on A4
    local start = 69
    local travel, previous_note, first_change = 0, 69, nil
    for _, direction in ipairs({ 1, -1 }) do
      for _ = 1, case.turns do
        case.turn(direction)
        travel = travel + direction * case.step
        local freq = params:get("v1_freq")
        local note = note_of(freq)
        local rounded = math.floor(note + 0.5)
        assert_near(note, rounded, 1e-6, case.name .. ": every value is a whole note (" .. freq .. " Hz)")
        assert_true(in_c_major(rounded), case.name .. ": every value is a C major tone (note " .. rounded .. ")")
        assert_equal(rounded, nearest_c_major(start + travel),
          case.name .. ": the tone nearest the travel (" .. string.format("%.3f", start + travel) .. ")")
        assert_true(math.abs(c_major_step(rounded) - c_major_step(previous_note)) <= 1,
          case.name .. ": never skips a tone in one turn (" .. previous_note .. " -> " .. rounded .. ")")
        assert_near(local_value("S").voices[1].values.freq, freq, 1e-6, case.name .. ": stored as shown")
        if first_change == nil and rounded ~= 69 then first_change = math.abs(travel) end
        previous_note = rounded
      end
      if direction == 1 then
        assert_true(previous_note > 69 + 12, case.name .. ": a long turn up climbs past an octave (" .. previous_note .. ")")
      end
    end
    assert_true(first_change ~= nil and first_change <= 1 + case.step,
      case.name .. ": the value changes within one semitone of travel (" .. tostring(first_change) .. ")")
    assert_true(math.abs(previous_note - 69) <= 2, case.name .. ": turning back returns near the start")
  end
  -- the stored value never left the scale while turning (scaleNote too)
  assert_true(in_c_major(math.floor(local_value("S").lib.variation.scale_note(1) + 0.5)), "scaleNote on a tone")
end)

test("a set after a turn snaps the set value, not the turn's leftover", function()
  local context = load_strata()
  finish_startup(context)
  params:set("scale", option_index("scale", "Major"))
  params:set("v1_quantize", 1)
  params:set("v1_freq", 300); params:set("v1_freq", 440)
  for _ = 1, 3 do arc_sweep_param("v1_freq", 1) end
  assert_near(params:get("v1_freq"), 440, 1e-6, "three arc ticks (0.47 st) stay on A4")
  params:set("v1_freq", freq_of(64.3))
  assert_near(params:get("v1_freq"), freq_of(64), 1e-6, "note 64.3 set after the turn is E4, not F4")
  -- a turn of the largest encoder delta (5 detents) still counts as a turn
  params:set("v1_freq", 300); params:set("v1_freq", 440)
  enc_param_delta(3, "v1_freq", 1)                -- shadow 69.8: A4
  assert_near(params:get("v1_freq"), 440, 1e-6)
  enc_param_delta(3, "v1_freq", 5)                -- shadow 73.8: D5, not 73.0 + the jump's own snap
  assert_near(params:get("v1_freq"), freq_of(74), 1e-6, "a 5-detent turn keeps the shadow")
end)

-- #318: only a turn moves the shadow. A set near the stored value (a scene
-- fade step, a mapped CC, a script's set) used to be taken for a turn, and
-- the stored tone then moved against the direction of travel
test("a scene fade of a quantized freq moves one way, tone by tone", function()
  for _, case in ipairs({ { scale = nil, from = 60, to = 62 }, { scale = "Major", from = 60, to = 72 },
    { scale = "Major", from = 72, to = 60 } }) do
    local name = (case.scale or "chromatic") .. " " .. case.from .. " to " .. case.to .. ": "
    local context = load_strata(); finish_startup(context)
    assert_true(local_value("S").voices[1].active, "voice 1 runs, so the engine hears the fade")
    if case.scale then params:set("scale", option_index("scale", case.scale)) end
    params:set("v1_quantize", 1)
    params:set("v1_freq", freq_of(case.to))
    capture_scene(1)
    params:set("v1_freq", freq_of(case.from))
    context.clear_engine_calls()
    recall_scene(1, 20)  -- 20 steps of 1 s; the first runs at once
    local direction = case.to > case.from and 1 or -1
    local previous = case.from
    for step = 1, 20 do
      local note = math.floor(note_of(params:get("v1_freq")) + 0.5)
      assert_true((note - previous) * direction >= 0,
        name .. "step " .. step .. " never moves against the fade (" .. previous .. " -> " .. note .. ")")
      if case.scale then assert_true(in_c_major(note), name .. "step " .. step .. " is a scale tone") end
      previous = note
      wake(context, "scene_transition_clock")
    end
    assert_equal(local_value("scene_transition_active"), false, name .. "the fade landed")
    assert_near(params:get("v1_freq"), freq_of(case.to), 1e-6, name .. "the fade lands on the scene's tone")
    local sent, heard = case.from, 0
    for _, call in ipairs(context.calls_named("setVoiceParam")) do
      if call.args[1] == 0 and call.args[2] == "freq" then
        local note = math.floor(note_of(call.args[3]) + 0.5)
        assert_true((note - sent) * direction >= 0, name .. "the engine never hears a step back (" .. sent .. " -> " .. note .. ")")
        sent, heard = note, heard + 1
      end
    end
    assert_true(heard > 0, name .. "the engine heard the fade")
    assert_equal(sent, case.to, name .. "and ends on the scene's tone")
  end
end)

test("a mapped CC's sweep and a set near the stored freq snap their own value", function()
  local context = load_strata(); finish_startup(context)
  params:set("scale", option_index("scale", "Major"))
  params:set("v1_quantize", 1)
  -- norns' PARAMS > MAP sets a control with params:set_raw, 1/127 of the range per CC step
  params:set("v1_freq", 300); params:set("v1_freq", 440)
  local raw, previous = params:get_raw("v1_freq"), 69
  local spec = params:lookup_param("v1_freq").controlspec
  for step = 1, 32 do
    params:set_raw("v1_freq", raw + step / 127)
    local note = math.floor(note_of(params:get("v1_freq")) + 0.5)
    assert_true(note >= previous, "CC step " .. step .. " never moves down (" .. previous .. " -> " .. note .. ")")
    assert_equal(note, nearest_c_major(note_of(spec:map(raw + step / 127))),
      "CC step " .. step .. " is the tone nearest its own value")
    previous = note
  end
  -- a set within a turn's reach of the stored value, after a turn left an offset
  for _, case in ipairs({ { set = 67.9, tone = 67, name = "G4" }, { set = 70.3, tone = 71, name = "B4" } }) do
    params:set("v1_freq", 300); params:set("v1_freq", 440)
    for _ = 1, 3 do arc_sweep_param("v1_freq", 1) end  -- 0.47 st of travel: still A4
    assert_near(params:get("v1_freq"), 440, 1e-6, "three arc ticks stay on A4")
    params:set("v1_freq", freq_of(case.set))
    assert_near(params:get("v1_freq"), freq_of(case.tone), 1e-6,
      "note " .. case.set .. " set after the turn is " .. case.name .. ", the tone nearest it")
  end
  assert_equal(local_value("S").turning_param, nil, "no turn is left marked")
end)

test("the PARAMS menu's own delta turns a quantized freq by scale tones", function()
  local context = load_strata(); finish_startup(context)
  params:set("scale", option_index("scale", "Major"))
  params:set("v1_quantize", 1)
  params:set("v1_freq", 300); params:set("v1_freq", freq_of(60))  -- C4: the next tone is two semitones up
  -- norns' menu turns E3 with the param's own delta (core/menu/params.lua's delta_value)
  local param = params:lookup_param("v1_freq")
  local previous = 60
  for _ = 1, 12 do
    param:delta(1)
    local note = math.floor(note_of(params:get("v1_freq")) + 0.5)
    assert_true(in_c_major(note) and note >= previous, "a detent never leaves the scale or steps back")
    assert_true(c_major_step(note) - c_major_step(previous) <= 1, "nor skips a tone")
    previous = note
  end
  assert_true(previous >= 67, "twelve detents (9.6 semitones of travel) climb past G4 (" .. previous .. ")")
  params:set("v1_freq", 300); params:set("v1_freq", freq_of(60))
  for _ = 1, 3 do params:delta("v1_freq", 1) end
  assert_true(params:get("v1_freq") > freq_of(61), "params:delta is the same turn")
  assert_equal(local_value("S").turning_param, nil, "no turn is left marked")
end)

test("quantize snaps freq on all seven synth voices but never index, fold or the other main params", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  params:set("scale", option_index("scale", "Major"))
  for voice_idx = 1, S.constants.NUM_VOICES do
    local prefix = "v" .. voice_idx .. "_"
    params:set(prefix .. "freq", 450)
    assert_near(params:get(prefix .. "freq"), 450, 1e-6, prefix .. "freq unsnapped while quantize is off")
    params:set(prefix .. "quantize", 1)
    assert_near(params:get(prefix .. "freq"), 440, 1e-6, prefix .. "freq snaps when quantize turns on")
    params:set(prefix .. "freq", 290)
    assert_near(params:get(prefix .. "freq"), freq_of(62), 1e-6, prefix .. "freq 290 Hz snaps to D4")
    assert_near(S.voices[voice_idx].values.freq, freq_of(62), 1e-6, "stored snapped")
    local main_key = S.lib.types.of(voice_idx).main.key
    for _, key in ipairs(S.voices[voice_idx].param_order) do
      if key ~= "freq" then
        local id = prefix .. key
        local low, high = param_range(id)
        local value = low + (high - low) * 0.37
        params:set(id, value)
        assert_near(params:get(id), params:lookup_param(id).controlspec:map(params:lookup_param(id).controlspec:unmap(value)),
          1e-9, id .. " never snaps" .. (key == main_key and " (the main param)" or ""))
      end
    end
    params:set(prefix .. "quantize", 0)
    params:set(prefix .. "freq", 450)
    assert_near(params:get(prefix .. "freq"), 450, 1e-6, prefix .. "freq free again with quantize off")
  end
end)

test("a MIDI note snaps to the scale for a quantized voice only", function()
  local context = load_strata()
  finish_startup(context)
  params:set("scale", option_index("scale", "Major"))
  params:set("v1_quantize", 1)
  context.midi.send(1, { type = "note_on", note = 61, vel = 100, ch = 1 })
  assert_near(params:get("v1_freq"), freq_of(60), 1e-6, "C#4 on a quantized voice plays C4 (a tie goes down)")
  context.midi.send(1, { type = "note_off", note = 61, vel = 0, ch = 1 })  -- a held key would add a note (3.5)
  context.midi.send(1, { type = "note_on", note = 66, vel = 100, ch = 1 })
  assert_near(params:get("v1_freq"), freq_of(65), 1e-6, "F#4 plays F4")
  context.midi.send(1, { type = "note_off", note = 66, vel = 0, ch = 1 })
  context.midi.send(1, { type = "note_on", note = 64, vel = 100, ch = 1 })
  assert_near(params:get("v1_freq"), freq_of(64), 1e-6, "E4 stays E4")
  context.midi.send(1, { type = "note_on", note = 61, vel = 100, ch = 2 })
  assert_near(params:get("v2_freq"), freq_of(61), 1e-6, "an unquantized voice plays C#4")
  -- a buffer voice's rate follows the snapped note
  params:set("v3_source", 2)
  params:set("v3_quantize", 1)
  context.midi.send(1, { type = "note_on", note = 63, vel = 100, ch = 3 })
  assert_near(params:get("v3_buf_rate"), 2 ^ (2 / 12), 0.006, "D#4 on a quantized buffer voice reads at D4's rate (a 0.01 step)")
  params:set("root", option_index("root", "D#"))
  context.midi.send(1, { type = "note_on", note = 63, vel = 100, ch = 3 })
  assert_near(params:get("v3_buf_rate"), 2 ^ (3 / 12), 0.006, "in D# major, D#4 is a tone")
end)

test("scale and root are discrete scene globals that send setScale", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  context.clear_engine_calls()
  params:set("scale", option_index("scale", "Natural Minor"))
  local calls = context.calls_named("setScale")
  assert_equal(#calls, 1, "one setScale")
  -- minor: 0, 2, 3, 5, 7, 8, 10
  assert_equal(calls[1].args[1], 0); assert_equal(calls[1].args[2], 1 + 4 + 8 + 32 + 128 + 256 + 1024)
  params:set("root", option_index("root", "D"))
  calls = context.calls_named("setScale")
  assert_equal(calls[#calls].args[1], 2, "root D is 2"); assert_equal(calls[#calls].args[2], 1453)
  params:set("scale", 1)
  calls = context.calls_named("setScale")
  assert_equal(calls[#calls].args[1], 2); assert_equal(calls[#calls].args[2], 4095, "off is the chromatic mask")
  -- discrete scene fields: a fade switches them at its end
  local fields = {}
  for _, global in ipairs(S.SCENE_GLOBAL_PARAMS) do fields[global.id] = global end
  assert_true(fields.scale and not fields.scale.continuous and fields.scale.default == 1, "scale: discrete, off")
  assert_true(fields.root and not fields.root.continuous and fields.root.default == 1, "root: discrete, C")
  params:set("scale", option_index("scale", "Dorian")); params:set("root", option_index("root", "F"))
  capture_scene(1)
  assert_equal(S.scenes[1].data.scale, option_index("scale", "Dorian"))
  assert_equal(S.scenes[1].data.root, option_index("root", "F"))
  params:set("scale", 1); params:set("root", 1)
  recall_scene(1, 4); wake(context, "scene_transition_clock")
  assert_equal(params:get("scale"), 1, "midway the scale has not switched")
  context.clock.run_for(5)
  assert_equal(params:get("scale"), option_index("scale", "Dorian"), "the fade's end sets the scale")
  assert_equal(params:get("root"), option_index("root", "F"), "and the root")
  calls = context.calls_named("setScale")
  assert_equal(calls[#calls].args[1], 5, "root F is 5")
end)

-- 3.7 (design §4.3): a buffer voice's reference is its file's key when
-- set (S.lib.samples.scale_reference), and every voice sync sends rootNote
-- (S.lib.samples.rate_root) beside scaleNote
test("a buffer voice's scaleNote is its file's key, and every sync sends rootNote", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  load_buffer(1, "/tmp/keyed.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  context.clear_engine_calls()
  params:set("v1_source", 2)  -- a running voice: a full sync
  assert_near(last_grain(context, 0, "scaleNote"), 60, 1e-9, "no key: root C + 60")
  assert_equal(last_grain(context, 0, "rootNote"), 60, "no key: 60")
  S.lib.samples.set(1, "key", 57)
  assert_near(S.lib.variation.scale_note(1), 57, 1e-9, "the key")
  context.clear_engine_calls()
  params:set("root", option_index("root", "D"))
  assert_near(last_grain(context, 0, "scaleNote"), 57, 1e-9, "a root change leaves the key")
  toggle_voice(1); context.clear_engine_calls(); toggle_voice(1)
  assert_near(last_grain(context, 0, "scaleNote"), 57, 1e-9, "a start's sync")
  assert_equal(last_grain(context, 0, "rootNote"), 57)
  -- a synth voice's sync sends 60
  context.clear_engine_calls()
  params:set("v1_source", S.constants.SOURCE_SYNTH)
  assert_equal(last_grain(context, 0, "rootNote"), 60, "a synth voice")
end)

-- X22, fix round 2: scaleNote is a continuous send when the freq it
-- follows is (a morph, a macro, a gesture, a transition: deferrable): it
-- goes through the send budget, counted, and with the window full it waits
-- there with the newest note, never straight to the gate (before: 22.5 a
-- second under a morph, uncounted). A hand edit's still goes at once,
-- counted
test("scaleNote goes through the send budget: counted, and under deferrable writes it waits with the newest note when the window is full (X22 round 2)", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  local sync = S.lib.engine_sync
  assert_true(S.voices[1].active, "voice 1 runs")
  -- a hand edit: at once, counted
  local window = S.constants.ENGINE_BUDGET.window_seconds
  context.clock.run_for(window - util.time() % window + window / 2)
  local before = sync.budget_state().sent
  context.clear_engine_calls()
  params:set("v1_freq", 220)
  assert_near(last_grain(context, 0, "scaleNote"), 57, 1e-9, "a hand edit's scaleNote at once")
  assert_true(sync.budget_state().sent - before >= 2, "counted with the freq: " .. (sync.budget_state().sent - before))
  -- the window full, deferrable writes: the freq and its scaleNote wait
  context.clock.run_for(window)
  sync.count_sends(S.constants.ENGINE_BUDGET.messages_per_window)
  context.clear_engine_calls()
  sync.deferrable(function() params:set("v1_freq", 440) end)
  sync.deferrable(function() params:set("v1_freq", 880) end)
  assert_equal(#sent_grain(context, 0, "scaleNote"), 0, "scaleNote waits in the budget")
  assert_true(sync.budget_state().pending >= 2, "beside the freq: " .. sync.budget_state().pending)
  context.clock.run_for(4 * window)
  local notes = sent_grain(context, 0, "scaleNote")
  assert_equal(#notes, 1, "sent once")
  assert_near(notes[1], 81, 1e-9, "the newest: 880 Hz is note 81")
end)

test("a registered scale_note param and the grain pitch reference keep separate pending sends", function()
  local context = load_strata({before_init = function()
    local S = local_value("S")
    local record = {name = "probe", count = 1, grain_keys = {scale_note = "posSpread"}}
    function record.add(voice_idx)
      S.lib.params_setup.add_voice_param(voice_idx, record, "scale_note",
        {type = "control", name = "spread probe", controlspec = controlspec.new(0, 1, "lin", 0.01, 0)})
    end
    S.register_voice_params(record)
  end})
  finish_startup(context)
  local S = local_value("S")
  local sync = S.lib.engine_sync
  context.clear_engine_calls()
  sync.count_sends(S.constants.ENGINE_BUDGET.messages_per_window)
  sync.deferrable(function()
    params:set("v1_freq", freq_of(69))
    params:set("v1_scale_note", 0.25)
  end)
  context.clock.run_for(0.2)
  local notes = sent_grain(context, 0, "scaleNote")
  assert_equal(#notes, 1, "the reference has its own sender")
  assert_near(notes[1], 69, 1e-6)
  local spread = sent_grain(context, 0, "posSpread")
  assert_equal(#spread, 1, "the extension has its own sender")
  assert_near(spread[1], 0.25, 1e-6)
end)

-- A full sync replaces voice 1's pending A4 with the E4 it will play.
-- Voice 2 continues without a sync and must still deliver its last edit.
for _, operation in ipairs({"restart", "full sync"}) do
  test("a voice " .. operation .. " supersedes only its own pending scaleNote", function()
    local context = load_strata({paced_engine = true})
    finish_startup(context)
    local S = local_value("S")
    local sync = S.lib.engine_sync
    if not S.voices[2].active then toggle_voice(2) end
    params:set("v1_quantize", 1)
    context.clock.run_for(1)
    context.clear_engine_calls()
    sync.count_sends(S.constants.ENGINE_BUDGET.messages_per_window)
    sync.deferrable(function()
      params:set("v1_freq", freq_of(69))
      params:set("v2_freq", freq_of(65))
      params:set("v2_freq", freq_of(67))
    end)
    assert_equal(#sent_grain(context, 0, "scaleNote"), 0, "A4 waits")
    assert_equal(#sent_grain(context, 1, "scaleNote"), 0, "voice 2 waits")
    if operation == "restart" then
      toggle_voice(1)
      params:set("v1_freq", freq_of(64))
      toggle_voice(1)
    else
      sync.set_base_override("v1_freq", freq_of(64)) -- a sequencer note
      sync_voice_values_to_engine(1)
    end
    context.clock.run_for(0.2)
    assert_equal(sync.budget_state().pending, 0, "the modulation window drained")
    assert_equal(S.lib.engine_gate.waiting(), 0, "the engine gate drained")
    assert_near(last_grain(context, 0, "scaleNote"), 64, 1e-6, "the final reference is E4")
    local other = sent_grain(context, 1, "scaleNote")
    assert_equal(#other, 1, "voice 2's edits coalesced")
    assert_near(other[1], 67, 1e-6, "voice 2 kept its latest edit")
  end)
end

test("scaleNote follows a freq change, a root change, a quantize change and a source change", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  assert_true(S.voices[1].active, "voice 1 runs")
  context.clear_engine_calls()
  params:set("v1_freq", 220)
  assert_near(last_grain(context, 0, "scaleNote"), 57, 1e-9, "220 Hz is note 57")
  -- a buffer voice's reference is the root's C4 octave
  params:set("v1_source", 2)
  assert_near(last_grain(context, 0, "scaleNote"), 60, 1e-9, "a buffer voice: root C + 60")
  context.clear_engine_calls()
  params:set("root", option_index("root", "D"))
  assert_near(last_grain(context, 0, "scaleNote"), 62, 1e-9, "root D on a buffer voice -> 62")
  params:set("v1_freq", 330)
  assert_near(last_grain(context, 0, "scaleNote"), 62, 1e-9, "a buffer voice's freq leaves it")
  context.clear_engine_calls()
  params:set("v1_source", S.constants.SOURCE_INPUT)
  assert_near(last_grain(context, 0, "scaleNote"), 62, 1e-9, "an input voice: root + 60")
  context.clear_engine_calls()
  params:set("v1_quantize", 1)
  assert_true(#sent_grain(context, 0, "scaleNote") >= 1, "quantize on resends it")
  params:set("v1_source", 1)
  assert_near(last_grain(context, 0, "scaleNote"), note_of(S.voices[1].values.freq), 1e-9, "back on the synth")
  -- the root change reaches every running voice
  toggle_voice(5)
  context.clear_engine_calls()
  params:set("root", option_index("root", "E"))
  assert_equal(#sent_grain(context, 4, "scaleNote"), 1, "voice 5 gets it too")
  assert_equal(#sent_grain(context, 2, "scaleNote"), 0, "a stopped voice gets nothing")
  -- an LFO on freq moves the sent frequency, never scaleNote
  context.clear_engine_calls()
  local dest
  for index, destination in ipairs(S.LFO_DESTINATIONS) do
    if destination.label == "v1 main" then dest = index end  -- the Resonator's main param is freq
  end
  assert_true(dest ~= nil, "v1 main is an LFO destination")
  do
    local_value("S").lib.matrix.set_home(1, local_value("S").lib.lfos.destination_id(dest))
    params:set("strata_lfo1_shape", 3); params:set("strata_lfo1_rate", 10)   -- a 10 Hz square: up, down, up
    params:set("strata_lfo1_depth", 100); params:set("strata_lfo1", 1)
    context.clock.run_for(0.25)
    assert_true(#context.calls_named("setVoiceParam") > 0, "the LFO moved freq")
    assert_equal(#sent_grain(context, 0, "scaleNote"), 0, "but no scaleNote")
  end
end)

test("variation fields round-trip through a scene", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  local values = {
    reverse = 40, pitch_jitter = 5.5, pan_jitter = 0.7, size_jitter = 0.3, intervals = 5, interval_prob = 60,
    quantize = 1, custom_interval_1 = -24, custom_interval_2 = -3, custom_interval_3 = 2, custom_interval_4 = 17,
    custom_interval_5 = 24,
  }
  for voice_idx = 1, S.constants.NUM_VOICES do
    for key, value in pairs(values) do params:set("v" .. voice_idx .. "_" .. key, value) end
  end
  params:set("scale", option_index("scale", "Lydian")); params:set("root", option_index("root", "G"))
  capture_scene(1)
  local captured_freq = {}
  for voice_idx = 1, S.constants.NUM_VOICES do captured_freq[voice_idx] = params:get("v" .. voice_idx .. "_freq") end
  for voice_idx = 1, S.constants.NUM_VOICES do
    for key, default in pairs(VARIATION_DEFAULTS) do params:set("v" .. voice_idx .. "_" .. key, default) end
    params:set("v" .. voice_idx .. "_freq", 123.4)
  end
  params:set("scale", 1); params:set("root", 1)
  recall_scene_instant(1)
  for voice_idx = 1, S.constants.NUM_VOICES do
    for key, value in pairs(values) do
      local id = "v" .. voice_idx .. "_" .. key
      assert_near(params:get(id), value, 1e-9, id .. " recalled")
      assert_near(S.voices[voice_idx].values[key], value, 1e-9, id .. " stored")
    end
    assert_near(params:get("v" .. voice_idx .. "_freq"), captured_freq[voice_idx], 1e-6, "freq recalled exactly")
  end
  assert_equal(params:get("scale"), option_index("scale", "Lydian")); assert_equal(params:get("root"), option_index("root", "G"))
  -- the discrete ones are discrete, the rest crossfade
  local record
  for _, each in ipairs(S.registry.voice_params) do if each.name == "variation" then record = each end end
  assert_equal(record.count, 12)
  for _, key in ipairs({ "intervals", "quantize", "custom_interval_1", "custom_interval_5" }) do
    assert_true(record.discrete[key] ~= nil, key .. " is discrete")
  end
  for _, key in ipairs({ "reverse", "pitch_jitter", "pan_jitter", "size_jitter", "interval_prob" }) do
    assert_true(record.discrete[key] == nil, key .. " crossfades")
  end
  for key, default in pairs(VARIATION_DEFAULTS) do
    assert_equal(record.scene_defaults[key], default, key .. "'s migration default is 3.1's sound")
  end
  assert_true(validate_scene(S.scenes[1]), "the scene validates")
end)

test("the custom interval rows show only for the custom set, in a variation section", function()
  load_strata()
  local S = local_value("S")
  local function row_keys(voice_idx)
    local keys = {}
    for _, row in ipairs(voice_page_rows(voice_idx)) do
      if row.section == "variation" and row.param_id then table.insert(keys, (row.param_id:gsub("^v%d+_", ""))) end
    end
    return table.concat(keys, " ")
  end
  for voice_idx = 1, S.constants.NUM_VOICES do
    for _, source in ipairs({ S.constants.SOURCE_SYNTH, 2, S.constants.SOURCE_INPUT }) do
      params:set("v" .. voice_idx .. "_source", source)
      params:set("v" .. voice_idx .. "_intervals", 1)
      assert_equal(row_keys(voice_idx), "reverse pitch_jitter pan_jitter size_jitter intervals interval_prob quantize",
        "voice " .. voice_idx .. " without custom")
      params:set("v" .. voice_idx .. "_intervals", 5)
      assert_equal(row_keys(voice_idx), "reverse pitch_jitter pan_jitter size_jitter intervals interval_prob "
        .. "custom_interval_1 custom_interval_2 custom_interval_3 custom_interval_4 custom_interval_5 quantize",
        "voice " .. voice_idx .. " with custom")
    end
  end
  -- the record's layout states draw every voice with the custom rows
  local record
  for _, each in ipairs(S.registry.voice_params) do if each.name == "variation" then record = each end end
  assert_true(#record.layout_states >= S.constants.NUM_VOICES, "a layout state per voice")
end)

test("the variation rows lay out on VOICE", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  local record
  for _, each in ipairs(S.registry.voice_params) do if each.name == "variation" then record = each end end
  h.show_page("VOICE")
  for _, state in ipairs(record.layout_states) do
    state.setup(context)
    for _, alt in ipairs({ 0, 1 }) do
      key(1, alt); redraw()
      h.assert_screen_layout(context, "VOICE " .. state.name .. (alt == 1 and " with ALT" or ""))
    end
    key(1, 0)
  end
end)

test("randomize and mutation leave variation alone; the faders show the jitters", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  local values = { reverse = 12, pitch_jitter = 3, pan_jitter = 0.25, size_jitter = 0.5, intervals = 3,
    interval_prob = 70, custom_interval_2 = 5 }
  for voice_idx = 1, S.constants.NUM_VOICES do
    for key, value in pairs(values) do params:set("v" .. voice_idx .. "_" .. key, value) end
  end
  params:set("mutation_probability", 1); params:set("mutation_amount", 1)
  math.randomseed(11)
  for voice_idx = 1, S.constants.NUM_VOICES do randomize_voice(voice_idx) end
  for _ = 1, 20 do gentle_mutate() end
  for _ = 1, 20 do drift_update() end
  for voice_idx = 1, S.constants.NUM_VOICES do
    for key, value in pairs(values) do
      assert_near(params:get("v" .. voice_idx .. "_" .. key), value, 1e-9, "voice " .. voice_idx .. " " .. key .. " untouched")
    end
    -- the fader pages show the three jitters (the groundwork before 3.8), no other variation param
    local jitters = { pitch_jitter = true, size_jitter = true, pan_jitter = true }
    local shown = {}
    for _, param_id in ipairs(fader_param_ids(voice_idx)) do
      for key in pairs(VARIATION_DEFAULTS) do
        if param_id == "v" .. voice_idx .. "_" .. key then
          assert_true(jitters[key], param_id .. " is a jitter")
          shown[#shown + 1] = key
        end
      end
    end
    assert_equal(table.concat(shown, ","), "pitch_jitter,size_jitter,pan_jitter", "voice " .. voice_idx .. "'s jitters")
  end
  assert_equal(params:get("scale"), 1); assert_equal(params:get("root"), 1)
end)

-- #557: a press of ALT+K2 on VOICE's variation section draws these keys
-- (the record's randomize), each uniform over its range; the interval set,
-- the custom intervals and quantize are kept (they set the pitch content)
test("variation's randomize draws reverse, the jitters and interval prob, uniform in their ranges (#557)", function()
  local context = load_strata()
  finish_startup(context)
  local record
  for _, each in ipairs(local_value("S").registry.voice_params) do
    if each.name == "variation" then record = each end
  end
  local ranges = { reverse = { 0, 50 }, pitch_jitter = { 0, 6 }, pan_jitter = { 0, 0.5 }, size_jitter = { 0, 0.5 },
    interval_prob = { 0, 100 } }
  local keys = {}
  for key in pairs(record.randomize) do keys[#keys + 1] = key end
  table.sort(keys)
  assert_equal(table.concat(keys, ","), "interval_prob,pan_jitter,pitch_jitter,reverse,size_jitter",
    "the drawn keys: never intervals, the custom intervals or quantize")
  math.randomseed(21)
  for key, range in pairs(ranges) do
    local low, high, below_middle = math.huge, -math.huge, 0
    for _ = 1, 400 do
      local value = record.randomize[key](2)
      low, high = math.min(low, value), math.max(high, value)
      if value < (range[1] + range[2]) / 2 then below_middle = below_middle + 1 end
    end
    local span = range[2] - range[1]
    assert_true(low >= range[1] and high <= range[2], key .. " draws " .. low .. "-" .. high .. " within its range")
    assert_true(low < range[1] + span * 0.05 and high > range[2] - span * 0.05, key .. " spans its range")
    assert_true(below_middle > 160 and below_middle < 240, key .. " is uniform (" .. below_middle .. " of 400 below the middle)")
  end
end)


-- norns reads a PSET in file order, which is the params' order: a voice's
-- quantize must come before its freq, or the filter of the quantize still
-- in force would snap (or leave) the PSET's pitch (#125)
test("a PSET whose quantize differs from the current value loads the voice's exact stored pitch", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  local pset_path = context.data_dir .. "strata-02.pset"
  if not S.voices[1].active then toggle_voice(1) end
  assert_true(S.voices[1].active, "voice 1 runs")
  -- saved: quantize off and a pitch between tones on every voice
  for voice_idx = 1, S.constants.NUM_VOICES do params:set("v" .. voice_idx .. "_freq", 450) end
  params:write(pset_path)
  -- now: C major, quantize on (every freq snapped to A4)
  params:set("scale", option_index("scale", "Major"))
  for voice_idx = 1, S.constants.NUM_VOICES do params:set("v" .. voice_idx .. "_quantize", 1) end
  params:set("scale", 1)
  context.clear_engine_calls()
  params:read(pset_path)
  for voice_idx = 1, S.constants.NUM_VOICES do
    local prefix = "v" .. voice_idx .. "_"
    assert_equal(params:get(prefix .. "quantize"), 0, prefix .. "quantize off, as saved")
    assert_near(params:get(prefix .. "freq"), 450, 1e-9, prefix .. "freq 450 Hz, as saved (quantize on before)")
    assert_near(S.voices[voice_idx].values.freq, 450, 1e-9, prefix .. "freq stored as saved")
  end
  local sent = {}
  for _, call in ipairs(context.calls_named("setVoiceParam")) do
    if call.args[1] == 0 and call.args[2] == "freq" then table.insert(sent, call.args[3]) end
  end
  assert_near(sent[#sent], 450, 1e-9, "the running voice plays the saved pitch")

  -- saved: D major, quantize on, freq on a D major tone (C#5, not in C major)
  params:set("scale", option_index("scale", "Major")); params:set("root", 3)
  for voice_idx = 1, S.constants.NUM_VOICES do
    params:set("v" .. voice_idx .. "_quantize", 1); params:set("v" .. voice_idx .. "_freq", freq_of(73))
  end
  params:write(pset_path)
  -- now: C major, quantize off, a pitch between tones
  params:set("root", 1)
  for voice_idx = 1, S.constants.NUM_VOICES do
    params:set("v" .. voice_idx .. "_quantize", 0); params:set("v" .. voice_idx .. "_freq", 450)
  end
  params:read(pset_path)
  for voice_idx = 1, S.constants.NUM_VOICES do
    local prefix = "v" .. voice_idx .. "_"
    assert_equal(params:get(prefix .. "quantize"), 1, prefix .. "quantize on, as saved")
    assert_near(params:get(prefix .. "freq"), freq_of(73), 1e-9, prefix .. "freq C#5, as saved (quantize off before)")
  end
  assert_near(last_grain(context, 0, "scaleNote"), 73, 1e-9, "scaleNote follows the saved pitch")
end)


-- A scale or root change moves a quantized voice's stored freq onto the
-- new scale, so a PSET saved after it holds a tone and loads exactly
test("a scale or root change re-snaps a quantized freq, and a PSET saved after it loads exactly", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  params:set("scale", option_index("scale", "Major"))
  params:set("v1_quantize", 1); params:set("v2_quantize", 0)
  params:set("v1_freq", freq_of(64)); params:set("v2_freq", freq_of(64))       -- E4
  params:set("scale", option_index("scale", "Natural Minor"))
  assert_near(params:get("v1_freq"), freq_of(63), 1e-9, "E4 snaps to Eb4 in C minor (a tie goes down)")
  assert_near(S.voices[1].values.freq, freq_of(63), 1e-9, "stored snapped")
  assert_near(params:get("v2_freq"), freq_of(64), 1e-9, "a voice without quantize keeps E4")
  local pset_path = context.data_dir .. "strata-03.pset"
  params:write(pset_path)
  params:set("v1_freq", freq_of(67))                                            -- G4
  params:read(pset_path)
  assert_near(params:get("v1_freq"), freq_of(63), 1e-9, "the PSET loads its saved Eb4")
  -- a root change too: C minor to D minor moves Eb4 to D4 (a tie goes down)
  params:set("root", 3)
  assert_near(params:get("v1_freq"), freq_of(62), 1e-9, "Eb4 snaps to D4 in D minor")
  -- a scene recall's values stand as saved (D4 is not in C# minor); a hand
  -- change during a fade snaps (3.9, #867: the next test)
  S.scene_recall_in_progress = true
  params:set("root", 2)
  S.scene_recall_in_progress = false
  assert_near(params:get("v1_freq"), freq_of(62), 1e-9, "no re-snap during a scene recall")
end)

-- 3.9 (#867): a fade runs for up to 30 s, and a scale change made by hand
-- meanwhile is a hand edit: the quantized freqs snap to it, as when idle
test("a scale change during a fade snaps quantized freqs", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("scale", option_index("scale", "Major"))
  params:set("v1_quantize", 1)
  params:set("v1_freq", freq_of(64))                                            -- E4
  params:set("reverb_mix", 0.6); capture_scene(2)
  params:set("reverb_mix", 0.2); capture_scene(1)
  recall_scene(2, 4); context.clock.run_for(0.3)
  assert_true(S.scene_transition_active, "a fade runs")
  params:set("scale", option_index("scale", "Natural Minor"))
  assert_near(params:get("v1_freq"), freq_of(63), 1e-9, "E4 snaps to Eb4 in C minor, as when idle")
  assert_near(S.voices[1].values.freq, freq_of(63), 1e-9, "stored snapped")
  cancel_scene_transition()
end)

-- #412: what the review's mutations of lib/variation.lua survived
test("a scene saved with quantize off recalls its pitch between tones exactly while the voice quantizes (#412)", function()
  local context = load_strata(); finish_startup(context)
  params:set("scale", option_index("scale", "Major"))
  params:set("v1_freq", 450)                                -- between A4 and B4, quantize off
  capture_scene(1)
  params:set("v1_quantize", 1)
  assert_near(params:get("v1_freq"), 440, 1e-6, "quantize on snaps the freq to A4")
  recall_scene(1, 0)
  assert_near(params:get("v1_freq"), 450, 1e-6, "the recall sets 450 Hz as saved, before the scene's quantize")
  assert_equal(params:get("v1_quantize"), 0, "and the scene's quantize")
end)

test("a MIDI note two semitones from a voice left mid-turn plays that note (#412)", function()
  local context = load_strata(); finish_startup(context)
  params:set("scale", option_index("scale", "Major"))
  params:set("v1_quantize", 1)
  params:set("v1_freq", 300); params:set("v1_freq", 440)
  enc_param_delta(3, "v1_freq", 1)                          -- 0.8 st of travel: still A4
  assert_near(params:get("v1_freq"), 440, 1e-6, "one detent stays on A4")
  context.midi.send(1, { type = "note_on", note = 71, vel = 100, ch = 1 })
  assert_near(params:get("v1_freq"), freq_of(71), 1e-6, "B4 plays B4, not the turn's leftover plus two semitones")
end)

test("a freq stored behind the filter's back between two turns restarts the shadow (#412)", function()
  local context = load_strata(); finish_startup(context)
  params:set("scale", option_index("scale", "Major"))
  params:set("v1_quantize", 1)
  params:set("v1_freq", 300); params:set("v1_freq", 440)
  enc_param_delta(3, "v1_freq", 1)                          -- the shadow at 69.8: A4
  -- a path that skips the filter changed the stored freq (the stored value
  -- is then not what the filter last returned)
  local_value("S").voices[1].values.freq = freq_of(64)
  enc_param_delta(3, "v1_freq", 1)                          -- from the param's A4: 69.8 again
  assert_near(params:get("v1_freq"), 440, 1e-6, "the turn starts again from its own value: A4, not E5")
end)

test("a quantized freq turned past the top of its range comes back down at once (#412)", function()
  local context = load_strata(); finish_startup(context)
  params:set("scale", option_index("scale", "Major"))
  params:set("v1_quantize", 1)
  params:set("v1_freq", freq_of(95))                        -- B6, the top tone below 2000 Hz
  assert_near(params:get("v1_freq"), freq_of(95), 1e-6, "B6")
  for _ = 1, 20 do enc_param_delta(3, "v1_freq", 1) end      -- pushing past the top
  assert_near(params:get("v1_freq"), freq_of(95), 1e-6, "the top tone holds")
  enc_param_delta(3, "v1_freq", -1)
  enc_param_delta(3, "v1_freq", -1)                         -- 1.6 st down from the top
  assert_near(params:get("v1_freq"), freq_of(93), 1e-6, "two detents down reach A6: the shadow stopped at the top")
end)

test("an interval set change on a stopped voice sends nothing (#412)", function()
  local context = load_strata(); finish_startup(context)
  assert_true(not local_value("S").voices[3].active, "voice 3 is stopped")
  context.clear_engine_calls()
  params:set("v3_intervals", local_value("S").lib.variation.VARIATION.set_index.fifths)
  assert_equal(#sent_grain(context, 2, "intervalCount"), 0, "no intervalCount for a stopped voice")
  assert_equal(#sent_grain(context, 2, "interval1"), 0, "nor any interval")
  toggle_voice(3)
  assert_equal(table.concat(sent_intervals(context, 2), ","), "-12,-5,0,7,12", "its start sends the set")
end)

-- 3.5 (design §2.4): while a synth voice is frozen its scaleNote is its
-- freeze reference (S.lib.notes.freeze_reference), whatever freq is passed
test("a frozen synth voice's scaleNote is its freeze reference, whatever freq", function()
  local context = load_strata(); finish_startup(context)
  local variation = local_value("S").lib.variation
  params:set("v1_freq", 440)
  params:set("v1_freeze", 1)
  assert_near(variation.scale_note(1, 880), 69, 1e-9, "the reference, not 880 Hz's 81")
  assert_near(variation.scale_note(1), 69, 1e-9, "nor the stored freq's")
  context.clear_engine_calls()
  params:set("v1_freq", 220)
  assert_near(last_grain(context, 0, "scaleNote"), 69, 1e-9, "a freq change resends the reference")
  toggle_voice(1); toggle_voice(1)
  assert_near(last_grain(context, 0, "scaleNote"), 57, 1e-9, "a start takes a fresh reference: the freq's then")
  params:set("v1_freq", 330)
  assert_near(last_grain(context, 0, "scaleNote"), 57, 1e-9, "which a freq change leaves")
  params:set("v1_freeze", 0)
  assert_near(variation.scale_note(1, 880), 81, 1e-9, "unfrozen: the freq's note")
  assert_near(last_grain(context, 0, "scaleNote"), note_of(330), 1e-9, "the unfreeze resends the stored freq's")
end)

-- 3.8 (design §6): the tuning reaches every site ---------------------------

local function select_tuning(name)
  local tuning = local_value("lib").tuning
  for _, entry in ipairs(tuning.built_ins()) do
    if entry.name == name then return tuning.select(entry) end
  end
  error("no built-in tuning " .. name)
end

test("a MIDI key in 19 equal plays its degree", function()
  local context = load_strata()
  finish_startup(context)
  select_tuning("19 equal")
  context.midi.send(1, { type = "note_on", note = 61, vel = 100, ch = 1 })
  assert_near(params:get("v1_freq"), freq_of(60 + 12 / 19), 1e-3, "key 61 is one 19th of an octave above C4")
  context.midi.send(1, { type = "note_off", note = 61, vel = 0, ch = 1 })
  -- a key that is no tone of its scale snaps on a quantized voice: in ji
  -- normal key 61 is 60 + 1.1173, out of C major; the nearest major tone
  -- is the just D (62.0391, 9/8 above C), not C. A buffer voice shows it (a
  -- synth voice's freq filter would snap the freq anyway)
  select_tuning("ji normal")
  params:set("scale", option_index("scale", "Major"))
  params:set("v3_source", 2)
  params:set("v3_quantize", 1)
  context.midi.send(1, { type = "note_on", note = 61, vel = 100, ch = 3 })
  assert_near(params:get("v3_buf_rate"), 9 / 8, 0.006, "ji normal, C major: key 61 reads at the just D's rate (a 0.01 step)")
end)

test("a quantized freq in a dense tuning moves about one tone a detent", function()
  local context = load_strata()
  finish_startup(context)
  select_tuning("24 equal")
  params:set("v1_quantize", 1)
  params:set("v1_freq", 440)
  assert_near(note_of(params:get("v1_freq")), 69, 1e-6, "A4 is a tone of 24 equal")
  for detent = 1, 10 do
    enc_param_delta(3, "v1_freq", 1)
    assert_near(note_of(params:get("v1_freq")), 69 + detent / 2, 1e-4, "detent " .. detent .. ": a quarter tone each")
  end
  for detent = 1, 4 do
    enc_param_delta(3, "v1_freq", -1)
    assert_near(note_of(params:get("v1_freq")), 74 - detent / 2, 1e-4, "back down, detent " .. detent)
  end
end)

test("a tuning change snaps every quantized voice and resends every chord", function()
  local context = load_strata()
  finish_startup(context)
  params:set("v1_quantize", 1)
  params:set("v1_freq", freq_of(61))
  params:set("v2_intervals", option_index("v2_intervals", "chord"))
  if not local_value("S").voices[2].active then toggle_voice(2) end
  context.clear_engine_calls()
  select_tuning("19 equal")
  local steps = (note_of(params:get("v1_freq")) - 60) * 19 / 12
  assert_near(steps, math.floor(steps + 0.5), 1e-3, "voice 1's freq is a 19-EDO tone")
  assert_near(note_of(params:get("v1_freq")), 60 + 2 * 12 / 19, 1e-3, "the one nearest C#4")
  local chord = sent_intervals(context, 1)
  local expected = { 0, 6, 11, 17 }
  assert_equal(#chord, #expected, "the chord was resent: four tones")
  for index, steps_up in ipairs(expected) do
    assert_near(chord[index], steps_up * 12 / 19, 1e-3, "19 equal's chord: the tones nearest 0, 4, 7 and 11")
  end
end)

test("custom is the last scale and scale_mask holds it", function()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  local options = params:lookup_param("scale").options
  assert_equal(options[#options], "custom", "custom ends the options")
  assert_equal(#options, #require("musicutil").SCALES + 2, "after off and every musicutil scale")
  context.clear_engine_calls()
  params:set("scale_mask", 1453)
  assert_equal(#context.calls_named("setScale"), 0, "scale_mask sends nothing while the scale is not custom")
  params:set("scale", #options)
  local calls = context.calls_named("setScale")
  assert_equal(#calls, 1, "custom sends one setScale")
  assert_equal(calls[1].args[1], 0); assert_equal(calls[1].args[2], 1453, "with the mask")
  params:set("root", option_index("root", "D"))
  params:set("scale_mask", 2741)
  calls = context.calls_named("setScale")
  assert_equal(calls[#calls].args[1], 2, "root D"); assert_equal(calls[#calls].args[2], 2741, "a mask change sends while custom")
  assert_equal(S.lib.variation.scale_mask(), 2741, "scale_mask() reads it")
  local fields = {}
  for _, global in ipairs(S.SCENE_GLOBAL_PARAMS) do fields[global.id] = global end
  assert_true(fields.scale_mask and not fields.scale_mask.continuous and fields.scale_mask.default == 4095,
    "scale_mask: a discrete scene global, 4095")
  capture_scene(1)
  assert_equal(S.scenes[1].data.scale_mask, 2741, "a scene captures the mask")
  params:set("scale_mask", 4095)
  recall_scene(1, 4); wake(context, "scene_transition_clock")
  assert_equal(params:get("scale_mask"), 4095, "midway the mask has not switched")
  context.clock.run_for(5)
  assert_equal(params:get("scale_mask"), 2741, "the fade's end sets it")
end)

-- Fix round 1: a chord always holds its own note: its degrees are measured
-- from the lowest allowed tone
test("a custom scale without its root still chords from 0", function()
  local context = load_strata()
  finish_startup(context)
  context.clear_engine_calls()
  params:set("v1_intervals", option_index("v1_intervals", "chord"))
  params:set("scale_mask", 2 + 32 + 256)  -- C#, F, G#: the root out
  params:set("scale", #params:lookup_param("scale").options)
  assert_equal(table.concat(sent_intervals(context, 0), ","), "0,7,16", "measured from C#, the lowest tone")
end)

test("the chord set follows the tuning (ruling 40)", function()
  local context = load_strata()
  finish_startup(context)
  context.clear_engine_calls()
  params:set("v1_intervals", option_index("v1_intervals", "chord"))
  assert_equal(table.concat(sent_intervals(context, 0), ","), "0,4,7,11", "twelve equal, scale off: 0, 4, 7, 11")
  params:set("scale", option_index("scale", "Major Pentatonic"))
  assert_equal(table.concat(sent_intervals(context, 0), ","), "0,4,9,14", "Major Pentatonic: 0, 4, 9, 14")
  params:set("scale", option_index("scale", "Major"))
  select_tuning("ji normal")
  local chord = sent_intervals(context, 0)
  local just = { 0, 3.863137, 7.019550, 10.882687 }
  for index, semitones in ipairs(just) do
    assert_near(chord[index], semitones, 1e-3, "ji normal, C major: degree " .. (2 * index - 1) .. "'s just tone")
  end
end)

-- 3.8 (package 2b): the intervals sent are the arpeggiator's list
test("send_intervals sends the arpeggiator's list when it is on", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local V = S.lib.variation.VARIATION
  params:set("v1_intervals", V.set_index.fifths)
  local function sent()
    local values = {}
    for _, call in ipairs(context.calls_named("setGrainParam")) do
      local index = call.args[1] == 0 and call.args[2]:match("^interval(%d)$")
      if index and tonumber(index) <= 5 then values[tonumber(index)] = call.args[3] end
    end
    return table.concat(values, " ")
  end
  context.clear_engine_calls()
  S.lib.variation.send_intervals(1)
  assert_equal(sent(), "-12 -5 0 7 12", "off: the set as it is")
  params:set("v1_arp", S.lib.arp.ARP.mode_index.down)
  context.clear_engine_calls()
  S.lib.variation.send_intervals(1)
  assert_equal(sent(), "12 7 0 -5 -12", "down: the arpeggiator's order")
end)

end
