-- test/unit/record_test.lua
-- Recording (lib/record.lua): record_buffer and its timers, the take
-- settling, S.lib.record.state and the hooks the 3.3 packages fill.
-- Run alone: lua test/run.lua record

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local assert_near, load_strata, local_value = h.assert_near, h.load_strata, h.local_value
local finish_startup, wake_buffer_clock = h.finish_startup, h.wake_buffer_clock

test("recording again stops early; clear and load cancel the timer", function()
  local context = load_strata(); finish_startup(context)   -- finish init's start-up coroutine
  local buffers = local_value("buffers")
  params:set("record_duration", 4)
  record_buffer(2); assert_true(buffers[2].recording)
  context.clear_engine_calls()
  record_buffer(2)
  assert_equal(#context.calls_named("stopRecord"), 1, "second press stops the recording")
  assert_equal(context.calls_named("stopRecord")[1].args[1], 1)
  assert_equal(#context.calls_named("recordBufferRequest"), 0, "and does not start a new one")
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, 0, 1))  -- the engine reports what was captured
  assert_true(not buffers[2].recording); assert_true(buffers[2].loaded); assert_equal(buffers[2].name, "take 2")
  local pending = context.clock.pending_count()
  record_buffer(2); assert_equal(context.clock.pending_count(), pending + 1, "new recording timer")
  clear_buffer(2)
  assert_true(not buffers[2].recording, "clear ends the recording state")
  assert_equal(context.clock.pending_count(), pending, "clear cancels the timer")
  record_buffer(2); load_buffer(2, "/tmp/b.wav")
  assert_true(not buffers[2].recording, "load ends the recording state")
  assert_equal(context.clock.pending_count(), pending, "load cancels the timer")
  -- out-of-range slots are ignored
  context.clear_engine_calls()
  record_buffer(0); record_buffer(9); clear_buffer(9); load_buffer(0, "/tmp/c.wav"); save_buffer(9)
  assert_equal(#context.engine_calls, 0, "invalid slots send nothing")
  -- cleanup stops the poll and any recording timer
  record_buffer(5)
  cleanup()
  assert_equal(context.clock.pending_count(), 0, "no recording timer left")
  assert_true(not context.polls.polls.bufferState.running, "bufferState poll stopped")
  assert_true(not context.polls.polls.bufferLoadFailed.running, "bufferLoadFailed poll stopped")
  assert_true(not context.polls.polls.bufferSaveResult.running, "bufferSaveResult poll stopped")
end)

test("a take settled empty adopts audio the engine reports later; a clear wins", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  params:set("record_duration", 2)
  record_buffer(3); wake_buffer_clock(context, 3)     -- the timer ends; the engine is slow
  context.set_time(5); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 0, 0))
  assert_equal(buffers[3].name, "empty", "a periodic 0 after the settle time empties the slot")
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 0, 2))  -- the take completes late
  assert_true(buffers[3].loaded, "the late take is adopted"); assert_equal(buffers[3].name, "take 3")
  assert_equal(buffers[3].path, scratch_take_path(3), "with the scratch take path")
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 0, 2)); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 0, 3))
  assert_equal(buffers[3].name, "take 3", "later reports leave it a take")
  -- a slot cleared after an empty take is not brought back by a report
  record_buffer(4); record_buffer(4)
  context.set_time(10); context.polls.fire("bufferState", context.polls.buffer_state_value(4, 0, 0))
  assert_equal(buffers[4].name, "empty")
  clear_buffer(4); context.polls.fire("bufferState", context.polls.buffer_state_value(4, 0, 2))
  assert_true(not buffers[4].loaded, "clear wins"); assert_equal(buffers[4].path, nil)
  -- nor is a slot whose last event was a load or a new recording
  record_buffer(5); record_buffer(5)
  context.set_time(15); context.polls.fire("bufferState", context.polls.buffer_state_value(5, 0, 0))
  record_buffer(5); context.polls.fire("bufferState", context.polls.buffer_state_value(5, 0, 1))
  assert_true(buffers[5].recording, "a new recording is not adopted as the old take")
  assert_true(not buffers[5].finishing)
end)

test("a finishing take settles from the last known seconds when no report comes", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  -- BUFFER_SETTLE is an upvalue of the local finish_buffer_take, which the
  -- global record_buffer holds
  local finish_buffer_take = local_value("finish_buffer_take")
  local buffer_settle
  for index = 1, math.huge do
    local name, value = debug.getupvalue(finish_buffer_take, index)
    if not name then break end
    if name == "BUFFER_SETTLE" then buffer_settle = value end
  end
  assert_true(buffer_settle ~= nil, "BUFFER_SETTLE reached through finish_buffer_take")
  local fallback_seconds = buffer_settle.fallback_seconds
  params:set("record_duration", 2)
  record_buffer(3); wake_buffer_clock(context, 3)     -- the timer ends: finishing, no report ever
  assert_true(buffers[3].finishing, "finishing")
  local log = context.clock.sleep_log
  assert_equal(log[#log].amount, fallback_seconds, "the fallback waits fallback_seconds after the take ends")
  wake_buffer_clock(context, 3)                       -- the fallback runs
  assert_true(not buffers[3].finishing and not buffers[3].recording, "settled")
  assert_equal(buffers[3].name, "empty", "no seconds known: empty")
  context.clear_engine_calls(); record_buffer(3)
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "K3 records again")
  -- a stopped take gets the fallback too, and settles as a take when the
  -- slot's seconds are known
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 0, 1.5))  -- the take's length (#1887)
  record_buffer(3)
  assert_true(buffers[3].finishing)
  wake_buffer_clock(context, 3)
  assert_true(buffers[3].loaded, "known seconds: loaded"); assert_equal(buffers[3].name, "take 3")
  -- a report, a load, a clear or cleanup cancels the fallback
  local pending = context.clock.pending_count()
  record_buffer(4); record_buffer(4)
  assert_equal(context.clock.pending_count(), pending + 1, "fallback pending")
  context.polls.fire("bufferState", context.polls.buffer_state_value(4, 0, 1))
  assert_equal(context.clock.pending_count(), pending, "a report settles it and cancels the fallback")
  record_buffer(5); record_buffer(5); load_buffer(5, "/tmp/x.wav")
  assert_equal(context.clock.pending_count(), pending, "load cancels the fallback")
  record_buffer(6); record_buffer(6); clear_buffer(6)
  assert_equal(context.clock.pending_count(), pending, "clear cancels the fallback")
  record_buffer(7); record_buffer(7)
  cleanup()
  assert_equal(context.clock.pending_count(), 0, "cleanup cancels the fallback")
end)

test("record_buffer sends the numbered recording with neutral values", function()
  local context = load_strata(); finish_startup(context)
  params:set("record_duration", 4); params:set("record_level", 0.8)
  record_buffer(2)
  local args = context.calls_named("recordBufferRequest")[1].args
  assert_equal(#args, 10, "slot, seconds, level, feedback, source, threshold, loop, delay, sent, number")
  assert_equal(args[10], 1)
  assert_equal(args[1], 1, "slot 2")
  assert_near(args[2], 4, 1e-9, "4 s")
  assert_near(args[3], 0.8, 1e-9, "level 0.8")
  assert_equal(args[4], 0, "feedback 0")
  assert_equal(args[5], 0, "source 0 (input)")
  assert_equal(args[6], 0, "threshold 0 (off)")
  assert_equal(args[7], 0, "loop 0")
  assert_equal(args[8], 0, "delay 0")
end)

test("record_buffer and the take timers live in lib/record.lua", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  assert_true(debug.getinfo(record_buffer, "S").source:match("lib/record%.lua$") ~= nil, "record_buffer is lib/record.lua's")
  -- long enough that the recording timer does not fire during the fallback
  params:set("record_duration", 16)
  record_buffer(1)
  S.finish_buffer_take(1)
  assert_true(S.buffers[1].finishing, "finish_buffer_take marks the take finishing")
  context.clock.run_for(5)                       -- BUFFER_SETTLE.fallback_seconds: no bufferState report ever
  assert_true(not S.buffers[1].finishing and not S.buffers[1].recording, "the slot settles 5 s later")
end)

test("S.lib.record.state is nil when idle and a take while a slot records", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("record_duration", 4)
  assert_equal(S.lib.record.state(1), nil, "idle")
  context.set_time(10)
  record_buffer(1)
  local state = S.lib.record.state(1)
  assert_equal(state.number, 1); assert_equal(state.kind, "take"); assert_equal(state.phase, "recording")
  assert_equal(state.started_at, 10); assert_equal(state.seconds, 4); assert_equal(state.loop, false)
  assert_equal(S.lib.record.state(2), nil, "another slot is idle")
  wake_buffer_clock(context, 1)                   -- the 4 s timer passes (confirm_since is set only then)
  assert_true(S.lib.record.state(1) ~= nil, "still a take until the engine reports it")
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 0, 4))  -- slot 1 holds 4 s: the take settles
  assert_equal(S.lib.record.state(1), nil, "idle again")
end)

test("records_sent counts a slot's recordBuffer commands", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("record_duration", 4)
  record_buffer(3)                                -- the record
  record_buffer(3)                                -- the stop
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 0, 1))  -- the stopped take settles
  record_buffer(3)                                -- records again
  assert_equal(S.buffers[3].records_sent, 2, "two recordings on slot 3")
  assert_equal(S.buffers[1].records_sent, 0, "none on slot 1")
end)

test("each accepted bufferState report reaches the recorder, including a slot projected idle", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local calls = {}
  local original = S.lib.record.slot_reported
  S.lib.record.slot_reported = function(slot, seconds) table.insert(calls, {slot, seconds}) end
  record_buffer(2)
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, 0, 0))  -- slot 2, 0 s
  assert_equal(#calls, 1, "one report for the recording slot")
  assert_equal(calls[1][1], 2); assert_equal(calls[1][2], 0)
  context.polls.fire("bufferState", context.polls.buffer_state_value(4, 0, 5))  -- slot 4, idle
  assert_equal(#calls, 2, "a projected idle slot can still own a retained recording")
  S.lib.record.slot_reported = original
end)

test("record_buffer calls S.lib.buffers.recording_started for the slot", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local calls = {}
  local original = S.lib.buffers.recording_started
  S.lib.buffers.recording_started = function(slot, playable) table.insert(calls, {slot, playable}) end
  record_buffer(5)
  assert_equal(#calls, 1, "one call when it sends recordBuffer")
  assert_equal(calls[1][1], 5); assert_equal(calls[1][2], false, "feedback 0: a replace take")
  record_buffer(5)                                -- a stop sends no recordBuffer
  assert_equal(#calls, 1, "no second call for the stop")
  params:set("record_feedback", 50)
  record_buffer(6)
  assert_equal(calls[2][1], 6); assert_equal(calls[2][2], true, "feedback above 0: playable")
  S.lib.buffers.recording_started = original
end)


-- 3.3 record settings, synced takes and playable recordings

local function record_state_value(number, state, slot) return -(((number * 4) + state) * 8 + (slot - 1)) end
local function S_record_state(slot) return local_value("S").lib.record.state(slot) end
local function recording_calls(context) return context.calls_named("recordBufferRequest") end

-- matron hands every poll value to Lua as a float (lua_pushnumber), and on
-- Lua 5.3 a float slot builds "take 3.0" and "buf3.0_file" (#300). The
-- reports are floats here whatever the stub does
test("recordState reports arrive as floats: an ended dub is take <n> on its scratch path", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  load_buffer(3, "/tmp/drone.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 4))
  params:set("record_feedback", 50)
  record_buffer(3)
  context.polls.fire("recordState", record_state_value(1, 1, 3) + 0.0)
  context.polls.fire("recordState", record_state_value(1, 2, 3) + 0.0)
  assert_equal(buffers[3].name, "take 3"); assert_equal(buffers[3].path, scratch_take_path(3))
  assert_equal(params:get("buf3_file"), _path.audio, "the file param is back at its folder")
  assert_true(not buffers[3].recording, "the handler ran to its end")
  -- an armed replace take that only the fallback settles carries the slot
  -- into its timers
  params:set("record_feedback", 0); params:set("record_threshold", 4)
  record_buffer(2)
  context.polls.fire("recordState", record_state_value(1, 0, 2) + 0.0)
  context.polls.fire("recordState", record_state_value(1, 1, 2) + 0.0)
  assert_equal(S_record_state(2).phase, "recording")
  -- what the engine captured, reported as the take ends; no "ended" comes (#1887)
  context.clock.run_for(params:get("record_duration") - 0.1)
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, buffers[2].loads_sent, 4))
  context.clock.run_for(local_value("BUFFER_SETTLE").fallback_seconds + 1.1)
  assert_true(not buffers[2].recording, "the fallback settled it")
  assert_equal(buffers[2].name, "take 2"); assert_equal(buffers[2].path, scratch_take_path(2))
end)

-- The buffer slots invariant (lib/buffers.lua): a take is named for its own
-- slot, and a scratch take's path is buf<whole number>.wav (#300)
test("the buffer slots invariant: a take is named for its own slot, a scratch path names a whole slot", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  local function broken() return table.concat(h.check_invariants(), "; ") end
  load_buffer(1, "/tmp/take 1.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 4))
  assert_equal(buffers[1].name, "take 1.wav"); assert_equal(broken(), "", "a file named take ... is not a take")
  load_buffer(2, scratch_take_path(1)); context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 4))
  assert_equal(broken(), "", "another slot's scratch take, loaded as a file, is a whole-numbered path")
  buffers[3].name = "take 4"
  assert_equal(broken(), "buffer slots: slot 3 is named take 4")
  buffers[3].name = "take 3.0"
  assert_equal(broken(), "buffer slots: slot 3 is named take 3.0")
  local scratch_dir = scratch_take_path(3):match("^(.*/)")
  buffers[3].name, buffers[3].path = "take 3", scratch_dir .. "buf3.0.wav"
  assert_equal(broken(), "buffer slots: slot 3 has the scratch path " .. scratch_dir .. "buf3.0.wav")
  buffers[3].name, buffers[3].path = "take 3", scratch_take_path(3)
  assert_equal(broken(), "", "a take in its own slot on its own path holds")
end)

test("record params default to 3.2's take and are not scene fields", function()
  local context = load_strata(); finish_startup(context)
  local ids = {"record_source", "record_feedback", "record_loop", "record_threshold", "record_sync", "record_beats"}
  assert_equal(params:get("record_source"), 1); assert_equal(params:string("record_source"), "input")
  assert_equal(params:get("record_feedback"), 0); assert_equal(params:get("record_loop"), 1)
  assert_equal(params:get("record_threshold"), 1); assert_equal(params:get("record_sync"), 1)
  assert_equal(params:get("record_beats"), 16)
  assert_equal(params:lookup_param("strata_record").n, 6, "the strata_record group holds exactly 6 params")
  capture_scene(1)
  local scene = local_value("scenes")[1]
  local function holds(table_value, id, seen)
    seen = seen or {}
    if type(table_value) ~= "table" or seen[table_value] then return false end
    seen[table_value] = true
    for key, value in pairs(table_value) do
      if key == id or holds(value, id, seen) then return true end
    end
    return false
  end
  for _, id in ipairs(ids) do assert_true(not holds(scene, id), id .. " is not in a scene") end
end)

test("the record settings reach recordBuffer", function()
  local context = load_strata(); finish_startup(context)
  params:set("record_source", 6); params:set("record_feedback", 50); params:set("record_loop", 2)
  params:set("record_threshold", 6); params:set("record_duration", 4)
  context.clear_engine_calls()
  record_buffer(1)
  local args = recording_calls(context)[1].args
  assert_equal(args[1], 0); assert_equal(args[2], 4.0); assert_equal(args[3], 1.0)
  assert_near(args[4], 0.5, 1e-9); assert_equal(args[5], 5)
  assert_near(args[6], 0.0631, 1e-4); assert_equal(args[7], 1); assert_equal(args[8], 0.0)
end)

test("a synced take waits for the next beat or bar with a 0.25 s lead", function()
  local context = load_strata(); finish_startup(context)
  params:set("clock_tempo", 120); context.set_time(1.8)
  params:set("record_sync", 2)
  context.clear_engine_calls(); record_buffer(1)
  local args = recording_calls(context)[1].args
  assert_near(args[8], 0.7, 1e-6, "next beat"); assert_near(args[2], 8.0, 1e-6, "16 beats at 120 BPM")
  params:set("record_sync", 3)
  clear_buffer(2); context.clear_engine_calls(); record_buffer(2)
  assert_near(recording_calls(context)[1].args[8], 2.2, 1e-6, "next bar")
end)

test("a length in beats is capped at the slot length", function()
  local context = load_strata(); finish_startup(context)
  params:set("clock_tempo", 60); params:set("record_sync", 2); params:set("record_beats", 64)
  context.clear_engine_calls(); record_buffer(1)
  assert_equal(recording_calls(context)[1].args[2], 16.0)
end)

-- #321: the len field showed the whole beats a slot holds ("26b max") while
-- the take was a whole slot (26.67 beats at 100 BPM), so a loop recorded
-- that way wrapped off the beat. One take_length() now feeds both
test("a synced length that does not fit is the whole beats that do, as BUFFER shows", function()
  local context = load_strata(); finish_startup(context); h.show_page("BUFFER")
  local S = local_value("S")
  params:set("record_sync", 2); params:set("record_beats", 64); params:set("record_loop", 2)
  -- the whole beats a 16 s slot holds, and their seconds, by hand: 60 / bpm a beat
  for _, case in ipairs({ { bpm = 100, beats = 26, seconds = 15.6 }, { bpm = 110, beats = 29, seconds = 29 * 60 / 110 },
    { bpm = 30, beats = 8, seconds = 16 }, { bpm = 120, beats = 32, seconds = 16 } }) do
    params:set("clock_tempo", case.bpm); context.clock.run_for(1)   -- once the clock reports it
    local length = S.lib.record.take_length()
    assert_equal(length.beats, case.beats, case.bpm .. " BPM: the whole beats a 16 s slot holds")
    assert_equal(length.capped, true, case.bpm .. " BPM: capped")
    context.clear_engine_calls(); record_buffer(1)
    local seconds = recording_calls(context)[1].args[2]
    assert_near(seconds, case.seconds, 1e-6, case.bpm .. " BPM: the take is those beats long")
    assert_true(seconds <= S.performance.buffer_seconds, case.bpm .. " BPM: never past the slot")
    redraw()
    assert_true(h.screen_shows(context, case.beats .. "b max"), case.bpm .. " BPM: the field names the same beats")
    record_buffer(1)   -- stop, then the engine's canceled report ends it
    context.polls.fire("recordState", -(((S.buffers[1].records_sent * 4) + 3) * 8))
  end
  -- beats that fit are sent whole; under a beat the take is a slot long
  params:set("clock_tempo", 100); params:set("record_beats", 16); context.clock.run_for(1)
  assert_near(S.lib.record.take_length().seconds, 9.6, 1e-6, "16 beats at 100 BPM")
  assert_equal(S.lib.record.take_length().capped, false, "16 beats fit")
  assert_equal(S.lib.record.take_length().beats, 16)
  params:set("clock_tempo", 3); params:set("record_beats", 64); context.clock.run_for(1)
  assert_equal(S.lib.record.take_length().seconds, 16, "not one beat fits: a slot")
  assert_equal(S.lib.record.take_length().beats, 0, "shown as <1b max")
  -- sync off: the duration, no beats
  params:set("record_sync", 1); params:set("record_duration", 4)
  assert_equal(S.lib.record.take_length().seconds, 4)
  assert_equal(S.lib.record.take_length().beats, nil)
end)

test("K3 while armed or recording sends stopRecord", function()
  local context = load_strata(); finish_startup(context)
  params:set("record_sync", 3)
  context.clear_engine_calls(); record_buffer(1)
  assert_equal(#recording_calls(context), 1)
  context.polls.fire("recordState", -32)
  assert_equal(S_record_state(1).phase, "armed")
  record_buffer(1)
  assert_equal(#context.calls_named("stopRecord"), 1); assert_equal(context.calls_named("stopRecord")[1].args[1], 0)
  assert_equal(#recording_calls(context), 1, "no second recordBuffer")
end)

test("a replace take's timer starts at its recording report", function()
  local context = load_strata(); finish_startup(context)
  params:set("record_sync", 3); params:set("record_duration", 4)
  local pending = context.clock.pending_count()
  record_buffer(1)
  context.clock.run_for(0.11)   -- buffers.data's coalesced write (#566) has run
  assert_equal(context.clock.pending_count(), pending, "no take timer while armed")
  assert_equal(S_record_state(1).started_at, nil)
  context.set_time(3)
  context.polls.fire("recordState", record_state_value(1, 1, 1))
  assert_equal(context.clock.pending_count(), pending + 1, "the report starts it")
  assert_equal(S_record_state(1).phase, "recording"); assert_equal(S_record_state(1).started_at, 3)
  local buffers = local_value("buffers")
  wake_buffer_clock(context, 1)
  assert_true(buffers[1].finishing, "record_duration later it finishes")
end)

test("a playable recording stays loaded, shows its length and becomes take n when it ends", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  record_buffer(3); clear_buffer(3)  -- record 1, cleared (#1887)
  load_buffer(3, "/tmp/drone.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 8))
  assert_true(buffers[3].loaded)
  params:set("record_feedback", 50); params:set("record_duration", 12)
  record_buffer(3)
  assert_equal(S_record_state(3).kind, "playable"); assert_equal(S_record_state(3).number, 2)
  assert_equal(buffers[3].name, "drone.wav"); assert_true(buffers[3].loaded); assert_equal(buffers[3].seconds, 8)
  context.polls.fire("recordState", record_state_value(2, 1, 3))
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 12))
  assert_equal(buffers[3].seconds, 12); assert_true(buffers[3].loaded)
  assert_true(not buffers[3].finishing, "never settles")
  context.polls.fire("recordState", record_state_value(2, 2, 3))
  assert_equal(buffers[3].name, "take 3"); assert_equal(buffers[3].path, scratch_take_path(3))
  assert_true(buffers[3].loaded); assert_equal(S_record_state(3), nil); assert_true(not buffers[3].recording)
end)

-- #311's state table: a canceled take leaves its slot as the take left it,
-- and the engine follows "canceled" with the slot's length, which says which
test("a replace take canceled after the engine prepared its slot leaves it empty", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  params:set("record_sync", 3)
  record_buffer(1); context.polls.fire("recordState", -32)
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 0))  -- the engine prepared the slot: 0 s
  record_buffer(1)                                -- K3: canceled
  context.polls.fire("recordState", -56); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 0))
  assert_equal(buffers[1].name, "empty"); assert_true(not buffers[1].loaded); assert_true(not buffers[1].recording)
  assert_equal(buffers[1].path, nil); assert_equal(local_value("S").lib.buffers.status(1), "empty")
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))  -- a later report of audio puts nothing back
  assert_equal(buffers[1].name, "empty"); assert_true(not buffers[1].loaded); assert_equal(buffers[1].path, nil)
end)

