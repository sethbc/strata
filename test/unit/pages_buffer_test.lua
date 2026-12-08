-- test/unit/pages_buffer_test.lua
-- The BUFFER page (lib/pages/buffer.lua): the slot and field cursors, its
-- rows, keys, flashes, the input meter and the file selector
-- Run alone: lua test/run.lua pages_buffer

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, find_upvalue, local_value, next_frame = h.load_strata, h.find_upvalue, h.local_value, h.next_frame
local finish_startup, text_span, PAGE_TITLES, HINT_ROW_Y = h.finish_startup, h.text_span, h.PAGE_TITLES, h.HINT_ROW_Y
local TEXT_HEIGHT, show_page, assert_screen_layout, count_screen_draws = h.TEXT_HEIGHT, h.show_page, h.assert_screen_layout, h.count_screen_draws
local tap, hint_text, texts_on_row = h.tap, h.hint_text, h.texts_on_row

-- The header's page dots (lib/ui/header.lua): its 2x2 rects above y 9
local function page_dots(context)
  local dots = {}
  for _, rect in ipairs(context.screen.rects) do
    if rect.y + rect.h <= 9 and rect.w == 2 and rect.h == 2 then table.insert(dots, rect) end
  end
  return dots
end

-- ALT (K1 held) around a call
local function with_alt(fn)
  key(1, 1); fn(); key(1, 0)
end

-- The slot rows drawn: slot number -> the row's y (the slot numbers at
-- BUFFER_PAGE.slot_x, between the header and the hint row)
local function slot_rows(context)
  local page = local_value("BUFFER_PAGE")
  local rows = {}
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == page.slot_x and entry.align == "left" and entry.y > 8 and entry.y < HINT_ROW_Y then
      rows[tonumber(entry.text)] = entry.y
    end
  end
  return rows
end

-- The right column's strings on row y, left to right, joined by spaces
local function slot_row_text(context, y)
  local page = local_value("BUFFER_PAGE")
  local parts = {}
  for _, entry in ipairs(texts_on_row(context, y)) do
    if select(1, text_span(entry)) >= page.slot_x then table.insert(parts, entry.text) end
  end
  return table.concat(parts, " ")
end

-- The left column's visible field rows, top to bottom: {label, value,
-- level, cursor, y}. A label may be cut to fit beside a wide value (the
-- layout estimate is wider than the norns font), so field_named matches a
-- label by its start
local function field_rows(context)
  local page = local_value("BUFFER_PAGE")
  local rows = {}
  for index = 1, page.field_visible do
    local y = page.field_first_y + (index - 1) * page.field_spacing
    local row = { y = y }
    for _, entry in ipairs(texts_on_row(context, y)) do
      if entry.x < page.divider_x then
        if entry.text == ">" then row.cursor = true
        elseif entry.x == page.label_x and entry.align == "left" then row.label = entry.text; row.level = entry.level
        elseif entry.align == "right" then row.value = entry.text end
      end
    end
    if row.label then table.insert(rows, row) end
  end
  return rows
end

local function field_named(context, label)
  for _, row in ipairs(field_rows(context)) do
    if #row.label >= 2 and label:sub(1, #row.label) == row.label then return row end
  end
  return {}
end

local function field_labels(context)
  local labels = {}
  for _, row in ipairs(field_rows(context)) do table.insert(labels, row.label) end
  return table.concat(labels, " ")
end

-- Move the field cursor to field n (1-based) with ALT+E2
local function to_field(n)
  key(1, 1); enc(2, -20); enc(2, n - 1); key(1, 0)
end

-- The input meter's segments: the count drawn at the lit level and the
-- segment index drawn at the peak level (nil when none)
local function meter_state(context)
  local page = local_value("BUFFER_PAGE")
  local lit, peak, segments = 0, nil, 0
  for _, rect in ipairs(context.screen.rects) do
    if rect.y == page.meter_y - page.segment_height and rect.w == page.segment_width and rect.filled then
      segments = segments + 1
      local index = (rect.x - page.meter_x) / (page.segment_width + page.segment_gap) + 1
      if rect.level == page.meter_on_level then lit = lit + 1 end
      if rect.level == page.meter_peak_level then peak = index end
    end
  end
  return lit, peak, segments
end

test("E2 picks a slot and leaves the selected voice", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local cursor = local_value("buffer_page")
  assert_equal(cursor.slot, 1, "the slot cursor starts on slot 1")
  assert_equal(cursor.field, 1, "the field cursor starts on the source")
  enc(2, 2)
  assert_equal(cursor.slot, 3, "E2 moves the slot cursor")
  assert_equal(local_value("selected_voice"), 1, "and leaves the selected voice")
  enc(2, 20); assert_equal(cursor.slot, 8, "it stops at slot 8")
  enc(2, -20); assert_equal(cursor.slot, 1, "and at slot 1")
  -- the cursor stays where it was across pages
  enc(2, 4); show_page("MAIN"); enc(2, 2); show_page("BUFFER")
  assert_equal(cursor.slot, 5, "the slot cursor stays across a page change")
  assert_equal(local_value("selected_voice"), 3, "MAIN's E2 still picks the voice BUFFER shows")
  redraw()
  assert_equal(field_rows(context)[1].label, "v3", "the first field names the selected voice")
end)

test("ALT+E2 moves the field cursor and E3 edits that field", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local cursor = local_value("buffer_page")
  local _, set_selected = find_upvalue("selected_voice")
  set_selected(4)
  -- field 1: the selected voice's source
  enc(3, 2); assert_equal(params:get("v4_source"), 3, "E3 on field 1 steps v<sel>_source")
  assert_equal(cursor.slot, 1, "E3 leaves the slot cursor")
  redraw()
  local source, record_source = field_named(context, "v4"), field_named(context, "rec")
  assert_equal(source.value, "buf 2", "the source field shows the voice's source")
  assert_true(source.cursor, "the cursor marks the source field")
  assert_equal(source.level, 15, "the field under the cursor is bright")
  assert_equal(record_source.level, 4, "the others dim")
  -- ALT+E2 moves the field cursor, not the slot cursor
  with_alt(function() enc(2, 2) end)
  assert_equal(cursor.field, 3, "ALT+E2 moves to field 3")
  assert_equal(cursor.slot, 1, "and leaves the slot cursor")
  -- field 3: record_duration
  local duration = params:get("record_duration")
  enc(3, 2); assert_true(params:get("record_duration") > duration, "E3 on field 3 sets the duration")
  redraw()
  assert_true(field_named(context, "dur").cursor and not field_named(context, "v4").cursor, "the cursor marks the duration")
  assert_equal(field_named(context, "dur").value, string.format("%.1fs", params:get("record_duration")))
  -- field 4: record_level
  with_alt(function() enc(2, 1) end)
  assert_equal(cursor.field, 4)
  params:set("record_level", 1)
  enc(3, -10); assert_near(params:get("record_level"), 0.8, 1e-6, "E3 on field 4 sets the record level")
  -- ALT+E3 is fine adjustment: a tenth as far
  with_alt(function() enc(3, 10) end)
  assert_near(params:get("record_level"), 0.82, 1e-6, "ALT+E3 moves a tenth as far")
  redraw()
  assert_equal(field_named(context, "lvl").value, string.format("%.2f", params:get("record_level")))
  with_alt(function() enc(2, 20) end)
  assert_equal(cursor.field, 12, "the field cursor stops at field 12, the slices")
  with_alt(function() enc(2, -20) end)
  assert_equal(cursor.field, 1, "and at field 1")
  assert_equal(params:get("v4_source"), 3, "the source was left alone meanwhile")
end)

test("K3 records into the slot under the cursor whatever the voices use", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local buffers = local_value("buffers")
  for voice = 1, local_value("S").constants.NUM_VOICES do assert_equal(params:get("v" .. voice .. "_source"), 1, "voice " .. voice .. " on its synth") end
  enc(2, 2)
  context.clear_engine_calls()
  tap(3)
  assert_true(buffers[3].recording, "K3 records into slot 3")
  assert_equal(context.calls_named("recordBufferRequest")[1].args[1], 2, "engine slot 2")
  tap(3)
  assert_equal(#context.calls_named("stopRecord"), 1, "K3 again stops early")
  -- a voice reading another slot changes nothing
  params:set("v1_source", 6)  -- buf 5
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 0, 5))
  enc(2, 3); context.clear_engine_calls(); tap(3)
  assert_equal(context.calls_named("recordBufferRequest")[1].args[1], 5, "slot 6, the cursor's, not the voice's 5")
  -- the arc's button records or stops the cursor slot, as K3 does
  local arc_device = context.arc.plug(1)
  assert_true(arc_device ~= nil)
  context.clear_engine_calls()
  context.arc.push(1, 1, 1)
  assert_equal(#context.calls_named("stopRecord"), 1, "the arc button stops the cursor slot's recording")
  assert_equal(context.calls_named("stopRecord")[1].args[1], 5)
end)

test("K2 released loads into the cursor slot", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  enc(2, 3)  -- slot 4; every voice still on its synth
  context.clear_engine_calls(); context.fileselect.last = nil
  key(2, 1)
  assert_equal(context.fileselect.last, nil, "K2's press opens nothing")
  key(2, 0)
  assert_true(context.fileselect.last ~= nil, "K2's release opens the file browser")
  assert_equal(context.fileselect.last.folder, _path.audio, "in the audio folder")
  context.fileselect.close("/tmp/b.wav")
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "the choice loads")
  assert_equal(loads[1].args[1], 3, "into slot 4 (engine slot 3)")
  assert_equal(params:get("buf4_file"), "/tmp/b.wav")
  assert_equal(local_value("S").lib.files.last_folder, "/tmp/", "the chosen file's folder is the next random folder")
  -- a canceled choice loads nothing
  tap(2); context.clear_engine_calls()
  context.fileselect.close()
  assert_equal(#context.calls_named("loadBuffer"), 0, "cancel loads nothing")
  -- K3 while K2 is held records and does not stop K2's release opening the browser
  context.fileselect.last = nil
  key(2, 1); tap(3); key(2, 0)
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "K3 with K2 held records")
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "and saves nothing (ALT+K3 saves)")
  assert_true(context.fileselect.last ~= nil, "K2's release still opens the browser")
  context.fileselect.close()
end)

test("ALT+K2's random file never opens the file browser", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  local randoms = {}
  S.lib.files.random_into = function(slot) table.insert(randoms, slot); return true end
  enc(2, 1)   -- slot 2
  context.clear_engine_calls(); context.fileselect.last = nil
  -- K1 down, K2 down, K1 up, K2 up
  key(1, 1); key(2, 1); key(1, 0); key(2, 0)
  assert_equal(table.concat(randoms, " "), "2", "ALT+K2 loads a random file into the cursor slot")
  assert_equal(#context.calls_named("clearBuffer"), 0, "and clears nothing")
  assert_equal(context.fileselect.last, nil, "the ALT press's release opened no file browser")
  assert_true(not local_value("BUFFER_PAGE").file_selector_open, "and the page still shows")
  -- K2 down, K1 up and down meanwhile: still no browser
  key(1, 1); key(2, 1); key(2, 0); key(1, 0)
  assert_equal(table.concat(randoms, " "), "2 2", "a second ALT+K2 loads again")
  assert_equal(context.fileselect.last, nil, "and opens nothing")
  -- a plain K2 still opens it on release
  tap(2); assert_true(context.fileselect.last ~= nil, "a plain K2 opens the browser")
  context.fileselect.close()
  assert_equal(#randoms, 2, "and loads no random file")
end)

test("ALT+K3 saves the cursor slot with the busy, saving, saved and empty flashes", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local buffers = local_value("buffers")
  enc(2, 2)   -- slot 3; no voice reads it
  load_buffer(3, "/tmp/take.wav")
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 4))  -- the engine reports buffer 3's audio
  context.clear_engine_calls(); context.fileselect.last = nil
  context.set_time(100)
  with_alt(function() tap(3) end); next_frame(context)
  local saves = context.calls_named("saveBufferRequest")
  assert_equal(#saves, 1, "ALT+K3 saves")
  assert_equal(saves[1].args[1], 2, "the cursor slot (engine slot 2)")
  assert_equal(#context.calls_named("recordBufferRequest"), 0, "and does not record")
  assert_equal(hint_text(context), "saving buf 3", "the hint row says the save is under way")
  assert_screen_layout(context, "BUFFER with the saving flash")
  assert_equal(#page_dots(context), #h.PAGE_TITLES, "the hint flash leaves the header alone")
  -- the engine reports the file written (bufferSaveResult: (save 1 * 2 + ok 0) * 8 + slot index 2)
  context.set_time(100.2)
  context.save_result((1 * 2 + 0) * 8 + 2); next_frame(context)
  assert_equal(hint_text(context), "saved buf 3", "the hint row confirms the save once the engine reports it")
  assert_screen_layout(context, "BUFFER with the saved flash")
  context.set_time(101.6); redraw()
  assert_equal(hint_text(context), "saved buf 3", "still shown before 1.5 s")
  context.set_time(101.7); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "the normal hint after 1.5 s")
  -- an empty slot: nothing saved, the hint says so
  enc(2, 1)   -- slot 4, empty
  context.clear_engine_calls()
  with_alt(function() tap(3) end); next_frame(context)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "an empty slot is not saved")
  assert_equal(local_value("S").lib.ui_flash.text("header"), "buf 4 empty", "the header says the slot is empty (#878)")
  assert_screen_layout(context, "BUFFER with the empty flash")
  -- a recording slot is busy: nothing saved, the recording goes on
  tap(3); assert_true(buffers[4].recording, "K3 records into slot 4")
  context.clear_engine_calls()
  with_alt(function() tap(3) end); next_frame(context)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "nothing saved while recording")
  assert_equal(#context.calls_named("stopRecord"), 0, "ALT+K3 does not stop the recording")
  assert_equal(local_value("S").lib.ui_flash.text("header"), "buf 4 busy", "the header says the slot is busy (#878)")
  assert_screen_layout(context, "BUFFER with the busy flash while recording")
  -- stopped early: the take waits for the engine (finishing), still busy
  tap(3); assert_true(buffers[4].finishing, "the stopped take is finishing")
  context.clear_engine_calls()
  with_alt(function() tap(3) end); next_frame(context)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "nothing saved while finishing")
  assert_equal(local_value("S").lib.ui_flash.text("header"), "buf 4 busy", "still busy while finishing")
  -- once the engine reports the take, ALT+K3 saves it
  context.polls.fire("bufferState", context.polls.buffer_state_value(4, 0, 5))
  assert_true(not buffers[4].finishing, "the take settled")
  with_alt(function() tap(3) end); next_frame(context)
  assert_equal(#context.calls_named("saveBufferRequest"), 1, "the settled take saves")
  assert_equal(hint_text(context), "saving buf 4")
  context.save_result((1 * 2 + 1) * 8 + 3); next_frame(context)
  assert_equal(local_value("S").lib.ui_flash.text("header"), "buf 4 save failed", "a save the engine could not write says so")
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "and the saving flash it answers ends with it (#878)")
  -- K2 held, then K3: records, never saves (the old K2+K3 gesture is gone)
  context.clear_engine_calls()
  key(2, 1); tap(3)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "K2+K3 saves nothing")
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "K3 records")
  key(2, 0); context.fileselect.close()
