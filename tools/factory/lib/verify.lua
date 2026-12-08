-- tools/factory/lib/verify.lua
-- The checks of a set folder (4.0, design sections 1, 4 and 7):
--   verify.set(dir, key) -> ok, problems: the set loaded through the real
--     loader (S.lib.factory.load) on the standard and the high tier, each in
--     a fresh session over a script folder holding only it; a problem for
--     every line the load printed that is not one of verify.CLEAN_LINES (a
--     refused param and a skipped line among them), and when the voices
--     running after the load are not exactly its lowest-numbered scene's.
--   verify.rules(dir, key, index) -> ok, problems, rules: the plan's Global
--     Constraints a file can show (scene count and names, extra notes, the
--     standard tier's ranges, each audio file's format, length and peak, the
--     first-run set's rule); rules[i] names problems[i]'s rule, a RULES key,
--     a RULE_NAMES name or TOOL_ERROR (#2135).
--   verify.index(dir) -> index | nil, why: dir/index.data, read by the
--     script's own reader.
--   verify.recall_problem(slot, scene, current, running) -> why | nil:
--     verify.set's check of the state after a load, on its own so a test
--     can see it fail (no set can make the loader disagree).
-- dir is a factory folder: dir/index.data and dir/<key>/. Loaded with
-- dofile; writes nothing but its sessions' temporary folders.

local here = debug.getinfo(1, "S").source:match("^@(.-)[^/]*$")
local REGISTRY_KEY = "factory_tool.verify"
if package.loaded[REGISTRY_KEY] then return package.loaded[REGISTRY_KEY] end

local session = dofile(here .. "session.lua")
local recipe = dofile(here .. "recipe.lua")
local wav = dofile(here .. "wav.lua")

local verify = {}

-- The lines a clean load prints (Lua patterns, each anchored), taken from
-- the fixture's clean load on both tiers; any other line fails a set
verify.CLEAN_LINES = {
  "^scenes loaded from .+%.scenes%.data$",
  "^scenes saved to .+scenes%.data$",
  "^buffer paths saved to .+buffers%.data$",
}

-- The rules' values (the plan's Global Constraints)
local RULES = {
  min_scenes = 4, max_scenes = 8, name_max = 12, extra_notes = 4,
  rate = 48000, bits = wav.BITS, max_seconds = 16, peak = 0.891, max_channels = 2, max_bytes = 8388608,
  standard_exempt = {"^v%d+_freeze_mode$"},
  seconds_tolerance = 1e-6,
  tour_epsilon = 1e-9,  -- a fade's start and end that differ by less are the same value
}
verify.RULES = RULES

-- The rules verify.rules checks that have no value in RULES (#1362): every
-- problem it reports names its rule, a RULES key or one of these, or
-- TOOL_ERROR (#2135: the factory tool's test reads each call from this
-- file's rules, so a rule added without a name fails it), and the
-- shipped-sets test needs a case that breaks each name alone
verify.RULE_NAMES = {
  "rig_line",             -- a set.params line naming a rig param
  "params_file",          -- set.params missing or unreadable
  "scenes_file",          -- set.scenes.data missing or unreadable
  "samples_file",         -- set.samples.data unreadable
  "sample",               -- a file set.samples.data names, missing or no 16-bit PCM WAV
  "first_run_audio",      -- the index's first-run set has audio
  "first_run_sequencer",  -- the index's first-run set leaves the scene sequencer off
  "tour_cut",             -- a toured set's voice that changes type while it runs
  "index",                -- an index.data the loader refuses (#1357)
  "sounds",               -- a scene with no voice that sounds with nothing plugged in (#1360)
  "scene_range",          -- a scene's value outside the standard tier's range (#1362)
  "line_range",           -- a set.params line outside the standard tier's range (#1362)
  "line_number",          -- a set.params line of a param with a range holding no number (#1905)
  "line_whole",           -- a whole-number param's line holding a fraction or a value off its step (#1906, #2136)
  "line_discrete",        -- an option's line not whole, a binary's not 0 or 1 (#2083)
  "scene_discrete",       -- an option's scene entry not whole, a binary's not 0 or 1 (#2091)
  "scene_whole",          -- a whole-number param's scene entry holding a fraction or a value off its step (#2136)
  "exempt_range",         -- a line or entry RULES.standard_exempt names outside the high tier's range (#2131)
}

-- The name a problem carries when it is no rule of the set but an error of
-- the rules' own session or of the tool (an error the session claimed, a
-- tour not walked, the high tier's ranges unread): no case can break it
verify.TOOL_ERROR = "error"

local TIERS = {"standard", "high"}

-- A set's files as the loader names them (its FACTORY, #1362): its params,
-- its samples file, its scenes side file (the side base and the scenes
-- hook's name, as pack.write names it) and its audio folder
local function files(S)
  local FACTORY = S.lib.factory.FACTORY
  return {params = FACTORY.params_file, samples = FACTORY.samples_file, scenes = FACTORY.side_base .. ".scenes.data",
    audio = FACTORY.audio_folder}
end

local function shell_quote(text) return "'" .. tostring(text):gsub("'", "'\\''") .. "'" end
local function succeeded(status, _, code) return status == true or status == 0 or code == 0 end

local function read_bytes(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local bytes = file:read("*a")
  file:close()
  return bytes
end

-- fn(s) in an open session of the tier, closed on every path: fn's
-- results, or false and the error as one problem
local function in_session(tier, fn)
  local s = session.open({tier = tier})
  local ok, first, second = pcall(fn, s)
  s:close()
  if not ok then return false, {tostring(first)} end
  return first, second
end

local function find_entry(index, key)
  for _, entry in ipairs(type(index) == "table" and type(index.sets) == "table" and index.sets or {}) do
    if type(entry) == "table" and entry.key == key then return entry end
  end
  return nil
end

local function shell_ok(command) return succeeded(os.execute(command)) end

-- dir/index.data as the loader reads it (#1357), in an open session: the
-- file copied byte for byte into the session's script folder, where the
-- loader looks for it, and the loader asked for its sets
-- (S.lib.factory.sets); a line it prints that it did not read the index
-- (its own rules, of which the tool keeps no copy) refuses it. The index
-- (the file's table, which the loader took whole), or nil and why. The
-- copy stays, so a load in the session reads the real index
local function read_index(s, dir)
  local S = s.S
  local FACTORY = S.lib.factory.FACTORY
  local path = dir .. FACTORY.index
  local value, problem, detail = S.lib.data_files.read(path)
  if value == nil then return nil, path .. ": " .. tostring(problem) .. (detail and (" (" .. tostring(detail) .. ")") or "") end
  local target = s.context.script_dir .. FACTORY.folder
  if not shell_ok("mkdir -p " .. shell_quote(target) .. " && cp " .. shell_quote(path) .. " " .. shell_quote(target .. FACTORY.index)) then
    return nil, path .. " could not be copied into the session"
  end
  local from = #s:printed()
  S.lib.factory.sets()
  local lines = s:printed()
  for position = from + 1, #lines do
    local why = lines[position]:match("^factory: .- not read: (.*)$")
    if why then return nil, path .. " not read: " .. why .. " (the loader refuses it whole: no set loads)" end
  end
  return value
end

local function folder(dir) return (dir:sub(-1) == "/") and dir or (dir .. "/") end

function verify.index(dir)
  dir = folder(dir)
  local s = session.open({tier = "standard"})
  local ok, index, why = pcall(read_index, s, dir)
  s:close()
  if not ok then return nil, tostring(index) end
  return index, why
end

---------------------------------------------------------------------------
-- verify.set
---------------------------------------------------------------------------

local function clean(line)
  for _, pattern in ipairs(verify.CLEAN_LINES) do
    if line:match(pattern) then return true end
  end
  return false
end

local function kind_of(line)
  if line:find(" is refused (", 1, true) then return "a refused param" end
  if line:find(" is skipped", 1, true) or line:find(" is missing from the set", 1, true)
      or line:find("is not installed", 1, true) then
    return "a skipped line"
  end
  return "a line a clean load never prints"
end

-- Why the state after a load is not the set's first scene recalled, or
-- nil: slot and scene, the set's lowest-numbered populated scene (nil: it
-- has none); current, the scene now current; running, each voice's active
-- flag now (a list, voice 1 first; its length is the voices counted)
function verify.recall_problem(slot, scene, current, running)
  if not slot then return "the set has no scene to recall" end
  if current ~= slot then
    return "scene " .. slot .. " is not recalled after the load (current " .. tostring(current) .. ")"
  end
  local data = type(scene) == "table" and type(scene.data) == "table" and scene.data or {}
  local voices = type(data.voices) == "table" and data.voices or {}
  local now, wanted = {}, {}
  for voice = 1, #running do
    if running[voice] then now[#now + 1] = voice end
    if type(voices[voice]) == "table" and voices[voice].active then wanted[#wanted + 1] = voice end
  end
  now, wanted = table.concat(now, " "), table.concat(wanted, " ")
  if now ~= wanted then
    return "the voices running after the load (" .. now .. ") are not scene " .. slot .. "'s (" .. wanted .. ")"
  end
  return nil
end

-- The set copied into the session's script folder (the loader reads the
-- folder as a norns' script folder), with an index listing it alone when
-- entry is given (else the real index read_index copied there serves):
-- nil, or why it could not be
local function install_set(s, dir, key, entry)
  local FACTORY = s.S.lib.factory.FACTORY
  local source = dir .. key .. "/"
  if not read_bytes(source .. files(s.S).params) then return "the set has no " .. source .. files(s.S).params end
  local target = s.context.script_dir .. FACTORY.folder .. key .. "/"
  if not succeeded(os.execute("mkdir -p " .. shell_quote(target) .. " && cp -R " .. shell_quote(source .. ".") .. " "
      .. shell_quote(target))) then
    return "the set could not be copied into the session"
  end
  if not entry then return nil end
  local index = {version = FACTORY.index_version, sets = {{key = key, name = entry.name, version = entry.version}}}
  if not s.S.lib.data_files.write(s.context.script_dir .. FACTORY.folder .. FACTORY.index, index) then
    return "the session's index could not be written"
  end
  return nil
end

-- The set's lowest-numbered populated scene in its own scenes file: the
-- slot and the scene, or nil
local function first_scene(S, dir, key)
  local value = S.lib.data_files.read(dir .. key .. "/" .. files(S).scenes)
  local slots = type(value) == "table" and type(value.scenes) == "table" and value.scenes or {}
  for slot = 1, S.constants.NUM_SCENES do
    if type(slots[slot]) == "table" and slots[slot].populated then return slot, slots[slot] end
  end
  return nil
end

local function exempt(id)
  for _, pattern in ipairs(RULES.standard_exempt) do
    if id:match(pattern) then return true end
  end
  return false
end

-- Whether two values differ beyond the float error of a param's set and
-- read (a fade's start and end, a line and its param after a load)
local function differ(a, b)
  if type(a) ~= "number" or type(b) ~= "number" then return a ~= b end
  return math.abs(a - b) > RULES.tour_epsilon * math.max(1, math.abs(a), math.abs(b))
end

-- A number as the shortest text that reads back as it (tonumber): a
-- value copied from a problem line into r.set is then the value itself
-- (the meter's writer does the same; the two tools share no code)
local function exact_text(value)
  if type(value) ~= "number" then return tostring(value) end
  for digits = 1, 17 do
    local text = string.format("%." .. digits .. "g", value)
    if tonumber(text) == value then return text end
  end
  return string.format("%.17g", value)
end
verify.exact_text = exact_text

-- The lines a load said it did not apply (#1905), from the lines it
-- printed after from (the loader's own words, each already a problem):
-- {ids = {[id] = true}, files = {[bare name] = true}}, a line skipped or
-- refused by its id, a file missing from the set by its name (its slot
-- line is skipped)
local function load_skipped(lines, from, key)
  local prefix = "factory: " .. key .. ": "
  local skipped = {ids = {}, files = {}}
  for position = from + 1, #lines do
    local line = lines[position]
    if line:sub(1, #prefix) == prefix then
      local rest = line:sub(#prefix + 1)
      local id = rest:match("^the line for (.-) is skipped %(") or rest:match("^the line for (.-) is refused %(")
      if id then skipped.ids[id] = true end
      local name = rest:match("^(.-) is missing from the set; its slot line is skipped$")
      if name then skipped.files[name] = true end
    end
  end
  return skipped
end

-- The read-back (#1354), at a load's end and before anything that runs
-- in the writes' wait: the first set.params line (in the file's order, the
-- first of an id) of a param the loader sets whose param does not hold the
-- line's value, as a problem; or nil. A file line holds the bare name its
-- installed path ends in; on the standard tier a line the rules exempt
-- from its ranges is compared as its range clamps it (the tier's own
-- clamp: the exemption lifts the range alone, #2125); the lines the load
-- did not apply are not read back (skipped, load_skipped's: #1905, nothing
-- to compare)
local function readback_problem(S, text, tier, slot, skipped)
  local seen = {}
  for line in text:gmatch("[^\n]+") do
    local id, raw = S.lib.params_setup.pset_line(line)
    local param = id and not seen[id] and params.lookup[id] and params:lookup_param(id)
    if id then seen[id] = true end
    if param and (skipped.ids[id] or (param.t == params.tFILE and skipped.files[raw])) then param = nil end
    if param and S.lib.factory.sound_param(param) then
      local now, same = params:get(id), false
      if param.t == params.tFILE then
        same = type(now) == "string" and now:match("[^/]*$") == raw
      elseif param.t == params.tTEXT then
        same = now == raw
      else
        local value = tonumber(raw) or (raw == "inf" and math.huge) or (raw == "-inf" and -math.huge) or nil
        if value and param.t == params.tNUMBER then value = util.round(value) end
        local low, high = recipe.range_of(param)
        if value and low and tier == "standard" and exempt(id) then value = util.clamp(value, low, high) end
        same = value ~= nil and type(now) == "number" and not differ(value, now)
      end
      if not same then
        return "the line " .. id .. " = " .. raw .. " reads back as " .. exact_text(now) .. " after the load:"
          .. " set.params is not the state of scene " .. tostring(slot) .. ", which the load recalls (recall it"
          .. " with no fade, then save)"
      end
    end
  end
  return nil
end

-- The set loaded on one tier: its problems appended to problems
local function load_on(tier, dir, key, problems)
  local function problem(text) problems[#problems + 1] = tier .. ": " .. text end
  local ok, failure = in_session(tier, function(s)
    local S = s.S
    local index, why = read_index(s, dir)
    local entry = index and find_entry(index, key)
    why = (not entry) and (why or ("index.data lists no set " .. key)) or install_set(s, dir, key, nil)
    if why then
      problem(why)
      return true
    end
    local from = #s:printed()
    local slot, scene = first_scene(S, dir, key)
    local readback
    local started, refused = S.lib.factory.load(key)
    if not started then
      problem("the load did not start (" .. tostring(refused) .. ")")
    else
      s:settle(function()
        readback = readback_problem(S, read_bytes(dir .. key .. "/" .. files(S).params) or "", tier, slot,
          load_skipped(s:printed(), from, key))
      end)
      if S.lib.factory.loading() then problem("the load never ended") end
    end
    local lines = s:printed()
    for position = from + 1, #lines do
      if not clean(lines[position]) then problem(kind_of(lines[position]) .. ": " .. lines[position]) end
    end
    for _, err in ipairs(s.errors) do problem(err) end
    local running = {}
    for voice = 1, S.constants.NUM_VOICES do running[voice] = S.voices[voice].active == true end
    local recall = verify.recall_problem(slot, scene, S.current_scene, running)
    if recall then problem(recall) end
    if readback and not recall then problem(readback) end
    return true
  end)
  if not ok then
    for _, text in ipairs(failure) do problem(text) end
  end
end

function verify.set(dir, key)
  dir = folder(dir)
  local problems = {}
  for _, tier in ipairs(TIERS) do load_on(tier, dir, key, problems) end
  return #problems == 0, problems
end

---------------------------------------------------------------------------
-- verify.rules
---------------------------------------------------------------------------

-- A scene's extra notes: over its voices, each voice's largest step chord
-- (its playing pattern's and its letters') less one
local function extra_notes(S, scene)
  local data = type(scene.data) == "table" and scene.data or {}
  local total = 0
  for voice = 1, S.constants.NUM_VOICES do
    local largest = 0
    local function walk(steps)
      if type(steps) ~= "table" then return end
      for _, attrs in pairs(steps) do
        if type(attrs) == "table" and type(attrs.notes) == "table" then largest = math.max(largest, #attrs.notes) end
      end
    end
    walk(type(data.steps) == "table" and data.steps[voice])
    local letters = type(data.variations) == "table" and data.variations[voice]
    for _, pattern in pairs(type(letters) == "table" and type(letters.slots) == "table" and letters.slots or {}) do
      walk(type(pattern) == "table" and pattern.steps)
    end
    if largest > 1 then total = total + largest - 1 end
  end
  return total
end

-- Whether a scene's voice sounds with nothing plugged in and the patterns
-- stopped (#1360): active, unmuted, its amp above 0, not gated shut (its
-- step mode `gate`, the one whose seqGate is 1 while the patterns are
-- stopped, with its floor at 0: the stage passes the floor while no hit
-- opens the gate, docs/notes/engine/modulation.md) nor in triggered grain
-- mode (a grain only on a hit), and its source its synth, a buffer slot
-- the set fills (filled[slot]) or a voice that sounds so (seen: the voices
-- already followed, so voices reading one another count as none)
local function sounds(S, voices, voice, filled, seen)
  local constants = S.constants
  local data = voices[voice]
  if type(data) ~= "table" or not data.active then return false end
  local values = type(data.values) == "table" and data.values or {}
  local amp = tonumber(values.amp)
  if tonumber(values.mute) == 1 or not amp or amp <= 0 then return false end
  local gated = S.lib.sequencer.SEQ.modes[values.seq_gate] == "gate" and (tonumber(values.seq_gate_floor) or 0) <= 0
  if gated or constants.GRAIN_MODE_OPTIONS[values.grain_mode] == "triggered" then return false end
  local source = data.source
  if source == constants.SOURCE_SYNTH then return true end
  if type(source) ~= "number" then return false end
  if source > constants.SOURCE_SYNTH and source < constants.SOURCE_INPUT then
    return filled[source - constants.SOURCE_SYNTH] == true
  end
  local read = source - constants.SOURCE_VOICE_FIRST + 1
  if read < 1 or read > constants.NUM_VOICES or seen[read] then return false end  -- the input, or a loop
  seen[read] = true
  return sounds(S, voices, read, filled, seen)
end

-- The buffer slots set.params fills: {[slot] = true} for each buf<n>_file
-- line naming a file (not empty, "-" or a folder)
local function filled_slots(S, lines)
  local filled = {}
  for slot = 1, S.constants.NUM_BUFFERS do
    local value = lines["buf" .. slot .. "_file"]
    if type(value) == "string" and value ~= "" and value ~= "-" and value:sub(-1) ~= "/" then filled[slot] = true end
  end
  return filled
end

-- Each populated scene sounds with nothing plugged in: one voice at least
-- sounds (sounds, above), else a problem naming the scene
local function check_sounding(S, scenes, lines, problem)
  local filled = filled_slots(S, lines)
  for slot = 1, S.constants.NUM_SCENES do
    local scene = scenes[slot]
    if type(scene) == "table" and scene.populated then
      local voices = type(scene.data) == "table" and type(scene.data.voices) == "table" and scene.data.voices or {}
      local any = false
      for voice = 1, S.constants.NUM_VOICES do
        any = any or sounds(S, voices, voice, filled, {[voice] = true})
      end
      if not any then
        problem("sounds", "scene " .. slot .. " \"" .. tostring(scene.name) .. "\" can sound only with something plugged in: no"
          .. " active, unmuted voice with an amp above 0 plays its synth, a buffer slot the set fills, or a voice that does")
      end
    end
  end
end

-- The set's scenes checked; returns the slots ({} when unreadable)
local function check_scenes(S, set_dir, problem)
  local value, why = S.lib.data_files.read(set_dir .. files(S).scenes)
  if type(value) ~= "table" or type(value.scenes) ~= "table" then
    problem("scenes_file", files(S).scenes .. " cannot be read (" .. tostring(why) .. ")")
    return {}
  end
  local count = 0
  for slot = 1, S.constants.NUM_SCENES do
    local scene = value.scenes[slot]
    if type(scene) == "table" and scene.populated then
      count = count + 1
      local name = tostring(scene.name or "")
      if #name > RULES.name_max then
        problem("name_max", "scene " .. slot .. "'s name \"" .. name .. "\" is " .. #name .. " characters, at most " .. RULES.name_max)
      end
      local extra = extra_notes(S, scene)
      if extra > RULES.extra_notes then
        problem("extra_notes", "scene " .. slot .. " has " .. extra .. " extra notes, at most " .. RULES.extra_notes)
      end
    end
  end
  local counted = count .. " scenes, " .. RULES.min_scenes .. " to " .. RULES.max_scenes .. " allowed"
  if count < RULES.min_scenes then
    problem("min_scenes", counted)
  elseif count > RULES.max_scenes then
    problem("max_scenes", counted)
  end
  return value.scenes
end

-- A param's range on this (the standard) tier: low, high; nil for a param
-- with none (text, file). r.set's own reader, so the two never drift (#1904)
local range_of = recipe.range_of

-- The high tier's range of every param that has one, the widest any tier
-- takes (#2131): {[id] = {low, high}}, read once through the same reader in
-- a high-tier session of its own (opened while no other session is), or
-- nil and why. What an exempt line or entry is held to
local high_ranges
local function high_tier_ranges()
  if high_ranges then return high_ranges end
  local ranges = {}
  local ok, failure = in_session("high", function()
    for index = 1, #params.params do
      local param = params.params[index]
      local low, high
      if param.id then low, high = range_of(param) end
      if low then ranges[param.id] = {low, high} end
    end
    return true
  end)
  if not ok then return nil, "the high tier's ranges could not be read: " .. tostring(failure[1]) end
  high_ranges = ranges
  return ranges
end

-- The range a value of id is held to in the rules, its name and whether
-- it is the exempt one: an exempt id's the high tier's (wide,
-- high_tier_ranges'), else the standard tier's (low, high, this session's)
local function rule_range(id, low, high, wide)
  if exempt(id) and wide and wide[id] then return wide[id][1], wide[id][2], "the high tier's range", true end
  return low, high, "the standard tier's range", false
end

-- What norns would change in a value of an option or binary param, as the
-- rest of a problem's text, or nil: Option:set floors a fraction, and
-- Binary:set makes any value above 0 a 1 (#2083). The set.params lines and
-- the scenes' entries both read it (#2091), so one holds what the other does
local function discrete_fault(param, value)
  if param.t == params.tOPTION and value % 1 ~= 0 then
    return "is not a whole number (an option param: norns floors it)"
  elseif param.t == params.tBINARY and value ~= 0 and value ~= 1 then
    return "is not 0 or 1 (a binary param: norns makes any value above 0 a 1)"
  end
  return nil
end

-- What the script would round, or count and show otherwise, in a value of
-- a whole-number param, as the rest of a problem's text, or nil (#1906,
-- #2136): every number param is whole (the script's code counts it and
-- norns' Number steps it by 1; the load rounds a line, while a recall plays
-- a scene's fraction: a tempo of 120.5 runs the clock at 120.5 and SEQ
-- shows 121), and a control whose spec steps by a whole number holds only
-- multiples of it (ControlSpec rounds the rest). A control stepping by a
-- fraction rounds too, to a value that plays and shows alike: not checked.
-- line: the value is a set.params line's (else a scene's entry)
local function whole_fault(param, value, line)
  if param.t == params.tNUMBER and value % 1 ~= 0 then
    if line then return "is not a whole number (a number param: the load rounds it)" end
    return "is not a whole number (a number param: a recall plays the fraction, which the script shows and counts whole)"
  end
  local step = param.t == params.tCONTROL and param.controlspec and param.controlspec.step or 0
  if step >= 1 and step % 1 == 0 and value % step ~= 0 then
    return "is not a multiple of its step, " .. step .. " (a control: norns rounds it to its step)"
  end
  return nil
end

local function check_params(S, set_dir, problem, wide)
  local text = read_bytes(set_dir .. files(S).params)
  if not text then
    problem("params_file", files(S).params .. " cannot be read")
    return {}
  end
  local lines = S.lib.factory.parse_params(text)
  local ids = {}
  for id in pairs(lines) do ids[#ids + 1] = id end
  table.sort(ids)
  for _, id in ipairs(ids) do
    if S.lib.factory.is_rig(id) then problem("rig_line", "a rig line: " .. id) end
    local param = params.lookup[id] and params:lookup_param(id)
    local low, high
    if param then low, high = range_of(param) end
    -- an exempt line (RULES.standard_exempt) is held to the high tier's
    -- range in place of the standard tier's (#2131), every other rule the
    -- same (#2125)
    if low then
      local in_low, in_high, range_name, exempt_range = rule_range(id, low, high, wide)
      local raw = lines[id]
      local value = tonumber(raw) or (raw == "inf" and math.huge) or (raw == "-inf" and -math.huge) or nil
      local outside = value and (value < in_low or value > in_high) and ("the line " .. id .. " = " .. tostring(raw)
        .. " is outside " .. range_name .. " (" .. in_low .. " to " .. in_high .. ")")
      if value == nil then
        -- the loader skips it (#1905): no number, not a number out of range
        problem("line_number", "the line " .. id .. " = " .. tostring(raw) .. " holds no number")
      elseif outside and exempt_range then
        problem("exempt_range", outside)
      elseif outside then
        problem("line_range", outside)
      elseif whole_fault(param, value, true) then
        -- the set would play another value (#1906, #2136)
        problem("line_whole", "the line " .. id .. " = " .. tostring(lines[id]) .. " " .. whole_fault(param, value, true))
      elseif discrete_fault(param, value) then
        problem("line_discrete", "the line " .. id .. " = " .. tostring(lines[id]) .. " " .. discrete_fault(param, value))
      end
    end
  end
  return lines
end

-- Each populated scene's values inside the standard tier's ranges (#1362:
-- set.params is only the first scene's state): every number entry the
-- script lists for the scene (S.lib.scenes.scene_entries) whose param has
-- a range, but those RULES.standard_exempt names, held to the high tier's
-- range instead (wide, #2131), and an option's or a binary's entry a value
-- norns would not change (discrete_fault, #2091), an exempt entry's too
-- (#2125), and a whole-number param's entry whole (whole_fault, #2136); a
-- problem each
local function check_scene_ranges(S, scenes, problem, wide)
  for slot = 1, S.constants.NUM_SCENES do
    local scene = scenes[slot]
    if type(scene) == "table" and scene.populated and type(scene.data) == "table" then
      local ran, entries = pcall(S.lib.scenes.scene_entries, scene.data)
      for _, entry in ipairs(ran and entries or {}) do
        local param = type(entry.id) == "string" and params.lookup[entry.id] and params:lookup_param(entry.id)
        local low, high
        if param and type(entry.value) == "number" then low, high = range_of(param) end
        local in_low, in_high, range_name, exempt_range, outside
        if low then in_low, in_high, range_name, exempt_range = rule_range(entry.id, low, high, wide) end
        if low and (entry.value < in_low or entry.value > in_high) then
          outside = "scene " .. slot .. "'s " .. entry.id .. " = " .. exact_text(entry.value) .. " is outside "
            .. range_name .. " (" .. in_low .. " to " .. in_high .. ")"
        end
        if outside and exempt_range then
          problem("exempt_range", outside)
        elseif outside then
          problem("scene_range", outside)
        elseif low and whole_fault(param, entry.value, false) then
          problem("scene_whole", "scene " .. slot .. "'s " .. entry.id .. " = " .. exact_text(entry.value) .. " "
            .. whole_fault(param, entry.value, false))
        elseif low and discrete_fault(param, entry.value) then
          problem("scene_discrete", "scene " .. slot .. "'s " .. entry.id .. " = " .. exact_text(entry.value) .. " "
            .. discrete_fault(param, entry.value))
        end
      end
    end
  end
end

local function check_audio(S, set_dir, problem)
  local value, why = S.lib.data_files.read(set_dir .. files(S).samples)
  if value == nil and why == "missing" then return {} end
  if type(value) ~= "table" or type(value.files) ~= "table" then
    problem("samples_file", files(S).samples .. " cannot be read (" .. tostring(why) .. ")")
    return {}
  end
  local names, bytes = {}, 0
  for name in pairs(value.files) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local path = set_dir .. files(S).audio .. name
    local where = files(S).audio .. name
    local info, reason, refused = wav.info(path)
    if not info and refused == wav.REFUSED_BITS then
      -- the reader takes only its own depth (RULES.bits is wav.BITS): its
      -- refusal of another, by its code, is the bits rule's, not a missing or
      -- unreadable file's (#2135)
      problem("bits", where .. ": " .. tostring(reason))
    elseif not info then
      problem("sample", where .. ": " .. tostring(reason))
    else
      bytes = bytes + #(read_bytes(path) or "")
      if info.rate ~= RULES.rate then problem("rate", where .. " is " .. info.rate .. " Hz, not " .. RULES.rate) end
      if info.channels > RULES.max_channels then problem("max_channels", where .. " has " .. info.channels .. " channels") end
      local seconds = info.frames / info.rate
      if seconds > RULES.max_seconds + RULES.seconds_tolerance then
        problem("max_seconds", string.format("%s is %.1f s, at most %d", where, seconds, RULES.max_seconds))
      end
      if info.peak > RULES.peak then problem("peak", string.format("%s has peak %.3f, at most %.3f", where, info.peak, RULES.peak)) end
    end
  end
  if bytes > RULES.max_bytes then problem("max_bytes", "the audio is " .. bytes .. " bytes, at most " .. RULES.max_bytes) end
  return names
end

local function scene_label(S, slot) return "S" .. slot .. " \"" .. tostring(S.scenes[slot].name) .. "\"" end

-- The chances a step can come from, in the order a step is named by
-- (the first that allows it): each its param, and how a line says it
local TOUR_CHANCES = {
  {kind = "next", param = "scene_chance_next", label = "forward, by next"},
  {kind = "previous", param = "scene_chance_previous", label = "backward, by previous"},
  {kind = "random", param = "scene_chance_random", label = "a draw, by random"},
}

-- The steps of a tour over slots (the playable slots of its sequence, in
-- order) the sequencer's chances can take, each {from, to, chance,
-- allowed} once: chance the first that allows it (its name), allowed every
-- chance kind that does (what must go to 0 for the step never to be
-- taken): to the next slot (wrapping) when next is above 0, to the
-- previous (wrapping) when previous is above 0, and every ordered pair of
-- two slots when random is above 0 (lib/scenes.lua's next_slot draws by
-- the three)
local function tour_steps(slots, chances)
  local steps, by_name = {}, {}
  local function add(from, to, chance)
    local name = from .. ">" .. to
    if from == to then return end
    if not by_name[name] then
      by_name[name] = {from = from, to = to, chance = chance, allowed = {}}
      steps[#steps + 1] = by_name[name]
    end
    by_name[name].allowed[chance.kind] = true
  end
  local count = #slots
  for position, from in ipairs(slots) do
    if chances.next > 0 then add(from, slots[position % count + 1], TOUR_CHANCES[1]) end
  end
  for position, from in ipairs(slots) do
    if chances.previous > 0 then add(from, slots[(position - 2) % count + 1], TOUR_CHANCES[2]) end
  end
  if chances.random > 0 then
    for _, from in ipairs(slots) do
      for _, to in ipairs(slots) do add(from, to, TOUR_CHANCES[3]) end
    end
  end
  return steps
end

-- A toured set's fades (#1346), with its scene sequencer on: the set
-- loaded through the loader, the sequencer then stopped, and every step its
-- chances can take over the playable slots of 1 to scene_sequence_length
-- (tour_steps; the slots and the chances are the set's, read from the
-- script) walked by an instant recall of the scene it leaves. The fade's
-- targets are the script's own (scene_transition_targets, the list a fade
-- steps, read from the params as the recall left them): for a voice that
-- runs before the step and is stopped after it, each target whose start
-- and end differ is a problem (it is heard drifting out). A voice the
-- step starts is started at the fade's end with its scene's exact values
-- (apply_entries), so it is never heard moving: not checked. A voice that
-- runs in both with another type is a cut. A voice that runs in both with
-- the same type glides, which a scene may mean: not checked. Each line names the chance
-- its step comes from; when every problem is on a step only previous or
-- random allows, one last line says so: with those at 0 the forward tour
-- is clean
local function check_tour(s, dir, key, index, problem)
  local S = s.S
  local function tour_problem(rule, text) problem(rule, "tour " .. text) end
  local faulty = {}  -- every chance kind that allows a step holding a problem
  local cut = false  -- whether a step holds a cut (the closing line's rule: a cut's, else a fade's)
  local why = install_set(s, dir, key, find_entry(index, key) or {name = key, version = 1})
  if why then return tour_problem(verify.TOOL_ERROR, "not walked: " .. why) end
  if not S.lib.factory.load(key) then return tour_problem(verify.TOOL_ERROR, "not walked: the set did not load") end
  s:settle()
  params:set("scene_sequencer_enabled", 0)  -- the walk makes every recall itself
  local slots = S.lib.scenes.playable_slots(1, params:get("scene_sequence_length"))
  local chances = {next = params:get("scene_chance_next"), previous = params:get("scene_chance_previous"),
    random = params:get("scene_chance_random")}
  for _, step in ipairs(tour_steps(slots, chances)) do
    local from, to = step.from, step.to
    recall_scene(from, 0)
    local label = scene_label(S, from) .. " -> " .. scene_label(S, to) .. " (" .. step.chance.label .. "): "
    local function step_problem(rule, text)
      for kind in pairs(step.allowed) do faulty[kind] = true end
      cut = cut or rule == "tour_cut"
      tour_problem(rule, label .. text)
    end
    local before, after = S.scenes[from].data.voices, S.scenes[to].data.voices
    local targets = scene_transition_targets(S.scenes[to].data)
    for voice = 1, S.constants.NUM_VOICES do
      local was, will = before[voice].active == true, after[voice].active == true
      if was and will and before[voice].type ~= after[voice].type then
        step_problem("tour_cut", "voice " .. voice .. " changes type while it runs (" .. tostring(before[voice].type)
          .. " -> " .. tostring(after[voice].type) .. "): it is cut at the fade's end")
      elseif was and not will then
        for _, target in ipairs(targets) do
          if target.voice == voice and differ(target.start, target.target) then
            step_problem("tour_epsilon", "voice " .. voice .. " runs only in S" .. from .. ": " .. target.id .. " fades from "
              .. exact_text(target.start) .. " to " .. exact_text(target.target))
          end
        end
      end
    end
  end
  if next(faulty) and not faulty.next then
    local names = {}
    for _, chance in ipairs(TOUR_CHANCES) do
      if faulty[chance.kind] then names[#names + 1] = chance.param end
    end
    local closing = "every tour problem is on a step only " .. table.concat(names, " or ") .. " allows: with "
      .. (#names > 1 and "them" or "it") .. " at 0 the forward tour is clean"
    if cut then problem("tour_cut", closing) else problem("tour_epsilon", closing) end
  end
end

function verify.rules(dir, key, index)
  dir = folder(dir)
  local problems = {}
  local rules, known = {}, {[verify.TOOL_ERROR] = true}
  for name in pairs(RULES) do known[name] = true end
  for _, name in ipairs(verify.RULE_NAMES) do known[name] = true end
  -- each problem beside its rule's name (#2135), one verify lists
  local function problem(rule, text)
    if not known[rule] then error("verify.rules: a problem of a rule verify does not list: " .. tostring(rule), 2) end
    problems[#problems + 1] = key .. ": " .. text
    rules[#rules + 1] = rule
  end
  local set_dir = dir .. key .. "/"
  -- read before the rules' session: one session at a time
  local wide, wide_why = high_tier_ranges()
  if wide_why then problem(verify.TOOL_ERROR, wide_why) end
  local ok, failure = in_session("standard", function(s)
    local S = s.S
    local _, index_why = read_index(s, dir)  -- the real file, as the loader reads it (#1357)
    if index_why then problem("index", index_why) end
    local scenes = check_scenes(S, set_dir, problem)
    local lines = check_params(S, set_dir, problem, wide)
    check_scene_ranges(S, scenes, problem, wide)
    check_sounding(S, scenes, lines, problem)
    local audio = check_audio(S, set_dir, problem)
    -- the sequencer's line as the loader takes it (a number: "1.0" turns it on too, #1362)
    local toured = tonumber(lines.scene_sequencer_enabled) == 1
    if type(index) == "table" and index.first_run == key then
      if #audio > 0 then problem("first_run_audio", "the first-run set has audio") end
      if not toured then problem("first_run_sequencer", "the first-run set leaves the scene sequencer off") end
    end
    if toured then check_tour(s, dir, key, index, problem) end
    -- the errors the session claimed (the tour's load, settles and recalls
    -- among them), which no other check reads (#1362)
    for _, err in ipairs(s:take_errors()) do problem(verify.TOOL_ERROR, "the rules' session: " .. err) end
    return true
  end)
  if not ok then
    for _, text in ipairs(failure) do problem(verify.TOOL_ERROR, text) end
  end
  return #problems == 0, problems, rules
end

package.loaded[REGISTRY_KEY] = verify
return verify
