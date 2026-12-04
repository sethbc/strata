-- tools/factory/lib/meter.lua
-- The scene meter (4.0, design section 5): a drafting aid that plays a set's
-- scenes into the real engine on a silent server and measures them. Not a
-- check: it decides nothing. Run with lua from the repository's root:
--   lua tools/factory/lib/meter.lua <factory dir> <key> [--tier high|standard] [--seconds 20]
-- Its Lua half loads the set through the real loader in a session
-- (session.lua) and turns the load and each scene's recall into the engine
-- calls the stub recorded; its SuperCollider half, tools/factory/meter.scd,
-- runs under the engine check's launcher (test/run_engine_check.sh, its
-- STRATA_ENGINE_CHECK_SCRIPT hook), plays those calls through the engine's
-- own commands and writes one result line a scene, which this file prints
-- as a row. Loaded with dofile it is a table: open(dir, key, tier),
-- preamble(s), log(s, slot), write(path, preamble, scenes), read(path),
-- parse_result(line), row(result, name), header(), main(args). Writes with
-- io.write, never print (#1321).

local here = debug.getinfo(1, "S").source:match("^@(.-)[^/]*$")
local REGISTRY_KEY = "factory_tool.meter"
local main_args = {...}
if package.loaded[REGISTRY_KEY] then return package.loaded[REGISTRY_KEY] end

local session = dofile(here .. "session.lua")
local wav = dofile(here .. "wav.lua")

local meter = {}

local METER = {
  -- the clocks a scene's recall runs before its calls are taken (s)
  recall_seconds = 1,
  tiers = {high = true, standard = true},
  default_tier = "high",
  default_seconds = 20,
  max_seconds = 600,
  -- --runs: how many times the set may be measured, a fresh engine run each
  max_runs = 10,
  -- the longest the effects are left to ring out between scenes (s)
  ring_out_seconds = 15,
  -- the launcher's limit: a fixed part, then each scene's listening, its
  -- ring-out and a margin (s) that holds meter.scd's wait after a
  -- clearDelay (at most the delay's longest time, 5.4 s, and the clear's
  -- margins: a test reads them from the sources) and the scene's sends
  timeout_base = 180, timeout_margin = 15,
  -- scsynth's port when STRATA_SC_PORT is not set (not the check's 57110)
  default_port = 57170,
  -- \strataMaster's Limiter.ar(sig, 0.95) (lib/engine/StrataEffects.sc)
  limiter_level = 0.95,
  bands = {"63", "125", "250", "500", "1k", "2k", "4k", "8k"},
}
meter.METER = METER

-- The commands that read or write a file or record: a scene's block never
-- holds one, and the preamble holds only its loads
local FILE_COMMANDS = {loadBuffer = true, saveBuffer = true, saveBufferRequest = true, bindSaveResults = true,
  requestSaveResult = true, recordBuffer = true, recordBufferRequest = true, recordBufferAfterLoad = true, stopRecord = true, clearBuffer = true, analyzeBuffer = true}

local USAGE = "usage: lua tools/factory/lib/meter.lua <factory dir> <key> [--tier high|standard] [--seconds 20] [--runs 1]\n"

local function shell_quote(text) return "'" .. tostring(text):gsub("'", "'\\''") .. "'" end
local function succeeded(status, _, code) return status == true or status == 0 or code == 0 end
local function folder(dir) return (dir:sub(-1) == "/") and dir or (dir .. "/") end

-- A path from the caller's directory made absolute (sclang runs in a
-- folder of its own, where a relative path would not resolve)
local function absolute(path)
  if path:sub(1, 1) == "/" then return path end
  local pwd = os.getenv("PWD")
  if not pwd or pwd == "" then error("meter: cannot make " .. path .. " absolute (no PWD)", 0) end
  return folder(pwd) .. path:gsub("^%./", "")
end

local function exists(path)
  local file = io.open(path, "rb")
  if file then file:close() end
  return file ~= nil
end

local function read_text(path)
  local file = io.open(path, "r")
  if not file then return nil end
  local text = file:read("*a")
  file:close()
  return text
end

---------------------------------------------------------------------------
-- The session: the set loaded, its load's calls and each scene's
---------------------------------------------------------------------------

