-- tools/factory/lib/recipe.lua
-- A recipe's helpers (4.0, design section 4): each a thin call of the
-- script's own function in an open session (the facts' list,
-- docs/design/4.0-facts/factory.md section 2). None writes a data table.
-- The script's setters return silently on a bad argument, so every helper
-- reads the value back and raises, naming itself and its arguments, when it
-- did not take. Loaded with dofile:
--   local r = dofile("tools/factory/lib/recipe.lua").helpers(session)
-- A recipe file returns {key = <string>, name = <string>, version = 1,
-- audio = {<name>, ...}, build = function(r) ... end}.

local REGISTRY_KEY = "factory_tool.recipe"
if package.loaded[REGISTRY_KEY] then return package.loaded[REGISTRY_KEY] end

local recipe = {}

-- The helpers' names, in the order the notes give them
recipe.NAMES = {"set", "voice", "step", "pattern", "macro", "route", "lfo_home", "file", "lane_length", "letter", "letters",
  "tuning", "scene"}

-- The record fields r.file sets through S.lib.samples.set, in order (mode
-- before count, so the slices are made from both)
local FILE_FIELDS = {"tempo", "key", "normalize", "mode", "count"}
local FILE_SETTINGS = {tempo = true, key = true, normalize = true, mode = true, count = true, markers = true}
local SLICE_MODES = {off = 1, equal = 2, transients = 3}

