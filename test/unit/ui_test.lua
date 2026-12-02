-- test/unit/ui_test.lua
-- The shared UI: page selection (E1), keys and the norns menu, the frame
-- clock and redraws (lib/ui/)
-- Run alone: lua test/run.lua ui

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, find_upvalue, local_value = h.load_strata, h.find_upvalue, h.local_value
local next_frame, finish_startup, wake_buffer_clock = h.next_frame, h.finish_startup, h.wake_buffer_clock
local deep_copy, PAGE_TITLES, show_page = h.deep_copy, h.PAGE_TITLES, h.show_page
local count_screen_draws, screen_shows = h.count_screen_draws, h.screen_shows
local assert_drawn_on_next_frame, tap = h.assert_drawn_on_next_frame, h.tap

test("E1 steps one page per detent: no acceleration, 4 ticks per page", function()
  local context = load_strata()
  local encoders = context.encoders
  assert_equal(encoders.accel[1], false, "E1 acceleration off")
  assert_equal(encoders.sens[1], 4, "E1 needs 4 ticks per page")
  assert_equal(encoders.accel[2], true, "E2 keeps norns' default acceleration")
  assert_equal(encoders.accel[3], true, "E3 keeps norns' default acceleration")
  -- a fast turn (1 ms between ticks) of 4 ticks moves exactly one page
  for _ = 1, 4 do encoders.deliver(1, 1, 0.001) end
  assert_equal(local_value("ui_page"), 2, "fast E1 turn does not skip pages")
  for _ = 1, 3 do encoders.deliver(1, 1, 0.001) end
  assert_equal(local_value("ui_page"), 2, "three ticks are not yet a page")
  encoders.deliver(1, 1, 0.001)
  assert_equal(local_value("ui_page"), 3, "the fourth tick is")
  for _ = 1, 8 do encoders.deliver(1, -1, 0.001) end
  assert_equal(local_value("ui_page"), 1, "eight ticks back return two pages")
end)

test("every encoder, key and arc control is safe on every page; the arc button acts only through arc_button", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  context.grid.plug(1, 16, 16)
  for page = 1, #PAGE_TITLES do
    show_page(page)
    for _, n in ipairs({ 2, 3 }) do
      enc(n, 1); enc(n, -1)
      assert_equal(local_value("ui_page"), page, "E" .. n .. " stays on " .. PAGE_TITLES[page])
    end
    for n = 1, 3 do key(n, 1); key(n, 0) end
    -- BUFFER's K2 opened the file selector, which holds the keys (#985)
    if local_value("BUFFER_PAGE").file_selector_open then context.fileselect.close() end
    for ring = 1, 4 do context.arc.turn(1, ring, 5); context.arc.turn(1, ring, -5) end
    arc_redraw()
    -- the button check covers only pages without arc_button (all but MAIN
    -- today): there it leaves voices and locks alone
    if not local_value("S").registry.pages[page].arc_button then
      local locked = deep_copy(local_value("locked"))
      local active = {}
      for voice_idx, voice in ipairs(local_value("voices")) do active[voice_idx] = voice.active end
      context.arc.push(1, 1, 1); context.arc.push(1, 1, 0)
      for voice_idx, voice in ipairs(local_value("voices")) do
        assert_equal(voice.active, active[voice_idx], "arc button leaves voices alone on " .. PAGE_TITLES[page])
        assert_equal(local_value("locked")[voice_idx], locked[voice_idx], "arc button leaves lock alone on " .. PAGE_TITLES[page])
      end
    end
  end
  -- SETUP: arc rings do nothing
  show_page("SETUP")
  local density = params:get("master_density")
  context.arc.turn(1, 1, 40)
  assert_equal(params:get("master_density"), density, "arc ring 1 does not change density on SETUP")
end)

