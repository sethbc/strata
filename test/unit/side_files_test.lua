-- test/unit/side_files_test.lua
-- The side files' helper (lib/side_files.lua, S.lib.side_files, #648): a
-- module's live file in data/strata/ and its file beside each PSET, read,
-- set aside when unusable, never written over when it could not be set
-- aside (#590), written, the PSET hook's write, read and delete, and the
-- live file's timed write. A probe module's spec stands in for the macros',
-- the matrix's and the gestures' (their own tests cover each one's data)
-- Run alone: lua test/run.lua side_files

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local load_strata, local_value, finish_startup = h.load_strata, h.local_value, h.finish_startup
local write_text, file_text = h.write_text, h.file_text

local function loaded()
  local context = load_strata(); finish_startup(context)
  return context, local_value("S")
end

-- A probe module's files: its data is state.data, each load is noted in
-- state.loads ({data, path, silent}); options replace spec fields
local function probe(S, options)
  local state = { data = {}, loads = {} }
  local spec = {
    name = "probe", contents = "probes", version = 1, key = "probes",
    live_file = "probe.data", side_suffix = ".probe.data", backup_suffix = ".bak",
    save_delay = 0.1, clock_field = "probe_save_clock",
    capture = function() return state.data end,
    validate = function(data)
      if type(data) ~= "table" then return "no table of probes" end
      if data.bad then return "a bad probe" end
      return nil
    end,
    load = function(data, path, silent) table.insert(state.loads, { data = data, path = path, silent = silent }) end,
  }
  for key, value in pairs(options or {}) do spec[key] = value end
  return S.lib.side_files.new(spec), state
end

local function lines_with(context, text)
  local found = {}
  for _, line in ipairs(context.printed) do
    if line:find(text, 1, true) then table.insert(found, line) end
  end
  return found
end

-- Count the data files' writes to path while body runs
local function counting_writes(S, path)
  local count = { writes = 0 }
  local real_write = S.lib.data_files.write
  S.lib.data_files.write = function(written_path, value)
    if written_path == path then count.writes = count.writes + 1 end
    return real_write(written_path, value)
  end
  function count.stop() S.lib.data_files.write = real_write end
  return count
end

test("side files: a missing file loads nothing, says nothing and may be written", function()
  local context, S = loaded()
  local files, state = probe(S)
  local path = context.data_dir .. "none.probe.data"
  assert_equal(files.read(path), true, "may be written")
  assert_equal(#state.loads, 1, "one load")
  assert_equal(state.loads[1].data, nil, "of nothing")
  assert_equal(state.loads[1].path, path, "naming the file")
  assert_equal(#lines_with(context, "probe"), 0, "no console line")
  assert_true(not util.file_exists(path .. ".bak"), "nothing set aside")
end)

test("side files: a file of the right version loads its data, as validate passed it", function()
  local context, S = loaded()
  local files, state = probe(S)
  local path = context.data_dir .. "good.probe.data"
  assert_true(S.lib.data_files.write(path, { version = 1, probes = { x = 3 } }))
  assert_equal(files.read(path, true), true)
  assert_equal(state.loads[1].data.x, 3, "the file's data, under its key")
  assert_equal(state.loads[1].silent, true, "with the read's silent flag")
  assert_true(util.file_exists(path), "left in place")
  assert_equal(#lines_with(context, "probe"), 0, "no console line")
end)

test("side files: an unusable file is set aside with one console line and loads nothing", function()
  local cases = {
    { text = "return {\n  {1},\n", why = nil },                       -- not a data file: the reader's message
    { value = { version = 2, probes = {} }, why = "not a version 1 probe file" },
    { value = { version = 1 }, why = "no table of probes" },          -- validate sees the missing data
    { value = { version = 1, probes = { bad = true } }, why = "a bad probe" },
    { value = { 1, 2 }, why = "not a version 1 probe file" },
  }
  for index, case in ipairs(cases) do
    local context, S = loaded()
    local files, state = probe(S)
    local path = context.data_dir .. "case" .. index .. ".probe.data"
    write_text(path, case.text or S.lib.data_files.encode(case.value))
    local bytes = file_text(path)
    assert_equal(files.read(path), true, "case " .. index .. ": set aside, so it may be written")
    assert_equal(state.loads[1].data, nil, "case " .. index .. ": nothing loads")
    assert_true(not util.file_exists(path), "case " .. index .. ": moved")
    assert_equal(file_text(path .. ".bak"), bytes, "case " .. index .. ": to its first free backup name, whole")
    local lines = lines_with(context, "error loading probe file " .. path .. ": ")
    assert_equal(#lines, 1, "case " .. index .. ": one console line")
    local suffix = "; kept as " .. path .. ".bak"
    assert_equal(lines[1]:sub(-#suffix), suffix, "case " .. index .. ": naming the backup")
    if case.why then
      assert_equal(lines[1], "error loading probe file " .. path .. ": " .. case.why .. suffix, "case " .. index)
    end
  end
end)

test("side files: a live file that can be neither used nor set aside is never written over (#590)", function()
  local context, S = loaded()
  local files = probe(S)
  local path = context.data_dir .. "strata/probe.data"
  local bad = "return {\n  {1},\n"
  util.make_dir(context.data_dir .. "strata/")
  write_text(path, bad)
  local real_set_aside = S.lib.data_files.set_aside
  S.lib.data_files.set_aside = function() return nil, "permission denied" end  -- looked up at the call
  local ok, problem = pcall(function()
    assert_equal(files.load_live(), false, "not loaded")
    local line = lines_with(context, "error loading probe file " .. path .. ": ")[1]
    assert_true(line ~= nil and line:find("; not moved: permission denied", 1, true) ~= nil, tostring(line))
    assert_equal(#lines_with(context, "probe: " .. path
      .. " could not be read or moved aside; the probes will not be saved this session"), 1, "one line says so")
    files.save_live()
    assert_equal(S.probe_save_clock, nil, "no timed write starts")
    context.clock.run_for(0.2)
    assert_equal(file_text(path), bad, "not written over after a change")
    files.save_now()
    assert_equal(file_text(path), bad, "nor at cleanup")
    assert_equal(files.read(context.data_dir .. "elsewhere.probe.data"), true, "a missing file elsewhere may be written")
  end)
  S.lib.data_files.set_aside = real_set_aside
  if not ok then error(problem, 0) end
end)

test("side files: a damaged live file that is set aside loads nothing and is saved normally", function()
  local context, S = loaded()
  local files, state = probe(S)
  local path = context.data_dir .. "strata/probe.data"
  util.make_dir(context.data_dir .. "strata/")
  write_text(path, "return {\n  {1},\n")
  assert_equal(files.load_live(), true, "set aside: loaded")
  assert_equal(state.loads[1].data, nil)
  assert_equal(#lines_with(context, "will not be saved"), 0, "saves stay on")
  state.data = { x = 1 }
  files.save_live(); context.clock.run_for(0.2)
  assert_equal(S.lib.data_files.read(path).probes.x, 1, "saved normally afterward")
  assert_equal(file_text(path .. ".bak"), "return {\n  {1},\n", "the damaged text is kept")
end)

test("side files: write writes the version and the data, and a failed write says so", function()
  local context, S = loaded()
  local files, state = probe(S)
  state.data = { x = 2, list = { 1, 2 } }
  local path = context.data_dir .. "written.probe.data"
  assert_equal(files.write(path), true)
  local value = S.lib.data_files.read(path)
  assert_equal(value.version, 1); assert_equal(value.probes.x, 2); assert_equal(value.probes.list[2], 2)
  local missing = context.data_dir .. "no_such_folder/written.probe.data"
  assert_equal(files.write(missing), false, "a folder that does not exist")
  local line = lines_with(context, "error: probe not saved to " .. missing .. " (")[1]
  assert_true(line ~= nil and line:sub(-1) == ")", "one console line with the system's reason: " .. tostring(line))
end)

test("side files: the live file is loaded at the start, then written once per burst with the newest data", function()
  local context, S = loaded()
  local files, state = probe(S)
  local path = context.data_dir .. "strata/probe.data"
  -- a first start writes the random sequences' draw (3.7) into the live
  -- folder: take it away, so the probe's timed write has to make it
  h.remove_tree(context.data_dir .. "strata/")
  assert_true(not util.file_exists(context.data_dir .. "strata/"), "a fresh data folder: the live folder is made")
  local count = counting_writes(S, path)
  local ok, problem = pcall(function()
    files.save_live()
    assert_equal(S.probe_save_clock, nil, "before the start step's read: no timed write")
    context.clock.run_for(0.2)
    assert_equal(count.writes, 0)
    assert_equal(files.load_live(), true, "a missing live file: loaded")
    for step = 1, 20 do
      state.data = { n = step }
      files.save_live()
    end
    assert_true(S.probe_save_clock ~= nil, "one clock waits")
    context.clock.run_for(0.05)
    assert_equal(count.writes, 0, "nothing is written during the delay")
    context.clock.run_for(0.1)
    assert_equal(count.writes, 1, "one write after it")
    assert_equal(S.probe_save_clock, nil, "and the clock is gone")
    assert_equal(S.lib.data_files.read(path).probes.n, 20, "with the newest data")
    -- the cleanup step: what waits is written at once, and nothing after
    state.data = { n = 21 }
    files.save_live()
    files.save_now()
    assert_equal(count.writes, 2, "written at once")
    assert_equal(S.probe_save_clock, nil, "the timed write is canceled")
    assert_equal(S.lib.data_files.read(path).probes.n, 21)
    context.clock.run_for(0.2)
    assert_equal(count.writes, 2, "no write follows")
  end)
  count.stop()
  if not ok then error(problem, 0) end
end)

test("side files: a change after the cleanup step's write starts no timed write (#651)", function()
  local context, S = loaded()
  local files, state = probe(S)
  local path = context.data_dir .. "strata/probe.data"
  files.load_live()
  files.save_now()
  local count = counting_writes(S, path)
  local ok, problem = pcall(function()
    -- a later cleanup step that changes the data (the gestures' stop of every recorder ends a recording)
    state.data = { n = 1 }
    files.save_live()
    assert_equal(S.probe_save_clock, nil, "no clock is left running after cleanup")
    context.clock.run_for(0.2)
    assert_equal(count.writes, 0, "and nothing is written after the cleanup step's write")
  end)
  count.stop()
  if not ok then error(problem, 0) end
end)

test("side files: the PSET hook's write always writes, its read passes silent on, its delete removes the file", function()
  local context, S = loaded()
  local order = {}
  local files, state = probe(S, {
    load = function(data, path, silent) table.insert(order, "load " .. tostring(data and data.x) .. " " .. tostring(silent)) end,
  })
  local hook = files.pset_hook(function(silent) table.insert(order, "before " .. tostring(silent)) end,
    function(silent) table.insert(order, "after " .. tostring(silent)) end,
    function(written, path_base)
      table.insert(order, "written " .. tostring(written) .. " " .. path_base:match("[^/]*$"))
    end,
    function(path_base)
      table.insert(order, "deleted " .. path_base:match("[^/]*$") .. " " .. tostring(util.file_exists(path_base
        .. ".probe.data")))
    end)
  assert_equal(hook.name, "probe", "named as the files")
  local base = context.data_dir .. "strata-07"
  local side = base .. ".probe.data"
  hook.write(base, "07")
  assert_equal(next(S.lib.data_files.read(side).probes), nil, "empty data is written too")
  assert_equal(table.concat(order, ", "), "written true strata-07", "after_write, after the write, with its outcome")
  order = {}
  state.data = { x = 5 }
  hook.write(base, "07")
  order = {}
  hook.read(base, "07", base .. ".pset", true)
  assert_equal(table.concat(order, ", "), "before true, load 5 true, after true", "in order, each with silent")
  order = {}
  hook.read(base, "07", base .. ".pset", false)
  assert_equal(table.concat(order, ", "), "before false, load 5 false, after false")
  order = {}
  hook.delete(base, "07")
  assert_true(not util.file_exists(side), "deleted with its PSET")
  assert_equal(table.concat(order, ", "), "deleted strata-07 false", "after_delete, once the file is removed")
  -- a write that fails tells after_write so
  order = {}
  os.execute("mkdir -p '" .. side .. ".part/inside'")  -- the .part is a folder: the write fails
  hook.write(base, "07")
  assert_equal(table.concat(order, ", "), "written false strata-07", "a failed write")
  -- without before and after, a read only loads
  order = {}
  files.pset_hook().read(base, "07", base .. ".pset", nil)
  assert_equal(table.concat(order, ", "), "load nil nil", "a missing side file loads nothing")
end)

local function fill_backups(S, side)
  local backups = {}
  for n = 1, S.lib.data_files.DATA_FILES.backups do
    backups[n] = side .. ".bak" .. (n == 1 and "" or "." .. n)
    write_text(backups[n], "older copy " .. n)
  end
  return backups
end

test("a PSET save preserves its incompatible side file and every occupied backup (#1260)", function()
  local context, S = loaded()
  local pset = context.data_dir .. "strata-01"
  local other = context.data_dir .. "strata-02"
  local side = pset .. ".macros.data"
  params:write(pset .. ".pset")
  local old = S.lib.data_files.encode({version = 99, macros = {}})
  write_text(side, old)
  local backups = fill_backups(S, side)
  params:read(pset .. ".pset")
  params:write(other .. ".pset")
  assert_equal(S.lib.data_files.read(other .. ".macros.data").version, 1, "another preset can save its macros")
  params:read(other .. ".pset")
  params:write(pset .. ".pset")
  assert_equal(file_text(side), old, "the refused file is still in place after saving over its preset")
  for n, path in ipairs(backups) do assert_equal(file_text(path), "older copy " .. n, path) end
  assert(os.remove(backups[2]))
  params:write(pset .. ".pset")
  assert_equal(file_text(backups[2]), old, "retry backs up the original before publishing")
  assert_equal(S.lib.data_files.read(side).version, 1, "the retry writes the current macros")
end)

test("a refused PSET write reports failure until a regular reread or deletion clears it (#1260)", function()
  local context, S = loaded()
  local files = probe(S)
  local base = context.data_dir .. "strata-03"
  local side = base .. ".probe.data"
  local outcomes = {}
  local hook = files.pset_hook(nil, nil, function(written)
    table.insert(outcomes, written)
  end)
  local valid = S.lib.data_files.encode({version = 1, probes = {}})
  local data_files = S.lib.data_files
  fill_backups(S, side)
  write_text(side, "unreadable")
  hook.read(base)
  S.lib.side_files.read_only(function() hook.read(base) end)
  hook.write(base)
  assert_equal(outcomes[1], false, "a read-only factory read cannot clear the refusal")
  assert_equal(file_text(side), "unreadable", "the refused write preserves the file")
  write_text(side, valid)
  hook.read(base)
  hook.write(base)
  assert_equal(outcomes[2], true, "a regular reread of a repaired file allows saving")
  write_text(side, "unreadable again")
  hook.read(base)
  hook.delete(base)
  hook.write(base)
  assert_equal(outcomes[3], true, "explicit deletion lets a later save create the file")
  assert_equal(data_files.read(side).version, 1)
end)

-- #1292: a refused file removed outside Strata leaves nothing to protect, so
-- the next save writes, and no backup changes
test("a refused PSET side file removed outside Strata lets the PSET save again (#1292)", function()
  local context, S = loaded()
  local files, state = probe(S)
  local base = context.data_dir .. "strata-07"
  local side = base .. ".probe.data"
  local outcomes = {}
  local hook = files.pset_hook(nil, nil, function(written) table.insert(outcomes, written) end)
  local backups = fill_backups(S, side)
  write_text(side, "unreadable")
  hook.read(base)
  hook.write(base)
  assert_equal(outcomes[1], false, "while the refused file is there, the save is refused")
  assert_equal(file_text(side), "unreadable", "and the file is kept")
  assert(os.remove(side))
  state.data = { x = 1292 }
  hook.write(base)
  assert_equal(outcomes[2], true, "nothing is left to protect, so the save writes")
  assert_equal(S.lib.data_files.read(side).probes.x, 1292, "the side file holds the current data")
  for n, path in ipairs(backups) do assert_equal(file_text(path), "older copy " .. n, path .. " unchanged") end
end)

test("side files: a spec is checked when it is made", function()
  local context, S = loaded()
  for _, field in ipairs({ "name", "contents", "key", "live_file", "side_suffix", "backup_suffix", "capture",
      "validate", "load", "version" }) do
    local ok, problem = pcall(probe, S, { [field] = false })
    assert_true(not ok and tostring(problem):find(field, 1, true) ~= nil, field .. " is required: " .. tostring(problem))
  end
  local ok, problem = pcall(probe, S, { clock_field = false })
  assert_true(not ok and tostring(problem):find("clock_field", 1, true) ~= nil, "a timed write needs its clock field")
  local files = probe(S, { save_delay = false, clock_field = false })
  files.load_live()
  assert_true(not pcall(files.save_live), "no timed write without a delay")
end)

-- A spec's optional floor (the groundwork before 3.8, design §4): a file
-- from the floor to the version loads, and the line for one outside names
-- the range
test("a file from its floor to its version loads; one below or above is set aside", function()
  for _, case in ipairs({ { version = 2, loads = true }, { version = 3, loads = true }, { version = 1 },
      { version = 4 } }) do
    local context, S = loaded()
    local files, state = probe(S, { version = 3, floor = 2 })
    local path = context.data_dir .. "floor" .. case.version .. ".probe.data"
    assert_true(S.lib.data_files.write(path, { version = case.version, probes = { x = case.version } }))
    assert_equal(files.read(path), true, "version " .. case.version .. ": may be written")
    local lines = lines_with(context, "error loading probe file " .. path .. ": ")
    if case.loads then
      assert_equal(state.loads[1].data.x, case.version, "version " .. case.version .. " loads")
      assert_equal(#lines, 0, "version " .. case.version .. ": no line")
      assert_true(util.file_exists(path), "left in place")
    else
      assert_equal(state.loads[1].data, nil, "version " .. case.version .. ": nothing loads")
      assert_equal(#lines, 1, "version " .. case.version .. ": one line")
      assert_true(lines[1]:find(": not a version 2-3 probe file; kept as ", 1, true) ~= nil,
        "the line names the range: " .. tostring(lines[1]))
    end
  end
  -- a floor equal to the version names that one version
  local context, S = loaded()
  local files = probe(S, { version = 9, floor = 9 })
  local path = context.data_dir .. "one.probe.data"
  assert_true(S.lib.data_files.write(path, { version = 8, probes = {} }))
  files.read(path)
  local lines = lines_with(context, "error loading probe file " .. path .. ": ")
  assert_true(#lines == 1 and lines[1]:find(": not a version 9 probe file; kept as ", 1, true) ~= nil,
    "one version: " .. tostring(lines[1]))
end)

-- The version check keeps its strictness with a floor: a whole number
-- from the floor to the version (2.5 and NaN are no version)
test("a version that is no whole number is set aside, with or without a floor", function()
  for _, spec_fields in ipairs({ { version = 3, floor = 2 }, { version = 3 } }) do
    for _, case in ipairs({ { text = "2.5", value = 2.5 }, { text = "nan" }, { text = "3.0000001", value = 3.0000001 } }) do
      local context, S = loaded()
      local files, state = probe(S, spec_fields)
      local path = context.data_dir .. "odd.probe.data"
      write_text(path, "return {\n-- Table: {1}\n{\n   [\"probes\"]={2},\n   [\"version\"]=" .. case.text
        .. ",\n},\n-- Table: {2}\n{\n},\n}")
      local read_back = S.lib.data_files.read(path)
      assert_equal(type(read_back), "table", case.text .. ": the file parses")
      assert_equal(files.read(path), true, case.text .. ": set aside, so it may be written")
      assert_equal(state.loads[1].data, nil, case.text .. ": nothing loads")
      local versions = spec_fields.floor and "2-3" or "3"
      local lines = lines_with(context, "error loading probe file " .. path .. ": not a version " .. versions
        .. " probe file; kept as ")
      assert_equal(#lines, 1, case.text .. " (floor " .. tostring(spec_fields.floor) .. "): one line")
    end
  end
end)

-- 3.8 (4d, design §9): a factory set's side files are read in place, in
-- the script's folder, inside read_only(fn): an unusable one is skipped,
-- never renamed
test("read_only never sets a file aside and loads it as missing", function()
  local context, S = loaded()
  local files, state = probe(S)
  local path = context.data_dir .. "set.probe.data"
  write_text(path, "garbage")
  local bytes = file_text(path)
  assert_equal(S.lib.side_files.reading_only(), false, "not reading only before")
  local inside
  S.lib.side_files.read_only(function()
    inside = S.lib.side_files.reading_only()
    assert_equal(files.read(path), true, "may be written (it is never moved)")
  end)
  assert_equal(inside, true, "reading only inside fn")
  assert_equal(S.lib.side_files.reading_only(), false, "and not after it")
  assert_equal(file_text(path), bytes, "the file keeps its bytes, in place")
  assert_true(not util.file_exists(path .. ".bak"), "no .bak beside it")
  assert_equal(#state.loads, 1, "one load")
  assert_equal(state.loads[1].data, nil, "load(nil), as for a missing file")
  local lines = lines_with(context, "error loading probe file " .. path .. ": ")
  assert_equal(#lines, 1, "one console line")
  assert_true(lines[1]:sub(-#"skipped") == "skipped", "ending skipped: " .. lines[1])
end)

test("the flag clears after an error in fn", function()
  local _, S = loaded()
  local ok, problem = pcall(S.lib.side_files.read_only, function() error("probe failure") end)
  assert_true(not ok, "the error is raised again")
  assert_true(tostring(problem):find("probe failure", 1, true) ~= nil, tostring(problem))
  assert_equal(S.lib.side_files.reading_only(), false, "the flag is cleared")
  assert_true(not pcall(S.lib.side_files.read_only, "no function"), "fn is a function")
end)

-- #847: read_only nests (an inner call restores the flag it found, an
-- inner error too) and an error in fn keeps where it was raised
test("a nested read_only keeps the flag set until the outer fn ends; an error keeps its traceback", function()
  local _, S = loaded()
  local side_files = S.lib.side_files
  local after_inner, after_error
  side_files.read_only(function()
    side_files.read_only(function() end)
    after_inner = side_files.reading_only()
    pcall(side_files.read_only, function() error("inner failure") end)
    after_error = side_files.reading_only()
  end)
  assert_equal(after_inner, true, "still reading only after the inner call")
  assert_equal(after_error, true, "and after an inner call that raised")
  assert_equal(side_files.reading_only(), false, "cleared after the outer")
  local ok, problem = pcall(side_files.read_only, function() error("probe failure") end)
  assert_true(not ok, "raised again")
  assert_true(tostring(problem):find("probe failure", 1, true) ~= nil, tostring(problem))
  assert_true(tostring(problem):find("stack traceback:", 1, true) ~= nil,
    "with the traceback of where it was raised: " .. tostring(problem))
  assert_equal(side_files.reading_only(), false, "the flag is cleared")
end)

test("a floor above the version is refused", function()
  local _, S = loaded()
  local ok, problem = pcall(probe, S, { version = 2, floor = 3 })
  assert_true(not ok, "refused")
  assert_true(tostring(problem):find("side_files.new: a floor is a number no higher than the version", 1, true) ~= nil,
    tostring(problem))
  ok, problem = pcall(probe, S, { version = 2, floor = "1" })
  assert_true(not ok, "a floor that is no number is refused too: " .. tostring(problem))
  assert_true(pcall(probe, S, { version = 2, floor = 2 }), "a floor at the version is taken")
end)

-- 3.9 (#906): the one debounced writer every live file's timed write runs
-- on (the side files' live files, buffers.data and samples.data). A probe
-- file's writer: its data, whether it may be written, and each report
local function probe_writer(S, path, options)
  local state = { n = 0, allowed = true, holder = {}, reports = {} }
  local spec = {
    name = "probe", path = path, holder = state.holder, clock_field = "save_clock", text_field = "text",
    save_delay = 0.1,
    value = function() return { version = 1, n = state.n } end,
    may_write = function() return state.allowed end,
    report = function(written, detail, written_path)
      table.insert(state.reports, tostring(written) .. " " .. tostring(detail) .. " " .. written_path:match("[^/]*$"))
    end,
  }
  for key, value in pairs(options or {}) do spec[key] = value end
  return S.lib.side_files.writer(spec), state
end

test("the writer: one timed write a burst, only while the file may be written and its text changed", function()
  local context, S = loaded()
  local path = context.data_dir .. "strata/writer.probe.data"
  local writer, state = probe_writer(S, path)
  local count = counting_writes(S, path)
  local ok, problem = pcall(function()
    state.allowed = false
    writer.save()
    assert_equal(state.holder.save_clock, nil, "a file that may not be written: no timed write")
    state.allowed = true
    state.holder.text = S.lib.data_files.encode({ version = 1, n = 0 })  -- what the start found
    writer.save()
    assert_equal(state.holder.save_clock, nil, "the text the file holds: no timed write")
    for step = 1, 5 do state.n = step; writer.save() end
    assert_true(state.holder.save_clock ~= nil, "one clock waits in the holder")
    context.clock.run_for(0.05)
    assert_equal(count.writes, 0, "nothing is written during the delay")
    context.clock.run_for(0.1)
    assert_equal(count.writes, 1, "one write after it")
    assert_equal(state.holder.save_clock, nil, "and the clock is gone")
    assert_equal(S.lib.data_files.read(path).n, 5, "with the newest data")
    assert_equal(state.holder.text, S.lib.data_files.encode({ version = 1, n = 5 }), "the text kept is what it wrote")
    assert_equal(table.concat(state.reports, ", "), "true written writer.probe.data", "reported once")
    -- a change undone inside the delay, and one the file may no longer take when it ends: no write
    state.n = 6; writer.save(); state.n = 5
    context.clock.run_for(0.2)
    state.n = 7; writer.save(); state.allowed = false
    context.clock.run_for(0.2)
    assert_equal(count.writes, 1, "neither is written")
    -- write: at once, whatever may_write says
    assert_equal(writer.write(), true, "written at once")
    assert_equal(count.writes, 2); assert_equal(S.lib.data_files.read(path).n, 7)
    -- save_now: the timed write canceled, the file written at once while it may be, and no timed write after
    state.allowed = true
    state.n = 8; writer.save()
    assert_equal(writer.save_now(), true)
    assert_equal(count.writes, 3, "written at once"); assert_equal(S.lib.data_files.read(path).n, 8)
    assert_equal(state.holder.save_clock, nil, "the timed write is canceled")
    state.n = 9; writer.save()
    assert_equal(state.holder.save_clock, nil, "no timed write after save_now")
    context.clock.run_for(0.2)
    assert_equal(count.writes, 3, "and nothing written")
  end)
  count.stop()
  if not ok then error(problem, 0) end
end)

test("the writer: save_now writes nothing while the file may not be written; a failed write keeps the text", function()
  local context, S = loaded()
  local path = context.data_dir .. "strata/failing.probe.data"
  local writer, state = probe_writer(S, path)
  state.n = 1; writer.save()
  state.allowed = false
  assert_equal(writer.save_now(), false, "not written")
  assert_equal(state.holder.save_clock, nil, "the timed write is canceled")
  assert_true(not util.file_exists(path), "no file")
  assert_equal(#state.reports, 0, "nothing to report")
  writer, state = probe_writer(S, path)
  util.make_dir(context.data_dir .. "strata/")
  os.execute("mkdir -p '" .. path .. ".part/inside'")  -- the .part is a folder: the write fails
  state.n = 2
  local written, detail = writer.write()
  assert_equal(written, false); assert_true(detail ~= nil, "with why")
  assert_equal(state.holder.text, nil, "a failed write keeps no text")
  assert_equal(tostring(state.reports[1]):match("^false "), "false ", "reported as failed: " .. tostring(state.reports[1]))
end)

test("the timed writer retries the same edited data after a failed publication (#1273)", function()
  local context, S = loaded()
  local path = context.data_dir .. "strata/retry.data"
  local writer, state = probe_writer(S, path)
  state.n = 1
  writer.save()
  context.clock.run_for(0.2)
  local original = file_text(path)
  assert_equal(state.holder.text, original)
  state.n = 2
  local restore = h.watch_writes(path .. ".part", {at = "flush"})
  local ok, err = pcall(function()
    writer.save()
    context.clock.run_for(0.2)
  end)
  restore()
  assert_true(ok, tostring(err))
  assert_equal(file_text(path), original, "failed publication leaves the saved data intact")
  assert_equal(state.holder.text, original, "cache still identifies the last saved bytes")
  writer.save()
  context.clock.run_for(0.2)
  assert_equal(S.lib.data_files.read(path).n, 2, "the same change can be retried")
  assert_equal(state.holder.text, file_text(path), "cache advances only after successful publication")
end)

test("the writer: a spec is checked when it is made", function()
  local _, S = loaded()
  for _, field in ipairs({ "name", "path", "value", "holder", "clock_field", "may_write" }) do
    local ok, problem = pcall(probe_writer, S, "/tmp/x", { [field] = false })
    assert_true(not ok and tostring(problem):find(field, 1, true) ~= nil, field .. " is required: " .. tostring(problem))
  end
  for _, field in ipairs({ "text_field", "save_delay", "report" }) do
    assert_true(pcall(probe_writer, S, "/tmp/x", { [field] = false }), field .. " may be left out")
  end
  local writer = probe_writer(S, "/tmp/x", { save_delay = false })
  assert_true(not pcall(writer.save), "no timed write without a delay")
end)

end
