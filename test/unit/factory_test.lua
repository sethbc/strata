-- test/unit/factory_test.lua
-- The factory sets (3.8, design §9, package 4d): lib/factory.lua's index,
-- its rig list, the PSET-form parser, the load (copy, settings, backup,
-- params, side files, flash, marker), the first run and its marker
-- (factory.data), and the load clock's cleanup. Every test that loads a set
-- copies test/fixtures/factory/ into a script folder of its own first
-- (ruling 53), so no failing read can rename a tracked file
-- Run alone: lua test/run.lua factory

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local load_strata, local_value, finish_startup = h.load_strata, h.local_value, h.finish_startup
local write_text, file_text, data_root, shell_quote = h.write_text, h.file_text, h.data_root, h.shell_quote
local assert_near, scramble_state = h.assert_near, h.scramble_state
local show_page, next_frame, hint_text = h.show_page, h.next_frame, h.hint_text
local function note_freq(note) return 440 * 2 ^ ((note - 69) / 12) end

local FIXTURE = h.repo_root .. "/test/fixtures/factory/"

local function factory() return local_value("S").lib.factory end

local function lines_with(context, text)
  local found = {}
  for _, line in ipairs(context.printed) do
    if line:find(text, 1, true) then table.insert(found, line) end
  end
  return found
end

-- A copy of the fixture as a script folder of its own: <dir>factory/index.data,
-- <dir>factory/dusk/... (ruling 53)
local copies = 0
local function script_copy()
  copies = copies + 1
  local dir = data_root .. "factory-script-" .. copies .. "/"
  os.execute("mkdir -p " .. shell_quote(dir .. "factory"))
  os.execute("cp -R " .. shell_quote(FIXTURE) .. ". " .. shell_quote(dir .. "factory/"))
  return dir
end

-- The copy's index rewritten: sets ({key, name, version} each; dusk at 1
-- when nil) and first_run (none when nil)
local function write_index(dir, sets, first_run)
  write_text(dir .. "factory/index.data", h.tabutil_text({ version = 1,
    sets = sets or { { key = "dusk", name = "dusk", version = 1 } }, first_run = first_run }))
end

-- A file of the copy's set (dusk unless key), its text replaced
local function write_set_file(dir, name, text, key)
  write_text(dir .. "factory/" .. (key or "dusk") .. "/" .. name, text)
end