end)

test("slots sit 7 px apart, three at a time, with a scroll marker", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local page = local_value("BUFFER_PAGE")
  load_buffer(2, "/tmp/drone.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 16))
  load_buffer(3, "/tmp/x.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 2.5))
  params:set("v2_source", 4); params:set("v6_source", 4)   -- voices 2 and 6 read slot 3
  params:set("v1_source", 3)                               -- voice 1 reads slot 2
  redraw()
  local function shown_slots()
    local rows, slots = slot_rows(context), {}
    for slot = 1, 8 do if rows[slot] then table.insert(slots, slot) end end
    return slots, rows
  end
  local slots, rows = shown_slots()
  assert_equal(table.concat(slots, " "), "1 2 3", "three slots show")
  assert_equal(rows[1], 37, "the first row at y 37"); assert_equal(rows[2], 44); assert_equal(rows[3], 51)
  assert_true(rows[3] < HINT_ROW_Y - TEXT_HEIGHT + 1, "the last row above the hint row")
  local function marker()
    for _, line in ipairs(h.drawn_lines(context)) do
      if line.x1 == 127 and line.x2 == 127 then return line end
    end
  end
  local top_marker = marker()
  assert_true(top_marker ~= nil, "a scroll marker at x 127")
  -- the rows' contents: empty slots show "-" and no seconds
  assert_equal(slot_row_text(context, rows[1]), "1 -", "an empty slot shows -")
  assert_equal(slot_row_text(context, rows[2]), "2 drone 16.0s", "a loaded slot: name and seconds")
  assert_true(not h.screen_shows(context, "0.0s"), "no 0.0s anywhere")
  -- the cursor row is bright and lists the voices reading it
  enc(2, 2); redraw()
  slots, rows = shown_slots()
  assert_equal(table.concat(slots, " "), "2 3 4", "one row above the cursor stays in view")
  -- by norns' font widths both voices fit beside the name (#479; every voice
  -- on one slot is cut to fit, below)
  assert_equal(slot_row_text(context, rows[3]), "3 x v2 v6 2.5s", "the cursor row shows its voices")
  for _, entry in ipairs(texts_on_row(context, rows[3])) do
    if entry.x >= page.slot_x then assert_equal(entry.level, 15, "the cursor row is bright") end
  end
  for _, entry in ipairs(texts_on_row(context, rows[4])) do
    if entry.x >= page.slot_x then assert_true(entry.level < 15, "other rows are dimmer") end
  end
  assert_screen_layout(context, "BUFFER cursor on slot 3")
  -- the end of the list
  enc(2, 5); redraw()
  slots = shown_slots()
  assert_equal(table.concat(slots, " "), "6 7 8", "slot 8 shows at the bottom")
  local bottom_marker = marker()
  assert_true(bottom_marker.y1 > top_marker.y1, "the marker moves down")
  -- a recording slot shows REC
  record_buffer(8); redraw()
  slots, rows = shown_slots()
  assert_equal(slot_row_text(context, rows[8]), "8 - REC", "REC while recording")
  -- every voice on the cursor slot: the voices are cut to fit, the row stays inside its column
  for voice = 1, local_value("S").constants.NUM_VOICES do params:set("v" .. voice .. "_source", 9) end   -- buf 8
  redraw()
  assert_true(slot_row_text(context, rows[8]):find("v1", 1, true), "the first voices show")
  assert_screen_layout(context, "BUFFER with every voice on the cursor slot")
end)

test("the input meter shows the louder channel with a 1 s peak hold", function()
  local context = load_strata(); finish_startup(context)
  local meter = local_value("S").lib.pages_buffer
  local INPUT_METER = meter.INPUT_METER
  assert_equal(INPUT_METER.segments, 8)
  assert_equal(INPUT_METER.floor_db, -48); assert_equal(INPUT_METER.db_per_segment, 6)
  assert_equal(INPUT_METER.peak_hold_seconds, 1)
  assert_equal(meter.input_meter_segments(1), 8, "0 dB lights every segment")
  assert_equal(meter.input_meter_segments(0.5), 7, "-6 dB: seven")
  assert_equal(meter.input_meter_segments(0.001), 0, "-60 dB: none")
  assert_equal(meter.input_meter_segments(0), 0, "silence: none")
  assert_equal(meter.input_meter_segments(-1), 0, "a negative value: none")
  assert_equal(meter.input_meter_segments(0 / 0), 0, "NaN: none")
  assert_equal(meter.input_meter_segments(4), 8, "above 0 dB: all eight")
  local left, right = context.polls.polls.amp_in_l, context.polls.polls.amp_in_r
  assert_true(left.running and right.running, "the input level module's polls run on any page")
  show_page("BUFFER")
  redraw()
  local lit, peak, segments = meter_state(context)
  assert_equal(segments, 8, "eight segments"); assert_equal(lit, 0, "silent at first"); assert_equal(peak, nil)
  context.polls.fire("amp_in_l", 0.5); context.polls.fire("amp_in_r", 0.1)
  next_frame(context)
  lit, peak = meter_state(context)
  assert_equal(lit, 7, "the louder channel: 7 segments")
  assert_equal(peak, nil, "no peak above the level")
  assert_screen_layout(context, "BUFFER with the meter lit")
  context.clock.run_for(0.5)
  context.polls.fire("amp_in_l", 0); context.polls.fire("amp_in_r", 0)
  next_frame(context)
  lit, peak = meter_state(context)
  assert_equal(lit, 0, "the level falls at once")
  assert_equal(peak, 7, "the peak segment is held")
  context.clock.run_for(1.01); redraw()
  lit, peak = meter_state(context)
  assert_equal(peak, nil, "the peak is gone after 1 s")
  -- a louder right channel
  context.polls.fire("amp_in_r", 1); next_frame(context)
  assert_equal((meter_state(context)), 8, "the right channel at 0 dB lights all eight")
end)

test("BUFFER's meter shows the module's levels and redraws only while it shows", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local pages = local_value("UI_PAGES")
  -- on another page a poll value asks for no redraw
  next_frame(context)
  context.polls.fire("amp_in_l", 1)
  assert_equal(pages.screen_dirty, false, "no redraw off BUFFER")
  show_page("BUFFER")
  next_frame(context)
  assert_equal((meter_state(context)), 8, "BUFFER draws the module's level")
  assert_equal(S.lib.pages_buffer.meter.peak, 0, "a visit starts with no held peak")
  context.polls.fire("amp_in_l", 0.01); next_frame(context)
  context.polls.fire("amp_in_l", 0.5); context.polls.fire("amp_in_r", 0.1)
  assert_equal(pages.screen_dirty, true, "a new level on BUFFER asks for a redraw")
  next_frame(context)
  assert_equal((meter_state(context)), 7, "the louder channel")
  show_page("SCENES")
  next_frame(context)
  context.polls.fire("amp_in_l", 0.01)
  assert_equal(pages.screen_dirty, false, "no redraw once BUFFER is left")
  show_page("BUFFER"); redraw()
  local _, peak = meter_state(context)
  assert_equal(peak, nil, "a new visit starts with no held peak")
  cleanup()
  -- a norns without the input polls: BUFFER still draws
  context = load_strata(); finish_startup(context)
  context.polls.polls.amp_in_l, context.polls.polls.amp_in_r = nil, nil
  show_page("BUFFER")
  assert_screen_layout(context, "BUFFER with no input polls")
  show_page("MAIN"); cleanup()
end)

-- #434: a meter change asked for request_redraw, which also repaints the
-- arc's rings, though no ring shows the meter
test("input meter changes redraw the screen and never the arc (#434)", function()
  local context = load_strata(); finish_startup(context)
  local arc_hardware = context.arc.plug(1)
  show_page("BUFFER")
  next_frame(context)
  local counter = count_screen_draws()
  local refreshes = arc_hardware.refresh_count
  for index = 1, 10 do
    context.polls.fire("amp_in_l", index % 2 == 0 and 1 or 0.01)   -- 8 segments, then 2
    next_frame(context)
  end
  counter.restore()
  assert_equal(counter.screen, 10, "each change draws the screen on the next frame")
  assert_equal(arc_hardware.refresh_count, refreshes, "and leaves the arc alone")
end)

-- #438 (2): a poll value asks for a redraw only when the drawn level or
-- held peak changes
test("a repeated input meter value asks for no redraw (#438)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local pages = local_value("UI_PAGES")
  context.polls.fire("amp_in_l", 0.5)
  next_frame(context)
  assert_equal(pages.screen_dirty, false, "the frame drew it")
  context.polls.fire("amp_in_l", 0.5); context.polls.fire("amp_in_r", 0.1)
  assert_equal(pages.screen_dirty, false, "the same level and peak: no redraw")
  context.polls.fire("amp_in_l", 1)
  assert_equal(pages.screen_dirty, true, "a new level asks for one")
end)

-- #438 (3): norns replaces its poll objects when it re-registers the polls,
-- so each visit looks them up again (S.lib.input_level.refresh)
test("each BUFFER visit looks the input polls up again: replaced poll objects move the meter and the source (#438)", function()
  local context = load_strata(); finish_startup(context)
  show_page("BUFFER"); show_page("SCENES")
  for _, name in ipairs({ "amp_in_l", "amp_in_r" }) do
    local entry = { name = name, callback = nil, time = 0.25, running = false }
    function entry:start() self.running = true end
    function entry:stop() self.running = false end
    context.polls.polls[name] = entry   -- as norns re-registers its polls (an engine load)
  end
  show_page("BUFFER")
  assert_true(context.polls.polls.amp_in_l.running and context.polls.polls.amp_in_r.running,
    "the second visit starts the new poll objects")
  context.polls.fire("amp_in_l", 1); next_frame(context)
  assert_equal((meter_state(context)), 8, "and their values move the meter")
  assert_near(local_value("S").lib.input_level.value(), 1, 1e-9, "and the source")
end)

-- #435: the page animated, and the meter asked for redraws, under the open
-- file selector, so norns' file list was redrawn 15 times a second
test("the open file selector is not redrawn every frame over an animating slot, nor by the meter (#435)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local record = local_value("S").registry.pages[local_value("UI_PAGES").index.BUFFER]
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 12))
  params:set("v1_source", 2)
  if not local_value("voices")[1].active then toggle_voice(1) end
  assert_true(record.animates(), "voice 1 moves on the cursor slot")
  tap(2)
  assert_true(local_value("BUFFER_PAGE").file_selector_open, "K2's release opens the selector")
  next_frame(context)   -- the frame the key asked for
  local before = context.fileselect.redraws
  context.clock.run_for(1)
  assert_equal(context.fileselect.redraws, before, "15 frames with no change draw the selector no more")
  assert_true(not record.animates(), "the page does not animate under the selector")
  context.polls.fire("amp_in_l", 1); context.polls.fire("amp_in_l", 0.01)
  next_frame(context)
  assert_equal(context.fileselect.redraws, before, "input meter values ask for no redraw under the selector")
  context.fileselect.close()
  assert_true(record.animates(), "closed: the page animates again")
  next_frame(context)
  assert_equal((meter_state(context)), 2, "and shows the meter as it is now")
end)

-- #432: the flash spelled the folder's absolute path, cut to the screen
-- inside /home/we/dust/audio/, so the folder searched never showed
test("the no files flash names the folder as the player knows it, its own name on screen (#432)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local files = local_value("S").lib.files
  local function flashed(folder)
    files.note_chosen(folder .. "x.wav"); files.random_into(1); redraw()
    return hint_text(context)
  end
  local function fits(text) return select(2, text_span({ x = 0, text = text, align = "left" })) <= 128 end
  -- on a norns the audio folder is /home/we/dust/audio/ (the folder below it
  -- is not on this machine: it cannot be opened)
  local audio = _path.audio
  _path.audio = "/home/we/dust/audio/"
  local ok, shown = pcall(flashed, "/home/we/dust/audio/field recordings/")
  _path.audio = audio
  assert_true(ok, tostring(shown))
  assert_equal(shown, "cannot open field recordings/", "the folder below the audio folder")
  assert_true(fits(shown), "whole on the hint row, under norns' font widths")
  local folder = audio .. "field_recordings/"; util.make_dir(folder)
  assert_equal(flashed(folder), "no files in field_recordings/", "an empty folder below the audio folder")
  local nested = audio .. "drums/kicks/"; util.make_dir(nested)
  assert_equal(flashed(nested), "no files in drums/kicks/", "a path below it that fits")
  local deep = audio .. "a_long_folder_name/another_one/"; util.make_dir(deep)
  shown = flashed(deep)
  assert_true(not fits("no files in a_long_folder_name/another_one/"), "the path below would not fit")
  assert_equal(shown, "no files in another_one/", "so the folder's own name")
  assert_equal(flashed(audio), "no files in audio/", "the audio folder itself")
  assert_equal(flashed("/nowhere/samples/"), "cannot open samples/", "a folder elsewhere: its own name")
end)

