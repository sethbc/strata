-- test/unit/pages_main_test.lua
-- The MAIN page (lib/pages/main.lua): the voice list, the details column
-- and its three fields, E2/E3/K2/K3, ALT+K2/ALT+K3, the hints, the arc
-- button, the main parameter and its buffer and input forms
-- Run alone: lua test/run.lua pages_main

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, find_upvalue, local_value, next_frame = h.load_strata, h.find_upvalue, h.local_value, h.next_frame
local finish_startup, text_span, show_page, assert_screen_layout = h.finish_startup, h.text_span, h.show_page, h.assert_screen_layout
local tap, screen_shows, hint_text, texts_on_row = h.tap, h.screen_shows, h.hint_text, h.texts_on_row
local assert_drawn_on_next_frame = h.assert_drawn_on_next_frame

-- MAIN's details column: the field rows (main param or grain size, then
-- grain size/density or density/pitch), the label column after the cursor
local FIELD_ROWS = { 34, 42, 50 }
local LABEL_X = 71

-- The drawn strings of the voice list's rows (x 0, between the header and
-- the hint row), top to bottom
local function list_rows(context)
  local voice_list = local_value("voice_list")
  local rows = {}
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == voice_list.x and entry.y > 8 and entry.y < 62 then
      rows[(entry.y - voice_list.y - 5) / 11 + 1] = entry
    end
  end
  return rows
end

-- The label (at LABEL_X) and right-aligned value of field row `field` (1-3)
local function field_texts(context, field)
  local label, value, marker
  for _, entry in ipairs(texts_on_row(context, FIELD_ROWS[field])) do
    if entry.x == LABEL_X and entry.align == "left" then label = entry end
    if entry.x == 127 and entry.align == "right" then value = entry end
    if entry.text == ">" then marker = entry end
  end
  return label, value, marker
end

local function select_voice(voice_idx)
  local _, set_selected = find_upvalue("selected_voice")
  set_selected(voice_idx)
  update_voice_list()
end

test("MAIN voice list entries read <n><+|-> <name> with [L]", function()
  local context = load_strata(); finish_startup(context)
  toggle_lock(3)
  local entries = local_value("voice_list").entries
  assert_equal(entries[1], "1+ reso", "voice 1 runs")
  assert_equal(entries[2], "2+ fm", "voice 2 runs")
  assert_equal(entries[3], "3- fold [L]", "voice 3 is stopped and locked")
  assert_equal(entries[7], "7- ring", "voice 7 is stopped")
  -- the widest entry ends left of the divider
  for voice_idx = 1, local_value("S").constants.NUM_VOICES do
    if not local_value("voices")[voice_idx].active then toggle_voice(voice_idx) end
    if not local_value("locked")[voice_idx] then toggle_lock(voice_idx) end
  end
  entries = local_value("voice_list").entries
  assert_equal(entries[5], "5+ pulse [L]")
  for _, entry in ipairs(entries) do
    assert_true(h.text_width(entry) <= 60, "'" .. entry .. "' ends by x 60")
  end
end)

test("the voice list marks a silenced voice m and a soloed one s, inside the list's width", function()
  local context = load_strata(); finish_startup(context)  -- voices 1 and 2 run
  params:set("v1_mute", 1)
  local entries = local_value("voice_list").entries
  assert_equal(entries[1], "1m reso", "a muted running voice")
  assert_equal(entries[2], "2+ fm")
  params:set("v2_solo", 1)
  entries = local_value("voice_list").entries
  assert_equal(entries[1], "1m reso", "muted stays m")
  assert_equal(entries[2], "2s fm", "the soloed voice")
  params:set("v1_mute", 0)
  assert_equal(local_value("voice_list").entries[1], "1m reso", "silenced by the solo")
  assert_equal(local_value("voice_list").entries[3], "3x fold", "a stopped voice silenced by the solo is x (#918)")
  params:set("v3_mute", 1)
  assert_equal(local_value("voice_list").entries[3], "3x fold", "a stopped muted voice is x (#918)")
  params:set("v2_solo", 0)
  assert_equal(local_value("voice_list").entries[1], "1+ reso")
  for voice_idx = 1, local_value("S").constants.NUM_VOICES do
    if not local_value("voices")[voice_idx].active then toggle_voice(voice_idx) end
    toggle_lock(voice_idx)
    params:set("v" .. voice_idx .. "_mute", 1)
  end
  for _, entry in ipairs(local_value("voice_list").entries) do
    assert_true(h.text_width(entry) <= 60, "'" .. entry .. "' ends by x 60")
  end
end)

test("the voice list shows four voices and never scrolls past an end", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  local entries = local_value("voice_list").entries
  for voice_idx = 1, local_value("S").constants.NUM_VOICES do
    select_voice(voice_idx)
    redraw()
    local rows = list_rows(context)
    for row = 1, 4 do
      assert_true(rows[row] ~= nil, "row " .. row .. " drawn (voice " .. voice_idx .. ")")
      assert_true(rows[row].text ~= "", "no blank row " .. row .. " (voice " .. voice_idx .. ")")
    end
    local selected_shown = false
    for row = 1, 4 do
      if rows[row].text == entries[voice_idx] then
        selected_shown = true
        assert_equal(rows[row].level, 15, "the selected voice is bright")
      end
    end
    assert_true(selected_shown, "the selected voice " .. voice_idx .. " is in view")
    if voice_idx == 1 then
      for row = 1, 4 do assert_equal(rows[row].text, entries[row], "selected 1: voices 1-4") end
    elseif voice_idx == 7 then
      for row = 1, 4 do assert_equal(rows[row].text, entries[row + 3], "selected 7: voices 4-7") end
    end
  end
end)

test("the voice list follows a selection made without update_voice_list", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  local _, set_selected = find_upvalue("selected_voice")
  set_selected(7)
  redraw()
  local rows = list_rows(context)
  assert_equal(rows[4].text, local_value("voice_list").entries[7], "voice 7 on the last row")
  assert_equal(rows[4].level, 15, "and bright")
end)