test("a canceled playable recording keeps its slot", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  load_buffer(2, "/tmp/b.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 6))
  params:set("record_feedback", 50)
  record_buffer(2); context.polls.fire("recordState", -33); context.polls.fire("recordState", -57)
  assert_equal(buffers[2].name, "b.wav"); assert_true(buffers[2].loaded); assert_equal(buffers[2].seconds, 6)
  assert_true(not buffers[2].recording)
end)

test("a synced replace take canceled before the engine prepared its slot puts the slot back", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  local S = local_value("S")
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 0.5))
  params:set("record_sync", 3)
  record_buffer(1); context.polls.fire("recordState", -32)
  assert_equal(buffers[1].seconds, 0.5, "the slot keeps its length until the engine prepares it")
  assert_equal(S.lib.buffers.status(1), "armed")
  record_buffer(1)                                -- K3 again before the bar
  context.polls.fire("recordState", -56); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 0.5))
  assert_equal(buffers[1].name, "a.wav"); assert_true(buffers[1].loaded); assert_equal(buffers[1].path, "/tmp/a.wav")
  assert_equal(params:get("buf1_file"), "/tmp/a.wav", "the file param shows it again")
  assert_equal(S.lib.buffers.status(1), "loaded")
  assert_true(not buffers[1].recording and not buffers[1].finishing)
end)

test("a periodic report of the old audio between K3 and the canceled report never names the slot a take", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  local S = local_value("S")
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  params:set("record_sync", 3)
  record_buffer(1); context.polls.fire("recordState", -32)
  record_buffer(1)                                -- K3: the stop is on its way
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))  -- a periodic report, sent before the engine canceled
  assert_true(buffers[1].name ~= "take 1", "not a take: " .. tostring(buffers[1].name))
  assert_true(buffers[1].path ~= scratch_take_path(1), "nor its path")
  assert_equal(S.lib.buffers.status(1), "finishing", "still waiting for the canceled report")
  context.polls.fire("recordState", -56); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  assert_equal(buffers[1].name, "a.wav"); assert_equal(buffers[1].path, "/tmp/a.wav"); assert_true(buffers[1].loaded)
end)

test("a playable recording waits for a load the engine has not confirmed", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  local S = local_value("S")
  S.lib.ui_keys.set_ui_page(local_value("UI_PAGES").index.BUFFER)
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  load_buffer(1, "/tmp/b.wav")                     -- not confirmed yet
  params:set("record_feedback", 50)
  context.clear_engine_calls(); record_buffer(1)
  assert_equal(#recording_calls(context), 0, "no recordBuffer while the load awaits the engine")
  assert_equal(S.lib.buffers.status(1), "loading"); assert_equal(buffers[1].name, "b.wav")
  assert_equal(S.lib.ui_flash.text("header"), "buf 1 loading", "in the header (#878)")
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 2, 0))  -- the load takes effect (0 s, #401)
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 2, 6))  -- b.wav is in
  record_buffer(1)
  assert_equal(#recording_calls(context), 1, "K3 once the length shows records")
  assert_equal(S.lib.buffers.status(1), "dub")
  -- a replace take in the same place is still sent: it is the same take on both sides
  load_buffer(2, "/tmp/c.wav")
  params:set("record_feedback", 0)
  context.clear_engine_calls(); record_buffer(2)
  assert_equal(#recording_calls(context), 1, "a replace take during a load is sent")
  assert_equal(S.lib.buffers.status(2), "recording")
end)

-- #457: the engine reports a take's length, then "ended"; both can arrive
-- before the take's own timer
test("a take whose ended report beats its timer settles at once", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  local S = local_value("S")
  params:set("record_threshold", 3); params:set("record_duration", 4)
  local pending = context.clock.pending_count()
  record_buffer(1)
  context.polls.fire("recordState", record_state_value(1, 0, 1)); context.polls.fire("recordState", record_state_value(1, 1, 1))
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 0, 4)); context.polls.fire("recordState", record_state_value(1, 2, 1))
  assert_equal(S.lib.buffers.status(1), "loaded"); assert_equal(buffers[1].name, "take 1")
  assert_equal(buffers[1].path, scratch_take_path(1)); assert_true(not buffers[1].recording)
  context.clock.run_for(0.11)   -- buffers.data's coalesced write (#566) has run
  assert_equal(context.clock.pending_count(), pending, "no timer or fallback left")
  -- the timer between the length and "ended": "ended" settles it too
  record_buffer(2)
  context.polls.fire("recordState", record_state_value(1, 0, 2)); context.polls.fire("recordState", record_state_value(1, 1, 2))
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, 0, 4))
  wake_buffer_clock(context, 2)                   -- the take's timer: finishing
  assert_equal(S.lib.buffers.status(2), "finishing")
  context.polls.fire("recordState", record_state_value(1, 2, 2))
  assert_equal(S.lib.buffers.status(2), "loaded"); assert_equal(buffers[2].name, "take 2")
  context.clock.run_for(0.11)   -- buffers.data's coalesced write (#566) has run
  assert_equal(context.clock.pending_count(), pending, "no fallback left")
end)

test("a stale recordState report never acts on a newer recording", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  record_buffer(3); clear_buffer(3)  -- record 1, cleared (#1887)
  params:set("record_sync", 3)
  record_buffer(3)
  assert_equal(buffers[3].records_sent, 2)
  context.polls.fire("recordState", record_state_value(1, 1, 3))
  assert_equal(S_record_state(3).phase, "armed", "record 1's report changes nothing")
  context.polls.fire("recordState", record_state_value(2, 1, 3))
  context.polls.fire("recordState", record_state_value(1, 1, 3))
  assert_equal(S_record_state(3).number, 2); assert_equal(S_record_state(3).phase, "recording")
  context.polls.fire("recordState", record_state_value(1, 3, 3))
  assert_true(buffers[3].recording, "a stale cancel changes nothing")
end)

-- Re-based for #1027: the replace the rate makes is a refusal of the
-- overdub, so it flashes in the header (on BUFFER too), never the hint row
test("a playable recording into a 44.1 kHz slot flashes buf <n> replaced in the header", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  context.audio.register("/tmp/cd.wav", {channels = 2, frames = 44100 * 8, rate = 44100})  -- (#1887)
  load_buffer(1, "/tmp/cd.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  assert_equal(buffers[1].sample_rate, 44100, "the header's rate")
  params:set("record_feedback", 50)
  local_value("S").lib.ui_keys.set_ui_page(local_value("UI_PAGES").index.BUFFER)
  record_buffer(1)
  assert_equal(S_record_state(1).kind, "take")
  assert_equal(local_value("S").lib.ui_flash.text("header"), "buf 1 replaced")
  assert_equal(local_value("S").lib.ui_flash.slots.hints.text, nil, "BUFFER's hint row says nothing of it")
end)

test("any_recording and any_armed follow every slot", function()
  local context = load_strata(); finish_startup(context)
  local record = local_value("S").lib.record
  params:set("record_sync", 3)
  record_buffer(1); context.polls.fire("recordState", -32)
  assert_true(record.any_armed()); assert_true(not record.any_recording())
  params:set("record_sync", 1)
  record_buffer(2); context.polls.fire("recordState", -41)
  assert_true(record.any_armed()); assert_true(record.any_recording())
  context.polls.fire("recordState", record_state_value(1, 3, 1))
  assert_true(not record.any_armed(), "slot 1's cancel ends its arming")
  context.polls.fire("recordState", -57)
  assert_true(not record.any_recording(), "slot 2's cancel ends its recording")
end)

test("the record poll starts at init and stops at cleanup", function()
  local context = load_strata(); finish_startup(context)
  assert_true(context.polls.polls.recordState.running)
  cleanup()
  assert_true(not context.polls.polls.recordState.running)
end)


test("a late armed report never regresses a recording", function()
  local context = load_strata(); finish_startup(context)
  params:set("record_sync", 3)
  record_buffer(1)
  context.polls.fire("recordState", record_state_value(1, 1, 1))
  context.polls.fire("recordState", record_state_value(1, 0, 1))
  assert_equal(S_record_state(1).phase, "recording")
end)

-- A 60 s file in slot 1 (standard tier: the slot holds 16 s), started at 12 s
-- and reloaded there, then an armed dub (feedback 50%, a threshold) into it
local DUB_FILE = "/tmp/dub60.wav"
local function arm_dub_over_long_file(context)
  context.audio.register(DUB_FILE, {channels = 2, frames = 2880000, rate = 48000})
  load_buffer(1, DUB_FILE); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 16))
  local_value("S").lib.buffers.set_start(1, 12)
  context.clock.run_for(0.4)                      -- the reload is the slot's load 2
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 2, 0))
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 2, 16))
  params:set("record_feedback", 50); params:set("record_threshold", 2)
  record_buffer(1)
end

test("a canceled dub keeps the file's start, rate and length", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  arm_dub_over_long_file(context)
  record_buffer(1)                                -- K3 again: the armed dub is canceled
  context.polls.fire("recordState", -56)
  assert_equal(buffers[1].start, 12); assert_equal(buffers[1].file_seconds, 60)
  assert_equal(buffers[1].sample_rate, 48000); assert_equal(buffers[1].path, DUB_FILE)
  assert_equal(buffers[1].recording, false)
end)

test("a dub that ends becomes take n with start 0 and no file length", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  arm_dub_over_long_file(context)
  context.polls.fire("recordState", -40); context.polls.fire("recordState", -48)
  assert_equal(buffers[1].name, "take 1"); assert_equal(buffers[1].start, 0)
  assert_equal(buffers[1].file_seconds, nil); assert_equal(buffers[1].sample_rate, nil)
end)

test("a loop recording downgraded by the sample rate is sent with loop 0", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  context.audio.register("/tmp/cd.wav", {channels = 2, frames = 44100 * 8, rate = 44100})  -- (#1887)
  load_buffer(1, "/tmp/cd.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  assert_equal(buffers[1].sample_rate, 44100, "the header's rate")
  params:set("record_loop", 2)
  context.clear_engine_calls(); record_buffer(1)
  assert_equal(recording_calls(context)[1].args[7], 0, "a replace take never loops")
  assert_equal(S_record_state(1).kind, "take"); assert_equal(S_record_state(1).loop, false)
end)

-- #400: a dub into an empty slot is take <n> once it has a length (its path
-- comes at "ended"), so a failed load during it, which the engine answers
-- by canceling the dub and keeping its audio (the state table's row 11),
-- puts back a named slot, never a loaded one named "empty"
test("a failed load during a dub over an empty slot leaves a named slot", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  params:set("record_feedback", 50)
  record_buffer(1)
  context.polls.fire("recordState", record_state_value(1, 1, 1))
  assert_equal(buffers[1].name, "empty", "nothing to name before the engine reports a length")
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 0, 4))
  assert_equal(buffers[1].name, "take 1", "the dub's audio is take 1 once it has a length")
  assert_equal(buffers[1].path, nil, "its file comes at ended"); assert_equal(S.lib.buffers.status(1), "dub")
  load_buffer(1, "/tmp/bad.wav")
  context.polls.fire("recordState", record_state_value(1, 3, 1))   -- canceled by the load
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 4))  -- the slot keeps its audio
  context.polls.fire("bufferLoadFailed", (1 * 2) * 8 + 0)          -- load 1 failed
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 4))
  assert_equal(S.lib.buffers.status(1), "loaded")
  assert_equal(buffers[1].name, "take 1", "named, not empty"); assert_true(not S.lib.buffers.is_free(1))
  assert_equal(buffers[1].path, nil, "no file was written for it")
  -- a dub over a file keeps the file's name until it ends
  load_buffer(2, "/tmp/drone.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 8))
  record_buffer(2); context.polls.fire("recordState", record_state_value(1, 1, 2))
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 12))
  assert_equal(buffers[2].name, "drone.wav")
end)

-- #404 (3): K3 on a dub stops it in the engine and waits for its "ended"
-- report: it never finishes as a replace take does
test("K3 on a dub sends stopRecord and leaves it recording until its ended report", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  load_buffer(1, "/tmp/drone.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  params:set("record_feedback", 50)
  record_buffer(1); context.polls.fire("recordState", record_state_value(1, 1, 1))
  context.clear_engine_calls()
  record_buffer(1)
  assert_equal(#context.calls_named("stopRecord"), 1)
  assert_true(not buffers[1].finishing, "a dub never finishes"); assert_equal(buffers[1].confirm_since, nil)
  assert_equal(S.lib.buffers.status(1), "dub")
  -- (#904: until the fallback, BUFFER_SETTLE.fallback_seconds after K3)
  context.clock.run_for(local_value("BUFFER_SETTLE").fallback_seconds - 1)
  assert_true(buffers[1].recording, "still recording before the fallback")
  context.polls.fire("recordState", record_state_value(1, 2, 1))
  assert_equal(buffers[1].name, "take 1"); assert_true(not buffers[1].recording)
  assert_equal(S.lib.record.clock_role(1), nil, "the report ended the fallback")
  context.clock.run_for(2)
  assert_equal(buffers[1].name, "take 1", "and nothing more happens")
end)

-- #904: a playable recording gets the fallback a replace take has: K3 is
-- never answered by stopRecord alone for good when its report is lost
test("a playable recording with no recordState settles after the fallback", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 4))
  params:set("record_feedback", 50)
  record_buffer(1)
  context.polls.fire("recordState", record_state_value(1, 1, 1))  -- recording; no report follows
  record_buffer(1)
  assert_equal(S.lib.record.clock_role(1), "fallback", "K3 started the fallback")
  context.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds - 1)
  record_buffer(1)  -- K3 again, partway through the fallback (#1885)
  assert_equal(#context.calls_named("stopRecord"), 2)
  assert_equal(S.lib.buffers.status(1), "dub", "the fallback has not run yet")
  context.clock.run_for(1.1)
  assert_equal(S.lib.buffers.status(1), "loaded", "a repeated K3 did not restart it: settled from the last known length")
  assert_equal(buffers[1].name, "take 1"); assert_equal(buffers[1].path, scratch_take_path(1))
  assert_equal(buffers[1].seconds, 4); assert_equal(S.lib.record.state(1), nil)
  assert_equal(S.lib.record.clock_role(1), nil)
  -- the late ended report changes nothing; K3 records again
  context.polls.fire("recordState", record_state_value(1, 2, 1))
  assert_equal(buffers[1].name, "take 1")
  context.clear_engine_calls(); record_buffer(1)
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "K3 records again")
  -- (one stopped while still armed: the next test)
end)

-- #904: a playable recording stopped while still armed, with no report:
-- Lua cannot know whether it started (a synced one records at its beat
-- while the poll is missing) nor whether a take was written (a cancel
-- writes none, and the scratch file may hold an older take), so the slot
-- settles as recorded into with no path, as an unsaved take: it plays, is
-- not restored, and a save keeps it
test("an armed dub's fallback settles as an unsaved take", function()
  local subdir = "armed_dub_fallback_" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  -- an older take of slot 2 on the card, which a restore of the scratch path would bring back
  util.make_dir(_path.audio .. "strata/scratch/")
  h.write_text(scratch_take_path(2), "an older take")
  params:set("record_feedback", 50); params:set("record_threshold", 3)
  load_buffer(2, "/tmp/b.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 6))
  record_buffer(2); assert_equal(S.lib.record.state(2).phase, "armed")
  record_buffer(2)
  context.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.2)
  assert_equal(S.lib.buffers.status(2), "loaded", "it plays, from the last known length")
  assert_equal(buffers[2].name, "take 2", "no longer named for its file")
  assert_equal(buffers[2].path, nil, "and on no path")
  assert_true(not buffers[2].recording)
  local saved = S.lib.data_files.read(S.lib.scenes.scene_data_dir .. "buffers.data")
  assert_equal(saved.paths[2], "", "buffers.data remembers no path for it")
  -- a start afterward restores nothing into it
  cleanup()
  context = load_strata({ data_subdir = subdir }); finish_startup(context)
  for _, call in ipairs(context.calls_named("loadBuffer")) do
    assert_true(call.args[1] ~= 1, "nothing loads into slot 2: " .. tostring(call.args[2]))
  end
  assert_equal(local_value("S").lib.buffers.status(2), "empty", "slot 2 starts empty")
end)

-- #904: a dub that recorded and lost its "ended" report, whose scratch
-- write failed (takeWriteFailed) before its fallback: the fallback's
-- settle reads the take's unsaved flag, so the slot has no path either
test("a takeWriteFailed before a recording dub's fallback leaves the slot with no path", function()
  local subdir = "dub_write_failed_fallback_" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  util.make_dir(_path.audio .. "strata/scratch/")
  h.write_text(scratch_take_path(1), "an older take")
  params:set("record_feedback", 50)
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 4))
  record_buffer(1)
  local number = buffers[1].records_sent
  context.polls.fire("recordState", record_state_value(number, 1, 1))  -- recording
  record_buffer(1)                                                     -- K3; "ended" is lost
  context.polls.fire("takeWriteFailed", -(number * 8.0 + 0))              -- the scratch write failed
  context.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.2)
  assert_equal(S.lib.buffers.status(1), "loaded", "it plays")
  assert_equal(buffers[1].name, "take 1")
  assert_equal(buffers[1].path, nil, "and on no path: its take was not written")
  local saved = S.lib.data_files.read(S.lib.scenes.scene_data_dir .. "buffers.data")
  assert_equal(saved.paths[1], "", "buffers.data remembers no path for it")
  cleanup()
  context = load_strata({ data_subdir = subdir }); finish_startup(context)
  for _, call in ipairs(context.calls_named("loadBuffer")) do
    assert_true(call.args[1] ~= 0, "nothing loads into slot 1: " .. tostring(call.args[2]))
  end
  assert_equal(local_value("S").lib.buffers.status(1), "empty", "slot 1 starts empty")
end)

-- #904: a dub with a length (loop off) gets its fallback when that length
-- has run out, as a replace take's starts at its take's end; a loop, which
-- has no end, keeps the fallback from K3
test("a dub that runs to its length with no report settles after the fallback", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local fallback = S.lib.buffers.BUFFER_SETTLE.fallback_seconds
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 4))
  params:set("record_feedback", 50); params:set("record_duration", 2)
  record_buffer(1)
  assert_equal(S.lib.record.clock_role(1), "take", "the length's timer runs")
  context.polls.fire("recordState", record_state_value(1, 1, 1))  -- recording; no report follows
  context.clock.run_for(2 + 0.05)
  assert_equal(S.lib.record.clock_role(1), "fallback", "the length ran out: the fallback waits")
  assert_equal(S.lib.buffers.status(1), "dub")
  context.clock.run_for(fallback - 0.1)
  assert_equal(S.lib.buffers.status(1), "dub", "not before the fallback")
  context.clock.run_for(0.1)
  assert_equal(S.lib.buffers.status(1), "loaded"); assert_equal(buffers[1].name, "take 1")
  assert_equal(S.lib.record.clock_role(1), nil)
  -- an armed dub's timer starts at its recording report
  params:set("record_threshold", 3)
  load_buffer(2, "/tmp/b.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(2, 1, 6))
  record_buffer(2)
  assert_equal(S.lib.record.clock_role(2), nil, "no timer while armed")
  context.polls.fire("recordState", record_state_value(buffers[2].records_sent, 1, 2))
  assert_equal(S.lib.record.clock_role(2), "take")
  -- its ended report in time ends the timer: nothing more happens
  context.polls.fire("recordState", record_state_value(buffers[2].records_sent, 2, 2))
  assert_equal(S.lib.record.clock_role(2), nil); assert_equal(buffers[2].name, "take 2")
  -- a loop has no end: no timer, its fallback starts at K3
  params:set("record_threshold", 1); params:set("record_loop", 2)
  load_buffer(3, "/tmp/c.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 6))
  record_buffer(3)
  assert_equal(S.lib.buffers.status(3), "loop"); assert_equal(S.lib.record.clock_role(3), nil, "no timer for a loop")
  context.clock.run_for(30)
  assert_equal(S.lib.buffers.status(3), "loop", "a loop runs until K3")
  record_buffer(3)
  assert_equal(S.lib.record.clock_role(3), "fallback")
  context.clock.run_for(fallback + 0.1)
  assert_equal(S.lib.buffers.status(3), "loaded"); assert_equal(buffers[3].name, "take 3")
end)

-- #1382: the engine starts a take only once a sync after the slot's
-- zeroing answers (#1369), asking again with no overall limit, so on a
-- server far behind a take with no delay can start after Lua's fallback
-- (its length and fallback_seconds from the send) has settled the slot.
-- Lua follows the late reports into the state the engine is in: the take
-- records again, then settles on its audio. Each step checks what the slot
-- holds, its clock, what BUFFER shows, the waveform and the record head
local function late_take_state(context, slot)
  local S = local_value("S")
  redraw()
  local state = S.lib.record.state(slot)
  return {status = S.lib.buffers.status(slot), free = S.lib.buffers.is_free(slot),
    phase = state and state.phase, clock = S.lib.record.clock_role(slot),
    rec = h.screen_shows(context, "REC"), dub = h.screen_shows(context, "DUB"),
    arm = h.screen_shows(context, "ARM"), head = S.lib.playheads.record_head(slot),
    peaks = S.lib.waveforms.peaks(slot)}
end

test("a replace take that starts after its fallback is followed by its late reports (#1382)", function()
  local context = load_strata(); finish_startup(context); h.show_page("BUFFER")
  local S = local_value("S")
  local buffers = S.buffers
  local fallback = S.lib.buffers.BUFFER_SETTLE.fallback_seconds
  local function report(slot, seconds)
    context.polls.fire("bufferState", context.polls.buffer_state_value(slot, buffers[slot].loads_sent, seconds))
  end
  load_buffer(1, "/tmp/a.wav"); report(1, 4)
  params:set("record_duration", 2)
  record_buffer(1)
  local number = buffers[1].records_sent
  report(1, 0)                                      -- the engine emptied the slot; its sync waits
  context.clock.run_for(2 + fallback + 0.1)         -- the take's timer, then its fallback
  local state = late_take_state(context, 1)
  assert_equal(state.status, "empty", "the fallback settled the slot from 0 s")
  assert_equal(state.clock, nil); assert_equal(state.phase, nil)
  -- the take starts now
  context.polls.fire("recordState", record_state_value(number, 1, 1))
  state = late_take_state(context, 1)
  assert_equal(state.status, "recording", "Lua follows the engine: the slot records")
  assert_true(not state.free, "and is not free")
  assert_equal(state.phase, "recording"); assert_equal(state.clock, "take", "its timer runs again")
  assert_true(state.rec, "BUFFER shows REC")
  assert_equal(state.head, nil, "a replace take plays nothing: no record head")
  assert_equal(state.peaks, nil, "and no waveform: the engine emptied the slot")
  assert_true(not S.lib.samples.is_bound(1), "unbound while it records")
  context.clock.run_for(2 + 0.05)
  assert_equal(S.lib.buffers.status(1), "finishing", "its length later it finishes")
  -- its length, then its ended report
  report(1, 2)
  context.polls.fire("recordState", record_state_value(number, 2, 1))
  state = late_take_state(context, 1)
  assert_equal(state.status, "loaded", "the slot shows the take's audio")
  assert_equal(buffers[1].name, "take 1"); assert_equal(buffers[1].path, scratch_take_path(1))
  assert_equal(buffers[1].seconds, 2)
  assert_equal(state.clock, nil, "no clock left"); assert_equal(state.phase, nil, "no take left")
  assert_true(not state.rec, "BUFFER no longer shows REC")
  assert_true(S.lib.samples.is_bound(1), "bound to the take's settings")
  assert_true(not S.lib.record.any_recording() and not S.lib.record.any_armed())
  -- a later K3 records again
  context.clear_engine_calls(); record_buffer(1)
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "K3 records again")
end)

test("a stopped take whose late start comes after its fallback finishes, then settles on its audio (#1382)", function()
  local context = load_strata(); finish_startup(context); h.show_page("BUFFER")
  local S = local_value("S")
  local buffers = S.buffers
  local fallback = S.lib.buffers.BUFFER_SETTLE.fallback_seconds
  local function report(slot, seconds)
    context.polls.fire("bufferState", context.polls.buffer_state_value(slot, buffers[slot].loads_sent, seconds))
  end
  params:set("record_duration", 4)
  record_buffer(4); report(4, 0)
  local number = buffers[4].records_sent
  context.clock.run_for(1); record_buffer(4)        -- K3; no report comes
  context.clock.run_for(fallback + 0.1)
  assert_equal(S.lib.buffers.status(4), "empty", "the fallback settled it")
  context.polls.fire("recordState", record_state_value(number, 1, 4))
  local state = late_take_state(context, 4)
  assert_equal(state.status, "finishing", "it was stopped: it finishes, with no new take timer")
  assert_equal(state.clock, "fallback"); assert_true(state.rec, "BUFFER shows REC while it finishes")
  report(4, 0.5)
  context.polls.fire("recordState", record_state_value(number, 2, 4))
  state = late_take_state(context, 4)
  assert_equal(state.status, "loaded"); assert_equal(buffers[4].name, "take 4")
  assert_equal(buffers[4].seconds, 0.5); assert_equal(state.clock, nil); assert_equal(state.phase, nil)
end)

test("a stopped loop dub whose late start comes after its fallback waits for its end (#1382)", function()
  local context = load_strata(); finish_startup(context); h.show_page("BUFFER")
  local S = local_value("S")
  local buffers = S.buffers
  local fallback = S.lib.buffers.BUFFER_SETTLE.fallback_seconds
  params:set("record_feedback", 50); params:set("record_loop", 2)
  record_buffer(2)                                  -- the engine zeroes the empty slot; its sync waits
  local number = buffers[2].records_sent
  context.clock.run_for(1); record_buffer(2)        -- K3; no report comes
  context.clock.run_for(fallback + 0.1)
  assert_true(not buffers[2].recording, "the fallback ended the loop")
  context.polls.fire("recordState", record_state_value(number, 1, 2))
  local state = late_take_state(context, 2)
  assert_equal(state.status, "loop", "Lua follows the engine: the slot records")
  assert_equal(state.clock, "fallback", "it was stopped: its fallback waits, not a new timer")
  assert_true(h.screen_shows(context, "LOOP"), "BUFFER shows LOOP")
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, buffers[2].loads_sent, 1))
  context.polls.fire("recordState", record_state_value(number, 2, 2))
  state = late_take_state(context, 2)
  assert_equal(state.status, "loaded"); assert_equal(buffers[2].name, "take 2")
  assert_equal(buffers[2].path, scratch_take_path(2))
  assert_equal(state.clock, nil); assert_equal(state.phase, nil)
