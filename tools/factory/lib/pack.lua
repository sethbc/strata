-- tools/factory/lib/pack.lua
-- The packer (4.0, design section 4): a PSET's files to a set folder, the
-- same for a draft (build, amend) and a tuned PSET pulled from a norns
-- (device.sh pull):
--   pack.set(source, key, name, version, out_dir) -> ok, problems
--     in a high-tier session of its own (one at a time: none may be open);
--   pack.write(S, source, key, name, version, out_dir) -> ok, problems
--     the same inside the session already open (build's and amend's).
-- source = {pset = <strata-NN.pset>, data_dir = <the folder holding it,
-- samples.data, buffers.data and performance_active.data>, audio_root = <a
-- local copy of the device's dust/audio/>, audio_prefix = <the absolute
-- path the device's dust/audio/ had: a buffer line's path less it is read
-- under audio_root; default pack.DEVICE_AUDIO, a norns'>, rendered = <the
-- folder of the set's rendered samples>}. The set goes to
-- <out_dir>/<key>/, which must not exist yet: set.params (the lines the
-- loader would apply, a buffer line as its file's bare name), the five side
-- files byte for byte, set.samples.data (samples.data's record for each
-- file at start 0) and audio/ (each file from rendered, the one a set
-- ships; the copy under audio_root is only compared with it). Every refusal
-- is found before anything is written, so a refused pack writes nothing.
-- Writes with io.write, never print (#1321).

local here = debug.getinfo(1, "S").source:match("^@(.-)[^/]*$")
local REGISTRY_KEY = "factory_tool.pack"
if package.loaded[REGISTRY_KEY] then return package.loaded[REGISTRY_KEY] end

local session = dofile(here .. "session.lua")

local pack = {}

-- A norns' dust/audio/ (device.sh pull reads the same prefix)
pack.DEVICE_AUDIO = "/home/we/dust/audio/"

-- The voice keys the drift walks (lib/mutation.lua's drift_update, on its
-- 10 Hz metro, for every running unlocked voice: grain_pitch, and buf_pos
-- on a buffer voice), which the script does not list: the pack command
-- sums up a pulled PSET's drifted lines in one note (#1354). A test runs
-- drift_update and fails if it walks a key not named here
pack.DRIFT_KEYS = {"grain_pitch", "buf_pos"}

-- (the side files are asked of the script: side_names)
local PACK = {
  side_probe = "factory-side-probe/",  -- under the session's data folder
  buffer_line = "^buf(%d+)_file$",
  active_file = "performance_active.data",
  samples_file = "samples.data",
  buffers_file = "buffers.data",
  refused_tier = "standard",
}

local function shell_quote(text) return "'" .. tostring(text):gsub("'", "'\\''") .. "'" end
local function succeeded(status, _, code) return status == true or status == 0 or code == 0 end
local function folder(dir) return (dir:sub(-1) == "/") and dir or (dir .. "/") end

local function read_bytes(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local bytes = file:read("*a")
  file:close()
  return bytes
end

local function write_bytes(path, bytes)
  local file, problem = io.open(path, "wb")
  if not file then error("cannot write " .. path .. ": " .. tostring(problem), 0) end
  local written, write_problem = file:write(bytes)
  local closed = file:close()
  if not written or not closed then error("cannot write " .. path .. ": " .. tostring(write_problem), 0) end
end

local function exists(path)
  local file = io.open(path, "rb")
  if file then file:close() end
  return file ~= nil
end

-- Whether the loader would apply a PSET line for id (lib/factory.lua's
-- own tests decide: is_rig, record_param_ids, sound_param)
local function kept(S, strata, id)
  return not S.lib.factory.is_rig(id) and params.lookup[id] ~= nil and strata[id] == true
    and S.lib.factory.sound_param(params:lookup_param(id))
end

-- Why the bare name cannot be a set's file, or nil, asked of the loader:
-- its file name rule (S.lib.factory.is_file_name), and its line reader
-- (S.lib.params_setup.pset_line), which must give the name back from its
-- set.params line as it is (a leading space or a line break would not)
local function name_problem(S, slot, name)
  local _, read = S.lib.params_setup.pset_line('"buf' .. slot .. '_file": ' .. name)
  if not S.lib.factory.is_file_name(name) or name:find("[\r\n]") or read ~= name then
    return "slot " .. slot .. " names the file \"" .. name .. "\", which the loader would read from a set.params"
      .. " line as \"" .. tostring(read) .. "\": rename the sample so its name has no leading space or line break"
  end
  return nil
end

-- A PSET's side files, asked of the script (#1362): of the hooks the
-- loader reads a set's side files through (FACTORY.pset_hooks), those
-- whose file params:write makes beside a PSET (<base>.<name>.data), found
-- by a probe PSET the session writes in a folder of its data folder,
-- removed after (two of the hooks, morph and voice_presets, write none):
-- the names, in the loader's order
-- (the re-review) every hook of those that writes (its write field: five
-- today) must leave its file, or its name is a problem: a write the script
-- refused (may_write) never drops a side file silently. The names, and
-- the problems
local function side_names(S)
  local probe = norns.state.data .. PACK.side_probe
  if not succeeded(os.execute("mkdir -p " .. shell_quote(probe))) then error("cannot make " .. probe, 0) end
  params:write(probe .. "probe.pset")
  local writes = {}
  for _, hook in ipairs(S.registry.pset_hooks) do
    if type(hook.write) == "function" then writes[hook.name] = true end
  end
  local names, problems = {}, {}
  for _, name in ipairs(S.lib.factory.FACTORY.pset_hooks) do
    if exists(probe .. "probe." .. name .. ".data") then
      names[#names + 1] = name
    elseif writes[name] then
      problems[#problems + 1] = "the script's own PSET write made no " .. name .. " side file (its hook writes one):"
        .. " the set would lose it"
    end
  end
  session.helpers().remove_tree(probe)
  return names, problems
end

-- The data folder's active tier, or nil and why
local function active_tier(S, data_dir)
  local text = read_bytes(data_dir .. PACK.active_file)
  if not text then return nil, "the data folder has no " .. PACK.active_file .. ": pull it with the PSET" end
  local active = S.lib.performance.parse_active_text(text)
  if not active then return nil, data_dir .. PACK.active_file .. " is not one the script reads" end
  return active.tier
end

-- A data file of the data folder through the script's own reader: its
-- value, false when it is missing, or nil and why
local function read_data(S, path)
  local value, problem, detail = S.lib.data_files.read(path)
  if value == nil and problem == "missing" then return false end
  if value == nil then return nil, path .. " cannot be read: " .. tostring(detail or problem) end
  return value
end

-- samples.data's record for path at start 0: a copy, or {} (defaults)
local function sample_record(samples, path)
  for _, entry in ipairs(type(samples) == "table" and type(samples.files) == "table" and samples.files or {}) do
    if type(entry) == "table" and entry.path == path and entry.start == 0 and type(entry.settings) == "table" then
      local copy = {}
      for field, value in pairs(entry.settings) do copy[field] = value end
      return copy
    end
  end
  return {}
end

-- The take folder's path under the device's dust/audio/ (the script's
-- scratch_take_path, read in this session against its own _path.audio)
local function take_folder()
  local path = scratch_take_path(1)
  return path:sub(#_path.audio + 1):match("^(.*/)")
end

-- One buffer line checked: the file's record and name, or nil and the
-- problem. value is the line's path on the device
local function check_slot(context, slot, value)
  local S, source = context.S, context.source
  local prefix = source.audio_prefix
  if value:sub(1, #prefix) ~= prefix then
    return nil, "slot " .. slot .. " names " .. value .. ", outside the device's audio folder " .. prefix
  end
  local relative = value:sub(#prefix + 1)
  local takes = take_folder()
  if relative:sub(1, #takes) == takes then
    return nil, "slot " .. slot .. " holds a take (" .. relative .. "): a set ships only its rendered samples"
  end
  local name = relative:match("[^/]*$")
  local problem = name_problem(S, slot, name)
  if problem then return nil, problem end
  local rendered = read_bytes(source.rendered .. name)
  if not rendered then
    return nil, "slot " .. slot .. " names " .. name .. ", which is not one of the set's rendered samples ("
      .. source.rendered .. ")"
  end
  local copy = read_bytes(source.audio_root .. relative)
  if not copy then return nil, "slot " .. slot .. " names " .. relative .. ", which is not under " .. source.audio_root end
  if copy ~= rendered then
    return nil, "slot " .. slot .. ": the device's " .. relative .. " differs in bytes from the rendered " .. name
      .. ": the device was not playing what the repository would ship"
  end
  local buffers = context.buffers
  if not buffers then
    return nil, "slot " .. slot .. ": the data folder has no " .. PACK.buffers_file .. ", so its start is unknown"
  end
  local paths, starts = type(buffers.paths) == "table" and buffers.paths or {}, type(buffers.starts) == "table" and buffers.starts or {}
  if paths[slot] ~= value then
    return nil, "slot " .. slot .. ": " .. PACK.buffers_file .. " names " .. tostring(paths[slot]) .. ", not " .. value
      .. ", so the start the PSET played is unknown: load the PSET again and pull"
  end
  local start = tonumber(starts[slot]) or 0
  if start ~= 0 then
    return nil, "slot " .. slot .. " plays " .. name .. " from a start of " .. start .. " s, not 0: a set's file starts at 0"
  end
  return {name = name, path = value, record = sample_record(context.samples, value)}
end

-- Whether id matches a --drop pattern, or nil and the refusal when Lua
-- raises on it (a malformed pattern raises only on a subject that reaches
-- its bad element, so every find is guarded, not one try at the start)
local function drop_match(pattern, id)
  local ran, found = pcall(string.find, id, pattern)
  if not ran then return nil, "pack: --drop " .. pattern .. " is no Lua pattern: " .. tostring(found) end
  return found ~= nil
end

-- The first --drop pattern an id matches (source.drop), or nil; and the
-- refusal of a malformed one
local function dropping(context, id)
  for _, pattern in ipairs(context.source.drop) do
    local found, refusal = drop_match(pattern, id)
    if refusal then return nil, refusal end
    if found then return pattern end
  end
  return nil
end

-- The PSET's lines, checked: the set.params lines, the files ({[name] =
-- {path, record, slot}}), the problems and the notes (each line a --drop
-- pattern dropped on purpose, #1358)
local function read_lines(context, text)
  local S = context.S
  local strata = {}
  for _, id in ipairs(S.lib.params_setup.record_param_ids()) do strata[id] = true end
  local lines, files, problems, unknown, notes = {}, {}, {}, {}, {}
  for line in text:gmatch("[^\n]+") do
    local id, value = S.lib.params_setup.pset_line(line)
    local pattern, refusal
    if id then pattern, refusal = dropping(context, id) end
    if refusal then
      problems[#problems + 1] = refusal
      id = nil
    elseif pattern then
      notes[#notes + 1] = "dropped by --drop " .. pattern .. ": " .. id
      id = nil
    end
    -- an id the script does not know that is no rig id (#1358): a param
    -- renamed since the device's commit, whose tuned value would be lost
    if id and params.lookup[id] == nil and not S.lib.factory.is_rig(id) then unknown[#unknown + 1] = id end
    if id and kept(S, strata, id) then
      local slot = id:match(PACK.buffer_line)
      if not slot then
        lines[#lines + 1] = line
      elseif value ~= "" and value ~= "-" and value:sub(-1) ~= "/" then  -- an empty slot's line is dropped
        slot = tonumber(slot)
        local file, problem = check_slot(context, slot, value)
        local other = file and files[file.name]
        if file and other and other.path ~= file.path and S.lib.data_files.encode(other.record)
            ~= S.lib.data_files.encode(file.record) then
          problem = "slots " .. other.slot .. " and " .. slot .. " name two files called " .. file.name
            .. " with different settings (" .. other.path .. ", " .. file.path .. ")"
        end
        if problem then
          problems[#problems + 1] = problem
        else
          lines[#lines + 1] = '"' .. id .. '": ' .. file.name
          files[file.name] = other or {path = file.path, record = file.record, slot = slot}
        end
      end
    end
  end
  if #unknown > 0 then
    problems[#problems + 1] = "the PSET has lines for params the script does not know (" .. table.concat(unknown, ", ")
      .. "): the device ran another commit (load this one there, set them again and save), or a mod added them"
      .. " (drop a foreign mod's params on purpose with --drop and a Lua pattern of their ids, as --drop '^nb_')"
  end
  return lines, files, problems, notes
end

-- Each --drop pattern that matches one of the set's sound params (a
-- param the loader sets: a typo must not drop a tuned value), as problems
local function drop_problems(S, drop)
  local problems = {}
  local ids = S.lib.params_setup.record_param_ids()
  for _, pattern in ipairs(drop) do
    for _, id in ipairs(ids) do
      local found, refusal = drop_match(pattern, id)
      if refusal then
        problems[#problems + 1] = refusal
        break
      end
      if found and not S.lib.factory.is_rig(id) and S.lib.factory.sound_param(params:lookup_param(id)) then
        problems[#problems + 1] = "--drop " .. pattern .. " matches " .. id .. ", one of the set's sound params: a --drop"
          .. " pattern names only params the script does not have"
        break
      end
    end
  end
  return problems
end

-- The set written: the folder, set.params, the side files, the samples
-- file and the audio
local function write_set(context, lines, files, side_paths)
  local S, set_dir = context.S, context.set_dir
  local FACTORY = S.lib.factory.FACTORY
  if not succeeded(os.execute("mkdir -p " .. shell_quote(set_dir .. FACTORY.audio_folder))) then
    error("cannot make " .. set_dir, 0)
  end
  write_bytes(set_dir .. FACTORY.params_file, table.concat(lines, "\n") .. "\n")
  for name, path in pairs(side_paths) do
    write_bytes(set_dir .. FACTORY.side_base .. "." .. name .. ".data", read_bytes(path))
  end
  local records = {}
  for name, file in pairs(files) do records[name] = file.record end
  local written, why = S.lib.data_files.write(set_dir .. FACTORY.samples_file, {version = FACTORY.set_version, files = records})
  if not written then error(FACTORY.samples_file .. " not written: " .. tostring(why), 0) end
  for name in pairs(files) do
    write_bytes(set_dir .. FACTORY.audio_folder .. name, read_bytes(context.source.rendered .. name))
  end
end

-- The arguments checked: the source with its folders ending in /, or nil
-- and why
local function checked(source, key, name, version, out_dir, FACTORY)
  if type(source) ~= "table" then return nil, "pack: the source is no table" end
  for _, field in ipairs({"pset", "data_dir", "audio_root", "rendered"}) do
    if type(source[field]) ~= "string" or source[field] == "" then return nil, "pack: the source has no " .. field end
  end
  if type(key) ~= "string" or not key:match(FACTORY.key_pattern) then return nil, "pack: " .. tostring(key) .. " is no key" end
  if type(name) ~= "string" or name == "" or name:find("[\r\n]") then return nil, "pack: the set's name is no name" end
  if type(version) ~= "number" or version < 1 or version % 1 ~= 0 then return nil, "pack: the version is no whole number from 1" end
  if type(out_dir) ~= "string" or out_dir == "" then return nil, "pack: no folder to write the set into" end
  -- a write that fails halfway removes the set's folder (remove_tree, which
  -- takes only an absolute path inside the tool's temporary folder, with
  -- no . or .. segment): any other folder is refused before anything is
  -- written (#1362; build, pack and amend write into one there, then move)
  local root = session.helpers().data_root
  local dotted = ("/" .. out_dir .. "/"):find("/%.%.?/") ~= nil
  if dotted or out_dir:sub(1, #root) ~= root then
    return nil, "pack: " .. out_dir .. " is outside the tool's temporary folder " .. root .. " (or names . or ..):"
      .. " pack.write writes a set only there"
  end
  local drop = {}
  for _, pattern in ipairs(type(source.drop) == "table" and source.drop or {}) do
    if type(pattern) ~= "string" or pattern == "" or not pcall(string.find, "", pattern) then
      return nil, "pack: --drop " .. tostring(pattern) .. " is no Lua pattern"
    end
    drop[#drop + 1] = pattern
  end
  return {pset = source.pset, data_dir = folder(source.data_dir), audio_root = folder(source.audio_root),
    audio_prefix = folder(source.audio_prefix or pack.DEVICE_AUDIO), rendered = folder(source.rendered), drop = drop}
end

function pack.write(S, source, key, name, version, out_dir)
  local FACTORY = S.lib.factory.FACTORY
  local why
  source, why = checked(source, key, name, version, out_dir, FACTORY)
  if not source then return false, {why} end
  local set_dir = folder(out_dir) .. key .. "/"
  if exists(set_dir) then return false, {"pack: " .. set_dir .. " is there already"} end
  local tier, tier_problem = active_tier(S, source.data_dir)
  if not tier then return false, {tier_problem} end
  if tier == PACK.refused_tier then
    return false, {"the data folder's active tier is " .. tier .. ": pack a PSET saved on the high tier (a standard"
      .. " session clamps what the high tier has)"}
  end
  local text = read_bytes(source.pset)
  if not text then return false, {"no PSET " .. source.pset} end
  local problems = {}
  local samples, samples_problem = read_data(S, source.data_dir .. PACK.samples_file)
  local buffers, buffers_problem = read_data(S, source.data_dir .. PACK.buffers_file)
  for _, problem in ipairs({samples_problem, buffers_problem}) do problems[#problems + 1] = problem end
  local base = source.pset:gsub("%.pset$", "")
  local side_paths = {}
  local sides, side_problems = side_names(S)
  for _, problem in ipairs(side_problems) do problems[#problems + 1] = problem end
  for _, side in ipairs(sides) do
    side_paths[side] = base .. "." .. side .. ".data"
    if not exists(side_paths[side]) then problems[#problems + 1] = "the PSET has no " .. side_paths[side] end
  end
  for _, problem in ipairs(drop_problems(S, source.drop)) do problems[#problems + 1] = problem end
  local context = {S = S, source = source, samples = samples or nil, buffers = buffers or nil, set_dir = set_dir}
  local lines, files, slot_problems, notes = read_lines(context, text)
  for _, problem in ipairs(slot_problems) do problems[#problems + 1] = problem end
  if #problems > 0 then return false, problems end
  table.insert(lines, 1, "-- " .. name)
  local written, failure = pcall(write_set, context, lines, files, side_paths)
  if not written then
    session.helpers().remove_tree(set_dir)  -- no half a set (checked: inside the tool's temporary folder)
    return false, {tostring(failure)}
  end
  return true, {}, notes  -- the notes: the lines --drop dropped (#1358)
end

function pack.set(source, key, name, version, out_dir)
  local s = session.open({tier = "high"})
  local ok, done, problems, notes = pcall(pack.write, s.S, source, key, name, version, out_dir)
  s:close()
  if not ok then return false, {tostring(done)}, {} end
  return done, problems, notes or {}
end

package.loaded[REGISTRY_KEY] = pack
return pack