-- #551: norns' font draws printable ASCII only, so accented letters in a
-- file name showed as gaps, and fit_text measured a text that was not drawn
test("a file name with accented letters is drawn in printable ASCII, cut where it is measured (#551)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  local page = local_value("BUFFER_PAGE")
  local function name_on_row(y)
    for _, entry in ipairs(context.screen.texts) do
      if entry.x == page.name_x and entry.y == y then return entry.text end
    end
  end
  context.clear_engine_calls()
  load_buffer(1, "/tmp/ça été.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 12))
  load_buffer(2, "/tmp/ñandú über très longue étude.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 12))
  redraw()
  assert_equal(name_on_row(page.row_first_y), "ca ete", "accented letters drawn as plain ones")
  assert_equal(S.buffers[1].name, "ça été.wav", "the slot keeps the real name")
  assert_equal(context.calls_named("loadBuffer")[1].args[2], "/tmp/ça été.wav", "and loads the real path")
  -- slot 2's row (not the cursor's): its name ends before the widest length
  local drawn = name_on_row(page.row_first_y + page.row_spacing)
  assert_true(drawn:find("^[ -~]+$") ~= nil, "only printable ASCII: " .. drawn)
  local plain = "nandu uber tres longue etude"
  assert_equal(plain:sub(1, #drawn), drawn, "the start of the plain name")
  local room = page.value_right - screen.text_extents("16.0s") - page.column_gap - page.name_x
  assert_true(screen.text_extents(drawn) <= room, "it fits its room")
  assert_true(screen.text_extents(plain:sub(1, #drawn + 1)) > room, "cut where the drawn text no longer fits")
  -- the flash of a random file names it the same way
  local folder = _path.audio .. "pack/"; util.make_dir(folder)
  io.open(folder .. "café.wav", "w"):close()
  S.lib.files.note_chosen(folder .. "x.wav")
  context.clear_engine_calls()
  assert_true(S.lib.files.random_into(3), "a random file loads")
  redraw()
  assert_equal(hint_text(context), "buf 3: cafe.wav", "the flash drawn in printable ASCII")
  assert_equal(context.calls_named("loadBuffer")[1].args[2], folder .. "café.wav", "the real path loads")
  assert_screen_layout(context, "BUFFER with accented names")
end)

test("BUFFER hints", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  enc(2, 2)
  redraw(); assert_equal(hint_text(context), "K2:ld/clr K3:rec", "a slot that is not recording")
  record_buffer(3); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:stop", "the cursor slot records")
  enc(2, 1); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "another slot's recording is not the cursor's")
  enc(2, -1)
  record_buffer(3); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:...", "the take waits for the engine")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:rnd/fill K3:sv/trim", "with ALT")
  assert_screen_layout(context, "BUFFER with ALT")
  key(1, 0); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:...")
  -- the same whatever the selected voice's source
  for _, source in ipairs({ 1, 4, 10 }) do
    params:set("v1_source", source); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 0, 3)); redraw()
    assert_equal(hint_text(context), "K2:ld/clr K3:rec", "source " .. source)
  end
end)

test("the BUFFER page caches each slot's cut name (M3)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local page = local_value("BUFFER_PAGE")
  local measured = 0
  local text_extents = screen.text_extents
  screen.text_extents = function(text) measured = measured + 1; return text_extents(text) end
  -- the loads redraw the page on the next frame (and measure the new names)
  for slot = 1, 8 do load_buffer(slot, "/tmp/a very long sample name number " .. slot .. ".wav") end
  next_frame(context)
  assert_true(measured > 0, "a new name is measured")
  measured = 0
  redraw(); redraw()
  assert_equal(measured, 0, "later draws reuse the cut names")
  enc(2, 1); redraw(); enc(2, -1)
  measured = 0
  redraw(); redraw()
  screen.text_extents = text_extents
  assert_equal(measured, 0, "moving the cursor and back measures nothing new")
  local function names()
    local found = {}
    for _, entry in ipairs(context.screen.texts) do if entry.x == page.name_x then found[entry.y] = entry.text end end
    return found
  end
  local first_y = page.row_first_y
  assert_true(names()[first_y] ~= nil and #names()[first_y] < 20, "the cached name is the cut one")
  load_buffer(1, "/tmp/b.wav"); redraw()
  assert_equal(names()[first_y], "b", "a new name is cut and shown")
  clear_buffer(1); redraw()
  assert_equal(names()[first_y], "-", "a cleared slot shows -")
end)

test("BUFFER K2's release forgets every held key as the file selector opens", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  params:set("v1_source", 4)
  local held_at_enter
  local stub_enter = context.fileselect.enter
  context.fileselect.enter = function(...)
    held_at_enter = {}
    for n, page in pairs(local_value("key_press_page")) do held_at_enter[n] = page end
    return stub_enter(...)
  end
  -- K3 goes down (it records), then K2 is pressed and released while K3 is
  -- still held: the selector opens and takes K3's release
  key(3, 1); key(2, 1); key(2, 0)
  assert_true(context.fileselect.last ~= nil, "K2's release opens the selector")
  assert_true(held_at_enter ~= nil and next(held_at_enter) == nil, "no key is held when the selector opens")
  assert_equal(next(local_value("key_press_page")), nil, "and none afterward")
end)

test("BUFFER K2 loads a file with no fileselect global: the script requires it (issue #10)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  assert_equal(rawget(_G, "fileselect"), nil, "norns has no fileselect global")
  params:set("v1_source", 2)  -- voice 1 reads buffer 1
  context.clear_engine_calls()
  tap(2); assert_true(context.fileselect.last ~= nil, "K2's release opens the selector")
  context.fileselect.close("/tmp/picked.wav")
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "the chosen file loads")
  assert_equal(loads[1].args[1], 0); assert_equal(loads[1].args[2], "/tmp/picked.wav")
end)

test("Strata's page never draws over the open file selector; redraws draw the selector (issue #10)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  params:set("v1_source", 2)
  local draws = 0  -- BUFFER's page draws (norns' set_mode(false) calls screen.update itself, #521)
  local page_record = local_value("S").registry.pages[local_value("S").ui_page]
  local page_draw = page_record.draw
  page_record.draw = function(...) draws = draws + 1; return page_draw(...) end
  local selector = context.fileselect
  -- opening it on K2's release: fs.enter's redraw() (from norns.menu.init)
  -- and the frame after key() draw the selector, not the page
  key(2, 1); next_frame(context); draws = 0
  key(2, 0); assert_true(selector.last ~= nil, "K2's release opens the selector")
  next_frame(context)
  assert_equal(draws, 0, "the page does not draw over the selector as it opens")
  assert_equal(selector.redraws, 3, "menu.init's redraw, fs.enter's own and the next frame draw the selector")
  -- the norns menu opened and closed over it (K1 twice): set_mode(false)
  -- clears the screen and calls redraw(), which must show the selector again
  selector.redraws = 0
  _menu.set_mode(true); _menu.set_mode(false)
  assert_equal(selector.redraws, 1, "norns' redraw() as the menu closes draws the selector")
  assert_equal(draws, 0, "and not Strata's page")
  -- Strata's own redraws (a buffer report, page turns, a load) while it is
  -- open: the frame clock's redraw() draws the selector
  selector.redraws = 0
  context.polls.fire("bufferState", context.polls.buffer_state_value(4, 0, 5))
  enc(1, -1); enc(1, 1)
  load_buffer(5, "/tmp/other.wav")
  next_frame(context)
  assert_equal(draws, 0, "the page does not draw over the selector while it is open")
  assert_true(selector.redraws > 0, "they draw the selector instead")
  -- canceled: fs.exit's redraw() comes before the callback, which asks
  -- for one redraw
  context.clear_engine_calls()
  context.fileselect.close()
  assert_equal(draws, 0, "the page waits for the next frame")
  next_frame(context)
  assert_equal(draws, 1, "a cancel redraws once")
  assert_equal(#context.calls_named("loadBuffer"), 0, "a cancel loads nothing")
  assert_equal(PAGE_TITLES[local_value("ui_page")], "BUFFER")
  redraw(); assert_equal(draws, 2, "the script draws again after a cancel")
  -- a chosen file: loads it, then one redraw. K2's tap opens the selector
  -- before the next frame, which then draws the selector, not the page
  tap(2); next_frame(context); assert_equal(draws, 2, "the page does not draw as the selector opens again")
  draws = 0
  context.fileselect.close("/tmp/chosen.wav")
  next_frame(context)
  assert_equal(draws, 1, "a chosen file redraws once")
  assert_equal(#context.calls_named("loadBuffer"), 1, "and loads")
  redraw(); assert_equal(draws, 2, "the script draws again after a choice")
  page_record.draw = page_draw
end)

test("a file selector that fails to open leaves the BUFFER page drawing (#49)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  params:set("v1_source", 2)
  local stub_enter, stub_redraw = context.fileselect.enter, context.fileselect.redraw
  local script_key, script_enc = key, enc
  -- fails after it has routed its own handlers to play mode, as fs.enter
  -- does if its redraw raises: globals swapped, then norns.menu.init(),
  -- whose redraw() draws the selector and raises (#521)
  context.fileselect.enter = function()
    key, enc = function() end, function() end
    context.fileselect.redraw = function() error("no audio folder") end
    norns.menu.init()
  end
  key(2, 1)
  local released, release_error = pcall(key, 2, 0)
  context.fileselect.enter, context.fileselect.redraw = stub_enter, stub_redraw
  assert_true(not released, "K2's release raises the selector's error")
  assert_true(tostring(release_error):find("no audio folder", 1, true), "the same error: " .. tostring(release_error))
  assert_equal(_menu.key, script_key, "play mode routes the keys to Strata again")
  assert_equal(norns.encoders.callback, script_enc, "and the encoders")
  assert_equal(key, script_key, "the key global is Strata's")
  assert_equal(enc, script_enc, "and the enc global")
  assert_equal(local_value("BUFFER_PAGE").file_selector_open, false, "the selector state is cleared")
  local draws = 0
  local update = screen.update
  screen.update = function() draws = draws + 1; return update() end
  next_frame(context)
  screen.update = update
  assert_equal(draws, 1, "the next frame draws the page, not a selector that never opened")
  tap(2); assert_true(context.fileselect.last ~= nil, "K2 opens the selector afterward")
  context.fileselect.close("/tmp/after.wav")
  assert_equal(#context.calls_named("loadBuffer"), 1, "and its choice loads")
end)

test("a menu file selector opened over BUFFER K2's gives Strata its keys and page back as the menu closes (#49)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  params:set("v1_source", 2)
  local page = local_value("BUFFER_PAGE")
  local selector = context.fileselect
  local script_key, script_enc = key, enc
  -- norns' fs.enter, from play mode, puts its own key and enc handlers in
  -- the globals before norns.menu.init() routes them (the stub's does too,
  -- #985; these stand-ins tell them apart): only fs.exit for this selector
  -- restores them
  local selector_key, selector_enc = function() end, function() end
  local function open_strata_selector()
    tap(2); assert_true(page.file_selector_open, "K2 opens the selector")
    key, enc = selector_key, selector_enc
    norns.menu.init()
    assert_equal(_menu.key, selector_key, "the selector has the keys")
  end
  local function assert_strata_routed(where)
    assert_equal(page.file_selector_open, false, where .. ": the superseded selector state is cleared")
    assert_equal(_menu.key, script_key, where .. ": play mode routes the keys to Strata")
    assert_equal(norns.encoders.callback, script_enc, where .. ": and the encoders")
    assert_equal(key, script_key, where .. ": the key global is Strata's")
    assert_equal(enc, script_enc, where .. ": and the enc global")
  end
  open_strata_selector()
  -- K1 opens and closes the menu over it: the selector is still Strata's
  _menu.set_mode(true); _menu.set_mode(false)
  assert_true(page.file_selector_open, "the menu alone leaves the selector open")
  assert_equal(_menu.key, selector_key, "and its keys with it")
  -- K1, PARAMS, a file param: norns has one selector, now the menu's (Strata's
  -- callback is gone); fs.exit gives the menu its handlers back, not Strata's
  _menu.set_mode(true)
  local picked
  selector.enter(_path.audio, function(path) picked = path end)
  selector.close("/tmp/param.wav")
  assert_equal(picked, "/tmp/param.wav", "the PARAMS selector's choice")
  _menu.set_mode(false)  -- K1 back to play mode
  assert_strata_routed("a chosen PARAMS file")
  local draws, selector_redraws = 0, selector.redraws
  local update = screen.update
  screen.update = function() draws = draws + 1; return update() end
  redraw()
  screen.update = update
  assert_equal(draws, 1, "redraw() draws the page again")
  assert_equal(selector.redraws, selector_redraws, "not the file list")
  -- the PARAMS selector canceled (K2 in it) instead of a choice
  open_strata_selector()
  _menu.set_mode(true)
  selector.enter(_path.audio, function(path) picked = path end)
  selector.close()
  assert_equal(picked, "cancel", "the PARAMS selector was canceled")
  _menu.set_mode(false)
  assert_strata_routed("a canceled PARAMS selector")
  -- the menu closed while the PARAMS selector is still open
  open_strata_selector()
  _menu.set_mode(true)
  selector.enter(_path.audio, function() end)
  _menu.set_mode(false)
  assert_strata_routed("a PARAMS selector left open")
  -- Strata's own selector still works
  context.clear_engine_calls()
  tap(2); selector.close("/tmp/b.wav")
  assert_equal(#context.calls_named("loadBuffer"), 1, "K2's selector loads its choice")
  assert_equal(page.file_selector_open, false)
end)

test("the superseded-selector release acts only as the menu closes, and never breaks BUFFER K2 (#49)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  params:set("v1_source", 2)
  local page = local_value("BUFFER_PAGE")
  local selector = context.fileselect
  -- play mode to play mode (norns.menu.init in fs.enter and fs.exit) is
  -- no menu closing: a callback that is not Strata's changes nothing then
  tap(2)
  local strata_callback = selector.callback
  selector.callback = function() end
  norns.menu.init()
  assert_true(page.file_selector_open, "a set_mode(false) from play mode releases nothing")
  selector.callback = strata_callback
  selector.close("/tmp/a.wav")
  assert_equal(page.file_selector_open, false, "the selector's own callback closes it")
  -- a norns whose fileselect keeps no `callback`: no release ever (the
  -- selector state may stay set, as before #49), and K2 still works
  local stub_enter = selector.enter
  selector.enter = function(...)
    stub_enter(...)
    selector.callback = nil
  end
  context.clear_engine_calls()
  tap(2); assert_true(page.file_selector_open, "K2 opens the selector")
  _menu.set_mode(true); _menu.set_mode(false)
  assert_true(page.file_selector_open, "no fileselect.callback: the menu closing releases nothing")
  selector.close("/tmp/b.wav")
  assert_equal(#context.calls_named("loadBuffer"), 1, "the choice loads")
  assert_equal(page.file_selector_open, false, "and the callback closes it")
  selector.enter = stub_enter
  -- an error in the release never stops the menu closing
  tap(2)
  key, enc = function() end, function() end
  _menu.set_mode(true)
  selector.enter(_path.audio, function() end)
  local real_request_redraw = request_redraw
  request_redraw = function() error("release failed") end
  context.printed = {}
  local closed = pcall(_menu.set_mode, false)
  request_redraw = real_request_redraw
  assert_true(closed, "set_mode(false) does not raise")
  assert_equal(norns.menu.status(), false, "the menu closed")
  assert_true(table.concat(context.printed, "\n"):find("release failed", 1, true), "the error is printed")
  -- the release's own line, then each menu-close hook's (they redraw too) (#473)
  local claimed = context.take_script_errors()
  assert_true(#claimed > 0 and claimed[1]:find("strata: file selector release failed: ", 1, true) == 1,
    "the release's failure is printed first: " .. tostring(claimed[1]))
  for _, line in ipairs(claimed) do assert_true(line:find("release failed", 1, true), "each with the error: " .. line) end
end)

-- #1380: the divider and an empty slot's wave line light the pixels the
-- layout names (a norns strokes them a pixel up or left and a pixel
-- short), and the left column's values end their ink 3 px before the
-- divider (#1377: a right-aligned text's ink ends a pixel before its x)
test("BUFFER's divider, wave line and left column sit where the layout means them (#1380)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local page = local_value("BUFFER_PAGE")
  redraw()
  local pixels = h.stubs.lit_pixels(context.screen)
  for y = page.divider_top, page.divider_bottom do
    assert_true(pixels[page.divider_x .. "," .. y] ~= nil, "the divider at x 56, y " .. y)
    assert_equal(pixels[(page.divider_x - 1) .. "," .. y], nil, "nothing at x 55, y " .. y)
  end
  for x = page.wave_x, page.wave_x + page.wave_columns - 1 do
    assert_equal(pixels[x .. "," .. page.wave_center_y], page.levels.wave_empty, "the empty wave line at y 19, x " .. x)
    assert_equal(pixels[x .. "," .. (page.wave_center_y - 1)], nil, "nothing at y 18, x " .. x)
  end
  local values = 0
  for _, entry in ipairs(context.screen.texts) do
    if entry.align == "right" and entry.y > 8 and entry.y < HINT_ROW_Y and entry.x < page.divider_x then
      local ink_right = h.stubs.text_left(entry) + h.stubs.ink_width(entry.text) - 1
      assert_true(ink_right <= page.divider_x - 4, "'" .. entry.text .. "' ends 3 px before the divider: " .. ink_right)
      values = values + 1
    end
  end
  assert_true(values >= page.field_visible, "every field's value checked: " .. values)
end)

test("BUFFER page draws its fields, the meter and the slot rows", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local page = local_value("BUFFER_PAGE")
  local _, set_selected = find_upvalue("selected_voice")
  set_selected(6); params:set("v6_source", 3)   -- karplus on buf 2
  load_buffer(2, "/tmp/drone.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 16))
  load_buffer(3, "/tmp/x.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 2.5))
  params:set("record_duration", 2)
  redraw()
  assert_equal(field_labels(context), "v6 rec dur lvl", "the first four fields")
  assert_equal(field_named(context, "v6").value, "buf 2"); assert_equal(field_named(context, "dur").value, "2.0s")
  assert_equal(field_named(context, "lvl").value, "1.00"); assert_equal(field_named(context, "rec").value, "in")
  local divider
  for _, line in ipairs(h.drawn_lines(context)) do
    if line.x1 == page.divider_x and line.x2 == page.divider_x and line.level == 1 then divider = line end
  end
  assert_true(divider ~= nil, "a divider between the columns")
  for _, entry in ipairs(context.screen.texts) do
    if entry.y > 8 and entry.y < HINT_ROW_Y then
      local left, right = text_span(entry)
      assert_true(right <= page.divider_x - 1 or left >= page.divider_x + 2,
        string.format("'%s' at %d,%d crosses the divider", entry.text, entry.x, entry.y))
    end
  end
  local rows = slot_rows(context)
  local function row_level(slot)
    local level
    for _, entry in ipairs(texts_on_row(context, rows[slot])) do
      if entry.x >= page.slot_x then
        assert_true(level == nil or level == entry.level, "one level per row")
        level = entry.level
      end
    end
    return level
  end
  assert_equal(slot_row_text(context, rows[1]), "1 -"); assert_equal(row_level(1), 15, "the cursor row bright")
  assert_equal(slot_row_text(context, rows[2]), "2 drone 16.0s"); assert_equal(row_level(2), 6, "a loaded slot")
  assert_equal(slot_row_text(context, rows[3]), "3 x 2.5s")
  clear_buffer(3); redraw(); rows = slot_rows(context)
  assert_equal(row_level(3), 2, "an empty slot dim")
  -- the input source: the field says so
  params:set("v6_source", 10); redraw()
  assert_equal(field_named(context, "v6").value, "input")
  params:set("v6_source", 1); redraw()
  assert_equal(field_named(context, "v6").value, "synth")
  local _, _, segments = meter_state(context)
  assert_equal(segments, 8, "the meter's eight segments")
end)

test("BUFFER page layout holds for every voice, source, buffer state and cursor", function()
  local context = load_strata(); finish_startup(context)
  params:set("mutation_enabled", 1); params:set("master_density", 2.0)
  capture_scene(8); recall_scene(8, 0)
  local cursor = local_value("buffer_page")
  local _, set_selected = find_upvalue("selected_voice")
  local long_names = { "WWWWWWWWWWWWWWWWWWWW.wav", "a_very_long_field_recording_name.aiff", "MMMM", "x",
    "café_crème_très_longue.wav", "no_extension_but_long" }
  local function set_buffers(state)
    for slot = 1, 8 do
      if state == "empty" then clear_buffer(slot)
      elseif state == "loaded" then
        load_buffer(slot, "/tmp/" .. long_names[(slot - 1) % #long_names + 1])
        context.polls.fire("bufferState", context.polls.buffer_state_value(slot, 1, 16))
      elseif state == "recording" then
        clear_buffer(slot); record_buffer(slot)
      end
    end
  end
  for _, state in ipairs({ "empty", "loaded", "recording" }) do
    set_buffers(state)
    for voice_idx = 1, local_value("S").constants.NUM_VOICES do
      set_selected(voice_idx)
      for source = 1, 10 do
        params:set("v" .. voice_idx .. "_source", source)
        for _, slot in ipairs({ 1, 4, 8 }) do
          cursor.slot = slot
          for field = 1, 11 do
            cursor.field = field
            show_page("BUFFER")
            assert_screen_layout(context, string.format("BUFFER, %s, voice %d source %d, slot %d field %d",
              state, voice_idx, source, slot, field))
          end
        end
      end
    end
  end
end)

test("BUFFER changes reach the screen and arc on the next frame (#11)", function()
  local context = load_strata(); finish_startup(context)
  local arc_hardware = context.arc.plug(1)
  local grid_device = context.grid.plug(1, 16, 16)
  show_page("BUFFER")
  load_buffer(2, "/tmp/a.wav")  -- a free slot shows no seconds (#247): the report confirms a load
  h.assert_drawn_on_next_frame(context, arc_hardware, "bufferState report", function()
    context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 5))
  end)
  assert_true(h.screen_shows(context, "5.0s"), "BUFFER shows the reported seconds")
  -- slot 3 records (not the cursor's: a recording cursor slot animates the
  -- page, 3.3); no report comes, so the take settles empty
  record_buffer(3)
  h.assert_drawn_on_next_frame(context, arc_hardware, "recording timer end", function()
    h.wake_buffer_clock(context, 3)
  end)
  assert_true(local_value("buffers")[3].finishing and h.screen_shows(context, "REC"), "BUFFER shows the take finishing")
  h.assert_drawn_on_next_frame(context, arc_hardware, "fallback settle", function()
    h.wake_buffer_clock(context, 3)
  end)
  assert_true(not h.screen_shows(context, "REC"), "BUFFER shows the take settled")
  assert_true(grid_device.refresh_count > 0, "the grid still redraws on its own")
end)

-- what the layout test (ui_layout_pages_2_test.lua) draws: each state named here
test("BUFFER lists its layout states", function()
  local context = load_strata(); finish_startup(context)
  local record = local_value("S").registry.pages[local_value("UI_PAGES").index.BUFFER]
  assert_true(type(record.layout_states) == "table" and #record.layout_states > 0, "BUFFER lists layout states")
  local names = {}
  for _, state in ipairs(record.layout_states) do names[state.name] = true end
  for _, name in ipairs({ "slot 1", "slot 8", "field source", "field rec", "field dur", "field lvl", "field fb",
    "field loop", "field thr", "field sync", "field bm", "field start", "field fric", "field slices", "long names", "every slot recording",
    "saving flash", "saving loop flash", "saved flash", "saved loop flash", "save failed flash", "save queue full flash", "busy flash", "empty flash",
    "load failed flash", "random file flash", "filled flash", "no files flash", "meter peak",
    "armed", "take recording", "take finishing", "dub recording", "loop recording", "len 16b max",
    "seven heads on one slot", "record head", "a long file's start", "a long file's start (high, 300 s)",
    "eight slots of 4:59 (high, 300 s)", "a recording at 1:05 (high, 300 s)", "long files checking (high, 300 s)",
    "take unsaved flash", "missing slots", "unsettled slots", "every slot saving" }) do
    assert_true(names[name], "a layout state " .. name)
  end
end)

-- #1877: the save-result layout states settle their save as the engine
-- does, through the session's receipt, so the layout test and the renders
-- draw the flashes they are named for
test("BUFFER's saved, saved loop and save failed layout states draw their flashes (#1877)", function()
  for _, case in ipairs({{"saved flash", "hints", "saved buf 8"}, {"saved loop flash", "hints", "saved buf 8 loop"},
      {"save failed flash", "header", "buf 8 save failed"}}) do
    local context = load_strata(); finish_startup(context); show_page("BUFFER")
    local S = local_value("S")
    local record = S.registry.pages[local_value("UI_PAGES").index.BUFFER]
    for _, state in ipairs(record.layout_states) do
      if state.name == case[1] then state.setup(context) end
    end
    next_frame(context)
    assert_equal(S.lib.ui_flash.text(case[2]), case[3], case[1])
    assert_equal(#S.buffers[8].pending_saves, 0, case[1] .. ": the save settled")
  end
end)

test("a K2 or ALT released inside the norns menu is forgotten: K3 records again (fix round 1)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  enc(2, 2); load_buffer(3, "/tmp/take.wav")
  local drift_metro = local_value("drift_metro")
  context.clear_engine_calls(); context.fileselect.last = nil
  -- K2 down, then K1 opens the menu: the K2 release goes to the menu
  key(2, 1)
  context.menu.mode = true; drift_metro.event()   -- a 10 Hz tick while the menu is open
  context.menu.mode = false                       -- K1 again: back to the script
  assert_equal(local_value("key_press_page")[2], nil, "the K2 held into the menu is forgotten")
  tap(3)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "K3 does not save")
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "K3 records")
  assert_equal(context.fileselect.last, nil, "nothing opened the file selector")
  tap(3)  -- stop the recording
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 2))  -- the engine reports the 2 s take
  -- ALT held into the menu: forgotten, so K3 records rather than saves
  context.clear_engine_calls()
  key(1, 1)
  context.menu.mode = true; drift_metro.event(); context.menu.mode = false
  assert_true(not local_value("alt_held"), "ALT is forgotten")
  tap(3)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "K3 does not save after ALT was released in the menu")
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "K3 records")
  tap(3); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 2))
  -- ticks with the menu closed keep a held ALT
  context.clear_engine_calls()
  key(1, 1); drift_metro.event(); tap(3); key(1, 0)
  assert_equal(#context.calls_named("saveBufferRequest"), 1, "ALT still held across a tick with the menu closed")
  tap(2); assert_true(context.fileselect.last ~= nil, "a plain K2 opens the selector")
  context.fileselect.close()
  assert_equal(norns.menu.status(), false, "stub norns.menu.status mirrors _menu.mode")
end)

test("opening the norns menu forgets held keys at once; cleanup restores _menu.set_mode", function()
  local stub_set_mode
  local context = load_strata({ before_init = function() stub_set_mode = _menu.set_mode end })
  finish_startup(context); show_page("BUFFER")
  assert_true(_menu.set_mode ~= stub_set_mode, "init watches _menu.set_mode")
  enc(2, 2); load_buffer(3, "/tmp/take.wav")
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 4))
  context.clear_engine_calls(); context.fileselect.last = nil
  -- ALT and K2 down, then K1 opens and closes the menu between two 10 Hz ticks
  key(1, 1); key(2, 1)
  _menu.set_mode(true)
  assert_equal(norns.menu.status(), true, "the wrapped set_mode still opens the menu")
  assert_equal(local_value("key_press_page")[2], nil, "the held K2 is forgotten as the menu opens")
  assert_true(not local_value("alt_held"), "and ALT")
  _menu.set_mode(false)
  tap(3)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "K3 does not save")
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "K3 records")
  tap(3)  -- stop the recording
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 2))  -- the engine reports the 2 s take
  _menu.set_mode(true); _menu.set_mode(false)
  tap(2); assert_true(context.fileselect.last ~= nil, "a plain K2 opens the selector")
  context.fileselect.close()
  -- closing the menu forgets nothing (only an opening does)
  key(2, 1); _menu.set_mode(false)
  assert_equal(local_value("key_press_page")[2], local_value("UI_PAGES").index.BUFFER, "set_mode(false) keeps a held key")
  key(2, 0); context.fileselect.close()
  -- cleanup gives norns its own set_mode back
  cleanup()
  assert_equal(_menu.set_mode, stub_set_mode, "cleanup restores set_mode")
  -- something that wrapped set_mode after Strata keeps its wrapper; Strata's goes inert
  stub_set_mode = nil
  context = load_strata({ before_init = function() stub_set_mode = _menu.set_mode end })
  local strata_set_mode = _menu.set_mode
  local mod_set_mode = function(mode) strata_set_mode(mode) end
  _menu.set_mode = mod_set_mode
  cleanup()
  assert_equal(_menu.set_mode, mod_set_mode, "a later wrapper is left in place")
  show_page("BUFFER"); key(2, 1)
  _menu.set_mode(true)
  assert_equal(norns.menu.status(), true, "the inert wrapper still passes the call on")
  assert_equal(local_value("key_press_page")[2], local_value("UI_PAGES").index.BUFFER, "and no longer touches the script's keys")
  _menu.set_mode(false)
end)


test("the cursor row lists the voices in full when they fit, and keeps the name's minimum width", function()
  -- a font narrower than the layout estimate (4 px a character), from before the
  -- first draw, so nothing is measured with the estimate
  local context = load_strata(); finish_startup(context)
  local text_extents = screen.text_extents
  screen.text_extents = function(text) return 4 * #tostring(text), 8 end
  local page = local_value("BUFFER_PAGE")
  load_buffer(3, "/tmp/x.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 2.5))
  params:set("v2_source", 4); params:set("v6_source", 4)   -- voices 2 and 6 read slot 3
  local_value("buffer_page").slot = 3
  show_page("BUFFER")
  local rows = slot_rows(context)
  assert_equal(slot_row_text(context, rows[3]), "3 x v2 v6 2.5s", "the cursor row shows v2 v6")
  -- a long name with every voice on the slot: the voices shorten, the name keeps its room
  load_buffer(3, "/tmp/a_long_name_for_the_slot.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 2, 16))
  for voice = 1, local_value("S").constants.NUM_VOICES do params:set("v" .. voice .. "_source", 4) end
  redraw()
  local name, voices
  for _, entry in ipairs(texts_on_row(context, rows[3])) do
    if entry.x == page.name_x then name = entry.text end
    if entry.text:match("^v%d") then voices = entry end
  end
  screen.text_extents = text_extents
  assert_true(name ~= nil and 4 * #name >= page.name_min_width - 4, "the name keeps about its minimum width: " .. tostring(name))
  assert_true(voices ~= nil and voices.text:sub(-1) == "+", "the voices are shortened with +: " .. tostring(voices and voices.text))
end)

-- A high tier with buffers of `seconds` for the next load_strata
local function write_high_tier(seconds)
  h.write_performance_active({ tier = "high", buffer_seconds = seconds, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
end

test("the record duration reaches the tier's buffer length", function()
  write_high_tier(60)
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  to_field(3)   -- the duration field
  for _ = 1, 40 do enc(3, 5) end
  assert_equal(params:get("record_duration"), 60, "E3 takes the duration to the slot length")
  redraw()
  assert_equal(field_named(context, "dur").value, "60.0s", "the field shows it")
  assert_screen_layout(context, "BUFFER with a 60 s duration")
  context.clear_engine_calls()
  tap(3)
  local call = context.calls_named("recordBufferRequest")[1]
  assert_true(call ~= nil and call.args[1] == 0, "K3 records into the cursor slot")
  assert_near(call.args[2], 60, 1e-9, "for the tier's 60 s")
  -- on standard it stops at 16
  context = load_strata(); finish_startup(context); show_page("BUFFER")
  to_field(3)
  for _ = 1, 40 do enc(3, 5) end
  assert_equal(params:get("record_duration"), 16, "standard stops at 16 s")
end)

test("BUFFER shows 65 s as 1:05 and 16.5 s as today", function()
  write_high_tier(300)
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local cases = { { 65, "1:05" }, { 16.5, "16.5s" }, { 59.9, "59.9s" }, { 60, "1:00" }, { 59.96, "1:00" },
    { 299.4, "4:59" }, { 300, "5:00" }, { 0.5, "0.5s" } }
  for index, case in ipairs(cases) do
    local slot = (index - 1) % 3 + 1   -- the three rows shown with the cursor on slot 1
    load_buffer(slot, "/tmp/x" .. index .. ".wav")
    -- (the slot's load number: each of the three slots loads once a pass)
    context.polls.fire("bufferState", context.polls.buffer_state_value(slot, math.floor((index - 1) / 3) + 1, case[1]))
    redraw()
    local rows = slot_rows(context)
    assert_equal(slot_row_text(context, rows[slot]), slot .. " x" .. index .. " " .. case[2],
      string.format("%s s shows as %s", case[1], case[2]))
    assert_screen_layout(context, "BUFFER with a slot of " .. case[1] .. " s")
  end
end)


-- The 300 s layout states widen the duration's range on a copy of its
-- spec, never on the spec the param was built with (#157)
test("BUFFER's 300 s layout states leave the duration's own spec alone", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  local param = params:lookup_param("record_duration")
  local original = param.controlspec
  for _, state in ipairs(S.registry.pages[local_value("UI_PAGES").index.BUFFER].layout_states) do
    if state.name:find("300 s", 1, true) then
      param.controlspec = original
      state.setup(context)
      assert_equal(original.maxval, 16, state.name .. ": the spec the param was built with still ends at 16 s")
      assert_true(param.controlspec ~= original, state.name .. ": the param reads a copy")
      assert_equal(param.controlspec.maxval, 300, state.name .. ": the copy ends at 300 s")
      assert_equal(param.controlspec.step, original.step, state.name .. ": the copy keeps the step")
    end
  end
  assert_true(params:get("record_duration") > 16, "the state's duration is past the standard range")
end)

-- While the engine checks a long file the row shows "..." for its length,
-- never the old one beside the new name (#171)
test("BUFFER shows a long file the engine is checking as loading", function()
  write_high_tier(300)
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 120, 48000}
  load_buffer(1, "/tmp/old.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  redraw()
  local rows = slot_rows(context)
  assert_equal(slot_row_text(context, rows[1]), "1 old 8.0s")
  load_buffer(1, "/tmp/long.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 2, 8))
  redraw()
  assert_equal(slot_row_text(context, rows[1]), "1 long ...", "the new name, loading")
  assert_screen_layout(context, "BUFFER with a long file checking")
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 2, 0)); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 2, 120))
  redraw()
  assert_equal(slot_row_text(context, rows[1]), "1 long 2:00", "then its own length")
end)

-- 3.3: the record fields, the waveform with its heads and bookmarks, the
-- recording states, the holds (design 3.3 section 8.1)

-- Write slot's peaks file as the engine does (lib/waveforms.lua reads it on
-- a later frame tick), for a slot of `seconds` at 48 kHz
local function write_peaks(slot, values, seconds)
  local folder = local_value("S").lib.scenes.scene_data_dir
  util.make_dir(folder)
  local parts = {}
  for index, value in ipairs(values) do parts[index] = string.format("%.3f", value) end
  local file = assert(io.open(folder .. "buf" .. slot .. ".peaks", "w"))
  file:write(string.format("strata-peaks 1\nslot %d\nframes %d\nrate 48000\ngeneration 1\npeaks %s\n",
    slot, math.floor(seconds * 48000), table.concat(parts, " ")))
  file:close()
end

-- Slot 1 loaded with 12 s whose peaks are all `peak`, read in
local function slot_with_peaks(context, peak)
  local values = {}
  for index = 1, 64 do values[index] = peak end
  load_buffer(1, "/tmp/wave.wav")
  write_peaks(1, values, 12)
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 12))
  context.clock.run_for(0.2)
end

-- The waveform's columns: vertical lines inside x 60-123, y 11-27 (not a
-- head, which spans all of it), by x
local function waveform_columns(context)
  local columns = {}
  for _, line in ipairs(h.drawn_lines(context)) do
    local top, bottom = math.min(line.y1, line.y2), math.max(line.y1, line.y2)
    if line.x1 == line.x2 and line.x1 >= 60 and line.x1 <= 123 and top >= 11 and bottom <= 27
      and not (top == 11 and bottom == 27) then
      columns[line.x1] = line
    end
  end
  return columns
end

-- Start or stop a voice (voice 1 runs after startup)
local function set_running(voice_idx, running)
  if local_value("voices")[voice_idx].active ~= running then toggle_voice(voice_idx) end
end

-- Vertical head lines spanning y 11-27, by x
local function head_lines(context)
  local heads = {}
  for _, line in ipairs(h.drawn_lines(context)) do
    if line.x1 == line.x2 and math.min(line.y1, line.y2) == 11 and math.max(line.y1, line.y2) == 27 then
      heads[line.x1] = line
    end
  end
  return heads
end

test("BUFFER's fields scroll four at a time and edit their params", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local cursor = local_value("buffer_page")
  with_alt(function() for _ = 1, 4 do enc(2, 1) end end)
  assert_equal(cursor.field, 5, "the cursor on fb")
  redraw()
  assert_equal(field_labels(context), "lvl fb loop thr", "one row of context above the cursor")
  local rows = field_rows(context)
  for index, y in ipairs({ 16, 24, 32, 40 }) do assert_equal(rows[index].y, y, "row " .. index .. " at y " .. y) end
  assert_true(rows[2].cursor, "the cursor marks fb")
  enc(3, 5); assert_near(params:get("record_feedback"), 5, 1e-9, "E3 sets the record feedback")
  redraw(); assert_equal(field_named(context, "fb").value, "5%")
  with_alt(function() for _ = 1, 6 do enc(2, 1) end end)
  assert_equal(cursor.field, 11, "the cursor on fric")
  redraw()
  assert_equal(field_labels(context), "bm start fric slices", "the last page")
  assert_equal(field_named(context, "fric").value, "100%")
  enc(3, -1); assert_near(params:get("scrub_friction"), 99, 1e-9, "E3 sets the friction")
  assert_screen_layout(context, "BUFFER on fric")
  -- the scroll marker sits on the divider, brighter than it
  local page, marker = local_value("BUFFER_PAGE"), nil
  for _, line in ipairs(h.drawn_lines(context)) do
    if line.x1 == page.divider_x and line.x2 == page.divider_x and line.level == 4 then marker = line end
  end
  assert_true(marker ~= nil, "the fields' scroll marker on the divider at level 4")
end)

test("the len field shows beats with sync on and 16b max when capped", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  to_field(3)
  params:set("record_sync", 2); params:set("record_beats", 16)
  redraw()
  assert_equal(field_named(context, "len").value, "16b", "16 beats at 120 BPM fit the slot")
  enc(3, 1); assert_equal(params:get("record_beats"), 17, "E3 sets the beats with sync on")
  params:set("record_beats", 16)
  params:set("clock_tempo", 30); context.clock.run_for(1); redraw()   -- once the clock reports it
  assert_equal(field_named(context, "len").value, "8b max", "16 beats at 30 BPM are 32 s: 8 beats fit")
  assert_screen_layout(context, "BUFFER len capped")
  params:set("clock_tempo", 3); context.clock.run_for(1); redraw()
  assert_equal(field_named(context, "len").value, "<1b max", "at 3 BPM not one beat fits: the take is 16 s")
  assert_screen_layout(context, "BUFFER len under a beat")
  params:set("record_sync", 1); redraw()
  assert_equal(field_named(context, "dur").value, string.format("%.1fs", params:get("record_duration")),
    "sync off: the duration")
end)

-- #567: the field shows what K3 records, at the tempo the clock runs from
-- now on, also before the internal clock has ticked
test("the len field shows the new tempo's beats before the clock has ticked (#567)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  to_field(3)
  params:set("record_sync", 2); params:set("record_beats", 16)
  redraw()
  assert_equal(field_named(context, "len").value, "16b", "16 beats at 120 BPM fit the slot")
  params:set("clock_tempo", 30); redraw()
  assert_equal(clock.get_tempo(), 120, "the clock still reports 120")
  assert_equal(field_named(context, "len").value, "8b max", "16 beats at 30 BPM are 32 s: 8 beats fit")
end)

test("the bm field steps 1-4 and recalls the bookmark it lands on", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  params:set("v1_source", 2)   -- voice 1 on slot 1
  to_field(9)
  redraw()
  assert_equal(field_named(context, "bm").value, "-", "nothing recalled: no bookmark (#431)")
  enc(3, 2)
  redraw()
  assert_equal(field_named(context, "bm").value, "2 0.25", "two detents from none: bookmark 2")
  assert_near(params:get("v1_buf_pos"), 0.25, 1e-6, "bookmark 2 recalled")
  assert_equal(local_value("S").lib.positions.last_recalled(1), 2)
  enc(3, 3); redraw()
  assert_equal(field_named(context, "bm").value, "4 0.75", "it stops at 4")
  assert_near(params:get("v1_buf_pos"), 0.75, 1e-6)
  assert_equal(field_named(context, "bm").level, 15, "bright under the cursor")
  params:set("v1_source", 1); redraw()
  assert_equal(field_named(context, "bm").level, 4, "a synth voice: dim even under the cursor")
end)

-- The t_scanReset sends to voice 1 (a jump restarts its scan: a recall)
local function scan_resets(context)
  local count = 0
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    if call.args[1] == 0 and call.args[2] == "t_scanReset" then count = count + 1 end
  end
  return count
end

-- #431: the field showed 1 with nothing recalled, so a detent down did
-- nothing and bookmark 1 could not be reached; a recalled bookmark could
-- only be recalled again through a neighbor
test("on a fresh buffer voice one detent either way recalls bookmark 1 (#431)", function()
  for _, d in ipairs({ -1, 1 }) do
    local context = load_strata(); finish_startup(context); show_page("BUFFER")
    params:set("v1_source", 2); set_running(1, true)
    params:set("v1_buf_pos", 0.6)
    to_field(9)
    context.clear_engine_calls()
    enc(3, d)
    assert_near(params:get("v1_buf_pos"), 0, 1e-6, "E3 " .. d .. ": the voice jumps to bookmark 1 (0)")
    assert_equal(local_value("S").lib.positions.last_recalled(1), 1, "E3 " .. d .. ": bookmark 1 recalled")
    assert_equal(scan_resets(context), 1, "E3 " .. d .. ": one jump, its scan restarted")
    redraw()
    assert_equal(field_named(context, "bm").value, "1 0.00", "E3 " .. d .. ": the field shows it")
  end
end)

test("ALT+E3 on bm recalls the bookmark it shows again, and no other (#431)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  params:set("v1_source", 2); set_running(1, true)
  to_field(9)
  enc(3, 2)   -- bookmark 2
  params:set("v1_buf_pos", 0.6)   -- the playhead moves on
  context.clear_engine_calls()
  with_alt(function() enc(3, 1) end)
  assert_near(params:get("v1_buf_pos"), 0.25, 1e-6, "back at bookmark 2")
  assert_equal(local_value("S").lib.positions.last_recalled(1), 2, "still bookmark 2")
  assert_equal(scan_resets(context), 1, "one jump: no neighbor recalled on the way")
  params:set("v1_buf_pos", 0.9)
  with_alt(function() enc(3, -1) end)
  assert_near(params:get("v1_buf_pos"), 0.25, 1e-6, "either way")
  assert_equal(scan_resets(context), 2)
end)

-- #438 (1): the field recalls only when the shown bookmark changes
test("E3 past bookmark 1 or 4 sends no further t_scanReset (#438)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  params:set("v1_source", 2); set_running(1, true)
  to_field(9)
  enc(3, 4)   -- bookmark 4
  params:set("v1_buf_pos", 0.1)
  context.clear_engine_calls()
  enc(3, 1); enc(3, 3)
  assert_equal(scan_resets(context), 0, "past 4: no recall")
  assert_near(params:get("v1_buf_pos"), 0.1, 1e-6, "the voice stays where it is")
  enc(3, -3)   -- bookmark 1
  context.clear_engine_calls()
  enc(3, -1); enc(3, -2)
  assert_equal(scan_resets(context), 0, "past 1: no recall")
  assert_equal(local_value("S").lib.positions.last_recalled(1), 1)
end)

-- 3.4 (design §8.9): bm's recall waits for the beat or bar quantize_actions
-- names; detents meanwhile step from the bookmark that waits
test("bm's recall waits for the bar under quantize, and E3 steps on from the one that waits", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  params:set("v1_source", 2); set_running(1, true)
  to_field(9)
  params:set("quantize_actions", 3)  -- bar
  context.clock.run_for((1.5 - clock.get_beats()) * clock.get_beat_sec())
  context.clear_engine_calls()
  enc(3, 1)
  assert_equal(S.lib.positions.last_recalled(1), nil, "bookmark 1 waits")
  assert_equal(S.lib.ui_flash.text("header"), "v1 bm 1 at bar")
  enc(3, 1); enc(3, 1)
  assert_equal(S.lib.ui_flash.text("header"), "v1 bm 3 at bar", "two detents on: bookmark 3 waits in its place")
  redraw()
  assert_equal(field_named(context, "bm").value, "-", "the field shows what plays")
  assert_equal(scan_resets(context), 0, "nothing jumped yet")
  context.clock.run_for((4.02 - clock.get_beats()) * clock.get_beat_sec())
  assert_equal(S.lib.positions.last_recalled(1), 3, "bookmark 3 recalled at the bar")
  assert_near(params:get("v1_buf_pos"), 0.5, 1e-6)
  assert_equal(scan_resets(context), 1, "one jump")
  with_alt(function() enc(3, 1) end)
  assert_equal(scan_resets(context), 1, "ALT+E3's recall of the one shown waits too")
  context.clock.run_for((8.02 - clock.get_beats()) * clock.get_beat_sec())
  assert_equal(scan_resets(context), 2, "and lands at the next bar")
  assert_equal(S.lib.positions.last_recalled(1), 3)
end)

test("a grid key that replaces bm's waiting recall is where E3 steps from", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  S.buffers[1].seconds = 16
  params:set("v1_source", 2); set_running(1, true)
  to_field(9)
  params:set("quantize_actions", 3)  -- bar
  context.clock.run_for((1.5 - clock.get_beats()) * clock.get_beat_sec())
  enc(3, 1); enc(3, 1)
  assert_equal(S.lib.ui_flash.text("header"), "v1 bm 2 at bar", "bm's recall of bookmark 2 waits")
  S.lib.positions.strip_key(1, 1, 4, 1); S.lib.positions.strip_key(1, 1, 4, 0)
  assert_equal(S.lib.ui_flash.text("header"), "v1 bm 4 at bar", "a strip key's recall of 4 replaces it")
  enc(3, -1)
  assert_equal(S.lib.ui_flash.text("header"), "v1 bm 3 at bar", "E3 steps from 4, the one that waits, not from 2")
  context.clock.run_for((4.02 - clock.get_beats()) * clock.get_beat_sec())
  assert_equal(S.lib.positions.last_recalled(1), 3)
end)

test("the start field shows - for a file that fits and steps at the resolution it shows", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local buffers = local_value("buffers")
  context.audio.register("/tmp/ten.wav", { channels = 2, frames = 48000 * 10, rate = 48000 })
  load_buffer(1, "/tmp/ten.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 10))
  to_field(10)
  redraw()
  assert_equal(field_named(context, "start").value, "-", "a file that fits")
  context.clear_engine_calls()
  enc(3, 5); context.clock.run_for(0.5)
  assert_equal(buffers[1].start, 0, "E3 does nothing")
  assert_equal(#context.calls_named("loadBuffer"), 0)
  context.audio.register("/tmp/hour.wav", { channels = 2, frames = 48000 * 3600, rate = 48000 })
  load_buffer(1, "/tmp/hour.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 2, 16))
  context.clear_engine_calls()
  local function shown() redraw(); return field_named(context, "start").value end
  local function fine(d) with_alt(function() enc(3, d) end) end
  -- below 10 s: hundredths; E3 a tenth, ALT+E3 a hundredth
  enc(3, 1); assert_equal(shown(), "0.10s", "E3 below 10 s: a tenth")
  fine(5); assert_equal(shown(), "0.15s", "ALT+E3 below 10 s: a hundredth")
  for _ = 1, 20 do enc(3, 1) end
  assert_equal(shown(), "2.15s", "hundredths kept while E3 steps tenths")
  local set_start = local_value("S").lib.buffers.set_start
  set_start(1, 11)
  for _ = 1, 10 do enc(3, 1) end
  assert_equal(shown(), "12.0s", "from 10 s: tenths")
  fine(5); assert_equal(shown(), "12.5s", "ALT+E3 from 10 s: a tenth")
  assert_screen_layout(context, "BUFFER with a long file's start")
  assert_equal(#context.calls_named("loadBuffer"), 0, "no reload while E3 turns")
  context.clock.run_for(0.31)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "one reload 0.3 s after the last detent")
  assert_equal(loads[1].args[1], 0); assert_equal(loads[1].args[2], "/tmp/hour.wav")
  assert_near(loads[1].args[3], 12.5, 1e-6)
  for _ = 1, 30 do enc(3, -1) end
  assert_equal(shown(), "9.50s", "back below 10 s: hundredths")
  fine(5); assert_equal(shown(), "9.55s")
  -- from 100 s whole seconds; from 1000 s minutes and seconds; one second a detent
  set_start(1, 123.4); assert_equal(shown(), "123s", "from 100 s: whole seconds")
  enc(3, 1); assert_equal(shown(), "124s", "E3: a second")
  fine(-1); assert_equal(shown(), "123s", "ALT+E3: a second")
  set_start(1, 1234.4); assert_equal(shown(), "20:34", "from 1000 s: minutes and seconds")
  enc(3, 1); assert_equal(shown(), "20:35")
  fine(1); assert_equal(shown(), "20:36")
  set_start(1, 999.6); assert_equal(shown(), "16:40", "999.6 rounds to 1000 s")
  set_start(1, 9.996); assert_equal(shown(), "10.0s", "9.996 rounds to 10.0 s")
end)

-- #436: a row shows its name from what the slot holds, not from what it is
-- called: a sound file named "empty" is a file
test("a loaded file named empty shows its name; a slot with nothing shows -", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  load_buffer(1, "/tmp/empty"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 5))
  S.buffers[3].missing_path = "/gone/pad.wav"
  redraw()
  local rows = slot_rows(context)
  assert_equal(slot_row_text(context, rows[1]), "1 empty 5.0s", "the file's name")
  assert_equal(slot_row_text(context, rows[2]), "2 -", "an empty slot")
  assert_equal(slot_row_text(context, rows[3]), "3 pad missing", "a remembered file missing on start (#877)")
  -- a dub into an empty slot is take 2 once it has a length (#400)
  params:set("record_feedback", 50)
  record_buffer(2); context.polls.fire("recordState", -((1 * 4 + 1) * 8 + 1))
  redraw()
  assert_equal(slot_row_text(context, rows[2]), "2 - DUB", "nothing to name yet")
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, 0, 4)); redraw()
  assert_equal(slot_row_text(context, rows[2]), "2 take 2 DUB")
end)

test("the start field offers a start for a high-rate file the slot holds only part of (#326)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local buffers = local_value("buffers")
  -- 12 s at 96 kHz: a 16 s slot holds 8 s of it
  context.audio.register("/tmp/hi12.wav", { channels = 2, frames = 96000 * 12, rate = 96000 })
  load_buffer(1, "/tmp/hi12.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  to_field(10)
  redraw()
  assert_equal(field_named(context, "start").value, "0.00s", "a start, not -")
  for _ = 1, 60 do enc(3, 1) end
  redraw()
  assert_near(buffers[1].start, 4.0, 1e-9, "E3 reaches the file's last 8 s")
  assert_equal(field_named(context, "start").value, "4.00s")
end)

-- The stub measures with norns' font advances (#479), so "m" is its 6 px here
test("every start value keeps the start label whole", function()
  local ok, problem = pcall(function()
    for _, case in ipairs({ { tier = 16, file = 3600 }, { tier = 300, file = 3600 }, { tier = 300, file = 600 },
      { tier = 300, file = 6 * 3600 } }) do
      if case.tier ~= 16 then
        h.write_performance_active({ tier = "high", buffer_seconds = case.tier, max_grains = 128,
          history_seconds = 60, reason = "high: setting" })
      end
      local context = load_strata(); finish_startup(context); show_page("BUFFER")
      local path = "/tmp/long" .. case.file .. ".wav"
      context.audio.register(path, { channels = 2, frames = 48000 * case.file, rate = 48000 })
      load_buffer(1, path); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, case.tier))
      to_field(10)
      local set_start = local_value("S").lib.buffers.set_start
      local starts = {}
      for value = 0, 10, 0.01 do table.insert(starts, value) end
      for value = 10, 100, 0.1 do table.insert(starts, value) end
      for value = 100, case.file, 7 do table.insert(starts, value) end
      for _, edge in ipairs({ 9.994, 9.995, 9.999, 99.94, 99.95, 99.99, 999.4, 999.5, 5999.4, 5999.5, 59999.4,
        59999.5, case.file - case.tier }) do table.insert(starts, edge) end
      local where = case.file .. " s file on a " .. case.tier .. " s tier"
      for _, value in ipairs(starts) do
        set_start(1, value); redraw()
        local row = field_named(context, "start")
        assert_equal(row.label, "start", where .. ": the label whole at " .. value .. " (" .. tostring(row.value) .. ")")
      end
      -- every detent changes what is shown, both ways, in every band
      for _, value in ipairs({ 0.5, 9.95, 10, 55.5, 99.9, 100, 500, 999, 1000, 3000, 5999, 6000, 7000 }) do
        if value + 120 < case.file - case.tier then
          for _, step in ipairs({ { false, 1 }, { false, -1 }, { true, 1 }, { true, -1 } }) do
            set_start(1, value); redraw()
            local before = field_named(context, "start").value
            if step[1] then key(1, 1) end
            enc(3, step[2])
            if step[1] then key(1, 0) end
            redraw()
            local after = field_named(context, "start").value
            assert_true(after ~= before, string.format("%s: %s%+d at %s changes %s", where, step[1] and "ALT+E3 " or "E3 ",
              step[2], value, before))
          end
        end
      end
    end
  end)
  assert_true(ok, tostring(problem))
end)

test("ALT+K2 loads a random file, held it fills the empty slots; K2 held clears; a quick K2 opens the selector", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  assert_equal(local_value("BUFFER_PAGE").hold_seconds, 0.5)
  local randoms, fills = {}, 0
  S.lib.files.random_into = function(slot) table.insert(randoms, slot); return true end
  S.lib.files.fill_empty = function() fills = fills + 1; return 0 end
  enc(2, 2)   -- slot 3
  load_buffer(3, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 4))
  context.clear_engine_calls(); context.fileselect.last = nil
  -- a quick K2: the file selector
  context.set_time(100); key(2, 1); context.set_time(100.3); key(2, 0)
  assert_true(context.fileselect.last ~= nil, "a short K2 opens the file selector")
  assert_equal(#context.calls_named("clearBuffer"), 0, "and clears nothing")
  context.fileselect.close(); context.fileselect.last = nil
  -- K2 held: the slot cleared
  context.set_time(101); key(2, 1)
  assert_equal(#context.calls_named("clearBuffer"), 0, "nothing at the press")
  context.set_time(101.6); key(2, 0)
  assert_equal(context.fileselect.last, nil, "a held K2 opens nothing")
  local clears = context.calls_named("clearBuffer")
  assert_equal(#clears, 1, "a held K2 clears"); assert_equal(clears[1].args[1], 2, "the cursor slot (engine slot 2)")
  assert_equal(#randoms, 0, "and loads no random file")
  -- a quick ALT+K2: a random file
  context.clear_engine_calls()
  context.set_time(102); key(1, 1); key(2, 1)
  assert_equal(#randoms, 0, "nothing at the press")
  context.set_time(102.2); key(2, 0); key(1, 0)
  assert_equal(table.concat(randoms, " "), "3", "a short ALT+K2 loads a random file into the cursor slot")
  assert_equal(fills, 0)
  -- ALT+K2 held: every empty slot filled
  context.set_time(103); key(1, 1); key(2, 1); context.set_time(103.7); key(2, 0); key(1, 0)
  assert_equal(fills, 1, "a held ALT+K2 fills the empty slots")
  assert_equal(#randoms, 1, "and loads no random file into the cursor slot")
  assert_equal(#context.calls_named("clearBuffer"), 0, "no ALT+K2 clears")
  assert_equal(context.fileselect.last, nil, "nor opens the selector")
end)

test("ALT+K2 held from BUFFER to another page and back loads nothing", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  local fills, randoms = 0, 0
  S.lib.files.fill_empty = function() fills = fills + 1; return 0 end
  S.lib.files.random_into = function() randoms = randoms + 1; return true end
  context.set_time(100); key(1, 1); key(2, 1)
  show_page("SCENES"); show_page("BUFFER")
  context.set_time(100.2); key(2, 0); key(1, 0)
  assert_equal(randoms, 0, "a short ALT+K2 after the round trip loads nothing")
  context.set_time(101); key(1, 1); key(2, 1)
  show_page("SCENES"); show_page("BUFFER")
  context.set_time(101.7); key(2, 0); key(1, 0)
  assert_equal(fills, 0, "a held ALT+K2 after the round trip fills nothing")
  -- K2 held across a round trip clears nothing
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 4))
  context.clear_engine_calls()
  context.set_time(102); key(2, 1); show_page("SCENES"); show_page("BUFFER")
  context.set_time(102.7); key(2, 0)
  assert_equal(#context.calls_named("clearBuffer"), 0, "a held K2 after the round trip clears nothing")
end)

test("ALT+K3 saves the slot on release before 0.5 s and its loop region after it", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 4))
  context.clear_engine_calls()
  context.set_time(100); key(1, 1); key(3, 1)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "nothing at the press")
  context.set_time(100.2); key(3, 0); key(1, 0); redraw()
  local saves = context.calls_named("saveBufferRequest")
  assert_equal(#saves, 1, "a short ALT+K3 saves")
  assert_equal(saves[1].args[1], 0); assert_equal(saves[1].args[3], 0); assert_equal(saves[1].args[4], 1)
  assert_true(not saves[1].args[2]:find("-loop", 1, true), "the whole slot")
  assert_equal(hint_text(context), "saving buf 1")
  context.clear_engine_calls()
  context.set_time(101); key(1, 1); key(3, 1); context.set_time(101.7); key(3, 0); key(1, 0); redraw()
  saves = context.calls_named("saveBufferRequest")
  assert_equal(#saves, 1, "a held ALT+K3 saves the loop region")
  assert_true(saves[1].args[2]:match("%-buf1%-loop%.wav$") ~= nil, "to a -loop file: " .. saves[1].args[2])
  assert_equal(saves[1].args[3], 0); assert_equal(saves[1].args[4], 1)
  assert_equal(hint_text(context), "saving buf 1 loop")
  context.save_result((2 * 2 + 0) * 8 + 0); next_frame(context)
  assert_equal(hint_text(context), "saved buf 1 loop")
  -- busy while recording, held or not
  record_buffer(1); context.clear_engine_calls()
  context.set_time(110); key(1, 1); key(3, 1); context.set_time(110.7); key(3, 0); key(1, 0); redraw()
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "nothing saved while recording")
  assert_equal(local_value("S").lib.ui_flash.text("header"), "buf 1 busy")
end)

test("ALT+K2 keeps its release when K1 comes up first", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  local fills, randoms = 0, {}
  S.lib.files.fill_empty = function() fills = fills + 1; return 0 end
  S.lib.files.random_into = function(slot) table.insert(randoms, slot); return true end
  context.clear_engine_calls(); context.fileselect.last = nil
  context.set_time(100); key(1, 1); key(2, 1); key(1, 0); context.set_time(100.2); key(2, 0)
  assert_equal(table.concat(randoms, " "), "1", "a short ALT+K2 loads a random file")
  assert_equal(#context.calls_named("clearBuffer"), 0, "and clears nothing")
  assert_equal(context.fileselect.last, nil, "no file selector")
  context.set_time(101); key(1, 1); key(2, 1); key(1, 0); context.set_time(101.7); key(2, 0)
  assert_equal(fills, 1, "a held ALT+K2 fills")
  assert_equal(#randoms, 1)
  assert_equal(context.fileselect.last, nil, "still no file selector")
end)

test("K3 records, stops and cancels while armed; the hint follows", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  redraw(); assert_equal(hint_text(context), "K2:ld/clr K3:rec")
  params:set("record_threshold", 2)   -- waits for -48 dB: armed
  context.clear_engine_calls(); tap(3)
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "K3 records")
  assert_equal(local_value("S").lib.record.state(1).phase, "armed")
  redraw(); assert_equal(hint_text(context), "K2:ld/clr K3:stop", "stop while armed")
  tap(3)
  assert_equal(#context.calls_named("stopRecord"), 1, "K3 again cancels the armed recording")
  assert_equal(context.calls_named("stopRecord")[1].args[1], 0)
  redraw(); assert_equal(hint_text(context), "K2:ld/clr K3:...", "while the take finishes")
  context.polls.fire("recordState", -((1 * 4 + 3) * 8 + 0))   -- canceled
  redraw(); assert_equal(hint_text(context), "K2:ld/clr K3:rec")
  params:set("record_threshold", 1)
  tap(3); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:stop", "stop while recording")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:rnd/fill K3:sv/trim", "with ALT held")
  key(1, 0)
end)

test("the rec, thr and sync fields show their values", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  for _, case in ipairs({ { 1, "in" }, { 2, "pre" }, { 3, "post" }, { 6, "v3" }, { 10, "v7" } }) do
    params:set("record_source", case[1]); redraw()
    assert_equal(field_named(context, "rec").value, case[2], "record source " .. case[1])
  end
  to_field(7)
  redraw(); assert_equal(field_named(context, "thr").value, "off")
  params:set("record_threshold", 6); redraw()
  assert_equal(field_named(context, "thr").value, "-24dB")
  assert_equal(field_named(context, "sync").value, "off")
  params:set("record_sync", 3); redraw()
  assert_equal(field_named(context, "sync").value, "bar")
  assert_equal(field_named(context, "loop").value, "off")
  params:set("record_loop", 2); redraw()
  assert_equal(field_named(context, "loop").value, "on")
end)

test("the selected voice's bookmarks tick at y 29-30, the last recalled at 15", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local function ticks()
    local found = {}
    for _, rect in ipairs(context.screen.rects) do
      if rect.y == 29 and rect.h == 2 and rect.w == 1 then found[rect.x] = rect.level end
    end
    return found
  end
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 12))  -- ticks need audio (#433)
  params:set("v1_source", 2); redraw()
  local found = ticks()
  for _, x in ipairs({ 60, 76, 92, 108 }) do assert_equal(found[x], 6, "a tick at x " .. x) end
  local S = local_value("S")
  S.lib.positions.recall_bookmark(1, 2); redraw()
  found = ticks()
  assert_equal(found[76], 15, "the last recalled bright"); assert_equal(found[60], 6)
  params:set("v1_source", 3); redraw()
  assert_equal(next(ticks()), nil, "voice 1 on another slot: none")
end)

test("the waveform draws 64 columns with the loop brighter and a flat line when empty", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  slot_with_peaks(context, 0.5)
  params:set("v1_source", 2)
  params:set("v1_loop_start", 0.25); params:set("v1_loop_length", 0.5)
  redraw()
  local columns, count = waveform_columns(context), 0
  for x = 60, 123 do
    local line = columns[x]
    assert_true(line ~= nil, "a column at x " .. x)
    count = count + 1
    assert_equal(math.min(line.y1, line.y2), 15, "half-height 4 above y 19")
    assert_equal(math.max(line.y1, line.y2), 23, "and below it")
    assert_equal(line.level, (x >= 76 and x <= 107) and 8 or 3, "the loop brighter at x " .. x)
  end
  assert_equal(count, 64)
  params:set("v1_source", 1); redraw()
  columns = waveform_columns(context)
  for x = 60, 123 do assert_equal(columns[x].level, 6, "no selected voice on the slot: level 6") end
  enc(2, 1); redraw()   -- slot 2, empty
  local flat
  for _, line in ipairs(h.drawn_lines(context)) do
    if line.y1 == 19 and line.y2 == 19 and line.x1 == 60 and line.x2 == 123 then flat = line end
  end
  assert_true(flat ~= nil and flat.level == 1, "an empty slot: a flat line at level 1")
  assert_equal(next(waveform_columns(context)), nil, "and no columns")
end)

test("each running voice on the slot draws its playhead, the selected one at 15", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 12))  -- heads need audio (#433)
  params:set("v1_source", 2); params:set("v3_source", 2)
  params:set("v1_buf_pos", 0.25); params:set("v3_buf_pos", 0.5)
  params:set("v1_grain_spread", 0.25)
  set_running(1, true); set_running(3, true)
  redraw()
  local heads = head_lines(context)
  assert_true(heads[76] ~= nil and heads[76].level == 15, "the selected voice's head at 15")
  assert_true(heads[92] ~= nil and heads[92].level == 11, "another voice's at 11, over the loop's 8")
  local spread
  for _, line in ipairs(h.drawn_lines(context)) do
    if line.y1 == 28 and line.y2 == 28 and line.x1 == 68 and line.x2 == 84 then spread = line end
  end
  assert_true(spread ~= nil and spread.level == 4, "voice 1's spread at y 28, level 4")
  set_running(1, false); set_running(3, false)
  -- the slot, emptied, recording playably: a dotted record head
  clear_buffer(1)
  params:set("record_feedback", 50)
  context.set_time(200); record_buffer(1); context.set_time(202)   -- 2 s of 8
  redraw()
  local dots = {}
  for _, rect in ipairs(context.screen.rects) do
    if rect.x == 76 and rect.w == 1 and rect.h == 1 and rect.level == 12 then table.insert(dots, rect.y) end
  end
  table.sort(dots)
  assert_equal(table.concat(dots, " "), "11 13 15 17 19 21 23 25 27", "every other pixel at the record head")
end)

-- #438 (4): the selected voice's head is drawn last, so it is the one seen
-- where two heads share a column
test("where two heads share a column the selected voice's is drawn last (#438)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 12))
  -- voice 1 (selected) and voice 3 at one place: drawn in voice order,
  -- voice 3's line would come last and cover the selected one's
  params:set("v1_source", 2); params:set("v3_source", 2)
  params:set("v1_buf_pos", 0.25); params:set("v3_buf_pos", 0.25)
  set_running(1, true); set_running(3, true)
  redraw()
  local last
  for _, line in ipairs(h.drawn_lines(context)) do
    if line.x1 == 76 and line.x2 == 76 and math.min(line.y1, line.y2) == 11 and math.max(line.y1, line.y2) == 27 then
      last = line
    end
  end
  assert_true(last ~= nil, "a head at x 76")
  assert_equal(last.level, 15, "the last line drawn at x 76 is the selected voice's (voice 1)")
end)

test("BUFFER animates while a voice reads the cursor slot or it records", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local record = local_value("S").registry.pages[local_value("UI_PAGES").index.BUFFER]
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 12))  -- a slot with audio (#433)
  set_running(1, false)
  assert_true(record.animates ~= nil and not record.animates(), "nothing moves")
  params:set("v1_source", 2); set_running(1, true)
  assert_true(record.animates(), "voice 1 runs on the cursor slot")
  set_running(1, false)
  assert_true(not record.animates(), "stopped")
  params:set("v1_source", 1)
  params:set("record_feedback", 50); record_buffer(1)
  assert_true(record.animates(), "the slot records playably")
end)

-- #433: heads, spreads and ticks were drawn, and the page redrew every
-- frame, over a slot with no audio, while the grid's row stayed dark
test("an empty slot draws no head, spread or tick and does not animate; nor does a replace take (#433)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  local record = S.registry.pages[local_value("UI_PAGES").index.BUFFER]
  local function draws_in_a_second()
    context.clock.run_for(0.2)
    local counter = count_screen_draws()
    context.clock.run_for(1)
    counter.restore()
    return counter.screen
  end
  local function spreads_and_ticks()
    local count = 0
    for _, line in ipairs(h.drawn_lines(context)) do if line.y1 == 28 and line.y2 == 28 then count = count + 1 end end
    for _, rect in ipairs(context.screen.rects) do if rect.y == 29 and rect.h == 2 then count = count + 1 end end
    return count
  end
  params:set("v1_source", 2); set_running(1, true)   -- voice 1 on slot 1, which holds nothing
  params:set("v1_grain_spread", 0.25)
  redraw()
  assert_equal(next(head_lines(context)), nil, "no head over the flat line")
  assert_equal(spreads_and_ticks(), 0, "no spread, no bookmark tick")
  assert_true(not record.animates(), "nothing moves on an empty slot")
  assert_equal(draws_in_a_second(), 0, "no frame draws it")
  assert_equal(S.lib.positions.grid_level(1, 1, 16), 0, "as the grid's row for it is dark")
  -- a replace take on the cursor slot plays nothing and has no head
  record_buffer(1)
  assert_equal(S.lib.playheads.record_head(1), nil, "a replace take has no record head")
  assert_true(not record.animates(), "a replace take: nothing moves")
  assert_equal(draws_in_a_second(), 0, "no frame draws it")
  -- the slot reports audio: the head, its spread and the ticks show, and it moves
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 12))
  redraw()
  local heads = head_lines(context)
  assert_true(next(heads) ~= nil, "a head once the slot holds audio")
  assert_equal(spreads_and_ticks(), 5, "its spread and the four ticks")
  assert_true(record.animates(), "and the page animates")
  assert_equal(draws_in_a_second(), 15)
end)

test("slot rows show ARM, REC, DUB and LOOP", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  params:set("record_threshold", 2); record_buffer(1)
  params:set("record_threshold", 1); record_buffer(2)
  params:set("record_feedback", 50); record_buffer(3)
  params:set("record_loop", 2); record_buffer(4)
  local function state_text(slot)
    local rows = slot_rows(context)
    for _, entry in ipairs(texts_on_row(context, rows[slot])) do
      if entry.align == "right" and entry.x == 124 then return entry.text end
    end
  end
  redraw()
  assert_equal(state_text(1), "ARM"); assert_equal(state_text(2), "REC"); assert_equal(state_text(3), "DUB")
  assert_screen_layout(context, "BUFFER with ARM, REC and DUB")
  enc(2, 3); redraw()
  assert_equal(state_text(4), "LOOP")
end)


test("BUFFER's measured widths are bounded", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  context.audio.register("/tmp/hour.wav", { channels = 2, frames = 48000 * 3600, rate = 48000 })
  load_buffer(1, "/tmp/hour.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 16))
  to_field(10)
  local set_start = local_value("S").lib.buffers.set_start
  local stub_extents, probes = screen.text_extents, 0
  screen.text_extents = function(text)
    if text == "0.10s" then probes = probes + 1 end
    return stub_extents(text)
  end
  set_start(1, 0.1); redraw(); redraw()
  local first = probes
  for index = 1, 300 do set_start(1, 0.1 + index / 100); redraw() end
  set_start(1, 0.1); redraw()
  screen.text_extents = stub_extents
  assert_equal(first, 1, "a text is measured once")
  assert_equal(probes, 2, "after 300 other texts the cache was cleared, so it is measured again")
end)


test("the hint row names what a held key's release will do, and changes at 0.5 s", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  S.lib.files.random_into = function() return true end
  local record = S.registry.pages[local_value("UI_PAGES").index.BUFFER]
  local function row(expected, message)
    assert_equal(hint_text(context), expected, message)
    assert_screen_layout(context, "BUFFER hold hint " .. expected)
  end
  context.set_time(100); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "nothing down")
  assert_true(not record.animates(), "nothing moves, nothing is down")
  key(2, 1); redraw()
  row("K2 up: load", "K2 down short")
  assert_true(record.animates(), "the page animates while K2 is down")
  context.set_time(100.6); next_frame(context)
  row("K2 up: clear", "K2 down 0.5 s")
  key(2, 0); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "K2 up: the page's own hints")
  assert_true(not record.animates(), "and it stops animating")
  -- ALT+K2
  context.set_time(110)
  key(1, 1); key(2, 1); redraw()
  row("K2 up: random", "ALT+K2 short")
  context.set_time(110.6); next_frame(context)
  row("K2 up: fill", "ALT+K2 held")
  key(2, 0); key(1, 0)
  -- ALT+K3
  context.set_time(120)
  key(1, 1); key(3, 1); redraw()
  row("K3 up: save", "ALT+K3 short")
  assert_true(record.animates(), "animates while ALT+K3 is down")
  context.set_time(120.6); next_frame(context)
  row("K3 up: save loop", "ALT+K3 held")
  key(3, 0); key(1, 0); redraw()
  assert_true(not record.animates(), "all up")
  -- plain K3 has no hold
  context.set_time(130); key(3, 1); redraw()
  assert_true(hint_text(context) ~= "K3 up: save", "plain K3 shows no hold hint")
end)

test("the menu opening ends the hold hint", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  local record = S.registry.pages[local_value("UI_PAGES").index.BUFFER]
  context.set_time(100)
  key(2, 1); redraw()
  assert_equal(hint_text(context), "K2 up: load")
  _menu.set_mode(true); _menu.set_mode(false); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "the menu took the key")
  assert_true(not record.animates(), "nothing moves on the slot")
  key(2, 1); show_page("SCENES"); show_page("BUFFER"); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "a page change took the key")
  assert_true(not record.animates())
end)


