-- test/unit/notes_test.lua
-- The notes module (lib/notes.lua, S.lib.notes, design §2, §6.4): the pool
-- setting and notes.data, note_values, the allocator's six branches, release
-- and parking, stealing, the freeze reference, the voice-stop and
-- freeze-change hooks, the expression flush and the note cap.
-- Run alone: lua test/run.lua notes

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local load_strata, local_value, finish_startup = h.load_strata, h.local_value, h.finish_startup

local HIGH = {tier = "high", buffer_seconds = 60, max_grains = 128, history_seconds = 60, reason = "high: setting"}

local function notes_path(context) return context.data_dir .. "strata/notes.data" end

-- Write notes.data before init: a value in tab.save's layout, or text as it is
local function with_notes_file(case)
  return function(context)
    os.execute("mkdir -p '" .. context.data_dir .. "strata'")
    local text = type(case) == "string" and case or local_value("S").lib.data_files.encode(case)
    h.write_text(notes_path(context), text)
  end
end

-- The console lines that name notes.data
local function notes_lines(context)
  local lines = {}
  for _, line in ipairs(context.printed) do
    if line:find("notes.data", 1, true) then lines[#lines + 1] = line end
  end
  return lines
end

test("the pool is the tier's default until a file says otherwise", function()
  local context = load_strata(); finish_startup(context)
  local notes = local_value("S").lib.notes
  assert_equal(notes.pool(), 4, "standard: 4")
  assert_equal(#notes_lines(context), 0, "no file: no line")
  assert_equal(notes.pool_used(), 0, "no extra note is held")
  for voice = 1, local_value("S").constants.NUM_VOICES do
    assert_equal(notes.held(voice), 0, "voice " .. voice .. " holds no extra note")
  end
  h.write_performance_active(HIGH)
  load_strata()
  assert_equal(local_value("S").lib.notes.pool(), 8, "a high start: 8")
  context = load_strata({ before_init = with_notes_file({ version = 1, pool = 11 }) })
  assert_equal(local_value("S").lib.notes.pool(), 11, "notes.data's pool")
  assert_equal(#notes_lines(context), 0, "a good file: no line")
end)

test("set_pool clamps, writes first and keeps the old value when the write fails", function()
  local subdir = "notes_pool_kept"
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S = local_value("S")
  local notes = S.lib.notes
  context.clear_engine_calls()
  assert_equal(notes.set_pool(20), true, "set")
  assert_equal(notes.pool(), 16, "clamped to the maximum")
  local value = S.lib.data_files.read(notes_path(context))
  assert_equal(type(value), "table", "written to notes.data")
  assert_equal(value.version, 1); assert_equal(value.pool, 16)
  assert_equal(notes.set_pool(-3), true)
  assert_equal(notes.pool(), 0, "clamped to 0")
  assert_equal(S.lib.data_files.read(notes_path(context)).pool, 0, "and written")
  for _, bad in ipairs({ "3", 2.5, 0 / 0, math.huge }) do
    assert_equal(notes.set_pool(bad), false, "refused: " .. tostring(bad))
  end
  assert_equal(notes.set_pool(), false, "refused: nil")
  assert_equal(notes.pool(), 0, "unchanged")
  local told = context.calls_named("setNotePool")
  assert_equal(#context.engine_calls, 2, "only the two pools set are sent")
  assert_equal(#told, 2); assert_equal(told[1].args[1], 16); assert_equal(told[2].args[1], 0)
  -- a write that fails sets nothing
  os.execute("mkdir -p '" .. notes_path(context) .. ".part/inside'")  -- the .part is a folder: the write fails
  assert_equal(notes.set_pool(5), false, "not set")
  assert_equal(notes.pool(), 0, "the old value")
  assert_equal(S.lib.data_files.read(notes_path(context)).pool, 0, "the file keeps it")
  assert_equal(#context.calls_named("setNotePool"), 2, "and the engine is not told")
  -- the next start reads the file back, on any tier
  h.write_performance_active(HIGH)
  load_strata({ data_subdir = subdir })
  assert_equal(local_value("S").lib.notes.pool(), 0, "read back")
end)

test("an unreadable or wrong-version notes.data gives the default and one line", function()
  local cases = {
    "return {", "ran_notes_data = true return {}", { version = 2, pool = 3 }, { version = 1, pool = 17 },
    { version = 1, pool = -1 }, { version = 1, pool = 2.5 }, { version = 1, pool = "3" }, { version = 1 },
    { version = 1, pool = math.huge }, { pool = 3 },  -- the last: a pool but no version
  }
  for index, case in ipairs(cases) do
    local context = load_strata({ before_init = with_notes_file(case) })
    assert_equal(local_value("S").lib.notes.pool(), 4, "case " .. index .. ": the tier's default")
    local lines = notes_lines(context)
    assert_equal(#lines, 1, "case " .. index .. ": one line")
    assert_true(lines[1]:find("^strata: notes.data") ~= nil, "naming the file: " .. lines[1])
    -- set aside, as every other data file is (the groundwork's ruling 35)
    local text = type(case) == "string" and case or local_value("S").lib.data_files.encode(case)
    assert_true(lines[1]:find(": the pool is the tier's default, 4; kept as notes.data.bak", 1, true) ~= nil,
      "case " .. index .. ": " .. lines[1])
    assert_equal(h.file_text(notes_path(context) .. ".bak"), text, "case " .. index .. ": the bytes kept")
    assert_true(not util.file_exists(notes_path(context)), "case " .. index .. ": moved")
  end
  assert_equal(rawget(_G, "ran_notes_data"), nil, "the file was never run")
end)

test("an unusable notes.data is set aside before the pool writes a new one", function()
  local context = load_strata({ before_init = with_notes_file("return {") }); finish_startup(context)
  local S = local_value("S")
  assert_equal(S.lib.notes.set_pool(3), true, "set")
  assert_equal(S.lib.data_files.read(notes_path(context)).pool, 3, "the new file holds it")
  assert_equal(h.file_text(notes_path(context) .. ".bak"), "return {", "the old bytes kept")
  -- every backup name taken: not moved, one line says so, and never written over (#2001)
  context = load_strata({ before_init = function(c)
    with_notes_file("return {")(c)
    os.execute("mkdir -p '" .. notes_path(c) .. ".bak'")
    for number = 2, 9 do os.execute("mkdir -p '" .. notes_path(c) .. ".bak." .. number .. "'") end
  end })
  finish_startup(context)
  S = local_value("S")
  local lines = notes_lines(context)
  assert_equal(#lines, 1, "one line")
  assert_true(lines[1]:find("; not moved: every backup name is taken", 1, true) ~= nil, lines[1])
  assert_equal(h.file_text(notes_path(context)), "return {", "still in place")
  context.clear_engine_calls()
  assert_equal(S.lib.notes.set_pool(5), true, "the pool can still be set")
  assert_equal(S.lib.notes.pool(), 5, "for this session")
  local told = context.calls_named("setNotePool")
  assert_equal(#told, 1, "the engine gets it"); assert_equal(told[1].args[1], 5)
  assert_equal(S.lib.notes.set_pool(6), true, "and again")
  assert_equal(h.file_text(notes_path(context)), "return {", "the unusable file left as it was")
  lines = notes_lines(context)
  assert_equal(#lines, 2, "one line for the refused saves: " .. table.concat(lines, " | "))
  assert_true(lines[2]:find("^strata: notes.data not saved") ~= nil, lines[2])
  assert_true(lines[2]:find("this session", 1, true) ~= nil, lines[2])
  cleanup()
  assert_equal(h.file_text(notes_path(context)), "return {", "and cleanup leaves it")
end)

-- #2011: a pool set before the start step notes_load read notes.data (init
-- stopped at an earlier step, and SETUP still answers) holds for the
-- session only and leaves the saved file byte for byte, with one line
test("a pool set before notes_load read notes.data leaves the saved file as it was (#2011)", function()
  local path, saved_context
  local loaded = pcall(load_strata, { before_init = function(c)
    with_notes_file({ version = 1, pool = 11 })(c)
    path, saved_context = notes_path(c), c
    local S = local_value("S")
    S.register_start(S.constants.START_ORDER.notes_load - 0.5, function() error("probe: a start step fails") end)
  end })
  assert_equal(loaded, false, "init stopped before notes_load")
  local notes = local_value("S").lib.notes
  local before = h.file_text(path)
  assert_equal(notes.set_pool(3), true, "the pool holds")
  assert_equal(notes.pool(), 3, "for this session")
  assert_equal(h.file_text(path), before, "the saved file as it was: pool 11 kept")
  local lines = notes_lines(saved_context)
  assert_equal(#lines, 1, "one line: " .. table.concat(lines, " | "))
  assert_true(lines[1]:find("^strata: notes.data not saved: it was not read at the start") ~= nil, lines[1])
end)

test("note_values gives a note, its frequency and its rate", function()
  load_strata()
  local notes = local_value("S").lib.notes
  local values = notes.note_values(1, 69)
  assert_equal(values.note, 69, "the note")
  assert_near(values.freq, 440, 1e-9, "A4 is 440 Hz")
  assert_near(values.rate, 2 ^ (9 / 12), 1e-9, "nine semitones above middle C")
  assert_near(notes.note_values(1, 60).rate, 1, 1e-12, "middle C plays at rate 1")
  assert_near(notes.note_values(1, 60.5).freq, 13.75 * 2 ^ ((60.5 - 9) / 12), 1e-9, "a fractional pitch")
  assert_equal(notes.note_values(1, 127).freq, 2000, "the voice's freq range's end")
  assert_equal(notes.note_values(1, 0).freq, 20, "and its start")
  assert_equal(notes.note_values(1, 0).rate, 0.25, "the slowest rate")
  assert_equal(notes.note_values(1, 108).rate, 4, "the fastest rate")
  for _, voice in ipairs({ 0, 8, 1.5, "1" }) do
    assert_equal(notes.note_values(voice, 60), nil, "no values for voice " .. tostring(voice))
  end
  for _, pitch in ipairs({ "60", 0 / 0, math.huge, -math.huge }) do
    assert_equal(notes.note_values(1, pitch), nil, "no values for pitch " .. tostring(pitch))
  end
end)

-- 3.9 (#1002): a note carries its pitch, clamped only where the clamp cannot
-- change a rate: past every root by 24 (the rate range, two octaves each
-- way), so the engine's rate from the note (absoluteNoteRate) is Lua's
test("note_values' note is the pitch inside the roots' range widened by the rate range (#1002)", function()
  load_strata()
  local S = local_value("S")
  local notes = S.lib.notes
  local values = notes.note_values(1, 132)
  assert_equal(values.note, 132, "pitch 132 keeps its note")
  assert_equal(values.rate, 4, "at the fastest rate")
  assert_equal(notes.note_values(1, -5).note, -5, "pitch -5 keeps its note")
  assert_equal(notes.note_values(1, 200).note, 151, "past the highest root's two octaves: 151")
  assert_equal(notes.note_values(1, -40).note, -24, "below the lowest root's two octaves: -24")
  assert_equal(notes.note_values(1, 64.5).note, 64.5, "a fractional pitch inside 0-127 as before")
  -- the range: the roots (a file's key, 0..key_max, or 60) widened by the
  -- rate range's octaves each way, and the engine's own clip of noteOn's note
  local range, rates = notes.NOTES.note_range, notes.NOTES.rate_range
  local key_max = S.lib.samples.SAMPLES.key_max
  assert_near(range[1], 0 - 12 * math.log(1 / rates[1]) / math.log(2), 1e-9, "the lowest root less 24")
  assert_near(range[2], key_max + 12 * math.log(rates[2]) / math.log(2), 1e-9, "the highest root plus 24")
  local limit = h.engine_spec.argument_limits.noteOn[3]
  assert_equal(limit.name, "note", "noteOn's third argument is its note")
  assert_equal(limit.low, range[1], "noteOn's guard clips the note to the range's low")
  assert_equal(limit.high, range[2], "and to its high")
  -- the clamp changes no rate: at every whole root, a pitch past the range
  -- plays the clamped note's rate
  for root = 0, key_max do
    for _, pitch in ipairs({ range[1] - 10, range[2] + 10 }) do
      local rate = util.clamp(2 ^ ((pitch - root) / 12), rates[1], rates[2])
      local clamped = util.clamp(pitch, range[1], range[2])
      assert_equal(util.clamp(2 ^ ((clamped - root) / 12), rates[1], rates[2]), rate,
        "pitch " .. pitch .. " at root " .. root)
    end
  end
end)

-------------------------------------------------------------------------------
-- The allocator (package 1b)
-------------------------------------------------------------------------------

-- A note for S.lib.notes.play: MIDI's, key `key`, velocity 0.5, parking,
-- with a set_own that logs set_own(pitch) among the engine calls, so its
-- order against them shows. fields overrides any of them
local function note(context, key, pitch, fields)
  local played = { owner = "midi", key = key, pitch = pitch, velocity = 0.5, park = true,
    set_own = function(own_pitch) table.insert(context.engine_calls, { name = "set_own", args = { own_pitch } }) end }
  for name, value in pairs(fields or {}) do played[name] = value end
  return played
end

local function play(context, voice, key, pitch, fields)
  return local_value("S").lib.notes.play(voice, note(context, key, pitch, fields))
end

-- The engine calls since the last clear, as "name(arg, ...)" with numbers to
-- 4 decimals, set_own included
local function call_text(call)
  local args = {}
  for index, value in ipairs(call.args) do
    args[index] = type(value) == "number" and (string.format("%.4f", value):gsub("%.?0+$", "")) or tostring(value)
    if args[index] == "-0" or args[index] == "" then args[index] = "0" end
  end
  return call.name .. "(" .. table.concat(args, ", ") .. ")"
end

local function calls(context)
  local texts = {}
  for _, call in ipairs(context.engine_calls) do table.insert(texts, call_text(call)) end
  return texts
end

local function names(context)
  local list = {}
  for _, call in ipairs(context.engine_calls) do table.insert(list, call.name) end
  return list
end

local function later(context, seconds) context.set_time(util.time() + seconds) end

local function lfo_step(context, count)
  for _ = 1, count or 1 do context.clock.advance_until(local_value("S").lfo_clock) end
end

local function started(context)
  finish_startup(context)
  local S = local_value("S")
  assert_true(S.voices[1].active and S.voices[2].active and not S.voices[3].active, "voices 1 and 2 run")
  return S
end

-- 3.7 (design §4.3): a buffer voice's extra notes and its own note's return
-- count from its slot's file's key
test("an extra note on a buffer voice plays its rate from the file's key", function()
  local context = load_strata()
  local S = started(context)
  load_buffer(1, "/tmp/keyed.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  params:set("v1_source", 2)
  assert_near(S.lib.notes.note_values(1, 72).rate, 2, 1e-9, "no key: from 60")
  S.lib.samples.set(1, "key", 57)
  assert_near(S.lib.notes.note_values(1, 69).rate, 2, 1e-9, "key 57: 69 is rate 2")
  assert_near(S.lib.notes.note_values(1, 45).rate, 0.5, 1e-9)
  play(context, 1, 1, 57)  -- the own note: buf_rate 1 through set_own's caller
  context.clear_engine_calls()
  play(context, 1, 2, 64)
  local on = context.calls_named("noteOn")
  assert_equal(#on, 1, "an extra note")
  assert_near(on[1].args[5], 2 ^ (7 / 12), 1e-9, "64 over key 57")
end)

-- 3.9 (#1002): an input voice's extra note above 127 (a 6-tone tuning's
-- key 96 is pitch 132) and below 0 is sent with its own pitch as its note,
-- so the engine's rate from the note at a moved root is Lua's
test("an extra note outside 0-127 is sent with its pitch as its note (#1002)", function()
  local context = load_strata()
  local S = started(context)
  params:set("v1_source", S.constants.SOURCE_INPUT)
  play(context, 1, 1, 60)  -- the own note
  context.clear_engine_calls()
  play(context, 1, 2, 132)
  play(context, 1, 3, -5)
  local on = context.calls_named("noteOn")
  assert_equal(#on, 2, "two extra notes")
  assert_equal(on[1].args[3], 132, "pitch 132's note")
  assert_equal(on[1].args[5], 4, "at the fastest rate")
  assert_equal(on[2].args[3], -5, "pitch -5's note")
  assert_equal(on[2].args[5], 0.25, "at the slowest rate")
end)

test("the first note on a voice is its own note, with today's messages", function()
  local context = load_strata()
  local S = started(context)
  -- what a start sends, as toggle_voice sends it
  toggle_voice(1)
  context.clear_engine_calls()
  toggle_voice(1)
  local start = names(context)
  assert_true(#start > 3, "a start sends its messages")
  toggle_voice(1)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 1, 60), 1, "slot 1")
  local sent = names(context)
  assert_equal(call_text(context.engine_calls[1]), "set_own(60)", "the pitch first")
  assert_equal(table.concat(sent, ",", 2, #sent - 1), table.concat(start, ","), "then the voice's start")
  assert_equal(call_text(context.engine_calls[#sent]), "retrigger(0, 0.5)", "then today's accent")
  assert_equal(#context.calls_named("noteOn") + #context.calls_named("noteExpression"), 0, "no note command")
  assert_true(S.voices[1].active, "the voice runs")
  assert_equal(S.lib.notes.held(1), 1); assert_equal(S.lib.notes.pool_used(), 0)
  -- on a running voice: the pitch, then the accent
  context.clear_engine_calls()
  assert_equal(play(context, 2, 1, 62), 1)
  assert_equal(table.concat(calls(context), " "), "set_own(62) retrigger(1, 0.5)")
end)

test("quiet: slot 1 only sets the pitch, and the caller starts and accents the voice", function()
  local context = load_strata()
  local S = started(context)
  context.clear_engine_calls()
  assert_equal(play(context, 3, 1, 60, { quiet = true }), 1, "slot 1")
  assert_equal(table.concat(calls(context), " "), "set_own(60)", "the pitch alone")
  assert_true(not S.voices[3].active, "the voice is the caller's to start")
  assert_equal(S.lib.notes.held(3), 1, "the note is recorded")
  toggle_voice(3)
  assert_equal(S.lib.notes.held(3), 1, "and kept through the caller's start")
  context.clear_engine_calls()
  assert_equal(play(context, 1, 1, 64, { quiet = true }), 1)
  assert_equal(table.concat(calls(context), " "), "set_own(64)", "a running voice: no accent")
  -- an extra slot plays as without quiet
  context.clear_engine_calls()
  assert_equal(play(context, 3, 2, 64, { quiet = true }), 2)
  assert_equal(table.concat(names(context), " "), "noteExpression noteOn")
end)

test("a second note is an extra note: its expression, then its noteOn", function()
  local context = load_strata()
  local S = started(context)
  play(context, 1, 1, 60)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 2, 64), 2, "slot 2")
  local sent = context.engine_calls
  assert_equal(#sent, 2, "two messages")
  assert_equal(call_text(sent[1]), "noteExpression(0, 1, 1, 1, 0, 0, 0)", "the neutral expression first")
  assert_equal(sent[2].name, "noteOn")
  assert_equal(sent[2].args[1], 0); assert_equal(sent[2].args[2], 1); assert_equal(sent[2].args[3], 64)
  assert_near(sent[2].args[4], 329.6276, 1e-3, "E4's frequency")
  assert_near(sent[2].args[5], 1.259921, 1e-6, "four semitones above middle C")
  assert_equal(sent[2].args[6], 0.5, "the velocity")
  assert_equal(S.lib.notes.held(1), 2); assert_equal(S.lib.notes.pool_used(), 1)
  -- a note's own expression goes with its start, and what it lacks is neutral
  context.clear_engine_calls()
  assert_equal(play(context, 1, 3, 67, { expression = { bend = 2, size = -0.5 } }), 3)
  assert_equal(call_text(context.engine_calls[1]), "noteExpression(0, 2, 2, 1, 0, -0.5, 0)")
  local listed = S.lib.notes.slots(1)
  assert_equal(#listed, 3, "three slots in use")
  assert_equal(listed[2].slot, 2); assert_equal(listed[2].owner, "midi"); assert_equal(listed[2].key, 2)
  assert_equal(listed[2].pitch, 64); assert_equal(listed[2].held, true); assert_equal(listed[2].parked, false)
  listed[2].pitch = 0
  assert_equal(S.lib.notes.slots(1)[2].pitch, 64, "slots gives copies")
  assert_equal(S.lib.notes.find(1, "midi", 3), 3); assert_equal(S.lib.notes.find(1, "seq", 3), nil, "another owner")
  -- a refused note plays nothing
  context.clear_engine_calls()
  -- (3.7: "grid" is an owner now, so the bad owner is "keys")
  for _, bad in ipairs({ { owner = "keys" }, { pitch = 0 / 0 }, { set_own = 1 }, { velocity = "1" }, { key = 0 / 0 },
      { park = 1 }, { expression = 2 } }) do
    assert_equal(play(context, 1, 9, 60, bad), nil, "refused")
  end
  assert_equal(S.lib.notes.play(8, note(context, 9, 60)), nil, "no voice 8")
  assert_equal(#context.engine_calls, 0, "nothing sent")
end)

test("the same owner and key again re-pitches its slot and creates nothing", function()
  local context = load_strata()
  local S = started(context)
  play(context, 1, 1, 60); play(context, 1, 2, 64)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 2, 67), 2, "its slot again")
  assert_equal(table.concat(names(context), " "), "noteOn", "re-pitched and accented, its expression unchanged")
  assert_equal(context.engine_calls[1].args[2], 1); assert_equal(context.engine_calls[1].args[3], 67)
  assert_equal(S.lib.notes.slots(1)[2].pitch, 67)
  assert_equal(S.lib.notes.held(1), 2); assert_equal(S.lib.notes.pool_used(), 1, "no slot more")
  context.clear_engine_calls()
  assert_equal(play(context, 1, 1, 62), 1, "the own note's key again")
  assert_equal(table.concat(calls(context), " "), "set_own(62) retrigger(0, 0.5)")
end)

test("a free slot is the one whose note ended longest ago", function()
  local context = load_strata()
  local S = started(context)
  params:set("v1_note_cap", 4)
  play(context, 1, 1, 60)
  for key = 2, 4 do assert_equal(play(context, 1, key, 60 + key), key) end
  for _, key in ipairs({ 3, 2, 4 }) do
    later(context, 0.1)
    S.lib.notes.release(1, "midi", key)
  end
  later(context, 0.1)
  for index, slot in ipairs({ 3, 2, 4 }) do
    assert_equal(play(context, 1, 10 + index, 70 + index), slot, "note " .. index)
  end
end)

test("the pool full: the oldest held extra note anywhere is cut for the new one", function()
  local context = load_strata()
  local S = started(context)
  S.lib.notes.set_pool(2)
  play(context, 1, 1, 60); play(context, 1, 2, 64)
  later(context, 0.01)
  play(context, 2, 1, 60); play(context, 2, 2, 64)
  assert_equal(S.lib.notes.pool_used(), 2)
  later(context, 0.1)
  context.clear_engine_calls()
  assert_equal(play(context, 2, 3, 67), 3, "voice 2's next free slot")
  assert_equal(table.concat(names(context), " "), "noteOff noteExpression noteOn")
  assert_equal(call_text(context.engine_calls[1]), "noteOff(0, 1, 1)", "voice 1's slot 2 cut first")
  assert_equal(context.engine_calls[2].args[1], 1); assert_equal(context.engine_calls[2].args[2], 2)
  assert_equal(context.engine_calls[3].args[1], 1); assert_equal(context.engine_calls[3].args[2], 2)
  assert_equal(S.lib.notes.held(1), 1, "voice 1 keeps its own note")
  assert_equal(S.lib.notes.pool_used(), 2)
  context.clear_engine_calls()
  S.lib.notes.release(1, "midi", 2)
  assert_equal(#context.engine_calls, 0, "the stolen note's release sends nothing")
end)

test("the cap reached: the voice's oldest extra note is re-pitched in place", function()
  local context = load_strata()
  local S = started(context)
  params:set("v1_note_cap", 3)
  play(context, 1, "a", 60)
  play(context, 1, "b", 62)
  later(context, 0.01)
  play(context, 1, "c", 64)
  later(context, 0.1)
  context.clear_engine_calls()
  assert_equal(play(context, 1, "d", 65), 2, "b's slot")
  assert_equal(table.concat(names(context), " "), "noteExpression noteOn", "no noteOff")
  assert_equal(context.engine_calls[2].args[2], 1); assert_equal(context.engine_calls[2].args[3], 65)
  assert_equal(S.lib.notes.find(1, "midi", "b"), nil); assert_equal(S.lib.notes.find(1, "midi", "d"), 2)
  assert_equal(S.lib.notes.held(1), 3); assert_equal(S.lib.notes.pool_used(), 2)
  -- a cap lowered under held notes keeps them; the next note steals under the new cap
  params:set("v1_note_cap", 2)
  later(context, 0.1)
  assert_equal(play(context, 1, "e", 67), 2, "the slot under the cap")
  assert_equal(S.lib.notes.find(1, "midi", "c"), 3, "the note above it stays")
end)

test("nothing to steal: slot 1 is re-pitched, the newest note winning", function()
  local context = load_strata()
  local S = started(context)
  -- a cap of 1
  params:set("v1_note_cap", 1)
  play(context, 1, 1, 60)
  later(context, 0.1)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 2, 64), 1)
  assert_equal(table.concat(calls(context), " "), "set_own(64) retrigger(0, 0.5)", "3.4's messages")
  assert_equal(S.lib.notes.find(1, "midi", 1), nil, "the older note lost the slot")
  assert_equal(S.lib.notes.find(1, "midi", 2), 1)
  -- a pool of 0 with a cap of 8
  S.lib.notes.set_pool(0)
  play(context, 2, 1, 60)
  later(context, 0.1)
  context.clear_engine_calls()
  assert_equal(play(context, 2, 2, 64), 1)
  assert_equal(table.concat(calls(context), " "), "set_own(64) retrigger(1, 0.5)")
  -- a pool held wholly by a locked voice
  S.lib.notes.set_pool(2)
  play(context, 3, 1, 60); play(context, 3, 2, 62); play(context, 3, 3, 64)
  toggle_lock(3)
  later(context, 0.1)
  params:set("v1_note_cap", 8)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 3, 67), 1, "past its own note")
  assert_equal(table.concat(calls(context), " "), "set_own(67) retrigger(0, 0.5)", "no noteOff")
  assert_equal(S.lib.notes.held(3), 3, "the locked voice keeps its notes")
end)

test("a note younger than the cut time is never stolen", function()
  local context = load_strata()
  local S = started(context)
  S.lib.notes.set_pool(2)
  play(context, 1, 1, 60); play(context, 1, 2, 62); play(context, 1, 3, 64)
  later(context, 0.01)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 4, 65), 1, "branch 6")
  assert_equal(table.concat(calls(context), " "), "set_own(65) retrigger(0, 0.5)", "no noteOff")
  later(context, 0.05)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 5, 67), 4, "a never used slot")
  assert_equal(table.concat(names(context), " "), "noteOff noteExpression noteOn", "a steal")
  assert_equal(call_text(context.engine_calls[1]), "noteOff(0, 1, 1)")
end)

-- ruling 32: a chord's further notes take only free room
test("extra_only: a play takes only a free extra slot or its own held slot, and is refused otherwise", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  local function refused(voice, key, what)
    local held, used = notes.held(voice), notes.pool_used()
    context.clear_engine_calls()
    assert_equal(play(context, voice, key, 70, { extra_only = true }), nil, what .. ": refused")
    assert_equal(#context.engine_calls, 0, what .. ": nothing sent, set_own included")
    assert_equal(notes.find(voice, "midi", key), nil, what .. ": nothing recorded")
    assert_equal(notes.held(voice), held, what .. ": the held count stands")
    assert_equal(notes.pool_used(), used, what .. ": and the pool's")
  end
  -- never slot 1 (branch 2)
  refused(3, 1, "a stopped voice, its slot 1 free")
  context.clear_engine_calls()
  assert_equal(play(context, 1, 1, 60, { extra_only = true }), 2, "a running voice, nothing held: an extra slot")
  assert_equal(table.concat(names(context), " "), "noteExpression noteOn", "branch 3's messages")
  play(context, 2, 1, 60); play(context, 2, 2, 62)
  notes.release(2, "midi", 1)
  assert_equal(notes.slots(2)[1].parked, true, "voice 2's own note parked")
  context.clear_engine_calls()
  assert_equal(play(context, 2, 3, 64, { extra_only = true }), 3, "beside a parked own note: an extra slot")
  assert_equal(table.concat(names(context), " "), "noteExpression noteOn", "no set_own, unpark or retrigger")
  assert_equal(notes.slots(2)[1].parked, true, "the own note stays parked")
  -- its own held slot again, whichever it is (branch 1)
  context.clear_engine_calls()
  assert_equal(play(context, 2, 3, 65, { extra_only = true }), 3, "an extra slot again")
  assert_equal(table.concat(names(context), " "), "noteOn", "re-pitched in place")
  play(context, 1, 9, 60)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 9, 61, { extra_only = true }), 1, "slot 1 again")
  assert_equal(table.concat(calls(context), " "), "set_own(61) retrigger(0, 0.5)", "as the own note")
  -- never a steal in place (branch 5) or across voices (branch 4), never slot 1 (branch 6)
  params:set("v1_note_cap", 3)
  assert_equal(play(context, 1, 2, 62, { extra_only = true }), 3, "room under the cap of 3")
  later(context, 0.1)
  refused(1, 3, "the cap reached, every note old enough to steal")
  assert_equal(notes.pool_used(), 4, "the pool full: two notes on voice 1, two on voice 2")
  refused(2, 4, "the pool full, old notes on another voice")
  notes.set_pool(0)
  refused(2, 5, "a pool of 0")
  -- extra_only is a boolean or absent
  context.clear_engine_calls()
  assert_equal(play(context, 1, 6, 67, { extra_only = 0 }), nil, "refused: not a boolean")
  assert_equal(#context.engine_calls, 0)
end)

test("release: an extra note gets noteOff; the own note parks only under others and only when asked", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  -- an extra note
  play(context, 1, 1, 60); play(context, 1, 2, 64)
  context.clear_engine_calls()
  notes.release(1, "midi", 2)
  assert_equal(table.concat(calls(context), " "), "noteOff(0, 1, 0)")
  assert_equal(notes.held(1), 1); assert_equal(notes.pool_used(), 0)
  -- the own note asked to park, another held
  play(context, 2, 1, 60); play(context, 2, 2, 64)
  context.clear_engine_calls()
  notes.release(2, "midi", 1)
  assert_equal(table.concat(calls(context), " "), "noteOff(1, 0, 0)", "parked")
  assert_equal(notes.slots(2)[1].slot, 1); assert_equal(notes.slots(2)[1].parked, true)
  assert_equal(notes.slots(2)[1].held, false); assert_equal(notes.held(2), 1)
  -- the own note not asked to park
  play(context, 3, 1, 60, { park = false }); play(context, 3, 2, 64)
  context.clear_engine_calls()
  notes.release(3, "midi", 1)
  assert_equal(#context.engine_calls, 0, "nothing sent")
  assert_equal(notes.slots(3)[1].slot, 2, "slot 1 is free"); assert_equal(notes.held(3), 1)
  -- the own note alone
  play(context, 4, 1, 60)
  context.clear_engine_calls()
  notes.release(4, "midi", 1)
  assert_equal(#context.engine_calls, 0, "nothing sent")
  assert_equal(#notes.slots(4), 0); assert_equal(notes.held(4), 0)
  -- an owner's notes, and an unknown key
  play(context, 5, 1, 60); play(context, 5, 2, 62, { owner = "seq" }); play(context, 5, 3, 64)
  context.clear_engine_calls()
  notes.release(5, "midi", 9)
  assert_equal(#context.engine_calls, 0, "an unknown key sends nothing")
  notes.release_owner(5, "midi")
  assert_equal(table.concat(calls(context), " "), "noteOff(4, 2, 0) noteOff(4, 0, 0)", "extras first, then the park")
  assert_equal(notes.held(5), 1); assert_equal(notes.find(5, "seq", 2), 2)
end)

-- #1391: the engine gate's repair of a voice releases its extra notes (a
-- stuck note is worse than a cut one): noteOff (a release) for each extra
-- slot, the hooks told each ended (the targets end theirs with them); the
-- own note is left to the repair's voiceOn. resend_pool sends the pool again
test("release_extras releases every extra note of a voice and tells the hooks; resend_pool sends the pool (#1391)", function()
  local context = load_strata()
  local S = started(context)
  local ended = 0
  S.register_note_hook({ name = "ended count", ended = function() ended = ended + 1 end })
  S.lib.notes.set_pool(4)
  play(context, 1, 1, 60); play(context, 1, 2, 64); play(context, 1, 3, 67, {hold_to_end = true})
  play(context, 2, 4, 62)
  context.clear_engine_calls()
  S.lib.notes.release_extras(1)
  local offs = context.calls_named("noteOff")
  assert_equal(#offs, 2, "both extra notes, the one held to its end too")
  for _, call in ipairs(offs) do
    assert_equal(call.args[1], 0, "voice 1's")
    assert_true(call.args[2] >= 1, "an extra slot")
    assert_equal(call.args[3], 0, "a release")
  end
  assert_equal(ended, 2, "the hooks heard both end")
  assert_equal(S.lib.notes.find(1, "midi", 1), 1, "the own note stays")
  assert_equal(S.lib.notes.held(2), 1, "another voice's note stays")
  S.lib.notes.release_extras(1)
  S.lib.notes.release_extras(0)
  assert_equal(#context.calls_named("noteOff"), 2, "nothing more to release, a bad voice ignored")
  context.clear_engine_calls()
  S.lib.notes.resend_pool()
  local pool = context.calls_named("setNotePool")
  assert_equal(#pool, 1, "the pool again")
  assert_equal(pool[1].args[1], 4, "as set")
end)

-- Ruling 39: a running voice with no held note never keeps its own note
-- parked. Voice 1's freq is 100 Hz: note 43.35, rate 0.3822 (60 at 1)
test("a parked own note returns, unaccented, when the voice's last held note ends", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  play(context, 1, 1, 60); play(context, 1, 2, 64); play(context, 1, 3, 67, { owner = "seq" })
  notes.release(1, "midi", 1)
  assert_equal(notes.slots(1)[1].parked, true, "the own note parked")
  context.clear_engine_calls()
  notes.release(1, "midi", 2)
  assert_equal(table.concat(calls(context), " "), "noteOff(0, 1, 0)", "another note still held: nothing more")
  assert_equal(notes.slots(1)[1].parked, true, "still parked")
  context.clear_engine_calls()
  notes.release(1, "seq", 3)
  assert_equal(table.concat(calls(context), " "), "noteOff(0, 2, 0) noteOn(0, 0, 43.35, 100, 0.3822, 0)",
    "the last note ends: the own note returns at the voice's pitch, velocity 0")
  local own = notes.slots(1)[1]
  assert_true(own == nil or not own.parked, "no longer parked")
  assert_equal(notes.held(1), 0); assert_true(S.voices[1].active, "the voice sounds on as its drone")
  -- the same through release_owner and a steal: no running voice is left parked with nothing held
  play(context, 2, 1, 60); play(context, 2, 2, 64)
  notes.release(2, "midi", 1)
  context.clear_engine_calls()
  notes.release_owner(2, "midi")
  assert_equal(table.concat(calls(context), " "), "noteOff(1, 1, 0) noteOn(1, 0, 39.4868, 80, 0.3058, 0)")
  -- a stopped voice's parked note is forgotten with it, nothing sent
  play(context, 1, 4, 60); play(context, 1, 5, 64); notes.release(1, "midi", 4)
  context.clear_engine_calls()
  toggle_voice(1)
  assert_equal(#context.calls_named("noteOn"), 0, "a stop unparks nothing")
end)

test("a returning own note returns neutral: its expression is reset first when it is not", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  -- the own note played bent and loud (an MPE finger), parked under an extra note
  play(context, 1, 1, 60, { expression = { bend = 1.5, amp = 1.5 } }); play(context, 1, 2, 64)
  notes.release(1, "midi", 1)
  context.clear_engine_calls()
  notes.release(1, "midi", 2)
  assert_equal(table.concat(calls(context), " "),
    "noteOff(0, 1, 0) noteExpression(0, 0, 1, 1, 0, 0, 0) noteOn(0, 0, 43.35, 100, 0.3822, 0)",
    "the neutral expression goes before the velocity-0 noteOn")
  -- stored as neutral: a later neutral note on slot 1 sends no expression
  context.clear_engine_calls()
  play(context, 1, 3, 62)
  assert_equal(#context.calls_named("noteExpression"), 0, "the slot is neutral already")
  -- a neutral own note: only the noteOn
  play(context, 2, 1, 60); play(context, 2, 2, 64)
  notes.release(2, "midi", 1)
  context.clear_engine_calls()
  notes.release(2, "midi", 2)
  assert_equal(table.concat(calls(context), " "), "noteOff(1, 1, 0) noteOn(1, 0, 39.4868, 80, 0.3058, 0)")
end)

test("a steal that takes a voice's last held note returns its parked own note", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  notes.set_pool(1)
  play(context, 1, 1, 60); play(context, 1, 2, 64)
  notes.release(1, "midi", 1)                     -- voice 1: own parked under its one extra note
  play(context, 2, 1, 60)
  later(context, 1)
  context.clear_engine_calls()
  assert_equal(play(context, 2, 2, 67), 2, "voice 2's new note takes the pool")
  local sent = table.concat(calls(context), " ")
  assert_true(sent:find("noteOff(0, 1, 1) noteOn(0, 0, 43.35, 100, 0.3822, 0)", 1, true) == 1,
    "the steal, then voice 1's own note back: " .. sent)
  local own = notes.slots(1)[1]
  assert_true(own == nil or not own.parked, "voice 1 is not left parked")
end)

-- Ruling 40: forget_owner drops an owner's notes from a voice without
-- parking anything
test("forget_owner releases the owner's extra notes, drops its own note silently and leaves other owners' notes", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  play(context, 1, 1, 60); play(context, 1, 2, 64); play(context, 1, 3, 67, { owner = "seq" })
  context.clear_engine_calls()
  notes.forget_owner(1, "midi")
  assert_equal(table.concat(calls(context), " "), "noteOff(0, 1, 0)", "the extra note released, nothing for slot 1")
  for _, used in ipairs(notes.slots(1)) do
    assert_true(used.owner ~= "midi", "no MIDI note left in slot " .. used.slot)
    assert_true(not used.parked, "nothing parked")
  end
  assert_equal(notes.find(1, "seq", 3), 3, "the sequencer's note stays"); assert_equal(notes.held(1), 1)
  assert_true(S.voices[1].active)
  -- the own note alone: nothing sent, and slot 1 is free for the next note
  play(context, 2, 1, 60)
  context.clear_engine_calls()
  notes.forget_owner(2, "midi")
  assert_equal(#context.engine_calls, 0, "nothing sent"); assert_equal(#notes.slots(2), 0)
  assert_equal(play(context, 2, 1, 62), 1, "the next note takes slot 1")
  -- another owner, a bad voice: nothing
  context.clear_engine_calls()
  notes.forget_owner(2, "seq"); notes.forget_owner(9, "midi")
  assert_equal(#context.engine_calls, 0); assert_equal(notes.held(2), 1)
end)

-- Ruling 55: forget is forget_owner's way for one note: an extra note is
-- released (noteOff), the own note dropped with nothing sent; true when a
-- held note of that owner and key went
test("forget drops one held note: an extra note released, the own note dropped silently", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  play(context, 1, 1, 60); play(context, 1, 2, 64); play(context, 1, 3, 67)
  context.clear_engine_calls()
  assert_equal(notes.forget(1, "midi", 1), true, "the own note")
  assert_equal(#context.engine_calls, 0, "nothing sent for it")
  assert_equal(notes.find(1, "midi", 1), nil, "it is no longer MIDI's")
  assert_equal(#notes.slots(1), 2, "slot 1 is free"); assert_equal(notes.slots(1)[1].slot, 2)
  assert_equal(notes.forget(1, "midi", 3), true, "an extra note")
  assert_equal(table.concat(calls(context), " "), "noteOff(0, 2, 0)", "released")
  assert_equal(notes.find(1, "midi", 2), 2, "the other note stays")
  context.clear_engine_calls()
  assert_equal(notes.forget(1, "seq", 2), false, "another owner's key: nothing")
  assert_equal(notes.forget(1, "midi", 9), false, "a key not held: nothing")
  assert_equal(notes.forget(9, "midi", 2), false, "a bad voice: nothing")
  assert_equal(#context.engine_calls, 0)
  assert_true(S.voices[1].active, "the voice runs on")
end)

test("a parked own note is the first choice for the next note", function()
  local context = load_strata()
  local S = started(context)
  play(context, 1, 1, 60); play(context, 1, 2, 64)
  S.lib.notes.release(1, "midi", 1)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 3, 67), 1)
  -- unparked, then accented: the stage's step gate and accent open only on retrigger (ruling 15)
  assert_equal(table.concat(calls(context), " "), "set_own(67) noteOn(0, 0, 67, 391.9954, 1.4983, 0.5) retrigger(0, 0.5)")
  assert_equal(S.lib.notes.slots(1)[1].parked, false)
  assert_equal(S.lib.notes.held(1), 2)
end)

test("quiet over a parked own note unparks it and leaves the accent to the caller", function()
  local context = load_strata()
  local S = started(context)
  play(context, 1, 1, 60); play(context, 1, 2, 64)
  S.lib.notes.release(1, "midi", 1)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 3, 67, { quiet = true }), 1)
  assert_equal(table.concat(calls(context), " "), "set_own(67) noteOn(0, 0, 67, 391.9954, 1.4983, 0.5)", "no retrigger")
  assert_equal(S.lib.notes.slots(1)[1].parked, false, "Lua and the engine agree: not parked")
  context.clear_engine_calls()
  assert_equal(play(context, 1, 3, 67), 1, "the same key again")
  assert_equal(table.concat(calls(context), " "), "set_own(67) retrigger(0, 0.5)", "no second noteOn")
end)

test("on a stopped voice slot 1 is always free: a quiet note never makes it refuse a key", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  assert_equal(play(context, 3, 1, 60, { quiet = true }), 1)  -- its caller never starts the voice
  local invariant
  for _, record in ipairs(S.registry.invariants) do if record.name == "notes" then invariant = record.fn end end
  assert_equal(invariant(), nil, "a stopped voice may hold a quiet note awaiting its caller's start")
  context.clear_engine_calls()
  assert_equal(play(context, 3, 2, 64, { quiet = true }), 1, "a second quiet note takes slot 1")
  assert_equal(table.concat(calls(context), " "), "set_own(64)")
  assert_equal(notes.find(3, "midi", 1), nil, "replacing the first"); assert_equal(notes.find(3, "midi", 2), 1)
  assert_true(not S.voices[3].active)
  context.clear_engine_calls()
  assert_equal(play(context, 3, 3, 67), 1, "a note not quiet takes slot 1 too")
  local sent = calls(context)
  assert_equal(sent[1], "set_own(67)")
  assert_equal(#context.calls_named("voiceOn"), 1, "and starts the voice")
  assert_equal(sent[#sent], "retrigger(2, 0.5)")
  assert_true(S.voices[3].active)
  assert_equal(notes.held(3), 1); assert_equal(notes.find(3, "midi", 3), 1); assert_equal(notes.pool_used(), 0)
  assert_equal(play(context, 3, 4, 69), 2, "a running voice gets its extra slot")
end)

test("a change of a voice's held count updates the voice list and asks for a redraw", function()
  local context = load_strata()
  local S = started(context)
  local lists, redraws = 0, 0
  local real_list, real_redraw = update_voice_list, request_redraw
  update_voice_list = function(...) lists = lists + 1; return real_list(...) end
  request_redraw = function(...) redraws = redraws + 1; return real_redraw(...) end
  local function changed(what, expected)
    assert_equal(lists > 0, expected, what .. ": the voice list")
    assert_equal(redraws > 0, expected, what .. ": a redraw")
    lists, redraws = 0, 0
  end
  play(context, 1, 1, 60); changed("the own note", true)
  play(context, 1, 2, 64); changed("an extra note", true)
  play(context, 1, 2, 65); changed("a held extra slot re-pitched", false)
  play(context, 1, 1, 62); changed("the held own note re-pitched", false)
  S.lib.notes.release(1, "midi", 2); changed("a release", true)
  play(context, 1, 2, 64); lists, redraws = 0, 0
  params:set("v1_freeze", 1); changed("a freeze's cuts", true)
  update_voice_list, request_redraw = real_list, real_redraw
end)

test("a voice stopped by anything forgets its notes", function()
  local context = load_strata()
  local S = started(context)
  play(context, 1, 1, 60); play(context, 1, 2, 64); play(context, 1, 3, 67)
  S.lib.notes.set_expression(1, 2, { bend = 2 })
  context.clear_engine_calls()
  toggle_voice(1)
  assert_equal(table.concat(names(context), " "), "voiceOff", "no noteOff: voiceOff ends them all")
  assert_equal(S.lib.notes.held(1), 0); assert_equal(S.lib.notes.pool_used(), 0)
  assert_equal(#S.lib.notes.slots(1), 0)
  S.lib.notes.release(1, "midi", 2)
  lfo_step(context)
  assert_equal(#context.calls_named("noteOff") + #context.calls_named("noteExpression"), 0, "nothing for it later")
  -- the next key starts the voice again on slot 1
  context.clear_engine_calls()
  assert_equal(play(context, 1, 2, 64), 1)
  assert_true(S.voices[1].active)
end)

test("a frozen synth voice plays rates from its freeze reference", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  params:set("v1_freq", 440)
  assert_equal(notes.freeze_reference(1), nil, "no reference unfrozen")
  params:set("v1_freeze", 1)
  assert_near(notes.freeze_reference(1), 69, 1e-9, "A4")
  play(context, 1, 1, 69)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 2, 76), 2)
  local on = context.calls_named("noteOn")[1]
  assert_equal(on.args[2], 1); assert_equal(on.args[3], 76)
  assert_near(on.args[4], 659.2551, 1e-3, "E5"); assert_near(on.args[5], 1.498307, 1e-6, "a fifth up")
  assert_equal(on.args[6], 0.5)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 1, 81), 1, "the own note again")
  assert_equal(table.concat(calls(context), " "), "set_own(81) noteOn(0, 0, 81, 880, 2, 0.5) retrigger(0, 0.5)")
  -- the reference stays through a freq change, and goes at the unfreeze
  params:set("v1_freq", 220)
  assert_near(notes.freeze_reference(1), 69, 1e-9, "kept")
  params:set("v1_freeze", 0)
  assert_equal(notes.freeze_reference(1), nil)
  assert_near(notes.note_values(1, 72).rate, 2, 1e-9, "C5 against middle C again")
  -- a buffer voice has none
  params:set("v2_source", 2); params:set("v2_freeze", 1)
  assert_equal(notes.freeze_reference(2), nil, "a buffer voice")
end)

test("a quiet play on a frozen synth voice sends its rate, and leaves the accent to the caller", function()
  local context = load_strata()
  local S = started(context)
  params:set("v1_freq", 440)
  params:set("v1_freeze", 1)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 1, 81, { quiet = true }), 1)
  assert_equal(table.concat(calls(context), " "), "set_own(81) noteOn(0, 0, 81, 880, 2, 0.5)", "no retrigger")
end)

test("a quiet play on a stopped frozen synth voice leaves its rate to the start that follows", function()
  local context = load_strata()
  local S = started(context)
  params:set("v3_freq", 440)
  params:set("v3_freeze", 1)
  context.clear_engine_calls()
  assert_equal(play(context, 3, 1, 81, { quiet = true }), 1)
  assert_equal(table.concat(calls(context), " "), "set_own(81)", "nothing for a stopped voice but the pitch")
  toggle_voice(3)  -- the caller's start
  local sent, voice_on, note_on = calls(context), nil, nil
  for index, text in ipairs(sent) do
    if text:find("^voiceOn%(2,") then voice_on = index end
    if text:find("^noteOn%(") then note_on = index; assert_equal(text, "noteOn(2, 0, 81, 880, 2, 0.5)", "its rate") end
  end
  assert_true(voice_on ~= nil and note_on ~= nil and note_on > voice_on, "the noteOn after voiceOn")
  assert_equal(#context.calls_named("noteOn"), 1, "once")
  -- a real player's set_own moves the voice's freq: the start takes its
  -- reference from it, so the note plays the frozen sound as it is (rate 1)
  toggle_voice(4)
  params:set("v4_freq", 440)
  params:set("v4_freeze", 1)
  toggle_voice(4)
  local function set_freq(pitch) params:set("v4_freq", 440 * 2 ^ ((pitch - 69) / 12)) end
  context.clear_engine_calls()
  assert_equal(play(context, 4, 1, 81, { quiet = true, set_own = set_freq }), 1)
  assert_equal(#context.calls_named("noteOn"), 0, "nothing before the start")
  toggle_voice(4)
  sent, voice_on, note_on = calls(context), nil, nil
  for index, text in ipairs(sent) do
    if text:find("^voiceOn%(3,") then voice_on = index end
    if text:find("^noteOn%(") then note_on = index; assert_equal(text, "noteOn(3, 0, 81, 880, 1, 0.5)", "rate 1") end
  end
  assert_true(voice_on ~= nil and note_on ~= nil and note_on > voice_on, "the noteOn after voiceOn")
  assert_near(S.lib.notes.freeze_reference(4), 81, 1e-9, "the reference is the played pitch")
end)

-- #1869: the engine gate's repair of a running voice (resend_voice) is no
-- start: the freeze reference stays, and the held own note's noteOn after
-- the repair's voiceOn (which resets the own rate to 1) keeps its rate
test("a repair of a running frozen synth voice keeps its freeze reference and the held note's rate (#1869)", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  params:set("v1_freq", 440)
  params:set("v1_freeze", 1)
  assert_equal(play(context, 1, 1, 81), 1, "the own note, held, an octave up")
  params:set("v1_freq", 220)
  context.clear_engine_calls()
  S.lib.engine_sync.resend_voice(1)
  assert_near(notes.freeze_reference(1), 69, 1e-9, "the freeze's A4 still")
  local sent, voice_on, note_on = calls(context), nil, nil
  for index, text in ipairs(sent) do
    if text:find("^voiceOn%(0,") then voice_on = index end
    if text:find("^noteOn%(0, 0,") then note_on = index; assert_equal(text, "noteOn(0, 0, 81, 880, 2, 0.5)", "rate 2") end
  end
  assert_true(voice_on ~= nil and note_on ~= nil and note_on > voice_on, "the noteOn after voiceOn")
  assert_near(notes.note_values(1, 76).rate, 2 ^ (7 / 12), 1e-9, "a later key counts from the freeze's A4")
  -- a real start still takes a fresh reference
  toggle_voice(1); toggle_voice(1)
  assert_near(notes.freeze_reference(1), 57, 1e-9, "a start: the freq now")
end)

-- #1929, #2060: a repair that resent the own region (the gate could not
-- confirm the own scan) restarted the engine's own scan there, so the
-- grain-restart hook's repair branch restarts the own note's pass: a held
-- one-shot own slice half through its pass plays a whole pass from the
-- repair; a repair that resent nothing leaves the pass going
for _, case in ipairs({ { name = "resent", resent = true }, { name = "confirmed", resent = false } }) do
  test("a repair whose own region was " .. case.name .. " " .. (case.resent and "restarts" or "keeps")
    .. " the own note's pass (#1929, #2060)", function()
    local context = load_strata()
    local S = started(context)
    load_buffer(1, "/tmp/keyed.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 2))
    params:set("v1_source", 2)
    params:set("v1_scan_mode", S.lib.scan.MODE.one_shot)
    params:set("v1_buf_scan", 1)
    assert_equal(play(context, 1, 1, 60, { own_only = true, region = { 0, 0.25 }, hold_to_end = true }), 1)
    assert_true(S.lib.notes.plays_to_end(1), "a pass to its end")
    local pass = S.lib.scan.pass_seconds(1, 0.25)
    assert_true(pass > 0.2 and pass < 5, "a pass of " .. tostring(pass) .. " s")
    context.clock.run_for(pass / 2)
    S.lib.engine_gate.own_scan_confirmed = function() return not case.resent end
    S.lib.engine_sync.resend_voice(1)
    assert_equal(S.lib.notes.repair_resent_region(1), case.resent, "the repair's own region")
    context.clock.run_for(pass / 2 + 0.1)
    assert_equal(S.lib.notes.held(1), case.resent and 1 or 0,
      case.resent and "a pass from the repair: still playing" or "the first pass ended at its time")
    context.clock.run_for(pass / 2)
    assert_equal(S.lib.notes.held(1), 0, "ended within a pass of the repair")
  end)
end

test("a running voice's source switch sends no slot-0 noteOn, a recall's neither", function()
  local context = load_strata()
  local S = started(context)
  local function recall_source(option)
    S.scene_recall_in_progress = true
    params:set("v1_source", option)
    S.scene_recall_in_progress = false
  end
  for _, switch in ipairs({ function(option) params:set("v1_source", option) end, recall_source }) do
    params:set("v1_source", 2)
    params:set("v1_freeze", 1)
    play(context, 1, 1, 72)
    assert_equal(S.lib.notes.held(1), 1, "slot 1 held")
    context.clear_engine_calls()
    switch(S.constants.SOURCE_SYNTH)
    assert_equal(#context.calls_named("noteOn"), 0, "a source switch needs nothing from Lua")
    params:set("v1_freeze", 0)
    S.lib.notes.release(1, "midi", 1)
  end
end)

test("a voice that leaves the frozen synth state by another path never reuses its old reference", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  -- a recall's source switch runs no source-change hook: freeze stays 1, and no freeze-change hook runs
  local function recall_source(voice, option)
    S.scene_recall_in_progress = true
    params:set("v" .. voice .. "_source", option)
    S.scene_recall_in_progress = false
  end
  -- a running voice, no read in between
  params:set("v1_freq", 440)
  params:set("v1_freeze", 1)
  recall_source(1, 2)
  params:set("v1_freq", 220)
  recall_source(1, S.constants.SOURCE_SYNTH)
  assert_true(S.lib.freeze.is_frozen(1), "frozen all along")
  assert_near(notes.freeze_reference(1), 57, 1e-9, "a fresh reference, not the old 69")
  -- a stopped voice: its start takes a fresh one, and its scaleNote agrees
  params:set("v3_freq", 440)
  params:set("v3_freeze", 1)
  toggle_voice(3)
  assert_near(notes.freeze_reference(3), 69, 1e-9)
  toggle_voice(3)
  recall_source(3, 2)
  params:set("v3_freq", 220)
  recall_source(3, S.constants.SOURCE_SYNTH)
  context.clear_engine_calls()
  toggle_voice(3)
  local scale
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    if call.args[1] == 2 and call.args[2] == "scaleNote" then scale = call.args[3] end
  end
  assert_near(scale, 57, 1e-9, "the start's scaleNote is the fresh reference")
  assert_near(notes.freeze_reference(3), 57, 1e-9, "a fresh reference at the start")
end)

test("a synth voice's extra notes are cut and forgotten when it freezes", function()
  local context = load_strata()
  local S = started(context)
  params:set("v1_freq", 220)
  play(context, 1, 1, 60); play(context, 1, 2, 64); play(context, 1, 3, 67)
  context.clear_engine_calls()
  params:set("v1_freeze", 1)
  local offs = context.calls_named("noteOff")
  assert_equal(#offs, 2)
  assert_equal(call_text(offs[1]), "noteOff(0, 1, 1)"); assert_equal(call_text(offs[2]), "noteOff(0, 2, 1)")
  assert_equal(S.lib.notes.held(1), 1); assert_equal(S.lib.notes.pool_used(), 0)
  local scale = {}
  for _, call in ipairs(context.calls_named("setGrainParam")) do
    if call.args[1] == 0 and call.args[2] == "scaleNote" then table.insert(scale, call.args[3]) end
  end
  assert_near(scale[#scale], 57, 1e-9, "scaleNote is the reference")
  context.clear_engine_calls()
  params:set("v1_freeze", 0)
  assert_equal(#context.calls_named("noteOff"), 0, "an unfreeze cuts nothing")
  -- a buffer voice keeps its notes
  params:set("v2_source", 2)
  play(context, 2, 1, 60); play(context, 2, 2, 64)
  context.clear_engine_calls()
  params:set("v2_freeze", 1)
  assert_equal(#context.calls_named("noteOff"), 0, "a buffer voice's notes are streams already")
  assert_equal(S.lib.notes.held(2), 2)
end)

-- X22: the flush is a continuous sender: a step sends no more than the
-- budget's continuous room, the rest due at the next steps with their
-- newest values (a flush that ignored the room, room = sends_per_step,
-- fails here)
test("the flush sends no more than the continuous room: with the room filled to 5 it sends 5, the rest at the next steps (X22)", function()
  local context = load_strata()
  local S = started(context)
  local notes, sync = S.lib.notes, S.lib.engine_sync
  notes.set_pool(16)
  for voice = 1, 2 do
    for key = 1, 8 do play(context, voice, key, 60 + key) end
  end
  for voice = 1, 2 do
    for slot = 1, 8 do notes.set_expression(voice, slot, { bend = 1 + slot / 100 }) end
  end
  S.lib.lfos.stop_clock()
  local function sent() return #context.calls_named("noteExpression") end
  -- fill the room to 5 in this window, then step
  local window = S.constants.ENGINE_BUDGET.window_seconds
  context.clock.run_for(window - util.time() % window + window / 2)
  local left = 5
  sync.count_continuous(sync.continuous_room() - left)
  assert_equal(sync.continuous_room(), left, "the room filled to 5")
  context.clear_engine_calls()
  S.lib.lfos.step_now()
  assert_equal(sent(), left, "the flush sends what the room holds")
  assert_equal(sync.continuous_room(), 0, "and counts it")
  -- the next steps, in windows the room is back: the rest, 16 a step at most
  context.clock.run_for(3 * window)
  S.lib.lfos.step_now()
  assert_equal(sent(), 16, "the 11 left and none twice")
  context.clock.run_for(3 * window)
  S.lib.lfos.step_now()
  assert_equal(sent(), 16, "nothing more due")
end)

test("the flush sends at most 16 a step, newest values, no note starved, none for an ended note", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  notes.set_pool(16)
  local counts = { 8, 8, 3, 1 }  -- 20 notes, 16 of them extra
  for voice, count in ipairs(counts) do
    for key = 1, count do play(context, voice, key, 60 + key) end
  end
  assert_equal(notes.pool_used(), 16)
  local counted = {}
  -- the flush is a continuous sender (X22): it counts through count_continuous
  local real_count = S.lib.engine_sync.count_continuous
  S.lib.engine_sync.count_continuous = function(n) table.insert(counted, n); return real_count(n) end
  local marked = {}
  for voice, count in ipairs(counts) do
    for slot = 1, count do
      assert_equal(notes.set_expression(voice, slot, { bend = 1 + #marked / 100 }), true)
      table.insert(marked, (voice - 1) .. "," .. (slot - 1))
    end
  end
  local function sent_keys()
    local keys = {}
    for _, call in ipairs(context.calls_named("noteExpression")) do
      table.insert(keys, call.args[1] .. "," .. call.args[2])
    end
    return keys
  end
  context.clear_engine_calls()
  lfo_step(context)
  assert_equal(table.concat(sent_keys(), " "), table.concat(marked, " ", 1, 16), "the first 16 marked")
  assert_equal(table.concat(counted, ","), "16", "counted in the budget")
  -- the first 16 are marked again: the 4 still waiting go first
  for index = 1, 16 do
    local voice, slot = marked[index]:match("(%d+),(%d+)")
    notes.set_expression(tonumber(voice) + 1, tonumber(slot) + 1, { amp = 0.5 })
  end
  context.clear_engine_calls()
  lfo_step(context)
  local second = sent_keys()
  assert_equal(#second, 16)
  assert_equal(table.concat(second, " ", 1, 4), table.concat(marked, " ", 17, 20), "none starved")
  context.clear_engine_calls()
  lfo_step(context)
  assert_equal(#sent_keys(), 4, "the rest at the next step")
  context.clear_engine_calls()
  lfo_step(context)
  assert_equal(#sent_keys(), 0, "nothing due")
  assert_equal(table.concat(counted, ","), "16,16,4", "each step's count")
  -- marked twice in a step: once, with the newest values, keeping what the second lacks
  notes.set_expression(1, 2, { bend = 1.5 })
  notes.set_expression(1, 2, { amp = 0.25, main = 2 })
  context.clear_engine_calls()
  lfo_step(context)
  assert_equal(table.concat(calls(context), " "), "noteExpression(0, 1, 1.5, 0.25, 0, 0, 1)", "main clipped to 1")
  -- a note released before the step sends nothing
  notes.set_expression(1, 3, { bend = 2 })
  notes.release(1, "midi", 3)
  context.clear_engine_calls()
  lfo_step(context)
  assert_equal(#context.calls_named("noteExpression"), 0, "an ended note")
  assert_equal(notes.set_expression(1, 3, { bend = 2 }), false, "an empty slot is not marked")
  S.lib.engine_sync.count_sends = real_count
end)

-- Ruling 36: what a slot holds can be read, so a note's later expression
-- is compared with what the engine has or will have
test("a slot's stored expression can be read, as a copy", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  play(context, 1, 1, 60)
  local own = notes.expression(1, 1)
  assert_equal(table.concat({ own.bend, own.amp, own.position, own.size, own.main }, " "), "1 1 0 0 0",
    "a note played with none: neutral")
  play(context, 1, 2, 64, { expression = { bend = 2, size = -0.5, amp = 3 } })
  local held = notes.expression(1, 2)
  assert_equal(table.concat({ held.bend, held.amp, held.position, held.size, held.main }, " "), "2 2 0 -0.5 0",
    "its first expression, clipped as stored")
  held.amp = 0
  assert_equal(notes.expression(1, 2).amp, 2, "a copy")
  notes.set_expression(1, 2, { amp = 0.5, main = 0.25 })
  held = notes.expression(1, 2)
  assert_equal(held.amp, 0.5, "a set expression, before the flush sends it"); assert_equal(held.main, 0.25)
  assert_equal(held.bend, 2, "and what the set kept")
  assert_equal(notes.expression(1, 3), nil, "an empty slot")
  notes.release(1, "midi", 2)
  assert_equal(notes.expression(1, 2), nil, "a released note's slot")
  for _, index in ipairs({ { 0, 1 }, { 8, 1 }, { 1.5, 1 }, { "1", 1 }, { 1, 0 }, { 1, 9 }, { 1, 1.5 }, { 1, "1" } }) do
    assert_equal(notes.expression(index[1], index[2]), nil, "no slot " .. tostring(index[1]) .. "," .. tostring(index[2]))
  end
end)

test("a smaller pool releases the newest held extra notes past it, then tells the engine", function()
  local context = load_strata()
  local S = started(context)
  assert_equal(context.calls_named("setNotePool")[1].args[1], 4, "the start tells the engine the pool")
  play(context, 1, 1, 60)
  for key = 2, 5 do later(context, 0.01); play(context, 1, key, 60 + key) end
  assert_equal(S.lib.notes.pool_used(), 4)
  context.clear_engine_calls()
  assert_equal(S.lib.notes.set_pool(2), true)
  assert_equal(table.concat(calls(context), " "), "noteOff(0, 4, 0) noteOff(0, 3, 0) setNotePool(2)")
  assert_equal(S.lib.notes.pool_used(), 2); assert_equal(S.lib.notes.find(1, "midi", 3), 3)
  context.clear_engine_calls()
  S.lib.notes.set_pool(6)
  assert_equal(table.concat(calls(context), " "), "setNotePool(6)", "a larger pool releases nothing")
  h.write_performance_active(HIGH)
  context = load_strata()
  assert_equal(context.calls_named("setNotePool")[1].args[1], 8, "high's default")
end)

test("the note cap is a row of VOICE's notes section and is not a scene field", function()
  local context = load_strata()
  local S = started(context)
  local param = params:lookup_param("v1_note_cap")
  assert_equal(param.name, "note cap")
  assert_equal(params:get("v1_note_cap"), S.constants.NOTE_SLOTS, "8 by default")
  local min, max = param_range("v1_note_cap")
  assert_equal(min, 1); assert_equal(max, 8)
  for voice = 1, S.constants.NUM_VOICES do
    local sections, cap_section = {}, nil
    for _, row in ipairs(voice_page_rows(voice)) do
      if row.selectable == false then table.insert(sections, row.section) end
      if row.param_id == "v" .. voice .. "_note_cap" then cap_section = row.section end
    end
    assert_equal(cap_section, "notes", "voice " .. voice)
    local order = table.concat(sections, ",")
    assert_true(order:find("notes,variation", 1, true) ~= nil, "notes just before variation: " .. order)
  end
  -- VOICE's layout tests and renders draw the row under the cursor on every voice
  local states = {}
  for _, state in ipairs(S.registry.pages[S.constants.UI_PAGES.index.VOICE].layout_states) do
    states[state.name] = state
  end
  for voice = 1, S.constants.NUM_VOICES do
    local state = states["v" .. voice .. " note cap"]
    assert_true(state ~= nil, "a layout state for voice " .. voice)
    state.setup(context)
    assert_equal(S.selected_voice, voice)
    local rows, cursor = S.lib.pages_voice.sync_cursor()
    assert_equal(rows[cursor].param_id, "v" .. voice .. "_note_cap", "the cursor on the row")
  end
  params:set("v1_note_cap", 3)
  capture_scene(1)
  local extras = S.scenes[1].data.voices[1].values
  assert_true(extras.freeze ~= nil, "a scene captures the extras")
  assert_equal(extras.note_cap, nil, "but not the note cap")
end)

-------------------------------------------------------------------------------
-- The envelope times (package 2g)
-------------------------------------------------------------------------------

-- Each voice's default times: its default type's envelope (3.8, package 0d)
local function default_envelope(S, voice)
  return S.lib.types.record(S.lib.types.default_key(voice)).envelope
end

test("attack and release default to each voice's times of 3.4", function()
  local context = load_strata()
  local S = started(context)
  assert_equal(S.lib.notes.NOTES.envelope, nil, "the times are the types' (3.8)")
  for voice = 1, S.constants.NUM_VOICES do
    local envelope = default_envelope(S, voice)
    assert_near(params:get("v" .. voice .. "_attack"), envelope.attack, 1e-9, "voice " .. voice .. " attack")
    assert_near(params:get("v" .. voice .. "_release"), envelope.release, 1e-9, "voice " .. voice .. " release")
  end
  assert_near(params:get("v1_attack"), 4, 1e-9); assert_near(params:get("v1_release"), 8, 1e-9)
  assert_near(params:get("v4_attack"), 8, 1e-9); assert_near(params:get("v4_release"), 12, 1e-9)
  assert_near(params:get("v6_attack"), 0.01, 1e-9); assert_near(params:get("v6_release"), 2, 1e-9)
  local a_min, a_max = param_range("v1_attack")
  local r_min, r_max = param_range("v1_release")
  assert_equal(a_min, 0.005); assert_equal(a_max, 30)
  assert_equal(r_min, 0.01); assert_equal(r_max, 30)
  for voice = 1, S.constants.NUM_VOICES do
    local rows = {}
    for _, row in ipairs(voice_page_rows(voice)) do rows[#rows + 1] = row.param_id or row.section end
    local text = table.concat(rows, ",")
    assert_true(text:find("v" .. voice .. "_note_cap,v" .. voice .. "_attack,v" .. voice .. "_release", 1, true)
      ~= nil, "attack and release follow note cap: " .. text)
  end
end)

test("a hand switch into Karplus sends its attack before the live synth and notes are replaced", function()
  local context = load_strata()
  local S = started(context)
  params:set("v1_attack", 1.5)
  params:set("v1_release", 7)
  local types = S.lib.types
  local karplus = types.record("karplus")
  types.turn(1, karplus.index - types.of(1).index)
  assert_near(params:get("v1_attack"), 1.5, 1e-9, "the pending turn leaves the sound alone")
  context.clear_engine_calls()
  types.flush(1)
  assert_near(params:get("v1_attack"), 0.01, 1e-9, "the new pluck's attack")
  assert_near(S.voices[1].values.attack, 0.01, 1e-9, "stored for subsequent notes")
  assert_near(params:get("v1_release"), 7, 1e-9, "the player's release")
  local attack
  for _, call in ipairs(context.engine_calls) do
    if call.name == "setVoiceParam" and call.args[1] == 0 and call.args[2] == "attackTime" then attack = call.args[3] end
    if call.name == "setVoiceType" and call.args[1] == 0 then break end
  end
  assert_equal(#context.calls_named("setVoiceType"), 1, "one replacement")
  assert_near(attack or -1, 0.01, 1e-9, "available when the replacement starts")
  params:set("v1_attack", 2)
  types.set(1, "karplus")
  params:lookup_param("v1_type"):bang()
  assert_near(params:get("v1_attack"), 2, 1e-9, "reselecting or re-sending the type keeps an edit")
  types.set(1, "fm")
  assert_near(params:get("v1_attack"), 2, 1e-9, "switching away keeps the attack")
end)

test("a stopped voice starts with the Karplus attack after a direct type change", function()
  local context = load_strata()
  local S = started(context)
  params:set("v3_attack", 3.25)
  context.clear_engine_calls()
  params:set("v3_type", S.lib.types.record("karplus").index)
  assert_near(params:get("v3_attack"), 0.01, 1e-9, "stored while stopped")
  assert_equal(#context.calls_named("setVoiceParam"), 0, "no attack sent while stopped")
  context.clear_engine_calls()
  toggle_voice(3)
  local attack
  for _, call in ipairs(context.calls_named("setVoiceParam")) do
    if call.args[1] == 2 and call.args[2] == "attackTime" then attack = call.args[3] end
  end
  assert_near(attack or -1, 0.01, 1e-9, "the next start")
end)

test("a scene, a voice preset and its undo restore the saved Karplus attack", function()
  local context = load_strata()
  local S = started(context)
  local presets, types = S.lib.voice_presets, S.lib.types
  types.set(1, "karplus")
  params:set("v1_attack", 1.5)
  capture_scene(1)
  assert_true(presets.save(1, 1, "slow pluck"), "save Karplus")
  assert_true(presets.save(2, 2, "fm"), "save another type")
  types.set(1, "fm")
  params:set("v1_attack", 3)
  recall_scene(1, 0)
  assert_near(params:get("v1_attack"), 1.5, 1e-9, "the scene's attack")
  assert_true(presets.load(1, 2), "leave Karplus")
  assert_true(S.lib.mutation.undo(), "undo the load")
  assert_near(params:get("v1_attack"), 1.5, 1e-9, "undo's attack")
  types.set(1, "fm")
  assert_true(presets.load(1, 1), "load Karplus")
  assert_near(params:get("v1_attack"), 1.5, 1e-9, "the voice preset's attack")
end)

test("a PSET's explicit Karplus attack survives either file order and a silent read", function()
  local context = load_strata({ data_subdir = "karplus_attack_read" })
  local S = started(context)
  local path = context.data_dir .. "karplus.pset"
  local type_line = '"v1_type": ' .. S.lib.types.record("karplus").index
  local attack_line = '"v1_attack": 1.5'
  for _, silent in ipairs({false, true}) do
    for _, lines in ipairs({{type_line, attack_line}, {attack_line, type_line}}) do
      S.lib.types.set(1, "fm")
      params:set("v1_attack", 3)
      h.write_text(path, table.concat(lines, "\n") .. "\n")
      context.clear_engine_calls()
      params:read(path, silent)
      for _, call in ipairs(context.calls_named("setVoiceParam")) do
        if call.args[1] == 0 and call.args[2] == "attackTime" then
          assert_true(call.args[3] > 1, "the load never injects a fast attack into the running voice")
        end
      end
      assert_equal(S.voices[1].name, "karplus")
      assert_near(S.voices[1].values.attack, 1.5, 1e-9, "the saved attack")
      assert_near(params:get("v1_attack"), 1.5, 1e-9, "the displayed attack")
    end
  end
end)

test("they reach the engine as attackTime and releaseTime, at a turn and at a start", function()
  local context = load_strata()
  local S = started(context)
  context.clear_engine_calls()
  params:set("v2_attack", 0.05)
  params:set("v2_release", 3)
  local sent = context.calls_named("setVoiceParam")
  assert_equal(#sent, 2, "one message each")
  assert_equal(sent[1].args[1], 1); assert_equal(sent[1].args[2], "attackTime"); assert_near(sent[1].args[3], 0.05, 1e-9)
  assert_equal(sent[2].args[2], "releaseTime"); assert_near(sent[2].args[3], 3, 1e-9)
  -- a stopped voice sends nothing at a turn
  context.clear_engine_calls()
  params:set("v3_attack", 0.5)
  assert_equal(#context.calls_named("setVoiceParam"), 0, "stopped: nothing")
  -- a start sends both after voiceOn
  context.clear_engine_calls()
  toggle_voice(3)
  local order, seen = {}, {}
  for index, call in ipairs(context.engine_calls) do
    if call.name == "voiceOn" then order.on = index end
    if call.name == "setVoiceParam" and (call.args[2] == "attackTime" or call.args[2] == "releaseTime") then
      seen[call.args[2]] = call.args[3]; order[call.args[2]] = index
    end
  end
  assert_near(seen.attackTime, 0.5, 1e-9, "the start sends the attack"); assert_near(seen.releaseTime, 6, 1e-9, "and the release")
  assert_true(order.attackTime > order.on and order.releaseTime > order.on, "after voiceOn")
  -- a sync of a running voice sends both
  context.clear_engine_calls()
  sync_voice_values_to_engine(2)
  local synced = {}
  for _, call in ipairs(context.calls_named("setVoiceParam")) do synced[call.args[2]] = call.args[3] end
  assert_near(synced.attackTime, 0.05, 1e-9, "a sync sends the attack"); assert_near(synced.releaseTime, 3, 1e-9)
end)

test("a scene without the times recalls each voice's default times", function()
  local context = load_strata()
  local S = started(context)
  params:set("v1_attack", 9)
  capture_scene(1)
  assert_near(S.scenes[1].data.voices[1].values.attack, 9, 1e-9, "a scene captures the attack")
  local scene = {populated = true, data = S.scenes[1].data}
  for voice = 1, S.constants.NUM_VOICES do
    scene.data.voices[voice].values.attack = nil
    scene.data.voices[voice].values.release = nil
  end
  fill_scene(scene)
  for voice = 1, S.constants.NUM_VOICES do
    local envelope = default_envelope(S, voice)
    assert_equal(scene.data.voices[voice].values.attack, envelope.attack, "voice " .. voice .. " attack")
    assert_equal(scene.data.voices[voice].values.release, envelope.release, "voice " .. voice .. " release")
  end
  scene.data.voices[1].values.attack = 2
  fill_scene(scene)
  assert_equal(scene.data.voices[1].values.attack, 2, "a stored value is kept (idempotent)")
end)

-- 3.8 (package 0d): each type's envelope is its def's attackTime and
-- releaseTime defaults, the def found by name in any engine file (a later
-- type's def is in a file of its own)
test("the engine's default times equal each type's envelope, paired by def name", function()
  load_strata()
  local S = local_value("S")
  local defaults = {}
  local listing = io.popen('ls lib/engine/*.sc lib/Engine_Strata.sc')
  for path in listing:lines() do
    local file = assert(io.open(path))
    local source = file:read("*a"); file:close()
    for name, body in source:gmatch("SynthDef%(\\(%w+), {(.-)}%)") do
      local attack, release = body:match("attackTime=([%d%.]+), releaseTime=([%d%.]+)")
      if attack then defaults[name] = {tonumber(attack), tonumber(release)} end
    end
  end
  listing:close()
  for _, record in ipairs(S.lib.types.list()) do
    local found = defaults[record.def]
    assert_true(found ~= nil, record.key .. ": its def " .. record.def .. " has default times")
    assert_equal(found[1], record.envelope.attack, record.key .. " attack")
    assert_equal(found[2], record.envelope.release, record.key .. " release")
  end
  local file = assert(io.open("lib/engine/StrataVoiceDefs.sc"))
  local text = file:read("*a"); file:close()
  local a_lo, a_hi = text:match("attackTimeRange { %^#%[([%d%.]+), ([%d%.]+)%] }")
  local r_lo, r_hi = text:match("releaseTimeRange { %^#%[([%d%.]+), ([%d%.]+)%] }")
  local a_min, a_max = param_range("v1_attack")
  local r_min, r_max = param_range("v1_release")
  assert_equal(tonumber(a_lo), a_min); assert_equal(tonumber(a_hi), a_max)
  assert_equal(tonumber(r_lo), r_min); assert_equal(tonumber(r_hi), r_max)
end)

-- Ruling 58 (#690): a scene recall that makes a running frozen buffer voice
-- a frozen synth voice (the scene's source the synth, its freeze on) cuts
-- and forgets the voice's held extra notes, as a freeze of a synth voice
-- does: otherwise the engine restarts them as voice synths under the frozen
-- ring, silent and holding pool room. Both orders a scene produces: the
-- freeze already on and unchanged by the recall, and the freeze turned on by
-- the same recall (its entry comes before the source's, while the voice is
-- still a buffer voice, so the freeze hook cuts nothing then). A later key-up
-- of a cut note sends nothing, as after a freeze. A switch outside a recall
-- unfreezes the voice (the freeze module's source-change hook) and keeps its
-- notes
test("a recall into a frozen synth voice cuts its held extra notes, as a freeze does (ruling 58)", function()
  for _, case in ipairs({"freeze already on", "freeze turned on by the recall", "a freeze of the synth voice"}) do
    local context = load_strata()
    local S = started(context)
    local notes = S.lib.notes
    local buffer = S.constants.SOURCE_SYNTH + 1
    context.midi.plug(1, "keys")
    if case ~= "a freeze of the synth voice" then
      params:set("v1_source", S.constants.SOURCE_SYNTH)
      params:set("v1_freeze", 1)
      capture_scene(1)                  -- voice 1 on its synth source, frozen
      params:set("v1_source", buffer)   -- the switch unfreezes it
      params:set("v1_freeze", case == "freeze already on" and 1 or 0)
    end
    for _, note in ipairs({60, 64, 67}) do context.midi.send(1, {type = "note_on", ch = 1, note = note, vel = 100}) end
    assert_equal(notes.held(1), 3, case .. ": the chord is held"); assert_equal(notes.pool_used(), 2)
    context.set_time(util.time() + 0.1)
    context.clear_engine_calls()
    if case == "a freeze of the synth voice" then params:set("v1_freeze", 1) else recall_scene(1) end
    assert_true(voice_uses_synth(1) and S.lib.freeze.is_frozen(1), case .. ": voice 1 is a frozen synth voice")
    local cuts = {}
    for _, call in ipairs(context.calls_named("noteOff")) do
      if call.args[1] == 0 then table.insert(cuts, call_text(call)) end
    end
    assert_equal(table.concat(cuts, " "), "noteOff(0, 1, 1) noteOff(0, 2, 1)", case .. ": each extra note cut, the own note not")
    assert_equal(notes.pool_used(), 0, case .. ": the pool's room back")
    assert_equal(notes.held(1), 1, case .. ": the own note alone")
    local own = notes.slots(1)[1]
    assert_true(own.slot == 1 and own.owner == "midi" and own.held, case .. ": the own note MIDI's, held")
    local broken = h.check_invariants()
    assert_equal(#broken, 0, case .. ": every invariant holds (" .. table.concat(broken, "; ") .. ")")
    -- a cut note's key lifted (latch, auto on a plain keyboard): nothing is sent
    context.clear_engine_calls()
    context.midi.send(1, {type = "note_off", ch = 1, note = 64, vel = 0})
    assert_equal(table.concat(calls(context), " "), "", case .. ": a cut note's key-up sends nothing")
  end
  -- outside a recall a switch unfreezes the voice and keeps its notes
  local context = load_strata()
  local S = started(context)
  context.midi.plug(1, "keys")
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  params:set("v1_freeze", 1)
  for _, note in ipairs({60, 64, 67}) do context.midi.send(1, {type = "note_on", ch = 1, note = note, vel = 100}) end
  context.clear_engine_calls()
  params:set("v1_source", S.constants.SOURCE_SYNTH)
  assert_true(not S.lib.freeze.is_frozen(1), "a switch outside a recall unfreezes")
  assert_equal(#context.calls_named("noteOff"), 0, "and cuts nothing")
  assert_equal(S.lib.notes.held(1), 3, "the chord is held"); assert_equal(S.lib.notes.pool_used(), 2)
end)

-- Ruling 59 (correcting ruling 58's build): what a recall does to a voice's
-- held extra notes is decided by what the voice is once the recall has
-- applied every entry. A running voice whose source the recall switches from
-- a buffer or the input to its synth, frozen or not before, the scene's
-- freeze on or off: only a voice that ends a frozen synth voice has its
-- extra notes cut (noteOff with cut 1) and forgotten; one that ends unfrozen
-- keeps them, as the voice synths the engine restarted them as. A fade's
-- landing (the transition's end applies the discrete values) follows the
-- same rule
test("a recall cuts a voice's held extra notes only when it ends a frozen synth voice (ruling 59)", function()
  local function chord_through(source_name, frozen_before, scene_freeze, transition)
    local what = string.format("%s, %s before, the scene's freeze %s%s", source_name,
      frozen_before == 1 and "frozen" or "not frozen", scene_freeze == 1 and "on" or "off",
      transition and ", at a fade's landing" or "")
    local context = load_strata()
    local S = started(context)
    local notes = S.lib.notes
    local source = source_name == "buffer" and S.constants.SOURCE_SYNTH + 1 or S.constants.SOURCE_INPUT
    context.midi.plug(1, "keys")
    params:set("v1_source", S.constants.SOURCE_SYNTH)
    params:set("v1_freeze", scene_freeze)
    capture_scene(1)                     -- voice 1 on its synth source, the scene's freeze
    params:set("v1_freeze", 0)
    params:set("v1_source", source)
    params:set("v1_freeze", frozen_before)
    for _, note in ipairs({60, 64, 67}) do context.midi.send(1, {type = "note_on", ch = 1, note = note, vel = 100}) end
    assert_equal(notes.held(1), 3, what .. ": the chord is held"); assert_equal(notes.pool_used(), 2)
    context.set_time(util.time() + 0.1)
    context.clear_engine_calls()
    if transition then
      recall_scene(1, transition)
      assert_equal(#context.calls_named("noteOff"), 0, what .. ": nothing cut during the fade")
      context.clock.run_for(transition + 0.5)
    else
      recall_scene(1)
    end
    assert_true(voice_uses_synth(1), what .. ": voice 1 ends on its synth source")
    assert_equal(S.lib.freeze.is_frozen(1), scene_freeze == 1, what .. ": with the scene's freeze")
    local cuts = {}
    for _, call in ipairs(context.calls_named("noteOff")) do
      if call.args[1] == 0 then table.insert(cuts, call_text(call)) end
    end
    local cut = scene_freeze == 1
    assert_equal(table.concat(cuts, " "), cut and "noteOff(0, 1, 1) noteOff(0, 2, 1)" or "",
      what .. (cut and ": each extra note cut" or ": nothing cut"))
    assert_equal(notes.pool_used(), cut and 0 or 2, what .. ": the pool")
    assert_equal(notes.held(1), cut and 1 or 3, what .. ": what Lua holds")
    for _, key in ipairs({64, 67}) do
      assert_equal(notes.find(1, "midi", 128 + key) ~= nil, not cut, what .. ": key " .. key .. (cut and " gone" or " held"))
    end
    local broken = h.check_invariants()
    assert_equal(#broken, 0, what .. ": every invariant holds (" .. table.concat(broken, "; ") .. ")")
  end
  for _, source_name in ipairs({"buffer", "input"}) do
    for _, frozen_before in ipairs({0, 1}) do
      for _, scene_freeze in ipairs({0, 1}) do chord_through(source_name, frozen_before, scene_freeze) end
    end
  end
  chord_through("buffer", 1, 0, 1.0)
  chord_through("buffer", 1, 1, 1.0)
end)

-------------------------------------------------------------------------------
-- 3.6's note hooks (design §0.1, package 0a)
-------------------------------------------------------------------------------

-- Register a note hook "log" that records each call as
-- "<kind> <voice> <slot> <owner> <key> <pitch> <velocity>"; returns the log
-- and a function counting one kind
local function hook_log(S, name)
  local log = {}
  local function entry(kind)
    return function(voice, slot, played)
      table.insert(log, string.format("%s %d %d %s %s %g %g", kind, voice, slot, played.owner, tostring(played.key),
        played.pitch, played.velocity))
    end
  end
  S.register_note_hook({ name = name or "log", started = entry("started"), ended = entry("ended"),
    moved = entry("moved"), expressed = entry("expressed") })
  local function count(kind)
    local n = 0
    for _, line in ipairs(log) do
      if line:find("^" .. kind .. " ") then n = n + 1 end
    end
    return n
  end
  return log, count
end

test("a note's start, move, end and expression reach the note hooks", function()
  local context = load_strata()
  local S = started(context)
  local log = hook_log(S)
  play(context, 1, 7740, 60)
  assert_equal(table.concat(log, "; "), "started 1 1 midi 7740 60 0.5", "the own note started")
  log[1] = nil
  play(context, 1, 7740, 62, { velocity = 0.25 })
  assert_equal(table.concat(log, "; "), "moved 1 1 midi 7740 62 0.25", "re-pitched in place: moved alone")
  log[1] = nil
  play(context, 1, 7741, 64); play(context, 1, 7741, 65)
  assert_equal(table.concat(log, "; "), "started 1 2 midi 7741 64 0.5; moved 1 2 midi 7741 65 0.5",
    "an extra note started, then moved")
  for index = #log, 1, -1 do log[index] = nil end
  S.lib.notes.set_expression(1, 1, { bend = 1.5 })
  S.lib.notes.set_expression(1, 1, { bend = 1.25 })
  assert_equal(table.concat(log, "; "), "expressed 1 1 midi 7740 62 0.25", "expressed once until the flush")
  lfo_step(context)
  S.lib.notes.set_expression(1, 1, { bend = 1 })
  assert_equal(#log, 2, "after the flush, expressed again")
  for index = #log, 1, -1 do log[index] = nil end
  S.lib.notes.release(1, "midi", 7741)
  S.lib.notes.release(1, "midi", 7740)
  assert_equal(table.concat(log, "; "), "ended 1 2 midi 7741 65 0.5; ended 1 1 midi 7740 62 0.25", "each ended once")
  S.lib.notes.release(1, "midi", 7740)
  assert_equal(#log, 2, "a second release ends nothing")
end)

test("a stolen, parked, cut and forgotten note ends for the hooks", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  notes.set_pool(2)
  local log = hook_log(S)
  local function take() local text = table.concat(log, "; "); for i = #log, 1, -1 do log[i] = nil end; return text end
  -- a steal: the victim ends before the new note starts
  play(context, 1, 1, 60); play(context, 1, 2, 64)
  later(context, 0.01)
  play(context, 2, 1, 60); play(context, 2, 2, 64)
  later(context, 0.1)
  take()
  play(context, 2, 3, 67)
  assert_equal(take(), "ended 1 2 midi 2 64 0.5; started 2 3 midi 3 67 0.5", "the victim ends first")
  -- an own note parked by its release under held extras ends; its next play starts
  notes.release(2, "midi", 1)
  assert_equal(take(), "ended 2 1 midi 1 60 0.5", "parked: ended")
  play(context, 2, 9, 62)
  assert_equal(take(), "started 2 1 midi 9 62 0.5", "the parked slot plays again: started")
  notes.release(2, "midi", 9)
  assert_equal(take(), "ended 2 1 midi 9 62 0.5", "parked again")
  -- a voice stop: each held note ends, the parked one not a second time
  toggle_voice(2)
  assert_equal(take(), "ended 2 2 midi 2 64 0.5; ended 2 3 midi 3 67 0.5", "the stop ends the held extras only")
  -- a freeze: each extra ends
  params:set("v1_freq", 220)
  later(context, 0.1)
  local slot = play(context, 1, 4, 67)
  take()
  params:set("v1_freeze", 1)
  assert_equal(take(), "ended 1 " .. slot .. " midi 4 67 0.5", "the freeze cuts the extra")
  params:set("v1_freeze", 0)
  -- a smaller pool: each note it drops ends
  local fifth = play(context, 1, 5, 69)
  later(context, 0.01)
  local sixth = play(context, 1, 6, 71)
  take()
  notes.set_pool(0)
  assert_equal(take(), "ended 1 " .. sixth .. " midi 6 71 0.5; ended 1 " .. fifth .. " midi 5 69 0.5",
    "the newest dropped first")
end)

test("starts and ends balance after every path", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  local _, count = hook_log(S)
  notes.set_pool(3)
  -- moves, parks, steals, a cap's steal in place, a freeze, a smaller pool,
  -- forget_owner and forget, across two owners
  play(context, 1, 1, 60); play(context, 1, 1, 61); play(context, 1, 2, 64); play(context, 1, 3, 67, { owner = "seq" })
  later(context, 0.1)
  play(context, 2, 1, 60); play(context, 2, 2, 62); play(context, 2, 3, 64)
  notes.release(1, "midi", 1)
  later(context, 0.1)
  play(context, 1, 4, 65)
  params:set("v2_note_cap", 2)
  later(context, 0.1)
  play(context, 2, 5, 66); play(context, 2, 6, 67)
  notes.forget_owner(1, "seq")
  notes.forget(2, "midi", 1)
  params:set("v1_freq", 220); params:set("v1_freeze", 1); params:set("v1_freeze", 0)
  play(context, 1, 7, 70); play(context, 1, 8, 72)
  notes.set_pool(1)
  play(context, 3, 1, 60, { quiet = true }); toggle_voice(3); play(context, 3, 2, 62)
  for voice = 1, S.constants.NUM_VOICES do
    if S.voices[voice].active then toggle_voice(voice) end
  end
  assert_true(count("started") > 8, "the paths started " .. count("started") .. " notes")
  assert_equal(count("ended"), count("started"), "every start has its end")
end)

test("a hook that raises is contained and the note still plays", function()
  local context = load_strata()
  local S = started(context)
  S.register_note_hook({ name = "raises", started = function() error("boom") end })
  local log = hook_log(S, "after")
  local printed = #context.printed
  play(context, 1, 1, 60)
  context.clear_engine_calls()
  play(context, 1, 2, 64); play(context, 1, 3, 67)
  assert_equal(#context.calls_named("noteOn"), 2, "the noteOns went")
  assert_equal(#log, 3, "the other hook ran each time")
  local lines = {}
  for index = printed + 1, #context.printed do
    if context.printed[index]:find("note hook raises started", 1, true) then table.insert(lines, context.printed[index]) end
  end
  assert_equal(#lines, 1, "one console line for the same error")
  h.claim_script_errors(context, 1, "strata: note hook raises started failed: ", "boom")
  assert_equal(S.lib.notes.held(1), 3, "every note is held")
end)

-------------------------------------------------------------------------------
-- 3.7's regions, a note that plays to its end and the grid's owner (package 2b)
-------------------------------------------------------------------------------

test("an extra slot's region goes before its noteOn, and a slot that never had one sends nothing new", function()
  local context = load_strata()
  local S = started(context)
  local only = { noteRegion = true, noteOn = true }
  local function texts()
    local list = {}
    for _, call in ipairs(context.engine_calls) do if only[call.name] then list[#list + 1] = call_text(call) end end
    return table.concat(list, " ")
  end
  params:set("v1_note_cap", 2)  -- one extra slot: each note below takes it
  play(context, 1, 1, 60)
  context.clear_engine_calls()
  play(context, 1, 2, 64)
  assert_equal(texts(), "noteOn(0, 1, 64, 329.6276, 1.2599, 0.5)", "no region, never one: nothing new")
  S.lib.notes.release(1, "midi", 2)
  context.clear_engine_calls()
  play(context, 1, 3, 64, { region = { 0.25, 0.5 } })
  assert_equal(texts(), "noteRegion(0, 1, 0.25, 0.5) noteOn(0, 1, 64, 329.6276, 1.2599, 0.5)", "its region first")
  context.clear_engine_calls()
  play(context, 1, 3, 65, { region = { 0.5, 0.25 } })
  assert_equal(texts(), "noteRegion(0, 1, 0.5, 0.25) noteOn(0, 1, 65, 349.2282, 1.3348, 0.5)",
    "re-pitched in place with another region: sent again")
  S.lib.notes.release(1, "midi", 3)
  context.clear_engine_calls()
  play(context, 1, 4, 64)
  assert_equal(texts(), "noteRegion(0, 1, 0, 0) noteOn(0, 1, 64, 329.6276, 1.2599, 0.5)", "the slot's region cleared")
  assert_equal(play(context, 1, 5, 64, { region = { 0.5, 0 } }), nil, "a length of 0 is refused")
  assert_equal(play(context, 1, 5, 64, { region = { -0.1, 0.5 } }), nil, "a start below 0")
  assert_equal(play(context, 1, 5, 64, { to_end = 0 / 0 }), nil, "a to_end that is not finite")
end)

test("a note held to its end ignores its key's release and goes at its time", function()
  local context = load_strata()
  local S = started(context)
  play(context, 1, 1, 60)
  play(context, 1, 2, 64, { to_end = 0.5, hold_to_end = true })
  play(context, 1, 3, 67, { to_end = 0.5 })
  context.clear_engine_calls()
  assert_equal(S.lib.notes.release(1, "midi", 2), false, "held to its end: the release leaves it")
  assert_equal(#context.engine_calls, 0)
  context.clock.run_for(0.4)
  assert_equal(#context.calls_named("noteOff"), 0, "not yet")
  context.clock.run_for(0.1 + 2 / 48)
  local offs = {}
  for _, call in ipairs(context.calls_named("noteOff")) do offs[#offs + 1] = call_text(call) end
  assert_equal(table.concat(offs, " "), "noteOff(0, 1, 0) noteOff(0, 2, 0)", "both released by their time")
  -- the timer alone: a key's release ends a note without hold_to_end sooner
  play(context, 1, 4, 64, { to_end = 0.5 })
  context.clear_engine_calls()
  assert_true(S.lib.notes.release(1, "midi", 4), "released at once")
  context.clock.run_for(1)
  assert_equal(#context.calls_named("noteOff"), 1, "and once")
end)

test("own_only takes the own note, and the own region is sent only when it changes", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  assert_equal(notes.own_region(1), nil, "none at start")
  play(context, 1, 1, 60)
  play(context, 1, 2, 64)
  context.clear_engine_calls()
  assert_equal(play(context, 1, 3, 60, { own_only = true, region = { 0.5, 0.25 } }), 1, "slot 1 though one is held")
  assert_equal(call_text(context.engine_calls[2]), "setGrainParam(0, regionStart, 0.5)")
  assert_equal(call_text(context.engine_calls[3]), "setGrainParam(0, regionLength, 0.25)")
  local copy = notes.own_region(1)
  copy[1] = 0.9
  assert_equal(notes.own_region(1)[1], 0.5, "a copy")
  context.clear_engine_calls()
  notes.set_own_region(1, { 0.5, 0.25 })
  assert_equal(#context.engine_calls, 0, "unchanged: nothing")
  notes.set_own_region(1, nil)
  assert_equal(call_text(context.engine_calls[2]), "setGrainParam(0, regionLength, 0)", "a clear")
  -- a stopped voice keeps it for its start, which sends it
  notes.set_own_region(3, { 0.25, 0.25 })
  assert_equal(#context.calls_named("setGrainParam"), 2, "voice 3 is stopped: nothing sent")
  assert_equal(notes.own_region(3)[1], 0.25)
end)

-- 3.9 (#909): the grain-restart hook tells a running voice's switch from a
-- start by its reason: a switch ends the voice's regions (they were the
-- old slot's), a start keeps the own region its sync sends
test("a running voice's source switch ends its regions, a start keeps its own", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  params:set("v1_source", 2)
  notes.set_own_region(1, { 0.5, 0.25 })
  assert_equal(play(context, 1, 2, 64, { extra_only = true, region = { 0.25, 0.25 } }), 2, "an extra note with a region")
  context.clear_engine_calls()
  params:set("v1_source", 3)
  assert_equal(notes.own_region(1), nil, "the switch forgets the own region")
  local released = {}
  for _, call in ipairs(context.calls_named("noteOff")) do released[#released + 1] = call_text(call) end
  assert_equal(table.concat(released, " "), "noteOff(0, 1, 0)", "and releases the extra note with a region")
  assert_equal(notes.find(1, "midi", 2), nil, "which is forgotten")
  notes.set_own_region(3, { 0.25, 0.25 })
  toggle_voice(3)
  assert_true(S.voices[3].active, "voice 3 starts")
  assert_equal(notes.own_region(3)[1], 0.25, "a start keeps the own region it starts with")
end)

test("the grid owns notes of its own, and a steal of the owner's kind takes its slot", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  assert_equal(notes.NOTES.owners.grid, true)
  assert_equal(play(context, 1, 101, 60, { owner = "grid" }), 1, "a grid key's note")
  S.lib.notes.set_pool(1)
  local function steals(owner, key) return owner == "seq" and type(key) == "string" end
  assert_equal(play(context, 1, "slice1", 64, { owner = "seq", extra_only = true, steals = steals }), 2)
  later(context, 0.1)
  context.clear_engine_calls()
  assert_equal(play(context, 1, "slice3", 65, { owner = "seq", extra_only = true, steals = steals }), 2, "its slot")
  assert_equal(call_text(context.calls_named("noteOff")[1]), "noteOff(0, 1, 1)", "the older one cut")
  assert_equal(notes.find(1, "seq", "slice1"), nil)
  assert_equal(play(context, 1, "x", 66, { owner = "seq", extra_only = true, steals = function() return false end }),
    nil, "nothing it may steal: refused")
end)

-- 2b's review, Important 2: the engine keeps a slot's region across a voice's
-- stop (only alloc and the area's stop clear it), so Lua's record does too
test("a slot's region outlives the voice's stop: the next plain note in it clears it first", function()
  local context = load_strata()
  local S = started(context)
  params:set("v1_note_cap", 2)
  play(context, 1, 1, 60)
  play(context, 1, 2, 64, { region = { 0.5, 0.25 } })
  toggle_voice(1)
  toggle_voice(1)
  play(context, 1, 3, 60)
  context.clear_engine_calls()
  play(context, 1, 4, 64)
  local texts = {}
  for _, call in ipairs(context.engine_calls) do
    if call.name == "noteRegion" or call.name == "noteOn" then texts[#texts + 1] = call_text(call) end
  end
  assert_equal(table.concat(texts, " "), "noteRegion(0, 1, 0, 0) noteOn(0, 1, 64, 329.6276, 1.2599, 0.5)",
    "the slot's slice cleared before the plain note")
end)

-- 2b's review, Important 1: the own note held to its end ends at its time,
-- as an extra note does (its record goes: nothing is held after it)
test("an own note held to its end ends at its time", function()
  local context = load_strata()
  local S = started(context)
  local ended = {}
  S.register_note_hook({ name = "probe end", ended = function(voice, slot, note)
    ended[#ended + 1] = voice .. ":" .. slot .. ":" .. tostring(note.key)
  end })
  play(context, 1, 1, 60, { to_end = 0.5, hold_to_end = true, region = { 0.25, 0.25 } })
  assert_equal(S.lib.notes.release(1, "midi", 1), false, "its key's release leaves it")
  assert_true(S.lib.notes.plays_to_end(1))
  context.clock.run_for(0.4)
  assert_equal(S.lib.notes.held(1), 1, "not yet")
  context.clock.run_for(0.1 + 2 / 48)
  assert_equal(S.lib.notes.held(1), 0, "its record went at its time")
  assert_true(not S.lib.notes.plays_to_end(1))
  assert_equal(table.concat(ended, " "), "1:1:1", "ended once")
  context.clock.run_for(1)
  assert_equal(#ended, 1, "and once only")
end)


-- The Wave 2 landing: a one-shot pass is read from S.lib.scan at each use,
-- never checked to be there, so a missing scan module fails loudly
test("without the scan a one-shot pass fails loudly", function()
  load_strata()
  local S = local_value("S")
  local scan = S.lib.scan
  S.lib.scan = nil
  local ok, err = pcall(S.lib.notes.pass_seconds, 1, 0.5)
  S.lib.scan = scan
  assert_true(not ok and tostring(err):find("scan", 1, true) ~= nil, "no S.lib.scan: an error: " .. tostring(err))
end)

-- The final review's M-5 (design §3.4): S.lib.notes is the own region's one
-- sender, a voice sync's send of it included: no other Lua file names its
-- two grain params
test("only lib/notes.lua sends the own region's grain params", function()
  local found = {}
  for _, source in ipairs(h.read_lua_sources()) do
    if source.path ~= "lib/notes.lua" then
      for _, name in ipairs({"regionStart", "regionLength"}) do
        if source.text:find('"' .. name .. '"', 1, true) then found[#found + 1] = source.path .. " " .. name end
      end
    end
  end
  assert_equal(table.concat(found, "; "), "", "the own region's sends")
end)

-- 3.8 (package 1d): an extra note on a voice source is an input voice's
-- note: its rate from 60, as its grain pitch
test("an extra note on a voice source plays its rate as an input voice's", function()
  local context = load_strata()
  local S = started(context)
  params:set("v1_source", S.constants.SOURCE_VOICE_FIRST + 1)
  assert_near(S.lib.notes.note_values(1, 72).rate, 2, 1e-9, "72 is rate 2, from 60")
  play(context, 1, 1, 60)
  assert_near(params:get("v1_grain_pitch"), 1, 1e-9, "the own note at 60 plays grain pitch 1")
  context.clear_engine_calls()
  play(context, 1, 2, 67)
  local on = context.calls_named("noteOn")
  assert_equal(#on, 1, "an extra note")
  assert_near(on[1].args[5], 2 ^ (7 / 12), 1e-9, "67 over 60")
end)

-- 3.8 (design §4.3, package 2b): on an arpeggiating voice a further note is
-- the arpeggiator's, never a slot
test("play on an arpeggiating voice returns NOTES.arp_slot and takes no slot", function()
  local context = load_strata()
  local S = started(context)
  local notes = S.lib.notes
  params:set("v1_arp", S.lib.arp.ARP.mode_index.up)
  assert_equal(play(context, 1, 1, 60), 1, "the first note: the own note")
  context.clear_engine_calls()
  assert_equal(play(context, 1, 2, 64), notes.NOTES.arp_slot, "the second: the arpeggiator's")
  assert_equal(notes.NOTES.arp_slot, 0, "0: truthy, never 1")
  assert_equal(#context.calls_named("noteOn") + #context.calls_named("noteExpression"), 0, "no note command")
  assert_equal(notes.pool_used(), 0, "no place in the pool"); assert_equal(notes.held(1), 1, "slot 1 alone")
  assert_equal(notes.find(1, "midi", 2), nil, "find does not find it")
  assert_equal(#notes.slots(1), 1, "one slot used")
  -- extra_only (a step chord's further note) and quiet go the same way; own_only never
  assert_equal(play(context, 1, 3, 67, {owner = "seq", extra_only = true}), 0, "extra_only: the arpeggiator's")
  assert_equal(play(context, 1, 4, 72, {own_only = true}), 1, "own_only: the own note")
  -- a stopped voice: slot 1, as ever
  params:set("v3_arp", S.lib.arp.ARP.mode_index.up)
  assert_equal(play(context, 3, 1, 60, {quiet = true}), 1, "a stopped voice's note is its own")
end)

-- 2b's fix round 1 (the review's minor 2): the seam's two other branches
test("on an arpeggiating voice with slot 1 free, an extra_only note is the arpeggiator's, never a slot", function()
  local context = load_strata()
  local S = started(context)
  params:set("v1_arp", S.lib.arp.ARP.mode_index.up)
  assert_true(S.lib.notes.slots(1)[1] == nil, "slot 1 free on a running voice")
  context.clear_engine_calls()
  assert_equal(play(context, 1, 2, 64, {owner = "seq", extra_only = true}), S.lib.notes.NOTES.arp_slot, "the list's")
  assert_equal(#context.calls_named("noteOn"), 0, "no noteOn"); assert_equal(S.lib.notes.pool_used(), 0)
end)

test("a key in the list played again with slot 1 free becomes the own note and leaves the list", function()
  local context = load_strata()
  local S = started(context)
  local notes, arp = S.lib.notes, S.lib.arp
  params:set("v1_arp", arp.ARP.mode_index.up)
  play(context, 1, 1, 60); play(context, 1, 2, 64)
  assert_equal(#arp.held(1), 1, "E in the list")
  notes.release(1, "midi", 1)  -- the own note's record goes; it sounds on
  assert_equal(play(context, 1, 2, 64), 1, "E again: the own note")
  assert_equal(#arp.held(1), 0, "and no longer in the list")
end)

-- The list holds pitches alone: a slice's note (a region) plays in its slot
test("a note with a region (a slice) on an arpeggiating voice keeps its slot", function()
  local context = load_strata()
  local S = started(context)
  params:set("v1_arp", S.lib.arp.ARP.mode_index.up)
  play(context, 1, 1, 60)
  context.clear_engine_calls()
  local slot = play(context, 1, 2, 60, {owner = "grid", region = {0.25, 0.25}})
  assert_equal(slot, 2, "an extra slot")
  assert_equal(#context.calls_named("noteOn"), 1, "its noteOn")
  assert_equal(#S.lib.arp.held(1), 0, "nothing in the list")
  -- turned on again over it, the arpeggiator leaves it in its slot
  params:set("v1_arp", S.lib.arp.ARP.mode_index.off)
  play(context, 1, 3, 64)
  context.clear_engine_calls()
  params:set("v1_arp", S.lib.arp.ARP.mode_index.up)
  assert_equal(S.lib.notes.find(1, "grid", 2), 2, "the slice's note keeps its slot")
  assert_equal(#context.calls_named("noteOff"), 1, "the plain extra note alone is cut")
  assert_equal(#S.lib.arp.held(1), 1, "and is in the list")
end)

test("release, release_owner, forget_owner, forget and release_all reach the arpeggiator's entries", function()
  local context = load_strata()
  local S = started(context)
  local notes, arp = S.lib.notes, S.lib.arp
  local function keys(voice)
    local list = {}
    for _, entry in ipairs(arp.held(voice)) do list[#list + 1] = entry.owner .. tostring(entry.key) end
    return table.concat(list, " ")
  end
  params:set("v1_arp", arp.ARP.mode_index.up)
  play(context, 1, 1, 60); play(context, 1, 2, 64); play(context, 1, 3, 67); play(context, 1, 4, 70, {owner = "seq"})
  play(context, 1, 5, 72, {owner = "grid"})
  assert_equal(keys(1), "midi2 midi3 seq4 grid5", "four held")
  context.clear_engine_calls()
  assert_equal(notes.release(1, "midi", 2), true, "release: true"); assert_equal(keys(1), "midi3 seq4 grid5")
  assert_equal(notes.release(1, "midi", 2), false, "a second release: false")
  assert_equal(#context.calls_named("noteOff"), 0, "no noteOff")
  notes.release_owner(1, "seq"); assert_equal(keys(1), "midi3 grid5", "release_owner")
  assert_equal(notes.forget(1, "grid", 5), true, "forget: true"); assert_equal(keys(1), "midi3")
  notes.forget_owner(1, "midi"); assert_equal(keys(1), "", "forget_owner")
  assert_true(notes.slots(1)[1] == nil, "the own note was MIDI's: dropped, sounding on")
  play(context, 1, 6, 60); play(context, 1, 7, 64)
  notes.release_all(1); assert_equal(keys(1), "", "release_all")
  play(context, 1, 6, 60); play(context, 1, 7, 64)
  toggle_voice(1); assert_equal(keys(1), "", "the voice's stop")
  assert_equal(#context.calls_named("noteOff"), 0, "never a noteOff")
end)

end
