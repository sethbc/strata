-- test/unit/pages_io_test.lua
-- The IO page (lib/pages/io.lua, 3.6 design §11): the tenth page, its
-- sections in IO_PAGE.sections' order, the five row kinds, its keys, a
-- section that raises, and the page with no section.
-- Run alone: lua test/run.lua pages_io

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local load_strata, local_value, finish_startup = h.load_strata, h.local_value, h.finish_startup
local show_page, assert_screen_layout, screen_shows, hint_text = h.show_page, h.assert_screen_layout,
  h.screen_shows, h.hint_text
local tap, next_frame = h.tap, h.next_frame

-- The shell's tests register their own sections: the targets core's voice
-- section (lib/io/targets.lua, 3.6's 1a) is taken out first, and the
-- registered targets, whose layout states the page lists with the voice section's
local function without_registered_sections(S)
  for index = #S.registry.io_sections, 1, -1 do S.registry.io_sections[index] = nil end
  for index = #S.registry.note_targets, 1, -1 do S.registry.note_targets[index] = nil end
end

local function loaded()
  local context = load_strata(); finish_startup(context)
  without_registered_sections(local_value("S"))
  return context, local_value("S")
end

-- A section of n param rows on SETUP's params (any will do), named name
local function plain_section(S, name, n, extra)
  local record = { name = name, title = name, rows = function()
    local rows = {}
    for index = 1, n do
      rows[index] = { label = name .. " " .. index, kind = "param", param_id = "mutation_rate", format = "%.1f s" }
    end
    return rows
  end }
  for field, value in pairs(extra or {}) do record[field] = value end
  S.register_io_section(record)
end

local function title_rows(S)
  local titles = {}
  for _, row in ipairs(S.lib.pages_io.rows()) do
    if row.kind == "title" then titles[#titles + 1] = row.section end
  end
  return titles
end

local function current_row(S)
  return S.lib.pages_io.rows()[S.io_cursor]
end

local function text_entry(context, text)
  for _, entry in ipairs(context.screen.texts) do
    if entry.text == text then return entry end
  end
end

test("IO is the tenth page and moves no other", function()
  local _, S = loaded()
  local C = S.constants
  assert_equal(C.UI_PAGES[10], "IO")
  assert_equal(C.NUM_UI_PAGES, 10)
  assert_equal(C.UI_PAGES.index.SETUP, 9, "SETUP stays the ninth")
  assert_equal(C.UI_PAGES.index.IO, 10)
  assert_equal(S.registry.pages[10].name, "IO")
  enc(1, 40)
  assert_equal(S.ui_page, 10, "E1 turned far stops on IO")
end)

test("sections show in the page's order whatever order they register in", function()
  local _, S = loaded()
  plain_section(S, "tape", 1); plain_section(S, "zzz", 1); plain_section(S, "voice", 1)
  assert_equal(table.concat(title_rows(S), " "), "voice tape zzz")
  assert_equal(S.lib.pages_io.IO_PAGE.sections[1], "voice")
  assert_equal(table.concat(S.lib.pages_io.IO_PAGE.sections, " "),
    "voice midi crow ii wtape controllers remote osc tape")
end)

test("a title row shows its section's status at the right", function()
  local context, S = loaded()
  plain_section(S, "crow", 2, { title = function() return "crow out" end, status = function() return "[--]" end })
  show_page("IO"); redraw()
  local status = text_entry(context, "[--]")
  assert_true(status ~= nil, "the status is drawn")
  assert_equal(status.align, "right"); assert_equal(status.x, 124, "ending at value_right")
  assert_equal(status.y, text_entry(context, "crow out").y, "on the title's row")
  assert_equal(text_entry(context, "crow out").x, 0, "the title at the left")
  assert_screen_layout(context, "IO with a status")
end)

-- 5c (#880, #913, #937): a row's mark (a held port, a failed target, an
-- idle ii route) is drawn at the right, its value moved left of it and cut
-- to the room left, so the mark always shows; a row without one is as before
test("a row's mark shows at the right, its value before it", function()
  local context, S = loaded()
  local marked = true
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    return {
      { label = "route", kind = "param", param_id = "mutation_rate", format = "%.1f s",
        mark = function() return marked and "[held]" or nil end },
      { label = "long", kind = "action", hint = "go", run = function() end, mark = "[error]",
        text = function() return "a value far too long to fit beside its label and its mark" end },
      { label = "plain", kind = "param", param_id = "mutation_rate", format = "%.1f s" },
    }
  end })
  local rows = S.lib.pages_io.rows()
  assert_equal(rows[2].mark_shown, "[held]", "a function's mark")
  assert_equal(rows[3].mark_shown, "[error]", "a string's mark")
  assert_equal(rows[4].mark_shown, nil, "no mark")
  show_page("IO"); redraw()
  local gap = S.lib.pages_io.IO_PAGE.value_gap
  local mark = text_entry(context, "[held]")
  assert_true(mark ~= nil, "the mark is drawn")
  assert_equal(mark.align, "right"); assert_equal(mark.x, 124, "ending at value_right")
  local value = text_entry(context, string.format("%.1f s", params:get("mutation_rate")))
  local values = {}
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == mark.y and entry.align == "right" and entry ~= mark then values[#values + 1] = entry end
  end
  assert_equal(#values, 1, "one value on the marked row")
  assert_equal(values[1].x, 124 - screen.text_extents("[held]") - gap, "the value ends a gap before the mark")
  assert_true(value ~= nil, "the value is drawn")
  local long_mark = text_entry(context, "[error]")
  assert_true(long_mark ~= nil, "a long value never hides the mark")
  for _, entry in ipairs(context.screen.texts) do
    if entry.y == long_mark.y and entry.align == "right" and entry ~= long_mark then
      assert_true(entry.x - screen.text_extents(entry.text) >= 4 + screen.text_extents("long") + gap,
        "the long value is cut to the room the label and the mark leave")
    end
  end
  assert_screen_layout(context, "IO with marked rows")
  marked = false
  redraw()
  assert_true(text_entry(context, "[held]") == nil, "the mark goes with its fact")
end)

test("E2 moves over the selectable rows and K2 jumps a section", function()
  local context, S = loaded()
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    return { { label = "a", kind = "param", param_id = "mutation_rate" },
      { label = "note", kind = "status", text = "a note" },
      { label = "b", kind = "param", param_id = "mutation_rate" },
      { label = "c", kind = "param", param_id = "mutation_rate" } }
  end })
  plain_section(S, "midi", 2)
  plain_section(S, "crow", 1)
  show_page("IO"); redraw()
  assert_equal(current_row(S).label, "a", "the cursor starts on the first row")
  enc(2, 1); assert_equal(current_row(S).label, "b", "over the status row")
  enc(2, 1); assert_equal(current_row(S).label, "c")
  enc(2, 1); assert_equal(current_row(S).label, "midi 1", "over the next title")
  enc(2, -2); assert_equal(current_row(S).label, "b")
  tap(2); assert_equal(current_row(S).label, "midi 1", "K2: the next section's first row")
  enc(2, 1); tap(2); assert_equal(current_row(S).label, "crow 1")
  tap(2); assert_equal(current_row(S).label, "a", "from the last section: the first")
  assert_screen_layout(context, "IO three sections")
end)

