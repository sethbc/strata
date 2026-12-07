-- test/unit/pages_voice_test.lua
-- The VOICE page (lib/pages/voice.lua); its rings are in arc_pages_test.lua,
-- its rows and ring groups (voice_page_rows, voice_page_group) in
-- ui_cursors_test.lua
-- Run alone: lua test/run.lua pages_voice

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, local_value, finish_startup = h.load_strata, h.local_value, h.finish_startup
local show_page, hint_text, texts_on_row, text_span, tap = h.show_page, h.hint_text, h.texts_on_row, h.text_span, h.tap

-- The page's layout (lib/pages/voice.lua): the voice and section line at
-- y 16, field labels from x 3 (section labels at x 0), values right-aligned
-- at x 124, the ring group's marks 1 px wide at x 0
local SECTION_Y = 16
local FIELD_X = 3
local VALUE_RIGHT = 124
local MARK_X = 0

local function started_voice_page()
  local context = load_strata(); finish_startup(context)
  show_page("VOICE")
  return context, local_value("S")
end

-- The param id under the VOICE cursor
local function cursor_param(S)
  return voice_page_rows(S.selected_voice)[S.cursors.voice].param_id
end

-- Put the VOICE cursor on param_id (a row of the selected voice), as a
-- deliberate move, and redraw
local function put_cursor(S, param_id)
  local index = S.lib.pages_voice.row_of(param_id)
  assert_true(index, "no VOICE row " .. param_id)
  S.lib.pages_voice.place_cursor(index)
  redraw()
  return index
end

-- The drawn field label text and the value drawn on the same row
local function drawn_row(context, label)
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == FIELD_X and entry.text == label then
      local value
      for _, other in ipairs(texts_on_row(context, entry.y)) do
        if other.align == "right" and other.x == VALUE_RIGHT then value = other end
      end
      return entry, value
    end
  end
end

local function trimmed(text) return (text:gsub("%s+$", "")) end

