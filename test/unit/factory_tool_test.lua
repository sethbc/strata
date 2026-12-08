-- test/unit/factory_tool_test.lua
-- The factory build tool (4.0, Task 2, design section 4): a session (the
-- real script on the stubs, tools/factory/lib/session.lua), a recipe's
-- helpers (recipe.lua), the checks of a set (verify.lua) and build
-- (factory.lua). The tool's modules are loaded with dofile; every folder a
-- test makes is under h.data_root. The tool writes with io.write, never
-- print, and so does this file (#1321).
-- Run alone: lua test/run.lua factory_tool

return function(h)
local test, assert_true, assert_equal, assert_near = h.test, h.assert_true, h.assert_equal, h.assert_near
local data_root, shell_quote, write_text, file_text = h.data_root, h.shell_quote, h.write_text, h.file_text

local TOOL = h.repo_root .. "/tools/factory/lib/"
local FIXTURE = h.repo_root .. "/test/fixtures/factory_tool/"
local TONE = FIXTURE .. "audio/tone.wav"
local SIDE_FILES = {"scenes", "macros", "matrix", "gestures", "sequences"}

-- A module of the tool, loaded once (each test that needs one loads it, so
-- a missing module fails the tests that use it, not the file)
local loaded = {}
local function tool(name)
  loaded[name] = loaded[name] or dofile(TOOL .. name .. ".lua")
  return loaded[name]
end

-- A fresh folder under the suite's own
local folders = 0
local function fresh_folder(name)
  folders = folders + 1
  local dir = data_root .. "factory-tool-" .. name .. "-" .. folders .. "/"
  local status, _, code = os.execute("mkdir -p " .. shell_quote(dir))
  assert_true(status == true or status == 0 or code == 0, "made " .. dir)
  return dir
end

local function exists(path)
  local file = io.open(path, "rb")
  if file then file:close() end
  return file ~= nil
end

-- Whether any of the problems holds text (plain)
local function names(problems, text)
  for _, problem in ipairs(problems or {}) do
    if tostring(problem):find(text, 1, true) then return true end
  end
  return false
end

local function listed(problems) return table.concat(problems or {}, "\n") end

-- How many of the problems hold text (plain)
local function count(problems, text)
  local found = 0
  for _, problem in ipairs(problems or {}) do
    if tostring(problem):find(text, 1, true) then found = found + 1 end
  end
  return found
end

-- fn(session) inside an open session, closed on every path
local function with_session(opts, fn)
  local s = tool("session").open(opts)
  local ok, err = pcall(fn, s)
  s:close()
  if not ok then error(err, 0) end
end

-- The fixture recipe built once into a factory folder of its own that
-- already lists another set (kept, with its first run); returns the folder
local built_dir
local function built()
  if built_dir then return built_dir end
  local out = fresh_folder("out")
  write_text(out .. "index.data", h.tabutil_text({version = 1, first_run = "other",
    sets = {{key = "other", name = "other", version = 2}}}))
  local ok, problems = tool("factory").build(FIXTURE .. "recipe.lua", {out = out, audio = FIXTURE .. "audio/"})
  assert_true(ok, "the fixture builds:\n" .. listed(problems))
  built_dir = out
  return out
end

-- A copy of the built factory folder, to change one thing in
local function built_copy(name)
  local dir = fresh_folder(name)
  os.execute("cp -R " .. shell_quote(built() .. ".") .. " " .. shell_quote(dir))
  return dir
end

-- A 16-bit mono 48 kHz WAV of frames frames, silent but for one sample
-- at peak (linear) in the middle; no string.pack (LuaJIT has none)
local function little_endian(value, width)
  local bytes = {}
  for index = 1, width do
    bytes[index] = string.char(value % 256)
    value = math.floor(value / 256)
  end
  return table.concat(bytes)
end
local function write_wav(path, frames, peak)
  local sample = math.floor(peak * 32768 + 0.5)
  local middle = math.floor(frames / 2)
  local data = string.rep("\0\0", middle) .. little_endian(sample, 2) .. string.rep("\0\0", frames - middle - 1)
  local header = "RIFF" .. little_endian(36 + #data, 4) .. "WAVE" .. "fmt " .. little_endian(16, 4)
    .. little_endian(1, 2) .. little_endian(1, 2) .. little_endian(48000, 4) .. little_endian(96000, 4)
    .. little_endian(2, 2) .. little_endian(16, 2) .. "data" .. little_endian(#data, 4)
  write_text(path, header .. data)
end

-- A built set's scenes ({version, scenes = {[slot] = scene}}), read and
-- written through a session's own data files (a test's change, never the
-- tool's): change(scenes) gets the slots
local function change_data(path, change)
  with_session({tier = "standard"}, function(s)
    local value = assert(s.S.lib.data_files.read(path))
    change(value.scenes)
    assert_true(s.S.lib.data_files.write(path, value), "written: " .. path)
  end)
end

test("a session opens the real script on the high tier and closes clean", function()
  local s = tool("session").open({tier = "high"})
  assert_equal(s.S.performance.tier, "high")
  local folder = s.context.data_dir
  s:close()
  assert_true(not exists(folder .. "strata/performance_active.data"), "the session's folder is gone")
end)

test("session.open refuses a second session, an unknown tier and an audio name holding a slash (#1908)", function()
  local session = tool("session")
  local ok, message = pcall(session.open, {tier = "low"})
  assert_true(not ok and tostring(message):find('tier is "high" or "standard", not low', 1, true) ~= nil,
    "an unknown tier: " .. tostring(message))
  ok, message = pcall(session.open, {tier = "high", audio = {["sub/tone.wav"] = TONE}})
  assert_true(not ok and tostring(message):find("audio is {[bare name] = path}, not sub/tone.wav", 1, true) ~= nil,
    "an audio name holding a slash: " .. tostring(message))
  with_session({tier = "standard"}, function(s)
    local second_ok, second = pcall(session.open, {tier = "high"})
    assert_true(not second_ok and tostring(second):find("another session is open", 1, true) ~= nil,
      "a second session: " .. tostring(second))
    assert_equal(s.S.performance.tier, "standard", "the open session is still the first")
  end)
end)

test("close gives print back as it was before the session opened", function()
  local before = print
  local s = tool("session").open({tier = "standard"})
  assert_true(print ~= before, "the session prints through its own print")
  s:close()
  assert_true(print == before, "print is what it was")
end)

test("a session on the standard tier runs standard, its printed lines and engine calls readable", function()
  with_session({tier = "standard"}, function(s)
    assert_equal(s.S.performance.tier, "standard")
    assert_true(#s:printed() > 0, "the start-up printed its lines")
    local mark = s:mark()
    toggle_voice(3)
    local log = s:engine_log(mark)
    assert_true(#log > 0, "toggling a voice sent engine calls")
    local found = false
    for _, call in ipairs(log) do found = found or (call[1] == "voiceOn" and call[2] == 2) end
    assert_true(found, "voiceOn for voice 3 (engine index 2) is in the log")
  end)
end)

test("settle answers for the engine, so a loaded file has settings", function()
  with_session({tier = "high", audio = {["tone.wav"] = TONE}}, function(s)
    local r = tool("recipe").helpers(s)
    r.file(1, "tone.wav", {tempo = 96, mode = 2, count = 4})
    s:settle()
    assert_equal(s.S.lib.samples.settings(1).count, 4)
    assert_equal(s.S.lib.samples.settings(1).tempo, 96)
    assert_equal(s.S.lib.slices.count(1), 4, "four equal slices")
    assert_equal(s.S.lib.buffers.status(1), "loaded")
  end)
end)

test("the fixture recipe builds a set the loader takes on both tiers", function()
  local out = built()
  local set = out .. "probe/"
  for _, name in ipairs({"set.params", "set.samples.data", "audio/tone.wav"}) do
    assert_true(exists(set .. name), "the set holds " .. name)
  end
  for _, name in ipairs(SIDE_FILES) do
    assert_true(exists(set .. "set." .. name .. ".data"), "the set holds set." .. name .. ".data")
  end
  assert_equal(file_text(set .. "audio/tone.wav"), file_text(TONE), "the audio is copied byte for byte")
  local verify = tool("verify")
  local index = assert(verify.index(out))
  local keys = {}
  for _, entry in ipairs(index.sets) do keys[entry.key] = entry end
  assert_true(keys.probe ~= nil and keys.probe.name == "probe" and keys.probe.version == 1, "the index lists probe")
  assert_true(keys.other ~= nil and keys.other.version == 2, "the index keeps the set it listed")
  assert_equal(index.first_run, "other", "the index keeps its first run")
  local ok, problems = verify.set(out, "probe")
  assert_true(ok, "verify.set:\n" .. listed(problems))
  ok, problems = verify.rules(out, "probe", index)
  assert_true(ok, "verify.rules:\n" .. listed(problems))
end)

test("the clean lines are what the fixture's clean load prints on both tiers, and it prints nothing else", function()
  local out, verify = built(), tool("verify")
  local matched = {}
  for _, tier in ipairs({"standard", "high"}) do
    with_session({tier = tier}, function(s)
      local dir = s.context.script_dir .. "factory/"
      os.execute("mkdir -p " .. shell_quote(dir .. "probe") .. " && cp -R " .. shell_quote(out .. "probe/.") .. " "
        .. shell_quote(dir .. "probe/") .. " && cp " .. shell_quote(out .. "index.data") .. " " .. shell_quote(dir))
      local from = #s:printed()
      assert_true(s.S.lib.factory.load("probe"), tier .. ": the load starts")
      s:settle()
      local lines = s:printed()
      assert_true(#lines > from, tier .. ": the load printed its information lines")
      for position = from + 1, #lines do
        local found = false
        for index, pattern in ipairs(verify.CLEAN_LINES) do
          if lines[position]:match(pattern) then found, matched[index] = true, true end
        end
        assert_true(found, tier .. ": a clean line: " .. lines[position])
      end
      assert_equal(s.S.current_scene, 1, tier .. ": the first scene is recalled")
    end)
  end
  for index, pattern in ipairs(verify.CLEAN_LINES) do
    assert_true(matched[index], "the fixture's load prints a line of " .. pattern)
  end
end)

test("a built set.params holds no rig line and no line the loader would refuse", function()
  local text = assert(file_text(built() .. "probe/set.params"))
  with_session({tier = "high"}, function(s)
    local factory, setup = s.S.lib.factory, s.S.lib.params_setup
    local strata = {}
    for _, id in ipairs(setup.record_param_ids()) do strata[id] = true end
    local lines, buffers = 0, 0
    for line in text:gmatch("[^\n]+") do
      local id, value = setup.pset_line(line)
      if id then
        lines = lines + 1
        assert_true(not factory.is_rig(id), "no rig line: " .. line)
        assert_true(params.lookup[id] ~= nil and strata[id], "a Strata param: " .. line)
        assert_true(factory.sound_param(params:lookup_param(id)), "a sound param: " .. line)
        if id:match("^buf%d+_file$") then
          buffers = buffers + 1
          assert_equal(value, "tone.wav", "a buffer line names its bare file")
        end
      end
    end
    assert_true(lines > 100, "the set names its sound params (" .. lines .. " lines)")
    assert_equal(buffers, 1, "one buffer line: slot 1's")
  end)
end)

-- A toured recipe (#1354) that turns its scene sequencer on, with a fade,
-- before a settle (r.file's) and before its later scenes: built once into a
-- folder of its own. Its folder and key
local held_dir
local function held_set()
  if held_dir then return held_dir, "held" end
  local path = fresh_folder("held-recipe") .. "held.lua"
  write_text(path, 'return {key = "held", name = "held", version = 1, audio = {"tone.wav"},\n'
    .. '  build = function(r)\n'
    .. '    r.set("scene_transition_time", 4)\n'
    .. '    r.voice(1, true); r.set("v1_amp", 0.3); r.set("filter_freq", 2000)\n'
    .. '    r.scene(1, "one")\n'
    .. '    r.set("scene_sequencer_enabled", 1)\n'
    .. '    r.set("v1_amp", 0.6); r.set("filter_freq", 8000)\n'
    .. '    r.file(1, "tone.wav")\n'
    .. '    r.scene(2, "two")\n'
    .. '    r.set("v1_amp", 0.5); r.scene(3, "three")\n'
    .. '    r.set("v1_amp", 0.45); r.scene(4, "four")\n'
    .. '  end}\n')
  local out = fresh_folder("held-out")
  local ok, problems = tool("factory").build(path, {out = out, audio = FIXTURE .. "audio/"})
  assert_true(ok, "the toured set builds:\n" .. listed(problems))
  held_dir = out
  return out, "held"
end

test("a settle inside a recipe lets nothing move a value a later scene captures (#1354)", function()
  -- r.file's settle comes after the scene sequencer is turned on: its first
  -- pass would fade toward scene 1 and scene 2 would capture values partway
  local out, key = held_set()
  with_session({tier = "high"}, function(s)
    local value = assert(s.S.lib.data_files.read(out .. key .. "/set.scenes.data"))
    assert_equal(value.scenes[2].data.voices[1].values.amp, 0.6, "scene 2 holds the amp the recipe set")
  end)
end)

test("build writes set.params with the first scene's values, the scene sequencer on (#1354)", function()
  local out, key = held_set()
  with_session({tier = "high"}, function(s)
    local value = assert(s.S.lib.data_files.read(out .. key .. "/set.scenes.data"))
    local lines = s.S.lib.factory.parse_params(assert(file_text(out .. key .. "/set.params")))
    assert_equal(lines.scene_sequencer_enabled, "1", "the sequencer is on in the set")
    local compared = 0
    for _, entry in ipairs(s.S.lib.scenes.scene_entries(value.scenes[1].data)) do
      local line = lines[entry.id]
      if line ~= nil and type(entry.value) == "number" then
        compared = compared + 1
        assert_near(tonumber(line), entry.value, 1e-9 * math.max(1, math.abs(entry.value)),
          "the line " .. entry.id .. " is scene 1's value")
      end
    end
    assert_true(compared > 50, "every scene field of scene 1 is compared (" .. compared .. ")")
  end)
end)

-- An --out that already holds an index and a set of key (two files of
-- its own), so a failed build can be seen to leave both alone
local function seeded_out(name, key)
  local out = fresh_folder(name)
  write_text(out .. "index.data", h.tabutil_text({version = 1, sets = {{key = key, name = "old " .. key, version = 1}}}))
  os.execute("mkdir -p " .. shell_quote(out .. key))
  write_text(out .. key .. "/set.params", "-- old " .. key .. "\n")
  write_text(out .. key .. "/old.txt", "the old set's own file\n")
  return out
end

-- What --out holds: every file under it, sorted, each with its bytes
local function out_state(out)
  local listing = io.popen("cd " .. shell_quote(out) .. " && find . -print | LC_ALL=C sort")
  local parts = {}
  for path in listing:lines() do parts[#parts + 1] = path .. "\n" .. (file_text(out .. path) or "<folder>") end
  listing:close()
  return table.concat(parts, "\n")
end

-- A device folder, made at run time: a high-tier session runs the fixture
-- recipe (and change(s, r), when given), recalls scene 1 with no fade, as
-- the maintainer does before saving (unless opts.unrecalled: the PSET then
-- holds the last scene's state), runs opts.after_recall(s) when given
-- (the drift's metro, a turn), saves PSET 7 in its data folder
-- and has its data folder (the device's dust/data/strata/) and audio folder
-- (dust/audio/) copied out before it closes. extra_audio adds files to the
-- session's audio ({[name] = path}). Returns pack's source: the PSET, the
-- data folder, the audio root, the audio folder's path in the session (the
-- prefix its buffer lines hold) and the fixture's audio as the rendered
-- samples
local PSET_SEVEN = "strata-07.pset"

-- A shell command that must work (its result read the portable way)
local function run_ok(command, what)
  local status, _, code = os.execute(command)
  assert_true(status == true or status == 0 or code == 0, what .. ": " .. command)
end

local function device_folder(name, change, extra_audio, opts)
  local dir = fresh_folder(name)
  local audio = {["tone.wav"] = TONE}
  for file, path in pairs(extra_audio or {}) do audio[file] = path end
  local source = {pset = dir .. "data/" .. PSET_SEVEN, data_dir = dir .. "data/", audio_root = dir .. "audio/",
    rendered = FIXTURE .. "audio/"}
  local recipe = dofile(FIXTURE .. "recipe.lua")
  with_session({tier = "high", audio = audio}, function(s)
    local r = tool("recipe").helpers(s)
    recipe.build(r)
    if change then change(s, r) end
    s:settle()
    if not (opts and opts.unrecalled) then recall_scene(1, 0) end
    if opts and opts.after_recall then opts.after_recall(s) end  -- what runs on a device before its save
    params:write(norns.state.data .. PSET_SEVEN, "probe")
    s:settle()
    assert_true(#s.errors == 0, "the session reported no errors:\n" .. listed(s.errors))
    source.audio_prefix = _path.audio
    run_ok("cp -R " .. shell_quote(norns.state.data) .. " " .. shell_quote(dir .. "data") .. " && cp -R "
      .. shell_quote(_path.audio) .. " " .. shell_quote(dir .. "audio"), "the device folder is copied out")
  end)
  return source
end

-- The fixture's device folder, made once; a copy of it to change one
-- thing in (the source's paths moved into the copy)
local device_dir
local function device_copy(name)
  device_dir = device_dir or device_folder("device")
  local dir = fresh_folder(name)
  local base = device_dir.data_dir:match("^(.*/)data/$")
  run_ok("cp -R " .. shell_quote(base .. ".") .. " " .. shell_quote(dir), "the device folder is copied")
  return {pset = dir .. "data/" .. PSET_SEVEN, data_dir = dir .. "data/", audio_root = dir .. "audio/",
    audio_prefix = device_dir.audio_prefix, rendered = device_dir.rendered}
end

-- A data file of a device folder, read and written through a session's
-- own data files (a test's change, never the tool's): change(value)
local function change_device_data(path, change)
  with_session({tier = "high"}, function(s)
    local value = assert(s.S.lib.data_files.read(path))
    change(value)
    assert_true(s.S.lib.data_files.write(path, value), "written: " .. path)
  end)
end

-- pack.set into a fresh folder: ok, problems, the folder
local function packed(name, source)
  local out = fresh_folder(name)
  local ok, problems = tool("pack").set(source, "probe", "probe", 1, out)
  return ok, problems, out
end

-- pack.set refused, into an --out that held an index and another set:
-- the refusal names text (a text only that refusal prints), no set of
-- probe is written and --out is byte for byte as it was. The problems
local function refused(name, source, text)
  local out = fresh_folder(name)
  write_text(out .. "index.data", h.tabutil_text({version = 1, sets = {{key = "other", name = "other", version = 1}}}))
  run_ok("mkdir -p " .. shell_quote(out .. "other"), "another set's folder")
  write_text(out .. "other/set.params", "-- other\n")
  local before = out_state(out)
  local ok, problems = tool("pack").set(source, "probe", "probe", 1, out)
  assert_true(not ok, name .. ": the pack fails")
  assert_true(names(problems, text), name .. ": the refusal says " .. text .. ":\n" .. listed(problems))
  assert_true(not exists(out .. "probe"), name .. ": no set is written")
  assert_equal(out_state(out), before, name .. ": --out is byte for byte as it was")
  return problems
end

-- A packed set's folder made a factory folder of its own (an index listing
-- it alone), so verify can load it
local function as_factory(out)
  write_text(out .. "index.data", h.tabutil_text({version = 1, sets = {{key = "probe", name = "probe", version = 1}}}))
  return out
end

-- A session draws the random sequences at its start from math.random:
-- seeded alike, two sessions draw alike
local SAME_DRAWS = 1201
test("a device folder packs to the set its recipe built", function()
  local recipe_out = fresh_folder("device-pack-built")
  math.randomseed(SAME_DRAWS)
  local built_ok, build_problems = tool("factory").build(FIXTURE .. "recipe.lua", {out = recipe_out, audio = FIXTURE .. "audio/"})
  assert_true(built_ok, "the fixture builds:\n" .. listed(build_problems))
  math.randomseed(SAME_DRAWS)
  local ok, problems, out = packed("device-pack", device_folder("device-pack-source"))
  assert_true(ok, "the device folder packs:\n" .. listed(problems))
  local mine, theirs = out .. "probe/", recipe_out .. "probe/"
  assert_equal(file_text(mine .. "set.params"), file_text(theirs .. "set.params"), "set.params, line for line")
  assert_equal(file_text(mine .. "audio/tone.wav"), file_text(theirs .. "audio/tone.wav"), "the audio, byte for byte")
  with_session({tier = "high"}, function(s)
    local data_files = s.S.lib.data_files
    for _, name in ipairs({"scenes", "macros", "matrix", "gestures", "sequences", "samples"}) do
      local file = "set." .. name .. ".data"
      local a, b = data_files.read(mine .. file), data_files.read(theirs .. file)
      assert_true(a ~= nil, "the packed set holds " .. file)
      assert_equal(data_files.encode(a), data_files.encode(b), file .. ", as a table")
    end
  end)
  local listing = io.popen("ls -A " .. shell_quote(mine .. "audio"))
  local files = listing:read("*a")
  listing:close()
  assert_equal(files, "tone.wav\n", "the audio folder holds the slot's file alone")
  math.randomseed(os.time())
end)

test("the pack command packs a device folder into --out under the name and version --out's index gives", function()
  local source = device_copy("command-source")
  local out = seeded_out("command-out", "probe")
  write_text(out .. "index.data", h.tabutil_text({version = 1, sets = {{key = "probe", name = "probe", version = 3}}}))
  local number = tonumber(PSET_SEVEN:match("(%d+)"))
  local ok, problems = tool("factory").pack(source.data_dir, number, "probe", {out = out, audio_root = source.audio_root,
    audio_prefix = source.audio_prefix, rendered = source.rendered, first_run = false})
  assert_true(ok, "the pack passes:\n" .. listed(problems))
  assert_true(not exists(out .. "probe/old.txt"), "the old set is replaced whole")
  assert_equal(file_text(out .. "probe/set.params"):match("^[^\n]*"), "-- probe", "the set's name from the index")
  local index = assert(tool("verify").index(out))
  assert_equal(index.sets[1].version, 3, "the version is kept")
  ok, problems = tool("factory").pack(source.data_dir, number, "nameless", {out = out, audio_root = source.audio_root,
    audio_prefix = source.audio_prefix, rendered = source.rendered})
  assert_true(not ok and names(problems, out .. "index.data lists no set nameless"), "a key the index does not name is"
    .. " refused:\n" .. listed(problems))
  -- the recipes are retired (#1902): the refusal says how to name the set, with no recipe path
  assert_true(names(problems, "{key, name, version}") and not names(problems, "recipe"),
    "it says to name the set in index.data, and names no recipe:\n" .. listed(problems))
end)

-- The device folder made with opts packed into a seeded --out by the pack
-- command: ok, problems (its notes among them), the packed set.params lines
-- ({[id] = raw}) and scene 1's values ({[id] = value}, from the packed
-- scenes, as the script lists them)
local function pack_device(name, opts)
  local source = device_folder(name, nil, nil, opts)
  local out = seeded_out(name .. "-out", "probe")
  local ok, problems = tool("factory").pack(source.data_dir, tonumber(PSET_SEVEN:match("(%d+)")), "probe",
    {out = out, audio_root = source.audio_root, audio_prefix = source.audio_prefix, rendered = source.rendered})
  local lines, scene = {}, {}
  if ok then
    with_session({tier = "high"}, function(s)
      lines = s.S.lib.factory.parse_params(file_text(out .. "probe/set.params"))
      local value = assert(s.S.lib.data_files.read(out .. "probe/set.scenes.data"))
      for _, entry in ipairs(s.S.lib.scenes.scene_entries(value.scenes[1].data)) do
        if entry.id ~= nil then scene[entry.id] = entry.value end
      end
    end)
  end
  return ok, problems, lines, scene
end

-- Every set.params line of a scene field holds scene 1's value
local function holds_scene_one(lines, scene, what)
  local compared = 0
  for id, value in pairs(scene) do
    if lines[id] ~= nil and type(value) == "number" then
      compared = compared + 1
      assert_near(tonumber(lines[id]), value, 1e-9 * math.max(1, math.abs(value)), what .. ": " .. id .. " is scene 1's")
    end
  end
  assert_true(compared > 50, what .. ": every scene field compared (" .. compared .. ")")
end

test("pack's list of the drift's keys is every param drift_update walks (#1354)", function()
  local keys = tool("pack").DRIFT_KEYS
  assert_true(type(keys) == "table" and #keys > 0, "pack names the drift's keys")
  with_session({tier = "high"}, function(s)
    params:set("v2_source", s.S.constants.SOURCE_SYNTH + 1)  -- a buffer voice drifts its position too
    params:set("v2_buf_pos", 0.5)  -- off the range's edge, where a step down is clamped back
    for voice = 1, s.S.constants.NUM_VOICES do
      if not s.S.voices[voice].active then toggle_voice(voice) end
    end
    local before = {}
    for _, id in ipairs(s.S.lib.params_setup.record_param_ids()) do before[id] = params:get(id) end
    for _ = 1, 5 do drift_update() end
    local moved = {}
    for id, value in pairs(before) do
      if params:get(id) ~= value then
        local key = id:match("^v%d+_(.+)$")
        local listed_key = false
        for _, name in ipairs(keys) do listed_key = listed_key or key == name end
        assert_true(listed_key, "drift_update walks " .. id .. ", which pack.DRIFT_KEYS does not name")
        moved[key] = true
      end
    end
    for _, name in ipairs(keys) do assert_true(moved[name], "drift_update walks " .. name) end
  end)
end)

test("pack writes the first scene's values of a PSET the drift walked after the recall, naming each line under one heading (#1354)", function()
  -- on a device the drift's metro moves v<i>_grain_pitch (and a buffer
  -- voice's buf_pos) of every running voice ten times a second
  local ok, problems, lines, scene = pack_device("drifted", {after_recall = function()
    for _ = 1, 20 do drift_update() end
  end})
  assert_true(ok, "the pack passes:\n" .. listed(problems))
  holds_scene_one(lines, scene, "drifted")
  assert_true(names(problems, "grain_pitch and buf_pos move by themselves on a device"),
    "the drift's heading line:\n" .. listed(problems))
  local named = 0
  for _, problem in ipairs(problems) do
    if problem:find("_grain_pitch was ", 1, true) or problem:find("_buf_pos was ", 1, true) then named = named + 1 end
  end
  assert_equal(named, 1, "voice 1's drifted pitch named with both values, no voice whose value held:\n" .. listed(problems))
  local line = ""
  for _, problem in ipairs(problems) do
    if problem:find("v1_grain_pitch was ", 1, true) then line = problem end
  end
  -- numbers, not text: LuaJIT writes 1.0 as 1
  local was, holds = tonumber(line:match("was (%S+) in the PSET")), tonumber(line:match("the set holds (%S+)$"))
  assert_true(was ~= nil and was ~= 1 and holds == 1, "both values, the drifted and scene 1's: " .. line)
end)

test("pack's set may be keyed raw: its staging folder's own names take no key (#1354)", function()
  local source = device_copy("keyed-raw")
  local out = seeded_out("keyed-raw-out", "raw")
  local ok, problems = tool("factory").pack(source.data_dir, tonumber(PSET_SEVEN:match("(%d+)")), "raw",
    {out = out, audio_root = source.audio_root, audio_prefix = source.audio_prefix, rendered = source.rendered})
  assert_true(ok, "the pack passes:\n" .. listed(problems))
  assert_true(exists(out .. "raw/set.params") and not exists(out .. "raw/old.txt"), "the new set replaced the old")
end)

test("pack writes scene 1's value over a live value the device never saved into it, and says so (#1354)", function()
  local ok, problems, lines, scene = pack_device("live-amp", {after_recall = function() params:set("v1_amp", 0.7) end})
  assert_true(ok, "the pack passes:\n" .. listed(problems))
  holds_scene_one(lines, scene, "live-amp")
  assert_true(names(problems, "v1_amp was 0.7 in the PSET; the set holds 0.4"), "the line with both values:\n" .. listed(problems))
  assert_true(names(problems, "scene 1's, which a load recalls: a change meant to ship must be saved into its scene"),
    "the closing line:\n" .. listed(problems))
end)

test("pack writes the first scene's values of a PSET saved in another scene's state (#1354)", function()
  -- saved after scene 4 with no recall: v2_source 2 (a buffer); scene 1 has 1
  local ok, problems, lines, scene = pack_device("unrecalled", {unrecalled = true})
  assert_true(ok, "the pack passes:\n" .. listed(problems))
  holds_scene_one(lines, scene, "unrecalled")
  assert_equal(lines.v2_source, "1", "v2_source is scene 1's")
  assert_true(names(problems, "v2_source was 2 in the PSET; the set holds 1"), "said:\n" .. listed(problems))
end)

test("pack refuses a slot with a start other than 0, naming the slot", function()
  local source = device_copy("start")
  change_device_data(source.data_dir .. "buffers.data", function(value) value.starts[1] = 0.1 end)
  local problems = refused("start-out", source, "from a start of 0.1 s, not 0")
  assert_true(names(problems, "slot 1"), "the slot named:\n" .. listed(problems))
end)

test("pack refuses a slot holding a take, naming the slot", function()
  local source = device_copy("take")
  local take = "strata/scratch/buf1.wav"
  run_ok("mkdir -p " .. shell_quote(source.audio_root .. "strata/scratch"), "the take folder")
  write_text(source.audio_root .. take, file_text(TONE))
  local text = file_text(source.pset):gsub('("buf1_file": )[^\n]*', function(key) return key .. source.audio_prefix .. take end)
  write_text(source.pset, text)
  local problems = refused("take-out", source, "holds a take")
  assert_true(names(problems, "slot 1"), "the slot named:\n" .. listed(problems))
end)

test("pack refuses a slot whose file is not one of the set's rendered samples, naming the slot", function()
  local source = device_copy("unrendered")
  source.rendered = fresh_folder("rendered-empty")
  write_wav(source.rendered .. "other.wav", 12000, 0.5)
  local problems = refused("unrendered-out", source, "which is not one of the set's rendered samples")
  assert_true(names(problems, "slot 1") and names(problems, "tone.wav"), "the slot and its file named:\n" .. listed(problems))
end)

test("pack refuses a slot whose file on the device differs in bytes from the rendered sample", function()
  -- a stale installed copy: the device was not playing what the repository would ship
  local source = device_copy("stale")
  write_wav(source.audio_root .. "tone.wav", 12000, 0.25)
  local problems = refused("stale-out", source, "differs in bytes from the rendered")
  assert_true(names(problems, "slot 1"), "the slot named:\n" .. listed(problems))
end)

test("pack refuses a PSET line whose id the script does not know, naming each (#1358)", function()
  -- a param renamed since the device's commit: its tuned value would be lost
  local source = device_copy("unknown-id")
  write_text(source.pset, file_text(source.pset) .. '"v1_old_amp": 0.25\n"filter_old_q": 2\n')
  local problems = refused("unknown-id-out", source, "v1_old_amp")
  assert_true(names(problems, "filter_old_q"), "every unknown id named:\n" .. listed(problems))
  assert_true(names(problems, "the script does not know"), "and why:\n" .. listed(problems))
  assert_true(names(problems, "--drop '^nb_'"), "and how to drop a foreign mod's params:\n" .. listed(problems))
end)

test("pack drops on purpose, and says so, a line whose id a --drop pattern matches (#1358)", function()
  local source = device_copy("drop")
  write_text(source.pset, file_text(source.pset) .. '"nb_jf_level": 3\n"nb_jf_mode": 1\n')
  source.drop = {"^nb_"}
  local out = fresh_folder("drop-out")
  local ok, problems, notes = tool("pack").set(source, "probe", "probe", 1, out)
  assert_true(ok, "the pack passes:\n" .. listed(problems))
  assert_true(names(notes, "dropped by --drop ^nb_: nb_jf_level") and names(notes, "dropped by --drop ^nb_: nb_jf_mode"),
    "each dropped line said:\n" .. listed(notes))
  assert_true(file_text(out .. "probe/set.params"):find("nb_jf", 1, true) == nil, "neither is packed")
end)

test("pack refuses a malformed --drop pattern by name, with Lua's reason, wherever its error comes (#1358)", function()
  -- each raises only on a subject that reaches its bad element
  for index, case in ipairs({{pattern = "^nb_[", why = "malformed pattern"}, {pattern = "nb[", why = "malformed pattern"},
      {pattern = "x%f", why = "missing '['"}}) do
    local source = device_copy("drop-malformed-" .. index)
    write_text(source.pset, file_text(source.pset) .. '"nb_x_level": 3\n')
    source.drop = {case.pattern}
    local problems = refused("drop-malformed-out-" .. index, source, "--drop " .. case.pattern .. " is no Lua pattern")
    assert_true(names(problems, case.why), case.pattern .. ": Lua's reason:\n" .. listed(problems))
  end
end)

test("pack refuses a --drop pattern that matches one of the set's sound params (#1358)", function()
  local source = device_copy("drop-sound")
  source.drop = {"^nb_", "^v1_am"}
  local problems = refused("drop-sound-out", source, "--drop ^v1_am matches v1_amp")
  assert_true(not names(problems, "--drop ^nb_ matches"), "the foreign pattern is not refused:\n" .. listed(problems))
end)

test("pack refuses a PSET whose side file the script's own write did not make, naming it (#1362)", function()
  -- the gestures file's write refused in the pack's session: the probe finds no file for that hook
  local source, session = device_copy("side-refused"), tool("session")
  local real_open = session.open
  session.open = function(opts)
    local s = real_open(opts)
    local data_files = s.S.lib.data_files
    local real_write = data_files.write
    data_files.write = function(path, ...)
      if tostring(path):match("probe%.gestures%.data$") then return false, "refused on purpose" end
      return real_write(path, ...)
    end
    return s
  end
  local ran, ok, problems = pcall(tool("pack").set, source, "probe", "probe", 1, fresh_folder("side-refused-out"))
  session.open = real_open
  assert_true(ran, "pack.set returns: " .. tostring(ok))
  assert_true(not ok and names(problems, "gestures"), "the side file named:\n" .. listed(problems))
end)

test("pack drops a rig line and norns' own line quietly, known or not (#1358)", function()
  local source = device_copy("rig-norns")
  -- norns' own (a system param the session knows, never Strata's) and a
  -- rig id this commit does not have
  write_text(source.pset, file_text(source.pset) .. '"output_level": -3\n"midi_old_channel": 3\n')
  local ok, problems, out = packed("rig-norns-out", source)
  assert_true(ok, "the pack passes:\n" .. listed(problems))
  local packed_text = file_text(out .. "probe/set.params")
  assert_true(packed_text:find("midi_old_channel", 1, true) == nil and packed_text:find("output_level", 1, true) == nil,
    "neither line is packed")
end)

test("pack refuses a data folder whose active tier is standard", function()
  local source = device_copy("standard")
  write_text(source.data_dir .. "performance_active.data",
    "tier standard\nbuffer_seconds 16\nmax_grains 128\nhistory_seconds 16\nreason test\n")
  refused("standard-out", source, "active tier is standard")
end)

test("pack refuses a slot whose buffers.data names another file than its PSET line", function()
  local source = device_copy("other-file")
  change_device_data(source.data_dir .. "buffers.data", function(value) value.paths[1] = source.audio_prefix .. "else.wav" end)
  local problems = refused("other-file-out", source, "so the start the PSET played is unknown")
  assert_true(names(problems, "slot 1"), "the slot named:\n" .. listed(problems))
end)

test("pack refuses a slot when the data folder has no buffers.data", function()
  local source = device_copy("no-buffers")
  assert_true(os.remove(source.data_dir .. "buffers.data"), "buffers.data removed")
  local problems = refused("no-buffers-out", source, "has no buffers.data, so its start is unknown")
  assert_true(names(problems, "slot 1"), "the slot named:\n" .. listed(problems))
end)

test("pack refuses a buffer line outside the device's audio folder", function()
  local source = device_copy("outside")
  source.audio_prefix = "/home/we/dust/audio/"  -- a norns' prefix: the session's lines are outside it
  local problems = refused("outside-out", source, "outside the device's audio folder /home/we/dust/audio/")
  assert_true(names(problems, "slot 1"), "the slot named:\n" .. listed(problems))
end)

test("pack refuses a slot whose file the audio root does not hold", function()
  local source = device_copy("no-copy")
  assert_true(os.remove(source.audio_root .. "tone.wav"), "the device's copy removed")
  local problems = refused("no-copy-out", source, "tone.wav, which is not under " .. source.audio_root)
  assert_true(names(problems, "slot 1"), "the slot named:\n" .. listed(problems))
end)

test("pack refuses two files of one name with different settings, naming both slots", function()
  local source = device_folder("two-records", function(s)
    local path = _path.audio .. "sub/tone.wav"
    run_ok("mkdir -p " .. shell_quote(_path.audio .. "sub") .. " && cp " .. shell_quote(TONE) .. " " .. shell_quote(path),
      "a second tone.wav in another folder")
    params:set("buf2_file", path)
    s:settle()
    assert_true(s.S.lib.samples.set(2, "tempo", 120), "slot 2's file gets a tempo of its own")
    s:settle()
  end)
  local problems = refused("two-records-out", source, "with different settings")
  assert_true(names(problems, "slots 1 and 2") and names(problems, "tone.wav"), "both slots and the name:\n" .. listed(problems))
end)

test("pack.set refuses a folder its cleanup could not remove, before writing anything (#1362)", function()
  -- a write that failed halfway removes the set's folder through
  -- remove_tree, which only takes a path inside the tool's temporary folder
  local source = device_copy("outside-root")
  for _, out in ipairs({"/nonexistent-factory-outside/", data_root .. "inside/../../outside/"}) do
    local ok, problems = tool("pack").set(source, "probe", "probe", 1, out)
    assert_true(not ok and names(problems, "outside the tool's temporary folder"), out .. ": refused:\n" .. listed(problems))
    assert_true(not exists(out .. "probe/set.params"), out .. ": nothing written")
  end
end)

test("pack.set refuses an out_dir that already holds the set's folder and leaves it as it was (#1908)", function()
  local source = device_copy("set-there")
  local out = fresh_folder("set-there-out")
  run_ok("mkdir -p " .. shell_quote(out .. "probe"), "the set's folder")
  write_text(out .. "probe/old.txt", "the old set's own file\n")
  local before = out_state(out)
  local ok, problems = tool("pack").set(source, "probe", "probe", 1, out)
  assert_true(not ok and names(problems, out .. "probe/ is there already"), "refused:\n" .. listed(problems))
  assert_equal(out_state(out), before, "the folder is byte for byte as it was")
end)

-- pack.set into a fresh folder while the write of the one file named
-- file_name fails: io.open refuses it, or gives fake (a file whose write
-- or close fails). ok, problems, the folder
local function packed_with_failing_write(name, file_name, fake)
  local source = device_copy(name)
  local out = fresh_folder(name .. "-out")
  local real_open = io.open
  io.open = function(path, mode)
    if type(path) == "string" and mode == "wb" and path:sub(-#file_name - 1) == "/" .. file_name then
      if fake then return fake end
      return nil, path .. ": refused on purpose"
    end
    return real_open(path, mode)
  end
  local ran, ok, problems = pcall(tool("pack").set, source, "probe", "probe", 1, out)
  io.open = real_open
  assert_true(ran, "pack.set returns: " .. tostring(ok))
  return ok, problems, out
end

test("a pack whose write fails halfway leaves no set, and a failed write or close is an error (#1908)", function()
  local cases = {
    {name = "open-fails"},
    {name = "write-fails", fake = {write = function() return nil, "no room, on purpose" end, close = function() return true end}},
    {name = "close-fails", fake = {write = function(self) return self end, close = function() return nil end}},
  }
  for _, case in ipairs(cases) do
    -- set.params is written before the side files: the set's folder holds it
    local ok, problems, out = packed_with_failing_write(case.name, "set.macros.data", case.fake)
    assert_true(not ok, case.name .. ": the pack fails")
    assert_true(names(problems, "cannot write " .. out .. "probe/set.macros.data"), case.name .. ": the file named:\n"
      .. listed(problems))
    assert_true(not exists(out .. "probe"), case.name .. ": no half a set is left")
  end
end)

test("two slots naming one file pack it once", function()
  local source = device_folder("two-slots", function(s)
    params:set("buf2_file", s:audio_path("tone.wav"))
    s:settle()
  end)
  local ok, problems, out = packed("two-slots-out", source)
  assert_true(ok, "the pack passes:\n" .. listed(problems))
  local text = file_text(out .. "probe/set.params")
  assert_true(text:find('"buf1_file": tone.wav\n', 1, true) ~= nil, "slot 1 names the file:\n" .. text)
  assert_true(text:find('"buf2_file": tone.wav\n', 1, true) ~= nil, "slot 2 names the file")
  local listing = io.popen("ls -A " .. shell_quote(out .. "probe/audio"))
  local files = listing:read("*a")
  listing:close()
  assert_equal(files, "tone.wav\n", "the file is copied once")
  with_session({tier = "high"}, function(s)
    local value = assert(s.S.lib.data_files.read(out .. "probe/set.samples.data"))
    local count = 0
    for _ in pairs(value.files) do count = count + 1 end
    assert_equal(count, 1, "one record")
    assert_equal(value.files["tone.wav"].count, 4, "the file's record")
  end)
  local verified, verify_problems = tool("verify").set(as_factory(out), "probe")
  assert_true(verified, "the set loads:\n" .. listed(verify_problems))
end)

test("a file whose name the loader would not accept is refused by name", function()
  -- "my loop.wav": the loader's file-name rule decides; pack says which file and why
  local rendered = fresh_folder("named-rendered")
  for _, file in ipairs({"tone.wav", "my loop.wav", " lead.wav"}) do write_text(rendered .. file, file_text(TONE)) end
  local spaced = device_folder("spaced", function(s)
    params:set("buf2_file", s:audio_path("my loop.wav"))
    s:settle()
  end, {["my loop.wav"] = TONE})
  spaced.rendered = rendered
  local ok, problems, out = packed("spaced-out", spaced)
  assert_true(ok, "the loader takes a space inside a name, so pack does:\n" .. listed(problems))
  assert_true(file_text(out .. "probe/set.params"):find('"buf2_file": my loop.wav\n', 1, true) ~= nil, "slot 2 names it")
  local verified, verify_problems = tool("verify").set(as_factory(out), "probe")
  assert_true(verified, "the set loads it:\n" .. listed(verify_problems))
  -- a leading space: a set.params line would read the name without it
  local leading = device_folder("leading", function(s)
    params:set("buf2_file", s:audio_path(" lead.wav"))
    s:settle()
  end, {[" lead.wav"] = TONE})
  leading.rendered = rendered
  problems = refused("leading-out", leading, "which the loader would read from a set.params line as \"lead.wav\"")
  assert_true(names(problems, "slot 2") and names(problems, '" lead.wav"'), "the slot and the file named:\n" .. listed(problems))
end)

-- An amend script (its text) in a fresh folder: its path
local function amend_script(name, text)
  local path = fresh_folder(name) .. name .. ".lua"
  write_text(path, text)
  return path
end

local AMP_SCRIPT = 'return function(r, session)\n  r.set("v1_amp", 0.2)\n  r.scene(1, "first")\nend\n'

test("amend loads the set, applies the script, and writes a set that verifies", function()
  -- the script sets v1_amp 0.2 and saves scene 1 again; the amended set's scene 1 holds 0.2
  local dir = as_factory(built_copy("amend"))
  local ok, problems = tool("factory").amend(dir, "probe", amend_script("amp", AMP_SCRIPT))
  assert_true(ok, "the amend passes:\n" .. listed(problems))
  with_session({tier = "high"}, function(s)
    local value = assert(s.S.lib.data_files.read(dir .. "probe/set.scenes.data"))
    assert_near(value.scenes[1].data.voices[1].values.amp, 0.2, 1e-9, "scene 1 holds the new amp")
    assert_equal(value.scenes[1].name, "first", "scene 1 keeps its name")
    assert_true(value.scenes[4].populated, "the other scenes are kept")
  end)
  assert_equal(file_text(dir .. "probe/audio/tone.wav"), file_text(TONE), "the audio is kept, byte for byte")
  local verify = tool("verify")
  local verified, verify_problems = verify.set(dir, "probe")
  assert_true(verified, "the amended set loads:\n" .. listed(verify_problems))
  verified, verify_problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(verified, "the amended set keeps the rules:\n" .. listed(verify_problems))
end)

test("amend refuses a script that gives a whole-number param a fraction and leaves the folder as it was (#1906)", function()
  local dir = as_factory(built_copy("amend-fraction"))
  local before = out_state(dir)
  local ok, problems = tool("factory").amend(dir, "probe", amend_script("fraction",
    'return function(r, session) r.set("scene_sequence_length", 4.5) end\n'))
  assert_true(not ok and names(problems, 'r.set("scene_sequence_length", 4.5)'), "the amend fails, naming r.set:\n"
    .. listed(problems))
  assert_equal(out_state(dir), before, "the factory folder is byte for byte as it was")
end)

-- The built set as a factory folder of its own in a git repository of
-- the test's own, committed and in the release tag v9.0.0
local function tagged_factory(name)
  local dir = as_factory(built_copy(name))
  local git = "git -C " .. shell_quote(dir) .. " -c user.name=factory -c user.email=factory@example.invalid"
    .. " -c commit.gpgsign=false "
  local status, _, code = os.execute(git .. "init -q && " .. git .. "add -A && " .. git .. "commit -q -m set && "
    .. git .. "tag v9.0.0")
  assert_true(status == true or status == 0 or code == 0, "a repository with the set in a release tag")
  return dir
end

test("amend refuses changed audio under an unchanged version when the set is in a release tag", function()
  local dir = tagged_factory("amend-tagged")
  local ok, problems = tool("factory").amend(dir, "probe", amend_script("amp-unchanged", AMP_SCRIPT))
  assert_true(ok, "the audio unchanged, the amend passes under the tag:\n" .. listed(problems))
  write_wav(dir .. "probe/audio/tone.wav", 12000, 0.25)  -- a sample rendered again
  local before = out_state(dir)
  ok, problems = tool("factory").amend(dir, "probe", amend_script("amp-tagged", AMP_SCRIPT))
  assert_true(not ok, "the amend fails")
  assert_true(names(problems, "v9.0.0") and names(problems, "tone.wav") and names(problems, "version 1"),
    "the tag, the file and the version named:\n" .. listed(problems))
  assert_equal(out_state(dir), before, "the factory folder is as it was")
  -- the set's version raised: its audio installs beside the old, so the amend passes
  write_text(dir .. "index.data", h.tabutil_text({version = 1, sets = {{key = "probe", name = "probe", version = 2}}}))
  ok, problems = tool("factory").amend(dir, "probe", amend_script("amp-raised", AMP_SCRIPT))
  assert_true(ok, "under version 2 the amend passes:\n" .. listed(problems))
end)

test("build refuses changed audio under an unchanged version when the set is in a release tag (#1362)", function()
  local dir = tagged_factory("build-tagged")
  local ok, problems = tool("factory").build(FIXTURE .. "recipe.lua", {out = dir, audio = FIXTURE .. "audio/"})
  assert_true(ok, "the audio unchanged, the build passes under the tag:\n" .. listed(problems))
  local rendered = fresh_folder("build-tagged-audio")
  write_wav(rendered .. "tone.wav", 12000, 0.25)  -- a sample rendered again
  local before = out_state(dir)
  ok, problems = tool("factory").build(FIXTURE .. "recipe.lua", {out = dir, audio = rendered})
  assert_true(not ok, "the build fails")
  assert_true(names(problems, "v9.0.0") and names(problems, "tone.wav") and names(problems, "version 1"),
    "the tag, the file and the version named:\n" .. listed(problems))
  assert_equal(out_state(dir), before, "the factory folder is as it was")
end)

test("pack refuses changed audio under an unchanged version when the set is in a release tag", function()
  local dir = tagged_factory("pack-tagged")
  local source = device_copy("pack-tagged-source")
  local number = tonumber(PSET_SEVEN:match("(%d+)"))
  local function pack_into()
    return tool("factory").pack(source.data_dir, number, "probe", {out = dir, audio_root = source.audio_root,
      audio_prefix = source.audio_prefix, rendered = source.rendered})
  end
  local ok, problems = pack_into()
  assert_true(ok, "the audio unchanged, the pack passes under the tag:\n" .. listed(problems))
  -- a sample rendered again, and played on the device
  source.rendered = fresh_folder("pack-tagged-rendered")
  write_wav(source.rendered .. "tone.wav", 12000, 0.25)
  write_text(source.audio_root .. "tone.wav", file_text(source.rendered .. "tone.wav"))
  local before = out_state(dir)
  ok, problems = pack_into()
  assert_true(not ok, "the pack fails")
  assert_true(names(problems, "v9.0.0") and names(problems, "tone.wav") and names(problems, "version 1"),
    "the tag, the file and the version named:\n" .. listed(problems))
  assert_equal(out_state(dir), before, "the factory folder is as it was")
  write_text(dir .. "index.data", h.tabutil_text({version = 1, sets = {{key = "probe", name = "probe", version = 2}}}))
  ok, problems = pack_into()
  assert_true(ok, "under version 2 the pack passes:\n" .. listed(problems))
end)

-- A recipe file (its text) in a fresh folder: its path
local function recipe_file(name, text)
  local path = fresh_folder(name) .. name .. ".lua"
  write_text(path, text)
  return path
end

test("a recipe that raises leaves nothing in --out", function()
  local recipe = recipe_file("broken", 'return {key = "broken", name = "broken", version = 1, audio = {},\n'
    .. '  build = function(r) r.voice(1, true); error("this recipe fails on purpose") end}\n')
  local out = seeded_out("broken-out", "broken")
  local before = out_state(out)
  local ok, problems = tool("factory").build(recipe, {out = out})
  assert_true(not ok, "the build fails")
  assert_true(names(problems, "fails on purpose"), "the recipe's error is a problem:\n" .. listed(problems))
  assert_equal(out_state(out), before, "--out is byte for byte as it was")
end)

test("a build removes its staging folder, whether it passed or failed (#1908)", function()
  local factory = tool("factory")
  local root = tool("session").helpers().data_root
  local function staging() return root .. "factory-build-" .. tostring(factory.builds) .. "/" end
  local ok, problems = factory.build(FIXTURE .. "recipe.lua", {out = fresh_folder("staging-passed"), audio = FIXTURE .. "audio/"})
  assert_true(ok, "the build passes:\n" .. listed(problems))
  assert_true(not exists(staging()), "no " .. staging() .. " after a build that passed")
  local recipe = recipe_file("staging-raises", 'return {key = "raises", name = "raises", version = 1, audio = {},\n'
    .. '  build = function(r) error("this recipe fails on purpose") end}\n')
  ok, problems = factory.build(recipe, {out = fresh_folder("staging-failed")})
  assert_true(not ok and names(problems, "fails on purpose"), "the build fails:\n" .. listed(problems))
  assert_true(not exists(staging()), "no " .. staging() .. " after a build that failed")
end)

test("a set that fails its checks leaves --out as it was", function()
  local recipe = recipe_file("short", 'return {key = "short", name = "short", version = 1, audio = {},\n'
    .. '  build = function(r) for n = 1, 3 do r.scene(n, "s" .. n) end end}\n')
  local out = seeded_out("short-out", "short")
  local before = out_state(out)
  local ok, problems = tool("factory").build(recipe, {out = out})
  assert_true(not ok, "the build fails")
  assert_true(names(problems, "3 scenes"), "the rule is a problem:\n" .. listed(problems))
  assert_equal(out_state(out), before, "--out is byte for byte as it was")
end)

-- The fixture built into out while some moves fail, as a copy across
-- filesystems or a rename can: rules is a list of {to = <path under out,
-- or nil for any>, from = <path under out, or nil for any>}, each failing
-- the first move it matches (the moves after it work). build's ok and
-- problems
local function build_with_failing_moves(out, rules)
  local factory = tool("factory")
  local real_mv, real_rename = factory.mv, factory.rename
  local used = {}
  local function failing(real)
    return function(from, to)
      for index, rule in ipairs(rules) do
        if not used[index] and (rule.to == nil or to == out .. rule.to)
            and (rule.from == nil or from == out .. rule.from) then
          used[index] = true
          return false
        end
      end
      return real(from, to)
    end
  end
  factory.mv, factory.rename = failing(real_mv), failing(real_rename)
  local ran, ok, problems = pcall(factory.build, FIXTURE .. "recipe.lua", {out = out, audio = FIXTURE .. "audio/"})
  factory.mv, factory.rename = real_mv, real_rename
  assert_true(ran, "build returns: " .. tostring(ok))
  return ok, problems
end

-- The fixture built over a seeded --out while the first move whose
-- destination is fail_to fails (putting things back works): --out as it was
local function failed_replace(name, fail_to)
  local out = seeded_out(name, "probe")
  local before = out_state(out)
  local ok, problems = build_with_failing_moves(out, {{to = fail_to}})
  assert_true(not ok, "the build fails")
  assert_true(#problems > 0, "a problem names the failed move")
  assert_equal(out_state(out), before, "--out is byte for byte as it was")
end

test("a build over a set of its key replaces it whole and leaves no hidden name", function()
  local out = seeded_out("replace", "probe")
  local ok, problems = tool("factory").build(FIXTURE .. "recipe.lua", {out = out, audio = FIXTURE .. "audio/"})
  assert_true(ok, "the build passes:\n" .. listed(problems))
  assert_true(not exists(out .. "probe/old.txt"), "the old set's own file is gone")
  assert_true(file_text(out .. "probe/set.params"):find('"v1_amp"', 1, true) ~= nil, "the new set.params")
  local listing = io.popen("ls -A " .. shell_quote(out))
  local entries = {}
  for entry in listing:lines() do entries[#entries + 1] = entry end
  listing:close()
  table.sort(entries)
  assert_equal(table.concat(entries, " "), "index.data probe", "--out holds the index and the set alone")
end)

test("a replace whose move of the set fails leaves --out as it was", function()
  failed_replace("set-move", "probe")
end)

test("a replace whose move of the index fails leaves --out as it was", function()
  failed_replace("index-move", "index.data")
end)

test("when the index's move and taking the new set back both fail, the error says the set was left", function()
  -- over an old set: the new set left at <out>probe, the old one at .probe.old
  local out = seeded_out("undo-old", "probe")
  local ok, problems = build_with_failing_moves(out, {{to = "index.data"}, {from = "probe", to = ".probe.new"}})
  assert_true(not ok, "the build fails")
  assert_true(names(problems, "left at " .. out .. "probe beside the old index"), "the new set named:\n" .. listed(problems))
  assert_true(names(problems, out .. ".probe.old"), "the old set named:\n" .. listed(problems))
  -- into an --out with an index and no set of the key
  out = fresh_folder("undo-new")
  write_text(out .. "index.data", h.tabutil_text({version = 1, sets = {}}))
  ok, problems = build_with_failing_moves(out, {{to = "index.data"}, {from = "probe", to = ".probe.new"}})
  assert_true(not ok, "the build fails")
  assert_true(names(problems, "left at " .. out .. "probe beside the old index"), "the new set named:\n" .. listed(problems))
  assert_true(not names(problems, ".probe.old"), "no old set to name:\n" .. listed(problems))
end)

test("a failed build that cannot take its new set back out of --out says it is left there (#1362)", function()
  -- the index's copy fails, then moving the copied set back to staging fails
  local out = seeded_out("left-new", "probe")
  local ok, problems = build_with_failing_moves(out, {{to = ".index.data.new"}, {from = ".probe.new"}})
  assert_true(not ok, "the build fails")
  assert_true(names(problems, out .. ".probe.new could not be taken back out"), "the hidden set named:\n" .. listed(problems))
  assert_true(exists(out .. ".probe.new/set.params"), "it is there")
  assert_equal(file_text(out .. "probe/old.txt"), "the old set's own file\n", "the old set is in place")
  -- the leftover marked, so it differs from the set the next build makes
  -- (#1907): without the clearing, the new set's move goes inside it and
  -- the rename installs the leftover, the new set nested in it
  write_text(out .. ".probe.new/STALE.txt", "the leftover's own file\n")
  ok, problems = tool("factory").build(FIXTURE .. "recipe.lua", {out = out, audio = FIXTURE .. "audio/"})
  assert_true(ok, "the next build clears it and passes:\n" .. listed(problems))
  assert_true(not exists(out .. ".probe.new"), "the hidden name is gone")
  assert_true(not exists(out .. "probe/STALE.txt"), "the set in place is not the leftover")
  assert_true(not exists(out .. "probe/probe/set.params"), "no set is nested in the one in place")
  assert_true(file_text(out .. "probe/set.params"):find('"v1_amp"', 1, true) ~= nil, "the new set is in place")
end)

test("a build whose old set cannot be cleared away passes, names the folder, and the next build says why it refuses", function()
  local out = seeded_out("clear", "probe")
  local ok, problems = build_with_failing_moves(out, {{from = ".probe.old"}})
  assert_true(ok, "the set is built, verified and in place:\n" .. listed(problems))
  assert_true(file_text(out .. "probe/set.params"):find('"v1_amp"', 1, true) ~= nil, "the new set is in place")
  assert_true(names(problems, out .. ".probe.old") and names(problems, "can be deleted"),
    "the old folder named, and that it can be deleted:\n" .. listed(problems))
  ok, problems = tool("factory").build(FIXTURE .. "recipe.lua", {out = out, audio = FIXTURE .. "audio/"})
  assert_true(not ok, "the next build refuses")
  assert_true(names(problems, out .. ".probe.old") and names(problems, "an earlier build left"),
    "the refusal says an earlier build left it:\n" .. listed(problems))
end)

test("the command line exits 0 only when every check passed, a problem a line", function()
  local command = "cd " .. shell_quote(h.repo_root) .. " && lua tools/factory/lib/factory.lua verify "
  local function run(dir)
    local log = dir .. "verify.log"
    local status, _, code = os.execute(command .. shell_quote(dir) .. " > " .. shell_quote(log) .. " 2>&1")
    return (status == true or status == 0 or code == 0), file_text(log) or ""
  end
  local function probe_only(dir)  -- the copy's index lists probe alone (the build's also lists another)
    write_text(dir .. "index.data", h.tabutil_text({version = 1, sets = {{key = "probe", name = "probe", version = 1}}}))
    return dir
  end
  local passed, text = run(probe_only(built_copy("cli-clean")))
  assert_true(passed, "a clean set exits 0:\n" .. text)
  local broken = probe_only(built_copy("cli-broken"))
  write_text(broken .. "probe/set.params", file_text(broken .. "probe/set.params") .. '"no_such_param": 1\n')
  passed, text = run(broken)
  assert_true(not passed, "a refused line exits non-zero")
  assert_true(text:find("no_such_param", 1, true) ~= nil, "the problem is written:\n" .. text)
end)

test("the command line refuses build, pack and amend under LuaJIT and writes nothing (#1908)", function()
  -- under lua a jit global stands in for LuaJIT's (under luajit it is there)
  local factory = tool("factory")
  local out = seeded_out("jit-out", "probe")
  local before, builds = out_state(out), factory.builds
  local had_jit, real_stderr, written = rawget(_G, "jit"), io.stderr, {}
  if not had_jit then rawset(_G, "jit", {version = "LuaJIT (a test's stand-in)"}) end
  io.stderr = {write = function(self, ...)
    for index = 1, select("#", ...) do written[#written + 1] = tostring((select(index, ...))) end
    return self
  end}
  local commands = {
    {"build", FIXTURE .. "recipe.lua", "--out", out, "--audio", FIXTURE .. "audio/"},
    {"pack", out .. "data/", "7", "probe", "--out", out, "--audio-root", out .. "audio/", "--rendered", FIXTURE .. "audio/"},
    {"amend", out, "probe", out .. "script.lua"},
  }
  local statuses = {}
  local ran, failure = pcall(function()
    for index, words in ipairs(commands) do statuses[index] = factory.main(words) end
  end)
  io.stderr = real_stderr
  if not had_jit then rawset(_G, "jit", nil) end
  assert_true(ran, "main returns: " .. tostring(failure))
  for index, words in ipairs(commands) do assert_equal(statuses[index], 2, words[1] .. " exits 2") end
  local text = table.concat(written)
  local _, count = text:gsub("sets are written with lua %(5%.3%), never LuaJIT\n", "")
  assert_equal(count, #commands, "each says why:\n" .. text)
  assert_equal(factory.builds, builds, "no build ran")
  assert_equal(out_state(out), before, "--out is byte for byte as it was")
end)

test("the command line removes its temporary folder when the command raises outside a build (#1362)", function()
  -- verify's index check made to make the tool's temporary folder (its
  -- helpers' data root), write its path down and raise
  local root_file = fresh_folder("cli-raise") .. "root.txt"
  local inject = "package.loaded['factory_tool.verify'] = {index = function()"
    .. " local h = package.loaded['factory_tool.session'].helpers()"
    .. " local file = io.open(os.getenv('FACTORY_ROOT_FILE'), 'w'); file:write(h.data_root); file:close()"
    .. " error('raised on purpose', 0) end}"
  local log = root_file .. ".log"
  local status, _, code = os.execute("cd " .. shell_quote(h.repo_root) .. " && env -u STRATA_TEST_DATA_ROOT FACTORY_ROOT_FILE="
    .. shell_quote(root_file) .. " lua -e " .. shell_quote(inject) .. " tools/factory/lib/factory.lua verify "
    .. shell_quote(data_root) .. " > " .. shell_quote(log) .. " 2>&1")
  if type(code) ~= "number" then code = (status == true and 0) or (type(status) == "number" and math.floor(status / 256)) or -1 end
  local root = file_text(root_file)
  assert_true(root ~= nil and root:match("^/tmp/lua_") ~= nil, "the tool made its temporary folder: " .. tostring(root))
  assert_equal(code, 1, "it exits 1:\n" .. (file_text(log) or ""))
  assert_true((file_text(log) or ""):find("raised on purpose", 1, true) ~= nil, "the error is written")
  local probe = io.popen("test -e " .. shell_quote(root) .. " && echo there")
  local there = probe:read("*a")
  probe:close()
  assert_equal(there, "", "the temporary folder is gone")
end)

-- The tool's command line as a user types it (the words shell-quoted),
-- run with lua from the repository's root: its exit status and output
local function command_line(words, log)
  local quoted = {}
  for index, word in ipairs(words) do quoted[index] = shell_quote(word) end
  local status, _, code = os.execute("cd " .. shell_quote(h.repo_root) .. " && lua tools/factory/lib/factory.lua "
    .. table.concat(quoted, " ") .. " > " .. shell_quote(log) .. " 2>&1")
  -- Lua 5.3 gives the exit code; LuaJIT the wait status
  if type(code) ~= "number" then code = (status == true and 0) or (type(status) == "number" and math.floor(status / 256)) or -1 end
  return code, file_text(log) or ""
end

-- A device folder as a norns' pull gives it: the session's audio folder in
-- every path the PSET, buffers.data and samples.data hold made a norns'
-- dust/audio/, so pack's default prefix reads it
local function norns_device_copy(name)
  local source, norns_audio = device_copy(name), "/home/we/dust/audio/"
  local prefix = source.audio_prefix
  local function moved(path)
    return (type(path) == "string" and path:sub(1, #prefix) == prefix) and (norns_audio .. path:sub(#prefix + 1)) or path
  end
  local text = file_text(source.pset):gsub('("buf%d+_file": )([^\n]*)', function(key, value) return key .. moved(value) end)
  write_text(source.pset, text)
  change_device_data(source.data_dir .. "buffers.data", function(value)
    for slot, path in pairs(value.paths) do value.paths[slot] = moved(path) end
  end)
  change_device_data(source.data_dir .. "samples.data", function(value)
    for _, entry in ipairs(value.files) do entry.path = moved(entry.path) end
  end)
  source.audio_prefix = nil
  return source
end

test("the pack command line packs as typed, exits 0 only when every check passed, and refuses a missing or unknown flag", function()
  local source = norns_device_copy("cli-pack-source")
  local out = seeded_out("cli-pack-out", "probe")
  local number = PSET_SEVEN:match("(%d+)")
  local log = out .. "../cli-pack.log"
  local words = {"pack", source.data_dir, number, "probe", "--out", out, "--audio-root", source.audio_root,
    "--rendered", source.rendered}
  local code, text = command_line(words, log)
  assert_equal(code, 0, "a clean pack exits 0:\n" .. text)
  assert_true(text:find("pack: every check passed", 1, true) ~= nil, "it says so:\n" .. text)
  assert_true(file_text(out .. "probe/set.params"):find('"buf1_file": tone.wav\n', 1, true) ~= nil, "the set is in --out")
  local before = out_state(out)
  words[#words + 1] = "--first-run"  -- a first-run set must have no audio: the rules fail
  code, text = command_line(words, log)
  assert_equal(code, 1, "a pack that fails a check exits 1:\n" .. text)
  assert_true(text:find("first-run set has audio", 1, true) ~= nil, "the problem is written, a line:\n" .. text)
  assert_true(text:find("every check passed", 1, true) == nil, "and no line says it passed")
  assert_equal(out_state(out), before, "--out is as it was")
  code, text = command_line({"pack", source.data_dir, number, "probe", "--out", out, "--audio-root", source.audio_root}, log)
  assert_equal(code, 2, "a missing --rendered exits 2:\n" .. text)
  assert_true(text:find("usage: ", 1, true) ~= nil, "with the usage line:\n" .. text)
  code, text = command_line({"pack", source.data_dir, number, "probe", "--out", out, "--audio-root", source.audio_root,
    "--rendered", source.rendered, "--audio", source.rendered}, log)
  assert_equal(code, 2, "an unknown flag exits 2:\n" .. text)
  assert_true(text:find("unknown option --audio", 1, true) ~= nil and text:find("usage: ", 1, true) ~= nil,
    "named, with the usage line:\n" .. text)
  assert_equal(out_state(out), before, "--out is as it was")
end)

test("the pack command line takes --drop more than once, each pattern its own (#1358)", function()
  local source = norns_device_copy("cli-drop-source")
  write_text(source.pset, file_text(source.pset) .. '"nb_jf_level": 3\n"wsyn_old_ramp": 2\n')
  local out = seeded_out("cli-drop-out", "probe")
  local code, text = command_line({"pack", source.data_dir, PSET_SEVEN:match("(%d+)"), "probe", "--out", out,
    "--audio-root", source.audio_root, "--rendered", source.rendered, "--drop", "^nb_", "--drop", "^zz_"}, out .. "../cli-drop.log")
  assert_equal(code, 0, "an unknown rig id (wsyn_) is dropped quietly, nb_ by its pattern:\n" .. text)
  assert_true(text:find("dropped by --drop ^nb_: nb_jf_level", 1, true) ~= nil, "the drop is said:\n" .. text)
end)

test("the amend command line amends as typed, exits 0 only when every check passed, and refuses a missing argument", function()
  local dir = as_factory(built_copy("cli-amend"))
  local log = dir .. "../cli-amend.log"
  local code, text = command_line({"amend", dir, "probe", amend_script("cli-amp", AMP_SCRIPT)}, log)
  assert_equal(code, 0, "a clean amend exits 0:\n" .. text)
  assert_true(text:find("amend: every check passed", 1, true) ~= nil, "it says so:\n" .. text)
  local before = out_state(dir)
  code, text = command_line({"amend", dir, "probe",
    amend_script("cli-raises", 'return function(r, session) error("this script fails on purpose", 0) end\n')}, log)
  assert_equal(code, 1, "an amend whose script raises exits 1:\n" .. text)
  assert_true(text:find("this script fails on purpose", 1, true) ~= nil, "the problem is written:\n" .. text)
  assert_equal(out_state(dir), before, "the factory folder is as it was")
  code, text = command_line({"amend", dir, "probe"}, log)
  assert_equal(code, 2, "a missing script exits 2:\n" .. text)
  assert_true(text:find("usage: ", 1, true) ~= nil, "with the usage line:\n" .. text)
end)

test("verify fails a set whose load prints a line that is not a clean load's", function()
  local verify = tool("verify")
  local skipped = built_copy("skipped")
  local params_path = skipped .. "probe/set.params"
  write_text(params_path, '"v1_amp": loud\n' .. file_text(params_path))
  local ok, problems = verify.set(skipped, "probe")
  assert_true(not ok, "a skipped line fails")
  assert_true(names(problems, "v1_amp"), "the skipped line is named:\n" .. listed(problems))
  local refused = built_copy("refused")
  params_path = refused .. "probe/set.params"
  write_text(params_path, file_text(params_path) .. '"no_such_param": 1\n')
  ok, problems = verify.set(refused, "probe")
  assert_true(not ok, "a refused line fails")
  assert_true(names(problems, "no_such_param"), "the refused line is named:\n" .. listed(problems))
end)

test("verify asks the loader about the real index.data: one it refuses fails verify, its sets and its rules (#1357)", function()
  local verify, factory = tool("verify"), tool("factory")
  local probe = {key = "probe", name = "probe", version = 1}
  local cases = {
    {name = "index-version", index = {version = 2, sets = {probe}}, why = "not a version 1 index"},
    {name = "index-twice", index = {version = 1, sets = {probe, probe}}, why = "set probe is listed twice"},
    {name = "index-entry", index = {version = 1, sets = {probe, {key = "bad key", name = "bad", version = 1}}},
      why = "set 2 is no {key, name, version}"},
  }
  for _, case in ipairs(cases) do
    local dir = built_copy(case.name)
    write_text(dir .. "index.data", h.tabutil_text(case.index))
    local index, why = verify.index(dir)
    assert_true(index == nil, case.name .. ": verify.index refuses it")
    assert_true(tostring(why):find("not read: " .. case.why, 1, true) ~= nil, case.name .. ": the loader's line: " .. tostring(why))
    local ok, problems = verify.set(dir, "probe")
    assert_true(not ok and names(problems, case.why), case.name .. ": verify.set fails:\n" .. listed(problems))
    ok, problems = verify.rules(dir, "probe", {version = 1, sets = {probe}})
    assert_true(not ok and names(problems, case.why), case.name .. ": verify.rules fails:\n" .. listed(problems))
    ok, problems = factory.verify(dir)
    assert_true(not ok and names(problems, case.why), case.name .. ": the verify command fails:\n" .. listed(problems))
  end
end)

test("verify fails a set whose set.params line the load's recall of its first scene moves (#1354)", function()
  -- set.params holds v1_amp 0.4; scene 1 now holds 0.25, so the load ends with 0.25
  local verify = tool("verify")
  local dir = built_copy("moved-line")
  change_data(dir .. "probe/set.scenes.data", function(scenes) scenes[1].data.voices[1].values.amp = 0.25 end)
  local ok, problems = verify.set(dir, "probe")
  assert_true(not ok, "the set fails")
  assert_true(names(problems, "high: the line v1_amp = 0.4 reads back as 0.25 after the load"),
    "the first line that differs named, with both values:\n" .. listed(problems))
end)

test("verify's recall check fails a scene not recalled and voices that are not the scene's", function()
  local recall_problem = tool("verify").recall_problem
  local scene = {populated = true, name = "x", data = {voices = {{active = true}, {active = false}, {active = true}}}}
  local running = {true, false, true, false}
  assert_equal(recall_problem(2, scene, 2, running), nil, "scene 2 recalled, its voices running: no problem")
  local problem = recall_problem(2, scene, 1, running)
  assert_true(problem ~= nil and problem:find("scene 2 is not recalled", 1, true) ~= nil, "another scene: " .. tostring(problem))
  problem = recall_problem(2, scene, 0, running)
  assert_true(problem ~= nil and problem:find("current 0", 1, true) ~= nil, "no scene: " .. tostring(problem))
  problem = recall_problem(2, scene, 2, {true, true, true, false})
  assert_true(problem ~= nil and problem:find("(1 2 3)", 1, true) ~= nil and problem:find("(1 3)", 1, true) ~= nil,
    "a voice too many, both lists named: " .. tostring(problem))
  problem = recall_problem(2, scene, 2, {true, false, false, false})
  assert_true(problem ~= nil and problem:find("are not scene 2's", 1, true) ~= nil, "a voice missing: " .. tostring(problem))
  problem = recall_problem(nil, nil, 0, running)
  assert_true(problem ~= nil and problem:find("no scene to recall", 1, true) ~= nil, "no scene: " .. tostring(problem))
end)

test("rules: nine scenes, a 13-character name, five extra notes, a 17 s file, a peak over 0.891", function()
  local verify = tool("verify")
  local cases = {
    {name = "nine", text = "9 scenes", change = function(dir)
      change_data(dir .. "probe/set.scenes.data", function(scenes)
        for slot = 5, 9 do
          scenes[slot] = h.deep_copy(scenes[1])
          scenes[slot].name = "extra " .. slot
        end
      end)
    end},
    {name = "long", text = "13 characters", change = function(dir)
      change_data(dir .. "probe/set.scenes.data", function(scenes) scenes[2].name = "thirteen char" end)
    end},
    {name = "notes", text = "5 extra notes", change = function(dir)
      change_data(dir .. "probe/set.scenes.data", function(scenes)
        scenes[4].data.steps[2][3] = {notes = {0, 2, 4, 6}}  -- voice 2: 3 extra, with voice 1's 2
      end)
    end},
    {name = "letter-notes", text = "scene 3 has 5 extra notes", change = function(dir)
      change_data(dir .. "probe/set.scenes.data", function(scenes)
        scenes[3].data.variations[1].slots.B.steps[3] = {notes = {0, 1, 2, 3, 4, 5}}  -- letter B, not playing
      end)
    end},
    {name = "long-file", text = "17.0 s", change = function(dir)
      write_wav(dir .. "probe/audio/tone.wav", 17 * 48000, 0.5)
    end},
    {name = "loud", text = "peak 0.950", change = function(dir)
      write_wav(dir .. "probe/audio/tone.wav", 12000, 0.95)
    end},
  }
  for _, case in ipairs(cases) do
    local dir = built_copy(case.name)
    case.change(dir)
    local ok, problems = verify.rules(dir, "probe", verify.index(dir))
    assert_true(not ok, case.name .. ": the rules fail")
    assert_true(names(problems, case.text), case.name .. ": a problem names " .. case.text .. ":\n" .. listed(problems))
  end
end)

test("rules: a scene that can sound only with something plugged in fails, naming the scene (#1360)", function()
  -- the fixture's scene 1 plays voice 1's synth alone (voice 2 stopped)
  local verify, constants, gate_mode, triggered = tool("verify"), nil, nil, nil
  with_session({tier = "standard"}, function(s)
    constants = s.S.constants
    for index, mode in ipairs(s.S.lib.sequencer.SEQ.modes) do if mode == "gate" then gate_mode = index end end
    for index, mode in ipairs(constants.GRAIN_MODE_OPTIONS) do if mode == "triggered" then triggered = index end end
    local values = s.S.lib.scenes.capture_voice(1).values
    for _, key in ipairs({"seq_gate", "seq_gate_floor", "grain_mode"}) do
      assert_true(values[key] ~= nil, "a scene holds a voice's " .. key)
    end
  end)
  local input, reads = constants.SOURCE_INPUT, function(voice) return constants.SOURCE_VOICE_FIRST + voice - 1 end
  local cases = {
    {name = "muted", change = function(v) v[1].values.mute = 1 end},
    {name = "silent-amp", change = function(v) v[1].values.amp = 0 end},
    {name = "empty-slot", change = function(v) v[1].source = constants.SOURCE_SYNTH + 2 end},  -- slot 2: the set fills none
    {name = "input", change = function(v) v[1].source = input end},
    {name = "reads-input", change = function(v)
      v[1].source = input
      v[2].active, v[2].source = true, reads(1)
    end},
    {name = "each-other", change = function(v)
      v[1].source = reads(2)
      v[2].active, v[2].source = true, reads(1)
    end},
    -- the patterns stopped: a gate-mode voice is gated shut but for its
    -- floor, and a triggered voice makes a grain only on a hit
    {name = "gated", change = function(v) v[1].values.seq_gate, v[1].values.seq_gate_floor = gate_mode, 0 end},
    {name = "triggered", change = function(v) v[1].values.grain_mode = triggered end},
    {name = "reads-gated", change = function(v)
      v[1].values.seq_gate, v[1].values.seq_gate_floor = gate_mode, 0
      v[2].active, v[2].source = true, reads(1)
    end},
    {name = "gated-floor", passes = true, change = function(v)
      v[1].values.seq_gate, v[1].values.seq_gate_floor = gate_mode, 0.3
    end},
    {name = "reads-synth", passes = true, change = function(v)
      v[1].source = reads(2)
      v[2].active, v[2].source = true, constants.SOURCE_SYNTH
    end},
    {name = "filled-slot", passes = true, change = function(v) v[1].source = constants.SOURCE_SYNTH + 1 end},
  }
  for _, case in ipairs(cases) do
    local dir = built_copy("sounds-" .. case.name)
    change_data(dir .. "probe/set.scenes.data", function(scenes) case.change(scenes[1].data.voices) end)
    local ok, problems = verify.rules(dir, "probe", verify.index(dir))
    if case.passes then
      assert_true(ok, case.name .. ": the rules pass:\n" .. listed(problems))
    else
      assert_true(not ok and names(problems, 'scene 1 "first" can sound only with something plugged in'),
        case.name .. ": the scene named:\n" .. listed(problems))
      assert_equal(#problems, 1, case.name .. ": that problem alone:\n" .. listed(problems))
    end
  end
end)

test("rules: a first-run set with audio and the scene sequencer off breaks the first run's rule", function()
  local verify = tool("verify")
  local dir = built_copy("first-run")
  local index = verify.index(dir)
  index.first_run = "probe"
  local ok, problems = verify.rules(dir, "probe", index)
  assert_true(not ok, "the rules fail")
  assert_true(names(problems, "first-run set has audio"), "audio named:\n" .. listed(problems))
  assert_true(names(problems, "scene sequencer"), "the sequencer named:\n" .. listed(problems))
end)

-- A toured set's fixture (#1346): four scenes, s1 to s4, built by a
-- recipe with the sequencer off (so the build's own rules pass), then
-- turned on in the set's lines for verify.rules. Voice 1 runs in every
-- scene, its amp gliding (both sides running: never reported) and its
-- type types[n] (default 1 each); voice 2 runs where runs[n] and holds
-- spec.param (default v2_amp) at amps[n] (default: stopped, 0.3); the
-- sequencer's chances spec.chances ({next, previous, random}, default
-- the script's)
local tours = 0
local function toured_set(spec)
  tours = tours + 1
  local key = "tour" .. tours
  local lines = {'return {key = "' .. key .. '", name = "' .. key .. '", version = 1, audio = {},',
    '  build = function(r)', '    r.set("scene_sequence_length", 4)', '    r.voice(1, true)'}
  for index, id in ipairs(spec.chances and {"scene_chance_next", "scene_chance_previous", "scene_chance_random"} or {}) do
    lines[#lines + 1] = string.format('    r.set("%s", %d)', id, spec.chances[index])
  end
  local glide = {0.4, 0.5, 0.45, 0.4}
  for n = 1, 4 do
    local runs, amp, type_index = spec.runs and spec.runs[n], spec.amps and spec.amps[n] or 0.3, spec.types and spec.types[n] or 1
    lines[#lines + 1] = string.format('    r.set("v1_type", %d); r.set("v1_amp", %s); r.voice(2, %s); r.set("%s", %.17g);'
      .. ' r.scene(%d, "s%d")', type_index, glide[n], tostring(runs == true), spec.param or "v2_amp", amp, n, n)
  end
  lines[#lines + 1] = '  end}'
  local recipe = recipe_file(key, table.concat(lines, "\n") .. "\n")
  local out = fresh_folder(key .. "-out")
  local ok, problems = tool("factory").build(recipe, {out = out})
  assert_true(ok, "the fixture set builds with its sequencer off:\n" .. listed(problems))
  return out, key
end

-- A line of the set's set.params given another value
local function set_line(out, key, id, value)
  local path = out .. key .. "/set.params"
  local text, count = file_text(path):gsub('\n"' .. id .. '": [^\n]*\n', '\n"' .. id .. '": ' .. value .. '\n')
  assert_equal(count, 1, "the line " .. id .. " changed")
  write_text(path, text)
end

-- The set's scene sequencer turned on in its set.params
local function tour_on(out, key) set_line(out, key, "scene_sequencer_enabled", 1) end

-- verify.rules' problems that name a step of the tour ("<key>: tour S<a> ..."), and all its problems
local function tour_problems(out, key)
  local verify = tool("verify")
  local _, problems = verify.rules(out, key, verify.index(out))
  local found = {}
  for _, problem in ipairs(problems) do
    if problem:find(": tour S", 1, true) then found[#found + 1] = problem end
  end
  return found, problems
end

test("rules: a toured set's voice that changes type while it runs is a cut", function()
  local out, key = toured_set({types = {1, 2, 2, 1}})
  tour_on(out, key)
  local found = tour_problems(out, key)
  assert_true(names(found, 'S1 "s1" -> S2 "s2"') and names(found, "voice 1 changes type"), "the cut:\n" .. listed(found))
  assert_true(names(found, 'S3 "s3" -> S4 "s4"'), "and the cut back:\n" .. listed(found))
  assert_equal(#found, 2, "two cuts and nothing else:\n" .. listed(found))
end)

test("rules: a toured set's voice that drifts out on its way to stopping", function()
  local out, key = toured_set({runs = {true, false, false, false}, amps = {0.5, 0.2, 0.2, 0.5}})
  tour_on(out, key)
  local found, problems = tour_problems(out, key)
  assert_equal(#found, 1, "one fade:\n" .. listed(found))
  assert_true(names(found, 'S1 "s1" -> S2 "s2" (forward, by next): voice 2 runs only in S1')
    and names(found, "v2_amp") and names(found, "0.5") and names(found, "0.2"), "the drift out:\n" .. listed(found))
  assert_true(not names(problems, "forward tour is clean"), "no closing line on a forward fault:\n" .. listed(problems))
end)

test("rules: a toured set's voice that starts at a step is not checked: it starts at its scene's values", function()
  -- a fade starts a stopped voice only at its landing, with the new
  -- scene's exact values and its own attack (lib/scenes.lua's apply_entries:
  -- start_due, then toggle_voice after its last entry); a param reaches the
  -- engine only while its voice runs, so the parked 0.2 is never heard
  local out, key = toured_set({runs = {false, false, true, false}, amps = {0.2, 0.2, 0.6, 0.6}})
  tour_on(out, key)
  local found = tour_problems(out, key)
  assert_equal(#found, 0, "no fade problem for a voice sweeping in:\n" .. listed(found))
end)

test("rules: a step only the previous chance takes is walked when that chance is above 0", function()
  -- voice 2 runs in s2 alone: forward, s2 -> s3 leaves it at 0.6 (clean);
  -- backward, s2 -> s1 leaves it at 0.2 (it drifts out)
  local out, key = toured_set({runs = {false, true, false, false}, amps = {0.2, 0.6, 0.6, 0.6}, chances = {50, 50, 0}})
  tour_on(out, key)
  local found = tour_problems(out, key)
  assert_equal(#found, 1, "one fade:\n" .. listed(found))
  assert_true(names(found, 'S2 "s2" -> S1 "s1" (backward, by previous): voice 2 runs only in S2'),
    "the backward step:\n" .. listed(found))
  local _, problems = tour_problems(out, key)
  assert_true(names(problems, "every tour problem is on a step only scene_chance_previous allows: with it at 0 the forward tour is clean"),
    "the closing line:\n" .. listed(problems))
  set_line(out, key, "scene_chance_previous", 0)
  found = tour_problems(out, key)
  assert_equal(#found, 0, "with the previous chance at 0 the step is never taken:\n" .. listed(found))
end)

test("rules: the closing line names every chance that takes a faulty step, so its advice clears the tour", function()
  -- the backward fault of the previous chance's test, with random above 0
  -- too: random also takes s2 -> s1, so previous at 0 alone would not clear it
  local out, key = toured_set({runs = {false, true, false, false}, amps = {0.2, 0.6, 0.6, 0.6}, chances = {50, 25, 25}})
  tour_on(out, key)
  local found, problems = tour_problems(out, key)
  assert_equal(#found, 1, "one fade:\n" .. listed(found))
  assert_true(names(found, 'S2 "s2" -> S1 "s1" (backward, by previous)'), "labeled by the first chance:\n" .. listed(found))
  assert_true(names(problems, "every tour problem is on a step only scene_chance_previous or scene_chance_random allows:"
    .. " with them at 0 the forward tour is clean"), "both chances named:\n" .. listed(problems))
  set_line(out, key, "scene_chance_previous", 0)
  found = tour_problems(out, key)
  assert_equal(#found, 1, "previous at 0 alone leaves random taking the step:\n" .. listed(found))
  set_line(out, key, "scene_chance_random", 0)
  found, problems = tour_problems(out, key)
  assert_equal(#found, 0, "with both at 0 the tour is clean:\n" .. listed(found))
  assert_equal(#problems, 0, "the rules pass:\n" .. listed(problems))
end)

test("rules: a step only the random chance takes is walked when that chance is above 0", function()
  -- voice 2 runs in s1 alone, parked at its 0.5 in s2 and s4 (its forward
  -- and backward neighbors) but at 0.2 in s3, which only a random draw reaches
  local out, key = toured_set({runs = {true, false, false, false}, amps = {0.5, 0.5, 0.2, 0.5}, chances = {50, 0, 50}})
  tour_on(out, key)
  local found = tour_problems(out, key)
  assert_equal(#found, 1, "one fade:\n" .. listed(found))
  assert_true(names(found, 'S1 "s1" -> S3 "s3" (a draw, by random): voice 2 runs only in S1'), "the random step:\n" .. listed(found))
  local _, problems = tour_problems(out, key)
  assert_true(names(problems, "every tour problem is on a step only scene_chance_random allows: with it at 0 the forward tour is clean"),
    "the closing line:\n" .. listed(problems))
  assert_true(problems[#problems]:find("forward tour is clean", 1, true) ~= nil, "it ends the problems:\n" .. listed(problems))
  set_line(out, key, "scene_chance_random", 0)
  found = tour_problems(out, key)
  assert_equal(#found, 0, "with the random chance at 0 the step is never taken:\n" .. listed(found))
end)

test("rules: a tour problem's value read back through the notes' amend call brings the set back", function()
  local value = 7.3890560989306495  -- as an encoder leaves a value: no short decimal
  local out, key = toured_set({runs = {true, false, false, false}, param = "v2_attack", amps = {value, 3, 3, value}})
  tour_on(out, key)
  local found = tour_problems(out, key)
  assert_equal(#found, 1, "one fade:\n" .. listed(found))
  -- the line holds the value as the script holds it (a control stores its
  -- spec's map of the unmapped value, a few ulps from the one given), all
  -- its digits: no %.6g rounding
  local text = found[1]:match("v2_attack fades from (%S+) to ")
  assert_true(math.abs(tonumber(text) - value) < 1e-12 * value, "the line's value: " .. tostring(text))
  assert_true(tonumber(text) ~= tonumber(string.format("%.6g", value)), "not rounded to six digits: " .. tostring(text))
  local script = recipe_file("amend-" .. key, 'return function(r, session) recall_scene(2, 0); r.set("v2_attack", '
    .. text .. '); r.scene(2, "s2") end\n')
  local ok, problems = tool("factory").amend(out, key, script)
  assert_true(ok, "the amend passes the rules:\n" .. listed(problems))
  found = tour_problems(out, key)
  assert_equal(#found, 0, "the tour is clean after it:\n" .. listed(found))
end)

test("rules: a toured set whose resting voices hold the values they leave and return with passes", function()
  local out, key = toured_set({runs = {true, false, true, false}, amps = {0.5, 0.5, 0.5, 0.5}})
  tour_on(out, key)
  local found, problems = tour_problems(out, key)
  assert_equal(#found, 0, "no tour problem (voice 1's glide is not one):\n" .. listed(found))
  assert_equal(#problems, 0, "the rules pass:\n" .. listed(problems))
end)

test("rules: the tour's wrap from the last scene to the first alone carries a fault", function()
  local out, key = toured_set({runs = {false, false, false, true}, amps = {0.2, 0.6, 0.6, 0.6}})
  tour_on(out, key)
  local found = tour_problems(out, key)
  assert_equal(#found, 1, "one fade:\n" .. listed(found))
  assert_true(names(found, 'S4 "s4" -> S1 "s1"') and names(found, "voice 2 runs only in S4"), "the wrap:\n" .. listed(found))
end)

test("rules: a set whose sequencer line is written 1.0 is toured, as the loader turns it on (#1362)", function()
  local out, key = toured_set({types = {1, 2, 2, 1}})
  set_line(out, key, "scene_sequencer_enabled", "1.0")
  local found = tour_problems(out, key)
  assert_equal(#found, 2, "the two cuts:\n" .. listed(found))
end)

test("rules: a set.params line of a whole-number param holding a fraction, which the loader rounds, fails (#1906)", function()
  local verify = tool("verify")
  local dir = built_copy("fraction-line")
  set_line(dir, "probe", "scene_sequence_length", "4.5")
  local ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not ok and names(problems, "the line scene_sequence_length = 4.5 is not a whole number"),
    "the line named:\n" .. listed(problems))
  set_line(dir, "probe", "scene_sequence_length", "4")
  ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not names(problems, "scene_sequence_length"), "a whole number passes:\n" .. listed(problems))
end)

test("rules: a set.params line of an option or binary param holding a fraction, which the loader changes, fails (#2083)", function()
  local verify = tool("verify")
  local dir = built_copy("fraction-discrete")
  with_session({tier = "standard"}, function()
    assert_equal(params:lookup_param("filter_type").t, params.tOPTION, "filter_type is an option")
    assert_equal(params:lookup_param("delay_bypass").t, params.tBINARY, "delay_bypass is a binary")
  end)
  set_line(dir, "probe", "filter_type", "1.5")
  set_line(dir, "probe", "delay_bypass", "0.5")
  local ok, problems = verify.rules(dir, "probe", verify.index(dir))
  local function count(text)
    local found = 0
    for _, problem in ipairs(problems) do
      if problem:find(text, 1, true) then found = found + 1 end
    end
    return found
  end
  assert_true(not ok, "the rules fail:\n" .. listed(problems))
  assert_equal(count("the line filter_type = 1.5 is not a whole number"), 1, "the option's line named once:\n" .. listed(problems))
  assert_equal(count("the line delay_bypass = 0.5 is not 0 or 1"), 1, "the binary's line named once:\n" .. listed(problems))
  set_line(dir, "probe", "filter_type", "2")
  set_line(dir, "probe", "delay_bypass", "1")
  ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not names(problems, "filter_type") and not names(problems, "delay_bypass"),
    "whole values in range pass:\n" .. listed(problems))
end)

test("rules: a scene entry of an option or binary param holding a fraction fails as its set.params line would (#2091)", function()
  local verify = tool("verify")
  local dir = built_copy("fraction-scene")
  with_session({tier = "standard"}, function()
    assert_equal(params:lookup_param("filter_type").t, params.tOPTION, "filter_type is an option")
    assert_equal(params:lookup_param("v1_mute").t, params.tBINARY, "v1_mute is a binary")
  end)
  change_data(dir .. "probe/set.scenes.data", function(scenes)
    scenes[1].data.filter_type = 1.5
    scenes[1].data.voices[1].values.mute = 0.5
  end)
  local ok, problems = verify.rules(dir, "probe", verify.index(dir))
  local function count(text)
    local found = 0
    for _, problem in ipairs(problems) do
      if problem:find(text, 1, true) then found = found + 1 end
    end
    return found
  end
  assert_true(not ok, "the rules fail:\n" .. listed(problems))
  assert_equal(count("probe: scene 1's filter_type = 1.5 is not a whole number (an option param"), 1,
    "the set, the scene, the key and the option's rule named once:\n" .. listed(problems))
  assert_equal(count("probe: scene 1's v1_mute = 0.5 is not 0 or 1 (a binary param"), 1,
    "the set, the scene, the key and the binary's rule named once:\n" .. listed(problems))
  -- a whole number written 2.0 is taken, as the loader takes it
  change_data(dir .. "probe/set.scenes.data", function(scenes)
    scenes[1].data.filter_type = 2.0
    scenes[1].data.voices[1].values.mute = 1.0
  end)
  ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not names(problems, "filter_type") and not names(problems, "v1_mute"),
    "whole values in range pass:\n" .. listed(problems))
end)

test("rules: the standard tier's exemption lifts only its range: a freeze mode's fraction fails, line and scene (#2125)", function()
  local verify = tool("verify")
  with_session({tier = "standard"}, function()
    assert_equal(params:lookup_param("v1_freeze_mode").t, params.tOPTION, "v1_freeze_mode is an option")
  end)
  local dir = built_copy("exempt-fraction")
  set_line(dir, "probe", "v1_freeze_mode", "1.5")
  change_data(dir .. "probe/set.scenes.data", function(scenes) scenes[2].data.voices[1].values.freeze_mode = 1.5 end)
  local ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not ok, "the rules fail:\n" .. listed(problems))
  assert_equal(count(problems, "the line v1_freeze_mode = 1.5 is not a whole number (an option param"), 1,
    "the line named once:\n" .. listed(problems))
  assert_equal(count(problems, "probe: scene 2's v1_freeze_mode = 1.5 is not a whole number (an option param"), 1,
    "the scene's entry named once:\n" .. listed(problems))
  -- a line holding no number is named so, as any other line's
  set_line(dir, "probe", "v1_freeze_mode", "spectral")
  ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_equal(count(problems, "the line v1_freeze_mode = spectral holds no number"), 1, "no number named:\n" .. listed(problems))
  -- spectral (2), past the standard tier's one option, still passes, line and scene
  set_line(dir, "probe", "v1_freeze_mode", "2")
  change_data(dir .. "probe/set.scenes.data", function(scenes) scenes[2].data.voices[1].values.freeze_mode = 2 end)
  ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not names(problems, "freeze_mode"), "spectral passes:\n" .. listed(problems))
end)

test("rules: an exempt param's value past the high tier's range fails, line and scene, naming that range (#2131)", function()
  local verify = tool("verify")
  local options
  with_session({tier = "high"}, function() options = params:lookup_param("v1_freeze_mode").count end)
  local past = options + 1
  local dir = built_copy("exempt-past-high")
  set_line(dir, "probe", "v1_freeze_mode", tostring(past))
  change_data(dir .. "probe/set.scenes.data", function(scenes) scenes[2].data.voices[1].values.freeze_mode = past end)
  local ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not ok, "the rules fail:\n" .. listed(problems))
  local range = "is outside the high tier's range (1 to " .. options .. ")"
  assert_equal(count(problems, "the line v1_freeze_mode = " .. past .. " " .. range), 1, "the line named once:\n" .. listed(problems))
  assert_equal(count(problems, "probe: scene 2's v1_freeze_mode = " .. past .. " " .. range), 1,
    "the scene's entry named once:\n" .. listed(problems))
  -- the high tier's last option, past the standard tier's range, passes
  set_line(dir, "probe", "v1_freeze_mode", tostring(options))
  change_data(dir .. "probe/set.scenes.data", function(scenes) scenes[2].data.voices[1].values.freeze_mode = options end)
  ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not names(problems, "freeze_mode"), "the high tier's last option passes:\n" .. listed(problems))
end)

test("rules: a scene's number entry holding a fraction, and a whole-step control off its step, line or entry, fail (#2136)", function()
  local verify = tool("verify")
  local step
  with_session({tier = "standard"}, function()
    assert_equal(params:lookup_param("tempo").t, params.tNUMBER, "tempo is a number param")
    local density = params:lookup_param("v1_grain_density")
    assert_equal(density.t, params.tCONTROL, "v1_grain_density is a control")
    step = density.controlspec.step
  end)
  assert_true(step >= 1 and step % 1 == 0, "v1_grain_density steps by a whole number: " .. tostring(step))
  local off, on = 10 * step + step / 2, 10 * step
  local dir = built_copy("whole-scene")
  set_line(dir, "probe", "v1_grain_density", verify.exact_text(off))
  change_data(dir .. "probe/set.scenes.data", function(scenes)
    scenes[2].data.tempo = 120.5
    scenes[2].data.voices[1].values.grain_density = off
  end)
  local ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not ok, "the rules fail:\n" .. listed(problems))
  assert_equal(count(problems, "probe: scene 2's tempo = 120.5 is not a whole number (a number param"), 1,
    "the scene's tempo named once:\n" .. listed(problems))
  local stepped = " is not a multiple of its step, " .. step .. " (a control"
  assert_equal(count(problems, "probe: scene 2's v1_grain_density = " .. verify.exact_text(off) .. stepped), 1,
    "the scene's density named once:\n" .. listed(problems))
  assert_equal(count(problems, "the line v1_grain_density = " .. verify.exact_text(off) .. stepped), 1,
    "the density's line named once:\n" .. listed(problems))
  -- whole values, on the step, pass
  set_line(dir, "probe", "v1_grain_density", verify.exact_text(on))
  change_data(dir .. "probe/set.scenes.data", function(scenes)
    scenes[2].data.tempo = 120
    scenes[2].data.voices[1].values.grain_density = on
  end)
  ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not names(problems, "tempo") and not names(problems, "v1_grain_density"), "whole values pass:\n" .. listed(problems))
end)

test("the bits rule reads the WAV reader's own depth and refusal code, never its words (#2135)", function()
  local verify, wav = tool("verify"), tool("wav")
  assert_true(type(wav.BITS) == "number" and verify.RULES.bits == wav.BITS, "the rules' depth is the reader's: "
    .. tostring(verify.RULES.bits) .. ", " .. tostring(wav.BITS))
  local path = fresh_folder("bits") .. "deep.wav"
  write_wav(path, 4800, 0.5)
  local bytes = file_text(path)
  -- the fmt chunk's bits per sample (bytes 35 and 36) made two bytes wider
  write_text(path, bytes:sub(1, 34) .. little_endian(wav.BITS + 8, 2) .. bytes:sub(37))
  local info, reason, refused = wav.info(path)
  assert_true(info == nil and type(reason) == "string", "the reader refuses it: " .. tostring(reason))
  assert_true(refused ~= nil and refused == wav.REFUSED_BITS, "with its depth's code: " .. tostring(refused))
  local _, _, other = wav.info(path .. ".missing")
  assert_true(other ~= wav.REFUSED_BITS, "a missing file is not the depth's refusal")
end)

test("every problem verify.rules can report names its rule, a RULES key or a RULE_NAMES name (#2135)", function()
  -- read from the rules' own source: each call of problem, tour_problem or
  -- step_problem after the rules' heading opens with its rule's name, so a
  -- rule added without one fails here, whether or not a case reaches it
  local verify = tool("verify")
  local known = {[verify.TOOL_ERROR] = true}
  for key in pairs(verify.RULES) do known[key] = true end
  for _, name in ipairs(verify.RULE_NAMES) do
    assert_true(name ~= verify.TOOL_ERROR, "the tool's own errors are no rule")
    known[name] = true
  end
  local source = file_text(TOOL .. "verify.lua")
  local from = assert(source:find("\n%-%- verify%.rules\n"), "the rules' heading")
  local section = source:sub(from)
  local calls, unnamed = 0, {}
  for start, name, rest in section:gmatch("()([%w_]*problem)%(([^\n]*)") do
    if section:sub(start - #"function ", start - 1) ~= "function " then
      calls = calls + 1
      -- the call's shape: its rule's name in quotes, then a comma and its
      -- text (a lone name, which would raise when it runs, fails here), or
      -- verify.TOOL_ERROR then its text
      local rule = rest:match('^"([%w_]+)", ')
      local tool_error = rest:match("^verify%.TOOL_ERROR, ") ~= nil
      -- a wrapper (tour_problem, step_problem) passes its own rule on, and
      -- the calls of the wrapper are read like the others
      local passed_on = rest:match("^rule, ") ~= nil
      if not (passed_on or tool_error or (rule and known[rule])) then unnamed[#unnamed + 1] = name .. "(" .. rest end
    end
  end
  assert_true(calls >= 30, "the rules' calls found: " .. calls)
  assert_equal(#unnamed, 0, "calls naming no rule verify lists:\n" .. table.concat(unnamed, "\n"))
  -- and each problem comes back with its rule's name beside it
  local dir = built_copy("rule-names")
  set_line(dir, "probe", "v1_amp", "loud")
  local ok, problems, rules = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not ok and type(rules) == "table" and #rules == #problems, "a rule a problem:\n" .. listed(problems))
  assert_equal(rules[1], "line_number", "the no-number line's rule: " .. tostring(rules[1]))
end)

test("verify's read-back on the standard tier lifts only an exempt line's range: within it the line is read back (#2125)", function()
  -- v1_amp exempt for the test: scene 1 holds 0.25 where set.params holds
  -- 0.4, inside the standard range, so the standard tier reads it back too
  local verify = tool("verify")
  local dir = built_copy("exempt-readback")
  change_data(dir .. "probe/set.scenes.data", function(scenes) scenes[1].data.voices[1].values.amp = 0.25 end)
  local exempt = verify.RULES.standard_exempt
  exempt[#exempt + 1] = "^v1_amp$"
  local ran, ok, problems = pcall(verify.set, dir, "probe")
  exempt[#exempt] = nil
  assert_true(ran, "verify.set ran: " .. tostring(ok))
  assert_true(not ok and names(problems, "standard: the line v1_amp = 0.4 reads back as 0.25 after the load"),
    "the standard tier reads the exempt line back:\n" .. listed(problems))
  assert_true(names(problems, "high: the line v1_amp = 0.4 reads back as 0.25 after the load"),
    "and the high tier:\n" .. listed(problems))
  -- spectral (2) on line and scene 1: the standard tier clamps it to its
  -- one option, which the read-back allows; the high tier holds it
  local spectral = built_copy("exempt-readback-spectral")
  set_line(spectral, "probe", "v1_freeze_mode", "2")
  change_data(spectral .. "probe/set.scenes.data", function(scenes) scenes[1].data.voices[1].values.freeze_mode = 2 end)
  ok, problems = verify.set(spectral, "probe")
  assert_true(not names(problems, "freeze_mode"), "the clamped line is not blamed:\n" .. listed(problems))
end)

test("verify reads back only the lines the load applied, and names a line with no number as such (#1905)", function()
  local verify = tool("verify")
  -- the set's audio file gone: the load skips its slot line, which the read-back must not blame
  local missing = built_copy("missing-audio")
  assert_true(os.remove(missing .. "probe/audio/tone.wav"), "the set's audio removed")
  local ok, problems = verify.set(missing, "probe")
  assert_true(not ok and names(problems, "tone.wav is missing from the set"), "the missing file named:\n" .. listed(problems))
  assert_true(not names(problems, "reads back as"), "no read-back line:\n" .. listed(problems))
  -- a line holding no number: skipped by the load, named so by the rules
  local wordy = built_copy("no-number")
  set_line(wordy, "probe", "v1_amp", "loud")
  ok, problems = verify.set(wordy, "probe")
  assert_true(not ok and names(problems, "the line for v1_amp is skipped (holds no number)"), "the skip named:\n" .. listed(problems))
  assert_true(not names(problems, "reads back as"), "no read-back line:\n" .. listed(problems))
  ok, problems = verify.rules(wordy, "probe", verify.index(wordy))
  assert_true(not ok and names(problems, "the line v1_amp = loud holds no number"), "the rules name it:\n" .. listed(problems))
  assert_true(not names(problems, "v1_amp = loud is outside"), "not as out of range:\n" .. listed(problems))
end)

test("rules report the errors their session claims, the tour's load and settles among them (#1362)", function()
  local out, key = toured_set({runs = {true, false, true, false}, amps = {0.5, 0.5, 0.5, 0.5}})
  tour_on(out, key)
  local verify, session = tool("verify"), tool("session")
  local index = verify.index(out)
  local real_open = session.open
  session.open = function(opts)  -- each session gets a clock that raises at its first wake
    local s = real_open(opts)
    clock.run(function() clock.sleep(0.01); error("a clock raised on purpose", 0) end)
    return s
  end
  local ran, ok, problems = pcall(verify.rules, out, key, index)
  session.open = real_open
  assert_true(ran, "verify.rules returns: " .. tostring(ok))
  assert_true(not ok and names(problems, "a clock raised on purpose"), "the error is a problem:\n" .. listed(problems))
end)

test("rules: a set whose scene sequencer is off is not checked for its tour", function()
  local out, key = toured_set({types = {1, 2, 2, 1}, runs = {true, false, false, false}, amps = {0.5, 0.2, 0.2, 0.5}})
  local found, problems = tour_problems(out, key)
  assert_equal(#found, 0, "no tour problem:\n" .. listed(found))
  assert_equal(#problems, 0, "the rules pass:\n" .. listed(problems))
end)

test("r.step clears a step's notes with an empty list", function()
  with_session({tier = "high"}, function(s)
    local r, seq = tool("recipe").helpers(s), s.S.lib.sequencer
    r.step(1, 3, 15, {notes = {0, 2, 4}, prob = 50})
    r.step(1, 3, 0, {notes = {}})
    assert_equal(seq.step_attr(1, 3, "notes"), nil, "the step holds no notes")
    assert_equal(seq.step_attr(1, 3, "prob"), 50, "its other attributes stay")
    assert_equal(s.S.patterns[1][3], 0, "its level is 0")
  end)
end)

test("r.step's clearing call leaves a step with no attributes", function()
  with_session({tier = "high"}, function(s)
    local r = tool("recipe").helpers(s)
    local seq = s.S.lib.sequencer
    r.step(1, 3, 15, {notes = {0, 2, 4}, prob = 50, ratchet = 2, cond = "1:2", slice = 2})
    assert_equal(seq.step_attr(1, 3, "cond"), "1:2", "the step holds a condition")
    assert_equal(seq.step_attr(1, 3, "slice"), 2, "the step holds a slice")
    r.step(1, 3, 0, {clear = true})
    assert_equal(s.S.patterns[1][3], 0, "level 0")
    assert_equal(seq.step_attr(1, 3, "cond"), nil, "no condition left")
    assert_equal(seq.step_attr(1, 3, "slice"), nil, "no slice left")
    assert_equal(s.S.pattern_steps[1][3], nil, "no attribute left")
    r.step(1, 4, 15, {notes = {0, 4}, prob = 25})
    r.step(1, 4, 10, {clear = true, prob = 75})
    assert_equal(seq.step_attr(1, 4, "notes"), nil, "the clear came first: no notes")
    assert_equal(seq.step_attr(1, 4, "prob"), 75, "then the attributes given")
    local ok, message = pcall(r.step, 1, 5, 0, {clear = "yes"})
    assert_true(not ok and tostring(message):find("r.step(", 1, true) ~= nil, "clear is true, false or absent: " .. tostring(message))
  end)
end)

test("r.step with clear = false clears nothing", function()
  with_session({tier = "high"}, function(s)
    local r, seq = tool("recipe").helpers(s), s.S.lib.sequencer
    r.step(1, 6, 15, {notes = {0, 4}, cond = "1:2"})
    r.step(1, 6, 12, {clear = false, prob = 50})
    assert_equal(s.S.patterns[1][6], 12, "the level given")
    assert_equal(#seq.step_attr(1, 6, "notes"), 2, "its notes stay")
    assert_equal(seq.step_attr(1, 6, "cond"), "1:2", "its condition stays")
    assert_equal(seq.step_attr(1, 6, "prob"), 50, "the attribute given is set")
  end)
end)

test("a later scene of a built set holds no notes on a step an earlier scene gave a chord, once the recipe clears it", function()
  local recipe = recipe_file("cleared", 'return {key = "cleared", name = "cleared", version = 1, audio = {},\n'
    .. '  build = function(r)\n'
    .. '    r.voice(1, true); r.voice(2, false)\n'
    .. '    r.step(1, 3, 15, {notes = {0, 2, 4}})\n'
    .. '    r.scene(1, "chord")\n'
    .. '    r.step(1, 3, 0, {clear = true})\n'
    .. '    for n = 2, 4 do r.scene(n, "after " .. n) end\n'
    .. '  end}\n')
  local out = fresh_folder("cleared-out")
  local ok, problems = tool("factory").build(recipe, {out = out})
  assert_true(ok, "the set builds:\n" .. listed(problems))
  with_session({tier = "high"}, function(s)
    local dir = s.context.script_dir .. "factory/"
    os.execute("mkdir -p " .. shell_quote(dir .. "cleared") .. " && cp -R " .. shell_quote(out .. "cleared/.") .. " "
      .. shell_quote(dir .. "cleared/") .. " && cp " .. shell_quote(out .. "index.data") .. " " .. shell_quote(dir))
    assert_true(s.S.lib.factory.load("cleared"), "the load starts")
    s:settle()
    local seq = s.S.lib.sequencer
    assert_equal(#seq.step_attr(1, 3, "notes"), 3, "scene 1, recalled by the load, holds its chord")
    for n = 2, 4 do
      recall_scene(n, 0)
      s:settle()
      assert_equal(seq.step_attr(1, 3, "notes"), nil, "scene " .. n .. " holds no notes on step 3")
      assert_equal(s.S.pattern_steps[1][3], nil, "scene " .. n .. ": step 3 holds no attribute")
    end
  end)
end)

local A_LEVELS = {15, 0, 0, 0, 8, 0, 0, 0, 15, 0, 0, 0, 8, 0, 0, 0}  -- the fixture's letter A, voice 1
local B_LEVELS = {0, 0, 15, 0, 0, 0, 15, 0, 0, 0, 15, 0, 0, 0, 15, 0}  -- its letter B

local function levels_of(voice)
  local S, list = h.local_value("S"), {}
  for step = 1, S.constants.PATTERN_LENGTH do list[step] = S.patterns[voice][step] end
  return table.concat(list, " ")
end

test("r.letter switches the pattern the recipe's steps go to", function()
  with_session({tier = "high"}, function(s)
    local r = tool("recipe").helpers(s)
    local letters = s.S.lib.pattern_letters
    r.pattern(1, A_LEVELS)
    r.letter(1, "B")
    assert_equal(letters.current(1), "B", "voice 1 plays B")
    r.pattern(1, B_LEVELS)
    r.step(1, 3, 15, {notes = {0, 4}})
    r.letter(1, "A")
    assert_equal(letters.current(1), "A", "voice 1 plays A again")
    assert_equal(levels_of(1), table.concat(A_LEVELS, " "), "A's steps are A's")
    assert_equal(s.S.lib.sequencer.step_attr(1, 3, "notes"), nil, "A's step 3 has no chord")
    r.letter(1, "B")
    assert_equal(levels_of(1), table.concat(B_LEVELS, " "), "B's steps are B's")
    assert_equal(#s.S.lib.sequencer.step_attr(1, 3, "notes"), 2, "B's step 3 holds its chord")
  end)
end)

test("r.letter refuses a voice or a letter the script does not have", function()
  with_session({tier = "high"}, function(s)
    local r = tool("recipe").helpers(s)
    for _, args in ipairs({{0, "B"}, {s.S.constants.NUM_VOICES + 1, "B"}, {1, "E"}, {1, "b"}, {1, nil}}) do
      local ok, message = pcall(r.letter, args[1], args[2])
      assert_true(not ok, "refused: " .. tostring(args[1]) .. " " .. tostring(args[2]))
      assert_true(tostring(message):find("r.letter(", 1, true) ~= nil, "naming r.letter: " .. tostring(message))
    end
    assert_equal(s.S.lib.pattern_letters.current(1), "A", "nothing switched")
  end)
end)

test("a built set keeps letter B's own steps", function()
  local out = built()
  with_session({tier = "high"}, function(s)
    local dir = s.context.script_dir .. "factory/"
    os.execute("mkdir -p " .. shell_quote(dir .. "probe") .. " && cp -R " .. shell_quote(out .. "probe/.") .. " "
      .. shell_quote(dir .. "probe/") .. " && cp " .. shell_quote(out .. "index.data") .. " " .. shell_quote(dir))
    assert_true(s.S.lib.factory.load("probe"), "the load starts")
    s:settle()
    recall_scene(3, 0)
    s:settle()
    local letters = s.S.lib.pattern_letters
    assert_equal(letters.current(1), "A", "scene 3 plays A")
    assert_equal(levels_of(1), table.concat(A_LEVELS, " "), "A's steps are A's")
    letters.switch_now(1, "B")
    assert_equal(levels_of(1), table.concat(B_LEVELS, " "), "B's steps are B's")
    assert_equal(#s.S.lib.sequencer.step_attr(1, 3, "notes"), 2, "B's step 3 holds its chord")
  end)
end)

test("r.set refuses a value just past a control's range and takes the value at its edge", function()
  with_session({tier = "high"}, function(s)
    local r = tool("recipe").helpers(s)
    local spec = params:lookup_param("filter_freq").controlspec
    local top, bottom = math.max(spec.minval, spec.maxval), math.min(spec.minval, spec.maxval)
    r.set("filter_freq", top)
    assert_equal(params:get("filter_freq"), top, "the top of the range is taken")
    r.set("filter_freq", bottom)
    local ok, message = pcall(r.set, "filter_freq", top + 100)
    assert_true(not ok, "100 Hz past the top raises")
    assert_true(tostring(message):find("r.set", 1, true) ~= nil, "naming r.set: " .. tostring(message))
    ok = pcall(r.set, "filter_freq", bottom - 1)
    assert_true(not ok, "1 Hz under the bottom raises")
  end)
end)

test("r.set refuses a value past a control's range by less than its step, and takes an in-range value it rounds (#1904)", function()
  with_session({tier = "high"}, function(s)
    local r = tool("recipe").helpers(s)
    local amp = params:lookup_param("v1_amp").controlspec
    local top, bottom = math.max(amp.minval, amp.maxval), math.min(amp.minval, amp.maxval)
    for _, value in ipairs({top + amp.step / 2, bottom - amp.step / 2}) do
      local ok, message = pcall(r.set, "v1_amp", value)
      assert_true(not ok and tostring(message):find("r.set", 1, true) ~= nil,
        "v1_amp " .. value .. ", half a step outside, raises naming r.set: " .. tostring(message))
    end
    local density = params:lookup_param("v1_grain_density").controlspec
    for _, value in ipairs({density.minval - density.step, density.maxval + density.step}) do
      assert_true(not pcall(r.set, "v1_grain_density", value), "v1_grain_density " .. value .. ", a whole step outside, raises")
    end
    r.set("v1_amp", 0.123456)  -- inside the range: the control rounds it to its step
    assert_near(params:get("v1_amp"), 0.12, 1e-9, "an in-range value is taken, rounded to the step")
  end)
end)

-- verify loaded afresh while recipe.range_of (the module table recipe and
-- verify share through package.loaded) is stub, given to body; the reader
-- and the shared verify put back after, whatever body does
local function with_range_of(stub, body)
  local recipe = tool("recipe")
  local key = "factory_tool.verify"
  local real, shared = recipe.range_of, package.loaded[key] or tool("verify")
  recipe.range_of = stub
  package.loaded[key] = nil
  local ok, failure = pcall(function() body(dofile(TOOL .. "verify.lua")) end)
  recipe.range_of = real
  package.loaded[key] = shared
  if not ok then error(failure, 0) end
end

test("r.set and the rules read a param's range through one function, and refuse the same value (#1904)", function()
  local recipe, verify = tool("recipe"), tool("verify")
  assert_equal(type(recipe.range_of), "function", "recipe exports its range reader")
  -- verify reads recipe.range_of itself, not a copy (#2082): with the reader
  -- narrowing v1_amp's range to its lower quarter, the rules refuse a line
  -- in the real range's middle that the real reader passes
  local low, high
  with_session({tier = "standard"}, function()
    low, high = recipe.range_of(params:lookup_param("v1_amp"))
  end)
  local middle, narrow_top = (low + high) / 2, low + (high - low) / 4
  local dir = built_copy("narrowed-range")
  set_line(dir, "probe", "v1_amp", tostring(middle))
  local real_reader = recipe.range_of
  local ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not names(problems, "v1_amp"), "the real reader passes v1_amp = " .. middle .. ":\n" .. listed(problems))
  with_range_of(function(param)
    if param.id == "v1_amp" then return low, narrow_top end
    return real_reader(param)
  end, function(narrowed)
    ok, problems = narrowed.rules(dir, "probe", narrowed.index(dir))
  end)
  assert_true(not ok and names(problems, "the line v1_amp = " .. tostring(middle) .. " is outside the standard tier's range ("
    .. low .. " to " .. narrow_top .. ")"), "the rules read the narrowed range:\n" .. listed(problems))
  assert_equal(recipe.range_of, real_reader, "the real reader is put back")
  local outside
  with_session({tier = "high"}, function(s)
    local amp = params:lookup_param("v1_amp").controlspec
    outside = math.max(amp.minval, amp.maxval) + amp.step / 2
    assert_true(not pcall(recipe.helpers(s).set, "v1_amp", outside), "r.set refuses v1_amp " .. outside)
  end)
  local dir = built_copy("shared-range")
  set_line(dir, "probe", "v1_amp", tostring(outside))
  local ok, problems = verify.rules(dir, "probe", verify.index(dir))
  assert_true(not ok and names(problems, "the line v1_amp = " .. tostring(outside) .. " is outside"),
    "the rules refuse the same value:\n" .. listed(problems))
end)

test("r.set refuses a fraction for a whole-number param and takes a whole number in its range (#1906)", function()
  with_session({tier = "high"}, function(s)
    local r = tool("recipe").helpers(s)
    assert_equal(params:lookup_param("scene_sequence_length").t, params.tNUMBER, "a number param")
    r.set("scene_sequence_length", 4)
    assert_equal(params:get("scene_sequence_length"), 4, "a whole number is taken")
    for _, value in ipairs({4.5, 15.5}) do
      local ok, message = pcall(r.set, "scene_sequence_length", value)
      assert_true(not ok and tostring(message):find("r.set", 1, true) ~= nil,
        value .. " raises naming r.set: " .. tostring(message))
    end
    assert_equal(params:get("scene_sequence_length"), 4, "the param keeps its whole number")
  end)
end)

test("a helper given a value the script does not take raises, naming itself", function()
  with_session({tier = "high"}, function(s)
    local r = tool("recipe").helpers(s)
    local ok, message = pcall(r.lane_length, 1, "chance", 99)
    assert_true(not ok, "lane_length refuses 99")
    assert_true(tostring(message):find("lane_length", 1, true) ~= nil, "the message names lane_length: " .. tostring(message))
    ok, message = pcall(r.scene, 1, "thirteen char")
    assert_true(not ok and tostring(message):find("scene", 1, true) ~= nil, "a 13-character name: " .. tostring(message))
    ok, message = pcall(r.set, "v1_amp", 7)
    assert_true(not ok and tostring(message):find("set", 1, true) ~= nil, "an amp out of range: " .. tostring(message))
    ok, message = pcall(r.set, "no_such_param", 1)
    assert_true(not ok and tostring(message):find("no_such_param", 1, true) ~= nil, "no param: " .. tostring(message))
    ok, message = pcall(r.file, 1, "missing.wav", {})
    assert_true(not ok and tostring(message):find("file", 1, true) ~= nil, "no such audio: " .. tostring(message))
  end)
end)

end