end)

test("a synced take that starts long after its send runs no fallback (#1382)", function()
  local context = load_strata(); finish_startup(context); h.show_page("BUFFER")
  local S = local_value("S")
  local buffers = S.buffers
  local fallback = S.lib.buffers.BUFFER_SETTLE.fallback_seconds
  params:set("record_duration", 2); params:set("record_sync", 2)
  record_buffer(2)
  local number = buffers[2].records_sent
  context.clock.run_for(2 + fallback + 30)          -- the engine's sync is still waiting
  local state = late_take_state(context, 2)
  assert_equal(state.status, "armed", "an armed take has no timer and no fallback")
  assert_equal(state.clock, nil); assert_true(state.arm, "BUFFER shows ARM")
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, buffers[2].loads_sent, 0))
  context.polls.fire("recordState", record_state_value(number, 1, 2))
  state = late_take_state(context, 2)
  assert_equal(state.status, "recording"); assert_equal(state.clock, "take"); assert_true(state.rec)
  context.clock.run_for(2 + 0.05)
  context.polls.fire("bufferState", context.polls.buffer_state_value(2, buffers[2].loads_sent, 2))
  context.polls.fire("recordState", record_state_value(number, 2, 2))
  state = late_take_state(context, 2)
  assert_equal(state.status, "loaded"); assert_equal(buffers[2].name, "take 2")
  assert_equal(buffers[2].path, scratch_take_path(2)); assert_equal(state.clock, nil)
  assert_equal(state.phase, nil); assert_true(not state.rec)
end)

test("an overdub of an empty slot that starts after its fallback is followed by its late reports (#1382)", function()
  local context = load_strata(); finish_startup(context); h.show_page("BUFFER")
  local S = local_value("S")
  local buffers = S.buffers
  local fallback = S.lib.buffers.BUFFER_SETTLE.fallback_seconds
  local function report(slot, seconds)
    context.polls.fire("bufferState", context.polls.buffer_state_value(slot, buffers[slot].loads_sent, seconds))
  end
  params:set("record_feedback", 50); params:set("record_duration", 2)
  record_buffer(3)                                  -- the engine zeroes the empty slot; its sync waits
  local number = buffers[3].records_sent
  context.clock.run_for(2 + fallback + 0.1)         -- the dub's length, then its fallback
  local state = late_take_state(context, 3)
  assert_true(not buffers[3].recording, "the fallback ended the dub")
  assert_equal(state.clock, nil); assert_equal(state.phase, nil)
  -- the dub starts now: its "recording" report, then its length (after its peaks file)
  context.polls.fire("recordState", record_state_value(number, 1, 3))
  state = late_take_state(context, 3)
  assert_equal(state.status, "dub", "Lua follows the engine: the slot records")
  assert_true(not state.free); assert_equal(state.phase, "recording")
  assert_equal(state.clock, "take", "its length's timer runs again")
  assert_true(state.dub, "BUFFER shows DUB")
  assert_true(state.head ~= nil, "the record head moves")
  report(3, 2)
  assert_true(buffers[3].loaded, "loaded once it has a length")
  context.polls.fire("recordState", record_state_value(number, 2, 3))
  state = late_take_state(context, 3)
  assert_equal(state.status, "loaded", "the slot shows the take's audio")
  assert_equal(buffers[3].name, "take 3"); assert_equal(buffers[3].path, scratch_take_path(3))
  assert_equal(buffers[3].seconds, 2)
  assert_equal(state.clock, nil); assert_equal(state.phase, nil); assert_true(not state.dub)
  assert_equal(state.head, nil, "no record head once it has ended")
  assert_true(S.lib.samples.is_bound(3), "bound: it holds audio")
end)

-- #1395: a take's "recording" report is its start, wherever it falls
-- against the take's clocks: before its length (from the send) has run
-- out, while its fallback waits, or after a settle (the fallback's, or a
-- periodic 0 s report's). The take then records for its length from the
-- report, and settles on its audio at "ended"
local function late_report(context, slot, state)
  local buffers = local_value("S").buffers
  context.polls.fire("recordState", record_state_value(buffers[slot].records_sent, state, slot))
end
local function slot_report(context, slot, seconds)
  local buffers = local_value("S").buffers
  context.polls.fire("bufferState", context.polls.buffer_state_value(slot, buffers[slot].loads_sent, seconds))
end

test("a replace take whose recording report arrives while its fallback waits records its length from the report (#1395)", function()
  local context = load_strata(); finish_startup(context); h.show_page("BUFFER")
  local S = local_value("S")
  local buffers = S.buffers
  params:set("record_duration", 4)
  record_buffer(1); slot_report(context, 1, 0)
  context.clock.run_for(6)                          -- the 4 s timer has run out: the fallback waits until 9 s
  assert_equal(S.lib.buffers.status(1), "finishing"); assert_equal(S.lib.record.clock_role(1), "fallback")
  late_report(context, 1, 1)                        -- the engine starts now: it records until 10 s
  local state = late_take_state(context, 1)
  assert_equal(state.status, "recording", "the slot records again"); assert_equal(state.clock, "take")
  assert_true(not state.free); assert_true(state.rec)
  context.clock.run_for(1.5); slot_report(context, 1, 0)   -- a periodic 0 s report while it records
  context.clock.run_for(1.7)                        -- 9.2 s: past the old fallback, the engine still records
  state = late_take_state(context, 1)
  assert_equal(state.status, "recording", "still recording at 9.2 s"); assert_true(not state.free)
  context.clock.run_for(0.85)                       -- 10.05 s: its length from the report has run out
  assert_equal(S.lib.buffers.status(1), "finishing"); assert_equal(S.lib.record.clock_role(1), "fallback")
  slot_report(context, 1, 4); late_report(context, 1, 2)
  state = late_take_state(context, 1)
  assert_equal(state.status, "loaded"); assert_equal(buffers[1].name, "take 1")
  assert_equal(buffers[1].path, scratch_take_path(1)); assert_equal(state.clock, nil); assert_equal(state.phase, nil)
end)

test("a kept dub of an empty slot binds its final length in either receipt order (#1690)", function()
  for _, loss in ipairs({false, true}) do
    for _, length_first in ipairs({false, true}) do
      for _, write_failed in ipairs({false, true}) do
        local c = load_strata(); finish_startup(c)
        local S, slot = local_value("S"), 2
        local b = S.buffers[slot]
        params:set("record_threshold", 2); params:set("record_feedback", 50)
        record_buffer(slot)
        local number = b.records_sent
        if loss then assert_true(S.lib.record.recording_lost(slot)) end
        if length_first then slot_report(c, slot, 2) end
        c.polls.fire("recordState", record_state_value(number, 2, slot))
        if write_failed then c.polls.fire("takeWriteFailed", -(number * 8 + slot - 1)) end
        if not length_first then
          assert_true(not b.loaded and not S.lib.samples.is_bound(slot))
          slot_report(c, slot, 2)
        end
        assert_equal(b.seconds, 2); assert_equal(b.take_number, number)
        assert_equal(b.name, "take 2")
        assert_equal(b.path, not write_failed and scratch_take_path(slot) or nil)
        assert_equal(b.take_unsaved, write_failed)
        assert_true(b.loaded and S.lib.samples.is_bound(slot))
        assert_equal(S.lib.record.state(slot), nil)
        assert_equal(S.lib.record.clock_role(slot), nil)
      end
    end
  end
end)

test("folder fill protects confirmed replacements across their duration fallback (#1701)", function()
  for _, terminal_first in ipairs({false, true}) do
    for _, failed_first in ipairs({false, true}) do
      local c = load_strata(); finish_startup(c)
      local S, slot = local_value("S"), 1
      local b = S.buffers[slot]
      params:set("record_sync", 2); params:set("record_beats", 1); params:set("record_threshold", 2)
      record_buffer(slot)
      local number = b.records_sent
      local function state(code) c.polls.fire("recordState", record_state_value(number, code, slot)) end
      local function fail_write() c.polls.fire("takeWriteFailed", -number * S.constants.NUM_BUFFERS) end
      state(1)
      if failed_first then fail_write() end
      if terminal_first then state(2) end
      c.clock.run_for(S.lib.record.take_length().seconds + S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.2)
      if not terminal_first then
        assert_true(S.lib.buffers.is_free(slot), "a timeout on its own cannot prove a kept recording")
        state(2)
      end
      if not failed_first then fail_write() end
      slot_report(c, slot, 0)
      c.clock.run_for(2 * S.lib.buffers.BUFFER_SETTLE.fallback_seconds)
      local dir = c.audio_dir .. "pending/"
      util.make_dir(dir); assert(io.open(dir .. "one.wav", "wb")):close()
      S.lib.files.note_chosen(dir .. "one.wav"); S.buffer_page.slot = slot
      c.clear_engine_calls(); S.lib.files.fill_empty(); c.clock.run_for(0.1)
      assert_equal(c.calls_named("loadBuffer")[1].args[1], 1, "automatic fill skips the only RAM copy")
      assert_equal(S.lib.record.clock_role(slot), nil, "durable ownership requires no retry clock")
      slot_report(c, slot, 0.5)
      assert_equal(b.take_number, number); assert_equal(b.path, nil)
      assert_true(b.loaded and b.take_unsaved and S.lib.samples.is_bound(slot))
      assert_equal(b.seconds, 0.5)
    end
  end
end)

test("a rejected explicit load restores a replacement already confirmed by the engine (#1701)", function()
  for _, after_fallback in ipairs({false, true}) do
    local c = load_strata(); finish_startup(c)
    local S, slot = local_value("S"), 1
    params:set("record_sync", 2); params:set("record_threshold", 2)
    record_buffer(slot)
    local b, number = S.buffers[slot], S.buffers[slot].records_sent
    c.polls.fire("recordState", record_state_value(number, 1, slot))
    c.polls.fire("recordState", record_state_value(number, 2, slot))
    c.polls.fire("takeWriteFailed", -number * S.constants.NUM_BUFFERS)
    if after_fallback then c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.1) end
    load_buffer(slot, "/tmp/rejected.wav")
    c.polls.fire("bufferLoadFailed", b.loads_sent * 2 * S.constants.NUM_BUFFERS)
    assert_equal(S.lib.buffers.status(slot), "unsettled")
    slot_report(c, slot, 0.5)
    assert_true(b.loaded and b.take_unsaved and S.lib.samples.is_bound(slot))
    assert_equal(b.take_number, number); assert_equal(b.path, nil)
  end
end)

-- Use the public K3 path, the current load's periodic length encoding and
-- the actual folder allocator. A rejection can arrive on either side of ENDED.
for _, order in ipairs({"ended first", "rejected first", "length first", "stale length", "two rejections",
    "two reverse rejections", "accepted file", "emptied", "canceled", "cleared", "new take"}) do
  test("an ending replacement across a file request: " .. order .. " (#1712)", function()
    local c = load_strata(); finish_startup(c)
    local S, slot = local_value("S"), 1
    local b = S.buffers[slot]
    params:set("record_duration", 2); record_buffer(slot)
    local number = b.records_sent
    local function state(code) c.polls.fire("recordState", record_state_value(number, code, slot)) end
    local function reject(load, emptied) c.polls.fire("bufferLoadFailed", (load * 2 + (emptied and 1 or 0)) * 8) end
    state(1); record_buffer(slot)
    load_buffer(slot, "/tmp/first.wav")
    local first = b.loads_sent
    if order == "two rejections" or order == "two reverse rejections" then load_buffer(slot, "/tmp/second.wav") end
    if order == "length first" then slot_report(c, slot, 0.5) end
    if order == "stale length" then c.polls.fire("bufferState", c.polls.buffer_state_value(slot, first-1, 1.75)) end
    if order == "rejected first" then reject(first) end
    if order == "canceled" then state(3) end
    state(2)
    c.polls.fire("takeWriteFailed", -number * 8)
    if order == "accepted file" then
      slot_report(c, slot, 0); slot_report(c, slot, 2)
      state(2)
      assert_equal(b.path, "/tmp/first.wav"); assert_true(not b.take_unsaved); assert_equal(b.seconds, 2)
      return
    end
    if order == "two reverse rejections" then reject(first+1) end
    if order ~= "rejected first" then reject(first, order == "emptied") end
    if order == "two rejections" then reject(first+1) end
    if order == "canceled" or order == "emptied" or order == "cleared" then
      if order == "cleared" then clear_buffer(slot) end
      state(2)
      assert_true(S.lib.buffers.is_free(slot))
      return
    end
    if order == "new take" then
      record_buffer(slot); local successor = b.records_sent
      state(2); assert_equal(S.lib.record.state(slot).number, successor); assert_true(b.recording)
      return
    end
    local dir = c.audio_dir .. "ending-fill/"
    util.make_dir(dir); assert(io.open(dir .. "one.wav", "wb")):close()
    S.lib.files.note_chosen(dir .. "one.wav"); S.buffer_page.slot = slot
    c.clear_engine_calls(); S.lib.files.fill_empty(); c.clock.run_for(0.1)
    assert_equal(c.calls_named("loadBuffer")[1].args[1], 1, "the file goes to slot 2")
    if order ~= "length first" then
      assert_equal(S.lib.buffers.status(slot), "unsettled"); assert_true(not S.lib.samples.is_bound(slot))
      slot_report(c, slot, 0.5)
    end
    assert_true(b.loaded and b.take_unsaved and S.lib.samples.is_bound(slot))
    assert_equal(b.seconds, 0.5); assert_equal(b.take_number, number); assert_equal(b.path, nil)
  end)
end

test("Fill skips a refused file's ending replacement even before its terminal (#1712)", function()
  for _, action in ipairs({"waiting", "write failed", "canceled", "clear", "accepted file", "new take"}) do
    local c = load_strata(); finish_startup(c)
    local S, slot = local_value("S"), 1
    local b = S.buffers[slot]
    record_buffer(slot); late_report(c, slot, 1); record_buffer(slot)
    local number = b.records_sent
    local function original(code) c.polls.fire("recordState", record_state_value(number, code, slot)) end
    load_buffer(slot, "/tmp/no.wav"); c.polls.fire("bufferLoadFailed", b.loads_sent * 16)
    if action == "write failed" then c.polls.fire("takeWriteFailed", -number * 8) end
    if action == "canceled" then original(3); original(2) end
    if action == "clear" then clear_buffer(slot); original(2) end
    if action == "accepted file" then
      load_buffer(slot, "/tmp/real.wav"); slot_report(c, slot, 0); slot_report(c, slot, 2)
      original(2); assert_equal(b.path, "/tmp/real.wav")
    end
    if action == "new take" then record_buffer(slot); original(2); assert_true(b.recording and b.records_sent ~= number) end
    local dir = c.audio_dir .. "pending-terminal/"
    util.make_dir(dir); assert(io.open(dir .. "one.wav", "wb")):close()
    S.lib.files.note_chosen(dir .. "one.wav")
    -- A loaded cursor uses its own folder. Read the new folder from an empty cursor.
    S.buffer_page.slot = 2
    c.clear_engine_calls(); S.lib.files.fill_empty(); c.clock.run_for(0.1)
    local expected = (action == "canceled" or action == "clear") and 0 or 1
    local calls = c.calls_named("loadBuffer")
    assert_equal(#calls, 1, action); assert_equal(calls[1].args[1], expected, action)
    if action == "waiting" or action == "write failed" then
      original(2); slot_report(c, slot, 0.5)
      assert_equal(b.take_number, number); assert_true(b.loaded and S.lib.samples.is_bound(slot))
      assert_equal(b.take_unsaved, action == "write failed")
    end
  end
end)

test("a rejected file cannot give stale or legacy recording identities the slot (#1712)", function()
  local c = load_strata(); finish_startup(c)
  local S, slot = local_value("S"), 1
  local b = S.buffers[slot]
  record_buffer(slot); late_report(c, slot, 1); record_buffer(slot)
  local number = b.records_sent
  load_buffer(slot, "/tmp/bad.wav")
  for _, phase in ipairs({0, 1, 2, 3}) do
    c.polls.fire("recordState", record_state_value(number+1, phase, slot))
    c.polls.fire("recordState", -record_state_value(number, phase, slot))
  end
  c.polls.fire("bufferLoadFailed", b.loads_sent * 16)
  assert_true(not S.lib.buffers.is_free(slot)); assert_true(not b.recording and not b.loaded)
  late_report(c, slot, 2)
  assert_equal(S.lib.buffers.status(slot), "unsettled"); assert_true(not b.recording)
end)

test("rejection preserves an already bound take and its tempo when ENDED follows its length (#1712)", function()
  local c = load_strata(); finish_startup(c)
  local S, slot = local_value("S"), 1
  local b = S.buffers[slot]
  record_buffer(slot); late_report(c, slot, 1); record_buffer(slot)
  slot_report(c, slot, 0.5)
  assert_true(b.loaded and S.lib.samples.is_bound(slot)); assert_true(S.lib.samples.set(slot, "tempo", 111))
  load_buffer(slot, "/tmp/refused.wav")
  late_report(c, slot, 2)
  c.polls.fire("bufferLoadFailed", b.loads_sent * 16)
  assert_true(b.loaded and S.lib.samples.is_bound(slot))
  assert_equal(b.path, scratch_take_path(slot)); assert_equal(S.lib.samples.tempo(slot), 111)
end)

-- A finished recording and an already-bound file can outlive every ordinary
-- pending_loads snapshot. Neither a repeated refusal nor a periodic length
-- identifies any of the newer paths as the owner.
local function settled_source(c, ram)
  local b = local_value("S").buffers[1]
  if ram then
    record_buffer(1); late_report(c, 1, 1); record_buffer(1)
    slot_report(c, 1, 0.5); late_report(c, 1, 2)
    c.polls.fire("takeWriteFailed", -b.records_sent * 8)
    assert_true(b.loaded and b.take_unsaved)
    return nil, 0.5
  end
  local path = c.audio_dir .. "prior.wav"
  local source = assert(io.open("test/fixtures/factory_tool/audio/tone.wav", "rb"))
  local file = assert(io.open(path, "wb"))
  file:write(source:read("*a")); source:close(); file:close()
  load_buffer(1, path); slot_report(c, 1, 0); slot_report(c, 1, 0.25)
  assert_true(b.loaded and local_value("S").lib.samples.is_bound(1))
  return path, 0.25
end

for _, when in ipairs({"before arm receipt", "after cancel", "after length"}) do
  test("an armed replacement inherits prior load refusals " .. when .. " (#1737)", function()
    for _, count in ipairs({1, 7}) do
      local c = load_strata(); finish_startup(c)
      local S = local_value("S"); local b = S.buffers[1]
      settled_source(c, true)
      local original = b.take_number
      assert_true(S.lib.samples.set(1, "tempo", 111))
      for i = 1, count do load_buffer(1, c.audio_dir .. "rejected-" .. i .. ".wav") end
      params:set("record_sync", 3); params:set("record_threshold", 3)
      record_buffer(1)
      local function refuse()
        for n = b.loads_sent, b.loads_sent - count + 1, -1 do
          c.polls.fire("bufferLoadFailed", n * 16)
        end
      end
      if when == "before arm receipt" then refuse() end
      late_report(c, 1, 0); record_buffer(1); late_report(c, 1, 3)
      if when == "after cancel" then refuse() end
      slot_report(c, 1, 0.5)
      if when == "after length" then
        assert_equal(S.lib.buffers.status(1), "unsettled")
        assert_equal(b.path, nil); assert_true(not S.lib.buffers.is_free(1))
        refuse()
      end
      assert_equal(b.path, nil); assert_equal(b.take_number, original)
      assert_true(b.take_unsaved and b.loaded and S.lib.samples.is_bound(1))
      assert_equal(S.lib.samples.tempo(1), 111)
      assert_equal(params:get("buf1_file"), _path.audio); assert_equal(b.seconds, 0.5)
      save_buffers_to_disk()
      assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], "")
    end
  end)
