-- tools/factory/lib/factory.lua
-- The factory build tool (4.0, design section 4), run with lua (5.3) from
-- the repository's root:
--   lua tools/factory/lib/factory.lua build <recipe.lua> --out <dir> [--audio <dir>] [--first-run]
--   lua tools/factory/lib/factory.lua verify <dir>
-- Exit status 0 only when every check passed; problems are written one a
-- line. --out is a factory folder: the set goes to <dir>/<key>/ and
-- <dir>/index.data gains or replaces the set's entry ({key, name,
-- version}), keeping the others; --first-run makes it the index's
-- first_run. build opens a high-tier session (session.lua), runs the
-- recipe with its helpers (recipe.lua), writes a PSET through params:write
-- (the hooks write the five side files), packs it into a temporary folder,
-- writes the index there, verifies the result (verify.lua) and only then
-- moves it into --out. Loaded with dofile, it is a table: build(recipe,
-- opts), verify(dir), main(args). Writes with io.write, never print (#1321).

local here = debug.getinfo(1, "S").source:match("^@(.-)[^/]*$")
local REGISTRY_KEY = "factory_tool.factory"
local main_args = {...}
if package.loaded[REGISTRY_KEY] then return package.loaded[REGISTRY_KEY] end
local factory = {}

local session = dofile(here .. "session.lua")
local recipe = dofile(here .. "recipe.lua")
local verify = dofile(here .. "verify.lua")
factory.session, factory.recipe, factory.verify_module = session, recipe, verify

local PACK = {
  pset = "factory-build.pset",
  side_files = {"scenes", "macros", "matrix", "gestures", "sequences"},
  buffer_line = "^buf(%d+)_file$",
  key_pattern = "^[%w_%-]+$",
}

local USAGE = "usage: lua tools/factory/lib/factory.lua build <recipe.lua> --out <dir> [--audio <dir>] [--first-run]\n"
  .. "       lua tools/factory/lib/factory.lua verify <dir>\n"

local function shell_quote(text) return "'" .. tostring(text):gsub("'", "'\\''") .. "'" end
local function succeeded(status, _, code) return status == true or status == 0 or code == 0 end
local function run(command) return succeeded(os.execute(command)) end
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

local function copy_file(source, destination)
  local bytes = read_bytes(source)
  if not bytes then error("cannot read " .. source, 0) end
  write_bytes(destination, bytes)
end

local function exists(path)
  local file = io.open(path, "rb")
  if file then file:close() end
  return file ~= nil
end

-- A recipe file's table, checked: {key, name, version, audio, build}
local function load_recipe(path)
  local ok, value = pcall(dofile, path)
  if not ok then error("the recipe " .. tostring(path) .. " cannot be read: " .. tostring(value), 0) end
  if type(value) ~= "table" then error("the recipe " .. path .. " returns no table", 0) end
  if type(value.key) ~= "string" or not value.key:match(PACK.key_pattern) then error("the recipe's key is no key", 0) end
  if type(value.name) ~= "string" then error("the recipe's name is no string", 0) end
  if type(value.version) ~= "number" or value.version < 1 or value.version % 1 ~= 0 then
    error("the recipe's version is no whole number from 1", 0)
  end
  if type(value.audio) ~= "table" then error("the recipe's audio is no list", 0) end
  if type(value.build) ~= "function" then error("the recipe's build is no function", 0) end
  return value
end

-- The recipe's audio: {[name] = path in audio_dir}, each a file there
local function audio_of(rec, audio_dir)
  local audio = {}
  for _, name in ipairs(rec.audio) do
    if type(name) ~= "string" or name:find("/", 1, true) then error("the recipe's audio names " .. tostring(name), 0) end
    if not audio_dir then error("the recipe has audio (" .. name .. "): give --audio <dir>", 0) end
    local path = folder(audio_dir) .. name
    if not exists(path) then error("no audio " .. path, 0) end
    audio[name] = path
  end
  return audio
end

-- Whether the loader would apply a PSET line for id (lib/factory.lua's
-- own tests decide: is_rig, record_param_ids, sound_param)
local function kept(S, strata, id)
  return not S.lib.factory.is_rig(id) and params.lookup[id] ~= nil and strata[id] == true
    and S.lib.factory.sound_param(params:lookup_param(id))
end

-- The local pack step (Task 3 replaces it with pack.lua): the PSET's lines
-- the loader would apply, buffer lines as bare names; the five side files
-- as set.*.data; set.samples.data from the session's records; the audio
local function pack(s, rec, sources, pset_path, set_dir)
  local S = s.S
  local strata = {}
  for _, id in ipairs(S.lib.params_setup.record_param_ids()) do strata[id] = true end
  local names = {}  -- the session's path of each audio file -> its name
  for name in pairs(sources) do names[s:audio_path(name)] = name end
  local text = read_bytes(pset_path)
  if not text then error("the PSET was not written: " .. pset_path, 0) end
  local lines, used, files = {"-- " .. rec.name}, {}, {}
  for line in text:gmatch("[^\n]+") do
    local id, value = S.lib.params_setup.pset_line(line)
    if id and kept(S, strata, id) then
      local slot = id:match(PACK.buffer_line)
      if slot then
        slot = tonumber(slot)
        local name = names[value]
        if name then
          lines[#lines + 1] = '"' .. id .. '": ' .. name
          if not used[name] then
            used[name] = true
            files[name] = S.lib.samples.snapshot(slot) or {}
          end
        elseif value ~= "-" and value:sub(-1) ~= "/" then
          error("slot " .. slot .. " holds audio that is not one of the recipe's: " .. tostring(value), 0)
        end
      else
        lines[#lines + 1] = line
      end
    end
  end
  if not run("mkdir -p " .. shell_quote(set_dir .. "audio")) then error("cannot make " .. set_dir, 0) end
  write_bytes(set_dir .. S.lib.factory.FACTORY.params_file, table.concat(lines, "\n") .. "\n")
  local base = pset_path:gsub("%.pset$", "")
  for _, name in ipairs(PACK.side_files) do
    copy_file(base .. "." .. name .. ".data", set_dir .. S.lib.factory.FACTORY.side_base .. "." .. name .. ".data")
  end
  local written, why = S.lib.data_files.write(set_dir .. S.lib.factory.FACTORY.samples_file,
    {version = S.lib.factory.FACTORY.set_version, files = files})
  if not written then error("set.samples.data not written: " .. tostring(why), 0) end
  for name in pairs(used) do copy_file(sources[name], set_dir .. "audio/" .. name) end
end

-- The index out_dir/index.data with the set's entry added or replaced
-- (the others kept, in order), first_run the set's when asked, else kept;
-- read and written by the script's own data files, into staging
local function write_index(S, out_dir, rec, first_run, staging)
  local version = S.lib.factory.FACTORY.index_version
  local index, problem, detail = S.lib.data_files.read(out_dir .. "index.data")
  if index == nil and problem ~= "missing" then
    error(out_dir .. "index.data cannot be read: " .. tostring(detail or problem), 0)
  end
  index = index or {version = version, sets = {}}
  if index.version ~= version or type(index.sets) ~= "table" then error(out_dir .. "index.data is no version " .. version .. " index", 0) end
  local sets, placed = {}, false
  for _, entry in ipairs(index.sets) do
    if type(entry) == "table" and entry.key == rec.key then
      sets[#sets + 1] = {key = rec.key, name = rec.name, version = rec.version}
      placed = true
    elseif type(entry) == "table" then
      sets[#sets + 1] = {key = entry.key, name = entry.name, version = entry.version}
    end
  end
  if not placed then sets[#sets + 1] = {key = rec.key, name = rec.name, version = rec.version} end
  local written = {version = version, sets = sets, first_run = first_run and rec.key or index.first_run}
  local done, why = S.lib.data_files.write(staging .. "index.data", written)
  if not done then error("index.data not written: " .. tostring(why), 0) end
  return written
end

-- The recipe run in a high-tier session and packed into staging: the
-- index written there. The session is closed on every path
local function make(rec, sources, opts, staging)
  local s = session.open({tier = "high", audio = sources})
  local ok, result = pcall(function()
    rec.build(recipe.helpers(s))
    s:settle()
    if #s.errors > 0 then error("the recipe's session reported errors:\n" .. table.concat(s.errors, "\n"), 0) end
    local pset_path = norns.state.data .. PACK.pset
    params:write(pset_path, rec.name)
    pack(s, rec, sources, pset_path, staging .. rec.key .. "/")
    return write_index(s.S, folder(opts.out), rec, opts.first_run, staging)
  end)
  s:close()
  if not ok then error(result, 0) end
  return result
end

-- A move across folders (mv: a copy when they are on two filesystems):
-- whether it worked. A field, so a test can make one fail
function factory.mv(from, to)
  return run("mv -f -- " .. shell_quote(from) .. " " .. shell_quote(to))
end

-- A rename inside one folder (atomic): whether it worked. A field, so a
-- test can make one fail
function factory.rename(from, to)
  return os.rename(from, to) == true
end

-- Move the staged set and index into out, leaving out as it was on any
-- failure. The new set and index first go beside the old ones under
-- hidden names (the moves that may copy across filesystems); then three
-- renames inside out put them in place, each undone if a later one
-- fails; the old set then goes to staging, removed with it. After a
-- failure the new set and index under their hidden names are moved back
-- into staging; the old set never is: if it could not be put back it
-- stays under its hidden name, and the error says where. When taking the
-- new set back out fails too, the error says it was left in place beside
-- the old index. Returns the notes of a move that worked: the old set's
-- folder, when it could not be cleared away
local function move_into(staging, out, key)
  if not run("mkdir -p " .. shell_quote(out)) then error("cannot make " .. out, 0) end
  local target, index = out .. key, out .. "index.data"
  local new_set, new_index, old_set = out .. "." .. key .. ".new", out .. ".index.data.new", out .. "." .. key .. ".old"
  if exists(old_set) then
    error("an earlier build left an old set of " .. key .. " at " .. old_set .. " (it either could not be put back"
      .. " after a failed build or could not be cleared away after one that worked; that build's message says"
      .. " which): look at it, then move it away or delete it", 0)
  end
  local function fail(why)
    for position, path in ipairs({new_set, new_index}) do
      if exists(path) then factory.mv(path, staging .. "left-" .. position) end
    end
    if exists(old_set) then why = why .. "; the old set could not be put back: it is at " .. old_set end
    error(why, 0)
  end
  for _, path in ipairs({new_set, new_index}) do  -- a hidden name an earlier failed build left
    if exists(path) and not factory.mv(path, staging .. "earlier-" .. path:match("[^/]*$")) then
      error("cannot clear " .. path, 0)
    end
  end
  if not factory.mv(staging .. key, new_set) then fail("cannot copy the set into " .. out) end
  if not factory.mv(staging .. "index.data", new_index) then fail("cannot copy the index into " .. out) end
  local had_old = exists(target)
  if had_old and not factory.rename(target, old_set) then fail("cannot move the old " .. target .. " aside") end
  if not factory.rename(new_set, target) then
    if had_old then factory.rename(old_set, target) end
    fail("cannot move the set into " .. target)
  end
  if not factory.rename(new_index, index) then
    if not factory.rename(target, new_set) then
      fail("cannot move the index into " .. index .. ", and the new set could not be taken back out: it is left at "
        .. target .. " beside the old index, so " .. out .. " is not consistent")
    end
    if had_old then factory.rename(old_set, target) end
    fail("cannot move the index into " .. index)
  end
  if had_old and not factory.mv(old_set, staging .. "replaced") then
    return {"the set and the index are in place, but the old set could not be cleared away: " .. old_set
      .. " can be deleted (the next build refuses while it is there)"}
  end
  return {}
end

-- Build a recipe into opts.out (a factory folder), all or nothing:
-- opts = {out = <dir>, audio = <dir or nil>, first_run = <boolean>}.
-- true and its notes (none, or the old set's folder it could not clear
-- away), or false and the problems (out as it was then, but where a
-- problem says what a failed undo left)
function factory.build(recipe_path, opts)
  opts = opts or {}
  if type(opts.out) ~= "string" or opts.out == "" then return false, {"build: give --out <dir>"} end
  local h = session.helpers()
  factory.builds = (factory.builds or 0) + 1
  local staging = h.data_root .. "factory-build-" .. factory.builds .. "/"
  local problems, notes = {}, {}
  local ok, failure = pcall(function()
    local rec = load_recipe(recipe_path)
    local sources = audio_of(rec, opts.audio)
    if not run("mkdir -p " .. shell_quote(staging)) then error("cannot make " .. staging, 0) end
    local index = make(rec, sources, opts, staging)
    local set_ok, set_problems = verify.set(staging, rec.key)
    local rules_ok, rule_problems = verify.rules(staging, rec.key, index)
    for _, text in ipairs(set_problems) do problems[#problems + 1] = text end
    for _, text in ipairs(rule_problems) do problems[#problems + 1] = text end
    if set_ok and rules_ok then notes = move_into(staging, folder(opts.out), rec.key) end
  end)
  if not ok then problems[#problems + 1] = tostring(failure) end
  h.remove_tree(staging)
  -- a note (an old set's folder left behind) is printed but fails nothing:
  -- the set is built, verified and in place
  local passed = #problems == 0
  for _, text in ipairs(notes) do problems[#problems + 1] = text end
  return passed, problems
end

-- Verify every set dir/index.data lists: verify.set and verify.rules each
function factory.verify(dir)
  dir = folder(dir)
  local index, why = verify.index(dir)
  if not index then return false, {tostring(why)} end
  local problems = {}
  for _, entry in ipairs(index.sets) do
    local _, set_problems = verify.set(dir, entry.key)
    local _, rule_problems = verify.rules(dir, entry.key, index)
    for _, text in ipairs(set_problems) do problems[#problems + 1] = entry.key .. ": " .. text end
    for _, text in ipairs(rule_problems) do problems[#problems + 1] = text end
  end
  return #problems == 0, problems
end

-- The command line: the exit status (0 only when every check passed)
function factory.main(args)
  local command = args[1]
  local ok, problems
  if command == "build" then
    local recipe_path, opts = args[2], {}
    local position = 3
    while args[position] do
      local flag = args[position]
      if flag == "--out" then opts.out, position = args[position + 1], position + 2
      elseif flag == "--audio" then opts.audio, position = args[position + 1], position + 2
      elseif flag == "--first-run" then opts.first_run, position = true, position + 1
      else
        io.stderr:write("unknown option " .. tostring(flag) .. "\n" .. USAGE)
        return 2
      end
    end
    if not recipe_path or not opts.out then
      io.stderr:write(USAGE)
      return 2
    end
    if rawget(_G, "jit") then
      io.stderr:write("sets are written with lua (5.3), never LuaJIT\n")
      return 2
    end
    ok, problems = factory.build(recipe_path, opts)
  elseif command == "verify" and args[2] then
    ok, problems = factory.verify(args[2])
  else
    io.stderr:write(USAGE)
    return 2
  end
  for _, text in ipairs(problems) do io.write(text, "\n") end
  if ok then io.write(command, ": every check passed\n") end
  return ok and 0 or 1
end

package.loaded[REGISTRY_KEY] = factory

-- Run as the command line (not loaded with dofile): the tool's temporary
-- root, made when it loaded test/helpers.lua, is removed at the end
if arg and type(arg[0]) == "string" and arg[0]:match("tools/factory/lib/factory%.lua$") then
  local status = factory.main(main_args)
  local h = package.loaded.helpers
  if h and (os.getenv("STRATA_TEST_DATA_ROOT") or "") == "" then h.remove_tree(h.data_root) end
  os.exit(status)
end

return factory
