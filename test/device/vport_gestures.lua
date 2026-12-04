-- Technique 5. The driver supplies a norns input port and the last complete
-- frame from its refresh callback. All musical observations come from Strata.
local M = {}
local function check(ok, label)
  assert(ok, "vport gesture: " .. label)
end

local function pixel(snap, x, y)
  return tonumber(snap.frame[y]:sub(x, x), 16)
end

local function setup(p, S)
  check(not S.pattern_playing and not S.scene_sequencer_enabled and
    not S.lib.quantize.waiting("patterns") and not S.lib.ui_modal.top() and not S.alt_held and not S.undo,
    "requires an idle isolated script")
  for v = 1, S.constants.NUM_VOICES do
    local _, order_on = S.lib.pattern_letters.order(v)
    check(not order_on and not S.lib.pattern_letters.waiting(v), "pattern order or letter pending")
  end
  local page, selected, picked = rig.page(), S.selected_voice, S.grid_voice_select
  local fader_page, next_step = S.param_page, S.pattern_position
  local active = {}
  for v = 1, S.constants.NUM_VOICES do active[v] = S.voices[v].active end
  p.defer(function()
    if S.pattern_playing then pattern_clock_stop() end
    for v, was in ipairs(active) do
      if S.voices[v].active ~= was then toggle_voice(v) end
      check(S.voices[v].active == was, "restore voice " .. v)
    end
    S.selected_voice, S.grid_voice_select = selected, picked
    S.param_page, S.pattern_position = fader_page, next_step
    check(rig.goto_page(page), "restore page " .. page)
    request_redraw()
  end)
  local function param(id, value)
    local before = params:get(id)
    if before == value then return end
    p.defer(function()
      params:set(id, before)
      check(params:get(id) == before, "restore " .. id)
    end)
    params:set(id, value)
  end
  param("seq_chain", 0)
  param("quantize_actions", 1)
  return param
end

local function grid_run(p, S, param, mark_frame)
  local voice, grid = 2, S.lib.grid_core
  local small, vertical = p.cols == 8 and p.rows == 8, p.cols == 8 and p.rows == 16
  local function xy(col, row)
    if vertical then return row, col end
    return col, row
  end
  local function press(col, row, z)
    local x, y = xy(col, row)
    p.event(x, y, z)
  end
  local function tap(col, row)
    press(col, row, 1)
    press(col, row, 0)
  end
  local loop = S.lib.loop_roll
  check(not loop.loop(voice) and not loop.armed(voice) and not loop.rolling(voice), "busy loop/roll")
  param("v2_seq_length", 16)
  param("v2_seq_gate", 1) -- accent, so enabling a hit cannot create a move-lane value
  local seq = S.lib.sequencer
  local saved = {}
  for _, step in ipairs({1,3,5,7,8,11}) do saved[step] = S.patterns[voice][step] end
  p.defer(function()
    if S.pattern_playing then pattern_clock_stop() end
    for step, level in pairs(saved) do
      seq.set_level(voice, step, level)
      check(S.patterns[voice][step] == level, "restore step " .. step)
    end
  end)
  for _, step in ipairs({1,7,8}) do seq.set_level(voice, step, 15) end
  for _, step in ipairs({3,5,11}) do seq.set_level(voice, step, 0) end
  local x, y = xy(3, voice)
  local function tap_mark(label, step, expected)
    local level = S.patterns[voice][step]
    local mark = mark_frame(label, {x=x, y=y, step=step, level=level})
    local light = pixel(mark, x, y)
    check(level == expected and (expected == 0 and light <= 1 or light == expected), label)
    return mark
  end
  local function chooser(page, row, observe)
    press(1, 8, 1)
    p.sleep(0.60)
    if observe then
      local snap = mark_frame("chooser", {half=grid.half(p.port)})
      check(pixel(snap, 1, 1) == 15 and pixel(snap, 1, 2) == 4, "chooser")
    end
    tap(page, row)
    press(1, 8, 0)
  end

  press(3, voice, 1)
  -- Negative control: omit the up event. The release oracle would require
  -- a level of 15 here. The real level and light must both reject it.
  p.sleep(0.05)
  tap_mark("withheld_release", 3, 0)
  press(3, voice, 0)
  local on = tap_mark("tap_on", 3, 15)
  tap(3, voice)
  local off = tap_mark("tap_off", 3, 0)
  if vertical then check(pixel(on, 3, 2) == pixel(off, 3, 2), "vertical neighbor changed") end
  if small then
    chooser(1, 2, true)
    local half = grid.half(p.port)
    local snap = mark_frame("half_right", {half=half})
    check(half == 2 and pixel(snap, 1, 8) > 0, "half_right")
    tap(3, voice)
    tap_mark("right_tap_on", 11, 15)
    tap(3, voice)
    tap_mark("right_tap_off", 11, 0)
    chooser(1, 1)
  end
  press(3, voice, 1)
  p.sleep(0.40)
  local function editor(label, expected)
    local item = S.lib.pages_seq.step_editor()
    local step = item and item.step or 0
    local level = S.patterns[voice][3]
    mark_frame(label, {editor_step=step, level=level})
    check(step == expected and level == 0 and
      (not item or item.port == p.port and item.voice == voice), label)
  end
  editor("hold_open", 3)
  press(3, voice, 0)
  editor("hold_closed", 0)

  -- Observe an actual voice hit from this transport, before the first roll.
  local hits = 0
  local hook = {name="rig proof5 hit", hit=function(v, info)
    if v == voice and info.source == "step" then hits = hits + 1 end
  end}
  p.defer(function()
    for i, rec in ipairs(S.registry.voice_hit) do
      if rec == hook then table.remove(S.registry.voice_hit, i) break end
    end
  end)
  S.register_voice_hit(hook)
  if not S.voices[voice].active then toggle_voice(voice) end
  pattern_clock_start()
  for _ = 1, 50 do
    if hits > 0 then break end
    p.sleep(0.08)
  end
  check(hits > 0, "no step hit before roll")
  press(3, voice, 1)
  p.sleep(0.05)
  press(5, voice, 1)
  local function loop_mark(label, enabled)
    local lo, hi = loop.loop(voice)
    local outside = seq.sounding_step(voice) == 7 and 8 or 7
    local ox, oy = xy(outside, voice)
    local snap = mark_frame(label, {lo=lo or 0, hi=hi or 0, outside_x=ox, outside_y=oy,
                                level=S.patterns[voice][outside], step_hits=hits})
    check((enabled and lo == 3 and hi == 5 or not enabled and not lo) and
      pixel(snap, ox, oy) == (enabled and 2 or 15) and not S.lib.pages_seq.step_editor(), label)
    check(S.patterns[voice][3] == 0 and S.patterns[voice][5] == 0, label .. " toggled a step")
  end
  loop_mark("loop_on", true)
  press(5, voice, 0)
  press(3, voice, 0)
  loop_mark("loop_off", false)

  if small then chooser(6, 4) else tap(8, 8); tap(8, 8) end
  check(grid.page(p.port) == S.constants.GRID_PAGES.voices and grid.side(p.port) == 2, "perform side")
  local r1 = small and 1 or 9
  local ax, ay = xy(r1, voice)
  local bx, by = xy(r1 + 1, voice)
  local function roll_mark(label, expected)
    local rate = loop.rolling(voice) or 0
    local snap = mark_frame(label, {rate=rate, r1x=ax, r1y=ay, r2x=bx, r2y=by})
    check(rate == expected and pixel(snap, ax, ay) == (expected == 1 and 15 or 4)
       and pixel(snap, bx, by) == (expected == 2 and 15 or 4), label)
  end
  p.event(ax, ay, 1)
  roll_mark("roll_one", 1)
  p.event(bx, by, 1)
  roll_mark("roll_two", 2)
  p.event(ax, ay, 0)
  roll_mark("roll_drop_first", 2)
  p.event(bx, by, 0)
  roll_mark("roll_off", 0)