end

-- The crossing forgets the arm's loads: a refusal of a file sent before the
-- arm that comes after the take's "recording" report leaves the take's
-- previous state alone, whichever source, report or refusal (#1885)
test("a pre-arm load refused after the crossing leaves the recording take's previous state (#1885)", function()
  for _, ram in ipairs({false, true}) do
    for _, emptied in ipairs({false, true}) do
      for _, zero in ipairs({false, true}) do
        local c = load_strata(); finish_startup(c)
        local S = local_value("S"); local b = S.buffers[1]
        settled_source(c, ram)
        load_buffer(1, c.audio_dir .. "first.wav")
        params:set("record_sync", 3); params:set("record_threshold", 3)
        record_buffer(1)
        late_report(c, 1, 0); late_report(c, 1, 1)
        if zero then slot_report(c, 1, 0) end
        local before = S.lib.record.state(1).previous
        assert_equal(before.name, "empty"); assert_equal(before.settled_empty, "unverified")
        c.polls.fire("bufferLoadFailed", b.loads_sent * 16 + (emptied and 8 or 0))
        local take = S.lib.record.state(1)
        assert_equal(take.phase, "recording")
        assert_true(take.previous == before)
        assert_equal(take.previous.name, "empty")
      end
    end
  end
end)

test("a refusal retracts its readable selection while an earlier load is undecided (#1737)", function()
  for _, arrival in ipairs({"before provisional loss", "after re-arm", "after cancel"}) do
    local c = load_strata(); finish_startup(c)
    local S = local_value("S"); local b = S.buffers[1]
    local path = c.audio_dir .. "same.wav"
    c.audio.files[path] = {2, 16 * 32000, 32000}
    load_buffer(1, path, 0.125); slot_report(c, 1, 0); slot_report(c, 1, 3)
    load_buffer(1, c.audio_dir .. "unconfirmed.wav")
    load_buffer(1, path, 0.375); slot_report(c, 1, 3)
    params:set("record_sync", 3); params:set("record_threshold", 3)
    record_buffer(1)
    local rejected = b.loads_sent * 16
    if arrival == "before provisional loss" then c.polls.fire("bufferLoadFailed", rejected) end
    assert_true(S.lib.record.recording_lost(1))
    late_report(c, 1, 0)
    if arrival == "after re-arm" then c.polls.fire("bufferLoadFailed", rejected) end
    record_buffer(1); late_report(c, 1, 3); slot_report(c, 1, 3)
    if arrival == "after cancel" then c.polls.fire("bufferLoadFailed", rejected) end
    assert_equal(S.lib.buffers.status(1), "unsettled")
    assert_equal(b.path, nil); assert_true(not S.lib.samples.is_bound(1))
    save_buffers_to_disk(); assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], path)  -- (#2149: the last settled file, never "")
    c.polls.fire("bufferLoadFailed", rejected - 16)
    assert_equal(b.path, path); assert_equal(b.sent_start, 0.125); assert_true(S.lib.samples.is_bound(1))
  end
end)

-- #2112, round 1: the unverified state that refusal leaves is no state Lua
-- can name, so the slot's last settled state stays the file it held, which
-- the fallbacks that save it (#2104, #2107, #2143) keep, never ""
test("an unverified arm state is never the slot's last settled state (#2112)", function()
  local c = load_strata(); finish_startup(c)
  local S = local_value("S"); local b = S.buffers[1]
  local path = c.audio_dir .. "same.wav"
  c.audio.files[path] = {2, 16 * 32000, 32000}
  load_buffer(1, path, 0.125); slot_report(c, 1, 0); slot_report(c, 1, 3)
  load_buffer(1, c.audio_dir .. "unconfirmed.wav")
  load_buffer(1, path, 0.375); slot_report(c, 1, 3)
  params:set("record_sync", 3); params:set("record_threshold", 3)
  record_buffer(1)
  local rejected = b.loads_sent * 16
  late_report(c, 1, 0)
  record_buffer(1); late_report(c, 1, 3); slot_report(c, 1, 3)
  c.polls.fire("bufferLoadFailed", rejected)
  assert_equal(S.lib.buffers.status(1), "unsettled")
  save_buffers_to_disk()   -- remember() notes the settled state
  local settled = b.last_settled_state
  assert_true(settled ~= nil and settled.settled_empty ~= "unverified", "never the unverified state")
  assert_equal(settled.path, path, "the file the slot held")
end)

-- #2149: the same, with the gate's checks answered. While the earlier
-- load's outcome is unknown the slot saves its last settled file, never ""
-- (the engine holds audio); the check that agrees with the slot's count
-- shows every load arrived, so the slot holds the newest load not refused,
-- unconfirmed.wav, with no player action
test("a refused arm's undecided slot saves its last settled file, and a check that agrees ends it (#2149)", function()
  local c = load_strata({ data_subdir = "arm-check-" .. math.random(1, 1e9), paced_engine = true }); finish_startup(c)
  c.clock.run_for(1)
  local S = local_value("S"); local b = S.buffers[1]
  local path, other = c.audio_dir .. "same.wav", c.audio_dir .. "unconfirmed.wav"
  c.audio.files[path] = {2, 16 * 32000, 32000}
  c.audio.files[other] = {2, 5 * 32000, 32000}
  load_buffer(1, path, 0.125); c.clock.run_for(0.2); slot_report(c, 1, 0); slot_report(c, 1, 3)
  c.clock.run_for(4)
  load_buffer(1, other)
  load_buffer(1, path, 0.375); slot_report(c, 1, 3)
  params:set("record_sync", 3); params:set("record_threshold", 3)
  record_buffer(1)
  local rejected = b.loads_sent * 16
  late_report(c, 1, 0)
  record_buffer(1); late_report(c, 1, 3); slot_report(c, 1, 3)
  c.polls.fire("bufferLoadFailed", rejected)
  assert_equal(S.lib.buffers.status(1), "unsettled", "before any check")
  save_buffers_to_disk()
  assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], path, "the last settled file, never \"\"")
  c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)   -- the check, answered
  for _ = 1, 3 do c.clock.run_for(2.25); slot_report(c, 1, 5) end
  assert_equal(S.lib.buffers.status(1), "loaded", "the check ends the wait")
  assert_equal(b.path, other, "the newest load not refused")
  save_buffers_to_disk()
  assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], other)
end)

-- #2149, follow-up: a load over an armed take K3 stopped, refused before
-- the take's "canceled": the slot shows it unverified until the terminal
-- and the length after it, and saves its last settled file meanwhile, never ""
test("a load refused over a stopped armed take saves the last settled file until the take's terminal (#2149)", function()
  local c = load_strata(); finish_startup(c)
  local S = local_value("S"); local b = S.buffers[1]
  local path = settled_source(c, false)
  load_buffer(1, c.audio_dir .. "first.wav")   -- in flight at the arm
  params:set("record_sync", 3); params:set("record_threshold", 3)
  record_buffer(1); late_report(c, 1, 0)
  record_buffer(1)   -- K3: armed, finishing until its "canceled"
  load_buffer(1, c.audio_dir .. "refused.wav")
  c.polls.fire("bufferLoadFailed", b.loads_sent * 16)
  assert_equal(S.lib.buffers.status(1), "unsettled")
  save_buffers_to_disk()
  assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], path, "the last settled file, never \"\"")
  late_report(c, 1, 3); slot_report(c, 1, 0.25)   -- "canceled", then the length
  assert_equal(S.lib.buffers.status(1), "unsettled", "first.wav's outcome still unknown")
  save_buffers_to_disk()
  assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], path)
  c.polls.fire("bufferLoadFailed", (b.loads_sent - 1) * 16)   -- first.wav refused too
  assert_equal(S.lib.buffers.status(1), "loaded"); assert_equal(b.path, path)
end)

test("a delayed replacement supersedes a long file check but still resolves earlier short loads (#1737)", function()
  for _, arrival in ipairs({"before command", "after arm", "after length"}) do
    h.write_performance_active({tier = "high", buffer_seconds = 300, max_grains = 128,
      history_seconds = 60, reason = "high: setting"})
    local c = load_strata(); finish_startup(c)
    local S = local_value("S"); local b = S.buffers[1]
    settled_source(c, true)
    local original = b.take_number
    assert_true(S.lib.samples.set(1, "tempo", 109))
    load_buffer(1, c.audio_dir .. "missing.wav")
    local missing = b.loads_sent
    for i = 1, 2 do
      local path = c.audio_dir .. "long-" .. i .. ".wav"
      c.audio.files[path] = {2, 48000 * 120, 48000}
      load_buffer(1, path); assert_equal(b.checking_load, b.loads_sent)
    end
    params:set("record_sync", 3); params:set("record_threshold", 3)
    if arrival == "before command" then c.polls.fire("bufferLoadFailed", missing * 16) end
    record_buffer(1); late_report(c, 1, 0)
    if arrival == "after arm" then c.polls.fire("bufferLoadFailed", missing * 16) end
    record_buffer(1); late_report(c, 1, 3); slot_report(c, 1, 0.5)
    if arrival == "after length" then
      assert_equal(S.lib.buffers.status(1), "unsettled")
      c.polls.fire("bufferLoadFailed", missing * 16)
    end
    assert_equal(b.take_number, original); assert_true(b.take_unsaved and S.lib.samples.is_bound(1))
    assert_equal(S.lib.samples.tempo(1), 109); assert_equal(b.path, nil)
    save_buffers_to_disk(); assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], "")
  end
end)

test("a checked file's own positive before the new arm needs an outcome, even at the old duration (#1737)", function()
  for _, seconds in ipairs({0.5, 32}) do
    h.write_performance_active({tier = "high", buffer_seconds = 300, max_grains = 128,
      history_seconds = 60, reason = "high: setting"})
    local c = load_strata(); finish_startup(c)
    local S = local_value("S"); local b = S.buffers[1]
    settled_source(c, true)
    load_buffer(1, c.audio_dir .. "short-missing.wav")
    local short = b.loads_sent
    local long = c.audio_dir .. "long.wav"
    c.audio.files[long] = {2, 33 * 32000, 32000}
    load_buffer(1, long, 1); slot_report(c, 1, seconds)
    params:set("record_sync", 3); params:set("record_threshold", 3)
    record_buffer(1); late_report(c, 1, 0); record_buffer(1); late_report(c, 1, 3)
    c.polls.fire("bufferLoadFailed", short * 16); slot_report(c, 1, seconds)
    assert_equal(S.lib.buffers.status(1), "unsettled"); assert_equal(b.take_number, nil)
    assert_true(not S.lib.samples.is_bound(1)); assert_equal(b.path, nil)
    c.polls.fire("bufferLoadFailed", b.loads_sent * 16); slot_report(c, 1, 0.5)
    assert_equal(b.take_number, 1); assert_true(b.take_unsaved and S.lib.samples.is_bound(1))
  end
end)

test("a canceled arm inherits an ending take whose terminal straddles its refused file (#1757)", function()
  for _, order in ipairs({"EWRCL", "RECLW", "RCLWE", "CLEWR", "REWCL"}) do
    local c = load_strata(); finish_startup(c)
    local S = local_value("S"); local b = S.buffers[1]
    params:set("clock_tempo", 111); params:set("record_sync", 3)
    record_buffer(1); late_report(c, 1, 1); record_buffer(1)
    local original = b.records_sent
    load_buffer(1, c.audio_dir .. "refused.wav")
    local file = b.loads_sent
    local function ended() c.polls.fire("recordState", -(original * 4 + 2) * 8) end
    local function failed() c.polls.fire("takeWriteFailed", -original * 8) end
    if order == "EWRCL" then ended(); failed() end
    params:set("clock_tempo", 135); params:set("record_threshold", 3); record_buffer(1)
    local actions = {
      E = ended, W = failed, R = function() c.polls.fire("bufferLoadFailed", file * 16) end,
      C = function() late_report(c, 1, 0); record_buffer(1); late_report(c, 1, 3) end,
      L = function() slot_report(c, 1, 0.39) end,
    }
    for event in order:gmatch(".") do actions[event]() end
    assert_equal(b.take_number, original, order); assert_equal(b.seconds, 0.39)
    assert_true(b.take_unsaved and b.loaded and S.lib.samples.is_bound(1))
    assert_equal(S.lib.samples.tempo(1), 111); assert_equal(b.path, nil)
    assert_equal(params:get("buf1_file"), _path.audio); assert_true(not S.lib.buffers.is_free(1))
    save_buffers_to_disk(); assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], "")
  end
end)

test("an ending take keeps its previously edited sample when a refused file and arm give it back (#1757)", function()
  local c = load_strata(); finish_startup(c)
  local S = local_value("S"); local b = S.buffers[1]
  record_buffer(1); late_report(c, 1, 1); record_buffer(1); slot_report(c, 1, 0.5)
  assert_true(b.loaded and S.lib.samples.set(1, "tempo", 93))
  local old = b.records_sent
  load_buffer(1, c.audio_dir .. "missing.wav")
  c.polls.fire("recordState", -(old * 4 + 2) * 8)
  params:set("record_sync", 3); record_buffer(1); late_report(c, 1, 0)
  c.polls.fire("bufferLoadFailed", b.loads_sent * 16)
  record_buffer(1); late_report(c, 1, 3)
  assert_true(not S.lib.buffers.is_free(1), "waiting for the canceled arm's final length")
  slot_report(c, 1, 0.5)
  assert_equal(b.take_number, old); assert_equal(b.path, scratch_take_path(1))
  assert_equal(S.lib.samples.tempo(1), 93)
  c.polls.fire("takeWriteFailed", -old * 8)
  assert_equal(b.path, nil); assert_true(b.take_unsaved)
  assert_true(S.lib.samples.set(1, "tempo", 97))
  c.polls.fire("recordState", -(old * 4 + 2) * 8); slot_report(c, 1, 0.5)
  assert_equal(S.lib.samples.tempo(1), 97)
end)

test("partial proof of an ending recording reserves RAM and honors superseding owners (#1757)", function()
  for _, action in ipairs({"missing end", "missing refusal", "foreign cancellation", "no audio", "new file", "new recording", "clear"}) do
    local c = load_strata(); finish_startup(c)
    local S = local_value("S"); local b = S.buffers[1]
    record_buffer(1); late_report(c, 1, 1); record_buffer(1)
    local old = b.records_sent
    load_buffer(1, c.audio_dir .. "missing.wav")
    local load = b.loads_sent
    if action ~= "missing end" then c.polls.fire("recordState", -(old * 4 + 2) * 8) end
    params:set("record_sync", 3); record_buffer(1); late_report(c, 1, 0)
    if action ~= "missing refusal" then c.polls.fire("bufferLoadFailed", load * 16) end
    if action == "new recording" then
      late_report(c, 1, 1); record_buffer(1); slot_report(c, 1, 1); late_report(c, 1, 2)
    else
      record_buffer(1)
      if action == "foreign cancellation" then c.polls.fire("recordState", -((b.records_sent + 1) * 4 + 3) * 8)
      else late_report(c, 1, 3) end
      slot_report(c, 1, action == "no audio" and 0 or 0.5)
      if action == "new file" then
        load_buffer(1, c.audio_dir .. "valid.wav"); slot_report(c, 1, 0); slot_report(c, 1, 1)
      elseif action == "clear" then clear_buffer(1) end
    end
    c.polls.fire("recordState", (old * 4 + 2) * 8); c.polls.fire("takeWriteFailed", -old * 8)
    if action == "missing end" or action == "missing refusal" then
      assert_equal(S.lib.buffers.status(1), "unsettled"); assert_equal(b.path, nil)
      assert_true(not S.lib.samples.is_bound(1)); assert_true(not S.lib.buffers.is_free(1))
    elseif action == "foreign cancellation" then
      assert_equal(S.lib.buffers.status(1), "finishing"); assert_true(not S.lib.samples.is_bound(1))
      assert_equal(b.path, nil); save_buffers_to_disk()
      assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], "")
    elseif action == "new recording" then
      assert_equal(b.take_number, b.records_sent); assert_equal(b.path, scratch_take_path(1))
    elseif action == "new file" then assert_equal(b.path, c.audio_dir .. "valid.wav")
    else assert_true(S.lib.buffers.is_free(1)); assert_equal(b.take_number, nil) end
  end
end)

test("two refused files on either side of an arm return the proven predecessor (#1739)", function()
  for _, order in ipairs({"ACLB", "BCLA", "LABC", "BACL"}) do
    local c = load_strata(); finish_startup(c)
    local S = local_value("S"); local b = S.buffers[1]
    settled_source(c, true)
    local original = b.take_number
    assert_true(S.lib.samples.set(1, "tempo", 111))
    load_buffer(1, c.audio_dir .. "first.wav")
    local first = b.loads_sent
    params:set("record_sync", 3); params:set("record_threshold", 3)
    record_buffer(1); late_report(c, 1, 0)
    load_buffer(1, c.audio_dir .. "second.wav")
    local actions = {
      A = function() c.polls.fire("bufferLoadFailed", first * 16) end,
      B = function() c.polls.fire("bufferLoadFailed", (first + 1) * 16) end,
      C = function() late_report(c, 1, 3) end,
      L = function() slot_report(c, 1, 0.5) end,
    }
    for event in order:gmatch("%u") do actions[event]() end
    assert_equal(b.take_number, original, order); assert_equal(b.seconds, 0.5)
    assert_true(b.take_unsaved and b.loaded and S.lib.samples.is_bound(1))
    assert_equal(S.lib.samples.tempo(1), 111); assert_equal(S.lib.buffers.status(1), "loaded")
    assert_equal(params:get("buf1_file"), _path.audio); assert_equal(b.path, nil)
    save_buffers_to_disk(); assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], "")
  end
end)

test("a refused post-arm file waits for the missing owner proofs and yields to a successor (#1739)", function()
  for _, event in ipairs({"missing A", "missing cancellation", "missing length", "accepted B",
      "emptied B", "new take", "new file", "clear"}) do
    local c = load_strata(); finish_startup(c)
    local S = local_value("S"); local b = S.buffers[1]
    settled_source(c, true)
    load_buffer(1, c.audio_dir .. "first.wav")
    local first = b.loads_sent
    params:set("record_sync", 3); record_buffer(1); late_report(c, 1, 0)
    local arm = b.records_sent
    local file = c.audio_dir .. "second.wav"
    c.audio.files[file] = {2, 32000, 32000}
    load_buffer(1, file, 0.125)
    if event ~= "missing A" then c.polls.fire("bufferLoadFailed", first * 16) end
    if event ~= "missing cancellation" then late_report(c, 1, 3) end
    if event == "accepted B" then
      slot_report(c, 1, 0); slot_report(c, 1, 0.875)
    else
      c.polls.fire("bufferLoadFailed", b.loads_sent * 16 + (event == "emptied B" and 8 or 0))
      if event ~= "missing length" then slot_report(c, 1, event == "emptied B" and 0 or 0.5) end
    end
    if event:match("^missing") then
      c.polls.fire("recordState", -((arm + 1) * 4 + 3) * 8)
      c.polls.fire("recordState", (arm * 4 + 3) * 8)
      assert_equal(S.lib.buffers.status(1), "unsettled", event)
      assert_true(not S.lib.buffers.is_free(1)); assert_equal(b.path, nil)
      assert_true(not S.lib.samples.is_bound(1)); assert_equal(b.take_number, nil)
    elseif event == "new take" then
      params:set("record_sync", 1); record_buffer(1); late_report(c, 1, 1); record_buffer(1)
      slot_report(c, 1, 2); late_report(c, 1, 2)
    elseif event == "new file" then
      file = c.audio_dir .. "new.wav"
      load_buffer(1, file); slot_report(c, 1, 0); slot_report(c, 1, 1)
    elseif event == "clear" then clear_buffer(1) end
    c.polls.fire("bufferLoadFailed", first * 16)
    if event == "new take" then
      assert_equal(b.take_number, b.records_sent); assert_equal(b.path, scratch_take_path(1))
    elseif event == "accepted B" or event == "new file" then
      assert_equal(b.path, file); assert_true(b.loaded and S.lib.samples.is_bound(1))
      if event == "accepted B" then assert_equal(b.sent_start, 0.125); assert_equal(b.sample_rate, 32000) end
    elseif event == "emptied B" or event == "clear" then
      assert_true(S.lib.buffers.is_free(1)); assert_true(not S.lib.samples.is_bound(1))
    end
  end
end)

test("a confirmed file keeps its start and sample rate across an arm and earlier refusals (#1737)", function()
  local c = load_strata(); finish_startup(c)
  local S = local_value("S"); local b = S.buffers[1]
  settled_source(c, true)
  local path = c.audio_dir .. "selected.wav"
  c.audio.files[path] = {2, 32 * 32000, 32000}
  load_buffer(1, path, 0.125); slot_report(c, 1, 0); slot_report(c, 1, 2)
  assert_true(S.lib.samples.set(1, "tempo", 93))
  local accepted, refused_loads = b.loads_sent, 7
  for i = 1, refused_loads do load_buffer(1, c.audio_dir .. "refused-" .. i .. ".wav") end
  params:set("record_sync", 3); params:set("record_threshold", 3)
  record_buffer(1)
  for i = 1, refused_loads do c.polls.fire("bufferLoadFailed", (accepted + i) * 16) end
  late_report(c, 1, 0); record_buffer(1); late_report(c, 1, 3); slot_report(c, 1, 2)
  assert_equal(b.path, path); assert_equal(params:get("buf1_file"), path)
  assert_equal(b.sent_start, 0.125); assert_equal(b.sample_rate, 32000)
  assert_equal(b.take_number, nil); assert_true(not b.take_unsaved)
  assert_true(S.lib.samples.is_bound(1)); assert_equal(S.lib.samples.tempo(1), 93)
  save_buffers_to_disk(); assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], path)
end)

test("a predecessor's refusal cannot claim a crossed take, explicit successor or prepared empty slot (#1737)", function()
  for _, successor in ipairs({"crossing", "kept with missed crossing", "prepared cancel", "new file", "clear"}) do
    local c = load_strata(); finish_startup(c)
    local S = local_value("S"); local b = S.buffers[1]
    settled_source(c, true)
    load_buffer(1, c.audio_dir .. "refused.wav")
    local refusal = b.loads_sent * 16
    params:set("record_sync", 3); params:set("record_threshold", 3)
    record_buffer(1); late_report(c, 1, 0)
    if successor == "crossing" or successor == "kept with missed crossing" then
      slot_report(c, 1, 0)
      if successor == "crossing" then late_report(c, 1, 1) end
      slot_report(c, 1, 2); late_report(c, 1, 2); slot_report(c, 1, 2)
      c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.confirm_seconds + 0.01); slot_report(c, 1, 2)
    elseif successor == "prepared cancel" then
      record_buffer(1); late_report(c, 1, 3); slot_report(c, 1, 0)
    elseif successor == "new file" then
      load_buffer(1, c.audio_dir .. "new.wav"); slot_report(c, 1, 0); slot_report(c, 1, 2)
    else
      clear_buffer(1)
    end
    c.polls.fire("bufferLoadFailed", refusal)
    if successor == "crossing" or successor == "kept with missed crossing" then
      assert_equal(b.take_number, b.records_sent); assert_equal(b.path, scratch_take_path(1))
    elseif successor == "new file" then
      assert_equal(b.path, c.audio_dir .. "new.wav")
    else
      assert_true(S.lib.buffers.is_free(1)); assert_true(not S.lib.samples.is_bound(1))
    end
  end
