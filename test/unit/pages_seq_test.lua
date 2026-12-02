-- test/unit/pages_seq_test.lua
-- The SEQ page (lib/pages/seq.lua): the seven pattern rows, the step
-- cursor, E2/E3/K2/K3 and their ALT layer, the tempo in the header; its
-- rings are in arc_pages_test.lua
-- Run alone: lua test/run.lua pages_seq

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, local_value, finish_startup = h.load_strata, h.local_value, h.finish_startup
local show_page, hint_text, tap, assert_screen_layout = h.show_page, h.hint_text, h.tap, h.assert_screen_layout

-- The layout the brief fixes: cells 4x4 px, 6 px apart from x 10; rows 5 px
-- apart from y 13 (#921: 6 px before, the status line took the room)
local CELLS_X, CELL_SPACING, CELL_SIZE, ROWS_Y, ROW_SPACING = 10, 6, 4, 13, 5

local function cell_x(step) return CELLS_X + (step - 1) * CELL_SPACING end
local function row_y(voice_idx) return ROWS_Y + (voice_idx - 1) * ROW_SPACING end

-- The box a norns lights at x, y with size w x h (nil if none), as {x, y,
-- w, h, level, filled}: its edges lit at one level, filled when its inside
-- is too (#1380: the pixels, as an outline is a box and its inside drawn
-- the other way round in one fill with its level's other boxes); a box
-- with no inside, all lit, is filled
local function rect_at(context, x, y, w, h)
  local box = require("helpers").lit_box(context, x, y, w, h)
  if box then return { x = x, y = y, w = w, h = h, level = box.level, filled = box.filled or w <= 2 or h <= 2 } end
end

local function cell(context, voice_idx, step)
  return rect_at(context, cell_x(step), row_y(voice_idx), CELL_SIZE, CELL_SIZE)
end

-- The 6x6 cursor outline around voice_idx's step
local function cursor_rect(context, voice_idx, step)
  return rect_at(context, cell_x(step) - 1, row_y(voice_idx) - 1, CELL_SIZE + 2, CELL_SIZE + 2)
end

local function header_text(context, text)
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == 8 and entry.text == text then return entry end
  end
end

local function started_on_seq()
  local context = load_strata(); finish_startup(context)
  show_page("SEQ")
  return context, local_value("S")
end

test("SEQ draws seven rows of sixteen cells at their levels", function()
  local context, S = started_on_seq()
  S.patterns[2][5] = 9; S.patterns[2][6] = 1; S.patterns[2][7] = 0
  S.cursors.seq_step = 1; S.selected_voice = 1
  redraw()
  local nine = cell(context, 2, 5)
  assert_true(nine and nine.x == 10 + 4 * 6, "step 5 at x 34")
  assert_equal(nine.filled, true, "a set step is filled"); assert_equal(nine.level, 9, "at its level")
  local one = cell(context, 2, 6)
  assert_equal(one.filled, true, "a level-1 step is filled"); assert_equal(one.level, 1)
  local empty = cell(context, 2, 7)
  assert_equal(empty.filled, false, "an empty step is an outline"); assert_equal(empty.level, 1)
  local cells = 0
  for voice_idx = 1, S.constants.NUM_VOICES do
    for step = 1, 16 do
      if cell(context, voice_idx, step) then cells = cells + 1 end
    end
    -- the voice's number at x 0 and its run state at the right, on the row
    local number, state
    for _, entry in ipairs(context.screen.texts) do
      if entry.y > row_y(voice_idx) and entry.y <= row_y(voice_idx) + ROW_SPACING then
        if entry.x == 0 and entry.text == tostring(voice_idx) then number = entry end
        if entry.x == 127 and entry.align == "right" then state = entry.text end
      end
    end
    assert_true(number, "voice " .. voice_idx .. "'s number at x 0")
    assert_equal(state, S.voices[voice_idx].active and "+" or "-", "voice " .. voice_idx .. "'s run state")
  end
  assert_equal(cells, 7 * 16, "seven rows of sixteen cells")
  local cursor = cursor_rect(context, 1, 1)
  assert_true(cursor, "the cursor: a 6x6 rect around voice 1, step 1")
  assert_equal(cursor.filled, false, "an outline"); assert_equal(cursor.level, 15, "at level 15")
  assert_screen_layout(context, "SEQ")
end)

-- #1380: an empty cell and the cursor are outlines where the layout puts
-- them (a norns strokes a rect's outline a pixel up and left and a pixel
-- larger, so the rows' cells touched): a 4x4 cell keeps a clear row below
-- it before the next voice's and two clear columns before the next step's
-- #1380 review: every screen call is an event matron's screen thread runs.
-- Outlines of four filled edges and a fill each made SEQ's frame 776
-- calls (437 when the outlines were stroked); a level's boxes are now one
-- path (two rects a box) and one fill, and a level is set once a run
local SEQ_FRAME_CALLS_STROKED = 437
test("SEQ's frame makes no more screen calls than its stroked outlines did (#1380)", function()
  local context, S = started_on_seq()
  local function calls(where)
    redraw()
    assert_true(context.screen.call_count <= SEQ_FRAME_CALLS_STROKED,
      where .. ": " .. context.screen.call_count .. " calls, at most " .. SEQ_FRAME_CALLS_STROKED)
  end
  calls("every step empty")
  for voice_idx = 1, S.constants.NUM_VOICES do
    for step = 1, 16 do S.patterns[voice_idx][step] = (step % 2 == 0) and ((voice_idx + step) % 15 + 1) or 0 end
  end
  calls("half the steps set, at many levels")
  tap(2); context.clock.run_for(0.3)
  calls("playing")
  tap(2)
end)

test("SEQ's empty cells and cursor outline the pixels the layout means (#1380)", function()
  local context, S = started_on_seq()
  S.patterns[3][5] = 0; S.patterns[4][5] = 0; S.patterns[3][6] = 0
  S.cursors.seq_step = 1; S.selected_voice = 1
  redraw()
  local empty = h.lit_box(context, cell_x(5), row_y(3), CELL_SIZE, CELL_SIZE)
  assert_true(empty and not empty.filled and empty.level == 1, "voice 3's empty step 5: a 4x4 outline at 1")
  local pixels = h.stubs.lit_pixels(context.screen)
  for x = cell_x(5), cell_x(5) + CELL_SIZE - 1 do
    assert_equal(pixels[x .. "," .. (row_y(3) + CELL_SIZE)], nil, "a clear row below it, x " .. x)
  end
  for y = row_y(3), row_y(3) + CELL_SIZE - 1 do
    for x = cell_x(5) + CELL_SIZE, cell_x(6) - 1 do
      assert_equal(pixels[x .. "," .. y], nil, "clear columns before step 6, " .. x .. "," .. y)
    end
  end
  local cursor = h.lit_box(context, cell_x(1) - 1, row_y(1) - 1, CELL_SIZE + 2, CELL_SIZE + 2)
  assert_true(cursor and cursor.level == 15, "the cursor: a 6x6 outline at 15 around voice 1's step 1")
end)

test("E2 moves the step, ALT+E2 the voice row, and the selected voice follows", function()
  local context, S = started_on_seq()
  S.selected_voice = 1
  enc(2, 3); assert_equal(S.cursors.seq_step, 4, "E2 moves the step")
  enc(2, 40); assert_equal(S.cursors.seq_step, 16, "and stops at the last")
  enc(2, -40); assert_equal(S.cursors.seq_step, 1, "and at the first")
  enc(2, 2)
  key(1, 1); enc(2, 2); key(1, 0)
  assert_equal(S.selected_voice, 3, "ALT+E2 moves to voice 3's row")
  assert_equal(S.cursors.seq_step, 3, "the step stays")
  key(1, 1); enc(2, 20); key(1, 0)
  assert_equal(S.selected_voice, 7, "and stops at the last voice")
  redraw()
  assert_true(cursor_rect(context, 7, 3), "the cursor follows to voice 7's row")
  show_page("MAIN")
  assert_equal(local_value("voice_list").index, 7, "MAIN's list follows the selected voice")
end)

test("E3 sets the step level from 0 to 15 and K3 toggles it at 15", function()
  local _, S = started_on_seq()
  S.selected_voice = 3; S.cursors.seq_step = 5
  enc(3, 1); assert_equal(S.patterns[3][5], 1, "one level per detent")
  enc(3, 20); assert_equal(S.patterns[3][5], 15, "up to MAX_STEP_LEVEL")
  enc(3, -20); assert_equal(S.patterns[3][5], 0, "down to 0 (off)")
  tap(3); assert_equal(S.patterns[3][5], 15, "K3 turns it on at 15")
  enc(3, -6); assert_equal(S.patterns[3][5], 9)
  tap(3); assert_equal(S.patterns[3][5], 0, "K3 turns a set step off")
  for voice_idx = 1, S.constants.NUM_VOICES do
    for step = 1, 16 do
      if not (voice_idx == 3 and step == 5) then
        assert_equal(S.patterns[voice_idx][step], 0, "only the cursor's step changes")
      end
    end
  end
end)

test("K2 plays and stops; the playing column is brighter", function()
  local context, S = started_on_seq()
  S.patterns[1][4] = 9
  S.patterns[1][1] = 15
  tap(2)
  assert_true(S.pattern_playing, "K2 plays")
  -- run the pattern clock until step 4 has played: it is the playing column
  while S.pattern_position ~= 5 do context.clock.advance_until(S.pattern_clock) end
  redraw()
  local nine = cell(context, 1, 4)
  assert_equal(nine.filled, true); assert_equal(nine.level, 13, "a level-9 cell in the playing column at 13")
  local empty = cell(context, 2, 4)
  assert_equal(empty.filled, false); assert_equal(empty.level, 4, "an empty one as an outline at 4")
  assert_equal(cell(context, 1, 1).level, 15, "a level-15 cell elsewhere stays 15")
  assert_equal(cell(context, 2, 5).level, 1, "the next column is not the playing one")
  assert_equal(hint_text(context), "K2:stop K3:step E3:level", "K2:stop while playing")
  tap(2)
  assert_true(not S.pattern_playing, "K2 stops")
  redraw()
  assert_equal(cell(context, 1, 4).level, 9, "no playing column once stopped")
  assert_equal(cell(context, 2, 4).level, 1)
end)

test("while the patterns play SEQ redraws the screen every frame and never the arc", function()
  local context, S = started_on_seq()
  local arc_hardware = context.arc.plug(1)
  h.next_frame(context)
  tap(2)
  h.next_frame(context)  -- the press's own redraw
  local counter = h.count_screen_draws()
  local arc_refreshes = arc_hardware.refresh_count
  for _ = 1, 3 do h.next_frame(context) end
  counter.restore()
  assert_equal(counter.screen, 3, "the screen draws each frame while playing")
  assert_equal(arc_hardware.refresh_count, arc_refreshes, "the arc does not")
  -- the playhead moves
  S.patterns[1][4] = 9
  local before = S.pattern_position
  context.clock.advance_until(S.pattern_clock)
  assert_true(S.pattern_position ~= before, "the pattern clock advances")
  -- stopped: no extra redraws
  tap(2)
  h.next_frame(context); h.next_frame(context)
  counter = h.count_screen_draws()
  h.next_frame(context); h.next_frame(context)
  counter.restore()
  assert_equal(counter.screen, 0, "stopped: no redraw until something changes")
end)

test("while the norns menu is open the playing SEQ page never draws itself", function()
  local context, S = started_on_seq()
  local arc_hardware = context.arc.plug(1)
  local record = S.registry.pages[S.constants.UI_PAGES.index.SEQ]
  local page_draws, real_draw = 0, record.draw
  record.draw = function(...) page_draws = page_draws + 1; return real_draw(...) end
  tap(2)
  h.next_frame(context)
  assert_true(S.pattern_playing, "playing")
  assert_equal(page_draws, 1, "the frame draws SEQ")
  _menu.set_mode(true)
  -- set_mode(true) has put norns.none in the global redraw, as norns does: a
  -- stand-in that draws nothing counts the calls
  local script_redraw = redraw
  local swapped_calls = 0
  redraw = function() swapped_calls = swapped_calls + 1 end
  page_draws = 0
  local arc_refreshes = arc_hardware.refresh_count
  for _ = 1, 3 do h.next_frame(context) end
  assert_equal(swapped_calls, 3, "each frame calls the global redraw, norns.none in the menu")
  assert_equal(page_draws, 0, "the page never draws while the menu is open")
  assert_equal(arc_hardware.refresh_count, arc_refreshes, "and the arc gets no extra frames")
  assert_true(S.pattern_playing, "the patterns keep playing")
  -- the menu closes: set_mode(false) puts the script's redraw back and calls it
  redraw = script_redraw
  _menu.set_mode(false)
  page_draws = 0
  for _ = 1, 2 do h.next_frame(context) end
  assert_equal(page_draws, 2, "back from the menu SEQ draws every frame again")
  record.draw = real_draw
  tap(2)
end)

test("SEQ playing while another page shows adds no redraws", function()
  local context, S = started_on_seq()
  tap(2)
  show_page("MAIN")
  h.next_frame(context); h.next_frame(context)
  local counter = h.count_screen_draws()
  h.next_frame(context); h.next_frame(context)
  counter.restore()
  assert_equal(counter.screen, 0, "patterns playing, SEQ not shown")
end)

test("ALT+K3 clears the voice's pattern and ALT+K2 randomizes it at levels 8-15", function()
  local _, S = started_on_seq()
  S.selected_voice = 4
  for step = 1, 16 do S.patterns[4][step] = 7; S.patterns[5][step] = 3 end
  key(1, 1); tap(3); key(1, 0)
  for step = 1, 16 do
    assert_equal(S.patterns[4][step], 0, "ALT+K3 clears voice 4's step " .. step)
    assert_equal(S.patterns[5][step], 3, "and leaves voice 5's")
  end
  math.randomseed(1)
  key(1, 1); tap(2); key(1, 0)
  local set = 0
  for step = 1, 16 do
    local level = S.patterns[4][step]
    assert_true(level == 0 or (level >= 8 and level <= 15), "a randomized level: " .. level)
    if level > 0 then set = set + 1 end
    assert_equal(S.patterns[5][step], 3, "voice 5 untouched")
  end
  assert_true(set > 0, "ALT+K2 sets some steps")
  assert_true(not S.pattern_playing, "the ALT keys never start the transport")
end)

test("ALT+E3 changes the tempo and the header shows it", function()
  local context, S = started_on_seq()
  params:set("tempo", 120)
  S.cursors.seq_step = 2
  key(1, 1); enc(3, 2); key(1, 0)
  assert_equal(params:get("tempo"), 122, "ALT+E3 steps the tempo")
  assert_equal(S.patterns[S.selected_voice][2], 0, "and leaves the step's level")
  redraw()
  local shown = header_text(context, "122 bpm")
  assert_true(shown, "the header shows the tempo"); assert_equal(shown.x, 79, "at x 79")
  assert_equal(S.registry.pages[S.constants.UI_PAGES.index.SEQ].header_status(), "122 bpm")
  params:set("tempo", 300); redraw()
  assert_true(header_text(context, "300 bpm"), "300 bpm")
  assert_screen_layout(context, "SEQ at 300 bpm")
end)

test("the arc button plays and stops the patterns", function()
  local _, S = started_on_seq()
  local record = S.registry.pages[S.constants.UI_PAGES.index.SEQ]
  record.arc_button()
  assert_true(S.pattern_playing, "the button plays")
  record.arc_button()
  assert_true(not S.pattern_playing, "and stops")
end)

test("pattern edits on SEQ reach the grid", function()
  local context, S = started_on_seq()
  local device = context.grid.plug(1, 16, 8)
  S.selected_voice = 2; S.cursors.seq_step = 6
  local function led() return device:get_led(6, 2) end  -- 128h: step column, voice row
  enc(3, 5); assert_equal(led(), 5, "E3's level on the grid")
  tap(3); assert_equal(led(), 0, "K3 off")
  tap(3); assert_equal(led(), 15, "K3 on")
  key(1, 1); tap(3); key(1, 0); assert_equal(led(), 0, "ALT+K3 clear")
  math.randomseed(3)
  key(1, 1); tap(2); key(1, 0)
  for step = 1, 16 do
    assert_equal(device:get_led(step, 2), S.patterns[2][step], "ALT+K2's step " .. step .. " on the grid")
  end
end)

test("a SEQ pattern edit requests one redraw, enc's or key's own", function()
  local context, S = started_on_seq()
  S.selected_voice = 2; S.cursors.seq_step = 6
  local requests, real = 0, request_redraw
  request_redraw = function() requests = requests + 1; real() end
  local function count(action)
    requests = 0
    action()
    return requests
  end
  local grids = 0
  local real_grid = grid_redraw
  grid_redraw = function() grids = grids + 1; real_grid() end
  assert_equal(count(function() enc(3, 2) end), 1, "E3")
  assert_equal(count(function() key(3, 1) end), 1, "K3")
  key(3, 0)
  key(1, 1)
  assert_equal(count(function() key(3, 1) end), 1, "ALT+K3")
  key(3, 0)
  assert_equal(count(function() key(2, 1) end), 1, "ALT+K2's press")
  assert_true(count(function() key(2, 0) end) >= 1, "ALT+K2's release, where the randomize happens, requests a redraw")
  key(1, 0)
  grid_redraw = real_grid
  request_redraw = real
  assert_true(grids >= 4, "each edit still redraws the grid")
end)

local function steps_of(S, voice_idx)
  local steps = {}
  for step = 1, 16 do steps[step] = S.patterns[voice_idx][step] end
  return steps
end

local function same_steps(a, b)
  for step = 1, 16 do if a[step] ~= b[step] then return false end end
  return true
end

test("SEQ's ALT+K2 randomizes the selected voice's pattern on release; ALT+K3 clears it (#557)", function()
  local _, S = started_on_seq()
  S.selected_voice = 3
  math.randomseed(5)
  key(1, 1); key(2, 1)
  local empty = true
  for step = 1, 16 do if S.patterns[3][step] ~= 0 then empty = false end end
  assert_true(empty, "the press alone changes nothing")
  key(2, 0)
  local on = 0
  for step = 1, 16 do if S.patterns[3][step] > 0 then on = on + 1 end end
  assert_true(on > 0, "the release randomized")
  for voice_idx = 1, S.constants.NUM_VOICES do
    if voice_idx ~= 3 then
      for step = 1, 16 do assert_equal(S.patterns[voice_idx][step], 0, "other voices stay") end
    end
  end
  key(3, 1); key(3, 0); key(1, 0)
  for step = 1, 16 do assert_equal(S.patterns[3][step], 0, "ALT+K3 clears") end
end)

test("a quick ALT+K2 within 5 s restores the exact old steps (#557)", function()
  local _, S = started_on_seq()
  S.selected_voice = 2
  S.patterns[2][1] = 7; S.patterns[2][9] = 12
  local old = steps_of(S, 2)
  key(1, 1); tap(2)
  assert_true(not same_steps(steps_of(S, 2), old), "randomized")
  tap(2)
  assert_true(same_steps(steps_of(S, 2), old), "the second press undid it")
  key(1, 0)
end)

test("a step edit, ALT+K3 and the other edits end the pattern undo (#557)", function()
  local context, S = started_on_seq()
  S.selected_voice = 2; S.cursors.seq_step = 4
  local mutation = S.lib.mutation
  local function undoable() return mutation.undo_for(S.constants.UI_PAGES.index.SEQ, "pattern", 2) == true end
  local function randomized() key(1, 1); tap(2); key(1, 0); assert_true(undoable(), "an undo is held") end
  randomized(); enc(3, 1); assert_true(not undoable(), "E3 ends it")
  randomized(); key(1, 0); tap(3); assert_true(not undoable(), "K3 (a toggle) ends it")
  randomized(); toggle_pattern_step(2, 5); assert_true(not undoable(), "toggle_pattern_step ends it")
  randomized(); clear_pattern(2); assert_true(not undoable(), "clear_pattern ends it")
  randomized(); key(1, 1); tap(3); key(1, 0); assert_true(not undoable(), "ALT+K3 (clear) ends it")
  randomized(); S.lib.sequencer.replace_pattern(2, {1}); assert_true(not undoable(), "replace_pattern ends it")
  randomized(); S.lib.sequencer.replace_pattern(5, {1}); assert_true(undoable(), "another voice's edit does not")
end)

test("undo while the pattern clock plays restores the old steps (#557)", function()
  local context, S = started_on_seq()
  S.selected_voice = 1
  S.patterns[1][3] = 9
  local old = steps_of(S, 1)
  tap(2)
  assert_true(S.pattern_playing)
  context.clock.run_for(0.3)
  key(1, 1); tap(2)
  context.clock.run_for(0.3)
  assert_true(S.pattern_sounding_step ~= nil, "a step played between the randomize and the undo")
  tap(2)
  assert_true(same_steps(steps_of(S, 1), old), "the exact old steps are back")
  key(1, 0)
  tap(2)
end)

-- 3.4 (design 8.6, Question 12): the hold opens the edit view
test("SEQ's hold of ALT+K2 opens the edit view and randomizes nothing", function()
  local context, S = started_on_seq()
  key(1, 1); key(2, 1); context.clock.run_for(0.6); redraw()
  assert_equal(hint_text(context), "K2:edit K3:clr E3:bpm", "held")
  key(2, 0); key(1, 0)
  for step = 1, 16 do assert_equal(S.patterns[1][step], 0, "nothing randomized") end
  context.screen.clear(); redraw()
  assert_true(h.screen_shows(context, "v1 step 1"), "the edit view shows")
end)

-- K1 let go before K2: the release still randomizes or cancels, so the
-- hint row keeps K2's release hint, alone, until K2 comes up
test("K2's release hint stays after K1 comes up first (#557)", function()
  local context = started_on_seq()
  context.screen.clear(); redraw()
  local plain = hint_text(context)
  key(1, 1); key(2, 1); key(1, 0)
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:rand", "K1 up, K2 down: the quick release's hint")
  context.clock.run_for(0.6); context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:edit", "held past the hold time: letting go opens the edit view")
  key(2, 0); context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:back K3:step E3:length", "K2 up: the edit view's plain hints")
  assert_true(plain ~= hint_text(context), "not the pattern view's")
end)

test("SEQ hints", function()
  local context, S = started_on_seq()
  assert_equal(hint_text(context), "K2:play K3:step E3:level", "stopped")
  tap(2); redraw()
  assert_equal(hint_text(context), "K2:stop K3:step E3:level", "playing")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:rand K3:clr E3:bpm", "ALT")
  key(1, 0); tap(2)
  assert_true(not S.pattern_playing)
end)

test("SEQ's playing column is the sequencer's sounding step, the one the grid lights (#113)", function()
  local context, S = started_on_seq()
  local device = context.grid.plug(1, 16, 8)
  S.patterns[1][2] = 9
  tap(2)  -- plays step 1 at once
  redraw()
  assert_equal(cell(context, 2, 1).level, 4, "just started: column 1 plays")
  assert_equal(cell(context, 2, 16).level, 1, "never the last column")
  h.wake(context, "pattern_clock")  -- step 2 plays
  context.grid.press(1, 3, 3, 1); context.grid.press(1, 3, 3, 0)  -- a key press between steps redraws the grid
  redraw()
  assert_equal(cell(context, 1, 2).level, 13, "SEQ: column 2 plays")
  assert_equal(device:get_led(2, 1), 15, "the grid lights the same step")
  assert_equal(device:get_led(2, 2), 4, "an empty step in that column at 4")
  assert_equal(device:get_led(3, 2), 0, "and not the next step")
  assert_equal(cell(context, 2, 3).level, 1, "SEQ: column 3 does not play either")
  -- no sounding step: no playing column, though the transport runs
  S.pattern_sounding_steps[1] = nil
  redraw()
  assert_equal(cell(context, 1, 2).level, 9, "nothing sounding: no playing column")
  tap(2)
end)

---------------------------------------------------------------------------
-- 3.4 (design 8.6, 8.7, 8.12, 8.13): the pattern view's lengths, playheads
-- and gate marks, the edit view and the step editor

-- The edit view's rows (design 8.6, as VOICE's): 7 px apart from y 24, five
-- in view, labels at x 3 (level 15 under the cursor), values right-aligned
-- at x 124
local EDIT = { first_y = 24, spacing = 7, visible = 5, field_x = 3, value_right = 124 }

-- The cursor row's label and value on the drawn screen (nil when none)
local function cursor_row(context)
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == EDIT.field_x and entry.level == 15 and entry.y >= EDIT.first_y
      and entry.y <= EDIT.first_y + (EDIT.visible - 1) * EDIT.spacing then
      for _, other in ipairs(context.screen.texts) do
        if other.y == entry.y and other.x == EDIT.value_right and other.align == "right" then
          return entry.text, other.text
        end
      end
      return entry.text, nil
    end
  end
end

local function screen_signature(context)
  local parts = {}
  for _, entry in ipairs(context.screen.texts) do
    parts[#parts + 1] = entry.x .. "," .. entry.y .. "," .. entry.level .. "," .. entry.text
  end
  return table.concat(parts, ";")
end

-- Walk the edit view's rows with E2 from the first and call visit(label,
-- value) on each; the walk ends where E2 changes nothing. Returns true
-- when visit did
local function walk_rows(context, visit)
  enc(2, -100)
  local last
  for _ = 1, 60 do
    context.screen.clear(); redraw()
    local signature = screen_signature(context)
    if signature == last then return false end
    last = signature
    if visit(cursor_row(context)) then return true end
    enc(2, 1)
  end
  return false
end

-- Every row's label, in order, as one string
local function row_labels(context)
  local labels = {}
  walk_rows(context, function(label) labels[#labels + 1] = label end)
  return table.concat(labels, " ")
end

-- Put the cursor on the nth row labeled label and return its value as drawn
local function go_to(context, label, nth)
  local seen, found = 0, nil
  local reached = walk_rows(context, function(text, value)
    if text == label then
      seen = seen + 1
      if seen == (nth or 1) then found = value; return true end
    end
  end)
  assert_true(reached, "the edit view has a row " .. label .. " (" .. (nth or 1) .. ")")
  return found
end

-- The value the cursor row shows now
local function shown(context)
  context.screen.clear(); redraw()
  return select(2, cursor_row(context))
end

-- ALT+K2 held past the hold time, then let go
local function alt_k2_hold(context)
  key(1, 1); key(2, 1)
  context.clock.run_for(local_value("S").constants.ALT_HOLD_SECONDS + 0.05)
  key(2, 0); key(1, 0)
end

local function open_edit_view(context)
  alt_k2_hold(context)
  context.screen.clear(); redraw()
end

-- The marks drawn on a pattern row's baseline besides its number and run state
local function row_marks(context, voice_idx)
  local count = 0
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == row_y(voice_idx) + 5 and entry.x ~= 0 and entry.x ~= 127 then count = count + 1 end
  end
  return count
end

test("steps past a voice's length draw as dots and each row plays its own step", function()
  local context, S = started_on_seq()
  params:set("v2_seq_length", 5)
  S.patterns[2][4] = 9; S.patterns[2][9] = 12
  redraw()
  assert_true(cell(context, 2, 5), "step 5 of a five-step voice is a cell")
  assert_equal(cell(context, 2, 4).level, 9, "a step inside the length keeps its level")
  for step = 6, 16 do
    assert_true(cell(context, 2, step) == nil, "step " .. step .. " is no cell")
    local dot = rect_at(context, cell_x(step) + 1, row_y(2) + 1, 1, 1)
    assert_true(dot, "step " .. step .. " is a 1x1 dot")
    assert_equal(dot.level, 1, "at level 1, set or not"); assert_equal(dot.filled, true)
  end
  assert_true(cell(context, 1, 16), "voice 1 keeps its sixteen cells")
  assert_screen_layout(context, "SEQ with a five-step voice")
  -- voice 1 at 1/16 and voice 3 at 1/8: after two 16ths voice 1 sounds
  -- step 3 and voice 3 step 2
  params:set("v3_seq_division", 5)
  tap(2)
  context.clock.run_for(0.25 + 1e-6)
  redraw()
  assert_equal(cell(context, 1, 3).level, 4, "voice 1's playing column is step 3 (an empty step at 4)")
  assert_equal(cell(context, 3, 2).level, 4, "voice 3's is step 2")
  assert_equal(cell(context, 1, 2).level, 1, "voice 1 has left step 2")
  assert_equal(cell(context, 3, 3).level, 1, "voice 3 has not reached step 3")
  -- voice 2 wraps at its length: four 16ths later it sounds step 2 again
  context.clock.run_for(0.5)
  redraw()
  assert_equal(S.lib.sequencer.sounding_step(2), 2)
  assert_equal(cell(context, 2, 2).level, 4, "voice 2's playing column after its wrap")
  assert_equal(cell(context, 1, 7).level, 4, "voice 1's is step 7")
  tap(2)
end)

test("ALT+K2 held opens the edit view; a quick press still randomizes the pattern", function()
  local context, S = started_on_seq()
  S.selected_voice = 2; S.cursors.seq_step = 5
  math.randomseed(7)
  key(1, 1); tap(2); key(1, 0)
  local set = 0
  for step = 1, 16 do if S.patterns[2][step] > 0 then set = set + 1 end end
  assert_true(set > 0, "a quick press randomizes voice 2's pattern")
  local randomized = steps_of(S, 2)
  open_edit_view(context)
  assert_true(h.screen_shows(context, "v2 step 5"), "the hold opens the edit view on the voice and step")
  assert_true(same_steps(steps_of(S, 2), randomized), "the hold changes no step")
  enc(2, 1)
  assert_equal(S.cursors.seq_step, 5, "E2 moves the row, not the step")
  key(1, 1); enc(2, 3); key(1, 0)
  assert_equal(S.cursors.seq_step, 8, "ALT+E2 moves the step")
  assert_equal(S.selected_voice, 2, "and keeps the voice")
  context.screen.clear(); redraw()
  assert_true(h.screen_shows(context, "v2 step 8"))
  -- a quick press in the edit view: the undo of the randomize, then a new one
  key(1, 1); tap(2); key(1, 0)
  for step = 1, 16 do assert_equal(S.patterns[2][step], 0, "the quick press undid the randomize: step " .. step) end
  math.randomseed(9)
  key(1, 1); tap(2); key(1, 0)
  set = 0
  for step = 1, 16 do if S.patterns[2][step] > 0 then set = set + 1 end end
  assert_true(set > 0, "the next quick press randomizes again")
  -- K2: back to the pattern view, its cursor on the step edited
  tap(2)
  context.screen.clear(); redraw()
  assert_true(not h.screen_shows(context, "v2 step 8"), "K2 goes back to the pattern view")
  assert_true(cursor_rect(context, 2, 8), "whose cursor is on step 8")
  assert_true(not S.pattern_playing, "K2 in the edit view never plays")
end)

test("the edit view edits length, division and each step attribute", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  S.buffers[1].seconds = 8
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)  -- a buffer voice, whose bookmarks are set
  params:set("v1_buf_pos", 0.4); params:set("v1_grain_pitch", 1.5); params:set("v1_grain_size", 0.12)
  S.cursors.seq_step = 3
  open_edit_view(context)
  assert_equal(go_to(context, "length"), "16")
  enc(3, -4); assert_equal(params:get("v1_seq_length"), 12, "E3 sets the length"); assert_equal(shown(context), "12")
  assert_equal(go_to(context, "division"), "1/16")
  enc(3, 2); assert_equal(params:get("v1_seq_division"), 5); assert_equal(shown(context), "1/8")
  assert_equal(go_to(context, "level"), "0")
  enc(3, 9); assert_equal(S.patterns[1][3], 9, "E3 sets the step's level"); assert_equal(shown(context), "9")
  assert_equal(go_to(context, "prob"), "100%", "no probability: it plays always")
  enc(3, -20); assert_equal(seq.step_attr(1, 3, "prob"), 80); assert_equal(shown(context), "80%")
  assert_equal(go_to(context, "ratchet"), "x1")
  enc(3, 1); assert_equal(seq.step_attr(1, 3, "ratchet"), 2); assert_equal(shown(context), "x2")
  assert_equal(go_to(context, "note"), "off")
  enc(3, 3); assert_equal(seq.step_attr(1, 3, "notes")[1], 3); assert_equal(shown(context), "+3")
  enc(3, -5); assert_equal(shown(context), "-2", "a note below the voice's pitch")
  enc(3, -12); assert_equal(shown(context), "-14", "down to -14")
  enc(3, -1); assert_equal(seq.step_attr(1, 3, "notes"), nil, "below -14: off"); assert_equal(shown(context), "off")
  assert_equal(go_to(context, "pos"), "off")
  enc(3, 2); assert_near(seq.step_attr(1, 3, "pos"), 0.42, 1e-9); assert_equal(shown(context), "0.42")
  assert_near(params:get("v1_buf_pos"), 0.4, 1e-9, "the lock leaves the stored position")
  assert_equal(go_to(context, "pitch"), "off")
  enc(3, 1); enc(3, -1)
  assert_near(seq.step_attr(1, 3, "pitch"), 1.5, 1e-9)
  assert_equal(shown(context), "1.50x", "a pitch lock reads as a ratio, as MAIN's pitch does")
  assert_equal(go_to(context, "size"), "off")
  enc(3, 1); enc(3, -1)
  assert_near(seq.step_attr(1, 3, "size"), 0.12, 1e-9); assert_equal(shown(context), "0.12 s")
  assert_equal(go_to(context, "bookmark"), "off")
  enc(3, 2); assert_equal(seq.step_attr(1, 3, "bookmark"), 2); assert_equal(shown(context), "2")
  for step = 1, 16 do
    if step ~= 3 then assert_equal(S.pattern_steps[1][step], nil, "only step 3 has attributes: " .. step) end
  end
  -- K3 turns the step on and off, from any row
  go_to(context, "chain")
  tap(3); assert_equal(S.patterns[1][3], 0, "K3 turns the set step off")
  tap(3); assert_equal(S.patterns[1][3], 15, "and on at 15")
  assert_screen_layout(context, "SEQ's edit view")
end)

test("a lock or note from off starts at the stored value or 0", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  params:set("v1_buf_pos", 0.3)
  open_edit_view(context)
  go_to(context, "pos"); enc(3, 1)
  assert_near(seq.step_attr(1, 1, "pos"), 0.31, 1e-9, "a turn up from off: the stored 0.30, one step up")
  seq.set_step_attr(1, 1, "pos", nil)
  enc(3, -1)
  assert_near(seq.step_attr(1, 1, "pos"), 0.29, 1e-9, "a turn down from off: one step down")
  go_to(context, "note"); enc(3, 1)
  assert_equal(seq.step_attr(1, 1, "notes")[1], 1, "a note from off starts at 0")
  seq.set_step_attr(1, 1, "notes", nil)
  enc(3, -2)
  assert_equal(seq.step_attr(1, 1, "notes")[1], -2, "either way")
  -- the step's own gate from off starts at the voice's gate length (2 steps;
  -- one detent of its exp range, 0.05-16, is 0.01 of 0.05 x 320^x)
  params:set("v1_seq_gate_length", 2)
  go_to(context, "gate"); enc(3, 1)  -- gs-1b: the voice's row is mode, so the step's gate is the first
  assert_near(seq.step_attr(1, 1, "gate"), 2.11876, 1e-4, "the step's gate starts at the voice's")
  -- a lock at its range's start goes off below it
  seq.set_step_attr(1, 1, "pos", 0.01)
  go_to(context, "pos")
  enc(3, -1); assert_near(seq.step_attr(1, 1, "pos"), 0, 1e-9, "down to the range's start")
  enc(3, -1); assert_equal(seq.step_attr(1, 1, "pos"), nil, "below it: off")
  assert_equal(shown(context), "off")
  assert_near(params:get("v1_buf_pos"), 0.3, 1e-9, "the stored position never moved")
end)

test("the first note row edits notes[1] and keeps further entries; off removes only it", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  seq.set_step_attr(1, 1, "notes", {2, 5, -1})
  open_edit_view(context)
  assert_equal(go_to(context, "note"), "+2", "the row shows notes[1]")
  enc(3, 1)
  local notes = seq.step_attr(1, 1, "notes")
  assert_equal(#notes, 3, "three notes still")
  assert_equal(notes[1], 3, "E3 moves notes[1]"); assert_equal(notes[2], 5); assert_equal(notes[3], -1, "and keeps the rest")
  enc(3, -17)
  assert_equal(seq.step_attr(1, 1, "notes")[1], -14)
  enc(3, -1)
  local left = seq.step_attr(1, 1, "notes")
  assert_equal(#left, 2, "the first note removed, the others stay")
  assert_equal(left[1], 5); assert_equal(left[2], -1)
  assert_equal(shown(context), "+5", "the first row shows the next note")
  seq.set_step_attr(1, 1, "notes", {-14, 4})
  enc(3, -1)
  assert_equal(seq.step_attr(1, 1, "notes")[1], 4); assert_equal(#seq.step_attr(1, 1, "notes"), 1)
  seq.set_step_attr(1, 1, "notes", {4})
  enc(3, -30); enc(3, -1)
  assert_equal(seq.step_attr(1, 1, "notes"), nil, "the only note removed: no list")
end)

test("a chord shows one row per note and an add row", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  seq.set_step_attr(1, 1, "notes", {0, 4, 7})
  open_edit_view(context)
  local labels = row_labels(context)
  assert_true(labels:find("note note 2 note 3 add note pos", 1, true), "rows: " .. labels)
  assert_equal(go_to(context, "note"), "0")
  assert_equal(go_to(context, "note 2"), "+4")
  assert_equal(go_to(context, "note 3"), "+7")
  assert_equal(go_to(context, "add note"), nil, "the add row has no value")
  seq.set_step_attr(1, 1, "notes", nil)
  labels = row_labels(context)
  assert_true(labels:find("note pos", 1, true) and not labels:find("add note", 1, true), "no notes: note, no add: " .. labels)
  assert_equal(go_to(context, "note"), "off")
  local eight = {}
  for index = 1, 8 do eight[index] = index end
  seq.set_step_attr(1, 1, "notes", eight)
  labels = row_labels(context)
  assert_true(labels:find("note 8 pos", 1, true) and not labels:find("add note", 1, true), "eight notes, no add: " .. labels)
end)

test("a one-note step shows add note, and the cursor stays on the notes when the add row goes", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  seq.set_step_attr(1, 1, "notes", {0})
  open_edit_view(context)
  assert_true(row_labels(context):find("note add note pos", 1, true), "a one-note step has an add row")
  local function alt_step(d) key(1, 1); enc(2, d); key(1, 0); context.screen.clear(); redraw() end
  seq.set_step_attr(1, 1, "notes", {0, 4, 7})
  go_to(context, "add note")
  alt_step(1)
  assert_equal(S.cursors.seq_step, 2)
  assert_equal((cursor_row(context)), "note", "a step with no notes: the note row")
  -- a step one note short of a full chord (SEQ.max_step_notes), then a full one
  local most, seven, eight = seq.SEQ.max_step_notes, {}, {}
  for index = 1, most - 1 do seven[index] = index end
  for index = 1, most do eight[index] = index end
  seq.set_step_attr(1, 1, "notes", seven)
  seq.set_step_attr(1, 2, "notes", eight)
  alt_step(-1)
  go_to(context, "add note")
  alt_step(1)
  assert_equal((cursor_row(context)), "note " .. most, "a full chord: the last note row")
end)

-- Draw each SEQ layout state whose name begins with prefix, each on a fresh
-- script as the layout parts draw it: every field row drawn (label ->
-- value), how many states, and how many drew no row an earlier one had not
-- (a window to spare). visit(label, value) sees each row drawn
local function draw_windows(prefix, visit)
  local _, S = started_on_seq()
  local seq_index = S.constants.UI_PAGES.index.SEQ
  local drawn, count, spare = {}, 0, 0
  for index, state in ipairs(S.registry.pages[seq_index].layout_states) do
    if state.name:sub(1, #prefix) == prefix then
      local context = load_strata(); finish_startup(context)
      show_page("SEQ")
      local_value("S").registry.pages[seq_index].layout_states[index].setup(context)
      context.screen.clear(); redraw()
      count = count + 1
      local new = false
      for _, entry in ipairs(context.screen.texts) do
        if entry.x == EDIT.field_x then
          local value = ""
          for _, other in ipairs(context.screen.texts) do
            if other.y == entry.y and other.x == EDIT.value_right and other.align == "right" then value = other.text end
          end
          if drawn[entry.text] == nil then new = true end
          drawn[entry.text] = value
          if visit then visit(entry.text, value) end
        end
      end
      if not new then spare = spare + 1 end
    end
  end
  return drawn, count, spare
end

local function row_count(drawn)
  local count = 0
  for _ in pairs(drawn) do count = count + 1 end
  return count
end

test("SEQ's layout states count a full chord as the sequencer's most notes", function()
  local _, S = started_on_seq()
  assert_equal(S.lib.pages_seq.WIDEST_CHORD_ROWS, S.lib.sequencer.SEQ.max_step_notes, "the widest chord is the sequencer's")
  -- 20 voice + 8 step + 8 notes + 3 locks + bookmark + 8 chain rows (3.7:
  -- direction, misstep, fill, cond, slice, next, prev, random; 3.9's 6a:
  -- floor, move A and B, five lane lengths and the letter, val A and val
  -- B): the states' step is a buffer voice's. The windows are as many as
  -- window_cursors gives (6a's review): every row drawn, none to spare
  local drawn, count, spare = draw_windows("edit view eight notes rows ")
  assert_equal(row_count(drawn), 20 + 8 + S.lib.sequencer.SEQ.max_step_notes + 3 + 1 + 8,
    "the windows draw every row of an eight-note step")
  assert_equal(spare, 0, "and every one of the " .. count .. " windows draws a row no other before it did")
end)

test("turn_note ignores an index that is not a whole number in 1..n + 1", function()
  local _, S = started_on_seq()
  local seq = S.lib.sequencer
  seq.set_step_attr(1, 1, "notes", {0, 4})
  for _, index in ipairs({0, 4, 1.5, 0 / 0, -1}) do
    assert_true(not S.lib.pages_seq.turn_step(1, 1, "notes", 1, {index = index}), "index " .. tostring(index))
    assert_equal(table.concat(seq.step_attr(1, 1, "notes"), ","), "0,4")
  end
end)

test("E3 on a note row moves that note only", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  seq.set_step_attr(1, 1, "notes", {0, 4, 7})
  open_edit_view(context)
  go_to(context, "note 2")
  enc(3, 1)
  local notes = seq.step_attr(1, 1, "notes")
  assert_equal(notes[1], 0); assert_equal(notes[2], 5); assert_equal(notes[3], 7)
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:back K3:step E3:note 2", "the hint names the row")
end)

test("turning a note below -14 removes it and closes the gap", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  seq.set_step_attr(1, 1, "notes", {0, -14, 7})
  open_edit_view(context)
  go_to(context, "note 2")
  enc(3, -1)
  local notes = seq.step_attr(1, 1, "notes")
  assert_equal(#notes, 2); assert_equal(notes[1], 0); assert_equal(notes[2], 7)
  assert_equal(shown(context), "+7", "the cursor stays on the row now showing +7")
  context.screen.clear(); redraw()
  assert_equal((cursor_row(context)), "note 2")
  -- the last note removed: the cursor goes to the last note row
  seq.set_step_attr(1, 1, "notes", {0, 3, -14})
  go_to(context, "note 3")
  enc(3, -1)
  assert_equal(#seq.step_attr(1, 1, "notes"), 2)
  context.screen.clear(); redraw()
  assert_equal((cursor_row(context)), "note 2", "the last note row")
end)

test("E3 on add note appends at the last note's degree; the cursor lands on it", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  seq.set_step_attr(1, 1, "notes", {0, 4})
  open_edit_view(context)
  go_to(context, "add note")
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:back K3:step E3:add note")
  enc(3, 1)
  local notes = seq.step_attr(1, 1, "notes")
  assert_equal(#notes, 3); assert_equal(notes[3], 4, "the last note's degree")
  context.screen.clear(); redraw()
  assert_equal((cursor_row(context)), "note 3", "the cursor on the new note")
  seq.set_step_attr(1, 1, "notes", {0, 4})
  go_to(context, "add note")
  enc(3, 3)
  assert_equal(seq.step_attr(1, 1, "notes")[3], 6, "d - 1 steps from the last degree")
  seq.set_step_attr(1, 1, "notes", {0, 4})
  go_to(context, "add note")
  enc(3, -2)
  assert_equal(seq.step_attr(1, 1, "notes")[3], 2, "a turn down: d steps")
  -- the turn_step entry point
  seq.set_step_attr(1, 1, "notes", {0, 4})
  assert_true(S.lib.pages_seq.turn_step(1, 1, "notes", 1, {index = 3}))
  assert_equal(#seq.step_attr(1, 1, "notes"), 3)
  assert_true(not S.lib.pages_seq.turn_step(1, 1, "notes", 1, {index = 5}), "no gap")
  local eight = {}
  for index = 1, 8 do eight[index] = 0 end
  seq.set_step_attr(1, 1, "notes", eight)
  assert_true(not S.lib.pages_seq.turn_step(1, 1, "notes", 1, {index = 9}), "no ninth note")
end)

test("ALT+K2 held on a note row removes that note", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  seq.set_step_attr(1, 1, "notes", {4, 7, 9})
  open_edit_view(context)
  go_to(context, "note 2")
  alt_k2_hold(context)
  local notes = seq.step_attr(1, 1, "notes")
  assert_equal(#notes, 2); assert_equal(notes[1], 4); assert_equal(notes[2], 9)
  go_to(context, "note")
  alt_k2_hold(context)
  assert_equal(#seq.step_attr(1, 1, "notes"), 1)
  assert_equal(seq.step_attr(1, 1, "notes")[1], 9)
  alt_k2_hold(context)
  assert_equal(seq.step_attr(1, 1, "notes"), nil, "the only note removed")
  seq.set_step_attr(1, 1, "notes", {4, 7})
  go_to(context, "add note")
  alt_k2_hold(context)
  assert_equal(#seq.step_attr(1, 1, "notes"), 2, "the add row has nothing to reset")
end)

test("the widest chord fits: eight notes at -14 in the step editor", function()
  local context, S = started_on_seq()
  local eight = {}
  for index = 1, 8 do eight[index] = -14 end
  S.lib.sequencer.set_step_attr(7, 16, "notes", eight)
  assert_true(S.lib.pages_seq.open_step_editor(7, 16, 1))
  context.screen.clear(); redraw()
  assert_screen_layout(context, "step editor, eight notes")
  local seen = 0
  for _ = 1, 40 do
    enc(2, 1)
    context.screen.clear(); redraw()
    seen = seen + 1
    assert_screen_layout(context, "step editor, eight notes, scroll " .. seen)
    key(1, 1); context.screen.clear(); redraw()
    assert_screen_layout(context, "step editor, eight notes, scroll " .. seen .. ", ALT")
    key(1, 0)
  end
  S.lib.pages_seq.close_step_editor(1)
end)

test("the euclid row fills the voice's steps: E3 the hits, ALT+E3 the rotation", function()
  local context, S = started_on_seq()
  params:set("v1_seq_length", 8)
  S.patterns[1][12] = 6
  S.lib.sequencer.set_step_attr(1, 4, "prob", 50)
  open_edit_view(context)
  assert_equal(go_to(context, "euclid"), "-", "no fill yet")
  enc(3, 3)
  local expected = {15, 0, 0, 15, 0, 0, 15, 0}
  for step = 1, 8 do assert_equal(S.patterns[1][step], expected[step], "3 hits in 8: step " .. step) end
  assert_equal(S.patterns[1][12], 6, "a step past the length is kept")
  assert_equal(S.lib.sequencer.step_attr(1, 4, "prob"), 50, "and the attributes")
  assert_equal(shown(context), "3/8 +0")
  key(1, 1); enc(3, 1); key(1, 0)
  expected = {0, 15, 0, 0, 15, 0, 0, 15}
  for step = 1, 8 do assert_equal(S.patterns[1][step], expected[step], "rotated by 1: step " .. step) end
  assert_equal(shown(context), "3/8 +1")
  enc(3, -1)
  assert_equal(shown(context), "2/8 +1", "E3 keeps the rotation")
  enc(3, -5)
  assert_equal(shown(context), "0/8 +1", "the hits stop at 0")
  for step = 1, 8 do assert_equal(S.patterns[1][step], 0, "no hits: step " .. step) end
end)

test("ALT+K2 held in the edit view resets the row", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  open_edit_view(context)
  go_to(context, "division"); enc(3, 2)
  assert_equal(params:get("v1_seq_division"), 5)
  alt_k2_hold(context)
  assert_equal(params:get("v1_seq_division"), 3, "a voice param back to its default")
  context.screen.clear(); redraw()
  assert_true(h.screen_shows(context, "v1 step 1"), "the edit view stays")
  seq.set_step_attr(1, 1, "pos", 0.7)
  go_to(context, "pos"); alt_k2_hold(context)
  assert_equal(seq.step_attr(1, 1, "pos"), nil, "a lock back to off")
  seq.set_step_attr(1, 1, "ratchet", 3)
  go_to(context, "ratchet"); alt_k2_hold(context)
  assert_equal(seq.step_attr(1, 1, "ratchet"), nil, "a ratchet back to one hit")
  params:set("seq_chain_bars", 9)
  go_to(context, "bars"); alt_k2_hold(context)
  assert_equal(params:get("seq_chain_bars"), 4, "a chain param back to its default")
  params:set("seq_chain", 1)
  go_to(context, "chain"); alt_k2_hold(context)
  assert_equal(params:get("seq_chain"), 0, "the chain off")
  for step = 1, 16 do assert_equal(S.patterns[1][step], 0, "a hold randomizes nothing") end
end)

test("the bookmark row shows only when the voice has a set bookmark", function()
  local context, S = started_on_seq()
  open_edit_view(context)
  local synth = row_labels(context)
  assert_true(not synth:find("bookmark", 1, true), "a synth voice has no bookmark row: " .. synth)
  S.buffers[1].seconds = 8
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  assert_equal(row_labels(context), "length division swing mode floor move A move B len A len B len chance "
    .. "len repeats len gate letter gate len gate rel direction misstep fill euclid "
    .. "clear level val A val B prob ratchet gate cond slice note pos pitch size bookmark chain from scenes bars next "
    .. "prev random quantize", "every row, in order (3.7: slice after cond, on a buffer voice; 3.9's 6a rows)")
  S.buffers[1].seconds = 0
  assert_true(not row_labels(context):find("bookmark", 1, true), "an empty slot has none")
  assert_true(row_labels(context):find("cond slice note", 1, true) ~= nil, "a buffer voice keeps its slice row")
end)

-- Each row's hint names its label, so every row is checked with the cursor
-- on it (the layout states draw five windows of rows)
test("every edit view row lays out with the cursor on it, on voices 1 and 7, with and without bookmarks", function()
  for _, voice_idx in ipairs({ 1, 7 }) do
    for _, bookmarks in ipairs({ false, true }) do
      local context, S = started_on_seq()
      S.lib.ui_keys.select_voice_by(voice_idx - S.selected_voice)
      S.cursors.seq_step = 16
      if bookmarks then
        S.buffers[1].seconds = 8
        params:set("v" .. voice_idx .. "_source", S.constants.SOURCE_SYNTH + 1)
      end
      open_edit_view(context)
      local rows = 0
      walk_rows(context, function(label)
        rows = rows + 1
        local where = string.format("v%d%s, row %s", voice_idx, bookmarks and " with bookmarks" or "", label)
        assert_screen_layout(context, where)
        key(1, 1); context.screen.clear(); redraw()
        assert_screen_layout(context, where .. ", ALT")
        key(1, 0); context.screen.clear(); redraw()
      end)
      -- 3.9's 6a: eleven more (floor, move A and B, five lane lengths, the
      -- letter, val A and val B)
      assert_equal(rows, bookmarks and 41 or 39, "every row visited (a buffer voice's bookmark and slice rows)")
    end
  end
end)

-- 3.7 (design §5.1-§5.5, ruling 9): the voice's direction, misstep and
-- fill, a step's condition, the chain's three chances, and "fill" on the
-- pattern view
test("the edit view has direction, misstep, fill, cond and the chain's three chances", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  S.cursors.seq_step = 3
  open_edit_view(context)
  local labels = row_labels(context)
  assert_true(labels:find("gate rel direction misstep fill euclid", 1, true) ~= nil, "the voice section: " .. labels)
  assert_true(labels:find("ratchet gate cond note", 1, true) ~= nil, "the step section")
  assert_true(labels:find("bars next prev random quantize", 1, true) ~= nil, "the chain section")
  assert_equal(go_to(context, "direction"), "forward")
  enc(3, 1); assert_equal(params:get("v1_seq_direction"), 2); assert_equal(shown(context), "reverse")
  enc(3, 1); assert_equal(shown(context), "ping-pong")
  assert_equal(go_to(context, "misstep"), "0%")
  enc(3, 30); assert_equal(params:get("v1_seq_misstep"), 30); assert_equal(shown(context), "30%")
  assert_equal(go_to(context, "fill"), "off")
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:back K3:fill", "K3 latches fill here")
  tap(3)
  assert_equal(params:get("seq_fill"), 1, "K3 on fill latches seq_fill")
  assert_equal(S.patterns[1][3], 0, "and toggles no step")
  assert_equal(shown(context), "on")
  tap(3); assert_equal(params:get("seq_fill"), 0, "and again lets it go")
  S.lib.conditions.hold_fill("grid:1", true)
  assert_equal(shown(context), "held", "a key's hold shows")
  S.lib.conditions.hold_fill("grid:1", false)
  assert_equal(go_to(context, "cond"), "off")
  enc(3, 1); assert_equal(seq.step_attr(1, 3, "cond"), "1:2"); assert_equal(shown(context), "1:2")
  enc(3, 1); assert_equal(shown(context), "!1:2")
  enc(3, 1); assert_equal(shown(context), "2:2")
  enc(3, -3); assert_equal(seq.step_attr(1, 3, "cond"), nil, "off first"); assert_equal(shown(context), "off")
  enc(3, -1); assert_equal(shown(context), "off", "nothing below off")
  enc(3, 200); assert_equal(shown(context), "!fill", "the last of 79 stops")
  enc(3, -8); assert_equal(shown(context), "!8:8")
  alt_k2_hold(context)
  assert_equal(seq.step_attr(1, 3, "cond"), nil, "ALT+K2 held resets the condition")
  assert_equal(go_to(context, "next"), "100%")
  enc(3, -40); assert_equal(params:get("seq_chain_next"), 60); assert_equal(shown(context), "60%")
  assert_equal(go_to(context, "prev"), "0%")
  enc(3, 25); assert_equal(params:get("seq_chain_previous"), 25)
  assert_equal(go_to(context, "random"), "0%")
  enc(3, 5); assert_equal(params:get("seq_chain_random"), 5)
  assert_screen_layout(context, "SEQ's edit view on the chain's chances")
  -- the pattern view shows f on the selected voice's row while fill is on
  tap(2)
  local function fill_mark()
    context.screen.clear(); redraw()
    for _, entry in ipairs(context.screen.texts) do
      if entry.text == "f" then return entry end
    end
  end
  assert_equal(fill_mark(), nil, "no mark while fill is off")
  params:set("seq_fill", 1)
  local mark = fill_mark()
  assert_true(mark ~= nil, "the mark while the latch is on")
  assert_equal(mark.x, 107, "at x 107 (gs-1b: a space before the M)")
  assert_equal(mark.y, row_y(S.selected_voice) + 5, "on the selected voice's row line")
  params:set("seq_fill", 0)
  S.lib.conditions.hold_fill("grid:2", true)
  assert_true(fill_mark() ~= nil, "and while a key holds it")
  params:set("v1_seq_gate", 2); assert_true(fill_mark() ~= nil)
  assert_screen_layout(context, "SEQ with fill beside a gated voice's G")
  S.lib.conditions.hold_fill("grid:2", false)
  assert_equal(fill_mark(), nil)
end)

-- #735: the fill mark keeps at least a space's width (norns' font) from a
-- gated voice's G, or from the + or - of an ungated one, and a blank
-- column from step 16's cursor (to x 104), on the first and the last row.
-- The layout tests catch an overlap, not marks that touch ("fillG")
test("the fill mark keeps a space from the G (or + and -) and a column from step 16's cursor", function()
  local context, S = started_on_seq()
  local PATTERN_LENGTH, NUM_VOICES = S.constants.PATTERN_LENGTH, S.constants.NUM_VOICES
  local space = h.text_width(" ")
  local cursor_end = cell_x(PATTERN_LENGTH) - 1 + CELL_SIZE + 2   -- the 6x6 outline's first free column
  local function span(entry)
    local width = h.text_width(entry.text)
    if entry.align == "right" then return entry.x - width, entry.x end
    return entry.x, entry.x + width
  end
  S.cursors.seq_step = PATTERN_LENGTH
  S.lib.conditions.hold_fill("grid:1", true)
  for _, voice_idx in ipairs({1, NUM_VOICES}) do
    S.selected_voice = voice_idx
    -- gs-1b: every mode (accent 1 has no mark; gate G, move M, pulse P)
    for _, gate in ipairs({1, 2, 3, 4}) do
      params:set("v" .. voice_idx .. "_seq_gate", gate)
      context.screen.clear(); redraw()
      -- the row's marks right of its cells, left to right
      local marks = {}
      for _, entry in ipairs(context.screen.texts) do
        if entry.y == row_y(voice_idx) + 5 and entry.x > cursor_end then table.insert(marks, entry) end
      end
      table.sort(marks, function(a, b) return span(a) < span(b) end)
      assert_equal(#marks, gate == 1 and 2 or 3, "voice " .. voice_idx .. ": the fill mark, the mode's mark, + or -")
      local mark_left, mark_right = span(marks[1])
      local next_left = span(marks[2])
      local what = "voice " .. voice_idx .. " in mode " .. gate .. ": '" .. marks[1].text .. "' (x "
        .. mark_left .. "-" .. mark_right .. ") and '" .. marks[2].text .. "' (from x " .. next_left .. ")"
      assert_true(mark_left >= cursor_end + 1, what .. " leaves a blank column after the cursor (to x " .. cursor_end - 1 .. ")")
      assert_true(next_left - mark_right >= space, what .. " are a space (" .. space .. " px) apart")
      assert_screen_layout(context, "SEQ with fill on voice " .. voice_idx .. " in mode " .. gate)
    end
  end
  S.lib.conditions.hold_fill("grid:1", false)
end)

test("the gate rows edit the voice's gate, its length and release, and a step's own length", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  params:set("v1_seq_gate", 1); params:set("v2_seq_gate", 1)  -- gs-1b: accent, which has no mark
  redraw()
  assert_equal(row_marks(context, 1), 0, "no mark on an ungated voice's row")
  open_edit_view(context)
  assert_equal(go_to(context, "mode"), "accent")
  enc(3, 1); assert_equal(params:get("v1_seq_gate"), 2, "E3 turns the gate on"); assert_equal(shown(context), "gate")
  assert_equal(go_to(context, "gate len"), "0.50 st")
  enc(3, 1); assert_true(params:get("v1_seq_gate_length") > 0.5, "E3 lengthens it")
  assert_equal(go_to(context, "gate rel"), "0.10 s")
  enc(3, -1); assert_true(params:get("v1_seq_gate_release") < 0.1, "E3 shortens the release")
  assert_equal(go_to(context, "swing"), "50%")
  enc(3, 8); assert_equal(params:get("v1_seq_swing"), 58); assert_equal(shown(context), "58%")
  assert_equal(go_to(context, "gate"), "off", "the step's gate: the voice's length")
  seq.set_step_attr(1, 1, "gate", 2)
  assert_equal(shown(context), "2.00 st")
  alt_k2_hold(context)
  assert_equal(seq.step_attr(1, 1, "gate"), nil); assert_equal(shown(context), "off")
  tap(2)  -- back to the pattern view
  context.screen.clear(); redraw()
  assert_equal(row_marks(context, 1), 1, "the pattern view marks voice 1's gated row")
  assert_equal(row_marks(context, 2), 0, "and not voice 2's")
  params:set("v2_seq_gate", 2)
  context.screen.clear(); redraw()
  assert_equal(row_marks(context, 2), 1, "two gated voices, one under the other")
  assert_screen_layout(context, "SEQ with two gated voices")
end)

-- 3.9's grid sequencer, package 1b (design section 5): the voice's gate row
-- is its mode, and the pattern view marks a pulse voice P, a gate voice G
-- and a move voice M where 3.4's G stood; accent has no mark
test("SEQ's mode row turns through the four modes and the pattern view marks each", function()
  local context, S = started_on_seq()
  local function mode_mark(voice_idx)
    for _, entry in ipairs(context.screen.texts) do
      if entry.y == row_y(voice_idx) + 5 and entry.x == 121 and entry.align == "right" then return entry.text end
    end
  end
  open_edit_view(context)
  assert_equal(go_to(context, "mode"), "pulse", "the default mode")
  enc(3, -3); assert_equal(shown(context), "accent")
  for index, name in ipairs({"gate", "move", "pulse"}) do
    enc(3, 1)
    assert_equal(params:get("v1_seq_gate"), index + 1)
    assert_equal(shown(context), name, "E3 turns to " .. name)
  end
  tap(2)  -- back to the pattern view
  for mode, mark in pairs({[1] = false, [2] = "G", [3] = "M", [4] = "P"}) do
    for voice_idx = 1, S.constants.NUM_VOICES do params:set("v" .. voice_idx .. "_seq_gate", mode) end
    context.screen.clear(); redraw()
    for voice_idx = 1, S.constants.NUM_VOICES do
      assert_equal(mode_mark(voice_idx), mark or nil, "voice " .. voice_idx .. " in mode " .. mode)
    end
    assert_screen_layout(context, "SEQ with every voice in mode " .. mode)
  end
end)

-- 3.9's grid sequencer, package 6a (design section 5): the voice rows after
-- mode (floor, move A and B, a length for each of the five lanes, the
-- letter) and the step rows after level (val A, val B)
test("SEQ's new rows show their values at their ends", function()
  local context, S = started_on_seq()
  open_edit_view(context)
  local labels = row_labels(context)
  assert_true(labels:find("mode floor move A move B len A len B len chance len repeats len gate letter gate len",
    1, true) ~= nil, "the voice rows after mode: " .. labels)
  assert_true(labels:find("level val A val B prob", 1, true) ~= nil, "the step rows after level: " .. labels)
  -- the floor in its param's own unit, as PARAMS shows it (6a's review)
  assert_equal(go_to(context, "floor"), "0 %", "the floor at 0")
  enc(3, 200); assert_equal(params:get("v1_seq_gate_floor"), 1); assert_equal(shown(context), "100 %", "and at 1")
  params:set("v1_seq_gate_floor", 0.25)
  assert_equal(shown(context), "25 %"); assert_equal(shown(context), params:string("v1_seq_gate_floor"))
  assert_equal(go_to(context, "move A"), "auto", "A's first option")
  enc(3, 10); assert_equal(shown(context), "cutoff", "and its last")
  enc(3, -10); assert_equal(shown(context), "auto")
  assert_equal(go_to(context, "move B"), "off", "B's first option")
  enc(3, 1); assert_equal(shown(context), "position")
  enc(3, 10); assert_equal(shown(context), "cutoff", "and its last")
  for _, label in ipairs({"len A", "len B", "len chance", "len repeats", "len gate"}) do
    assert_equal(go_to(context, label), "-", label .. " follows")
    enc(3, 1); assert_equal(shown(context), "1", label .. " at 1")
    enc(3, 40); assert_equal(shown(context), "16", label .. " at 16")
  end
  assert_equal(S.lib.lanes.length(1, "chance"), 16, "the row sets the lane's length")
  assert_equal(go_to(context, "letter"), "A", "the first letter")
  enc(3, 10); assert_equal(shown(context), "D", "and the last")
  assert_equal(S.lib.pattern_letters.current(1), "D", "stopped, the letter switches at once")
  enc(3, -10); assert_equal(shown(context), "A")
  for _, label in ipairs({"val A", "val B"}) do
    assert_equal(go_to(context, label), "-", label .. ": none")
    enc(3, 1); assert_equal(shown(context), "1", label .. " at 1")
    enc(3, 40); assert_equal(shown(context), "15", label .. " at 15")
  end
  assert_equal(S.lib.sequencer.step_attr(1, 1, "vb"), 15)
  assert_screen_layout(context, "SEQ's edit view on val B")
end)

test("len A turned below 1 follows", function()
  local context, S = started_on_seq()
  open_edit_view(context)
  go_to(context, "len A")
  enc(3, 3); assert_equal(S.lib.lanes.length(1, "a"), 3, "a turn up from following frees it")
  enc(3, -10); assert_equal(S.lib.lanes.length(1, "a"), 1, "a turn below 1 lands on 1 first")
  enc(3, -1); assert_equal(S.lib.lanes.length(1, "a"), nil, "and below 1 follows")
  assert_equal(shown(context), "-")
  enc(3, -1); assert_equal(S.lib.lanes.length(1, "a"), nil, "nothing below following")
  S.lib.lanes.set_length(1, "gate", 7)
  go_to(context, "len gate"); assert_equal(shown(context), "7")
  context.screen.clear(); redraw()
  -- the hint names a lane's length in a form that fits whole ("E3:len
  -- repeats" would be cut at the row's end)
  assert_equal(hint_text(context), "K2:back K3:step E3:lane len")
  go_to(context, "len repeats")
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:back K3:step E3:lane len")
  go_to(context, "len gate")
  alt_k2_hold(context)
  assert_equal(S.lib.lanes.length(1, "gate"), nil, "the held reset makes the lane follow")
  assert_equal(shown(context), "-")
end)

test("val A writes va and its reset clears it", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  S.cursors.seq_step = 4
  open_edit_view(context)
  go_to(context, "val A")
  enc(3, 9)
  assert_equal(seq.step_attr(1, 4, "va"), 9, "E3 writes the step's value A")
  assert_equal(shown(context), "9")
  assert_equal(seq.step_attr(1, 4, "vb"), nil, "and leaves value B")
  assert_true(S.lib.pages_seq.turn_step(1, 4, "va", -8), "turn_step turns it")
  assert_equal(seq.step_attr(1, 4, "va"), 1)
  assert_true(S.lib.pages_seq.turn_step(1, 4, "va", -1), "below 1 it is none")
  assert_equal(seq.step_attr(1, 4, "va"), nil)
  assert_true(not S.lib.pages_seq.turn_step(1, 4, "va", -1), "nothing below none")
  enc(3, 6)
  key(1, 1); key(2, 1)
  context.clock.run_for(S.constants.ALT_HOLD_SECONDS + 0.05)
  context.screen.clear(); redraw()
  assert_true(hint_text(context):find("K2:reset", 1, true) ~= nil, "the row resets: " .. hint_text(context))
  key(2, 0); key(1, 0)
  assert_equal(seq.step_attr(1, 4, "va"), nil, "the held reset clears it")
  assert_equal(shown(context), "-")
  assert_equal(S.pattern_steps[1][4], nil, "and the step holds nothing")
end)

test("the mode row turned to move gives the set steps values", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  seq.set_level(1, 3, 9); seq.set_level(1, 7, 4); seq.set_level(1, 12, 15)
  seq.set_step_attr(1, 12, "va", 6)
  open_edit_view(context)
  assert_equal(go_to(context, "mode"), "pulse")
  enc(3, -1)
  assert_equal(seq.step_mode(1), "move", "E3 chooses move")
  for _, step in ipairs({3, 7}) do
    local value = seq.step_attr(1, step, "va")
    assert_true(type(value) == "number" and value >= 1 and value <= 15, "set step " .. step .. " has a value A")
  end
  assert_equal(seq.step_attr(1, 12, "va"), 6, "a step with a value A keeps it")
  assert_equal(seq.step_attr(1, 5, "va"), nil, "an empty step gets none")
  enc(3, -10); assert_equal(seq.step_mode(1), "accent", "the first mode")
  seq.set_level(1, 5, 8)
  enc(3, -1); assert_equal(seq.step_attr(1, 5, "va"), nil, "a turn at the end chooses nothing")
  -- move A turned to cutoff opens a closed filter, as the grid's key does
  params:set("v1_filter_mix", 0)
  go_to(context, "move A"); enc(3, 4)
  assert_equal(S.lib.lanes.target(1, "a"), "cutoff")
  assert_equal(params:get("v1_filter_mix"), 1, "the hand's choice of cutoff opens the filter")
end)

test("letter waits on the bar and shows it", function()
  local context, S = started_on_seq()
  local letters = S.lib.pattern_letters
  open_edit_view(context)
  go_to(context, "letter")
  pattern_toggle()
  enc(3, 1)
  assert_equal(letters.current(1), "A", "while the patterns play the letter waits")
  assert_equal(letters.waiting(1), "B")
  assert_equal(shown(context), "A>B", "the row shows the letter waiting")
  enc(3, 1); assert_equal(letters.waiting(1), "C", "a further turn moves the wait")
  assert_equal(shown(context), "A>C")
  enc(3, -2); assert_equal(letters.waiting(1), nil, "back to the playing letter: nothing waits")
  assert_equal(shown(context), "A")
  enc(3, 1)
  context.clock.run_for(2.1)  -- a bar at 120 BPM
  assert_equal(letters.current(1), "B", "the bar switches it")
  assert_equal(shown(context), "B")
  letters.set_order(1, {"A", "A", "B", "A"})
  assert_equal(shown(context), "B AABA", "the order after the letter while it is on")
  enc(3, 1)
  local _, on = letters.order(1)
  assert_true(not on, "a switch by hand turns the order off")
  assert_equal(shown(context), "B>C")
  pattern_toggle()
  assert_equal(shown(context), "B", "a stop ends the wait")
end)

-- Design section 3: a switch ends the step editor "unless the switch is its
-- own" (run_replacement, ruling 71): the editor's letter row switching now
-- keeps it open on its grid key; a switch from elsewhere closes it
test("the step editor's own letter switch keeps it open", function()
  local context, S = started_on_seq()
  context.grid.plug(1, 16, 16)
  context.grid.press(1, 5, 3, 1); context.clock.run_for(0.35)
  local editor = S.lib.pages_seq.step_editor()
  assert_true(editor ~= nil and editor.voice == 3 and editor.step == 5, "the grid key opened voice 3's step 5")
  go_to(context, "letter")
  enc(3, 1)
  assert_equal(S.lib.pattern_letters.current(3), "B", "stopped, the editor's row switches at once")
  assert_true(S.lib.pages_seq.step_editor() ~= nil, "and the editor stays open")
  assert_equal(shown(context), "B")
  S.lib.pattern_letters.switch(3, "C")
  assert_equal(S.lib.pages_seq.step_editor(), nil, "a switch from elsewhere closes it")
  context.grid.press(1, 5, 3, 0)
end)

-- 6a's review: a switch the editor's letter row leaves waiting is the bar
-- hook's when it lands (S.lib.sequencer.on_bar), not the editor's, so it
-- closes the editor as any replacement from elsewhere does
test("a waiting letter switch made from the step editor closes it when the bar lands", function()
  local context, S = started_on_seq()
  context.grid.plug(1, 16, 16)
  pattern_toggle()
  context.grid.press(1, 5, 3, 1); context.clock.run_for(0.35)
  assert_true(S.lib.pages_seq.step_editor() ~= nil, "the grid key opened the editor")
  go_to(context, "letter")
  enc(3, 1)
  assert_equal(S.lib.pattern_letters.waiting(3), "B", "playing, the switch waits for the bar")
  assert_true(S.lib.pages_seq.step_editor() ~= nil, "and the editor stays open meanwhile")
  context.clock.run_for(2.1)  -- a bar at 120 BPM
  assert_equal(S.lib.pattern_letters.current(3), "B", "the bar switches it")
  assert_equal(S.lib.pages_seq.step_editor(), nil, "and closes the editor")
  local step_5 = S.patterns[3][5]
  context.grid.press(1, 5, 3, 0)
  assert_equal(S.patterns[3][5], step_5, "the key's release toggles nothing")
  pattern_toggle()
end)

-- Every new row at its widest in the layout states (the layout tests draw
-- them: ui_layout_pages_1_test.lua)
test("SEQ's layout states draw every new row at its widest", function()
  local want = {floor = "100 %", ["move A"] = "position", ["move B"] = "position", ["len A"] = "16",
    ["len B"] = "16", ["len chance"] = "16", ["len repeats"] = "16", ["len gate"] = "16",
    letter = "A ABDABDAB", ["val A"] = "15", ["val B"] = "15"}
  local letters = {}
  local function letter_seen(label, value) if label == "letter" then letters[value] = true end end
  local drawn = draw_windows("edit view v7 step 16 bookmarks rows ", letter_seen)
  for label, text in pairs(want) do
    if label ~= "letter" then assert_equal(drawn[label], text, label .. " at its widest") end
  end
  draw_windows("edit view, a letter waiting", letter_seen)
  assert_true(letters[want.letter], "the letter with an order of eight at its widest")
  assert_true(letters["A>B"], "and a letter waiting")
end)

-- 6a: a window whose second row is a section's label starts a row early,
-- so no row is skipped; every family of edit view windows draws all its
-- rows, with no window to spare (the eight-note windows: the chord's test)
test("every family of SEQ's edit view windows draws all its rows", function()
  -- one note and its add row; a synth voice has no slice and no bookmark row
  for _, family in ipairs({{"v1", true, 42}, {"v7", true, 42}, {"v1", false, 40}, {"v7", false, 40}}) do
    local voice, bookmarks, rows = family[1], family[2], family[3]
    local drawn, count, spare = draw_windows("edit view " .. voice .. " step 16 " .. (bookmarks and "bookmarks " or "")
      .. "rows ")
    local where = voice .. (bookmarks and " with bookmarks" or " without")
    assert_equal(row_count(drawn), rows, where .. ": every row drawn")
    assert_equal(spare, 0, where .. ": none of its " .. count .. " windows to spare")
  end
end)

-- The level's one writer (S.lib.sequencer.set_level): SEQ's encoder, its
-- edit view's level row and its reset row write through it, and so ask
-- the gate rule
test("SEQ's three level writes go through the sequencer's one writer", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  local writes = {}
  local real_set_level = seq.set_level
  seq.set_level = function(voice_idx, step, level)
    writes[#writes + 1] = voice_idx .. ":" .. step .. ":" .. level
    return real_set_level(voice_idx, step, level)
  end
  S.cursors.seq_step = 5
  enc(3, 4)
  assert_equal(table.concat(writes, " "), "1:5:4", "E3 in the pattern view")
  S.lib.pages_seq.turn_step(1, 5, "level", 3)
  assert_equal(writes[2], "1:5:7", "the edit view's level row")
  open_edit_view(context)
  go_to(context, "level")
  alt_k2_hold(context)
  seq.set_level = real_set_level
  assert_equal(writes[#writes], "1:5:0", "the reset row")
  assert_equal(S.patterns[1][5], 0)
end)

test("open_step_editor shows the editor over any page and close_step_editor returns to it", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local pages_seq = S.lib.pages_seq
  show_page("MAIN")
  assert_equal(pages_seq.step_editor(), nil, "no editor before an open")
  assert_equal(pages_seq.open_step_editor(3, 5, 1), true)
  context.screen.clear(); redraw()
  assert_true(h.screen_shows(context, "v3 step 5"), "the screen shows the editor")
  assert_equal(context.screen.texts[1].text, "STEP", "the header names the step editor over MAIN (#901)")
  local editor = pages_seq.step_editor()
  assert_equal(editor.voice, 3); assert_equal(editor.step, 5); assert_equal(editor.port, 1)
  assert_equal((cursor_row(context)), "level", "it opens on the step's level")
  enc(1, 2)
  assert_equal(local_value("ui_page"), 1, "E1 does nothing")
  enc(3, 4)
  assert_equal(S.patterns[3][5], 4, "E3 sets the editor's step's level")
  local selected = S.selected_voice
  enc(2, 1); context.screen.clear(); redraw()
  assert_equal((cursor_row(context)), "val A", "E2 moves the editor's row (3.9's 6a: val A after level)")
  assert_equal(S.selected_voice, selected, "the selected voice stays")
  pages_seq.close_step_editor(1)
  assert_equal(pages_seq.step_editor(), nil, "closed")
  assert_equal(S.lib.ui_modal.top(), nil, "the owner is popped")
  context.screen.clear(); redraw()
  assert_true(not h.screen_shows(context, "v3 step 5"), "MAIN again")
  assert_screen_layout(context, "MAIN after the step editor")
  -- a second open from another port replaces the first, whose close then
  -- does nothing
  assert_equal(pages_seq.open_step_editor(3, 5, 1), true)
  enc(3, 1)
  assert_equal(pages_seq.open_step_editor(6, 12, 2), true)
  editor = pages_seq.step_editor()
  assert_equal(editor.voice, 6); assert_equal(editor.step, 12); assert_equal(editor.port, 2)
  pages_seq.close_step_editor(1)
  assert_true(pages_seq.step_editor() ~= nil, "the first port's close leaves the second's editor")
  pages_seq.close_step_editor(2)
  assert_equal(pages_seq.step_editor(), nil)
  assert_equal(S.lib.ui_modal.top(), nil)
  -- an editor for no step opens nothing
  assert_equal(pages_seq.open_step_editor(8, 1, 1), false, "voice 8")
  assert_equal(pages_seq.open_step_editor(1, 17, 1), false, "step 17")
  assert_equal(pages_seq.step_editor(), nil)
  for _, page in ipairs({ "VOICE", "SEQ", "BUFFER", "SETUP" }) do
    show_page(page)
    pages_seq.open_step_editor(7, 16, 1)
    context.screen.clear(); redraw()
    assert_true(h.screen_shows(context, "v7 step 16"), "the editor over " .. page)
    pages_seq.close_step_editor(1)
  end
end)

test("the step editor's keys act on its own voice and step", function()
  local context, S = started_on_seq()
  local seq = S.lib.sequencer
  local pages_seq = S.lib.pages_seq
  S.selected_voice = 1; S.cursors.seq_step = 1
  pages_seq.open_step_editor(4, 6, 1)
  tap(3)
  assert_equal(S.patterns[4][6], 15, "K3 turns the editor's step on")
  assert_equal(S.patterns[1][1], 0, "not the page's")
  key(1, 1); enc(2, 2); key(1, 0)
  assert_equal(pages_seq.step_editor().step, 8, "ALT+E2 moves the editor's step")
  assert_equal(S.cursors.seq_step, 1, "and leaves SEQ's cursor")
  context.screen.clear(); redraw()
  assert_true(h.screen_shows(context, "v4 step 8"))
  math.randomseed(4)
  key(1, 1); tap(2); key(1, 0)
  local set = 0
  for step = 1, 16 do if S.patterns[4][step] > 0 then set = set + 1 end end
  assert_true(set > 0, "a quick ALT+K2 randomizes the editor's voice")
  for step = 1, 16 do assert_equal(S.patterns[1][step], 0, "and no other voice") end
  key(1, 1); tap(2); key(1, 0)
  for step = 1, 16 do
    assert_equal(S.patterns[4][step], step == 6 and 15 or 0, "a second quick press undoes it: step " .. step)
  end
  enc(2, 3); enc(3, -10)  -- 3.9's 6a: past val A and val B to prob
  assert_equal(seq.step_attr(4, 8, "prob"), 90)
  key(1, 1); key(2, 1); context.clock.run_for(0.6)
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:reset K3:clr E2:step", "held: letting go resets the row")
  key(2, 0); key(1, 0)
  assert_equal(seq.step_attr(4, 8, "prob"), nil, "the hold reset the row")
  key(1, 1); tap(3); key(1, 0)
  for step = 1, 16 do assert_equal(S.patterns[4][step], 0, "ALT+K3 clears the editor's voice") end
  tap(2)
  assert_equal(pages_seq.step_editor(), nil, "K2 closes the editor")
  context.screen.clear(); redraw()
  assert_true(not h.screen_shows(context, "v4 step 8"), "SEQ again")
  assert_true(not S.pattern_playing, "K2 in the editor never plays")
end)

test("the hint rows", function()
  local context, S = started_on_seq()
  local function hints() context.screen.clear(); redraw(); return hint_text(context) end
  assert_equal(hints(), "K2:play K3:step E3:level", "the pattern view")
  key(1, 1); assert_equal(hints(), "K2:rand K3:clr E3:bpm", "with ALT")
  key(2, 1); context.clock.run_for(0.6)
  assert_equal(hints(), "K2:edit K3:clr E3:bpm", "ALT+K2 held: letting go opens the edit view")
  key(2, 0); key(1, 0)
  assert_equal(hints(), "K2:back K3:step E3:length", "the edit view, on its first row")
  go_to(context, "gate rel"); assert_equal(hints(), "K2:back K3:step E3:gate rel")
  go_to(context, "prob"); assert_equal(hints(), "K2:back K3:step E3:prob")
  go_to(context, "clear"); assert_equal(hints(), "K2:back K3:clr", "on the clear row K3 clears")
  go_to(context, "quantize"); assert_equal(hints(), "K2:back K3:step E3:quantize")
  key(1, 1); assert_equal(hints(), "K2:rand K3:clr E2:step", "the edit view with ALT")
  key(2, 1); context.clock.run_for(0.6)
  assert_equal(hints(), "K2:reset K3:clr E2:step", "held: letting go resets the row")
  key(2, 0); key(1, 0)
  -- the euclid and clear rows have nothing to reset: held, letting go only
  -- cancels the quick press's randomize (#596)
  local function held_hints()
    key(1, 1); key(2, 1); context.clock.run_for(0.6)
    local with_alt = hints()
    key(1, 0)
    local alone = hints()
    key(2, 0)
    return with_alt, alone
  end
  for _, label in ipairs({ "euclid", "clear" }) do
    go_to(context, label)
    local pattern = steps_of(S, S.selected_voice)
    local with_alt, alone = held_hints()
    assert_equal(with_alt, "K2:cancel K3:clr E2:step", "held on " .. label .. ": letting go does nothing")
    assert_equal(alone, "K2:cancel", "K1 let go first on " .. label .. ": K2's hint alone")
    assert_true(same_steps(steps_of(S, S.selected_voice), pattern), "and letting go on " .. label .. " changed nothing")
  end
  S.lib.pages_seq.open_step_editor(2, 4, 1)
  assert_equal(hints(), "K2:back K3:step E3:level", "the step editor")
  key(1, 1); assert_equal(hints(), "K2:rand K3:clr E2:step", "the step editor with ALT")
  key(1, 0)
  local with_alt, alone = held_hints()
  assert_equal(with_alt, "K2:reset K3:clr E2:step", "held on the editor's level: letting go resets it")
  assert_equal(alone, "K2:reset")
  for _, label in ipairs({ "euclid", "clear" }) do
    go_to(context, label)
    with_alt, alone = held_hints()
    assert_equal(with_alt, "K2:cancel K3:clr E2:step", "held on the editor's " .. label .. ": letting go does nothing")
    assert_equal(alone, "K2:cancel", "K1 let go first on the editor's " .. label)
  end
  S.lib.pages_seq.close_step_editor(1)
  go_to(context, "quantize")
  assert_equal(hints(), "K2:back K3:step E3:quantize", "the edit view under it again")
end)

-- #592: over a page that does not animate (MAIN), the frame clock alone
-- (no redraw() here) turns the editor's hint at the hold time and moves its
-- strip's playhead
test("over MAIN the step editor's hint and playhead move with the frame clock alone (#592)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  show_page("MAIN")
  S.lib.pages_seq.open_step_editor(1, 1, 1)
  key(1, 1); key(2, 1)
  context.clock.run_for(0.6)
  assert_equal(hint_text(context), "K2:reset K3:clr E2:step", "held past the hold time: a frame draws the reset's hint")
  key(2, 0); key(1, 0)
  -- voice 1 at 1/16 sounds step 3 from 0.25 s to 0.375 s; a frame comes every 1/15 s
  pattern_toggle()
  context.clock.run_for(0.36)
  local playing = rect_at(context, 60 + 2 * 4, 13, 3, 3)
  assert_true(playing, "the strip's step 3 is drawn")
  assert_equal(playing.level, 4, "and plays (an empty step at 4)")
  assert_equal(rect_at(context, 60, 13, 3, 3).level, 1, "step 1 no longer plays")
  pattern_toggle()
  S.lib.pages_seq.close_step_editor(1)
end)

-- The norns menu can take ALT+K2's release (K1 let go and tapped while K2
-- is down): the editor's press must not outlive it, or its owner would
-- animate (redraw at 15 fps) and its hint stay K2:reset until it closes
test("a K2 release the norns menu takes leaves the step editor neither animating nor at K2:reset", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local owner = S.lib.pages_seq.step_editor_owner
  S.lib.pages_seq.open_step_editor(2, 4, 1)
  key(1, 1); key(2, 1)
  context.clock.run_for(0.6)
  assert_true(owner.animates(), "held: the editor animates")
  _menu.set_mode(true)   -- the menu opens; K2's release goes to it
  _menu.set_mode(false)
  assert_true(not S.pattern_playing)
  assert_equal(owner.animates(), false, "after the menu, with the patterns stopped, no animation")
  key(1, 1)
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:rand K3:clr E2:step", "the hint is back to the quick press's")
  key(1, 0)
  S.lib.pages_seq.close_step_editor(1)
end)

-- Ruling 71: the editor's own pattern replacements keep it open; the grids
-- read step_editor_replacing() in end_step_gestures to tell them apart
test("step_editor_replacing is true exactly while the editor's own action replaces the pattern", function()
  local context, S = started_on_seq()
  local pages_seq = S.lib.pages_seq
  local seen = {}
  local real = S.lib.grid_core.end_step_gestures
  S.lib.grid_core.end_step_gestures = function(voice_idx)
    seen[#seen + 1] = tostring(pages_seq.step_editor_replacing())
    return real(voice_idx)
  end
  local function take()
    local text = table.concat(seen, " ")
    for index = #seen, 1, -1 do seen[index] = nil end
    return text
  end
  assert_equal(pages_seq.step_editor_replacing(), false, "no editor open")
  pages_seq.open_step_editor(2, 3, 1)
  go_to(context, "euclid"); take()
  enc(3, 2); assert_equal(take(), "true", "E3 on euclid")
  key(1, 1); enc(3, 1); key(1, 0); assert_equal(take(), "true", "ALT+E3 on euclid")
  go_to(context, "clear"); take()
  tap(3); assert_equal(take(), "true", "K3 on the clear row")
  key(1, 1); tap(3); key(1, 0); assert_equal(take(), "true", "ALT+K3")
  math.randomseed(2)
  key(1, 1); tap(2); assert_equal(take(), "true", "ALT+K2's randomize")
  tap(2); key(1, 0); assert_equal(take(), "true", "and its undo")
  S.lib.sequencer.replace_pattern(2, {}); assert_equal(take(), "false", "a replacement from outside, the editor open")
  clear_pattern(5); assert_equal(take(), "false", "another voice's clear from outside")
  assert_equal(pages_seq.step_editor_replacing(), false, "false between actions")
  assert_true(pages_seq.step_editor() ~= nil, "the editor is still open")
  -- a replacement that raises still sets it back to false
  S.lib.grid_core.end_step_gestures = function() error("probe raises") end
  go_to(context, "euclid")
  local ok = pcall(enc, 3, 1)
  S.lib.grid_core.end_step_gestures = real
  assert_true(not ok, "the probe raised through the editor's E3")
  assert_equal(pages_seq.step_editor_replacing(), false, "back to false after a raise")
  pages_seq.close_step_editor(1)
  assert_equal(pages_seq.step_editor_replacing(), false, "and with no editor")
end)

-- 3.7 (design §5.3, package 2b): a step's slice, shown while the voice reads a buffer
test("the slice row follows cond on a buffer voice and turns off, then 1 to 64", function()
  local context, S = started_on_seq()
  local seq, pages_seq = S.lib.sequencer, S.lib.pages_seq
  open_edit_view(context)
  assert_true(not row_labels(context):find("slice", 1, true), "a synth voice has no slice row")
  assert_true(not pages_seq.turn_step(1, 3, "slice", 1), "nor a slice to turn")
  assert_equal(seq.step_attr(1, 3, "slice"), nil)
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  S.cursors.seq_step = 3
  assert_equal(go_to(context, "slice"), "off")
  enc(3, 1); assert_equal(seq.step_attr(1, 3, "slice"), 1); assert_equal(shown(context), "1")
  enc(3, 100); assert_equal(seq.step_attr(1, 3, "slice"), 64, "it stops at 64"); assert_equal(shown(context), "64")
  enc(3, -100); assert_equal(seq.step_attr(1, 3, "slice"), 1, "1 first")
  enc(3, -1); assert_equal(seq.step_attr(1, 3, "slice"), nil, "then off"); assert_equal(shown(context), "off")
  enc(3, 5)
  alt_k2_hold(context)
  assert_equal(seq.step_attr(1, 3, "slice"), nil, "ALT+K2 held resets it")
  for _, bad in ipairs({0, 65, 2.5, "3"}) do
    seq.set_step_attr(1, 3, "slice", bad)
    assert_equal(seq.step_attr(1, 3, "slice"), nil, "refused: " .. tostring(bad))
  end
end)


-- #866: the step editor's ALT+K2 reads the modal's press time
-- (S.lib.ui_modal.held_seconds): a second open replaces the owner, so the
-- press is forgotten and its release does nothing
test("an ALT+K2 held across a second open of the step editor holds nothing", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local owner = S.lib.pages_seq.step_editor_owner
  show_page("MAIN")
  S.lib.pages_seq.open_step_editor(1, 1, 1)
  key(1, 1); key(2, 1)
  context.clock.run_for(0.6)
  assert_true(owner.animates(), "held: the editor animates")
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:reset K3:clr E2:step", "held past the hold time: the reset's hint")
  S.lib.pages_seq.open_step_editor(2, 3, 2)
  assert_equal(S.lib.ui_modal.held_seconds(owner, 2), nil, "the second open forgets the press")
  assert_equal(owner.animates(), false, "the editor stops animating")
  context.screen.clear(); redraw()
  assert_equal(hint_text(context), "K2:rand K3:clr E2:step", "the hint is the quick press's")
  key(2, 0); key(1, 0)
  S.lib.pages_seq.close_step_editor(2)
end)


-- #876: while a quantized start waits for its bar, K2 takes it back, and
-- the hint says so; the bar's start then reads K2:stop
test("SEQ's hint reads K2:cancel while a start waits", function()
  local context, S = started_on_seq()
  params:set("quantize_actions", 3)  -- bar
  context.clock.run_for((1.5 - clock.get_beats()) * clock.get_beat_sec())
  tap(2)
  assert_equal(S.lib.sequencer.play_state(), "armed", "the start waits")
  redraw()
  assert_equal(hint_text(context), "K2:cancel K3:step E3:level", "K2 takes the start back")
  tap(2)
  assert_equal(S.lib.sequencer.play_state(), "stopped", "K2 took it back")
  redraw()
  assert_equal(hint_text(context), "K2:play K3:step E3:level", "stopped: K2 plays")
  tap(2)
  context.clock.run_for((4.05 - clock.get_beats()) * clock.get_beat_sec())
  assert_equal(S.lib.sequencer.play_state(), "playing", "the bar started it")
  redraw()
  assert_equal(hint_text(context), "K2:stop K3:step E3:level", "playing: K2 stops")
  tap(2)
end)


-- #876 review: the hint follows a start begun or taken back off the
-- screen (a grid's PL, the arc's button), with no redraw of its own: the
-- screen's next frame shows it
test("SEQ's hint follows a start begun or taken back from a grid or the arc", function()
  local context, S = started_on_seq()
  context.grid.plug(1, 16, 8)
  context.arc.plug(1)
  local frame = 1 / S.constants.UI_PAGES.FRAMES_PER_SECOND
  params:set("quantize_actions", 3)  -- bar
  context.clock.run_for((1.5 - clock.get_beats()) * clock.get_beat_sec())
  context.clock.run_for(frame * 2)
  assert_equal(hint_text(context), "K2:play K3:step E3:level", "stopped")
  context.grid.press(1, 1, 8, 1); context.grid.press(1, 1, 8, 0)  -- PL
  assert_equal(S.lib.sequencer.play_state(), "armed", "PL's start waits")
  context.clock.run_for(frame * 2)
  assert_equal(hint_text(context), "K2:cancel K3:step E3:level", "the next frame says K2 cancels")
  context.grid.press(1, 1, 8, 1); context.grid.press(1, 1, 8, 0)  -- PL again
  assert_equal(S.lib.sequencer.play_state(), "stopped", "PL took it back")
  context.clock.run_for(frame * 2)
  assert_equal(hint_text(context), "K2:play K3:step E3:level", "the next frame is idle again")
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  assert_equal(S.lib.sequencer.play_state(), "armed", "the arc's button starts it")
  context.clock.run_for(frame * 2)
  assert_equal(hint_text(context), "K2:cancel K3:step E3:level", "the arc's start shows")
  context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
  context.clock.run_for(frame * 2)
  assert_equal(hint_text(context), "K2:play K3:step E3:level", "the arc's take-back shows")
end)

-- #921: the pattern view's status line, at y 54 between the last row and
-- the hint row: the chain's place, an armed division reset and the step
-- outputs that failed, left to right. Its text, or nil while none holds
local STATUS_Y = 54
local function status_text(context)
  context.screen.clear(); redraw()
  local found
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == STATUS_Y then
      assert_true(found == nil, "one status string")
      found = entry
    end
  end
  if found then assert_equal(found.x, 0, "the status line starts at x 0") end
  return found and found.text
end

-- The status line as the next frame draws it, after change() (a change
-- the page shows must ask for a redraw: SEQ does not animate once stopped)
local function status_after(context, where, change)
  h.assert_drawn_on_next_frame(context, nil, where, change)
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == STATUS_Y then return entry.text end
  end
end

-- The real targets output made to fail at its first hit
local function break_targets(S)
  for _, output in ipairs(S.registry.step_outputs) do
    if output.name == "targets" then
      output.available = nil
      output.play = function() error("boom") end
    end
  end
end

test("SEQ shows an armed division reset", function()
  local context, S = started_on_seq()
  S.patterns[1][1] = 15
  assert_equal(status_text(context), nil, "stopped: nothing")
  params:set("seq_division_reset", 1)
  assert_equal(status_text(context), nil, "a reset asked for while stopped arms nothing")
  tap(2)
  context.clock.run_for(0.3)
  assert_equal(status_text(context), nil, "playing, nothing waits")
  params:set("seq_division_reset", 1)
  assert_equal(status_text(context), "[reset at bar]", "the reset waits for its bar")
  assert_screen_layout(context, "SEQ with a reset armed")
  context.clock.run_for(1.7 + 0.01)  -- the bar: 2 s after the start
  assert_equal(status_text(context), nil, "the bar took it")
  params:set("seq_division_reset", 1)
  assert_equal(status_text(context), "[reset at bar]", "armed again")
  -- a stop from anywhere (here the sequencer's own) clears it on the next frame
  assert_equal(status_after(context, "a stop", function() pattern_clock_stop() end), nil, "a stop drops it")
end)

test("SEQ shows the chain's scene and the bars to its next link", function()
  local context, S = started_on_seq()
  S.patterns[1][1] = 15; capture_scene(16)
  params:set("seq_chain_from", 16); params:set("seq_chain_scenes", 1); params:set("seq_chain_bars", 16)
  params:set("seq_chain", 1)
  assert_equal(status_text(context), nil, "the chain on but stopped: nothing")
  tap(2)
  assert_equal(status_text(context), "[S16 16 bars]", "a start links S16, 16 bars to the next link")
  context.clock.run_for(2.0 + 0.01)
  assert_equal(status_text(context), "[S16 15 bars]", "a bar on: 15 to go")
  context.clock.run_for(28.0)  -- 2 s before the link at 16 bars (32 s)
  assert_equal(status_text(context), "[S16 1 bar]", "one bar, singular")
  -- the link's step 1 fails the targets output
  break_targets(S)
  local real_print = _G.print
  _G.print = function() end
  context.clock.run_for(2.0)
  _G.print = real_print
  assert_equal(status_text(context), "[S16 16 bars] [targets off]", "linked again, 16 bars ahead; targets off")
  -- all three at once, at their widest: the short forms, still on one line
  params:set("seq_division_reset", 1)
  assert_equal(status_text(context), "[S16 16b] [reset] [targets off]", "the three at once")
  assert_screen_layout(context, "SEQ with the chain, a reset and a failed output")
  -- a chain with no scene to link
  context.clock.run_for(2.0)
  params:set("seq_chain_from", 15)  -- an empty slot, the range's only one
  params:set("seq_chain", 0); params:set("seq_chain", 1)
  assert_equal(status_text(context), "chain [none] [targets off]", "no playable scene in the range")
  -- #921 review: with a reset too, each chain mark's short form keeps targets whole
  params:set("seq_division_reset", 1)
  assert_equal(status_text(context), "[chain -] [reset] [targets off]", "none, a reset and targets: short")
  assert_screen_layout(context, "SEQ with no scene to link, a reset and a failed output")
  params:set("seq_chain_from", 16)
  assert_equal(status_text(context), "[S- 1b] [reset] [targets off]", "before the first link, short")
  assert_screen_layout(context, "SEQ before the chain's first link, a reset and a failed output")
  context.clock.run_for(2.0)  -- past the reset's bar
  params:set("seq_chain", 0); params:set("seq_chain", 1)
  assert_equal(status_text(context), "[chain 1 bar] [targets off]", "a scene to link at the next bar")
  -- a stop clears the chain's place on the next frame; the failed output stays
  assert_equal(status_after(context, "a stop", function() pattern_clock_stop() end), "[targets off]",
    "stopped: the chain's place goes")
end)

test("SEQ shows an empty chain range as soon as it changes and keeps the last link for playback", function()
  local context, S = started_on_seq()
  capture_scene(1)
  params:set("seq_chain_scenes", 1)
  params:set("seq_chain_bars", 2)
  params:set("seq_chain", 1)
  tap(2)
  assert_equal(status_text(context), "[S1 2 bars]", "S1 linked at the start")
  params:set("seq_chain_from", 2)
  assert_equal(status_text(context), "chain [none]", "the new range contains only empty S2")
  context.clock.run_for(2.01)
  assert_equal(status_text(context), "chain [none]", "still empty after a bar")
  context.clock.run_for(2.0)
  assert_equal(status_text(context), "chain [none]", "the due link found nothing")
  local slot, bars = S.lib.sequencer.chain_place()
  assert_equal(slot, 1, "playback remembers the last link")
  assert_equal(bars, 2, "playback kept its two-bar interval")

  S.scenes[1].data = {}  -- a populated slot with invalid data
  params:set("seq_chain_from", 16)
  params:set("seq_chain_scenes", 3)  -- S16, S1, S2
  assert_equal(status_text(context), "chain [none]", "an invalid scene cannot fill the wrapped range")
  capture_scene(16)
  capture_scene(2)
  context.clock.run_for(2.0)
  assert_equal(status_text(context), "[S1 1 bar]", "playback still sounds S1 until its next link")
  context.clock.run_for(2.0)
  assert_equal(status_text(context), "[S2 2 bars]", "the next playable scene after S1 is S2")
  params:set("seq_chain_next", 0)
  params:set("seq_chain_random", 100)
  local real_random, draws = math.random, 0
  math.random = function(...) draws = draws + 1; return real_random(...) end
  local text = status_text(context)
  math.random = real_random
  assert_equal(text, "[S2 2 bars]", "redrawing a random chain keeps its place")
  assert_equal(draws, 0, "rendering never draws the chain's next move")
end)

test("SEQ names a step output that failed, until the next start", function()
  local context, S = started_on_seq()
  S.patterns[1][1] = 15
  local failing = true
  S.register_step_output({name = "a very long output name for the screen",
    play = function() if failing then error("boom") end end})
  local real_print = _G.print
  _G.print = function() end
  tap(2)
  context.clock.run_for(0.3)
  _G.print = real_print
  local one = status_text(context)
  assert_true(one:find("^%[a very long output") ~= nil and one:find(" off%]$") ~= nil, "named, cut to fit: " .. one)
  -- its ink, from x 0, ends on the screen (text_extents is the ink, #1377)
  assert_true(screen.text_extents(one) <= 128, "within the screen")
  assert_screen_layout(context, "SEQ with a long output name")
  break_targets(S)
  _G.print = function() end
  context.clock.run_for(2.0)  -- step 1 again
  _G.print = real_print
  local both = status_text(context)
  assert_true(both:find("^%[a very long output") ~= nil and both:find(" %+1 off%]$") ~= nil,
    "the first, cut to fit, and one more: " .. both)
  assert_true(screen.text_extents(both) <= 128, "within the screen")
  assert_screen_layout(context, "SEQ with two failed outputs")
  tap(2)
  assert_equal(status_text(context), both, "a stop keeps them shown")
  failing = false
  S.patterns[1][1] = 15
  for _, output in ipairs(S.registry.step_outputs) do
    if output.name == "targets" then output.play = function() end end
  end
  tap(2)
  assert_equal(status_text(context), nil, "a start plays them again")
  tap(2)
end)

-- #921 review: a cut name never ends in a lone letter of a cut word
test("a failed output's name is cut with no lone letter left", function()
  local context, S = started_on_seq()
  S.patterns[1][1] = 15
  -- "verry": a norns measures the ink (#1377), so the cut falls after the l
  S.register_step_output({name = "an output with a verry long name", play = function() error("boom") end})
  local real_print = _G.print
  _G.print = function() end
  tap(2)
  context.clock.run_for(0.3)
  _G.print = real_print
  assert_equal(status_text(context), "[an output with a verry off]", "the cut 'l' of long dropped")
  assert_equal(S.lib.pages_seq.cut_name("abc defgh", h.text_width("abc d")), "abc", "a one-letter fragment goes")
  assert_equal(S.lib.pages_seq.cut_name("abc defgh", h.text_width("abc de")), "abc de", "two letters stay")
  assert_equal(S.lib.pages_seq.cut_name("abc a defgh", h.text_width("abc a ")), "abc a", "a whole one-letter word stays")
  assert_equal(S.lib.pages_seq.cut_name("abcdef", h.text_width("a")), "", "a name cut to one letter: nothing")
  assert_equal(S.lib.pages_seq.cut_name("abc", h.text_width("abc")), "abc", "a name that fits is whole")
  tap(2)
  -- #1377: the line's ink ends on the screen at every cut, one failed
  -- output or two (" +1" by its advance: its leading space has no ink)
  local real_failed = S.lib.sequencer.failed_outputs
  for length = 1, 40 do
    local name = string.rep("W", math.floor(length / 4) + 12) .. ({"", "i", "(", "(i"})[length % 4 + 1]
    for _, failed in ipairs({{name}, {name, "other"}}) do
      S.lib.sequencer.failed_outputs = function() return failed end
      local text = S.lib.pages_seq.status_text()
      assert_true(screen.text_extents(text) <= 128, "'" .. text .. "' ends on the screen (" .. screen.text_extents(text) .. " px)")
    end
  end
  S.lib.sequencer.failed_outputs = real_failed
end)

end