test("a hints flash covers the hold hint, which returns when the flash ends", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  context.set_time(100)
  key(2, 1); redraw()
  assert_equal(hint_text(context), "K2 up: load")
  buffer_page_flash("buf 1 empty"); redraw()
  assert_equal(hint_text(context), "buf 1 empty", "the flash covers the hold hint")
  context.set_time(101.6); redraw()
  assert_equal(hint_text(context), "K2 up: clear", "the hold hint returns, now past 0.5 s, once the flash ends")
  key(2, 0)
  -- holding a key never suppresses a flash
  key(2, 1); buffer_page_flash("buf 2 busy"); redraw()
  assert_equal(hint_text(context), "buf 2 busy", "a flash raised while a key is down shows")
  key(2, 0)
end)

test("the ALT hold hints last until the key comes up, even after K1", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  S.lib.files.fill_empty = function() return true end
  context.set_time(100)
  key(1, 1); key(2, 1); key(1, 0); redraw()
  assert_equal(hint_text(context), "K2 up: random", "ALT+K2 with K1 up first")
  context.set_time(100.6); next_frame(context)
  assert_equal(hint_text(context), "K2 up: fill")
  key(2, 0); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "back to the page's hints")
  context.set_time(110)
  key(1, 1); key(3, 1); key(1, 0); redraw()
  assert_equal(hint_text(context), "K3 up: save", "ALT+K3 with K1 up first")
  context.set_time(110.6); next_frame(context)
  assert_equal(hint_text(context), "K3 up: save loop")
  key(3, 0)
  context.set_time(113); redraw()  -- the save's flash (the slot is empty) has ended
  assert_equal(hint_text(context), "K2:ld/clr K3:rec")
