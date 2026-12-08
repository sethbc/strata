-- lib/record.lua
-- Recording: record_buffer, the take timers (S.buffer_record_clocks) and
-- how a take settles, moved out of lib/buffers.lua. The slots themselves,
-- the polls' decoding and settle_buffer_slot stay in lib/buffers.lua. The
-- recordBuffer arguments come from the record params (3.3).
-- finish_buffer_take is also S.finish_buffer_take, where the tests reach it.

return function(S)
  local M = {}
  local STATE_ARMED, STATE_RECORDING, STATE_ENDED, STATE_CANCELED = 0, 1, 2, 3
  local NUM_BUFFERS = S.constants.NUM_BUFFERS
  -- All four record states in all eight slots fit exactly in a float32.
  local MAX_RECORD_NUMBER = math.floor(2^24 / (4 * NUM_BUFFERS)) - 1
  local BUFFER_SETTLE = S.lib.buffers.BUFFER_SETTLE

  -- per slot: the id of the slot's one clock (the tests and the cleanup
  -- order test read it as an id, plan ruling 10), a clock helper's (#870)
  -- in one of three roles: "take" (the timer that ends a replace take),
  -- "fallback" (a take's settle, or a playable recording's end, with no
  -- report from the engine) or "notice" (lib/buffers.lua's notice for a
  -- long load's check, start_check_notice). A load, clear, recording or
  -- cleanup ends whichever runs
  S.buffer_record_clocks = {}
  -- per slot: that clock's handle and role, beside its id
  local slot_clocks = {}
  -- per slot, while a take records: what S.lib.record.state reports
  local takes = {}
  -- per slot: a take kept after the slot stopped recording it, so a late
  -- report of it is still followed (recover_retained_take; #1382, #1395)
  -- and a rejected load or a write failure still finds it. A take enters
  -- it in five ways: a settle of a replace take whose "ended" has not
  -- come or whose length is still needed (end_take(slot, true)); a dub's
  -- fallback (start_playable_fallback); the gate's loss verdict
  -- (recording_lost, #1414); an armed replacement's stop estimate (the
  -- fallback in finish_buffer_take, #1692); a rejected load that gives
  -- back a completed replacement whose length is still to come
  -- (kept_length_after_load, #1712). It is forgotten by a load or a clear
  -- (end_take, #1647), a new recording (record_buffer), cleanup
  -- (stop_all), its revival or a terminal that retires it
  -- (recover_retained_take) and the acceptance of its final length
  -- (accepts_finishing_length)
  local settled_takes = {}
  -- per slot: the replace take whose cancel left kept_state, while it does
  -- (#2090: the gate's verdict on the load it was sent right after reaches it)
  local canceled_takes = {}
  -- per slot: the clock's tempo at the start of its newest recording made
  -- with record_sync on (3.7: the take's tempo once it ends), else nil
  local synced_tempos = {}

  -- The one place the slot's clock is set: its handle and role, and its id
  -- in S.buffer_record_clocks (nil handle: none)
  local function set_slot_clock(slot, handle, role)
    slot_clocks[slot] = handle and {handle = handle, role = role} or nil
    S.buffer_record_clocks[slot] = handle and handle.id or nil
  end

  -- The role of the slot's clock ("take", "fallback" or "notice"), or nil
  -- when none runs
  function M.clock_role(slot)
    local entry = slot_clocks[slot]
    return entry and entry.role or nil
  end

  -- End the slot's take timer, fallback or check notice, if any: stopped
  -- through the clock helper, never canceled while its wake may be posted
  -- (a report that ends a take arrives about when its timer runs out)
  function M.cancel_timer(slot)
    local entry = slot_clocks[slot]
    if entry then S.lib.clocks.stop(entry.handle) end
    set_slot_clock(slot, nil)
  end

  -- The slot's take has ended or been superseded (lib/buffers.lua's
  -- settle of a replace take, a load, a clear): its clock ends and its
  -- record goes (#903; a dub's end and a cancel forget it here: before
  -- 3.9 a superseded take's stayed, hidden only by M.state's gate)
  function M.end_take(slot, keep_settled)
    M.cancel_timer(slot)
    local take = takes[slot]
    takes[slot] = nil
    -- Only settlement can keep the take for a delayed start. Explicit
    -- load/clear supersession forgets both the active and retired take.
    -- (A settle is a replace take's: a slot finishes only those, the
    -- "buffer slots" invariant, #903, #1886)
    local needs_duration = take and (take.awaiting_length or S.buffers[slot].seconds == 0)
    settled_takes[slot] = (keep_settled and take and (not take.ended or needs_duration)) and take or nil
    canceled_takes[slot] = nil
  end

  -- Run the slot's clock in `role`: the one it held ends first; `seconds`
  -- later it is forgotten and action() runs
  function M.run_slot_clock(slot, role, seconds, action)
    M.cancel_timer(slot)
    local handle = S.lib.clocks.run(function(handle)
      if not handle.sleep(seconds) then return end
      local entry = slot_clocks[slot]
      if not entry or entry.handle ~= handle then return end
      set_slot_clock(slot, nil)
      action()
    end)
    set_slot_clock(slot, handle, role)
  end

  -- End every slot's clock at once (the cleanup step of lib/buffers.lua's
  -- polls: norns ends every clock anyway)
  function M.stop_all()
    for slot = 1, NUM_BUFFERS do
      local entry = slot_clocks[slot]
      if entry then S.lib.clocks.cancel(entry.handle) end
      set_slot_clock(slot, nil)
      settled_takes[slot], canceled_takes[slot] = nil, nil
    end
  end

  -- The recording ended (its timer ran out or it was stopped early): the slot
  -- stays recording, finishing, until the engine reports what it captured, or
  -- BUFFER_SETTLE.fallback_seconds pass without a report. The fallback only
  -- matters when the bufferState poll is missing: with the poll, its periodic
  -- report settles a take within about 2 s. Without it the last known seconds
  -- is 0, so the take settles empty: the fallback exists so K3 is never
  -- ignored forever, not to recover audio.
  -- A take stopped while still armed (finishing, phase "armed") that no
  -- report ended never started (#974): it recorded nothing, so its fallback
  -- leaves the slot as it was before it, as its "canceled" and the length
  -- report after it would (lib/buffers.lua's kept_state), from the last
  -- known length: the file back while the slot still reads its audio,
  -- empty once the engine had emptied it. Never the scratch path of a take
  -- that was not written (#904 settles an armed dub the same way)
  -- Either fallback (this one and a playable recording's, below) settles
  -- nothing while the take may never have reached the engine (#2101): no
  -- report shows that it arrived (`arrival_shown`) and the gate's check may
  -- still say it was lost (`S.lib.engine_gate.take_unchecked`). It looks
  -- again each ENGINE_GATE.check_seconds: a lost verdict ends the take as
  -- lost (recording_lost), a clean one leaves the fallback to settle as
  -- before. A length report proves nothing: the engine's periodic one
  -- repeats what the slot held
  local cancel_recording
  -- What shows that a take reached the engine: a recordState report of its
  -- own number (`heard`: a delayed or threshold take reports "armed" at its
  -- command, every take "recording" at its start), or for a replace take
  -- the 0 s report of its preparation, never one a load in flight sent
  -- (`prepared`, M.slot_reported). An overdub or loop recording empties no
  -- slot that holds audio, so only its recordState shows it
  local function arrival_shown(take) return take.heard or (take.kind == "take" and take.prepared) end
  local function awaits_verdict(slot, take)
    return take ~= nil and not arrival_shown(take) and S.lib.engine_gate.take_unchecked(slot, take.number)
  end
  local function after_verdict(slot, role, seconds, settle)
    M.run_slot_clock(slot, role, seconds, function()
      local take = takes[slot]
      if awaits_verdict(slot, take) then
        S.lib.engine_gate.check_for_take()  -- #2133: a check given up is due again
        after_verdict(slot, role, S.constants.ENGINE_GATE.check_seconds, settle)
        return
      end
      settle(take)
    end)
  end
  -- The take the gate's check judges (#1391, #2101): the slot's newest
  -- recording, or the one a length report or a fallback settled while no
  -- report showed it arrived (a provisional settle, #1694: the periodic
  -- report repeats what the slot held). Nil for a slot with neither
  function M.judged_take(slot)
    local take = takes[slot]
    if take then return take end
    take = settled_takes[slot]
    if take and not take.lost and not arrival_shown(take) and take.number == S.buffers[slot].records_sent then
      return take
    end
    return nil
  end
  -- The judged take while it awaits the verdict, else nil: buffers.data
  -- saves what it would leave if it never arrived (lib/buffers.lua)
  function M.unshown_take(slot)
    local take = M.judged_take(slot)
    if awaits_verdict(slot, take) then return take end
    return nil
  end
  local function finish_buffer_take(slot)
    local buffer = S.buffers[slot]
    buffer.finishing = true
    buffer.confirm_since = util.time()
    after_verdict(slot, "fallback", BUFFER_SETTLE.fallback_seconds, function(take)
      if not buffer.finishing then return end
      if take and take.phase == "armed" then
        local seconds = buffer.seconds
        cancel_recording(slot, take)
        buffer.seconds = seconds
        S.lib.scan.slot_length_changed(slot)  -- #1336
        S.lib.buffers.settle_kept_state(slot)
        take.stop_estimated = true
        settled_takes[slot] = take
      else
        settle_buffer_slot(slot)  -- (its end_take keeps the take, #1395)
      end
      S.lib.buffers.display_changed()
    end)
  end

  -- The record group's params (design 1.1), after the buffers group's: PSETs
  -- only, never scene fields. record_duration and record_level stay in the
  -- buffers group.
  local THRESHOLD_DB = {-48, -42, -36, -30, -24, -18, -12, -6}
  local THRESHOLD_OPTIONS = {"off"}
  for _, db in ipairs(THRESHOLD_DB) do THRESHOLD_OPTIONS[#THRESHOLD_OPTIONS + 1] = db .. " dB" end
  local SYNC_OPTIONS = {"off", "beat", "bar"}
  local MAX_RECORD_BEATS = 64

  function M.add_params()
    params:add_group("strata_record", "record", 6)
    params:add_option("record_source", "record source", S.constants.RECORD_SOURCES, 1)
    params:add{type = "control", id = "record_feedback", name = "record feedback",
      controlspec = controlspec.new(0, 100, "lin", 0, 0, "%", 0.01)}
    params:add_option("record_loop", "record loop", {"off", "on"}, 1)
    params:add_option("record_threshold", "record threshold", THRESHOLD_OPTIONS, 1)
    params:add_option("record_sync", "record sync", SYNC_OPTIONS, 1)
    params:add_number("record_beats", "record beats", 1, MAX_RECORD_BEATS, 16)
  end

  -- The delay (s) to the next beat or bar, at least lead_seconds ahead
  -- (design 1.6); 0 without sync. At the tempo the clock runs from now on,
  -- also right after a change (beat_seconds_now, #567)
  local function sync_delay()
    local sync = params:get("record_sync")
    if sync == 1 then return 0 end
    local quantum = sync == 2 and 1 or S.constants.RECORD_SYNC.beats_per_bar
    local beat_seconds = S.lib.params_setup.beat_seconds_now()
    local now = clock.get_beats()
    local lead = S.constants.RECORD_SYNC.lead_seconds / beat_seconds
    local target = math.ceil((now + lead) / quantum) * quantum
    return (target - now) * beat_seconds
  end

  -- The length the next recording would have, at the tempo the clock runs
  -- from now on (beat_seconds_now: a tempo just set counts at once, #567):
  -- {seconds, beats, capped}. Sync off: record_duration (beats nil). Sync on:
  -- record_beats beats; when they need more than a slot holds, the whole
  -- beats that fit (capped true), so a loop recorded this way still wraps
  -- on the beat, or the whole slot when not one beat fits (beats 0).
  -- record_buffer sends its seconds and BUFFER's len field shows its beats:
  -- the one place the cap is worked out (#321)
  function M.take_length()
    local slot_seconds = S.performance.buffer_seconds
    if params:get("record_sync") == 1 then
      -- at most what a slot holds on this tier (the param's range already
      -- ends there; a value set before the range was known never passes it)
      return {seconds = math.min(params:get("record_duration"), slot_seconds)}
    end
    local beat_seconds = S.lib.params_setup.beat_seconds_now()
    local beats = params:get("record_beats")
    local fit = math.floor(slot_seconds / beat_seconds + 1e-9)
    -- fit beats can pass the slot by a rounding error when a slot is a
    -- whole number of beats: the seconds never do
    if beats <= fit then
      return {seconds = math.min(beats * beat_seconds, slot_seconds), beats = beats, capped = false}
    end
    if fit < 1 then return {seconds = slot_seconds, beats = 0, capped = true} end
    return {seconds = math.min(fit * beat_seconds, slot_seconds), beats = fit, capped = true}
  end

  -- The engine stopped playing a replace take's slot's old audio, so the
  -- slot is unbound, once (3.7: the binding names the audio that plays): at
  -- the send for a take with no delay (the engine empties its slot at once,
  -- a threshold's wait included), else at the slot's first 0 s report (the
  -- engine empties a synced take's slot just before its start) or at its
  -- "recording" report, whichever comes first. Through a synced take's arm
  -- wait the old audio plays on with its settings
  local function take_started(slot, take)
    if take.kind ~= "take" or take.unbound then return end
    take.unbound = true
    S.lib.samples.unbind(slot)
  end

  local start_playable_fallback

  -- Start the take timer: `seconds` later the take finishes, or, for a
  -- playable recording with a length (loop off), its fallback starts
  -- (#904: the engine ends it there, and its "ended" report may be lost)
  local function start_take_timer(slot, seconds)
    local take = takes[slot]
    M.run_slot_clock(slot, "take", seconds, function()
      if take and take.kind == "playable" then
        if takes[slot] == take then start_playable_fallback(slot, take) end
        return
      end
      finish_buffer_take(slot)
      S.lib.buffers.display_changed()
    end)
  end

  -- A playable recording's end, from its "ended" report or its fallback:
  -- the slot is take <n> on the scratch path, or on none when the take is
  -- unsaved (take_unsaved: its write failed before this, or an armed one's
  -- fallback set it), as confirm_buffer_audio settles a replace take: it
  -- plays, is not restored and can be saved. Loaded when its last known
  -- length is above 0
  local function end_playable(slot)
    local take = takes[slot]
    local buffer = S.buffers[slot]
    M.cancel_timer(slot)
    takes[slot] = nil
    buffer.recording = false
    buffer.name = "take " .. slot
    buffer.take_number = buffer.records_sent
    buffer.path = (not buffer.take_unsaved) and scratch_take_path(slot) or nil
    -- the take is the scratch file at the server rate, read from its start
    buffer.start, buffer.sent_start, buffer.sample_rate, buffer.file_seconds = 0, 0, nil, nil
    buffer.loaded = buffer.seconds > 0
    set_buffer_file_param(slot, _path.audio)
    S.lib.waveforms.stale(slot)
    -- 3.7: a take now, its settings a copy of the file's it was
    -- recorded over (a synced one's tempo the clock's at its start);
    -- bound only when it holds audio, since the binding names the audio
    -- that plays (#975: a dub of an empty slot that ends from 0 s)
    if not take.settings_adopted then
      S.lib.samples.take_from_file(slot, M.synced_tempo(slot))
      take.settings_adopted = true
    end
    if buffer.loaded then S.lib.samples.bind(slot) else S.lib.samples.unbind(slot) end
  end

  -- A recording's cancel, from its "canceled" report (or a replace take's
  -- fallback that finds it never started, above)
  cancel_recording = function(slot, take)
    local buffer = S.buffers[slot]
    M.cancel_timer(slot)
    takes[slot] = nil
    buffer.recording = false
    buffer.finishing = false
    buffer.confirm_since = nil
    if take.kind == "take" or take.stop_estimated then
      -- empty, unless the engine's next bufferState report (sent right
      -- after this one) shows audio: the take had not prepared the slot,
      -- and buffer_state_changed puts back what it replaced
      buffer.name, buffer.path, buffer.loaded, buffer.seconds = "empty", nil, false, 0
      S.lib.scan.slot_length_changed(slot)  -- #1336
      buffer.take_number = nil
      buffer.settled_empty = false
      -- (#2100) over a load whose outcome is still unknown, the take leaves
      -- that load's file or what it replaced: the length report weighs both
      take.previous = S.lib.buffers.weigh_load_in_flight(slot, take.previous)
      buffer.kept_state = take.previous
      canceled_takes[slot] = take
      -- 0 s until that report: no mark of the replaced audio stays (#976;
      -- the kept state's audio marks it again)
      S.lib.waveforms.changed(slot)
    else
      -- a playable recording keeps the slot's audio, but the engine set
      -- its gain to 1 at the command: its peaks are read again, and a
      -- normalized slot's gain goes back (3.7, design §4.4)
      S.lib.waveforms.stale(slot)
    end
  end

  -- A playable recording's fallback (#904), started at K3 or when its
  -- length has run out (a loop has none: K3 only):
  -- BUFFER_SETTLE.fallback_seconds later, with no "ended" or "canceled"
  -- report, it ends as a recording that ran, from the last known length,
  -- so K3 is never answered by stopRecord alone for good. One stopped
  -- while still armed is taken as recorded into too, never left named for
  -- a file whose audio may have changed (Lua cannot know whether it
  -- started: a synced one records at its beat while the poll is missing),
  -- but as an unsaved take, on no path: a cancel writes no take, and the
  -- scratch file may hold an older one, which a restore would bring back
  -- under this name. Either way the cost is at most a save. A K3 while
  -- the fallback waits leaves it as it is
  start_playable_fallback = function(slot, take)
    if M.clock_role(slot) == "fallback" then return end
    after_verdict(slot, "fallback", BUFFER_SETTLE.fallback_seconds, function(current)
      -- (a take is the slot's exactly while the slot records it, #903)
      if current ~= take then return end
      if take.phase == "armed" then
        take.stop_estimated = true
        if take.previous and take.previous.take_number then
          take.previous_settings = S.lib.samples.snapshot(slot)
        end
        S.buffers[slot].take_unsaved = true
      end
      end_playable(slot)
      settled_takes[slot] = take
      S.lib.buffers.display_changed()
    end)
  end

  local function lacks_recorded_length(take, seconds)
    return take.kind == "take" and not take.crossing_heard and take.had_predecessor and not take.prepared
      and (not take.known_predecessor or seconds == 0 or seconds == take.previous_seconds)
  end

  -- The engine now records into this slot. Replace the metadata that a
  -- fallback or a lost-command verdict restored before the real crossing.
  local function adopt_recording_audio(slot, take, ended)
    local buffer = S.buffers[slot]
    local recovered = take.lost or take.recovered_armed or take.stop_estimated
    if recovered then
      -- what the verdict put back, or would put back at the next report,
      -- is no longer the slot's: the engine records into it
      take.lost, take.recovered_armed, take.stop_estimated = nil, nil, nil
      buffer.kept_state = nil
      S.lib.buffers.recording_started(slot, take.kind == "playable")
      buffer.take_unsaved = take.write_failed == true
      if take.kind == "take" then
        set_buffer_file_param(slot, _path.audio)
        S.lib.waveforms.changed(slot)
      end
    end
    if take.kind == "take" then
      -- When the crossing was missed, a terminal can precede preparation
      -- and both length reports. Only publish a confirmed replacement length.
      if ended and lacks_recorded_length(take, buffer.seconds) then
        take.awaiting_length = true
      end
      if (recovered and not ended) or take.awaiting_length then
        buffer.seconds = 0
        S.lib.scan.slot_length_changed(slot)
      end
      buffer.loaded, buffer.settled_empty, buffer.name, buffer.path = false, false, "empty", nil
      S.lib.samples.unbind(slot)
    else
      buffer.loaded, buffer.path = buffer.seconds > 0, nil
    end
  end

  -- A server behind its fade/sync may start after a local timer or gate
  -- verdict settled the slot (#1382, #1395). Follow genuine receipts while
  -- this recording still owns the slot. A kept terminal can be its first
  -- receipt, and cancellation permanently retires the retained request.
  local function recover_retained_take(slot, number, state_code)
    local take = settled_takes[slot]
    local buffer = S.buffers[slot]
    -- Only a load, a clear or a new recording, each of which forgets the
    -- take, ends its following (#1886): a take is kept only after the slot
    -- stopped recording it, and record_buffer forgets it before the next.
    -- A take kept unended, neither lost nor stop-estimated, holds the
    -- slot's take_number: a replace take's settle sets it (settle_buffer_slot)
    -- and a dub's fallback too (end_playable), each to the take's number.
    -- Only a load, a clear or a new recording changes it again: the earlier
    -- loads cannot, since record_buffer forgets their pending entries,
    -- recording_started their rollback, and the crossing or end the arm's
    -- loads (#1885)
    if not take or take.ended or take.number ~= number or number ~= buffer.records_sent then return nil end
    -- A normal fallback/length already adopted the audio and its settings.
    -- A dub estimated empty still needs its kept receipt to claim the slot
    -- while its final length is in flight. Loaded audio keeps its settings.
    local dub_awaits_audio = take.kind == "playable" and not buffer.loaded
    if state_code == STATE_CANCELED or (state_code == STATE_ENDED and not take.lost
      and not take.stop_estimated and not dub_awaits_audio
      and not (take.kind == "take" and buffer.loaded and buffer.seconds == 0 and not take.crossing_heard)
      and not lacks_recorded_length(take, buffer.seconds)) then
      if state_code == STATE_ENDED and take.kind == "take" and buffer.settled_empty == "take" then
        -- An earlier duration fallback projected this slot empty. Keep the
        -- engine-confirmed audio reserved until its positive length arrives.
        buffer.settled_empty = "kept take"
        S.lib.buffers.display_changed()
      end
      if take.stop_estimated then
        if take.kind == "playable" and take.previous and take.previous.take_number then
          S.lib.samples.drop_own(slot)
          S.lib.samples.restore_own(slot, take.previous_settings)
        end
        cancel_recording(slot, take)
      end
      settled_takes[slot] = nil
      return nil
    end
    local armed = state_code == STATE_ARMED
    if armed and (not take.lost or take.phase ~= "armed" or take.stopped) then return nil end
    if take.lost and (armed or state_code == STATE_ENDED) and buffer.kept_state then
      -- No length has arrived since the verdict temporarily zeroed the slot.
      -- The final length itself may already have arrived before that verdict.
      buffer.kept_state = nil
      buffer.seconds = take.lost_seconds
      S.lib.scan.slot_length_changed(slot)
    end
    if armed then
      take.lost = nil
      take.recovered_armed = true
      S.lib.buffers.update_recovered_arm(slot, take)
    end
    settled_takes[slot] = nil
    takes[slot] = take
    buffer.recording = true
    -- Arming alone does not change what was playing or start a timer.
    if state_code == STATE_RECORDING then adopt_recording_audio(slot, take) end
    return take
  end

  -- Record into a slot with the record params, or, if the slot is armed or
  -- recording, stop (K3: a recording keeps what it captured, an armed one is
  -- canceled). A replace take that has ended and waits for the engine
  -- (finishing) ignores the press.
  function record_buffer(slot)
    slot = S.lib.buffers.slot_index(slot)  -- a whole number from 1 to NUM_BUFFERS (#402)
    if not slot then return end
    local buffer = S.buffers[slot]
    if buffer.finishing then return end
    if buffer.recording then
      engine.stopRecord(slot - 1)
      -- a playable recording ends with the engine's "ended" report (or its
      -- fallback, #904); a take settles from the engine's seconds (or its
      -- fallback)
      if takes[slot] then takes[slot].stopped = true end
      if takes[slot] and takes[slot].kind == "take" then
        M.cancel_timer(slot)
        finish_buffer_take(slot)
      elseif takes[slot] then
        start_playable_fallback(slot, takes[slot])
      end
    else
      local feedback = params:get("record_feedback") / 100
      local loop = params:get("record_loop") == 2
      -- a playable recording keeps the slot playing; one into a slot at
      -- another sample rate is a replace take (the engine decides the same)
      local playable = feedback > 0 or loop
      -- While a load awaits the engine, what the slot will hold is not known:
      -- the recording would supersede the load, and the engine would judge
      -- the take by what the slot held at that moment. A replace take is the
      -- same take either way; a playable one waits (K3 again once the slot
      -- shows its length) (#455)
      if playable and buffer.confirm_since ~= nil then
        header_flash("buf " .. slot .. " loading")  -- a refusal: on every page (#878)
        return
      end
      M.cancel_timer(slot)
      local threshold = 0
      local threshold_index = params:get("record_threshold")
      if threshold_index > 1 then threshold = 10 ^ (THRESHOLD_DB[threshold_index - 1] / 20) end
      local delay = sync_delay()
      -- what BUFFER's dur or len field shows (a capped synced take is the
      -- whole beats that fit, #321)
      local seconds = M.take_length().seconds
      -- (the rate of a file the engine confirmed: a slot that shows no audio
      -- is empty to the engine, whatever file was last named for it)
      local rate = buffer.loaded and buffer.sample_rate or nil
      if playable and rate and rate ~= S.constants.NORNS_SAMPLE_RATE then
        playable = false
        loop = false  -- a replace take ends at its length
        -- the overdub asked for is refused, and the take empties the slot:
        -- on every page (#878, #1027), whole within the header's room
        header_flash("buf " .. slot .. " replaced")
      end
      -- the state before the take, put back if it is canceled before the
      -- engine prepares its slot: for a replace take, and for any armed
      -- recording, a dub's included, whose stop estimate its cancel gives
      -- back (#1692) (taken before anything below changes it)
      local armed = delay > 0 or threshold > 0
      local previous, last_load
      if not playable or armed then previous, last_load = S.lib.buffers.state_before_take(slot) end
      -- (#2041) The newest load's entry and rollback, which this take
      -- supersedes: if both are lost, the gate's resend of the load takes
      -- them over (S.lib.buffers' load_buffer, through load_before_take)
      local newest_load = buffer.pending_loads[#buffer.pending_loads]
      local load_rollback = buffer.load_rollback
      local after_load = newest_load and newest_load.number == buffer.loads_sent and {number = newest_load.number,
        path = newest_load.path, previous = newest_load.previous,
        rollback = load_rollback and not load_rollback.applied and not load_rollback.arm and load_rollback or nil} or nil
      S.lib.buffers.unresolved_before_change(slot)  -- #2064, before the take changes the slot
      -- last, the wall clock modulo 1000 s at the send (a float32 keeps
      -- about 61 us there): the engine starts a synced take delay after it,
      -- however long the command waits for a busy sclang (#565)
      settled_takes[slot], canceled_takes[slot] = nil, nil
      local number = buffer.records_sent % MAX_RECORD_NUMBER + 1
      engine.recordBufferRequest(slot - 1, seconds, params:get("record_level"), feedback, params:get("record_source") - 1,
        threshold, loop and 1 or 0, delay, util.time() % 1000, number)
      synced_tempos[slot] = params:get("record_sync") > 1
        and S.lib.samples.SAMPLES.seconds_per_minute / S.lib.params_setup.beat_seconds_now() or nil
      buffer.records_sent = number
      local pending_file = not buffer.load_reported_audio and (buffer.confirm_since ~= nil or buffer.checking_load ~= nil
        or buffer.settled_empty == "load" or buffer.settled_empty == "restore")
      takes[slot] = {number = buffer.records_sent, kind = playable and "playable" or "take",
        tempo = synced_tempos[slot], phase = armed and "armed" or "recording", started_at = (not armed) and util.time() or nil,
        seconds = seconds, loop = loop, previous = previous, pending_file = pending_file,
        had_predecessor = pending_file or buffer.loaded or buffer.seconds > 0,
        known_predecessor = not pending_file, previous_seconds = buffer.seconds, after_load = after_load}
      S.lib.buffers.recording_started(slot, playable, not playable and delay > 0 and takes[slot], last_load)
      buffer.recording = true
      if not playable and delay <= 0 then take_started(slot, takes[slot]) end
      buffer.pending_loads, buffer.untracked_loads = {}, {}  -- a failure reported for an earlier load changes nothing now
      buffer.restoring = false
      buffer.settled_empty = false
      buffer.kept_state, buffer.undecided = nil, nil  -- (a canceled take's previous state keeps its own, #2064)
      buffer.confirm_since = nil
      buffer.missing_path = nil
      buffer.checking_from, buffer.checking_load = nil, nil
      if not playable then
        set_buffer_file_param(slot, _path.audio)
        -- the engine reports 0 s until the take completes; a synced take's
        -- slot keeps its length until the engine prepares it and says so
        if delay <= 0 then
          buffer.seconds = 0
          S.lib.scan.slot_length_changed(slot)  -- #1336
        end
        -- an armed take's timer starts at its recording report
        if not armed then start_take_timer(slot, seconds) end
      elseif not loop and not armed then
        -- a dub's length: its fallback starts where the engine ends it (#904)
        start_take_timer(slot, seconds)
      end
    end
    S.lib.buffers.display_changed()
  end

  -- #1391: the engine gate found a buffer command lost at sclang's socket
  -- in a span that sent the slot a recordBuffer. The slot's newest take,
  -- if the engine never reported it (no recordState of its number came),
  -- is taken as never having reached the engine (until a late report of
  -- it says otherwise, #1414): it ends as a canceled one does (its timer
  -- canceled, a replace take's slot back to what the engine still holds),
  -- with "buf <n> rec lost" in the header. True when it ended one
  function M.recording_lost(slot)
    local buffer, take = S.buffers[slot], M.judged_take(slot)
    if not buffer or not take or take.heard or take.number ~= buffer.records_sent then return false end
    local settled = takes[slot] ~= take
    if not settled and not buffer.recording and not buffer.finishing then return false end
    -- (#2101) one settled with no report showing it arrived is taken back
    -- as a canceled replace take is: the slot as before it, decided by the
    -- next length (an overdub's slot too: stop_estimated, cancel_recording)
    if settled then take.stop_estimated = true end
    -- (#2105) nothing of a provisional bind remains: the record before it
    S.lib.samples.take_lost(slot, take.number)
    take.lost_seconds = buffer.seconds
    -- If the gate provisionally lost this start, the preceding readable
    -- file's own pre-command length can still settle its existing selection.
    if buffer.arm_loads and buffer.arm_loads.reported_file then
      take.previous = buffer.arm_loads.reported_file
    end
    cancel_recording(slot, take)
    -- the verdict may come before the take's first report (#1414: a take
    -- with no delay reports first at "recording", after its slot's fade
    -- and a sync): kept as the slot's settled take, so a late "recording"
    -- report of it revives it (recover_retained_take) until a load, a clear
    -- or a new recording; one that never reached the engine sends none
    take.lost = true
    settled_takes[slot] = take
    header_flash("buf " .. slot .. " rec lost")  -- a failure: on every page (#878)
    S.lib.buffers.display_changed()
    return true
  end

  -- The clock's tempo at the start of the slot's newest recording when it
  -- was made with record_sync on, once: the take that settles takes it
  -- (lib/buffers.lua's confirm_buffer_audio, the "ended" report above)
  function M.synced_tempo(slot)
    local tempo = synced_tempos[slot]
    synced_tempos[slot] = nil
    return tempo
  end

  -- What the slot is recording: nil when idle, else
  -- {number, kind = "take" | "playable", phase = "armed" | "recording",
  -- started_at (nil while armed), seconds, loop}
  function M.state(slot)
    if not S.buffers[slot] or not S.buffers[slot].recording then return nil end
    return takes[slot]
  end

  -- (#2041) What the slot's load `number` left (its entry's previous state
  -- and its rollback), kept by the slot's newest recording when it was sent
  -- right after that load, and that take (#2090); nil otherwise. A load, a
  -- clear or a new recording forgets the take, and with it this
  function M.load_before_take(slot, number)
    local take = takes[slot] or settled_takes[slot]
    local canceled = canceled_takes[slot]
    if not take and canceled and S.buffers[slot].kept_state == canceled.previous then take = canceled end
    local after = take and take.number == S.buffers[slot].records_sent and take.after_load
    if after and after.number == number then return after, take end
  end

  -- A file request ends local recording immediately. If its load is rejected,
  -- the engine can still publish this replacement's numbered terminal.
  function M.replacement_before_load(slot)
    local take = takes[slot] or settled_takes[slot]
    if take and take.kind == "take" then return take end
  end

  -- A write receipt can precede the state poll that revives a retained
  -- take. Remember only a matching failure, and expose the retained prior
  -- state so the same receipt can invalidate its scratch path (#1643).
  function M.scratch_write_failed(slot, number)
    local take = takes[slot] or settled_takes[slot]
    if take and take.number == number then take.write_failed = true end
    return take and take.previous
  end

  function M.any_recording()
    for slot = 1, NUM_BUFFERS do
      local state = M.state(slot)
      if state and state.phase == "recording" then return true end
    end
    return false
  end

  function M.any_armed()
    for slot = 1, NUM_BUFFERS do
      local state = M.state(slot)
      if state and state.phase == "armed" then return true end
    end
    return false
  end

  -- bufferState identifies the load, not the recording. After a numbered
  -- ENDED without a crossing or a known preparation, discard queued copies
  -- of the old length. A later preparation, or two consistent positive
  -- reports separated by the normal confirmation interval, resolves it.
  function M.accepts_finishing_length(slot, seconds)
    local take = takes[slot] or settled_takes[slot]
    if not take or not take.awaiting_length then return true end
    if seconds == 0 then
      take.length_candidate = nil
      if not take.pending_file then take.awaiting_length = nil end
      return true
    end
    if take.known_predecessor and seconds ~= take.previous_seconds then
      take.awaiting_length = nil
      if settled_takes[slot] == take then settled_takes[slot] = nil end
      return true
    end
    if take.pending_file then take.pending_file = false end
    local now = util.time()
    if take.length_candidate ~= seconds then
      take.length_candidate, take.candidate_at = seconds, now
      return false
    end
    if now - take.candidate_at < BUFFER_SETTLE.confirm_seconds then return false end
    take.awaiting_length = nil
    if settled_takes[slot] == take then settled_takes[slot] = nil end
    return true
  end

  -- A rejected load can return a completed replacement. If its crossing
  -- was missed, use the same predecessor and confirmation rules as ENDED.
  function M.kept_length_after_load(slot, take, seconds)
    take.ended = true
    if not take.awaiting_length and not lacks_recorded_length(take, seconds) then
      if seconds == 0 then settled_takes[slot] = take end
      return true
    end
    take.awaiting_length = true
    settled_takes[slot] = take
    return seconds > 0 and M.accepts_finishing_length(slot, seconds)
  end

  -- A recording slot's bufferState report (lib/buffers.lua calls it): a
  -- playable recording keeps its slot loaded once it has a length, and a
  -- dub into a slot with no file (an empty one) is take <n> from then on,
  -- its path coming at "ended": a failed load during it puts back a named
  -- slot, never a loaded one named "empty" (#400). True when it changed
  -- the slot
  function M.slot_reported(slot, seconds)
    local state = takes[slot]
    local owner = state or settled_takes[slot]
    -- A real zero distinguishes the final length from an equal-length
    -- predecessor, even while a provisional gate loss projects an idle slot.
    if owner and owner.kind == "take" then
      if owner.pending_file then
        -- A load in flight at this command can still send its own zero
        -- and positive length. Neither establishes recorder preparation.
        if seconds > 0 then owner.pending_file = false end
      elseif seconds == 0 then
        owner.prepared = true
      end
    end
    if not state then return false end
    local buffer = S.buffers[slot]
    local changed = S.lib.buffers.update_recovered_arm(slot, state)
    -- a replace take's slot emptied: its old audio no longer plays
    if state and state.kind == "take" and seconds <= 0 then take_started(slot, state) end
    if not (state and state.kind == "playable" and seconds > 0 and not buffer.loaded) then return changed end
    buffer.loaded = true
    if buffer.path == nil then buffer.name = "take " .. slot end
    return true
  end

  -- recordState poll: value = ((record number * 4) + state) * NUM_BUFFERS +
  -- slot index; state 0 armed, 1 recording, 2 ended and kept, 3 canceled.
  -- Only the slot's newest recording's reports drive its take, in whatever
  -- order they arrive (the engine echoes the sender's number). The one
  -- exception: every numbered ended or canceled report, whatever its
  -- number, first goes to S.lib.buffers.displaced_take_terminal, which
  -- acts on an older take a file load displaced (#1712, #1757). matron hands every
  -- poll value over as a float, so the slot is floored: on Lua 5.3 a float
  -- slot names the take "take 3.0" and its file param "buf3.0_file" (#300).
  local function record_state_changed(value)
    -- Only numbered requests have negative reports. The positive poll of
    -- a legacy caller may carry the very same slot and request number.
    if type(value) ~= "number" or value ~= value or value >= 0 or value == -math.huge
      or value ~= math.floor(value) then return end
    value = -value
    local slot = math.floor(value % NUM_BUFFERS) + 1
    local rest = math.floor(value / NUM_BUFFERS)
    local state_code = rest % 4
    local number = math.floor(rest / 4)
    local buffer = S.buffers[slot]
    if buffer and (state_code == STATE_ENDED or state_code == STATE_CANCELED) then
      S.lib.buffers.displaced_take_terminal(slot, number, state_code == STATE_ENDED)
    end
    if buffer and not takes[slot] then
      recover_retained_take(slot, number, state_code)
    end
    local take = takes[slot]
    if not buffer or not take or take.ended or not buffer.recording or number ~= buffer.records_sent or take.number ~= number then
      return
    end
    take.heard = true  -- the engine has it (#1391: never taken as lost)
    if state_code == STATE_ARMED then
      if take.phase ~= "recording" then take.phase = "armed" end
    elseif state_code == STATE_RECORDING then
      -- The crossing forgets the arm's loads (#1885): a refusal of a file
      -- sent before the arm, arriving after this report, would otherwise
      -- take buffer_load_failed's arm branch and rewrite take.previous, and
      -- so would the gate's verdict on the load it was sent right after (#2090)
      buffer.arm_loads, take.after_load = nil, nil
      take.crossing_heard = true
      if take.recovered_armed then adopt_recording_audio(slot, take) end
      take.phase = "recording"
      take.started_at = util.time()
      take_started(slot, take)
      -- the report is the take's start (#1395): the timer of a take, or of
      -- a dub with a length (#904), runs its length from here, replacing
      -- whatever the slot's clock was (#870: a notice, the timer from the
      -- send, or the fallback that timer started), and a replace take
      -- that had finished records again. A take K3 stopped keeps its
      -- fallback, or gets one when its fallback had settled it (#1382)
      local role = M.clock_role(slot)
      if take.stopped then
        if role == nil then
          if take.kind == "take" then finish_buffer_take(slot) else start_playable_fallback(slot, take) end
        end
      elseif take.kind == "take" or not take.loop then
        buffer.finishing, buffer.confirm_since = false, nil
        start_take_timer(slot, take.seconds)
      end
    elseif state_code == STATE_ENDED then
      buffer.arm_loads = nil
      if take.lost or take.recovered_armed or take.stop_estimated or (take.kind == "take" and not take.crossing_heard) then
        adopt_recording_audio(slot, take, true)
      end
      -- A kept terminal proves the take crossed. Only its length can still
      -- be pending; an earlier start or arm cannot restart its timer.
      take.ended, take.phase = true, "recording"
      if take.kind == "playable" then
        end_playable(slot)
        -- The take already owns its settings and scratch outcome. If its
        -- final length follows ENDED, the ordinary length poll binds it.
        if not buffer.loaded then buffer.settled_empty = "playable" end
      else
        if not buffer.finishing then
          M.cancel_timer(slot)
          finish_buffer_take(slot)
        end
        -- the engine reports a take's length before "ended": a length known
        -- by now is the take's, so it settles at once rather than at the
        -- next periodic report (#457)
        if buffer.seconds > 0 then settle_buffer_slot(slot) end
      end
    elseif state_code == STATE_CANCELED then
      cancel_recording(slot, take)
    end
    S.lib.buffers.display_changed()
  end

  local record_poll = nil
  S.register_start(S.constants.START_ORDER.record_poll, function()
    record_poll = poll.set("recordState", record_state_changed)
    if record_poll then
      record_poll:start()
    else
      print("recordState poll not found")
    end
  end)
  -- (a running take's record stays: no take ends at cleanup, the engine
  -- finishes or frees it, and the slot still records, #903)
  S.register_cleanup(S.constants.CLEANUP_ORDER.record, function()
    if record_poll then record_poll:stop() end
    synced_tempos = {}
  end)

  -- The tests reach finish_buffer_take (and BUFFER_SETTLE, its upvalue) here
  S.finish_buffer_take = finish_buffer_take

  return M
end
