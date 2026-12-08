-- test/command_loss/capture.lua
-- #1391's capture, on demand (docs/notes/test-harness/command-loss.md):
-- Lua's engine command stream on the test stubs, each command stamped with
-- the stub clock's time as it reaches the engine (through the engine gate,
-- at its own window), for three bursts: tide's factory load, cuts' load
-- after it, and the device rig's source switches (70 at 150 ms, then all
-- seven voices at once), each counted as the rig counts it: from its start
-- through 8 s after (a load: after loading() turns false). Writes
-- <dir>/<burst>.tsv (the burst), <dir>/<burst>-pre.tsv (everything before
-- it): one call a line, "time name signature args...", and
-- <dir>/<burst>-lua.txt, what Lua holds at the burst's end: a line a voice,
-- "voice <0-based> source <the last setGrainSource sent> running <0/1>".
-- The session is a start-up with no first run (run.sh's index names
-- none, #2040; the shipped index would run tide's): it prints "first run: none" and stops on any
-- other outcome. Run from the repo root, after run.sh copied the sets into <dir>/factory:
--   lua test/command_loss/capture.lua <dir>
-- GATE_WINDOW=<n> sets the gate's commands_per_window (0: a window with
-- room for any burst, Lua's stream before #1391); GATE_CHECKS=0 sends no check
local dir = assert(arg[1], "usage: lua test/command_loss/capture.lua <dir>")
local session = dofile("tools/factory/lib/session.lua")
local s = session.open({tier = "standard", script_dir = dir .. "/"})
local S, context = s.S, s.context
local clock_api = context.clock
-- #2040: run.sh's index names no first run, so tide's load below is a
-- first load from the start-up state and no scene tour runs; a session
-- that ran one (a folder copied otherwise) measures a reload, and stops
local first_run = S.lib.factory.first_run()
io.write("first run: ", first_run, "\n")
assert(first_run == "none", "the session ran tide's first run (" .. first_run .. "): copy the sets with run.sh")
-- the session opened the gate (the harness's settings): set it as asked
local settings = S.lib.engine_gate.settings
local window = tonumber(os.getenv("GATE_WINDOW") or tostring(S.constants.ENGINE_GATE.commands_per_window))
settings.commands_per_window = window > 0 and window or math.huge
settings.checks = os.getenv("GATE_CHECKS") ~= "0"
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

-- what Lua holds: each voice's last setGrainSource and whether it runs
local function dump_voices(path)
  local file = assert(io.open(path, "w"))
  for voice = 1, S.constants.NUM_VOICES do
    local source = "none"
    for index = #context.engine_calls, 1, -1 do
      local call = context.engine_calls[index]
      if call.name == "setGrainSource" and call.args[1] == voice - 1 then source = call.args[2]; break end
    end
    file:write(string.format("voice %d source %s running %d\n", voice - 1, tostring(source), S.voices[voice].active and 1 or 0))
  end
  file:close()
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

-- the rig reads 8 s after the load (tide's morph LFO sends through them)
local function settle() for _ = 1, 80 do clock_api.run_for(0.1); answer_loads() end end
local mark = load_set("tide")
settle()
io.write("tide: ", dump(dir .. "/tide.tsv", mark), " commands\n")
dump(dir .. "/tide-pre.tsv", 0, mark)
dump_voices(dir .. "/tide-lua.txt")
mark = load_set("cuts")
settle()
io.write("cuts: ", dump(dir .. "/cuts.tsv", mark), " commands\n")
dump(dir .. "/cuts-pre.tsv", 0, mark)
dump_voices(dir .. "/cuts-lua.txt")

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
dump_voices(dir .. "/switches-lua.txt")
s:close()