test("E3 edits a param row and steps a rig row; K3 runs an action and opens a detail", function()
  local context, S = loaded()
  local runs = 0
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    return {
      { label = "note off", kind = "param", param_id = "midi_note_off" },
      { label = "follow", kind = "param", param_id = "seq_follow_transport", binary = { [0] = "off", [1] = "on" } },
      { label = "e16 port", kind = "rig", key = "e16_port" },
      { label = "rescan", kind = "action", hint = "scan", run = function() runs = runs + 1 end,
        text = function() return "done" end },
      { label = "cc 1", kind = "detail", text = function() return "ch 3" end, fields = {
        { label = "port", kind = "rig", key = "faders_port" },
        { label = "mode", kind = "param", param_id = "midi_note_off" } } },
    }
  end })
  show_page("IO")
  local rig = S.lib.io_rig
  enc(3, 1); assert_equal(params:get("midi_note_off"), 2, "a param row edits its param")
  enc(2, 1); enc(3, 1); assert_equal(params:get("seq_follow_transport"), 1, "a binary row sets 1")
  enc(3, -1); assert_equal(params:get("seq_follow_transport"), 0, "and 0")
  enc(2, 1); enc(3, 1); assert_equal(rig.get("e16_port"), 1, "a rig row steps its setting")
  redraw(); assert_equal(hint_text(context), "E2:row E3:value K2:section")
  key(1, 1); enc(3, 2); key(1, 0); assert_equal(rig.get("e16_port"), 3, "ALT+E3 steps it too")
  os.execute("mkdir -p '" .. context.data_dir .. "strata/io.data.part/inside'")
  enc(3, 1); next_frame(context)
  assert_equal(rig.get("e16_port"), 3, "not set")
  assert_equal(hint_text(context), "setting not saved", "the hint row says so")
  h.remove_tree(context.data_dir .. "strata/io.data.part")
  S.lib.ui_flash.start("hints", nil)  -- the flash ends
  enc(2, 1); redraw()
  assert_equal(hint_text(context), "E2:row K2:section K3:scan", "an action's hint")
  assert_true(screen_shows(context, "done"), "what it last did")
  enc(3, 1); assert_equal(runs, 0, "E3 runs nothing")
  tap(3); assert_equal(runs, 1, "K3 runs it once")
  enc(2, 1); redraw()
  assert_equal(hint_text(context), "E2:row K2:section K3:open")
  assert_true(screen_shows(context, "ch 3"), "the detail's text")
  tap(3)
  assert_true(S.lib.ui_modal.top() ~= nil, "K3 opens the detail")
  redraw()
  assert_true(screen_shows(context, "port") and screen_shows(context, "mode"), "its fields show")
  assert_screen_layout(context, "IO detail open")
  enc(3, 2); assert_equal(rig.get("faders_port"), 2, "E3 edits the field under its cursor")
  enc(2, 1); enc(3, -1); assert_equal(params:get("midi_note_off"), 1, "the next field")
  tap(2)
  assert_equal(S.lib.ui_modal.top(), nil, "K2 closes it")
  redraw()
  assert_equal(context.screen.texts[1].text, "IO", "the page is back")
  assert_equal(current_row(S).label, "cc 1", "on the detail's row")
end)

test("the detail list offers E3:fine with ALT only on a field that turns finely (#1940)", function()
  local context, S = loaded()
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    return {
      { label = "cc 1", kind = "detail", text = function() return "ch 3" end, fields = {
        { label = "number", kind = "param", param_id = "midi_device" },
        { label = "mode", kind = "param", param_id = "midi_note_off" },
        { label = "rate", kind = "param", param_id = "mutation_rate" },
        { label = "port", kind = "rig", key = "osc_port" } } },
    }
  end })
  show_page("IO")
  tap(3)
  assert_true(S.lib.ui_modal.top() ~= nil, "the detail is open")
  local function alt_hint()
    key(1, 1); redraw()
    local text = hint_text(context)
    key(1, 0)
    return text
  end
  assert_equal(alt_hint(), "E2:field", "a number field steps whole: no E3:fine")
  local number = params:get("midi_device")
  key(1, 1); enc(3, 1); key(1, 0)
  assert_equal(params:get("midi_device"), number + 1, "ALT+E3 moves it a whole step, as E3 does")
  enc(2, 1)
  assert_equal(alt_hint(), "E2:field", "nor an option field")
  enc(2, 1)
  assert_equal(alt_hint(), "E2:field E3:fine", "a control param turns finely")
  enc(2, 1)
  assert_equal(alt_hint(), "E2:field E3:fine", "and a rig row")
  local port = S.lib.io_rig.get("osc_port")
  key(1, 1); enc(3, 1); key(1, 0)
  assert_equal(S.lib.io_rig.get("osc_port"), port + 1, "ALT+E3 steps the rig row by its fine step")
  redraw()
  assert_equal(hint_text(context), "E2:field E3:value K2:close", "without ALT: the list's hint")
end)

test("with ALT the page's hint offers E3:fine on a rig row and a control param only (#1941)", function()
  local context, S = loaded()
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    return {
      { label = "osc port", kind = "rig", key = "osc_port" },
      { label = "rate", kind = "param", param_id = "mutation_rate", format = "%.1f s" },
      { label = "note off", kind = "param", param_id = "midi_note_off" },
      { label = "rescan", kind = "action", hint = "scan", run = function() end },
    }
  end })
  show_page("IO")
  local function alt_hint()
    key(1, 1); redraw()
    local text = hint_text(context)
    key(1, 0)
    return text
  end
  assert_equal(alt_hint(), "E2:voice E3:fine", "a rig row")
  enc(2, 1)
  assert_equal(alt_hint(), "E2:voice E3:fine", "a control param row")
  enc(2, 1)
  assert_equal(alt_hint(), "E2:voice", "an option param row steps whole")
  enc(2, 1)
  assert_equal(alt_hint(), "E2:voice", "an action row")
end)

test("ALT+E3 steps the osc port row by 1 where E3 steps it by 10 (#1941)", function()
  local _, S = loaded()
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    return { { label = "osc port", kind = "rig", key = "osc_port" } }
  end })
  show_page("IO")
  local rig = S.lib.io_rig
  local start = rig.get("osc_port")
  enc(3, 1)
  assert_equal(rig.get("osc_port"), start + rig.RIG.specs.osc_port.step, "E3: a whole step of 10")
  key(1, 1); enc(3, 1); key(1, 0)
  assert_equal(rig.get("osc_port"), start + rig.RIG.specs.osc_port.step + rig.RIG.specs.osc_port.fine_step,
    "ALT+E3: the fine step of 1")
end)

test("ALT+E2 selects the voice", function()
  local _, S = loaded()
  plain_section(S, "voice", 2)
  show_page("IO")
  local calls = 0
  local real = S.lib.ui_keys.select_voice_by
  S.lib.ui_keys.select_voice_by = function(d) calls = calls + 1; return real(d) end
  S.selected_voice = 1
  key(1, 1); enc(2, 1); key(1, 0)
  S.lib.ui_keys.select_voice_by = real
  assert_equal(S.selected_voice, 2, "voice 2")
  assert_equal(calls, 1, "through select_voice_by")
  assert_equal(current_row(S).label, "voice 1", "the cursor stays")
end)

