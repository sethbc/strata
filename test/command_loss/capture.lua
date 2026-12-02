-- test/command_loss/capture.lua
-- #1391's capture, on demand (docs/notes/test-harness/command-loss.md):
-- Lua's engine command stream on the test stubs, each command stamped with
-- the stub clock's time as it reaches the engine (through the engine gate,
-- at its own window), for three bursts: tide's factory load, cuts' load
-- after it, and the device rig's source switches (70 at 150 ms, then all
-- seven voices at once). Writes <dir>/<burst>.tsv (the burst) and
-- <dir>/<burst>-pre.tsv (everything before it): one call a line, "time
-- name signature args...". Run from the repo root, after run.sh built the
-- sets into <dir>/factory:
--   lua test/command_loss/capture.lua <dir>
-- GATE_WINDOW=<n> sets the gate's commands_per_window (0: a window with
-- room for any burst, Lua's stream before #1391); GATE_CHECKS=0 sends no check
local dir = assert(arg[1], "usage: lua test/command_loss/capture.lua <dir>")
local session = dofile("tools/factory/lib/session.lua")
local s = session.open({tier = "standard", script_dir = dir .. "/"})
local S, context = s.S, s.context
local clock_api = context.clock
local gate = S.constants.ENGINE_GATE
local window = tonumber(os.getenv("GATE_WINDOW") or "100")
gate.commands_per_window = window > 0 and window or math.huge
gate.checks = os.getenv("GATE_CHECKS") ~= "0"
setmetatable(context.engine_calls, {__newindex = function(calls, index, call)
  if type(call) == "table" and call.t == nil then call.t = context.util.time() end
  rawset(calls, index, call)
end})

local function dump(path, first, last)
  local file = assert(io.open(path, "w"))
  for index = first + 1, last or #context.engine_calls do
    local call = context.engine_calls[index]
    local parts = {string.format("%.4f", call.t or -1), call.name, context.signatures[call.name]}
    for _, value in ipairs(call.args) do parts[#parts + 1] = tostring(value) end
    file:write(table.concat(parts, "\t"), "\n")
  end
  file:close()
  return (last or #context.engine_calls) - first
end

local function answer_loads()
  for _, load in ipairs(s:unanswered_loads()) do s:answer_load(load.slot, load.path, load.start) end
end

local function load_set(key)
  local mark = #context.engine_calls
  S.lib.factory.load(key)
  for _ = 1, 200000 do
    answer_loads()
    if not S.lib.factory.loading() then break end
    clock_api.advance()
  end
  return mark
end

local mark = load_set("tide")
s:run_for(2)
io.write("tide: ", dump(dir .. "/tide.tsv", mark), " commands\n")
dump(dir .. "/tide-pre.tsv", 0, mark)
mark = load_set("cuts")
for _ = 1, 80 do clock_api.run_for(0.1); answer_loads() end  -- the rig reads 8 s after the load
io.write("cuts: ", dump(dir .. "/cuts.tsv", mark), " commands\n")
dump(dir .. "/cuts-pre.tsv", 0, mark)

-- the switches: every voice running, grain size at its maximum, then the rig's loop
for voice = 1, S.constants.NUM_VOICES do
  if not S.voices[voice].active then toggle_voice(voice) end
  params:set("v" .. voice .. "_source", 1)
end
s:run_for(1)
for voice = 1, S.constants.NUM_VOICES do
  params:set("v" .. voice .. "_grain_size", params:lookup_param("v" .. voice .. "_grain_size").controlspec.maxval)
end
s:run_for(1)
mark = #context.engine_calls
local started = context.util.time()
clock.run(function()
  local sources = {1, 2, 10, 12}
  for k = 0, 69 do
    params:set("v" .. (k % S.constants.NUM_VOICES + 1) .. "_source", sources[math.floor(k / S.constants.NUM_VOICES) % 4 + 1])
    clock.sleep(0.15)
  end
  for voice = 1, S.constants.NUM_VOICES do params:set("v" .. voice .. "_source", 1) end
end)
while context.util.time() < started + 14 do clock_api.advance() end
io.write("switches: ", dump(dir .. "/switches.tsv", mark), " commands\n")
dump(dir .. "/switches-pre.tsv", 0, mark)
s:close()
