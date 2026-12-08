-- test/unit/factory_sets_test.lua
-- The shipped factory sets (4.0, Task 8, design section 7): every set the
-- repository's factory/ holds, copied first to a folder of the suite's own
-- (3.8's ruling 53), loads clean on both tiers and keeps the rules
-- (tools/factory/lib/verify.lua); all their audio together is under the
-- rules' 8 MB; the index's first-run set has no audio and turns the scene
-- sequencer on. 4.0 ships four sets (#1769): factory/ must be there, its
-- index must list exactly tide, cuts, mirror and chime, in that order, and
-- name tide for the first run (#1912), so a release that loses the folder,
-- a set or the first run fails here; the last test
-- proves the rule checker itself, on the tool's fixture set broken once a
-- rule, each case breaking its own rule only. It takes the rules with a
-- value from verify.RULES and those without one from verify.RULE_NAMES: a
-- case must break each, so a rule left untested fails it, and every problem
-- a case raises must carry one of the case's rules (verify.rules' third
-- result, #2135), so each breaks its own alone. Lines are written with
-- io.write, never print (#1321).
-- Run alone: lua test/run.lua factory_sets

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local data_root, shell_quote, write_text, file_text = h.data_root, h.shell_quote, h.write_text, h.file_text

local TOOL = h.repo_root .. "/tools/factory/lib/"
local FACTORY = h.repo_root .. "/factory/"
local FIXTURE = h.repo_root .. "/test/fixtures/factory_tool/"
local KEY = "probe"  -- the fixture recipe's set
-- What 4.0 ships (design sections 1 and 3, #1769): the index's sets in
-- order, each at version 1, and the first-run set
local SHIPPED = {keys = {"tide", "cuts", "mirror", "chime"}, version = 1, first_run = "tide"}

-- A module of the tool, loaded once
local loaded = {}
local function tool(name)
  loaded[name] = loaded[name] or dofile(TOOL .. name .. ".lua")
  return loaded[name]
end

-- A shell command's result read the portable way (Lua 5.3 gives true,
-- CI's LuaJIT a number, 0 for success)
local function succeeded(status, _, code) return status == true or status == 0 or code == 0 end

local folders = 0
local function fresh_folder(name)
  folders = folders + 1
  local dir = data_root .. "factory-sets-" .. name .. "-" .. folders .. "/"
  assert_true(succeeded(os.execute("mkdir -p " .. shell_quote(dir))), "made " .. dir)
  return dir
end

local function copy_folder(source, target, what)
  assert_true(succeeded(os.execute("cp -R " .. shell_quote(source .. ".") .. " " .. shell_quote(target))),
    what .. " is copied")
end

local function listed(problems) return table.concat(problems or {}, "\n") end

-- Whether a problem holds one of the texts (plain)
local function holds_one(problem, texts)
  for _, text in ipairs(texts) do
    if problem:find(text, 1, true) then return true end
  end
  return false
end

-- Whether any of the problems holds text (plain)
local function names(problems, text)
  for _, problem in ipairs(problems or {}) do
    if tostring(problem):find(text, 1, true) then return true end
  end
  return false
end

-- The repository's factory/ copied into a folder of the suite's own
-- (ruling 53: a check never reads a set in place), and its index; a
-- missing factory/ fails the test that asks (#1912). Made once
local shipped_copy
local function shipped()
  if shipped_copy then return shipped_copy.dir, shipped_copy.index end
  local probe = io.popen("test -d " .. shell_quote(FACTORY) .. " && echo present")
  local present = probe:read("*a"):find("present", 1, true) ~= nil
  probe:close()
  assert_true(present, "the repository's factory/ is there: 4.0 ships its sets")
  local dir = fresh_folder("shipped")
  copy_folder(FACTORY, dir, "the repository's factory/")
  local index, why = tool("verify").index(dir)
  assert_true(index ~= nil, "factory/index.data can be used: " .. tostring(why))
  shipped_copy = {dir = dir, index = index}
  return dir, index
end

-- Every file under a folder (none when it is missing), sorted
local function audio_files(dir)
  local files = {}
  local listing = io.popen("find " .. shell_quote(dir) .. " -type f 2>/dev/null")
  for path in listing:lines() do files[#files + 1] = path end
  listing:close()
  table.sort(files)
  return files
end

local function file_size(path)
  local file = assert(io.open(path, "rb"))
  local size = file:seek("end")
  file:close()
  return size
end

-- fn(session) inside an open standard-tier session, closed on every path
local function with_session(fn)
  local s = tool("session").open({tier = "standard"})
  local ok, err = pcall(fn, s)
  s:close()
  if not ok then error(err, 0) end
end

-- The files a set's set.samples.data names (none without the file)
local function sample_names(set_dir)
  local found = {}
  with_session(function(s)
    local value = s.S.lib.data_files.read(set_dir .. "set.samples.data")
    for name in pairs(type(value) == "table" and type(value.files) == "table" and value.files or {}) do
      found[#found + 1] = name
    end
  end)
  return found
end

-- A set's set.params lines ({[id] = raw}), read by the loader's own
-- parser (S.lib.factory.parse_params, as verify.rules reads them: any
-- line order, CRLF line ends)
local function param_lines(set_dir)
  local lines = {}
  with_session(function(s) lines = s.S.lib.factory.parse_params(file_text(set_dir .. "set.params") or "") end)
  return lines
end

---------------------------------------------------------------------------
-- The rule checker's fixture: the tool's fixture recipe built once into a
-- factory folder, then copied for each rule broken
---------------------------------------------------------------------------

local built_dir
local function fixture()
  if built_dir then return built_dir end
  local out = fresh_folder("fixture")
  local ok, problems = tool("factory").build(FIXTURE .. "recipe.lua", {out = out, audio = FIXTURE .. "audio/"})
  assert_true(ok, "the fixture builds:\n" .. listed(problems))
  built_dir = out
  return out
end

local function fixture_copy(name)
  local dir = fresh_folder(name)
  copy_folder(fixture(), dir, "the fixture set")
  return dir
end

-- The set's scenes ({[slot] = scene}) changed through a session's own
-- data files: change(scenes)
local function change_scenes(dir, change)
  local path = dir .. KEY .. "/set.scenes.data"
  with_session(function(s)
    local value = assert(s.S.lib.data_files.read(path))
    change(value.scenes, s.S.constants)
    assert_true(s.S.lib.data_files.write(path, value), "written: " .. path)
  end)
end

-- A line of the set's set.params given another value
local function set_line(dir, id, value)
  local path = dir .. KEY .. "/set.params"
  local text, count = file_text(path):gsub('\n"' .. id .. '": [^\n]*\n', '\n"' .. id .. '": ' .. value .. '\n')
  assert_equal(count, 1, "the line " .. id .. " changed")
  write_text(path, text)
end

-- A PCM WAV in place of the set's one sample: spec.frames frames of
-- spec.channels channels (1) of spec.bits bits (16) at spec.rate (48000),
-- silent but for one sample at spec.peak (linear) in the middle; no
-- string.pack (LuaJIT has none)
local function little_endian(value, width)
  local bytes = {}
  for index = 1, width do
    bytes[index] = string.char(value % 256)
    value = math.floor(value / 256)
  end
  return table.concat(bytes)
end
local function write_sample(dir, spec)
  local channels, bits, rate = spec.channels or 1, spec.bits or 16, spec.rate or 48000
  local width = bits / 8
  local frame = string.rep("\0", width * channels)
  local middle = math.floor(spec.frames / 2)
  local loud = little_endian(math.floor(spec.peak * 2 ^ (bits - 1) + 0.5), width) .. string.rep("\0", width * (channels - 1))
  local data = string.rep(frame, middle) .. loud .. string.rep(frame, spec.frames - middle - 1)
  local header = "RIFF" .. little_endian(36 + #data, 4) .. "WAVE" .. "fmt " .. little_endian(16, 4)
    .. little_endian(1, 2) .. little_endian(channels, 2) .. little_endian(rate, 4)
    .. little_endian(rate * channels * width, 4) .. little_endian(channels * width, 2) .. little_endian(bits, 2)
    .. "data" .. little_endian(#data, 4)
  write_text(dir .. KEY .. "/audio/" .. (spec.name or "tone.wav"), header .. data)
  return 44 + #data
end

-- The set's samples file naming more files (each with the fixture's
-- tone's record), through a session's own data files
local function name_samples(dir, extra)
  local path = dir .. KEY .. "/set.samples.data"
  with_session(function(s)
    local value = assert(s.S.lib.data_files.read(path))
    for _, name in ipairs(extra) do value.files[name] = h.deep_copy(value.files["tone.wav"]) end
    assert_true(s.S.lib.data_files.write(path, value), "written: " .. path)
  end)
end

-- The rules verify.rules checks that have no value in verify.RULES, as
-- verify lists them beside its rules (verify.RULE_NAMES, #1362): a case
-- must break each
local function keyless_rules() return tool("verify").RULE_NAMES end

-- One case a rule: its name, the rules it breaks (rules: verify.RULES keys
-- and verify.RULE_NAMES names), the change (it may return the index to check
-- against), the texts the problems must name (every problem must hold one
-- of them: a case breaks its own rules only) and those they must not
-- (spares). passes: a case at a rule's edge, which must pass
local BROKEN = {
  {name = "too-few-scenes", rules = {"min_scenes"}, change = function(dir, rules)
    change_scenes(dir, function(scenes, constants)
      local kept = 0
      for slot = 1, constants.NUM_SCENES do
        if type(scenes[slot]) == "table" and scenes[slot].populated then
          kept = kept + 1
          if kept >= rules.min_scenes then scenes[slot].populated = false end
        end
      end
    end)
  end, names = function(rules)
    return {(rules.min_scenes - 1) .. " scenes, " .. rules.min_scenes .. " to " .. rules.max_scenes .. " allowed"}
  end},
  {name = "too-many-scenes", rules = {"max_scenes"}, change = function(dir, rules)
    change_scenes(dir, function(scenes, constants)
      local count = 0
      for slot = 1, constants.NUM_SCENES do
        if type(scenes[slot]) == "table" and scenes[slot].populated then count = count + 1 end
      end
      for slot = 1, constants.NUM_SCENES do
        if count <= rules.max_scenes and not (type(scenes[slot]) == "table" and scenes[slot].populated) then
          scenes[slot] = h.deep_copy(scenes[1])
          scenes[slot].name = "extra " .. slot
          count = count + 1
        end
      end
    end)
  end, names = function(rules) return {(rules.max_scenes + 1) .. " scenes, "} end},
  {name = "long-name", rules = {"name_max"}, change = function(dir, rules)
    change_scenes(dir, function(scenes) scenes[2].name = string.rep("n", rules.name_max + 1) end)
  end, names = function(rules) return {(rules.name_max + 1) .. " characters, at most " .. rules.name_max} end},
  {name = "extra-notes", rules = {"extra_notes"}, change = function(dir, rules)
    -- voice 2's chord alone sounds one note more than the pool holds
    local notes = {}
    for note = 0, rules.extra_notes + 1 do notes[#notes + 1] = note end
    change_scenes(dir, function(scenes) scenes[4].data.steps[2][3] = {notes = notes} end)
  end, names = function(rules) return {"extra notes, at most " .. rules.extra_notes} end},
  {name = "rig-line", rules = {"rig_line"}, change = function(dir)
    local path = dir .. KEY .. "/set.params"
    write_text(path, file_text(path) .. '"tempo": 96\n')
  end, names = function() return {"a rig line: tempo"} end},
  {name = "standard-range", rules = {"standard_exempt", "line_range"}, change = function(dir)
    set_line(dir, "v1_amp", 99)
    set_line(dir, "v1_freeze_mode", 2)  -- spectral: outside the standard tier's options, and exempt
  end, names = function() return {"the line v1_amp = 99 is outside the standard tier's range"} end,
  spares = function() return {"v1_freeze_mode"} end},
  {name = "scene-range", rules = {"scene_range"}, change = function(dir)
    -- scene 3 alone holds an amp past the standard tier's range, and
    -- scene 2 a spectral freeze mode, which the rules exempt
    change_scenes(dir, function(scenes)
      scenes[3].data.voices[1].values.amp = 99
      scenes[2].data.voices[1].values.freeze_mode = 2
    end)
  end, names = function() return {"scene 3's v1_amp = 99 is outside the standard tier's range"} end,
  spares = function() return {"freeze_mode"} end},
  {name = "exempt-range", rules = {"exempt_range"}, change = function(dir)
    -- a freeze mode past every tier's options, on its line and in scene 2
    set_line(dir, "v1_freeze_mode", 99)
    change_scenes(dir, function(scenes) scenes[2].data.voices[1].values.freeze_mode = 99 end)
  end, names = function()
    return {"the line v1_freeze_mode = 99 is outside the high tier's range", "scene 2's v1_freeze_mode = 99 is outside the high tier's range"}
  end},
  {name = "line-number", rules = {"line_number"}, change = function(dir) set_line(dir, "v1_amp", "loud") end,
  names = function() return {"the line v1_amp = loud holds no number"} end},
  {name = "line-whole", rules = {"line_whole"}, change = function(dir)
    -- a number param's fraction, and a whole-step control's value off its step
    set_line(dir, "scene_sequence_length", 4.5)
    set_line(dir, "v1_grain_density", 10.5)
  end, names = function()
    return {"the line scene_sequence_length = 4.5 is not a whole number", "the line v1_grain_density = 10.5 is not a multiple of its step"}
  end},
  {name = "line-discrete", rules = {"line_discrete"}, change = function(dir)
    set_line(dir, "filter_type", 1.5)
    set_line(dir, "delay_bypass", 0.5)
  end, names = function()
    return {"the line filter_type = 1.5 is not a whole number (an option param", "the line delay_bypass = 0.5 is not 0 or 1"}
  end},
  {name = "scene-whole", rules = {"scene_whole"}, change = function(dir)
    change_scenes(dir, function(scenes)
      scenes[2].data.tempo = 120.5
      scenes[2].data.voices[1].values.grain_density = 10.5
    end)
  end, names = function()
    return {"scene 2's tempo = 120.5 is not a whole number", "scene 2's v1_grain_density = 10.5 is not a multiple of its step"}
  end},
  {name = "scene-discrete", rules = {"scene_discrete"}, change = function(dir)
    change_scenes(dir, function(scenes)
      scenes[2].data.filter_type = 1.5
      scenes[2].data.voices[1].values.mute = 0.5
    end)
  end, names = function()
    return {"scene 2's filter_type = 1.5 is not a whole number (an option param", "scene 2's v1_mute = 0.5 is not 0 or 1"}
  end},
  {name = "rate", rules = {"rate"}, change = function(dir, rules)
    write_sample(dir, {frames = 4800, peak = 0.5, rate = rules.rate - 3900})
  end, names = function(rules) return {"is " .. (rules.rate - 3900) .. " Hz, not " .. rules.rate} end},
  {name = "bits", rules = {"bits"}, change = function(dir, rules)
    write_sample(dir, {frames = 4800, peak = 0.5, bits = rules.bits + 8})
  end, names = function(rules) return {"not " .. rules.bits} end},
  {name = "channels", rules = {"max_channels"}, change = function(dir, rules)
    write_sample(dir, {frames = 4800, peak = 0.5, channels = rules.max_channels + 1})
  end, names = function(rules) return {"has " .. (rules.max_channels + 1) .. " channels"} end},
  {name = "longest", rules = {"max_seconds", "seconds_tolerance"}, passes = true, change = function(dir, rules)
    write_sample(dir, {frames = rules.max_seconds * rules.rate, peak = 0.5})
  end, names = function() return {} end},
  {name = "a-frame-too-long", rules = {"max_seconds", "seconds_tolerance"}, change = function(dir, rules)
    write_sample(dir, {frames = rules.max_seconds * rules.rate + 1, peak = 0.5})
  end, names = function(rules) return {" s, at most " .. rules.max_seconds} end},
  {name = "peak", rules = {"peak"}, change = function(dir, rules)
    write_sample(dir, {frames = 4800, peak = rules.peak + 0.05})
  end, names = function(rules) return {string.format(", at most %.3f", rules.peak)} end},
  {name = "bytes", rules = {"max_bytes"}, change = function(dir, rules)
    -- files each at the longest length and the most channels, so each keeps
    -- every other rule, and one more than the total holds (three at 16 s
    -- stereo: 3 x 3,072,044 bytes against 8,388,608)
    local spec = {frames = rules.max_seconds * rules.rate, channels = rules.max_channels, peak = 0.5}
    local each = write_sample(dir, spec)
    local extra = {}
    for copy = 2, math.floor(rules.max_bytes / each) + 1 do
      spec.name = "tone" .. copy .. ".wav"
      write_sample(dir, spec)
      extra[#extra + 1] = spec.name
    end
    name_samples(dir, extra)
  end, names = function(rules) return {"bytes, at most " .. rules.max_bytes} end},
  {name = "missing-params", rules = {"params_file"}, change = function(dir)
    assert_true(os.remove(dir .. KEY .. "/set.params"), "set.params removed")
  end, names = function() return {"set.params cannot be read"} end},
  {name = "missing-scenes", rules = {"scenes_file"}, change = function(dir)
    assert_true(os.remove(dir .. KEY .. "/set.scenes.data"), "set.scenes.data removed")
  end, names = function() return {"set.scenes.data cannot be read"} end},
  {name = "unreadable-samples-file", rules = {"samples_file"}, change = function(dir)
    write_text(dir .. KEY .. "/set.samples.data", "this is no data file\n")
  end, names = function() return {"set.samples.data cannot be read"} end},
  {name = "missing-sample", rules = {"sample"}, change = function(dir)
    assert_true(os.remove(dir .. KEY .. "/audio/tone.wav"), "the sample removed")
  end, names = function() return {"audio/tone.wav: cannot open"} end},
  {name = "unreadable-sample", rules = {"sample"}, change = function(dir)
    write_text(dir .. KEY .. "/audio/tone.wav", "this is no WAV file\n")
  end, names = function() return {"audio/tone.wav: not a RIFF WAVE file"} end},
  {name = "silent-scene", rules = {"sounds"}, change = function(dir)
    -- scene 2's voices: voice 1 reads the input, voice 2 reads voice 1 alone
    change_scenes(dir, function(scenes, constants)
      local voices = scenes[2].data.voices
      voices[1].source = constants.SOURCE_INPUT
      voices[2].source = constants.SOURCE_VOICE_FIRST
    end)
  end, names = function() return {'scene 2 "second" can sound only with something plugged in'} end},
  {name = "index-listed-twice", rules = {"index"}, change = function(dir)
    local entry = {key = KEY, name = KEY, version = 1}
    write_text(dir .. "index.data", h.tabutil_text({version = 1, sets = {entry, entry}}))
    return {version = 1, sets = {entry}}
  end, names = function() return {"index.data", "set " .. KEY .. " is listed twice"} end},
  {name = "first-run", rules = {"first_run_audio", "first_run_sequencer"}, change = function(dir)
    local index = tool("verify").index(dir)
    index.first_run = KEY
    return index
  end, names = function() return {"the first-run set has audio", "the first-run set leaves the scene sequencer off"} end},
  {name = "tour", rules = {"tour_epsilon", "tour_cut"}, change = function(dir)
    set_line(dir, "scene_sequencer_enabled", 1)
    change_scenes(dir, function(scenes)
      -- voice 2 runs in scene 2 alone, and rests at another level in scene 3
      scenes[3].data.voices[2].values.amp = scenes[2].data.voices[2].values.amp * 2
      -- voice 1 runs in every scene: in scene 2 as another type (voice 2's),
      -- so it is cut on the way into scene 2 and on the way out
      local retyped = h.deep_copy(scenes[2].data.voices[2])
      retyped.source = scenes[2].data.voices[1].source
      scenes[2].data.voices[1] = retyped
    end)
  end, names = function()
    return {'S2 "second" -> S3 "third" (forward, by next): voice 2 runs only in S2: v2_amp fades from',
      'S1 "first" -> S2 "second" (forward, by next): voice 1 changes type while it runs',
      'S2 "second" -> S3 "third" (forward, by next): voice 1 changes type while it runs'}
  end},
}

-- #1912: the release's content is pinned, so a set dropped from the index
-- or a lost first run fails here, not only on a fresh card
test("the index lists exactly the four 4.0 sets and names tide for the first run", function()
  local _, index = shipped()
  local listed_keys = {}
  for position, entry in ipairs(index.sets) do
    listed_keys[position] = entry.key
    assert_equal(entry.version, SHIPPED.version, entry.key .. " is at version " .. SHIPPED.version)
  end
  assert_equal(table.concat(listed_keys, " "), table.concat(SHIPPED.keys, " "), "the index's sets, in order")
  assert_equal(index.first_run, SHIPPED.first_run, "the first-run set")
end)

test("every shipped set loads clean on both tiers and keeps the rules", function()
  local verify, dir, index = tool("verify"), shipped()
  for _, entry in ipairs(index.sets) do
    local ok, problems = verify.set(dir, entry.key)
    assert_true(ok, entry.key .. ": verify.set:\n" .. listed(problems))
    ok, problems = verify.rules(dir, entry.key, index)
    assert_true(ok, entry.key .. ": verify.rules:\n" .. listed(problems))
  end
end)

test("all shipped audio together is under 8 MB", function()
  local dir, index = shipped()
  local bytes, files = 0, {}
  for _, entry in ipairs(index.sets) do
    for _, path in ipairs(audio_files(dir .. entry.key .. "/audio/")) do
      bytes = bytes + file_size(path)
      files[#files + 1] = path
    end
  end
  local most = tool("verify").RULES.max_bytes
  assert_true(bytes <= most, "the sets' audio is " .. bytes .. " bytes, at most " .. most .. ":\n" .. listed(files))
end)

test("the index's first-run set has no audio and has the scene sequencer on", function()
  local dir, index = shipped()
  local key = index.first_run
  assert_true(key ~= nil, "the index names a first-run set")
  local listed_keys = {}
  for _, entry in ipairs(index.sets) do listed_keys[entry.key] = true end
  assert_true(listed_keys[key], "the first run names a set the index lists: " .. tostring(key))
  local set_dir = dir .. key .. "/"
  assert_equal(#audio_files(set_dir .. "audio/"), 0, key .. ": the first-run set's audio/ holds no file")
  assert_equal(#sample_names(set_dir), 0, key .. ": the first-run set's samples file names no file")
  assert_equal(param_lines(set_dir).scene_sequencer_enabled, "1",
    key .. ": the first-run set's set.params turns the scene sequencer on")
end)

test("the rule checker fails a fixture that breaks each rule", function()
  local verify = tool("verify")
  local dir = fixture()
  local ok, problems = verify.rules(dir, KEY, verify.index(dir))
  assert_true(ok, "the fixture set keeps every rule as built:\n" .. listed(problems))
  local covered = {}
  for _, case in ipairs(BROKEN) do
    local copy = fixture_copy(case.name)
    local index = case.change(copy, verify.RULES) or verify.index(copy)
    local rules
    ok, problems, rules = verify.rules(copy, KEY, index)
    -- each problem's own rule (#2135), one of the case's: it breaks them alone
    assert_true(type(rules) == "table" and #rules == #problems, case.name .. ": a rule a problem")
    for position, rule in ipairs(rules) do
      local own_rule = false
      for _, wanted in ipairs(case.rules) do own_rule = own_rule or wanted == rule end
      assert_true(own_rule, case.name .. ": a problem of the rule " .. tostring(rule) .. ": " .. tostring(problems[position]))
    end
    if case.passes then
      assert_true(ok, case.name .. ": the rules pass at the edge:\n" .. listed(problems))
    else
      assert_true(not ok, case.name .. ": the rules fail")
    end
    local own = case.names(verify.RULES)
    for _, text in ipairs(own) do
      assert_true(names(problems, text), case.name .. ": a problem names " .. text .. ":\n" .. listed(problems))
    end
    for _, problem in ipairs(problems) do
      assert_true(holds_one(problem, own), case.name .. ": a problem of another rule: " .. problem)
    end
    for _, text in ipairs(case.spares and case.spares(verify.RULES) or {}) do
      assert_true(not names(problems, text), case.name .. ": no problem names " .. text .. ":\n" .. listed(problems))
    end
    for _, rule in ipairs(case.rules) do covered[rule] = true end
  end
  for rule in pairs(verify.RULES) do
    assert_true(covered[rule], "a case breaks verify.RULES." .. rule)
  end
  local keyless = keyless_rules()
  assert_true(type(keyless) == "table" and #keyless > 0, "verify lists its rules that have no value")
  for _, rule in ipairs(keyless) do
    assert_true(covered[rule], "a case breaks the rule " .. rule)
  end
  for rule in pairs(covered) do
    local listed_rule = verify.RULES[rule] ~= nil
    for _, name in ipairs(keyless) do listed_rule = listed_rule or name == rule end
    assert_true(listed_rule, "a case names a rule verify lists: " .. rule)
  end
end)

end
