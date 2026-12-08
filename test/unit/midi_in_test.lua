-- test/unit/midi_in_test.lua
-- MIDI input: notes and chords through the allocator, velocity, the note
-- off modes (latch and release), pitchbend, pressure and MPE, the note tap,
-- the device param and hot-plug (lib/midi_in.lua)
-- Run alone: lua test/run.lua midi_in

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, find_upvalue, local_value = h.load_strata, h.find_upvalue, h.local_value
local next_frame, finish_startup, deep_copy = h.next_frame, h.finish_startup, h.deep_copy
local show_page, assert_screen_layout = h.show_page, h.assert_screen_layout

local function note_on(context, channel, note, velocity, port)
  context.midi.send(port or 1, { type = "note_on", note = note, vel = velocity or 100, ch = channel })
end

local function note_off(context, channel, note, port)
  context.midi.send(port or 1, { type = "note_off", note = note, vel = 0, ch = channel })
end

-- A key pressed and lifted: in latch mode its note keeps sounding
local function press(context, channel, note, velocity)
  note_on(context, channel, note, velocity)
  note_off(context, channel, note)
end

-- MIDI's key for a note: channel * 128 + note
local function key_of(channel, note) return channel * 128 + note end

-- The names of the engine calls since the last clear, those in only (a
-- set) if given, joined by ", "
local function call_names(context, only)
  local names = {}
  for _, call in ipairs(context.engine_calls) do
    if not only or only[call.name] then table.insert(names, call.name) end
  end
  return table.concat(names, ", ")
end

local function lfo_step(context, count)
  for _ = 1, count or 1 do context.clock.advance_until(local_value("S").lfo_clock) end
end

-- The noteExpression messages sent for voice's slot (Lua numbering) since
-- the last clear, each {bend, amp, position, size, main}
local function expressions(context, voice, slot)
  local list = {}
  for _, call in ipairs(context.calls_named("noteExpression")) do
    if call.args[1] == voice - 1 and call.args[2] == slot - 1 then
      table.insert(list, { bend = call.args[3], amp = call.args[4], position = call.args[5], size = call.args[6],
        main = call.args[7] })
    end
  end
  return list
end

local function option_index(param_id, name)
  for index, option in ipairs(params:lookup_param(param_id).options) do if option == name then return index end end
  error("no option " .. name .. " in " .. param_id)
end

local function freq_of(note) return 13.75 * 2 ^ ((note - 9) / 12) end

test("MIDI notes set pitch per source, start or retrigger the voice with velocity", function()
  local context = load_strata(); finish_startup(context)
  context.midi.send(1, { type = "note_on", note = 69, vel = 127, ch = 3 })   -- voice 3, off
  assert_near(params:get("v3_freq"), 440, 0.01); assert_true(local_value("voices")[3].active)
  local rt = context.calls_named("retrigger"); assert_equal(rt[#rt].args[1], 2); assert_near(rt[#rt].args[2], 1, 1e-9)
  params:set("v1_source", 2)
  context.midi.send(1, { type = "note_on", note = 72, vel = 64, ch = 1 })
  assert_near(params:get("v1_buf_rate"), 2, 1e-6); rt = context.calls_named("retrigger"); assert_near(rt[#rt].args[2], 64 / 127, 1e-9)
  params:set("v2_source", 10); context.midi.send(1, { type = "note_on", note = 50, vel = 100, ch = 2 })
  assert_near(params:get("v2_grain_pitch"), 2 ^ (-10 / 12), 1e-9, "an input voice's grain pitch")
  context.midi.send(1, { type = "note_on", note = 50, vel = 100, ch = 9 })  -- no voice: ignored
  params:set("v1_source", 1); params:set("midi_channel_mode", 2)        -- omni -> selected voice (1, synth again)
  context.midi.send(1, { type = "note_on", note = 57, vel = 100, ch = 9 })
  assert_near(params:get("v1_freq"), 220, 0.01)
end)

-- 3.7 (design §4.3): a buffer voice's note counts from its slot's file's
-- key (S.lib.samples.rate_root); unset, from 60; an input voice from 60
test("a buffer voice's MIDI note plays rate 1 at its file's key", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  load_buffer(1, "/tmp/keyed.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  params:set("v1_source", 2)
  press(context, 1, 72)  -- each note pressed and let go: the next replaces it (latch)
  assert_near(params:get("v1_buf_rate"), 2, 1e-9, "no key: 72 is rate 2")
  assert_true(S.lib.samples.set(1, "key", 57))
  press(context, 1, 69)
  assert_near(params:get("v1_buf_rate"), 2, 1e-9, "key 57: 69 is rate 2")
  press(context, 1, 57)
  assert_near(params:get("v1_buf_rate"), 1, 1e-9, "key 57: 57 is rate 1")
  params:set("v2_source", S.constants.SOURCE_INPUT)
  context.midi.send(1, { type = "note_on", note = 72, vel = 100, ch = 2 })
  assert_near(params:get("v2_grain_pitch"), 2, 1e-9, "an input voice: 72 is rate 2")
end)

test("MIDI note details: start order, exact pitch, clamping, ignored channels", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  -- a stopped voice is started (voiceOn) before the retrigger
  context.clear_engine_calls()
  context.midi.send(1, { type = "note_on", note = 61, vel = 100, ch = 4 })
  local names = {}
  for _, call in ipairs(context.engine_calls) do table.insert(names, call.name) end
  local voice_on_at, retrigger_at
  for index, name in ipairs(names) do
    if name == "voiceOn" then voice_on_at = voice_on_at or index end
    if name == "retrigger" then retrigger_at = index end
  end
  assert_true(voice_on_at and retrigger_at and voice_on_at < retrigger_at, "voiceOn, then retrigger")
  assert_true(voices[4].active, "note on starts voice 4")
  -- equal temperament is not rounded to whole hertz
  assert_near(params:get("v4_freq"), 13.75 * 2 ^ ((61 - 9) / 12), 0.01, "note 61 = 277.18 Hz")
  -- the next key after the last one lifted: a running voice is only
  -- retriggered (no second voiceOn)
  note_off(context, 4, 61)
  context.clear_engine_calls()
  context.midi.send(1, { type = "note_on", note = 62, vel = 50, ch = 4 })
  assert_equal(#context.calls_named("voiceOn"), 0, "running voice: no voiceOn")
  assert_equal(#context.calls_named("retrigger"), 1, "running voice: one retrigger")
  note_off(context, 4, 62)
  -- pitch is clamped to the voice's range
  press(context, 4, 127)
  assert_near(params:get("v4_freq"), select(2, param_range("v4_freq")), 1e-9, "high notes clamp to the freq maximum")
  press(context, 4, 0)
  assert_near(params:get("v4_freq"), (param_range("v4_freq")), 1e-9, "low notes clamp to the freq minimum")
  params:set("v5_source", 3)
  press(context, 5, 120)
  assert_near(params:get("v5_buf_rate"), 4, 1e-9, "buffer rate clamps to 4")
  press(context, 5, 0)
  assert_near(params:get("v5_buf_rate"), 0.25, 1e-9, "buffer rate clamps to 0.25")
  -- an input-sourced voice takes its grain pitch (note 60 at 1, clamped to
  -- 4), starts and accents
  params:set("v6_source", 10)
  local freq_before, rate_before = params:get("v6_freq"), params:get("v6_buf_rate")
  context.clear_engine_calls()
  context.midi.send(1, { type = "note_on", note = 90, vel = 127, ch = 6 })
  assert_equal(params:get("v6_freq"), freq_before); assert_equal(params:get("v6_buf_rate"), rate_before)
  assert_near(params:get("v6_grain_pitch"), 4, 1e-9, "note 90 clamps to grain pitch 4")
  assert_true(voices[6].active and #context.calls_named("retrigger") == 1, "input voice started and accented")
  -- per voice: channels 8-16 address no voice; other message types are ignored
  context.clear_engine_calls()
  for channel = 8, 16 do context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = channel }) end
  context.midi.send(1, { type = "cc", cc = 1, val = 64, ch = 1 })
  context.midi.send(1, { type = "program_change", val = 3, ch = 1 })
  context.midi.send(1, { type = "clock" })
  assert_equal(#context.engine_calls, 0, "nothing reaches the engine")
end)

test("note off mode and pitchbend", function()
  local context = load_strata(); finish_startup(context)
  press(context, 1, 60); assert_true(local_value("voices")[1].active, "the default latches in per voice mode")
  params:set("midi_note_off", 2)
  -- a note off no note on played changes nothing (3.4's voice off stopped the channel's voice)
  note_off(context, 1, 62); assert_true(local_value("voices")[1].active, "a stray note off is ignored")
  press(context, 1, 60)
  assert_true(not local_value("voices")[1].active, "release: the key's lift stops the voice")
  context.midi.send(1, { type = "pitchbend", val = 8192 + 8191, ch = 2 })
  local calls = context.calls_named("setVoiceParam"); local last = calls[#calls]
  assert_equal(last.args[2], "bend"); assert_near(last.args[3], 2 ^ (2 / 12), 1e-3)
end)

test("release mode: the voice stops when its last held note is released", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  params:set("midi_note_off", 2)
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
  context.midi.send(1, { type = "note_on", note = 64, vel = 100, ch = 3 })
  context.midi.send(1, { type = "note_off", note = 60, vel = 0, ch = 3 })
  assert_true(voices[3].active, "another note is still held")
  context.midi.send(1, { type = "note_on", note = 64, vel = 0, ch = 3 })   -- velocity 0 = note off
  assert_true(not voices[3].active, "last note released: voice off")
  -- a note during the release starts the voice again through voiceOn (the
  -- engine re-gates the releasing synths)
  context.clear_engine_calls()
  context.midi.send(1, { type = "note_on", note = 67, vel = 90, ch = 3 })
  assert_true(voices[3].active); assert_equal(#context.calls_named("voiceOn"), 1)
  -- omni: a note off reaches the voice its note on started, even if the selection moved
  params:set("midi_channel_mode", 2)
  context.midi.send(1, { type = "note_on", note = 48, vel = 100, ch = 1 })   -- selected voice 1
  local _, set_selected = find_upvalue("selected_voice"); set_selected(5)
  context.midi.send(1, { type = "note_off", note = 48, vel = 0, ch = 1 })
  assert_true(not voices[1].active, "voice 1 stops on its note's release")
  assert_true(not voices[5].active, "the newly selected voice is untouched")
  -- latch, the default: voices keep running
  params:set("midi_note_off", 1)
  context.midi.send(1, { type = "note_on", note = 50, vel = 100, ch = 1 })
  context.midi.send(1, { type = "note_off", note = 50, vel = 0, ch = 1 })
  assert_true(voices[5].active, "latch: note off does nothing")
end)

test("omni, release: a repeated note on after the selection moved releases the first voice", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  local midi_state = local_value("midi_state")
  params:set("midi_channel_mode", 2); params:set("midi_note_off", 2)
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 1 })
  assert_true(voices[1].active, "voice 1 starts")
  local _, set_selected = find_upvalue("selected_voice"); set_selected(2)
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 1 })
  assert_equal(next(midi_state.held[1]), nil, "voice 1 holds nothing")
  assert_true(not voices[1].active, "voice 1 is released by the repeated note")
  assert_true(voices[2].active, "voice 2 runs")
  context.midi.send(1, { type = "note_off", note = 60, vel = 0, ch = 1 })
  context.midi.send(1, { type = "note_off", note = 60, vel = 0, ch = 1 })
  assert_true(not voices[2].active, "voice 2 stops on the note off")
  assert_equal(next(midi_state.held[1]), nil); assert_equal(next(midi_state.held[2]), nil)
end)

test("omni: the same note on two channels holds the voice until both are off", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  local midi_state = local_value("midi_state")
  params:set("midi_channel_mode", 2); params:set("midi_note_off", 2)
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 1 })
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 2 })
  context.midi.send(1, { type = "note_off", note = 60, vel = 0, ch = 1 })
  assert_true(voices[1].active, "channel 2 still holds the note")
  assert_true(midi_state.held[1][key_of(2, 60)], "channel 2's key stays held")
  assert_true(not midi_state.held[1][key_of(1, 60)], "channel 1's key is not")
  context.midi.send(1, { type = "note_off", note = 60, vel = 0, ch = 2 })
  assert_true(not voices[1].active, "both off: stopped")
  assert_equal(next(midi_state.held[1]), nil)
end)

-- The final review's item 4: the hold release is the module's own
test("releasing a note's hold adds no script global", function()
  load_strata()
  assert_equal(rawget(_G, "release_note_hold"), nil, "release_note_hold is local to lib/midi_in.lua")
end)

test("omni, release: the previous voice keeps running while it holds another note or another channel maps the note", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  local midi_state = local_value("midi_state")
  local _, set_selected = find_upvalue("selected_voice")
  params:set("midi_channel_mode", 2); params:set("midi_note_off", 2)
  -- (a) voice 1 holds notes 60 and 64; the repeated 60 moves to voice 2
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 1 })
  context.midi.send(1, { type = "note_on", note = 64, vel = 100, ch = 1 })
  set_selected(2)
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 1 })
  assert_true(voices[1].active, "voice 1 still holds note 64")
  assert_true(not midi_state.held[1][key_of(1, 60)] and midi_state.held[1][key_of(1, 64)],
    "only note 64 stays held on voice 1")
  assert_true(midi_state.held[2][key_of(1, 60)], "voice 2 holds note 60")
  context.midi.send(1, { type = "note_off", note = 64, vel = 0, ch = 1 })
  assert_true(not voices[1].active, "voice 1 stops with its last note")
  assert_equal(next(midi_state.held[1]), nil)
  -- (b) channels 1 and 2 both map note 70 to voice 1; channel 1's repeat moves to voice 3
  set_selected(1)
  context.midi.send(1, { type = "note_on", note = 70, vel = 100, ch = 1 })
  context.midi.send(1, { type = "note_on", note = 70, vel = 100, ch = 2 })
  set_selected(3)
  context.midi.send(1, { type = "note_on", note = 70, vel = 100, ch = 1 })
  assert_true(voices[1].active, "channel 2 still maps note 70 to voice 1")
  assert_true(midi_state.held[1][key_of(2, 70)], "channel 2's note 70 stays held on voice 1")
  context.midi.send(1, { type = "note_off", note = 70, vel = 0, ch = 2 })
  assert_true(not voices[1].active, "voice 1 stops when channel 2's note is off")
  assert_equal(next(midi_state.held[1]), nil)
end)

test("omni, latch: a repeated note on after the selection moved clears the first voice's hold and leaves it running", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  local midi_state = local_value("midi_state")
  params:set("midi_channel_mode", 2); params:set("midi_note_off", 1)
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 1 })
  local _, set_selected = find_upvalue("selected_voice"); set_selected(2)
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 1 })
  assert_equal(next(midi_state.held[1]), nil, "voice 1 holds no key")
  assert_true(voices[1].active, "latch keeps voice 1 running")
  assert_equal(local_value("S").lib.notes.held(1), 1, "and its note sounding")
  assert_true(midi_state.held[2][key_of(1, 60)], "voice 2 holds the note")
end)

test("a MIDI-held voice stopped another way: its note off changes nothing and leaves nothing held", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  local midi_state = local_value("midi_state")
  context.grid.plug(1, 16, 16)
  params:set("midi_note_off", 2)
  for voice_idx = 1, local_value("S").constants.NUM_VOICES do
    if voices[voice_idx].active then toggle_voice(voice_idx) end
  end
  capture_scene(1)   -- every voice off
  local function assert_nothing_held(voice_idx, channel, note, where)
    assert_equal(next(midi_state.held[voice_idx]), nil, where .. ": no note held on voice " .. voice_idx)
    local channel_notes = midi_state.note_voice[channel]
    assert_equal(channel_notes and channel_notes[note], nil, where .. ": note " .. note .. " not mapped")
  end
  -- locking a held voice never stops it, and the note off then stops it as
  -- voice off mode says (MAIN's K3 and the arc button lock through toggle_lock)
  local _, set_selected = find_upvalue("selected_voice"); set_selected(2)
  show_page("MAIN")
  context.midi.send(1, { type = "note_on", note = 62, vel = 100, ch = 2 })
  toggle_lock(2)
  assert_true(voices[2].active and local_value("locked")[2], "a lock keeps the held voice running")
  context.midi.send(1, { type = "note_off", note = 62, vel = 0, ch = 2 })
  assert_true(not voices[2].active, "lock: the note off stops the locked voice")
  assert_nothing_held(2, 2, 62, "lock")
  toggle_lock(2)
  local stoppers = {
    { name = "grid voice toggle", voice = 4, stop = function() context.grid.press(1, 9 + 4, 8, 1) end },  -- O4
    { name = "scene recall", voice = 6, stop = function() recall_scene(1, 0) end },
  }
  for _, stopper in ipairs(stoppers) do
    local voice_idx = stopper.voice
    context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = voice_idx })
    assert_true(voices[voice_idx].active, stopper.name .. ": the note started the voice")
    assert_true(midi_state.held[voice_idx][key_of(voice_idx, 60)], stopper.name .. ": note 60 held")
    stopper.stop()
    assert_true(not voices[voice_idx].active, stopper.name .. ": the voice stopped")
    context.clear_engine_calls()
    local locked = deep_copy(local_value("locked"))
    context.midi.send(1, { type = "note_off", note = 60, vel = 0, ch = voice_idx })
    assert_equal(#context.engine_calls, 0, stopper.name .. ": the note off sends nothing")
    for other = 1, local_value("S").constants.NUM_VOICES do
      assert_true(not voices[other].active, stopper.name .. ": voice " .. other .. " still off")
      assert_equal(local_value("locked")[other], locked[other], stopper.name .. ": voice " .. other .. " lock unchanged")
    end
    assert_nothing_held(voice_idx, voice_idx, 60, stopper.name)
  end
end)

