-- test/unit/device_rig_test.lua
-- The device rig (test/device/): its Python logic (test/device/tests.py:
-- the WAV measures, the screenshot comparison, the result file, the console
-- scan, the start-up checks' parsing) run here on fixtures, and its Lua
-- driver (test/device/driver.lua) run against the stubs. No test reaches a
-- device. See docs/notes/test-harness/device-rig.md.
-- Run alone: lua test/run.lua device_rig

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local load_strata, finish_startup, shell_quote = h.load_strata, h.finish_startup, h.shell_quote

local function command_output(command)
  local pipe = assert(io.popen(command))
  local output = pipe:read("*a")
  pipe:close()
  return output
end

local repo = command_output("cd " .. shell_quote(h.repo_root) .. " && pwd"):gsub("%s+$", "")

test("device rig: the Python logic's tests pass on their fixtures (test/device/tests.py)", function()
  local python = command_output("command -v python3 2>/dev/null"):gsub("%s+$", "")
  assert_true(python:sub(1, 1) == "/", "the device rig's tests need python3 on PATH")
  local output = command_output("cd " .. shell_quote(repo) .. " && python3 -B test/device/tests.py 2>&1; echo \"exit=$?\"")
  assert_true(output:find("\nOK") ~= nil and output:find("exit=0", 1, true) ~= nil,
    "test/device/tests.py failed:\n" .. output)
end)

-- The driver as matron runs it: a chunk returning its table, which it
-- also keeps as the global rig
local function load_driver()
  local chunk = assert(loadfile(repo .. "/test/device/driver.lua"))
  return chunk()
end

test("device rig: a preset undo compares against the playing voice at its load key", function()
  local c = load_strata()
  finish_startup(c)
  local rig = load_driver()
  assert(loadfile(repo .. "/test/device/voice_preset.lua"))()
  local probe, S = rig.preset_probe, rig.state()
  probe.prepare(440, false)
  assert_true(S.lib.voice_presets.save(1, 4, "P123456"))
  probe.prepare(220, true)
  assert_equal(probe.list(4), "04 P123456")
  local early = probe.snapshot()
  math.randomseed(138)
  for _ = 1, 30 do c.clock.run_for(0.1); S.drift_metro.event() end
  local at_key = probe.snapshot()
  assert_true(math.abs(early.sound.values.grain_pitch - at_key.sound.values.grain_pitch) > 1e-8)
  local loaded = probe.apply(false)
  assert_true(loaded.pre_load ~= nil, "the K3 callback retained its complete starting sound")
  assert_equal(loaded.pre_load.sound.values.grain_pitch, at_key.sound.values.grain_pitch)
  c.clock.run_for(1.9)
  local undone = probe.apply(true)
  assert_equal(undone.state.name, at_key.name)
  for name, value in pairs(at_key.sound.values) do h.assert_near(undone.state.sound.values[name], value, 1e-8) end
end)

-- Exercise the actual chunks the section 16 collectors send to matron.
local function reverb_chunk(name)
  local command = "cd " .. shell_quote(repo .. "/test/device") .. " && python3 -B -c "
  return command_output(command .. shell_quote("import section16; print(section16." .. name .. ")"))
end

test("device rig: the reverb cost case uses real params and matrix destinations", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local compile = loadstring or load
  assert(compile(reverb_chunk("CPU_SETUP")))()
  assert(compile(reverb_chunk("POOL_SETUP")))()
  for v=1,h.voice_count() do
    assert_equal(params:string("v"..v.."_type"), "karplus")
    assert_equal(params:get("v"..v.."_grain_size"), 0.5)
  end
  assert_equal(rig.state().lib.matrix.home(6), "v6_grain_pitch")
  assert_equal(rig.state().matrix[16].source, "env2")
end)

-- #1793: norns' xrun counter outlives a script load, which runs the
-- script's cleanup and then cancels every clock, the window's with it
test("device rig: the reverb CPU window puts norns' xrun counter back from the script's cleanup", function()
  local context = load_strata()
  finish_startup(context)
  load_driver()
  local saved_norns, saved_open, strata_cleanup = rawget(_G, "_norns"), io.open, cleanup
  local function counter() return 0 end
  local cleaned = 0
  local function script_cleanup() cleaned = cleaned + 1 end
  _G._norns = {audio_get_xrun_count = counter, audio_get_cpu_load = function() return 10 end}
  cleanup = script_cleanup
  local files = {["/proc/uptime"] = "100.0 50.0", ["/proc/4242/stat"] = "4242 (scsynth) S " .. string.rep("1 ", 50)}
  io.open = function(path, mode)
    local text = files[path]
    if text then return {read = function() return text end, close = function() end} end
    return saved_open(path, mode)
  end
  local ok, err = pcall(function()
    local running = {}
    for id in pairs(clock.threads) do running[id] = true end
    local window = assert(loadfile(repo .. "/test/device/reverb-cpu.lua"))()
    window(4242, 100, 5, true, "rig-cpu ")
    assert_true(_norns.audio_get_xrun_count ~= counter, "the window reads the counter's other readers")
    cleanup()  -- Script.clear's call at a script load, which then cancels every clock
    for id in pairs(clock.threads) do
      if not running[id] then clock.cancel(id) end
    end
    assert_true(_norns.audio_get_xrun_count == counter, "the counter put back")
    assert_equal(cleaned, 1)
    assert_true(cleanup == script_cleanup, "the script's own cleanup back in place")
    -- a window that runs to its end unhooks the cleanup as it puts the counter back
    window = assert(loadfile(repo .. "/test/device/reverb-cpu.lua"))()
    rig.reverb_cpu_window = nil
    window(4242, 100, 3, true, "rig-cpu ")
    assert_true(cleanup ~= script_cleanup, "the window's hook in place while it runs")
    clock.run_for(10)
    assert_true(rig.reverb_cpu_window == nil, "the window ended")
    assert_true(_norns.audio_get_xrun_count == counter, "the counter put back at the end")
    assert_true(cleanup == script_cleanup, "the hook gone at the end")
    assert_equal(cleaned, 1)
  end)
  io.open, _G._norns, cleanup = saved_open, saved_norns, strata_cleanup
  assert(ok, err)
end)

test("device rig: temporary reverb PSET retains live values, routing, and the current voice identity", function()
  local context=load_strata()
  finish_startup(context)
  local rig=load_driver()
  local compile=loadstring or load
  local S=rig.state()
  local folder=context.data_dir.."strata"
  local prefix="local folder="..string.format("%q",folder).."; "
  rig.stop_all(); params:set("v1_freq",220); toggle_voice(1)
  S.lib.matrix.set_home(1,"v1_grain_size")
  S.lib.voice_presets.restore_name(1,"original")
  params:set("v1_grain_pitch",1.25); params:set("v1_buf_pos",0.25)
  set_drifted_param("v1_grain_pitch",1.24); set_drifted_param("v1_buf_pos",0.26)
  local state=reverb_chunk("CASE_STATE")
  assert(compile(prefix..state..'assert(S.lib.data_files.write(folder.."/state.data",m))'))()
  params:write(folder.."/original.pset")
  assert(compile(reverb_chunk("CPU_SETUP")))()
  assert(compile(reverb_chunk("POOL_SETUP")))()
  params:set("v1_grain_pitch",2); params:set("v1_buf_pos",0.75)
  params:set("v1_freq",330); params:read(folder.."/original.pset")
  assert(compile(prefix..reverb_chunk("CASE_META_RESTORE")..
    'for i,voice in ipairs(m.voices) do if voice.active~=S.voices[i].active then toggle_voice(i) end end'))()
  assert_equal(S.current_scene,0,"the fresh scene index remains valid")
  redraw()
  local original=assert(S.lib.data_files.read(folder.."/state.data"))
  h.assert_near(params:get("v1_freq"),original.saved.v1_freq,1e-8)
  h.assert_near(params:get("v1_grain_pitch"),1.24,1e-8)
  h.assert_near(S.grain_pitch_base[1],1.25,1e-8)
  h.assert_near(S.buf_pos_base[1],0.25,1e-8)
  assert_equal(S.lib.matrix.home(1),"v1_grain_size")
  assert_equal(S.lib.voice_presets.loaded_name(1),"original")
  assert_equal(rig.running(),"1000000")
end)

test("device rig: a failed readback puts back the scene marker and retains the original PSET", function()
  local context=load_strata()
  finish_startup(context)
  local rig=load_driver()
  local S=rig.state()
  local folder=context.data_dir.."strata"
  local compile=loadstring or load
  local prefix="local folder="..string.format("%q",folder).."; "
  local before=S.scene_file.pset
  assert(compile(prefix..reverb_chunk("CASE_STATE")..'assert(S.lib.data_files.write(folder.."/state.data",m))'))()
  params:write(folder.."/original.pset")
  local write=params.write
  params.write=function(self,path,...)
    write(self,path,...)
    if path==folder.."/readback.pset" then assert(os.remove(folder.."/readback.gestures.data")) end
  end
  local probe=[[
import sys
from unittest.mock import Mock,patch
import section16
with patch.object(section16,"lua_action",side_effect=lambda rig,body: print(body)), patch.object(section16.time,"sleep"), patch.object(section16,"case_files"):
    section16.restore_case_state(Mock(), sys.argv[1])
]]
  local cmd="cd "..shell_quote(repo.."/test/device").." && python3 -B -c "..shell_quote(probe).." "..shell_quote(folder)
  local ok,err=pcall(assert(compile(command_output(cmd))))
  assert_true(not ok and tostring(err):find("readback.gestures.data",1,true)~=nil, tostring(err))
  assert_equal(S.scene_file.pset,before,"a failed verification returned the original live marker")
  local f=assert(io.open(folder.."/original.pset")); f:close()
end)

test("device rig: starts preserve an active buffer take and its input", function()
  local context=load_strata()
  finish_startup(context)
  local rig=load_driver()
  local compile=loadstring or load
  local safe=assert(compile("local S=rig.state(); "..reverb_chunk("CASE_CAN_SAVE")))
  safe()
  record_buffer(1)
  assert_true(not pcall(safe), "a snapshot cannot recreate an interrupted recording")
  assert_equal(rig.state().lib.record.state(1).phase,"recording")
end)

test("device rig: standard refusal draws the selected FX row and forwards the actual mapped CC", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local compile = loadstring or load
  rig.state().performance.tier = "standard"
  local row = assert(compile("return " .. reverb_chunk("STANDARD_ROW")))()
  assert_true(row:find('"row":["freeze","--"]',1,true) ~= nil, row)
  norns.pmap.new("reverb_freeze")
  local map=norns.pmap.data.reverb_freeze
  map.echo=true
  local port=midi.vports[map.dev]
  local original=port.cc
  local chunk=string.format(reverb_chunk("FEEDBACK"), 'params:set("reverb_freeze",1)')
  local evidence=assert(compile("return " .. chunk))()
  assert_equal(params:get("reverb_freeze"),0)
  assert_true(evidence:find('"observed":true',1,true) ~= nil, evidence)
  assert_true(evidence:find('0]',1,true) ~= nil, evidence)
  assert_equal(port.cc,original)
  chunk=string.format(reverb_chunk("FEEDBACK"), 'error("interrupted")')
  assert_true(not pcall(assert(compile("return " .. chunk))))
  assert_equal(port.cc,original)
end)

test("device rig: the driver finds the script's state through redraw's upvalue", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  assert_true(rig.state() ~= nil and rig.state().voices ~= nil, "the driver finds S")
  assert_equal(rig.state(), rig.S, "and keeps it")
end)

test("device rig: the driver's report line is one line of key=value words", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local line = rig.report_line("probe", { tier = "high", voices = 7, name = "a b" })
  assert_equal(line, "rig: probe name=a_b tier=high voices=7")
end)

test("device rig: the driver starts and stops every voice and reports which run", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  rig.start_all()
  assert_equal(rig.running(), "1111111")
  rig.stop_all()
  assert_equal(rig.running(), "0000000")
end)

test("device rig: the driver mutes and unmutes every voice through the mute params", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  rig.mute_all(true)
  for voice = 1, h.voice_count() do assert_equal(params:get("v" .. voice .. "_mute"), 1, "voice " .. voice .. " muted") end
  rig.mute_all(false)
  for voice = 1, h.voice_count() do assert_equal(params:get("v" .. voice .. "_mute"), 0, "voice " .. voice .. " unmuted") end
end)

test("device rig: the driver's status line names the tier, the page, the running voices and the set", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local line = rig.status()
  assert_true(line:match("^rig: status ") ~= nil, line)
  assert_true(line:match("running=[01][01][01][01][01][01][01] ") ~= nil, line)
  assert_true(line:find("tier=", 1, true) ~= nil and line:find("page=MAIN", 1, true) ~= nil, line)
end)

test("device rig: the file offset action yields in its clock and returns the requested load (#1532)", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local fixture = context.audio_dir .. "s8-offset-96k.wav"
  local slot = rig.file_start_slot(fixture)
  local b = rig.state().buffers[slot]
  local before = b.loads_sent
  local reports = {}
  print = function(line) reports[#reports + 1] = tostring(line) end
  rig.file_offset(slot, fixture, 0, before, "test", 2)
  assert_equal(b.loads_sent, before + 1)
  assert_equal(#reports, 0, "a sent command cannot finish a trial")
  context.clock.run_for(0.03)
  if b.awaiting_zero then context.polls.fire("bufferState", context.polls.buffer_state_value(slot, b.loads_sent, 0)) end
  context.polls.fire("bufferState", context.polls.buffer_state_value(slot, b.loads_sent, 150))
  context.clock.run_for(0.05)
  assert_true(reports[#reports]:find("rig-offset-test ", 1, true) == 1)
  assert_true(reports[#reports]:find('"state":"loaded"', 1, true) ~= nil)
  rig.file_offset(slot, fixture, 75, before, "stale", 2)
  assert_true(reports[#reports]:find("rig-offset-stale ", 1, true) == 1)
  assert_true(reports[#reports]:find('"error"', 1, true) ~= nil)
  assert_equal(b.loads_sent, before + 1, "a changed slot cannot receive the second load")
end)

test("device rig: full sample settings survive the late reader and its refused interruption (#1589)", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local S = rig.state()
  local size = S.lib.samples.SAMPLES.max_files
  for i = 1, size do
    assert_true(S.lib.samples.store_file(context.audio_dir .. i .. ".wav", {tempo = 60 + i % 150}))
  end
  local disk = S.lib.scenes.scene_data_dir .. "samples.data"
  context.clock.run_for(0.15)
  local prior = h.file_text(disk)
  local path = context.audio_dir .. "late-reader-signal.wav"
  local before = S.buffer_polls.state.callback
  for _, kind in ipairs({"loaded", "gap"}) do
    local ok = pcall(assert(loadfile(repo .. "/test/device/late_start.lua")), "token", kind, path, {})
    if S.buffers[8].loads_sent > 0 then
      context.polls.fire("bufferState", context.polls.buffer_state_value(8, S.buffers[8].loads_sent, 2))
      if rig.late_reader then rig.late_reader.stop() end
      clear_buffer(8)
    end
    context.clock.run_for(0.15)
    assert_equal(h.file_text(disk), prior, "oldest settings survived the attempted bind")
    assert_true(not ok and not S.lib.samples.is_bound(8), "reject before binding")
    assert_true(S.buffer_polls.state.callback == before and not rig.late_reader, "refusal installed no observer")
  end
  load_buffer(1, context.audio_dir .. "1.wav")
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, S.buffers[1].loads_sent, 4))
  assert_equal(S.lib.samples.tempo(1), 61, "oldest entry survived in memory")
end)

test("device rig: a late reader fits the last free record and restores a completed or interrupted bind", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local S = rig.state()
  for i = 1, S.lib.samples.SAMPLES.max_files - 1 do
    assert_true(S.lib.samples.store_file(context.audio_dir .. i .. ".wav", {tempo = 60 + i % 150}))
  end
  context.clock.run_for(0.15)
  local disk = S.lib.scenes.scene_data_dir .. "samples.data"
  local before = h.file_text(disk)
  local path = context.audio_dir .. "late-reader-signal.wav"
  local reader = assert(loadfile(repo .. "/test/device/late_start.lua"))
  for _, complete in ipairs({false, true}) do
    assert_true(rig.late_reader_slot(path, true), "one available entry")
    reader("token", "loaded", path, {})
    if complete then
      context.polls.fire("bufferState", context.polls.buffer_state_value(8, S.buffers[8].loads_sent, 2))
      assert_true(S.lib.samples.is_bound(8))
      assert_true(rig.late_reader_slot(path, false), "gap reload reuses its own entry")
    end
    rig.late_reader.stop()
    rig.late_reader = nil
    clear_buffer(8)
    assert_true(rig.release_file_start_samples(path))
    context.clock.run_for(0.15)
    assert_equal(h.file_text(disk), before)
    assert_true(rig.late_reader_slot(path, true))
  end
end)

test("device rig: a full sample registry cannot lose a file to the file-start step (#1453)", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local S = rig.state()
  local source = context.audio_dir .. "s8-offset-96k.wav"
  for i = 1, S.lib.samples.SAMPLES.max_files do
    assert_true(S.lib.samples.store_file(context.audio_dir .. i .. ".wav", {tempo = 80}))
  end
  context.clock.run_for(0.12)
  local path = S.lib.scenes.scene_data_dir .. "samples.data"
  local before = h.file_text(path)
  local slot = rig.file_start_slot(source)
  if slot then
    load_buffer(slot, source)
    context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent, 150))
    clear_buffer(slot)
  end
  context.clock.run_for(0.12)
  assert_true(h.file_text(path) == before, "all 256 saved records, including the oldest, survive byte for byte")
  assert_equal(slot, nil, "a full registry is left alone")
  load_buffer(8, context.audio_dir .. "1.wav")
  context.polls.fire("bufferState", context.polls.buffer_state_value(8, S.buffers[8].loads_sent, 4))
  assert_equal(S.lib.samples.tempo(8), 80, "the oldest tempo is still in memory")
end)

test("device rig: the file-start slot can be reused after either offset without changing saved settings (#1453)", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local S = rig.state()
  local fixture = context.audio_dir .. "s8-offset-96k.wav"
  local saved = context.audio_dir .. "kept.wav"
  assert_true(S.lib.samples.store_file(saved, {tempo = 97}))
  context.clock.run_for(0.12)
  local disk = S.lib.scenes.scene_data_dir .. "samples.data"
  local before = h.file_text(disk)
  for _, offsets in ipairs({{0}, {0, 75}}) do
    local slot = rig.file_start_slot(fixture)
    assert_true(slot ~= nil)
    for _, offset in ipairs(offsets) do
      load_buffer(slot, fixture, offset)
      local function report(seconds)
        context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent, seconds))
      end
      if S.buffers[slot].awaiting_zero then report(0) end
      report(150)
      assert_true(S.lib.samples.is_bound(slot))
    end
    clear_buffer(slot)
    assert_true(rig.release_file_start_samples(fixture))
    assert_equal(rig.file_start_slot(fixture), slot)
    context.clock.run_for(0.12)
    assert_true(h.file_text(disk) == before, "stored samples remain byte-identical")
  end
end)

test("device rig: the sample file stays absent past the debounce after file-start restoration (#1453)", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local S = rig.state()
  local fixture = context.audio_dir .. "s8-offset-96k.wav"
  local slot = rig.file_start_slot(fixture)
  local original = S.lib.scenes.scene_data_dir .. "samples.data"
  assert_true(io.open(original, "r") == nil)
  load_buffer(slot, fixture)
  context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent, 150))
  local acknowledged = false
  local function restore_after_receipt()
    os.remove(original) -- the host puts the confirmed absent file back on receipt
    acknowledged = true
  end
  rig.say = function(_, state)
    assert_equal(state.slot, "empty"); assert_equal(state.samples, "true")
    restore_after_receipt()
  end
  rig.finish_file_start(slot, fixture)
  context.clock.run_for(0.6)
  assert_true(acknowledged)
  local later = io.open(original, "r")
  if later then later:close() end
  assert_true(later == nil, "a late sample writer recreated the absent original")
end)

test("device rig: restoring the SETUP field also restores its status-area scroll (#1457)", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local S = rig.state()
  S.performance.tier = "high"
  assert_true(rig.goto_page("SETUP"))
  assert_true(rig.setup_goto("buffer length"))
  enc(2, 100)
  local before = rig.encode_json(rig.drawing("SETUP", "restore").texts)
  local cursor = S.setup_cursor
  local view = rig.setup_position()
  assert_true(rig.setup_goto("buffer length"))
  assert_true(before ~= rig.encode_json(rig.drawing("SETUP", "restore").texts))
  assert_true(rig.restore_setup_position(view.page, view.label, view.tail))
  assert_equal(rig.encode_json(rig.drawing("SETUP", "restore").texts), before, "exact status rows and page hints")
  assert_equal(S.setup_cursor, cursor, "exact selected field")
end)

test("device rig: the driver presses keys with K1 held for ALT and turns encoders through the script's handlers", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local S = rig.state()
  local before = S.ui_page
  rig.turn(1, 1)
  assert_true(S.ui_page ~= before, "E1 moves the page")
  rig.turn(1, -1)
  assert_equal(S.ui_page, before)
  local pressed = {}
  local real_key = key
  key = function(n, z) table.insert(pressed, n .. ":" .. z); return real_key(n, z) end
  rig.alt_press(3)
  key = real_key
  assert_equal(table.concat(pressed, " "), "1:1 3:1 3:0 1:0")
end)
test("device rig: the driver's scene line names the scene playing, the fade, the tour and the patterns", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local line = rig.scene()
  assert_true(line:find("scene=0", 1, true) ~= nil, line)
  assert_true(line:find("tour=false", 1, true) ~= nil and line:find("patterns=false", 1, true) ~= nil, line)
  assert_true(line:find("fading=false", 1, true) ~= nil, line)
end)

test("device rig: the driver's flash line names the header's and the hints' texts", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  header_flash("tempo 130")
  local line = rig.flash()
  assert_true(line:find("header=tempo_130", 1, true) ~= nil, line)
end)
test("device rig: the driver goes to a page with E1, a SETUP row and a SCENES cursor place with E2", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  rig.goto_page("SETUP")
  assert_equal(rig.page(), "SETUP")
  rig.setup_goto("factory sets")
  local S = rig.state()
  assert_equal(S.lib.pages_setup.setup_rows()[S.setup_cursor].label, "factory sets")
  rig.goto_page("SCENES")
  assert_equal(rig.page(), "SCENES")
  rig.scenes_goto(17)
  assert_equal(S.cursors.scene, 17)
  rig.scenes_goto_field("scene_sequencer_enabled")
  assert_equal(S.constants.SCENES_FIELDS[S.cursors.scene - S.constants.NUM_SCENES], "scene_sequencer_enabled")
  rig.goto_page("MAIN")
  assert_equal(rig.page(), "MAIN")
end)

test("device rig: the driver records one redraw's texts, rects and lines as the stubs' screen records them", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local drawing = rig.drawing("MAIN", "device")
  assert_equal(drawing.page, "MAIN")
  assert_equal(drawing.width, 128)
  local screen = context.screen
  assert_equal(#drawing.texts, #screen.texts)
  assert_equal(#drawing.rects, #screen.rects)
  assert_equal(#drawing.lines, #screen.lines)
  for index, text in ipairs(screen.texts) do
    local got = drawing.texts[index]
    assert_equal(table.concat({got.text, got.x, got.y, got.align, got.level}, " "),
      table.concat({text.text, text.x, text.y, text.align, text.level}, " "))
  end
  for index, rect in ipairs(screen.rects) do
    assert_equal(tostring(drawing.rects[index].filled), tostring(rect.filled))
  end
  assert_equal(rig.encode_json({a = 1, b = {1, 2}}), '{"a":1,"b":[1,2]}')
  -- the call log: the frame's calls in order from its clear, each with its arguments
  assert_equal(drawing.calls[1][1], "clear")
  local counted = {}
  for _, call in ipairs(drawing.calls) do counted[call[1]] = (counted[call[1]] or 0) + 1 end
  assert_equal(counted.text or 0, #screen.texts - (counted.text_right or 0) - (counted.text_center or 0))
  assert_equal(counted.rect or 0, #screen.rects)
  for _, call in ipairs(drawing.calls) do
    if call[1] == "rect" then assert_equal(#call, 5) end
  end
end)

test("device rig: a capture writes the frame's calls beside its screenshot, and a marked one paints a box the calls lack", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local exported, queued = {}, false
  local update, extents = screen.update, screen.text_extents
  screen.update = function(...) queued = true; return update(...) end
  screen.text_extents = function(text) queued = false; return extents(text) end
  screen.export_screenshot = function(name)
    assert_true(not queued, "screenshot read the surface before its queued drawing finished")
    exported[#exported + 1] = name
  end
  local folder = h.data_root .. "device-rig-capture/"
  os.execute("mkdir -p " .. shell_quote(folder))
  norns.state.data = folder
  local line = rig.capture("rig-a", "plain")
  assert_true(line:find("^rig: capture ") ~= nil, line)
  assert_equal(exported[1], "rig-a")
  local file = assert(io.open(folder .. "rig-a.json"))
  local text = file:read("*a")
  file:close()
  assert_true(text:find('"page":"MAIN"', 1, true) ~= nil and text:find('"state":"plain"', 1, true) ~= nil, text:sub(1, 200))
  local drawn = #context.screen.rects
  rig.capture("rig-b", "marked", true)
  assert_equal(table.concat(exported, " "), "rig-a rig-b-before rig-b")
  screen.update, screen.text_extents = update, extents
  assert_equal(#context.screen.rects, drawn + 1, "the mark is painted after the recorded frame")
  local mark = context.screen.rects[#context.screen.rects]
  assert_equal(table.concat({mark.x, mark.y, mark.w, mark.h, tostring(mark.filled)}, " "), "100 52 6 4 true")
  norns.state.data = nil
  screen.export_screenshot = nil
end)

test("device rig: the driver's gap watch reports the longest wait between its clock's wakes", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local printed = {}
  local real_print = print
  print = function(line) printed[#printed + 1] = line end
  rig.watch_gaps(0.5)
  context.clock.run_for(1.0)
  print = real_print
  local line
  for _, text in ipairs(printed) do if text:find("^rig: gaps ") then line = text end end
  assert_true(line ~= nil, table.concat(printed, "\n"))
  local wakes, longest = line:match("wakes=(%d+)"), line:match("max_ms=([%d.]+)")
  assert_true(tonumber(wakes) and tonumber(wakes) > 10, line)
  assert_true(tonumber(longest) and tonumber(longest) < 50, line)
end)

test("device rig: the driver moves BUFFER's cursor to a buffer with E2", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  rig.goto_page("BUFFER")
  rig.buffer_goto(8)
  assert_equal(rig.state().buffer_page.slot, 8)
  rig.buffer_goto(3)
  assert_equal(rig.state().buffer_page.slot, 3)
end)

test("device rig: the driver watches the header and hint flashes a frame at a time and reports each change once", function()
  local context = load_strata()
  finish_startup(context)
  local rig = load_driver()
  local printed = {}
  local real_print = print
  print = function(line) printed[#printed + 1] = line end
  rig.watch_flash(1.0)
  context.clock.run_for(0.1)
  header_flash("saving buf 8")
  context.clock.run_for(0.2)
  header_flash("saved buf 8")
  context.clock.run_for(1.0)
  print = real_print
  local line = printed[#printed]
  assert_true(line ~= nil and line:find("^rig: flashes ") ~= nil, tostring(line))
  local saving, saved = line:find("saving_buf_8", 1, true), line:find("saved_buf_8", 1, true)
  assert_true(saving ~= nil and saved ~= nil and saving < saved, line)
end)
end
