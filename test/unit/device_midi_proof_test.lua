-- The phase 3 Matron driver through norns' MIDI dispatch and Strata's real entry points.
return function(h)
local test, eq, ok = h.test, h.assert_equal, h.assert_true
local token, digest = string.rep("a",32), string.rep("1",64)
local function load_driver(load_token, load_digest)
  local file = assert(io.open(h.repo_root .. "/test/device/midi_proof.lua"))
  local code = file:read("*a")
  file:close()
  local prefix = string.format("local proof_load={token=%q,sha256=%q}\n",load_token,load_digest)
  return assert((loadstring or load)(prefix .. code))()
end

local function prepared()
  local c = h.load_strata({paced_engine = true})
  h.finish_startup(c)
  _G.rig = assert(loadfile(h.repo_root .. "/test/device/driver.lua"))()
  rig.stop_all()
  c.clock.run_for(1)
  local d = c.midi.plug(16, "virtual")
  midi.vports[16].name = "none"
  midi.update_devices()
  rig.state().lib.io_ports.reconcile()
  local m = load_driver(token,digest)
  local original = m.snapshot()
  eq(m.check(original), true)
  return c, m, original, d
end

test("device virtual MIDI: input is observed after Strata, including key ownership, pitch and release", function()
  local c, m, before = prepared()
  m.setup(before, "in_on", "proof", 71, 87)
  local port = before.slots[1]
  c.midi.send(port, {type="note_on", ch=1, note=71, vel=87})
  c.midi.send(port, {type="pitchbend", ch=1, val=9987})
  c.midi.send(port, {type="note_off", ch=1, note=71, vel=0})
  local e = m.evidence()
  eq(e.port, port); eq(e.device, "virtual"); eq(#e.input, 3)
  eq(e.input[1].bytes[1], 144); eq(e.input[1].held, true); eq(e.input[1].active, true)
  eq(e.input[2].bend, 2^(((9987-8192)/8192)*2/12))
  eq(e.input[3].held, false); eq(e.input[3].active, false)
  ok(m.restore(before)); eq(m.check(m.snapshot()), true)
  eq(m.snapshot().params.v1_freq, before.params.v1_freq)
  eq(midi.vports[port].name, "none"); ok(m.restore(before))
end)

test("device virtual MIDI: genuine target output takes only the disposable channel and ends", function()
  local c, m, before, d = prepared()
  m.setup(before, "out_on", "out", 67, 91)
  c.clock.run_for(0.1)
  ok(m.fire_output(67, 91))
  c.clock.run_for(0.3)
  eq(#d.sent, 2)
  eq(d.sent[1][1], 145); eq(d.sent[1][2], 67); eq(d.sent[1][3], 91)
  eq(d.sent[2][1], 129); eq(d.sent[2][2], 67)
  ok(m.restore(before)); eq(m.snapshot().params.v1_out_port, 0)
end)

test("device virtual MIDI: one real cue clocks all 3040 marked hits; no cue clocks none", function()
  local c, m, before = prepared()
  m.setup(before, "w0", "work", 60, 96)
  c.clock.run_for(0.4)
  eq(m.evidence().steps, 0)
  c.clear_engine_calls()
  -- Matron's OSC binding drops the optional second Lua argument (#1632).
  local paths = {}
  osc.send_crone = function(path) paths[#paths + 1] = path end
  c.midi.send(before.slots[1], {type="note_on", ch=8, note=60, vel=96})
  c.clock.run_for(5.4)
  local e = m.evidence()
  eq(#paths, 77)
  eq(paths[1], "/rig/midi4/work/start")
  for step = 1, 76 do eq(paths[step + 1], "/rig/midi4/work/step/" .. step) end
  eq(e.cues, 1); eq(e.steps, 76); eq(e.received[1], 0)
  local hits = c.calls_named("retrigger")
  eq(#hits, 3040); eq(hits[1].args[2], 41/8192); eq(hits[3040].args[2], 3080/8192)
  ok(m.restore(before)); eq(rig.running(), "0000000")
end)

test("device virtual MIDI: occupied, routed and changed identities refuse without taking a port", function()
  local _, m, before, d = prepared()
  d.event = function() end
  ok(m.check(m.snapshot()) ~= true)
  eq(pcall(m.setup, before, "in_on", "test", 72, 64), false)
  eq(midi.vports[before.slots[1]].name, "none")
  d.event = nil
  params:set("v7_out_port", 2)
  ok(m.check(m.snapshot()) ~= true)
  params:set("v7_out_port", 0)
  m.setup(before, "in_on", "test", 72, 64)
  local copy = {}; for key, value in pairs(before) do copy[key] = value end
  copy.instance = "stale"
  eq(pcall(m.restore, copy), false); eq(midi.vports[before.slots[1]].name, "virtual")
  ok(m.restore(before))
end)

test("device virtual MIDI: pre-existing per-controller pressure and negotiated ranges survive refusal", function()
  local _,m,before = prepared()
  params:set("midi_channel_mode",3)
  local mpe = rig.state().lib.mpe
  mpe.control({type="cc",ch=1,cc=101,val=0})
  mpe.control({type="cc",ch=1,cc=100,val=0})
  mpe.control({type="cc",ch=1,cc=6,val=8})
  ok(m.check(m.snapshot()) ~= true, "negotiated MPE state must be protected before changing the input port")
  eq(pcall(m.setup, before, "in_on","test",71,93), false)
end)

test("device virtual MIDI: an interrupted bind retains the original driver and its journal identity", function()
  local _,m,before = prepared()
  local update = midi.update_devices
  midi.update_devices = function() error("interrupted between the name assignment and update_devices") end
  eq(pcall(m.setup,before,"in_on","test",71,93),false)
  eq(midi.vports[before.slots[1]].name,"virtual")
  midi.update_devices = update
  eq(pcall(load_driver,string.rep("b",32),digest),false)
  eq(rig_midi,m)
  eq(rig_midi.identity().token,before.driver.token)
  ok(rig_midi.restore(before))
  eq(midi.vports[before.slots[1]].name,"none")
end)

test("device virtual MIDI: changed route or raw owner blocks restoration without overwriting the change", function()
  local _,m,before = prepared()
  m.setup(before,"out_on","test",71,93)
  params:set("v1_out_port",9)
  eq(pcall(m.restore,before),false)
  eq(params:get("v1_out_port"),9)
  params:set("v1_out_port",before.slots[2])
  ok(m.restore(before))
end)

test("device virtual MIDI: only the selected load channels count and every last wheel value reaches Strata", function()
  for _,count in ipairs({1,7}) do
    local c,m,before = prepared()
    m.setup(before,"w"..count,"load",60,96)
    c.clock.run_for(1)
    for sample=0,9 do
      for voice=1,count do
        c.midi.send(before.slots[1],{type="pitchbend",ch=voice,val=(sample*37+voice*997)%16384})
      end
    end
    c.clock.run_for(0.04)
    local e=m.evidence()
    eq(e.sequence_errors,0)
    for voice=1,h.voice_count() do
      local last=(9*37+voice*997)%16384
      eq(e.received[voice],voice<=count and 10 or 0)
      eq(e.last_wheel[voice],voice<=count and last or -1)
      eq(e.bend[voice],voice<=count and 2^(((last-8192)/8192)*2/12) or 1)
    end
    c.midi.send(before.slots[1],{type="pitchbend",ch=1,val=1000})
    eq(m.evidence().sequence_errors,1)
    ok(m.restore(before))
  end
end)

test("device virtual MIDI: an observer installed by another owner prevents changing its port", function()
  local _,m,before=prepared()
  m.setup(before,"in_on","run",60,96)
  local port=midi.vports[before.slots[1]]
  local event=port.event
  port.event=function() end
  eq(pcall(m.restore,before),false)
  eq(port.name,"virtual")
  port.event=event
  ok(m.restore(before))
end)
test("device virtual MIDI: opens, disabled checks, missing wrappers and competing queues refuse before binding", function()
  local c,m,original=prepared()
  local gate=rig.state().lib.engine_gate
  local function refused()
    local snapshot=m.snapshot()
    ok(m.check(snapshot) ~= true)
    eq(pcall(m.setup,snapshot,"w7","refuse",60,96),false)
    eq(midi.vports[original.slots[1]].name,"none")
  end
  gate.settings.checks=false
  refused()
  gate.settings.checks=true
  gate.settings.commands_per_window=math.huge
  refused()
  local printed
  local print_saved=print
  print=function(line) printed=line end
  local encoded=pcall(m.emit,m.snapshot(),"fixture ")
  print=print_saved
  ok(encoded and printed:find("fixture ",1,true))
  gate.settings.commands_per_window=100
  gate.settings.refill_per_window=41
  refused()
  gate.settings.refill_per_window=40
  local entry=engine.commands.retrigger
  engine.commands.retrigger={func=function() end}
  refused()
  engine.commands.retrigger=entry
  local other=engine.commands.voiceOn
  engine.commands.voiceOn=nil
  refused()
  engine.commands.voiceOn=other
  for i=1,101 do engine.retrigger(0,0.2) end
  ok(gate.waiting()>0)
  refused()
  -- Queued work is a live prerequisite, not a saved setting.
  ok(m.restore(original))
  c.clock.run_for(0.2)
  eq(m.check(m.snapshot()),true)
  gate.uninstall()
  refused()
end)

test("device virtual MIDI: raw handlers and system clock bypasses refuse without mutation", function()
  local c,m,original=prepared()
  local other=c.midi.plug(8,"non-rig")
  other.event=function() end
  ok(m.check(m.snapshot())~=true)
  other.event=nil
  eq(m.check(m.snapshot()),true)
  params:set("clock_midi_out_8",1)
  ok(m.check(m.snapshot())~=true)
  eq(params:get("clock_midi_out_8"),1)
  params:set("clock_midi_out_8",0)
  params:set("clock_crow_out",2)
  ok(m.check(m.snapshot())~=true)
  params:set("clock_crow_out",1)
  params:set("clock_source",2)
  ok(m.check(m.snapshot())~=true)
  eq(midi.vports[original.slots[1]].name,"none")
end)
test("device virtual MIDI: a fresh load replaces an idle driver and acknowledges its own token and source", function()
  local _,first,before=prepared()
  local nonce,sha=string.rep("b",32),string.rep("2",64)
  local printed={}
  local saved=print
  print=function(line) printed[#printed+1]=line end
  local loaded,second=pcall(load_driver,nonce,sha)
  print=saved
  ok(loaded)
  ok(second~=first)
  eq(printed[#printed],"rig-midi-loaded "..nonce.." "..sha)
  eq(second.identity().token,nonce)
  eq(second.snapshot().driver.sha256,sha)
  eq(second.snapshot().gate.wrapped,true)
  ok(second.check(before)~=true)
  eq(pcall(second.restore,before),false)
  eq(pcall(first.setup,before,"in_on","old",60,96),false)
end)

test("device virtual MIDI: only Strata may own the selected disconnected input before a trial", function()
  local _,m,before=prepared()
  local selected=before.params.midi_device
  local ports=rig.state().lib.io_ports
  local v=midi.vports[selected]
  local dispatcher=v.event
  local foreign=function() end
  v.event=foreign
  ok(m.check(m.snapshot())~=true)
  eq(v.event,foreign)
  v.event=dispatcher
  ports.listen(selected,"second",foreign)
  ok(m.check(m.snapshot())~=true)
  ports.unlisten(selected,"second")
  ports.listen(selected,"midi_in",foreign)
  ok(m.check(m.snapshot())~=true)
  ports.listen(selected,"midi_in",midi_event)
  eq(m.check(m.snapshot()),true)
  eq(before.ports[selected].listeners[1].name,"midi_in")
  eq(before.ports[selected].listeners[1].callback,tostring(midi_event))
end)

test("device virtual MIDI: restore checks identity and order on both touched input ports before writing", function()
  local _,m,before=prepared()
  local selected,temporary=before.params.midi_device,before.slots[1]
  local ports=rig.state().lib.io_ports
  local v=midi.vports[selected]
  local dispatcher=v.event
  local foreign=function() end
  m.setup(before,"in_on","restore",60,96)
  v.event=foreign
  eq(pcall(m.restore,before),false)
  eq(v.event,foreign); eq(params:get("midi_device"),temporary)
  v.event=nil
  ports.listen(selected,"another",foreign)
  eq(pcall(m.restore,before),false)
  eq(params:get("midi_device"),temporary)
  ports.unlisten(selected,"another")
  ports.listen(temporary,"midi_in",foreign)
  eq(pcall(m.restore,before),false)
  ports.listen(temporary,"midi_in",midi_event)
  local function registered()
    for i=1,128 do
      local key,state=debug.getupvalue(ports.listen,i)
      if key=="state" then return state.listeners[temporary].fns["rig proof4"] end
    end
  end
  local observer=registered()
  ports.listen(temporary,"rig proof4",foreign)
  eq(pcall(m.stop),false)
  eq(registered(),foreign)
  ports.listen(temporary,"rig proof4",observer)
  ports.unlisten(temporary,"midi_in")
  ports.listen(temporary,"midi_in",midi_event)
  eq(pcall(m.restore,before),false)
  ports.unlisten(temporary,"rig proof4")
  ports.listen(temporary,"rig proof4",observer)
  ok(m.restore(before))
  eq(v.event,dispatcher)
end)
end