end)

for _, ram in ipairs({false, true}) do
  for _, reverse in ipairs({false, true}) do
    test("a settled " .. (ram and "RAM take" or "file") .. " outlives 25 refused loads "
      .. (reverse and "newest first" or "oldest first") .. " (#1716)", function()
      local c = load_strata(); finish_startup(c)
      local S, slot = local_value("S"), 1
      local b = S.buffers[slot]
      local path, seconds = settled_source(c, ram)
      local old_number = b.take_number
      local first = b.loads_sent + 1
      for i = 1, 25 do load_buffer(slot, c.audio_dir .. "refused-" .. i .. ".wav") end
      assert_true(#b.pending_loads <= S.lib.buffers.BUFFER_SETTLE.tracked_loads)
      for i = 1, 25 do
        local receipt = (first + (reverse and 25-i or i-1)) * 16
        c.polls.fire("bufferLoadFailed", receipt); c.polls.fire("bufferLoadFailed", receipt)
        if b.load_rollback then
          assert_true(#b.load_rollback.rejected <= S.lib.buffers.BUFFER_SETTLE.tracked_loads)
        end
      end
      slot_report(c, slot, seconds)
      assert_equal(b.path, path); assert_equal(b.take_number, old_number)
      assert_equal(b.take_unsaved, ram); assert_equal(b.seconds, seconds)
      assert_equal(S.lib.buffers.status(slot), "loaded"); assert_true(S.lib.samples.is_bound(slot))
      assert_equal(params:get("buf1_file"), path or _path.audio)
      local dir = c.audio_dir
      util.make_dir(dir); assert(io.open(dir .. "other.wav", "wb")):close()
      S.lib.files.note_chosen(dir .. "other.wav"); S.buffer_page.slot = slot
      c.clear_engine_calls(); S.lib.files.fill_empty(); c.clock.run_for(0.1)
      assert_equal(c.calls_named("loadBuffer")[1].args[1], 1, "Fill starts at slot 2")
      save_buffers_to_disk()
      assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[slot], path or "")
    end)
  end
end

test("a newer file's zero and audio survive later refusals until its own outcome (#1716)", function()
  for _, emptied in ipairs({false, true}) do
    local c = load_strata(); finish_startup(c)
    local S = local_value("S"); local b = S.buffers[1]
    settled_source(c, true)
    local take = b.take_number
    load_buffer(1, c.audio_dir .. "new.wav")
    local accepted = b.loads_sent
    slot_report(c, 1, 0); slot_report(c, 1, 1)
    for i = 1, 12 do load_buffer(1, c.audio_dir .. "refused-" .. i .. ".wav") end
    -- Interleave the two ends, including duplicate reports.
    for i = 1, 6 do
      c.polls.fire("bufferLoadFailed", (accepted + i) * 16)
      c.polls.fire("bufferLoadFailed", (accepted + 13 - i) * 16)
      c.polls.fire("bufferLoadFailed", (accepted + i) * 16)
    end
    assert_equal(b.path, c.audio_dir .. "new.wav"); assert_equal(b.seconds, 1)
    assert_true(b.loaded and not b.take_unsaved and S.lib.samples.is_bound(1))
    c.polls.fire("bufferLoadFailed", accepted * 16 + (emptied and 8 or 0))
    assert_equal(b.path, nil)
    if emptied then
      assert_true(S.lib.buffers.is_free(1))
    else
      assert_equal(b.seconds, 0.5); assert_equal(b.take_number, take); assert_true(b.take_unsaved)
    end
  end
end)

test("partial refusal receipts reserve settled audio and explicit successors remain authoritative (#1716)", function()
  for _, successor in ipairs({"file", "clear", "take", "emptied"}) do
    local c = load_strata(); finish_startup(c)
    local S = local_value("S"); local b = S.buffers[1]
    settled_source(c, true)
    local first = b.loads_sent + 1
    for i = 1, 10 do load_buffer(1, c.audio_dir .. "refused-" .. i .. ".wav") end
    -- One aged-out request has no receipt. A fresh positive length alone
    -- must neither identify its file nor make the RAM available to Fill.
    for i = 10, 2, -1 do c.polls.fire("bufferLoadFailed", (first+i-1) * 16) end
    slot_report(c, 1, 0.5)
    assert_equal(S.lib.buffers.status(1), "unsettled"); assert_equal(b.path, nil)
    assert_true(not S.lib.buffers.is_free(1))
    if successor == "file" then
      load_buffer(1, c.audio_dir .. "accepted.wav"); slot_report(c, 1, 0); slot_report(c, 1, 1)
    elseif successor == "clear" then
      clear_buffer(1)
    elseif successor == "take" then
      record_buffer(1); late_report(c, 1, 1); record_buffer(1)
      slot_report(c, 1, 1); late_report(c, 1, 2)
    else
      c.polls.fire("bufferLoadFailed", first * 16 + 8)
    end
    c.polls.fire("bufferLoadFailed", first * 16)
    if successor == "file" then
      assert_equal(b.path, c.audio_dir .. "accepted.wav"); assert_equal(b.seconds, 1)
    elseif successor == "take" then
      assert_equal(b.path, scratch_take_path(1)); assert_equal(b.take_number, b.records_sent)
    else
      assert_true(S.lib.buffers.is_free(1)); assert_equal(b.path, nil)
    end
  end
end)

test("a series of rejected files preserves the known duration and the sole RAM copy (#1712)", function()
  for _, sequence in ipairs({{1,2,3,4,5,6}, {6,5,4,3,2,1}, {2,4,6,3,5,1}}) do
    local c = load_strata(); finish_startup(c)
    local S, slot = local_value("S"), 1
    local b = S.buffers[slot]
    record_buffer(slot); late_report(c, slot, 1); record_buffer(slot)
    local first = b.loads_sent + 1
    for index = 1, 6 do
      load_buffer(slot, "/tmp/rejected-" .. index .. ".wav")
      if index == 1 then slot_report(c, slot, 0.5) end
    end
    late_report(c, slot, 2); c.polls.fire("takeWriteFailed", -b.records_sent * 8)
    for _, index in ipairs(sequence) do
      local receipt = (first + index - 1) * 16
      c.polls.fire("bufferLoadFailed", receipt); c.polls.fire("bufferLoadFailed", receipt)
    end
    assert_equal(b.seconds, 0.5); assert_equal(b.take_number, b.records_sent)
    assert_true(b.loaded and b.take_unsaved and S.lib.samples.is_bound(slot))
    assert_equal(b.path, nil)
  end
end)

test("fragmented file rejections reserve uncertain audio until an explicit successor (#1712)", function()
  local c = load_strata(); finish_startup(c)
  local S, slot = local_value("S"), 1
  local b = S.buffers[slot]
  record_buffer(slot); late_report(c, slot, 1); record_buffer(slot)
  local first, limit = b.loads_sent + 1, S.lib.buffers.BUFFER_SETTLE.tracked_loads
  local count = 2 * (limit + 1)
  for i = 1, count do load_buffer(slot, "/tmp/bad-" .. i .. ".wav") end
  late_report(c, slot, 2); c.polls.fire("takeWriteFailed", -b.records_sent * 8)
  for _, start in ipairs({1, 2}) do
    for i = start, count, 2 do c.polls.fire("bufferLoadFailed", (first + i - 1) * 16) end
  end
  slot_report(c, slot, 0.5)
  assert_equal(S.lib.buffers.status(slot), "unsettled"); assert_equal(b.path, nil)
  assert_true(not S.lib.samples.is_bound(slot))
  local dir = c.audio_dir .. "ambiguous/"
  util.make_dir(dir); assert(io.open(dir .. "one.wav", "wb")):close()
  S.lib.files.note_chosen(dir .. "one.wav"); S.buffer_page.slot = slot
  c.clear_engine_calls(); S.lib.files.fill_empty(); c.clock.run_for(0.1)
  assert_equal(c.calls_named("loadBuffer")[1].args[1], 1)
  load_buffer(slot, "/tmp/accepted.wav"); slot_report(c, slot, 0); slot_report(c, slot, 2)
  late_report(c, slot, 2); c.polls.fire("bufferLoadFailed", first * 16)
  assert_true(b.loaded and S.lib.samples.is_bound(slot)); assert_equal(b.path, "/tmp/accepted.wav")
  clear_buffer(slot); assert_true(S.lib.buffers.is_free(slot))
end)

test("a bound newer file survives a contiguous run of rejected loads over a recording (#1712)", function()
  for _, outcome in ipairs({2, 3}) do
    local c = load_strata(); finish_startup(c)
    local S, slot = local_value("S"), 1
    local b = S.buffers[slot]
    record_buffer(slot); late_report(c, slot, 1); record_buffer(slot)
    load_buffer(slot, "/tmp/accepted.wav")
    slot_report(c, slot, 0); slot_report(c, slot, 2)
    late_report(c, slot, outcome)
    local first = b.loads_sent + 1
    for i = 1, 6 do load_buffer(slot, "/tmp/no" .. i .. ".wav") end
    for i = 1, 6 do c.polls.fire("bufferLoadFailed", (first + i - 1) * 16) end
    assert_equal(b.path, "/tmp/accepted.wav"); assert_true(b.loaded and S.lib.samples.is_bound(slot))
    assert_equal(b.seconds, 2); assert_true(not b.take_unsaved)
  end
end)

test("a kept take that settled at zero survives multiple rejected files (#1712)", function()
  local c = load_strata(); finish_startup(c)
  local S, slot = local_value("S"), 1
  local b = S.buffers[slot]
  record_buffer(slot); late_report(c, slot, 1); record_buffer(slot)
  late_report(c, slot, 2); c.polls.fire("takeWriteFailed", -b.records_sent * 8)
  c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.2)
  assert_equal(S.lib.buffers.status(slot), "unsettled")
  local first = b.loads_sent + 1
  for i = 1, 6 do load_buffer(slot, "/tmp/bad" .. i .. ".wav") end
  for i = 1, 6 do c.polls.fire("bufferLoadFailed", (first + i - 1) * 16) end
  slot_report(c, slot, 0.5)
  assert_equal(b.path, nil); assert_equal(b.take_number, b.records_sent)
  assert_true(b.loaded and b.take_unsaved and S.lib.samples.is_bound(slot))
end)

-- #1885: a refused load that gives back a kept take at 0 s keeps it
-- retained, so the next refused load still follows its final length
test("a kept take given back at zero follows its final length through the next refused file (#1712)", function()
  local c = load_strata(); finish_startup(c)
  local S, slot = local_value("S"), 1
  local b = S.buffers[slot]
  record_buffer(slot); late_report(c, slot, 1); record_buffer(slot)
  late_report(c, slot, 2)
  c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.2)
  load_buffer(slot, "/tmp/bad1.wav"); c.polls.fire("bufferLoadFailed", b.loads_sent * 16)
  assert_equal(S.lib.buffers.status(slot), "unsettled", "given back at 0 s")
  load_buffer(slot, "/tmp/bad2.wav")
  slot_report(c, slot, 0.5)  -- the take's final length, under the second file
  c.polls.fire("bufferLoadFailed", b.loads_sent * 16)
  assert_equal(b.take_number, b.records_sent); assert_equal(b.seconds, 0.5)
  assert_equal(b.path, scratch_take_path(slot))
  assert_true(b.loaded and S.lib.samples.is_bound(slot), "the take's final length is followed")
end)

test("a waiting kept replacement yields only to its owner or an explicit successor (#1701)", function()
  for _, action in ipairs({"clear", "load", "record", "cancel", "formerly canceled"}) do
    local c = load_strata(); finish_startup(c)
    local S, slot = local_value("S"), 1
    local b = S.buffers[slot]
    params:set("record_sync", 2); params:set("record_threshold", 2)
    record_buffer(slot)
    local number = b.records_sent
    local function state(code) c.polls.fire("recordState", record_state_value(number, code, slot)) end
    if action == "formerly canceled" then
      state(0); record_buffer(slot); state(3); slot_report(c, slot, 0)
      state(2)
      assert_true(S.lib.buffers.is_free(slot), "late kept receipt cannot revive an actual cancellation")
    else
      state(1); state(2)
      c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.1)
      assert_equal(S.lib.buffers.status(slot), "unsettled")
      if action == "clear" then clear_buffer(slot)
      elseif action == "load" then load_buffer(slot, "/tmp/explicit.wav")
      elseif action == "record" then record_buffer(slot)
      else state(3) end
      state(1); state(2)
      if action == "clear" then assert_true(S.lib.buffers.is_free(slot))
      elseif action == "load" then
        slot_report(c, slot, 0); slot_report(c, slot, 1)
        assert_equal(b.path, "/tmp/explicit.wav")
      elseif action == "record" then assert_equal(S.lib.record.state(slot).number, number + 1)
      else
        assert_equal(S.lib.buffers.status(slot), "unsettled")
        slot_report(c, slot, 0.5); assert_equal(b.path, scratch_take_path(slot))
        assert_true(b.loaded and S.lib.samples.is_bound(slot))
      end
    end
  end
end)

test("an ended dub after its duration timeout protects its audio until the final length (#1695)", function()
  for _, length_first in ipairs({false, true}) do
    local c = load_strata(); finish_startup(c)
    local S = local_value("S")
    local b = S.buffers[1]
    params:set("record_feedback", 50); params:set("record_threshold", 2); params:set("record_duration", 2)
    record_buffer(1)
    local number = b.records_sent
    c.polls.fire("recordState", record_state_value(number, 1, 1))
    c.clock.run_for(2 + S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.1)
    assert_true(S.lib.buffers.is_free(1), "the fallback alone cannot establish captured audio")
    if length_first then slot_report(c, 1, 2) end
    c.polls.fire("recordState", record_state_value(number, 2, 1))
    c.polls.fire("takeWriteFailed", -number * S.constants.NUM_BUFFERS)
    local dir = c.audio_dir .. "keep-dub/"
    util.make_dir(dir); assert(io.open(dir .. "one.wav", "wb")):close()
    S.lib.files.note_chosen(dir .. "one.wav")
    S.buffer_page.slot = 1; c.clear_engine_calls()
    S.lib.files.fill_empty(); c.clock.run_for(0.1)
    assert_equal(c.calls_named("loadBuffer")[1].args[1], 1, "fill uses the next empty slot")
    if not length_first then slot_report(c, 1, 2) end
    assert_true(b.loaded and b.take_unsaved and S.lib.samples.is_bound(1))
    assert_equal(b.path, nil); assert_equal(b.take_number, number)
    assert_true(S.lib.samples.set(1, "tempo", 111))
    c.polls.fire("recordState", record_state_value(number, 2, 1))
    assert_equal(S.lib.samples.tempo(1), 111)
  end
end)

test("a late playable length respects cancellation, clear, load and a newer recording (#1690)", function()
  for _, action in ipairs({"cancel", "clear", "load", "record"}) do
    local c = load_strata(); finish_startup(c)
    local S, slot = local_value("S"), 2
    local b = S.buffers[slot]
    params:set("record_feedback", 50); params:set("record_threshold", 2)
    record_buffer(slot)
    local old = b.records_sent
    c.polls.fire("recordState", record_state_value(old, action == "cancel" and 3 or 2, slot))
    if action == "clear" then clear_buffer(slot)
    elseif action == "load" then load_buffer(slot, "/tmp/new.wav")
    elseif action == "record" then params:set("record_feedback", 0); record_buffer(slot) end
    local next_owner = S.lib.record.state(slot)
    c.polls.fire("recordState", record_state_value(old, 2, slot))
    slot_report(c, slot, 2)
    if action == "load" then
      assert_equal(b.path, "/tmp/new.wav")
    elseif action == "record" then
      assert_equal(S.lib.record.state(slot), next_owner)
      assert_equal(next_owner.number, old + 1)
      assert_true(not S.lib.samples.is_bound(slot))
    else
      assert_true(not b.loaded and not S.lib.samples.is_bound(slot), action)
      assert_equal(b.path, nil, action)
      assert_true(b.take_number ~= old, action)
    end
  end
end)

test("a dub of an empty slot whose recording report arrives while its fallback waits records its length from the report (#1395)", function()
  local context = load_strata(); finish_startup(context); h.show_page("BUFFER")
  local S = local_value("S")
  local buffers = S.buffers
  params:set("record_feedback", 50); params:set("record_duration", 4)
  record_buffer(3)
  context.clock.run_for(6)
  assert_equal(S.lib.record.clock_role(3), "fallback", "its length ran out: the fallback waits")
  late_report(context, 3, 1); slot_report(context, 3, 4)
  local state = late_take_state(context, 3)
  assert_equal(state.status, "dub"); assert_equal(state.clock, "take", "its length's timer runs from the report")
  assert_true(state.dub); assert_true(state.head ~= nil)
  context.clock.run_for(3.2)                        -- 9.2 s: past the old fallback, the engine still dubs
  state = late_take_state(context, 3)
  assert_equal(state.status, "dub", "still a dub at 9.2 s")
  assert_true(buffers[3].path ~= scratch_take_path(3), "no scratch path before the engine has written it")
  context.clock.run_for(0.8)
  late_report(context, 3, 2)
  state = late_take_state(context, 3)
  assert_equal(state.status, "loaded"); assert_equal(buffers[3].name, "take 3")
  assert_equal(buffers[3].path, scratch_take_path(3)); assert_equal(state.clock, nil)
end)

test("a replace take whose recording report comes before its length has run out records its length from the report (#1395)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("record_duration", 4)
  record_buffer(1); slot_report(context, 1, 0)
  context.clock.run_for(3)
  late_report(context, 1, 1)                        -- the engine records from 3 s to 7 s
  assert_equal(S.lib.record.clock_role(1), "take")
  context.clock.run_for(2.5); slot_report(context, 1, 0)   -- 5.5 s: a periodic 0 s report
  assert_equal(S.lib.buffers.status(1), "recording", "not finishing at 4 s, so the 0 s report settles nothing")
  context.clock.run_for(1.55)                       -- 7.05 s
  assert_equal(S.lib.buffers.status(1), "finishing")
  slot_report(context, 1, 4)
  assert_equal(S.lib.buffers.status(1), "loaded"); assert_equal(local_value("S").buffers[1].name, "take 1")
end)

test("a replace take settled empty by a periodic report follows its late recording report (#1395)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local buffers = S.buffers
  params:set("record_duration", 4)
  record_buffer(1); slot_report(context, 1, 0)
  context.clock.run_for(5.5); slot_report(context, 1, 0)   -- finishing since 4 s: the 0 s report settles it
  assert_equal(S.lib.buffers.status(1), "empty"); assert_equal(S.lib.record.clock_role(1), nil)
  late_report(context, 1, 1)
  assert_equal(S.lib.buffers.status(1), "recording", "Lua follows the engine"); assert_true(not S.lib.buffers.is_free(1))
  assert_equal(S.lib.record.clock_role(1), "take")
  context.clock.run_for(2); slot_report(context, 1, 0)
  assert_equal(S.lib.buffers.status(1), "recording", "a 0 s report while it records settles nothing")
  context.clock.run_for(2.05); slot_report(context, 1, 4); late_report(context, 1, 2)
  assert_equal(S.lib.buffers.status(1), "loaded"); assert_equal(buffers[1].name, "take 1")
  assert_equal(S.lib.record.clock_role(1), nil)
end)

test("a replace take its fallback settled from a stale length follows its late recording report (#1395)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local buffers = S.buffers
  local fallback = S.lib.buffers.BUFFER_SETTLE.fallback_seconds
  params:set("record_duration", 4)
  record_buffer(1); slot_report(context, 1, 3)      -- a report of 3 s while it records
  context.clock.run_for(4 + fallback + 0.1)         -- the fallback settles from that length
  assert_equal(S.lib.buffers.status(1), "loaded"); assert_equal(buffers[1].name, "take 1")
  late_report(context, 1, 1)                        -- the engine starts now
  assert_equal(S.lib.buffers.status(1), "recording", "Lua follows the engine")
  assert_true(not S.lib.buffers.is_free(1)); assert_equal(S.lib.record.clock_role(1), "take")
  assert_equal(buffers[1].path, nil, "no scratch path before the engine has written it")
  context.clock.run_for(4.05); slot_report(context, 1, 4); late_report(context, 1, 2)
  assert_equal(S.lib.buffers.status(1), "loaded"); assert_equal(buffers[1].name, "take 1")
  assert_equal(buffers[1].path, scratch_take_path(1)); assert_equal(S.lib.record.clock_role(1), nil)
end)

test("a stopped take's recording report while its fallback waits leaves the fallback as it is (#1395)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("record_duration", 4)
  record_buffer(1); slot_report(context, 1, 0)
  context.clock.run_for(1); record_buffer(1)        -- K3: the fallback waits until 6 s
  context.clock.run_for(2); late_report(context, 1, 1)
  assert_equal(S.lib.buffers.status(1), "finishing", "stopped: it finishes")
  assert_equal(S.lib.record.clock_role(1), "fallback")
  slot_report(context, 1, 0.2)
  assert_equal(S.lib.buffers.status(1), "loaded", "its length settles it")
end)

test("a late report after a load or a clear sent while the take still waits changes nothing (#1395)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  params:set("record_duration", 4)
  for slot = 1, 4 do record_buffer(slot); slot_report(context, slot, 0) end
  context.clock.run_for(2)
  load_buffer(1, "/tmp/a.wav"); clear_buffer(2)    -- while recording
  context.clock.run_for(4)
  load_buffer(3, "/tmp/c.wav"); clear_buffer(4)    -- while the fallback waits
  for slot = 1, 4 do late_report(context, slot, 1) end
  assert_equal(S.lib.buffers.status(1), "loading"); assert_equal(S.lib.buffers.status(3), "loading")
  assert_equal(S.lib.buffers.status(2), "empty"); assert_equal(S.lib.buffers.status(4), "empty")
  for slot = 1, 4 do
    assert_equal(S.lib.record.state(slot), nil, "slot " .. slot .. ": no take")
    assert_true(S.lib.record.clock_role(slot) ~= "take", "slot " .. slot .. ": no take timer")
  end
end)

