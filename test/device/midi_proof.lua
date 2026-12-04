-- Technique 4's driver inside matron. Only the built-in "virtual" device
-- is assigned, to one disposable vport at a time. The host owns the ALSA
-- subscriptions, device lock, durable snapshot and the independent SC probe.
local S = assert(rig.state(), "Strata is not loaded")
-- The host prepends the transaction token and the digest of this exact
-- source. Recovery uses the surviving driver, never a newly loaded copy.
assert(type(proof_load) == "table" and type(proof_load.token) == "string" and #proof_load.token == 32
  and proof_load.token:match("^%x+$") and type(proof_load.sha256) == "string" and #proof_load.sha256 == 64
  and proof_load.sha256:match("^%x+$"), "missing MIDI driver load identity")
if rig_midi and rig_midi.script == S and rig_midi.in_trial then
  assert(not rig_midi.in_trial(), "active MIDI trial requires the original driver")
end
local token, digest = proof_load.token, proof_load.sha256
local M = {script = S}
local midi_core = package.loaded["core/midi"] or midi
local ports = S.lib.io_ports
local listener = "rig proof4"
local trial
local function current()
  assert(rig_midi == M and rig.state() == S, "script or MIDI driver instance changed")
end

function M.identity()
  current()
  return {token=token, sha256=digest}
end

function M.in_trial() return trial ~= nil end

local function proc_line(path)
  local f = assert(io.open(path, "r"))
  local line = assert(f:read("*l"))
  f:close()
  return line
