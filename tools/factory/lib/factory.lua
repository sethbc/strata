-- tools/factory/lib/factory.lua
-- The factory build tool (4.0, design section 4), run with lua (5.3) from
-- the repository's root:
--   lua tools/factory/lib/factory.lua build <recipe.lua> --out <dir> [--audio <dir>] [--first-run]
--   lua tools/factory/lib/factory.lua pack <data dir> <pset number> <key> --out <dir> --audio-root <dir>
--     --rendered <dir> [--first-run] [--drop <pattern>]...
--   lua tools/factory/lib/factory.lua amend <factory dir> <key> <script.lua>
--   lua tools/factory/lib/factory.lua verify <dir>
-- Exit status 0 only when every check passed; problems are written one a
-- line. --out is a factory folder: the set goes to <dir>/<key>/ and
-- <dir>/index.data gains or replaces the set's entry ({key, name,
-- version}), keeping the others; --first-run makes it the index's
-- first_run. build opens a high-tier session (session.lua), runs the
-- recipe with its helpers (recipe.lua), writes a PSET through params:write
-- (the hooks write the five side files), packs it into a temporary folder
-- (pack.lua), writes the index there, verifies the result (verify.lua) and
-- only then moves it into --out. pack packs a norns' PSET (device.sh
-- pull's data/ and audio/) the same way; amend loads a set in a session,
-- runs a script on it and packs it over the set's folder. Loaded with
-- dofile, it is a table: build(recipe, opts), pack(data_dir, number, key,
-- opts), amend(dir, key, script), verify(dir), main(args). Writes with
-- io.write, never print (#1321).

local here = debug.getinfo(1, "S").source:match("^@(.-)[^/]*$")
local REGISTRY_KEY = "factory_tool.factory"
local main_args = {...}
if package.loaded[REGISTRY_KEY] then return package.loaded[REGISTRY_KEY] end
local factory = {}

local session = dofile(here .. "session.lua")
local recipe = dofile(here .. "recipe.lua")
local verify = dofile(here .. "verify.lua")
local pack = dofile(here .. "pack.lua")
factory.session, factory.recipe, factory.verify_module, factory.pack_module = session, recipe, verify, pack

-- (a key's pattern is the loader's, FACTORY.key_pattern, checked in each
-- command's session)
local PACK = {
  pset = "factory-build.pset",
  pset_file = "strata-%02d.pset",  -- a norns' PSET n
  pset_max = 99,
  raw_folder = ".raw/",  -- pack's first pass, inside staging: a leading dot, which no key (FACTORY.key_pattern) holds
  same_value = 1e-9,  -- relative: a PSET's value and the set's that differ by less are one (a float's error)
  recipes = here .. "sets/",  -- a draft's recipe names a set no index lists yet
}

local USAGE = "usage: lua tools/factory/lib/factory.lua build <recipe.lua> --out <dir> [--audio <dir>] [--first-run]\n"
  .. "       lua tools/factory/lib/factory.lua pack <data dir> <pset number> <key> --out <dir> --audio-root <dir>"
  .. " --rendered <dir> [--first-run] [--drop <pattern>]...\n"
  .. "       lua tools/factory/lib/factory.lua amend <factory dir> <key> <script.lua>\n"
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
  if type(value.key) ~= "string" then error("the recipe's key is no key", 0) end  -- its pattern: make's session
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

-- The index out_dir/index.data with the set's entry added or replaced
-- (the others kept, in order), first_run the set's when asked, else kept;
-- read and written by the script's own data files, into staging
local function write_index(S, out_dir, rec, first_run, staging)
  local version = S.lib.factory.FACTORY.index_version
  local index, problem, detail = S.lib.data_files.read(out_dir .. S.lib.factory.FACTORY.index)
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
  local done, why = S.lib.data_files.write(staging .. S.lib.factory.FACTORY.index, written)
  if not done then error("index.data not written: " .. tostring(why), 0) end
  return written
end

-- The open session's own PSET written and packed into staging by
-- pack.write, as a norns' would be: its data folder is the device's data
-- folder, its audio folder the audio root and the prefix its buffer lines
-- hold. The PSET holds the set's first scene's state (#1354): any fade is
-- canceled and the lowest-numbered populated scene recalled at once, as
-- the load recalls it, then params:write, with no clock step between.
-- Raises the packer's problems; returns the slot recalled
local function pack_session(s, set, rendered, staging)
  local S = s.S
  local pset_path = norns.state.data .. PACK.pset
  cancel_scene_transition()
  local recalled
  for slot = 1, S.constants.NUM_SCENES do
    if S.scenes[slot].populated then
      recalled = slot
      break
    end
  end
  if recalled then recall_scene(recalled, 0) end
  params:write(pset_path, set.name)
  s:settle()
  local source = {pset = pset_path, data_dir = norns.state.data, audio_root = _path.audio, audio_prefix = _path.audio,
    rendered = rendered}
  local ok, problems = pack.write(s.S, source, set.key, set.name, set.version, staging)
  if not ok then error(table.concat(problems, "\n"), 0) end
  return recalled
end

local release_problem  -- below: pack's and amend's release check, build's too (#1362)
local reload  -- below: amend's and pack's load and save

-- The recipe run in a high-tier session and packed into staging: the
-- release check over --out, then the index written there. The session is
-- closed on every path
local function make(rec, sources, opts, staging)
  local s = session.open({tier = "high", audio = sources, hold = true})
  local ok, result = pcall(function()
    local FACTORY = s.S.lib.factory.FACTORY
    if not rec.key:match(FACTORY.key_pattern) then error("the recipe's key " .. rec.key .. " is no key", 0) end
    rec.build(recipe.helpers(s))
    s:settle()
    if #s.errors > 0 then error("the recipe's session reported errors:\n" .. table.concat(s.errors, "\n"), 0) end
    -- the recipe's audio folder holds its rendered samples (with none, a
    -- slot naming a file is refused)
    pack_session(s, rec, opts.audio and folder(opts.audio) or (staging .. "no-audio/"), staging)
    -- a rebuild writes the recipe's version: changed audio under a
    -- version a release tag holds is refused, as pack and amend refuse it
    local refusal = release_problem(s.S, folder(opts.out), rec.key, rec.version, staging .. rec.key .. "/" .. FACTORY.audio_folder)
    if refusal then error(refusal, 0) end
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
      -- a hidden name that cannot be taken back out is said (#1362): the
      -- next build clears it before its own moves
      if exists(path) and not factory.mv(path, staging .. "left-" .. position) then
        why = why .. "; " .. path .. " could not be taken back out (the next build clears it)"
      end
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
-- A set made in a temporary folder by make(staging) (which writes
-- staging/<key>/ and staging/index.data and returns the key and the
-- index), verified there on both tiers and against the rules, and only
-- then moved into out (a factory folder): build's, pack's and amend's
-- one way into a factory folder. true and its notes, or false and the
-- problems
local function staged(what, out, make_set)
  local h = session.helpers()
  factory.builds = (factory.builds or 0) + 1
  local staging = h.data_root .. "factory-" .. what .. "-" .. factory.builds .. "/"
  local problems, notes = {}, {}
  local ok, failure = pcall(function()
    if not run("mkdir -p " .. shell_quote(staging)) then error("cannot make " .. staging, 0) end
    local key, index, made_notes = make_set(staging)
    for _, text in ipairs(made_notes or {}) do notes[#notes + 1] = text end  -- printed, failing nothing
    local set_ok, set_problems = verify.set(staging, key)
    local rules_ok, rule_problems = verify.rules(staging, key, index)
    for _, text in ipairs(set_problems) do problems[#problems + 1] = text end
    for _, text in ipairs(rule_problems) do problems[#problems + 1] = text end
    if set_ok and rules_ok then
      for _, text in ipairs(move_into(staging, folder(out), key)) do notes[#notes + 1] = text end
    end
  end)
  if not ok then problems[#problems + 1] = tostring(failure) end
  h.remove_tree(staging)
  -- a note (an old set's folder left behind) is printed but fails nothing:
  -- the set is built, verified and in place
  local passed = #problems == 0
  for _, text in ipairs(notes) do problems[#problems + 1] = text end
  return passed, problems
end

function factory.build(recipe_path, opts)
  opts = opts or {}
  if type(opts.out) ~= "string" or opts.out == "" then return false, {"build: give --out <dir>"} end
  return staged("build", opts.out, function(staging)
    local rec = load_recipe(recipe_path)
    local sources = audio_of(rec, opts.audio)
    return rec.key, make(rec, sources, opts, staging)
  end)
end

-- The set's {key, name, version}: out's index entry for key, else (a draft
-- no index lists yet) its recipe's under tools/factory/lib/sets/
local function set_entry(S, out, key)
  local index = S.lib.data_files.read(out .. S.lib.factory.FACTORY.index)
  for _, entry in ipairs(type(index) == "table" and type(index.sets) == "table" and index.sets or {}) do
    if type(entry) == "table" and entry.key == key then return {key = key, name = entry.name, version = entry.version} end
  end
  local path = PACK.recipes .. key .. ".lua"
  if not exists(path) then
    error("pack: " .. out .. "index.data lists no set " .. key .. ", and there is no recipe " .. path .. " to name it", 0)
  end
  local rec = load_recipe(path)
  if rec.key ~= key then error("pack: the recipe " .. path .. " is the set " .. rec.key .. ", not " .. key, 0) end
  return {key = key, name = rec.name, version = rec.version}
end

-- git's output in dir ("" when git fails or dir is in no repository); a
-- pipe's close result is not portable, so only the output is read
local function git(dir, args)
  local pipe = io.popen("git -C " .. shell_quote(dir) .. " " .. args .. " 2>/dev/null")
  if not pipe then return "" end
  local text = pipe:read("*a") or ""
  pipe:close()
  return text
end

-- Why build, pack or amend may not write the set's audio over dir/<key>/,
-- or nil (the one check of the three, so an installed copy never keeps old audio
-- under its version): when a release tag holds the commit that last
-- changed dir/<key>/audio/ (git tag --contains), the audio packed
-- (audio_dir) must be that commit's, file for file and byte for byte,
-- unless the set's version is no longer that commit's index.data's (a
-- raised version installs beside the old)
function release_problem(S, dir, key, version, audio_dir)
  if git(dir, "rev-parse --is-inside-work-tree") ~= "true\n" then return nil end
  local audio_path = key .. "/audio"
  local sha = git(dir, "log -1 --format=%H -- " .. shell_quote(audio_path)):match("^(%x+)")
  if not sha then return nil end
  local tags = {}
  for tag in git(dir, "tag --contains " .. sha):gmatch("[^\n]+") do tags[#tags + 1] = tag end
  if #tags == 0 then return nil end
  local committed, now, changed = {}, {}, {}
  for path in git(dir, "ls-tree -z --name-only " .. sha .. " -- " .. shell_quote(audio_path .. "/")):gmatch("[^%z]+") do
    committed[path:match("[^/]*$")] = true
  end
  local listing = io.popen("ls -A " .. shell_quote(audio_dir))
  for name in listing:lines() do now[name] = true end
  listing:close()
  for name in pairs(now) do
    if not committed[name] or git(dir, "show " .. shell_quote(sha .. ":./" .. audio_path .. "/" .. name))
        ~= read_bytes(audio_dir .. name) then
      changed[#changed + 1] = name
    end
  end
  for name in pairs(committed) do
    if not now[name] then changed[#changed + 1] = name end
  end
  if #changed == 0 then return nil end
  table.sort(changed)
  local tagged = S.lib.data_files.decode(git(dir, "show " .. shell_quote(sha .. ":./index.data")))
  for _, entry in ipairs(type(tagged) == "table" and type(tagged.sets) == "table" and tagged.sets or {}) do
    if type(entry) == "table" and entry.key == key and entry.version ~= version then return nil end
  end
  return key .. "'s audio changes (" .. table.concat(changed, ", ") .. ") under version " .. version
    .. ", which the release tag " .. table.concat(tags, ", ") .. " holds (commit " .. sha:sub(1, 12) .. "): raise the"
    .. " set's version in index.data first, so its audio installs beside the old"
end

-- Pack a norns' PSET into opts.out, all or nothing: data_dir is device.sh
-- pull's data/ (strata-NN.pset, its side files, samples.data, buffers.data,
-- performance_active.data), number the PSET's (1 to 99); opts = {out,
-- audio_root (pull's audio/), rendered (the set's rendered samples),
-- first_run, audio_prefix (a test's: the path the device's dust/audio/
-- had, default a norns')}. The set's name and version are --out's index
-- entry's, else its recipe's
function factory.pack(data_dir, number, key, opts)
  opts = opts or {}
  for _, field in ipairs({"out", "audio_root", "rendered"}) do
    if type(opts[field]) ~= "string" or opts[field] == "" then return false, {"pack: give --" .. field:gsub("_", "-") .. " <dir>"} end
  end
  if type(data_dir) ~= "string" or data_dir == "" then return false, {"pack: give the data folder"} end
  if type(number) ~= "number" or number % 1 ~= 0 or number < 1 or number > PACK.pset_max then
    return false, {"pack: the PSET number is a whole number from 1 to " .. PACK.pset_max .. ", not " .. tostring(number)}
  end
  if type(key) ~= "string" then return false, {"pack: " .. tostring(key) .. " is no key"} end
  local out = folder(opts.out)
  return staged("pack", out, function(staging)
    -- the first pass: the PSET's lines and files packed as they are, with
    -- every refusal, into a folder of staging's own
    local raw = staging .. PACK.raw_folder
    local s = session.open({tier = "high"})
    local ok, set, dropped = pcall(function()
      if not key:match(s.S.lib.factory.FACTORY.key_pattern) then error("pack: " .. key .. " is no key", 0) end
      local entry = set_entry(s.S, out, key)
      local source = {pset = folder(data_dir) .. PACK.pset_file:format(number), data_dir = data_dir,
        audio_root = opts.audio_root, audio_prefix = opts.audio_prefix, rendered = opts.rendered, drop = opts.drop}
      local packed, problems, notes = pack.write(s.S, source, key, entry.name, entry.version, raw)
      if not packed then error(table.concat(problems, "\n"), 0) end
      return entry, notes
    end)
    s:close()
    if not ok then error(set, 0) end
    -- the second (#1354): that set loaded as a norns loads it and saved as
    -- build saves, so set.params holds its first scene's values; what the
    -- device's PSET held otherwise is said, not refused
    local index, notes = reload("pack", raw .. key .. "/", set, staging, out, opts.first_run, nil, true)
    for _, text in ipairs(notes) do dropped[#dropped + 1] = text end
    return key, index, dropped
  end)
end

-- The session's errors, raised when there are any
local function no_errors(s, command, what)
  if #s.errors > 0 then error(command .. ": " .. what .. " reported errors:\n" .. table.concat(s.errors, "\n"), 0) end
end

-- What a pack replaced (#1354): each line of the packed set.params
-- (final_text) whose value in the pulled PSET's lines (raw_text, as the
-- first pass packed them) differed, as notes, each named with both values,
-- none hidden: the drift's keys (pack.DRIFT_KEYS, which move by themselves
-- on a device: the drift, and mutation where a scene turns it on; at most
-- one line a voice and key) under one heading saying a small difference is
-- expected and a large one an unsaved turn, then every other line, then a
-- closing line naming the scene they came from
local function replaced_notes(S, raw_text, final_text, slot)
  local raw, notes, drifted = S.lib.factory.parse_params(raw_text), {}, {}
  local seen = {}
  for line in final_text:gmatch("[^\n]+") do
    local id, value = S.lib.params_setup.pset_line(line)
    if id and not seen[id] then
      seen[id] = true
      local was = raw[id]
      local a, b = tonumber(was), tonumber(value)
      local same = (a and b) and math.abs(a - b) <= PACK.same_value * math.max(1, math.abs(a), math.abs(b)) or was == value
      if not same then
        local key = id:match("^v%d+_(.+)$")
        local drift = false
        for _, name in ipairs(pack.DRIFT_KEYS) do drift = drift or key == name end
        local text = "pack: " .. (drift and "  " or "") .. id .. " was " .. tostring(was or "missing")
          .. " in the PSET; the set holds " .. value
        if drift then drifted[#drifted + 1] = text else notes[#notes + 1] = text end
      end
    end
  end
  if #drifted > 0 then
    table.insert(drifted, 1, "pack: " .. table.concat(pack.DRIFT_KEYS, " and ") .. " move by themselves on a device (the"
      .. " drift, and mutation where a scene turns it on): a small difference below is expected, a large one is a turn"
      .. " not saved into its scene")
    for index = #drifted, 1, -1 do table.insert(notes, 1, drifted[index]) end
  end
  if #notes > 0 then
    notes[#notes + 1] = "pack: the set's values are scene " .. tostring(slot) .. "'s, which a load recalls: a change meant"
      .. " to ship must be saved into its scene on the device"
  end
  return notes
end

-- A set's folder (set_source, the files of a set {key, name, version})
-- loaded through the loader in a holding high-tier session, whose script
-- folder holds a copy of it and an index listing it alone (written after
-- the start-up, so no first run loads); script(r, s) run when given; then
-- saved as build saves (pack_session: the first scene recalled with no
-- fade, params:write) and packed into staging with the set's own audio/ as
-- the rendered samples; the release check over out, and the index written
-- there (first_run as build takes it). amend's and pack's second pass.
-- The index written and, with notes, replaced_notes against set_source's
-- set.params. The session is closed on every path
function reload(command, set_source, set, staging, out, first_run, script, notes)
  local s = session.open({tier = "high", hold = true})
  local ok, index, said = pcall(function()
    local S = s.S
    local FACTORY = S.lib.factory.FACTORY
    local key = set.key
    -- the set copied into the session's script folder, after its start-up
    local script_dir = s.context.script_dir
    local copy = script_dir .. FACTORY.folder .. key .. "/"
    if not run("mkdir -p " .. shell_quote(copy) .. " && cp -R " .. shell_quote(set_source .. ".") .. " " .. shell_quote(copy)) then
      error(command .. ": cannot copy " .. set_source .. " into the session", 0)
    end
    if not S.lib.data_files.write(script_dir .. FACTORY.folder .. FACTORY.index, {version = FACTORY.index_version, sets = {set}}) then
      error(command .. ": the session's index could not be written", 0)
    end
    local started, refused = S.lib.factory.load(key)
    if not started then error(command .. ": the set's load did not start (" .. tostring(refused) .. ")", 0) end
    s:settle()
    if S.lib.factory.loading() then error(command .. ": the set's load never ended", 0) end
    no_errors(s, command, "the set's load")
    if script then
      script(recipe.helpers(s), s)
      s:settle()
      no_errors(s, command, "the script")
    end
    local slot = pack_session(s, set, set_source .. FACTORY.audio_folder, staging)
    local refusal = release_problem(S, out, key, set.version, staging .. key .. "/" .. FACTORY.audio_folder)
    if refusal then error(refusal, 0) end
    local written = write_index(S, out, set, first_run, staging)
    local lines = notes and replaced_notes(S, read_bytes(set_source .. FACTORY.params_file) or "",
      read_bytes(staging .. key .. "/" .. FACTORY.params_file) or "", slot) or {}
    return written, lines
  end)
  s:close()
  if not ok then error(index, 0) end
  return index, said
end

-- Amend dir/<key>/ (dir a factory folder), all or nothing: the set loaded
-- through the loader, script_path's function(r, session) run with a
-- recipe's helpers, then saved and packed over the set (reload), under the
-- set's name and version in dir/index.data
function factory.amend(dir, key, script_path)
  if type(dir) ~= "string" or dir == "" then return false, {"amend: give the factory folder"} end
  if type(key) ~= "string" then return false, {"amend: " .. tostring(key) .. " is no key"} end
  dir = folder(dir)
  local loaded, script = pcall(dofile, script_path)
  if not loaded or type(script) ~= "function" then
    return false, {"amend: the script " .. tostring(script_path) .. " returns no function(r, session): " .. tostring(script)}
  end
  local set_source = dir .. key .. "/"
  return staged("amend", dir, function(staging)
    -- the key, the set and its entry, asked in a session of their own
    local s = session.open({tier = "high"})
    local ok, set = pcall(function()
      local S = s.S
      local FACTORY = S.lib.factory.FACTORY
      if not key:match(FACTORY.key_pattern) then error("amend: " .. key .. " is no key", 0) end
      if not exists(set_source .. FACTORY.params_file) then error("amend: no set " .. set_source, 0) end
      local index = S.lib.data_files.read(dir .. FACTORY.index)
      for _, entry in ipairs(type(index) == "table" and type(index.sets) == "table" and index.sets or {}) do
        if type(entry) == "table" and entry.key == key then return {key = key, name = entry.name, version = entry.version} end
      end
      error("amend: " .. dir .. "index.data lists no set " .. key, 0)
    end)
    s:close()
    if not ok then error(set, 0) end
    return key, reload("amend", set_source, set, staging, dir, false, script)
  end)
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
-- A command's options from args[first] on (flags: {[flag] = field}, a
-- field "first_run" taking no value, a field "drop" one value each time it
-- is given, #1358): the options, or nil and the unknown flag
local OPTIONS = {
  build = {["--out"] = "out", ["--audio"] = "audio", ["--first-run"] = "first_run"},
  pack = {["--out"] = "out", ["--audio-root"] = "audio_root", ["--rendered"] = "rendered", ["--first-run"] = "first_run",
    ["--drop"] = "drop"},
}
local function options(args, first, flags)
  local opts, position = {}, first
  while args[position] do
    local field = flags[args[position]]
    if not field then return nil, args[position] end
    if field == "first_run" then
      opts.first_run, position = true, position + 1
    elseif field == "drop" then
      if args[position + 1] == nil then return nil, args[position] .. " (with no pattern)" end
      opts.drop = opts.drop or {}
      opts.drop[#opts.drop + 1] = args[position + 1]
      position = position + 2
    else
      opts[field], position = args[position + 1], position + 2
    end
  end
  return opts
end

function factory.main(args)
  local command = args[1]
  local ok, problems
  local writes = command == "build" or command == "pack" or command == "amend"
  local opts, unknown = {}, nil
  if command == "build" then opts, unknown = options(args, 3, OPTIONS.build)
  elseif command == "pack" then opts, unknown = options(args, 5, OPTIONS.pack) end
  if not opts then
    io.stderr:write("unknown option " .. tostring(unknown) .. "\n" .. USAGE)
    return 2
  end
  local complete = (command == "build" and args[2] and opts.out)
    or (command == "pack" and args[4] and tonumber(args[3]) and opts.out and opts.audio_root and opts.rendered)
    or (command == "amend" and args[4] and not args[5])
  if writes and not complete then
    io.stderr:write(USAGE)
    return 2
  end
  if writes and rawget(_G, "jit") then
    io.stderr:write("sets are written with lua (5.3), never LuaJIT\n")
    return 2
  end
  if command == "build" then
    ok, problems = factory.build(args[2], opts)
  elseif command == "pack" then
    ok, problems = factory.pack(args[2], tonumber(args[3]), args[4], opts)
  elseif command == "amend" then
    ok, problems = factory.amend(args[2], args[3], args[4])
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
  -- main raising outside a build (which catches its own) still removes the
  -- root: the error is written, exit status 1 (#1362)
  local ran, status = pcall(factory.main, main_args)
  if not ran then
    io.stderr:write(tostring(status), "\n")
    status = 1
  end
  local h = package.loaded.helpers
  if h and (os.getenv("STRATA_TEST_DATA_ROOT") or "") == "" then h.remove_tree(h.data_root) end
  os.exit(status)
end

return factory
