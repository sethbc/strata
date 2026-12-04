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

-- The rig reads private state by name; an unrecognized script leaves it unread.
local function upvalue(fn, wanted)
  if type(fn) ~= "function" then return nil end
  for index = 1, math.huge do
    local name, value = debug.getupvalue(fn, index)
    if not name or name == wanted then return value end
  end
end

-- Look up S at each call since a reload makes a new one.
function rig.state()
  rig.S = upvalue(redraw, "S")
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

-- The selected field and the scroll over the read-only rows are independent.
function rig.setup_position()
  local S = rig.state()
  local view = upvalue(redraw_setup, "setup_view")
  if not view then return nil end
  return {page = rig.page(), label = S.lib.pages_setup.setup_rows()[S.setup_cursor].label, tail = view.tail}
end

function rig.restore_setup_position(page, label, tail)
  if not rig.goto_page("SETUP") or not rig.setup_goto(label) then return false end
  if tail > 0 then enc(2, tail) end
  if not rig.goto_page(page) then return false end
  local position = rig.setup_position()
  return position and position.page == page and position.label == label and position.tail == tail
end

-- A normal load binds samples and prunes its live registry. Both offsets
-- need room without evicting any user entry, and a stored fixture path or
-- a take's private record must never be touched. Read all before loading.
local function sample_writer(samples)
  return upvalue(upvalue(samples.bind, "schedule_save"), "holder")
end

local function sample_registry(samples)
  return upvalue(samples.bind, "entries"), upvalue(samples.bind, "own"), sample_writer(samples)
end

-- Slot eight only. The initial check excludes every prior binding, even a
-- private take, before the step can clear anything. Subsequent checks may
-- see its own zero-offset file, including the primed reader's live binding.
function rig.late_reader_slot(path, fresh)
  local S = rig.state()
  local samples, slot = S.lib.samples, 8
  local entries, own, writer = sample_registry(samples)
  if not entries or not own or not writer then return nil, "sample registry unread" end
  if fresh and writer.save_clock then return nil, "sample settings are still being written" end
  local b = S.buffers[slot]
  local reusable = not fresh and b.path == path and b.sent_start == 0 and S.lib.buffers.status(slot) == "loaded"
  if #b.pending_saves > 0 or own[slot] or (not reusable and
      (S.lib.buffers.status(slot) ~= "empty" or samples.is_bound(slot))) then
    return nil, "slot 8 has other audio, sample settings or pending work"
  end
  for _, entry in ipairs(entries) do
    if entry.path == path then
      if fresh or entry.start ~= 0 then return nil, "fixture path already has a sample entry" end
      return slot
    end
  end
  if #entries >= samples.SAMPLES.max_files then return nil, "no room for the late reader's sample" end
  return slot
end

function rig.file_start_slot(path)
  local S = rig.state()
  local samples = S.lib.samples
  local entries, own, writer = sample_registry(samples)
  if not entries or not own or not writer then return nil, "sample registry unread" end
  if writer.save_clock then return nil, "sample settings are still being written" end
  if #entries + 2 > samples.SAMPLES.max_files then return nil, "sample registry lacks room for both offsets" end
  for _, entry in ipairs(entries) do
    if entry.path == path then return nil, "fixture path already has a sample entry" end
  end
  for slot = #S.buffers, 1, -1 do
    if S.lib.buffers.status(slot) == "empty" and #S.buffers[slot].pending_saves == 0
      and not samples.is_bound(slot) and not own[slot] then return slot end
  end
  return nil, "no empty slot free of sample settings and pending saves"
end

-- Matron evaluates one REPL line at a time. Only the call crosses that
-- boundary; the request, yields and terminal receipt share this coroutine.
local offset_observer
function rig.file_offset(slot, path, start, expected, token, timeout)
  local function reply(reading)
    print("rig-offset-" .. token .. " " .. rig.encode_json(reading))
  end
  if offset_observer then reply({error = "another offset trial is running"}); return end
  local observer = {slot = slot, path = path}
  offset_observer = observer
  observer.clock = clock.run(function()
    local S = rig.state()
    local b = S.buffers[slot]
    local before = b.loads_sent
    local began = util.time()
    local last, gap, wakes = began, 0, 0
    if start == 0 and before == expected and rig.file_start_slot(path) == slot then
      load_buffer(slot, path)
    elseif start > 0 and b.path == path and before == expected and S.lib.buffers.status(slot) == "loaded" then
      S.lib.buffers.set_start(slot, start)
    else
      offset_observer = nil
      reply({error = "slot changed before the offset action"})
      return
    end
    repeat
      clock.sleep(0.01)
      local now = util.time()
      gap, last, wakes = math.max(gap, now - last), now, wakes + 1
    until (b.loads_sent > before and S.lib.buffers.status(slot) == "loaded") or last - began >= timeout
    offset_observer = nil
    reply({before = before, sent = b.loads_sent, start = b.sent_start, seconds = b.seconds,
      state = S.lib.buffers.status(slot), elapsed = last - began, wakes = wakes, matron_gap_s = gap})
  end)