-- The set copied into the session's script folder with an index listing it
-- alone, as a norns' script folder holds a shipped set
local function install(s, dir, key)
  local S = s.S
  local FACTORY = S.lib.factory.FACTORY
  local index = S.lib.data_files.read(dir .. FACTORY.index)
  local entry
  for _, each in ipairs(type(index) == "table" and type(index.sets) == "table" and index.sets or {}) do
    if type(each) == "table" and each.key == key then entry = each end
  end
  if not entry then error("meter: " .. dir .. FACTORY.index .. " lists no set " .. key, 0) end
  local target = s.context.script_dir .. FACTORY.folder .. key .. "/"
  if not succeeded(os.execute("mkdir -p " .. shell_quote(target) .. " && cp -R " .. shell_quote(dir .. key .. "/.") .. " "
      .. shell_quote(target))) then
    error("meter: the set " .. dir .. key .. " could not be copied into the session", 0)
  end
  local listed = {version = FACTORY.index_version, sets = {{key = key, name = entry.name, version = entry.version}}}
  if not S.lib.data_files.write(s.context.script_dir .. FACTORY.folder .. FACTORY.index, listed) then
    error("meter: the session's index could not be written", 0)
  end
end

-- A session on the tier with the set dir/key loaded through the real
-- loader (S.lib.factory.load) and settled: its first scene recalled
function meter.open(dir, key, tier)
  dir = folder(absolute(dir))
  if not METER.tiers[tier] then error("meter.open: tier is high or standard, not " .. tostring(tier), 2) end
  local s = session.open({tier = tier})
  local ok, problem = pcall(function()
    install(s, dir, key)
    local started, why = s.S.lib.factory.load(key)
    if not started then error("meter: the load of " .. key .. " did not start (" .. tostring(why) .. ")", 0) end
    s:settle()
    if s.S.lib.factory.loading() then error("meter: the load of " .. key .. " never ended", 0) end
    s.meter = {audio = dir .. key .. "/" .. s.S.lib.factory.FACTORY.audio_folder, loaded = s:mark()}
  end)
  if not ok then
    s:close()
    error(problem, 0)
  end
  return s
end

-- A load's path (the session's installed copy, gone at close) as the set's
-- own file, by its bare name
local function set_file(s, path)
  local name = tostring(path):match("([^/]+)$")
  local file = name and (s.meter.audio .. name)
  if not file or not exists(file) then error("meter: a load names " .. tostring(path) .. ", which the set does not hold", 0) end
  return file
end