end
local stat = proc_line("/proc/self/stat")
local fields = {}
for word in assert(stat:match("^%d+ %b() (.+)$")):gmatch("%S+") do fields[#fields+1] = word end
local instance = table.concat({proc_line("/proc/sys/kernel/random/boot_id"),
  assert(stat:match("^%d+")), assert(fields[20]), tostring(S)}, "/")

-- norns' cjson can be absent, and the journal is compared after a round
-- trip through JSON. All driver arrays are dense, empty lists included.
local function encode(value)
  local kind = type(value)
  if kind == "string" then
    return '"' .. value:gsub('[%z\1-\31\\"]', function(c)
      return ("\\u%04x"):format(c:byte())
    end) .. '"'
  elseif kind == "number" then
    assert(math.abs(value) < math.huge, "invalid number in MIDI proof")
    return ("%.17g"):format(value)
  elseif kind == "boolean" then
    return tostring(value)
  end
  assert(kind == "table", "invalid MIDI proof field")
  local parts = {}
  if next(value) == nil or value[1] ~= nil then
    for i, member in ipairs(value) do parts[i] = encode(member) end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  for k,v in pairs(value) do parts[#parts+1] = encode(k) .. ":" .. encode(v) end
  table.sort(parts)
  return "{" .. table.concat(parts, ",") .. "}"
end

function M.emit(value, marker) print(marker .. encode(value)) end

local function virtual()
  local found
  for _, dev in pairs(midi_core.devices) do
    if dev.name == "virtual" then
      if found then return nil end
      found = dev
    end
  end
  return found
end

local function seven(value)
  local out = {}
  for i = 1, 7 do out[i] = value end
  return out
end

local param_ids = {"midi_device", "midi_channel_mode", "midi_note_off", "v1_freq",
  "v1_out_port", "v1_out_channel", "v1_out_mode", "clock_source", "clock_midi_in", "clock_crow_out"}
local function set(id, value)
  if params:get(id) ~= value then params:set(id, value) end
end

-- Changing the selected input clears controller state even if every key
-- is up. The driver's source check deliberately fails closed if the input
-- module no longer exposes these records as the expected closure state.
local function field(fn, wanted)
  for index = 1, 128 do
    local name, value = debug.getupvalue(fn, index)
    if name == wanted then return value end
    if name == nil then break end
  end
  error("MIDI driver source mismatch: missing " .. wanted)
end

local port_state = field(ports.listen, "state")

-- Compare both layers of norns dispatch. A named listener can be replaced
-- without altering its name, position or the vport's dispatcher.
local function owns_listeners(port, input, observer)
  local set = port_state.listeners[port]
  local event = midi_core.vports[port].event
  if not input then return set == nil and event == nil end
  return set and event == port_state.dispatchers[port] and event ~= nil and set.names[1] == "midi_in"
    and set.fns.midi_in == midi_event and #set.names == (observer and 2 or 1)
    and (not observer or (set.names[2] == listener and set.fns[listener] == observer))
end

local function controller_at_rest()
  local mpe = S.lib.mpe
  local kept = field(mpe.reset_ranges, "state")
  local pressure = field(field(midi_event, "plain_pressure_message"), "plain_pressure")
  if next(pressure.channel) or next(pressure.key) then return false end
  for _, range in pairs(kept.master_range) do
    if range ~= mpe.MPE.master_bend then return false end
  end
  for _, channel in ipairs(kept.channel) do
    if channel.bend ~= mpe.MPE.bend_center or channel.slide ~= 0 then return false end
    for key in pairs(channel) do
      if key ~= "bend" and key ~= "slide" then return false end
    end
  end
  return true
end

-- A re-registration by norns replaces engine.commands; wraps() alone
-- describes the entries from installation, even if they have gone stale.
local function live_gate(gate)
  local installed = field(gate.wraps, "gate")
  local commands = engine.commands
  if not installed.installed or not installed.paced or type(commands) ~= "table"
      or not commands.setVoiceParam or not commands.retrigger or not commands.checkCommands then return false end
  for name in pairs(installed.wrapped) do
    if not commands[name] then return false end
  end
  for name, entry in pairs(commands) do
    local wrapped = installed.wrapped[name]
    if not wrapped or wrapped.entry ~= entry or not gate.wraps(name) or engine[name] ~= wrapped.wrapper then
      return false
    end
  end
  return true
end

local function budget_value(value)
  if type(value) == "number" and math.abs(value) < math.huge then return value end
  return tostring(value) -- keep an unpaced or invalid configuration printable as JSON
end

function M.snapshot()
  current()
  local snap = {instance=instance, driver=M.identity(), slots={}, ports={}, params={}, voices={}, bend={}, problems={}}
  local function problem(msg) snap.problems[#snap.problems+1] = msg end
  for _, id in ipairs(param_ids) do snap.params[id] = params:get(id) end
  local dev = virtual()
  snap.virtual_id = dev and dev.id or -1
  if not dev or dev.port or dev.event then problem("virtual endpoint missing, assigned or handled") end
  for _, device in pairs(midi_core.devices) do
    if device.event then problem("raw MIDI handler on device " .. device.name) end
  end
  local disallowed = {}
  local settings = S.lib.io_rig
  for _, key in ipairs({"e16_port","faders_port","remote_grid_port","remote_arc_port"}) do
    local p = settings.get(key)
    disallowed[p] = true
    if p > 0 and ports.device(p) then problem("external controller connected on port " .. p) end
  end
  if not controller_at_rest() then problem("controller pressure, MPE expression or negotiated RPN in use") end
  if settings.get("ii_bus") ~= "off" then problem("ii bus is configured") end
  for n = 1, 4 do
    if params:get("crow_out"..n.."_source") ~= 1 then problem("crow output configured") end
    if params:get("rseq"..n.."_clock") > #S.constants.DIVISIONS.names then problem("voice-clocked random sequence") end
  end
  if S.arc_connected or next(S.grids) then problem("external grid or arc connected") end
  if settings.get("osc_feedback") ~= "off" then problem("OSC feedback is active") end
  if next(norns.pmap.data) then
    -- Updating devices and MIDI notes can both set parameters and echo
    -- mappings. This proof is restricted to an unmapped test session.
    problem("session has PARAMS MIDI mappings")
  end
  for p = 1, 16 do
    local v = midi_core.vports[p]
    local port = {name=v.name, device=v.device and v.device.name or "", id=v.device and v.device.id or -1,
      clock=params:get("clock_midi_out_" .. p), owner=ports.owner(p) or "", handled=ports.device_handled(p),
      listener=v.event and tostring(v.event) or "", listeners={}}
    local set = port_state.listeners[p]
    if set then
      for i, name in ipairs(set.names) do
        port.listeners[i] = {name=name, callback=tostring(set.fns[name])}
      end
    end
    snap.ports[p] = port
    if port.clock ~= 0 then problem("MIDI clock output enabled on port " .. p) end
    if #snap.slots < 2 and not v.device and v.name == "none" and not v.event and port.owner == ""
        and owns_listeners(p, false) and not disallowed[p] and port.clock == 0 and p ~= snap.params.midi_device then
      snap.slots[#snap.slots+1] = p
    end
  end
  if #snap.slots ~= 2 then problem("two unassigned, unclaimed vports required") end
  local selected = snap.params.midi_device
  if midi_core.vports[selected].device or ports.owner(selected) or S.midi_device ~= midi_core.vports[selected]
      or field(attach_midi, "listening_port") ~= selected or not owns_listeners(selected, true) then
    problem("selected MIDI input must be disconnected with only the Strata input listener")
  end
  if snap.params.clock_crow_out ~= 1 then problem("crow clock output enabled") end
  if snap.params.clock_source ~= 1 then problem("internal clock required") end
  if S.pattern_playing or S.scene_transition_active or S.morph_clock then problem("sequencer or transition active") end
  if S.lib.midi_in.note_tap_owner() then problem("MIDI note learn active") end
  for _, rec in ipairs(S.gestures) do
    if rec.state == "recording" or rec.state == "playing" then problem("gesture active") end
  end
  if S.lib.record.any_recording() or S.lib.record.any_armed() then problem("recording active") end
  if S.lib.voice_mix.silenced(1) or params:get("v1_source") ~= S.constants.SOURCE_SYNTH then
    problem("voice 1 must be an audible synth source")
  end
  for v = 1, 7 do
    snap.voices[v] = S.voices[v].active == true
    snap.bend[v] = S.midi_state.bend[v]
    if snap.voices[v] or snap.bend[v] ~= 1 or next(S.midi_state.held[v]) or next(S.lib.notes.slots(v))
        or next(S.lib.io_targets.sounding(v)) then problem("voice " .. v .. " is in use") end
    if params:get("v"..v.."_out_port") ~= 0 then problem("voice "..v.." has MIDI out configured") end
    for _, target in ipairs(S.registry.note_targets) do
      if target.routed(v) then problem("voice " .. v .. " routes to " .. target.name) end
    end
  end
  for k = 1, 8 do
    if params:get("cc_out"..k.."_source") ~= 1 then problem("MIDI CC output configured") end
  end
  local gate = S.lib.engine_gate
  local budget = gate.settings
  snap.gate = {burst=budget_value(budget.commands_per_window), refill=budget_value(budget.refill_per_window),
    checks=budget.checks, wrapped=live_gate(gate)}
  if snap.gate.burst ~= 100 or snap.gate.refill ~= 40 or snap.gate.checks ~= true then
    problem("engine gate requires burst 100, refill 40 and checks enabled")
  end
  if not snap.gate.wrapped then problem("engine command table is not fully wrapped") end
  return snap
end

function M.check(snapshot)
  if type(snapshot) ~= "table" or snapshot.instance ~= instance then return "script instance mismatch" end
  current()
  if type(snapshot.driver) ~= "table" or snapshot.driver.token ~= token or snapshot.driver.sha256 ~= digest then
    return "MIDI driver load identity mismatch"
  end
  if snapshot.problems[1] then return snapshot.problems[1] end
  if S.lib.engine_gate.waiting() ~= 0 then return "engine commands are queued" end
  return true
end

local function peak(t)
  t.queue_peak = math.max(t.queue_peak, S.lib.engine_gate.waiting())
end

local function schedule(t)
  t.cues = t.cues + 1
  if t.cues ~= 1 then return end
  -- core/osc.lua passes arguments in position two; Matron reads position three.
  local prefix = "/rig/midi4/" .. t.nonce
  osc.send_crone(prefix .. "/start")
  local beat, seconds = clock.get_beats(), clock.get_beat_sec()
  t.clock = S.lib.clocks.run(function(handle)
    for step = 1, 76 do
      local deadline = beat + (0.3 + (step-1)*0.0625)/seconds
      if not handle.sleep(math.max(0, (deadline - clock.get_beats())*seconds)) then return end
      osc.send_crone(prefix .. "/step/" .. step)
      for k = 1, 40 do engine.retrigger((k-1)%7, (step*40+k)/8192) end
      t.steps = step
      peak(t)
    end
  end)
end

local function observe(t, bytes)
  local msg = midi_core.to_msg(bytes)
  local ch = msg.ch
  if msg.type == "pitchbend" and ch and ch <= 7 then
    if t.case:sub(1,1) == "w" and msg.val ~= (t.received[ch]*37 + ch*997) % 16384 then
      t.sequence_errors = t.sequence_errors + 1
    end
    t.received[ch] = t.received[ch] + 1
    t.last_wheel[ch] = msg.val
  end
  if t.case:sub(1,1) == "w" then
    if msg.type == "note_on" and ch == 8 and msg.note == 60 and msg.vel == 96 then schedule(t) end
  elseif t.case:sub(1,2) == "in" then
    if #t.input < 16 and #bytes <= 3 then
      local raw = {}; for i,b in ipairs(bytes) do raw[i]=b end
      t.input[#t.input+1] = {bytes=raw, held=S.midi_state.held[1][128+t.note] == true,
        active=S.voices[1].active == true, bend=S.midi_state.bend[1]}
    else t.overflow = true end
  end
  peak(t)
end

-- Route params normally settle at the next 48 Hz tick. Use this owner's
-- existing whole-route read hook to settle this one route before returning
-- to the host, including during interrupted-put-back recovery.
local function settle_output()
  for _, hook in ipairs(S.registry.pset_hooks) do
    if hook.name == "io_midi_out" then hook.read(); return end
  end
  error("Strata MIDI route hook missing")
end

local cases = {in_on=true, in_off=true, out_on=true, out_off=true, w0=true, w1=true, w7=true}
function M.setup(original, case, nonce, note, velocity)
  assert(not trial and cases[case], "invalid trial or a trial is still active")
  assert(type(nonce) == "string" and #nonce > 0 and #nonce <= 128)
  assert(note % 1 == 0 and note >= 0 and note <= 127 and velocity % 1 == 0 and velocity >= 1 and velocity <= 127)
  local now = M.snapshot()
  assert(encode(original) == encode(now), "preflight snapshot changed")
  local ready = M.check(now)
  assert(ready == true, ready)
  local output = case:sub(1,3) == "out"
  local port = original.slots[output and 2 or 1]
  local t = {original=encode(original), case=case, nonce=nonce, port=port, note=note, velocity=velocity,
    received=seven(0), last_wheel=seven(-1), sequence_errors=0, input={}, steps=0, queue_peak=0, cues=0, fired=false, overflow=false}
  t.endpoint = virtual()
  t.original_input = original.params.midi_device
  t.input_callback = midi_event
  trial = t  -- the journal and this ownership record precede every change
  midi_core.vports[port].name = "virtual"
  midi_core.update_devices()
  assert(midi_core.vports[port].device == virtual() and virtual().port == port, "virtual bind failed")
  if output then
    set("v1_out_mode",1); set("v1_out_channel",2); set("v1_out_port",port)
    settle_output()
  else
    set("midi_device",port); set("midi_channel_mode",1); set("midi_note_off",2)
    -- The observer is registered after midi_in to read the key state left
    -- by this exact message. Matron delivers a device handler before both;
    -- a device with one was rejected in the preflight.
    t.observer = function(bytes) observe(t, bytes) end
    ports.listen(port, listener, t.observer)
    if case:sub(1,1) == "w" then
      for v=1,7 do toggle_voice(v) end
    end
  end
  return true
end

local function targets_output()
  for _, output in ipairs(S.registry.step_outputs) do
    if output.name == "targets" then return output end
  end
  error("Strata targets step output missing")
end

function M.fire_output(note,velocity)
  local t = assert(trial)
  assert(rig.state() == S and t.case:sub(1,3) == "out" and not t.fired and t.note == note and t.velocity == velocity)
  assert(virtual() == t.endpoint and t.endpoint.port == t.port and not t.endpoint.event and not ports.owner(t.port))
  for _, target in ipairs(S.registry.note_targets) do
    if target.name ~= "midi" then assert(not target.routed(1), "unexpected external route: " .. target.name) end
  end
  assert(params:get("v1_out_port") == t.port and params:get("v1_out_channel") == 2 and
    params:get("v1_out_mode") == 1, "MIDI output route changed")
  local output = targets_output()
  assert(output.available(1), "MIDI target has not settled")
  t.fired = true
  output.play({voice=1,pitches={note},velocity=velocity/127,beat=clock.get_beats(),gate_beats=0.25})
  return true
end

function M.evidence()
  local t = assert(trial)
  local bend = {}; for v = 1,7 do bend[v] = S.midi_state.bend[v] end
  return {case=t.case, nonce=t.nonce, port=t.port, device=midi_core.vports[t.port].name,
    note=t.note, velocity=t.velocity, cues=t.cues, steps=t.steps, queue_peak=t.queue_peak,
    received=t.received, last_wheel=t.last_wheel, sequence_errors=t.sequence_errors, bend=bend, input=t.input, fired=t.fired, overflow=t.overflow}
end

local function check_input_owners(t)
  local selected = params:get("midi_device")
  local at_home = selected == t.original_input
  assert(at_home or (selected == t.port and t.case:sub(1,3) ~= "out"), "MIDI input route changed")
  assert(S.midi_device == midi_core.vports[selected] and field(attach_midi, "listening_port") == selected
    and midi_event == t.input_callback, "Strata input callback or port changed")
  assert(owns_listeners(t.original_input, at_home), "original port raw handler or listeners changed")
  assert(owns_listeners(t.port, not at_home, t.observer), "test port raw handler or listeners changed")
end

function M.stop()
  current()
  local t = trial
  if t then
    check_input_owners(t)
    S.lib.clocks.stop(t.clock)
    t.clock = nil
    if t.observer then ports.unlisten(t.port,listener); t.observer = nil end
  end
  return true
end

function M.restore(original)
  assert(type(original) == "table" and rig.state() == S and original.instance == instance, "script instance changed")
  local now = M.snapshot()
  if not trial then
    assert(encode(now) == encode(original), "unowned MIDI state differs")
    return true
  end
  local t = trial
  assert(t.original == encode(original), "journal disagrees with active trial")
  local dev = virtual()
  assert(dev == t.endpoint and dev.id == original.virtual_id and not dev.event, "virtual device changed")
  for p, port in ipairs(now.ports) do
    local prev = original.ports[p]
    if p == t.port then
      assert(((port.name == "virtual" or port.name == prev.name) and (port.id == dev.id or port.id == prev.id))
        and port.owner == prev.owner, "test port changed owner or device")
    else
      assert(port.name == prev.name and port.id == prev.id and port.owner == prev.owner and port.clock == prev.clock,
        "system MIDI ports changed")
    end
  end
  if t.case:sub(1,3) == "out" then
    assert(now.params.v1_out_port == t.port or now.params.v1_out_port == original.params.v1_out_port,
      "MIDI output route changed")
    assert(now.params.v1_out_channel == 2 or now.params.v1_out_channel == original.params.v1_out_channel,
      "MIDI output channel changed")
    assert(now.params.v1_out_mode == 1 or now.params.v1_out_mode == original.params.v1_out_mode,
      "MIDI output mode changed")
  else
    assert(now.params.midi_device == t.port or now.params.midi_device == original.params.midi_device,
      "MIDI input route changed")
  end
  M.stop()
  if t.case:sub(1,3) == "out" then
    if t.fired then targets_output().stop() end
    set("v1_out_port",0)
    set("v1_out_mode",original.params.v1_out_mode)
    set("v1_out_channel",original.params.v1_out_channel)
    settle_output()
  else
    -- Port change releases even a missing note off and re-centers all
    -- bends. A stop clears the wheel's trailing send for that voice.
    set("midi_device",original.params.midi_device)
    set("midi_channel_mode",original.params.midi_channel_mode)
    set("midi_note_off",original.params.midi_note_off)
    for v = 1, (t.case:sub(1,1) == "w" and 7 or 1) do
      if S.voices[v].active then toggle_voice(v) end
    end
    set("v1_freq",original.params.v1_freq)
  end
  midi_core.vports[t.port].name = original.ports[t.port].name
  midi_core.update_devices()
  for p,prev in ipairs(original.ports) do set("clock_midi_out_"..p,prev.clock) end
  assert(encode(M.snapshot()) == encode(original), "MIDI put-back readback differs")
  trial = nil
  return true
end

rig_midi = M
print("rig-midi-loaded " .. token .. " " .. digest)
return M