test("a late report after a load, a clear or a new recording changes nothing (#1382)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local buffers = S.buffers
  local fallback = S.lib.buffers.BUFFER_SETTLE.fallback_seconds
  params:set("record_duration", 2)
  for slot = 1, 3 do
    record_buffer(slot)
    context.polls.fire("bufferState", context.polls.buffer_state_value(slot, buffers[slot].loads_sent, 0))
  end
  context.clock.run_for(2 + fallback + 0.1)
  local numbers = {buffers[1].records_sent, buffers[2].records_sent, buffers[3].records_sent}
  load_buffer(1, "/tmp/a.wav"); clear_buffer(2)
  record_buffer(3); local newer = S.lib.record.state(3)
  for slot = 1, 3 do context.polls.fire("recordState", record_state_value(numbers[slot], 1, slot)) end
  assert_equal(S.lib.buffers.status(1), "loading", "the load stays the slot's")
  assert_equal(S.lib.buffers.status(2), "empty", "the clear stays the slot's")
  assert_equal(S.lib.record.state(3), newer, "the newer recording stays the slot's")
  assert_equal(S.lib.record.state(1), nil); assert_equal(S.lib.record.state(2), nil)
end)

-- #1885: a new recording forgets the slot's retained take, even one that
-- is itself canceled, so a later load cannot root its rollback in the
-- older take and that take's late terminal claims nothing
test("a recording forgets the retained take: its late terminal after a refused load claims nothing (#1395)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local b = S.buffers[2]
  params:set("record_duration", 2)
  record_buffer(2)
  local older = b.records_sent
  context.clock.run_for(2 + S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.2)  -- timer, then fallback: retained
  params:set("record_feedback", 50)
  record_buffer(2); late_report(context, 2, 1); late_report(context, 2, 3)        -- a dub, canceled
  load_buffer(2, "/tmp/refused.wav")
  context.polls.fire("bufferLoadFailed", b.loads_sent * 16 + 1)
  context.polls.fire("recordState", record_state_value(older, 2, 2))           -- the older take's late end
  slot_report(context, 2, 1)
  assert_equal(S.lib.buffers.status(2), "empty", "the older take does not come back")
end)

