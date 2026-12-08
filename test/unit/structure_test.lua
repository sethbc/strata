-- test/unit/structure_test.lua
-- The script's structure: includes, S, module homes, constants, the
-- static checks that every global read is defined and none is defined in
-- two files, the free-locals probe, the cleanup order, the param-type
-- comparison check and that no data file is run as Lua
-- Run alone: lua test/run.lua structure

return function(h)
local test, repo_root, stubs, sync_check = h.test, h.repo_root, h.stubs, h.sync_check
local real_print, harness_globals, signatures = h.real_print, h.harness_globals, h.signatures
local engine_polls, engine_spec, data_root = h.engine_polls, h.engine_spec, h.data_root
local assert_true, assert_equal, load_strata = h.assert_true, h.assert_equal, h.load_strata
local find_upvalue, local_value, read_lua_sources = h.find_upvalue, h.local_value, h.read_lua_sources
local finish_startup = h.finish_startup

-- Every include(...) call in the script's Lua files: problems found (a call
-- outside strata.lua, a path not under lib/ or not a string literal, a path
-- included twice) and the paths included. #2093: every mention of the
-- global include is read: a call without parentheses (include "lib/x", a
-- long string or a table) is a call written the wrong way, and include
-- used as a value (local inc = include, pcall(include, p)) is refused; a
-- field, a definition and a table key named include are not the global
local function include_problems(sources)
  local problems, included, seen = {}, {}, {}
  for _, source in ipairs(sources) do
    local sanitized = sync_check.sanitize_lua(source.text)
    assert_equal(#sanitized, #source.text, source.path .. " keeps its length when sanitized")
    for start, finish in sanitized:gmatch("()%f[%w_]include()%f[^%w_]") do
      local before, after = sanitized:sub(1, start - 1), sanitized:sub(finish, finish + 40)
      local field = before:match("[%.:]%s*$") and not before:match("%.%.%s*$")
      local key = before:match("[{,;]%s*$") and after:match("^%s*=") and not after:match("^%s*==")
      if not before:match("function%s+$") and not field and not key then
        local where = source.path .. ":" .. select(2, before:gsub("\n", "")) + 1
        local bare = after:match("^%s*[\"'{]") ~= nil
        if not bare and not after:match("^%s*%(") then
          table.insert(problems, where .. ' uses include other than as a call: write include("lib/<path>") in strata.lua')
        else
          local path
          if bare then
            path = source.text:match('^include%s*"([^"]*)"', start) or source.text:match("^include%s*'([^']*)'", start)
              or select(2, source.text:match("^include%s*%[(=*)%[(.-)%]%1%]", start))
          else
            path = source.text:match('^include%s*%(%s*"([^"]*)"%s*%)', start)
          end
          if source.path ~= "strata.lua" then table.insert(problems, where .. " includes outside strata.lua") end
          if not path then
            table.insert(problems, where .. " includes a path that is not a string literal")
          elseif bare then
            table.insert(problems, where .. " includes " .. path .. ' without parentheses: write include("' .. path .. '")')
          elseif not path:match("^lib/") then
            table.insert(problems, where .. " includes " .. path .. ", not a lib/ path")
          elseif seen[path] then
            table.insert(problems, where .. " includes " .. path .. " again")
          end
          if path then seen[path] = true; table.insert(included, path) end
        end
      end
    end
  end
  return problems, included
end

test("only strata.lua includes, once per module, by lib/ paths", function()
  local problems, included = include_problems(read_lua_sources())
  assert_equal(#problems, 0, table.concat(problems, "; "))
  assert_equal(included[1], "lib/state", "strata.lua includes lib/state first")
  -- the scanner itself
  problems = include_problems({
    { path = "strata.lua", text = '-- include("lib/comment")\nlocal s = "include(\\"lib/string\\")"\ninclude("lib/a")\n'
      .. 'include("strata/lib/b")\ninclude("lib/a")\ninclude(name)\nfunction include(x) end\nx.include("y")' },
    { path = "lib/a.lua", text = 'local m = include("lib/c")' },
  })
  assert_equal(table.concat(problems, "; "), "strata.lua:4 includes strata/lib/b, not a lib/ path; "
    .. "strata.lua:5 includes lib/a again; strata.lua:6 includes a path that is not a string literal; "
    .. "lib/a.lua:1 includes outside strata.lua", "each bad include is reported, comments and strings are not")
  -- #2093: a call without parentheses (a string, a long string, a table)
  -- and include used as a value are found too; a field, a definition and a
  -- table key named include are not
  problems = include_problems({
    { path = "strata.lua", text = 'include("lib/a")\ninclude "lib/d"\ninclude \'lib/e\'\ninclude [[lib/f]]\n'
      .. 'include { "lib/g" }\nlocal inc = include\nlocal t = { include = 1 }; t.include = 2; x:include("y")' },
    { path = "lib/b.lua", text = 'local m = include "lib/c"\npcall(include, "lib/h")' },
  })
  assert_equal(table.concat(problems, "; "), "strata.lua:2 includes lib/d without parentheses: write include(\"lib/d\"); "
    .. "strata.lua:3 includes lib/e without parentheses: write include(\"lib/e\"); "
    .. "strata.lua:4 includes lib/f without parentheses: write include(\"lib/f\"); "
    .. "strata.lua:5 includes a path that is not a string literal; "
    .. "strata.lua:6 uses include other than as a call: write include(\"lib/<path>\") in strata.lua; "
    .. "lib/b.lua:1 includes outside strata.lua; lib/b.lua:1 includes lib/c without parentheses: write include(\"lib/c\"); "
    .. "lib/b.lua:2 uses include other than as a call: write include(\"lib/<path>\") in strata.lua",
    "a call without parentheses and include as a value are reported, a field, a key and a method are not")
end)

-- #2073: AGENTS.md's source-test rule: a source is tested positively
-- (voice_uses_synth, voice_uses_buffer, voice_uses_input,
-- voice_uses_voice), never as not voice_uses_synth, which takes in the
-- input and voice sources too. In the script's Lua files, comments and
-- strings left out, it finds `not` before a call of voice_uses_synth
-- (bare, as a field, or in parentheses) and a call of it compared with
-- == or ~= (`== false`, `~= true`, ...); it does not find a result held
-- in a local first, an aliased function, or a comparison written with
-- the call on its right
local function negated_synth_tests(sources)
  local found = {}
  for _, source in ipairs(sources) do
    local sanitized = sync_check.sanitize_lua(source.text)
    local hits = {}
    for start in sanitized:gmatch("()%f[%w_]not%s*%(?%s*[%w_%.:]*%f[%w_]voice_uses_synth%f[^%w_]") do
      hits[#hits + 1] = {start, "not voice_uses_synth"}
    end
    for start in sanitized:gmatch("()%f[%w_]voice_uses_synth%s*%b()%s*[=~]=") do
      hits[#hits + 1] = {start, "voice_uses_synth compared"}
    end
    table.sort(hits, function(a, b) return a[1] < b[1] end)
    for _, hit in ipairs(hits) do
      local line = select(2, sanitized:sub(1, hit[1] - 1):gsub("\n", "")) + 1
      table.insert(found, source.path .. ":" .. line .. " " .. hit[2])
    end
  end
  return found
end

test("no source is tested as not voice_uses_synth (#2073)", function()
  -- the scanner itself
  local found = negated_synth_tests({ { path = "lib/x.lua", text = table.concat({
    "if not voice_uses_synth(v) then return end",
    "local b = not S.lib.voices.voice_uses_synth(v)",
    "local c = not (voice_uses_synth(v))",
    '-- not voice_uses_synth(v) in a comment; "not voice_uses_synth(v)" in a string',
    "if voice_uses_synth(v) then end; local d = not voice_uses_buffer(v); local e = not my_voice_uses_synth(v)",
    "if voice_uses_synth(v) == false then return end",
    "local f = S.lib.voices.voice_uses_synth(voice_idx(1)) ~= true",
    "local g = voice_uses_buffer(v) == false; local h = my_voice_uses_synth(v) ~= true",
  }, "\n") } })
  assert_equal(table.concat(found, "; "), "lib/x.lua:1 not voice_uses_synth; lib/x.lua:2 not voice_uses_synth; "
    .. "lib/x.lua:3 not voice_uses_synth; lib/x.lua:6 voice_uses_synth compared; lib/x.lua:7 voice_uses_synth compared",
    "each negation and comparison is found; comments, strings and other tests are not")
  found = negated_synth_tests(read_lua_sources())
  assert_equal(#found, 0, table.concat(found, "; "))
end)

-- #1861: every use of a field of the table `name` in Lua code, as
-- name.field, name:field or name["field"] (or ['field']), where name is the table's
-- own name (also as a field: S.lib.ui_text) or a local alias of it (local
-- scr = screen; local t = S.lib.ui_text). Comments and other strings left
-- out: { { offset, field } } in the text's order
local function lua_field_uses(text, name)
  local sanitized, uses, receivers, listed = sync_check.sanitize_lua(text), {}, { name }, { [name] = true }
  for alias, after in sanitized:gmatch("%f[%w_]([%a_][%w_]*)%s*=%s*[%w_%.]-%f[%w_]" .. name .. "%f[^%w_]()") do
    if not sanitized:find("^%s*[%.%[:(]", after) and not listed[alias] then
      listed[alias] = true
      receivers[#receivers + 1] = alias
    end
  end
  for _, receiver in ipairs(receivers) do
    -- name.field and name:field (a colon call: norns' functions ignore the extra argument)
    for offset, field in sanitized:gmatch("()%f[%w_]" .. receiver .. "%s*[%.:]%s*([%a_][%w_]*)") do
      uses[#uses + 1] = { offset = offset, field = field }
    end
    for offset, open, close in sanitized:gmatch("()%f[%w_]" .. receiver .. "%s*%[%s*()[\"']_*[\"']()%s*%]") do
      uses[#uses + 1] = { offset = offset, field = text:sub(open + 1, close - 2) }
    end
  end
  table.sort(uses, function(a, b) return a.offset < b.offset end)
  return uses
end

-- #2092: a for loop's variable named `name` hides the global only in the
-- loop's body, from its `do` to the `end` that closes it; its header (the
-- names, and the expressions after `in` or `=`, which Lua evaluates
-- outside the loop) and the code after the end read the global. Blocks are
-- counted by their keywords in the sanitized text (comments and strings
-- blanked): function, do (a for's and a while's too), if and repeat open
-- one; end and until close it. A loop whose header (from for to its first
-- do) holds a function, the only way a block gets into an expression, is
-- refused instead and hides nothing, so no do in that function is taken
-- for the loop's. Returns the bodies { { from, to } }, the offsets of the
-- header's names and those of the refused loops' names
local function lua_for_scopes(sanitized, name)
  local scopes, headers, refused, stack, pending = {}, {}, {}, {}, false
  for start, word, finish in sanitized:gmatch("()([%a_][%w_]*)()") do
    local field = sanitized:sub(math.max(1, start - 20), start - 1):match("[%.:]%s*$")
    if field then
      -- a field's name is no keyword
    elseif word == "do" then
      stack[#stack + 1] = pending and start or false
      pending = false
    elseif word == "function" or word == "if" or word == "repeat" then
      stack[#stack + 1] = false
    elseif word == "end" or word == "until" then
      local from = table.remove(stack)
      if from then scopes[#scopes + 1] = { from = from, to = start } end
    elseif word == "for" then
      local header = sanitized:match("^(.-)%f[%w_]do%f[^%w_]", finish) or ""
      local names = header:match("^(.-)%f[%w_]in%f[^%w_]") or header:match("^([^=]*)=") or ""
      local holds_function = header:find("%f[%w_]function%f[^%w_]") ~= nil
      for offset, each in names:gmatch("()([%a_][%w_]*)") do
        if each == name then
          headers[finish + offset - 1] = true
          if holds_function then refused[#refused + 1] = finish + offset - 1 else pending = true end
        end
      end
    end
  end
  return scopes, headers, refused
end

-- #2092 (fix round 2): every declaration of a loader's name in a Lua text
-- (sanitized) but a for variable's: a local (local a, load = ...), a local
-- function, a global function's definition (function load() end) and a
-- function's parameter. { [offset] = name }
local function loader_declarations(sanitized, loaders)
  local found = {}
  for after_local in sanitized:gmatch("%f[%w_]local%f[^%w_]()") do
    if not sanitized:find("^%s*function%f[^%w_]", after_local) then
      local at = after_local
      while true do
        local offset, each, finish = sanitized:match("^%s*()([%a_][%w_]*)()", at)
        if not offset then break end
        if loaders[each] then found[offset] = each end
        local comma = sanitized:match("^%s*,()", finish)
        if not comma then break end
        at = comma
      end
    end
  end
  for after_function in sanitized:gmatch("%f[%w_]function%f[^%w_]()") do
    local offset, each = sanitized:match("^%s*()([%a_][%w_]*)%s*%(", after_function)
    if offset and loaders[each] then found[offset] = each end
    local open = sanitized:match("^[%s%w_%.:]*()%(", after_function)
    local parameters = open and sanitized:match("^%b()", open)
    if parameters then
      for at, parameter in parameters:gmatch("()([%a_][%w_]*)") do
        if loaders[parameter] then found[open + at - 1] = parameter end
      end
    end
  end
  return found
end

-- The places the script's Lua files could run a data file as Lua (#464):
-- every mention of tab.load (a call, or passed to pcall), and every use of
-- loadfile, dofile, loadstring or load. A data file is parsed by
-- lib/data_files.lua, never run. tab.load in each spelling lua_field_uses
-- reads (#2039: tab["load"], tab:load, a local alias of tab); a loader
-- called, passed on or aliased (#2092: pcall(dofile, p), local lf =
-- loadfile), by its own name or as a field of _G or _ENV. A local, a
-- parameter or a function named like a loader is refused (fix round 2), so
-- none hides a use of the global loader, and every use of the name in its
-- file is reported beside it; only a for variable of that name hides the
-- loader, in the loop's body, unless its header holds a function
-- (lua_for_scopes: lib/buffers.lua's loops over pending loads). A field,
-- a method and a table key named like a loader are not loaders
local LOADERS = { loadfile = true, dofile = true, loadstring = true, load = true }
local LOADER_DECLARED = " declared: pick another name, since a local, parameter or function of a loader's name hides the loader"
local LOADER_BESIDE = " beside a declaration of its name: rename that declaration"
local LOADER_HEADER_FUNCTION = " for variable with a function in its header: pick another name for the variable"
local function chunk_loader_uses(sources)
  local found = {}
  for _, source in ipairs(sources) do
    local sanitized, uses, scopes, headers = sync_check.sanitize_lua(source.text), {}, {}, {}
    for _, use in ipairs(lua_field_uses(source.text, "tab")) do
      if use.field == "load" then uses[#uses + 1] = { offset = use.offset, what = "tab.load" } end
    end
    local declarations, declared_names = loader_declarations(sanitized, LOADERS), {}
    for offset, name in pairs(declarations) do
      uses[#uses + 1] = { offset = offset, what = name .. LOADER_DECLARED }
      declared_names[name] = true
    end
    for name in pairs(LOADERS) do
      local refused
      scopes[name], headers[name], refused = lua_for_scopes(sanitized, name)
      for _, offset in ipairs(refused) do uses[#uses + 1] = { offset = offset, what = name .. LOADER_HEADER_FUNCTION } end
    end
    for start, name, finish in sanitized:gmatch("()%f[%w_]([%a_][%w_]*)()") do
      if LOADERS[name] and not declarations[start] and not headers[name][start] then
        local before, after = sanitized:sub(math.max(1, start - 200), start - 1), sanitized:sub(finish, finish + 40)
        -- a field of the globals' table (_G.loadfile) is the loader itself
        local field = before:match("[%.:]%s*$") and not before:match("%.%.%s*$")
          and not before:match("%f[%w_]_G%s*%.%s*$") and not before:match("%f[%w_]_ENV%s*%.%s*$")
        local key = before:match("[{,;]%s*$") and after:match("^%s*=") and not after:match("^%s*==")
        local hidden = false
        for _, scope in ipairs(scopes[name]) do hidden = hidden or (start > scope.from and start < scope.to) end
        if not field and not key and not hidden then
          local what = declared_names[name] and (name .. LOADER_BESIDE)
            or (after:match("^%s*%(") and name or (name .. " passed on"))
          uses[#uses + 1] = { offset = start, what = what }
        end
      end
    end
    table.sort(uses, function(a, b) return a.offset < b.offset end)
    for _, use in ipairs(uses) do
      local line = select(2, sanitized:sub(1, use.offset - 1):gsub("\n", "")) + 1
      table.insert(found, source.path .. ":" .. line .. " " .. use.what)
    end
  end
  return found
end

test("no data file is run as Lua: strata.lua and lib/ never use tab.load or a chunk loader (#464)", function()
  -- the scanner itself
  local found = chunk_loader_uses({ { path = "lib/x.lua", text = table.concat({
    "local a = tab.load(path)",
    "local b = pcall(tab . load, path)",
    "local c = loadfile(path) or dofile(path) or loadstring(text) or load(text)",
    '-- tab.load(path) in a comment; "loadfile(x)" in a string',
    "local d = params:load(1) or S.lib.data_files.read(path) or x.load(y) or reload(z) or load_buffer(1)",
    "function M.load(x) end",
    "for index, load in ipairs(loads) do if load.slot then end end",
    -- #2039: tab.load's string index, colon call and a local alias of tab
    'local e = tab["load"](path) or tab:load(path)',
    "local tt = tab; local f = tt.load(path); local g = tt.loaded",
  }, "\n") } })
  assert_equal(table.concat(found, "; "), "lib/x.lua:1 tab.load; lib/x.lua:2 tab.load; lib/x.lua:3 loadfile; "
    .. "lib/x.lua:3 dofile; lib/x.lua:3 loadstring; lib/x.lua:3 load; lib/x.lua:8 tab.load; lib/x.lua:8 tab.load; "
    .. "lib/x.lua:9 tab.load",
    "each use is found, tab.load's string index, colon call and alias too; comments, strings, methods, other "
    .. "tables' load, definitions and locals are not")
  -- #2092: a loader passed on, aliased or read from the globals' table is
  -- found too; a field, a key and a method are not loaders
  found = chunk_loader_uses({ { path = "lib/y.lua", text = table.concat({
    "local ok = pcall(dofile, path)",
    "local lf = loadfile; lf(path)",
    "xpcall(load, handler, text); local t = { run = loadstring }",
    "local r = { load = 1, dofile = 2 }; r.load = 3; obj:loadfile(); local s = { [1] = 1, loadstring = 2 }",
    "dofile(path)",
    "local g = _G.loadfile(path) or _ENV . dofile(path)",
    "function M.dofile(path) end; function obj:load() end",
  }, "\n") } })
  assert_equal(table.concat(found, "; "), "lib/y.lua:1 dofile passed on; lib/y.lua:2 loadfile passed on; "
    .. "lib/y.lua:3 load passed on; lib/y.lua:3 loadstring passed on; lib/y.lua:5 dofile; lib/y.lua:6 loadfile; "
    .. "lib/y.lua:6 dofile", "a loader passed on, aliased or read from the globals' table is found; a field, a key "
    .. "and a method are not loaders")
  -- a for variable of a loader's name (lib/buffers.lua's loops over
  -- pending loads) hides it only from the loop's do to its end: its header's
  -- expressions and the code after its end read the global; nested loops,
  -- and a long string or comment holding block keywords, count right
  found = chunk_loader_uses({ { path = "lib/z.lua", text = table.concat({
    "for load in wrap(load) do end",
    "for _, load in ipairs(x) do local c = load end; local y = load",
    "for _, load in a do for _, load in b do end; local z = load end; local w = load",
    "for _, load in a do local s = [[ do if end end ]] -- end until",
    "  local q = load end",
    "local r = load",
    "for i = 1, 3 do local m = dofile end",
    "for load = 1, load do end",
    "for _, load in pairs(t) do local f = function() return load end end",
  }, "\n") } })
  assert_equal(table.concat(found, "; "), "lib/z.lua:1 load passed on; lib/z.lua:2 load passed on; "
    .. "lib/z.lua:3 load passed on; lib/z.lua:6 load passed on; lib/z.lua:7 dofile passed on; lib/z.lua:8 load passed on",
    "a for variable hides the loader from its do to its end only")
  -- a loader-named for variable whose header holds a function (the only
  -- way a block gets into an expression) is refused and hides nothing, so
  -- a block in that function is never taken for the loop's body
  local header_function = " for variable with a function in its header: pick another name for the variable"
  found = chunk_loader_uses({ { path = "lib/v.lua", text = table.concat({
    "for _, load in f(function() do return load end end) do end",
    "for _, load in f(function() return load end) do local q = load end",
    "for _, load in f(function() while x do y() end; return load end) do end",
    "for _, load in f(function() repeat until load end) do end",
    "for _, load in f(function() if x then return load end end) do end",
    "for _, load in f(",
    "  function() do return load end end) do end",
  }, "\n") } })
  assert_equal(table.concat(found, "; "), table.concat({ "lib/v.lua:1 load" .. header_function, "lib/v.lua:1 load passed on",
    "lib/v.lua:2 load" .. header_function, "lib/v.lua:2 load passed on", "lib/v.lua:2 load passed on",
    "lib/v.lua:3 load" .. header_function, "lib/v.lua:3 load passed on", "lib/v.lua:4 load" .. header_function,
    "lib/v.lua:4 load passed on", "lib/v.lua:5 load" .. header_function, "lib/v.lua:5 load passed on",
    "lib/v.lua:6 load" .. header_function, "lib/v.lua:7 load passed on" }, "; "),
    "a loader-named for variable with a function in its header is refused, and every use in that loop is found")
  -- #2092, fix round 2: a local, a parameter or a function named like a
  -- loader is refused, so none can hide a use of the global one (a local's
  -- own initializer included, on any line); each use of the name in that
  -- file is reported beside it
  local declared = " declared: pick another name, since a local, parameter or function of a loader's name hides the loader"
  local beside = " beside a declaration of its name: rename that declaration"
  found = chunk_loader_uses({ { path = "lib/w.lua", text = table.concat({
    "local dofile = function(path)",
    "  return dofile(path)",
    "end",
    "local load = wrap(",
    "  load)",
    "local dofile = { a = 1; b = dofile }",
    "repeat local loadfile = 1 until loadfile == 1",
    "local function f(loadstring) return loadstring end",
    "function loadstring(s) end",
    "local a, load, c = 1, 2, 3",
  }, "\n") } })
  assert_equal(table.concat(found, "; "), table.concat({ "lib/w.lua:1 dofile" .. declared, "lib/w.lua:2 dofile" .. beside,
    "lib/w.lua:4 load" .. declared, "lib/w.lua:5 load" .. beside, "lib/w.lua:6 dofile" .. declared,
    "lib/w.lua:6 dofile" .. beside, "lib/w.lua:7 loadfile" .. declared, "lib/w.lua:7 loadfile" .. beside,
    "lib/w.lua:8 loadstring" .. declared, "lib/w.lua:8 loadstring" .. beside, "lib/w.lua:9 loadstring" .. declared,
    "lib/w.lua:10 load" .. declared }, "; "), "every local, parameter and function named like a loader is refused, "
    .. "and every use of its name beside it is reported")
  found = chunk_loader_uses(read_lua_sources())
  assert_equal(#found, 0, table.concat(found, "; "))
end)

-- Every mention of tab.save in the script's Lua files (a call, or the
-- function passed on): a data file is written by lib/data_files.lua, to a
-- checked .part file renamed into place, never rewritten in place (#301)
-- (#2039: each spelling, as lua_field_uses reads it: tab.save, tab["save"],
-- tab:save and a local alias of tab)
local function tab_save_uses(sources)
  local found = {}
  for _, source in ipairs(sources) do
    for _, use in ipairs(lua_field_uses(source.text, "tab")) do
      if use.field == "save" then
        local line = select(2, source.text:sub(1, use.offset - 1):gsub("\n", "")) + 1
        table.insert(found, source.path .. ":" .. line .. " tab.save")
      end
    end
  end
  return found
end

test("no data file is written in place: strata.lua and lib/ never use tab.save (#301)", function()
  -- the scanner itself
  local found = tab_save_uses({ { path = "lib/x.lua", text = table.concat({
    "tab.save(value, path)",
    "local save = tab . save",
    '-- tab.save(value, path) in a comment; "tab.save(x)" in a string',
    "S.lib.data_files.write(path, value); params:save(1); mytab.save(x); tab.saved = 1",
    -- #2039: a string index, a colon call and a local alias are the same calls
    'tab["save"](t, path); tab:save(path)',
    "local t = tab; t.save(x, path); t.load(path)",
  }, "\n") } })
  assert_equal(table.concat(found, "; "), "lib/x.lua:1 tab.save; lib/x.lua:2 tab.save; lib/x.lua:5 tab.save; "
    .. "lib/x.lua:5 tab.save; lib/x.lua:6 tab.save",
    "each use is found, a string index's, a colon call's and an alias's too; comments, strings and other names are not")
  found = tab_save_uses(read_lua_sources())
  assert_equal(#found, 0, table.concat(found, "; "))
end)

-- #1380: norns strokes on half pixels, a pixel up and left of the layout,
-- so lines and outlines are drawn through lib/ui/text.lua's helpers
-- (filled one-pixel rects; the polyline helper the one stroke). Every
-- mention of screen.stroke, screen.line or screen.line_rel in the script's
-- Lua files outside that file, comments and strings left out
local DRAWING_HELPERS_FILE = "lib/ui/text.lua"

local function bare_stroke_uses(sources)
  local found = {}
  for _, source in ipairs(sources) do
    if source.path ~= DRAWING_HELPERS_FILE then
      for _, use in ipairs(lua_field_uses(source.text, "screen")) do
        local name = use.field
        if name == "stroke" or name == "line" or name == "line_rel" then
          local line = select(2, source.text:sub(1, use.offset - 1):gsub("\n", "")) + 1
          table.insert(found, source.path .. ":" .. line .. " screen." .. name)
        end
      end
    end
  end
  return found
end

test("no line or outline is stroked outside the drawing helpers (#1380)", function()
  -- the scanner itself
  local found = bare_stroke_uses({ { path = "lib/pages/x.lua", text = table.concat({
    "screen.move(1, 2); screen.line(3, 4)",
    "screen.rect(1, 2, 3, 4) screen . stroke()",
    "screen.line_rel(1, 0); screen.line_width(1)",
    '-- screen.stroke() in a comment; "screen.line(1, 2)" in a string',
    "screen.fill(); screen.rect(1, 1, 2, 2); S.lib.ui_text.vline(1, 2, 3); myscreen.line(1)",
    -- #1861: a string index and a local alias are the same calls
    'screen["line"](1, 2); screen [ \'line_rel\' ] (1, 0); screen["fill"]()',
    "local scr = screen; scr.stroke(); local width = screen.width; width.line = 1",
    -- a colon call strokes as well (norns' functions ignore the extra argument)
    "screen:stroke(); local s2 = screen; s2 : line(1, 2); screen:line_rel(1, 0); screen:fill(); scr:line(3, 4)",
  }, "\n") }, { path = DRAWING_HELPERS_FILE, text = "screen.line(1, 2); screen.stroke()" } })
  assert_equal(table.concat(found, "; "), "lib/pages/x.lua:1 screen.line; lib/pages/x.lua:2 screen.stroke; "
    .. "lib/pages/x.lua:3 screen.line_rel; lib/pages/x.lua:6 screen.line; lib/pages/x.lua:6 screen.line_rel; "
    .. "lib/pages/x.lua:7 screen.stroke; lib/pages/x.lua:8 screen.stroke; lib/pages/x.lua:8 screen.line; "
    .. "lib/pages/x.lua:8 screen.line_rel; lib/pages/x.lua:8 screen.line",
    "each use is found, a string index's, an alias's and a colon call's too; fills, other calls, comments, strings "
    .. "and the helpers' own file are not")
  found = bare_stroke_uses(read_lua_sources())
  assert_equal(#found, 0, table.concat(found, "; "))
end)

-- #1380 review: the stub's model of cairo's stroke is exact only where it
-- is pinned (test/norns_stubs.lua): on the device's lines and outlines,
-- on the fixture's cairo polylines and on every LFO wave (pages_lfo_test).
-- So the polyline helper is the script's one stroke and the LFO page its
-- one caller; a new caller pins its strokes to cairo's pixels as the LFO
-- page's are pinned, then joins this list
local POLYLINE_CALLERS = { ["lib/pages/lfo.lua"] = 1 }
-- The polyline calls in sources { { path, text } }: { path = count }
local function polyline_calls(sources)
  local calls = {}
  for _, source in ipairs(sources) do
    for _, use in ipairs(lua_field_uses(source.text, "ui_text")) do
      if use.field == "polyline" then calls[source.path] = (calls[source.path] or 0) + 1 end
    end
  end
  return calls
end

test("the polyline helper is the one stroke, and the LFO page its one caller (#1380)", function()
  local strokes, sources = 0, read_lua_sources()
  for _, source in ipairs(sources) do
    local sanitized = sync_check.sanitize_lua(source.text)
    if source.path == DRAWING_HELPERS_FILE then
      for _, use in ipairs(lua_field_uses(source.text, "screen")) do
        if use.field == "stroke" then strokes = strokes + 1 end
      end
      local body = sanitized:match("function M%.polyline%b()(.-)\n  end\n")
      assert_true(body and body:find("screen%s*%.%s*stroke") ~= nil, "polyline strokes")
    end
  end
  -- #1861: a call through a local alias of the helpers' table or a string index is a call
  local probe = polyline_calls({ { path = "lib/pages/x.lua", text = table.concat({ "local t = S.lib.ui_text; t.polyline({})",
    'S.lib.ui_text["polyline"]({}); S.lib.ui_text.polyline({})', "-- S.lib.ui_text.polyline({})",
    "S.lib.ui_text.vline(1, 2, 3); local polyline = 1", "S.lib.ui_text:polyline({}); t : polyline({})" }, "\n") } })
  assert_equal(probe["lib/pages/x.lua"], 5,
    "an alias's call, a string index's, a plain call and a colon call; a comment, another helper and a local are not")
  local calls = polyline_calls(sources)
  assert_equal(strokes, 1, "one screen.stroke in " .. DRAWING_HELPERS_FILE .. ": polyline's")
  for path, count in pairs(calls) do
    assert_equal(count, POLYLINE_CALLERS[path], path .. " calls polyline (a new caller pins its strokes to cairo)")
  end
  for path, count in pairs(POLYLINE_CALLERS) do assert_equal(calls[path], count, path .. " still calls polyline") end
end)

-- 3.9 (design section 3, #870): a clock is stopped through the clock
-- helper (lib/clocks.lua, S.lib.clocks.stop or cancel), which never cancels
-- one whose resume may be posted (#626). These files still call
-- clock.cancel themselves, as often as listed; each moves onto the helper
-- in the package that owns it and removes its line, so the list only
-- shrinks (empty since 4g, #906: buffers.data's save clock is the side
-- files' writer's)
local BARE_CANCEL_FILES = {
}
-- The files that keep their clock.cancel: the first eight cancel a clock
-- only as the script starts or ends, when no resume can go astray (the side
-- files' writer cancels its timed write at cleanup only, for buffers.data
-- and samples.data too since #906); the sequencer and the quantized actions
-- keep their own rule, ruled on and tested apart (plan ruling 2)
local EDGE_CANCEL_FILES = {
  ["strata.lua"] = 1, ["lib/ui/frame.lua"] = 1, ["lib/lfos.lua"] = 2, ["lib/engine_sync.lua"] = 1,
  ["lib/playheads.lua"] = 1, ["lib/waveforms.lua"] = 1, ["lib/side_files.lua"] = 1,
  ["lib/factory.lua"] = 1,
  ["lib/sequencer.lua"] = 2, ["lib/quantize.lua"] = 3,
}
local CLOCK_HELPER_FILE = "lib/clocks.lua"

-- Every mention of clock.cancel in the script's Lua files (a call, or the
-- function passed on), in each spelling lua_field_uses reads (#2039:
-- clock["cancel"], clock:cancel, a local alias of clock), counted by file,
-- comments and strings left out
local function clock_cancel_counts(sources)
  local counts = {}
  for _, source in ipairs(sources) do
    for _, use in ipairs(lua_field_uses(source.text, "clock")) do
      if use.field == "cancel" then counts[source.path] = (counts[source.path] or 0) + 1 end
    end
  end
  return counts
end

test("clock.cancel is called only in lib/clocks.lua and the listed files, as often as listed", function()
  -- the scanner itself
  local counts = clock_cancel_counts({ { path = "lib/x.lua", text = table.concat({
    "clock.cancel(id)",
    "local cancel = clock . cancel",
    '-- clock.cancel(id) in a comment; "clock.cancel(x)" in a string',
    "S.lib.clocks.cancel(handle); myclock.cancel(x); clock.canceled = 1",
    -- #2039: a string index, a colon call and a local alias of clock
    'clock["cancel"](id); clock:cancel(id)',
    "local c = clock; c.cancel(id); c.run(f)",
  }, "\n") } })
  assert_equal(counts["lib/x.lua"], 5, "a call and a reference are found, a string index's, a colon call's and an "
    .. "alias's too; comments, strings and other names are not")
  local problems = {}
  for path in pairs(BARE_CANCEL_FILES) do
    if EDGE_CANCEL_FILES[path] then table.insert(problems, path .. " is in both lists") end
  end
  counts = clock_cancel_counts(read_lua_sources())
  for path, count in pairs(counts) do
    local listed = BARE_CANCEL_FILES[path] or EDGE_CANCEL_FILES[path]
    if path ~= CLOCK_HELPER_FILE and listed ~= count then
      table.insert(problems, path .. " calls clock.cancel " .. count .. " times, listed " .. tostring(listed))
    end
  end
  for _, list in ipairs({ BARE_CANCEL_FILES, EDGE_CANCEL_FILES }) do
    for path, listed in pairs(list) do
      if not counts[path] then
        table.insert(problems, path .. " is listed for " .. listed .. " but calls clock.cancel no more: remove its line")
      end
    end
  end
  assert_true((counts[CLOCK_HELPER_FILE] or 0) > 0, CLOCK_HELPER_FILE .. " cancels the clocks it ends")
  table.sort(problems)
  assert_equal(#problems, 0, table.concat(problems, "\n"))
end)

-- 3.9 (#1013): a test counts voices from S.constants.NUM_VOICES (a loaded
-- script's) or h.voice_count() (no load), never a bare 7, so the tests
-- check every voice if the count changes. The scan reads every Lua file of
-- the harness and the unit tests (test/*.lua, test/unit/*_test.lua). These
-- files keep loops ending at a bare 7 that count something else, as often
-- as listed, each with its reason; the list only shrinks. Its limits, as
-- BARE_CANCEL_FILES': a count per file, so a voice loop that takes the
-- place of a listed loop removed in the same change is not seen, and a new
-- loop of another kind is written from a named constant, not listed
local SEVEN_LOOP_FILES = {
  ["test/unit/grid_pane_test.lua"] = { 4, "a pane's lines 1-7 (and 5-7 of a 64's half): coordinates" },
  ["test/unit/grid_pages_scenes_test.lua"] = { 1, "the corner keys 5-7 of line 7: coordinates" },
  ["test/unit/io_ii_test.lua"] = { 7, "a device's ports and outputs 1-7 (ER-301, TELEXo, a gate device)" },
  ["test/unit/sequencer_test.lua"] = { 1, "k, the steps played before a direction change" },
}

-- Every numeric for loop ending at a bare 7 (for <name> = <start>, 7 do,
-- with or without a step) in the given sources, counted by file, comments
-- and strings left out
local function seven_loop_counts(sources)
  local counts = {}
  for _, source in ipairs(sources) do
    local sanitized = sync_check.sanitize_lua(source.text)
    for range in sanitized:gmatch("%f[%w_]for%s+[%a_][%w_]*%s*=([^\n]-)%f[%w_]do%f[^%w_]") do
      if range:match("^[^,]*,%s*7%s*$") or range:match("^[^,]*,%s*7%s*,") then
        counts[source.path] = (counts[source.path] or 0) + 1
      end
    end
  end
  return counts
end

-- The problems of counts against a list of {count, reason} by path: a
-- count that differs from its file's line (none listed included), a line
-- whose file has no such loop, a line with no reason
local function seven_loop_problems(counts, listed_files)
  local problems = {}
  for path, count in pairs(counts) do
    local listed = listed_files[path] and listed_files[path][1]
    if listed ~= count then
      table.insert(problems, path .. " has " .. count .. " loops ending at a bare 7, listed " .. tostring(listed)
        .. ": count voices from S.constants.NUM_VOICES or h.voice_count()")
    end
  end
  for path, entry in pairs(listed_files) do
    if type(entry[2]) ~= "string" or #entry[2] == 0 then table.insert(problems, path .. " gives no reason") end
    if not counts[path] then
      table.insert(problems, path .. " is listed for " .. entry[1] .. " but has no such loop: remove its line")
    end
  end
  table.sort(problems)
  return problems
end

test("no unit test counts voices with a bare 7 (#1013)", function()
  -- the scanner itself: the two faults of #1013's guard are found, a step too
  local counts = seven_loop_counts({ { path = "test/unit/x_test.lua", text = table.concat({
    "for voice_idx = 1, 7 do end",
    'for i = 1, 7 do params:set("v" .. i .. "_amp", 0) end',
    "for voice=3,7 do end",
    "for v = 1, 7, 1 do end",
    '-- for v = 1, 7 do in a comment; "for v = 1, 7 do" in a string',
    "for v = 1, NUM_VOICES do end; for v = 1, 17 do end; for v = 1, 70 do end",
    "for x = first, first + 7 do end; for _, v in ipairs(list) do end; for v = 7, 1, -1 do end",
  }, "\n") } })
  assert_equal(counts["test/unit/x_test.lua"], 4, "each loop ending at 7 is found; comments, strings and other ends are not")
  -- the comparison itself
  local controls = seven_loop_problems({ ["a"] = 2, ["b"] = 1, ["c"] = 1 },
    { ["a"] = { 1, "why" }, ["c"] = { 1, "why" }, ["d"] = { 1, "why" }, ["e"] = { 1, "" } })
  assert_equal(table.concat(controls, "\n"), table.concat({
    "a has 2 loops ending at a bare 7, listed 1: count voices from S.constants.NUM_VOICES or h.voice_count()",
    "b has 1 loops ending at a bare 7, listed nil: count voices from S.constants.NUM_VOICES or h.voice_count()",
    "d is listed for 1 but has no such loop: remove its line",
    "e gives no reason",
    "e is listed for 1 but has no such loop: remove its line",
  }, "\n"), "listed 1 with 2, an unlisted file, a line with no loop and one with no reason each fail; c passes")
  local sources = {}
  local function add(path)
    local file = assert(io.open(repo_root .. "/" .. path, "r"))
    table.insert(sources, { path = path, text = file:read("*a") })
    file:close()
  end
  local listing = assert(io.popen("ls -1 " .. h.shell_quote(repo_root .. "/test")))
  for name in listing:read("*a"):gmatch("[^\n]+") do
    if name:match("%.lua$") then add("test/" .. name) end
  end
  listing:close()
  local harness = {}
  for _, source in ipairs(sources) do harness[source.path] = true end
  assert_true(harness["test/helpers.lua"] and harness["test/norns_stubs.lua"], "the harness's files are read")
  for _, name in ipairs(h.unit_files(repo_root .. "/test/unit")) do add("test/unit/" .. name) end
  local problems = seven_loop_problems(seven_loop_counts(sources), SEVEN_LOOP_FILES)
  assert_equal(#problems, 0, table.concat(problems, "\n"))
end)

-- 3.9 (#909): a grain-restart hook is told its reason ("start" or
-- "source"), so none reads voice.active to tell a start from a switch.
-- Extract one function body from the sanitized call or from the named
-- local's declaration. In Lua, function, if and do (including a loop's
-- do) each take one end. An inline function must be the whole argument.
local function restart_hook_body(call, code)
  local name = call:match("^%(%s*([%a_][%w_]*)%s*%)$")
  local rest
  if name then
    local declaration = "%f[%w_]local%s+function%s+" .. name .. "%s*%b()"
    local _, params_end = code:find(declaration)
    if not params_end or code:find(declaration, params_end + 1) then return nil end
    rest = code:sub(params_end + 1)
  else
    rest = call:match("^%(%s*function%s*%b()(.*)$")
    if not rest then return nil end
  end
  local depth = 1
  for word, after in rest:gmatch("([%a_][%w_]*)()") do
    if word == "function" or word == "if" or word == "do" then
      depth = depth + 1
    elseif word == "end" then
      depth = depth - 1
      if depth == 0 then
        if name or rest:match("^%s*%)$", after) then return rest:sub(1, after - 1) end
        return nil
      end
    end
  end
end

-- Find each registration before looking at its argument. The balanced
-- parentheses cover the whole inline body, regardless of its line breaks.
-- A registration we cannot resolve is a failure at its own file and line.
local function grain_restart_hook_reads(sources)
  local hooks, reads = {}, {}
  for _, source in ipairs(sources) do
    local code = sync_check.sanitize_lua(source.text)
    for start, open in code:gmatch("()%f[%w_]register_grain_restart%s*()%(") do
      -- Spaces and newlines can separate names from their dots or method colon.
      local before = code:sub(1, start - 1):gsub("([%w_])%s*([.:])%s*", "%1%2")
      if not before:match("%f[%w_]function%s+[%w_.:]*%s*$") then
        local _, newlines = source.text:sub(1, start - 1):gsub("\n", "")
        local where = source.path .. ":" .. (newlines + 1)
        hooks[#hooks + 1] = where
        local call = code:match("^%b()", open) or ""
        local body = restart_hook_body(call, code)
        if not body then
          reads[#reads + 1] = where .. " (expected an inline function or a named local function)"
        elseif body:find("%.%s*active%f[^%w_]") then
          reads[#reads + 1] = where
        end
      end
    end
  end
  return hooks, reads
end

test("multiline grain-restart hooks are scanned and an unsupported argument fails closed", function()
  local hooks, reads = grain_restart_hook_reads({ { path = "probe.lua", text = [[
local function clean(v) return v end
local function unsafe(v) return v.active end
S.register_grain_restart(
  clean)
S.register_grain_restart(
  -- a named hook
  unsafe)
S.register_grain_restart(
  function(v)
    if v then return v.active end
  end)
S.register_grain_restart(
  function(v) return v end)
S.register_grain_restart(
  build_hook())
function M.register_grain_restart(fn) end
local example = "S.register_grain_restart(unsafe)"
-- S.register_grain_restart(unsafe)
S.register_grain_restart(function() end and unsafe or function() end)
function S . register_grain_restart(fn) end
function namespace
  . S
  : register_grain_restart(fn) end
function unrelated() end
S . register_grain_restart(unsafe)
]] } })
  assert_equal(table.concat(hooks, " "), "probe.lua:3 probe.lua:5 probe.lua:8 probe.lua:12 probe.lua:14 probe.lua:19 probe.lua:25",
    "each registration is counted once, including a call with an unsupported expression")
  assert_equal(#reads, 5, "three forbidden reads and two unrecognized hook expressions")
  assert_equal(reads[1], "probe.lua:5", "the named function reads .active")
  assert_equal(reads[2], "probe.lua:8", "the inline function reads .active")
  assert_true(reads[3]:match("^probe%.lua:14 ") ~= nil, "report the unrecognized argument at its registration")
  assert_true(reads[4]:match("^probe%.lua:19 ") ~= nil, "a function literal inside an expression is not the hook")
  assert_equal(reads[5], "probe.lua:25", "a call following another function definition still runs the check")
end)

test("no grain-restart hook reads voice.active", function()
  -- the scanner itself
  local hooks, reads = grain_restart_hook_reads({ { path = "lib/x.lua", text = table.concat({
    "S.register_grain_restart(function(v) settle(v) end)",
    "S.register_grain_restart(function(v, reason)",
    "  if not S.voices[v].active then x() end",
    "end)",
    "local function named(v)",
    "  y(v) -- S.voices[v].active in a comment",
    "end",
    "S.register_grain_restart(named)",
    "S.register_grain_restart(function(v) z(S.voices[v].active) end)",
    "  S.register_grain_restart(function(v)",
    "    if reason == 'start' then q() end",
    "  end)",
    "w = S.voices[1].active",
    "function M.register_grain_restart(fn) end",
  }, "\n") } })
  assert_equal(table.concat(hooks, " "), "lib/x.lua:1 lib/x.lua:2 lib/x.lua:8 lib/x.lua:9 lib/x.lua:10",
    "every registration is found, the register function's own definition not")
  assert_equal(table.concat(reads, " "), "lib/x.lua:2 lib/x.lua:9",
    "a body that reads .active is found; a comment and the code after a body are not")
  hooks, reads = grain_restart_hook_reads(read_lua_sources())
  local files = {}
  for _, where in ipairs(hooks) do files[where:match("^(.-):")] = true end
  for _, path in ipairs({ "lib/notes.lua", "lib/midi_in.lua", "lib/scan.lua", "lib/playheads.lua", "lib/positions.lua" }) do
    assert_true(files[path], path .. "'s grain-restart hook is found")
  end
  assert_true(#hooks >= 7, "the script's seven hooks are found: " .. table.concat(hooks, " "))
  assert_equal(#reads, 0, "a grain-restart hook reads its reason, never .active: " .. table.concat(reads, " "))
end)

-- 3.7 (design decision 21): a data file is loaded from its format floor
-- (SCENE_FORMAT_FLOOR, BUFFER_FORMAT_FLOOR) to the build's version, and set
-- aside otherwise; no code converts a particular older version. The scan
-- reads the code of every Lua file under lib/ (comments and strings left
-- out) and finds each comparison (<, <=, >, >=, == or ~=) one of whose
-- operands is a file's version while the other is a number literal or a
-- name that is neither a floor (ending in _FLOOR) nor a build version
-- (ending in _DATA_VERSION, or a version itself); and the names the old
-- conversions keyed on. An operand is the primary expression next to the
-- operator: a name chain, a number, or a parenthesized or called one. A
-- file's version is a name chain inside the operand whose last part is
-- `version` or ends in `_version` and which does not start with a constant
-- table (`NOTES.version`, `PROTOCOL.cc.version` are the build's own)
local VERSION_COMPARISONS = { ["<"] = true, ["<="] = true, [">"] = true, [">="] = true, ["=="] = true, ["~="] = true }
local CHAIN_CHARS = "[%w_%.:]"

-- The index of the bracket matching the one at index (step 1 forward from
-- an opening one, -1 back from a closing one), or nil
local function matching_bracket(text, index, step)
  local open, close = "(", ")"
  if text:sub(index, index) == "[" or text:sub(index, index) == "]" then open, close = "[", "]" end
  if step < 0 then open, close = close, open end
  local depth = 0
  while index >= 1 and index <= #text do
    local char = text:sub(index, index)
    if char == open then depth = depth + 1 elseif char == close then depth = depth - 1 end
    if depth == 0 then return index end
    index = index + step
  end
  return nil
end

-- The operand left of position `before` (exclusive) and right of `after`
local function left_operand(text, before)
  local index = before - 1
  while index >= 1 and text:sub(index, index):match("%s") do index = index - 1 end
  local finish = index
  while index >= 1 do
    local char = text:sub(index, index)
    if char == ")" or char == "]" then
      index = (matching_bracket(text, index, -1) or 1) - 1
    elseif char:match(CHAIN_CHARS) then
      index = index - 1
    else
      break
    end
  end
  return text:sub(index + 1, finish)
end

local function right_operand(text, after)
  local index = after
  while index <= #text and text:sub(index, index):match("%s") do index = index + 1 end
  local start = index
  if text:sub(index, index) == "-" then index = index + 1 end
  while index <= #text do
    local char = text:sub(index, index)
    if char == "(" or char == "[" then
      index = (matching_bracket(text, index, 1) or #text) + 1
    elseif char:match(CHAIN_CHARS) then
      index = index + 1
    elseif char == '"' or char == "'" then
      local close = text:find(char, index + 1, true)
      index = (close or #text) + 1
      break
    else
      break
    end
  end
  return text:sub(start, index - 1)
end

-- Whether a name chain is a version, and whether it starts with a
-- constant table (two or more capitals: NOTES, RIG, GRID_ROTATION; never S
-- or M, the state and module tables, where a file's version may be kept)
local function is_version_chain(chain)
  local last = chain:match("([%w_]+)$") or ""
  return last == "version" or last:match("_version$") ~= nil
end
local function is_constant_chain(chain) return chain:match("^%u[%u%d_]+[%.:]") ~= nil end

-- The text with each bracketed string key that names a version
-- (`["version"]`, `['file_version']`) written as the same field, `.version`,
-- padded with "_" in front so the length stays: the sanitizer blanks a
-- string's text, and the field would be lost
local function version_keys_as_fields(text)
  return (text:gsub("(%[%s*([\"'])([%w_]*)%2%s*%])", function(whole, _, key)
    if key == "version" or key:match("_version$") then return string.rep("_", #whole - #key - 1) .. "." .. key end
    return nil
  end))
end

local function holds_file_version(operand)
  for chain in operand:gmatch("[%a_][%w_%.:]*") do
    if is_version_chain(chain) and not is_constant_chain(chain) then return true end
  end
  return false
end

-- Whether an operand may stand beside a file's version: anything but a
-- number literal or a bare name that is no floor, no build version and no
-- version (nil, true and false are allowed; so are strings and calls)
local function allowed_beside_version(operand)
  if operand:match("^%-?%.?%d") then return false end
  if not operand:match("^[%a_][%w_%.:]*$") then return true end
  if operand == "nil" or operand == "true" or operand == "false" then return true end
  return operand:match("_FLOOR$") ~= nil or operand:match("_DATA_VERSION$") ~= nil or is_version_chain(operand)
end

local function old_version_uses(sources)
  local found = {}
  for _, source in ipairs(sources) do
    if source.path:match("^lib/") then
      local sanitized = sync_check.sanitize_lua(version_keys_as_fields(source.text))
      local function line_of(position)
        return source.path .. ":" .. select(2, sanitized:sub(1, position - 1):gsub("\n", "")) + 1
      end
      for start, operator, stop in sanitized:gmatch("()([<>=~]=?)()") do
        if VERSION_COMPARISONS[operator] then
          local left, right = left_operand(sanitized, start), right_operand(sanitized, stop)
          if (holds_file_version(left) and not allowed_beside_version(right))
            or (holds_file_version(right) and not allowed_beside_version(left)) then
            table.insert(found, line_of(start) .. " " .. left .. " " .. operator .. " " .. right)
          end
        end
      end
      for start, name in sanitized:gmatch("()%f[%w_]([%w_]*version)%f[^%w_]") do
        if name == "from_version" or name == "before_version" then table.insert(found, line_of(start) .. " " .. name) end
      end
    end
  end
  table.sort(found)
  return found
end

-- The scan's matcher, one line of code at a time: caught (true) or allowed
-- (false). A file's version is caught beside a number literal or a name
-- that is no floor (`_FLOOR`) and no build version (`_DATA_VERSION`, or
-- another version), on either side, bare or wrapped in parentheses or a
-- call; a name that only ends in "version" is no version
local VERSION_SCAN_CASES = {
  { "if version < 7 then end", true },
  { "if 5 > version then end", true },
  { "if version == 6 then end", true },
  { "if version ~= 7 then end", true },
  { "if loaded.version<7 then end", true },
  { "if 7 == loaded.version then end", true },
  { "if (loaded.version or 0) < 7 then end", true },
  { "if tonumber(loaded.version) < 7 then end", true },
  { "if version < OLD_FORMAT then end", true },
  { "if S.scene_file.version < 7 then end", true },
  { "if S.file_version ~= 6 then end", true },
  { "if M.loaded.version < 7 then end", true },
  { 'if loaded["version"] < 7 then end', true },
  { "if version < SCENE_FORMAT_FLOOR then end", false },
  { "if version > BUFFER_DATA_VERSION then end", false },
  { "if inversion > 0 then end", false },
  { "if conversion == 1 then end", false },
  { "if value.version == NOTES.version and loaded.version ~= spec.version then end", false },
  { 'if version == nil or type(version) == "number" then end', false },
  { "if msg.cc <= PROTOCOL.cc.version then end", false },
  { "local t = {version = 7}", false },
}

test("the scan for old versions catches a version on either side and allows only a floor", function()
  local wrong = {}
  for _, case in ipairs(VERSION_SCAN_CASES) do
    local found = old_version_uses({ { path = "lib/x.lua", text = case[1] } })
    if (#found > 0) ~= case[2] then
      table.insert(wrong, (case[2] and "not caught: " or "not allowed: ") .. case[1])
    end
  end
  assert_equal(table.concat(wrong, " | "), "", "every case as the table says")
end)

test("no Lua file compares a file's version with a number below its floor", function()
  -- the scanner itself
  local found = old_version_uses({ { path = "lib/x.lua", text = table.concat({
    "if loaded.version < 5 then end",
    "if 5 > file_version then end",
    "if data.version == 6 or version ~= 2 or version >= 3 then end",
    "local function f(scene, from_version) end",
    "local r = {before_version = 6}",
    '-- version < 3 in a comment; "from_version" in a string',
    "if version < SCENE_FORMAT_FLOOR or version > SCENE_DATA_VERSION then end",
    "local t = {version = 7}; if value.version == NOTES.version then end",
  }, "\n") }, { path = "strata.lua", text = "if version < 2 then end" } })
  assert_equal(table.concat(found, "; "), table.concat({ "lib/x.lua:1 loaded.version < 5",
    "lib/x.lua:2 5 > file_version", "lib/x.lua:3 data.version == 6", "lib/x.lua:3 version >= 3",
    "lib/x.lua:3 version ~= 2", "lib/x.lua:4 from_version", "lib/x.lua:5 before_version" }, "; "),
    "each literal comparison under lib/ is found, either way round; comments, strings, named floors and"
      .. " versions, an assignment and other files are not")
  found = old_version_uses(read_lua_sources())
  assert_equal(#found, 0, table.concat(found, "; "))
end)

test("S is init's upvalue and holds the registries", function()
  load_strata()
  local upvalue
  for index = 1, math.huge do
    local name, value = debug.getupvalue(init, index)
    if not name then break end
    if name == "S" then upvalue = value end
  end
  assert_equal(type(upvalue), "table", "init's upvalue S")
  local S = local_value("S")
  assert_equal(S, upvalue, "local_value finds S")
  for _, registry in ipairs({ "pages", "params", "cleanup", "grid_layouts" }) do
    assert_equal(type(S.registry[registry]), "table", "S.registry." .. registry)
  end
  -- lookups look in S, then S.constants, then the upvalues; setters write where the name was found
  S.lookup_probe = 1; S.constants = { constant_probe = 2 }; S.NUM_VOICES = 99
  assert_equal(local_value("lookup_probe"), 1, "a field of S")
  assert_equal(local_value("constant_probe"), 2, "a field of S.constants")
  assert_equal(local_value("NUM_VOICES"), 99, "S before the upvalues")
  S.NUM_VOICES = nil; S.__declared.NUM_VOICES = nil  -- a name S never declared
  assert_equal(local_value("NUM_VOICES"), 7, "the upvalues last")
  local _, set_field = find_upvalue("lookup_probe"); set_field(3)
  local _, set_constant = find_upvalue("constant_probe"); set_constant(4)
  assert_equal(S.lookup_probe, 3, "the setter writes into S")
  assert_equal(S.constants.constant_probe, 4, "the setter writes into S.constants")
  assert_equal(S.constant_probe, nil, "and not into S")
  S.lookup_probe = nil; S.constants = nil
end)

test("a field of S assigned nil stays reachable by name", function()
  load_strata()
  local S = local_value("S")
  assert_true(S.__declared.registry, "the registries are a declared key")
  S.some_clock = nil  -- as a module declares a clock that is not running
  assert_true(S.__declared.some_clock, "the nil assignment is recorded")
  local ok, value = pcall(local_value, "some_clock")
  assert_true(ok, "a declared nil field is found: " .. tostring(value))
  assert_equal(value, nil, "its value is nil")
  local _, set_field = find_upvalue("some_clock"); set_field(7)
  assert_equal(rawget(S, "some_clock"), 7, "the setter writes into S")
  S.some_clock = nil
  assert_equal(local_value("some_clock"), nil, "set back to nil, still found")
  assert_true(not pcall(local_value, "never_declared_name"), "a name never assigned is still not found")
end)

test("a reload builds a fresh S that shares no tables", function()
  load_strata(); local first = local_value("S")
  load_strata(); local second = local_value("S")
  assert_true(first ~= second, "a reload builds a new S")
  local function tables_in(root)
    local found, pending = {}, { root }
    while #pending > 0 do
      local value = table.remove(pending)
      if not found[value] then
        found[value] = true
        for key, inner in pairs(value) do
          if type(key) == "table" then table.insert(pending, key) end
          if type(inner) == "table" then table.insert(pending, inner) end
        end
      end
    end
    return found
  end
  local in_second = tables_in(second)
  for key, value in pairs(first) do
    if type(value) == "table" then assert_true(second[key] ~= value, "S." .. tostring(key) .. " is shared") end
  end
  for value in pairs(tables_in(first)) do
    assert_true(not in_second[value], "the two loads share a table")
  end
  for name in pairs(package.loaded) do
    assert_true(not tostring(name):match("^lib[/.]"), "a module is cached in package.loaded: " .. tostring(name))
  end
end)

-- Module path -> the global functions defined there. Later moves add a
-- module's entry before moving its functions
local MODULE_HOMES = {
  ["lib/voices.lua"] = { "voice_uses_synth", "voice_uses_buffer", "voice_uses_input", "voice_uses_voice",
    "voice_source_voice", "voice_source_label", "voice_buffer_slot" },
  ["lib/ui/frame.lua"] = { "request_redraw", "draw_frame", "start_frame_clock", "stop_frame_clock" },
  ["lib/engine_sync.lua"] = { "send_param_to_engine", "engine_param_value", "toggle_voice", "toggle_lock",
    "sync_voice_values_to_engine" },
  ["lib/buffers.lua"] = { "scratch_take_path", "confirm_buffer_audio", "settle_buffer_slot",
    "set_buffer_file_param", "empty_buffer_state", "buffer_state_before_load", "load_buffer",
    "clear_buffer", "buffer_save_path", "save_buffer", "buffer_load_failed", "buffer_save_result",
    "save_buffers_to_disk", "load_buffers_from_disk", "save_buffer_loop" },
  ["lib/record.lua"] = { "record_buffer" },
  ["lib/lfos.lua"] = { "add_lfo_params" },
  ["lib/mutation.lua"] = { "randomize_voice", "gentle_mutate", "drift_update", "mean_reverting_step",
    "set_drifted_param", "mutated_value", "clear_undo", "undo_available", "undo_randomize", "note_param_edit" },
  ["lib/scenes.lua"] = { "capture_scene", "recall_scene", "recall_scene_instant", "fill_scene",
    "validate_scene", "validate_scene_data", "save_scenes_to_disk", "load_scenes_from_disk",
    "scene_sequencer_start", "scene_sequencer_stop", "cancel_scene_transition", "with_traceback",
    "scene_transition_targets", "wait_for_scene_transition" },
  ["lib/midi_in.lua"] = { "attach_midi", "midi_init", "midi_event", "midi_device_name",
    "midi_bend_follow_selection", "reset_midi_input", "midi_target_voice", "midi_note_on", "midi_note_off_for",
    "midi_pitchbend", "midi_set_bend" },
  ["lib/params_setup.lua"] = { "add_voice_params", "get_param_spec", "redraw_on_param_changes",
    "follow_clock_tempo", "install_tempo_change_handler", "restore_tempo_change_handler" },
  ["lib/ui/params.lua"] = { "set_binary_param", "param_range", "param_spans_zero", "param_default", "param_value_fraction",
    "param_fraction" },
  ["lib/ui/header.lua"] = { "draw_header", "draw_hints" },
  ["lib/ui/flash.lua"] = { "header_flash" },
  ["lib/ui/keys.lua"] = { "forget_held_keys" },
  ["lib/ui/alt.lua"] = { "alt_action" },
  ["lib/ui/detent.lua"] = { "delta_with_detent", "enc_param_delta" },
  ["lib/ui/menu_watch.lua"] = { "forget_keys_held_through_menu", "watch_menu_opening", "unwatch_menu_opening" },
  ["lib/pages/main.lua"] = { "update_voice_list", "main_param_entry", "main_param_id", "redraw_main" },
  ["lib/pages/fx.lua"] = { "redraw_fx" },
  ["lib/pages/lfo.lua"] = { "lfo_wave_value", "redraw_lfo" },
  ["lib/pages/buffer.lua"] = { "buffer_page_flash", "redraw_buffer",
    "close_buffer_file_selector", "release_superseded_file_selector" },
  ["lib/pages/setup.lua"] = { "redraw_setup", "setup_enc" },
  ["lib/arc/core.lua"] = { "arc_sweep_param", "arc_ring_fill", "arc_ring_fill_position", "arc_ring_fill_bipolar", "arc_ring_fill_param",
    "arc_whole_steps", "forget_arc_ticks", "arc_init", "first_arc_port", "arc_delta", "arc_key", "arc_redraw",
    "forget_arc_lfo_period_ticks" },
  ["lib/grid/core.lua"] = { "grid_init", "grid_key", "grid_redraw", "select_grid_voice" },
  ["lib/grid/faders.lua"] = { "voice_level_fader_keys", "fader_param_ids", "fader_page_count",
    "fader_zero_column", "fader_column_fraction", "set_param_from_column", "fader_position" },
  ["lib/sequencer.lua"] = { "toggle_pattern_step", "clear_pattern", "randomize_pattern", "pattern_toggle",
    "pattern_clock_start", "pattern_clock_stop", "step_brightness" },
}

test("functions live in their module", function()
  load_strata()
  for path, names in pairs(MODULE_HOMES) do
    for _, name in ipairs(names) do
      local value = rawget(_G, name)
      assert_equal(type(value), "function", name .. " is a global function")
      local source = debug.getinfo(value, "S").source
      assert_true(source:sub(-#path) == path, name .. " is defined in " .. path .. ", not " .. source)
    end
  end
end)

test("constants live in lib/constants.lua, a plain table", function()
  load_strata()
  local constants = local_value("S").constants
  assert_equal(type(constants), "table", "S.constants is a table")
  assert_equal(constants.NUM_VOICES, 7, "S.constants.NUM_VOICES")
  assert_equal(constants.UI_PAGES[1], "MAIN", "S.constants.UI_PAGES")
  local chunk = assert(loadfile(repo_root .. "/lib/constants.lua"))
  assert_equal(type(chunk()), "table", "lib/constants.lua returns a plain table, not a constructor")
end)

-- The global-reference check runs under Lua 5.3, norns' Lua, and is
-- skipped only under another interpreter (LuaJIT has no luac)
local GLOBAL_CHECK_RUNS = _VERSION == "Lua 5.3" and not rawget(_G, "jit")

-- Lua 5.3's luac for the global-reference check: `luac`, or Debian's
-- `luac5.3` (CI installs the lua5.3 package), when it reports 5.3; nil
-- when there is none (the check then fails) or under another interpreter
local function luac_53_command()
  if not GLOBAL_CHECK_RUNS then return nil end
  for _, command in ipairs({ "luac", "luac5.3" }) do
    local pipe = io.popen(command .. " -v 2>&1")
    if pipe then
      local version = pipe:read("*a"); pipe:close()
      if version:find("Lua 5%.3") then return command end
    end
  end
  return nil
end

local LUAC = luac_53_command()

-- The globals a file's bytecode reads (GETTABUP on _ENV) and writes
-- (SETTABUP on _ENV), from `luac -l -l -p`, as name -> "<path>:<line>" of
-- the first. A key in the first 256 constants names the global in the
-- instruction's comment (`; _ENV "name"`); a constant index above 255
-- cannot be an operand, so the key is a register, loaded before by
-- `LOADK <reg> ... ; "name"`. Keys found neither way are returned as
-- unresolved. `label` names the file in the result
local function global_accesses(file_path, label)
  local pipe = assert(io.popen(LUAC .. " -l -l -p '" .. file_path .. "' 2>&1"))
  local listing = pipe:read("*a"); pipe:close()
  local reads, writes, unresolved = {}, {}, {}
  -- opcodes that write no register A (the rest clear what LOADK put there)
  local keeps_register = { SETTABUP = true, SETTABLE = true, SETUPVAL = true, SETLIST = true, EQ = true,
    LT = true, LE = true, TEST = true, JMP = true, RETURN = true }
  local loaded = {}  -- register -> the string constant LOADK put there, in the function being read
  local listed = 0
  for line in listing:gmatch("[^\n]+") do
    if line:match("^main <") or line:match("^function <") then
      loaded = {}
    else
      local source_line, opcode, rest = line:match("^%s*%d+%s+%[(%-?%d+)%]%s+(%u+)(.*)$")
      local operands, comment = (rest or ""):match("^([^;]*);%s*(.-)%s*$")
      if not operands then operands, comment = rest, "" end
      if opcode then
        listed = listed + 1
        local numbers = {}
        for number in operands:gmatch("%-?%d+") do table.insert(numbers, tonumber(number)) end
        local where = label .. ":" .. source_line
        if opcode == "LOADK" then
          loaded[numbers[1]] = comment:match('^"(.*)"$')
        elseif (opcode == "GETTABUP" or opcode == "SETTABUP") and comment:match("^_ENV") then
          local key_operand = opcode == "GETTABUP" and numbers[3] or numbers[2]
          local name
          if key_operand < 0 then name = comment:match('^_ENV "([^"]*)"') else name = loaded[key_operand] end
          if not name then
            table.insert(unresolved, where .. " " .. opcode)
          else
            local into = opcode == "GETTABUP" and reads or writes
            into[name] = into[name] or where
          end
          if opcode == "GETTABUP" then loaded[numbers[1]] = nil end
        elseif not keeps_register[opcode] and numbers[1] then
          loaded[numbers[1]] = nil
        end
      end
    end
  end
  assert(listed > 0, "luac listed no instructions for " .. label .. ":\n" .. listing)
  return reads, writes, unresolved
end

test("unit files keep discarded return values local (#1137)", function()
  if not GLOBAL_CHECK_RUNS then
    real_print("     (skipped: the global-write check runs under Lua 5.3 only)")
    return
  end
  assert_true(LUAC, "the global-write check needs Lua 5.3's luac on PATH")
  local problems = {}
  for _, name in ipairs(h.unit_files(repo_root .. "/test/unit")) do
    local path = "test/unit/" .. name
    local _, writes = global_accesses(repo_root .. "/" .. path, path)
    if writes._ then problems[#problems + 1] = writes._ end
  end
  assert_equal(#problems, 0, "unit files write the global _: " .. table.concat(problems, ", "))
end)

-- The globals norns (as stubbed) and the Lua standard library provide: the
-- keys of _G right after stubs.install, with every global a script load
-- left behind cleared first (and put back after)
local function stub_global_names()
  local left_over = {}
  for name, value in next, _G do
    if not harness_globals[name] then left_over[name] = value end
  end
  for name in next, left_over do _G[name] = nil end
  stubs.install { signatures = signatures, engine_polls = engine_polls, engine_spec = engine_spec,
    data_dir = data_root .. "stub_globals/", quiet = true }
  local names = {}
  for name in next, _G do names[name] = true end
  for name, value in next, left_over do
    if rawget(_G, name) == nil then rawset(_G, name, value) end
  end
  return names
end

-- Globals Strata reads that neither a script file nor norns defines, found
-- by the check below. Each one is a known bug with a GitHub issue; remove
-- its entry when the bug is fixed
local KNOWN_UNDEFINED_GLOBALS = {}

-- Every global read from a list of { path, text } files (path relative to
-- `root`) that no file writes and no stub provides, as
-- "<path>:<line> reads <name>"
local function undefined_global_reads(root, sources, provided)
  local all_reads, written, problems = {}, {}, {}
  for _, source in ipairs(sources) do
    local reads, writes, unresolved = global_accesses(root .. "/" .. source.path, source.path)
    for _, entry in ipairs(unresolved) do
      table.insert(problems, entry .. " uses a global whose name the listing does not show")
    end
    for name in next, writes do written[name] = true end
    table.insert(all_reads, reads)
  end
  for _, reads in ipairs(all_reads) do
    for name, where in next, reads do
      if not written[name] and not provided[name] and not KNOWN_UNDEFINED_GLOBALS[name] then
        table.insert(problems, where .. " reads " .. name)
      end
    end
  end
  table.sort(problems)
  return problems
end

test("every global read is defined", function()
  if not GLOBAL_CHECK_RUNS then
    real_print("     (skipped: the global-reference check runs under Lua 5.3 only; " .. _VERSION
      .. (rawget(_G, "jit") and ", LuaJIT" or "") .. " has no luac)")
    return
  end
  -- under Lua 5.3 a missing luac is a failure, never a skip: this check
  -- is what finds a bare name a module move left behind
  assert_true(LUAC, "the global-reference check needs Lua 5.3's luac on PATH (`luac` or `luac5.3`, reporting 5.3)")
  local provided = stub_global_names()
  local problems = undefined_global_reads(repo_root, read_lua_sources(), provided)
  assert_equal(#problems, 0, "undefined globals:\n  " .. table.concat(problems, "\n  "))
  -- the scanner: constant keys, register keys (past 255 constants), reads
  -- in nested functions, and writes in any file
  local scratch = data_root .. "global_check"
  os.execute("mkdir -p '" .. scratch .. "/lib'")
  local filler = {}
  for index = 1, 300 do filler[index] = string.format("%q", "k" .. index) end
  local files = {
    { path = "strata.lua", text = "defined_a = 1\nlocal t = { " .. table.concat(filler, ", ") .. " }\n"
      .. "function late() return defined_b, missing_late end\nlate_global = 2\nprint(missing_early)\n" },
    { path = "lib/x.lua", text = "defined_b = defined_a + late_global\nreturn missing_in_module\n" },
  }
  for _, source in ipairs(files) do
    local out = assert(io.open(scratch .. "/" .. source.path, "w")); out:write(source.text); out:close()
  end
  local found = undefined_global_reads(scratch, files, provided)
  local names = {}
  for _, entry in ipairs(found) do table.insert(names, entry:match("reads (.*)$") or entry) end
  table.sort(names)
  assert_equal(table.concat(names, " "), "missing_early missing_in_module missing_late",
    "each undefined read is found, defined ones are not:\n  " .. table.concat(found, "\n  "))
  -- in the main chunk, past its 300 constants, the keys are registers; the
  -- nested function late has its own constants, so its keys are constants
  local reads, writes = global_accesses(scratch .. "/strata.lua", "strata.lua")
  assert_true(reads.print and reads.missing_early, "reads with a register key are seen")
  assert_true(writes.late_global and writes.late, "writes with a register key are seen")
  assert_true(writes.defined_a, "a write with a constant key is seen")
  assert_true(reads.missing_late and reads.defined_b, "reads with a constant key in a nested function are seen")
end)

-- Globals more than one script file may write, each with the files that
-- may write it: strata.lua defines key, enc and redraw; lib/pages/buffer.lua
-- puts back the script's own key and enc when the file selector fails, and
-- lib/ui/name_entry.lua (SCENES' and the voice picker's name entry, #849)
-- when the norns menu took a name entry over; a name entry puts norns.none
-- in redraw again (as textentry.enter does) when the menu closed over it
local GLOBALS_WRITTEN_IN_TWO_FILES = {
  key = { "strata.lua", "lib/pages/buffer.lua", "lib/ui/name_entry.lua" },
  enc = { "strata.lua", "lib/pages/buffer.lua", "lib/ui/name_entry.lua" },
  redraw = { "strata.lua", "lib/ui/name_entry.lua" },
}

-- Every global (a global function or any other value) that more than one
-- of a list of { path, text } files writes, unless every file writing it
-- is one its allowance (allowed[name], a list of paths) names, as
-- "<name>: <path>:<line>, <path>:<line>, ..."
local function globals_written_twice(root, sources, allowed)
  local homes, problems = {}, {}
  for _, source in ipairs(sources) do
    local _, writes = global_accesses(root .. "/" .. source.path, source.path)
    for name, where in next, writes do
      homes[name] = homes[name] or {}
      table.insert(homes[name], where)
    end
  end
  local function all_allowed(name, places)
    local paths = {}
    for _, path in ipairs(allowed[name] or {}) do paths[path] = true end
    for _, where in ipairs(places) do
      if not paths[where:match("^(.*):%d+$") or where] then return false end
    end
    return true
  end
  for name, places in next, homes do
    if #places > 1 and not all_allowed(name, places) then
      table.sort(places)
      table.insert(problems, name .. ": " .. table.concat(places, ", "))
    end
  end
  table.sort(problems)
  return problems
end

test("no global is defined in two files", function()
  if not GLOBAL_CHECK_RUNS then
    real_print("     (skipped: the global-reference check runs under Lua 5.3 only; " .. _VERSION
      .. (rawget(_G, "jit") and ", LuaJIT" or "") .. " has no luac)")
    return
  end
  assert_true(LUAC, "the duplicate-global check needs Lua 5.3's luac on PATH (`luac` or `luac5.3`, reporting 5.3)")
  local problems = globals_written_twice(repo_root, read_lua_sources(), GLOBALS_WRITTEN_IN_TWO_FILES)
  assert_equal(#problems, 0, "globals defined in more than one file (a later include replaces the earlier one):\n  "
    .. table.concat(problems, "\n  "))
  -- the scanner: a function or value defined in two files is found, one
  -- written twice in the same file, or only by the files its allowance
  -- names, is not; an allowed name written by a file its allowance does not
  -- name is found
  local scratch = data_root .. "duplicate_global_check"
  os.execute("mkdir -p '" .. scratch .. "/lib'")
  local files = {
    { path = "strata.lua", text = "function twice() end\nvalue_twice = 1\nonce = 1\nonce = 2\nfunction allowed() end\n"
      .. "function strayed() end\n" },
    { path = "lib/x.lua", text = "return function() function twice() end value_twice = 2 allowed = nil strayed = nil end\n" },
    { path = "lib/y.lua", text = "return function() strayed = nil end\n" },
  }
  for _, source in ipairs(files) do
    local out = assert(io.open(scratch .. "/" .. source.path, "w")); out:write(source.text); out:close()
  end
  local found = globals_written_twice(scratch, files,
    { allowed = { "strata.lua", "lib/x.lua" }, strayed = { "strata.lua", "lib/x.lua" } })
  local names = {}
  for _, entry in ipairs(found) do table.insert(names, entry:match("^([^:]*)")) end
  assert_equal(table.concat(names, " "), "strayed twice value_twice", "each global defined in two files is found:\n  "
    .. table.concat(found, "\n  "))
end)

-- The number of locals that can still be declared at a point of a file:
-- insert(text, probe) puts `local p1, ..., pN` there, and the largest N
-- that still loads is the answer (nil and the error when the text does not
-- load with no probe)
local function free_locals(text, chunk_name, insert)
  local function loads(count)
    local names = {}
    for index = 1, count do names[index] = "p" .. index end
    local probe = count > 0 and ("local " .. table.concat(names, ", ") .. "\n") or ""
    local chunk, problem = load(insert(text, probe), chunk_name)
    return chunk ~= nil, problem
  end
  local ok, problem = loads(0)
  if not ok then return nil, problem end
  local low, high = 0, 256
  while low < high do
    local middle = math.ceil((low + high) / 2)
    if loads(middle) then low = middle else high = middle - 1 end
  end
  return low
end

-- The probe at the end of a main chunk: before a module's final top-level
-- `return`, or after strata.lua's last line
local function probe_main_chunk(path)
  return function(text, probe)
    if path ~= "strata.lua" then
      local last
      for position in text:gmatch("()\nreturn[%s%(%{]") do last = position end
      if last then return text:sub(1, last) .. probe .. text:sub(last + 1) end
      if text:match("^return[%s%(%{]") then return probe .. text end
    end
    return text .. "\n" .. probe
  end
end

-- The probe at the end of a constructor (`return function(S) ... return M
-- end`): before its final `  return M\nend`. constructor_end is the
-- position of that line's newline, or nil for a file that ends otherwise
local CONSTRUCTOR_END = "\n  return M\nend"

local function constructor_end(text)
  local last, start = nil, 1
  while true do
    local found = text:find(CONSTRUCTOR_END, start, true)
    if not found then break end
    last, start = found, found + 1
  end
  if last and text:sub(last + #CONSTRUCTOR_END):match("^%s*$") then return last end
  return nil
end

local function probe_constructor(text, probe)
  local position = constructor_end(text)
  return text:sub(1, position) .. probe .. text:sub(position + 1)
end

-- strata.lua's main chunk keeps at least this many free locals, like every
-- module (it holds only the entry points)
local STRATA_MIN_FREE_LOCALS = 30

local PLAIN_TABLE_MODULE = "lib/constants.lua"  -- the one module that is not a constructor

local MODULE_MIN_FREE_LOCALS = 30

test("each file keeps 30 free locals", function()
  local problems = {}
  local function check(label, free, problem, minimum)
    if not free then
      table.insert(problems, label .. " does not load with the probe: " .. tostring(problem))
    elseif free < minimum then
      table.insert(problems, string.format("%s has %d free locals, fewer than %d", label, free, minimum))
    end
  end
  for _, source in ipairs(read_lua_sources()) do
    local minimum = source.path == "strata.lua" and STRATA_MIN_FREE_LOCALS or MODULE_MIN_FREE_LOCALS
    local free, problem = free_locals(source.text, "@" .. source.path, probe_main_chunk(source.path))
    check(source.path .. "'s main chunk", free, problem, minimum)
    -- every module but the plain table lib/constants.lua is a constructor
    -- ending in `  return M\nend`, so none escapes the constructor probe
    if source.path ~= "strata.lua" and source.path ~= PLAIN_TABLE_MODULE then
      if constructor_end(source.text) then
        free, problem = free_locals(source.text, "@" .. source.path, probe_constructor)
        check(source.path .. "'s constructor", free, problem, minimum)
      else
        table.insert(problems, source.path .. " does not end in the constructor's `  return M\nend`")
      end
    end
  end
  assert_equal(#problems, 0, table.concat(problems, "\n"))
  -- the probe itself: 190 locals leave 10 free in a main chunk; a
  -- constructor also holds S and M
  local names = {}
  for index = 1, 190 do names[index] = "v" .. index end
  local declared = "local " .. table.concat(names, ", ")
  assert_equal(free_locals(declared .. "\n", "=probe", probe_main_chunk("strata.lua")), 10, "main chunk")
  local module_text = "local a\nreturn function(S)\n  local M = {}\n  " .. declared .. "\n  return M\nend\n"
  assert_equal(free_locals(module_text, "=probe", probe_constructor), 8, "constructor")
  assert_equal(free_locals(module_text, "=probe", probe_main_chunk("lib/x.lua")), 199, "module main chunk")
  assert_equal(constructor_end("return {}\n"), nil, "a plain table module has no constructor")
end)

-- cleanup()'s steps, in the order cleanup has always run them: the files
-- are saved before anything stops, the LFOs give their destinations back
-- before the voices go off, MIDI is detached before the voices go off, the
-- controllers go dark, and the clock helper's retired clocks are canceled
-- last (3.9, #870: the grids' own step ends their hold clocks late). First
-- of all (#1384) the helper cancels every clock and disarms every metro it
-- owns, logged as one effect: the modules' own steps cancel theirs again
local CLEANUP_STEPS = { "clocks early", "tempo handler", "menu watch", "scenes saved", "macros saved", "sequences saved",
  "gestures saved",
  "matrix saved", "samples saved", "rig saved",
  "buffer paths saved",
  "startup clock", "frame clock", "drift metro", "mutation metro", "undo clock", "type settle", "pattern clock",
  "gesture recorders",
  "quantized actions", "scene sequencer", "scene transition",
  "morph clock", "macro clock", "factory clock", "zones learn", "matrix learn", "notes flush", "lfos", "playheads clock", "scan holds", "waveform loop",
  "engine budget",
  "buffer start reload", "buffer polls and timers", "slices poll", "record poll", "freeze poll", "input meter", "voice picker", "scale editor", "flashes", "modal owners",
  "targets ended",
  "remote closing", "ii stopped", "crow lines", "controllers", "remote", "osc event", "tape off", "midi handler", "midi out",
  "midi ports", "voices off", "engine gate", "grids dark", "arc dark", "clocks" }

test("cleanup runs every registered step in today's order", function()
  local context = load_strata()  -- init's start-up clock still waits to start voice 2
  local S = local_value("S")
  context.grid.plug(1, 16, 16)
  context.arc.plug(1)
  capture_scene(1)
  params:set("scene_sequencer_enabled", 1)
  params:set("mutation_enabled", 1)
  pattern_toggle()
  recall_scene(1, 5)
  params:set("strata_lfo1", 1)
  record_buffer(1)
  context.audio.register("/tmp/long.wav", { channels = 2, frames = 48000 * 60, rate = 48000 })
  load_buffer(2, "/tmp/long.wav"); S.lib.buffers.set_start(2, 5)  -- a start reload waits
  context.clock.run_for(0.11)         -- buffers.data's coalesced write (#566) has run
  buffer_page_flash("flash")
  randomize_voice(1)  -- after the recall, which clears the undo: its expiry clock runs
  header_flash("flash")
  S.lib.ui_keys.set_ui_page(S.constants.UI_PAGES.index.BUFFER)
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  S.lib.positions.hold_scan(1, true)  -- a scan hold for cleanup to end
  S.lib.engine_sync.deferrable(function()  -- a send past the budget waits: the flush clock runs
    for _ = 1, S.constants.ENGINE_BUDGET.messages_per_window + 1 do send_param_to_engine("drift_amount", 0) end
  end)
  params:set("morph", 0.5)  -- the morph clock waits to apply it
  params:set("macro_1", 0.5)  -- the macro clock waits to apply it
  params:set("gesture_2_quantize", 3)  -- recorder 1 plays a free loop (its metro), 2 a bar loop (its clock)
  for k = 1, 2 do S.lib.gestures.press(k); enc_param_delta(3, "reverb_mix", 1); S.lib.gestures.press(k) end
  params:set("quantize_actions", 2); S.lib.quantize.schedule("scene", function() end)  -- an action waits
  S.lib.matrix.learn(1)  -- matrix learn's timeout clock runs
  assert_true(S.lib.io_rig.set("e16_port", 2))  -- the controllers' echo clock runs while a port is set
  S.lib.midi_in.set_note_tap = function() end  -- the MIDI module's note tap (3.5's 2b): a stand-in
  S.lib.ui_zones.open(); S.lib.ui_zones.learn(1)  -- the zones editor's learn timeout clock runs
  S.lib.types.turn(1, 1)  -- 3.8: voice 1's type row holds a pending choice, its settle clock runs
  S.factory_clock = clock.run(function() clock.sleep(100) end)  -- 3.8: a factory set's load waits
  context.crow.plug(); params:set("crow_in2_mode", 2)  -- a crow with a jack set: its cleanup sends lines
  -- a remote grid on port 3 (3.6's 1d; the E16 above holds port 2): its hello attaches it and its draw clock runs
  S.lib.io_rig.set("remote_grid_port", 3)
  context.midi.plug(3, "iii grid")
  for cc, value in ipairs({ 16, 8, 1 }) do context.midi.send(3, { type = "cc", cc = cc - 1, val = value, ch = 1 }) end
  -- 3.9 (#870): a clock of the helper stopped near its wake, retired until it
  local retired = S.lib.clocks.run(function(handle) handle.sleep(S.constants.CLOCKS.sleep_margin / 2) end)
  S.lib.clocks.stop(retired)

  -- the steps' observable effects, each logged once in a row; "|" marks
  -- the start of each registered step
  local log = {}
  local early = false  -- inside the helper's first step: its cancels and stops are its one effect
  local function observe(step)
    if early then step = "clocks early" end
    if log[#log] ~= step then table.insert(log, step) end
  end
  local function watch_field(target, key, step)
    assert_equal(getmetatable(target), nil, "a plain table to watch " .. key .. " on")
    local value = rawget(target, key)
    rawset(target, key, nil)
    setmetatable(target, {
      __index = function(_, name) if name == key then return value end end,
      __newindex = function(self, name, new_value)
        if name == key then value = new_value; observe(step) else rawset(self, name, new_value) end
      end,
    })
  end
  local function watch_method(object, method, step, unless)
    local original = object[method]
    object[method] = function(...)
      if not (unless and unless()) then observe(step) end
      return original(...)
    end
  end
  local clocks = { { "startup clock", STARTUP.clock }, { "frame clock", local_value("UI_PAGES").frame_clock },
    { "undo clock", local_value("undo_clock") }, { "type settle", S.type_settle_clocks[1] },
    { "pattern clock", S.pattern_clock }, { "scene sequencer", S.scene_sequencer_clock },
    { "scene transition", S.scene_transition_clock }, { "buffer polls and timers", S.buffer_record_clocks[1] },
    { "waveform loop", S.lib.waveforms.read_clock }, { "buffer start reload", S.lib.buffers.start_reload_clocks[2] },
    { "flashes", S.lib.ui_flash.slots.hints.clock }, { "flashes", S.lib.ui_flash.slots.header.clock },
    { "playheads clock", S.lib.playheads.clock_id() }, { "engine budget", S.engine_budget_clock },
    { "morph clock", S.morph_clock }, { "macro clock", S.macro_clock }, { "factory clock", S.factory_clock },
    { "gestures saved", S.gesture_save_clock },  -- the recordings' timed write (#651), canceled as the step writes
    { "sequences saved", S.sequences_save_clock },  -- a first start's draw waits to be written, canceled the same way
    { "gesture recorders", S.gestures[2].clock }, { "quantized actions", S.lib.quantize.actions.scene.clock },
    { "zones learn", S.zones_learn_clock },
    { "matrix learn", S.matrix_learn_clock },
    { "remote", S.lib.io_remote.clock_id() },
    { "controllers", S.lib.io_controllers.clock_id() },
    { "lfos", S.lfo_clock },
    { "clocks", retired.id } }
  for voice_idx = 1, S.constants.NUM_VOICES do table.insert(clocks, { "pattern clock", S.pattern_clocks[voice_idx] }) end
  local clock_steps = {}
  for _, entry in ipairs(clocks) do
    assert_true(entry[2] ~= nil, entry[1] .. ": its clock runs before cleanup")
    clock_steps[entry[2]] = entry[1]
  end
  local param_steps = { mutation_enabled = "mutation metro", scene_sequencer_enabled = "scene sequencer" }
  local file_steps = { ["scenes.data"] = "scenes saved", ["buffers.data"] = "buffer paths saved",
    ["gestures.data"] = "gestures saved", ["macros.data"] = "macros saved", ["matrix.data"] = "matrix saved",
    ["io.data"] = "rig saved", ["sequences.data"] = "sequences saved", ["samples.data"] = "samples saved" }

  watch_field(clock, "tempo_change_handler", "tempo handler")
  watch_field(_menu, "set_mode", "menu watch")
  -- the data files' one writer (lib/data_files.lua), looked up as it is called
  local real_save = S.lib.data_files.write
  S.lib.data_files.write = function(path, value)
    observe(file_steps[path:match("[^/]*$")] or ("file " .. path))
    return real_save(path, value)
  end
  local real_cancel = clock.cancel
  clock.cancel = function(id) observe(clock_steps[id] or ("clock " .. tostring(id))); return real_cancel(id) end
  watch_method(S.drift_metro, "stop", "drift metro")
  watch_method(S.mutation_metro, "stop", "mutation metro")
  watch_method(S.gestures[1].pattern.metro, "stop", "gesture recorders")
  watch_method(S.lib.positions, "hold_scan", "scan holds")
  watch_method(S.lib.notes, "stop_flush", "notes flush")
  watch_method(S.lib.engine_gate, "uninstall", "engine gate")  -- #1391: norns' funcs back, what waits dropped
  watch_method(S.lib.io_targets, "stop_all", "targets ended")
  watch_method(S.lib.io_midi_out, "stop", "midi out")  -- lib/io/midi_out.lua: after the remote's release (#1010), the zones taken down, the express queue dropped
  watch_method(S.lib.io_ii, "stop", "ii stopped")  -- lib/io/ii.lua: the leaving sequence while it leads, then nothing more
  local real_set = params.set
  params.set = function(self, id, ...)
    if param_steps[id] then observe(param_steps[id]) end
    return real_set(self, id, ...)
  end
  watch_method(S.buffer_polls.state, "stop", "buffer polls and timers")
  watch_method(S.buffer_polls.load_failed, "stop", "buffer polls and timers")
  watch_method(context.polls.polls.bufferOnsets, "stop", "slices poll")
  watch_method(context.polls.polls.recordState, "stop", "record poll")
  watch_method(context.polls.polls.freezeEnded, "stop", "freeze poll")
  for _, name in ipairs({ "amp_in_l", "amp_in_r" }) do watch_method(context.polls.polls[name], "stop", "input meter") end
  watch_method(S.lib.ui_voice_picker, "close", "voice picker")  -- 3.8: an open picker closes
  watch_method(S.lib.ui_scale_editor, "close", "scale editor")  -- 3.8: an open editor closes
  watch_method(S.lib.ui_modal, "close_all", "modal owners")  -- 3.9 (#899): every owner still open closes
  watch_field(osc, "event", "osc event")  -- lib/io/osc.lua clears the OSC handler (feedback clock canceled first)
  watch_method(S.lib.io_tape, "stop", "tape off")  -- lib/io/tape.lua: its voices off, the mixer back (only while on)
  watch_field(S.midi_device, "event", "midi handler")
  watch_method(crow, "send", "crow lines")  -- lib/io/crow.lua: outputs to 0 V, inputs off
  watch_field(midi, "add", "midi ports")  -- lib/io/ports.lua puts back the hot-plug handlers it found
  local real_voice_off = engine.voiceOff
  engine.voiceOff = function(...) observe("voices off"); return real_voice_off(...) end
  -- a redraw clears the LEDs too: only a clear outside one counts
  local drawing = false
  local real_grid_redraw, real_arc_redraw = grid_redraw, arc_redraw
  grid_redraw = function(...) drawing = true; real_grid_redraw(...); drawing = false end
  arc_redraw = function(...) drawing = true; real_arc_redraw(...); drawing = false end
  for _, grid_port in pairs(S.grids) do
    watch_method(grid_port, "all", "grids dark", function() return drawing end)
  end
  watch_method(S.arc_device, "all", "arc dark", function() return drawing end)

  assert_equal(type(S.register_cleanup), "function", "S.register_cleanup")
  local registered = S.registry.cleanup
  -- the remote's started flag going down: its closing step's one effect (#1033)
  for _, record in ipairs(registered) do
    local step = record.fn
    record.fn = function(...)
      local was = S.lib.io_remote.started()
      step(...)
      if was and not S.lib.io_remote.started() then observe("remote closing") end
    end
  end
  for _, record in ipairs(registered) do
    local step = record.fn
    record.fn = function(...) table.insert(log, "|"); return step(...) end
    if record.order == S.constants.CLEANUP_ORDER.clocks_early then
      record.fn = function(...)
        table.insert(log, "|")
        early = true
        local done, failure = pcall(step, ...)
        early = false
        if not done then error(failure, 0) end
      end
    end
  end
  local ok, problem = pcall(cleanup)
  S.lib.data_files.write, clock.cancel, params.set = real_save, real_cancel, nil
  grid_redraw, arc_redraw = real_grid_redraw, real_arc_redraw
  assert_true(ok, tostring(problem))

  local expected = {}
  for _, step in ipairs(CLEANUP_STEPS) do table.insert(expected, "|"); table.insert(expected, step) end
  assert_equal(table.concat(log, ", "), table.concat(expected, ", "), "one registered step per effect, in order")
  -- S.constants.CLEANUP_ORDER names each step's order, and no two steps share one
  local orders = 0
  for _ in pairs(S.constants.CLEANUP_ORDER) do orders = orders + 1 end
  assert_equal(orders, #CLEANUP_STEPS, "CLEANUP_ORDER has one order per step")
  assert_equal(#registered, #CLEANUP_STEPS, "one registered step per order")
  assert_true(not pcall(S.register_cleanup, S.constants.CLEANUP_ORDER.lfos, function() end),
    "a second step at a taken order is refused")
  assert_true(not pcall(S.register_cleanup, nil, function() end), "an order is a number")
end)

-- init's start steps, in the order init has always run them, each with its
-- observable effects (each logged once in a row): the param records are
-- added and their actions wrapped first (no step), then the voice list, E1's
-- settings, the menu watch, the two metros, the buffer polls, the arc, the
-- grids, MIDI, the scenes and buffers files (one saved scene and one saved
-- buffer path), the start-up clock (voice 1 starts and syncs at once) and the
-- frame clock
local function start_steps()
  -- a start: the source, the type (3.8) and the grain values (the registered voice params'
  -- grain keys and syncs with them), voiceOn, then the voice-level values (#325)
  local voice_sync = { "engine.setGrainSource", "engine.setVoiceType", "engine.setGrainParam", "engine.voiceOn",
    "engine.setVoiceParam" }
  for _ = 1, local_value("NUM_MOD_SLOTS") do
    for _, command in ipairs({ "engine.setModSource", "engine.setModAmpAmt", "engine.setModFreqAmt" }) do
      table.insert(voice_sync, command)
    end
  end
  table.insert(voice_sync, "engine.setModSpeed")
  table.insert(voice_sync, "engine.setVoiceParam")
  for _, effect in ipairs({ "voice list built", "redraw requested", "grid redrawn" }) do
    table.insert(voice_sync, effect)
  end
  table.insert(voice_sync, 1, "clock started")
  return {
    { "engine gate", { "poll set commandCheck", "poll started commandCheck" } },  -- #1391: before anything sends
    { "started", {} },
    { "voice list", { "voice list built" } },
    { "voice layout states", {} },
    { "io layout states", {} },
    { "E1 settings", { "encoder 1 accel false", "encoder 1 sens 4" } },
    { "menu watch", { "menu watched" } },
    { "drift metro", { "metro created", "drift metro started" } },
    { "mutation metro", { "metro created" } },
    { "tuning", {} },
    { "buffer polls", { "poll set bufferState", "poll started bufferState", "poll set bufferLoadFailed",
      "poll started bufferLoadFailed", "poll set bufferSaveResult", "poll started bufferSaveResult",
      "engine.bindSaveResults", "poll set takeWriteFailed", "poll started takeWriteFailed" } },
    { "samples load", { "file read samples.data" } },
    { "input level polls", { "poll set amp_in_l", "poll started amp_in_l", "poll set amp_in_r",
      "poll started amp_in_r" } },
    { "slices poll", { "poll set bufferOnsets", "poll started bufferOnsets" } },
    { "record poll", { "poll set recordState", "poll started recordState" } },
    { "freeze poll", { "poll set freezeEnded", "poll started freezeEnded" } },
    { "arc", { "arc connected" } },
    { "grids", { "file read grids.data", "print grid 1 connected: 16x16", "grid redrawn" } },
    { "io rig", { "file read io.data" } },
    { "io ports", {} },
    { "midi", {} },
    { "io crow", {} },
    { "io ii", {} },
    { "io controllers", {} },
    { "io remote", {} },
    { "io osc", {} },
    { "scenes load", { "file read scenes.data", "print scenes loaded from scenes.data", "grid redrawn",
      "redraw requested" } },
    { "macros load", { "file read macros.data", "redraw requested", "grid redrawn" } },
    { "gestures load", { "file read gestures.data", "redraw requested", "grid redrawn" } },
    { "matrix load", { "file read matrix.data", "redraw requested" } },
    { "notes load", { "file read notes.data", "engine.setNotePool" } },
    { "buffers load", { "file read buffers.data", "engine.loadBuffer", "redraw requested", "grid redrawn",
      "print 1 buffers reloading from buffers.data" } },
    { "sequences load", { "file read sequences.data", "redraw requested" } },
    { "arp", {} },
    { "voice presets load", { "file read voices.data" } },
    { "factory first run", { "file read index.data" } },
    { "startup clock", voice_sync },
    { "lfo clock", { "clock started" } },
    { "frame clock", { "clock started" } },
    { "waveform loop", { "clock started" } },
    { "playheads", { "clock started" } },
    { "pattern transport", {} },
    { "io targets", {} },
  }
end

test("init runs every registered start step in today's order", function()
  -- a session that saved a scene and a buffer path, so both loads read a file
  local first = load_strata(); finish_startup(first)
  capture_scene(1)
  local recorded = first.audio_dir .. "kept.wav"
  io.open(recorded, "w"):close()
  load_buffer(1, recorded)
  cleanup()

  local log = {}
  local function observe(effect) if log[#log] ~= effect then table.insert(log, effect) end end
  local function wrap_global(name, effect)
    local original = _G[name]
    _G[name] = function(...) observe(effect); return original(...) end
  end
  local function wrap_function(owner, name, effect)
    local original = owner[name]
    owner[name] = function(...) observe(type(effect) == "function" and effect(...) or effect); return original(...) end
  end
  local S
  -- the active file the engine writes at alloc (no file prints a line)
  h.write_performance_active({ tier = "standard", buffer_seconds = 16, max_grains = 128, history_seconds = 16 })
  local options = { data_subdir = first.data_dir:match("([^/]+)/$") }
  function options.before_load(context)
    context.grid.plug(1, 16, 16)
    context.arc.plug(1)
    context.midi.plug(1, "keys")
  end
  function options.before_init(context)
    S = local_value("S")
    for _, record in ipairs(S.registry.params) do wrap_function(record, "add", "params added") end
    wrap_global("redraw_on_param_changes", "param actions wrapped")
    local quiet_print = print
    print = function(...)
      observe("print " .. table.concat({ ... }, " "):gsub("%S*/", ""))  -- file names without their folders
      return quiet_print(...)
    end
    local engine_meta = getmetatable(engine)
    local real_command = engine_meta.__index
    engine_meta.__index = function(self, name)
      local command = real_command(self, name)
      return function(...) observe("engine." .. name); return command(...) end
    end
    wrap_function(context.UI.ScrollingList, "new", "voice list built")
    wrap_function(norns.enc, "accel", function(n, on) return "encoder " .. n .. " accel " .. tostring(on) end)
    wrap_function(norns.enc, "sens", function(n, sens) return "encoder " .. n .. " sens " .. sens end)
    local real_set_mode = _menu.set_mode
    setmetatable(_menu, {
      __index = function(_, name) if name == "set_mode" then return real_set_mode end end,
      __newindex = function(self, name, value)
        if name == "set_mode" then real_set_mode = value; observe("menu watched") else rawset(self, name, value) end
      end,
    })
    rawset(_menu, "set_mode", nil)
    local real_metro_init = metro.init
    metro.init = function(...)
      observe("metro created")
      local timer = real_metro_init(...)
      local real_start = timer.start
      function timer.start(self, ...)
        observe(self.event == drift_update and "drift metro started" or "metro started")
        return real_start(self, ...)
      end
      return timer
    end
    local real_poll_set = poll.set
    poll.set = function(name, ...)
      observe("poll set " .. name)
      local entry = real_poll_set(name, ...)
      if entry then wrap_function(entry, "start", "poll started " .. name) end
      return entry
    end
    wrap_function(arc, "connect", "arc connected")
    wrap_function(grid, "connect", "grid connected")
    wrap_function(midi, "connect", "midi connected")
    wrap_global("grid_redraw", "grid redrawn")
    wrap_global("request_redraw", "redraw requested")
    wrap_function(S.lib.data_files, "read", function(path) return "file read " .. path:match("[^/]*$") end)
    wrap_function(clock, "run", "clock started")
    -- "|" marks the start of each registered step
    assert_equal(type(S.register_start), "function", "S.register_start")
    for _, record in ipairs(S.registry.start) do
      local step = record.fn
      record.fn = function(...) table.insert(log, "|"); return step(...) end
    end
  end
  local ok, problem = pcall(load_strata, options)
  assert_true(ok, tostring(problem))

  local START_STEPS = start_steps()
  local expected = { "params added", "param actions wrapped" }
  for _, step in ipairs(START_STEPS) do
    table.insert(expected, "|")
    for _, effect in ipairs(step[2]) do table.insert(expected, effect) end
  end
  assert_equal(table.concat(log, "\n"), table.concat(expected, "\n"), "one registered step per group of effects, in order")
  -- the clocks init started: the start-up clock, then the frame clock
  assert_true(STARTUP.clock ~= nil and local_value("UI_PAGES").frame_clock ~= nil, "both clocks run")
  assert_true(STARTUP.clock < local_value("UI_PAGES").frame_clock, "the start-up clock starts first")
  assert_equal(S.mutation_metro.event, gentle_mutate, "the mutation metro runs gentle_mutate")
  assert_equal(S.mutation_metro.running, false, "and waits for its param")
  assert_equal(S.drift_metro.running, true, "the drift metro runs")
  assert_true(S.scenes_loaded and S.buffers_loaded, "both loads set their flags")
  -- S.constants.START_ORDER names each step's order, and no two steps share one
  local orders = 0
  for _ in pairs(S.constants.START_ORDER) do orders = orders + 1 end
  assert_equal(orders, #START_STEPS, "START_ORDER has one order per step")
  assert_equal(#S.registry.start, #START_STEPS, "one registered step per order")
  assert_true(not pcall(S.register_start, S.constants.START_ORDER.frame_clock, function() end),
    "a second step at a taken order is refused")
  assert_true(not pcall(S.register_start, nil, function() end), "an order is a number")
  assert_true(not pcall(S.register_start, 1000, nil), "a step is a function")
end)

-- The first place source compares a param type (x.t) with a string literal,
-- either way round and with either quote, or nil
local function param_type_string_comparison(source)
  local patterns = {
    "[%w_%]%)]%.t%s*[=~]=%s*[\"']",            -- p.t == "option"
    "[\"']%s*[=~]=%s*[%w_%.:%(%)%[%]]-%.t%f[^%w_]", -- "option" == p.t
  }
  for _, pattern in ipairs(patterns) do
    local start, finish = source:find(pattern)
    if start then return source:sub(start, finish) end
  end
  return nil
end

-- The engine's SuperCollider files: Engine_Strata.sc and lib/engine/*.sc,
-- as { path = "lib/...", text = source }
local function engine_files()
  local text, files = "\n" .. h.engine_sources(), {}
  local markers = {}
  for start, path, body_start in text:gmatch("\n()// file: (%S+)\n()") do markers[#markers + 1] = { start, path, body_start } end
  for index, marker in ipairs(markers) do
    local finish = markers[index + 1] and (markers[index + 1][1] - 1) or #text
    files[#files + 1] = { path = marker[2], text = text:sub(marker[3], finish) }
  end
  return files
end

-- The top-level blocks of SuperCollider source (a class or a class
-- extension), each with the methods defined directly inside it:
-- { head = "Engine_Strata : CroneEngine", methods = { { name = "*new", body = "{...}" }, ... } }.
-- Comments are stripped first; strings, symbols and $x characters are skipped.
local function sc_blocks(source)
  source = stubs.strip_sc_comments(source)
  local blocks, depth, cursor, block, start_of_head = {}, 0, 1, nil, 1
  local method_start, method_name
  while cursor <= #source do
    local char = source:sub(cursor, cursor)
    if char == '"' or char == "'" then
      cursor = cursor + 1
      while cursor <= #source and source:sub(cursor, cursor) ~= char do
        cursor = cursor + (source:sub(cursor, cursor) == "\\" and 2 or 1)
      end
    elseif char == "$" then
      cursor = cursor + (source:sub(cursor + 1, cursor + 1) == "\\" and 2 or 1)
    elseif char == "{" then
      if depth == 0 then
        block = { head = source:sub(start_of_head, cursor - 1):match("([^;{}]-)%s*$"):match("^%s*(.-)$"), methods = {} }
        table.insert(blocks, block)
      elseif depth == 1 then
        method_name = source:sub(1, cursor - 1):match("(%*?[%a_][%w_]*)%s*$")
        method_start = cursor
      end
      depth = depth + 1
    elseif char == "}" then
      depth = depth - 1
      if depth == 1 and method_start then
        table.insert(block.methods, { name = method_name, body = source:sub(method_start, cursor) })
        method_start = nil
      elseif depth == 0 then
        start_of_head = cursor + 1
      end
    end
    cursor = cursor + 1
  end
  return blocks
end

-- #1861: a rule that refuses a call refuses each spelling sclang takes for
-- it, not one alone. SC code (comments stripped) with its double-quoted
-- strings' text and its $x characters blanked, its length and line breaks
-- kept; a 'symbol' and a \symbol stay as they are
local function sc_strings_blanked(code)
  local out, index = {}, 1
  while index <= #code do
    local char = code:sub(index, index)
    if char == '"' or char == "'" then
      local finish = index + 1
      while finish <= #code and code:sub(finish, finish) ~= char do
        finish = finish + (code:sub(finish, finish) == "\\" and 2 or 1)
      end
      local inner = code:sub(index + 1, finish - 1)
      out[#out + 1] = char .. (char == '"' and inner:gsub("[^\n]", " ") or inner) .. code:sub(finish, finish)
      index = finish + 1
    elseif char == "$" then
      local width = code:sub(index + 1, index + 1) == "\\" and 2 or 1
      out[#out + 1] = "$" .. code:sub(index + 1, index + width):gsub("[^\n]", " ")
      index = index + 1 + width
    else
      out[#out + 1] = char
      index = index + 1
    end
  end
  return table.concat(out)
end

-- The calls of the method `name` in SC code (comments stripped), in each
-- spelling sclang takes: receiver.name with any space or line break after
-- the dot (and before its arguments), the functional form name(receiver,
-- ...), and perform's selector (perform, performList, performMsg,
-- tryPerform; \name or 'name'). A longer name, a symbol alone and a
-- string's text are not calls. { { offset, after, receiver, form } }:
-- after is the index past the name (the functional form's parenthesis),
-- receiver the word before the dot (or nil), form "dot", "functional" or
-- "perform"
local function sc_selector_calls(code, name)
  local blanked, calls, seen = sc_strings_blanked(code), {}, {}
  local function add(offset, after, receiver, form)
    if not seen[offset] then
      seen[offset] = true
      calls[#calls + 1] = { offset = offset, after = after, receiver = receiver, form = form }
    end
  end
  local function char_before(offset)
    local index = offset - 1
    while index >= 1 and blanked:sub(index, index):match("%s") do index = index - 1 end
    return blanked:sub(index, index), index
  end
  for offset, after in blanked:gmatch("()%.%s*" .. name .. "%f[^%w_]()") do
    local _, last = char_before(offset)
    local first = last
    while first >= 1 and blanked:sub(first, first):match("[%w_]") do first = first - 1 end
    add(offset, after, last > first and blanked:sub(first + 1, last) or nil, "dot")
  end
  for offset, after in blanked:gmatch("()%f[%w_]" .. name .. "%s*%(()") do
    local before = char_before(offset)
    if before ~= "." and before ~= "\\" and before ~= "'" then add(offset, after - 1, nil, "functional") end
  end
  for offset, after in blanked:gmatch("()%f[%a]%a*[pP]erform%a*%s*%(%s*[\\']" .. name .. "%f[^%w_]()") do add(offset, after, nil, "perform") end
  table.sort(calls, function(a, b) return a.offset < b.offset end)
  return calls
end

-- The line of an offset in a text
local function line_at(text, offset) return select(2, text:sub(1, offset - 1):gsub("\n", "")) + 1 end

-- #1862: a rule about what a named engine method does reads the methods
-- it calls too, one level down only, so the call cannot move into a
-- helper; a helper of a helper is not read (docs/checks.md, The Lua tests).
-- The engine's methods (the class's and its extensions'), { name = body },
-- comments stripped
local function engine_method_bodies(files)
  local methods = {}
  for _, file in ipairs(files) do
    for _, block in ipairs(sc_blocks(file.text)) do
      if block.head:find("Engine_Strata", 1, true) then
        for _, method in ipairs(block.methods) do methods[(method.name:gsub("^%*", ""))] = method.body end
      end
    end
  end
  return methods
end

-- The engine methods a body calls now: this.<m> (any space after the dot),
-- m(this, ...), this.areaCall(\m ...) and perform's \m, the calls of a
-- function it puts on a clock included (a fork, a Routine, a sched, a
-- defer: the body's own work, run on from it; writeSlot's save is its
-- fork). A function kept for an event the body does not schedule is left
-- out, what it calls not the body's doing: a responder's (OSCFunc,
-- OSCdef), a node's or object's end or change (onFree, addDependant) and a
-- shell's exit (unixCmd's action). { name } in the body's order
local SC_DEFERRED_FORMS = { "OSCFunc", "OSCdef", "onFree", "addDependant", "unixCmd" }
-- A body with its strings and its deferred forms' functions blanked, its
-- length and line breaks kept; and the engine-method calls read in it, by
-- pattern with the name captured (an offset first)
local function sc_deferred_blanked(body)
  local code = sc_strings_blanked(body)
  local function blank(text) return (text:gsub("[^\n]", " ")) end
  for _, name in ipairs(SC_DEFERRED_FORMS) do
    code = code:gsub("(%f[%w_]" .. name .. "%s*)(%b())", function(head, arguments) return head .. blank(arguments) end)
    code = code:gsub("(%b{})(%s*%.%s*" .. name .. "%f[^%w_])", function(block, tail) return blank(block) .. tail end)
  end
  return code
end
local SC_METHOD_CALL_PATTERNS = { "()%f[%w_]this%s*%.%s*([%a_][%w_]*)", "()areaCall%s*%(%s*[\\']([%a_][%w_]*)",
  "()[pP]erform%a*%s*%(%s*[\\']([%a_][%w_]*)", "()%f[%w_]([%a_][%w_]*)%s*%(%s*this%f[^%w_]" }
local function engine_methods_called(body, methods)
  local code = sc_deferred_blanked(body)
  local called, seen = {}, {}
  local found = {}
  for _, pattern in ipairs(SC_METHOD_CALL_PATTERNS) do
    for offset, name in code:gmatch(pattern) do found[#found + 1] = { offset = offset, name = name } end
  end
  table.sort(found, function(a, b) return a.offset < b.offset end)
  for _, call in ipairs(found) do
    if methods[call.name] and not seen[call.name] then seen[call.name] = true; called[#called + 1] = call.name end
  end
  return called
end

-- The bodies a rule on the named methods reads: each named body, then each
-- engine method one of them calls (engine_methods_called), once each:
-- { { name, body, via } }, via "named" or "caller -> callee". strip, if
-- given, takes text out of a named body before its calls are read
local function bodies_with_callees(methods, names, strip)
  local entries, seen = {}, {}
  for _, name in ipairs(names) do
    if methods[name] and not seen[name] then
      seen[name] = true
      local body = strip and strip(methods[name]) or methods[name]
      entries[#entries + 1] = { name = name, body = body, via = name }
    end
  end
  for index = 1, #entries do
    local caller = entries[index]
    for _, callee in ipairs(engine_methods_called(caller.body, methods)) do
      if not seen[callee] then
        seen[callee] = true
        entries[#entries + 1] = { name = callee, body = methods[callee], via = caller.name .. " -> " .. callee }
      end
    end
  end
  return entries
end

test("Engine_Strata.sc defines only *new, alloc and free", function()
  local files = engine_files()
  assert_equal(files[1].path, "lib/Engine_Strata.sc")
  local blocks = sc_blocks(files[1].text)
  assert_equal(#blocks, 1, "one class")
  assert_equal(blocks[1].head, "Engine_Strata : CroneEngine", "the class")
  local names = {}
  for _, method in ipairs(blocks[1].methods) do names[#names + 1] = method.name end
  assert_equal(table.concat(names, " "), "*new alloc free", "its methods")
  -- the parser sees a method in a class extension too
  local probe = sc_blocks('+ Engine_Strata {\n    a { ^"}" }\n    b { arg x; ^{ x } }\n}\n')
  assert_equal(probe[1].head, "+ Engine_Strata", "an extension's head")
  assert_equal(#probe[1].methods, 2, "both methods, nested braces and strings skipped")
end)

-- The variables Engine_Strata.sc declares at class level (before *new):
-- every var and classvar statement's names, comments stripped
local function engine_class_variables(text)
  local head = stubs.strip_sc_comments(text)
  head = head:sub(1, (head:find("%*new") or (#head + 1)) - 1)
  local names = {}
  for _, keyword in ipairs({ "classvar", "var" }) do
    for statement in head:gmatch("%f[%w_]" .. keyword .. "%s+([^;]+);") do
      statement = statement:gsub("=[^,]*", "")
      for name in statement:gmatch("[<>]*%s*([%a_][%w_]*)") do names[#names + 1] = name end
    end
  end
  return names
end

-- A variable nothing reads is a leftover (pitchShiftWindow outlived the
-- PitchShift stage 3.2 removed, #151): every class-level variable is named
-- again somewhere in the engine's code, but a retired one: still declared
-- since lib/Engine_Strata.sc changes only for a class variable holding
-- state that must outlive an engine instance, which areaState cannot hold,
-- and in the generic alloc and free themselves (its header; structure.md,
-- Registering an engine area), and used nowhere else (3.8's
-- package 0c: voiceTypeDefs and a type per voice replace voiceSynthDefs;
-- 1c: the window bank, areaState[\grains][\windowBank], replaces envBuffers)
local RETIRED_ENGINE_VARIABLES = { voiceSynthDefs = true, envBuffers = true }
test("every variable Engine_Strata.sc declares is used in the engine's code", function()
  local files = engine_files()
  local code = {}
  for _, file in ipairs(files) do code[#code + 1] = stubs.strip_sc_comments(file.text) end
  code = table.concat(code, "\n")
  local function uses(name)
    local count = 0
    for _ in code:gmatch("%f[%w_]" .. name .. "%f[^%w_]") do count = count + 1 end
    return count
  end
  local names = engine_class_variables(files[1].text)
  assert_true(#names > 50, "the class variables are found (" .. #names .. ")")
  local unused, retired_used = {}, {}
  for _, name in ipairs(names) do
    if RETIRED_ENGINE_VARIABLES[name] then
      if uses(name) > 1 then retired_used[#retired_used + 1] = name end
    elseif uses(name) < 2 then unused[#unused + 1] = name end
  end
  assert_true(#unused == 0, "declared but never used: " .. table.concat(unused, ", "))
  assert_true(#retired_used == 0, "a retired variable is used again: " .. table.concat(retired_used, ", "))
  -- the scan sees a variable declared and never used
  local probe = engine_class_variables("Engine_Strata : CroneEngine {\n    classvar <>a;\n    var <b = 1, c;  // x\n    *new { var d; }\n}")
  assert_equal(table.concat(probe, " "), "a b c", "classvar and var names, not a method's locals")
end)

-- The engine areas and their orders (the 3.2 design, §0)
local ENGINE_AREAS = { commands = 5, performance = 10, voices = 20, typeWave = 21, typeAdditive = 22, typeNoise = 23,
  typeSaw = 24, typeFormant = 25, grains = 30, buffers = 40, files = 50, effects = 60, rings = 70,
  scale = 80, variation = 90, loop = 100, freeze = 110, mix = 120, record = 130, outRings = 135, waveform = 140, positions = 150,
  modulation = 160, notes = 170, onsets = 180, envelopes = 190, persistent = 200 }

-- #1386: an area's start makes its persistent nodes only inside
-- startPersistent (one bundle with their groups, which the persistent
-- area's start checks), never with a bare Synth, Group or ParGroup call
-- (Class(...) or Class.selector, #1859). The
-- starts files { { path, text } } register, and where one makes a node
-- outside that block: { "start" }
local NODE_CLASSES = { "Synth", "Group", "ParGroup" }
local function start_bare_nodes(files)
  local starts, found = {}, {}
  for _, file in ipairs(files) do
    for method in stubs.strip_sc_comments(file.text):gmatch("start:%s*{%s*this%.areaCall%(\\(%w+)%)%s*}") do
      starts[#starts + 1] = method
    end
  end
  local methods = engine_method_bodies(files)
  for _, method in ipairs(starts) do assert_true(methods[method] ~= nil, method .. " is defined") end
  -- #1862: each method a start calls outside the block is read too
  local function outside_block(body) return (body:gsub("this%.areaCall%(\\startPersistent,%s*%b{}", "")) end
  for _, entry in ipairs(bodies_with_callees(methods, starts, outside_block)) do
    local bare = sc_strings_blanked(entry.body)
    -- #1859: each class-call spelling, Class(...) or Class.selector, of Synth, Group and ParGroup
    local makes = false
    for _, class in ipairs(NODE_CLASSES) do makes = makes or bare:find("%f[%w_]" .. class .. "%s*[%(%.]") ~= nil end
    if makes then found[#found + 1] = entry.via end
  end
  return starts, found
end

test("every engine file is named Strata*.sc and defines each strataArea method once", function()
  local files, areas, orders = engine_files(), {}, {}
  assert_true(#files > 1, "lib/engine holds the engine's areas")
  for index = 2, #files do
    local path = files[index].path
    assert_true(path:match("^lib/engine/Strata%u[%w]*%.sc$"), path .. " is named lib/engine/Strata<Name>.sc")
    for _, block in ipairs(sc_blocks(files[index].text)) do
      local class = block.head:match("^%+%s*([%w_]+)$") or block.head:match("^([%w_]+)")
      assert_true(class == "Engine_Strata" or block.head:match("^Strata"),
        path .. ": an extension of Engine_Strata or a Strata* class, not " .. block.head)
      for _, method in ipairs(block.methods) do
        local area = method.name:match("^strataArea(%u[%w_]*)$")
        if area then
          area = area:sub(1, 1):lower() .. area:sub(2)
          assert_true(areas[area] == nil, "strataArea" .. method.name:sub(11) .. " is defined in " .. tostring(areas[area]) .. " and " .. path)
          areas[area] = path
          local order = tonumber(method.body:match("order:%s*(%d+)"))
          assert_true(order ~= nil, method.name .. " has an order")
          assert_true(orders[order] == nil, method.name .. " shares order " .. tostring(order) .. " with " .. tostring(orders[order]))
          orders[order] = method.name
          assert_true(ENGINE_AREAS[area] ~= nil, method.name .. " is in ENGINE_AREAS (the table pins every area's order, #492)")
          if ENGINE_AREAS[area] then assert_equal(order, ENGINE_AREAS[area], method.name .. "'s order") end
        end
      end
    end
  end
  for area in pairs(ENGINE_AREAS) do assert_true(areas[area], "the " .. area .. " area is registered") end
  local starts, bare = start_bare_nodes(files)
  assert_true(#starts >= 8, "the areas' starts are found (" .. #starts .. ")")
  assert_equal(table.concat(bare, "; "), "", "each start makes its nodes inside this.areaCall(\\startPersistent, { ... }) (#1386)")
  -- #1862: the methods a start calls are read too, one level down
  local planted = select(2, start_bare_nodes({ { path = "probe.sc", text = "+ Engine_Strata {\n"
    .. "    strataAreaProbe { ^(order: 1, start: { this.areaCall(\\startProbe) }) }\n"
    .. "    startProbe { this.probeNodes; this.areaCall(\\startPersistent, { this.keptNodes });\n"
    .. "        OSCFunc({ this.laterNodes }, '/probe') }\n"
    .. "    probeNodes { ^Synth(\\probe) }\n    keptNodes { ^Synth(\\kept) }\n    laterNodes { ^Synth(\\later) }\n}\n" } }))
  assert_equal(table.concat(planted, "; "), "startProbe -> probeNodes",
    "a helper the start calls is read; startPersistent's block and a function kept for later are not")
  -- #1859: every class-call spelling of a node's creation outside the block
  local spellings, missed = { "Group(context.xg, \\addToTail)", "ParGroup(context.xg)", "ParGroup.tail(context.xg)",
    "Group . tail(context.xg)", "Synth (\\x)", "Synth.new(\\x)", "Synth\n            .after(node, \\x)" }, {}
  for _, spelling in ipairs(spellings) do
    local found = select(2, start_bare_nodes({ { path = "probe.sc", text = "+ Engine_Strata {\n"
      .. "    strataAreaProbe { ^(order: 1, start: { this.areaCall(\\startProbe) }) }\n"
      .. "    startProbe { state[\\node] = " .. spelling .. "; this.areaCall(\\startPersistent, { Group(context.xg) }) }\n}\n" } }))
    if #found ~= 1 then missed[#missed + 1] = spelling end
  end
  assert_equal(table.concat(missed, " | "), "", "each spelling outside startPersistent's block is refused")
  local inside = select(2, start_bare_nodes({ { path = "probe.sc", text = "+ Engine_Strata {\n"
    .. "    strataAreaProbe { ^(order: 1, start: { this.areaCall(\\startProbe) }) }\n"
    .. "    startProbe { this.areaCall(\\startPersistent, { ParGroup(context.xg); Group(context.xg) }); x = \\Group; y = \"Group(\" }\n}\n" } }))
  assert_equal(#inside, 0, "inside the block, a symbol and a string are not refused")
  -- Engine_Strata.sc registers no area of its own
  for _, block in ipairs(sc_blocks(files[1].text)) do
    for _, method in ipairs(block.methods) do assert_true(not method.name:match("^strataArea"), "no area in Engine_Strata.sc") end
  end
end)

-- norns compiles every .sc under ~/dust (#332): a class file anywhere else
-- in the repository would load on the device. Only the engine's files may
-- be .sc; the runner's test classes are .sc.in.
local function stray_sc_files(paths)
  local stray = {}
  for _, path in ipairs(paths) do
    if path:match("%.sc$") and path ~= "lib/Engine_Strata.sc" and not path:match("^lib/engine/Strata%u[%w]*%.sc$") then
      stray[#stray + 1] = path
    end
  end
  return stray
end

test("no .sc file is tracked outside the engine's files (#332)", function()
  local planted = stray_sc_files({ "lib/Engine_Strata.sc", "lib/engine/StrataMix.sc", "test/StrataTestNoBoot.sc",
    "docs/StrayClass.sc", "lib/engine/helper.sc", "test/StrataTestNoBoot.sc.in" })
  assert_equal(table.concat(planted, " "), "test/StrataTestNoBoot.sc docs/StrayClass.sc lib/engine/helper.sc", "the scan names the strays")
  local paths = {}
  local listing = assert(io.popen("cd '" .. repo_root .. "' && git ls-files"))
  for path in listing:lines() do paths[#paths + 1] = path end
  listing:close()
  assert_true(#paths > 100, "git ls-files listed the repository")
  local stray = stray_sc_files(paths)
  assert_equal(#stray, 0, "norns would compile: " .. table.concat(stray, ", "))
  local file = assert(io.open(repo_root .. "/.gitignore", "r")); local ignore = file:read("*a"); file:close()
  assert_true(ignore:find("test/**/*.sc", 1, true) ~= nil, ".gitignore keeps a generated copy of a test class out of a commit")
end)

-- norns' SELECT menu lists every .lua file under dust/code/ at any depth but
-- those in a folder of these names (~/src/norns/lua/core/menu/select.lua:
-- grep -Ev "/(lib|data|crow|test|docs)/" on find's paths) (#813).
local NORNS_MENU_SKIPS = { "lib", "data", "crow", "test", "docs" }

-- The tracked paths norns would list, each as find prints it (strata/<path>).
local function norns_menu_entries(paths)
  local listed = {}
  for _, path in ipairs(paths) do
    local shown = "strata/" .. path
    local skipped = false
    for _, name in ipairs(NORNS_MENU_SKIPS) do
      if shown:find("/" .. name .. "/", 1, true) then skipped = true end
    end
    if path:match("%.lua$") and not skipped then listed[#listed + 1] = shown end
  end
  return listed
end

test("norns lists strata alone: no other tracked .lua file is outside the folders its menu skips (#813)", function()
  local planted = norns_menu_entries({ "strata.lua", "lib/voices.lua", "iii/strata_grid.lua", "test/unit/x_test.lua",
    "extras/lib/e16/strata.lua", "tools/touchosc/layout.lua", "docs/x.md", "extras/data/x.lua", "crow/x.lua",
    "library/x.lua" })  -- a folder whose name only begins with a skipped one is listed (#857)
  assert_equal(table.concat(planted, " "),
    "strata/strata.lua strata/iii/strata_grid.lua strata/tools/touchosc/layout.lua strata/library/x.lua",
    "the scan names what norns would list")
  local paths = {}
  local listing = assert(io.popen("cd '" .. repo_root .. "' && git ls-files"))
  for path in listing:lines() do paths[#paths + 1] = path end
  listing:close()
  assert_true(#paths > 100, "git ls-files listed the repository")
  local listed = norns_menu_entries(paths)
  assert_equal(table.concat(listed, ", "), "strata/strata.lua", "norns' script list would show: " .. table.concat(listed, ", "))
end)

-- A LocalBuf built into a SynthDef corrupts sclang 3.13's garbage collector
-- (norns runs 3.13), which crashes sclang a little later (an assertion in
-- its collector). Engine SynthDefs take server buffers as controls instead.
local function uses_local_buf(text)
  return stubs.strip_sc_comments(text):match("%f[%w_]LocalBuf%f[^%w_]") ~= nil
end

test("no engine SynthDef uses LocalBuf (it crashes sclang 3.13)", function()
  assert_true(uses_local_buf("var chain = FFT(LocalBuf(2048), in);"), "caught: LocalBuf(2048)")
  assert_true(uses_local_buf("var b = LocalBuf.new(8);"), "caught: LocalBuf.new")
  assert_true(not uses_local_buf("// never a LocalBuf here\nvar x = 1; /* LocalBuf */"), "comments are skipped")
  assert_true(not uses_local_buf("var myLocalBufs = 1; var LocalBuffer = 2;"), "other names are not LocalBuf")
  for _, file in ipairs(engine_files()) do
    assert_true(not uses_local_buf(file.text), file.path .. " uses no LocalBuf")
  end
end)

-- Server.sync (NetAddr.sync in SuperCollider 3.13.0 and 3.14.1), Buffer's
-- getn, Bus's get and Node's get (#1858) wait for their reply with no bound: one reply the
-- kernel drops at sclang's full socket stops the routine or the callback
-- for good (#1352). The engine waits only through serverReply (StrataUtil,
-- docs/notes/engine/structure.md): the unbounded calls an SC text holds
local function unbounded_reply_waits(text)
  local found, code = {}, stubs.strip_sc_comments(text)
  local blanked = sc_strings_blanked(code)
  for _, name in ipairs({ "sync", "getn", "get", "loadToFloatArray", "getToFloatArray", "query" }) do
    for _, call in ipairs(sc_selector_calls(code, name)) do
      -- a get with any arguments, a symbol first too: Node's get(\\name,
      -- action) waits on /n_set as Bus's get(action) does (#1858); a bare
      -- get is a getter
      local counted = name ~= "get" or call.form == "perform" or blanked:find("^%s*[%({]", call.after) ~= nil
      if counted then found[#found + 1] = name .. " at line " .. line_at(code, call.offset) end
    end
  end
  return found
end

test("the engine never waits for a server reply without a bound: no sync, getn or get callback (#1352)", function()
  assert_equal(#unbounded_reply_waits("context.server.sync;\nserver.sync(nil, bundles);"), 2, "caught: Server and NetAddr syncs")
  assert_equal(#unbounded_reply_waits("buffer.getn(0, 64, { arg values; });\nbus.get({ arg value; });\nbus.get { };"), 3,
    "caught: Buffer's getn and Bus's get")
  local spellings = { "buffer.get(index, { arg value; });", "bus.get(action);", "bus.get();",
    "buffer.loadToFloatArray(action: { });", "buffer.getToFloatArray(0, -1, action: { });", "buffer.query({ });",
    "buffer.query;", "buffer.getn(0, count, action);",
    -- #1861: sclang's other spellings of the same calls: the functional
    -- form, a space or a line break after the dot or before the arguments,
    -- and perform's symbol
    "sync(server);", "server.\n        sync;", "server. sync;", "server.sync (nil, bundles);", "server.perform(\\sync);",
    "server.perform('sync');", "server.tryPerform(\\sync);", "getn(buffer, 0, 64, action);", "buffer . getn(0, 1, action);",
    "query(buffer);", "buffer.performList(\\loadToFloatArray, [0, -1]);", "bus.get ({ arg value; });", "get(bus, action);",
    -- #1858: Node's get takes a control's name first and waits on /n_set as Bus's get does
    "synth.get(\\amp, { arg value; level = value; });", "synths[key].get(\\gate, action);", "x.get(\\key);",
    "node.perform(\\get, \\amp, action);" }
  local missed = {}
  for _, spelling in ipairs(spellings) do
    if #unbounded_reply_waits(spelling) ~= 1 then missed[#missed + 1] = spelling end
  end
  assert_equal(#missed, 0, "caught, each once: " .. table.concat(missed, " | "))
  assert_equal(#unbounded_reply_waits("this.syncScan(0, 1); this.syncFastLfo(0, 0); // server.sync\nx.get;"), 0,
    "other names, comments and a get with no arguments (a getter) are not waits")
  assert_equal(#unbounded_reply_waits("this.strataSync(1); x = \\sync; \"server.sync; sync(s)\".postln; this.awaitSync(\\query);"), 0,
    "a longer name, a symbol alone and a string's text are not waits")
  for _, file in ipairs(engine_files()) do
    local found = unbounded_reply_waits(file.text)
    assert_equal(#found, 0, file.path .. " waits without a bound: " .. table.concat(found, ", "))
  end
end)

-- The lifecycle notes' list of bounded waits (Bounded waits for a server
-- reply), which their "Must not break" rule points to, names every engine
-- method that waits on the server through strataSync, serverReply,
-- bufferValues, busValue or a drain (drainReplies), or on a Condition it
-- builds itself (engineTree, ringHeadFrame), in a row of
-- its table, so a new wait cannot go unlisted (#1397: alloc's and free's
-- drains, the start's check and the three with Conditions of their own
-- were missing), and the second free's wait (awaitFirstFree, a poll of
-- its own); the rule admits the recording's repeated sync and names no
-- one wait of another kind. Since #1420 the starts' judgments wait through
-- serverReply (engineTree's query: runTreeQuery, askTreeNodes) where
-- serverAnswers and writerNodeIDs had Conditions and bounds of their own.
-- The waiting methods files { { path, text } } define: { name = path }
local LIFECYCLE_WAITS = { strataSync = true, serverReply = true, bufferValues = true, busValue = true, drainReplies = true }
-- (#1861: each spelling of a wait's call, in the methods sc_blocks bounds)
local function waiting_methods(files)
  local seen = {}
  for _, file in ipairs(files) do
    for _, block in ipairs(sc_blocks(file.text)) do
      for _, method in ipairs(block.methods) do
        local name, body = method.name:gsub("^%*", ""), sc_strings_blanked(method.body)
        local calls = body:find("%f[%w_]Condition%s*%(") or body:find("%f[%w_]Condition%s*%.%s*new%f[^%w_]")
        for callee in pairs(LIFECYCLE_WAITS) do
          calls = calls or #sc_selector_calls(method.body, callee) > 0
            or body:find("areaCall%s*%(%s*[\\']" .. callee .. "%f[^%w_]")
        end
        if calls and not LIFECYCLE_WAITS[name] and not seen[name] then seen[name] = file.path end
      end
    end
  end
  return seen
end

test("the lifecycle notes list every engine method that waits on the server, with the second free's wait (#1352, #1397)", function()
  local file = assert(io.open(repo_root .. "/docs/notes/engine/lifecycle.md", "r"))
  local notes = file:read("*a")
  file:close()
  local section = notes:match("\n## Bounded waits for a server reply.-\n(.*)$")
  assert_true(section ~= nil, "docs/notes/engine/lifecycle.md has its Bounded waits section")
  local rows = {}
  for row in (section .. "\n"):gmatch("\n(|[^\n]*)") do rows[#rows + 1] = row end
  local table_text = table.concat(rows, "\n")
  -- #1861: a wait in each spelling sclang takes, in a method the parser
  -- bounds whatever its indent
  local probe, names = waiting_methods({ { path = "probe.sc", text = "+ Engine_Strata {\n    listed { ^1 }\n"
    .. "    spaced { ^this.serverReply (1) }\n    functional { ^serverReply(this, 1) }\n\ttabbed { ^this.bufferValues(1) }\n"
    .. "  twoSpaces { ^this.strataSync(1) }\n    quoted { ^this.areaCall('drainReplies') }\n"
    .. "    made { var c = Condition.new; ^c }\n    none { ^[\\serverReply, \"this.busValue(1)\"] }\n}\n" } }), {}
  for name in pairs(probe) do names[#names + 1] = name end
  table.sort(names)
  assert_equal(table.concat(names, " "), "functional made quoted spaced tabbed twoSpaces",
    "each spelling of a wait is found in its own method; a symbol and a string are not waits")
  local missing, seen = {}, waiting_methods(engine_files())
  for name, path in pairs(seen) do
    if not table_text:find("`" .. name .. "`", 1, true) then missing[#missing + 1] = path .. ": " .. name end
  end
  table.sort(missing)
  assert_true(seen.drainAfter and seen.confirmPersistentNodes and seen.prepareTake and seen.engineTree
    and seen.runTreeQuery and seen.askTreeNodes and seen.ringHeadFrame,
    "the scan finds the waits (drainAfter, confirmPersistentNodes, prepareTake, engineTree, runTreeQuery, askTreeNodes, ringHeadFrame)")
  assert_true(not seen.serverAnswers and not seen.writerNodeIDs,
    "no start judgment waits on a sync or a tree of its own, outside serverReply (#1420)")
  assert_equal(#missing, 0, "waiting methods the Bounded waits list does not name: " .. table.concat(missing, ", "))
  assert_true(section:find("`awaitFirstFree`", 1, true) ~= nil, "the list names the second free's wait (awaitFirstFree)")
  local rule = notes:match("%- %*%*No wait for a server reply without a bound%*%*[^\n]*")
  assert_true(rule ~= nil and not rule:find("never waits", 1, true) and rule:find("syncs again", 1, true) ~= nil,
    "the rule admits the recording's repeated sync (no \"never waits\")")
  assert_true(not rule:find("the one wait of another kind", 1, true),
    "the rule names no one wait of another kind (ringHeadFrame waits on its own Condition)")
end)

-- Reusing a FloatArray across SoundFile readData calls makes sclang 3.13
-- (norns) abort in its garbage collector (#131): every readData in the
-- engine reads into an array freshReadArray made for it, in the same
-- statement or the line before. Each spelling of the call (#2039,
-- sc_selector_calls): receiver.readData(array) with any space or line
-- break, readData(receiver, array) and perform's (\readData, array); an
-- array that is not one name (a list of arguments, an expression) is
-- reported, since its freshness cannot be read
local function stale_reads(text)
  local stale, code = {}, stubs.strip_sc_comments(text)
  local blanked = sc_strings_blanked(code)
  local lines = {}
  for line in (code .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
  for _, call in ipairs(sc_selector_calls(code, "readData")) do
    local target, finish
    if call.form == "dot" then
      target, finish = blanked:match("^%s*%(%s*([%w_]+)%s*%)()", call.after)
    elseif call.form == "functional" then
      target, finish = blanked:match("^%(%s*[^,()]-,%s*([%w_]+)%s*%)()", call.after)
    else
      target, finish = blanked:match("^'?%s*,%s*([%w_]+)%s*%)()", call.after)
    end
    local first = line_at(code, call.offset)
    local span = table.concat(lines, "\n", math.max(1, first - 1), finish and line_at(code, finish - 1) or first)
    if not target then
      table.insert(stale, "readData's array is not one name, so its freshness cannot be read (write "
        .. "file.readData(array) after array = this.freshReadArray(n)): " .. lines[first])
    elseif not span:match("%f[%w_]" .. target .. "%s*=%s*this%.freshReadArray%(") then
      table.insert(stale, target .. ": " .. lines[first])
    end
  end
  return stale
end

test("every engine readData reads into a fresh array (#131)", function()
  assert_equal(#stale_reads("chunk = this.freshReadArray(8);\nfile.readData(chunk);"), 0, "allowed: fresh on the line before")
  assert_equal(#stale_reads("while { a = this.freshReadArray(8); f.readData(a); a.size > 0 } { }"), 0, "allowed: the same statement")
  assert_equal(#stale_reads("chunk = FloatArray.newClear(8);\nwhile { true } {\nfile.readData(chunk);\n}"), 1, "caught: reused")
  assert_equal(#stale_reads("file.readData(data); // this.freshReadArray("), 1, "caught: a comment is not an allocation")
  -- #2039: each spelling sclang takes for the call (sc_selector_calls), reused or fresh
  local reused, missed, flagged = "chunk = FloatArray.newClear(8);\nwhile { true } {\n", {}, {}
  for _, spelling in ipairs({ "file.readData (chunk);", "file. readData(chunk);", "file.\n    readData(chunk);",
      "readData(file, chunk);", "file.perform(\\readData, chunk);", "file.performList('readData', [chunk]);" }) do
    if #stale_reads(reused .. spelling .. "\n}") ~= 1 then missed[#missed + 1] = spelling end
    if #stale_reads("chunk = this.freshReadArray(8);\n" .. spelling) ~= 0 and not spelling:find("performList", 1, true) then
      flagged[#flagged + 1] = spelling
    end
  end
  assert_equal(table.concat(missed, " | "), "", "caught: a reused array in each spelling (a list of arguments is unread)")
  assert_equal(table.concat(flagged, " | "), "", "allowed: a fresh array in each spelling")
  -- round 1: the fresh array is the call's own, its whole name; a quoted
  -- selector's array is read; an array that is not one name says so
  assert_equal(#stale_reads("otherchunk = this.freshReadArray(8);\nfile.readData(chunk);"), 1,
    "caught: another array made fresh (a longer name ending in the array's)")
  assert_equal(#stale_reads("chunk = this.freshReadArray(8);\nfile.perform('readData', chunk);"), 0,
    "allowed: a fresh array read through perform's quoted selector")
  local unread = stale_reads("file.performList(\\readData, [chunk]);")[1] or ""
  assert_true(unread:find("is not one name", 1, true) ~= nil and unread:find("performList", 1, true) ~= nil,
    "an array that is not one name is named as such, with its line: " .. unread)
  local total = 0
  for _, file in ipairs(engine_files()) do
    local stale = stale_reads(file.text)
    assert_equal(#stale, 0, file.path .. ": " .. table.concat(stale, "; "))
    total = total + #sc_selector_calls(stubs.strip_sc_comments(file.text), "readData")
  end
  assert_true(total >= 3, "the engine's reads are found (" .. total .. ")")
end)

-- sclang's systemCmd cuts its line at 1022 characters without an error
-- (#2095: a cut unlink can delete a truncated path): every engine
-- systemCmd, in each spelling (sc_selector_calls), is boundedSystemCmd's
-- one call, after its test of the line against systemCmdLimit (1022).
-- The selector as a symbol, \systemCmd or 'systemCmd', counts too wherever
-- it stands (an alias perform reads later); a selector built from a string
-- at run time is not seen. { "path: method" } of each call or symbol
-- elsewhere (one a call that spells its symbol), and the guard's own count
local function unbounded_system_cmds(files)
  local found, guarded = {}, 0
  for _, file in ipairs(files) do
    for _, block in ipairs(sc_blocks(file.text)) do
      for _, method in ipairs(block.methods) do
        local calls = sc_selector_calls(method.body, "systemCmd")
        local symbols, blanked = 0, sc_strings_blanked(method.body)
        for _ in blanked:gmatch("\\systemCmd%f[^%w_]") do symbols = symbols + 1 end
        for _ in blanked:gmatch("'systemCmd'") do symbols = symbols + 1 end
        if method.name == "boundedSystemCmd" and block.head:find("Engine_Strata", 1, true) and #calls == 1
            and symbols == 0
            and method.body:sub(1, calls[1].offset):find("if%s*%(%s*line%.size%s*>%s*this%.systemCmdLimit%s*%)") then
          guarded = guarded + 1
        else
          for _ = 1, math.max(#calls, symbols) do found[#found + 1] = file.path .. ": " .. method.name end
        end
      end
    end
  end
  return found, guarded
end

test("every engine systemCmd goes through boundedSystemCmd (#2095)", function()
  local guard = "+ Engine_Strata {\n    systemCmdLimit { ^1022 }\n    boundedSystemCmd { arg line;\n"
    .. "        if (line.size > this.systemCmdLimit) { ^nil };\n        ^line.systemCmd\n    }\n"
  local function check(body) return unbounded_system_cmds({ { path = "x.sc", text = guard .. body .. "}\n" } }) end
  local found, guarded = check("    ok { ^this.boundedSystemCmd(\"unlink \" ++ part.shellQuote) == 0 }\n"
    .. "    // (\"rm \" ++ path).systemCmd in a comment\n    text { ^\"never .systemCmd, \\\\systemCmd or 'systemCmd' in a string\" }\n"
    .. "    // sel = \\systemCmd in a comment\n")
  assert_equal(table.concat(found, " | "), "", "allowed: the guard's call, a comment and a string")
  assert_equal(guarded, 1, "the guard itself is recognized")
  for _, spelling in ipairs({ "(\"unlink \" ++ part.shellQuote).systemCmd == 0", "systemCmd(\"mkfifo \" ++ fifo)",
      "line.perform(\\systemCmd)", "line. systemCmd", "line.perform('systemCmd')",
      "line.perform(sel); sel = \\systemCmd", "line.perform(sel); sel = 'systemCmd'" }) do
    found = check("    unlinkPart { arg part; var line; ^" .. spelling .. " }\n")
    assert_equal(table.concat(found, " | "), "x.sc: unlinkPart", "caught: " .. spelling)
  end
  found, guarded = unbounded_system_cmds({ { path = "x.sc", text = guard:gsub("if %(line%.size > this%.systemCmdLimit%) { %^nil };\n", "") .. "}\n" } })
  assert_equal(guarded .. " " .. table.concat(found, " | "), "0 x.sc: boundedSystemCmd", "caught: a guard without its test")
  local files = engine_files()
  found, guarded = unbounded_system_cmds(files)
  assert_equal(table.concat(found, " | "), "", "every engine systemCmd is boundedSystemCmd's")
  assert_equal(guarded, 1, "the engine has the one guard")
  local methods = engine_method_bodies(files)
  assert_true((methods.systemCmdLimit or ""):match("^{%s*%^%s*1022%s*}$") ~= nil, "systemCmdLimit is 1022, sclang 3.13's and 3.14's")
end)

-- A per-sample sclang loop (a function called per sample or frame) piles
-- up work for sclang's garbage collector until it fails (#131): the
-- engine's sample paths use C primitives only. The body of method `name`
-- in SC source (comments stripped), without its braces and its own
-- argument list, or nil
local function sc_method_body(text, name)
  local stripped = stubs.strip_sc_comments(text)
  local start = stripped:find("\n%s*" .. name .. "%s*{")
  if not start then return nil end
  local body = stripped:match("%b{}", start)
  body = body:sub(2, -2)
  return (body:gsub("^%s*arg%s[^;]*;", "", 1))
end

-- The per-sample iteration a piece of SC code holds: a function literal with
-- arguments or an iterating call
local function per_sample_loops(code)
  local found = {}
  for _, pattern in ipairs({ "{%s*arg%s", "{%s*|", "%.do%s*%(", "%.collect%s*%(", "%.fill%s*%(", "%.select%s*%(",
    "%.reject%s*%(", "%.every%s*%(", "%.any%s*%(", "%.inject%s*%(", "%.sum%s*%(", "%.do%s*{", "%.collect%s*{" }) do
    if code:find(pattern) then table.insert(found, pattern) end
  end
  return found
end

-- #211: sclang 3.13 and 3.14.1 free a function's frame as it returns, but a
-- method frame a kept closure holds keeps its caller pointing at that freed
-- frame, and once the collector's colors come round its scan revives dead
-- objects and can corrupt a free list (the collector's count error, crashes, hangs). So
-- a method whose frame outlives its call is called through areaCall (a
-- method frame, which clears its own caller): every area hook, strataAreas,
-- and every call of a method in AREA_CALL_METHODS (docs/notes/engine/structure.md).
local AREA_HOOKS = { "allocState", "addDefs", "addCommands", "start", "stop", "free", "voiceHit" }
-- methods that keep a closure and are called from a function (a SynthDef
-- function, an onFree, a fork, a scheduled function, a makeBundle
-- function, a command function): never called but through areaCall. Each
-- is defined and called through areaCall at least once. The second line's
-- two are 3.8's type switch (setVoiceType's replaceVoiceType and its
-- bundle's switchVoiceType). The fourth line's
-- six are the commands' (loadBuffer, clearBuffer, saveBuffer, recordBuffer,
-- stopRecord, setBypass); the fifth line's three are the onsets pass's
-- (analyzeBuffer's analyzeSlot, its fork's runOnsetPass and writeOnsetsFile);
-- the sixth line's two are the mix stage's replacement (the bad-values reply's
-- replaceBadVoiceMix, and restartVoiceMix from its confirm timeout, #886);
-- the seventh is recordBuffer's take, also started from a take's end (#966);
-- the eighth is the bounded sync every engine routine waits on (#1352);
-- the ninth line's two are alloc's and free's paced reads of the server's
-- replies (#1387: drainAfter from the allocState wrappers and
-- runAreaPhases' area functions, drainReplies from those and from
-- drainAfter; drainingHook, which makes the allocState wrapper strataAreas
-- keeps); the next two are the start's persistent nodes (#1386:
-- startPersistent from the starts' loops, restartMissingNodes from the
-- start's check's reply); the last three are the starts' tree query's
-- steps (#1420's review: beginTreeQuery from the gathering's sched,
-- askTreeNodes from its /synced's reply, treeAnswered from either reply)
local AREA_CALL_METHODS = { "ringGrainReader", "slotGrainReader", "recordSynthFreed", "ringHeadFrame", "gateVoice",
  "replaceVoiceType", "switchVoiceType",
  "voiceSynthFreed", "prepareTake", "startFastLfo", "watchFastLfo", "watchFastEnv",
  "loadSlot", "clearSlot", "saveSlot", "recordSlot", "stopRecordSlot", "setEffectBypass",
  "analyzeSlot", "runOnsetPass", "finishOnsetTemps", "writeOnsetsFile",
  "replaceBadVoiceMix", "restartVoiceMix",
  "beginRecording",
  "strataSync",
  "drainAfter", "drainReplies", "drainingHook",
  "startPersistent", "restartMissingNodes",
  "beginTreeQuery", "askTreeNodes", "treeAnswered" }
-- the calls that hand a function to something that runs it later (the
-- class library's and the engine's own): a method that makes one keeps its
-- frame past its return
-- (class-library names only, #680: getn's action in readSlotPeaks and
-- shrinkSlotPeaks, unixCmd's in the waveform area's mover, addDependant's
-- `confirm` in watchStart. An engine method such as afterSlotFade, writeSlot,
-- renameIntoPlace, readSlotPeaks or watchVoiceSynth is marked from its own
-- body, never by name: a name here would also match the symbol in
-- this.areaCall(\writeSlot, ...). A `get` is one only with a function
-- argument, see frame_guard.deferring_names; the engine has none today.) A
-- method that calls any of these, or an engine method that does, through any
-- chain of direct calls, is one that hands a function on
-- (frame_guard.deferring_methods)
local DEFERRING_CALLS = { "sched", "fork", "onFree", "OSCFunc", "OSCdef", "Routine", "defer", "getn", "unixCmd",
  "addDependant" }

-- SC source with its comments stripped and the text of its strings, quoted
-- symbols and characters blanked, so a brace inside one never ends a %b{}
-- match (a hook holds none today; this keeps it so)
local function sc_code_only(text)
  local code, out, index = stubs.strip_sc_comments(text), {}, 1
  while index <= #code do
    local char = code:sub(index, index)
    if char == '"' or char == "'" then
      local finish = index + 1
      while finish <= #code and code:sub(finish, finish) ~= char do
        finish = finish + (code:sub(finish, finish) == "\\" and 2 or 1)
      end
      out[#out + 1] = char .. code:sub(index + 1, finish - 1):gsub("[^\n]", " ") .. char
      index = finish + 1
    elseif char == "$" then
      local width = code:sub(index + 1, index + 1) == "\\" and 2 or 1
      out[#out + 1] = "$" .. string.rep(" ", width)
      index = index + 1 + width
    else
      out[#out + 1] = char
      index = index + 1
    end
  end
  return table.concat(out)
end

-- The calls of methods on `this` that do not go through areaCall in an
-- engine file's area hooks (in each strataArea<Name> method), and anywhere
-- of a method in AREA_CALL_METHODS: { "path:line: ..." }
local function direct_calls(path, text)
  local code, found = sc_code_only(text), {}
  local function line_of(position)
    local _, newlines = code:sub(1, position):gsub("\n", "")
    return newlines + 1
  end
  local function report(position, what) found[#found + 1] = string.format("%s:%d: %s", path, line_of(position), what) end
  for area_start, area in code:gmatch("()(strataArea%u[%w_]*)%s*{") do
    local body_start = code:find("{", area_start, true)
    local body = code:match("%b{}", body_start)
    for _, hook in ipairs(AREA_HOOKS) do
      local search = 1
      while true do
        local start, finish = body:find("%f[%w_]" .. hook .. ":%s*", search)
        if not start then break end
        local hook_body = body:match("^%b{}", finish + 1)
        if hook_body then
          for offset, name, after in hook_body:gmatch("()this%.([%a_][%w_]*)(.?.?)") do
            local position = body_start + finish + offset - 1
            if name ~= "areaCall" then
              report(position, area .. "'s " .. hook .. " hook calls this." .. name .. " directly, not through this.areaCall(\\" .. name .. ")")
            elseif after ~= "(\\" then
              report(position, area .. "'s " .. hook .. " hook calls areaCall without a method's symbol")
            end
          end
        end
        search = finish + 1
      end
    end
  end
  for _, name in ipairs(AREA_CALL_METHODS) do
    for position in code:gmatch("()%f[%w_]this%." .. name .. "%f[^%w_]") do
      report(position, "this." .. name .. " is called directly, not through this.areaCall(\\" .. name .. ", ...)")
    end
  end
  return found
end

-- The places SC code (comments stripped) stores a function literal: { text }.
-- #1861: an assignment of one (x = { }, x[k] = { }, x = [{ }]), an
-- Association's value (k -> { }) and an argument of a call that keeps
-- what it is given (put, add, insert and their kin)
local STORING_SELECTORS = { "put", "putAll", "putPairs", "add", "addFirst", "addAll", "insert", "addAt", "atPut", "addIfNotPresent" }
local function stored_function_literals(code)
  local found, blanked = {}, sc_strings_blanked(code)
  for literal in blanked:gmatch("[^=!<>]=%s*{[^\n]*") do found[#found + 1] = literal end
  for list in blanked:gmatch("[^=!<>]=%s*(%b[])") do
    if list:find("{", 1, true) then found[#found + 1] = list end
  end
  for literal in blanked:gmatch("%->%s*{[^\n]*") do found[#found + 1] = literal end
  for _, selector in ipairs(STORING_SELECTORS) do
    for _, call in ipairs(sc_selector_calls(blanked, selector)) do
      local arguments = blanked:match("^%s*(%b())", call.after)
      if arguments and arguments:find("{", 1, true) then found[#found + 1] = selector .. arguments end
    end
  end
  return found
end

test("an area hook, strataAreas and a method that keeps a closure are called through areaCall (#211)", function()
  local probe = direct_calls("probe.sc", "+ Engine_Strata {\n    strataAreaProbe {\n        ^(order: 1,\n"
    .. "            addDefs: { this.addProbeDefs; [] },  // not this.areaCall\n"
    .. "            start: { this.areaCall(\\startProbe) },\n"
    .. "            stop: { areaState[\\probe][\\stopped] = true; this.areaCall(\\stopProbe) },\n"
    .. "            free: { this.areaCall(selector) })\n    }\n"
    .. "    defs { SynthDef(\\p, { this.grainBody(c, this.ringGrainReader(1)) }).add }\n}\n")
  assert_equal(#probe, 3, "the probe's three direct calls: " .. table.concat(probe, "; "))
  assert_true(probe[1] and probe[1]:match("^probe%.sc:4: strataAreaProbe's addDefs hook calls this%.addProbeDefs directly"),
    "names the file, the line, the area, the hook and the method: " .. tostring(probe[1]))
  assert_true(probe[2] and probe[2]:match("^probe%.sc:7: strataAreaProbe's free hook calls areaCall without a method's symbol"),
    "an areaCall must name the method: " .. tostring(probe[2]))
  assert_true(probe[3] and probe[3]:match("^probe%.sc:9: this%.ringGrainReader is called directly"), "and a kept closure's method: " .. tostring(probe[3]))
  -- 3.7's voiceHit hook (design §0.2) is a hook like the others
  local hit = direct_calls("probe.sc", "+ Engine_Strata {\n    strataAreaProbe {\n        ^(order: 1,\n"
    .. "            voiceHit: { arg voice, kind; this.fireProbe(voice) })\n    }\n}\n")
  assert_true(#hit == 1 and hit[1]:match("^probe%.sc:4: strataAreaProbe's voiceHit hook calls this%.fireProbe directly"),
    "a voiceHit hook's direct call is found: " .. table.concat(hit, "; "))

  local found, hooks, files = {}, 0, engine_files()
  for index = 2, #files do
    local file = files[index]
    for _, line in ipairs(direct_calls(file.path, file.text)) do found[#found + 1] = line end
    for _, hook in ipairs(AREA_HOOKS) do
      for _ in stubs.strip_sc_comments(file.text):gmatch("%f[%w_]" .. hook .. ":%s*{%s*[^}]*this%.areaCall%(") do hooks = hooks + 1 end
    end
  end
  assert_true(#found == 0, table.concat(found, "\n"))
  assert_true(hooks >= 50, "the areas' hooks are found and go through areaCall (" .. hooks .. ")")
  -- each listed method is the engine's and is called through areaCall
  local all = {}
  for index = 2, #files do all[#all + 1] = sc_code_only(files[index].text) end
  all = table.concat(all, "\n")
  for _, name in ipairs(AREA_CALL_METHODS) do
    assert_true(all:match("\n    " .. name .. "%s*{") ~= nil, name .. " is an engine method (lib/engine/Strata*.sc)")
    assert_true(all:match("this%.areaCall%(\\" .. name .. "[,)]") ~= nil, name .. " is called through this.areaCall(\\" .. name .. ", ...)")
  end
  -- a brace in a string or a character never ends a hook's match
  assert_equal(#direct_calls("probe.sc", '+ Engine_Strata {\n    strataAreaQuoted {\n        ^(order: 1, start: { "}"; $}; this.startQuoted })\n    }\n}\n'), 1,
    "a quoted brace inside a hook does not end it")

  -- strataAreas reaches each strataArea<Name> through areaCall, and
  -- areaCall itself never makes it a tail call (^this.performList would
  -- give the method the caller of areaCall again)
  local util
  for _, file in ipairs(files) do if file.path == "lib/engine/StrataUtil.sc" then util = file.text end end
  local areas_body = sc_method_body(util, "strataAreas") or ""
  assert_true(areas_body:match("this%.areaCall%(method%.name%)") and not areas_body:match("this%.perform%("),
    "lib/engine/StrataUtil.sc: strataAreas calls each area's method through this.areaCall(method.name)")
  -- #1387's review: alloc calls strataAreas straight (alloc is the generic
  -- code of lib/Engine_Strata.sc, which changes only for a class variable
  -- outliving an instance or in that generic alloc and free; structure.md,
  -- Registering an engine area), so a function made in strataAreas and kept (stored
  -- in an area's Event) would keep alloc's frame and its freed caller. The
  -- direct-call scan above reads calls, not where a kept function is made:
  -- strataAreas stores no function literal (a wrapper is made in a method
  -- called through areaCall, drainingHook)
  -- #1861: a literal stored by a call (put, add, an Association) as by an
  -- assignment; one a call runs and drops (do, an if's branch, sort) is not stored
  local stored = {}
  for _, case in ipairs({ { "found = { 1 };", true }, { "orders.put(\\k, { 1 });", true }, { "orders [\\k] = { 1 };", true },
      { "found.add({ arg a; a });", true }, { "found.addFirst ({ 1 });", true }, { "orders.putAll((k: { 1 }));", true },
      { "found.add(\\k -> { 1 });", true }, { "found = [{ 1 }];", true }, { "list.insert(0, { 1 });", true },
      { "list.do({ arg m; m.name });", false }, { "if (a) { b } { c };", false }, { "x !? { arg h; h };", false },
      { "^found.sort({ arg a, b; a < b }).asArray", false }, { "found.add(area);", false }, { "a = (b == c) and: { d };", false } }) do
    if (#stored_function_literals(case[1]) > 0) ~= case[2] then stored[#stored + 1] = case[1] end
  end
  assert_equal(table.concat(stored, " | "), "", "the scan on each case")
  assert_equal(table.concat(stored_function_literals(areas_body), "; "), "",
    "lib/engine/StrataUtil.sc: strataAreas stores no function literal (#211: make it in a method called through areaCall)")
  local call_body = sc_method_body(util, "areaCall") or ""
  assert_true(call_body:match("result%s*=%s*this%.performList%(selector,%s*args%)") and call_body:match("%^%s*result%s*$"),
    "lib/engine/StrataUtil.sc: areaCall assigns the method's result and then returns it (never ^this.performList)")
end)

-- The direct calls (this.<method>, with or without arguments, not through
-- areaCall) that a function sclang keeps and calls later makes of an engine
-- method that hands a function on, in files { { path, text } }:
-- { "path:line: ..." }. The functions are the commands' (addCommand), the
-- area Events' grainParamHandlers (the Event's entries and any
-- grainParamHandlers[\name] = { ... } an area adds) and grainDefs.
-- #211: such a method's frame outlives the call, and its caller is the
-- function's frame, freed as it returns, or, tail-called, the frame that
-- called the function: on norns the OSC dispatcher's, in the engine check a
-- function's. Through areaCall it is a live frame either way. A method
-- hands a function on when its body holds a DEFERRING_CALLS name or it calls,
-- anywhere (a tail call too), an engine method that does (#680); the
-- methods are the ones the engine's class and extensions define, so a
-- this.name that is a variable's getter is never one.
local frame_guard = {}

-- DEFERRING_CALLS names a piece of code (comments, strings blanked) holds;
-- a symbol (\fork) is not a call
function frame_guard.deferring_names(code)
  local names, original = {}, code
  code = code:gsub("\\[%a_][%w_]*", function(symbol) return (" "):rep(#symbol) end)
  for _, call in ipairs(DEFERRING_CALLS) do
    if code:find("%f[%w_]" .. call .. "%f[^%w_]") then names[#names + 1] = call end
  end
  -- a get with a function argument, in each spelling sc_selector_calls
  -- reads (a dot with any space, the functional form, perform's with a
  -- symbol: H06 follow-up), or with a trailing function (bus.get { ... })
  for _, call in ipairs(sc_selector_calls(original, "get")) do
    local arguments, trailing
    if call.form == "dot" then
      arguments = original:match("^%s*(%b())", call.after)
      trailing = original:find("^%s*%b()%s*{", call.after) or original:find("^%s*{", call.after)
    else
      arguments = original:match("^%b()", call.form == "functional" and call.after or original:find("(", call.offset, true))
    end
    if trailing or (arguments and arguments:find("{")) then names[#names + 1] = "get"; break end
  end
  return names
end

-- The engine's methods { name = body code } of the files (the class and its
-- extensions: the helper classes' are not called on this)
function frame_guard.engine_methods(files)
  local methods = {}
  for _, file in ipairs(files) do
    for _, block in ipairs(sc_blocks(file.text)) do
      if block.head:find("Engine_Strata", 1, true) then
        for _, method in ipairs(block.methods) do methods[(method.name:gsub("^%*", ""))] = sc_code_only(method.body) end
      end
    end
  end
  return methods
end

-- Every this.<name> a piece of code holds, with or without arguments:
-- { { name, offset } }
function frame_guard.this_calls(code)
  local calls = {}
  for offset, name in code:gmatch("()%f[%w_]this%.([%a_][%w_]*)%f[^%w_]") do calls[#calls + 1] = { name = name, offset = offset } end
  return calls
end

-- { method = chain } for each method that hands a function on: the chain is
-- "method -> next -> ... -> the deferring call", by a fixed point over the
-- direct calls (through areaCall a call is not one: its callee's frame is
-- live)
function frame_guard.deferring_methods(methods)
  local chains, changed = {}, true
  for name, body in pairs(methods) do
    local names = frame_guard.deferring_names(body)
    if #names > 0 then chains[name] = name .. " -> " .. names[1] end
  end
  while changed do
    changed = false
    for name, body in pairs(methods) do
      if not chains[name] then
        for _, call in ipairs(frame_guard.this_calls(body)) do
          if call.name ~= "areaCall" and call.name ~= name and chains[call.name] then
            chains[name] = name .. " -> " .. chains[call.name]
            changed = true
            break
          end
        end
      end
    end
  end
  return chains
end

-- The functions of a file's code that are kept and called later:
-- { { label, key, open (the offset of its brace), body } }
function frame_guard.kept_functions(code)
  local found = {}
  for command, open in code:gmatch('addCommand%(%s*\\([%w_]+)%s*,%s*"[^"]*"%s*,%s*(){') do
    found[#found + 1] = { label = command .. "'s command", key = command, open = open, body = code:match("^%b{}", open) }
  end
  for area_start in code:gmatch("()grainParamHandlers:%s*%(") do
    local event_start = code:find("(", area_start, true)
    local event = code:match("^%b()", event_start)
    for key, open in event:gmatch("%f[%w_]([%a_][%w_]*):%s*(){") do
      found[#found + 1] = { label = key .. "'s grain param handler", key = key, open = event_start + open - 1,
        body = event:match("^%b{}", open) }
    end
  end
  for key, open in code:gmatch("grainParamHandlers%[\\([%w_]+)%]%s*=%s*(){") do
    found[#found + 1] = { label = key .. "'s grain param handler", key = key, open = open, body = code:match("^%b{}", open) }
  end
  for list_start in code:gmatch("grainDefs:%s*()%[") do
    found[#found + 1] = { label = "a grainDefs function", key = "grainDefs", open = list_start, body = code:match("^%b[]", list_start) }
  end
  return found
end

local function kept_functions_deferring(files)
  local code, found = {}, {}
  for _, file in ipairs(files) do code[#code + 1] = { path = file.path, text = sc_code_only(file.text) } end
  local chains = frame_guard.deferring_methods(frame_guard.engine_methods(files))
  for _, file in ipairs(code) do
    for _, fn in ipairs(frame_guard.kept_functions(file.text)) do
      for _, call in ipairs(frame_guard.this_calls(fn.body)) do
        local chain = call.name ~= "areaCall" and chains[call.name]
        if chain then
          local _, newlines = file.text:sub(1, fn.open + call.offset - 1):gsub("\n", "")
          found[#found + 1] = string.format("%s:%d: %s calls this.%s directly, and %s hands a function to %s (%s):"
            .. " call it through this.areaCall(\\%s, ...) (docs/notes/engine/structure.md, Areas)",
            file.path, newlines + 1, fn.label, call.name, call.name, chain:match("([%w_]+)$"), chain, call.name)
        end
      end
    end
  end
  return found
end

test("a command calls a method that hands a function on only through areaCall (#211)", function()
  local probe = { { path = "probe.sc", text = '+ Engine_Strata {\n    addProbeCommands {\n'
    .. '        this.addCommand(\\probeLater, "i", { arg msg; this.validProbe(msg[1]); this.probeLater(msg[1]); });\n'
    .. '        this.addCommand(\\probeCalled, "i", { arg msg; this.areaCall(\\probeLater, msg[1]); });\n'
    .. '        this.addCommand(\\probeFork, "i", { arg msg; if (msg[1] > 0) { this.probeFork(msg[1]) }; });\n    }\n'
    .. '    validProbe { arg x; ^x.notNil }\n'
    .. '    probeLater { arg x; SystemClock.sched(1, { x.postln; nil }) }\n'
    .. '    probeFork { arg x; fork { x.postln } }\n}\n' } }
  local found = kept_functions_deferring(probe)
  assert_equal(#found, 2, "the probe's two direct calls: " .. table.concat(found, "; "))
  assert_true(found[1] and found[1]:match("^probe%.sc:3: probeLater's command calls this%.probeLater directly, and probeLater hands a function to sched"),
    "names the file, the line, the command, the method and the call: " .. tostring(found[1]))
  assert_true(found[2] and found[2]:match("^probe%.sc:5: probeFork's command calls this%.probeFork directly.* to fork"),
    "inside an if too: " .. tostring(found[2]))

  -- #680 (a): a method that reaches a deferring one by a tail call
  local tail = { { path = "probe.sc", text = '+ Engine_Strata {\n    addProbeCommands {\n'
    .. '        this.addCommand(\\probeTail, "i", { arg msg; this.startProbe(msg[1]); });\n    }\n'
    .. '    startProbe { arg x; ^this.watchProbe(x) }\n'
    .. '    watchProbe { arg x; x.onFree({ x.postln }) }\n}\n' } }
  found = kept_functions_deferring(tail)
  assert_equal(#found, 1, "a tail hop to a deferring method is caught: " .. table.concat(found, "; "))
  -- #680 (b): a call without parentheses
  local bare = { { path = "probe.sc", text = '+ Engine_Strata {\n    addProbeCommands {\n'
    .. '        this.addCommand(\\probeBare, "i", { arg msg; this.probeLater; });\n'
    .. '        this.addCommand(\\probeBareIf, "i", { arg msg; if (msg[1] > 0) { ^this.probeLater }; this.probeValue });\n    }\n'
    .. '    probeValue { ^3 }\n    numProbe { ^numVoices }\n'
    .. '    probeLater { SystemClock.sched(1, { 1.postln; nil }) }\n}\n' } }
  found = kept_functions_deferring(bare)
  assert_equal(#found, 2, "a call with no parentheses is caught, a plain method is not: " .. table.concat(found, "; "))
  -- #680 (c): a grain param handler
  local handler = { { path = "probe.sc", text = '+ Engine_Strata {\n    strataAreaProbe {\n        ^(order: 1,\n'
    .. '            grainParamHandlers: (\n                a: { arg voice, value; this.probeLater(voice); true },\n'
    .. '                b: { arg voice, value; this.probeValue(voice); true }\n            )\n        )\n    }\n'
    .. '    probeValue { arg x; ^x }\n    probeLater { arg x; x.fork }\n}\n' } }
  found = kept_functions_deferring(handler)
  assert_equal(#found, 1, "a grain param handler's direct call is caught: " .. table.concat(found, "; "))

  local files = engine_files()
  table.remove(files, 1)
  found = kept_functions_deferring(files)
  assert_true(#found == 0, table.concat(found, "\n"))
  -- the guard sees the engine's commands and the methods it reads
  local commands = 0
  for _, file in ipairs(files) do
    for _ in sc_code_only(file.text):gmatch('addCommand%(%s*\\[%w_]+%s*,%s*"[^"]*"%s*,%s*{') do commands = commands + 1 end
  end
  assert_true(commands >= 30, "the engine's command functions are found (" .. commands .. ")")
  local chains, deferring = frame_guard.deferring_methods(frame_guard.engine_methods(files)), 0
  for _ in pairs(chains) do deferring = deferring + 1 end
  -- the engine's own methods that keep a function or an action are marked from their bodies, not by name
  for _, name in ipairs({ "afterSlotFade", "writeSlot", "writeSlotPeaks", "renameIntoPlace", "readSlotPeaks",
    "shrinkSlotPeaks", "watchVoiceSynth", "watchNoteSynth", "watchStart" }) do
    assert_true(chains[name] ~= nil, name .. " hands a function on (fixed point)")
  end
  -- a symbol is not a call (#680): only the method that calls fork is marked
  local symbol_chains = frame_guard.deferring_methods(frame_guard.engine_methods({ { path = "probe.sc", text =
    '+ Engine_Strata {\n    named { this.areaCall(\\fork, 1); ^\\onFree }\n    calls { arg x; x.fork({ 1 }) }\n}\n' } }))
  assert_true(symbol_chains.named == nil and symbol_chains.calls ~= nil, "a symbol \\fork marks no method, a call does")
  -- #680, H06 follow-up: a get with a function argument in each spelling
  -- (a dot with any space or line break, the functional form, perform's
  -- with a symbol, a trailing function); a get with no function is none
  local get_missed = {}
  for _, spelling in ipairs({ "bus.get({ arg v; v.postln })", "bus. get({ arg v; })", "bus.get\n    ({ arg v; })",
    "get(bus, { arg v; })", "bus.perform(\\get, { arg v; })", "bus.get { arg v; }", "bus .get (action, { 1 })" }) do
    if table.concat(frame_guard.deferring_names(spelling), ",") ~= "get" then get_missed[#get_missed + 1] = spelling end
  end
  for _, spelling in ipairs({ "bus.get(\\key)", "synth.get(index); x.getn2(1)", "dict.get(key); target(get)", "\\get" }) do
    if #frame_guard.deferring_names(spelling) > 0 then get_missed[#get_missed + 1] = "(not a deferring get) " .. spelling end
  end
  assert_equal(table.concat(get_missed, " | "), "", "a get with a function is found in each spelling, and only then")
  assert_true(deferring >= 20 and chains.startVoiceSynth and chains.startVoiceSynth:find("watchVoiceSynth", 1, true),
    "the fixed point finds the methods that hand a function on, startVoiceSynth through its tail call (" .. deferring .. ")")
end)

-- #689: every function literal of the engine's methods, wherever it is (an
-- onFree, sched, fork, Routine, makeBundle, do or collect function, a reply
-- or an action, a function stored in an Event or a variable, a command, a
-- grain param handler, a SynthDef function, one nested in another), is
-- scanned as the commands are: a direct call in it of a method that hands a
-- function on is a failure. A block sclang inlines is no function: its code
-- is the enclosing method's or function's. Which blocks it inlines is read
-- from the compiler, lang/LangSource/PyrParseNode.cpp, identical in 3.13.0
-- and 3.14.1 for these: conjureSelectorIndex gives the selectors if, while,
-- and, or, case, switch, loop, ?, ?? and !?; compileAnyIfMsg, compileIfMsg
-- and compileIfNilMsg inline an if's one block, or its two only if both
-- inline; compileWhileMsg a while's one block, or its two (the first may be
-- a literal true, isWhileTrue); compileLoopMsg a loop's one block;
-- compileAndMsg, compileOrMsg, compileQQMsg and compileXQMsg the block
-- after and, or, ?? and !?; compileCaseMsg every block of a case or none;
-- compileSwitchMsg every block of a switch whose tests are all atomic
-- literals (isAtomicLiteral, isAnInlineableAtomicLiteralBlock) or none;
-- compileQMsg (?) inlines nothing. isAnInlineableBlock: only a literal block
-- that declares no arg and no var inlines. PyrCallNode::compileCall inlines
-- nothing in a call with a keyword argument, or with more than 15 arguments
-- but for case and switch.

-- The first character at or after index that is not a space, the last at
-- or before it
function frame_guard.skip_space(code, index) return code:find("[^%s]", index) or (#code + 1) end
function frame_guard.back_space(code, index)
  while index > 0 and code:sub(index, index):match("%s") do index = index - 1 end
  return index
end
-- The name (a method's, with its * if it has one) that ends at or before
-- index, or nil
function frame_guard.word_before(code, index)
  local last = frame_guard.back_space(code, index)
  local first = last
  while first > 0 and code:sub(first, first):match("[%w_%*]") do first = first - 1 end
  return code:sub(first + 1, last):match("^%*?[%a_][%w_]*$")
end

-- The brackets of code (comments stripped, strings blanked): { pairs =
-- { [open] = close }, opens = { [close] = open }, parent = { [open] = the
-- innermost bracket around it }, depth = { [brace] = braces around it } }
function frame_guard.brackets(code)
  local found, stack, braces = { pairs = {}, opens = {}, parent = {}, depth = {} }, {}, 0
  for index, char in code:gmatch("()([%{%}%(%)%[%]])") do
    if char == "{" or char == "(" or char == "[" then
      found.parent[index] = stack[#stack]
      stack[#stack + 1] = index
      if char == "{" then found.depth[index], braces = braces, braces + 1 end
    else
      local open = table.remove(stack)
      if open then found.pairs[open], found.opens[index] = index, open end
      if char == "}" then braces = braces - 1 end
    end
  end
  return found
end

-- An atomic literal (isAtomicLiteral): a number, a symbol, a character,
-- nil, true or false
function frame_guard.atomic(text)
  for _, pattern in ipairs({ "^%-?%d[%w%.]*$", "^\\[%a_][%w_]*$", "^'%s*'$", "^'[^']*'$", "^%$$", "^nil$", "^true$", "^false$" }) do
    if text:match(pattern) then return true end
  end
  return false
end

-- One argument of a call, from first to last: { kind = "block" (with
-- open, declares: an arg or a var, body: its trimmed text), "keyword",
-- "atomic" or "other" }
function frame_guard.argument(code, first, last, brackets)
  first, last = frame_guard.skip_space(code, first), frame_guard.back_space(code, last)
  local text = code:sub(first, last)
  if code:sub(first, first) == "{" and brackets.pairs[first] == last then
    local inner = code:sub(first + 1, last - 1)
    return { kind = "block", open = first, body = inner:match("^%s*(.-)%s*$"),
      declares = (inner:match("^%s*arg%f[^%w_]") or inner:match("^%s*var%f[^%w_]") or inner:match("^%s*|")) ~= nil }
  end
  if text:match("^[%a_][%w_]*%s*:%f[^:]") then return { kind = "keyword" } end
  return { kind = frame_guard.atomic(text) and "atomic" or "other", body = text }
end

-- The arguments of a paren group at open, added to list
function frame_guard.paren_arguments(code, open, brackets, list)
  local close = brackets.pairs[open]
  if code:sub(open + 1, close - 1):match("^%s*$") then return end
  local start, index = open + 1, open + 1
  while index < close do
    local char = code:sub(index, index)
    if (char == "(" or char == "[" or char == "{") and brackets.pairs[index] then
      index = brackets.pairs[index] + 1
    else
      if char == "," then
        list[#list + 1] = frame_guard.argument(code, start, index - 1, brackets)
        start = index + 1
      end
      index = index + 1
    end
  end
  list[#list + 1] = frame_guard.argument(code, start, close - 1, brackets)
end

-- A binary operator's right operand from index: a block only when no
-- message is sent to it ({ ... }.value is a call, not a literal block)
function frame_guard.operand(code, index, brackets)
  index = frame_guard.skip_space(code, index)
  local close = code:sub(index, index) == "{" and brackets.pairs[index]
  if not close then return { kind = "other" } end
  if code:sub(frame_guard.skip_space(code, close + 1), frame_guard.skip_space(code, close + 1)) == "." then return { kind = "other" } end
  return frame_guard.argument(code, index, close, brackets)
end

-- The indexes of a call's arguments sclang inlines, by its selector
function frame_guard.inlines(arg) return arg ~= nil and arg.kind == "block" and not arg.declares end
function frame_guard.while_true(arg)
  return arg.body == "true" and (arg.kind == "atomic" or frame_guard.inlines(arg))
end
frame_guard.INLINED = {
  ["if"] = function(args)
    if #args == 2 and frame_guard.inlines(args[2]) then return { 2 } end
    if #args == 3 and frame_guard.inlines(args[2]) and frame_guard.inlines(args[3]) then return { 2, 3 } end
  end,
  ["while"] = function(args)
    if #args == 1 and frame_guard.inlines(args[1]) then return { 1 } end
    if #args == 2 and (frame_guard.while_true(args[1]) or frame_guard.inlines(args[1])) and frame_guard.inlines(args[2]) then return { 1, 2 } end
  end,
  loop = function(args) if #args == 1 and frame_guard.inlines(args[1]) then return { 1 } end end,
  case = function(args)
    for _, arg in ipairs(args) do if not frame_guard.inlines(arg) then return end end
    local all = {}
    for index = 1, #args do all[index] = index end
    return all
  end,
  switch = function(args)
    if #args < 3 then return end
    local index, all = 2, {}
    while index <= #args do
      if index < #args then
        local test = args[index]
        if not (test.kind == "atomic" or (frame_guard.inlines(test) and frame_guard.atomic(test.body))) then return end
        if not frame_guard.inlines(args[index + 1]) then return end
        all[#all + 1], all[#all + 2], index = index, index + 1, index + 2
      else
        if not frame_guard.inlines(args[index]) then return end
        all[#all + 1], index = index, index + 1
      end
    end
    return all
  end,
}
for _, name in ipairs({ "and", "or", "??", "!?" }) do
  frame_guard.INLINED[name] = function(args) if #args == 2 and frame_guard.inlines(args[2]) then return { 2 } end end
end

-- The receiver of a .selector at dot: a block when it is a bare literal block
function frame_guard.receiver(code, dot, brackets)
  local before = frame_guard.back_space(code, dot - 1)
  local open = code:sub(before, before) == "}" and brackets.opens[before]
  if not open then return { kind = "other" } end
  local ahead = code:sub(frame_guard.back_space(code, open - 1), frame_guard.back_space(code, open - 1))
  if ahead:match("[%w_%)%]%}]") then return { kind = "other" } end
  return frame_guard.argument(code, open, before, brackets)
end

-- The opening braces of the blocks sclang inlines in code: { [open] = true }
function frame_guard.inlined_blocks(code, brackets)
  local inlined = {}
  local function apply(name, args)
    for _, arg in ipairs(args) do if arg.kind == "keyword" then return end end
    if #args > 15 and name ~= "case" and name ~= "switch" then return end
    for _, index in ipairs(frame_guard.INLINED[name](args) or {}) do
      if args[index].kind == "block" then inlined[args[index].open] = true end
    end
  end
  for _, name in ipairs({ "if", "while", "loop", "case", "switch", "and", "or" }) do
    for start, finish in code:gmatch("()%f[%w_]" .. name .. "%f[^%w_]()") do
      local before, next_index = code:sub(start - 1, start - 1), frame_guard.skip_space(code, finish)
      local char, args = code:sub(next_index, next_index), {}
      if before ~= "\\" then
        if before == "." then args[1] = frame_guard.receiver(code, start - 1, brackets) end
        if char == "(" and brackets.pairs[next_index] then
          frame_guard.paren_arguments(code, next_index, brackets, args)
          next_index = frame_guard.skip_space(code, brackets.pairs[next_index] + 1)
          char = code:sub(next_index, next_index)
        end
        while char == "{" and brackets.pairs[next_index] do
          args[#args + 1] = frame_guard.argument(code, next_index, brackets.pairs[next_index], brackets)
          next_index = frame_guard.skip_space(code, brackets.pairs[next_index] + 1)
          char = code:sub(next_index, next_index)
        end
        if #args > (before == "." and 1 or 0) or (before == "." and args[1].kind == "block") then
          apply(name, args)
        elseif (name == "and" or name == "or") and before ~= "." and char == ":" and code:sub(next_index + 1, next_index + 1) ~= ":" then
          apply(name, { { kind = "other" }, frame_guard.operand(code, next_index + 1, brackets) })
        end
      end
    end
  end
  for _, operator in ipairs({ "??", "!?" }) do
    for finish in code:gmatch(operator:gsub("%p", "%%%0") .. "()") do
      apply(operator, { { kind = "other" }, frame_guard.operand(code, finish, brackets) })
    end
  end
  return inlined
end

-- What a function at open is given to, for a report: "given to do",
-- "stored at later", ...
function frame_guard.function_place(code, open, brackets)
  local before = frame_guard.back_space(code, open - 1)
  local char = code:sub(before, before)
  local function word_before(index) return frame_guard.word_before(code, index) end
  if char:match("[%w_]") then return "given to " .. (word_before(before) or "a call") end
  if char == ":" then return "stored at " .. (word_before(before - 1) or "a key") end
  if char == "(" or char == "," then
    local parent = brackets.parent[open]
    local name = parent and code:sub(parent, parent) == "(" and word_before(parent - 1)
    if name then return "given to " .. name end
  end
  if char == "=" then return "assigned" end
  return "in an expression"
end

-- The real function literals of code (comments stripped, strings blanked)
-- inside the engine's methods: { { open, close, method, place } }
function frame_guard.function_literals(code, brackets)
  brackets = brackets or frame_guard.brackets(code)
  local inlined, found, engine_block, method = frame_guard.inlined_blocks(code, brackets), {}, false, nil
  local opens = {}
  for open in pairs(brackets.depth) do opens[#opens + 1] = open end
  table.sort(opens)
  for _, open in ipairs(opens) do
    local depth = brackets.depth[open]
    if depth == 0 then
      engine_block = code:sub(math.max(1, open - 80), open - 1):match("Engine_Strata[^{};]*$") ~= nil
    elseif depth == 1 then
      method = frame_guard.word_before(code, open - 1)
    elseif engine_block and not inlined[open] and brackets.pairs[open] then
      found[#found + 1] = { open = open, close = brackets.pairs[open], method = method, place = frame_guard.function_place(code, open, brackets) }
    end
  end
  -- a partial application is a function too: _.name is { arg x; x.name },
  -- this.name(_, ...) is { arg x; this.name(x, ...) } (one per call)
  local partial_calls = {}
  local function method_at(position)
    local name, best = nil, 0
    for open, depth in pairs(brackets.depth) do
      if depth == 1 and open > best and open < position and position < (brackets.pairs[open] or 0) then
        best, name = open, frame_guard.word_before(code, open - 1)
      end
    end
    return name
  end
  for position in code:gmatch("()%f[%w_]_%f[^%w_]") do
    local method_name = method_at(position)
    local paren = 0
    for open, close in pairs(brackets.pairs) do
      if open < position and position < close and open > paren and code:sub(open, open) == "(" then paren = open end
    end
    local after = code:sub(frame_guard.skip_space(code, position + 1), frame_guard.skip_space(code, position + 1))
    local before = code:sub(frame_guard.back_space(code, position - 1), frame_guard.back_space(code, position - 1))
    if not method_name then
      -- outside the engine's methods
    elseif after == "." then
      found[#found + 1] = { open = position - 1, close = position + 1, method = method_name, place = "made by a partial application (_)" }
    elseif paren > 0 and (before == "(" or before == ",") and not partial_calls[paren] then
      partial_calls[paren] = true
      local start = paren
      while start > 1 and code:sub(start - 1, start - 1):match("[%w_%.%s]") do start = start - 1 end
      found[#found + 1] = { open = start - 1, close = brackets.pairs[paren], method = method_name, place = "made by a partial application (_)" }
    end
  end
  table.sort(found, function(a, b) return a.open < b.open end)
  return found
end

-- Every this.<name> in code with the innermost real function it is in (fn,
-- nil for its method's own code) and, for an areaCall, the method it names
-- (target): { { name, offset, fn, target } }
function frame_guard.function_calls(code)
  local functions, calls = frame_guard.function_literals(code), {}
  for _, call in ipairs(frame_guard.this_calls(code)) do
    for _, fn in ipairs(functions) do
      if fn.open >= call.offset then break end
      if call.offset < fn.close then call.fn = fn end
    end
    if call.name == "areaCall" then call.target = code:match("^this%.areaCall%s*%(%s*\\([%a_][%w_]*)", call.offset) end
    calls[#calls + 1] = call
  end
  return calls
end

-- The direct calls (this.<method>, with or without arguments) of an engine
-- method that hands a function on made from a real function literal of the
-- files: { "path:line: ..." }
function frame_guard.functions_deferring(files)
  local found, chains = {}, frame_guard.deferring_methods(frame_guard.engine_methods(files))
  for _, file in ipairs(files) do
    local code = sc_code_only(file.text)
    for _, call in ipairs(frame_guard.function_calls(code)) do
      local chain = call.fn and call.name ~= "areaCall" and chains[call.name]
      if chain then
        local _, newlines = code:sub(1, call.offset):gsub("\n", "")
        found[#found + 1] = string.format("%s:%d: a function %s in %s calls this.%s directly, and %s hands a function to %s (%s):"
          .. " call it through this.areaCall(\\%s, ...) (docs/notes/engine/structure.md, Areas)",
          file.path, newlines + 1, call.fn.place, call.fn.method or "?", call.name, call.name, chain:match("([%w_]+)$"), chain, call.name)
      end
    end
  end
  return found
end

test("a function the engine keeps or runs calls a method that hands a function on only through areaCall (#689)", function()
  local probe = { { path = "probe.sc", text = '+ Engine_Strata {\n'
    .. '    probeLater { arg x; SystemClock.sched(1, { x.postln; nil }) }\n'
    .. '    probeUses { arg synth;\n'
    .. '        synth.onFree({ this.probeLater(1) });\n'
    .. '        context.server.makeBundle(nil, { this.probeLater(2) });\n'
    .. '        [1, 2].do({ arg each; this.probeLater(each) });\n'
    .. '        areaState[\\probe] = (later: { this.probeLater(3) });\n'
    .. '        synth.onFree({ this.areaCall(\\probeLater, 1) });\n'
    .. '        context.server.makeBundle(nil, { this.areaCall(\\probeLater, 2) });\n'
    .. '        [1, 2].do({ arg each; this.areaCall(\\probeLater, each) });\n'
    .. '        areaState[\\probe] = (later: { this.areaCall(\\probeLater, 3) });\n'
    .. '        this.probeLater(4);\n    }\n}\n' } }
  local found = frame_guard.functions_deferring(probe)
  assert_equal(#found, 4, "the probe's four direct calls from functions: " .. table.concat(found, "; "))
  for index, line in ipairs({ 4, 5, 6, 7 }) do
    local report = found[index] or ""
    assert_true(report:match("^probe%.sc:" .. line .. ": ") and report:find("calls this.probeLater directly", 1, true)
      and report:find("this.areaCall(\\probeLater, ...)", 1, true),
      "names the file, the line " .. line .. ", the method and the fix: " .. report)
  end
end)

test("an inlined block is its method's own code, a block with a var or inside a function is not (#689)", function()
  local probe = { { path = "probe.sc", text = '+ Engine_Strata {\n'
    .. '    probeLater { arg x; x.fork }\n'
    .. '    probeInline { arg x;\n'
    .. '        if (x) { this.probeLater(1) } { this.probeLater(0) };\n'
    .. '        while { x.notNil } { this.probeLater(2); x = nil };\n'
    .. '        case { x == 1 } { this.probeLater(3) } { true } { this.probeLater(4) };\n'
    .. '        switch (x) { \\a } { this.probeLater(5) } { this.probeLater(6) };\n'
    .. '        x ?? { this.probeLater(7) }; (x > 0) and: { this.probeLater(8) }; loop { this.probeLater(9) };\n'
    .. '        if (x) { var y = 1; this.probeLater(y) };\n'
    .. '        [1].do({ arg each; if (each > 0) { this.probeLater(each) } });\n'
    .. '        x !? { arg y; this.probeLater(y) };\n'
    .. '    }\n}\n' } }
  local found = frame_guard.functions_deferring(probe)
  assert_equal(#found, 3, "a block with a var, one inside a function and one with an arg: " .. table.concat(found, "; "))
  for index, line in ipairs({ 9, 10, 11 }) do
    assert_true((found[index] or ""):match("^probe%.sc:" .. line .. ": "), "line " .. line .. ": " .. tostring(found[index]))
  end
  -- an if whose other block declares a var is inlined in neither block
  -- (compileIfMsg inlines both or none), a case or a switch likewise
  local mixed = { { path = "probe.sc", text = '+ Engine_Strata {\n    probeLater { arg x; x.fork }\n'
    .. '    probeMixed { arg x;\n        if (x) { this.probeLater(1) } { var y; this.probeLater(2) };\n'
    .. '        case { x } { this.probeLater(3) } { var z; z };\n'
    .. '        switch (x) { "s" } { this.probeLater(4) };\n'
    .. '        [1].do(this.probeLater(_)); [1].do(_.probeLater);\n    }\n}\n' } }
  found = frame_guard.functions_deferring(mixed)
  assert_equal(#found, 5, "an if, a case and a switch that cannot be inlined, and a partial application, are functions: "
    .. table.concat(found, "; "))
  assert_true((found[5] or ""):match("^probe%.sc:7: a function made by a partial application %(_%) in probeMixed calls this%.probeLater directly"),
    "a partial application of this.name is a function: " .. tostring(found[5]))
end)

test("a transitively marked method is caught from an engine function (#689)", function()
  local probe = { { path = "probe.sc", text = '+ Engine_Strata {\n'
    .. '    probeLater { arg x; x.onFree({ x.postln }) }\n'
    .. '    probeOuter { arg x; ^this.probeLater(x) }\n'
    .. '    probeForks { arg x; fork { this.probeOuter(x) }; fork { this.areaCall(\\probeOuter, x) } }\n}\n' } }
  local found = frame_guard.functions_deferring(probe)
  assert_equal(#found, 1, "the fork function's direct call of probeOuter: " .. table.concat(found, "; "))
  assert_true((found[1] or ""):match("^probe%.sc:4: .*this%.probeOuter directly, and probeOuter hands a function to onFree %(probeOuter %-> probeLater %-> onFree%)"),
    "names the chain: " .. tostring(found[1]))
end)

test("the engine's own functions pass the scan (#689)", function()
  -- lib/Engine_Strata.sc's alloc and free too: that file changes only for a
  -- class variable holding state that must outlive an engine instance, and
  -- in the generic alloc and free themselves (#1352 changed alloc), so they
  -- are scanned as every engine method is
  local files = engine_files()
  local found = frame_guard.functions_deferring(files)
  assert_true(#found == 0, table.concat(found, "\n"))
  -- 470 in lib/engine/Strata*.sc when the scan was written (#689), as many
  -- as sclang 3.14.1 compiles there (the FunctionDefs in each method's
  -- literals, method by method)
  local literals = 0
  for _, file in ipairs(files) do
    if file.path:match("^lib/engine/") then literals = literals + #frame_guard.function_literals(sc_code_only(file.text)) end
  end
  assert_true(literals >= 450, "the scan finds the engine's function literals (" .. literals .. ")")
  -- the issue's calls sit in functions and go through areaCall
  local routed = {}
  for _, file in ipairs(files) do
    for _, call in ipairs(frame_guard.function_calls(sc_code_only(file.text))) do
      if call.fn and call.target then routed[call.target] = true end
    end
  end
  for _, name in ipairs({ "scatterEnded", "switchGrainSynth", "notesUnfrozen", "startNote" }) do
    assert_true(routed[name], name .. " is called from an engine function through this.areaCall(\\" .. name .. ", ...)")
  end
end)

test("the engine's sample paths run no sclang function per sample (#131)", function()
  local old_loop = "while { true } { interleaved = FloatArray.newClear(n); left.size.do({ arg frame; "
    .. "interleaved[frame * 2] = left[frame].clip(-1, 1) }) }"
  assert_true(#per_sample_loops(old_loop) > 0, "caught: the old per-frame interleave")
  assert_true(#per_sample_loops("FloatArray.fill(n, { |i| i })") > 0, "caught: a fill")
  assert_equal(#per_sample_loops("out.putEach(keys[0], left.clip(peak.neg, peak).at(keys[2]))"), 0, "allowed: primitives")
  local text
  for _, file in ipairs(engine_files()) do
    if file.path:match("StrataFiles%.sc$") then text = file.text end
  end
  assert_true(text ~= nil, "the engine sources hold StrataFiles.sc")
  for _, name in ipairs({ "interleaveChunk", "interleaveKeys", "fileDecodes", "freshReadArray" }) do
    local body = sc_method_body(text, name)
    assert_true(body ~= nil, "StrataFiles.sc defines " .. name)
    local loops = per_sample_loops(body or "")
    assert_equal(#loops, 0, name .. " runs no function per sample (found " .. table.concat(loops, ", ") .. ")")
  end
  local interleave = sc_method_body(text, "interleaveFiles") or ""
  local condition, loop = interleave:match("while%s*(%b{})%s*(%b{})")
  assert_true(loop ~= nil, "interleaveFiles reads its chunks in a while loop")
  local loops = per_sample_loops((condition or "") .. (loop or ""))
  assert_equal(#loops, 0, "interleaveFiles' chunk loop runs no function per sample (found " .. table.concat(loops, ", ") .. ")")
  assert_true((loop or ""):find("this%.interleaveChunk%(") ~= nil, "each chunk goes through interleaveChunk")
end)

-- #1388: a /b_readChannel with a channel list makes scsynth allocate and
-- free a temporary of the whole region times the file's channels in its
-- non-real-time thread, which cost a period on a Pi 4 at every load. A
-- load reads its two mono snapshot files with a plain /b_read each (straight
-- into the buffer), and no engine file sends a channel-list read
local function channel_list_reads(text)
  local found = {}
  -- #1861: a name joined from string or symbol pieces ("/b_read" ++ "Channel") is read whole
  local joined = stubs.strip_sc_comments(text):gsub("[\"']%s*%+%+%s*[\"']", "")
  for line in (joined .. "\n"):gmatch("([^\n]*)\n") do
    if line:find("readChannel", 1, true) then found[#found + 1] = line end
  end
  return found
end

test("no engine file reads a sound file with a channel list (#1388)", function()
  assert_equal(#channel_list_reads("buffersL[i].readChannel(path, 0, n, 0, false, [0]);"), 1, "caught: Buffer.readChannel")
  assert_equal(#channel_list_reads("server.sendMsg(\"/b_readChannel\", 1, path);"), 1, "caught: the raw command")
  -- #1861: the command's name joined from pieces
  assert_equal(#channel_list_reads("server.sendMsg(\"/b_read\" ++ \"Channel\", 1, path);"), 1, "caught: the name joined with ++")
  assert_equal(#channel_list_reads("server.sendMsg(\"/b_read\"\n    ++ 'Channel', 1, path);"), 1, "caught: joined over a line break")
  assert_equal(#channel_list_reads("buffersL[i].read(path, 0, n, 0, false); // not readChannel"), 0, "allowed: a plain read")
  local reads, apply = 0, nil
  for _, file in ipairs(engine_files()) do
    local found = channel_list_reads(file.text)
    assert_equal(#found, 0, file.path .. " reads with a channel list: " .. table.concat(found, ", "))
    apply = apply or sc_method_body(file.text, "applyLoad")
  end
  assert_true(apply ~= nil, "the engine defines applyLoad")
  for _ in (apply or ""):gmatch("buffers[LR]%[index%]%.readNoUpdate%(") do reads = reads + 1 end
  assert_equal(reads, 2, "applyLoad reads each buffer of the slot with one plain /b_read")
end)

-- #1388 (fix round 2): a load's snapshot file is created by
-- SoundFile.openWrite on a name that does not exist yet, never reserved by
-- creating it first (File(path, "wx")) and then reopened, which truncates
-- it: on ext4 a truncation to zero arms auto_da_alloc, so the file's close
-- starts writeback of the whole snapshot and the delete after the reads
-- waits for it (CI: 51-78 ms of sclang at a 60 s load; 0.5 s at 40 MB/s)
-- The File(...), File.new, File.open or File.use openLoadSnapshot makes,
-- in files { { path, text } }: { "method: call" }
local function snapshot_reservations(files)
  local found = {}
  -- #1862: and in each method it calls (bodies_with_callees)
  for _, entry in ipairs(bodies_with_callees(engine_method_bodies(files), { "openLoadSnapshot" })) do
    local body = sc_strings_blanked(entry.body)
    if body:find("%f[%w_]File%s*%(") then found[#found + 1] = entry.via .. ": File(...)" end
    for _, selector in ipairs({ "new", "open", "use" }) do
      if body:find("%f[%w_]File%s*%.%s*" .. selector .. "%s*%(") then found[#found + 1] = entry.via .. ": File." .. selector end
    end
  end
  return found
end

test("a load's snapshot files are created fresh, never reserved and truncated (#1388)", function()
  local open
  for _, file in ipairs(engine_files()) do
    open = open or sc_method_body(file.text, "openLoadSnapshot")
  end
  assert_true(open ~= nil, "the engine defines openLoadSnapshot")
  assert_equal(table.concat(snapshot_reservations(engine_files()), "; "), "", "openLoadSnapshot reserves no snapshot with File")
  -- #1862: and neither does a method it calls
  local planted = snapshot_reservations({ { path = "probe.sc", text = "+ Engine_Strata {\n"
    .. "    openLoadSnapshot { this.probeReserve; ^SoundFile.openWrite(path) }\n    probeReserve { File(\"x\", \"wx\").close }\n"
    .. "    probeOpen { ^File.open(\"x\", \"w\") }\n}\n" } })
  assert_equal(table.concat(planted, "; "), "openLoadSnapshot -> probeReserve: File(...)",
    "a helper openLoadSnapshot calls is read; a method it does not call is not")
  assert_true(open:find("File%.type%s*%(%s*path%s*%)%s*==%s*\\not_found%f[^%w_]") ~= nil,
    "openLoadSnapshot creates only when the directory entry is absent")
  assert_true(open:find("SoundFile%.openWrite%(") ~= nil, "openLoadSnapshot opens its files with SoundFile.openWrite")
end)

-- #1404: a load's snapshot (and a save's or an onset pass's temporary float
-- files) is staged in the memory folder when it has room, so the SD card is
-- spared these short-lived writes. The ordinary claim uses no shell.
-- At startup, when an accepted folder or its marker disappears, or at a
-- claim past retryAt while the folder is short (#1827), one asynchronous
-- shell checks the folder; those claims use storage at once. The
-- lost-folder test below checks how recovery is started.
local SCRATCH_CLAIMERS = { "openLoadSnapshot", "removeLoadSnapshot", "memoryScratchClaim", "memoryScratchRelease",
  "memoryScratchShort", "loadSnapshotBytes", "writeSlot", "analyzeSlot" }
-- The asynchronous shells off the ordinary claim's path: a callee's
-- unixCmd with an action (never a unixCmd without one, nor its systemCmd,
-- unixCmdGetStdOut or Pipe) is admitted when every claimer's call of it is
-- the caller's, inside an `if` whose condition and block the branch test
-- accepts, with arguments the arguments test accepts: the short folder's
-- retry, whose claim stages on storage (^nil, #1827), never waiting
-- (measureMemoryScratch's wait none or false: true in a routine waits),
-- and a long write's child rm, after the write (#1828). Not proven: the
-- branch test is a text match (a negated short condition, or one with
-- `or: { true }` added, passes), and the reading is one level deep (the
-- onsets pass reaches removeLongTemps two down, analyzeSlot ->
-- finishOnsetTemps, unread)
local SCRATCH_SHELL_ADMISSIONS = {
  { caller = "memoryScratchClaim", callee = "measureMemoryScratch", branch = function(condition, block)
    return condition:find("%[\\short%]%s*==%s*true") ~= nil and block:find("%^%s*nil%s*;?%s*}$") ~= nil
  end, arguments = function(text) return text == "" or text == "false" end },
  { caller = "writeSlot", callee = "removeLongTemps", branch = function(condition)
    return condition:find("^%(%s*this%s*%.%s*longTempWrite%s*%b()%s*%)$") ~= nil
  end },
}
-- Whether a level-one callee's unixCmd is admitted (methods { name = body })
local function scratch_shell_admitted(methods, entry)
  -- the arguments a call at offset passes the method, its own selector
  -- (areaCall's, perform's) or receiver (the functional form's this) left
  -- out, trimmed; "" without any
  local function call_arguments(code, offset, pattern_index)
    local list
    if pattern_index == 1 then list = code:match("^this%s*%.%s*[%a_][%w_]*%s*(%b())", offset)
    elseif pattern_index == 4 then list = code:match("^[%a_][%w_]*%s*(%b())", offset)
    else list = code:match("^%a*%s*(%b())", offset) end
    local inner = list and list:sub(2, -2) or ""
    if pattern_index ~= 1 then inner = inner:gsub("^%s*[^,]*", "", 1):gsub("^%s*,", "", 1) end
    return (inner:match("^%s*(.-)%s*$"))
  end
  for _, admission in ipairs(SCRATCH_SHELL_ADMISSIONS) do
    if entry.via == admission.caller .. " -> " .. admission.callee then
      for _, claimer in ipairs(SCRATCH_CLAIMERS) do
        local code = methods[claimer] and sc_deferred_blanked(methods[claimer]) or ""
        local branches = {}
        if claimer == admission.caller then
          for start in code:gmatch("()%f[%w_]if%f[^%w_]") do
            local condition, open, block, close = code:match("^if%s*(%b())%s*()(%b{})()", start)
            if condition and admission.branch(condition, block) then branches[#branches + 1] = { open, close - 1 } end
          end
        end
        for pattern_index, pattern in ipairs(SC_METHOD_CALL_PATTERNS) do
          for offset, name in code:gmatch(pattern) do
            if name == admission.callee then
              local inside = false
              for _, range in ipairs(branches) do inside = inside or (offset > range[1] and offset < range[2]) end
              if not inside then return false end
              if admission.arguments and not admission.arguments(call_arguments(code, offset, pattern_index)) then
                return false
              end
            end
          end
        end
      end
      return true
    end
  end
  return false
end
-- The shells the claimers start, in files { { path, text } }: { "method: call" }
local function claim_shells(files)
  local found = {}
  local methods = engine_method_bodies(files)
  -- #1862: and in each method they call (bodies_with_callees)
  for _, entry in ipairs(bodies_with_callees(methods, SCRATCH_CLAIMERS)) do
    local admitted = scratch_shell_admitted(methods, entry)
    -- an admitted unixCmd is the asynchronous call with its action:
    -- receiver.unixCmd(action, ...), the action not nil
    local blanked = sc_strings_blanked(entry.body)
    for _, found in ipairs(admitted and sc_selector_calls(entry.body, "unixCmd") or {}) do
      local list = found.form == "dot" and blanked:match("^%s*(%b())", found.after)
      local action = list and list:sub(2, -2):match("^%s*(.-)%s*$") or ""
      if action == "" or action:find("^nil%f[^%w_]") then admitted = false end
    end
    for _, call in ipairs({ "systemCmd", "unixCmd", "unixCmdGetStdOut" }) do
      if #sc_selector_calls(entry.body, call) > 0 and not (call == "unixCmd" and admitted) then
        found[#found + 1] = entry.via .. ": " .. call
      end
    end
    if sc_strings_blanked(entry.body):find("%f[%w_]Pipe%s*[%(%.]") then found[#found + 1] = entry.via .. ": Pipe" end
  end
  return found
end

test("ordinary loads, saves and onset passes claim memory scratch without a shell (#1404)", function()
  local bodies = {}
  local names = { "openLoadSnapshot", "removeLoadSnapshot", "memoryScratchClaim", "memoryScratchRelease",
    "memoryScratchShort", "loadSnapshotBytes", "writeSlot", "analyzeSlot", "measureMemoryScratch" }
  for _, file in ipairs(engine_files()) do
    for _, name in ipairs(names) do bodies[name] = bodies[name] or sc_method_body(file.text, name) end
  end
  for _, name in ipairs(names) do assert_true(bodies[name] ~= nil, "the engine defines " .. name) end
  assert_equal(table.concat(claim_shells(engine_files()), "; "), "", "the claimers start no shell")
  -- #1862: nor does a method one of them calls (a one-line helper), in
  -- its own body or in a function it puts on a clock (a fork, a Routine, a
  -- defer, a sched; the save's work is writeSlot's fork); one a kept
  -- responder calls later is not the claim's
  local planted = claim_shells({ { path = "probe.sc", text = "+ Engine_Strata {\n"
    .. "    writeSlot { this.probeShell; fork({ this.probeForkShell }); Routine({ this.probeRoutineShell }).play;\n"
    .. "        OSCFunc({ this.laterShell }, '/x').oneShot; { this.probeDeferShell }.defer;\n"
    .. "        SystemClock.sched(0, { this.probeSchedShell; nil }) }\n    probeShell { \"true\".unixCmd }\n"
    .. "    probeDeferShell { \"true\".systemCmd }\n    probeSchedShell { \"true\".systemCmd }\n"
    .. "    probeForkShell { \"true\".systemCmd }\n    probeRoutineShell { \"true\".systemCmd }\n"
    .. "    laterShell { \"true\".systemCmd }\n    analyzeSlot { ^this.areaCall(\\probePipe) }\n    probePipe { ^Pipe(\"x\", \"r\") }\n}\n" } })
  assert_equal(table.concat(planted, "; "), "writeSlot -> probeShell: unixCmd; writeSlot -> probeForkShell: systemCmd; "
    .. "writeSlot -> probeRoutineShell: systemCmd; writeSlot -> probeDeferShell: systemCmd; "
    .. "writeSlot -> probeSchedShell: systemCmd; analyzeSlot -> probePipe: Pipe",
    "a helper a claimer calls, in its body, a fork, a Routine, a defer or a sched, or through areaCall, is read; "
    .. "one a kept responder calls is not")
  -- Two asynchronous shells off the ordinary claim's path are admitted,
  -- each only where it is (#1827, #1828): measureMemoryScratch's unixCmd
  -- from memoryScratchClaim's short-folder branch (that claim stages on
  -- storage, ^nil) and removeLongTemps' from writeSlot behind longTempWrite
  -- (a long write's cleanup, after the write). A systemCmd, a
  -- unixCmdGetStdOut or a Pipe there, a unixCmd without its action, the
  -- waiting measurement, a call outside its branch or from another
  -- claimer, and any other helper's unixCmd stay refused (what the rule
  -- does not prove: SCRATCH_SHELL_ADMISSIONS)
  local function admitted_probe(claim, write, measure, remove)
    return table.concat(claim_shells({ { path = "probe.sc", text = "+ Engine_Strata {\n"
      .. "    memoryScratchClaim { arg bytes; " .. claim .. " }\n    writeSlot { " .. write .. " }\n"
      .. "    measureMemoryScratch { " .. (measure or "\"x\".unixCmd({ arg code; this.finishMemoryMeasure(code) }, false)") .. " }\n"
      .. "    removeLongTemps { arg paths, bytes; " .. (remove or "\"rm\".unixCmd({ this.finishTempWrite(paths) }, false)") .. " }\n"
      .. "    probeLongShell { \"true\".unixCmd }\n}\n" } }), "; ")
  end
  local short = "if (memory.notNil and: { memory[\\short] == true }) {\n"
    .. "        if (now >= retryAt) { this.areaCall(\\measureMemoryScratch) };\n        ^nil\n    };\n    ^folder"
  local long = "fork({ if (cleaned.not) { if (this.longTempWrite(synced, frames, rate)) {\n"
    .. "        this.areaCall(\\removeLongTemps, tempPaths, tempBytes) } { this.finishTempWrite(tempPaths) } } })"
  assert_equal(admitted_probe(short, long), "",
    "the short claim's measurement and a long write's child rm are admitted, each in its branch")
  for _, call in ipairs({ "this.measureMemoryScratch", "this.measureMemoryScratch()", "this.measureMemoryScratch(false)",
      "this.areaCall(\\measureMemoryScratch, false)" }) do
    assert_equal(admitted_probe((short:gsub("this%.areaCall%(\\measureMemoryScratch%)", call)), long), "",
      "the short claim's measurement without waiting is admitted: " .. call)
  end
  for _, case in ipairs({
    { admitted_probe((short:gsub("this%.areaCall%(\\measureMemoryScratch%)", "this.measureMemoryScratch(true)")), long),
      "memoryScratchClaim -> measureMemoryScratch: unixCmd", "the waiting measurement, measureMemoryScratch(true)," },
    { admitted_probe((short:gsub("this%.areaCall%(\\measureMemoryScratch%)", "this.areaCall(\\measureMemoryScratch, wait)")),
      long), "memoryScratchClaim -> measureMemoryScratch: unixCmd", "a measurement whose wait is a variable" },
    { admitted_probe(short, long, nil, "\"rm\".unixCmdGetStdOut"), "writeSlot -> removeLongTemps: unixCmdGetStdOut",
      "a synchronous unixCmdGetStdOut in removeLongTemps" },
    { admitted_probe(short, long .. "; \"x\".unixCmdGetStdOut"), "writeSlot: unixCmdGetStdOut",
      "a synchronous unixCmdGetStdOut in a claimer" },
    { admitted_probe(short, long, nil, "\"rm\".unixCmd"), "writeSlot -> removeLongTemps: unixCmd",
      "a unixCmd with no action in removeLongTemps" },
    { admitted_probe(short, long, nil, "\"rm\".unixCmd(nil, false)"), "writeSlot -> removeLongTemps: unixCmd",
      "a unixCmd whose action is nil in removeLongTemps" },
    { admitted_probe(short, long, nil, "\"rm\".systemCmd"), "writeSlot -> removeLongTemps: systemCmd",
      "a systemCmd in removeLongTemps" },
    { admitted_probe(short, long, "^Pipe(\"x\", \"r\")"), "memoryScratchClaim -> measureMemoryScratch: Pipe",
      "a Pipe in measureMemoryScratch" },
    { admitted_probe(short, (long:gsub("tempBytes%) }", "tempBytes); this.probeLongShell }"))),
      "writeSlot -> probeLongShell: unixCmd", "a second unixCmd helper writeSlot calls behind longTempWrite" },
    { admitted_probe("if (memory[\\short] == true) { ^nil }; this.areaCall(\\measureMemoryScratch); ^folder", long),
      "memoryScratchClaim -> measureMemoryScratch: unixCmd", "measureMemoryScratch called outside the short branch" },
    { admitted_probe("if (memory[\\short] == true) { this.areaCall(\\measureMemoryScratch) }; ^folder", long),
      "memoryScratchClaim -> measureMemoryScratch: unixCmd", "a short branch that does not stage on storage (no ^nil)" },
    { admitted_probe(short, long .. "; this.areaCall(\\measureMemoryScratch)"),
      "memoryScratchClaim -> measureMemoryScratch: unixCmd", "another claimer calling measureMemoryScratch" },
    { admitted_probe(short, "this.areaCall(\\removeLongTemps, tempPaths, tempBytes)"),
      "writeSlot -> removeLongTemps: unixCmd", "removeLongTemps called outside longTempWrite's branch" },
  }) do
    assert_equal(case[1], case[2], case[3] .. " is refused")
  end
  local checks = assert(io.open(repo_root .. "/docs/checks.md", "r")); local checks_text = checks:read("*a"); checks:close()
  assert_true(checks_text:find("read one level of called methods", 1, true) ~= nil,
    "docs/checks.md tells the rules' reach: one level of called methods (#1862)")
  assert_true((bodies.openLoadSnapshot or ""):find("this%.memoryScratchClaim%(") ~= nil,
    "openLoadSnapshot asks the memory folder for room first")
  assert_true((bodies.writeSlot or ""):find("this%.memoryScratchClaim%(") ~= nil,
    "writeSlot stages its temporary float files in the memory folder when it has room")
  assert_true((bodies.analyzeSlot or ""):find("this%.memoryScratchClaim%(") ~= nil,
    "analyzeSlot stages its temporary float files in the memory folder when it has room")
  local measure = stubs.strip_sc_comments(bodies.measureMemoryScratch or "")
  assert_true(measure:find("%.unixCmd%(") ~= nil and not measure:find("systemCmd"),
    "the memory folder is checked by an asynchronous shell (unixCmd), never a blocking systemCmd")
end)

-- #1404 review: half of MemAvailable caps the memory folder at each claim,
-- read then (a procfs file, no shell), never once at the start, when
-- scsynth may still be zeroing the slots the buffers area just allocated
test("the memory folder's MemAvailable cap is read at each claim, not at the start (#1404)", function()
  local claim, finish
  for _, file in ipairs(engine_files()) do
    claim = claim or sc_method_body(file.text, "memoryScratchClaim")
    finish = finish or sc_method_body(file.text, "finishMemoryMeasure")
  end
  assert_true(claim ~= nil and finish ~= nil, "the engine defines memoryScratchClaim and finishMemoryMeasure")
  assert_true(stubs.strip_sc_comments(claim or ""):find("this%.readMemAvailableKB") ~= nil,
    "memoryScratchClaim reads MemAvailable at the claim")
  assert_true(not stubs.strip_sc_comments(finish or ""):find("readMemAvailableKB"),
    "finishMemoryMeasure takes no MemAvailable figure (read during alloc, before the slots are counted)")
end)

-- #1404 review: the memory folder is one per user, shared by every engine
-- of that user (two worktrees' engine checks), and instanceTag counts the
-- same in every sclang: the float files carry the pid as snapshots do, and
-- the stale sweep leaves a live process's files alone (a /proc test)
test("temporary float files carry the pid and the stale sweep spares live engines' files (#1404)", function()
  local bodies = {}
  for _, file in ipairs(engine_files()) do
    for _, name in ipairs({ "writeSlot", "analyzeSlot", "deleteStaleFiles", "staleFileOwnerLives" }) do
      bodies[name] = bodies[name] or sc_method_body(file.text, name)
    end
  end
  for _, name in ipairs({ "writeSlot", "analyzeSlot" }) do
    local body = stubs.strip_sc_comments(bodies[name] or "")
    assert_true(body:find('"strata%-buf%%%-%%%-') ~= nil and body:find("thisProcess%.pid") ~= nil,
      name .. " names its temporary files strata-buf<n>-<pid>-...")
  end
  assert_true((bodies.deleteStaleFiles or ""):find("this%.staleFileOwnerLives%(") ~= nil,
    "deleteStaleFiles asks whether a file's engine still runs")
  local owner = stubs.strip_sc_comments(bodies.staleFileOwnerLives or "")
  assert_true(owner:find('"/proc/"') ~= nil and not owner:find("systemCmd") and not owner:find("unixCmd"),
    "staleFileOwnerLives tests /proc/<pid> with a file test, no shell")
end)

-- #1404 review, the minors: the start's shell decides ownership with one
-- lstat (stat without -L); a claim that finds the folder gone or not the
-- one the shell accepted (its marker) switches it off and asks the shell
-- again, asynchronously; a give-up's temporaries stay known and held
-- The stat commands of measureMemoryScratch's script that follow a
-- symlink (-L, --dereference or a prefix of it, which getopt_long takes:
-- --d is enough), and whether it decides the owner and type
-- with an lstat (stat -c %u:%F): { "stat ..." }, decided
local function memory_folder_stats(script)
  local followed = {}
  -- #1863: every stat command's options, up to "--" (not the first stat alone)
  for options in script:gmatch("%f[%w_]stat%f[^%w_]([^;|)\n]*)") do
    for token in options:gmatch("%S+") do
      if token == "--" then break end
      local long = token:match("^(%-%-[%w-]+)") or ""
      if (#long >= 3 and ("--dereference"):sub(1, #long) == long) or token:match("^%-[^-]*L") then
        followed[#followed + 1] = "stat" .. options
        break
      end
    end
  end
  return followed, script:find("stat %-c %%u:%%F") ~= nil
end

test("the memory folder is decided by one lstat, re-accepted when lost, and keeps a give-up's files (#1404)", function()
  local bodies = {}
  local names = { "measureMemoryScratch", "finishMemoryMeasure", "memoryScratchClaim", "memoryScratchLost",
    "writeSlot", "runOnsetPass", "finishOnsetTemps", "finishTempWrite", "memoryScratchOrphan", "reapMemoryOrphans" }
  for _, file in ipairs(engine_files()) do
    for _, name in ipairs(names) do bodies[name] = bodies[name] or sc_method_body(file.text, name) end
  end
  for _, name in ipairs(names) do assert_true(bodies[name] ~= nil, "the engine defines " .. name) end
  local measure = bodies.measureMemoryScratch or ""
  local followed, decided = memory_folder_stats(measure)
  assert_true(decided and not measure:find("%[ %-O \\\"%$d"),
    "the shell decides the folder's owner and type with one lstat (stat -c %u:%F), not -d, -L and -O apart")
  assert_equal(table.concat(followed, " | "), "", "no stat of the script follows a symlink (#1863)")
  -- #1863: every stat is read, not the first that matches: one that
  -- follows a link beside a plain one is refused
  local planted = memory_folder_stats('[ "$(stat -L -c %u:%F -- "$d")" = x ]; [ "$(stat -c %u:%F:%a -- "$d")" = y ]; '
    .. 'stat -Lc %u "$d"; stat --dereference -c %F "$d"; [ "$(stat -f -c %T -- "$d")" = tmpfs ]; [ -L "$d" ]; '
    -- getopt_long takes any unambiguous prefix: --d to --dereferenc are
    -- --dereference (stat has no other --d option); --format and --file-system are not
    .. 'stat --deref -c %u "$d"; stat --d -c %F "$d"; stat --dereferenc -c %a "$d"; stat --format=%u "$d"; '
    .. 'stat --file-system -c %T "$d"')
  assert_equal(#planted, 6, "-L, -Lc, --dereference and each prefix of it are refused; -f, -c alone, --format, "
    .. "--file-system and the shell's [ -L ] are not: " .. table.concat(planted, " | "))
  local finish = stubs.strip_sc_comments(bodies.finishMemoryMeasure or "")
  local typed, swept = finish:find("File%.type%("), finish:find("deleteStaleFiles")
  assert_true(typed ~= nil and swept ~= nil and typed < swept, "the first sweep lstats the folder before it globs it")
  local claim = stubs.strip_sc_comments(bodies.memoryScratchClaim or "")
  assert_true(claim:find("memoryScratchLost") ~= nil and claim:find("%[\\marker%]") ~= nil,
    "a claim checks the shell's marker and switches a lost folder off")
  local lost = stubs.strip_sc_comments(bodies.memoryScratchLost or "")
  assert_true(lost:find("areaCall%(\\measureMemoryScratch") ~= nil and not lost:find("systemCmd"),
    "a lost folder is asked of the asynchronous shell again, never a blocking one")
  assert_true(stubs.strip_sc_comments(bodies.runOnsetPass):find(
    "this.areaCall(\\finishOnsetTemps, tempPaths, claimed, synced, frames, rate)", 1, true) ~= nil,
    "the long onset cleanup receives the original paths, memory claim and fence result")
  for _, name in ipairs({ "writeSlot", "finishOnsetTemps" }) do
    assert_true(stubs.strip_sc_comments(bodies[name] or ""):find("this%.finishTempWrite%(") ~= nil,
      name .. " accounts for its temporary writes after the fence")
  end
  assert_true(stubs.strip_sc_comments(bodies.finishTempWrite):find("this%.memoryScratchOrphan%(") ~= nil,
    "a sync give-up keeps its temporaries known and held")
  assert_true(stubs.strip_sc_comments(claim):find("this%.reapMemoryOrphans") ~= nil,
    "each claim removes a give-up's temporaries the server wrote late")
end)

-- 3.8's tuning table (design §6.2): every frame is worked out by Signal
-- primitives, the one sclang loop a while over the tones' boundaries
test("the tuning table is built with Signal primitives (#131)", function()
  local text
  for _, file in ipairs(engine_files()) do
    if file.path:match("StrataScale%.sc$") then text = file.text end
  end
  assert_true(text ~= nil, "the engine sources hold StrataScale.sc")
  for _, name in ipairs({ "tuningTable", "tuningAllowed", "tuningTableMsg" }) do
    local body = sc_method_body(text or "", name)
    assert_true(body ~= nil, "StrataScale.sc defines " .. name)
    local loops = per_sample_loops(body or "")
    assert_equal(#loops, 0, name .. " runs no function per frame (found " .. table.concat(loops, ", ") .. ")")
  end
  local body = sc_method_body(text or "", "tuningTable") or ""
  assert_true(body:find("while%s*{") ~= nil, "tuningTable walks the boundaries in a while loop")
  assert_true((sc_method_body(text or "", "sendTuningTable") or ""):find("listSendMsg", 1, true) ~= nil,
    "the table goes out as one message (listSendMsg), never Buffer.setn")
end)

-- 3.7's onsets pass (#131): the chunk loop reads each file into a fresh
-- array and works out each hop's energy with C primitives only, so every
-- method of StrataOnsets.sc it calls holds no per-sample iteration, no
-- maxItem or minItem (a function per sample) and no stale read
test("the onsets pass runs no sclang function per sample (#131)", function()
  local text
  for _, file in ipairs(engine_files()) do
    if file.path:match("StrataOnsets%.sc$") then text = file.text end
  end
  assert_true(text ~= nil, "the engine sources hold StrataOnsets.sc")
  local pass = sc_method_body(text or "", "onsetStrengths") or ""
  local condition, loop = pass:match("while%s*(%b{})%s*(%b{})")
  assert_true(loop ~= nil, "onsetStrengths reads its chunks in a while loop")
  local chunk_loop = (condition or "") .. (loop or "")
  assert_true(chunk_loop:find("this%.freshReadArray%(") ~= nil, "each chunk is read into a fresh array")
  assert_true(chunk_loop:find("this%.yieldToCommands%(") ~= nil, "the loop waits through yieldToCommands")
  local function findings(code, name)
    local found = per_sample_loops(code)
    for _, pattern in ipairs({ "maxItem", "minItem" }) do
      if code:find(pattern) then found[#found + 1] = pattern end
    end
    for _, target in ipairs(stale_reads(code)) do found[#found + 1] = "stale readData " .. target end
    assert_equal(#found, 0, name .. " runs no function per sample (found " .. table.concat(found, ", ") .. ")")
  end
  findings(chunk_loop, "onsetStrengths' chunk loop")
  -- every method of the file the loop calls, and every one those call
  local queue, seen, scanned = { chunk_loop }, {}, 0
  while #queue > 0 do
    local code = table.remove(queue)
    for called in code:gmatch("this%.([%a_][%w_]*)") do
      local body = not seen[called] and sc_method_body(text, called)
      if body then
        seen[called] = true
        scanned = scanned + 1
        findings(body, called)
        queue[#queue + 1] = body
      end
    end
  end
  assert_true(seen.hopEnergies, "the loop works out each hop's energy in hopEnergies (scanned " .. scanned .. ")")
  assert_true(seen.onsetChunkStrengths, "... and each hop's strength in onsetChunkStrengths")
end)

-- The engine check's constant test files (#207): writeConstantFrames builds
-- one full chunk before its loop and writes it again and again. Building a
-- chunk per 65536 frames (an index Array of 131072 slots and a Signal each:
-- 220 of them for the waveform area's 300 s file) crashed sclang 3.13 in
-- the save that followed, about 1 run in 16 with 16 running at once. The
-- body of the SC function `var name = { ... };` in text (comments stripped)
local function sc_function_body(text, name)
  local stripped = stubs.strip_sc_comments(text)
  local start = stripped:find("\nvar%s+" .. name .. "%s*=%s*{")
  if not start then return nil end
  return stripped:match("%b{}", start)
end

-- What every while loop in the function body breaks of the rule: its
-- condition compares names and numbers only, and its body holds only
-- `<file>.writeData(<name>)` (a chunk built before the loop) and the `left`
-- decrement, so no call of any kind can build a chunk inside it
local function constant_chunk_loop_findings(body)
  local found, loops, writes = {}, 0, 0
  for condition, loop in (body or ""):gmatch("while%s*(%b{})%s*(%b{})") do
    loops = loops + 1
    if not condition:sub(2, -2):match("^[%s%w_<>=]*$") then
      table.insert(found, "condition " .. condition)
    end
    for statement in loop:sub(2, -2):gmatch("[^;]+") do
      statement = statement:match("^%s*(.-)%s*$")
      if statement:match("^[%a_][%w_]*%.writeData%(%s*[%a_][%w_]*%s*%)$") then
        writes = writes + 1
      elseif statement ~= "" and not statement:match("^left%s*=%s*left%s*%-%s*[%w_]+$") then
        table.insert(found, statement)
      end
    end
  end
  if loops == 0 then table.insert(found, "no while loop") end
  if writes == 0 then table.insert(found, "no loop writes a chunk built before it") end
  return found
end

test("the engine check builds a constant file's chunk once, not per chunk (#207)", function()
  local old = "{ arg file, frames, values;\n    var left = frames;\n    while { left > 0 } {\n"
    .. "        file.writeData(repeating.(left.min(65536) * values.size, values));\n        left = left - 65536;\n    };\n}"
  local fixed = "{ var full = repeating.(n, values), left = frames;\n"
    .. "    while { left >= chunkFrames } { file.writeData(full); left = left - chunkFrames };\n"
    .. "    if (left > 0) { file.writeData(repeating.(left * values.size, values)) };\n}"
  assert_true(#constant_chunk_loop_findings(old) > 0, "caught: a chunk built in the loop")
  for _, built in ipairs({ "Signal.fill(n, { 0 })", "Array.fill(n, 0)", "stereoOf.(a, b)", "periodic.(p, 0, n)",
    "noise.(n, 1)", "values.dup(n)", "values.collect(_.neg)" }) do
    local loop = "{ while { left > 0 } { file.writeData(" .. built .. "); left = left - 65536 } }"
    assert_true(#constant_chunk_loop_findings(loop) > 0, "caught: " .. built .. " in the loop")
  end
  assert_true(#constant_chunk_loop_findings(fixed .. "\nwhile { left > 0 } { file.writeData(noise.(n, 1)) }") > 0,
    "caught: a chunk built in a second while loop")
  assert_true(#constant_chunk_loop_findings("{ while { left > 0 } { file.writeData(full); full = noise.(n, 1) } }") > 0,
    "caught: a chunk built beside the write")
  assert_equal(table.concat(constant_chunk_loop_findings(fixed), ", "), "", "allowed: one chunk built before the loop")
  local file = assert(io.open(repo_root .. "/test/engine_check.scd", "r"))
  local text = file:read("*a")
  file:close()
  local body = sc_function_body(text, "writeConstantFrames")
  assert_true(body ~= nil, "test/engine_check.scd: writeConstantFrames could not be found or parsed "
    .. "(expected `var writeConstantFrames = { ... };` at the start of a line)")
  local findings = constant_chunk_loop_findings(body)
  assert_equal(#findings, 0, "writeConstantFrames' loop builds no chunk (found " .. table.concat(findings, ", ") .. ")")
end)

test("strata.lua never compares a param type with a string", function()
  -- the check catches both quotes and both orders, and nothing else
  local caught = { 'if p.t == "option" then', "if p.t == 'option' then", 'if param.t ~= "number" then',
    'if "option" == p.t then', "if 'control' ~= params:lookup_param(id).t then", 'x = ("trigger" == p.t)' }
  for _, line in ipairs(caught) do
    assert_true(param_type_string_comparison(line), "caught: " .. line)
  end
  local allowed = { "if p.t == params.tOPTION then", 'if p.text == "option" then', 'if "option" == p.text then',
    'if p.type == "option" then', 'local s = "a.t == b"', "if params.tOPTION == p.t then" }
  for _, line in ipairs(allowed) do
    assert_equal(param_type_string_comparison(line), nil, "allowed: " .. line)
  end
  for _, source in ipairs(read_lua_sources()) do
    local found = param_type_string_comparison(source.text)
    assert_equal(found, nil, source.path .. ": param.t is numeric on norns; compare with params.tX")
  end
end)

-- CI's LuaJIT is built without Lua 5.2 compatibility, so these names are nil
-- there even when a local LuaJIT has them (#119). A use passes only with a
-- fallback in the same expression (`table.unpack or unpack`).
local LUAJIT_MISSING_NAMES = {
  "table.unpack", "table.pack", "table.move", "math.type", "math.tointeger",
  "utf8", "string.pack", "string.unpack",
}

local function luajit_missing_name_problems(sources)
  local problems = {}
  for _, source in ipairs(sources) do
    local sanitized = sync_check.sanitize_lua(source.text)
    local line_number = 0
    for line in (sanitized .. "\n"):gmatch("([^\n]*)\n") do
      line_number = line_number + 1
      for _, name in ipairs(LUAJIT_MISSING_NAMES) do
        local pattern = "%f[%w_.]" .. name:gsub("%.", "%%.") .. (name == "utf8" and "%." or "%f[^%w_]")
        local first, last = line:find(pattern)
        if first then
          local fallback = line:sub(last + 1):match("^%s*or%s") or line:sub(1, first - 1):match("%sor%s+$")
          if not fallback then
            table.insert(problems, source.path .. ":" .. line_number .. " uses " .. name .. " with no fallback")
          end
        end
      end
    end
  end
  return problems
end

test("no Lua 5.2+ name that CI's LuaJIT lacks is used without a fallback (#119)", function()
  -- the scanner itself
  local problems = luajit_missing_name_problems({ { path = "x.lua", text = table.concat({
    "local a = table.unpack(t)",
    "local b = table.unpack or unpack",
    "local c = unpack or table.unpack",
    "-- table.pack in a comment",
    'local d = "math.type in a string"',
    "local e = math.type(1) + utf8.char(65)",
    "local f = mytable.unpack(t)",
    "local g = string.pack('i', 1) and string.unpack('i', s)",
  }, "\n") } })
  assert_equal(table.concat(problems, "; "), "x.lua:1 uses table.unpack with no fallback; "
    .. "x.lua:6 uses math.type with no fallback; x.lua:6 uses utf8 with no fallback; "
    .. "x.lua:8 uses string.pack with no fallback; x.lua:8 uses string.unpack with no fallback",
    "bad uses are reported; fallbacks, comments, strings and other tables are not")
  local sources = read_lua_sources()
  local listing = assert(io.popen('cd "' .. repo_root .. '" && find test -name "*.lua" | sort'))
  for path in listing:read("*a"):gmatch("[^\n]+") do
    local file = assert(io.open(repo_root .. "/" .. path, "r"))
    table.insert(sources, { path = path, text = file:read("*a") })
    file:close()
  end
  listing:close()
  problems = luajit_missing_name_problems(sources)
  assert_equal(#problems, 0, table.concat(problems, "; "))
end)

-- Recursive deletes (#134): code runs `rm -r` only at the three guarded
-- sites, each of which checks its path first and passes it after "--":
-- h.remove_tree, the engine check's scratch cleanup and the runner's trap
local GUARDED_RECURSIVE_DELETES = {
  ["test/helpers.lua"] = 'os.execute("rm -rf -- " .. shell_quote(target))',
  ["test/engine_check.scd"] = '("rm -rf -- " ++ scratchRoot.shellQuote).systemCmd;',
  ["test/run_engine_check.sh"] = '[ -d "$work_dir" ] && rm -rf -- "$work_dir" ;;',
  ["tools/factory/device.sh"] = 'rsync -rlpt --delete "$@" -- "$source/" "$target/"',
}

-- An rm with r, R or --recursive in any of its options, before or after its
-- operands (GNU rm reads both), up to "--" or the end of the command (;, &
-- or |); find's -delete, git clean, rsync's --delete, Python's rmtree and
-- sclang's deleteAll (#488)
local function recursive_rm(line)
  for command in line:gmatch("%f[%w]rm(%s+[^;&|\n]*)") do
    for word in command:gmatch("%s+(%S+)") do
      if word == "--" then break end
      if word:match("^%-%-recursive") or (word:match("^%-%a") and word:match("^%-%a*[rR]")) then return true end
    end
  end
  return false
end

local function recursive_delete(line)
  return recursive_rm(line) or line:match("%f[%w]find%s.-%s%-delete%f[^%w]") ~= nil
    or line:match("%f[%w]git%s+clean%f[^%w]") ~= nil or line:match("%f[%w]rsync%s.-%-%-delete") ~= nil
    or line:match("rmtree") ~= nil or line:match("deleteAll") ~= nil
end

test("recursive deletes happen only at the guarded sites", function()
  for _, line in ipairs({ "rm -rf /x", "rm -r dir", "rm -fr dir", 'os.execute("rm -Rf " .. d)', "rm --recursive d",
      "shutil.rmtree(p)", "File.deleteAll(p)",
      -- any flags before the recursive one, and deletes that are not rm (#488)
      "rm -f -r dir", 'rm -v -rf "$dir"', "rm -i -R x", "sudo rm -f --recursive d", 'find "$dir" -delete',
      "git clean -fdx", "rsync -a --delete a/ b/",
      -- GNU rm reads options after its operands too
      'rm "$dir" -rf', 'rm -f "$x" -R', 'os.execute("rm " .. path .. " -r")' }) do
    assert_true(recursive_delete(line), "caught: " .. line)
  end
  for _, line in ipairs({ "rm file.txt", "os.remove(path)", "File.delete(path)", "-- a firm -r flag", "perform -r",
      "rm -f file.txt", "rm -- -r", "apt-get clean", "find . -name x", 'rm "$x" -- -r', 'rm -f "$x"; ls -R',
      'rm "$x" && ls -R', 'rm "$x" | grep -r y' }) do
    assert_true(not recursive_delete(line), "allowed: " .. line)
  end
  local seen = {}
  -- the tracked files present: h.tracked_files leaves out one deleted
  -- without `git rm`, which holds no delete (#2075)
  for _, path in ipairs(h.tracked_files({})) do
    -- this file is skipped: its samples above are what the scan looks for
    if path ~= "test/unit/structure_test.lua" and (path:match("%.lua$") or path:match("%.sc$")
        or path:match("%.scd$") or path:match("%.sh$") or path:match("%.py$") or path:match("%.yml$")
        or path:match("%.in$") or path:match("Dockerfile$")) then
      local file = assert(io.open(repo_root .. "/" .. path, "r"))
      local number = 0
      for line in file:lines() do
        number = number + 1
        local stripped = line:gsub("^%s+", ""):gsub("%s+$", "")
        if recursive_delete(line) and not stripped:match("^%-%-") and not stripped:match("^//") and not stripped:match("^#") then
          local allowed = GUARDED_RECURSIVE_DELETES[path]
          assert_true(allowed ~= nil and line:find(allowed, 1, true) ~= nil,
            path .. ":" .. number .. " deletes recursively outside the guarded sites: " .. stripped)
          seen[path] = true
        end
      end
      file:close()
    end
  end
  for path in pairs(GUARDED_RECURSIVE_DELETES) do assert_true(seen[path], "the guarded delete in " .. path .. " is still there") end
end)

-- The runner stops what sclang started without pgrep, timeout or stdbuf
-- (#152). A fake sclang starts a fake scsynth (a script named scsynth)
-- and then either reports a compile error and waits, so the runner's own
-- stop must reach its child, or kills itself like a crashed sclang,
-- leaving the server orphaned with only the PID file the check writes
-- (scsynth.pid in its work dir) to find it by. The runner runs on a PATH
-- holding only the tools it needs.
local RUNNER_TOOLS = { "dirname", "mktemp", "cp", "mkdir", "uname", "cat", "grep", "sleep", "rm", "ps", "awk", "date" }

-- Whether the process numbered pid is still running after up to `seconds`
-- of waiting for its end, polled every 0.1 s (#673): a signaled process
-- ends a moment after kill returns, and a zombie (ended, not yet reaped:
-- kill -0 still finds it) has ended
local function still_running(pid, seconds)
  if pid == nil or pid:match("^%d+$") == nil then return false end
  local pipe = io.popen("n=0; while kill -0 " .. pid .. " 2>/dev/null; do"
    .. " case $(ps -o stat= -p " .. pid .. " 2>/dev/null) in *Z*) break ;; esac;"
    .. " [ $n -ge " .. math.ceil(seconds * 10) .. " ] && { echo running; exit 0; };"
    .. " sleep 0.1; n=$((n + 1)); done; echo ended")
  local verdict = pipe:read("*l")
  pipe:close()
  return verdict == "running"
end

-- A runner test's folder: bin holds links to RUNNER_TOOLS only, and
-- norns/sc/core stands in for a norns checkout
local function runner_folder(name)
  local shell_quote, root = h.shell_quote, data_root .. "runner-" .. name
  os.execute("mkdir -p " .. shell_quote(root .. "/bin") .. " " .. shell_quote(root .. "/norns/sc/core"))
  local function tool_path(tool)
    local pipe = io.popen("command -v " .. tool)
    local found = pipe:read("*l")
    pipe:close()
    assert_true(found ~= nil and found ~= "", tool .. " is installed")
    return found
  end
  for _, tool in ipairs(RUNNER_TOOLS) do
    os.execute("ln -s " .. shell_quote(tool_path(tool)) .. " " .. shell_quote(root .. "/bin/" .. tool))
  end
  return root
end

-- The runner's command, run from `checkout` on that PATH with the fake
-- sclang at root/sclang, in two parts: the setup, then the runner itself
-- (a command of its own, to run in the background). The setup clears the
-- caller's areas, one-sclang and script settings (one exported while working on an
-- area must not change what the tests see); `environment` holds the run's
-- own assignments; `tmpdir` is its TMPDIR (default root)
local RUNNER_CALLER_SETTINGS = "unset STRATA_ENGINE_CHECK_AREAS STRATA_ENGINE_CHECK_ONE_SCLANG STRATA_ENGINE_CHECK_SCRIPT && "
local function runner_command(root, checkout, environment, timeout, norns_dir, tmpdir)
  local shell_quote = h.shell_quote
  return "cd " .. shell_quote(checkout) .. " && " .. RUNNER_CALLER_SETTINGS,
    environment .. " PATH=" .. shell_quote(root .. "/bin") .. " SCLANG=" .. shell_quote(root .. "/sclang")
    .. " ENGINE_CHECK_TIMEOUT=" .. (timeout or 30) .. " TMPDIR=" .. shell_quote(tmpdir or root)
    .. " STRATA_SC_PORT=57399 /bin/sh test/run_engine_check.sh " .. shell_quote(norns_dir or (root .. "/norns")) .. " 2>&1"
end

-- The lines of a file, {} when there is none
local function file_lines(path)
  local file, lines = io.open(path, "r"), {}
  if not file then return lines end
  for line in file:lines() do lines[#lines + 1] = line end
  file:close()
  return lines
end

-- options.timeout: ENGINE_CHECK_TIMEOUT (30); options.environment: the
-- run's settings (default STRATA_ENGINE_CHECK_ONE_SCLANG=1, every area in
-- one sclang, the path these cases test; "" runs CI's shards)
local function run_runner_without_tools(case, options)
  options = options or {}
  local environment = options.environment or "STRATA_ENGINE_CHECK_ONE_SCLANG=1"
  local shell_quote = h.shell_quote
  local root = runner_folder(case .. (environment == "" and "-shards" or ""))
  -- a script, not a link to sleep: a multi-call coreutils refuses to run
  -- under another name. It sleeps in 1 s steps, so a stopped one leaves
  -- no long sleep behind
  local server = assert(io.open(root .. "/scsynth", "w"))
  server:write("#!/bin/sh\ncount=0\nwhile [ $count -lt 60 ]; do sleep 1; count=$((count + 1)); done\n")
  server:close()
  os.execute("chmod +x " .. shell_quote(root .. "/scsynth"))
  local lines = { "#!/bin/sh", shell_quote(root .. "/scsynth") .. " 60 &", "echo $! > " .. shell_quote(root .. "/fake.pid"),
    "echo $$ > " .. shell_quote(root .. "/sclang.pid"), "echo $$ >> " .. shell_quote(root .. "/starts.txt") }
  if case == "warning" then
    -- a run that passes in every way but one WARNING line (#486); its
    -- server's PID file lets the runner stop it, so the wait for its end
    -- (#673) is short
    lines[#lines + 1] = 'echo $! > "$STRATA_CHECK_TMPDIR/scsynth.pid"'
    lines[#lines + 1] = 'echo "WARNING: Extension overwrites a method"'
    lines[#lines + 1] = 'echo "ENGINE CHECK PASSED"'
  elseif case == "compile-error" then
    lines[#lines + 1] = 'echo "ERROR: syntax error, unexpected"'
    lines[#lines + 1] = "sleep 60"
  elseif case == "hang" or case == "signal" then
    -- a sclang that stops running: its own deadline never posts its FAIL line
    lines[#lines + 1] = 'echo $! > "$STRATA_CHECK_TMPDIR/scsynth.pid"'
    lines[#lines + 1] = "sleep 60"
  else
    lines[#lines + 1] = 'echo $! > "$STRATA_CHECK_TMPDIR/scsynth.pid"'
    lines[#lines + 1] = "kill -KILL $$"
  end
  local sclang = assert(io.open(root .. "/sclang", "w"))
  sclang:write(table.concat(lines, "\n") .. "\n")
  sclang:close()
  os.execute("chmod +x " .. shell_quote(root .. "/sclang"))
  local setup, runner = runner_command(root, repo_root, environment, options.timeout)
  local run = setup .. runner .. "; echo exit=$?"
  local leftover_folders
  if case == "signal" then
    -- the runner in the background; once the fake sclang has its server
    -- going, the runner is sent TERM, the way a caller's timeout would
    run = setup .. "( " .. runner .. " & runner=$!;"
      .. " n=0; while [ ! -s " .. shell_quote(root .. "/fake.pid") .. " ] && [ $n -lt 100 ]; do sleep 0.1; n=$((n+1)); done; sleep 1;"
      .. " kill -TERM $runner; wait $runner; echo exit=$?; sleep 1 )"
  end
  local pipe = io.popen(run)
  local output = pipe:read("*a")
  pipe:close()
  local folders = io.popen("ls " .. shell_quote(root) .. " | grep -c '^strata-engine-run\\.'")
  leftover_folders = tonumber(folders:read("*l")) or 0
  folders:close()
  local pid_file = io.open(root .. "/fake.pid", "r")
  local pid = pid_file and pid_file:read("*l")
  if pid_file then pid_file:close() end
  local alive = still_running(pid, 10)
  if alive then os.execute("kill " .. pid .. " 2>/dev/null") end
  local sclang_file = io.open(root .. "/sclang.pid", "r")
  local sclang_pid = sclang_file and sclang_file:read("*l")
  if sclang_file then sclang_file:close() end
  local sclang_alive = still_running(sclang_pid, 10)
  if sclang_alive then os.execute("kill " .. sclang_pid .. " 2>/dev/null") end
  local starts = #file_lines(root .. "/starts.txt")
  h.remove_tree(root)
  return output, pid, alive, leftover_folders, sclang_alive, starts
end

test("the engine check runner stops sclang's scsynth without pgrep or timeout (#152)", function()
  local output, pid, alive = run_runner_without_tools("compile-error")
  assert_true(pid ~= nil, "the fake sclang started its server: " .. output)
  assert_true(output:find("sclang reported a compile error", 1, true) ~= nil, "the runner stopped sclang: " .. output)
  assert_true(not alive, "the server sclang started is stopped with it")
end)

-- #673: a signaled process ends a moment after kill returns, and stays a
-- zombie (kill -0 still finds it) until its parent or init reaps it, so the
-- runner tests wait for its end, with a bound, and count a zombie as ended
test("the runner tests wait for a process's end and count a zombie as ended (#673)", function()
  local function started(command)
    local pipe = io.popen(command)
    local pid = pipe:read("*l")
    pipe:close()
    assert_true(pid ~= nil and pid:match("^%d+$") ~= nil, "started: " .. command)
    return pid
  end
  local ending = started("sleep 1 > /dev/null 2>&1 & echo $!")
  assert_true(not still_running(ending, 10), "a process that ends a second later is waited for")
  -- sleep 0's parent becomes sleep 6, which never reaps it, so it stays a
  -- zombie (kill -0 finds it) for longer than the 2 s bound: only the
  -- zombie test can call it ended
  local zombie = started("sh -c 'sleep 0 > /dev/null 2>&1 & echo $!; exec sleep 6 > /dev/null 2>&1' &")
  assert_true(not still_running(zombie, 2), "a zombie has ended")
  local running = started("sleep 5 > /dev/null 2>&1 & echo $!")
  assert_true(still_running(running, 0.5), "a process that outlives the bound is still running")
  os.execute("kill " .. running .. " 2>/dev/null")
end)

-- 1 s timeout: without a timeout command the runner's own loop stops it
-- 15 s later
test("the engine check runner tells a hung sclang from a slow check (#131)", function()
  local output, pid, alive = run_runner_without_tools("hang", { timeout = 1 })
  assert_true(pid ~= nil, "the fake sclang started its server: " .. output)
  assert_true(output:find("ENGINE CHECK FAILED: no result within 1 s, and its own deadline never fired: sclang hung", 1, true) ~= nil,
    "the run fails, naming a hang: " .. output)
  assert_true(not alive, "the server is stopped with it: " .. output)
end)

test("the engine check runner stops the scsynth a crashed sclang left behind (#152)", function()
  local output, pid, alive = run_runner_without_tools("crash")
  assert_true(pid ~= nil, "the fake sclang started its server: " .. output)
  assert_true(output:find("ENGINE CHECK FAILED: sclang ended on signal 9", 1, true) ~= nil,
    "the run fails, naming the crash, not a timeout: " .. output)
  assert_true(not alive, "the orphaned server is stopped through its PID file: " .. output)
end)

-- #331: a signal to the runner stops sclang's tree, its server and its folder
test("the engine check runner stops its sclang, scsynth and work folder when it is signaled (#331)", function()
  local output, pid, alive, folders, sclang_alive = run_runner_without_tools("signal")
  assert_true(pid ~= nil, "the fake sclang started its server: " .. output)
  assert_true(output:find("exit=130", 1, true) ~= nil, "the runner exits 130: " .. output)
  assert_true(not alive, "the server is stopped with the runner: " .. output)
  assert_true(not sclang_alive, "the fake sclang is gone too: " .. output)
  assert_equal(folders, 0, "the work folder is removed")
end)

-- #486: any WARNING line fails a run
test("the engine check runner fails a run that printed a WARNING line (#486)", function()
  local output = run_runner_without_tools("warning")
  assert_true(output:find("exit=1", 1, true) ~= nil, "a WARNING fails the run: " .. output)
end)

-- #671: with no areas named the runner runs CI's shards, each in a sclang
-- of its own, one after another, read from the workflow through the 3.13
-- runner's -l; STRATA_ENGINE_CHECK_AREAS runs its areas in one sclang, and
-- STRATA_ENGINE_CHECK_ONE_SCLANG=1 every area in one, as before. The fake
-- sclang records the areas each start was given (calls.txt) and whether two
-- ran at once, and passes, or fails when its areas are `failing`
local workflow_shards = h.workflow_shards

-- A checkout of the runner of its own: the runner, the 3.13 script (or
-- `lister` in its place, for its -l) and the class files a run copies,
-- beside a workflow listing `shards` (none: no list)
local function runner_checkout(name, shards, lister)
  local shell_quote, checkout = h.shell_quote, data_root .. "runner-checkout-" .. name
  os.execute("mkdir -p " .. shell_quote(checkout .. "/test") .. " " .. shell_quote(checkout .. "/.github/workflows"))
  for _, path in ipairs({ "test/run_engine_check.sh", "test/run_engine_check_313.sh", "test/StrataTestNoBoot.sc.in",
      "test/StrataTestTempDir.sc.in", "test/StrataTestNoBootOSX.sc.in" }) do
    os.execute("cp " .. shell_quote(repo_root .. "/" .. path) .. " " .. shell_quote(checkout .. "/" .. path))
  end
  if lister then h.write_text(checkout .. "/test/run_engine_check_313.sh", lister) end
  local lines = { "jobs:", "  engine-shard:", "    strategy:", "      matrix:", "        areas:" }
  for _, shard in ipairs(shards or {}) do lines[#lines + 1] = "          - " .. shard end
  lines[#lines + 1] = "    env:\n      STRATA_ENGINE_CHECK_AREAS: ${{ matrix.areas }}\n"
  h.write_text(checkout .. "/.github/workflows/test.yml", shards and table.concat(lines, "\n") or "jobs:\n  lua:\n    runs-on: ubuntu-24.04\n")
  return checkout
end

-- Runs the runner (from options.checkout, else the repository, with
-- options.environment and TMPDIR options.tmpdir) against a fake sclang: "#!/bin/sh", then
-- options.body(root, quoted), where quoted(file) is root/file shell-quoted.
-- With options.driver the runner runs in the background, its PID in
-- root/runner.pid, while that shell runs ($runner is the PID), then is
-- waited for. Returns the output (ending exit=<status>) and calls.txt's lines.
local function run_fake_runner(name, options)
  local shell_quote = h.shell_quote
  local root = runner_folder(name)
  local function quoted(file) return shell_quote(root .. "/" .. file) end
  h.write_text(root .. "/sclang", "#!/bin/sh\n" .. table.concat(options.body(root, quoted), "\n") .. "\n")
  os.execute("chmod +x " .. quoted("sclang"))
  local setup, runner = runner_command(root, options.checkout or repo_root, options.environment or "", nil, options.norns_dir, options.tmpdir)
  local run = setup .. runner .. "; echo exit=$?"
  if options.driver then
    run = setup .. "( " .. runner .. " & runner=$!; echo $runner > " .. quoted("runner.pid") .. "; "
      .. options.driver .. "; wait $runner; echo exit=$? )"
  end
  local pipe = io.popen(run)
  local output = pipe:read("*a")
  pipe:close()
  local lines = file_lines(root .. "/calls.txt")
  h.remove_tree(root)
  return output, lines
end

test("the engine runner resolves a relative norns checkout before starting sclang (#1257)", function()
  local checkout = runner_checkout("relative-norns")
  os.execute("mkdir -p " .. h.shell_quote(checkout .. "/norns/sc/core"))
  for i, norns_dir in ipairs({ checkout .. "/norns", "./norns", "norns" }) do
    local output = run_fake_runner("norns-path-" .. i, { checkout = checkout, norns_dir = norns_dir,
      environment = "CDPATH=. STRATA_ENGINE_CHECK_AREAS=structure", body = function()
        return { [[core=$(awk '/^ *- .*\/sc\/core$/ { sub(/^ *- /, ""); print }' "$2")]],
          [[if [ -d "$core" ]; then echo "ENGINE CHECK PASSED"; else echo "FAIL missing $core"; exit 1; fi]] }
      end })
    assert_true(output:find("exit=0", 1, true), output)
  end
  h.remove_tree(checkout)
end)

-- #1305: a relative TMPDIR is resolved from the caller's directory, so the
-- sclang started inside the work folder still finds its config, and the
-- folder is removed after the run
test("the engine runner resolves a relative TMPDIR before starting sclang (#1305)", function()
  local checkout = runner_checkout("relative-tmpdir")
  os.execute("mkdir -p " .. h.shell_quote(checkout .. "/tmp"))
  local output = run_fake_runner("relative-tmpdir", { checkout = checkout, tmpdir = "tmp",
    environment = "CDPATH=. STRATA_ENGINE_CHECK_AREAS=structure", body = function()
      return { [[if [ "$1" = -l ] && [ -f "$2" ]; then echo "ENGINE CHECK PASSED"; else echo "FAIL no config at $2"; exit 1; fi]] }
    end })
  assert_true(output:find("exit=0", 1, true), output)
  local listing = io.popen("ls -A " .. h.shell_quote(checkout .. "/tmp"))
  local left = listing:read("*a")
  listing:close()
  h.remove_tree(checkout)
  assert_equal(left, "", "no work folder is left behind: " .. output)
end)

-- The fake sclang records its areas (calls.txt) and whether two ran at
-- once, and passes, or fails when its areas are `failing`
local function run_runner_areas(name, environment, failing, checkout)
  return run_fake_runner(name, { environment = environment, checkout = checkout, body = function(_, quoted)
    return { 'echo "${STRATA_ENGINE_CHECK_AREAS-unset}" >> ' .. quoted("calls.txt"),
      "[ -e " .. quoted("running") .. " ] && echo overlap >> " .. quoted("calls.txt"),
      ": > " .. quoted("running"), "sleep 0.2", "rm -f " .. quoted("running"),
      'if [ "${STRATA_ENGINE_CHECK_AREAS-}" = ' .. h.shell_quote(failing or "no shard fails") .. ' ]; then',
      '  echo "FAIL fake: this shard fails"', "else", '  echo "ENGINE CHECK PASSED"', "fi" }
  end })
end

test("the engine check runner's full run is CI's shards, each in a sclang of its own, one after another (#671)", function()
  local shards = workflow_shards()
  assert_true(#shards >= 2, "the workflow has shards")
  local output, calls = run_runner_areas("shards", "")
  assert_equal(table.concat(calls, "\n"), table.concat(shards, "\n"), "one sclang per shard, in the workflow's order, none at once: " .. output)
  for _, shard in ipairs(shards) do
    assert_true(output:find("\nshard " .. shard .. ": passed in %d+ s\n") ~= nil, "a summary line for " .. shard .. ": " .. output)
  end
  assert_true(output:find("ENGINE CHECK PASSED: " .. #shards .. " of " .. #shards .. " shards\nexit=0\n", 1, true) ~= nil,
    "the run passes, and says so last: " .. output)
end)

test("a failed shard fails the engine check runner's full run, and every shard still runs (#671)", function()
  local shards = workflow_shards()
  local output, calls = run_runner_areas("shard-fails", "", shards[2])
  assert_equal(table.concat(calls, "\n"), table.concat(shards, "\n"), "every shard ran: " .. output)
  assert_true(output:find("\nshard " .. shards[2] .. ": failed in %d+ s %(exit 1%)\n") ~= nil, "the failed shard's line: " .. output)
  assert_true(output:find("\nshard " .. shards[1] .. ": passed in %d+ s\n") ~= nil, "a passed shard's line: " .. output)
  assert_true(output:find("ENGINE CHECK FAILED: 1 of " .. #shards .. " shards failed: " .. shards[2] .. "\nexit=1\n", 1, true) ~= nil,
    "the run fails, naming the shard: " .. output)
end)

test("the engine check runner runs named areas, or every area with STRATA_ENGINE_CHECK_ONE_SCLANG=1, in one sclang (#671)", function()
  local output, calls = run_runner_areas("named", "STRATA_ENGINE_CHECK_AREAS=memory,rings")
  assert_equal(table.concat(calls, "\n"), "memory,rings", "one sclang, with the named areas: " .. output)
  assert_true(output:find("exit=0", 1, true) ~= nil and output:find("shard", 1, true) == nil, "no shards: " .. output)
  output, calls = run_runner_areas("one", "STRATA_ENGINE_CHECK_ONE_SCLANG=1")
  assert_equal(table.concat(calls, "\n"), "unset", "one sclang, with no areas named (every area): " .. output)
  assert_true(output:find("exit=0", 1, true) ~= nil and output:find("shard", 1, true) == nil, "no shards: " .. output)
  output, calls = run_runner_areas("one-bad", "STRATA_ENGINE_CHECK_ONE_SCLANG=yes")
  assert_equal(#calls, 0, "a value other than 1 or empty starts nothing: " .. output)
  assert_true(output:find("STRATA_ENGINE_CHECK_ONE_SCLANG must be 1 or empty, got \"yes\"\nexit=2\n", 1, true) ~= nil,
    "and fails the start: " .. output)
end)

-- 4.0's scene meter (tools/factory/meter.scd) runs under the same runner:
-- the one hook is the script sclang is given
test("the engine runner runs the script STRATA_ENGINE_CHECK_SCRIPT names, and engine_check.scd without it", function()
  local function script_run(name, environment)
    return run_fake_runner(name, { environment = environment, body = function(_, quoted)
      return { 'echo "$3" >> ' .. quoted("calls.txt"), 'echo "ENGINE CHECK PASSED"' }
    end })
  end
  -- the runner names its own scripts by their absolute paths
  local pipe = io.popen("cd " .. h.shell_quote(repo_root) .. " && pwd")
  local repo = pipe:read("*l")
  pipe:close()
  local meter = repo .. "/tools/factory/meter.scd"
  local output, calls = script_run("script-named", "STRATA_ENGINE_CHECK_ONE_SCLANG=1 STRATA_ENGINE_CHECK_SCRIPT=" .. h.shell_quote(meter))
  assert_equal(table.concat(calls, "\n"), meter, "sclang runs the named script: " .. output)
  assert_true(output:find("exit=0", 1, true) ~= nil, output)
  output, calls = script_run("script-default", "STRATA_ENGINE_CHECK_ONE_SCLANG=1")
  assert_equal(table.concat(calls, "\n"), repo .. "/test/engine_check.scd", "the engine check without it: " .. output)
  output, calls = script_run("script-empty", "STRATA_ENGINE_CHECK_ONE_SCLANG=1 STRATA_ENGINE_CHECK_SCRIPT=")
  assert_equal(table.concat(calls, "\n"), repo .. "/test/engine_check.scd", "and when it is empty: " .. output)
end)

test("the engine check runner starts no sclang when it cannot read the workflow's shards (#671)", function()
  local checkout = runner_checkout("no-list")
  local output, calls = run_runner_areas("no-list", "", nil, checkout)
  h.remove_tree(checkout)
  assert_equal(#calls, 0, "no sclang started: " .. output)
  assert_true(output:find("no shard list", 1, true) ~= nil, "the 3.13 runner's reason is shown: " .. output)
  assert_true(output:find("\nENGINE CHECK FAILED: [^\n]*shard[^\n]*\nexit=2\n$") ~= nil, "the run ends on its own failure line: " .. output)
end)

-- #331 for a run in shards: the signal stops the running shard's sclang, its
-- server and its folder, no later shard starts, and the summary says where
test("the engine check runner's run in shards stops its shard's sclang and scsynth when it is signaled (#331, #671)", function()
  local output, pid, alive, folders, sclang_alive, starts = run_runner_without_tools("signal", { environment = "" })
  local shards = workflow_shards()
  assert_true(pid ~= nil, "the fake sclang started its server: " .. output)
  assert_true(output:find("exit=130", 1, true) ~= nil, "the runner exits 130: " .. output)
  assert_true(not alive, "the server is stopped with the runner: " .. output)
  assert_true(not sclang_alive, "the fake sclang is gone too: " .. output)
  assert_equal(folders, 0, "the work folder is removed")
  assert_equal(starts, 1, "no later shard started: " .. output)
  assert_true(output:find("\nshard " .. shards[1] .. ": interrupted after %d+ s\nENGINE CHECK FAILED: interrupted in shard "
    .. shards[1] .. "; " .. (#shards - 1) .. " of " .. #shards .. " shards did not run\nexit=130\n") ~= nil,
    "the summary names the shard the signal stopped: " .. output)
end)

-- A signal between two shards (the parent held still with SIGSTOP by the
-- first shard's sclang until that shard's run has ended) or before the
-- first (while the shard list is read): the summary of what ran, then where
-- the signal came, and nothing more starts (#671)
test("the engine check runner says where a signal came between shards or before the first, after what ran (#671)", function()
  local checkout = runner_checkout("between", { "alpha", "beta,gamma" })
  local output, calls = run_fake_runner("between", { checkout = checkout, body = function(root, quoted)
    return { 'echo "$STRATA_ENGINE_CHECK_AREAS" >> ' .. quoted("calls.txt"),
      "until [ -s " .. quoted("runner.pid") .. " ]; do sleep 0.1; done",
      "kill -STOP $(cat " .. quoted("runner.pid") .. ")", ": > " .. quoted("held"), 'echo "ENGINE CHECK PASSED"' }
  end, driver = "n=0; until [ -e " .. h.shell_quote(data_root .. "runner-between/held") .. " ] && ! ls "
    .. h.shell_quote(data_root .. "runner-between") .. " | grep -q '^strata-engine-run'; do sleep 0.1; n=$((n+1));"
    .. " [ $n -lt 150 ] || break; done; kill -TERM $runner; kill -CONT $runner" })
  h.remove_tree(checkout)
  assert_equal(table.concat(calls, " "), "alpha", "only the first shard started: " .. output)
  assert_true(output:find("\nshard alpha: passed in %d+ s\nENGINE CHECK FAILED: interrupted after shard alpha; 1 of 2 shards did not run\nexit=130\n$") ~= nil,
    "the first shard's line, then where the signal came: " .. output)
  -- before the first: the list's reader is held while the signal comes
  local lister = "#!/bin/sh\n: > " .. h.shell_quote(data_root .. "runner-before/listing") .. "\nsleep 2\necho alpha\necho beta\n"
  checkout = runner_checkout("before", { "alpha", "beta" }, lister)
  output, calls = run_fake_runner("before", { checkout = checkout, body = function(_, quoted)
    return { 'echo "$STRATA_ENGINE_CHECK_AREAS" >> ' .. quoted("calls.txt"), 'echo "ENGINE CHECK PASSED"' }
  end, driver = "n=0; until [ -e " .. h.shell_quote(data_root .. "runner-before/listing") .. " ] || [ $n -ge 50 ]; do sleep 0.1; n=$((n+1)); done;"
    .. " kill -TERM $runner" })
  h.remove_tree(checkout)
  assert_equal(#calls, 0, "no shard started: " .. output)
  assert_true(output:find("ENGINE CHECK FAILED: interrupted before the first shard; 2 of 2 shards did not run\nexit=130\n$") ~= nil,
    "the run says the signal came before any shard: " .. output)
  -- a Ctrl-C reaches the list's reader too, which then fails: the stand-in
  -- signals the run, then exits as one killed by that signal would
  lister = "#!/bin/sh\nuntil [ -s " .. h.shell_quote(data_root .. "runner-killed-lister/runner.pid") .. " ]; do sleep 0.1; done\n"
    .. "kill -TERM $(cat " .. h.shell_quote(data_root .. "runner-killed-lister/runner.pid") .. ")\nexit 143\n"
  checkout = runner_checkout("killed-lister", { "alpha", "beta" }, lister)
  output, calls = run_fake_runner("killed-lister", { checkout = checkout, body = function(_, quoted)
    return { 'echo "$STRATA_ENGINE_CHECK_AREAS" >> ' .. quoted("calls.txt"), 'echo "ENGINE CHECK PASSED"' }
  end, driver = "true" })
  h.remove_tree(checkout)
  assert_equal(#calls, 0, "no shard started: " .. output)
  assert_true(output:find("no shard list", 1, true) == nil
    and output:find("ENGINE CHECK FAILED: interrupted before the first shard, while the shard list was read\nexit=130\n$") ~= nil,
    "a signal that ends the list's reader is an interrupt, not a missing list: " .. output)
end)

-- A crashed shard leaves its server: the run waits, with a bound, for it to
-- end before the next shard starts, so the next one never meets it on the
-- port; one that outlives the bound fails its shard, says so, and no later
-- shard starts (#671's review). The first shard's sclang crashes, leaving a
-- fake scsynth that ends 2 s after TERM ("slow") or ignores it ("stays"); a
-- later sclang records whether that server is still running
local function crashed_shard_run(name, on_term)
  local shell_quote = h.shell_quote
  local checkout = runner_checkout(name, { "alpha", "beta" })
  -- the server: a sh loop in 1 s steps named scsynth (the runner signals
  -- only a scsynth), its PID kept outside the run's folder for the cleanup
  local server, server_pid = data_root .. name .. "-scsynth", data_root .. name .. "-scsynth.pid"
  h.write_text(server, "#!/bin/sh\n" .. on_term .. "\nn=0\nwhile [ $n -lt 30 ]; do sleep 1; n=$((n + 1)); done\n")
  os.execute("chmod +x " .. shell_quote(server))
  local output, calls = run_fake_runner(name, { checkout = checkout, body = function(_, quoted)
    return { 'echo "$STRATA_ENGINE_CHECK_AREAS" >> ' .. quoted("calls.txt"),
      'if [ "$STRATA_ENGINE_CHECK_AREAS" = alpha ]; then',
      "  " .. shell_quote(server) .. " &", "  echo $! > " .. shell_quote(server_pid),
      '  echo $! > "$STRATA_CHECK_TMPDIR/scsynth.pid"', "  kill -KILL $$", "fi",
      "server=$(cat " .. shell_quote(server_pid) .. ")",
      'if kill -0 "$server" 2>/dev/null; then case $(ps -o stat= -p "$server") in *Z*) ;; *) echo "server still running" >> '
        .. quoted("calls.txt") .. " ;; esac; fi",
      'echo "ENGINE CHECK PASSED"' }
  end })
  local pid = h.file_text(server_pid)
  if pid and pid:match("^%d+") then os.execute("kill -KILL " .. pid:match("^%d+") .. " 2>/dev/null") end
  os.remove(server)
  os.remove(server_pid)
  h.remove_tree(checkout)
  return output, calls
end

test("a crashed shard's leftover scsynth is waited for before the next shard starts, and one that stays fails the run (#671)", function()
  local output, calls = crashed_shard_run("slow-server", "trap 'sleep 2; exit 0' TERM")
  assert_equal(table.concat(calls, " "), "alpha beta", "both shards ran, and beta never met alpha's server: " .. output)
  assert_true(output:find("\nshard alpha: failed in %d+ s %(exit 1%)\nshard beta: passed in %d+ s\nENGINE CHECK FAILED: 1 of 2 shards failed: alpha\nexit=1\n$") ~= nil,
    "the crash fails its own shard only: " .. output)
  output, calls = crashed_shard_run("staying-server", "trap '' TERM")
  assert_equal(table.concat(calls, " "), "alpha", "no shard starts after a server that stays: " .. output)
  assert_true(output:find("\nshard alpha: failed in %d+ s %(exit 3: its scsynth was still running 10 s after it was stopped%)\n"
    .. "ENGINE CHECK FAILED: 1 of 2 shards failed: alpha; 1 did not run\nexit=1\n$") ~= nil,
    "its shard says why, and the run fails without the next: " .. output)
end)

-- The 3.13 image runs one sclang a container: its runner makes the shards
-- itself (a container per shard, or every area in one with -1), so the
-- image's check never shards again (#671)
test("the 3.13 image's check runs its container's areas in one sclang (#671)", function()
  local file = assert(io.open(repo_root .. "/test/docker/sc313/check.sh", "r"))
  local check = file:read("*a")
  file:close()
  assert_true(check:find("\nSTRATA_ENGINE_CHECK_ONE_SCLANG=1 SCLANG=/usr/bin/sclang test/run_engine_check.sh /norns", 1, true) ~= nil,
    "check.sh runs the runner with STRATA_ENGINE_CHECK_ONE_SCLANG=1")
end)

-- The 3.13 Docker script (#544, #545): every container carries a memory cap,
-- and a run is classified by what its log holds, not by how sclang ended.
-- Its tests never see the caller's settings: one exported while working on
-- an area (STRATA_ENGINE_CHECK_AREAS=memory) would make a full run one
-- container per run, and the others change the image and the cap
local SC313_CALLER_SETTINGS = "unset STRATA_ENGINE_CHECK_AREAS STRATA_SC313_IMAGE STRATA_SC314_IMAGE STRATA_SC313_MEMORY && "
local function run_313_script(root, arguments, extra_path)
  local shell_quote = h.shell_quote
  local pipe = io.popen("cd " .. shell_quote(repo_root) .. " && " .. SC313_CALLER_SETTINGS .. "PATH=" .. shell_quote(extra_path or "") .. (extra_path and ":" or "")
    .. "$PATH TMPDIR=" .. shell_quote(root) .. " /bin/sh test/run_engine_check_313.sh " .. arguments .. " 2>&1; echo exit=$?")
  local output = pipe:read("*a")
  pipe:close()
  return output
end

test("the 3.13 script's containers carry a memory cap (#544)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc313-cap"
  os.execute("mkdir -p " .. shell_quote(root .. "/bin") .. " " .. shell_quote(root .. "/norns/sc/core") .. " " .. shell_quote(root .. "/logs"))
  local fake = assert(io.open(root .. "/bin/docker", "w"))
  fake:write("#!/bin/sh\ncase \"$1\" in\n  image) exit 1 ;;\n  build) exit 0 ;;\n  run) echo \"$@\" >> " .. shell_quote(root .. "/docker-run.txt")
    .. "; exit 0 ;;\nesac\nexit 0\n")
  fake:close()
  os.execute("chmod +x " .. shell_quote(root .. "/bin/docker"))
  local output = run_313_script(root, "-n 2 -j 4 -o " .. shell_quote(root .. "/logs") .. " " .. shell_quote(root .. "/norns"), root .. "/bin")
  local file = io.open(root .. "/docker-run.txt", "r")
  local runs = file and file:read("*a") or ""
  if file then file:close() end
  local count = 0
  for line in runs:gmatch("[^\n]+") do
    count = count + 1
    assert_true(line:find("%-%-memory=%d+[gGmM]") ~= nil, "docker run carries --memory: " .. line)
    assert_true(line:find("%-%-memory%-swap=%d+[gGmM]") ~= nil, "docker run carries --memory-swap: " .. line)
  end
  -- a full run is one container per shard of the workflow's (#581)
  local shards = #h.workflow_shards()
  assert_equal(count, 2 * shards, "every shard of both runs started a container: " .. output)
  h.remove_tree(root)
end)

-- #581: the 3.13 script's full run is the workflow's shards, each in a
-- container (a fresh sclang) of its own. These tests run a copy of the
-- script in a folder of its own, beside a workflow listing the given shards,
-- the image's sources and a fake docker whose run branch is the given text
local function fake_313_checkout(root, shards, docker_run)
  local shell_quote = h.shell_quote
  os.execute("mkdir -p " .. shell_quote(root .. "/test/docker/sc313") .. " " .. shell_quote(root .. "/test/docker/sc314") .. " "
    .. shell_quote(root .. "/.github/workflows") .. " " .. shell_quote(root .. "/bin") .. " " .. shell_quote(root .. "/norns/sc/core"))
  for _, path in ipairs({ "test/run_engine_check_313.sh", "test/docker/sc313/Dockerfile", "test/docker/sc313/check.sh", "test/docker/sc314/Dockerfile" }) do
    os.execute("cp " .. shell_quote(repo_root .. "/" .. path) .. " " .. shell_quote(root .. "/" .. path))
  end
  local lines = { "jobs:", "  engine-shard:", "    strategy:", "      fail-fast: false", "      matrix:", "        areas:" }
  for _, shard in ipairs(shards) do lines[#lines + 1] = "          - " .. shard end
  lines[#lines + 1] = "    env:\n      STRATA_ENGINE_CHECK_AREAS: ${{ matrix.areas }}\n"
  local workflow = assert(io.open(root .. "/.github/workflows/test.yml", "w"))
  workflow:write(table.concat(lines, "\n"))
  workflow:close()
  local fake = assert(io.open(root .. "/bin/docker", "w"))
  fake:write("#!/bin/sh\ncase \"$1\" in\n  image) exit 1 ;;\n  build) exit 0 ;;\n  run)\n"
    .. "    echo \"areas=${STRATA_ENGINE_CHECK_AREAS-unset} $*\" >> " .. shell_quote(root .. "/docker-run.txt") .. "\n"
    .. docker_run .. "\n    ;;\nesac\nexit 0\n")
  fake:close()
  os.execute("chmod +x " .. shell_quote(root .. "/bin/docker"))
end

-- environment: assignments for the script's own command (the caller's
-- settings are always cleared first)
local function run_fake_313(root, arguments, environment)
  local shell_quote = h.shell_quote
  local pipe = io.popen("cd " .. shell_quote(root) .. " && " .. SC313_CALLER_SETTINGS .. (environment or "")
    .. " PATH=" .. shell_quote(root .. "/bin") .. ":$PATH TMPDIR=" .. shell_quote(root)
    .. " /bin/sh test/run_engine_check_313.sh " .. arguments .. " 2>&1; echo exit=$?")
  local output = pipe:read("*a")
  pipe:close()
  return output
end

local function read_lines(path)
  local file, lines = io.open(path, "r"), {}
  if not file then return lines end
  for line in file:lines() do lines[#lines + 1] = line end
  file:close()
  return lines
end

local function file_exists(path)
  local file = io.open(path, "r")
  if file then file:close() end
  return file ~= nil
end

test("the 3.13 script runs a full run as the workflow's shards, each in a container of its own (#581)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc313-shards"
  -- run 2's second shard crashes; every other shard passes
  fake_313_checkout(root, { "alpha", "beta,gamma", "delta" }, table.concat({
    "    case \"$*\" in",
    "      *-2-beta_gamma\\ *) echo \"ENGINE CHECK FAILED: sclang ended on signal 11 after 9 s; sclang stopped\"; exit 1 ;;",
    "    esac",
    "    echo \"ENGINE CHECK PASSED\"; exit 0",
  }, "\n"))
  local logs = root .. "/logs"
  local output = run_fake_313(root, "-n 2 -j 8 -o " .. shell_quote(logs) .. " " .. shell_quote(root .. "/norns"))
  local runs = read_lines(root .. "/docker-run.txt")
  assert_equal(#runs, 6, "one container per shard of each run: " .. output)
  for run = 1, 2 do
    for _, shard in ipairs({ "alpha", "beta,gamma", "delta" }) do
      local stem = run .. "-" .. shard:gsub(",", "_")
      local found = 0
      for _, line in ipairs(runs) do
        if line:find("%-%-name strata%-sc313%-%d+%-" .. stem:gsub("%-", "%%-") .. " ") and line:find(" -e STRATA_ENGINE_CHECK_AREAS=" .. shard .. " ", 1, true) then
          found = found + 1
        end
      end
      assert_equal(found, 1, "run " .. run .. " runs " .. shard .. " alone in its container: " .. table.concat(runs, "\n"))
      assert_true(file_exists(logs .. "/run-" .. stem .. ".log") and file_exists(logs .. "/run-" .. stem .. ".status"),
        "run-" .. stem .. ".log and .status are written")
    end
  end
  for _, expected in ipairs({ "run 1: passed\n", "run 2: crashed in beta,gamma (sclang ended on signal 11 after 9 s), " .. logs .. "/run-2-beta_gamma.log",
      "passed 1 of 2; failed 0; capped 0 (#544); killed 0; collector failure 0 (#211); crashed 1 (#131)",
      "shards: passed 5 of 6; failed 0; capped 0 (#544); killed 0; collector failure 0 (#211); crashed 1 (#131); missing 0", "exit=1" }) do
    assert_true(output:find(expected, 1, true) ~= nil, "the summary holds \"" .. expected .. "\": " .. output)
  end
  -- -c reads the same folder to the same verdict
  local classified = run_fake_313(root, "-c -n 2 -o " .. shell_quote(logs))
  for _, expected in ipairs({ "run 1: passed\n", "run 2: crashed in beta,gamma (sclang ended on signal 11 after 9 s)", "passed 1 of 2;", "exit=1" }) do
    assert_true(classified:find(expected, 1, true) ~= nil, "-c's summary holds \"" .. expected .. "\": " .. classified)
  end
  h.remove_tree(root)
end)

test("the 3.13 script's -j counts containers, shards of one run and of different runs alike (#581)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc313-parallel"
  -- each fake container notes how many are running as it starts
  local active = shell_quote(root .. "/active")
  fake_313_checkout(root, { "alpha", "beta", "gamma" }, table.concat({
    "    mkdir -p " .. active .. "; : > " .. active .. "/$$",
    "    ls " .. active .. " | wc -l >> " .. shell_quote(root .. "/counts.txt"),
    "    sleep 0.3; rm -f -- " .. active .. "/$$",
    "    echo \"ENGINE CHECK PASSED\"; exit 0",
  }, "\n"))
  -- the log folder is reused: an earlier start's statuses are there already
  os.execute("mkdir -p " .. shell_quote(root .. "/logs"))
  for run = 1, 2 do
    for _, shard in ipairs({ "alpha", "beta", "gamma" }) do
      local old = assert(io.open(root .. "/logs/run-" .. run .. "-" .. shard .. ".status", "w")); old:write("0\n"); old:close()
    end
  end
  local output = run_fake_313(root, "-n 2 -j 2 -o " .. shell_quote(root .. "/logs") .. " " .. shell_quote(root .. "/norns"))
  local counts, most = read_lines(root .. "/counts.txt"), 0
  for _, count in ipairs(counts) do most = math.max(most, tonumber(count)) end
  assert_equal(#counts, 6, "every shard of both runs ran: " .. output)
  assert_equal(most, 2, "never more than -j containers at once, and the pool fills: " .. output)
  assert_true(output:find("passed 2 of 2;", 1, true) ~= nil and output:find("exit=0", 1, true) ~= nil, "both runs passed: " .. output)
  h.remove_tree(root)
end)

test("the 3.13 script's -1 and STRATA_ENGINE_CHECK_AREAS run one container per run, as before (#581)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc313-single"
  fake_313_checkout(root, { "alpha", "beta" }, "    echo \"ENGINE CHECK PASSED\"; exit 0")
  local norns = shell_quote(root .. "/norns")
  local output = run_fake_313(root, "-1 -n 2 -j 2 -o " .. shell_quote(root .. "/one") .. " " .. norns)
  output = output .. run_fake_313(root, "-n 2 -j 2 -o " .. shell_quote(root .. "/named") .. " " .. norns, "STRATA_ENGINE_CHECK_AREAS=beta")
  local runs = read_lines(root .. "/docker-run.txt")
  assert_equal(#runs, 4, "one container per run: " .. output)
  local unset, named = 0, 0
  for _, line in ipairs(runs) do
    assert_true(line:find("%-%-name strata%-sc313%-%d+%-[12] ") ~= nil, "a run's container is named by the run alone: " .. line)
    assert_true(line:find(" -e STRATA_ENGINE_CHECK_AREAS ", 1, true) ~= nil, "the caller's areas pass through: " .. line)
    if line:find("^areas=unset ") then unset = unset + 1 elseif line:find("^areas=beta ") then named = named + 1 end
  end
  assert_equal(unset, 2, "-1 runs every area in one process: " .. output)
  assert_equal(named, 2, "STRATA_ENGINE_CHECK_AREAS runs those areas: " .. output)
  for _, folder in ipairs({ "one", "named" }) do
    for run = 1, 2 do
      assert_true(file_exists(root .. "/" .. folder .. "/run-" .. run .. ".log"), folder .. "/run-" .. run .. ".log is written")
    end
  end
  assert_true(select(2, output:gsub("passed 2 of 2;", "")) == 2, "both invocations passed: " .. output)
  h.remove_tree(root)
end)

test("the Docker runner reclassifies the latest attempt in a reused folder (#1189)", function()
  local root = data_root .. "sc313-current"
  local fake_run = [[
    if [ -n "${FAIL_CHECK:-}" ]; then echo "FAIL current check"; exit 1; fi
    echo "ENGINE CHECK PASSED"; exit 0]]
  fake_313_checkout(root, { "alpha", "beta,gamma" }, fake_run)
  local logs = "-o " .. h.shell_quote(root .. "/logs")
  local function launch(options, env)
    return run_fake_313(root, options .. " " .. logs .. " " .. h.shell_quote(root .. "/norns"), env)
  end
  local function replay(options)
    return run_fake_313(root, "-c " .. (options or "") .. " " .. logs)
  end
  local output = launch("-n 2")
  assert_true(output:find("shards: passed 4 of 4;", 1, true) and output:find("exit=0", 1, true), output)

  output = launch("-1", "FAIL_CHECK=1")
  assert_true(output:find("run 1: failed (FAIL current check)", 1, true) and output:find("exit=1", 1, true), output)
  output = replay("-n 2")
  assert_true(output:find("run 1: failed (FAIL current check)", 1, true) and output:find("exit=1", 1, true), output)
  assert_true(output:find("run 2: incomplete", 1, true) and not output:find("shards: ", 1, true), output)

  -- A different shard matrix reuses both layouts' logs.
  fake_313_checkout(root, { "alpha" }, fake_run)
  output = launch("")
  assert_true(output:find("shards: passed 1 of 1;", 1, true) and output:find("exit=0", 1, true), output)
  output = replay()
  assert_true(output:find("shards: passed 1 of 1;", 1, true) and output:find("exit=0", 1, true), output)

  -- A failed start has no new container log. Earlier passes remain on disk.
  output = run_fake_313(root, "-1 " .. logs .. " " .. h.shell_quote(root .. "/missing-norns"))
  assert_true(output:find("exit=2", 1, true), output)
  output = replay()
  assert_true(output:find("run 1: incomplete", 1, true) and output:find("exit=1", 1, true), output)
  h.remove_tree(root)
end)

test("the Docker runner keeps the completed shards of an interrupted attempt (#1189)", function()
  local root = data_root .. "sc313-interrupted-results"
  local fake_run = [[
    if [ -z "${INTERRUPT_CHECK:-}" ]; then exit 0; fi
    case "$*" in
      *STRATA_ENGINE_CHECK_AREAS=alpha*) echo gr"ey count error"; exit 1 ;;
      *STRATA_ENGINE_CHECK_AREAS=beta*)
        while [ "$1" != --name ]; do shift; done
        runner=${2#strata-sc313-}
        kill -TERM "${runner%%-*}"
        exit 1 ;;
    esac]]
  fake_313_checkout(root, { "alpha", "beta", "gamma" }, fake_run)
  local logs = "-o " .. h.shell_quote(root .. "/logs")
  local launch = logs .. " " .. h.shell_quote(root .. "/norns")
  local output = run_fake_313(root, launch)
  assert_true(output:find("shards: passed 3 of 3;", 1, true) and output:find("exit=0", 1, true), output)
  output = run_fake_313(root, launch, "INTERRUPT_CHECK=1")
  assert_true(output:find("exit=130", 1, true), output)
  output = run_fake_313(root, "-c " .. logs)
  assert_true(output:find("run 1: incomplete", 1, true) and output:find("collector failure in alpha", 1, true)
    and output:find("shards: passed 0 of 3;", 1, true) and output:find("collector failure 1 (#211)", 1, true)
    and output:find("exit=1", 1, true), output)
  h.remove_tree(root)
end)

test("the Docker runner refuses a second writer to the same output folder (#1189)", function()
  local root = data_root .. "sc313-overlapping"
  -- Start another runner through the normal CLI while the outer container is live.
  fake_313_checkout(root, { "alpha" }, [[
    if [ -n "${INNER:-}" ]; then echo "FAIL overlapping run"; exit 1; fi
    INNER=1 /bin/sh test/run_engine_check_313.sh -1 -o logs norns > inner.txt 2>&1
    echo "exit=$?" >> inner.txt
    exit 0]])
  local output = run_fake_313(root, "-o logs norns")
  assert_true(output:find("exit=0", 1, true), output)
  local inner = h.file_text(root .. "/inner.txt")
  assert_true(inner:find("exit=2", 1, true) and inner:find("logs", 1, true), inner)
  assert_equal(#read_lines(root .. "/docker-run.txt"), 1, "only the first writer starts a container")
  output = run_fake_313(root, "-c -o logs")
  assert_true(output:find("shards: passed 1 of 1;", 1, true) and output:find("exit=0", 1, true), output)
  h.remove_tree(root)
end)

test("the 3.13 script reads its shards from the workflow at each start, and refuses a list it cannot read (#581)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc313-list"
  fake_313_checkout(root, { "alpha", "beta,gamma" }, "    exit 0")
  assert_equal(run_fake_313(root, "-l"), "alpha\nbeta,gamma\nexit=0\n", "-l prints this checkout's shards")
  -- a workflow with no shard list, or an item it cannot read, starts nothing
  for _, shards in ipairs({ {}, { "alpha", "'beta,gamma'" } }) do
    h.remove_tree(root)
    fake_313_checkout(root, shards, "    exit 0")
    local listed = run_fake_313(root, "-l")
    assert_true(listed:find("exit=2", 1, true) ~= nil and listed:find(".github/workflows/test.yml", 1, true) ~= nil,
      "-l refuses, naming the workflow: " .. listed)
    local output = run_fake_313(root, "-n 1 -o " .. shell_quote(root .. "/logs") .. " " .. shell_quote(root .. "/norns"))
    assert_true(output:find("exit=2", 1, true) ~= nil, "a run refuses: " .. output)
    assert_true(not file_exists(root .. "/docker-run.txt"), "no container starts: " .. output)
  end
  h.remove_tree(root)
end)

-- #1039: -s picks the SuperCollider the containers run, 3.13 (the default,
-- CI's) or 3.14 (the 3.14.1 image); every other option works the same
test("the Docker script refuses a SuperCollider version it has no image for (#1039)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc314-refuse"
  fake_313_checkout(root, { "alpha", "beta,gamma" }, "    exit 0")
  for _, arguments in ipairs({ "-s 3.12 -l", "-s 3.14.1 -l", "-s '' -l",
      "-s 4.0 -n 1 -o " .. shell_quote(root .. "/logs") .. " " .. shell_quote(root .. "/norns") }) do
    local output = run_fake_313(root, arguments)
    assert_true(output:find("exit=2\n", 1, true) ~= nil, arguments .. " is refused: " .. output)
    assert_true(output:find("usage: ", 1, true) ~= nil and output:find("[-s version]", 1, true) ~= nil,
      arguments .. " prints the usage line: " .. output)
    assert_true(output:find("alpha", 1, true) == nil, arguments .. " lists no shard: " .. output)
  end
  assert_true(not file_exists(root .. "/docker-run.txt"), "no container starts")
  h.remove_tree(root)
end)

test("the Docker script's -l prints the same shards under either SuperCollider (#1039)", function()
  local root = data_root .. "sc314-list"
  fake_313_checkout(root, { "alpha", "beta,gamma" }, "    exit 0")
  for _, arguments in ipairs({ "-l", "-s 3.13 -l", "-s 3.14 -l", "-l -s 3.14" }) do
    assert_equal(run_fake_313(root, arguments), "alpha\nbeta,gamma\nexit=0\n", arguments .. " prints this checkout's shards")
  end
  h.remove_tree(root)
end)

test("the Docker script's -s picks the image, its sources, its containers' names and its logs' version line (#1039)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc314-image"
  fake_313_checkout(root, { "alpha", "beta,gamma" }, "    echo \"ENGINE CHECK PASSED\"; exit 0")
  -- this fake docker also notes each build: its image, its Dockerfile and its context
  local fake = assert(io.open(root .. "/bin/docker", "w"))
  fake:write("#!/bin/sh\ncase \"$1\" in\n  image) exit 1 ;;\n  build) echo \"$*\" >> " .. shell_quote(root .. "/docker-build.txt") .. "; exit 0 ;;\n"
    .. "  run) echo \"$*\" >> " .. shell_quote(root .. "/docker-run.txt") .. "; echo \"ENGINE CHECK PASSED\"; exit 0 ;;\nesac\nexit 0\n")
  fake:close()
  local norns = shell_quote(root .. "/norns")
  local cases = {
    { arguments = "", folder = "default", version = "3.13.0 (option -s 3.13,", image = "strata-sc313", dockerfile = "/test/docker/sc313/Dockerfile", context = "/test/docker/sc313" },
    { arguments = "-s 3.13", folder = "313", version = "3.13.0 (option -s 3.13,", image = "strata-sc313", dockerfile = "/test/docker/sc313/Dockerfile", context = "/test/docker/sc313" },
    { arguments = "-s 3.14", folder = "314", version = "3.14.1 (option -s 3.14,", image = "strata-sc314", dockerfile = "/test/docker/sc314/Dockerfile", context = "/test/docker" },
  }
  for _, case in ipairs(cases) do
    os.remove(root .. "/docker-run.txt"); os.remove(root .. "/docker-build.txt")
    local logs = root .. "/" .. case.folder
    local output = run_fake_313(root, case.arguments .. " -o " .. shell_quote(logs) .. " " .. norns)
    assert_true(output:find("passed 1 of 1;", 1, true) ~= nil and output:find("exit=0", 1, true) ~= nil, case.folder .. ": the run passed: " .. output)
    local builds = read_lines(root .. "/docker-build.txt")
    assert_equal(#builds, 1, case.folder .. ": one build: " .. output)
    assert_true((builds[1] or ""):find(" -t " .. case.image .. " ", 1, true) ~= nil, case.folder .. ": builds " .. case.image .. ": " .. (builds[1] or ""))
    assert_true((builds[1] or ""):find(" -f " .. root .. case.dockerfile .. " ", 1, true) ~= nil, case.folder .. ": from " .. case.dockerfile .. ": " .. (builds[1] or ""))
    assert_true((builds[1] or ""):sub(-#(root .. case.context) - 1) == " " .. root .. case.context, case.folder .. ": in the context " .. case.context .. ": " .. (builds[1] or ""))
    local runs = read_lines(root .. "/docker-run.txt")
    assert_equal(#runs, 2, case.folder .. ": a container a shard: " .. output)
    for _, line in ipairs(runs) do
      assert_true(line:sub(-#case.image - 7) == " " .. case.image .. " check", case.folder .. ": runs " .. case.image .. ": " .. line)
      assert_true(line:find("%-%-name " .. case.image:gsub("%-", "%%-") .. "%-%d+%-1%-") ~= nil, case.folder .. ": the container's name: " .. line)
    end
    for _, stem in ipairs({ "1-alpha", "1-beta_gamma" }) do
      local lines = read_lines(logs .. "/run-" .. stem .. ".log")
      assert_equal(lines[1], "strata engine check on SuperCollider " .. case.version .. " image " .. case.image .. ")", case.folder .. ": run-" .. stem .. ".log names its version first")
    end
  end
  -- a default log folder is named by its version
  for _, case in ipairs({ { arguments = "", prefix = "strata%-sc313%-logs%." }, { arguments = "-s 3.14", prefix = "strata%-sc314%-logs%." } }) do
    local output = run_fake_313(root, case.arguments .. " " .. norns)
    assert_true(output:match("logs: " .. (root:gsub("%p", "%%%0")) .. "/" .. case.prefix) ~= nil, "the default log folder: " .. output)
  end
  h.remove_tree(root)
end)

test("the 3.13 script classifies a sharded run by its worst shard, naming it (#581)", function()
  local shell_quote, checkout = h.shell_quote, data_root .. "sc313-classify-shards"
  fake_313_checkout(checkout, { "alpha", "beta,gamma" }, "    exit 0")
  local root = checkout .. "/logs"
  os.execute("mkdir -p " .. shell_quote(root))
  local crash = "ENGINE CHECK FAILED: sclang ended on signal 11 after 9 s; sclang stopped\n"
  local fixtures = {
    -- every shard passed
    ["1-alpha"] = { 0, "ENGINE CHECK PASSED\nstrata container seconds: 40\n" },
    ["1-beta_gamma"] = { 0, "ENGINE CHECK PASSED\nstrata container seconds: 60\n" },
    -- one shard crashed
    ["2-alpha"] = { 0, "ENGINE CHECK PASSED\nstrata container seconds: 41\n" },
    ["2-beta_gamma"] = { 1, crash .. "strata container seconds: 120\n" },
    -- a failed check outranks a crash in another shard; both are named
    ["3-alpha"] = { 1, "FAIL alpha: a check\n" .. crash },
    ["3-beta_gamma"] = { 1, crash },
  }
  for stem, fixture in pairs(fixtures) do
    local log = assert(io.open(root .. "/run-" .. stem .. ".log", "w")); log:write(fixture[2]); log:close()
    local status = assert(io.open(root .. "/run-" .. stem .. ".status", "w")); status:write(fixture[1] .. "\n"); status:close()
  end
  -- run 4 is a run in one process, in the same folder
  local log = assert(io.open(root .. "/run-4.log", "w")); log:write("ENGINE CHECK PASSED\n"); log:close()
  local status = assert(io.open(root .. "/run-4.status", "w")); status:write("0\n"); status:close()
  local output = run_fake_313(checkout, "-c -n 4 -o " .. shell_quote(root))
  for _, expected in ipairs({ "run 1: passed\n", "run 2: crashed in beta,gamma (sclang ended on signal 11 after 9 s), " .. root .. "/run-2-beta_gamma.log",
      "run 3: failed in alpha (FAIL alpha: a check), " .. root .. "/run-3-alpha.log",
      "  and crashed in beta,gamma (sclang ended on signal 11 after 9 s), " .. root .. "/run-3-beta_gamma.log", "run 4: passed\n",
      "slowest shard: beta,gamma in run 2, 120 s",
      "passed 2 of 4; failed 1; capped 0 (#544); killed 0; collector failure 0 (#211); crashed 1 (#131)",
      -- run 3's crash hides behind its failure in the run counts, never in the shard counts
      "shards: passed 3 of 6; failed 1; capped 0 (#544); killed 0; collector failure 0 (#211); crashed 2 (#131); missing 0", "exit=1" }) do
    assert_true(output:find(expected, 1, true) ~= nil, "the summary holds \"" .. expected .. "\": " .. output)
  end
  h.remove_tree(checkout)
end)

-- Writes run-<stem>.log and .status in folder for each { stem, status, log }
local function write_shard_fixtures(folder, fixtures)
  os.execute("mkdir -p " .. h.shell_quote(folder))
  for _, fixture in ipairs(fixtures) do
    local log = assert(io.open(folder .. "/run-" .. fixture[1] .. ".log", "w")); log:write(fixture[3]); log:close()
    local status = assert(io.open(folder .. "/run-" .. fixture[1] .. ".status", "w")); status:write(fixture[2] .. "\n"); status:close()
  end
end

test("the Docker runner flags overlapping layouts in unmarked logs (#1189)", function()
  local root = data_root .. "sc313-legacy-reuse"
  fake_313_checkout(root, { "alpha" }, "exit 0")
  write_shard_fixtures(root .. "/logs", {
    { "1-alpha", 0, "ENGINE CHECK PASSED" }, { "1", 1, "FAIL single" },
    { "2-alpha", 0, "ENGINE CHECK PASSED" }, { "3", 0, "ENGINE CHECK PASSED" },
  })
  local output = run_fake_313(root, "-c -n 3 -o logs")
  assert_true(output:find("run 1: incomplete", 1, true) and output:find("both", 1, true), output)
  assert_true(output:find("passed 2 of 3;", 1, true) and output:find("exit=1", 1, true), output)
  h.remove_tree(root)
end)

test("the Docker runner resolves relative checkouts and log folders with CDPATH set (#1257)", function()
  local root = data_root .. "sc313-cdpath"
  local mount = h.shell_quote(root .. "/norns:/norns:ro")
  fake_313_checkout(root, { "structure" }, '    for arg do [ "$arg" != ' .. mount .. ' ] || exit 0; done; exit 1')
  local output = run_fake_313(root, "-o logs norns", "CDPATH=.")
  assert_true(output:find("exit=0\n", 1, true), output)
  local replay = run_fake_313(root, "-c -o logs", "CDPATH=.")
  assert_true(replay:find("run 1: passed\n", 1, true) and replay:find("exit=0\n", 1, true), replay)
  h.remove_tree(root)
end)

test("the 3.13 script's -n and -j require positive decimal counts (#1084)", function()
  local root = data_root .. "sc313-counts"
  write_shard_fixtures(root, {{1, 0, "ENGINE CHECK PASSED\n"}})
  local classify = "-c -o " .. h.shell_quote(root) .. " "
  local passed = run_313_script(root, classify .. "-n 01 -j 08")
  assert_true(passed:find("run 1: passed", 1, true) and passed:find("exit=0\n", 1, true),
    "positive counts may have leading zeros: " .. passed)
  for _, option in ipairs({"-n", "-j"}) do
    for _, count in ipairs({"0", "00", "000", "0x1", "1x", ""}) do
      local output = run_313_script(root, classify .. option .. " " .. h.shell_quote(count))
      assert_true(output:find("exit=2\n", 1, true) ~= nil, option .. " should reject '" .. count .. "': " .. output)
    end
  end
  h.remove_tree(root)
end)

test("the 3.13 script's -c reads a run's shards in the workflow's order, then any it no longer lists by name (#581)", function()
  local shell_quote, checkout = h.shell_quote, data_root .. "sc313-order"
  -- the workflow's order is not the file names' order
  fake_313_checkout(checkout, { "zeta", "alpha" }, "    exit 0")
  local root = checkout .. "/logs"
  local crash = "ENGINE CHECK FAILED: sclang ended on signal 11 after 9 s; sclang stopped\nstrata container seconds: 50\n"
  write_shard_fixtures(root, { { "1-alpha", 1, crash }, { "1-beta", 1, crash }, { "1-zeta", 1, crash } })
  local output = run_fake_313(checkout, "-c -n 1 -o " .. shell_quote(root))
  local expected = "run 1: crashed in zeta (sclang ended on signal 11 after 9 s), " .. root .. "/run-1-zeta.log\n"
    .. "  and crashed in alpha (sclang ended on signal 11 after 9 s), " .. root .. "/run-1-alpha.log\n"
    .. "  and crashed in beta (sclang ended on signal 11 after 9 s), " .. root .. "/run-1-beta.log\n"
    .. "slowest shard: zeta in run 1, 50 s\n"
  assert_true(output:find(expected, 1, true) ~= nil, "a tie goes to the workflow's first shard, an unlisted one comes last: " .. output)
  h.remove_tree(checkout)
end)

test("the 3.13 script's -c reports a run missing some of the workflow's shards as incomplete, counting each grouped shard once (#581, #1083)", function()
  local shell_quote, checkout = h.shell_quote, data_root .. "sc313-incomplete"
  fake_313_checkout(checkout, { "zeta", "alpha", "buffers,loops,types" }, "    exit 0")
  local root = checkout .. "/logs"
  local passed = "ENGINE CHECK PASSED\n"
  write_shard_fixtures(root, {
    -- run 1 is whole; run 2 has alpha alone, and it passed; run 3 lacks the grouped shard and its zeta crashed
    { "1-zeta", 0, passed }, { "1-alpha", 0, passed }, { "1-buffers_loops_types", 0, passed }, { "2-alpha", 0, passed },
    { "3-zeta", 1, "ENGINE CHECK FAILED: sclang ended on signal 11 after 9 s; sclang stopped\n" }, { "3-alpha", 0, passed },
    -- run 4 has its single-process log
    { "4", 0, passed },
  })
  local output = run_fake_313(checkout, "-c -n 4 -o " .. shell_quote(root))
  for _, expected in ipairs({ "run 1: passed\n", "run 2: incomplete (no log for zeta,buffers,loops,types)\n", "run 3: incomplete (no log for buffers,loops,types)\n",
      "  and crashed in zeta (sclang ended on signal 11 after 9 s), " .. root .. "/run-3-zeta.log", "run 4: passed\n",
      "passed 2 of 4; failed 0; capped 0 (#544); killed 0; collector failure 0 (#211); crashed 0 (#131); incomplete 2",
      "shards: passed 5 of 9; failed 0; capped 0 (#544); killed 0; collector failure 0 (#211); crashed 1 (#131); missing 3", "exit=1" }) do
    assert_true(output:find(expected, 1, true) ~= nil, "the summary holds \"" .. expected .. "\": " .. output)
  end
  h.remove_tree(checkout)
end)

test("the 3.13 script's -c reports a missing single-run log as incomplete (#1085)", function()
  local root = data_root .. "sc313-missing-log"
  write_shard_fixtures(root, { { "1", 0, "ENGINE CHECK PASSED\n" } })
  local arguments = "-c -n 1 -o " .. h.shell_quote(root)
  local control = run_313_script(root, arguments)
  assert_true(control:find("run 1: passed\n", 1, true) ~= nil and control:find("exit=0", 1, true) ~= nil, control)

  assert(os.remove(root .. "/run-1.log"))
  local output = run_313_script(root, arguments)
  assert_true(output:find("run 1: incomplete", 1, true) ~= nil and output:find("run-1.log", 1, true) ~= nil, output)
  assert_true(output:find("passed 0 of 1;", 1, true) ~= nil and output:find("incomplete 1\n", 1, true) ~= nil, output)
  assert_true(output:find("exit=1", 1, true) ~= nil, output)
  h.remove_tree(root)
end)

-- #1299: -c with no -n classifies every run the folder holds: the runs its
-- current-run record names, or in an older folder with no record every run
-- with a run-<i> log or status of either layout; an explicit -n larger
-- than the record still reports the runs past it as incomplete
test("the 3.13 script's -c without -n classifies every recorded or present run (#1299)", function()
  local root = data_root .. "sc313-replay-count"
  local recorded = root .. "/recorded"
  write_shard_fixtures(recorded, { { 1, 0, "ok a\nENGINE CHECK PASSED\n" }, { 2, 1, "FAIL voices: a regression\n" } })
  h.write_text(recorded .. "/current-run", "2 attempt-1\n")
  local output = run_313_script(root, "-c -o " .. h.shell_quote(recorded))
  assert_true(output:find("run 2: failed (FAIL voices: a regression)", 1, true) and output:find("passed 1 of 2;", 1, true)
    and output:find("exit=1\n", 1, true), "the record's two runs are classified: " .. output)
  output = run_313_script(root, "-c -n 3 -o " .. h.shell_quote(recorded))
  assert_true(output:find("run 3: incomplete", 1, true) and output:find("passed 1 of 3;", 1, true)
    and output:find("exit=1\n", 1, true), "an -n past the record reports the extra run incomplete: " .. output)
  -- a legacy folder: run 2 failed and run 3 has only its status
  local legacy = root .. "/legacy"
  write_shard_fixtures(legacy, { { 1, 0, "ENGINE CHECK PASSED\n" }, { 2, 1, "FAIL voices: a regression\n" } })
  h.write_text(legacy .. "/run-3.status", "0\n")
  output = run_313_script(root, "-c -o " .. h.shell_quote(legacy))
  assert_true(output:find("run 2: failed (FAIL voices: a regression)", 1, true) and output:find("run 3: incomplete", 1, true)
    and output:find("passed 1 of 3;", 1, true) and output:find("exit=1\n", 1, true), "every present run is classified: " .. output)
  -- a legacy folder of shard logs: run 2's only shard failed
  local checkout = root .. "/checkout"
  fake_313_checkout(checkout, { "alpha" }, "    exit 0")
  write_shard_fixtures(checkout .. "/logs", { { "1-alpha", 0, "ENGINE CHECK PASSED\n" }, { "2-alpha", 1, "FAIL alpha: a regression\n" } })
  output = run_fake_313(checkout, "-c -o logs")
  assert_true(output:find("run 2: failed in alpha (FAIL alpha: a regression)", 1, true) and output:find("passed 1 of 2;", 1, true)
    and output:find("exit=1\n", 1, true), "every present sharded run is classified: " .. output)
  h.remove_tree(root)
end)

test("the 3.13 script classifies a run by its log (#545, #544)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc313-classify"
  os.execute("mkdir -p " .. shell_quote(root))
  -- the collector's own line (sclang spells it with an e; split here for the US spelling check)
  local COUNT_ERROR = "gr" .. "ey count error"
  local fixtures = {
    -- a FAIL line makes it failed, whatever ended it
    { status = 1, log = "ok a check\nFAIL waveform: a 300 s load\nENGINE CHECK FAILED: sclang ended on signal 9 after 752 s; sclang stopped\n" },
    -- a signal after count errors: the collector failure (#211)
    -- (the lines are as sclang 3.13 printed them in a real run: bare, and inside its exception report)
    { status = 1, log = COUNT_ERROR .. "\n" .. COUNT_ERROR .. "\ncaught exception '" .. COUNT_ERROR .. "\n' in primitive in method Meta_Thread:primitiveErrorString\nENGINE CHECK FAILED: sclang ended on signal 11 after 300 s; sclang stopped\n" },
    -- a bare signal: #131
    { status = 1, log = "ok a check\nENGINE CHECK FAILED: sclang ended on signal 6 after 90 s; sclang stopped\n" },
    -- the memory cap's kill, with count errors: still the collector failure (#687)
    { status = 1, log = COUNT_ERROR .. "\nENGINE CHECK FAILED: sclang ended on signal 9 after 400 s; sclang stopped\nstrata cgroup oom_kill: 3\n" },
    -- ERROR and an invariant line are failures too
    { status = 1, log = "ERROR: something\nENGINE CHECK FAILED: sclang ended on signal 9 after 4 s; sclang stopped\n" },
    { status = 0, log = "ENGINE CHECK PASSED\nstrata cgroup oom_kill: 0\n" },
    -- exit 137 with no cap kill: stopped from outside, not capped
    { status = 137, log = "ok a check\nstrata cgroup oom_kill: 0\n" },
    -- a count error inside sclang's exception report alone still marks the collector
    { status = 1, log = "caught exception '" .. COUNT_ERROR .. "\n' in primitive\nENGINE CHECK FAILED: sclang ended on signal 6 after 9 s; sclang stopped\n" },
  }
  for index, fixture in ipairs(fixtures) do
    local log = assert(io.open(root .. "/run-" .. index .. ".log", "w")); log:write(fixture.log); log:close()
    local status = assert(io.open(root .. "/run-" .. index .. ".status", "w")); status:write(fixture.status .. "\n"); status:close()
  end
  -- classifying alone makes no folder: -c without -o is refused
  local refused = run_313_script(root, "-c -n 1")
  assert_true(refused:find("-c needs -o", 1, true) ~= nil and refused:find("exit=2", 1, true) ~= nil, "-c without -o is refused: " .. refused)
  local listing = io.popen("ls " .. shell_quote(root))
  local made = {}
  for name in listing:lines() do if name:match("^strata%-sc313%-logs") then made[#made + 1] = name end end
  listing:close()
  assert_equal(#made, 0, "no log folder is made when only classifying")
  local output = run_313_script(root, "-c -n " .. #fixtures .. " -o " .. shell_quote(root))
  for _, expected in ipairs({ "run 1: failed (FAIL waveform", "run 2: collector failure (#211", "run 3: crashed (sclang ended on signal 6",
      "run 4: collector failure (#211; count errors; the memory cap killed a process (#544)", "run 5: failed (ERROR: something", "run 6: passed", "run 7: killed (exit 137", "run 8: collector failure (#211", "exit=1" }) do
    assert_true(output:find(expected, 1, true) ~= nil, "the summary holds \"" .. expected .. "\": " .. output)
  end
  assert_true(output:find("passed 1 of 8; failed 2; capped 0 (#544); killed 1; collector failure 3 (#211); crashed 1 (#131)", 1, true) ~= nil,
    "the counts: " .. output)
  -- a cap kill with no FAIL line is its own outcome
  os.execute("rm -f -- " .. shell_quote(root .. "/run-1.log") .. " " .. shell_quote(root .. "/run-1.status"))
  local capped = assert(io.open(root .. "/run-1.log", "w"))
  capped:write("ok a check\nENGINE CHECK FAILED: sclang ended on signal 9 after 400 s; sclang stopped\nstrata cgroup oom_kill: 1\n")
  capped:close()
  local capped_status = assert(io.open(root .. "/run-1.status", "w")); capped_status:write("1\n"); capped_status:close()
  output = run_313_script(root, "-c -n 1 -o " .. shell_quote(root))
  assert_true(output:find("run 1: capped (", 1, true) ~= nil and output:find("capped 1 (#544)", 1, true) ~= nil, "a cap kill is capped: " .. output)
  h.remove_tree(root)
end)

-- #687: every log that holds the collector's count-error lines is a collector
-- failure, the worst class, whatever else it shows and even at status 0
local COLLECTOR_LINE = "gr" .. "ey count error"

test("the Docker runner checks the log for failures even at status zero (#1193)", function()
  local root = data_root .. "sc313-zero-status"
  local fail = "FAIL waveform: a 300 s load"
  local server_error = "*** ERROR: SynthDef strataGrainRing not found"
  local startup = "ENGINE CHECK FAILED: JACK did not start"
  local cap = "strata cgroup oom_kill: 1"
  local signal = "sclang ended on signal 11 after 9 s"
  for _, case in ipairs({
    { line = "ok a regression probe expects " .. signal, verdict = "passed", status = 0 },
    { line = "ok a regression probe expects " .. startup, verdict = "passed", status = 0 },
    { line = fail, verdict = "failed (" .. fail .. ")", status = 1 },
    { line = server_error, verdict = "failed (" .. server_error .. ")", status = 1 },
    { line = "ERROR: check failed", verdict = "failed (ERROR: check failed)", status = 1 },
    { line = "Strata invariant broken: slot state", verdict = "failed (Strata invariant broken: slot state)", status = 1 },
    { line = startup, verdict = "failed (" .. startup .. ")", status = 1 },
    { line = cap, verdict = "capped (the container's memory cap of 8g killed it; no sclang signal)", status = 1 },
    { line = "ENGINE CHECK FAILED: " .. signal .. "; sclang stopped", verdict = "crashed (" .. signal .. ")", status = 1 },
    { line = COLLECTOR_LINE .. "\n" .. cap, verdict = "collector failure (#211; count errors; the memory cap killed a process (#544))", status = 1 },
    { line = fail .. "\n" .. COLLECTOR_LINE, verdict = "collector failure (#211; count errors; " .. fail .. ")", status = 1 },
    -- #1308: a server error is the failure line a collector detail names
    { line = server_error .. "\n" .. COLLECTOR_LINE, verdict = "collector failure (#211; count errors; " .. server_error .. ")", status = 1 },
    -- with no failure line, cap kill or signal, the check's own failure line
    { line = COLLECTOR_LINE .. "\n" .. startup, verdict = "collector failure (#211; count errors; " .. startup .. ")", status = 1 },
  }) do
    write_shard_fixtures(root, { { 1, 0, case.line .. "\nENGINE CHECK PASSED\n" } })
    local output = run_313_script(root, "-c -o " .. h.shell_quote(root))
    assert_true(output:find("run 1: " .. case.verdict, 1, true) ~= nil, case.line .. " verdict: " .. output)
    assert_true(output:find("exit=" .. case.status .. "\n", 1, true) ~= nil, case.line .. " exit status: " .. output)
  end
  h.remove_tree(root)
end)

test("the native engine runner requires a whole pass line and no failure diagnostics (#1255)", function()
  for _, case in ipairs({
    { "clean", "ok   a check", "ENGINE CHECK PASSED", 0 },
    { "fail", "FAIL waveform: a 300 s load", "ENGINE CHECK PASSED", 1 },
    { "server", "*** ERROR: SynthDef strataGrainRing not found", "ENGINE CHECK PASSED", 1 },
    { "startup", "ENGINE CHECK FAILED: JACK did not start", "ENGINE CHECK PASSED", 1 },
    { "quoted", "ok   a check", "ok   expected ENGINE CHECK PASSED", 1 },
  }) do
    local output = run_fake_runner("verdict-" .. case[1], { environment = "STRATA_ENGINE_CHECK_ONE_SCLANG=1", body = function()
      return { "echo " .. h.shell_quote(case[2]), "echo " .. h.shell_quote(case[3]) }
    end })
    assert_true(output:find("exit=" .. case[4] .. "\n", 1, true), output)
  end
end)

test("the engine check runner surfaces a collector count error when sclang survives (#1082)", function()
  for _, case in ipairs({
    { name = "clean", line = "compiled", status = 0 },
    { name = "error", line = "ERROR: check failed", status = 1 },
    { name = "collector", line = "GC: " .. COLLECTOR_LINE, status = 1 },
  }) do
    local output = run_fake_runner(case.name, { environment = "STRATA_ENGINE_CHECK_ONE_SCLANG=1", body = function()
      return { "echo " .. h.shell_quote(case.line) .. " >&2", 'echo "ENGINE CHECK PASSED"' }
    end })
    assert_true(output:find("exit=" .. case.status .. "\n", 1, true) ~= nil, case.name .. " exit status: " .. output)
    assert_true(output:find(case.line, 1, true) ~= nil, case.name .. " diagnostic: " .. output)
  end
end)

test("the 3.13 script counts a failed log with collector errors as a collector failure (#687)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc313-collector-failed"
  write_shard_fixtures(root, { { "1", 1, COLLECTOR_LINE .. "\n" .. COLLECTOR_LINE .. "\nFAIL waveform: a 300 s load\n" } })
  local output = run_313_script(root, "-c -n 1 -o " .. shell_quote(root))
  for _, expected in ipairs({ "run 1: collector failure (#211; count errors; FAIL waveform: a 300 s load)",
      "passed 0 of 1; failed 0; capped 0 (#544); killed 0; collector failure 1 (#211); crashed 0 (#131)", "exit=1" }) do
    assert_true(output:find(expected, 1, true) ~= nil, "the summary holds \"" .. expected .. "\": " .. output)
  end
  h.remove_tree(root)
end)

test("the 3.13 script never passes a log with collector errors (#687)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc313-collector-passed"
  write_shard_fixtures(root, { { "1", 0, COLLECTOR_LINE .. "\nENGINE CHECK PASSED\n" } })
  local output = run_313_script(root, "-c -n 1 -o " .. shell_quote(root))
  for _, expected in ipairs({ "run 1: collector failure (#211; count errors; the check itself passed)",
      "passed 0 of 1;", "collector failure 1 (#211)", "exit=1" }) do
    assert_true(output:find(expected, 1, true) ~= nil, "the summary holds \"" .. expected .. "\": " .. output)
  end
  h.remove_tree(root)
end)

test("a sharded run with a collector shard is a collector failure whatever its other shards show (#687)", function()
  local shell_quote, checkout = h.shell_quote, data_root .. "sc313-collector-shards"
  fake_313_checkout(checkout, { "alpha", "beta", "gamma" }, "    exit 0")
  local root = checkout .. "/logs"
  write_shard_fixtures(root, {
    { "1-alpha", 1, "FAIL alpha: a check\n" },
    { "1-beta", 1, "FAIL beta: a check\n" .. COLLECTOR_LINE .. "\n" },
    { "1-gamma", 0, "ENGINE CHECK PASSED\n" },
  })
  local output = run_fake_313(checkout, "-c -n 1 -o " .. shell_quote(root))
  for _, expected in ipairs({ "run 1: collector failure in beta (#211; count errors; FAIL beta: a check), " .. root .. "/run-1-beta.log\n",
      "  and failed in alpha (FAIL alpha: a check), " .. root .. "/run-1-alpha.log",
      "passed 0 of 1; failed 0; capped 0 (#544); killed 0; collector failure 1 (#211); crashed 0 (#131)",
      "shards: passed 1 of 3; failed 1; capped 0 (#544); killed 0; collector failure 1 (#211)", "exit=1" }) do
    assert_true(output:find(expected, 1, true) ~= nil, "the summary holds \"" .. expected .. "\": " .. output)
  end
  h.remove_tree(checkout)
end)

-- #1353: a sync's retry line (a lost datagram survived) is never a failure,
-- a crash or a collector line to the classifier
local SYNC_RETRY_LINE = "sync memory: a flood of probes, after \"memory: a voice's mix stage takes under 42 KB of the pool (40.45 KB)\": retry /sync 1077 after 1 s without /synced"

test("a log with a sync's retry line passes the 3.13 classifier (#1353)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc313-sync-retry"
  write_shard_fixtures(root, { { "1", 0, "ok   memory: a check\n" .. SYNC_RETRY_LINE .. "\nENGINE CHECK PASSED\n" } })
  local output = run_313_script(root, "-c -n 1 -o " .. shell_quote(root))
  assert_true(output:find("run 1: passed", 1, true) ~= nil and output:find("passed 1 of 1; failed 0", 1, true) ~= nil
    and output:find("exit=0", 1, true) ~= nil, "a retry line is no failure: " .. output)
  h.remove_tree(root)
end)

-- #1375: a check that could not measure here posts an "unmeasured " line,
-- which no classifier class matches, and the summary counts them, each
-- once: a failed log repeats its lines after the full output's marker
local UNMEASURED_LINE = "unmeasured envelopes: a held change applied late dates the route's next fade window from when it ran: sclang ran the scenario's callbacks late in all 3 attempts (largest lateness ms [21.5, 30.1, 25.0], over 10.0)"

test("the 3.13 classifier passes a log with an unmeasured line and counts every one (#1375)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc313-unmeasured"
  write_shard_fixtures(root, {
    { "1", 0, "ok   envelopes: a check\n" .. UNMEASURED_LINE .. "\nENGINE CHECK PASSED\n" },
    { "2", 0, "ok   envelopes: a check\nENGINE CHECK PASSED\n" },
    { "3", 1, UNMEASURED_LINE .. "\nFAIL files: a check\n--- full sclang output ---\n" .. UNMEASURED_LINE .. "\nFAIL files: a check\n" },
  })
  local output = run_313_script(root, "-c -n 3 -o " .. shell_quote(root))
  for _, expected in ipairs({ "run 1: passed\n", "run 2: passed\n", "run 3: failed (FAIL files: a check)",
      "passed 2 of 3; failed 1;", "checks not measured: 2 (#1375: each an unmeasured line in its log)\n",
      "  1 in " .. root .. "/run-1.log\n", "  1 in " .. root .. "/run-3.log\n", "exit=1" }) do
    assert_true(output:find(expected, 1, true) ~= nil, "the summary holds \"" .. expected .. "\": " .. output)
  end
  assert_true(output:find("run-2.log\n", 1, true) == nil, "a log with none is not listed: " .. output)
  h.remove_tree(root)
  root = data_root .. "sc313-measured"
  write_shard_fixtures(root, { { "1", 0, "ok   envelopes: a check\nENGINE CHECK PASSED\n" } })
  output = run_313_script(root, "-c -n 1 -o " .. shell_quote(root))
  assert_true(output:find("checks not measured: 0 (#1375: each an unmeasured line in its log)\n", 1, true) ~= nil
    and output:find("exit=0", 1, true) ~= nil, "a run with none says 0: " .. output)
  h.remove_tree(root)
end)

test("a capped or killed log with collector errors is a collector failure that says so (#687)", function()
  local shell_quote, root = h.shell_quote, data_root .. "sc313-collector-capped"
  write_shard_fixtures(root, {
    { "1", 1, COLLECTOR_LINE .. "\nENGINE CHECK FAILED: sclang ended on signal 9 after 400 s; sclang stopped\nstrata cgroup oom_kill: 2\n" },
    { "2", 137, COLLECTOR_LINE .. "\nstrata cgroup oom_kill: 0\n" },
    -- a cap kill with no signal line and a non-zero status: the cap's note alone
    { "3", 1, COLLECTOR_LINE .. "\nstrata cgroup oom_kill: 1\n" },
  })
  local output = run_313_script(root, "-c -n 3 -o " .. shell_quote(root))
  for _, expected in ipairs({ "run 1: collector failure (#211; count errors; the memory cap killed a process (#544); sclang ended on signal 9 after 400 s)",
      "run 2: collector failure (#211; count errors; exit 137)",
      "run 3: collector failure (#211; count errors; the memory cap killed a process (#544)), ",
      "passed 0 of 3; failed 0; capped 0 (#544); killed 0; collector failure 3 (#211); crashed 0 (#131)", "exit=1" }) do
    assert_true(output:find(expected, 1, true) ~= nil, "the summary holds \"" .. expected .. "\": " .. output)
  end
  local third = output:match("run 3:[^\n]*")
  assert_true(third ~= nil and third:find("sclang ended on signal", 1, true) == nil and third:find("the check itself passed", 1, true) == nil,
    "run 3 has neither a signal text nor a passed note: " .. tostring(third))
  h.remove_tree(root)
end)

-- The workflow (#490, #533): read-only token, credentials not kept, norns
-- pinned by its full commit, actions/checkout by commit on the current major
local function read_repo_text(path)
  local file = assert(io.open(repo_root .. "/" .. path, "r")); local text = file:read("*a"); file:close()
  return text
end

-- Whether code waits right after a teardown (h.freeEngine or
-- h.stopAllVoices) on anything but the teardown barrier: Server's own sync,
-- or h.awaitSync (#1353), which gives up without naming withheld replies
-- (#1861: any timed wait between them, x.wait, (x).wait, wait(x) or a
-- yield, is passed over, and each spelling of either sync counts). #2094:
-- a call of the area's own teardown helper counts as a teardown: a
-- function kept in a variable (var name = { ... }, ~name = { ... }) whose
-- body tears down, directly or through another such helper, with no
-- h.teardownSync after its last teardown; called as name.(...),
-- name.value(...) or name.value
local function waits_after_teardown_unbarred(text)
  local code = sc_strings_blanked((text:gsub("//[^\n]*", "")))
  local teardowns = { "h%s*%.%s*freeEngine%s*%b()%s*;()", "h%s*%.%s*stopAllVoices%s*%b()%s*;()", "h%s*%.%s*stopAllVoices%s*;()" }
  local defined, helpers, changed = {}, {}, true
  for name, open in code:gmatch("%f[%w_~]~?([%a_][%w_]*)%s*=%s*(){") do
    defined[#defined + 1] = { name = name, body = code:match("^%b{}", open) or "" }
  end
  local function last_teardown(body)
    local last
    for _, teardown in ipairs({ "h%s*%.%s*freeEngine()", "h%s*%.%s*stopAllVoices()" }) do
      for after in body:gmatch(teardown) do last = math.max(last or 0, after) end
    end
    for name in pairs(helpers) do
      for after in body:gmatch("%f[%w_~]~?" .. name .. "%s*%.%s*[%(v]()") do last = math.max(last or 0, after) end
    end
    return last
  end
  while changed do
    changed = false
    for _, entry in ipairs(defined) do
      local last = not helpers[entry.name] and last_teardown(entry.body)
      if last and not entry.body:find("teardownSync", last, true) then helpers[entry.name] = true; changed = true end
    end
  end
  for name in pairs(helpers) do
    for _, form in ipairs({ "%s*%.%s*%b()%s*;()", "%s*%.%s*value%s*%b()%s*;()", "%s*%.%s*value%s*;()" }) do
      teardowns[#teardowns + 1] = "%f[%w_~]~?" .. name .. form
    end
  end
  local function timed_wait(statement)
    for _, form in ipairs({ "^%s*[%w_%.]+%s*%.%s*(%a+)%s*$", "^%s*%b()%s*%.%s*(%a+)%s*$", "^%s*(%a+)%s*%b()%s*$" }) do
      local selector = statement:match(form)
      if selector == "wait" or selector == "yield" then return true end
    end
    return false
  end
  for _, teardown in ipairs(teardowns) do
    for after in code:gmatch(teardown) do
      local statement = code:match("^[^;]*", after)
      while timed_wait(statement) do
        after = after + #statement + 1
        statement = code:match("^[^;]*", after)
      end
      if #sc_selector_calls(statement, "sync") > 0 or #sc_selector_calls(statement, "awaitSync") > 0 then return true end
    end
  end
  return false
end

test("engine area teardown barriers use the bounded sync (#1119)", function()
  local unbounded, scanned = {}, 0
  -- the tracked files present (h.tracked_files: a file deleted without `git rm` holds no sync, #2075)
  for _, path in ipairs(h.tracked_files({ "test/engine_check/*.scd" })) do
    scanned = scanned + 1
    if waits_after_teardown_unbarred(read_repo_text(path)) then
      table.insert(unbounded, path)
    end
  end
  assert_true(scanned > 20, "every area is scanned (" .. scanned .. " files)")
  assert_equal(#unbounded, 0, "unbounded teardown sync in " .. table.concat(unbounded, ", "))
  local wrong_scans = {}
  for _, case in ipairs({
    { "h.freeEngine(other); server.sync;", true }, { "h.stopAllVoices(engine); 0.1.wait; server.sync;", true },
    { "h.freeEngine(other); h.awaitSync;", true }, { "h.stopAllVoices; h.awaitSync(\"x\");", true },
    { "h.freeEngine(other); h.teardownSync(\"free\");", false }, { "h.stopAllVoices; command.(\\x); h.awaitSync;", false },
    -- #1861: any wait between, and each spelling of a sync
    { "h.freeEngine(e); (0.1).wait; h.awaitSync;", true }, { "h.freeEngine(e); gap.wait; 0.1.yield; h.awaitSync;", true },
    { "h.freeEngine(e); wait(0.1); server.\n    sync;", true }, { "h.freeEngine(e); sync(server);", true },
    { "h.stopAllVoices(engine); server.perform(\\sync);", true }, { "h.freeEngine(e);\n(0.2).wait;\nh .awaitSync(\"x\");", true },
    { "h.freeEngine(e); (0.1).wait; h.teardownSync(\"free\"); server.sync;", false },
    -- #2094: a teardown through an area's own helper (a function in a
    -- variable that tears down, directly or through another, and ends
    -- without the barrier), called in each way a function is
    { "var close = { arg e; h.freeEngine(e) };\nclose.(e); h.awaitSync;", true },
    { "var stopAll = { h.stopAllVoices };\nstopAll.value; server.sync;", true },
    { "var a = { arg e; h.freeEngine(e) }, b = { arg e; a.(e) };\nb.value(e); 0.1.wait; h.awaitSync(\"x\");", true },
    { "~close = { arg e; h.stopAllVoices(e); h.freeEngine(e) };\n~close . value(e); h.awaitSync;", true },
    { "var close = { arg e; h.freeEngine(e); h.teardownSync(\"free\") };\nclose.(e); h.awaitSync;", false },
    { "var close = { arg e; h.freeEngine(e) };\nclose.(e); h.teardownSync(\"free\");", false },
    { "var tidy = { arg g; g.free };\ntidy.(group); h.awaitSync;", false },
    -- the helper's other call forms are not read (docs/checks.md names the
    -- three it reads)
    { "var close = { arg e; h.freeEngine(e) };\nvalue(close, e); h.awaitSync;", false },
    { "var close = { arg e; h.freeEngine(e) };\nclose.valueArray([e]); h.awaitSync;", false },
  }) do
    if waits_after_teardown_unbarred(case[1]) ~= case[2] then wrong_scans[#wrong_scans + 1] = case[1] end
  end
  assert_equal(table.concat(wrong_scans, " | "), "", "the scan on each case")
  local checks = assert(io.open(repo_root .. "/docs/checks.md", "r")); local checks_text = checks:read("*a"); checks:close()
  assert_true(checks_text:find("an area's own helper called as `name.(...)`, `name.value(...)` or `name.value`", 1, true) ~= nil,
    "docs/checks.md names the three call forms of an area's own helper the #1119 rule reads (#2094)")
end)

-- #1348: Server's own sync waits for ever, and a /synced the kernel drops
-- (a full receive buffer) then holds the shard to its deadline. The areas
-- that hung sync only through h.awaitSync: no `.sync` on any receiver,
-- outside both kinds of comment (awaitSync's capital S keeps it clear)
-- SuperCollider code without its comments, outside strings, symbols and
-- char literals (a
-- shell line's "/task/*/children" opens none); a block comment keeps its
-- line breaks, so the line numbers hold
local function code_without_comments(text)
  local out, i, n, quote = {}, 1, #text, nil
  while i <= n do
    local c, pair = text:sub(i, i), text:sub(i, i + 1)
    if quote then
      out[#out + 1] = c
      if c == "\\" then out[#out + 1] = text:sub(i + 1, i + 1); i = i + 1
      elseif c == quote then quote = nil end
    elseif c == "$" then
      -- a char literal: $ and the character after it ($" opens no string)
      out[#out + 1] = text:sub(i, i + 1); i = i + 1
    elseif c == '"' or c == "'" then
      quote = c; out[#out + 1] = c
    elseif pair == "//" then
      local stop = text:find("\n", i, true) or (n + 1)
      i = stop - 1
    elseif pair == "/*" then
      local stop = select(2, text:find("*/", i + 2, true)) or n
      out[#out + 1] = (text:sub(i, stop):gsub("[^\n]", ""))
      i = stop
    else
      out[#out + 1] = c
    end
    i = i + 1
  end
  return table.concat(out)
end

-- (#1861: each spelling of the call, and Server's bootSync, which waits as long)
local function bare_syncs(path, text)
  local lines, code, calls = {}, code_without_comments(text or read_repo_text(path)), {}
  for _, name in ipairs({ "sync", "bootSync" }) do
    for _, call in ipairs(sc_selector_calls(code, name)) do calls[#calls + 1] = call.offset end
  end
  table.sort(calls)
  for _, offset in ipairs(calls) do table.insert(lines, path .. ":" .. line_at(code, offset)) end
  return lines
end

test("every engine check area and the runner sync only through h.awaitSync (#1348, #1353)", function()
  local found, scanned = {}, 0
  -- the tracked files present (#2075)
  for _, path in ipairs(h.tracked_files({ "test/engine_check.scd", "test/engine_check/*.scd",
      "test/engine_check/fixtures/*.scd" })) do
    scanned = scanned + 1
    for _, where in ipairs(bare_syncs(path)) do table.insert(found, where) end
  end
  assert_true(scanned > 20, "the runner and every area are scanned (" .. scanned .. " files)")
  assert_equal(#found, 0, "a bare sync (Server's own, unbounded) at " .. table.concat(found, ", ", 1, math.min(#found, 12))
    .. (#found > 12 and (" and " .. (#found - 12) .. " more") or ""))
  local stripped = code_without_comments("a /* x.sync\n */ b // y.sync\nc \"/t/*/x\"; s.sync;")
  assert_equal(stripped, "a \n b \nc \"/t/*/x\"; s.sync;", "both comment forms are stripped, never inside a string")
  -- a char literal ($" or $' or $/) opens no string and starts no comment
  assert_equal(code_without_comments("a = $\"; b // y.sync\nc = $'; $/; d // z\ne"), "a = $\"; b \nc = $'; $/; d \ne",
    "a char literal is read as one character")
  assert_true(("h.awaitSync;"):find("%.sync%f[^%w_]") == nil and ("s.sync;"):find("%.sync%f[^%w_]") ~= nil,
    "the scan passes h.awaitSync and finds s.sync")
  -- #1861: each spelling of Server's sync, and its boot's wait
  local planted = bare_syncs("probe.scd", table.concat({ "Routine({ sync(server);", "    server.", "    sync; server. sync;",
    "    server.bootSync; server.perform(\\sync); s.sync (nil, x);", "    h.awaitSync; h.awaitSync(\"x\"); \"s.sync\".postln; x = \\sync; })" }, "\n"))
  assert_equal(table.concat(planted, " "), "probe.scd:1 probe.scd:2 probe.scd:3 probe.scd:4 probe.scd:4 probe.scd:4",
    "each spelling is found at its line; h.awaitSync, a string and a symbol are not")
end)

-- #1855: a class-library method that runs Server's own sync inside the
-- check's routine (forkIfNeeded runs its body inline there) waits for ever
-- as a bare sync does: Buffer's loadToFloatArray, sendCollection (either
-- receiver) and streamCollection, and getToFloatArray, whose wait -1
-- syncs. A buffer read goes through h.readBuffer or h.bufferSample.
local CLASS_LIBRARY_SYNCS = { "loadToFloatArray", "sendCollection", "streamCollection", "getToFloatArray" }
local function class_library_syncs(path, text)
  local code, calls, lines = code_without_comments(text or read_repo_text(path)), {}, {}
  for _, name in ipairs(CLASS_LIBRARY_SYNCS) do
    for _, call in ipairs(sc_selector_calls(code, name)) do calls[#calls + 1] = call.offset end
  end
  table.sort(calls)
  for _, offset in ipairs(calls) do lines[#lines + 1] = path .. ":" .. line_at(code, offset) end
  return lines
end

test("no engine check file reads a buffer through a class-library method that syncs on its own (#1855)", function()
  local found, scanned = {}, 0
  -- the tracked files present (#2075)
  for _, path in ipairs(h.tracked_files({ "test/engine_check.scd", "test/engine_check/*.scd",
      "test/engine_check/**/*.scd" })) do
    scanned = scanned + 1
    for _, where in ipairs(class_library_syncs(path)) do found[#found + 1] = where end
  end
  assert_true(scanned > 25, "the runner, every area and the helpers are scanned (" .. scanned .. " files)")
  assert_equal(#found, 0, "a class-library call that waits on Server's own sync at " .. table.concat(found, ", ", 1, math.min(#found, 12))
    .. (#found > 12 and (" and " .. (#found - 12) .. " more") or ""))
  local planted = class_library_syncs("probe.scd", table.concat({ "Routine({ buffer.loadToFloatArray(action: { });",
    "    Buffer.sendCollection(server, x); b.", "    streamCollection(c, 1); b.getToFloatArray(wait: -1);",
    "    h.readBuffer(b); \"b.loadToFloatArray\".postln; // b.loadToFloatArray", "    x = \\loadToFloatArray; })" }, "\n"))
  assert_equal(table.concat(planted, " "), "probe.scd:1 probe.scd:2 probe.scd:2 probe.scd:3",
    "each call is found at its line; h.readBuffer, a string, a comment and a symbol are not")
end)

-- #1353: the runner's filtered log keeps a sync's retry line, as it keeps
-- the teardown barrier's, and its pass test does not take it for a failure
test("the runner's filtered log shows a sync's retry, and its pass test passes it (#1353)", function()
  local runner = read_repo_text("test/run_engine_check.sh")
  local keep = runner:match('\ngrep %-E "(.-)" "%$output" || true\n')
  local fails = runner:match('! grep %-qE "(.-)" "%$output"; then')
  assert_true(keep ~= nil and fails ~= nil, "the runner's log filter and its pass test are found")
  local root = data_root .. "runner-sync-filter"
  os.execute("mkdir -p " .. h.shell_quote(root))
  local sample = assert(io.open(root .. "/output.txt", "w"))
  sample:write("CroneEngine adding command\nsync memory: a stage, after \"memory: a check\": retry /sync 1077 after 1 s without /synced\n")
  sample:close()
  local function grep(pattern)
    local pipe = io.popen("grep -E " .. h.shell_quote(pattern) .. " " .. h.shell_quote(root .. "/output.txt"))
    local found = pipe:read("*a"); pipe:close(); return found
  end
  assert_equal(grep(keep), "sync memory: a stage, after \"memory: a check\": retry /sync 1077 after 1 s without /synced\n",
    "the filter keeps the retry line and drops the rest")
  assert_equal(grep(fails), "", "the pass test finds nothing to fail in a retry line")
  h.remove_tree(root)
end)

-- #1375: the runner keeps a check's unmeasured line, counts them after its
-- filtered log and in a full run's summary, and passes the run on them
test("the runner keeps and counts a check that did not measure, and passes the run on it (#1375)", function()
  local second = "unmeasured files: a stale part in a directory without search permission: still searchable here, as root"
  local output = run_fake_runner("unmeasured", { environment = "STRATA_ENGINE_CHECK_AREAS=envelopes,files", body = function()
    return { "echo 'CroneEngine adding command'", "echo " .. h.shell_quote("ok   envelopes: a check"),
      "echo " .. h.shell_quote(UNMEASURED_LINE), "echo " .. h.shell_quote(second), 'echo "ENGINE CHECK PASSED"' }
  end })
  assert_true(output:find(UNMEASURED_LINE .. "\n" .. second .. "\nENGINE CHECK PASSED\n", 1, true) ~= nil, "the filter keeps both lines: " .. output)
  assert_true(output:find("\nchecks not measured: 2 (#1375: each an unmeasured line above)\nexit=0\n", 1, true) ~= nil,
    "the count, and the run passes: " .. output)
  assert_true(output:find("full sclang output", 1, true) == nil, "no failure's full output: " .. output)
  output = run_fake_runner("measured", { environment = "STRATA_ENGINE_CHECK_AREAS=envelopes", body = function()
    return { "echo " .. h.shell_quote("ok   envelopes: a check"), 'echo "ENGINE CHECK PASSED"' }
  end })
  assert_true(output:find("not measured", 1, true) == nil and output:find("exit=0", 1, true) ~= nil, "none, no count: " .. output)
  local shards = workflow_shards()
  output = run_fake_runner("unmeasured-full", { body = function()
    return { 'if [ "${STRATA_ENGINE_CHECK_AREAS-}" = ' .. h.shell_quote(shards[2]) .. ' ]; then echo ' .. h.shell_quote(UNMEASURED_LINE) .. '; fi',
      'echo "ENGINE CHECK PASSED"' }
  end })
  assert_true(output:find("\nshard " .. shards[2] .. ": passed in %d+ s, 1 check not measured\n") ~= nil, "the shard's line counts it: " .. output)
  assert_true(output:find("\nshard " .. shards[1] .. ": passed in %d+ s\n") ~= nil, "a shard with none says nothing of it: " .. output)
  assert_true(output:find("\nchecks not measured: 1 in all (#1375)\nENGINE CHECK PASSED: " .. #shards .. " of " .. #shards
    .. " shards\nexit=0\n", 1, true) ~= nil, "the run's count, and it passes: " .. output)
end)

-- #1375: a check that cannot measure here (sclang too late for it, or a
-- permission root ignores) says so through h.notMeasured, never on an ok
-- line nor a bare line: no check.(true, ...) and no posted line that says
-- it skipped or did not measure
-- (#1861: a message joined from strings, in parentheses or not, any form
-- of "skip" or "not measure", and every post selector, functional too)
local function unmeasured_passes(text)
  local found, code = {}, code_without_comments(text)
  local blanked = sc_strings_blanked(code)
  -- the strings of an expression, joined: whether they say the check did not measure
  local function note(expression)
    local words = {}
    for literal in expression:gmatch('"([^"]*)"') do words[#words + 1] = literal end
    words = table.concat(words):lower()
    if words:find("%f[%a]skip") or words:find("not measure", 1, true) then found[#found + 1] = words:sub(1, 90) end
  end
  -- the receiver of the call whose dot is at `dot`: a string or a
  -- parenthesis, with the calls chained onto it ("x %".format(y))
  local function receiver_before(dot)
    local index = dot - 1
    while true do
      while index >= 1 and blanked:sub(index, index):match("%s") do index = index - 1 end
      local char, start = blanked:sub(index, index), index
      if char == '"' then
        start = index - 1
        while start >= 1 and not (blanked:sub(start, start) == '"' and blanked:sub(start - 1, start - 1) ~= "\\") do start = start - 1 end
      elseif char == ")" then
        local depth = 0
        while start >= 1 do
          local c = blanked:sub(start, start)
          if c == ")" then depth = depth + 1 elseif c == "(" then depth = depth - 1 end
          if depth == 0 then break end
          start = start - 1
        end
      else
        return code:sub(index + 1, dot - 1)
      end
      -- a call chained onto an earlier receiver goes on to it
      local word_end = start - 1
      while word_end >= 1 and blanked:sub(word_end, word_end):match("%s") do word_end = word_end - 1 end
      local word_start = word_end
      while word_start >= 1 and blanked:sub(word_start, word_start):match("[%w_]") do word_start = word_start - 1 end
      local before_word = word_start
      while before_word >= 1 and blanked:sub(before_word, before_word):match("%s") do before_word = before_word - 1 end
      if char == ")" and word_start < word_end and blanked:sub(before_word, before_word) == "." then
        index = before_word - 1
      else
        return code:sub(start, dot - 1)
      end
    end
  end
  for _, form in ipairs({ "%f[%w_]check%s*%.?%s*(%b())", "%f[%w_]check%s*%.%s*value%s*(%b())" }) do
    for arguments in code:gmatch(form) do
      if arguments:match("^%(%s*true%s*,") then note(arguments) end
    end
  end
  for _, name in ipairs({ "postln", "post", "postf", "postcs" }) do
    for _, call in ipairs(sc_selector_calls(code, name)) do
      if blanked:sub(call.offset, call.offset) == "." then note(receiver_before(call.offset))
      else note(code:match("^%s*(%b())", call.after) or "") end
    end
  end
  return found
end

test("a check that did not measure says so on an unmeasured line, never an ok one (#1375)", function()
  local found, scanned = {}, 0
  -- the tracked files present (#2075)
  for _, path in ipairs(h.tracked_files({ "test/engine_check.scd", "test/engine_check/*.scd" })) do
    scanned = scanned + 1
    for _, message in ipairs(unmeasured_passes(read_repo_text(path))) do found[#found + 1] = path .. ": " .. message end
  end
  assert_true(scanned > 20, "the runner and every area are scanned (" .. scanned .. " files)")
  assert_equal(table.concat(found, " | "), "", "a check that did not measure posts an ok or a bare line")
  for _, case in ipairs({ { 'check.(true, "(skipped: still searchable here, as root)");', 1 },
      { 'h.check(true, "x: not measured, sclang ran late");', 1 }, { '"x: the flush check is skipped".postln;', 1 },
      { 'check.(true, "commands on a never-started voice do not throw (M6)");', 0 },
      { 'h.notMeasured("x: the flush check: no /dev/full here");', 0 },
      -- #1861: in parentheses, another form of the word, a message joined from pieces, another post
      { '("x: the check is skipped").postln;', 1 }, { 'h.check(true, "x: skipping, sclang ran late");', 1 },
      { '("x: the check was " ++ "skipped").postln;', 1 }, { 'postln("x: skipped");', 1 },
      { '"x: the check did not measure".post;', 1 }, { 'check.(true,\n    "x: " ++ "skips the stall");', 1 },
      { '("unmeasured " ++ message).postln;', 0 }, { 'check.(ok, "x: the arpeggio skips no step");', 0 } }) do
    assert_equal(#unmeasured_passes(case[1]), case[2], "the scan on " .. case[1])
  end
  local runner = read_repo_text("test/engine_check.scd")
  assert_true(runner:find("notMeasured: { arg self, message; notMeasured.(message) }", 1, true) ~= nil, "the runner gives h.notMeasured")
  assert_true(runner:find('("unmeasured " ++ message).postln', 1, true) ~= nil, "which posts the unmeasured line")
  assert_true(read_repo_text("test/engine_check/envelopes.scd"):find('h.notMeasured("envelopes: a held change applied late', 1, true) ~= nil,
    "the late-release check's stalls go through it")
  -- the checks root defeats, each with its line where it does not measure
  -- (an if with no else once dropped two without a word: fix round 1)
  for _, case in ipairs({ { "files", 'h.notMeasured("files: deleteStaleParts leaves' }, { "files", 'h.notMeasured("files: a peaks result stays pending' },
      { "files", 'h.notMeasured("files: an unsearchable receipt directory refuses the save' },
      { "buffers", 'h.notMeasured("buffers: a snapshot the directory will not unlink' },
      { "performance", 'h.notMeasured("performance: an old high active file that cannot be removed' },
      { "performance", 'h.notMeasured("performance: a .part that cannot be flushed' } }) do
    assert_true(read_repo_text("test/engine_check/" .. case[1] .. ".scd"):find(case[2], 1, true) ~= nil, case[1] .. ": " .. case[2])
  end
end)

test("the workflow reads only, keeps no credentials and pins by full commit (#490, #533)", function()
  local workflow = read_repo_text(".github/workflows/test.yml")
  assert_true(workflow:find("\npermissions:\n  contents: read\n") ~= nil, "a top-level permissions: contents: read")
  local checkouts = 0
  for step in workflow:gmatch("uses:%s*actions/checkout@[^\n]*\n[^\n]*\n[^\n]*") do
    checkouts = checkouts + 1
    assert_true(step:find("persist%-credentials: false") ~= nil, "a checkout keeps no credentials: " .. step)
  end
  assert_equal(checkouts, 3, "the two Strata checkouts and the norns Lua checkout")
  local pins = 0
  for pin, version in workflow:gmatch("actions/checkout@(%S+)%s*#%s*v(%d+)") do
    pins = pins + 1
    assert_true(pin:match("^%x+$") ~= nil and #pin == 40, "actions/checkout is pinned by its 40-character commit: " .. pin)
    assert_true(tonumber(version) >= 7, "actions/checkout is on the current major (v7 or later), not v" .. version)
  end
  assert_equal(pins, checkouts, "every checkout is pinned by commit with a version comment")
  local shared = workflow:match("\nenv:\n(.-)\njobs:\n") or ""
  local ref = shared:match("\n  NORNS_REF:%s*(%S+)")
  assert_true(ref ~= nil and #ref == 40 and ref:match("^%x+$") ~= nil, "the shared NORNS_REF is a full 40-character commit: " .. tostring(ref))
end)

-- The workflow's table of area times: the sum of every time listed, and
-- the sum the comment states (h.workflow_area_times, test/helpers.lua)
local workflow_area_times = h.workflow_area_times

test("the workflow's area times are summed on every line of the table (#731)", function()
  local table_of = function(lines)
    return "  # Area times on SuperCollider 3.13 at 3.5.0 (s, the mean of four full runs; 3.14.1's are within 1 s):\n"
      .. table.concat(lines, "\n") .. "\n  # The slowest shard is lifecycle.\n"
  end
  local total, stated = workflow_area_times(table_of({ "  # lifecycle 100, record 50,", "  # memory 20, buffers 10,",
    "  # structure 4, performance 3: 187 s in all (one run)." }))
  assert_equal(total, 187, "a time on the third line is summed")
  assert_equal(stated, 187, "the stated sum is read")
  total = workflow_area_times(table_of({ "  # lifecycle 100,", "  # record 50,", "  # memory 20,", "  # buffers 10,",
    "  # structure 4, performance 3: 187 s in all." }))
  assert_equal(total, 187, "a table of six lines is summed to its last")
  total = workflow_area_times(table_of({ "  # lifecycle 100, record 50: 150 s in all (the 3.14.1 run took 2 s more)." }))
  assert_equal(total, 150, "a one-line table is summed, and nothing after its stated sum")
  local real_total, real_stated = workflow_area_times(read_repo_text(".github/workflows/test.yml"))
  assert_true(real_stated ~= nil, "the workflow's table states its sum (<n> s in all)")
  assert_equal(real_total, real_stated, "the workflow's area times sum to the sum it states")
end)

-- #491: the docs say what the runner runs, in its order, and how long a
-- full run takes (the workflow's own area times)
test("the engine notes give the runner's area order and the full run's time (#491)", function()
  local runner = read_repo_text("test/engine_check.scd"):gsub("//[^\n]*", "")
  local order = {}
  for name in runner:match("var%s+areaOrder%s*=%s*(%b[])"):gmatch("\\(%w+)") do order[#order + 1] = name end
  local notes = read_repo_text("docs/notes/engine/structure.md")
  local listed = notes:match("%(`areaOrder`: ([^)]-)%)")
  assert_true(listed ~= nil, "structure.md gives areaOrder in a parenthesis")
  local names = {}
  for name in listed:gsub("then the on%-demand ", ""):gmatch("%a+") do names[#names + 1] = name end
  assert_equal(table.concat(names, " "), table.concat(order, " "), "structure.md's areaOrder sentence, in the runner's order")
  local total = workflow_area_times(read_repo_text(".github/workflows/test.yml")) or 0
  assert_true(total > 500, "the workflow's area times sum (" .. total .. " s)")
  local minutes = math.floor(total / 60 + 0.5)
  for _, path in ipairs({ "AGENTS.md", "docs/checks.md", "docs/notes/test-harness/engine-check-runner.md",
      "docs/notes/engine/structure.md", "test/run_engine_check.sh" }) do
    local text = read_repo_text(path)
    assert_true(text:find("about " .. minutes .. " minutes", 1, true) ~= nil,
      path .. " says a full run takes about " .. minutes .. " minutes (the workflow's area times sum to " .. total .. " s)")
    assert_true(text:find("about 9 minutes", 1, true) == nil, path .. " still says 9 minutes")
  end
end)

-- The peak scan (#131): fileDecodes and every method of StrataFiles.sc it
-- calls allocate no array per sample and run no sclang function per sample.
-- Signal peak is a C primitive; maxItem and minItem are Collection methods
-- that call a function for every sample.
local function peak_scan_findings(text, name)
  local found = {}
  local body = sc_method_body(text, name) or ""
  for _, pattern in ipairs({ "%.abs", "[%s%(]abs%(", "copyRange", "collect", "maxItem", "minItem", "Array%s*%.%s*series%s*%(" }) do
    if body:find(pattern) then found[#found + 1] = name .. ": " .. pattern end
  end
  if body:find("FloatArray%.fill%s*%([^,]+,%s*{") then found[#found + 1] = name .. ": FloatArray.fill with a function" end
  for _, target in ipairs(stale_reads(body)) do found[#found + 1] = name .. ": stale readData " .. target end
  return found
end

-- Every use of util.scandir in sources { { path, text } }, in each
-- spelling lua_field_uses reads (#2039): { "path:line" }
local function scandir_uses(sources)
  local found = {}
  for _, source in ipairs(sources) do
    for _, use in ipairs(lua_field_uses(source.text, "util")) do
      if use.field == "scandir" then found[#found + 1] = source.path .. ":" .. line_at(source.text, use.offset) end
    end
  end
  return found
end

test("no script file lists a folder with util.scandir (#465)", function()
  -- the scanner itself (#2039: each spelling of the call)
  local probe = scandir_uses({ { path = "lib/x.lua", text = table.concat({ "util.scandir(dir)", "util . scandir(dir)",
    'util["scandir"](dir); util:scandir(dir)', "local u = util; u.scandir(dir)",
    '-- util.scandir(dir); "util.scandir"', "util.time(); myutil.scandir(dir); util.scandirs(dir)" }, "\n") } })
  assert_equal(table.concat(probe, ", "), "lib/x.lua:1, lib/x.lua:2, lib/x.lua:3, lib/x.lua:3, lib/x.lua:4",
    "each spelling is found; a comment, a string, another field and another table are not")
  local found = scandir_uses(read_lua_sources())
  assert_equal(table.concat(found, ", "), "", "util.scandir puts the folder between double quotes: list through files.lua's list_folder")
end)

test("the peak scan allocates nothing per sample", function()
  assert_equal(#peak_scan_findings("\n  caught { a = Array.series(frames, 0, channels) }", "caught"), 1,
    "caught: Array.series calls a function per frame")
  assert_equal(#peak_scan_findings("\n  allowed { a = (0, channels .. last) }", "allowed"), 0,
    "allowed: the numeric series primitive")
  assert_equal(#peak_scan_findings("\n  caught { var a; b = c.abs; }", "caught"), 1, "caught: a per-sample abs")
  assert_equal(#peak_scan_findings("\n  caught { var a; b = chunk.maxItem; }", "caught"), 1, "caught: maxItem")
  assert_equal(#peak_scan_findings("\n  caught { x = FloatArray.fill(n, { 0 }) }", "caught"), 1, "caught: a fill with a function")
  assert_equal(#peak_scan_findings("\n  caught { chunk = this.freshReadArray(8);\nfile.readData(chunk); b = chunk.peak }", "caught"), 0, "allowed: fresh reads and peak")
  local text
  for _, file in ipairs(engine_files()) do
    if file.path:match("StrataFiles%.sc$") then text = file.text end
  end
  assert_true(text ~= nil, "the engine sources hold StrataFiles.sc")
  local names, seen = { "fileDecodes" }, { fileDecodes = true }
  for called in (sc_method_body(text, "fileDecodes") or ""):gmatch("this%.([%a_][%w_]*)") do
    if not seen[called] and sc_method_body(text, called) then
      seen[called] = true
      names[#names + 1] = called
    end
  end
  assert_true(#names >= 2, "fileDecodes calls methods of StrataFiles.sc (found " .. #names .. ")")
  for _, name in ipairs(names) do
    local findings = peak_scan_findings(text, name)
    assert_equal(#findings, 0, table.concat(findings, ", "))
  end
end)

-- A norns poll has one callback: only lib/input_level.lua names the input
-- level polls (a page's layout state may fire a value, which sets nothing)
test("only lib/input_level.lua names the input polls", function()
  local offenders = {}
  for _, source in ipairs(read_lua_sources()) do
    if source.path ~= "lib/input_level.lua" then
      for line in (source.text .. "\n"):gmatch("(.-)\n") do
        if line:find("amp_in_[lr]") and not line:find("context.polls.fire", 1, true) and not line:match("^%s*%-%-") then
          offenders[#offenders + 1] = source.path
          break
        end
      end
    end
  end
  assert_equal(table.concat(offenders, " "), "", "a norns poll has one callback")
end)

-- The holders whose `event` field a module other than lib/io/ports.lua may
-- set, each by its file and the exact expression before `.event`: none is a
-- MIDI vport. A new one needs its line here, and why
local EVENT_HOLDERS = {
  ["lib/mutation.lua S.drift_metro"] = "the drift metro (metro.init), not a MIDI vport",
  ["lib/mutation.lua S.mutation_metro"] = "the mutation metro (metro.init), not a MIDI vport",
  ["lib/gestures.lua pattern.metro"] = "a gesture recorder's metro (norns' pattern_time), not a MIDI vport",
  ["lib/io/osc.lua osc"] = "norns' OSC module (osc.event), not a MIDI vport",
  ["lib/clocks.lua timer"] = "a metro the clock helper owns (own_metro), its event cleared at cleanup (#1384), not a MIDI vport",
}

-- The lines of a Lua source (at path) that break the MIDI ports' rule, which
-- is strict the other way round: (a) every assignment to a field named
-- event (`.event =`, `["event"] =`) unless its holder is in EVENT_HOLDERS;
-- (b) every assignment to midi.add or midi.remove, and every assignment
-- through midi[...]; (c) the global midi used as anything but `midi.<name>`,
-- `midi:<name>` or a `midi[...]` read (`local m = midi`, `f(midi)`,
-- `rawset(midi, ...)`). Comments and strings are skipped (the sanitized copy
-- keeps every position, so a bracket's key is read from the source)
local function midi_handler_writes(text, path)
  path = path or "lib/sample.lua"
  local code = sync_check.sanitize_lua(text)
  local breaks = {}
  local function assigned(start) return code:sub(start):match("^%s*=%s*[^=]") ~= nil end
  local function note(position) breaks[#breaks + 1] = position end
  -- (a) `.event =`: its holder, the names and dots right before it
  for first, after in code:gmatch("()%.%s*event%f[^%w_]()") do
    if assigned(after) then
      local before = code:sub(1, first - 1):match("[^\n]*$")  -- on its own line
      local holder = before:match("([%w_][%w_%.]*)%s*$")
      local ahead = holder and before:sub(1, #before - #before:match("[%w_][%w_%.]*%s*$")):match("(%S)%s*$")
      local plain = holder and not (ahead and ahead:match("[%)%]:%.]"))
      if not (plain and EVENT_HOLDERS[path .. " " .. holder]) then note(first) end
    end
  end
  -- (a) `["event"] =`, and (b) any `midi[...] =`
  for first, key_first, key_last, after in code:gmatch("()%[%s*()[\"']_*[\"']()%s*%]()") do
    local key = text:sub(key_first + 1, key_last - 2)
    if assigned(after) and key == "event" then note(first) end
  end
  for first, after in code:gmatch("%f[%w_]()midi%s*%b[]()") do
    if assigned(after) then note(first) end
  end
  -- (b) midi.add and midi.remove
  for first, after in code:gmatch("%f[%w_]()midi%s*%.%s*add%f[^%w_]()") do
    if assigned(after) then note(first) end
  end
  for first, after in code:gmatch("%f[%w_]()midi%s*%.%s*remove%f[^%w_]()") do
    if assigned(after) then note(first) end
  end
  -- (c) the global midi as a value: not a field (x.midi) or a table
  -- constructor's key ({midi = 1}, after `{` or `,`), followed by anything
  -- but `.`, `:` or `[`
  for first, after in code:gmatch("%f[%w_]()midi%f[^%w_]()") do
    local ahead = code:sub(1, first - 1):match("(%S)%s*$")
    local next_char = code:sub(after):match("^%s*(%S)")
    local key = (ahead == "{" or ahead == ",") and assigned(after)
    if ahead ~= "." and ahead ~= ":" and not key and not (next_char == "." or next_char == ":" or next_char == "[") then
      note(first)
    end
  end
  -- each position's line, once
  table.sort(breaks)
  local lines, seen = {}, {}
  for _, position in ipairs(breaks) do
    local line_start = (code:sub(1, position - 1):match(".*()\n") or 0) + 1
    local line_end = (text:find("\n", position, true) or (#text + 1)) - 1
    if not seen[line_start] then
      seen[line_start] = true
      lines[#lines + 1] = text:sub(line_start, line_end)
    end
  end
  return lines
end

test("only lib/io/ports.lua sets midi.add, midi.remove or a MIDI vport's event", function()
  -- the finder itself: each sample breaks the rule at least once
  local caught = { "midi.add = f", "midi.remove=function() end", "midi.connect(2).event = f",
    "midi.vports[port].event = nil", "S.midi_device = midi.connect(port)\nS.midi_device.event = midi_event",
    "local vport = midi.vports[3]\nvport.event = f", "S.midi_device.event = f",
    "local v = S.lib.io_ports.out(p)\nv.event = f", "for _, vport in pairs(midi.vports) do vport.event = nil end",
    "for port, each in ipairs(midi.vports) do\n  each.event = nil", 'midi["add"] = f', "midi['remove'] = f",
    'midi [ "add" ] = f', "S.lib.io_ports.out(p).event = f", "local dev = S.midi_device\ndev.event = f",
    "local vp = midi.vports\nvp[1].event = nil", "local m = midi\nm.add = f", "x = midi", "rawset(midi, 'add', f)",
    "local ports = {midi}", 'v["event"] = f', "S.drift_metro.event = f", "x.y.S.drift_metro.event = f",
    "f().S.drift_metro.event = f", "midi = {}", "end\nmidi = f" }
  for _, sample in ipairs(caught) do
    assert_true(#midi_handler_writes(sample) >= 1, "a break found in: " .. sample)
  end
  assert_equal(midi_handler_writes("local m = midi\nm.add = f")[1], "local m = midi", "the alias is the break")
  local allowed = table.concat({ "if midi.add == f then end", "-- midi.add = f", "local dev = midi.connect(1)",
    "dev:note_on(60, 100, 1)", "x = midi.vports[1].event", 'if midi["add"] == f then end',
    "local v = S.lib.io_ports.out(p)", "v:note_on(60, 100, 1)", "for _, vport in pairs(midi.vports) do n = n + 1 end",
    'print("midi connected: " .. name)', "S.lib.midi_in.reconcile()", "local midi_device = 1",
    "max = #midi.vports", "if x.event == f then end", "S.drift_metro.event = drift_update", "t = {midi = 90,",
    "  seq = true, midi = true}", "S.drift_metro = metro.init()", "S.drift_metro:start()",
    "S.drift_metro.event = drift_update" }, "\n")
  assert_equal(table.concat(midi_handler_writes(allowed, "lib/mutation.lua"), " | "), "",
    "reads, comments, strings, fields named midi and the listed holders are not")
  local offenders = {}
  for _, source in ipairs(read_lua_sources()) do
    if source.path ~= "lib/io/ports.lua" then
      for _, line in ipairs(midi_handler_writes(source.text, source.path)) do
        offenders[#offenders + 1] = source.path .. ": " .. line
      end
    end
  end
  assert_equal(table.concat(offenders, "\n"), "", "one module owns the MIDI ports")
end)

-- #700: a mod may put a facade in the global midi (nbout's vports is a
-- fresh copy with a seventeenth entry of its own), so outside
-- lib/io/ports.lua no module reads the MIDI ports through the global: it
-- asks S.lib.io_ports (PORTS.count, out, device). midi_port_reads(text)
-- lists the lines of a Lua source that name midi.vports, midi.devices or
-- midi.connect, as a field (`.`, `:`) or a `midi["..."]` key; comments,
-- strings and fields named midi (`x.midi.vports`) are skipped, and the
-- global given another name is the rule above's
local MIDI_PORT_FIELDS = { vports = true, devices = true, connect = true }
local function midi_port_reads(text)
  local code = sync_check.sanitize_lua(text)
  local breaks = {}
  -- the global midi: not a field (x.midi), a key of its own is read below
  local function global_at(first)
    return code:sub(1, first - 1):match("(%S)%s*$") ~= "."
  end
  for first, name in code:gmatch("%f[%w_]()midi%s*[%.:]%s*([%w_]+)") do
    if MIDI_PORT_FIELDS[name] and global_at(first) then breaks[#breaks + 1] = first end
  end
  for first, key_first, key_last in code:gmatch("%f[%w_]()midi%s*%[%s*()[\"']_*[\"']()%s*%]") do
    if MIDI_PORT_FIELDS[text:sub(key_first + 1, key_last - 2)] and global_at(first) then breaks[#breaks + 1] = first end
  end
  table.sort(breaks)
  local lines, seen = {}, {}
  for _, position in ipairs(breaks) do
    local line_start = (code:sub(1, position - 1):match(".*()\n") or 0) + 1
    local line_end = (text:find("\n", position, true) or (#text + 1)) - 1
    if not seen[line_start] then
      seen[line_start] = true
      lines[#lines + 1] = text:sub(line_start, line_end)
    end
  end
  return lines
end

test("only lib/io/ports.lua reads norns' MIDI ports (#700)", function()
  local caught = { "local v = midi.vports[1]", "n = #midi.vports", "S.midi_device = midi.connect(port)",
    "for _, d in pairs(midi.devices) do end", "midi . vports [2]:cc(1, 2, 3)", "midi:connect(1)",
    'local v = midi["vports"]', "midi['connect'](1)", 'midi [ "devices" ]', "f(midi.vports)" }
  for _, sample in ipairs(caught) do
    assert_true(#midi_port_reads(sample) >= 1, "a read found in: " .. sample)
  end
  local allowed = table.concat({ "local msg = midi.to_msg(data)", "local bytes = midi.to_data(msg)",
    "S.midi_device = S.lib.io_ports.out(port)", "-- midi.vports[1]", 'print("midi.connect(1)")',
    "x.midi.vports[1] = 1", "context.midi.connect(1)", "S.midi_devices = 1", "local midi_vports = 2",
    "max = S.lib.io_ports.PORTS.count", 'if midi["to_msg"] then end' }, "\n")
  assert_equal(table.concat(midi_port_reads(allowed), " | "), "", "the pure functions, comments, strings and fields")
  local offenders = {}
  for _, source in ipairs(read_lua_sources()) do
    if source.path ~= "lib/io/ports.lua" then
      for _, line in ipairs(midi_port_reads(source.text)) do offenders[#offenders + 1] = source.path .. ": " .. line end
    end
  end
  assert_equal(table.concat(offenders, "\n"), "", "the ports are read through S.lib.io_ports")
end)

-- 3.6 (design §2.3): a rig setting changes only from a row of the IO page,
-- never from a PSET, a scene, a controller, OSC or a Teletype call. So
-- outside lib/pages/io.lua and lib/io/rig.lua the module is only read:
-- rig_misuses(text) lists each place in a Lua source (comments and strings
-- blanked, sync_check's sanitize_lua) where the token io_rig is neither
-- (i) followed by .get(, .text(, .on_change( or .RIG, nor (ii) the whole
-- right-hand side of `local <name> = <chain>.io_rig` (or <chain>["io_rig"]),
-- and each later use of such a <name> that is not followed by one of the
-- four; a string holding exactly io_rig anywhere but a short-quoted index
-- ([[io_rig]] included) is one too. Two spellings name something else and
-- pass: a number keyed io_rig (the order's own line in lib/constants.lua;
-- its one reader, START_ORDER.io_rig, is in lib/io/rig.lua) and
-- strata.lua's include
local RIG_READS = { "get%s*%(", "text%s*%(", "on_change%s*%(", "RIG%f[^%w_]" }
local function rig_misuses(text)
  local code = h.sync_check.sanitize_lua(text)
  local found = {}
  local function add(position, what)
    local _, newlines = code:sub(1, position):gsub("\n", "")
    found[#found + 1] = "line " .. (newlines + 1) .. ": " .. what
  end
  local function reads(after)
    for _, read in ipairs(RIG_READS) do
      if code:find("^%s*%.%s*" .. read, after) then return true end
    end
    return false
  end
  -- A string holding exactly io_rig: the blanked code keeps its opening
  -- quote there (a comment's is blank, another string's an underscore).
  -- Short-quoted as an index (["io_rig"]) it becomes .io_rig, padded to the
  -- same length; anywhere else, and every long-bracket one, is a misuse
  for start, quote, finish in text:gmatch("()([\"'])io_rig%2()") do
    if code:sub(start, start) == quote then
      local open = code:sub(1, start - 1):match("()%[%s*$")
      local close = code:match("^%s*%]()", finish)
      if open and close then
        code = code:sub(1, open - 1) .. ".io_rig" .. string.rep(" ", close - open - 7) .. code:sub(close)
      else
        add(start, 'a string "io_rig"')
      end
    end
  end
  for start in text:gmatch("()%[=*%[io_rig%]=*%]") do
    if code:sub(start, start) == '"' then add(start, "a long-bracket string io_rig") end
  end
  local aliases = {}
  for start, finish in code:gmatch("()%f[%w_]io_rig%f[^%w_]()") do
    local chain_start = start
    while chain_start > 1 and code:sub(chain_start - 1, chain_start - 1):match("[%w_%.]") do
      chain_start = chain_start - 1
    end
    local chain = code:sub(chain_start, finish - 1)
    local dotted = chain:find("%.io_rig$") ~= nil
    local line_before = code:sub(1, chain_start - 1):match("[^\n]*$")
    local alias = line_before:match("^%s*local%s+([%a_][%w_]*)%s*=%s*$")
    local statement_ends = code:find("^[ \t]*\n", finish) or code:find("^[ \t]*;", finish)
      or code:find("^%s*$", finish)
    if reads(finish) then
      -- (i) a read
    elseif dotted and alias and statement_ends then
      -- (ii) local <name> = <chain>.io_rig
      aliases[#aliases + 1] = { name = alias, from = finish }
    elseif not dotted and code:find("^%s*=%s*%d", finish) then
      -- io_rig = 85: the order's own line
    elseif chain == "S.lib.io_rig" and line_before == "" and code:find("^%s*=%s*include%s*%(", finish) then
      -- strata.lua's include
    else
      add(start, chain .. " used other than to read")
    end
  end
  -- each later use of a name the module was given must read too (the name
  -- as a field of something else, x.rig, is another thing)
  for _, alias in ipairs(aliases) do
    for start, finish in code:gmatch("()%f[%w_]" .. alias.name .. "%f[^%w_]()") do
      local field = code:sub(1, start - 1):find("[%.:]%s*$")
      if start > alias.from and not field and not reads(finish) then
        add(start, alias.name .. " (the rig module) used other than to read")
      end
    end
  end
  return found
end

test("the rig guard catches every way to reach set or step, and only those", function()
  local caught = {
    'S.lib.io_rig.set("ii_bus", "strata")',
    'S.lib.io_rig.step("e16_port", 1)',
    'S.lib.io_rig .set ("ii_bus", "off")',
    'S.lib.io_rig\n  .step("osc_port", 1)',
    'S.lib["io_rig"].set("ii_bus", "off")',
    "S.lib[ 'io_rig' ].step(\"osc_port\", 1)",
    'local rig = S.lib.io_rig\nrig.set("ii_bus", "off")',
    'local rig = S.lib.io_rig\nlocal function f() rig.step("e16_port", 1) end',
    'local rig = S.lib.io_rig\nother(rig)',
    'local rig = S.lib.io_rig\nlocal again = rig\nagain.set("ii_bus", "off")',
    'local set = S.lib.io_rig.set\nset("ii_bus", "off")',
    'other(S.lib.io_rig)',
    'local rig = rawget(S.lib, "io_rig")',
    'local a, rig = 1, S.lib.io_rig',
    'rig_global = S.lib.io_rig',
    'local t = {\n  rig = S.lib.io_rig\n}\nt.rig.set("ii_bus", "off")',
    'local t = { rig = S.lib.io_rig }',
    'S.lib[ [[io_rig]] ].set("ii_bus", "off")',
    'S.lib[ [==[io_rig]==] ].step("e16_port", 1)',
    'local rig = S.lib.io_rig\nf(1, rig)',
    'local rig = S.lib.io_rig\nreturn rig',
    'return S.lib.io_rig',
    'local START_ORDER = S.lib\nSTART_ORDER.io_rig.set("ii_bus", "off")',
    'x.START_ORDER.io_rig.step("e16_port", 1)',
  }
  local missed = {}
  for _, sample in ipairs(caught) do
    if #rig_misuses(sample) == 0 then missed[#missed + 1] = sample end
  end
  assert_equal(table.concat(missed, " | "), "", "every sample caught")
  local allowed = {
    'local bus = S.lib.io_rig.get("ii_bus")',
    'if S.lib.io_rig.get ("e16_port") > 0 then end',
    'local rig = S.lib.io_rig\nlocal port = rig.get("e16_port")\nrig.on_change("e16_port", f)\nlocal t = rig.text("ii_bus")',
    'local rig = S.lib.io_rig  -- the rig settings\nlocal function f() return rig.get("ii_bus") end',
    'for _, key in ipairs(S.lib.io_rig.RIG.order) do end',
    'S.lib["io_rig"].get("ii_bus")',
    '-- S.lib.io_rig.set("ii_bus", "strata") in a comment',
    'print("S.lib.io_rig.set(")',
    'S.lib.io_rig = include("lib/io/rig")(S)',
    'local io_rig_save = S.constants.CLEANUP_ORDER.io_rig_save',
  }
  local refused = {}
  for _, sample in ipairs(allowed) do
    local found = rig_misuses(sample)
    if #found > 0 then refused[#refused + 1] = sample .. " (" .. table.concat(found, "; ") .. ")" end
  end
  assert_equal(table.concat(refused, " | "), "", "every allowed sample passes")
end)

test("only the IO page changes a rig setting", function()
  local allowed = { ["lib/pages/io.lua"] = true, ["lib/io/rig.lua"] = true }
  local seen = 0
  for _, source in ipairs(h.read_lua_sources()) do
    if (source.path == "strata.lua" or source.path:match("^lib/")) and not allowed[source.path] then
      seen = seen + 1
      assert_equal(table.concat(rig_misuses(source.text), "; "), "",
        source.path .. ": only the IO page changes a rig setting (read it with get, text, on_change or RIG)")
    end
  end
  assert_true(seen > 50, "the script's sources were read (" .. seen .. ")")
end)

end