local function bends_for(context, voice)
  local bends = {}
  for _, call in ipairs(context.calls_named("setVoiceParam")) do
    if call.args[1] == voice - 1 and call.args[2] == "bend" then bends[#bends + 1] = call.args[3] end
  end
  return bends
end

test("a pitch wheel sends its first sample now and its newest sample at the next gate window (#1423)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local window = S.constants.ENGINE_GATE.window_seconds
  local middle = (math.floor(util.time() / window) + 1.5) * window
  context.clock.run_for(middle - util.time())
  context.clear_engine_calls()
  context.midi.send(1, {type = "pitchbend", ch = 1, val = 0})
  context.midi.send(1, {type = "pitchbend", ch = 1, val = 16383})
  context.midi.send(1, {type = "pitchbend", ch = 1, val = 8192})
  context.midi.send(1, {type = "pitchbend", ch = 2, val = 12288})
  assert_equal(#bends_for(context, 1), 1, "only the first sample reached the engine")
  assert_equal(#bends_for(context, 2), 1, "another voice gets its first sample immediately")
  assert_equal(S.midi_state.bend[1], 1, "Lua already has the final sample")
  context.clock.run_for(window * 0.6)
  assert_equal(#bends_for(context, 1), 2)
  assert_equal(bends_for(context, 1)[2], 1, "wheel came to rest without another message")
  context.clock.run_for(window * 2)
  assert_equal(#bends_for(context, 1), 2, "no repeats while idle")
end)

test("a pending wheel sample follows a stop, restart, change of channels and omni selection (#1423)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local window = S.constants.ENGINE_GATE.window_seconds
  local function wheel(value) context.midi.send(1, {type = "pitchbend", ch = 1, val = value}) end
  wheel(0); wheel(12288)
  toggle_voice(1)
  context.clear_engine_calls()
  context.clock.run_for(window * 2)
  assert_equal(#bends_for(context, 1), 0, "stopped voice sends nothing")
  toggle_voice(1)
  assert_equal(bends_for(context, 1)[1], 2 ^ (1 / 12), "restart carries the newest sample after voiceOn")
  wheel(0); wheel(8192)
  context.clear_engine_calls()
  params:set("midi_channel_mode", 2)
  assert_equal(bends_for(context, 1)[1], 1, "a center still due is applied at the route change")
  context.clock.run_for(window * 2)
  assert_equal(#bends_for(context, 1), 1, "the old route has no bend left due")
  show_page("MAIN")
  wheel(0); wheel(12288)
  context.clear_engine_calls()
  enc(2, 1)
  assert_equal(bends_for(context, 1)[1], 1, "old selection re-centered immediately")
  assert_equal(bends_for(context, 2)[1], 2 ^ (1 / 12), "new selection takes the latest sample immediately")
  context.clock.run_for(window * 2)
  assert_equal(#bends_for(context, 1), 1, "no old bend after the transfer")
end)

test("pitchbend: range, buffer voices, stopped voices, restarts and resets", function()
  local context = load_strata(); finish_startup(context)
  local function last_bend(engine_voice)
    local value
    for _, call in ipairs(context.calls_named("setVoiceParam")) do
      if call.args[1] == engine_voice and call.args[2] == "bend" then value = call.args[3] end
    end
    return value
  end
  context.midi.send(1, { type = "pitchbend", val = 0, ch = 1 })
  assert_near(last_bend(0), 2 ^ (-2 / 12), 1e-9, "full down = -2 semitones")
  context.midi.send(1, { type = "pitchbend", val = 8192, ch = 1 })
  context.clock.run_for(local_value("S").constants.ENGINE_GATE.window_seconds)
  assert_near(last_bend(0), 1, 1e-12, "center = 1")
  -- a buffer-sourced voice gets the same voice-level bend (the engine passes it to strataGrainBuf)
  params:set("v2_source", 4)
  context.clear_engine_calls()
  context.midi.send(1, { type = "pitchbend", val = 8192 + 4096, ch = 2 })
  assert_near(last_bend(1), 2 ^ (1 / 12), 1e-9, "buffer voice bend")
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    assert_true(call.args[2] ~= "bend", "bend is not a grain param")
  end
  -- bend is transient: not a param and not in scenes
  assert_equal(params.lookup["v2_bend"], nil, "no bend param")
  capture_scene(1)
  assert_equal(local_value("scenes")[1].data.voices[2].values.bend, nil, "scenes do not capture bend")
  -- a stopped voice remembers the wheel and gets it when it starts
  context.clear_engine_calls()
  context.midi.send(1, { type = "pitchbend", val = 8192 - 4096, ch = 4 })
  assert_equal(last_bend(3), nil, "stopped voice: nothing sent")
  toggle_voice(4)
  assert_near(last_bend(3), 2 ^ (-1 / 12), 1e-9, "starting the voice sends the held bend")
  -- changing the channel mode re-centers every bent voice
  context.clear_engine_calls()
  params:set("midi_channel_mode", 2)
  assert_near(last_bend(1), 1, 1e-12, "voice 2 re-centered"); assert_near(last_bend(3), 1, 1e-12, "voice 4 re-centered")
  assert_equal(last_bend(0), nil, "an unbent voice gets nothing")
end)

test("omni pitchbend follows the selection: the old voice re-centers, the new one takes the wheel", function()
  local context = load_strata(); finish_startup(context)
  local bend = local_value("midi_state").bend
  local function last_bend(engine_voice)
    local value
    for _, call in ipairs(context.calls_named("setVoiceParam")) do
      if call.args[1] == engine_voice and call.args[2] == "bend" then value = call.args[3] end
    end
    return value
  end
  local up = 2 ^ (1 / 12)
  params:set("midi_channel_mode", 2); show_page("MAIN")
  context.midi.send(1, { type = "pitchbend", val = 8192 + 4096, ch = 1 })   -- bends voice 1
  context.clear_engine_calls()
  enc(2, 1)   -- voice 2, wheel still up
  assert_near(last_bend(0), 1, 1e-12, "voice 1 re-centered"); assert_equal(bend[1], 1)
  assert_near(last_bend(1), up, 1e-9, "voice 2 takes the wheel"); assert_near(bend[2], up, 1e-9)
  -- a stopped voice keeps the wheel for its start
  context.clear_engine_calls()
  enc(2, 1)   -- voice 3 (stopped)
  assert_near(last_bend(1), 1, 1e-12, "voice 2 re-centered")
  assert_equal(last_bend(2), nil, "nothing sent to a stopped voice"); assert_near(bend[3], up, 1e-9)
  toggle_voice(3); assert_near(last_bend(2), up, 1e-9, "starting it sends the wheel")
  -- MAIN's E2 again (BUFFER's E2 picks a slot since 3.1)
  show_page("MAIN"); context.clear_engine_calls()
  enc(2, -1)
  assert_near(last_bend(2), 1, 1e-12, "voice 3 re-centered"); assert_near(last_bend(1), up, 1e-9, "voice 2 bent again")
  -- E2 against the end of the list changes nothing
  show_page("MAIN"); enc(2, -1)   -- voice 1
  context.clear_engine_calls(); enc(2, -1)
  assert_equal(#context.calls_named("setVoiceParam"), 0, "no selection change, no bend")
  -- wheel centered: moving the selection sends nothing
  context.midi.send(1, { type = "pitchbend", val = 8192, ch = 1 })
  context.clock.run_for(local_value("S").constants.ENGINE_GATE.window_seconds)
  context.clear_engine_calls(); enc(2, 1)
  assert_equal(#context.calls_named("setVoiceParam"), 0, "a centered wheel moves nothing")
  -- per voice: bends stay with their channels' voices
  params:set("midi_channel_mode", 1)
  show_page("MAIN"); enc(2, -1); enc(2, -1); enc(2, -1)   -- voice 1 selected
  enc(2, 1)                                   -- voice 2 selected
  context.midi.send(1, { type = "pitchbend", val = 8192 + 4096, ch = 2 })   -- bends the selected voice 2
  assert_near(bend[2], up, 1e-9)
  context.clear_engine_calls(); enc(2, 1)     -- the selection leaves the bent voice
  assert_equal(#context.calls_named("setVoiceParam"), 0, "per voice mode: the selection does not move bends")
  assert_near(bend[2], up, 1e-9, "voice 2 stays bent"); assert_equal(bend[3], 1, "voice 3 gets nothing")
end)

test("a bent stopped voice is re-centered by a reset without a message to the engine (#413)", function()
  local context = load_strata(); finish_startup(context)
  local bend = local_value("midi_state").bend
  context.midi.send(1, { type = "pitchbend", val = 8192 + 4096, ch = 4 })   -- voice 4 is stopped
  assert_true(bend[4] ~= 1)
  context.clear_engine_calls()
  params:set("midi_channel_mode", 2)
  assert_equal(bend[4], 1, "re-centered")
  assert_equal(#context.calls_named("setVoiceParam"), 0, "nothing sent to a stopped voice")
end)

test("unplugging a device on another port leaves the selected port's held notes (#413)", function()
  local context = load_strata(); finish_startup(context)
  context.midi.plug(1, "keys"); context.midi.plug(2, "pads")
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
  context.midi.unplug(2)
  assert_true(local_value("midi_state").held[3][key_of(3, 60)], "the note stays held")
end)

test("release: an unplug stops the voices its held keys were holding, and no other (#407)", function()
  local context = load_strata(); finish_startup(context)
  params:set("midi_note_off", 2)
  local voices = local_value("voices")
  context.midi.plug(1, "keys")
  assert_true(voices[2].active, "voice 2 runs from the start, no key on it")
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
  assert_true(voices[3].active)
  context.midi.unplug(1)
  assert_true(not voices[3].active, "the held key's voice stops")
  assert_true(voices[2].active, "another voice is untouched")
end)

test("release: a channel mode change stops the voices held keys were holding, and the note offs then reach none (#407)", function()
  local context = load_strata(); finish_startup(context)
  params:set("midi_note_off", 2)
  local voices = local_value("voices")
  assert_true(voices[1].active, "voice 1, the selected voice, runs from the start")
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
  params:set("midi_channel_mode", 2)
  assert_true(not voices[3].active, "voice 3 stops at the change")
  context.midi.send(1, { type = "note_off", note = 60, vel = 0, ch = 3 })
  assert_true(voices[1].active, "the note off leaves voice 1 alone")
  -- the other way round
  local_value("S").selected_voice = 5
  context.midi.send(1, { type = "note_on", note = 62, vel = 100, ch = 2 })
  assert_true(voices[5].active)
  params:set("midi_channel_mode", 1)
  assert_true(not voices[5].active, "voice 5 stops at the change")
  context.midi.send(1, { type = "note_off", note = 62, vel = 0, ch = 2 })
  assert_true(voices[2].active, "the note off leaves voice 2 alone")
end)

test("release: a port change stops the voices the old port's keys held (#407)", function()
  local context = load_strata(); finish_startup(context)
  params:set("midi_note_off", 2)
  local voices = local_value("voices")
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
  params:set("midi_device", 2)
  assert_true(not voices[3].active)
end)

for _, silent in ipairs({false, true}) do
  local kind = silent and "silent" or "ordinary"
  test(kind .. " PSET read moves MIDI input and releases the old port's key (#1104)", function()
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    context.midi.plug(1, "keys"); context.midi.plug(2, "pads")
    params:set("midi_note_off", 2)
    params:set("midi_device", 2)
    params:write(1)
    params:set("midi_device", 1)
    note_on(context, 3, 60)
    assert_equal(S.lib.notes.held(3), 1, "port 1 holds a note")
    params:read(1, silent)
    context.clear_engine_calls()
    note_on(context, 1, 69, 100, 2)
    assert_equal(#context.calls_named("retrigger"), 1, "the recalled port plays")
    assert_equal(S.lib.notes.held(3), 0, "the old port's note was released")
    assert_true(not S.voices[3].active, "its voice stopped in release mode")
    note_off(context, 1, 69, 1)
    assert_true(S.voices[1].active, "a note off on the old port cannot stop the new note")
    note_on(context, 3, 60)
    assert_true(not S.voices[3].active, "the old port no longer plays")
    params:read(1, silent)
    assert_true(S.midi_state.held[1][key_of(1, 69)], "recalling the same port keeps its held key")
    note_off(context, 1, 69, 2)
    assert_true(not S.voices[1].active, "the new port releases its key")
  end)
end

test("a silent PSET read selecting a claimed empty MIDI port waits for its release (#1104)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  context.midi.plug(1, "keys")
  params:set("midi_device", 2)
  params:write(1)
  params:set("midi_device", 1)
  assert_true(S.lib.io_ports.claim(2, "e16"))
  params:read(1, true)
  assert_equal(S.midi_device, midi.vports[2], "SETUP follows the selected empty port")
  note_on(context, 3, 60)
  assert_true(not S.voices[3].active, "the old port no longer plays")
  context.midi.plug(2, "pads")
  note_on(context, 3, 60, 100, 2)
  assert_true(not S.voices[3].active, "the claimed device stays silent when plugged in")
  S.lib.io_ports.release(2, "e16")
  note_on(context, 3, 60, 100, 2)
  assert_true(S.voices[3].active, "the released device plays")
end)

test("a device plugged in or out before init raises nothing, and init then attaches it (#469)", function()
  local context = load_strata({ before_init = function(context)
    context.midi.plug(1, "keys")
    context.midi.unplug(1)
    context.midi.plug(1, "keys")
  end })
  finish_startup(context)
  context.midi.send(1, { type = "note_on", note = 69, vel = 100, ch = 1 })
  assert_near(params:get("v1_freq"), 440, 0.01, "the device plays")
end)

test("latch: a panic CC stops a voice a released key started, never one started elsewhere (#529)", function()
  for _, cc in ipairs({ 123, 120 }) do
    local context = load_strata(); finish_startup(context)
    local voices = local_value("voices")
    assert_equal(params:get("midi_note_off"), 1, "the default: latch")
    assert_true(not voices[3].active)
    context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
    assert_true(voices[3].active, "the key starts voice 3")
    context.midi.send(1, { type = "note_off", note = 60, vel = 0, ch = 3 })
    assert_true(voices[3].active, "the release leaves it sounding")
    toggle_voice(4)   -- started from the norns
    assert_true(voices[4].active)
    context.midi.send(1, { type = "cc", cc = cc, val = 0, ch = 1 })
    assert_true(not voices[3].active, "cc " .. cc .. " stops the voice the key started")
    assert_true(voices[4].active, "a voice started from the norns stays")
    assert_true(voices[1].active and voices[2].active, "the voices running at the start stay")
  end
end)

test("a voice MIDI started and the norns restarted is not the panic's (#529)", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
  assert_true(voices[3].active, "the key starts voice 3")
  context.midi.send(1, { type = "note_off", note = 60, vel = 0, ch = 3 })
  toggle_voice(3); assert_true(not voices[3].active, "stopped from the norns")
  toggle_voice(3); assert_true(voices[3].active, "started again from the norns")
  context.midi.send(1, { type = "cc", cc = 123, val = 0, ch = 1 })
  assert_true(voices[3].active, "the panic leaves it")
end)

test("a source change keeps a MIDI-started voice the panic's (#529)", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
  context.midi.send(1, { type = "note_off", note = 60, vel = 0, ch = 3 })
  assert_true(voices[3].active, "the released key leaves voice 3 sounding")
  params:set("v3_source", 2)
  assert_true(voices[3].active)
  context.midi.send(1, { type = "cc", cc = 123, val = 0, ch = 1 })
  assert_true(not voices[3].active, "the panic stops it")
end)

test("all notes off and all sound off release every held note and stop its voice (#529)", function()
  for _, cc in ipairs({ 123, 120 }) do
    local context = load_strata(); finish_startup(context)
    params:set("midi_note_off", 2)
    local voices = local_value("voices")
    local midi_state = local_value("midi_state")
    context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 1 })
    context.midi.send(1, { type = "note_on", note = 64, vel = 100, ch = 3 })
    assert_true(voices[2].active, "voice 2 runs from the start, no key on it")
    context.midi.send(1, { type = "cc", cc = cc, val = 0, ch = 1 })
    assert_true(not voices[1].active and not voices[3].active, "cc " .. cc .. " stops the voices keys held")
    assert_true(voices[2].active, "a voice no key held stays")
    for i = 1, local_value("NUM_VOICES") do assert_equal(next(midi_state.held[i]), nil) end
    assert_equal(next(midi_state.note_voice), nil)
    -- another CC does nothing
    context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 1 })
    context.midi.send(1, { type = "cc", cc = 121, val = 0, ch = 1 })
    assert_true(voices[1].active and midi_state.held[1][key_of(1, 60)], "other CCs change nothing")
  end
end)

test("MIDI device param, hot-plug and the SETUP page", function()
  local context = load_strata(); finish_startup(context)
  local function screen_has(text)
    for _, entry in ipairs(context.screen.texts) do
      if entry.text == text then return true end
    end
    return false
  end
  -- the value drawn on the row labeled `label`: right-aligned at x 124, on
  -- the label's baseline (nil if there is none)
  local function row_value(label)
    local label_entry
    for _, entry in ipairs(context.screen.texts) do
      if entry.text == label and entry.align == "left" then label_entry = entry end
    end
    if not label_entry then return nil end
    for _, entry in ipairs(context.screen.texts) do
      if entry.y == label_entry.y and entry.align == "right" and entry.x == 124 then return entry.text end
    end
  end
  assert_equal(params:get("midi_device"), 1); assert_equal(params:get("midi_channel_mode"), 1)
  assert_equal(params:get("midi_note_off"), 1)
  assert_equal(params:string("midi_channel_mode"), "per voice")
  show_page("SETUP")
  assert_true(screen_has("midi 1: none"), "no device on port 1")
  assert_equal(row_value("channels"), "per voice", "the channels row shows the channel mode")
  context.midi.plug(1, "keys"); next_frame(context)
  assert_true(screen_has("midi 1: keys"), "plugging a device redraws SETUP")
  -- E3 on the first field selects the port; events on the old port no longer reach Strata
  enc(3, 1); next_frame(context); assert_equal(params:get("midi_device"), 2)
  assert_true(screen_has("midi 2: none"))
  context.clear_engine_calls()
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 1 })
  assert_equal(#context.engine_calls, 0, "port 1 is no longer listened to")
  context.midi.send(2, { type = "note_on", note = 60, vel = 100, ch = 1 })
  assert_true(#context.calls_named("retrigger") == 1, "port 2 is")
  -- E2 then E3 sets the channel mode
  enc(2, 1); enc(3, 1); next_frame(context); assert_equal(params:get("midi_channel_mode"), 2)
  assert_equal(row_value("channels"), "omni to selected", "the channels row shows the new mode")
  assert_true(screen_has("midi 2: stub midi"), "the device that played is shown")
  -- unplugging the selected port's device shows none on the next frame
  context.midi.unplug(2); next_frame(context)
  assert_true(screen_has("midi 2: none"), "unplugging redraws SETUP without the device")
  -- a long device name is cut to fit the screen
  context.midi.plug(2, "Very Long Manufacturer Name USB MIDI Interface Port 1"); next_frame(context)
  local midi_line
  for _, entry in ipairs(context.screen.texts) do
    if entry.text:find("^midi 2: ") then midi_line = entry.text end
  end
  assert_true(midi_line and #midi_line < #"midi 2: Very Long Manufacturer Name USB MIDI Interface Port 1", "name shortened")
  assert_screen_layout(context, "SETUP with a long MIDI device name")
  assert_equal(select(2, param_range("midi_device")), #midi.vports, "every norns port can be chosen (#333)")
  params:set("midi_device", #midi.vports)
  assert_equal(params:get("midi_device"), #midi.vports, "the last port is selectable")
  context.clear_engine_calls()
  context.midi.send(#midi.vports, { type = "note_on", note = 69, vel = 100, ch = 1 })
  assert_equal(#context.calls_named("retrigger"), 1, "a device on the last port plays")
  params:set("midi_device", 2)
  -- a re-plug reattaches: the vport still delivers to Strata
  context.clear_engine_calls()
  context.midi.send(2, { type = "note_on", note = 62, vel = 100, ch = 1 })
  assert_equal(#context.calls_named("retrigger"), 1, "re-plugged device plays")
  cleanup()
  assert_equal(midi.connect(2).event, nil, "cleanup detaches the MIDI handler")
end)


-- #534: norns' PARAMS menu turns a param by d / 20 while K3 is held (its
-- delta_value calls the param's own delta), and norns' number param adds
-- that unrounded. Every number param Strata adds (its own and the LFO
-- library's, never norns' system params) steps whole numbers, as norns'
-- option param does, and midi_device then never raises
test("PARAMS' fine turn steps every one of Strata's number params whole; midi_device never raises (#534)", function()
  local system_count
  local context = load_strata({ before_init = function() system_count = #params.params end })
  finish_startup(context)
  local numbers = 0
  for index = system_count + 1, #params.params do
    local param = params.params[index]
    if param.t == params.tNUMBER then
      numbers = numbers + 1
      for _, d in ipairs({ 1 / 20, 1 / 20, -1 / 20, 3 / 20, -1 / 20, -1 / 20, -1 / 20 }) do
        local before = param:get()
        local turned, turn_error = pcall(param.delta, param, d)
        assert_true(turned, param.id .. ": a delta of " .. d .. " raises nothing (" .. tostring(turn_error) .. ")")
        local value = param:get()
        assert_equal(value, math.floor(value), param.id .. " stays whole after a delta of " .. d)
        local expected = util.clamp(before + (d > 0 and 1 or -1), param.min, param.max)
        assert_equal(value, expected, param.id .. ": a delta of " .. d .. " is one step")
      end
    end
  end
  -- tempo, the sequence length, midi_device, record_beats, 21 mod sources
  -- and 35 custom intervals (3.4's LFO percents are control params)
  assert_true(numbers >= 4 + 21 + 35, numbers .. " number params turned")
  assert_equal(params:get("clock_tempo"), params:get("tempo"), "norns' clock_tempo follows tempo")
  local system_delta = params:lookup_param("link_quantum")
  system_delta:delta(1 / 20)
  assert_equal(params:get("link_quantum"), 4 + 1 / 20, "norns' own number params are left as norns makes them")
  -- a fraction from elsewhere (a PSET written by an earlier Strata) attaches the nearest port
  local played = pcall(params.set, params, "midi_device", 2.4)
  assert_true(played, "a fractional midi_device raises nothing")
  context.clear_engine_calls()
  context.midi.send(2, { type = "note_on", note = 60, vel = 100, ch = 1 })
  assert_equal(#context.calls_named("retrigger"), 1, "port 2 plays")
end)

-- #679: a buffer voice's own note plays the exact rate, the one its chord's
-- extra notes play (the param's step used to round it to 0.01)
test("a buffer voice's own note and an extra note at one pitch play the same exact rate", function()
  local context = load_strata(); finish_startup(context)
  local notes = local_value("S").lib.notes
  params:set("v5_source", 3)
  for _, pitch in ipairs({ 62, 37 }) do
    local exact = notes.note_values(5, pitch).rate
    context.clear_engine_calls()
    press(context, 5, pitch)
    assert_near(params:get("v5_buf_rate"), exact, 1e-9, "note " .. pitch .. ": the param holds the exact rate")
    local sent = context.calls_named("setGrainParam")
    local bufRate
    for _, call in ipairs(sent) do if call.args[2] == "bufRate" then bufRate = call.args[3] end end
    assert_near(bufRate, exact, 1e-9, "note " .. pitch .. ": the engine gets the exact rate")
  end
  -- a chord: the own note (62) and an extra note (64), each at the one rate
  -- note_values gives its pitch, so the own note is as in tune as the extra
  press(context, 5, 60)
  context.clear_engine_calls()
  note_on(context, 5, 62)
  note_on(context, 5, 64)
  assert_near(params:get("v5_buf_rate"), notes.note_values(5, 62).rate, 1e-9, "the own note's rate")
  assert_near(params:get("v5_buf_rate"), 2 ^ (2 / 12), 1e-9, "2^(2/12) from a reference of 60")
  local extra = context.calls_named("noteOn")
  assert_equal(#extra, 1, "one extra note")
  assert_near(extra[1].args[5], notes.note_values(5, 64).rate, 1e-9, "the extra note's rate")
  -- the same pitch gets the same rate whichever slot plays it
  assert_near(notes.note_values(5, 62).rate / params:get("v5_buf_rate"), 1, 1e-9, "own = note_values at 62")
end)

-- Recall a C4 buffer while holding a chord on a frozen G3 synth. The
-- player's first key owns the main reader. Recalling the scene is no strike.
for _, case in ipairs({
  {name = "held A3", first = 57}, {name = "held C4", first = 60},
  {name = "released chord", first = 57, release = true},
  {name = "latched chord with keys up", first = 57, latch = true},
  {name = "held A3 with a rate override", first = 57, override = 1.5},
}) do
  test("frozen synth to buffer scene recall: " .. case.name, function()
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    params:set("scene_sequencer_enabled", 0)
    params:set("midi_channel_mode", 1)
    params:set("midi_note_off", case.latch and 1 or 2)
    params:set("v1_type", 8)
    params:set("v1_source", 9)
    params:set("v1_buf_rate", 1)
    if not S.voices[1].active then toggle_voice(1) end
    capture_scene(16)
    params:set("v1_source", 1)
    params:set("v1_freq", 440 * 2 ^ ((55 - 69) / 12))
    params:set("v1_freeze", 1)
    assert_near(S.lib.notes.freeze_reference(1), 55, 1e-6)
    local chord = {case.first, 62, 66, 71}
    for _, key in ipairs(chord) do midi_event({144, key, 90}) end
    if case.latch or case.release then
      for _, key in ipairs(chord) do midi_event({128, key, 0}) end
    end
    if case.override then S.lib.engine_sync.set_base_override("v1_buf_rate", case.override) end
    context.clear_engine_calls()
    recall_scene(16, 0)
    assert_equal(params:get("v1_source"), 9)
    assert_equal(S.lib.samples.rate_root(1), 60)
    local slots = S.lib.notes.slots(1)
    assert_equal(#slots, case.release and 0 or #chord)
    for i, slot in ipairs(slots) do
      assert_equal(slot.pitch, chord[i])
      assert_equal(slot.owner, "midi")
    end
    local expected = case.override or ((case.latch or case.release) and 1 or 2 ^ ((case.first - 60) / 12))
    local played
    for _, call in ipairs(context.calls_named("setGrainParam")) do
      if call.args[1] == 0 and call.args[2] == "bufRate" then played = call.args[3] end
    end
    assert_near(played, expected, 1e-9, "the own reader's final rate")
    assert_near(S.scenes[16].data.voices[1].values.buf_rate, 1, 1e-9, "the saved scene rate")
    assert_equal(#context.calls_named("retrigger"), 0)
    assert_equal(#context.calls_named("noteOn"), 0)
  end)
end

-- A direct BUFFER source edit moves the sounding reader to another
-- file. Its tuning follows that file's marked root while the key is down.
for _, case in ipairs({
  {name = "held chord"}, {name = "latched chord", keys_up = true},
  {name = "parked own note", parked = true}, {name = "no notes", empty = true},
  {name = "step rate override", override = 1.5},
  {name = "same file root", same_root = true},
}) do
  test("BUFFER E3 changes files with " .. case.name, function()
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    for slot, root in ipairs({60, case.same_root and 60 or 64}) do
      local file = context.audio_dir .. "midi-root-" .. slot .. ".wav"
      context.audio.register(file, {channels = 2, frames = 192000, rate = 48000})
      load_buffer(slot, file)
      context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent, 4))
      assert_true(S.lib.samples.set(slot, "key", root))
    end
    params:set("v1_source", 2)
    params:set("midi_channel_mode", 1)
    params:set("midi_note_off", case.keys_up and 1 or 2)
    local chord = {57, 62, 66, 71}
    if not case.empty then
      for _, key in ipairs(chord) do midi_event({144, key, 90}) end
    elseif not S.voices[1].active then
      toggle_voice(1)
    end
    if case.keys_up then
      for _, key in ipairs(chord) do midi_event({128, key, 0}) end
    elseif case.parked then
      midi_event({128, chord[1], 0})
    end
    if case.empty or case.same_root then params:set("v1_buf_rate", 0.75) end
    if case.override then S.lib.engine_sync.set_base_override("v1_buf_rate", case.override) end
    local before = S.lib.notes.slots(1)
    local saved = params:get("v1_buf_rate")
    context.clock.run_for(0.4)
    show_page("BUFFER"); context.clear_engine_calls()
    enc(3, 1); context.clock.run_for(0.5)
    assert_equal(params:get("v1_source"), 3)
    local after = S.lib.notes.slots(1)
    assert_equal(#after, #before)
    for i, slot in ipairs(after) do
      assert_equal(slot.owner, before[i].owner)
      assert_equal(slot.key, before[i].key)
      assert_equal(slot.pitch, before[i].pitch)
      assert_equal(slot.held, before[i].held)
      assert_equal(slot.parked, before[i].parked)
    end
    -- (#1888: under a step's override the param follows, the engine keeps the override)
    local preserve = case.keys_up or case.parked or case.empty or case.same_root
    local rate = preserve and saved or 2 ^ ((chord[1] - 64) / 12)
    assert_near(params:get("v1_buf_rate"), rate, 1e-9)
    assert_near(S.lib.engine_sync.engine_base_value("v1_buf_rate"), case.override or rate, 1e-9)
    if not (preserve or case.override) then
      local sent
      for _, call in ipairs(context.calls_named("setGrainParam")) do
        if call.args[1] == 0 and call.args[2] == "bufRate" then sent = call.args[3] end
      end
      assert_near(sent, rate, 1e-9, "the new reader receives A3 against E4")
    end
    assert_equal(#context.calls_named("retrigger"), 0)
    assert_equal(#context.calls_named("noteOn"), 0)
    assert_equal(#context.calls_named("noteOff"), 0)
  end)
end

-- #1888: every path that moves a held own key's reference (the param its
-- setter sets and the root, S.lib.samples.rate_root) re-pitches it there:
-- a live source edit of any kind, a key edit and a load of the read slot,
-- a recall, a fade's landing, a morph's crossing and a voice preset's
-- apply. Slot 1's file has key 60, slot 2's key 64; the chord A3, D4, F#4,
-- B4 stays held (release mode), its extra notes at their pitches. With the
-- keys up (latch) or a step's rate override, nothing moves
local HELD = {chord = {57, 62, 66, 71}}
local function held_setup(context, S)
  for slot, root in ipairs({60, 64}) do
    local file = context.audio_dir .. "held-root-" .. slot .. ".wav"
    context.audio.register(file, {channels = 2, frames = 192000, rate = 48000})
    load_buffer(slot, file)
    context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent, 4))
    assert_true(S.lib.samples.set(slot, "key", root))
  end
  params:set("scene_sequencer_enabled", 0)
  params:set("midi_channel_mode", 1)
end
local function held_from(S, from)
  if from == "synth" or from == "frozen" then
    params:set("v1_source", 1)
    params:set("v1_freq", 440 * 2 ^ ((55 - 69) / 12))
    if from == "frozen" then params:set("v1_freeze", 1) end
  else
    params:set("v1_source", from)
  end
end
-- a scene (16) and a voice preset's data with voice 1 on source to at rate 1
local function held_destination(S, to)
  params:set("v1_source", to)
  params:set("v1_buf_rate", 1)
  params:set("v1_grain_pitch", 1)
  if not S.voices[1].active then toggle_voice(1) end
  capture_scene(16)
  return S.lib.scenes.capture_voice(1)
end
local function held_load(context, S, slot, file)
  load_buffer(slot, context.audio_dir .. file)
  if S.buffers[slot].awaiting_zero then
    context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent, 0))
  end
  context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent, 4))
end
local INPUT, VOICE_2 = 10, 12  -- S.constants.SOURCE_INPUT, SOURCE_VOICE_FIRST + 1
for _, case in ipairs({
  {name = "a live edit from a synth to a buffer", from = "synth", to = 2, root = 60,
    act = function() params:set("v1_source", 2) end},
  {name = "a live edit from a frozen synth to a buffer", from = "frozen", to = 2, root = 60,
    act = function() params:set("v1_source", 2) end},
  {name = "a live edit from a buffer to the input", from = 3, to = INPUT, root = 60,
    act = function() params:set("v1_source", INPUT) end},
  {name = "a live edit from a buffer to a voice source", from = 3, to = VOICE_2, root = 60,
    act = function() params:set("v1_source", VOICE_2) end},
  {name = "a key edit of the read slot", from = 2, root = 64,
    act = function(_, S) assert_true(S.lib.samples.set(1, "key", 64)) end},
  {name = "a load of a keyed file into the read slot", from = 2, root = 64,
    act = function(context, S) held_load(context, S, 1, "held-root-2.wav") end},
  {name = "an instant recall from a synth", from = "synth", to = 2, root = 60,
    act = function() recall_scene(16, 0) end},
  {name = "a fade's landing from a synth", from = "synth", to = 2, root = 60, fade = 0.5,
    act = function() recall_scene(16, 0.5) end},
  {name = "an instant recall from another buffer's root", from = 3, to = 2, root = 60,
    act = function() recall_scene(16, 0) end},
  {name = "a fade's landing from another buffer's root", from = 3, to = 2, root = 60, fade = 0.5,
    act = function() recall_scene(16, 0.5) end},
  {name = "an instant recall from the input", from = INPUT, to = 3, root = 64,
    act = function() recall_scene(16, 0) end},
  {name = "an instant recall from another slot of the same root", from = 3, to = 2, root = 60, same_root = true,
    act = function() recall_scene(16, 0) end},
  {name = "a recall that keeps the source", from = 2, to = 2, root = 60, kept = true,
    act = function() recall_scene(16, 0) end},
  {name = "a fade's steps and landing from another buffer's root", from = 3, to = 2, root = 60, fade = 1,
    act = function(context) recall_scene(16, 1) end, steps = true},
  {name = "a voice preset's apply from a synth", from = "synth", to = 2, root = 60,
    act = function(_, S, preset) assert_true(S.lib.scenes.apply_voice(1, preset)) end},
  {name = "a key edit with the keys up", from = 2, root = 64, keys_up = true,
    act = function(_, S) assert_true(S.lib.samples.set(1, "key", 64)) end},
  {name = "a recall with the keys up", from = "synth", to = 2, root = 60, keys_up = true,
    act = function() recall_scene(16, 0) end},
  {name = "a key edit under a step's rate override", from = 2, root = 64, override = 1.5,
    act = function(_, S) assert_true(S.lib.samples.set(1, "key", 64)) end},
  {name = "a key edit under a step's rate override that then ends", from = 2, root = 64, override = 1.5,
    act = function(context, S)
      assert_true(S.lib.samples.set(1, "key", 64))
      context.clock.run_for(0.1)
      S.lib.engine_sync.clear_base_override("v1_buf_rate")
    end, ends_override = true},
}) do
  test("#1888: a held own key follows " .. case.name, function()
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    held_setup(context, S)
    if case.same_root then assert_true(S.lib.samples.set(2, "key", 60)) end
    local preset = case.to and held_destination(S, case.to)
    held_from(S, case.from)
    params:set("midi_note_off", case.keys_up and 1 or 2)
    for _, key in ipairs(HELD.chord) do midi_event({144, key, 90}) end
    if case.keys_up then
      for _, key in ipairs(HELD.chord) do midi_event({128, key, 0}) end
    end
    if case.override then S.lib.engine_sync.set_base_override("v1_buf_rate", case.override) end
    context.clock.run_for(0.4)
    local id = (case.to == INPUT or case.to == VOICE_2) and "v1_grain_pitch" or "v1_buf_rate"
    local saved = params:get(id)
    local before = S.lib.notes.slots(1)
    context.clear_engine_calls()
    case.act(context, S, preset)
    if case.steps then
      -- halfway through the fade the voice still reads buffer 2 (key 64):
      -- the own note sounds A3 against it, never the fade's glide, with no
      -- send of its own
      context.clock.run_for(case.fade / 2)
      assert_equal(S.lib.samples.rate_root(1), 64, "mid-fade: the old root")
      assert_near(params:get(id), 2 ^ ((HELD.chord[1] - 64) / 12), 1e-9, "mid-fade: the own param")
      local mid = 0
      for _, call in ipairs(context.calls_named("setGrainParam")) do
        if call.args[1] == 0 and call.args[2] == "bufRate" then mid = mid + 1 end
      end
      assert_equal(mid, 0, "mid-fade: no rate send for the own note")
    end
    context.clock.run_for((case.fade or 0) + 0.5)
    assert_equal(S.lib.samples.rate_root(1), case.root, "the root in force")
    local after = S.lib.notes.slots(1)
    assert_equal(#after, #before, "the chord's notes stay")
    for i, slot in ipairs(after) do
      assert_equal(slot.pitch, before[i].pitch, "slot " .. i .. "'s pitch")
      assert_equal(slot.held, before[i].held, "slot " .. i .. " held as it was")
    end
    local want
    if case.keys_up then
      want = case.to and 1 or saved  -- today's: the scene's rate, or the rate as it was
    else
      want = 2 ^ ((HELD.chord[1] - case.root) / 12)
    end
    assert_near(params:get(id), want, 1e-9, "the own param")
    -- a step's override keeps the engine's value; the param follows under
    -- it, so the override's end sends the key's
    local override = not case.ends_override and case.override
    assert_near(S.lib.engine_sync.engine_base_value(id), override or want, 1e-9, "what the engine plays")
    if not (case.keys_up or override) then
      local engine_name = id == "v1_buf_rate" and "bufRate" or "pitchShift"
      local sent
      for _, call in ipairs(context.calls_named("setGrainParam")) do
        if call.args[1] == 0 and call.args[2] == engine_name then sent = call.args[3] end
      end
      -- (kept: the engine has the key's already, so nothing need be sent)
      if not (case.kept and sent == nil) then assert_near(sent, want, 1e-9, "the own reader's last " .. engine_name) end
    end
    assert_equal(#context.calls_named("retrigger"), 0, "no strike")
  end)
end

-- #1888 (#1987): a live switch re-pitches the held own key before the
-- voice's sync, so every rate the switch sends the own reader is the key's
-- against the new root, never the old root's first
for _, case in ipairs({
  {name = "between buffers of different roots", from = 3, to = 2, root = 60},
  {name = "from a synth to a buffer", from = "synth", to = 2, root = 60},
  {name = "from a frozen synth to a buffer", from = "frozen", to = 2, root = 60},
  {name = "from a buffer to the input", from = 3, to = INPUT, root = 60},
  {name = "from a buffer to a voice source", from = 3, to = VOICE_2, root = 60},
}) do
  test("#1888: a live switch " .. case.name .. " sends a held own key only its new rate (#1987)", function()
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    held_setup(context, S)
    held_from(S, case.from)
    if not S.voices[1].active then toggle_voice(1) end
    params:set("midi_note_off", 2)
    for _, key in ipairs(HELD.chord) do midi_event({144, key, 90}) end
    context.clock.run_for(0.4)
    local engine_name = (case.to == INPUT or case.to == VOICE_2) and "pitchShift" or "bufRate"
    local want = 2 ^ ((HELD.chord[1] - case.root) / 12)
    context.clear_engine_calls()
    params:set("v1_source", case.to)
    context.clock.run_for(0.5)
    local sent = {}
    for _, call in ipairs(context.calls_named("setGrainParam")) do
      if call.args[1] == 0 and call.args[2] == engine_name then sent[#sent + 1] = call.args[3] end
    end
    assert_true(#sent > 0, "the switch sends the own reader's " .. engine_name)
    for index, value in ipairs(sent) do
      assert_near(value, want, 1e-9, engine_name .. " send " .. index .. " of " .. #sent .. " is the key's against the new root")
    end
  end)
end

-- #1888: under latch, the keys let go halfway through a fade from buffer 2
-- (key 64) to buffer 1 at rate 1: the fade takes the own note on from the
-- key's rate it held, with no jump to its blend, and lands the scene's rate
test("#1888: a key let go during a fade hands the own note to the fade without a jump", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  held_setup(context, S)
  held_destination(S, 2)
  held_from(S, 3)
  params:set("midi_note_off", 1)
  for _, key in ipairs(HELD.chord) do midi_event({144, key, 90}) end
  context.clock.run_for(0.4)
  local key_rate = 2 ^ ((HELD.chord[1] - 64) / 12)
  local fade = 1
  recall_scene(16, fade)
  context.clock.run_for(fade / 2)
  assert_near(params:get("v1_buf_rate"), key_rate, 1e-9, "mid-fade, the key held: its rate")
  for _, key in ipairs(HELD.chord) do midi_event({128, key, 0}) end
  local step = fade / S.SCENE_TRANSITION.steps
  context.clock.run_for(step * 1.5)
  local rate = params:get("v1_buf_rate")
  assert_true(rate >= key_rate - 1e-9 and rate - key_rate < 2 * step * (1 - key_rate) / (1 - 0.5) + 1e-9,
    "the step after the release moves on from the key's rate (" .. rate .. "), never jumps to the blend")
  context.clock.run_for(fade)
  assert_near(params:get("v1_buf_rate"), 1, 1e-9, "the landing: the scene's rate, the keys up")
end)

-- #1932: voice 1 on buffer 2 (key 64), scene 1 (the morph's A) at rate
-- 0.5 and scene 2 (B) at rate 2; under latch (or the note off given) A3
-- is held, the morph moved to at (nil: never moved) and the key let go.
-- Letting go changes nothing heard: the rate stays the key's. From then
-- on each morph move carries the rate on a line from where it is toward
-- the scene the morph moves to, on that scene's rate when it arrives
local LATCHED = {low = 0.5, high = 2, key = 2 ^ ((HELD.chord[1] - 64) / 12)}
local function own_rate_sends(context)
  local count = 0
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    if call.args[1] == 0 and call.args[2] == "bufRate" then count = count + 1 end
  end
  return count
end
local function morph_latch(at, options)
  options = options or {}
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  held_setup(context, S)
  held_from(S, options.from or 3)
  if not S.voices[1].active then toggle_voice(1) end
  local low, high = LATCHED.low, options.high or LATCHED.high
  params:set("v1_buf_rate", low)
  capture_scene(1)
  params:set("v1_buf_rate", high)
  capture_scene(2)
  params:set("v1_buf_rate", low)
  params:set("midi_note_off", options.note_off or 1)
  for _, key in ipairs(options.keys or {HELD.chord[1]}) do midi_event({144, key, 90}) end
  context.clock.run_for(0.2)
  if at then
    params:set("morph", at)
    context.clock.run_for(0.5)
  end
  if not options.from then assert_near(params:get("v1_buf_rate"), LATCHED.key, 1e-9, "the key held: its rate") end
  context.clear_engine_calls()
  midi_event({128, HELD.chord[1], 0})
  context.clock.run_for(0.3)
  return context, S
end
-- One morph move to x: the rate changes by the move's share of the
-- distance from the rate before it to the rate of the scene it moves
-- toward, on the line there; returns the rate after
local function carried_move(context, x, label)
  local from = params:get("morph")
  local before = params:get("v1_buf_rate")
  local toward = x > from and LATCHED.high or LATCHED.low
  local share = math.abs(x - from) / (x > from and 1 - from or from)
  params:set("morph", x)
  context.clock.run_for(0.3)
  local after = params:get("v1_buf_rate")
  assert_true(math.abs(after - before) <= share * math.abs(toward - before) + 1e-9,
    label .. ": no more than its share (" .. before .. " to " .. after .. ")")
  assert_near(after, before + (toward - before) * share, 1e-9, label .. ": on the line toward the scene it moves to")
  return after
end

test("#1932: a key let go mid-morph changes nothing heard; each move then carries the rate toward the scene it moves to", function()
  local context = morph_latch(0.4)
  assert_near(params:get("v1_buf_rate"), LATCHED.key, 1e-9, "let go: the key's rate stays")
  assert_equal(own_rate_sends(context), 0, "nothing sent at the release")
  carried_move(context, 0.41, "the next move")
  for step = 9, 20 do carried_move(context, step / 20, "the sweep to 1, at " .. step / 20) end
  assert_near(params:get("v1_buf_rate"), LATCHED.high, 1e-12, "arrived at 1: scene 2's rate")
  carried_move(context, 0.5, "after the arrival, the blend again")
  assert_near(params:get("v1_buf_rate"), LATCHED.low + 0.5 * (LATCHED.high - LATCHED.low), 1e-9, "on the blend")
end)

test("#1932: a key let go at the morph's ends changes nothing heard, and the moves then carry the rate", function()
  local context = morph_latch(nil)
  assert_near(params:get("v1_buf_rate"), LATCHED.key, 1e-9, "never moved, let go: the key's rate")
  assert_equal(own_rate_sends(context), 0, "nothing sent at the release")
  carried_move(context, 0.1, "from 0")
  carried_move(context, 0.2, "on from 0.1")
  context = morph_latch(1)
  assert_near(params:get("v1_buf_rate"), LATCHED.key, 1e-9, "at 1, let go: the key's rate")
  assert_equal(own_rate_sends(context), 0, "nothing sent at the release")
  carried_move(context, 0.9, "from 1")
  carried_move(context, 0.5, "on toward 0")
  carried_move(context, 0, "to 0")
  assert_near(params:get("v1_buf_rate"), LATCHED.low, 1e-12, "arrived at 0: scene 1's rate")
end)

-- #1932: an entry equal in both scenes is no part of the morph's plan:
-- the morph moves no rate, so the key's stays, as a rate set by hand does
test("#1932: with both scenes at one rate the morph moves no rate, and the key's stays", function()
  local context = morph_latch(0.4, {high = LATCHED.low})
  params:set("morph", 1)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), LATCHED.key, 1e-9, "the key's rate")
  assert_equal(own_rate_sends(context), 0, "no rate sent")
end)

test("#1932: a reversal carries the rate on from where it is toward the other end; many small moves never step past their share", function()
  local context = morph_latch(0.4)
  carried_move(context, 0.6, "toward 1")
  carried_move(context, 0.5, "the reversal, toward 0")
  carried_move(context, 0.55, "back toward 1")
  context = morph_latch(0.4)
  for step = 41, 80 do carried_move(context, step / 100, "small move " .. step) end
  for step = 79, 60, -1 do carried_move(context, step / 100, "small move back " .. step) end
end)

-- #1932 (#2137): the carry on both axes. A four-scene pad: scenes 1 to 4
-- (the morph's A and B at y = 0, C and D at y = 1) at rates 0.5, 2, 1 and
-- 3, so the blend at (x, y) is 0.5 (1 - x)(1 - y) + 2 x(1 - y) + 1 (1 - x)y
-- + 3 xy. A3 is held under latch, the morph moved to x 0.4 (y 0), the key
-- let go. Each move then takes the rate toward the blend where the move's
-- direction from the last position meets the square's edge, by the move's
-- share of the way there (the edge's blend and the share are given, worked
-- by hand)
local PAD = {rates = {0.5, 2, 1, 3}, release_x = 0.4}
local function pad_latch()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  held_setup(context, S)
  held_from(S, 3)
  if not S.voices[1].active then toggle_voice(1) end
  for scene, rate in ipairs(PAD.rates) do
    params:set("v1_buf_rate", rate)
    capture_scene(scene)
  end
  params:set("v1_buf_rate", PAD.rates[1])
  params:set("midi_note_off", 1)
  midi_event({144, HELD.chord[1], 90})
  context.clock.run_for(0.2)
  params:set("morph", PAD.release_x)
  context.clock.run_for(0.5)
  assert_near(params:get("v1_buf_rate"), LATCHED.key, 1e-9, "the key held: its rate")
  midi_event({128, HELD.chord[1], 0})
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), LATCHED.key, 1e-9, "let go: the key's rate stays")
  return context, S
end
-- One move to (x, y), both set before the morph's next apply: the rate goes
-- from where it is toward the edge's blend by the share; returns the rate
local function pad_move(context, x, y, edge, share, label)
  local before = params:get("v1_buf_rate")
  params:set("morph", x)
  params:set("morph_y", y)
  context.clock.run_for(0.3)
  local after = params:get("v1_buf_rate")
  assert_near(after, before + (edge - before) * share, 1e-9,
    label .. ": on the line toward the edge's blend " .. edge .. " (" .. before .. " to " .. after .. ")")
  return after
end

test("#1932: on a four-scene pad, a morph y move carries the rate toward the y edge's blend (#2137)", function()
  local context = pad_latch()
  -- up from y 0: the edge point is (0.4, 1), C 0.6 and D 0.4: 1.8
  pad_move(context, 0.4, 0.5, 1.8, 0.5, "y 0.5, half way to the edge")
  pad_move(context, 0.4, 0.75, 1.8, 0.5, "on to y 0.75, half the rest")
  -- down: the edge point is (0.4, 0), A 0.6 and B 0.4: 1.1
  pad_move(context, 0.4, 0.5, 1.1, 1 / 3, "the reversal to y 0.5, a third of the way down")
  pad_move(context, 0.4, 1, 1.8, 1, "up to y 1, the edge")
  assert_near(params:get("v1_buf_rate"), 1.8, 1e-12, "arrived at the y edge: its blend")
  -- arrived, the carry is over: (0.4, 0.5) weighs A 0.3, B 0.2, C 0.3, D 0.2
  pad_move(context, 0.4, 0.5, 1.45, 1, "after the arrival, the blend again")
end)

test("#1932: on a four-scene pad, a diagonal morph move carries the rate toward the edge it meets first (#2137)", function()
  local context = pad_latch()
  -- (0.4, 0) to (0.5, 0.5): the y edge comes first, at (0.6, 1): C 0.4 and
  -- D 0.6: 2.2
  pad_move(context, 0.5, 0.5, 2.2, 0.5, "the first diagonal, half way to the y edge")
  -- (0.5, 0.5) to (0.7, 0.6): the x edge comes first, at (1, 0.75): B 0.25
  -- and D 0.75: 2.75, a share of 0.2 of 0.5
  pad_move(context, 0.7, 0.6, 2.75, 0.4, "the second diagonal, toward the x edge")
  -- (0.7, 0.6) to (1, 1): both edges at once, at D: 3
  pad_move(context, 1, 1, 3, 1, "on to the corner D")
  assert_near(params:get("v1_buf_rate"), 3, 1e-12, "arrived at D: scene 4's rate")
end)

test("#1932: the next key takes the rate and ends the carry; its own release starts a new one", function()
  local context = morph_latch(0.4)
  carried_move(context, 0.5, "carried")
  midi_event({144, 59, 90})
  context.clock.run_for(0.2)
  local key = 2 ^ ((59 - 64) / 12)
  assert_near(params:get("v1_buf_rate"), key, 1e-9, "the new key's rate")
  params:set("morph", 0.6)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), key, 1e-9, "held: the key's rate through the move")
  midi_event({128, 59, 0})
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), key, 1e-9, "let go: nothing heard")
  carried_move(context, 0.7, "carried on from the new key's rate")
end)

test("#1932: a recall, a fade, a stop, a source switch or a PSET load ends the carry: the next move writes the blend", function()
  local blend = LATCHED.low + 0.6 * (LATCHED.high - LATCHED.low)
  for _, case in ipairs({
    {"an instant recall", function() recall_scene(1, 0) end},
    {"a fade", function(context) recall_scene(2, 0.5); context.clock.run_for(1) end},
    {"a stop", function() toggle_voice(1) end},
    {"a source switch", function() params:set("v1_source", 2) end},
    {"a PSET load", function() params:write(1); params:read(1) end},
  }) do
    local context = morph_latch(0.4)
    carried_move(context, 0.5, case[1] .. ": carried first")
    case[2](context)
    context.clock.run_for(0.2)
    params:set("morph", 0.6)
    context.clock.run_for(0.3)
    assert_near(params:get("v1_buf_rate"), blend, 1e-9, case[1] .. ": the blend")
  end
end)

-- #1932: a new key ends the carry even when no morph move came while it
-- was held: let go in release mode with another key down, the morph's
-- next move writes the blend
test("#1932: a new key let go in release mode before any move ends the carry", function()
  local context = morph_latch(0.4)
  params:set("midi_note_off", 2)
  midi_event({144, 59, 90}); midi_event({144, 62, 90})
  midi_event({128, 59, 0})
  context.clock.run_for(0.2)
  params:set("morph", 0.5)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), LATCHED.low + 0.5 * (LATCHED.high - LATCHED.low), 1e-9, "the blend")
end)

-- #1932: arrived at an end, the carry is over: a hand turn of the rate
-- then meets the morph's next move as it would with no key ever held
test("#1932: the arrival ends the carry: after it the morph moves as with no key", function()
  local function after_hand_turn(context)
    params:set("morph", 1)
    context.clock.run_for(0.3)
    params:set("v1_buf_rate", 1)
    params:set("morph", 0.5)
    context.clock.run_for(0.3)
    return params:get("v1_buf_rate")
  end
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  held_setup(context, S)
  held_from(S, 3)
  if not S.voices[1].active then toggle_voice(1) end
  params:set("v1_buf_rate", LATCHED.low)
  capture_scene(1)
  params:set("v1_buf_rate", LATCHED.high)
  capture_scene(2)
  params:set("morph", 0.4)
  context.clock.run_for(0.5)
  local keyless = after_hand_turn(context)
  context = morph_latch(0.4)
  assert_near(after_hand_turn(context), keyless, 1e-9, "as with no key")
end)

-- #1932 (follow-up): a change of the note off or the channel mode
-- releases every MIDI note, and the latched own note sounds on as
-- nobody's: the carry goes on, and the next move does not jump
-- #1932 (follow-up 2): a stop ends the carry where the voice stops, so a
-- start before the morph's next apply finds none: a stop and a start with
-- no key, then a move, writes the blend; so does a stop and a start inside
-- one move, between the move and its apply
test("#1932: a stop ends the carry even when the voice starts again before the next move", function()
  local context = morph_latch(0.4)
  carried_move(context, 0.5, "carried first")
  toggle_voice(1); toggle_voice(1)
  context.clock.run_for(0.2)
  params:set("morph", 0.6)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), LATCHED.low + 0.6 * (LATCHED.high - LATCHED.low), 1e-9, "the blend")
  context = morph_latch(0.4)
  carried_move(context, 0.5, "carried first")
  params:set("morph", 0.6)
  toggle_voice(1); toggle_voice(1)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), LATCHED.low + 0.6 * (LATCHED.high - LATCHED.low), 1e-9,
    "inside one move: the blend")
  -- K3 on MAIN (the page the script starts on, voice 1 selected), twice
  context = morph_latch(0.4)
  carried_move(context, 0.5, "carried first")
  assert_equal(local_value("ui_page"), 1, "on MAIN")
  key(3, 1); key(3, 0)
  assert_true(not local_value("voices")[1].active, "K3 stopped voice 1")
  key(3, 1); key(3, 0)
  assert_true(local_value("voices")[1].active, "K3 started it again")
  params:set("morph", 0.6)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), LATCHED.low + 0.6 * (LATCHED.high - LATCHED.low), 1e-9, "K3: the blend")
end)

test("#1932: a change of the note off or the channel mode keeps the carry while the note sounds", function()
  for _, change in ipairs({{"the note off", "midi_note_off", 2}, {"the channel mode", "midi_channel_mode", 2}}) do
    local context, S = morph_latch(0.4)
    carried_move(context, 0.5, change[1] .. ": carried first")
    params:set(change[2], change[3])
    context.clock.run_for(0.2)
    assert_true(S.voices[1].active, change[1] .. ": the voice sounds on")
    carried_move(context, 0.6, change[1] .. ": the next move")
    carried_move(context, 1, change[1] .. ": on to the end")
    assert_near(params:get("v1_buf_rate"), LATCHED.high, 1e-12, change[1] .. ": arrived on scene 2's rate")
  end
end)

-- #1932 (follow-up): the carry ends at once when another note takes the
-- own slot, a move of the latched note included (its key pressed again);
-- a channel mode change after it leaves the note sounding, and the next move
-- writes the blend. An extra note beside the latched one (a step's chord
-- note) takes no rate: the carry goes on
test("#1932: the latched key pressed again ends the carry; an extra note beside it does not", function()
  local context, S = morph_latch(0.4)
  carried_move(context, 0.5, "carried first")
  midi_event({144, HELD.chord[1], 90})
  params:set("midi_channel_mode", 2)
  context.clock.run_for(0.2)
  assert_true(S.voices[1].active, "the voice sounds on")
  params:set("morph", 0.6)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), LATCHED.low + 0.6 * (LATCHED.high - LATCHED.low), 1e-9, "the blend")
  context, S = morph_latch(0.4)
  carried_move(context, 0.5, "carried first")
  assert_equal(S.lib.notes.play(1, {owner = "seq", key = 1, pitch = 70, velocity = 0.5, extra_only = true,
    set_own = function() end}), 2, "a step's chord note in slot 2")
  carried_move(context, 0.6, "the next move, still carried")
end)

test("#1932: nothing is carried for a key let go in release mode or on a synth voice", function()
  local blend = LATCHED.low + 0.5 * (LATCHED.high - LATCHED.low)
  local context = morph_latch(0.4, {note_off = 2, keys = {HELD.chord[1], HELD.chord[2]}})
  params:set("morph", 0.5)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), blend, 1e-9, "release mode: the blend")
  context = morph_latch(0.4, {from = "synth"})
  params:set("morph", 0.5)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), blend, 1e-9, "a synth voice: the blend")
end)

-- #2016: key 64 held (release mode) on voice 1, buffer 1 at key 60; scene
-- 16 has the voice on its synth with a stored buffer rate of 2, scene 15
-- on buffer 1 at rate 1. A recall of scene 16 writes the stored rate (the
-- own param is then freq, so the key does not stand in for it); back on
-- the buffer, by hand or by a recall, the held key's pitch comes back
local function held_synth_scene(context, S)
  held_setup(context, S)
  if not S.voices[1].active then toggle_voice(1) end
  params:set("v1_source", 2); params:set("v1_buf_rate", 1)
  capture_scene(15)
  params:set("v1_buf_rate", 2); params:set("v1_source", 1)
  capture_scene(16)
  params:set("v1_source", 2); params:set("v1_buf_rate", 1)
  params:set("midi_note_off", 2)
  midi_event({144, 64, 90})
  context.clock.run_for(0.3)
  local key_rate = 2 ^ (4 / 12)
  assert_near(params:get("v1_buf_rate"), key_rate, 1e-9, "the key's rate")
  recall_scene(16, 0)
  context.clock.run_for(0.3)
  assert_equal(params:get("v1_source"), 1, "on the synth")
  assert_near(params:get("v1_buf_rate"), 2, 1e-9, "the synth scene's stored rate")
  context.clear_engine_calls()
  return key_rate
end
local function last_own_rate_sent(context)
  local last
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    if call.args[1] == 0 and call.args[2] == "bufRate" then last = call.args[3] end
  end
  return last
end

test("#2016: a held own key takes its pitch back when a hand switch returns the voice to its buffer after a synth scene", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local key_rate = held_synth_scene(context, S)
  params:set("v1_source", 2)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), key_rate, 1e-9, "the held key's pitch against root 60")
  assert_near(last_own_rate_sent(context), key_rate, 1e-6, "and the last rate sent")
end)

test("#2016: a held own key takes its pitch back when a fade returns the voice to its buffer after a synth scene", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local key_rate = held_synth_scene(context, S)
  recall_scene(15, 0.5)
  context.clock.run_for(1.5)
  assert_near(params:get("v1_buf_rate"), key_rate, 1e-9, "the held key's pitch after the fade's landing")
  assert_near(last_own_rate_sent(context), key_rate, 1e-6, "and the last rate sent")
end)

-- #2016: a recall's switch re-pitches the held key even on one root and
-- with no rate written (follow_reference's switched): buffers 1 and 2 at
-- key 60, scenes 1 and 2 on each at rate 1; key 64 held, the rate turned
-- by hand under it (a live switch on one root keeps such a turn); the
-- morph crosses from scene 1 to 2, writing no rate
-- #2016: the input source's grain pitch, the same way: key 64 held on
-- voice 1 reading the input (the rate root, no file's key); scene 16 has
-- it on its synth with a stored grain pitch of 2; a recall of scene 16,
-- then a hand switch back to the input
test("#2016: a held own key takes its grain pitch back when a hand switch returns the voice to the input after a synth scene", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  held_setup(context, S)
  local input = S.constants.SOURCE_INPUT
  if not S.voices[1].active then toggle_voice(1) end
  params:set("v1_source", input); params:set("v1_grain_pitch", 2)
  params:set("v1_source", 1)
  capture_scene(16)
  params:set("v1_source", input); params:set("v1_grain_pitch", 1)
  params:set("midi_note_off", 2)
  midi_event({144, 64, 90})
  context.clock.run_for(0.3)
  local key_pitch = 2 ^ ((64 - S.lib.samples.rate_root(1)) / 12)
  assert_near(params:get("v1_grain_pitch"), key_pitch, 1e-9, "the key's grain pitch")
  recall_scene(16, 0)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_grain_pitch"), 2, 1e-9, "the synth scene's stored grain pitch")
  params:set("v1_source", input)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_grain_pitch"), key_pitch, 1e-9, "the held key's grain pitch again")
end)

-- #2016: a rate set while the voice is on its synth (by hand here; a
-- macro or LFO alike): key 64 held on buffer 1 (key 60), a hand switch to
-- the synth, the buffer rate set to 2, a hand switch back to the buffer
test("#2016: a held own key takes its pitch back after a rate set while its voice was on the synth", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  held_setup(context, S)
  if not S.voices[1].active then toggle_voice(1) end
  params:set("v1_source", 2); params:set("v1_buf_rate", 1)
  params:set("midi_note_off", 2)
  midi_event({144, 64, 90})
  context.clock.run_for(0.3)
  local key_rate = 2 ^ (4 / 12)
  assert_near(params:get("v1_buf_rate"), key_rate, 1e-9, "the key's rate")
  params:set("v1_source", 1)
  params:set("v1_buf_rate", 2)
  context.clock.run_for(0.3)
  params:set("v1_source", 2)
  context.clock.run_for(0.3)
  assert_near(params:get("v1_buf_rate"), key_rate, 1e-9, "the held key's pitch again")
end)

test("#2016: a morph crossing to another buffer on one root re-pitches the held key, though it writes no rate", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  for slot = 1, 2 do
    local file = context.audio_dir .. "one-root-" .. slot .. ".wav"
    context.audio.register(file, {channels = 2, frames = 192000, rate = 48000})
    load_buffer(slot, file)
    context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent, 4))
    assert_true(S.lib.samples.set(slot, "key", 60))
  end
  params:set("scene_sequencer_enabled", 0)
  params:set("midi_channel_mode", 1)
  if not S.voices[1].active then toggle_voice(1) end
  params:set("v1_buf_rate", 1)
  params:set("v1_source", 3); capture_scene(2)
  params:set("v1_source", 2); capture_scene(1)
  params:set("midi_note_off", 2)
  midi_event({144, 64, 90})
  context.clock.run_for(0.3)
  params:set("v1_buf_rate", 0.75)
  for _, position in ipairs({0.2, 0.6, 0.9}) do
    params:set("morph", position)
    context.clock.run_for(0.5)
  end
  assert_equal(params:get("v1_source"), 3, "crossed to buffer 2")
  assert_near(params:get("v1_buf_rate"), 2 ^ (4 / 12), 1e-9, "the held key's pitch")
end)

-- #2017: a morph crossing between scenes of equal rates on two roots (slot
-- 1 at key 60, slot 2 at key 64) writes no rate: only the recall path's
-- follows (S.lib.scenes.apply_entries) re-pitch the held key, A3 against
-- the new root
test("#2017: a morph crossing between equal rates on two roots re-pitches the held key", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  held_setup(context, S)
  if not S.voices[1].active then toggle_voice(1) end
  params:set("v1_source", 2); params:set("v1_buf_rate", 1); capture_scene(2)
  params:set("v1_source", 3); params:set("v1_buf_rate", 1); capture_scene(1)
  params:set("midi_note_off", 2)
  midi_event({144, HELD.chord[1], 90})
  context.clock.run_for(0.4)
  assert_near(params:get("v1_buf_rate"), 2 ^ ((HELD.chord[1] - 64) / 12), 1e-9, "A3 against root 64")
  for _, position in ipairs({0.1, 0.6, 0.9}) do
    params:set("morph", position)
    context.clock.run_for(0.5)
  end
  assert_equal(S.lib.samples.rate_root(1), 60, "crossed to slot 1")
  assert_near(params:get("v1_buf_rate"), 2 ^ ((HELD.chord[1] - 60) / 12), 1e-9, "A3 against root 60")
end)

-- #2071: a PSET load keeps a physically held own key's pitch, as a recall
-- does: the read sets the PSET's rate, then its hook sets the key's
-- against the root in force after the read, in either note off mode and
-- on a silent read too; the extra notes keep theirs. A PSET that puts the
-- voice on another buffer pitches the key against that buffer's root; one
-- that puts it on its synth leaves the PSET's stored rate (the own param
-- is then freq). Buffer 1 at key 60, buffer 2 at key 64; key 64 held
for _, mode in ipairs({"release", "latch"}) do
  for _, silent in ipairs({false, true}) do
    test("#2071: a " .. (silent and "silent " or "") .. "PSET load keeps the held own key's pitch (" .. mode .. ")", function()
      local context = load_strata(); finish_startup(context)
      local S = local_value("S")
      held_setup(context, S)
      if not S.voices[1].active then toggle_voice(1) end
      params:set("midi_note_off", mode == "release" and 2 or 1)
      local cases = {
        {"same buffer", function() params:set("v1_source", 2); params:set("v1_buf_rate", 2) end, 2 ^ (4 / 12)},
        {"other buffer", function() params:set("v1_source", 3); params:set("v1_buf_rate", 2) end, 1},
        {"synth", function() params:set("v1_source", 1); params:set("v1_buf_rate", 2) end, 2},
      }
      for index, case in ipairs(cases) do
        case[2]()
        params:write(index)
        params:set("v1_source", 2); params:set("v1_buf_rate", 1)
        midi_event({144, 64, 90})
        context.clock.run_for(0.3)
        assert_near(params:get("v1_buf_rate"), 2 ^ (4 / 12), 1e-9, case[1] .. ": the key's rate before")
        context.clear_engine_calls()
        params:read(index, silent)
        context.clock.run_for(0.5)
        assert_true(S.midi_state.held[1][128 + 64] == true, case[1] .. ": the key is still down")
        assert_near(params:get("v1_buf_rate"), case[3], 1e-9, case[1] .. ": the rate after the read")
        if case[1] ~= "synth" then
          assert_near(last_own_rate_sent(context), case[3], 1e-6, case[1] .. ": the last rate sent")
        end
        midi_event({128, 64, 0})
        context.clock.run_for(0.3)
      end
    end)
  end