-- #1377: a norns measures the ink, so the name keeps a blank pixel after
-- its ink and name_gap more before the source's ink, as a device draws them
-- (the source right-aligned by its ink, stubs.text_left): at least a word
-- space's blank (a space's advance and the glyph's blank column), so the
-- two never read as one word (the device showed RESONATOsynth, 2 px apart):
-- every type, on every kind of source, with and without the modulation mark
-- (scatter on moves voice 1, #1377 review), the mark's ink 5 px before the
-- source's as the name's is
test("MAIN's name ends a word space before the source, as a norns draws them (#1377)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local LAYOUT = S.lib.pages_main.LAYOUT
  show_page("MAIN")
  local sources = {S.constants.SOURCE_SYNTH, S.constants.SOURCE_SYNTH + 1,
    S.constants.SOURCE_SYNTH + S.constants.NUM_BUFFERS + 1, S.constants.SOURCE_SYNTH + S.constants.NUM_BUFFERS + 2}
  local checked, marked = 0, 0
  for _, scatter in ipairs({0, 1}) do
  params:set("scatter", scatter)
  for _, record in ipairs(S.lib.types.list()) do
    params:set("v1_type", record.index)
    for _, source_value in ipairs(sources) do
      params:set("v1_source", source_value)
      redraw()
      local name, source, mark
      for _, entry in ipairs(texts_on_row(context, LAYOUT.name_y)) do
        if entry.x == LAYOUT.left then name = entry end
        if entry.text == LAYOUT.modulated_mark then mark = entry end
        if entry.x == LAYOUT.right and entry.align == "right" then source = entry end
      end
      local where = record.key .. " on " .. source.text .. (scatter == 1 and ", scatter on" or "")
      assert_equal(mark ~= nil, scatter == 1, where .. ": the mark while scatter moves the voice")
      local last = mark or name
      local ink_right = h.stubs.text_left(last) + h.stubs.ink_width(last.text) - 1
      local source_ink_left = h.stubs.text_left(source)
      assert_true(source_ink_left - ink_right - 1 >= math.max(LAYOUT.name_gap + 1, h.stubs.text_width(" ") + 1),
        where .. ": '" .. last.text .. "' ends " .. (source_ink_left - ink_right - 1) .. " px before '" .. source.text .. "'")
      if mark then
        assert_equal(mark.x, LAYOUT.left + h.stubs.ink_width(name.text) + LAYOUT.mark_gap, where .. ": the mark mark_gap px after the name")
        marked = marked + 1
      end
      checked = checked + 1
    end
  end
  end
  params:set("scatter", 0)
  assert_true(checked >= 2 * 4 * 12, "every type on four sources, with and without the mark: " .. checked)
  assert_equal(marked, checked / 2, "the mark on every one with scatter on")
end)

-- #1380: a norns strokes a line on half pixels, a column left of where it
-- is drawn and a pixel short; the divider is a filled column where the
-- layout means it, x 62 from y 10 to y 52
test("MAIN's divider lights column 62 from y 10 to y 52 (#1380)", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  local LAYOUT = local_value("S").lib.pages_main.LAYOUT
  local pixels = h.stubs.lit_pixels(context.screen)
  for y = 10, 52 do
    assert_equal(pixels[LAYOUT.divider_x .. "," .. y], 1, "the divider at x 62, y " .. y)
    assert_equal(pixels[(LAYOUT.divider_x - 1) .. "," .. y], nil, "nothing at x 61, y " .. y)
  end
  assert_equal(pixels[LAYOUT.divider_x .. ",9"], nil, "it starts at y 10")
  assert_equal(pixels[LAYOUT.divider_x .. ",53"], nil, "and ends at y 52")
end)

test("MAIN details show name, source, state and three fields", function()
  local context = load_strata(); finish_startup(context)
  params:set("v1_mod_source_1", 3)  -- MAIN no longer shows crossmod sources
  show_page("MAIN")
  -- row y 18: the name (cut to fit before the source) and the source
  local name, source
  for _, entry in ipairs(texts_on_row(context, 18)) do
    if entry.x == 65 then name = entry.text end
    if entry.x == 127 and entry.align == "right" then source = entry.text end
  end
  assert_true(name and name ~= "" and ("RESONATOR"):sub(1, #name) == name, "the name: " .. tostring(name))
  assert_equal(source, "synth", "the source right-aligned at 127")
  -- the name is whole where it fits
  select_voice(2); redraw()
  assert_true(screen_shows(context, "FM"), "FM's name is whole")
  select_voice(3); redraw()
  assert_true(screen_shows(context, "FOLDER"), "FOLDER's name is whole")
  select_voice(1); redraw()
  -- row y 26: state, then [L] and [T]
  local row = texts_on_row(context, 26)
  local states = {}
  for _, entry in ipairs(row) do if entry.x >= 65 then states[#states + 1] = entry.text end end
  assert_equal(table.concat(states, " "), "ON", "running, unlocked, continuous")
  toggle_lock(1)
  params:set("v1_grain_mode", 2)
  redraw()
  states = {}
  for _, entry in ipairs(texts_on_row(context, 26)) do if entry.x >= 65 then states[#states + 1] = entry.text end end
  assert_equal(table.concat(states, " "), "ON [L] [T]", "locked and triggered")
  assert_true(not screen_shows(context, "[LOCK]") and not screen_shows(context, "[TRIG]"), "no long forms")
  -- rows y 34/42/50: freq, size, dens with their units
  local expected = {
    { "freq", string.format("%.0f Hz", params:get("v1_freq")) },
    { "size", string.format("%.2f s", params:get("v1_grain_size")) },
    { "dens", string.format("%.0f /s", params:get("v1_grain_density")) },
  }
  for field = 1, 3 do
    local label, value = field_texts(context, field)
    assert_equal(label and label.text, expected[field][1], "synth field " .. field .. " label")
    assert_equal(value and value.text, expected[field][2], "synth field " .. field .. " value")
  end
  -- buffer source: pos, size, dens
  params:set("v1_source", 3)
  redraw()
  assert_true(screen_shows(context, "buf 2"), "the buffer source")
  expected[1] = { "pos", string.format("%.2f", params:get("v1_buf_pos")) }
  for field = 1, 3 do
    local label, value = field_texts(context, field)
    assert_equal(label and label.text, expected[field][1], "buffer field " .. field .. " label")
    assert_equal(value and value.text, expected[field][2], "buffer field " .. field .. " value")
  end
  -- input source: size, dens, pitch
  params:set("v1_source", 10)
  redraw()
  assert_true(screen_shows(context, "input"), "the input source")
  expected = {
    { "size", string.format("%.2f s", params:get("v1_grain_size")) },
    { "dens", string.format("%.0f /s", params:get("v1_grain_density")) },
    { "pitch", string.format("%.2fx", params:get("v1_grain_pitch")) },
  }
  for field = 1, 3 do
    local label, value = field_texts(context, field)
    assert_equal(label and label.text, expected[field][1], "input field " .. field .. " label")
    assert_equal(value and value.text, expected[field][2], "input field " .. field .. " value")
  end
  for _, entry in ipairs(context.screen.texts) do
    assert_true(not entry.text:find("mod:", 1, true), "no mod: text: " .. entry.text)
  end
end)

test("main_fields names each source's three fields", function()
  load_strata()
  assert_equal(table.concat(main_fields(1), ","), "v1_freq,v1_grain_size,v1_grain_density", "synth")
  params:set("v4_source", 2)
  assert_equal(table.concat(main_fields(4), ","), "v4_buf_pos,v4_grain_size,v4_grain_density", "buffer")
  params:set("v4_source", 10)
  assert_equal(table.concat(main_fields(4), ","), "v4_grain_size,v4_grain_density,v4_grain_pitch", "input")
end)

test("a locked voice's values stay at full brightness", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  local function levels()
    local result = {}
    for field = 1, 3 do
      local label, value = field_texts(context, field)
      result[field] = { label.level, value.level }
    end
    return result
  end
  local unlocked = levels()
  assert_equal(unlocked[1][1], 15, "the selected field's label is bright")
  assert_equal(unlocked[1][2], 15, "the selected field's value is bright")
  toggle_lock(1)
  redraw()
  local locked = levels()
  for field = 1, 3 do
    assert_equal(locked[field][1], unlocked[field][1], "field " .. field .. " label level when locked")
    assert_equal(locked[field][2], unlocked[field][2], "field " .. field .. " value level when locked")
    assert_true(locked[field][2] ~= 3, "never dimmed to 3")
  end
  -- the lock mark is bright too
  for _, entry in ipairs(texts_on_row(context, 26)) do
    if entry.text == "[L]" then assert_equal(entry.level, 15, "[L] at full brightness") end
  end
end)

test("K2 steps the field and E3 edits it", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  local S = local_value("S")
  assert_equal(S.main_field, 1, "the cursor starts on the main param")
  local _, _, marker = field_texts(context, 1)
  assert_true(marker and marker.x == 65, "the cursor marks field 1")
  local freq, size = params:get("v1_freq"), params:get("v1_grain_size")
  tap(2)
  assert_equal(S.main_field, 2)
  enc(3, 2)  -- two detents: one raw quantum is half of grain size's 0.01 step
  assert_true(params:get("v1_grain_size") ~= size, "E3 edits v1_grain_size")
  assert_equal(params:get("v1_freq"), freq, "and leaves the main param alone")
  redraw()
  _, _, marker = field_texts(context, 2)
  assert_true(marker ~= nil, "the cursor marks field 2")
  assert_true(select(3, field_texts(context, 1)) == nil, "and only field 2")
  tap(2); assert_equal(S.main_field, 3)
  local density = params:get("v1_grain_density")
  enc(3, 1)
  assert_true(params:get("v1_grain_density") > density, "E3 edits v1_grain_density on field 3")
  tap(2); assert_equal(S.main_field, 1, "K2 wraps to the first field")
  enc(3, 1)
  assert_true(params:get("v1_freq") > freq, "E3 edits the main param on field 1")
  -- an input voice's field 3 is grain pitch
  params:set("v1_source", 10)
  S.main_field = 3
  local pitch = params:get("v1_grain_pitch")
  enc(3, 1)
  assert_true(params:get("v1_grain_pitch") > pitch, "E3 edits v1_grain_pitch for an input voice")
end)

test("K3 starts and stops the selected voice", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  local voices, locked = local_value("voices"), local_value("locked")
  select_voice(3)
  assert_true(not voices[3].active, "voice 3 starts stopped")
  tap(3)
  assert_true(voices[3].active, "K3 starts it")
  tap(3)
  assert_true(not voices[3].active, "K3 stops it")
  assert_true(not locked[3], "K3 never locks")
  -- a locked voice starts and stops too
  toggle_lock(3)
  tap(3); assert_true(voices[3].active, "K3 starts a locked voice")
  tap(3); assert_true(not voices[3].active, "K3 stops a locked voice")
  assert_true(locked[3], "and leaves it locked")
end)

test("ALT+K3 locks and unlocks; ALT+K2 randomizes, then undoes within 5 s", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  local locked = local_value("locked")
  local ids = { "v1_freq", "v1_grain_size", "v1_grain_pitch" }
  local before = {}
  for _, id in ipairs(ids) do before[id] = params:get(id) end
  math.randomseed(7)
  key(1, 1)
  tap(2)
  local changed = false
  for _, id in ipairs(ids) do if params:get(id) ~= before[id] then changed = true end end
  assert_true(changed, "ALT+K2 randomizes the selected voice")
  assert_true(local_value("voices")[1].active, "the voice keeps running")
  redraw()
  assert_equal(hint_text(context), "K2:undo K3:lock")
  tap(2)
  for _, id in ipairs(ids) do assert_near(params:get(id), before[id], 1e-9, id .. " restored") end
  redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "undo used")
  -- ALT+K3 locks, then unlocks
  tap(3); assert_true(locked[1], "ALT+K3 locks")
  assert_true(local_value("voices")[1].active, "ALT+K3 never stops the voice")
  redraw(); assert_equal(hint_text(context), "K2:locked K3:unlock")
  tap(3); assert_true(not locked[1], "ALT+K3 unlocks")
  -- the undo window ends after 5 s
  tap(2)
  redraw(); assert_equal(hint_text(context), "K2:undo K3:lock")
  context.clock.run_for(5.01)
  redraw(); assert_equal(hint_text(context), "K2:rand K3:lock", "the undo expired")
  tap(2)  -- randomizes again, never undoes the expired one
  assert_true(undo_available(1), "ALT+K2 after the window randomizes again")
  key(1, 0)
  -- the same actions through alt_action, which every ALT press goes through
  local MAIN = local_value("S").constants.UI_PAGES.index.MAIN
  assert_true(alt_action(MAIN, 3), "MAIN has ALT actions")
  assert_true(locked[1], "alt_action(MAIN, 3) locks")
  alt_action(MAIN, 3)
  assert_true(not locked[1], "and unlocks")
end)

test("ALT+K2 does nothing to a locked voice", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  toggle_lock(1)
  local freq = params:get("v1_freq")
  key(1, 1); tap(2); key(1, 0)
  assert_equal(params:get("v1_freq"), freq, "a locked voice is not randomized")
  assert_true(not undo_available(1), "nothing to undo")
end)

test("ALT's K2 hint reads locked for a locked voice", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  toggle_lock(1)
  local ids = { "v1_freq", "v1_grain_size", "v1_grain_pitch" }
  local before = {}
  for _, id in ipairs(ids) do before[id] = params:get(id) end
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:locked K3:unlock", "locked voice, nothing to undo")
  tap(2)
  for _, id in ipairs(ids) do assert_equal(params:get(id), before[id], id .. " unchanged by ALT+K2") end
  key(1, 0)
  -- a voice randomized and then locked, inside the undo window, still offers undo
  select_voice(2)
  key(1, 1); tap(2); tap(3); redraw()
  assert_true(undo_available(2), "voice 2 has an undo")
  assert_equal(hint_text(context), "K2:undo K3:unlock", "undo wins over locked")
  key(1, 0)
end)

-- What randomize_voice set before #557, derived here from its draws, in
-- their order: for a synth source each synthesis param but amp at
-- spec:map(random), in the voices table's pairs order; for a buffer source
-- buf_pos r, buf_rate 2 ^ (2r - 1), buf_scan r - 0.5; then grain size
-- 0.3r + 0.05 and grain pitch 2r + 0.5. Each value as its param stores it
local function randomize_voice_draws(voice_idx, seed)
  math.randomseed(seed)
  local prefix = "v" .. voice_idx .. "_"
  local drawn = {}
  local function draw(key, value)
    local spec = params:lookup_param(prefix .. key).controlspec
    drawn[prefix .. key] = spec:map(spec:unmap(value))
  end
  if voice_uses_synth(voice_idx) then
    for _, key in ipairs(local_value("voices")[voice_idx].param_order) do
      if key ~= "amp" then draw(key, params:lookup_param(prefix .. key).controlspec:map(math.random())) end
    end
  elseif voice_uses_buffer(voice_idx) then
    draw("buf_pos", math.random())
    draw("buf_rate", 2 ^ (math.random() * 2 - 1))
    draw("buf_scan", math.random() - 0.5)
  end
  draw("grain_size", math.random() * 0.3 + 0.05)
  draw("grain_pitch", math.random() * 2 + 0.5)
  return drawn
end

-- Every param's value, by id
local function all_param_values()
  local values = {}
  for _, param in ipairs(params.params) do
    if param.id and param.t ~= params.tSEPARATOR and param.t ~= params.tGROUP then values[param.id] = params:get(param.id) end
  end
  return values
end

test("MAIN's ALT+K2 acts on release and changes what randomize_voice changed before (#557)", function()
  for _, case in ipairs({ { voice = 1, source = 1, what = "resonator, synth" }, { voice = 2, source = 1, what = "fm, synth" },
    { voice = 6, source = 1, what = "karplus, synth" }, { voice = 1, source = 3, what = "buffer 2" },
    { voice = 3, source = 10, what = "input" } }) do
    local context = load_strata(); finish_startup(context)
    params:set("v" .. case.voice .. "_source", case.source)
    select_voice(case.voice)
    show_page("MAIN")
    local drawn = randomize_voice_draws(case.voice, 31)
    local before = all_param_values()
    math.randomseed(31)
    key(1, 1); key(2, 1)
    for id, value in pairs(all_param_values()) do
      assert_equal(value, before[id], case.what .. ": the press leaves " .. id)
    end
    key(2, 0); key(1, 0)
    local changed = 0
    for id, value in pairs(all_param_values()) do
      if drawn[id] then
        assert_near(value, drawn[id], 1e-9, case.what .. ": " .. id .. " takes randomize_voice's draw")
        if value ~= before[id] then changed = changed + 1 end
      else
        assert_equal(value, before[id], case.what .. ": " .. id .. " is left alone")
      end
    end
    assert_true(changed > 0, case.what .. ": the release randomized")
    assert_true(undo_available(case.voice), case.what .. ": and holds MAIN's undo")
  end
end)

test("the hint is K2:rand, K2:undo, K2:locked (#557)", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "a quick press randomizes")
  key(2, 1); redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "while K2 is down: still the quick press's")
  key(2, 0); redraw()
  assert_equal(hint_text(context), "K2:undo K3:lock", "after the randomize: undo")
  tap(3); redraw()
  assert_equal(hint_text(context), "K2:undo K3:unlock", "a locked voice's undo still runs")
  tap(2); redraw()
  assert_equal(hint_text(context), "K2:locked K3:unlock", "undone: the locked voice offers nothing")
  local before = all_param_values()
  tap(2)
  for id, value in pairs(all_param_values()) do assert_equal(value, before[id], "locked: " .. id .. " unchanged") end
  tap(3); redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "unlocked")
  -- MAIN has no hold action: a press held past 0.5 s cancels, and the hint
  -- says so from the hold time on, drawn by the frame clock (MAIN animates
  -- while ALT+K2 is held)
  key(2, 1); context.clock.run_for(0.6)
  assert_equal(hint_text(context), "K2:cancel K3:lock", "held: letting go cancels")
  key(2, 0)
  for id, value in pairs(all_param_values()) do assert_equal(value, before[id], "held: " .. id .. " unchanged") end
  assert_true(not undo_available(1), "held: no undo")
  redraw(); assert_equal(hint_text(context), "K2:rand K3:lock", "released: the quick hint is back")
  key(1, 0)
end)

-- K1 let go before K2: the release still randomizes or cancels, so the
-- hint row keeps K2's release hint, alone, until K2 comes up
test("K2's release hint stays after K1 comes up first (#557)", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  context.screen.clear(); redraw()
  local plain = hint_text(context)
  key(1, 1); key(2, 1); key(1, 0)
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:rand", "K1 up, K2 down: the quick release's hint")
  context.clock.run_for(0.6); context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:cancel", "held past the hold time: letting go cancels")
  key(2, 0); context.screen.clear(); redraw()
  assert_equal(hint_text(context), plain, "K2 up: the plain hints")
end)

test("MAIN acts on the voice selected at release; an E2 turn while ALT+K2 is held moves it (#557)", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  local function voice_values(voice_idx)
    local values = {}
    for id, value in pairs(all_param_values()) do
      if id:find("^v" .. voice_idx .. "_") then values[id] = value end
    end
    return values
  end
  key(1, 1); tap(2)                                    -- voice 1 randomized: its undo is held
  redraw(); assert_equal(hint_text(context), "K2:undo K3:lock", "voice 1 offers its undo")
  local voice_1, voice_2 = voice_values(1), voice_values(2)
  key(2, 1)
  enc(2, 1)                                            -- E2 while ALT+K2 is held
  assert_equal(local_value("selected_voice"), 2, "E2 selected voice 2")
  redraw(); assert_equal(hint_text(context), "K2:rand K3:lock", "the hint follows the voice")
  key(2, 0)
  for id, value in pairs(voice_values(1)) do assert_equal(value, voice_1[id], "voice 1 is not undone: " .. id) end
  local changed = 0
  for id, value in pairs(voice_values(2)) do if value ~= voice_2[id] then changed = changed + 1 end end
  assert_true(changed > 0, "the release randomized voice 2, selected at the release")
  assert_true(undo_available(2) and not undo_available(1), "the undo is voice 2's")
  key(1, 0)
end)

test("MAIN hints follow the voice state", function()
  local context = load_strata(); finish_startup(context)
  show_page("MAIN")
  assert_equal(hint_text(context), "K2:field K3:stop", "voice 1 runs")
  select_voice(3); redraw()
  assert_equal(hint_text(context), "K2:field K3:start", "voice 3 is stopped")
  select_voice(1)
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "ALT")
  tap(2); tap(3); redraw()
  assert_equal(hint_text(context), "K2:undo K3:unlock", "ALT, randomized and locked")
  -- the undo belongs to voice 1: voice 2 offers a randomize
  select_voice(2); redraw()
  assert_equal(hint_text(context), "K2:rand K3:lock", "another voice has no undo")
  key(1, 0); redraw()
  assert_equal(hint_text(context), "K2:field K3:stop", "ALT released")
end)

