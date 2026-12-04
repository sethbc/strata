-- The phase 3 Matron driver through norns' MIDI dispatch and Strata's real entry points.
return function(h)
local test, eq, ok = h.test, h.assert_equal, h.assert_true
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
  local m = assert(loadfile(h.repo_root .. "/test/device/midi_proof.lua"))()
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
  c.midi.send(before.slots[1], {type="note_on", ch=8, note=60, vel=96})
  c.clock.run_for(5.4)
  local e = m.evidence()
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

test("device virtual MIDI: an interrupted bind can be restored with the persisted original and reloaded driver", function()
  local _,m,before = prepared()
  local update = midi.update_devices
  midi.update_devices = function() error("interrupted between the name assignment and update_devices") end
  eq(pcall(m.setup,before,"in_on","test",71,93),false)
  eq(midi.vports[before.slots[1]].name,"virtual")
  midi.update_devices = update
  local reloaded = assert(loadfile(h.repo_root .. "/test/device/midi_proof.lua"))()
  eq(reloaded,m)
  ok(m.restore(before))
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
    for voice=1,7 do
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
  local encoded=pcall(m.emit,m.snapshot())
  print=print_saved
  ok(encoded and printed:find("rig-midi ",1,true))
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
end
