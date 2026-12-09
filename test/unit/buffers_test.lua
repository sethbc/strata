-- test/unit/buffers_test.lua
-- Buffers: loading, clearing, saving, load failures, the
-- bufferState poll and buffers.data (lib/buffers.lua)
-- Run alone: lua test/run.lua buffers

return function(h)
local test, data_root, assert_true, assert_equal = h.test, h.data_root, h.assert_true, h.assert_equal
local assert_near, load_strata, find_upvalue = h.assert_near, h.load_strata, h.find_upvalue
local local_value, next_frame, finish_startup = h.local_value, h.next_frame, h.finish_startup
local wake_buffer_clock, deep_copy, tabutil_text = h.wake_buffer_clock, h.deep_copy, h.tabutil_text
local HINT_ROW_Y, show_page, assert_screen_layout = h.HINT_ROW_Y, h.show_page, h.assert_screen_layout
local tap = h.tap

-- The engine's bufferState report of Lua slot `slot` (NUM_BUFFERS + 1: the
-- slots' length) sent once it had received `load_number` loadBuffer
-- commands for the slot, holding `seconds` (#578: every report names the
-- slot's load it was sent after; context.polls.buffer_state_value builds
-- the value from the engine's constants)
local function state_report(context, slot, load_number, seconds)
  context.polls.fire("bufferState", context.polls.buffer_state_value(slot, load_number, seconds))
end

-- The BUFFER page record's own hint row (its exact keys are tested in
-- pages_buffer_test.lua)
local function buffer_record_hints()
  local S = h.local_value("S")
  return S.registry.pages[S.constants.UI_PAGES.index.BUFFER].hints(false)
end

-- #402: one slot check (lib/buffers.lua's valid_buffer_slot) for every
-- entry point: a slot is a whole number from 1 to NUM_BUFFERS. A whole
-- float (a poll's 3.0 on the device) is that slot; anything else sends
-- nothing and raises nothing
test("a slot that is not a whole number sends nothing and raises nothing; 3.0 is slot 3", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  load_buffer(1, "/tmp/one.wav"); state_report(context, 1, 1, 4)
  context.clear_engine_calls()
  local bad_slots = { 0, 9, 1.5, 3.5, "2", false, 0 / 0, math.huge, -math.huge }
  for _, slot in ipairs(bad_slots) do
    local where = "slot " .. tostring(slot)
    local ok, problem = pcall(function()
      load_buffer(slot, "/tmp/x.wav"); clear_buffer(slot); record_buffer(slot)
      assert_equal(save_buffer(slot), false, where .. ": save_buffer"); assert_equal(save_buffer_loop(slot), false)
      S.lib.buffers.set_start(slot, 3); S.lib.buffers.recording_started(slot, false)
      assert_equal(S.lib.buffers.status(slot), nil, where .. ": status")
      assert_equal(S.lib.buffers.is_free(slot), false, where .. ": is_free")
      assert_equal(S.lib.buffers.valid_buffer_slot(slot), false, where .. ": valid_buffer_slot")
      assert_equal(S.lib.files.random_into(slot), false, where .. ": random_into")
      S.lib.waveforms.stale(slot)
      assert_equal(S.lib.waveforms.peaks(slot), nil, where .. ": peaks")
      assert_equal(S.lib.playheads.record_head(slot), nil, where .. ": record_head")
      assert_equal(S.lib.playheads.moving(slot), false, where .. ": moving")
    end)
    assert_true(ok, where .. " raises nothing: " .. tostring(problem))
  end
  local ok, problem = pcall(function() load_buffer(nil, "/tmp/x.wav"); clear_buffer(); record_buffer() end)
  assert_true(ok, "nil raises nothing: " .. tostring(problem))
  assert_equal(#context.engine_calls, 0, "no engine call for any of them")
  assert_equal(buffers[1].name, "one.wav", "slot 1 is untouched")
  -- a whole float is the slot itself
  ok, problem = pcall(function()
    load_buffer(3.0, "/tmp/three.wav")
    assert_equal(context.calls_named("loadBuffer")[1].args[1], 2, "loadBuffer for engine slot 2")
    assert_equal(buffers[3].name, "three.wav"); assert_equal(params:get("buf3_file"), "/tmp/three.wav")
    assert_equal(S.lib.buffers.status(3.0), "loading")
    state_report(context, 3, 1, 4)
    assert_true(save_buffer(3.0), "a save of slot 3")
    assert_equal(context.calls_named("saveBufferRequest")[1].args[1], 2)
    record_buffer(3.0)
    assert_equal(context.calls_named("recordBufferRequest")[1].args[1], 2)
    clear_buffer(3.0)
    assert_equal(context.calls_named("clearBuffer")[1].args[1], 2)
    assert_equal(params:get("buf3_file"), _path.audio)
  end)
  assert_true(ok, "3.0 is slot 3: " .. tostring(problem))
end)

test("buffer triggers call the engine and track recording state", function()
  local context = load_strata(); finish_startup(context)  -- finish init's start-up coroutine
  params:set("record_duration", 2); params:set("buf3_record", 1)
  local call = context.calls_named("recordBufferRequest")[1]
  assert_equal(call.args[1], 2); assert_near(call.args[2], 2, 1e-9); assert_near(call.args[3], 1, 1e-9)
  assert_true(local_value("buffers")[3].recording)
  wake_buffer_clock(context, 3); assert_true(local_value("buffers")[3].recording, "finishing until the engine reports")
  state_report(context, 3, 0, 2)  -- the engine reports the take
  assert_true(not local_value("buffers")[3].recording)
  assert_equal(local_value("buffers")[3].name, "take 3"); assert_true(local_value("buffers")[3].loaded)
  assert_equal(local_value("buffers")[3].path, _path.audio .. "strata/scratch/buf3.wav", "scratch take path")
  params:set("buf3_file", "/tmp/a.wav"); assert_equal(context.calls_named("loadBuffer")[1].args[2], "/tmp/a.wav")
  assert_equal(context.calls_named("loadBuffer")[1].args[1], 2)
  assert_equal(local_value("buffers")[3].name, "a.wav"); assert_equal(local_value("buffers")[3].path, "/tmp/a.wav")
  params:set("buf3_clear", 1); assert_equal(context.calls_named("clearBuffer")[1].args[1], 2)
  assert_equal(local_value("buffers")[3].name, "empty"); assert_true(not local_value("buffers")[3].loaded)
  state_report(context, 3, 1, 1.5); assert_near(local_value("buffers")[3].seconds, 1.5, 1e-9)
  state_report(context, 8, 0, 16); assert_near(local_value("buffers")[8].seconds, 16, 1e-9)
  state_report(context, 1, 0, 0); assert_near(local_value("buffers")[1].seconds, 0, 1e-9)
  -- slot 1 with load number bufferStateLoads (never sent: the numbers run
  -- 0 .. bufferStateLoads - 1) is ignored for both publication outcomes.
  local spec = h.engine_spec
  local never_sent = (spec.buffer_state_loads * (spec.num_buffers + 1) + 0) * spec.buffer_state_stride + 50
  for _, value in ipairs({ never_sent, -never_sent }) do context.polls.fire("bufferState", value) end
  assert_near(local_value("buffers")[1].seconds, 0, 1e-9, "slot 1 keeps its 0 s")
  -- an empty path or norns' "-" (no file chosen) loads nothing
  context.clear_engine_calls()
  params:set("buf4_file", ""); params:set("buf4_file", "-"); params:set("buf4_file", _path.audio)
  assert_equal(#context.calls_named("loadBuffer"), 0, "no load without a file")
end)

test("a file the engine cannot read, loaded during a recording, leaves a canceled recording", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  params:set("record_duration", 4)
  local pending = context.clock.pending_count()
  record_buffer(3)
  load_buffer(3, "/tmp/missing.wav")   -- the engine cancels the recording, then cannot read the file
  context.clock.run_for(0.11)           -- buffers.data's coalesced write (#566) has run
  assert_true(not buffers[3].recording and not buffers[3].finishing, "the load ends the recording state")
  assert_equal(context.clock.pending_count(), pending, "no recording timer or fallback is left to finish a take")
  -- the canceled recording left the slot empty: the engine reports 0 s
  state_report(context, 3, 1, 0)
  context.set_time(5); state_report(context, 3, 1, 0)
  assert_true(not buffers[3].loaded, "not loaded"); assert_equal(buffers[3].settled_empty, "load")
  assert_equal(buffers[3].name, "missing.wav", "a failed load, never take 3")
  assert_equal(buffers[3].path, "/tmp/missing.wav")
  context.clock.run_for(10)              -- nothing pending turns it into a take later
  assert_equal(buffers[3].name, "missing.wav"); assert_true(not buffers[3].loaded)
end)

test("a take or a load is confirmed by the engine's bufferState report", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  local function hint()
    for _, entry in ipairs(context.screen.texts) do
      if entry.x == 0 and entry.y == HINT_ROW_Y then return entry.text end
    end
  end
  -- a take that ran its full duration
  params:set("record_duration", 2)
  record_buffer(3)
  wake_buffer_clock(context, 3)                       -- the recording timer ends
  assert_true(buffers[3].recording, "finishing: still shown as recording")
  assert_true(not buffers[3].loaded, "not loaded before the engine reports it")
  assert_equal(buffers[3].name, "empty", "no take name yet")
  params:set("v1_source", 4); show_page("BUFFER")      -- voice 1 reads buf 3
  local_value("buffer_page").slot = 3; redraw()      -- BUFFER's slot cursor on it
  assert_equal(hint(), buffer_record_hints(), "BUFFER hint while finishing")
  assert_true(hint():find("K3:...", 1, true), "K3 waits while the take finishes")
  context.clear_engine_calls(); record_buffer(3)
  assert_equal(#context.engine_calls, 0, "a press while finishing sends nothing (no new take, no stop)")
  assert_true(buffers[3].recording, "and changes nothing")
  state_report(context, 3, 0, 0)        -- a periodic 0 s sent before the take completed
  assert_true(buffers[3].recording and not buffers[3].loaded, "0 s inside the settle time is not the outcome")
  state_report(context, 3, 0, 2)        -- the engine reports the take
  assert_true(not buffers[3].recording, "finished"); assert_true(buffers[3].loaded, "loaded")
  assert_equal(buffers[3].name, "take 3"); assert_equal(buffers[3].path, scratch_take_path(3))
  show_page("BUFFER")
  assert_equal(hint(), buffer_record_hints(), "hint back to rec")
  assert_true(hint():find("K3:rec", 1, true), "K3 records again")

  -- stopped within the start-up window: the engine captured nothing
  record_buffer(4); record_buffer(4)
  assert_equal(#context.calls_named("stopRecord"), 1, "the stop is sent")
  assert_true(buffers[4].recording and not buffers[4].loaded, "finishing after the stop")
  context.set_time(5)                           -- past the settle time
  state_report(context, 4, 0, 0)
  assert_true(not buffers[4].recording, "settled"); assert_true(not buffers[4].loaded, "nothing captured: empty")
  assert_equal(buffers[4].name, "empty"); assert_equal(buffers[4].path, nil)
  context.clear_engine_calls(); record_buffer(4)
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "an empty slot records again")

  -- a file load shows its name at once; 0 s after the settle time clears loaded
  load_buffer(5, "/tmp/unreadable.wav")
  assert_true(buffers[5].loaded, "optimistic load"); assert_equal(buffers[5].name, "unreadable.wav")
  state_report(context, 5, 1, 0)
  assert_true(buffers[5].loaded, "0 s inside the settle time keeps the load")
  context.set_time(10); state_report(context, 5, 1, 0)
  assert_true(not buffers[5].loaded, "the engine has no audio: not loaded")
  assert_equal(buffers[5].name, "unreadable.wav", "the name stays")
  load_buffer(6, "/tmp/fine.wav"); state_report(context, 6, 1, 3.5)
  assert_true(buffers[6].loaded, "audio reported: loaded"); assert_near(buffers[6].seconds, 3.5, 1e-9)
end)

test("a load settled empty adopts audio the engine reports later; restores count; a clear wins", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  -- a slow read: the engine keeps reporting 0 s past the settle time
  load_buffer(2, "/tmp/slow.wav")
  context.set_time(2); state_report(context, 2, 1, 0)
  assert_true(not buffers[2].loaded, "settled empty")
  state_report(context, 2, 1, 16)        -- the read completes
  assert_true(buffers[2].loaded, "the late load is adopted")
  assert_equal(buffers[2].name, "slow.wav", "it keeps the file name")
  assert_equal(buffers[2].path, "/tmp/slow.wav")
  -- a restored slot read late counts once
  load_buffer(3, "/tmp/restored.wav"); buffers[3].restoring = true   -- as load_buffers_from_disk does
  context.set_time(4); state_report(context, 3, 1, 0)
  assert_equal(local_value("buffers_restored"), 0, "not counted while empty")
  state_report(context, 3, 1, 8); state_report(context, 3, 1, 8)
  assert_true(buffers[3].loaded); assert_equal(local_value("buffers_restored"), 1, "counted once when adopted")
  -- a clear, or a new load, in between wins
  load_buffer(4, "/tmp/gone.wav")
  context.set_time(6); state_report(context, 4, 1, 0)
  clear_buffer(4); state_report(context, 4, 1, 5)
  assert_true(not buffers[4].loaded, "clear wins"); assert_equal(buffers[4].name, "empty")
  load_buffer(5, "/tmp/first.wav")
  context.set_time(8); state_report(context, 5, 1, 0)
  load_buffer(5, "/tmp/second.wav"); context.set_time(10); state_report(context, 5, 2, 0)
  assert_true(not buffers[5].loaded, "the second load settled empty too")
  assert_equal(buffers[5].name, "second.wav", "a new load replaces the old one")
end)

test("load_buffer sends start 0 and save_buffer the whole region", function()
  local context = load_strata(); finish_startup(context)
  load_buffer(3, "/x/a.wav")
  local load = context.calls_named("loadBuffer")[1]
  assert_equal(#load.args, 3, "slot, path, start")
  assert_equal(load.args[1], 2); assert_equal(load.args[2], "/x/a.wav"); assert_equal(load.args[3], 0)
  state_report(context, 3, 1, 4)  -- the engine reports the file's length
  assert_true(save_buffer(3), "a loaded slot saves")
  local save = context.calls_named("saveBufferRequest")[1]
  assert_equal(#save.args, 6, "slot, path, start, length, request, session")
  assert_equal(save.args[5], 1); assert_equal(save.args[6], context.calls_named("bindSaveResults")[1].args[1])
  assert_equal(save.args[1], 2); assert_equal(save.args[3], 0); assert_equal(save.args[4], 1)
end)

-- A restore that settles empty is no longer restoring; a late report of
-- audio still adopts it and counts it once (#163)
test("a restore that settles empty clears restoring, and late audio still counts once", function()
  local subdir = "restore-settles-empty-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  util.make_dir(context.audio_dir)
  local slow = context.audio_dir .. "slow.wav"
  io.open(slow, "w"):close()
  load_buffer(2, slow)
  cleanup()
  context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local buffers = local_value("buffers")
  assert_true(buffers[2].restoring, "restoring until the engine reports")
  context.set_time(5); state_report(context, 2, 1, 0)   -- 0 s, past the settle time
  assert_true(not buffers[2].loaded, "settled empty")
  assert_true(not buffers[2].restoring, "a settled slot is no longer restoring")
  assert_equal(buffers[2].settled_empty, "restore", "the settle remembers it was a restore")
  assert_equal(buffer_state_before_load(2).restoring, false, "a later load's undo state is not restoring")
  state_report(context, 2, 1, 12); state_report(context, 2, 1, 12)
  assert_true(buffers[2].loaded, "the late read is adopted")
  assert_equal(buffers[2].name, "slow.wav", "under its file name")
  assert_equal(buffers[2].settled_empty, false)
  assert_equal(local_value("buffers_restored"), 1, "and counted once")
  -- a restore that gets audio at once counts and clears restoring too
  load_buffer(3, slow); buffers[3].restoring = true   -- as load_buffers_from_disk does
  state_report(context, 3, 1, 4)
  assert_true(not buffers[3].restoring); assert_equal(local_value("buffers_restored"), 2)
  -- a plain load that settles empty is still a load
  load_buffer(4, slow)
  context.set_time(10); state_report(context, 4, 1, 0)
  assert_equal(buffers[4].settled_empty, "load")
  state_report(context, 4, 1, 4)
  assert_equal(local_value("buffers_restored"), 2, "a plain load never counts as restored")
end)

-- #1876: a restore's loadBuffer lost at sclang's socket (the start's burst,
-- #1391) and sent again by the engine gate's repair is still the restore:
-- it counts once in buffers_restored when the engine reports its audio
test("a restore the gate sends again after a lost load still counts as restored (#1876)", function()
  local subdir = "restore-resent-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  util.make_dir(context.audio_dir)
  local file = context.audio_dir .. "kept.wav"
  io.open(file, "w"):close()
  load_buffer(2, file)
  cleanup()
  context = load_strata({ data_subdir = subdir, paced_engine = true,
    before_init = function(c) c.engine_answers_checks = true; c.lose_engine_call("loadBuffer") end })
  finish_startup(context)
  local S = local_value("S")
  local buffer = S.buffers[2]
  assert_equal(#context.lost_engine_calls, 1, "the restore's load was lost")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 2)
  assert_equal(#context.calls_named("loadBuffer"), 1, "the gate sent it again")
  assert_true(buffer.restoring, "still the restore")
  state_report(context, 2, buffer.loads_sent, 4)
  assert_true(buffer.loaded)
  assert_equal(S.buffers_restored, 1, "counted once")
  state_report(context, 2, buffer.loads_sent, 4)
  assert_equal(S.buffers_restored, 1, "a repeated report counts nothing more")
end)

test("bufferState poll is found and started in init", function()
  local context = load_strata()
  local entry = context.polls.polls.bufferState
  assert_true(entry ~= nil, "the engine registers bufferState")
  assert_true(entry.running, "poll started"); assert_true(entry.callback ~= nil, "callback set")
  entry = context.polls.polls.bufferLoadFailed
  assert_true(entry ~= nil, "the engine registers bufferLoadFailed")
  assert_true(entry.running, "bufferLoadFailed started"); assert_true(entry.callback ~= nil, "its callback set")
  entry = context.polls.polls.bufferSaveResult
  assert_true(entry ~= nil, "the engine registers bufferSaveResult")
  assert_true(entry.running, "bufferSaveResult started"); assert_true(entry.callback ~= nil, "its callback set")
end)

-- bufferLoadFailed poll value for Lua slot `slot`'s load number `load_number`
-- (the engine counts the loads of each slot from 1); emptied: the server's
-- read failed after the slot was zeroed
local function load_failed_value(slot, load_number, emptied)
  return (load_number * 2 + (emptied and 1 or 0)) * local_value("NUM_BUFFERS") + (slot - 1)
end

local function buffer_hint(context)
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == 0 and entry.y == HINT_ROW_Y then return entry.text end
  end
end

test("a failed load over audio puts the slot's file back and is never remembered", function()
  local subdir = "failed-load-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local buffers = local_value("buffers")
  params:set("v1_source", 3); show_page("BUFFER")      -- voice 1 reads buf 2
  load_buffer(2, "/tmp/good.wav"); state_report(context, 2, 1, 4)
  assert_true(buffers[2].loaded); assert_equal(buffers[2].name, "good.wav")
  load_buffer(2, "/tmp/corrupt.wav")
  assert_equal(buffers[2].name, "corrupt.wav", "shown at once")
  -- the engine keeps the old audio, so its next report of 4 s settles the load
  state_report(context, 2, 2, 4)
  assert_true(buffers[2].loaded)
  next_frame(context)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, 2))
  assert_equal(buffers[2].name, "good.wav", "the previous name is back")
  assert_equal(buffers[2].path, "/tmp/good.wav", "and its path")
  assert_true(buffers[2].loaded, "the old audio is still there")
  assert_equal(buffers[2].confirm_since, nil, "nothing left to settle")
  assert_equal(params:get("buf2_file"), "/tmp/good.wav", "the file param shows the old file again")
  assert_true(table.concat(context.printed, "\n"):find("/tmp/corrupt.wav", 1, true), "the console names the bad file")
  next_frame(context)
  assert_equal(local_value("S").lib.ui_flash.text("header"), "buf 2 load failed", "the header says so, on every page (#878)")
  assert_screen_layout(context, "BUFFER page load failed flash")
  context.clock.run_for(2); next_frame(context)
  assert_equal(buffer_hint(context), buffer_record_hints(), "briefly: then the page's own hints")
  -- a duplicate report changes nothing
  context.polls.fire("bufferLoadFailed", load_failed_value(2, 2))
  assert_equal(buffers[2].name, "good.wav"); assert_true(buffers[2].loaded)
  -- the bad path is never remembered
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[2], "/tmp/good.wav", "buffers.data keeps the old file")
end)

-- #1875: a loadBuffer lost at sclang's socket never reached the engine, so
-- it left the slot as it was. The engine gate's repair sends it again
-- (S.lib.buffers.reload_lost from lib/engine_gate.lua); if the engine refuses that
-- reload, the slot is what it was before the lost load, in Lua and in
-- buffers.data, never the refused file's provisional state
local function lost_then_refused(context, slot, path)
  local S = local_value("S")
  local buffer = S.buffers[slot]
  context.clear_engine_calls()
  context.lose_engine_call("loadBuffer")
  load_buffer(slot, path)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  assert_equal(#context.calls_named("loadBuffer"), 1, "the gate sent the lost load again")
  -- the engine keeps what it held: that length under the reload's number, then its refusal
  state_report(context, slot, buffer.loads_sent, buffer.seconds)
  context.polls.fire("bufferLoadFailed", load_failed_value(slot, buffer.loads_sent))
  context.clock.run_for(2)
  state_report(context, slot, buffer.loads_sent, buffer.seconds)   -- the next periodic report
end

test("a lost load the gate sends again and the engine refuses leaves a settled file as it was (#1875)", function()
  local subdir = "lost-refused-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  assert_equal(S.lib.buffers.status(2), "loaded")
  lost_then_refused(context, 2, "/tmp/corrupt.wav")
  assert_equal(buffer.name, "good.wav", "the name of the file the engine still plays")
  assert_equal(buffer.path, "/tmp/good.wav", "and its path")
  assert_equal(params:get("buf2_file"), "/tmp/good.wav", "and its file param")
  assert_true(buffer.loaded, "still loaded")
  assert_equal(buffer.confirm_since, nil, "nothing left to settle")
  assert_equal(S.lib.buffers.status(2), "loaded")
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[2], "/tmp/good.wav", "buffers.data keeps the file that plays")
end)

test("a lost load the gate sends again and the engine refuses leaves an empty slot empty (#1875)", function()
  local subdir = "lost-refused-empty-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[3]
  local file_param = params:get("buf3_file")
  lost_then_refused(context, 3, "/tmp/corrupt.wav")
  assert_equal(buffer.name, "empty", "no name")
  assert_equal(buffer.path, nil, "no path")
  assert_equal(params:get("buf3_file"), file_param, "the file param as it was")
  assert_true(not buffer.loaded, "not loaded")
  assert_equal(buffer.confirm_since, nil, "nothing left to settle")
  assert_equal(buffer.settled_empty, false, "nothing a later report adopts")
  assert_equal(S.lib.buffers.status(3), "empty")
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[3], "", "buffers.data keeps the slot empty")
end)

test("a lost load the gate sends again and the engine refuses gives an unsaved take back (#1875)", function()
  local subdir = "lost-refused-take-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[1]
  local function terminal(code) context.polls.fire("recordState", -(buffer.records_sent * 4 + code) * 8) end
  -- a replace take that settled at 0.5 s and whose scratch write failed
  record_buffer(1); terminal(1); record_buffer(1)
  state_report(context, 1, buffer.loads_sent, 0.5); terminal(2)
  context.polls.fire("takeWriteFailed", -buffer.records_sent * 8)
  context.clock.run_for(3)
  assert_true(buffer.loaded and buffer.take_unsaved, "an unsaved take")
  S.lib.samples.set(1, "tempo", 96)   -- the take's own settings
  local take_number = buffer.take_number
  lost_then_refused(context, 1, "/tmp/corrupt.wav")
  assert_equal(buffer.name, "take 1", "the take's name")
  assert_equal(buffer.path, nil, "no path: it was never written")
  assert_true(buffer.loaded, "its audio still plays")
  assert_true(buffer.take_unsaved, "still unsaved")
  assert_equal(buffer.take_number, take_number, "the same take")
  assert_equal(buffer.confirm_since, nil, "nothing left to settle")
  assert_true(S.lib.samples.is_bound(1), "bound")
  assert_equal(S.lib.samples.settings(1).tempo, 96, "with its own settings")
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[1], "", "buffers.data names no file for it")
end)

-- #1875: only the gate's resend takes over a lost load's rollback. A
-- player's second load of the same file from the same start, before any
-- report, is a load of its own: the first reached the engine, so a refusal
-- of the second leaves the first's file
test("a player's second load of the same file, refused, keeps the first load's file (#1875)", function()
  local subdir = "same-file-refused-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  assert_equal(S.lib.buffers.status(2), "loaded")
  load_buffer(2, "/tmp/again.wav"); load_buffer(2, "/tmp/again.wav")
  context.clock.run_for(0.5)
  assert_equal(#context.calls_named("loadBuffer"), 3, "both loads sent")
  state_report(context, 2, 2, 0)   -- the first takes effect (its reports no longer act)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, 3))
  state_report(context, 2, 3, 5)   -- the engine keeps the first's 5 s
  context.clock.run_for(2)
  state_report(context, 2, 3, 5)
  assert_equal(buffer.path, "/tmp/again.wav", "the first load's file")
  assert_equal(buffer.name, "again.wav")
  assert_true(buffer.loaded, "loaded")
  assert_equal(S.lib.buffers.status(2), "loaded")
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[2], "/tmp/again.wav", "buffers.data names the file that plays")
end)

-- #1875: a long file's load lost while the engine would check it is sent
-- again through the same entry point: its refusal leaves what played
test("a lost long-file load the gate sends again and the engine refuses leaves the slot as it was (#1875)", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local subdir = "lost-checked-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[1]
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 120, 48000}    -- 120 s: checked
  load_buffer(1, "/tmp/old.wav"); context.clock.run_for(0.2); state_report(context, 1, 1, 8)
  context.clock.run_for(4)
  assert_equal(S.lib.buffers.status(1), "loaded")
  lost_then_refused(context, 1, "/tmp/long.wav")
  assert_equal(buffer.name, "old.wav", "the file the engine still plays")
  assert_equal(buffer.path, "/tmp/old.wav")
  assert_true(buffer.loaded, "still loaded")
  assert_equal(buffer.checking_from, nil, "no check left"); assert_equal(buffer.checking_load, nil)
  assert_equal(buffer.confirm_since, nil, "nothing left to settle")
  assert_equal(S.lib.buffers.status(1), "loaded")
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[1], "/tmp/old.wav", "buffers.data keeps the file that plays")
end)

-- #2013: a recording sent after a load empties the slot's pending loads
-- (lib/record.lua's record_buffer: a failure of an earlier load changes
-- nothing now), so the gate's resend of a lost load a recording followed
-- names no entry of its own. Here both the load and the take bound to it
-- were lost: the take settles as lost first (a canceled one), then the
-- gate sends the load again. The slot as the lost take's cancel left it
-- (empty) is not what the engine holds (#2041): the resend takes over the
-- lost load's entry state and rollback, which the take kept, as a resend
-- of a lost load with its entry does (#1875), never the slot at the resend
test("the gate's resend of a lost load a lost take followed takes over the load's rollback (#2013, #2041)", function()
  local subdir = "lost-then-recorded-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  assert_equal(S.lib.buffers.status(2), "loaded")
  context.clear_engine_calls()
  context.lose_engine_call("loadBuffer")
  load_buffer(2, "/tmp/corrupt.wav")
  local lost_number = buffer.loads_sent
  context.lose_engine_call("recordBufferAfterLoad")
  record_buffer(2)
  local lost = context.lost_engine_calls
  assert_equal(lost[#lost].name, "recordBufferAfterLoad", "the take went bound to the lost load, and was lost")
  assert_equal(#buffer.pending_loads, 0, "the recording leaves no pending load")
  -- the slot as the lost take's cancel left it, at the moment of the resend
  local at_resend
  local reload_lost = S.lib.buffers.reload_lost
  S.lib.buffers.reload_lost = function(...)
    at_resend = {name = buffer.name, path = buffer.path, loaded = buffer.loaded}
    return reload_lost(...)
  end
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "the gate sent the lost load again")
  assert_equal(loads[1].args[2], "/tmp/corrupt.wav")
  assert_true(at_resend ~= nil, "through reload_lost")
  assert_equal(at_resend.name, "empty", "the lost take's cancel had left the slot empty")
  local function as_before_load(state, what)
    assert_equal(state.name, "good.wav", what .. ": the name")
    assert_equal(state.path, "/tmp/good.wav", what .. ": the path")
    assert_true(state.loaded, what .. ": loaded")
  end
  local rollback = buffer.load_rollback
  assert_true(rollback ~= nil and rollback.first == lost_number, "the resend keeps the lost load's rollback")
  as_before_load(rollback.previous, "rooted in what the lost load replaced")
  local entry = buffer.pending_loads[#buffer.pending_loads]
  assert_equal(entry.number, buffer.loads_sent, "the newest entry is the resend's own")
  as_before_load(entry.previous, "its entry gives back what the lost load replaced, not the slot at the resend")
  cleanup()
end)

-- #2041: the same two lost commands, and the engine refuses the resend.
-- The take was bound to the lost load, and the gate resends a load only
-- while the slot's count differs, which a bound take that arrived would
-- have settled: neither reached the engine, which still plays the file the
-- slot held before both. The slot shows it again, and buffers.data keeps it
test("a lost load, a lost take bound to it and a refused resend give the earlier file back (#2041)", function()
  local subdir = "lost-load-and-take-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  context.clear_engine_calls()
  context.lose_engine_call("loadBuffer")
  load_buffer(2, "/tmp/corrupt.wav")
  context.lose_engine_call("recordBufferAfterLoad")
  record_buffer(2)
  assert_equal(#context.lost_engine_calls, 2, "the load and the take bound to it were lost")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "the gate sent the lost load again")
  -- the engine keeps good.wav: its length under the reload's number, then the refusal
  state_report(context, 2, buffer.loads_sent, 4)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))
  context.clock.run_for(2)
  state_report(context, 2, buffer.loads_sent, 4)   -- the next periodic report
  assert_equal(buffer.name, "good.wav", "the name of the file the engine still plays")
  assert_equal(buffer.path, "/tmp/good.wav", "and its path")
  assert_equal(params:get("buf2_file"), "/tmp/good.wav", "and its file param")
  assert_true(buffer.loaded, "loaded")
  assert_equal(buffer.seconds, 4, "its length")
  assert_equal(S.lib.buffers.status(2), "loaded")
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[2], "/tmp/good.wav", "buffers.data keeps the file that plays")
end)

-- #2090: the same two lost commands, then K3 stops the take before the
-- gate's check. The stop is the slot's latest change, so the gate does not
-- resend the load (a resend after it could undo a take that did arrive:
-- the stop erases the engine's mark of a take bound to the load); the
-- check's slot bit still says the load never arrived, which settles it as
-- a refusal that changed nothing would. The engine still plays good.wav,
-- 4 s: the slot shows it and buffers.data keeps it, with no take or clock
-- left, for a plain take and a synced one
local function lost_load_take_then_stop(context, synced)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  if synced then params:set("record_sync", 3) end
  context.clear_engine_calls()
  context.lose_engine_call("loadBuffer")
  load_buffer(2, "/tmp/corrupt.wav")
  context.lose_engine_call("recordBufferAfterLoad")
  record_buffer(2); context.clock.run_for(0.2)
  assert_equal(#context.lost_engine_calls, 2, "the load and the take bound to it were lost")
  record_buffer(2)   -- K3
  assert_equal(#context.calls_named("stopRecord"), 1, "the stop reached the engine, which had no take to stop")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  assert_equal(#context.calls_named("loadBuffer"), 0, "the load is not sent again after the stop")
  -- the engine adopted Lua's count at the check and still holds good.wav
  for _ = 1, 3 do context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, 4) end
end
for _, synced in ipairs({false, true}) do
  local kind = synced and "synced" or "plain"
  test("a lost load, its lost " .. kind .. " take and a stop before the check give the earlier file back (#2090)", function()
    local context = load_strata({ data_subdir = "lost-take-stopped-" .. kind .. "-" .. math.random(1, 1e9),
      paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    lost_load_take_then_stop(context, synced)
    assert_equal(buffer.name, "good.wav", "the name of the file the engine still plays")
    assert_equal(buffer.path, "/tmp/good.wav", "and its path")
    assert_equal(params:get("buf2_file"), "/tmp/good.wav", "and its file param")
    assert_true(buffer.loaded, "loaded")
    assert_equal(buffer.seconds, 4, "its length")
    assert_equal(S.lib.buffers.status(2), "loaded")
    assert_equal(S.lib.record.state(2), nil, "no take left")
    assert_equal(S.lib.record.clock_role(2), nil, "no record clock left")
    save_buffers_to_disk()
    assert_equal(context.tab.load(context.data_dir .. "strata/buffers.data").paths[2], "/tmp/good.wav",
      "buffers.data keeps the file that plays")
  end)

  test("after a lost load, its lost " .. kind .. " take and a stop, a later load and take work (#2090)", function()
    local context = load_strata({ data_subdir = "lost-take-stopped-next-" .. kind .. "-" .. math.random(1, 1e9),
      paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    lost_load_take_then_stop(context, synced)
    params:set("record_sync", 1)
    context.clear_engine_calls()
    record_buffer(2)
    assert_equal(#context.calls_named("recordBufferRequest"), 1, "a later take is sent, bound to no load")
    local function report(code) context.polls.fire("recordState", -((buffer.records_sent * 4 + code) * 8 + 1)) end
    report(1)   -- recording
    assert_equal(S.lib.buffers.status(2), "recording", "and records")
    record_buffer(2)   -- K3
    state_report(context, 2, buffer.loads_sent, 2)
    report(2)   -- ended
    context.clock.run_for(1)
    assert_equal(buffer.name, "take 2", "the take settles")
    assert_equal(S.lib.record.state(2), nil, "and ends")
    load_buffer(2, "/tmp/next.wav")
    assert_equal(#context.calls_named("loadBuffer"), 1, "a later load is sent")
    context.clock.run_for(0.2)
    state_report(context, 2, buffer.loads_sent, 0); state_report(context, 2, buffer.loads_sent, 5)
    assert_equal(buffer.name, "next.wav", "and settles")
    assert_equal(S.lib.buffers.status(2), "loaded")
    save_buffers_to_disk()
    assert_equal(context.tab.load(context.data_dir .. "strata/buffers.data").paths[2], "/tmp/next.wav")
  end)
end

-- #2090: the load lost and the take bound to it arrived, then the stop.
-- The stop erased the engine's mark of the take, so the check's slot bit
-- reads as when both were lost: the load is never sent again over the
-- take, and what the take replaced is the file the engine played. A take
-- that recorded settles on its own audio; one stopped before it started
-- (its "canceled" before the check) gives the earlier file back
for _, outcome in ipairs({"ended", "canceled"}) do
  test("a lost load, its bound take that arrived and was " .. outcome .. ", and a stop: no resend over it (#2090)", function()
    local context = load_strata({ data_subdir = "lost-load-take-" .. outcome .. "-" .. math.random(1, 1e9),
      paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    local function report(code) context.polls.fire("recordState", -((buffer.records_sent * 4 + code) * 8 + 1)) end
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    context.clear_engine_calls()
    context.lose_engine_call("loadBuffer")
    load_buffer(2, "/tmp/corrupt.wav")
    record_buffer(2)
    assert_equal(#context.calls_named("recordBufferAfterLoad"), 1, "the take went bound to the lost load, and arrived")
    if outcome == "ended" then
      report(1)   -- recording
      context.clock.run_for(0.5)
      record_buffer(2)   -- K3
      state_report(context, 2, 1, 0.5); report(2)   -- under the engine's count, one below Lua's
    else
      record_buffer(2)   -- K3 before the take started
      report(3); state_report(context, 2, 1, 4)
    end
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
    assert_equal(#context.calls_named("loadBuffer"), 0, "the load is never sent again over the take")
    for _ = 1, 3 do context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, outcome == "ended" and 0.5 or 4) end
    local plays = outcome == "ended" and "take 2" or "good.wav"
    assert_equal(buffer.name, plays, "what the engine plays")
    assert_true(buffer.loaded, "loaded")
    assert_equal(S.lib.record.state(2), nil, "no take left")
    assert_equal(S.lib.record.clock_role(2), nil, "no record clock left")
    save_buffers_to_disk()
    assert_equal(context.tab.load(context.data_dir .. "strata/buffers.data").paths[2],
      outcome == "ended" and scratch_take_path(2) or "/tmp/good.wav")
  end)
end

-- #2090: the verdict can come while the take sent right after the load is
-- still the slot's (stopped, its outcome not reported yet: a take sent to
-- the server reports its cancel after a read). The take then gives back,
-- at its cancel, what the load replaced
test("the gate's verdict on a lost load reaches a stopped take sent right after it (#2090)", function()
  local context = load_strata({ data_subdir = "lost-load-finishing-" .. math.random(1, 1e9),
    paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  load_buffer(2, "/tmp/corrupt.wav")
  local lost = buffer.loads_sent
  record_buffer(2); record_buffer(2)   -- the take, then K3
  assert_true(S.lib.record.state(2) ~= nil, "the take is still the slot's")
  S.lib.buffers.load_lost(2, lost)
  assert_equal(S.lib.record.state(2).previous.path, "/tmp/good.wav", "it now gives back what the load replaced")
  context.polls.fire("recordState", -((buffer.records_sent * 4 + 3) * 8 + 1))   -- canceled
  state_report(context, 2, buffer.loads_sent, 4)
  assert_equal(buffer.name, "good.wav", "the file the engine plays")
  assert_true(buffer.loaded, "loaded")
  save_buffers_to_disk()
  assert_equal(context.tab.load(context.data_dir .. "strata/buffers.data").paths[2], "/tmp/good.wav")
end)

-- #2090: two loads in one check span, a.wav then b.wav, the plain take
-- bound to b.wav lost, then K3. The check's slot bit says only that some
-- load in the span was lost: the slot weighs every state the engine could
-- hold (good.wav, a.wav, b.wav) by the length it reports next, and names no
-- file while the lengths cannot tell; buffers.data keeps good.wav, the
-- last settled state, until then
local function saved_file(context, slot)
  return context.tab.load(context.data_dir .. "strata/buffers.data").paths[slot]
end
local function two_loads_take_then_stop(context, spec)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  for name, seconds in pairs({["good.wav"] = 4, ["a.wav"] = spec.a, ["b.wav"] = spec.b}) do
    context.audio.register("/tmp/" .. name, {channels = 2, frames = seconds * rate, rate = rate})
  end
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  context.clear_engine_calls()
  if spec.lost ~= "b" then context.lose_engine_call("loadBuffer") end
  load_buffer(2, "/tmp/a.wav"); context.clock.run_for(0.05)
  if spec.lost ~= "a" then context.lose_engine_call("loadBuffer") end
  load_buffer(2, "/tmp/b.wav"); context.clock.run_for(0.05)
  context.lose_engine_call("recordBufferAfterLoad")
  record_buffer(2); context.clock.run_for(0.2)
  record_buffer(2)   -- K3
  local loads = #context.calls_named("loadBuffer")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  assert_equal(#context.calls_named("loadBuffer"), loads, "no load is sent again after the stop")
  save_buffers_to_disk()
  assert_equal(saved_file(context, 2), "/tmp/good.wav", "buffers.data keeps the last settled file meanwhile")
  for _ = 1, 3 do context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, spec.held) end
end
for _, case in ipairs({
  {name = "a.wav lost, b.wav arrived: b.wav", plays = "b.wav", spec = {lost = "a", a = 3, b = 6, held = 6}},
  {name = "a.wav arrived, b.wav lost: a.wav", plays = "a.wav", spec = {lost = "b", a = 3, b = 6, held = 3}},
  {name = "both lost: good.wav", plays = "good.wav", spec = {lost = "both", a = 3, b = 6, held = 4}},
}) do
  test("two loads in a check span, the take bound to the newer lost, a stop: " .. case.name .. " (#2090)", function()
    local context = load_strata({ data_subdir = "two-loads-stop-" .. math.random(1, 1e9), paced_engine = true })
    finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    two_loads_take_then_stop(context, case.spec)
    assert_equal(buffer.name, case.plays, "the file the engine plays")
    assert_equal(buffer.path, "/tmp/" .. case.plays)
    assert_true(buffer.loaded, "loaded")
    assert_equal(S.lib.buffers.status(2), "loaded")
    assert_equal(S.lib.record.state(2), nil, "no take left")
    assert_equal(S.lib.record.clock_role(2), nil, "no record clock left")
    context.clock.run_for(0.5)
    assert_equal(saved_file(context, 2), "/tmp/" .. case.plays, "buffers.data keeps it")
  end)
end

test("two loads of one length in a check span, the take lost, a stop: the slot names no file (#2090)", function()
  local context = load_strata({ data_subdir = "two-loads-equal-" .. math.random(1, 1e9), paced_engine = true })
  finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  two_loads_take_then_stop(context, {lost = "a", a = 6, b = 6, held = 6})
  assert_equal(buffer.path, nil, "a.wav and b.wav cannot be told apart")
  assert_equal(S.lib.buffers.status(2), "unsettled")
  context.clock.run_for(0.5)
  assert_equal(saved_file(context, 2), "/tmp/good.wav", "buffers.data keeps the last settled file")
end)

-- #1875: of two loads in one check span the gate resends the newest even
-- when only the older was lost. A newest load the engine has reported
-- under its own number reached it, so its resend is a plain reload: a
-- refusal keeps the file the slot holds, never the lost older one. (The
-- orders Lua cannot tell apart are named in docs/notes/lua/buffers.md)
local function lost_then_newer(context, slot, older, newer)
  context.clear_engine_calls()
  context.lose_engine_call("loadBuffer")
  load_buffer(slot, older)
  load_buffer(slot, newer)
  context.clock.run_for(0.5)
end

test("the gate's resend of a reported newer load, refused, keeps the newer file (#1875)", function()
  local subdir = "lost-older-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  lost_then_newer(context, 2, "/tmp/a.wav", "/tmp/b.wav")
  -- b.wav reaches the engine and takes effect, reported under its own
  -- number. The engine counts a lost load's successors one lower until a
  -- check adopts Lua's count and answers in the same handler, so this
  -- order needs that answer lost and a later one carrying the retained
  -- slot bit (#1551) to send the resend (#2064: the engine's own order is
  -- the tests below)
  state_report(context, 2, 3, 0); state_report(context, 2, 3, 6)
  assert_equal(S.lib.buffers.status(2), "loaded")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  local loads = context.calls_named("loadBuffer")
  assert_equal(loads[#loads].args[2], "/tmp/b.wav", "the gate sent the newer load again")
  state_report(context, 2, buffer.loads_sent, 6)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))
  context.clock.run_for(2)
  state_report(context, 2, buffer.loads_sent, 6)
  assert_equal(buffer.path, "/tmp/b.wav", "the file the engine still plays")
  assert_equal(buffer.name, "b.wav")
  assert_true(buffer.loaded, "loaded")
  assert_equal(S.lib.buffers.status(2), "loaded")
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[2], "/tmp/b.wav", "buffers.data names the file that plays")
end)

-- #2064: the same two loads in the engine's own order. Whichever of the
-- two is lost, the one that arrives is numbered as the older one until
-- the check adopts Lua's count, and the check's answer sends the resend
-- at once: Lua sees the same reports, the same answer and the same resend
-- whether the engine holds a.wav (the newer lost) or b.wav (the older
-- lost). Only the length the engine reports after refusing the resend
-- tells them apart. `files` gives each file's length in seconds (nil: a
-- file norns cannot inspect), `held` the length the engine reports (by
-- default the file it holds; "slot": the slot's length), `b_start` the
-- start b.wav loads from, `empty` starts from an empty slot, `dir` holds
-- a.wav and b.wav (/tmp/ by default)
local function two_loads_one_lost(context, lost, arrived_reports, files)
  files = files or {}
  local dir = files.dir or "/tmp/"
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  context.audio.register("/tmp/good.wav", {channels = 2, frames = 4 * rate, rate = rate})
  for _, name in ipairs({"a", "b"}) do
    if files[name] then context.audio.register(dir .. name .. ".wav", {channels = 2, frames = files[name] * rate, rate = rate}) end
  end
  local held = files.held or (lost == "older" and files.b or files.a) or 6
  if held == "slot" then held = S.performance.buffer_seconds end
  if not files.empty then
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  end
  context.clock.run_for(4)
  context.clear_engine_calls()
  if lost == "older" then context.lose_engine_call("loadBuffer") end
  load_buffer(2, dir .. "a.wav")
  context.clock.run_for(0.1)
  if lost == "newer" then context.lose_engine_call("loadBuffer") end
  load_buffer(2, dir .. "b.wav", files.b_start)
  context.clock.run_for(0.5)
  assert_equal(#context.lost_engine_calls, 1, "one load lost")
  assert_equal(context.lost_engine_calls[1].args[2], dir .. (lost == "older" and "a.wav" or "b.wav"))
  -- the arrived load under the engine's own count (one below Lua's)
  arrived_reports(context.engine_commands_area.loads[1], held)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  local loads = context.calls_named("loadBuffer")
  assert_equal(loads[#loads].args[2], dir .. "b.wav", "the gate sent the newer load again")
  -- the engine refuses it: the length it holds under the resend's number, then the failure
  state_report(context, 2, buffer.loads_sent, held)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))
  context.clock.run_for(2)
  state_report(context, 2, buffer.loads_sent, held)   -- the next periodic report
end
local function took_effect(context)
  return function(number, held) state_report(context, 2, number, 0); state_report(context, 2, number, held) end
end
local function saved_path(context, slot)
  return context.tab.load(context.data_dir .. "strata/buffers.data").paths[slot]
end

-- the reported length matches one file's (its rate, start and the slot's
-- cap): the slot shows, and buffers.data keeps, the file the engine plays
for _, case in ipairs({
  {lost = "older", files = {a = 3, b = 6}, plays = "b.wav", seconds = 6, name = "the older lost"},
  {lost = "newer", files = {a = 3, b = 6}, plays = "a.wav", seconds = 3, name = "the newer lost"},
  {lost = "older", files = {a = 3, b = 10, b_start = 4, held = 6}, plays = "b.wav", seconds = 6,
    name = "the older lost, the newer loaded 4 s in"},
  {lost = "older", files = {a = 3, b = 30, held = "slot"}, plays = "b.wav", seconds = "slot",
    name = "the older lost, the newer longer than the slot holds"},
}) do
  test("a refused resend of two loads of different lengths, " .. case.name .. ", shows the file the engine plays (#2064)", function()
    local subdir = "two-loads-" .. case.lost .. "-" .. math.random(1, 1e9)
    local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    two_loads_one_lost(context, case.lost, took_effect(context), case.files)
    local plays = "/tmp/" .. case.plays
    assert_equal(buffer.path, plays, "the file the engine plays")
    assert_equal(buffer.name, case.plays)
    assert_equal(params:get("buf2_file"), plays)
    assert_equal(buffer.seconds, case.seconds == "slot" and S.performance.buffer_seconds or case.seconds)
    assert_equal(buffer.start, case.files.b_start and case.plays == "b.wav" and case.files.b_start or 0, "from its start")
    assert_equal(S.lib.buffers.status(2), "loaded")
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), plays, "buffers.data names the file that plays")
  end)
end

-- the length cannot tell them apart (equal lengths, or a length neither
-- file gives): the slot names no file, and buffers.data keeps the older
-- one, the file the refusal did not name, so a restart still loads one
for _, case in ipairs({
  {lost = "older", files = {a = 6, b = 6}, name = "the older lost, equal lengths"},
  {lost = "newer", files = {a = 6, b = 6}, name = "the newer lost, equal lengths"},
  {lost = "older", files = {a = 3, b = 6, held = 5}, name = "a length neither file gives"},
  {lost = "older", files = {a = 20, b = 30, held = "slot"}, name = "both longer than the slot holds"},
}) do
  test("a refused resend of two loads, " .. case.name .. ", names no file and keeps the older in buffers.data (#2064)", function()
    local subdir = "two-loads-undecided-" .. math.random(1, 1e9)
    local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    two_loads_one_lost(context, case.lost, took_effect(context), case.files)
    assert_equal(buffer.path, nil, "no file named")
    assert_true(not buffer.loaded, "not shown loaded")
    assert_equal(S.lib.buffers.status(2), "unsettled", "the slot says it is not known")
    assert_true(not S.lib.buffers.is_free(2), "and the fill leaves it alone")
    for _ = 1, 5 do context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, buffer.seconds) end
    assert_equal(S.lib.buffers.status(2), "unsettled", "periodic reports leave it")
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), "/tmp/a.wav", "buffers.data keeps the older file")
  end)
end

test("a restart after an undecided refused resend loads the older file (#2064)", function()
  local subdir = "two-loads-restart-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  util.make_dir(context.audio_dir)
  for _, name in ipairs({"a.wav", "b.wav"}) do io.open(context.audio_dir .. name, "w"):close() end
  two_loads_one_lost(context, "older", took_effect(context), {a = 6, b = 6, dir = context.audio_dir})
  cleanup()
  context = load_strata({ data_subdir = subdir })
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "one slot restored")
  assert_equal(loads[1].args[1], 1); assert_equal(loads[1].args[2], context.audio_dir .. "a.wav", "the older file")
end)

-- a load, a clear or a recording ends the undecided state: the slot and
-- buffers.data then follow what replaced it
for _, ending in ipairs({"load", "clear", "recording"}) do
  test("a " .. ending .. " ends an undecided refused resend's state (#2064)", function()
    local subdir = "two-loads-end-" .. ending .. "-" .. math.random(1, 1e9)
    local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    two_loads_one_lost(context, "newer", took_effect(context), {a = 6, b = 6})
    assert_equal(S.lib.buffers.status(2), "unsettled")
    local expected
    if ending == "load" then
      load_buffer(2, "/tmp/c.wav"); context.clock.run_for(0.2)
      state_report(context, 2, buffer.loads_sent, 0); state_report(context, 2, buffer.loads_sent, 2)
      assert_equal(S.lib.buffers.status(2), "loaded"); assert_equal(buffer.name, "c.wav")
      expected = "/tmp/c.wav"
    elseif ending == "clear" then
      clear_buffer(2); context.clock.run_for(0.2)
      state_report(context, 2, buffer.loads_sent, 0)
      assert_equal(S.lib.buffers.status(2), "empty")
      expected = ""
    else
      record_buffer(2); context.clock.run_for(0.2)
      assert_equal(S.lib.buffers.status(2), "recording")
      expected = ""
    end
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), expected, "buffers.data follows what replaced it")
  end)
end

-- a recording canceled before it changed the slot (a synced take armed,
-- K3 before its start) leaves the engine as it was: the slot is undecided
-- again with its candidates, and buffers.data keeps the older file
for _, synced in ipairs({false, true}) do
  test("a " .. (synced and "synced " or "") .. "take canceled before it prepared the slot gives an undecided state back (#2064)", function()
    local subdir = "two-loads-canceled-" .. math.random(1, 1e9)
    local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    two_loads_one_lost(context, "newer", took_effect(context), {a = 6, b = 6})
    assert_equal(S.lib.buffers.status(2), "unsettled")
    local function record_report(state)
      context.polls.fire("recordState", -((buffer.records_sent * 4 + state) * 8 + 1))
    end
    if synced then params:set("record_sync", 3) else params:set("record_threshold", 3) end
    record_buffer(2)
    record_report(0)   -- armed
    assert_equal(S.lib.buffers.status(2), "armed")
    record_buffer(2)   -- K3 before it starts
    record_report(3)   -- canceled
    state_report(context, 2, buffer.loads_sent, 6)   -- the slot as it was
    context.clock.run_for(6)
    state_report(context, 2, buffer.loads_sent, 6)
    assert_equal(buffer.path, nil, "no file named")
    assert_equal(S.lib.buffers.status(2), "unsettled", "undecided again")
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), "/tmp/a.wav", "buffers.data keeps the older file")
  end)
end

-- #2064: every state the engine could hold is a candidate: the state Lua
-- last knew it reached and each change sent since, whichever of them were
-- lost. `spec.before`: "good" (good.wav, 4 s, settled), "empty", "clear"
-- (good.wav, then a clear) or "take" (good.wav, then a recording);
-- `spec.loads`: {name, seconds (nil: not readable), lost} in order;
-- `spec.held`: the length the engine reports for what it holds; `spec.cap`:
-- the slot length Lua reads meanwhile. The gate resends the newest load,
-- which the engine refuses
local function lost_loads(context, spec)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  if spec.cap then S.performance.buffer_seconds = spec.cap end
  context.audio.register("/tmp/good.wav", {channels = 2, frames = 4 * rate, rate = rate})
  for _, load in ipairs(spec.loads) do
    if load[2] then context.audio.register("/tmp/" .. load[1], {channels = 2, frames = load[2] * rate, rate = rate}) end
  end
  if spec.before ~= "empty" then
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  end
  context.clock.run_for(4)
  if spec.before == "clear" then clear_buffer(2); context.clock.run_for(0.1) end
  if spec.before == "lost clear" then context.lose_engine_call("clearBuffer"); clear_buffer(2); context.clock.run_for(0.1) end
  if spec.before == "take" then record_buffer(2); context.clock.run_for(0.1) end
  context.clear_engine_calls()
  for _, load in ipairs(spec.loads) do
    if load[3] then context.lose_engine_call("loadBuffer") end
    load_buffer(2, "/tmp/" .. load[1])
    context.clock.run_for(0.1)
  end
  context.clock.run_for(0.4)
  -- what arrived takes effect, reported under the engine's own count
  local engine_count = context.engine_commands_area.loads[1]
  state_report(context, 2, engine_count, 0); state_report(context, 2, engine_count, spec.held)
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  local loads = context.calls_named("loadBuffer")
  assert_equal(loads[#loads].args[2], "/tmp/" .. spec.loads[#spec.loads][1], "the gate sent the newest load again")
  state_report(context, 2, buffer.loads_sent, spec.held)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))
  context.clock.run_for(2)
  state_report(context, 2, buffer.loads_sent, spec.held)
end

for _, case in ipairs({
  {name = "x arrives, a and b lost, x the only length that fits", plays = "x.wav", seconds = 5,
    spec = {before = "good", loads = {{"x.wav", 5}, {"a.wav", 3, true}, {"b.wav", 6, true}}, held = 5}},
  {name = "w and x arrive, a and b lost, x the only length that fits", plays = "x.wav", seconds = 5,
    spec = {before = "good", loads = {{"w.wav", 2}, {"x.wav", 5}, {"a.wav", 3, true}, {"b.wav", 6, true}}, held = 5}},
  {name = "every load lost, the earlier file the only length that fits", plays = "good.wav", seconds = 4,
    spec = {before = "good", loads = {{"a.wav", 3, true}, {"b.wav", 6, true}}, held = 4}},
  {name = "after a clear, a arrives, b lost", plays = "a.wav", seconds = 3,
    spec = {before = "clear", loads = {{"a.wav", 3}, {"b.wav", 6, true}}, held = 3}},
  {name = "after a clear, every load lost: 0 s is the cleared slot", plays = nil, seconds = 0,
    spec = {before = "clear", loads = {{"a.wav", 3, true}, {"b.wav", 6, true}}, held = 0}},
  {name = "from an empty slot, every load lost: 0 s is the empty slot", plays = nil, seconds = 0,
    spec = {before = "empty", loads = {{"a.wav", 3, true}, {"b.wav", 6, true}}, held = 0}},
  -- (#2096) the first load's state after the lost clear holds the clear's candidates
  {name = "after a lost clear, every load lost: the file before the clear", plays = "good.wav", seconds = 4,
    spec = {before = "lost clear", loads = {{"a.wav", 3, true}, {"b.wav", 6, true}}, held = 4}},
}) do
  test("a refused resend settles on the one state of every unresolved one that gives the length: " .. case.name .. " (#2064)", function()
    local subdir = "lost-loads-" .. math.random(1, 1e9)
    local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    lost_loads(context, case.spec)
    if case.plays then
      assert_equal(buffer.path, "/tmp/" .. case.plays, "the file the engine plays")
      assert_equal(buffer.name, case.plays)
      assert_equal(S.lib.buffers.status(2), "loaded")
    else
      assert_equal(buffer.path, nil, "no file")
      assert_equal(S.lib.buffers.status(2), "empty", "the empty slot the engine has")
    end
    assert_equal(buffer.seconds, case.seconds)
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), case.plays and ("/tmp/" .. case.plays) or "", "buffers.data names what plays")
  end)
end

for _, case in ipairs({
  {name = "x arrives, a and b lost, a as long as x",
    spec = {before = "good", loads = {{"x.wav", 3}, {"a.wav", 3, true}, {"b.wav", 6, true}}, held = 3}},
  {name = "w and x arrive, a and b lost, a as long as x",
    spec = {before = "good", loads = {{"w.wav", 2}, {"x.wav", 3}, {"a.wav", 3, true}, {"b.wav", 6, true}}, held = 3}},
  -- v (1 s) arrives and the five after it are lost: v's state is no longer
  -- tracked, so w, as long as v, cannot be taken for it
  {name = "more unresolved loads than the slot tracks",
    spec = {before = "good", loads = {{"v.wav", 1}, {"w.wav", 1, true}, {"x.wav", 5, true}, {"y.wav", 7, true},
      {"a.wav", 3, true}, {"b.wav", 6, true}}, held = 1}},
  {name = "a recording among them",
    spec = {before = "take", loads = {{"a.wav", 3}, {"b.wav", 6, true}}, held = 3}},
}) do
  test("a refused resend stays undecided when its unresolved states cannot be told apart: " .. case.name .. " (#2064)", function()
    local subdir = "lost-loads-undecided-" .. math.random(1, 1e9)
    local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    lost_loads(context, case.spec)
    assert_equal(buffer.path, nil, "no file named")
    assert_equal(S.lib.buffers.status(2), "unsettled", "the slot says it is not known")
    for _ = 1, 3 do context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, case.spec.held) end
    assert_equal(S.lib.buffers.status(2), "unsettled", "periodic reports leave it")
  end)
end

-- The engine caps a load at its own slot length, which Lua learns from the
-- poll and which only ever lowers Lua's (docs/notes/lua/performance.md):
-- until then a length the cap decides could be any from the standard
-- slot's to Lua's. Here the engine's slots hold 24 s while Lua still reads
-- 30: b.wav (40 s) gives 24 s as a.wav (24 s) does, and the slot never
-- takes a.wav for it, before the poll lowers Lua's length or after
test("a refused resend's length match allows every slot length the engine may still have (#2064)", function()
  local subdir = "lost-loads-cap-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  lost_loads(context, {before = "good", cap = 30, loads = {{"a.wav", 24, true}, {"b.wav", 40}}, held = 24})
  assert_equal(buffer.path, nil, "never a.wav, whose length the engine's cap may give b.wav too")
  assert_equal(S.lib.buffers.status(2), "unsettled")
  S.performance.buffer_seconds = 24   -- the poll's slot length, later
  for _ = 1, 3 do context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, 24) end
  assert_equal(buffer.path, nil, "nor after Lua's slot length lowers")
  assert_equal(S.lib.buffers.status(2), "unsettled")
end)

-- #2096: a clear is a change the engine may not have made, as an unresolved
-- load is: the gate sends a lost clear again only while it is the slot's
-- latest change, so one load after it leaves the engine with the file the
-- clear replaced. `spec.before`: "good" (good.wav, 4 s) or "empty";
-- `spec.clear`: "lost" or "arrived" (its 0 s reported); `spec.load`: nil,
-- "lost" (then the gate's resend, refused), "refused" (it arrives and is
-- refused) or "succeeds"; `spec.a`: a.wav's length; `spec.held`: what the
-- engine then reports
local function clear_then_load(context, spec)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  context.audio.register("/tmp/good.wav", {channels = 2, frames = 4 * rate, rate = rate})
  context.audio.register("/tmp/a.wav", {channels = 2, frames = (spec.a or 3) * rate, rate = rate})
  if spec.before == "good" then
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  end
  context.clock.run_for(4)
  context.clear_engine_calls()
  if spec.clear == "lost" then context.lose_engine_call("clearBuffer") end
  clear_buffer(2); context.clock.run_for(0.1)
  if spec.clear == "arrived" then state_report(context, 2, buffer.loads_sent, 0) end
  if spec.load then
    if spec.load == "lost" then context.lose_engine_call("loadBuffer") end
    load_buffer(2, "/tmp/a.wav"); context.clock.run_for(0.5)
    local number = context.engine_commands_area.loads[1]
    if spec.load == "refused" then
      state_report(context, 2, number, spec.held)
      context.polls.fire("bufferLoadFailed", load_failed_value(2, number))
    elseif spec.load == "succeeds" then
      state_report(context, 2, number, 0); state_report(context, 2, number, spec.a or 3)
    end
  end
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  if spec.load == "lost" then
    local loads = context.calls_named("loadBuffer")
    assert_equal(loads[#loads].args[2], "/tmp/a.wav", "the gate sent the lost load again")
    state_report(context, 2, buffer.loads_sent, spec.held)
    context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))
  end
  for _ = 1, 3 do context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, spec.held) end
end

for _, case in ipairs({
  {name = "a lost clear, then a lost load and a refused resend: good.wav", plays = "good.wav",
    spec = {before = "good", clear = "lost", load = "lost", held = 4}},
  {name = "a lost clear, then a load that arrives and is refused: good.wav", plays = "good.wav",
    spec = {before = "good", clear = "lost", load = "refused", held = 4}},
  {name = "a lost clear, then a load that takes effect: a.wav", plays = "a.wav",
    spec = {before = "good", clear = "lost", load = "succeeds", held = 3}},
  {name = "a clear that arrived, then a refused load: empty", plays = nil,
    spec = {before = "good", clear = "arrived", load = "refused", held = 0}},
  {name = "a clear that arrived, then a lost load and a refused resend: empty", plays = nil,
    spec = {before = "good", clear = "arrived", load = "lost", held = 0}},
  {name = "a lost clear over an empty slot, then a lost load and a refused resend: empty", plays = nil,
    spec = {before = "empty", clear = "lost", load = "lost", held = 0}},
}) do
  test("the slot weighs a clear the engine may not have made: " .. case.name .. " (#2096)", function()
    local subdir = "lost-clear-" .. math.random(1, 1e9)
    local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    clear_then_load(context, case.spec)
    save_buffers_to_disk()
    if case.plays then
      assert_equal(buffer.path, "/tmp/" .. case.plays, "the file the engine plays")
      assert_equal(S.lib.buffers.status(2), "loaded")
      assert_equal(saved_path(context, 2), "/tmp/" .. case.plays, "buffers.data names what plays")
    else
      assert_equal(buffer.path, nil, "no file")
      assert_equal(S.lib.buffers.status(2), "empty", "the empty slot the engine has")
      assert_equal(saved_path(context, 2), "", "buffers.data names none")
    end
  end)
end

-- #2107, round 2: a clear sent while x.wav (of a length Lua cannot know)
-- was loading, then a load refused: the slot weighs the cleared slot
-- against what the clear may not have replaced, and the unknown length
-- keeps any length from deciding. The check answered with the buffers'
-- count clean covers the clear, which then holds the slot: empty, with no
-- player action
test("a clear over a loading file, then a refused load: undecided until a check shows the clear arrived (#2107)", function()
  local context = load_strata({ data_subdir = "clear-proof-" .. math.random(1, 1e9), paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  context.audio.register("/tmp/a.wav", {channels = 2, frames = 3 * rate, rate = rate})
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  load_buffer(2, "/tmp/x.wav"); context.clock.run_for(0.1)   -- x.wav: no length Lua can read
  clear_buffer(2); context.clock.run_for(0.1)
  load_buffer(2, "/tmp/a.wav"); context.clock.run_for(0.1)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))
  state_report(context, 2, buffer.loads_sent, 0)
  assert_equal(S.lib.buffers.status(2), "unsettled", "before the check")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)   -- the check, answered
  for _ = 1, 3 do context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, 0) end
  assert_equal(S.lib.buffers.status(2), "empty", "the clear holds the slot")
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), "", "buffers.data names none")
end)

-- #2096: a refused file is never a candidate, even when it gives the
-- earlier file's length: the engine holds good.wav or the cleared slot
for _, load in ipairs({"lost", "refused"}) do
  test("a lost clear, then a " .. load .. " load as long as the earlier file, settles on the earlier file (#2096)", function()
    local subdir = "lost-clear-equal-" .. math.random(1, 1e9)
    local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    clear_then_load(context, {before = "good", clear = "lost", load = load, a = 4, held = 4})
    assert_equal(buffer.path, "/tmp/good.wav", "the refused a.wav is no candidate")
    assert_equal(S.lib.buffers.status(2), "loaded")
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), "/tmp/good.wav")
  end)
end

-- #2096: while the slot cannot yet tell good.wav from the cleared slot (a
-- refusal, before the engine's next report), it names no file and
-- buffers.data keeps good.wav, the file before the clear
test("a lost clear, then a refused load, names no file until the engine's report (#2096)", function()
  local subdir = "lost-clear-window-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  context.audio.register("/tmp/good.wav", {channels = 2, frames = 4 * rate, rate = rate})
  context.audio.register("/tmp/a.wav", {channels = 2, frames = 3 * rate, rate = rate})
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  context.lose_engine_call("clearBuffer")
  clear_buffer(2); context.clock.run_for(0.1)
  load_buffer(2, "/tmp/a.wav"); context.clock.run_for(0.5)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))
  assert_equal(buffer.path, nil, "no file named")
  assert_equal(S.lib.buffers.status(2), "unsettled")
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), "/tmp/good.wav", "buffers.data keeps the file before the clear")
  state_report(context, 2, buffer.loads_sent, 4)
  assert_equal(buffer.path, "/tmp/good.wav", "the report's 4 s is good.wav's")
end)

-- #2098: a provisional state, one the engine's next length report decides
-- (a canceled take's kept state, #311; an undecided slot, #2064), saves
-- what the settled state it stands for would: a write inside the window,
-- forced here, or the script's exit there, keeps it, and the write after
-- the report saves what the report settled
for _, case in ipairs({
  {held = 4, after = "/tmp/good.wav", name = "the engine kept good.wav"},
  {held = 0, after = "", name = "the take had emptied the slot"},
}) do
  test("a canceled take keeps the earlier file in buffers.data until the length report: " .. case.name .. " (#2098)", function()
    local context = load_strata({ data_subdir = "canceled-window-" .. case.held .. "-" .. math.random(1, 1e9),
      paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    params:set("record_sync", 3)
    record_buffer(2); record_buffer(2)   -- a synced take, then K3 while it waits
    context.polls.fire("recordState", -((buffer.records_sent * 4 + 3) * 8 + 1))   -- canceled
    assert_equal(buffer.path, nil, "the slot shows empty until the report")
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), "/tmp/good.wav", "a write inside the window keeps the earlier file")
    state_report(context, 2, buffer.loads_sent, case.held)
    context.clock.run_for(0.5)   -- the timed write, not forced
    assert_equal(saved_path(context, 2), case.after, "the write after the report saves what it settled")
  end)
end

test("a script exit inside a canceled take's window saves the earlier file (#2098)", function()
  local context = load_strata({ data_subdir = "canceled-exit-" .. math.random(1, 1e9), paced_engine = true })
  finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  params:set("record_sync", 3)
  record_buffer(2); record_buffer(2)
  context.polls.fire("recordState", -((buffer.records_sent * 4 + 3) * 8 + 1))   -- canceled
  cleanup()
  assert_equal(saved_path(context, 2), "/tmp/good.wav", "the exit keeps the earlier file")
end)

-- #2098: the kept state is a take with its own settings: a write inside the
-- window keeps the take's scratch path and its settings
test("a canceled take over a take keeps the take and its settings in buffers.data until the report (#2098)", function()
  local context = load_strata({ data_subdir = "canceled-over-take-" .. math.random(1, 1e9), paced_engine = true })
  finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local function terminal(code) context.polls.fire("recordState", -((buffer.records_sent * 4 + code) * 8 + 1)) end
  record_buffer(2); terminal(1); context.clock.run_for(1.5); record_buffer(2)
  state_report(context, 2, buffer.loads_sent, 1.5); terminal(2)
  context.clock.run_for(3)
  local take_path = buffer.path
  assert_true(take_path ~= nil and buffer.loaded, "a settled take on its scratch path")
  assert_true(S.lib.samples.set(2, "tempo", 96), "the take's own settings")
  params:set("record_sync", 3)
  record_buffer(2); record_buffer(2)   -- a synced take, then K3 while it waits
  terminal(3)                          -- canceled
  save_buffers_to_disk()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[2], take_path, "the take's scratch path")
  assert_equal(saved.settings[2] and saved.settings[2].tempo, 96, "with its settings")
  state_report(context, 2, buffer.loads_sent, 1.5)
  context.clock.run_for(0.5)
  saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[2], take_path, "the report kept the take")
  assert_equal(saved.settings[2] and saved.settings[2].tempo, 96, "and its settings")
end)

-- #2098: a refusal of a file sent before a synced take, arriving after the
-- take's cancel, changes what the cancel kept: buffers.data follows it at
-- once (the timed write), before the length report
test("a refusal after a synced take's cancel moves buffers.data to the file it gives back (#2098)", function()
  local context = load_strata({ data_subdir = "cancel-then-refusal-" .. math.random(1, 1e9), paced_engine = true })
  finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  load_buffer(2, "/tmp/x.wav")
  params:set("record_sync", 3)
  record_buffer(2); record_buffer(2)   -- a synced take right after it, then K3
  context.polls.fire("recordState", -((buffer.records_sent * 4 + 3) * 8 + 1))   -- canceled
  context.clock.run_for(0.5)   -- the cancel's own timed write
  -- (#2100) whether x.wav arrived is unknown: the kept state weighs
  -- good.wav and x.wav, and buffers.data keeps good.wav, the last settled
  assert_equal(saved_path(context, 2), "/tmp/good.wav", "the kept state saves the last settled file")
  context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))   -- x.wav's read failed late
  context.clock.run_for(0.5)   -- the timed write, before any length report
  assert_equal(saved_path(context, 2), "/tmp/good.wav", "the file the cancel now gives back")
end)

-- #2100: good.wav (4 s) settled, x.wav (5 s) sent, then a replace take
-- canceled before it changed the slot, before x.wav's outcome is known.
-- The engine holds x.wav if it arrived (it took effect before the take
-- reached the engine, so its reports come first: a take sent during its
-- read supersedes it), good.wav if it was refused, at once or after the
-- cancel: the slot settles on the one the reported length gives, never an
-- empty slot with a length. While no report of x.wav has come, buffers.data
-- keeps good.wav, the last settled file. For a synced take, a threshold
-- take and a plain one
local function take_over_load(context, kind, outcome)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  context.audio.register("/tmp/good.wav", {channels = 2, frames = 4 * rate, rate = rate})
  context.audio.register("/tmp/x.wav", {channels = 2, frames = 5 * rate, rate = rate})
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  load_buffer(2, "/tmp/x.wav")
  if kind == "synced" then params:set("record_sync", 3) end
  if kind == "threshold" then params:set("record_threshold", 4) end
  local function terminal(code) context.polls.fire("recordState", -((buffer.records_sent * 4 + code) * 8 + 1)) end
  local function refused() context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent)) end
  record_buffer(2)
  if outcome == "arrived" then
    state_report(context, 2, buffer.loads_sent, 0); state_report(context, 2, buffer.loads_sent, 5)
  elseif outcome == "refused at once" then
    refused()
  end
  if kind ~= "plain" then terminal(0) end   -- armed
  record_buffer(2)                          -- K3 before the take changed the slot
  terminal(3)                               -- canceled
  if outcome ~= "arrived" then
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), "/tmp/good.wav", "buffers.data keeps the last settled file meanwhile")
  end
  if outcome == "refused late" then refused() end
  local held = outcome == "arrived" and 5 or 4
  for _ = 1, 3 do state_report(context, 2, buffer.loads_sent, held); context.clock.run_for(1) end
end
for _, kind in ipairs({"synced", "threshold", "plain"}) do
  for _, case in ipairs({{outcome = "arrived", plays = "x.wav", seconds = 5},
      {outcome = "refused at once", plays = "good.wav", seconds = 4},
      {outcome = "refused late", plays = "good.wav", seconds = 4}}) do
    test("a " .. kind .. " take canceled before x.wav's outcome was known, x.wav " .. case.outcome .. ": "
        .. case.plays .. " (#2100)", function()
      local context = load_strata({ data_subdir = "take-over-load-" .. math.random(1, 1e9), paced_engine = true })
      finish_startup(context)
      context.clock.run_for(1)
      local S = local_value("S")
      local buffer = S.buffers[2]
      take_over_load(context, kind, case.outcome)
      assert_equal(buffer.name, case.plays, "the file the engine holds")
      assert_equal(buffer.path, "/tmp/" .. case.plays)
      assert_true(buffer.loaded, "loaded")
      assert_equal(buffer.seconds, case.seconds)
      assert_equal(S.lib.buffers.status(2), "loaded", "never empty with a length")
      assert_equal(S.lib.record.state(2), nil, "no take left")
      assert_equal(saved_path(context, 2), "/tmp/" .. case.plays, "buffers.data keeps it")
    end)
  end
end

-- #2100: two loads in flight, x.wav then y.wav, a synced take canceled,
-- then y.wav's refusal: the engine holds x.wav or good.wav, which the
-- length report tells apart; the refusal never leaves a slot that names
-- no candidate (an empty slot with a length)
for _, case in ipairs({{plays = "x.wav", seconds = 5}, {plays = "good.wav", seconds = 4}}) do
  test("two loads in flight, a synced take canceled, the newer refused, " .. case.seconds .. " s: " .. case.plays
      .. " (#2100)", function()
    local context = load_strata({ data_subdir = "two-in-flight-" .. math.random(1, 1e9), paced_engine = true })
    finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    local rate = S.constants.NORNS_SAMPLE_RATE
    for name, seconds in pairs({["good.wav"] = 4, ["x.wav"] = 5, ["y.wav"] = 6}) do
      context.audio.register("/tmp/" .. name, {channels = 2, frames = seconds * rate, rate = rate})
    end
    local function terminal(code) context.polls.fire("recordState", -((buffer.records_sent * 4 + code) * 8 + 1)) end
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    load_buffer(2, "/tmp/x.wav"); load_buffer(2, "/tmp/y.wav")
    params:set("record_sync", 3)
    record_buffer(2); terminal(0); record_buffer(2); terminal(3)   -- armed, K3, canceled
    context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))   -- y.wav refused
    context.clock.run_for(0.5)
    assert_equal(saved_path(context, 2), "/tmp/good.wav", "buffers.data keeps the last settled file meanwhile")
    for _ = 1, 3 do state_report(context, 2, buffer.loads_sent, case.seconds); context.clock.run_for(1) end
    assert_equal(buffer.name, case.plays, "the file the engine holds")
    assert_true(buffer.loaded, "loaded")
    assert_equal(S.lib.buffers.status(2), "loaded", "never empty with a length")
    assert_equal(saved_path(context, 2), "/tmp/" .. case.plays, "buffers.data keeps it")
  end)
end

-- #2132: more loads in flight than the slot tracks (tracked_loads), none
-- lost, then a synced take sent before any report came back, armed and
-- canceled: each load's 0 s, the last load's length, and the slot settles
-- on the file whose length the engine reports, as with fewer loads, never
-- undecided for good
for _, count in ipairs({4, 5, 7}) do
  test(count .. " loads in flight, a synced take armed and canceled: the last file, by its length (#2132)", function()
    local context = load_strata({ data_subdir = "many-in-flight-" .. math.random(1, 1e9), paced_engine = true })
    finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    local rate = S.constants.NORNS_SAMPLE_RATE
    context.audio.register("/tmp/good.wav", {channels = 2, frames = 4 * rate, rate = rate})
    for i = 1, count do context.audio.register("/tmp/l" .. i .. ".wav", {channels = 2, frames = (4 + i) * rate, rate = rate}) end
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    local function terminal(code) context.polls.fire("recordState", -((buffer.records_sent * 4 + code) * 8 + 1)) end
    for i = 1, count do load_buffer(2, "/tmp/l" .. i .. ".wav") end
    params:set("record_sync", 3)
    record_buffer(2)                                   -- sent before any report came back
    for n = 2, count + 1 do state_report(context, 2, n, 0) end   -- each load's 0 s at its command
    state_report(context, 2, count + 1, 4 + count)     -- the last load's length
    terminal(0); record_buffer(2); terminal(3)         -- armed, K3, canceled
    for _ = 1, 4 do state_report(context, 2, buffer.loads_sent, 4 + count); context.clock.run_for(1) end
    assert_equal(buffer.name, "l" .. count .. ".wav", "the file the engine plays")
    assert_equal(S.lib.buffers.status(2), "loaded")
    assert_equal(saved_path(context, 2), "/tmp/l" .. count .. ".wav", "buffers.data keeps it")
  end)
end

-- #2132, round 1: past BUFFER_STATE_LOADS loads in flight the reports wait
-- for the gate's check (#2104); once it answers and every load is
-- resolved, the length settles the slot on the file the engine plays
for _, count in ipairs({8, 9}) do
  test(count .. " loads in flight, a synced take armed and canceled, a check answered: the last file (#2132)", function()
    local context = load_strata({ data_subdir = "past-wrap-" .. math.random(1, 1e9), paced_engine = true })
    finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    local rate = S.constants.NORNS_SAMPLE_RATE
    context.audio.register("/tmp/good.wav", {channels = 2, frames = 4 * rate, rate = rate})
    for i = 1, count do context.audio.register("/tmp/l" .. i .. ".wav", {channels = 2, frames = (4 + i) * rate, rate = rate}) end
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    local function terminal(code) context.polls.fire("recordState", -((buffer.records_sent * 4 + code) * 8 + 1)) end
    for i = 1, count do load_buffer(2, "/tmp/l" .. i .. ".wav") end
    params:set("record_sync", 3)
    record_buffer(2)
    for n = 2, count + 1 do state_report(context, 2, n, 0) end
    state_report(context, 2, count + 1, 4 + count)
    terminal(0); record_buffer(2); terminal(3)         -- armed, K3, canceled
    for _ = 1, 4 do state_report(context, 2, buffer.loads_sent, 4 + count); context.clock.run_for(1) end
    clear_buffer(5)   -- a counted command: a check, answered
    for _ = 1, 4 do context.clock.run_for(2.25); state_report(context, 2, buffer.loads_sent, 4 + count) end
    assert_equal(buffer.name, "l" .. count .. ".wav", "the file the engine plays")
    assert_equal(S.lib.buffers.status(2), "loaded")
    assert_equal(saved_path(context, 2), "/tmp/l" .. count .. ".wav", "buffers.data keeps it")
  end)
end

-- #2132, round 1: every load in flight stays a candidate, the oldest's
-- included: with eight loads, the last as long as good.wav, the length
-- cannot tell them apart, so the slot is undecided and buffers.data keeps
-- good.wav (#2064's rule), never the last file on a length both give.
-- #2148: the gate's check ends it: answered with the slot's count agreed,
-- every load arrived, and the one sent last holds the slot (the engine's
-- slotChanges), so the slot settles on l8.wav with no player action
test("8 loads in flight, the last as long as the file before them, canceled: undecided until a check agrees, then the last file (#2132, #2148)", function()
  local context = load_strata({ data_subdir = "past-wrap-tie-" .. math.random(1, 1e9), paced_engine = true })
  finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  context.audio.register("/tmp/good.wav", {channels = 2, frames = 4 * rate, rate = rate})
  for i = 1, 8 do context.audio.register("/tmp/l" .. i .. ".wav", {channels = 2, frames = (i == 8 and 4 or 4 + i) * rate, rate = rate}) end
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  local function terminal(code) context.polls.fire("recordState", -((buffer.records_sent * 4 + code) * 8 + 1)) end
  for i = 1, 8 do load_buffer(2, "/tmp/l" .. i .. ".wav") end
  params:set("record_sync", 3)
  record_buffer(2)
  terminal(0); record_buffer(2); terminal(3)         -- armed, K3, canceled
  assert_equal(buffer.path, nil, "before any check: no file named")
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), "/tmp/good.wav", "buffers.data keeps the last settled file meanwhile")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)   -- the check, answered
  for _ = 1, 4 do context.clock.run_for(2.25); state_report(context, 2, buffer.loads_sent, 4) end
  assert_equal(S.lib.buffers.status(2), "loaded", "the check ends the wait")
  assert_equal(buffer.name, "l8.wav", "the load sent last")
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), "/tmp/l8.wav", "buffers.data keeps it")
end)

-- #2147: a candidate whose length Lua cannot know (a file audio.file_info
-- cannot open) no longer keeps the slot undecided for good: the answered
-- check with the slot's count agreed settles it on the load sent last
test("loads in flight, one of unknown length, a synced take canceled: a check agrees, then the last file (#2147)", function()
  local context = load_strata({ data_subdir = "unknown-length-" .. math.random(1, 1e9), paced_engine = true })
  finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  context.audio.register("/tmp/good.wav", {channels = 2, frames = 4 * rate, rate = rate})
  for i = 1, 4 do
    if i ~= 2 then context.audio.register("/tmp/l" .. i .. ".wav", {channels = 2, frames = (4 + i) * rate, rate = rate}) end
  end
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  local function terminal(code) context.polls.fire("recordState", -((buffer.records_sent * 4 + code) * 8 + 1)) end
  for i = 1, 4 do load_buffer(2, "/tmp/l" .. i .. ".wav") end
  params:set("record_sync", 3)
  record_buffer(2)
  terminal(0); record_buffer(2); terminal(3)         -- armed, K3, canceled
  state_report(context, 2, buffer.loads_sent, 8)     -- l4's length: l2's unknown one could give it too
  assert_equal(S.lib.buffers.status(2), "unsettled", "before any check")
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), "/tmp/good.wav", "buffers.data keeps the last settled file meanwhile")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)   -- the check, answered
  for _ = 1, 3 do context.clock.run_for(2.25); state_report(context, 2, buffer.loads_sent, 8) end
  assert_equal(S.lib.buffers.status(2), "loaded", "the check ends the wait")
  assert_equal(buffer.name, "l4.wav", "the load sent last")
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), "/tmp/l4.wav", "buffers.data keeps it")
end)

-- #2101: a load and the plain take bound to it lost, K3, and the gate's
-- checks unanswered past the take's 5 s fallback. The engine never
-- reported the take, so the fallback never settles it as a recorded take
-- (`take <n>` on a scratch file never written): the slot is as before the
-- take until the engine's length says otherwise, buffers.data keeps
-- good.wav meanwhile, and the late check's verdict leaves the file the
-- engine plays
for _, synced in ipairs({false, true}) do
  local kind = synced and "synced" or "plain"
  test("a lost load and its lost " .. kind .. " take, the check held past the fallback: never a take (#2101)", function()
    local context = load_strata({ data_subdir = "late-check-" .. kind .. "-" .. math.random(1, 1e9),
      paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    if synced then params:set("record_sync", 3) end
    context.clear_engine_calls()
    context.engine_answers_checks = false
    context.lose_engine_call("loadBuffer"); load_buffer(2, "/tmp/corrupt.wav")
    context.lose_engine_call("recordBufferAfterLoad"); record_buffer(2); context.clock.run_for(0.2)
    record_buffer(2)   -- K3
    context.clock.run_for(7)   -- past the fallback, no check answered
    assert_true(buffer.name ~= "take 2", "the fallback settles no take the engine never reported")
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), "/tmp/good.wav", "buffers.data keeps the last settled file")
    context.engine_answers_checks = true
    clear_buffer(5)   -- a counted command: the next check
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
    for _ = 1, 3 do context.clock.run_for(2.25); state_report(context, 2, buffer.loads_sent, 4) end
    assert_equal(buffer.name, "good.wav", "the file the engine plays")
    assert_true(buffer.loaded, "loaded")
    assert_equal(S.lib.buffers.status(2), "loaded")
    assert_equal(S.lib.record.state(2), nil, "no take left")
    context.clock.run_for(0.5)
    assert_equal(saved_path(context, 2), "/tmp/good.wav", "buffers.data keeps it, never the scratch file")
  end)
end

-- #2133: the same, but the gate gives its checks up (three unanswered)
-- and nothing more is sent: the take awaiting the verdict makes the next
-- check due itself, so once the engine answers the verdict ends the take
-- within a few check periods, never "finishing" until the next command
test("a lost load and its lost take, the gate's checks given up, nothing sent after: the verdict still comes (#2133)", function()
  local context = load_strata({ data_subdir = "given-up-" .. math.random(1, 1e9), paced_engine = true })
  finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local GATE = S.constants.ENGINE_GATE
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  context.clear_engine_calls()
  context.engine_answers_checks = false
  context.lose_engine_call("loadBuffer"); load_buffer(2, "/tmp/corrupt.wav")
  context.lose_engine_call("recordBufferAfterLoad"); record_buffer(2); context.clock.run_for(0.2)
  record_buffer(2)   -- K3
  context.clock.run_for(GATE.check_seconds + (GATE.check_retries + 1) * GATE.reply_seconds + 0.5)
  -- the gate gives up, saying what happens next, and asks again each cycle
  -- while the take waits; the line comes once a wait, not once a cycle
  context.clock.run_for(4 * (GATE.check_seconds + (GATE.check_retries + 1) * GATE.reply_seconds))
  local lines = 0
  for _, line in ipairs(context.printed) do
    if line:find("engine check: no answer", 1, true) then
      lines = lines + 1
      assert_true(line:find("asked again while a take waits for its verdict", 1, true) ~= nil, "the line says what happens: " .. line)
    end
  end
  assert_equal(lines, 1, "the gate gave up, once a wait")
  assert_equal(S.lib.buffers.status(2), "finishing")
  local given_up = #context.calls_named("checkCommands")
  context.engine_answers_checks = true   -- the engine answers from now on; nothing else is sent
  context.clock.run_for(2 * GATE.check_seconds + 1)
  assert_true(#context.calls_named("checkCommands") > given_up, "the waiting take made a check due")
  assert_equal(S.lib.record.state(2), nil, "whose verdict ended the take")
  for _ = 1, 3 do context.clock.run_for(2.25); state_report(context, 2, buffer.loads_sent, 4) end
  assert_equal(S.lib.record.state(2), nil, "the verdict ended the take")
  assert_equal(buffer.name, "good.wav", "the file the engine plays")
  assert_equal(S.lib.buffers.status(2), "loaded")
  context.clock.run_for(0.5)
  assert_equal(saved_path(context, 2), "/tmp/good.wav")
end)

-- #2101: a take whose reports arrived (its own recordState, or a length
-- report under it) settles from the fallback as before, the check held or not
for _, heard_by in ipairs({"recordState", "length"}) do
  test("a plain take the engine reported (" .. heard_by .. ") settles from its fallback as before (#2101)", function()
    local context = load_strata({ data_subdir = "reported-fallback-" .. heard_by .. "-" .. math.random(1, 1e9),
      paced_engine = true })
    finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    context.engine_answers_checks = false
    record_buffer(2); context.clock.run_for(0.2)
    if heard_by == "recordState" then
      context.polls.fire("recordState", -((buffer.records_sent * 4 + 1) * 8 + 1))   -- recording
    else
      state_report(context, 2, buffer.loads_sent, 0)   -- the take emptied the slot
    end
    context.clock.run_for(1)
    record_buffer(2)   -- K3; no further report
    context.clock.run_for(7)
    -- settled from its last known length (0 s: the take had emptied the slot)
    assert_equal(S.lib.record.state(2), nil, "the fallback ended the take")
    assert_true(not buffer.finishing, "settled")
    assert_equal(buffer.kept_state, nil, "never put back as an unreported take is")
    assert_equal(buffer.settled_empty, "take", "as before: the take's, 0 s")
    assert_equal(buffer.name, "empty", "as before: the last known length, 0 s")
  end)
end

-- #2101 (round 2): a take lost on its own, in the engine's real order and
-- cadence. good.wav's 4 s keeps coming in the engine's periodic report
-- (every 2.25 s: matron's 0.25 s poll cycles through the eight slots and
-- the slots' length), before and after K3, so it arrives
-- before the 5 s fallback; the gate's checks go unanswered past it. No
-- length report shows a take arrived: the fallback settles nothing while
-- the check may still say it was lost, buffers.data keeps good.wav, and the
-- late verdict leaves the file the engine plays. For every kind: a plain,
-- a synced and a threshold replace take, an overdub and a loop recording
local LONE_TAKE_KINDS = {
  plain = {}, synced = {record_sync = 3}, threshold = {record_threshold = 2},
  dub = {record_feedback = 50}, loop = {record_loop = 2},
}
local PERIODIC_SECONDS = 2.25
local function lone_lost_take(kind, verdict)
  local context = load_strata({ data_subdir = "lone-" .. kind .. "-" .. math.random(1, 1e9), paced_engine = true })
  finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  for id, value in pairs(LONE_TAKE_KINDS[kind]) do params:set(id, value) end
  local period = PERIODIC_SECONDS
  context.engine_answers_checks = false
  if verdict == "lost" then context.lose_engine_call("recordBufferRequest") end
  record_buffer(2); context.clock.run_for(0.2)
  context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, 4)   -- periodic
  record_buffer(2)   -- K3
  for _ = 1, 2 do context.clock.run_for(period); state_report(context, 2, buffer.loads_sent, 4) end
  context.clock.run_for(2)   -- past the fallback, no check answered
  return context, S, buffer, period
end
for _, kind in ipairs({"plain", "synced", "threshold", "dub", "loop"}) do
  test("a " .. kind .. " take lost on its own, the check held past the fallback, periodic 4 s: good.wav (#2101)", function()
    local context, S, buffer, period = lone_lost_take(kind, "lost")
    -- (a periodic length may settle it provisionally, #1694; never saved)
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), "/tmp/good.wav", "buffers.data keeps the last settled file")
    context.engine_answers_checks = true
    clear_buffer(5)   -- a counted command: the next check
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
    for _ = 1, 3 do context.clock.run_for(period); state_report(context, 2, buffer.loads_sent, 4) end
    assert_equal(S.lib.record.state(2), nil, "no take left")
    assert_equal(buffer.name, "good.wav", "the file the engine plays")
    assert_true(buffer.loaded, "loaded")
    assert_equal(S.lib.buffers.status(2), "loaded")
    context.clock.run_for(0.5)
    assert_equal(saved_path(context, 2), "/tmp/good.wav", "buffers.data keeps it, never the scratch file")
  end)
end

-- #2101 (round 2): the same take arrived, its polls lost, the check held
-- past the fallback, then answered clean: the take ends as on the base
-- (take 2 from the last known length, the periodic 4 s), and buffers.data
-- names its scratch file once the check has said it arrived, good.wav
-- until then
for _, kind in ipairs({"plain", "dub"}) do
  test("a " .. kind .. " take that arrived, its reports lost, the check held then clean: settled as before (#2101)", function()
    local context, S, buffer = lone_lost_take(kind, "arrived")
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), "/tmp/good.wav", "no report confirmed the take yet")
    context.engine_answers_checks = true
    clear_buffer(5)   -- a counted command: the next check
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds * 3 + 1)
    assert_equal(S.lib.record.state(2), nil, "ended")
    assert_true(not buffer.finishing, "settled")
    assert_equal(buffer.name, "take 2", "as on the base: a take that ran, from the last known length")
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), scratch_take_path(2), "the check confirmed it")
  end)
end

-- #2105: a take bound provisionally from a repeat of the old length
-- (#1694), with no report showing it reached the engine and its check
-- still able to find it lost, is unconfirmed: the slot reads as an
-- undecided one (status "unsettled", its row "-" with wait), nothing saves
-- it, and a scene never carries its file; its evidence or a clean check
-- confirms it, a "lost" verdict gives the slot back to what the engine holds
local function buffer_row(context, slot, framed)
  if framed then next_frame(context) else redraw() end
  local page = local_value("BUFFER_PAGE")
  for _, entry in ipairs(context.screen.texts) do
    if entry.x == page.slot_x and entry.align == "left" and entry.y > 8 and entry.y < HINT_ROW_Y
      and tonumber(entry.text) == slot then
      local parts = {}
      for _, other in ipairs(h.texts_on_row(context, entry.y)) do
        if select(1, h.text_span(other)) >= page.slot_x then parts[#parts + 1] = other.text end
      end
      return table.concat(parts, " ")
    end
  end
end
local function saves_sent(context) return #context.calls_named("saveBufferRequest") end
local function holds_string(value, wanted, seen)
  if value == wanted then return true end
  if type(value) ~= "table" then return false end
  seen = seen or {}
  if seen[value] then return false end
  seen[value] = true
  for key, item in pairs(value) do
    if holds_string(key, wanted, seen) or holds_string(item, wanted, seen) then return true end
  end
  return false
end

test("a plain take lost on its own: the row shows - wait, no save and no scene carries it, then good.wav (#2105)", function()
  local context, S, buffer, period = lone_lost_take("plain", "lost")
  show_page("BUFFER")
  assert_true(buffer.loaded and buffer.take_number == buffer.records_sent, "bound inside, provisionally (#1694)")
  assert_equal(S.lib.buffers.status(2), "unsettled", "the slot reads as undecided")
  assert_equal(buffer_row(context, 2), "2 - wait", "its row names no file")
  context.clear_engine_calls()
  local sent, why = save_buffer(2)
  assert_true(not sent, "no save of an unconfirmed take: " .. tostring(why))
  assert_true(not save_buffer_loop(2), "nor of its loop")
  assert_equal(saves_sent(context), 0, "no save sent")
  capture_scene(1)
  assert_true(not holds_string(S.scenes[1], scratch_take_path(2)), "a scene captured meanwhile carries no scratch file")
  context.engine_answers_checks = true
  clear_buffer(5)   -- a counted command: the next check
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  for _ = 1, 3 do context.clock.run_for(period); state_report(context, 2, buffer.loads_sent, 4) end
  assert_equal(S.lib.buffers.status(2), "loaded")
  assert_equal(buffer_row(context, 2), "2 good 4.0s", "the verdict gives back what the engine holds")
end)

test("a plain take whose reports are late: - wait until its ended receipt, then its own length names it (#2105)", function()
  local context, S, buffer = lone_lost_take("plain", "arrived")
  show_page("BUFFER")
  assert_equal(buffer_row(context, 2), "2 - wait", "no report showed it arrived yet")
  local number = buffer.records_sent
  context.polls.fire("recordState", -(((number * 4) + 2) * 8 + 1))   -- its numbered ended receipt
  assert_equal(S.lib.record.unshown_take(2), nil, "the receipt shows it arrived")
  -- as on the base, a take K3 stopped and ended before its length waits
  -- for its own length (#1694, #1712): never the repeat of the old one
  assert_equal(S.lib.buffers.status(2), "finishing")
  assert_equal(buffer_row(context, 2), "2 - REC")
  state_report(context, 2, buffer.loads_sent, 1.2)   -- its own length
  assert_equal(S.lib.buffers.status(2), "loaded")
  assert_equal(buffer_row(context, 2), "2 take 2 1.2s", "the take, named")
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), scratch_take_path(2), "buffers.data names it")
  context.clear_engine_calls()
  assert_true(save_buffer(2), "a save works")
  assert_equal(saves_sent(context), 1)
end)

-- #2107: from the late ended receipt to the take's own length the slot is
-- finishing and names no file: the timed write in that window saves what
-- the slot's last settled state saves (good.wav, or the take before with
-- its record), never ""
for _, over in ipairs({"a file", "a take"}) do
  test("a plain take over " .. over .. " whose ended receipt is late: buffers.data keeps what the slot held while it finishes (#2107)", function()
    local context = load_strata({ data_subdir = "late-ended-" .. math.random(1, 1e9), paced_engine = true })
    finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    local function record_state(state) context.polls.fire("recordState", -(((buffer.records_sent * 4) + state) * 8 + 1)) end
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    local held, length = "/tmp/good.wav", 4
    if over == "a take" then
      params:set("record_duration", 2)
      record_buffer(2); context.clock.run_for(0.2)
      record_state(1); state_report(context, 2, buffer.loads_sent, 0)
      context.clock.run_for(2.1)
      state_report(context, 2, buffer.loads_sent, 2); record_state(2)
      assert_equal(buffer.name, "take 2", "a take the engine reported")
      assert_true(S.lib.samples.set(2, "tempo", 111))
      held, length = scratch_take_path(2), 2
      context.clock.run_for(4)
    end
    -- a plain take whose reports are late, K3, past the fallback
    context.engine_answers_checks = false
    record_buffer(2); context.clock.run_for(0.2)
    context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, length)   -- periodic
    record_buffer(2)   -- K3
    for _ = 1, 2 do context.clock.run_for(PERIODIC_SECONDS); state_report(context, 2, buffer.loads_sent, length) end
    context.clock.run_for(2.2)
    assert_equal(saved_path(context, 2), held, "before the receipt (#2101)")
    record_state(2)   -- its numbered ended receipt
    assert_equal(S.lib.buffers.status(2), "finishing")
    assert_equal(buffer.path, nil, "the slot names no file")
    context.clock.run_for(0.2)   -- the timed write
    assert_equal(saved_path(context, 2), held, "what the slot held, never \"\"")
    local settings = context.tab.load(context.data_dir .. "strata/buffers.data").settings[2]
    assert_equal(type(settings) == "table" and settings.tempo or settings, over == "a take" and 111 or false, "with its record")
    state_report(context, 2, buffer.loads_sent, 1.2)   -- its own length
    context.clock.run_for(0.2)
    assert_equal(S.lib.buffers.status(2), "loaded")
    assert_equal(saved_path(context, 2), scratch_take_path(2), "then the take")
  end)
end

-- #2107, round 2: a take finishing (K3, its length not in) after a clear
-- sent while x.wav was still loading. Until a check answers, Lua cannot tell whether the clear reached
-- the engine, so the finishing take saves good.wav, the slot's last settled
-- file; a check answered with the buffers' count clean covers the clear,
-- which then holds the slot (a later change always wins), so the take
-- saves what the clear left: ""
for _, answered in ipairs({false, true}) do
  test("a take finishing after a clear over a loading file: buffers.data keeps "
      .. (answered and "the cleared slot once a check answered" or "good.wav before any check") .. " (#2107)", function()
    local context = load_strata({ data_subdir = "clear-over-load-" .. math.random(1, 1e9), paced_engine = true })
    finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    local function record_state(state) context.polls.fire("recordState", -(((buffer.records_sent * 4) + state) * 8 + 1)) end
    local rate = S.constants.NORNS_SAMPLE_RATE
    context.audio.register("/tmp/x.wav", {channels = 2, frames = 6 * rate, rate = rate})
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    if not answered then context.engine_answers_checks = false end
    load_buffer(2, "/tmp/x.wav"); context.clock.run_for(0.1)
    clear_buffer(2)
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)   -- the check, answered or not
    context.engine_answers_checks = false
    params:set("record_duration", 2)
    record_buffer(2); context.clock.run_for(0.2)
    record_state(1); state_report(context, 2, buffer.loads_sent, 0)   -- recording, its 0 s
    context.clock.run_for(0.5)
    record_buffer(2)   -- K3: finishing until its length
    assert_equal(S.lib.buffers.status(2), "finishing")
    assert_equal(buffer.path, nil, "the slot names no file")
    context.clock.run_for(0.2)   -- the timed write
    assert_equal(saved_path(context, 2), answered and "" or "/tmp/good.wav",
      answered and "the clear arrived: what it left" or "the clear unknown: the last settled file")
  end)
end

-- #2107, follow-up: the same with two takes after the clear before any
-- check answers, the second finishing. Once the check shows the clear
-- arrived, nothing saved names good.wav, the file from before the clear:
-- the finishing take saves the first take if it settled, else the cleared
-- slot (a take canceled before it started leaves the clear's empty slot)
for _, first in ipairs({"canceled", "settled"}) do
  test("two takes after a clear over a loading file, the first " .. first .. ", the second finishing: "
      .. "once a check shows the clear arrived, never the file before it (#2107)", function()
    local context = load_strata({ data_subdir = "clear-two-takes-" .. math.random(1, 1e9), paced_engine = true })
    finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    local function record_state(state) context.polls.fire("recordState", -(((buffer.records_sent * 4) + state) * 8 + 1)) end
    local rate = S.constants.NORNS_SAMPLE_RATE
    context.audio.register("/tmp/x.wav", {channels = 2, frames = 6 * rate, rate = rate})
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    context.engine_answers_checks = false
    load_buffer(2, "/tmp/x.wav"); context.clock.run_for(0.1)
    clear_buffer(2)
    params:set("record_duration", 2)
    record_buffer(2)                                                  -- the first take
    if first == "canceled" then
      record_buffer(2); record_state(3)   -- K3 before it started
    else
      context.clock.run_for(0.2)
      record_state(1); state_report(context, 2, buffer.loads_sent, 0)
      context.clock.run_for(2.1)
      state_report(context, 2, buffer.loads_sent, 2); record_state(2)
      assert_equal(S.lib.buffers.status(2), "loaded", "the first take settled")
    end
    record_buffer(2); context.clock.run_for(0.2)                     -- the second, finishing
    record_state(1); state_report(context, 2, buffer.loads_sent, 0)
    context.clock.run_for(0.5)
    record_buffer(2)   -- K3
    assert_equal(S.lib.buffers.status(2), "finishing")
    context.engine_answers_checks = true
    clear_buffer(5)   -- a counted command: the next check covers the clear
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
    assert_equal(S.lib.buffers.status(2), "finishing", "still finishing")
    assert_equal(saved_path(context, 2), first == "settled" and scratch_take_path(2) or "",
      "never good.wav")
  end)
end

-- #2143: a take heard and ended by K3 whose length Lua never reads (a lost
-- load before it, so its length comes under the engine's own count; or no
-- length report at all): the fallback settles it "kept take" with no
-- length (#1701), naming no file. A quit then saves what the slot's last
-- settled state saves (good.wav), never "", and the next start loads it
for _, case in ipairs({"a lost load before it", "no length report"}) do
  test("a take kept with no length, " .. case .. ": a quit saves good.wav, which the next start loads (#2143)", function()
    local subdir = "kept-take-quit-" .. math.random(1, 1e9)
    local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    local function report(code) context.polls.fire("recordState", -((buffer.records_sent * 4 + code) * 8 + 1)) end
    local good = context.audio_dir .. "good.wav"
    util.make_dir(context.audio_dir); io.open(good, "w"):close()
    load_buffer(2, good); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    if case == "a lost load before it" then
      context.engine_answers_checks = false
      context.lose_engine_call("loadBuffer"); load_buffer(2, "/tmp/corrupt.wav")
    end
    record_buffer(2); context.clock.run_for(0.2)
    report(1); context.clock.run_for(0.5)
    record_buffer(2)   -- K3
    if case == "a lost load before it" then state_report(context, 2, 1, 0.7) end   -- under the engine's count
    report(2)   -- ended
    context.clock.run_for(6.5)   -- past the fallback
    assert_equal(buffer.settled_empty, "kept take", "kept with no length (#1701)")
    assert_equal(buffer.path, nil, "naming no file")
    assert_equal(saved_path(context, 2), good, "the timed write keeps the last settled file")
    cleanup()
    assert_equal(saved_path(context, 2), good, "and so does the quit's")
    context = load_strata({ data_subdir = subdir }); finish_startup(context)
    local loads = context.calls_named("loadBuffer")
    assert_equal(#loads, 1, "the next start loads it")
    assert_equal(loads[1].args[2], good)
  end)
end


test("a plain take whose reports are lost, confirmed by a clean check: its row names it from the answer on (#2105)", function()
  local context, S, buffer = lone_lost_take("plain", "arrived")
  show_page("BUFFER")
  assert_equal(buffer_row(context, 2), "2 - wait")
  context.engine_answers_checks = true
  clear_buffer(5)   -- a counted command: the next check
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds * 3 + 1)
  assert_equal(buffer_row(context, 2, true), "2 take 2 4.0s", "named from the answer, redrawn, no report since")
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), scratch_take_path(2))
end)

-- #2105, decision 2: a provisionally bound take is edited and analyzed as
-- before (#1694), and after a "lost" verdict nothing of it remains: the
-- record of what the slot holds again is as it was, onsets and edits
-- included, and a new take starts clean
local ONSETS = {first = {10000, 30000}, second = {5000, 20000, 40000}}
local function onsets_answer(context, S, count, frames, onsets)
  local strengths = {}
  for index = 1, #onsets do strengths[index] = "0.500" end
  local text = table.concat({"strata-onsets 1", "slot 2", "frames " .. frames, "rate 48000",
    "onsets " .. table.concat(onsets, " "), "strengths " .. table.concat(strengths, " ")}, "\n") .. "\n"
  util.make_dir(S.lib.scenes.scene_data_dir)
  local file = io.open(S.lib.scenes.scene_data_dir .. "buf2.onsets", "w"); file:write(text); file:close()
  context.polls.fire("bufferOnsets", ((count * 2) * S.constants.NUM_BUFFERS) + 1)
  context.clock.run_for(0.05)
end
-- a record's fields in key order (tabutil_text follows the table's own
-- order, which a copied record need not keep)
local function record_text(record)
  local keys, parts = {}, {}
  for key in pairs(record) do keys[#keys + 1] = key end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local value = record[key]
    parts[#parts + 1] = key .. "=" .. (type(value) == "table" and tabutil_text(value) or tostring(value))
  end
  return table.concat(parts, "; ")
end
local function analyses_sent(context)
  local count = 0
  for _, call in ipairs(context.engine_calls) do if call.name == "analyzeBuffer" and call.args[1] == 1 then count = count + 1 end end
  return count
end
for _, over in ipairs({"a file", "a take"}) do
  test("a lost take over " .. over .. " analyzed in its window leaves nothing behind (#2105)", function()
    local context = load_strata({ data_subdir = "lost-take-" .. math.random(1, 1e9), paced_engine = true })
    finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    local function record_state(state) context.polls.fire("recordState", -(((buffer.records_sent * 4) + state) * 8 + 1)) end
    -- the engine's peaks file of 2 s, the markers' frames (lib/waveforms.lua)
    local parts = {}
    for index = 1, 64 do parts[index] = "0.500" end
    util.make_dir(S.lib.scenes.scene_data_dir)
    local peaks = io.open(S.lib.scenes.scene_data_dir .. "buf2.peaks", "w")
    peaks:write("strata-peaks 1\nslot 2\nframes 96000\nrate 48000\ngeneration 1\npeaks " .. table.concat(parts, " ") .. "\n")
    peaks:close()
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 2)
    context.clock.run_for(4)
    if over == "a take" then
      params:set("record_duration", 2)
      record_buffer(2); context.clock.run_for(0.2)
      record_state(1); state_report(context, 2, buffer.loads_sent, 0)
      context.clock.run_for(2.1)
      state_report(context, 2, buffer.loads_sent, 2); record_state(2)
      assert_equal(buffer.name, "take 2", "a take the engine reported")
      context.clock.run_for(0.2)   -- its peaks read
    end
    local analyzed = 0
    assert_true(S.lib.samples.set(2, "tempo", 100)); assert_true(S.lib.samples.set(2, "mode", 3))
    S.lib.slices.make(2); analyzed = analyzed + 1
    onsets_answer(context, S, analyzed, 96000, ONSETS.first)
    assert_equal(#S.lib.samples.settings(2).markers, #ONSETS.first + 1, "the onsets made its markers")
    local before = record_text(S.lib.samples.settings(2))
    local held_number = buffer.take_number
    -- a take, lost on its way, bound provisionally from the periodic 2 s
    params:set("record_duration", 2)
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)   -- every command so far answered
    context.engine_answers_checks = false
    context.clear_engine_calls()
    context.lose_engine_call("recordBufferRequest")
    record_buffer(2); context.clock.run_for(1.2); state_report(context, 2, buffer.loads_sent, 2)
    record_buffer(2)   -- K3
    for _ = 1, 2 do context.clock.run_for(2.25); state_report(context, 2, buffer.loads_sent, 2) end
    context.clock.run_for(2)
    assert_equal(#context.lost_engine_calls, 1, "the take lost on its way")
    assert_true(buffer.take_number == buffer.records_sent and S.lib.samples.is_bound(2), "bound provisionally")
    assert_true(S.lib.samples.set(2, "tempo", 111), "its settings editable (#1694)")
    assert_true(S.lib.samples.set(2, "mode", 3))
    S.lib.slices.make(2)
    assert_equal(analyses_sent(context), 1, "analyzed in its window")
    analyzed = analyzed + 1
    onsets_answer(context, S, analyzed, 96000, ONSETS.second)
    assert_equal(#S.lib.samples.settings(2).markers, #ONSETS.second + 1, "its onsets made its markers")
    save_buffers_to_disk()
    local saved = context.tab.load(context.data_dir .. "strata/buffers.data").settings[2]
    assert_equal(over == "a take" and saved.tempo or saved, over == "a take" and 100 or false,
      "buffers.data keeps the record from before the take")
    -- the verdict
    context.engine_answers_checks = true
    clear_buffer(5)
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
    for _ = 1, 3 do context.clock.run_for(2.25); state_report(context, 2, buffer.loads_sent, 2) end
    assert_equal(S.lib.buffers.status(2), "loaded")
    assert_equal(buffer.take_number, held_number, "what the engine holds")
    assert_equal(record_text(S.lib.samples.settings(2)), before, "its record as it was, onsets and tempo")
    if over == "a file" then
      assert_equal(S.lib.samples.stored_own(2, scratch_take_path(2)), false, "the scratch path has no record")
    end
    -- a new take on the slot inherits nothing of the lost one
    record_buffer(2); context.clock.run_for(0.2)
    record_state(1); state_report(context, 2, buffer.loads_sent, 0)
    context.clock.run_for(2.1)
    state_report(context, 2, buffer.loads_sent, 2); record_state(2)
    assert_true(S.lib.samples.settings(2).tempo ~= 111, "no tempo of the lost take")
  end)
end

-- #2104: seven loads of one slot lost in one check span (BUFFER_STATE_LOADS
-- of them) leave the engine's count a whole wrap behind Lua's, so its
-- reports of good.wav (load 1) carry Lua's number again. With the take
-- bound to the last load lost too and K3, the slot never settles on a
-- file the engine does not hold: it ends on good.wav or undecided, naming
-- no file, and buffers.data keeps good.wav throughout
local function wrapped_loads(context, S, buffer, count, lost)
  for n = 1, count do
    if lost then context.lose_engine_call("loadBuffer") end
    load_buffer(2, "/tmp/l" .. n .. ".wav"); context.clock.run_for(0.05)
  end
end
test("seven lost loads of one slot in one check span, the take lost, K3: never a file the engine does not hold (#2104)", function()
  local context = load_strata({ data_subdir = "wrap-" .. math.random(1, 1e9), paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  context.engine_answers_checks = false
  wrapped_loads(context, S, buffer, 7, true)
  context.lose_engine_call("recordBufferAfterLoad"); record_buffer(2); context.clock.run_for(0.2)
  record_buffer(2)   -- K3
  local function never_wrong(when)
    if S.lib.buffers.status(2) == "loaded" then assert_equal(buffer.name, "good.wav", when .. ": only the file the engine holds") end
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), "/tmp/good.wav", when .. ": buffers.data keeps the last settled file")
  end
  -- good.wav's periodic 4 s, under the engine's count (1): Lua's 8, wrapped
  for _ = 1, 3 do context.clock.run_for(2.25); state_report(context, 2, 1, 4); never_wrong("before the check") end
  context.engine_answers_checks = true
  clear_buffer(5)   -- a counted command: the next check
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  never_wrong("after the check")
  for _ = 1, 3 do context.clock.run_for(2.25); state_report(context, 2, buffer.loads_sent, 4) end
  never_wrong("at the end")
  assert_true(buffer.name ~= "take 2" and buffer.name ~= "l6.wav" and buffer.name ~= "l7.wav", "no file the engine never had")
end)

-- #2112: the same, from a slot where mid.wav was loaded over good.wav and
-- settled (its 0 s, then its 5 s): the slot's last settled state is
-- mid.wav, which buffers.data keeps throughout, never good.wav, a file the
-- slot left a load before
test("seven lost loads over a file loaded over another, the take lost, K3: buffers.data keeps the newer file (#2112)", function()
  local context = load_strata({ data_subdir = "wrap-over-" .. math.random(1, 1e9), paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  load_buffer(2, "/tmp/mid.wav"); context.clock.run_for(0.2); state_report(context, 2, 2, 0); state_report(context, 2, 2, 5)
  context.clock.run_for(4)
  assert_equal(S.lib.buffers.status(2), "loaded"); assert_equal(buffer.name, "mid.wav")
  assert_equal(buffer.last_settled_state and buffer.last_settled_state.path, "/tmp/mid.wav", "the last settled state follows the slot")
  context.engine_answers_checks = false
  wrapped_loads(context, S, buffer, 7, true)
  context.lose_engine_call("recordBufferAfterLoad"); record_buffer(2); context.clock.run_for(0.2)
  record_buffer(2)   -- K3
  local function never_wrong(when)
    if S.lib.buffers.status(2) == "loaded" then assert_equal(buffer.name, "mid.wav", when .. ": only the file the engine holds") end
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), "/tmp/mid.wav", when .. ": buffers.data keeps the last settled file")
  end
  -- mid.wav's periodic 5 s, under the engine's count (2)
  for _ = 1, 3 do context.clock.run_for(2.25); state_report(context, 2, 2, 5); never_wrong("before the check") end
  context.engine_answers_checks = true
  clear_buffer(5)   -- a counted command: the next check
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  never_wrong("after the check")
  for _ = 1, 3 do context.clock.run_for(2.25); state_report(context, 2, buffer.loads_sent, 5) end
  never_wrong("at the end")
end)

-- #2145, round 1 of #2112: mid.wav loaded over good.wav and settled, five
-- loads (c1 to c5), the oldest of them pushed out of pending_loads, c2 to c5
-- refused. Whether c1 took effect is the engine's: its own reports (0 s,
-- then its 6 s, under its own number) show it did, and the slot settles on
-- it; without them its next length decides between c1 and mid.wav, and
-- buffers.data keeps mid.wav meanwhile, never "" (the engine holds audio)
local function five_loads_over_mid(context, S, buffer, own_reports)
  local rate = S.constants.NORNS_SAMPLE_RATE
  for name, seconds in pairs({good = 4, mid = 5, c1 = 6}) do
    context.audio.register("/tmp/" .. name .. ".wav", {channels = 2, frames = seconds * rate, rate = rate})
  end
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  load_buffer(2, "/tmp/mid.wav"); context.clock.run_for(0.2); state_report(context, 2, 2, 0); state_report(context, 2, 2, 5)
  context.clock.run_for(4)
  for i = 1, 5 do load_buffer(2, "/tmp/c" .. i .. ".wav") end
  context.clock.run_for(0.2)
  if own_reports then state_report(context, 2, 3, 0); state_report(context, 2, 3, 6) end   -- c1's, under load 3
  for n = 4, buffer.loads_sent do context.polls.fire("bufferLoadFailed", load_failed_value(2, n)) end   -- c2 to c5 refused
end
for _, own_reports in ipairs({true, false}) do
  local case = own_reports and "its own reports" or "no report of its own"
  test("an untracked load under refused ones, " .. case .. ": the slot settles on it, never saving \"\" (#2145)", function()
    local context = load_strata({ data_subdir = "untracked-under-" .. math.random(1, 1e9), paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    five_loads_over_mid(context, S, buffer, own_reports)
    if not own_reports then
      save_buffers_to_disk()
      assert_equal(saved_path(context, 2), "/tmp/mid.wav", "c1 unknown: buffers.data keeps the last settled file")
    end
    context.clock.run_for(2)   -- (#2147) the check, answered with the slot's count agreed: c1 was sent last
    assert_equal(saved_path(context, 2), "/tmp/c1.wav", "c1 holds the slot: buffers.data keeps it")
    state_report(context, 2, 7, 6)   -- the engine's 6 s, under its count
    context.clock.run_for(2)
    assert_equal(S.lib.buffers.status(2), "loaded")
    assert_equal(buffer.name, "c1.wav", "the file the engine plays")
    assert_equal(saved_path(context, 2), "/tmp/c1.wav", "buffers.data keeps it")
  end)
end

-- #2145, round 2 (the review's probe F6): the same refusals leave the slot
-- weighing c1 against mid.wav, and a load sent then is lost; the gate sends
-- it again and the engine refuses it. What that refusal gives back keeps
-- the slot's last settled file, mid.wav, never good.wav, which the slot
-- left a load before mid.wav
test("a refused resend over a slot weighing an untracked load keeps its last settled file (#2145)", function()
  local context = load_strata({ data_subdir = "resend-over-weighed-" .. math.random(1, 1e9), paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  for name, seconds in pairs({good = 4, mid = 5, c1 = 6, n1 = 7}) do
    context.audio.register("/tmp/" .. name .. ".wav", {channels = 2, frames = seconds * rate, rate = rate})
  end
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  load_buffer(2, "/tmp/mid.wav"); context.clock.run_for(0.2); state_report(context, 2, 2, 0); state_report(context, 2, 2, 5)
  context.clock.run_for(4)
  for i = 1, 5 do load_buffer(2, "/tmp/c" .. i .. ".wav") end
  context.clock.run_for(0.2)
  state_report(context, 2, 3, 0); state_report(context, 2, 3, 6)   -- c1's, under load 3
  for n = 4, buffer.loads_sent do context.polls.fire("bufferLoadFailed", load_failed_value(2, n)) end
  assert_equal(S.lib.buffers.status(2), "unsettled", "the slot weighs c1 against mid.wav")
  context.clear_engine_calls()
  context.lose_engine_call("loadBuffer"); load_buffer(2, "/tmp/n1.wav")
  context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
  local loads = context.calls_named("loadBuffer")
  assert_equal(loads[#loads].args[2], "/tmp/n1.wav", "the gate sent n1.wav again")
  state_report(context, 2, buffer.loads_sent, 6)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))   -- the resend refused
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), "/tmp/mid.wav", "buffers.data keeps the last settled file, never good.wav")
end)

-- #2112, round 1: the same with c1 settled, then seven or eight lost
-- loads, the take lost and K3: the last settled state is c1.wav, never a
-- state Lua could not name, so buffers.data keeps c1.wav throughout
for _, count in ipairs({7, 8}) do
  test(count .. " lost loads over a file settled under refused loads, the take lost, K3: buffers.data keeps it (#2112)", function()
    local context = load_strata({ data_subdir = "lost-over-c1-" .. math.random(1, 1e9), paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    five_loads_over_mid(context, S, buffer, true)
    context.clock.run_for(2)
    state_report(context, 2, 7, 6)
    context.clock.run_for(4)
    assert_equal(buffer.name, "c1.wav"); assert_equal(S.lib.buffers.status(2), "loaded")
    context.engine_answers_checks = false
    for n = 1, count do context.lose_engine_call("loadBuffer"); load_buffer(2, "/tmp/l" .. n .. ".wav"); context.clock.run_for(0.05) end
    context.lose_engine_call("recordBufferAfterLoad"); record_buffer(2); context.clock.run_for(0.2)
    record_buffer(2)   -- K3
    local function never_wrong(when)
      if S.lib.buffers.status(2) == "loaded" then assert_equal(buffer.name, "c1.wav", when .. ": only the file the engine holds") end
      assert_equal(saved_path(context, 2), "/tmp/c1.wav", when .. ": buffers.data keeps the last settled file")
    end
    for _ = 1, 3 do context.clock.run_for(2.25); state_report(context, 2, 7, 6); never_wrong("before the check") end
    context.engine_answers_checks = true
    clear_buffer(5)   -- a counted command: the next check
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
    for _ = 1, 3 do context.clock.run_for(2.25); state_report(context, 2, buffer.loads_sent, 6) end
    never_wrong("at the end")
  end)
end

-- #2104: with nothing lost, fewer than BUFFER_STATE_LOADS loads since the
-- last answered check settle at their report as before; that many wait
-- for the check's answer, then settle at the next report
-- (unpaced, no check can answer: seven settle at once, as before)
for _, case in ipairs({{6, true}, {7, true}, {7, false}}) do
  local count, paced = case[1], case[2]
  local waits = count >= 7 and paced
  test(count .. " quick loads of one slot, nothing lost" .. (paced and "" or ", unpaced") .. ": "
      .. (waits and "settled once the check answers" or "settled at once") .. " (#2104)", function()
    local context = load_strata({ data_subdir = "quick-" .. count .. "-" .. math.random(1, 1e9), paced_engine = paced }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    context.engine_answers_checks = false
    wrapped_loads(context, S, buffer, count, false)
    state_report(context, 2, buffer.loads_sent, 0); state_report(context, 2, buffer.loads_sent, 3)
    if not waits then
      assert_equal(buffer.name, "l" .. count .. ".wav"); assert_equal(S.lib.buffers.status(2), "loaded", "at once, as before")
      return
    end
    assert_equal(S.lib.buffers.status(2), "loading", "a match may be a wrap: it waits for the check")
    context.engine_answers_checks = true
    clear_buffer(5)
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
    state_report(context, 2, buffer.loads_sent, 3)
    assert_equal(buffer.name, "l7.wav"); assert_equal(S.lib.buffers.status(2), "loaded", "then at its report")
  end)
end

-- #2104 (follow-up): with nothing lost and each load's reports coming back
-- in the engine's order (its 0 s, then its length, under its own number)
-- before the next load goes, no report is held, however many loads: each
-- fixes the engine's count, so the slot reads loaded at once, as on the base
for _, count in ipairs({7, 8, 14}) do
  test(count .. " quick loads of one slot, each reported before the next, nothing lost: loaded at once (#2104)", function()
    local context = load_strata({ data_subdir = "quick-reported-" .. count .. "-" .. math.random(1, 1e9), paced_engine = true })
    finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    context.engine_answers_checks = false
    for n = 1, count do
      load_buffer(2, "/tmp/l" .. n .. ".wav"); context.clock.run_for(0.05)
      state_report(context, 2, buffer.loads_sent, 0); state_report(context, 2, buffer.loads_sent, 3)
      assert_equal(buffer.name, "l" .. n .. ".wav", "load " .. n)
      assert_equal(S.lib.buffers.status(2), "loaded", "load " .. n .. ": at once, as on the base")
    end
  end)
end

-- #2098: a clear sent while a load still reads, then a refused load: the
-- slot is undecided (#2096) between good.wav, the loading x.wav and the
-- cleared slot. x.wav never settled, so buffers.data keeps good.wav, the
-- settled file before the clear, never the loading file's name
local function clear_during_load(context)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  context.audio.register("/tmp/good.wav", {channels = 2, frames = 4 * rate, rate = rate})
  context.audio.register("/tmp/x.wav", {channels = 2, frames = 3 * rate, rate = rate})
  context.audio.register("/tmp/y.wav", {channels = 2, frames = 5 * rate, rate = rate})
  load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
  context.clock.run_for(4)
  load_buffer(2, "/tmp/x.wav")
  clear_buffer(2); context.clock.run_for(0.1)
  load_buffer(2, "/tmp/y.wav"); context.clock.run_for(0.2)
  -- the engine read x.wav, cleared the slot and refused y.wav: its length
  -- under y.wav's number, then the refusal
  state_report(context, 2, buffer.loads_sent, 0)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))
  assert_equal(S.lib.buffers.status(2), "unsettled", "undecided until the next report")
end

test("a clear during a load, then a refused load, keeps the settled file in buffers.data meanwhile (#2098)", function()
  local context = load_strata({ data_subdir = "clear-during-load-" .. math.random(1, 1e9), paced_engine = true })
  finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  clear_during_load(context)
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), "/tmp/good.wav", "never the loading file's name")
  state_report(context, 2, buffer.loads_sent, 0)   -- the next periodic report: the cleared slot
  assert_equal(S.lib.buffers.status(2), "empty")
  context.clock.run_for(0.5)
  assert_equal(saved_path(context, 2), "", "the write after the report saves the cleared slot")
end)

test("a script exit inside a clear-during-load window saves the settled file (#2098)", function()
  local context = load_strata({ data_subdir = "clear-during-load-exit-" .. math.random(1, 1e9), paced_engine = true })
  finish_startup(context)
  context.clock.run_for(1)
  clear_during_load(context)
  cleanup()
  assert_equal(saved_path(context, 2), "/tmp/good.wav", "the exit keeps the settled file")
end)

-- #2096: a lost clear alone is the slot's latest change, which the gate
-- sends again (docs/notes/lua/engine-gate.md): the slot shows it empty
-- throughout and the engine gets the clear
test("a lost clear with nothing after it is sent again and the slot stays empty (#2096)", function()
  local subdir = "lost-clear-alone-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  clear_then_load(context, {before = "good", clear = "lost", held = 0})
  assert_equal(#context.lost_engine_calls, 1, "the first clear was lost")
  local clears = context.calls_named("clearBuffer")
  assert_equal(#clears, 1, "the gate sent the clear again")
  assert_equal(clears[1].args[1], 1)
  assert_equal(buffer.path, nil)
  assert_equal(S.lib.buffers.status(2), "empty")
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), "")
end)

-- #2096: slot 2 settled on `kind`: "file" (good.wav, 4 s), "take" (a take
-- the engine reported at 1.5 s) or "empty"; returns the length it reports
local function settled_slot(context, kind)
  local S = local_value("S")
  local buffer = S.buffers[2]
  local rate = S.constants.NORNS_SAMPLE_RATE
  context.audio.register("/tmp/good.wav", {channels = 2, frames = 4 * rate, rate = rate})
  context.audio.register("/tmp/a.wav", {channels = 2, frames = 3 * rate, rate = rate})
  local function record_report(state)
    context.polls.fire("recordState", -((buffer.records_sent * 4 + state) * 8 + 1))
  end
  if kind == "file" then
    load_buffer(2, "/tmp/good.wav"); context.clock.run_for(0.2); state_report(context, 2, 1, 4)
    context.clock.run_for(4)
    return 4
  elseif kind == "take" then
    record_buffer(2); context.clock.run_for(0.2); record_report(1)
    record_buffer(2); context.clock.run_for(0.2); record_report(2)
    state_report(context, 2, buffer.loads_sent, 1.5); context.clock.run_for(6); state_report(context, 2, buffer.loads_sent, 1.5)
    assert_equal(S.lib.buffers.status(2), "loaded", "the take settled")
    return 1.5
  end
  context.clock.run_for(4)
  return 0
end

-- With nothing lost, a clear whose 0 s report arrived is one the engine
-- made: a refused load after it reads empty at once, over a file, a take
-- or an empty slot
for _, kind in ipairs({"file", "take", "empty"}) do
  test("a clear whose report arrived, over " .. kind .. ", then a refused load, reads empty at once (#2096)", function()
    local subdir = "clear-reported-" .. kind .. "-" .. math.random(1, 1e9)
    local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    settled_slot(context, kind)
    clear_buffer(2); context.clock.run_for(0.2)
    state_report(context, 2, buffer.loads_sent, 0)   -- the clear's
    context.clock.run_for(1)
    load_buffer(2, "/tmp/missing.wav"); context.clock.run_for(0.2)
    context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))
    assert_equal(buffer.path, nil)
    assert_equal(S.lib.buffers.status(2), "empty", "at once, no wait")
    save_buffers_to_disk()
    assert_equal(saved_path(context, 2), "")
  end)
end

-- A take the engine reported has a known length, its last reported one:
-- among a lost clear's candidates it is told from the cleared slot
test("a lost clear over a settled take, then a refused load, settles on the take (#2096)", function()
  local subdir = "lost-clear-take-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  settled_slot(context, "take")
  local take_path = buffer.path
  context.lose_engine_call("clearBuffer")
  clear_buffer(2); context.clock.run_for(0.1)
  load_buffer(2, "/tmp/a.wav"); context.clock.run_for(0.3)
  state_report(context, 2, buffer.loads_sent, 1.5)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))
  for _ = 1, 3 do context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, 1.5) end
  assert_equal(S.lib.buffers.status(2), "loaded", "the take the engine plays")
  assert_equal(buffer.path, take_path)
  assert_equal(buffer.name, "take 2")
end)

-- Until the report tells the take from the cleared slot, buffers.data keeps
-- what the take's settled state saves, its scratch file, as for a file
test("a lost clear over a settled take, then a refused load, keeps the take's file in buffers.data meanwhile (#2096)", function()
  local subdir = "lost-clear-take-saved-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
  context.clock.run_for(1)
  local S = local_value("S")
  local buffer = S.buffers[2]
  settled_slot(context, "take")
  local take_path = buffer.path
  assert_true(take_path ~= nil, "the take has its scratch file")
  context.lose_engine_call("clearBuffer")
  clear_buffer(2); context.clock.run_for(0.1)
  load_buffer(2, "/tmp/a.wav"); context.clock.run_for(0.3)
  context.polls.fire("bufferLoadFailed", load_failed_value(2, buffer.loads_sent))
  assert_equal(S.lib.buffers.status(2), "unsettled", "before the engine's report")
  save_buffers_to_disk()
  assert_equal(saved_path(context, 2), take_path, "the take's file, not \"\"")
end)

-- #2097: a recording armed after a lost clear and canceled before it
-- changed the slot gives back the state before it, a clear not known to
-- have arrived: the slot weighs good.wav against the cleared slot by the
-- engine's report. A synced take leaves the engine's slot as it was
-- (good.wav, 4 s); a threshold take empties it at once (0 s)
for _, case in ipairs({
  {kind = "synced", held = 4, plays = "/tmp/good.wav"},
  {kind = "threshold", held = 0, plays = nil},
}) do
  test("a lost clear, then a " .. case.kind .. " take armed and canceled, shows what the engine holds (#2097)", function()
    local subdir = "lost-clear-arm-" .. case.kind .. "-" .. math.random(1, 1e9)
    local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
    context.clock.run_for(1)
    local S = local_value("S")
    local buffer = S.buffers[2]
    settled_slot(context, "file")
    local function record_report(state)
      context.polls.fire("recordState", -((buffer.records_sent * 4 + state) * 8 + 1))
    end
    context.lose_engine_call("clearBuffer")
    clear_buffer(2); context.clock.run_for(0.1)
    if case.kind == "synced" then params:set("record_sync", 3) else params:set("record_threshold", 3) end
    record_buffer(2); record_report(0)   -- armed
    record_buffer(2); record_report(3)   -- K3 before it starts: canceled
    for _ = 1, 3 do context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, case.held) end
    context.clock.run_for(S.constants.ENGINE_GATE.check_seconds + 1)
    for _ = 1, 3 do context.clock.run_for(1); state_report(context, 2, buffer.loads_sent, case.held) end
    save_buffers_to_disk()
    if case.plays then
      assert_equal(buffer.path, case.plays, "the file the engine plays")
      assert_equal(S.lib.buffers.status(2), "loaded")
      assert_equal(saved_path(context, 2), case.plays, "buffers.data names it")
    else
      assert_equal(buffer.path, nil)
      assert_equal(S.lib.buffers.status(2), "empty", "the engine's slot is empty")
      assert_equal(saved_path(context, 2), "")
    end
  end)
end

-- #2064: when the arrived load was refused too (under the engine's lower
-- number, before the check), both orders leave the engine with what it
-- held before the two loads, which the slot shows again: good.wav, or an
-- empty slot (the refusal resolves the arrived load: loads_resolved)
for _, start in ipairs({"good.wav", "an empty slot"}) do
  for _, lost in ipairs({"older", "newer"}) do
    test("a refused resend after the arrived load's refusal, the " .. lost .. " lost, gives back " .. start .. " (#2064)", function()
      local subdir = "two-loads-refused-" .. lost .. "-" .. math.random(1, 1e9)
      local context = load_strata({ data_subdir = subdir, paced_engine = true }); finish_startup(context)
      context.clock.run_for(1)
      local S = local_value("S")
      local buffer = S.buffers[2]
      local empty = start == "an empty slot"
      two_loads_one_lost(context, lost, function(number)
        state_report(context, 2, number, empty and 0 or 4)
        context.polls.fire("bufferLoadFailed", load_failed_value(2, number))
      end, {empty = empty, held = empty and 0 or 4})
      if empty then
        assert_equal(buffer.path, nil)
        assert_equal(S.lib.buffers.status(2), "empty", "the empty slot the engine still has")
      else
        assert_equal(buffer.path, "/tmp/good.wav", "the file the engine still plays")
        assert_equal(buffer.name, "good.wav")
        assert_equal(S.lib.buffers.status(2), "loaded")
      end
      save_buffers_to_disk()
      assert_equal(saved_path(context, 2), empty and "" or "/tmp/good.wav", "buffers.data names what plays")
    end)
  end
end

test("a rejected PARAMETERS file restores its PSET value and can be picked again (#1221)", function()
  local context = load_strata(); finish_startup(context)
  local good, bad = context.audio_dir .. "good.wav", context.audio_dir .. "damaged.wav"
  params:set("buf1_file", good)
  state_report(context, 1, 1, 4)
  params:set("buf1_file", bad)
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 2))
  assert_equal(local_value("buffers")[1].path, good)
  assert_equal(params:get("buf1_file"), good, "PARAMETERS shows the restored audio")
  local preset = context.data_dir .. "rollback.pset"
  params:write(preset)
  assert_equal(local_value("S").lib.params_setup.pset_value(h.file_text(preset), "buf1_file"), good)
  context.clear_engine_calls()
  params:set("buf1_file", bad)
  assert_equal(#context.calls_named("loadBuffer"), 1, "selecting the repaired file retries its load")
end)

test("a silent PSET selects only its named files and a rejected selection can be retried (#1225)", function()
  local context = load_strata(); finish_startup(context)
  local preset = context.data_dir .. "silent-buffers.pset"
  local bell, drone = context.audio_dir .. "bell.wav", context.audio_dir .. "drone.wav"
  h.write_text(preset, '"buf1_file": ' .. bell .. "\n")
  load_buffer(1, drone); state_report(context, 1, 1, 4)
  load_buffer(2, drone); state_report(context, 2, 1, 4)
  params:set("buf2_file", bell, true)  -- a silent edit to a slot absent from the PSET
  context.clear_engine_calls()
  params:read(preset, true)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "only the named slot changes")
  assert_equal(loads[1].args[1], 0); assert_equal(loads[1].args[2], bell)
  params:read(preset)
  assert_equal(#context.calls_named("loadBuffer"), 1, "a pending selection is not sent twice")
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 2))
  assert_equal(params:get("buf1_file"), drone)
  params:read(preset)
  assert_equal(#context.calls_named("loadBuffer"), 2, "a failed replacement retries")
  state_report(context, 1, 3, 0); state_report(context, 1, 3, 2)
  params:read(preset, true)
  assert_equal(#context.calls_named("loadBuffer"), 2, "the confirmed selection stays")
  assert_equal(local_value("buffers")[2].path, drone)
end)

test("a silent PSET can reload the file a replace take displaced (#1225)", function()
  local context = load_strata(); finish_startup(context)
  local path = context.audio_dir .. "source.wav"
  params:set("buf1_file", path); state_report(context, 1, 1, 4)
  local preset = context.data_dir .. "source.pset"
  params:write(preset)
  record_buffer(1)
  context.clear_engine_calls()
  params:read(preset, true)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "the slot's previous pathname is not the live take")
  assert_equal(loads[1].args[2], path)
  assert_equal(local_value("buffers")[1].recording, false)
end)

test("a silent preset honors a selected file whose folder stays out of PARAMETERS (#1225)", function()
  local context = load_strata(); finish_startup(context)
  local path = context.audio_dir .. "kit $5/drum.wav"
  local preset = context.data_dir .. "special-folder.pset"
  h.write_text(preset, '"buf2_file": ' .. path .. "\n")
  context.clear_engine_calls()
  params:read(preset, true)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "the guarded setter still accepts the sound file")
  assert_equal(loads[1].args[2], path)
  assert_equal(params:get("buf2_file"), _path.audio, "the native browser keeps the safe display")
end)

-- #1304: norns' read keeps a CRLF line's CR in the value; it is the line's
-- ending, not the path's, so the file loads without it, silent or not
for _, silent in ipairs({ false, true }) do
  test("a CRLF PSET loads its buffer file without the CR, silent " .. tostring(silent) .. " (#1304)", function()
    local context = load_strata(); finish_startup(context)
    local preset = context.data_dir .. "crlf-buffers.pset"
    local bell, drone = context.audio_dir .. "bell.wav", context.audio_dir .. "drone.wav"
    load_buffer(1, drone); state_report(context, 1, 1, 4)
    h.write_text(preset, "-- crlf\r\n" .. '"buf1_file": ' .. bell .. "\r\n")
    context.clear_engine_calls()
    params:read(preset, silent)
    local loads = context.calls_named("loadBuffer")
    assert_equal(#loads, 1, "the preset's file is loaded")
    assert_equal(loads[1] and loads[1].args[2], bell, "by its path without the CR")
    assert_equal(params:get("buf1_file"), bell, "PARAMETERS shows the clean path")
  end)
end

test("a buffer file path with a CR inside, a NUL or a newline is still refused (#1304)", function()
  local context = load_strata(); finish_startup(context)
  local drone = context.audio_dir .. "drone.wav"
  load_buffer(1, drone); state_report(context, 1, 1, 4)
  local param = params:lookup_param("buf1_file")
  context.clear_engine_calls()
  for _, path in ipairs({ context.audio_dir .. "a\rb.wav", context.audio_dir .. "bell.wav\r\r",
      context.audio_dir .. "a" .. string.char(0) .. "b.wav\r", context.audio_dir .. "a\nb.wav\r" }) do
    param:set(path)
  end
  assert_equal(#context.calls_named("loadBuffer"), 0, "none of them loads")
  assert_equal(params:get("buf1_file"), drone, "the slot's file stays")
end)

test("whole and loop exports wait until replacement succeeds or restores the old file (#1262)", function()
  h.write_performance_active({tier = "high", buffer_seconds = 60, max_grains = 128, history_seconds = 60,
    reason = "high: setting"})
  local context = load_strata(); finish_startup(context)
  context.audio.files["/tmp/replacement.wav"] = {2, 48000 * 30, 48000}
  load_buffer(1, "/tmp/previous.wav"); state_report(context, 1, 1, 4)
  for attempt = 2, 3 do
    load_buffer(1, attempt == 2 and "/tmp/rejected.wav" or "/tmp/replacement.wav")
    context.clear_engine_calls()
    for _, save in ipairs({save_buffer, save_buffer_loop}) do
      local sent, why = save(1)
      assert_equal(sent, false, "the displayed replacement has not settled")
      assert_equal(why, "loading")
      assert_equal(local_value("S").lib.ui_flash.text("header"), "buf 1 loading")
    end
    assert_equal(#context.calls_named("saveBufferRequest"), 0)
    if attempt == 2 then
      context.polls.fire("bufferLoadFailed", load_failed_value(1, attempt))
      assert_equal(local_value("buffers")[1].path, "/tmp/previous.wav")
    else
      state_report(context, 1, attempt, 0); state_report(context, 1, attempt, 30)
      assert_equal(local_value("buffers")[1].path, "/tmp/replacement.wav")
    end
    assert_true(save_buffer(1)); assert_true(save_buffer_loop(1))
    assert_equal(#context.calls_named("saveBufferRequest"), 2)
  end
end)

test("a failed load into an empty slot leaves it empty; a failed restore is forgotten", function()
  local subdir = "failed-restore-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local buffers = local_value("buffers")
  load_buffer(3, "/tmp/bad.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 1))
  assert_equal(buffers[3].name, "empty"); assert_equal(buffers[3].path, nil)
  assert_true(not buffers[3].loaded, "not loaded"); assert_equal(buffers[3].settled_empty, false)
  assert_equal(buffers[3].confirm_since, nil)
  assert_equal(params:get("buf3_file"), _path.audio, "the file param is back at its starting folder")
  context.set_time(5); state_report(context, 3, 1, 0)
  assert_equal(buffers[3].name, "empty", "a later 0 s report changes nothing")
  -- a remembered file that exists but cannot be read is not kept for the next start
  util.make_dir(context.audio_dir)
  local good = context.audio_dir .. "good.wav"
  local corrupt = context.audio_dir .. "corrupt.wav"
  for _, path in ipairs({ good, corrupt }) do io.open(path, "w"):close() end
  load_buffer(1, good); load_buffer(4, corrupt)
  cleanup()
  context = load_strata({ data_subdir = subdir })
  buffers = local_value("buffers")
  assert_equal(#context.calls_named("loadBuffer"), 2, "both restored")
  context.polls.fire("bufferLoadFailed", load_failed_value(4, 1))
  assert_equal(buffers[4].name, "empty"); assert_equal(buffers[4].path, nil)
  assert_true(not buffers[4].restoring, "no longer restoring")
  state_report(context, 1, 1, 3)          -- buffer 1 holds 3 s
  assert_equal(local_value("buffers_restored"), 1, "only the readable file counts")
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[1], good); assert_equal(saved.paths[4], "", "the unreadable file is forgotten")
end)

test("a late or duplicate load failure report never undoes a later load, clear or recording", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  -- two loads sent before the first one's failure arrives
  load_buffer(5, "/tmp/orig.wav"); state_report(context, 5, 1, 3)   -- load 1 holds 3 s
  load_buffer(5, "/tmp/bad.wav")                -- load 2: the engine cannot read it
  load_buffer(5, "/tmp/worse.wav")              -- load 3, sent before load 2's report arrived
  context.polls.fire("bufferLoadFailed", load_failed_value(5, 2))
  assert_equal(buffers[5].name, "worse.wav", "the later load stays")
  assert_equal(buffers[5].path, "/tmp/worse.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(5, 3))
  assert_equal(buffers[5].name, "orig.wav", "both failed: the file before them is back")
  assert_equal(buffers[5].path, "/tmp/orig.wav"); assert_true(buffers[5].loaded)
  assert_equal(params:get("buf5_file"), "/tmp/orig.wav")
  -- duplicates, loads that succeeded, loads never sent and bad values change nothing
  local before = deep_copy(buffers)
  for _, value in ipairs({ load_failed_value(5, 3), load_failed_value(5, 2), load_failed_value(5, 3, true),
    load_failed_value(5, 9), load_failed_value(6, 1), 0 / 0, math.huge, -math.huge, -1, 41.5 }) do
    local ok, message = pcall(context.polls.fire, "bufferLoadFailed", value)
    assert_true(ok, "report " .. tostring(value) .. " raises no error: " .. tostring(message))
    for slot = 1, 8 do
      assert_equal(buffers[slot].name, before[slot].name, "report " .. tostring(value) .. ", slot " .. slot .. " name")
      assert_equal(buffers[slot].path, before[slot].path, "report " .. tostring(value) .. ", slot " .. slot .. " path")
    end
    assert_equal(rawget(buffers, 0), nil); assert_equal(rawget(buffers, 9), nil)
  end
  -- a clear or a new recording after the load wins
  load_buffer(6, "/tmp/x.wav"); clear_buffer(6)
  context.polls.fire("bufferLoadFailed", load_failed_value(6, 1))
  assert_equal(buffers[6].name, "empty", "clear wins"); assert_equal(buffers[6].path, nil)
  load_buffer(7, "/tmp/y.wav"); record_buffer(7)
  context.polls.fire("bufferLoadFailed", load_failed_value(7, 1))
  assert_true(buffers[7].recording, "the new recording wins")
  assert_equal(params:get("buf7_file"), _path.audio)
  -- a failed load during a recording canceled it in the engine: the slot is empty
  params:set("record_duration", 4)
  record_buffer(8); load_buffer(8, "/tmp/z.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(8, 1))
  assert_equal(buffers[8].name, "empty"); assert_equal(buffers[8].path, nil)
  assert_true(not buffers[8].recording and not buffers[8].finishing and not buffers[8].loaded)
  assert_equal(params:get("buf8_file"), _path.audio)
  context.set_time(10); state_report(context, 8, 1, 0)
  assert_equal(buffers[8].name, "empty", "still empty")
  context.clear_engine_calls(); record_buffer(8)
  assert_equal(#context.calls_named("recordBufferRequest"), 1, "K3 records again")
  -- ... unless its take had completed: the engine's report of it is adopted
  record_buffer(4); wake_buffer_clock(context, 4)     -- the timer ends; the engine has the take
  load_buffer(4, "/tmp/w.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(4, 1))
  assert_equal(buffers[4].name, "empty")
  state_report(context, 4, 1, 4)
  assert_true(buffers[4].loaded, "the take is adopted"); assert_equal(buffers[4].name, "take 4")
  assert_equal(buffers[4].path, scratch_take_path(4))
end)

-- #311: a synced replace take prepares its slot only just before its start;
-- a bad load before then cancels the take and leaves the slot's audio, and
-- the engine reports the slot's length after "canceled", then the failure
test("a failed load while a synced replace take waits puts back what the slot holds", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  local S = local_value("S")
  load_buffer(5, "/tmp/a.wav"); state_report(context, 5, 1, 0.5)
  params:set("record_sync", 3)
  record_buffer(5); context.polls.fire("recordState", -36)           -- armed (record 1, slot 5)
  load_buffer(5, "/tmp/missing.wav")                                -- load 2
  context.polls.fire("recordState", -60)                             -- canceled
  state_report(context, 5, 2, 0.5)                         -- the slot as the take left it
  context.polls.fire("bufferLoadFailed", load_failed_value(5, 2))
  state_report(context, 5, 2, 0.5)                         -- the periodic report
  assert_equal(buffers[5].name, "a.wav", "not take 5"); assert_equal(buffers[5].path, "/tmp/a.wav")
  assert_true(buffers[5].loaded); assert_equal(params:get("buf5_file"), "/tmp/a.wav")
  assert_equal(S.lib.buffers.status(5), "loaded")
  -- the engine had prepared the slot (0 s): the take left it empty
  load_buffer(6, "/tmp/b.wav"); state_report(context, 6, 1, 0.5)
  record_buffer(6); context.polls.fire("recordState", -37)
  state_report(context, 6, 1, 0)                           -- prepared
  load_buffer(6, "/tmp/missing.wav")
  context.polls.fire("recordState", -61); state_report(context, 6, 2, 0)
  context.polls.fire("bufferLoadFailed", load_failed_value(6, 2))
  assert_equal(buffers[6].name, "empty"); assert_equal(buffers[6].path, nil); assert_true(not buffers[6].loaded)
  assert_equal(buffers[6].settled_empty, "take", "a take that had completed would still be adopted")
end)

-- The same after K3: Lua asked the engine to cancel the armed take, and the
-- bad load is sent before the "canceled" report arrives. The take never
-- recorded, so the length the engine reports after its cancel decides
test("a failed load right after K3 cancels a synced take, before its canceled report, puts back what the slot holds", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  local S = local_value("S")
  load_buffer(4, "/tmp/a.wav"); state_report(context, 4, 1, 8)
  params:set("record_sync", 3)
  record_buffer(4); context.polls.fire("recordState", -35)           -- armed (record 1, slot 4)
  record_buffer(4)                                                  -- K3: the cancel is on its way
  load_buffer(4, "/tmp/missing.wav")                                -- load 2, before the cancel's report
  context.polls.fire("recordState", -59); state_report(context, 4, 2, 8)
  context.polls.fire("bufferLoadFailed", load_failed_value(4, 2))
  state_report(context, 4, 2, 8)                           -- the periodic report
  assert_equal(buffers[4].name, "a.wav", "not take 4"); assert_equal(buffers[4].path, "/tmp/a.wav")
  assert_true(buffers[4].loaded); assert_equal(S.lib.buffers.status(4), "loaded")
  -- the engine had prepared the slot (0 s after the cancel): empty
  load_buffer(6, "/tmp/b.wav"); state_report(context, 6, 1, 8)
  record_buffer(6); context.polls.fire("recordState", -37)
  state_report(context, 6, 1, 0)                           -- prepared
  record_buffer(6); load_buffer(6, "/tmp/missing.wav")
  context.polls.fire("recordState", -61); state_report(context, 6, 2, 0)
  context.polls.fire("bufferLoadFailed", load_failed_value(6, 2))
  assert_equal(buffers[6].name, "empty"); assert_equal(buffers[6].path, nil); assert_true(not buffers[6].loaded)
end)

test("a canceled replacement gives the displaced take its own scratch-write result (#1716)", function()
  for _, receipt in ipairs({"before cancel", "after cancel", "after refusals", "foreign", "saved"}) do
    local c = load_strata(); finish_startup(c)
    local S = local_value("S"); local b = S.buffers[1]
    local function terminal(code) c.polls.fire("recordState", -(b.records_sent * 4 + code) * 8) end
    record_buffer(1); terminal(1); record_buffer(1)
    state_report(c, 1, b.loads_sent, 0.25); terminal(2)
    local original, path = b.take_number, b.path
    assert_equal(path, scratch_take_path(1))
    local failed = receipt ~= "saved" and receipt ~= "foreign"
    if not failed then
      util.make_dir(c.audio_dir .. "strata/scratch/")
      local input = assert(io.open("test/fixtures/factory_tool/audio/tone.wav", "rb"))
      local output = assert(io.open(path, "wb"))
      output:write(input:read("*a")); input:close(); output:close()
    end
    local function report(number)
      c.polls.fire("takeWriteFailed", -number * 8)
      c.polls.fire("takeWriteFailed", -number * 8)
    end
    params:set("record_sync", 3); params:set("record_threshold", 3)
    record_buffer(1); terminal(0)
    local first = b.loads_sent + 1
    for i = 1, 25 do load_buffer(1, c.audio_dir .. "bad-" .. i .. ".wav") end
    assert_true(#b.pending_loads <= S.lib.buffers.BUFFER_SETTLE.tracked_loads)
    assert_equal(b.load_rollback.previous.kept.take_number, original)
    assert_equal(b.load_rollback.previous.kept.kept, nil)
    if receipt == "before cancel" then report(original) end
    terminal(3); state_report(c, 1, b.loads_sent, 0.25)
    if receipt == "after cancel" then report(original) end
    if receipt == "foreign" then report(b.records_sent) end
    for i = 25, 1, -1 do c.polls.fire("bufferLoadFailed", (first + i - 1) * 16) end
    if receipt == "after refusals" then report(original) end
    assert_equal(b.take_number, original); assert_equal(b.seconds, 0.25)
    assert_true(b.loaded and S.lib.samples.is_bound(1)); assert_equal(b.take_unsaved, failed, receipt)
    local expected = not failed and path or nil
    assert_equal(b.path, expected)
    save_buffers_to_disk()
    assert_equal(c.tab.load(c.data_dir .. "strata/buffers.data").paths[1], expected or "")
  end
end)

-- #1880: branches of the refused-load and canceled-arm rollback, each
-- pinned by a test below that fails when the branch is removed or inverted.
-- #1880 named a fourth, buffer_load_failed's emptied refused-file clause:
-- its fix removed that clause as unreachable, so no test pins it. #2065
-- removed a third, settle_refused_arm dropping a complete arm's rollback.
-- The applied rollback it keeps also stops note_settled (#2112) until the
-- next load, clear or recording: last_settled_state keeps what was noted
-- before the arm, which in every sequence tried is the predecessor the
-- settle shows, so nothing saved differed; no test pins that either
local function slot_one_report(context, seconds)
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, local_value("S").buffers[1].loads_sent, seconds))
end
local function slot_one_record_report(context, state)
  context.polls.fire("recordState", -((local_value("S").buffers[1].records_sent * 4) + state) * 8)
end

-- rejected_load_span keeps the newest disjoint ranges past tracked_loads:
-- the newest is the one that can still complete a run of refusals back to
-- a file the slot witnessed (its 0 s, then its audio)
test("past tracked_loads disjoint refusals, the newest range still returns a witnessed file (#1880)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local buffer = S.buffers[1]
  local limit = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  load_buffer(1, "/tmp/a.wav"); slot_one_report(context, 4)
  local first = buffer.loads_sent + 1
  for i = 1, 2 * limit do load_buffer(1, "/tmp/b-" .. i .. ".wav") end
  load_buffer(1, "/tmp/witnessed.wav"); slot_one_report(context, 0); slot_one_report(context, 3)
  local witnessed = buffer.loads_sent
  assert_equal(S.lib.buffers.status(1), "loaded")
  -- more loads than the slot tracks: the witnessed file's own entry ages out
  for i = 1, limit + 1 do load_buffer(1, "/tmp/c-" .. i .. ".wav") end
  -- every other earlier load refused: limit disjoint ranges
  for i = 0, limit - 1 do context.polls.fire("bufferLoadFailed", load_failed_value(1, first + 2 * i)) end
  -- then every load after the witnessed file: one more range, the newest
  for n = witnessed + 1, buffer.loads_sent do context.polls.fire("bufferLoadFailed", load_failed_value(1, n)) end
  assert_equal(buffer.path, "/tmp/witnessed.wav", "the witnessed file is back")
  assert_equal(S.lib.buffers.status(1), "loaded")
  assert_equal(buffer.seconds, 3)
end)

-- update_recovered_arm drops a restored mark the gate's lost verdict left:
-- the recovered arm decides what plays from its own lengths from then on.
-- Kept, the mark would take a pre-arm load's refusal past the recovered
-- arm, and the state it puts back would drop the finishing wait of a take
-- K3 had stopped after its crossing: the take's length would no longer
-- settle it as its own (#2065)
test("a recovered arm stopped after its crossing settles at its length despite a pre-arm refusal (#1880, #2065)", function()
  local subdir = "recovered-arm-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S = local_value("S")
  local buffer = S.buffers[1]
  local path = context.audio_dir .. "same.wav"
  context.audio.files[path] = {2, 16 * 32000, 32000}
  load_buffer(1, path, 0.125); slot_one_report(context, 0); slot_one_report(context, 3)
  load_buffer(1, context.audio_dir .. "unconfirmed.wav")
  load_buffer(1, path, 0.375); slot_one_report(context, 3)
  params:set("record_sync", 3); params:set("record_threshold", 3)
  record_buffer(1)
  assert_true(S.lib.record.recording_lost(1))
  slot_one_report(context, 3)   -- the verdict's kept state, put back on audio
  slot_one_record_report(context, 0)   -- the take's late "armed": recovered
  assert_equal(S.lib.buffers.status(1), "armed")
  record_buffer(1)   -- K3
  assert_equal(S.lib.buffers.status(1), "finishing")
  context.polls.fire("bufferLoadFailed", load_failed_value(1, buffer.loads_sent))   -- the newest pre-arm load refused
  slot_one_record_report(context, 1)   -- the engine had crossed before the stop
  slot_one_report(context, 0)
  slot_one_report(context, 2.5)   -- the take's length, before its "ended"
  assert_equal(S.lib.buffers.status(1), "loaded", "the take's length settles it")
  assert_equal(buffer.name, "take 1", "as the take")
  assert_equal(buffer.path, scratch_take_path(1), "on its scratch path")
  save_buffers_to_disk()
  assert_equal(context.tab.load(context.data_dir .. "strata/buffers.data").paths[1], scratch_take_path(1),
    "which buffers.data remembers")
end)

test("a load whose server read failed leaves the slot empty, in either report order", function()
  local subdir = "failed-read-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local buffers = local_value("buffers")
  -- the file vanished between the engine's checks and the server's read
  load_buffer(2, "/tmp/good.wav"); state_report(context, 2, 1, 4)
  load_buffer(2, "/tmp/vanished.wav")
  state_report(context, 2, 2, 0)        -- the slot reads 0 while it fades and reads
  context.polls.fire("bufferLoadFailed", load_failed_value(2, 2, true))
  assert_equal(buffers[2].name, "empty", "the old audio was zeroed: empty, not good.wav")
  assert_equal(buffers[2].path, nil); assert_true(not buffers[2].loaded)
  assert_equal(buffers[2].confirm_since, nil); assert_equal(buffers[2].settled_empty, false)
  assert_equal(params:get("buf2_file"), _path.audio)
  local printed = table.concat(context.printed, "\n")
  assert_true(printed:find("/tmp/vanished.wav", 1, true) and printed:find("the buffer is now empty", 1, true),
    "the console names the file and says the buffer is empty")
  -- a later load that fails at once is reported first: it puts back the
  -- earlier load, whose emptied report then empties the slot
  load_buffer(3, "/tmp/first.wav"); state_report(context, 3, 1, 3)
  load_buffer(3, "/tmp/vanishing.wav")          -- load 2: its read will fail
  load_buffer(3, "/tmp/missing.wav")            -- load 3: rejected at once
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 3))
  assert_equal(buffers[3].name, "vanishing.wav", "load 3 undone: load 2 is shown")
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 2, true))
  assert_equal(buffers[3].name, "empty", "then load 2 empties the slot"); assert_equal(buffers[3].path, nil)
  -- ... and the other way round
  load_buffer(4, "/tmp/first.wav"); state_report(context, 4, 1, 3)
  load_buffer(4, "/tmp/vanishing.wav")          -- load 2
  load_buffer(4, "/tmp/missing.wav")            -- load 3, sent before load 2's report arrived
  context.polls.fire("bufferLoadFailed", load_failed_value(4, 2, true))
  assert_equal(buffers[4].name, "missing.wav", "the later load stays")
  context.polls.fire("bufferLoadFailed", load_failed_value(4, 3))
  assert_equal(buffers[4].name, "empty", "it fails too: the slot load 2 emptied")
  assert_equal(buffers[4].path, nil); assert_equal(params:get("buf4_file"), _path.audio)
  -- a load that succeeds after an emptied one stays
  load_buffer(5, "/tmp/vanishing.wav"); load_buffer(5, "/tmp/fine.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(5, 1, true))
  assert_equal(buffers[5].name, "fine.wav"); state_report(context, 5, 2, 2)
  assert_true(buffers[5].loaded, "and is loaded")
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[2], "", "the vanished file is not remembered")
  assert_equal(saved.paths[3], ""); assert_equal(saved.paths[4], ""); assert_equal(saved.paths[5], "/tmp/fine.wav")
end)

test("save_buffer writes a timestamped wav under audio/strata", function()
  local context = load_strata()
  load_buffer(6, "/tmp/x.wav")
  -- the engine has not reported any audio yet: nothing to save (a failed load
  -- leaves loaded = true, so the guard is the poll's seconds)
  save_buffer(6)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "loaded flag alone does not save")
  state_report(context, 6, 1, 4)  -- slot index 5 (buffer 6) holds 4 s
  save_buffer(6)
  local call = context.calls_named("saveBufferRequest")[1]
  assert_equal(call.args[1], 5)
  local dir = _path.audio .. "strata/"
  assert_equal(call.args[2]:sub(1, #dir), dir, "saved under " .. dir)
  assert_true(call.args[2]:sub(#dir + 1):match("^%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%-buf6%.wav$"),
    "timestamped name: " .. call.args[2])
  assert_equal(buffer_save_path(6):sub(1, #dir), dir)
  assert_true(util.file_exists(dir), "directory created")
  assert_true(table.concat(context.printed, "\n"):find(call.args[2], 1, true), "path printed")
  -- an empty slot has nothing to save
  context.clear_engine_calls(); save_buffer(1)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "empty slot not saved")
  params:set("buf6_save", 1); assert_equal(#context.calls_named("saveBufferRequest"), 1, "save trigger")
end)

-- bufferSaveResult poll value for Lua slot `slot`'s save number
-- `save_number` (the engine counts the saveBuffer commands of each slot from
-- 1); failed: the engine could not write the file
local function save_result_value(slot, save_number, failed)
  return (save_number * 2 + (failed and 1 or 0)) * local_value("NUM_BUFFERS") + (slot - 1)
end

local function printed_since(context, count)
  local lines = {}
  for index = count + 1, #context.printed do lines[#lines + 1] = context.printed[index] end
  return table.concat(lines, "\n")
end

test("lost successes and failures retain their own send-time settings (#1091)", function()
  local c = load_strata(); finish_startup(c)
  local S = local_value("S")
  load_buffer(1, "/tmp/source.wav"); state_report(c, 1, 1, 4)
  local copies, original = {}, S.lib.samples.store_file
  S.lib.samples.store_file = function(path, record)
    assert_true(not copies[path], "each success copies its settings once")
    copies[path] = record.key
    return original(path, record)
  end
  local paths = {}
  for number, key in ipairs({50, 52, 55, 59}) do
    S.lib.samples.set(1, "key", key)
    assert_true((number == 3 and save_buffer_loop or save_buffer)(1))
    paths[number] = S.buffers[1].pending_saves[number].path
  end
  assert_equal(save_buffer(1), false); assert_equal(save_buffer_loop(1), false)
  clear_buffer(1)
  for number = 1, 3 do assert(io.open(paths[number], "wb")):close() end
  c.save_result(save_result_value(1, 4, true), true)
  c.save_result(save_result_value(1, 2))
  c.polls.fire("bufferSaveResult", save_result_value(1, 2))
  c.save_result(save_result_value(1, 3))
  c.save_result(save_result_value(1, 1), true)
  assert_equal(copies[paths[2]], 52); assert_equal(copies[paths[1]], nil)
  assert_equal(#c.calls_named("requestSaveResult"), 0)
  c.clock.run_for(1.01)
  assert_equal(copies[paths[1]], 50, "missed success copies the earlier settings after clear")
  assert_equal(#S.buffers[1].pending_saves, 0, "later confirmed records settle even across a hole")
  c.clock.run_for(1.01)
  assert_equal(#S.buffers[1].pending_saves, 0, "the missed failure also settles")
  assert_equal(copies[paths[3]], nil, "no loop metadata"); assert_equal(copies[paths[4]], nil, "no failure metadata")
  load_buffer(1, "/tmp/new.wav"); state_report(c, 1, 2, 4)
  S.lib.samples.set(1, "key", 62)
  assert_true(save_buffer(1), "the player can retry independently")
  local retry = S.buffers[1].pending_saves[1].path
  c.polls.fire("bufferSaveResult", save_result_value(1, 1))
  assert_equal(copies[retry], nil, "the old success cannot claim ring cell one after wrap")
  c.save_result(save_result_value(1, 5)); assert_equal(copies[retry], 62)
end)

test("the device save benchmark reports partial measurements on a receipt timeout (#1276)", function()
  local c = load_strata(); finish_startup(c)
  for slot = 1, 2 do
    load_buffer(slot, c.audio_dir .. "sample.wav"); state_report(c, slot, 1, 4)
  end
  local now, probe, lines = 0, nil, {}
  local previous = function() end
  local observer = {event = previous, send = function(_, _, args) probe = args end}
  local env = setmetatable({
    util = {time = function() return now end}, osc = observer,
    _norns = {audio_get_xrun_count = function() return now > 0 and 3 or 0 end},
    print = function(line) lines[#lines + 1] = line end,
    clock = {run = function(fn) fn() end, sleep = function(dt)
      if now == 0 then
        now = dt
        observer.event("/strata/check/save/pong", probe)
        c.save_result(save_result_value(1, 1))
      else
        now = now + 120  -- the second slot stays pending and its echo is lost
      end
    end},
  }, {__index = _G})
  local trial = assert(loadfile(h.repo_root .. "/test/hardware/save_latency.lua", "t", env))()
  local ok, why = pcall(trial, 2)
  assert_true(not ok and tostring(why):find("receipt timed out", 1, true))
  assert_equal(observer.event, previous, "the script's OSC handler is restored")
  local output = table.concat(lines, "\n")
  local saves = c.calls_named("saveBufferRequest")
  for _, measurement in ipairs({"xruns=3", "sent=2 lost=1", "p99_ms=10.00", "osc_rtt_ms=10.00",
    "slot=1 receipt_ms=10.00 path=" .. saves[1].args[2],
    "slot=2 receipt=pending waited_ms=120010.00 path=" .. saves[2].args[2]}) do
    assert_true(output:find(measurement, 1, true), "timeout reports " .. measurement)
  end
end)

test("a missed supersession failure releases the oldest save for a fifth admission (#1243)", function()
  local c = load_strata(); finish_startup(c)
  load_buffer(1, "/tmp/source.wav"); state_report(c, 1, 1, 4)
  for _ = 1, 4 do assert_true(save_buffer(1)) end
  for number = 2, 4 do c.save_result(save_result_value(1, number)) end
  assert_equal(save_buffer(1), false, "the oldest request still holds the window")
  c.save_result(save_result_value(1, 1, true), true)  -- terminal receipt, lost wake
  c.clock.run_for(1.01)
  assert_true(save_buffer(1))
  assert_equal(c.calls_named("saveBufferRequest")[5].args[5], 5)
end)

test("four accepted whole saves each copy their own settings across a missing oldest result (#1091)", function()
  local c = load_strata(); finish_startup(c)
  local S = local_value("S")
  load_buffer(1, "/tmp/source.wav"); state_report(c, 1, 1, 4)
  local paths, keys, copied = {}, {48, 50, 55, 62}, {}
  S.lib.samples.store_file = function(path, record)
    assert_equal(copied[path], nil, "one metadata copy per successful file")
    copied[path] = record.key
  end
  for number = 1, 4 do
    S.lib.samples.set(1, "key", keys[number])
    assert_true(save_buffer(1))
    local command = c.calls_named("saveBufferRequest")[number]
    paths[number] = command.args[2]
    assert_equal(command.args[5], number)
    assert_equal(command.args[6], c.calls_named("bindSaveResults")[1].args[1])
  end
  assert_equal(save_buffer(1), false); assert_equal(save_buffer(1), false)
  for _, number in ipairs({4, 2, 3}) do c.save_result(save_result_value(1, number), true) end
  c.clock.run_for(1.01)
  assert_equal(#S.buffers[1].pending_saves, 1)
  assert_equal(S.buffers[1].pending_saves[1].number, 1, "the oldest writer can still be running")
  for number = 2, 4 do assert_equal(copied[paths[number]], keys[number]) end
  assert_equal(copied[paths[1]], nil)
  assert_equal(#c.calls_named("requestSaveResult"), 1)
  c.save_result(save_result_value(1, 1))
  c.polls.fire("bufferSaveResult", save_result_value(1, 3))
  assert_equal(copied[paths[1]], keys[1]); assert_equal(#S.buffers[1].pending_saves, 0)
end)

test("Lua settles SC request 1 independently on its first and last slots despite missed and repeated wakes (#1091)", function()
  local c = load_strata(); finish_startup(c)
  local S = local_value("S")
  local samples = S.lib.samples
  local function save(slot, key)
    load_buffer(slot, "/tmp/source-" .. slot .. ".wav"); state_report(c, slot, 1, 4)
    samples.set(slot, "key", key)
    assert_true(save_buffer(slot))
    local sent = c.calls_named("saveBufferRequest")
    local args = sent[#sent].args
    assert_equal(args[1], slot - 1)
    assert_equal(args[5], 1)
    return args[2]
  end
  local success = save(1, 48)
  local failure = save(8, 62)
  samples.set(1, "key", 72) -- settlement must use the send-time snapshot
  local copies, store = {}, samples.store_file
  samples.store_file = function(path, record)
    copies[#copies + 1] = {path, record.key}
    assert_true(store(path, record), "the sample library accepted the saved file’s settings")
    return true
  end

  -- files.scd compares this entire image with what SC actually wrote.
  local hex = h.file_text(h.repo_root .. "/test/fixtures/save-receipt-slots.hex"):gsub("%s", "")
  local bytes = hex:gsub("%x%x", function(pair) return string.char(tonumber(pair, 16)) end)
  c.write_save_receipt_cells(bytes)
  local failed_wake = save_result_value(8, 1, true)
  c.polls.fire("bufferSaveResult", failed_wake)
  c.polls.fire("bufferSaveResult", failed_wake)
  assert_equal(#S.buffers[8].pending_saves, 0)
  assert_equal(S.lib.ui_flash.text("header"), "buf 8 save failed")
  assert_true(printed_since(c, 0):find("cannot save " .. failure, 1, true))
  assert_equal(#copies, 0)
  assert_equal(#S.buffers[1].pending_saves, 1)

  c.clock.run_for(1.01) -- slot 1's success wake was lost
  assert_equal(#S.buffers[1].pending_saves, 0)
  assert_equal(#copies, 1)
  assert_equal(copies[1][1], success)
  assert_equal(copies[1][2], 48)
  c.polls.fire("bufferSaveResult", save_result_value(1, 1))
  assert_equal(#copies, 1, "a late success wake cannot copy the settings again")
end)

test("a hung save queries only its slot's oldest once per second; quick saves send no query (#1091)", function()
  local c = load_strata(); finish_startup(c)
  for slot = 1, 3 do
    load_buffer(slot, "/tmp/source.wav"); state_report(c, slot, 1, 4)
    assert_true(save_buffer(slot)); assert_true(save_buffer(slot))
  end
  for number = 1, 2 do c.save_result(save_result_value(3, number)) end
  c.clock.run_for(0.9); assert_equal(#c.calls_named("requestSaveResult"), 0)
  c.clock.run_for(0.2)
  local queries = c.calls_named("requestSaveResult")
  assert_equal(#queries, 2); assert_equal(queries[1].args[1], 0); assert_equal(queries[1].args[2], 1)
  assert_equal(queries[2].args[1], 1); assert_equal(queries[2].args[2], 1)
  c.clock.run_for(0.8); assert_equal(#c.calls_named("requestSaveResult"), 2)
  c.save_result(save_result_value(2, 1, true)); c.save_result(save_result_value(2, 2))
  c.clock.run_for(0.2); assert_equal(#c.calls_named("requestSaveResult"), 3)
  assert_equal(c.calls_named("requestSaveResult")[3].args[1], 0)
  cleanup(); assert_true(printed_since(c, 0):find("save unconfirmed at cleanup:", 1, true))
  assert_equal(c.polls.polls.bufferSaveResult.callback, nil)
  c.clock.run_for(3); assert_equal(#c.calls_named("requestSaveResult"), 3)
end)

test("a recovery clock that cannot start consumes no save number; a retired sender cannot bind (#1091)", function()
  local c = load_strata(); finish_startup(c)
  local S, old_sender = local_value("S"), save_buffer
  load_buffer(1, "/tmp/one.wav"); state_report(c, 1, 1, 4)
  local original = S.lib.clocks.run
  S.lib.clocks.run = function() error("no clock available") end
  local sent, why = save_buffer(1)
  S.lib.clocks.run = original
  assert_equal(sent, false); assert_equal(why, "save unavailable")
  assert_equal(S.buffers[1].saves_sent, 0); assert_equal(#S.buffers[1].pending_saves, 0)
  assert_true(save_buffer(1)); assert_equal(S.buffers[1].saves_sent, 1)
  cleanup(); c.clock.run_for(1.01)
  sent = old_sender(1)
  assert_equal(sent, false); assert_equal(#c.calls_named("bindSaveResults"), 1)
  assert_equal(#c.calls_named("saveBufferRequest"), 1)
end)

test("a missing startup receipt refuses the first save and a later bind retries safely (#1091)", function()
  local bind
  local c = load_strata({before_init = function()
    bind = engine.bindSaveResults
    engine.bindSaveResults = function() end -- matron dropped the initial bind
  end})
  finish_startup(c)
  load_buffer(1, "/tmp/one.wav"); state_report(c, 1, 1, 4)
  local sent, why = save_buffer(1)
  assert_equal(sent, false); assert_equal(why, "save unavailable")
  assert_equal(local_value("S").buffers[1].saves_sent, 0)
  assert_equal(#c.calls_named("saveBufferRequest"), 0)
  engine.bindSaveResults = bind
  c.clock.run_for(1.01)
  assert_true(save_buffer(1)); assert_equal(local_value("S").buffers[1].saves_sent, 1)
  c.save_result(16)
end)

test("a partial current-session receipt cannot settle or copy settings (#1091)", function()
  local c = load_strata(); finish_startup(c)
  load_buffer(1, "/tmp/one.wav"); state_report(c, 1, 1, 4)
  assert_true(save_buffer(1))
  c.save_result(16, false, 4)
  local buffer = local_value("S").buffers[1]
  assert_equal(#buffer.pending_saves, 1, "only the first full-number copy arrived")
  c.clock.run_for(1.01)
  assert_equal(#c.calls_named("requestSaveResult"), 1, "replay requests a complete terminal entry")
  c.save_result(16)
  assert_equal(#buffer.pending_saves, 0)
end)

test("a previous session's raw number and held callback cannot settle the replacement save (#1091)", function()
  local old = load_strata(); finish_startup(old)
  local oldS = local_value("S")
  load_buffer(1, "/tmp/old.wav"); state_report(old, 1, 1, 4)
  oldS.lib.samples.set(1, "key", 50); assert_true(save_buffer(1))
  local old_path = oldS.buffers[1].pending_saves[1].path
  local callback = old.polls.polls.bufferSaveResult.callback
  io.open(old_path, "wb"):close()
  old.save_result(save_result_value(1, 1), true)
  cleanup()
  assert_true(printed_since(old, 0):find("save unconfirmed at cleanup: " .. old_path, 1, true))
  assert_equal(#oldS.buffers[1].pending_saves, 0)
  local c = load_strata(); finish_startup(c)
  local S = local_value("S")
  load_buffer(1, "/tmp/new.wav"); state_report(c, 1, 1, 4)
  S.lib.samples.set(1, "key", 62); assert_true(save_buffer(1))
  local new_path = S.buffers[1].pending_saves[1].path
  local copies = {}
  S.lib.samples.store_file = function(path, record) copies[path] = record.key end
  callback(16); c.polls.fire("bufferSaveResult", 16)
  assert_equal(#S.buffers[1].pending_saves, 1); assert_equal(copies[new_path], nil)
  c.save_result(16)
  assert_equal(copies[new_path], 62); assert_equal(copies[old_path], nil)
end)

test("a save says saved only once the engine reports the file written (#127)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  state_report(context, 2, 0, 4)   -- buffer 2 holds 4 s
  local printed = #context.printed
  assert_equal(save_buffer(2), true, "save_buffer says it sent the save")
  local path = context.calls_named("saveBufferRequest")[1].args[2]
  local text = printed_since(context, printed)
  assert_true(text:find("buffer 2 saving to " .. path, 1, true), "the console says the save is under way: " .. text)
  assert_true(not text:find("saved", 1, true), "and never that it is saved before the engine says so")
  -- the engine wrote it
  printed = #context.printed
  context.save_result(save_result_value(2, 1)); next_frame(context)
  assert_true(printed_since(context, printed):find("buffer 2 saved to " .. path, 1, true), "then that it is saved")
  assert_equal(buffer_hint(context), "saved buf 2", "and the BUFFER page confirms it")
  assert_screen_layout(context, "BUFFER page saved flash")
  -- the engine could not write the next one (a full disk, a folder it cannot make)
  context.clock.run_for(2)
  save_buffer(2)
  local failed_path = context.calls_named("saveBufferRequest")[2].args[2]
  printed = #context.printed
  context.save_result(save_result_value(2, 2, true)); next_frame(context)
  text = printed_since(context, printed)
  assert_true(text:find("buffer 2: cannot save " .. failed_path, 1, true), "the console says it failed: " .. text)
  assert_true(not text:find("saved to", 1, true), "never that it saved")
  assert_equal(local_value("S").lib.ui_flash.text("header"), "buf 2 save failed", "the header says the save failed (#878)")
  assert_screen_layout(context, "BUFFER page save failed flash")
  context.clock.run_for(2); next_frame(context)
  assert_equal(buffer_hint(context), buffer_record_hints(), "briefly: then the page's own hints")
  -- an empty slot sends nothing, so it takes no save number
  assert_equal(save_buffer(3), false, "an empty slot is not saved")
  state_report(context, 3, 0, 2); save_buffer(3)
  context.save_result(save_result_value(3, 1)); next_frame(context)
  assert_equal(buffer_hint(context), "saved buf 3", "the slot's first save sent is its save 1")
end)

test("a late, duplicate or bad save report never corrects a newer save", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  state_report(context, 5, 0, 3)   -- buffer 5 holds 3 s
  save_buffer(5); save_buffer(5)            -- save 2 sent before save 1's report
  context.save_result(save_result_value(5, 2)); next_frame(context)
  assert_equal(buffer_hint(context), "saved buf 5", "the newest save is confirmed")
  local printed = #context.printed
  context.save_result(save_result_value(5, 1, true)); next_frame(context)
  assert_equal(buffer_hint(context), "saved buf 5", "an older save's late failure leaves the newer save's flash")
  assert_equal(local_value("S").lib.ui_flash.text("header"), nil, "and raises no failure in the header (#878)")
  assert_true(printed_since(context, printed):find("buffer 5: cannot save", 1, true),
    "the console still names the older file")
  -- the other order: the older save's late success never confirms a newer save still writing
  save_buffer(5); save_buffer(5)            -- saves 3 and 4
  context.clock.run_for(2); next_frame(context)
  context.save_result(save_result_value(5, 3)); next_frame(context)
  assert_equal(buffer_hint(context), buffer_record_hints(), "save 3's success says nothing of save 4")
  context.save_result(save_result_value(5, 4, true)); next_frame(context)
  assert_equal(local_value("S").lib.ui_flash.text("header"), "buf 5 save failed", "save 4's own report shows")
  -- repeats, saves never sent, another slot's numbers and bad values do nothing
  context.clock.run_for(2); next_frame(context)
  printed = #context.printed
  for _, value in ipairs({ save_result_value(5, 4, true), save_result_value(5, 4), save_result_value(5, 3),
    save_result_value(5, 9), save_result_value(6, 1), 0, 0 / 0, math.huge, -math.huge, -1, 41.5 }) do
    local ok, message = pcall(context.polls.fire, "bufferSaveResult", value)
    assert_true(ok, "report " .. tostring(value) .. " raises no error: " .. tostring(message))
    next_frame(context)
    assert_equal(buffer_hint(context), buffer_record_hints(), "report " .. tostring(value) .. " flashes nothing")
    assert_equal(local_value("S").lib.ui_flash.text("header"), nil, "report " .. tostring(value) .. ": nor the header")
  end
  assert_equal(printed_since(context, printed), "", "and prints nothing")
  assert_equal(rawget(local_value("buffers"), 0), nil); assert_equal(rawget(local_value("buffers"), 9), nil)
  -- a load, clear or recording in the slot leaves a save in flight alone:
  -- its report is about the file it writes
  save_buffer(5); clear_buffer(5)
  context.save_result(save_result_value(5, 5)); next_frame(context)
  assert_equal(buffer_hint(context), "saved buf 5", "the save sent before the clear is still confirmed")
end)

test("explicit save writes a timestamped file; cleanup/init persist buffer paths", function()
  local context = load_strata({ data_subdir = "buf" }); finish_startup(context)  -- init's start-up coroutine
  state_report(context, 2, 0, 4)  -- buffer 2 holds 4 s (save needs the engine's seconds)
  params:set("buf2_save", 1)
  local call = context.calls_named("saveBufferRequest")[1]
  assert_equal(call.args[1], 1); assert_true(call.args[2]:match("strata/%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%-buf2%.wav$"))
  params:set("buf1_file", context.audio_dir .. "one.wav"); io.open(context.audio_dir .. "one.wav", "w"):close()
  params:set("buf4_record", 1); wake_buffer_clock(context, 4)
  state_report(context, 4, 0, 4)  -- the engine reports the take
  assert_equal(local_value("buffers")[4].path, context.audio_dir .. "strata/scratch/buf4.wav")
  assert_equal(scratch_take_path(4), context.audio_dir .. "strata/scratch/buf4.wav")
  cleanup()
  local again = load_strata({ data_subdir = "buf" })
  local loads = again.calls_named("loadBuffer")
  assert_equal(loads[1].args[1], 0); assert_equal(loads[1].args[2], context.audio_dir .. "one.wav")
  assert_equal(#loads, 1, "scratch take not restored when its file is missing")
end)

test("buffers.data format, restored scratch takes and the SETUP count", function()
  local context = load_strata({ data_subdir = "buf_format" }); finish_startup(context)  -- init's start-up coroutine
  local function screen_has(text)
    for _, entry in ipairs(context.screen.texts) do
      if entry.text == text then return true end
    end
    return false
  end
  show_page("SETUP"); enc(2, 20); redraw()  -- the status lines are below the fields
  assert_true(screen_has("buffers: 0 restored"), "nothing restored without a file")
  local loaded_file = context.audio_dir .. "loop.wav"
  io.open(loaded_file, "w"):close()
  load_buffer(3, loaded_file)
  record_buffer(5); wake_buffer_clock(context, 5)
  state_report(context, 5, 0, 4)        -- the engine reports the take
  -- the engine wrote the take
  util.make_dir(context.audio_dir .. "strata/scratch/")
  io.open(scratch_take_path(5), "w"):close()
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.version, 3, "format version")
  for slot = 1, 8 do
    local expected = ({ [3] = loaded_file, [5] = scratch_take_path(5) })[slot] or ""
    assert_equal(saved.paths[slot], expected, "slot " .. slot .. " path")
  end

  context = load_strata({ data_subdir = "buf_format" })
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 2, "both existing files restored")
  assert_equal(loads[1].args[1], 2); assert_equal(loads[1].args[2], loaded_file)
  assert_equal(loads[2].args[1], 4); assert_equal(loads[2].args[2], scratch_take_path(5))
  local buffers = local_value("buffers")
  assert_equal(buffers[3].name, "loop.wav"); assert_equal(buffers[3].path, loaded_file)
  assert_equal(buffers[5].name, "take 5", "a restored scratch take keeps its take name")
  assert_equal(buffers[5].path, scratch_take_path(5))
  assert_equal(params:get("buf3_file"), loaded_file, "a restored slot's file param shows its path")
  assert_equal(params:get("buf5_file"), scratch_take_path(5), "a restored take's file param shows the take")
  assert_equal(params:get("buf1_file"), _path.audio, "a slot with nothing restored stays at its starting folder")
  assert_equal(local_value("buffers_restored"), 0, "restored once the engine reports audio")
  state_report(context, 3, 1, 2); state_report(context, 5, 1, 4)
  assert_equal(local_value("buffers_restored"), 2)
  show_page("SETUP"); enc(2, 20); redraw()  -- the status lines are below the fields
  assert_true(screen_has("buffers: 2 restored"), "SETUP shows the restored count")
  -- a slot whose file has gone is skipped and reported, and stays empty
  os.remove(loaded_file)
  cleanup()
  context = load_strata({ data_subdir = "buf_format" })
  assert_equal(#context.calls_named("loadBuffer"), 1, "missing file not loaded")
  assert_equal(local_value("buffers")[3].name, "empty")
  assert_true(table.concat(context.printed, "\n"):find(loaded_file, 1, true), "missing file reported")
  assert_equal(local_value("buffers_restored"), 0, "nothing confirmed by the engine yet")
  state_report(context, 5, 1, 3)        -- buffer 5's take
  assert_equal(local_value("buffers_restored"), 1)
end)

test("a buffer cleared before exit is saved empty and not restored", function()
  local context = load_strata({ data_subdir = "buf_cleared" })
  local kept_file, cleared_file = context.audio_dir .. "kept.wav", context.audio_dir .. "cleared.wav"
  io.open(kept_file, "w"):close(); io.open(cleared_file, "w"):close()
  load_buffer(2, kept_file); load_buffer(6, cleared_file)
  cleanup()
  context = load_strata({ data_subdir = "buf_cleared" })
  assert_equal(#context.calls_named("loadBuffer"), 2, "both files restored")
  clear_buffer(6)
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[6], "", "the cleared slot is saved as an empty path")
  assert_equal(saved.paths[2], kept_file, "the other slot keeps its file")
  context = load_strata({ data_subdir = "buf_cleared" })
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "only the kept slot is restored")
  assert_equal(loads[1].args[1], 1); assert_equal(loads[1].args[2], kept_file)
  local buffers = local_value("buffers")
  assert_equal(buffers[6].name, "empty", "the cleared slot starts empty")
  assert_equal(buffers[6].path, nil, "the cleared slot has no path")
end)

test("restores count engine-confirmed slots; missing remembered files are kept across restarts", function()
  local subdir = "buf_missing"
  local context = load_strata({ data_subdir = subdir })
  local function screen_has(text)
    for _, entry in ipairs(context.screen.texts) do
      if entry.text == text then return true end
    end
    return false
  end
  local present = context.audio_dir .. "here.wav"
  local unreadable = context.audio_dir .. "bad.wav"
  local away = context.audio_dir .. "drive/away.wav"   -- on a drive that is unmounted later
  util.make_dir(context.audio_dir .. "drive/")
  for _, path in ipairs({ present, unreadable, away }) do io.open(path, "w"):close() end
  load_buffer(1, present); load_buffer(2, unreadable); load_buffer(3, away)
  cleanup()
  os.remove(away)

  context = load_strata({ data_subdir = subdir })
  local buffers = local_value("buffers")
  assert_equal(#context.calls_named("loadBuffer"), 2, "the two files present are loaded")
  assert_equal(buffers[3].name, "empty", "the missing file's slot stays empty")
  assert_true(not buffers[3].loaded)
  assert_true(table.concat(context.printed, "\n"):find(away, 1, true), "the console names the missing file")
  assert_equal(local_value("buffers_restored"), 0, "nothing restored until the engine reports audio")
  show_page("SETUP"); enc(2, 20); redraw()  -- the status lines are below the fields
  assert_true(screen_has("buffers: 0 ok, 1 missing"), "SETUP shows the missing file")
  state_report(context, 1, 1, 3)          -- buffer 1 holds 3 s
  state_report(context, 1, 1, 3)          -- the periodic poll repeats it
  assert_equal(local_value("buffers_restored"), 1, "a confirmed slot counts once")
  context.set_time(5); state_report(context, 2, 1, 0)   -- buffer 2: the engine could not read it
  assert_equal(local_value("buffers_restored"), 1, "a slot without audio does not count")
  assert_true(not buffers[2].loaded, "and is not loaded")
  show_page("SETUP"); enc(2, 20); redraw()  -- the status lines are below the fields
  assert_true(screen_has("buffers: 1 ok, 1 missing"), "SETUP count after the reports")
  assert_screen_layout(context, "SETUP with missing buffers")

  -- the missing path survives the next exit, so the sample comes back once
  -- its drive is mounted again
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[1], present); assert_equal(saved.paths[2], unreadable)
  assert_equal(saved.paths[3], away, "the missing file's path is kept")
  io.open(away, "w"):close()
  context = load_strata({ data_subdir = subdir })
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 3, "the file is back: restored")
  assert_equal(loads[3].args[1], 2); assert_equal(loads[3].args[2], away)
  state_report(context, 1, 1, 3); state_report(context, 3, 1, 1)
  assert_equal(local_value("buffers_restored"), 2)
  show_page("SETUP"); enc(2, 20); redraw()  -- the status lines are below the fields
  assert_true(screen_has("buffers: 2 restored"), "no missing files: the plain count")
  -- a slot cleared after a missing restore forgets the path
  cleanup(); os.remove(away)
  context = load_strata({ data_subdir = subdir })
  clear_buffer(3)
  cleanup()
  saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[3], "", "cleared: the missing path is forgotten")

  -- an earlier blocked auto-save does not outlive the next load
  local _, set_blocked = find_upvalue("buffer_autosave_blocked")
  set_blocked(true)
  load_buffers_from_disk()
  assert_equal(local_value("buffer_autosave_blocked"), false, "reset at the top of load_buffers_from_disk")
  set_blocked(true)
  os.remove(context.data_dir .. "strata/buffers.data")
  load_buffers_from_disk()
  assert_equal(local_value("buffer_autosave_blocked"), false, "reset even when there is no file")
end)

-- #480: list a new file's folder once for PARAMETERS' E3. Clearing or
-- recording shows the audio folder without listing it.
test("the file param lists a loaded file's folder only, never one the shell reads (#480)", function()
  local context = load_strata(); finish_startup(context)
  local folder = context.audio_dir .. "kit/"
  local odd = context.audio_dir .. "kit $5/"
  util.make_dir(folder)
  util.make_dir(context.audio_dir .. "kit5/")
  assert(os.rename(context.audio_dir .. "kit5", odd:sub(1, -2)))
  for _, path in ipairs({ folder .. "a.wav", folder .. "b.wav", odd .. "c.wav" }) do io.open(path, "w"):close() end
  local listed = {}
  local files = local_value("S").lib.files
  local list_folder = files.list_folder
  files.list_folder = function(directory)
    table.insert(listed, directory)
    return list_folder(directory)
  end
  local ok, problem = pcall(function()
    load_buffer(1, folder .. "a.wav")
    assert_equal(table.concat(listed, " "), folder, "a loaded file's folder, once")
    assert_equal(params:lookup_param("buf1_file").dirpos, 1, "PARAMETERS' E3 steps from it")
    load_buffer(1, folder .. "a.wav", 0)
    assert_equal(#listed, 1, "the same file again lists nothing")
    clear_buffer(1)
    assert_equal(#listed, 1, "a clear lists nothing")
    assert_equal(params:get("buf1_file"), _path.audio, "it shows the audio folder")
    assert_equal(params:lookup_param("buf1_file").dir, _path.audio, "where PARAMETERS' file selector opens")
    record_buffer(2)
    assert_equal(#listed, 1, "a take lists nothing")
    load_buffer(3, odd .. "c.wav")
    assert_equal(#listed, 1, "a folder the shell would read is not listed")
    assert_equal(params:get("buf3_file"), _path.audio, "nor does it enter the param (#559)")
  end)
  files.list_folder = list_folder
  assert_true(ok, tostring(problem))
end)

-- #559: a folder the shell reads inside double quotes ($, `, \ or ") never
-- enters norns' file param: PARAMETERS' file selector opens in the param's
-- dir (fs.pushd, then util.scandir with the folder between double quotes),
-- and a PSET saves its path for a later read's File:set to list. The param
-- shows the slot as an empty one (the audio folder); the slot's file lives
-- in Strata's state and buffers.data, which restores it
test("a folder name with shell syntax never enters the buffer's file param (#559)", function()
  local subdir = "shell_folder_" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local odd = context.audio_dir .. "kit $5/"
  util.make_dir(context.audio_dir)
  util.make_dir(context.audio_dir .. "kit5/")
  assert(os.rename(context.audio_dir .. "kit5", odd:sub(1, -2)))
  io.open(odd .. "c.wav", "w"):close()
  load_buffer(3, odd .. "c.wav")
  assert_equal(local_value("buffers")[3].path, odd .. "c.wav", "the slot holds the file")
  local param = params:lookup_param("buf3_file")
  for _, field in ipairs({ "path", "dir" }) do
    assert_true(not tostring(param[field]):find("kit $5", 1, true), field .. " holds no part of the folder")
  end
  assert_equal(params:get("buf3_file"), _path.audio, "the param shows an empty slot's value")
  -- PARAMETERS > buffer 3 file, K3: fs.enter(_path.dust), then fs.pushd(dir)
  local fileselect = require("fileselect")
  fileselect.enter(_path.data, function() end)
  if param.dir then fileselect.pushd(param.dir) end
  for _, name in ipairs(fileselect.last.list or {}) do
    assert_true(name ~= "c.wav", "the selector lists nothing from the folder")
  end
  fileselect.close()
  -- a PSET holds no part of it
  local pset = context.data_dir .. "shell-559.pset"
  params:write(pset)
  local file = assert(io.open(pset, "r")); local text = file:read("*a"); file:close()
  assert_true(not text:find("kit $5", 1, true), "the PSET holds no part of the folder")
  -- buffers.data keeps the file, and a restart restores it
  cleanup()
  context = load_strata({ data_subdir = subdir })
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1); assert_equal(loads[1].args[1], 2); assert_equal(loads[1].args[2], odd .. "c.wav")
  assert_equal(params:get("buf3_file"), _path.audio, "restored without entering the param")
end)

-- #524: a PSET read sets each file param, and norns' File:set runs the
-- action (a load) only for a path that changed (ParamSet:read never bangs),
-- so a slot whose file the PSET names again is not reloaded; one the PSET
-- names a different file for is
test("a PSET round trip reloads no slot whose file is unchanged (#524)", function()
  local context = load_strata(); finish_startup(context)
  local num_buffers = local_value("NUM_BUFFERS")
  for slot = 1, num_buffers do
    load_buffer(slot, "/tmp/f" .. slot .. ".wav"); state_report(context, slot, 1, 4)
  end
  local path = context.data_dir .. "buffers-524.pset"
  params:write(path)
  context.clear_engine_calls()
  params:read(path)
  assert_equal(#context.calls_named("loadBuffer"), 0, "every slot already holds the PSET's file")
  clear_buffer(4)
  context.clear_engine_calls()
  params:read(path)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "only the cleared slot loads"); assert_equal(loads[1].args[2], "/tmp/f4.wav")
end)

-- #404 (5): a load into a slot whose remembered file was missing forgets
-- that file, which SETUP counted as missing
test("a load into a missing slot lowers SETUP's missing count", function()
  local subdir = "load_missing_" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local away = context.audio_dir .. "away.wav"
  util.make_dir(context.audio_dir)
  io.open(away, "w"):close()
  load_buffer(3, away)
  cleanup()
  os.remove(away)
  context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local function screen_has(text)
    show_page("SETUP"); enc(2, 20); redraw()  -- the status lines are below the fields
    for _, entry in ipairs(context.screen.texts) do
      if entry.text == text then return true end
    end
    return false
  end
  assert_true(screen_has("buffers: 0 ok, 1 missing"), "the missing file is counted")
  load_buffer(3, "/tmp/other.wav")
  assert_equal(local_value("buffers")[3].missing_path, nil)
  assert_true(screen_has("buffers: 0 restored"), "a load in its slot forgets it")
end)

-- #404 (8): a failed load's undo shows on the grid's buffer page as on the
-- screen
test("a failed load redraws the grid", function()
  local context = load_strata(); finish_startup(context)
  load_buffer(1, "/tmp/a.wav"); state_report(context, 1, 1, 8)
  load_buffer(1, "/tmp/bad.wav")
  local grid_redraws = 0
  local original_grid = grid_redraw
  grid_redraw = function(...) grid_redraws = grid_redraws + 1; return original_grid(...) end
  local ok, problem = pcall(function() context.polls.fire("bufferLoadFailed", load_failed_value(1, 2)) end)
  grid_redraw = original_grid
  assert_true(ok, tostring(problem))
  assert_equal(local_value("buffers")[1].name, "a.wav")
  assert_true(grid_redraws >= 1, "the grid is redrawn")
end)

test("a buffers file that fails to load does not stop init and survives cleanup", function()
  local bad_files = {
    { name = "wrong version", content = tabutil_text({ version = 99, paths = {} }) },
    { name = "raises on load", content = 'error("corrupt buffers file")' },
    { name = "not a table", content = "return 42" },
    { name = "paths not a table", content = tabutil_text({ version = 2, paths = "x" }) },
  }
  for index, bad in ipairs(bad_files) do
    local subdir = "buf_survive_" .. index
    local data_dir = data_root .. subdir .. "/strata/"
    os.execute("mkdir -p '" .. data_dir .. "'")
    local file = assert(io.open(data_dir .. "buffers.data", "w"))
    file:write(bad.content)
    file:close()

    local context = load_strata({ data_subdir = subdir })  -- init's load fails
    assert_equal(#context.calls_named("loadBuffer"), 0, bad.name .. ": nothing loaded")
    assert_equal(local_value("buffers_restored"), 0, bad.name .. ": nothing restored")
    local recorded = context.audio_dir .. "new.wav"
    io.open(recorded, "w"):close()
    load_buffer(2, recorded)  -- new work after the failed load
    cleanup()
    local backup = io.open(data_dir .. "buffers.data.bak", "r")
    assert_true(backup ~= nil, bad.name .. ": original kept as buffers.data.bak")
    assert_equal(backup:read("*a"), bad.content, bad.name .. ": backup content unchanged")
    backup:close()
    context = load_strata({ data_subdir = subdir })
    assert_equal(context.calls_named("loadBuffer")[1].args[2], recorded, bad.name .. ": new work saved on exit")
  end

  -- if the file cannot be moved aside, cleanup must not overwrite it
  local data_dir = data_root .. "buf_survive_blocked/strata/"
  -- every backup name is taken (by a folder): the file cannot be moved aside
  os.execute("mkdir -p '" .. data_dir .. "buffers.data.bak'")
  for number = 2, 9 do os.execute("mkdir -p '" .. data_dir .. "buffers.data.bak." .. number .. "'") end
  local file = assert(io.open(data_dir .. "buffers.data", "w"))
  file:write(bad_files[1].content)
  file:close()
  load_strata({ data_subdir = "buf_survive_blocked" })
  cleanup()
  file = assert(io.open(data_dir .. "buffers.data", "r"))
  assert_equal(file:read("*a"), bad_files[1].content, "unmovable bad file not overwritten by cleanup")
  file:close()
end)

-- #72: a start that failed before init restored the buffers must not let
-- cleanup overwrite buffers.data with the empty in-memory paths
test("cleanup leaves buffers.data alone when init never loaded it (#72)", function()
  local saved_path = "/saved/by/an/earlier/session.wav"
  local sentinel = tabutil_text({ version = 2, paths = { saved_path } })
  local started
  local function write_sentinel(context)
    started = context
    os.execute("mkdir -p '" .. context.data_dir .. "strata/'")
    local file = assert(io.open(context.data_dir .. "strata/buffers.data", "w"))
    file:write(sentinel)
    file:close()
  end
  local function buffers_file_text()
    local file = assert(io.open(started.data_dir .. "strata/buffers.data", "r"))
    local text = file:read("*a")
    file:close()
    return text
  end

  local before_loads, count = h.patched_script("%-%- Load saved scenes from disk",
    'error("simulated init failure before the loads")')
  assert_equal(count, 1, "init's scenes load found")
  before_loads.before_load = write_sentinel
  local between_loads
  between_loads, count = h.patched_script("%-%- Reload the buffers remembered on exit[^\n]*",
    'error("simulated init failure between the loads")')
  assert_equal(count, 1, "init's buffers load found")
  between_loads.before_load = write_sentinel
  local failed_starts = {
    { name = "init never ran", options = { before_load = write_sentinel,
      before_init = function() error("simulated failure before init") end } },
    { name = "init failed before the loads", options = before_loads },
    { name = "init failed after the scenes load", options = between_loads },
  }
  for _, start in ipairs(failed_starts) do
    local ok, load_error = pcall(load_strata, start.options)
    assert_true(not ok and tostring(load_error):find("simulated", 1, true), start.name .. ": the start failed")
    local cleaned, cleanup_error = pcall(cleanup)
    assert_equal(buffers_file_text(), sentinel, start.name .. ": buffers.data unchanged by cleanup")
    assert_true(cleaned, start.name .. ": cleanup runs after a failed start: " .. tostring(cleanup_error))
  end

  -- a start that loaded the file still saves on exit
  local context = load_strata({ before_load = write_sentinel })
  local recorded = context.audio_dir .. "new.wav"
  io.open(recorded, "w"):close()
  load_buffer(2, recorded)
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[1], saved_path, "the missing file's path is kept")
  assert_equal(saved.paths[2], recorded, "after a full start cleanup saves the buffer paths")
end)

test("the same file loads again after a record or clear, from the BUFFER page and PARAMS", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  params:set("v1_source", 2)  -- voice 1 reads buffer 1
  context.clear_engine_calls()
  local function loads() return #context.calls_named("loadBuffer") end
  -- K2 opens a new browser each time, which picks the file and closes
  local function pick_on_page(path)
    context.fileselect.last = nil
    tap(2); assert_true(context.fileselect.last ~= nil, "K2 opens a new browser")
    context.fileselect.close(path)
  end
  pick_on_page("/tmp/foo.wav")
  assert_equal(loads(), 1, "the BUFFER page loads the picked file")
  assert_equal(params:get("buf1_file"), "/tmp/foo.wav", "and the file param shows it")
  clear_buffer(1)
  assert_equal(params:get("buf1_file"), _path.audio, "clear resets the file param to its starting folder")
  assert_equal(loads(), 1, "the reset is silent (loads nothing)")
  pick_on_page("/tmp/foo.wav")
  assert_equal(loads(), 2, "the same file loads again after a clear (BUFFER page)")
  record_buffer(1)
  assert_equal(params:get("buf1_file"), _path.audio, "a recording resets the file param")
  assert_equal(loads(), 2, "silently")
  params:set("buf1_file", "/tmp/foo.wav")
  assert_equal(loads(), 3, "the same file loads again after a recording (PARAMS)")
  assert_true(not local_value("buffers")[1].recording, "the load ended the recording")
  pick_on_page("/tmp/foo.wav")
  assert_equal(loads(), 4, "picking the loaded file again on the BUFFER page reloads it")
  assert_equal(context.calls_named("loadBuffer")[4].args[1], 0); assert_equal(context.calls_named("loadBuffer")[4].args[2], "/tmp/foo.wav")
end)

test("bufferState poll redraws the screen and the grid's buffer page", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local device = context.grid.plug(1, 16, 16)
  local S = local_value("S")
  S.lib.grid_core.set_page(1, S.constants.GRID_PAGES.sources)  -- accepted with no record (3.8, ruling 55)
  load_buffer(3, "/tmp/a.wav")
  local refreshes = device.refresh_count
  context.screen.texts = {}
  state_report(context, 3, 1, 12.5)
  next_frame(context)
  local found = false
  for _, entry in ipairs(context.screen.texts) do if entry.text == "12.5s" then found = true end end
  assert_true(found, "poll redraws the BUFFER page with the new seconds on the next frame")
  assert_true(device.refresh_count > refreshes, "grid page 4 redrawn")
end)

test("bufferState poll ignores NaN, infinities and out-of-range slots", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local buffers = local_value("buffers")
  state_report(context, 4, 0, 4)   -- slot 4 holds 4 s
  local before = deep_copy(buffers)
  -- The capacity cell (8) can never name load 1, under either sign.
  local invalid_capacity = (9 + 8) * 1000 + 1
  for _, value in ipairs({ 0 / 0, math.huge, -math.huge, -invalid_capacity, context.polls.buffer_state_value(9, 0, 0) }) do
    local ok, message = pcall(context.polls.fire, "bufferState", value)
    assert_true(ok, "poll value " .. tostring(value) .. " raises no error: " .. tostring(message))
    for slot = 1, 8 do
      assert_equal(buffers[slot].seconds, before[slot].seconds, "poll value " .. tostring(value) .. ", slot " .. slot .. " seconds")
    end
    assert_equal(rawget(buffers, 0), nil, "no slot 0 after " .. tostring(value))
    assert_equal(rawget(buffers, 9), nil, "no slot 9 after " .. tostring(value))
  end
  redraw(); assert_screen_layout(context, "BUFFER page after bad poll values")
end)

-- #578: every bufferState report names the slot's load it was sent after
-- (the loadBuffer commands the engine had received for the slot, counted
-- from 1 as load_buffer counts them, modulo 7), so a report the engine sent
-- before it had Lua's newest load is never taken for that load's.
-- report(slot, load_number, seconds) is state_report on the test's context
local function buffer_reporter(context)
  return function(slot, load_number, seconds) state_report(context, slot, load_number, seconds) end
end

test("two quick loads into one slot never show the first load's length or status (#578)", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local report = buffer_reporter(context)
  -- an empty slot: the second load is sent before the first one's reports arrive
  load_buffer(2, "/tmp/first.wav"); load_buffer(2, "/tmp/second.wav")
  report(2, 1, 0)                       -- the first load took effect (0 s)
  report(2, 1, 5)                       -- and was read before the engine had the second
  assert_equal(S.lib.buffers.status(2), "loading", "the second load still awaits the engine")
  assert_equal(buffers[2].name, "second.wav")
  assert_equal(buffers[2].seconds, 0, "the first load's length is never shown")
  report(2, 2, 0)                       -- the second load takes effect
  assert_equal(S.lib.buffers.status(2), "loading", "0 s inside the settle time")
  report(2, 2, 8)
  assert_equal(S.lib.buffers.status(2), "loaded", "the second load's own report settles it")
  assert_equal(buffers[2].seconds, 8); assert_equal(buffers[2].name, "second.wav")
  -- over audio, the same
  load_buffer(2, "/tmp/third.wav"); load_buffer(2, "/tmp/fourth.wav")
  report(2, 3, 0); report(2, 3, 6)
  assert_equal(S.lib.buffers.status(2), "loading", "the third load's reports settle nothing")
  assert_equal(buffers[2].seconds, 8, "the slot shows what it last held until the newest load's report")
  report(2, 4, 0); report(2, 4, 7)
  assert_equal(S.lib.buffers.status(2), "loaded"); assert_equal(buffers[2].seconds, 7)
  assert_equal(buffers[2].name, "fourth.wav")
end)

test("a report between two loads settles the first; a clear's or a recording's carries the slot's load (#578)", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local report = buffer_reporter(context)
  -- a periodic report the engine sent after the first load, before the second
  load_buffer(3, "/tmp/a.wav")
  report(3, 1, 0)                       -- periodic: the first load is reading
  assert_equal(S.lib.buffers.status(3), "loading")
  load_buffer(3, "/tmp/b.wav")
  report(3, 1, 5)                       -- the first load read, before the engine had the second
  assert_equal(S.lib.buffers.status(3), "loading", "the first load's length settles nothing now")
  assert_equal(buffers[3].seconds, 0)
  report(3, 2, 0); report(3, 2, 8)
  assert_equal(S.lib.buffers.status(3), "loaded"); assert_equal(buffers[3].seconds, 8)
  -- a clear between two loads: its report carries the load before it
  load_buffer(3, "/tmp/c.wav"); clear_buffer(3); load_buffer(3, "/tmp/d.wav")
  report(3, 3, 0)                       -- the third load took effect
  report(3, 3, 0)                       -- the clear, sent after it
  report(3, 3, 6)                       -- whatever the engine sent before it had the fourth load names the third
  assert_equal(S.lib.buffers.status(3), "loading"); assert_equal(buffers[3].name, "d.wav")
  report(3, 4, 0); report(3, 4, 9)
  assert_equal(S.lib.buffers.status(3), "loaded"); assert_equal(buffers[3].seconds, 9)
  -- a recording after a load: its reports carry that load's number, so they settle the take
  load_buffer(4, "/tmp/e.wav")
  report(4, 1, 0); report(4, 1, 3)
  assert_equal(S.lib.buffers.status(4), "loaded")
  params:set("record_duration", 2)
  record_buffer(4); wake_buffer_clock(context, 4)
  assert_equal(S.lib.buffers.status(4), "finishing")
  report(4, 1, 2)                       -- the take's length
  assert_equal(S.lib.buffers.status(4), "loaded", "the take settles")
  assert_equal(buffers[4].name, "take 4"); assert_equal(buffers[4].seconds, 2)
  -- and a clear after a load: its 0 s is the slot's, not an older load's
  clear_buffer(4); report(4, 1, 0)
  record_buffer(4); wake_buffer_clock(context, 4)
  context.set_time(util.time() + 2); report(4, 1, 0)
  assert_equal(S.lib.buffers.status(4), "empty", "a take that captured nothing settles empty")
end)

test("a failed load among two quick loads leaves the other one's reports in charge (#578)", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local report = buffer_reporter(context)
  -- the first load fails: the second's reports settle it
  load_buffer(5, "/tmp/bad.wav"); load_buffer(5, "/tmp/good.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(5, 1))
  assert_equal(buffers[5].name, "good.wav", "the later load stays")
  report(5, 2, 0); report(5, 2, 4)
  assert_equal(S.lib.buffers.status(5), "loaded"); assert_equal(buffers[5].seconds, 4)
  -- the second fails: the first one's reports sent before the engine had it settle nothing,
  -- the failure puts the first back, and the next report (which names the failed load:
  -- the engine counted it) settles it
  load_buffer(6, "/tmp/first.wav"); load_buffer(6, "/tmp/broken.wav")
  report(6, 1, 0); report(6, 1, 5)
  assert_equal(S.lib.buffers.status(6), "loading"); assert_equal(buffers[6].name, "broken.wav")
  assert_equal(buffers[6].seconds, 0, "the first load's length waits")
  context.polls.fire("bufferLoadFailed", load_failed_value(6, 2))
  assert_equal(buffers[6].name, "first.wav", "the first load is back")
  assert_equal(S.lib.buffers.status(6), "loading", "still awaiting a report the engine sent after the failed load")
  report(6, 2, 5)                       -- the periodic report after the failure
  assert_equal(S.lib.buffers.status(6), "loaded"); assert_equal(buffers[6].seconds, 5)
  assert_equal(buffers[6].name, "first.wav"); assert_equal(buffers[6].path, "/tmp/first.wav")
end)

test("the slot length report names no load (#578)", function()
  h.write_performance_active({tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60})
  local context = load_strata(); h.finish_startup(context)
  local S = local_value("S")
  load_buffer(1, "/tmp/a.wav"); load_buffer(1, "/tmp/b.wav")
  -- the slots' length (index numBuffers) with load number 1, built from the
  -- stub's engine spec: the engine never sends it
  local spec = h.engine_spec
  local named = (1 * (spec.num_buffers + 1) + spec.num_buffers) * spec.buffer_state_stride + 60
  context.polls.fire("bufferState", named)
  assert_equal(S.performance.buffer_seconds, 300, "ignored")
  context.polls.fire("bufferState", context.polls.buffer_state_value(9, 0, 60))
  assert_equal(S.performance.buffer_seconds, 60, "the slots' length caps the tier's, whatever a slot's loads")
end)

test("a load number wraps at 7: an eighth load in flight acts as before #578, on the right slot and length", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local report = buffer_reporter(context)
  for load = 1, 8 do load_buffer(7, "/tmp/take" .. load .. ".wav") end
  -- the first load's length names load 1, as the eighth's would (8 % 7 = 1)
  report(7, 1, 0); report(7, 1, 5)
  assert_equal(S.lib.buffers.status(7), "loaded", "taken for the newest load's, as 3.3 took every report")
  assert_equal(buffers[7].seconds, 5, "the length reported")
  for slot = 1, 8 do
    if slot ~= 7 then assert_equal(buffers[slot].seconds, 0, "slot " .. slot .. " untouched") end
  end
end)

-- The #401 rule stays behind the number: a report of the old audio that does
-- name the newest load (the engine checking a file Lua did not expect it to
-- check, or a wrap) still settles nothing before the load's 0 s
test("a report of the old audio that names the newest load still waits for its 0 s (#401, #578)", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local report = buffer_reporter(context)
  load_buffer(1, "/tmp/a.wav"); report(1, 1, 10)
  assert_equal(S.lib.buffers.status(1), "loaded")
  load_buffer(1, "/tmp/b.wav")
  report(1, 2, 10)                      -- the old audio, sent after the engine had load 2
  assert_equal(S.lib.buffers.status(1), "loading", "the old length settles nothing")
  report(1, 2, 0)                       -- load 2 takes effect
  report(1, 2, 12)
  assert_equal(S.lib.buffers.status(1), "loaded"); assert_equal(buffers[1].seconds, 12)
end)

-- A float32 rounded to nearest, as matron receives every poll value (no
-- ties arise for the hundredths below: 256 * k / 100 is never n + 0.5)
local function float32(value)
  if value == 0 then return 0 end
  local magnitude = math.abs(value)
  local exponent = math.floor(math.log(magnitude) / math.log(2))
  if 2 ^ exponent > magnitude then exponent = exponent - 1 elseif 2 ^ (exponent + 1) <= magnitude then exponent = exponent + 1 end
  local ulp = 2 ^ (exponent - 23)
  return math.floor(value / ulp + 0.5) * ulp
end

-- The one test that pins the layout with literal values (the engine check
-- pins the same): every other test builds its values with the helper
test("the bufferState layout, pinned: a value keeps its slot, load number and hundredths in a 32-bit float (#578)", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  -- the layout, as literals the engine check pins too: (load % 7 * 9 + slot index) * 1000 + seconds
  assert_equal(context.polls.buffer_state_value(7, 1, 0.5), 15000.5, "slot 7, load 1")
  assert_equal(context.polls.buffer_state_value(7, 9, 0), 24000, "load 9 is 2 of 7")
  assert_equal(context.polls.buffer_state_value(9, 0, 16), 8016, "the slots' length")
  assert_equal(context.polls.buffer_state_value(8, 6, 300), 61300, "the largest value")
  load_buffer(7, "/tmp/a.wav")
  context.polls.fire("bufferState", float32(15000.5))
  assert_equal(S.lib.buffers.status(7), "loaded"); assert_equal(buffers[7].seconds, 0.5)
  -- slot 8 after six loads (number 6): the largest values; every hundredth to 300 s comes back exactly
  for _ = 1, 6 do load_buffer(8, "/tmp/b.wav") end
  local wrong = nil
  for hundredths = 0, 30000 do
    local seconds = hundredths / 100
    context.polls.fire("bufferState", float32(61000 + seconds))
    if buffers[8].seconds ~= seconds and not wrong then wrong = seconds .. " s read as " .. tostring(buffers[8].seconds) end
  end
  assert_equal(wrong, nil, "every hundredth survives the float")
  assert_true(math.abs(float32(61299.99) - 61299.99) < 0.002, "the top value is within 0.002 s")
end)

test("a restored 300 s file on a 60 s tier shows 60 s", function()
  local high_60 = { tier = "high", buffer_seconds = 60, max_grains = 128, history_seconds = 60, reason = "high: setting" }
  h.write_performance_active(high_60)
  local context = load_strata({ data_subdir = "buf_long_restore" }); finish_startup(context)
  local long_file = context.audio_dir .. "five-minutes.wav"
  io.open(long_file, "w"):close()
  load_buffer(2, long_file)
  cleanup()
  h.write_performance_active(high_60)
  context = load_strata({ data_subdir = "buf_long_restore" }); finish_startup(context)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "the remembered file is restored")
  assert_equal(loads[1].args[2], long_file)
  -- the engine reads at most its 60 s slot of the 300 s file
  state_report(context, 2, 1, 60)
  local buffer = local_value("buffers")[2]
  assert_true(buffer.loaded and buffer.name == "five-minutes.wav", "the restore is confirmed")
  assert_equal(buffer.seconds, 60, "it holds the slot's 60 s")
  assert_equal(local_value("buffers_restored"), 1)
  local_value("buffer_page").slot = 2
  show_page("BUFFER")
  assert_true(h.screen_shows(context, "1:00"), "BUFFER shows 1:00")
  assert_screen_layout(context, "BUFFER with a restored 60 s slot")
  context.clear_engine_calls()
  save_buffer(2)
  assert_equal(#context.calls_named("saveBufferRequest"), 1, "the 60 s slot saves")
end)


-- A file the engine checks in its routine (high tier, longer than 16 s at
-- 48 kHz) is checking until the engine reports the load's 0 s: the old
-- length's reports never settle it (#171). The engine names no load still
-- in its check, so its periodic reports name the load before (#983)
test("a long file's load waits for the engine's check before it settles", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 120, 48000}    -- 120 s
  context.audio.files["/tmp/short.wav"] = {2, 48000 * 10, 48000}    -- 10 s: checked at once
  context.audio.files["/tmp/hires.wav"] = {2, 96000 * 12, 96000}    -- 12 s at 96 kHz: 24 s of frames
  -- over a slot holding 8 s
  load_buffer(1, "/tmp/old.wav"); state_report(context, 1, 1, 8)
  assert_true(buffers[1].loaded); assert_equal(buffers[1].checking_from, nil, "a file with no info is not checked")
  load_buffer(1, "/tmp/long.wav")
  assert_equal(buffers[1].checking_from, 8, "checking, from the 8 s shown before")
  -- periodic reports of the old audio during the check name load 1 (#578,
  -- #983); one under load 2 is the check's rejection (its failure follows):
  -- the check rule holds it
  context.set_time(5); state_report(context, 1, 1, 8); state_report(context, 1, 2, 8)
  assert_equal(buffers[1].checking_from, 8, "the old length's reports do not end the check")
  assert_true(buffers[1].confirm_since ~= nil, "nor settle the load")
  state_report(context, 1, 2, 0)            -- the load takes effect: the slot is zeroed
  assert_equal(buffers[1].checking_from, nil, "the check is over")
  assert_true(buffers[1].confirm_since ~= nil, "the load waits for its read")
  state_report(context, 1, 2, 120)
  assert_true(buffers[1].loaded); assert_equal(buffers[1].confirm_since, nil, "settled on the new length")
  assert_equal(buffers[1].name, "long.wav")
  -- over an empty slot: the periodic 0 s during the check (load 0) never
  -- settles it empty; the load's own 0 s ends the check
  load_buffer(2, "/tmp/long.wav")
  assert_equal(buffers[2].checking_from, 0)
  context.set_time(10); state_report(context, 2, 0, 0)
  assert_equal(buffers[2].checking_from, 0, "the periodic 0 s does not end the check")
  state_report(context, 2, 1, 0)
  assert_equal(buffers[2].checking_from, nil, "the load's own 0 s does")
  assert_equal(buffers[2].settled_empty, false, "not settled empty while the engine reads it")
  state_report(context, 2, 1, 120)
  assert_equal(buffers[2].checking_from, nil); assert_true(buffers[2].loaded)
  -- a short file is applied at once, as before; a high-rate file by its frames
  load_buffer(3, "/tmp/short.wav"); assert_equal(buffers[3].checking_from, nil, "10 s is checked at once")
  load_buffer(4, "/tmp/hires.wav"); assert_equal(buffers[4].checking_from, 0, "24 s of frames at 96 kHz is checked")
  -- a clear, a recording, another load or a failed load ends it
  load_buffer(5, "/tmp/long.wav"); clear_buffer(5)
  assert_equal(buffers[5].checking_from, nil, "a clear ends it")
  load_buffer(6, "/tmp/long.wav"); record_buffer(6)
  assert_equal(buffers[6].checking_from, nil, "a recording ends it")
  load_buffer(7, "/tmp/long.wav"); load_buffer(7, "/tmp/short.wav")
  assert_equal(buffers[7].checking_from, nil, "a later short load ends it")
  load_buffer(8, "/tmp/long.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(8, 1))
  assert_equal(buffers[8].checking_from, nil, "a failed check ends it")
  assert_equal(buffers[8].name, "empty")
  -- a short load that fails while a long one checks puts the check back
  load_buffer(7, "/tmp/long.wav"); load_buffer(7, "/tmp/bad.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(7, 4))
  assert_equal(buffers[7].name, "long.wav"); assert_equal(buffers[7].checking_from, 0, "the long load still checks")
end)

-- A check that outlasts check_notice_seconds stays the slot's load: only the
-- engine knows how it ends. The player is told once (a console line, a
-- flash on BUFFER); a late report of the load taking effect settles it, a
-- late failure report undoes it (#317)
test("a long file's check that outlasts 30 s is still adopted when the engine applies it", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata({ data_subdir = "late_check_" .. math.random(1, 1e9) }); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 400, 48000}   -- 400 s: the slot reads 300 of it
  show_page("BUFFER")
  -- the console lines that say the engine still checks the slot's load
  local function told_about(slot)
    local count = 0
    for _, line in ipairs(context.printed) do
      if line:find("buffer " .. slot .. ": the engine is still checking", 1, true) then count = count + 1 end
    end
    return count
  end
  -- over an empty slot: 30.1 s with no report, then the engine applies it
  load_buffer(2, "/tmp/long.wav")
  context.clock.run_for(29.9)
  assert_equal(told_about(2), 0, "nothing is said before the bound")
  context.clock.run_for(0.2)
  assert_equal(buffers[2].name, "long.wav", "the load is still the slot's")
  assert_equal(buffers[2].path, "/tmp/long.wav")
  assert_equal(buffers[2].checking_from, 0, "and still checked"); assert_equal(S.lib.buffers.status(2), "loading")
  assert_equal(S.lib.ui_flash.text("hints"), "buf 2 still checking K2:ld/clr", "BUFFER says so, and how to leave it")
  assert_equal(told_about(2), 1, "one console line")
  context.clock.run_for(60)
  assert_equal(told_about(2), 1, "once")
  state_report(context, 2, 1, 0); state_report(context, 2, 1, 300); state_report(context, 2, 1, 300)
  assert_equal(S.lib.buffers.status(2), "loaded"); assert_equal(buffers[2].name, "long.wav")
  assert_equal(buffers[2].path, "/tmp/long.wav"); assert_equal(buffers[2].seconds, 300)
  assert_true(not S.lib.buffers.is_free(2), "the fill cannot load over it")
  -- over a slot holding another file whose length the new one equals
  load_buffer(1, "/tmp/old.wav"); state_report(context, 1, 1, 300)
  load_buffer(1, "/tmp/long.wav")
  context.clock.run_for(45); state_report(context, 1, 2, 300)
  assert_equal(buffers[1].name, "long.wav"); assert_equal(buffers[1].checking_from, 300, "the old length settles nothing")
  state_report(context, 1, 2, 0); state_report(context, 1, 2, 300)
  assert_equal(S.lib.buffers.status(1), "loaded"); assert_equal(buffers[1].path, "/tmp/long.wav")
  -- a failure reported after the notice undoes the load
  load_buffer(3, "/tmp/old.wav"); state_report(context, 3, 1, 8)
  load_buffer(3, "/tmp/long.wav")
  context.clock.run_for(31)
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 2))
  assert_equal(buffers[3].name, "old.wav", "the slot is the file it still holds"); assert_true(buffers[3].loaded)
  assert_equal(buffers[3].checking_from, nil)
  -- a check that ends in time cancels its notice
  local pending = context.clock.pending_count()
  load_buffer(4, "/tmp/long.wav")
  assert_equal(context.clock.pending_count(), pending + 1, "the notice waits")
  state_report(context, 4, 1, 0); state_report(context, 4, 1, 300)
  assert_equal(context.clock.pending_count(), pending, "the end of the check cancels it")
  -- a short load that fails while a long one checks starts the long one's notice again
  load_buffer(5, "/tmp/long.wav")
  context.clock.run_for(20)
  load_buffer(5, "/tmp/bad.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(5, 2))
  assert_equal(buffers[5].checking_from, 0, "the long load checks again")
  context.clock.run_for(29.9)
  assert_equal(told_about(5), 0, "a whole bound from the failure")
  context.clock.run_for(0.2)
  assert_equal(told_about(5), 1, "its notice started again")
  assert_equal(buffers[5].name, "long.wav", "and changes nothing"); assert_equal(buffers[5].checking_from, 0)
  assert_equal(S.lib.buffers.BUFFER_SETTLE.check_notice_seconds, 30, "the bound is a named setting")
end)

-- #983: the engine names no load still being checked, so a report under
-- the checked load's number comes after the check's outcome: its own 0 s
-- when it took effect; any other length only at its rejection, whose
-- failure report undoes it. So a check ends only at its own 0 s, or at a
-- report naming a later load once that load's failure gave the check back
-- (every load up to it has an outcome then): never at the previous load's
-- length repeated under the checked load's number
test("a long file's check ends only at its own 0 s or a later load's report (#983)", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  context.audio.files["/tmp/long1.wav"] = {2, 48000 * 120, 48000}   -- 120 s: checked
  -- a.wav (load 1, unchecked) then long1.wav (load 2, checked from the 0 s shown)
  load_buffer(1, "/tmp/a.wav"); load_buffer(1, "/tmp/long1.wav")
  assert_equal(buffers[1].checking_from, 0, "long1.wav is checked from 0 s")
  state_report(context, 1, 2, 4)            -- a.wav's 4 s under long1's number
  assert_equal(buffers[1].checking_from, 0, "a.wav's length does not end long1's check")
  assert_equal(S.lib.buffers.status(1), "loading", "nor settle the slot")
  assert_equal(buffers[1].name, "long1.wav")
  assert_equal(S.lib.record.clock_role(1), "notice", "the check's notice still waits")
  state_report(context, 1, 2, 0)            -- long1.wav takes effect
  assert_equal(buffers[1].checking_from, nil, "its own 0 s ends the check")
  assert_equal(S.lib.record.clock_role(1), nil, "and its notice")
  state_report(context, 1, 2, 120)
  assert_equal(S.lib.buffers.status(1), "loaded"); assert_equal(buffers[1].name, "long1.wav")
  -- a check a later load's failure gave back, over a file as long as the
  -- checked one: its own 0 s came under its own number, before the later
  -- load's (ignored then); the later load's report of its length ends it
  load_buffer(2, "/tmp/old.wav"); state_report(context, 2, 1, 120)
  load_buffer(2, "/tmp/long1.wav")                                    -- load 2
  load_buffer(2, "/tmp/bad.wav")                                      -- load 3
  state_report(context, 2, 2, 0)                                      -- long1's 0 s: before load 3's
  context.polls.fire("bufferLoadFailed", load_failed_value(2, 3))
  assert_equal(buffers[2].checking_load, 2, "bad.wav's failure gives long1.wav's check back")
  state_report(context, 2, 3, 120)
  assert_equal(buffers[2].checking_from, nil, "a report under the later load's number ends it")
  assert_equal(S.lib.buffers.status(2), "loaded"); assert_equal(buffers[2].name, "long1.wav")
end)

-- #904: a check the engine never ends is left the way the notice says, a
-- load or a clear (K2 on BUFFER); either ends the check and leaves no clock
-- of it
test("after a check's notice a load or a clear ends the check and leaves no clock of it", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata({ data_subdir = "check_way_out_" .. math.random(1, 1e9) }); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 400, 48000}
  show_page("BUFFER")
  local notice = S.lib.buffers.BUFFER_SETTLE.check_notice_seconds
  for _, case in ipairs({
    {"a clear", function(slot) clear_buffer(slot) end, "empty"},
    {"a load", function(slot) load_buffer(slot, "/tmp/short.wav") end, "loading"},
  }) do
    local slot = case[1] == "a clear" and 2 or 3
    load_buffer(slot, "/tmp/long.wav")
    assert_equal(S.lib.record.clock_role(slot), "notice", case[1] .. ": the check's notice waits")
    context.clock.run_for(notice + 0.1)
    assert_equal(S.lib.ui_flash.text("hints"), "buf " .. slot .. " still checking K2:ld/clr",
      case[1] .. ": the notice says how to leave the check")
    assert_true(h.text_width(S.lib.ui_flash.text("hints")) <= 128, "and fits the hint row")
    assert_equal(S.lib.buffers.status(slot), "loading", case[1] .. ": still checking")
    case[2](slot)
    assert_equal(buffers[slot].checking_from, nil, case[1] .. " ends the check")
    assert_equal(buffers[slot].checking_load, nil)
    assert_equal(S.lib.buffers.status(slot), case[3])
    assert_equal(S.lib.record.clock_role(slot), nil, case[1] .. ": no clock of the check")
    assert_equal(S.buffer_record_clocks[slot], nil)
    context.clock.run_for(notice + 0.1)
    assert_equal(buffers[slot].checking_from, nil, case[1] .. ": the check stays over")
  end
end)

-- A restored long file whose check outlasts the bound is still the restore's
-- file, and counts as restored when its length arrives (#317)
test("a restored long file whose check outlasts the bound counts as restored", function()
  local subdir = "late_restore_" .. math.random(1, 1e9)
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local kept = context.audio_dir .. "long_kept.wav"
  util.make_dir(context.audio_dir)
  io.open(kept, "w"):close()
  context.audio.register(kept, { channels = 2, frames = 48000 * 400, rate = 48000 })
  load_buffer(6, kept); state_report(context, 6, 1, 0); state_report(context, 6, 1, 300)
  assert_equal(local_value("S").lib.buffers.status(6), "loaded")
  cleanup()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  context = load_strata({ data_subdir = subdir, before_init = function(c)
    c.audio.register(kept, { channels = 2, frames = 48000 * 400, rate = 48000 })
  end })
  finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  assert_equal(buffers[6].checking_from, 0, "the restored long file is checked")
  context.clock.run_for(40)
  assert_equal(buffers[6].name, "long_kept.wav", "still the restore's file after the bound")
  assert_equal(buffers[6].path, kept)
  state_report(context, 6, 1, 0); state_report(context, 6, 1, 300)   -- it takes effect, then its length
  assert_equal(S.lib.buffers.status(6), "loaded")
  assert_equal(S.buffers_restored, 1, "and counted as restored")
end)

-- Without the bufferState poll no report can end a check, so none starts
-- (#317: no fallback gives a check up any more)
test("a long file's load is not a check when the engine has no bufferState poll", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 120, 48000}
  local poll_entry = S.buffer_polls.state
  S.buffer_polls.state = nil
  load_buffer(1, "/tmp/long.wav")
  assert_equal(buffers[1].checking_from, nil, "no check without the poll")
  assert_equal(buffers[1].name, "long.wav")
  S.buffer_polls.state = poll_entry
  load_buffer(2, "/tmp/long.wav")
  assert_equal(buffers[2].checking_from, 0, "with the poll it checks")
end)

-- The engine reads a file from its start (loadSlot: the frames left after
-- start x rate, at most a slot's): a start that leaves no more than a
-- standard slot is applied at once, so Lua does not wait for a check
-- (#317's note: the two sides agree on which loads are checked)
test("a long file's load from a start near its end is not a check", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  context.audio.files["/tmp/long60.wav"] = {2, 48000 * 60, 48000}
  load_buffer(1, "/tmp/long60.wav", 50)
  assert_equal(buffers[1].checking_from, nil, "10 s left after the start: read at once")
  load_buffer(2, "/tmp/long60.wav", 40)
  assert_equal(buffers[2].checking_from, 0, "20 s left: checked")
  load_buffer(3, "/tmp/long60.wav", 100)
  assert_equal(buffers[3].checking_from, 0, "a start past the end loads the last slot's length: checked")
end)

-- #399: two long loads; the first takes effect while the second is the one
-- shown, then the second fails. The slot comes back as the first file,
-- loaded, never as a check no report will end
test("a failed second long load leaves the first one, which took effect, loaded", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  for _, name in ipairs({ "x", "a", "b" }) do
    context.audio.files["/tmp/" .. name .. ".wav"] = {2, 48000 * 400, 48000}
  end
  load_buffer(1, "/tmp/x.wav"); state_report(context, 1, 1, 0); state_report(context, 1, 1, 300)
  assert_equal(S.lib.buffers.status(1), "loaded")
  load_buffer(1, "/tmp/a.wav"); load_buffer(1, "/tmp/b.wav")       -- both checked; b is damaged
  -- a took effect: its reports name load 2 while b is in its check (#983)
  state_report(context, 1, 2, 0); state_report(context, 1, 2, 300)
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 3))               -- b's check failed
  state_report(context, 1, 3, 300)
  assert_equal(buffers[1].name, "a.wav"); assert_equal(buffers[1].path, "/tmp/a.wav")
  assert_equal(buffers[1].checking_from, nil, "no check is left")
  assert_equal(S.lib.buffers.status(1), "loaded")
  context.clock.run_for(40)
  assert_equal(buffers[1].name, "a.wav", "and nothing puts x.wav back")
  assert_equal(params:get("buf1_file"), "/tmp/a.wav")
end)

-- #311 with a long file: the engine cancels the take at the load's command
-- and the slot keeps its audio while the file is checked
test("a long file that fails its check while a synced take waits puts the slot back", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  local S = local_value("S")
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 120, 48000}    -- 120 s: checked
  load_buffer(1, "/tmp/old.wav"); state_report(context, 1, 1, 8)
  params:set("record_sync", 3)
  record_buffer(1); context.polls.fire("recordState", -32)
  load_buffer(1, "/tmp/long.wav")                                    -- load 2
  assert_equal(buffers[1].checking_from, 8, "the check waits from the engine's 8 s, not a 0 Lua wrote")
  -- the command's cancel, its length under load 1 (load 2 is in its check, #983)
  context.polls.fire("recordState", -56); state_report(context, 1, 1, 8)
  assert_equal(S.lib.buffers.status(1), "loading", "the kept length does not end the check")
  -- the check's rejection reports the length the cancel left under load 2, then fails
  state_report(context, 1, 2, 8)
  assert_equal(S.lib.buffers.status(1), "loading", "nor does it under the load's own number")
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 2))
  assert_equal(buffers[1].name, "old.wav"); assert_equal(buffers[1].path, "/tmp/old.wav"); assert_true(buffers[1].loaded)
  assert_equal(S.lib.buffers.status(1), "loaded")
  -- a synced replace take armed while the file is checked, canceled before
  -- its preparation: the load never arrives, the slot holds what it held
  load_buffer(2, "/tmp/old.wav"); state_report(context, 2, 1, 8)
  local pending = context.clock.pending_count()
  load_buffer(2, "/tmp/long.wav")
  assert_equal(buffers[2].checking_from, 8)
  record_buffer(2); context.polls.fire("recordState", -33)
  record_buffer(2)                                                   -- K3 before the bar
  context.polls.fire("recordState", -57); state_report(context, 2, 2, 8)
  assert_equal(buffers[2].name, "old.wav"); assert_equal(buffers[2].path, "/tmp/old.wav"); assert_true(buffers[2].loaded)
  assert_equal(buffers[2].checking_from, nil, "no check pending"); assert_equal(buffers[2].confirm_since, nil)
  assert_equal(context.clock.pending_count(), pending, "no check fallback left")
  assert_equal(S.lib.buffers.status(2), "loaded")
  -- two long loads in their checks: the take supersedes both, so the slot
  -- holds what the first one replaced
  context.audio.files["/tmp/long2.wav"] = {2, 48000 * 90, 48000}
  load_buffer(3, "/tmp/old.wav"); state_report(context, 3, 1, 8)
  load_buffer(3, "/tmp/long.wav"); load_buffer(3, "/tmp/long2.wav")
  record_buffer(3); context.polls.fire("recordState", -34)
  record_buffer(3)
  context.polls.fire("recordState", -58); state_report(context, 3, 3, 8)
  assert_equal(buffers[3].name, "old.wav", "not a load the take superseded"); assert_true(buffers[3].loaded)
  assert_equal(buffers[3].checking_from, nil); assert_equal(S.lib.buffers.status(3), "loaded")
  -- #983: a replace take armed by a threshold (prepared at its send: 0 s),
  -- canceled by a long file whose check is rejected. The cancel's length
  -- comes under load 1 (load 2 is in its check); the rejection reports
  -- the 0 s the cancel left under load 2, which ends the check for a
  -- moment, then fails: the prepared take had emptied the slot, so it
  -- comes back empty, its take still adoptable
  local function record_report(slot, state)
    context.polls.fire("recordState", -((buffers[slot].records_sent * 4 + state) * local_value("NUM_BUFFERS") + slot - 1))
  end
  load_buffer(4, "/tmp/old.wav"); state_report(context, 4, 1, 8)
  params:set("record_sync", 1); params:set("record_threshold", 2)
  record_buffer(4); record_report(4, 0)                              -- armed, prepared: 0 s
  params:set("record_threshold", 0)
  load_buffer(4, "/tmp/long.wav")                                    -- load 2
  assert_equal(buffers[4].checking_from, 0, "checked from the prepared take's 0 s")
  record_report(4, 3); state_report(context, 4, 1, 0)                -- the command's cancel, under load 1
  assert_equal(buffers[4].checking_from, 0, "the cancel's length does not end the check")
  state_report(context, 4, 2, 0)                                     -- the rejection's 0 s, under load 2
  assert_equal(buffers[4].checking_from, nil, "the 0 s under the load's own number ends the check")
  assert_equal(S.lib.buffers.status(4), "loading", "for a moment")
  context.polls.fire("bufferLoadFailed", load_failed_value(4, 2))
  assert_equal(S.lib.buffers.status(4), "empty", "the prepared take had emptied the slot")
  assert_equal(buffers[4].name, "empty"); assert_equal(buffers[4].path, nil)
  assert_equal(buffers[4].settled_empty, "take", "the take stays adoptable")
end)

test("a standard tier never checks a load, whatever the file", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 120, 48000}
  load_buffer(1, "/tmp/long.wav")
  assert_equal(buffers[1].checking_from, nil, "standard slots end at 16 s: the engine checks at once")
end)

-- 3.3's files: the start point of a long file, trim and buffers.data v2

-- Register a 60 s stereo file at 48 kHz and load it into slot 1 (or slot)
local function load_long_file(context, slot, path)
  path = path or "/tmp/long60.wav"
  context.audio.register(path, { channels = 2, frames = 48000 * 60, rate = 48000 })
  load_buffer(slot or 1, path)
  context.clear_engine_calls()
  return path
end

-- Make lib/record.lua report a recording of this kind in slot, until restore()
local function fake_record_state(slot, kind)
  local records = local_value("S").lib.record
  local original = records.state
  records.state = function(asked)
    if asked == slot then return { kind = kind, phase = "recording" } end
    return original(asked)
  end
  return function() records.state = original end
end

test("loading a file keeps its sample rate and length, a start point of 0", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  load_long_file(context, 1)
  assert_equal(buffers[1].start, 0); assert_equal(buffers[1].sample_rate, 48000)
  assert_near(buffers[1].file_seconds, 60, 1e-9)
  load_buffer(2, "/tmp/unreadable.wav")
  assert_equal(buffers[2].file_seconds, nil, "a file audio.file_info cannot open has no length")
  assert_equal(buffers[2].sample_rate, nil)
end)

test("a long file's start reloads 0.3 s after the last set_start", function()
  local context = load_strata(); finish_startup(context)
  local buffers_lib = local_value("S").lib.buffers
  local path = load_long_file(context, 1)
  buffers_lib.set_start(1, 12.0)
  context.clock.run_for(0.1); buffers_lib.set_start(1, 12.0)
  context.clock.run_for(0.1); buffers_lib.set_start(1, 12.0)
  context.clock.run_for(0.25)
  assert_equal(#context.calls_named("loadBuffer"), 0, "not yet: 0.25 s after the last call")
  context.clock.run_for(0.1)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "one reload for the three calls")
  assert_equal(loads[1].args[1], 0); assert_equal(loads[1].args[2], path); assert_near(loads[1].args[3], 12.0, 1e-9)
  assert_near(local_value("buffers")[1].start, 12.0, 1e-9)
  context.clock.run_for(2)
  assert_equal(#context.calls_named("loadBuffer"), 1, "and no more")
end)

-- #870: the start reload is the clock helper's: a detent that falls as the
-- reload's wake is posted retires it, and only the new reload loads
test("the start reload stopped as its wake is posted: no clock error, and nothing more happens", function()
  local context = load_strata(); finish_startup(context)
  local buffers_lib = local_value("S").lib.buffers
  local path = load_long_file(context, 1)
  context.clear_engine_calls()
  buffers_lib.set_start(1, 12.0)
  context.clock.advance_until(buffers_lib.start_reload_clocks[1], function() buffers_lib.set_start(1, 13.0) end)
  assert_equal(#context.clock.take_errors(), 0, "no clock error")
  assert_equal(#context.calls_named("loadBuffer"), 0, "the stopped reload loads nothing")
  context.clock.run_for(0.35)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "the new reload loads once")
  assert_equal(loads[1].args[2], path); assert_near(loads[1].args[3], 13.0, 1e-9)
  context.clock.run_for(2)
  assert_equal(#context.calls_named("loadBuffer"), 1, "and nothing more")
end)

test("the start clamps to the file's length less the slot's", function()
  local context = load_strata(); finish_startup(context)
  local buffers_lib, buffers = local_value("S").lib.buffers, local_value("buffers")
  load_long_file(context, 1)
  buffers_lib.set_start(1, 50); assert_near(buffers[1].start, 44.0, 1e-9)
  buffers_lib.set_start(1, -3); assert_equal(buffers[1].start, 0)
  -- a file that fits the slot has no start to move
  context.audio.register("/tmp/short.wav", { channels = 2, frames = 48000 * 5, rate = 48000 })
  load_buffer(2, "/tmp/short.wav"); buffers_lib.set_start(2, 3); assert_equal(buffers[2].start, 0)
  buffers_lib.set_start(0, 3); buffers_lib.set_start(9, 3)   -- invalid slots do nothing
  -- a slot without a file
  buffers_lib.set_start(3, 3); assert_equal(buffers[3].start, 0)
end)

-- #326: the engine's slot holds buffer_seconds of frames at the server
-- rate (loadSlot's slotFrames), so a file above 48 kHz keeps fewer of its
-- own seconds, and its start reaches further
test("a file above the server rate can be started in its last part", function()
  local context = load_strata(); finish_startup(context)
  local buffers_lib, buffers = local_value("S").lib.buffers, local_value("buffers")
  -- 60 s at 96 kHz: a 16 s slot holds 8 s of it, so the last start is 52 s
  context.audio.register("/tmp/hi60.wav", { channels = 2, frames = 96000 * 60, rate = 96000 })
  load_buffer(1, "/tmp/hi60.wav")
  context.clear_engine_calls()
  buffers_lib.set_start(1, 60); assert_near(buffers[1].start, 52.0, 1e-9, "the file's last 8 s are in reach")
  context.clock.run_for(0.5)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1); assert_near(loads[1].args[3], 52.0, 1e-9, "and the reload is sent there")
  -- 12 s at 96 kHz: the slot holds 8 s of it, so it has a start, up to 4 s
  context.audio.register("/tmp/hi12.wav", { channels = 2, frames = 96000 * 12, rate = 96000 })
  load_buffer(2, "/tmp/hi12.wav")
  buffers_lib.set_start(2, 9); assert_near(buffers[2].start, 4.0, 1e-9, "a file between the two lengths has a start")
  -- at or below the server rate a slot holds buffer_seconds of the file
  context.audio.register("/tmp/cd60.wav", { channels = 2, frames = 44100 * 60, rate = 44100 })
  load_buffer(3, "/tmp/cd60.wav")
  buffers_lib.set_start(3, 60); assert_near(buffers[3].start, 44.0, 1e-9, "44.1 kHz keeps today's limit")
  context.audio.register("/tmp/cd12.wav", { channels = 2, frames = 44100 * 12, rate = 44100 })
  load_buffer(4, "/tmp/cd12.wav")
  buffers_lib.set_start(4, 3); assert_equal(buffers[4].start, 0, "a 44.1 kHz file that fits has no start")
end)

test("a restored start of a high-rate file is clamped with the seconds the slot holds", function()
  local subdir = "hi_rate_restore_" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local path = context.audio_dir .. "hi60.wav"
  util.make_dir(context.audio_dir)
  io.open(path, "w"):close()
  context.audio.register(path, { channels = 2, frames = 96000 * 60, rate = 96000 })
  load_buffer(1, path)
  local_value("S").lib.buffers.set_start(1, 51)
  context.clock.run_for(0.5)
  cleanup()
  context = load_strata({ data_subdir = subdir, before_init = function(c)
    c.audio.register(path, { channels = 2, frames = 96000 * 60, rate = 96000 })
  end })
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1)
  assert_near(loads[1].args[3], 51.0, 1e-9, "a start past 44 s survives the restart")
end)

-- #516: one server rate (NORNS_SAMPLE_RATE) for the long-file check, as for
-- the seconds a slot holds of a file: a second copy could drift from it
test("the long-file check reads the one server rate, NORNS_SAMPLE_RATE", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  context.audio.files["/tmp/twenty.wav"] = {2, 48000 * 20, 48000}   -- 20 s at 48 kHz
  load_buffer(1, "/tmp/twenty.wav")
  assert_equal(buffers[1].checking_from, 0, "more than 16 s at 48 kHz: checked")
  local rate = S.constants.NORNS_SAMPLE_RATE
  S.constants.NORNS_SAMPLE_RATE = 96000   -- as if the server ran at 96 kHz
  local checked = nil
  local ok, problem = pcall(function()
    load_buffer(2, "/tmp/twenty.wav")
    checked = buffers[2].checking_from
  end)
  S.constants.NORNS_SAMPLE_RATE = rate
  assert_true(ok, tostring(problem))
  assert_equal(checked, nil, "960000 frames are under 16 s at 96 kHz: read at once")
end)

test("a replace take, a clear or another file sets the start back to 0", function()
  local context = load_strata(); finish_startup(context)
  local buffers_lib, buffers = local_value("S").lib.buffers, local_value("buffers")
  load_long_file(context, 1)
  buffers_lib.set_start(1, 12.0)
  buffers_lib.recording_started(1, false)
  assert_equal(buffers[1].start, 0); assert_equal(buffers[1].sample_rate, nil); assert_equal(buffers[1].file_seconds, nil)
  load_long_file(context, 1); buffers_lib.set_start(1, 12.0)
  clear_buffer(1); assert_equal(buffers[1].start, 0); assert_equal(buffers[1].file_seconds, nil)
  load_long_file(context, 1); buffers_lib.set_start(1, 12.0)
  context.audio.register("/other.wav", { channels = 2, frames = 48000 * 20, rate = 48000 })
  context.clear_engine_calls()
  load_buffer(1, "/other.wav")
  local load = context.calls_named("loadBuffer")[1]
  assert_equal(load.args[2], "/other.wav"); assert_equal(load.args[3], 0, "another file starts at 0")
  assert_equal(buffers[1].start, 0)
  -- a playable recording leaves the file's start, rate and length alone
  load_long_file(context, 2); buffers_lib.set_start(2, 12.0)
  params:set("record_feedback", 50)
  context.clock.run_for(0.4)                     -- the reload settles: 12 is what plays
  record_buffer(2)
  assert_near(buffers[2].start, 12.0, 1e-9); assert_equal(buffers[2].sample_rate, 48000)
  assert_near(buffers[2].file_seconds, 60, 1e-9)
end)

test("a replace take forgets the file's start, rate and length at once", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  load_long_file(context, 1)                      -- 2880000 frames at 48000
  local_value("S").lib.buffers.set_start(1, 12.0)
  params:set("record_feedback", 0)
  record_buffer(1)
  assert_equal(buffers[1].start, 0); assert_equal(buffers[1].file_seconds, nil)
  assert_equal(buffers[1].sample_rate, nil)
end)

test("a recording, a clear or a load inside the 0.3 s cancels the pending start reload", function()
  local context = load_strata(); finish_startup(context)
  local buffers_lib = local_value("S").lib.buffers
  local function pending_then(action)
    load_long_file(context, 1)
    buffers_lib.set_start(1, 12.0)
    context.clock.run_for(0.1)
    action()
    context.clock.run_for(1)
  end
  pending_then(function() buffers_lib.recording_started(1, false) end)
  assert_equal(#context.calls_named("loadBuffer"), 0, "a replace take cancels it")
  pending_then(function() buffers_lib.recording_started(1, true) end)
  assert_equal(#context.calls_named("loadBuffer"), 0, "a playable recording cancels it")
  pending_then(function() clear_buffer(1) end)
  assert_equal(#context.calls_named("loadBuffer"), 0, "a clear cancels it")
  context.clear_engine_calls()
  pending_then(function() load_buffer(1, "/other.wav") end)
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1, "a load replaces it")
  assert_equal(loads[1].args[2], "/other.wav"); assert_equal(loads[1].args[3], 0)
end)

test("set_start does nothing while the slot records", function()
  local context = load_strata(); finish_startup(context)
  local buffers_lib, buffers = local_value("S").lib.buffers, local_value("buffers")
  load_long_file(context, 1)
  local restore = fake_record_state(1, "playable")
  buffers_lib.set_start(1, 12.0)
  context.clock.run_for(1)
  restore()
  assert_equal(buffers[1].start, 0); assert_equal(#context.calls_named("loadBuffer"), 0)
end)

test("cleanup cancels a pending start reload", function()
  local context = load_strata(); finish_startup(context)
  load_long_file(context, 1)
  local_value("S").lib.buffers.set_start(1, 12.0)
  cleanup()
  assert_equal(context.clock.pending_count(), 0)
  context.clock.run_for(1)
  assert_equal(#context.calls_named("loadBuffer"), 0)
end)

test("a failed load during a playable recording restores the slot", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  load_buffer(3, "/tmp/drone.wav"); state_report(context, 3, 1, 8)
  assert_true(buffers[3].loaded)
  local restore = fake_record_state(3, "playable")
  buffers[3].recording = true
  load_buffer(3, "/tmp/bad.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 2))
  restore()
  assert_equal(buffers[3].name, "drone.wav"); assert_true(buffers[3].loaded)
  assert_equal(buffers[3].path, "/tmp/drone.wav")
  -- a replace take still leaves it empty
  context = load_strata(); finish_startup(context)
  buffers = local_value("buffers")
  load_buffer(3, "/tmp/drone.wav"); state_report(context, 3, 1, 8)
  record_buffer(3)
  load_buffer(3, "/tmp/bad.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 2))
  assert_equal(buffers[3].name, "empty", "as in 3.2")
  assert_true(not buffers[3].loaded)
end)

test("a restored start is clamped to the file's current length", function()
  local subdir = "data-clamp-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  util.make_dir(context.audio_dir)
  local path = context.audio_dir .. "shrunk.wav"
  io.open(path, "w"):close()
  context.audio.register(path, { channels = 2, frames = 48000 * 60, rate = 48000 })
  load_buffer(1, path)
  local_value("S").lib.buffers.set_start(1, 50)
  cleanup()
  -- the file was replaced by a 30 s one: 16 s slots leave starts up to 14 s
  context = load_strata({ data_subdir = subdir, before_init = function(c)
    c.audio.register(path, { channels = 2, frames = 48000 * 30, rate = 48000 })
  end })
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1); assert_near(loads[1].args[3], 14, 1e-9)
  assert_near(local_value("buffers")[1].start, 14, 1e-9)
end)

test("a failed load puts the slot's start back too", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  load_long_file(context, 1)
  local_value("S").lib.buffers.set_start(1, 12.0)
  context.clock.run_for(0.4)
  load_buffer(1, "/tmp/bad.wav")
  assert_equal(buffers[1].start, 0)
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 3))
  assert_near(buffers[1].start, 12.0, 1e-9, "the start that file had")
  assert_near(buffers[1].file_seconds, 60, 1e-9)
end)

test("a start reload that fails puts the start back", function()
  local context = load_strata(); finish_startup(context)
  local buffers, buffers_lib = local_value("buffers"), local_value("S").lib.buffers
  local path = load_long_file(context, 1)
  state_report(context, 1, 1, 16)
  buffers_lib.set_start(1, 12.0)
  context.clock.run_for(0.4)
  assert_equal(#context.calls_named("loadBuffer"), 1, "the reload was sent (load 2)")
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 2))
  assert_equal(buffers[1].start, 0, "the start the file was loaded at")
  assert_equal(buffers[1].path, path)
  assert_equal(buffers[1].name, "long60.wav")
  assert_near(buffers[1].file_seconds, 60, 1e-9)
  -- a second move settles (load 3); a third fails (load 4) and goes back to the second
  buffers_lib.set_start(1, 12.0)
  context.clock.run_for(0.4)
  state_report(context, 1, 3, 16)
  buffers_lib.set_start(1, 20.0)
  context.clock.run_for(0.4)
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 4))
  assert_near(buffers[1].start, 12.0, 1e-9)
end)

test("a failed load over a remembered missing file puts its start back", function()
  local subdir = "missing-start-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local gone = context.audio_dir .. "gone.wav"
  cleanup()   -- makes the data folder
  local file = assert(io.open(context.data_dir .. "strata/buffers.data", "w"))
  file:write(tabutil_text({ version = 2, paths = { gone }, starts = { 12 } })); file:close()
  context = load_strata({ data_subdir = subdir })
  local buffers = local_value("buffers")
  assert_equal(buffers[1].missing_path, gone); assert_near(buffers[1].start, 12.0, 1e-9)
  load_buffer(1, "/tmp/bad.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 1))
  assert_equal(buffers[1].missing_path, gone, "the missing file is shown again")
  assert_near(buffers[1].start, 12.0, 1e-9)
  cleanup()
  assert_near(context.tab.load(context.data_dir .. "strata/buffers.data").starts[1], 12.0, 1e-9)
end)

test("a dub that starts inside the start reload's wait leaves the start at what plays", function()
  local context = load_strata(); finish_startup(context)
  local buffers, buffers_lib = local_value("buffers"), local_value("S").lib.buffers
  load_long_file(context, 1)
  state_report(context, 1, 1, 16)
  buffers_lib.set_start(1, 12.0)
  context.clock.run_for(0.1)
  params:set("record_feedback", 50)
  record_buffer(1)
  assert_equal(buffers[1].start, 0, "the file still plays from 0")
  context.clock.run_for(1)
  assert_equal(#context.calls_named("loadBuffer"), 0, "no reload")
  context.polls.fire("recordState", -56)   -- the dub is canceled
  assert_equal(buffers[1].start, 0)
end)

test("start reloads that fail out of order end at the start before them", function()
  local context = load_strata(); finish_startup(context)
  local buffers, buffers_lib = local_value("buffers"), local_value("S").lib.buffers
  local function two_pending(load_number)
    load_long_file(context, 1)
    state_report(context, 1, load_number, 16)
    buffers_lib.set_start(1, 12.0); context.clock.run_for(0.4)   -- load n
    buffers_lib.set_start(1, 20.0); context.clock.run_for(0.4)   -- load n + 1
  end
  two_pending(1)   -- loads 2 and 3 over load 1
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 3))
  assert_near(buffers[1].start, 12.0, 1e-9)
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 2))
  assert_equal(buffers[1].start, 0)
  two_pending(4)   -- loads 5 and 6 over load 4
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 5))
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 6))
  assert_equal(buffers[1].start, 0)
end)

-- Put voice voice_idx on buffer slot with a loop
local function loop_voice(voice_idx, slot, start, length)
  local S = local_value("S")
  S.voices[voice_idx].source = S.constants.SOURCE_SYNTH + slot
  S.voices[voice_idx].values.loop_start = start
  S.voices[voice_idx].values.loop_length = length
end

test("the save param sends nothing while the slot records", function()
  local context = load_strata(); finish_startup(context)
  load_buffer(1, "/tmp/a.wav"); state_report(context, 1, 1, 8)
  context.clock.run_for(2)
  params:set("record_feedback", 50)
  record_buffer(1)
  assert_true(local_value("buffers")[1].recording, "slot 1 records")
  context.clear_engine_calls()
  params:set("buf1_save", 1)
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "nothing is sent while the slot records")
  assert_equal(local_value("buffers")[1].saves_sent, 0, "and no save is counted")
end)

test("save_buffer and save_buffer_loop say why they sent nothing", function()
  local context = load_strata(); finish_startup(context)
  load_buffer(1, "/tmp/a.wav"); state_report(context, 1, 1, 8)
  context.clock.run_for(2)
  for _, save in ipairs({save_buffer, save_buffer_loop}) do
    context.clear_engine_calls()
    local sent, reason = save(0)
    assert_equal(sent, false); assert_equal(reason, "invalid", "not a slot")
    sent, reason = save(2)
    assert_equal(sent, false); assert_equal(reason, "empty", "an empty slot")
    sent, reason = save(1)
    assert_equal(sent, true); assert_equal(reason, nil, "a loaded slot is sent")
    assert_equal(#context.calls_named("saveBufferRequest"), 1)
  end
  params:set("record_feedback", 50)
  record_buffer(1)
  for _, save in ipairs({save_buffer, save_buffer_loop}) do
    context.clear_engine_calls()
    local sent, reason = save(1)
    assert_equal(sent, false); assert_equal(reason, "busy", "a recording slot")
    assert_equal(#context.calls_named("saveBufferRequest"), 0)
  end
end)

test("the busy edges: an armed take and a finishing take refuse, an ended dub saves", function()
  local function loaded_context()
    local context = load_strata(); finish_startup(context)
    load_buffer(1, "/tmp/a.wav"); state_report(context, 1, 1, 8)
    context.clock.run_for(2)
    return context
  end
  local function record_report(slot, state)
    return ((local_value("buffers")[slot].records_sent * 4) + state) * 8 + slot - 1
  end
  local function refuses(context, slot)
    for _, save in ipairs({save_buffer, save_buffer_loop}) do
      context.clear_engine_calls()
      local sent, reason = save(slot)
      assert_equal(sent, false); assert_equal(reason, "busy")
      assert_equal(#context.calls_named("saveBufferRequest"), 0)
    end
  end
  -- armed: waiting for the source's level, not recording yet
  local context = loaded_context()
  params:set("record_threshold", 6); params:set("record_feedback", 50)
  record_buffer(1)
  assert_true(local_value("buffers")[1].recording, "an armed recording has recording set")
  refuses(context, 1)
  -- a replace take that ended and waits for the engine
  context = loaded_context()
  params:set("record_feedback", 0)
  record_buffer(1)
  context.polls.fire("recordState", -(record_report(1, 2)))
  assert_true(local_value("buffers")[1].finishing, "the ended take is finishing")
  refuses(context, 1)
  -- a dub that just ended is take 1: saved
  context = loaded_context()
  params:set("record_feedback", 50)
  record_buffer(1)
  context.polls.fire("recordState", -(record_report(1, 2)))
  assert_equal(local_value("buffers")[1].name, "take 1")
  assert_true(not local_value("buffers")[1].recording)
  for _, save in ipairs({save_buffer, save_buffer_loop}) do
    context.clear_engine_calls()
    assert_equal(save(1), true)
    assert_equal(#context.calls_named("saveBufferRequest"), 1)
  end
end)

test("save_buffer_loop saves the selected voice's loop region", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  load_buffer(1, "/tmp/a.wav"); state_report(context, 1, 1, 8)
  loop_voice(2, 1, 0.25, 0.5)
  S.selected_voice = 2
  context.clear_engine_calls()
  assert_true(save_buffer_loop(1))
  local call = context.calls_named("saveBufferRequest")[1]
  assert_equal(call.args[1], 0)
  assert_true(call.args[2]:match("/strata/%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%-buf1%-loop%.wav$") ~= nil, call.args[2])
  assert_near(call.args[3], 0.25, 1e-9); assert_near(call.args[4], 0.5, 1e-9)
  -- its result flashes the loop wording
  context.save_result((1 * 2) * 8 + 0)
  show_page("BUFFER")
  assert_equal(S.lib.ui_flash.text("hints"), "saved buf 1 loop")
end)

test("save_buffer_loop falls back to the lowest voice on the slot, then the whole slot", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  load_buffer(2, "/tmp/a.wav"); state_report(context, 2, 1, 8)
  loop_voice(4, 2, 0.5, 0.25); loop_voice(6, 2, 0.1, 0.9)
  S.selected_voice = 1
  context.clear_engine_calls()
  assert_true(save_buffer_loop(2))
  local call = context.calls_named("saveBufferRequest")[1]
  assert_equal(call.args[1], 1); assert_near(call.args[3], 0.5, 1e-9); assert_near(call.args[4], 0.25, 1e-9)
  S.voices[4].source = S.constants.SOURCE_SYNTH; S.voices[6].source = S.constants.SOURCE_SYNTH
  context.clear_engine_calls()
  assert_true(save_buffer_loop(2))
  call = context.calls_named("saveBufferRequest")[1]
  assert_equal(call.args[3], 0); assert_equal(call.args[4], 1, "no voice reads the slot: all of it")
  -- an empty slot and an invalid one save nothing
  context.clear_engine_calls()
  assert_equal(save_buffer_loop(3), false); assert_equal(save_buffer_loop(9), false)
  assert_equal(#context.calls_named("saveBufferRequest"), 0)
end)

test("buffers.data saves version 3 with starts; a start that is damaged or not finite loads 0", function()
  local subdir = "data-v2-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  util.make_dir(context.audio_dir)
  local path = context.audio_dir .. "long.wav"
  io.open(path, "w"):close()
  context.audio.register(path, { channels = 2, frames = 48000 * 60, rate = 48000 })
  load_buffer(1, path)
  local_value("S").lib.buffers.set_start(1, 12.0)
  cleanup()
  local saved = context.tab.load(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.version, 3); assert_equal(saved.paths[1], path)
  assert_near(saved.starts[1], 12.0, 1e-9)
  for slot = 2, 8 do assert_equal(saved.starts[slot], 0, "slot " .. slot .. " start") end
  context = load_strata({ data_subdir = subdir })
  local loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1); assert_equal(loads[1].args[2], path); assert_near(loads[1].args[3], 12.0, 1e-9)
  -- a version 2 file without a starts list, or with a damaged one, loads with starts 0
  local file = assert(io.open(context.data_dir .. "strata/buffers.data", "w"))
  file:write(tabutil_text({ version = 2, paths = { path } })); file:close()
  context = load_strata({ data_subdir = subdir })
  loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 1); assert_equal(loads[1].args[3], 0, "no starts: 0")
  file = assert(io.open(context.data_dir .. "strata/buffers.data", "w"))
  file:write(tabutil_text({ version = 2, paths = { path }, starts = { "x" } })); file:close()
  context = load_strata({ data_subdir = subdir })
  assert_equal(context.calls_named("loadBuffer")[1].args[3], 0)
  -- inf and nan read as numbers (lib/data_files.lua, #464): a start that is not finite loads from 0
  file = assert(io.open(context.data_dir .. "strata/buffers.data", "w"))
  file:write(tabutil_text({ version = 2, paths = { path, path, path }, starts = { math.huge, 0 / 0, -math.huge } }))
  file:close()
  context = load_strata({ data_subdir = subdir, before_load = function(started)
    started.audio.register(path, { channels = 2, frames = 48000 * 60, rate = 48000 })  -- the restore clamps
  end })
  loads = context.calls_named("loadBuffer")
  assert_equal(#loads, 3)
  for slot = 1, 3 do assert_equal(loads[slot].args[3], 0, "slot " .. slot .. " loads from 0") end
end)

test("status names what a slot holds, one answer for every reader", function()
  local context = load_strata(); finish_startup(context)
  local buffers_lib = local_value("S").lib.buffers
  local status, is_free = buffers_lib.status, buffers_lib.is_free
  local function every_slot_has_a_status()
    for slot = 1, 8 do assert_true(status(slot) ~= nil, "slot " .. slot .. " has a status") end
  end
  assert_equal(status(1), "empty", "a fresh slot"); assert_true(is_free(1))
  load_buffer(1, "/tmp/a.wav")
  assert_equal(status(1), "loading", "the engine has not confirmed the load"); assert_true(not is_free(1))
  state_report(context, 1, 1, 4)
  assert_equal(status(1), "loaded")
  -- a named load whose length the engine has not reported after the settle time
  load_buffer(2, "/tmp/slow.wav")
  context.set_time(util.time() + 1.1); state_report(context, 2, 1, 0)
  assert_equal(status(2), "unsettled"); assert_true(not is_free(2), "an unsettled load is not free")
  state_report(context, 2, 1, 4)
  assert_equal(status(2), "loaded", "a later report adopts it")
  every_slot_has_a_status()
  -- a replace take, then its timer ends
  params:set("record_feedback", 0)
  record_buffer(3)
  assert_equal(status(3), "recording"); assert_true(not is_free(3))
  wake_buffer_clock(context, 3)
  assert_equal(status(3), "finishing")
  -- playable recordings that wait for the source's level
  params:set("record_feedback", 50); params:set("record_threshold", 6)
  record_buffer(1)
  assert_equal(status(1), "armed")
  context.polls.fire("recordState", -40)   -- slot 1's first recording starts
  assert_equal(status(1), "dub")
  params:set("record_loop", 2)
  record_buffer(4)
  assert_equal(status(4), "armed")
  context.polls.fire("recordState", -43)   -- slot 4's first recording starts
  assert_equal(status(4), "loop")
  -- an armed replace take stopped with K3 finishes, whatever its phase
  params:set("record_feedback", 0); params:set("record_loop", 1)
  record_buffer(5)
  assert_equal(status(5), "armed")
  record_buffer(5)
  assert_equal(status(5), "finishing", "K3 on an armed take: finishing before its canceled report")
  context.polls.fire("recordState", -60)   -- slot 5's first recording is canceled
  assert_equal(status(5), "empty"); assert_true(is_free(5))
  every_slot_has_a_status()
  -- a remembered file missing at start
  local subdir = "status-missing-" .. math.random(1, 1e9)
  context = load_strata({ data_subdir = subdir })
  util.make_dir(context.data_dir .. "strata/")
  local file = assert(io.open(context.data_dir .. "strata/buffers.data", "w"))
  file:write(tabutil_text({ version = 2, paths = { context.audio_dir .. "gone.wav" }, starts = { 0 } })); file:close()
  context = load_strata({ data_subdir = subdir }); finish_startup(context)
  buffers_lib = local_value("S").lib.buffers
  assert_equal(buffers_lib.status(1), "missing"); assert_true(buffers_lib.is_free(1), "a missing file's slot is free")
  assert_equal(buffers_lib.status(0), nil, "slot 0 is out of range"); assert_equal(buffers_lib.status(9), nil)
  assert_true(not buffers_lib.is_free(0) and not buffers_lib.is_free(9), "out of range is never free")
end)

-- buffers.data on disk (#301)

local file_text, write_text, watch_writes = h.file_text, h.write_text, h.watch_writes

-- The names in `opened` that are buffers.data or a file beside it
local function data_writes(opened)
  local found = {}
  for _, name in ipairs(opened) do
    if name:find("buffers.data", 1, true) then table.insert(found, name) end
  end
  return found
end

test("a buffer's file is remembered when it loads, not only at exit; reports that change no path write nothing (#327)",
    function()
  local subdir = "buffers-on-disk-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S = local_value("S")
  local path = context.data_dir .. "strata/buffers.data"
  assert_true(not util.file_exists(path), "no buffers file yet")
  load_buffer(2, "/tmp/drone.wav")
  context.clock.run_for(0.11)   -- the write follows the change by 0.1 s (#566)
  local remembered = S.lib.data_files.read(path)
  assert_true(remembered ~= nil, "buffers.data is written at the load")
  assert_equal(remembered.version, 3); assert_equal(remembered.paths[2], "/tmp/drone.wav")
  -- reports that settle the load, a new length, the periodic repeats: no write
  local restore, opened = watch_writes("buffers.data")
  state_report(context, 2, 1, 4); state_report(context, 2, 1, 4)
  state_report(context, 2, 1, 5)
  restore()
  assert_equal(#data_writes(opened), 0, "a new length is not a new path")
  -- a take that ends has its scratch path at once
  record_buffer(5); wake_buffer_clock(context, 5)
  state_report(context, 5, 0, 4)
  context.clock.run_for(0.11)
  assert_equal(S.lib.data_files.read(path).paths[5], scratch_take_path(5), "the take is remembered when it settles")
  -- a clear is remembered too, and survives a session with no clean exit
  clear_buffer(2)
  context.clock.run_for(0.11)
  assert_equal(S.lib.data_files.read(path).paths[2], "", "a clear is remembered at once")
  load_buffer(3, "/tmp/pad.wav")
  context.clock.run_for(0.11)
  context = load_strata({ data_subdir = subdir })
  assert_equal(#context.calls_named("loadBuffer"), 0, "neither file exists here, so nothing reloads")
  assert_equal(local_value("S").buffers[3].missing_path, "/tmp/pad.wav", "the load before the crash is remembered")
  -- the restore and an exit with nothing new write nothing
  restore, opened = watch_writes("buffers.data")
  cleanup()
  restore()
  assert_equal(#data_writes(opened), 0, "an unchanged buffers.data is not rewritten at exit")
end)

-- 3.9 (#906): buffers.data and samples.data are written by the side files'
-- writer (lib/side_files.lua's writer, as the macros', the matrix's, the
-- gestures' and the sequences' live files are), with the bytes 3.8 wrote:
-- one write after a burst of changes, one at cleanup
-- What 3.8.0 wrote for the burst below (slot 1 /tmp/one-writer-a.wav, its
-- file at tempo 99, and slot 2 /tmp/one-writer-b.wav), and at cleanup (slot
-- 3 /tmp/one-writer-c.wav too, the file at tempo 100)
local ONE_WRITER = {
  buffers_burst = [[return {
-- Table: {1}
{
   ["paths"]={2},
   ["settings"]={3},
   ["starts"]={4},
   ["version"]=3,
},
-- Table: {2}
{
   "/tmp/one-writer-a.wav",
   "/tmp/one-writer-b.wav",
   "",
   "",
   "",
   "",
   "",
   "",
},
-- Table: {3}
{
   false,
   false,
   false,
   false,
   false,
   false,
   false,
   false,
},
-- Table: {4}
{
   0,
   0,
   0,
   0,
   0,
   0,
   0,
   0,
},
}]],
  samples_burst = [[return {
-- Table: {1}
{
   ["files"]={2},
   ["version"]=1,
},
-- Table: {2}
{
   {3},
},
-- Table: {3}
{
   ["path"]="/tmp/one-writer-a.wav",
   ["settings"]={4},
   ["start"]=0,
   ["used"]=1,
},
-- Table: {4}
{
   ["count"]=8,
   ["edited"]=false,
   ["mode"]=1,
   ["normalize"]=false,
   ["sensitivity"]=50,
   ["tempo"]=99,
},
}]],
}
ONE_WRITER.buffers_cleanup = ONE_WRITER.buffers_burst:gsub('"/tmp/one%-writer%-b%.wav",\n   "",',
  '"/tmp/one-writer-b.wav",\n   "/tmp/one-writer-c.wav",')
ONE_WRITER.samples_cleanup = ONE_WRITER.samples_burst:gsub('%["tempo"%]=99', '["tempo"]=100')

test("buffers.data and samples.data are written by the side files' writer (#906)", function()
  local subdir = "one-writer-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S = local_value("S")
  local folder = context.data_dir .. "strata/"
  context.clock.run_for(1)  -- the start's own writes are over
  -- per file: the file each data_files.write of it was called from
  local callers = { ["buffers.data"] = {}, ["samples.data"] = {} }
  local real_write = S.lib.data_files.write
  S.lib.data_files.write = function(path, value)
    local list = callers[path:match("[^/]*$")]
    if list then table.insert(list, (debug.getinfo(2, "S").source:match("lib/[%w_/]+%.lua$")) or "?") end
    return real_write(path, value)
  end
  local restore, opened = watch_writes(".data")
  local function opens(name)
    local count = 0
    for _, path in ipairs(opened) do if path:match("[^/]*$") == name .. ".part" then count = count + 1 end end
    return count
  end
  local ok, problem = pcall(function()
    -- a burst inside 0.1 s: two loads and a file's tempo
    load_buffer(1, "/tmp/one-writer-a.wav"); state_report(context, 1, 1, 4)
    load_buffer(2, "/tmp/one-writer-b.wav"); state_report(context, 2, 1, 4)
    assert_true(S.lib.samples.set(1, "tempo", 99), "slot 1's file takes a tempo")
    assert_equal(opens("buffers.data") + opens("samples.data"), 0, "nothing is written inside the burst")
    context.clock.run_for(0.2)
    assert_equal(opens("buffers.data"), 1, "buffers.data: one write after the burst")
    assert_equal(opens("samples.data"), 1, "samples.data: one write after the burst")
    assert_equal(file_text(folder .. "buffers.data"), ONE_WRITER.buffers_burst, "buffers.data: 3.8's bytes")
    assert_equal(file_text(folder .. "samples.data"), ONE_WRITER.samples_burst, "samples.data: 3.8's bytes")
    -- changes that wait at cleanup: written once each, by the cleanup steps
    load_buffer(3, "/tmp/one-writer-c.wav"); state_report(context, 3, 1, 4)
    assert_true(S.lib.samples.set(1, "tempo", 100))
    cleanup()
    assert_equal(opens("buffers.data"), 2, "buffers.data: one write at cleanup")
    assert_equal(opens("samples.data"), 2, "samples.data: one write at cleanup")
    assert_equal(file_text(folder .. "buffers.data"), ONE_WRITER.buffers_cleanup, "buffers.data at cleanup")
    assert_equal(file_text(folder .. "samples.data"), ONE_WRITER.samples_cleanup, "samples.data at cleanup")
    assert_true(S.buffer_file.save_clock == nil, "no timed write is left")
    context.clock.run_for(1)
    assert_equal(opens("buffers.data") + opens("samples.data"), 4, "nothing is written after cleanup")
    for name, list in pairs(callers) do
      assert_equal(table.concat(list, " "), "lib/side_files.lua lib/side_files.lua",
        name .. ": each write is the side files' writer's")
    end
  end)
  restore()
  S.lib.data_files.write = real_write
  if not ok then error(problem, 0) end
end)

-- 3.7 (design decision 21): buffers.data's floor is version 2 (3.3's);
-- an older file is set aside to its first free backup name, never converted
test("a version 1 buffers.data is set aside; a version 2 loads", function()
  local S
  local audio = data_root .. "buffers-floor-audio/"
  os.execute("mkdir -p '" .. audio .. "'")
  local path = audio .. "drone.wav"
  io.open(path, "w"):close()
  for _, case in ipairs({ { version = 1, loads = false }, { version = 2, loads = true } }) do
    local subdir = "buffers-floor-" .. case.version .. "-" .. math.random(1, 1e9)
    local dir = data_root .. subdir .. "/strata/"
    os.execute("mkdir -p '" .. dir .. "'")
    local text = tabutil_text({ version = case.version, paths = { path }, starts = { 0 } })
    write_text(dir .. "buffers.data", text)
    local context = load_strata({ data_subdir = subdir, before_load = function(started)
      started.audio.register(path, { channels = 2, frames = 48000 * 4, rate = 48000 })
    end })
    S = local_value("S")
    local said = 0
    for _, line in ipairs(context.printed) do
      if line:find("older than version 2", 1, true) then said = said + 1 end
    end
    if case.loads then
      assert_equal(#context.calls_named("loadBuffer"), 1, "version 2: the slot reloads")
      assert_true(not util.file_exists(dir .. "buffers.data.bak"), "version 2: nothing is set aside")
      assert_equal(said, 0, "version 2: nothing said of a floor")
    else
      assert_equal(#context.calls_named("loadBuffer"), 0, "version 1: nothing loads")
      assert_true(not util.file_exists(dir .. "buffers.data"), "version 1: the file is moved")
      assert_equal(file_text(dir .. "buffers.data.bak"), text, "version 1: whole, as buffers.data.bak")
      assert_equal(S.buffer_file.problem, "unreadable", "version 1: SETUP names it")
      assert_equal(said, 1, "version 1: one console line names the floor")
      for number = 1, 9 do
        assert_true(not util.file_exists(dir .. "buffers.data.v1" .. (number > 1 and ("." .. number) or "")),
          "no .v1 copy")
      end
    end
  end
  assert_equal(S.constants.BUFFER_FORMAT_FLOOR, 2, "the floor is version 2")
end)

test("a buffers write that fails keeps the old file and says so; the next change that writes clears it (#301)",
    function()
  local subdir = "buffers-write-fails-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S = local_value("S")
  local path = context.data_dir .. "strata/buffers.data"
  load_buffer(1, "/tmp/one.wav")
  context.clock.run_for(0.11)
  local good = file_text(path)
  assert_true(good ~= nil, "the first load is on disk")
  -- the card fills: every write to buffers.data (or a file beside it) stops at 40 bytes
  local restore = watch_writes("buffers.data", { at = "write", after = 40 })
  load_buffer(2, "/tmp/two.wav")
  context.clock.run_for(0.11)
  assert_equal(file_text(path), good, "the file is byte for byte the last good one")
  assert_equal(S.buffer_file.problem, "not saved")
  local said = { saved = 0, failed = 0 }
  for _, line in ipairs(context.printed) do
    if line:find("buffer paths saved to", 1, true) then said.saved = said.saved + 1 end
    if line:find("error: buffer paths not saved to " .. path, 1, true) then said.failed = said.failed + 1 end
  end
  assert_equal(said.saved, 1, "a failed write never says saved"); assert_equal(said.failed, 1, "it says why")
  cleanup()
  assert_equal(file_text(path), good, "a failed exit save keeps the file too")
  restore()
  context = load_strata({ data_subdir = subdir }); finish_startup(context)
  S = local_value("S")
  restore = watch_writes("buffers.data", { at = "write", after = 40 })
  load_buffer(4, "/tmp/four.wav")
  context.clock.run_for(0.11)
  restore()
  assert_equal(S.buffer_file.problem, "not saved")
  load_buffer(5, "/tmp/five.wav")
  context.clock.run_for(0.11)
  assert_equal(S.buffer_file.problem, nil, "a write that works clears the problem")
  local saved = S.lib.data_files.read(path)
  assert_equal(saved.paths[4], "/tmp/four.wav", "the change the failed write missed went with the next")
  assert_equal(saved.paths[5], "/tmp/five.wav")
end)

test("an unreadable buffers.data is named on the hint row at start and kept under its own name (#463, #466)",
    function()
  local subdir = "buffers-start-flash-" .. math.random(1, 1e9)
  local dir = data_root .. subdir .. "/strata/"
  os.execute("mkdir -p '" .. dir .. "'")
  write_text(dir .. "buffers.data", "return {")
  write_text(dir .. "buffers.data.bak", "an earlier backup")
  local context = load_strata({ data_subdir = subdir })
  local S = local_value("S")
  assert_equal(S.lib.ui_flash.text("hints"), "buffers unreadable (SETUP)")
  assert_equal(file_text(dir .. "buffers.data.bak"), "an earlier backup", "the earlier backup is untouched")
  assert_equal(file_text(dir .. "buffers.data.bak.2"), "return {", "the file has a backup of its own")
  assert_equal(S.buffer_file.problem, "unreadable")
  assert_equal(S.buffer_file.backup, dir .. "buffers.data.bak.2", "the name it was kept under")
  next_frame(context)
  context.clock.run_for(4.1)
  assert_equal(S.lib.ui_flash.text("hints"), nil, "for 4 s")
end)

-- #868: the load's problem and the last write's are two facts; problem,
-- what SETUP reads, is the write's while one failed, else the load's
test("a failed write after a set-aside keeps buffers.data's backup row", function()
  local subdir = "buffers-set-aside-then-write-" .. math.random(1, 1e9)
  local dir = data_root .. subdir .. "/strata/"
  os.execute("mkdir -p '" .. dir .. "'")
  write_text(dir .. "buffers.data", "return {")
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S = local_value("S")
  local function file_rows()
    local texts = {}
    for _, row in ipairs(S.lib.pages_setup.setup_rows()) do
      if row.text and row.text:find("^buffers ") then texts[#texts + 1] = row.text end
      if row.text and row.text:find("buffers.data.bak", 1, true) then texts[#texts + 1] = row.text end
    end
    return table.concat(texts, "|")
  end
  assert_equal(S.buffer_file.load_problem, "unreadable", "set aside at start")
  assert_equal(S.buffer_file.backup, dir .. "buffers.data.bak")
  assert_equal(file_rows(), "buffers unreadable, kept|as buffers.data.bak", "SETUP names the backup")
  -- the card fills: one write fails
  local restore = watch_writes("buffers.data", { at = "write", after = 40 })
  load_buffer(1, "/tmp/one.wav")
  context.clock.run_for(0.11)
  restore()
  assert_equal(S.buffer_file.write_problem, "not saved")
  assert_equal(S.buffer_file.load_problem, "unreadable", "the load's problem stays")
  assert_equal(S.buffer_file.problem, "not saved", "SETUP reads the write's while it fails")
  assert_equal(file_rows(), "buffers file not saved")
  -- the next write works: the backup's row comes back
  load_buffer(2, "/tmp/two.wav")
  context.clock.run_for(0.11)
  assert_equal(S.buffer_file.write_problem, nil, "the write's problem is over")
  assert_equal(S.buffer_file.problem, "unreadable", "the load's problem again")
  assert_equal(file_rows(), "buffers unreadable, kept|as buffers.data.bak", "the backup's row is back")
end)

-- takeWriteFailed (#312): the engine could not write a recording's scratch
-- take. value = record number * 8 + slot index (engine index), as a float
local function take_write_failed_value(slot, number) return -(number * 8.0 + (slot - 1)) end
local function take_state_value(number, state, slot) return -(((number * 4) + state) * 8.0 + (slot - 1)) end

test("a scratch take that cannot be written forgets its path and flashes (#312)", function()
  local subdir = "take-not-written-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context); show_page("BUFFER")
  local S = local_value("S")
  local buffers = local_value("buffers")
  -- slot 3's first recording, a take, settled on its scratch path
  record_buffer(3); wake_buffer_clock(context, 3)
  state_report(context, 3, 0, 4)
  assert_equal(buffers[3].name, "take 3"); assert_equal(buffers[3].path, scratch_take_path(3))
  local printed = #context.printed
  context.polls.fire("takeWriteFailed", take_write_failed_value(3, 1)); next_frame(context)
  assert_equal(buffers[3].path, nil, "no file holds the take")
  assert_equal(buffers[3].name, "take 3", "it is still take 3"); assert_true(buffers[3].loaded, "and still plays")
  assert_equal(local_value("S").lib.ui_flash.text("header"), "take 3 unsaved", "the header says so, on every page (#878)")
  assert_screen_layout(context, "BUFFER page take not saved flash")
  assert_true(printed_since(context, printed):find(scratch_take_path(3), 1, true), "the console names the file")
  save_buffers_to_disk()
  assert_equal(S.lib.data_files.read(context.data_dir .. "strata/buffers.data").paths[3], "",
    "buffers.data names no file for the slot")
  -- record 0 (no recordBuffer has it), another record's number, bad values
  -- and a slot that holds a loaded file change nothing
  load_buffer(5, "/tmp/drone.wav"); state_report(context, 5, 1, 4)
  buffers[5].records_sent = 1
  context.clock.run_for(2); next_frame(context)
  printed = #context.printed
  for _, value in ipairs({ take_write_failed_value(5, 0), take_write_failed_value(5, 1), take_write_failed_value(5, 2),
    take_write_failed_value(3, 2), 0 / 0, math.huge, -1, 41.5 }) do
    local ok, message = pcall(context.polls.fire, "takeWriteFailed", value)
    assert_true(ok, "report " .. tostring(value) .. " raises no error: " .. tostring(message))
  end
  next_frame(context)
  assert_equal(buffers[5].path, "/tmp/drone.wav", "a loaded file keeps its path")
  assert_equal(buffer_hint(context), buffer_record_hints(), "and nothing flashes")
  assert_equal(printed_since(context, printed), "", "or prints")
end)

local function finish_scratch_take(context, slot)
  record_buffer(slot)
  wake_buffer_clock(context, slot)
  state_report(context, slot, local_value("buffers")[slot].loads_sent, 4)
  assert_equal(local_value("buffers")[slot].path, scratch_take_path(slot))
end

test("rejected replacement loads restore the RAM take without persisting its failed scratch path", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  finish_scratch_take(context, 3)
  finish_scratch_take(context, 4)
  load_buffer(4, "/tmp/other.wav")
  load_buffer(3, "/tmp/bad.wav")
  load_buffer(3, "/tmp/also-bad.wav")
  context.polls.fire("takeWriteFailed", take_write_failed_value(3, 1))
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 1))
  assert_equal(buffers[3].path, "/tmp/also-bad.wav", "the newer load stays in front")
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 2))
  context.polls.fire("bufferLoadFailed", load_failed_value(4, 1))
  assert_equal(buffers[3].name, "take 3")
  assert_true(buffers[3].loaded)
  assert_equal(buffers[3].seconds, 4, "the take still plays from RAM")
  assert_true(save_buffers_to_disk())
  local saved = local_value("S").lib.data_files.read(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[3], "", "the failed take is never restored on restart")
  assert_equal(buffers[3].path, nil)
  assert_equal(saved.paths[4], scratch_take_path(4), "the other slot still owns its take")
end)

test("a successful replacement can load the scratch file left by an older take", function()
  local context = load_strata(); finish_startup(context)
  local slot = 3
  finish_scratch_take(context, slot)
  finish_scratch_take(context, slot)
  local path = scratch_take_path(slot)
  load_buffer(slot, path)
  context.polls.fire("takeWriteFailed", take_write_failed_value(slot, 2))
  assert_true(local_value("S").lib.ui_flash.text("header") ~= "take 3 unsaved", "the file load owns the slot")
  state_report(context, slot, 1, 0)
  state_report(context, slot, 1, 2)
  assert_equal(local_value("buffers")[slot].seconds, 2)
  assert_true(save_buffers_to_disk())
  local saved = local_value("S").lib.data_files.read(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[slot], path, "this path belongs to the successful load")
end)

test("a retained previous take can lose its scratch write across the request wrap (#1624)", function()
  local c = load_strata(); finish_startup(c)
  local b = local_value("buffers")[3]
  b.records_sent = 524286
  finish_scratch_take(c, 3)
  assert_equal(b.take_number, 524287)
  params:set("record_sync", 3)
  record_buffer(3)
  assert_equal(b.records_sent, 1)
  c.polls.fire("takeWriteFailed", take_write_failed_value(3, 524287))
  record_buffer(3)
  c.polls.fire("recordState", -((1 * 4 + 3) * 8 + 2))
  state_report(c, 3, b.loads_sent, 4)
  assert_equal(b.take_number, 524287)
  assert_equal(b.path, nil)
  assert_true(b.take_unsaved)
end)

test("an older scratch failure leaves the newer take's rollback path intact", function()
  local context = load_strata(); finish_startup(context)
  finish_scratch_take(context, 3)
  finish_scratch_take(context, 3)
  load_buffer(3, "/tmp/bad.wav")
  context.polls.fire("takeWriteFailed", take_write_failed_value(3, 1))
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 1))
  assert_equal(local_value("buffers")[3].path, scratch_take_path(3))
end)

test("a take that settles after a failed replacement remembers its scratch write failure", function()
  local context = load_strata(); finish_startup(context)
  record_buffer(3)
  wake_buffer_clock(context, 3)
  load_buffer(3, "/tmp/bad.wav")
  context.polls.fire("takeWriteFailed", take_write_failed_value(3, 1))
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 1))
  state_report(context, 3, 1, 4)
  local buffer = local_value("buffers")[3]
  assert_true(buffer.loaded)
  assert_equal(buffer.name, "take 3")
  assert_equal(buffer.path, nil, "the late length report adopts only the RAM audio")
end)

test("a failed load during a dub keeps the file the dub was playing", function()
  local context = load_strata(); finish_startup(context)
  local path = "/tmp/drone.wav"
  load_buffer(3, path)
  state_report(context, 3, 1, 4)
  params:set("record_feedback", 50)
  record_buffer(3)
  context.polls.fire("takeWriteFailed", take_write_failed_value(3, 1))
  load_buffer(3, "/tmp/bad.wav")
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 2))
  assert_equal(local_value("buffers")[3].path, path)
  assert_true(not local_value("buffers")[3].take_unsaved, "the restored file is independent of the dub")
end)

for _, arrival in ipairs({"armed", "load pending", "canceled", "restored"}) do
  test("an older RAM take keeps its write failure through a canceled take: " .. arrival, function()
    local context = load_strata(); finish_startup(context)
    local slot = 5
    local function fail_scratch(at)
      if arrival == at then context.polls.fire("takeWriteFailed", take_write_failed_value(slot, 1)) end
    end
    finish_scratch_take(context, slot)
    params:set("record_sync", 3)
    record_buffer(slot)
    context.polls.fire("recordState", take_state_value(2, 0, slot))
    fail_scratch("armed")
    if arrival == "load pending" then
      load_buffer(slot, "/tmp/bad.wav")
      fail_scratch("load pending")
      context.polls.fire("recordState", take_state_value(2, 3, slot))
      state_report(context, slot, 1, 4)
      context.polls.fire("bufferLoadFailed", load_failed_value(slot, 1))
    else
      record_buffer(slot)
      context.polls.fire("recordState", take_state_value(2, 3, slot))
      fail_scratch("canceled")
      state_report(context, slot, 0, 4)
      fail_scratch("restored")
    end
    local b = local_value("buffers")[slot]
    assert_equal(b.name, "take 5")
    assert_true(b.loaded)
    assert_equal(b.seconds, 4)
    assert_true(save_buffers_to_disk())
    local saved = local_value("S").lib.data_files.read(context.data_dir .. "strata/buffers.data")
    assert_equal(saved.paths[slot], "", "the old recording still owns the restored RAM audio")
  end)
end

test("a failure reported before the take settles, or for an older take, is placed right (#312)", function()
  local context = load_strata(); finish_startup(context)
  local buffers = local_value("buffers")
  -- a take armed by level: its length report has not arrived when "ended"
  -- and the failure do, so the slot is still finishing
  params:set("record_threshold", 3); params:set("record_duration", 4)
  record_buffer(2)
  context.polls.fire("recordState", take_state_value(1, 0, 2))
  context.polls.fire("recordState", take_state_value(1, 1, 2))
  context.polls.fire("recordState", take_state_value(1, 2, 2))
  assert_true(buffers[2].finishing, "the take waits for its length")
  context.polls.fire("takeWriteFailed", take_write_failed_value(2, 1))
  state_report(context, 2, 0, 4)
  assert_equal(buffers[2].name, "take 2"); assert_true(buffers[2].loaded)
  assert_equal(buffers[2].path, nil, "it settles with no file")
  -- a newer take of the slot settles on its scratch path, whatever an older
  -- take's late failure says
  params:set("record_threshold", 1)
  record_buffer(2)
  context.polls.fire("takeWriteFailed", take_write_failed_value(2, 1))
  wake_buffer_clock(context, 2)
  state_report(context, 2, 0, 4)
  assert_equal(buffers[2].name, "take 2"); assert_equal(buffers[2].path, scratch_take_path(2), "the new take has its file")
  context.polls.fire("takeWriteFailed", take_write_failed_value(2, 1))
  assert_equal(buffers[2].path, scratch_take_path(2), "a late report for record 1 leaves record 2's file")
end)

test("the takeWriteFailed poll starts at init and stops at cleanup (#312)", function()
  local context = load_strata(); finish_startup(context)
  local entry = context.polls.polls.takeWriteFailed
  assert_true(entry ~= nil, "the engine registers takeWriteFailed")
  assert_true(entry.running, "it is started"); assert_true(entry.callback ~= nil, "its callback set")
  cleanup()
  assert_true(not entry.running, "cleanup stops it")
end)

-- #522: a saved file's name has the time to the second, so a second save
-- in the same second (or after the clock went back) takes a counter
test("two saves of a slot in one second write two files (#522)", function()
  local context = load_strata(); finish_startup(context)
  local real_date = os.date
  os.date = function(format, ...) if format == "%Y%m%d-%H%M%S" then return "20261110-120000" end return real_date(format, ...) end
  local ok, problem = pcall(function()
    state_report(context, 2, 0, 4)   -- buffer 2 holds 4 s
    local dir = _path.audio .. "strata/"
    assert_true(save_buffer(2)); assert_true(save_buffer(2))
    local saves = context.calls_named("saveBufferRequest")
    assert_equal(saves[1].args[2], dir .. "20261110-120000-buf2.wav")
    assert_equal(saves[2].args[2], dir .. "20261110-120000-buf2-2.wav", "the second save in that second")
    -- a file already there (the clock set back) is never written over, nor a save still in flight
    io.open(dir .. "20261110-120000-buf2-3.wav", "w"):close()
    assert_true(save_buffer(2))
    assert_equal(context.calls_named("saveBufferRequest")[3].args[2], dir .. "20261110-120000-buf2-4.wav")
    -- The first write failed, freeing room for two loop saves.
    context.save_result(save_result_value(2, 1, true))
    -- the loop region's file too
    assert_true(save_buffer_loop(2)); assert_true(save_buffer_loop(2))
    saves = context.calls_named("saveBufferRequest")
    assert_equal(saves[4].args[2], dir .. "20261110-120000-buf2-loop.wav")
    assert_equal(saves[5].args[2], dir .. "20261110-120000-buf2-loop-2.wav")
    -- another slot's names are its own
    state_report(context, 3, 0, 4)
    assert_true(save_buffer(3))
    assert_equal(context.calls_named("saveBufferRequest")[6].args[2], dir .. "20261110-120000-buf3.wav")
    os.remove(dir .. "20261110-120000-buf2-3.wav")
  end)
  os.date = real_date
  assert_true(ok, tostring(problem))
end)

test("six same-second save requests never send a filename twice (#1090)", function()
  local context = load_strata(); finish_startup(context)
  state_report(context, 2, 0, 4)
  local real_date = os.date
  os.date = function(format, ...)
    if format == "%Y%m%d-%H%M%S" then return "20261110-120000" end
    return real_date(format, ...)
  end
  local sent, why = {}, {}
  local ok, problem = pcall(function()
    for i = 1, 6 do sent[i], why[i] = save_buffer(2) end
  end)
  os.date = real_date
  assert_true(ok, tostring(problem))
  local calls = context.calls_named("saveBufferRequest")
  local used = {}
  for _, call in ipairs(calls) do
    local path = call.args[2]
    assert_true(not used[path], "two unfinished saves sent to " .. path)
    used[path] = true
  end
  assert_equal(#calls, 4)
  for i = 1, 4 do assert_true(sent[i]) end
  for i = 5, 6 do assert_equal(sent[i], false); assert_equal(why[i], "save queue full") end
  assert_equal(local_value("buffers")[2].saves_sent, 4)
end)

test("the oldest unresolved save limits its slot across out-of-order reports and new audio (#1090)", function()
  local context = load_strata(); finish_startup(context)
  for slot = 1, 8 do state_report(context, slot, 0, 4) end
  assert_true(save_buffer(2)); assert_true(save_buffer_loop(2))
  assert_true(save_buffer(2)); assert_true(save_buffer_loop(2))
  context.save_result(save_result_value(2, 4, true))
  context.save_result(save_result_value(2, 2))
  context.save_result(save_result_value(2, 2))
  clear_buffer(2); load_buffer(2, "/tmp/other.wav"); state_report(context, 2, 1, 3)
  assert_equal(save_buffer_loop(2), false, "the two holes do not free the oldest reservation")
  for slot = 1, 8 do
    if slot ~= 2 then assert_true(save_buffer(slot), "slot " .. slot .. " advances independently") end
  end
  assert_equal(local_value("buffers")[2].saves_sent, 4)
  context.save_result(save_result_value(2, 1, true))
  assert_true(save_buffer_loop(2)); assert_true(save_buffer(2))
  assert_equal(save_buffer(2), false, "number 3 still holds its reservation")
  context.save_result(save_result_value(2, 3))
  assert_true(save_buffer(2))
  assert_equal(local_value("buffers")[2].saves_sent, 7)
end)

test("the BUFFER gesture and PARAMETERS save trigger show a full save queue (#1090)", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  state_report(context, 1, 0, 4)
  for i = 1, 4 do assert_true(save_buffer(1)) end
  key(1, 1); h.tap(3); key(1, 0); next_frame(context)
  assert_true(h.screen_shows(context, "save queue full"), "BUFFER displays the refusal whole")
  _menu.set_mode(true)
  params:set("buf1_save", 1)
  local trigger = params:lookup_param("buf1_save")
  assert_equal(trigger.name, "buffer 1 save queue full", "PARAMETERS draws the trigger's name")
  assert_equal(#context.calls_named("saveBufferRequest"), 4)
  context.save_result(save_result_value(1, 2))
  assert_equal(trigger.name, "buffer 1 save queue full", "the oldest report is still outstanding")
  context.save_result(save_result_value(1, 1, true))
  assert_equal(trigger.name, "buffer 1 save")
  params:set("buf1_save", 1)
  assert_equal(#context.calls_named("saveBufferRequest"), 5)
  _menu.set_mode(false)
end)

-- #566: buffers.data is written 0.1 s after its last change, never inside
-- a poll callback; cleanup saves what is pending and leaves no clock
local function count_data_writes(S)
  local writes = {n = 0}
  local real_write = S.lib.data_files.write
  S.lib.data_files.write = function(path, value)
    if path:match("buffers%.data$") then writes.n = writes.n + 1 end
    return real_write(path, value)
  end
  writes.restore = function() S.lib.data_files.write = real_write end
  return writes
end

test("a poll report that changes the remembered paths writes buffers.data only after 0.1 s (#566)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local writes = count_data_writes(S)
  context.clock.run_for(1)
  load_buffer(1, "/tmp/late.wav")
  state_report(context, 1, 1, 4)
  assert_equal(writes.n, 0, "no write inside the poll callback")
  context.clock.run_for(0.09)
  assert_equal(writes.n, 0, "none before 0.1 s")
  context.clock.run_for(0.02)
  assert_equal(writes.n, 1, "one write after 0.1 s")
  context.clock.run_for(1)
  assert_equal(writes.n, 1, "nothing more later")
  assert_equal(S.lib.data_files.read(context.data_dir .. "strata/buffers.data").paths[1], "/tmp/late.wav")
  writes.restore()
end)

test("two changes inside 0.1 s write once, with the newest state (#566)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  context.clock.run_for(1)
  local writes = count_data_writes(S)
  load_buffer(1, "/tmp/first.wav"); state_report(context, 1, 1, 4)
  context.clock.run_for(0.05)
  load_buffer(2, "/tmp/second.wav"); state_report(context, 2, 1, 4)
  assert_equal(writes.n, 0, "nothing written yet")
  context.clock.run_for(0.2)
  assert_equal(writes.n, 1, "one write")
  local saved = S.lib.data_files.read(context.data_dir .. "strata/buffers.data")
  assert_equal(saved.paths[1], "/tmp/first.wav"); assert_equal(saved.paths[2], "/tmp/second.wav")
  assert_true(S.buffer_file.save_clock == nil, "no clock pending")
  writes.restore()
end)

test("cleanup with a pending write saves once and leaves no clock (#566)", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  context.clock.run_for(1)
  local writes = count_data_writes(S)
  load_buffer(1, "/tmp/exit.wav"); state_report(context, 1, 1, 4)
  assert_equal(writes.n, 0, "pending")
  cleanup()
  assert_equal(writes.n, 1, "cleanup's save wrote it")
  assert_true(S.buffer_file.save_clock == nil, "no clock left")
  assert_equal(S.lib.data_files.read(context.data_dir .. "strata/buffers.data").paths[1], "/tmp/exit.wav")
  context.clock.run_for(1)
  assert_equal(writes.n, 1, "no write after cleanup")
  writes.restore()
end)

-- 3.7 (design §4.1, ruling 30): buffers.data is version 3, with a take's
-- settings per slot; a version 2 file loads with none
local function settle_take(context, slot, seconds)
  local S = local_value("S")
  params:set("record_feedback", 0); params:set("record_duration", seconds)
  record_buffer(slot); wake_buffer_clock(context, slot)
  state_report(context, slot, S.buffers[slot].loads_sent, seconds)
  assert_equal(S.buffers[slot].name, "take " .. slot)
end

test("a version 2 buffers.data loads with no settings", function()
  local subdir = "buffers-v2-settings-" .. math.random(1, 1e9)
  local dir = data_root .. subdir .. "/strata/"
  os.execute("mkdir -p '" .. dir .. "'")
  local audio = data_root .. subdir .. "/audio/strata/scratch/"
  os.execute("mkdir -p '" .. audio .. "'")
  local take = audio .. "buf2.wav"
  io.open(take, "w"):close()
  -- a settings table in a version 2 file is not read: version 2 had none
  write_text(dir .. "buffers.data", tabutil_text({ version = 2, paths = { "", take }, starts = { 0, 0 },
    settings = { false, { tempo = 100 } } }))
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S = local_value("S")
  assert_equal(context.calls_named("loadBuffer")[1].args[2], take, "the take reloads")
  state_report(context, 2, 1, 4)
  assert_equal(S.lib.samples.tempo(2), nil, "no settings")
  assert_true(not util.file_exists(dir .. "buffers.data.v2"), "no copy is kept")
  S.lib.samples.set(2, "tempo", 90)
  cleanup()
  local saved = context.tab.load(dir .. "buffers.data")
  assert_equal(saved.version, 3, "written as version 3")
  assert_equal(saved.settings[2].tempo, 90)
end)

test("buffers.data is version 3 with a take's settings", function()
  local subdir = "buffers-v3-settings-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S = local_value("S")
  settle_take(context, 2, 4); settle_take(context, 4, 2)
  S.lib.samples.set(2, "tempo", 100); S.lib.samples.set(2, "key", 57)
  S.lib.samples.set(2, "markers", { 0, 9600, 48000 }); S.lib.samples.set(2, "frames", 192000)
  S.lib.samples.set(2, "rate", 48000)
  load_buffer(1, "/tmp/file.wav"); state_report(context, 1, 1, 3)
  S.lib.samples.set(1, "tempo", 120)  -- a file's: samples.data, not buffers.data
  util.make_dir(context.audio_dir .. "strata/scratch/")
  for _, slot in ipairs({ 2, 4 }) do io.open(scratch_take_path(slot), "w"):close() end
  context.clock.run_for(0.11)
  local path = context.data_dir .. "strata/buffers.data"
  local saved = context.tab.load(path)
  assert_equal(saved.version, 3)
  assert_equal(saved.settings[2].tempo, 100); assert_equal(saved.settings[2].key, 57)
  assert_equal(#saved.settings[2].markers, 3); assert_equal(saved.settings[2].markers[2], 9600)
  assert_equal(saved.settings[1], false, "a file's settings are not the slot's")
  assert_equal(saved.settings[4], false, "a take at its defaults")
  for slot = 5, 8 do assert_equal(saved.settings[slot], false, "slot " .. slot) end
  cleanup()
  context = load_strata({ data_subdir = subdir }); finish_startup(context)
  S = local_value("S")
  state_report(context, 2, 1, 4); state_report(context, 4, 1, 2)
  assert_equal(S.lib.samples.tempo(2), 100, "restored with its take")
  assert_equal(S.lib.samples.settings(2).markers[3], 48000)
  assert_equal(S.lib.samples.settings(2).frames, 192000)
  -- a damaged record loads with no settings, and the paths still load
  local text = tabutil_text({ version = 3, paths = { "", scratch_take_path(2) }, starts = { 0, 0 },
    settings = { false, { tempo = 1000, key = "x" } } })
  cleanup()
  write_text(path, text)
  context = load_strata({ data_subdir = subdir }); finish_startup(context)
  S = local_value("S")
  assert_equal(#context.calls_named("loadBuffer"), 1, "the take reloads")
  state_report(context, 2, 1, 4)
  assert_equal(S.lib.samples.tempo(2), nil, "a damaged record is dropped")
  assert_true(not util.file_exists(path .. ".bak"), "the file is not set aside")
end)


-- 3.9 (#903): the "buffer slots" invariant holds a remembered missing file
-- and a restore: a missing path is only a path (no file held, not loaded),
-- and a restore marks only a load awaiting the engine. Each state is put
-- in by hand, one at a time
test("the buffer slots invariant: a missing path holds no file, a restore awaits the engine (#903)", function()
  local context = load_strata(); finish_startup(context)
  h.allow_broken_invariants("each line is broken by hand")
  local buffers = local_value("buffers")
  -- this invariant's lines only (a hand-made missing slot is still bound)
  local function broken()
    local lines = {}
    for _, line in ipairs(h.check_invariants()) do
      if line:find("buffer slots: ", 1, true) == 1 then lines[#lines + 1] = line end
    end
    return table.concat(lines, "; ")
  end
  load_buffer(1, "/tmp/one.wav"); state_report(context, 1, 1, 4)
  assert_equal(broken(), "", "a loaded file holds")
  buffers[1].missing_path = "/x/gone.wav"
  assert_equal(broken(), "buffer slots: slot 1 remembers the missing /x/gone.wav but holds /tmp/one.wav (loaded true)")
  buffers[1].path = nil
  assert_equal(broken(), "buffer slots: slot 1 remembers the missing /x/gone.wav but holds nil (loaded true)")
  buffers[1].loaded = false
  assert_equal(broken(), "", "a missing path alone holds")
  buffers[2].restoring = true
  assert_equal(broken(), "buffer slots: slot 2 is restoring but awaits no report (confirm_since nil)")
  buffers[2].restoring = false
  assert_equal(broken(), "")
end)


-- 3.9 (2a's review): a failed long load whose undo puts back a state with
-- no check (an empty slot, a restore's) ends the check's notice clock: no
-- notice is left on a slot that checks nothing
test("a checking load that fails ends its notice clock (#903)", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 120, 48000}
  load_buffer(2, "/tmp/long.wav")
  assert_equal(S.buffers[2].checking_from, 0, "checking, over an empty slot")
  assert_equal(S.lib.record.clock_role(2), "notice", "its notice waits")
  context.polls.fire("bufferLoadFailed", load_failed_value(2, 1))
  assert_equal(S.lib.buffers.status(2), "empty", "the empty slot is back")
  assert_equal(S.lib.record.clock_role(2), nil, "and no notice is left")
end)

-- #980: a long load's check, then four bad loads back to back (the fourth
-- would push the checked load out of the tracked list), failing in the
-- order sent, then the checked load's own failure: it ends the check
-- whatever was loaded after it, over an empty slot and over a file
test("a checked load's failure ends its check whatever was loaded after it", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 120, 48000}
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  for _, case in ipairs({ {slot = 1, before = nil}, {slot = 2, before = "/tmp/old.wav"} }) do
    local slot, first = case.slot, 1
    if case.before then
      load_buffer(slot, case.before); state_report(context, slot, 1, 8)
      assert_equal(S.lib.buffers.status(slot), "loaded", "the file settled")
      first = 2
    end
    load_buffer(slot, "/tmp/long.wav")
    assert_equal(buffers[slot].checking_load, first, "the long load is checked")
    local last = first + tracked
    for number = first + 1, last do load_buffer(slot, "/tmp/bad" .. number .. ".wav") end
    for number = first + 1, last do context.polls.fire("bufferLoadFailed", load_failed_value(slot, number)) end
    assert_equal(buffers[slot].checking_load, first, "the last failure gives the check back")
    assert_equal(S.lib.record.clock_role(slot), "notice", "and its notice")
    context.polls.fire("bufferLoadFailed", load_failed_value(slot, first))
    assert_equal(buffers[slot].checking_load, nil, "the check's own failure ends it")
    assert_equal(buffers[slot].checking_from, nil)
    assert_equal(S.lib.record.clock_role(slot), nil, "and its notice")
    if case.before then
      assert_equal(S.lib.buffers.status(slot), "loaded", "the file the check replaced is back")
      assert_equal(buffers[slot].name, "old.wav"); assert_equal(buffers[slot].path, case.before)
    else
      assert_equal(S.lib.buffers.status(slot), "empty", "the empty slot the check replaced is back")
    end
    assert_equal(#buffers[slot].pending_loads, 0, "no load is left to fail")
  end
end)

-- #980's bound: the tracked list keeps every load being checked and at
-- most tracked_loads others, so after chained long loads it holds them all
-- while their checks run and returns to tracked_loads once the checks end
-- and further loads follow (an unchecked load is still dropped at the bound)
test("the tracked loads return to their bound after chained checks", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  local chained = 2 * tracked
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 120, 48000}
  local function numbers()
    local list = {}
    for _, load in ipairs(buffers[1].pending_loads) do list[#list + 1] = load.number end
    return table.concat(list, " ")
  end
  for _ = 1, chained do load_buffer(1, "/tmp/long.wav") end
  assert_equal(#buffers[1].pending_loads, chained, "every load being checked is kept while the checks run")
  load_buffer(1, "/tmp/short.wav")
  assert_equal(#buffers[1].pending_loads, chained + 1, "a short load sent while they run drops none of them")
  -- the short load fails, giving the last long load's check back; then
  -- that load's length ends the check, in every snapshot (#399)
  context.polls.fire("bufferLoadFailed", load_failed_value(1, buffers[1].loads_sent))
  assert_equal(buffers[1].checking_load, chained, "the last long load checks again")
  state_report(context, 1, buffers[1].loads_sent, 120)
  assert_equal(buffers[1].checking_load, nil, "the check is over")
  assert_equal(#buffers[1].pending_loads, chained, "nothing is dropped until the next load")
  for _ = 1, 3 do load_buffer(1, "/tmp/short.wav") end
  assert_equal(#buffers[1].pending_loads, tracked, "back to the bound once the checks have ended")
  -- (the failed short load's entry is gone: the last long load's is the oldest)
  assert_equal(numbers(), chained .. " " .. table.concat({chained + 2, chained + 3, chained + 4}, " "),
    "the newest loads still tracked, oldest first")
  load_buffer(1, "/tmp/short.wav")
  assert_equal(#buffers[1].pending_loads, tracked, "an unchecked load is still dropped at the bound")
  local newest = {}
  for number = buffers[1].loads_sent - tracked + 1, buffers[1].loads_sent do newest[#newest + 1] = number end
  assert_equal(numbers(), table.concat(newest, " "), "the oldest went")
end)

-- The bound is exact: a load kept only because a tracked snapshot names it
-- goes once that snapshot is dropped. A long load, then short loads: the
-- first short one's snapshot holds the check; once it is dropped, nothing
-- names the long load, which goes too
test("a check no tracked load would give back is dropped with the bound", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  context.audio.files["/tmp/long.wav"] = {2, 48000 * 120, 48000}
  load_buffer(1, "/tmp/long.wav")
  assert_equal(buffers[1].checking_load, 1, "the long load is checked")
  for _ = 1, tracked do load_buffer(1, "/tmp/short.wav") end
  assert_equal(#buffers[1].pending_loads, tracked + 1, "the first short load's snapshot keeps the check")
  load_buffer(1, "/tmp/short.wav")
  assert_equal(#buffers[1].pending_loads, tracked, "dropping that snapshot drops the check it named")
  assert_equal(buffers[1].pending_loads[1].number, 3, "the long load and the first short one are gone")
end)

-- #980's twin: a restore (its own load not checked), then four bad loads
-- back to back (the fourth pushes the restore's own out of the tracked
-- list), failing in the order sent, then the restore's own failure, late
-- (its server read failed after the fade, the slot emptied): the slot is
-- empty with no path, as a tracked restore's failure leaves it, and the
-- next buffers.data write no longer names the failed restore
test("a forgotten restore's failure empties the slot as a tracked one's does (#980)", function()
  local subdir = "forgotten-restore-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  util.make_dir(context.audio_dir)
  local corrupt = context.audio_dir .. "corrupt.wav"
  io.open(corrupt, "w"):close()
  load_buffer(4, corrupt)
  cleanup()
  context = load_strata({ data_subdir = subdir })
  local S, buffers = local_value("S"), local_value("buffers")
  assert_true(buffers[4].restoring, "the file is restored")
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  for number = 2, tracked + 1 do load_buffer(4, "/tmp/bad" .. number .. ".wav") end
  for number = 2, tracked + 1 do context.polls.fire("bufferLoadFailed", load_failed_value(4, number)) end
  assert_true(buffers[4].restoring, "the last failure gives the restore back")
  assert_equal(buffers[4].path, corrupt)
  assert_equal(#buffers[4].pending_loads, 0, "its own load forgotten in flight")
  -- a repeated report of a later load's failure is not the restore's
  -- (load 1, init's first load of the slot): it changes nothing
  context.polls.fire("bufferLoadFailed", load_failed_value(4, tracked + 1))
  assert_true(buffers[4].restoring, "a repeated failure leaves the restore waiting")
  assert_equal(buffers[4].path, corrupt); assert_equal(S.lib.buffers.status(4), "loading")
  context.clock.run_for(0.11)
  local path = context.data_dir .. "strata/buffers.data"
  local restore, opened = watch_writes("buffers.data")
  context.polls.fire("bufferLoadFailed", load_failed_value(4, 1, true))
  assert_equal(S.lib.buffers.status(4), "empty", "the restore's own failure empties the slot")
  assert_equal(buffers[4].name, "empty"); assert_equal(buffers[4].path, nil)
  assert_true(not buffers[4].restoring, "no longer restoring"); assert_equal(buffers[4].confirm_since, nil)
  assert_equal(params:get("buf4_file"), _path.audio, "the file param is back at its starting folder")
  context.clock.run_for(0.11)
  restore()
  assert_true(#data_writes(opened) > 0, "buffers.data is written")
  assert_equal(S.lib.data_files.read(path).paths[4], "", "and no longer names the failed restore")
  context.set_time(util.time() + 5); state_report(context, 4, buffers[4].loads_sent, 0)
  assert_equal(S.lib.buffers.status(4), "empty", "a later 0 s settles nothing")
end)

-- #1035 (#980's other case): a plain load (a.wav, load 1, over an empty
-- slot), then four quick loads of missing files, the fourth pushing a.wav's
-- out of the tracked list, failing in the order sent (each rejected at
-- its command: emptied 0): the last one's undo gives a.wav back, awaiting
-- its read, with no load tracked. Then a.wav's own failure, late (its
-- server read failed after the fade, the slot emptied and nothing applied
-- since: emptied 1): the slot is empty, as a tracked load's emptied
-- failure leaves it, never `unsettled` under a.wav's name
test("a plain load pushed out of the tracked loads is undone by its own failure (#1035)", function()
  local subdir = "forgotten-load-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  load_buffer(3, "/tmp/a.wav")
  for number = 2, tracked + 1 do load_buffer(3, "/tmp/missing" .. number .. ".wav") end
  for number = 2, tracked + 1 do context.polls.fire("bufferLoadFailed", load_failed_value(3, number)) end
  assert_equal(buffers[3].path, "/tmp/a.wav", "the last failure gives a.wav back")
  assert_equal(S.lib.buffers.status(3), "loading", "awaiting its read")
  assert_equal(#buffers[3].pending_loads, 0, "its own load forgotten in flight")
  context.clock.run_for(0.11)
  local path = context.data_dir .. "strata/buffers.data"
  assert_equal(S.lib.data_files.read(path).paths[3], "/tmp/a.wav", "buffers.data names a.wav while it waits")
  context.set_time(util.time() + 2)   -- the failures' flashes have lapsed (no report came meanwhile)
  assert_equal(S.lib.ui_flash.text("header"), nil, "no flash before a.wav's own failure")
  local restore, opened = watch_writes("buffers.data")
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 1, true))
  assert_equal(S.lib.buffers.status(3), "empty", "a.wav's own failure empties the slot")
  assert_equal(buffers[3].name, "empty"); assert_equal(buffers[3].path, nil)
  assert_equal(buffers[3].confirm_since, nil, "nothing left to settle")
  assert_equal(params:get("buf3_file"), _path.audio, "the file param is back at its starting folder")
  assert_equal(S.lib.ui_flash.text("header"), "buf 3 load failed", "the header says so (#878)")
  context.clock.run_for(0.11)
  restore()
  assert_true(#data_writes(opened) > 0, "buffers.data is written")
  assert_equal(S.lib.data_files.read(path).paths[3], "", "and no longer names a.wav")
  context.set_time(util.time() + 5); state_report(context, 3, buffers[3].loads_sent, 0)
  assert_equal(S.lib.buffers.status(3), "empty", "a later 0 s settles nothing")
end)

-- #1035's other side: a.wav's read superseded by b.wav's, which took effect
-- in the engine before a.wav's read failed, so the engine reports a.wav's
-- failure with emptied 0 (the slot no longer a.wav's to empty). With four
-- failing loads after b.wav (pushing a.wav's and b.wav's out, b.wav given
-- back with no load tracked) or between the two (b.wav tracked), a.wav's
-- late failure changes nothing: the slot keeps b.wav, whose own read
-- then settles it
test("a superseded load's late failure leaves the load that superseded it (#1035)", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  for slot, order in ipairs({ "after", "between" }) do
    local function failing_loads()
      local first = buffers[slot].loads_sent + 1
      for number = first, first + tracked - 1 do load_buffer(slot, "/tmp/missing" .. number .. ".wav") end
      for number = first, first + tracked - 1 do context.polls.fire("bufferLoadFailed", load_failed_value(slot, number)) end
    end
    load_buffer(slot, "/tmp/a.wav")
    if order == "between" then failing_loads() end
    load_buffer(slot, "/tmp/b.wav")
    if order == "after" then failing_loads() end
    assert_equal(buffers[slot].path, "/tmp/b.wav", order .. ": b.wav is shown")
    assert_equal(#buffers[slot].pending_loads, order == "after" and 0 or 1, order .. ": b.wav tracked or not")
    context.polls.fire("bufferLoadFailed", load_failed_value(slot, 1, false))
    assert_equal(S.lib.buffers.status(slot), "loading", order .. ": a.wav's failure leaves b.wav awaiting its read")
    assert_equal(buffers[slot].name, "b.wav", order); assert_equal(buffers[slot].path, "/tmp/b.wav", order)
    assert_equal(params:get("buf" .. slot .. "_file"), "/tmp/b.wav", order .. ": the file param keeps b.wav")
    state_report(context, slot, buffers[slot].loads_sent, 3)
    assert_equal(S.lib.buffers.status(slot), "loaded", order .. ": b.wav's own read settles it")
    assert_equal(buffers[slot].name, "b.wav", order)
  end
end)

-- #1040 (1): #1035's sequence, but a.wav's read fails more than
-- confirm_seconds after its load: a 0 s report under the newest load's
-- number has settled the given-back a.wav `unsettled` first. Its own late
-- failure (emptied 1) still empties the slot, as it does before the settle
test("a plain load forgotten and settled unsettled is undone by its own late failure (#1040)", function()
  local subdir = "forgotten-settled-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  load_buffer(3, "/tmp/a.wav")
  for number = 2, tracked + 1 do load_buffer(3, "/tmp/missing" .. number .. ".wav") end
  for number = 2, tracked + 1 do context.polls.fire("bufferLoadFailed", load_failed_value(3, number)) end
  assert_equal(#buffers[3].pending_loads, 0, "a.wav given back, its own load forgotten in flight")
  context.set_time(util.time() + 2); state_report(context, 3, buffers[3].loads_sent, 0)
  assert_equal(S.lib.buffers.status(3), "unsettled", "a 0 s past confirm_seconds settles a.wav unsettled")
  assert_equal(buffers[3].confirm_since, nil); assert_equal(buffers[3].settled_empty, "load")
  context.clock.run_for(0.11)
  local path = context.data_dir .. "strata/buffers.data"
  local restore, opened = watch_writes("buffers.data")
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 1, true))
  assert_equal(S.lib.buffers.status(3), "empty", "a.wav's own failure empties the slot")
  assert_equal(buffers[3].name, "empty"); assert_equal(buffers[3].path, nil)
  assert_equal(buffers[3].settled_empty, false, "nothing left to adopt")
  assert_equal(params:get("buf3_file"), _path.audio, "the file param is back at its starting folder")
  assert_equal(S.lib.ui_flash.text("header"), "buf 3 load failed", "the header says so (#878)")
  context.clock.run_for(0.11)
  restore()
  assert_true(#data_writes(opened) > 0, "buffers.data is written")
  assert_equal(S.lib.data_files.read(path).paths[3], "", "and no longer names a.wav")
  state_report(context, 3, buffers[3].loads_sent, 3)
  assert_equal(S.lib.buffers.status(3), "empty", "a later report of audio adopts nothing")
end)

-- #1040: a repeat of that failure (the engine's poll sends its last value
-- again at a value request, CronePoll's requestValue, which Lua's
-- poll:update() makes) after a take has settled in the slot: the slot
-- tracks no load and awaits nothing, but holds the take, which is kept
test("a repeated emptied failure of a forgotten load leaves a take recorded since (#1040)", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  load_buffer(3, "/tmp/a.wav")
  for number = 2, tracked + 1 do load_buffer(3, "/tmp/missing" .. number .. ".wav") end
  for number = 2, tracked + 1 do context.polls.fire("bufferLoadFailed", load_failed_value(3, number)) end
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 1, true))
  assert_equal(S.lib.buffers.status(3), "empty", "a.wav's own failure empties the slot")
  record_buffer(3); wake_buffer_clock(context, 3)          -- a replace take, its timer ended
  state_report(context, 3, buffers[3].loads_sent, 2)
  assert_equal(S.lib.buffers.status(3), "loaded", "the take settled")
  assert_equal(#buffers[3].pending_loads, 0, "no load tracked"); assert_equal(buffers[3].confirm_since, nil)
  context.set_time(util.time() + 2)                        -- the failure's flash has lapsed
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 1, true))
  assert_equal(S.lib.buffers.status(3), "loaded", "the repeat leaves the take")
  assert_equal(buffers[3].name, "take 3"); assert_equal(buffers[3].path, scratch_take_path(3))
  assert_equal(S.lib.ui_flash.text("header"), nil, "and flashes nothing")
end)

-- #1040: #980's restore, given back by four bad loads, then settled
-- `unsettled` by a 0 s report past confirm_seconds (restoring cleared,
-- settled_empty "restore") before its own late failure (load 1, emptied):
-- the slot is empty and buffers.data no longer names the restore
test("a forgotten restore settled unsettled is undone by its own late failure (#1040)", function()
  local subdir = "forgotten-restore-settled-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  util.make_dir(context.audio_dir)
  local corrupt = context.audio_dir .. "corrupt.wav"
  io.open(corrupt, "w"):close()
  load_buffer(4, corrupt)
  cleanup()
  context = load_strata({ data_subdir = subdir })
  local S, buffers = local_value("S"), local_value("buffers")
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  for number = 2, tracked + 1 do load_buffer(4, "/tmp/bad" .. number .. ".wav") end
  for number = 2, tracked + 1 do context.polls.fire("bufferLoadFailed", load_failed_value(4, number)) end
  assert_true(buffers[4].restoring, "the last failure gives the restore back")
  context.set_time(util.time() + 2); state_report(context, 4, buffers[4].loads_sent, 0)
  assert_equal(S.lib.buffers.status(4), "unsettled", "a 0 s past confirm_seconds settles the restore")
  assert_true(not buffers[4].restoring, "no longer restoring"); assert_equal(buffers[4].settled_empty, "restore")
  context.clock.run_for(0.11)
  local path = context.data_dir .. "strata/buffers.data"
  local restore, opened = watch_writes("buffers.data")
  context.polls.fire("bufferLoadFailed", load_failed_value(4, 1, true))
  assert_equal(S.lib.buffers.status(4), "empty", "the restore's own failure empties the slot")
  assert_equal(buffers[4].path, nil); assert_equal(buffers[4].settled_empty, false, "nothing left to adopt")
  assert_equal(params:get("buf4_file"), _path.audio, "the file param is back at its starting folder")
  context.clock.run_for(0.11)
  restore()
  assert_true(#data_writes(opened) > 0, "buffers.data is written")
  assert_equal(S.lib.data_files.read(path).paths[4], "", "and no longer names the restore")
end)

-- #1040 (2): a.wav (load m) pushed out of the tracked loads while the load
-- sent right after it is still tracked, the oldest: a.wav's own failure
-- (emptied 1) is spliced into that load's `previous`, as a tracked one's
-- is, so once every later load has failed the slot is empty, never
-- `unsettled` under a.wav's name. Two ways: four missing files sent
-- inside one report's round trip (their rejections come after a.wav's
-- failure); and, in the next test, a long checked file then four missing
-- ones, all inside a.wav's fade and read (their rejections come first,
-- giving the check back; then a.wav's failure; then the check's)
test("a plain load pushed out while the next is still tracked is undone by its own failure (#1040)", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  load_buffer(1, "/tmp/a.wav")
  for number = 2, tracked + 1 do load_buffer(1, "/tmp/missing" .. number .. ".wav") end
  assert_equal(buffers[1].pending_loads[1].number, 2, "a.wav's load pushed out, the next one the oldest")
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 1, true))
  assert_equal(buffers[1].path, "/tmp/missing" .. (tracked + 1) .. ".wav", "the newest load is still shown")
  for number = 2, tracked + 1 do context.polls.fire("bufferLoadFailed", load_failed_value(1, number)) end
  assert_equal(S.lib.buffers.status(1), "empty", "round trip: the slot is empty once every later load has failed")
  assert_equal(buffers[1].path, nil); assert_equal(params:get("buf1_file"), _path.audio)
  context.set_time(util.time() + 2); state_report(context, 1, buffers[1].loads_sent, 0)
  assert_equal(S.lib.buffers.status(1), "empty", "round trip: a later 0 s settles nothing")
end)

test("a plain load pushed out by a checked load and four rejected ones is undone by its own failure (#1040)", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  context.audio.files["/tmp/long1.wav"] = {2, 48000 * 120, 48000}
  load_buffer(2, "/tmp/a.wav")
  load_buffer(2, "/tmp/long1.wav")
  assert_equal(buffers[2].checking_load, 2, "long1 is checked")
  for number = 3, tracked + 2 do load_buffer(2, "/tmp/missing" .. number .. ".wav") end
  for number = 3, tracked + 2 do context.polls.fire("bufferLoadFailed", load_failed_value(2, number)) end
  assert_equal(buffers[2].checking_load, 2, "the last rejection gives long1's check back")
  assert_equal(#buffers[2].pending_loads, 1, "long1 alone is tracked: a.wav's load was pushed out")
  context.polls.fire("bufferLoadFailed", load_failed_value(2, 1, true))
  assert_equal(buffers[2].checking_load, 2, "a.wav's failure leaves long1's check running")
  context.polls.fire("bufferLoadFailed", load_failed_value(2, 2))
  assert_equal(S.lib.buffers.status(2), "empty", "checked: long1's failure gives back the empty slot")
  assert_equal(buffers[2].path, nil); assert_equal(params:get("buf2_file"), _path.audio)
  assert_equal(S.lib.record.clock_role(2), nil, "no notice left")
end)

-- #1040 (2), what the rule refuses. Its splice is exact only for the load
-- sent right after the failed one, over the failed load's own state:
-- (a) 6m's sequence: a.wav, b.wav (good, taking effect after a.wav's
-- read failed, so a.wav's failure is emptied), then four missing files:
-- b.wav's load is the one pushed out last, so a.wav's failure names a
-- load two below the oldest tracked and changes nothing; b.wav comes back
-- and its own audio settles it. (b) a replace take recorded and stopped
-- between a.wav and the next load (the engine had both after a.wav's
-- read failed): that load replaced the take, which can still complete
-- (#890), so its `previous` stays the adoptable empty slot. (c) a.wav's
-- failure not emptied (b.wav took effect first): nothing changes, no flash
test("a forgotten load's failure is spliced only into the load sent right after it, over its own state (#1040)", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local tracked = S.lib.buffers.BUFFER_SETTLE.tracked_loads
  -- (a)
  load_buffer(1, "/tmp/a.wav"); load_buffer(1, "/tmp/b.wav")
  for number = 3, tracked + 2 do load_buffer(1, "/tmp/missing" .. number .. ".wav") end
  assert_equal(buffers[1].pending_loads[1].number, 3, "a.wav's and b.wav's loads pushed out")
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 1, true))
  for number = 3, tracked + 2 do context.polls.fire("bufferLoadFailed", load_failed_value(1, number)) end
  assert_equal(S.lib.buffers.status(1), "loading", "(a): b.wav comes back, awaiting its read")
  assert_equal(buffers[1].path, "/tmp/b.wav", "(a)")
  state_report(context, 1, buffers[1].loads_sent, 3)
  assert_equal(S.lib.buffers.status(1), "loaded", "(a): b.wav's own audio settles it")
  -- (b)
  load_buffer(2, "/tmp/a.wav")
  record_buffer(2); record_buffer(2)                                  -- a replace take, stopped: finishing
  assert_true(buffers[2].finishing, "(b): the take is finishing")
  load_buffer(2, "/tmp/missing.wav")
  assert_equal(buffers[2].pending_loads[1].number, 2, "(b): the take emptied the list; the next load is the oldest")
  context.polls.fire("bufferLoadFailed", load_failed_value(2, 1, true))
  context.polls.fire("bufferLoadFailed", load_failed_value(2, 2))
  assert_equal(S.lib.buffers.status(2), "unsettled", "(b): the stopped take awaits its outcome before Fill")
  assert_equal(buffers[2].settled_empty, "take", "(b): adoptable")
  state_report(context, 2, buffers[2].loads_sent, 2)
  assert_equal(S.lib.buffers.status(2), "loaded", "(b): the take completed: adopted")
  assert_equal(buffers[2].name, "take 2", "(b)")
  -- (c)
  load_buffer(3, "/tmp/a.wav"); load_buffer(3, "/tmp/b.wav")
  for number = 3, tracked + 1 do load_buffer(3, "/tmp/missing" .. number .. ".wav") end
  for number = 3, tracked + 1 do context.polls.fire("bufferLoadFailed", load_failed_value(3, number)) end
  assert_equal(buffers[3].pending_loads[1].number, 2, "(c): b.wav's load is the oldest tracked")
  context.set_time(util.time() + 2)   -- the failures' flashes have lapsed
  context.polls.fire("bufferLoadFailed", load_failed_value(3, 1, false))
  assert_equal(S.lib.ui_flash.text("header"), nil, "(c): no flash")
  assert_equal(buffers[3].pending_loads[1].previous.path, "/tmp/a.wav", "(c): b.wav's load still replaced a.wav")
  state_report(context, 3, buffers[3].loads_sent, 3)
  assert_equal(S.lib.buffers.status(3), "loaded", "(c): b.wav's own audio settles it")
end)

-- #1016: a synced replace take armed over a.wav; long1.wav (checked)
-- cancels it at its command; bad.wav fails at once, giving long1's check
-- back; then long1's check fails. The engine's rejection re-reports the
-- slot's length (the take had not prepared it: a.wav's audio) under
-- long1's own number just before the failure (rejectLoad; it named
-- bad.wav's, the newest, before #1016's fix, which ended the given-back
-- check and bound long1 for that moment, forgetting the grid's bank
-- pick). Nothing of long1 survives the window: no save, no engine send of
-- its bind left standing, no buffers.data or samples.data write naming
-- it, the slot back as it was
test("a given-back check that canceled a take and is rejected leaves nothing of its load (#1016)", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local subdir = "given-back-reject-" .. math.random(1, 1e9)
  local context = load_strata({ data_subdir = subdir }); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local NUM_BUFFERS = local_value("NUM_BUFFERS")
  context.audio.files["/tmp/long1.wav"] = {2, 48000 * 120, 48000}
  params:set("v1_source", 2)  -- voice 1 reads buffer 1, running
  if not S.voices[1].active then toggle_voice(1) end
  load_buffer(1, "/tmp/a.wav"); state_report(context, 1, 1, 4)
  assert_equal(S.lib.buffers.status(1), "loaded")
  -- a.wav's record: its key (the bind's rootNote) and 20 slices, voice 1
  -- playing them, its grid's bank 2 picked (a bind forgets a pick its
  -- slot's slices no longer reach)
  assert_true(S.lib.samples.set(1, "key", 48), "a.wav's key")
  local markers = {}
  for n = 1, 20 do markers[n] = (n - 1) * 9600 end
  assert_true(S.lib.samples.set(1, "frames", 4 * 48000) and S.lib.samples.set(1, "rate", 48000)
    and S.lib.samples.set(1, "markers", markers), "a.wav's 20 slices")
  params:set("v1_slices", 2)
  local positions = S.lib.positions
  positions.strip_key(1, 1, 2, 1); positions.strip_key(1, 1, 2, 0)
  assert_equal(positions.bank(1, 1), 2, "grid 1 shows voice 1's bank 2")
  local record = S.lib.samples.settings(1)
  local function record_report(state)
    context.polls.fire("recordState", -((buffers[1].records_sent * 4 + state) * NUM_BUFFERS))
  end
  params:set("record_sync", 3)
  record_buffer(1); record_report(0)                                 -- armed, unprepared
  context.clock.run_for(0.2)
  local restore, opened = watch_writes("strata/")
  context.clear_engine_calls()
  load_buffer(1, "/tmp/long1.wav")                                   -- load 2, checked
  assert_equal(buffers[1].checking_load, 2)
  record_report(3); state_report(context, 1, 1, 4)                   -- the command's cancel, under load 1
  load_buffer(1, "/tmp/bad.wav")                                     -- load 3
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 3))
  assert_equal(buffers[1].checking_load, 2, "bad.wav's failure gives long1's check back")
  -- the window: the rejection's re-report, then long1's failure
  local before = #context.engine_calls
  state_report(context, 1, 2, 4)
  assert_equal(buffers[1].checking_load, 2, "the re-report ends no check")
  assert_true(not S.lib.samples.is_bound(1) or S.lib.samples.settings(1) == record, "and binds nothing")
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 2))
  local window = {}
  for index = before + 1, #context.engine_calls do window[#window + 1] = context.engine_calls[index] end
  context.clock.run_for(0.2)
  restore()
  assert_equal(#context.calls_named("saveBufferRequest"), 0, "no save")
  for _, name in ipairs(opened) do
    local text = file_text(name) or ""
    assert_true(not text:find("long1", 1, true), name .. " never names long1.wav")
  end
  for _, name in ipairs({"buffers.data", "samples.data"}) do
    local text = file_text(context.data_dir .. "strata/" .. name) or ""
    assert_true(not text:find("long1", 1, true), name .. " does not name long1.wav")
  end
  assert_equal(S.lib.buffers.status(1), "loaded", "the slot is back as it was")
  assert_equal(buffers[1].name, "a.wav"); assert_equal(buffers[1].path, "/tmp/a.wav")
  assert_equal(params:get("buf1_file"), "/tmp/a.wav")
  assert_true(S.lib.samples.settings(1) == record, "bound to a.wav's record")
  assert_equal(positions.bank(1, 1), 2, "grid 1 still shows voice 1's bank 2")
  -- every send in the window stands as a bind of a.wav sends it
  context.clear_engine_calls()
  S.lib.samples.bind(1)
  local bound = {}
  for _, call in ipairs(context.engine_calls) do
    bound[call.name .. " " .. tostring(call.args[1]) .. " " .. tostring(call.args[2])] = call
  end
  local last = {}
  for _, call in ipairs(window) do last[call.name .. " " .. tostring(call.args[1]) .. " " .. tostring(call.args[2])] = call end
  assert_true(next(window) ~= nil, "the window sends the binds' rootNote and scaleNote")
  for key, call in pairs(last) do
    assert_true(bound[key] ~= nil, key .. ": the window sends only what a bind sends")
    assert_equal(table.concat(call.args, " "), table.concat(bound[key].args, " "), key .. ": the window's last send")
  end
end)

-- #1016's other half: the re-report under a given-back check's own number
-- is what its failure's undo reads. A synced take that prepared the slot
-- (0 s) just before long1's command reached the engine, a preparation
-- reported under load 1 and so ignored: the cancel left the slot empty,
-- and only the rejection's re-report, under long1's number, says so
test("a given-back check's rejection gives its failure the length its cancel left (#1016)", function()
  h.write_performance_active({ tier = "high", buffer_seconds = 300, max_grains = 128, history_seconds = 60,
    reason = "high: setting" })
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  local NUM_BUFFERS = local_value("NUM_BUFFERS")
  context.audio.files["/tmp/long1.wav"] = {2, 48000 * 120, 48000}
  load_buffer(1, "/tmp/a.wav"); state_report(context, 1, 1, 4)
  params:set("record_sync", 3)
  record_buffer(1); context.polls.fire("recordState", -((buffers[1].records_sent * 4) * NUM_BUFFERS))
  load_buffer(1, "/tmp/long1.wav")                                   -- load 2, checked
  state_report(context, 1, 1, 0)                                     -- the preparation, under load 1
  context.polls.fire("recordState", -((buffers[1].records_sent * 4 + 3) * NUM_BUFFERS))
  state_report(context, 1, 1, 0)                                     -- the cancel's length, under load 1
  load_buffer(1, "/tmp/bad.wav")                                     -- load 3
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 3))
  assert_equal(buffers[1].checking_load, 2, "long1's check is given back")
  local device = context.grid.plug(1, 16, 16)
  S.lib.grid_core.set_page(1, S.constants.GRID_PAGES.sources)
  local refreshes = device.refresh_count
  state_report(context, 1, 2, 0)                                     -- the rejection's re-report
  assert_equal(buffers[1].checking_load, 2, "which ends no check")
  assert_equal(buffers[1].seconds, 0, "its seconds are kept")
  assert_true(device.refresh_count > refreshes, "and the grid's buffer page redrawn with them")
  context.polls.fire("bufferLoadFailed", load_failed_value(1, 2))
  assert_equal(S.lib.buffers.status(1), "empty", "the prepared take had emptied the slot")
  assert_equal(buffers[1].path, nil); assert_equal(buffers[1].settled_empty, "take", "its take still adoptable")
  assert_true(not S.lib.samples.is_bound(1), "unbound")
end)

-- The "buffer slots" invariant: a notice clock runs only while the slot
-- checks a load
test("the buffer slots invariant: a notice clock only while a load is checked (#903)", function()
  local context = load_strata(); finish_startup(context)
  h.allow_broken_invariants("the line is broken by hand")
  local S = local_value("S")
  local function broken() return table.concat(h.check_invariants(), "; ") end
  S.lib.record.run_slot_clock(4, "notice", 30, function() end)
  assert_equal(broken(), "buffer slots: slot 4 runs a check's notice clock but checks no load")
  S.lib.record.cancel_timer(4)
  assert_equal(broken(), "")
end)


-- The "buffer slots" invariant: a slot whose take could not be written
-- (take_unsaved) names a path only while it still records (a dub over a
-- file keeps the file's path until it ends); once it settles, no path
test("the buffer slots invariant: a path with take_unsaved only while recording (#903)", function()
  local context = load_strata(); finish_startup(context)
  h.allow_broken_invariants("the line is broken by hand")
  local buffers = local_value("buffers")
  local function broken() return table.concat(h.check_invariants(), "; ") end
  load_buffer(1, "/tmp/one.wav"); state_report(context, 1, 1, 4)
  buffers[1].take_unsaved = true
  assert_equal(broken(), "buffer slots: slot 1 has an unsaved take but names the path /tmp/one.wav")
  buffers[1].path = nil
  assert_equal(broken(), "", "an unsaved take with no path holds")
end)


-- #878: a failure of a load, a take's write or a save goes to the header
-- flash, which shows on every page (a grid key, a poll or a param brings it
-- while any page is up); never to BUFFER's hint row, which shows on BUFFER
-- alone. Its texts fit the header's flash room whole
test("load failed, take not saved and a save's failure flash on every page", function()
  local context = load_strata(); finish_startup(context)
  local S, buffers = local_value("S"), local_value("buffers")
  load_buffer(4, "/tmp/keep.wav"); state_report(context, 4, 1, 4)
  local function shows(text, where)
    next_frame(context)
    assert_equal(S.lib.ui_flash.text("header"), text, where .. ": the header flash")
    assert_true(h.screen_shows(context, text), where .. ": drawn whole")
    assert_equal(S.lib.ui_flash.slots.hints.text, nil, where .. ": not BUFFER's hint flash")
    assert_screen_layout(context, where)
    S.lib.ui_flash.start("header", nil)
  end
  for page = 1, #h.PAGE_TITLES do
    show_page(page)
    local where = h.PAGE_TITLES[page]
    load_buffer(2, "/tmp/bad.wav")
    context.polls.fire("bufferLoadFailed", load_failed_value(2, buffers[2].loads_sent))
    shows("buf 2 load failed", where .. " load failed")
    record_buffer(3); wake_buffer_clock(context, 3); state_report(context, 3, 0, 4)
    context.polls.fire("takeWriteFailed", take_write_failed_value(3, buffers[3].records_sent))
    shows("take 3 unsaved", where .. " take not saved")
    save_buffer(4)
    context.save_result(save_result_value(4, buffers[4].saves_sent, true))
    shows("buf 4 save failed", where .. " save failed")
  end
end)

-- #878 review: a save's failure ends only its own saving flash in the hint
-- row, never another the player raised since (a random file into slot 2)
test("a save's failure ends only its own saving flash", function()
  local context = load_strata(); finish_startup(context); show_page("BUFFER")
  local S, buffers = local_value("S"), local_value("buffers")
  local folder = context.audio_dir .. "fail-flash/"
  util.make_dir(folder); io.open(folder .. "pad.wav", "w"):close()
  S.lib.files.note_chosen(folder .. "x.wav")
  load_buffer(1, "/tmp/keep.wav"); state_report(context, 1, 1, 4)
  key(1, 1); h.tap(3); key(1, 0)                     -- ALT+K3: save slot 1
  assert_equal(S.lib.ui_flash.text("hints"), "saving buf 1")
  assert_true(S.lib.files.random_into(2), "a random file into slot 2")
  assert_equal(S.lib.ui_flash.text("hints"), "buf 2: pad.wav")
  context.save_result(save_result_value(1, buffers[1].saves_sent, true)); next_frame(context)
  assert_equal(S.lib.ui_flash.text("header"), "buf 1 save failed", "the failure in the header")
  assert_equal(S.lib.ui_flash.text("hints"), "buf 2: pad.wav", "slot 2's flash stays")
  -- its own saving flash still showing ends with it (a loop save too)
  key(1, 1); key(3, 1); context.set_time(util.time() + 0.7); key(3, 0); key(1, 0)
  assert_equal(S.lib.ui_flash.text("hints"), "saving buf 1 loop")
  context.save_result(save_result_value(1, buffers[1].saves_sent, true)); next_frame(context)
  assert_equal(S.lib.ui_flash.text("hints"), nil, "its own saving flash ends")
end)

end
