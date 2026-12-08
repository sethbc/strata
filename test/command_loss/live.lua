-- test/command_loss/live.lua
-- #1391's repair end to end, on demand (docs/notes/test-harness/command-loss.md):
-- the script on the test stubs, run in real time against engine.scd's
-- engine (sclang's socket as small as norns'), each command sent as it
-- reaches the engine, one datagram a command, as matron sends it; the
-- engine's commandCheck answers come back on STRATA_LOSS_REPLY_PORT and go
-- to the gate's poll, so a lost command is found and repaired by the real
-- engine's counts. GATE_WINDOW=0 (the default here) sends each burst at
-- once, as before #1391, so the socket loses and the checks repair. After
-- the burst it waits until SETTLE.answers answered checks in a row found
-- nothing (no bucket differing, no load missing), at most SETTLE.seconds,
-- sending one counted command (the drift's value again) whenever no check
-- is due, so idle traffic still gets checks. Prints "== live <burst> (gate
-- <window or off>): sent, received, lost, drops, repairs, checks sent,
-- answered, settled after <n> clean answers" ("not settled: <k> clean
-- answers in a row of <n> in <s> s" when the bound came first) and the
-- engine's voices against Lua's (every voice Lua holds needs a line in
-- the read, #2047: a missing read or voice is reported). The session starts with no first run
-- (run.sh's index names none, #2040), so no scene tour runs: it prints
-- "first run: none" and stops on any other outcome. Needs Lua 5.3 and
-- luasocket. Run from the
-- repo root, after run.sh copied the sets and started the engine:
--   lua test/command_loss/live.lua <dir> <cuts|switches>
local dir, burst = assert(arg[1], "usage: live.lua <dir> <cuts|switches>"), arg[2] or "cuts"
local socket = require("socket")
-- OSC's binary numbers need Lua 5.3's string.pack (LuaJIT has none)
local pack = string.pack or error("live.lua needs Lua 5.3 (string.pack)")
local unpack_binary = string.unpack or error("live.lua needs Lua 5.3 (string.unpack)")
local reply_port = tonumber(os.getenv("STRATA_LOSS_REPLY_PORT") or "57813")
local engine_port = tonumber(assert(io.open(dir .. "/ready.txt")):read("*l"))
local out = assert(socket.udp())
local answers = assert(socket.udp())
assert(answers:setsockname("127.0.0.1", reply_port))
answers:settimeout(0)

local session = dofile("tools/factory/lib/session.lua")
local s = session.open({tier = os.getenv("STRATA_LOSS_TIER") or "standard", script_dir = dir .. "/"})
local S, context = s.S, s.context
local clock_api = context.clock
-- #2040: no first run (run.sh's index names none), so no scene tour runs
-- through the switches and tide's load is a first load
local first_run = S.lib.factory.first_run()
io.write("first run: ", first_run, "\n")
assert(first_run == "none", "the session ran tide's first run (" .. first_run .. "): copy the sets with run.sh")
local window = tonumber(os.getenv("GATE_WINDOW") or "0")
S.lib.engine_gate.settings.commands_per_window = window > 0 and window or math.huge
S.lib.engine_gate.settings.checks = true

-- OSC, as send.py writes it
local function pad(text) return text .. string.rep("\0", 4 - #text % 4) end
local function osc(path, signature, args)
  local tags, data = {","}, {}
  for index = 1, #signature do
    local code, value = signature:sub(index, index), args[index]
    if code == "i" then
      tags[#tags + 1] = "i"; data[#data + 1] = pack(">i4", math.floor(tonumber(value)))
    elseif code == "f" then
      tags[#tags + 1] = "f"; data[#data + 1] = pack(">f", tonumber(value))
    else
      local text = tostring(value)
      if path == "/command/loadBuffer" then text = dir .. "/audio/" .. text:match("[^/]+$") end
      tags[#tags + 1] = "s"; data[#data + 1] = pad(text)
    end
  end
  return pad(path) .. pad(table.concat(tags)) .. table.concat(data)
end
-- the settling after the burst: answered checks in a row that found
-- nothing, within a bound
local SETTLE = {answers = 3, seconds = 20, step = 0.1}
local sent, checks_sent = 0, 0
local answered, clean_in_row = 0, 0
local function send(path, signature, args)
  assert(out:sendto(osc(path, signature or "", args or {}), "127.0.0.1", engine_port))
end
local function send_call(call)
  send("/command/" .. call.name, context.signatures[call.name], call.args)
  sent = sent + 1
  if call.name == "checkCommands" then checks_sent = checks_sent + 1 end
end

-- the state before: what the session sent at its start, paced (20 each 20 ms)
for index, call in ipairs(context.engine_calls) do
  send_call(call)
  if index % 20 == 0 then socket.sleep(0.02) end
end
-- from here each command goes as it reaches the engine
setmetatable(context.engine_calls, {__newindex = function(calls, index, call)
  rawset(calls, index, call)
  if type(call) == "table" then send_call(call) end
end})
-- the real engine answers the checks
context.engine_answers_checks = false

-- An answer (the engine's encoding, docs/notes/lua/engine-gate.md): the
-- check's number above the slots' bits, above the buckets' differ bits; a
-- negative one asks for another check. It found nothing when it answers
-- the outstanding check, is not negative and has no bit set
local BUCKET_BITS = 2 ^ (S.constants.NUM_VOICES + 2)
local NUMBER_SHIFT = BUCKET_BITS * 2 ^ S.constants.NUM_BUFFERS
local function note_answer(value)
  local whole = math.floor(math.abs(value) + 0.5)
  if math.floor(whole / NUMBER_SHIFT) ~= S.lib.engine_gate.state().outstanding then return end
  answered = answered + 1
  clean_in_row = (value >= 0 and whole % NUMBER_SHIFT == 0) and clean_in_row + 1 or 0
end
local function receive()
  while true do
    local data = answers:receive()
    if not data then return end
    local path_end = data:find("\0", 1, true)
    local tags_at = math.floor((path_end + 3) / 4) * 4 + 1
    if data:sub(1, path_end - 1) == "/poll/value" and data:sub(tags_at, tags_at + 2) == ",if" then
      local _, value = unpack_binary(">i4>f", data, tags_at + 4)
      note_answer(value)
      context.polls.fire("commandCheck", value)
    end
  end
end
local function answer_loads()
  for _, load in ipairs(s:unanswered_loads()) do s:answer_load(load.slot, load.path, load.start) end
end
-- the stub clock run in real time, 5 ms a step
local real_start, stub_start = socket.gettime(), context.util.time()
local function run(seconds)
  local stop = context.util.time() + seconds
  while context.util.time() < stop do
    clock_api.run_for(0.005)
    answer_loads()
    receive()
    local ahead = (context.util.time() - stub_start) - (socket.gettime() - real_start)
    if ahead > 0 then socket.sleep(ahead) end
  end
end
-- the engine's voices against Lua's (send.py's comparison): lua_voices[v]
-- = { source = the last setGrainSource sent or nil, running = bool } for
-- every voice Lua holds. Every one needs a line in the read (#2047): a
-- read that never came back, or lists no voice, is "voices: not read
-- (...)", a voice it leaves out "voice <n> missing from the read", never
-- "as Lua holds them"
local NO_READ = "(no read)"
local function voices_line(text, lua_voices)
  local wrong, seen, any = {}, {}, false
  for line in text:gmatch("[^\n]+") do
    local voice, source, running, voice_synth, grain_synth =
      line:match("^voice (%d+) source (%S+) running (%S+) voiceSynth (%S+) grainSynth (%S+)")
    local v = voice and tonumber(voice) + 1
    local want = v and lua_voices[v]
    if v then any = true end
    if v and not want then
      wrong[#wrong + 1] = string.format("voice %d is not one Lua holds", v)
    elseif want then
      seen[v] = true
      if want.source and tonumber(source) ~= want.source then
        wrong[#wrong + 1] = string.format("voice %d source %s, Lua's %d", v, source, want.source)
      end
      if (running == "true") ~= want.running then
        wrong[#wrong + 1] = string.format("voice %d running %s, Lua's %s", v, running, tostring(want.running))
      end
      if want.running and (grain_synth ~= "true" or (voice_synth == "true") ~= (source == "0")) then
        wrong[#wrong + 1] = string.format("voice %d synths: voice %s grain %s on source %s", v, voice_synth, grain_synth, source)
      end
    end
  end
  if not any then
    return "voices: not read (" .. (text == NO_READ and "no read came back" or "the read lists no voice") .. ")"
  end
  for v = 1, #lua_voices do
    if not seen[v] then wrong[#wrong + 1] = string.format("voice %d missing from the read", v) end
  end
  return #wrong == 0 and "voices: as Lua holds them" or ("voices: " .. table.concat(wrong, "; "))
end
local function drops()
  for line in io.lines("/proc/net/udp") do
    local fields = {}
    for field in line:gmatch("%S+") do fields[#fields + 1] = field end
    if fields[2] and fields[2]:match(":" .. string.format("%04X", engine_port) .. "$") then return tonumber(fields[#fields]) end
  end
end

run(4)
local function load_set(key)
  S.lib.factory.load(key)
  local stop = context.util.time() + 60
  while S.lib.factory.loading() and context.util.time() < stop do run(0.05) end
end
if burst == "cuts" then
  load_set("tide")
  run(3)
else
  for voice = 1, S.constants.NUM_VOICES do
    if not S.voices[voice].active then toggle_voice(voice) end
    params:set("v" .. voice .. "_source", 1)
  end
  run(1)
  for voice = 1, S.constants.NUM_VOICES do
    params:set("v" .. voice .. "_grain_size", params:lookup_param("v" .. voice .. "_grain_size").controlspec.maxval)
  end
  run(1)
end
run(4)  -- every check of the state before answered
local drops_before, repairs_before = drops(), S.lib.engine_gate.repairs()
send("/loss/zero")
local sent_before, checks_before, answered_before = sent, checks_sent, answered
if burst == "cuts" then
  load_set("cuts")
  run(8)
else
  clock.run(function()
    local sources = {1, 2, 10, 12}
    for k = 0, 69 do
      params:set("v" .. (k % S.constants.NUM_VOICES + 1) .. "_source", sources[math.floor(k / S.constants.NUM_VOICES) % 4 + 1])
      clock.sleep(0.15)
    end
    for voice = 1, S.constants.NUM_VOICES do params:set("v" .. voice .. "_source", 1) end
  end)
  run(14)
end
-- the checks find what the engine missed and the gate repairs it: until
-- SETTLE.answers answered checks in a row found nothing, at most
-- SETTLE.seconds. A check goes only after a counted command, so while no
-- check is due or outstanding one counted command that changes nothing
-- (the drift's value again) keeps one due
clean_in_row = 0
local settle_start = context.util.time()
while context.util.time() < settle_start + SETTLE.seconds and clean_in_row < SETTLE.answers do
  local gate = S.lib.engine_gate.state()
  if gate.due == nil and gate.outstanding == nil and gate.waiting == 0 then
    engine.setMasterDrift(S.lib.engine_sync.expected_value("drift_amount") or params:get("drift_amount"))
  end
  run(SETTLE.step)
end
local settled = clean_in_row >= SETTLE.answers
local settle_seconds = context.util.time() - settle_start
run(2)
local reads = 0
for name in io.popen('ls "' .. dir .. '"'):lines() do if name:match("^read%-") then reads = reads + 1 end end
send("/loss/read")
local path = dir .. "/read-" .. (reads + 1) .. ".txt"
for _ = 1, 100 do
  local file = io.open(path)
  if file then file:close(); break end
  socket.sleep(0.1)
end
socket.sleep(0.2)
local file = io.open(path)
local text = file and file:read("*a") or NO_READ
if file then file:close() end
local received = tonumber(text:match("count lua (%d+)")) or 0
io.write(string.format("== live %s (gate %s): sent %d, received %d, lost %d, drops %s, repairs %d, checks %d sent, %d answered, %s\n",
  burst, window > 0 and tostring(window) or "off", sent - sent_before, received, sent - sent_before - received,
  tostring((drops() or 0) - (drops_before or 0)), S.lib.engine_gate.repairs() - repairs_before,
  checks_sent - checks_before, answered - answered_before,
  settled and string.format("settled after %d clean answers", SETTLE.answers)
    or string.format("not settled: %d clean answers in a row of %d in %.0f s", clean_in_row, SETTLE.answers, settle_seconds)))
io.write(text)
-- what Lua holds: each voice's last setGrainSource and whether it runs
local lua_voices = {}
for v = 1, S.constants.NUM_VOICES do
  local want_source
  for index = #context.engine_calls, 1, -1 do
    local call = context.engine_calls[index]
    if call.name == "setGrainSource" and call.args[1] == v - 1 then want_source = math.floor(call.args[2]); break end
  end
  lua_voices[v] = { source = want_source, running = S.voices[v].active }
end
io.write(voices_line(text, lua_voices), "\n")
s:close()
