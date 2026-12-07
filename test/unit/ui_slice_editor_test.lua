-- test/unit/ui_slice_editor_test.lua
-- The slice editor (lib/ui/slice_editor.lua, S.lib.ui_slice_editor, 3.7
-- design §3.7): a modal owner K3 opens from BUFFER's slices field. It
-- picks, nudges, adds and deletes a file's markers and edits the file's
-- mode, amount, tempo, bars, key and normalize. The slices and the file's
-- settings are S.lib.slices' and S.lib.samples' (packages 2b and 2d): the
-- tests set doubles of the functions the editor consumes (h.slice_doubles)
-- Run alone: lua test/run.lua ui_slice_editor

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local load_strata, local_value, next_frame, finish_startup = h.load_strata, h.local_value, h.next_frame, h.finish_startup
local show_page, assert_screen_layout, hint_text, tap = h.show_page, h.assert_screen_layout, h.hint_text, h.tap

-- The editor's doubles (h.slice_doubles' editor ones: the slot's
-- markers, settings, frames and rate, and a log of the edits made), set as
-- fields of the real S.lib.slices, S.lib.samples and S.lib.waveforms after
-- startup
local function plug_doubles()
  return h.slice_doubles(local_value("S"), nil, { editor = true })
end

-- A slot holding `seconds` of audio, as the engine reports it
local function with_audio(context, slot, seconds)
  local S = local_value("S")
  load_buffer(slot, "/tmp/take" .. slot .. ".wav")
  context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent, seconds))
end

-- A started script with the doubles, BUFFER shown, slot 1 holding 2 s
-- (96000 frames) cut at {0, 12000, 24000, 48000} in equal mode
local function loaded(seconds)
  local context = load_strata()
  finish_startup(context)
  local fake = plug_doubles()
  local S = local_value("S")
  show_page("BUFFER")
  with_audio(context, 1, seconds or 2)
  S.lib.samples.settings(1).mode = 2
  S.lib.samples.settings(1).count = 4
  fake.markers[1] = { 0, 12000, 24000, 48000 }
  return context, S, fake, S.lib.ui_slice_editor
end

local function with_alt(fn) key(1, 1); fn(); key(1, 0) end

-- Start (running true) or stop a voice, whatever it does now
local function run_voice(voice, running)
  if local_value("S").voices[voice].active ~= running then toggle_voice(voice) end
end

-- Move BUFFER's field cursor to field n
local function to_field(n) with_alt(function() enc(2, -20); enc(2, n - 1) end) end

-- A field drawn as its label and, on the same row, its value
local function pair(context, label, value)
  for _, entry in ipairs(context.screen.texts) do
    if entry.text == label then
      for _, other in ipairs(h.texts_on_row(context, entry.y)) do
        if other.text == value and other.align == "right" then return true end
      end
    end
  end
  return false
end

local function screen_has(context, text)
  for _, entry in ipairs(context.screen.texts) do
    if entry.text == text then return true end
  end
  return false
end