test("the frame clock draws the screen and arc at 15 fps, only when asked (#11)", function()
  local context = load_strata(); finish_startup(context)
  local arc_hardware = context.arc.plug(1)
  local pages = local_value("UI_PAGES")
  assert_equal(pages.FRAMES_PER_SECOND, 15, "one named frame rate")
  local frame_clock = pages.frame_clock
  assert_true(context.clock.threads[frame_clock] ~= nil, "init starts the frame clock")
  next_frame(context)
  local sleeps = context.clock.sleep_log
  assert_equal(sleeps[#sleeps].id, frame_clock)
  assert_near(sleeps[#sleeps].amount, 1 / 15, 1e-9, "a frame every 1/15 s")
  -- nothing changed since the last frame: nothing is drawn
  local counter = count_screen_draws()
  local arc_refreshes = arc_hardware.refresh_count
  next_frame(context)
  counter.restore()
  assert_equal(counter.screen, 0, "an idle frame leaves the screen alone")
  assert_equal(arc_hardware.refresh_count, arc_refreshes, "and the arc")
  -- steps of a running LFO and the drift of a synth voice's grain pitch
  -- show nowhere
  params:set("strata_lfo1_depth", 50); params:set("strata_lfo1", 1)
  next_frame(context)
  counter = count_screen_draws()
  context.clock.advance_until(local_value("S").lfo_clock)
  local drift_metro = local_value("drift_metro")
  drift_metro.event()
  next_frame(context)
  counter.restore()
  assert_equal(counter.screen, 0, "LFO steps and grain pitch drift ask for no redraw")
  -- a drifting buffer position shows on MAIN
  params:set("v1_source", 2)
  next_frame(context)
  counter = count_screen_draws()
  drift_metro.event()
  next_frame(context)
  counter.restore()
  assert_equal(counter.screen, 1, "a buffer voice's drifting position redraws")
  -- norns' own redraw() (e.g. as its menu closes) still draws the page
  context.screen.texts = {}
  redraw()
  assert_true(screen_shows(context, "MAIN"), "redraw() draws the current page at once")
  cleanup()
  assert_equal(context.clock.threads[frame_clock], nil, "cleanup cancels the frame clock")
end)

test("a drifting buffer position redraws only for the selected voice (#49)", function()
  local context = load_strata(); finish_startup(context)
  local arc_hardware = context.arc.plug(1)
  local voices = local_value("voices")
  assert_true(voices[2].active, "voice 2 runs")
  params:set("v2_source", 3)  -- voice 2 drifts its buffer position; voice 1 (selected) is a synth
  params:set("v2_buf_pos", 0.5)  -- away from the ends, so every drift step moves it
  local drift_metro = local_value("drift_metro")
  for page = 1, #PAGE_TITLES do
    show_page(page)
    next_frame(context)
    local counter = count_screen_draws()
    local arc_refreshes = arc_hardware.refresh_count
    local position = params:get("v2_buf_pos")
    drift_metro.event()
    next_frame(context)
    counter.restore()
    assert_true(params:get("v2_buf_pos") ~= position, "voice 2's position drifted")
    -- the LFO page draws every frame anyway
    if PAGE_TITLES[page] ~= "LFO" then
      assert_equal(counter.screen, 0, PAGE_TITLES[page] .. ": an unselected voice's drift draws nothing")
    end
    assert_equal(arc_hardware.refresh_count, arc_refreshes, PAGE_TITLES[page] .. ": nor the arc")
  end
  -- selected, its drift shows on MAIN and the BUFFER page's arc ring
  show_page("MAIN"); enc(2, 1)
  assert_equal(local_value("selected_voice"), 2)
  next_frame(context)
  local counter = count_screen_draws()
  drift_metro.event()
  next_frame(context)
  counter.restore()
  assert_equal(counter.screen, 1, "the selected voice's drift redraws")
end)

test("a draw that fails prints the error and the frame clock keeps drawing (#11)", function()
  local context = load_strata(); finish_startup(context)
  local arc_hardware = context.arc.plug(1)
  next_frame(context)
  local frame_clock = local_value("UI_PAGES").frame_clock
  local real_redraw, real_arc_redraw = redraw, arc_redraw
  local screen_draws = 0
  redraw = function() error("screen draw failed") end
  arc_redraw = function() error("arc draw failed") end
  request_redraw()
  context.printed = {}
  next_frame(context)
  redraw = function() screen_draws = screen_draws + 1; real_redraw() end
  arc_redraw = real_arc_redraw
  assert_true(context.clock.threads[frame_clock] ~= nil, "the frame clock survives the failed draws")
  local output = table.concat(context.printed, "\n")
  assert_true(output:find("screen draw failed", 1, true), "the screen error is printed")
  assert_true(output:find("arc draw failed", 1, true), "the arc error is printed")
  assert_true(output:find("stack traceback", 1, true), "with a traceback")
  -- the failed frame cleared its flags: nothing is retried until asked
  local arc_refreshes = arc_hardware.refresh_count
  next_frame(context)
  assert_equal(screen_draws, 0, "a failed frame is not retried on its own")
  request_redraw()
  next_frame(context)
  redraw = real_redraw
  assert_equal(screen_draws, 1, "the next request draws the screen again")
  assert_equal(arc_hardware.refresh_count, arc_refreshes + 1, "and the arc")
  local claimed = context.take_script_errors()  -- the printed errors this test raises (#473)
  assert_equal(#claimed, 2, "the screen's and the arc's failures, once each")
  assert_true(claimed[1]:find("strata: frame draw failed: ", 1, true) == 1 and claimed[1]:find("screen draw failed", 1, true),
    "the screen's first: " .. claimed[1])
  assert_true(claimed[2]:find("arc draw failed", 1, true), "then the arc's: " .. claimed[2])
end)

-- The one helper every contained clock step uses (frame, playheads, LFOs,
-- glide, mutation): an xpcall with draw_error_report, a failure printed
-- once per message for its key, a success forgetting it (#517)
test("contained_call prints a failure once per message and key, and again after a success", function()
  local context = load_strata()
  local contained_call = local_value("S").lib.ui_frame.contained_call
  local errors = {}
  local function failing(message) error(message) end
  local function reports(text)
    local count = 0
    for _, line in ipairs(context.printed) do
      if line:find("strata: probe failed: ", 1, true) == 1 and line:find(text, 1, true) then count = count + 1 end
    end
    return count
  end
  context.printed = {}
  assert_equal(contained_call(errors, "a", "probe", failing, "boom"), false, "a failure returns false")
  assert_equal(contained_call(errors, "a", "probe", failing, "boom"), false)
  assert_equal(reports("boom"), 1, "the same message prints once")
  assert_true(context.printed[1]:find("stack traceback", 1, true), "with its traceback")
  contained_call(errors, "b", "probe", failing, "boom")
  assert_equal(reports("boom"), 2, "another key prints its own")
  contained_call(errors, "a", "probe", failing, "bang")
  assert_equal(reports("bang"), 1, "a new message prints at once")
  local sum
  assert_equal(contained_call(errors, "a", "probe", function(x, y) sum = x + y end, 2, 3), true, "a success returns true")
  assert_equal(sum, 5, "the arguments reach the function")
  assert_equal(errors.a, nil, "and the key's message is forgotten")
  contained_call(errors, "a", "probe", failing, "bang")
  assert_equal(reports("bang"), 2, "so the same message prints again")
  assert_equal(errors.b ~= nil, true, "another key keeps its own")
  h.claim_script_errors(context, 4, "strata: probe failed: ", "bang")  -- the four it caused (#473)
end)

-- The lines context.printed holds that contain `text`
local function lines_printed(context, text)
  local count = 0
  for _, line in ipairs(context.printed) do
    if line:find(text, 1, true) then count = count + 1 end
  end
  return count
end

-- A page's animates() runs inside the frame's containment: an error there
-- counts as false, prints once, and the frame clock keeps drawing (#320)
test("an animates() that fails prints once, counts as false, and the frame clock keeps drawing (#320)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  show_page("SEQ")
  local record = S.registry.pages[S.ui_page]
  local frame_clock = S.constants.UI_PAGES.frame_clock
  local real_animates = record.animates
  record.animates = function() error("animates boom") end
  context.printed = {}
  context.clock.run_for(0.2)
  local counter = count_screen_draws()
  context.clock.run_for(1)
  assert_true(context.clock.threads[frame_clock] ~= nil, "the frame clock survives the failing animates()")
  assert_equal(lines_printed(context, "animates boom"), 1, "the error prints once in a second of frames")
  assert_equal(counter.screen, 0, "a failing animates() counts as false: nothing draws unasked")
  request_redraw(); next_frame(context)
  assert_equal(counter.screen, 1, "a request still draws")
  record.animates = function() return true end
  context.clock.run_for(0.1)  -- half a frame past the last one, so a second holds 15 whole frames
  counter.screen = 0
  context.clock.run_for(1)
  counter.restore()
  record.animates = real_animates
  assert_equal(counter.screen, 15, "animates() true again draws every frame")
  h.claim_script_errors(context, 1, "strata: page animates failed: ", "animates boom")  -- the one it caused (#473)
end)

-- The frame clock's body is contained too: nothing in a frame ends it (#320)
test("a frame that fails outside its draws prints once and the frame clock keeps running (#320)", function()
  local context = load_strata(); finish_startup(context)
  local frame_clock = local_value("UI_PAGES").frame_clock
  local real_draw_frame = draw_frame
  draw_frame = function() error("frame boom") end
  context.printed = {}
  context.clock.run_for(1)
  draw_frame = real_draw_frame
  assert_true(context.clock.threads[frame_clock] ~= nil, "the frame clock survives")
  assert_equal(lines_printed(context, "frame boom"), 1, "the error prints once in a second of frames")
  local counter = count_screen_draws()
  request_redraw(); next_frame(context)
  counter.restore()
  assert_equal(counter.screen, 1, "the next request draws")
  h.claim_script_errors(context, 1, "strata: frame failed: ", "frame boom")  -- the one it caused (#473)
end)

-- A page draw that fails still finishes the frame: the header of the page
-- that is shown, "draw error" on the hint row, and screen.update(), so the
-- keys never act on a page the screen does not show (#424)
test("a page draw that fails still shows its page: the title, draw error on the hint row, an update (#424)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local pages = S.constants.UI_PAGES
  show_page("FX")
  next_frame(context)
  local lfo = S.registry.pages[pages.index.LFO]
  local real_draw = lfo.draw
  lfo.draw = function()
    screen.move(0, 30); screen.text("half drawn")
    error("lfo draw failed")
  end
  local updates = 0
  local real_update = context.screen.update
  context.screen.update = function() updates = updates + 1 end
  context.printed = {}
  enc(1, 1)  -- FX to LFO
  context.clock.run_for(1)
  assert_equal(S.ui_page, pages.index.LFO, "the keys act on LFO")
  assert_true(updates >= 1, "the frame is pushed to the screen")
  local title
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == 0 and entry.y == 8 then title = entry.text end
  end
  assert_equal(title, "LFO", "the header names the page that is shown")
  assert_equal(h.hint_text(context), "draw error", "the hint row says the draw failed")
  assert_true(h.texts_on_row(context, h.HINT_ROW_Y)[1].level >= 7, "the draw error has readable contrast")
  assert_true(not screen_shows(context, "half drawn"), "the half-drawn body is cleared")
  h.assert_screen_layout(context, "LFO after a failed draw")
  assert_equal(lines_printed(context, "lfo draw failed"), 1, "the error prints once")
  assert_true(context.printed[1]:find("stack traceback", 1, true) ~= nil, "with its traceback")
  -- the draw back, the page draws as before
  lfo.draw = real_draw
  request_redraw(); next_frame(context)
  context.screen.update = real_update
  assert_true(h.hint_text(context) ~= "draw error", "a good draw shows the page's hints again")
  h.claim_script_errors(context, 1, "strata: page draw failed: ", "lfo draw failed")  -- the one it caused (#473)
end)

-- A page whose hints() fails gives the same frame as a failing draw: the
-- page's title, "draw error" on the hint row, an update (#424)
test("a page whose hints() fails shows the draw error frame, and later redraws work (#424)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local pages = S.constants.UI_PAGES
  show_page("FX")
  next_frame(context)
  local fx = S.registry.pages[pages.index.FX]
  local real_hints = fx.hints
  fx.hints = function() error("fx hints failed") end
  local updates = 0
  local real_update = context.screen.update
  context.screen.update = function() updates = updates + 1 end
  context.printed = {}
  request_redraw(); next_frame(context)
  assert_equal(updates, 1, "the frame is pushed to the screen")
  local title
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == 0 and entry.y == 8 then title = entry.text end
  end
  assert_equal(title, "FX", "the header names the page that is shown")
  assert_equal(h.hint_text(context), "draw error", "the hint row says the draw failed")
  assert_equal(lines_printed(context, "fx hints failed"), 1, "the error prints once")
  h.assert_screen_layout(context, "FX after failed hints")
  fx.hints = real_hints
  request_redraw(); next_frame(context)
  context.screen.update = real_update
  assert_equal(updates, 2, "the next redraw is pushed too")
  assert_equal(h.hint_text(context), real_hints(false), "and shows the page's hints again")
  h.claim_script_errors(context, 1, "strata: page draw failed: ", "fx hints failed")  -- the one it caused (#473)
end)

-- The menu watch's wrapper (lib/ui/menu_watch.lua) never lets a failure
-- stop the menu opening or the close hooks running (#425)
test("the menu opening forgets held keys even with the forget_held_keys global gone (#425)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  key(2, 1); key(1, 1)
  local real_forget = forget_held_keys
  forget_held_keys = nil
  local opened, open_error = pcall(_menu.set_mode, true)
  forget_held_keys = real_forget
  assert_true(opened, "the menu opens without raising: " .. tostring(open_error))
  assert_equal(_menu.mode, true, "the menu is open")
  assert_true(not S.alt_held, "ALT is forgotten")
  assert_true(next(S.key_press_page) == nil, "and so is the held K2")
  _menu.set_mode(false)
end)

test("a failing ALT-release hook does not stop the menu opening (#425)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  S.register_alt_release(function() error("alt release boom") end)
  key(1, 1)
  context.printed = {}
  local opened, open_error = pcall(_menu.set_mode, true)
  assert_true(opened, "the menu opens without raising: " .. tostring(open_error))
  assert_equal(_menu.mode, true, "the menu is open")
  assert_true(not S.alt_held, "ALT is forgotten")
  assert_equal(lines_printed(context, "alt release boom"), 1, "the failure prints one line")
  _menu.set_mode(false)
  h.claim_script_errors(context, 1, "strata: forgetting held keys failed: ", "alt release boom")  -- the one it caused (#473)
end)

test("a set_mode(false) that raises still runs the menu-close hooks, then raises (#425)", function()
  local closes, fail_close = 0, false
  local context = load_strata({ before_init = function()
    local_value("S").register_menu_close(function() closes = closes + 1 end)
    -- norns' set_mode(false) ends with the script's redraw(): one that raises
    local norns_set_mode = _menu.set_mode
    _menu.set_mode = function(mode)
      norns_set_mode(mode)
      if mode == false and fail_close then error("redraw failed as the menu closed") end
    end
  end })
  finish_startup(context)
  _menu.set_mode(true)
  fail_close = true
  local closed, close_error = pcall(_menu.set_mode, false)
  fail_close = false
  assert_true(not closed, "norns' error still reaches its caller")
  assert_true(tostring(close_error):find("redraw failed as the menu closed", 1, true) ~= nil,
    "the error is norns' own: " .. tostring(close_error))
  assert_equal(_menu.mode, false, "the menu is closed")
  assert_equal(closes, 1, "the close hooks ran")
end)

-- norns can route keys, encoders and redraw() to the script before init
-- (a K1 tap while the engine loads): they do nothing until init's first
-- start step sets S.started (#426)
test("redraw, enc and key before init raise nothing and change nothing (#426)", function()
  local failures, drawn = {}, nil
  load_strata({ before_init = function(context)
    local calls = {
      { "redraw()", function() redraw() end },
      { "enc(1, 1)", function() enc(1, 1) end },
      { "enc(2, 1)", function() enc(2, 1) end },
      { "enc(3, 1)", function() enc(3, 1) end },
      { "key(1, 1)", function() key(1, 1) end },
      { "key(3, 1)", function() key(3, 1) end },
      { "key(3, 0)", function() key(3, 0) end },
    }
    for _, call in ipairs(calls) do
      local ok, err = pcall(call[2])
      if not ok then table.insert(failures, call[1] .. ": " .. tostring(err)) end
    end
    drawn = #context.screen.texts
  end })
  local S = local_value("S")
  assert_equal(table.concat(failures, "; "), "", "nothing raised before init")
  assert_equal(drawn, 0, "redraw() drew nothing before init")
  assert_equal(S.selected_voice, 1, "E2 before init selected no voice")
  assert_equal(S.ui_page, 1, "E1 before init changed no page")
  assert_true(not S.alt_held, "K1 before init held no ALT")
  assert_true(next(S.key_press_page) == nil, "no key is held")
  assert_true(S.started, "init's first start step sets S.started")
  enc(2, 1)
  assert_equal(S.selected_voice, 2, "after init E2 selects a voice")
end)

-- fit_text cuts a character at a time and stops when a pass removed
-- nothing, so a text it cannot shorten never loops (#514)
test("fit_text stops when a pass removes nothing (#514)", function()
  local context = load_strata()
  local fit_text = local_value("S").lib.ui_text.fit_text
  local real_extents = context.screen.text_extents
  local measures = 0
  context.screen.text_extents = function()
    measures = measures + 1
    if measures > 100 then error("fit_text kept measuring") end
    return 1000, 8  -- never fits
  end
  local bytes_cut, only_continuation = pcall(fit_text, "\128\129\130", 10)
  local bytes_measures = measures
  measures = 0
  local mixed_cut, mixed = pcall(fit_text, "\128\129ab", 10)
  context.screen.text_extents = real_extents
  assert_true(bytes_cut, "continuation bytes only: " .. tostring(only_continuation))
  assert_equal(only_continuation, "\128\129\130", "a text it cannot shorten comes back as it is")
  assert_true(bytes_measures <= 2, "measured " .. bytes_measures .. " times")
  assert_true(mixed_cut, "continuation bytes, then characters: " .. tostring(mixed))
  assert_equal(mixed, "\128\129", "the characters come off, then it stops")
  assert_equal(fit_text("abcdef", 10), "ab", "a text that can fit is cut to fit, as before")
end)

-- #1377: a norns measures a text's ink (its advances less the last
-- glyph's blank column, no trailing space), so fit_text keeps a text only
-- while its ink ends a pixel before max_width: the gap the layout means,
-- on a device and on the stubs alike (test/fixtures/device-screen.lua)
test("fit_text leaves a pixel before max_width, as a norns measures (#1377)", function()
  load_strata()
  local fit_text = local_value("S").lib.ui_text.fit_text
  local device = dofile(h.repo_root .. "/test/fixtures/device-screen.lua")
  for _, measured in ipairs(device.texts) do
    local text, ink = measured[1], measured[2]
    if ink > 0 then
      assert_equal(fit_text(text, ink + 1), text, "'" .. text .. "' fits with a pixel to spare")
      assert_true(fit_text(text, ink) ~= text, "'" .. text .. "' is cut where its ink would reach max_width")
    end
  end
  -- MAIN's resonator on its synth source (#1377): 38 px of room keep RESONATO, 37 cut it
  assert_equal(fit_text("RESONATOR", 38), "RESONATO", "RESONATO's ink (37) ends a pixel before 38")
  assert_equal(fit_text("RESONATOR", 37), "RESONAT", "and is cut at 37")
  assert_equal(fit_text("ab ", screen.text_extents("ab") + 1), "ab ", "a trailing space adds no ink")
end)

-- #1377: text_extents leaves out a text's last blank column and its outer
-- spaces, so a text drawn after another is placed by advance: where the
-- next glyph starts, measured from the device's own widths
test("advance is where the next glyph starts, spaces and the last blank column counted (#1377)", function()
  load_strata()
  local advance = local_value("S").lib.ui_text.advance
  local device = dofile(h.repo_root .. "/test/fixtures/device-screen.lua")
  local FIRST_GLYPH, BARS = 32, 3   -- "|" .. glyph .. "|": the first bar's advance (2) and the last's ink (1)
  for index, measured in ipairs(device.glyphs) do
    local character = string.char(FIRST_GLYPH + index - 1)
    assert_equal(advance(character), measured[3] - BARS, "'" .. character .. "' advances as a norns draws it")
  end
  assert_equal(advance(""), 0, "nothing advances nothing")
  assert_equal(advance("midi 1: "), h.text_width("midi 1: "), "a trailing space counts")
  assert_equal(advance(" [L]"), h.text_width(" [L]"), "a leading space counts")
  assert_equal(advance("ab") + screen.text_extents("cd"), screen.text_extents("abcd"),
    "a text drawn advance px on reads as one string with it")
end)

-- #1380: lines and outlines are filled one-pixel rects, which a norns and
-- the renders draw alike, covering the pixels the layout names; only the
-- polyline helper strokes, on half pixels with square caps
test("the drawing helpers fill lines and boxes where the layout means them (#1380)", function()
  local context = load_strata()
  local ui_text = local_value("S").lib.ui_text
  local stubs = h.stubs
  local function lit(where)
    local pixels = stubs.lit_pixels(context.screen)
    local count = 0
    for _ in pairs(pixels) do count = count + 1 end
    return pixels, count, where
  end
  screen.clear(); screen.level(5)
  ui_text.vline(62, 10, 52)
  local pixels, count = lit()
  assert_equal(count, 43, "MAIN's divider: rows 10 to 52")
  assert_equal(pixels["62,10"], 5, "in column 62 from row 10, at the level set")
  assert_true(pixels["62,52"] and not pixels["61,30"], "to row 52, in column 62 only")
  assert_equal(#context.screen.strokes, 0, "filled, never stroked")
  screen.clear()
  ui_text.hline(60, 123, 19)
  pixels, count = lit()
  assert_equal(count, 64, "BUFFER's wave line: columns 60 to 123")
  assert_true(pixels["60,19"] and pixels["123,19"] and not pixels["60,18"], "on row 19")
  screen.clear()
  ui_text.box(0, 9, 18, 9)
  pixels, count = lit()
  assert_equal(count, 2 * 18 + 2 * 7, "SCENES' cursor box: closed on four sides")
  for _, corner in ipairs({"0,9", "17,9", "0,17", "17,17"}) do assert_true(pixels[corner], "corner " .. corner) end
  assert_true(pixels["0,13"] and pixels["17,13"] and not pixels["1,13"], "its sides at 0 and 17, its inside dark")
  assert_true(not pixels["0,8"] and not pixels["0,18"], "nothing above row 9 or below row 17")
  screen.clear()
  ui_text.box(10, 13, 4, 4)
  pixels, count = lit()
  assert_equal(count, 12, "a SEQ cell: 4 by 4, its middle 2 by 2 dark")
  assert_true(pixels["10,13"] and pixels["13,16"] and not pixels["11,14"] and not pixels["14,13"], "x 10-13, y 13-16")
  -- two rects and one fill: the box and its inside drawn the other way
  -- round, which norns' cairo (the nonzero rule) leaves dark (#1380)
  local calls = context.screen.calls
  assert_equal(calls.rect, 2, "an outline is two rects"); assert_equal(calls.fill, 1, "and one fill")
  -- a box too thin for an inside is one filled rect: 1 by 5, 2 by 2 (#1380 review)
  screen.clear()
  ui_text.box(30, 20, 1, 5)
  pixels, count = lit()
  assert_equal(count, 5, "a 1 by 5 box: its five pixels")
  assert_true(pixels["30,20"] and pixels["30,24"] and not pixels["30,25"] and not pixels["31,20"], "x 30, y 20-24")
  assert_equal(context.screen.calls.rect, 1, "one rect")
  screen.clear()
  ui_text.box(40, 20, 2, 2)
  pixels, count = lit()
  assert_equal(count, 4, "a 2 by 2 box: all four pixels")
  assert_true(pixels["40,20"] and pixels["41,21"] and not pixels["42,20"], "x 40-41, y 20-21")
  assert_equal(context.screen.calls.rect, 1, "one rect")
  -- box_path adds a box to the path for one fill of many (a level's boxes)
  screen.clear()
  screen.level(3)
  ui_text.box_path(0, 0, 4, 4); ui_text.box_path(6, 0, 4, 4)
  assert_equal(context.screen.calls.fill, nil, "box_path fills nothing")
  screen.fill()
  pixels, count = lit()
  assert_equal(count, 24, "one fill lights both outlines")
  assert_true(pixels["0,0"] == 3 and pixels["9,3"] == 3 and not pixels["1,1"] and not pixels["7,2"], "insides dark")
  -- a polyline strokes through the pixels it names
  screen.clear()
  ui_text.polyline({{20, 15}, {21, 14}, {22, 14}, {23, 18}})
  assert_equal(#context.screen.strokes, 1, "one stroke")
  assert_equal(context.screen.lines[1].x1, 20.5, "on half pixels")
  pixels = lit()
  for _, point in ipairs({"20,15", "21,14", "22,14", "23,18"}) do assert_true(pixels[point], "through " .. point) end
  assert_equal(context.screen.cap, "butt", "the cap set back to norns' default")
end)

-- #551: norns' font draws printable ASCII only (norns.ttf has no glyph for
-- most accented letters), so a file name is drawn through printable
test("printable keeps printable ASCII, writes accented letters plainly and anything else as ? (#551)", function()
  load_strata()
  local printable = local_value("S").lib.ui_text.printable
  local ascii = {}
  for code = 32, 126 do ascii[#ascii + 1] = string.char(code) end
  ascii = table.concat(ascii)
  assert_equal(printable(ascii), ascii, "printable ASCII as it is")
  assert_equal(printable("café crème.wav"), "cafe creme.wav")
  assert_equal(printable("ñandú über"), "nandu uber")
  assert_equal(printable("ÀÉÎÕÜÇÑÝ àéîõüçñýÿ"), "AEIOUCNY aeioucnyy")
  assert_equal(printable("Æon straße Øresund œuvre"), "AEon strasse Oresund oeuvre", "letters written as two")
  assert_equal(printable("日本 pad.wav"), "?? pad.wav", "one ? per character the font lacks")
  assert_equal(printable("a\tb\127c"), "a?b?c", "control characters")
  assert_equal(printable("\200x\128y"), "?x?y", "bytes that are not UTF-8")
end)

-- #434: a change only the screen shows asks for the screen alone
test("a screen-only redraw request draws the screen on the next frame and never the arc (#434)", function()
  local context = load_strata(); finish_startup(context)
  local arc_hardware = context.arc.plug(1)
  next_frame(context)
  local counter = count_screen_draws()
  local refreshes = arc_hardware.refresh_count
  local_value("S").lib.ui_frame.request_screen_redraw()
  assert_equal(counter.screen, 0, "nothing draws before the frame")
  next_frame(context)
  counter.restore()
  assert_equal(counter.screen, 1, "the next frame draws the screen once")
  assert_equal(arc_hardware.refresh_count, refreshes, "and not the arc")
end)

-- alt-and-keys.md's list of the menu-close hooks names as many as are
-- registered (#428)
test("the alt-and-keys notes name every menu-close hook (#428)", function()
  load_strata()
  local S = local_value("S")
  local file = assert(io.open(h.repo_root .. "/docs/notes/lua/ui/alt-and-keys.md"))
  local text = file:read("*a"); file:close()
  local named
  for line in text:gmatch("[^\n]+") do
    local rest = line:match("The hooks today(.*)$")
    if rest then named = select(2, rest:gsub("`S%.lib%.[%w_]+%.[%w_]+`", "")) end
  end
  assert_true(named ~= nil, "the notes list the hooks")
  assert_equal(named, #S.registry.menu_close, "every registered hook is named")
end)

test("a draw that keeps failing prints its error once, until the error changes (#49)", function()
  local context = load_strata(); finish_startup(context)
  context.arc.plug(1)
  next_frame(context)
  local real_redraw, real_arc_redraw = redraw, arc_redraw
  local screen_message = "screen draw failed"
  redraw = function() error(screen_message) end
  arc_redraw = function() error("arc draw failed") end
  local function failures_printed(text)
    local count = 0
    for _, line in ipairs(context.printed) do
      if line:find(text, 1, true) then count = count + 1 end
    end
    return count
  end
  context.printed = {}
  for _ = 1, 15 do  -- a second of frames, each asked for
    request_redraw()
    next_frame(context)
  end
  assert_equal(failures_printed("screen draw failed"), 1, "a persistent screen error prints once")
  assert_equal(failures_printed("arc draw failed"), 1, "a persistent arc error prints once")
  screen_message = "another screen failure"
  request_redraw(); next_frame(context)
  request_redraw(); next_frame(context)
  assert_equal(failures_printed("another screen failure"), 1, "a new error prints, once")
  assert_equal(failures_printed("arc draw failed"), 1, "the arc's unchanged error stays quiet")
  -- after a good frame the same error is news again
  redraw = real_redraw
  request_redraw(); next_frame(context)
  redraw = function() error(screen_message) end
  request_redraw(); next_frame(context)
  assert_equal(failures_printed("another screen failure"), 2, "the error after a good frame prints")
  -- a non-string error is a new table on every frame: keyed by its message
  -- field, or by its type when it has none, it still prints once
  context.printed = {}
  redraw = function() error({ message = "table draw failure" }) end
  for _ = 1, 15 do request_redraw(); next_frame(context) end
  assert_equal(failures_printed("frame draw failed"), 1, "a table error with a message prints once")
  assert_equal(failures_printed("table draw failure"), 1, "and shows its message")
  redraw = function() error({}) end
  for _ = 1, 15 do request_redraw(); next_frame(context) end
  assert_equal(failures_printed("frame draw failed"), 2, "a table error without one prints once too")
  redraw, arc_redraw = real_redraw, real_arc_redraw
  -- every failure the test counted above, and no other: the screen's and
  -- the arc's, the new screen error twice, the two table errors (#473)
  local claimed = context.take_script_errors()
  assert_equal(#claimed, 6, "six printed failures")
  for _, line in ipairs(claimed) do
    assert_true(line:find("strata: frame draw failed: ", 1, true) == 1, "a frame draw failure: " .. line)
  end
end)

test("displayed changes from every source reach the screen and arc on the next frame (#11)", function()
  local context = load_strata()
  local arc_hardware = context.arc.plug(1)
  local grid_device = context.grid.plug(1, 16, 16)
  context.midi.plug(1, "keys")
  params:set("midi_note_off", 2)   -- release, before a key is down (a change releases held notes)
  local voices = local_value("voices")
  show_page("MAIN")

  assert_drawn_on_next_frame(context, arc_hardware, "the startup clock starting voice 2", function()
    context.clock.advance_until(STARTUP.clock)
  end)
  assert_true(voices[2].active, "the startup clock started voice 2")
  assert_drawn_on_next_frame(context, arc_hardware, "MIDI note", function()
    context.midi.send(1, { type = "note_on", ch = 1, note = 69, vel = 100 })
  end)
  assert_true(screen_shows(context, "440 Hz"), "MAIN shows the note's frequency")
  -- nothing shows the bend: a wheel's stream draws nothing (#49)
  next_frame(context)
  local bend_counter = count_screen_draws()
  local bend_arc_refreshes = arc_hardware.refresh_count
  context.midi.send(1, { type = "pitchbend", ch = 1, val = 12000 })
  next_frame(context)
  bend_counter.restore()
  assert_equal(bend_counter.screen, 0, "MIDI pitchbend draws no screen")
  assert_equal(arc_hardware.refresh_count, bend_arc_refreshes, "nor the arc")
  assert_drawn_on_next_frame(context, arc_hardware, "MIDI note on a stopped voice", function()
    context.midi.send(1, { type = "note_on", ch = 4, note = 40, vel = 100 })
  end)
  assert_true(voices[4].active, "the note started voice 4")
  assert_drawn_on_next_frame(context, arc_hardware, "MIDI note off stopping a voice", function()
    context.midi.send(1, { type = "note_off", ch = 4, note = 40, vel = 0 })
  end)
  assert_true(not voices[4].active, "the note off stopped voice 4")

  params:set("mutation_probability", 1)
  assert_drawn_on_next_frame(context, arc_hardware, "gentle_mutate", gentle_mutate)

  -- K3 on MAIN and the arc button: test/unit/pages_main_test.lua. toggle_lock's
  -- callers (keys, arc, grid) ask for redraws too: call it directly
  assert_drawn_on_next_frame(context, arc_hardware, "toggle_lock", function() toggle_lock(1) end)
  assert_true(local_value("locked")[1], "toggle_lock locked voice 1"); toggle_lock(1)
  assert_drawn_on_next_frame(context, arc_hardware, "grid voice button", function()
    context.grid.press(1, 14, 8, 1); context.grid.press(1, 14, 8, 0)  -- O5
  end)
  assert_true(voices[5].active, "the grid started voice 5")
  assert_drawn_on_next_frame(context, arc_hardware, "arc turn", function() context.arc.turn(1, 2, 8) end)
  assert_drawn_on_next_frame(context, arc_hardware, "E3", function() enc(3, 1) end)
  assert_drawn_on_next_frame(context, arc_hardware, "E1 page change", function() enc(1, 1) end)
  assert_true(screen_shows(context, PAGE_TITLES[2]), "E1 moved to the next page")

  -- the FX, LFO, BUFFER and SETUP parts are in each page's unit file
  -- ("... reach the screen and arc on the next frame (#11)")
end)

test("many arc turns and encoder steps within one frame draw the screen and the arc once (#11)", function()
  local context = load_strata(); finish_startup(context)
  local arc_hardware = context.arc.plug(1)
  show_page("MAIN")
  next_frame(context)
  local counter = count_screen_draws()
  local arc_refreshes = arc_hardware.refresh_count
  for _ = 1, 50 do
    for ring = 1, 4 do context.arc.turn(1, ring, 3) end
    enc(3, 1)
  end
  assert_equal(counter.screen, 0, "no draws between frames")
  assert_equal(arc_hardware.refresh_count, arc_refreshes, "no arc refreshes between frames")
  next_frame(context)
  assert_equal(counter.screen, 1, "one screen draw for the whole burst")
  assert_equal(arc_hardware.refresh_count, arc_refreshes + 1, "one arc redraw for the whole burst")
  next_frame(context)
  counter.restore()
  assert_equal(counter.screen, 1, "the next frame has nothing left to draw")
  assert_equal(arc_hardware.refresh_count, arc_refreshes + 1)
end)

test("the frame clock redraws a page while its animates() is true", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local record = S.registry.pages[S.ui_page]
  local animating = true
  record.animates = function() return animating end
  context.clock.run_for(0.2)
  local counter = count_screen_draws()
  context.clock.run_for(1)
  assert_equal(counter.screen, 15, "15 frames in 1 s draw it 15 times")
  animating = false
  counter.screen = 0
  context.clock.run_for(1)
  assert_equal(counter.screen, 0, "false draws nothing")
  counter.restore()
end)

test("LFO animates while an LFO runs and SEQ while the patterns play", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local pages = S.constants.UI_PAGES.index
  local function draws_in_a_second(page)
    S.lib.ui_keys.set_ui_page(page)
    context.clock.run_for(0.2)
    local counter = count_screen_draws()
    context.clock.run_for(1)
    counter.restore()
    return counter.screen
  end
  assert_equal(draws_in_a_second(pages.LFO), 0, "LFO with none running draws nothing (#423)")
  params:set("strata_lfo1", 1)
  assert_equal(draws_in_a_second(pages.LFO), 15, "LFO draws every frame while an LFO runs")
  params:set("strata_lfo1", 0)
  S.pattern_playing = false
  assert_equal(draws_in_a_second(pages.SEQ), 0, "SEQ stopped draws nothing")
  S.pattern_playing = true
  assert_equal(draws_in_a_second(pages.SEQ), 15, "SEQ playing draws every frame")
  S.pattern_playing = false
end)

-- 3.9 (#870): a flash's clock goes through the clock helper, so a flash
-- ended or replaced as its own wake is posted never cancels a clock whose
-- resume is on its way, and the old clock's wake clears nothing
test("the flash clock stopped as its wake is posted: no clock error, and nothing more happens", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local flash = S.lib.ui_flash
  local function assert_no_clock_error(what)
    local errors = context.clock.take_errors()
    assert_equal(#errors, 0, what .. ": no resume reaches a canceled clock" .. (errors[1] and (": " .. errors[1]) or ""))
  end
  -- ended (a nil text) at its wake: the old clock's wake asks for no
  -- redraw (a body that ran on would clear the slot and ask for one)
  header_flash("a")
  local real_request_redraw, wake_redraws = request_redraw, 0
  context.clock.advance_until(flash.slots.header.clock, function()
    header_flash(nil)
    request_redraw = function(...) wake_redraws = wake_redraws + 1; return real_request_redraw(...) end
  end)
  request_redraw = real_request_redraw
  assert_no_clock_error("a flash ended at its wake")
  assert_equal(wake_redraws, 0, "the ended flash's wake does nothing: no redraw asked for")
  assert_equal(flash.text("header"), nil, "the flash shows no text")
  assert_equal(flash.slots.header.clock, nil, "and has no clock")
  -- replaced at its wake: the new text stays its full length
  header_flash("b")
  context.clock.advance_until(flash.slots.header.clock, function() header_flash("c") end)
  assert_no_clock_error("a flash replaced at its wake")
  assert_equal(flash.text("header"), "c", "the old clock's wake leaves the new flash")
  assert_true(flash.slots.header.clock ~= nil, "with its own clock")
  assert_equal(#h.check_invariants(), 0, "every invariant holds")
  context.clock.run_for(S.constants.HEADER.flash_seconds + 0.01)
  assert_equal(flash.text("header"), nil, "the new flash ends at its own wake")
  assert_equal(flash.slots.header.clock, nil, "and its clock is gone")
  -- every slot's flash ended (cancel_all, which stops) as one wake is posted
  flash.start("hints", "hint", 1)
  context.clock.advance_until(flash.slots.hints.clock, function() flash.cancel_all() end)
  assert_no_clock_error("cancel_all at a wake")
  assert_equal(flash.text("hints"), nil, "no hints flash shows")
end)

-- 3.9 (#902): the key presses machine (lib/ui/keys.lua, set by key() in
-- strata.lua) as a table, per key (K2 here) on a page whose handlers are
-- probes (FX's record, its key, key_release, alt_key and alt_key_release
-- replaced by loggers on the fresh script each row loads; each logs
-- whether held_seconds answered inside it). The states read the script's
-- marks: S.key_press_page[2] and S.key_press_alt[2]
local KEYS_PAGE = "FX"

local function keys_probe(context)
  local S = local_value("S")
  show_page(KEYS_PAGE)
  context.log = {}
  local record = S.registry.pages[S.constants.UI_PAGES.index[KEYS_PAGE]]
  for _, name in ipairs({"key", "key_release", "alt_key", "alt_key_release"}) do
    record[name] = function(n)
      local held = S.lib.ui_keys.held_seconds(n)
      table.insert(context.log, name .. " " .. n .. (held and " held" or ""))
    end
  end
end

local function keys_log(context) return table.concat(context.log, ", ") end

-- After a loss (a page change, a push, forget_held_keys), the physical
-- key's release runs nothing on the page
local function then_release_runs_nothing(context)
  context.log = {}
  key(2, 0)
  assert_equal(keys_log(context), "", "the release after the loss runs nothing")
end

local function then_logged(expected)
  return function(context) assert_equal(keys_log(context), expected, "the page's handlers") end
end

local function back_on_the_page()
  local S = local_value("S")
  S.lib.ui_keys.set_ui_page(S.constants.UI_PAGES.index[KEYS_PAGE])
end

h.transition_table({
  name = "key presses",
  notes = {"docs/notes/lua/ui/alt-and-keys.md", "key presses"},
  states = {
    ["up"] = function(context) keys_probe(context) end,
    ["down plain"] = function(context) keys_probe(context); key(2, 1); context.log = {} end,
    ["down ALT"] = function(context) keys_probe(context); key(1, 1); key(2, 1); context.log = {} end,
  },
  events = {
    ["press"] = function() key(2, 1) end,
    ["ALT press"] = function() key(1, 1); key(2, 1) end,
    ["release"] = function() key(2, 0) end,
    ["page change"] = function()
      local S = local_value("S")
      S.lib.ui_keys.set_ui_page(S.constants.UI_PAGES.index.SETUP)
    end,
    ["modal push"] = function(context)
      context.owner = {name = "PROBE", draw = function() end}
      context.owner.close = function() local_value("S").lib.ui_modal.pop(context.owner) end
      local_value("S").lib.ui_modal.push(context.owner)
    end,
    ["forget_held_keys"] = function() forget_held_keys() end,
  },
  state_of = function()
    local S = local_value("S")
    if S.key_press_page[2] == nil then return "up" end
    return S.key_press_alt[2] and "down ALT" or "down plain"
  end,
  rows = {
    {"up", "press", "down plain", check = then_logged("key 2 held")},
    {"up", "ALT press", "down ALT", check = then_logged("alt_key 2 held")},
    {"up", "release", "up", check = then_logged("")},
    {"up", "page change", "up"},
    {"up", "modal push", "up"},
    {"up", "forget_held_keys", "up"},
    {"down plain", "press", "down plain", check = then_logged("key 2 held")},
    {"down plain", "ALT press", "down ALT", check = then_logged("alt_key 2 held")},
    {"down plain", "release", "up", check = then_logged("key_release 2 held")},
    {"down plain", "page change", "up", check = function(context)
      back_on_the_page()
      then_release_runs_nothing(context)
    end},
    {"down plain", "modal push", "up", check = function(context)
      local_value("S").lib.ui_modal.pop(context.owner)
      then_release_runs_nothing(context)
    end},
    {"down plain", "forget_held_keys", "up", check = then_release_runs_nothing},
    {"down ALT", "press", "down ALT", check = then_logged("alt_key 2 held")},
    {"down ALT", "ALT press", "down ALT", check = then_logged("alt_key 2 held")},
    {"down ALT", "release", "up", check = then_logged("alt_key_release 2 held")},
    {"down ALT", "page change", "up", check = function(context)
      assert_true(local_value("S").alt_held, "ALT stays held (K1 is still down)")
      back_on_the_page()
      then_release_runs_nothing(context)
    end},
    {"down ALT", "modal push", "up", check = function(context)
      local S = local_value("S")
      assert_true(S.alt_held, "ALT stays held")
      S.lib.ui_modal.pop(context.owner)
      then_release_runs_nothing(context)
    end},
    {"down ALT", "forget_held_keys", "up", check = function(context)
      assert_true(not local_value("S").alt_held, "ALT is forgotten too")
      then_release_runs_nothing(context)
    end},
  },
})

-- 3.9 (#989): a press mark names the page shown, so a set_ui_page that
-- kept a held key's mark (#234's fault) breaks the invariant in every test
test("the key presses invariant fails on a press mark of another page", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  show_page(KEYS_PAGE)
  key(2, 1)
  local invariant = h.registered_invariant("key presses")
  assert_equal(invariant.check(), nil, "K2 down on " .. KEYS_PAGE .. " holds")
  h.allow_broken_invariants("the test breaks the key presses invariant on purpose")
  local other = S.constants.UI_PAGES.index.SETUP
  S.key_press_page[2] = other
  local answer = invariant.check()
  local expected = "key 2 is held on page " .. other .. ", not the page shown, " .. S.ui_page
  assert_equal(answer, expected, "the invariant names the key and both pages")
  key(2, 0)
end)

end
