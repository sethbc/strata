-- lib/data_files.lua
-- Strata's data files (S.lib.data_files): scenes.data, buffers.data and
-- grids.data (lib/grid/core.lua's rotations) are written and read here, and
-- nowhere else. Their layout is norns'
-- tab.save's (lib/tabutil.lua), so every earlier Strata (which reads with
-- tab.load) reads what this writes, and the reader is a parser of exactly
-- that layout, so a file is never run as Lua (#464):
--   encode(value)        the text, each table's keys in a fixed order (the
--                        same value always gives the same bytes)
--   decode(text)         the value, or nil and what is wrong
--   write(path, value)   the text to <path>.part, each step checked, then
--                        renamed over path; nothing is written when path
--                        already holds the same bytes (#301)
--   read(path)           the value of the file at path; nil and "missing";
--                        or nil, "unreadable" and why
--   read_text(path)      a file's bytes, or nil
--   set_aside(path, s)   rename path to its first free backup name (a
--                        load's backup of the live scenes: the names kept
--                        in time order, and one backup giving way when
--                        every name is taken, #1385)
--   problems()           the files with a problem this session, as read,
--                        set_aside and write found them (3.9, #895), for
--                        SETUP's rows
-- See docs/notes/lua/data-files.md.

return function(S)
  local M = {}
  -- no such file or directory on norns: the one errno that means a missing
  -- file (M.ENOENT, read by lib/side_files.lua and lib/factory.lua too)
  local ENOENT = 2
  M.ENOENT = ENOENT

  local DATA_FILES = {
    -- a larger file is not read: 3.9's 4a tripled it from 4 MB, keeping it
    -- 3.8 times the largest scenes file (3.4 times 2c's 1.25 MB, before
    -- every letter)
    max_bytes = 12 * 1024 * 1024,
    -- the most tables a file may hold: four times the cap before 3.4's
    -- review (8192), 4.66 times the largest scenes file of 3.9's 2c (7026;
    -- 3.8's was 6898), then tripled by 3.9's 4a to stay over four times
    -- it (5.05), so a player's full file always loads and later releases'
    -- blocks have room (a file the reader refuses is set aside and its
    -- scenes do not load). It bounds
    -- what a hostile file can make the reader build: each table costs
    -- about 70-100 bytes, so about 9 MB for the tables themselves
    max_tables = 98304,
    -- the tables of the largest scenes file this version writes: 16 full
    -- scenes (every step of every voice with every attribute, every macro
    -- target, every matrix routing and every LFO home routing set, 3.9's
    -- 2c, every lane of every voice at its own length, and 4a, every
    -- letter of every voice full; 3,278,194 bytes on Lua, 3,271,986 on
    -- LuaJIT, as matrix_test.lua writes it).
    -- test/unit/matrix_test.lua writes it and
    -- checks it holds no more; test/unit/data_files_test.lua checks
    -- max_tables keeps at least four times it. Raise it with a release that
    -- adds scene tables, and max_tables with it
    largest_scenes_tables = 19474,
    backups = 9,  -- the backup names: <file><suffix>, then <file><suffix>.2 ... .9
  }
  M.DATA_FILES = DATA_FILES

  -- A number, string or boolean as tab.save writes it (a string through %q,
  -- the others through tostring); nil for anything else
  local function scalar_text(value)
    local kind = type(value)
    if kind == "string" then return string.format("%q", value) end
    if kind == "number" or kind == "boolean" then return tostring(value) end
    return nil
  end

  -- tab.save's text for a table: "return {", then each table reached from
  -- value as "-- Table: {n}" and "{ ... },", a table value as "{n}", then
  -- "}". Per table the array part (ipairs) comes first, then the other keys
  -- in a fixed order (numbers ascending, strings ascending, false, true),
  -- and tables are numbered in the order first reached, so the same value
  -- always gives the same bytes whatever order its keys were set in (what
  -- lets write tell an unchanged file; tab.save follows pairs). A function
  -- or userdata value and a table key are left out (Strata's data has
  -- none; tab.save leaves the first out)
  function M.encode(value)
    assert(type(value) == "table", "encode: not a table")
    local tables, lookup, out = {value}, {[value] = 1}, {"return {\n"}
    local function item_text(item)
      if type(item) ~= "table" then return scalar_text(item) end
      local number = lookup[item]
      if not number then
        number = #tables + 1
        tables[number] = item
        lookup[item] = number
      end
      return "{" .. number .. "}"
    end
    local index = 0
    while index < #tables do
      index = index + 1
      local current = tables[index]
      out[#out + 1] = "-- Table: {" .. index .. "}\n{\n"
      local listed = 0
      for position, item in ipairs(current) do
        listed = position
        local text = item_text(item)
        if text then out[#out + 1] = "   " .. text .. ",\n" end
      end
      local numbers, strings, booleans = {}, {}, {}
      for key in pairs(current) do
        local kind = type(key)
        if kind == "string" then
          strings[#strings + 1] = key
        elseif kind == "number" then
          -- past the array part (a whole key inside it is written above)
          if not (key >= 1 and key <= listed and key % 1 == 0) then numbers[#numbers + 1] = key end
        elseif kind == "boolean" then
          booleans[#booleans + 1] = key
        end
      end
      table.sort(numbers)
      table.sort(strings)
      if #booleans == 2 then booleans = {false, true} end
      for _, keys in ipairs({numbers, strings, booleans}) do
        for _, key in ipairs(keys) do
          local text = item_text(current[key])
          if text then out[#out + 1] = "   [" .. scalar_text(key) .. "]=" .. text .. ",\n" end
        end
      end
      out[#out + 1] = "},\n"
    end
    out[#out + 1] = "}"
    return table.concat(out)
  end

  -- What %q writes after a backslash, besides digits (\n and \r are older
  -- Lua's)
  local ESCAPES = {['"'] = '"', ["\\"] = "\\", ["\n"] = "\n", n = "\n", r = "\r"}

  -- The value tab.save's text holds, or nil and what is wrong (with the byte
  -- it was found at). A parser of exactly that layout: "return {", then per
  -- table a "-- Table: {n}" comment and "{ ... },", each entry a value or
  -- [key]=value, each key or value a number, a %q string, true, false, inf,
  -- -inf, nan, -nan or a table reference {n}; then "}". Spaces, newlines and
  -- "--" comments may stand between tokens. Nothing in the text is run, so a
  -- file can call nothing and loop nowhere, reading takes time in proportion
  -- to its length, at most DATA_FILES.max_tables tables are made, and
  -- nothing is raised
  function M.decode(text)
    if type(text) ~= "string" then return nil, "not text" end
    local max_tables = DATA_FILES.max_tables
    local position = 1
    -- tables[n] is the file's table n, made when it is first read or first
    -- named by a reference (a reference may name a later table, or its own),
    -- so a reference is the table itself and nothing is linked afterward
    local tables, highest_named = {}, 0
    local function fail(what) error({problem = what .. " at byte " .. position}, 0) end
    local function numbered_table(number)
      if number < 1 then fail("reference to a missing table {" .. number .. "}") end
      if number > max_tables then fail("more than " .. max_tables .. " tables") end
      local found = tables[number]
      if not found then
        found = {}
        tables[number] = found
      end
      return found
    end

    -- past spaces, newlines and "--" comments
    local function skip()
      while true do
        local _, last = text:find("^%s+", position)
        if last then position = last + 1 end
        if text:sub(position, position + 1) == "--" then
          local line_end = text:find("\n", position, true)
          position = (line_end or #text) + 1
        elseif not last then
          return
        end
      end
    end
    local function at(literal)
      skip()
      return text:sub(position, position + #literal - 1) == literal
    end
    local function expect(literal)
      if not at(literal) then fail("expected " .. literal) end
      position = position + #literal
    end

    -- One escape: a backslash's character and the (up to two) digits after
    -- it. A digit starts a decimal escape of up to three digits; any other
    -- character keeps the digits after it as they are
    local function unescape(escaped, digits)
      if escaped:find("^%d") then
        local code = tonumber(escaped .. digits)
        if code > 255 then fail("bad escape") end
        return string.char(code)
      end
      local plain = ESCAPES[escaped]
      if not plain then fail("bad escape") end
      return plain .. digits
    end

    -- A string from the opening quote to the next unescaped one: its text is
    -- taken whole and unescaped in one pass, so an escape costs no table
    local function quoted()
      local first = position + 1  -- after the opening quote
      local cursor = first
      while true do
        local stop = text:find('["\\\n]', cursor)
        if not stop then fail("unfinished string") end
        local found = text:sub(stop, stop)
        if found == '"' then
          position = stop + 1
          local raw = text:sub(first, stop - 1)
          if not raw:find("\\", 1, true) then return raw end
          return (raw:gsub("\\(.)(%d?%d?)", unescape))
        end
        if found == "\n" then
          position = stop
          fail("unfinished string")
        end
        cursor = stop + 2  -- past the backslash and the character it escapes
      end
    end

    -- A table reference {n}: the table itself
    local function reference()
      expect("{")
      skip()
      local digits = text:match("^%d+", position)
      if not digits then fail("expected a table number") end
      position = position + #digits
      expect("}")
      local number = tonumber(digits)
      local found = numbered_table(number)
      if number > highest_named then highest_named = number end
      return found
    end

    local function scalar()
      skip()
      local first = text:sub(position, position)
      if first == '"' then return quoted() end
      if first == "{" then return reference() end
      local word = text:match("^%-?%a+", position)
      if word then
        if text:find("^[%w_]", position + #word) then fail("unexpected word") end
        if word == "true" then position = position + #word; return true end
        if word == "false" then position = position + #word; return false end
        -- what tostring writes for the numbers that have no literal
        if word == "inf" then position = position + #word; return math.huge end
        if word == "-inf" then position = position + #word; return -math.huge end
        if word == "nan" or word == "-nan" then position = position + #word; return 0 / 0 end
        fail("unexpected word")
      end
      local number_text = text:match("^%-?[%d%.]+[eE][%+%-]?%d+", position) or text:match("^%-?[%d%.]+", position)
      local number = number_text and tonumber(number_text)
      if not number then fail("expected a value") end
      position = position + #number_text
      return number
    end

    -- One table's entries, into target. A positional value takes the next
    -- index and wins over a keyed entry for the same index, wherever that
    -- stands, as in a table constructor
    local function entries(target)
      local listed = 0
      expect("{")
      while not at("}") do
        if at("[") then
          position = position + 1
          local key = scalar()
          expect("]")
          expect("=")
          local value = scalar()
          if key ~= key then fail("a NaN key") end
          if not (type(key) == "number" and key >= 1 and key <= listed and key % 1 == 0) then target[key] = value end
        else
          listed = listed + 1
          target[listed] = scalar()
        end
        expect(",")
      end
      expect("}")
    end

    local ok, result = pcall(function()
      local count = 0
      expect("return")
      expect("{")
      while not at("}") do
        count = count + 1
        entries(numbered_table(count))
        expect(",")
      end
      expect("}")
      skip()
      if position <= #text then fail("text after the end") end
      if count == 0 then fail("no table") end
      if highest_named > count then fail("reference to a missing table {" .. highest_named .. "}") end
      return tables[1]
    end)
    if ok then return result end
    if type(result) == "table" and result.problem then return nil, result.problem end
    return nil, "cannot be decoded (" .. tostring(result) .. ")"
  end

  -- A file's bytes, or nil when it cannot be read
  local function read_text(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return type(text) == "string" and text or nil
  end
  M.read_text = read_text

  -- What is known of each data file this session (3.9, #895, plan ruling
  -- 8: every data file is read and written here, so its problem is kept
  -- here and no reader changes), by path: load_problem, nil, "unreadable"
  -- (the last read could not parse it) or "set aside" (it parsed, and its
  -- reader set it aside, for a cause this module does not know: another
  -- version, a refused shape, or voices.data's damaged presets kept, #848;
  -- so no cause is named); backup, the name it was set aside under (nil:
  -- still in place); write_problem, nil or "not saved" (the last write
  -- failed); written, whether a write that worked came after the last read
  -- (a set_aside then keeps a file on purpose, as the scenes before a PSET
  -- load do, and is no problem). order: the paths in the order each was
  -- first read, written or set aside. The files whose modules keep their own record (own_records, in
  -- Strata's data folder: S.scene_file, S.buffer_file) get none here (one
  -- fact, one record)
  local known = {records = {}, order = {}, own_records = {"scenes.data", "buffers.data"}}

  -- path's record, made at its first use; nil for a file whose module
  -- keeps its own (the folder is the scenes' scene_data_dir, read at call
  -- time: lib/scenes.lua loads after this module)
  local function record_of(path)
    local scenes = S.lib.scenes
    for _, file in ipairs(known.own_records) do
      if scenes and path == scenes.scene_data_dir .. file then return nil end
    end
    local record = known.records[path]
    if not record then
      record = {}
      known.records[path] = record
      known.order[#known.order + 1] = path
    end
    return record
  end

  -- A read's outcome: one that could not parse the file keeps it as
  -- unreadable and in place; a value ends the file's problems, as a scenes
  -- load does; no file keeps a set-aside's row (its backup is still on the
  -- card, as a write keeps it, #868's rule) and ends any other
  local function note_read(path, problem)
    local record = record_of(path)
    if not record then return end
    record.write_problem, record.written = nil, false
    if problem == "missing" and record.backup then return end
    record.load_problem = problem == "unreadable" and "unreadable" or nil
    record.backup = nil
  end

  -- The files with a problem, in the order each was first read, written or
  -- set aside (the start steps read most of them first): a list of
  -- {file = <path>, problem = "not saved" (the last write failed),
  -- "unreadable" (the last read could not parse it) or "set aside" (it
  -- parsed and its reader set it aside), backup = <the name it was set
  -- aside under>, or nil while it is in place}. A copy; SETUP draws a row
  -- for each (lib/pages/setup.lua). Never scenes.data or buffers.data in
  -- Strata's data folder, whose modules keep their own records
  function M.problems()
    local list = {}
    for _, path in ipairs(known.order) do
      local record = known.records[path]
      local problem = record.write_problem or record.load_problem
      if problem then list[#list + 1] = {file = path, problem = problem, backup = record.backup} end
    end
    return list
  end

  -- Only ENOENT means a missing file. Other open errors, like a read or
  -- decode failure, must reach the caller's unreadable-file handling.
  -- A caller that must recheck the same file during one operation can pass
  -- an empty snapshot, then pass it again. Both reads check the file and
  -- the size cap; only identical bytes reuse the first decoded table.
  local function read_value(path, snapshot)
    local file, open_error, errno = io.open(path, "rb")
    if not file then
      if errno == ENOENT then return nil, "missing" end
      return nil, "unreadable", open_error
    end
    local size = file:seek("end")
    if type(size) ~= "number" or size > DATA_FILES.max_bytes then
      file:close()
      return nil, "unreadable", "larger than " .. DATA_FILES.max_bytes .. " bytes"
    end
    if not file:seek("set", 0) then
      file:close()
      return nil, "unreadable", "cannot seek to beginning"
    end
    -- Another writer may have appended after the seek. Read only the
    -- measured length and probe one byte for EOF before trusting it.
    local text, read_error = file:read(size)
    local extra, probe_error = file:read(1)
    file:close()
    if read_error or probe_error then return nil, "unreadable", "cannot be read" end
    text = text or ""  -- a counted read at EOF can return nil even for a zero-byte file
    if #text ~= size or extra then return nil, "unreadable", "size changed during read" end
    if snapshot and snapshot.path == path and snapshot.text == text then return snapshot.value end
    local value, problem = M.decode(text)
    if value == nil then return nil, "unreadable", problem end
    if snapshot and not snapshot.path then
      snapshot.path, snapshot.text, snapshot.value = path, text, value
    end
    return value
  end
  function M.read(path, snapshot)
    local value, problem, why = read_value(path, snapshot)
    note_read(path, problem)
    return value, problem, why
  end

  -- Write text to <path>.part and rename it over path. The open, write,
  -- flush, close and rename are each checked (a full card often fails only
  -- at the flush or close); on any failure the .part file is removed and
  -- path is left as it was. true, or false and what failed
  local function replace_file(path, text)
    local part_path = path .. ".part"
    local file, problem = io.open(part_path, "wb")
    if not file then return false, tostring(problem) end
    local written, write_problem = file:write(text)
    local flushed, flush_problem
    if written then flushed, flush_problem = file:flush() end
    local closed, close_problem = file:close()
    if not (written and flushed and closed) then
      os.remove(part_path)
      return false, tostring(write_problem or flush_problem or close_problem or "the write failed")
    end
    local renamed, rename_problem = os.rename(part_path, path)
    if not renamed then
      os.remove(part_path)
      return false, tostring(rename_problem)
    end
    return true
  end

  -- Save value as the file at path: true and "written"; true and
  -- "unchanged" when path already holds exactly encode(value) (nothing is
  -- opened for writing, so an exit or a repeated save with nothing new
  -- costs the card no write); or false and what failed (path then holds
  -- what it held before, whole)
  -- Each write's outcome is kept (problems()): a failure is the write's
  -- problem; one that works ends it and an unreadable file still in place
  -- (this write replaced it); one set aside keeps its row (#868's rule)
  local function note_write(path, done)
    local record = record_of(path)
    if not record then return end
    if not done then
      record.write_problem = "not saved"
      return
    end
    record.written, record.write_problem = true, nil
    if not record.backup then record.load_problem = nil end
  end

  local function holds_text(path, text)
    local file = io.open(path, "rb")
    if not file then return false end
    -- A mismatched size needs no read. Allow one extra byte to detect a
    -- file that grows after the size check without reading all of it.
    local same = file:seek("end") == #text and file:seek("set", 0) == 0
      and file:read(#text + 1) == text
    file:close()
    return same
  end

  -- A caller that just encoded value for comparison can publish those
  -- same bytes. Ordinary callers give only the table to encode.
  function M.write(path, value, encoded)
    local text = encoded or M.encode(value)
    if holds_text(path, text) then
      note_write(path, true)
      return true, "unchanged"
    end
    local done, problem = replace_file(path, text)
    note_write(path, done)
    if not done then return false, problem end
    return true, "written"
  end

  -- The backup names of path: path .. suffix, then path .. suffix .. ".2"
  -- ... up to DATA_FILES.backups
  local function backup_name(path, suffix, number)
    return path .. suffix .. (number > 1 and ("." .. number) or "")
  end

  -- A POSIX rename to the same name checks the directory entry without
  -- opening it or following a symbolic link. Only ENOENT is a free name.
  local function name_is_free(name)
    local occupied, problem, errno = os.rename(name, name)
    if occupied then return false end
    if errno == ENOENT then return true end
    return nil, problem
  end
  M.name_is_free = name_is_free  -- lib/factory.lua takes a kept scenes name as set_aside does (#2079)
  local ALL_TAKEN = "every backup name is taken"
  local function free_backup_name(path, suffix)
    for number = 1, DATA_FILES.backups do
      local candidate = backup_name(path, suffix, number)
      local free, problem = name_is_free(candidate)
      if free then return candidate end
      if free == nil then return nil, problem end
    end
    return nil, ALL_TAKEN
  end

  -- #1385: when every name is taken, a set-aside that may give way drops
  -- one backup. Whether name is a file that can be read (a folder, a link
  -- to nothing or a file that cannot be opened is no candidate: it keeps
  -- its name)
  local function readable_file(name)
    local file = io.open(name, "rb")
    if not file then return false end
    local _, problem = file:read(1)  -- a folder opens, then reads with an error
    file:close()
    return problem == nil
  end

  -- Whether two readable files hold the same bytes: the sizes first, then
  -- the bytes in chunks, so no whole file is held. A read that fails, or
  -- bytes that do not add up to the size, is no match (fix round 1)
  local COMPARE_CHUNK_BYTES = 64 * 1024
  local function same_bytes(first_name, second_name)
    local first, second = io.open(first_name, "rb"), io.open(second_name, "rb")
    local size = first and first:seek("end")
    local same = first ~= nil and second ~= nil and type(size) == "number" and size == second:seek("end")
      and first:seek("set", 0) == 0 and second:seek("set", 0) == 0
    local counted = 0
    while same do
      local a, a_problem = first:read(COMPARE_CHUNK_BYTES)
      local b, b_problem = second:read(COMPARE_CHUNK_BYTES)
      if a_problem or b_problem or a ~= b then
        same = false
      elseif a == nil then
        same = counted == size
        break
      else
        counted = counted + #a
      end
    end
    if first then first:close() end
    if second then second:close() end
    return same
  end

  -- The backup that gives way, its number and why: the oldest (lowest
  -- number, fill_in_order keeping the names in time order) that holds the same bytes as a
  -- later backup or as path ("copy": nothing is lost), else the oldest
  -- readable file ("oldest"); nil when no name holds a readable file
  local function backup_to_give_way(path, names)
    local readable = {}
    for number, name in ipairs(names) do readable[number] = readable_file(name) end
    for number = 1, #names do
      if readable[number] then
        if same_bytes(names[number], path) then return number, "copy" end
        for later = number + 1, #names do
          if readable[later] and same_bytes(names[number], names[later]) then return number, "copy" end
        end
      end
    end
    for number = 1, #names do
      if readable[number] then return number, "oldest" end
    end
    return nil
  end

  -- A load's set-aside with a name free (fix round 1, finding 1): the
  -- names stay in time order, the lowest number the oldest, whatever freed
  -- a name (a hand, an older Strata). Each taken name moves down into the
  -- lowest free one, in order (every rename goes into a free name, so
  -- nothing is replaced), then path is renamed straight to the name after
  -- the last. A move that fails stops the moves: path then goes after the
  -- highest name still taken, or into the lowest gap when that is the
  -- last name (out of order, nothing lost). The name path landed under,
  -- or nil and why (path still in place)
  local function fill_in_order(path, names)
    local taken = {}
    for number, name in ipairs(names) do
      local free, problem = name_is_free(name)
      if free == nil then return nil, problem end
      if not free then taken[#taken + 1] = number end
    end
    local filled = 0
    for index, number in ipairs(taken) do
      if number ~= index and not os.rename(names[number], names[index]) then break end
      filled = index
    end
    local highest = filled == #taken and #taken or taken[#taken]
    local landing = highest < #names and names[highest + 1] or names[filled + 1]
    local landed, problem = os.rename(path, landing)
    if not landed then return nil, tostring(problem) end
    return landing
  end

  -- A load's set-aside with every name taken: names[victim] gives way, and
  -- path lands as the newest name (fix round 1, finding 2: path keeps its
  -- own name until its one rename straight to its backup name, so a stop
  -- at any step leaves it under a name no start deletes). The victim moves
  -- first to <file><suffix>.dropped (a failure leaves all as it was; a
  -- stop leaves it there, the ruled loss, replaced or removed by the next
  -- give-way), then each later name moves down one into the name just
  -- freed, then path is renamed to the last name, then the victim's copy
  -- is removed. A move that fails puts the moved names back and the
  -- victim in its place, as far as it can: the rollback stops at its first
  -- move that fails, which leaves a gap or the victim in .dropped, and
  -- nothing lost. Every move of the shift, its rollback and path's goes
  -- only into a name found free just before it (move_into_free: a POSIX
  -- rename replaces its target, so a name taken whatever failed before is
  -- never renamed onto; fix round 2). The name path landed under, or nil
  -- and why
  local function move_into_free(from, to)
    local free, problem = name_is_free(to)
    if not free then return nil, problem or (to .. " is taken") end
    local moved, move_problem = os.rename(from, to)
    if not moved then return nil, tostring(move_problem) end
    return true
  end
  local function give_way(path, names, victim)
    local dropped = names[1] .. ".dropped"
    local moved, problem = os.rename(names[victim], dropped)
    if not moved then return nil, tostring(problem) end
    -- names[victim + 1 .. last + 1] had moved down one: back up, then the
    -- victim back, stopping at the first move that fails
    local function undo(last)
      for number = last, victim, -1 do
        if not move_into_free(names[number], names[number + 1]) then return end
      end
      move_into_free(dropped, names[victim])
    end
    for number = victim, #names - 1 do
      local shifted, shift_problem = move_into_free(names[number + 1], names[number])
      if not shifted then
        undo(number - 1)
        return nil, shift_problem
      end
    end
    local landed, land_problem = move_into_free(path, names[#names])
    if not landed then
      undo(#names - 1)
      return nil, land_problem
    end
    os.remove(dropped)
    return names[#names]
  end

  -- Move path out of the way, to its first free backup name: that name, or
  -- nil and why (every name taken, or a lookup or rename failed; path is still
  -- in place). A file set aside after its read (its reader could not use
  -- it) is kept (problems()), under its backup's name or in place when it
  -- could not be moved: unreadable when the read could not parse it,
  -- "set aside" when it parsed (its reader's cause is not passed); one
  -- this session wrote since (a write that worked) is kept on purpose and
  -- is no problem
  local function note_set_aside(path, backup)
    local record = record_of(path)
    if not record or record.written then return end
    record.load_problem = record.load_problem == "unreadable" and "unreadable" or "set aside"
    record.backup = backup
  end

  -- may_give_way (#1385, a load's backup of the live scenes): the names
  -- kept in time order (fill_in_order) and, with every name taken, one
  -- backup giving way (backup_to_give_way, give_way), a third value saying
  -- which: {name = <its name>, reason = "copy" or "oldest"}
  function M.set_aside(path, suffix, may_give_way)
    local backup, problem = free_backup_name(path, suffix)
    if may_give_way and (backup or problem == ALL_TAKEN) then
      local names = {}
      for number = 1, DATA_FILES.backups do names[number] = backup_name(path, suffix, number) end
      local victim, reason, landed, move_problem
      if backup then
        landed, move_problem = fill_in_order(path, names)
      else
        victim, reason = backup_to_give_way(path, names)
        if victim then landed, move_problem = give_way(path, names, victim) end
      end
      if backup or victim then
        note_set_aside(path, landed)
        if not landed then return nil, move_problem end
        return landed, nil, victim and {name = names[victim], reason = reason} or nil
      end
    end
    if not backup then
      note_set_aside(path, nil)
      return nil, problem
    end
    local moved, move_error = os.rename(path, backup)
    if not moved then
      note_set_aside(path, nil)
      return nil, tostring(move_error)
    end
    note_set_aside(path, backup)
    return backup
  end

  return M
end