-- The editor's rows mode on the row named `name`
local function pick_row(editor, name)
  with_alt(function() enc(2, -20) end)   -- into the rows, on the row last picked
  local rows = editor.EDITOR.rows
  local index
  for k, row in ipairs(rows) do if row == name then index = k end end
  with_alt(function() enc(2, -#rows); enc(2, index - 1) end)
  assert_equal(editor.state().row, name, "the row " .. name .. " is picked")
end

test("K3 on BUFFER's slices field opens the editor and records nothing; on any other field it records", function()
  local context, S, _, editor = loaded()
  to_field(12)
  redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:edit", "the slices field names K3's edit")
  context.clear_engine_calls()
  tap(3)
  assert_true(editor.is_open(), "K3 opens the editor")
  assert_equal(S.lib.ui_modal.top() ~= nil, true, "as a modal owner")
  assert_equal(editor.state().slot, 1, "for the cursor's slot")
  assert_equal(#context.calls_named("recordBufferRequest"), 0, "and records nothing")
  redraw()
  assert_true(screen_has(context, "buf 1") and screen_has(context, "slices"), "its title")
  tap(2)
  assert_true(not editor.is_open(), "K2 closes it")
  -- an empty slot: refused, with BUFFER's empty flash
  enc(2, 1); tap(3); redraw()
  assert_true(not editor.is_open(), "no editor for a slot with no audio")
  assert_equal(hint_text(context), "buf 2 empty")
  assert_equal(#context.calls_named("recordBufferRequest"), 0)
  -- every other field: K3 records
  to_field(11); tap(3)
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "K3 on fric records")
  assert_true(not editor.is_open())
end)

test("E2 picks a marker and E3 nudges it by a millisecond, ALT by a tenth", function()
  local context, _, fake, editor = loaded()
  assert_true(editor.open(1))
  redraw()
  assert_equal(editor.state().marker, 1, "the editor opens on the first marker")
  assert_true(pair(context, "slice", "1/4"), "slice 1/4")
  enc(2, 2)
  assert_equal(editor.state().marker, 3, "E2 picks marker 3")
  enc(3, 1)
  assert_equal(fake.log[#fake.log], "nudge 1 3 48", "one detent at 48 kHz: 48 frames")
  with_alt(function() enc(3, 1) end)
  assert_equal(fake.log[#fake.log], "nudge 1 3 5", "with ALT 4.8 frames, rounded to 5")
  enc(3, -2)
  assert_equal(fake.log[#fake.log], "nudge 1 3 -96", "two detents down")
  assert_equal(fake.markers[1][3], 24000 + 48 + 5 - 96)
  redraw()
  assert_true(screen_has(context, "at") and screen_has(context, "0.499s"), "its seconds: 23957 / 48000")
  enc(2, 10)
  assert_equal(editor.state().marker, 4, "E2 stops at the last marker")
  enc(2, -10)
  assert_equal(editor.state().marker, 1, "and at the first")
  local before = #fake.log
  enc(3, 1); with_alt(function() enc(3, 1) end)
  assert_equal(#fake.log, before, "the first marker never moves")
  assert_equal(fake.markers[1][1], 0)
end)

test("K3 adds a marker at the playhead, and ALT+K3 deletes the selected one", function()
  local context, S, fake, editor = loaded()
  params:set("v1_source", 2)            -- voice 1 reads slot 1
  params:set("v1_buf_scan", 0); params:set("v1_buf_pos", 0.375)
  run_voice(1, true)
  assert_true(S.voices[1].active)
  editor.open(1)
  tap(3)
  assert_equal(fake.log[#fake.log], "add 1 36000", "at the running voice's playhead: 0.375 of 96000")
  assert_equal(editor.state().marker, 4, "the new marker is selected")
  -- stopped: the middle of the selected slice
  run_voice(1, false)
  enc(2, -2)                              -- marker 2: 12000 to 24000
  tap(3)
  assert_equal(fake.log[#fake.log], "add 1 18000", "a stopped voice: the middle of slice 2")
  assert_equal(editor.state().marker, 3)
  -- the last slice runs to the end of the frames
  enc(2, 10); tap(3)
  assert_equal(fake.log[#fake.log], "add 1 72000", "the middle of 48000 to 96000")
  -- a voice that reads another slot: the middle too
  params:set("v1_source", 3); run_voice(1, true)
  enc(2, -10); tap(3)
  assert_equal(fake.log[#fake.log], "add 1 6000", "the selected voice reads slot 2: the middle of slice 1")
  run_voice(1, false)
  -- ALT+K3 deletes the selected marker
  enc(2, 1)
  assert_equal(editor.state().marker, 3)
  with_alt(function() tap(3) end)
  assert_equal(fake.log[#fake.log], "delete 1 3", "ALT+K3 deletes marker 3")
  assert_equal(table.concat(fake.markers[1], " "), "0 6000 18000 24000 36000 48000 72000")
  assert_equal(editor.state().marker, 2, "the one before it is selected")
  enc(2, -10)
  local before = #fake.log
  with_alt(function() tap(3) end)
  assert_equal(#fake.log, before, "the first marker is never deleted")
  assert_true(editor.is_open(), "and K3 closes nothing")
  redraw()
  assert_equal(hint_text(context), "K2:back K3:add E2:sel E3:move")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K3:delete E2:rows E3:fine")
  key(1, 0)
end)

-- #736: one style in every view, the other modal editors' (SEQ's step
-- editor, the zones editor: "K2:back K3:step E3:level"), each hint whole on
-- the 128 px hint row in norns' font, naming every key its view takes
test("every view's hint is in the colon style and fits the hint row", function()
  local context, S, _, editor = loaded()
  editor.open(1)
  local function hint_with(alt)
    if alt then key(1, 1) end
    redraw()
    local text = hint_text(context)
    if alt then key(1, 0) end
    return text
  end
  local function check(text, wanted)
    assert_equal(text, wanted)
    for word in text:gmatch("%S+") do
      assert_true(word:match("^[KE][23]:%l+$") ~= nil, "'" .. word .. "' of '" .. text .. "' is <key>:<action>")
    end
    assert_true(h.text_width(text) <= 128, "'" .. text .. "' is " .. h.text_width(text) .. " px, over the hint row")
    assert_true(S.lib.ui_header.hint_fits(text), "'" .. text .. "' shows whole")
  end
  check(hint_with(false), "K2:back K3:add E2:sel E3:move")
  check(hint_with(true), "K3:delete E2:rows E3:fine")
  pick_row(editor, "tempo")
  check(hint_with(false), "K2:back E2:slices E3:edit")
  check(hint_with(true), "E2:row E3:edit")
end)

test("an add at 64 markers flashes and adds nothing", function()
  local context, _, fake, editor = loaded()
  local list = {}
  for k = 1, 64 do list[k] = (k - 1) * 1000 end
  fake.markers[1] = list
  editor.open(1)
  tap(3); redraw()
  assert_equal(#fake.markers[1], 64, "still 64")
  assert_equal(hint_text(context), "64 slices max", "the hint row says why")
  assert_screen_layout(context, "the editor's full flash")
end)

test("turning the amount after a hand edit remakes the slices and says edits dropped", function()
  local context, S, fake, editor = loaded()
  context.set_time(100)
  editor.open(1)
  pick_row(editor, "amount")
  redraw()
  assert_true(screen_has(context, "count") and screen_has(context, "4"), "equal mode's amount is the count")
  enc(3, 1); redraw()
  assert_equal(S.lib.samples.settings(1).count, 5, "E3 sets the count")
  assert_equal(fake.made, 1, "and makes the slices")
  assert_true(hint_text(context) ~= "edits dropped", "nothing was edited by hand")
  -- a hand edit, then the amount
  enc(2, 1)                               -- E2: back to the markers
  assert_equal(editor.state().view, "markers")
  enc(2, 1); enc(3, 1)
  assert_true(S.lib.samples.settings(1).edited, "a nudge is a hand edit")
  pick_row(editor, "amount")
  enc(3, -1); redraw()
  assert_equal(S.lib.samples.settings(1).count, 4)
  assert_equal(fake.made, 2)
  assert_equal(hint_text(context), "edits dropped", "the flash says the edits went")
  -- transients: the sensitivity, 0-100
  context.set_time(110)
  S.lib.samples.settings(1).mode = 3
  enc(3, 3); redraw()
  assert_equal(S.lib.samples.settings(1).sensitivity, 53, "E3 sets the sensitivity in transients mode")
  assert_true(screen_has(context, "sens") and screen_has(context, "53%"))
  enc(3, 100)
  assert_equal(S.lib.samples.settings(1).sensitivity, 100, "at most 100")
  -- off: the count is kept for later and nothing is made
  S.lib.samples.settings(1).mode = 1
  local made = fake.made
  enc(3, -100)
  assert_equal(S.lib.samples.settings(1).count, 2, "the count stops at 2")
  assert_equal(fake.made, made, "in off nothing is made")
end)

test("mode, tempo, bars, key and norm edit the file's settings", function()
  local context, S, fake, editor = loaded(8)
  local settings = S.lib.samples.settings(1)
  settings.mode = 1
  editor.open(1)
  pick_row(editor, "mode")
  redraw(); assert_true(screen_has(context, "off"))
  enc(3, 1)
  assert_equal(settings.mode, 2, "E3 steps the mode"); assert_equal(fake.made, 1, "and makes the slices")
  enc(3, 5)
  assert_equal(settings.mode, 3); redraw()
  assert_true(screen_has(context, "transients"))
  -- tempo: from none a turn up starts at the clock's tempo, 0.1 a detent
  pick_row(editor, "tempo")
  redraw(); assert_true(screen_has(context, "--"), "no tempo")
  enc(3, -1)
  assert_equal(settings.tempo, nil, "a turn down from none does nothing")
  enc(3, 1)
  assert_equal(settings.tempo, clock.get_tempo(), "the clock's tempo")
  enc(3, 5)
  assert_true(math.abs(settings.tempo - (clock.get_tempo() + 0.5)) < 1e-9, "0.1 a detent")
  settings.tempo = 20
  redraw(); assert_true(screen_has(context, "20.0"))
  enc(3, -1); redraw()
  assert_equal(settings.tempo, nil, "below 20 it clears")
  assert_equal(fake.log[#fake.log], "set 1 tempo nil")
  settings.tempo = 299.95
  enc(3, 5)
  assert_equal(settings.tempo, 300, "at most 300")
  -- bars, on an 8 s slot
  settings.tempo = 30
  pick_row(editor, "bars")
  redraw(); assert_true(screen_has(context, "bars") and screen_has(context, "1"), "8 s at 30 BPM: one bar")
  enc(3, 1)
  assert_equal(settings.tempo, 60, "bars 2 on an 8 s slot: tempo 60")
  enc(3, -3)
  assert_equal(settings.tempo, 30, "down to 1 bar: 1/2 would be 15 BPM, refused")
  enc(3, 5)
  assert_equal(settings.tempo, 240, "up to 8 bars: 16 would be 480 BPM, refused")
  redraw(); assert_true(screen_has(context, "8"))
  settings.tempo = 45
  redraw(); assert_true(screen_has(context, "1.50"), "a count that is not on the list")
  enc(3, 1)
  assert_equal(settings.tempo, 60, "up from 1.5: 2 bars")
  settings.tempo = 120 * 0.25 * 1.01 * 2
  redraw(); assert_true(screen_has(context, "2.02"))
end)

test("the key row sets a MIDI note number and norm shows its gain", function()
  local context, S, fake, editor = loaded()
  local settings = S.lib.samples.settings(1)
  editor.open(1)
  pick_row(editor, "key")
  redraw(); assert_true(screen_has(context, "--"), "the key unset")
  enc(3, -1); assert_equal(settings.key, nil, "a turn down from unset: still unset")
  enc(3, 3); redraw()
  assert_equal(settings.key, 60, "a turn up from unset starts at the rate's root note, 60")
  assert_true(screen_has(context, "C3"), "60 is C3")
  enc(3, -60); redraw()
  assert_equal(settings.key, 0); assert_true(screen_has(context, "C-2"), "as norns names note 0")
  enc(3, 200); assert_equal(settings.key, 127, "at most 127")
  enc(3, -200); assert_equal(settings.key, nil, "down past 0: unset")
  assert_equal(fake.log[#fake.log], "set 1 key nil")
  pick_row(editor, "norm")
  redraw(); assert_true(screen_has(context, "off"))
  fake.gain = 4
  enc(3, 1); redraw()
  assert_equal(settings.normalize, true, "E3 up: on")
  assert_true(screen_has(context, "+12.0dB"), "showing the gain in dB")
  fake.gain = 16; redraw()
  assert_true(screen_has(context, "+24.1dB"))
  enc(3, -1)
  assert_equal(settings.normalize, false, "E3 down: off")
end)

test("a MIDI note sets the key while its row is picked, and at no other time", function()
  local context, S, _, editor = loaded()
  local settings = S.lib.samples.settings(1)
  local function note(number)
    context.midi.send(1, { type = "note_on", note = number, vel = 100, ch = 1 })
    context.midi.send(1, { type = "note_off", note = number, vel = 0, ch = 1 })
    for _ = 1, 2 do context.clock.advance_until(S.lfo_clock) end
  end
  note(50)
  assert_equal(settings.key, nil, "the editor closed: nothing")
  editor.open(1)
  note(51)
  assert_equal(settings.key, nil, "the markers: nothing")
  pick_row(editor, "tempo")
  note(52)
  assert_equal(settings.key, nil, "another row: nothing")
  pick_row(editor, "key")
  note(57)
  assert_equal(settings.key, 57, "the key row: the note's number")
  redraw(); assert_true(screen_has(context, "A2"))
  note(62)
  assert_equal(settings.key, 62, "each note sets it again")
  tap(2)
  note(64)
  assert_equal(settings.key, 62, "closed again: nothing")
end)

-- #1893: a bind of the edited slot that keeps its settings (a take's end)
-- forgets a key noted before it, so the noted key never lands on the audio
-- the bind brought
test("a key noted before a bind of the edited slot that keeps its settings is never set (#1893)", function()
  local context, S, fake, editor = loaded()
  local settings = S.lib.samples.settings(1)
  editor.open(1)
  pick_row(editor, "key")
  context.midi.send(1, { type = "note_on", note = 57, vel = 100, ch = 1 })
  context.midi.send(1, { type = "note_off", note = 57, vel = 0, ch = 1 })
  fake.bind(1)
  assert_true(editor.is_open(), "the bind kept the settings and the editor")
  assert_true(S.lib.samples.settings(1) == settings, "the same settings record")
  for _ = 1, 2 do context.clock.advance_until(S.lfo_clock) end
  assert_equal(settings.key, nil, "the key noted before the bind is forgotten")
end)

for _, overlay in ipairs({
  {name = "STEP", open = function(S) S.lib.pages_seq.open_step_editor(1, 1, 1) end,
    close = function(S) S.lib.pages_seq.close_step_editor(1) end},
  {name = "the norns menu", open = function() _menu.set_mode(true) end,
    close = function() _menu.set_mode(false) end},
}) do
  test("the slice key learns only in view when covered by " .. overlay.name, function()
    local context = load_strata()
    finish_startup(context)
    local S = local_value("S")
    show_page("BUFFER")
    with_audio(context, 1, 2)
    local editor = S.lib.ui_slice_editor
    assert_true(editor.open(1))
    pick_row(editor, "key")
    local settings = S.lib.samples.settings(1)
    local function play(note)
      context.clear_engine_calls()
      context.midi.send(1, {type = "note_on", note = note, vel = 100, ch = 1})
      context.midi.send(1, {type = "note_off", note = note, vel = 0, ch = 1})
      assert_equal(#context.calls_named("retrigger"), 1, "the note plays on the voice")
    end
    local function tick()
      for _ = 1, 2 do context.clock.advance_until(S.lfo_clock) end
    end
    play(48)
    tick()
    assert_equal(settings.key, 48, "the visible field learns the note")
    overlay.open(S)
    play(77)
    overlay.close(S)
    tick()
    assert_equal(settings.key, 48, "a note heard under the overlay is never learned")
    play(68)
    overlay.open(S)
    tick()
    assert_equal(settings.key, 48, "losing focus before the deferred write discards it")
    overlay.close(S)
    tick()
    assert_equal(settings.key, 48, "the discarded note stays discarded")
    play(55)
    tick()
    assert_equal(settings.key, 55, "learning resumes when the key field is visible again")
  end)
end

-- Design §3.7 (the controller's ruling on 2b's review): on the key row a
-- MIDI note sets the key even on a voice that takes slice notes, where a
-- note outside the slices plays nothing (the note hooks' heard)
test("on the key row a note outside a slicing voice's slices still sets the key", function()
  local context, S, fake, editor = loaded()
  local settings = S.lib.samples.settings(1)
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)   -- voice 1 reads slot 1
  fake.takes[1] = true
  assert_true(S.lib.slices.takes_notes(1), "voice 1 takes slice notes (4 slices: notes 36-39)")
  local function note(number)
    context.midi.send(1, { type = "note_on", note = number, vel = 100, ch = 1 })
    context.midi.send(1, { type = "note_off", note = number, vel = 0, ch = 1 })
    for _ = 1, 2 do context.clock.advance_until(S.lfo_clock) end
  end
  editor.open(1)
  note(57)
  assert_equal(settings.key, nil, "the markers view: nothing")
  pick_row(editor, "key")
  context.clear_engine_calls()
  note(57)
  assert_equal(settings.key, 57, "a note outside the slices sets the key")
  assert_equal(#context.calls_named("retrigger"), 0, "and plays nothing")
  note(37)
  assert_equal(settings.key, 37, "a slice's note sets it too")
  pick_row(editor, "tempo")
  note(60)
  assert_equal(settings.key, 37, "another row: nothing")
end)

test("the editor shows analyzing until the candidates arrive", function()
  local context, _, fake, editor = loaded()
  editor.open(1)
  fake.analyzing[1] = true
  redraw()
  assert_true(screen_has(context, "analyzing"), "analyzing")
  assert_true(not screen_has(context, "slice"), "in place of slice i/n")
  assert_true(local_value("S").lib.ui_modal.top().animates(), "the editor redraws until the report")
  assert_screen_layout(context, "the editor analyzing")
  fake.analyzing[1] = false
  redraw()
  assert_true(pair(context, "slice", "1/4"))
end)

-- Slot 1's peaks file, every point at `peak`, as the engine writes it
local function write_peaks(context, S, frames, peak)
  load_buffer(1, "/tmp/take1.wav")
  local folder = S.lib.scenes.scene_data_dir
  util.make_dir(folder)
  local values = {}
  for index = 1, S.constants.WAVEFORM_POINTS do values[index] = string.format("%.3f", peak) end
  local file = assert(io.open(folder .. "buf1.peaks", "w"))
  file:write("strata-peaks 1\nslot 1\nframes " .. frames .. "\nrate 48000\ngeneration 1\npeaks "
    .. table.concat(values, " ") .. "\n")
  file:close()
  -- a load over audio reports 0 s first, then its length (lib/buffers.lua's awaiting_zero)
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, S.buffers[1].loads_sent, 0))
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, S.buffers[1].loads_sent, frames / 48000))
  context.clock.run_for(0.2)
end

test("the editor draws the waveform at 2 px, its markers above it and the playing slice", function()
  local context, S, fake, editor = loaded()
  write_peaks(context, S, 96000, 0.5)
  editor.open(1)
  enc(2, 1)
  fake.playing[1] = { 3 }
  params:set("v1_source", 2)
  redraw()
  local LAYOUT = editor.EDITOR.layout
  local columns, ticks, span = {}, {}, {}
  for _, rect in ipairs(context.screen.rects) do
    if rect.w == 2 and rect.y >= LAYOUT.wave_top then columns[rect.x] = rect.level end
    if rect.y == LAYOUT.tick_y and rect.w == 1 then ticks[rect.x] = rect.level end
  end
  for _, line in ipairs(h.drawn_lines(context)) do
    if line.y1 == LAYOUT.span_y and line.y2 == LAYOUT.span_y then table.insert(span, line) end
  end
  local count = 0
  for x = 0, 126, 2 do if columns[x] then count = count + 1 end end
  assert_equal(count, 64, "64 points, 2 px apart from x 0")
  assert_equal(ticks[0], 6, "marker 1 at x 0, at 6")
  assert_equal(ticks[16], 15, "the selected marker 2 (12000 of 96000) at x 16, at 15")
  assert_equal(ticks[32], 6); assert_equal(ticks[64], 6)
  assert_equal(#span, 1, "the playing slice's span")
  assert_equal(span[1].x1, 32); assert_equal(span[1].x2, 63)
  assert_equal(span[1].level, 12)
  -- the selected voice's playhead while it runs on the slot
  params:set("v1_buf_scan", 0); params:set("v1_buf_pos", 0.75); run_voice(1, true)
  redraw()
  local head
  for _, line in ipairs(h.drawn_lines(context)) do
    if line.x1 == 96 and line.x2 == 96 and line.level == 15 then head = line end
  end
  assert_true(head ~= nil, "the playhead at x 96")
end)

test("the editor lays out in each mode, with 1, 12 and 64 markers, and with each row picked", function()
  load_strata()
  local S = local_value("S")
  local BUFFER = S.constants.UI_PAGES.index.BUFFER
  local states = {}
  for index, state in ipairs(S.registry.pages[BUFFER].layout_states) do
    if state.name:match("^slice editor") then table.insert(states, { index = index, name = state.name }) end
  end
  local wanted = { "slice editor 1 marker", "slice editor 12 markers", "slice editor 64 markers (high, 300 s)",
    "slice editor analyzing", "slice editor full flash", "slice editor edits dropped flash" }
  for _, row in ipairs(S.lib.ui_slice_editor.EDITOR.rows) do table.insert(wanted, "slice editor row " .. row) end
  local listed = {}
  for _, entry in ipairs(states) do listed[entry.name] = true end
  for _, name in ipairs(wanted) do assert_true(listed[name], "a layout state " .. name) end
  for _, entry in ipairs(states) do
    for _, alt in ipairs({ false, true }) do
      local context = load_strata()
      finish_startup(context)
      plug_doubles()
      show_page("BUFFER")
      local state = local_value("S").registry.pages[BUFFER].layout_states[entry.index]
      state.setup(context)
      assert_true(local_value("S").lib.ui_slice_editor.is_open(), entry.name .. " opens the editor")
      key(1, alt and 1 or 0)
      redraw()
      assert_screen_layout(context, entry.name .. (alt and " with ALT" or ""))
      key(1, 0)
    end
  end
end)

-- These cases use the actual per-file records and the same load and MIDI
-- entry points as PARAMETERS, so a write through the previous binding shows on disk.
local function bound_file()
  local context = load_strata()
  finish_startup(context)
  local S = local_value("S")
  local old, replacement = context.audio_dir .. "first.wav", context.audio_dir .. "second.wav"
  local function report(number, seconds)
    context.polls.fire("bufferState", context.polls.buffer_state_value(1, number, seconds))
  end
  params:set("buf1_file", old)
  report(1, 2)
  S.lib.samples.set(1, "key", 45)
  show_page("BUFFER")
  to_field(12)
  return context, S.lib.ui_slice_editor, report, old, replacement
end

local function saved_key(context, path)
  local files = context.tab.load(context.data_dir .. "strata/samples.data").files
  for _, entry in ipairs(files) do
    if entry.path == path then return entry.settings.key end
  end
  error("missing sample record for " .. path)
end

test("BUFFER refuses slice edits while a replacement is loading and edits the confirmed file", function()
  local c, editor, report, old, replacement = bound_file()
  params:set("buf1_file", replacement)
  tap(3)
  redraw()
  assert_equal(hint_text(c), "buf 1 loading")
  assert_true(not editor.is_open())
  report(2, 0)
  report(2, 1)
  tap(3)
  assert_true(editor.is_open())
  pick_row(editor, "key")
  enc(3, 1)
  c.clock.run_for(0.15)
  assert_equal(saved_key(c, old), 45, "original key preserved on disk")
  assert_equal(saved_key(c, replacement), 60, "the confirmed replacement received the edit")
end)

test("a replacement closes only its slot's editor and a failed load allows editing the restored file", function()
  local c, editor, _, old, replacement = bound_file()
  tap(3)
  pick_row(editor, "key")
  params:set("buf2_file", replacement)
  assert_true(editor.is_open(), "loading another slot keeps this editor")
  params:set("buf1_file", replacement)
  enc(3, 1)
  c.clock.run_for(0.15)
  assert_equal(saved_key(c, old), 45, "turning the encoder during replacement changed the old key")
  assert_true(not editor.is_open())
  c.polls.fire("bufferLoadFailed", 2 * 2 * local_value("S").constants.NUM_BUFFERS)
  tap(3)
  assert_true(editor.is_open(), "rollback returns the confirmed original")
  pick_row(editor, "key")
  enc(3, 1)
  c.clock.run_for(0.15)
  assert_equal(saved_key(c, old), 46, "the restored file received the edit")
end)

test("reloading a different start of the same file changes the slice editing target", function()
  local c, editor, report, old = bound_file()
  tap(3)
  pick_row(editor, "key")
  load_buffer(1, old, 0.5)
  assert_true(not editor.is_open(), "another region of the same file is a different record")
  assert_true(not editor.open(1))
  report(2, 0)
  report(2, 1)
  assert_true(editor.open(1))
  assert_equal(local_value("S").lib.samples.settings(1).key, nil, "the new start has independent settings")
end)

test("a MIDI key heard before the load cannot reach the replacement before the next step", function()
  local c, editor, report, old, replacement = bound_file()
  assert_true(local_value("S").lib.samples.store_file(replacement, {key = 72}))
  local function note(pitch)
    c.midi.send(1, {type = "note_on", note = pitch, vel = 100, ch = 1})
    c.midi.send(1, {type = "note_off", note = pitch, vel = 0, ch = 1})
  end
  tap(3)
  pick_row(editor, "key")
  note(50)
  c.clock.run_for(0.15)
  assert_equal(saved_key(c, old), 50, "the focused original learned a key")
  note(63)
  params:set("buf1_file", replacement)
  report(2, 0)
  report(2, 1)
  c.clock.run_for(0.15)
  assert_equal(saved_key(c, old), 50)
  assert_equal(saved_key(c, replacement), 72, "the replacement retains its own key")
end)

test("the slot emptied under the editor closes it", function()
  local context, S, fake, editor = loaded()
  with_audio(context, 2, 3)
  editor.open(1)
  fake.bind(2)
  assert_true(editor.is_open(), "another slot's bind leaves it open")
  fake.bind(1)
  assert_true(editor.is_open(), "a bind of its slot with audio leaves it open")
  clear_buffer(1)
  S.buffers[1].seconds = 0
  fake.bind(1)
  assert_true(not editor.is_open(), "its slot emptied: closed")
  assert_equal(S.lib.ui_modal.top(), nil, "and off the stack")
  assert_true(not editor.open(1), "and it does not open on an empty slot")
end)


-- The Wave 2 landing: the editor reads S.lib.slices and S.lib.samples at
-- each use and never checks they are there, so a missing module fails
-- loudly instead of showing an empty slot
test("without the slices or the file's settings the editor fails loudly", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  with_audio(context, 1, 2)
  local samples, slices = S.lib.samples, S.lib.slices
  S.lib.samples = nil
  local ok, err = pcall(S.lib.ui_slice_editor.slot_text, 1)
  assert_true(not ok and tostring(err):find("samples", 1, true) ~= nil, "no S.lib.samples: an error: " .. tostring(err))
  S.lib.samples = samples
  assert_true(samples.set(1, "mode", 2), "equal parts: the field counts the slices")
  S.lib.slices = nil
  ok, err = pcall(S.lib.ui_slice_editor.slot_text, 1)
  assert_true(not ok and tostring(err):find("slices", 1, true) ~= nil, "no S.lib.slices: an error: " .. tostring(err))
  S.lib.slices = slices
end)

test("the amount's bounds are the file settings' own (S.lib.samples.SAMPLES)", function()
  local _, S, _, editor = loaded()
  local SAMPLES = S.lib.samples.SAMPLES
  local count_min, count_max, sensitivity_max = SAMPLES.count_min, SAMPLES.count_max, SAMPLES.sensitivity_max
  SAMPLES.count_min, SAMPLES.count_max, SAMPLES.sensitivity_max = 3, 40, 90
  local low, top = editor.amount_range({ mode = 2 })
  local _, high = editor.amount_range({ mode = 3 })
  SAMPLES.count_min, SAMPLES.count_max, SAMPLES.sensitivity_max = count_min, count_max, sensitivity_max
  assert_equal(low, 3, "the count's lowest is SAMPLES.count_min")
  assert_equal(top, 40, "the count's top is SAMPLES.count_max, the bound samples.set checks")
  assert_equal(high, 90, "the sensitivity's top is SAMPLES.sensitivity_max")
  assert_equal(editor.EDITOR.count_min, nil, "no copy in the editor's tunables")
  assert_equal(editor.EDITOR.sensitivity_max, nil)
end)


-- A registered invariant's check, by its name (nil while it holds)
local function invariant(S, name)
  for _, record in ipairs(S.registry.invariants) do
    if record.name == name then return record.fn() end
  end
  error("no " .. name .. " invariant")
end

-- The value fn keeps as its upvalue `name` (the editor's private state)
local function upvalue(fn, name)
  for index = 1, math.huge do
    local found, value = debug.getupvalue(fn, index)
    if found == nil then error("no upvalue " .. name) end
    if found == name then return value end
  end
end

-- 3.9 (#902): the editor is open exactly while its owner is on the modal
-- stack (the top one, or beneath SEQ's step editor), open only on a slot
-- with settings, and a MIDI key is noted only while it is open
test("the slice editor invariant: open exactly while its owner is on the stack, on a slot with settings, a noted key only while open", function()
  local _, S, _, editor = loaded()
  local function broken() return invariant(S, "slice editor") or "" end
  assert_equal(invariant(S, "slice editor"), nil, "closed")
  editor.open(1)
  assert_equal(invariant(S, "slice editor"), nil, "open on top")
  S.lib.pages_seq.open_step_editor(1, 1, 1)
  assert_equal(invariant(S, "slice editor"), nil, "open beneath SEQ's step editor")
  S.lib.pages_seq.close_step_editor(1)
  h.allow_broken_invariants("the test breaks the slice editor invariant on purpose")
  S.lib.ui_modal.pop(editor.owner)
  assert_true(broken():find("open but the modal owner", 1, true), "open with its owner off the stack: " .. broken())
  S.lib.ui_modal.push(editor.owner)
  local settings = S.lib.samples.settings
  S.lib.samples.settings = function() return nil end
  assert_true(broken():find("no settings", 1, true), "open on a slot with no settings: " .. broken())
  S.lib.samples.settings = settings
  assert_equal(invariant(S, "slice editor"), nil, "its settings back")
  -- a key noted (the note hook's heard on the key row), then the editor
  -- marked closed and its owner popped, the key left noted
  pick_row(editor, "key")
  for _, hook in ipairs(S.registry.note_hooks) do
    if hook.name == "slice editor" then hook.heard(1, 60) end
  end
  assert_equal(invariant(S, "slice editor"), nil, "a key noted while open")
  local state = upvalue(editor.is_open, "editor")
  state.open = false
  S.lib.ui_modal.pop(editor.owner)
  assert_true(broken():find("noted", 1, true), "a key noted with the editor closed: " .. broken())
  state.open = true
  S.lib.ui_modal.push(editor.owner)
  editor.close()
  assert_equal(invariant(S, "slice editor"), nil, "the close forgets the key")
  S.lib.ui_modal.push(editor.owner)
  assert_true(broken():find("closed but its owner", 1, true), "closed with its owner on the stack: " .. broken())
  S.lib.ui_modal.pop(editor.owner)
  assert_equal(invariant(S, "slice editor"), nil, "closed and off the stack")
end)

end