end)

test("a key released on another page, and K2 opening the file selector, leave the page's own hints", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  local record = S.registry.pages[local_value("UI_PAGES").index.BUFFER]
  context.set_time(100)
  key(2, 1); show_page("SCENES"); key(2, 0); show_page("BUFFER"); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "released on another page")
  assert_true(not record.animates(), "nothing animates for the key")
  assert_equal(context.fileselect.last, nil, "and no selector opened")
  key(2, 1); key(2, 0)
  assert_true(context.fileselect.last ~= nil, "a short K2 release opens the selector")
  context.fileselect.close(); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "after the selector closes")
  assert_true(not record.animates(), "and nothing animates for the key")
end)

test("plain K3 shows no hold hint", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  context.set_time(100)
  key(3, 1); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:stop", "the page's own hints, K3 now stops the take")
  key(3, 0)
end)

-- A started script on BUFFER with the doubles of what the slices field
-- and the marks read (h.slice_doubles' editor ones: a slot's markers, its
-- settings' mode and the frames, its seconds at 48 kHz), set as fields of
-- the real modules
local function with_slice_doubles()
  local context = load_strata(); finish_startup(context)
  local fake = h.slice_doubles(local_value("S"), nil, { editor = true })
  show_page("BUFFER")
  return context, fake
end

test("BUFFER's slices field shows the mode and the count, -- for an empty slot", function()
  local context, fake = with_slice_doubles()
  local S = local_value("S")
  to_field(12)
  redraw()
  assert_equal(field_named(context, "slices").value, "--", "an empty slot")
  assert_true(field_named(context, "slices").cursor)
  -- the final review's Lua B, Minor 3: K3 opens nothing on an empty slot
  assert_equal(hint_text(context), "K2:ld/clr", "an empty slot's slices field names no K3")
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 2))
  redraw(); assert_equal(field_named(context, "slices").value, "off", "audio, no slices")
  S.lib.samples.settings(1).mode, fake.markers[1] = 2, { 0, 1, 2, 3 }
  redraw(); assert_equal(field_named(context, "slices").value, "eq 4")
  S.lib.samples.settings(1).mode = 3
  fake.markers[1] = {}
  for k = 1, 64 do fake.markers[1][k] = (k - 1) * 1000 end
  redraw(); assert_equal(field_named(context, "slices").value, "tr 64")
  assert_equal(field_named(context, "slices").label, "slices", "the label whole beside its widest value")
  assert_screen_layout(context, "BUFFER's slices field at its widest")
  assert_equal(hint_text(context), "K2:ld/clr K3:edit", "K3 edits on the slices field")
