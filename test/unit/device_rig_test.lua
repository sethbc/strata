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
  local state=reverb_chunk("CASE_STATE")
  assert(compile(prefix..state..'assert(S.lib.data_files.write(folder.."/state.data",m))'))()
  params:write(folder.."/original.pset")
  assert(compile(reverb_chunk("CPU_SETUP")))()
  assert(compile(reverb_chunk("POOL_SETUP")))()
  params:set("v1_freq",330); params:read(folder.."/original.pset")
  assert(compile(prefix..reverb_chunk("CASE_META_RESTORE")..
    'for i,voice in ipairs(m.voices) do if voice.active~=S.voices[i].active then toggle_voice(i) end end'))()
  assert_equal(S.current_scene,0,"the fresh scene index remains valid")
  redraw()
  local original=assert(S.lib.data_files.read(folder.."/state.data"))
  h.assert_near(params:get("v1_freq"),original.saved.v1_freq,1e-8)
  assert_equal(S.lib.matrix.home(1),"v1_grain_size")
  assert_equal(S.lib.voice_presets.loaded_name(1),"original")
  assert_equal(rig.running(),"1000000")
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
  local exported = {}
  screen.export_screenshot = function(name) exported[#exported + 1] = name end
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
