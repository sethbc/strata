-- test/unit/factory_meter_test.lua
-- The scene meter's Lua half (4.0, Task 5, design section 5): a built
-- set's load and each scene's recall as the engine calls a session sends
-- (tools/factory/lib/meter.lua), and the commands file meter.scd plays.
-- The SuperCollider half is a drafting aid no test runs (it needs sclang
-- and a scsynth): docs/notes/tools/factory-meter.md. The tool writes with
-- io.write, never print, and so does this file (#1321).
-- Run alone: lua test/run.lua factory_meter

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local data_root, shell_quote = h.data_root, h.shell_quote

local TOOL = h.repo_root .. "/tools/factory/lib/"
local FIXTURE = h.repo_root .. "/test/fixtures/factory_tool/"

-- A module of the tool, loaded once (each test that needs one loads it, so
-- a missing module fails the tests that use it, not the file)
local loaded = {}
local function tool(name)
  loaded[name] = loaded[name] or dofile(TOOL .. name .. ".lua")
  return loaded[name]
end

-- An os.execute result read the same on Lua 5.3 (true) and LuaJIT (0)
local function succeeded(status, _, code) return status == true or status == 0 or code == 0 end

local folders = 0
local function fresh_folder(name)
  folders = folders + 1
  local dir = data_root .. "factory-meter-" .. name .. "-" .. folders .. "/"
  assert_true(succeeded(os.execute("mkdir -p " .. shell_quote(dir))), "made " .. dir)
  return dir
end

-- The fixture recipe (the set "probe") built once into a factory folder
local built_dir
local function built()
  if built_dir then return built_dir end
  local out = fresh_folder("out")
  local ok, problems = tool("factory").build(FIXTURE .. "recipe.lua", {out = out, audio = FIXTURE .. "audio/"})
  assert_true(ok, "the fixture builds:\n" .. table.concat(problems or {}, "\n"))
  built_dir = out
  return out
end

-- fn(session) in a meter session over the built set, closed on every path
local function with_meter(fn)
  local s = tool("meter").open(built(), "probe", "high")
  local ok, err = pcall(fn, s)
  s:close()
  if not ok then error(err, 0) end
end

local function named(calls, name)
  local found = {}
  for _, call in ipairs(calls) do
    if call[1] == name then found[#found + 1] = call end
  end
  return found
end

-- The commands that read or write a file or record: a set's sound never
-- needs one, and a scene's block never holds one
local FILE_COMMANDS = {"loadBuffer", "saveBuffer", "saveBufferRequest", "bindSaveResults", "requestSaveResult",
  "recordBuffer", "recordBufferRequest", "recordBufferAfterLoad", "stopRecord", "clearBuffer", "analyzeBuffer"}

test("a scene's log starts its running voices and names no rig command", function()
  with_meter(function(s)
    -- scene 4 runs voices 1 and 3; the load left scene 1 (voice 1) running
    local log = tool("meter").log(s, 4)
    local starts = named(log, "voiceOn")
    assert_equal(#starts, 2, "a voiceOn for each running voice")
    assert_equal(starts[1][2], 0, "voice 1 first")
    assert_equal(starts[2][2], 2, "then voice 3")
    assert_true(#named(log, "setReverb") > 0, "the reverb's whole state is in the scene's block")
    for _, name in ipairs(FILE_COMMANDS) do
      assert_equal(#named(log, name), 0, "no " .. name .. " in a scene's block")
    end
    -- from a stopped engine: the voices the load left running are stopped first
    local first_start
    for index, call in ipairs(log) do
      if call[1] == "voiceOn" then first_start = first_start or index end
    end
    local stopped = false
    for index = 1, first_start - 1 do stopped = stopped or (log[index][1] == "voiceOff" and log[index][2] == 0) end
    assert_true(stopped, "voice 1 is stopped before the recall starts it again")
  end)
end)

test("a scene's log says whether the patterns played in the recall's second", function()
  with_meter(function(s)
    local _, quiet = tool("meter").log(s, 1)
    assert_equal(quiet.steps, false, "the fixture leaves the patterns stopped")
    pattern_clock_start()
    -- (how many of their hits fall in that second depends on the clock's
    -- phase, which earlier sessions in the same process move: not counted)
    local _, playing = tool("meter").log(s, 1)
    assert_equal(playing.steps, true, "the patterns played during the recall's second")
  end)
end)

test("the factory meter omits a bound recording from a captured scene (#1702)", function()
  with_meter(function(s)
    local captured = s.engine_log
    function s:engine_log(mark)
      local calls = captured(self, mark)
      calls[#calls + 1] = {"recordBufferAfterLoad", 3, 1, 1, 0, 0, 0, 0, 0, 0, 7, 1, 1}
      return calls
    end
    assert_equal(#named(tool("meter").log(s, 4), "recordBufferAfterLoad"), 0)
  end)
end)

test("the preamble holds a loadBuffer for each slot the set names and the set's tuning", function()
  with_meter(function(s)
    local preamble = tool("meter").preamble(s)
    local loads = named(preamble, "loadBuffer")
    assert_equal(#loads, 1, "one load: the set names one slot")
    assert_equal(loads[1][2], 0, "slot 1")
    assert_equal(loads[1][3], built() .. "probe/audio/tone.wav", "the set's own file, which outlives the session")
    local tuning = named(preamble, "setTuning")
    assert_true(#tuning > 0, "the tuning is sent")
    assert_equal(tuning[#tuning][2], 12, "ji normal: twelve tones")
    assert_equal(tuning[#tuning][3], 1200, "an octave")
    local tones = named(preamble, "setTuningTone")
    assert_true(#tones >= 12, "each tone follows")
    assert_true(math.abs(tones[#tones][3] - 1088.2687) < 1e-3, "ji normal's last tone")
    assert_true(#named(preamble, "setScale") > 0, "the scale is sent")
    for _, name in ipairs(FILE_COMMANDS) do
      if name ~= "loadBuffer" then assert_equal(#named(preamble, name), 0, "no " .. name .. " in the preamble") end
    end
    assert_equal(#named(preamble, "setSlotGain"), 0, "the fixture's slot is not normalized: the script sends it no gain")
  end)
end)

-- A copy of the built set, its one file normalized in set.samples.data
local function normalized_copy(name)
  local dir = fresh_folder(name)
  assert_true(succeeded(os.execute("cp -R " .. shell_quote(built() .. ".") .. " " .. shell_quote(dir))), "copied into " .. dir)
  local samples = dir .. "probe/set.samples.data"
  local s = tool("session").open({tier = "standard"})
  local ok, err = pcall(function()
    local value = assert(s.S.lib.data_files.read(samples))
    value.files["tone.wav"].normalize = true
    assert_true(s.S.lib.data_files.write(samples, value), "written")
  end)
  s:close()
  if not ok then error(err, 0) end
  return dir
end

test("a normalized slot's preamble sends the gain a norns plays it at", function()
  local dir = normalized_copy("normalized")
  local peak = assert(tool("wav").info(FIXTURE .. "audio/tone.wav")).peak
  local s = tool("meter").open(dir, "probe", "high")
  local ok, err = pcall(function()
    local gains = named(tool("meter").preamble(s), "setSlotGain")
    local expected = math.min(s.S.lib.samples.SAMPLES.max_gain, 1 / peak)
    assert_true(expected > 1, "the fixture's tone is under full scale")
    assert_equal(#gains, 1, "one gain")
    assert_equal(gains[1][2], 0, "slot 1")
    assert_true(math.abs(gains[1][3] - expected) < 1e-9, "1 / the file's peak, at most the script's maximum: "
      .. tostring(gains[1][3]) .. " for " .. expected)
  end)
  s:close()
  if not ok then error(err, 0) end
end)

-- #1335: a normalized file the tool's WAV reader refuses would be measured
-- at gain 1: the run fails instead, with one line naming the slot and file
test("a normalized file the WAV reader cannot read fails the run with one line naming the slot and the file", function()
  local dir = normalized_copy("unreadable")
  -- the file as a 24-bit WAV by its header: the engine (and the stub) take
  -- it, the tool's reader (16-bit only) does not
  local path = dir .. "probe/audio/tone.wav"
  local file = assert(io.open(path, "rb"))
  local bytes = file:read("*a")
  file:close()
  local fmt = assert(bytes:find("fmt ", 13, true), "a fmt chunk")
  bytes = bytes:sub(1, fmt + 21) .. string.char(24, 0) .. bytes:sub(fmt + 24)
  file = assert(io.open(path, "wb"))
  file:write(bytes)
  file:close()
  assert_true(tool("wav").info(path) == nil, "the reader refuses it")
  local meter = tool("meter")
  local lines, stderr, measure, started = {}, io.stderr, meter.measure, false
  io.stderr = {write = function(self, ...)
    for index = 1, select("#", ...) do lines[#lines + 1] = tostring((select(index, ...))) end
    return self
  end}
  -- the engine run never starts in a test: it would run sclang
  meter.measure = function() started = true return {} end
  local ok, status = pcall(meter.main, {dir, "probe"})
  io.stderr, meter.measure = stderr, measure
  assert_true(not started, "the engine run never started")
  assert_true(ok, "main returns: " .. tostring(status))
  assert_equal(status, 1, "the run fails")
  local text = table.concat(lines)
  assert_equal(select(2, text:gsub("\n", "")), 1, "one line: " .. text)
  assert_true(text:find("slot 1", 1, true) ~= nil, "it names the slot: " .. text)
  assert_true(text:find("tone.wav", 1, true) ~= nil, "and the file: " .. text)
end)

test("the meter's limiter level is the master's own, read from the engine source", function()
  local file = assert(io.open(h.repo_root .. "/lib/engine/StrataEffects.sc", "r"))
  local source = file:read("*a")
  file:close()
  local master = source:find("SynthDef(\\strataMaster", 1, true)
  assert_true(master ~= nil, "the engine has \\strataMaster")
  local level = source:match("Limiter%.ar%(sig,%s*([%d%.]+)%)", master)
  assert_true(level ~= nil, "\\strataMaster's limiter and its level")
  assert_equal(tool("meter").METER.limiter_level, tonumber(level))
end)

-- The engine's own text (the meter's SuperCollider half and the engine's
-- sources are read, never their numbers copied into a test)
local function source_text(path)
  local file = assert(io.open(h.repo_root .. "/" .. path, "r"))
  local text = file:read("*a")
  file:close()
  return text
end

-- The delay def's range for its time: \strataDelay's time.clip(low, high)
local function delay_time_range()
  local low, high = source_text("lib/engine/StrataDelay.sc"):match("time%.clip%(([%d%.]+),%s*([%d%.]+)%)")
  assert_true(low ~= nil, "\\strataDelay clips its time")
  return tonumber(low), tonumber(high)
end

test("meter.scd clips the delay time it waits on to the delay def's own range", function()
  local low, high = delay_time_range()
  local scd_low, scd_high = source_text("tools/factory/meter.scd"):match("var delayTimeRange = %[([%d%.]+),%s*([%d%.]+)%]")
  assert_true(scd_low ~= nil, "meter.scd names its delayTimeRange")
  assert_equal(tonumber(scd_low), low)
  assert_equal(tonumber(scd_high), high)
end)

test("the launcher's timeout covers every scene's worst case: its listening, the ring-out's limit and the longest clear", function()
  local meter = tool("meter")
  local delay = source_text("lib/engine/StrataDelay.sc")
  local clear = 0
  for _, name in ipairs({"delayClearMargin", "delayClearClosedSeconds", "delayClearOpenSeconds"}) do
    local value = delay:match(name .. " { %^([%d%.]+) }")
    assert_true(value ~= nil, "the engine names " .. name)
    clear = clear + tonumber(value)
  end
  local margin = source_text("tools/factory/meter.scd"):match("var clearWaitMargin = ([%d%.]+);")
  assert_true(margin ~= nil, "meter.scd names its clearWaitMargin")
  local _, longest = delay_time_range()
  local worst = meter.METER.ring_out_seconds + longest + clear + tonumber(margin)
  for _, case in ipairs({{scenes = 1, seconds = 20}, {scenes = 8, seconds = 20}, {scenes = 8, seconds = 600}}) do
    local timeout = meter.timeout(case.scenes, case.seconds)
    assert_true(timeout >= meter.METER.timeout_base + case.scenes * (case.seconds + worst),
      case.scenes .. " scenes of " .. case.seconds .. " s: " .. tostring(timeout))
  end
end)

test("a work folder the meter cannot make fails with one line and no traceback", function()
  -- a file where the command line makes its folder
  local blocker = data_root .. "meter-probe"
  local file = assert(io.open(blocker, "w"))
  file:write("in the way\n")
  file:close()
  local lines, stderr = {}, io.stderr
  io.stderr = {write = function(self, ...)
    for index = 1, select("#", ...) do lines[#lines + 1] = tostring((select(index, ...))) end
    return self
  end}
  local ok, status = pcall(tool("meter").main, {built(), "probe"})
  io.stderr = stderr
  os.remove(blocker)
  assert_true(ok, "main returns: " .. tostring(status))
  assert_equal(status, 1)
  local text = table.concat(lines)
  assert_true(text:find("meter-probe", 1, true) ~= nil, "the line names the folder: " .. text)
  assert_equal(select(2, text:gsub("\n", "")), 1, "one line: " .. text)
end)

test("the log file round-trips: numbers as numbers, paths as quoted strings", function()
  local meter = tool("meter")
  local path = fresh_folder("file") .. "commands.txt"
  local preamble = {{"loadBuffer", 0, "/a folder/it's \"tone\".wav", 0}, {"setTuning", 12, 1200}, {"setTuningTone", 1, 111.7313}}
  local scenes = {
    {slot = 1, name = "first", calls = {{"voiceOn", 0, 100.0, 0.4, -0.25, 0.1, 20.0, 1.0}, {"setGrainParam", 0, "grainProb", 0.1}}},
    {slot = 4, name = "a \"named\" one", calls = {{"setReverb", 0.43, 0.8, 0.5, 1}}},
  }
  meter.write(path, preamble, scenes)
  local file = assert(io.open(path, "r"))
  local text = file:read("*a")
  file:close()
  assert_true(text:find('\nloadBuffer 0 "/a folder/it\'s \\"tone\\".wav" 0\n', 1, true) ~= nil, "a path is one quoted string:\n" .. text)
  assert_true(text:find("\nsetTuningTone 1 111.7313\n", 1, true) ~= nil, "a number is written as a number:\n" .. text)
  local read_preamble, read_scenes = meter.read(path)
  assert_equal(#read_preamble, #preamble)
  for index, call in ipairs(preamble) do
    for position, value in ipairs(call) do
      assert_equal(type(read_preamble[index][position]), type(value), "the type of preamble " .. index .. "'s " .. position)
      assert_equal(read_preamble[index][position], value, "preamble " .. index .. "'s " .. position)
    end
  end
  assert_equal(#read_scenes, 2)
  for index, scene in ipairs(scenes) do
    assert_equal(read_scenes[index].slot, scene.slot)
    assert_equal(read_scenes[index].name, scene.name)
    assert_equal(#read_scenes[index].calls, #scene.calls)
    for call_index, call in ipairs(scene.calls) do
      assert_equal(#read_scenes[index].calls[call_index], #call)
      for position, value in ipairs(call) do
        assert_equal(type(read_scenes[index].calls[call_index][position]), type(value))
        assert_equal(read_scenes[index].calls[call_index][position], value)
      end
    end
  end
end)

test("a result line becomes a row in dBFS, limited when the signal before the limiter passed its threshold", function()
  local meter = tool("meter")
  -- slot, peak, mean squares left and right, eight bands' mean squares, the peak before the limiter
  local result = meter.parse_result("4 0.5 0.01 0.0001 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0 0.97")
  assert_equal(result.slot, 4)
  local row = meter.row(result, "fourth")
  assert_true(row:find("fourth", 1, true) ~= nil, row)
  assert_true(row:find("-6.0", 1, true) ~= nil, "the peak, 0.5: -6.0 dBFS: " .. row)
  assert_true(row:find("-23.0", 1, true) ~= nil, "the RMS of 0.01 and 0.0001: -23.0 dBFS: " .. row)
  assert_true(row:find("-20.0", 1, true) ~= nil, "the left RMS: -20.0 dBFS: " .. row)
  assert_true(row:find("-40.0", 1, true) ~= nil, "the right RMS: -40.0 dBFS: " .. row)
  assert_true(row:find("-inf", 1, true) ~= nil, "an empty band: " .. row)
  assert_true(row:find("limited", 1, true) ~= nil, "0.97 passed the limiter's 0.95: " .. row)
  row = meter.row(meter.parse_result("4 0.5 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.9"), "fourth")
  assert_true(row:find("limited", 1, true) == nil, "0.9 did not: " .. row)
  assert_equal(meter.parse_result("4 0.5 nonsense"), nil, "a line that is no result")
end)

test("a result whose ring-out stopped at its limit carries a tail mark; one without the tail fields carries none", function()
  local meter = tool("meter")
  -- ... then whether the ring-out stopped at its limit, the level it had
  -- reached, and the level after the clearDelay it then sent
  local result = meter.parse_result("2 0.5 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.5 1 0.0251189 0.001")
  assert_true(result ~= nil, "the tail fields parse")
  assert_true(math.abs(result.tail - 0.0251189) < 1e-9, "the level the ring-out reached")
  assert_true(math.abs(result.cleared - 0.001) < 1e-9, "the level after the clearDelay")
  local row = meter.row(result, "second")
  assert_true(row:find("tail -32", 1, true) ~= nil, "0.0251 is -32 dBFS: " .. row)
  row = meter.row(meter.parse_result("2 0.5 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.5 0 0.0001 0"), "second")
  assert_true(row:find("tail", 1, true) == nil, "a ring-out that ended under its level: " .. row)
  row = meter.row(meter.parse_result("2 0.5 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.5"), "second")
  assert_true(row:find("tail", 1, true) == nil, "no tail fields: " .. row)
end)

test("--runs takes a whole number from 1 to 10, 1 by default, and refuses anything else", function()
  local meter = tool("meter")
  assert_equal(meter.parse_args({"dir", "key"}).runs, 1)
  assert_equal(meter.parse_args({"dir", "key", "--runs", "3"}).runs, 3)
  assert_equal(meter.parse_args({"dir", "key", "--runs", "10", "--tier", "standard"}).runs, 10)
  for _, bad in ipairs({"0", "11", "2.5", "-1", "three"}) do
    assert_equal(meter.parse_args({"dir", "key", "--runs", bad}), nil, "--runs " .. bad)
  end
  assert_equal(meter.parse_args({"dir", "key", "--runs"}), nil, "--runs with no value")
  local lines, stderr = {}, io.stderr
  io.stderr = {write = function(self, ...)
    for index = 1, select("#", ...) do lines[#lines + 1] = tostring((select(index, ...))) end
    return self
  end}
  local ok, status = pcall(meter.main, {"dir", "key", "--runs", "11"})
  io.stderr = stderr
  assert_true(ok, tostring(status))
  assert_equal(status, 2, "wrong arguments")
  assert_true(table.concat(lines):find("usage: ", 1, true) ~= nil, "the usage line: " .. table.concat(lines))
  assert_true(table.concat(lines):find("--runs", 1, true) ~= nil, "which names --runs")
end)

-- A result line of the given RMS-making mean squares (left and right),
-- bands, peak, peak before the limiter and tail fields
local function result_line(slot, peak, left, right, band, before, tail)
  local bands = {}
  for index = 1, 8 do bands[index] = tostring(band) end
  return table.concat({slot, peak, left, right, table.concat(bands, " "), before, tail or "0 0 0"}, " ")
end

test("several runs of a scene make one result: mean squares averaged, the lowest and highest run, the loudest peak, any run's marks", function()
  local meter = tool("meter")
  local runs = {
    meter.parse_result(result_line(2, 0.25, 0.01, 0.01, 0.001, 0.5)),
    meter.parse_result(result_line(2, 0.5, 0.001, 0.001, 0.003, 0.97)),
    meter.parse_result(result_line(2, 0.3, 0.004, 0.004, 0.002, 0.6, "1 0.05 0.001")),
  }
  local result = meter.aggregate(runs)
  assert_equal(result.slot, 2)
  assert_equal(result.runs, 3)
  assert_true(math.abs(result.left - 0.005) < 1e-12, "the left's mean square: " .. result.left)
  assert_true(math.abs(result.right - 0.005) < 1e-12)
  assert_true(math.abs(result.bands[1] - 0.002) < 1e-12, "each band's mean square: " .. result.bands[1])
  assert_true(math.abs(result.low - 0.001) < 1e-12, "the quietest run's mean square: " .. result.low)
  assert_true(math.abs(result.high - 0.01) < 1e-12, "the loudest run's")
  assert_equal(result.peak, 0.5, "the highest peak")
  assert_equal(result.before_limiter, 0.97, "the highest input to the limiter")
  assert_true(math.abs(result.tail - 0.05) < 1e-12, "a tail from any run")
  local row = meter.spread_row(result, "second", {steps = true})
  -- 0.005 is -23.0 dBFS; 0.001 -30.0; 0.01 -20.0; the peak 0.5 -6.0
  for _, text in ipairs({"second", "-23.0", "-30.0", "-20.0", "-6.0", "limited", "tail -26", "steps"}) do
    assert_true(row:find(text, 1, true) ~= nil, text .. " in: " .. row)
  end
  local header = meter.spread_header()
  for _, text in ipairs({"rms", "low", "high", "peak", "8k"}) do
    assert_true(header:find(text, 1, true) ~= nil, text .. " in: " .. header)
  end
  local quiet = meter.aggregate({meter.parse_result(result_line(1, 0.25, 0.01, 0.01, 0.001, 0.5)),
    meter.parse_result(result_line(1, 0.25, 0.01, 0.01, 0.001, 0.5))})
  local plain = meter.spread_row(quiet, "first")
  for _, text in ipairs({"limited", "tail", "steps"}) do
    assert_true(plain:find(text, 1, true) == nil, "no " .. text .. " in: " .. plain)
  end
end)

-- meter.main over the built fixture with the engine run stubbed (never
-- sclang): measured(run) gives each run's results by slot; the output
-- written with io.write, the status and the runs made
local function main_with_runs(args, measured)
  local meter = tool("meter")
  local out, measure, write, runs = {}, meter.measure, io.write, 0
  meter.measure = function()
    runs = runs + 1
    return measured(runs)
  end
  io.write = function(...)
    for index = 1, select("#", ...) do out[#out + 1] = tostring((select(index, ...))) end
  end
  local ok, status = pcall(meter.main, args)
  meter.measure, io.write = measure, write
  assert_true(ok, tostring(status))
  return table.concat(out), status, runs
end

local function fixture_results(scale)
  local results = {}
  for slot = 1, 4 do results[slot] = tool("meter").parse_result(result_line(slot, 0.3, 0.01 * scale, 0.01 * scale, 0.001, 0.5)) end
  return results
end

test("one run prints today's table: the header and a row a scene", function()
  local meter = tool("meter")
  local text, status, runs = main_with_runs({built(), "probe"}, function() return fixture_results(1) end)
  assert_equal(status, 0)
  assert_equal(runs, 1, "one engine run")
  -- the whole text: the first line, the header, a row a scene in slot order
  local port = os.getenv("STRATA_SC_PORT")
  if not port or port == "" then port = tostring(meter.METER.default_port) end
  local expected = {string.format("meter: probe on the high tier, 4 scenes, 20 s each, scsynth on port %s", port), meter.header()}
  local names = {"first", "second", "third", "fourth"}
  for slot = 1, 4 do expected[#expected + 1] = meter.row(fixture_results(1)[slot], names[slot], {steps = false}) end
  assert_equal(text, table.concat(expected, "\n") .. "\n")
end)

test("three runs print each scene's mean with its lowest and highest run", function()
  local meter = tool("meter")
  local scales = {1, 0.1, 0.4}
  local text, status, runs = main_with_runs({built(), "probe", "--runs", "3"}, function(run) return fixture_results(scales[run]) end)
  assert_equal(status, 0)
  assert_equal(runs, 3, "three engine runs")
  assert_true(text:find("3 runs", 1, true) ~= nil, "the first line says how many: " .. text)
  assert_true(text:find("\n" .. meter.spread_header() .. "\n", 1, true) ~= nil, "the spread header: " .. text)
  -- mean square 0.005 (-23.0), lowest 0.001 (-30.0), highest 0.01 (-20.0)
  assert_true(text:find("first%s+%-10%.5%s+%-23%.0%s+%-30%.0%s+%-20%.0") ~= nil, "scene 1's row: " .. text)
end)

test("a scene whose patterns played in the recall's second carries a steps mark", function()
  local meter = tool("meter")
  local result = meter.parse_result("1 0.5 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.01 0.5")
  assert_true(meter.row(result, "first", {steps = true}):find("steps", 1, true) ~= nil, "the mark")
  assert_true(meter.row(result, "first", {steps = false}):find("steps", 1, true) == nil, "none without")
  assert_true(meter.row(result, "first"):find("steps", 1, true) == nil, "none without marks")
end)

end
