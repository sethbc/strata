-- lib/scan.lua
-- A buffer voice's scan modes and tempo follow (3.7 design §2.3, §2.4,
-- decision 3; S.lib.scan): the voice-param record scan, with v<i>_scan_mode
-- (wrap, bounce, one shot: the engine's scanMode, the index less 1) and
-- v<i>_follow (off, stretch, repitch), two discrete scene fields and rows in
-- a buffer voice's synth section. A following voice reading a slot whose
-- file has a tempo (S.lib.samples.tempo) scales its scan by ratio = clock
-- tempo / file tempo (an engine factor on v<i>_buf_scan), and under repitch
-- its read rate too (followRate, clamped to FOLLOW.rate_min-rate_max): the
-- LFO clock's step hook sends a ratio that moved by more than
-- FOLLOW.ratio_threshold, and once a bar syncs the engine's scan to the
-- playhead (engine.syncScan: only this module calls it). pass_seconds tells
-- a one-shot note how long its region plays. The follow rate is worked out,
-- never a param, a scene field or a PSET value. See docs/notes/lua/scan.md.

return function(S)
  local M = {}
  local NUM_VOICES = S.constants.NUM_VOICES
  local FOLLOW = S.constants.FOLLOW
  M.FOLLOW = FOLLOW

  -- The record's names: its param keys, their options and VOICE section,
  -- the engine's grain params and the factor's key on v<i>_buf_scan
  M.SCAN = {
    mode_key = "scan_mode", follow_key = "follow", section = "synth",
    modes = {"wrap", "bounce", "one shot"}, follows = {"off", "stretch", "repitch"},
    mode_engine = "scanMode", rate_engine = "followRate", factor_key = "follow",
  }
  local SCAN = M.SCAN
  -- scan_mode's and follow's option indices
  M.MODE = {wrap = 1, bounce = 2, one_shot = 3}
  local MODE = M.MODE
  M.FOLLOWS = {off = 1, stretch = 2, repitch = 3}
  local FOLLOWS = M.FOLLOWS

  local function valid_voice(voice_idx)
    return type(voice_idx) == "number" and voice_idx >= 1 and voice_idx <= NUM_VOICES and voice_idx % 1 == 0
  end

  local function param_id(voice_idx, key) return "v" .. voice_idx .. "_" .. key end

  -- The send keys of a voice's follow rate, Repitch region and bar sync: each holds a
  -- space, so no param id can be one, and starts "v<i>_", so a voice's
  -- sync and start drop a value of theirs still waiting for the budget
  -- (lib/engine_sync.lua's forget_sent_voice_values). Their engine senders
  -- are below
  local function rate_key(voice_idx) return "v" .. voice_idx .. "_follow rate" end
  local function repitch_key(voice_idx) return "v" .. voice_idx .. "_repitch region" end
  local function sync_key(voice_idx) return "v" .. voice_idx .. "_scan sync" end

  local function finite_positive(value)
    return type(value) == "number" and value == value and value > 0 and value < math.huge
  end

  -- A voice's scan mode, an index of SCAN.modes (wrap for any other voice)
  function M.mode(voice_idx)
    if not valid_voice(voice_idx) then return MODE.wrap end
    return params:get(param_id(voice_idx, SCAN.mode_key))
  end

  local function follow_of(voice_idx) return params:get(param_id(voice_idx, SCAN.follow_key)) end

  -- The file tempo of the slot a voice reads (S.lib.samples.tempo), nil
  -- for none
  local function file_tempo(voice_idx)
    local tempo = S.lib.samples.tempo(voice_buffer_slot(voice_idx))
    if finite_positive(tempo) then return tempo end
    return nil
  end

  -- The clock's tempo for timing (60 / beat_seconds_now, as the clocked
  -- LFOs and the synced delay read it), nil for one that gives no length
  local function clock_tempo()
    local tempo = 60 / S.lib.params_setup.beat_seconds_now()
    if finite_positive(tempo) then return tempo end
    return nil
  end

  -- Whether a voice follows the tempo: a buffer voice whose follow is not
  -- off, reading a slot whose file has a tempo
  function M.following(voice_idx)
    return valid_voice(voice_idx) and voice_uses_buffer(voice_idx) and follow_of(voice_idx) ~= FOLLOWS.off
      and file_tempo(voice_idx) ~= nil and clock_tempo() ~= nil
  end

  -- clock tempo / file tempo for a following voice, else 1
  function M.ratio(voice_idx)
    if not M.following(voice_idx) then return 1 end
    return clock_tempo() / file_tempo(voice_idx)
  end

  -- Whether a buffer voice's follow is stretch, with or without a tempo
  -- to follow (sliced Stretch's state, #1901)
  function M.follows_stretch(voice_idx)
    return valid_voice(voice_idx) and voice_uses_buffer(voice_idx) and follow_of(voice_idx) == FOLLOWS.stretch
  end

  -- The scan the buffer reader will actually receive. A full voice sync
  -- temporarily forgets sent values; its first scan still carries the factor.
  function M.stretch_scan(voice)
    if not valid_voice(voice) or not voice_uses_buffer(voice) or follow_of(voice) ~= FOLLOWS.stretch
      or M.mode(voice) ~= MODE.one_shot or not M.following(voice) then return nil end
    local id = param_id(voice, "buf_scan")
    local factor = S.lib.engine_sync.engine_factor(id)
    local speed = S.engine_param_values[id] or S.voices[voice].values.buf_scan * factor
    if not finite_positive(speed) then return nil end
    -- Unity prewarms the source before an unannounced tempo change. A
    -- manual scan at file tempo, or one that cancels the follow factor,
    -- leaves the player's original placement alone.
    if speed == 1 and factor ~= 1 then return nil end
    if speed ~= 1 and M.ratio(voice) == 1 then return nil end
    return speed
  end

  -- The read rate's factor: the ratio clamped to rate_min-rate_max under
  -- repitch, else 1
  local function followed_rate(voice_idx)
    if not M.following(voice_idx) or follow_of(voice_idx) ~= FOLLOWS.repitch then return 1, 0 end
    return util.clamp(M.ratio(voice_idx), FOLLOW.rate_min, FOLLOW.rate_max), 1
  end

  function M.rate(voice_idx)
    local rate = followed_rate(voice_idx)
    return rate
  end

  -- #1368: the slot length the engine's live readers scan by. While a slot
  -- reads 0 s (a load's gap before its length, a clear, a replace take) the
  -- engine's slotGrainReader keeps the last valid length (validFrames, a
  -- Gate on bufFrames > 0; bufferChanged sends them bufFrames 0 without
  -- bufRateScale, so their rate scale stays too) and scans on, silent, at
  -- the old speed: a slot that held audio counts its last length here
  -- until a new one
  local last_seconds = {}
  function M.scan_seconds(slot)
    local buffer = S.buffers[slot]
    local seconds = buffer and buffer.seconds or 0
    if seconds > 0 then
      last_seconds[slot] = seconds
      return seconds
    end
    return last_seconds[slot] or 0
  end

  -- #1379: the readers the engine started while their slot read 0 s. Such
  -- a reader has no valid length to keep (validFrames starts at 0), and
  -- its scan waits for one (slotGrainReader): waiting[voice][note_slot] is
  -- true from its start (reader_started: note slot 1 the own grain synth,
  -- from lib/playheads.lua's grain-restart hook; 2 and up an extra note's
  -- synth, from lib/notes.lua) until the slot's next length
  -- (slot_length_changed); a reader live before a gap is never waiting
  local NOTE_SLOTS = S.constants.NOTE_SLOTS
  local waiting = {}
  for voice_idx = 1, NUM_VOICES do waiting[voice_idx] = {} end

  local function valid_note_slot(note_slot)
    return type(note_slot) == "number" and note_slot >= 1 and note_slot <= NOTE_SLOTS and note_slot % 1 == 0
  end

  -- Whether the engine's slot reads 0 s as far as Lua can know: its
  -- reported 0 s, or an unchecked load over audio before its zero report
  -- (lib/buffers.lua's awaiting_zero: the engine zeroes the slot in that
  -- load's command). A checked load zeroes it when its check ends, which
  -- Lua learns only from the report
  local function reads_empty(buffer)
    return buffer ~= nil and ((buffer.seconds or 0) <= 0 or buffer.awaiting_zero == true)
  end

  local function voice_buffer(voice_idx)
    return voice_uses_buffer(voice_idx) and S.buffers[voice_buffer_slot(voice_idx)] or nil
  end

  -- The engine started a new synth for a voice's note slot (1 its own
  -- grain synth): it waits for a length while the buffer slot it reads
  -- reads 0 s (reads_empty)
  function M.reader_started(voice_idx, note_slot)
    if not valid_voice(voice_idx) or not valid_note_slot(note_slot) then return end
    waiting[voice_idx][note_slot] = reads_empty(voice_buffer(voice_idx)) or nil
  end

  -- A marked reader waits while its slot still reads 0 s: a load that
  -- fails before the engine zeroes the slot (awaiting_zero ends, the old
  -- length kept) leaves the engine's reader with that length, so the mark
  -- no longer counts
  function M.waiting(voice_idx, note_slot)
    return valid_voice(voice_idx) and valid_note_slot(note_slot) and waiting[voice_idx][note_slot] == true
      and reads_empty(voice_buffer(voice_idx))
  end

  -- Signed passes per second, matching slotScanPhase: freeze and hold stop
  -- the automatic scan, while scrub moves in spans per second. With
  -- note_slot (the reader: 1 the own grain synth, 2 and up an extra note's)
  -- a reader still waiting for a length has no automatic scan (#1379)
  function M.span_rate(voice_idx, fraction, note_slot)
    local slot = voice_buffer_slot(voice_idx)
    local seconds = fraction * M.scan_seconds(slot)
    local rate = S.lib.positions.scrub_rate(voice_idx)
    if note_slot and M.waiting(voice_idx, note_slot) then seconds = 0 end
    if seconds > 0 and not S.lib.freeze.is_frozen(voice_idx) and not S.lib.positions.scan_held(voice_idx) then
      rate = rate + engine_param_value(param_id(voice_idx, "buf_scan")) / seconds
    end
    return rate
  end

  -- Seconds to cross one span at the current speed, or nil while
  -- stationary; note_slot as span_rate's (nil: the voice's scan, whatever
  -- any reader waits for)
  function M.pass_seconds(voice_idx, fraction, note_slot)
    if not valid_voice(voice_idx) or not voice_uses_buffer(voice_idx) or type(fraction) ~= "number" then return nil end
    if M.mode(voice_idx) ~= MODE.one_shot then return nil end
    local rate = M.span_rate(voice_idx, fraction, note_slot)
    if rate ~= 0 then return 1 / math.abs(rate), rate end
    return nil, 0
  end

  -- #1302: a voice's scan rate changed (its scan, an offset or factor on
  -- it, its loop, freeze, the hold, the glide): the playhead and every held
  -- one-shot pass are brought up to now at the rate they last saw, each
  -- contained, so the time before the change counts at the old rate however
  -- late the next step comes. Called after the change
  local rate_change_errors = {playheads = {}, notes = {}}
  function M.rate_changed(voice_idx)
    if not valid_voice(voice_idx) then return end
    S.lib.ui_frame.contained_call(rate_change_errors.playheads, voice_idx, "scan rate estimate",
      S.lib.playheads.rate_changed, voice_idx)
    S.lib.ui_frame.contained_call(rate_change_errors.notes, voice_idx, "scan rate pass estimate",
      S.lib.notes.passes_rate_changed, voice_idx)
  end

  -- #1336: a slot's length (S.buffers[slot].seconds: span_rate's span in
  -- seconds, as the engine's slotScanSpeed reads the slot's frames)
  -- changed: every buffer voice reading the slot is told, after the change
  -- (lib/buffers.lua's and lib/record.lua's writes of it call this; a
  -- write of 0 leaves the rate at the last length, scan_seconds). #1379: a
  -- length above 0 ends the wait of every reader on the slot, before the
  -- notice, so the time before it counts at the rate each last saw (0
  -- while waiting) and the pass runs from the length's arrival
  function M.slot_length_changed(slot)
    M.scan_seconds(slot)
    local buffer = S.buffers[slot]
    local arrived = buffer ~= nil and (buffer.seconds or 0) > 0
    for voice_idx = 1, NUM_VOICES do
      if voice_buffer_slot(voice_idx) == slot then
        if arrived then waiting[voice_idx] = {} end
        M.rate_changed(voice_idx)
      end
    end
  end

  -- The engine values a voice's scan rate reads (lib/engine_sync.lua tells
  -- engine_value_changed of every one it stores): v<i>_buf_scan (its
  -- edits, the matrix's and the LFOs' offsets, tempo follow's factor) and
  -- the loop, the span of a pass without a region
  local rate_inputs = {}
  for voice_idx = 1, NUM_VOICES do
    for _, key in ipairs({"buf_scan", "loop_start", "loop_length"}) do rate_inputs[param_id(voice_idx, key)] = voice_idx end
  end
  function M.engine_value_changed(id)
    local voice_idx = rate_inputs[id]
    if voice_idx then M.rate_changed(voice_idx) end
    if S.lib.slices then S.lib.slices.stretch_value_changed(id) end
  end

  -- A freeze's hooks run after the change: so does the notice
  S.register_freeze_change(function(voice_idx) M.rate_changed(voice_idx) end)

  -- What each voice's engine was last given: its scan factor and its rate
  local applied = {}
  for voice_idx = 1, NUM_VOICES do applied[voice_idx] = {ratio = 1, rate = 1, repitch = 0} end

  local function send_rate(voice_idx)
    S.lib.engine_sync.send_engine_value(rate_key(voice_idx), M.rate(voice_idx))
  end

  -- A value that moved by more than ratio_threshold of itself from the one
  -- last given, or that came back to 1 (at once, exactly)
  local function moved(value, last)
    return math.abs(value - last) > FOLLOW.ratio_threshold * value or (value == 1 and last ~= 1)
  end

  -- Give a voice's engine its ratio (the factor on buf_scan, which resends
  -- the scan) and its rate when they moved: the rate at once (a follow
  -- change) or through the round robin (the step hook)
  local function settle(voice_idx, at_once)
    local ratio, last = M.ratio(voice_idx), applied[voice_idx]
    local rate, repitch = followed_rate(voice_idx)
    if repitch ~= last.repitch then
      last.repitch = repitch
      S.lib.engine_sync.send_engine_value(repitch_key(voice_idx), repitch)
    end
    if moved(ratio, last.ratio) then
      last.ratio = ratio
      S.lib.engine_sync.set_engine_factor(SCAN.factor_key, param_id(voice_idx, "buf_scan"), ratio)
    end
    if moved(rate, last.rate) then
      last.rate = rate
      if at_once then
        send_rate(voice_idx)
      else
        S.lib.lfos.mark_due(rate_key(voice_idx), function() send_rate(voice_idx) end)
      end
    end
    S.lib.slices.prepare_stretch(voice_idx)
  end

  -- Marker edits and a first hit can precede the next follow-clock tick.
  function M.sync_stretch(voice)
    if valid_voice(voice) and follow_of(voice) == FOLLOWS.stretch then settle(voice, true) end
  end

  -- The bar sync's voices: running, following, in wrap or bounce, with no
  -- scan hold, no glide and no freeze (design §2.4)
  local function syncable(voice_idx)
    return S.voices[voice_idx].active and M.following(voice_idx) and M.mode(voice_idx) ~= MODE.one_shot
      and not S.lib.positions.scan_held(voice_idx) and S.lib.positions.scrub_rate(voice_idx) == 0
      and not S.lib.freeze.is_frozen(voice_idx)
  end

  local function send_sync(voice_idx)
    -- Queue the correction itself. Its phase belongs to the delivery tick.
    S.lib.engine_sync.send_engine_value(sync_key(voice_idx), true)
  end

  -- The bar the beat was in at the last step (nil before the first)
  local last_bar
  local function bar_sync()
    local bar = math.floor(clock.get_beats() / FOLLOW.bar_beats)
    local crossed = last_bar ~= nil and bar ~= last_bar
    last_bar = bar
    if not crossed then return end
    for voice_idx = 1, NUM_VOICES do
      if syncable(voice_idx) then
        S.lib.lfos.mark_due(sync_key(voice_idx), function() send_sync(voice_idx) end)
      end
    end
  end

  -- Every LFO step: each voice's ratio and rate, inside deferrable (a
  -- moved ratio's scan, like the rate, waits for the budget when the
  -- window is full: design §2.4, "marked due"), then the bar sync
  S.lib.lfos.on_step(function()
    S.lib.engine_sync.deferrable(function()
      for voice_idx = 1, NUM_VOICES do settle(voice_idx, false) end
    end)
    bar_sync()
  end)

  -- A voice whose source changes (a user's switch, running or stopped; a
  -- running voice's grain restart, a scene's switch included) settles at
  -- once: one that leaves its buffer stops following before its sync sends
  -- the scan, and none starts with an old factor
  S.register_source_change(function(voice_idx) settle(voice_idx, true) end)
  S.register_grain_restart(function(voice_idx) settle(voice_idx, true) end)
  -- #739: a recall's source switch runs no source-change hook; a voice it
  -- leaves stopped settles at once (it sends nothing: the factor is stored
  -- for its next start). A running voice settles through its sync's grain
  -- restart, one the recall starts through its voiceOn
  S.register_scene_applied({name = "scan", fn = function()
    for voice_idx = 1, NUM_VOICES do
      if not S.voices[voice_idx].active then settle(voice_idx, true) end
    end
  end})

  -- The senders, each sending only while its voice runs
  for voice_idx = 1, NUM_VOICES do
    S.lib.engine_sync.add_voice_sender(voice_idx, repitch_key(voice_idx), function(on)
      engine.setGrainParam(voice_idx - 1, "repitchRegion", on)
    end)
    S.lib.engine_sync.add_voice_sender(voice_idx, rate_key(voice_idx), function(rate)
      engine.setGrainParam(voice_idx - 1, SCAN.rate_engine, rate)
    end)
    S.lib.engine_sync.add_voice_sender(voice_idx, sync_key(voice_idx), function()
      engine.syncScan(voice_idx - 1, S.lib.playheads.phase(voice_idx))
    end, function() return syncable(voice_idx) end)
  end

  local function buffer_voice(voice_idx) return valid_voice(voice_idx) and voice_uses_buffer(voice_idx) end

  -- VOICE's layout tests and page renders: each voice on buffer 1, the
  -- cursor on its follow row
  local layout_states = {}
  for voice_idx = 1, NUM_VOICES do
    table.insert(layout_states, {
      name = string.format("v%d buffer follow", voice_idx),
      setup = function()
        S.selected_voice = voice_idx
        params:set(param_id(voice_idx, "source"), S.constants.SOURCE_SYNTH + 1)
        S.lib.pages_voice.place_cursor(S.lib.pages_voice.row_of(param_id(voice_idx, SCAN.follow_key)))
      end,
    })
  end

  local record
  record = {
    name = "scan",
    count = 2,
    add = function(voice_idx)
      -- the engine's mode change never restarts its scan: the restart
      -- follows the mode (S.lib.positions, so the playhead restarts too)
      S.lib.params_setup.add_voice_param(voice_idx, record, SCAN.mode_key, {
        type = "option",
        name = "scan mode",
        options = SCAN.modes,
        default = MODE.wrap,
        action = function() S.lib.positions.restart_scan(voice_idx) end,
      })
      -- a voice that stops following gets its factor and rate back at once
      S.lib.params_setup.add_voice_param(voice_idx, record, SCAN.follow_key, {
        type = "option",
        name = "follow",
        options = SCAN.follows,
        default = FOLLOWS.off,
        action = function() settle(voice_idx, true) end,
      })
    end,
    grain_keys = {
      [SCAN.mode_key] = {name = SCAN.mode_engine, value = function(option) return option - 1 end},
    },
    -- every voice sync carries the follow rate
    sync = function(voice_idx)
      local rate, repitch = followed_rate(voice_idx)
      applied[voice_idx].rate = rate
      applied[voice_idx].repitch = repitch
      if voice_uses_buffer(voice_idx) then engine.setGrainParam(voice_idx - 1, "repitchRegion", repitch) end
      engine.setGrainParam(voice_idx - 1, SCAN.rate_engine, rate)
    end,
    scene_defaults = {[SCAN.mode_key] = MODE.wrap, [SCAN.follow_key] = FOLLOWS.off},
    discrete = {[SCAN.mode_key] = {1, #SCAN.modes}, [SCAN.follow_key] = {1, #SCAN.follows}},
    voice_rows = {
      section = SCAN.section,
      rows = {SCAN.mode_key, SCAN.follow_key},
      when = function(voice_idx) return buffer_voice(voice_idx) end,
    },
    layout_states = layout_states,
    fader = false,
  }
  S.register_voice_params(record)

  return M
end
