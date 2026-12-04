-- Real Strata gestures on each stub controller. Technique 5's collector
-- separately exercises the norns vports; these tests use no device.
return function(h)
local function exercise(cols, rows, kind, fault)
  local context = h.load_strata()
  h.finish_startup(context)
  local driver = dofile(h.repo_root .. "/test/device/driver.lua")
  local S = driver.state()
  local gestures = dofile(h.repo_root .. "/test/device/vport_gestures.lua")
  local port = 2
  local dev = kind == "grid" and context.grid.plug(port, cols, rows) or context.arc.plug(port)
  local marks, cleanups = {}, {}
  local probe = {kind = kind, port = port, cols = cols, rows = rows}
  function probe.sleep(seconds) context.clock.run_for(seconds) end
  function probe.defer(fn) cleanups[#cleanups + 1] = fn end
  function probe.event(a, b, c)
    if kind == "arc" then
      if a == "delta" then context.arc.turn(port, b, c) else context.arc.push(port, b, c) end
    elseif fault == "release" and c == 0 then
      fault = nil
    else
      context.grid.press(port, a, b, c)
    end
  end
  function probe.mark(name, fields)
    local frame = {}
    for y = 1, rows do
      local line = {}
      for x = 1, cols do
        local value
        if kind == "arc" then value = dev:get_led(y, x) else value = dev:get_led(x, y) end
        line[x] = string.format("%x", value)
      end
      frame[y] = table.concat(line)
    end
    marks[name] = fields
    if fault == "interrupt" and name == "hold_open" then error("simulated link loss") end
    local seq = dev.refresh_count
    if fault == "stale" and name == "tap_on" then seq = 0 end
    return {frame = frame, seq = seq, time = util.time()}
  end
  local position, faders = 13, S.param_page
  S.pattern_position = position
  if fault == "undo" then S.undo = {voice = 2, marker = "keep"} end
  local before = {}
  for i=1,16 do before[i] = S.patterns[2][i] end
  local active, page, density = driver.running(), driver.page(), params:get("master_density")
  local ran, problem = pcall(gestures.run, probe)
  if kind == "grid" then context.grid.unplug(port) else context.arc.unplug(port) end
  for i=#cleanups,1,-1 do cleanups[i]() end
  h.assert_equal(S.pattern_position, position, "position restored")
  h.assert_equal(S.param_page, faders, "fader page restored")
  if fault == "undo" then h.assert_equal(S.undo and S.undo.marker, "keep") end
  h.assert_equal(driver.running(), active)
  h.assert_equal(driver.page(), page)
  h.assert_equal(params:get("master_density"), density)
  h.assert_true(not S.pattern_playing, "transport restored")
  h.assert_true(not S.lib.pages_seq.step_editor(), "held editor ended")
  h.assert_true(not S.lib.loop_roll.loop(2) and not S.lib.loop_roll.rolling(2))
  for i=1,16 do h.assert_equal(S.patterns[2][i], before[i]) end
  return ran, problem, marks
end

for _, size in ipairs({{16,16}, {16,8}, {8,16}, {8,8}}) do
  h.test("device vport gestures on grid " .. size[1] .. "x" .. size[2], function()
    local ok, why, marks = exercise(size[1], size[2], "grid")
    h.assert_true(ok, tostring(why))
    h.assert_equal(marks.withheld_release.level, 0)
    h.assert_equal(marks.tap_on.level, 15)
    h.assert_equal(marks.hold_open.editor_step, 3)
    h.assert_equal(marks.loop_on.lo, 3)
    h.assert_equal(marks.roll_drop_first.rate, 2)
    if size[1] == 8 and size[2] == 8 then h.assert_equal(marks.right_tap_on.step, 11) end
  end)
end
h.test("device vport gesture proof catches a release lost in the good take", function()
  local ok, why = exercise(16,8,"grid","release")
  h.assert_true(not ok and tostring(why):find("tap_on", 1, true), tostring(why))
end)
h.test("device vport gesture proof rejects a stale refresh with the expected tap pixels", function()
  local ok, why = exercise(16,8,"grid","stale")
  h.assert_true(not ok and tostring(why):find("stale", 1, true), tostring(why))
end)
h.test("device vport gesture cleanup survives a disconnect with the editor open", function()
  local ok, why = exercise(8,8,"grid","interrupt")
  h.assert_true(not ok and tostring(why):find("simulated link loss", 1, true), tostring(why))
end)
h.test("device vport gestures preserve an available undo", function()
  local ok, why, marks = exercise(16, 8, "grid", "undo")
  h.assert_true(not ok and tostring(why):find("idle isolated script", 1, true), tostring(why))
  h.assert_true(next(marks) == nil)
end)
h.test("device vport gestures compare arc endpoints and discrete press/release", function()
  local ok, why, marks = exercise(64,4,"arc")
  h.assert_true(ok, tostring(why))
  h.assert_equal(marks.arc_max.density, 2)
  h.assert_equal(marks.arc_min.density, 0.1)
  h.assert_true(marks.voice_before.active ~= marks.voice_press.active)
  h.assert_true(marks.seq_release.playing)
end)
end