-- The gain a norns plays each normalized slot at, sent by the script's own
-- S.lib.samples.send_gain (its rule and its maximum): on a norns the slot's
-- peaks come from the peaks file the engine writes, which the session never
-- reads, so for the call they are the file's peak by the tool's WAV reader
-- (files: the set's file each slot loaded, by slot from 1)
local function send_normalized_gains(S, files)
  local waveforms, slots = S.lib.waveforms, {}
  for slot in pairs(files) do slots[#slots + 1] = slot end
  table.sort(slots)
  for _, slot in ipairs(slots) do
    local record = S.lib.samples.settings(slot)
    local info, why
    if record and record.normalize then
      info, why = wav.info(files[slot])
      -- measured at gain 1 it would read wrong: no reading at all instead (#1335)
      if not info then
        error("meter: slot " .. slot .. " is normalized, but the WAV reader cannot read its file " .. tostring(files[slot])
          .. " (" .. tostring(why) .. "), so its gain is unknown", 0)
      end
    end
    if info then
      local real_peaks = waveforms.peaks
      waveforms.peaks = function(asked)
        if asked == slot then return {info.peak} end
        return real_peaks(asked)
      end
      local ok, problem = pcall(S.lib.samples.send_gain, slot)
      waveforms.peaks = real_peaks
      if not ok then error(problem, 0) end
    end
  end
end

-- Every engine call from the session's start to the end of the load (the
-- start-up's, then the load's, its first scene's recall among them), with
-- each loadBuffer naming the set's own file and no other file or record
-- command; then the tuning and the scale sent again, so they are there
-- whatever the set's are, and each normalized slot's gain. Played first, it
-- leaves the engine as the session left it after the load, and as a norns
-- plays the set
function meter.preamble(s)
  local calls, log, files = {}, s:engine_log(0), {}
  for index = 1, s.meter.loaded do
    local call = log[index]
    if call[1] == "loadBuffer" then
      call[3] = set_file(s, call[3])
      files[call[2] + 1] = call[3]
      calls[#calls + 1] = call
    elseif not FILE_COMMANDS[call[1]] then
      calls[#calls + 1] = call
    end
  end
  local mark = s:mark()
  s.S.lib.tuning.send()
  s.S.lib.variation.send_scale()
  send_normalized_gains(s.S, files)
  for _, call in ipairs(s:engine_log(mark)) do calls[#calls + 1] = call end
  return calls
end

-- Every sound param outside the voices that has an engine sender (the
-- effects, the scatter, shimmer, the drift, the bypasses, the master
-- density) sent as it stands, in menu order, so a scene's block holds the
-- effects' whole state whatever the scene before it left
local function send_globals(S)
  for index = 1, #params.params do
    local param = params.params[index]
    local id = param.id
    if id and S.engine_senders[id] and not id:match("^v%d+_") and S.lib.factory.sound_param(param) then
      send_param_to_engine(id, params:get(id))
    end
  end
end

-- The engine calls of a recall of scene slot from a stopped engine: every
-- running voice stopped, the scene recalled at once, the clocks run
-- recall_seconds, the effects sent whole; no file or record command. Then
-- {steps = whether the patterns played during that second}: meter.scd
-- plays the block without its timing, so such a scene gets only that
-- second's steps
function meter.log(s, slot)
  local S = s.S
  if type(S.scenes[slot]) ~= "table" or not S.scenes[slot].populated then
    error("meter.log: scene " .. tostring(slot) .. " holds nothing", 2)
  end
  local mark = s:mark()
  for voice = 1, S.constants.NUM_VOICES do
    if S.voices[voice].active then toggle_voice(voice) end
  end
  recall_scene(slot, 0)
  local steps = S.lib.sequencer.play_state() == "playing"
  s:run_for(METER.recall_seconds)
  steps = steps or S.lib.sequencer.play_state() == "playing"
  send_globals(S)
  local log = {}
  for _, call in ipairs(s:engine_log(mark)) do
    if not FILE_COMMANDS[call[1]] then log[#log + 1] = call end
  end
  return log, {steps = steps}
end

---------------------------------------------------------------------------
-- The commands file meter.scd plays
---------------------------------------------------------------------------

local BLOCK = {preamble = "-- preamble", scene = "-- scene "}

local function number_text(value)
  if value ~= value or value == math.huge or value == -math.huge then error("meter.write: " .. tostring(value) .. " is no finite number", 0) end
  if value == math.floor(value) and math.abs(value) < 2 ^ 53 then return string.format("%d", value) end
  local text = string.format("%.15g", value)
  if tonumber(text) ~= value then text = string.format("%.17g", value) end
  return text
end

local function string_text(value)
  return '"' .. value:gsub('[\\"]', "\\%0"):gsub("\n", "\\n") .. '"'
end

local function value_text(value)
  if type(value) == "number" then return number_text(value) end
  if type(value) == "string" then return string_text(value) end
  error("meter.write: an argument is neither a number nor a string: " .. tostring(value), 0)
end

local function call_line(call)
  if type(call[1]) ~= "string" or not call[1]:match("^%a%w*$") then error("meter.write: no command name: " .. tostring(call[1]), 0) end
  local parts = {call[1]}
  for position = 2, #call do parts[position] = value_text(call[position]) end
  return table.concat(parts, " ")
end

-- The preamble's block, then one block a scene ({slot, name, calls}), one
-- call a line: the command's name, then each argument, a number as a
-- number, a string in double quotes (a quote or backslash escaped with a
-- backslash, a newline as \n). A block starts with its own line:
-- "-- preamble", or "-- scene <slot> <quoted name>"
function meter.write(path, preamble, scenes)
  local lines = {BLOCK.preamble}
  for _, call in ipairs(preamble) do lines[#lines + 1] = call_line(call) end
  for _, scene in ipairs(scenes) do
    lines[#lines + 1] = BLOCK.scene .. number_text(scene.slot) .. " " .. string_text(tostring(scene.name or ""))
    for _, call in ipairs(scene.calls) do lines[#lines + 1] = call_line(call) end
  end
  local file, problem = io.open(path, "w")
  if not file then error("meter.write: cannot write " .. path .. ": " .. tostring(problem), 0) end
  local written, write_problem = file:write(table.concat(lines, "\n"), "\n")
  local closed = file:close()
  if not written or not closed then error("meter.write: cannot write " .. path .. ": " .. tostring(write_problem), 0) end
end

-- A line's words: a quoted string as its text, anything else as written
-- (nil and why for an unclosed string)
local function words(line)
  local list, position = {}, 1
  while true do
    position = line:find("%S", position)
    if not position then return list end
    if line:sub(position, position) == '"' then
      local parts, at = {}, position + 1
      while true do
        local char = line:sub(at, at)
        if char == "" then return nil, "an unclosed string" end
        if char == "\\" then
          local escaped = line:sub(at + 1, at + 1)
          parts[#parts + 1] = (escaped == "n") and "\n" or escaped
          at = at + 2
        elseif char == '"' then
          at = at + 1
          break
        else
          parts[#parts + 1] = char
          at = at + 1
        end
      end
      list[#list + 1] = {text = table.concat(parts), quoted = true}
      position = at
    else
      local word = line:match("^%S+", position)
      list[#list + 1] = {text = word}
      position = position + #word
    end
  end
end

-- A file meter.write wrote: preamble, scenes (as meter.write took them)
function meter.read(path)
  local text = read_text(path)
  if not text then error("meter.read: cannot read " .. path, 0) end
  local preamble, scenes, current = {}, {}, nil
  local number = 0
  for line in text:gmatch("[^\n]+") do
    number = number + 1
    local list, why = words(line)
    if not list then error("meter.read: line " .. number .. ": " .. why, 0) end
    if line == BLOCK.preamble then
      current = preamble
    elseif line:sub(1, #BLOCK.scene) == BLOCK.scene then
      local slot, name = list[3] and tonumber(list[3].text), list[4]
      if not slot or not name or not name.quoted then error("meter.read: line " .. number .. " is no scene's line", 0) end
      scenes[#scenes + 1] = {slot = slot, name = name.text, calls = {}}
      current = scenes[#scenes].calls
    elseif #list > 0 then
      if not current then error("meter.read: line " .. number .. " comes before any block", 0) end
      local call = {list[1].text}
      for position = 2, #list do
        local word = list[position]
        local value = word.quoted and word.text or tonumber(word.text)
        if value == nil then error("meter.read: line " .. number .. ": " .. word.text .. " is no number", 0) end
        call[position] = value
      end
      current[#current + 1] = call
    end
  end
  return preamble, scenes
end

---------------------------------------------------------------------------
-- The results meter.scd writes, as rows
---------------------------------------------------------------------------

-- A result line: the slot, the master's peak, the mean squares of its left
-- and right, of each of the eight bands (of the mono sum), and the peak
-- before the master's limiter (linear, as meter.scd measured them); then,
-- optionally, the ring-out before the scene: 1 when it stopped at its limit
-- (0 when the output fell under its level), the level it had reached, and
-- the level after the clearDelay it sent then (0 when it sent none). nil
-- for a line that is no result. A result's tail and cleared are those
-- levels when the ring-out stopped at its limit, else nil
local RESULT = {measures = 4 + #METER.bands + 1, tail_fields = 3}
function meter.parse_result(line)
  local values = {}
  for word in tostring(line):gmatch("%S+") do values[#values + 1] = tonumber(word) or false end
  if #values ~= RESULT.measures and #values ~= RESULT.measures + RESULT.tail_fields then return nil end
  for _, value in ipairs(values) do
    if value == false then return nil end
  end
  local bands = {}
  for index = 1, #METER.bands do bands[index] = values[4 + index] end
  local result = {slot = values[1], peak = values[2], left = values[3], right = values[4], bands = bands,
    before_limiter = values[RESULT.measures]}
  if #values > RESULT.measures and values[RESULT.measures + 1] == 1 then
    result.tail, result.cleared = values[RESULT.measures + 2], values[RESULT.measures + 3]
  end
  return result
end

local LOG10 = math.log(10)
local function decibels(amplitude)
  if amplitude <= 0 then return "-inf" end
  return string.format("%.1f", 20 * math.log(amplitude) / LOG10)
end
local function rms_decibels(mean_square) return decibels(math.sqrt(math.max(mean_square, 0))) end

local ROW = "%-5s %-12s %6s %6s %6s %6s %s  %s"

function meter.header()
  local bands = {}
  for index, name in ipairs(METER.bands) do bands[index] = string.format("%6s", name) end
  return (string.format(ROW, "scene", "name", "peak", "rms", "left", "right", table.concat(bands, " "), ""):gsub("%s+$", ""))
end

-- A row's marks: "limited" when the signal before the limiter passed its
-- level, "tail <dB>" when the ring-out before it stopped at its limit,
-- never having held silence, its last reading above silence at that level
-- (the reverb's tail may have inflated the reading; the delay's was
-- cleared), and "steps" when marks.steps (the patterns played in the
-- recall's second, of which the scene got only that second)
local function flags_of(result, marks)
  local flags = {}
  if result.before_limiter > METER.limiter_level then flags[#flags + 1] = "limited" end
  if result.tail then flags[#flags + 1] = string.format("tail %.0f", 20 * math.log(math.max(result.tail, 1e-12)) / LOG10) end
  if type(marks) == "table" and marks.steps then flags[#flags + 1] = "steps" end
  return table.concat(flags, " ")
end

local function band_columns(result)
  local bands = {}
  for index, mean_square in ipairs(result.bands) do bands[index] = string.format("%6s", rms_decibels(mean_square)) end
  return table.concat(bands, " ")
end

local function band_header()
  local bands = {}
  for index, name in ipairs(METER.bands) do bands[index] = string.format("%6s", name) end
  return table.concat(bands, " ")
end

-- A result as a row: dBFS at the master's output (the peak, the RMS of both
-- channels, each channel's RMS, each band's RMS), then its marks (flags_of)
function meter.row(result, name, marks)
  local text = string.format(ROW, tostring(result.slot), tostring(name or ""), decibels(result.peak),
    rms_decibels((result.left + result.right) / 2), rms_decibels(result.left), rms_decibels(result.right),
    band_columns(result), flags_of(result, marks))
  return (text:gsub("%s+$", ""))
end

-- Several runs' results of one scene as one (--runs): the mean of each
-- mean square (left, right, each band), low and high the mean squares of
-- the quietest and the loudest run (both channels), the highest peak, the
-- highest input to the limiter, the loudest tail of any run that has one,
-- and runs, their count
function meter.aggregate(results)
  local count, first = #results, results[1]
  local aggregate = {slot = first.slot, runs = count, left = 0, right = 0, bands = {}, peak = 0, before_limiter = 0}
  for index = 1, #first.bands do aggregate.bands[index] = 0 end
  for _, result in ipairs(results) do
    local both = (result.left + result.right) / 2
    aggregate.left = aggregate.left + result.left / count
    aggregate.right = aggregate.right + result.right / count
    for index, mean_square in ipairs(result.bands) do aggregate.bands[index] = aggregate.bands[index] + mean_square / count end
    aggregate.low = math.min(aggregate.low or both, both)
    aggregate.high = math.max(aggregate.high or both, both)
    aggregate.peak = math.max(aggregate.peak, result.peak)
    aggregate.before_limiter = math.max(aggregate.before_limiter, result.before_limiter)
    if result.tail then aggregate.tail = math.max(aggregate.tail or 0, result.tail) end
  end
  return aggregate
end

local SPREAD_ROW = "%-5s %-12s %6s %6s %6s %6s %6s %6s %s  %s"

-- The header of several runs' rows: rms is the runs' mean, low and high the
-- quietest and the loudest run
function meter.spread_header()
  return (string.format(SPREAD_ROW, "scene", "name", "peak", "rms", "low", "high", "left", "right", band_header(), ""):gsub("%s+$", ""))
end

-- An aggregate as a row: the highest peak, the mean RMS with the quietest
-- and the loudest run beside it, the mean left and right and bands (all
-- dBFS), then any run's marks
function meter.spread_row(result, name, marks)
  local text = string.format(SPREAD_ROW, tostring(result.slot), tostring(name or ""), decibels(result.peak),
    rms_decibels((result.left + result.right) / 2), rms_decibels(result.low), rms_decibels(result.high),
    rms_decibels(result.left), rms_decibels(result.right), band_columns(result), flags_of(result, marks))
  return (text:gsub("%s+$", ""))
end

---------------------------------------------------------------------------
-- The command line
---------------------------------------------------------------------------

-- The command line's arguments: {dir, key, tier, seconds, runs}, or nil and
-- why (main then writes the usage line)
function meter.parse_args(args)
  local opts = {dir = args[1], key = args[2], tier = METER.default_tier, seconds = METER.default_seconds, runs = 1}
  local position = 3
  while args[position] do
    local flag, value = args[position], args[position + 1]
    if flag == "--tier" and METER.tiers[value] then
      opts.tier = value
    elseif flag == "--seconds" and tonumber(value) and tonumber(value) > 0 and tonumber(value) <= METER.max_seconds then
      opts.seconds = tonumber(value)
    elseif flag == "--runs" and tonumber(value) and tonumber(value) % 1 == 0 and tonumber(value) >= 1
        and tonumber(value) <= METER.max_runs then
      opts.runs = tonumber(value)
    else
      return nil, "bad option " .. tostring(flag) .. " " .. tostring(value)
    end
    position = position + 2
  end
  if not opts.dir or not opts.key or opts.dir:sub(1, 2) == "--" then return nil, "a factory folder and a key" end
  return opts
end

-- The set's preamble and scenes, from a session closed on every path
local function take_calls(opts)
  local s = meter.open(opts.dir, opts.key, opts.tier)
  local ok, preamble, scenes = pcall(function()
    local found = {}
    local taken = meter.preamble(s)
    for slot = 1, s.S.constants.NUM_SCENES do
      local scene = s.S.scenes[slot]
      if type(scene) == "table" and scene.populated then
        local calls, info = meter.log(s, slot)
        found[#found + 1] = {slot = slot, name = scene.name or "", calls = calls, steps = info.steps}
      end
    end
    return taken, found
  end)
  s:close()
  if not ok then error(preamble, 0) end
  return preamble, scenes
end

-- The launcher's limit for a run of scene_count scenes listened to for
-- seconds each (s): ENGINE_CHECK_TIMEOUT
function meter.timeout(scene_count, seconds)
  return METER.timeout_base + scene_count * (seconds + METER.ring_out_seconds + METER.timeout_margin)
end

-- The scenes a run did not measure
local function missing_of(measured, scenes)
  local missing = 0
  for _, scene in ipairs(scenes) do
    if not measured[scene.slot] then missing = missing + 1 end
  end
  return missing
end

-- scsynth's port: STRATA_SC_PORT, else METER.default_port
local function port_of()
  local port = os.getenv("STRATA_SC_PORT")
  if not port or port == "" then port = tostring(METER.default_port) end
  return port
end

-- One engine run: the commands written into work, the launcher run with
-- meter.scd (its own timeout), the results read: {[slot] = result}, then
-- nil, or the launcher's output when it failed or left a scene unmeasured.
-- A field, so a test can
-- keep the engine run (sclang) from starting
function meter.measure(opts, preamble, scenes, work)
  local commands, results, log = work .. "commands.txt", work .. "results.txt", work .. "launcher.txt"
  meter.write(commands, preamble, scenes)
  os.remove(results)
  local repo = absolute(here .. "../../..")
  local environment = {
    "STRATA_ENGINE_CHECK_SCRIPT=" .. shell_quote(repo .. "/tools/factory/meter.scd"),
    "STRATA_ENGINE_CHECK_ONE_SCLANG=1", "STRATA_ENGINE_CHECK_AREAS=",
    "STRATA_SC_PORT=" .. shell_quote(port_of()), "ENGINE_CHECK_TIMEOUT=" .. math.ceil(meter.timeout(#scenes, opts.seconds)),
    "STRATA_METER_COMMANDS=" .. shell_quote(commands), "STRATA_METER_RESULTS=" .. shell_quote(results),
    "STRATA_METER_SECONDS=" .. number_text(opts.seconds), "STRATA_METER_RING_OUT=" .. METER.ring_out_seconds,
    "STRATA_METER_TIER=" .. opts.tier, "QT_QPA_PLATFORM=" .. shell_quote(os.getenv("QT_QPA_PLATFORM") or "offscreen"),
  }
  local ran = succeeded(os.execute(table.concat(environment, " ") .. " /bin/sh " .. shell_quote(repo .. "/test/run_engine_check.sh")
    .. " > " .. shell_quote(log) .. " 2>&1"))
  local measured = {}
  for line in (read_text(results) or ""):gmatch("[^\n]+") do
    local result = meter.parse_result(line)
    if result then measured[result.slot] = result end
  end
  if ran and missing_of(measured, scenes) == 0 then return measured, nil end
  return measured, read_text(log) or "(none)\n"
end

local function report_failure(what, missing, output)
  io.stderr:write("meter: ", what, " failed", missing > 0 and (" (" .. missing .. " scenes not measured)") or "",
    "; its output:\n", output or "(none)\n")
end

-- The runs and their table: one run prints a row a scene as it always has
-- (header and rows, then any failure); several print each scene's mean and
-- spread (meter.aggregate), or stop at the first run that fails. The exit
-- status
local function measure_runs(opts, preamble, scenes, work)
  io.write(string.format("meter: %s on the %s tier, %d scenes, %s s each, %sscsynth on port %s\n", opts.key, opts.tier,
    #scenes, number_text(opts.seconds), opts.runs > 1 and (opts.runs .. " runs, ") or "", port_of()))
  io.flush()
  if opts.runs == 1 then
    local measured, failure = meter.measure(opts, preamble, scenes, work)
    io.write(meter.header(), "\n")
    for _, scene in ipairs(scenes) do
      if measured[scene.slot] then io.write(meter.row(measured[scene.slot], scene.name, {steps = scene.steps}), "\n") end
    end
    local missing = missing_of(measured, scenes)
    if failure or missing > 0 then
      report_failure("the engine run", missing, failure)
      return 1
    end
    return 0
  end
  local runs = {}
  for run = 1, opts.runs do
    local measured, failure = meter.measure(opts, preamble, scenes, work)
    local missing = missing_of(measured, scenes)
    if failure or missing > 0 then
      report_failure("run " .. run .. " of " .. opts.runs, missing, failure)
      return 1
    end
    runs[run] = measured
  end
  io.write(meter.spread_header(), "\n")
  for _, scene in ipairs(scenes) do
    local results = {}
    for run = 1, opts.runs do results[run] = runs[run][scene.slot] end
    io.write(meter.spread_row(meter.aggregate(results), scene.name, {steps = scene.steps}), "\n")
  end
  return 0
end

function meter.main(args)
  local opts, why = meter.parse_args(args)
  if not opts then
    io.stderr:write(why, "\n", USAGE)
    return 2
  end
  local ok, preamble, scenes = pcall(take_calls, opts)
  if not ok then
    io.stderr:write(tostring(preamble), "\n")
    return 1
  end
  if #scenes == 0 then
    io.stderr:write("meter: the set " .. opts.key .. " has no scene\n")
    return 1
  end
  local h = session.helpers()
  local work = h.data_root .. "meter-" .. opts.key .. "/"
  if not succeeded(os.execute("mkdir -p " .. shell_quote(work) .. " 2>/dev/null")) then
    io.stderr:write("meter: cannot make the folder " .. work .. "\n")
    return 1
  end
  local measured, status = pcall(measure_runs, opts, preamble, scenes, work)
  h.remove_tree(work)
  if not measured then
    io.stderr:write("meter: ", (tostring(status):gsub("\n", " ")), "\n")
    return 1
  end
  return status
end

package.loaded[REGISTRY_KEY] = meter

-- Run as the command line (not loaded with dofile): the tool's temporary
-- root, made when it loaded test/helpers.lua, is removed at the end
if arg and type(arg[0]) == "string" and arg[0]:match("tools/factory/lib/meter%.lua$") then
  local status = meter.main(main_args)
  local h = package.loaded.helpers
  if h and (os.getenv("STRATA_TEST_DATA_ROOT") or "") == "" then h.remove_tree(h.data_root) end
  os.exit(status)
end

return meter
