-- test/device/driver.lua
-- The device rig's hands inside matron: sent through matron's REPL
-- (tools/factory/repl.py's lines, or test/device/norns.py's lua_file) once
-- Strata is loaded, it returns its table and keeps it as the global `rig`.
-- Every function drives the script through its own entry points (enc,
-- key, params, toggle_voice) as a player's controls would, and reports
-- through one-line `rig: <kind> key=value ...` prints the runner reads.
-- Nothing here changes lib/; it reads the script's state table S, an
-- upvalue of the global redraw. test/unit/device_rig_test.lua runs it on
-- the stubs. See docs/notes/test-harness/device-rig.md.

local rig = {}

-- The script's state table: redraw's upvalue S, looked up at each call
-- (a reload of the script makes a new one), and kept as rig.S
function rig.state()
  rig.S = nil
  local index = 1
  while redraw do
    local name, value = debug.getupvalue(redraw, index)
    if not name then break end
    if name == "S" then
      rig.S = value
      break
    end
    index = index + 1
  end
  return rig.S
end

-- One report line: "rig: <kind> key=value ..." (keys sorted; a value's
-- spaces as underscores), printed and returned
function rig.report_line(kind, fields)
  local keys = {}
  for key in pairs(fields or {}) do keys[#keys + 1] = key end
  table.sort(keys)
  local words = {"rig:", kind}
  for _, key in ipairs(keys) do
    words[#words + 1] = key .. "=" .. tostring(fields[key]):gsub("%s", "_")
  end
  return table.concat(words, " ")
end

function rig.say(kind, fields)
  local line = rig.report_line(kind, fields)
  print(line)
  return line
end

local function voices() return rig.state().constants.NUM_VOICES end

-- Which voices run, "1" or "0" each, voice 1 first
function rig.running()
  local S = rig.state()
  local out = {}
  for voice = 1, voices() do out[voice] = S.voices[voice].active and "1" or "0" end
  return table.concat(out)
end

-- Start or stop every voice, as each voice's own K3 on MAIN does
function rig.start_all()
  local S = rig.state()
  for voice = 1, voices() do
    if not S.voices[voice].active then toggle_voice(voice) end
  end
end

function rig.stop_all()
  local S = rig.state()
  for voice = 1, voices() do
    if S.voices[voice].active then toggle_voice(voice) end
  end
end

-- Mute or unmute every voice (its mute param, as VOICE's row sets it)
function rig.mute_all(on)
  for voice = 1, voices() do params:set("v" .. voice .. "_mute", on and 1 or 0) end
end

-- The page shown, by its name
function rig.page()
  local S = rig.state()
  return S.constants.UI_PAGES[S.ui_page]
end

-- One status line: tier, page, running voices, the factory load's state
function rig.status()
  local S = rig.state()
  local factory = S.lib.factory
  return rig.say("status", {
    tier = S.performance and S.performance.tier or "none",
    slot_seconds = S.performance and S.performance.buffer_seconds or "none",
    page = rig.page(),
    running = rig.running(),
    first_run = factory and factory.first_run() or "none",
    loading = factory and tostring(factory.loading()) or "none",
    script = norns and norns.state and norns.state.name or "none",
  })
end

-- One scene line: the scene playing and its name, a fade running, the
-- scene sequencer (the tour) and the patterns
function rig.scene()
  local S = rig.state()
  local current = S.current_scene or 0
  return rig.say("scene", {
    scene = current,
    name = current > 0 and S.lib.scenes.name(current) or "none",
    fading = tostring(S.scene_transition_active == true),
    tour = tostring(S.scene_sequencer_enabled == true),
    patterns = tostring(S.pattern_playing == true),
    running = rig.running(),
  })
end

-- The header's and the hint row's flash texts ("none" when none shows)
function rig.flash()
  local S = rig.state()
  local flash = S.lib.ui_flash
  return rig.say("flash", {header = flash.text("header") or "none", hints = flash.text("hints") or "none"})
end

-- Controls, through the script's own handlers
function rig.turn(n, d) enc(n, d) end

function rig.press(n)
  key(n, 1)
  key(n, 0)
end

-- K1 held for ALT around a press
function rig.alt_press(n)
  key(1, 1)
  key(n, 1)
  key(n, 0)
  key(1, 0)
end

-- To a page by its name, with E1 as a player turns it (false when it is
-- not reached within the pages' count of turns)
function rig.goto_page(name)
  local S = rig.state()
  local target = S.constants.UI_PAGES.index[name]
  if not target then return false end
  for _ = 1, #S.constants.UI_PAGES do
    if S.ui_page == target then return true end
    enc(1, target > S.ui_page and 1 or -1)
  end
  return S.ui_page == target
end

-- SETUP's cursor to the row labeled `label`, with E2 (from the top)
function rig.setup_goto(label)
  local S = rig.state()
  local rows = S.lib.pages_setup.setup_rows
  enc(2, -100)
  for _ = 1, #rows() do
    if rows()[S.setup_cursor].label == label then return true end
    enc(2, 1)
  end
  return rows()[S.setup_cursor].label == label
end

-- SCENES' cursor to place n (slots 1-16, then the fields), with E2
function rig.scenes_goto(n)
  local S = rig.state()
  for _ = 1, 40 do
    if S.cursors.scene == n then return true end
    enc(2, n > S.cursors.scene and 1 or -1)
  end
  return S.cursors.scene == n
end

-- SCENES' cursor to the field row of param id (SCENES shown): its place
-- follows the slots, in SCENES_FIELDS' order
function rig.scenes_goto_field(id)
  local S = rig.state()
  for index, field in ipairs(S.constants.SCENES_FIELDS) do
    if field == id then return rig.scenes_goto(S.constants.NUM_SCENES + index) end
  end
  return false
end

-- BUFFER's cursor to buffer n, with E2 (BUFFER shown)
function rig.buffer_goto(n)
  local S = rig.state()
  for _ = 1, 2 * S.constants.NUM_BUFFERS do
    if S.buffer_page.slot == n then return true end
    enc(2, n > S.buffer_page.slot and 1 or -1)
  end
  return S.buffer_page.slot == n
end

-- The header's and the hint row's flash texts watched a frame (1/60 s) at
-- a time for `seconds` in a clock of matron's, then one line: each change
-- with its time from the start ("0.02:header:saving_buf_8 ...")
function rig.watch_flash(seconds)
  return clock.run(function()
    local S = rig.state()
    local start, seen, last = util.time(), {}, {}
    while util.time() - start < seconds do
      for _, slot in ipairs({"header", "hints"}) do
        local text = S.lib.ui_flash.text(slot) or "none"
        if text ~= last[slot] then
          last[slot] = text
          seen[#seen + 1] = string.format("%.2f:%s:%s", util.time() - start, slot, text)
        end
      end
      clock.sleep(1 / 60)
    end
    rig.say("flashes", {seen = table.concat(seen, "|")})
  end)
end

-- matron's responsiveness measured in matron: a clock asking to wake every
-- 10 ms for `seconds`, then one line with its wakes and the longest wait
-- between two (an encoder turn or a key waits on the same event loop, so
-- it waits at most that long), free of the network's own delays
function rig.watch_gaps(seconds)
  return clock.run(function()
    local start = util.time()
    local last, longest, wakes, at = start, 0, 0, 0
    while util.time() - start < seconds do
      clock.sleep(0.01)
      local now = util.time()
      wakes = wakes + 1
      if now - last > longest then longest, at = now - last, last - start end
      last = now
    end
    rig.say("gaps", {wakes = wakes, max_ms = string.format("%.1f", longest * 1000),
      at_s = string.format("%.2f", at)})
  end)
end

-- A screenshot of the screen as the script last drew it, into the data
-- folder as <name>.png (the runner fetches and removes it by name)
function rig.shot(name)
  redraw()
  screen.export_screenshot(name)
  return rig.say("shot", {name = name})
end

-- JSON for plain data (test/render_pages.lua's encoder): tables with keys
-- 1..n are arrays, others objects with their keys sorted
function rig.encode_json(value)
  local kind = type(value)
  if kind == "nil" then return "null" end
  if kind == "boolean" then return tostring(value) end
  if kind == "number" then
    if value ~= value or value == math.huge or value == -math.huge then return "null" end
    if value == math.floor(value) and math.abs(value) < 2 ^ 53 then return string.format("%d", value) end
    return string.format("%.17g", value)
  end
  if kind == "string" then
    return '"' .. value:gsub('[%c"\\]', function(char)
      local named = {['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t"}
      return named[char] or string.format("\\u%04x", char:byte())
    end) .. '"'
  end
  local count = 0
  for _ in pairs(value) do count = count + 1 end
  local items = {}
  if count == #value then
    for index = 1, #value do items[index] = rig.encode_json(value[index]) end
    return "[" .. table.concat(items, ",") .. "]"
  end
  local keys = {}
  for key in pairs(value) do keys[#keys + 1] = tostring(key) end
  table.sort(keys)
  for _, key in ipairs(keys) do items[#items + 1] = rig.encode_json(key) .. ":" .. rig.encode_json(value[key]) end
  return "{" .. table.concat(items, ",") .. "}"
end

-- One redraw's draw calls, recorded as the stubs' screen records them
-- (test/norns_stubs.lua's make_screen) while the real screen draws: every
-- text with its place, alignment and level; every rect and line, filled
-- or stroked at the level in force when its path was painted. The table
-- is test/render_pages.lua's JSON form, so test/render_pages.py draws it
-- as the layout tests assume, beside the device's own screenshot of the
-- same frame
function rig.drawing(page, state)
  local real = {}
  local names = {"clear", "level", "move", "text", "text_right", "text_center", "line", "rect", "stroke", "fill",
    "line_cap"}
  for _, name in ipairs(names) do real[name] = screen[name] end
  local texts, rects, lines = {}, {}, {}
  -- every call in order with its arguments (the frame's call log: the
  -- runner replays it on the tree's screen stub, test/device/replay.lua)
  local calls = {}
  local function logged(name, fn)
    return function(...)
      calls[#calls + 1] = {name, ...}
      return fn(...)
    end
  end
  local x, y, level, first_line, first_rect = 0, 0, 15, 1, 1
  local function paint(filled)
    for index = first_line, #lines do lines[index].filled, lines[index].level = filled, level end
    for index = first_rect, #rects do rects[index].filled, rects[index].level = filled, level end
    first_line, first_rect = #lines + 1, #rects + 1
  end
  local function text_call(align, name)
    return function(str)
      texts[#texts + 1] = {x = x, y = y, text = str, align = align, level = level}
      return real[name](str)
    end
  end
  screen.clear = function()
    texts, rects, lines, first_line, first_rect = {}, {}, {}, 1, 1
    return real.clear()
  end
  screen.level = function(value) level = value; return real.level(value) end
  screen.move = function(to_x, to_y) x, y = to_x, to_y; return real.move(to_x, to_y) end
  screen.text, screen.text_right, screen.text_center =
    text_call("left", "text"), text_call("right", "text_right"), text_call("center", "text_center")
  screen.line = function(to_x, to_y)
    lines[#lines + 1] = {x1 = x, y1 = y, x2 = to_x, y2 = to_y, level = level}
    x, y = to_x, to_y
    return real.line(to_x, to_y)
  end
  screen.rect = function(rx, ry, w, h)
    rects[#rects + 1] = {x = rx, y = ry, w = w, h = h, level = level}
    return real.rect(rx, ry, w, h)
  end
  screen.stroke = function() paint(false); return real.stroke() end
  screen.fill = function() paint(true); return real.fill() end
  screen.line_cap = real.line_cap
  for _, name in ipairs(names) do screen[name] = logged(name, screen[name]) end
  local clear = screen.clear
  screen.clear = function(...)
    local result = clear(...)
    calls = {{"clear"}}
    return result
  end
  local ok, problem = pcall(redraw)
  for _, name in ipairs(names) do screen[name] = real[name] end
  if not ok then error(problem, 0) end
  return {page = page, state = state, width = 128, height = 64, texts = texts, rects = rects, lines = lines,
    calls = calls}
end

-- One frame captured: its draw calls as <name>.json and the device's
-- screenshot of the same frame as <name>.png, both in the data folder
-- (the runner fetches and removes each by name). With mark, a filled box
-- the calls do not hold is painted over the frame before the screenshot:
-- the comparison's own proof that it flags what the script did not draw
function rig.capture(name, state, mark)
  local drawing = rig.drawing(rig.page(), state or name)
  if mark then
    screen.level(15)
    screen.rect(100, 52, 6, 4)
    screen.fill()
    screen.update()
  end
  screen.export_screenshot(name)
  local file = assert(io.open(norns.state.data .. name .. ".json", "w"))
  file:write(rig.encode_json(drawing), "\n")
  file:close()
  return rig.say("capture", {name = name, texts = #drawing.texts, rects = #drawing.rects, lines = #drawing.lines})
end

-- The JACK DSP load (norns' menu readout) and xruns since the last read
-- (the counter is cleared by each read: the home screen reads it too, so
-- the rig stays on a script page)
function rig.audio()
  return rig.say("audio", {cpu = string.format("%.1f", _norns.audio_get_cpu_load()),
    xruns = _norns.audio_get_xrun_count()})
end

_G.rig = rig
return rig
