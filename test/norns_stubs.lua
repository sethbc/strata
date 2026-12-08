-- norns_stubs.lua
-- Minimal stand-ins for the norns Lua runtime, used by test/run.lua to load
-- strata.lua off-device. Behavior mirrors norns' own implementations
-- (lua/core/params/*.lua, controlspec.lua, grid.lua, arc.lua, clock.lua,
-- lib/util.lua, lib/tabutil.lua) wherever the script depends on it:
--   * control params quantize to controlspec.step and only fire their action
--     when the stored value changes
--   * number params clamp (but do not round) and fire on change
--   * option params store a floored, clamped index; file params a path
--     string, text params any value; triggers fire on every set, trigger
--     binaries only on a set above 0 (nil counts as 1); groups count the
--     params that follow them and cannot nest, and must be followed by
--     exactly n params (then a separator, a group or the end of the list,
--     context.check_param_groups)
--   * param.t holds norns' numeric type codes (params.tOPTION etc.); the
--     param list starts with norns' system params (LEVELS ... CLOCK, see
--     add_system_params), so a script id colliding with one fails
--   * params:write/read follow lua/core/paramset.lua for absolute paths:
--     read sets each param in file order, firing its action on a change;
--     params:set_save(id, false) keeps a param out of the file
--   * param strings follow core/params/*.lua: a control without a formatter
--     shows util.round(value, 0.01) .. " " .. units, a number or binary
--     returns its value (a number); a ControlSpec made without a default has
--     none (nil), and its control starts at raw 0
--   * midi (stub_midi.lua), textentry (stub_textentry.lua), poll, fileselect and
--     musicutil follow core/midi.lua, lib/textentry.lua, core/poll.lua,
--     lib/fileselect.lua and lib/musicutil.lua
--   * crow (stub_crow.lua), osc (stub_osc.lua), softcut (stub_softcut.lua),
--     nb's note_players (stub_nb.lua) and the iii device (stub_iii.lua, made
--     by a test) follow core/crow.lua and core/crow/quote.lua, core/osc.lua,
--     core/softcut.lua and audio.lua's cut levels, nb's lib/player.lua and
--     monome's iii script API
--   * clock follows lua/core/clock.lua over matron's scheduler
--     (clock_scheduler.cc): clock.run resumes the coroutine at once (an
--     error there reaches the caller); sleep and sync yield to the
--     scheduler, which wakes a sleep at its time (never, for math.huge:
--     no helper moves time to it, #650) and a sync at the next
--     sync beat (counted from the coroutine's previous sync beat when it
--     synced last, with the offset argument and FLT_EPSILON) on a beat
--     timeline that runs at the clock tempo and keeps its beat when the
--     tempo changes (clock.get_tempo() reports a change on the internal
--     clock only once the clock has ticked, as matron's). A resumed
--     coroutine gets the clock time (sleep) or beat (sync); one that
--     cancels itself and then waits errors when it wakes,
--     as on norns. Each coroutine holds one of matron's 100 event slots
--     (the lowest free one when it first waits, until it is canceled or
--     ends; all 100 in use is an error, where matron would never wake the
--     coroutine). The stub's instant is matron's tick, every 1 ms
--     (MATRON_TICK_SECONDS): the events due within a tick of an instant's
--     first one are posted together (a sleep and a sync due at one time
--     too) and fire in slot order, not wake order, at the tick's time (its
--     latest wake-up). util.time() moves with the clocks: clock.advance()
--     is one scheduler step, one tick (util.time() moves to it);
--     clock.advance_until(id) runs them tick by tick until coroutine id
--     wakes once, and fails at once if id is not waiting or is canceled
--     first; clock.run_for(seconds[, latency]) runs them for `seconds`, each
--     coroutine `latency` (default 0) after its wake-up, so a clock that
--     sleeps many short steps falls behind one that sleeps once, and every
--     tick due by a delivery is posted before it. All three post a tick's
--     resumes before they deliver any, and deliver every posted one, also
--     to a coroutine canceled since (which raises, as on norns; #588). An
--     error raised in a scheduler resume is not raised:
--     as norns prints it and keeps the other clocks running, the stub keeps
--     it until the test claims it (clock.take_errors()), and the harness
--     fails any test that leaves one behind (stubs.take_clock_errors())
--   * util.time() is the clock's time; context.set_time(seconds) also moves it
--   * clock_tempo starts at 120 BPM, not norns' factory 90 (core/state.lua):
--     the tests assume 120, and on norns it is the user's saved tempo anyway
--   * the screen records texts, lines and rects (for layout checks) and
--     checks their arguments as matron does; screen.fill()/stroke() mark the
--     lines and rects drawn since the last fill or stroke filled = true/false,
--     at the level in force then; text widths are norns.ttf's advances
--   * _menu.set_mode follows lua/core/menu.lua: the menu swaps redraw and
--     refresh for norns.none, play mode puts norns.script's back and redraws
--   * grid/arc device events fire both device.key and vports[port].key; the
--     arc device keeps matron's LED levels (led/all with rel, segment as
--     lua/core/arc.lua, through led)
--   * tab.save/tab.load are lib/tabutil.lua's, ported unchanged
--   * include(file) follows lua/core/startup.lua: dofile of the script
--     folder's <file>.lua, every call (stubs.install's module_sources
--     replaces a file's text)
-- The engine stub validates every engine.* call against the addCommand
-- signatures parsed from the engine source (lib/Engine_Strata.sc and
-- lib/engine/*.sc, stubs.engine_sources), and range-checks indices,
-- enumerated values, setVoiceParam/setGrainParam names and continuous values
-- against the limits and SynthDef controls parsed from the same source
-- (stubs.parse_engine_spec), plus the ranges AGENTS.md documents for
-- arguments the engine does not clip (DOCUMENTED_LIMITS).

local stubs = {}

-- The most lines a quiet load's print captures in context.printed (#1321)
local PRINTED_LINES_MAX = 100000
stubs.PRINTED_LINES_MAX = PRINTED_LINES_MAX

local function shallow_copy(source)
  local copy = {}
  for key, value in pairs(source) do copy[key] = value end
  return copy
end

local function is_integer(value)
  return type(value) == "number" and value == math.floor(value)
end

---------------------------------------------------------------------------
-- engine command signatures (parsed from the SC engine)
---------------------------------------------------------------------------

local function read_text(path)
  local file = assert(io.open(path, "r"))
  local source = file:read("*a")
  file:close()
  return source
end

-- The engine's source: lib/Engine_Strata.sc first, then every
-- lib/engine/*.sc in sorted order, each after a "// file: <path>" line (so
-- a parse error can name the file it is in). Every parser of the engine
-- reads this text.
function stubs.engine_files(repo_root)
  local paths = {}
  local listing = assert(io.popen('ls -1 "' .. repo_root .. '/lib/engine" 2>/dev/null'))
  for name in listing:read("*a"):gmatch("[^\n]+") do
    if name:match("%.sc$") then table.insert(paths, "lib/engine/" .. name) end
  end
  listing:close()
  table.sort(paths)
  table.insert(paths, 1, "lib/Engine_Strata.sc")
  return paths
end

function stubs.engine_sources(repo_root)
  local parts = {}
  for _, path in ipairs(stubs.engine_files(repo_root)) do
    local text = read_text(repo_root .. "/" .. path)
    if text:sub(-1) ~= "\n" then text = text .. "\n" end
    table.insert(parts, "// file: " .. path .. "\n" .. text)
  end
  return table.concat(parts)
end

-- "line N" of the engine source at position (counted in the whole text),
-- and, when engine_sources' "// file:" lines are there, the file and the
-- line in it
local function engine_location(source, position)
  local before = source:sub(1, position)
  local _, newlines = before:gsub("\n", "")
  local where = "line " .. (newlines + 1)
  local marker_start, path
  for start, found in before:gmatch("()// file: (%S+)\n") do marker_start, path = start, found end
  if path then
    local _, marker_lines = source:sub(1, marker_start):gsub("\n", "")
    where = where .. " (" .. path .. ":" .. (newlines - marker_lines) .. ")"
  end
  return where
end

-- SuperCollider source with its // line comments and /* */ block comments
-- (which nest in SC) replaced by spaces, newlines kept, so a commented-out
-- command, SynthDef argument or Env is never parsed. Strings ("..."),
-- quoted symbols ('...') and character literals ($x) are copied unchanged.
-- An unterminated string, symbol or block comment is an error (it would
-- swallow the rest of the file, and sclang would not compile it either).
-- Every parser of the engine source goes through it: the ones below,
-- engine_spec_from_source, sync_check.lua (which uses
-- engine_signatures_from_source) and the AGENTS.md table check (which uses
-- parse_engine_signatures). engine_sources' "// file: <path>" lines are
-- kept, so the parsers can tell where a file ends and name it in errors.
function stubs.strip_sc_comments(source)
  local output = {}
  local index, length = 1, #source
  local function blank(text) return (text:gsub("[^\n]", " ")) end
  local function unterminated(what, start)
    error(string.format("engine source: unterminated %s from %s", what, engine_location(source, start)), 0)
  end
  while index <= length do
    local char, two = source:sub(index, index), source:sub(index, index + 1)
    if two == "//" then
      local finish = (source:find("\n", index, true) or (length + 1)) - 1
      local line = source:sub(index, finish)
      local file_marker = (index == 1 or source:sub(index - 1, index - 1) == "\n") and line:match("^// file: %S+$")
      table.insert(output, file_marker and line or blank(line))
      index = finish + 1
    elseif two == "/*" then
      local depth, cursor = 1, index + 2
      while depth > 0 and cursor <= length do
        local pair = source:sub(cursor, cursor + 1)
        if pair == "/*" then depth, cursor = depth + 1, cursor + 2
        elseif pair == "*/" then depth, cursor = depth - 1, cursor + 2
        else cursor = cursor + 1 end
      end
      if depth > 0 then unterminated("block comment", index) end
      table.insert(output, blank(source:sub(index, cursor - 1)))
      index = cursor
    elseif char == '"' or char == "'" then
      local cursor = index + 1
      while cursor <= length and source:sub(cursor, cursor) ~= char do
        cursor = cursor + (source:sub(cursor, cursor) == "\\" and 2 or 1)
      end
      if cursor > length then unterminated(char == '"' and "string" or "symbol", index) end
      table.insert(output, source:sub(index, cursor))
      index = cursor + 1
    elseif char == "$" then
      local finish = index + (source:sub(index + 1, index + 1) == "\\" and 2 or 1)
      table.insert(output, source:sub(index, finish))
      index = finish + 1
    else
      table.insert(output, char)
      index = index + 1
    end
  end
  return table.concat(output)
end

function stubs.engine_signatures_from_source(source)
  local signatures = {}
  for name, signature in stubs.strip_sc_comments(source):gmatch('addCommand%(%s*\\(%w+)%s*,%s*"([^"]*)"') do
    signatures[name] = signature
  end
  return signatures
end

-- The parse_* functions take the engine's source text (engine_sources)
function stubs.parse_engine_signatures(source)
  return stubs.engine_signatures_from_source(source)
end

-- engine polls (this.addPoll(\name, ...) in the SC engine)
function stubs.engine_polls_from_source(source)
  source = stubs.strip_sc_comments(source)
  local names = {}
  for name in source:gmatch('addPoll%(%s*\\(%w+)') do table.insert(names, name) end
  for name in source:gmatch('addPoll%(%s*"([^"]+)"') do table.insert(names, name) end
  return names
end

function stubs.parse_engine_polls(source)
  return stubs.engine_polls_from_source(source)
end

-- The engine's limits and SynthDef controls, for the engine stub's range and
-- name checks. Everything is read from the SC source, so a limit or control
-- changed there needs no stub change:
--   num_voices, num_buffers,  var <numVoices = N; var <numBuffers = N;
--   buffer_seconds,           var <>bufferSeconds = N; (its initial value: the
--                             performance area sets the tier's at alloc)
--   standard_buffer_seconds,  standardBufferSeconds { ^N } (the standard tier's)
--   buffer_state_stride,      bufferStateStride { ^N }, bufferStateLoads { ^N }:
--   buffer_state_loads        the bufferState poll's stride and its load numbers (#578)
--   num_mod_slots             var <numModSlots = N; (the slots the crossmod commands accept)
--   num_fast_destinations,    numFastDestinations { ^N }, fastModNoteSlots { ^N },
--   fast_mod_note_slots,      numFastLfos { ^N }, numFastLfoShapes { ^N }: 3.4's
--   num_fast_lfos,            fast modulation's destinations per voice, note
--   num_fast_lfo_shapes       slots per voice, engine LFOs and LFO shapes
--                             (each number is read as `var <name = N;`, with
--                             any of < and >, or as a method `name { ^N }`)
--   note_slots,               noteSlots { ^N }, notePoolMax { ^N }: 3.5's note
--   note_pool_max             slots per voice and the pool's largest size
--   num_env_routes            numEnvRoutes { ^N }: 3.7's envelope routes
--   grain_max_seconds         grainMaxSeconds { ^N } (N may be a decimal, as
--                             any of these numbers may: 0.5)
--   stretch_limits            {size = {low, high}, density = {low, high}}:
--                             prepareStretch's clips, in the method it calls,
--                             prepareStretchRegions: size.clip(low,
--                             this.grainMaxSeconds), density.clip(low, high)
--                             (#2086)
--   input_source              inputSource { ^numBuffers + N }
--   voice_source_first        voiceSourceFirst { ^numBuffers + N }: 3.8's first
--                             voice source (setGrainSource takes up to it +
--                             num_voices - 1)
--   synthdef_controls[def]    the SynthDef's `arg a, b=1, ...;` (or |...|) names
--   synthdef_defaults[def]    its arguments' numeric defaults (b = 1)
--   control_limits[def][c]    {low, high}: a control the SynthDef body clips
--                             as it is (c.clip(low, high), or after a lag:
--                             c.lag(t).clip(low, high))
--   fx_commands[command]      a list of {argument, synthdef, control}: a
--                             command whose body sets an FX synth
--                             (synths[\key] = Synth(\def, ...)) with
--                             this.setSynth(\key, \control, msg[i], ...),
--                             every such setSynth call and pair read
--   argument_limits[command][i]  {low, high, name}: argument i's limits where
--                             the engine enforces them: the control_limits
--                             of the FX controls it sets, or the command's
--                             own msg[i].clip(low, high) (name: the var it is
--                             assigned to, else "argument i")
--   voice_type_defs[i]        voiceTypeDefs { ^#[...] }, i = type + 1 (3.8: a
--                             voice's synth is its type, voice v on type v
--                             at the start, so there are at least numVoices)
--   mod_slots                 modBus1..N on every voice SynthDef
--   grain_params              setGrainParam names: every control of the
--                             grain SynthDefs (the areas' grainDefs:
--                             [predicate -> \name, ...]), whichever the
--                             voice uses now (the engine keeps the value for a
--                             source switch), plus the names an area handles
--                             itself (the keys of its grainParamHandlers: (...))
--                             and any `param == \name` in setGrainParam, less
--                             engine_controls and voice_level_grain_controls
--   voice_params[i]           setVoiceParam names of type i - 1: its SynthDef's
--                             controls (bend is one), plus any `param == \name`,
--                             less engine_controls
--   engine_controls[name]     the controls the engine sets itself, which both
--                             commands refuse (#458): the symbols of
--                             engineOwnedControls { ... }, and each of
--                             modSlotControlNames { ... } with 1..mod_slots
--   voice_level_grain_controls[name]  voiceLevelGrainControls { ... }:
--                             setGrainParam refuses them too
--   enumerations[name]        {low, high}: whole-number controls the engine
--                             rounds (name.round.clip(low, high))
-- Comments are stripped first (strip_sc_comments). A part the source does
-- not hold is left out (nil, or an empty table), so a fragment parses too;
-- stubs.engine_spec_problems lists what the whole engine must have.
local function engine_number(source, name)
  local value = source:match("var%s+[<>]*" .. name .. "%s*=%s*(%d+%.?%d*)%s*;")
    or source:match("%f[%w_]" .. name .. "%s*{%s*%^%s*(%d+%.?%d*)%s*}")
  return tonumber(value)
end

-- The text of the { ... } block whose "{" is at open_index, or the ( ... )
-- or [ ... ] block when that is the character there (strings, quoted
-- symbols and $x characters skipped; comments are already stripped, and
-- strip_sc_comments has checked that every string ends). Only the block's
-- own kind of bracket is counted.
local CLOSING = { ["{"] = "}", ["("] = ")", ["["] = "]" }
local function engine_block(source, open_index)
  local open = source:sub(open_index, open_index)
  local close = CLOSING[open]
  local depth, cursor = 0, open_index
  while cursor <= #source do
    local char = source:sub(cursor, cursor)
    if char == '"' or char == "'" then
      cursor = cursor + 1
      while cursor <= #source and source:sub(cursor, cursor) ~= char do
        cursor = cursor + (source:sub(cursor, cursor) == "\\" and 2 or 1)
      end
    elseif char == "$" then
      cursor = cursor + (source:sub(cursor + 1, cursor + 1) == "\\" and 2 or 1)
    elseif char == open then
      depth = depth + 1
    elseif char == close then
      depth = depth - 1
      if depth == 0 then return source:sub(open_index, cursor) end
    end
    cursor = cursor + 1
  end
  error(string.format("engine source: unbalanced %s from %s", open, engine_location(source, open_index)), 0)
end

-- The source of one addCommand call, "addCommand( ... )": its name,
-- signature and function, up to the call's closing parenthesis, never the
-- methods after the last command of a file (#487)
local function engine_command_body(source, name)
  local start = assert(source:find("addCommand%(%s*\\" .. name .. "%f[^%w]"), "engine source: no addCommand \\" .. name)
  return "addCommand" .. engine_block(source, start + #"addCommand")
end

local function engine_special_params(source, name, into)
  for param in engine_command_body(source, name):gmatch("param%s*==%s*\\([%w_]+)") do into[param] = true end
  return into
end

-- The keys of an Event literal's text "( key: value, ... )": the names
-- followed by ":" at its top level
local function event_keys(block)
  local keys, depth = {}, 0
  local index = 2
  while index < #block do
    local char = block:sub(index, index)
    if char == '"' or char == "'" then
      index = index + 1
      while index < #block and block:sub(index, index) ~= char do
        index = index + (block:sub(index, index) == "\\" and 2 or 1)
      end
    elseif char == "{" or char == "(" or char == "[" then
      depth = depth + 1
    elseif char == "}" or char == ")" or char == "]" then
      depth = depth - 1
    elseif depth == 0 then
      local key, after = block:match("^([%a_][%w_]*)%s*:()", index)
      if key and not block:sub(index - 1, index - 1):match("[%w_]") then
        table.insert(keys, key)
        index = after - 1
      end
    end
    index = index + 1
  end
  return keys
end

-- The symbols (\name) in the body of the engine method `name { ... }`, in
-- order: an empty list when the source defines no such method
local function engine_method_symbols(source, name)
  local position = source:match("%f[%w_]" .. name .. "%s*(){")
  local symbols = {}
  if position then
    for symbol in engine_block(source, position):gmatch("\\([%a_][%w_]*)") do table.insert(symbols, symbol) end
  end
  return symbols
end

-- `.clip(low, high)` with two literal numbers
local CLIP_LIMITS = "%.clip%(%s*(%-?%d+%.?%d*)%s*,%s*(%-?%d+%.?%d*)%s*%)"

-- Merge {low, high} into limits[key]: an argument limited twice keeps both limits
local function add_limit(limits, key, low, high, name)
  local known = limits[key]
  if known then
    known.low, known.high = math.max(known.low, low), math.min(known.high, high)
  else
    limits[key] = { low = low, high = high, name = name }
  end
end

-- control_limits[def]: the controls a SynthDef body clips as they are
local function synthdef_control_limits(body, controls)
  local limits = {}
  for _, pattern in ipairs({ "()([%a_][%w_]*)%.lag%d?%b()" .. CLIP_LIMITS, "()([%a_][%w_]*)" .. CLIP_LIMITS }) do
    for position, name, low, high in body:gmatch(pattern) do
      local before = body:sub(position - 1, position - 1)
      if controls[name] and not before:match("[%w_%.\\]") then
        local known = limits[name]
        low, high = tonumber(low), tonumber(high)
        assert(not known or (known.low == low and known.high == high), "engine source: " .. name .. " is clipped to two ranges")
        limits[name] = { low = low, high = high }
      end
    end
  end
  return limits
end

function stubs.engine_spec_from_source(source)
  source = stubs.strip_sc_comments(source)
  local spec = {
    num_voices = engine_number(source, "numVoices"),
    num_buffers = engine_number(source, "numBuffers"),
    buffer_seconds = engine_number(source, "bufferSeconds"),
    standard_buffer_seconds = engine_number(source, "standardBufferSeconds"),
    buffer_state_stride = engine_number(source, "bufferStateStride"),
    buffer_state_loads = engine_number(source, "bufferStateLoads"),
    num_mod_slots = engine_number(source, "numModSlots"),
    -- 3.4's fast modulation (StrataModulation.sc)
    num_fast_destinations = engine_number(source, "numFastDestinations"),
    fast_mod_note_slots = engine_number(source, "fastModNoteSlots"),
    num_fast_lfos = engine_number(source, "numFastLfos"),
    num_fast_lfo_shapes = engine_number(source, "numFastLfoShapes"),
    -- 3.5's notes (StrataNotes.sc)
    note_slots = engine_number(source, "noteSlots"),
    note_pool_max = engine_number(source, "notePoolMax"),
    stretch_marker_limit = engine_number(source, "stretchMarkerLimit"),
    grain_max_seconds = engine_number(source, "grainMaxSeconds"),
    -- 3.7's envelopes (StrataEnvelopes.sc)
    num_env_routes = engine_number(source, "numEnvRoutes"),
    -- 3.8's tuning (StrataScale.sc)
    tuning_max_tones = engine_number(source, "tuningMaxTones"),
    tuning_min_period = engine_number(source, "tuningMinPeriod"),
    tuning_max_period = engine_number(source, "tuningMaxPeriod"),
    synthdef_controls = {},
    synthdef_defaults = {},
    control_limits = {},
    fx_commands = {},
    argument_limits = {},
    voice_type_defs = {},
    grain_params = {},
    voice_params = {},
    engine_controls = {},
    voice_level_grain_controls = {},
    enumerations = {},
  }
  local input_offset = tonumber(source:match("inputSource%s*{%s*%^%s*numBuffers%s*%+%s*(%d+)%s*}"))
  spec.input_source = spec.num_buffers and input_offset and (spec.num_buffers + input_offset)
  local voice_offset = tonumber(source:match("voiceSourceFirst%s*{%s*%^%s*numBuffers%s*%+%s*(%d+)%s*}"))
  spec.voice_source_first = spec.num_buffers and voice_offset and (spec.num_buffers + voice_offset)

  for name, position in source:gmatch("SynthDef%(%s*\\([%w_]+)%s*,%s*{()") do
    local rest = source:sub(position)
    local arg_list = rest:match("^%s*arg%s+([^;]*);") or rest:match("^%s*|([^|]*)|")
    assert(arg_list, "engine source: SynthDef \\" .. name .. " has no argument list the stub can read")
    local controls, defaults = {}, {}
    for item in arg_list:gmatch("[^,]+") do
      local control = assert(item:match("^%s*([%a_][%w_]*)"), "SynthDef \\" .. name .. ": bad argument " .. item)
      controls[control] = true
      defaults[control] = tonumber(item:match("^%s*[%a_][%w_]*%s*=%s*(%-?[%d%.]+)%s*$"))
    end
    spec.synthdef_controls[name] = controls
    spec.synthdef_defaults[name] = defaults
    spec.control_limits[name] = synthdef_control_limits(engine_block(source, position - 1), controls)
  end

  local commands = stubs.engine_signatures_from_source(source)
  local fx_synthdefs = {}
  for key, name in source:gmatch("synths%[%s*\\([%w_]+)%s*%]%s*=%s*Synth%(%s*\\([%w_]+)") do
    assert(spec.synthdef_controls[name], "engine source: synths[\\" .. key .. "] plays unknown SynthDef \\" .. name)
    fx_synthdefs[key] = name
  end
  for command in pairs(commands) do
    local body = engine_command_body(source, command)
    local limits = {}
    for key, settings in body:gmatch("this%.setSynth%(%s*\\([%w_]+)%s*,([^;]*)%)%s*;") do
      local synthdef = fx_synthdefs[key]
      if synthdef then
        spec.fx_commands[command] = spec.fx_commands[command] or {}
        for control, index in settings:gmatch("\\([%w_]+)%s*,%s*msg%[(%d+)%]") do
          index = tonumber(index)
          table.insert(spec.fx_commands[command], { argument = index, synthdef = synthdef, control = control })
          local limit = spec.control_limits[synthdef][control]
          if limit then add_limit(limits, index, limit.low, limit.high, control) end
        end
      end
    end
    for assigned, index, low, high in body:gmatch("()msg%[(%d+)%]" .. CLIP_LIMITS) do
      index = tonumber(index)
      local name = body:sub(1, assigned - 1):match("([%a_][%w_]*)%s*=%s*$") or ("argument " .. index)
      add_limit(limits, index, tonumber(low), tonumber(high), name)
    end
    if next(limits) then spec.argument_limits[command] = limits end
  end

  -- prepareStretch's clips (#2086), in the method its command calls:
  -- size.clip(low, this.grainMaxSeconds) and density.clip(low, high)
  local stretch_start = source:find("%f[%w_]prepareStretchRegions%s*{")
  if stretch_start then
    local body = engine_block(source, source:find("{", stretch_start, true))
    local size_low = tonumber(body:match("%f[%w_]size%.clip%(%s*(%-?%d+%.?%d*)%s*,%s*this%.grainMaxSeconds%s*%)"))
    local density_low, density_high = body:match("%f[%w_]density" .. CLIP_LIMITS)
    spec.stretch_limits = {
      size = size_low and spec.grain_max_seconds and { low = size_low, high = spec.grain_max_seconds },
      density = density_low and { low = tonumber(density_low), high = tonumber(density_high) },
    }
  end

  local voice_list = source:match("voiceTypeDefs%s*{%s*%^%s*#?%[(.-)%]")
  for name in (voice_list or ""):gmatch("\\([%w_]+)") do
    assert(spec.synthdef_controls[name], "engine source: voiceTypeDefs names unknown SynthDef \\" .. name)
    table.insert(spec.voice_type_defs, name)
  end
  assert(not (voice_list and spec.num_voices) or #spec.voice_type_defs >= spec.num_voices,
    "engine source: voiceTypeDefs lists fewer types than numVoices (voice v starts on type v)")

  spec.mod_slots = 0
  while #spec.voice_type_defs > 0 do
    local control = "modBus" .. (spec.mod_slots + 1)
    for _, name in ipairs(spec.voice_type_defs) do
      if not spec.synthdef_controls[name][control] then control = nil; break end
    end
    if not control then break end
    spec.mod_slots = spec.mod_slots + 1
  end

  -- every area's grainDefs: [predicate -> \defName, ...]
  for position in source:gmatch("grainDefs%s*:%s*()%[") do
    for name in engine_block(source, position):gmatch("%->%s*\\([%w_]+)") do
      for control in pairs(assert(spec.synthdef_controls[name], "grainDefs names unknown SynthDef \\" .. name)) do
        spec.grain_params[control] = true
      end
    end
  end
  -- every area's grainParamHandlers: (name: { arg voice, value; ... }, ...)
  for position in source:gmatch("grainParamHandlers%s*:%s*()%(") do
    for _, name in ipairs(event_keys(engine_block(source, position))) do spec.grain_params[name] = true end
  end
  if commands.setGrainParam then engine_special_params(source, "setGrainParam", spec.grain_params) end
  for index, name in ipairs(spec.voice_type_defs) do
    spec.voice_params[index] = shallow_copy(spec.synthdef_controls[name])
    if commands.setVoiceParam then engine_special_params(source, "setVoiceParam", spec.voice_params[index]) end
  end
  -- the controls the engine sets itself are a name of neither command, nor
  -- the voice-level ones of setGrainParam (#458), as the engine refuses them
  for _, name in ipairs(engine_method_symbols(source, "engineOwnedControls")) do spec.engine_controls[name] = true end
  for _, prefix in ipairs(engine_method_symbols(source, "modSlotControlNames")) do
    for slot = 1, spec.mod_slots do spec.engine_controls[prefix .. slot] = true end
  end
  for name in pairs(spec.engine_controls) do
    spec.grain_params[name] = nil
    for _, params in ipairs(spec.voice_params) do params[name] = nil end
  end
  for _, name in ipairs(engine_method_symbols(source, "voiceLevelGrainControls")) do
    spec.grain_params[name] = nil
    spec.voice_level_grain_controls[name] = true
  end

  -- #1391: the commands area's buckets (StrataCommands.sc's commandBuckets:
  -- each #[...] list's names, then the kind they map to)
  spec.command_buckets = {}
  local buckets_body = source:match("commandBuckets%s*{(.-)%^buckets")
  for list, kind in (buckets_body or ""):gmatch("#%[(.-)%]%.do%(%{%s*arg%s+name;%s*buckets%[name%]%s*=%s*\\(%a+)") do
    for name in list:gmatch("\\([%a_][%w_]*)") do spec.command_buckets[name] = kind end
  end
  spec.command_count_modulus = engine_number(source, "commandCountModulus")
  spec.command_check_numbers = engine_number(source, "commandCheckNumbers")

  for name, low, high in source:gmatch("([%a_][%w_]*)%.round%.clip%(%s*(%-?%d+)%s*,%s*(%-?%d+)%s*%)") do
    local range = { tonumber(low), tonumber(high) }
    local known = spec.enumerations[name]
    assert(not known or (known[1] == range[1] and known[2] == range[2]), "engine source: " .. name .. " is clipped to two ranges")
    spec.enumerations[name] = range
  end
  return spec
end

function stubs.parse_engine_spec(source)
  return stubs.engine_spec_from_source(source)
end

-- What engine_spec_from_source could not find that the whole engine must
-- have (an empty list when nothing is missing)
function stubs.engine_spec_problems(spec)
  local problems = {}
  local function need(ok, what) if not ok then table.insert(problems, "engine source: cannot find " .. what) end end
  need(spec.num_voices, "var <numVoices = N;")
  need(spec.num_buffers, "var <numBuffers = N;")
  need(spec.buffer_seconds, "var <>bufferSeconds = N;")
  need(spec.standard_buffer_seconds, "standardBufferSeconds { ^N }")
  need(spec.buffer_state_stride, "bufferStateStride { ^N }")
  need(spec.buffer_state_loads, "bufferStateLoads { ^N }")
  need(spec.num_mod_slots, "var <numModSlots = N;")
  need(spec.num_fast_destinations, "numFastDestinations { ^N }")
  need(spec.fast_mod_note_slots, "fastModNoteSlots { ^N }")
  need(spec.num_fast_lfos, "numFastLfos { ^N }")
  need(spec.num_fast_lfo_shapes, "numFastLfoShapes { ^N }")
  need(spec.note_slots, "noteSlots { ^N }")
  need(spec.note_pool_max, "notePoolMax { ^N }")
  local stretch = spec.stretch_limits or {}
  need(stretch.size and stretch.density, "prepareStretchRegions' size.clip(N, this.grainMaxSeconds) and density.clip(N, N),"
    .. " with grainMaxSeconds { ^N }")
  need(spec.num_env_routes, "numEnvRoutes { ^N }")
  need(spec.tuning_max_tones and spec.tuning_min_period and spec.tuning_max_period,
    "tuningMaxTones, tuningMinPeriod and tuningMaxPeriod { ^N }")
  need(spec.input_source, "inputSource { ^numBuffers + N }")
  need(spec.voice_source_first, "voiceSourceFirst { ^numBuffers + N }")
  need(#spec.voice_type_defs > 0, "voiceTypeDefs { ^#[...] }")
  need(next(spec.grain_params), "the grain SynthDefs (grainDefs: [predicate -> \\name, ...])")
  return problems
end

-- Limits AGENTS.md's command table documents for arguments the engine does
-- not clip itself: the crossmod depths ("-2 to 2") and the mod speed
-- ("0.1-50"). The numbers are not copied here: each check reads, when the
-- command is called, the controlspec of the Lua param that sends the
-- argument (param_id(args) names it).
local DOCUMENTED_LIMITS = {
  setModAmpAmt = { argument = 3, name = "amount",
    param_id = function(args) return ("v%d_mod_amp_amt_%d"):format(args[1] + 1, args[2]) end },
  setModFreqAmt = { argument = 3, name = "amount",
    param_id = function(args) return ("v%d_mod_freq_amt_%d"):format(args[1] + 1, args[2]) end },
  setModSpeed = { argument = 2, name = "speed", param_id = function(args) return ("v%d_mod_speed"):format(args[1] + 1) end },
}

-- an OSC float's value, float32, on a command or a poll:
-- string.pack on Lua 5.3, an ffi float on LuaJIT (which has no string.pack)
local float32
-- each fallback is in the name's own expression, the form the #119 scan
-- (structure_test.lua) accepts; the if below picks the ffi on LuaJIT
local pack_string, unpack_string = string.pack or false, string.unpack or false
if pack_string then
  float32 = function(value) return (unpack_string("f", pack_string("f", value))) end
else
  local float_box = require("ffi").new("float[1]")
  float32 = function(value) float_box[0] = value; return tonumber(float_box[0]) end
end

-- Per-command checks of argument values (after the type checks): each
-- returns an error message, or nil when the arguments are valid. Every
-- engine command needs an entry, so a new command gets its limits checked.
-- Each entry checks indices and enumerated values; every command's
-- continuous arguments are then checked against spec.argument_limits (the
-- limits the engine enforces) and DOCUMENTED_LIMITS (lookup_param(id) finds
-- the Lua param). buffer_seconds() is the slot length the engine runs (the
-- test's performance_active.data: stubs.active_buffer_seconds).
local function engine_argument_checks(spec, lookup_param, buffer_seconds)
  local last_voice = spec.num_voices - 1
  -- each voice's type (engine voice + 1 -> type), as the setVoiceType calls
  -- this install sees leave it: voice v starts on type v (3.8)
  local voice_types = {}
  for voice = 1, spec.num_voices do voice_types[voice] = voice - 1 end
  -- the tuning set the last valid setTuning began (3.8) and its last tone
  -- has not closed: {count, period, tones (by index + 1), received}
  local tuning_set = nil
  -- a problem with a float32 value names what Lua sent too, when it differs
  local function heard(sent, problem)
    if problem and float32(sent) ~= sent then
      return string.format("%s (Lua sent %s; the engine hears a float32)", problem, tostring(sent))
    end
    return problem
  end
  local function range(what, value, low, high)
    if value < low or value > high then
      return string.format("%s %s is outside %g..%g", what, tostring(value), low, high)
    end
  end
  -- continuous values may miss a limit by a rounding error: a 0.01 step
  -- quantizes 0.95 to 95 * 0.01 = 0.9500000000000001
  local function float_range(what, value, low, high)
    local slack = 1e-12 * math.max(1, math.abs(low), math.abs(high))
    return range(what, value, low - slack, high + slack) and range(what, value, low, high)
  end
  local function continuous(command, args)
    for index, limit in pairs(spec.argument_limits[command] or {}) do
      local problem = float_range(limit.name, args[index], limit.low, limit.high)
      if problem then return problem .. " (the engine clips it there)" end
    end
    local documented = DOCUMENTED_LIMITS[command]
    if documented then
      local param_id = documented.param_id(args)
      local param = lookup_param(param_id)
      if not (param and param.controlspec) then
        return "the stub reads this command's documented limit from param " .. param_id .. ", which is not a control"
      end
      local spec_range = param.controlspec
      local problem = float_range(documented.name, args[documented.argument], spec_range.minval, spec_range.maxval)
      if problem then return problem .. " (" .. param_id .. "'s range, which AGENTS.md documents)" end
    end
  end
  local function at_least(what, value, low)
    if value < low then return string.format("%s %s is below %g", what, tostring(value), low) end
  end
  local function enumerated(name, value)
    local limits = spec.enumerations[name]
    if not limits then return nil end
    if not is_integer(value) then return name .. " " .. tostring(value) .. " must be a whole number" end
    return range(name, value, limits[1], limits[2])
  end
  local function none() return nil end
  local function voice(args) return range("voice", args[1], 0, last_voice) end
  local function slot(args) return range("slot", args[1], 0, spec.num_buffers - 1) end
  local function voice_and_mod_slot(args) return voice(args) or range("mod slot", args[2], 1, spec.mod_slots) end
  local function note_slot(args) return voice(args) or range("slot", args[2], 0, spec.note_slots - 1) end
  local function named_param(args, accepted, what)
    if spec.engine_controls[args[2]] then
      return string.format("param \"%s\" is a control the engine sets itself, which it refuses (#458)", args[2])
    end
    if not accepted[args[2]] and spec.voice_level_grain_controls[args[2]] and what == "the grain SynthDefs" then
      return string.format("param \"%s\" is a voice-level control: send it with setVoiceParam (#458)", args[2])
    end
    if not accepted[args[2]] then return string.format("param \"%s\" is not a control of %s", args[2], what) end
    return enumerated(args[2], args[3])
  end
  local function save_region(args)
    return slot(args) or float_range("start", args[3], 0, 1) or float_range("length", args[4], 0, 1)
  end
  local function receipt_token(token)
    if #token ~= 24 or not token:match("^%w+$") then return "expected a 24-character token" end
  end

  -- The recordState poll packs a number, one of four states and the slot into a float32.
  local last_record_number = 2 ^ 24 / (4 * spec.num_buffers) - 1
  -- a take never asks for more than a slot holds on the running tier;
  -- feedback and threshold 0-1, source 0 (input), 1 pre-, 2 post-master, 3..N voice 1..N,
  -- loop 0 or 1, delay at least 0 (seconds before the take starts), sent
  -- 0-1000 (Lua's wall clock modulo 1000 s, #565: an unwrapped util.time()
  -- fails; 1000 itself is a float32's rounding of a time just under it)
  local function record_args(args)
    return slot(args) or float_range("seconds", args[2], 0, buffer_seconds())
      or float_range("feedback", args[4], 0, 1) or range("source", args[5], 0, spec.num_voices + 2)
      or float_range("threshold", args[6], 0, 1) or range("loop", args[7], 0, 1)
      or at_least("delay", args[8], 0) or float_range("sent", args[9], 0, 1000)
  end

  local checks = {
    voiceOn = voice, voiceOff = voice, retrigger = voice, setModSpeed = voice,
    setVoiceParam = function(args)
      if voice(args) then return voice(args) end
      local type = voice_types[args[1] + 1]
      return named_param(args, spec.voice_params[type + 1], "\\" .. spec.voice_type_defs[type + 1])
    end,
    -- 3.8: voice 0..numVoices-1, type 0..numVoiceTypes-1 (the engine
    -- ignores another); a valid one is the voice's type from now on
    setVoiceType = function(args)
      local problem = voice(args) or range("type", args[2], 0, #spec.voice_type_defs - 1)
      if not problem then voice_types[args[1] + 1] = args[2] end
      return problem
    end,
    setGrainParam = function(args)
      return voice(args) or named_param(args, spec.grain_params, "the grain SynthDefs")
    end,
    -- 3.8: 0 synth, 1..numBuffers slots, the input, then a voice source a voice
    setGrainSource = function(args)
      return voice(args) or range("source", args[2], 0, spec.voice_source_first + spec.num_voices - 1)
    end,
    clearBuffer = slot, stopRecord = slot,
    -- 3.7's transients pass: slot 0-7 (the engine ignores another, with one line)
    analyzeBuffer = slot,
    -- start: seconds into the file (the engine clips it to the file)
    loadBuffer = function(args) return slot(args) or at_least("start", args[3], 0) end,
    -- start and length: fractions of the slot's valid region
    bindSaveResults = function(args) return receipt_token(args[1]) end,
    requestSaveResult = function(args) return slot(args) or at_least("save number", args[2], 1) end,
    saveBuffer = save_region,
    saveBufferRequest = function(args)
      return save_region(args) or at_least("save number", args[5], 1) or receipt_token(args[6])
    end,
    recordBuffer = record_args,
    recordBufferRequest = function(args)
      return record_args(args) or range("record number", args[10], 1, last_record_number)
    end,
    recordBufferAfterLoad = function(args)
      return record_args(args) or range("numbered", args[11], 0, 1)
        or range("record number", args[10], args[11], args[11] * last_record_number)
        or range("preceding load", args[12], 0, spec.command_count_modulus - 1)
    end,
    setModSource = function(args) return voice_and_mod_slot(args) or range("mod source", args[3], -1, last_voice) end,
    setModAmpAmt = voice_and_mod_slot, setModFreqAmt = voice_and_mod_slot,
    setFilter = function(args) return enumerated("filterType", args[3]) end,
    setMasterDrift = none, setReverb = none, setDelay = none,
    -- effect 0 delay, 1 reverb (the engine ignores others; Lua never sends them)
    setBypass = function(args) return range("effect", args[1], 0, 1) or range("bypassed", args[2], 0, 1) end,
    -- 3.8's delay freeze and clear (design §7.2, §7.3): frozen 0 or 1 (the
    -- engine ignores another, with one line); the clear takes no argument;
    -- 3.9's reverb freeze takes 0 or 1 as the delay's does (#819)
    setDelayFreeze = function(args) return range("frozen", args[1], 0, 1) end,
    setReverbFreeze = function(args) return range("frozen", args[1], 0, 1) end,
    clearDelay = none,
    -- 3.8's shimmer (design §7.4): the amounts 0-1 and the ratio 0.5-4 are the
    -- defs' clips (argument_limits), a non-finite value the engine's line
    setShimmer = none,
    -- the engine ignores a root outside 0-11 or a mask outside 1-4095: Lua never sends one
    setScale = function(args) return range("root", args[1], 0, 11) or range("mask", args[2], 1, 4095) end,
    -- 3.8's tuning (design §6.2), as the engine checks it, anything else
    -- ignored there with one line: setTuning begins a set of count
    -- 1..tuningMaxTones tones a period of tuningMinPeriod..tuningMaxPeriod
    -- cents; setTuningTone gives tone 0..count - 1 of the set begun, its
    -- cents from 0 to below the period. The engine hears the period and
    -- the cents as OSC floats, so the stub checks their float32 values
    -- (#960); the set's last tone checks the set and closes it, as the
    -- engine's: tone 0 is 0 and each above the last, else it is dropped
    setTuning = function(args)
      local period = float32(args[2])
      local problem = range("count", args[1], 1, spec.tuning_max_tones)
        or heard(args[2], float_range("period", period, spec.tuning_min_period, spec.tuning_max_period))
      if not problem then tuning_set = {count = args[1], period = period, tones = {}, received = 0} end
      return problem
    end,
    setTuningTone = function(args)
      if not tuning_set then return "setTuningTone with no set begun (setTuning)" end
      -- the index first, then the cents, in the engine's order
      local problem = range("index", args[1], 0, tuning_set.count - 1)
      if problem then return problem end
      local cents = float32(args[2])
      if cents < 0 or cents >= tuning_set.period then
        return heard(args[2], string.format("cents %s is outside 0 to below the period %g", tostring(cents),
          tuning_set.period))
      end
      local tones = tuning_set.tones
      if tones[args[1] + 1] == nil then tuning_set.received = tuning_set.received + 1 end
      tones[args[1] + 1] = cents
      if tuning_set.received < tuning_set.count then return nil end
      tuning_set = nil
      local ascending = tones[1] == 0
      for degree = 2, #tones do ascending = ascending and tones[degree] > tones[degree - 1] end
      if not ascending then
        return "the set's tones do not start at 0 and ascend (in float32, as the engine hears them): the tuning stays"
      end
    end,
    -- 3.4's fast modulation (design §0.3), each index as the engine checks
    -- it, an out-of-range one ignored there: an engine LFO
    -- 0..numFastLfos-1 on a voice's destination 0..numFastDestinations-1
    -- with shape 0..numFastLfoShapes-1; scatter's masks, a bit per
    -- destination and per voice; setFastOffset's note slot
    -- 0..fastModNoteSlots-1. The continuous arguments are the engine's
    -- clips (argument_limits: rate, depth, offset, phase); setFastOffset's
    -- offset need only be finite (the type check), as the engine clamps it
    setFastLfo = function(args)
      return range("lfo", args[1], 0, spec.num_fast_lfos - 1) or range("voice", args[2], 0, last_voice)
        or range("destination", args[3], 0, spec.num_fast_destinations - 1)
        or range("shape", args[4], 0, spec.num_fast_lfo_shapes - 1)
    end,
    stopFastLfo = function(args) return range("lfo", args[1], 0, spec.num_fast_lfos - 1) end,
    syncFastLfo = function(args) return range("lfo", args[1], 0, spec.num_fast_lfos - 1) end,
    setScatter = function(args)
      return range("destinations", args[3], 0, 2 ^ spec.num_fast_destinations - 1)
        or range("voices", args[4], 0, 2 ^ spec.num_voices - 1)
    end,
    setFastOffset = function(args)
      return voice(args) or range("note slot", args[2], 0, spec.fast_mod_note_slots - 1)
        or range("destination", args[3], 0, spec.num_fast_destinations - 1)
    end,
    -- 3.5's notes (design §3.1), each index as the engine checks it, an
    -- out-of-range one ignored there: a voice's slot 0..noteSlots-1,
    -- noteOff's cut 0 or 1, the pool 0..notePoolMax. The continuous
    -- arguments are the engine's clips (argument_limits: note, freq, rate,
    -- velocity, bend, amp, position, size, main)
    noteOn = note_slot, noteExpression = note_slot,
    noteOff = function(args) return note_slot(args) or range("cut", args[3], 0, 1) end,
    setNotePool = function(args) return range("size", args[1], 0, spec.note_pool_max) end,
    -- 3.7's (design §2.4, §3.4, §4.4), each index as the engine checks it:
    -- noteRegion's extra slot 1..noteSlots-1 (the own note's region is
    -- setGrainParam's, ruling 1), syncScan's voice, setSlotGain's slot. The
    -- continuous arguments are the engine's clips (argument_limits: start,
    -- length, phase, gain)
    noteRegion = function(args) return voice(args) or range("slot", args[2], 1, spec.note_slots - 1) end,
    prepareStretch = function(args)
      local problem = voice(args) or range("slot", args[2], 0, spec.num_buffers - 1)
        or at_least("frames", args[3], 0)
      if problem or args[3] == 0 then return problem end
      -- #1784: any finite scan is taken (no table depends on it); the size
      -- and density are the engine's clips, read from its source (#2086:
      -- spec.stretch_limits, prepareStretchRegions' size.clip(0.001,
      -- this.grainMaxSeconds) and density.clip(1, 200))
      local limits = spec.stretch_limits or {}
      local size, density = limits.size, limits.density
      if not (size and density) then return "the stub cannot read prepareStretch's clips from the engine source" end
      problem = float_range("size", args[5], size.low, size.high)
        or float_range("density", args[6], density.low, density.high)
      if problem then return problem .. " (the engine clips it there)" end
      local previous, count = -1, 0
      for field in (args[7] .. ","):gmatch("([^,]*),") do
        local frame = field:match("^%d+$") and #field <= 9 and tonumber(field)
        count = count + 1
        if not frame or (count == 1 and frame ~= 0) or frame <= previous or frame >= args[3]
          or count > spec.stretch_marker_limit then return "markers must be ordered frame starts beginning at 0" end
        previous = frame
      end
    end,
    syncScan = voice,
    setSlotGain = slot,
    -- 3.7's envelopes (design §7.3), each index as the engine checks it, an
    -- out-of-range one ignored there: a route 0..numEnvRoutes-1 fired by a
    -- source voice, on a voice's destination 0..numFastDestinations-1,
    -- loop 0 or 1. The continuous arguments are the engine's clips
    -- (argument_limits: depth, attack, decay, sustain, release, curve)
    setFastEnv = function(args)
      return range("route", args[1], 0, spec.num_env_routes - 1) or range("source", args[2], 0, last_voice)
        or range("voice", args[3], 0, last_voice) or range("destination", args[4], 0, spec.num_fast_destinations - 1)
        or range("loop", args[11], 0, 1)
    end,
    stopFastEnv = function(args) return range("route", args[1], 0, spec.num_env_routes - 1) end,
    -- #1391's check (lib/engine_gate.lua): a number 1..127, the answer it
    -- acts on, a mask (the ack's buckets, Lua's running voices above them,
    -- #1420), then counts, every one a whole number at least 0
    checkCommands = function(args)
      for index, value in ipairs(args) do
        if not is_integer(value) or value < 0 then
          return "value " .. index .. " (" .. tostring(value) .. ") is not a whole number at least 0"
        end
      end
      return range("number", args[1], 1, 127) or range("mask", args[3], 0, 2 ^ (2 * spec.num_voices + 2) - 1)
    end,
  }
  for command, check in pairs(checks) do
    checks[command] = function(args) return check(args) or continuous(command, args) end
  end
  return checks
end

---------------------------------------------------------------------------
-- util
---------------------------------------------------------------------------

local function make_util()
  local util = {}
  -- lib/util.lua: util.time() is the wall clock in seconds, s + us / 1000000:
  -- a float, as here (also for a whole stub_now). In the stub it moves with
  -- the clocks (clock.advance, clock.run_for) and context.set_time(seconds)
  util.stub_now = 0
  function util.time() return util.stub_now + 0.0 end
  function util.clamp(n, min, max) return math.min(max, math.max(n, min)) end
  -- lib/util.lua's dbamp: below -80 dB is silence
  function util.dbamp(db)
    if db < -80 then db = -math.huge end
    return 10 ^ (db * 0.05)
  end
  function util.linlin(slo, shi, dlo, dhi, f)
    if f <= slo then return dlo
    elseif f >= shi then return dhi
    else return (f - slo) / (shi - slo) * (dhi - dlo) + dlo end
  end
  function util.linexp(slo, shi, dlo, dhi, f)
    if f <= slo then return dlo
    elseif f >= shi then return dhi
    else return (dhi / dlo) ^ ((f - slo) / (shi - slo)) * dlo end
  end
  function util.explin(slo, shi, dlo, dhi, f)
    if f <= slo then return dlo
    elseif f >= shi then return dhi
    else return math.log(f / slo) / math.log(shi / slo) * (dhi - dlo) + dlo end
  end
  function util.round(number, quant)
    if quant == 0 then return number end
    return math.floor(number / (quant or 1) + 0.5) * (quant or 1)
  end
  function util.file_exists(name)
    local file = io.open(name, "r")
    if file ~= nil then io.close(file) return true end
    return false
  end
  -- lib/util.lua runs "mkdir -p " .. path unquoted: a path with a space,
  -- quote or other shell character would make other folders (or run
  -- something), so the stub refuses it (#481)
  function util.make_dir(path)
    if type(path) ~= "string" or path:find("[^%w%._/%-+,:@=]") then
      error("util.make_dir: norns runs mkdir -p unquoted, and the shell would split or expand "
        .. tostring(path), 2)
    end
    os.execute("mkdir -p " .. path)
  end
  -- norns runs `ls -pL --group-directories-first`; BSD ls lacks the last flag
  function util.scandir(directory)
    local listing = {}
    local pipe = io.popen('ls -pL "' .. directory .. '" 2>/dev/null')
    for filename in pipe:read("*a"):gmatch("[^\r\n]+") do table.insert(listing, filename) end
    pipe:close()
    return listing
  end
  function util.os_capture(cmd, raw)
    local pipe = io.popen(cmd)
    local output = pipe:read("*a")
    pipe:close()
    if raw then return output end
    output = string.gsub(output, "^%s+", "")
    output = string.gsub(output, "%s+$", "")
    output = string.gsub(output, "[\n\r]+", " ")
    return output
  end
  return util
end

---------------------------------------------------------------------------
-- controlspec
---------------------------------------------------------------------------

local function make_controlspec(util)
  local ControlSpec = {}
  ControlSpec.__index = ControlSpec

  -- core/controlspec.lua's DbFaderWarp (math.log10 and math.pow are Lua
  -- 5.3 compatibility functions, so the stub spells them out)
  local function ampdb(amp) return math.log(amp, 10) * 20.0 end
  local function dbamp(db) return 10.0 ^ (db * 0.05) end
  local function db_map(spec, value)
    local range = dbamp(spec.maxval) - dbamp(spec.minval)
    if range >= 0 then
      return ampdb(value * value * range + dbamp(spec.minval))
    else
      return ampdb((1 - (1 - value) * (1 - value)) * range + dbamp(spec.minval))
    end
  end
  local function db_unmap(spec, value)
    local minval, maxval = spec.minval, spec.maxval
    if maxval - minval >= 0 then
      return math.sqrt((dbamp(value) - dbamp(minval)) / (dbamp(maxval) - dbamp(minval)))
    else
      return 1 - math.sqrt(1 - ((dbamp(value) - dbamp(minval)) / (dbamp(maxval) - dbamp(minval))))
    end
  end

  -- core/controlspec.lua: `s.default = default or minval` reads the unset
  -- global minval, so a spec made without a default has none (nil), and a
  -- control param made from it starts at raw 0 (params/control.lua)
  function ControlSpec.new(min, max, warp, step, default, units, quantum, wrap)
    local spec = setmetatable({}, ControlSpec)
    spec.minval = min or 0
    spec.maxval = max or 1
    spec.warp_name = (warp == "exp" or warp == "db") and warp or "lin"
    spec.step = step or 0
    spec.default = default
    spec.units = units or ""
    spec.quantum = quantum or 0.01
    spec.wrap = wrap or false
    return spec
  end

  function ControlSpec:map(value)
    local clamped = util.clamp(value, 0, 1)
    local mapped
    if self.warp_name == "exp" then
      mapped = util.linexp(0, 1, self.minval, self.maxval, clamped)
    elseif self.warp_name == "db" then
      mapped = db_map(self, clamped)
    else
      mapped = util.linlin(0, 1, self.minval, self.maxval, clamped)
    end
    return util.round(mapped, self.step)
  end

  -- core/controlspec.lua's copy: a new spec with the same range, warp,
  -- step, default, units and quantum (norns' copy leaves out wrap)
  function ControlSpec:copy()
    local spec = setmetatable({}, ControlSpec)
    spec.minval = self.minval
    spec.maxval = self.maxval
    spec.warp_name = self.warp_name
    spec.step = self.step
    spec.default = self.default
    spec.units = self.units
    spec.quantum = self.quantum
    return spec
  end

  -- core/controlspec.lua: a wrapping spec first wraps the value into its
  -- range by whole ranges (#478; norns loops forever on an infinite value or
  -- an empty range, the stub raises), then every spec rounds to the step and
  -- clamps
  function ControlSpec:unmap(value)
    local cliplo, cliphi = math.min(self.minval, self.maxval), math.max(self.minval, self.maxval)
    if self.wrap then
      local absrange = cliphi - cliplo
      if (value > cliphi or value < cliplo) and not (absrange > 0 and math.abs(value) ~= math.huge) then
        error("stub controlspec: a wrapping spec cannot wrap " .. tostring(value) .. " (norns would never return)", 2)
      end
      while value > cliphi do value = value - absrange end
      while value < cliplo do value = value + absrange end
    end
    local clamped = util.clamp(util.round(value, self.step), cliplo, cliphi)
    if self.warp_name == "exp" then
      return util.explin(self.minval, self.maxval, 0, 1, clamped)
    elseif self.warp_name == "db" then
      return db_unmap(self, clamped)
    end
    return util.linlin(self.minval, self.maxval, 0, 1, clamped)
  end

  return { new = ControlSpec.new, UNIPOLAR = ControlSpec.new(0, 1, "lin", 0, 0, "") }
end

---------------------------------------------------------------------------
-- params
---------------------------------------------------------------------------

-- norns stores numeric type codes in param.t (lua/core/paramset.lua); params:add
-- still takes the type name as a string. This is the one table of codes: the
-- locals below and ParamSet's tSEPARATOR ... tBINARY are built from it.
local PARAM_TYPE_CODES = {
  separator = 0, number = 1, option = 2, control = 3, file = 4, taper = 5, trigger = 6, group = 7, text = 8,
  binary = 9,
}
stubs.PARAM_TYPE_CODES = PARAM_TYPE_CODES
local codes = PARAM_TYPE_CODES
local tSEPARATOR, tNUMBER, tOPTION, tCONTROL = codes.separator, codes.number, codes.option, codes.control
local tFILE, tTRIGGER, tGROUP, tTEXT, tBINARY = codes.file, codes.trigger, codes.group, codes.text, codes.binary

-- The params norns adds before every script (lua/core/script.lua calls
-- audio.add_params() and clock.add_params() after params:clear()), in
-- order, with their types, ranges, group sizes and factory defaults
-- (core/state.lua; clock_tempo 120 rather than 90, the tempo the tests
-- assume). They cover every id in core/paramset.lua's system_param_ids
-- except "clock_midi_out", which norns never adds (its params are
-- clock_midi_out_1..16), so a script param with one of these ids collides
-- as it would on norns. Their actions do nothing, except clock_tempo's,
-- which sets the internal clock's tempo and calls
-- clock.tempo_change_handler like norns', and the three cut_input_*'s,
-- which set their softcut mixer level like norns'. clock.add_params' three clocks
-- (crow out, MIDI clock out, external tempo) are not started: they touch no
-- script state, and clock.advance() would mostly step them.
local function add_system_params(paramset, controlspec)
  local function db(id, name, max, default)
    paramset:add_control(id, name, controlspec.new(-math.huge, max, "db", 0, default, "dB"))
  end
  paramset:add_group("LEVELS", 9)
  db("output_level", "output", 6, 0); db("input_level", "input", 6, 0); db("monitor_level", "monitor", 6, 0)
  db("engine_level", "engine", 6, 0); db("softcut_level", "softcut", 6, 0); db("tape_level", "tape", 6, 0)
  paramset:add_separator("monitoring_separator", "monitoring")
  paramset:add_option("monitor_mode", "monitor mode", {"STEREO", "MONO"}, 1)
  paramset:add_number("headphone_gain", "headphone gain", 0, 63, 40)

  paramset:add_group("REVERB", 11)
  paramset:add_option("reverb", "reverb", {"OFF", "ON"}, 2)
  db("rev_eng_input", "input engine", 18, -9); db("rev_cut_input", "input softcut", 18, -9)
  db("rev_monitor_input", "input monitor", 18, -math.huge); db("rev_tape_input", "input tape", 18, -math.huge)
  db("rev_return_level", "return level", 18, 0)
  paramset:add_control("rev_pre_delay", "pre delay", controlspec.new(20, 100, "lin", 0, 60, "ms"))
  paramset:add_control("rev_lf_fc", "lf fc", controlspec.new(50, 1000, "exp", 0, 200, "hz"))
  paramset:add_control("rev_low_time", "low time", controlspec.new(0.1, 16, "lin", 0, 6, "s"))
  paramset:add_control("rev_mid_time", "mid time", controlspec.new(0.1, 16, "lin", 0, 6, "s"))
  paramset:add_control("rev_hf_damping", "hf damping", controlspec.new(1500, 20000, "exp", 0, 6000, "hz"))

  paramset:add_group("COMPRESSOR", 8)
  paramset:add_option("compressor", "compressor", {"OFF", "ON"}, 1)
  paramset:add_control("comp_mix", "mix", controlspec.new(0, 1, "lin", 0, 1, ""))
  paramset:add_control("comp_ratio", "ratio", controlspec.new(1, 20, "lin", 0, 4, ""))
  paramset:add_control("comp_threshold", "threshold", controlspec.new(-100, 10, "db", 0, -18, "dB"))
  paramset:add_control("comp_attack", "attack", controlspec.new(1, 1000, "exp", 0, 5, "ms"))
  paramset:add_control("comp_release", "release", controlspec.new(1, 1000, "exp", 0, 50, "ms"))
  paramset:add_control("comp_pre_gain", "pre gain", controlspec.new(-20, 60, "db", 0, 0, "dB"))
  paramset:add_control("comp_post_gain", "post gain", controlspec.new(-20, 60, "db", 0, 9, "dB"))

  paramset:add_group("SOFTCUT", 3)
  db("cut_input_adc", "input adc", 18, 0); db("cut_input_eng", "input engine", 18, 0)
  db("cut_input_tape", "input tape", 18, -math.huge)
  -- lua/core/audio.lua's three actions (norns.state.mix left out): a PSET
  -- read that changes one sets that mixer level, as on norns
  for _, entry in ipairs({{"cut_input_adc", "level_adc_cut"}, {"cut_input_eng", "level_eng_cut"},
    {"cut_input_tape", "level_tape_cut"}}) do
    paramset:set_action(entry[1], function(x) audio[entry[2]](util.dbamp(x)) end)
  end

  paramset:add_group("CLOCK", 29)
  paramset:add_option("clock_source", "source", {"internal", "midi", "link", "crow"}, 1)
  paramset:add_number("clock_tempo", "tempo", 1, 300, 120)
  -- lua/core/clock.lua's clock_tempo action (link and norns.state left out)
  paramset:set_action("clock_tempo", function(bpm)
    if paramset:string("clock_source") == "internal" then clock.internal.set_tempo(bpm) end
    if clock.tempo_change_handler ~= nil then clock.tempo_change_handler(bpm) end
  end)
  paramset:add_trigger("clock_reset", "reset")
  paramset:add_separator("link_separator", "link")
  paramset:add_number("link_quantum", "link quantum", 1, 32, 4)
  paramset:add_option("link_start_stop_sync", "link start/stop sync", {"disabled", "enabled"}, 1)
  paramset:add_separator("midi_clock_out_separator", "midi clock out")
  for port = 1, 16 do
    paramset:add_binary("clock_midi_out_" .. port, port .. ". none", "toggle", 0)
    paramset:hide("clock_midi_out_" .. port)  -- no MIDI device is connected yet
  end
  paramset:add_separator("midi_clock_in_separator", "midi clock in")
  local midi_clock_in_options = { "all", "none" }
  for port = 1, 16 do table.insert(midi_clock_in_options, tostring(port)) end
  paramset:add_option("clock_midi_in", "midi clock in", midi_clock_in_options, 1)
  paramset:add_separator("crow_clock_separator", "crow")
  paramset:add_option("clock_crow_out", "crow out", {"off", "output 1", "output 2", "output 3", "output 4"}, 1)
  paramset:add_number("clock_crow_out_div", "crow out div", 1, 32, 4)
  paramset:add_number("clock_crow_in_div", "crow in div", 1, 32, 4)
  -- the ones audio.lua and clock.lua keep out of PSET files (set_save false);
  -- the reverb, compressor and softcut levels are saved
  for _, id in ipairs({ "output_level", "input_level", "monitor_level", "engine_level", "softcut_level",
    "tape_level", "monitor_mode", "headphone_gain", "reverb", "compressor", "clock_source", "clock_tempo",
    "link_quantum", "link_start_stop_sync", "clock_midi_in", "clock_crow_out", "clock_crow_out_div",
    "clock_crow_in_div" }) do
    paramset:set_save(id, false)
  end
  for port = 1, 16 do paramset:set_save("clock_midi_out_" .. port, false) end
end

local function make_params(util, controlspec)
  -- ParamSet.tSEPARATOR etc., reachable as params.tOPTION like in norns
  local ParamSet = {}
  for type_name, code in pairs(PARAM_TYPE_CODES) do
    ParamSet["t" .. type_name:upper()] = code
  end
  ParamSet.__index = ParamSet

  -- open_group counts the params still to come in the current group, like
  -- norns' ParamSet.group (groups cannot nest); last_group is that group,
  -- kept after its last param until the next param shows where it ended
  local paramset = setmetatable({ params = {}, lookup = {}, action_log = {}, open_group = 0 }, ParamSet)
  local own_delta  -- a param object's delta (below, after ParamSet:set_raw)

  -- lua/core/params/file.lua's File:loaddir, run at every set that changes
  -- a file param's path to anything but "-": the path's folder is listed
  -- (util.scandir, a blocking `ls` through matron on norns, so a test
  -- counts listings by wrapping util.scandir), its files kept (never a
  -- folder, which ls -p marks with "/") and the path's place among them. A
  -- path with no folder lists nothing (#480). File.new lists too; the stub
  -- leaves that listing out (it only sets dir): it is norns' own cost at a
  -- param's creation, not one the script chooses, and Strata's eight file
  -- params made at every load_strata were 23,000 listings a run, doubling
  -- the suite's time
  local function load_file_dir(param)
    param.dir = param.path:match("(.*/)")
    if param.dir == nil then return end
    local name = param.path:match("[^/]*$")
    param.dirfiles = {}
    for _, file_name in ipairs(util.scandir(param.dir)) do
      if not file_name:find("/", 1, true) then
        param.dirfiles[#param.dirfiles + 1] = file_name
        if file_name == name then param.dirpos = #param.dirfiles end
      end
    end
  end

  local bang

  local function new_param(args)
    -- norns prints "unknown type" and adds nothing; the stub fails loudly
    if PARAM_TYPE_CODES[args.type] == nil then
      error("stub params: unknown param type " .. tostring(args.type))
    end
    local param = { id = args.id, name = args.name or args.id, t = PARAM_TYPE_CODES[args.type],
      action = args.action or function() end, hidden = false }
    if args.type == "control" then
      param.controlspec = args.controlspec or controlspec.UNIPOLAR
      -- params/control.lua: raw 0 when the spec has no default
      param.raw = param.controlspec.default and param.controlspec:unmap(param.controlspec.default) or 0
      param.formatter = args.formatter
    elseif args.type == "number" then
      param.min = args.min or -2147483648
      param.max = args.max or 2147483647
      param.default = args.default or 0
      param.value = param.default
      param.formatter = args.formatter
      param.wrap = args.wrap and param.min ~= param.max or false
    elseif args.type == "option" then
      param.options = {}
      local count = 0
      for key, value in pairs(args.options or {}) do
        param.options[key] = value
        count = count + 1
      end
      param.count = count
      param.default = args.default or 1
      param.selected = param.default
    elseif args.type == "binary" then
      -- norns reads o.behavior before setting it, so the default is always 0
      param.default = args.default or 0
      param.value = param.default
      param.behavior = args.behavior or "trigger"
    elseif args.type == "file" then
      param.path = args.path or "-"
      param.dir = param.path:match("(.*/)")  -- File.new's listing is left out (load_file_dir)
    elseif args.type == "text" then
      param.text = args.text or ""
    elseif args.type == "group" then
      param.n = args.n or 1
    elseif args.type == "trigger" or args.type == "separator" then
      param.value = nil
    else
      error("stub params: unsupported param type " .. tostring(args.type))
    end
    -- param objects expose the norns param methods (get/set/bang/string/delta)
    param.get = function() return ParamSet.get(paramset, param.id) end
    if param.t == tFILE then
      param.set = function(self, value, silent)
        if type(value) ~= "string" then error("file param needs a path string, got " .. tostring(value), 2) end
        if self.path == value then return end
        self.path = value
        if value ~= "-" then load_file_dir(self)
        else self.dir, self.dirfiles, self.dirpos = nil, nil, nil end
        if not silent then self:bang() end
      end
    else
      param.set = function(_, value, silent) return ParamSet.set(paramset, param.id, value, silent) end
    end
    param.bang = function() bang(param) end
    param.string = function() return ParamSet.string(paramset, param.id) end
    -- core/params/*.lua: the param's own delta does the work, and
    -- ParamSet:delta calls it, as norns' PARAMS menu does (so a script can
    -- replace one param's delta, #318)
    param.delta = function(_, delta) return own_delta(paramset, param, delta) end
    return param
  end

  -- Group sizes. norns cannot see where a group ends (it takes the next n
  -- params), so a wrong n silently moves params in or out of it. The stub
  -- requires a group to get all n params before the next group or the end
  -- of the list (check_groups), and the param after its last one to start a
  -- new section, a separator or a group: anything else means n is too small.
  local function check_group_size(param)
    local group = paramset.last_group
    if not group then return end
    local missing = paramset.open_group
    if param.t == tGROUP and missing >= 1 then
      error(string.format("stub params: group %s has only %d of its %d params before group %s (groups cannot nest)",
        group.id, group.n - missing, group.n, param.id), 0)
    elseif missing < 1 and param.t ~= tSEPARATOR and param.t ~= tGROUP then
      error(string.format("stub params: group %s ends after %d params, but %s follows with no separator or group "
        .. "(is the group's size too small?)", group.id, group.n, tostring(param.id)), 0)
    end
  end

  local function check_groups()
    local group = paramset.last_group
    if group and paramset.open_group >= 1 then
      error(string.format("stub params: group %s has only %d of its %d params at the end of the list",
        group.id, group.n - paramset.open_group, group.n), 0)
    end
  end

  -- separators and groups may reuse their own kind's id; any other collision
  -- is an error. lookup[id] is the param's index in params, as
  -- core/paramset.lua keeps it (#478)
  local function register(param)
    check_group_size(param)
    local existing = paramset.params[paramset.lookup[param.id] or 0]
    if existing then
      if param.t == tSEPARATOR or param.t == tGROUP then
        if existing.t ~= param.t then
          error((param.t == tGROUP and "group" or "separator") .. " collides with param: " .. param.id)
        end
      else
        error("parameter ID collision: " .. param.id)
      end
    end
    table.insert(paramset.params, param)
    paramset.lookup[param.id] = #paramset.params
    if param.t == tGROUP then
      paramset.last_group, paramset.open_group = param, param.n
    elseif paramset.open_group >= 1 then
      paramset.open_group = paramset.open_group - 1
    else
      paramset.last_group = nil
    end
  end

  -- core/paramset.lua's add and its add_* helpers return nothing: a script
  -- reaches a param through params:lookup_param(id) (#478)
  function ParamSet:add(args)
    assert(args.id, "params:add requires an id")
    if args.type == "group" then
      self:add_group(args.id, args.name, args.n)
      return
    end
    register(new_param(args))
  end

  -- params/separator.lua: the name defaults to the id, the id to the name
  function ParamSet:add_separator(id, name)
    local separator_name = name or id or "separator"
    register(new_param({ id = id or separator_name, name = separator_name, type = "separator" }))
  end

  function ParamSet:add_group(id, name, n)
    id = id or "group"
    local count = type(name) == "number" and name or (n or 1)
    local group_name = type(name) ~= "number" and name or id
    register(new_param({ id = id, name = group_name, type = "group", n = count }))
  end

  function ParamSet:add_number(id, name, min, max, default, formatter, wrap)
    self:add { type = "number", id = id, name = name, min = min, max = max, default = default,
      formatter = formatter, wrap = wrap }
  end

  function ParamSet:add_option(id, name, options, default)
    self:add { type = "option", id = id, name = name, options = options, default = default }
  end

  function ParamSet:add_control(id, name, spec, formatter)
    self:add { type = "control", id = id, name = name, controlspec = spec, formatter = formatter }
  end

  function ParamSet:add_file(id, name, path)
    self:add { type = "file", id = id, name = name, path = path }
  end

  function ParamSet:add_text(id, name, text)
    self:add { type = "text", id = id, name = name, text = text }
  end

  function ParamSet:add_trigger(id, name)
    self:add { type = "trigger", id = id, name = name }
  end

  function ParamSet:add_binary(id, name, behavior, default)
    self:add { type = "binary", id = id, name = name, behavior = behavior, default = default }
  end

  -- core/paramset.lua: an id through lookup, or an index into params
  function ParamSet:lookup_param(id)
    local param = (type(id) == "string" and self.lookup[id] and self.params[self.lookup[id]]) or self.params[id]
    if not param then error("invalid paramset index: " .. tostring(id)) end
    return param
  end

  -- a param's type code; an id that is no param raises, through lookup_param
  function ParamSet:t(id)
    return self:lookup_param(id).t
  end

  function ParamSet:set_action(id, func)
    self:lookup_param(id).action = func
  end

  function ParamSet:hide(id) self:lookup_param(id).hidden = true end
  function ParamSet:show(id) self:lookup_param(id).hidden = false end
  function ParamSet:visible(id) return not self:lookup_param(id).hidden end

  bang = function(param)
    if param.t == tSEPARATOR or param.t == tGROUP then return end
    if param.t == tTRIGGER then param.action(); return end
    if param.t == tBINARY and param.behavior == "trigger" then
      param.action(1)
      param.value = 0
      return
    end
    param.action(ParamSet.get(paramset, param.id))
  end

  function ParamSet:get(id)
    local param = self:lookup_param(id)
    if param.t == tCONTROL then return param.controlspec:map(param.raw) end
    if param.t == tOPTION then return param.selected end
    if param.t == tFILE then return param.path end
    if param.t == tTEXT then return param.text end
    if param.t == tGROUP then return param.n end
    if param.t == tSEPARATOR then return "" end
    return param.value
  end

  local function require_number(id, value)
    if type(value) ~= "number" then
      error("params:set(" .. id .. ") with non-number value " .. tostring(value), 3)
    end
  end

  local function update_midi_map(param, value)
    local map = norns.pmap.data[param.id]
    if map then
      map.value = util.round(util.linlin(map.out_lo, map.out_hi, map.in_lo, map.in_hi, value))
      if map.echo then midi.vports[map.dev]:cc(map.cc, map.value, map.ch) end
    end
  end

  -- each type follows its lua/core/params/*.lua set(): actions fire only on a
  -- change, except triggers (and trigger-behavior binaries), which always fire
  function ParamSet:set(id, value, silent)
    local param = self:lookup_param(id)
    local changed = false
    if param.t == tCONTROL then
      -- params/control.lua: set(v) is set_raw(controlspec:unmap(round(v, step))),
      -- so a wrapping spec wraps (#478) and set_raw fires the action
      require_number(id, value)
      self:set_raw(id, param.controlspec:unmap(util.round(value, param.controlspec.step)), silent)
      return
    elseif param.t == tNUMBER then
      require_number(id, value)
      if param.wrap then
        local range = param.max - param.min + 1
        while value > param.max do value = value - range end
        while value < param.min do value = value + range end
      end
      local clamped = util.clamp(value, param.min, param.max)
      if param.value ~= clamped then param.value = clamped; changed = true end
    elseif param.t == tOPTION then
      require_number(id, value)
      local selected = util.clamp(math.floor(value), 1, param.count)
      if param.selected ~= selected then param.selected = selected; changed = true end
    elseif param.t == tBINARY then
      if value == nil then value = 1 end
      require_number(id, value)
      if param.behavior == "trigger" then
        changed = value > 0
      else
        local state = value > 0 and 1 or 0
        if param.value ~= state then param.value = state; changed = true end
      end
    elseif param.t == tTRIGGER then
      -- norns' Trigger:set has no silent argument
      bang(param)
      return
    elseif param.t == tFILE then
      return param:set(value, silent)
    elseif param.t == tTEXT then
      if param.text ~= value then param.text = value; changed = true end
    end
    if changed and not silent then bang(param) end
    if param.t == tNUMBER then
      update_midi_map(param, param.value)
    elseif param.t == tOPTION then
      update_midi_map(param, param.selected)
    end
  end

  -- lua/core/params/control.lua (control params only; norns has no
  -- get_raw/set_raw on the other types, so the stub errors): get_raw is the
  -- 0-1 value as stored; set_raw wraps it (a wrapping spec) or clamps it to
  -- 0-1 and stores it unrounded (get rounds through controlspec:map), firing
  -- the action on a change unless silent
  local function control_param(self, id, method)
    local param = self:lookup_param(id)
    if param.t ~= tCONTROL then
      error("params:" .. method .. "(" .. tostring(id) .. ") on a param that is not a control", 3)
    end
    return param
  end

  function ParamSet:get_raw(id)
    return control_param(self, id, "get_raw").raw
  end

  function ParamSet:set_raw(id, value, silent)
    local param = control_param(self, id, "set_raw")
    require_number(id, value)
    if param.controlspec.wrap then
      while value > 1 do value = value - 1 end
      while value < 0 do value = value + 1 end
    end
    local raw = util.clamp(value, 0, 1)
    if param.raw ~= raw then
      param.raw = raw
      if not silent then bang(param) end
    end
    update_midi_map(param, param.raw)
  end

  -- core/paramset.lua: params:delta is the param object's own delta
  function ParamSet:delta(id, delta)
    self:lookup_param(id):delta(delta)
  end

  -- Each type's delta in core/params/*.lua: a control's is
  -- set_raw(raw + d * quantum), which wraps a wrapping spec (#478); a
  -- number's set(value + d); an option's rounds d away from 0 first
  own_delta = function(self, param, delta)
    local id = param.id
    if param.t == tCONTROL then
      self:set_raw(id, param.raw + delta * param.controlspec.quantum)
    elseif param.t == tNUMBER then
      self:set(id, param.value + delta)
    elseif param.t == tOPTION then
      local step = delta < 0 and math.floor(delta) or math.ceil(delta)
      self:set(id, param.selected + step)
    elseif param.t == tFILE and param.dirpos then
      if delta > 0 and param.dirpos < #param.dirfiles then param.dirpos = param.dirpos + 1
      elseif delta < 0 and param.dirpos > 1 then param.dirpos = param.dirpos - 1 end
      param:set(param.dir .. param.dirfiles[param.dirpos])
    elseif param.t == tBINARY then
      if param.behavior == "momentary" then
        self:set(id, delta)
      elseif param.behavior == "toggle" then
        if delta ~= 0 then self:set(id, param.value == 0 and 1 or 0) end
      elseif delta ~= 0 then
        bang(param)
      end
    end
  end

  -- each type's string() in lua/core/params/*.lua: a control without a
  -- formatter shows its value rounded to 0.01 and its units ("0.5 s",
  -- "0.25 " when there are none); a number or binary returns its value
  -- itself, a number, not a string
  function ParamSet:string(id)
    local param = self:lookup_param(id)
    if param.formatter then return param.formatter(param) end
    if param.t == tCONTROL then return util.round(self:get(id), 0.01) .. " " .. param.controlspec.units end
    if param.t == tOPTION then return param.options[param.selected] end
    if param.t == tFILE then
      if param.path == "-" then return "-" end
      return param.path:match("[^/]*$")
    end
    if param.t == tTEXT then return param.text end
    if param.t == tTRIGGER then return "" end
    if param.t == tGROUP or param.t == tSEPARATOR then return param.name end
    return param.value
  end

  -- like norns: everything but triggers (and idle trigger binaries) bangs
  function ParamSet:bang()
    for _, param in ipairs(self.params) do
      if param.t ~= tTRIGGER and not (param.t == tBINARY and param.behavior == "trigger" and param.value == 0) then
        bang(param)
      end
    end
  end

  -- lua/core/paramset.lua write/read/delete. A filename is an absolute path
  -- or a number n, the numbered PSET norns.state.data ..
  -- norns.state.shortname .. "-<NN>.pset" (NN two digits, the number the
  -- actions get; nil for a path). write saves every param but separators
  -- and triggers as `"id": value`, then calls params.action_write(filename,
  -- name, number); read sets them in file order, each through its own set()
  -- (so actions fire on a change unless silent), skipping trigger binaries,
  -- then calls params.action_read(filename, silent, number); delete removes
  -- the file and calls params.action_delete(filename, name, number), with
  -- the number its caller passes (the PSET menu passes it; a number
  -- filename gives none, as on norns). norns makes the data folder as the
  -- script loads: the stub makes it at a numbered write
  local function quote(text) return '"' .. text:gsub('"', '\\"') .. '"' end
  local function unquote(text) return (text:gsub('^"', ''):gsub('"$', ''):gsub('\\"', '"')) end

  local function numbered_pset(n)
    local number = string.format("%02d", n)
    return norns.state.data .. norns.state.shortname .. "-" .. number .. ".pset", number
  end

  function ParamSet:write(filename, name)
    local pset_number
    if type(filename) == "number" then
      filename, pset_number = numbered_pset(filename)
      util.make_dir(norns.state.data)
    end
    assert(type(filename) == "string", "stub params:write takes a path or a PSET number")
    local file = assert(io.open(filename, "w+"))
    if name then file:write("-- " .. name .. "\n") end
    for _, param in ipairs(self.params) do
      if param.id and param.save ~= false and param.t ~= tTRIGGER and param.t ~= tSEPARATOR then
        file:write(string.format("%s: %s\n", quote(param.id), tostring(self:get(param.id))))
      end
    end
    file:close()
    if self.action_write ~= nil then self.action_write(filename, name, pset_number) end
  end

  function ParamSet:delete(filename, name, pset_number)
    if type(filename) == "number" then filename = numbered_pset(filename) end
    assert(type(filename) == "string", "stub params:delete takes a path or a PSET number")
    os.remove(filename)
    if self.action_delete ~= nil then self.action_delete(filename, name, pset_number) end
  end

  function ParamSet:read(filename, silent)
    local pset_number
    if type(filename) == "number" then filename, pset_number = numbered_pset(filename) end
    assert(type(filename) == "string", "stub params:read takes a path or a PSET number")
    local file = io.open(filename, "r")
    if not file then return end
    file:close()
    local already_set = {}
    for line in io.lines(filename) do
      if line:sub(1, 2) == "--" then
        self.name = line:sub(4, -1)
      else
        local id, value = line:match('(".-")%s*:%s*(.*)')
        if id and value then
          local param = self.params[self.lookup[unquote(id)] or 0]
          if param and not already_set[param] then
            if param.t ~= tTEXT and tonumber(value) ~= nil then
              if not (param.t == tBINARY and param.behavior == "trigger") then
                param:set(tonumber(value), silent)
              end
            elseif value == "-inf" then
              param:set(-math.huge, silent)
            elseif value == "inf" then
              param:set(math.huge, silent)
            else
              param:set(value, silent)
            end
            already_set[param] = true
          end
        end
      end
    end
    if self.action_read ~= nil then self.action_read(filename, silent, pset_number) end
  end

  -- lua/core/paramset.lua: a param with save false is left out of params:write
  function ParamSet:set_save(id, state) self:lookup_param(id).save = state end

  add_system_params(paramset, controlspec)
  -- the script's params start a new list: the CLOCK group ends here
  paramset.last_group = nil

  return paramset, check_groups
end

---------------------------------------------------------------------------
-- clock (lua/core/clock.lua over matron's scheduler: clocks/clock_scheduler.cc,
-- the _clock_* functions and w_handle_clock_resume in weaver.cc)
---------------------------------------------------------------------------

-- matron's scheduler compares beats with C's FLT_EPSILON (2^-23)
local FLT_EPSILON = 2 ^ -23

-- lua/core/clock.lua's scheduler modes, as clock.sleep and clock.sync yield them
local SCHEDULE_SLEEP, SCHEDULE_SYNC = 0, 1

-- matron's scheduler has NUM_CLOCK_SCHEDULER_EVENTS (clock_scheduler.h) event slots
local SCHEDULER_SLOTS = 100

-- matron's scheduler tick: clock_scheduler_tick_thread_run posts the events
-- due, then sleeps usleep(1000) (clocks/clock_scheduler.cc), so a tick comes
-- every 1 ms and two wake-ups less than a tick apart can be posted by one.
-- Exported for the tests that allow a clock its tick (h.stubs)
local MATRON_TICK_SECONDS = 0.001
stubs.MATRON_TICK_SECONDS = MATRON_TICK_SECONDS

-- Errors raised while the scheduler resumed a coroutine. On norns
-- w_handle_clock_resume reports them on the console (l_report) and every
-- other clock keeps running, so the stub does not raise them either: it
-- keeps them here, shared by every installed clock, until a test claims them
-- (clock.take_errors()). The harness fails a test that leaves any behind
-- (stubs.take_clock_errors()), so an error can never pass unnoticed.
stubs.clock_errors = {}

function stubs.take_clock_errors()
  local errors = stubs.clock_errors
  stubs.clock_errors = {}
  return errors
end

-- Errors the script catches itself and prints as one line before carrying
-- on: the frame clock's parts, the playhead tick and the menu watch print
-- "strata: <what> failed: <error>", the scene sequencer "scene sequencer:
-- scene <n> failed: <error>". A quiet install's print records every such
-- line here (as well as in context.printed); the harness fails a test that
-- leaves one unclaimed, as it does a clock error, and
-- context.take_script_errors() claims them (#473)
local SCRIPT_ERROR_PATTERNS = { "^strata: [^\n]- failed: ", "^scene sequencer: scene %d+ failed: ",
  "^pset hook [^\n]-: ",     -- a 3.4 PSET hook that raised (lib/params_setup.lua)
  "^step output [^\n]-: " }  -- a 3.4 step output that raised (lib/sequencer.lua)
stubs.script_errors = {}

function stubs.take_script_errors()
  local errors = stubs.script_errors
  stubs.script_errors = {}
  return errors
end

local function note_script_error(line)
  for _, pattern in ipairs(SCRIPT_ERROR_PATTERNS) do
    if line:find(pattern) then table.insert(stubs.script_errors, line); return end
  end
end

-- luaL_checknumber's conversion and message
local function check_number(value, position, function_name)
  local number = (type(value) == "number" or type(value) == "string") and tonumber(value) or nil
  if number == nil then
    error(string.format("bad argument #%d to '%s' (number expected, got %s)", position, function_name, type(value)), 0)
  end
  return number
end

-- luaL_checkinteger's (Lua 5.3, matron's): a number or numeral string with
-- an integer value converts; another number raises "number has no integer
-- representation" (7.5, an infinity, NaN), anything else "number expected"
local function check_integer(value, position, function_name)
  local number = check_number(value, position, function_name)
  if number ~= math.floor(number) or number >= 2 ^ 63 or number < -2 ^ 63 then
    error(string.format("bad argument #%d to '%s' (number has no integer representation)", position, function_name), 0)
  end
  return number
end

-- luaL_checkstring's: a string, or a number Lua turns into one
local function check_string(value, position, function_name)
  if type(value) ~= "string" and type(value) ~= "number" then
    error(string.format("bad argument #%d to '%s' (string expected, got %s)", position, function_name, type(value)), 0)
  end
  return tostring(value)
end
-- the same checks for the stubs in files of their own (stub_softcut.lua, stub_crow.lua)
stubs.check_number, stubs.check_integer, stubs.check_string = check_number, check_integer, check_string

local function make_clock(util)
  -- events[coro_id] is the coroutine's scheduler event, as matron keeps it:
  -- type (SCHEDULE_SLEEP or SCHEDULE_SYNC), ready (waiting to fire),
  -- sleep_time (seconds) or sync_beat (on the beat timeline), scheduled_at
  -- and scheduled_beat (util.time() and the beat when it was scheduled),
  -- slot (its matron event slot) and order (a count of schedulings, so a
  -- step can tell a rescheduled event from the one it found). It outlives
  -- the wake-up, so a repeated sync counts on from its beat, and goes, with
  -- its slot, when the coroutine is canceled or ends.
  -- slots[n] is the coroutine holding event slot n: clock_scheduler_find_event
  -- gives a coroutine's first wait the lowest free slot, which it keeps until
  -- clock_scheduler_clear (clock.cancel). Each scheduler tick posts the due
  -- events in slot order, so slots order the events due at the same moment
  local clock = { threads = {}, sleep_log = {}, events = {}, slots = {}, tempo = 120 }
  local next_id, schedule_order = 1, 0
  -- slot_offsets[n] is the sync_beat_offset matron's event slot n holds: a
  -- field of the slot, not of its coroutine, so it outlives the coroutine
  -- (clock_scheduler_clear frees the slot and keeps it); nil (0) in a slot
  -- never used, as matron's static array starts zeroed
  local slot_offsets = {}
  -- the internal clock's beat timeline: beat_reference.beat at
  -- beat_reference.time, then one beat per 60 / clock.tempo seconds. A tempo
  -- change (clock.internal.set_tempo) keeps the beat, as matron's internal
  -- clock does (it takes the new tempo from its next tick, 1/24 beat later)
  local beat_reference = { beat = 0, time = 0 }

  local function beats_at(time) return beat_reference.beat + (time - beat_reference.time) * clock.tempo / 60 end
  local function time_of_beat(beat) return beat_reference.time + (beat - beat_reference.beat) * 60 / clock.tempo end

  -- clock_scheduler_next_clock_beat
  local function next_clock_beat(clock_beat, sync_beat, sync_beat_offset)
    local next_beat = math.ceil((clock_beat + FLT_EPSILON) / sync_beat) * sync_beat
    next_beat = next_beat + sync_beat_offset
    while next_beat < clock_beat + FLT_EPSILON do next_beat = next_beat + sync_beat end
    return math.max(next_beat, 0)
  end

  local function free_slot()
    for slot = 1, SCHEDULER_SLOTS do
      if clock.slots[slot] == nil then return slot end
    end
    -- matron returns false and the coroutine never wakes; the stub fails loudly
    error("clock: all " .. SCHEDULER_SLOTS .. " of matron's scheduler event slots are in use", 0)
  end

  local function ready_event(coro_id, event_type)
    local event = clock.events[coro_id]
    if not event then
      event = { slot = free_slot() }
      clock.slots[event.slot] = coro_id
    end
    schedule_order = schedule_order + 1
    event.type, event.ready, event.order = event_type, true, schedule_order
    event.scheduled_at, event.scheduled_beat = util.time(), beats_at(util.time())
    clock.events[coro_id] = event
    return event
  end

  -- _clock_schedule_sleep + clock_scheduler_schedule_sleep
  local function schedule_sleep(coro_id, seconds)
    seconds = check_number(seconds, 2, "clock_schedule_sleep")
    if seconds < 0 then seconds = 0 end
    ready_event(coro_id, SCHEDULE_SLEEP).sleep_time = util.time() + seconds
  end

  -- _clock_schedule_sync + clock_scheduler_schedule_sync: a sync by the
  -- coroutine whose last wait was a sync counts from that sync's beat
  -- (clock_scheduler.cc:171-173), so a late wake-up does not skip a beat
  local function schedule_sync(coro_id, sync_beat, offset)
    sync_beat = check_number(sync_beat, 2, "clock_schedule_sync")
    offset = offset == nil and 0 or check_number(offset, 3, "clock_schedule_sync")
    if sync_beat <= 0 then error(string.format("invalid sync beat: %f", sync_beat), 0) end
    local previous = clock.events[coro_id]
    local from = (previous and previous.type == SCHEDULE_SYNC) and previous.sync_beat or beats_at(util.time())
    local event = ready_event(coro_id, SCHEDULE_SYNC)
    -- its beats, and the slot's offset, as matron keeps them for a
    -- reschedule (set_beat): a coroutine holding its slot stores its offset;
    -- a first wait (matron's new-slot branch) lands with its own offset but
    -- leaves the slot's as it was (#957)
    if previous then slot_offsets[event.slot] = offset end
    event.sync_period = sync_beat
    event.sync_beat = next_clock_beat(from, sync_beat, offset)
  end

  -- lua/core/clock.lua's clock.resume. A coroutine canceled from inside that
  -- then sleeps or syncs is scheduled all the same (the yield comes after
  -- the cancel), so its wake-up resumes a coroutine that is no longer in
  -- clock.threads: coroutine.resume(nil) raises, as on norns
  local function resume(coro_id, ...)
    local coro = clock.threads[coro_id]
    local result, mode, time, offset = coroutine.resume(coro, ...)
    if coroutine.status(coro) == "dead" then
      if result then clock.cancel(coro_id) else error(mode, 0) end
    elseif result and mode ~= nil then
      local mode_name = (mode == SCHEDULE_SLEEP and "sleep") or (mode == SCHEDULE_SYNC and "sync") or tostring(mode)
      table.insert(clock.sleep_log, { id = coro_id, mode = mode_name, amount = time, offset = offset })
      if mode == SCHEDULE_SLEEP then
        schedule_sleep(coro_id, time)
      elseif mode == SCHEDULE_SYNC then
        schedule_sync(coro_id, time, offset)
      else
        error("invalid clock scheduler mode", 0)
      end
    end
  end

  function clock.run(func, ...)
    local coro = coroutine.create(func)
    local coro_id = next_id
    next_id = next_id + 1
    clock.threads[coro_id] = coro
    resume(coro_id, ...)
    return coro_id
  end

  -- _clock_cancel (luaL_checkinteger, then clock_scheduler_clear)
  function clock.cancel(coro_id)
    if check_number(coro_id, 1, "clock_cancel") % 1 ~= 0 then
      error("bad argument #1 to 'clock_cancel' (number has no integer representation)", 0)
    end
    local event = clock.events[coro_id]
    if event then clock.slots[event.slot] = nil end
    clock.events[coro_id] = nil
    clock.threads[coro_id] = nil
  end

  function clock.sleep(...)
    return coroutine.yield(SCHEDULE_SLEEP, ...)
  end

  function clock.sync(...)
    return coroutine.yield(SCHEDULE_SYNC, ...)
  end

  -- lua/core/clock.lua: static callback run when clock_tempo is set
  clock.tempo_change_handler = nil
  -- lua/core/clock.lua: the transport's static callbacks, nil until a script
  -- sets them; norns calls them (_norns.clock.start and stop) when the clock
  -- source starts or stops, and a test calls them as norns does
  clock.transport = { start = nil, stop = nil }

  -- What clock.get_tempo() reports while the internal clock has not yet
  -- published a tempo set on it: matron's clock thread reads the tempo
  -- before each tick's sleep and publishes it after the sleep
  -- (clock_internal.cc, clock_update_source_reference), so a change shows
  -- from the tick after next: at the latest one tick (1/24 beat) at the old
  -- tempo plus one at the new after the change. Until then the old tempo
  -- (`reported`) reads; a second change before then keeps it and starts the
  -- wait again. nil when nothing waits: clock.tempo reads (a test sets it
  -- itself for an external source's tempo)
  local unpublished = nil
  local INTERNAL_TICKS_PER_BEAT = 24

  -- the internal clock source (the clock_tempo param's action sets its tempo)
  clock.internal = {}
  function clock.internal.set_tempo(bpm)
    local reported = clock.get_tempo()
    local wait = 60 / (INTERNAL_TICKS_PER_BEAT * clock.tempo) + 60 / (INTERNAL_TICKS_PER_BEAT * bpm)
    beat_reference.beat, beat_reference.time = beats_at(util.time()), util.time()
    clock.tempo = bpm
    unpublished = { reported = reported, until_time = util.time() + wait }
  end

  -- matron pushes clock_get_tempo and clock_get_beats with lua_pushnumber
  -- (weaver.cc): floats, also for a whole tempo or beat
  function clock.get_tempo()
    if unpublished and util.time() < unpublished.until_time then return unpublished.reported + 0.0 end
    unpublished = nil
    return clock.tempo + 0.0
  end
  function clock.get_beat_sec() return 60.0 / clock.get_tempo() end
  function clock.get_beats() return beats_at(util.time()) + 0.0 end

  -- When the scheduler fires an event: a sleep at its wake time, a sync when
  -- the beat reaches its beat (at the current tempo), and never before it
  -- was scheduled (a sync counted from an old beat fires at once)
  local function fire_time(event)
    local due = event.type == SCHEDULE_SLEEP and event.sleep_time or time_of_beat(event.sync_beat)
    return math.max(due, event.scheduled_at)
  end

  -- A ready event's fire time when it is ever due, else nil. A sleep is due
  -- once clock_time reaches its time and a sync once clock_beat is past its
  -- beat (clock_scheduler.cc), so a sleep and a sync due at one time are
  -- both posted by any tick after it: one tick, as for every two wake-ups
  -- less than a tick apart (tick_at). An event whose fire time is not
  -- finite (a sleep of math.huge: a waiting quantized action's flash) is
  -- never due, as matron's tick never finds clock_time >= infinity: no
  -- helper takes it as the next event, posts it or moves time to it (#650)
  local function due_time(event)
    local time = event.ready and fire_time(event)
    if time and time < math.huge then return time end
    return nil
  end

  -- The first pending wake-up: the earliest due_time, or nil when nothing
  -- is due. A scan, with no list built or sorted, since the helpers check
  -- it before every delivery
  local function next_wake()
    local earliest
    for _, event in pairs(clock.events) do
      local time = due_time(event)
      if time and (earliest == nil or time < earliest) then earliest = time end
    end
    return earliest
  end

  -- Whether the event an entry found is still the one waiting (not
  -- canceled, fired or rescheduled since)
  local function still_waiting(entry)
    return clock.events[entry.id] == entry.event and entry.event.ready and entry.event.order == entry.order
  end

  -- The scheduler fires an event: w_handle_clock_resume calls clock.resume
  -- with the clock's time in seconds (a sleep) or in beats (a sync) that the
  -- tick posted it with: clock_time and clock_beat, sampled once per tick
  -- before any coroutine runs (clock_scheduler_tick_thread_run). advance()
  -- passes its step's `tick` ({time, beat}, sampled at the step's start, so
  -- a tempo change by an earlier resume in the step cannot move it).
  -- run_for and advance_until resume each event with its own wake-up (it
  -- may run up to a tick later, at its tick's time), so their tick is the
  -- event's: the time or beat it waited for, or the one it was scheduled at
  -- if that was later (taken from the event, not from a fire time worked
  -- out earlier). An error is reported, not raised
  local function fire(entry, tick)
    local event = entry.event
    event.ready = false
    local value
    if event.type == SCHEDULE_SYNC then
      value = tick and tick.beat or math.max(event.sync_beat, event.scheduled_beat)
    else
      value = tick and tick.time or math.max(event.sleep_time, event.scheduled_at)
    end
    local ok, message = pcall(resume, entry.id, value)
    if not ok then table.insert(stubs.clock_errors, tostring(message)) end
  end

  -- Test helper: claim the errors the scheduler's resumes raised (from every
  -- installed clock), so the harness does not fail the test for them
  clock.take_errors = stubs.take_clock_errors

  -- The resumes matron posted that Lua has not delivered yet, in the order
  -- posted (norns' event queue, as far as the clock goes): { entry,
  -- tick_time, first_wake, tick }, tick_time the time of the tick that
  -- posted it (never delivered before), first_wake its tick's first
  -- wake-up, tick nil for an event resumed with its own time or beat
  -- (fire). Only advance_until and run_for leave any between helper calls
  -- (the rest of a tick, or what a latency posted ahead), and every helper
  -- delivers them first
  local posted = {}

  -- One matron tick (clock_scheduler_tick_thread_run), the instant whose
  -- first event is due at `anchor` (or every event overdue by then): the
  -- ready events due before anchor + MATRON_TICK_SECONDS, which one tick
  -- can post before Lua delivers any (two wake-ups less than a tick apart
  -- can share a tick on a device: the stub's instant is matron's tick,
  -- ruling 92), in slot order as the tick posts them (each ready event
  -- holds a slot of its own), and the tick's time: the latest of their fire
  -- times (a tick posts an event only once it is due). Built once per tick,
  -- from its own events only
  local function tick_at(anchor)
    local due, latest = {}, anchor
    for coro_id, event in pairs(clock.events) do
      local time = due_time(event)
      if time and time < anchor + MATRON_TICK_SECONDS then
        table.insert(due, { id = coro_id, event = event, order = event.order, time = time, slot = event.slot })
        latest = math.max(latest, time)
      end
    end
    table.sort(due, function(left, right) return left.slot < right.slot end)
    return due, latest, anchor
  end

  -- The tick posts its events: each one's ready is cleared as matron
  -- clears it when it posts, and its resume waits in `posted`. Every
  -- posted resume is delivered (deliver_next), one whose coroutine was
  -- canceled since the post too, as norns delivers every EVENT_CLOCK_RESUME
  -- matron posted (w_handle_clock_resume): clock.resume finds no coroutine
  -- and raises, recorded as every resume's error is. So a reset, a jump or
  -- a cancel made by an earlier delivery leaves a later posted event as it
  -- was
  local function post(due, tick_time, first_wake, tick)
    for _, entry in ipairs(due) do
      entry.event.ready = false  -- posted
      table.insert(posted, { entry = entry, tick_time = tick_time, first_wake = first_wake, tick = tick })
    end
  end

  -- run_for's and advance_until's ticks, in time order: every tick due by
  -- `time` (its own time not after it), as matron has posted them by the
  -- time Lua delivers at `time` (with a latency, Lua runs behind its
  -- ticks). A tick due later posts nothing yet
  local function post_ticks_by(time)
    while true do
      local wake = next_wake()
      if not wake or wake > time then return end  -- its tick's time is at least its wake-up
      local due, tick_time, first_wake = tick_at(wake)
      if tick_time > time then return end
      post(due, tick_time, first_wake)
    end
  end

  -- When Lua delivers a posted resume: `latency` seconds after its wake-up,
  -- never before its tick or util.time()
  local function delivery_time(item, latency)
    return math.max(util.time(), item.tick_time, item.entry.time + latency)
  end

  -- Lua delivers the first posted resume (delivery_time), with util.time()
  -- at that moment; with post_due, every tick due by then is posted first
  -- (post_ticks_by), so a cancel this delivery makes never stops one of
  -- theirs. The delivered event's entry
  local function deliver_next(latency, post_due)
    local item = posted[1]
    local at = delivery_time(item, latency)
    if post_due then post_ticks_by(at) end
    table.remove(posted, 1)
    util.stub_now = at
    fire(item.entry, item.tick)
    return item.entry
  end

  -- Test helper: one scheduler step, the matron tick of the first pending
  -- event's instant (tick_at, at util.time() if that is later: every
  -- overdue event too), once the resumes another helper left posted are
  -- delivered. util.time() moves to the tick's time (never back); the tick
  -- posts its events with the time and beat it sampled (an event resumes
  -- with the step's, not its own), and every one is delivered, in slot
  -- order. Events scheduled during the step wait for the next one.
  -- before_delivery (optional) runs once the step's events are posted and
  -- before the first is delivered, as a reset, a jump or another event Lua
  -- handles first can fall between a tick's posts and its deliveries
  function clock.advance(before_delivery)
    while posted[1] do deliver_next(0) end
    local wake = next_wake()
    if not wake then return end
    local due, latest, first_wake = tick_at(math.max(util.time(), wake))
    local step_time = math.max(util.time(), latest)
    util.stub_now = step_time
    post(due, step_time, first_wake, { time = step_time, beat = beats_at(step_time) })
    if before_delivery then before_delivery() end
    while posted[1] do deliver_next(0) end
  end

  -- Test helper: run the scheduler, tick by tick in time order (tick_at,
  -- each tick's events posted before any is delivered, and every tick due
  -- by a delivery posted before it), until coroutine coro_id's resume has
  -- been delivered once (every clock due before it runs first, as on
  -- norns), and stop there: the resumes posted with it after its own stay
  -- posted, and the next helper call delivers them first. It must be
  -- waiting, or have its resume posted; it stops with an error as soon as
  -- another clock cancels it before its resume is posted. A cancel after
  -- the post (by an earlier resume of its tick) does not stop its
  -- delivery, which raises as on norns. A coroutine that sleeps forever
  -- (math.huge) is never due: it fails at once, running nothing (#650).
  -- before_delivery (optional) runs once coro_id's resume is posted (its
  -- event no longer ready) and before it is delivered, with util.time() at
  -- its delivery, as a reset, a jump or another event Lua handles first can
  -- fall between the two
  function clock.advance_until(coro_id, before_delivery)
    local function failure(why) error("clock.advance_until: coroutine " .. tostring(coro_id) .. " " .. why, 3) end
    local target = clock.events[coro_id]
    local waiting = { id = coro_id, event = target, order = target and target.ready and target.order }
    for _, item in ipairs(posted) do
      if item.entry.id == coro_id then waiting.order = item.entry.order end
    end
    if not waiting.order then
      failure((next_wake() or posted[1]) and "is not waiting" or "is not waiting: nothing is pending")
    end
    if target and target.ready and not (fire_time(target) < math.huge) then
      failure("never wakes: it sleeps forever (math.huge)")
    end
    local function is_target(entry) return entry.id == coro_id and entry.order == waiting.order end
    local function target_posted()
      for _, item in ipairs(posted) do
        if is_target(item.entry) then return true end
      end
      return false
    end
    for _ = 1, 1e6 do
      if not posted[1] then
        local wake = next_wake()
        if not wake then failure("never wakes: nothing is due") end
        post(tick_at(wake))
      end
      if before_delivery and is_target(posted[1].entry) then
        local at = delivery_time(posted[1], 0)
        post_ticks_by(at)
        util.stub_now = at
        before_delivery()
      end
      if is_target(deliver_next(0, true)) then return end
      if not target_posted() and not still_waiting(waiting) then
        failure("was canceled (or rescheduled) before it woke")
      end
    end
    failure("never woke")
  end

  -- Test helper: run the scheduler for `seconds`, tick by tick in time
  -- order (tick_at: each tick's events posted before any is delivered),
  -- once the resumes another helper left posted are delivered. Each posted
  -- resume is delivered `latency` seconds after its wake-up (default 0;
  -- never before its tick or util.time(), as one coroutine runs at a
  -- time), with util.time() at that moment, so a clock that sleeps many
  -- short steps falls behind one that sleeps once, as on norns, and every
  -- tick due by then is posted before it (post_ticks_by: Lua runs behind
  -- its ticks). Coroutines started or rescheduled meanwhile join in. Every
  -- tick whose first wake-up is due in the run (`latency` after it, too)
  -- is delivered whole; a later one waits, posted or not, for the next
  -- helper call. util.time() ends at the start time plus `seconds`, or at
  -- the last delivery when the run's last tick straddles its end (less
  -- than a tick, plus the latency, past it)
  function clock.run_for(seconds, latency)
    latency = latency or 0
    local end_time = util.time() + seconds
    local resumes = 0
    while true do
      if not posted[1] then
        local wake = next_wake()
        if not wake or math.max(util.time(), wake + latency) > end_time then break end
        post(tick_at(wake))
      end
      if posted[1].first_wake + latency > end_time then break end
      resumes = resumes + 1
      if resumes > 1e6 then error("clock.run_for: a coroutine never sleeps", 2) end
      deliver_next(latency, true)
    end
    util.stub_now = math.max(util.time(), end_time)
  end

  function clock.pending_count()
    local count = 0
    for _ in pairs(clock.threads) do count = count + 1 end
    return count
  end

  -- Test helpers: the clock source's transport, as matron's
  -- clock_start_from_source and clock_stop_from_source run it (clock.cc,
  -- for the source in use). A start puts the beat at 0 now and every
  -- waiting sync's beat at 0 (clock_scheduler_reset_sync_events), so each
  -- fires on the next tick and its coroutine's next sync counts on from
  -- beat 0; then it calls clock.transport.start, as _norns.clock.start does.
  -- A stop calls clock.transport.stop. Neither calls a handler that is nil.
  -- transport_reset is the start's reset alone: matron then posts
  -- EVENT_CLOCK_START, so Lua delivers every resume posted before the reset
  -- first, then the start (a test calls clock.transport.start itself), then
  -- the resumes the reset brings
  function clock.transport_reset()
    beat_reference.beat, beat_reference.time = 0, util.time()
    for _, event in pairs(clock.events) do
      if event.ready and event.type == SCHEDULE_SYNC then
        event.sync_beat = 0
        event.scheduled_at, event.scheduled_beat = util.time(), 0
      end
    end
  end

  function clock.transport_start()
    clock.transport_reset()
    if clock.transport.start ~= nil then clock.transport.start() end
  end

  function clock.transport_stop()
    if clock.transport.stop ~= nil then clock.transport.stop() end
  end

  -- Test helper: the clock source's beat jumps to beat now, with no
  -- transport start, as matron's clock_set_source does (a new clock source;
  -- crow's input division too, clock_reschedule_sync_events_from_source):
  -- every waiting sync is rescheduled from the new beat
  -- (clock_scheduler_reschedule_sync_events: the next multiple of its beats
  -- after it, plus its slot's offset, which a first sync never stored:
  -- slot_offsets), so its coroutine wakes there and counts its next sync on
  -- from that beat
  function clock.set_beat(beat)
    beat = check_number(beat, 1, "set_beat")
    beat_reference.beat, beat_reference.time = beat, util.time()
    for _, event in pairs(clock.events) do
      if event.ready and event.type == SCHEDULE_SYNC then
        event.sync_beat = next_clock_beat(beat, event.sync_period, slot_offsets[event.slot] or 0)
        event.scheduled_at, event.scheduled_beat = util.time(), beat
      end
    end
  end

  return clock
end

---------------------------------------------------------------------------
-- metro
---------------------------------------------------------------------------

-- core/metro.lua: Metro.num_script_metros (31-35 are norns' own)
local SCRIPT_METROS = 30

-- core/metro.lua's Metro.init(event, time, count), or init{event, time,
-- count}: time 1 and count -1 (forever) unless given; one of the 30 script
-- metros, or nil after printing "metro.init: nothing available" when all
-- are taken (#481). metro.all lists them in the order made. Nothing runs on
-- its own: a test calls a timer's event
local function make_metro()
  local metro = { all = {} }
  function metro.init(arg, arg_time, arg_count)
    local event, time, count = arg, arg_time or 1, arg_count or -1
    if type(arg) == "table" then event, time, count = arg.event, arg.time or 1, arg.count or -1 end
    if #metro.all >= SCRIPT_METROS then
      print("metro.init: nothing available")
      return nil
    end
    local timer = { time = time, count = count, running = false, event = event }
    function timer:start() self.running, self.is_running = true, true end
    function timer:stop() self.running, self.is_running = false, false end
    table.insert(metro.all, timer)
    return timer
  end
  -- Test helper: deliver one tick as core/metro.lua's _norns.metro does: the
  -- timer's event, if it has one, with the stage. A tick matron posted is
  -- delivered whatever happened since, so this is also a late tick, one
  -- delivered after the timer was stopped or the script cleaned up (#1384;
  -- Metro.free keeps the event, norns' script clear frees every metro)
  function metro.tick(timer, stage)
    if timer.event then timer.event(stage or 1) end
  end
  return metro
end

---------------------------------------------------------------------------
-- grid / arc (vports + devices, mirroring lua/core/grid.lua and arc.lua)
---------------------------------------------------------------------------

-- Grid:led -> _grid_set_led and Grid:all -> _grid_all_led (weaver.cc) read
-- x, y and the level with luaL_checkinteger; rel adds to the level, clamped
-- to 0..15 (dev_monome_grid_set_led, dev_monome_all_led), an absolute level
-- is stored as it is. matron does not check bounds; the stub fails on an
-- LED outside the grid or an absolute level outside 0..15, as the arc stub
-- does (#476)
local function make_led_device(cols, rows)
  local device = { cols = cols, rows = rows, leds = {}, refresh_count = 0, port = nil }
  local function relative(current, level) return math.min(15, math.max(0, current + level)) end
  function device:all(level, rel)
    level = check_integer(level, 2, "grid_all_led")
    if not rel and (level < 0 or level > 15) then error("grid all level out of range: " .. tostring(level), 2) end
    for x = 1, self.cols do
      self.leds[x] = self.leds[x] or {}
      for y = 1, self.rows do self.leds[x][y] = rel and relative(self.leds[x][y] or 0, level) or level end
    end
  end
  function device:led(x, y, level, rel)
    x, y = check_integer(x, 2, "grid_set_led"), check_integer(y, 3, "grid_set_led")
    level = check_integer(level, 4, "grid_set_led")
    if x < 1 or x > self.cols or y < 1 or y > self.rows then
      error(string.format("grid led out of bounds: %d,%d on %dx%d", x, y, self.cols, self.rows), 2)
    end
    self.leds[x] = self.leds[x] or {}
    if rel then
      self.leds[x][y] = relative(self.leds[x][y] or 0, level)
    elseif level < 0 or level > 15 then
      error("grid led level out of range: " .. tostring(level), 2)
    else
      self.leds[x][y] = level
    end
  end
  function device:refresh() self.refresh_count = self.refresh_count + 1 end
  function device:get_led(x, y) return (self.leds[x] and self.leds[x][y]) or 0 end
  device:all(0)
  return device
end

local function wrap_method(method)
  return function(self, ...)
    if self.device then return self.device[method](self.device, ...) end
  end
end

-- lua/core/grid.lua and arc.lua's update_devices(): every device leaves its
-- port, then each vport takes the device whose name it holds (a grid vport
-- also its cols and rows)
local function update_devices(kind)
  for _, device in pairs(kind.devices) do device.port = nil end
  for port, vport in ipairs(kind.vports) do
    vport.device = nil
    if vport.cols then vport.cols, vport.rows = 0, 0 end
    if vport.connected ~= nil then vport.connected = false end
    for _, device in pairs(kind.devices) do
      if device.name == vport.name then
        vport.device = device
        if vport.cols then vport.cols, vport.rows = device.cols, device.rows end
        device.port = port
        if vport.connected ~= nil then vport.connected = true end
      end
    end
  end
end

-- lua/core/menu/devices.lua's K3 in SYSTEM > DEVICES: port to_port takes the
-- name of the device on from_port, every other vport of that name (from_port)
-- becomes "none", then update_devices(); no add or remove is called. A device
-- that was on to_port is left on no port
local function reassign(kind, from_port, to_port)
  local name = kind.vports[from_port].name
  kind.vports[to_port].name = name
  for port, vport in ipairs(kind.vports) do
    if port ~= to_port and vport.name == name then vport.name = "none" end
  end
  update_devices(kind)
end

local function make_grid()
  -- devices[id], as norns keys them; plug, unplug and press name a port and
  -- act on the device its vport holds now
  local grid = { vports = {}, devices = {}, next_id = 1 }
  for port = 1, 4 do
    grid.vports[port] = {
      name = "none", device = nil, key = nil, cols = 0, rows = 0,
      led = wrap_method("led"), all = wrap_method("all"), refresh = wrap_method("refresh"),
      rotation = wrap_method("rotation"),
    }
  end
  function grid.connect(port) return grid.vports[port or 1] end
  function grid.add(device) end
  function grid.remove(device) end
  function grid.update_devices() update_devices(grid) end
  function grid.reassign(from_port, to_port) reassign(grid, from_port, to_port) end

  -- test helper: plug a device of the given size into a port
  function grid.plug(port, cols, rows)
    local device = make_led_device(cols, rows)
    device.id = grid.next_id
    grid.next_id = grid.next_id + 1
    device.name = "grid " .. device.id
    device.port = port
    -- Grid:rotation(val) (lua/core/grid.lua): matron turns the device to
    -- rotation val (0-3, a quarter turn each, from the device's own size;
    -- dev_monome_set_rotation leaves the LED buffer as it is), its rows and
    -- cols are read again (swapped for 1 and 3, as libmonome reports them),
    -- then update_devices() copies them to its vport
    device.native_cols, device.native_rows, device.rotation_value = cols, rows, 0
    function device:rotation(val)
      if not is_integer(val) or val < 0 or val > 3 then error("grid rotation must be 0-3, got " .. tostring(val), 2) end
      self.rotation_value = val
      if val % 2 == 1 then
        self.cols, self.rows = self.native_rows, self.native_cols
      else
        self.cols, self.rows = self.native_cols, self.native_rows
      end
      update_devices(grid)
    end
    grid.devices[device.id] = device
    local vport = grid.vports[port]
    vport.device = device
    vport.cols = cols
    vport.rows = rows
    vport.name = device.name
    if grid.add then grid.add(device) end
    return device
  end

  function grid.unplug(port)
    local vport = grid.vports[port]
    local device = vport.device
    if not device then return end
    if grid.remove then grid.remove(device) end
    grid.devices[device.id] = nil
    vport.device = nil
    vport.cols = 0
    vport.rows = 0
  end

  -- test helper: deliver a key event the way _norns.grid.key does, from the
  -- device on the port
  function grid.press(port, x, y, z)
    local device = grid.vports[port].device
    assert(device, "no grid on port " .. port)
    if device.key then device.key(x, y, z) end
    if device.port and grid.vports[device.port].key then
      grid.vports[device.port].key(x, y, z)
    end
  end

  return grid
end

local function make_arc()
  local util = make_util()
  -- devices[id], as for grids: plug, unplug, turn and push name a port and
  -- act on the device its vport holds now
  local arc = { vports = {}, devices = {}, next_id = 1 }
  for port = 1, 4 do
    arc.vports[port] = {
      name = "none", device = nil, delta = nil, key = nil,
      led = wrap_method("led"), all = wrap_method("all"), refresh = wrap_method("refresh"),
      segment = wrap_method("segment"),
    }
  end
  function arc.connect(port) return arc.vports[port or 1] end
  function arc.add(device) end
  function arc.remove(device) end
  function arc.update_devices() update_devices(arc) end
  function arc.reassign(from_port, to_port) reassign(arc, from_port, to_port) end

  function arc.plug(port)
    -- rings[ring][x] is matron's LED buffer (md->data), 4 rings of 64 LEDs;
    -- segments[ring] records the ring's last segment() call (from, to,
    -- level, rel and the 64 levels it computed) for the ring tests
    local device = { id = arc.next_id, name = "arc " .. arc.next_id, port = port, rings = {}, segments = {},
      refresh_count = 0, cleared = 0 }
    arc.next_id = arc.next_id + 1
    for ring = 1, 4 do
      device.rings[ring] = {}
      for x = 1, 64 do device.rings[ring][x] = 0 end
    end
    -- Arc:led -> _arc_set_led (luaL_checkinteger, the shared check_integer)
    -- -> dev_monome_arc_set_led: rel adds to the LED's level, clamped to
    -- 0..15; an absolute level is stored as it is. matron masks a ring or LED
    -- outside 1..4 / 1..64 into range; the stub fails instead, and like the
    -- grid stub rejects an absolute level outside 0..15
    function device:led(ring, x, level, rel)
      ring, x = check_integer(ring, 2, "arc_set_led"), check_integer(x, 3, "arc_set_led")
      level = check_integer(level, 4, "arc_set_led")
      if ring < 1 or ring > 4 or x < 1 or x > 64 then
        error(string.format("arc led out of bounds: ring %d, LED %d", ring, x), 2)
      end
      if rel then
        self.rings[ring][x] = math.min(15, math.max(0, self.rings[ring][x] + level))
      elseif level < 0 or level > 15 then
        error("arc led level out of range: " .. tostring(level), 2)
      else
        self.rings[ring][x] = level
      end
    end
    -- Arc:all -> dev_monome_all_led: rel adds to every level, clamped to
    -- 0..15; an absolute level outside 0..15 fails, as in led()
    function device:all(level, rel)
      level = check_integer(level, 2, "arc_all_led")
      if not rel and (level < 0 or level > 15) then error("arc all level out of range: " .. tostring(level), 2) end
      self.cleared = self.cleared + 1
      self.segments = {}
      for ring = 1, 4 do
        for x = 1, 64 do
          self.rings[ring][x] = rel and math.min(15, math.max(0, self.rings[ring][x] + level)) or level
        end
      end
    end
    function device:get_led(ring, x) return self.rings[ring][x] end
    -- lua/core/arc.lua's Arc:segment, line for line: angles reduce modulo
    -- 2*pi, each of the 64 LEDs gets round(overlap / LED width * level) and
    -- is set through led() with rel, so a full turn (0 -> 2*pi) lights nothing
    function device:segment(ring, from, to, level, rel)
      local tau = math.pi * 2

      local function overlap(a, b, c, d)
        if a > b then
          return overlap(a, tau, c, d) + overlap(0, b, c, d)
        elseif c > d then
          return overlap(a, b, c, tau) + overlap(a, b, 0, d)
        else
          return math.max(0, math.min(b, d) - math.max(a, c))
        end
      end

      local function overlap_segments(a, b, c, d)
        a = a % tau
        b = b % tau
        c = c % tau
        d = d % tau

        return overlap(a, b, c, d)
      end

      local m = {}
      local sl = tau / 64

      for i = 1, 64 do
        local sa = tau / 64 * (i - 1)
        local sb = tau / 64 * i

        local o = overlap_segments(from, to, sa, sb)
        m[i] = util.round(o / sl * level)
        self:led(ring, i, m[i], rel)
      end
      self.segments[ring] = { from = from, to = to, level = level, rel = rel, leds = m }
    end
    function device:refresh() self.refresh_count = self.refresh_count + 1 end
    arc.devices[device.id] = device
    arc.vports[port].device = device
    arc.vports[port].name = device.name
    if arc.add then arc.add(device) end
    return device
  end

  function arc.unplug(port)
    local device = arc.vports[port].device
    if not device then return end
    if arc.remove then arc.remove(device) end
    arc.devices[device.id] = nil
    arc.vports[port].device = nil
  end

  function arc.turn(port, ring, delta)
    local device = arc.vports[port].device
    if device.delta then device.delta(ring, delta) end
    if device.port and arc.vports[device.port].delta then arc.vports[device.port].delta(ring, delta) end
  end

  function arc.push(port, button, state)
    local device = arc.vports[port].device
    if device.key then device.key(button, state) end
    if device.port and arc.vports[device.port].key then arc.vports[device.port].key(button, state) end
  end

  return arc
end

---------------------------------------------------------------------------
-- encoders (norns.enc.accel/sens, mirroring lua/core/encoders.lua)
---------------------------------------------------------------------------

local function make_encoders()
  -- lua/core/script.lua resets every script to accel on, sensitivity 2
  local encoders = { accel = { true, true, true }, sens = { 2, 2, 2 }, tick = { 0, 0, 0 } }
  local api = {}
  function api.accel(n, enabled)
    for k = 1, 3 do
      if n == 0 or n == k then encoders.accel[k] = enabled; encoders.tick[k] = 0 end
    end
  end
  function api.sens(n, sensitivity)
    for k = 1, 3 do
      if n == 0 or n == k then
        encoders.sens[k] = math.min(16, math.max(1, sensitivity)); encoders.tick[k] = 0
      end
    end
  end
  encoders.api = api

  -- test helper: one hardware encoder event the way encoders.process_with_accel
  -- handles it; `interval` is the time since the previous event on that encoder
  function encoders.deliver(n, delta, interval)
    if encoders.accel[n] then
      if interval < 0.005 then delta = delta * 6
      elseif interval < 0.01 then delta = delta * 4
      elseif interval < 0.02 then delta = delta * 3
      elseif interval < 0.03 then delta = delta * 2
      end
    end
    encoders.tick[n] = encoders.tick[n] + delta
    if math.abs(encoders.tick[n]) >= encoders.sens[n] then
      local value = encoders.tick[n] / encoders.sens[n]
      value = (value > 0) and math.floor(value) or math.ceil(value)
      _G.enc(n, value)
      encoders.tick[n] = math.fmod(encoders.tick[n], encoders.sens[n])
    end
  end

  return encoders
end

---------------------------------------------------------------------------
-- screen / UI
---------------------------------------------------------------------------

-- The advance of each printable ASCII glyph (codes 32-126) in norns' screen
-- font, norns.ttf (04B_03) at 8 px, the font face and size matron starts
-- with, measured with Pillow from ~/src/norns/resources/norns.ttf (#479)
local GLYPH_ADVANCES = {
  4, 2, 4, 6, 5, 6, 6, 2, 3, 3, 4, 4, 3, 4, 2, 6,  -- 32-47:  !"#$%&'()*+,-./
  5, 3, 5, 5, 5, 5, 5, 5, 5, 5, 2, 2, 4, 4, 4, 5,  -- 48-63: 0-9 :;<=>?
  6, 5, 5, 4, 5, 4, 4, 5, 5, 4, 5, 5, 4, 6, 5, 5,  -- 64-79: @A-O
  5, 5, 5, 5, 4, 5, 5, 6, 5, 5, 4, 3, 6, 3, 4, 5,  -- 80-95: P-Z [\]^_
  3, 5, 5, 4, 5, 5, 4, 5, 5, 2, 3, 5, 2, 6, 5, 5,  -- 96-111: `a-o
  5, 5, 4, 5, 4, 5, 5, 6, 4, 5, 5, 4, 2, 4, 5,     -- 112-126: p-z {|}~
}
-- any other character: the widest printable ASCII advance, so a layout test
-- never passes a string norns draws wider ("●" is 6 px in norns.ttf)
local OTHER_GLYPH_ADVANCE = 6

-- The width norns' font advances `text` by: the sum of its glyphs'
-- advances (GLYPH_ADVANCES; the font has no kerning), each glyph's ink and
-- the blank column after it. The layout tests' box for a text (its ink
-- and one blank column, so two boxes that touch leave a pixel between
-- the inks). It counts UTF-8 characters, not bytes, so a multi-byte glyph
-- such as "●" is one.
function stubs.text_width(text)
  local width = 0
  for char in text:gmatch("[^\128-\191][\128-\191]*") do
    width = width + (#char == 1 and GLYPH_ADVANCES[char:byte() - 31] or OTHER_GLYPH_ADVANCE)
  end
  return width
end

-- What a norns' screen.text_extents returns for `text` (#1377): cairo's
-- ink width (matron's screen_text_extents passes cairo_text_extents'
-- width), from the first glyph with ink to the last one's ink, so the
-- last glyph's blank column and any space at either end count nothing.
-- Every glyph of norns.ttf at 8 px starts its ink at its origin and ends
-- it one column before its advance (test/fixtures/device-screen.lua).
function stubs.ink_width(text)
  local inked = text:match("^ *(.-) *$")
  if inked == "" then return 0 end
  return stubs.text_width(inked) - 1
end

-- Where a norns starts drawing an entry the stub recorded ({text, x,
-- align}): matron's screen_text_right moves left by the ink width, and
-- screen_text_center by half of it, before cairo_show_text, which places
-- each glyph at its origin rounded half up (cairo's _cairo_lround). A
-- leading space is not in the ink width, so a right-aligned text that
-- starts with one reaches past x.
function stubs.text_left(entry)
  if entry.align == "right" then return entry.x - stubs.ink_width(entry.text) end
  if entry.align == "center" then return math.floor(entry.x - stubs.ink_width(entry.text) / 2 + 0.5) end
  return entry.x
end

-- A model of cairo's stroke as norns paints it (#1380): line width 1,
-- miter joins (limit 10, cairo's default), butt or square caps, and
-- antialiasing off (lua/core/script.lua sets screen.aa(0) and
-- screen.line_width(1) for every script). The stroke's outline is built
-- as cairo's polygon stroker builds it: each side of the path offset by
-- half the width, the outer side of a corner through its miter point (or
-- beveled past the limit), the inner side through the corner itself; an
-- open path's two sides joined by its caps into one contour, a closed
-- path's kept as two. The outline is filled by the nonzero rule as
-- cairo's scan converter fills it with antialiasing off: an edge counts
-- on a row whose center is in its [top, bottom), its x taken 1/256 above
-- that center and floored to cairo's 24.8 fixed point, and a span lights
-- the columns whose centers are in its [left, right); on a path that is
-- not all horizontal and vertical lines, a span carries on over a gap of
-- one column. So a line from (x, y1) to (x, y2) lights column x - 1,
-- rows y1 to y2 - 1, and an outlined rect (x, y, w, h) the edges of
-- x - 1..x + w - 1 by y - 1..y + h - 1. The model is exact where it is
-- pinned, and only there: test/fixtures/device-screen.lua's lines and
-- outlines as a device lit them, its polylines as cairo 1.18 lit them,
-- and every wave the LFO page draws (lfo_waves, the polyline helper's one
-- caller: structure_test keeps it so). Elsewhere it is a pixel off here
-- and there: on 600 random polylines in the polyline helper's form
-- (pixel centers, square caps) it lit 260 pixels other than cairo on 174
-- of them, along steep segments and at turns, and on 3.9's LFO wave
-- (whole columns, fractional rows, butt caps) two pixels a device left
-- dark, at a gentle sine's ends. subpaths: {{points = {{x, y}, ...},
-- closed = bool}, ...}; returns the lit pixels on the 128x64 screen as
-- {x, y}.
local SCREEN_WIDTH, SCREEN_HEIGHT = 128, 64
local HALF_WIDTH = 0.5
local MITER_LIMIT = 10
local FIXED_ONE = 256  -- cairo's 24.8 fixed point
local function to_fixed(value) return math.floor(value * FIXED_ONE + 0.5) / FIXED_ONE end
-- cairo's scan converter takes an edge's x a fixed-point step above the
-- row's center (row + 127/256) and floors it to fixed point
local SAMPLE_ABOVE_CENTER = 1 / FIXED_ONE

-- The contours (closed point lists) of one subpath's stroke outline
local function stroke_contours(subpath, cap)
  local points = {}
  for _, point in ipairs(subpath.points) do
    local last = points[#points]
    if not last or last[1] ~= point[1] or last[2] ~= point[2] then points[#points + 1] = point end
  end
  local closed = subpath.closed
  if closed and #points > 1 and points[1][1] == points[#points][1] and points[1][2] == points[#points][2] then
    points[#points] = nil
  end
  if #points < 2 then
    -- a lone point: nothing with butt caps, a square with square caps
    if cap ~= "square" or not points[1] then return {} end
    local x, y = points[1][1], points[1][2]
    return {{{x - HALF_WIDTH, y - HALF_WIDTH}, {x + HALF_WIDTH, y - HALF_WIDTH},
      {x + HALF_WIDTH, y + HALF_WIDTH}, {x - HALF_WIDTH, y + HALF_WIDTH}}}
  end
  closed = closed and #points > 2
  local segments = {}
  for index = 1, closed and #points or #points - 1 do
    local from, to = points[index], points[index % #points + 1]
    local dx, dy = to[1] - from[1], to[2] - from[2]
    local length = math.sqrt(dx * dx + dy * dy)
    dx, dy = dx / length, dy / length
    -- the offset to side A (side B is its negative)
    segments[index] = {from = from, to = to, dx = dx, dy = dy, ox = -dy * HALF_WIDTH, oy = dx * HALF_WIDTH}
  end
  local side_a, side_b = {}, {}
  local function add(side, x, y, sign, segment)
    side[#side + 1] = {x + sign * segment.ox, y + sign * segment.oy}
  end
  -- the corner at the start of `outgoing`: each side gets the incoming
  -- segment's end, then the outer side its miter point (or nothing past
  -- the limit, a bevel) and the inner side the corner itself, then both
  -- the outgoing segment's start
  local function corner(incoming, outgoing)
    local vx, vy = outgoing.from[1], outgoing.from[2]
    local cross = incoming.dx * outgoing.dy - incoming.dy * outgoing.dx
    local dot = incoming.dx * outgoing.dx + incoming.dy * outgoing.dy
    add(side_a, vx, vy, 1, incoming)
    add(side_b, vx, vy, -1, incoming)
    if cross ~= 0 or dot < 0 then
      -- side A is outer when the path turns toward side B
      local a_outer = cross < 0
      local outer, inner = a_outer and side_a or side_b, a_outer and side_b or side_a
      local sign = a_outer and 1 or -1
      if (1 + dot) / 2 >= 1 / (MITER_LIMIT * MITER_LIMIT) then
        local scale = sign / (1 + dot)
        outer[#outer + 1] = {vx + (incoming.ox + outgoing.ox) * scale, vy + (incoming.oy + outgoing.oy) * scale}
      end
      inner[#inner + 1] = {vx, vy}
    end
    add(side_a, vx, vy, 1, outgoing)
    add(side_b, vx, vy, -1, outgoing)
  end
  local first, last = segments[1], segments[#segments]
  if closed then
    for index = 1, #segments do corner(segments[index == 1 and #segments or index - 1], segments[index]) end
    local reversed = {}
    for index = #side_b, 1, -1 do reversed[#reversed + 1] = side_b[index] end
    return {side_a, reversed}
  end
  local extend = cap == "square" and HALF_WIDTH or 0
  local sx, sy = first.from[1] - first.dx * extend, first.from[2] - first.dy * extend
  add(side_a, sx, sy, 1, first)
  add(side_b, sx, sy, -1, first)
  for index = 2, #segments do corner(segments[index - 1], segments[index]) end
  local ex, ey = last.to[1] + last.dx * extend, last.to[2] + last.dy * extend
  add(side_a, ex, ey, 1, last)
  add(side_b, ex, ey, -1, last)
  local contour = side_a
  for index = #side_b, 1, -1 do contour[#contour + 1] = side_b[index] end
  return {contour}
end

function stubs.stroke_pixels(subpaths, cap)
  local edges = {}
  -- a path of horizontal and vertical lines only: cairo paints its stroke
  -- as boxes, without the scan converter's gap rule below
  local rectilinear = true
  for _, subpath in ipairs(subpaths) do
    local points = subpath.points
    for index = 2, #points + (subpath.closed and 1 or 0) do
      local a, b = points[index - 1], points[(index - 1) % #points + 1]
      if a[1] ~= b[1] and a[2] ~= b[2] then rectilinear = false end
    end
  end
  for _, subpath in ipairs(subpaths) do
    for _, contour in ipairs(stroke_contours(subpath, cap)) do
      for index, a in ipairs(contour) do
        local b = contour[index % #contour + 1]
        local ax, ay, bx, by = to_fixed(a[1]), to_fixed(a[2]), to_fixed(b[1]), to_fixed(b[2])
        if ay ~= by then
          local direction = by > ay and 1 or -1
          if direction < 0 then ax, ay, bx, by = bx, by, ax, ay end
          edges[#edges + 1] = {top = ay, bottom = by, x = ax, slope = (bx - ax) / (by - ay), direction = direction}
        end
      end
    end
  end
  local pixels = {}
  for row = 0, SCREEN_HEIGHT - 1 do
    local center_y = row + 0.5
    local crossings = {}
    for _, edge in ipairs(edges) do
      if center_y >= edge.top and center_y < edge.bottom then
        local x = edge.x + (center_y - SAMPLE_ABOVE_CENTER - edge.top) * edge.slope
        crossings[#crossings + 1] = {x = math.floor(x * FIXED_ONE) / FIXED_ONE, direction = edge.direction}
      end
    end
    table.sort(crossings, function(a, b) return a.x < b.x end)
    -- spans of columns [first, after): the columns whose centers are in
    -- [left, right) where the winding is not 0
    local spans, winding, left = {}, 0, nil
    for _, crossing in ipairs(crossings) do
      local before = winding
      winding = winding + crossing.direction
      if before == 0 and winding ~= 0 then
        left = crossing.x
      elseif before ~= 0 and winding == 0 then
        local first, after = math.ceil(left - 0.5), math.ceil(crossing.x - 0.5)
        local last_span = spans[#spans]
        -- cairo's scan converter (a path that is not all horizontal and
        -- vertical lines) carries a span on over a gap of one column, an
        -- empty span (no column's center inside) included
        if last_span and not rectilinear and first <= last_span[2] + 1 then
          last_span[2] = math.max(last_span[2], after)
        elseif after > first or not rectilinear then
          spans[#spans + 1] = {first, after}
        end
      end
    end
    for _, span in ipairs(spans) do
      for column = math.max(0, span[1]), math.min(SCREEN_WIDTH - 1, span[2] - 1) do
        pixels[#pixels + 1] = {column, row}
      end
    end
  end
  return pixels
end

-- The pixels a norns lights for what the screen stub recorded, but the
-- texts, as {["x,y"] = level}, clipped to 128x64: each fill's and each
-- stroke's, painted in the order the draw painted them (`painted`, set at
-- each fill or stroke), so a later one wins a pixel both light. A fill
-- lights its path's rects as cairo_fill does by the nonzero rule (matron
-- sets no fill rule): a pixel whose center its rects wind round, each +1
-- or, drawn the other way round (a negative width or height), -1, to a
-- sum other than 0; so a rect inside another drawn the other way leaves
-- a hole (S.lib.ui_text.box_path). A stroke lights stubs.stroke_pixels'.
-- "x,y" with whole numbers: LuaJIT's math.ceil(-0.5) is -0, which a
-- plain concatenation writes "-0"
local PIXEL_KEY = "%d,%d"
function stubs.lit_pixels(screen)
  local fills, order = {}, {}
  for _, rect in ipairs(screen.rects) do
    if rect.filled then
      local key = rect.painted or 0
      if not fills[key] then
        fills[key] = {painted = key, level = rect.level, rects = {}}
        order[#order + 1] = fills[key]
      end
      table.insert(fills[key].rects, rect)
    end
  end
  for _, stroke in ipairs(screen.strokes) do order[#order + 1] = stroke end
  table.sort(order, function(a, b) return (a.painted or 0) < (b.painted or 0) end)
  local pixels = {}
  for _, shape in ipairs(order) do
    if shape.pixels then
      for _, pixel in ipairs(shape.pixels) do
        if pixel[1] >= 0 and pixel[1] < SCREEN_WIDTH and pixel[2] >= 0 and pixel[2] < SCREEN_HEIGHT then
          pixels[PIXEL_KEY:format(pixel[1], pixel[2])] = shape.level
        end
      end
    else
      local winding = {}
      for _, rect in ipairs(shape.rects) do
        local direction = ((rect.w < 0) ~= (rect.h < 0)) and -1 or 1
        local left, right = math.min(rect.x, rect.x + rect.w), math.max(rect.x, rect.x + rect.w)
        local top, bottom = math.min(rect.y, rect.y + rect.h), math.max(rect.y, rect.y + rect.h)
        for x = math.max(0, math.ceil(left - 0.5)), math.min(SCREEN_WIDTH, math.ceil(right - 0.5)) - 1 do
          for y = math.max(0, math.ceil(top - 0.5)), math.min(SCREEN_HEIGHT, math.ceil(bottom - 0.5)) - 1 do
            local key = PIXEL_KEY:format(x, y)
            winding[key] = (winding[key] or 0) + direction
          end
        end
      end
      for key, sum in pairs(winding) do
        if sum ~= 0 then pixels[key] = shape.level end
      end
    end
  end
  return pixels
end

local function make_screen()
  local screen = { texts = {}, lines = {}, rects = {}, strokes = {}, cursor_x = 0, cursor_y = 0, current_level = 15,
    cap = "butt" }
  -- the current path: the first line and rect drawn since the last fill or
  -- stroke (lua/core/screen.lua: both draw the current path, then clear it)
  local path_first_line, path_first_rect = 1, 1
  -- the same path as cairo holds it, for the stroke's pixels: its
  -- subpaths, each {points, closed}, and the one a line extends
  local subpaths, open_subpath = {}, nil
  function screen.clear()
    screen.texts = {}; screen.lines = {}; screen.rects = {}; screen.strokes = {}
    path_first_line, path_first_rect = 1, 1
    subpaths, open_subpath = {}, nil
  end
  -- matron's screen_line_cap: "round" and "square", anything else butt
  -- (the stub models butt and square; Strata's polyline helper uses them)
  function screen.line_cap(style)
    style = check_string(style, 1, "screen_line_cap")
    if style == "round" then error("screen.line_cap: round caps are not modeled", 2) end
    screen.cap = style == "square" and "square" or "butt"
  end
  -- matron's checks (weaver.cc): _screen_level takes luaL_checkinteger,
  -- the text calls luaL_checkstring, move, line and rect luaL_checknumber,
  -- so a value they refuse raises here as it does in a draw on norns (#475)
  function screen.level(level) screen.current_level = check_integer(level, 1, "screen_level") end
  function screen.move(x, y)
    screen.cursor_x, screen.cursor_y = check_number(x, 1, "screen_move"), check_number(y, 2, "screen_move")
    open_subpath = nil  -- cairo_move_to begins a subpath at the line that follows
  end
  -- each drawn string is recorded with its position, alignment and level
  local function record_text(str, align, function_name)
    table.insert(screen.texts, { x = screen.cursor_x, y = screen.cursor_y, text = check_string(str, 1, function_name),
      align = align, level = screen.current_level })
  end
  function screen.text(str) record_text(str, "left", "screen_text") end
  function screen.text_right(str) record_text(str, "right", "screen_text_right") end
  function screen.text_center(str) record_text(str, "center", "screen_text_center") end
  -- lua/core/screen.lua: text_extents(str) returns width, height; the
  -- width is a norns' ink width (stubs.ink_width, #1377)
  function screen.text_extents(str) return stubs.ink_width(check_string(str, 1, "screen_text_extents")), 8 end
  -- lines and rectangles are recorded too (from/to points, x/y/w/h), so
  -- tests can check that drawings stay in their area. screen.fill() marks
  -- the ones drawn since the last fill or stroke `filled = true`,
  -- screen.stroke() `filled = false` (a filled cell or an outline); nil
  -- until then
  function screen.line(x, y)
    x, y = check_number(x, 1, "screen_line"), check_number(y, 2, "screen_line")
    table.insert(screen.lines, { x1 = screen.cursor_x, y1 = screen.cursor_y, x2 = x, y2 = y,
      level = screen.current_level })
    if not open_subpath then
      open_subpath = {points = {{screen.cursor_x, screen.cursor_y}}, closed = false}
      subpaths[#subpaths + 1] = open_subpath
    end
    table.insert(open_subpath.points, {x, y})
    screen.cursor_x = x; screen.cursor_y = y
  end
  function screen.rect(x, y, w, h)
    x, y = check_number(x, 1, "screen_rect"), check_number(y, 2, "screen_rect")
    w, h = check_number(w, 3, "screen_rect"), check_number(h, 4, "screen_rect")
    table.insert(screen.rects, { x = x, y = y, w = w, h = h, level = screen.current_level })
    -- cairo_rectangle: a closed subpath, then the current point at x, y
    subpaths[#subpaths + 1] = {points = {{x, y}, {x + w, y}, {x + w, y + h}, {x, y + h}}, closed = true}
    open_subpath = nil
    screen.cursor_x, screen.cursor_y = x, y
  end
  -- the path is painted now, at the level in force now: the one set
  -- between building it and painting it wins (cairo's source color at
  -- cairo_stroke or cairo_fill, #474)
  local paints = 0  -- fills and strokes so far, for lit_pixels' order
  -- Boxes sharing one fill (#1398). By the nonzero rule alone a box
  -- (S.lib.ui_text.box_path: the box, then its inside drawn the other way
  -- round) winds 1 on its ring and 0 inside, so one fill lights the union
  -- of its shapes, as lit_pixels draws it. Cairo (pycairo 1.29.0 on cairo
  -- 1.18.4) agrees, but where a box's rect and a rect of another shape have
  -- vertical edges at one x over a shared stretch of y, its rectilinear
  -- fill sometimes loses part of a box's bottom ring row, which this model
  -- cannot foresee: every one of 40458 losses in 2.6 million ordered pairs
  -- of shapes up to 8x8 had such edges, and corner touches, stacked boxes,
  -- boxes nested a clear pixel apart and plain rects alone never lost. So a
  -- fill raises on those edges only. (Cairo's general, non-rectilinear fill
  -- would also light a 3-wide box's 1 px inside; no Strata fill takes it,
  -- as nothing in lib/ draws an arc or curve.)
  local function refuse_shared_edges()
    -- each rect's shape: a rect drawn the other way round is the inside of
    -- the rect before it (box_path's order)
    local shape, boxed, count = {}, {}, 0
    for index = path_first_rect, #screen.rects do
      local rect = screen.rects[index]
      if (rect.w < 0 or rect.h < 0) and count > 0 then
        shape[index] = count
        boxed[count] = true
      else
        count = count + 1
        shape[index] = count
      end
    end
    if not next(boxed) then return end
    local function edges(rect)
      local top, bottom = math.min(rect.y, rect.y + rect.h), math.max(rect.y, rect.y + rect.h)
      return {rect.x, rect.x + rect.w}, top, bottom
    end
    for first = path_first_rect, #screen.rects do
      for second = first + 1, #screen.rects do
        local a, b = shape[first], shape[second]
        if a ~= b and (boxed[a] or boxed[b]) then
          local xs_a, top_a, bottom_a = edges(screen.rects[first])
          local xs_b, top_b, bottom_b = edges(screen.rects[second])
          local top, bottom = math.max(top_a, top_b), math.min(bottom_a, bottom_b)
          for _, x_a in ipairs(xs_a) do
            for _, x_b in ipairs(xs_b) do
              if x_a == x_b and bottom > top then
                error(string.format("screen.fill: rects %d and %d of the path have vertical edges at x %g over y %g-%g, "
                  .. "where cairo can lose a box's bottom edge (#1398): move one a column over or fill them one by one",
                  first - path_first_rect + 1, second - path_first_rect + 1, x_a, top, bottom), 0)
              end
            end
          end
        end
      end
    end
  end
  local function end_path(filled)
    if filled then refuse_shared_edges() end
    paints = paints + 1
    for index = path_first_line, #screen.lines do
      screen.lines[index].filled, screen.lines[index].level = filled, screen.current_level
    end
    for index = path_first_rect, #screen.rects do
      screen.rects[index].filled, screen.rects[index].level = filled, screen.current_level
      screen.rects[index].painted = paints
    end
    path_first_line, path_first_rect = #screen.lines + 1, #screen.rects + 1
    subpaths, open_subpath = {}, nil
  end
  -- a stroke also records the pixels a norns lights for it (#1380):
  -- {level, pixels = {{x, y}, ...}} in screen.strokes
  function screen.stroke()
    if #subpaths > 0 then
      table.insert(screen.strokes, {level = screen.current_level, pixels = stubs.stroke_pixels(subpaths, screen.cap),
        painted = paints + 1})
    end
    end_path(false)
  end
  function screen.fill() end_path(true) end
  function screen.update() end
  function screen.font_size() end
  function screen.font_face() end
  -- every screen call since the last screen.clear(), clear included, by
  -- name (screen.calls[name]) and in all (screen.call_count): each is an
  -- event matron's screen thread runs, the cost of a frame (#1380)
  screen.calls, screen.call_count = {}, 0
  for name, call in pairs(screen) do
    if type(call) == "function" then
      screen[name] = function(...)
        if name == "clear" then screen.calls, screen.call_count = {}, 0 end
        screen.calls[name] = (screen.calls[name] or 0) + 1
        screen.call_count = screen.call_count + 1
        return call(...)
      end
    end
  end
  return screen
end

local function make_ui(util, screen)
  local UI = { ScrollingList = {} }
  UI.ScrollingList.__index = UI.ScrollingList
  function UI.ScrollingList.new(x, y, index, entries)
    assert(x and y and index and entries, "UI.ScrollingList.new requires all parameters")
    return setmetatable({ x = x, y = y, index = index, entries = entries,
      num_visible = 5, num_above_selected = 1, text_align = "left", active = true }, UI.ScrollingList)
  end
  -- lua/lib/ui.lua's ScrollingList:redraw, unchanged: row i at
  -- y + 5 + (i - 1) * 11, the selected entry at level 15 and the rest at 3,
  -- an empty string where the scroll offset runs past either end
  function UI.ScrollingList:redraw()
    local num_entries = #self.entries
    local scroll_offset = self.index - 1 - math.max(self.index - (num_entries - 2), 0)
    scroll_offset = scroll_offset - util.linlin(num_entries - self.num_above_selected, num_entries,
      self.num_above_selected, 0, self.index - 1) -- For end of list

    for i = 1, self.num_visible do
      if self.active and self.index == i + scroll_offset then screen.level(15)
      else screen.level(3) end
      screen.move(self.x, self.y + 5 + (i - 1) * 11)
      local entry = self.entries[i + scroll_offset] or ""
      if self.text_align == "center" then
        screen.text_center(entry)
      elseif self.text_align == "right" then
        screen.text_right(entry)
      else
        screen.text(entry)
      end
    end
    screen.fill()
  end
  return UI
end

---------------------------------------------------------------------------
-- tab: lib/tabutil.lua's tab.save and tab.load, ported unchanged (norns,
-- GPL-3.0), so scene and buffer files are written and read as on norns:
-- tabutil's "-- Table: {n}" layout, shared tables saved once, numbers
-- written with tostring (%.14g: they lose precision as on norns), functions
-- and userdata skipped, and the loaded file run unprotected
---------------------------------------------------------------------------

local function make_tab()
  local tab = {}

  function tab.save(tbl, filename)
    local charS, charE = "   ", "\n"
    local file, err = io.open(filename, "wb")
    if err then return err end

    -- initiate variables for save procedure
    local tables, lookup = { tbl }, { [tbl] = 1 }
    file:write("return {"..charE)

    for idx, t in ipairs(tables) do
      file:write("-- Table: {"..idx.."}"..charE)
      file:write("{"..charE)
      local thandled = {}

      for i, v in ipairs(t) do
        thandled[i] = true
        local stype = type(v)
        -- only handle value
        if stype == "table" then
          if not lookup[v] then
            table.insert(tables, v)
            lookup[v] = #tables
          end
          file:write(charS.."{"..lookup[v].."},"..charE)
        elseif stype == "string" then
          file:write(charS..string.format("%q", v)..","..charE)
        elseif stype == "number" then
          file:write(charS..tostring(v)..","..charE)
        elseif stype == "boolean" then
          file:write(charS..tostring(v)..","..charE)
        end
      end

      for i, v in pairs(t) do
        -- escape handled values
        if (not thandled[i]) then

          local str = ""
          local stype = type(i)
          -- handle index
          if stype == "table" then
            if not lookup[i] then
               table.insert(tables, i)
               lookup[i] = #tables
            end
            str = charS.."[{"..lookup[i].."}]="
          elseif stype == "string" then
            str = charS.."["..string.format("%q", i).."]="
          elseif stype == "number" then
            str = charS.."["..tostring(i).."]="
          elseif stype == "boolean" then
            str = charS.."["..tostring(i).."]="
          end

          if str ~= "" then
            stype = type(v)
            -- handle value
            if stype == "table" then
              if not lookup[v] then
                table.insert(tables, v)
                lookup[v] = #tables
              end
              file:write(str.."{"..lookup[v].."},"..charE)
            elseif stype == "string" then
              file:write(str..string.format("%q", v)..","..charE)
            elseif stype == "number" then
              file:write(str..tostring(v)..","..charE)
            elseif stype == "boolean" then
              file:write(str..tostring(v)..","..charE)
            end
          end
        end
      end
      file:write("},"..charE)
    end
    file:write("}")
    file:close()
  end

  -- `_` is an unset global here, as in tabutil: the first result is nil
  function tab.load(sfile)
    local ftables,err = loadfile(sfile)
    if err then return _, err end
    local tables = ftables()
    if tables ~= nil then
      for idx = 1, #tables do
        local tolinki = {}
        for i, v in pairs(tables[idx]) do
          if type(v) == "table" then
            tables[idx][i] = tables[v[1]]
          end
          if type(i) == "table" and tables[i[1]] then
            table.insert(tolinki, { i, tables[i[1]] })
          end
        end
        -- link indices
        for _, v in ipairs(tolinki) do
          tables[idx][v[2]], tables[idx][v[1]] =  tables[idx][v[1]], nil
        end
      end
      return tables[1]
    else
      return nil
    end
  end

  return tab
end

---------------------------------------------------------------------------
-- poll (lua/core/poll.lua)
---------------------------------------------------------------------------

-- polls CroneAudioContext registers before any engine loads
local SYSTEM_POLLS = { "cpu_peak", "cpu_avg", "amp_in_l", "amp_in_r", "amp_out_l", "amp_out_r",
  "pitch_in_l", "pitch_in_r" }

local function make_poll(engine_polls, engine_spec)
  local poll = { polls = {} }
  local function register(name)
    local entry = { name = name, callback = nil, time = 0.25, running = false }
    function entry:start() self.running = true end
    function entry:stop() self.running = false end
    poll.polls[name] = entry
  end
  for _, name in ipairs(SYSTEM_POLLS) do register(name) end
  for _, name in ipairs(engine_polls or {}) do register(name) end

  -- like norns: only registered polls exist; anything else returns nil
  function poll.set(name, callback)
    local entry = poll.polls[name]
    if entry then entry.callback = callback end
    return entry
  end

  -- matron receives an OSC float32 and pushes it with lua_pushnumber
  -- (weaver.cc, w_handle_poll_value), even for a whole number (#300, #1258).
  function poll.fire(name, value)
    local entry = poll.polls[name]
    assert(entry, "no poll named " .. tostring(name))
    if type(value) == "number" then value = float32(value) end
    if entry.running and entry.callback then entry.callback(value) end
  end

  -- test helper (no norns counterpart): the value the engine's bufferState
  -- poll sends for Lua slot `slot` (1..numBuffers; numBuffers + 1 is the
  -- slots' length report, load number 0) when the engine has received
  -- `load_number` loadBuffer commands for it, holding `seconds`. Built as
  -- the engine's bufferStateReport builds it, from the engine's own
  -- constants (bufferStateStride, numBuffers, bufferStateLoads), so no test
  -- hand-computes the encoding: ((load_number % bufferStateLoads) *
  -- (numBuffers + 1) + slot index) * bufferStateStride + seconds
  function poll.buffer_state_value(slot, load_number, seconds)
    local spec = assert(engine_spec, "buffer_state_value needs the engine spec")
    local slots, stride = spec.num_buffers, spec.buffer_state_stride
    local loads = spec.buffer_state_loads
    assert(type(slot) == "number" and slot == math.floor(slot) and slot >= 1 and slot <= slots + 1,
      "buffer_state_value: slot 1.." .. (slots + 1) .. ", got " .. tostring(slot))
    assert(type(load_number) == "number" and load_number == math.floor(load_number) and load_number >= 0,
      "buffer_state_value: a load number from 0, got " .. tostring(load_number))
    assert(slot <= slots or load_number == 0, "buffer_state_value: the length report names no load")
    assert(type(seconds) == "number" and seconds >= 0 and seconds < stride,
      "buffer_state_value: seconds 0.." .. stride .. ", got " .. tostring(seconds))
    return ((load_number % loads) * (slots + 1) + slot - 1) * stride + seconds
  end

  return poll
end

---------------------------------------------------------------------------
-- fileselect (lib/fileselect.lua): records the request instead of a menu.
-- A module, not a global: scripts get it from require "fileselect", as
-- norns' own files do. From play mode the real fs.enter calls
-- norns.menu.init(), whose _menu.set_mode(false) puts the script's redraw
-- back in the global `redraw` and calls it; fs.exit does the same before it
-- calls the callback with the chosen path or "cancel". The stub calls
-- norns.menu.init() there too (so a script's _menu.set_mode wrapper runs)
-- and makes those redraw() calls, and like fs it takes key and enc until
-- it closes (#985): the globals from play mode, the menu's handlers
-- through norns.menu.set from the menu (neither enter nor exit calls init
-- there). Its key and enc record what they get in `inputs`, and raise
-- after a test called `last.callback` itself. fs.redraw draws the file
-- list; the stub counts the calls in `redraws` and draws nothing. Like
-- fs.enter, enter stores the callback in `callback`: norns has one
-- selector, so a second enter (from a PARAMS file param) replaces the
-- first's.
---------------------------------------------------------------------------

-- lib/musicutil.lua's scale data and generate_scale (the scales' chord
-- tables left out), with note_num_to_freq and note_num_to_name
local function make_musicutil()
  local musicutil = {}
  musicutil.NOTE_NAMES = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}
  musicutil.SCALES = {
    {name = "Major", alt_names = {"Ionian"}, intervals = {0, 2, 4, 5, 7, 9, 11, 12}},
    {name = "Natural Minor", alt_names = {"Minor", "Aeolian"}, intervals = {0, 2, 3, 5, 7, 8, 10, 12}},
    {name = "Harmonic Minor", intervals = {0, 2, 3, 5, 7, 8, 11, 12}},
    {name = "Melodic Minor", intervals = {0, 2, 3, 5, 7, 9, 11, 12}},
    {name = "Dorian", intervals = {0, 2, 3, 5, 7, 9, 10, 12}},
    {name = "Phrygian", intervals = {0, 1, 3, 5, 7, 8, 10, 12}},
    {name = "Lydian", intervals = {0, 2, 4, 6, 7, 9, 11, 12}},
    {name = "Mixolydian", intervals = {0, 2, 4, 5, 7, 9, 10, 12}},
    {name = "Locrian", intervals = {0, 1, 3, 5, 6, 8, 10, 12}},
    {name = "Whole Tone", intervals = {0, 2, 4, 6, 8, 10, 12}},
    {name = "Major Pentatonic", alt_names = {"Gagaku Ryo Sen Pou"}, intervals = {0, 2, 4, 7, 9, 12}},
    {name = "Minor Pentatonic", alt_names = {"Zokugaku Yo Sen Pou"}, intervals = {0, 3, 5, 7, 10, 12}},
    {name = "Major Bebop", intervals = {0, 2, 4, 5, 7, 8, 9, 11, 12}},
    {name = "Altered Scale", intervals = {0, 1, 3, 4, 6, 8, 10, 12}},
    {name = "Dorian Bebop", intervals = {0, 2, 3, 4, 5, 7, 9, 10, 12}},
    {name = "Mixolydian Bebop", intervals = {0, 2, 4, 5, 7, 9, 10, 11, 12}},
    {name = "Blues Scale", alt_names = {"Blues"}, intervals = {0, 3, 5, 6, 7, 10, 12}},
    {name = "Diminished Whole Half", intervals = {0, 2, 3, 5, 6, 8, 9, 11, 12}},
    {name = "Diminished Half Whole", intervals = {0, 1, 3, 4, 6, 7, 9, 10, 12}},
    {name = "Neapolitan Major", intervals = {0, 1, 3, 5, 7, 9, 11, 12}},
    {name = "Hungarian Major", intervals = {0, 3, 4, 6, 7, 9, 10, 12}},
    {name = "Harmonic Major", intervals = {0, 2, 4, 5, 7, 8, 11, 12}},
    {name = "Hungarian Minor", intervals = {0, 2, 3, 6, 7, 8, 11, 12}},
    {name = "Lydian Minor", intervals = {0, 2, 4, 6, 7, 8, 10, 12}},
    {name = "Neapolitan Minor", alt_names = {"Byzantine"}, intervals = {0, 1, 3, 5, 7, 8, 11, 12}},
    {name = "Major Locrian", intervals = {0, 2, 4, 5, 6, 8, 10, 12}},
    {name = "Leading Whole Tone", intervals = {0, 2, 4, 6, 8, 10, 11, 12}},
    {name = "Six Tone Symmetrical", intervals = {0, 1, 4, 5, 8, 9, 11, 12}},
    {name = "Balinese", intervals = {0, 1, 3, 7, 8, 12}},
    {name = "Persian", intervals = {0, 1, 4, 5, 6, 8, 11, 12}},
    {name = "East Indian Purvi", intervals = {0, 1, 4, 6, 7, 8, 11, 12}},
    {name = "Oriental", intervals = {0, 1, 4, 5, 6, 9, 10, 12}},
    {name = "Double Harmonic", intervals = {0, 1, 4, 5, 7, 8, 11, 12}},
    {name = "Enigmatic", intervals = {0, 1, 4, 6, 8, 10, 11, 12}},
    {name = "Overtone", intervals = {0, 2, 4, 6, 7, 9, 10, 12}},
    {name = "Eight Tone Spanish", intervals = {0, 1, 3, 4, 5, 6, 8, 10, 12}},
    {name = "Prometheus", intervals = {0, 2, 4, 6, 9, 10, 12}},
    {name = "Gagaku Rittsu Sen Pou", intervals = {0, 2, 5, 7, 9, 10, 12}},
    {name = "In Sen Pou", intervals = {0, 1, 5, 2, 8, 12}},
    {name = "Okinawa", intervals = {0, 4, 5, 7, 11, 12}},
    {name = "Chromatic", intervals = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}},
  }
  -- same formula as lib/musicutil.lua
  function musicutil.note_num_to_freq(note_num) return 13.75 * (2 ^ ((note_num - 9) / 12)) end
  -- as lib/musicutil.lua writes it (60 is C3)
  function musicutil.note_num_to_name(note_num, include_octave)
    local name = musicutil.NOTE_NAMES[note_num % 12 + 1]
    if include_octave then name = name .. math.floor(note_num / 12 - 2) end
    return name
  end
  -- lib/musicutil.lua's lookup_data: an index, or a name or alt name (any case)
  local function lookup_data(lookup_table, search)
    if type(search) == "string" then
      search = string.lower(search)
      for i = 1, #lookup_table do
        if string.lower(lookup_table[i].name) == search then
          search = i
          break
        elseif lookup_table[i].alt_names then
          local found = false
          for j = 1, #lookup_table[i].alt_names do
            if string.lower(lookup_table[i].alt_names[j]) == search then
              search = i
              found = true
              break
            end
          end
          if found then break end
        end
      end
    end
    return lookup_table[search]
  end
  local function generate_scale_array(root_num, scale_data, length)
    local out_array = {}
    local scale_len = #scale_data.intervals
    local note_num
    local i = 0
    while #out_array < length do
      if i > 0 and i % scale_len == 0 then
        root_num = root_num + scale_data.intervals[scale_len]
      else
        note_num = root_num + scale_data.intervals[i % scale_len + 1]
        if note_num > 127 then break
        else table.insert(out_array, note_num) end
      end
      i = i + 1
    end
    return out_array
  end
  -- MIDI notes of a scale from root_num, octaves octaves long (lib/musicutil.lua)
  function musicutil.generate_scale(root_num, scale_type, octaves)
    if type(root_num) ~= "number" or root_num < 0 or root_num > 127 then return nil end
    scale_type = scale_type or 1
    octaves = octaves or 1
    local scale_data = lookup_data(musicutil.SCALES, scale_type)
    if not scale_data then return nil end
    local length = octaves * #scale_data.intervals - (math.floor(octaves + 0.5) - 1)  -- util.round(octaves)
    return generate_scale_array(root_num, scale_data, length)
  end
  return musicutil
end

local function make_fileselect()
  local fileselect = { last = nil, redraws = 0 }
  local entered = false  -- tests reset `last`; the real module keeps its list
  -- from play mode fs.enter and fs.exit call norns.menu.init(), which is
  -- set_mode(false): it draws the script's screen through norns.script's
  -- redraw (#521)
  local function menu_init_redraw()
    if norns.menu.status() then return end
    norns.menu.init()
  end
  function fileselect.redraw()
    -- the real one draws fs.list, which fs.enter sets up
    assert(entered, "fileselect.redraw before fileselect.enter")
    fileselect.redraws = fileselect.redraws + 1
  end
  function fileselect.refresh() fileselect.redraw() end
  -- fs.key and fs.enc: the stub's record what they get in `inputs`
  -- ({"key", n, z} or {"enc", n, d}) and do nothing else. On norns only
  -- fs.exit calls the callback, after it handed the keys back; a test that
  -- calls `last.callback` itself leaves the selector holding them, a state
  -- no device has, so input that reaches the selector then raises
  fileselect.inputs = {}
  local called_back = false
  local function take(kind, n, value)
    if called_back then
      error("a " .. kind .. " reached the file selector after the test called its callback itself (fs.exit hands"
        .. " the keys back first): end it with context.fileselect.close(path)", 3)
    end
    table.insert(fileselect.inputs, {kind, n, value})
  end
  function fileselect.key(n, z) take("key", n, z) end
  function fileselect.enc(n, d) take("enc", n, d) end
  -- fs.enter's swap (#985): from play mode it keeps the globals key, enc,
  -- redraw and refresh, puts its own key and enc and norns.none there, and
  -- norns.menu.init() routes them (its set_mode(false) puts norns.script's
  -- redraw back and calls it); from the menu norns.menu.set swaps the
  -- menu's handlers instead. One restore list, as fs keeps: a second enter
  -- replaces the first's
  local restore = {}
  local function take_input()
    if norns.menu.status() == false then
      restore = { key = rawget(_G, "key"), enc = rawget(_G, "enc"), redraw = rawget(_G, "redraw"),
        refresh = rawget(_G, "refresh") }
      _G.key, _G.enc = fileselect.key, fileselect.enc
      _G.redraw, _G.refresh = norns.none, norns.none
      menu_init_redraw()
    else
      restore = { key = norns.menu.get_key(), enc = norns.menu.get_enc(), redraw = norns.menu.get_redraw(),
        refresh = norns.menu.get_refresh() }
      norns.menu.set(fileselect.enc, fileselect.key, fileselect.redraw, fileselect.refresh)
    end
  end
  -- fs.exit's: what enter kept goes back (from play mode routed again by
  -- norns.menu.init()) before the callback runs
  local function give_input_back()
    if norns.menu.status() == false then
      _G.key, _G.enc, _G.redraw, _G.refresh = restore.key, restore.enc, restore.redraw, restore.refresh
      menu_init_redraw()
    else
      norns.menu.set(restore.enc, restore.key, restore.redraw, restore.refresh)
    end
  end
  function fileselect.enter(folder, callback, filter)
    -- fs.enter indexes the folder (fs.folder:sub(-1, -1)): anything but a
    -- string raises there (#481)
    if type(folder) ~= "string" then error("attempt to index a " .. type(folder) .. " value (field 'folder')", 2) end
    entered = true
    called_back = false
    -- `last.callback` is the callback, noting the call (close clears the note)
    local function call_back(path)
      called_back = true
      return callback(path)
    end
    fileselect.last = { folder = folder, callback = call_back, filter = filter }
    fileselect.callback = callback
    take_input()
    fileselect.redraw()
  end
  -- fs.pushd: open the selector in a folder below the one entered (norns'
  -- PARAMS menu passes a file param's dir, core/menu/params.lua), listing
  -- it as fs.getlist does: util.scandir, the folder between double quotes
  -- (#559). The folder is matched as a Lua pattern, as fs.pushd does; the
  -- listing is kept in `last.list`
  function fileselect.pushd(dir)
    local request = assert(fileselect.last, "fileselect.pushd before fileselect.enter")
    local subdir = dir:match(request.folder .. "(.*)")
    request.folders = request.folders or {}
    for match in subdir:gmatch("([^/]*)/") do table.insert(request.folders, match .. "/") end
    request.list = _G.util.scandir(request.folder .. table.concat(request.folders))
    fileselect.redraw()
  end
  -- Test helper: close the selector the way fs.exit does, with `path`
  -- chosen, or canceled when path is nil
  function fileselect.close(path)
    local request = assert(fileselect.last, "the file selector is not open")
    give_input_back()
    request.callback(path or "cancel")
    -- close's own call: a selector the closed one replaced (opened from play
    -- mode, then a PARAMS one over it) still takes the keys it holds
    called_back = false
  end
  return fileselect
end

-- The script's folder: the repo root, the folder above this file's
local script_folder = (debug.getinfo(1, "S").source:match("^@(.*)[/\\]") or ".") .. "/.."

-- lua/core/startup.lua's include(file): runs <folder><file>.lua with dofile
-- for the first of the script's folder (norns.state.path), _path.code and
-- _path.extn that holds it, so every call runs the file again (a module
-- included twice is two copies), and raises "MISSING INCLUDE" when none
-- does. The stub looks in the script's folder only. module_sources[file],
-- when set, is run in place of the file's text, under the file's chunk name
local function make_include(module_sources)
  return function(file)
    local path = script_folder .. "/" .. file .. ".lua"
    local source = module_sources[file]
    if source then
      print("including " .. path)
      return assert(load(source, "@" .. path))()
    end
    local handle = io.open(path, "r")
    if handle then
      handle:close()
      print("including " .. path)
      return dofile(path)
    end
    print("### MISSING INCLUDE: " .. file)
    error("MISSING INCLUDE: " .. file, 2)
  end
end

-- The slot length the engine runs, as the engine stub sees it: the
-- engine writes performance_active.data (in data_dir's strata/) at alloc,
-- before the script starts, and allocates what it wrote, so the test's file
-- (h.write_performance_active) is the engine's tier. The file is validated
-- by the script's own parser (lib/performance.lua's parse_active_text, run
-- on lib/constants.lua), so a file Lua rejects runs standard here too; no
-- file, or an invalid one, gives the standard tier's length
local performance_parser
function stubs.active_buffer_seconds(spec, data_dir)
  if not performance_parser then
    local constants = dofile(script_folder .. "/lib/constants.lua")
    performance_parser = dofile(script_folder .. "/lib/performance.lua")({ constants = constants })
  end
  local file = io.open((data_dir or "") .. "strata/performance_active.data", "r")
  local text = file and file:read("*a")
  if file then file:close() end
  local active = performance_parser.parse_active_text(text)
  return active and active.buffer_seconds or spec.standard_buffer_seconds
end

---------------------------------------------------------------------------
-- install / reset
---------------------------------------------------------------------------

-- Installs fresh stubs as globals. Returns a context table with handles to
-- the recorders and helpers.
-- lua/core/pmap.lua, the script's MIDI map (PARAMS > MAP), ported:
-- data[param id] = {cc, ch, dev, in_lo, in_hi, out_lo, out_hi, accum,
-- echo, value}, rev[dev][ch][cc] = the id mapped there (16 devices x 16
-- channels), new, remove, assign, refresh, clear, and write and read of
-- norns.state.data .. norns.state.shortname .. ".pmap" in norns' text.
-- norns writes through io.output and has the data folder from the script's
-- load; the stub writes through the file's handle and makes the folder.
-- Script.clear clears the map before every script and Script.run reads the
-- file before init (a test does that in before_init); norns writes it
-- when the MAP menu changes a map and when the PSET menu saves
local function make_pmap(util)
  local pmap = { data = {}, rev = {} }

  function pmap.new(id)
    pmap.data[id] = { cc = 100, ch = 1, dev = 1, in_lo = 0, in_hi = 127, out_lo = 0, out_hi = 1, accum = false,
      echo = false, value = 0 }
  end

  function pmap.remove(id)
    local p = pmap.data[id]
    if p then pmap.rev[p.dev][p.ch][p.cc] = nil end
    pmap.data[id] = nil
  end

  function pmap.assign(id, dev, ch, cc)
    local prev = pmap.rev[dev][ch][cc]
    if prev and prev ~= id then pmap.remove(prev) end
    local p = pmap.data[id]
    pmap.rev[p.dev][p.ch][p.cc] = nil
    p.dev, p.ch, p.cc = dev, ch, cc
    pmap.rev[dev][ch][cc] = id
  end

  function pmap.refresh()
    for k, v in pairs(pmap.data) do pmap.rev[v.dev][v.ch][v.cc] = k end
  end

  function pmap.clear()
    pmap.data = {}
    pmap.rev = {}
    for i = 1, 16 do
      pmap.rev[i] = {}
      for n = 1, 16 do pmap.rev[i][n] = {} end
    end
  end

  local function path() return norns.state.data .. norns.state.shortname .. ".pmap" end

  function pmap.write()
    local function quote(s) return '"' .. s:gsub('"', '\\"') .. '"' end
    util.make_dir(norns.state.data)
    local fd = assert(io.open(path(), "w+"))
    for k, v in pairs(pmap.data) do
      local line = string.format('%s:"{', quote(tostring(k)))
      for x, y in pairs(v) do line = line .. x .. "=" .. tostring(y) .. ", " end
      fd:write(line:sub(1, -3) .. '}"\n')
    end
    fd:close()
  end

  function pmap.read()
    local function unquote(s) return s:gsub('^"', ''):gsub('"$', ''):gsub('\\"', '"') end
    local fd = io.open(path(), "r")
    if not fd then return end
    fd:close()
    for line in io.lines(path()) do
      local name, value = string.match(line, "(\".-\")%s*:%s*(.*)")
      if name and value and tonumber(value) == nil then
        pmap.data[unquote(name)] = load("return " .. unquote(value))()
        if pmap.data[unquote(name)].echo == nil then pmap.data[unquote(name)].echo = false end
      end
    end
    pmap.refresh()
  end

  pmap.clear()
  return pmap
end

-- lua/core/menu/params.lua's norns.menu_midi_event(data, dev), which
-- _norns.midi.event calls after the vport's event for every message from a
-- device on a port ("send all midi to menu for param-cc-map"): a CC on a
-- mapped device, channel and number sets its param as norns does. The
-- MAP menu's learn is not modeled; the stub's midi.send does not call it,
-- so a test delivers a CC to it itself
local function make_menu_midi_event(util)
  return function(data, dev)
    local ch = data[1] - 175
    local cc = data[2]
    local v = data[3]
    if ch > 0 and ch < 17 then
      local r = norns.pmap.rev[dev][ch][cc]
      if r then
        local d = norns.pmap.data[r]
        local t = params:t(r)
        if d.accum then
          v = (v > 64) and 1 or -1
          d.value = util.clamp(d.value + v, d.in_lo, d.in_hi)
          v = d.value
        end
        local s = util.clamp(v, d.in_lo, d.in_hi)
        s = util.linlin(d.in_lo, d.in_hi, d.out_lo, d.out_hi, s)
        if t == params.tCONTROL or t == params.tTAPER then
          params:set_raw(r, s)
        elseif t == params.tNUMBER or t == params.tOPTION then
          s = util.round(s)
          params:set(r, s)
        elseif t == params.tBINARY then
          params:delta(r, s)
        end
      end
    end
  end
end

function stubs.install(options)
  local util = make_util()
  local controlspec = make_controlspec(util)
  local context = {
    signatures = options.signatures,
    engine_calls = {},
    printed = {},
  }

  local argument_checks = engine_argument_checks(assert(options.engine_spec, "stubs.install needs engine_spec"),
    function(param_id) return context.params.params[context.params.lookup[param_id] or 0] end,
    function() return stubs.active_buffer_seconds(options.engine_spec, options.data_dir) end)
  for command_name in pairs(context.signatures) do
    assert(argument_checks[command_name], "the engine stub has no argument check for engine." .. command_name)
  end

  -- The simulated engine holds its own handle, like sclang. Tests can
  -- publish a terminal entry and independently withhold its wake-up poll.
  local save_file, records_start
  local function bind_receipt(token)
    local name = "/strata-save-" .. token
    save_file = assert(io.open("/dev/shm" .. name, "r+b") or io.open("/tmp" .. name, "r+b"))
    save_file:setvbuf("no")
    local header = assert(save_file:read("*l"))
    assert(header == "strata-save-v1 " .. token)
    records_start = #header + 5
    save_file:seek("set", records_start - 4)
    assert(save_file:write("\0\0\0\1"))
    context.polls.fire("bufferSaveResult", 0)
  end

  -- Publish a complete SC receipt image without synthesizing cells or wakes.
  function context.write_save_receipt_cells(bytes)
    assert(save_file:seek("set", records_start))
    assert(save_file:write(bytes))
  end

  function context.save_result(value, lose_poll, bytes_written)
    local slots = options.engine_spec.num_buffers
    local code = math.floor(value / slots)
    local number, index = math.floor(code / 2), value % slots
    local word = string.char(math.floor(code / 16777216) % 256, math.floor(code / 65536) % 256,
      math.floor(code / 256) % 256, code % 256)
    save_file:seek("set", records_start + (index * 4 + (number - 1) % 4) * 8)
    assert(save_file:write((word .. word):sub(1, bytes_written)))
    if not lose_poll then context.polls.fire("bufferSaveResult", value) end
  end

  -- #1391: the engine's commands area (StrataCommands.sc), as the engine
  -- runs it: each command taken counts in its bucket (0-based: a voice's,
  -- numVoices the global one, numVoices + 1 the buffers'), each slot's
  -- loadBuffer commands count, and a check is answered on the commandCheck
  -- poll at once (context.engine_answers_checks; false: a test answers by
  -- hand). context.lose_engine_calls(n): the next n commands (never a
  -- check) are lost at the socket, kept in context.lost_engine_calls.
  -- #1420: whether each voice runs (running[voice], 0-based: a voiceOn
  -- starts it, a voiceOff stops it), against Lua's running voices in the
  -- check's mask (bits num_voices + 2 up); context.engine_voice_dies(voice)
  -- has the engine forget a voice's synths, as a judged start does
  -- #1550, #1851: a voiceOn that starts a stopped voice leaves its start
  -- unjudged (unjudged[voice], 0-based) until its judgment, and a check
  -- is answered negatively while a voice Lua runs has one (the engine's
  -- voiceStartPending). The engine judges it after the server's reply, so
  -- the stub judges every start after the check that first sees it
  -- (context.engine_judges_starts; false: kept until a test calls
  -- context.judge_engine_start(voice), 0-based). A voiceOff or
  -- engine_voice_dies judges it too: the voice's synths are no longer its
  -- current ones
  local command_spec = options.engine_spec
  local bucket_count = command_spec.num_voices + 2
  local commands_area = { taken = {}, baseline = {}, loads = {}, last_number = nil, last_diff = nil, pending_slots = {},
    recorded_after_load = {}, running = {}, unjudged = {} }
  for bucket = 0, bucket_count - 1 do commands_area.taken[bucket], commands_area.baseline[bucket] = 0, 0 end
  for voice = 0, command_spec.num_voices - 1 do commands_area.running[voice] = false end
  function context.engine_voice_dies(voice) commands_area.running[voice], commands_area.unjudged[voice] = false, nil end
  function context.judge_engine_start(voice) commands_area.unjudged[voice] = nil end
  context.engine_judges_starts = true
  for slot = 0, command_spec.num_buffers - 1 do commands_area.loads[slot] = 0 end
  context.engine_commands_area = commands_area
  context.engine_answers_checks = true
  context.engine_sample_rate = 48000
  context.engine_losses = 0
  context.lost_engine_calls = {}
  function context.lose_engine_calls(n) context.engine_losses = n end
  -- the next command named name (never a check) is lost at the socket
  context.engine_loss_names = {}
  function context.lose_engine_call(name) context.engine_loss_names[name] = (context.engine_loss_names[name] or 0) + 1 end
  local function count_command(name, args)
    local kind, voice, bucket = command_spec.command_buckets[name], args[1], command_spec.num_voices
    if kind == "none" then return end
    if kind == "voice" and is_integer(voice) and voice >= 0 and voice < command_spec.num_voices then
      bucket = voice
    elseif kind == "buffers" then
      bucket = command_spec.num_voices + 1
    end
    commands_area.taken[bucket] = (commands_area.taken[bucket] + 1) % command_spec.command_count_modulus
    -- Both recording commands have passed their argument checks here. An
    -- accepted take needs at least one rounded frame at norns' 48 kHz.
    local starts_take = (name == "recordBuffer" or name == "recordBufferRequest" or name == "recordBufferAfterLoad")
      and float32(args[2]) * context.engine_sample_rate >= 0.5
    if name == "loadBuffer" or name == "clearBuffer" or name == "stopRecord" or starts_take then
      commands_area.pending_slots[args[1]] = nil
      if name == "recordBufferAfterLoad" then commands_area.recorded_after_load[args[1]] = args[12]
      elseif not starts_take then commands_area.recorded_after_load[args[1]] = nil end
    end
    if name == "loadBuffer" then commands_area.loads[args[1]] = commands_area.loads[args[1]] + 1 end
    if (name == "voiceOn" or name == "voiceOff") and bucket == voice then
      if name == "voiceOff" then commands_area.unjudged[voice] = nil
      elseif not commands_area.running[voice] then commands_area.unjudged[voice] = true end
      commands_area.running[voice] = name == "voiceOn"
    end
  end
  local function answer_check(args)
    local modulus = command_spec.command_count_modulus
    local number, ack = args[1], args[2]
    local ack_mask, lua_runs = args[3] % 2 ^ bucket_count, math.floor(args[3] / 2 ^ bucket_count)
    local diff, differ, slots = {}, 0, 0
    for bucket = 0, bucket_count - 1 do diff[bucket] = (args[4 + bucket] - commands_area.taken[bucket]) % modulus end
    if ack == commands_area.last_number then
      commands_area.pending_slots = {}
      for bucket = 0, bucket_count - 1 do
        if math.floor(ack_mask / 2 ^ bucket) % 2 == 1 then commands_area.baseline[bucket] = commands_area.last_diff[bucket] end
      end
    end
    local pending = false
    for bucket = 0, bucket_count - 1 do
      local lua_runs_it = bucket < command_spec.num_voices and math.floor(lua_runs / 2 ^ bucket) % 2 == 1
      local runs_differ = bucket < command_spec.num_voices and lua_runs_it ~= commands_area.running[bucket]
      if diff[bucket] ~= commands_area.baseline[bucket] or runs_differ then differ = differ + 2 ^ bucket end
      if lua_runs_it and commands_area.unjudged[bucket] then pending = true end
    end
    for slot = 0, command_spec.num_buffers - 1 do
      local loads = args[4 + bucket_count + slot]
      local current = commands_area.loads[slot]
      local forward = (loads - current % modulus) % modulus
      local backward = modulus - forward
      if forward ~= 0 then
        if backward < forward and current >= backward then
          commands_area.loads[slot] = current - backward
        else
          commands_area.loads[slot] = current + forward
        end
        if commands_area.recorded_after_load[slot] ~= loads then commands_area.pending_slots[slot] = true end
      end
      commands_area.recorded_after_load[slot] = nil
      if commands_area.pending_slots[slot] then slots = slots + 2 ^ slot end
    end
    commands_area.last_number = number ~= ack and number or nil
    commands_area.last_diff = diff
    local value = (number % (command_spec.command_check_numbers + 1)) * 2 ^ (bucket_count + command_spec.num_buffers)
      + slots * 2 ^ bucket_count + differ
    -- answer: the magnitude, as the shared vectors give it; signed_answer:
    -- what the poll carries, negative while a start Lua runs is unjudged
    commands_area.answer = value
    commands_area.signed_answer = pending and -value or value
    if context.engine_judges_starts then commands_area.unjudged = {} end
    if context.engine_answers_checks then context.polls.fire("commandCheck", commands_area.signed_answer) end
  end

  -- As lua/core/engine.lua has it: Engine.commands[name] = {id, name, fmt,
  -- func} for each command the engine reported (ids from 1, here in name
  -- order), and Engine.__index answers engine.<name> with that entry's func
  -- (rawget otherwise). A name the engine lacks answers a function that
  -- raises when called, naming it
  local engine = { name = nil }
  local function checked_call(command_name)
      return function(...)
        local args = { ... }
        local count = select("#", ...)
        local signature = context.signatures[command_name]
        if not signature then
          error("engine." .. command_name .. " has no matching addCommand in the engine (lib/Engine_Strata.sc, lib/engine/)", 2)
        end
        if count ~= #signature then
          error(string.format("engine.%s called with %d args, signature \"%s\" expects %d",
            command_name, count, signature, #signature), 2)
        end
        for index = 1, #signature do
          local type_code = signature:sub(index, index)
          local value = args[index]
          -- a NaN fails every range comparison and an infinity passes an
          -- open one, so neither is a value (#477)
          local finite = type(value) == "number" and value == value and math.abs(value) ~= math.huge
          if type_code == "i" and not (finite and is_integer(value)) then
            error(string.format("engine.%s arg %d must be an integer, got %s", command_name, index, tostring(value)), 2)
          elseif type_code == "f" and type(value) ~= "number" then
            error(string.format("engine.%s arg %d must be a number, got %s", command_name, index, tostring(value)), 2)
          elseif type_code == "f" and not finite then
            error(string.format("engine.%s arg %d must be a finite number, got %s", command_name, index, tostring(value)), 2)
          elseif type_code == "s" and type(value) ~= "string" then
            error(string.format("engine.%s arg %d must be a string, got %s", command_name, index, tostring(value)), 2)
          end
        end
        local problem = argument_checks[command_name](args)
        if problem then error("engine." .. command_name .. ": " .. problem, 2) end
        -- #1391: a command lost at sclang's socket reaches nothing
        local named_loss = (context.engine_loss_names[command_name] or 0) > 0
        if command_name ~= "checkCommands" and (context.engine_losses > 0 or named_loss) then
          if named_loss then
            context.engine_loss_names[command_name] = context.engine_loss_names[command_name] - 1
          else
            context.engine_losses = context.engine_losses - 1
          end
          table.insert(context.lost_engine_calls, { name = command_name, args = args })
          return
        end
        table.insert(context.engine_calls, { name = command_name, args = args })
        if command_name == "checkCommands" then
          answer_check(args)
        else
          count_command(command_name, args)
        end
        if command_name == "bindSaveResults" then bind_receipt(args[1]) end
      end
  end
  local commands = {}
  local command_names = {}
  for command_name in pairs(context.signatures) do command_names[#command_names + 1] = command_name end
  table.sort(command_names)
  for id, command_name in ipairs(command_names) do
    commands[command_name] = { id = id, name = command_name, fmt = context.signatures[command_name],
      func = checked_call(command_name) }
  end
  engine.commands = commands
  setmetatable(engine, {
    __index = function(_, command_name)
      if commands[command_name] then return commands[command_name].func end
      return checked_call(command_name)
    end,
  })

  context.util = util
  context.controlspec = controlspec
  -- context.check_param_groups(): every group has all of its params (the
  -- harness calls it after init())
  context.params, context.check_param_groups = make_params(util, controlspec)
  context.clock = make_clock(util)
  function context.set_time(seconds) util.stub_now = seconds end
  context.metro = make_metro()
  context.grid = make_grid()
  context.arc = make_arc()
  context.screen = make_screen()
  context.UI = make_ui(util, context.screen)
  context.tab = make_tab()
  context.engine = engine
  context.midi = require("stub_midi")()
  -- lua/core/midi.lua's update_devices() and SYSTEM > DEVICES' reassign
  function context.midi.update_devices() update_devices(context.midi) end
  function context.midi.reassign(from_port, to_port) reassign(context.midi, from_port, to_port) end
  context.textentry = {}
  context.textentry.library = require("stub_textentry")(context.textentry)
  context.fileselect = make_fileselect()
  context.polls = make_poll(options.engine_polls, options.engine_spec)
  context.musicutil = make_musicutil()
  -- _menu.mode is true while the norns menu (K1) owns the keys and screen;
  -- in play mode _menu.key and norns.encoders.callback route the hardware
  -- keys and encoders to the script (set_mode(false) copies them from the
  -- globals key and enc). page_key, page_enc, page_redraw and
  -- page_refresh are the menu's page's handlers, which set_mode(true) puts
  -- in key, penc, redraw and refresh, as _menu.set_page does; they do
  -- nothing in the stub (the menu draws nothing). enc is _menu.enc, the
  -- encoders' callback while the menu is open: it passes E2, E3 and ALT+E1
  -- to penc (E1's panel change is not modeled)
  context.menu = { rebuilds = 0, mode = false, key = nil, alt = false, page_key = function() end,
    page_enc = function() end, page_redraw = function() end, page_refresh = function() end }
  context.menu.penc = context.menu.page_enc
  context.menu.redraw, context.menu.refresh = context.menu.page_redraw, context.menu.page_refresh
  function context.menu.enc(n, delta)
    if n ~= 1 or context.menu.alt then context.menu.penc(n, delta) end
  end
  -- lua/core/audio.lua's file_info(path) -> channels, frames, sample rate
  -- (matron's snd_file_inspect: 0, 0, 0 for a file libsndfile cannot open).
  -- A test lists the files it knows: context.audio.files[path] = {channels,
  -- frames, rate}; any other path reads as unopenable
  context.audio = { files = {}, levels = {} }
  -- 3.6's stubs: crow (norns.crow joins norns below), OSC, softcut and nb
  context.crow = require("stub_crow")()
  context.osc = require("stub_osc")()
  context.softcut = require("stub_softcut")()
  context.nb = require("stub_nb")()
  -- context.audio.register(path, {channels, frames, rate}) lists a file the
  -- test has no bytes for
  function context.audio.register(path, info)
    context.audio.files[path] = { info.channels, info.frames, info.rate }
  end
  -- A WAV file's header (PCM: 'fmt ' and 'data' chunks), as libsndfile reads
  -- it: channels, frames, rate; nil for anything else
  local function wav_header_info(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local bytes = file:read(4096) or ""
    file:close()
    if bytes:sub(1, 4) ~= "RIFF" or bytes:sub(9, 12) ~= "WAVE" then return nil end
    -- little-endian unsigned integer of `width` bytes at 1-based `at` (LuaJIT has no string.unpack)
    local function le(at, width)
      local value = 0
      for offset = width - 1, 0, -1 do value = value * 256 + (bytes:byte(at + offset) or 0) end
      return value
    end
    local channels, rate, bits, data_bytes
    local position = 13
    while position + 8 <= #bytes + 1 do
      local id, size = bytes:sub(position, position + 3), le(position + 4, 4)
      if id == "fmt " then
        channels, rate, bits = le(position + 10, 2), le(position + 12, 4), le(position + 22, 2)
      elseif id == "data" then
        data_bytes = size
        break
      end
      position = position + 8 + size + (size % 2)
    end
    if not (channels and rate and bits and data_bytes and channels > 0 and bits >= 8) then return nil end
    return channels, math.floor(data_bytes / (channels * math.floor(bits / 8))), rate
  end
  context.audio.api = {
    file_info = function(path)
      local info = context.audio.files[path]
      if info then return info[1], info[2], info[3] end
      local channels, frames, rate = wav_header_info(path)
      if channels then return channels, frames, rate end
      return 0, 0, 0
    end,
    -- lua/core/audio.lua's softcut and cut levels (:187-189, :352-372): the
    -- last value of each is context.audio.levels.<name>
    level_cut = function(value) context.audio.levels.cut = value end,
    level_adc_cut = function(value) context.audio.levels.adc_cut = value end,
    level_eng_cut = function(value) context.audio.levels.eng_cut = value end,
    level_tape_cut = function(value) context.audio.levels.tape_cut = value end,
    level_cut_rev = function(value) context.audio.levels.cut_rev = value end,
  }
  context.encoders = make_encoders()
  function context.menu.rebuild_params() context.menu.rebuilds = context.menu.rebuilds + 1 end
  -- lua/core/menu.lua's _menu.set_mode (#521): true opens the menu (K1, a
  -- script error): redraw and refresh become norns.none, the encoders and
  -- keys go to the menu (_menu.enc, its page's key). false returns to the
  -- script: the screen is cleared, redraw and refresh are norns.script's
  -- (what Script.load stored, never a later replacement of the globals),
  -- _menu.key and the encoders take the globals key and enc, and redraw()
  -- draws the script's screen. The screen save and restore, the menu's
  -- pages and the encoder settings are not modeled
  function context.menu.set_mode(mode)
    if mode == false then
      context.menu.mode = false
      context.screen.clear()
      context.screen.update()
      _G.redraw, _G.refresh = norns.script.redraw, norns.script.refresh
      context.menu.key = rawget(_G, "key")
      norns.encoders.callback = rawget(_G, "enc")
      _G.redraw()
    elseif mode == true then
      context.menu.mode, context.menu.alt = true, false
      _G.redraw, _G.refresh = norns.none, norns.none
      norns.encoders.callback = context.menu.enc
      context.menu.key, context.menu.penc = context.menu.page_key, context.menu.page_enc
      context.menu.redraw, context.menu.refresh = context.menu.page_redraw, context.menu.page_refresh
    end
  end

  _G.engine = engine
  -- options.module_sources: { ["lib/x"] = source } is run for include("lib/x")
  _G.include = make_include(options.module_sources or {})
  _G.util = util
  _G.controlspec = controlspec
  _G.params = context.params
  _G.clock = context.clock
  _G.metro = context.metro
  _G.grid = context.grid
  _G.arc = context.arc
  _G.screen = context.screen
  _G.tab = context.tab
  _G.midi = context.midi
  _G.fileselect = nil  -- lib/fileselect.lua is a module (package.preload below)
  _G.poll = context.polls
  _G.audio = context.audio.api
  _G.crow = context.crow.crow
  _G.osc = context.osc.osc
  _G.softcut = context.softcut.softcut
  _G.note_players = {}
  _G.nb_player_refcounts = nil  -- a host (nb's player.lua) creates it; norns' fresh globals never keep it
  _G.quote = context.crow.quote  -- core/crow.lua's global
  _G._menu = context.menu
  -- norns.platform: matron's board number (lua/core/norns.lua; 2 CM3, 3 Pi
  -- 3, 4 Pi 4, 5 CM4, 6 CM4S); 0, unknown, as off a norns. A test sets it
  -- lua/core/norns.lua: norns.none does nothing, norns.blank clears the
  -- screen; lua/core/script.lua: Script.clear puts norns.none in refresh,
  -- and Script.load stores the script's redraw and refresh in norns.script
  -- for the menu's set_mode(false) (load_strata does, after the script's
  -- chunk runs; before any load they are norns.blank and norns.none)
  local none = function() end
  local blank = function() context.screen.clear(); context.screen.update() end
  _G.refresh = none
  -- norns.state: the script's data folder and short name, as Script.load
  -- sets them (lua/core/state.lua), for numbered PSETs (params:write(1)),
  -- and the script's folder (path, with a trailing /, lua/core/script.lua;
  -- 3.8): options.script_dir, else <data_dir>script/, made empty, so no
  -- test start finds a factory set
  local script_path = options.script_dir or (options.data_dir .. "script/")
  _G.norns = { state = { data = options.data_dir .. "strata/", shortname = "strata", path = script_path },
    platform = 0, none = none,
    blank = blank, script = { redraw = blank, refresh = none },
    -- lua/core/pmap.lua (make_pmap), cleared as Script.clear does: empty
    -- until a test maps a param or reads the file
    pmap = make_pmap(util), menu_midi_event = make_menu_midi_event(util),
    enc = context.encoders.api, encoders = { callback = nil }, crow = context.crow.norns_crow,
    -- lua/core/menu.lua: norns.menu.status() returns _menu.mode, and
    -- norns.menu.init() (used by fileselect) calls _menu.set_mode(_menu.mode)
    menu = { status = function() return context.menu.mode end,
      init = function() _menu.set_mode(_menu.mode) end,
      -- the menu's key, page encoder, redraw and refresh, as
      -- fileselect swaps them (its redraw and refresh are kept, not drawn)
      set = function(new_enc, new_key, new_redraw, new_refresh)
        _menu.penc, _menu.key, _menu.redraw, _menu.refresh = new_enc, new_key, new_redraw, new_refresh
      end,
      get_enc = function() return _menu.penc end, get_key = function() return _menu.key end,
      get_redraw = function() return _menu.redraw end, get_refresh = function() return _menu.refresh end } }
  _G._path = { data = options.data_dir, audio = options.data_dir .. "audio/" }
  -- the audio folder and the script's in one mkdir (a process per load)
  local function shell_quoted(path) return "'" .. path:gsub("'", "'\\''") .. "'" end
  os.execute("mkdir -p " .. shell_quoted(_G._path.audio) .. " " .. shell_quoted(script_path))
  package.loaded["ui"] = context.UI
  package.preload["ui"] = function() return context.UI end
  package.loaded["musicutil"] = nil
  package.preload["musicutil"] = function() return context.musicutil end
  package.loaded["fileselect"] = nil
  package.preload["fileselect"] = function() return context.fileselect end
  package.loaded["pattern_time"] = nil
  package.preload["pattern_time"] = function() return require("stub_pattern_time")() end
  package.loaded["textentry"] = nil
  package.preload["textentry"] = function() return context.textentry.library end
  package.loaded["er"] = nil
  package.preload["er"] = function() return require("stub_er") end

  if options.quiet then
    _G.print = function(...)
      local parts = {}
      for index = 1, select("#", ...) do parts[index] = tostring((select(index, ...))) end
      local line = table.concat(parts, "\t")
      if #context.printed >= PRINTED_LINES_MAX then
        error("the script printed more than " .. PRINTED_LINES_MAX
          .. " lines: is a loop printing what it reads from context.printed? (#1321)", 2)
      end
      table.insert(context.printed, line)
      note_script_error(line)
    end
  end
  -- claims the errors the script caught and printed (SCRIPT_ERROR_PATTERNS)
  context.take_script_errors = stubs.take_script_errors

  function context.clear_engine_calls() context.engine_calls = {} end
  function context.calls_named(name)
    local matches = {}
    for _, call in ipairs(context.engine_calls) do
      if call.name == name then table.insert(matches, call) end
    end
    return matches
  end

  return context
end

stubs.shallow_copy = shallow_copy
stubs.make_tab = make_tab

return stubs
