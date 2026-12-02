-- #1272's measurement: the marked PSET's reload with 0, 8 or 16 scenes
-- during pattern playback. The procedure is in docs/notes/lua/scenes/pset.md
-- ("Pending norns measurement"). It replaces the session's patterns,
-- params and sixteen scenes, so it runs only inside the set-aside window
-- (tools/factory/device.sh set-aside, which keeps the player's data folder
-- as data/strata-kept-<date>; restore after): with no strata-kept-* folder
-- of today (or the day before or after: set-aside names it by the
-- workstation's date, and the norns may keep another time zone's) beside
-- the data folder it refuses, since an earlier day's sits beside the
-- player's own live data. Run from matron's REPL with Strata
-- loaded, a fresh matron for each bank and revision:
--   reload = dofile(_path.code .. "strata/test/hardware/preset_reload.lua"); reload(16)
-- or, on a revision without this file, from a workstation:
--   tools/factory/device.sh run lua --file test/hardware/preset_reload.lua
--   tools/factory/device.sh run lua --wait 20 "strata_file(16)"
-- It builds the bank (seven voices, four three-note steps a 16-step
-- pattern, voice 1's grain size varied between the scenes), saves it as
-- PSET 97, 98 or 99 (refusing when that PSET exists), loads it once to set
-- its mark, starts the patterns, times the scenes read hook over five
-- reloads, prints one line and removes its PSET and side files (single
-- files only), and puts pset-last.txt back when it names the removed PSET.
local RELOAD = {
  psets = {[0] = 97, [8] = 98, [16] = 99},  -- the bank's PSET, by its number of scenes
  reloads = 5, settle_seconds = 1, gap_seconds = 1,
  steps = {1, 5, 9, 13}, chord = {0, 2, 4},  -- each voice's four steps, each three scale degrees
  grain_size = {low = 0.05, step = 0.025},  -- voice 1's grain size in scene n: low + (n - 1) * step
  side_suffixes = {".scenes.data", ".macros.data", ".matrix.data", ".gestures.data", ".sequences.data"},
  status = "/proc/self/status",  -- matron's own: VmHWM, its peak resident memory
  hook = "scenes",
  kept = "^strata%-kept%-(%d%d%d%d)%-(%d%d)%-(%d%d)/?$",  -- device.sh set-aside's folder, beside the data folder
  kept_days = 1,  -- how many days from the norns' date its date may be (time zones)
  day_seconds = 86400,
  pset_last = "pset-last.txt",  -- norns' last used PSET, in the data folder
}

return function(scenes)
  local number = RELOAD.psets[scenes]
  assert(number, "choose 0, 8 or 16 scenes")
  local S
  local index = 1
  while true do
    local name, value = debug.getupvalue(init, index)
    if not name then break end
    if name == "S" then S = value; break end
    index = index + 1
  end
  assert(S and S.lib and S.lib.scenes, "load Strata first")
  local set_aside, earlier = false, nil
  local today = os.date("*t")
  local noon = os.time({year = today.year, month = today.month, day = today.day, hour = 12})
  for _, entry in ipairs(util.scandir(_path.data)) do
    local year, month, day = entry:match(RELOAD.kept)
    if year then
      local kept = os.time({year = tonumber(year), month = tonumber(month), day = tonumber(day), hour = 12})
      -- whole days apart, rounded (a daylight saving change moves noon an hour)
      if math.abs(math.floor((kept - noon) / RELOAD.day_seconds + 0.5)) <= RELOAD.kept_days then
        set_aside = true
      else
        earlier = entry
      end
    end
  end
  if not set_aside and earlier then
    error("the kept folder " .. earlier .. " is from an earlier day, so the data folder may be the player's own:"
      .. " restore it (tools/factory/device.sh restore --kept <date>), then set-aside again")
  end
  if not set_aside then
    error("the data folder is not set aside: run tools/factory/device.sh set-aside first (no strata-kept-* in "
      .. _path.data .. ")")
  end
  local base = norns.state.data .. norns.state.shortname .. "-" .. string.format("%02d", number)
  local files = {base .. ".pset"}
  for _, suffix in ipairs(RELOAD.side_suffixes) do files[#files + 1] = base .. suffix end
  for _, path in ipairs(files) do
    if util.file_exists(path) then error("PSET " .. number .. " exists (" .. path .. "): move it aside first") end
  end
  local hook
  for _, record in ipairs(S.registry.pset_hooks) do
    if record.name == RELOAD.hook then hook = record end
  end
  assert(hook and hook.read, "no scenes PSET hook")
  -- pset-last.txt as it was (nil: none), and norns' copy of it
  local last_path = norns.state.data .. RELOAD.pset_last
  local last_text
  local last_file = io.open(last_path, "r")
  if last_file then
    last_text = last_file:read("*a")
    last_file:close()
  end
  local last_number = norns.state.pset_last

  local function peak_kb()
    local file = io.open(RELOAD.status, "r")
    if not file then return "n/a" end
    local text = file:read("*a") or ""
    file:close()
    return text:match("VmHWM:%s*(%d+)%s*kB") or "n/a"
  end

  local function remove_files()
    os.remove(files[1])
    -- the PSET's hooks delete their side files and clear a mark naming it
    if params.action_delete then pcall(params.action_delete, files[1], nil, string.format("%02d", number)) end
    for _, path in ipairs(files) do os.remove(path) end
    -- the last used PSET never names the removed one
    local now = io.open(last_path, "r")
    local now_text = now and now:read("*a")
    if now then now:close() end
    if now_text and tonumber(now_text:match("%d+")) == number and now_text ~= last_text then
      if last_text then
        local restored = io.open(last_path, "w")
        if restored then
          restored:write(last_text)
          restored:close()
        end
      else
        os.remove(last_path)
      end
    end
    if norns.state.pset_last == number then norns.state.pset_last = last_number end
  end

  -- the bank
  pattern_clock_stop()
  local sequencer = S.lib.sequencer
  local level = S.constants.MAX_STEP_LEVEL
  for voice = 1, S.constants.NUM_VOICES do
    for step = 1, S.constants.PATTERN_LENGTH do
      sequencer.set_level(voice, step, 0)
      sequencer.set_step_attr(voice, step, "notes", nil)
    end
    for _, step in ipairs(RELOAD.steps) do
      sequencer.set_level(voice, step, level)
      sequencer.set_step_attr(voice, step, "notes", RELOAD.chord)
    end
  end
  for slot = 1, S.constants.NUM_SCENES do
    S.scenes[slot] = {name = "", populated = false, data = {}}
  end
  S.current_scene = 0  -- no scene
  for slot = 1, scenes do
    params:set("v1_grain_size", RELOAD.grain_size.low + (slot - 1) * RELOAD.grain_size.step)
    S.lib.scenes.save(slot)
  end
  local written, failure = xpcall(function()
    params:write(number, "preset reload " .. scenes)
    params:read(number)  -- loaded once: the mark is set
    pattern_clock_start()
  end, debug.traceback)
  if not written then
    pattern_clock_stop()
    remove_files()
    error(failure)
  end

  return clock.run(function()
    local original = hook.read
    local times = {}
    local ok, problem = xpcall(function()
      clock.sleep(RELOAD.settle_seconds)
      local before = peak_kb()
      hook.read = function(...)
        local start = util.time()
        original(...)
        times[#times + 1] = (util.time() - start) * 1000
      end
      for _ = 1, RELOAD.reloads do
        params:read(number)
        clock.sleep(RELOAD.gap_seconds)
      end
      hook.read = original
      local after = peak_kb()
      assert(#times == RELOAD.reloads, "the scenes hook ran " .. #times .. " times in " .. RELOAD.reloads .. " reloads")
      table.sort(times)
      print(string.format("preset reload scenes=%d tier=%s median_ms=%.2f hwm_before_kb=%s hwm_after_kb=%s",
        scenes, tostring(S.performance.tier), times[math.ceil(#times / 2)], before, after))
    end, debug.traceback)
    hook.read = original
    pattern_clock_stop()
    remove_files()
    if not ok then error(problem) end
  end)
end