end)

test("BUFFER's waveform marks slice starts", function()
  local context, fake = with_slice_doubles()
  local S = local_value("S")
  local page = local_value("BUFFER_PAGE")
  local folder = S.lib.scenes.scene_data_dir
  util.make_dir(folder)
  local values = {}
  for index = 1, S.constants.WAVEFORM_POINTS do values[index] = "0.500" end
  local file = assert(io.open(folder .. "buf1.peaks", "w"))
  file:write("strata-peaks 1\nslot 1\nframes 96000\nrate 48000\ngeneration 1\npeaks " .. table.concat(values, " ") .. "\n")
  file:close()
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 2))
  context.clock.run_for(0.2)
  local function marks()
    redraw()
    local xs = {}
    for _, rect in ipairs(context.screen.rects) do
      if rect.y == 10 and rect.h == 1 and rect.w == 1 then table.insert(xs, rect.x) end
    end
    table.sort(xs)
    return table.concat(xs, " ")
  end
  assert_equal(marks(), "", "no slices: no marks")
  S.lib.samples.settings(1).mode, fake.markers[1] = 2, { 0, 24000, 48000, 72000 }
  assert_equal(marks(), "60 76 92 108", "a pixel at y 10 over each column holding a start")
  fake.markers[1] = { 0, 100, 24000 }
  assert_equal(marks(), "60 76", "two starts in one column: one pixel")
  S.buffer_page.slot = 2
  assert_equal(marks(), "", "the slot shown's starts only")