-- A value as a helper's message shows it
local function shown(value)
  if type(value) == "string" then return string.format("%q", value) end
  if type(value) ~= "table" then return tostring(value) end
  local keys = {}
  for key in pairs(value) do keys[#keys + 1] = key end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local parts = {}
  for _, key in ipairs(keys) do
    parts[#parts + 1] = (type(key) == "number" and "" or (tostring(key) .. " = ")) .. shown(value[key])
  end
  return "{" .. table.concat(parts, ", ") .. "}"
end

local function same_list(a, b)
  if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then return false end
  for index = 1, #a do
    if a[index] ~= b[index] then return false end
  end
  return true
end

-- A helper's arguments, nils kept (LuaJIT has no table.pack)
local function pack(...) return {n = select("#", ...), ...} end

local function whole(value) return type(value) == "number" and value == math.floor(value) end

-- The tolerance a param's read-back of value is held to: a control's step
-- (a control stores its value rounded to it; its quantum is only an
-- encoder turn's size), plus a small part of the value for the float
-- error of its spec's map and unmap. It hides a clip by less than a step,
-- so the range is checked first (recipe.range_of, #1904)
local function tolerance(param, value)
  local epsilon = 1e-9 * math.max(1, math.abs(value))
  local spec = param.controlspec
  return epsilon + (spec and spec.step or 0)
end

-- A param's range in the open session, as the script clips to it: low,
-- high; nil for a param with none (text, file). r.set and verify's rules
-- both read it here, so what one refuses the other does (#1904)
function recipe.range_of(param)
  local spec = param.controlspec
  if spec then return math.min(spec.minval, spec.maxval), math.max(spec.minval, spec.maxval) end
  if param.t == params.tNUMBER then return param.min, param.max end
  if param.t == params.tOPTION then return 1, param.count end
  if param.t == params.tBINARY then return 0, 1 end
  return nil
end

function recipe.helpers(session)
  local S = session.S
  local NUM_VOICES = S.constants.NUM_VOICES
  local PATTERN_LENGTH = S.constants.PATTERN_LENGTH
  local r = {}

  -- raise naming the helper, its arguments and why
  local function refuse(name, args, why)
    local parts = {}
    for index = 1, args.n do parts[index] = shown(args[index]) end
    error("r." .. name .. "(" .. table.concat(parts, ", ") .. "): " .. why, 3)
  end

  local function check_voice(name, args, voice)
    if not whole(voice) or voice < 1 or voice > NUM_VOICES then refuse(name, args, "no voice " .. tostring(voice)) end
  end

  -- params:set and its read-back: why it did not take, or nil
  local function set_param(id, value)
    local param = type(id) == "string" and params.lookup[id] and params:lookup_param(id)
    if not param then return "no param " .. tostring(id) end
    if param.t == params.tFILE then return "a file param: use r.file" end
    -- a value outside the range is refused however small the overshoot:
    -- the script would clip it, by less than the read-back's tolerance
    local low, high = recipe.range_of(param)
    if low and type(value) == "number" and (value ~= value or value < low or value > high) then
      return "outside its range (" .. low .. " to " .. high .. ")"
    end
    -- a number param stores a fraction as given (norns' Number:set clamps,
    -- never rounds), and its set.params line would then be one the loader
    -- rounds (#1906)
    if param.t == params.tNUMBER and type(value) == "number" and value % 1 ~= 0 then
      return "not a whole number (a number param holds whole numbers)"
    end
    params:set(id, value)
    local got = params:get(id)
    if type(value) == "number" and type(got) == "number" then
      if math.abs(got - value) > tolerance(param, value) then return "it holds " .. tostring(got) end
    elseif got ~= value then
      return "it holds " .. shown(got)
    end
    return nil
  end

  function r.set(id, value)
    local args = pack(id, value)
    local why = set_param(id, value)
    if why then refuse("set", args, why) end
  end

  function r.voice(i, on)
    local args = pack(i, on)
    check_voice("voice", args, i)
    if type(on) ~= "boolean" then refuse("voice", args, "on is true or false") end
    if S.voices[i].active ~= on then toggle_voice(i) end
    if S.voices[i].active ~= on then refuse("voice", args, "the voice did not " .. (on and "start" or "stop")) end
  end

  local function set_step(name, args, voice, step, level, attrs)
    S.lib.sequencer.set_level(voice, step, level)
    if S.patterns[voice][step] ~= level then refuse(name, args, "step " .. tostring(step) .. " holds " ..
      tostring(S.patterns[voice][step])) end
    if attrs == nil then return end
    if type(attrs) ~= "table" then refuse(name, args, "attrs is a table or nil") end
    if attrs.clear ~= nil and type(attrs.clear) ~= "boolean" then
      refuse(name, args, "clear is true, false or absent")
    end
    -- clear = false is no clear, as absent is (a recipe may pass a flag);
    -- clear = true: every attribute the step holds goes first (each set to
    -- nil, as the script clears one), so the step keeps only what attrs gives
    if attrs.clear then
      local held = {}
      for key in pairs(S.pattern_steps[voice][step] or {}) do held[#held + 1] = key end
      for _, key in ipairs(held) do S.lib.sequencer.set_step_attr(voice, step, key, nil) end
      if S.pattern_steps[voice][step] ~= nil then refuse(name, args, "the step still holds attributes") end
    end
    local keys = {}
    for key in pairs(attrs) do
      if key ~= "clear" then keys[#keys + 1] = key end
    end
    table.sort(keys)
    for _, key in ipairs(keys) do
      local value = attrs[key]
      S.lib.sequencer.set_step_attr(voice, step, key, value)
      local got = S.lib.sequencer.step_attr(voice, step, key)
      -- an empty notes list clears the step's notes: the script stores none
      -- (set_step_attr), so it reads back as nil
      local wanted = value
      if type(value) == "table" and next(value) == nil then wanted = nil end
      local took = (type(wanted) == "table" and same_list(got, wanted)) or got == wanted
      if not took then refuse(name, args, "the step's " .. tostring(key) .. " holds " .. shown(got)) end
    end
  end

  function r.step(voice, step, level, attrs)
    local args = pack(voice, step, level, attrs)
    check_voice("step", args, voice)
    if not whole(step) or step < 1 or step > PATTERN_LENGTH then refuse("step", args, "no step " .. tostring(step)) end
    set_step("step", args, voice, step, level, attrs)
  end

  function r.pattern(voice, levels)
    local args = pack(voice, levels)
    check_voice("pattern", args, voice)
    if type(levels) ~= "table" or #levels ~= PATTERN_LENGTH then
      refuse("pattern", args, "levels is a list of " .. PATTERN_LENGTH)
    end
    for step = 1, PATTERN_LENGTH do set_step("pattern", args, voice, step, levels[step]) end
  end

  function r.macro(m, k, id, low, high)
    local args = pack(m, k, id, low, high)
    if not S.lib.macros.set_target(m, k, id, low, high) then refuse("macro", args, "the macro refused it") end
    local row = (S.lib.macros.targets(m) or {})[k]
    if not (row and row.id == id and math.abs(row.min - low) < 1e-9 and math.abs(row.max - high) < 1e-9) then
      refuse("macro", args, "the row holds " .. shown(row))
    end
  end

  function r.route(k, source_key, dest_id, depth)
    local args = pack(k, source_key, dest_id, depth)
    local matrix = S.lib.matrix
    if S.lib.mod_sources.get(source_key) == nil then refuse("route", args, "no source " .. tostring(source_key)) end
    local known = false
    for _, id in ipairs(matrix.destination_ids()) do known = known or id == dest_id end
    if not known then refuse("route", args, "no destination " .. tostring(dest_id)) end
    if not matrix.set_routing(k, source_key, dest_id) then refuse("route", args, "the matrix refused it") end
    local routing = matrix.routing(k)
    if not (routing and routing.source == source_key and routing.dest == dest_id) then
      refuse("route", args, "the routing holds " .. shown(routing))
    end
    local why = set_param("matrix_" .. k .. "_depth", depth)
    if why then refuse("route", args, "its depth: " .. why) end
  end

  function r.lfo_home(n, dest_id)
    local args = pack(n, dest_id)
    local matrix = S.lib.matrix
    if not matrix.home_known(dest_id) then refuse("lfo_home", args, "no LFO destination " .. tostring(dest_id)) end
    if not matrix.set_home(n, dest_id) or matrix.home(n) ~= dest_id then
      refuse("lfo_home", args, "the home holds " .. shown(matrix.home(n)))
    end
  end

  -- Load the session's audio name into the slot (its file param, whose
  -- action loads it), let the engine's answer settle it, then set its
  -- record: the frames and rate of the file (the stub's engine writes no
  -- peaks file, so the slices are cut from these), the fields, then the
  -- slices: markers given (an edit), else equal ones from mode and count
  function r.file(slot, name, settings)
    local args = pack(slot, name, settings)
    settings = settings or {}
    if type(settings) ~= "table" then refuse("file", args, "settings is a table or nil") end
    for key in pairs(settings) do
      if not FILE_SETTINGS[key] then refuse("file", args, "no setting " .. tostring(key)) end
    end
    local path = session:audio_path(name)
    if not path then refuse("file", args, "the session has no audio " .. tostring(name)) end
    if not S.lib.buffers.valid_buffer_slot(slot) then refuse("file", args, "no slot " .. tostring(slot)) end
    params:set("buf" .. slot .. "_file", path)
    session:settle()
    if S.buffers[slot].path ~= path or S.lib.buffers.status(slot) ~= "loaded" then
      refuse("file", args, "the slot holds " .. tostring(S.buffers[slot].path) .. " (" .. tostring(S.lib.buffers.status(slot)) .. ")")
    end
    local samples = S.lib.samples
    local channels, frames, rate = audio.file_info(path)
    if not (channels and channels > 0 and samples.set(slot, "frames", frames) and samples.set(slot, "rate", rate)) then
      refuse("file", args, "its frames and rate were not taken")
    end
    for _, field in ipairs(FILE_FIELDS) do
      if settings[field] ~= nil then
        if not samples.set(slot, field, settings[field]) or samples.settings(slot)[field] ~= settings[field] then
          refuse("file", args, "its " .. field .. " was not taken")
        end
      end
    end
    local mode = samples.settings(slot).mode
    if settings.markers ~= nil then
      if not S.lib.slices.set_markers(slot, settings.markers, true)
          or not same_list(samples.settings(slot).markers, settings.markers) then
        refuse("file", args, "its markers hold " .. shown(samples.settings(slot).markers))
      end
    elseif mode == SLICE_MODES.equal then
      if not S.lib.slices.make(slot) or S.lib.slices.count(slot) ~= samples.settings(slot).count then
        refuse("file", args, "its equal slices were not made (" .. S.lib.slices.count(slot) .. ")")
      end
    elseif mode == SLICE_MODES.transients then
      refuse("file", args, "transient slices need the engine's analysis: give markers")
    end
    session:settle()
  end

  function r.lane_length(voice, lane, length)
    local args = pack(voice, lane, length)
    check_voice("lane_length", args, voice)
    S.lib.lanes.set_length(voice, lane, length)
    if S.lib.lanes.length(voice, lane) ~= length then
      refuse("lane_length", args, "the lane's length is " .. tostring(S.lib.lanes.length(voice, lane)))
    end
  end

  function r.letters(voice, order)
    local args = pack(voice, order)
    check_voice("letters", args, voice)
    S.lib.pattern_letters.set_order(voice, order)
    local got = S.lib.pattern_letters.order(voice)
    if not same_list(got, order) then refuse("letters", args, "the order holds " .. shown(got)) end
  end

  -- Switch the voice to a letter now (the patterns are stopped during a
  -- build): the playing pattern is stored under its letter, and r.step,
  -- r.pattern and r.lane_length then write the letter's own (a letter
  -- never used starts as a copy of the playing one)
  function r.letter(voice, letter)
    local args = pack(voice, letter)
    check_voice("letter", args, voice)
    local known = false
    for _, name in ipairs(S.lib.pattern_letters.LETTERS) do known = known or name == letter end
    if not known then refuse("letter", args, "no letter " .. tostring(letter)) end
    S.lib.pattern_letters.switch_now(voice, letter)
    local current = S.lib.pattern_letters.current(voice)
    if current ~= letter then refuse("letter", args, "the voice plays " .. tostring(current)) end
  end

  function r.tuning(name)
    local args = pack(name)
    local tuning = S.lib.tuning
    for _, entry in ipairs(tuning.built_ins()) do
      if entry.name == name then
        tuning.select(entry)
        if tuning.name() ~= name then refuse("tuning", args, "the tuning is " .. tostring(tuning.name())) end
        return
      end
    end
    refuse("tuning", args, "no built-in tuning of that name")
  end

  function r.scene(n, name)
    local args = pack(n, name)
    local scenes = S.lib.scenes
    if not scenes.save(n) then refuse("scene", args, "no scene slot " .. tostring(n)) end
    if not scenes.set_name(n, name) or scenes.name(n) ~= name then
      refuse("scene", args, "its name holds " .. shown(scenes.name(n)))
    end
    if not S.scenes[n].populated then refuse("scene", args, "the slot is not populated") end
  end

  return r
end

package.loaded[REGISTRY_KEY] = recipe
return recipe