-- A started session over a copy of the fixture whose index names no first
-- run (opts.first_run keeps the fixture's), on opts.data_subdir when given;
-- opts.prepare(dir) runs on the copy first, opts.unstarted leaves the
-- start-up clock waiting
local function session(opts)
  opts = opts or {}
  local dir = opts.script_dir or script_copy()
  if not opts.first_run and not opts.script_dir then write_index(dir) end
  if opts.prepare then opts.prepare(dir) end
  local context = load_strata({ script_dir = dir, data_subdir = opts.data_subdir })
  if not opts.unstarted then finish_startup(context) end
  return context, local_value("S"), dir
end

-- Step the clocks until the load's clock has ended
local function run_load(context)
  for _ = 1, 1000 do
    if not factory().loading() then return end
    context.clock.advance()
  end
  error("the load never ended")
end

local function install_dir(context, version)
  return context.audio_dir .. "strata/factory/dusk-" .. (version or 1) .. "/"
end
local function marker(context) return local_value("S").lib.data_files.read(context.data_dir .. "strata/factory.data") end
-- The version factory.data marks dusk loaded at, or nil
local function marked(context)
  local held = marker(context)
  return held and held.loaded and held.loaded.dusk
end
local function live_scenes(context) return context.data_dir .. "strata/scenes.data" end
local function folder_of(context) return context.data_dir:match("([^/]+)/$") end

-- The set's lines: the fixture's audio lines, then extra (a list of lines)
local function set_params(extra)
  local lines = { "-- dusk", '"buf1_file": pad.wav', '"buf2_file": bell.wav', '"buf3_file": drone.wav' }
  for _, line in ipairs(extra or {}) do lines[#lines + 1] = line end
  return table.concat(lines, "\n") .. "\n"
end

-- Voices running exactly those of the list `running`, each toggled as needed
local function run_voices(running)
  local S, wanted = local_value("S"), {}
  for _, voice in ipairs(running) do wanted[voice] = true end
  for voice = 1, S.constants.NUM_VOICES do
    if S.voices[voice].active ~= (wanted[voice] == true) then toggle_voice(voice) end
  end
end

-- The running voices' numbers, joined ("3 4")
local function running_voices()
  local S, list = local_value("S"), {}
  for voice = 1, S.constants.NUM_VOICES do
    if S.voices[voice].active then list[#list + 1] = voice end
  end
  return table.concat(list, " ")
end

-- The copy's set.scenes.data made by the script's own save (4.0): a session
-- of its own captures each slot of `slots` ({[slot] = the voices running})
-- and writes a PSET, whose scenes side file replaces the set's
local function write_set_scenes(dir, slots)
  local builder = load_strata(); finish_startup(builder)
  for slot, running in pairs(slots) do
    run_voices(running)
    capture_scene(slot)
  end
  params:write(builder.data_dir .. "set-scenes.pset")
  write_set_file(dir, "set.scenes.data", assert(file_text(builder.data_dir .. "set-scenes.scenes.data")))
  cleanup()
end

-- The player's own scene 1, voice 5 alone, then voices 1 and 2 running as
-- the start leaves them: a recall of the player's table shows
local function player_scene()
  run_voices({ 5 })
  capture_scene(1)
  run_voices({ 1, 2 })
end

-- The samples.data entry's settings of path, or nil
local function stored_settings(context, path)
  context.clock.run_for(0.11)  -- the store's write waits 0.1 s
  local saved = local_value("S").lib.data_files.read(context.data_dir .. "strata/samples.data")
  for _, entry in ipairs(saved and saved.files or {}) do
    if entry.path == path then return entry.settings end
  end
  return nil
end

-- The rig groups' params, walked from each group's param for its n params
local function group_params(group_id)
  local ids = {}
  for index, param in ipairs(params.params) do
    if param.t == params.tGROUP and param.id == group_id then
      for offset = 1, param.n do ids[#ids + 1] = params.params[index + offset].id end
    end
  end
  return ids
end

test("every rig group's params are rig, and no other Strata param is", function()
  local context = load_strata(); finish_startup(context)
  local rig = factory().FACTORY.rig
  local in_group = {}
  for _, group_id in ipairs(rig.groups) do
    local ids = group_params(group_id)
    assert_true(#ids > 0, "the group " .. group_id .. " is in the menu with its params")
    for _, id in ipairs(ids) do
      in_group[id] = true
      assert_true(factory().is_rig(id), group_id .. "'s " .. id .. " is rig")
    end
  end
  -- of Strata's own params outside those groups, only the five named in
  -- between are rig (#1291: the scene overwrite interval is the player's;
  -- #1910: so are the action quantize and the scrub friction)
  local between = { tempo = true, seq_follow_transport = true, scene_confirm_seconds = true, quantize_actions = true,
    scrub_friction = true }
  for _, id in ipairs(local_value("S").lib.params_setup.record_param_ids()) do
    if not in_group[id] and between[id] then
      assert_true(factory().is_rig(id), id .. " is rig")
    elseif not in_group[id] then
      assert_true(not factory().is_rig(id), id .. " is a sound param outside the rig groups, but it matches a "
        .. "FACTORY.rig pattern: rename it or rule on it")
    end
  end
  for _, id in ipairs({ "scene_sequencer_enabled", "mutation_enabled", "v1_solo", "v7_solo", "record_duration",
    "record_level", "v1_freq", "delay_mix" }) do
    assert_true(params.lookup[id] ~= nil, id .. " is a param")
    assert_equal(factory().is_rig(id), false, id .. " is sound")
  end
  for _, id in ipairs({ "midi_device", "v2_out_port", "v7_zone_high", "record_source", "input_follow_gain", "tempo",
    "seq_follow_transport", "tapeloop_level", "crow_out1_source" }) do
    assert_equal(factory().is_rig(id), true, id .. " is rig")
  end
end)

-- 4.0: the loader's test for a param a set may set is the module's, so the
-- packer asks the loader and cannot drift from it
test("sound_param is the loader's test", function()
  load_strata()
  assert_equal(factory().sound_param(params:lookup_param("v1_amp")), true)
  assert_equal(factory().sound_param(params:lookup_param("delay_clear")), false)  -- a trigger
  assert_equal(factory().sound_param(params:lookup_param("tempo")), false, "a rig param")
  assert_equal(factory().sound_param(nil), false, "no param")
end)

-- 4.0: the loader's rule for a file of a set's audio folder is the module's,
-- so the packer asks the loader which names a set may hold
test("is_file_name is the loader's rule for a set's file", function()
  load_strata()
  local is_file_name = factory().is_file_name
  assert_equal(type(is_file_name), "function", "a field of the loader")
  for _, name in ipairs({"tone.wav", "my loop.wav", " lead.wav"}) do
    assert_equal(is_file_name(name), true, name .. " is a bare name")
  end
  for _, name in ipairs({"", ".", "..", "audio/tone.wav", "/tone.wav"}) do
    assert_equal(is_file_name(name), false, "\"" .. name .. "\" is no file of the set's audio")
  end
  assert_equal(is_file_name(nil), false, "no name")
end)

-- A value of param other than its load default, or nil: a control's at a
-- quarter or three quarters of its range, a number's or an option's next
-- (or previous), a binary's other, a text param a probe text (a text with
-- no load default is kept by any load: moved, it shows nothing else
-- touches it); none for a file param, a trigger or a param saved nowhere
local function off_default(param)
  if param.t == params.tTEXT and param.save ~= false then return "factory probe" end
  local default = local_value("S").lib.params_setup.load_default(param)
  if default == nil then return nil end
  if param.t == params.tCONTROL then
    local quarter = param.controlspec:map(0.25)
    if math.abs(quarter - default) > 1e-6 then return quarter end
    return param.controlspec:map(0.75)
  end
  if param.t == params.tNUMBER then return default + 1 <= param.max and default + 1 or default - 1 end
  if param.t == params.tOPTION then return default < param.count and default + 1 or default - 1 end
  if param.t == params.tBINARY then return 1 - default end
  return nil
end

-- 4d fix round 1: one param of every rig group and every rig pattern, each
-- moved off its default, survives a load whose set.params names none of
-- them, and no action of theirs runs during the load (no engine, MIDI,
-- crow, ii or tape send)
test("a load never sets a rig param to its default", function()
  local context, S = session()
  local rig = factory().FACTORY.rig
  local chosen, order = {}, {}
  -- the first param of ids that can be moved off its default, moved
  local function pick(ids, where)
    for _, id in ipairs(ids) do
      if not chosen[id] then
        local param = params:lookup_param(id)
        local value = off_default(param)
        if value ~= nil then
          params:set(id, value)
          if params:get(id) ~= S.lib.params_setup.load_default(param) then
            chosen[id] = { value = params:get(id), where = where, actions = 0 }
            order[#order + 1] = id
            return
          end
        end
      end
    end
    error("no param of " .. where .. " can be moved off its default", 2)
  end
  for _, group_id in ipairs(rig.groups) do pick(group_params(group_id), "the group " .. group_id) end
  local record_ids = S.lib.params_setup.record_param_ids()
  for _, pattern in ipairs(rig.patterns) do
    local ids = {}
    for _, id in ipairs(record_ids) do
      if id:match(pattern) then ids[#ids + 1] = id end
    end
    assert_true(#ids > 0, "the pattern " .. pattern .. " matches a Strata param")
    local covered = false
    for _, id in ipairs(ids) do
      if chosen[id] then covered = true end
    end
    if not covered then pick(ids, "the pattern " .. pattern) end
  end
  for _, id in ipairs(order) do
    local param = params:lookup_param(id)
    local real = param.action
    param.action = function(...) chosen[id].actions = chosen[id].actions + 1; return real(...) end
  end
  assert_true(factory().load("dusk")); run_load(context)
  for _, id in ipairs(order) do
    assert_equal(params:get(id), chosen[id].value, id .. " (" .. chosen[id].where .. ") kept")
    assert_equal(chosen[id].actions, 0, id .. "'s action never runs during the load")
  end
  assert_true(#order >= #rig.groups, #order .. " rig params moved")
end)

test("parse_params reads norns' line form", function()
  load_strata()
  local lines = factory().parse_params(table.concat({
    "-- dusk",
    "\"v1_amp\": 0.5",
    "\"a \\\"quoted\\\" id\": 3",
    "-- \"v2_amp\": 0.9",
    "\"v1_amp\": 0.7",
    "\"x\":inf",
    "\"y\" :  -inf",
    "not a line",
    "\"tuning_name\": 19 equal",
  }, "\n"))
  assert_equal(lines.v1_amp, "0.5", "the first line of an id wins")
  assert_equal(lines['a "quoted" id'], "3", "a quoted id is unquoted as norns does")
  assert_equal(lines.v2_amp, nil, "a -- line is no line")
  assert_equal(lines.x, "inf"); assert_equal(lines.y, "-inf")
  assert_equal(lines.tuning_name, "19 equal", "a text value is the rest of the line")
  local count = 0
  for _ in pairs(lines) do count = count + 1 end
  assert_equal(count, 5, "five ids")
end)

test("a load installs, stores, keeps and applies", function()
  local context, S, dir = session()
  scramble_state(3); S.lib.scenes.save(1)  -- live scenes in no PSET
  local live_bytes = file_text(live_scenes(context))
  local gestures = assert(S.lib.data_files.read(dir .. "factory/dusk/set.gestures.data"))
  gestures.recorders[1].quantize = "bar"
  write_set_file(dir, "set.gestures.data", h.tabutil_text(gestures))
  assert_equal(factory().load("dusk"), true, "the load starts")
  assert_true(factory().loading(), "in its clock")
  run_load(context)
  local install = install_dir(context)
  for _, name in ipairs({ "pad.wav", "bell.wav", "drone.wav" }) do
    assert_equal(file_text(install .. name), file_text(dir .. "factory/dusk/audio/" .. name), name .. " installed whole")
    assert_true(not util.file_exists(install .. name .. ".part"), "no .part left for " .. name)
  end
  assert_equal(file_text(live_scenes(context) .. ".bak"), live_bytes, "the live scenes kept as scenes.data.bak")
  assert_near(params:get("v1_grain_size"), 0.31, 1e-9, "the set's grain size")
  assert_near(params:get("v1_amp"), 0.42, 1e-9, "the set's amp")
  assert_equal(params:get("buf1_file"), install .. "pad.wav", "buf1_file the installed path")
  assert_equal(params:get("buf3_file"), install .. "drone.wav")
  assert_equal(S.lib.macros.targets(1)[1].id, "v1_amp", "the set's macros")
  assert_equal(S.lib.matrix.routing(1).dest, "v2_amp", "the set's matrix")
  assert_equal(params:get("gesture_1_quantize"), 3, "the gesture file restored bar quantize")
  assert_equal(S.scenes[1].name, "dusk", "the set's scenes")
  assert_true(not S.scenes[1].populated, "slot 1 empty, as the set holds it")
  assert_equal(S.scene_file.pset, nil, "no PSET marked")
  assert_equal(S.lib.ui_flash.text("header"), "dusk", "the header flashes the set's name")
  assert_equal(marked(context), 1, "factory.data: dusk loaded at version 1")
  assert_equal(marker(context).pending, nil, "nothing pending")
  assert_equal(stored_settings(context, install .. "pad.wav").tempo, 96, "pad.wav's tempo is stored for its path")
  assert_equal(stored_settings(context, install .. "bell.wav").count, 4, "bell.wav's slices too")
end)

test("a rig line and norns' own are refused", function()
  local context = session({ prepare = function(dir)
    write_set_file(dir, "set.params", set_params({ '"midi_device": 3', '"v2_out_port": 4', '"tempo": 90',
      '"clock_tempo": 90', '"output_level": 0', '"no_such_param": 1' }))
  end })
  local before = {}
  for _, id in ipairs({ "midi_device", "v2_out_port", "tempo", "clock_tempo", "output_level" }) do before[id] = params:get(id) end
  assert_true(factory().load("dusk")); run_load(context)
  for id, value in pairs(before) do
    assert_equal(params:get(id), value, id .. " unchanged")
    assert_equal(#lines_with(context, "the line for " .. id .. " is refused"), 1, "one line for " .. id)
  end
  assert_equal(#lines_with(context, "the line for no_such_param is refused (no param)"), 1, "a line naming no param too")
end)

-- #1291: the scene overwrite interval is the player's setting, not sound: a
-- load leaves it alone, with or without a line for it (one is refused)
for _, with_line in ipairs({ false, true }) do
  test("a load keeps the scene overwrite interval, " .. (with_line and "a line refused" or "no line"), function()
    local context = session({ prepare = with_line and function(dir)
      write_set_file(dir, "set.params", set_params({ '"scene_confirm_seconds": 5' }))
    end or nil })
    params:set("scene_confirm_seconds", 20)
    assert_true(factory().load("dusk")); run_load(context)
    assert_equal(params:get("scene_confirm_seconds"), 20, "the player's interval survives the load")
    assert_equal(#lines_with(context, "the line for scene_confirm_seconds is refused (a rig param)"), with_line and 1 or 0,
      "a line for it is refused with one line")
    assert_equal(marked(context), 1, "the load ends whole")
  end)
end

-- #1910: the action quantize and the scrub friction are how the player's
-- own actions respond, the player's rig: a load leaves both as the player
-- set them, with or without a line (one is refused)
for _, with_line in ipairs({ false, true }) do
  test("a load keeps the action quantize and the scrub friction, " .. (with_line and "lines refused" or "no lines"),
    function()
    local context = session({ prepare = with_line and function(dir)
      write_set_file(dir, "set.params", set_params({ '"quantize_actions": 1', '"scrub_friction": 100' }))
    end or nil })
    params:set("quantize_actions", 3)  -- bar
    params:set("scrub_friction", 40)
    assert_true(factory().load("dusk")); run_load(context)
    assert_equal(params:get("quantize_actions"), 3, "the player's action quantize survives the load")
    assert_near(params:get("scrub_friction"), 40, 1e-9, "the player's scrub friction too")
    for _, id in ipairs({ "quantize_actions", "scrub_friction" }) do
      assert_equal(#lines_with(context, "the line for " .. id .. " is refused (a rig param)"), with_line and 1 or 0,
        "a line for " .. id .. " is refused with one line")
    end
    assert_equal(marked(context), 1, "the load ends whole")
  end)
end

test("a sound param the file lacks goes to its default, a text param too", function()
  local context, S = session()
  params:set("v3_grain_pitch", 2)
  params:set("delay_feedback", 0.8)
  for _, entry in ipairs(S.lib.tuning.built_ins()) do
    if entry.name == "19 equal" then S.lib.tuning.select(entry) end
  end
  assert_equal(params:get("tuning_name"), "19 equal", "the session's tuning")
  local slot_4 = params:get("buf4_file")
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(params:get("v3_grain_pitch"), params:lookup_param("v3_grain_pitch").controlspec.default, "a control")
  assert_equal(params:get("delay_feedback"), params:lookup_param("delay_feedback").controlspec.default, "a global")
  assert_equal(params:get("tuning_name"), "12 equal", "a text param to its load default")
  assert_equal(S.lib.tuning.count(), 12, "and the tuning with it")
  assert_equal(params:get("buf4_file"), slot_4, "a file param has none: slot 4 keeps its file")
end)

-- The cents between two frequencies
local function cents(from, to) return 1200 * math.log(to / from) / math.log(2) end

test("the lines apply in menu order", function()
  local context, S = session()
  local major
  for index, option in ipairs(params:lookup_param("scale").options) do
    if option:lower() == "major" then major = index end
  end
  assert_true(major ~= nil, "a major scale")
  write_set_file(context.script_dir, "set.params",
    set_params({ '"v1_freq": 285', '"v1_quantize": 1', '"scale": ' .. major }))
  params:set("v1_quantize", 1)
  assert_true(factory().load("dusk")); run_load(context)
  -- 285 Hz is MIDI 61.49: in C major its nearest tone is D (62), where the
  -- chromatic scale, the session's, would give C# (61) and the set's scale
  -- after it C
  assert_near(cents(note_freq(62), params:get("v1_freq")), 0, 0.5,
    "v1_freq, listed before the scale, is snapped by the set's scale")
  assert_equal(params:get("scale"), major)
  -- a set in 19 equal loads a quantized voice's tone to the cent over a
  -- session in twelve equal, and a set in twelve equal over 19 equal
  local nineteen
  for _, entry in ipairs(S.lib.tuning.built_ins()) do
    if entry.name == "19 equal" then nineteen = entry end
  end
  local tone = note_freq(60) * 2 ^ (3 / 19)
  write_set_file(context.script_dir, "set.params", set_params({ '"v1_freq": ' .. string.format("%.6f", tone),
    '"v1_quantize": 1', '"tuning_name": 19 equal',
    '"tuning_tones": ' .. S.lib.tuning.text_of(nineteen.period, nineteen.tones) }))
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(S.lib.tuning.count(), 19, "the set's tuning")
  assert_near(cents(tone, params:get("v1_freq")), 0, 1, "its tone, to the cent")
  write_set_file(context.script_dir, "set.params", set_params({ '"v1_freq": 293.664768', '"v1_quantize": 1' }))
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(S.lib.tuning.count(), 12, "twelve equal, the default")
  assert_near(cents(293.664768, params:get("v1_freq")), 0, 1, "D, to the cent, over a session in 19 equal")
end)

test("a number line is rounded; a trigger line is skipped", function()
  local saves = 0
  local context = session({ prepare = function(dir)
    write_set_file(dir, "set.params", set_params({ '"v1_seq_length": 5.6', '"save_scenes": 1', '"delay_clear": 1' }))
  end })
  local trigger = params:lookup_param("save_scenes")
  local real_action = trigger.action
  trigger.action = function(...) saves = saves + 1; return real_action(...) end
  local clears = #context.calls_named("clearDelay")
  assert_true(factory().load("dusk")); run_load(context)
  trigger.action = real_action
  assert_equal(params:get("v1_seq_length"), 6, "5.6 loads 6")
  assert_equal(#context.calls_named("clearDelay"), clears, "the delay_clear trigger is not fired")
  assert_equal(saves, 0, "nor the save_scenes trigger")
  assert_equal(#lines_with(context, "the line for delay_clear is refused"), 1, "one line for it")
  assert_equal(#lines_with(context, "the line for save_scenes is refused"), 1, "and for save_scenes")
end)

test("a missing sample", function()
  local context = session({ prepare = function(dir)
    local samples = h.tabutil_text({ version = 1, files = { ["pad.wav"] = { tempo = 96 }, ["gone.wav"] = { key = 60 } } })
    write_set_file(dir, "set.samples.data", samples)
    write_set_file(dir, "set.params", '"buf1_file": pad.wav\n"buf2_file": gone.wav\n"v1_grain_size": 0.31\n')
  end })
  local slot_2 = params:get("buf2_file")
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(#lines_with(context, "gone.wav"), 1, "one line names the missing sample")
  assert_equal(params:get("buf2_file"), slot_2, "its slot line is skipped")
  assert_true(not util.file_exists(install_dir(context) .. "gone.wav"), "nothing installed for it")
  assert_equal(params:get("buf1_file"), install_dir(context) .. "pad.wav", "the rest loads")
  assert_near(params:get("v1_grain_size"), 0.31, 1e-9)
  assert_equal(marked(context), 1, "and the load is whole")
end)

test("an unusable side file is skipped and not renamed", function()
  local context, S, dir = session({ prepare = function(dir)
    write_set_file(dir, "set.matrix.data", "garbage")
  end })
  local matrix_path = dir .. "factory/dusk/set.matrix.data"
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(file_text(matrix_path), "garbage", "the file keeps its place and bytes")
  assert_true(not util.file_exists(matrix_path .. ".bak"), "no .bak beside it")
  assert_equal(#lines_with(context, "error loading matrix file " .. matrix_path), 1, "one line")
  assert_equal(S.lib.matrix.routing(1).dest, "", "the matrix loads as missing: empty")
  assert_equal(S.lib.macros.targets(1)[1].id, "v1_amp", "the other files load: the macros")
  assert_equal(S.scenes[1].name, "dusk", "and the scenes")
end)

-- The samples.data entries, by path ({path = settings}), once its write has run
local function stored_entries(context)
  context.clock.run_for(0.11)
  local saved = local_value("S").lib.data_files.read(context.data_dir .. "strata/samples.data")
  local entries = {}
  for _, entry in ipairs(saved and saved.files or {}) do entries[entry.path] = entry.settings end
  return entries
end

-- #1385 (the ruling): with every backup name taken by a file the load
-- still completes: the oldest backup gives way (the names after it one
-- down, the live scenes as .bak.9), with one flash
test("with every backup name taken by a file a factory load drops the oldest backup and completes (#1385)", function()
  local context, S = session()
  scramble_state(5); S.lib.scenes.save(2)
  local path = live_scenes(context)
  local function backup(number) return path .. ".bak" .. (number > 1 and ("." .. number) or "") end
  for number = 1, S.lib.data_files.DATA_FILES.backups do write_text(backup(number), "older scenes " .. number) end
  local live_bytes = file_text(path)
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(file_text(backup(9)), live_bytes, "the scenes in no PSET kept as .bak.9")
  for number = 1, 8 do assert_equal(file_text(backup(number)), "older scenes " .. (number + 1), "the rest one down") end
  assert_equal(S.scenes[1].name, "dusk", "the set's scenes taken")
  assert_equal(marked(context), 1, "the load marked whole")
  assert_equal(S.lib.ui_flash.text("hints"), S.lib.scenes.PSET_SCENES.gave_way, "one flash says a backup gave way")
end)

-- The ruling: the settings are stored before the backup (the fact file's
-- order), so a refused backup leaves the installed files' records, and
-- nothing else of the player's changes. Nine folders: no file can give way
test("a backup that cannot be made stops the load", function()
  local context, S = session()
  scramble_state(5); S.lib.scenes.save(2)
  local mine = context.audio_dir .. "mine.wav"
  assert_true(S.lib.samples.store_file(mine, { tempo = 120 }), "a record of the player's")
  assert_true(S.lib.macros.set_target(2, 1, "v3_amp", 0.1, 0.9), "a macro target of the player's")
  assert_true(S.lib.matrix.set_routing(3, "lfo2", "v4_amp"), "a matrix routing of the player's")
  local entries_before = stored_entries(context)
  local path = live_scenes(context)
  for number = 1, S.lib.data_files.DATA_FILES.backups do
    os.execute("mkdir -p " .. shell_quote(path .. ".bak" .. (number > 1 and ("." .. number) or "")))
  end
  local live_bytes, scenes_text = file_text(path), S.lib.data_files.encode(S.scenes)
  local values = {}
  for _, id in ipairs(S.lib.params_setup.record_param_ids()) do values[id] = params:get(id) end
  local side_bytes = {}
  for _, name in ipairs({ "macros", "matrix", "gestures", "sequences" }) do
    side_bytes[name] = file_text(context.data_dir .. "strata/" .. name .. ".data")
  end
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(#lines_with(context, "dusk not loaded: the scenes in no PSET could not be kept"), 1, "one line")
  assert_equal(S.lib.ui_flash.text("hints"), "set not loaded", "and the hint row says so (#1917)")
  for id, value in pairs(values) do assert_equal(params:get(id), value, id .. " unchanged") end
  assert_equal(S.lib.data_files.encode(S.scenes), scenes_text, "the live scenes stay")
  assert_equal(file_text(path), live_bytes, "and their file")
  assert_equal(S.lib.macros.targets(2)[1].id, "v3_amp", "the macros stay")
  assert_equal(S.lib.matrix.routing(3).dest, "v4_amp", "the matrix stays")
  for name, bytes in pairs(side_bytes) do
    assert_equal(file_text(context.data_dir .. "strata/" .. name .. ".data"), bytes, name .. ".data unchanged")
  end
  local entries = stored_entries(context)
  for entry_path, settings in pairs(entries_before) do
    assert_equal(S.lib.data_files.encode(entries[entry_path]), S.lib.data_files.encode(settings),
      entry_path .. "'s record unchanged")
  end
  local added = {}
  for entry_path in pairs(entries) do
    if not entries_before[entry_path] then added[#added + 1] = entry_path:sub(#install_dir(context) + 1) end
  end
  table.sort(added)
  assert_equal(table.concat(added, " "), "bell.wav drone.wav pad.wav", "the only additions: the installed files' records")
  for entry_path in pairs(entries) do
    if not entries_before[entry_path] then
      assert_equal(entry_path:sub(1, #install_dir(context)), install_dir(context), entry_path .. " is installed")
    end
  end
  assert_equal(marked(context), nil, "nothing marked loaded")
end)

-- 4d fix round 1 (ruling): once the backup has moved the live file aside,
-- scenes.data is on disk again when the load's step ends, holding what is
-- in memory, on every path: the set's scenes taken, its scenes file missing
-- or unusable, a later step failing
local function scenes_kept_case(context, S, why)
  local path = live_scenes(context)
  assert_true(util.file_exists(path), why .. ": scenes.data is on disk after the load")
  assert_true(util.file_exists(path .. ".bak"), why .. ": and the backup beside it")
  local held = S.lib.data_files.read(path)
  assert_equal(S.lib.data_files.encode(held.scenes), S.lib.data_files.encode(S.scenes),
    why .. ": holding the scenes in memory")
end

test("a set without a scenes file leaves the live scenes on disk", function()
  for _, case in ipairs({ { why = "no set.scenes.data", text = nil }, { why = "an unusable one", text = "garbage" } }) do
    local context, S, dir = session({ prepare = function(dir)
      if case.text then write_set_file(dir, "set.scenes.data", case.text)
      else os.remove(dir .. "factory/dusk/set.scenes.data") end
    end })
    scramble_state(4); S.lib.scenes.save(3)
    local before = S.lib.data_files.encode(S.scenes)
    assert_true(factory().load("dusk")); run_load(context)
    assert_equal(S.lib.data_files.encode(S.scenes), before, case.why .. ": the live scenes stay")
    scenes_kept_case(context, S, case.why)
    -- a restart with no cleanup (a crash, the power cut): the start finds a
    -- scenes file, so nothing takes the player for a new one
    local again = load_strata({ script_dir = dir, data_subdir = folder_of(context) })
    assert_equal(local_value("S").scene_file.start_outcome, "loaded", case.why .. ": the next start finds them")
    assert_equal(S.lib.data_files.encode(local_value("S").scenes), before, case.why .. ": the same scenes")
    assert_true(again ~= nil)
  end
end)

test("a load that fails after the backup leaves the live scenes on disk", function()
  local context, S = session()
  scramble_state(4); S.lib.scenes.save(3)
  local before = S.lib.data_files.encode(S.scenes)
  local param = params:lookup_param("v1_amp")
  local real = param.action
  param.action = function() error("a probe's failing action") end
  assert_true(factory().load("dusk")); run_load(context)
  param.action = real
  local errors = context.clock.take_errors()
  assert_equal(#errors, 1, "the load's clock raised once")
  assert_true(errors[1]:find("a probe's failing action", 1, true) ~= nil, errors[1])
  -- #847: the load's clock is gone after the error, so the next load may start
  assert_true(not factory().loading(), "not loading after the error")
  assert_equal(S.factory_clock, nil, "S.factory_clock cleared")
  assert_equal(S.lib.data_files.encode(S.scenes), before, "the live scenes stay")
  scenes_kept_case(context, S, "a failed step")
  assert_equal(marked(context), nil, "nothing marked")
end)

-- #1900: a load a param's action stops says so on the screen, and leaves
-- what the notes say it may: the params up to the failing one in menu order
-- (that one included: set stores its value before its action runs) and
-- every slot the set names applied, the rest the player's; the player's
-- scenes live (the step failed before the set's scenes were read); nothing
-- marked
test("a load a param's action stops flashes set partly loaded and leaves the documented state", function()
  local context, S = session({ prepare = function(dir) write_set_scenes(dir, { [2] = { 3 } }) end })
  scramble_state(4); S.lib.scenes.save(3)
  local path = live_scenes(context)
  local player_bytes, player_scenes = file_text(path), S.lib.data_files.encode(S.scenes)
  local set_amp = S.lib.params_setup.load_default(params:lookup_param("v4_amp"))  -- the set has no v4_amp line
  params:set("v7_amp", 0.2)
  params:set("v4_amp", 0.2)  -- off the set's value, so the load runs its action
  assert_true(math.abs(set_amp - 0.2) > 1e-6, "the set's v4_amp differs from the player's")
  local param = params:lookup_param("v4_amp")
  local real = param.action
  param.action = function() error("a probe's failing action") end
  assert_true(factory().load("dusk")); run_load(context)
  param.action = real
  assert_equal(#context.clock.take_errors(), 1, "the load raised")
  assert_equal(S.lib.ui_flash.text("hints"), "set partly loaded", "the hint row says so")
  assert_near(params:get("v1_grain_size"), 0.31, 1e-9, "a param ahead of the failing one is the set's")
  assert_near(params:get("v4_amp"), set_amp, 1e-9, "the failing param itself holds the set's value")
  assert_near(params:get("v7_amp"), 0.2, 1e-9, "one after it is the player's")
  assert_equal(params:get("buf1_file"), install_dir(context) .. "pad.wav", "the slot the set names is loaded")
  assert_equal(S.lib.data_files.encode(S.scenes), player_scenes, "the player's scenes stay live")
  assert_equal(file_text(path), player_bytes, "and on disk")
  assert_equal(marked(context), nil, "nothing marked")
end)

-- #1900, the review's round 1: a load whose recall raises, after the set's
-- scenes were taken, leaves the set's scenes live and the player's in the
-- backup this load made: the first free of scenes.data.bak, .bak.2, ...,
-- named by its console line (an earlier load's .bak is left as it was)
test("a load whose recall raises leaves the player's scenes in the backup it names", function()
  local context, S = session({ prepare = function(dir) write_set_scenes(dir, { [2] = { 3 } }) end })
  scramble_state(4); S.lib.scenes.save(3)
  local path = live_scenes(context)
  local player_bytes = file_text(path)
  write_text(path .. ".bak", "an earlier load's backup")
  local real_recall = recall_scene
  recall_scene = function() error("a probe's failing recall") end
  local ok, why = pcall(function() assert_true(factory().load("dusk")); run_load(context) end)
  recall_scene = real_recall
  assert_true(ok, tostring(why))
  assert_equal(#context.clock.take_errors(), 1, "the recall raised")
  assert_equal(S.lib.ui_flash.text("hints"), "set partly loaded", "the hint row says so")
  assert_equal(S.scenes[2].populated, true, "the set's scenes are live")
  assert_equal(S.lib.data_files.read(path).scenes[2].populated, true, "and on disk")
  local kept = lines_with(context, "scenes in no PSET kept as ")
  assert_equal(#kept, 1, "one line names this load's backup")
  local backup = kept[1]:match("kept as (.+)$")
  assert_equal(backup, path .. ".bak.2", "the first free name")
  assert_equal(file_text(backup), player_bytes, "holding the player's scenes")
  assert_equal(file_text(path .. ".bak"), "an earlier load's backup", "the earlier backup left as it was")
  assert_equal(marked(context), nil, "nothing marked")
end)

-- #1900, the review's round 1: every exit of the load's clock after its
-- start flashes, a raise outside the steps' own pcall included: one before
-- step 4 (a sample's record stored) says the set did not load, one in the
-- finish (the marker's write), after the whole set is in place, that the
-- set loaded (the re-review: only its record is not written)
test("a load that raises before its steps or in its finish flashes on the hint row", function()
  local context, S = session()
  local real_store = S.lib.samples.store_file
  S.lib.samples.store_file = function() error("a probe's failing store") end
  local ok, why = pcall(function() assert_true(factory().load("dusk")); run_load(context) end)
  S.lib.samples.store_file = real_store
  assert_true(ok, tostring(why))
  assert_equal(#context.clock.take_errors(), 1, "the store raised")
  assert_equal(S.lib.ui_flash.text("hints"), "set not loaded", "before step 4: the set did not load")
  S.lib.ui_flash.start("hints", nil)
  local real_write = S.lib.data_files.write
  S.lib.data_files.write = function(path, ...)
    if path == context.data_dir .. "strata/factory.data" then error("a probe's failing marker write") end
    return real_write(path, ...)
  end
  ok, why = pcall(function() assert_true(factory().load("dusk")); run_load(context) end)
  S.lib.data_files.write = real_write
  assert_true(ok, tostring(why))
  assert_equal(#context.clock.take_errors(), 1, "the finish raised")
  assert_equal(S.lib.ui_flash.text("hints"), "set loaded", "in the finish: the whole set is in place")
  assert_near(params:get("v1_grain_size"), 0.31, 1e-9, "the set's sound")
  assert_equal(marked(context), nil, "nothing marked")
end)

-- #2080: every text a load flashes on the hint row (#1900's three, and the
-- list's loading) shows whole: the row cuts an ink of 128 px (hint_fits,
-- #1879), so a longer wording fails here
test("a load's flashes fit the hint row whole", function()
  load_strata()
  local S = local_value("S")
  local texts = factory().FACTORY.texts
  for _, key in ipairs({ "loading", "refused", "partial", "unmarked" }) do
    local text = texts[key]
    assert_true(type(text) == "string" and text ~= "", key .. " is a text")
    assert_true(S.lib.ui_header.hint_fits(text), key .. ": '" .. text .. "' shows whole on the hint row")
  end
end)

-- #859: a load ends a running scene fade before it sets the set's sound
-- (step 4), so the fade's later steps and its landing never put the
-- scene's values back: a set without scenes, and a load whose step 4 fails
test("a load during a scene fade ends the fade first: the set's sound stays", function()
  for _, case in ipairs({ { why = "no set.scenes.data" }, { why = "a failing step", fails = true } }) do
    local context, S = session({ prepare = function(dir) os.remove(dir .. "factory/dusk/set.scenes.data") end })
    params:set("v1_grain_size", 0.1)
    capture_scene(1)
    params:set("v1_grain_size", 0.2)
    recall_scene(1, 60)
    context.clock.run_for(2)
    assert_true(S.scene_transition_active, case.why .. ": a fade runs")
    local param, real = params:lookup_param("v1_amp"), nil
    if case.fails then
      real = param.action
      param.action = function() error("a probe's failing action") end
    end
    assert_true(factory().load("dusk")); run_load(context)
    if case.fails then
      param.action = real
      assert_equal(#context.clock.take_errors(), 1, case.why .. ": the load raised")
    end
    assert_true(not S.scene_transition_active, case.why .. ": the load ended the fade")
    context.clock.run_for(70)
    if not case.fails then
      assert_near(params:get("v1_grain_size"), 0.31, 1e-9, case.why .. ": the set's grain size stays")
    else
      assert_true(math.abs(params:get("v1_grain_size") - 0.1) > 1e-6, case.why .. ": the fade never landed")
    end
  end
end)

-- 4.0 (design section 2): a load ends by recalling the set's lowest-numbered
-- scene, at once and directly, after the side files and before the marker
test("a load ends by recalling the set's lowest-numbered scene", function()
  local context, S = session({ prepare = function(dir) write_set_scenes(dir, { [2] = { 3 }, [5] = { 4, 6 } }) end })
  player_scene()
  assert_equal(running_voices(), "1 2", "the session starts with voices 1 and 2 running")
  local real, marked_at_recall = recall_scene, "no recall"
  recall_scene = function(...)
    marked_at_recall = marked(context)
    return real(...)
  end
  local ok, why = pcall(function() assert_true(factory().load("dusk")); run_load(context) end)
  recall_scene = real
  assert_true(ok, tostring(why))
  assert_equal(S.voices[3].active, true, "scene 2's voice runs")
  assert_equal(S.voices[1].active, false, "a voice scene 2 stops is stopped")
  assert_equal(running_voices(), "3", "scene 2's voices alone")
  assert_equal(S.current_scene, 2, "scene 2 is current")
  assert_equal(marked_at_recall, nil, "the recall comes before the marker")
  assert_equal(marker(context).loaded.dusk, 1, "the load is marked after the recall")
end)

test("the recall is not deferred by quantize_actions", function()
  -- the player's bar quantize, which the load keeps (the player's rig, #1910)
  local context, S = session({ prepare = function(dir) write_set_scenes(dir, { [2] = { 3 } }) end })
  player_scene()
  params:set("quantize_actions", 3)  -- bar
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(params:get("quantize_actions"), 3, "the player's bar quantize, kept")
  assert_equal(S.voices[3].active, true, "recalled when the load ends, not at the next bar")
  assert_equal(running_voices(), "3")
end)

test("a set with no populated scene recalls nothing and loads as before", function()
  local context, S = session()
  player_scene()
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(S.scenes[1].populated, false, "the set's scenes, all empty, are taken")
  assert_equal(running_voices(), "1 2", "no voice started or stopped")
  assert_near(params:get("v1_grain_size"), 0.31, 1e-9, "the set's sound")
  assert_equal(marked(context), 1, "the load is marked")
end)

test("a set whose scenes file is missing or skipped never recalls the player's scene", function()
  for _, case in ipairs({ { why = "no set.scenes.data" }, { why = "an unusable one", text = "garbage" } }) do
    local context, S = session({ prepare = function(dir)
      if case.text then write_set_file(dir, "set.scenes.data", case.text)
      else os.remove(dir .. "factory/dusk/set.scenes.data") end
    end })
    player_scene()
    assert_true(factory().load("dusk")); run_load(context)
    assert_equal(S.scenes[1].populated, true, case.why .. ": the player's scene 1 is still in S.scenes")
    assert_equal(S.voices[5].active, false, case.why .. ": voice 5 as it was before the load")
    assert_equal(running_voices(), "1 2", case.why .. ": no voice started or stopped")
    assert_equal(marked(context), 1, case.why .. ": the set is still marked")
  end
end)

test("a recall that raises leaves the set unmarked", function()
  local context, S = session({ prepare = function(dir) write_set_scenes(dir, { [2] = { 3 } }) end })
  local real, calls = recall_scene, 0
  recall_scene = function()
    calls = calls + 1
    error("a probe's failing recall")
  end
  local ok, why = pcall(function() assert_true(factory().load("dusk")); run_load(context) end)
  recall_scene = real
  assert_true(ok, tostring(why))
  assert_equal(calls, 1, "the load recalled once")
  local errors = context.clock.take_errors()
  assert_equal(#errors, 1, "the load's clock raised once")
  assert_true(errors[1]:find("a probe's failing recall", 1, true) ~= nil, errors[1])
  assert_equal(S.factory_clock, nil, "the clock is gone")
  assert_equal(marker(context).loaded.dusk, nil)
end)

-- Review Focus 1: the load cancels a running fade (#859) and its own recall
-- is instant, so no fade runs after it and none lands later
test("a load during a running fade ends on the set's scene with no fade running", function()
  local context, S = session({ prepare = function(dir) write_set_scenes(dir, { [2] = { 3 } }) end })
  player_scene()
  recall_scene(1, 60)
  context.clock.run_for(2)
  assert_true(S.scene_transition_active, "a fade to the player's scene runs")
  assert_true(factory().load("dusk")); run_load(context)
  assert_true(not S.scene_transition_active, "no fade runs after the load")
  assert_equal(running_voices(), "3", "the set's scene")
  assert_equal(S.current_scene, 2)
  context.clock.run_for(70)
  assert_equal(running_voices(), "3", "nothing lands later")
  assert_equal(S.current_scene, 2, "the set's scene is still current")
end)

-- Review Focus 2: a load is the same whatever plays before it, and writes
-- the marker once
test("the same set loaded twice ends the same and writes the marker once each time", function()
  local context, S = session({ prepare = function(dir) write_set_scenes(dir, { [2] = { 3 }, [5] = { 4, 6 } }) end })
  player_scene()
  -- the marker's writes in a load, counted where the loader asks for them
  -- (S.lib.data_files.write, which itself skips a file whose text is
  -- unchanged, so the card's writes alone would show none the second time)
  local function load_counting_marker_writes()
    local real_write, writes = S.lib.data_files.write, 0
    S.lib.data_files.write = function(path, ...)
      if path == context.data_dir .. "strata/factory.data" then writes = writes + 1 end
      return real_write(path, ...)
    end
    local ok, why = pcall(function() assert_true(factory().load("dusk")); run_load(context) end)
    S.lib.data_files.write = real_write
    assert_true(ok, tostring(why))
    return writes
  end
  assert_equal(load_counting_marker_writes(), 1, "the first load writes the marker once")
  local first = running_voices()
  assert_equal(first, "3")
  run_voices({ 1, 7 })
  assert_equal(load_counting_marker_writes(), 1, "the second load writes it once")
  assert_equal(running_voices(), first, "the second load ends as the first")
  assert_equal(S.current_scene, 2)
  assert_equal(marked(context), 1, "marked at its version")
end)

-- The params are applied before the scenes are read, so a set that turns
-- the scene sequencer on starts it mid-load; its first pass waits a tick
-- (lib/scenes.lua), so it makes no recall before the set's scenes are in
-- place: the load's own recall is the first, and the sequencer's first pass
-- recalls a slot of the set's scenes, never one of the player's
test("a set that turns the scene sequencer on moves first from its own first scene", function()
  local context, S = session({ prepare = function(dir)
    write_set_file(dir, "set.params", set_params({ '"scene_sequencer_enabled": 1' }))
    write_set_scenes(dir, { [2] = { 3 }, [4] = { 4 } })
  end })
  for slot = 1, 4 do
    run_voices({ 4 + slot % 3 })
    capture_scene(slot)
  end
  run_voices({ 1, 2 })
  local player_table = S.scenes
  local real, recalls = recall_scene, {}
  recall_scene = function(slot, ...)
    recalls[#recalls + 1] = { slot = slot, scenes = S.scenes }
    return real(slot, ...)
  end
  local ok, why = pcall(function()
    assert_true(factory().load("dusk")); run_load(context)
    for _ = 1, 1000 do
      if #recalls > 1 then break end
      context.clock.advance()
    end
  end)
  recall_scene = real
  assert_true(ok, tostring(why))
  local set_table = S.scenes
  assert_true(set_table ~= player_table, "the load took the set's scenes")
  assert_equal(params:get("scene_sequencer_enabled"), 1, "the set's sequencer is on")
  assert_true(#recalls > 1, "the sequencer's first pass recalled")
  for index, recall in ipairs(recalls) do
    assert_true(recall.scenes == set_table, "recall " .. index .. " (scene " .. tostring(recall.slot)
      .. ") came after the set's scenes were in place")
  end
  assert_equal(recalls[1].slot, 2, "the load's own recall is the first: the set's lowest scene")
  assert_true(recalls[2].slot == 2 or recalls[2].slot == 4, "the sequencer picked a scene of the set, not "
    .. tostring(recalls[2].slot))
  assert_equal(running_voices(), "3", "the set's scene's voices, never the player's")
end)

-- #1909: a set that turns the scene sequencer on while the player's own
-- tour runs starts its tour fresh: the old hold and position are dropped,
-- so the set's scene 1 plays for the set's duration, then 2, then 3
test("a set that turns on the scene sequencer while the player's runs starts the tour fresh", function()
  local context, S = session({ prepare = function(dir)
    write_set_file(dir, "set.params", set_params({ '"scene_sequencer_enabled": 1', '"scene_duration": 20',
      '"scene_transition_time": 0', '"scene_sequence_length": 3' }))
    write_set_scenes(dir, { [1] = { 3 }, [2] = { 4 }, [3] = { 6 } })
  end })
  for slot = 1, 3 do
    run_voices({ slot })
    capture_scene(slot)
  end
  params:set("scene_transition_time", 0)
  params:set("scene_duration", 60)
  params:set("scene_sequence_length", 3)
  params:set("scene_sequencer_enabled", 1)
  context.clock.run_for(125)  -- the player's tour at position 3, 5 s into its hold
  assert_equal(S.scene_sequencer_position, 3, "the player's tour is at position 3")
  local real, recalls, loaded_at = recall_scene, {}, nil
  recall_scene = function(slot, ...)
    recalls[#recalls + 1] = { slot = slot, at = util.time() - (loaded_at or util.time()) }
    return real(slot, ...)
  end
  local ok, why = pcall(function()
    loaded_at = util.time()
    assert_true(factory().load("dusk")); run_load(context)
    context.clock.run_for(45)
  end)
  recall_scene = real
  assert_true(ok, tostring(why))
  local seen = {}
  for _, recall in ipairs(recalls) do seen[#seen + 1] = recall.slot .. "@" .. math.floor(recall.at + 0.5) end
  local text = table.concat(seen, " ")
  assert_equal(recalls[1].slot, 1, "the load recalls the set's scene 1: " .. text)
  local second, third
  for _, recall in ipairs(recalls) do
    if recall.slot == 2 and not second then second = recall.at end
    if recall.slot == 3 and not third then third = recall.at end
  end
  assert_true(second ~= nil and math.abs(second - 20) < 2, "scene 2 about 20 s after the load: " .. text)
  assert_true(third ~= nil and math.abs(third - 40) < 2, "then scene 3, 20 s later: " .. text)
end)

test("audio installs once; a new version installs beside the old", function()
  local context, _, dir = session()
  assert_true(factory().load("dusk")); run_load(context)
  local restore, opened = h.watch_writes("never")
  assert_true(factory().load("dusk")); run_load(context)
  restore()
  for _, name in ipairs(opened) do
    assert_true(not name:find(".wav", 1, true), "no audio written again: " .. name)
  end
  write_index(dir, { { key = "dusk", name = "dusk", version = 2 } })
  assert_true(factory().load("dusk")); run_load(context)
  assert_true(util.file_exists(install_dir(context, 2) .. "pad.wav"), "version 2 installs to dusk-2/")
  assert_true(util.file_exists(install_dir(context, 1) .. "pad.wav"), "dusk-1/ stays")
  assert_equal(params:get("buf1_file"), install_dir(context, 2) .. "pad.wav", "the slot takes the new version's")
  assert_equal(marked(context), 2)
end)

test("a factory set can load a slow Karplus attack on a running voice", function()
  local context, S = session({prepare = function(dir)
    write_set_file(dir, "set.params", set_params({'"v1_type": 6', '"v1_attack": 2.5'}))
  end})
  context.clear_engine_calls()
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(S.voices[1].name, "karplus")
  assert_near(S.voices[1].values.attack, 2.5, 1e-9)
  for _, call in ipairs(context.calls_named("setVoiceParam")) do
    if call.args[1] == 0 and call.args[2] == "attackTime" then
      assert_true(call.args[3] > 1, "the factory load never injects the hand switch’s fast attack")
    end
  end
end)

test("the allow side covers 3.8's sound params and skips the holds", function()
  -- the sound ids on this base that 3.8 added (2a's shimmer and 1d's input
  -- channel add theirs when they land; 3a's reverb freeze was cut from 3.8
  -- and came with 3.9), each a value off its default
  local lines = { '"delay_freeze": 1', '"delay_to_reverb": 0.25', '"scale_mask": 2741', '"tuning_name": 19 equal',
    '"v2_type": 3', '"v1_dry": 0.4', '"v1_grain_shape": 0.2', '"v1_grain_skew": 0.5', '"v1_grain_prob": 40',
    '"v1_grain_cloud": 2', '"v1_pan_wander": 10' }
  local context = session({ prepare = function(dir) write_set_file(dir, "set.params", set_params(lines)) end })
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(params:get("delay_freeze"), 0, "the delay's freeze is saved nowhere: its line is skipped")
  assert_equal(#lines_with(context, "the line for delay_freeze is refused"), 1, "with one line")
  assert_near(params:get("delay_to_reverb"), 0.25, 1e-9)
  assert_equal(params:get("scale_mask"), 2741)
  assert_equal(params:get("tuning_name"), "19 equal")
  assert_equal(params:get("v2_type"), 3)
  assert_near(params:get("v1_dry"), 0.4, 1e-9)
  assert_near(params:get("v1_grain_shape"), 0.2, 1e-9)
  assert_near(params:get("v1_grain_skew"), 0.5, 1e-9)
  assert_equal(params:get("v1_grain_prob"), 40)
  assert_equal(params:get("v1_grain_cloud"), 2)
  assert_equal(params:get("v1_pan_wander"), 10)
end)

-- 4d fix round 1: the allow side, derived: every sound param of Strata's
-- records (not rig, saved, no trigger) that has a load default, each moved
-- off it first, goes back to it in a load whose set.params names none of
-- them, so a sound param a later package adds is covered without a line
-- here (a failure names it)
test("every sound param a set has no line for goes to its load default", function()
  local context, S = session({ prepare = function(dir) write_set_file(dir, "set.params", "-- dusk\n") end })
  local setup = S.lib.params_setup
  local moved = {}
  for _, id in ipairs(setup.record_param_ids()) do
    local param = params:lookup_param(id)
    local default = setup.load_default(param)
    local sound = default ~= nil and not factory().is_rig(id) and param.t ~= params.tTEXT
    local value = sound and off_default(param) or nil
    if value ~= nil then
      params:set(id, value)
      if params:get(id) ~= default then moved[#moved + 1] = id end
    end
  end
  assert_true(#moved > 0, "sound params moved off their defaults")
  assert_true(factory().load("dusk")); run_load(context)
  for _, id in ipairs(moved) do
    local param = params:lookup_param(id)
    local default = setup.load_default(param)
    local value = params:get(id)
    local same = value == default or (type(value) == "number" and math.abs(value - default) < 1e-6)
    assert_true(same, id .. " has no line, so it loads its default " .. tostring(default) .. ", not " .. tostring(value))
  end
end)

test("a held delay freeze stays through a load", function()
  local context = session()
  params:set("delay_freeze", 1)
  assert_equal(params:get("delay_freeze"), 1, "held")
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(params:get("delay_freeze"), 1, "a set neither sets nor releases the freeze (ruling 61)")
end)

-- Review Focus 5: a load cut short marks nothing, and the next one finishes it
test("an interrupted load is finished by the next, and marks nothing", function()
  local context, S, dir = session()
  scramble_state(7); S.lib.scenes.save(1)
  local live_bytes = file_text(live_scenes(context))
  local size = params:get("v1_grain_size")
  assert_true(factory().load("dusk"))
  context.clock.advance()  -- the first file (bell.wav) copied, the clock asleep after it
  local install = install_dir(context)
  assert_true(util.file_exists(install .. "bell.wav"), "the first sample installed")
  assert_true(not util.file_exists(install .. "drone.wav"), "the second not yet")
  write_text(install .. "drone.wav.part", "a part a cut copy left")
  assert_equal(params:get("v1_grain_size"), size, "no param set")
  cleanup()
  assert_equal(file_text(live_scenes(context)), live_bytes, "the live scenes file untouched")
  assert_equal(marked(context), nil, "the set is not in loaded")
  context = load_strata({ script_dir = dir, data_subdir = folder_of(context) }); finish_startup(context)
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(file_text(install .. "drone.wav"), file_text(dir .. "factory/dusk/audio/drone.wav"),
    "the .part is never taken for a sample")
  assert_true(not util.file_exists(install .. "drone.wav.part"), "and it is gone")
  assert_equal(file_text(install .. "pad.wav"), file_text(dir .. "factory/dusk/audio/pad.wav"), "pad.wav copied")
  assert_near(params:get("v1_grain_size"), 0.31, 1e-9, "then the params")
  assert_equal(marked(context), 1, "and loaded written")
end)

test("a refused write stops the load with one line and marks nothing", function()
  local context, S = session()
  scramble_state(7); S.lib.scenes.save(1)
  local live_bytes = file_text(live_scenes(context))
  local size = params:get("v1_grain_size")
  local restore = h.watch_writes("pad.wav.part", { at = "write", after = 0 })
  assert_true(factory().load("dusk")); run_load(context)
  restore()
  local install = install_dir(context)
  assert_equal(#lines_with(context, "dusk not loaded: pad.wav could not be installed"), 1, "one line")
  assert_true(not util.file_exists(install .. "pad.wav.part"), "the .part removed")
  assert_true(not util.file_exists(install .. "pad.wav"), "nothing in its place")
  assert_equal(params:get("v1_grain_size"), size, "no param set")
  assert_equal(file_text(live_scenes(context)), live_bytes, "the live scenes file untouched")
  assert_equal(marked(context), nil, "nothing marked loaded")
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(marked(context), 1, "the next load finishes it")
end)

-- #1900: a load from SETUP's list that stops at a sample's copy says so on
-- the hint row, on the list and after K2 back to SETUP
test("a load from SETUP's list stopped by a refused copy flashes set not loaded", function()
  local context, S = session()
  show_page("SETUP")
  factory().open_list()
  local restore = h.watch_writes("pad.wav.part", { at = "write", after = 0 })
  key(3, 1); key(3, 0)
  assert_true(factory().loading(), "K3 loads")
  run_load(context)
  restore()
  context.clock.run_for(2)
  next_frame(context)
  assert_equal(hint_text(context), "set not loaded", "the list's hint row says the set did not load")
  key(2, 1); key(2, 0)
  assert_true(not factory().is_open(), "K2 back to SETUP")
  next_frame(context)
  assert_equal(hint_text(context), "set not loaded", "and SETUP's hint row too")
  assert_equal(S.ui_page, S.constants.UI_PAGES.index.SETUP)
  assert_equal(marked(context), nil, "nothing marked")
end)

-- Keep the real size probe, data file handles, output and rename. Only the
-- source read fails, immediately or after bytes have reached the part.
for _, prefix in ipairs({ 0, 16, 13 }) do
  test("a factory source read error after " .. prefix .. " bytes preserves the destination and can be retried", function()
    local context, _, dir = session()
    local source = dir .. "factory/dusk/audio/bell.wav"
    local destination = install_dir(context) .. "bell.wav"
    local original = file_text(source)
    factory().FACTORY.copy_chunk_bytes = 16
    util.make_dir(install_dir(context))
    if prefix > 0 then write_text(destination, "previous sample") end
    local open, measured, consumed = io.open, nil, 0
    io.open = function(path, mode)
      local file, why = open(path, mode)
      if not file or path ~= source or mode ~= "rb" then return file, why end
      return {
        seek = function(_, where)
          measured = file:seek(where)
          return measured
        end,
        read = function(_, bytes)
          if consumed == prefix then return nil, "injected source I/O error", 5 end
          local chunk = file:read(math.min(bytes, prefix - consumed))
          consumed = consumed + #chunk
          return chunk
        end,
        close = function() return file:close() end,
      }
    end
    local ok, why = pcall(function() assert_true(factory().load("dusk")); run_load(context) end)
    io.open = open
    assert_true(ok, tostring(why))
    assert_equal(measured, #original, "the installer measured the real source before copying")
    assert_equal(consumed, prefix)
    assert_equal(file_text(destination), prefix > 0 and "previous sample" or nil)
    assert_true(not util.file_exists(destination .. ".part"))
    assert_equal(marked(context), nil)
    assert_equal(#lines_with(context, "bell.wav could not be installed (injected source I/O error)"), 1)
    assert_true(factory().load("dusk")); run_load(context)
    assert_equal(file_text(destination), original)
    assert_equal(marked(context), 1)
  end)
end

-- #1303: a source that exists but cannot be opened is a read error, not a
-- missing sample: the load stops, unmarked, and the next load tries again
test("a factory source that cannot be opened stops the load as a read error does", function()
  local context, _, dir = session()
  local source = dir .. "factory/dusk/audio/bell.wav"
  local destination = install_dir(context) .. "bell.wav"
  local size = params:get("v1_grain_size")
  local open, refused = io.open, 0
  io.open = function(path, mode)
    if path == source then
      refused = refused + 1
      return nil, path .. ": Permission denied", 13
    end
    return open(path, mode)
  end
  local ok, why = pcall(function() assert_true(factory().load("dusk")); run_load(context) end)
  io.open = open
  assert_true(ok, tostring(why))
  assert_true(refused > 0, "the source's open was refused")
  assert_equal(#lines_with(context, "bell.wav is missing from the set"), 0, "an existing sample is not called missing")
  assert_equal(#lines_with(context, "dusk not loaded: bell.wav could not be installed (" .. source
    .. ": Permission denied)"), 1, "one line names the open error")
  assert_true(not util.file_exists(destination), "nothing installed for it")
  assert_true(not util.file_exists(destination .. ".part"), "no .part")
  assert_near(params:get("v1_grain_size"), size, 1e-9, "no param of the set applied")
  assert_equal(marked(context), nil, "the set is left unmarked")
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(file_text(destination), file_text(source), "the next load copies it")
  assert_equal(marked(context), 1)
end)

-- #1331: an installed copy is never taken without its source's size to
-- compare: a source there that cannot be opened stops the load whatever
-- copy is installed (one cut short, or one whole), and leaves that copy;
-- each kind is its own test, so each fails alone
local function unopenable_source_over_copy(kind)
  local context, _, dir = session()
  local source = dir .. "factory/dusk/audio/bell.wav"
  local destination = install_dir(context) .. "bell.wav"
  local installed_text = kind == "whole" and file_text(source) or "cut short"
  util.make_dir(install_dir(context))
  write_text(destination, installed_text)
  local size, slot_2 = params:get("v1_grain_size"), params:get("buf2_file")
  local open = io.open
  io.open = function(path, mode)
    if path == source then return nil, path .. ": Permission denied", 13 end
    return open(path, mode)
  end
  local ok, why = pcall(function() assert_true(factory().load("dusk")); run_load(context) end)
  io.open = open
  assert_true(ok, tostring(why))
  assert_equal(#lines_with(context, "dusk not loaded: bell.wav could not be installed (" .. source
    .. ": Permission denied)"), 1, kind .. ": one line names the open error")
  assert_equal(file_text(destination), installed_text, kind .. ": the installed copy is left as it was")
  assert_true(not util.file_exists(destination .. ".part"), kind .. ": no .part")
  assert_equal(params:get("buf2_file"), slot_2, kind .. ": the slot is not given the copy")
  assert_near(params:get("v1_grain_size"), size, 1e-9, kind .. ": no param of the set applied")
  assert_equal(marked(context), nil, kind .. ": the set is left unmarked")
end

test("a source that cannot be opened stops the load over a copy cut short, which stays", function()
  unopenable_source_over_copy("cut short")
end)

test("a source that cannot be opened stops the load over a whole copy, which stays", function()
  unopenable_source_over_copy("whole")
end)

-- #1331: a source missing from the set (ENOENT) is a missing sample even
-- with a copy installed: one line, its slot line skipped, the copy left
test("a source missing from the set is skipped though a copy is installed, which stays", function()
  local context, _, dir = session()
  local destination = install_dir(context) .. "bell.wav"
  util.make_dir(install_dir(context))
  write_text(destination, "cut short")
  assert_true(os.remove(dir .. "factory/dusk/audio/bell.wav"), "the set's source removed")
  local slot_2 = params:get("buf2_file")
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(#lines_with(context, "dusk: bell.wav is missing from the set; its slot line is skipped"), 1,
    "one line names the missing sample")
  assert_equal(params:get("buf2_file"), slot_2, "its slot line is skipped: the copy is not loaded")
  assert_equal(file_text(destination), "cut short", "the installed copy is left as it was")
  assert_true(not util.file_exists(destination .. ".part"), "no .part is made for it")
  assert_equal(params:get("buf1_file"), install_dir(context) .. "pad.wav", "the rest loads")
  assert_equal(marked(context), 1, "and the load is whole, as for any missing sample")
end)

test("a load refuses a key the index lists not, and one that is no key", function()
  session()
  assert_equal(select(2, factory().load("dawn")), "no set")
  assert_equal(select(2, factory().load("../dusk")), "no set")
  assert_true(not factory().loading(), "no clock")
end)

-- #1917: a set naming a file outside its audio folder never steers a copy
-- or a slot outside audio/strata/factory/<key>-<version>/: a samples
-- entry ../x.wav refuses the set (a file there to copy, so the check alone
-- stops it), and a file line ../x.wav is skipped as naming no file
test("a samples entry naming ../x.wav refuses the set and writes nothing outside the install folder", function()
  local context = session({ prepare = function(dir)
    write_set_file(dir, "set.samples.data", h.tabutil_text({ version = 1, files = { ["pad.wav"] = {},
      ["../x.wav"] = {} } }))
    write_text(dir .. "factory/dusk/x.wav", "a file beside the set's audio folder")
  end })
  local loaded, why = factory().load("dusk")
  run_load(context)
  assert_equal(loaded, false, "refused")
  assert_equal(why, "unreadable")
  assert_equal(#lines_with(context, "a file entry is no name and record"), 1, "one line says why")
  local outside = context.audio_dir .. "strata/factory/x.wav"
  assert_true(not util.file_exists(outside), "nothing written outside the install folder")
  assert_true(not util.file_exists(outside .. ".part"), "not even a .part")
end)

test("a file line naming ../x.wav is skipped as naming no file of the set's audio", function()
  local context = session({ prepare = function(dir)
    write_set_file(dir, "set.params", set_params({ '"buf4_file": ../x.wav' }))
  end })
  local slot_4 = params:get("buf4_file")
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(#lines_with(context, "the line for buf4_file is skipped (names no file of the set's audio)"), 1,
    "one line names it")
  assert_equal(params:get("buf4_file"), slot_4, "slot 4 keeps its file")
  assert_equal(marked(context), 1, "the rest loads whole")
end)

-- 4d fix round 1: a set written on another machine (CRLF lines), and the
-- values norns' read takes (a negative, an exponent)
test("a CRLF set.params loads as its Unix copy, a negative and an exponent too", function()
  local lines = { "-- dusk", '"buf1_file": pad.wav', '"v1_grain_size": 3.1e-1', '"v1_pan": -0.5',
    '"v1_seq_length": 1.2E1', '"tuning_name": 19 equal' }
  local loaded = {}
  for _, ending in ipairs({ "\n", "\r\n" }) do
    local context = session({ prepare = function(dir)
      write_set_file(dir, "set.params", table.concat(lines, ending) .. ending)
    end })
    assert_true(factory().load("dusk")); run_load(context)
    local name = ending == "\n" and "unix" or "crlf"
    loaded[name] = { buf1_file = params:get("buf1_file"):sub(#install_dir(context) + 1),
      v1_grain_size = params:get("v1_grain_size"), v1_pan = params:get("v1_pan"),
      v1_seq_length = params:get("v1_seq_length"), tuning_name = params:get("tuning_name") }
  end
  assert_equal(loaded.unix.buf1_file, "pad.wav", "the slot line")
  assert_near(loaded.unix.v1_grain_size, 0.31, 1e-9, "an exponent")
  assert_near(loaded.unix.v1_pan, -0.5, 1e-9, "a negative")
  assert_equal(loaded.unix.v1_seq_length, 12, "an exponent of a number param")
  assert_equal(loaded.unix.tuning_name, "19 equal", "a text")
  for key, value in pairs(loaded.unix) do
    assert_equal(loaded.crlf[key], value, key .. ": the CRLF copy loads as the Unix one")
  end
  load_strata()
  assert_equal(factory().parse_params('"a": 1\r\n"b": two words\r\n').b, "two words", "the parser drops a line's \\r")
end)

-- 4d fix round 1: a file installed short (a power cut before the card
-- wrote it whole: the copy writes no fsync) is copied again
test("an installed file of another size than the set's is copied again", function()
  local context, _, dir = session()
  local install = install_dir(context)
  util.make_dir(install)
  write_text(install .. "pad.wav", "RIFF")
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(file_text(install .. "pad.wav"), file_text(dir .. "factory/dusk/audio/pad.wav"), "copied whole")
  assert_true(not util.file_exists(install .. "pad.wav.part"), "through its .part, gone")
end)

-- 4d fix round 1: the departures the report named
test("a set whose files cannot be read is refused before any clock", function()
  for _, case in ipairs({ { file = "set.samples.data", text = "garbage" }, { file = "set.params" } }) do
    local context, _, dir = session({ prepare = function(dir)
      if case.text then write_set_file(dir, case.file, case.text) else os.remove(dir .. "factory/dusk/" .. case.file) end
    end })
    local loaded, why = factory().load("dusk")
    assert_equal(loaded, false, case.file .. ": refused")
    assert_equal(why, "unreadable", case.file)
    assert_true(not factory().loading(), case.file .. ": no clock")
    assert_equal(#lines_with(context, "dusk not loaded: " .. dir .. "factory/dusk/" .. case.file), 1,
      case.file .. ": one line naming it")
  end
end)

test("a sample record the checks refuse is left out with one line; the file installs", function()
  local context = session({ prepare = function(dir)
    write_set_file(dir, "set.samples.data", h.tabutil_text({ version = 1, files = {
      ["pad.wav"] = { tempo = 1000 }, ["bell.wav"] = { key = 64 }, ["drone.wav"] = {} } }))
  end })
  assert_true(factory().load("dusk")); run_load(context)
  local install = install_dir(context)
  assert_equal(#lines_with(context, "pad.wav's settings are refused"), 1, "one line")
  assert_true(util.file_exists(install .. "pad.wav"), "the file is installed")
  assert_equal(stored_settings(context, install .. "pad.wav"), nil, "with no record")
  assert_equal(stored_settings(context, install .. "bell.wav").key, 64, "the others keep theirs")
  assert_equal(marked(context), 1, "and the load is whole")
end)

test("a pending set the index no longer lists loads nothing and is left", function()
  local first = load_strata()
  cleanup()
  util.make_dir(first.data_dir .. "strata/")
  write_text(first.data_dir .. "strata/factory.data", h.tabutil_text({ version = 1, pending = "gone", loaded = {} }))
  local context = session({ first_run = true, unstarted = true, data_subdir = folder_of(first) })
  assert_true(not factory().loading(), "no load: the marker was found")
  assert_equal(marker(context).pending, "gone", "the marker as it was")
end)

test("a first run whose marker cannot be written starts no load", function()
  local context = load_strata({script_dir = script_copy(), before_init = function(session)
    util.make_dir(session.data_dir .. "strata/factory.data.part")
  end})
  assert_true(not factory().loading(), "no load: pending could not be written first")
  assert_equal(#lines_with(context, "error: factory file not saved"), 1, "one line")
  assert_equal(marker(context), nil, "no factory.data")
end)

-- The first run (ruling 51)
test("a start with no index writes nothing", function()
  local context = load_strata()
  assert_equal(local_value("S").factory_clock, nil, "no load")
  assert_true(not util.file_exists(context.data_dir .. "strata/factory.data"), "no factory.data")
  assert_true(not util.file_exists(context.audio_dir .. "strata/factory"), "no install folder")
  finish_startup(context)
  assert_true(not util.file_exists(context.data_dir .. "strata/factory.data"), "nor after the start")
end)

test("a first run writes pending before the copy", function()
  local context = session({ first_run = true, unstarted = true })
  local held = marker(context)
  assert_equal(held.pending, "dusk", "factory.data names the first-run set as pending")
  assert_equal(next(held.loaded), nil, "and nothing loaded")
  assert_true(factory().loading(), "its load runs, not awaited")
  assert_true(not util.file_exists(install_dir(context) .. "bell.wav"), "before the first file")
end)

test("a whole load writes loaded and clears pending", function()
  local context, _, dir = session({ first_run = true, unstarted = true })
  run_load(context)
  assert_equal(marked(context), 1, "dusk loaded")
  assert_equal(marker(context).pending, nil, "pending cleared")
  assert_near(params:get("v1_grain_size"), 0.31, 1e-9, "the set's sound")
  cleanup()
  context = load_strata({ script_dir = dir, data_subdir = folder_of(context) })
  assert_true(not factory().loading(), "a second start runs nothing")
end)

test("a start that finds pending runs that load again, though a scenes file now exists", function()
  local context, _, dir = session({ first_run = true, unstarted = true })
  context.clock.advance()  -- the first file (bell.wav) installed, the clock asleep after it
  local install = install_dir(context)
  assert_true(util.file_exists(install .. "bell.wav") and not util.file_exists(install .. "drone.wav"), "one file in")
  cleanup()
  assert_true(util.file_exists(live_scenes(context)), "the cleanup wrote a scenes file")
  assert_equal(marker(context).pending, "dusk", "pending names the set")
  local restore, opened = h.watch_writes("never")
  context = load_strata({ script_dir = dir, data_subdir = folder_of(context) })
  assert_equal(local_value("S").scene_file.start_outcome, "loaded", "this start found a scenes file")
  assert_true(factory().loading(), "the load runs again")
  run_load(context)
  restore()
  local wrote = {}
  for _, name in ipairs(opened) do wrote[name:match("[^/]*$")] = true end
  assert_true(not wrote["bell.wav.part"], "the first file left alone")
  assert_true(wrote["drone.wav.part"] and wrote["pad.wav.part"], "the other two copied")
  assert_equal(marker(context).pending, nil, "pending cleared at its end")
  assert_equal(marked(context), 1)
end)

-- 4.0 (design section 2): the start-up's own voice starts stand down for a
-- first-run load, so the voices running one second in are the first scene's
test("after a first run the voices running one second in are the first scene's", function()
  local context = session({ first_run = true, unstarted = true, prepare = function(dir)
    write_set_scenes(dir, { [1] = { 3, 4 } })
  end })
  assert_equal(factory().first_run(), "loading", "the first run's load runs")
  context.clock.run_for(1)
  local S = local_value("S")
  for v = 1, S.constants.NUM_VOICES do assert_equal(S.voices[v].active, v == 3 or v == 4, "voice " .. v) end
  assert_equal(factory().first_run(), "recalled")
  assert_equal(STARTUP.clock, nil, "the start-up clock has ended")
end)

test("a first run whose set cannot load starts voices 1 and 2 as before", function()
  local context = session({ first_run = true, unstarted = true, prepare = function(dir)
    os.remove(dir .. "factory/dusk/set.params")
  end })
  context.clock.run_for(1)
  local S = local_value("S")
  assert_equal(S.voices[1].active, true); assert_equal(S.voices[2].active, true)
  assert_equal(factory().first_run(), "failed")
end)

-- #1916: a first run whose load fails inside its clock (a refused copy, a
-- step that raises) clears pending, so the next start never loads the set
-- over what the player did in between
for _, case in ipairs({ { why = "a refused copy", copy = true }, { why = "a step that raises" } }) do
  test("a first run that fails in its clock clears pending: " .. case.why, function()
    local restore = case.copy and h.watch_writes("pad.wav.part", { at = "write", after = 0 }) or function() end
    local context, _, dir = session({ first_run = true, unstarted = true })
    local param, real = params:lookup_param("v1_amp"), nil
    if not case.copy then
      real = param.action
      param.action = function() error("a probe's failing action") end
    end
    run_load(context)
    restore()
    if real then param.action = real end
    context.clock.take_errors()
    local S = local_value("S")
    assert_equal(factory().first_run(), "failed", case.why .. ": the first run failed")
    assert_equal(marker(context).pending, nil, case.why .. ": pending cleared")
    assert_equal(marked(context), nil, case.why .. ": nothing marked loaded")
    context.clock.run_for(1)
    assert_equal(running_voices(), "1 2", case.why .. ": voices 1 and 2 start")
    -- the player's session (a scene saved), then a restart
    run_voices({ 5 })
    capture_scene(5)
    S.scenes[5].name = "mine"
    S.lib.scenes.autosave()
    cleanup()
    context = load_strata({ script_dir = dir, data_subdir = folder_of(context) })
    S = local_value("S")
    assert_true(not factory().loading(), case.why .. ": the next start runs no load")
    assert_equal(factory().first_run(), "none", case.why .. ": and reports none")
    params:set("v1_grain_size", 0.2)  -- the player's sound at this start
    finish_startup(context)
    context.clock.run_for(2)
    assert_near(params:get("v1_grain_size"), 0.2, 1e-9, case.why .. ": the player's grain size stays")
    assert_equal(S.scenes[5].name, "mine", case.why .. ": the player's scene stays")
    assert_true(not util.file_exists(live_scenes(context) .. ".bak"), case.why .. ": no backup made")
  end)
end

-- #1916, the review's round 1: pending left on the card because its
-- clearing could not be written (the marker's write refused) never loads
-- over a player who has scenes: a start that finds pending loads only
-- while the live scenes hold none
test("a pending set left by a refused marker write never loads over the player's scenes", function()
  local restore = h.watch_writes("pad.wav.part", { at = "write", after = 0 })
  local context, _, dir = session({ first_run = true, unstarted = true })
  assert_equal(marker(context).pending, "dusk", "the first run wrote pending")
  util.make_dir(context.data_dir .. "strata/factory.data.part")  -- every later marker write fails
  run_load(context)
  restore()
  assert_equal(factory().first_run(), "failed", "the first run failed")
  assert_equal(marker(context).pending, "dusk", "pending could not be cleared")
  context.clock.run_for(1)
  local S = local_value("S")
  run_voices({ 5 })
  capture_scene(5)
  S.scenes[5].name = "mine"
  S.lib.scenes.autosave()
  cleanup()
  context = load_strata({ script_dir = dir, data_subdir = folder_of(context) })
  S = local_value("S")
  assert_true(not factory().loading(), "the next start runs no load")
  assert_equal(factory().first_run(), "none", "and reports none")
  finish_startup(context)
  context.clock.run_for(2)
  assert_equal(S.scenes[5].name, "mine", "the player's scene stays")
  assert_true(not util.file_exists(live_scenes(context) .. ".bak"), "no backup made")
end)

-- #2015: a name is the player's work too: a scenes file whose only content
-- is a name on an empty slot (S.lib.scenes.set_name names a slot, empty or
-- not, and autosaves) counts as scenes, so a pending set never loads over it
test("a pending first run never loads over a scenes file holding only a named empty slot", function()
  local first = session()
  local S = local_value("S")
  assert_true(S.lib.scenes.set_name(5, "mine"), "the player names an empty slot")
  cleanup()
  write_text(first.data_dir .. "strata/factory.data", h.tabutil_text({ version = 1, pending = "dusk", loaded = {} }))
  local context
  context, S = session({ first_run = true, unstarted = true, data_subdir = folder_of(first) })
  assert_equal(S.scene_file.start_outcome, "loaded", "the start read the scenes file")
  for slot = 1, S.constants.NUM_SCENES do
    assert_true(not S.scenes[slot].populated, "slot " .. slot .. " holds no scene")
    assert_equal(S.scenes[slot].name, slot == 5 and "mine" or "", "slot " .. slot .. "'s name")
  end
  assert_true(not factory().loading(), "no load")
  assert_equal(factory().first_run(), "none", "no first run")
  assert_equal(marker(context).pending, nil, "pending cleared")
  finish_startup(context)
  context.clock.run_for(2)
  assert_equal(S.scenes[5].name, "mine", "the player's name stays")
  assert_true(not util.file_exists(live_scenes(context) .. ".bak"), "no backup made")
end)

-- #2015, the other half: a populated scene with no name counts as scenes
-- too (the #1916 tests above capture and name theirs)
test("a pending first run never loads over a scenes file holding only an unnamed scene", function()
  local first = session()
  local S = local_value("S")
  run_voices({ 5 })
  capture_scene(5)
  S.lib.scenes.autosave()
  cleanup()
  write_text(first.data_dir .. "strata/factory.data", h.tabutil_text({ version = 1, pending = "dusk", loaded = {} }))
  local context
  context, S = session({ first_run = true, unstarted = true, data_subdir = folder_of(first) })
  assert_equal(S.scene_file.start_outcome, "loaded", "the start read the scenes file")
  for slot = 1, S.constants.NUM_SCENES do
    assert_equal(S.scenes[slot].populated and true or false, slot == 5, "slot " .. slot .. " holds a scene")
    assert_equal(S.scenes[slot].name, "", "slot " .. slot .. " has no name")
  end
  assert_true(not factory().loading(), "no load")
  assert_equal(factory().first_run(), "none", "no first run")
  assert_equal(marker(context).pending, nil, "pending cleared")
  finish_startup(context)
  context.clock.run_for(2)
  assert_true(S.scenes[5].populated, "the player's scene stays")
  assert_true(not util.file_exists(live_scenes(context) .. ".bak"), "no backup made")
end)

-- #1916, the re-review: a scenes file that reads as "unreadable" or "older"
-- is a player's scenes, set aside: a pending first run on the card never
-- loads over it, and the kept copy keeps its bytes
for _, case in ipairs({ { outcome = "unreadable", text = "garbage" },
  { outcome = "older", text = h.tabutil_text({ scenes = {} }) } }) do
  test("a pending first run never loads over a scenes file that reads as " .. case.outcome, function()
    local first = load_strata()
    cleanup()
    util.make_dir(first.data_dir .. "strata/")
    write_text(first.data_dir .. "strata/scenes.data", case.text)
    write_text(first.data_dir .. "strata/factory.data", h.tabutil_text({ version = 1, pending = "dusk", loaded = {} }))
    local context, S = session({ first_run = true, unstarted = true, data_subdir = folder_of(first) })
    assert_equal(S.scene_file.start_outcome, case.outcome, "the start read the file as " .. case.outcome)
    assert_true(not factory().loading(), case.outcome .. ": no load")
    assert_equal(factory().first_run(), "none", case.outcome .. ": no first run")
    assert_equal(marker(context).pending, nil, case.outcome .. ": pending cleared")
    assert_true(S.scene_file.backup ~= nil, case.outcome .. ": the file is kept aside")
    assert_equal(file_text(S.scene_file.backup), case.text, case.outcome .. ": its kept copy intact")
  end)
end

-- #2079: the refusal above is decided again from the player's files at each
-- start, never from a marker whose clearing could not be written. After the
-- first refusal the scenes file is kept aside (scenes.data.kept) and the
-- session's cleanup writes an empty live file, so the kept copy is what
-- still says the player has scenes.
-- A data folder holding scenes.data with text in it and factory.data with
-- dusk pending; marker_writes "fail" puts a folder at factory.data.part,
-- so every marker write is refused (#1916's way)
local function pending_over_scenes(text, marker_writes)
  local first = load_strata()
  cleanup()
  util.make_dir(first.data_dir .. "strata/")
  write_text(first.data_dir .. "strata/scenes.data", text)
  write_text(first.data_dir .. "strata/factory.data", h.tabutil_text({ version = 1, pending = "dusk", loaded = {} }))
  if marker_writes == "fail" then util.make_dir(first.data_dir .. "strata/factory.data.part") end
  return first
end

-- One start over first's data folder and the script folder dir (a new copy
-- when nil): the player's sound (v1_grain_size 0.2) set as it comes up, 2 s
-- run, then cleanup(), unless opts.before_cleanup (given the context and S)
-- runs first. What the start did: {outcome, loading, first_run, grain_size,
-- pending (the marker's after the 2 s), dir}
local function start_over(first, dir, opts)
  opts = opts or {}
  local context, S, script = session({ first_run = true, unstarted = true, data_subdir = folder_of(first),
    script_dir = dir })
  local did = { outcome = S.scene_file.start_outcome, loading = factory().loading(), first_run = factory().first_run(),
    dir = script }
  params:set("v1_grain_size", 0.2)
  context.clock.run_for(2)
  context.clock.take_errors()
  did.grain_size = params:get("v1_grain_size")
  local held = marker(context)
  did.pending = held and held.pending
  if opts.before_cleanup then opts.before_cleanup(context, S) end
  cleanup()
  return did
end

local function assert_refused(did, why)
  assert_true(not did.loading, why .. ": no load")
  assert_equal(did.first_run, "none", why .. ": no first run")
  assert_near(did.grain_size, 0.2, 1e-9, why .. ": the player's grain size stays")
end

for _, case in ipairs({ { outcome = "unreadable", text = "garbage" },
  { outcome = "older", text = h.tabutil_text({ scenes = {} }) } }) do
  test("a pending first run refused over a scenes file read as " .. case.outcome
    .. " is refused at every start while the marker cannot be written", function()
    local first = pending_over_scenes(case.text, "fail")
    local kept = first.data_dir .. "strata/scenes.data.kept"
    local did = start_over(first)
    assert_equal(did.outcome, case.outcome, "start 1 read the file as " .. case.outcome)
    assert_refused(did, "start 1")
    assert_equal(did.pending, "dusk", "start 1: pending could not be cleared")
    for start = 2, 3 do
      did = start_over(first, did.dir)
      assert_equal(did.outcome, "loaded", "start " .. start .. " read the empty file cleanup wrote")
      assert_refused(did, "start " .. start)
      assert_equal(did.pending, "dusk", "start " .. start .. ": pending still on the card")
    end
    assert_equal(file_text(kept), case.text, "the kept copy intact")
    assert_true(not util.file_exists(first.data_dir .. "strata/scenes.data.bak"), "no load's backup made")
  end)
end

test("a pending first run refused while the marker cannot be written is cleared once it can be", function()
  local first = pending_over_scenes("garbage", "fail")
  local did = start_over(first)
  assert_refused(did, "start 1")
  assert_equal(did.pending, "dusk", "start 1: pending could not be cleared")
  assert_true(os.remove(first.data_dir .. "strata/factory.data.part"), "the marker can be written again")
  did = start_over(first, did.dir)
  assert_refused(did, "start 2")
  assert_equal(did.pending, nil, "start 2: pending cleared")
  did = start_over(first, did.dir)
  assert_refused(did, "start 3")
  assert_equal(did.pending, nil, "start 3: nothing pending")
end)

-- the player's scenes back in a readable file (the kept copy put back as
-- the session's save, holding a scene of theirs): still refused
test("a pending first run stays refused once the player's scenes file reads again", function()
  local first = pending_over_scenes("garbage", "fail")
  local kept = first.data_dir .. "strata/scenes.data.kept"
  local did = start_over(first, nil, { before_cleanup = function(_, S)
    run_voices({ 5 })
    capture_scene(5)
    S.scenes[5].name = "mine"
  end })
  assert_refused(did, "start 1")
  assert_true(os.remove(kept), "the player removes the kept copy: the live file holds their scenes")
  local held
  did = start_over(first, did.dir, { before_cleanup = function(_, S) held = S.scenes[5].name end })
  assert_equal(did.outcome, "loaded", "start 2 read the scenes file")
  assert_refused(did, "start 2")
  assert_equal(held, "mine", "the player's scene stays")
  assert_equal(did.pending, "dusk", "start 2: pending still on the card")
end)

-- the player deletes the kept copy and has no scenes: the card is then as an
-- interrupted first run leaves it (pending, an empty scenes file), so the
-- load runs, as it must for that first run
test("a pending first run refused over an unreadable file loads once the player deletes it and has no scenes", function()
  local first = pending_over_scenes("garbage", "fail")
  local did = start_over(first)
  assert_refused(did, "start 1")
  assert_true(os.remove(first.data_dir .. "strata/scenes.data.kept"), "the player deletes the unreadable file")
  did = start_over(first, did.dir)
  assert_equal(did.outcome, "loaded", "start 2 read the empty file cleanup wrote")
  assert_true(did.loading, "start 2 runs the pending load")
  assert_near(did.grain_size, 0.31, 1e-9, "the set's sound")
end)

-- every write in the data folder refused (a read-only card): the unreadable
-- file cannot be moved, so each start reads it again and refuses
-- fn run while every write, rename and remove in folder is refused as on
-- a read-only mount (EROFS, 30: a rename of a name to itself too, so no
-- lookup there finds no such entry); put back after, an error included
local function read_only_folder(folder, fn)
  local inside = function(name) return tostring(name):sub(1, #folder) == folder end
  local real_open, real_rename, real_remove = io.open, os.rename, os.remove
  io.open = function(name, mode)
    if tostring(mode):find("[wa+]") and inside(name) then return nil, name .. ": Read-only file system", 30 end
    return real_open(name, mode)
  end
  os.rename = function(from, to)
    if inside(from) or inside(to) then return nil, from .. ": Read-only file system", 30 end
    return real_rename(from, to)
  end
  os.remove = function(name)
    if inside(name) then return nil, name .. ": Read-only file system", 30 end
    return real_remove(name)
  end
  local ran, failure = pcall(fn)
  io.open, os.rename, os.remove = real_open, real_rename, real_remove
  if not ran then error(failure, 0) end
end

test("a pending first run over an unreadable scenes file never loads in a read-only data folder", function()
  local first = pending_over_scenes("garbage")
  local folder = first.data_dir .. "strata/"
  read_only_folder(folder, function()
    local did
    for start = 1, 3 do
      did = start_over(first, did and did.dir)
      assert_equal(did.outcome, "unreadable", "start " .. start .. " read the file in place")
      assert_refused(did, "start " .. start)
      assert_equal(did.pending, "dusk", "start " .. start .. ": pending as it was")
    end
  end)
  assert_equal(file_text(folder .. "scenes.data"), "garbage", "the player's file as it was")
end)

-- a kept name whose lookup fails (a read-only mount answers every rename
-- with EROFS) still refuses, but its line names the failed lookup, never
-- scenes found: a fresh card (no scenes file, no marker) and a pending set
-- over the empty scenes file a cleanup wrote
for _, case in ipairs({ { why = "a fresh card", said = "'s first run is not run: " },
  { why = "a pending set", pending = true, said = "'s first run is not run again: " } }) do
  test("a kept name whose lookup fails is named as such in a read-only data folder: " .. case.why, function()
    local first = load_strata()
    cleanup()
    local folder = first.data_dir .. "strata/"
    if case.pending then
      write_text(folder .. "factory.data", h.tabutil_text({ version = 1, pending = "dusk", loaded = {} }))
    else
      os.remove(folder .. "scenes.data")  -- the one cleanup wrote
    end
    local context, S
    read_only_folder(folder, function()
      context, S = session({ first_run = true, unstarted = true, data_subdir = folder_of(first) })
    end)
    assert_equal(S.scene_file.start_outcome, case.pending and "loaded" or "missing", case.why .. ": the live file")
    assert_true(not factory().loading(), case.why .. ": no load")
    assert_equal(#lines_with(context, "were found"), 0, case.why .. ": no scenes said found")
    local said = lines_with(context, "first run is not run")
    assert_equal(#said, 1, case.why .. ": one line")
    assert_equal(said[1], "factory: dusk" .. case.said .. folder .. "scenes.data.kept could not be looked up ("
      .. folder .. "scenes.data.kept: Read-only file system)", case.why .. ": naming the failed lookup")
    assert_true(not util.file_exists(folder .. "scenes.data.kept"), case.why .. ": no such file")
  end)
end

-- a first run never starts where a start finding it pending would refuse it:
-- a kept scenes copy is the player's scenes, the live file missing or not
test("a kept scenes copy is no first run", function()
  local first = load_strata()
  cleanup()
  util.make_dir(first.data_dir .. "strata/")
  os.remove(first.data_dir .. "strata/scenes.data")  -- the one cleanup wrote
  write_text(first.data_dir .. "strata/scenes.data.kept.2", "garbage")
  local context, S = session({ first_run = true, unstarted = true, data_subdir = folder_of(first) })
  assert_equal(S.scene_file.start_outcome, "missing", "no live scenes file")
  assert_true(not factory().loading(), "no load")
  assert_equal(factory().first_run(), "none")
  assert_equal(marker(context).pending, nil, "nothing pending")
  assert_equal(next(marker(context).loaded), nil, "loaded = {}")
  -- one line, as the pending refusal prints one; the refusal is for good
  -- (the marker is found from now on) and SETUP's list still loads the set
  local said = lines_with(context, "first run is not run")
  assert_equal(#said, 1, "one console line")
  assert_equal(said[1], "factory: dusk's first run is not run: scenes of the player's were found ("
    .. first.data_dir .. "strata/scenes.data.kept.2)", "naming the kept copy")
  finish_startup(context)
  assert_true(factory().load("dusk"), "SETUP's list loads it by hand")
  run_load(context)
  assert_equal(marked(context), 1, "loaded whole")
end)

-- a kept name is taken as the data files take it (a link to nothing
-- occupies its name, data-files.md), so the two never disagree
test("a link to nothing at a kept scenes name is no first run", function()
  local first = load_strata()
  cleanup()
  util.make_dir(first.data_dir .. "strata/")
  os.remove(first.data_dir .. "strata/scenes.data")  -- the one cleanup wrote
  local link = first.data_dir .. "strata/scenes.data.kept"
  os.execute("ln -s " .. shell_quote(first.data_dir .. "strata/nothing-here") .. " " .. shell_quote(link))
  assert_true(io.open(link, "rb") == nil, "the link opens to no file")
  local context, S = session({ first_run = true, unstarted = true, data_subdir = folder_of(first) })
  assert_equal(S.scene_file.start_outcome, "missing", "no live scenes file")
  assert_true(not factory().loading(), "no load")
  assert_equal(factory().first_run(), "none")
  assert_equal(marker(context).pending, nil, "nothing pending")
end)

-- FACTORY.scenes_file repeats the live file's name, which lib/scenes.lua
-- keeps local: the file the scenes module writes must be the one the
-- loader looks beside, so a rename of either alone fails here
test("FACTORY.scenes_file names the file the scenes module writes", function()
  load_strata()
  local S = local_value("S")
  local name = S.lib.scenes.scene_data_dir .. factory().FACTORY.scenes_file
  os.remove(name)
  assert_true(not util.file_exists(name), "no file under FACTORY's name")
  assert_true(save_scenes_to_disk(), "the scenes module writes its live file")
  assert_true(util.file_exists(name), "under FACTORY's name")
end)

-- a pin: the voices start as before 4.0
test("a start with no first run reports none and starts voices 1 and 2", function()
  local context = session({ unstarted = true })
  context.clock.run_for(1)
  assert_equal(running_voices(), "1 2")
  assert_equal(factory().first_run(), "none")
end)

test("a start that finds the marker's pending set waits for its load as a first run does", function()
  local first = load_strata()
  cleanup()
  util.make_dir(first.data_dir .. "strata/")
  write_text(first.data_dir .. "strata/factory.data", h.tabutil_text({ version = 1, pending = "dusk", loaded = {} }))
  local context = session({ first_run = true, unstarted = true, data_subdir = folder_of(first), prepare = function(dir)
    write_set_scenes(dir, { [1] = { 3, 4 } })
  end })
  assert_equal(factory().first_run(), "loading", "the pending load runs")
  context.clock.run_for(1)
  assert_equal(running_voices(), "3 4", "one second in, the set's scene's voices")
  assert_equal(factory().first_run(), "recalled")
  assert_equal(marker(context).pending, nil, "pending cleared")
end)

test("a player whose scenes file was found gets loaded = {} and no load", function()
  local first = load_strata(); finish_startup(first)
  capture_scene(1)
  cleanup()
  local context = session({ first_run = true, unstarted = true, data_subdir = folder_of(first) })
  assert_true(not factory().loading(), "no load")
  local held = marker(context)
  assert_equal(held.version, 1)
  assert_equal(held.pending, nil)
  assert_equal(next(held.loaded), nil, "{version = 1, loaded = {}}")
end)

test("an unreadable scenes file is no first run", function()
  local first = load_strata()
  cleanup()
  util.make_dir(first.data_dir .. "strata/")
  write_text(first.data_dir .. "strata/scenes.data", "garbage")
  local context, S = session({ first_run = true, unstarted = true, data_subdir = folder_of(first) })
  assert_equal(S.scene_file.start_outcome, "unreadable")
  assert_true(not factory().loading(), "no load")
  assert_equal(next(marker(context).loaded), nil, "loaded = {}")
end)

-- #1917: a scenes file older than the floor is a player's scenes, set
-- aside: no first run either
test("an older scenes file is no first run", function()
  local first = load_strata()
  cleanup()
  util.make_dir(first.data_dir .. "strata/")
  write_text(first.data_dir .. "strata/scenes.data", h.tabutil_text({ scenes = {} }))
  local context, S = session({ first_run = true, unstarted = true, data_subdir = folder_of(first) })
  assert_equal(S.scene_file.start_outcome, "older")
  assert_true(not factory().loading(), "no load")
  assert_equal(factory().first_run(), "none")
  assert_equal(next(marker(context).loaded), nil, "loaded = {}")
end)

test("an unusable marker is set aside and counts as found", function()
  local first = load_strata()
  cleanup()
  util.make_dir(first.data_dir .. "strata/")
  write_text(first.data_dir .. "strata/factory.data", "garbage")
  local context = session({ first_run = true, unstarted = true, data_subdir = folder_of(first) })
  assert_true(not factory().loading(), "no load")
  assert_equal(file_text(context.data_dir .. "strata/factory.data.bak"), "garbage", "kept as factory.data.bak")
  assert_equal(#lines_with(context, "error loading factory file"), 1, "one line")
  assert_equal(next(marker(context).loaded), nil, "written afresh: loaded = {}")
end)

for _, stage in ipairs({"startup", "completion"}) do
  for _, occupied in ipairs({8, 9}) do
    test("factory marker at " .. stage .. " with " .. occupied .. " occupied backup names", function()
      local context
      if stage == "startup" then
        context = load_strata()
      else
        context = session()
        assert_true(factory().load("dusk"), "the set load starts")
      end
      local path = context.data_dir .. "strata/factory.data"
      util.make_dir(context.data_dir .. "strata/")
      local bytes = h.tabutil_text({version = 999, loaded = {dusk = 7, dawn = 4}})
      write_text(path, bytes)
      local backups = {}
      for number = 1, occupied do
        local backup = path .. ".bak" .. (number > 1 and "." .. number or "")
        backups[backup] = "previous backup " .. number
        write_text(backup, backups[backup])
      end

      if stage == "startup" then
        context = session({first_run = true, unstarted = true, data_subdir = folder_of(context)})
        assert_true(not factory().loading(), "a found marker suppresses the first run")
      else
        run_load(context)
        assert_near(params:get("v1_grain_size"), 0.31, 1e-9, "the set loaded")
      end
      for backup, original in pairs(backups) do
        assert_equal(file_text(backup), original, "existing backup " .. backup)
      end
      if occupied == 9 then
        assert_equal(file_text(path), bytes, "keep the incompatible marker in place")
      else
        assert_equal(file_text(path .. ".bak.9"), bytes, "back up the whole marker")
        local held = marker(context)
        assert_equal(held.version, 1)
        assert_equal(held.pending, nil)
        assert_equal(held.loaded.dusk, stage == "completion" and 1 or nil)
      end
    end)
  end
end

test("cleanup cancels the load clock", function()
  local context = session({ first_run = true, unstarted = true })
  assert_true(factory().loading())
  cleanup()
  assert_equal(local_value("S").factory_clock, nil, "no clock after cleanup")
  context.clock.run_for(1)
  assert_true(not util.file_exists(install_dir(context) .. "bell.wav"), "nothing copied after it")
end)

-- #847: a first run (or a pending one) whose load is refused clears
-- pending, so its line prints at that start alone
test("a first run whose load is refused prints its line once and is not tried again", function()
  local context, _, dir = session({ first_run = true, unstarted = true, prepare = function(dir)
    write_set_file(dir, "set.samples.data", "garbage")
  end })
  assert_true(not factory().loading(), "refused: no load")
  assert_equal(#lines_with(context, "dusk not loaded"), 1, "one line")
  assert_equal(marker(context).pending, nil, "pending cleared")
  assert_equal(next(marker(context).loaded), nil, "nothing loaded")
  cleanup()
  context = load_strata({ script_dir = dir, data_subdir = folder_of(context) })
  assert_true(not factory().loading(), "the next start runs nothing")
  assert_equal(#lines_with(context, "dusk not loaded"), 0, "and prints nothing")
end)

-- #1917: a pending set (a first run cut short) whose load is refused at the
-- next start clears pending too, keeping what is marked loaded
test("a pending load that is refused clears pending and keeps the loaded sets", function()
  local first = load_strata()
  cleanup()
  util.make_dir(first.data_dir .. "strata/")
  write_text(first.data_dir .. "strata/factory.data", h.tabutil_text({ version = 1, pending = "dusk",
    loaded = { dawn = 2 } }))
  local context, _, dir = session({ first_run = true, unstarted = true, data_subdir = folder_of(first),
    prepare = function(dir) write_set_file(dir, "set.samples.data", "garbage") end })
  assert_true(not factory().loading(), "refused: no load")
  assert_equal(factory().first_run(), "failed")
  assert_equal(#lines_with(context, "dusk not loaded"), 1, "one line")
  assert_equal(marker(context).pending, nil, "pending cleared")
  assert_equal(marker(context).loaded.dawn, 2, "the loaded sets kept")
  cleanup()
  context = load_strata({ script_dir = dir, data_subdir = folder_of(context) })
  assert_true(not factory().loading(), "the next start runs nothing")
  assert_equal(#lines_with(context, "dusk not loaded"), 0, "and prints nothing")
end)

-- #847: SETUP's list is closed by the cleanup step, its owner popped
test("cleanup closes SETUP's list", function()
  local _, S = session()
  show_page("SETUP")
  factory().open_list()
  local owner = S.lib.ui_modal.top()
  assert_true(factory().is_open() and owner ~= nil, "the list is the modal owner")
  cleanup()
  assert_true(not factory().is_open(), "closed")
  assert_true(S.lib.ui_modal.top() ~= owner, "its owner popped")
end)

-- SETUP's list
test("a second load while one runs is refused", function()
  local context, S = session()
  show_page("SETUP")
  factory().open_list()
  key(3, 1); key(3, 0)
  assert_true(factory().loading(), "K3 loads")
  local clock_id = S.factory_clock
  assert_equal(select(2, factory().load("dusk")), "loading", "load refuses a second")
  key(3, 1); key(3, 0)
  assert_equal(S.factory_clock, clock_id, "one clock")
  assert_equal(S.lib.ui_flash.text("hints"), "loading", "the list flashes loading")
  run_load(context)
  factory().close_list()
end)

-- #897: the armed prompt is the list's own hint row, as SCENES' overwrite
-- prompt is since #255, so a flash that comes meanwhile never hides that
-- the next K3 loads; it lapses by itself after the 2 s (the list animates)
test("the factory list draws its own prompt while armed, whatever flashes", function()
  local context, S = session()
  local path = context.data_dir .. "strata/scenes.data"
  S.lib.scenes.save(1)
  os.execute("mkdir -p '" .. path .. ".part/inside'")             -- the next write fails
  S.lib.scenes.save(2)
  assert_true(S.scene_file.unsaved, "a scene of this session is not on disk")
  show_page("SETUP")
  factory().open_list()
  next_frame(context)
  local idle_hints = hint_text(context)
  assert_equal(idle_hints, "K2:back E2:set K3:load", "the list's own keys")
  key(3, 1); key(3, 0)
  local armed_at = util.time()
  assert_true(not factory().loading(), "the first K3 only asks")
  next_frame(context)
  assert_equal(hint_text(context), "K3 again: drop unsaved", "the prompt")
  S.lib.ui_flash.start("hints", "B1 load failed", 5)              -- a flash for every page
  next_frame(context)
  assert_equal(hint_text(context), "K3 again: drop unsaved", "the prompt stays over the flash")
  key(1, 1)                                                       -- ALT: K3 does nothing (#897 review)
  next_frame(context)
  assert_true(not (hint_text(context) or ""):find("K3", 1, true), "under ALT the hint names no K3")
  key(3, 1); key(3, 0)
  assert_true(not factory().loading(), "ALT+K3 loads nothing")
  key(1, 0)
  next_frame(context)
  assert_equal(hint_text(context), "K3 again: drop unsaved", "ALT up: the prompt again")
  context.clock.run_for(armed_at + 1.8 - util.time())
  next_frame(context)
  assert_equal(hint_text(context), "K3 again: drop unsaved", "for the 2 s the second K3 has")
  context.clock.run_for(armed_at + 2.1 - util.time())
  next_frame(context)
  assert_equal(hint_text(context), "B1 load failed", "lapsed by itself: the flash shows")
  context.clock.run_for(3)
  next_frame(context)
  assert_equal(hint_text(context), idle_hints, "then the list's keys")
  key(3, 1); key(3, 0)
  S.lib.ui_flash.start("hints", "B1 load failed", 5)
  key(3, 1); key(3, 0)
  assert_true(factory().loading(), "the second K3 under the prompt loads, a flash or not")
  run_load(context)
  factory().close_list()
end)

-- #861: a set replaces every voice's sound, so VOICE's preset row names
-- no preset after it, as after a PSET read
test("a load clears the voices' preset names", function()
  local context, S = session()
  assert_true(S.lib.voice_presets.save(2, 1, "glass"), "a preset")
  assert_true(S.lib.voice_presets.load(1, 1), "loaded into voice 1")
  assert_true(S.lib.voice_presets.copy(4, 3), "voice 4 copied into voice 3")
  assert_true(factory().load("dusk")); run_load(context)
  assert_equal(S.lib.voice_presets.loaded_name(1), nil, "voice 1's name cleared")
  assert_equal(S.lib.voice_presets.loaded_name(3), nil, "voice 3's too")
  assert_equal(S.lib.voice_presets.preset(1).name, "glass", "the library is left alone")
end)

end