end)



-- #866: a key held on BUFFER while a modal owner covers the page (a grid's
-- step editor) is forgotten at the push: its release after the pop clears
-- nothing and opens nothing, and the hint is the plain one
test("a K2 held on BUFFER across a covering owner is forgotten: no clear, no selector, the plain hint", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  enc(2, 2)   -- slot 3
  load_buffer(3, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 4))
  context.clear_engine_calls(); context.fileselect.last = nil
  context.set_time(100); key(2, 1)
  S.lib.pages_seq.open_step_editor(1, 1, 1)
  S.lib.pages_seq.close_step_editor(1)
  context.set_time(100.6)
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "no hold hint for a forgotten press")
  key(2, 0)
  assert_equal(#context.calls_named("clearBuffer"), 0, "the release clears nothing")
  assert_equal(context.fileselect.last, nil, "and opens no selector")
end)

-- A registered invariant's check, by its name (nil while it holds)
local function invariant(S, name)
  for _, record in ipairs(S.registry.invariants) do
    if record.name == name then return record.fn() end
  end
  error("no " .. name .. " invariant")
end

-- 3.9 (#902): the file selector is open exactly while its callback and
-- Strata's saved key and enc are set
test("the file selector invariant: open exactly while its callback and the saved key and enc are set", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  local page = S.BUFFER_PAGE
  assert_equal(invariant(S, "file selector"), nil, "closed, with nothing kept")
  tap(2)
  assert_true(page.file_selector_open, "a quick K2 opens the selector")
  assert_equal(invariant(S, "file selector"), nil, "open, with its callback and Strata's key and enc")
  context.fileselect.last.callback("cancel")
  assert_equal(invariant(S, "file selector"), nil, "closed again by its callback")
  h.allow_broken_invariants("the test breaks the file selector invariant on purpose")
  local kept = {file_selector_callback = function() end, script_key = key, script_enc = enc}
  local function open_with_all()
    page.file_selector_open = true
    for field, value in pairs(kept) do page[field] = value end
  end
  open_with_all()
  assert_equal(invariant(S, "file selector"), nil, "open with all three holds")
  -- each field alone: open with it missing, then closed with it alone set
  for _, field in ipairs({"file_selector_callback", "script_key", "script_enc"}) do
    open_with_all()
    page[field] = nil
    local problem = invariant(S, "file selector") or ""
    assert_true(problem:find("open but " .. field, 1, true), "open with no " .. field .. " is reported: " .. problem)
    close_buffer_file_selector()
    page[field] = kept[field]
    problem = invariant(S, "file selector") or ""
    assert_true(problem:find("closed but " .. field, 1, true), "closed with " .. field .. " set is reported: " .. problem)
    page[field] = nil
  end
  page.file_selector_open = 1
  local problem = invariant(S, "file selector") or ""
  assert_true(problem:find("file_selector_open is 1", 1, true), "an open flag that is no boolean is reported: " .. problem)
  close_buffer_file_selector()
  assert_equal(invariant(S, "file selector"), nil, "the close clears all four")
end)

-- #959: BUFFER's ALT keys act at their release alone, so the record has no
-- alt_key (key() marks an ALT press and routes its release to
-- alt_key_release whether or not the page has one), and no function of the
-- page is empty
test("BUFFER has no alt_key: its ALT keys act at the release alone, and no function of the page is empty", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  local record = S.registry.pages[S.constants.UI_PAGES.index.BUFFER]
  assert_equal(record.alt_key, nil, "the record has no alt_key")
  assert_true(record.alt_key_release ~= nil, "it acts in alt_key_release")
  local randoms = {}
  S.lib.files.random_into = function(slot) table.insert(randoms, slot); return true end
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 4))
  context.clear_engine_calls(); context.fileselect.last = nil
  context.set_time(100); key(1, 1); key(2, 1)
  assert_equal(#randoms, 0, "ALT+K2's press does nothing")
  assert_equal(S.key_press_alt[2], true, "the press is marked an ALT press")
  context.set_time(100.2); key(2, 0)
  assert_equal(table.concat(randoms, " "), "1", "ALT+K2's release loads a random file")
  key(3, 1)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "ALT+K3's press saves nothing")
  assert_equal(#context.calls_named("recordBufferRequest"), 0, "nor records (the page's key never runs)")
  context.set_time(100.4); key(3, 0); key(1, 0)
  assert_equal(#context.calls_named("saveBufferRequest"), 1, "ALT+K3's release saves")
  assert_equal(context.fileselect.last, nil, "no ALT key opened the selector")
  local source
  for _, file in ipairs(h.read_lua_sources()) do
    if file.path == "lib/pages/buffer.lua" then source = h.sync_check.sanitize_lua(file.text) end
  end
  assert_true(source ~= nil, "the page's source is read")
  local empty = {}
  for name in source:gmatch("function%s+([%w_.:]*)%s*%([^)]*%)%s*end") do empty[#empty + 1] = name end
  assert_equal(#empty, 0, "empty functions in lib/pages/buffer.lua: " .. table.concat(empty, ", "))
end)

-- #877: a slot whose remembered file was not found on start (status
-- "missing") names the file it waits for and says missing, on the cursor
-- row and on another, never the empty slot's "-"
test("a missing slot's row says so", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  S.buffers[1].missing_path = "/x/gone.wav"
  S.buffers[2].missing_path = "/x/a_very_long_sample_name_that_is_gone.wav"
  params:set("v1_source", 2); params:set("v2_source", 2)   -- voices 1 and 2 read slot 1
  redraw()
  assert_equal(S.lib.buffers.status(1), "missing")
  local rows = slot_rows(context)
  -- (missing is wide: the readers' list, v1+, just fits beside the name's first 12 px, measured
  -- by its ink as a norns measures it, #1377)
  assert_equal(slot_row_text(context, rows[1]), "1 go v1+ missing", "the cursor row: the file and missing")
  local second = slot_row_text(context, rows[2])
  assert_true(second:match("^2 a_v") and second:match(" missing$"), "another row, its name cut: " .. second)
  assert_equal(slot_row_text(context, rows[3]), "3 -", "an empty slot is still -")
  -- a remembered path with no file name (ends in /): "-" for the name (#877 review)
  S.buffers[3].missing_path = "/x/folder/"; redraw()
  assert_equal(slot_row_text(context, rows[3]), "3 - missing", "no name: -, and missing")
  assert_screen_layout(context, "BUFFER with missing slots")
end)

-- #905: a named load the engine reported no audio for, a second after it
-- (status "unsettled", a later report adopts it), says wait, never 0.0s
test("an unsettled row has a word", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  context.set_time(50)
  load_buffer(2, "/tmp/slow.wav")
  context.set_time(51.5)
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 0))
  assert_equal(S.lib.buffers.status(2), "unsettled")
  redraw()
  local rows = slot_rows(context)
  assert_equal(slot_row_text(context, rows[2]), "2 slow wait", "a word for the length")
  assert_true(not h.screen_shows(context, "0.0s"), "no 0.0s")
  -- a later report of audio adopts it
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 3)); redraw()
  assert_equal(slot_row_text(context, rows[2]), "2 slow 3.0s", "then its length")
end)