-- #1414: a take with no delay and no threshold sends no report at its
-- command; the engine's first is "recording", after the slot's fade (60
-- ms) and a sync. A check answered in that gap with the buffers' bucket
-- differing (another slot's buffer command lost in the same span) ends
-- the take as lost though the engine records it. The take is then kept
-- as its slot's settled one, so its late reports revive it, as #1382's
-- late start does; a take the engine never had sends none and stays lost

-- Slot 2 loaded with 3 s of audio and a 2 s replace take sent into it,
-- at the gate's own window with the checks Lua sends answered by the test
local function take_in_the_gap()
  local context = load_strata({paced_engine = true}); finish_startup(context)
  context.clock.run_for(1)
  context.engine_answers_checks = false  -- the test answers each check
  local S = local_value("S")
  load_buffer(2, "/tmp/a.wav"); slot_report(context, 2, 3)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  local checks = context.calls_named("checkCommands")
  if #checks > 0 then context.polls.fire("commandCheck", checks[#checks].args[1] * 131072) end  -- all agree
  params:set("record_duration", 2)
  return context, S
end

-- Answer the newest check with the buffers' bucket differing
local function answer_buffers_differ(context, S)
  local checks = context.calls_named("checkCommands")
  assert_true(#checks > 0, "a check went")
  local buffers_bit = 2 ^ (S.constants.NUM_VOICES + 1)
  context.polls.fire("commandCheck", checks[#checks].args[1] * 131072 + buffers_bit)
end

test("a take the engine started, settled as lost before its first report, is followed by its late reports (#1414)", function()
  local context, S = take_in_the_gap()
  local buffers = S.buffers
  context.clear_engine_calls()
  record_buffer(2)
  local number = buffers[2].records_sent
  -- the check goes check_seconds after the command; the engine's
  -- "recording" report has not come yet when its answer does
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  answer_buffers_differ(context, S)
  assert_equal(S.lib.record.state(2), nil, "the verdict ended the take")
  assert_equal(S.lib.ui_flash.text("header"), "buf 2 rec lost", "with its flash")
  -- the engine's reports of the take it did start: its 0 s, then "recording"
  slot_report(context, 2, 0)
  context.polls.fire("recordState", record_state_value(number, 1, 2))
  local state = S.lib.record.state(2)
  assert_true(state ~= nil, "Lua follows the engine: the take records again")
  assert_equal(S.lib.buffers.status(2), "recording")
  assert_true(not S.lib.buffers.is_free(2), "the slot is not free")
  assert_equal(state.phase, "recording"); assert_equal(S.lib.record.clock_role(2), "take", "its timer runs from the report")
  assert_true(not S.lib.samples.is_bound(2), "unbound while it records")
  assert_equal(buffers[2].kept_state, nil, "what the take replaced is not put back")
  context.clock.run_for(2.05)
  assert_equal(S.lib.buffers.status(2), "finishing", "its length later it finishes")
  slot_report(context, 2, 2)
  context.polls.fire("recordState", record_state_value(number, 2, 2))
  assert_equal(S.lib.buffers.status(2), "loaded", "it settles on the take's audio")
  assert_equal(buffers[2].name, "take 2"); assert_equal(buffers[2].seconds, 2)
  assert_equal(S.lib.record.clock_role(2), nil, "no clock left")
end)

test("a take settled as lost and reported after the slot's audio was put back records again (#1414)", function()
  local context, S = take_in_the_gap()
  local buffers = S.buffers
  record_buffer(2)
  local number = buffers[2].records_sent
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  answer_buffers_differ(context, S)
  slot_report(context, 2, 3)                        -- a report of the old audio, sent before the engine's fade
  assert_equal(S.lib.buffers.status(2), "loaded", "the replaced audio is put back")
  assert_equal(params:get("buf2_file"), "/tmp/a.wav", "and its file param")
  context.polls.fire("recordState", record_state_value(number, 1, 2))
  assert_equal(S.lib.buffers.status(2), "recording", "the late report revives the take")
  assert_true(not S.lib.samples.is_bound(2), "unbound: the engine emptied the slot")
  assert_equal(buffers[2].path, nil, "no path: the slot holds the take, not the file")
  assert_equal(params:get("buf2_file"), _path.audio, "the file param back at its folder, as at the take's send")
end)

test("a take revived before any length report is not put back by a later report of audio (#1414)", function()
  local context, S = take_in_the_gap()
  local buffers = S.buffers
  record_buffer(2)
  local number = buffers[2].records_sent
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  answer_buffers_differ(context, S)
  assert_true(buffers[2].kept_state ~= nil, "the cancel keeps what the take replaced, for the next report")
  context.polls.fire("recordState", record_state_value(number, 1, 2))   -- before any length report
  assert_equal(S.lib.buffers.status(2), "recording", "the late report revives the take")
  slot_report(context, 2, 1)                        -- the engine reports the audio the take records
  assert_equal(S.lib.buffers.status(2), "recording", "still recording: the old file is not put back")
  assert_true(buffers[2].name ~= "a.wav" and buffers[2].path ~= "/tmp/a.wav", "the slot does not go back to the old file")
  assert_equal(params:get("buf2_file"), _path.audio, "its file param is not the old file's")
  assert_true(not S.lib.samples.is_bound(2), "and the old file's settings are not bound again")
end)

test("a legacy take with the same number cannot cancel or mark a numbered take unsaved (#1625)", function()
  local c = load_strata(); finish_startup(c)
  local S = local_value("S")
  local slot = 3
  engine.recordBuffer(2, 4, 1, 0, 0, 0.25, 0, 0, util.time() % 1000)
  params:set("record_threshold", 3)
  record_buffer(slot)
  local number = c.calls_named("recordBufferRequest")[1].args[10]
  assert_equal(number, 1)
  c.polls.fire("recordState", -record_state_value(1, 3, slot)) -- legacy cancellation is positive
  c.polls.fire("takeWriteFailed", number * 8 + slot - 1)
  assert_equal(S.lib.record.state(slot).phase, "armed")
  assert_true(not S.buffers[slot].take_unsaved)
  c.polls.fire("recordState", record_state_value(number, 1, slot))
  assert_equal(S.lib.record.state(slot).phase, "recording")
  c.polls.fire("recordState", record_state_value(number, 3, slot))
  assert_equal(S.lib.record.state(slot), nil)
end)

test("a revived replace takes ownership of its rate, length and scratch outcome (#1568)", function()
  for _, failure in ipairs({"previous", "retained", "current"}) do
    local c = load_strata({paced_engine=true})
    finish_startup(c); c.clock.run_for(1)
    local S, slot = local_value("S"), 2
    local b = S.buffers[slot]
    c.audio.files["/tmp/foreign.wav"] = {2, 44100*30, 44100}
    load_buffer(slot, "/tmp/foreign.wav"); slot_report(c, slot, 3)
    if failure == "previous" then
      record_buffer(slot)
      c.polls.fire("recordState", record_state_value(b.records_sent, 1, slot))
      slot_report(c, slot, 3)
      c.polls.fire("recordState", record_state_value(b.records_sent, 2, slot))
      c.polls.fire("takeWriteFailed", -(b.records_sent * 8 + slot - 1))
      assert_true(b.take_unsaved)
    end
    c.clock.run_for(1); c.engine_answers_checks=false; c.clear_engine_calls()
    record_buffer(slot)
    local number = b.records_sent
    c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
    answer_buffers_differ(c, S)
    slot_report(c, slot, 3)
    assert_equal(S.lib.record.state(slot), nil)
    if failure == "retained" then c.polls.fire("takeWriteFailed", -(number * 8 + slot - 1)) end
    c.polls.fire("recordState", record_state_value(number, 1, slot))
    assert_equal(b.seconds, 0, "the old reported length no longer plays")
    assert_equal(b.sample_rate, nil, "a replacement records at the server rate")
    if failure == "current" then c.polls.fire("takeWriteFailed", -(number * 8 + slot - 1)) end
    slot_report(c, slot, 2)
    c.polls.fire("recordState", record_state_value(number, 2, slot))
    assert_equal(b.take_unsaved, failure ~= "previous")
    assert_equal(b.path, failure == "previous" and scratch_take_path(slot) or nil)
    params:set("record_feedback", 50); params:set("record_loop", 2)
    c.clear_engine_calls(); record_buffer(slot); c.clock.run_for(0.1)
    assert_equal(c.calls_named("recordBufferRequest")[1].args[7], 1, "the next overdub stays a loop")
  end
end)

local function lost_threshold_take(synced, lengths_before_loss)
  local c, S = take_in_the_gap()
  local slot, path = 2, "/tmp/predecessor.wav"
  c.audio.files[path] = {2, 44100 * 3, 44100}
  if synced then params:set("record_sync", 2) end
  load_buffer(slot, path); slot_report(c, slot, 3)
  c.clock.run_for(1)
  local checks = c.calls_named("checkCommands")
  c.polls.fire("commandCheck", checks[#checks].args[1] * 131072)
  params:set("record_threshold", 2)
  record_buffer(slot)
  local b = S.buffers[slot]
  local number = b.records_sent
  for _, seconds in ipairs(lengths_before_loss or {}) do slot_report(c, slot, seconds) end
  c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  answer_buffers_differ(c, S)
  assert_equal(S.lib.record.state(slot), nil)
  local function receipt(state) c.polls.fire("recordState", record_state_value(number, state, slot)) end
  return c, S, b, number, receipt
end

for _, armed in ipairs({false, true}) do
  for _, length_first in ipairs({false, true}) do
    test("a kept take with a lost crossing owns its audio and next loop, arm " .. tostring(armed)
      .. ", length first " .. tostring(length_first) .. " (#1685)", function()
      local c, S, b, number, receipt = lost_threshold_take()
      local slot = 2
      if armed then receipt(0) end
      slot_report(c, slot, 0)
      local seconds = length_first and 3 or 2  -- even a take as long as the old file owns its length
      if length_first then slot_report(c, slot, seconds) end
      receipt(2)
      if not length_first then
        assert_equal(S.lib.record.clock_role(slot), "fallback", "ended awaits the length")
        receipt(0); receipt(1); receipt(2)
        assert_equal(S.lib.record.clock_role(slot), "fallback", "a stale start cannot reopen it")
        slot_report(c, slot, 2)
      end
      receipt(1); receipt(2); receipt(3)
      assert_equal(b.name, "take 2")
      assert_equal(b.sample_rate, nil)
      assert_equal(b.file_seconds, nil)
      assert_equal(b.seconds, seconds)
      assert_equal(b.take_number, number)
      assert_equal(b.path, scratch_take_path(slot))
      assert_true(b.loaded and S.lib.samples.is_bound(slot))
      assert_equal(S.lib.record.state(slot), nil)
      assert_equal(S.lib.record.clock_role(slot), nil)
      local feedback = length_first and 0 or 50
      params:set("record_feedback", feedback); params:set("record_loop", 2)
      c.clear_engine_calls(); record_buffer(slot); c.clock.run_for(0.1)
      local next_args = c.calls_named("recordBufferRequest")[1].args
      assert_equal(next_args[4], feedback / 100)
      assert_equal(next_args[7], 1, "a loop must stay playable even at zero feedback")
      assert_equal(S.lib.record.state(slot).kind, "playable")
    end)
  end
end

test("a recovered end waits for the final length while the slot still shows the old file (#1685)", function()
  for _, arm in ipairs({false, true}) do
    local c, S, b, number, receipt = lost_threshold_take(true)
    slot_report(c, 2, 3)  -- the previous file still plays before the beat
    if arm then receipt(0) end
    receipt(2)  -- both the preparation and final lengths are still in flight
    assert_equal(b.sample_rate, nil)
    assert_equal(b.seconds, 0, "the old file's length is not the new take's")
    assert_equal(b.path, nil)
    assert_equal(S.lib.record.clock_role(2), "fallback")
    slot_report(c, 2, 0); slot_report(c, 2, 2)
    assert_equal(b.seconds, 2); assert_equal(b.path, scratch_take_path(2))
    assert_equal(b.take_number, number)
  end
end)

test("a free-running replacement qualifies its own duration after a missed crossing (#1694)", function()
  for _, mode in ipairs({"in transit", "settling", "equal prepared", "distinct final"}) do
    local c, S = take_in_the_gap()
    local slot, b = 2, S.buffers[2]
    record_buffer(slot)
    local number = b.records_sent
    c.clock.run_for(0.02); slot_report(c, slot, 3)
    c.clock.run_for(1.1)
    local checks = c.calls_named("checkCommands")
    c.polls.fire("commandCheck", checks[#checks].args[1] * 131072)
    c.clock.run_for(1.9)
    if mode == "settling" then slot_report(c, slot, 3) end
    if mode == "equal prepared" then slot_report(c, slot, 0); slot_report(c, slot, 3) end
    if mode == "distinct final" then slot_report(c, slot, 2) end
    late_report(c, slot, 2)
    if mode == "in transit" or mode == "settling" then
      assert_true(not b.loaded and not S.lib.samples.is_bound(slot), mode)
      slot_report(c, slot, 3)
      assert_equal(b.path, nil)
      slot_report(c, slot, 2)
    end
    assert_equal(b.seconds, mode == "equal prepared" and 3 or 2)
    assert_equal(b.path, scratch_take_path(slot)); assert_equal(b.take_number, number)
    assert_true(S.lib.samples.is_bound(slot))
    params:set("record_loop", 2); c.clear_engine_calls(); record_buffer(slot); c.clock.run_for(0.1)
    assert_equal(c.calls_named("recordBufferRequest")[1].args[7], 1)
  end
end)

test("a provisionally bound take keeps its settings when its duration needs confirmation (#1694)", function()
  for _, prep in ipairs({true, false}) do
    local c, S = take_in_the_gap()
    local slot, b = 2, S.buffers[2]
    record_buffer(slot)
    local number = b.records_sent
    slot_report(c, slot, 3); c.clock.run_for(2.1); slot_report(c, slot, 3)
    assert_equal(b.take_number, number); assert_true(S.lib.samples.set(slot, "tempo", 111))
    if prep then slot_report(c, slot, 0) end
    late_report(c, slot, 2)
    assert_true(not b.loaded and not S.lib.samples.is_bound(slot), "terminal still needs positive audio")
    c.clear_engine_calls(); record_buffer(slot); c.clock.run_for(0.1)
    assert_equal(#c.calls_named("recordBufferRequest"), 0)
    if not prep then
      -- A timeout before a corroborating report must also keep the take's settings.
      c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.1)
      slot_report(c, slot, 3)
      c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.confirm_seconds + 0.1)
    end
    slot_report(c, slot, prep and 2 or 3)
    assert_true(b.loaded and S.lib.samples.is_bound(slot)); assert_equal(b.take_number, number)
    assert_equal(S.lib.samples.tempo(slot), 111, "requalifying one take preserves its accepted edit")
  end
end)

test("a failed file cannot qualify a speculative predecessor duration (#1712)", function()
  for _, terminal_first in ipairs({true, false}) do
    local c, S = take_in_the_gap()
    local slot, b = 2, S.buffers[2]
    record_buffer(slot); slot_report(c, slot, 3); c.clock.run_for(2.1); slot_report(c, slot, 3)
    assert_true(b.loaded and S.lib.samples.set(slot, "tempo", 111))
    load_buffer(slot, "/tmp/rejected.wav")
    if terminal_first then late_report(c, slot, 2) end
    c.polls.fire("bufferLoadFailed", b.loads_sent * 16 + 1)
    if not terminal_first then late_report(c, slot, 2) end
    assert_equal(S.lib.buffers.status(slot), "unsettled")
    assert_equal(b.seconds, 0); assert_true(not S.lib.samples.is_bound(slot))
    slot_report(c, slot, 2)
    assert_equal(b.seconds, 2); assert_equal(b.path, scratch_take_path(slot))
    assert_equal(S.lib.samples.tempo(slot), 111)
  end
end)

test("a prepared synced replacement relinquishes the old file while its final length is pending (#1694)", function()
  local c, S = take_in_the_gap()
  params:set("record_sync", 2); params:set("record_threshold", 2)
  record_buffer(2)
  slot_report(c, 2, 0); late_report(c, 2, 2)
  local b = S.buffers[2]
  assert_true(not b.loaded); assert_equal(b.path, nil); assert_true(not S.lib.samples.is_bound(2))
  slot_report(c, 2, 2)
  assert_true(b.loaded and S.lib.samples.is_bound(2)); assert_equal(b.path, scratch_take_path(2))
end)

test("a healthy synced take needs its own length after the terminal reports a missed crossing (#1691)", function()
  for _, next_event in ipairs({"length", "cancel", "clear", "load", "new", "length first"}) do
    local c, S = take_in_the_gap()
    local slot, b = 2, S.buffers[2]
    params:set("record_sync", 2); params:set("record_threshold", 2)
    record_buffer(slot)
    local number = b.records_sent
    local function receipt(code) c.polls.fire("recordState", record_state_value(number, code, slot)) end
    slot_report(c, slot, 3)
    c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
    c.polls.fire("commandCheck", c.engine_commands_area.answer)
    if next_event == "length first" then slot_report(c, slot, 0); slot_report(c, slot, 3) end
    if next_event == "cancel" then receipt(3) end
    receipt(2)
    if next_event == "cancel" then
      slot_report(c, slot, 3); assert_equal(b.path, "/tmp/a.wav")
    elseif next_event == "length first" then
      assert_true(b.loaded); assert_equal(b.path, scratch_take_path(slot))
      assert_equal(b.seconds, 3)
    else
      assert_equal(b.seconds, 0, "the three-second predecessor still owned the last length")
      assert_equal(b.path, nil); assert_true(not S.lib.samples.is_bound(slot))
      if next_event == "clear" then clear_buffer(slot)
      elseif next_event == "load" then load_buffer(slot, "/tmp/new.wav") end
      slot_report(c, slot, 0); slot_report(c, slot, 1)
      if next_event == "clear" then assert_true(not b.loaded)
      elseif next_event == "load" then assert_equal(b.path, "/tmp/new.wav")
      else
        assert_equal(b.path, scratch_take_path(slot)); assert_equal(b.seconds, 1)
        assert_true(S.lib.samples.is_bound(slot))
        if next_event == "new" then
          record_buffer(slot); receipt(2)
          assert_equal(S.lib.record.state(slot).number, number + 1)
        end
      end
    end
  end
end)

test("a file load's pending lengths cannot publish a synced take before its preparation (#1691)", function()
  for _, overlap in ipairs({false, true}) do
    for _, witness in ipairs({"zero", "repeated positive"}) do
      local c, S = take_in_the_gap()
      local slot, b = 2, S.buffers[2]
      if overlap then
        clear_buffer(slot); slot_report(c, slot, 0)
        load_buffer(slot, "/tmp/overlap.wav")
      end
      params:set("record_sync", 2); params:set("record_threshold", 2); record_buffer(slot)
      local number = b.records_sent
      if overlap then slot_report(c, slot, 0) end   -- the file load's preparation
      slot_report(c, slot, 3)
      c.polls.fire("recordState", record_state_value(number, 2, slot))
      slot_report(c, slot, 3); slot_report(c, slot, 3)  -- queued copies, without a fresh interval
      assert_equal(b.path, nil); assert_equal(b.seconds, 0)
      assert_true(not S.lib.samples.is_bound(slot))
      if witness == "zero" then
        slot_report(c, slot, 0); slot_report(c, slot, 1)
        assert_equal(b.seconds, 1)
      else
        slot_report(c, slot, 3)
        assert_equal(b.path, nil)
        c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.confirm_seconds + 0.05)
        slot_report(c, slot, 3)
        assert_equal(b.seconds, 3)
      end
      assert_equal(b.path, scratch_take_path(slot)); assert_true(S.lib.samples.is_bound(slot))
    end
  end
end)

-- #1885: slot 2 held a.wav (3 s), was cleared, and a load of overlap.wav is
-- in flight when a synced threshold replace take is sent
local function take_over_a_pending_load()
  local c, S = take_in_the_gap()
  local b = S.buffers[2]
  clear_buffer(2); slot_report(c, 2, 0)
  load_buffer(2, "/tmp/overlap.wav")
  params:set("record_sync", 2); params:set("record_threshold", 2); record_buffer(2)
  local number = b.records_sent
  return c, S, b, function(code) c.polls.fire("recordState", record_state_value(number, code, 2)) end
end

test("a pending load's zero after the take's end is not its preparation (#1691)", function()
  local c, S, b, receipt = take_over_a_pending_load()
  receipt(2)              -- ended, no crossing heard, no preparation seen
  slot_report(c, 2, 0)    -- the file load's preparation, late
  slot_report(c, 2, 3)    -- the file load's length
  assert_equal(b.path, nil, "the file's length is not the take's")
  assert_true(not S.lib.samples.is_bound(2))
end)

test("a zero after the pending load's own length is the take's preparation (#1691)", function()
  local c, S, b, receipt = take_over_a_pending_load()
  slot_report(c, 2, 0); slot_report(c, 2, 3)  -- the file load's preparation and length
  slot_report(c, 2, 0)                        -- the recorder's preparation
  receipt(2)
  slot_report(c, 2, 1.5)                      -- the take's final length, accepted at once
  assert_equal(b.seconds, 1.5)
  assert_equal(b.path, scratch_take_path(2), "the take is published")
end)

test("a previously confirmed file cannot own a different final recording length (#1691)", function()
  for _, before_end in ipairs({false, true}) do
    local c, S = take_in_the_gap()
    local slot, b = 2, S.buffers[2]
    params:set("record_sync", 2); params:set("record_threshold", 2)
    record_buffer(slot)
    slot_report(c, slot, 3)  -- old confirmed file, no load pending
    if before_end then slot_report(c, slot, 1.5) end
    late_report(c, slot, 2)
    if not before_end then slot_report(c, slot, 1.5) end
    assert_equal(b.seconds, 1.5); assert_equal(b.path, scratch_take_path(slot))
    params:set("record_feedback", 0); params:set("record_loop", 2)
    c.clear_engine_calls(); record_buffer(slot); c.clock.run_for(0.1)
    assert_equal(c.calls_named("recordBufferRequest")[1].args[7], 1)
  end
end)

-- #1885: a distinct final length that a settled take accepts makes it an
-- ordinary take, no longer retained: a later load shows its file while a
-- synced take waits, as after any take
test("a settled take that accepts its distinct final length is no longer retained (#1691)", function()
  local c, S = take_in_the_gap()
  local slot, b = 2, S.buffers[2]
  params:set("record_sync", 2); params:set("record_threshold", 2)
  record_buffer(slot)
  slot_report(c, slot, 3)  -- the old confirmed file
  late_report(c, slot, 2)
  c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.1)  -- settled awaiting its length
  slot_report(c, slot, 1.5)
  assert_equal(b.path, scratch_take_path(slot)); assert_true(S.lib.samples.is_bound(slot))
  load_buffer(slot, "/tmp/next.wav")
  record_buffer(slot)      -- a synced take while the load is undecided
  assert_equal(S.lib.buffers.status(slot), "armed")
  assert_equal(b.path, "/tmp/next.wav", "the file shows, not an older take's reservation")
  assert_true(S.lib.samples.is_bound(slot))
end)

test("a kept receipt can use the final length reported before the gate suspected loss (#1685)", function()
  for _, armed in ipairs({false, true}) do
    for _, next_length in ipairs({false, 0, 1.5}) do
      local c, S, b, number, receipt = lost_threshold_take(false, {0, 1.25})
      if next_length then slot_report(c, 2, next_length) end
      if armed then receipt(0) end
      receipt(2)
      if next_length == 0 then
        assert_equal(b.seconds, 0, "later preparation supersedes the pre-verdict length")
        assert_equal(b.path, nil)
        slot_report(c, 2, 2)
      end
      assert_equal(b.seconds, next_length == 0 and 2 or next_length or 1.25)
      assert_equal(b.path, scratch_take_path(2))
      assert_equal(b.take_number, number)
      assert_equal(S.lib.record.clock_role(2), nil)
    end
  end
end)

test("the first genuine end preserves edits to a replacement already bound by its length (#1685)", function()
  local c = load_strata(); finish_startup(c)
  local S, slot = local_value("S"), 2
  params:set("record_duration", 1); record_buffer(slot)
  local number = S.buffers[slot].records_sent
  slot_report(c, slot, 0); late_report(c, slot, 1)
  c.clock.run_for(1.02); slot_report(c, slot, 1)
  assert_true(S.lib.samples.is_bound(slot))
  assert_true(S.lib.samples.set(slot, "tempo", 123))
  for _, code in ipairs({2, 1, 2}) do
    c.polls.fire("recordState", record_state_value(number, code, slot))
    assert_equal(S.lib.samples.tempo(slot), 123)
    assert_equal(S.lib.record.state(slot), nil)
  end
end)

local function stopped_recovered_arm(playable)
  local c, S = take_in_the_gap()
  local path, slot = "/tmp/original.wav", 2
  local rate = playable and 48000 or 44100
  c.audio.files[path] = {2, rate * 3, rate}
  load_buffer(slot, path); slot_report(c, slot, 0); slot_report(c, slot, 3)
  assert_true(S.lib.samples.set(slot, "tempo", 123))
  c.clock.run_for(1)
  local checks = c.calls_named("checkCommands")
  c.polls.fire("commandCheck", checks[#checks].args[1] * 131072)
  params:set("record_threshold", 2)
  if playable then params:set("record_feedback", 50) end
  c.lose_engine_call("analyzeBuffer"); engine.analyzeBuffer(0)
  record_buffer(slot)
  local b = S.buffers[slot]
  local number = b.records_sent
  local function receipt(code) c.polls.fire("recordState", record_state_value(number, code, slot)) end
  c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  assert_equal(c.engine_commands_area.answer % 512, 256)
  c.polls.fire("commandCheck", c.engine_commands_area.answer)
  receipt(0); record_buffer(slot)  -- K3 stops this armed owner
  return c, S, b, number, receipt
end

test("a genuine kept receipt can settle a stopped arm after its local fallback (#1692)", function()
  for _, playable in ipairs({false, true}) do
    for _, late in ipairs({false, true}) do
      for _, failed in ipairs({false, true}) do
        local c, S, b, number, receipt = stopped_recovered_arm(playable)
        if late then c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.05) end
        if failed then c.polls.fire("takeWriteFailed", -(number * 8 + 1)) end
        slot_report(c, 2, 0); slot_report(c, 2, 1); receipt(2)
        assert_equal(b.take_number, number)
        assert_equal(b.path, not failed and scratch_take_path(2) or nil)
        assert_equal(b.take_unsaved, failed)
        assert_equal(b.seconds, 1); assert_true(b.loaded and S.lib.samples.is_bound(2))
        assert_equal(S.lib.record.state(2), nil)
      end
    end
  end
end)

test("a late authoritative dub outcome keeps the right sample tempo after a stop estimate (#1692)", function()
  for _, canceled in ipairs({false, true}) do
    for _, late in ipairs({false, true}) do
      local c = load_strata(); finish_startup(c)
      local S, slot = local_value("S"), 2
      local b = S.buffers[slot]
      local function state(code) c.polls.fire("recordState", record_state_value(b.records_sent, code, slot)) end
      if canceled then
        record_buffer(slot); state(1); slot_report(c, slot, 1); state(2)
        assert_true(S.lib.samples.set(slot, "tempo", 111))
      end
      local prior = b.take_number
      params:set("record_sync", 2); params:set("record_feedback", 50); params:set("record_threshold", 2)
      record_buffer(slot)
      local tempo = S.lib.samples.SAMPLES.seconds_per_minute / S.lib.params_setup.beat_seconds_now()
      assert_true(S.lib.record.recording_lost(slot))
      state(0); record_buffer(slot)
      if late then c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.05) end
      if canceled then state(3); slot_report(c, slot, 1)
      else slot_report(c, slot, 1); state(2) end
      assert_equal(b.take_number, canceled and prior or b.records_sent)
      assert_equal(b.path, scratch_take_path(slot)); assert_true(S.lib.samples.is_bound(slot))
      assert_equal(S.lib.samples.tempo(slot), canceled and 111 or tempo)
    end
  end
end)

test("an actual cancellation or superseding command retires the estimated stop (#1692)", function()
  for _, playable in ipairs({false, true}) do
    for _, action in ipairs({"cancel", "clear", "load", "new"}) do
      local c, S, b, number, receipt = stopped_recovered_arm(playable)
      c.clock.run_for(S.lib.buffers.BUFFER_SETTLE.fallback_seconds + 0.05)
      if action == "cancel" then receipt(3); slot_report(c, 2, 3)
      elseif action == "clear" then clear_buffer(2); slot_report(c, 2, 0)
      elseif action == "load" then load_buffer(2, "/tmp/new.wav"); slot_report(c, 2, 0); slot_report(c, 2, 2)
      else record_buffer(2) end
      local path, owner = b.path, S.lib.record.state(2)
      receipt(2); receipt(1)
      assert_equal(b.path, path, action)
      assert_equal(S.lib.record.state(2), owner, action)
      if action == "cancel" then
        assert_equal(b.path, "/tmp/original.wav")
        assert_equal(S.lib.samples.tempo(2), 123)
      elseif action == "clear" then assert_true(not b.loaded)
      elseif action == "load" then assert_equal(b.path, "/tmp/new.wav")
      else assert_equal(owner.number, number + 1) end
    end
  end
end)

test("a kept take reclaims only its own scratch failure on either side of its terminal receipt (#1685)", function()
  for _, order in ipairs({"failure first", "ended first", "other request"}) do
    local c, S, b, number, receipt = lost_threshold_take()
    local slot = 2
    local failure = -((order == "other request" and number + 1 or number) * 8 + slot - 1)
    slot_report(c, slot, 0)
    if order ~= "ended first" then c.polls.fire("takeWriteFailed", failure) end
    slot_report(c, slot, 2); receipt(2)
    if order == "ended first" then c.polls.fire("takeWriteFailed", failure) end
    assert_equal(b.take_number, number)
    assert_equal(b.take_unsaved, order ~= "other request")
    assert_equal(b.path, order == "other request" and scratch_take_path(slot) or nil)
    assert_true(b.loaded and S.lib.samples.is_bound(slot))
  end
end)

test("late kept reports respect cancel, clear, load, new-record and legacy boundaries (#1685)", function()
  for _, superseded in ipairs({"cancel", "clear", "load", "record", "legacy", "wrong number"}) do
    local c, S, b, number, receipt = lost_threshold_take()
    local slot = 2
    if superseded == "cancel" then receipt(3); slot_report(c, slot, 3)
    elseif superseded == "clear" then clear_buffer(slot); slot_report(c, slot, 0)
    elseif superseded == "load" then load_buffer(slot, "/tmp/replacement.wav"); slot_report(c, slot, 4)
    elseif superseded == "record" then record_buffer(slot) end
    local before = {name=b.name, path=b.path, seconds=b.seconds, take=S.lib.record.state(slot)}
    if superseded == "legacy" then c.polls.fire("recordState", -record_state_value(number, 2, slot))
    elseif superseded == "wrong number" then c.polls.fire("recordState", record_state_value(number + 1, 2, slot))
    else receipt(2); receipt(1) end
    assert_equal(b.name, before.name, superseded)
    assert_equal(b.path, before.path, superseded)
    assert_equal(b.seconds, before.seconds, superseded)
    assert_equal(S.lib.record.state(slot), before.take, superseded)
  end
end)

test("an armed receipt revives its lost take until stop, crossing or supersession (#1569)", function()
  for _, mode in ipairs({"stop", "cross", "clear", "load", "new"}) do
    local c, S = take_in_the_gap()
    params:set("record_threshold", 3)
    params:set("record_feedback", 50)
    record_buffer(2)
    local b, number = S.buffers[2], S.buffers[2].records_sent
    c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
    answer_buffers_differ(c, S)
    assert_equal(S.lib.record.state(2), nil, "the gate has retired the take")
    if mode == "clear" then clear_buffer(2) end
    if mode == "load" then load_buffer(2, "/tmp/next.wav") end
    if mode == "new" then record_buffer(2) end
    c.polls.fire("recordState", record_state_value(number, 0, 2))
    if mode == "stop" or mode == "cross" then
      assert_equal(S.lib.buffers.status(2), "armed")
      assert_equal(S.lib.record.clock_role(2), nil, "no duration timer before the threshold")
      assert_equal(b.path, "/tmp/a.wav", "the existing audio still plays")
      if mode == "stop" then
        c.clear_engine_calls(); record_buffer(2); c.clock.run_for(0.1)
        assert_equal(#c.calls_named("stopRecord"), 1)
        assert_equal(#c.calls_named("recordBufferRequest"), 0)
        c.polls.fire("recordState", record_state_value(number, 3, 2))
        assert_equal(S.lib.record.state(2), nil)
        assert_equal(b.path, "/tmp/a.wav")
      else
        c.polls.fire("recordState", record_state_value(number, 1, 2))
        assert_equal(S.lib.buffers.status(2), "dub")
        assert_equal(S.lib.record.clock_role(2), "take")
        c.polls.fire("recordState", record_state_value(number, 2, 2))
        assert_equal(b.path, scratch_take_path(2))
      end
    elseif mode == "new" then
      assert_equal(S.lib.record.state(2).number, number + 1)
    else
      assert_equal(S.lib.record.state(2), nil, "the superseded arm is stale")
    end
  end
end)

-- #1884: the dub above is adopted again at "ended"; a replace take's
-- crossing alone hands it the slot, so it is pinned here
test("a revived armed replace take's crossing empties and unbinds its slot (#1569)", function()
  local c, S = take_in_the_gap()
  params:set("record_threshold", 3)
  record_buffer(2)
  local b, number = S.buffers[2], S.buffers[2].records_sent
  c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  answer_buffers_differ(c, S)
  assert_equal(S.lib.record.state(2), nil, "the gate has retired the take")
  slot_report(c, 2, 3)  -- the old audio still plays while the take waits
  c.polls.fire("recordState", record_state_value(number, 0, 2))
  assert_equal(S.lib.buffers.status(2), "armed")
  assert_equal(b.path, "/tmp/a.wav", "the existing audio still plays")
  assert_true(S.lib.samples.is_bound(2), "and keeps its binding")
  c.polls.fire("recordState", record_state_value(number, 1, 2))
  assert_equal(S.lib.buffers.status(2), "recording")
  assert_equal(b.seconds, 0, "the engine records into an emptied slot")
  assert_equal(b.name, "empty"); assert_equal(b.path, nil)
  assert_equal(params:get("buf2_file"), _path.audio, "the file param is back at its folder")
  assert_true(not b.loaded, "no file loaded")
  assert_true(not S.lib.samples.is_bound(2), "no sample binding")
  assert_equal(b.kept_state, nil, "nothing left to put back")
  assert_equal(table.concat(h.check_invariants(), "; "), "", "the invariants hold")
end)

-- #1885: K3 before the verdict asked the engine to cancel the take, so the
-- armed report it sent before the stop arrived revives nothing
test("an armed take K3 stopped before its loss verdict stays lost at its armed report (#1569)", function()
  local c, S = take_in_the_gap()
  params:set("record_threshold", 3)
  record_buffer(2)
  local number = S.buffers[2].records_sent
  record_buffer(2)  -- K3 while armed, before any report
  c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  answer_buffers_differ(c, S)
  assert_equal(S.lib.record.state(2), nil, "the gate has retired the take")
  c.polls.fire("recordState", record_state_value(number, 0, 2))
  assert_equal(S.lib.record.state(2), nil, "the stopped take stays lost")
  assert_true(S.lib.buffers.status(2) ~= "armed", "the slot is not armed again")
end)

test("revived armed replacements preserve their prior audio, rollback and sample binding", function()
  for _, mode in ipairs({"arm_first", "failure_before_length", "failure_before_arm", "failure_after_arm", "threshold_zero"}) do
    local c = load_strata({paced_engine = true})
    finish_startup(c); c.clock.run_for(1)
    local S, slot = local_value("S"), 2
    local b = S.buffers[slot]
    h.show_page("BUFFER"); enc(2, 1)
    h.tap(3)
    local prior = b.records_sent
    local function report(number, phase) c.polls.fire("recordState", record_state_value(number, phase, slot)) end
    local function fail_previous() c.polls.fire("takeWriteFailed", -(prior * 8 + slot - 1)) end
    report(prior, 1); slot_report(c, slot, 3); report(prior, 2)
    local gain = S.lib.samples.gain(slot)
    c.clock.run_for(1); c.engine_answers_checks = false
    params:set("record_threshold", 2)
    if mode ~= "threshold_zero" then params:set("record_sync", 3) end
    h.tap(3)
    local current = b.records_sent
    c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
    answer_buffers_differ(c, S)
    if mode == "failure_before_length" then fail_previous() end
    if mode ~= "arm_first" then slot_report(c, slot, 3) end
    if mode == "failure_before_arm" then fail_previous() end
    report(current, 0)
    assert_equal(table.concat(h.check_invariants(), "; "), "")
    assert_equal(S.lib.record.state(slot).number, current)
    assert_equal(S.lib.record.clock_role(slot), nil)
    assert_equal(b.seconds, 3)
    assert_equal(S.lib.samples.gain(slot), gain)
    assert_true(S.lib.samples.is_bound(slot))
    if mode == "failure_after_arm" then fail_previous() end
    if mode == "threshold_zero" then
      slot_report(c, slot, 0)
      assert_true(not S.lib.samples.is_bound(slot), "the engine prepared the slot")
    else
      c.clear_engine_calls(); h.tap(3); c.clock.run_for(0.05)
      assert_equal(#c.calls_named("stopRecord"), 1)
      assert_equal(#c.calls_named("recordBufferRequest"), 0)
      report(current, 3); slot_report(c, slot, 3)
      assert_equal(b.take_number, prior)
      assert_equal(b.take_unsaved, mode ~= "arm_first")
      assert_equal(b.path, mode == "arm_first" and scratch_take_path(slot) or nil)
      assert_equal(S.lib.record.clock_role(slot), nil)
    end
  end
end)

test("a revived armed replacement follows positive and zero lengths on either side of the arm (#1646)", function()
  for _, sync in ipairs({1, 3}) do
    for _, seconds in ipairs({0, 3}) do
      for _, arm_first in ipairs({false, true}) do
        local c, S = take_in_the_gap()
        local slot, path = 2, "/tmp/previous44.wav"
        c.audio.files[path] = {2, 3 * 44100, 44100}
        load_buffer(slot, path); slot_report(c, slot, 3)
        c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
        local checks = c.calls_named("checkCommands")
        c.polls.fire("commandCheck", checks[#checks].args[1] * 131072)
        params:set("record_sync", sync); params:set("record_threshold", 3)
        record_buffer(slot)
        local b, number = S.buffers[slot], S.buffers[slot].records_sent
        c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
        answer_buffers_differ(c, S)
        if arm_first then c.polls.fire("recordState", record_state_value(number, 0, slot)) end
        slot_report(c, slot, seconds)
        if not arm_first then c.polls.fire("recordState", record_state_value(number, 0, slot)) end
        assert_equal(S.lib.record.state(slot).phase, "armed")
        assert_equal(S.lib.record.clock_role(slot), nil)
        assert_equal(b.seconds, seconds)
        assert_equal(b.loaded, seconds > 0)
        assert_equal(S.lib.samples.is_bound(slot), seconds > 0)
        assert_equal(b.path, seconds > 0 and path or nil)
        if seconds > 0 then assert_equal(b.sample_rate, 44100) end
        c.clear_engine_calls(); record_buffer(slot); c.clock.run_for(0.05)
        assert_equal(#c.calls_named("stopRecord"), 1)
        c.polls.fire("recordState", record_state_value(number, 3, slot)); slot_report(c, slot, seconds)
        assert_equal(S.lib.record.state(slot), nil)
        assert_equal(b.loaded, seconds > 0)
        assert_equal(b.path, seconds > 0 and path or nil)
        assert_equal(S.lib.record.clock_role(slot), nil)
        assert_equal(table.concat(h.check_invariants(), "; "), "")
      end
    end
  end
end)

test("superseding a recovered recording forgets every delayed receipt for that generation", function()
  for _, phase in ipairs({"armed", "zero", "positive", "recording", "canceled", "ended"}) do
    for _, change in ipairs({"load", "clear", "new"}) do
      local c, S = take_in_the_gap()
      local slot = 2
      params:set("record_threshold", 3); record_buffer(slot)
      local b, number = S.buffers[slot], S.buffers[slot].records_sent
      c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
      answer_buffers_differ(c, S)
      local function report(code) c.polls.fire("recordState", record_state_value(number, code, slot)) end
      report(0)
      if phase == "zero" or phase == "positive" then slot_report(c, slot, phase == "zero" and 0 or 3) end
      if phase == "canceled" then report(3); slot_report(c, slot, 0) end
      if phase == "ended" or phase == "recording" then report(1) end
      if phase == "ended" then slot_report(c, slot, 1); report(2) end
      if change == "new" then
        if S.lib.record.state(slot) then record_buffer(slot); report(3); slot_report(c, slot, 0) end
        record_buffer(slot)
      elseif change == "clear" then clear_buffer(slot)
      else load_buffer(slot, "/tmp/next.wav") end
      local owner, role = S.lib.record.state(slot), S.lib.record.clock_role(slot)
      local path, seconds, loaded = b.path, b.seconds, b.loaded
      for _, code in ipairs({1, 0, 2, 3, 1}) do
        report(code)
        assert_equal(S.lib.record.state(slot), owner, phase .. "/" .. change)
        assert_equal(S.lib.record.clock_role(slot), role)
        assert_equal(b.path, path); assert_equal(b.seconds, seconds); assert_equal(b.loaded, loaded)
      end
      if owner then assert_equal(owner.number, number + 1) end
    end
  end
end)

test("the revived threshold slot immediately reflects the last of several pre-arm lengths", function()
  for _, lengths in ipairs({{3, 0}, {0, 3}, {3, 0, 3}, {0, 3, 0}}) do
    local c, S = take_in_the_gap()
    local slot, b = 2, S.buffers[2]
    params:set("record_threshold", 3); record_buffer(slot)
    local number = b.records_sent
    c.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
    answer_buffers_differ(c, S)
    for _, seconds in ipairs(lengths) do slot_report(c, slot, seconds) end
    c.polls.fire("recordState", record_state_value(number, 0, slot))
    local last = lengths[#lengths]
    assert_equal(S.lib.record.state(slot).phase, "armed")
    assert_equal(S.lib.record.clock_role(slot), nil)
    assert_equal(b.seconds, last)
    assert_equal(b.loaded, last > 0); assert_equal(S.lib.samples.is_bound(slot), last > 0)
    assert_equal(b.path, last > 0 and "/tmp/a.wav" or nil)
    assert_equal(table.concat(h.check_invariants(), "; "), "")
  end
end)

test("a take whose recordBuffer was lost settles as lost and stays so (#1414)", function()
  local context, S = take_in_the_gap()
  local buffers = S.buffers
  context.lose_engine_calls(1)
  record_buffer(2)
  assert_equal(context.lost_engine_calls[1].name, "recordBufferRequest", "the recording was lost")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
  answer_buffers_differ(context, S)
  assert_equal(S.lib.record.state(2), nil, "ended")
  assert_equal(S.lib.ui_flash.text("header"), "buf 2 rec lost", "its flash")
  slot_report(context, 2, 3)                        -- the engine still holds the old audio
  assert_equal(S.lib.buffers.status(2), "loaded", "back to the audio it replaced")
  context.clock.run_for(10)
  assert_equal(S.lib.record.state(2), nil, "nothing revives it")
  assert_equal(S.lib.buffers.status(2), "loaded"); assert_equal(buffers[2].name, "a.wav")
end)

test("after a lost recording, subsequent takes carry their own poll numbers (#1549)", function()
  local context = load_strata({paced_engine = true})
  finish_startup(context)
  local S = local_value("S")
  context.clock.run_for(1)
  context.clear_engine_calls()
  context.lose_engine_calls(1)
  record_buffer(2)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.15)
  assert_equal(#context.lost_engine_calls, 1)
  assert_equal(S.lib.record.state(2), nil)
  params:set("record_threshold", 2)
  for _, slot in ipairs({2, 3, 2}) do
    local want = S.buffers[slot].records_sent + 1
    if want == 3 then params:set("record_loop", 2) end
    record_buffer(slot)
    context.clock.run_for(0.1)
    local calls = context.calls_named("recordBufferRequest")
    local last = calls[#calls]
    assert_true(last ~= nil, "a received recording carries the sender's identity")
    assert_equal(last.args[1], slot - 1)
    assert_equal(last.args[10], want)
    context.polls.fire("recordState", record_state_value(want - 1, 1, slot))
    assert_equal(S.lib.record.state(slot).phase, "armed", "a stale crossing does not start this take")
    context.polls.fire("recordState", record_state_value(last.args[10], 1, slot))
    assert_equal(S.lib.record.state(slot).phase, "recording")
    slot_report(context, slot, 1)
    context.polls.fire("recordState", record_state_value(last.args[10], 2, slot))
    assert_equal(S.lib.record.state(slot), nil)
    context.polls.fire("takeWriteFailed", -(last.args[10] * S.constants.NUM_BUFFERS + slot - 1))
    assert_true(S.buffers[slot].take_unsaved, "failed scratch write belongs to the completed take")
  end
  assert_equal(#context.calls_named("recordBufferRequest"), 3, "the lost recording is never replayed")
end)

test("a take settled as lost is not revived by a late report once the slot was loaded or cleared (#1414)", function()
  for _, change in ipairs({"load", "clear"}) do
    local context, S = take_in_the_gap()
    record_buffer(2)
    local number = S.buffers[2].records_sent
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 0.1)
    answer_buffers_differ(context, S)
    if change == "load" then load_buffer(2, "/tmp/b.wav") else clear_buffer(2) end
    context.polls.fire("recordState", record_state_value(number, 1, 2))
    assert_equal(S.lib.record.state(2), nil, change .. ": the report is ignored")
    assert_true(not S.buffers[2].recording, change .. ": the slot does not record")
  end
end)

-- #870: the slot's one clock has a role, and a role's clock is not taken
-- for another's: a take timer starts at the "recording" report whatever
-- other clock the slot holds
test("a role's clock is not taken for another's", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  params:set("record_threshold", 3); params:set("record_duration", 2)
  record_buffer(3)
  assert_equal(S.lib.record.state(3).phase, "armed")
  assert_equal(S.lib.record.clock_role(3), nil, "no take timer while armed")
  local noticed = 0
  S.lib.record.run_slot_clock(3, "notice", 30, function() noticed = noticed + 1 end)
  assert_equal(S.lib.record.clock_role(3), "notice")
  assert_equal(type(S.buffer_record_clocks[3]), "number", "the slot's clock is an id (plan ruling 10)")
  context.polls.fire("recordState", record_state_value(buffers[3].records_sent, 1, 3))
  assert_equal(S.lib.record.clock_role(3), "take", "the recording report starts the take timer")
  wake_buffer_clock(context, 3)
  assert_true(buffers[3].finishing, "record_duration later it finishes")
  assert_equal(S.lib.record.clock_role(3), "fallback")
  context.clock.run_for(31)
  assert_equal(noticed, 0, "the notice it replaced never ran")
end)

-- #870: the take timer is the clock helper's, stopped where its wake may
-- be posted (the engine's "ended" report as the timer runs out)
test("the take timer stopped as its wake is posted: no clock error, and nothing more happens", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  params:set("record_duration", 2)
  record_buffer(3)
  assert_equal(S.lib.record.clock_role(3), "take")
  local timer = S.buffer_record_clocks[3]
  local fallback = nil
  context.clock.advance_until(timer, function()
    slot_report(context, 3, 2)  -- the engine's length came first (#1887)
    context.polls.fire("recordState", record_state_value(buffers[3].records_sent, 2, 3))
    fallback = S.buffer_record_clocks[3]
  end)
  assert_equal(#context.clock.take_errors(), 0, "no clock error")
  assert_true(not buffers[3].recording, "the ended report settled the take")
  assert_equal(buffers[3].name, "take 3")
  assert_equal(fallback, nil, "the settle ended the fallback too")
  assert_equal(S.buffer_record_clocks[3], nil, "the timer did not finish the take again")
  context.clock.run_for(6)
  assert_equal(buffers[3].name, "take 3", "nothing more happens")
  assert_true(not buffers[3].finishing)
end)

-- #404 (4): a recording forgets the slot's tracked loads, so a failure
-- reported for a load sent before it changes nothing, also in a slot that
-- held a file before that load
test("a failed load's report after a recording into a slot that held a file changes nothing", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  load_buffer(1, "/tmp/a.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))  -- load 1
  load_buffer(1, "/tmp/b.wav")                                          -- load 2
  record_buffer(1)                                                      -- a replace take supersedes it
  local before = S.lib.buffers.shown_state(1)
  context.polls.fire("bufferLoadFailed", (2 * 2) * 8 + 0)               -- load 2's late failure
  local after = S.lib.buffers.shown_state(1)
  for _, field in ipairs({ "name", "path", "file_param", "loaded", "confirm_since" }) do
    assert_equal(after[field], before[field], field .. " is as the recording left it")
  end
  assert_true(buffers[1].recording); assert_equal(S.lib.buffers.status(1), "recording")
end)

-- #404 (9): a dub's "ended" report marks its peaks stale, so its waveform is
-- read again although its length did not change
test("a dub's ended report causes a peaks read", function()
  local context = load_strata(); finish_startup(context)
  local frame = 1 / local_value("UI_PAGES").FRAMES_PER_SECOND
  load_buffer(1, "/tmp/drone.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))
  context.clock.run_for(3 * frame)                  -- the load's own read
  params:set("record_feedback", 50); params:set("record_duration", 4)
  record_buffer(1)
  context.polls.fire("recordState", record_state_value(1, 1, 1))
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 8))  -- a 4 s dub over 8 s: the length stays 8 s
  local reads = 0
  local original_open = io.open
  io.open = function(path, ...)
    if tostring(path):match("buf1%.peaks$") then reads = reads + 1 end
    return original_open(path, ...)
  end
  local ok, problem = pcall(function()
    context.polls.fire("recordState", record_state_value(1, 2, 1))   -- ended
    context.clock.run_for(2 * frame)
  end)
  io.open = original_open
  assert_true(ok, tostring(problem))
  assert_equal(reads, 1, "the ended take's peaks are read")
end)

-- #404 (11): a synced take lasts record_beats at the tempo
test("a synced take at 90 BPM lasts record_beats x 60 / 90 s", function()
  local context = load_strata(); finish_startup(context)
  params:set("clock_tempo", 90); params:set("record_sync", 2); params:set("record_beats", 16)
  context.clock.run_for(1)   -- once the clock reports the tempo
  context.clear_engine_calls(); record_buffer(1)
  assert_near(recording_calls(context)[1].args[2], 16 * 60 / 90, 1e-6, "16 beats at 90 BPM")
end)

-- #567: on the internal clock clock.get_tempo() reads the old tempo until
-- the clock has ticked twice, so a take synced right after a tempo change
-- got the old tempo's length and delay. The clock_tempo param is the tempo
-- the clock runs from now on
test("a synced take's length and delay follow a tempo change at once on the internal clock (#567)", function()
  local context = load_strata(); finish_startup(context)
  params:set("record_sync", 2); params:set("record_beats", 8)
  context.set_time(1.8)               -- beat 3.6 at 120 BPM
  params:set("clock_tempo", 60)       -- the beat stays 3.6; a beat is now 1 s
  assert_equal(clock.get_tempo(), 120, "the clock has not ticked: it still reports 120")
  context.clear_engine_calls(); record_buffer(1)
  local args = recording_calls(context)[1].args
  assert_near(args[2], 8.0, 1e-6, "8 beats of 1 s, not of 0.5 s")
  -- the next beat at least the 0.25 s lead (0.25 beats) ahead of beat 3.6:
  -- beat 4, 0.4 beats of 1 s away (at 0.5 s a beat it was beat 5, 0.7 s)
  assert_near(args[8], 0.4, 1e-6, "the next beat at 60 BPM")
end)

-- Review focus 3: under MIDI or crow the clock_tempo param is updated only
-- by norns' external tempo poll, so it lags the clock: there the clock's
-- tempo is the one to read
test("under MIDI or crow a take's length follows the clock's tempo, not the param", function()
  local context = load_strata(); finish_startup(context)
  params:set("record_sync", 2); params:set("record_beats", 16)
  for _, source in ipairs({2, 4}) do   -- midi, crow
    params:set("clock_source", source)
    assert_equal(params:get("clock_tempo"), 120, "the param stays at 120")
    clock.tempo = 90                    -- the external source's tempo
    clear_buffer(1); context.clear_engine_calls(); record_buffer(1)
    assert_near(recording_calls(context)[1].args[2], 16 * 60 / 90, 1e-6,
      params:string("clock_source") .. ": 16 beats at the clock's 90 BPM")
    clock.tempo = 120
  end
end)

-- #567, on Link: the clock_tempo param is a whole BPM that norns refreshes
-- from the session once a second, so a take timed from it at a fractional
-- session tempo would be off on every pass (16 beats of 123.45 BPM timed at
-- 123: 29 ms). The take is timed from the clock's own tempo there. (The
-- stubs run no refresh, so the param stays at 120 here)
test("on Link a synced take's length follows the session's fractional tempo exactly", function()
  local context = load_strata(); finish_startup(context)
  params:set("record_sync", 2); params:set("record_beats", 16)
  params:set("clock_source", 3)   -- link
  clock.tempo = 123.45            -- the session's tempo
  assert_equal(params:get("clock_tempo"), 120, "the whole param still reads 120")
  context.clear_engine_calls(); record_buffer(1)
  assert_near(recording_calls(context)[1].args[2], 16 * 60 / 123.45, 1e-9, "16 beats at 123.45 BPM")
end)

-- #565: a delay that runs from when sclang handles the command starts late
-- when the command waits behind a busy sclang. The command carries Lua's
-- wall clock modulo 1000 s (a float32 keeps about 61 us there), from which
-- the engine works out how long it waited
test("recordBuffer carries the send time modulo 1000 (#565)", function()
  local context = load_strata(); finish_startup(context)
  context.set_time(1234.5)
  context.clear_engine_calls(); record_buffer(1)
  local args = recording_calls(context)[1].args
  assert_equal(#args, 10, "slot, seconds, level, feedback, source, threshold, loop, delay, sent, number")
  assert_equal(args[10], 1)
  assert_equal(args[9], 234.5, "util.time() % 1000 at the send")
  params:set("record_sync", 3)
  context.set_time(2999.75)
  clear_buffer(2); context.clear_engine_calls(); record_buffer(2)
  assert_equal(recording_calls(context)[1].args[9], 999.75, "a synced take's too")
end)

-- 3.7 (design §4.1): a replace take's start unbinds its slot and its end
-- binds a fresh record; an overdub's end binds a take that starts as a
-- copy of the file's record; a synced take keeps the clock's tempo at its
-- start
test("a take's binds: a replace take starts fresh, an overdub copies its file's record", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local told = {}
  S.lib.samples.on_bind(function(slot) told[#told + 1] = slot end)
  load_buffer(3, "/tmp/drone.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 4))
  S.lib.samples.set(3, "tempo", 120)
  -- an overdub
  params:set("record_feedback", 50)
  record_buffer(3)
  assert_equal(S.lib.samples.tempo(3), 120, "the file's record while the dub records")
  context.polls.fire("recordState", record_state_value(1, 1, 3))
  context.polls.fire("recordState", record_state_value(1, 2, 3))
  assert_equal(table.concat(told, " "), "3 3", "the load's bind, the dub's end's")
  assert_equal(S.buffers[3].path, scratch_take_path(3))
  assert_equal(S.lib.samples.tempo(3), 120, "the take's copy")
  S.lib.samples.set(3, "tempo", 90)
  -- a replace take, synced
  params:set("record_feedback", 0); params:set("record_sync", 2); params:set("clock_tempo", 110)
  context.clock.run_for(1)
  record_buffer(3)
  assert_equal(#told, 2, "an armed take's send unbinds nothing: the old audio plays through the wait")
  assert_equal(S.lib.samples.tempo(3), 90, "and keeps its settings")
  context.polls.fire("recordState", record_state_value(2, 0, 3))
  assert_equal(#told, 2, "nor its armed report")
  context.polls.fire("recordState", record_state_value(2, 1, 3))
  assert_equal(#told, 3, "its start unbinds")
  assert_equal(S.lib.samples.settings(3), nil, "no record while it records")
  context.polls.fire("recordState", record_state_value(2, 1, 3))
  assert_equal(#told, 3, "once")
  wake_buffer_clock(context, 3)
  context.polls.fire("recordState", record_state_value(2, 2, 3))
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 2))
  assert_equal(#told, 4, "its end binds")
  assert_near(S.lib.samples.tempo(3), 110, 1e-9, "the clock's tempo, not the take before's 90")
end)

-- 3.7 (fix round 2's ruling): a synced replace take that is not canceled
-- unbinds once, at the slot's 0 s report (the engine emptying it just
-- before the start); its "recording" report then unbinds, resends and
-- tells nothing again
test("a synced take unbinds once: at its 0 s report, not again at its start", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  load_buffer(3, "/tmp/drone.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 4))
  params:set("v1_source", S.constants.SOURCE_SYNTH + 3)
  if not S.voices[1].active then toggle_voice(1) end
  S.lib.samples.set(3, "key", 57)
  local told = 0
  S.lib.samples.on_bind(function(slot) if slot == 3 then told = told + 1 end end)
  local function root_notes()
    local count = 0
    for _, call in ipairs(context.calls_named("setGrainParam")) do
      if call.args[1] == 0 and call.args[2] == "rootNote" then count = count + 1 end
    end
    return count
  end
  params:set("record_feedback", 0); params:set("record_sync", 2)
  context.clock.run_for(1)
  context.clear_engine_calls()
  record_buffer(3)
  local number = S.buffers[3].records_sent
  context.polls.fire("recordState", record_state_value(number, 0, 3))
  assert_equal(told, 0, "the arm wait: still bound")
  assert_equal(S.lib.samples.settings(3).key, 57)
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 0))  -- the engine emptied the slot
  assert_equal(told, 1, "unbound at the 0 s report")
  assert_equal(root_notes(), 1, "rootNote resent once")
  assert_equal(S.lib.samples.is_bound(3), false)
  context.polls.fire("bufferState", context.polls.buffer_state_value(3, 1, 0))  -- the periodic repeat
  context.polls.fire("recordState", record_state_value(number, 1, 3))  -- its start
  assert_equal(told, 1, "the start tells nothing again")
  assert_equal(root_notes(), 1, "nor resends")
end)


-- 3.9 (#903): the "buffer slots" invariant holds a recording's take: a slot
-- finishes only a replace take, and records only with a take. Each state
-- is put in by hand (the script never makes either), one at a time
test("the buffer slots invariant: finishing only for a replace take, recording only with a take (#903)", function()
  local context = load_strata(); finish_startup(context)
  h.allow_broken_invariants("each line is broken by hand")
  local buffers = local_value("buffers")
  local function broken() return table.concat(h.check_invariants(), "; ") end
  params:set("record_feedback", 50)
  record_buffer(1)
  assert_equal(S_record_state(1).kind, "playable", "a dub")
  assert_equal(broken(), "", "a dub holds")
  buffers[1].finishing = true
  assert_equal(broken(), "buffer slots: slot 1 is finishing a take that is not a replace take (playable)")
  buffers[1].finishing = false
  assert_equal(broken(), "")
  buffers[2].recording = true
  assert_equal(broken(), "buffer slots: slot 2 records with no take")
  buffers[2].recording = false
  assert_equal(broken(), "", "and holds again")
end)

-- The take's record (lib/record.lua's takes) as the global record_buffer holds it
local function takes_record()
  for index = 1, math.huge do
    local name, value = debug.getupvalue(record_buffer, index)
    if not name then return nil end
    if name == "takes" then return value end
  end
end

-- 3.9 (#903): a take's record goes where the take ends: a replace take's
-- settle, a load or a clear that supersedes it, a dub's end and a cancel;
-- cleanup leaves every running take's record, since none ends there (the
-- engine finishes or frees it)
test("a take's record goes where the take ends, and cleanup keeps a running one's (#903)", function()
  local context = load_strata(); finish_startup(context)
  local takes = takes_record()
  assert_true(takes ~= nil, "the takes reached through record_buffer")
  params:set("record_duration", 2)
  record_buffer(1); record_buffer(1)              -- stopped: finishing
  assert_true(takes[1] ~= nil, "a finishing take keeps its record")
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 0, 1.5))
  assert_equal(local_value("S").lib.buffers.status(1), "loaded", "settled")
  assert_equal(takes[1], nil, "a settled take's record goes")
  record_buffer(2); load_buffer(2, "/tmp/b.wav")
  assert_equal(takes[2], nil, "a load supersedes the take")
  record_buffer(3); clear_buffer(3)
  assert_equal(takes[3], nil, "a clear supersedes the take")
  record_buffer(4); wake_buffer_clock(context, 4); wake_buffer_clock(context, 4)  -- the timer, then the fallback
  assert_equal(local_value("S").buffers[4].finishing, false, "the fallback settled it")
  assert_equal(takes[4], nil, "a take the fallback settles goes")
  record_buffer(5)
  cleanup()
  assert_true(takes[5] ~= nil, "cleanup keeps a running take's record")
  assert_equal(S_record_state(5).number, 1, "and the slot still reads its take")
end)


-- 3.9 (#903): the SCENES layout state that shows REC makes a real take, so
-- the slot records with one (the renders draw it)
test("the SCENES layout state beside REC records a real take (#903)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local record = S.registry.pages[S.constants.UI_PAGES.index.SCENES]
  local found = nil
  for _, state in ipairs(record.layout_states) do
    if state.name == "S16 current beside REC" then found = state end
  end
  assert_true(found ~= nil, "the layout state")
  found.setup(context)
  assert_equal(S_record_state(1) and S_record_state(1).phase, "recording", "slot 1 records a take")
  assert_equal(table.concat(h.check_invariants(), "; "), "", "every invariant holds")
end)


-- 3.9 (#974): a replace take stopped while armed that no report ends (no
-- "canceled", no "recording") never started, so its fallback leaves the
-- slot as it was before the take, as a canceled take's next length report
-- would, from the last known length: the file back while the slot still
-- reads its audio, empty once the engine had emptied it. Never the scratch
-- path of a take that was not written
test("a replace take stopped while armed leaves the slot as it was after its fallback (#974)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local buffers = S.buffers
  local function report(slot, seconds)
    context.polls.fire("bufferState", context.polls.buffer_state_value(slot, buffers[slot].loads_sent, seconds))
  end
  local function stopped_armed(slot, param)
    params:set(param, 2); record_buffer(slot); params:set(param, 1)
    record_buffer(slot)                               -- K3 while armed
    assert_true(buffers[slot].finishing and S_record_state(slot).phase == "armed", "slot " .. slot .. " stopped armed")
    wake_buffer_clock(context, slot)                  -- the fallback, no report
  end
  -- synced, unprepared: the slot still reads the file's 4 s
  load_buffer(1, "/tmp/a.wav"); report(1, 4)
  stopped_armed(1, "record_sync")
  assert_equal(S.lib.buffers.status(1), "loaded", "the file is back")
  assert_equal(buffers[1].name, "a.wav"); assert_equal(buffers[1].path, "/tmp/a.wav", "on its own path")
  assert_true(S.lib.samples.is_bound(1), "bound to its file's settings")
  -- armed by a threshold: the engine emptied the slot at the send
  load_buffer(2, "/tmp/b.wav"); report(2, 4)
  stopped_armed(2, "record_threshold")
  assert_equal(S.lib.buffers.status(2), "empty", "empty, as the engine left it")
  assert_equal(buffers[2].path, nil, "no path"); assert_equal(buffers[2].name, "empty")
  assert_true(not S.lib.samples.is_bound(2), "unbound")
  -- an empty slot stays empty
  stopped_armed(3, "record_sync")
  assert_equal(S.lib.buffers.status(3), "empty"); assert_equal(buffers[3].path, nil)
  for slot = 1, 3 do
    assert_equal(S.lib.record.clock_role(slot), nil, "slot " .. slot .. ": no clock left")
    assert_true(buffers[slot].path ~= scratch_take_path(slot), "slot " .. slot .. ": never the scratch path")
  end
end)


-- #878: a refusal goes to the header flash, which shows on every page: an
-- overdub refused from the grid while MAIN shows (a load still awaits the
-- engine) says so there, and never in BUFFER's hint row
test("an overdub refused from the grid on MAIN flashes in the header", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  h.show_page("MAIN")
  load_buffer(1, "/tmp/a.wav")                     -- awaiting the engine
  params:set("record_feedback", 50)
  context.clear_engine_calls()
  S.lib.grid_core.record_key(1); h.next_frame(context)
  assert_equal(#context.calls_named("recordBufferRequest"), 0, "the overdub is refused")
  assert_equal(S.lib.ui_flash.text("header"), "buf 1 loading", "the header says why")
  assert_true(h.screen_shows(context, "buf 1 loading"), "MAIN draws it")
  assert_equal(S.lib.ui_flash.slots.hints.text, nil, "and BUFFER's hint flash is not raised")
  h.assert_screen_layout(context, "MAIN with a refused overdub's flash")
end)

-- #1027: a grid overdub the slot's rate turns into a replace take says so
-- in the header, where the player is, whole within its 74 px, and BUFFER's
-- hint row says nothing of it
test("a playable recording into a slot at another rate says so in the header on every page (#1027)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local slot = S.constants.NUM_BUFFERS
  local buffers = local_value("buffers")
  h.show_page("MAIN")
  context.audio.register("/tmp/cd.wav", {channels = 2, frames = 44100 * 8, rate = 44100})  -- (#1887)
  load_buffer(slot, "/tmp/cd.wav"); context.polls.fire("bufferState", context.polls.buffer_state_value(slot, 1, 8))
  assert_equal(buffers[slot].sample_rate, 44100, "the header's rate")
  params:set("record_feedback", 50)
  context.clear_engine_calls()
  S.lib.grid_core.record_key(slot); h.next_frame(context)
  local calls = context.calls_named("recordBufferRequest")
  assert_equal(#calls, 1, "the take is sent")
  assert_equal(S_record_state(slot).kind, "take", "a replace take")
  local text = "buf " .. slot .. " replaced"
  assert_equal(S.lib.ui_flash.text("header"), text, "the header says so")
  assert_true(h.text_width(text) <= S.constants.HEADER.flash_width, "whole within the header's room")
  assert_true(h.screen_shows(context, text), "MAIN draws it whole")
  assert_equal(S.lib.ui_flash.slots.hints.text, nil, "BUFFER's hint flash is not raised")
  for _, other in ipairs(context.screen.texts) do
    assert_true(not other.text:find("(rate)", 1, true), "no replaced (rate) anywhere: " .. other.text)
  end
  h.assert_screen_layout(context, "MAIN with a rate's replace flash")
end)

end