-- The "<section> <k>/<n>" text VOICE shows for param_id, from the selected
-- voice's voice_page_rows (registered sections and rows included)
-- (3.8: the first rows, the type's, are section "voice" with no label row)
local function section_text(S, param_id)
  local sections, cursor_section, position = 0, nil, nil
  for index, row in ipairs(voice_page_rows(S.selected_voice)) do
    if row.selectable == false or index == 1 then sections = sections + 1 end
    if row.param_id == param_id then cursor_section, position = row.section, sections end
  end
  assert_true(cursor_section, "no VOICE row " .. param_id)
  return cursor_section .. " " .. position .. "/" .. sections
end

-- The selected voice's sections in order, each with its first and last
-- field's param id
local function voice_sections(S)
  local sections = {}
  for index, row in ipairs(voice_page_rows(S.selected_voice)) do
    if row.selectable == false then
      table.insert(sections, { name = row.section })
    else
      if index == 1 then table.insert(sections, { name = row.section }) end  -- the unlabeled "voice" section
      local section = sections[#sections]
      section.first = section.first or row.param_id
      section.last = row.param_id
    end
  end
  return sections
end

-- ALT+K2 acts on release (#557): a quick press randomizes the cursor's
-- section (or undoes), a press held past the hold time (0.5 s) resets the row
local HELD_SECONDS = 0.6
local function quick_alt_k2() key(1, 1); tap(2); key(1, 0) end
local function held_alt_k2(context)
  key(1, 1); key(2, 1); context.clock.run_for(HELD_SECONDS); key(2, 0); key(1, 0)
end

-- Every param's value, by id
local function all_param_values()
  local values = {}
  for _, param in ipairs(params.params) do
    if param.id and param.t ~= params.tSEPARATOR and param.t ~= params.tGROUP then values[param.id] = params:get(param.id) end
  end
  return values
end

-- The ranges VOICE's sections draw from (#557's plan), by param key; nil
-- for a synthesis param (its whole controlspec, as MAIN's randomize) and for
-- loop_length (0.05 to 1 - its new start, checked apart)
local function draw_ranges(S)
  local ranges = {
    buf_pos = { 0, 1 }, buf_rate = { 0.5, 2 }, buf_scan = { -0.5, 0.5 }, loop_start = { 0, 0.75 },
    history = { 0, S.lib.history.max_seconds() },                          -- the tier's history
    grain_size = { 0.05, 0.35 }, grain_density = { 2, 40 }, grain_pitch = { 0.5, 2.5 }, grain_spread = { 0, 0.6 },
    mod_speed = { 0.2, 10 }, pan = { -0.8, 0.8 },
    reverse = { 0, 50 }, pitch_jitter = { 0, 6 }, pan_jitter = { 0, 0.5 }, size_jitter = { 0, 0.5 },
    interval_prob = { 0, 100 },
    filter_freq = { 100, 8000 }, filter_res = { 0, 0.7 }, delay_send = { 0, 0.6 }, reverb_send = { 0, 0.6 },
  }
  for slot = 1, S.constants.NUM_MOD_SLOTS do
    ranges["mod_amp_amt_" .. slot] = { -0.5, 0.5 }
    ranges["mod_freq_amt_" .. slot] = { -0.5, 0.5 }
  end
  for n = 1, S.constants.NUM_BOOKMARKS do ranges["bookmark_" .. n] = { 0, 1 } end
  return ranges
end

-- Each section a press randomizes, on voice 1 (Resonator): the source, the
-- cursor's param and the keys drawn (every other param stays); undo_section
-- is the undo's section where it is not the rows' (a buffer voice's synth
-- section holds an undo of its own). Option keys may draw their old option;
-- every other drawn key changes
local function section_cases(S)
  local crossmod, bookmarks = { "mod_speed" }, {}
  for slot = 1, S.constants.NUM_MOD_SLOTS do
    crossmod[#crossmod + 1] = "mod_amp_amt_" .. slot
    crossmod[#crossmod + 1] = "mod_freq_amt_" .. slot
  end
  for n = 1, S.constants.NUM_BOOKMARKS do bookmarks[n] = "bookmark_" .. n end
  return {
    { section = "synth", source = "synth", cursor = "freq", drawn = { "freq", "rq", "noise", "mod1", "mod2" } },
    { section = "synth", undo_section = "synth (buffer)", source = "buffer", cursor = "buf_scan",
      drawn = { "buf_pos", "buf_rate", "buf_scan", "loop_start", "loop_length" } },
    { section = "input", source = "input", cursor = "history", drawn = { "history" } },
    { section = "grain", source = "synth", cursor = "grain_mode",
      drawn = { "grain_size", "grain_density", "grain_pitch", "grain_spread" } },
    { section = "crossmod", source = "synth", cursor = "mod_source_2", drawn = crossmod },
    { section = "mix", source = "synth", cursor = "amp", drawn = { "pan" } },
    { section = "variation", source = "synth", cursor = "intervals",
      drawn = { "reverse", "pitch_jitter", "pan_jitter", "size_jitter", "interval_prob" } },
    { section = "filter & sends", source = "synth", cursor = "filter_mix",
      drawn = { "filter_type", "filter_freq", "filter_res", "delay_send", "reverb_send" } },
    { section = "bookmarks", source = "buffer", cursor = "bookmark_3", drawn = bookmarks },
  }
end

-- The cases, from a loaded script's constants
local function loaded_section_cases()
  load_strata()
  return section_cases(local_value("S"))
end

local function case_source(S, source)
  if source == "buffer" then return S.constants.SOURCE_SYNTH + 1 end
  if source == "input" then return S.constants.SOURCE_INPUT end
  return S.constants.SOURCE_SYNTH
end

-- Register a record with one binary row, "v<i>_probe_switch", in the mix
-- section (run before init)
local function register_binary_row(S)
  local record = { name = "probe", count = 1, grain_keys = {}, scene_defaults = { probe_switch = 0 },
    discrete = { probe_switch = { 0, 1 } }, voice_rows = { section = "mix", rows = { "probe_switch" } }, fader = false }
  function record.add(voice_idx)
    S.lib.params_setup.add_voice_param(voice_idx, record, "probe_switch",
      { type = "binary", name = "probe switch", behavior = "toggle", default = 0 })
  end
  S.register_voice_params(record)
end

test("VOICE draws the section and its position at the top right", function()
  local context, S = started_voice_page()
  put_cursor(S, "v1_grain_density")
  local found
  local expected = section_text(S, "v1_grain_density")
  for _, entry in ipairs(texts_on_row(context, SECTION_Y)) do
    if entry.text == expected then found = entry end
  end
  assert_true(found, "VOICE shows " .. expected)
  assert_true(expected:find("^grain 3/"), "a synth voice's grain section is the third (after voice and synth)")
  assert_equal(found.align, "right", "right-aligned")
  assert_equal(found.x, VALUE_RIGHT, "at the values' right edge")
  local voice_text = texts_on_row(context, SECTION_Y)[1]
  assert_equal(voice_text.x, 0, "the selected voice at the left")
  assert_equal(voice_text.text, "1+ reso", "number, running mark and short name")
  -- an input voice has no synth section
  params:set("v1_source", S.constants.SOURCE_INPUT)
  redraw()
  for _, section in ipairs(voice_sections(S)) do
    assert_true(section.name ~= "synth", "an input voice has no synth section")
  end
  expected = section_text(S, "v1_grain_density")
  assert_true(h.screen_shows(context, expected), "VOICE shows " .. expected)
  -- crossmod and mix, and a locked, stopped voice
  put_cursor(S, "v1_mod_speed")
  assert_true(h.screen_shows(context, section_text(S, "v1_mod_speed")), "crossmod")
  put_cursor(S, "v1_amp")
  assert_true(h.screen_shows(context, section_text(S, "v1_amp")), "mix")
  toggle_lock(1); toggle_voice(1); redraw()
  assert_equal(texts_on_row(context, SECTION_Y)[1].text, "1- reso [L]", "stopped and locked")
end)

test("VOICE's section position counts come from voice_page_rows", function()
  -- a registered row in grain and a registered section: the counts follow
  local context = load_strata({ before_init = function()
    local S = local_value("S")
    local record = { name = "probe", count = 1, scene_defaults = { probe = 0 },
      voice_rows = { section = "grain", rows = { "probe" } }, fader = false }
    function record.add(voice_idx)
      S.lib.params_setup.add_voice_param(voice_idx, record, "probe",
        { type = "control", name = "probe", controlspec = controlspec.new(0, 1, "lin", 0.01, 0) })
    end
    S.register_voice_params(record)
    local section = { name = "probe sect", count = 1, scene_defaults = { probe_level = 0 },
      voice_rows = { section = "probe sect", rows = { "probe_level" } }, fader = false }
    function section.add(voice_idx)
      S.lib.params_setup.add_voice_param(voice_idx, section, "probe_level",
        { type = "control", name = "probe level", controlspec = controlspec.new(0, 1, "lin", 0.01, 0) })
    end
    S.register_voice_params(section)
  end })
  finish_startup(context)
  show_page("VOICE")
  local S = local_value("S")
  local synth_sections = #voice_sections(S)
  assert_equal(voice_sections(S)[synth_sections].name, "probe sect", "the registered section, after mix")
  put_cursor(S, "v1_grain_density")
  local expected = section_text(S, "v1_grain_density")
  assert_equal(expected, "grain 3/" .. synth_sections, "from the rows")
  assert_true(h.screen_shows(context, expected), "VOICE shows " .. expected)
  put_cursor(S, "v1_probe")
  assert_true(h.screen_shows(context, section_text(S, "v1_probe")), "the registered row's section")
  put_cursor(S, "v1_probe_level")
  assert_true(h.screen_shows(context, "probe sect " .. synth_sections .. "/" .. synth_sections), "the registered section")
  params:set("v1_source", S.constants.SOURCE_INPUT)
  put_cursor(S, "v1_grain_density")
  expected = section_text(S, "v1_grain_density")
  local grain_position
  for position, section in ipairs(voice_sections(S)) do
    assert_true(section.name ~= "synth", "an input voice has no synth section")
    if section.name == "grain" then grain_position = position end
  end
  assert_equal(expected, "grain " .. grain_position .. "/" .. #voice_sections(S), "an input voice's grain")
  assert_true(h.screen_shows(context, expected), "VOICE shows " .. expected)
end)

-- A MIDI-mapped param (norns.pmap.data, as lua/core/pmap.lua's pmap.new makes
-- it, with echo on) edited from the norns echoes its new value to the
-- controller, as ParamSet:delta does (#519): Binary:set sends nothing itself
test("E3 on a binary VOICE row echoes its value to a MIDI-mapped controller", function()
  local context = load_strata({ before_init = function() register_binary_row(local_value("S")) end })
  finish_startup(context)
  local controller = context.midi.plug(1)
  norns.pmap.data["v1_probe_switch"] = { dev = 1, ch = 2, cc = 21, in_lo = 0, in_hi = 127,
    out_lo = 0, out_hi = 1, echo = true, value = 0 }
  show_page("VOICE")
  local S = local_value("S")
  put_cursor(S, "v1_probe_switch")
  enc(3, 1)
  assert_equal(#controller.sent, 1, "one message to the controller")
  assert_equal(controller.sent[1][2], 21, "on its cc")
  assert_equal(controller.sent[1][3], 127, "the on value, scaled to the map's range")
  assert_equal(norns.pmap.data["v1_probe_switch"].value, 127, "the map keeps the value, as norns' does")
  enc(3, -1)
  assert_equal(controller.sent[2][3], 0, "off")
end)

test("E3 on a binary VOICE row sets it on and off", function()
  local context = load_strata({ before_init = function() register_binary_row(local_value("S")) end })
  finish_startup(context)
  show_page("VOICE")
  local S = local_value("S")
  put_cursor(S, "v1_probe_switch")
  assert_equal(voice_page_rows(1)[S.cursors.voice].kind, "binary", "a binary row")
  assert_equal(params:get("v1_probe_switch"), 0)
  local _, value = drawn_row(context, "probe switch")
  assert_equal(value.text, "off", "shown as off")
  enc(3, 1); assert_equal(params:get("v1_probe_switch"), 1, "+ turns it on")
  enc(3, 3); assert_equal(params:get("v1_probe_switch"), 1, "more + keeps it on")
  redraw()
  _, value = drawn_row(context, "probe switch")
  assert_equal(value.text, "on", "shown as on")
  enc(3, -1); assert_equal(params:get("v1_probe_switch"), 0, "- turns it off")
  enc(3, -2); assert_equal(params:get("v1_probe_switch"), 0, "more - keeps it off")
  key(1, 1); enc(3, 1); key(1, 0)
  assert_equal(params:get("v1_probe_switch"), 1, "ALT+E3 too")
  held_alt_k2(context)
  assert_equal(params:get("v1_probe_switch"), 0, "ALT+K2 held resets it to its default")
  redraw()
  h.assert_screen_layout(context, "VOICE on a binary row")
end)

test("E2 moves through fields and on into the next section", function()
  local context, S = started_voice_page()
  assert_equal(cursor_param(S), "v1_type", "the cursor starts on the first field, the type's (3.8)")
  enc(2, 2)  -- past the preset row (3b)
  assert_equal(cursor_param(S), "v1_freq", "the synth section's first after it (the label takes no stop)")
  enc(2, 1)
  assert_equal(cursor_param(S), "v1_rq")
  enc(2, 4)
  assert_equal(cursor_param(S), "v1_grain_size", "past the synth section's end into grain (the label takes no stop)")
  enc(2, -1)
  assert_equal(cursor_param(S), "v1_mod2", "and back")
  enc(2, -50)
  assert_equal(cursor_param(S), "v1_type", "stops at the first field")
  enc(2, 100)
  local sections = voice_sections(S)
  assert_equal(cursor_param(S), sections[#sections].last, "stops at the last field")
  -- E3 edits the field under the cursor, ALT+E3 a tenth as far
  put_cursor(S, "v1_amp")
  local amp = params:get("v1_amp")
  enc(3, 1)
  local step = params:get("v1_amp") - amp
  assert_true(step > 0, "E3 raises the field")
  key(1, 1)
  local before = params:get("v1_amp")
  enc(3, 10)
  key(1, 0)
  assert_near(params:get("v1_amp") - before, step, 1e-6, "ALT+E3 ten detents move as far as one")
  assert_equal(cursor_param(S), "v1_amp", "E3 leaves the cursor")
  redraw()
  local label = drawn_row(context, "amp")
  assert_equal(label.level, 15, "the cursor row is bright")
  local other = drawn_row(context, "pan")
  assert_equal(other.level, 4, "the other rows dim")
end)

test("K2 and K3 jump to the previous and next section's first field", function()
  local _, S = started_voice_page()
  enc(2, 3)  -- past the preset row (3b)
  assert_equal(cursor_param(S), "v1_rq")
  tap(3); assert_equal(cursor_param(S), "v1_grain_size", "K3: grain")
  tap(3); assert_equal(cursor_param(S), "v1_mod_speed", "K3: crossmod")
  tap(3); assert_equal(cursor_param(S), "v1_source", "K3: mix")
  -- on through any later sections to the last, where K3 stays
  local sections = voice_sections(S)
  for _ = 1, #sections do tap(3) end
  assert_equal(cursor_param(S), sections[#sections].first, "K3 in the last section stays")
  put_cursor(S, "v1_source")
  enc(2, 1)
  assert_equal(cursor_param(S), "v1_amp")
  tap(2); assert_equal(cursor_param(S), "v1_mod_speed", "K2: crossmod")
  enc(2, 3)
  tap(2); assert_equal(cursor_param(S), "v1_grain_size", "K2 from inside crossmod: grain")
  tap(2); assert_equal(cursor_param(S), "v1_freq", "K2: synth")
  enc(2, 2)
  tap(2); assert_equal(cursor_param(S), "v1_type", "K2 from inside synth: the voice section's type row (3.8)")
  tap(2); assert_equal(cursor_param(S), "v1_type", "K2 in the first section: its first field")
  -- an input voice: no synth section, so K2 stops at its first section
  -- (grain, or a registered section before it)
  params:set("v1_source", S.constants.SOURCE_INPUT)
  put_cursor(S, "v1_grain_size")
  tap(3); assert_equal(cursor_param(S), "v1_mod_speed", "input: K3 from grain to crossmod")
  sections = voice_sections(S)
  for _ = 1, #sections do tap(2) end
  assert_equal(cursor_param(S), sections[1].first, "input: K2 stops at the first section")
  assert_true(sections[1].name ~= "synth", "which is not synth")
end)

test("values use the param's own string with its unit, cut to fit", function()
  local context, S = started_voice_page()
  put_cursor(S, "v1_grain_size")
  local label, value = drawn_row(context, "grain size")
  assert_true(label and value, "the grain size row and its value")
  assert_equal(value.text, trimmed(params:string("v1_grain_size")), "the param's own string")
  put_cursor(S, "v1_freq")
  label, value = drawn_row(context, "freq")
  assert_equal(value.text, trimmed(params:string("v1_freq")), "freq's own string")
  assert_true(value.text:match(" Hz$"), "with its unit")
  -- mod sources show the voice's number and short name
  params:set("v1_mod_source_3", 3)
  put_cursor(S, "v1_mod_source_3")
  label, value = drawn_row(context, "mod source 3")
  assert_equal(value.text, "3 fold", "voice 3 by name")
  params:set("v1_mod_source_3", 0)
  redraw()
  label, value = drawn_row(context, "mod source 3")
  assert_equal(value.text, "none")
  -- a value too long for the space beside its label is cut, never overlaps
  local spread = params:lookup_param("v1_grain_spread")
  spread.formatter = function() return "a value far too long for this row of the screen" end
  put_cursor(S, "v1_grain_spread")
  label, value = drawn_row(context, "position spread")
  assert_true(#value.text > 0 and #value.text < #"a value far too long for this row of the screen", "cut")
  assert_equal(value.text, ("a value far too long for this row of the screen"):sub(1, #value.text), "from the end")
  local _, label_right = text_span(label)
  local value_left = text_span(value)
  assert_true(value_left >= label_right + 4, "at least 4 px after the label")
  spread.formatter = nil
end)

test("a buffer voice shows scan mode and follow, and its scan as a speed", function()
  local context, S = started_voice_page()
  S.buffers[1].seconds = 8
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  params:set("v1_buf_scan", 1)
  put_cursor(S, "v1_buf_scan")
  local label, value = drawn_row(context, "buffer scan")
  assert_true(label and value, "the scan row and its value")
  assert_equal(value.text, "1.00x", "a speed, where 1 is the audio's own rate")
  params:set("v1_buf_scan", -0.5)
  redraw()
  label, value = drawn_row(context, "buffer scan")
  assert_equal(value.text, "-0.50x", "backward")
  params:set("v1_scan_mode", 3)
  put_cursor(S, "v1_scan_mode")
  label, value = drawn_row(context, "scan mode")
  assert_true(value, "the scan mode row")
  assert_equal(value.text, "one shot")
  params:set("v1_follow", 2)
  put_cursor(S, "v1_follow")
  label, value = drawn_row(context, "follow")
  assert_true(value, "the follow row")
  assert_equal(value.text, "stretch")
  h.assert_screen_layout(context, "VOICE on a buffer voice's follow row")
  params:set("v1_source", S.constants.SOURCE_SYNTH)
  assert_equal(S.lib.pages_voice.row_of("v1_follow"), nil, "a synth voice has no follow row")
end)

-- #1901: voice 1 reads slot 1, 2 s of audio with its peaks read, cut into
-- four equal slices played one at a time, its file at 120 BPM against the
-- clock's 90, and set up as sliced Stretch prepares it (slices_test's
-- stretch_ready); VOICE's cursor on its follow row, an LFO step later
local function sliced_stretch_voice()
  local context, S = started_voice_page()
  load_buffer(1, context.audio_dir .. "loop.wav")
  local function report(seconds)
    context.polls.fire("bufferState", context.polls.buffer_state_value(1, S.buffers[1].loads_sent, seconds))
  end
  if S.buffers[1].awaiting_zero then report(0) end
  report(2)
  local folder = S.lib.scenes.scene_data_dir
  util.make_dir(folder)
  h.write_text(folder .. "buf1.peaks", "strata-peaks 1\nslot 1\nframes 96000\nrate 48000\ngeneration 1\npeaks "
    .. string.rep("0.500 ", S.constants.WAVEFORM_POINTS) .. "\n")
  context.clock.run_for(0.2)
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  assert_true(S.lib.samples.set(1, "mode", 2)); assert_true(S.lib.samples.set(1, "count", 4))
  S.lib.slices.make(1)
  params:set("v1_slices", 2)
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
  context.clock.advance_until(S.lfo_clock)
  put_cursor(S, "v1_follow")
  return context, S
end

-- The follow row's value after change() and an LFO step, and whether
-- either asked for a redraw
local function follow_after_step(context, S, change)
  local pages = S.constants.UI_PAGES
  pages.screen_dirty = false
  if change then change(S) end
  context.clock.advance_until(S.lfo_clock)
  local asked = pages.screen_dirty
  context.screen.clear(); redraw()
  local _, value = drawn_row(context, "follow")
  return value and value.text, asked
end

test("VOICE's follow row marks a sliced Stretch voice that is not prepared, with its cause (#1901)", function()
  local refusals = {
    {"tempo", function(S) S.lib.samples.set(1, "tempo", nil) end},
    {"scan", function() params:set("v1_scan_mode", 1) end},
    {"frozen", function(S) S.lib.freeze.toggle(1) end},
    {"held", function(S) S.lib.positions.hold_scan(1, true, "grid:1") end},
    {"grain", function() params:set("v1_buf_pos", 0.25) end},
    {"window", function() params:set("v1_grain_shape", 0) end},
    {"mod", function() params:set("v1_mod_source_1", 3); params:set("v1_mod_freq_amt_1", 0.5) end},
    {"density", function() params:set("v1_grain_density", 5); params:set("master_density", 0.1) end},
    {"rate", function() params:set("v1_buf_rate", 2) end},
    {"peaks", function(S) S.buffers[1].peaks_unavailable = true; S.lib.waveforms.changed(1) end},
  }
  for _, refusal in ipairs(refusals) do
    local context, S = sliced_stretch_voice()
    local _, value = drawn_row(context, "follow")
    assert_equal(value and value.text, "stretch", refusal[1] .. ": a prepared voice's row reads as before")
    assert_equal(S.lib.slices.stretch_state(1), "prepared", refusal[1] .. ": prepared")
    local text, asked = follow_after_step(context, S, refusal[2])
    assert_equal(text, "stretch [" .. refusal[1] .. "]", refusal[1] .. ": the mark")
    assert_true(asked, refusal[1] .. ": the refusal asks for a redraw")
    local state, cause = S.lib.slices.stretch_state(1)
    assert_equal(state, "refused", refusal[1])
    assert_equal(cause, refusal[1], "the cause")
    h.assert_screen_layout(context, "VOICE's follow row refused by " .. refusal[1])
  end
  -- the layout state of the longest cause draws it whole
  local context, S = started_voice_page()
  local name = string.format("v%d sliced stretch refused", S.constants.NUM_VOICES)
  for _, state in ipairs(S.registry.pages[S.constants.UI_PAGES.index.VOICE].layout_states) do
    if state.name == name then state.setup(context) end
  end
  redraw()
  local longest = ""
  for _, cause in ipairs(S.lib.slices.STRETCH.causes) do
    if h.stubs.ink_width(cause) > h.stubs.ink_width(longest) then longest = cause end
  end
  assert_equal(select(2, S.lib.slices.stretch_state(S.constants.NUM_VOICES)), longest, name .. ": the widest cause")
  assert_equal(select(2, drawn_row(context, "follow")).text, "stretch [" .. longest .. "]", name .. ": drawn whole")
  h.assert_screen_layout(context, name)
  -- a change of the state asks for a redraw where it is found, and only a
  -- change: a second look at the same refusal asks for none
  context, S = sliced_stretch_voice()
  S.lib.positions.hold_scan(1, true, "grid:1")
  local real, asked = request_redraw, 0
  request_redraw = function() asked = asked + 1; real() end
  S.lib.slices.prepare_stretch(1)
  local first = asked
  S.lib.slices.prepare_stretch(1)
  request_redraw = real
  assert_equal(first, 1, "the refusal found asks for a redraw")
  assert_equal(asked, 1, "the same refusal again asks for none")
  -- without slices, or with follow off, nothing is marked
  context, S = sliced_stretch_voice()
  params:set("v1_buf_pos", 0.25)
  params:set("v1_slices", 1)
  assert_equal(follow_after_step(context, S), "stretch", "no slices: no mark")
  assert_equal(S.lib.slices.stretch_state(1), nil, "no slices: no state")
  params:set("v1_follow", 1)
  context.clock.advance_until(S.lfo_clock)
  assert_equal(S.lib.slices.stretch_state(1), nil, "follow off: no state")
end)

test("ALT+K2 on a mapped binary VOICE row sends one CC with its default (#519)", function()
  local context = load_strata({ before_init = function() register_binary_row(local_value("S")) end })
  finish_startup(context)
  local controller = context.midi.plug(1)
  show_page("VOICE")
  local S = local_value("S")
  put_cursor(S, "v1_probe_switch")
  enc(3, 1)
  norns.pmap.data["v1_probe_switch"] = { dev = 1, ch = 1, cc = 22, in_lo = 0, in_hi = 127,
    out_lo = 0, out_hi = 1, echo = true, value = 127 }
  held_alt_k2(context)
  assert_equal(params:get("v1_probe_switch"), 0, "reset to its default")
  assert_equal(#controller.sent, 1, "one message to the controller")
  assert_equal(controller.sent[1][3], 0, "the default's value")
end)

test("ALT+K2 held resets the field to its default; ALT+K3 locks", function()
  local context, S = started_voice_page()
  put_cursor(S, "v1_grain_spread")
  params:set("v1_grain_spread", 0.9)
  key(1, 1)
  key(2, 1); context.clock.run_for(HELD_SECONDS)
  assert_near(params:get("v1_grain_spread"), 0.9, 1e-9, "nothing happens while K2 is down")
  key(2, 0)
  assert_near(params:get("v1_grain_spread"), param_default("v1_grain_spread"), 1e-9, "ALT+K2 held resets the field")
  assert_true(math.abs(params:get("v1_grain_spread") - 0.9) > 0.01, "away from 0.9")
  assert_equal(local_value("undo"), nil, "a reset holds no undo")
  -- an option row too
  put_cursor(S, "v1_grain_cloud")
  params:set("v1_grain_cloud", 2)
  key(2, 1); context.clock.run_for(HELD_SECONDS); key(2, 0)
  assert_equal(params:get("v1_grain_cloud"), param_default("v1_grain_cloud"), "an option row resets")
  -- a locked voice's row resets too (a locked voice can still be edited)
  toggle_lock(1)
  params:set("v1_grain_cloud", 2)
  key(2, 1); context.clock.run_for(HELD_SECONDS); key(2, 0)
  assert_equal(params:get("v1_grain_cloud"), param_default("v1_grain_cloud"), "a locked voice's row resets")
  toggle_lock(1)
  assert_true(not S.locked[1], "voice 1 starts unlocked")
  tap(3)
  assert_true(S.locked[1], "ALT+K3 locks the selected voice")
  tap(3)
  assert_true(not S.locked[1], "and unlocks it")
  key(1, 0)
  -- the plain keys never reset or lock
  params:set("v1_grain_cloud", 2)
  tap(2); tap(3)
  assert_equal(params:get("v1_grain_cloud"), 2, "K2 does not reset")
  assert_true(not S.locked[1], "K3 does not lock")
end)

test("the VOICE cursor clamps when the synth section disappears", function()
  local context, S = started_voice_page()
  put_cursor(S, "v1_rq")
  params:set("v1_source", S.constants.SOURCE_INPUT)
  redraw()
  local rows = voice_page_rows(1)
  assert_true(S.cursors.voice <= #rows and rows[S.cursors.voice].selectable, "the cursor is on a selectable row")
  local _, group_rows = voice_page_group(rows, S.cursors.voice)
  local holds_cursor = false
  for _, index in ipairs(group_rows) do holds_cursor = holds_cursor or index == S.cursors.voice end
  assert_true(holds_cursor, "the ring group follows the cursor")
  h.assert_screen_layout(context, "VOICE after the synth section went")
end)

test("a source or voice change keeps the cursor on its param when it still exists", function()
  local context, S = started_voice_page()
  put_cursor(S, "v1_grain_pitch")
  params:set("v1_source", S.constants.SOURCE_INPUT)
  redraw()
  assert_equal(cursor_param(S), "v1_grain_pitch", "the rows shrank above the cursor; it keeps grain pitch")
  params:set("v1_source", 2)  -- buf 1
  redraw()
  assert_equal(cursor_param(S), "v1_grain_pitch", "the rows grew; it keeps grain pitch")
  -- E2 right after a switch, before any redraw, moves from the param
  params:set("v1_source", S.constants.SOURCE_INPUT)
  enc(2, 1)
  assert_equal(cursor_param(S), "v1_grain_spread", "E2 moves on from grain pitch")
  -- the switch while another page shows (its redraw clamps the cursor first)
  show_page("MAIN")
  params:set("v1_source", S.constants.SOURCE_SYNTH)
  redraw()
  show_page("VOICE")
  assert_equal(cursor_param(S), "v1_grain_spread", "found again after MAIN's redraw clamped it")
  -- another selected voice: the same param of that voice
  S.selected_voice = 2
  redraw()
  assert_equal(cursor_param(S), "v2_grain_spread", "voice 2's grain spread")
  -- a param the new rows lack: clamped from where the cursor was
  put_cursor(S, "v2_index")
  S.selected_voice = 1
  redraw()
  local rows = voice_page_rows(1)
  assert_true(rows[S.cursors.voice].selectable, "a selectable row")
  assert_equal(rows[S.cursors.voice].section, "synth", "in voice 1's synth section")
end)

test("a change and back (A -> B -> A) returns the cursor to its param", function()
  local context, S = started_voice_page()
  -- source: synth -> input -> synth while MAIN shows (its redraws clamp)
  put_cursor(S, "v1_pan")
  show_page("MAIN")
  params:set("v1_source", S.constants.SOURCE_INPUT)
  redraw()
  params:set("v1_source", S.constants.SOURCE_SYNTH)
  redraw()
  show_page("VOICE")
  assert_equal(cursor_param(S), "v1_pan", "pan again after input and back")
  -- voice: 1 -> 4 (Sub, no pan) -> 1, as scrolling voices on MAIN does
  show_page("MAIN")
  for _ = 1, 3 do enc(2, 1); redraw() end
  assert_equal(S.selected_voice, 4, "MAIN's E2 selects voice 4")
  for _ = 1, 3 do enc(2, -1); redraw() end
  assert_equal(S.selected_voice, 1)
  show_page("VOICE")
  assert_equal(cursor_param(S), "v1_pan", "pan again after voice 4 and back")
  -- the param missing in between: on voice 4 the cursor is clamped, then
  -- back on voice 1 it is on pan again
  S.selected_voice = 4
  redraw()
  assert_true(voice_page_rows(4)[S.cursors.voice].selectable, "a selectable row on Sub")
  S.selected_voice = 1
  redraw()
  assert_equal(cursor_param(S), "v1_pan", "pan again")
  -- a deliberate move on voice 4 anchors there instead
  S.selected_voice = 4
  put_cursor(S, "v4_amp")
  S.selected_voice = 1
  redraw()
  assert_equal(cursor_param(S), "v1_amp", "the newer anchor wins")
end)

test("sync_cursor is idempotent and never moves the anchor", function()
  local context, S = started_voice_page()
  local voice_page = S.lib.pages_voice
  put_cursor(S, "v1_grain_pitch")
  local rows, cursor = voice_page.sync_cursor()
  assert_equal(rows[cursor].param_id, "v1_grain_pitch")
  for _ = 1, 3 do
    local again_rows, again = voice_page.sync_cursor()
    assert_equal(again, cursor, "the same cursor every call")
    assert_equal(#again_rows, #rows)
  end
  -- a bare write to S.cursors.voice is not a deliberate move
  S.cursors.voice = 2
  assert_equal(select(2, voice_page.sync_cursor()), cursor, "taken back to the anchored param")
  -- with the param gone, repeated calls agree too
  params:set("v1_source", S.constants.SOURCE_INPUT)
  local first = select(2, voice_page.sync_cursor())
  S.lib.ui_cursors.clamp_all()
  assert_equal(select(2, voice_page.sync_cursor()), first, "unchanged by clamp_all in between")
  assert_equal(cursor_param(S), "v1_grain_pitch")
end)

test("with an arc connected the screen marks the ring group", function()
  local context, S = started_voice_page()
  -- the marks drawn, as the labels of the rows they sit beside
  local function marked_labels()
    local labels = {}
    for _, rect in ipairs(context.screen.rects) do
      if rect.x == MARK_X and rect.w == 1 and rect.y > 9 then
        for _, entry in ipairs(context.screen.texts) do
          if entry.x == FIELD_X and entry.y >= rect.y and entry.y < rect.y + rect.h then
            table.insert(labels, entry.text)
          end
        end
      end
    end
    table.sort(labels)
    return table.concat(labels, ",")
  end
  put_cursor(S, "v1_grain_pitch")  -- 3.8: the type row moves the groups by one; pitch starts one
  assert_equal(marked_labels(), "", "no marks without an arc")
  context.arc.plug(1)
  assert_true(S.arc_connected, "the arc is connected")
  redraw()
  local rows = voice_page_rows(1)
  local _, group_rows = voice_page_group(rows, S.cursors.voice)
  -- the group's rows that are in view (the view keeps one row above the cursor)
  local expected = {}
  for _, index in ipairs(group_rows) do
    if drawn_row(context, rows[index].label) then table.insert(expected, rows[index].label) end
  end
  table.sort(expected)
  assert_true(#expected >= 3, "most of the group shows")
  assert_equal(marked_labels(), table.concat(expected, ","), "a mark beside exactly the group's rows")
  context.arc.unplug(1)
  redraw()
  assert_equal(marked_labels(), "", "none once the arc is gone")
end)

test("VOICE hints", function()
  local context, S = started_voice_page()
  assert_equal(hint_text(context), "K2:prev K3:next")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K3:lock", "ALT on the type row: no quick K2 (#823)")
  key(1, 0)
  put_cursor(S, "v1_freq")  -- a synth row: its section draws
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "ALT: a quick ALT+K2 randomizes")
  toggle_lock(1); redraw()
  assert_equal(hint_text(context), "K2:locked K3:unlock", "ALT on a locked voice")
  key(1, 0)
end)

-- #557: ALT+K2 on VOICE acts on release. A quick press randomizes the
-- section under the cursor (again within 5 s to undo); held past 0.5 s it
-- resets the row; the hint says which, changing at the hold time
test("VOICE's ALT+K2 hint: rand, undo, and reset while held (#557)", function()
  local context, S = started_voice_page()
  put_cursor(S, "v1_grain_size")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "a quick press randomizes")
  key(2, 1); redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "while K2 is down: still the quick press's")
  context.clock.run_for(HELD_SECONDS)
  assert_equal(hint_text(context), "K2:reset K3:lock", "held past the hold time: letting go resets (drawn by the frame clock)")
  key(2, 0); redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "released: the quick hint is back")
  tap(2); redraw()
  assert_equal(hint_text(context), "K2:undo K3:lock", "after a randomize: undo")
  put_cursor(S, "v1_mod_speed")
  assert_equal(hint_text(context), "K2:rand K3:lock", "another section: rand")
  put_cursor(S, "v1_grain_pitch")
  assert_equal(hint_text(context), "K2:undo K3:lock", "the same section: undo")
  toggle_lock(1); redraw()
  assert_equal(hint_text(context), "K2:undo K3:unlock", "a locked voice's undo still runs")
  tap(2); redraw()
  assert_equal(hint_text(context), "K2:locked K3:unlock", "undone: the locked voice offers nothing")
  key(1, 0)
end)

-- K1 let go before K2: the release still randomizes or resets, so the hint
-- row keeps K2's release hint, alone, until K2 comes up
test("K2's release hint stays after K1 comes up first (#557)", function()
  local context, S = started_voice_page()
  put_cursor(S, "v1_grain_size")
  context.screen.clear(); redraw()
  local plain = hint_text(context)
  key(1, 1); key(2, 1); key(1, 0)
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:rand", "K1 up, K2 down: the quick release's hint")
  context.clock.run_for(HELD_SECONDS); context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:reset", "held past the hold time: letting go resets")
  key(2, 0); context.screen.clear(); redraw()
  assert_equal(hint_text(context), plain, "K2 up: the plain hints")
end)

test("ALT+K2 on VOICE randomizes only the cursor's section (#557)", function()
  for _, case in ipairs(loaded_section_cases()) do
    local what = case.section .. " (" .. case.source .. ")"
    local context, S = started_voice_page()
    local ranges = draw_ranges(S)
    params:set("v1_source", case_source(S, case.source))
    if case.section == "synth" and case.source == "buffer" then
      params:set("v1_loop_start", 0.9)                                    -- a loop length of 0.1 at most
    end
    put_cursor(S, "v1_" .. case.cursor)
    assert_equal(voice_page_rows(1)[S.cursors.voice].section, case.section, what .. ": the cursor's section")
    local drawn = {}
    for _, key_name in ipairs(case.drawn) do drawn["v1_" .. key_name] = key_name end
    local before = all_param_values()
    math.randomseed(57)
    key(1, 1); key(2, 1)
    for id, value in pairs(all_param_values()) do assert_equal(value, before[id], what .. ": the press leaves " .. id) end
    key(2, 0); key(1, 0)
    for id, value in pairs(all_param_values()) do
      local key_name = drawn[id]
      if not key_name then
        assert_equal(value, before[id], what .. ": " .. id .. " is left alone")
      else
        if params:lookup_param(id).t ~= params.tOPTION then
          assert_true(value ~= before[id], what .. ": " .. id .. " is drawn")
        end
        local range = ranges[key_name]
        if range then
          assert_true(value >= range[1] - 1e-9 and value <= range[2] + 1e-9,
            what .. ": " .. id .. " " .. value .. " within " .. range[1] .. "-" .. range[2])
        end
      end
    end
    if case.source == "buffer" and case.section == "synth" then
      local start, length = params:get("v1_loop_start"), params:get("v1_loop_length")
      assert_true(length >= 0.05 - 1e-9 and length <= 1 - start + 1e-9,
        what .. ": the loop length " .. length .. " fits its new start " .. start)
    end
    assert_true(S.lib.mutation.undo_for(S.constants.UI_PAGES.index.VOICE, case.undo_section or case.section, 1),
      what .. ": the undo is VOICE's, this section's and voice 1's")
    -- a quick press again undoes it all
    quick_alt_k2()
    for id, value in pairs(all_param_values()) do
      assert_equal(value, before[id], what .. ": undone, " .. id .. " is back")
    end
  end
end)

test("VOICE's sections draw from their ranges (#557)", function()
  for _, case in ipairs(loaded_section_cases()) do
    local what = case.section .. " (" .. case.source .. ")"
    local context, S = started_voice_page()
    local ranges = draw_ranges(S)
    params:set("v1_source", case_source(S, case.source))
    put_cursor(S, "v1_" .. case.cursor)
    local spec = S.registry.pages[S.constants.UI_PAGES.index.VOICE].randomize_section()
    assert_equal(spec.page, S.constants.UI_PAGES.index.VOICE, what .. ": the spec's page")
    assert_equal(spec.section, case.undo_section or case.section, what .. ": the spec's section")
    assert_equal(spec.voice, 1, what .. ": the spec's voice")
    local ids = {}
    for _, entry in ipairs(spec.draws) do ids[#ids + 1] = entry.id end
    local expected = {}
    for _, key_name in ipairs(case.drawn) do expected[#expected + 1] = "v1_" .. key_name end
    assert_equal(table.concat(ids, ","), table.concat(expected, ","), what .. ": the drawn ids, in row order")
    math.randomseed(7)
    for _, entry in ipairs(spec.draws) do
      local key_name = entry.id:match("^v1_(.+)$")
      local range = ranges[key_name]
      local param = params:lookup_param(entry.id)
      local low, high, below_middle, draws = math.huge, -math.huge, 0, 400
      local seen = {}
      for _ = 1, draws do
        local value = entry.draw()
        low, high = math.min(low, value), math.max(high, value)
        seen[value] = true
        if range and value < (range[1] + range[2]) / 2 then below_middle = below_middle + 1 end
      end
      if param.t == params.tOPTION then
        for option = 1, param.count do assert_true(seen[option], what .. ": " .. entry.id .. " draws option " .. option) end
        for value in pairs(seen) do
          assert_true(value % 1 == 0 and value >= 1 and value <= param.count, what .. ": " .. entry.id .. " an option index")
        end
      elseif range then
        local span = range[2] - range[1]
        assert_true(low >= range[1] - 1e-9 and high <= range[2] + 1e-9,
          what .. ": " .. entry.id .. " draws " .. low .. "-" .. high .. " within " .. range[1] .. "-" .. range[2])
        -- (each bookmark draws above the one before it: positions_test.lua
        -- checks how the four spread)
        local independent = not key_name:find("^bookmark_")
        assert_true(not independent or (low < range[1] + span * 0.05 and high > range[2] - span * 0.05),
          what .. ": " .. entry.id .. " spans its range (" .. low .. "-" .. high .. ")")
        local octaves = key_name == "mod_speed" or key_name == "buf_rate" or key_name == "filter_freq"
        if independent and not octaves then  -- (octaves: below, and voice_mix_test.lua for the cutoff)
          assert_true(below_middle > draws * 0.4 and below_middle < draws * 0.6,
            what .. ": " .. entry.id .. " is uniform (" .. below_middle .. " of " .. draws .. " below the middle)")
        end
      elseif key_name ~= "loop_length" then
        -- a synthesis param: spec:map(random), its whole controlspec
        local spec_range = param.controlspec
        assert_true(low >= spec_range.minval and high <= spec_range.maxval, what .. ": " .. entry.id .. " within its spec")
      end
    end
  end
  -- mod speed and buffer rate spread evenly across octaves: half their
  -- draws below the geometric middle (about 1.41 Hz of 0.2-10 Hz; 1 of 0.5-2)
  for _, case in ipairs({ { source = "synth", id = "v1_mod_speed", middle = math.sqrt(0.2 * 10) },
    { source = "buffer", id = "v1_buf_rate", middle = 1 } }) do
    local context, S = started_voice_page()
    params:set("v1_source", case_source(S, case.source))
    put_cursor(S, case.id)
    local entry
    for _, each in ipairs(S.registry.pages[S.constants.UI_PAGES.index.VOICE].randomize_section().draws) do
      if each.id == case.id then entry = each end
    end
    math.randomseed(8)
    local below = 0
    for _ = 1, 400 do if entry.draw() < case.middle then below = below + 1 end end
    assert_true(below > 160 and below < 240, case.id .. " is even in octaves (" .. below .. " of 400 below " .. case.middle .. ")")
  end
end)

test("a synth voice's synth section draws every synthesis param but amp and pan (#557)", function()
  local context, S = started_voice_page()
  for voice_idx = 1, S.constants.NUM_VOICES do
    S.selected_voice = voice_idx
    local voice = S.voices[voice_idx]
    put_cursor(S, "v" .. voice_idx .. "_" .. voice.param_order[1])
    local ids, expected = {}, {}
    for _, entry in ipairs(S.registry.pages[S.constants.UI_PAGES.index.VOICE].randomize_section().draws) do
      ids[#ids + 1] = entry.id
    end
    for _, key_name in ipairs(voice.param_order) do
      if key_name ~= "amp" and key_name ~= "pan" then expected[#expected + 1] = "v" .. voice_idx .. "_" .. key_name end
    end
    assert_equal(table.concat(ids, ","), table.concat(expected, ","), voice.name .. ": its synthesis params")
  end
end)

test("ALT+K2 on a locked voice: K2:locked and nothing changes (#557)", function()
  local context, S = started_voice_page()
  toggle_lock(1)
  for _, case in ipairs(section_cases(S)) do
    params:set("v1_source", case_source(S, case.source))
    put_cursor(S, "v1_" .. case.cursor)
    key(1, 1); redraw()
    assert_equal(hint_text(context), "K2:locked K3:unlock", case.section .. ": the hint")
    local before = all_param_values()
    tap(2)
    for id, value in pairs(all_param_values()) do
      assert_equal(value, before[id], case.section .. ": a locked voice keeps " .. id)
    end
    assert_equal(local_value("undo"), nil, case.section .. ": no undo")
    key(1, 0)
  end
end)

test("a Sub voice's mix section has no pan: no quick K2 hint, and the press does nothing (#557, #823)", function()
  local context, S = started_voice_page()
  local sub
  for voice_idx = 1, S.constants.NUM_VOICES do
    if not S.lib.voices.is_synth_key(voice_idx, "pan") then sub = voice_idx end
  end
  assert_true(sub ~= nil, "a voice without pan (Sub)")
  S.selected_voice = sub
  put_cursor(S, "v" .. sub .. "_amp")
  assert_equal(#S.registry.pages[S.constants.UI_PAGES.index.VOICE].randomize_section().draws, 0, "no draws")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K3:lock", "the hint offers no quick K2 (#823)")
  local before = all_param_values()
  tap(2); redraw()
  for id, value in pairs(all_param_values()) do assert_equal(value, before[id], "Sub's mix: " .. id .. " unchanged") end
  assert_equal(local_value("undo"), nil, "no undo")
  assert_equal(hint_text(context), "K3:lock", "still none")
  key(1, 0)
end)

-- Review Focus 3: the grain section's undo survives a source switch
test("undo after a source switch restores the grain params (#557)", function()
  local context, S = started_voice_page()
  if not S.voices[1].active then toggle_voice(1) end
  assert_true(S.voices[1].active, "voice 1 runs")
  local grain_ids = { "v1_grain_size", "v1_grain_density", "v1_grain_pitch", "v1_grain_spread" }
  local before = {}
  for _, id in ipairs(grain_ids) do before[id] = params:get(id) end
  put_cursor(S, "v1_grain_size")
  math.randomseed(3)
  quick_alt_k2()
  assert_true(params:get("v1_grain_size") ~= before.v1_grain_size, "the grain section is randomized")
  local randomized = {}
  for _, id in ipairs(grain_ids) do randomized[id] = params:get(id) end
  put_cursor(S, "v1_source")
  enc(3, 1)                                                                  -- E3: synth to buf 1
  assert_equal(params:get("v1_source"), S.constants.SOURCE_SYNTH + 1, "the source switched")
  for _, id in ipairs(grain_ids) do assert_equal(params:get(id), randomized[id], "the switch leaves " .. id) end
  put_cursor(S, "v1_grain_spread")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:undo K3:lock", "the grain section's undo is still held")
  context.clear_engine_calls()
  tap(2); key(1, 0)
  for _, id in ipairs(grain_ids) do assert_equal(params:get(id), before[id], "undone: " .. id .. " is back") end
  assert_equal(params:get("v1_source"), S.constants.SOURCE_SYNTH + 1, "the source stays")
  local sizes = {}
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    if call.args[1] == 0 and call.args[2] == "grainSize" then sizes[#sizes + 1] = call.args[3] end
  end
  assert_near(sizes[#sizes], before.v1_grain_size, 1e-9, "the engine hears the old size")
end)

-- The loop pair's undo: the start's action cuts a length that no longer
-- fits, so the length held is the one before the randomize, not the cut one
test("the synth section's undo brings a buffer voice's loop back whole (#557)", function()
  local context, S = started_voice_page()
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  params:set("v1_loop_start", 0)
  params:set("v1_loop_length", 1)                                          -- the whole slot
  put_cursor(S, "v1_buf_pos")
  math.randomseed(5)
  quick_alt_k2()
  assert_true(params:get("v1_loop_start") > 1e-6, "a new start leaves no room for a length of 1")
  quick_alt_k2()
  assert_near(params:get("v1_loop_start"), 0, 1e-9, "undone: the start")
  assert_near(params:get("v1_loop_length"), 1, 1e-9, "undone: the length, as it was before the randomize")
end)

-- A synth voice's synth section and a buffer voice's (its buffer params and
-- loop) hold separate undos: after a switch between them, a quick ALT+K2 in
-- the synth section randomizes the rows it shows, never undoing rows it no
-- longer shows
local function ids_changed(before, ids)
  local changed = {}
  for _, id in ipairs(ids) do
    if params:get(id) ~= before[id] then changed[#changed + 1] = id end
  end
  return table.concat(changed, ",")
end
local SYNTH_IDS = { "v1_freq", "v1_rq", "v1_noise", "v1_mod1", "v1_mod2" }
local BUFFER_IDS = { "v1_buf_pos", "v1_buf_rate", "v1_buf_scan", "v1_loop_start", "v1_loop_length" }

test("after a synth-source randomize and a switch to a buffer, the synth section offers K2:rand (#557)", function()
  local context, S = started_voice_page()
  put_cursor(S, "v1_freq")
  math.randomseed(13)
  quick_alt_k2()
  local randomized = all_param_values()
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  put_cursor(S, "v1_buf_pos")
  assert_equal(voice_page_rows(1)[S.cursors.voice].section, "synth", "the buffer rows are the synth section")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "nothing here to undo")
  tap(2); key(1, 0)
  assert_equal(ids_changed(randomized, BUFFER_IDS), table.concat(BUFFER_IDS, ","), "the press randomizes the buffer rows")
  assert_equal(ids_changed(randomized, SYNTH_IDS), "", "the hidden synth params keep their randomized values")
end)

test("after a buffer-source randomize and a switch to the synth, the synth section offers K2:rand (#557)", function()
  local context, S = started_voice_page()
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  put_cursor(S, "v1_buf_pos")
  math.randomseed(14)
  quick_alt_k2()
  local randomized = all_param_values()
  params:set("v1_source", S.constants.SOURCE_SYNTH)
  put_cursor(S, "v1_freq")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "nothing here to undo")
  tap(2); key(1, 0)
  assert_equal(ids_changed(randomized, SYNTH_IDS), table.concat(SYNTH_IDS, ","), "the press randomizes the synth params")
  assert_equal(ids_changed(randomized, BUFFER_IDS), "", "the hidden buffer params keep their randomized values")
end)

test("the arc button starts and stops the selected voice on VOICE", function()
  local context, S = started_voice_page()
  context.arc.plug(1)
  S.selected_voice = 3
  assert_true(not S.voices[3].active, "voice 3 starts stopped")
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  assert_true(S.voices[3].active, "the button starts it")
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  assert_true(not S.voices[3].active, "and stops it")
  assert_true(not S.locked[3], "never locks")
end)

test("VOICE's layout states cover every voice and source at each section's ends", function()
  load_strata()
  local S = local_value("S")
  local states = S.registry.pages[S.constants.UI_PAGES.index.VOICE].layout_states
  assert_true(type(states) == "table", "VOICE lists layout states")
  local names = {}
  for _, state in ipairs(states) do names[state.name] = true end
  for voice_idx = 1, S.constants.NUM_VOICES do
    for _, source in ipairs({ "synth", "buf 1", "input" }) do
      for _, section in ipairs({ "grain", "crossmod", "mix" }) do
        for _, edge in ipairs({ "first", "last" }) do
          local name = string.format("v%d %s %s %s", voice_idx, source, section, edge)
          assert_true(names[name], "a state " .. name)
        end
      end
      local synth = string.format("v%d %s synth first", voice_idx, source)
      assert_equal(names[synth] == true, source ~= "input", synth)
    end
  end
  -- a state puts the cursor where its name says
  local context = load_strata(); finish_startup(context)
  show_page("VOICE")
  S = local_value("S")
  for _, state in ipairs(S.registry.pages[S.constants.UI_PAGES.index.VOICE].layout_states) do
    if state.name == "v4 input mix last" then state.setup(context) end
  end
  redraw()
  assert_equal(S.selected_voice, 4)
  local last_of_mix
  for _, row in ipairs(voice_page_rows(4)) do
    if row.section == "mix" and row.param_id then last_of_mix = row.param_id end
  end
  assert_equal(cursor_param(S), last_of_mix, "Sub on input: the mix section's last field")
end)


test("a locked voice keeps its whole lock tag in the filter & sends section, or none (#421)", function()
  local context = load_strata(); finish_startup(context)
  show_page("VOICE")
  local S = local_value("S")
  for voice_idx = 1, S.constants.NUM_VOICES do
    S.selected_voice = voice_idx
    if not S.locked[voice_idx] then toggle_lock(voice_idx) end
    put_cursor(S, "v" .. voice_idx .. "_filter_mix")
    redraw()
    local voice_text = texts_on_row(context, SECTION_Y)[1].text
    assert_true(voice_text:find("%[L%]$") or not voice_text:find("[", 1, true),
      "voice " .. voice_idx .. "'s line '" .. voice_text .. "' ends with [L] or has no bracket")
    assert_true(voice_text:find("%[L%]$") ~= nil, "voice " .. voice_idx .. " still shows it is locked")
    h.assert_screen_layout(context, "VOICE locked, filter & sends, voice " .. voice_idx)
  end
  local found
  for _, state in ipairs(S.registry.pages[S.constants.UI_PAGES.index.VOICE].layout_states) do
    if state.name == "locked voice, filter & sends" then found = state end
  end
  assert_true(found ~= nil, "a layout state for it")
end)

-- #1377 review: the voice's name is cut to the room its prefix and lock
-- tag leave, measured by their advance (spaces counted), so the line's ink
-- ends line_gap blank pixels before the section's, locked or not: a
-- type's list name is at most 5 characters today, so the test lends it a
-- long one
test("VOICE's voice line ends line_gap px before its section, locked or not (#1377)", function()
  local context = load_strata(); finish_startup(context)
  show_page("VOICE")
  local S = local_value("S")
  local LAYOUT = S.lib.pages_voice.LAYOUT
  local record = S.lib.types.of(1)
  local list_name = record.list_name
  record.list_name = string.rep("W", 24)
  S.selected_voice = 1
  put_cursor(S, "v1_filter_mix")
  for _, locked in ipairs({false, true}) do
    if (S.locked[1] or false) ~= locked then toggle_lock(1) end
    for _, active in ipairs({false, true}) do
      S.voices[1].active = active
      redraw()
      local voice_entry, section_entry
      for _, entry in ipairs(texts_on_row(context, SECTION_Y)) do
        if entry.x == 0 then voice_entry = entry end
        if entry.align == "right" then section_entry = entry end
      end
      local where = (locked and "locked" or "unlocked") .. (active and ", running" or ", stopped")
      local voice_right = h.stubs.ink_width(voice_entry.text) - 1
      local section_left = h.stubs.text_left(section_entry)
      assert_true(section_left - voice_right - 1 >= LAYOUT.line_gap, where .. ": '" .. voice_entry.text .. "' ends "
        .. (section_left - voice_right - 1) .. " px before '" .. section_entry.text .. "'")
      if locked then
        assert_true(voice_entry.text:find("%[L%]$") ~= nil, where .. ": the whole lock tag kept")
      else
        assert_true(voice_entry.text:find("WWW", 1, true) ~= nil, where .. ": the long name is cut, not dropped")
      end
    end
  end
  record.list_name = list_name
  if S.locked[1] then toggle_lock(1) end
end)

test("the mute and solo rows end VOICE's last section and E3 sets them", function()
  local context = load_strata(); finish_startup(context)
  show_page("VOICE")
  local S = local_value("S")
  local rows = voice_page_rows(1)
  assert_equal(rows[#rows].param_id, "v1_solo", "solo is the last row")
  assert_equal(rows[#rows - 1].param_id, "v1_mute", "mute before it")
  assert_equal(rows[#rows].kind, "binary"); assert_equal(rows[#rows - 1].kind, "binary")
  put_cursor(S, "v1_mute")
  enc(3, 1)
  assert_equal(params:get("v1_mute"), 1, "E3 mutes")
  redraw()
  local _, value = drawn_row(context, "mute")
  assert_equal(value.text, "on", "shown as on")
  put_cursor(S, "v1_solo")
  enc(3, 1)
  assert_equal(params:get("v1_solo"), 1, "E3 solos")
  redraw()
  h.assert_screen_layout(context, "VOICE on the solo row")
end)

---------------------------------------------------------------------------
-- 3.8 (package 0d): the type row
---------------------------------------------------------------------------

local function type_calls(context)
  local found = {}
  for _, call in ipairs(context.calls_named("setVoiceType")) do found[#found + 1] = call.args[1] .. " " .. call.args[2] end
  return table.concat(found, ", ")
end

test("VOICE's first row is the voice's type, in section voice with no label row", function()
  local context, S = started_voice_page()
  local rows = voice_page_rows(1)
  assert_equal(rows[1].param_id, "v1_type", "the type row first")
  assert_equal(rows[1].label, "type"); assert_equal(rows[1].section, "voice"); assert_equal(rows[1].kind, "type")
  assert_equal(rows[1].selectable, true)
  assert_equal(rows[3].selectable, false, "then (after 3b's preset row) the synth section's label")
  assert_equal(S.lib.ui_voice_rows.first_field_row(1), 1, "the first field row is the type's")
  assert_equal(cursor_param(S), "v1_type", "the cursor starts on it")
  redraw()
  local label, value = drawn_row(context, "type")
  assert_true(label ~= nil and value ~= nil, "drawn with its value")
  assert_equal(value.text, "resonator", "the type's name")
  local section
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == SECTION_Y and entry.align == "right" then section = entry.text end
  end
  assert_equal(section, section_text(S, "v1_type"), "the section line counts it")
  assert_true(section:match("^voice 1/") ~= nil, "voice 1/n: " .. tostring(section))
  key(3, 1); key(3, 0)
  assert_equal(cursor_param(S), "v1_freq", "K3 jumps to the synth section's first field")
  key(2, 1); key(2, 0)
  assert_equal(cursor_param(S), "v1_type", "K2 back to the type row")
end)

test("VOICE's type row holds a pending choice until E3 rests TYPES.settle_seconds", function()
  local context, S = started_voice_page()
  assert_equal(cursor_param(S), "v1_type", "the cursor on the type row")
  context.clear_engine_calls()
  for _ = 1, 3 do enc(3, 1) end
  assert_equal(type_calls(context), "", "no setVoiceType while it turns")
  assert_equal(S.lib.types.pending(1), 4, "the pending choice: sub")
  assert_equal(params:get("v1_type"), 1, "the param unchanged")
  redraw()
  local _, value = drawn_row(context, "type")
  assert_equal(value.text, "sub", "the pending name drawn")
  assert_equal(value.level, 4, "dim")
  context.clock.run_for(S.lib.types.TYPES.settle_seconds)
  assert_equal(type_calls(context), "0 3", "one setVoiceType(0, 3) once it rests")
  assert_equal(S.lib.types.of(1).key, "sub", "voice 1 is sub")
  assert_equal(S.lib.types.pending(1), nil, "nothing pending")
  redraw()
  _, value = drawn_row(context, "type")
  assert_equal(value.text, "sub")
  assert_true(value.level ~= 4, "drawn as a value again")
  -- the choice is clamped to the list
  for _ = 1, 20 do enc(3, -1) end
  assert_equal(S.lib.types.pending(1), 1, "clamped at the first type")
  context.clock.run_for(S.lib.types.TYPES.settle_seconds)
  assert_equal(S.lib.types.of(1).key, "resonator")
end)

test("a voice pick applies the pending type", function()
  local context, S = started_voice_page()
  context.clear_engine_calls()
  enc(3, 1)
  assert_equal(S.lib.types.pending(1), 2, "fm pending")
  context.clock.run_for(0.1)
  S.lib.ui_keys.select_voice_by(1)
  assert_equal(S.selected_voice, 2, "voice 2 picked")
  assert_equal(S.lib.types.of(1).key, "fm", "voice 1 is fm at once")
  assert_equal(type_calls(context), "0 1", "one setVoiceType(0, 1)")
  context.clock.run_for(1)
  assert_equal(type_calls(context), "0 1", "and no other")
end)

test("leaving VOICE or a stop applies it", function()
  local context, S = started_voice_page()
  context.clear_engine_calls()
  enc(3, 1)
  context.clock.run_for(0.1)
  show_page("MAIN")
  assert_equal(S.lib.types.of(1).key, "fm", "leaving VOICE applies fm")
  assert_equal(type_calls(context), "0 1", "one setVoiceType(0, 1)")
  show_page("VOICE")
  S.lib.pages_voice.place_cursor(1)
  assert_true(S.voices[1].active, "voice 1 runs")
  context.clear_engine_calls()
  enc(3, 1)
  context.clock.run_for(0.1)
  toggle_voice(1)
  assert_true(not S.voices[1].active, "stopped")
  assert_equal(S.lib.types.of(1).key, "folder", "a stop applies folder")
  assert_equal(type_calls(context), "0 2", "one setVoiceType(0, 2)")
  context.clock.run_for(1)
  assert_equal(type_calls(context), "0 2", "and no other")
end)

test("set cancels a pending choice", function()
  local context, S = started_voice_page()
  context.clear_engine_calls()
  enc(3, 1)
  assert_equal(S.lib.types.pending(1), 2, "fm pending")
  assert_true(S.lib.types.set(1, "pulse"), "set to pulse")
  assert_equal(S.lib.types.of(1).key, "pulse", "voice 1 is pulse")
  assert_equal(S.lib.types.pending(1), nil, "the pending choice canceled")
  context.clock.run_for(0.5)
  assert_equal(S.lib.types.of(1).key, "pulse", "still pulse after the settle time")
  assert_equal(type_calls(context), "0 4", "no second setVoiceType")
  assert_true(not S.lib.types.set(1, "glass"), "an unknown type is refused")
  assert_true(not S.lib.types.set(0, "fm"), "and no voice")
end)

test("ALT+K2 held on the type row resets the default type; a quick press draws nothing there", function()
  local context, S = started_voice_page()
  params:set("v1_type", 3)
  assert_equal(cursor_param(S), "v1_type")
  local before = all_param_values()
  quick_alt_k2()
  local after = all_param_values()
  for id, value in pairs(before) do
    assert_equal(after[id], value, id .. ": a quick press on the type row changes nothing")
  end
  held_alt_k2(context)
  assert_equal(params:get("v1_type"), 1, "held: the default type, resonator")
end)

-- 3.8 (package 3b): the preset row, after the type row in its section
local function preset_row_index()
  for index, row in ipairs(voice_page_rows(local_value("S").selected_voice)) do
    if row.kind == "preset" then return index end
  end
end

test("the row shows the name last loaded, else --", function()
  local context, S = started_voice_page()
  local index = preset_row_index()
  assert_equal(index, 2, "the second row, after the type")
  local row = voice_page_rows(1)[index]
  assert_equal(row.section, S.lib.ui_voice_rows.VOICE_SECTION, "in the type row's section")
  assert_equal(row.param_id, nil, "no param")
  S.lib.pages_voice.place_cursor(index)
  redraw()
  local label, value = drawn_row(context, "preset")
  assert_true(label ~= nil, "the preset row is drawn")
  assert_equal(value and value.text, "--", "nothing loaded yet")
  assert_equal(hint_text(context), "K2:prev K3:pick", "K3 opens the picker")
  local name = string.rep("W", S.constants.SCENE_NAME_MAX)
  assert_true(S.lib.voice_presets.save(2, 1, name), "a twelve-character preset")
  assert_true(S.lib.voice_presets.load(1, 1), "loaded")
  redraw()
  label, value = drawn_row(context, "preset")
  assert_equal(value and value.text, name, "the name last loaded")
  assert_true(S.lib.voice_presets.copy(3, 1), "a copy")
  redraw()
  label, value = drawn_row(context, "preset")
  assert_equal(value and value.text, "v3", "a copy shows the voice")
  capture_scene(1); recall_scene(1, 0)
  redraw()
  label, value = drawn_row(context, "preset")
  assert_equal(value and value.text, "--", "a recall clears it (#850)")
end)

test("the cursor anchored on the preset row stays on it", function()
  local _, S = started_voice_page()
  local index = preset_row_index()
  S.lib.pages_voice.place_cursor(index)
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  local rows, cursor = S.lib.pages_voice.sync_cursor()
  assert_equal(rows[cursor].kind, "preset", "on a buffer source")
  params:set("v1_source", S.constants.SOURCE_SYNTH)
  rows, cursor = S.lib.pages_voice.sync_cursor()
  assert_equal(rows[cursor].kind, "preset", "and back on the synth")
  enc(3, 1); enc(3, -1)
  assert_true(not S.lib.ui_voice_picker.is_open(), "E3 does nothing there")
  key(1, 1); key(2, 1); key(2, 0); key(1, 0)
  assert_true(not S.lib.ui_voice_picker.is_open(), "nor ALT+K2")
  rows, cursor = S.lib.pages_voice.sync_cursor()
  assert_equal(rows[cursor].kind, "preset", "the cursor stays")
end)

test("no arc ring reaches the preset row", function()
  local context, S = started_voice_page()
  context.arc.plug(1)
  local index = preset_row_index()
  S.lib.pages_voice.place_cursor(index)
  local rows, cursor = S.lib.pages_voice.sync_cursor()
  local _, group = voice_page_group(rows, cursor)
  for _, row_index in ipairs(group) do
    assert_true(rows[row_index].param_id ~= nil, "every ring's row has a param")
  end
  assert_equal(group[1], 1, "ring 1 is the type row")
  assert_equal(group[2], index + 2, "ring 2 skips the preset row and the synth label")
  redraw()
  local preset_y
  for _, entry in ipairs(context.screen.texts) do
    if entry.text == "preset" then preset_y = entry.y end
  end
  for _, rect in ipairs(context.screen.rects or {}) do
    assert_true(not (rect.x == MARK_X and rect.y <= preset_y and rect.y + rect.h > preset_y),
      "no ring mark beside the preset row")
  end
  for ring = 2, 4 do context.arc.turn(1, ring, 40) end
  assert_true(not S.lib.ui_voice_picker.is_open(), "a ring opens nothing")
  context.arc.unplug(1)
end)

-- #823: the type and preset rows' section draws nothing, so the ALT hint
-- offers no quick K2 there; held past the hold time, the type row resets
-- and the preset row cancels, as the release does
test("VOICE's type row: no quick K2 hint, K2:reset once held, as the release does (#823)", function()
  local context, S = started_voice_page()
  assert_equal(cursor_param(S), "v1_type", "the cursor on the type row")
  params:set("v1_type", 3)
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K3:lock", "ALT: no quick K2 action to offer")
  key(2, 1); redraw()
  assert_equal(hint_text(context), "K3:lock", "while K2 is down: still none")
  context.clock.run_for(HELD_SECONDS)
  assert_equal(hint_text(context), "K2:reset K3:lock", "held past the hold time: letting go resets the type")
  key(2, 0); redraw()
  assert_equal(params:get("v1_type"), 1, "the release reset it")
  assert_equal(hint_text(context), "K3:lock", "released: no quick K2 again")
  key(1, 0)
  key(1, 1); key(2, 1); key(1, 0)
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "", "K1 up, K2 down: the quick release does nothing, so no hint")
  key(2, 0)
  toggle_lock(1); key(1, 1); redraw()
  assert_equal(hint_text(context), "K3:unlock", "a locked voice's type row: still no quick K2")
  key(1, 0)
end)

test("VOICE's preset row: no quick K2 hint, K2:cancel once held, and the release changes nothing (#823)", function()
  local context, S = started_voice_page()
  S.lib.pages_voice.place_cursor(preset_row_index())
  local before = all_param_values()
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K3:lock", "ALT: no quick K2 action to offer")
  tap(2); redraw()
  assert_equal(hint_text(context), "K3:lock", "a quick press did nothing, so still none")
  key(2, 1); context.clock.run_for(HELD_SECONDS)
  assert_equal(hint_text(context), "K2:cancel K3:lock", "held past the hold time: letting go resets nothing")
  key(2, 0); key(1, 0)
  for id, value in pairs(all_param_values()) do assert_equal(value, before[id], id .. " unchanged") end
  assert_equal(local_value("undo"), nil, "no undo")
end)

test("a held voice preset load's undo still shows and runs on the preset row (#823)", function()
  local context, S = started_voice_page()
  assert_true(S.lib.voice_presets.save(1, 1, "P"), "a preset")
  local saved = params:get("v1_noise")
  params:set("v1_noise", saved < 0.5 and 0.9 or 0.1)
  local edited = params:get("v1_noise")
  assert_true(math.abs(edited - saved) > 0.01, "an edit away from the saved value")
  assert_true(S.lib.voice_presets.load(1, 1), "loaded")
  assert_near(params:get("v1_noise"), saved, 1e-6, "the load set the saved value")
  S.lib.pages_voice.place_cursor(preset_row_index())
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:undo K3:lock", "the load's undo is held")
  tap(2); redraw()
  assert_near(params:get("v1_noise"), edited, 1e-6, "the undo ran")
  assert_equal(hint_text(context), "K3:lock", "nothing held now: no quick K2")
  key(1, 0)
end)

-- #845: interval prob is not used while the arpeggiator is on: the row is
-- dimmed then, selected or not, label and value alike
test("interval prob is dimmed while the arpeggiator is on", function()
  local context, S = started_voice_page()
  local levels = S.lib.pages_voice.LAYOUT.unused_levels
  local function row_levels()
    redraw()
    local label, value = drawn_row(context, "interval prob")
    assert_true(label and value, "the interval prob row is drawn")
    return label.level, value.level
  end
  put_cursor(S, "v1_interval_prob")
  local label, value = row_levels()
  assert_equal(label, 15, "selected, arpeggiator off: bright")
  assert_equal(value, 15, "its value too")
  params:set("v1_arp", S.lib.arp.ARP.mode_index.up)
  label, value = row_levels()
  assert_equal(label, levels.selected, "selected, arpeggiator on: dimmed")
  assert_equal(value, levels.selected, "its value too")
  assert_true(levels.selected < 15, "dimmer than a selected row")
  put_cursor(S, "v1_intervals")
  label, value = row_levels()
  assert_equal(label, levels.other, "not selected, arpeggiator on: dimmed")
  assert_equal(value, levels.other, "its value too")
  assert_true(levels.other < 4, "dimmer than another row")
  params:set("v1_arp", S.lib.arp.ARP.mode_index.off)
  label, value = row_levels()
  assert_equal(label, 4, "not selected, arpeggiator off: as any row")
  local reverse_label = drawn_row(context, "reverse")
  assert_true(reverse_label == nil or reverse_label.level == 4, "another row is not dimmed")
end)


-- #882: a row whose param a step lock (a base override) holds carries the
-- step lock's tag after its label, read from S.lib.engine_sync.is_overridden
-- at each draw; the stored value is still the one drawn
test("VOICE marks a row while a step lock holds its param, and the mark goes when the lock ends", function()
  local context, S = started_voice_page()
  local tag = S.lib.pages_voice.LAYOUT.step_lock_tag
  assert_true(type(tag) == "string" and tag:match("^%[.+%]$"), "the mark is a [BRACKETS] tag")
  S.buffers[1].seconds = 8
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  local seq, pages = S.lib.sequencer, S.constants.UI_PAGES
  S.patterns[1][1] = 15; S.patterns[1][2] = 15
  seq.set_step_attr(1, 1, "size", 0.3)
  seq.set_step_attr(1, 1, "pitch", 2)
  put_cursor(S, "v1_grain_size")
  local function name(id) return params:lookup_param(id).name end
  -- the tag drawn on the row labeled label, or nil (the row must be drawn)
  local function row_tag(label)
    local entry, value = drawn_row(context, label)
    assert_true(entry and value, "the " .. label .. " row is drawn")
    for _, other in ipairs(texts_on_row(context, entry.y)) do
      if other.text == tag then
        local _, label_right = text_span(entry)
        local tag_left, tag_right = text_span(other)
        local value_left = text_span(value)
        assert_true(tag_left > label_right and tag_right < value_left, label .. ": the tag sits between the label and the value")
        return other
      end
    end
  end
  local function marks()
    redraw()
    return row_tag(name("v1_grain_size")), row_tag(name("v1_grain_pitch")), row_tag(name("v1_grain_density"))
  end
  local size, pitch, density = marks()
  assert_true(not size and not pitch and not density, "no step lock: no mark")
  pattern_clock_start()
  size, pitch, density = marks()
  assert_true(size, "step 1's size lock marks the selected row")
  assert_true(pitch, "its pitch lock marks a row the cursor is not on")
  assert_true(not density, "a param no lock holds is not marked")
  local _, size_value = drawn_row(context, name("v1_grain_size"))
  assert_equal(trimmed(size_value.text), trimmed(params:string("v1_grain_size")), "the row still shows the stored value")
  local _, pitch_value = drawn_row(context, name("v1_grain_pitch"))
  -- the tag at its row's level, so the cursor's row stays the brightest
  assert_equal(size.level, 15, "the tag on the cursor's row: the cursor's level")
  assert_equal(pitch.level, 4, "the tag off the cursor: the row's level, 4")
  assert_equal(size_value.level, 15, "the selected row's value stays bright")
  assert_equal(pitch_value.level, 4, "another row's value keeps its level")
  pages.screen_dirty = false
  context.clock.advance_until(S.pattern_clocks[1])  -- step 2, plain: the locks end
  assert_true(pages.screen_dirty, "the locks' end asks the screen to redraw")
  size, pitch = marks()
  assert_true(not size and not pitch, "the marks go when the locks end")
  for _ = 1, 15 do context.clock.advance_until(S.pattern_clocks[1]) end  -- the next pass's step 1
  assert_equal(seq.sounding_step(1), 1, "step 1 again")
  size, pitch = marks()
  assert_true(size and pitch, "locked and marked again")
  enc(3, 1)  -- a hand edit of the cursor's param ends its lock
  size, pitch = marks()
  assert_true(not size, "a hand edit ends the size lock and its mark")
  assert_true(pitch, "the pitch lock still holds and is marked")
  pattern_clock_stop()
  size, pitch = marks()
  assert_true(not size and not pitch, "the stop ends every lock and its mark")
  -- a replaced pattern ends them (S.lib.sequencer.replace_pattern)
  pattern_clock_start()
  size, pitch = marks()
  assert_true(size and pitch, "playing again: marked")
  pages.screen_dirty = false
  seq.replace_pattern(1, {15})
  assert_true(pages.screen_dirty, "the replacement's end of the locks asks the screen to redraw")
  size, pitch = marks()
  assert_true(not size and not pitch, "a replaced pattern ends every lock and its mark")
  pattern_clock_stop()
  -- a length that leaves the locked step out ends them
  clear_pattern(1)
  seq.set_step_attr(1, 1, "size", nil); seq.set_step_attr(1, 1, "pitch", nil)
  S.patterns[1][5] = 15
  seq.set_step_attr(1, 5, "size", 0.3)
  pattern_clock_start()
  for _ = 1, 4 do context.clock.advance_until(S.pattern_clocks[1]) end
  assert_equal(seq.sounding_step(1), 5, "step 5 played")
  size = marks()
  assert_true(size, "step 5's size lock: marked")
  pages.screen_dirty = false
  params:set("v1_seq_length", 4)
  assert_true(pages.screen_dirty, "the shorter length's end of the lock asks the screen to redraw")
  size = marks()
  assert_true(not size, "a length below the locked step ends the lock and its mark")
  pattern_clock_stop()
end)


-- #882's layout states: each held row drawn with the tag, for the layout
-- tests and the page renders
test("VOICE's step lock layout states draw the tag on every held row they show", function()
  local cases = {
    ["step locks on a buffer voice"] = { "v1_buf_pos", "v1_buf_rate" },
    ["step locks at their widest values"] = { "v1_buf_pos", "v1_buf_rate" },
    ["a step's note on a synth voice"] = { "v1_freq" },
    ["a step's value on the cutoff, at its widest"] = { "v1_filter_freq" },  -- gs-2a (ruling 2a-2)
  }
  for state_name, ids in pairs(cases) do
    local context, S = started_voice_page()
    local found
    for _, state in ipairs(S.registry.pages[S.constants.UI_PAGES.index.VOICE].layout_states) do
      if state.name == state_name then found = state end
    end
    assert_true(found, "a layout state " .. state_name)
    found.setup(context)
    redraw()
    for _, id in ipairs(ids) do
      assert_true(S.lib.engine_sync.is_overridden(id), state_name .. ": " .. id .. " held")
      local entry, value = drawn_row(context, params:lookup_param(id).name)
      assert_true(entry and value, state_name .. ": " .. id .. "'s row drawn")
      assert_equal(value.text, trimmed(params:string(id)), state_name .. ": " .. id .. "'s value fits whole beside the tag")
      local tagged = false
      for _, other in ipairs(texts_on_row(context, entry.y)) do
        if other.text == S.lib.pages_voice.LAYOUT.step_lock_tag then tagged = true end
      end
      assert_true(tagged, state_name .. ": " .. id .. "'s row carries the tag")
    end
  end
end)

end