-- #905: a slot whose save the engine has not reported shows saving in
-- place of its length, past the saving flash's 1.5 s, until the save's
-- bufferSaveResult report (written or failed)
test("a slot being saved shows saving until its report", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  load_buffer(2, "/tmp/a_long_drone_name.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 16))
  enc(2, 1)   -- the cursor on slot 2
  with_alt(function() tap(3) end); next_frame(context)
  assert_equal(#context.calls_named("saveBufferRequest"), 1, "ALT+K3 saved")
  local rows = slot_rows(context)
  local function value() local parts = {}; for word in slot_row_text(context, rows[2]):gmatch("%S+") do parts[#parts + 1] = word end; return parts[#parts] end
  assert_equal(value(), "saving", "the row says saving")
  assert_screen_layout(context, "BUFFER with a slot saving")
  context.clock.run_for(5); next_frame(context)
  assert_equal(hint_text(context), "K2:ld/clr K3:rec", "the saving flash has ended")
  assert_equal(value(), "saving", "the row still says saving")
  enc(2, -1); next_frame(context)   -- off the cursor row
  rows = slot_rows(context)
  assert_equal(value(), "saving", "on another row too")
  assert_screen_layout(context, "BUFFER with a slot saving off the cursor")
  context.save_result((1 * 2 + 0) * 8 + 1); next_frame(context)
  assert_equal(value(), "16.0s", "the report ends it: the length again")
  -- a failed save's report ends it too
  enc(2, 1); with_alt(function() tap(3) end); next_frame(context)
  assert_equal(value(), "saving")
  context.save_result((2 * 2 + 1) * 8 + 1); next_frame(context)
  assert_equal(value(), "16.0s", "a failure's report ends it")
end)


-- #2105: what a row names and how bright it is comes from lib/buffers.lua
-- (S.lib.buffers.row). Every state reads as on 8ba667b4, and a take bound
-- provisionally from a repeat of the old length, with no report showing it
-- reached the engine and its check still able to find it lost, reads as
-- an undecided slot: "-", wait, dim
local function row_of(context, slot)
  redraw()
  local page = local_value("BUFFER_PAGE")
  local rows = slot_rows(context)
  local level
  for _, entry in ipairs(texts_on_row(context, rows[slot])) do
    if entry.x >= page.slot_x then level = entry.level end
  end
  return slot_row_text(context, rows[slot]), level
end
local function slot2_report(context, number, seconds)
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, number, seconds))
end
local function slot2_record_state(context, state)
  local number = local_value("S").buffers[2].records_sent
  context.polls.fire("recordState", -(((number * 4) + state) * 8 + 1))
end
-- slot 2 holds good.wav (4 s); the test answers every check
local function paced_good_slot()
  local context = load_strata({ data_subdir = "rows-" .. math.random(1, 1e9), paced_engine = true })
  finish_startup(context); show_page("BUFFER")
  context.clock.run_for(1)
  local S = local_value("S")
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); slot2_report(context, 1, 4)
  context.clock.run_for(4)
  context.engine_answers_checks = false
  return context, S, S.buffers[2]
end
local ROW_STATES = {
  {name = "empty", row = "2 -", level = 2, make = function()
    local context = load_strata(); finish_startup(context); show_page("BUFFER")
    return context
  end},
  {name = "a loaded file", row = "2 good 4.0s", level = 6, make = paced_good_slot},
  {name = "a named load not reported yet", row = "2 slow wait", level = 2, make = function()
    local context = load_strata(); finish_startup(context); show_page("BUFFER")
    context.set_time(50); load_buffer(2, "/tmp/slow.wav")
    context.set_time(51.5); slot2_report(context, 1, 0)
    return context
  end},
  {name = "a take", row = "2 take 2 2.0s", level = 6, make = function()
    local context, S, buffer = paced_good_slot()
    params:set("record_duration", 2)
    record_buffer(2); context.clock.run_for(0.2)
    slot2_record_state(context, 1); slot2_report(context, buffer.loads_sent, 0)
    context.clock.run_for(2.1)
    slot2_report(context, buffer.loads_sent, 2); slot2_record_state(context, 2)
    assert_equal(S.lib.buffers.status(2), "loaded", "the take settled")
    return context
  end},
  {name = "recording", row = "2 good REC", level = 6, make = function()
    local context, _, buffer = paced_good_slot()
    record_buffer(2); context.clock.run_for(0.2)
    slot2_record_state(context, 1); slot2_report(context, buffer.loads_sent, 0)
    return context
  end},
  {name = "finishing", row = "2 good REC", level = 6, make = function()
    local context, S, buffer = paced_good_slot()
    record_buffer(2); context.clock.run_for(0.2)
    slot2_record_state(context, 1); slot2_report(context, buffer.loads_sent, 0)
    context.clock.run_for(0.5); record_buffer(2)   -- K3
    assert_equal(S.lib.buffers.status(2), "finishing")
    return context
  end},
  {name = "undecided", row = "2 - wait", level = 2, make = function()
    local context, S, buffer = paced_good_slot()
    context.engine_answers_checks = true
    local rate = S.constants.NORNS_SAMPLE_RATE
    for _, name in ipairs({"a", "b"}) do
      context.audio.register("/tmp/" .. name .. ".wav", {channels = 2, frames = 6 * rate, rate = rate})
    end
    context.clear_engine_calls()
    context.lose_engine_call("loadBuffer")
    load_buffer(2, "/tmp/a.wav"); context.clock.run_for(0.1)
    load_buffer(2, "/tmp/b.wav"); context.clock.run_for(0.5)
    local number = context.engine_commands_area.loads[1]
    slot2_report(context, number, 0); slot2_report(context, number, 6)
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
    slot2_report(context, buffer.loads_sent, 6)
    context.polls.fire("bufferLoadFailed", (buffer.loads_sent * 2) * S.constants.NUM_BUFFERS + 1)
    context.clock.run_for(2)
    slot2_report(context, buffer.loads_sent, 6)
    assert_equal(S.lib.buffers.status(2), "unsettled", "undecided")
    assert_true(not buffer.loaded and buffer.path == nil, "no file named")
    return context
  end},
  {name = "an unconfirmed take", row = "2 - wait", level = 2, make = function()
    local context, S, buffer = paced_good_slot()
    context.lose_engine_call("recordBufferRequest")
    record_buffer(2); context.clock.run_for(1.2); slot2_report(context, buffer.loads_sent, 4)
    record_buffer(2)   -- K3
    for _ = 1, 2 do context.clock.run_for(2.25); slot2_report(context, buffer.loads_sent, 4) end
    context.clock.run_for(2)   -- past the fallback, no check answered
    assert_true(buffer.loaded and buffer.take_number == buffer.records_sent, "bound inside, provisionally (#1694)")
    return context
  end},
}
for _, case in ipairs(ROW_STATES) do
  test("a row's name and level come from the buffers: " .. case.name .. " (#2105)", function()
    local context = case.make()
    local text, level = row_of(context, 2)
    assert_equal(text, case.row, case.name)
    assert_equal(level, case.level, case.name .. ": its level")
    assert_screen_layout(context, "BUFFER: " .. case.name)
  end)
end

end
