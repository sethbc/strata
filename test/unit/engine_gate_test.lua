-- test/unit/engine_gate_test.lua
-- The engine gate (#1391, lib/engine_gate.lua): every engine command
-- through norns' engine.commands, paced in order, counted per voice and
-- checked in band, and the repairs a check's answer asks for
-- Run alone: lua test/run.lua engine_gate

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local load_strata, local_value, finish_startup = h.load_strata, h.local_value, h.finish_startup

-- A load at the gate's own window, its checks answered by hand (answer)
-- unless answers is true (the stub engine answers each at once, as the
-- engine would)
local function gate_state(answers, before_init)
  local context = load_strata({paced_engine = true, before_init = before_init}); finish_startup(context)
  context.clock.run_for(1)  -- the start's commands out
  context.engine_answers_checks = answers == true
  local S = local_value("S")
  return context, S, S.lib.engine_gate
end

-- Run the clocks to the middle of the gate's next window
local function mid_window(context, S)
  local window = S.constants.ENGINE_GATE.window_seconds
  local next_start = (math.floor(util.time() / window) + 1) * window
  context.clock.run_for(next_start + window / 2 - util.time())
end

-- The calls named name, in order (each call's args)
local function named(context, name)
  local found = {}
  for _, call in ipairs(context.engine_calls) do
    if call.name == name then found[#found + 1] = call.args end
  end
  return found
end

-- The last check sent (its args)
local function last_check(context)
  local checks = named(context, "checkCommands")
  return checks[#checks]
end

local function printed_with(context, text)
  local found = 0
  for _, line in ipairs(context.printed) do
    if tostring(line):find(text, 1, true) then found = found + 1 end
  end
  return found
end

-- The check's answer (the commandCheck poll): number, the slots whose load
-- number the engine took from Lua, the buckets that differ
local function answer(context, number, slots, buckets)
  context.polls.fire("commandCheck", number * 131072 + slots * 512 + buckets)
end

-- Every check sent so far is answered with nothing differing
local function settle_checks(context, S)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local checks = named(context, "checkCommands")
  if #checks > 0 then answer(context, checks[#checks][1], 0, 0) end
end

test("the gate wraps each command once at the start and puts norns' funcs back at cleanup (#1391)", function()
  local context, S, gate = gate_state()
  local commands = rawget(engine, "commands")
  for name in pairs(commands) do assert_true(gate.wraps(name), name .. " goes through the gate") end
  gate.install()  -- a second install wraps nothing again
  mid_window(context, S)
  context.clear_engine_calls()
  engine.voiceOff(3)
  assert_equal(#named(context, "voiceOff"), 1, "one call reaches the engine once")
  assert_equal(gate.counts()[4], 1, "and counts once, in voice 4's bucket")
  cleanup()
  for name in pairs(commands) do assert_true(not gate.wraps(name), name .. "'s func is norns' again") end
end)

-- #1870: cleanup puts norns' func back only where the entry still holds
-- Strata's wrapper (Must not break): a func replaced after the install is
-- someone else's and stays
test("cleanup leaves an entry whose func was replaced after the install (#1870)", function()
  local _, _, gate = gate_state()
  local commands = rawget(engine, "commands")
  local wrapper = commands.setMasterDrift.func
  local replaced = function(...) return wrapper(...) end
  commands.setMasterDrift.func = replaced
  assert_true(not gate.wraps("setMasterDrift"), "no longer the gate's")
  assert_true(gate.wraps("voiceOff"), "another entry still is")
  gate.uninstall()
  assert_true(commands.setMasterDrift.func == replaced, "the replacement stays")
  assert_true(not gate.wraps("voiceOff"), "the wrapped entry is norns' again")
end)

test("without norns' engine.commands the commands go out unpaced, with one console line (#1391)", function()
  local context, S, gate = gate_state()
  gate.uninstall()
  local commands = rawget(engine, "commands")
  rawset(engine, "commands", nil)
  gate.install()
  rawset(engine, "commands", commands)
  assert_equal(printed_with(context, "strata: engine gate:"), 1, "one console line")
  mid_window(context, S)
  context.clear_engine_calls()
  for _ = 1, 3 * S.constants.ENGINE_GATE.commands_per_window do engine.setGrainParam(0, "grainProb", 0.5) end
  assert_equal(#context.engine_calls, 3 * S.constants.ENGINE_GATE.commands_per_window, "every command went at once")
  -- an entry without a func is no table the gate knows: unpaced too
  gate.uninstall()
  local voice_off = commands.voiceOff
  commands.voiceOff = {id = voice_off.id, name = "voiceOff", fmt = "i"}
  gate.install()
  commands.voiceOff = voice_off
  assert_equal(printed_with(context, "strata: engine gate:"), 2, "one more line for the other shape")
  assert_true(not gate.wraps("setGrainParam"), "and nothing is wrapped")
end)

test("past a window's commands the rest wait in order for the next windows (#1391)", function()
  local context, S, gate = gate_state()
  local per_window = S.constants.ENGINE_GATE.commands_per_window
  assert_equal(per_window, 100, "100 commands a window")
  assert_equal(S.constants.ENGINE_GATE.window_seconds, 0.02, "of 20 ms")
  settle_checks(context, S)
  mid_window(context, S)
  context.clear_engine_calls()
  -- re-pinned for the token bucket (#1391's device run): the windows after
  -- the burst take the refill, 40, where they took another 100
  local refill = S.constants.ENGINE_GATE.refill_per_window
  for index = 1, per_window + 50 do engine.setGrainParam(0, "grainProb", index / 1000) end
  assert_equal(#context.engine_calls, per_window, "a window's worth goes at once")
  assert_equal(gate.waiting(), 50, "the rest wait")
  context.clock.run_for(S.constants.ENGINE_GATE.window_seconds)
  assert_equal(#context.engine_calls, per_window + refill, "the next window takes the refill")
  context.clock.run_for(S.constants.ENGINE_GATE.window_seconds)
  assert_equal(#context.engine_calls, per_window + 50, "and the one after the rest")
  for index, call in ipairs(context.engine_calls) do
    assert_equal(call.args[3], index / 1000, "in the order they were sent")
  end
  assert_equal(gate.waiting(), 0, "nothing waits")
end)

test("continuous sends yield when the allowance refills before the flush wakes (X22 round 3)", function()
  local context, S, gate = gate_state()
  local settings = S.constants.ENGINE_GATE
  settle_checks(context, S)
  mid_window(context, S)
  for _ = 1, settings.commands_per_window + 1 do engine.retrigger(0, 1) end
  -- A late Lua resume leaves the last hit queued through two refills:
  -- 80 tokens are available, 18 above the hit floor.
  local window = settings.window_seconds
  context.clock.run_for(2 * window, 3 * window)
  assert_equal(gate.waiting(), 1, "the last hit still waits for the flush")
  assert_equal(gate.continuous_room(), 0, "continuous sends yield to the queued hit")
end)

-- #1391's device run: sclang served 2200 to 2900 commands a second during
-- the switches while the gate passed 100 a 20 ms window (5000 a second),
-- so a long burst still filled its socket. The gate is a token bucket: a
-- burst of commands_per_window goes at once, then refill_per_window a
-- window, below the service rate
test("the gate's allowance: a burst of 100 at once, then 40 a window, 2000 a second below sclang's 2200 (#1391)", function()
  local _, S = gate_state()
  local gate = S.constants.ENGINE_GATE
  assert_equal(gate.commands_per_window, 100, "the burst")
  assert_equal(gate.refill_per_window, 40, "the refill a window")
  assert_equal(gate.refill_per_window / gate.window_seconds, 2000, "2000 a second")
  assert_true(gate.refill_per_window / gate.window_seconds < 2200, "below the slowest service rate measured")
  assert_equal(gate.refill_per_window - S.constants.ENGINE_BUDGET.messages_per_window, gate.hit_reserve,
    "the hits' reserve: the refill past the continuous sends' budget (X22)")
  assert_equal(gate.hit_reserve, 13, "13 a window for hits, sustained")
  -- a step of 40 commands every thirty-second at 120 BPM (3.125 windows)
  -- finds the allowance at its burst: the reserve refills it between steps
  assert_true(gate.hit_reserve * (60 / 120 / 8) / gate.window_seconds >= 40, "the reserve refills a 40-command step between thirty-seconds")
  -- the notes' figures, from the constants
  local function read(path)
    local file = assert(io.open(path, "r"))
    local text = file:read("*a")
    file:close()
    return text
  end
  local notes = read("docs/notes/lua/engine-gate.md")
  for _, figure in ipairs({"`refill_per_window` (" .. gate.refill_per_window .. ")",
      (gate.commands_per_window + gate.refill_per_window) .. " datagrams",
      "`hit_reserve` (" .. gate.hit_reserve .. ")",
      "about " .. math.floor(gate.queue_warning / gate.refill_per_window * gate.window_seconds * 1000 + 0.5) .. " ms late"}) do
    assert_true(notes:find(figure, 1, true) ~= nil, "engine-gate.md states: " .. figure)
  end
  assert_true(read("docs/notes/lua/engine-sync.md"):find("`hit_reserve` (" .. gate.hit_reserve .. ")", 1, true) ~= nil,
    "engine-sync.md states the hits' reserve")
end)

test("a burst of 100 goes in one window, and 700 never pass the burst and the refill by any window's end (#1391)", function()
  local context, S, gate = gate_state()
  local burst, refill = S.constants.ENGINE_GATE.commands_per_window, S.constants.ENGINE_GATE.refill_per_window
  local window = S.constants.ENGINE_GATE.window_seconds
  settle_checks(context, S)
  mid_window(context, S)
  context.clear_engine_calls()
  local before = gate.counts()[1]
  for index = 1, 700 do engine.setGrainParam(0, "grainProb", index / 10000) end
  assert_equal(#context.engine_calls, burst, "a burst of 100 at once")
  local windows = 0
  while gate.waiting() > 0 do
    context.clock.run_for(window)
    windows = windows + 1
    assert_true(#context.engine_calls <= burst + refill * windows,
      "by window " .. windows .. "'s end at most " .. (burst + refill * windows) .. ": " .. #context.engine_calls)
    assert_true(windows < 100, "it drains")
  end
  assert_equal(windows, math.ceil((700 - burst) / refill), "drained in ceil((700 - 100) / 40) = 15 windows")
  for index, call in ipairs(context.engine_calls) do
    assert_equal(call.args[3], index / 10000, "in the order sent")
  end
  assert_equal(gate.counts()[1] - before, 700, "each counted once")
end)

test("a hit behind a long burst waits what the bucket's arithmetic says (#1391)", function()
  local context, S, gate = gate_state()
  local burst, refill = S.constants.ENGINE_GATE.commands_per_window, S.constants.ENGINE_GATE.refill_per_window
  local window = S.constants.ENGINE_GATE.window_seconds
  settle_checks(context, S)
  mid_window(context, S)
  context.clear_engine_calls()
  for _ = 1, 700 do engine.setGrainParam(0, "grainProb", 0.5) end
  S.lib.engine_sync.retrigger(1, 1, "step")
  -- the hit is command 701: ceil((701 - 100) / 40) = 16 windows later
  local wait = math.ceil((701 - burst) / refill)
  assert_equal(wait, 16, "16 windows, 320 ms")
  context.clock.run_for((wait - 1) * window)
  assert_equal(#named(context, "retrigger"), 0, "not yet at window 15")
  context.clock.run_for(window)
  assert_equal(#named(context, "retrigger"), 1, "out at window 16")
end)

-- Seven already running synth voices, with their settings accepted by an
-- actual stub-engine command check and a prepared buffer source.
local function switch_hit_fixture(before_init, configure_voice)
  local context, S, gate = gate_state(true, before_init)
  S.drift_metro:stop()
  local synth = S.constants.SOURCE_SYNTH
  for voice = 1, S.constants.NUM_VOICES do
    params:set("v" .. voice .. "_source", synth)
    if not S.voices[voice].active then toggle_voice(voice) end
    if configure_voice then configure_voice(voice) end
  end
  load_buffer(1, h.test_dir .. "/fixtures/factory_tool/audio/tone.wav")
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, S.buffers[1].loads_sent, 1))
  assert_equal(S.lib.buffers.status(1), "loaded")
  context.clock.run_for(3)
  mid_window(context, S)
  local state = gate.state()
  assert_equal(state.waiting, 0)
  assert_equal(state.due, nil)
  assert_equal(state.outstanding, nil)
  assert_equal(gate.repairs(), 0)
  local before_switch = context.engine_calls
  context.clear_engine_calls()
  return context, S, gate, before_switch
end

local function grain_writes(context, voice, param)
  local values = {}
  for _, args in ipairs(named(context, "setGrainParam")) do
    if args[1] == voice - 1 and args[2] == param then values[#values + 1] = args[3] end
  end
  return values
end

test("a real seven-voice source switch leaves one step hit within four refills (#1527)", function()
  local function configure_voice(voice)
    local prefix = "v" .. voice .. "_"
    params:set(prefix .. "filter_freq", 500 + 300 * voice)
    params:set(prefix .. "filter_mix", voice / 10)
    params:set(prefix .. "amp", voice / 10)
    params:set(prefix .. "seq_gate_floor", voice / 10)
    params:set(prefix .. "grain_prob", 10 * voice)
    params:set(prefix .. "mod_amp_amt_1", voice / 10)
  end
  local context, S, gate, heard = switch_hit_fixture(nil, configure_voice)
  local burst, refill, window = gate.settings.commands_per_window, gate.settings.refill_per_window,
    S.constants.ENGINE_GATE.window_seconds
  local buf = S.constants.SOURCE_SYNTH + 1
  for voice = 1, S.constants.NUM_VOICES do params:set("v" .. voice .. "_source", buf) end
  S.lib.engine_sync.retrigger(1, 0.625, "step")
  for windows = 0, 4 do
    assert_true(#context.engine_calls <= burst + refill * windows, "the existing gate ceiling holds")
    if windows < 4 then context.clock.run_for(window) end
  end
  assert_equal(#named(context, "retrigger"), 1, "the hit reaches the engine within 80 ms")
  local hit = context.engine_calls[#context.engine_calls]
  assert_equal(hit.name, "retrigger", "FIFO puts the hit after all switch work")
  assert_equal(hit.args[1], 0, "voice 1")
  assert_equal(hit.args[2], 0.625, "the identified hit")
  local switches = named(context, "setGrainSource")
  assert_equal(#switches, S.constants.NUM_VOICES)
  for voice, args in ipairs(switches) do
    assert_equal(args[1], voice - 1, "each source in original order")
    assert_equal(args[2], 1, "slot 1 reached the engine")
    assert_equal(#grain_writes(context, voice, "grainProb"), 0, "the confirmed inherited value need not be set")
    assert_equal(#grain_writes(context, voice, "filterFreq"), 1, "the persistent stage is refreshed")
  end
  assert_equal(gate.waiting(), 0)
  local switched = context.engine_calls
  context.clear_engine_calls()
  context.clock.run_for(1.5)
  assert_equal(gate.repairs(), 0)
  assert_equal(#context.lost_engine_calls, 0)

  -- Include the confirmed setup for controls inherited by the new synth. A
  -- second identical switch through the original engine functions sends the
  -- full reference without the gate's reuse or wire implementation (#1573).
  for _, call in ipairs(switched) do heard[#heard + 1] = call end
  local full, _, unpaced = switch_hit_fixture(nil, configure_voice)
  unpaced.uninstall()
  for voice = 1, S.constants.NUM_VOICES do params:set("v" .. voice .. "_source", buf) end
  for voice = 1, S.constants.NUM_VOICES do
    local expected = h.engine_state_for_voice(full.engine_calls, voice - 1)
    local actual = h.engine_state_for_voice(heard, voice - 1)
    local refreshed = h.engine_state_for_voice(switched, voice - 1)
    -- The persistent stage also has named controls in its voiceMixMod hook.
    -- Compare these against the switch alone, even when the old value matches.
    for _, key in ipairs({"filterType", "filterFreq", "filterRes", "filterMix", "dry", "delaySend", "reverbSend",
        "voiceMute", "seqGate", "gateSeconds", "gateRelease", "gateFloor"}) do
      assert_equal(refreshed.grain[key], expected.grain[key], "voice " .. voice .. " stage " .. key)
    end
    assert_equal(refreshed.voice.amp, expected.voice.amp, "voice " .. voice .. " stage amp")
    for _, group in ipairs({"grain", "voice", "source", "amp_amt", "freq_amt"}) do
      for key, value in pairs(expected[group]) do
        local wire = (group == "source" or group == "amp_amt") and refreshed or actual
        assert_equal(wire[group][key], value, "voice " .. voice .. " " .. group .. " " .. key)
      end
    end
    assert_equal(refreshed.speed, expected.speed, "voice " .. voice .. " modulation speed")
    assert_equal(actual.grain.filterFreq, params:get("v" .. voice .. "_filter_freq"), "stored cutoff")
  end
end)

test("a custom voice sync named bend keeps its wire send (#1527)", function()
  local context, S, gate = switch_hit_fixture(function()
    local S = local_value("S")
    local record
    record = {
      name = "bend",
      count = 1,
      add = function(voice)
        S.lib.params_setup.add_voice_param(voice, record, "bend_probe", {
          type = "control", name = "probe", controlspec = controlspec.new(0, 1, "lin", 0.01, 0.8),
        })
      end,
      sync = function(voice)
        engine.setGrainParam(voice - 1, "grainProb", 1.0)
      end,
    }
    S.register_voice_params(record)
  end)
  local synth = S.constants.SOURCE_SYNTH
  assert_true(gate.source_confirmed(1, synth - 1))
  params:set("v1_source", synth + 1)
  context.clock.run_for(0.2)
  local writes = grain_writes(context, 1, "grainProb")
  assert_equal(#writes, 1, "the registered record still sends its exact value")
  assert_equal(writes[1], 1)
end)

test("a switch whose prior source is unconfirmed keeps the full sync (#1527)", function()
  local context, S = switch_hit_fixture()
  local synth = S.constants.SOURCE_SYNTH
  context.lose_engine_call("setGrainSource")
  params:set("v1_source", synth + 1)
  assert_equal(#grain_writes(context, 1, "grainProb"), 0, "the initial source and setter were confirmed")
  context.clear_engine_calls()
  params:set("v1_source", synth)
  assert_equal(#context.lost_engine_calls, 1, "the prior source never reached the engine")
  assert_equal(#grain_writes(context, 1, "grainProb"), 1, "the return may keep the existing synth")
end)

test("a newer queued write blocks reuse of the old confirmed value (#1527)", function()
  local context, S, gate = switch_hit_fixture()
  for _ = 1, gate.settings.commands_per_window do engine.setMasterDrift(0.1) end
  engine.setGrainParam(0, "grainProb", 0.33)
  assert_equal(gate.waiting(), 1, "the conflicting write has not gone out")
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  context.clock.run_for(0.2)
  local writes = grain_writes(context, 1, "grainProb")
  assert_equal(#writes, 2, "the source sync restores the stored value")
  assert_equal(writes[1], 0.33, "the queued write goes first")
  assert_equal(writes[2], params:get("v1_grain_prob") / 100, "FIFO keeps the latest intended value")
end)

test("a lost source-sync value still sends, is repaired and can be reused after a clean check (#1527)", function()
  local context, S, gate = switch_hit_fixture()
  local synth = S.constants.SOURCE_SYNTH
  context.lose_engine_call("setGrainParam")
  params:set("v1_grain_prob", 42)
  assert_equal(#context.lost_engine_calls, 1, "the new setter was lost")
  params:set("v1_source", synth + 1)
  context.clock.run_for(0.3)
  local writes = grain_writes(context, 1, "grainProb")
  assert_equal(#writes, 1, "an equal unconfirmed write is still sent")
  assert_equal(writes[1], 0.42, "the intended value reaches sclang")
  context.clear_engine_calls()
  context.clock.run_for(3)
  assert_equal(gate.repairs(), 1, "the in-band mismatch caused a full repair")
  assert_equal(#named(context, "voiceOn"), 1, "repair re-gates the active voice")
  assert_equal(grain_writes(context, 1, "grainProb")[1], 0.42, "the repair sends the whole voice")
  context.clear_engine_calls()
  params:set("v1_source", synth)
  context.clock.run_for(0.3)
  assert_equal(#grain_writes(context, 1, "grainProb"), 0, "a clean check confirms retained setters again")
end)

-- #1933: a check answered while a start is unjudged (negative, #1550)
-- confirms no source: only a clean (non-negative) answer moves the gate's
-- confirmation. Voice 1 switches from the synth to slot 1, its checks
-- answered by hand from then on
local function switch_answered(context, S, negative)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.05)
  local number = last_check(context)[1] * 131072
  context.polls.fire("commandCheck", negative and -number or number)
end

test("a check answered while a start is unjudged confirms no source: the switch back sends its full sync (#1933)", function()
  local context, S, gate = switch_hit_fixture()
  context.engine_answers_checks = false
  local synth = S.constants.SOURCE_SYNTH
  params:set("v1_source", synth + 1)
  switch_answered(context, S, true)
  assert_true(not gate.source_confirmed(1, synth), "a pending answer confirms no source")
  context.clear_engine_calls()
  params:set("v1_source", synth)
  assert_equal(#grain_writes(context, 1, "grainProb"), 1, "the switch back sends the inherited value again")
end)

test("a pending answer, then a clean one, confirms every source sent before both (#1933)", function()
  local context, S, gate = switch_hit_fixture()
  context.engine_answers_checks = false
  local synth = S.constants.SOURCE_SYNTH
  params:set("v1_source", synth + 1)
  switch_answered(context, S, true)
  switch_answered(context, S, false)
  assert_true(gate.source_confirmed(1, synth), "the clean answer confirms what the pending one covered")
  context.clear_engine_calls()
  params:set("v1_source", synth)
  assert_equal(#grain_writes(context, 1, "grainProb"), 0, "the confirmed inherited value need not be set")
end)

test("starts pending for many checks in a row: each answer asks for another a check_seconds later, and a switch sends its full sync at once (#1933)", function()
  local context, S, gate = switch_hit_fixture()
  context.engine_answers_checks = false
  local synth = S.constants.SOURCE_SYNTH
  params:set("v1_source", synth + 1)
  local checks = #named(context, "checkCommands")
  for round = 1, 6 do
    switch_answered(context, S, true)
    assert_equal(#named(context, "checkCommands"), checks + round, "one check a round, never more")
    assert_true(gate.state().due ~= nil, "a pending answer asks for another check")
    assert_true(not gate.source_confirmed(1, synth), "still unconfirmed after " .. round .. " pending answers")
  end
  context.clear_engine_calls()
  params:set("v1_source", synth)
  assert_equal(#named(context, "setGrainSource"), 1, "the switch goes at once")
  assert_equal(#grain_writes(context, 1, "grainProb"), 1, "with its full sync: nothing waits for a confirmation")
end)

test("an idle gate refills to the burst and never past it (#1391)", function()
  local context, S, gate = gate_state()
  local burst = S.constants.ENGINE_GATE.commands_per_window
  settle_checks(context, S)
  context.clock.run_for(5)
  mid_window(context, S)
  context.clear_engine_calls()
  for _ = 1, burst + 50 do engine.setMasterDrift(0.01) end
  assert_equal(#context.engine_calls, burst, "seconds idle: still a burst of 100, no more")
  context.clock.run_for(1)
end)

test("a step's hit goes at once while nothing waits and the window has room (#1391)", function()
  local context, S, gate = gate_state()
  mid_window(context, S)
  context.clear_engine_calls()
  for _ = 1, S.constants.ENGINE_GATE.commands_per_window - 1 do engine.setGrainParam(0, "grainProb", 0.5) end
  S.lib.engine_sync.retrigger(1, 1, "step")
  local calls = context.engine_calls
  assert_equal(calls[#calls].name, "retrigger", "the hit went at once, the window's last room")
  assert_equal(gate.waiting(), 0, "nothing waits")
end)

test("once a command waits every later one waits behind it, a hit too (#1391)", function()
  local context, S, gate = gate_state()
  local per_window = S.constants.ENGINE_GATE.commands_per_window
  settle_checks(context, S)
  mid_window(context, S)
  context.clear_engine_calls()
  for _ = 1, per_window + 1 do engine.setGrainParam(0, "grainProb", 0.25) end
  -- the next window, before the gate's clock wakes: the waiting one goes first
  context.set_time(util.time() + S.constants.ENGINE_GATE.window_seconds)
  S.lib.engine_sync.retrigger(1, 1, "step")
  assert_equal(context.engine_calls[per_window + 1].name, "setGrainParam", "the waiting param goes first")
  assert_equal(context.engine_calls[per_window + 2].name, "retrigger", "then the hit, behind it")
  -- a hit sent while others wait and the window is full waits behind them
  context.clear_engine_calls()
  mid_window(context, S)
  for _ = 1, per_window + 5 do engine.setGrainParam(0, "grainProb", 0.5) end
  S.lib.engine_sync.retrigger(1, 1, "step")
  assert_equal(#named(context, "retrigger"), 0, "the hit waits")
  context.clock.run_for(S.constants.ENGINE_GATE.window_seconds)
  local calls = context.engine_calls
  assert_equal(calls[#calls].name, "retrigger", "and goes after every param sent before it")
  assert_equal(#calls, per_window + 6, "in the next window")
end)

test("a voice's command counts in its bucket, a buffer command in the buffers', the rest in the global one (#1391)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  mid_window(context, S)
  local before = gate.counts()
  engine.setGrainParam(2, "grainProb", 0.5)
  engine.voiceOff(6)
  engine.setFilter(1000, 0.5, 0, 1)
  engine.clearBuffer(3)
  engine.recordBuffer(0, 4, 1, 0, 0, 0, 0, 0, 0)
  assert_equal(gate.bucket_of("recordBufferRequest", 0), gate.BUFFER_BUCKET, "numbered takes also count as buffer commands")
  local after = gate.counts()
  assert_equal(after[3] - before[3], 1, "voice 3's bucket")
  assert_equal(after[7] - before[7], 1, "voice 7's bucket")
  assert_equal(after[8] - before[8], 1, "the global bucket: the filter")
  assert_equal(gate.bucket_of("setVoiceParam", 7), gate.GLOBAL_BUCKET, "a voice out of range: the global bucket")
  assert_equal(gate.bucket_of("noteOn", 6), 7, "voice 7's, 0-based first")
  assert_equal(after[9] - before[9], 2, "the buffers' bucket: the clear and the recording")
end)

test("a check goes check_seconds after a counted command, with Lua's counts and loads (#1391)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  context.clear_engine_calls()
  engine.voiceOff(1)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds / 2)
  assert_equal(#named(context, "checkCommands"), 0, "not yet")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds / 2 + 0.05)
  local checks = named(context, "checkCommands")
  assert_equal(#checks, 1, "one check")
  local counts = gate.counts()
  for bucket = 1, 9 do assert_equal(checks[1][3 + bucket], counts[bucket], "bucket " .. bucket .. "'s count") end
  for slot = 1, S.constants.NUM_BUFFERS do
    assert_equal(checks[1][12 + slot], S.buffers[slot].loads_sent, "slot " .. slot .. "'s loads")
  end
  assert_equal(gate.counts()[2], counts[2], "the check itself counts nowhere")
  -- nothing more sent: no other check
  answer(context, checks[1][1], 0, 0)
  context.clock.run_for(3 * S.constants.ENGINE_GATE.check_seconds)
  assert_equal(#named(context, "checkCommands"), 1, "no check without a command since")
end)

-- #1870: a check is held while commands wait (Must not break: "A check goes
-- only while nothing waits"), so every command counted before it is on the
-- wire ahead of it; it goes once the queue empties, and only then starts
-- its reply timer
test("a due check waits while commands wait, and goes once the queue empties (#1870)", function()
  local context, S, gate = gate_state()
  local GATE = S.constants.ENGINE_GATE
  settle_checks(context, S)
  mid_window(context, S)
  gate.settings.refill_per_window = 0  -- the queue holds until the refill comes back
  context.clear_engine_calls()
  for _ = 1, GATE.commands_per_window + 10 do engine.setMasterDrift(0.01) end
  assert_equal(gate.waiting(), 10, "ten wait")
  context.clock.run_for(GATE.check_seconds + (GATE.check_retries + 2) * GATE.reply_seconds)
  assert_equal(gate.waiting(), 10, "still waiting")
  assert_true(gate.state().outstanding == nil and gate.state().due ~= nil, "the check is due, not sent")
  gate.settings.refill_per_window = GATE.refill_per_window
  context.clock.run_for(2 * GATE.window_seconds)
  assert_equal(gate.waiting(), 0, "the queue empties")
  local checks, last_drift = {}, 0
  for index, call in ipairs(context.engine_calls) do
    if call.name == "checkCommands" then checks[#checks + 1] = index end
    if call.name == "setMasterDrift" then last_drift = index end
  end
  assert_equal(#checks, 1, "one check, never retried while it waited")
  assert_true(checks[1] > last_drift, "behind every command counted before it")
end)

test("a voice whose count differs is sent a start's whole set again, once, with one console line (#1391)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  assert_true(S.voices[1].active, "voice 1 runs")
  context.clear_engine_calls()
  engine.setGrainParam(0, "grainProb", 0.5)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local number = last_check(context)[1]
  context.clear_engine_calls()
  answer(context, number, 0, 1)  -- bucket 1: voice 1
  context.clock.run_for(0.2)
  assert_equal(named(context, "setGrainSource")[1][1], 0, "the source again")
  assert_equal(named(context, "setVoiceType")[1][1], 0, "the type again")
  assert_equal(#named(context, "voiceOn"), 1, "voiceOn (it re-gates, never stacks)")
  assert_equal(gate.repairs(), 1, "one repair counted")
  assert_equal(printed_with(context, "strata: engine check: voice 1"), 1, "one console line")
  assert_true(S.voices[1].active, "the voice runs on")
  -- the next check acknowledges what was repaired
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local checks = named(context, "checkCommands")
  assert_equal(checks[#checks][2], number, "the next check names the answer it acts on")
  -- (re-pinned for #1420: the ack's mask is the argument's low nine bits,
  -- Lua's running voices ride above it)
  assert_equal(checks[#checks][3] % 512, 1, "and the bucket it repaired")
end)

test("a stopped voice whose count differs gets voiceOff and its kept values (#1391)", function()
  local context, S, gate = gate_state()
  if S.voices[4].active then toggle_voice(4) end
  settle_checks(context, S)
  context.clear_engine_calls()
  engine.voiceOff(3)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local number = last_check(context)[1]
  context.clear_engine_calls()
  answer(context, number, 0, 8)  -- bucket 4: voice 4
  context.clock.run_for(0.2)
  assert_equal(named(context, "voiceOff")[1][1], 3, "voiceOff")
  assert_equal(named(context, "setGrainSource")[1][1], 3, "the source")
  assert_true(#named(context, "setGrainParam") > 0, "the kept grain values")
  assert_equal(#named(context, "voiceOn"), 0, "never a start")
  assert_true(not S.voices[4].active, "the voice stays stopped")
end)

test("a repair releases the voice's extra notes through the notes module (#1391)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  S.lib.notes.set_pool(4)
  local function note(key) return {owner = "midi", key = key, pitch = key, velocity = 1, park = true, set_own = function() end} end
  S.lib.notes.play(1, note(60))
  S.lib.notes.play(1, note(64))
  S.lib.notes.play(1, note(67))
  assert_true(S.lib.notes.held(1) >= 2, "two notes held")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local number = last_check(context)[1]
  context.clear_engine_calls()
  answer(context, number, 0, 1)
  context.clock.run_for(0.2)
  local offs = named(context, "noteOff")
  assert_true(#offs >= 1, "the extra notes released")
  for _, args in ipairs(offs) do
    assert_equal(args[1], 0, "voice 1's")
    assert_true(args[2] > 0, "extra slots only")
    assert_equal(args[3], 0, "released, not cut")
  end
  for _, used in ipairs(S.lib.notes.slots(1)) do assert_equal(used.slot, 1, "no extra slot holds a note") end
end)

test("at most two repairs a check; the rest wait for the next check, with one console line (#1391)", function()
  local context, S, gate = gate_state()
  for voice = 1, 4 do if not S.voices[voice].active then toggle_voice(voice) end end
  settle_checks(context, S)
  engine.voiceOff(6)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local number = last_check(context)[1]
  context.clear_engine_calls()
  local before = gate.repairs()
  answer(context, number, 0, 15)  -- voices 1-4
  context.clock.run_for(0.3)
  assert_equal(gate.repairs() - before, 2, "two repairs")
  assert_equal(#named(context, "voiceOn"), 2, "two voices sent again")
  assert_equal(printed_with(context, "the rest at the next check"), 1, "one console line for the rest")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local checks = named(context, "checkCommands")
  assert_equal(checks[#checks][3] % 512, 3, "the next check acknowledges voices 1 and 2 only (the low nine bits, #1420)")
end)

test("a bucket repaired at give_up checks in a row is left, with one console line (#1391)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  local give_up = S.constants.ENGINE_GATE.give_up
  for round = 1, give_up + 1 do
    engine.setGrainParam(0, "grainProb", 0.5)
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
    local checks = named(context, "checkCommands")
    answer(context, checks[#checks][1], 0, 1)
    context.clock.run_for(0.2)
    assert_equal(gate.repairs(), math.min(round, give_up), "round " .. round .. "'s repairs")
  end
  assert_equal(printed_with(context, "strata: engine check: voice 1 still differs"), 1, "one line as it is left")
  -- a check where it no longer differs puts it back in play
  engine.setGrainParam(0, "grainProb", 0.5)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  answer(context, last_check(context)[1], 0, 0)
  engine.setGrainParam(0, "grainProb", 0.5)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  answer(context, last_check(context)[1], 0, 1)
  context.clock.run_for(0.2)
  assert_equal(gate.repairs(), give_up + 1, "repaired again")
end)

test("a slot whose load number the engine took from Lua gets its last load once more (#1391)", function()
  local context, S, gate = gate_state()
  local path = h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
  settle_checks(context, S)
  load_buffer(3, path, 0.5)
  local sent = S.buffers[3].loads_sent
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local number = last_check(context)[1]
  context.clear_engine_calls()
  -- the resend goes through the buffers' entry point, naming the lost load (#1875)
  local reloads, reload_lost = {}, S.lib.buffers.reload_lost
  S.lib.buffers.reload_lost = function(...) reloads[#reloads + 1] = {...}; return reload_lost(...) end
  answer(context, number, 4, 0)  -- slot 3
  context.clock.run_for(0.2)
  assert_equal(#reloads, 1, "one resend through reload_lost")
  assert_equal(reloads[1][1], 3); assert_equal(reloads[1][2], path); assert_equal(reloads[1][3], 0.5)
  assert_equal(reloads[1][4], sent, "naming the lost load's number")
  local loads = named(context, "loadBuffer")
  assert_equal(#loads, 1, "one load")
  assert_equal(loads[1][1], 2, "slot 3's")
  assert_equal(loads[1][2], path, "the same file")
  assert_equal(loads[1][3], 0.5, "from the same start")
  assert_equal(S.buffers[3].loads_sent, sent + 1, "numbered after the one the engine took")
  -- a slot whose last command was a clear is not loaded again
  clear_buffer(5)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local checks = named(context, "checkCommands")
  context.clear_engine_calls()
  answer(context, checks[#checks][1], 16, 0)  -- slot 5
  context.clock.run_for(0.2)
  assert_equal(#named(context, "loadBuffer"), 0, "no load for a cleared slot")
end)

-- #2090: a load whose check shows it never arrived, after which the slot
-- had a later change (a clear, or a stop of the take bound to it) is not
-- sent again over that change: it is settled as never arrived, through
-- the buffers' entry point naming it, with one console line
for _, later in ipairs({"clear", "stop"}) do
  test("a lost load a later " .. later .. " replaced is settled as never arrived, never loaded again (#2090)", function()
    local context, S, gate = gate_state()
    local path = h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
    settle_checks(context, S)
    load_buffer(3, path)
    local sent = S.buffers[3].loads_sent
    if later == "clear" then
      clear_buffer(3)
    else
      record_buffer(3)
      assert_equal(#named(context, "recordBufferAfterLoad"), 1, "the take bound to the load")
      record_buffer(3)   -- K3
    end
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
    local number = last_check(context)[1]
    context.clear_engine_calls()
    local verdicts, load_lost = {}, S.lib.buffers.load_lost
    S.lib.buffers.load_lost = function(...) verdicts[#verdicts + 1] = {...}; return load_lost(...) end
    answer(context, number, 4, 0)  -- slot 3
    context.clock.run_for(0.2)
    assert_equal(#named(context, "loadBuffer"), 0, "never loaded again")
    assert_equal(#verdicts, 1, "one verdict")
    assert_equal(verdicts[1][1], 3); assert_equal(verdicts[1][2], sent, "naming the lost load's number")
    assert_equal(printed_with(context, "buffer 3's load never arrived; a later change replaced it"), 1, "one line")
  end)
end

test("a slot loaded again after the check is not reloaded by the check's answer: its newest load is on its way (#1391)", function()
  local context, S, gate = gate_state()
  local path = h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
  settle_checks(context, S)
  load_buffer(3, path, 0.5)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local number = last_check(context)[1]
  load_buffer(3, path, 0.25)  -- after the check went
  context.clear_engine_calls()
  answer(context, number, 4, 0)  -- slot 3's loads taken from Lua
  context.clock.run_for(0.2)
  assert_equal(#named(context, "loadBuffer"), 0, "no load again")
  assert_equal(printed_with(context, "last load never arrived"), 0, "and no line")
end)

-- #2101: take_unchecked(slot, number) is true while the slot's take of
-- that number waits in the queue or went out in a span no answer has
-- covered; only that slot's take of that number (recordBufferRequest, or a
-- numbered bound record); false once an answer covers it, and while the
-- commands go unchecked or unpaced
test("take_unchecked follows a take queued, on the wire and answered, and nothing else (#2101)", function()
  local context, S, gate = gate_state()
  local per_window = S.constants.ENGINE_GATE.commands_per_window
  settle_checks(context, S)
  mid_window(context, S)
  for _ = 1, per_window do engine.setGrainParam(0, "grainProb", 0.25) end
  engine.recordBufferRequest(1, 4, 1, 0, 0, 0, 0, 0, 0, 7)   -- slot 2's take 7, queued
  assert_true(gate.waiting() > 0, "the take waits")
  assert_true(gate.take_unchecked(2, 7), "a queued take is unchecked")
  assert_true(not gate.take_unchecked(2, 8), "another number")
  assert_true(not gate.take_unchecked(3, 7), "another slot")
  context.clock.run_for(S.constants.ENGINE_GATE.window_seconds)
  assert_equal(gate.waiting(), 0, "on the wire")
  assert_true(gate.take_unchecked(2, 7), "on the wire, no answer yet")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  answer(context, last_check(context)[1], 0, 0)
  assert_true(not gate.take_unchecked(2, 7), "an answer covered it")
  -- a numbered bound record counts, a legacy one (namespace 0) never
  engine.recordBufferAfterLoad(1, 4, 1, 0, 0, 0, 0, 0, 0, 9, 1, 0)
  assert_true(gate.take_unchecked(2, 9), "a numbered bound record")
  engine.recordBufferAfterLoad(1, 4, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0)
  assert_true(not gate.take_unchecked(2, 0), "a legacy bound record (0, 0) carries no number of Lua's")
  -- unchecked, then unpaced: no verdict can come
  gate.settings.checks = false
  assert_true(not gate.take_unchecked(2, 9), "checks off")
  gate.settings.checks = true
  assert_true(gate.take_unchecked(2, 9), "checks on again")
  gate.uninstall()
  assert_true(not gate.take_unchecked(2, 9), "unpaced")
end)

test("a lost buffer command is named on the console, never sent again (#1391)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  engine.recordBuffer(1, 4, 1, 0, 0, 0, 0, 0, 0)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local number = last_check(context)[1]
  context.clear_engine_calls()
  answer(context, number, 0, 256)  -- the buffers' bucket
  context.clock.run_for(0.2)
  assert_equal(printed_with(context, "recordBuffer slot 2"), 1, "the recording named")
  assert_equal(#named(context, "recordBuffer"), 0, "never resent")
end)

test("a check with no answer is asked again, at most check_retries times (#1391)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  context.clear_engine_calls()
  engine.voiceOff(1)
  local gate_constants = S.constants.ENGINE_GATE
  context.clock.run_for(gate_constants.check_seconds + (gate_constants.check_retries + 2) * gate_constants.reply_seconds)
  local checks = named(context, "checkCommands")
  assert_equal(#checks, 1 + gate_constants.check_retries, "the check and its retries")
  assert_true(checks[2][1] ~= checks[1][1], "each with a number of its own")
  assert_equal(printed_with(context, "strata: engine check: no answer"), 1, "then one console line")
end)

test("the global bucket resends the whole global state through each owner's registered resend, named on the console (#1391)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  engine.setFilter(1000, 0.5, 0, 1)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local number = last_check(context)[1]
  context.clear_engine_calls()
  answer(context, number, 0, 128)
  context.clock.run_for(0.2)
  local NUM_LFOS, ROUTES = S.constants.NUM_LFOS, S.constants.ENVELOPES.routes
  local expected = {setFilter = 1, setDelay = 1, setReverb = 1, setMasterDrift = 1, setShimmer = 1, setScale = 1,
    setTuning = 1, setNotePool = 1, stopFastLfo = NUM_LFOS, stopFastEnv = ROUTES, setScatter = 1,
    setSlotGain = S.constants.NUM_BUFFERS, setBypass = 2, setDelayFreeze = 1, setReverbFreeze = 1}
  for name, count in pairs(expected) do
    assert_equal(#named(context, name), count, name .. " sent again")
  end
  assert_true(#named(context, "setTuningTone") >= 1, "the tuning's tones with it")
  assert_equal(#named(context, "clearDelay"), 0, "a one-shot never")
  local names = {}
  for _, record in ipairs(S.registry.engine_resend) do
    if not record.voice then names[#names + 1] = record.name end  -- a voice's own: its repair's
  end
  assert_true(#names >= 11, "every owner registered its resend")
  assert_equal(printed_with(context, "global commands missed; sent again: " .. table.concat(names, ", ")), 1,
    "the console line names each")
  -- the bypasses before the freezes (a bypass ends its effect's freeze first)
  local order = {}
  for index, call in ipairs(context.engine_calls) do
    if call.name == "setBypass" or call.name == "setDelayFreeze" then order[#order + 1] = call.name end
  end
  assert_equal(table.concat(order, " "), "setBypass setBypass setDelayFreeze", "bypasses, then freezes")
end)

-- A global command lost at the socket, end to end: the stub engine loses
-- the first command named lost_name that action sends, the next check
-- finds the global bucket differing, and the repair resends; returns the
-- calls made after the loss
local function lose_global(context, S, lost_name, action)
  context.clock.run_for(2)
  context.clear_engine_calls()
  context.lose_engine_call(lost_name)
  action()
  assert_equal(context.lost_engine_calls[#context.lost_engine_calls].name, lost_name, lost_name .. " was lost")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.3)
  assert_true(printed_with(context, "global commands missed") >= 1, "the check found the global bucket differing")
end

local function last_named(context, name)
  local found = named(context, name)
  return found[#found]
end

test("a lost bypass is resent from its param (#1391)", function()
  local context, S = gate_state(true)
  lose_global(context, S, "setBypass", function() params:set("delay_bypass", 1) end)
  local delay_bypass = nil
  for _, call in ipairs(named(context, "setBypass")) do if call[1] == 0 then delay_bypass = call end end
  assert_true(delay_bypass ~= nil and delay_bypass[2] == 1, "the delay's setBypass(0, 1) again")
end)

test("a lost freeze release is resent from its param, so the delay stops looping (#1391)", function()
  local context, S = gate_state(true)
  params:set("delay_freeze", 1)
  lose_global(context, S, "setDelayFreeze", function() params:set("delay_freeze", 0) end)
  local call = last_named(context, "setDelayFreeze")
  assert_true(call ~= nil and call[1] == 0, "setDelayFreeze(0) again")
end)

test("a lost delay clear is named on the console and never sent again (#1391)", function()
  local context, S = gate_state(true)
  lose_global(context, S, "clearDelay", function() params:set("delay_clear", 1) end)
  assert_equal(#named(context, "clearDelay"), 0, "never resent")
  assert_equal(printed_with(context, "not sent again: clearDelay"), 1, "named")
end)

test("a lost effect, drift or shimmer value is resent from its param (#1391)", function()
  local context, S = gate_state(true)
  lose_global(context, S, "setFilter", function() params:set("filter_freq", 500) end)
  local call = last_named(context, "setFilter")
  assert_true(call ~= nil and math.abs(call[1] - 500) < 1e-6, "setFilter at 500 Hz again")
end)

test("a lost fast LFO stop is resent: an LFO turned off stops in the engine (#1391)", function()
  local context, S = gate_state(true)
  local lfos = S.lib.lfos
  for index, destination in ipairs(S.LFO_DESTINATIONS or local_value("LFO_DESTINATIONS")) do
    if destination.label == "v3 pitch" then S.lib.matrix.set_home(1, lfos.destination_id(index)) end
  end
  params:set("strata_lfo1", 1)
  context.clock.run_for(0.2)
  assert_true(lfos.is_engine_run(1), "LFO 1 runs in the engine")
  lose_global(context, S, "stopFastLfo", function() params:set("strata_lfo1", 0); context.clock.run_for(0.1) end)
  local stops = 0
  for _, call in ipairs(named(context, "stopFastLfo")) do if call[1] == 0 then stops = stops + 1 end end
  assert_true(stops >= 1, "stopFastLfo(0) again")
end)

test("a running fast LFO is resent whole with its phase (#1391)", function()
  local context, S = gate_state(true)
  local lfos = S.lib.lfos
  for index, destination in ipairs(local_value("LFO_DESTINATIONS")) do
    if destination.label == "v3 pitch" then S.lib.matrix.set_home(1, lfos.destination_id(index)) end
  end
  params:set("strata_lfo1", 1)
  lose_global(context, S, "setFastLfo", function() params:set("strata_lfo1_shape", 3); context.clock.run_for(0.1) end)
  local call = last_named(context, "setFastLfo")
  assert_true(call ~= nil and call[1] == 0 and call[4] == 2, "setFastLfo(0, ...) with the new shape again")
  assert_true(last_named(context, "syncFastLfo") ~= nil, "and its phase")
end)

test("a lost scatter change is resent from its params (#1391)", function()
  local context, S = gate_state(true)
  lose_global(context, S, "setScatter", function() params:set("scatter_depth", 40); context.clock.run_for(0.1) end)
  local call = last_named(context, "setScatter")
  assert_true(call ~= nil, "setScatter again")
  assert_equal(call[2], params:get("scatter_rate"), "with the current rate")
end)

test("a lost slot gain is resent for every slot (#1391)", function()
  local context, S = gate_state(true)
  lose_global(context, S, "setSlotGain", function() S.lib.samples.send_gain(3) end)
  local slots = {}
  for _, call in ipairs(named(context, "setSlotGain")) do slots[call[1]] = true end
  assert_true(slots[2], "slot 3's gain again")
end)

test("a tuning that lost one tone is resent whole (#1391)", function()
  local context, S = gate_state(true)
  lose_global(context, S, "setTuningTone", function() S.lib.tuning.send() end)
  assert_true(#named(context, "setTuning") >= 2, "the tuning begun again")
  assert_true(#named(context, "setTuningTone") >= 1, "with its tones")
end)

test("a lost scale or note pool is resent (#1391)", function()
  local context, S = gate_state(true)
  lose_global(context, S, "setScale", function() S.lib.variation.send_scale() end)
  assert_true(last_named(context, "setScale") ~= nil, "setScale again")
  assert_true(last_named(context, "setNotePool") ~= nil, "the pool with the rest")
end)

-- #1391's finding 3: a seven-voice recall and a transition's end, paced.
-- The same scenes run twice: once with the gate open (the order Lua sends
-- in) and once at the gate's own window; the wire's order must be the
-- order sent, the burst must wait in the gate, and all of it must land
-- within the bucket's bound for n commands: the burst at once, then
-- ceil((n - commands_per_window) / refill_per_window) windows, and one
-- more for a burst that began mid-window (re-pinned for the token bucket,
-- #1391's device run; it was ceil(n / commands_per_window + 1) windows)
local function landing_windows(n, gate)
  return math.ceil(math.max(n - gate.commands_per_window, 0) / gate.refill_per_window) + 1
end

-- Scene 2: all seven voices running, voice v on buffer v; scene 1 (the
-- state): all stopped on their synth. Returns context, S
local function seven_voice_scenes(paced)
  local context = load_strata(paced and {paced_engine = true} or nil); finish_startup(context)
  local S = local_value("S")
  S.drift_metro:stop()
  local synth = S.constants.SOURCE_SYNTH
  for v = 1, S.constants.NUM_VOICES do
    params:set("v" .. v .. "_source", synth + v)
    if not S.voices[v].active then toggle_voice(v) end
  end
  capture_scene(2)
  for v = 1, S.constants.NUM_VOICES do
    toggle_voice(v)
    params:set("v" .. v .. "_source", synth)
  end
  capture_scene(1)
  context.clock.run_for(2)
  context.engine_answers_checks = true
  context.clock.run_for(2)
  return context, S
end

-- The calls since index first, checks left out, one line each
local function call_lines(context, first)
  local lines = {}
  for index = first or 1, #context.engine_calls do
    local call = context.engine_calls[index]
    if call.name ~= "checkCommands" then
      local parts = {}
      for k, value in ipairs(call.args) do parts[k] = tostring(value) end
      lines[#lines + 1] = call.name .. "(" .. table.concat(parts, ", ") .. ")"
    end
  end
  return lines
end

local function same_order(sent, wire, label)
  assert_true(#wire >= #sent, label .. ": every command on the wire (" .. #wire .. " of " .. #sent .. ")")
  for index = 1, #sent do
    if sent[index] ~= wire[index] then
      h.fail(label .. ": command " .. index .. " was " .. tostring(wire[index]) .. ", sent as " .. sent[index])
    end
  end
end

test("a seven-voice recall, paced: in recall order, waiting in the gate, landed within its bound (#1391)", function()
  local open_context = seven_voice_scenes(false)
  open_context.clear_engine_calls()
  recall_scene(2, 0)
  local sent = call_lines(open_context)
  local n = #sent
  local context, S = seven_voice_scenes(true)
  local gate = S.constants.ENGINE_GATE
  assert_true(n > 2 * gate.commands_per_window, "a burst of several windows: " .. n .. " commands")
  context.clear_engine_calls()
  recall_scene(2, 0)
  assert_true(S.lib.engine_gate.waiting() > 0, "the recall waits in the gate: " .. S.lib.engine_gate.waiting())
  context.clock.run_for(landing_windows(n, gate) * gate.window_seconds)
  assert_equal(S.lib.engine_gate.waiting(), 0, "all " .. n .. " landed within " .. landing_windows(n, gate) .. " windows")
  same_order(sent, call_lines(context), "the recall")
  for v = 1, S.constants.NUM_VOICES do assert_true(S.voices[v].active, "voice " .. v .. " runs") end
end)

-- Run a transition from scene 1 to scene 2 (1 s) to the step its end
-- lands in; returns the index of the first call that step made
local function to_transition_end(context, S)
  recall_scene(2, 1)
  assert_true(S.scene_transition_active, "a transition runs")
  local step, first = 0.005, nil
  for _ = 1, 400 do
    first = #context.engine_calls + 1
    context.clock.run_for(step)
    if not S.scene_transition_active then return first end
  end
  h.fail("the transition never ended")
end

test("a transition's end, paced: its switches in order, waiting in the gate, landed within their bound (#1391)", function()
  local open_context, open_S = seven_voice_scenes(false)
  local open_first = to_transition_end(open_context, open_S)
  local sent = call_lines(open_context, open_first)
  local n = #sent
  local context, S = seven_voice_scenes(true)
  local gate = S.constants.ENGINE_GATE
  assert_true(n > gate.commands_per_window, "the end's switches are a burst: " .. n .. " commands")
  local first = to_transition_end(context, S)
  assert_true(S.lib.engine_gate.waiting() > 0, "the end waits in the gate: " .. S.lib.engine_gate.waiting())
  context.clock.run_for(landing_windows(n, gate) * gate.window_seconds)
  assert_equal(S.lib.engine_gate.waiting(), 0, "all " .. n .. " landed within " .. landing_windows(n, gate) .. " windows")
  local wire = call_lines(context, first)
  -- the wire from the end's step on holds what waited before it too: find
  -- the end's first command, then the rest in order
  local start
  for index = 1, #wire do if wire[index] == sent[1] then start = index; break end end
  assert_true(start ~= nil, "the end's first command reached the wire")
  local from_start = {}
  for index = start, #wire do from_start[#from_start + 1] = wire[index] end
  same_order(sent, from_start, "the transition's end")
  for v = 1, S.constants.NUM_VOICES do assert_true(S.voices[v].active, "voice " .. v .. " runs") end
end)

-- #1391's review, minor 5: a repaired running voice's voiceOn resets slot
-- 0's expression in the engine, so the own note's goes again
test("a repaired running voice gets its own note's expression again after its voiceOn (#1391)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  assert_true(S.voices[1].active, "voice 1 runs")
  S.lib.notes.play(1, {owner = "midi", key = 60, pitch = 60, velocity = 0.5, set_own = function() end})
  assert_true(S.lib.notes.set_expression(1, 1, {bend = 1.5}), "a bend on the own note")
  context.clock.run_for(0.1)  -- the flush sends it
  settle_checks(context, S)
  engine.setGrainParam(0, "grainProb", 0.5)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local number = last_check(context)[1]
  context.clear_engine_calls()
  answer(context, number, 0, 1)
  context.clock.run_for(0.2)
  local voice_on, expression
  for index, call in ipairs(context.engine_calls) do
    if call.name == "voiceOn" and call.args[1] == 0 then voice_on = index end
    if call.name == "noteExpression" and call.args[1] == 0 and call.args[2] == 0 then expression = index end
  end
  assert_true(voice_on ~= nil, "the repair's voiceOn")
  assert_true(expression ~= nil and expression > voice_on, "the own note's expression after it")
  h.assert_near(context.engine_calls[expression].args[3], 1.5, 1e-9, "with its bend")
end)

-- minor 6: a command counts only once norns' func has sent it
-- #1391's re-review: the window's arithmetic the notes state (engine-gate.md,
-- engine-sync.md, the ENGINE_GATE comment in constants.lua), from the
-- constants, and each place's figures, so neither can drift from the other
test("the hit floor, from the constants: the worst step within a window from it, an ordinary step at once (#1391, X22 round 2)", function()
  local _, S = gate_state(false)
  local C, gate = S.constants, S.constants.ENGINE_GATE
  local worst, ordinary = 102, 40
  local list = S.lib.arp.ARP.max_steps + 1
  assert_equal(gate.hit_floor, worst - gate.refill_per_window, "the floor: the worst step less one window's refill")
  assert_equal(gate.hit_floor, 62)
  -- a worst step that finds the allowance at the floor: 62 at once, the
  -- other 40 at the next window, as from the burst (100, then 2)
  assert_true(worst - gate.hit_floor <= gate.refill_per_window, "the rest of the worst step goes at the next window")
  assert_true(worst - gate.commands_per_window <= gate.refill_per_window, "and from the burst as before")
  assert_equal(gate.hit_floor - ordinary, 22, "an ordinary step goes at once from the floor, 22 to spare")
  -- continuous sends take at most the burst above the floor at once: the
  -- arpeggiator's lists at one LFO step with the allowance at the burst
  local above = gate.commands_per_window - gate.hit_floor
  assert_equal(above, 38, "the burst above the floor")
  local room = math.min(2 * C.ENGINE_BUDGET.messages_per_window, above)
  assert_equal(math.floor(room / list), 4, "four voices' lists at one LFO step, the rest at the next steps")
  local function read(path)
    local file = assert(io.open(path, "r"))
    local text = file:read("*a")
    file:close()
    return text
  end
  for _, path in ipairs({"docs/notes/lua/engine-gate.md", "docs/notes/lua/engine-sync.md"}) do
    local text = read(path)
    for _, figure in ipairs({"hit_floor` (" .. gate.hit_floor .. ")", worst .. " - " .. gate.refill_per_window,
        gate.hit_floor .. " at once", "22 to spare"}) do
      assert_true(text:find(figure, 1, true) ~= nil, path .. " states: " .. figure)
    end
  end
  local constants = read("lib/constants.lua")
  for _, figure in ipairs({"(102 - 40)", "40 - 13", "22 to spare"}) do
    assert_true(constants:find(figure, 1, true) ~= nil, "constants.lua states: " .. figure)
  end
end)

-- #1391's re-review: every cache of what a module last sent to a voice
-- (docs/notes/lua/engine-gate.md, the per-voice resends). Each test loses
-- one command of that cache's, the check flags the voice, and the repair
-- sends the value again. lose_and_repair runs action with the next command
-- named name lost, then the clocks for the check and its repair; it gives
-- the lost call and the calls after the loss
local function lose_and_repair(context, S, gate, name, action)
  context.clear_engine_calls()
  context.lose_engine_call(name)
  local repairs = gate.repairs()
  action()
  local lost = context.lost_engine_calls[#context.lost_engine_calls]
  assert_true(lost ~= nil and lost.name == name, name .. " lost at the socket")
  context.clock.run_for(5)
  assert_true(gate.repairs() > repairs, "the check flagged the voice and repaired it")
  return lost
end
local function sent_after(context, name, matches)
  local found = {}
  for _, call in ipairs(context.engine_calls) do
    if call.name == name and (not matches or matches(call.args)) then found[#found + 1] = call.args end
  end
  return found
end

test("a lost matrix fast offset is sent again by its voice's repair, at the value Lua holds (#1391)", function()
  local context, S, gate = gate_state(true)
  if not S.voices[1].active then S.lib.engine_sync.start_voice(1) end
  context.clock.run_for(3)
  lose_and_repair(context, S, gate, "setFastOffset", function()
    S.lib.engine_sync.send_engine_value("matrix fast 1 0", 0.5)
  end)
  local again = sent_after(context, "setFastOffset", function(args) return args[1] == 0 and args[3] == 0 end)
  assert_equal(#again, 1, "setFastOffset for voice 1's destination 0 again")
  assert_equal(again[1][4], 0.5, "at the value Lua holds")
end)

test("a lost final 0 of a matrix fast offset is sent again: the offset does not stay (#1391)", function()
  local context, S, gate = gate_state(true)
  if not S.voices[1].active then S.lib.engine_sync.start_voice(1) end
  S.lib.engine_sync.send_engine_value("matrix fast 1 3", 0.4)
  context.clock.run_for(3)
  lose_and_repair(context, S, gate, "setFastOffset", function()
    S.lib.engine_sync.send_engine_value("matrix fast 1 3", 0)
  end)
  local again = sent_after(context, "setFastOffset", function(args) return args[1] == 0 and args[3] == 3 end)
  assert_equal(#again, 1, "the 0 again")
  assert_equal(again[1][4], 0, "the offset back to 0")
end)

test("a lost gateSeconds is sent again by its voice's repair (#1391)", function()
  local context, S, gate = gate_state(true)
  params:set("v1_seq_gate", 2)
  if not S.voices[1].active then S.lib.engine_sync.start_voice(1) end
  context.clock.run_for(3)
  local lost = lose_and_repair(context, S, gate, "setGrainParam", function() params:set("v1_seq_gate_length", 3) end)
  assert_equal(lost.args[2], "gateSeconds", "the gate length was the lost command")
  local again = sent_after(context, "setGrainParam", function(args) return args[1] == 0 and args[2] == "gateSeconds" end)
  assert_equal(#again, 1, "gateSeconds again")
  assert_equal(again[1][3], lost.args[3], "at the length Lua holds")
end)

test("a lost voiceMute is sent again by its voice's repair (#1391)", function()
  local context, S, gate = gate_state(true)
  if not S.voices[1].active then S.lib.engine_sync.start_voice(1) end
  context.clock.run_for(3)
  lose_and_repair(context, S, gate, "setGrainParam", function() params:set("v1_mute", 1) end)
  local again = sent_after(context, "setGrainParam", function(args) return args[1] == 0 and args[2] == "voiceMute" end)
  assert_true(#again >= 1 and again[#again][3] == 1, "voiceMute 1 again")
end)

test("a lost own region is sent again by its voice's repair (#1391)", function()
  local context, S, gate = gate_state(true)
  if not S.voices[1].active then S.lib.engine_sync.start_voice(1) end
  context.clock.run_for(3)
  lose_and_repair(context, S, gate, "setGrainParam", function() S.lib.notes.set_own_region(1, {0.25, 0.5}) end)
  local starts = sent_after(context, "setGrainParam", function(args) return args[1] == 0 and args[2] == "regionStart" end)
  assert_true(#starts >= 1 and starts[#starts][3] == 0.25, "regionStart 0.25 again")
end)

-- #1929: the engine restarts a buffer voice's own scan at every
-- regionLength, so a repair resends the own region only when the gate
-- cannot confirm the voice's own scan (own_scan_confirmed: its region and
-- every command that restarts or moves the scan). Voice 1 reads slot 1 (2 s) in
-- the scan mode given, scanning, every check answered with nothing
-- differing (checks answered by hand: repair_by_hand)
local function paced_buffer_voice(mode, before_settle)
  local context, S, gate = gate_state(false)
  load_buffer(1, context.audio_dir .. "loop.wav")
  if S.buffers[1].awaiting_zero then
    context.polls.fire("bufferState", context.polls.buffer_state_value(1, S.buffers[1].loads_sent, 0))
  end
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, S.buffers[1].loads_sent, 2))
  params:set("v1_source", S.constants.SOURCE_SYNTH + 1)
  if not S.voices[1].active then S.lib.engine_sync.start_voice(1) end
  params:set("v1_scan_mode", S.lib.scan.MODE[mode])
  params:set("v1_buf_scan", 0.25)
  if before_settle then before_settle(context, S) end
  context.clock.run_for(1)
  -- The engine answers until the gate has no check outstanding or due: a
  -- check answered while a start is unjudged (negative, #1550) asks for
  -- another, so the clean one may be the second (bounded)
  context.engine_answers_checks = true
  for _ = 1, 8 do
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
    local state = gate.state()
    if not state.outstanding and not state.due then break end
  end
  context.engine_answers_checks = false
  return context, S, gate
end

-- One of voice v's commands lost (lose(): one the caller loses; default
-- a grainProb, which moves no scan), the check that flags it sent and
-- answered by hand: voice v (default 1) differs, and its repair runs inside
-- the answer, with no time passing. Returns voice 1's playhead phase just
-- before the answer; the calls are cleared just before it
local function repair_by_hand(context, S, v, lose)
  v = v or 1
  if lose then
    lose()
  else
    context.lose_engine_call("setGrainParam")
    engine.setGrainParam(v - 1, "grainProb", 0.5)
  end
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.05)
  local number = last_check(context)[1]
  local before = S.lib.playheads.phase(1)
  local repairs = S.lib.engine_gate.repairs()
  context.clear_engine_calls()
  answer(context, number, 0, 2 ^ (v - 1))
  assert_equal(S.lib.engine_gate.repairs(), repairs + 1, "voice " .. v .. " repaired")
  return before
end

local function scan_restarts(context, voice)
  local names = {}
  for _, call in ipairs(context.engine_calls) do
    local restart = call.name == "syncScan" or (call.name == "setGrainParam"
      and (call.args[2] == "regionStart" or call.args[2] == "regionLength" or call.args[2] == "t_scanReset"))
    if restart and call.args[1] == voice - 1 then names[#names + 1] = call.name .. " " .. tostring(call.args[2]) end
  end
  return table.concat(names, ", ")
end

for _, mode in ipairs({"wrap", "bounce", "one_shot"}) do
  test("a repair whose region a clean check confirmed leaves the " .. mode .. " scan going (#1929)", function()
    local context, S, gate = paced_buffer_voice(mode)
    assert_true(gate.own_scan_confirmed(1), "the region pair confirmed")
    local before = repair_by_hand(context, S)
    assert_true(before > 0.01, "the scan has moved: " .. tostring(before))
    assert_equal(scan_restarts(context, 1), "", "no region, no syncScan, no restart")
    assert_true(#named(context, "voiceOn") == 1, "the rest of the repair went")
    assert_true(math.abs(S.lib.playheads.phase(1) - before) < 1e-9, "the playhead goes on from " .. before
      .. ", not " .. tostring(S.lib.playheads.phase(1)))
    context.clock.run_for(0.5)
    assert_true(S.lib.playheads.phase(1) > before, "and moves on")
  end)
end

test("a repair whose region a clean check confirmed leaves a sliced Stretch voice's scan going (#1929)", function()
  local context, S, gate = paced_buffer_voice("one_shot", function(context, S)
    local folder = S.lib.scenes.scene_data_dir
    util.make_dir(folder)
    local file = io.open(folder .. "buf1.peaks", "w")
    file:write("strata-peaks 1\nslot 1\nframes 96000\nrate 48000\ngeneration 1\npeaks " .. string.rep("0.500 ", 64) .. "\n")
    file:close()
    context.clock.run_for(2 / local_value("UI_PAGES").FRAMES_PER_SECOND + 0.001)
    S.lib.samples.set(1, "mode", 2); S.lib.samples.set(1, "count", 4)
    S.lib.slices.make(1)
    params:set("v1_slices", 3)
    params:set("clock_tempo", 90)
    S.lib.samples.set(1, "tempo", 120)
    params:set("v1_follow", 2)  -- stretch
    S.lib.slices.play(1, 2, {owner = "grid", key = "held", velocity = 1})
  end)
  assert_true(S.lib.notes.own_region(1) ~= nil, "a slice's region is the own region")
  assert_true(gate.own_scan_confirmed(1), "confirmed")
  local before = repair_by_hand(context, S)
  assert_equal(scan_restarts(context, 1), "", "no region, no syncScan, no restart")
  assert_true(math.abs(S.lib.playheads.phase(1) - before) < 1e-9, "the playhead goes on")
end)

-- Release mode holds a lifted key's stop back while its one-shot slice
-- plays to its end: with the region confirmed, the repair restarts nothing,
-- so the stop comes at the end of the pass the engine still plays
test("a repair whose region a clean check confirmed keeps a held-back slice's pass: the voice stops at its end (#1929)", function()
  local pass
  local context, S = paced_buffer_voice("one_shot", function(context, S)
    local folder = S.lib.scenes.scene_data_dir
    util.make_dir(folder)
    local file = io.open(folder .. "buf1.peaks", "w")
    file:write("strata-peaks 1\nslot 1\nframes 96000\nrate 48000\ngeneration 1\npeaks " .. string.rep("0.500 ", 64) .. "\n")
    file:close()
    context.clock.run_for(2 / local_value("UI_PAGES").FRAMES_PER_SECOND + 0.001)
    S.lib.samples.set(1, "mode", 2); S.lib.samples.set(1, "count", 4)
    S.lib.slices.make(1)
    params:set("v1_slices", 2)
    params:set("v1_buf_scan", 0.1)
    params:set("midi_note_off", 2)  -- release
    pass = S.lib.scan.pass_seconds(1, 0.25)
    context.midi.send(1, {type = "note_on", note = 36, vel = 100, ch = 1})
    context.midi.send(1, {type = "note_off", note = 36, vel = 0, ch = 1})
  end)
  local played_at = util.time() - 1 - (S.constants.ENGINE_GATE.check_seconds + 0.1)
  assert_true(S.voices[1].active and S.lib.notes.plays_to_end(1), "held back: the slice plays to its end")
  repair_by_hand(context, S)
  assert_equal(scan_restarts(context, 1), "", "the confirmed region is not resent")
  local left = played_at + pass - util.time()
  assert_true(left > 0.5 and S.voices[1].active, "the pass still plays, " .. left .. " s left")
  context.clock.run_for(left + 0.2)
  assert_true(not S.voices[1].active, "the voice stops at the end of the pass the engine plays")
end)

test("a repair resends a region wired after the last clean check, and the scan restarts with it (#1929)", function()
  local context, S, gate = paced_buffer_voice("wrap")
  S.lib.notes.set_own_region(1, {0.25, 0.5})
  assert_true(not gate.own_scan_confirmed(1), "a region no clean check covers")
  local before = repair_by_hand(context, S)
  assert_true(before > 0.01, "the scan has moved")
  assert_equal(scan_restarts(context, 1), "setGrainParam regionStart, setGrainParam regionLength", "the pair again")
  assert_true(S.lib.playheads.phase(1) < 1e-9, "the playhead restarts with the engine's scan")
  settle_checks(context, S)
  assert_true(gate.own_scan_confirmed(1), "confirmed by the next clean check")
end)

test("a repair resends a region still queued in the gate, behind it (#1929)", function()
  local context, S, gate = paced_buffer_voice("wrap")
  local GATE = S.constants.ENGINE_GATE
  context.lose_engine_call("setGrainParam")
  engine.setGrainParam(0, "grainProb", 0.5)
  context.clock.run_for(GATE.check_seconds + 0.05)
  local number = last_check(context)[1]
  gate.settings.refill_per_window = 0
  for _ = 1, 2 * GATE.commands_per_window do engine.setMasterDrift(0.01) end
  assert_true(gate.waiting() > 0, "commands wait")
  S.lib.notes.set_own_region(1, {0.25, 0.5})
  assert_true(not gate.own_scan_confirmed(1), "a queued region is not held")
  context.clear_engine_calls()
  answer(context, number, 0, 1)
  assert_true(S.lib.playheads.phase(1) < 1e-9, "the playhead restarts with the resent region")
  gate.settings.refill_per_window = GATE.refill_per_window
  context.clock.run_for(1)
  assert_equal(gate.waiting(), 0, "drained")
  local lengths = sent_after(context, "setGrainParam", function(args) return args[1] == 0 and args[2] == "regionLength" end)
  assert_equal(#lengths, 2, "the queued one, then the repair's")
end)

test("a stopped voice's repair sends its region as before, confirmed or not (#1929)", function()
  local context, S, gate = paced_buffer_voice("wrap")
  if not S.voices[3].active then toggle_voice(3) end  -- a start sends its region
  toggle_voice(3)
  context.clock.run_for(0.1)
  settle_checks(context, S)
  assert_true(gate.own_scan_confirmed(3), "voice 3's region confirmed")
  repair_by_hand(context, S, 3)
  assert_equal(scan_restarts(context, 3), "setGrainParam regionStart, setGrainParam regionLength", "its kept values, the region with them")
  assert_true(S.lib.notes.repair_resent_region(3), "and the notes say the region went again")
end)

-- #1929, fix round 1: a lost command that restarts or moves the engine's
-- own scan leaves the engine's scan and Lua's playhead apart, and the
-- skipped region resend no longer realigns them. The repair resends the
-- region (both sides restart together) unless every such command the voice
-- sent is confirmed. REGION_PAIR: what the resend sends
local REGION_PAIR = "setGrainParam regionStart, setGrainParam regionLength"

local function assert_restarted_together(context, S, before, lost_name)
  local lost = context.lost_engine_calls[#context.lost_engine_calls]
  assert_equal(lost and (lost.name == "setGrainParam" and lost.args[2] or lost.name), lost_name, "the lost command")
  assert_true(before > 0.01, "the playhead has moved since: " .. tostring(before))
  assert_equal(scan_restarts(context, 1), REGION_PAIR, "the region again: the engine's scan restarts")
  assert_true(S.lib.playheads.phase(1) < 1e-9, "and the playhead with it, not " .. tostring(S.lib.playheads.phase(1)))
end

test("a repair after a lost scan restart (a jump's t_scanReset) resends the region: both restart together (#1929)", function()
  local context, S = paced_buffer_voice("wrap")
  local before = repair_by_hand(context, S, 1, function()
    context.lose_engine_call("setGrainParam")
    S.lib.positions.restart_scan(1)
  end)
  assert_restarted_together(context, S, before, "t_scanReset")
end)

test("a repair after a lost source switch resends the region: both restart together (#1929)", function()
  local context, S = paced_buffer_voice("wrap", function(context, S)
    load_buffer(2, context.audio_dir .. "loop.wav")
    if S.buffers[2].awaiting_zero then
      context.polls.fire("bufferState", context.polls.buffer_state_value(2, S.buffers[2].loads_sent, 0))
    end
    context.polls.fire("bufferState", context.polls.buffer_state_value(2, S.buffers[2].loads_sent, 2))
  end)
  local before = repair_by_hand(context, S, 1, function()
    context.lose_engine_call("setGrainSource")
    params:set("v1_source", S.constants.SOURCE_SYNTH + 2)
  end)
  assert_restarted_together(context, S, before, "setGrainSource")
end)

test("a repair after a lost retrigger on a one-shot voice resends the region: both restart together (#1929)", function()
  local context, S = paced_buffer_voice("one_shot")
  local before = repair_by_hand(context, S, 1, function()
    context.lose_engine_call("retrigger")
    S.lib.engine_sync.retrigger(1, 1, "action")
  end)
  assert_restarted_together(context, S, before, "retrigger")
end)

test("a repair after a lost syncScan resends the region: both restart together (#1929)", function()
  local context, S = paced_buffer_voice("wrap")
  local before = repair_by_hand(context, S, 1, function()
    context.lose_engine_call("syncScan")
    engine.syncScan(0, 0.5)
  end)
  assert_restarted_together(context, S, before, "syncScan")
end)

test("a repair after a lost voiceOn resends the region: both restart together (#1929)", function()
  local context, S = paced_buffer_voice("wrap")
  toggle_voice(1)
  context.clock.run_for(0.1)
  settle_checks(context, S)
  local before = repair_by_hand(context, S, 1, function()
    context.lose_engine_call("voiceOn")
    toggle_voice(1)
  end)
  assert_restarted_together(context, S, before, "voiceOn")
end)

-- The controls the scan's phase runs on (its speed, span and mode): one
-- lost, the engine's phase drifts from Lua's until the repair's value lands
for _, case in ipairs({{"bufScan", 0.5}, {"freeze", 1}, {"scanHold", 1}, {"scrubRate", 0.2},
    {"loopStart", 0.1}, {"loopLength", 0.5}, {"scanMode", 1}, {"regionStart", 0.3}}) do
  local key, value = case[1], case[2]
  test("a repair after a lost " .. key .. " (the scan's phase runs on it) resends the region: both restart together (#1929)", function()
    local context, S = paced_buffer_voice("wrap")
    local before = repair_by_hand(context, S, 1, function()
      context.lose_engine_call("setGrainParam")
      engine.setGrainParam(0, key, value)
    end)
    assert_restarted_together(context, S, before, key)
  end)
end

-- A check answered while a start is unjudged (negative, #1550): its counts
-- agree, but the engine may yet drop that start's synths, and the
-- repair's voiceOn would then start a new grain synth at 0. So it
-- confirms no scan: the clean answer that follows does
test("a check answered while a start is unjudged confirms no scan: a repair after the engine drops the start resends the region (#1929)", function()
  local context, S, gate = paced_buffer_voice("wrap")
  toggle_voice(1)
  toggle_voice(1)  -- a new start
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.05)
  context.polls.fire("commandCheck", -(last_check(context)[1] * 131072))  -- counts agree, a start unjudged
  assert_true(not gate.own_scan_confirmed(1), "a pending answer confirms no scan")
  -- the engine judges the start failed: its next answer has voice 1 differ
  context.clock.run_for(0.5)
  local before = repair_by_hand(context, S, 1, function() end)
  assert_true(before > 0.01, "the playhead has moved since the start: " .. tostring(before))
  assert_equal(scan_restarts(context, 1), REGION_PAIR, "the region again: the engine's new grain synth and Lua restart together")
  assert_true(S.lib.playheads.phase(1) < 1e-9, "the playhead restarts")
end)

test("a pending answer, then a clean one, confirms the scan: the next repair leaves the region alone (#1929)", function()
  local context, S, gate = paced_buffer_voice("wrap")
  toggle_voice(1)
  toggle_voice(1)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.05)
  context.polls.fire("commandCheck", -(last_check(context)[1] * 131072))
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.05)
  answer(context, last_check(context)[1], 0, 0)
  assert_true(gate.own_scan_confirmed(1), "the clean answer confirms what the pending one covered")
  local before = repair_by_hand(context, S)
  assert_equal(scan_restarts(context, 1), "", "no region, no restart")
  assert_true(math.abs(S.lib.playheads.phase(1) - before) < 1e-9, "the playhead goes on")
end)

test("a retrigger on a wrap voice moves no scan: a repair with one in its span leaves the confirmed region alone (#1929)", function()
  local context, S = paced_buffer_voice("wrap")
  local before = repair_by_hand(context, S, 1, function()
    S.lib.engine_sync.retrigger(1, 1, "action")
    context.lose_engine_call("setGrainParam")
    engine.setGrainParam(0, "grainProb", 0.5)
  end)
  assert_equal(scan_restarts(context, 1), "", "no region, no restart")
  assert_true(math.abs(S.lib.playheads.phase(1) - before) < 1e-9, "the playhead goes on")
end)

test("a repair that resent the region settles what was lost: a later repair leaves the region alone (#1929)", function()
  local context, S = paced_buffer_voice("wrap")
  repair_by_hand(context, S, 1, function()
    context.lose_engine_call("syncScan")
    engine.syncScan(0, 0.5)
  end)
  assert_equal(scan_restarts(context, 1), REGION_PAIR, "the first repair resends the region")
  context.clock.run_for(0.5)
  settle_checks(context, S)
  local before = repair_by_hand(context, S)
  assert_equal(scan_restarts(context, 1), "", "the second, after clean checks, restarts nothing")
  assert_true(math.abs(S.lib.playheads.phase(1) - before) < 1e-9, "the playhead goes on")
end)

-- #2018: a bucket given up on (GATE.give_up repairs in a row, then a
-- differing answer acknowledged without one) moves its acknowledgment mark
-- to the check's total: the engine restarts its count there, so a later
-- clean answer proves only what went to the wire after it. A syncScan
-- wired before the give-up stays unconfirmed (own_scan_confirmed false)
-- though the region sent after it is held, until the voice's start sends
-- everything again
test("a clean answer after a give-up confirms only what was wired after it (#2018)", function()
  local context, S, gate = paced_buffer_voice("wrap")
  local GATE = S.constants.ENGINE_GATE
  local function check_answered(differ)
    context.clock.run_for(GATE.check_seconds + 0.05)
    answer(context, last_check(context)[1], 0, differ)
    context.clock.run_for(0.05)
  end
  for _ = 1, GATE.give_up do
    context.lose_engine_call("setGrainParam")
    engine.setGrainParam(0, "grainProb", 0.5)
    check_answered(1)
  end
  local repairs = gate.repairs()
  engine.syncScan(0, 0.5)
  check_answered(1)
  assert_equal(gate.repairs(), repairs, "given up: no repair")
  S.lib.notes.set_own_region(1, {0.25, 0.5})
  check_answered(0)
  assert_true(not gate.own_scan_confirmed(1), "what was wired before the give-up (the syncScan, the last repair's resends) is not confirmed")
  -- the voice stopped and started: everything sent again (the last
  -- repair's resends, its start and source were wired before the give-up
  -- too), then the syncScan
  toggle_voice(1); toggle_voice(1)
  engine.syncScan(0, 0.5)
  context.clock.run_for(1)
  check_answered(0)
  assert_true(gate.own_scan_confirmed(1), "everything wired after the give-up is confirmed")
end)

test("a lost arpeggio list is sent again by its voice's repair (#1391)", function()
  local context, S, gate = gate_state(true)
  if not S.voices[1].active then S.lib.engine_sync.start_voice(1) end
  context.clock.run_for(3)
  local up = 0
  for index, option in ipairs(params:lookup_param("v1_arp").options) do if option == "up" then up = index end end
  lose_and_repair(context, S, gate, "setGrainParam", function() params:set("v1_arp", up) end)
  local counts = sent_after(context, "setGrainParam", function(args) return args[1] == 0 and args[2] == "intervalCount" end)
  assert_true(#counts >= 1, "the list (interval1..8, intervalCount) again")
  local ons = sent_after(context, "setGrainParam", function(args) return args[1] == 0 and args[2] == "arpOn" end)
  assert_true(#ons >= 1 and ons[#ons][3] == 1, "arpOn 1 again")
end)

-- An extra slot's region is sent at a note's start, and only when it differs
-- from the one the slot last had: a lost noteRegion was recorded as sent,
-- so the repair (which releases the extras) forgets the slots' regions and
-- the next note in that slot with the same region sends it again
test("a lost extra slot's noteRegion is sent again with that slot's next note after the repair (#1391)", function()
  local context, S, gate = gate_state(true)
  if not S.voices[1].active then S.lib.engine_sync.start_voice(1) end
  params:set("v1_note_cap", 2)  -- one extra slot: each note below takes it
  local function note(key, region)
    return {owner = "midi", key = key, pitch = 64, velocity = 0.5, park = true, region = region,
      set_own = function() end}
  end
  S.lib.notes.play(1, note(1))
  context.clock.run_for(3)
  local lost = lose_and_repair(context, S, gate, "noteRegion", function()
    assert_equal(S.lib.notes.play(1, note(2, {0.25, 0.5})), 2, "the extra note takes slot 2")
  end)
  assert_equal(lost.args[2], 1, "slot 2's region was lost")
  assert_equal(S.lib.notes.find(1, "midi", 2), nil, "the repair released the extra note")
  context.clear_engine_calls()
  assert_equal(S.lib.notes.play(1, note(3, {0.25, 0.5})), 2, "the next note takes slot 2 again")
  local regions = sent_after(context, "noteRegion", function(args) return args[1] == 0 and args[2] == 1 end)
  assert_equal(#regions, 1, "its noteRegion is sent, though equal to the one lost")
  assert_equal(regions[1][3], 0.25, "the region's start")
  assert_equal(regions[1][4], 0.5, "the region's length")
end)

test("a lost bend is sent again by its voice's repair (#1391)", function()
  local context, S, gate = gate_state(true)
  if not S.voices[1].active then S.lib.engine_sync.start_voice(1) end
  context.clock.run_for(3)
  lose_and_repair(context, S, gate, "setVoiceParam", function() midi_set_bend(1, 1.5) end)
  local bends = sent_after(context, "setVoiceParam", function(args) return args[1] == 0 and args[2] == "bend" end)
  assert_true(#bends >= 1 and bends[#bends][3] == 1.5, "bend 1.5 again")
end)

test("a lost param value is sent again by its voice's repair, though Lua recorded it as sent (#1391)", function()
  local context, S, gate = gate_state(true)
  if not S.voices[1].active then S.lib.engine_sync.start_voice(1) end
  context.clock.run_for(3)
  local lost = lose_and_repair(context, S, gate, "setGrainParam", function() params:set("v1_grain_size", 0.3) end)
  assert_equal(lost.args[2], "grainSize", "the grain size was the lost command")
  local sizes = sent_after(context, "setGrainParam", function(args) return args[1] == 0 and args[2] == "grainSize" end)
  assert_true(#sizes >= 1 and sizes[#sizes][3] == lost.args[3], "grainSize again at its value")
end)

test("a command whose norns func raises counts nothing, at once or queued, and a queued one is printed with its name and a traceback (#1391)", function()
  local context, S, gate = gate_state(true)
  settle_checks(context, S)
  local before = gate.counts()
  assert_true(not pcall(engine.setGrainParam, 0, "grainProb", nil), "norns' func raises on a nil")
  assert_equal(gate.counts()[1], before[1], "the raising command counted nothing")
  -- queued: a window's worth first, then the raising one waits
  for _ = 1, S.constants.ENGINE_GATE.commands_per_window do engine.setMasterDrift(0.01) end
  engine.setGrainParam(0, "grainProb", nil)
  assert_true(gate.waiting() > 0, "it waits")
  before = gate.counts()
  context.clock.run_for(0.1)
  assert_equal(gate.counts()[1], before[1], "queued, it counted nothing either")
  assert_equal(printed_with(context, "stack traceback"), 1, "with a traceback")
  h.claim_script_errors(context, 1, "strata: engine gate: queued setGrainParam failed: ", "must be a number")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.5)
  assert_equal(printed_with(context, "strata: engine check: voice 1"), 0, "and no repair follows")
end)

-- minor 7: the cleanup step that puts norns' funcs back runs after every
-- step that sends, and the steps are written in their order
test("the gate's cleanup step runs after the last step that sends, and CLEANUP_ORDER is written in order (#1391)", function()
  local S = select(2, gate_state())
  local order = S.constants.CLEANUP_ORDER
  assert_true(order.engine_gate > order.voices_off, "after the voices' voiceOff")
  assert_true(order.engine_gate > order.modal_owners, "after the modal owners close")
  local text = assert(io.open(h.repo_root .. "/lib/constants.lua")):read("*a")
  local block = text:match("local CLEANUP_ORDER = (%b{})")
  local last = -math.huge
  for name, number in block:gmatch("\n%s*([%w_]+)%s*=%s*(%d+)") do
    assert_true(tonumber(number) > last, name .. " (" .. number .. ") is written after a lower step")
    last = tonumber(number)
  end
end)

-- minor 9: a queue past queue_warning gets one console line, and another
-- once it has emptied and grows past it again
test("a queue past its warning bound gets one console line, again after it empties (#1391)", function()
  local context, S, gate = gate_state(true)
  local bound = S.constants.ENGINE_GATE.queue_warning
  assert_true(type(bound) == "number" and bound > S.constants.ENGINE_GATE.commands_per_window, "a named bound")
  for _ = 1, bound + S.constants.ENGINE_GATE.commands_per_window + 1 do engine.setMasterDrift(0.01) end
  assert_equal(printed_with(context, "strata: engine gate: " .. bound .. " commands wait"), 1, "one line")
  context.clock.run_for(1)
  assert_equal(gate.waiting(), 0, "drained")
  for _ = 1, bound + S.constants.ENGINE_GATE.commands_per_window + 1 do engine.setMasterDrift(0.01) end
  assert_equal(printed_with(context, "strata: engine gate: " .. bound .. " commands wait"), 2, "again")
  context.clock.run_for(1)
end)

-- The device rig's two settings (the notes' "On a device"): the window's
-- size and whether checks run, fields of S.lib.engine_gate set at run time
test("the window's size and the checks are settable at run time (#1391)", function()
  local context, S, gate = gate_state(true)
  settle_checks(context, S)
  assert_equal(gate.settings.commands_per_window, S.constants.ENGINE_GATE.commands_per_window, "from the constant")
  assert_equal(gate.settings.refill_per_window, S.constants.ENGINE_GATE.refill_per_window, "the refill from its constant")
  gate.settings.commands_per_window = 10
  for _ = 1, 25 do engine.setMasterDrift(0.01) end
  assert_equal(gate.waiting(), 15, "ten a window")
  context.clock.run_for(0.2)
  -- the refill set at run time: a burst of 10, then 3 a window
  gate.settings.refill_per_window = 3
  context.clock.run_for(1)
  mid_window(context, S)
  context.clear_engine_calls()
  for _ = 1, 25 do engine.setMasterDrift(0.01) end
  assert_equal(#context.engine_calls, 10, "the burst at once")
  context.clock.run_for(S.constants.ENGINE_GATE.window_seconds)
  assert_equal(#context.engine_calls, 13, "then 3 a window")
  context.clock.run_for(1)
  gate.settings.refill_per_window = S.constants.ENGINE_GATE.refill_per_window
  gate.settings.commands_per_window = S.constants.ENGINE_GATE.commands_per_window
  gate.settings.checks = false
  context.clear_engine_calls()
  engine.setMasterDrift(0.01)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds * 3)
  assert_equal(#named(context, "checkCommands"), 0, "no check while they are off")
  gate.settings.checks = true
  engine.setMasterDrift(0.01)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  assert_true(#named(context, "checkCommands") >= 1, "checks again once on")
end)

-- #1870 (On a device): with checks off, a check waiting for its answer is
-- dropped at the check clock's next wake, so checks resume once the rig
-- turns them on again, whether or not the old answer ever arrives
test("a check outstanding when checks go off is dropped, and checks resume when they come back on (#1870)", function()
  local context, S, gate = gate_state()
  local GATE = S.constants.ENGINE_GATE
  settle_checks(context, S)
  context.clear_engine_calls()
  engine.setMasterDrift(0.01)
  context.clock.run_for(GATE.check_seconds + 0.05)
  assert_equal(#named(context, "checkCommands"), 1, "a check sent, never answered")
  assert_true(gate.state().outstanding ~= nil, "outstanding")
  gate.settings.checks = false
  context.clock.run_for(GATE.reply_seconds + 0.05)
  assert_true(gate.state().outstanding == nil, "dropped at the clock's next wake")
  gate.settings.checks = true
  engine.setMasterDrift(0.01)
  context.clock.run_for(GATE.check_seconds + 0.05)
  assert_equal(#named(context, "checkCommands"), 2, "a new check")
end)

-- minor 17: the stub engine's checkCommands (test/norns_stubs.lua) runs the
-- vectors the engine check's structure area runs against the engine
-- (test/command_check_vectors.txt), so the copy cannot drift from it
test("the stub's checkCommands answers the shared check vectors as the engine does (#1391)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  -- every voice stopped, as the engine check stops them before its steps
  -- (the steps' running bits are Lua's view against engine voices stopped)
  for v = 1, S.constants.NUM_VOICES do if S.voices[v].active then toggle_voice(v) end end
  local area = context.engine_commands_area
  local modulus = S.constants.ENGINE_GATE.count_modulus
  local taken, loads = {}, {}
  for bucket = 0, S.constants.NUM_VOICES + 1 do taken[bucket] = area.taken[bucket] end
  for slot = 0, S.constants.NUM_BUFFERS - 1 do loads[slot] = area.loads[slot] end
  local steps = h.command_check_vectors()
  assert_true(#steps >= 8, "the vectors: " .. #steps .. " steps")
  for index, step in ipairs(steps) do
    local args = {step.number, step.ack, step.mask}
    for bucket = 0, S.constants.NUM_VOICES + 1 do args[#args + 1] = (taken[bucket] + step.counts[bucket + 1]) % modulus end
    for slot = 0, S.constants.NUM_BUFFERS - 1 do args[#args + 1] = (loads[slot] + step.loads[slot + 1]) % modulus end
    engine.checkCommands((table.unpack or unpack)(args))
    local wanted = step.number % (S.constants.ENGINE_GATE.check_numbers + 1) * 2 ^ 17 + step.slots * 2 ^ 9 + step.buckets
    assert_equal(area.answer, wanted, "step " .. index .. " (" .. step.text .. ")")
  end
end)

-- #1420: the check compares whether each voice runs, too. Lua's view (each
-- voice's active) rides the mask argument's bits 9 to 15 (above the nine
-- buckets' ack bits), so checkCommands keeps its signature and its answer
-- its 24 bits; the engine sets a voice's differ bit when the voice runs
-- there otherwise (lib/engine/StrataCommands.sc, voiceRunDiffers)
test("a check carries Lua's running voices in its mask's bits 9 to 15 (#1420)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  for v = 1, S.constants.NUM_VOICES do
    local wanted = v == 1 or v == 3 or v == 7
    if S.voices[v].active ~= wanted then toggle_voice(v) end
  end
  engine.setGrainParam(1, "grainProb", 0.5)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local mask = last_check(context)[3]
  assert_equal(math.floor(mask / 512), 1 + 4 + 64, "voices 1, 3 and 7 run")
  assert_equal(mask % 512, 0, "the ack's mask below them, untouched")
end)

test("a check number skips a still outstanding acknowledgment on wrap (#1639)", function()
  local context, S = gate_state()
  settle_checks(context, S)
  local timing = S.constants.ENGINE_GATE
  -- A short cycle reaches wrap with the same schedule of unanswered checks.
  timing.check_numbers = 4
  context.clear_engine_calls()
  for _ = 1, 3 do
    engine.setMasterDrift(0.25)
    context.clock.run_for(timing.check_seconds + (timing.check_retries + 1) * timing.reply_seconds + 0.1)
  end
  local checks = named(context, "checkCommands")
  assert_true(#checks > timing.check_numbers, "passed through a complete cycle")
  for _, args in ipairs(checks) do
    assert_true(args[1] ~= args[2], "a new reply must be distinguishable from its old ack " .. args[2])
  end
end)

test("a lost load survives a lost check answer until it is reloaded or superseded (#1551)", function()
  local path = h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
  for _, next_command in ipairs({"none", "load", "clear", "record"}) do
    local context, S = gate_state(true)
    context.clock.run_for(4)
    context.clear_engine_calls()
    context.lose_engine_call("loadBuffer")
    context.engine_answers_checks = false
    load_buffer(4, path)
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
    assert_equal(math.floor(context.engine_commands_area.answer / 512) % 256, 8, "first answer reported slot four")
    if next_command == "load" then
      load_buffer(4, path, 0.25)
    elseif next_command == "clear" then
      engine.clearBuffer(3)
    elseif next_command == "record" then
      engine.recordBuffer(3, 1, 1, 0, 0, 0, 0, 0, 0)
    end
    context.engine_answers_checks = true
    context.clock.run_for(6)
    local received = named(context, "loadBuffer")
    local expected = (next_command == "none" or next_command == "load") and 1 or 0
    assert_equal(#received, expected, next_command .. ": exactly the intended load reached the engine")
    if next_command == "load" then assert_equal(received[1][3], 0.25, "the later load wins") end
  end
end)

-- A delayed first answer and a lost first check are different: in the
-- second case the receiver first learns about the missing file after the take.
test("a checked take supersedes only the selected file the receiver accepted it over (#1702)", function()
  local path = h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
  for _, lost_check in ipairs({false, true}) do
    for _, numbered in ipairs({false, true}) do
      for _, case in ipairs({
        {seconds = 0.49 / 48000, rate = 48000, reload = true},
        {seconds = 0.5 / 48000, rate = 48000, reload = true},
        {seconds = 0.51 / 48000, rate = 44100, reload = true},
        {seconds = 0.51 / 48000, rate = 48000, reload = false},
        {seconds = 1, loss = "take", reload = true},
        {seconds = 1, loss = "sibling", reload = false},
      }) do
        local drop = false
        local c, S, gate = gate_state(true, function(ctx)
          local entry = engine.commands.checkCommands
          local send = entry.func
          entry.func = function(...)
            if drop then drop = false; return end
            return send(...)
          end
          ctx.engine_sample_rate = case.rate or 48000
        end)
        c.clock.run_for(4)
        c.clear_engine_calls()
        c.engine_answers_checks = false
        c.lose_engine_call("loadBuffer")
        load_buffer(4, path, 0.05)
        drop = lost_check
        c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
        if case.loss == "take" then c.lose_engine_call("recordBufferAfterLoad") end
        if case.loss == "sibling" then c.lose_engine_call("analyzeBuffer") end
        if numbered then engine.analyzeBuffer(0) end
        local name = numbered and "recordBufferRequest" or "recordBuffer"
        if numbered then engine.recordBufferRequest(3, case.seconds, 1, 0, 0, 0, 0, 0, 0, 7)
        else engine.recordBuffer(3, case.seconds, 1, 0, 0, 0, 0, 0, 0) end
        if not numbered then engine.analyzeBuffer(0) end
        local sent = named(c, "recordBufferAfterLoad")
        if case.loss == "take" then
          assert_equal(c.lost_engine_calls[#c.lost_engine_calls].name, "recordBufferAfterLoad", name .. " was lost")
        else
          assert_equal(#sent, 1, name .. " carried the earlier selection")
          assert_equal(sent[1][10], numbered and 7 or 0, "same caller request")
          assert_equal(sent[1][11], numbered and 1 or 0, "original recording namespace")
          assert_equal(sent[1][12], 1, "the lost file count")
        end
        c.engine_answers_checks = true
        c.clock.run_for(6)
        engine.analyzeBuffer(0) -- carry the final acknowledgement even when no repair was due
        c.clock.run_for(2)
        local loaded = named(c, "loadBuffer")
        assert_equal(#loaded, case.reload and 1 or 0, "only a rejected or lost take permits the file")
        if case.reload then assert_equal(loaded[1][2], path); assert_equal(loaded[1][3], 0.05) end
        assert_true(not c.engine_commands_area.pending_slots[3], "the receiver settled the slot")
        assert_equal(c.engine_commands_area.answer % 131072, 0, "latest matching reply settled the buckets too")
        assert_equal(gate.state().check, false, "idle when settled")
      end
    end
  end
end)

test("an older positive slot answer waits for the queued take before acknowledging any repair (#1702)", function()
  local c, S, gate = gate_state(true)
  c.clock.run_for(4); c.clear_engine_calls()
  local path = h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
  c.engine_answers_checks = false
  c.lose_engine_call("loadBuffer")
  load_buffer(4, path)
  c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local first = last_check(c)
  local old = c.engine_commands_area.answer
  for _ = 1, S.constants.ENGINE_GATE.commands_per_window + 1 do engine.retrigger(0, 1) end
  engine.recordBufferRequest(3, 0, 1, 0, 0, 0, 0, 0, 0, 7)
  c.polls.fire("commandCheck", old)
  c.polls.fire("commandCheck", old)
  assert_equal(#named(c, "loadBuffer"), 0, "no replay across the waiting take")
  c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.2)
  local after = last_check(c)
  assert_true(after[1] ~= first[1] and after[2] ~= first[1], "the stale slot was never acknowledged")
  c.polls.fire("commandCheck", old)
  assert_equal(gate.state().outstanding, after[1], "repeat cannot settle the newer check")
  c.polls.fire("commandCheck", c.engine_commands_area.answer)
  assert_equal(#named(c, "loadBuffer"), 1, "the covered rejection releases the file")
  c.engine_answers_checks = true; c.clock.run_for(3)
  assert_equal(last_check(c)[2], after[1], "the covering response was acknowledged")
end)

test("a queued bound start that raises leaves its receiver-owned file decision and other slot live (#1702)", function()
  local path = h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
  for _, prior in ipairs({"none", "accepted", "rejected"}) do
    local c, S, gate = gate_state(true)
    c.clock.run_for(4); c.clear_engine_calls()
    c.engine_answers_checks = false
    c.lose_engine_call("loadBuffer"); load_buffer(4, path, 0.04)
    c.lose_engine_call("loadBuffer"); load_buffer(5, path, 0.05)
    c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
    local stale = c.engine_commands_area.answer
    for _ = 1, S.constants.ENGINE_GATE.commands_per_window + 1 do engine.retrigger(0, 1) end
    if prior ~= "none" then
      engine.recordBufferRequest(3, prior == "accepted" and 1 or 0, 1, 0, 0, 0, 0, 0, 0, 7)
    end
    engine.recordBufferRequest(3, 1, nil, 0, 0, 0, 0, 0, 0, 7)
    c.clock.run_for(0.1)
    h.claim_script_errors(c, 1, "strata: engine gate: queued recordBufferAfterLoad failed: ", "must be a number")
    assert_equal(gate.waiting(), 0, "both recording submissions drained")
    assert_equal(#named(c, "recordBufferAfterLoad"), prior == "none" and 0 or 1,
      "only the valid predecessor reached the receiver")
    c.polls.fire("commandCheck", stale)
    c.engine_answers_checks = true
    c.clock.run_for(7)
    local recovered = {}
    for _, args in ipairs(named(c, "loadBuffer")) do recovered[#recovered + 1] = args[3] end
    assert_equal(#recovered, prior == "accepted" and 1 or 2, "exactly the files still owed")
    assert_equal(recovered[#recovered], 0.05, "the other slot was repaired")
    if prior ~= "accepted" then assert_equal(recovered[1], 0.04) end
    assert_equal(gate.state().check, false, "a dequeued exception cannot keep the gate active")
    assert_equal(c.engine_commands_area.answer % 131072, 0, "all local and remote evidence settled")
  end
end)

test("checks switched off leave recording on the original command (#1702)", function()
  local c, S, gate = gate_state(true)
  c.clock.run_for(4); c.clear_engine_calls()
  gate.settings.checks = false
  load_buffer(4, h.test_dir .. "/fixtures/factory_tool/audio/tone.wav")
  engine.recordBufferRequest(3, 1, 1, 0, 0, 0, 0, 0, 0, 7)
  assert_equal(#named(c, "recordBufferRequest"), 1, "the disabled transport uses the player's request")
  assert_equal(#named(c, "recordBufferAfterLoad"), 0)
end)

test("a bound start protects an accepted predecessor and yields to the next file or clear (#1702)", function()
  local path = h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
  for _, newer in ipairs({"none", "load", "lost load", "clear"}) do
    local c, S, gate = gate_state(true)
    c.clock.run_for(4); c.clear_engine_calls()
    c.engine_answers_checks = false; c.lose_engine_call("loadBuffer")
    load_buffer(4, path, 0.03)
    engine.recordBufferRequest(3, 1, 1, 0, 0, 0, 0, 0, 0, 7)
    engine.recordBufferRequest(3, 0, 1, 0, 0, 0, 0, 0, 0, 7)
    if newer == "clear" then clear_buffer(4)
    elseif newer ~= "none" then
      if newer == "lost load" then c.lose_engine_call("loadBuffer") end
      load_buffer(4, path, 0.08)
    end
    c.engine_answers_checks = true; c.clock.run_for(6)
    local loads = named(c, "loadBuffer")
    if newer == "load" or newer == "lost load" then
      assert_true(#loads > 0, "newest file is available")
      for _, args in ipairs(loads) do assert_equal(args[3], 0.08, "only the newer offset") end
    else assert_equal(#loads, 0, "the accepted take or clear superseded the file") end
    assert_equal(gate.state().check, false)
  end
end)

test("a replaced bound recording entry is never used by the installed gate (#1702)", function()
  local c = gate_state(true)
  c.clock.run_for(4); c.clear_engine_calls()
  load_buffer(4, h.test_dir .. "/fixtures/factory_tool/audio/tone.wav")
  engine.commands.recordBufferAfterLoad = {fmt = "ifffififfiii", func = function() error("replacement called") end}
  engine.recordBufferRequest(3, 1, 1, 0, 0, 0, 0, 0, 0, 7)
  assert_equal(#named(c, "recordBufferRequest"), 1)
end)

test("older engines use the public record commands and preserve a newer take on ambiguity (#1702)", function()
  for _, capability in ipairs({"absent", "wrong format", "missing format"}) do
    local c, S = gate_state(true, function()
      if capability == "absent" then engine.commands.recordBufferAfterLoad = nil
      elseif engine.commands.recordBufferAfterLoad then
        engine.commands.recordBufferAfterLoad.fmt = capability == "wrong format" and "i" or nil
      end
    end)
    c.clock.run_for(4); c.clear_engine_calls()
    local path = h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
    c.engine_answers_checks = false; c.lose_engine_call("loadBuffer")
    load_buffer(4, path)
    engine.recordBufferRequest(3, 1, 1, 0, 0, 0, 0, 0, 0, 7)
    c.engine_answers_checks = true; c.clock.run_for(4)
    assert_equal(#named(c, "recordBufferRequest"), 1, "the original public command was used")
    assert_equal(#named(c, "recordBufferAfterLoad"), 0)
    assert_equal(#named(c, "loadBuffer"), 0, "a possible newer recording is protected")
  end
end)

test("a final check with a pending start follows its judgment without another player command (#1550)", function()
  for _, lost in ipairs({true, false}) do
    local context, S, gate = gate_state(true)
    if S.voices[1].active then toggle_voice(1) end
    context.clock.run_for(4)
    context.clear_engine_calls()
    engine.setGrainParam(1, "grainProb", 0.5)
    context.clock.run_for(0.85)
    toggle_voice(1)
    context.engine_answers_checks = false
    context.clock.run_for(0.25)
    local first = last_check(context)
    assert_true(first ~= nil, "the already scheduled check covered the new start")
    local repairs = gate.repairs()
    context.polls.fire("commandCheck", -context.engine_commands_area.answer)
    assert_equal(gate.state().outstanding, nil, "a pending response acknowledges this number")
    assert_equal(gate.repairs(), repairs, "uncertainty does not restart a voice")
    if lost then context.engine_voice_dies(0) end
    context.engine_answers_checks = true
    context.clock.run_for(5)
    assert_true(context.engine_commands_area.running[0], "the idle voice is running after judgment")
    assert_equal(gate.repairs(), repairs + (lost and 1 or 0), "only a missing voice needs one repair")
    assert_equal(gate.state().check, false, "a settled check goes idle")
  end
end)

test("a pending answer preserves a settled buffer mismatch and its acknowledgement (#1550)", function()
  local context, S, gate = gate_state(true)
  context.clock.run_for(4)
  context.clear_engine_calls()
  context.engine_answers_checks = false
  context.lose_engine_call("loadBuffer")
  load_buffer(4, h.test_dir .. "/fixtures/factory_tool/audio/tone.wav")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local first = last_check(context)
  local response = context.engine_commands_area.answer
  context.polls.fire("commandCheck", -(response + 131072))
  assert_equal(gate.state().outstanding, first[1], "a different number stays ignored")
  context.polls.fire("commandCheck", -response)
  assert_equal(#named(context, "loadBuffer"), 1, "the reported load is recovered")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local follow = last_check(context)
  assert_equal(follow[2], first[1], "the matching pending answer is acknowledged")
  assert_equal(follow[3] % 512, 256, "the buffers bucket is acknowledged")
  cleanup()
  context.polls.fire("commandCheck", -response)
  assert_equal(gate.state().check, false, "late pending answers cannot revive the cleaned-up clock")
end)

test("a voice the engine holds dead while Lua runs it differs, and its repair's voiceOn restores it (#1420)", function()
  local context, S, gate = gate_state(true)
  if not S.voices[1].active then S.lib.engine_sync.start_voice(1) end
  context.clock.run_for(3)
  local repairs = gate.repairs()
  context.engine_voice_dies(0)  -- the engine forgot voice 1's synths (#1420's device run)
  context.clear_engine_calls()
  engine.setGrainParam(1, "grainProb", 0.5)  -- any counted command: a check follows
  context.clock.run_for(5)
  assert_equal(gate.repairs(), repairs + 1, "one repair")
  local voice_on
  for _, call in ipairs(context.engine_calls) do
    if call.name == "voiceOn" and call.args[1] == 0 then voice_on = true end
  end
  assert_true(voice_on, "the repair sent voice 1 its voiceOn")
  assert_true(context.engine_commands_area.running[0], "the engine runs voice 1 again")
  assert_equal(printed_with(context, "strata: engine check: voice 1"), 1, "one console line")
  engine.setGrainParam(1, "grainProb", 0.25)
  context.clock.run_for(5)
  assert_equal(gate.repairs(), repairs + 1, "the next check finds nothing")
end)

test("a voice the engine runs while Lua stopped it differs, and its repair's voiceOff stops it (#1420)", function()
  local context, S, gate = gate_state(true)
  if S.voices[3].active then toggle_voice(3) end
  context.clock.run_for(3)
  local repairs = gate.repairs()
  context.engine_commands_area.running[2] = true
  context.clear_engine_calls()
  engine.setGrainParam(0, "grainProb", 0.5)
  context.clock.run_for(5)
  assert_equal(gate.repairs(), repairs + 1, "one repair")
  assert_equal(#named(context, "voiceOff"), 1, "voice 3's voiceOff")
  assert_true(not context.engine_commands_area.running[2], "the engine's voice 3 stopped")
end)

test("cleanup drops what waits and stops the gate's clocks (#1391)", function()
  local context, S, gate = gate_state()
  mid_window(context, S)
  for _ = 1, S.constants.ENGINE_GATE.commands_per_window + 20 do engine.setGrainParam(0, "grainProb", 0.5) end
  assert_true(gate.waiting() > 0, "commands wait")
  cleanup()
  assert_equal(gate.waiting(), 0, "dropped")
  context.clear_engine_calls()
  context.clock.run_for(3)
  assert_equal(#named(context, "setGrainParam"), 0, "none goes later")
  assert_equal(#named(context, "checkCommands"), 0, "and no check")
end)


-- End to end, with the stub engine counting as the engine does and
-- answering each check at once

test("a load and its start leave the engine's counts where Lua's are: no repair (#1391)", function()
  local context, S, gate = gate_state(true)
  context.clock.run_for(3 * S.constants.ENGINE_GATE.check_seconds)
  assert_true(context.engine_commands_area.last_number ~= nil, "the engine answered a check")
  assert_equal(gate.repairs(), 0, "nothing to repair: every command the start sent counted alike")
  assert_equal(printed_with(context, "strata: engine check"), 0, "and nothing on the console")
end)

test("a source switch lost at the socket is repaired by the next check, once (#1391)", function()
  local context, S, gate = gate_state(true)
  context.clock.run_for(2)
  context.clear_engine_calls()
  context.lose_engine_calls(1)
  params:set("v1_source", 2)
  assert_equal(context.lost_engine_calls[1].name, "setGrainSource", "the switch was lost")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.2)
  assert_equal(gate.repairs(), 1, "one repair")
  local sources = named(context, "setGrainSource")
  assert_equal(sources[#sources][1], 0, "voice 1")
  assert_equal(sources[#sources][2], 1, "on buffer 1 at last")
  context.clock.run_for(3 * S.constants.ENGINE_GATE.check_seconds)
  assert_equal(gate.repairs(), 1, "the next checks find nothing more")
  assert_equal(printed_with(context, "strata: engine check: voice 1"), 1, "one console line")
end)

test("a voiceOff lost at the socket is sent again with the voice's kept values (#1391)", function()
  local context, S, gate = gate_state(true)
  context.clock.run_for(2)
  context.clear_engine_calls()
  context.lose_engine_calls(1)
  toggle_voice(2)
  assert_equal(context.lost_engine_calls[1].name, "voiceOff")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.2)
  local offs = named(context, "voiceOff")
  assert_equal(#offs, 1, "voiceOff again")
  assert_equal(offs[1][1], 1, "voice 2's")
  assert_equal(#named(context, "voiceOn"), 0, "never a start")
end)

test("a loadBuffer lost at the socket: the slot is loaded once more and the loss named (#1391)", function()
  local context, S, gate = gate_state(true)
  local path = h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
  context.clock.run_for(2)
  context.clear_engine_calls()
  context.lose_engine_calls(1)
  load_buffer(4, path)
  assert_equal(context.lost_engine_calls[1].name, "loadBuffer")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.2)
  local loads = named(context, "loadBuffer")
  assert_equal(#loads, 1, "loaded once more")
  assert_equal(loads[1][1], 3, "slot 4")
  assert_equal(context.engine_commands_area.loads[3], S.buffers[4].loads_sent, "both count the same loads")
  assert_equal(printed_with(context, "loadBuffer slot 4"), 1, "the loss named")
  context.clock.run_for(3 * S.constants.ENGINE_GATE.check_seconds)
  assert_equal(#named(context, "loadBuffer"), 1, "never again")
end)

-- A slot holding 4 s of audio the engine confirmed (a save needs one)
local function loaded_slot(context, S, slot)
  load_buffer(slot, h.test_dir .. "/fixtures/factory_tool/audio/tone.wav")
  context.clock.run_for(0.1)
  context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent, 4))
  context.clock.run_for(3 * S.constants.ENGINE_GATE.check_seconds)
end

test("a saveBufferRequest lost at the socket settles as failed in the buffers module (#1391)", function()
  local context, S, gate = gate_state(true)
  loaded_slot(context, S, 3)
  context.clear_engine_calls()
  context.lose_engine_calls(1)
  assert_true(save_buffer(3), "the save is sent")
  assert_equal(context.lost_engine_calls[1].name, "saveBufferRequest", "and lost")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.2)
  assert_true(not S.lib.buffers.saving(3), "settled: no save pending")
  assert_equal(#S.buffers[3].pending_saves, 0, "the save queue advanced")
  assert_equal(S.lib.ui_flash.text("header"), "buf 3 save failed", "its failure flash")
  context.clear_engine_calls()
  context.clock.run_for(5)
  assert_equal(#named(context, "requestSaveResult"), 0, "its result is never asked for again")
  assert_equal(#named(context, "checkCommands"), 0, "and no check goes while idle")
  assert_equal(#named(context, "saveBufferRequest"), 0, "never sent again")
end)

test("requestSaveResult and bindSaveResults count in no bucket: their owner sends them again (#1391)", function()
  local context, S, gate = gate_state()
  assert_equal(gate.bucket_of("requestSaveResult", 0), nil, "requestSaveResult uncounted")
  assert_equal(gate.bucket_of("bindSaveResults", "x"), nil, "bindSaveResults uncounted")
  assert_equal(gate.bucket_of("checkCommands", 1), nil, "nor the check")
  mid_window(context, S)
  local before = gate.counts()
  engine.requestSaveResult(0, 1)
  local after = gate.counts()
  for bucket = 1, #before do assert_equal(after[bucket], before[bucket], "bucket " .. bucket .. " unchanged") end
end)

test("a lost legacy recording leaves the slot's acknowledged numbered take running", function()
  local context, S, gate = gate_state(true)
  context.clock.run_for(2)
  params:set("record_duration", 16)
  record_buffer(5)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  assert_equal(gate.state().outstanding, nil, "the numbered request's check was answered")
  local take, timer = S.lib.record.state(5), S.buffer_record_clocks[5]
  assert_true(take and timer, "the unreported numbered take is active")
  context.clear_engine_calls()
  context.lose_engine_call("recordBuffer")
  engine.recordBuffer(4, 4, 1, 0, 0, 0, 0, 0, 0)
  assert_equal(context.lost_engine_calls[1].name, "recordBuffer", "only the legacy command was dropped")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  assert_equal(printed_with(context, "recordBuffer slot 5"), 1, "the legacy loss was counted and named")
  assert_equal(S.lib.record.state(5), take, "the numbered take still records")
  assert_equal(S.buffer_record_clocks[5], timer, "its timer is unchanged")
  assert_equal(#named(context, "recordBuffer") + #named(context, "recordBufferRequest"), 0, "neither start was replayed")
end)

test("a recordBufferRequest lost at the socket ends its take through the record module, with its flash (#1391)", function()
  local context, S, gate = gate_state(true)
  context.clock.run_for(2)
  context.clear_engine_calls()
  context.lose_engine_calls(1)
  record_buffer(2)
  assert_equal(context.lost_engine_calls[1].name, "recordBufferRequest", "the recording was lost")
  assert_true(S.lib.record.state(2) ~= nil, "Lua shows it recording")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.2)
  assert_equal(S.lib.record.state(2), nil, "ended")
  assert_equal(S.lib.record.clock_role(2), nil, "its timer canceled")
  assert_true(not S.buffers[2].recording and not S.buffers[2].finishing, "the slot no longer records")
  assert_equal(S.lib.ui_flash.text("header"), "buf 2 rec lost", "its flash")
  assert_equal(#named(context, "recordBufferRequest"), 0, "never sent again")
end)

test("a recording the engine reported is not ended by the buffers' bucket (#1391)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  record_buffer(2)
  local number = S.buffers[2].records_sent
  -- the engine heard it: its "recording" report (state 1)
  context.polls.fire("recordState", -(((number * 4) + 1) * S.constants.NUM_BUFFERS + 1))
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  answer(context, last_check(context)[1], 0, 256)
  context.clock.run_for(0.2)
  assert_true(S.lib.record.state(2) ~= nil, "still recording")
  assert_true(S.lib.ui_flash.text("header") ~= "buf 2 rec lost", "no flash")
end)

-- Keep the engine's real mismatch private until the player submits another command.
local function withheld_buffer_answer(context, S, retry)
  local gate = S.constants.ENGINE_GATE
  context.clock.run_for(gate.check_seconds + 0.05)
  local answer = context.engine_commands_area.answer
  assert_equal(answer % 512, 256, "only the buffer bucket differs")
  if retry then
    context.clock.run_for(gate.reply_seconds)
    local retried = context.engine_commands_area.answer
    assert_true(answer ~= retried, "the retry has a new check number")
    assert_equal(retried % 512, 256, "the unacknowledged loss still differs")
    context.polls.fire("commandCheck", answer)
    assert_equal(S.lib.engine_gate.state().outstanding, last_check(context)[1], "the old reply is ignored")
    answer = retried
  end
  return answer
end

local function fill_gate(context, S)
  for _ = 1, S.constants.ENGINE_GATE.commands_per_window + 1 do engine.retrigger(0, 1) end
  assert_true(S.lib.engine_gate.waiting() > 0, "the next submission must queue")
end

for _, queued in ipairs({false, true}) do
  test("a late buffer mismatch leaves a newer " .. (queued and "queued" or "delivered") .. " take and its timer alone (#1558)", function()
    local context, S = gate_state(true)
    context.clock.run_for(2)
    h.show_page("BUFFER")
    enc(2, 4) -- select slot 5
    context.engine_answers_checks = false
    h.tap(3)
    record_buffer(6) -- a covered unreported take in another slot
    context.lose_engine_call("analyzeBuffer")
    engine.analyzeBuffer(0)
    local reply = withheld_buffer_answer(context, S, queued)
    if queued then fill_gate(context, S) end
    clear_buffer(5)
    h.tap(3) -- a new take in the same slot, after the check (or its retry)
    assert_equal(S.buffers[5].records_sent, 2, "K3 started a second take")
    local timer = S.buffer_record_clocks[5]
    assert_true(timer ~= nil, "take 2 has a timer")
    context.engine_answers_checks = true
    context.polls.fire("commandCheck", reply)
    assert_true(S.buffers[5].recording, "take 2 still records")
    assert_equal(S.buffer_record_clocks[5], timer, "the same timer still runs")
    assert_true(not S.buffers[6].recording, "the unreported take covered in slot 6 settled as lost")
    context.polls.fire("recordState", -((1 * 4 + 1) * S.constants.NUM_BUFFERS + 5))
    assert_true(S.buffers[6].recording, "that take's late start still revives it")
    h.tap(3)
    context.clock.run_for(0.2)
    local stops = named(context, "stopRecord")
    assert_equal(#stops, 1, "the next K3 stopped take 2")
    assert_equal(stops[1][1], 4, "the stop reached slot 5")
    assert_equal(S.buffers[5].records_sent, 2, "there was no third recording")
  end)
end

for _, lost in ipairs({"loadBuffer", "stopRecord"}) do
  for _, partial in ipairs({false, true}) do
    test("a queued analysis preserves a lost " .. lost .. (partial and " after a partial flush" or " before the flush") .. " (#1621)", function()
      local context, S = gate_state(true)
      local slot, path = 5, h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
      loaded_slot(context, S, slot)
      if lost == "stopRecord" then
        params:set("record_loop", 2)
        record_buffer(slot)
        context.clock.run_for(2)
      end
      context.clear_engine_calls()
      context.engine_answers_checks = false
      context.lose_engine_call(lost)
      if lost == "stopRecord" then record_buffer(slot) else load_buffer(slot, path, 0.05) end
      local reply = withheld_buffer_answer(context, S, false)
      fill_gate(context, S)
      assert_true(S.lib.slices.analyze(slot), "analysis accepted for the selected slot")
      if partial then
        for _ = 1, 2 * S.constants.ENGINE_GATE.refill_per_window do engine.retrigger(0, 1) end
        context.clock.run_for(S.constants.ENGINE_GATE.window_seconds)
        assert_equal(#named(context, "analyzeBuffer"), 1, "the analysis reached the wire")
        assert_true(S.lib.engine_gate.waiting() > 0, "the burst is still draining")
      end
      context.engine_answers_checks = true
      context.polls.fire("commandCheck", reply)
      context.clock.run_for(2)
      assert_equal(#named(context, "analyzeBuffer"), 1, "one analysis")
      local repairs = named(context, lost)
      assert_equal(#repairs, 1, "the current mutation was repaired once")
      assert_equal(repairs[1][1], slot - 1, "the original slot")
      if lost == "loadBuffer" then
        assert_equal(repairs[1][2], path, "the original file")
        assert_equal(repairs[1][3], 0.05, "the original start")
      end
    end)
  end
end

test("a pending save keeps its receipt and the slot's prior stop gets its retry (#1621)", function()
  local context, S = gate_state(true)
  loaded_slot(context, S, 5)
  params:set("record_loop", 2)
  record_buffer(5)
  context.clock.run_for(2)
  context.clear_engine_calls()
  context.engine_answers_checks = false
  context.lose_engine_call("stopRecord")
  record_buffer(5)
  local reply = withheld_buffer_answer(context, S, false)
  -- The engine can finish independently. A now-playable slot accepts a save.
  context.polls.fire("recordState", -((1 * 4 + 2) * S.constants.NUM_BUFFERS + 4))
  fill_gate(context, S)
  assert_true(save_buffer(5), "the player saved the finished slot")
  context.engine_answers_checks = true
  context.polls.fire("commandCheck", reply)
  context.clock.run_for(0.2)
  assert_equal(#named(context, "saveBufferRequest"), 1, "one save reached the engine")
  assert_true(S.lib.buffers.saving(5), "the unrelated loss did not settle the later save")
  assert_equal(#named(context, "stopRecord"), 1, "the current stop was retried")
end)

for _, older in ipairs({"clearBuffer", "stopRecord"}) do
  for _, newer in ipairs({"loadBuffer", "clearBuffer", "record"}) do
    test("a late " .. older .. " repair preserves the queued " .. newer .. " on its slot (#1557)", function()
      local context, S = gate_state(true)
      context.clock.run_for(2)
      params:set("record_duration", 8)
      params:set("record_level", 1)
      if older == "stopRecord" then
        params:set("record_threshold", 2)
        record_buffer(5)
        context.clock.run_for(2) -- the first take belongs to an earlier, answered check
      end
      context.engine_answers_checks = false
      context.lose_engine_call(older)
      if older == "stopRecord" then
        record_buffer(5)
        -- The armed take canceled before the next press, so K3 can start another.
        context.polls.fire("recordState", -((1 * 4 + 3) * S.constants.NUM_BUFFERS + 4))
        params:set("record_threshold", 1)
      else
        clear_buffer(5)
      end
      assert_equal(context.lost_engine_calls[1].name, older, "the first slot operation was dropped")
      context.lose_engine_call("clearBuffer")
      clear_buffer(6) -- independently needs its repair in the very same span
      local reply = withheld_buffer_answer(context, S, newer == "record")
      context.clear_engine_calls()
      fill_gate(context, S)
      local path = h.test_dir .. "/fixtures/factory_tool/audio/tone.wav"
      local sent = util.time() % 1000
      if newer == "loadBuffer" then load_buffer(5, path)
      elseif newer == "clearBuffer" then clear_buffer(5)
      else record_buffer(5) end
      assert_equal(#named(context, "recordBuffer") + #named(context, "recordBufferRequest")
        + #named(context, "clearBuffer") + #named(context, "loadBuffer"), 0, "the newer operation waits")
      context.engine_answers_checks = true
      context.polls.fire("commandCheck", reply)
      context.clock.run_for(2)
      local slot_operations = {}
      for _, call in ipairs(context.engine_calls) do
        if call.args[1] == 4 and S.lib.engine_gate.bucket_of(call.name, 4) == S.lib.engine_gate.BUFFER_BUCKET then
          slot_operations[#slot_operations + 1] = call
        end
      end
      assert_equal(#slot_operations, 1, "only the newer slot operation reaches the wire")
      local call = slot_operations[1]
      if newer == "record" then
        assert_true(call.name == "recordBuffer" or call.name == "recordBufferRequest", "one recording start")
        local expected = {4, 8, 1, 0, 0, 0, 0, 0, sent}
        if call.name == "recordBufferRequest" then expected[10] = older == "stopRecord" and 2 or 1 end
        assert_equal(#call.args, #expected, "recording arguments")
        for n, value in ipairs(expected) do assert_equal(call.args[n], value, "recording argument " .. n) end
      else
        assert_equal(call.name, newer, "the player's command")
        if newer == "loadBuffer" then
          assert_equal(call.args[2], path, "the selected file")
          assert_equal(call.args[3], 0, "from the start")
        end
      end
      local clears = named(context, "clearBuffer")
      assert_equal(clears[#clears][1], 5, "slot 6's current clear was repaired")
    end)
  end
end

test("a clearBuffer or stopRecord that is its slot's last buffer command is sent again when the buffers differ (#1391)", function()
  local context, S, gate = gate_state()
  settle_checks(context, S)
  clear_buffer(5)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local number = last_check(context)[1]
  context.clear_engine_calls()
  answer(context, number, 0, 256)
  context.clock.run_for(0.2)
  local clears = named(context, "clearBuffer")
  assert_equal(#clears, 1, "the clear again")
  assert_equal(clears[1][1], 4, "slot 5's")
  settle_checks(context, S)
  engine.stopRecord(6)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  number = last_check(context)[1]
  context.clear_engine_calls()
  answer(context, number, 0, 256)
  context.clock.run_for(0.2)
  assert_equal(#named(context, "stopRecord"), 1, "the stop again (a no-op without a recording)")
  assert_equal(#named(context, "clearBuffer"), 0, "an earlier span's clear is not sent again")
end)


-- The gate and the engine's commands area bucket alike: Lua's
-- voice_commands and buffer_commands are the engine's commandBuckets, the
-- counts' modulus is its commandCountModulus, and checkCommands carries a
-- number, an ack, a mask, a count per bucket and a load count per slot
test("the gate's buckets, modulus and check are the engine's commands area's (#1391)", function()
  local context, S = gate_state()
  local gate, spec = S.constants.ENGINE_GATE, h.engine_spec
  local engine_kinds = {}
  for name, kind in pairs(spec.command_buckets) do engine_kinds[name] = kind end
  for _, name in ipairs(gate.voice_commands) do
    assert_equal(engine_kinds[name], "voice", name .. " is a voice command in the engine too")
    engine_kinds[name] = nil
  end
  for _, name in ipairs(gate.buffer_commands) do
    assert_equal(engine_kinds[name], "buffers", name .. " is a buffer command in the engine too")
    engine_kinds[name] = nil
  end
  for _, name in ipairs(gate.uncounted_commands) do
    assert_equal(engine_kinds[name], "none", name .. " is uncounted in the engine too")
    engine_kinds[name] = nil
  end
  assert_equal(next(engine_kinds), nil, "the engine buckets no other command")
  assert_equal(spec.command_count_modulus, gate.count_modulus, "one modulus")
  assert_equal(spec.command_check_numbers, gate.check_numbers, "one range of check numbers")
  assert_equal(h.signatures.checkCommands, string.rep("i", 3 + S.constants.NUM_VOICES + 2 + S.constants.NUM_BUFFERS),
    "checkCommands: number, ack, mask, the buckets' counts, the slots' loads")
  for name in pairs(h.signatures) do
    if spec.command_buckets[name] == "voice" then
      assert_equal(h.signatures[name]:sub(1, 1), "i", name .. " carries its voice first, a whole number")
    end
  end
end)

-------------------------------------------------------------------------------
-- Hits under continuous load (#1391's review, X22): every continuous send
-- (the budget's deferrable values, the notes' flush, the arpeggiator's
-- lists) shares what the refill leaves after the hits' reserve, so the
-- bucket stays full and a step's hits go at once however long the load
-- lasts. Each case runs the gate at its own window with every voice
-- running, a step's hits (retrigger, each marked by its velocity) every
-- interval from 0.3 s, and measures when each step's last hit reaches the
-- wire; before, the queue grew for as long as the load lasted
-------------------------------------------------------------------------------

local LOAD = {tick = 0.002, lfo_hz = 48, marker = 0}

local function load_state(differing)
  local context = load_strata({paced_engine = true}); finish_startup(context)
  context.clock.run_for(1)
  context.engine_answers_checks = true
  local S = local_value("S")
  S.drift_metro:stop()
  for v = 1, S.constants.NUM_VOICES do if not S.voices[v].active then toggle_voice(v) end end
  context.clock.run_for(1)
  if differing then
    capture_scene(1)
    math.randomseed(7)
    for _, p in ipairs(params.params) do
      if p.t == params.tCONTROL and p.id and p.id:match("^v%d_") then params:set_raw(p.id, math.random()) end
    end
    capture_scene(2)
    recall_scene(1, 0)
    context.clock.run_for(3)
  end
  return context, S
end

-- LFO-like traffic: per_tick deferrable values a 48 Hz tick, and with mpe
-- that many held notes (extra notes, the pool at its most) whose expression
-- moves every tick, sent by the notes' own flush at the LFO step
local function load_background(S, per_tick, mpe)
  local ids, held = {}, {}
  for v = 1, S.constants.NUM_VOICES do
    for _, key in ipairs({"grain_size", "grain_density", "grain_pitch", "amp", "filter_freq", "pan"}) do
      if params.lookup["v" .. v .. "_" .. key] then ids[#ids + 1] = "v" .. v .. "_" .. key end
    end
  end
  if mpe then
    local notes = S.lib.notes
    notes.set_pool(S.constants.NOTE_POOL.max)
    for k = 1, mpe do
      local voice = (k - 1) % S.constants.NUM_VOICES + 1
      local key = 100 + k
      notes.play(voice, {owner = "midi", key = key, pitch = 48 + k, velocity = 0.5, extra_only = true, set_own = function() end})
      held[#held + 1] = {voice = voice, slot = notes.find(voice, "midi", key)}
    end
  end
  local next_tick, phase = 0, 0
  return function(t)
    while t >= next_tick do
      next_tick = next_tick + 1 / LOAD.lfo_hz
      phase = phase + 0.05
      for index, note in ipairs(held) do
        if note.slot then S.lib.notes.set_expression(note.voice, note.slot, {bend = 1 + 0.1 * math.sin(phase + index)}) end
      end
      S.lib.engine_sync.deferrable(function()
        for index, id in ipairs(ids) do
          if index > per_tick then break end
          local p = params:lookup_param(id)
          local raw = 0.5 + 0.4 * math.sin(phase + index)
          send_param_to_engine(id, p.controlspec and p.controlspec:map(raw) or raw)
        end
      end)
    end
  end
end

-- Run for seconds with background(t) every tick and a step of size hits
-- every interval from 0.3 s: {most (the slowest step's last hit, ms),
-- steps, waiting (the most the gate held at once), busy (the longest the
-- gate's queue stayed non-empty, ms: the gate's check waits for an empty
-- queue, engine_gate.lua's loop)}
local function run_load(context, S, background, size, interval, seconds, on_start)
  local sent_at, lasts, most, steps, waiting = {}, {}, 0, 0, 0
  local busy, busy_since = 0, nil
  local scan_from = #context.engine_calls + 1
  local t, next_step = 0, 0.3
  if on_start then on_start() end
  while t < seconds do
    if background then background(t) end
    if t >= next_step then
      next_step = next_step + interval
      local last
      for k = 1, size do
        LOAD.marker = LOAD.marker + 1
        last = LOAD.marker / 1e7
        sent_at[last] = t
        engine.retrigger((k - 1) % S.constants.NUM_VOICES, last)
      end
      lasts[last] = true
    end
    context.clock.run_for(LOAD.tick); t = t + LOAD.tick
    waiting = math.max(waiting, S.lib.engine_gate.waiting())
    if S.lib.engine_gate.waiting() > 0 then
      busy_since = busy_since or t - LOAD.tick
      busy = math.max(busy, (t - busy_since) * 1000)
    else
      busy_since = nil
    end
    for index = scan_from, #context.engine_calls do
      local call = context.engine_calls[index]
      if call.name == "retrigger" and lasts[call.args[2]] then
        most = math.max(most, (t - sent_at[call.args[2]]) * 1000)
        steps = steps + 1
        lasts[call.args[2]] = nil
      end
    end
    scan_from = #context.engine_calls + 1
  end
  return {most = most, steps = steps, waiting = waiting, busy = busy}
end

-- One window and a tick past main's 2 ms: a hit at once
local function assert_on_time(S, result, label, before)
  local bound = S.constants.ENGINE_GATE.window_seconds * 1000 + 2
  assert_true(result.most <= bound + 1e-6, string.format("%s: a step's last hit within %d ms: %.1f ms (%s)",
    label, bound, result.most, before))
  assert_true(result.waiting <= S.constants.ENGINE_GATE.refill_per_window,
    label .. ": the gate's queue stays within a window's refill: " .. result.waiting)
  assert_true(result.busy <= bound + 1e-6, string.format(
    "%s: the gate's queue empties within a window, so its check never waits longer: non-empty %.1f ms at most", label, result.busy))
  assert_true(result.steps >= 10, label .. ": steps measured: " .. result.steps)
end

test("a 2 s transition with 8-note MPE and LFOs: 40-hit steps at sixteenths go at once (X22)", function()
  local context, S = load_state(true)
  local background = load_background(S, 12, 8)
  local result = run_load(context, S, background, 40, 0.125, 3, function() recall_scene(2, 2) end)
  assert_on_time(S, result, "transition + MPE 8 + LFOs", "before: 228 ms")
  cleanup()
end)

test("a 2 s transition with 16-note MPE and LFOs: seven-hit steps go at once (X22)", function()
  local context, S = load_state(true)
  local background = load_background(S, 12, 16)
  local result = run_load(context, S, background, 7, 0.125, 3, function() recall_scene(2, 2) end)
  assert_on_time(S, result, "transition + MPE 16 + LFOs", "before: 368 ms")
  cleanup()
end)

test("the budget saturated alone: 40-hit steps at thirty-seconds go at once, and the queue never grows (X22)", function()
  local context, S = load_state(false)
  local background = load_background(S, 42)
  local result = run_load(context, S, background, 40, 0.0625, 3)
  assert_on_time(S, result, "budget saturated", "before: 158 ms and growing")
  cleanup()
end)

test("a wheel send that crosses a gate boundary belongs to its delivery window (#1423)", function()
  local context, S = gate_state(true)
  mid_window(context, S)
  context.clear_engine_calls()
  local time = util.time
  -- The check begins in the preceding window. By the gate's token check,
  -- the new window has started. The second event is in that same window.
  util.time = function()
    util.time = time
    return time() - S.constants.ENGINE_GATE.window_seconds
  end
  midi_pitchbend(1, 0)
  midi_pitchbend(1, 12288)
  assert_equal(#named(context, "setVoiceParam"), 1, "the second sample waits")
  context.clock.run_for(S.constants.ENGINE_GATE.window_seconds)
  assert_equal(#named(context, "setVoiceParam"), 2, "it arrives in the following window")
  cleanup()
end)

test("a wheel at rest gets its turn even while hand edits keep the gate queue full (#1423)", function()
  local context, S, gate = gate_state(true)
  mid_window(context, S)
  local settings = gate.settings
  local window = S.constants.ENGINE_GATE.window_seconds
  for _ = 1, settings.commands_per_window + 2 * settings.refill_per_window do engine.retrigger(0, 0.5) end
  context.clear_engine_calls()
  local function wheel(value) context.midi.send(1, {type = "pitchbend", ch = 1, val = value}) end
  wheel(0); wheel(10000); wheel(8192)
  for _ = 1, 10 do
    for _ = 1, settings.refill_per_window do engine.retrigger(0, 0.5) end
    context.clock.run_for(window)
    assert_true(gate.waiting() >= settings.refill_per_window, "ordinary traffic still queued")
  end
  local bends = named(context, "setVoiceParam")
  assert_equal(#bends, 2, "first and final bends both got their turn despite the backlog")
  assert_equal(bends[2][3], 1, "wheel came to rest at center")
  cleanup()
end)

test("one and seven 300 Hz MIDI pitch wheels leave 40-hit steps on time (#1423)", function()
  for _, wheels in ipairs({1, 7}) do
    local context, S = load_state(false)
    local last = 0
    local function move_wheels(t)
      local sample = math.floor(t * 300) + 1
      if sample == last then return end
      last = sample
      for voice = 1, wheels do
        context.midi.send(1, {type = "pitchbend", ch = voice, val = (sample * 31 + voice) % 16384})
      end
    end
    context.clear_engine_calls()
    local result = run_load(context, S, move_wheels, 40, 60 / 120 / 8, 5)
    assert_on_time(S, result, wheels .. " wheels", "seven wheels before: 1262 ms")
    assert_equal(result.steps, 76, "every step arrived")
    context.clock.run_for(S.constants.ENGINE_GATE.window_seconds)
    local counts, final = {}, {}
    for _, call in ipairs(context.calls_named("setVoiceParam")) do
      if call.args[2] == "bend" then
        local voice = call.args[1] + 1
        counts[voice] = (counts[voice] or 0) + 1
        final[voice] = call.args[3]
      end
    end
    for voice = 1, wheels do
      assert_true(counts[voice] <= math.ceil(5 / S.constants.ENGINE_GATE.window_seconds) + 2,
        "at most one bend per voice and window, including the final wake: " .. counts[voice])
      assert_equal(final[voice], S.midi_state.bend[voice], "last sample arrives on voice " .. voice)
    end
    cleanup()
  end
end)

test("the plain loads keep their hits at once: LFOs alone, a morph sweep, a transition without MPE (X22)", function()
  for _, size in ipairs({7, 40}) do
    local context, S = load_state(false)
    assert_on_time(S, run_load(context, S, load_background(S, 12), size, 0.125, 2), "LFOs, " .. size .. " hits", "main: 2 ms")
    cleanup()
    context, S = load_state(true)
    local x, direction = 0, 1
    local morph = function()
      x = x + direction * 0.004
      if x >= 1 then x, direction = 1, -1 elseif x <= 0 then x, direction = 0, 1 end
      params:set("morph", x)
    end
    assert_on_time(S, run_load(context, S, morph, size, 0.125, 2), "morph sweep, " .. size .. " hits", "main: 2 ms")
    cleanup()
    context, S = load_state(true)
    assert_on_time(S, run_load(context, S, nil, size, 0.125, 3, function() recall_scene(2, 2) end),
      "transition, " .. size .. " hits", "main: 2 ms")
    cleanup()
  end
end)

-------------------------------------------------------------------------------
-- X22, fix round 2: continuous sends yield to the gate. Sized against a
-- typical step alone, the continuous sends ran 54 then 27 every window, so
-- with 40-command steps every 3.125 windows the bucket regained 0.2 a window
-- and any burst took seconds to drain (the re-review's probe: 16 real MPE
-- notes, LFOs and a 2 s transition at thirty-seconds, 120 BPM, the queue at
-- 78 and a hit 40 ms late; everything at once, the queue growing without
-- bound, 58 ms; at 180 BPM, 1.36 s after 10 s and growing). Now nothing
-- continuous goes while the gate's queue holds anything, nor draws the
-- bucket below ENGINE_GATE.hit_floor: hits wait only when hits alone pass
-- the refill
-------------------------------------------------------------------------------

local YIELD = {seconds = 10, thirty_second_120 = 60 / 120 / 8, thirty_second_180 = 60 / 180 / 8,
  sixteenth_300 = 60 / 300 / 4}

local function option_index(param_id, name)
  for index, option in ipairs(params:lookup_param(param_id).options) do if option == name then return index end end
  error("no option " .. name)
end

-- opts: lfo (deferrable values a 48 Hz tick), mpe (held extra notes, their
-- expression moving every tick, through the notes' own flush), arp
-- (voices 4-7, or every voice without mpe, shuffling a held four-note
-- chord, each hit by every step), morph (swept every tick)
local function yield_background(S, opts)
  local ids, held = {}, {}
  for v = 1, S.constants.NUM_VOICES do
    for _, key in ipairs({"grain_size", "grain_density", "grain_pitch", "amp", "filter_freq", "pan"}) do
      if params.lookup["v" .. v .. "_" .. key] then ids[#ids + 1] = "v" .. v .. "_" .. key end
    end
  end
  local arp_voices = opts.arp and (opts.mpe and 4 or 1) or S.constants.NUM_VOICES + 1
  for v = arp_voices, S.constants.NUM_VOICES do
    params:set("v" .. v .. "_arp", option_index("v1_arp", "shuffle"))
    for key = 0, 3 do
      S.lib.notes.play(v, {owner = "midi", key = key, pitch = 60 + key, velocity = 0.5, park = true, set_own = function() end})
    end
  end
  if opts.mpe then
    S.lib.notes.set_pool(S.constants.NOTE_POOL.max)
    for k = 1, opts.mpe do
      local voice = (k - 1) % (arp_voices - 1) + 1
      S.lib.notes.play(voice, {owner = "midi", key = 100 + k, pitch = 48 + k, velocity = 0.5, extra_only = true,
        set_own = function() end})
      held[#held + 1] = {voice = voice, slot = S.lib.notes.find(voice, "midi", 100 + k)}
    end
  end
  local next_tick, phase, x, direction = 0, 0, 0, 1
  return function(t)
    if opts.morph then
      x = x + direction * 0.004
      if x >= 1 then x, direction = 1, -1 elseif x <= 0 then x, direction = 0, 1 end
      params:set("morph", x)
    end
    while t >= next_tick do
      next_tick = next_tick + 1 / LOAD.lfo_hz
      phase = phase + 0.05
      for index, note in ipairs(held) do
        if note.slot then S.lib.notes.set_expression(note.voice, note.slot, {bend = 1 + 0.1 * math.sin(phase + index)}) end
      end
      if opts.lfo then
        S.lib.engine_sync.deferrable(function()
          for index, id in ipairs(ids) do
            if index > opts.lfo then break end
            local p = params:lookup_param(id)
            local raw = 0.5 + 0.4 * math.sin(phase + index)
            send_param_to_engine(id, p.controlspec and p.controlspec:map(raw) or raw)
          end
        end)
      end
    end
  end, #held
end

local function arp_hook(S)
  for _, record in ipairs(S.registry.voice_hit) do if record.name == "arp" then return record end end
end

-- Like run_load, every voice's arp hook hit at each step when arp, and per
-- second the gate's longest queue, the slowest step's last hit (ms), the
-- noteExpression sent and the arpeggiator's lists sent (intervalCount):
-- {most, steps, queue, seconds = {{queue, wait, expression, lists}, ...}}
local function yield_run(context, S, background, size, interval, seconds, on_start, arp)
  local sent_at, lasts, per_second = {}, {}, {}
  local most, steps, queue = 0, 0, 0
  local scan_from = #context.engine_calls + 1
  local t, next_step = 0, 0.3
  local hook = arp and arp_hook(S)
  if on_start then on_start() end
  while t < seconds - 1e-9 do
    if background then background(t) end
    if t >= next_step then
      next_step = next_step + interval
      local last
      for k = 1, size do
        LOAD.marker = LOAD.marker + 1
        last = LOAD.marker / 1e7
        sent_at[last] = t
        engine.retrigger((k - 1) % S.constants.NUM_VOICES, last)
      end
      lasts[last] = true
      if hook then for v = 1, S.constants.NUM_VOICES do hook.hit(v) end end
    end
    context.clock.run_for(LOAD.tick); t = t + LOAD.tick
    local second = math.min(math.floor(t - 1e-9) + 1, math.ceil(seconds))
    local bucket = per_second[second] or {queue = 0, wait = 0, expression = 0, lists = 0}
    per_second[second] = bucket
    local waiting = S.lib.engine_gate.waiting()
    bucket.queue, queue = math.max(bucket.queue, waiting), math.max(queue, waiting)
    for index = scan_from, #context.engine_calls do
      local call = context.engine_calls[index]
      if call.name == "noteExpression" then bucket.expression = bucket.expression + 1 end
      if call.name == "setGrainParam" and call.args[2] == "intervalCount" then bucket.lists = bucket.lists + 1 end
      if call.name == "retrigger" and lasts[call.args[2]] then
        local wait = (t - sent_at[call.args[2]]) * 1000
        most, steps = math.max(most, wait), steps + 1
        bucket.wait = math.max(bucket.wait, wait)
        lasts[call.args[2]] = nil
      end
    end
    scan_from = #context.engine_calls + 1
  end
  return {most = most, steps = steps, queue = queue, seconds = per_second}
end

-- Hits within one window and a tick, the gate's queue never past a
-- window's refill, every second of the run
local function assert_yields(S, result, label, before)
  local gate = S.constants.ENGINE_GATE
  local bound = gate.window_seconds * 1000 + 2
  assert_true(result.steps >= 50, label .. ": steps measured: " .. result.steps)
  for second, measured in ipairs(result.seconds) do
    assert_true(measured.wait <= bound + 1e-6, string.format("%s: second %d: a step's last hit within %d ms: %.1f ms (%s)",
      label, second, bound, measured.wait, before))
    assert_true(measured.queue <= gate.refill_per_window, string.format(
      "%s: second %d: the gate's queue within a window's refill (%d): %d (%s)", label, second, gate.refill_per_window,
      measured.queue, before))
  end
end

test("16 real MPE notes, LFOs and a 2 s transition, 40-hit steps at thirty-seconds, 120 BPM: hits within a window, the queue small, for 10 s (X22 round 2)", function()
  local context, S = load_state(true)
  local background, held = yield_background(S, {mpe = 16, lfo = 12})
  assert_equal(held, 16, "16 notes held")
  local result = yield_run(context, S, background, 40, YIELD.thirty_second_120, YIELD.seconds,
    function() recall_scene(2, 2) end)
  assert_yields(S, result, "MPE 16 + LFOs + 2 s transition", "before: the queue at 78, 40 ms, 7 s to recover")
  cleanup()
end)

test("everything at once for 10 s: a 0.5 s transition, morph, 16 MPE notes, arp on voices 4-7, LFOs, 40-hit steps at thirty-seconds, 120 BPM (X22 round 2)", function()
  local context, S = load_state(true)
  local background = yield_background(S, {lfo = 42, mpe = 16, arp = true, morph = true})
  local result = yield_run(context, S, background, 40, YIELD.thirty_second_120, YIELD.seconds,
    function() recall_scene(2, 0.5) end, true)
  assert_yields(S, result, "everything at 120 BPM", "before: the queue 17 to 107 in 10 s, 58 ms")
  cleanup()
end)

test("everything at once at thirty-seconds, 180 BPM: hits (19.2 a window) under the refill go within a window (X22 round 2)", function()
  local context, S = load_state(true)
  local background = yield_background(S, {lfo = 42, mpe = 16, arp = true, morph = true})
  local result = yield_run(context, S, background, 40, YIELD.thirty_second_180, YIELD.seconds,
    function() recall_scene(2, 0.5) end, true)
  assert_yields(S, result, "everything at 180 BPM", "before: 1.36 s after 10 s and growing")
  cleanup()
end)

-- Who yields to whom among the continuous sends: the deferrable values
-- (which wait in the budget, the newest winning) leave the senders that
-- never wait at an LFO step (the notes' flush, the arpeggiator's lists)
-- their room above the hit floor, ENGINE_BUDGET.step_room, so saturating
-- LFOs never starve them (before: no list at all, the expression at half)
-- (no scene recall here: a recalled scene's arp keys would switch the
-- arpeggiators off at its end)
test("saturating LFOs leave the notes' flush and the arpeggiator's lists their room: both arrive every second (X22 round 2)", function()
  local context, S = load_state(false)
  local background = yield_background(S, {lfo = 42, mpe = 16, arp = true})
  local result = yield_run(context, S, background, 40, YIELD.thirty_second_120, YIELD.seconds, nil, true)
  assert_yields(S, result, "saturating LFOs, MPE 16, arp", "hits")
  local flush = S.lib.notes.NOTES.sends_per_step * LOAD.lfo_hz
  for second = 2, #result.seconds do
    local measured = result.seconds[second]
    assert_true(measured.lists >= LOAD.lfo_hz / 4, string.format(
      "second %d: the arpeggiator's lists arrive: %d", second, measured.lists))
    assert_true(measured.expression >= flush / 4, string.format(
      "second %d: the flush's expression arrives (a share of its 16 a step): %d of %d", second, measured.expression, flush))
  end
  cleanup()
end)

-- The true limit, pinned as what it is: hits alone above the refill
-- (102 commands every sixteenth at 300 BPM, 2.5 windows: 40.8 a window
-- against sclang's 40) wait, and the wait grows for as long as they last,
-- with no continuous traffic at all. No budget can fix it; a change that
-- claims to must change this test
test("the documented limit: 102-command steps at sixteenths, 300 BPM, nothing continuous: hits above the refill wait and the wait grows (X22 round 2)", function()
  local context, S = load_state(false)
  local gate = S.constants.ENGINE_GATE
  local per_window = 102 / (YIELD.sixteenth_300 / gate.window_seconds)
  assert_true(per_window > gate.refill_per_window, "the hits alone pass the refill: " .. per_window .. " a window")
  local result = yield_run(context, S, nil, 102, YIELD.sixteenth_300, YIELD.seconds)
  local first, last = result.seconds[2].wait, result.seconds[#result.seconds].wait
  assert_true(last > first + 100, string.format("the wait grows: %.1f ms in second 2, %.1f ms in the last", first, last))
  -- At 0.8 a window over, the wait grows about 20 ms each second. The
  -- re-review measured 198 ms after 10 s of hits alone in both rounds.
  -- Starting with a 0.5 s fade gave 484 ms in round 1 and 214 ms in round 2.
  assert_true(last > 150, string.format("the limit as documented (about 200 ms after 10 s): %.1f ms", last))
  cleanup()
end)

end