end

-- Only entries introduced by this step are eligible. A user edit or a
-- remaining binding keeps its record and is reported for recovery.
function rig.release_file_start_samples(path)
  local samples = rig.state().lib.samples
  local entries, prune = upvalue(samples.bind, "entries"), upvalue(samples.bind, "prune")
  local is_default, bound = upvalue(prune, "is_default"), upvalue(prune, "bound_anywhere")
  if not entries or not is_default or not bound then return false end
  for i = #entries, 1, -1 do
    local entry = entries[i]
    if entry.path == path then
      if bound(entry) or not is_default(entry.settings) then return false end
      table.remove(entries, i)
    end
  end
  return true
end

-- The host puts back the original side files after this receipt. Both
-- writers may still hold a debounced write, including the first bind on
-- a fresh device where no samples.data existed (#1453).
function rig.finish_file_start(slot, path, token, allow_clear)
  if offset_observer and offset_observer.slot == slot and offset_observer.path == path then
    if offset_observer.clock then clock.cancel(offset_observer.clock) end
    offset_observer = nil
  end
  clock.run(function()
    local S = rig.state()
    local writer = sample_writer(S.lib.samples)
    local cleared = allow_clear ~= false and S.buffers[slot].path == path
    if cleared then clear_buffer(slot) end
    local released = allow_clear == false or rig.release_file_start_samples(path)
    local deadline = util.time() + 8  -- finish before the host's 10 s report deadline
    while writer and (S.buffer_file.save_clock or writer.save_clock) and util.time() < deadline do
      clock.sleep(0.05)
    end
    local settled = writer and not writer.save_clock and not S.buffer_file.save_clock
    rig.say(token and ("offset-cleanup-" .. token) or "offset-cleanup",
      {slot = S.lib.buffers.status(slot), samples = tostring(settled and released),
       loads = S.buffers[slot].loads_sent, cleared = tostring(cleared)})
  end)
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
  local count, length, array = 0, #value, true
  for key in pairs(value) do
    count = count + 1
    array = array and type(key) == "number" and key >= 1 and key <= length and key == math.floor(key)
  end
  local items = {}
  if array and count == length then
    for index = 1, length do items[index] = rig.encode_json(value[index]) end
    return "[" .. table.concat(items, ",") .. "]"
  end
  local keys = {}
  for key in pairs(value) do keys[#keys + 1] = key end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for _, key in ipairs(keys) do
    items[#items + 1] = rig.encode_json(tostring(key)) .. ":" .. rig.encode_json(value[key])
  end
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

-- UI model inputs for an independent redraw under the stubs. Clocked
-- observations are read as the real frame consumes them. No screen metric,
-- calls, or pixels are inputs to the second draw.
local PIXEL_FIELDS = {"selected_voice", "main_field", "voices", "locked", "alt_held", "cursors",
  "current_scene", "scene_sequencer_enabled", "scene_sequencer_position", "scenes_page", "patterns", "pattern_playing",
  "seq_euclid", "buffers", "buffer_page", "fx_row", "selected_lfo", "lfo_field", "setup_cursor", "arc_connected",
  "performance_setting", "performance_start_setting", "scene_file", "buffer_file", "buffers_restored", "matrix"}

local PIXEL_READS = {
  ui_flash = {"text"}, scenes = {"shows_current", "playable"},
  sequencer = {"sounding_step", "play_state", "chain_place", "reset_armed", "failed_outputs"},
  conditions = {"fill"}, lfos = {"label", "phase", "value", "effective_depth", "has_stepped", "is_engine_run"},
  matrix = {"affects"}, input_level = {"levels"}, waveforms = {"peaks"}, slices = {"markers"},
  playheads = {"position", "spread", "record_head"}, record = {"state"}, buffers = {"saving"},
}

local function pixel_copy(value, active)
  if type(value) ~= "table" then
    local kind = type(value)
    if kind == "number" then
      if value == value and math.abs(value) < math.huge then return value end
    elseif kind == "boolean" or kind == "string" then
      return value
    end
    return nil
  end
  active = active or {}
  if active[value] then return nil end
  active[value] = true
  local copy = {}
  for key, item in pairs(value) do
    if type(key) == "number" or type(key) == "string" then copy[key] = pixel_copy(item, active) end
  end
  active[value] = nil
  return copy
end

function rig.pixel_params(prefix)
  local values = {}
  for _, param in ipairs(params.params) do
    if param.id and (not prefix or param.id:sub(1, #prefix) == prefix)
      and param.t ~= params.tSEPARATOR and param.t ~= params.tGROUP and param.t ~= params.tTRIGGER then
      values[param.id] = pixel_copy(params:get(param.id))
    end
  end
  return values
end

local function pixel_inputs(page)
  local S = rig.state()
  local values = {}
  for _, field in ipairs(PIXEL_FIELDS) do values[field] = pixel_copy(S[field]) end
  values.scenes = {}
  for slot, scene in ipairs(S.scenes) do values.scenes[slot] = {name = scene.name, populated = scene.populated} end
  local meter = S.lib.pages_buffer.meter
  return {version = 1, page = page, params = rig.pixel_params(), state = values, model = {},
    performance = pixel_copy(S.performance), meter = {peak = meter.peak, age = util.time() - meter.peak_at}}
end

local function pixel_reads(readings, observing)
  local S, undo = rig.state(), {}
  local function wrap(api, name, observed)
    local original = api[name]
    undo[#undo + 1] = function() api[name] = original end
    api[name] = function(...)
      local arguments = rig.encode_json({...})
      if observing then
        local a, b = original(...)
        observed[arguments] = {pixel_copy(a), pixel_copy(b)}
        return a, b
      end
      local result = assert(observed[arguments], "missing pixel input for " .. name .. arguments)
      return result[1], result[2]
    end
  end
  for module, names in pairs(PIXEL_READS) do
    for _, name in ipairs(names) do
      local key = module .. "." .. name
      if observing then readings[key] = {} end
      wrap(S.lib[module], name, readings[key] or {})
    end
  end
  return function()
    for _, restore in ipairs(undo) do restore() end
  end
end

function rig.pixel_drawing(page, state, inputs)
  local observing = inputs == nil
  inputs = inputs or pixel_inputs(page)
  local restore = pixel_reads(inputs.model, observing)
  local ok, drawing = pcall(rig.drawing, page, state)
  restore()
  if not ok then error(drawing, 0) end
  drawing.inputs = inputs
  return drawing
end

-- One frame captured: its draw calls as <name>.json and the device's
-- screenshot of the same frame as <name>.png, both in the data folder
-- (the runner fetches and removes each by name). With mark, a filled box
-- the calls do not hold is painted over the frame before the screenshot:
-- the comparison's own proof that it flags what the script did not draw
function rig.capture(name, state, mark, matched)
  local draw = matched and rig.pixel_drawing or rig.drawing
  local drawing = draw(rig.page(), state or name)
  -- On matron drawing is queued, while export reads the surface immediately.
  -- text_extents waits for the screen worker to finish the preceding commands.
  if mark then
    screen.text_extents("")
    screen.export_screenshot(name .. "-before")
    screen.level(15)
    screen.rect(100, 52, 6, 4)
    screen.fill()
    screen.update()
  end
  screen.text_extents("")
  screen.export_screenshot(name)
  local file = assert(io.open(norns.state.data .. name .. ".json", "w"))
  file:write(rig.encode_json(drawing), "\n")
  file:close()
  return rig.say("capture", {name = name, texts = #drawing.texts, rects = #drawing.rects, lines = #drawing.lines})
end

-- The JACK DSP load (norns' menu readout) and xruns since the last read
-- (the counter is cleared by each read: the home screen reads it too, so
-- the rig stays on a script page)
function rig.audio(fields)
  fields = fields or {}
  fields.cpu = string.format("%.1f", _norns.audio_get_cpu_load())
  fields.xruns = _norns.audio_get_xrun_count()
  return rig.say("audio", fields)
end

_G.rig = rig
return rig