test("a section that raises is contained", function()
  local context, S = loaded()
  plain_section(S, "voice", 1)
  S.register_io_section({ name = "crow", title = "crow", rows = function() error("probe rows") end })
  S.register_io_section({ name = "ii", title = "ii", rows = function() return {} end,
    status = function() error("probe status") end })
  show_page("IO")
  redraw(); redraw()
  local errors = 0
  for _, entry in ipairs(context.screen.texts) do
    if entry.text == "error" then errors = errors + 1 end
  end
  assert_equal(errors, 2, "both titles show error")
  assert_true(screen_shows(context, "crow") and screen_shows(context, "ii"), "with their titles")
  assert_true(screen_shows(context, "voice 1"), "the other section draws")
  -- one console line each, not one per draw
  local lines = h.claim_script_errors(context, 2, "strata: io section ")
  assert_true(lines[1]:find("probe rows", 1, true) ~= nil, lines[1])
  assert_true(lines[2]:find("probe status", 1, true) ~= nil, lines[2])
  assert_screen_layout(context, "IO with failing sections")
end)

test("with no section the page says so", function()
  local context, S = loaded()
  show_page("IO"); redraw()
  assert_true(screen_shows(context, "no sections"), "no sections")
  assert_equal(#S.lib.pages_io.rows(), 0)
  enc(2, 1); enc(3, 1); tap(2); tap(3)
  assert_screen_layout(context, "IO empty")
end)

test("show_section puts its section at the top; the layout states cover each section", function()
  local context, S = loaded()
  plain_section(S, "voice", 8); plain_section(S, "osc", 3); plain_section(S, "tape", 6)  -- room below osc
  show_page("IO")
  assert_equal(S.lib.pages_io.show_section("osc"), true)
  assert_equal(current_row(S).label, "osc 1")
  redraw()
  local first = context.screen.texts[2]  -- after the header's title
  assert_equal(first.text, "osc", "the section's title at the top of the list")
  assert_equal(S.lib.pages_io.show_section("nope"), false, "no such section")
  -- a section's own layout states join the page's, after "<name> at the top"
  local ran = 0
  local load_context = load_strata({ before_init = function()
    local script = local_value("S")
    without_registered_sections(script)
    script.register_io_section({ name = "midi", title = "midi", rows = function()
      return { { label = "x", kind = "param", param_id = "mutation_rate" } }
    end, layout_states = { { name = "probe", setup = function() ran = ran + 1 end } } })
  end })
  finish_startup(load_context)
  local states = local_value("S").registry.pages[10].layout_states
  assert_equal(#states, 3, "the page's own, then two of the section's")
  assert_equal(states[1].name, "ALT held")
  assert_equal(states[2].name, "midi at the top")
  assert_equal(states[3].name, "midi: probe")
  show_page("IO")
  states[3].setup(load_context)
  assert_equal(ran, 1, "the section's own setup ran")
  assert_equal(local_value("S").lib.pages_io.rows()[local_value("S").io_cursor].label, "x", "after show_section")
end)

-- A target's layout states (register_note_target's layout_states) are the
-- voice section's: listed after its own, run after show_section("voice");
-- with no voice section registered they are listed and run as given
test("a target's layout states join the voice section's and run", function()
  local ran = {}
  local load_context = load_strata({ before_init = function()
    local script = local_value("S")
    without_registered_sections(script)
    script.register_io_section({ name = "voice", title = "voice", rows = function()
      return { { label = "x", kind = "param", param_id = "mutation_rate" } }
    end, layout_states = { { name = "own", setup = function() ran[#ran + 1] = "own" end } } })
    script.register_io_section({ name = "osc", title = "osc", rows = function() return {} end })
    script.register_note_target({ name = "probe", routed = function() return false end,
      note_on = function() end, note_off = function() end,
      layout_states = { { name = "look", setup = function() ran[#ran + 1] = "look" end } } })
  end })
  finish_startup(load_context)
  local S = local_value("S")
  local states = S.registry.pages[10].layout_states
  local names = {}
  for index, state in ipairs(states) do names[index] = state.name end
  assert_equal(table.concat(names, "|"),
    "ALT held|voice at the top|voice: own|voice: look|osc at the top", "the target's after the section's own")
  show_page("IO")
  states[4].setup(load_context)
  assert_equal(ran[#ran], "look", "the target's setup ran")
  assert_equal(S.lib.pages_io.rows()[S.io_cursor].label, "x", "after show_section")

  -- no voice section: still listed, run as given
  local bare = load_strata({ before_init = function()
    local script = local_value("S")
    without_registered_sections(script)
    script.register_note_target({ name = "probe", routed = function() return false end,
      note_on = function() end, note_off = function() end,
      layout_states = { { name = "look", setup = function() ran[#ran + 1] = "bare" end } } })
  end })
  finish_startup(bare)
  local bare_states = local_value("S").registry.pages[10].layout_states
  assert_equal(bare_states[#bare_states].name, "voice: look", "listed without a voice section")
  show_page("IO")
  bare_states[#bare_states].setup(bare)
  assert_equal(ran[#ran], "bare", "and run")
end)

-- Two layout states of one name would write one render over the other:
-- the start step refuses the repeat, naming both owners
test("a target's layout state that repeats a section's name is refused at init", function()
  local function register(state_name)
    return function()
      local script = local_value("S")
      without_registered_sections(script)
      script.register_io_section({ name = "voice", title = "voice", rows = function() return {} end,
        layout_states = { { name = "look", setup = function() end } } })
      script.register_note_target({ name = "probe", routed = function() return false end,
        note_on = function() end, note_off = function() end,
        layout_states = { { name = state_name, setup = function() end } } })
    end
  end
  local ok, message = pcall(load_strata, { before_init = register("look") })
  assert_true(not ok, "a repeated name is refused")
  assert_true(tostring(message):find("section voice", 1, true) and tostring(message):find("target probe", 1, true),
    "naming both owners: " .. tostring(message))
  assert_true(tostring(message):find("voice: look", 1, true), "and the name: " .. tostring(message))
  local fine = load_strata({ before_init = register("other look") })
  finish_startup(fine)
  assert_equal(#local_value("S").registry.pages[10].layout_states, 4, "distinct names pass")
end)

-- A row that comes or goes above the cursor (a device plugged in, in a later
-- package) must not move E3 onto another row: the cursor follows its row
test("the cursor stays on its row when rows above it come and go", function()
  local context, S = loaded()
  local plugged = false
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    local rows = {}
    if plugged then rows[#rows + 1] = { label = "new", kind = "param", param_id = "mutation_amount" } end
    rows[#rows + 1] = { label = "rate", kind = "param", param_id = "mutation_rate" }
    rows[#rows + 1] = { label = "prob", kind = "param", param_id = "mutation_probability" }
    rows[#rows + 1] = { label = "port", kind = "rig", key = "e16_port" }
    return rows
  end })
  show_page("IO")
  enc(2, 1); redraw()
  assert_equal(current_row(S).label, "prob")
  local rate, prob, amount = params:get("mutation_rate"), params:get("mutation_probability"),
    params:get("mutation_amount")
  plugged = true
  redraw()
  enc(3, 1)
  assert_true(params:get("mutation_probability") > prob, "E3 still edits prob")
  assert_equal(params:get("mutation_rate"), rate, "not the row now at its old place")
  assert_equal(params:get("mutation_amount"), amount, "nor the new row")
  assert_equal(current_row(S).label, "prob", "S.io_cursor follows the row")
  assert_screen_layout(context, "IO after a row came above the cursor")
  -- the row gone: the nearest selectable row at or before its old place
  plugged = false
  enc(2, 1); assert_equal(current_row(S).label, "port")
  S.register_io_section({ name = "zzz", title = "zzz", rows = function() return {} end })
  local real_rows = S.registry.io_sections[1].rows
  S.registry.io_sections[1].rows = function()
    local rows = real_rows()
    table.remove(rows)  -- port goes
    return rows
  end
  redraw()
  assert_equal(current_row(S).label, "prob", "the nearest row before it")
end)

-- design §11: each section at the top with and without its device, and a
-- section without its device may show only status rows
test("show_section puts a section of status rows only at the top", function()
  local context, S = loaded()
  plain_section(S, "voice", 8)
  S.register_io_section({ name = "crow", title = "crow", status = function() return "[--]" end, rows = function()
    return { { kind = "status", text = "no crow connected" }, { kind = "status", text = "plug one in" } }
  end })
  plain_section(S, "tape", 6)
  show_page("IO")
  enc(2, 3)
  assert_equal(S.lib.pages_io.show_section("crow"), true, "a registered section")
  assert_equal(current_row(S).label, "voice 8", "the cursor on the nearest selectable row, before it")
  redraw()
  assert_equal(text_entry(context, "crow").y, S.lib.pages_io.IO_PAGE.first_y, "its title at the top of the list")
  assert_screen_layout(context, "IO crow without its device at the top")
  -- the cursor's row is out of view: E3 brings it back and edits nothing
  assert_equal(hint_text(context), "E2:row E3:back")
  local rate = params:get("mutation_rate")
  enc(3, 1); redraw()
  assert_equal(params:get("mutation_rate"), rate, "E3 edits nothing")
  assert_true(screen_shows(context, "voice 8"), "the cursor's row is back in view")
  enc(3, 1)
  assert_true(params:get("mutation_rate") > rate, "the next E3 edits it")
  -- a section first in the list: the nearest selectable row is after it
  S.lib.pages_io.show_section("voice")
  assert_equal(S.lib.pages_io.show_section("crow"), true)
  -- the layout state draws it too
  local load_context = load_strata({ before_init = function()
    local script = local_value("S")
    without_registered_sections(script)
    script.register_io_section({ name = "crow", title = "crow", rows = function()
      return { { kind = "status", text = "no crow connected" } }
    end })
  end })
  finish_startup(load_context)
  show_page("IO")
  local state = local_value("S").registry.pages[10].layout_states[2]
  assert_equal(state.name, "crow at the top")
  state.setup(load_context)
  redraw()
  assert_equal(load_context.screen.texts[2].text, "crow", "alone on the page, at the top")
  assert_screen_layout(load_context, "IO a status-only section alone")
  enc(2, 1); enc(3, 1); tap(2); tap(3)  -- nothing to move to or edit
end)

-- A row is known by its own identity where it has one (its param_id, its
-- rig key, or an id), so a row of the same label coming above the cursor
-- does not move it
test("rows of the same label keep the cursor on its own row", function()
  local context, S = loaded()
  local plugged = false
  local ran = {}
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    local rows = {}
    if plugged then
      rows[#rows + 1] = { label = "level", kind = "param", param_id = "mutation_amount" }
      rows[#rows + 1] = { label = "go", kind = "action", hint = "run", id = "go new", run = function() ran.new = true end }
    end
    rows[#rows + 1] = { label = "level", kind = "param", param_id = "mutation_rate" }
    rows[#rows + 1] = { label = "level", kind = "param", param_id = "mutation_probability" }
    rows[#rows + 1] = { label = "go", kind = "action", hint = "run", id = "go old", run = function() ran.old = true end }
    return rows
  end })
  show_page("IO")
  enc(2, 1); redraw()
  assert_equal(current_row(S).param_id, "mutation_probability")
  local rate, prob, amount = params:get("mutation_rate"), params:get("mutation_probability"),
    params:get("mutation_amount")
  plugged = true
  redraw()
  enc(3, 1)
  assert_true(params:get("mutation_probability") > prob, "E3 still edits the same param")
  assert_equal(params:get("mutation_rate"), rate, "not the row of the same label now at its place")
  assert_equal(params:get("mutation_amount"), amount, "nor the new one")
  -- an action with an id
  plugged = false
  enc(2, 1); redraw()
  assert_equal(current_row(S).id, "go old")
  plugged = true
  redraw(); tap(3)
  assert_true(ran.old and not ran.new, "K3 runs the action the cursor was on")
  -- an id is a string or a number
  S.register_io_section({ name = "zzz", title = "zzz", rows = function()
    return { { label = "x", kind = "action", hint = "run", run = function() end, id = {} } }
  end })
  redraw()
  local rows = S.lib.pages_io.rows()
  assert_equal(rows[#rows].section, "zzz"); assert_equal(rows[#rows].status, "error", "a table id: the section errs")
  h.claim_script_errors(context, 1, "strata: io section zzz rows ", "an id is a string or a number")
end)

-- When the cursor's row is gone and E3 or K3 comes before the next draw, it
-- only puts the cursor on the row in its place, which was never shown lit
test("E3 and K3 on a row that has gone only move the cursor", function()
  local context, S = loaded()
  local gone = nil  -- the label of the row taken away
  local runs = 0
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    local rows = {}
    for _, row in ipairs({
      { label = "rate", kind = "param", param_id = "mutation_rate" },
      { label = "prob", kind = "param", param_id = "mutation_probability" },
      { label = "amount", kind = "param", param_id = "mutation_amount" },
      { label = "act", kind = "action", hint = "run", run = function() runs = runs + 1 end },
      { label = "act 2", kind = "action", hint = "run", run = function() end },
    }) do
      if row.label ~= gone then rows[#rows + 1] = row end
    end
    return rows
  end })
  show_page("IO")
  enc(2, 1); redraw()
  assert_equal(current_row(S).label, "prob")
  local amount = params:get("mutation_amount")
  gone = "prob"
  local asked = 0
  local real_request = request_redraw
  request_redraw = function() asked = asked + 1; return real_request() end
  enc(3, 1)
  request_redraw = real_request
  assert_equal(current_row(S).label, "amount", "the cursor on the row in its place")
  assert_equal(params:get("mutation_amount"), amount, "E3 edited nothing")
  assert_true(asked > 0, "a redraw is asked for")
  enc(3, 1)
  assert_equal(params:get("mutation_amount"), amount, "nor a second E3 before that draw")
  redraw()
  enc(3, 1)
  assert_true(params:get("mutation_amount") > amount, "the next E3, on the row now shown, edits it")
  -- K3 the same: the cursor's row goes, the action in its place does not run
  gone = nil
  redraw(); enc(2, 2); redraw()
  assert_equal(current_row(S).label, "act 2")
  gone = "act 2"
  tap(3)
  assert_equal(runs, 0, "K3 ran nothing")
  assert_equal(current_row(S).label, "act", "the cursor on the row in its place")
  redraw()
  tap(3)
  assert_equal(runs, 1, "the next K3, on the row now shown, runs it")
  redraw()
  assert_screen_layout(context, "IO after the cursor's row went")
end)

test("ALT+E3 on a rig row that has gone only moves the cursor", function()
  local context, S = loaded()
  local gone = false
  S.register_io_section({ name = "remote", title = "remote", rows = function()
    local rows = { { label = "grid port", kind = "rig", key = "remote_grid_port" } }
    if not gone then rows[#rows + 1] = { label = "arc port", kind = "rig", key = "remote_arc_port" } end
    return rows
  end })
  show_page("IO")
  enc(2, 1); redraw()
  assert_equal(current_row(S).key, "remote_arc_port")
  local rig = S.lib.io_rig
  gone = true
  local asked = 0
  local real_request = request_redraw
  request_redraw = function() asked = asked + 1; return real_request() end
  key(1, 1); enc(3, 1); key(1, 0)
  request_redraw = real_request
  assert_equal(current_row(S).key, "remote_grid_port", "the cursor on the row in its place")
  assert_equal(rig.get("remote_grid_port"), 0, "ALT+E3 stepped nothing")
  assert_true(asked > 0, "a redraw is asked for")
  redraw()
  key(1, 1); enc(3, 1); key(1, 0)
  assert_equal(rig.get("remote_grid_port"), 1, "after the draw ALT+E3 steps it")
  assert_screen_layout(context, "IO after a rig row went")
end)

test("leaving IO ends a pinned view", function()
  local context, S = loaded()
  plain_section(S, "voice", 8)
  S.register_io_section({ name = "crow", title = "crow", rows = function()
    return { { kind = "status", text = "no crow connected" } }
  end })
  plain_section(S, "tape", 6)
  show_page("IO")
  S.lib.pages_io.show_section("crow"); redraw()
  assert_equal(hint_text(context), "E2:row E3:back")
  show_page("SETUP"); show_page("IO")
  assert_equal(hint_text(context), "E2:row E3:value K2:section", "the view is back on the cursor's row")
  assert_true(screen_shows(context, current_row(S).label), "which shows")
end)

-- go_to_row (#707): three sections; the middle one has a param row, a
-- status row (not selectable), a rig row, an action row and a second rig
-- row of the first's key; the others have rows of identities the middle
-- one also has (a param) or lacks (a rig key)
local function reach_sections(S)
  local runs = { count = 0 }
  S.register_io_section({ name = "top", title = "top", rows = function()
    return {
      { label = "top rate", kind = "param", param_id = "mutation_rate" },
      { label = "top faders", kind = "rig", key = "faders_port" },
    }
  end })
  S.register_io_section({ name = "middle", title = "middle", rows = function()
    return {
      { label = "rate", kind = "param", param_id = "mutation_rate" },
      { kind = "status", text = "a note" },
      { label = "e16 a", kind = "rig", key = "e16_port" },
      { label = "act", kind = "action", hint = "act", id = "act", run = function() runs.count = runs.count + 1 end },
      { label = "e16 b", kind = "rig", key = "e16_port" },
    }
  end })
  plain_section(S, "bottom", 4)
  return runs
end

test("go_to_row puts the cursor on a row found by its identity", function()
  local _, S = loaded()
  reach_sections(S)
  show_page("IO")
  local io = S.lib.pages_io
  assert_equal(current_row(S).label, "top rate", "the page starts at its top")
  local row = io.go_to_row("probe", "middle", { key = "e16_port" })
  assert_equal(row.label, "e16 a", "the row returned, the first of the two of that key")
  assert_equal(current_row(S).label, "e16 a", "the cursor on it, past the status row")
  assert_equal(current_row(S).section, "middle")
  -- from the last row of the last section, back up
  io.show_section("bottom"); enc(2, 10)
  assert_equal(current_row(S).label, "bottom 4", "on the page's last row")
  row = io.go_to_row("probe", "middle", { key = "e16_port" })
  assert_equal(row.label, "e16 a", "the first of the two, not the nearer second")
  assert_equal(current_row(S).label, "e16 a")
  -- each identity: a param (one another section also has), an id
  io.show_section("bottom"); enc(2, 10)
  row = io.go_to_row("probe", "middle", { param_id = "mutation_rate" })
  assert_equal(row.label, "rate", "the middle section's param row, not the top's")
  assert_equal(current_row(S).label, "rate")
  row = io.go_to_row("probe", "middle", { id = "act" })
  assert_equal(row.label, "act", "a row found by its id")
  assert_equal(current_row(S).label, "act")
  -- the cursor already on the row
  row = io.go_to_row("probe", "middle", { id = "act" })
  assert_equal(current_row(S).label, "act", "stays")
end)

test("go_to_row raises, naming who asked and what was missing", function()
  local _, S = loaded()
  reach_sections(S)
  show_page("IO")
  local io, rig = S.lib.pages_io, S.lib.io_rig
  enc(2, 1)
  local cursor, rate = S.io_cursor, params:get("mutation_rate")
  local function raises(section, match, expected)
    local ok, problem = pcall(io.go_to_row, "probe", section, match)
    assert_true(not ok, expected .. " raises")
    assert_equal(tostring(problem), expected)
    assert_equal(S.io_cursor, cursor, expected .. ": the cursor where it was")
  end
  raises("nowhere", { key = "e16_port" }, "probe layout: no row key e16_port in nowhere")
  raises("middle", { id = "gone" }, "probe layout: no row id gone in middle")
  raises("middle", { key = "faders_port" }, "probe layout: no row key faders_port in middle")
  assert_equal(rig.get("e16_port"), rig.RIG.specs.e16_port.default, "no rig setting changed")
  assert_equal(rig.get("faders_port"), rig.RIG.specs.faders_port.default)
  assert_equal(params:get("mutation_rate"), rate, "no param changed")
  -- a match naming no identity, or two
  local malformed = "probe layout: a match names one of param_id, key or id"
  local ok_none, none = pcall(io.go_to_row, "probe", "middle", {})
  assert_true(not ok_none, "a match with no identity raises")
  assert_equal(tostring(none), malformed)
  local ok_two, two = pcall(io.go_to_row, "probe", "middle", { key = "e16_port", id = "act" })
  assert_true(not ok_two, "nor two")
  assert_equal(tostring(two), malformed)
  assert_equal(S.io_cursor, cursor, "a malformed match moves nothing")
  -- an E2 that does not land
  local real_enc = enc
  enc = function() end
  local ok, problem = pcall(io.go_to_row, "probe", "middle", { id = "act" })
  enc = real_enc
  assert_true(not ok, "a cursor that did not reach raises")
  assert_equal(tostring(problem), "probe layout: the cursor did not reach id act")
end)

-- What is in the way: another page shown, a detail list open over IO, ALT
-- held. Each raises before anything moves: the cursor, the selected
-- voice, the params and the rig settings as they were
test("go_to_row refuses to move when the page, a list or ALT is in the way", function()
  local _, S = loaded()
  S.register_io_section({ name = "top", title = "top", rows = function()
    return {
      { label = "cc 1", kind = "detail", text = function() return "ch 3" end, fields = {
        { label = "port", kind = "rig", key = "faders_port" } } },
      { label = "rate", kind = "param", param_id = "mutation_rate" },
    }
  end })
  S.register_io_section({ name = "middle", title = "middle", rows = function()
    return { { label = "e16", kind = "rig", key = "e16_port" } }
  end })
  local io, rig = S.lib.pages_io, S.lib.io_rig
  local function unchanged(what, cursor, voice, rate)
    assert_equal(S.io_cursor, cursor, what .. ": the cursor where it was")
    assert_equal(S.selected_voice, voice, what .. ": the selected voice kept")
    assert_equal(params:get("mutation_rate"), rate, what .. ": the param kept")
    assert_equal(rig.get("e16_port"), rig.RIG.specs.e16_port.default, what .. ": the rig settings kept")
    assert_equal(rig.get("faders_port"), rig.RIG.specs.faders_port.default)
  end
  local function refused(what, expected)
    local cursor, voice, rate = S.io_cursor, S.selected_voice, params:get("mutation_rate")
    local ok, problem = pcall(io.go_to_row, "probe", "middle", { key = "e16_port" })
    assert_true(not ok, what .. " raises")
    assert_equal(tostring(problem), expected)
    unchanged(what, cursor, voice, rate)
  end
  show_page("SETUP")
  refused("another page", "probe layout: the IO page is not shown")
  show_page("IO")
  tap(3)
  assert_true(S.lib.ui_modal.top() ~= nil, "the detail list is open")
  refused("a detail list", "probe layout: a detail list is open")
  assert_true(S.lib.ui_modal.top() ~= nil, "and it stays open")
  tap(2)
  assert_equal(S.lib.ui_modal.top(), nil, "closed by its own K2")
  -- another owner's list over the page: E2 would go to it
  local other_turns = 0
  local other = { name = "PROBE", draw = function() end, enc = function() other_turns = other_turns + 1 end }
  other.close = function() S.lib.ui_modal.pop(other) end
  S.lib.ui_modal.push(other)
  refused("another owner's list", "probe layout: a list is open over the page")
  assert_equal(S.lib.ui_modal.top(), other, "that list is still open")
  assert_equal(other_turns, 0, "and no E2 went to it")
  S.lib.ui_modal.pop(other)
  key(1, 1)
  assert_true(S.alt_held, "ALT held")
  refused("ALT", "probe layout: ALT is held")
  key(1, 0)
  local row = io.go_to_row("probe", "middle", { key = "e16_port" })
  assert_equal(row.label, "e16", "with nothing in the way it reaches the row")
end)

test("go_to_row turns nothing and presses nothing", function()
  local _, S = loaded()
  local runs = reach_sections(S)
  show_page("IO")
  local io, rig = S.lib.pages_io, S.lib.io_rig
  local rate = params:get("mutation_rate")
  io.go_to_row("probe", "middle", { key = "e16_port" })
  assert_equal(rig.get("e16_port"), rig.RIG.specs.e16_port.default, "the rig row's setting kept")
  io.go_to_row("probe", "middle", { param_id = "mutation_rate" })
  assert_equal(params:get("mutation_rate"), rate, "the param row's param kept")
  io.go_to_row("probe", "middle", { id = "act" })
  assert_equal(runs.count, 0, "no K3 action ran")
  assert_equal(S.lib.ui_modal.top(), nil, "and nothing opened")
end)


-- The page's hint row is cut to the screen when it is too long (draw_hints),
-- so a row's hint word that does not fit loses its end: in every layout
-- state, on every row E2 reaches from where it leaves the cursor, the
-- hints, with ALT up and down, fit as they are (ui_header.hint_fits)
test("no layout state's hint row is cut by the page", function()
  local first = load_strata(); finish_startup(first)
  local count = #local_value("S").registry.pages[10].layout_states
  assert_true(count > 20, "the registered sections' states: " .. count)
  local cut = {}
  for index = 1, count do
    local context = load_strata(); finish_startup(context)
    local S = local_value("S")
    show_page("IO")
    local state = S.registry.pages[10].layout_states[index]
    state.setup(context)
    for _ = 1, 200 do
      for _, alt in ipairs({false, true}) do
        local text = S.registry.pages[10].hints(alt)
        if type(text) == "string" and not S.lib.ui_header.hint_fits(text) then
          cut[#cut + 1] = tostring(state.name) .. (alt and " (ALT)" or "") .. ": " .. text
        end
      end
      local before = S.io_cursor
      enc(2, 1)
      if S.io_cursor == before then break end
    end
  end
  assert_equal(#cut, 0, "hint rows cut: " .. table.concat(cut, "; "))
end)

-- A registered invariant's check, by its name (nil while it holds)
local function invariant(S, name)
  for _, record in ipairs(S.registry.invariants) do
    if record.name == name then return record.fn() end
  end
  error("no " .. name .. " invariant")
end

-- One section with a detail row, the cursor on it
local function with_detail(S)
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    return {
      { label = "cc 1", kind = "detail", text = function() return "ch 3" end, fields = {
        { label = "port", kind = "rig", key = "faders_port" } } },
    }
  end })
  show_page("IO")
end

-- 3.9 (#902): the detail list is open exactly while its owner is on the
-- modal stack (the top one, or beneath SEQ's step editor, which a grid can
-- push over any owner)
test("the io detail invariant: the detail is open exactly while its owner is on the stack", function()
  local _, S = loaded()
  with_detail(S)
  assert_equal(invariant(S, "io detail"), nil, "closed, its owner not pushed")
  tap(3)
  local owner = S.lib.ui_modal.top()
  assert_true(owner ~= nil, "K3 opens the detail")
  assert_equal(invariant(S, "io detail"), nil, "open, its owner on top")
  S.lib.pages_seq.open_step_editor(1, 1, 1)
  assert_equal(invariant(S, "io detail"), nil, "open beneath SEQ's step editor")
  S.lib.pages_seq.close_step_editor(1)
  h.allow_broken_invariants("the test breaks the io detail invariant on purpose")
  S.lib.ui_modal.pop(owner)
  local problem = invariant(S, "io detail") or ""
  assert_true(problem:find("open but the modal owner", 1, true), "open with its owner off the stack is reported: " .. problem)
  S.lib.ui_modal.push(owner)
  assert_equal(invariant(S, "io detail"), nil, "back on the stack")
  tap(2)
  assert_equal(S.lib.ui_modal.top(), nil, "K2 closes it")
  assert_equal(invariant(S, "io detail"), nil, "closed by K2")
  S.lib.ui_modal.push(owner)
  problem = invariant(S, "io detail") or ""
  assert_true(problem:find("closed but its owner", 1, true), "closed with its owner on the stack is reported: " .. problem)
  S.lib.ui_modal.pop(owner)
end)

-- #899: no page change happens under a modal owner, so IO's leave closes
-- no detail: E1 under the open detail leaves the page and the list as they
-- are, and the page's leave, run as a page change would, keeps the list.
-- Only E1, MOD's K3 (a page key) and a layout state change the page
test("IO's leave closes no detail: a page change cannot happen under an owner", function()
  local context, S = loaded()
  with_detail(S)
  tap(3)
  local owner = S.lib.ui_modal.top()
  assert_true(owner ~= nil, "K3 opens the detail")
  enc(1, -1); enc(1, 1); enc(1, -3)
  assert_equal(S.ui_page, S.constants.UI_PAGES.index.IO, "E1 under the detail changes no page")
  assert_equal(S.lib.ui_modal.top(), owner, "and the detail stays open")
  S.registry.pages[S.constants.UI_PAGES.index.IO].leave()
  assert_equal(S.lib.ui_modal.top(), owner, "IO's leave closes no detail")
  tap(2)
  assert_equal(S.lib.ui_modal.top(), nil, "K2 closes it")
  redraw()
  assert_screen_layout(context, "IO after its detail closed")
  -- every file that names the function, a call or a bare reference (an
  -- alias such as local f = S.lib.ui_keys.set_ui_page), comments and
  -- strings blanked
  local callers = {}
  for _, source in ipairs(h.read_lua_sources()) do
    if source.path ~= "lib/ui/keys.lua" and h.sync_check.sanitize_lua(source.text):find("%f[%w_]set_ui_page%f[^%w_]") then
      callers[#callers + 1] = source.path
    end
  end
  table.sort(callers)
  assert_equal(table.concat(callers, " "), "lib/io/wtape.lua lib/pages/lfo.lua strata.lua",
    "set_ui_page's callers: E1, MOD's K3 (show_lfo) and W/ tape's layout state")
end)

-- The texts drawn at x on a row, left-aligned, joined by a space
local function texts_at(context, x, y)
  local found = {}
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == x and entry.y == y and entry.align == "left" then found[#found + 1] = entry.text end
  end
  return table.concat(found, " ")
end

-- Whether the cursor's mark is drawn on the row at y: at the row indent,
-- where the row's label is when it has no mark (#973, as SCENES' >)
local function marked_at(context, S, y)
  return texts_at(context, S.lib.pages_io.IO_PAGE.row_indent, y) == S.lib.pages_io.IO_PAGE.unseen_mark
end

local function row_y(context, label)
  local entry = text_entry(context, label)
  return entry and entry.y
end

-- #902: the draw that first shows the cursor on a row it fell to (its own
-- row went) marks that row, so the player sees the cursor moved before E3
-- or K3 acts there; since #973 the next draw keeps the mark (re-based: it
-- had none), and the mark sits where the label was
test("IO marks the row its cursor is on when that row is unseen", function()
  local context, S = loaded()
  local gone = nil
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    local rows = {}
    for _, row in ipairs({
      { label = "rate", kind = "param", param_id = "mutation_rate" },
      { label = "prob", kind = "param", param_id = "mutation_probability" },
      { label = "amount", kind = "param", param_id = "mutation_amount" },
    }) do
      if row.label ~= gone then rows[#rows + 1] = row end
    end
    return rows
  end })
  local mark = S.lib.pages_io.IO_PAGE.unseen_mark
  assert_equal(mark, ">", "the mark")
  show_page("IO")
  enc(2, 1); redraw()
  assert_equal(current_row(S).label, "prob")
  assert_true(not marked_at(context, S, row_y(context, "prob")), "a row in view has no mark")
  -- the row goes; the next draw shows the cursor on the row in its place
  gone = "prob"
  redraw()
  assert_equal(current_row(S).label, "amount", "the cursor on the row in its place")
  assert_true(marked_at(context, S, row_y(context, "amount")), "that row is marked")
  assert_screen_layout(context, "IO marking the cursor's unseen row")
  redraw()
  assert_true(marked_at(context, S, row_y(context, "amount")), "the next draw keeps the mark (#973)")
  -- E3 before the draw: it only moves the cursor, and the draw marks the row
  gone = nil; redraw(); enc(2, -1); redraw()
  assert_equal(current_row(S).label, "prob")
  gone = "prob"
  local amount = params:get("mutation_amount")
  enc(3, 1)
  assert_equal(params:get("mutation_amount"), amount, "E3 edited nothing")
  redraw()
  assert_true(marked_at(context, S, row_y(context, "amount")), "the draw after E3 marks the row")
  -- under a pinned view too (show_section pins it; a cursor set from
  -- outside is taken where it is)
  gone = nil
  S.lib.pages_io.show_section("voice")
  S.io_cursor = 3
  redraw()
  assert_equal(current_row(S).label, "prob")
  gone = "prob"
  redraw()
  assert_equal(current_row(S).label, "amount")
  assert_true(marked_at(context, S, row_y(context, "amount")), "marked in the pinned view")
  assert_screen_layout(context, "IO marking the cursor's unseen row in a pinned view")
end)


-- #973: three rows, the middle one under the cursor, then taken away: the
-- cursor falls to "amount" and the first draw shows it. Returns the
-- context, S and a function that brings the row back
local function cursor_fell()
  local context, S = loaded()
  local gone = nil
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    local rows = {}
    for _, row in ipairs({
      { label = "rate", kind = "param", param_id = "mutation_rate" },
      { label = "prob", kind = "param", param_id = "mutation_probability" },
      { label = "amount", kind = "param", param_id = "mutation_amount" },
      { label = "act", kind = "action", hint = "run", run = function() end },
    }) do
      if row.label ~= gone then rows[#rows + 1] = row end
    end
    return rows
  end })
  show_page("IO")
  enc(2, 1); redraw()
  gone = "prob"
  redraw()
  assert_equal(current_row(S).label, "amount", "the cursor fell to the row in its place")
  return context, S
end

-- #973: the mark says the cursor moved by itself, so it stays through
-- every draw until the player acts on the page: E2, E3, K2, K3, ALT+E2,
-- ALT+E3 or a page change each end it
test("IO's mark for a cursor that moved by itself stays until the player's next key or encoder on the page", function()
  local acts = {
    { name = "E2", act = function() enc(2, -1) end },
    { name = "E3", act = function() enc(3, 1) end },
    { name = "K2", act = function() tap(2) end },
    { name = "K3", act = function() tap(3) end },
    { name = "ALT+E2", act = function() key(1, 1); enc(2, 1); key(1, 0) end },
    { name = "ALT+E3", act = function() key(1, 1); enc(3, 1); key(1, 0) end },
    { name = "a page change", act = function() show_page("MAIN"); show_page("IO") end },
  }
  for _, case in ipairs(acts) do
    local context, S = cursor_fell()
    local y = row_y(context, "amount")
    assert_true(marked_at(context, S, y), case.name .. ": the first draw marks the row")
    redraw(); redraw()
    next_frame(context)
    redraw()
    assert_true(marked_at(context, S, row_y(context, "amount")), case.name .. ": every other draw keeps it")
    local amount = params:get("mutation_amount")
    case.act()
    redraw()
    local still = false
    for _, entry in ipairs(context.screen.texts) do
      if entry.align == "left" and entry.text == S.lib.pages_io.IO_PAGE.unseen_mark then still = true end
    end
    assert_true(not still, case.name .. " ends the mark")
    if case.name == "E3" then
      assert_true(params:get("mutation_amount") > amount, "E3 on the marked row edits it, as on any row shown")
    end
  end
  -- E3 or K3 while the row is not yet shown (no draw since the fall) only
  -- asks for that draw, so the mark stays for the draw to show
  local context, S = loaded()
  local gone = nil
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    local rows = {}
    for _, label in ipairs({ "rate", "prob", "amount" }) do
      if label ~= gone then rows[#rows + 1] = { label = label, kind = "param", param_id = "mutation_" ..
        ({ rate = "rate", prob = "probability", amount = "amount" })[label] } end
    end
    return rows
  end })
  show_page("IO")
  enc(2, 1); redraw()
  gone = "prob"
  enc(3, 1); tap(3)
  redraw()
  assert_true(marked_at(context, S, row_y(context, "amount")), "E3 and K3 before the draw keep the mark")
end)

-- #973: the marked row's label moves right by the mark's width, as SCENES'
-- > moves the scene's name (SCENES_PAGE.mark_width), so > and the label
-- never touch; the other rows keep theirs at the row indent
test("the marked row's label moves by the mark's width", function()
  local context, S = cursor_fell()
  local page = S.lib.pages_io.IO_PAGE
  assert_equal(page.mark_width, 5, "> and a space")
  local y = row_y(context, "amount")
  assert_true(marked_at(context, S, y), "the mark at the row indent")
  assert_equal(text_entry(context, "amount").x, page.row_indent + page.mark_width, "the label after it")
  assert_equal(text_entry(context, "rate").x, page.row_indent, "another row's label where it was")
  assert_true(screen.text_extents(page.unseen_mark) < page.mark_width, "the mark leaves a gap before the label")
  assert_screen_layout(context, "IO, a cursor that moved by itself")
  enc(2, 1); redraw()
  assert_equal(text_entry(context, "amount").x, page.row_indent, "unmarked: the label back at the row indent")
end)

-- #973: the io view invariant: a cursor that fell and is not yet shown
-- (unseen) is always one that moved by itself (moved), so the draw that
-- shows it marks it
test("the io view invariant names an unseen cursor without its mark", function()
  local context, S = cursor_fell()
  assert_equal(invariant(S, "io view"), nil, "marked after the fall")
  local view
  local leave = S.registry.pages[S.constants.UI_PAGES.index.IO].leave
  for index = 1, math.huge do
    local name, value = debug.getupvalue(leave, index)
    if not name then break end
    if name == "view" then view = value end
  end
  assert_true(type(view) == "table", "the view table")
  assert_equal(view.moved, true, "moved by itself")
  assert_equal(view.unseen, false, "and shown")
  h.allow_broken_invariants("the test breaks the io view invariant on purpose")
  view.unseen, view.moved = true, false
  local problem = invariant(S, "io view") or ""
  assert_true(problem:find("unseen", 1, true) ~= nil, "an unseen cursor without its mark is reported: " .. problem)
  view.moved = true
  assert_equal(invariant(S, "io view"), nil, "unseen and marked holds")
  redraw()
  -- leaving the page before the draw keeps the mark for the draw on return
  view.unseen = true
  show_page("MAIN")
  assert_equal(view.moved, true, "a page change before the row was shown keeps the mark")
  assert_equal(invariant(S, "io view"), nil)
  show_page("IO"); redraw()
  assert_true(marked_at(context, S, row_y(context, "amount")), "shown, marked, on return")
end)


-- 5c review, finding 1: ALT+E2 is the player's act. The rows of a voice
-- section name the selected voice's params, so a voice change takes the
-- cursor's param away; the cursor stays at its place on the new voice's
-- row there, and no mark says it moved by itself
local function per_voice_section(S)
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    local voice = S.selected_voice
    return {
      { label = "jf", kind = "param", param_id = "v" .. voice .. "_out_jf" },
      { label = "w/ syn", kind = "param", param_id = "v" .. voice .. "_out_wsyn" },
      { label = "er-301", kind = "param", param_id = "v" .. voice .. "_out_er301" },
    }
  end })
end

test("ALT+E2 on a voice's row moves the cursor to the new voice's row with no mark", function()
  local context, S = loaded()
  per_voice_section(S)
  show_page("IO")
  enc(2, 1); redraw()
  assert_equal(current_row(S).param_id, "v" .. S.selected_voice .. "_out_wsyn")
  local before = S.selected_voice
  key(1, 1); enc(2, 1); key(1, 0)
  assert_equal(S.selected_voice, before + 1, "ALT+E2 selected the next voice")
  redraw()
  assert_equal(current_row(S).param_id, "v" .. S.selected_voice .. "_out_wsyn", "the same place, the new voice's row")
  assert_true(not marked_at(context, S, row_y(context, "w/ syn")), "no mark: the player moved it")
  assert_equal(text_entry(context, "w/ syn").x, S.lib.pages_io.IO_PAGE.row_indent, "the label where it always is")
  enc(3, 1)
  assert_equal(params:get("v" .. S.selected_voice .. "_out_wsyn"), 1, "E3 acts at once: nothing waits for a draw")
end)

-- 5c review, finding 2: an E3 refused on a fallen row no draw has shown,
-- then ALT+E2 before the draw: the row is still unseen, so it keeps its
-- mark for that draw (the io view invariant holds)
test("ALT+E2 after a refused E3 keeps the unseen row's mark for the draw", function()
  local context, S = loaded()
  local gone = nil
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    local rows = {}
    for _, row in ipairs({
      { label = "rate", kind = "param", param_id = "mutation_rate" },
      { label = "prob", kind = "param", param_id = "mutation_probability" },
      { label = "amount", kind = "param", param_id = "mutation_amount" },
    }) do
      if row.label ~= gone then rows[#rows + 1] = row end
    end
    return rows
  end })
  show_page("IO")
  enc(2, 1); redraw()
  gone = "prob"
  local amount = params:get("mutation_amount")
  enc(3, 1)
  assert_equal(params:get("mutation_amount"), amount, "E3 refused: the row is unseen")
  key(1, 1); enc(2, 1); key(1, 0)
  assert_equal(invariant(S, "io view"), nil, "unseen and still marked")
  redraw()
  assert_equal(current_row(S).label, "amount")
  assert_true(marked_at(context, S, row_y(context, "amount")), "the draw shows the row marked")
end)


-- 5c re-review: ALT+E2 follows the cursor's row before it re-places it.
-- Rows that came or went since the last draw are judged first: the cursor's
-- own row gone is a fall the player is shown (marked, E3 refused until the
-- draw); a row gone above it leaves the cursor on its own row
local function voice_section_with(S, state)
  S.register_io_section({ name = "voice", title = "voice", rows = function()
    local voice = S.selected_voice
    local rows = {}
    if not state.above_gone then rows[#rows + 1] = { label = "above", kind = "param", param_id = "mutation_rate" } end
    for _, field in ipairs({ "jf", "wsyn", "er301" }) do
      if not (state.own_gone and field == "wsyn") then
        rows[#rows + 1] = { label = field, kind = "param", param_id = "v" .. voice .. "_out_" .. field }
      end
    end
    return rows
  end })
end

test("ALT+E2 after the cursor's row went is a fall the player is shown", function()
  local context, S = loaded()
  local state = {}
  voice_section_with(S, state)
  show_page("IO")
  enc(2, 2); redraw()
  assert_equal(current_row(S).param_id, "v" .. S.selected_voice .. "_out_wsyn")
  state.own_gone = true
  key(1, 1); enc(2, 1); key(1, 0)
  local voice = S.selected_voice
  assert_equal(current_row(S).param_id, "v" .. voice .. "_out_er301", "the row in its place")
  enc(3, 1)
  assert_equal(params:get("v" .. voice .. "_out_er301"), 0, "E3 refused: no draw has shown the row")
  assert_equal(invariant(S, "io view"), nil)
  redraw()
  assert_true(marked_at(context, S, row_y(context, "er301")), "the draw marks it")
end)

test("ALT+E2 after a row above the cursor went keeps the cursor on its own row", function()
  local context, S = loaded()
  local state = {}
  voice_section_with(S, state)
  show_page("IO")
  enc(2, 2); redraw()
  assert_equal(current_row(S).param_id, "v" .. S.selected_voice .. "_out_wsyn")
  state.above_gone = true
  key(1, 1); enc(2, 1); key(1, 0)
  local voice = S.selected_voice
  assert_equal(current_row(S).param_id, "v" .. voice .. "_out_wsyn", "the new voice's row in its own row's place")
  redraw()
  assert_true(not marked_at(context, S, row_y(context, "wsyn")), "no fall: no mark")
  enc(3, 1)
  assert_equal(params:get("v" .. voice .. "_out_wsyn"), 1, "E3 edits it")
end)

end
