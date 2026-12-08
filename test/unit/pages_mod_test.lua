-- test/unit/pages_mod_test.lua
-- The MOD page (lib/pages/mod.lua, 3.4, design §10 and §10.2): the list of
-- sections and their rows, drawn from the modulation sources' records, the
-- macro bank, the target view, the gesture and LFO rows, the matrix rows and
-- the routing view, learn, the section randomize and its undo, the hints
-- Run alone: lua test/run.lua pages_mod

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, local_value, finish_startup = h.load_strata, h.local_value, h.finish_startup
local show_page, hint_text, assert_screen_layout, text_span = h.show_page, h.hint_text, h.assert_screen_layout, h.text_span
local tap, screen_shows = h.tap, h.screen_shows

-- The list view's rows: five from y 18, 8 px apart; section labels at x 0
-- (level 2), a row's label at x 6, its text at x 24, its value right at 124
local LIST_YS = { 18, 26, 34, 42, 50 }
local ROW_LABEL_X = 6

local function loaded()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  show_page("MOD")
  return context, S
end

-- Put the list cursor on a row by its id (the page's own placing)
local function place(S, id)
  assert_true(S.lib.pages_mod.place(id), "MOD has a row " .. id)
  redraw()
end

-- The texts of row y from x 1 on: the left-aligned ones joined by a space,
-- then two spaces and the right-aligned ones joined as they touch
-- ("R3 L2>v3 pitch~  +40%", "1 v3 pitch  20>90%")
local function row_text(context, y, from_x)
  local left, right = {}, {}
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == y and entry.x >= (from_x or 1) then
      table.insert(entry.align == "right" and right or left, entry)
    end
  end
  local function by_x(a, b) return select(1, text_span(a)) < select(1, text_span(b)) end
  table.sort(left, by_x); table.sort(right, by_x)
  local left_text, right_text = {}, {}
  for _, entry in ipairs(left) do left_text[#left_text + 1] = entry.text end
  for _, entry in ipairs(right) do right_text[#right_text + 1] = entry.text end
  local text = table.concat(left_text, " ")
  if #right_text > 0 then text = text .. (text ~= "" and "  " or "") .. table.concat(right_text) end
  return text
end

-- The list row whose label (at x 6) reads `label`: its y and level, or nil
local function list_row(context, label)
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == ROW_LABEL_X and entry.text == label and entry.y >= 18 and entry.y <= 50 then return entry end
  end
end

-- The label of the row under the cursor: the brightest at x 6 (15, or 10
-- on a dim row: a routing that is off or incomplete)
local function cursor_label(context)
  local best
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == ROW_LABEL_X and entry.level >= 10 and entry.y >= 18 and entry.y <= 50
        and (best == nil or entry.level > best.level) then
      best = entry
    end
  end
  return best and best.text
end

-- The section labels drawn (x 0, level 2, inside the list)
local function section_labels(context)
  local labels = {}
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == 0 and entry.level == 2 and entry.y >= 18 and entry.y <= 50 then labels[#labels + 1] = entry.text end
  end
  return labels
end

local function alt_k2_quick() key(1, 1); key(2, 1); key(2, 0); key(1, 0) end

local function alt_k2_held(context)
  key(1, 1); key(2, 1)
  context.clock.run_for(local_value("S").constants.ALT_HOLD_SECONDS)
end

-- A touch a surface makes on another page: VOICE's E3 on one of a voice's
-- params (the voice selected, the cursor put on the param's row)
local function voice_e3(S, voice_idx, param_id, d)
  show_page("VOICE")
  S.lib.ui_keys.select_voice_by(voice_idx - S.selected_voice)
  local index = S.lib.pages_voice.row_of(param_id)
  assert_true(index, "VOICE has a row " .. param_id)
  S.lib.pages_voice.place_cursor(index)
  enc(3, d)
end

-- The header's text at x 40, a flash or a notice (nil: the page dots)
local function header_notice(context)
  context.screen.clear(); redraw()
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == 8 and entry.x == 40 then return entry.text end
  end
end

-- Every param's value, joined (what a press that changes nothing leaves)
local function param_snapshot()
  local ids = {}
  for id in pairs(params.lookup) do ids[#ids + 1] = id end
  table.sort(ids)
  local parts = {}
  for _, id in ipairs(ids) do parts[#parts + 1] = id .. "=" .. tostring(params:get(id)) end
  return table.concat(parts, ";")
end

test("MOD is the sixth page and the header shows ten dots", function()
  local context, S = loaded()
  local C = S.constants
  assert_equal(table.concat(C.UI_PAGES, " "), "MAIN VOICE SEQ FX LFO MOD BUFFER SCENES SETUP IO")
  assert_equal(C.UI_PAGES.index.MOD, 6, "MOD after LFO")
  assert_equal(C.NUM_UI_PAGES, 10)
  assert_equal(S.registry.pages[C.UI_PAGES.index.MOD].name, "MOD")
  redraw()
  assert_equal(context.screen.texts[1].text, "MOD", "the title at 0,8")
  local dots = {}
  for _, rect in ipairs(context.screen.rects) do
    if rect.y + rect.h <= 9 and rect.w == 2 and rect.h == 2 then dots[#dots + 1] = rect end
  end
  table.sort(dots, function(a, b) return a.x < b.x end)
  assert_equal(#dots, 10, "ten page dots")
  assert_equal(dots[1].x, 32, "from x 32")
  assert_equal(dots[10].x, 68, "4 px apart, the last at x 68")
  assert_equal(dots[6].level, 15, "the sixth bright")
  assert_screen_layout(context, "MOD as loaded")
end)

test("the list draws each section's sources from their records, in section order", function()
  local context, S = loaded()
  -- a record's describe is what its row shows
  local record = S.lib.mod_sources.get("gesture2")
  local real_describe = record.describe
  record.describe = function() return "probe text" end
  local labels, sections, shown = {}, {}, {}
  enc(2, -200)
  for _ = 1, 80 do
    redraw()
    labels[#labels + 1] = cursor_label(context)
    for _, section in ipairs(section_labels(context)) do
      if not shown[section] then shown[section] = true; sections[#sections + 1] = section end
    end
    if cursor_label(context) == "G2" then
      assert_equal(row_text(context, list_row(context, "G2").y, ROW_LABEL_X), "G2 probe text", "G2's row from its record")
    end
    enc(2, 1)
  end
  record.describe = real_describe
  -- consecutive duplicates (the cursor at the last row) dropped
  local walk = {}
  for _, label in ipairs(labels) do if walk[#walk] ~= label then walk[#walk + 1] = label end end
  assert_equal(table.concat(walk, " "), "bank M1 M2 M3 M4 A B C D morph y on depth rate pitch pos size cutoff amp "
    .. "G1 G2 G3 G4 L1 L2 L3 L4 L5 L6 R1 R2 R3 R4 R5 R6 R7 R8 R9 R10 R11 R12 R13 R14 R15 R16 IN "
    .. "RS1 RS2 RS3 RS4 EN1 EN2 EN3 EN4 EN5 EN6 EN7 PRES SLID",
    "the rows in section order")
  assert_equal(table.concat(sections, " "), "macros morph scatter gestures lfos matrix audio sequences envelopes notes",
    "MOD_PAGE.sections, then the input level's and the expression's own sections")
  assert_equal(table.concat(S.MOD_PAGE.sections, " "), "macros morph scatter gestures lfos matrix")
  -- an LFO row is its record's describe: destination, depth, its inputs
  S.lib.matrix.set_home(2, "")
  S.lib.pages_mod.place("source:lfo2"); redraw()
  assert_equal(row_text(context, list_row(context, "L2").y, ROW_LABEL_X), "L2 " .. S.lib.lfos.describe(2))
end)

test("a section registered by a test shows after the matrix, read-only without a row", function()
  local context, S = loaded()
  S.register_mod_source({ key = "probe", name = "PRB", section = "probes", range = { 0, 1 },
    value = function() return 0.5 end, describe = function() return "42 units" end })
  enc(2, 200); redraw()
  assert_equal(cursor_label(context), "PRB", "the new section's row is the last")
  local labels = section_labels(context)
  assert_equal(labels[#labels], "probes", "its section label after the others")
  assert_equal(row_text(context, list_row(context, "PRB").y, ROW_LABEL_X), "PRB 42 units", "drawn from its record alone")
  assert_equal(hint_text(context), "", "no row: no hint")
  local before = param_snapshot()
  enc(3, 5); tap(3); key(1, 1); tap(3); key(1, 0)
  assert_equal(param_snapshot(), before, "E3, K3 and ALT+K3 do nothing")
  -- the expression's, the envelopes', the random sequences', the input's and the matrix's come before it
  enc(2, -1); redraw()
  assert_equal(cursor_label(context), "SLID")
  enc(2, -2); redraw()
  assert_equal(cursor_label(context), "EN7")
  enc(2, -7); redraw()
  assert_equal(cursor_label(context), "RS4")
  enc(2, -4); redraw()
  assert_equal(cursor_label(context), "IN")
  enc(2, -1); redraw()
  assert_equal(cursor_label(context), "R16")
  assert_screen_layout(context, "a registered section")
end)

test("the bank row and ALT+E2 change the shown bank for every surface", function()
  local context, S = loaded()
  local macros = S.lib.macros
  local device = context.arc.plug(1)
  place(S, "bank")
  assert_equal(row_text(context, list_row(context, "bank").y, ROW_LABEL_X), "bank  1  M1-M4")
  enc(3, 1); redraw()
  assert_equal(macros.bank(), 2, "E3 the bank")
  assert_equal(row_text(context, list_row(context, "bank").y, ROW_LABEL_X), "bank  2  M5-M8")
  assert_true(list_row(context, "M5") and list_row(context, "M7") and not list_row(context, "M1"), "the rows follow")
  enc(3, 10); assert_equal(macros.bank(), 4, "E3 stops at bank 4")
  tap(3); assert_equal(macros.bank(), 1, "K3 the next bank, 4 wrapping to 1")
  tap(3); assert_equal(macros.bank(), 2)
  -- ALT+E2 on a macro row: the same row of the next bank
  place(S, "source:macro6")
  key(1, 1); enc(2, 1); key(1, 0); redraw()
  assert_equal(macros.bank(), 3, "ALT+E2 the next bank")
  assert_equal(cursor_label(context), "M10", "the same row of it")
  key(1, 1); enc(2, 1); enc(2, 1); key(1, 0); redraw()
  assert_equal(macros.bank(), 1, "bank 4 wraps to 1")
  assert_equal(cursor_label(context), "M2")
  key(1, 1); enc(2, -1); key(1, 0)
  assert_equal(macros.bank(), 4, "and back from 1 to 4")
  -- every surface: the arc's rings and another surface's change
  context.arc.turn(1, 1, 100)
  assert_true(params:get("macro_13") > 0, "arc ring 1 is bank 4's first macro")
  assert_equal(params:get("macro_1"), 0)
  macros.set_bank(3); redraw()
  assert_equal(cursor_label(context), "M10", "a bank set elsewhere moves the rows")
  assert_true(device ~= nil)
end)

test("K3 on a macro row opens its targets; E3 edits the cursor's column; K2 goes back", function()
  local context, S = loaded()
  local macros = S.lib.macros
  local ids = macros.target_ids()
  place(S, "source:macro1")
  assert_equal(hint_text(context), "K3:targets E3:value")
  tap(3); redraw()
  assert_equal(S.mod_page.view, "targets")
  assert_equal(row_text(context, 16, 0), "M1 targets  0%", "the title and the macro's value")
  assert_equal(row_text(context, 24, 0), "1 -", "an empty row")
  assert_equal(hint_text(context), "K2:back K3:col E3:target")
  -- the target column steps through target_ids()
  enc(3, 1)
  assert_equal(S.macros[1].targets[1].id, ids[1], "E3 +1: the first target")
  enc(3, 2)
  assert_equal(S.macros[1].targets[1].id, ids[3], "then the third")
  enc(3, -3)
  assert_equal(S.macros[1].targets[1].id, "", "back to none")
  macros.set_target(1, 1, "v3_grain_pitch", 0, 1); redraw()
  assert_equal(row_text(context, 24, 0), "1 v3 pitch  0>100%")
  -- min and max in 1 %, ALT+E3 in 0.1 %
  tap(3); redraw()
  assert_equal(hint_text(context), "K2:back K3:col E3:min")
  enc(3, 20)
  assert_near(S.macros[1].targets[1].min, 0.2, 1e-9, "min 1 % a detent")
  key(1, 1); enc(3, 5); key(1, 0)
  assert_near(S.macros[1].targets[1].min, 0.205, 1e-9, "ALT+E3 0.1 % a detent")
  redraw()
  assert_equal(row_text(context, 24, 0), "1 v3 pitch  20.5>100%", "a tenth shows")
  key(1, 1); enc(3, -5); key(1, 0)
  tap(3); redraw()
  assert_equal(hint_text(context), "K2:back K3:col E3:max")
  enc(3, -10)
  assert_near(S.macros[1].targets[1].max, 0.9, 1e-9, "max")
  redraw()
  assert_equal(row_text(context, 24, 0), "1 v3 pitch  20>90%")
  assert_equal(S.macros[1].targets[1].id, "v3_grain_pitch", "min and max keep the target")
  -- the cursor's part is bright: the max column
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == 24 and entry.text == "90%" then assert_equal(entry.level, 15, "the max at 15") end
    if entry.y == 24 and entry.text == "20" then assert_true(entry.level < 15, "the min dimmer") end
  end
  tap(3); redraw()
  assert_equal(hint_text(context), "K2:back K3:col E3:target", "K3 wraps to the target column")
  -- inverted: min above max
  macros.set_target(1, 1, "v3_grain_pitch", 0.9, 0.2); redraw()
  assert_equal(row_text(context, 24, 0), "1 v3 pitch  90>20%")
  -- row 8 scrolls into view
  enc(2, 7); redraw()
  assert_equal(row_text(context, 52, 0), "8 -", "row 8 at the bottom")
  assert_screen_layout(context, "the target view at row 8")
  tap(2); redraw()
  assert_equal(S.mod_page.view, "list", "K2 goes back")
  assert_equal(cursor_label(context), "M1", "to the macro's row")
end)

-- Ruling 80 (#595): no surface on MOD touches a target, so learn waits
-- across page changes, the header saying so on every page
test("ALT+K3 in the target view learns the next setting touched, on any page", function()
  local context, S = loaded()
  local macros = S.lib.macros
  place(S, "source:macro2")
  tap(3); enc(2, 1)  -- row 2
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K3:learn E3:group", "an empty row: nothing for ALT+K2 to do")
  tap(3); key(1, 0)
  local m, k = macros.learning()
  assert_equal(m, 2); assert_equal(k, 2, "learn armed for M2 row 2")
  show_page("VOICE")
  assert_equal(macros.learning(), 2, "a page change keeps learn armed")
  assert_equal(header_notice(context), "learn M2 row 2", "and VOICE's header says it waits")
  assert_screen_layout(context, "VOICE while learn waits")
  voice_e3(S, 3, "v3_grain_pitch", 1)
  assert_equal(S.macros[2].targets[2].id, "v3_grain_pitch", "VOICE's E3 learned the param it turned")
  assert_equal(S.macros[2].targets[2].min, 0); assert_equal(S.macros[2].targets[2].max, 1)
  assert_equal(macros.learning(), nil, "learn is done")
  assert_equal(header_notice(context), "M2 > v3 pitch", "the learned flash in the notice's place")
  context.clock.run_for(1.51)
  assert_equal(header_notice(context), nil, "then the dots: the notice is gone")
  -- K2 in the view still cancels it, on MOD after another page
  show_page("MOD")
  assert_equal(S.mod_page.view, "targets", "MOD still shows M2's targets")
  key(1, 1); tap(3); key(1, 0)
  assert_true(macros.learning() ~= nil, "armed again")
  show_page("LFO"); show_page("MOD")
  tap(2)
  assert_equal(macros.learning(), nil, "K2 cancels")
  assert_equal(S.mod_page.view, "list")
  assert_equal(header_notice(context), nil, "and the notice goes with it")
  -- and so does its timeout, on any page
  tap(3); key(1, 1); tap(3); key(1, 0)
  show_page("FX")
  context.clock.run_for(9.9)
  assert_equal(header_notice(context), "learn M2 row 1", "still waiting at 9.9 s")
  context.clock.run_for(0.2)
  assert_equal(macros.learning(), nil, "10 s without a touch cancel it")
  assert_equal(header_notice(context), nil, "and the notice")
end)

-- A touch learn refuses leaves it waiting, and its notice comes back once
-- the refusal's flash ends
test("learn waits on through a touch it refuses: a macro, or an LFO param for a routing", function()
  local context, S = loaded()
  context.arc.plug(1)
  local macros, matrix = S.lib.macros, S.lib.matrix
  place(S, "source:macro1"); tap(3)
  key(1, 1); tap(3); key(1, 0)
  assert_equal(macros.learning(), 1, "M1 row 1 waits")
  local macro = params:get("macro_1")
  context.arc.turn(1, 3, 100)                  -- the target view's ring 3: the macro
  assert_true(params:get("macro_1") > macro, "ring 3 moved macro 1")
  assert_equal(S.lib.ui_flash.text("header"), "not a target", "a macro is refused")
  assert_equal(macros.learning(), 1, "learn waits on")
  assert_equal(macros.targets(1)[1].id, "", "the row is still empty")
  context.clock.run_for(1.51)
  assert_equal(header_notice(context), "learn M1 row 1", "the notice is back after the refusal")
  tap(2)
  place(S, "routing:1"); tap(3); enc(2, 1)      -- R1's dest row
  key(1, 1); tap(3); key(1, 0)
  assert_equal(matrix.learning(), 1, "R1's destination waits")
  show_page("LFO")
  enc(2, -20); enc(2, 4)                       -- the strip's depth
  local depth = params:get("strata_lfo1_depth")
  enc(3, 1)
  assert_equal(params:get("strata_lfo1_depth"), depth + 1, "LFO's E3 moved LFO 1's depth")
  assert_equal(S.lib.ui_flash.text("header"), "not a destination", "an LFO param is refused")
  assert_equal(matrix.learning(), 1, "learn waits on")
  assert_equal(matrix.routing(1).dest, "", "no destination yet")
  context.clock.run_for(1.51)
  assert_equal(header_notice(context), "learn R1 dest", "the notice is back")
  assert_screen_layout(context, "LFO while learn waits")
end)

test("K3 on a gesture row presses its recorder; ALT+K3 toggles overdub; ALT+K2 held clears it", function()
  local context, S = loaded()
  local gestures = S.lib.gestures
  place(S, "source:gesture1")
  assert_equal(row_text(context, list_row(context, "G1").y, ROW_LABEL_X), "G1 empty")
  tap(3)
  assert_equal(gestures.state(1), "recording", "K3 records")
  context.clock.run_for(0.2)
  delta_with_detent("reverb_mix", 1)
  context.clock.run_for(1)
  redraw()
  assert_equal(row_text(context, list_row(context, "G1").y, ROW_LABEL_X), "G1 rec 1.0 s")
  tap(3)
  assert_equal(gestures.state(1), "playing", "K3 plays")
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:clear K3:dub")
  tap(3)
  assert_true(S.gestures[1].overdubbing, "ALT+K3 overdubs")
  tap(3)
  assert_true(not S.gestures[1].overdubbing, "and stops")
  key(2, 1)
  context.clock.run_for(S.constants.ALT_HOLD_SECONDS)
  redraw()
  assert_equal(hint_text(context), "K2:clear K3:dub", "held: clear")
  key(2, 0); key(1, 0)
  assert_equal(gestures.state(1), "empty", "ALT+K2 held clears it")
  -- E3 is its quantize
  local quantize = params:get("gesture_1_quantize")
  enc(3, 1)
  assert_equal(params:get("gesture_1_quantize"), quantize + 1, "E3 the quantize")
end)

-- #879: while a recorder overdubs, its row ends "dub" and ALT's hint names
-- the key that ends it
test("the ALT hint reads K3:dub off while the recorder overdubs (#879)", function()
  local context, S = loaded()
  local gestures = S.lib.gestures
  place(S, "source:gesture1")
  tap(3); context.clock.run_for(0.2); delta_with_detent("reverb_mix", 1); context.clock.run_for(1); tap(3)
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:clear K3:dub", "playing: ALT+K3 starts an overdub")
  tap(3); redraw()
  assert_true(S.gestures[1].overdubbing, "ALT+K3 overdubs")
  assert_equal(hint_text(context), "K2:clear K3:dub off", "overdubbing: ALT+K3 ends it")
  assert_equal(row_text(context, list_row(context, "G1").y, ROW_LABEL_X), "G1 play 1.0 s dub")
  key(2, 1)
  context.clock.run_for(S.constants.ALT_HOLD_SECONDS)
  redraw()
  assert_equal(hint_text(context), "K2:clear K3:dub off", "K2 held: clear, and K3 still ends the overdub")
  assert_screen_layout(context, "ALT+K2 held on an overdubbing recorder")
  key(2, 0)
  assert_equal(gestures.state(1), "empty", "the hold cleared it")
  key(1, 0)
  tap(3); delta_with_detent("reverb_mix", 1); context.clock.run_for(1); tap(3)
  key(1, 1); tap(3); tap(3); redraw()
  assert_true(not S.gestures[1].overdubbing, "ALT+K3 again")
  assert_equal(hint_text(context), "K2:clear K3:dub", "the overdub ended: K3:dub again")
  key(1, 0); redraw()
  assert_equal(row_text(context, list_row(context, "G1").y, ROW_LABEL_X), "G1 play 1.0 s", "and no dub")
end)

test("K3 on an LFO row goes to the LFO page with that LFO selected", function()
  local context, S = loaded()
  place(S, "source:lfo4")
  assert_equal(hint_text(context), "K3:lfo E3:depth")
  local depth = params:get("strata_lfo4_depth")
  enc(3, 3)
  assert_equal(params:get("strata_lfo4_depth"), depth + 3, "E3 the depth")
  tap(3)
  assert_equal(S.ui_page, S.constants.UI_PAGES.index.LFO, "the LFO page")
  assert_equal(S.selected_lfo, 4, "with LFO 4 selected")
  assert_true(context ~= nil)
end)

test("a matrix row shows source, destination and depth; K3 opens the routing view", function()
  local context, S = loaded()
  local matrix = S.lib.matrix
  matrix.set_routing(1, "macro2", "reverb_mix"); params:set("matrix_1_depth", -100); params:set("matrix_1", 0)  -- off
  matrix.set_routing(3, "lfo2", "v3_grain_pitch"); params:set("matrix_3_depth", 40)
  matrix.set_routing(4, "lfo1", "")                        -- incomplete
  place(S, "routing:2")                                    -- R1-R5 in view
  local r3 = list_row(context, "R3")
  assert_equal(row_text(context, r3.y, ROW_LABEL_X), "R3 L2>v3 pitch~  +40%")
  assert_equal(r3.level, 8, "a routing that plays, not under the cursor")
  assert_equal(row_text(context, list_row(context, "R5").y, ROW_LABEL_X), "R5 -", "an empty routing")
  local r4 = list_row(context, "R4")
  assert_equal(row_text(context, r4.y, ROW_LABEL_X), "R4 L1>-  0%")
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == r4.y and entry.x >= ROW_LABEL_X then assert_equal(entry.level, 4, "an incomplete routing at 4") end
  end
  local r1 = list_row(context, "R1")
  assert_equal(row_text(context, r1.y, ROW_LABEL_X), "R1 M2>rev mix  -100%")
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == r1.y and entry.x >= ROW_LABEL_X then assert_equal(entry.level, 4, "an off routing at 4") end
  end
  assert_screen_layout(context, "matrix rows")
  -- an unknown part is drawn as stored, cut to its column
  matrix.set_routing(7, "later_source", "v9_wobble")
  place(S, "routing:7")
  assert_true(row_text(context, list_row(context, "R7").y, ROW_LABEL_X):find("^R7 later_s"), "the stored text")
  assert_screen_layout(context, "an unknown routing")
  place(S, "routing:3")
  assert_equal(hint_text(context), "K3:edit E3:depth")
  enc(3, 2)
  assert_equal(params:get("matrix_3_depth"), 42, "E3 the depth")
  tap(3); redraw()
  assert_equal(S.mod_page.view, "routing")
  assert_equal(row_text(context, 16, 0), "R3 routing  on")
  assert_equal(row_text(context, 24, 0), "source  L2")
  assert_equal(row_text(context, 31, 0), "dest  v3 pitch~")
  assert_equal(row_text(context, 38, 0), "depth  +42%")
  assert_equal(row_text(context, 45, 0), "on  on")
end)

test("the routing view edits source, destination, depth and on, and learns a destination", function()
  local context, S = loaded()
  context.arc.plug(1)
  local matrix = S.lib.matrix
  local sources = S.lib.mod_sources.list()
  local dests = matrix.destination_ids()
  place(S, "routing:1"); tap(3); redraw()
  assert_equal(row_text(context, 24, 0), "source  -")
  assert_equal(hint_text(context), "K2:back K3:off E3:source")
  enc(3, 1)
  assert_equal(matrix.routing(1).source, sources[1].key, "E3: the first source")
  key(1, 1); enc(3, 1); key(1, 0)
  local first_other
  for _, record in ipairs(sources) do
    if record.section ~= sources[1].section then first_other = first_other or record end
  end
  assert_equal(matrix.routing(1).source, first_other.key, "ALT+E3 jumps a section")
  enc(2, 1); redraw()
  assert_equal(hint_text(context), "K2:back K3:off E3:dest")
  enc(3, 1)
  assert_equal(matrix.routing(1).dest, dests[1], "E3: the first destination")
  assert_equal(params:get("matrix_1_depth"), 25, "a completed routing at depth 0 gets 25 %")
  key(1, 1); enc(3, 1); key(1, 0)
  assert_equal(matrix.routing(1).dest, "v1_main", "ALT+E3 jumps a group: the globals, then v1")
  enc(2, 1); enc(3, 5)
  assert_equal(params:get("matrix_1_depth"), 30, "E3 the depth")
  enc(2, 1); enc(3, -1)
  assert_equal(params:get("matrix_1"), 0, "E3 off")
  redraw()
  assert_equal(row_text(context, 16, 0), "R1 routing  off")
  assert_equal(hint_text(context), "K2:back K3:on E3:on")
  tap(3)
  assert_equal(params:get("matrix_1"), 1, "K3 on")
  -- learn on the dest row
  enc(2, -2)
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:rand K3:learn E3:group")
  tap(3); key(1, 0)
  assert_equal(matrix.learning(), 1, "learn armed")
  -- no surface on MOD touches a destination: learn waits across the page
  -- change (ruling 80), and an arc ring on FX learns
  show_page("FX")
  assert_equal(matrix.learning(), 1, "a page change keeps learn armed")
  assert_equal(header_notice(context), "learn R1 dest", "FX's header says learn waits")
  context.arc.turn(1, 4, 10)                   -- FX's ring 4: the delay mix
  assert_equal(matrix.routing(1).dest, "delay_mix", "the ring's param")
  assert_equal(S.lib.ui_flash.text("header"), "R1 > dly mix")
  assert_equal(matrix.learning(), nil, "learn is done")
  show_page("MOD")
  assert_equal(S.mod_page.view, "routing", "MOD still shows R1")
  -- K2 cancels and goes back
  key(1, 1); tap(3); key(1, 0)
  assert_equal(matrix.learning(), 1)
  tap(2)
  assert_equal(matrix.learning(), nil, "K2 cancels")
  assert_equal(S.mod_page.view, "list")
  -- ALT+K2 held clears the routing
  tap(3)
  alt_k2_held(context); key(2, 0); key(1, 0)
  local routing = matrix.routing(1)
  assert_equal(routing.source .. "|" .. routing.dest .. "|" .. routing.depth, "||0", "cleared")
end)

-- Ruling 77: the routing view's sources are every registered source, the
-- macros of every bank among them, whatever bank the list shows
test("the routing view offers every source, whatever bank is shown", function()
  local context, S = loaded()
  local matrix = S.lib.matrix
  assert_equal(S.lib.macros.bank(), 1, "bank 1 shown")
  place(S, "routing:1"); tap(3)
  -- none, L1-L6, then M1-M16: M9 is 15 steps from none, M16 seven more
  enc(3, 15)
  assert_equal(matrix.routing(1).source, "macro9", "E3 reaches M9")
  redraw()
  assert_equal(row_text(context, 24, 0), "source  M9")
  enc(3, 7)
  assert_equal(matrix.routing(1).source, "macro16", "and M16")
  -- a routing whose source is M9 steps to its neighbors
  matrix.set_routing(2, "macro9", "reverb_mix")
  tap(2); place(S, "routing:2"); tap(3)
  enc(3, -1)
  assert_equal(matrix.routing(2).source, "macro8", "M9 steps down to M8")
  enc(3, 2)
  assert_equal(matrix.routing(2).source, "macro10", "and up to M10")
  -- arc ring 2 draws M9 at its own place: 15 of 56 steps (none, 6 LFOs,
  -- 16 macros, 4 recorders, the input, 4 random sequences, 7 envelopes, 16
  -- expression sources, crow's 2 inputs), a position ring's: LED 1 the
  -- first step, the other 63 LEDs the range
  local device = context.arc.plug(1)
  matrix.set_routing(2, "macro9", "reverb_mix"); arc_redraw()
  assert_near(device.segments[2].to, (1 + 15 / 56 * 63) / 64 * math.pi * 2, 1e-9, "ring 2 at M9's place")
  -- an unknown key shows as stored and steps away from none, as before
  matrix.set_routing(2, "later_source", "reverb_mix"); redraw()
  assert_equal(row_text(context, 24, 0), "source  later_source")
  enc(3, 1)
  assert_equal(matrix.routing(2).source, "lfo1", "from none to the first source")
  -- the list still shows the shown bank's macros only
  tap(2); place(S, "bank")
  assert_true(list_row(context, "M1") and not list_row(context, "M9"), "the list keeps bank 1")
end)

-- The rows are built once and kept until what they are built from changes
-- (a source registered, a source's visibility: the shown bank)
test("MOD builds its rows once and keeps them until a source or the shown bank changes", function()
  local context, S = loaded()
  local real_list = S.lib.mod_sources.list
  local calls = 0
  S.lib.mod_sources.list = function(...) calls = calls + 1; return real_list(...) end
  local record = S.registry.pages[S.constants.UI_PAGES.index.MOD]
  local function frame()
    calls = 0
    record.animates(); redraw()
    return calls
  end
  local sections = 7  -- macros morph scatter gestures lfos matrix audio: one list call each
  local first = frame()
  assert_true(first <= sections, "one build at most in a frame: " .. first .. " list calls")
  assert_equal(frame(), 0, "nothing changed: no build")
  S.lib.macros.set_bank(2)
  assert_true(frame() > 0, "a bank change rebuilds")
  assert_true(list_row(context, "M5") ~= nil, "and shows the new bank")
  assert_equal(frame(), 0)
  S.register_mod_source({ key = "probe", name = "PRB", section = "probes", range = { 0, 1 },
    value = function() return 0 end })
  assert_true(frame() > 0, "a registration rebuilds")
  S.lib.mod_sources.list = real_list
end)

test("ALT+K2 randomizes scatter's depth and rate, and the complete routings' depths, with an undo", function()
  local context, S = loaded()
  math.randomseed(7)
  place(S, "scatter")
  alt_k2_quick()
  local depth, rate = params:get("scatter_depth"), params:get("scatter_rate")
  assert_true(depth >= 0 and depth <= 30 and depth % 1 == 0, "a whole depth in 0..30: " .. depth)
  assert_true(rate >= 0.02 - 1e-9 and rate <= 0.5 + 1e-9, "a rate in 0.02..0.5: " .. rate)
  assert_true(depth ~= 10 or math.abs(rate - 0.1) > 1e-6, "something changed")
  alt_k2_quick()
  assert_equal(params:get("scatter_depth"), 10, "a second quick press undoes the depth")
  assert_near(params:get("scatter_rate"), 0.1, 1e-9, "and the rate")
  -- the matrix: every complete routing's depth, the others kept
  local matrix = S.lib.matrix
  matrix.set_routing(1, "lfo1", "reverb_mix"); params:set("matrix_1_depth", 10)
  matrix.set_routing(2, "lfo2", "v1_grain_size"); params:set("matrix_2", 0); params:set("matrix_2_depth", 80)
  matrix.set_routing(3, "lfo3", ""); params:set("matrix_3_depth", 33)
  place(S, "routing:5")
  alt_k2_quick()
  for _, k in ipairs({ 1, 2 }) do
    local value = params:get("matrix_" .. k .. "_depth")
    assert_true(value >= -50 and value <= 50 and value % 1 == 0, "R" .. k .. " a whole depth in -50..50: " .. value)
  end
  assert_equal(params:get("matrix_3_depth"), 33, "an incomplete routing keeps its depth")
  assert_equal(params:get("matrix_5_depth"), 0, "an empty one too")
  alt_k2_quick()
  assert_equal(params:get("matrix_1_depth"), 10, "undone")
  assert_equal(params:get("matrix_2_depth"), 80, "undo restores the disabled routing too")
  -- a quick press on a macro, morph, gesture or LFO row changes nothing
  for _, id in ipairs({ "bank", "source:macro1", "morph", "morph_a", "source:gesture1", "source:lfo1" }) do
    place(S, id)
    local before = param_snapshot()
    alt_k2_quick()
    assert_equal(param_snapshot(), before, id .. ": nothing randomized")
  end
  assert_true(context ~= nil)
end)

test("every param a MOD randomize draws ends the undo when edited by hand", function()
  local context, S = loaded()
  local matrix = S.lib.matrix
  matrix.set_routing(1, "lfo1", "reverb_mix"); params:set("matrix_1_depth", 10)
  local cases = {
    { row = "scatter_depth", ids = { "scatter_depth", "scatter_rate" } },
    { row = "routing:1", ids = { "matrix_1_depth" } },
  }
  for _, case in ipairs(cases) do
    for _, id in ipairs(case.ids) do
      place(S, case.row)
      alt_k2_quick()
      assert_true(S.undo ~= nil, case.row .. ": an undo is held")
      enc_param_delta(3, id, 1)
      assert_equal(S.undo, nil, "an edit of " .. id .. " ends it")
    end
  end
  assert_true(context ~= nil)
end)

-- 3a (design §5.5): the morph section's rows A, B, C, D (the corners'
-- scenes, by label), morph and y (the two axes, in percent); E3 steps a
-- corner's scene and moves an axis, as on A, B and morph
test("the morph section shows C, D and y", function()
  local context, S = loaded()
  capture_scene(1); capture_scene(2)  -- A and B hold scenes: the morph is ready (#896)
  S.lib.scenes.set_name(3, "dusk")
  params:set("morph_d", 12); params:set("morph_y", 0.35)
  place(S, "morph_c")
  assert_equal(row_text(context, list_row(context, "C").y, ROW_LABEL_X), "C  S3 dusk", "C shows its slot's label")
  assert_equal(row_text(context, list_row(context, "D").y, ROW_LABEL_X), "D  S12", "D an unnamed slot")
  place(S, "morph_y")
  assert_equal(row_text(context, list_row(context, "y").y, ROW_LABEL_X), "y  35%", "y in percent")
  assert_equal(cursor_label(context), "y", "the cursor on y")
  enc(3, 5)
  assert_near(params:get("morph_y"), 0.4, 1e-9, "E3 moves y")
  -- the order: A, B, C, D, then the axes morph and y
  place(S, "morph")
  local morph_row, y_row, d_row = list_row(context, "morph"), list_row(context, "y"), list_row(context, "D")
  assert_true(morph_row and y_row and d_row, "D, morph and y in view")
  assert_equal(y_row.y - morph_row.y, 8, "y follows morph")
  assert_equal(morph_row.y - d_row.y, 8, "morph follows D")
  place(S, "morph_c")
  assert_equal(list_row(context, "D").y - list_row(context, "C").y, 8, "D follows C")
  assert_equal(list_row(context, "C").y - list_row(context, "B").y, 8, "C follows B")
  place(S, "morph_c")
  enc(3, 2)
  assert_equal(params:get("morph_c"), 5, "E3 steps C's scene")
  place(S, "morph_d")
  enc(3, -1)
  assert_equal(params:get("morph_d"), 11, "and D's")
  local function hints_on(id, alt)
    place(S, id)
    if alt then key(1, 1); redraw() end
    local text = hint_text(context)
    if alt then key(1, 0) end
    return text
  end
  assert_equal(hints_on("morph_c"), "E3:scene")
  assert_equal(hints_on("morph_d"), "E3:scene")
  assert_equal(hints_on("morph_y"), "E3:morph")
  assert_equal(hints_on("morph_c", true), "", "C: no ALT key acts")
  assert_equal(hints_on("morph_y", true), "E3:fine", "y: no K2 part, fine as morph")
  assert_screen_layout(context, "the morph section")
end)

-- 3.7's settings view (design §0.4, plan ruling 14): a source's fields, a
-- field list a source opens with K3. probe_settings registers a source
-- "probe" (PRB) whose fields alpha and beta log each call
local function probe_settings(S, log, extra)
  local values = { alpha = 1, beta = 2 }
  local fields = {
    { label = "alpha", value = function() return values.alpha .. " ms" end,
      enc = function(d) log[#log + 1] = "alpha enc " .. d; values.alpha = values.alpha + d end },
    { label = "beta", value = function() return "b" .. values.beta end,
      enc = function(d) log[#log + 1] = "beta enc " .. d end,
      fine_enc = function(d) log[#log + 1] = "beta fine " .. d end,
      press = function() log[#log + 1] = "beta press" end },
  }
  local record = { key = "probe", name = "PRB", section = "probes", range = { 0, 1 },
    value = function() return 0 end, fields = fields }
  for field, value in pairs(extra or {}) do record[field] = value end
  S.register_mod_source(record)
end

test("K3 on a source with fields opens its settings, and K2 goes back to its row", function()
  local context, S = loaded()
  local log = {}
  probe_settings(S, log)
  place(S, "source:probe")
  tap(3); redraw()
  assert_equal(S.mod_page.view, "settings", "the settings view")
  assert_equal(S.mod_page.settings, "probe", "of the probe")
  assert_equal(S.mod_page.settings_row, 1, "on its first row")
  assert_equal(S.lib.pages_mod.view(), "settings")
  assert_equal(row_text(context, 16, 0), "PRB", "the source's name as the title")
  assert_equal(row_text(context, 24, 0), "alpha  1 ms", "the first row: its label and value")
  assert_equal(row_text(context, 31, 0), "beta  b2", "the second, 7 px below")
  assert_true(screen_shows(context, "alpha") and screen_shows(context, "beta"), "both labels")
  assert_equal(hint_text(context), "K2:back E2:row E3:edit", "no press on alpha")
  enc(3, 2); redraw()
  assert_equal(table.concat(log, "; "), "alpha enc 2", "E3 the row's enc")
  assert_equal(row_text(context, 24, 0), "alpha  3 ms", "its value read again at the draw")
  key(1, 1); enc(3, -1); key(1, 0)
  assert_equal(log[#log], "alpha enc -1", "ALT+E3 with no fine_enc: its enc")
  tap(3)
  assert_equal(#log, 2, "K3 on a row without press does nothing")
  for index = #log, 1, -1 do log[index] = nil end
  enc(2, 1); redraw()
  assert_equal(S.mod_page.settings_row, 2, "E2 the row")
  enc(3, 1)
  assert_equal(table.concat(log, "; "), "beta enc 1", "E3 the second row's enc")
  key(1, 1); enc(3, 1); key(1, 0)
  assert_equal(log[#log], "beta fine 1", "ALT+E3 its fine_enc")
  redraw()
  assert_equal(hint_text(context), "K2:back K3:beta E3:edit", "a row with a press names it (E2:row gives way)")
  tap(3)
  assert_equal(log[#log], "beta press", "K3 its press")
  enc(2, 5)
  assert_equal(S.mod_page.settings_row, 2, "E2 stops at the last row")
  redraw()
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == 31 and entry.text == "beta" then assert_equal(entry.level, 15, "the cursor's row bright") end
    if entry.y == 24 and entry.text == "alpha" then assert_true(entry.level < 15, "the others dim") end
  end
  key(1, 1); redraw()
  assert_equal(hint_text(context), "E3:fine", "with ALT: fine where the row has fine_enc")
  key(1, 0)
  -- ALT+K2 and ALT+K3 change nothing in the view
  local before, calls = param_snapshot(), #log
  key(1, 1); tap(3); key(1, 0)
  alt_k2_quick()
  assert_equal(param_snapshot(), before, "ALT+K3 and ALT+K2 do nothing")
  assert_equal(#log, calls, "and call no field")
  assert_equal(S.mod_page.view, "settings", "the view stays")
  assert_screen_layout(context, "the settings view")
  tap(2); redraw()
  assert_equal(S.mod_page.view, "list", "K2 goes back")
  assert_equal(cursor_label(context), "PRB", "to the source's row")
  -- open_settings from code
  S.lib.ui_keys.set_ui_page(S.constants.UI_PAGES.index.MAIN)
  assert_true(S.lib.pages_mod.open_settings("probe"), "open_settings opens it")
  assert_equal(S.mod_page.view, "settings"); assert_equal(S.mod_page.settings_row, 1)
  assert_true(not S.lib.pages_mod.open_settings("lfo1"), "a source without fields has none")
  assert_true(not S.lib.pages_mod.open_settings("no such source"), "nor an unknown key")
  assert_equal(S.mod_page.settings, "probe", "the view stays as it was")
end)

-- Review 0b, Important 2: hints match the keys, so a row whose K3 opens
-- the settings names it, with or without a row of its own
-- Review 0b fix 1, Minor 1: the K3:edit prefix never pushes a source's own
-- hint off the 128 px row: the page drops its last parts until it fits,
-- and every source registered today fits with and without the prefix
test("a source's list hint fits the hint row beside K3:edit", function()
  local context, S = loaded()
  local record = S.registry.pages[S.constants.UI_PAGES.index.MOD]
  -- every source the script registers: its own hint fits with the prefix too
  for _, source in ipairs(S.registry.mod_sources) do
    if source.row and source.row.hints then
      local own = source.row.hints(false) or ""
      assert_true(h.text_width(own) <= 128, source.key .. "'s hint fits: " .. own)
      assert_true(h.text_width("K3:edit " .. own) <= 128, source.key .. "'s hint fits beside K3:edit: " .. own)
    end
  end
  local long = "E3:depth K2:something E2:another ALT:more parts here"
  S.register_mod_source({ key = "wordy", name = "WRD", section = "probes", range = { 0, 1 },
    value = function() return 0 end, fields = { { label = "a", value = function() return "1" end } },
    row = { enc = function() end, hints = function() return long end } })
  place(S, "source:wordy")
  local hint = record.hints(false)
  assert_true(h.text_width(hint) <= 128, "the hint fits 128 px: " .. hint .. " (" .. h.text_width(hint) .. " px)")
  assert_equal(hint:sub(1, 8), "K3:edit ", "K3:edit comes first")
  assert_true(long:find(hint:sub(9), 1, true) == 1 and hint:sub(-1) ~= " ", "whole parts from the start: " .. hint)
  assert_equal(hint, "K3:edit E3:depth K2:something", "the last parts dropped")
  -- #1377: K3:edit's trailing space counts, so a first part that fits only
  -- without it is cut and the row's ink ends on the screen
  for length = 1, 20 do
    long = "E3:" .. string.rep("m", length) .. " K2:x"
    hint = record.hints(false)
    assert_true(screen.text_extents(hint) < 128, "'" .. hint .. "' ends before the screen's edge (" .. screen.text_extents(hint) .. " px)")
    -- #1879: the row draws it as the page gave it, cut by nothing
    redraw()
    assert_equal(hint_text(context), hint, "the hint row draws it whole")
  end
end)

-- Review 0b fix 1, Minor 3: a fields function that returns no row opens
-- nothing, and its row names no K3
test("a source whose fields function returns no row has no settings", function()
  local context, S = loaded()
  local rows = {}
  S.register_mod_source({ key = "empty", name = "EMP", section = "probes", range = { 0, 1 },
    value = function() return 0 end, fields = function() return rows end })
  assert_true(not S.lib.pages_mod.open_settings("empty"), "open_settings: false")
  assert_equal(S.mod_page.view, "list", "the view stays the list")
  place(S, "source:empty")
  assert_equal(hint_text(context), "", "no K3 part")
  tap(3)
  assert_equal(S.mod_page.view, "list", "K3 opens nothing")
  rows[1] = { label = "a", value = function() return "1" end }
  redraw()
  assert_equal(hint_text(context), "K3:edit", "a row returned: K3 opens it")
  tap(3)
  assert_equal(S.mod_page.view, "settings")
end)

test("a source's row names K3 when K3 opens its settings", function()
  local context, S = loaded()
  probe_settings(S, {})
  place(S, "source:probe")
  assert_equal(hint_text(context), "K3:edit", "no row: K3 opens the settings")
  S.register_mod_source({ key = "probe2", name = "PR2", section = "probes", range = { 0, 1 },
    value = function() return 0 end, fields = { { label = "a", value = function() return "1" end } },
    row = { enc = function() end, hints = function() return "E3:depth" end } })
  place(S, "source:probe2")
  assert_equal(hint_text(context), "K3:edit E3:depth", "before the row's own hint")
  S.register_mod_source({ key = "probe3", name = "PR3", section = "probes", range = { 0, 1 },
    value = function() return 0 end, fields = { { label = "a", value = function() return "1" end } },
    row = { press = function() end, hints = function() return "K3:go" end } })
  place(S, "source:probe3")
  assert_equal(hint_text(context), "K3:go", "a row's own press keeps its hint")
  place(S, "source:lfo1")
  assert_equal(hint_text(context), "K3:lfo E3:depth", "a source without fields is unchanged")
end)

test("a source with a press of its own keeps it", function()
  local context, S = loaded()
  local log = {}
  probe_settings(S, log, { row = { press = function() log[#log + 1] = "row press" end } })
  place(S, "source:probe")
  tap(3)
  assert_equal(S.mod_page.view, "list", "the row's press, not the settings")
  assert_equal(table.concat(log, "; "), "row press")
  -- an LFO row still goes to the LFO page
  show_page("MOD")
  place(S, "source:lfo2")
  tap(3)
  assert_equal(S.ui_page, S.constants.UI_PAGES.index.LFO, "the LFO page")
  assert_true(context ~= nil)
end)

test("the settings view lays out with each row selected", function()
  local context, S = loaded()
  local record = S.registry.pages[S.constants.UI_PAGES.index.MOD]
  local names = {}
  for _, state in ipairs(record.layout_states) do
    if state.name:find("settings", 1, true) then names[#names + 1] = state.name end
  end
  assert_true(#names >= 6, "a layout state per row of a six-row source: " .. table.concat(names, "; "))
  -- six rows at their widest: an 8-letter label, a long value, each with a press
  local fields = {}
  for k = 1, 6 do
    fields[k] = { label = string.rep("W", 8), value = function() return string.rep("W", 30) end,
      enc = function() end, press = function() end }
  end
  S.register_mod_source({ key = "wide", name = "WWWW", section = "probes", range = { 0, 1 },
    value = function() return 0 end, fields = fields })
  for row = 1, #fields do
    assert_true(S.lib.pages_mod.open_settings("wide"))
    enc(2, row - 1)
    redraw()
    assert_equal(S.mod_page.settings_row, row)
    assert_screen_layout(context, "the settings view, row " .. row)
    assert_equal(hint_text(context), "K2:back K3:WWWWWWWW E3:edit", "the widest hint fits, row " .. row)
  end
  -- fields given by a function are read at each draw
  local count = 1
  S.register_mod_source({ key = "grows", name = "GRW", section = "probes", range = { 0, 1 },
    value = function() return 0 end, fields = function()
      local list = {}
      for k = 1, count do list[k] = { label = "f" .. k, value = function() return tostring(k) end } end
      return list
    end })
  assert_true(S.lib.pages_mod.open_settings("grows")); redraw()
  assert_true(screen_shows(context, "f1") and not screen_shows(context, "f2"), "one row")
  count = 2; context.screen.clear(); redraw()
  assert_true(screen_shows(context, "f2"), "a row added shows at the next draw")
  -- review 0b, Minor 2: a function's list is not checked at registration,
  -- so a long label is cut to 8 characters in the row and the hint
  S.register_mod_source({ key = "long", name = "LONG", section = "probes", range = { 0, 1 },
    value = function() return 0 end, fields = function()
      return { { label = string.rep("W", 30), value = function() return string.rep("W", 30) end,
        enc = function() end, press = function() end } }
    end })
  assert_true(S.lib.pages_mod.open_settings("long")); redraw()
  assert_screen_layout(context, "the settings view, a 30-letter label from a function")
  assert_equal(hint_text(context), "K2:back K3:WWWWWWWW E3:edit", "the hint names the label cut to 8")
  local label
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == 24 and entry.x == 0 then label = entry.text end
  end
  assert_equal(label, string.rep("W", 8), "the row's label cut to 8")
end)

test("the hint row names each row's keys", function()
  local context, S = loaded()
  local function hints_on(id, alt)
    place(S, id)
    if alt then key(1, 1); redraw() end
    local text = hint_text(context)
    if alt then key(1, 0) end
    return text
  end
  assert_equal(hints_on("bank"), "K3:bank E3:bank")
  assert_equal(hints_on("source:macro1"), "K3:targets E3:value")
  assert_equal(hints_on("morph_a"), "E3:scene")
  assert_equal(hints_on("morph"), "E3:morph")
  assert_equal(hints_on("scatter"), "K3:on E3:on/off")
  params:set("scatter", 1)
  assert_equal(hints_on("scatter"), "K3:off E3:on/off")
  assert_equal(hints_on("scatter_depth"), "E3:depth")
  assert_equal(hints_on("scatter_rate"), "E3:rate")
  assert_equal(hints_on("scatter_pitch"), "K3:off E3:on/off", "pitch is on by default")
  assert_equal(hints_on("source:gesture1"), "K3:rec E3:quant")
  assert_equal(hints_on("source:lfo1"), "K3:lfo E3:depth")
  assert_equal(hints_on("routing:1"), "K3:edit E3:depth")
  assert_equal(hints_on("source:input"), "E3:gain")
  -- with ALT the K2 part says what ALT+K2 does on the row (ruling 76): rand
  -- where the section randomizes, clear where only the hold acts and would
  -- clear something, nothing where it does nothing
  assert_equal(hints_on("scatter", true), "K2:rand", "scatter randomizes")
  assert_equal(hints_on("scatter_rate", true), "K2:rand E3:fine")
  assert_equal(hints_on("bank", true), "", "the bank row: no ALT key acts")
  assert_equal(hints_on("source:macro1", true), "E2:bank E3:fine", "a macro row: no K2 part")
  assert_equal(hints_on("morph", true), "E3:fine", "morph: no K2 part")
  assert_equal(hints_on("source:lfo1", true), "E3:fine", "an LFO row: no K2 part")
  assert_equal(hints_on("source:gesture1", true), "", "an empty recorder: neither clear nor overdub acts")
  assert_equal(hints_on("routing:1", true), "K3:off E3:fine", "an empty routing, none complete: nothing to randomize or clear")
  S.lib.matrix.set_routing(1, "lfo1", "reverb_mix")
  assert_equal(hints_on("routing:2", true), "K2:rand K3:off E3:fine", "a complete routing: the section randomizes")
  S.lib.matrix.set_routing(1, "lfo1", "")
  assert_equal(hints_on("routing:1", true), "K2:clear K3:off E3:fine", "an incomplete routing: only the hold clears it")
  S.lib.matrix.clear(1)
  -- the gesture row's hints while it plays, and once K2 is held
  place(S, "source:gesture1")
  tap(3); delta_with_detent("reverb_mix", 1); context.clock.run_for(0.5); tap(3)
  assert_equal(hints_on("source:gesture1"), "K3:stop E3:quant")
  assert_equal(hints_on("source:gesture1", true), "K2:clear K3:dub")
  alt_k2_held(context); redraw()
  assert_equal(hint_text(context), "K2:clear K3:dub")
  key(1, 0); redraw()
  assert_equal(hint_text(context), "K2:clear", "K1 let go while K2 is down: K2's hint alone")
  key(2, 0)                                   -- the held press releases through alt_key_release: it clears
  assert_equal(S.lib.gestures.state(1), "empty", "the hold cleared G1")
  assert_equal(hints_on("source:gesture1", true), "", "emptied: no K2 and no K3 part")
  S.lib.gestures.press(1)                     -- recording again (no move yet)
  assert_equal(S.lib.gestures.state(1), "recording")
  assert_equal(hints_on("source:gesture1", true), "K2:clear", "a recording recorder: the hold ends and empties it")
  -- a recorder that holds a loop and is stopped: recorded, played, stopped
  delta_with_detent("reverb_mix", 1); context.clock.run_for(0.5)
  tap(3); tap(3)
  assert_equal(S.lib.gestures.state(1), "stopped", "K3 played it, K3 again stopped it")
  assert_equal(hints_on("source:gesture1"), "K3:play E3:quant")
  assert_equal(hints_on("source:gesture1", true), "K2:clear", "stopped: the hold clears its loop; no overdub")
  alt_k2_held(context); redraw()
  assert_equal(hint_text(context), "K2:clear", "held on the stopped recorder")
  key(2, 0); key(1, 0)
  assert_equal(S.lib.gestures.state(1), "empty", "letting go cleared the stopped loop")
  -- a row that randomizes and has nothing to hold cancels; one that does
  -- nothing shows no K2 part, held or not
  place(S, "scatter_depth")
  alt_k2_held(context); redraw()
  assert_equal(hint_text(context), "K2:cancel E3:fine")
  key(2, 0); key(1, 0)
  place(S, "source:macro1")
  alt_k2_held(context); redraw()
  assert_equal(hint_text(context), "E2:bank E3:fine")
  key(2, 0); key(1, 0)
  -- the views: a target row with a target clears, an empty one has no K2 part
  place(S, "source:macro1"); tap(3)
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K3:learn E3:group", "an empty target row")
  key(1, 0)
  S.lib.macros.set_target(1, 1, "reverb_mix", 0, 1)
  key(1, 1); redraw()
  assert_equal(hint_text(context), "K2:clear K3:learn E3:group", "a row with a target")
  key(1, 0)
  assert_screen_layout(context, "the hints")
end)

-- The final review's Lua B, Minor 6: the envelope and sequence rows at their
-- widest are layout states, so the layout tests and the renders draw them
test("MOD's layout states draw the envelope and sequence rows at their widest", function()
  local wanted = {
    ["EN7 at 999ms 999ms"] = "999ms 999ms",
    ["EN7 at ~999ms 49ms, routed to a Lua destination"] = "~999ms 49ms",
    ["RS4 clocked by voice 7 at 16/16"] = "voice 7 16/16",
    ["EN7's settings at its widest"] = "999ms",
    ["RS4's settings at 16 values, the new row"] = "new",
  }
  local found = 0
  for name, text in pairs(wanted) do
    local context, S = loaded()
    local record = S.registry.pages[S.constants.UI_PAGES.index.MOD]
    for _, state in ipairs(record.layout_states) do
      if state.name == name then
        found = found + 1
        state.setup(context)
        redraw()
        assert_true(screen_shows(context, text), name .. ": shows " .. text)
        assert_screen_layout(context, name)
      end
    end
  end
  assert_equal(found, 5, "the five states")
end)


-- #922, #927: a quick ALT+K2 undoes a sequence's new on its row and in its
-- settings, and a learn on the matrix; with nothing held it does nothing
test("a quick ALT+K2 undoes a sequence's new on its row and in its settings, and a learn on the matrix", function()
  local context, S = loaded()
  local sequences = S.lib.random_sequences
  for index = 1, 16 do sequences.set_value(2, index, index / 20 - 0.4) end
  local before = sequences.values(2)
  -- on the row
  place(S, "source:rseq2")
  key(1, 1); redraw()
  assert_true(not hint_text(context):find("K2:", 1, true), "nothing held: no K2 in the row's ALT hint")
  key(1, 0)
  alt_k2_held(context); redraw()
  assert_equal(hint_text(context), "K2:cancel", "held past the hold time: nothing to clear, so cancel")
  key(2, 0); key(1, 0)
  assert_equal(sequences.values(2)[1], before[1], "a held press changes nothing")
  params:set("rseq2_new", 1)
  key(1, 1); redraw()
  assert_true(hint_text(context):find("K2:undo", 1, true) ~= nil, "K2:undo while it is held")
  key(1, 0)
  alt_k2_quick()
  assert_equal(sequences.values(2)[1], before[1], "undone on the row")
  alt_k2_quick()
  assert_equal(sequences.values(2)[1], before[1], "with nothing held a quick press does nothing")
  -- in its settings (K3 opens them)
  tap(3); redraw()
  assert_equal(S.mod_page.view, "settings", "the settings view")
  params:set("rseq2_new", 1)
  assert_true(sequences.values(2)[1] ~= before[1], "drawn again")
  alt_k2_quick()
  assert_equal(sequences.values(2)[1], before[1], "undone in the settings")
  assert_equal(S.mod_page.view, "settings", "the view stays")
  key(2, 1); key(2, 0)
  -- a learn on the matrix: undone on a routing's row
  S.lib.matrix.set_routing(1, "macro1", "")
  S.lib.matrix.learn(1)
  enc_param_delta(3, "v3_grain_pitch", 1)
  assert_equal(S.lib.matrix.routing(1).dest, "v3_grain_pitch", "learned")
  place(S, "routing:1")
  alt_k2_quick()
  assert_equal(S.lib.matrix.routing(1).dest, "", "undone on the matrix")
end)


-- #927: a learn that leaves its routing incomplete, with no other routing
-- complete, leaves the matrix nothing to randomize; its undo is still
-- reached by a quick ALT+K2 there, and the row's hint says so
test("a learn whose routing stays incomplete is undone by a quick ALT+K2 with no routing complete", function()
  local context, S = loaded()
  local matrix = S.lib.matrix
  for k = 1, S.constants.MATRIX_SLOTS do assert_true(matrix.routing(k).source == "" or matrix.routing(k).dest == "") end
  matrix.learn(2)                             -- routing 2 has no source
  enc_param_delta(3, "reverb_mix", 1)
  assert_equal(matrix.routing(2).dest, "reverb_mix", "learned")
  assert_equal(matrix.routing(2).source, "", "still incomplete")
  place(S, "routing:2")
  key(1, 1); redraw()
  assert_true(hint_text(context):find("K2:undo", 1, true) ~= nil, "K2:undo while the learn is held")
  key(1, 0)
  alt_k2_quick()
  assert_equal(matrix.routing(2).dest, "", "undone")
  key(1, 1); redraw()
  assert_true(hint_text(context):find("K2:undo", 1, true) == nil, "nothing held: no K2:undo")
  key(1, 0)
end)


-- #922, review round 1 (ruling 1 amended): a sequence's new is undone only
-- on its own sequence, its row or its settings
test("a quick ALT+K2 on another sequence leaves a new alone (#922)", function()
  local context, S = loaded()
  local sequences = S.lib.random_sequences
  for index = 1, 16 do sequences.set_value(2, index, index / 20 - 0.4) end
  local before = sequences.values(2)
  params:set("rseq2_new", 1)
  local drawn = sequences.values(2)[1]
  place(S, "source:rseq4")
  key(1, 1); redraw()
  assert_true(hint_text(context):find("K2:undo", 1, true) == nil, "no K2:undo on rseq4's row")
  key(1, 0)
  alt_k2_quick()
  assert_equal(sequences.values(2)[1], drawn, "rseq4's row does not undo rseq2's new")
  tap(3); redraw()
  assert_equal(S.mod_page.settings, "rseq4", "rseq4's settings")
  alt_k2_quick()
  assert_equal(sequences.values(2)[1], drawn, "nor do rseq4's settings")
  key(2, 1); key(2, 0)
  place(S, "source:rseq2")
  alt_k2_quick()
  assert_equal(sequences.values(2)[1], before[1], "rseq2's row undoes it")
end)


-- The levels of a list row's texts (x 6 on), not under the cursor
local function row_levels(context, label)
  local row = list_row(context, label)
  assert_true(row ~= nil, "a row " .. label .. " in view")
  local levels = {}
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == row.y and entry.x >= ROW_LABEL_X then levels[entry.level] = true end
  end
  return levels
end

-- #881 (3.9, package 5d): an L row is dim while its LFO moves nothing (off,
-- at depth 0, or on no home it can play), as the matrix's status says
test("an L row whose LFO is off or has no depth is dim", function()
  local context, S = loaded()
  S.lib.matrix.set_home(2, "v1_grain_density")
  params:set("strata_lfo2_depth", 40)
  place(S, "source:lfo1")                                 -- L2 in view, not under the cursor
  assert_true(row_levels(context, "L2")[4], "off: dim")
  params:set("strata_lfo2", 1); redraw()
  local levels = row_levels(context, "L2")
  assert_true(levels[8] and not levels[4], "on at a depth: a playing row")
  params:set("strata_lfo2_depth", 0); redraw()
  assert_true(row_levels(context, "L2")[4], "no depth: dim")
  params:set("strata_lfo2_depth", 40)
  S.lib.matrix.set_home(2, ""); redraw()
  assert_true(row_levels(context, "L2")[4], "on no home: dim")
  assert_screen_layout(context, "dim L rows")
end)

-- #926: a routing that is on and complete at depth 0 moves nothing, so it
-- is dim as an off one
test("a routing at depth 0 is not bright", function()
  local context, S = loaded()
  S.lib.matrix.set_routing(3, "lfo2", "v3_grain_pitch"); params:set("matrix_3_depth", 0)
  place(S, "routing:1")
  local levels = row_levels(context, "R3")
  assert_true(levels[4] and not levels[8], "depth 0: dim")
  params:set("matrix_3_depth", 10); redraw()
  levels = row_levels(context, "R3")
  assert_true(levels[8] and not levels[4], "a depth: it plays")
  assert_true(S.lib.pages_mod.routing_plays(3), "and the rings read it playing")
  params:set("matrix_3_depth", 0)
  assert_true(not S.lib.pages_mod.routing_plays(3), "at 0 the rings dim it too")
end)

-- #881: a home this build lacks is kept (it does not play); its L row names
-- it as stored, as an R row names an unknown part, not none
test("a kept unknown home is named, not none", function()
  local context, S = loaded()
  S.lib.matrix.set_home(2, "future_dest")
  place(S, "source:lfo1")
  local text = row_text(context, list_row(context, "L2").y, ROW_LABEL_X)
  assert_true(text:find("future_dest", 1, true) ~= nil, "the stored id: " .. text)
  assert_true(text:find("none", 1, true) == nil, "not none: " .. text)
  assert_true(row_levels(context, "L2")[4], "dim: it does not play")
  S.lib.matrix.set_home(2, "")
  redraw()
  assert_true(row_text(context, list_row(context, "L2").y, ROW_LABEL_X):find("none", 1, true) ~= nil,
    "no home still reads none")
  assert_screen_layout(context, "an unknown home")
end)

-- #1030: the L row's text is its record's describe alone, an unknown home
-- included: the LFOs' label names the kept key, so MOD rewrites nothing
test("an L row on a home this build lacks reads its describe alone (#1030)", function()
  local context, S = loaded()
  S.matrix[S.lib.matrix.home_slot(2)].dest = "v1_gone"
  place(S, "source:lfo1")
  local describe = S.lib.lfos.describe(2)
  assert_true(describe:find("^v1_gone ") ~= nil, "describe names the kept key: " .. describe)
  assert_equal(row_text(context, list_row(context, "L2").y, ROW_LABEL_X), "L2 " .. describe, "the row is describe")
end)


-- #896 (3.9, package 5d): with fewer than two corners set the morph does
-- nothing, so its rows say so where the morph is drawn: each empty
-- corner's row ([empty], right) and the morph row (what it needs), read
-- from the morph's own corners_ready(); with two set nothing changes
test("the morph says it has fewer than two corners", function()
  local context, S = loaded()
  assert_true(not S.lib.morph.plan_ready(), "no corner holds a scene at the start")
  place(S, "morph_a")
  assert_equal(row_text(context, list_row(context, "A").y, ROW_LABEL_X), "A S1  [empty]", "A's scene is empty")
  assert_equal(row_text(context, list_row(context, "B").y, ROW_LABEL_X), "B S2  [empty]", "and B's")
  place(S, "morph")
  assert_equal(row_text(context, list_row(context, "morph").y, ROW_LABEL_X), "morph [need 2]  0%",
    "the morph row says what it lacks")
  assert_screen_layout(context, "the morph with no corner")
  capture_scene(1)
  place(S, "morph_a")
  assert_equal(row_text(context, list_row(context, "A").y, ROW_LABEL_X), "A  S1", "A holds a scene")
  assert_equal(row_text(context, list_row(context, "B").y, ROW_LABEL_X), "B S2  [empty]", "one corner is not enough")
  capture_scene(2)
  assert_true(S.lib.morph.plan_ready(), "two corners")
  place(S, "morph_a")
  assert_equal(row_text(context, list_row(context, "A").y, ROW_LABEL_X), "A  S1", "nothing changes with two")
  assert_equal(row_text(context, list_row(context, "B").y, ROW_LABEL_X), "B  S2")
  assert_equal(row_text(context, list_row(context, "C").y, ROW_LABEL_X), "C  S3", "C empty, but the morph is ready")
  place(S, "morph")
  assert_equal(row_text(context, list_row(context, "morph").y, ROW_LABEL_X), "morph  0%", "the morph row as before")
  -- the page reads the morph's answer (its pure reader), never a copy of its own
  local real = S.lib.morph.corners_ready
  S.lib.morph.corners_ready = function() return false end
  redraw()
  assert_equal(row_text(context, list_row(context, "morph").y, ROW_LABEL_X), "morph [need 2]  0%",
    "the row follows corners_ready")
  S.lib.morph.corners_ready = real
end)


-- The morph's own state table (lib/morph.lua's local state), reached
-- through a function that closes over it, to check that MOD's draw leaves
-- it alone
local function morph_state(S)
  local index = 1
  while true do
    local name, value = debug.getupvalue(S.lib.morph.corner, index)
    if name == nil then error("S.lib.morph.corner holds no state upvalue") end
    if name == "state" then return value end
    index = index + 1
  end
end

-- Scene 1: voice 3 on its synth; scene 2: voice 3 on buffer 1 (a discrete
-- entry they differ in), the morph's A and B
local function two_morph_scenes(S)
  local synth = S.constants.SOURCE_SYNTH
  params:set("v3_source", synth + 1); capture_scene(2)
  params:set("v3_source", synth); capture_scene(1)
  return synth
end

-- #896, fix round 1: MOD reads the corners through the morph's pure
-- reader, so a draw with a stale plan rebuilds nothing, forgets nothing
-- applied and flashes nothing again
test("drawing MOD with a stale plan leaves the morph's plan, owned and flashed as they were", function()
  local context, S = loaded()
  two_morph_scenes(S)
  params:set("morph", 0.3); context.clock.run_for(0.5)       -- a ready morph applies
  local state = morph_state(S)
  local plan, owned, flashed = state.plan, state.applied.owned, state.flashed
  assert_true(plan ~= nil and plan.ready, "a ready plan")
  params:set("morph_c", 4)                                    -- the plan is stale
  place(S, "morph_a"); redraw()
  place(S, "morph"); redraw()
  assert_true(state.plan == plan, "the plan is not rebuilt by a draw")
  assert_true(state.applied.owned == owned, "what the morph owns is not forgotten")
  assert_equal(state.flashed, flashed, "the flash is not reset")
end)

test("redrawing MOD's four morph corners validates only replacement scene data", function()
  local _, S = loaded()
  for slot = 1, 4 do capture_scene(slot) end
  place(S, "morph")
  local validate, calls = validate_scene, 0
  validate_scene = function(scene)
    calls = calls + 1
    return validate(scene)
  end
  redraw()
  local unchanged = calls
  S.scenes[2].data = {}
  redraw()
  local after_replacement = calls
  local valid = S.lib.morph.corner_valid("b")
  redraw()
  validate_scene = validate
  assert_equal(unchanged, 0, "unchanged scenes need no full validation")
  assert_equal(after_replacement, 1, "only the replaced data needs validation")
  assert_equal(valid, false, "B immediately reflects the invalid replacement")
  assert_equal(calls, 1, "the rejected scene is cached too")
end)

-- #896, fix round 1: the morph's own test of a corner (populated and
-- valid), never MOD's own: a populated corner the morph refuses is empty
test("a populated but invalid corner is marked [empty]", function()
  local context, S = loaded()
  capture_scene(1); capture_scene(2)
  S.scenes[2].data = h.deep_copy(S.scenes[2].data)
  S.scenes[2].data.reverb_mix = "broken"                      -- populated, and no scene the morph can use
  assert_true(S.scenes[2].populated, "still populated")
  place(S, "morph_a")
  assert_equal(row_text(context, list_row(context, "A").y, ROW_LABEL_X), "A  S1", "A holds a valid scene")
  assert_equal(row_text(context, list_row(context, "B").y, ROW_LABEL_X), "B S2  [empty]", "B is marked")
  place(S, "morph")
  assert_equal(row_text(context, list_row(context, "morph").y, ROW_LABEL_X), "morph [need 2]  0%")
  assert_true(not S.lib.morph.corners_ready(), "one valid corner is not enough")
  assert_equal(S.lib.morph.corner_valid("b"), false, "B is not valid")
  assert_equal(S.lib.morph.corner_valid("a"), true, "A is")
  assert_equal(S.lib.morph.corner_valid("e"), false, "no corner e")
end)

-- #896, fix round 1: a hand change the morph left alone (ruling 87: it
-- owns the entry and the corner did not change) survives a corner turned
-- one step and back on MOD, though MOD drew the morph's rows between
test("a hand change survives a corner turned and turned back on MOD", function()
  local context, S = loaded()
  local synth = two_morph_scenes(S)
  params:set("morph", 0.3); context.clock.run_for(0.5)       -- corner A applied, v3_source owned
  params:set("v3_source", synth + 3)                          -- by hand
  place(S, "morph_c")
  enc(3, 1); redraw()
  enc(3, -1); redraw()
  assert_equal(params:get("morph_c"), 3, "C back on its scene")
  params:set("morph", 0.35); context.clock.run_for(0.5)      -- a move on the same corner
  assert_equal(params:get("v3_source"), synth + 3, "the hand change stays")
end)

end