test("the arc button starts and stops the voice on MAIN", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  show_page("MAIN")
  local voices, locked = local_value("voices"), local_value("locked")
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  assert_true(not voices[1].active, "the button stops the running voice 1")
  assert_true(not locked[1], "and never locks it")
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  assert_true(voices[1].active, "the button starts it again")
end)

-- 3.8 (package 0d): each type's record holds its list name (MAIN_PARAMS is gone)
test("every voice type's list name is at most 5 characters, as its type record states (#49)", function()
  load_strata()
  assert_equal(local_value("S").constants.MAIN_PARAMS, nil, "no MAIN_PARAMS: the records hold it")
  for _, record in ipairs(local_value("S").lib.types.list()) do
    local list_name = record.list_name
    assert_true(type(list_name) == "string" and #list_name >= 1, record.key .. " has a list name")
    assert_true(#list_name <= 5, record.key .. "'s list name '" .. list_name .. "' has at most 5 characters")
  end
end)

test("MAIN follows the type", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local device = context.arc.plug(1)
  show_page("MAIN")
  params:set("v1_type", S.lib.types.record("fm").index)
  assert_equal(S.voice_list.entries[1], "1+ fm", "the list shows fm's list name")
  assert_equal(main_param_id(1), "v1_index", "E3's param is fm's main")
  assert_equal(main_param_entry(1).label, "index", "labeled so")
  local before = params:get("v1_index")
  context.arc.turn(1, 2, 200)
  assert_true(params:get("v1_index") > before, "arc ring 2 moves v1_index")
  params:set_raw("v1_index", 0.5); arc_redraw()
  local drawn = device.segments[2]
  assert_true(drawn ~= nil and math.abs(drawn.to - param_fraction("v1_index") * 2 * math.pi) < 1e-9,
    "arc ring 2 is drawn from v1_index (#839)")
end)

test("MAIN voice list fits its column for every voice, state and selection (#23)", function()
  local context = load_strata(); finish_startup(context)
  local voices = local_value("voices")
  local locked = local_value("locked")
  local states = { { active = false, locked = false }, { active = false, locked = true },
    { active = true, locked = false }, { active = true, locked = true } }
  local entries_by_state = {}
  for state_idx, state in ipairs(states) do
    for voice_idx = 1, local_value("S").constants.NUM_VOICES do
      if voices[voice_idx].active ~= state.active then toggle_voice(voice_idx) end
      if (locked[voice_idx] or false) ~= state.locked then toggle_lock(voice_idx) end
    end
    for voice_idx = 1, local_value("S").constants.NUM_VOICES do
      select_voice(voice_idx)
      show_page("MAIN")
      local where = string.format("MAIN, voice %d, active %s, locked %s", voice_idx,
        tostring(state.active), tostring(state.locked))
      assert_screen_layout(context, where)
      local voice_list = local_value("voice_list")
      local rows_drawn, selected_entry = 0, nil
      for _, entry in pairs(list_rows(context)) do
        rows_drawn = rows_drawn + 1
        if entry.level == 15 then selected_entry = entry.text end
      end
      assert_equal(rows_drawn, voice_list.num_visible, "list rows drawn (" .. where .. ")")
      assert_equal(selected_entry, voice_list.entries[voice_idx], "selected entry bright (" .. where .. ")")
    end
    entries_by_state[state_idx] = local_value("voice_list").entries
  end
  for voice_idx = 1, local_value("S").constants.NUM_VOICES do
    local stopped, stopped_locked = entries_by_state[1][voice_idx], entries_by_state[2][voice_idx]
    local running, running_locked = entries_by_state[3][voice_idx], entries_by_state[4][voice_idx]
    assert_true(stopped ~= running, "running and stopped entries differ: " .. stopped)
    assert_true(not stopped:find("[L]", 1, true) and not running:find("[L]", 1, true), "[L] only when locked")
    assert_true(stopped_locked:find("[L]", 1, true) and running_locked:find("[L]", 1, true),
      "locked entries show [L]: " .. running_locked)
    -- every entry is plain ASCII, so its width does not depend on how the
    -- norns font draws other glyphs
    for _, entry in ipairs({ stopped, stopped_locked, running, running_locked }) do
      assert_true(not entry:find("[\128-\255]"), "ASCII entry: " .. entry)
    end
  end
end)

test("MAIN fields fit at their widest values for every voice and source", function()
  local context = load_strata(); finish_startup(context)
  for _, source in ipairs({ 1, 9, 10 }) do
    for voice_idx = 1, local_value("S").constants.NUM_VOICES do
      select_voice(voice_idx)
      params:set("v" .. voice_idx .. "_source", source)
      params:set("v" .. voice_idx .. "_grain_mode", 2)
      if not local_value("locked")[voice_idx] then toggle_lock(voice_idx) end
      for _, edge in ipairs({ "min", "max" }) do
        for _, id in ipairs(main_fields(voice_idx)) do
          local min_value, max_value = param_range(id)
          params:set(id, edge == "min" and min_value or max_value)
        end
        for field = 1, 3 do
          local_value("S").main_field = field
          show_page("MAIN")
          assert_screen_layout(context, string.format("MAIN, voice %d, source %d, %s values, field %d",
            voice_idx, source, edge, field))
        end
      end
    end
  end
end)

test("main_param_id and main_param_entry's label name each voice's E3 and arc ring 2 param", function()
  local context = load_strata()
  local device = context.arc.plug(1)
  local expected = { resonator = "freq", fm = "index", folder = "fold", sub = "drift",
    pulse = "width", karplus = "decay", ring = "ratio" }
  local voices = local_value("voices")
  local _, set_selected = find_upvalue("selected_voice")
  for voice_idx = 1, local_value("S").constants.NUM_VOICES do
    local key_name = expected[voices[voice_idx].name]
    local param_id = "v" .. voice_idx .. "_" .. key_name
    assert_equal(main_param_id(voice_idx), param_id, "main param id of voice " .. voice_idx)
    assert_equal(main_param_entry(voice_idx).label, key_name, "main param label of voice " .. voice_idx)
    -- arc ring 2 adjusts it and shows it across its controlspec range,
    -- following the warp (param_fraction, as the FX and BUFFER rings)
    set_selected(voice_idx)
    local min_value, max_value = param_range(param_id)
    params:set(param_id, min_value)
    context.arc.turn(1, 2, 100)  -- enough for one step of sub's fine-scaled drift
    next_frame(context)
    local value = params:get(param_id)
    assert_true(value > min_value, "arc ring 2 raises " .. param_id)
    assert_near(device.segments[2].to, param_fraction(param_id) * math.pi * 2, 1e-9, "ring 2 shows " .. param_id)
    -- MAIN shows the label on the first field row
    redraw()
    local label = field_texts(context, 1)
    assert_equal(label and label.text, key_name, "MAIN shows the " .. key_name .. " label")
  end
  -- an exp main param: the resonator's freq at the sweep's midpoint (200 Hz
  -- on 20-2000) is drawn at half a turn, not at its linear 9 %
  set_selected(1)
  params:set("v1_freq", 20)
  for _ = 1, local_value("UI_PAGES").ARC_TICKS_PER_SWEEP / 2 do context.arc.turn(1, 2, 1) end
  next_frame(context)
  assert_near(params:get("v1_freq"), 200, 1e-6, "half a turn reaches the exp midpoint")
  assert_near(device.segments[2].to, math.pi, 1e-6, "ring 2 draws the exp midpoint at half a turn")
end)

test("buffer-sourced voices: E3, arc ring 2 and MAIN use buf_pos", function()
  local context = load_strata(); finish_startup(context)
  local device = context.arc.plug(1)
  params:set("v1_source", 3)
  params:set("v1_buf_pos", 0.5)
  local freq = params:get("v1_freq")
  enc(3, 2)
  assert_near(params:get("v1_buf_pos"), 0.52, 1e-6, "E3 moves buf_pos")
  assert_equal(params:get("v1_freq"), freq, "E3 leaves the synth freq alone")
  context.arc.turn(1, 2, 10); next_frame(context)
  assert_true(params:get("v1_buf_pos") > 0.52, "arc ring 2 moves buf_pos")
  assert_equal(params:get("v1_freq"), freq, "arc ring 2 leaves the synth freq alone")
  assert_near(device.segments[2].to, params:get("v1_buf_pos") * math.pi * 2, 1e-9, "ring 2 shows buf_pos")
  redraw()
  local label, value = field_texts(context, 1)
  assert_equal(label and label.text, "pos", "MAIN label")
  assert_equal(value and value.text, string.format("%.2f", params:get("v1_buf_pos")), "MAIN value")
end)

test("MAIN layout holds for buffer- and input-sourced voices", function()
  local context = load_strata(); finish_startup(context)
  local _, set_selected = find_upvalue("selected_voice")
  for _, source in ipairs({ 9, 10 }) do
    for voice_idx = 1, local_value("S").constants.NUM_VOICES do
      set_selected(voice_idx)
      params:set("v" .. voice_idx .. "_source", source)
      params:set("v" .. voice_idx .. "_buf_pos", 1)
      params:set("v" .. voice_idx .. "_grain_mode", 2)
      if not local_value("locked")[voice_idx] then toggle_lock(voice_idx) end
      show_page("MAIN")
      assert_screen_layout(context, "MAIN, voice " .. voice_idx .. " source " .. source)
    end
  end
end)

test("E1 selects pages; MAIN keeps its encoder and key mappings", function()
  local context = load_strata(); finish_startup(context)
  assert_equal(local_value("ui_page"), 1)
  local density = params:get("master_density")
  enc(1, 1); assert_equal(local_value("ui_page"), 2)
  assert_equal(params:get("master_density"), density, "E1 no longer changes density")
  enc(1, 10); assert_equal(local_value("ui_page"), #h.PAGE_TITLES, "E1 stops at the last page")
  enc(1, -10); assert_equal(local_value("ui_page"), 1)
  enc(2, 1); assert_equal(local_value("selected_voice"), 2)
  local before = params:get(main_param_id(2)); enc(3, 1)
  assert_true(params:get(main_param_id(2)) ~= before, "E3 moves the main param on MAIN")
  key(3, 1); assert_true(not local_value("voices")[2].active, "K3 stops a running voice on MAIN")
  assert_true(not local_value("locked")[2], "K3 does not lock")
end)

test("MAIN K3 and the arc button reach the screen and arc on the next frame (#11)", function()
  local context = load_strata(); finish_startup(context)
  local arc_hardware = context.arc.plug(1)
  show_page("MAIN")
  assert_drawn_on_next_frame(context, arc_hardware, "K3 on MAIN", function() key(3, 1); key(3, 0) end)
  assert_true(screen_shows(context, "OFF"), "K3 stopped voice 1")
  assert_drawn_on_next_frame(context, arc_hardware, "ALT+K3 on MAIN", function()
    key(1, 1); key(3, 1); key(3, 0); key(1, 0)
  end)
  assert_true(screen_shows(context, "[L]"), "ALT+K3 locked voice 1")
  assert_drawn_on_next_frame(context, arc_hardware, "arc button", function()
    context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  end)
  assert_true(screen_shows(context, "ON"), "the arc button started voice 1")
end)

test("MAIN acts once per K3 press; the release does nothing", function()
  local context = load_strata(); finish_startup(context)
  select_voice(2)
  show_page("MAIN")
  key(3, 1); assert_true(not local_value("voices")[2].active, "K3 press stops on MAIN")
  key(3, 0); assert_true(not local_value("voices")[2].active, "K3 release does not restart")
end)

test("MAIN's layout states cover every voice locked, running, triggered and frozen", function()
  load_strata()
  local S = local_value("S")
  local states = S.registry.pages[S.constants.UI_PAGES.index.MAIN].layout_states
  assert_true(type(states) == "table" and #states >= 1, "MAIN lists layout states")
  local context = load_strata(); finish_startup(context)
  S = local_value("S")
  show_page("MAIN")
  S.registry.pages[S.constants.UI_PAGES.index.MAIN].layout_states[1].setup(context)
  for voice_idx = 1, S.constants.NUM_VOICES do
    assert_true(S.voices[voice_idx].active and S.locked[voice_idx], "voice " .. voice_idx .. " running and locked")
    assert_equal(params:get("v" .. voice_idx .. "_grain_mode"), 2, "voice " .. voice_idx .. " triggered")
    assert_true(S.lib.freeze.is_frozen(voice_idx), "voice " .. voice_idx .. " frozen")
  end
  assert_equal(S.main_field, 3, "the cursor on field 3")
end)

test("MAIN shows [F] after [L] and [T] for a frozen voice", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  show_page("MAIN")
  local function states()
    local row = {}
    for _, entry in ipairs(texts_on_row(context, 26)) do if entry.x >= 65 then row[#row + 1] = entry end end
    return row
  end
  local function state_text()
    local words = {}
    for _, entry in ipairs(states()) do words[#words + 1] = entry.text end
    return table.concat(words, " ")
  end
  assert_equal(state_text(), "ON", "not frozen: no [F]")
  params:set("v1_freeze", 1); redraw()
  assert_equal(state_text(), "ON [F]", "frozen")
  toggle_lock(1); params:set("v1_grain_mode", 2); redraw()
  assert_equal(state_text(), "ON [L] [T] [F]", "locked, triggered and frozen, in that order")
  local row = states()
  local _, right = text_span(row[#row])
  assert_true(right <= 128, "[F] ends by x 127 (ends at " .. right .. ")")
  assert_screen_layout(context, "MAIN with ON [L] [T] [F]")
  -- a stopped voice too
  toggle_voice(1); redraw()
  assert_equal(state_text(), "OFF [L] [T] [F]", "stopped, locked, triggered and frozen")
  assert_screen_layout(context, "MAIN with OFF [L] [T] [F]")
  -- [F] is not in the voice list
  for _, entry in ipairs(context.screen.texts) do
    if entry.x < 62 then assert_true(not entry.text:find("[F]", 1, true), "the list has no [F]: " .. entry.text) end
  end
  -- unfreezing removes it
  params:set("v1_freeze", 0); redraw()
  assert_equal(state_text(), "OFF [L] [T]")
  assert_true(S.lib.freeze ~= nil)
end)

-- 3.4 (package 2a, design §10, §10.2): "~" after the selected voice's name
-- on y 18 while the engine's modulation moves it: an engine-run LFO that
-- is on, scatter, or a routing of the matrix
test("MAIN marks a voice an engine LFO, scatter or a routing moves", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  show_page("MAIN")
  select_voice(1)
  local function name_row()
    local name, mark
    for _, entry in ipairs(texts_on_row(context, 18)) do
      if entry.x == 65 then name = entry end
      if entry.text == "~" then mark = entry end
    end
    return name, mark
  end
  local function marked(where)
    redraw()
    local name, mark = name_row()
    if mark then
      local _, name_right = text_span(name)
      assert_equal(mark.x, name_right, where .. ": the mark right after the name")
      local source
      for _, entry in ipairs(texts_on_row(context, 18)) do
        if entry.x == 127 and entry.align == "right" then source = entry end
      end
      -- a box ends a blank column after its ink (#1377): from the mark's
      -- ink to the source's, a word space's 5 blank pixels, as from the
      -- name's (#1377 review: name_gap 4 and the box's blank column)
      local _, mark_right = text_span(mark)
      local source_left = text_span(source)
      assert_true(source_left - (mark_right - 1) >= 5, where .. ": 5 px from the mark to the source (" .. mark_right
        .. " and " .. source_left .. ")")
      assert_screen_layout(context, where)
    end
    return mark ~= nil
  end
  assert_true(not marked("nothing moves voice 1"), "no mark")
  -- an engine-run LFO, while it is on
  local function destination_labeled(label)
    for index, destination in ipairs(S.LFO_DESTINATIONS) do
      if destination.label == label then return index end
    end
  end
  local_value("S").lib.matrix.set_home(1, local_value("S").lib.lfos.destination_id(destination_labeled("v1 pitch")))
  params:set("strata_lfo1_depth", 25)
  assert_true(not marked("an engine LFO that is off"), "off: no mark")
  params:set("strata_lfo1", 1)
  assert_true(marked("an engine LFO on v1 pitch"), "an engine LFO on the voice")
  select_voice(2)
  assert_true(not marked("voice 2"), "not another voice")
  select_voice(1)
  local_value("S").lib.matrix.set_home(1, local_value("S").lib.lfos.destination_id(destination_labeled("v1 main")))
  assert_true(marked("an LFO in Lua"), "an LFO Lua runs on the voice's main moves it too (#881)")
  params:set("strata_lfo1", 0)
  -- scatter, on an unlocked voice
  params:set("scatter", 1)
  assert_true(marked("scatter"), "scatter moves it")
  toggle_lock(1)
  assert_true(not marked("scatter, voice locked"), "scatter leaves a locked voice alone")
  toggle_lock(1)
  params:set("scatter", 0)
  -- a routing of the matrix
  S.lib.matrix.set_routing(2, "lfo1", "v2_grain_size"); params:set("matrix_2_depth", 30)
  assert_true(not marked("a routing to voice 2"), "a routing to another voice")
  S.lib.matrix.set_routing(2, "lfo1", "v1_grain_size")
  assert_true(marked("a routing to v1 size"), "a routing to the voice")
  params:set("matrix_2", 0)
  assert_true(not marked("the routing off"), "an off routing moves nothing")
  -- the name gives way to the mark: the longest name with the widest source
  params:set("matrix_2", 1)
  params:set("v1_source", S.constants.SOURCE_SYNTH + S.constants.NUM_BUFFERS)
  assert_true(marked("the widest source"), "the mark with buf 8")
end)

-- Where an LFO plays is the LFO module's own answer (S.lib.lfos.place),
-- which the matrix's status of its home reads (#881, #926), so MAIN's mark
-- and the LFOs' engine sends cannot disagree
test("MAIN's mark reads whether an LFO plays from the LFO module's place", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  show_page("MAIN")
  select_voice(1)
  for _, destination in ipairs(S.LFO_DESTINATIONS) do
    if destination.label == "v1 pitch" then local_value("S").lib.matrix.set_home(2, destination.key) end
  end
  assert_equal(S.lib.lfos.place(2), "off", "LFO 2 is off")
  local real = S.lib.lfos.place
  S.lib.lfos.place = function(n) if n == 2 then return "engine" end return real(n) end
  redraw()
  assert_true(screen_shows(context, "~"), "the mark follows the module's answer")
  S.lib.lfos.place = real
  redraw()
  assert_true(not screen_shows(context, "~"))
end)


-- 3.5 (design 9.1): a voice holding two or more notes shows the count
-- after its entry. S.lib.notes calls update_voice_list() when the count
-- changes
local function held_note(key, pitch)
  return { owner = "midi", key = key, pitch = pitch, velocity = 0.5, park = true, set_own = function() end }
end

test("a voice holding two or more notes shows the count", function()
  local context = load_strata(); finish_startup(context)  -- voices 1 and 2 run
  local S = local_value("S")
  local notes = S.lib.notes
  assert_equal(local_value("voice_list").entries[1], "1+ reso", "no note held")
  assert_equal(notes.play(1, held_note(1, 60)), 1, "the own note")
  assert_equal(notes.held(1), 1)
  assert_equal(local_value("voice_list").entries[1], "1+ reso", "one note: no count")
  notes.play(1, held_note(2, 64)); notes.play(1, held_note(3, 67))
  assert_equal(notes.held(1), 3, "two extra notes")
  assert_equal(local_value("voice_list").entries[1], "1+ reso 3", "three notes: the count")
  assert_equal(local_value("voice_list").entries[2], "2+ fm", "another voice holds none")
  notes.release(1, "midi", 3)
  assert_equal(local_value("voice_list").entries[1], "1+ reso 2", "two notes")
  notes.release(1, "midi", 2)
  assert_equal(local_value("voice_list").entries[1], "1+ reso", "the own note alone: no count")
  show_page("MAIN")
  assert_screen_layout(context, "MAIN with a count")
end)

-- The pool cannot give every voice eight notes (16 extra notes at most), so
-- the widest entries stand in the count
test("the widest entries with a count end by x 60: every voice running, muted, locked and holding eight", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  S.lib.notes.held = function() return S.constants.NOTE_SLOTS end
  for voice_idx = 1, S.constants.NUM_VOICES do
    if not S.voices[voice_idx].active then toggle_voice(voice_idx) end
    if not S.locked[voice_idx] then toggle_lock(voice_idx) end
    params:set("v" .. voice_idx .. "_mute", 1)
  end
  local entries = local_value("voice_list").entries
  assert_equal(entries[5], "5m pulse [L] 8", "the widest entry")
  for _, entry in ipairs(entries) do
    assert_true(h.text_width(entry) <= 60, "'" .. entry .. "' ends by x 60")
  end
  for voice_idx = 1, S.constants.NUM_VOICES do
    select_voice(voice_idx)
    show_page("MAIN")
    assert_screen_layout(context, "MAIN, eight notes on every voice, voice " .. voice_idx)
  end
end)

test("MAIN's layout states hold every voice's widest entry with a count", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local state
  for _, entry in ipairs(S.registry.pages[S.constants.UI_PAGES.index.MAIN].layout_states) do
    if entry.name == "every voice holding eight notes, muted and locked" then state = entry end
  end
  assert_true(state ~= nil, "the layout state")
  show_page("MAIN")
  state.setup(context)
  assert_equal(local_value("voice_list").entries[5], "5m pulse [L] 8", "the widest entry")
  for voice_idx = 1, S.constants.NUM_VOICES do
    assert_true(local_value("voice_list").entries[voice_idx]:find(" 8$") ~= nil, "voice " .. voice_idx .. " shows 8")
  end
end)

-- 3.8 (package 1d, design §12): a voice on a voice source shows v<j> where
-- a buffer voice shows its slot, and an input voice's fields
test("MAIN shows v2 and grain size for a voice on voice 2", function()
  local context = load_strata(); finish_startup(context)
  local C = local_value("S").constants
  params:set("v1_source", C.SOURCE_VOICE_FIRST + 1)
  redraw()
  assert_true(screen_shows(context, "v2"), "the read voice")
  assert_true(not screen_shows(context, "voice 2"), "never the option's long name")
  assert_equal(main_param_id(1), "v1_grain_size", "the main param is grain size")
  assert_equal(table.concat(main_fields(1), ","), "v1_grain_size,v1_grain_density,v1_grain_pitch", "an input voice's fields")
  local label, value = field_texts(context, 1)
  assert_equal(label and label.text, "size")
  assert_equal(value and value.text, string.format("%.2f s", params:get("v1_grain_size")))
end)


-- #881 (3.9, package 5d): an LFO homed on a voice's param that Lua runs
-- (density) moves the voice as an R routing to it does, so MAIN marks it
test("MAIN shows ~ for an LFO homed on the voice's Lua-run param", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  show_page("MAIN")
  select_voice(1)
  S.lib.matrix.set_home(3, "v1_grain_density")
  params:set("strata_lfo3_depth", 40)
  redraw()
  assert_true(not screen_shows(context, "~"), "the LFO off: no mark")
  params:set("strata_lfo3", 1)
  redraw()
  assert_true(screen_shows(context, "~"), "an LFO in Lua on v1 dens")
  params:set("strata_lfo3_depth", 0)
  redraw()
  assert_true(not screen_shows(context, "~"), "at depth 0: no mark")
  assert_screen_layout(context, "a Lua LFO's mark")
end)

-- #918: a stopped voice that is silenced (muted, or another is soloed)
-- shows x, so the list says which stopped voices would start silent
test("a stopped, muted voice's row shows its mute", function()
  local context = load_strata(); finish_startup(context)  -- voices 1 and 2 run
  params:set("v3_mute", 1)
  assert_equal(local_value("voice_list").entries[3], "3x fold", "a stopped muted voice")
  params:set("v3_mute", 0)
  assert_equal(local_value("voice_list").entries[3], "3- fold", "unmuted: -")
  params:set("v2_solo", 1)
  assert_equal(local_value("voice_list").entries[3], "3x fold", "silenced by another's solo")
  params:set("v3_solo", 1)
  assert_equal(local_value("voice_list").entries[3], "3- fold", "a stopped soloed voice is not silenced")
  assert_true(context ~= nil)
end)


-- #881, fix round 1: MAIN's ~ resolves each LFO home in the matrix's
-- affects, which contains each one: a destination that raises prints once
-- and the rest of MAIN still draws
test("a raising home destination leaves MAIN's other columns drawn", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  show_page("MAIN")
  select_voice(1)
  local entry
  for _, destination in ipairs(S.LFO_DESTINATIONS) do
    if destination.key == "v1_grain_density" then entry = destination end
  end
  S.lib.matrix.set_home(3, "v1_grain_density")
  params:set("strata_lfo3_depth", 40)
  params:set("strata_lfo3", 1)
  local real = entry.resolve
  entry.resolve = function() error("home boom") end
  local ok, problem = pcall(function()
    context.printed = {}
    redraw()
    -- RESONATO without the mark (#1377: its ink ends a pixel before its room)
    assert_true(screen_shows(context, "RESONAT") or screen_shows(context, "RESONATO"), "the voice's name is drawn")
    local label, value = field_texts(context, 1)
    assert_true(label ~= nil and value ~= nil, "the first field is drawn")
    assert_equal(#list_rows(context), 4, "the voice list is drawn")
  end)
  entry.resolve = real
  if not ok then error(problem, 0) end
  h.claim_script_errors(context, 1, "strata: matrix home 3 (affects) failed: ", "home boom")
end)


-- #1025: a field whose param a step lock or a step's note holds (a base
-- override, S.lib.engine_sync.is_overridden) shows the step lock's tag in
-- its label's place, at the field's level; the value is the stored one,
-- drawn whole

-- Field `field`'s tag entry (the text in the label's place when it is the
-- tag), or nil; and the field's value entry
local function field_tag(context, S, field)
  redraw()
  local label, value = field_texts(context, field)
  assert_true(label and value, "field " .. field .. " is drawn")
  local tag = S.lib.pages_main.LAYOUT.step_lock_tag
  return label.text == tag and label or nil, value
end

local function started_main(source)
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  if source then params:set("v1_source", source) end
  show_page("MAIN")
  select_voice(1)
  return context, S
end

test("MAIN marks a field while a step lock holds its param, and the mark goes when the lock ends (#1025)", function()
  local context, S = started_main()
  local tag = S.lib.pages_main.LAYOUT.step_lock_tag
  assert_true(type(tag) == "string" and tag:match("^%[.+%]$"), "the mark is a [BRACKETS] tag")
  S.buffers[1].seconds = 8
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  params:set("v1_buf_pos", 0.5)
  local seq, pages = S.lib.sequencer, S.constants.UI_PAGES
  S.patterns[1][1] = 15; S.patterns[1][2] = 15
  seq.set_step_attr(1, 1, "pos", 0.25)
  S.main_field = 1
  local marked, value = field_tag(context, S, 1)
  assert_true(not marked, "no step lock: no mark")
  assert_equal(field_texts(context, 1).text, "pos", "the label")
  pattern_clock_start()
  assert_true(S.lib.engine_sync.is_overridden("v1_buf_pos"), "step 1's pos lock holds buf_pos")
  marked, value = field_tag(context, S, 1)
  assert_true(marked, "step 1's pos lock marks field 1")
  assert_equal(marked.x, LABEL_X, "the tag in the label's place")
  assert_equal(marked.level, 15, "on the cursor: the cursor's level")
  assert_equal(value.text, string.format("%.2f", 0.5), "the value is the stored one, not the lock's")
  assert_equal(value.level, 15, "the value keeps the cursor's level")
  S.main_field = 2
  marked, value = field_tag(context, S, 1)
  assert_true(marked, "still marked off the cursor")
  assert_equal(marked.level, 4, "off the cursor: the field's level, 4")
  assert_equal(value.level, 4, "the value keeps its level")
  assert_true(not field_tag(context, S, 2), "grain size: no lock, no mark")
  pages.screen_dirty = false
  context.clock.advance_until(S.pattern_clocks[1])  -- step 2, plain: the lock ends
  assert_equal(seq.sounding_step(1), 2, "step 2 played")
  assert_true(pages.screen_dirty, "the lock's end asks the screen to redraw")
  assert_true(not field_tag(context, S, 1), "the mark goes when the lock ends")
  assert_equal(field_texts(context, 1).text, "pos", "the label is back")
  -- a replaced pattern ends it (S.lib.sequencer.replace_pattern)
  pattern_clock_stop()
  pattern_clock_start()
  assert_true(field_tag(context, S, 1), "playing again: marked")
  pages.screen_dirty = false
  seq.replace_pattern(1, {15})
  assert_true(pages.screen_dirty, "the replacement's end of the lock asks the screen to redraw")
  assert_true(not field_tag(context, S, 1), "a replaced pattern ends the lock and its mark")
  pattern_clock_stop()
  -- a length that leaves the locked step out ends it
  clear_pattern(1)
  seq.set_step_attr(1, 1, "pos", nil)
  S.patterns[1][5] = 15
  seq.set_step_attr(1, 5, "pos", 0.25)
  pattern_clock_start()
  for _ = 1, 4 do context.clock.advance_until(S.pattern_clocks[1]) end
  assert_equal(seq.sounding_step(1), 5, "step 5 played")
  assert_true(field_tag(context, S, 1), "step 5's pos lock: marked")
  pages.screen_dirty = false
  params:set("v1_seq_length", 4)
  assert_true(pages.screen_dirty, "the shorter length's end of the lock asks the screen to redraw")
  assert_true(not field_tag(context, S, 1), "a length below the locked step ends the lock and its mark")
  pattern_clock_stop()
end)

test("MAIN marks every field a lock holds and no other (#1025)", function()
  local context, S = started_main()
  local seq = S.lib.sequencer
  assert_equal(main_param_id(1), "v1_freq", "voice 1 is a resonator: field 1 is freq")
  S.patterns[1][1] = 15
  seq.set_step_attr(1, 1, "notes", {0})
  seq.set_step_attr(1, 1, "size", 0.3)
  pattern_clock_start()
  assert_true(S.lib.engine_sync.is_overridden("v1_freq"), "the step's note holds freq")
  local freq_tag, freq_value = field_tag(context, S, 1)
  assert_true(freq_tag, "the step's note marks freq (field 1)")
  assert_equal(freq_value.text, string.format("%.0f Hz", params:get("v1_freq")), "freq shows the stored value")
  local size_tag, size_value = field_tag(context, S, 2)
  assert_true(size_tag, "the size lock marks size (field 2)")
  assert_equal(size_value.text, string.format("%.2f s", params:get("v1_grain_size")), "size shows the stored value")
  assert_true(not field_tag(context, S, 3), "dens: no lock holds it, no mark")
  pattern_clock_stop()
  -- an input voice's pitch lock marks its third field
  context, S = started_main(S.constants.SOURCE_INPUT)
  seq = S.lib.sequencer
  S.patterns[1][1] = 15
  seq.set_step_attr(1, 1, "pitch", 2)
  pattern_clock_start()
  assert_true(S.lib.engine_sync.is_overridden("v1_grain_pitch"), "the pitch lock holds grain pitch")
  assert_true(not field_tag(context, S, 1), "size: no lock, no mark")
  assert_true(not field_tag(context, S, 2), "dens: no mark")
  local pitch_tag, pitch_value = field_tag(context, S, 3)
  assert_true(pitch_tag, "the pitch lock marks pitch (field 3)")
  assert_equal(pitch_value.text, string.format("%.2fx", params:get("v1_grain_pitch")), "pitch shows the stored value")
  pattern_clock_stop()
end)

-- The controller's ruling on #1025 (way (b)): the tag takes the label's
-- place, so a held field's widest value (each held param at its minimum
-- and maximum, on every source, with the cursor on every field) is drawn
-- whole. The MAIN fields a lock or a step's note can hold (the sequencer's
-- lock params and a synth voice's note param; buf_rate is never a field)
local HELD_KEYS = { freq = "%.0f Hz", buf_pos = "%.2f", grain_size = "%.2f s", grain_pitch = "%.2fx" }

test("MAIN draws a held field's widest value whole beside the tag (#1025)", function()
  for _, source in ipairs({ "synth", "buffer", "input" }) do
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    local option = ({ synth = S.constants.SOURCE_SYNTH, buffer = S.constants.SOURCE_SYNTH + 1,
      input = S.constants.SOURCE_INPUT })[source]
    params:set("v1_source", option)
    show_page("MAIN")
    select_voice(1)
    local fields = main_fields(1)
    local held = 0
    for _, edge in ipairs({ "min", "max" }) do
      for _, id in ipairs(fields) do
        local min_value, max_value = param_range(id)
        params:set(id, edge == "min" and min_value or max_value)
        if HELD_KEYS[id:match("^v%d+_(.*)$")] then S.lib.engine_sync.set_base_override(id, params:get(id)) end
      end
      for cursor = 1, S.lib.pages_main.LAYOUT.field_count do
        S.main_field = cursor
        for field, id in ipairs(fields) do
          local format = HELD_KEYS[id:match("^v%d+_(.*)$")]
          local marked, value = field_tag(context, S, field)
          local where = string.format("%s, %s values, cursor %d, field %d", source, edge, cursor, field)
          assert_equal(marked ~= nil, format ~= nil, where .. ": marked exactly while held")
          if format then
            held = held + 1
            assert_equal(value.text, string.format(format, params:get(id)), where .. ": the value whole")
          end
        end
        assert_screen_layout(context, string.format("MAIN held, %s, %s values, cursor %d", source, edge, cursor))
      end
    end
    assert_true(held > 0, source .. ": some field is held")
  end
end)

-- #1025's layout states: each held field drawn with the tag and its value
-- whole, at both levels, for the layout tests and the page renders
test("MAIN's step lock layout states draw the tag on every held field they show (#1025)", function()
  local cases = {
    ["step locks at their widest values, resonator"] = { held = { 1, 2 }, free = 3, cursor = 1, values = { "2000 Hz", "0.02 s" } },
    ["step locks at their widest values, input source"] = { held = { 1, 3 }, free = 2, cursor = 3, values = { "0.02 s", "0.25x" } },
  }
  for state_name, case in pairs(cases) do
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    show_page("MAIN")
    local found
    for _, state in ipairs(S.registry.pages[S.constants.UI_PAGES.index.MAIN].layout_states) do
      if state.name == state_name then found = state end
    end
    assert_true(found, "a layout state " .. state_name)
    found.setup(context)
    assert_equal(S.main_field, case.cursor, state_name .. ": the cursor")
    for k, field in ipairs(case.held) do
      local marked, value = field_tag(context, S, field)
      assert_true(marked, state_name .. ": field " .. field .. " carries the tag")
      assert_equal(marked.level, field == case.cursor and 15 or 4, state_name .. ": field " .. field .. "'s level")
      assert_equal(value.text, case.values[k], state_name .. ": field " .. field .. "'s widest value whole")
    end
    assert_true(not field_tag(context, S, case.free), state_name .. ": dens is not marked")
    assert_screen_layout(context, state_name)
  end
end)

end
