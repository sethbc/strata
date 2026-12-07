-- stub_softcut.lua
-- Stand-in for norns' lua/core/softcut.lua: the global `softcut` holds
-- every function of the module's public list (SC.* in softcut.lua) and
-- records each call as {name, arg1, arg2, ...} in context.softcut.calls;
-- a name the real module lacks raises, so a typo fails a test. A call
-- matron would refuse raises its error and is not recorded (MATRON below,
-- #2004): softcut.play(1, true) raises "bad argument #3 to 'cut_param'
-- (number expected, got boolean)".
-- context.softcut.value(name, ...) returns the argument after the leading
-- ones given, from the last call of that name whose leading arguments
-- match (softcut.rate(1, 0.5): value("rate", 1) == 0.5), nil before any.
-- softcut.reset() clears the calls and puts norns' do-nothing back as the phase
-- callback (so firing it then does nothing). event_phase, event_position and
-- event_render keep their callback: context.softcut.fire(name, ...) calls
-- it (and raises when none is set). defaults() and params() raise "not
-- modeled".
-- softcut.VOICE_COUNT is 6 and BUFFER_SIZE 16777216 / 48000. The audio
-- level functions (audio.level_eng_cut, level_cut, ...) live in
-- norns_stubs.lua's audio table and record context.audio.levels.

local FUNCTIONS = {
  "level", "pan", "level_input_cut", "level_cut_cut", "play", "rate", "loop_start", "loop_end", "loop",
  "fade_time", "rec_level", "pre_level", "rec", "rec_offset", "position", "buffer", "voice_sync",
  "pre_filter_fc", "pre_filter_fc_mod", "pre_filter_rq", "pre_filter_lp", "pre_filter_hp",
  "pre_filter_bp", "pre_filter_br", "pre_filter_dry",
  "filter_fc", "filter_fc_mod", "filter_rq", "filter_lp", "filter_hp", "filter_bp", "filter_br", "filter_dry",
  "post_filter_fc", "post_filter_rq", "post_filter_lp", "post_filter_hp", "post_filter_bp",
  "post_filter_br", "post_filter_dry",
  "level_slew_time", "pan_slew_time", "recpre_slew_time", "rate_slew_time",
  "phase_quant", "phase_offset", "poll_start_phase", "poll_stop_phase", "enable",
  "buffer_clear", "buffer_clear_channel", "buffer_clear_region", "buffer_clear_region_channel",
  "buffer_copy_mono", "buffer_copy_stereo", "buffer_read_mono", "buffer_read_stereo",
  "buffer_write_mono", "buffer_write_stereo", "render_buffer",
  "query_position",
}

-- What softcut.lua hands matron (weaver.cc) for each function: matron's
-- function, the argument number the script's first argument has there (2
-- after cut_param's name), each argument's check (i luaL_checkinteger, n
-- luaL_checknumber, s luaL_checkstring) and softcut.lua's defaults
-- (`dur or -1`, ...). softcut.lua passes exactly these, so a missing
-- argument reaches matron as nil and an extra one never reaches it.
local CUT_PARAM = { "cut_param", 2, "in" }
local MATRON = {
  level = { "level_cut", 1, "in" }, pan = { "pan_cut", 1, "in" },
  level_input_cut = { "level_input_cut", 1, "iin" }, level_cut_cut = { "level_cut_cut", 1, "iin" },
  buffer = { "cut_param_ii", 2, "ii" }, voice_sync = { "cut_param_iif", 2, "iin" },
  poll_start_phase = { "poll_start_cut_phase", 1, "" }, poll_stop_phase = { "poll_stop_cut_phase", 1, "" },
  enable = { "cut_enable", 1, "in" },
  buffer_clear = { "cut_buffer_clear", 1, "" },
  buffer_clear_channel = { "cut_buffer_clear_channel", 1, "i" },
  buffer_clear_region = { "cut_buffer_clear_region", 1, "nnnn", { nil, -1, 0, 0 } },
  buffer_clear_region_channel = { "cut_buffer_clear_region_channel", 1, "innnn", { nil, nil, -1, 0, 0 } },
  buffer_copy_mono = { "cut_buffer_copy_mono", 1, "iinnnnni", { nil, nil, nil, nil, -1, 0, 0, 0 } },
  buffer_copy_stereo = { "cut_buffer_copy_stereo", 1, "nnnnni", { nil, nil, -1, 0, 0, 0 } },
  buffer_read_mono = { "cut_buffer_read_mono", 1, "snnniinn", { nil, 0, 0, -1, 1, 1, 0, 1 } },
  buffer_read_stereo = { "cut_buffer_read_stereo", 1, "snnnnn", { nil, 0, 0, -1, 0, 1 } },
  buffer_write_mono = { "cut_buffer_write_mono", 1, "snni", { nil, 0, -1, 1 } },
  buffer_write_stereo = { "cut_buffer_write_stereo", 1, "snn", { nil, 0, -1 } },
  render_buffer = { "cut_buffer_render", 1, "innn" },
  query_position = { "cut_query_position", 1, "i" },
}

-- luaL_checknumber's, luaL_checkinteger's (Lua 5.3, matron's) and
-- luaL_checkstring's conversions and messages, as norns_stubs.lua's own
local function refuse(position, function_name, problem)
  error(string.format("bad argument #%d to '%s' (%s)", position, function_name, problem), 0)
end
local CHECKS = {
  n = function(value, position, function_name)
    local number = (type(value) == "number" or type(value) == "string") and tonumber(value) or nil
    if number == nil then refuse(position, function_name, "number expected, got " .. type(value)) end
  end,
  s = function(value, position, function_name)
    if type(value) ~= "string" and type(value) ~= "number" then
      refuse(position, function_name, "string expected, got " .. type(value))
    end
  end,
}
CHECKS.i = function(value, position, function_name)
  CHECKS.n(value, position, function_name)
  local number = tonumber(value)
  if number ~= math.floor(number) or number >= 2 ^ 63 or number < -2 ^ 63 then
    refuse(position, function_name, "number has no integer representation")
  end
end

-- raise as matron does when it would refuse what softcut.<name>(...) hands
-- it; every function MATRON leaves out is a cut_param one in softcut.lua
local function check_arguments(name, ...)
  local matron = MATRON[name] or CUT_PARAM
  local function_name, first, kinds, defaults = matron[1], matron[2], matron[3], matron[4] or {}
  for index = 1, #kinds do
    local value = select(index, ...)
    if defaults[index] ~= nil then value = value or defaults[index] end
    CHECKS[kinds:sub(index, index)](value, first + index - 1, function_name)
  end
end

return function()
  local helpers = { calls = {} }
  local softcut = { VOICE_COUNT = 6, BUFFER_SIZE = 16777216 / 48000 }

  for _, name in ipairs(FUNCTIONS) do
    softcut[name] = function(...)
      check_arguments(name, ...)
      local call = { name }
      for index = 1, select("#", ...) do call[index + 1] = (select(index, ...)) end
      table.insert(helpers.calls, call)
    end
  end

  -- the callbacks a script registers (softcut.lua :372, :385, :395), kept
  -- for context.softcut.fire(name, ...)
  -- the phase callback starts as norns' do-nothing, which a script's load
  -- (script.reset -> softcut.reset) leaves there
  helpers.callbacks = { event_phase = function() end }
  for _, name in ipairs({ "event_phase", "event_position", "event_render" }) do
    softcut[name] = function(callback)
      table.insert(helpers.calls, { name, callback })
      helpers.callbacks[name] = callback
    end
  end

  function helpers.fire(name, ...)
    local callback = helpers.callbacks[name]
    if not callback then error("softcut stub: no callback is set with softcut." .. tostring(name), 2) end
    return callback(...)
  end

  -- SC.defaults and SC.params (softcut.lua :417, :479) set a script's voices
  -- and add its params; the stub models neither
  for _, name in ipairs({ "defaults", "params" }) do
    softcut[name] = function() error("softcut." .. name .. " is not modeled by the softcut stub", 2) end
  end

  -- SC.reset (softcut.lua :405) calls _norns.cut_reset and clears the phase callback
  function softcut.reset()
    for index = #helpers.calls, 1, -1 do helpers.calls[index] = nil end
    helpers.callbacks.event_phase = function() end
  end

  setmetatable(softcut, { __index = function(_, name)
    error("softcut." .. tostring(name) .. " is not a function of norns' softcut module", 2)
  end })

  function helpers.value(name, ...)
    local leading = select("#", ...)
    for index = #helpers.calls, 1, -1 do
      local call = helpers.calls[index]
      if call[1] == name then
        local matches = true
        for position = 1, leading do
          if call[position + 1] ~= (select(position, ...)) then matches = false; break end
        end
        if matches then return call[leading + 2] end
      end
    end
    return nil
  end

  helpers.softcut = softcut
  return helpers
end