end

local function arc_run(p, S, mark_frame)
  check(rig.goto_page("MAIN"), "enter MAIN")
  -- Register restoration even if the initial value already equals the midpoint.
  local old = params:get("master_density")
  p.defer(function()
    params:set("master_density", old)
    check(params:get("master_density") == old, "restore density")
  end)
  params:set("master_density", 1)
  request_redraw()
  local function sweep(label, density)
    p.sleep(0.12) -- observe the script's own frame clock
    local value = params:get("master_density")
    local snap = mark_frame(label, {density=value})
    local lit = #snap.frame[1]:gsub("0", "")
    check(math.abs(value - density) < 0.000001 and
      (density == 2 and lit == 64 or density == 0.1 and lit == 0 or density == 1 and lit > 0 and lit < 64), label)
  end
  sweep("arc_mid", 1)
  p.event("delta", 1, 1024)
  sweep("arc_max", 2)
  p.event("delta", 1, -1024)
  sweep("arc_min", 0.1)
  local function button(prefix, name, read)
    local before = read()
    local function observe(label, expected)
      p.sleep(0.08)
      local value = read()
      mark_frame(prefix .. "_" .. label, {[name]=value}, label == "release" or label == "before")
      check(value == expected, prefix .. "_" .. label)
    end
    observe("before", before)
    p.event("key", 1, 1)
    observe("press", not before)
    p.event("key", 1, 0)
    observe("release", not before)
    p.event("key", 1, 1)
    p.event("key", 1, 0)
    observe("restored", before)
  end
  button("voice", "active", function() return S.voices[S.selected_voice].active end)
  check(rig.goto_page("SEQ"), "enter SEQ")
  -- An interrupted SEQ button can leave transport running. Stop it before
  -- restoring quantize/chain or any other saved parameter.
  p.defer(function() if S.pattern_playing then pattern_clock_stop() end end)
  button("seq", "playing", function() return S.pattern_playing end)
end

function M.run(probe)
  local S = rig.state()
  local previous = 0
  local function mark_frame(label, fields, may_repeat)
    local snap = probe.mark(label, fields)
    check(snap.seq > previous or may_repeat and snap.seq == previous, "stale frame for " .. label)
    previous = snap.seq
    return snap
  end
  local param = setup(probe, S)
  if probe.kind == "grid" then grid_run(probe, S, param, mark_frame)
  elseif probe.kind == "arc" then arc_run(probe, S, mark_frame)
  else error("unknown controller " .. tostring(probe.kind)) end
end

rig_vport_gestures = M
return M
