-- stub_osc.lua
-- Stand-in for norns' lua/core/osc.lua (lines 55-123): the global `osc`
-- ({event = nil, send, send_crone, cleanup}) and _norns.osc.event, which
-- calls the script's osc.event(path, args, from) when set and then the
-- built-in handling, as norns does. Helpers: context.osc.sent (each
-- {to, path, args}), context.osc.sent_crone, and
-- context.osc.receive(path, args, from) (from defaults to
-- {"10.0.0.2", 57121}). The built-in /param handling: /param/<id> with
-- args[1] calls params:set(id, args[1]); an unknown id prints and is not
-- fatal, as norns reports an error raised inside the event call. The
-- /param/<pset_id>/<id> form and /remote are not modeled. osc.send and
-- osc.send_crone refuse what matron's osc_send and osc_send_crone refuse,
-- with their messages, and send nothing then (#2004).

-- matron's checks (weaver.cc, _osc_send and _osc_send_crone): luaL_checktype's
-- message, luaL_argerror's for an address that is not {host, port} (each a
-- string or a number), and luaL_error's for an argument of another type
local ADDRESS = "address should be a table in the form {host, port}"
local ARGUMENT_TYPES = { number = true, boolean = true, string = true }

local function refuse(position, function_name, problem)
  error(string.format("bad argument #%d to '%s' (%s)", position, function_name, problem), 0)
end

local function check_type(value, kind, position, function_name)
  if type(value) ~= kind then refuse(position, function_name, kind .. " expected, got " .. type(value)) end
end

-- lua_rawlen; LuaJIT's # is already raw
local raw_length = rawget(_G, "rawlen") or function(value) return #value end

local function is_text(value) return type(value) == "string" or type(value) == "number" end

local function check_arguments(args, position, function_name)
  check_type(args, "table", position, function_name)
  for index = 1, raw_length(args) do
    local kind = type(args[index])
    if kind ~= "nil" and not ARGUMENT_TYPES[kind] then error("invalid osc argument type " .. kind, 0) end
  end
end

return function()
  local helpers = { sent = {}, sent_crone = {} }
  local osc = { event = nil }

  function osc.send(to, path, args)
    check_type(to, "table", 1, "osc_send")
    if raw_length(to) ~= 2 or not is_text(to[1]) or not is_text(to[2]) then refuse(1, "osc_send", ADDRESS) end
    check_type(path, "string", 2, "osc_send")
    if args ~= nil then check_arguments(args, 3, "osc_send") end
    table.insert(helpers.sent, { to = to, path = path, args = args })
  end
  -- matron reads send_crone's arguments only past a third one, which osc.lua
  -- never passes, so only the path is checked
  function osc.send_crone(path, args)
    check_type(path, "string", 1, "osc_send_crone")
    table.insert(helpers.sent_crone, { path = path, args = args })
  end
  function osc.cleanup() osc.event = nil end

  local function starts_with(text, prefix) return text:sub(1, #prefix) == prefix end

  local function param_handler(path, args)
    local parts = {}
    for part in path:gmatch("[^/]+") do table.insert(parts, part) end
    if #parts == 2 then
      local value = args[1]
      if value == nil then error("osc parameter value is not set") end
      _G.params:set(parts[2], value)
    end
  end

  function helpers.receive(path, args, from)
    from = from or { "10.0.0.2", 57121 }
    if osc.event ~= nil then osc.event(path, args, from) end
    if starts_with(path, "/param") then
      local ok, err = pcall(param_handler, path, args)
      if not ok then print("osc event error: " .. tostring(err)) end
    end
  end

  helpers.osc = osc
  return helpers
end