end

test("a quantized voice's MIDI notes snap to the scale, in its freq or buffer rate", function()
  local context = load_strata(); finish_startup(context)
  params:set("scale", option_index("scale", "Minor Pentatonic"))  -- C, Eb, F, G, Bb
  params:set("v4_quantize", 1)
  local expected = { [60] = 60, [61] = 60, [62] = 63, [64] = 63, [66] = 65, [68] = 67, [69] = 70, [71] = 70, [72] = 72 }
  for note, tone in pairs(expected) do
    press(context, 4, note)
    assert_near(params:get("v4_freq"), freq_of(tone), 1e-6, "note " .. note .. " plays " .. tone)
  end
  -- a note past the freq range plays the scale's last tone inside it (Bb6: 2000 Hz is note 95.2)
  press(context, 4, 127)
  assert_near(params:get("v4_freq"), freq_of(94), 1e-6, "a high note plays the highest tone in range")
  press(context, 4, 0)
  assert_near(params:get("v4_freq"), freq_of(17), 1e-6, "a low note plays the lowest (F0: 20 Hz is note 15.5)")
  -- a buffer voice: rate from the snapped note
  params:set("v5_source", 3); params:set("v5_quantize", 1)
  press(context, 5, 66)
  assert_near(params:get("v5_buf_rate"), 2 ^ (5 / 12), 1e-9, "F#4 reads at F4's rate")
  -- quantize off: exact notes; scale off with quantize on: semitones
  press(context, 6, 66)
  assert_near(params:get("v6_freq"), freq_of(66), 1e-6, "an unquantized voice plays F#4")
  params:set("scale", 1)
  context.midi.send(1, { type = "note_on", note = 66, vel = 100, ch = 4 })
  assert_near(params:get("v4_freq"), freq_of(66), 1e-6, "scale off quantizes to semitones: F#4 stays")
  local rt = context.calls_named("retrigger"); assert_equal(rt[#rt].args[1], 3, "and the note still accents")
end)

-- SYSTEM > DEVICES moves a device between vports through update_devices()
-- only: neither midi.add nor midi.remove runs (#295)
test("a MIDI device moved off the selected port in SYSTEM > DEVICES gives up the notes it held", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  params:set("midi_note_off", 2)
  context.midi.plug(1, "keys"); next_frame(context)
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
  context.midi.send(1, { type = "pitchbend", val = 16383, ch = 3 })
  local midi_state = local_value("S").midi_state
  assert_true(voices[3].active and next(midi_state.held[3]) ~= nil, "a note holds voice 3")
  assert_true(midi_state.bend[3] > 1, "bent")
  show_page("SETUP")
  _menu.set_mode(true); context.midi.reassign(1, 2); _menu.set_mode(false)
  next_frame(context)
  for i = 1, local_value("NUM_VOICES") do
    assert_equal(next(midi_state.held[i]), nil, "no note held on voice " .. i)
  end
  assert_equal(next(midi_state.note_voice), nil, "no note remembered")
  assert_equal(midi_state.bend[3], 1, "the bend is centered")
  local shown = false
  for _, entry in ipairs(context.screen.texts) do if entry.text == "midi 1: none" then shown = true end end
  assert_true(shown, "SETUP shows the port as empty")
end)

test("a menu visit that moves nothing keeps the held notes", function()
  local context = load_strata(); finish_startup(context)
  params:set("midi_note_off", 2)
  context.midi.plug(1, "keys")
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
  local midi_state = local_value("S").midi_state
  _menu.set_mode(true); _menu.set_mode(false)
  assert_true(next(midi_state.held[3]) ~= nil, "the note is still held")
  context.midi.send(1, { type = "note_off", note = 60, vel = 0, ch = 3 })
  assert_equal(next(midi_state.held[3]), nil, "its note off releases it")
  assert_true(not local_value("voices")[3].active, "and the voice stops")
end)

test("a device moved onto the selected port in SYSTEM > DEVICES plays", function()
  local context = load_strata(); finish_startup(context)
  context.midi.plug(2, "keys")
  show_page("SETUP"); next_frame(context)
  local function screen_has(text)
    for _, entry in ipairs(context.screen.texts) do if entry.text == text then return true end end
    return false
  end
  assert_true(screen_has("midi 1: none"), "SETUP shows port 1 with no device")
  local pages = local_value("UI_PAGES")
  assert_true(not pages.screen_dirty, "nothing waits to be drawn")
  -- the move, then the reconcile alone (the menu's other close hooks ask for
  -- redraws too, so only a direct call shows what this one asks for)
  context.midi.reassign(2, 1)
  assert_true(not pages.screen_dirty, "the move itself asks for no redraw")
  local_value("S").lib.midi_in.reconcile()
  assert_true(pages.screen_dirty, "the reconcile requested a redraw")
  next_frame(context)
  assert_true(screen_has("midi 1: keys"), "SETUP shows the device's name")
  context.clear_engine_calls()
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 1 })
  assert_equal(#context.calls_named("retrigger"), 1, "port 1 plays")
end)

test("two MIDI devices swapped in SYSTEM > DEVICES give up the held notes", function()
  local context = load_strata(); finish_startup(context)
  params:set("midi_note_off", 2)
  context.midi.plug(1, "keys"); context.midi.plug(2, "pads")
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
  local midi_state = local_value("S").midi_state
  assert_true(next(midi_state.held[3]) ~= nil, "a note is held from port 1")
  show_page("SETUP"); next_frame(context)
  _menu.set_mode(true)
  -- as norns ends up: keys on port 2, pads on port 1
  context.midi.reassign(1, 2)  -- port 2 takes keys' name; port 1 becomes none
  midi.connect(1).name = "pads"; midi.update_devices()
  _menu.set_mode(false); next_frame(context)
  assert_equal(midi.connect(1).device.name, "pads", "pads is on port 1")
  assert_equal(midi.connect(2).device.name, "keys", "keys is on port 2")
  for i = 1, local_value("NUM_VOICES") do
    assert_equal(next(midi_state.held[i]), nil, "no note held on voice " .. i)
  end
  assert_equal(next(midi_state.note_voice), nil, "no note remembered")
  local shown = false
  for _, entry in ipairs(context.screen.texts) do if entry.text == "midi 1: pads" then shown = true end end
  assert_true(shown, "SETUP shows the other device's name")
end)

test("an unplug of the selected port's device, then a menu visit, resets once", function()
  local context = load_strata(); finish_startup(context)
  params:set("midi_note_off", 2)
  context.midi.plug(1, "keys")
  context.midi.send(1, { type = "note_on", note = 60, vel = 100, ch = 3 })
  local midi_state = local_value("S").midi_state
  context.midi.unplug(1)
  assert_equal(next(midi_state.held[3]), nil, "the unplug reset the notes")
  context.midi.plug(1, "keys")
  context.midi.send(1, { type = "note_on", note = 62, vel = 100, ch = 3 })
  _menu.set_mode(true); _menu.set_mode(false)
  assert_true(midi_state.held[3][key_of(3, 62)], "the new note survives the menu visit: no second reset")
end)

-- 3.5: chords through the allocator (S.lib.notes), latch and release,
-- pressure, MPE and the note tap (design §5)

test("a second held key adds a note where 3.4 re-pitched", function()
  local context = load_strata(); finish_startup(context)
  local notes = local_value("S").lib.notes
  context.clear_engine_calls()
  note_on(context, 1, 60, 100)
  assert_near(params:get("v1_freq"), 261.6256, 1e-3, "the voice's own note sets its freq")
  local accents = context.calls_named("retrigger")
  assert_equal(#accents, 1); assert_equal(accents[1].args[1], 0); assert_near(accents[1].args[2], 100 / 127, 1e-9)
  assert_equal(#context.calls_named("noteOn"), 0, "the own note sends no noteOn")
  context.clear_engine_calls()
  note_on(context, 1, 64, 100)
  assert_near(params:get("v1_freq"), 261.6256, 1e-3, "the own note keeps its pitch")
  assert_equal(call_names(context, { noteExpression = true, noteOn = true, retrigger = true }), "noteExpression, noteOn",
    "an extra note: its expression, then its noteOn, and no accent")
  local expression = context.calls_named("noteExpression")[1].args
  for index, value in ipairs({ 0, 1, 1, 1, 0, 0, 0 }) do assert_equal(expression[index], value, "noteExpression " .. index) end
  local on = context.calls_named("noteOn")[1].args
  assert_equal(on[1], 0); assert_equal(on[2], 1); assert_equal(on[3], 64)
  assert_near(on[4], 329.6276, 1e-3); assert_near(on[5], 1.259921, 1e-6); assert_near(on[6], 100 / 127, 1e-9)
  assert_equal(notes.held(1), 2, "voice 1 holds two notes")
end)

test("with the note cap at 1 every key plays as 3.4", function()
  local context = load_strata(); finish_startup(context)
  params:set("v1_note_cap", 1)
  context.clear_engine_calls()
  note_on(context, 1, 60, 100)
  local first = call_names(context)
  context.clear_engine_calls()
  note_on(context, 1, 64, 90)   -- the first key still down
  assert_near(params:get("v1_freq"), 329.6276, 1e-3, "the second key re-pitches the voice")
  assert_equal(call_names(context), first, "the same messages as the first key")
  assert_true(first:find("retrigger", 1, true) ~= nil, "a retrigger")
  local accents = context.calls_named("retrigger"); assert_near(accents[1].args[2], 90 / 127, 1e-9)
  assert_equal(#context.calls_named("noteOn") + #context.calls_named("noteExpression"), 0, "no note command")
  assert_equal(local_value("S").lib.notes.held(1), 1)
end)

test("latch: lifting changes nothing, and the next chord's first key replaces the chord", function()
  local context = load_strata(); finish_startup(context)
  local notes = local_value("S").lib.notes
  for _, note in ipairs({ 60, 64, 67 }) do note_on(context, 1, note) end
  context.clear_engine_calls()
  for _, note in ipairs({ 60, 64, 67 }) do note_off(context, 1, note) end
  lfo_step(context)
  assert_equal(#context.engine_calls, 0, "the lifts send nothing")
  assert_true(local_value("voices")[1].active, "the voice runs")
  assert_equal(notes.held(1), 3, "the chord sounds on")
  context.clear_engine_calls()
  note_on(context, 1, 62)
  assert_equal(call_names(context, { noteOff = true, retrigger = true }), "noteOff, noteOff, retrigger",
    "the chord's extra notes released, then the new key accented")
  local offs = context.calls_named("noteOff")
  assert_equal(offs[1].args[1], 0); assert_equal(offs[1].args[2], 1); assert_equal(offs[1].args[3], 0)
  assert_equal(offs[2].args[1], 0); assert_equal(offs[2].args[2], 2); assert_equal(offs[2].args[3], 0)
  assert_near(params:get("v1_freq"), 293.6648, 1e-3, "the new key is the own note")
  assert_equal(notes.held(1), 1); assert_equal(notes.pool_used(), 0)
  -- the next key while one is down adds to the chord
  note_on(context, 1, 65)
  assert_equal(notes.held(1), 2)
end)

test("release: each key's note ends with its key, the own note parks, the voice stops with the last", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  params:set("midi_note_off", 2)
  assert_true(voices[1].active, "voice 1 runs from the start: the norns started it")
  note_on(context, 1, 60); note_on(context, 1, 64)
  context.clear_engine_calls()
  note_off(context, 1, 60)
  assert_equal(call_names(context), "noteOff", "the own note parks")
  local off = context.calls_named("noteOff")[1].args
  assert_equal(off[1], 0); assert_equal(off[2], 0); assert_equal(off[3], 0)
  assert_true(voices[1].active, "another key is down")
  context.clear_engine_calls()
  note_off(context, 1, 64)
  assert_equal(call_names(context, { noteOff = true, noteOn = true, voiceOff = true }), "voiceOff",
    "the last key stops the voice, which ends its notes: no release or unpark before it")
  assert_equal(context.calls_named("voiceOff")[1].args[1], 0)
  assert_true(not voices[1].active, "a voice the norns started stops with its last key")
  -- a voice a key started stops too
  note_on(context, 3, 60)
  assert_true(voices[3].active)
  note_off(context, 3, 60)
  assert_true(not voices[3].active)
end)

-- 3.8 (design §4.3, package 2b): on an arpeggiating voice a held chord is
-- the list. A key struck again while latched neither adds a step nor
-- restarts the voice
test("C-E-G latched, E struck again: list still {0, 4, 7}, one retrigger", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("v1_arp", S.lib.arp.ARP.mode_index.up)
  note_on(context, 1, 60); note_on(context, 1, 64); note_on(context, 1, 67)
  note_off(context, 1, 64)  -- latched; C and G still down
  lfo_step(context)
  context.clear_engine_calls()
  note_on(context, 1, 64)
  lfo_step(context)
  local list_messages = 0
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    if call.args[2]:match("^interval%d$") or call.args[2] == "intervalCount" then list_messages = list_messages + 1 end
  end
  assert_equal(list_messages, 0, "the list unchanged: no list message (fix round 1)")
  assert_equal(table.concat(S.lib.arp.list(1, {}), ","), "0,4,7", "still {0, 4, 7}")
  assert_equal(#context.calls_named("retrigger"), 1, "one retrigger")
  assert_equal(#context.calls_named("voiceOn") + #context.calls_named("noteOn"), 0, "no start, no note")
  assert_equal(#S.lib.arp.held(1), 2, "E held once")
end)

test("midi_note_off offers latch and release, latch the default", function()
  load_strata()
  local S = local_value("S")
  assert_equal(#S.lib.midi_in.MIDI.note_off_options, 2, "two options")
  assert_equal(S.lib.midi_in.MIDI.note_off_options[1], "latch")
  assert_equal(S.lib.midi_in.MIDI.note_off_options[2], "release")
  local param = params:lookup_param("midi_note_off")
  assert_equal(param.count, 2, "the param offers the two")
  assert_equal(params:get("midi_note_off"), 1, "the default index")
  assert_equal(params:string("midi_note_off"), "latch", "the default")
end)

test("the note off mode is the option in every channel mode", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local midi_in = S.lib.midi_in
  for mode = 1, 4 do
    params:set("midi_channel_mode", mode)
    params:set("midi_note_off", 1); assert_equal(midi_in.note_off_mode(), "latch", "latch in mode " .. mode)
    params:set("midi_note_off", 2); assert_equal(midi_in.note_off_mode(), "release", "release in mode " .. mode)
  end
  -- mpe selected, the default: lifting the key leaves the voice running
  params:set("midi_note_off", 1)
  params:set("midi_channel_mode", 3)
  S.selected_voice = 1
  press(context, 2, 60)
  assert_true(S.voices[1].active, "latch in mpe selected")
  -- and release: lifting the key ends the note and stops the voice
  S.lib.ui_keys.select_voice_by(1)
  params:set("midi_note_off", 2)
  press(context, 3, 62)
  assert_true(not S.voices[2].active, "release in mpe selected")
end)

test("a note off goes to the voices its note on played", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("midi_channel_mode", 2); params:set("midi_note_off", 2)
  S.selected_voice = 1
  note_on(context, 1, 60)
  S.selected_voice = 2
  context.clear_engine_calls()
  note_off(context, 1, 60)
  local stops = context.calls_named("voiceOff")
  assert_equal(#stops, 1); assert_equal(stops[1].args[1], 0, "the release reaches voice 1")
  assert_true(S.voices[2].active, "the newly selected voice is left alone")
  assert_equal(S.midi_state.note_voice[1], nil, "nothing remembered")
end)

test("an input voice takes its pitch from a note", function()
  local context = load_strata(); finish_startup(context)
  params:set("v1_source", 10)
  local freq = params:get("v1_freq")
  press(context, 1, 72)
  assert_near(params:get("v1_grain_pitch"), 2, 1e-9, "note 72 plays at 2")
  press(context, 1, 48)
  assert_near(params:get("v1_grain_pitch"), 0.5, 1e-9, "note 48 at 0.5")
  press(context, 1, 0)
  assert_near(params:get("v1_grain_pitch"), 0.25, 1e-9, "clamped to 0.25")
  assert_equal(params:get("v1_freq"), freq, "the freq is left alone")
  -- an extra note on an input voice: its own rate
  note_on(context, 1, 60); context.clear_engine_calls(); note_on(context, 1, 67)
  local on = context.calls_named("noteOn")[1].args
  assert_equal(on[2], 1); assert_near(on[5], 2 ^ (7 / 12), 1e-9, "a fifth up")
end)

test("a quantized voice's every note is snapped", function()
  local context = load_strata(); finish_startup(context)
  params:set("scale", option_index("scale", "Major"))
  params:set("v1_quantize", 1)
  note_on(context, 1, 61)
  assert_near(params:get("v1_freq"), freq_of(60), 1e-6, "the own note: C#4 plays C4")
  context.clear_engine_calls()
  note_on(context, 1, 66)
  local on = context.calls_named("noteOn")[1].args
  assert_equal(on[2], 1, "an extra note"); assert_equal(on[3], 65, "F#4 plays F4")
  assert_near(on[4], freq_of(65), 1e-6); assert_near(on[5], 2 ^ (5 / 12), 1e-9)
  assert_near(params:get("v1_freq"), freq_of(60), 1e-6, "the own note is unchanged")
  context.clear_engine_calls()
  note_on(context, 2, 66)
  assert_near(params:get("v2_freq"), freq_of(66), 1e-6, "an unquantized voice plays F#4")
end)

test("mpe selected: a chord on member channels plays the selected voice, each note with its channel's values", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("midi_channel_mode", 3)
  S.selected_voice = 2
  context.midi.send(1, { type = "pitchbend", val = 9216, ch = 2 })
  context.midi.send(1, { type = "channel_pressure", val = 64, ch = 2 })
  context.midi.send(1, { type = "cc", cc = 74, val = 32, ch = 2 })
  context.clear_engine_calls()
  note_on(context, 2, 60)
  -- 2 ^ ((1024 / 8192) * 48 / 12) = 2 ^ 0.5; pressure 64 on amp at 100 %; the slide from where the touch began: 0
  local first = expressions(context, 2, 1)
  assert_equal(#first, 1, "the own note's first expression")
  assert_near(first[1].bend, 2 ^ 0.5, 1e-9); assert_near(first[1].amp, 1 + 64 / 127, 1e-9)
  assert_equal(first[1].position, 0); assert_equal(first[1].size, 0); assert_equal(first[1].main, 0)
  assert_near(params:get("v2_freq"), 261.6256, 1e-3)
  note_on(context, 3, 64)
  assert_equal(S.lib.notes.held(2), 2, "voice 2 holds two notes")
  local second = expressions(context, 2, 2)
  assert_equal(#second, 1); assert_equal(second[1].bend, 1, "channel 3 is unbent"); assert_equal(second[1].amp, 1)
  assert_equal(S.lib.notes.held(1), 0, "voice 1 plays nothing")
  for _, call in ipairs(context.calls_named("setVoiceParam")) do
    assert_true(call.args[2] ~= "bend", "the voice's own bend is not used")
  end
end)

test("mpe: a member channel's bend, pressure and slide update its held notes only", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("midi_channel_mode", 3)
  S.selected_voice = 2
  note_on(context, 2, 60); note_on(context, 3, 64)
  lfo_step(context, 2)
  context.clear_engine_calls()
  context.midi.send(1, { type = "channel_pressure", val = 127, ch = 3 })
  lfo_step(context)
  assert_equal(#expressions(context, 2, 1), 0, "channel 2's note is untouched")
  local pressed = expressions(context, 2, 2)
  assert_equal(#pressed, 1); assert_near(pressed[1].amp, 2, 1e-9, "channel 3's note: full pressure on amp")
  context.clear_engine_calls()
  context.midi.send(1, { type = "cc", cc = 74, val = 127, ch = 2 })
  lfo_step(context)
  local slid = expressions(context, 2, 1)
  assert_equal(#slid, 1); assert_near(slid[1].main, 0.5, 1e-9, "channel 2's slide on main at 50 %")
  assert_equal(#expressions(context, 2, 2), 0)
  -- the master channel's bend moves both
  context.clear_engine_calls()
  context.midi.send(1, { type = "pitchbend", val = 16383, ch = 1 })
  lfo_step(context)
  local master = 2 ^ ((8191 / 8192) * 2 / 12)
  for slot = 1, 2 do
    local list = expressions(context, 2, slot)
    assert_equal(#list, 1, "slot " .. slot); assert_near(list[1].bend, master, 1e-9, "slot " .. slot .. " bent")
  end
  assert_equal(#context.calls_named("setVoiceParam"), 0, "no voice bend in the MPE modes")
end)

test("mpe split: a note plays every voice whose zone and range hold it", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local notes = S.lib.notes
  params:set("midi_channel_mode", 4); params:set("midi_note_off", 2)
  params:set("mpe_lower_members", 7); params:set("mpe_upper_members", 7)
  params:set("v3_zone", option_index("v3_zone", "lower"))
  params:set("v3_zone_low", 60); params:set("v3_zone_high", 72)
  note_on(context, 2, 64)
  assert_equal(notes.held(1), 1, "voice 1, lower 0-127"); assert_equal(notes.held(3), 1, "voice 3, lower 60-72")
  assert_true(S.voices[3].active, "voice 3 started"); assert_equal(notes.held(2), 0, "voice 2 is upper")
  local list = S.midi_state.note_voice[2][64]
  assert_equal(#list, 2); assert_equal(list[1], 1); assert_equal(list[2], 3)
  note_on(context, 2, 50)
  assert_equal(notes.held(1), 2, "below voice 3's range: voice 1 only"); assert_equal(notes.held(3), 1)
  note_on(context, 15, 60)
  assert_equal(notes.held(2), 1, "an upper member plays voice 2")
  note_on(context, 1, 62)
  assert_equal(notes.held(1), 3, "the lower master plays the lower zone"); assert_equal(notes.held(3), 2)
  note_off(context, 1, 62)
  note_off(context, 2, 64)   -- release
  assert_true(not S.voices[3].active, "voice 3 stops with its last key")
  assert_true(S.voices[1].active, "voice 1 still holds a key"); assert_equal(notes.held(1), 1)
  -- a channel in neither zone plays nothing
  params:set("mpe_upper_members", 0); params:set("mpe_lower_members", 3)
  context.clear_engine_calls()
  note_on(context, 9, 60)
  assert_equal(#context.engine_calls, 0, "channel 9 is in neither zone")
end)

test("the plain modes: poly aftertouch is its note's pressure, channel pressure every held note's", function()
  local context = load_strata(); finish_startup(context)
  note_on(context, 1, 60); note_on(context, 1, 64); note_on(context, 2, 62)
  lfo_step(context, 2)
  context.clear_engine_calls()
  context.midi.send(1, { type = "key_pressure", note = 64, val = 127, ch = 1 })
  lfo_step(context)
  assert_equal(#expressions(context, 1, 1), 0, "note 60 is untouched")
  local pressed = expressions(context, 1, 2)
  assert_equal(#pressed, 1); assert_near(pressed[1].amp, 2, 1e-9, "note 64's pressure on amp")
  assert_equal(#context.calls_named("noteExpression"), 1, "voice 2's note is untouched")
  context.clear_engine_calls()
  context.midi.send(1, { type = "channel_pressure", val = 64, ch = 1 })
  lfo_step(context)
  for slot = 1, 2 do
    local list = expressions(context, 1, slot)
    assert_equal(#list, 1, "slot " .. slot); assert_near(list[1].amp, 1 + 64 / 127, 1e-9, "slot " .. slot)
  end
  assert_equal(#expressions(context, 2, 1), 0, "channel 2's note is untouched")
  -- a new key takes its channel's pressure as its first expression
  context.clear_engine_calls()
  note_on(context, 1, 67)
  assert_equal(call_names(context, { noteExpression = true, noteOn = true }), "noteExpression, noteOn")
  assert_near(expressions(context, 1, 3)[1].amp, 1 + 64 / 127, 1e-9)
  -- CC74 is not read in the plain modes; the bend is the voice's
  lfo_step(context, 2); context.clear_engine_calls()
  context.midi.send(1, { type = "cc", cc = 74, val = 127, ch = 1 })
  lfo_step(context)
  assert_equal(#context.engine_calls, 0, "CC74 moves nothing")
  context.midi.send(1, { type = "pitchbend", val = 16383, ch = 1 })
  assert_equal(context.calls_named("setVoiceParam")[1].args[2], "bend")
  assert_equal(#context.calls_named("noteExpression"), 0, "the voice's bend bends every note")
  -- a re-pressed latched key takes pressure again (its old touch is forgotten)
  note_off(context, 1, 60)                                  -- latched at its pressure
  context.midi.send(1, { type = "channel_pressure", val = 0, ch = 1 })
  lfo_step(context, 2); context.clear_engine_calls()
  note_on(context, 1, 60)                                   -- 64 and 67 still down
  assert_near(expressions(context, 1, 1)[1].amp, 1, 1e-9, "the new touch starts at the channel's 0")
  context.clear_engine_calls()
  context.midi.send(1, { type = "channel_pressure", val = 127, ch = 1 })
  lfo_step(context)
  assert_near(expressions(context, 1, 1)[1].amp, 2, 1e-9, "and takes pressure")
end)

test("latch: a lifted key keeps the highest pressure its touch reached", function()
  local context = load_strata(); finish_startup(context)
  note_on(context, 1, 60); note_on(context, 1, 64)
  context.midi.send(1, { type = "key_pressure", note = 60, val = 127, ch = 1 })
  context.midi.send(1, { type = "key_pressure", note = 60, val = 32, ch = 1 })
  lfo_step(context, 2)
  context.clear_engine_calls()
  note_off(context, 1, 60)
  lfo_step(context)
  local kept = expressions(context, 1, 1)
  assert_equal(#kept, 1, "the lift hands the peak over"); assert_near(kept[1].amp, 2, 1e-9, "full pressure, its peak")
  -- in release mode the lift ends the note instead
  params:set("midi_note_off", 2)
  note_on(context, 1, 60); note_on(context, 1, 67)
  context.clear_engine_calls()
  note_off(context, 1, 67)
  assert_equal(call_names(context, { noteOff = true, noteExpression = true }), "noteOff")
end)

-- No voice is left with a MIDI note in any slot, and no running voice's own
-- note is parked: a parked own note is silent and nothing could unpark it
local function assert_nothing_parked(S, name)
  for voice = 1, S.constants.NUM_VOICES do
    for _, used in ipairs(S.lib.notes.slots(voice)) do
      assert_true(used.owner ~= "midi", name .. ": voice " .. voice .. " slot " .. used.slot .. " holds a MIDI note")
      assert_true(not (used.parked and S.voices[voice].active),
        name .. ": voice " .. voice .. " runs silent on a parked own note")
    end
  end
end

test("a port change, an unplug, a mode change and a panic release every MIDI note and empty the pool's count", function()
  local resetters = {
    { name = "a port change", run = function() params:set("midi_device", 2) end },
    { name = "an unplug", run = function(context) context.midi.unplug(1) end },
    { name = "a channel mode change", run = function(_, mode) params:set("midi_channel_mode", mode == 1 and 2 or 1) end },
    { name = "all notes off", run = function(context) context.midi.send(1, { type = "cc", cc = 123, val = 0, ch = 1 }) end },
    { name = "all sound off", run = function(context) context.midi.send(1, { type = "cc", cc = 120, val = 0, ch = 1 }) end },
    { name = "a member count change", modes = { 3 }, run = function() params:set("mpe_lower_members", 7) end },
    { name = "a zone change", modes = { 4 }, run = function() params:set("v1_zone_high", 100) end },
    { name = "reset_midi_input", run = function() reset_midi_input() end },
  }
  for _, resetter in ipairs(resetters) do
    for _, mode in ipairs(resetter.modes or { 1, 3 }) do
      local name = resetter.name .. " in mode " .. mode
      local context = load_strata(); finish_startup(context)
      local S = local_value("S")
      context.midi.plug(1, "keys")
      params:set("midi_channel_mode", mode)
      params:set("midi_note_off", 1)    -- latch in every mode
      S.selected_voice = 1
      local mpe = mode >= 3
      if mpe then context.midi.send(1, { type = "channel_pressure", val = 64, ch = 2 }) end
      -- a latched chord of four on voice 1: member channels 2-5 in the MPE modes, channel 1 in per voice
      local chord = { 60, 64, 67, 71 }
      for index, note in ipairs(chord) do note_on(context, mpe and index + 1 or 1, note) end
      for index, note in ipairs(chord) do note_off(context, mpe and index + 1 or 1, note) end
      assert_equal(S.lib.notes.held(1), 4, name .. ": the chord sounds")
      assert_equal(S.lib.notes.pool_used(), 3, name .. ": three extra notes")
      if mpe then assert_near(S.lib.mpe.values(2).pressure, 64 / 127, 1e-9) end
      resetter.run(context, mode)
      for voice = 1, S.constants.NUM_VOICES do
        assert_true(S.lib.notes.held(voice) <= 1, name .. ": voice " .. voice .. " holds " .. S.lib.notes.held(voice))
      end
      assert_equal(S.lib.notes.pool_used(), 0, name .. ": the pool is empty")
      assert_equal(next(S.midi_state.note_voice), nil, name .. ": no key remembered")
      assert_equal(S.lib.mpe.values(2).pressure, nil, name .. ": the MPE state is reset")
      assert_nothing_parked(S, name)
    end
  end
  -- a reset whose new behavior is latch parks nothing and leaves no own note
  -- parked silent: one parked already returns, unaccented, as the voice's
  -- drone when the voice's last note ends (ruling 39)
  local function seq_note(pitch)
    return { owner = "seq", key = "chord", pitch = pitch, velocity = 0.5, set_own = function() end, extra_only = true }
  end
  local probes = {
    { name = "mpe selected, release to latch with the own note parked", run = function(context, S)
      params:set("midi_channel_mode", 3); S.selected_voice = 1; params:set("midi_note_off", 2)
      note_on(context, 2, 60); note_on(context, 3, 64); note_off(context, 2, 60)   -- release; the own note parks
      assert_true(S.lib.notes.slots(1)[1].parked, "the own note parked")
      context.clear_engine_calls()
      params:set("midi_note_off", 1)                                              -- the reset reads latch
      assert_equal(call_names(context, { noteOff = true, noteOn = true, voiceOff = true }), "noteOff, noteOn",
        "the extra note ends, the voice's last: its own note returns")
      local back = context.calls_named("noteOn")[1].args
      assert_equal(back[2], 0, "on slot 0"); assert_equal(back[6], 0, "unaccented")
      note_off(context, 3, 64)
    end },
    { name = "the own note parked under a sequenced note, then an unplug under latch", run = function(context, S)
      params:set("midi_note_off", 2)
      note_on(context, 1, 60); note_on(context, 1, 64)
      assert_equal(S.lib.notes.play(1, seq_note(67)), 3, "the sequencer's note in slot 3")
      note_off(context, 1, 60)                                                     -- parks under 64 and the sequencer's
      params:set("midi_note_off", 1)                                               -- a reset under latch: 64 ends
      assert_true(S.lib.notes.slots(1)[1].parked, "still parked under the sequencer's note")
      context.clear_engine_calls()
      context.midi.unplug(1)
      assert_equal(#context.engine_calls, 0, "a reset meeting the parked note sends nothing")
      assert_true(S.voices[1].active and S.lib.notes.find(1, "seq", "chord") == 3, "the sequencer's note plays on")
      S.lib.notes.release(1, "seq", "chord")                                       -- the voice's last note ends
      assert_equal(call_names(context, { noteOff = true, noteOn = true, voiceOff = true }), "noteOff, noteOn",
        "the own note returns as the sequencer's note ends")
      assert_equal(context.calls_named("noteOn")[1].args[6], 0, "unaccented")
    end },
  }
  for _, probe in ipairs(probes) do
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    context.midi.plug(1, "keys")
    assert_true(S.voices[1].active, probe.name .. ": voice 1 runs from the start")
    probe.run(context, S)
    assert_nothing_parked(S, probe.name)
    assert_true(S.voices[1].active, probe.name .. ": voice 1 sounds on as its drone")
    assert_equal(S.lib.notes.held(1), 0, probe.name); assert_equal(S.lib.notes.pool_used(), 0, probe.name)
    -- a later panic and key find nothing stuck
    context.midi.send(1, { type = "cc", cc = 123, val = 0, ch = 1 })
    note_on(context, 1, 62)
    assert_true(S.voices[1].active and S.lib.notes.find(1, "midi", key_of(1, 62)) == 1, probe.name .. ": the next key plays")
  end
end)

-- The review's probe: a reset under latch never stops or cuts a voice
-- another owner plays
test("a reset under latch forgets MIDI's notes and leaves another owner's playing", function()
  local resets = {
    { name = "a port change", run = function() params:set("midi_device", 2) end },
    { name = "an unplug", run = function(context) context.midi.unplug(1) end },
    { name = "a channel mode change", run = function() params:set("midi_channel_mode", 2) end },
  }
  for _, reset in ipairs(resets) do
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    context.midi.plug(1, "keys")
    press(context, 1, 60)                                -- latched: MIDI's own note on voice 1
    assert_equal(S.lib.notes.play(1, { owner = "seq", key = "step", pitch = 67, velocity = 0.5,
      set_own = function() end, extra_only = true }), 2, reset.name .. ": a sequenced note in slot 2")
    context.clear_engine_calls()
    reset.run(context)
    assert_equal(#context.calls_named("voiceOff"), 0, reset.name .. ": no voiceOff")
    for _, call in ipairs(context.calls_named("noteOff")) do
      assert_true(not (call.args[1] == 0 and call.args[2] == 1), reset.name .. ": the sequencer's slot is not ended")
    end
    assert_equal(#context.calls_named("noteOff"), 0, reset.name .. ": nothing parked or released")
    assert_true(S.voices[1].active, reset.name .. ": voice 1 runs")
    assert_equal(S.lib.notes.find(1, "seq", "step"), 2, reset.name .. ": the sequencer's note plays on")
    assert_nothing_parked(S, reset.name)
  end
end)

test("a note off change releases every MIDI note, as a channel mode change does", function()
  -- release to latch, the own note parked under a held key
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("midi_note_off", 2)
  for _, note in ipairs({ 60, 64, 67 }) do note_on(context, 1, note) end
  note_off(context, 1, 60)
  assert_true(S.lib.notes.slots(1)[1].parked, "the own note parked")
  context.clear_engine_calls()
  params:set("midi_note_off", 1)
  assert_nothing_parked(S, "release to latch")
  assert_true(S.voices[1].active, "release to latch: the voice sounds on")
  assert_equal(call_names(context, { noteOff = true, noteOn = true, voiceOff = true }), "noteOff, noteOff, noteOn",
    "the extra notes end, then the own note returns as the voice's drone")
  assert_equal(context.calls_named("noteOn")[1].args[6], 0, "unaccented")
  assert_equal(next(S.midi_state.held[1]), nil, "no key held"); assert_equal(next(S.midi_state.note_voice), nil)
  context.clear_engine_calls()
  note_off(context, 1, 64); note_off(context, 1, 67)
  assert_equal(#context.engine_calls, 0, "the keys' later lifts send nothing")
  -- latch to release, a chord held
  context = load_strata(); finish_startup(context)
  S = local_value("S")
  params:set("midi_note_off", 1)
  for _, note in ipairs({ 60, 64, 67 }) do note_on(context, 1, note) end
  params:set("midi_note_off", 2)
  assert_nothing_parked(S, "latch to release")
  assert_true(not S.voices[1].active, "latch to release: the voice whose keys were down stops")
  assert_equal(S.lib.notes.pool_used(), 0)
  -- latch to release, a chord latched with every key up: the extra notes
  -- go, the own note sounds on as latch left it
  params:set("midi_note_off", 1)
  for _, note in ipairs({ 60, 64, 67 }) do note_on(context, 2, note) end
  for _, note in ipairs({ 60, 64, 67 }) do note_off(context, 2, note) end
  assert_equal(S.lib.notes.held(2), 3)
  params:set("midi_note_off", 2)
  assert_nothing_parked(S, "a latched chord to release")
  assert_true(S.voices[2].active, "voice 2 sounds on"); assert_equal(S.lib.notes.pool_used(), 0)
end)

test("the layout hook acts only in the MPE modes, and a second run sends nothing", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  -- per voice: a zone edit leaves a latched chord and held keys alone
  for _, note in ipairs({ 60, 64, 67 }) do note_on(context, 1, note) end
  for _, note in ipairs({ 60, 64, 67 }) do note_off(context, 1, note) end
  note_on(context, 3, 60)
  context.clear_engine_calls()
  params:set("v5_zone_high", 100)
  assert_equal(#context.engine_calls, 0, "per voice: nothing sent")
  assert_equal(S.lib.notes.held(1), 3, "the latched chord sounds on")
  assert_true(S.midi_state.held[3][key_of(3, 60)], "the key stays down")
  -- mpe selected: the first change releases, the second finds nothing to send
  params:set("midi_channel_mode", 3); S.selected_voice = 1
  params:set("midi_note_off", 1)
  for index, note in ipairs({ 60, 64, 67 }) do note_on(context, index + 1, note) end
  for index, note in ipairs({ 60, 64, 67 }) do note_off(context, index + 1, note) end
  assert_equal(S.lib.notes.held(1), 3)
  params:set("v5_zone_high", 90)
  assert_equal(S.lib.notes.held(1), 0, "the first run releases"); assert_equal(S.lib.notes.pool_used(), 0)
  context.clear_engine_calls()
  params:set("v5_zone_high", 80)
  assert_equal(#context.engine_calls, 0, "the second run sends nothing")
  assert_nothing_parked(S, "the second run")
end)

-- #688: the lower zone's master bend range, set by RPN 0 through the MIDI handler
local function set_master_range(context, semitones)
  context.midi.send(1, { type = "cc", cc = 101, val = 0, ch = 1 })
  context.midi.send(1, { type = "cc", cc = 100, val = 0, ch = 1 })
  context.midi.send(1, { type = "cc", cc = 6, val = semitones, ch = 1 })
end
-- the ratio a lower member plays at a full-up master bend (the master back to center after)
local function master_bend_ratio(context, S, port)
  context.midi.send(port or 1, { type = "pitchbend", val = 16383, ch = 1 })
  local ratio = S.lib.mpe.values(2).bend
  context.midi.send(port or 1, { type = "pitchbend", val = 8192, ch = 1 })
  return ratio
end
for _, change in ipairs({"menu", "silent PSET", "zone reset"}) do
  test("a held MPE note follows a bend range change by " .. change .. " (#1236)", function()
    local c = load_strata(); finish_startup(c)
    params:set("midi_channel_mode", 3)
    local pset = c.data_dir .. "bend.pset"
    if change == "silent PSET" then
      params:set("mpe_bend_range", 12); params:write(pset); params:set("mpe_bend_range", 48)
    end
    local master = change == "zone reset"
    if master then set_master_range(c, 48) end
    c.midi.send(1, {type = "pitchbend", ch = master and 1 or 2, val = 12288})
    note_on(c, 2, 60)
    lfo_step(c, 2)
    local S = local_value("S")
    assert_near(S.lib.notes.expression(1, 1).bend, 4, 1e-9)
    c.clear_engine_calls()
    if master then
      c.midi.send(1, {type = "cc", ch = 1, cc = 100, val = 6})
      c.midi.send(1, {type = "cc", ch = 1, cc = 6, val = params:get("mpe_lower_members")})
    elseif change == "silent PSET" then params:read(pset, true)
    else params:set("mpe_bend_range", 12) end
    lfo_step(c, 2)
    local sent = expressions(c, 1, 1)
    assert_true(#sent > 0, "the held note receives its new bend")
    assert_near(sent[#sent].bend, 2 ^ ((master and 2 or 12) / 24), 1e-9)
  end)
end

local function full_up(range) return 2 ^ ((16383 - 8192) / 8192 * range / 12) end

test("a silent PSET change of port, mode and zone resets the previous controller's range (#1104)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  context.midi.plug(1, "keys"); context.midi.plug(2, "pads")
  params:set("midi_device", 2)
  params:set("midi_channel_mode", 4)
  params:set("mpe_lower_members", 5)
  params:write(1)
  params:set("midi_device", 1)
  params:set("midi_channel_mode", 3)
  params:set("mpe_lower_members", 7)
  set_master_range(context, 12)
  assert_near(master_bend_ratio(context, S), full_up(12), 1e-9)
  note_on(context, 2, 60)
  assert_equal(S.lib.notes.held(1), 1, "the old controller holds a member note")
  params:read(1, true)
  assert_equal(S.lib.notes.held(1), 0, "the old controller's member was released")
  assert_near(master_bend_ratio(context, S, 2), full_up(2), 1e-9, "the new controller has the default range")
end)

for _, silent in ipairs({false, true}) do
  local kind = silent and "silent" or "ordinary"
  test(kind .. " PSET channel-mode change releases the old keys once and routes the next note (#1105)", function()
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    context.midi.plug(1, "keys")
    params:set("midi_note_off", 2)
    params:set("midi_channel_mode", 3)
    set_master_range(context, 12)
    params:write(1)
    params:set("midi_channel_mode", 1)
    note_on(context, 3, 60)
    assert_equal(S.lib.notes.find(3, "midi", key_of(3, 60)), 1)
    S.lib.notes.play(2, {owner = "seq", key = "chord", pitch = 67, velocity = 0.5, set_own = function() end, extra_only = true})
    local other = S.lib.notes.find(2, "seq", "chord")
    assert_true(other ~= nil)

    -- An editor can re-arm its note tap when a reset tells it. Each reset is observable.
    local resets = 0
    local function tap(note)
      if note == nil then
        resets = resets + 1
        S.lib.midi_in.set_note_tap("editor", tap)
      end
    end
    S.lib.midi_in.set_note_tap("editor", tap)
    context.clear_engine_calls()
    params:read(1, silent)
    assert_equal(S.lib.notes.find(3, "midi", key_of(3, 60)), nil, "old allocator ownership released")
    assert_equal(resets, 1, "exactly one input reset")
    assert_equal(#context.calls_named("voiceOff"), 1)
    assert_equal(context.calls_named("voiceOff")[1].args[1], 2, "release stops voice 3")
    assert_equal(S.lib.notes.find(2, "seq", "chord"), other, "the sequencer keeps its slot")
    assert_near(master_bend_ratio(context, S), full_up(12), 1e-9, "the same controller keeps its range")

    context.clear_engine_calls()
    note_on(context, 3, 62)
    assert_equal(context.calls_named("retrigger")[1].args[1], 0, "MPE selected plays voice 1")
    note_off(context, 3, 60)
    assert_equal(#context.calls_named("voiceOff"), 0, "the old note off does nothing")
    params:read(1, silent)
    assert_equal(resets, 1, "the repeated read leaves the input alone")
    assert_equal(S.lib.notes.find(1, "midi", key_of(3, 62)), 1, "the new key survives the repeated read")
    note_off(context, 3, 62)
    assert_equal(#context.calls_named("voiceOff"), 1, "the new key stops its voice")
  end)
end

test("a note-off mode change, a channel-mode change within MPE, a panic and a layout change made on the norns keep the controller's master bend range (#688)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  context.midi.plug(1, "keys")
  params:set("midi_channel_mode", 3); params:set("mpe_lower_members", 7)
  set_master_range(context, 12)
  assert_near(master_bend_ratio(context, S), full_up(12), 1e-9, "the range is set")
  params:set("midi_note_off", 2)
  assert_near(master_bend_ratio(context, S), full_up(12), 1e-9, "a note-off mode change")
  params:set("midi_channel_mode", 4)
  assert_near(master_bend_ratio(context, S), full_up(12), 1e-9, "a channel-mode change within MPE")
  context.midi.send(1, { type = "cc", cc = 123, val = 0, ch = 1 })
  assert_near(master_bend_ratio(context, S), full_up(12), 1e-9, "a panic")
  params:set("mpe_lower_members", 5)
  assert_near(master_bend_ratio(context, S), full_up(12), 1e-9, "a layout change made on the norns")
end)

test("a port change and a device change reset the master bend range", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  context.midi.plug(1, "keys")
  params:set("midi_channel_mode", 3); params:set("mpe_lower_members", 7)
  set_master_range(context, 12)
  assert_near(master_bend_ratio(context, S), full_up(12), 1e-9)
  params:set("midi_device", 2)
  params:set("midi_device", 1)
  assert_near(master_bend_ratio(context, S), full_up(2), 1e-9, "a port change")
  set_master_range(context, 12)
  context.midi.unplug(1)
  assert_near(master_bend_ratio(context, S), full_up(2), 1e-9, "the device removed")
  context.midi.plug(1, "keys")
  set_master_range(context, 12)
  assert_near(master_bend_ratio(context, S), full_up(12), 1e-9, "set again")
  context.midi.plug(2, "pads")
  assert_near(master_bend_ratio(context, S), full_up(12), 1e-9, "a device added on another port changes nothing")
end)

for _, policy in ipairs({"latch", "release"}) do
  for _, silent in ipairs({false, true}) do
    local kind = silent and "silent" or "ordinary"
    test(kind .. " PSET recall of " .. policy .. " clears old MIDI ownership and keeps the next key on reread (#1106)", function()
      local context = load_strata(); finish_startup(context)
      local S = local_value("S")
      context.midi.plug(1, "keys")
      params:set("midi_channel_mode", 3)
      local release = policy == "release"
      params:set("midi_note_off", release and 2 or 1)
      params:write(1)
      params:set("midi_note_off", release and 1 or 2)
      set_master_range(context, 12)
      note_on(context, 2, 60)
      assert_equal(S.lib.notes.find(1, "midi", key_of(2, 60)), 1)
      local other = S.lib.notes.play(2, {owner = "seq", key = "step", pitch = 67, velocity = 0.5,
        set_own = function() end, extra_only = true})
      assert_true(other ~= nil, "the sequencer holds a slot")

      context.clear_engine_calls()
      params:read(1, silent)
      assert_equal(S.lib.notes.find(1, "midi", key_of(2, 60)), nil, "the old allocator owner is gone")
      assert_equal(S.midi_state.held[1][key_of(2, 60)], nil, "the old key is up")
      assert_equal(#context.calls_named("voiceOff"), release and 1 or 0, "only release stops the held voice")
      assert_equal(S.lib.notes.find(2, "seq", "step"), other, "the sequencer keeps its slot")
      assert_near(master_bend_ratio(context, S), full_up(12), 1e-9, "the same controller keeps its range")

      note_on(context, 2, 62)
      note_off(context, 2, 60)
      params:read(1, silent)
      assert_equal(S.lib.notes.find(1, "midi", key_of(2, 62)), 1, "the unchanged read keeps the new note")
      assert_true(S.midi_state.held[1][key_of(2, 62)], "the new key stays down")
      note_off(context, 2, 62)
      assert_equal(S.voices[1].active, not release, "the first new key follows the recalled policy")
    end)
  end
end

test("a device added on the selected port resets the master bend range (#688)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("midi_channel_mode", 3); params:set("mpe_lower_members", 7)
  -- no device on port 1: the range is set directly, so no unplug resets it first
  S.lib.mpe.control({ type = "cc", ch = 1, cc = 101, val = 0 })
  S.lib.mpe.control({ type = "cc", ch = 1, cc = 100, val = 0 })
  S.lib.mpe.control({ type = "cc", ch = 1, cc = 6, val = 12 })
  local function direct_ratio()   -- no device is attached yet: the bend goes to mpe directly
    S.lib.mpe.control({ type = "pitchbend", ch = 1, val = 16383 })
    local ratio = S.lib.mpe.values(2).bend
    S.lib.mpe.control({ type = "pitchbend", ch = 1, val = 8192 })
    return ratio
  end
  assert_near(direct_ratio(), full_up(12), 1e-9, "the range is set before the device")
  context.midi.plug(2, "pads")
  assert_near(direct_ratio(), full_up(12), 1e-9, "a device on another port leaves it")
  context.midi.plug(1, "keys")
  assert_near(direct_ratio(), full_up(2), 1e-9, "a device added on the selected port")
end)

test("the menu's reconcile resets the master bend range only when the device changed (#688)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("midi_channel_mode", 3); params:set("mpe_lower_members", 7)
  context.midi.plug(2, "keys")
  set_master_range(context, 12)
  S.lib.midi_in.reconcile()
  assert_near(master_bend_ratio(context, S), full_up(12), 1e-9, "nothing moved, the range stays")
  context.midi.reassign(2, 1)
  S.lib.midi_in.reconcile()
  assert_near(master_bend_ratio(context, S), full_up(2), 1e-9, "a device moved onto the selected port")
  set_master_range(context, 12)
  S.lib.midi_in.reconcile()
  assert_near(master_bend_ratio(context, S), full_up(12), 1e-9, "the same device again keeps it")
end)

test("RPN 6 with notes held releases them mid-handler and leaves the key state and the allocator agreeing", function()
  for _, off_mode in ipairs({ 2, 1 }) do   -- release, latch
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    params:set("midi_channel_mode", 3); S.selected_voice = 1
    params:set("midi_note_off", off_mode)
    for index, note in ipairs({ 60, 64, 67 }) do note_on(context, index + 1, note) end
    assert_equal(S.lib.notes.held(1), 3)
    -- the controller's configuration: RPN 6 on the lower master, 7 members
    context.midi.send(1, { type = "cc", cc = 101, val = 0, ch = 1 })
    context.midi.send(1, { type = "cc", cc = 100, val = 6, ch = 1 })
    context.midi.send(1, { type = "cc", cc = 6, val = 7, ch = 1 })
    local name = "note off " .. off_mode
    assert_equal(params:get("mpe_lower_members"), 7, name .. ": RPN 6 set the count")
    assert_equal(S.lib.notes.held(1), 0, name .. ": released"); assert_equal(S.lib.notes.pool_used(), 0, name)
    assert_equal(next(S.midi_state.held[1]), nil, name .. ": no key down"); assert_equal(next(S.midi_state.note_voice), nil)
    assert_nothing_parked(S, name)
    assert_equal(S.voices[1].active, off_mode == 1, name .. ": release stops the voice its keys held, latch leaves it")
    -- the old keys' lifts find nothing; a new key plays
    context.clear_engine_calls()
    for index, note in ipairs({ 60, 64, 67 }) do note_off(context, index + 1, note) end
    assert_equal(#context.engine_calls, 0, name .. ": the lifts send nothing")
    note_on(context, 2, 62)
    assert_equal(S.lib.notes.find(1, "midi", key_of(2, 62)), 1, name .. ": the next key plays slot 1")
  end
end)

test("a retired key cannot stop or sustain a new voice run (#1234)", function()
  for _, fresh in ipairs({false, true}) do
    local c = load_strata(); finish_startup(c)
    local S = local_value("S")
    params:set("midi_note_off", 2)
    note_on(c, 3, 60)
    toggle_voice(3)
    toggle_voice(3)
    assert_equal(S.midi_state.note_voice[3][60][1], 3, "physical key-up retains its route")
    if fresh then
      note_on(c, 3, 64); note_off(c, 3, 64)
      assert_true(not S.voices[3].active, "the current run's final key stops it")
      toggle_voice(3)
    end
    c.clear_engine_calls()
    note_off(c, 3, 60)
    assert_true(S.voices[3].active, "the old key cannot stop the restarted voice")
    assert_equal(#c.engine_calls, 0)
    assert_equal(S.midi_state.note_voice[3], nil)
  end
end)

test("note offs for a stopped voice's forgotten notes send nothing", function()
  for _, off_mode in ipairs({ 2, 1 }) do   -- release, latch
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    params:set("midi_note_off", off_mode)
    for _, note in ipairs({ 60, 64, 67 }) do note_on(context, 3, note) end
    assert_true(S.voices[3].active and S.lib.notes.held(3) == 3, "the chord started voice 3")
    toggle_voice(3)   -- the norns stops it under the keys
    assert_equal(S.lib.notes.held(3), 0, "its notes are forgotten")
    context.clear_engine_calls()
    for _, note in ipairs({ 60, 64, 67 }) do note_off(context, 3, note) end
    lfo_step(context)
    assert_equal(#context.engine_calls, 0, "mode " .. off_mode .. ": the note offs send nothing")
    assert_true(not S.voices[3].active, "the voice stays stopped")
    assert_equal(next(S.midi_state.held[3]), nil, "no key held")
    -- a new key starts the voice again on slot 1
    note_on(context, 3, 62)
    assert_true(S.voices[3].active); assert_equal(S.lib.notes.find(3, "midi", key_of(3, 62)), 1)
  end
end)

test("a note tap consumes the notes it takes, and their note offs", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local midi_in = S.lib.midi_in
  params:set("midi_note_off", 2)
  local seen = {}
  midi_in.set_note_tap("test", function(note) if note then table.insert(seen, note) end return note ~= nil end)
  context.clear_engine_calls()
  note_on(context, 3, 60)
  assert_equal(#seen, 1); assert_equal(seen[1], 60, "the tap gets the note")
  assert_equal(#context.engine_calls, 0, "nothing plays"); assert_true(not S.voices[3].active)
  assert_equal(next(S.midi_state.held[3]), nil)
  note_off(context, 3, 60)
  note_on(context, 1, 62); note_off(context, 1, 62)
  assert_equal(#context.engine_calls, 0, "the note offs do nothing")
  assert_true(S.voices[1].active, "voice 1 runs on")
  -- a tap that takes nothing lets the note play
  midi_in.set_note_tap("test", function() return false end)
  note_on(context, 3, 60)
  assert_true(S.voices[3].active, "a refused note plays")
  -- cleared: every note plays
  midi_in.clear_note_tap("test")
  note_on(context, 4, 60)
  assert_true(S.voices[4].active)
  -- a tap that clears itself while it runs consumes its note; the next plays
  seen = {}
  midi_in.set_note_tap("test", function(note)
    table.insert(seen, note)
    midi_in.clear_note_tap("test")
    return true
  end)
  context.clear_engine_calls()
  note_on(context, 5, 60)
  assert_equal(#context.engine_calls, 0, "the self-clearing tap's note is consumed"); assert_equal(#seen, 1)
  note_on(context, 5, 62)
  assert_true(S.voices[5].active, "the next note plays"); assert_equal(#seen, 1, "the tap is gone")
  note_off(context, 5, 60)
  assert_true(S.voices[5].active, "the consumed note's note off does nothing")
  -- a tap that sets another: the new one takes the next note
  local second = {}
  midi_in.set_note_tap("test", function(note)
    midi_in.set_note_tap("test", function(next_note) if next_note then table.insert(second, next_note) end return next_note ~= nil end)
    return true
  end)
  note_on(context, 6, 60); note_on(context, 6, 61)
  assert_equal(#second, 1); assert_equal(second[1], 61, "the new tap takes the next note")
  assert_true(not S.voices[6].active, "both consumed")
  -- the MPE modes too; a mode change (reset_midi_input) clears the tap
  params:set("midi_channel_mode", 3)
  S.selected_voice = 7
  note_on(context, 2, 60)
  assert_true(S.voices[7].active, "the mode change cleared the tap")
  midi_in.set_note_tap("test", function(note) if note then table.insert(second, note) end return note ~= nil end)
  note_on(context, 3, 64)
  assert_equal(second[2], 64, "mpe selected: the tap takes the note")
  assert_equal(S.lib.notes.held(7), 1)
  -- a layout change (the zones editor's learn sets a range) keeps the tap
  params:set("mpe_lower_members", 3)   -- channel 9 is now in neither zone
  note_on(context, 9, 70)
  assert_equal(second[3], 70, "the tap survives a layout change")
  -- cleanup clears it
  cleanup()
  midi_event(midi.to_data({ type = "note_on", note = 71, vel = 100, ch = 9 }))
  assert_equal(#second, 3, "after cleanup the tap is gone")
end)

-- 3.9 (#900): the note tap's table (docs/notes/lua/midi.md, Machines, note
-- tap). Both states start in mpe selected (its mode change is a reset, so
-- it comes first), so the layout hook acts; the holder's tap records what
-- it hears in context.heard ("told" for its fn(nil)) and takes a note while
-- context.take is true. A note is channel 2's 60, routed to the selected voice
local TAP_HOLDER, TAP_OTHER = "holder", "other"
local function tap_enter(held)
  return function(context)
    local S = local_value("S")
    params:set("midi_channel_mode", 3)
    context.heard, context.take = {}, true
    context.holder_tap = function(note)
      context.heard[#context.heard + 1] = note == nil and "told" or note
      return note ~= nil and context.take
    end
    if held then assert_true(S.lib.midi_in.set_note_tap(TAP_HOLDER, context.holder_tap), "the holder sets it") end
  end
end
local function tap_note_key(S) return S.midi_state.held[S.selected_voice][key_of(2, 60)] end
local function tap_checks(want)
  return function(context)
    local S = local_value("S")
    local midi_in = S.lib.midi_in
    if want.owner ~= nil then assert_equal(midi_in.note_tap_owner(), want.owner or nil, "the owner") end
    if want.heard then
      assert_equal(table.concat(context.heard, ","), want.heard, "what the holder's tap heard")
    end
    if want.key ~= nil then
      assert_equal(tap_note_key(S) == true, want.key, "the note's key " .. (want.key and "is" or "is not") .. " down")
    end
    if want.next_note then
      -- the tap in force now takes the next note (or none does)
      context.heard = {}
      note_on(context, 2, 62)
      assert_equal(table.concat(context.heard, ","), want.next_note, "the next note goes to")
    end
  end
end
h.transition_table({
  name = "note tap",
  notes = {"docs/notes/lua/midi.md", "note tap"},
  states = { none = tap_enter(false), set = tap_enter(true) },
  events = {
    ["set"] = function(context)
      local midi_in = local_value("S").lib.midi_in
      context.replaced = function(note) context.heard[#context.heard + 1] = "new " .. tostring(note); return note ~= nil end
      context.set_result = midi_in.set_note_tap(TAP_HOLDER, context.replaced)
    end,
    ["set by another owner"] = function(context)
      local midi_in = local_value("S").lib.midi_in
      context.set_result = midi_in.set_note_tap(TAP_OTHER, function(note)
        context.heard[#context.heard + 1] = "other " .. tostring(note); return note ~= nil
      end)
    end,
    ["cleared by the holder"] = function(context)
      context.clear_result = local_value("S").lib.midi_in.clear_note_tap(TAP_HOLDER)
    end,
    ["cleared by another owner"] = function(context)
      context.clear_result = local_value("S").lib.midi_in.clear_note_tap(TAP_OTHER)
    end,
    ["note on, taken"] = function(context) context.take = true; note_on(context, 2, 60) end,
    ["note on, not taken"] = function(context) context.take = false; note_on(context, 2, 60) end,
    ["a reset"] = function() reset_midi_input() end,
    ["the MPE layout hook"] = function() params:set("mpe_lower_members", 3) end,
    ["cleanup"] = function() cleanup() end,
  },
  state_of = function()
    local owner, tap = local_value("S").lib.midi_in.note_tap_owner(), local_value("note_tap")
    if (owner == nil) ~= (tap == nil) then return "owner " .. tostring(owner) .. " and tap " .. tostring(tap) .. " disagree" end
    return owner == nil and "none" or "set"
  end,
  rows = {
    {"none", "set", "set", check = function(context)
      assert_equal(context.set_result, true, "the set is taken")
      tap_checks({owner = TAP_HOLDER, next_note = "new 62"})(context)
    end},
    {"none", "set by another owner", "set", check = function(context)
      assert_equal(context.set_result, true, "taken: no owner held it")
      tap_checks({owner = TAP_OTHER, next_note = "other 62"})(context)
    end},
    {"none", "cleared by the holder", "none", check = function(context)
      assert_equal(context.clear_result, false, "nothing to clear")
    end},
    {"none", "cleared by another owner", "none", check = function(context)
      assert_equal(context.clear_result, false, "nothing to clear")
    end},
    {"none", "note on, not taken", "none", check = tap_checks({heard = "", key = true})},
    {"none", "a reset", "none", check = tap_checks({heard = ""})},
    {"none", "the MPE layout hook", "none", check = tap_checks({heard = ""})},
    {"none", "cleanup", "none", check = tap_checks({heard = ""})},
    {"set", "set", "set", check = function(context)
      assert_equal(context.set_result, true, "the holder's own set replaces its tap")
      tap_checks({owner = TAP_HOLDER, heard = "", next_note = "new 62"})(context)
    end},
    {"set", "set by another owner", "set", check = function(context)
      assert_equal(context.set_result, false, "refused")
      tap_checks({owner = TAP_HOLDER, heard = "", next_note = "62"})(context)
    end},
    {"set", "cleared by the holder", "none", check = function(context)
      assert_equal(context.clear_result, true, "cleared")
      tap_checks({heard = "", next_note = ""})(context)
    end},
    {"set", "cleared by another owner", "set", check = function(context)
      assert_equal(context.clear_result, false, "nothing cleared")
      tap_checks({owner = TAP_HOLDER, heard = "", next_note = "62"})(context)
    end},
    {"set", "note on, taken", "set", check = tap_checks({heard = "60", key = false})},
    {"set", "note on, not taken", "set", check = tap_checks({heard = "60", key = true})},
    {"set", "a reset", "none", check = tap_checks({heard = "told", next_note = ""})},
    {"set", "the MPE layout hook", "set", check = tap_checks({owner = TAP_HOLDER, heard = "", next_note = "62"})},
    {"set", "cleanup", "none", check = tap_checks({heard = "told"})},
  },
  impossible = {
    {"none", "note on, taken", "with no tap, tapped returns false before any function could take the note"},
  },
})

-- 3.9 (#900): the tap has an owner. A clear by another owner does nothing,
-- and a set by another owner is refused while one holds it
test("the note tap is set and cleared by its owner only", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local midi_in = S.lib.midi_in
  local mine = {}
  assert_equal(midi_in.note_tap_owner(), nil, "no owner at the start")
  assert_equal(midi_in.set_note_tap("mine", function(note) mine[#mine + 1] = note; return true end), true)
  assert_equal(midi_in.note_tap_owner(), "mine")
  assert_equal(midi_in.set_note_tap("other", function() return true end), false, "another owner's set is refused")
  assert_equal(midi_in.clear_note_tap("other"), false, "another owner's clear does nothing")
  assert_equal(midi_in.clear_note_tap(nil), false)
  note_on(context, 3, 60)
  assert_equal(mine[1], 60, "the owner's tap still takes the note")
  assert_true(not S.voices[3].active, "and nothing plays")
  assert_equal(midi_in.set_note_tap("mine", function() return false end), true, "the owner replaces its own tap")
  note_on(context, 3, 61)
  assert_true(S.voices[3].active, "the new tap takes nothing: the note plays")
  assert_equal(midi_in.clear_note_tap("mine"), true, "the owner clears it")
  assert_equal(midi_in.note_tap_owner(), nil)
  assert_equal(midi_in.set_note_tap("other", function() return true end), true, "then another owner may set it")
  for _, bad in ipairs({ { nil, function() end }, { "", function() end }, { 3, function() end }, { "x", nil },
      { "x", 3 } }) do
    assert_true(not pcall(midi_in.set_note_tap, bad[1], bad[2]), "refused: " .. tostring(bad[1]) .. ", " .. tostring(bad[2]))
  end
  assert_equal(midi_in.note_tap_owner(), "other", "a refused set changes nothing")
end)

-- 3.9 (#900): reset_midi_input clears the tap and tells its owner, calling
-- its fn(nil) once, after the notes are released; the owner may take it
-- back while told. Cleanup tells it too
test("a MIDI reset tells the tap's owner", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local midi_in = S.lib.midi_in
  local heard = {}
  local function tap(note)
    heard[#heard + 1] = note == nil and "told" or note
    if note == nil then heard.owner_then, heard.held_then = midi_in.note_tap_owner(), next(S.midi_state.held[1]) end
    return note ~= nil
  end
  params:set("midi_note_off", 2)
  note_on(context, 1, 60)  -- a key down on voice 1, before the tap
  midi_in.set_note_tap("mine", tap)
  params:set("midi_channel_mode", 2)  -- a reset
  assert_equal(#heard, 1, "told once"); assert_equal(heard[1], "told", "with fn(nil)")
  assert_equal(heard.owner_then, nil, "the tap is cleared before the owner is told")
  assert_equal(heard.held_then, nil, "and the notes released")
  assert_equal(midi_in.note_tap_owner(), nil, "the tap is no one's after")
  -- an owner told may take the tap back
  heard = {}
  midi_in.set_note_tap("mine", function(note)
    if note == nil then midi_in.set_note_tap("mine", tap) end
    return false
  end)
  reset_midi_input()
  assert_equal(midi_in.note_tap_owner(), "mine", "taken back while told")
  note_on(context, 2, 62)
  assert_equal(heard[1], 62, "the tap it set takes the next note")
  -- a told owner that raises is reported once, and the reset is done
  midi_in.clear_note_tap("mine")
  midi_in.set_note_tap("mine", function(note) if note == nil then error("told") end return false end)
  reset_midi_input()
  assert_equal(#context.take_script_errors(), 1, "the raise is reported")
  assert_equal(midi_in.note_tap_owner(), nil, "and the tap cleared")
  -- cleanup tells the owner too
  heard = {}
  midi_in.set_note_tap("mine", tap)
  cleanup()
  assert_equal(heard[1], "told", "cleanup told the owner")
  assert_equal(midi_in.note_tap_owner(), nil)
end)

test("an old PSET's note off: 1 loads latch, 2 release, 3 release", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local path = context.data_dir .. "note_off_old.pset"
  params:write(path)
  local file = io.open(path, "r"); local text = file:read("a"); file:close()
  assert_true(text:find('"midi_note_off": 1', 1, true) ~= nil, "the PSET holds the note off's index")
  local function read_with(index)
    local written = text:gsub('"midi_note_off": %d+', '"midi_note_off": ' .. index)
    local out = io.open(path, "w"); out:write(written); out:close()
    params:read(path)
    return params:string("midi_note_off")
  end
  params:set("midi_note_off", 2)
  assert_equal(read_with(1), "latch", "3.7's auto, index 1, loads as latch")
  assert_equal(read_with(2), "release", "release, index 2, stays release")
  params:set("midi_note_off", 1)
  assert_equal(read_with(3), "release", "3.7's latch, index 3, clamps to release")
  -- midi_channel_mode 2 is omni: latch keeps the voice, release stops it
  params:set("midi_channel_mode", 2); S.selected_voice = 4
  params:set("midi_note_off", 1)
  press(context, 9, 60)
  assert_true(S.voices[4].active, "omni plays the selected voice")
  assert_equal(S.lib.notes.held(4), 1, "and the note sounds on")
  params:set("midi_note_off", 2)
  press(context, 9, 62)
  assert_true(not S.voices[4].active, "release stops it")
end)

-- A port another name claims (a controller, a remote grid: lib/io/ports.lua)
-- is not played: the claim releases its notes as a port change does
test("MIDI in leaves a claimed port alone", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("midi_note_off", 2)
  context.midi.plug(1, "keys")
  note_on(context, 3, 60)
  assert_true(S.voices[3].active and next(S.midi_state.held[3]) ~= nil, "a key holds voice 3")
  assert_equal(S.lib.io_ports.claim(1, "e16"), true, "the port is claimed")
  for i = 1, local_value("NUM_VOICES") do
    assert_equal(next(S.midi_state.held[i]), nil, "no key held on voice " .. i)
  end
  assert_true(not S.voices[3].active, "in release mode its voice stops, as at a port change")
  context.clear_engine_calls()
  note_on(context, 1, 62)
  assert_equal(#context.engine_calls, 0, "a note on the claimed port plays nothing")
  S.lib.io_ports.release(1, "e16")
  note_on(context, 1, 62)
  assert_equal(#context.calls_named("retrigger"), 1, "released: a note plays again")
end)


-- Another module listening on MIDI's port after it (lib/io/ports.lua runs a
-- port's listeners in the order their names first came): a plug or a menu
-- move on another port re-attaches nothing, so MIDI stays first
test("a plug or a menu move on another port keeps MIDI first among its port's listeners", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  context.midi.plug(1, "keys")
  local retriggers_seen = {}
  S.lib.io_ports.listen(1, "other", function() retriggers_seen[#retriggers_seen + 1] = #context.calls_named("retrigger") end)
  local function midi_ran_first()
    context.clear_engine_calls()
    retriggers_seen = {}
    note_on(context, 1, 60)
    note_off(context, 1, 60)
    return retriggers_seen[1] == 1
  end
  assert_true(midi_ran_first(), "MIDI runs before the listener registered after it")
  context.midi.plug(3, "pads")
  assert_true(midi_ran_first(), "a plug on another port keeps it first")
  _menu.set_mode(true); context.midi.reassign(3, 4); _menu.set_mode(false)
  assert_true(midi_ran_first(), "and so does a menu move on another port")
end)

-- The midi_device param moved onto a port another name claims plays
-- nothing there; the claim's release makes MIDI listen
test("the MIDI port moved onto a claimed port listens to nothing until the claim is released", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  context.midi.plug(2, "keys")
  assert_equal(S.lib.io_ports.claim(2, "e16"), true, "port 2 is claimed")
  params:set("midi_device", 2)
  assert_equal(midi.vports[2].event, nil, "nothing listens to the claimed port")
  assert_equal(midi.vports[1].event, nil, "nor to the port MIDI left")
  context.clear_engine_calls()
  note_on(context, 1, 60, 100, 2)
  assert_equal(#context.engine_calls, 0, "a note on the claimed port plays nothing")
  S.lib.io_ports.release(2, "e16")
  assert_equal(type(midi.vports[2].event), "function", "released: MIDI listens")
  note_on(context, 1, 62, 100, 2)
  assert_equal(#context.calls_named("retrigger"), 1, "and the port plays")
end)

-- 3.6 (MIDI out's program change in): with midi_pc_in on, a program
-- change 0-15 on midi_pc_channel (or any) goes to S.lib.io_midi_out before
-- the MPE branch; any other, or with it off, is ignored as before
test("a program change reaches MIDI out only with midi_pc_in on, in every channel mode", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local heard = {}
  S.lib.io_midi_out.program_change_in = function(port, value) heard[#heard + 1] = port .. ":" .. value end
  local function program(value, channel) context.midi.send(1, { type = "program_change", val = value, ch = channel }) end
  context.clear_engine_calls()
  program(3, 1)
  assert_equal(#heard, 0, "off: nothing")
  params:set("midi_pc_in", 1)
  program(3, 1); program(16, 1); program(15, 9)
  assert_equal(table.concat(heard, " "), "1:3 1:15", "0 to 15 on any channel, with the port")
  params:set("midi_pc_channel", 3)  -- options any, 1..16: channel 2
  heard = {}
  program(4, 1); program(5, 2)
  assert_equal(table.concat(heard, " "), "1:5", "only channel 2's")
  params:set("midi_channel_mode", 3)
  heard = {}
  program(6, 2)
  assert_equal(table.concat(heard, " "), "1:6", "in an MPE mode too")
  assert_equal(call_names(context, { retrigger = true, noteOn = true }), "", "no note played")
end)

-------------------------------------------------------------------------------
-- 3.7's slices (design §3.5, package 2b): a voice that takes slice notes
-------------------------------------------------------------------------------

-- Voice 1 (running) reading buffer 1: 2 s (96000 frames, its peaks read)
-- cut in 4 equal slices, v1_slices at option (1 off, 2 one, 3 overlap)
-- Voice 1 on buffer slot 1 (a 2 s file) in four slices, notes 36 to 39,
-- under v1_slices' option, in context's script
local function slice_voice_one(context, option)
  local S = local_value("S")
  load_buffer(1, context.audio_dir .. "loop.wav")
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, S.buffers[1].loads_sent, 2))
  local folder = S.lib.scenes.scene_data_dir
  util.make_dir(folder)
  local file = io.open(folder .. "buf1.peaks", "w")
  file:write("strata-peaks 1\nslot 1\nframes 96000\nrate 48000\ngeneration 1\npeaks " .. string.rep("0.500 ", 64) .. "\n")
  file:close()
  context.clock.run_for(2 / local_value("UI_PAGES").FRAMES_PER_SECOND + 0.001)
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  S.lib.samples.set(1, "mode", 2); S.lib.samples.set(1, "count", 4)
  S.lib.slices.make(1)
  assert_equal(S.lib.slices.count(1), 4, "four slices")
  params:set("v1_slices", option)
  context.clear_engine_calls()
  return S
end

local function sliced_voice(option)
  local context = load_strata(); finish_startup(context)
  return context, slice_voice_one(context, option)
end

-- Replace voice 1's audio: its source switched to the synth, or a new file
-- bound into its slot
local function replace_audio(context, S, replacement)
  if replacement == "source" then
    params:set("v1_source", S.constants.SOURCE_SYNTH)
  else
    load_buffer(1, context.audio_dir .. "replacement.wav")
    for _, seconds in ipairs({0, 2}) do
      context.polls.fire("bufferState", context.polls.buffer_state_value(1, S.buffers[1].loads_sent, seconds))
    end
  end
end

for _, replacement in ipairs({"source", "file"}) do
  test("a replaced slice cannot stop the new " .. replacement .. ", key lifted first (#1248)", function()
    local context, S = sliced_voice(3)
    params:set("midi_note_off", 2)
    params:set("v1_scan_mode", S.lib.scan.MODE.one_shot)
    params:set("v1_buf_scan", 1)
    note_on(context, 1, 36)
    note_off(context, 1, 36)
    replace_audio(context, S, replacement)
    context.clock.run_for(2 / 48)
    assert_equal(S.lib.notes.find(1, "midi", key_of(1, 36)), nil, "the old note was retired")
    context.clock.run_for(0.75)
    assert_true(S.voices[1].active, "the replacement still plays")
  end)

  -- #1287: the key is still down through the replacement, so its lift is
  -- the last key's, which stops a release-mode voice as a plain key's does
  for _, mode in ipairs({"wrap", "one_shot"}) do
    test("a slice key held through a new " .. replacement .. " stops the voice when it lifts, scan mode "
        .. mode .. " (#1287)", function()
      local context, S = sliced_voice(3)
      params:set("midi_note_off", 2)
      params:set("v1_scan_mode", S.lib.scan.MODE[mode])
      params:set("v1_buf_scan", 1)
      note_on(context, 1, 36)
      replace_audio(context, S, replacement)
      context.clock.run_for(2 / 48)
      assert_true(S.voices[1].active, "the replacement plays while the key is down")
      assert_true(S.midi_state.held[1][key_of(1, 36)], "the key is still down")
      assert_equal(S.lib.notes.find(1, "midi", key_of(1, 36)), nil, "the old note was retired")
      note_off(context, 1, 36)
      context.clock.run_for(0.5)
      assert_true(not S.voices[1].active, "the last key's lift stops the voice")
      assert_equal(S.midi_state.started[1], nil, "and clears started")
    end)
  end
end

-- #1287: a bind retires the old notes at once but ends them at the next
-- LFO step, so a lift before that step is held back by the retired one-shot
-- note and the LFO step stops the voice once it has ended
test("a slice key lifted straight after a new file stops the voice at the next steps (#1287)", function()
  local context, S = sliced_voice(3)
  params:set("midi_note_off", 2)
  params:set("v1_scan_mode", S.lib.scan.MODE.one_shot)
  params:set("v1_buf_scan", 1)
  note_on(context, 1, 36)
  replace_audio(context, S, "file")
  note_off(context, 1, 36)
  context.clock.run_for(1.5)
  assert_true(not S.voices[1].active, "the last key's lift stops the voice")
end)

test("a plain key held through a switch to a sliced source stops the voice when it lifts (#1287)", function()
  local context, S = sliced_voice(3)
  params:set("midi_note_off", 2)
  params:set("v1_source", S.constants.SOURCE_SYNTH)
  note_on(context, 1, 60)
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  assert_true(S.lib.slices.takes_notes(1) and S.voices[1].active, "the voice plays its slices now")
  note_off(context, 1, 60)
  context.clock.run_for(0.5)
  assert_true(not S.voices[1].active, "the last key's lift stops the voice")
end)

test("note 36 plays slice 1 at the voice's own pitch, and a note outside the slices does nothing", function()
  local context, S = sliced_voice(3)
  params:set("midi_note_off", 2)  -- release mode (a change of mode releases every note)
  context.clear_engine_calls()
  note_on(context, 1, 36)
  assert_equal(call_names(context, { setGrainParam = true, retrigger = true, noteOn = true }),
    "setGrainParam, setGrainParam, retrigger", "slice 1 on the own note: its region, then the hit")
  assert_near(params:get("v1_buf_rate"), 1, 1e-12, "the pitch stays the voice's own")
  assert_equal(S.lib.notes.find(1, "midi", key_of(1, 36)), 1)
  context.clear_engine_calls()
  note_on(context, 1, 38)  -- slice 3, held over slice 1: an extra slot
  local regions, ons = context.calls_named("noteRegion"), context.calls_named("noteOn")
  assert_equal(#regions, 1); assert_equal(#ons, 1)
  assert_near(regions[1].args[3], 0.5, 1e-12, "slice 3's start"); assert_near(regions[1].args[4], 0.25, 1e-12)
  assert_near(ons[1].args[5], 1, 1e-12, "at rate 1, the voice's own, never 38's")
  context.clear_engine_calls()
  for _, number in ipairs({ 35, 40, 72 }) do note_on(context, 1, number); note_off(context, 1, number) end
  assert_equal(#context.engine_calls, 0, "a note outside slices 1-4 does nothing")
  assert_equal(S.midi_state.held[1][key_of(1, 40)], nil, "and holds no key")
  assert_equal(S.lib.notes.held(1), 2, "the two slices sound on")
  -- a slice's key lift releases it, the voice's last one stops the voice
  context.clear_engine_calls()
  note_off(context, 1, 38)
  assert_equal(call_names(context, { noteOff = true }), "noteOff", "slice 3 released")
  note_off(context, 1, 36)
  assert_true(not S.voices[1].active, "the last key stopped the voice, as for any note")
end)

test("a one-shot slice's key lift in release mode leaves it playing to its end", function()
  local context, S = sliced_voice(3)
  local scan = S.lib.scan
  function scan.pass_seconds(_, fraction) return fraction * 2 end
  params:set("midi_note_off", 2)
  note_on(context, 1, 36); note_on(context, 1, 37)
  context.clear_engine_calls()
  note_off(context, 1, 37); note_off(context, 1, 36)
  assert_equal(#context.engine_calls, 0, "nothing sent")
  assert_true(S.voices[1].active, "the voice plays on")
  context.clock.run_for(0.5 + 2 / 48)
  assert_equal(call_names(context, { noteOff = true }), "noteOff", "slice 2 released at its end")
  -- 2b's review, Important 1: the own slice ends at its time too, and the
  -- voice whose keys are all up then stops, as release mode stops it
  context.clock.run_for(5)
  assert_true(not S.voices[1].active, "the voice stopped once its last slice ended")
  assert_equal(S.lib.notes.held(1), 0, "nothing held")
  -- option one: the same
  context, S = sliced_voice(2)
  scan = S.lib.scan
  function scan.pass_seconds(_, fraction) return fraction * 2 end
  params:set("midi_note_off", 2)
  note_on(context, 1, 36); note_off(context, 1, 36)
  assert_true(S.voices[1].active, "it plays to its end")
  context.clock.run_for(5)
  assert_true(not S.voices[1].active, "one: stopped 5 s after its key went up")
  assert_equal(S.lib.notes.held(1), 0)
  -- latch mode: the voice runs on, its slice's record gone
  context, S = sliced_voice(2)
  scan = S.lib.scan
  function scan.pass_seconds(_, fraction) return fraction * 2 end
  note_on(context, 1, 36); note_off(context, 1, 36)
  context.clock.run_for(5)
  assert_true(S.voices[1].active, "latch: the voice runs on")
  assert_equal(S.lib.notes.held(1), 0, "latch: the played-out slice holds nothing")
end)

-- 2b's second review, NB1: release mode's stop at the last key never hits a
-- voice something restarts within a step; only a stop a note playing to its
-- end held back is done later, whichever owner's note ends last
test("a release-mode voice restarted right after its last key stopped it keeps running", function()
  for _, restart in ipairs({ "K3", "pattern step" }) do
    for _, kind in ipairs({ "synth", "slice" }) do
      local context, S
      if kind == "slice" then context, S = sliced_voice(2) else context = load_strata(); finish_startup(context); S = local_value("S") end
      params:set("midi_note_off", 2)
      if restart == "pattern step" then S.patterns[1][1] = 15 end
      press(context, 1, kind == "slice" and 36 or 60)
      local where = kind .. ", " .. restart
      assert_true(not S.voices[1].active, where .. ": the last key stopped the voice")
      if restart == "K3" then
        show_page("MAIN"); S.lib.ui_keys.select_voice_by(1 - S.selected_voice)
        S.lib.pages_main.start_stop_selected_voice()
      else
        pattern_clock_start()
      end
      assert_true(S.voices[1].active, where .. ": restarted")
      lfo_step(context, 2)
      assert_true(S.voices[1].active, where .. ": still running two LFO steps later")
      if restart == "pattern step" then pattern_clock_stop() end
    end
  end
end)

-- The final review's I-1: on an overlap voice in one shot, a new tap with no
-- key down (latch's "the next chord replaces the last") leaves the slices
-- still playing to their ends, in every note-off mode: sequential pad taps
-- ring over each other (decision 2, design §3.5)
test("on an overlap one-shot voice sequential slice taps ring over each other in every note-off mode", function()
  for mode = 1, 2 do
    local context, S = sliced_voice(3)
    local scan = S.lib.scan
    function scan.pass_seconds(_, fraction) return fraction * 2 end  -- a quarter: 0.5 s
    params:set("midi_note_off", mode)
    local where = "mode " .. mode
    press(context, 1, 36)
    context.clock.run_for(0.05)
    context.clear_engine_calls()
    press(context, 1, 37)
    assert_equal(S.lib.notes.find(1, "midi", key_of(1, 36)), 1, where .. ": slice 1 rings on in the own note")
    assert_true((S.lib.notes.find(1, "midi", key_of(1, 37)) or 1) > 1, where .. ": slice 2 in an extra slot")
    assert_equal(#context.calls_named("noteOff"), 0, where .. ": nothing cut or released")
    assert_equal(S.lib.notes.held(1), 2, where .. ": both held")
    context.clock.run_for(0.5)
    assert_equal(S.lib.notes.find(1, "midi", key_of(1, 36)), nil, where .. ": slice 1 ended at its time")
    assert_true(S.lib.notes.find(1, "midi", key_of(1, 37)) ~= nil, where .. ": slice 2 still plays")
    context.clock.run_for(0.1)
    assert_equal(S.lib.notes.held(1), 0, where .. ": slice 2 ended at its time")
  end
end)

test("a release-mode voice held back by another owner's one-shot slice stops when the last ends", function()
  local context, S = sliced_voice(3)
  local scan = S.lib.scan
  function scan.pass_seconds(_, fraction) return fraction * 2 end  -- a quarter: 0.5 s
  params:set("midi_note_off", 2)
  note_on(context, 1, 36)
  context.clock.run_for(0.3)
  assert_equal(S.lib.slices.play(1, 2, { owner = "grid", key = 102, velocity = 0.5 }), 2, "a grid key's slice, later")
  note_off(context, 1, 36)
  assert_true(S.voices[1].active, "held back: both play to their ends")
  context.clock.run_for(0.25)
  assert_true(S.lib.notes.find(1, "midi", key_of(1, 36)) == nil, "MIDI's slice played out")
  assert_true(S.voices[1].active, "the grid's slice still plays")
  context.clock.run_for(0.3)
  assert_true(not S.voices[1].active, "stopped once the grid's slice ended too")
  -- a key down meanwhile cancels the deferred stop
  context, S = sliced_voice(2)
  scan = S.lib.scan
  function scan.pass_seconds(_, fraction) return fraction * 2 end
  params:set("midi_note_off", 2)
  note_on(context, 1, 36); note_off(context, 1, 36)
  note_on(context, 1, 37)
  context.clock.run_for(1)
  assert_true(S.voices[1].active, "a key down: the voice runs while it is held")
  note_off(context, 1, 37)
  context.clock.run_for(1)
  assert_true(not S.voices[1].active, "its lift, then its slice's end, stop it")
end)

-- 3.9 (#913): the invariant midi notes holds the held-back stop too:
-- stop_pending marks only a running voice with no key down on it. A legal
-- mark (the last key's lift under a one-shot slice) passes; the same mark on
-- a voice marked stopped behind the hooks' back, and on a voice a key is
-- down on (its channel's list and held agreeing), each break it
local function midi_notes_invariant(S)
  for _, record in ipairs(S.registry.invariants) do
    if record.name == "midi notes" then return record.fn() end
  end
  error("no invariant midi notes")
end

local function held_back(option)
  local context, S = sliced_voice(option)
  function S.lib.scan.pass_seconds(_, fraction) return fraction * 2 end  -- a quarter: 0.5 s
  params:set("midi_note_off", 2)
  note_on(context, 1, 36)
  note_off(context, 1, 36)
  assert_true(S.voices[1].active, "held back: the slice plays to its end")
  assert_equal(midi_notes_invariant(S), nil, "a held-back stop on a running voice with no key down is legal")
  return context, S
end

test("the midi notes invariant holds a held-back stop to a running voice with no key down (#913)", function()
  h.allow_broken_invariants("the test breaks the held-back stop's line on purpose")
  local _, S = held_back(2)
  S.voices[1].active = false  -- stopped with no voice-stop hook: the mark stays
  local problem = midi_notes_invariant(S)
  assert_true(problem ~= nil and problem:find("held%-back stop") ~= nil and problem:find("stopped") ~= nil,
    "a mark on a stopped voice is reported (" .. tostring(problem) .. ")")
  _, S = held_back(2)
  local key = key_of(2, 50)
  S.midi_state.note_voice[2] = { [50] = { 1 } }  -- a key down on voice 1, its list agreeing
  S.midi_state.held[1][key] = true
  problem = midi_notes_invariant(S)
  assert_true(problem ~= nil and problem:find("held%-back stop") ~= nil and problem:find("key") ~= nil,
    "a mark on a voice a key is down on is reported (" .. tostring(problem) .. ")")
end)

-- The held-back stop's clearers (docs/notes/lua/midi.md, Machines): the
-- voice's stop, which leaves no mark on a stopped voice (the invariant's
-- line fails without it), and a key down on the voice, after which the
-- slice's end stops nothing while the key is held
test("a held-back stop is cleared by the voice's stop and by a key down (#913)", function()
  local context, S = held_back(2)
  toggle_voice(1)
  assert_true(not S.voices[1].active, "stopped by hand under the held-back stop")
  assert_equal(midi_notes_invariant(S), nil, "the stop cleared the mark")
  context, S = held_back(2)
  note_on(context, 1, 37)
  assert_equal(midi_notes_invariant(S), nil, "the key down cleared the mark")
  context.clock.run_for(1)
  assert_true(S.voices[1].active, "the slices' ends stop nothing while a key is down")
end)

test("a source switch cancels the replaced slice's held-back stop", function()
  local context, S = held_back(2)
  params:set("v1_source", 3)
  context.clock.run_for(1)
  assert_true(S.voices[1].active, "the released slice cannot stop its replacement")
end)

-- 3.9 (#1009): the midi notes table's event "a running voice's source
-- switch" (the grain-restart hooks' reason "source"), one test a state
-- (docs/notes/lua/midi.md, Machines, midi notes; the table's third row is
-- "a source switch cancels the replaced slice's held-back stop", above).
-- no key: a voice a released key started (latch) switches source; nothing
-- of MIDI's changes: no key, no mark, and it stays the panic's
test("the midi notes table: no key + a running voice's source switch keeps started", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  press(context, 3, 60)
  assert_true(S.voices[3].active and S.midi_state.started[3], "a released key's note started voice 3")
  assert_equal(next(S.midi_state.held[3]), nil, "no key")
  params:set("v3_source", 2)
  assert_true(S.voices[3].active, "the switch stops nothing")
  assert_equal(next(S.midi_state.held[3]), nil, "still no key")
  assert_equal(S.midi_state.started[3], true, "started kept")
  assert_equal(midi_notes_invariant(S), nil)
  context.midi.send(1, { type = "cc", cc = 123, val = 0, ch = 1 })
  assert_true(not S.voices[3].active, "the panic still stops it")
end)

-- keys down: two keys down on a release-mode voice MIDI started; its source
-- switch keeps both keys, their lists and started, and the lifts act as
-- before: the first releases its note, the last stops the voice
test("the midi notes table: keys down + a running voice's source switch keeps the keys", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("midi_note_off", 2)
  note_on(context, 3, 60); note_on(context, 3, 64)
  assert_true(S.voices[3].active and S.midi_state.started[3], "the keys started voice 3")
  params:set("v3_source", 2)
  assert_true(S.voices[3].active, "the switch stops nothing")
  assert_true(S.midi_state.held[3][key_of(3, 60)] and S.midi_state.held[3][key_of(3, 64)], "both keys still down")
  assert_equal(S.midi_state.note_voice[3][64][1], 3, "their note ons still list the voice")
  assert_equal(S.midi_state.started[3], true, "started kept")
  assert_equal(midi_notes_invariant(S), nil)
  note_off(context, 3, 64)
  assert_true(S.voices[3].active, "a key up, another down: the voice runs on")
  note_off(context, 3, 60)
  assert_true(not S.voices[3].active, "the last key up stops it, in release mode")
  assert_equal(S.midi_state.started[3], nil, "and clears started")
end)

-- 3.9 (#1028): the midi notes tables (docs/notes/lua/midi.md, Machines,
-- midi notes for release mode and midi notes, latch), one a note off mode:
-- a row's outcome depends on the mode, and a change of mode is a reset, so
-- each state sets midi_note_off first, then enters the state (latch's stop
-- held back alone sets latch last: the mark is set in release mode and
-- outlives the change until the next LFO step). Every state is voice 1's,
-- the selected voice, which channel 1's notes play (per voice). The release
-- table's voice plays one-shot slices (notes 36 to 39, each 0.5 s) so that
-- a note can play to its end; the latch table's is a synth voice (60, 64,
-- 67) but in stop held back, where the slices hold the stop back first.
-- A state keeps on context the notes down in the order pressed (down), the
-- next key's note (next_note) and the source a switch picks (switch_to)
local MIDI_NOTES = { voice = 1, channel = 1, grid_slice = 3, grid_key = 103, past_the_slices = 1 }

local function set_note_off(mode) params:set("midi_note_off", option_index("midi_note_off", mode)) end

-- Whether voice's release-mode stop is held back: stop_pending, a local of
-- lib/midi_in.lua that its midi notes invariant reads (the module has no reader)
local function held_back_mark(S, voice)
  for _, record in ipairs(S.registry.invariants) do
    if record.name == "midi notes" then
      local index = 1
      while true do
        local name, value = debug.getupvalue(record.fn, index)
        if not name then break end
        if name == "stop_pending" then return value[voice] == true end
        index = index + 1
      end
    end
  end
  error("the midi notes invariant reads no stop_pending")
end

local function midi_notes_state()
  local S = local_value("S")
  local keys, mark = next(S.midi_state.held[MIDI_NOTES.voice]) ~= nil, held_back_mark(S, MIDI_NOTES.voice)
  if keys and mark then return "keys down and the held-back stop both" end
  return keys and "keys down" or mark and "stop held back" or "no key"
end

local function midi_notes_voice_stopped(S)
  if S.voices[MIDI_NOTES.voice].active then toggle_voice(MIDI_NOTES.voice) end
end

-- The release table's voice: one-shot slices (a quarter of the 2 s file in
-- 0.5 s), release mode set first
local function release_slices(context)
  set_note_off("release")
  local S = slice_voice_one(context, 3)
  function S.lib.scan.pass_seconds(_, fraction) return fraction * 2 end
  context.switch_to = params:get("v" .. MIDI_NOTES.voice .. "_source") + 1
  return S
end

-- The voice stopped, then started by its keys: notes pressed and held
local function midi_notes_press(context, notes)
  midi_notes_voice_stopped(local_value("S"))
  context.down = {}
  for _, note in ipairs(notes) do
    note_on(context, MIDI_NOTES.channel, note)
    context.down[#context.down + 1] = note
  end
end

-- A release-mode stop held back: the voice started by note 36, whose
-- one-shot slice plays on after its key lifts
local function held_back_stop(context)
  release_slices(context)
  midi_notes_press(context, { 36 })
  note_off(context, MIDI_NOTES.channel, 36)
  context.down, context.next_note = {}, 37
end

local function lift_all(context)
  for index = #context.down, 1, -1 do note_off(context, MIDI_NOTES.channel, context.down[index]) end
end

-- The events both tables share
local function midi_notes_events(own)
  local events = {
    ["key down"] = function(context) note_on(context, MIDI_NOTES.channel, context.next_note) end,
    ["key up, others down"] = function(context) note_off(context, MIDI_NOTES.channel, context.down[#context.down]) end,
    ["the voice's stop"] = function()
      assert_true(local_value("S").voices[MIDI_NOTES.voice].active, "the voice runs before its stop")
      toggle_voice(MIDI_NOTES.voice)
    end,
    ["a reset"] = function() reset_midi_input() end,
    ["a panic"] = function(context)
      context.midi.send(1, { type = "cc", cc = 123, val = 0, ch = MIDI_NOTES.channel })
    end,
    ["a running voice's source switch"] = function(context)
      assert_true(local_value("S").voices[MIDI_NOTES.voice].active, "the voice runs before its switch")
      params:set("v" .. MIDI_NOTES.voice .. "_source", context.switch_to)
    end,
  }
  for name, fn in pairs(own) do events[name] = fn end
  return events
end

-- A row's check: what its Effect cell claims. running, started (true or
-- false); sounding and gone (notes MIDI's allocator records hold, or do
-- not); down and up (keys); sent (every engine call since the event, none
-- filtered out); lists (each down key's note on lists the voice);
-- mark (false: no held-back stop); after (a function of context and S, run last)
local function midi_notes_checks(want)
  return function(context)
    local S = local_value("S")
    local voice, channel = MIDI_NOTES.voice, MIDI_NOTES.channel
    if want.sent ~= nil then assert_equal(call_names(context), want.sent, "the messages sent") end
    if want.running ~= nil then
      assert_equal(S.voices[voice].active, want.running, want.running and "the voice runs" or "the voice is stopped")
    end
    if want.started ~= nil then assert_equal(S.midi_state.started[voice] == true, want.started, "started") end
    for _, note in ipairs(want.sounding or {}) do
      assert_true(S.lib.notes.find(voice, "midi", key_of(channel, note)) ~= nil, "MIDI's note " .. note .. " plays")
    end
    for _, note in ipairs(want.gone or {}) do
      assert_equal(S.lib.notes.find(voice, "midi", key_of(channel, note)), nil, "MIDI's note " .. note .. " is gone")
    end
    for _, note in ipairs(want.down or {}) do
      assert_true(S.midi_state.held[voice][key_of(channel, note)], "key " .. note .. " is down")
      if want.lists then
        assert_equal(S.midi_state.note_voice[channel][note][1], voice, "key " .. note .. "'s note on lists the voice")
      end
    end
    for _, note in ipairs(want.up or {}) do
      assert_equal(S.midi_state.held[voice][key_of(channel, note)], nil, "key " .. note .. " is up")
    end
    if want.mark ~= nil then assert_equal(held_back_mark(S, voice), want.mark, "the held-back stop") end
    if want.after then want.after(context, S) end
  end
end

-- keys down + the voice's stop, in both modes: the notes forgotten, the
-- keys kept, and their offs send nothing
local stopped_under_keys = function(context, S)
  assert_equal(S.lib.notes.held(MIDI_NOTES.voice), 0, "the stop forgot the voice's notes")
  context.clear_engine_calls()
  lift_all(context)
  assert_equal(call_names(context), "", "the keys' offs send nothing")
end

h.transition_table({
  name = "midi notes",
  notes = {"docs/notes/lua/midi.md", "midi notes"},
  states = {
    -- the voice runs from the start-up, which no MIDI note started
    ["no key"] = function(context)
      local S = release_slices(context)
      assert_true(S.voices[MIDI_NOTES.voice].active and not S.midi_state.started[MIDI_NOTES.voice],
        "the start-up runs the voice, which no MIDI note started")
      context.down, context.next_note = {}, 36
      context.clear_engine_calls()
    end,
    ["keys down"] = function(context)
      release_slices(context)
      midi_notes_press(context, { 36, 37 })
      context.next_note = 38
      context.clear_engine_calls()
    end,
    ["stop held back"] = function(context)
      held_back_stop(context)
      context.clear_engine_calls()
    end,
  },
  events = midi_notes_events({
    ["last key up, nothing plays to its end"] = function(context)
      context.clock.run_for(MIDI_NOTES.past_the_slices)  -- the keys held past their slices' ends
      lift_all(context)
    end,
    ["last key up, a note plays to its end"] = function(context) lift_all(context) end,
    ["the LFO step, nothing plays to its end"] = function(context)
      context.clock.run_for(MIDI_NOTES.past_the_slices)  -- every slice ends at its time, the LFO steps run
    end,
    ["the LFO step, a note still plays to its end"] = function(context)
      local S = local_value("S")
      assert_true(S.lib.slices.play(MIDI_NOTES.voice, MIDI_NOTES.grid_slice,
        { owner = "grid", key = MIDI_NOTES.grid_key, velocity = 0.5 }), "a grid key's one-shot slice")
      lfo_step(context)
    end,
    ["latch set, then the LFO step"] = function(context)
      set_note_off("latch")
      lfo_step(context)
    end,
  }),
  state_of = midi_notes_state,
  rows = {
    {"no key", "key down", "keys down", check = midi_notes_checks({down = {36}, sounding = {36}, started = false})},
    {"no key", "the voice's stop", "no key", check = midi_notes_checks({running = false})},
    {"no key", "a reset", "no key", check = midi_notes_checks({sent = "", running = true})},
    {"no key", "a panic", "no key", check = midi_notes_checks({running = true})},
    {"no key", "a running voice's source switch", "no key", check = midi_notes_checks({running = true, started = false})},
    {"no key", "the LFO step, nothing plays to its end", "no key", check = midi_notes_checks({running = true})},
    {"no key", "the LFO step, a note still plays to its end", "no key", check = midi_notes_checks({running = true})},
    {"no key", "latch set, then the LFO step", "no key", check = midi_notes_checks({running = true})},
    {"keys down", "key down", "keys down", check = midi_notes_checks({down = {36, 37, 38}, sounding = {38}})},
    {"keys down", "key up, others down", "keys down",
      check = midi_notes_checks({sent = "", up = {37}, sounding = {37}, running = true})},
    {"keys down", "last key up, nothing plays to its end", "no key", check = midi_notes_checks({running = false, started = false})},
    {"keys down", "last key up, a note plays to its end", "stop held back",
      check = midi_notes_checks({running = true, sounding = {36, 37}})},
    {"keys down", "the voice's stop", "keys down",
      check = midi_notes_checks({running = false, down = {36, 37}, after = stopped_under_keys})},
    {"keys down", "a reset", "no key", check = midi_notes_checks({running = false, started = false})},
    {"keys down", "a panic", "no key", check = midi_notes_checks({running = false, started = false})},
    {"keys down", "a running voice's source switch", "keys down",
      check = midi_notes_checks({running = true, down = {36, 37}, lists = true, gone = {36, 37}, started = true,
        after = function(context, S)
          lift_all(context)
          context.clock.run_for(MIDI_NOTES.past_the_slices)
          assert_true(not S.voices[MIDI_NOTES.voice].active, "the last key's lift stops the voice (#1287)")
        end})},
    {"keys down", "the LFO step, nothing plays to its end", "keys down", check = midi_notes_checks({running = true, down = {36, 37}})},
    {"keys down", "the LFO step, a note still plays to its end", "keys down", check = midi_notes_checks({running = true, down = {36, 37}})},
    {"keys down", "latch set, then the LFO step", "no key", check = midi_notes_checks({running = true, gone = {36, 37}})},
    {"stop held back", "key down", "keys down", check = midi_notes_checks({down = {37}, mark = false})},
    {"stop held back", "the voice's stop", "no key", check = midi_notes_checks({running = false})},
    {"stop held back", "a reset", "stop held back", check = midi_notes_checks({running = true, gone = {36},
      after = function(context, S)
        lfo_step(context)
        assert_true(not S.voices[MIDI_NOTES.voice].active, "the next LFO step stops the voice")
      end})},
    {"stop held back", "a panic", "no key", check = midi_notes_checks({running = false, started = false})},
    {"stop held back", "a running voice's source switch", "no key", check = midi_notes_checks({running = true,
      after = function(context, S)
        context.clock.run_for(MIDI_NOTES.past_the_slices)
        assert_true(S.voices[MIDI_NOTES.voice].active, "the new source keeps sounding")
      end})},
    {"stop held back", "the LFO step, nothing plays to its end", "no key", check = midi_notes_checks({running = false, started = false})},
    {"stop held back", "the LFO step, a note still plays to its end", "stop held back", check = midi_notes_checks({running = true})},
    {"stop held back", "latch set, then the LFO step", "no key", check = midi_notes_checks({running = true})},
  },
  impossible = {
    {"no key", "key up, others down", "no key is down to lift"},
    {"no key", "last key up, nothing plays to its end", "no key is down to lift"},
    {"no key", "last key up, a note plays to its end", "no key is down to lift"},
    {"stop held back", "key up, others down", "no key is down: the mark is set only with none down"},
    {"stop held back", "last key up, nothing plays to its end", "no key is down: the mark is set only with none down"},
    {"stop held back", "last key up, a note plays to its end", "no key is down: the mark is set only with none down"},
  },
})

h.transition_table({
  name = "midi notes, latch",
  notes = {"docs/notes/lua/midi.md", "midi notes, latch"},
  states = {
    -- a released key started the voice: its note sounds on, latched
    ["no key"] = function(context)
      set_note_off("latch")
      midi_notes_voice_stopped(local_value("S"))
      press(context, MIDI_NOTES.channel, 60)
      context.down, context.next_note = {}, 64
      context.switch_to = params:get("v" .. MIDI_NOTES.voice .. "_source") + 1
      context.clear_engine_calls()
    end,
    ["keys down"] = function(context)
      set_note_off("latch")
      midi_notes_press(context, { 60, 64 })
      context.next_note = 67
      context.switch_to = params:get("v" .. MIDI_NOTES.voice .. "_source") + 1
      context.clear_engine_calls()
    end,
    -- a release-mode stop held back, then latch set: the mark lasts until the next LFO step
    ["stop held back"] = function(context)
      held_back_stop(context)
      set_note_off("latch")
      context.clear_engine_calls()
    end,
  },
  events = midi_notes_events({
    ["last key up"] = function(context) lift_all(context) end,
    ["the LFO step"] = function(context) lfo_step(context) end,
  }),
  state_of = midi_notes_state,
  rows = {
    {"no key", "key down", "keys down", check = midi_notes_checks({gone = {60}, down = {64}, sounding = {64}})},
    {"no key", "the voice's stop", "no key", check = midi_notes_checks({running = false,
      after = function(_, S) assert_equal(S.lib.notes.held(MIDI_NOTES.voice), 0, "its latched note forgotten") end})},
    {"no key", "a reset", "no key", check = midi_notes_checks({sent = "", running = true, gone = {60}})},
    {"no key", "a panic", "no key", check = midi_notes_checks({running = false, started = false})},
    {"no key", "a running voice's source switch", "no key", check = midi_notes_checks({running = true, started = true,
      after = function(context, S)
        context.midi.send(1, { type = "cc", cc = 123, val = 0, ch = MIDI_NOTES.channel })
        assert_true(not S.voices[MIDI_NOTES.voice].active, "a panic still stops it")
      end})},
    {"no key", "the LFO step", "no key", check = midi_notes_checks({running = true, sounding = {60}})},
    {"keys down", "key down", "keys down", check = midi_notes_checks({down = {60, 64, 67}, sounding = {60, 64, 67}})},
    {"keys down", "key up, others down", "keys down",
      check = midi_notes_checks({sent = "", up = {64}, sounding = {64}})},
    {"keys down", "last key up", "no key", check = midi_notes_checks({running = true, sounding = {60, 64}, started = true})},
    {"keys down", "the voice's stop", "keys down",
      check = midi_notes_checks({running = false, down = {60, 64}, after = stopped_under_keys})},
    {"keys down", "a reset", "no key", check = midi_notes_checks({running = true, gone = {60, 64}})},
    {"keys down", "a panic", "no key", check = midi_notes_checks({running = false, started = false})},
    {"keys down", "a running voice's source switch", "keys down",
      check = midi_notes_checks({running = true, down = {60, 64}, lists = true, started = true})},
    {"keys down", "the LFO step", "keys down", check = midi_notes_checks({running = true, down = {60, 64}})},
    {"stop held back", "key down", "keys down", check = midi_notes_checks({down = {37}, mark = false})},
    {"stop held back", "the voice's stop", "no key", check = midi_notes_checks({running = false})},
    {"stop held back", "a reset", "stop held back", check = midi_notes_checks({running = true})},
    {"stop held back", "a panic", "no key", check = midi_notes_checks({running = false, started = false})},
    {"stop held back", "a running voice's source switch", "no key", check = midi_notes_checks({running = true})},
    {"stop held back", "the LFO step", "no key", check = midi_notes_checks({running = true})},
  },
  impossible = {
    {"no key", "key up, others down", "no key is down to lift"},
    {"no key", "last key up", "no key is down to lift"},
    {"stop held back", "key up, others down", "no key is down: the mark is set only with none down"},
    {"stop held back", "last key up", "no key is down: the mark is set only with none down"},
  },
})

-- 2b's review, the controller's ruling: the note hooks' heard hears every
-- MIDI note a voice receives, a note outside its slices included, and starts nothing
test("the heard note hook hears every note a voice receives, outside its slices too", function()
  local context, S = sliced_voice(3)
  local heard = {}
  S.register_note_hook({ name = "probe heard", heard = function(voice, note, velocity)
    heard[#heard + 1] = string.format("%d:%d:%.3f", voice, note, velocity)
  end })
  note_on(context, 1, 36, 127)
  note_on(context, 1, 72, 64)
  note_off(context, 1, 72); note_off(context, 1, 36)
  assert_equal(table.concat(heard, " "), "1:36:1.000 1:72:0.504", "both notes, the second outside the slices")
  context.clear_engine_calls()
  note_on(context, 1, 72, 64)
  assert_equal(#context.engine_calls, 0, "the note outside the slices still plays nothing")
  -- a hook that raises is contained: the note plays on
  S.register_note_hook({ name = "probe raises", heard = function() error("boom") end })
  note_on(context, 1, 37, 100)
  h.claim_script_errors(context, 1, "strata: note hook probe raises heard failed: ", "boom")
  assert_true(S.lib.notes.find(1, "midi", key_of(1, 37)) ~= nil, "slice 2 played")
  assert_true(not pcall(S.register_note_hook, { name = "probe bad", heard = 1 }), "heard is a function")
end)

test("with slices off a buffer voice's MIDI notes are 3.6's", function()
  local context, S = sliced_voice(1)
  assert_true(not S.lib.slices.takes_notes(1))
  note_on(context, 1, 72)
  assert_near(params:get("v1_buf_rate"), 2, 1e-9, "72 plays rate 2")
  assert_equal(#context.calls_named("noteRegion"), 0)
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    assert_true(not call.args[2]:find("^region"), "no region sent: " .. call.args[2])
  end
  note_on(context, 1, 40)
  assert_equal(#context.calls_named("noteOn"), 1, "a second note: an extra note, pitched")
  assert_near(context.calls_named("noteOn")[1].args[5], 2 ^ (-20 / 12), 1e-9)
end)

end
