-- lib/buffers.lua
-- The sample buffers: what each slot holds (S.buffers), loading, clearing
-- and saving them (recording is lib/record.lua's), the engine's bufferState, bufferLoadFailed,
-- bufferSaveResult and takeWriteFailed polls (S.buffer_polls), and the buffer paths kept in
-- buffers.data. The functions that were global stay global;
-- valid_buffer_slot and slot_index (the one slot check, #402: lib/record.lua,
-- lib/files.lua, lib/waveforms.lua and lib/playheads.lua use it),
-- buffer_state_changed (the bufferState poll's handler), BUFFER_SETTLE
-- (shared with lib/record.lua), display_changed and recording_started (a
-- hook lib/record.lua calls) are fields of this module's table
-- (S.lib.buffers). Registers two start steps (START_ORDER.buffer_polls: the
-- polls; START_ORDER.buffers_load: the restore from buffers.data), three
-- cleanup steps (CLEANUP_ORDER.buffer_paths_save: buffers.data;
-- buffer_start_reload: the pending start reloads; buffer_polls: the polls
-- and recording timers) and the "buffer slots" invariant.

-- At the start of a line (outside the constructor): a test finds the
-- stride and the load numbers by matching these lines in the script's
-- sources. The magnitude of bufferState is (load number * (NUM_BUFFERS + 1) + slot
-- index) * BUFFER_STATE_STRIDE + valid seconds, the load number being the
-- slot's loads modulo BUFFER_STATE_LOADS (#578, buffer_state_changed). A
-- negative value means the current audio's peaks could not be published.
local BUFFER_STATE_STRIDE = 1000  -- engine bufferStateStride
local BUFFER_STATE_LOADS = 7      -- engine bufferStateLoads

return function(S)
  local M = {}
  local NUM_BUFFERS = S.constants.NUM_BUFFERS
  local NUM_VOICES = S.constants.NUM_VOICES
  local BUFFER_DATA_VERSION = S.constants.BUFFER_DATA_VERSION
  local BUFFER_FORMAT_FLOOR = S.constants.BUFFER_FORMAT_FLOOR

  -- Sample buffers. The engine holds the audio; Lua tracks what each slot
  -- holds for the screen and scenes. path is the loaded file, or the scratch
  -- take the engine writes when a recording completes (or stops early).
  -- The bufferState poll settles what the slot holds: a take is loaded only
  -- once the engine reports its seconds (recording stays set, finishing
  -- marks it, until then), and a file load, shown at once, stays loaded only
  -- if the engine reports audio. confirm_since is the util.time() of the
  -- change awaiting that report (nil = settled); restoring marks a load from
  -- load_buffers_from_disk until it settles, with or without audio;
  -- settled_empty identifies a take, playable recording, load or restore
  -- awaiting audio. "kept take" distinguishes a replacement the engine
  -- confirmed from a "take" that only settled empty by timeout;
  -- missing_path is a remembered file that was not found on start (kept in
  -- buffers.data). records_sent is the slot's current numbered recording request
  -- (lib/record.lua). loads_sent counts the slot's loadBuffer commands (the
  -- engine counts them too and names one in its bufferLoadFailed report);
  -- pending_loads holds the newest of them, oldest first, each with the state
  -- it replaced, so a failed load can be undone (buffer_load_failed).
  -- loads_resolved is the newest load up to which the engine's answers
  -- leave no doubt which load the slot's audio came from: a report Lua
  -- acts on names Lua's own count, so every load up to it arrived; a
  -- tracked load's refusal naming the load just after it moves it on:
  -- whether it is that load's or, that load lost, the next one's, the
  -- slot holds what it held before both (#2064).
  -- saves_sent counts this session's tagged saveBufferRequest commands;
  -- the engine echoes their exact numbers in its receipt. pending_saves holds
  -- all unresolved saves, oldest first, each with its path, until the engine
  -- reports how it ended (buffer_save_result).
  -- checking_from is the length shown before a load the engine checks in a
  -- routine first (a long file on a high tier), while it checks (nil
  -- otherwise): until the load's own 0 s (or, for a check a later load's
  -- failure gave back, any report of that later load, #983), the poll
  -- leaves the load unsettled and the BUFFER page shows "..." for the
  -- length. checking_load is that load's number; if no report ends the
  -- check within BUFFER_SETTLE.check_notice_seconds, the player is told once
  -- (start_check_notice) and the load stays the slot's until the engine
  -- answers (#317).
  -- kept_state is what a canceled replace take had replaced, from its
  -- "canceled" report until the engine's next report of the slot's length:
  -- audio means the take had not prepared the slot, which is as it was, so
  -- buffer_state_changed puts it back; 0 s drops it (nil otherwise).
  -- take_number identifies audio made by this session's recording, even in
  -- a load's rollback state. A file loaded from the scratch path has none.
  -- take_unsaved: this take has no scratch file. A failure before it
  -- settles leaves it with no path when its audio arrives.
  -- awaiting_zero: a load sent over audio waits for the 0 s the engine
  -- reports when the load takes effect; until then a report of audio is
  -- the old audio's (one sent before the load reached the engine) and
  -- settles nothing (#401). false otherwise.
  -- undecided (#2064): while the slot is unverified after a refused resend
  -- that could not tell which state the engine holds, {states, saved}:
  -- every candidate (unresolved_states and the named file), and the file
  -- buffers.data keeps (undecided_of; a load, clear or recording ends it,
  -- or, with `last`, a check that agrees, M.loads_checked).
  -- nil otherwise. unsure and loads_boundary: what the last clear or
  -- recording kept of the states the engine could hold, and loads_sent
  -- then (unresolved_before_change). clears_sent, and cleared_loads
  -- (loads_sent at the last clear): the clear the gate's check can show
  -- arrived (M.clear_arrived, #2107); settled_clear: clears_sent when
  -- last_settled_state was noted (note_settled).
  S.buffers = {}
  for slot = 1, NUM_BUFFERS do
    S.buffers[slot] = {name = "empty", loaded = false, recording = false, finishing = false, restoring = false,
      settled_empty = false, seconds = 0, path = nil, confirm_since = nil, missing_path = nil,
      loads_sent = 0, loads_resolved = 0, pending_loads = {}, saves_sent = 0, pending_saves = {}, records_sent = 0,
      checking_from = nil, checking_load = nil, start = 0, sent_start = 0, sample_rate = nil, file_seconds = nil,
      kept_state = nil, take_unsaved = false, awaiting_zero = false, undecided = nil, unsure = nil, unsure_clear = false, clear_proof = false, loads_boundary = 0,
      loads_proven = 0, reports_held = false, last_settled_state = nil, untracked_loads = {},
      clears_sent = 0, cleared_loads = 0, settled_clear = 0}
  end
  -- the engine's bufferState, bufferLoadFailed, bufferSaveResult and
  -- takeWriteFailed polls (nil if missing)
  S.buffer_polls = {state = nil, load_failed = nil, save_result = nil, take_write_failed = nil}
  -- confirm_seconds: a report of 0 s settles a take or load only this long
  -- after the change (the periodic poll can carry a value read before the
  -- engine finished: the recording timer ends just before the engine's take
  -- completes). fallback_seconds: a finishing take with no report at all
  -- (no bufferState poll) settles this long after it ended, from the slot's
  -- last known seconds. tracked_loads: a slot's newest loads a bufferLoadFailed
  -- report can still undo (a report arrives within a fade wait and a read, so
  -- more than one is only ever pending for loads sent back to back).
  -- tracked_saves: the span of save numbers that can be outstanding in one
  -- slot. Each keeps its path reserved until its own result arrives (#1090).
  -- check_notice_seconds: when no report has ended a long file's check this
  -- long after its load was sent, the console and BUFFER say the engine is
  -- still checking; nothing else changes (#317). A 300 s load (check and
  -- read) takes 0.4-0.65 s on a desktop (docs/notes/engine/files.md); 30 s
  -- leaves a Pi's slower FLAC decoding about 45 times that.
  -- The server's rate, which a slot's frames are at, is
  -- S.constants.NORNS_SAMPLE_RATE (#516). Lua cannot learn the engine's:
  -- performance_active.data and the bufferState poll carry seconds only,
  -- never a rate. norns runs its audio server (JACK and scsynth) at 48 kHz;
  -- a misjudged file near the check's edge only shows "..." until the
  -- engine's first report, or loads as before.
  -- start: seconds into the slot's file the load began at (0 for a new file;
  -- sent with every load of the slot, kept in buffers.data; set_start moves it
  -- ahead of its reload); sent_start: the start of the load last sent, what a
  -- failed load puts back (#245); sample_rate and
  -- file_seconds: the loaded file's rate and length from audio.file_info, nil
  -- for a take, a clear or a file it cannot read (set_start
  -- clamps the start to what the file leaves after the seconds a slot holds
  -- of it, slot_file_seconds)
  local BUFFER_DATA_SAVE = {delay = 0.1}   -- s from a change to the write of buffers.data (#566)
  local BUFFER_SETTLE = {confirm_seconds = 1, fallback_seconds = 5, tracked_loads = 4, tracked_saves = 4,
    check_notice_seconds = 30}
  S.buffers_restored = 0  -- restored slots the engine confirmed holding audio (SETUP page)
  local buffer_audio_dir = _path.audio .. "strata/"
  local buffer_scratch_dir = buffer_audio_dir .. "scratch/"  -- engine scratchDir

  -- The one slot check (#402): a whole number from 1 to NUM_BUFFERS. A whole
  -- float is a slot (matron hands poll values over as floats, so 3.0 is
  -- slot 3): slot == math.floor(slot), never math.type, which LuaJIT lacks
  local function valid_buffer_slot(slot)
    return type(slot) == "number" and slot >= 1 and slot <= NUM_BUFFERS and slot == math.floor(slot)
  end

  -- The slot as the index the names and params use (3.0 is 3, so a param
  -- is buf3_file, never buf3.0_file, #300), or nil when it is not a slot
  local function slot_index(slot)
    if not valid_buffer_slot(slot) then return nil end
    return math.floor(slot)
  end

  -- Buffer state is shown on the BUFFER page and every grid's sources page
  -- and positions' second side (the record keys), and
  -- what the slots remember goes to buffers.data when it changed (remember,
  -- set with the disk functions further down)
  local remember = function() end
  local function buffer_display_changed()
    request_redraw()
    grid_redraw()
    remember()
  end

  -- lib/record.lua owns the take timers (S.buffer_record_clocks)
  local function cancel_buffer_recording_timer(slot)
    S.lib.record.cancel_timer(slot)
  end

  -- The engine writes each completed (or early-stopped) take here,
  -- overwriting the slot's previous take
  function scratch_take_path(slot)
    return buffer_scratch_dir .. "buf" .. slot .. ".wav"
  end

  -- A take or load in the slot holds audio: loaded (a take named take <n>,
  -- its path the scratch take; a load keeps its name), and a restored slot
  -- (restoring, or a restore that settled empty and is adopted now) counts
  -- in buffers_restored
  function confirm_buffer_audio(slot, is_take)
    local buffer = S.buffers[slot]
    local restored = buffer.restoring or buffer.settled_empty == "restore"
    buffer.loaded = true
    buffer.settled_empty = false
    buffer.restoring = false
    if is_take then
      buffer.name = "take " .. slot
      -- (a take whose scratch file could not be written has none:
      -- takeWriteFailed). Only a replace take settles here; a playable
      -- take ends in lib/record.lua's end_playable (its "ended" report or
      -- its fallback, #904), which reads take_unsaved the same way. The
      -- engine sends "ended" before it starts the scratch write, so with the
      -- report a failure arrives after it and finds the scratch path to
      -- forget (take_write_failed); without it, a failure that came first
      -- set take_unsaved, which the fallback's settle reads
      buffer.path = (not buffer.take_unsaved) and scratch_take_path(slot) or nil
    end
    if restored then S.buffers_restored = S.buffers_restored + 1 end
    -- the engine wrote the slot's peaks file before this report of its
    -- audio: read it (a load as long as the audio it replaced reports no
    -- new length, #401)
    S.lib.waveforms.stale(slot)
    -- 3.7: the slot's settings are what it holds now (a replace take's
    -- start with none: it recorded over the slot's own; a synced one with
    -- the clock's tempo at its start)
    if is_take and (not buffer.take_number or buffer.settings_take_number ~= buffer.take_number) then
      S.lib.samples.start_take(slot, S.lib.record.synced_tempo(slot))
      buffer.settings_take_number = buffer.take_number
    end
    S.lib.samples.bind(slot)
  end

  local function empty_replacement(take)
    return take and take.ended and "kept take" or "take"
  end

  -- Settle a take or load awaiting the engine (confirm_since set) from the
  -- slot's seconds (confirm_buffer_audio). Without audio a take leaves the slot
  -- empty and a load is not loaded (keeping its name); settled_empty records
  -- which ("restore" for a restore), so a later report of audio still adopts
  -- it, and restoring clears: the slot has settled. Cancels the finishing
  -- fallback.
  function settle_buffer_slot(slot)
    local buffer = S.buffers[slot]
    local is_take = buffer.finishing
    local take = is_take and S.lib.record.state(slot)
    buffer.confirm_since = nil
    buffer.awaiting_zero = false
    if is_take then
      buffer.take_number = buffer.records_sent
      S.lib.record.end_take(slot, true)
      buffer.finishing = false
      buffer.recording = false
    end
    if buffer.seconds > 0 then
      confirm_buffer_audio(slot, is_take)
    else
      buffer.loaded = false
      if is_take then
        buffer.settled_empty = empty_replacement(take)
      else
        buffer.settled_empty = buffer.restoring and "restore" or "load"
      end
      buffer.restoring = false
      if is_take then
        buffer.name = "empty"
        buffer.path = nil
        -- A terminal can re-open duration confirmation on this same number.
        -- Its previously bound record still owns the player's accepted edits.
        if not buffer.take_number or buffer.settings_take_number ~= buffer.take_number then
          S.lib.samples.drop_own(slot)
        end
      end
      S.lib.samples.unbind(slot)
    end
  end

  -- A usable sound file path: not empty, not norns' "-" (no file chosen) and
  -- not a directory (the file param's starting folder)
  local function is_sound_file_path(path)
    return type(path) == "string" and path ~= "" and path ~= "-" and path:sub(-1) ~= "/"
  end

  -- PSET reads and native OSC set the File object before its action runs.
  -- Keep the native File's shape for PARAMETERS' picker and E3 navigation,
  -- but build the list through the same quoted directory reader as BUFFER.
  local selected_files = {}  -- the requested file, even when its folder is hidden from PARAMETERS
  -- A value's one trailing CR is its line's ending (a PSET written with
  -- CRLF lines: norns' read keeps it, #1304), never the path's; a CR left
  -- anywhere, a NUL or a newline refuses the path (#1203)
  local function set_file_selection(param, path, silent)
    if type(path) == "string" then path = path:gsub("\r$", "") end
    if type(path) ~= "string" or path:find("[%z\r\n]") then
      selected_files[param.id] = nil
      return
    end
    selected_files[param.id] = path
    if path == param.path then return end
    local folder = path:match("^(.*/)")
    local shown = path
    -- PARAMETERS also passes dir to norns' own file browser, which lists
    -- it with double quotes. Keep such a folder out of both dir and PSETs.
    if folder and folder:find('["$`\\]') then shown, folder = _path.audio, _path.audio end
    param.path, param.dir, param.dirfiles, param.dirpos = shown, folder, nil, nil
    if folder and shown ~= folder then
      local name = shown:match("[^/]*$")
      param.dirfiles = {}
      for _, entry in ipairs(S.lib.files.list_folder(folder, true) or {}) do
        if not entry:find("/", 1, true) then
          param.dirfiles[#param.dirfiles + 1] = entry
          if entry == name then param.dirpos = #param.dirfiles end
        end
      end
    end
    if not silent then param.action(path) end
  end

  function M.add_file_param(slot)
    local id = "buf" .. slot .. "_file"
    -- File.new lists its initial path. Install the setter before selecting
    -- the audio folder so creation also needs no host directory scan.
    params:add_file(id, "buffer " .. slot .. " file", "-")
    local param = params:lookup_param(id)
    param.set = set_file_selection
    param:set(_path.audio, true)
    params:set_action(id, function(path)
      if path ~= S.buffers[slot].file_selection then load_buffer(slot, path) end
    end)
  end

  function set_buffer_file_param(slot, path)
    local id = "buf" .. slot .. "_file"
    params:set(id, path, true)
    -- The menu may already show a new selection when its action starts.
    -- Keep the slot's own selection for rollback and PSET reconciliation.
    S.buffers[slot].file_selection = selected_files[id]
  end

  S.register_pset_hook({name = "buffer_files", read = function(_, _, _, silent)
    if not silent then return end
    for slot = 1, NUM_BUFFERS do
      local id = "buf" .. slot .. "_file"
      if S.lib.params_setup.read_order(id) then
        params:lookup_param(id).action(selected_files[id])
      end
    end
  end})

  -- An empty slot's shown state and file param, for buffer_load_failed.
  -- settled_empty is "take" after a canceled recording whose take may have
  -- completed (a later report of audio adopts it), else false.
  function empty_buffer_state(settled_empty, take_number, take_unsaved)
    return {take_number = take_number, take_unsaved = take_unsaved,
      name = "empty", loaded = false, restoring = false, settled_empty = settled_empty,
      confirm_since = nil, path = nil, missing_path = nil, file_param = _path.audio, checking_from = nil,
      checking_load = nil, start = 0, sent_start = 0, sample_rate = nil, file_seconds = nil}
  end

  -- What a load replaces in the slot, for buffer_load_failed to put back: the
  -- shown state and the buf<n>_file param. A replace take recording (or
  -- waiting for the engine) has nothing to put back: the engine cancels it
  -- when the load fails and the take had emptied the slot, so the slot
  -- accepts the later audio report. A confirmed end preserves the reservation
  -- even if the new load fails before the duration fallback. A replace take
  -- still armed (also one K3 has stopped, finishing until its "canceled"
  -- report: it never recorded) may not have prepared its slot (a synced take
  -- keeps it playing until just before its start), so the state is decided
  -- when the failure is reported, by the length the engine sent after
  -- "canceled" (resolve_previous): {after_cancel = true, kept = what the
  -- take replaced}.
  -- A playable recording (S.lib.record.state(slot).kind == "playable") keeps
  -- the slot's audio, so a failed load during one restores the slot as it was.
  function buffer_state_before_load(slot)
    local buffer = S.buffers[slot]
    local record_state = S.lib.record.state(slot)
    local playable = record_state ~= nil and record_state.kind == "playable"
    if (buffer.recording or buffer.finishing) and not playable then
      if record_state and record_state.phase == "armed" and record_state.previous then
        return {after_cancel = true, kept = record_state.previous,
          take_number = buffer.records_sent, take_unsaved = buffer.take_unsaved}
      end
      return empty_buffer_state(empty_replacement(record_state), buffer.records_sent, buffer.take_unsaved)
    end
    return M.shown_state(slot)
  end

  -- The slot's shown state and file param, as apply_buffer_state takes it
  function M.shown_state(slot)
    local buffer = S.buffers[slot]
    -- While a dub records, its unsaved flag belongs to the dub in progress.
    -- A rejected load can give back the file the dub was playing.
    return {take_number = buffer.take_number, take_unsaved = not buffer.recording and buffer.take_unsaved,
      name = buffer.name, loaded = buffer.loaded, restoring = buffer.restoring,
      settled_empty = buffer.settled_empty, confirm_since = buffer.confirm_since, path = buffer.path,
      missing_path = buffer.missing_path, file_param = buffer.file_selection or _path.audio,
      checking_from = buffer.checking_from, checking_load = buffer.checking_load,
      start = buffer.sent_start, sample_rate = buffer.sample_rate, file_seconds = buffer.file_seconds,
      undecided = buffer.undecided,
      -- (#2096) a take the engine reported, its last reported length
      take_seconds = buffer.take_number ~= nil and not buffer.recording and not buffer.finishing
        and buffer.confirm_since == nil and buffer.seconds > 0 and buffer.seconds or nil}
  end

  -- What a failed load puts back, once the engine has said how the load left
  -- the slot: a state from buffer_state_before_load as it is, or, for a load
  -- that canceled a replace take still armed, what the take had replaced
  -- when the slot still reads audio (the take had not prepared it), else the
  -- empty slot a prepared take leaves
  local function resolve_previous(slot, previous)
    if not previous.after_cancel then return previous end
    if S.buffers[slot].seconds > 0 then return previous.kept end
    return empty_buffer_state("take", previous.take_number, previous.take_unsaved)
  end

  -- What a replace take replaces, put back if it is canceled before the
  -- engine prepares its slot: the shown state, or, while the engine still
  -- checks loads (which the take supersedes, every one, so none arrives),
  -- what the earliest of them replaced (an empty slot if one is no longer
  -- tracked). Each load's state names an earlier load, so this ends
  function M.state_before_take(slot)
    local buffer = S.buffers[slot]
    local state, last_load = M.shown_state(slot), buffer.loads_sent
    local reported_check = false
    while state.checking_load do
      local checked
      for _, load in ipairs(buffer.pending_loads) do
        if load.number == state.checking_load then checked = load; break end
      end
      if not reported_check then
        -- A check reports no length under its own number until the engine
        -- has an outcome. A positive alone cannot distinguish its file
        -- from the audio returned by a refusal whose receipt is delayed.
        reported_check = checked and checked.reported_audio
        last_load = state.checking_load - (reported_check and 0 or 1)
      end
      if not checked then return empty_buffer_state(false), last_load end
      state = resolve_previous(slot, checked.previous)
    end
    return M.weigh_unsure_clear(slot, state), last_load  -- #2097
  end

  -- Give the slot a state from buffer_state_before_load or
  -- empty_buffer_state (a failed load, or what a canceled take replaced),
  -- including its file param, silently
  local function apply_buffer_state(slot, state)
    local buffer = S.buffers[slot]
    buffer.take_number, buffer.take_unsaved = state.take_number, state.take_unsaved or false
    buffer.name = state.name
    buffer.loaded = state.loaded
    buffer.restoring = state.restoring
    buffer.settled_empty = state.settled_empty
    buffer.confirm_since = state.confirm_since
    buffer.path = state.path
    buffer.missing_path = state.missing_path
    buffer.checking_from = state.checking_from
    buffer.checking_load = state.checking_load
    -- (the engine reports a load's 0 s before any later report of that
    -- slot, so whatever a state put back was waiting for has come)
    buffer.awaiting_zero = false
    buffer.start = state.start or 0
    buffer.sent_start = buffer.start
    buffer.sample_rate, buffer.file_seconds = state.sample_rate, state.file_seconds
    buffer.undecided = state.undecided
    set_buffer_file_param(slot, state.file_param)
    -- A restored load still awaiting confirmation may have missed its
    -- publication report while the newer load was pending (#1187).
    if state.checking_load ~= nil or state.confirm_since ~= nil then
      S.lib.waveforms.forget(slot)
    else
      S.lib.waveforms.stale(slot)
    end
    -- 3.7: settled audio binds what it is; an empty slot unbinds; a load
    -- still awaiting the engine binds when it settles
    if state.loaded and state.confirm_since == nil then
      S.lib.samples.bind(slot)
    elseif not state.loaded then
      S.lib.samples.unbind(slot)
    end
  end

  -- (#2105) A take bound provisionally (#1694) that no report showed
  -- reached the engine while its check can still find it lost
  -- (S.lib.record.unshown_take): the slot reads as an undecided one (status,
  -- BUFFER's row) and nothing saves it until its evidence, a clean check or
  -- the verdict. Inside, the bind stands: its settings stay editable
  local function unconfirmed_take(slot)
    local buffer = S.buffers[slot]
    return buffer.loaded and not buffer.recording and not buffer.finishing
      and S.lib.record.unshown_take(slot) ~= nil
  end
  local shown_unconfirmed = {}
  -- After every report and check answer: a take confirmed or given up
  -- since redraws and is remembered (buffers.data names it then)
  function M.note_confirmations()
    local changed = false
    for slot = 1, NUM_BUFFERS do
      local now = unconfirmed_take(slot)
      if (shown_unconfirmed[slot] or false) ~= now then shown_unconfirmed[slot], changed = now, true end
    end
    if changed then buffer_display_changed() end
  end

  -- (#2064) The slot's undecided candidates while it still shows the state
  -- that holds them, unverified and neither loaded nor recording, else nil
  local function undecided_of(buffer)
    if buffer.settled_empty ~= "unverified" or buffer.loaded or buffer.recording then return nil end
    return buffer.undecided
  end

  -- Both the files and the newer arm can give back a replacement that
  -- was still finishing at the first load. Only its numbered terminal
  -- and a surviving duration can identify that RAM as the earlier take.
  local function resolve_ending_take(slot, arm)
    local loads = arm.loads
    local take = loads.take
    if not take or not arm.complete or not arm.canceled or loads.kept == nil then return false end
    if not loads.kept then
      if not loads.previous.after_cancel then return false end
      arm.take.previous = loads.previous.kept
    else
      local buffer = S.buffers[slot]
      if buffer.seconds <= 0 or not S.lib.record.kept_length_after_load(slot, take, buffer.seconds) then return false end
      local state = empty_buffer_state(false, take.number, take.write_failed)
      state.loaded, state.name = true, "take " .. slot
      if not take.write_failed then state.path = scratch_take_path(slot) end
      if loads.had_settings then
        S.lib.samples.drop_own(slot)
        S.lib.samples.restore_own(slot, loads.settings)
      else
        S.lib.samples.start_take(slot, take.tempo)
      end
      buffer.settings_take_number = take.number
      arm.take.previous = state
    end
    arm.known = true
    return true
  end

  -- The post-arm files all refused. A matching cancellation and current
  -- length identify what survived only once the pre-arm files also resolve.
  -- (#2065) A complete settle with audio leaves the rollback in place:
  -- every later report finds the same state, and the next load, clear or
  -- recording replaces it. Applied, it also stops note_settled (#2112)
  -- until then, so last_settled_state keeps what was noted before the arm
  local function settle_refused_arm(slot, rollback)
    local arm = rollback.arm
    local state
    if rollback.kept == false and rollback.seconds ~= nil then
      if rollback.seconds == 0 then
        state = empty_buffer_state(false)
        S.buffers[slot].load_rollback = nil
      elseif arm.known or resolve_ending_take(slot, arm) then
        state = arm.take.previous
      end
    end
    state = state or arm.unverified
    if arm.shown == state then return false end
    arm.shown = state
    apply_buffer_state(slot, state)
    return true
  end

  -- All intervening loads left the slot as it was. A confirmed take can
  -- now use a real duration observed under any of those loads. A fallback
  -- may have bound the predecessor's length before the first request.
  local function apply_load_rollback(slot, rollback, state)
    local buffer, take = S.buffers[slot], rollback.take
    if rollback.arm and not rollback.kept then
      rollback.applied = true
      settle_refused_arm(slot, rollback)
      return
    end
    if rollback.kept then
      local was_bound = state.loaded and state.take_number == take.number
      local seconds = rollback.seconds
      if seconds == nil then seconds = was_bound and rollback.before_seconds or 0 end
      local qualified = S.lib.record.kept_length_after_load(slot, take, seconds) and seconds > 0
      if not (was_bound and qualified) then
        state = empty_buffer_state("kept take", take.number, take.write_failed)
      end
      apply_buffer_state(slot, state)
      local shown = qualified and seconds or 0
      if buffer.seconds ~= shown then
        buffer.seconds = shown
        S.lib.scan.slot_length_changed(slot)
      end
      if qualified and not was_bound then confirm_buffer_audio(slot, true) end
    else
      local changed = not take and buffer.seconds ~= rollback.before_seconds
      if changed then buffer.seconds = rollback.before_seconds end
      apply_buffer_state(slot, state)
      if changed then
        S.lib.scan.slot_length_changed(slot)
        S.lib.waveforms.changed(slot)
      end
    end
    rollback.applied = true
    if not take or rollback.kept ~= nil then buffer.load_rollback = nil end
  end

  function M.displaced_take_terminal(slot, number, kept)
    local buffer = S.buffers[slot]
    local rollback = buffer.load_rollback
    local arm = buffer.arm_loads or (rollback and rollback.arm)
    if arm and (number == arm.take.number or (arm.loads.take and number == arm.loads.take.number)) then
      if number == arm.take.number and arm.canceled == nil then arm.canceled = not kept end
      local loads = arm.loads
      if loads.take and number == loads.take.number and loads.kept == nil then
        loads.kept = kept
      end
      if rollback and rollback.arm and rollback.applied then
        if settle_refused_arm(slot, rollback) then buffer_display_changed() end
      elseif arm.restored and resolve_ending_take(slot, arm) then
        apply_buffer_state(slot, arm.take.previous)
        buffer.arm_loads = nil
        buffer_display_changed()
      end
    end
    if not rollback or not rollback.take or rollback.take.number ~= number or rollback.kept ~= nil then return end
    rollback.kept = kept
    if kept then rollback.arm = nil end
    if rollback.applied then
      if kept or rollback.arm then
        apply_load_rollback(slot, rollback, M.shown_state(slot))
      else
        S.buffers[slot].load_rollback = nil
      end
      buffer_display_changed()
    end
  end

  -- All files from first through the requested boundary were refused.
  local function owner_before_refusals(rollback, first)
    if first == rollback.first then return rollback end
    if rollback.file and first == rollback.file.number + 1 then return nil, rollback.file end
  end

  -- Store contiguous ranges of *different* no-change failures. A later
  -- request may have taken effect unless the entire span was rejected.
  -- A fragmented span has the same fixed memory bound as ordinary loads.
  local function rejected_load_span(rollback, last_load, number, emptied)
    if not rollback or rollback.applied or number < rollback.first or number > last_load then return end
    if emptied then
      -- No earlier owner can survive an explicit empty. Keep the bounded
      -- receipts for later loads: they may still give this empty slot back.
      rollback.take, rollback.kept, rollback.arm = nil, nil, nil
      rollback.previous, rollback.before_seconds = empty_buffer_state(false), 0
      rollback.first = number
      if rollback.file and rollback.file.number <= number then rollback.file = nil end
      for i = #rollback.rejected, 1, -1 do
        local range = rollback.rejected[i]
        if range[2] <= number then table.remove(rollback.rejected, i)
        else range[1] = math.max(range[1], number + 1) end
      end
    end
    if rollback.file and number == rollback.file.number then rollback.file = nil end
    local first, last = number, number
    for i = #rollback.rejected, 1, -1 do
      local range = rollback.rejected[i]
      if number >= range[1] and number <= range[2] then return end
      if number == range[1] - 1 or number == range[2] + 1 then
        first, last = math.min(first, range[1]), math.max(last, range[2])
        table.remove(rollback.rejected, i)
      end
    end
    table.insert(rollback.rejected, {first, last})
    if #rollback.rejected > BUFFER_SETTLE.tracked_loads then
      -- Keep the newest intervals. They can still certify a subsequently
      -- witnessed file even if an older refusal has been forgotten.
      local oldest = 1
      for i, range in ipairs(rollback.rejected) do
        if range[1] < rollback.rejected[oldest][1] then oldest = i end
      end
      table.remove(rollback.rejected, oldest)
    end
    if last == last_load then return owner_before_refusals(rollback, first) end
  end

  -- A recovered replace take retains its rollback audio until the crossing.
  -- The latest length says whether that audio still plays. Run at the arm
  -- and on later length reports, once per change between audio and zero.
  function M.update_recovered_arm(slot, take)
    if not take or not take.recovered_armed or take.phase ~= "armed" or take.kind ~= "take" then return false end
    local buffer = S.buffers[slot]
    if buffer.arm_loads then buffer.arm_loads.restored = false end
    local has_audio = buffer.seconds > 0
    if take.armed_audio == has_audio then return false end
    local finishing_since = buffer.finishing and buffer.confirm_since
    apply_buffer_state(slot, has_audio and take.previous or empty_buffer_state(false))
    if finishing_since then buffer.confirm_since = finishing_since end
    take.armed_audio, take.unbound = has_audio, not has_audio
    return true
  end

  -- What a canceled replace take kept (kept_state) is decided by the slot's
  -- length (#311): audio means the take never prepared the slot, which is
  -- put back as it was; none means the take had emptied it, which stays
  -- empty and unbound. True when the kept state was put back
  local function settle_kept_state(slot, has_audio)
    local buffer = S.buffers[slot]
    local kept = buffer.kept_state
    buffer.kept_state = nil
    local arm = buffer.arm_loads
    if arm and arm.take.previous == kept then
      if has_audio then arm.restored = true else buffer.arm_loads = nil end
    end
    if has_audio then
      if arm and resolve_ending_take(slot, arm) then
        kept = arm.take.previous
        buffer.arm_loads = nil
      end
      apply_buffer_state(slot, kept)
      return true
    elseif S.lib.samples.is_bound(slot) then
      -- 3.7: the take had emptied the slot (no report of it said so)
      S.lib.samples.unbind(slot)
    end
    return false
  end
  -- A replace take stopped while armed that no report ended (its fallback,
  -- lib/record.lua, #974): decided as a canceled take's next length report
  -- would be, from the slot's last known length
  function M.settle_kept_state(slot)
    if S.buffers[slot].kept_state ~= nil then settle_kept_state(slot, S.buffers[slot].seconds > 0) end
  end

  -- The notice for a load the engine is still checking (checking_load =
  -- load_number) check_notice_seconds after it was sent: one console line
  -- and a flash on BUFFER. Nothing else changes: the load stays the slot's
  -- (its row at "..."), because only the engine knows how its check ends. A
  -- slow check (a Pi decoding several long files at once) still takes
  -- effect and is then settled as any load; a failed one is reported
  -- (bufferLoadFailed) and undone; a clear, a recording or another load
  -- ends the wait. Giving the load up here (3.2 put back what the slot held
  -- before) left Lua showing the old file while the engine played the new
  -- one (#317). It is the slot's clock in the role "notice"
  -- (lib/record.lua's run_slot_clock, #870), which a load, clear,
  -- recording and cleanup end; the end of the check ends it too
  local function start_check_notice(slot, load_number)
    S.lib.record.run_slot_clock(slot, "notice", BUFFER_SETTLE.check_notice_seconds, function()
      local buffer = S.buffers[slot]
      if buffer.checking_from == nil or buffer.checking_load ~= load_number then return end
      print("buffer " .. slot .. ": the engine is still checking " .. tostring(buffer.path or "a file") .. " "
        .. BUFFER_SETTLE.check_notice_seconds .. " s after the load; the buffer keeps what it held until the engine"
        .. " answers (load or clear it to stop waiting)")
      -- and how to leave it (#904): a load or a clear, K2 on BUFFER, as
      -- its hint row names it (120 of the row's 128 px for buf 8)
      buffer_page_flash("buf " .. slot .. " still checking K2:ld/clr")
    end)
  end

  -- Whether the engine checks the file in a routine before the load takes
  -- effect (loadSlot): on a tier whose slots hold more than the standard
  -- length, a load that reads more frames than that at the server rate.
  -- What it reads is loadSlot's: from the start (start x the file's rate;
  -- a start past the end reads the slot's length of its last frames), at
  -- most buffer_seconds at the file's rate and at the server's (#317's
  -- note: the start counts, so both sides agree). norns' audio.file_info
  -- gives its frames and rate; a file it cannot open (0 frames) is rejected
  -- at once, unchecked
  local function slot_read_frames(frames, rate, start, seconds)
    local slot_frames = math.min(math.floor(rate * seconds), S.constants.NORNS_SAMPLE_RATE * seconds)
    local start_frame = start * rate
    if start_frame >= frames then
      start_frame = math.max(frames - slot_frames, 0)
    else
      start_frame = math.floor(start_frame)
    end
    return math.min(frames - start_frame, slot_frames)
  end
  local function checked_before_load(path, start)
    local standard_seconds = S.constants.STANDARD_BUFFER_SECONDS
    if S.performance.buffer_seconds <= standard_seconds or not (audio and audio.file_info) then return false end
    local inspected, _, frames, rate = pcall(audio.file_info, path)
    if not inspected or type(frames) ~= "number" or type(rate) ~= "number" or rate <= 0 then return false end
    return slot_read_frames(frames, rate, start, S.performance.buffer_seconds) > S.constants.NORNS_SAMPLE_RATE * standard_seconds
  end

  -- (#2064) The lengths in hundredths the engine may report for a state
  -- (bufferState's seconds, frames over the file's rate rounded to the
  -- hundredth), lowest and highest: for a file what loadSlot reads, as
  -- above, capped at the engine's slot length, which Lua's
  -- buffer_seconds only meets once the poll's slot length has lowered it
  -- (docs/notes/lua/performance.md): any from the standard slot's to
  -- Lua's. 0 for a settled empty slot (a clear's, an empty start's); a
  -- take the engine reported, its last reported length (take_seconds).
  -- nil for any other state (a take still recording, one awaiting a report,
  -- a file whose rate or length norns could not read): its length is not
  -- known
  local function reported_hundredths(state)
    if state.take_seconds ~= nil and state.loaded and not state.after_cancel then
      local hundredths = math.floor(state.take_seconds * 100 + 0.5)
      return hundredths, hundredths
    end
    if state.after_cancel or state.unknown or state.take_number ~= nil or state.confirm_since ~= nil and not state.loaded then
      return nil
    end
    if not state.loaded then
      if state.settled_empty == false and state.path == nil then return 0, 0 end
      return nil
    end
    local rate, file_seconds = state.sample_rate, state.file_seconds
    if state.path == nil or type(rate) ~= "number" or type(file_seconds) ~= "number" or rate <= 0 then return nil end
    local frames = math.floor(file_seconds * rate + 0.5)
    local function at(seconds)
      return math.floor(slot_read_frames(frames, rate, state.start or 0, seconds) / rate * 100 + 0.5)
    end
    local most = S.performance.buffer_seconds
    return at(math.min(S.constants.STANDARD_BUFFER_SECONDS, most)), at(most)
  end

  -- (#2064) Every state the engine could hold at a resend of the slot's
  -- load `lost` that Lua cannot place: the state before each change sent
  -- since the last one the engine is known to have reached
  -- (loads_resolved), from the loads' entries (pending_loads and, #2132,
  -- the untracked_loads the bound dropped there), in load order, back to
  -- the last clear or recording (loads_boundary), and what that clear or
  -- recording kept (unsure, unresolved_before_change). Every load in flight
  -- has an entry in one of the two, so a number with none was refused, its
  -- state spliced into the next load's (load_refused). More states only
  -- leave the slot undecided more often; a missing one could settle it
  -- wrongly
  local function add_state(states, state)
    -- (#2147) candidates built over a loss (no `last`) make these so too
    if state.undecided and state.undecided.last == nil then states.lost = true end
    for _, candidate in ipairs(state.undecided and state.undecided.states or {state}) do states[#states + 1] = candidate end
  end
  local function unresolved_states(buffer, lost)
    local states = {}
    for _, state in ipairs(buffer.unsure or {}) do add_state(states, state) end
    local after, loads = math.max(buffer.loads_resolved, buffer.loads_boundary), {}
    for _, list in ipairs({buffer.untracked_loads, buffer.pending_loads}) do
      for _, load in ipairs(list) do
        if load.number > after and load.number <= lost then loads[#loads + 1] = load end
      end
    end
    table.sort(loads, function(a, b) return a.number < b.number end)
    for _, load in ipairs(loads) do add_state(states, load.previous) end
    return states
  end

  -- (#2064) A clear or recording empties the slot's tracked loads: the
  -- states the engine could still hold until a load after it is reported
  -- (the change itself could be lost), its own state before it included,
  -- are kept in `unsure` (#2132: each load's in flight, untracked_loads'
  -- included, and the shown state).
  -- (#2096) unsure_clear: a clear is among those changes and the engine
  -- may still hold a state other than the cleared slot (one predicting more
  -- than 0 s, or not known). A recording's arrival shows in its reports and
  -- the gate settles a lost one; a clear the gate sends again only while it
  -- is the slot's latest change. A clear is known to have arrived when a
  -- 0 s report comes under the number it was sent at (clear_proof): that
  -- proves it only when the slot was settled audio the engine had reported
  -- (seconds > 0) with nothing else in flight, no load (loads_resolved ==
  -- loads_sent), recording, check or wait for a 0 s; any other change sent
  -- since (a load, numbered anew; a recording, which can empty the slot)
  -- ends the proof. Over a load still reading, the engine itself may still
  -- report 0 s (a load over audio reports 0 s as it takes effect), so a 0 s
  -- proves nothing then, and only a later load's report does, or (#2107) the
  -- gate's check answered with the buffers' count clean (M.clear_arrived)
  function M.unresolved_before_change(slot, clear)
    local buffer = S.buffers[slot]
    local states = unresolved_states(buffer, buffer.loads_sent)
    add_state(states, M.shown_state(slot))
    if clear then
      local differs = false
      for _, state in ipairs(states) do
        local lowest, highest = reported_hundredths(state)
        if lowest ~= 0 or highest ~= 0 then differs = true; break end
      end
      buffer.unsure_clear = differs
      buffer.clear_proof = differs and buffer.loaded and buffer.seconds > 0 and buffer.confirm_since == nil
        and buffer.checking_from == nil and not buffer.recording and not buffer.finishing and not buffer.awaiting_zero
        and buffer.undecided == nil and buffer.loads_resolved == buffer.loads_sent
    else
      buffer.unsure_clear = buffer.unsure ~= nil and buffer.unsure_clear
      buffer.clear_proof = false
    end
    buffer.unsure, buffer.loads_boundary = states, buffer.loads_sent
  end

  -- (#2064, #2096) The slot that says it is not known: every candidate
  -- state, and what buffers.data keeps meanwhile, the state `kept` (the
  -- one the refused file replaced), or, when that is a clear's empty slot,
  -- what the settled state before the clear saves: its file, or a take's
  -- scratch file once the engine reported the take (take_seconds)
  -- (#2090, #2100) The last of `states` the engine had settled (no load in
  -- flight, no check, no candidates of its own), or {} (it saves "")
  -- (#2104) or, when none of them is (more loads than tracked_loads), the
  -- slot's own last settled state (last_settled_state, noted at remember)
  local function last_settled(states, buffer)
    for index = #states, 1, -1 do
      local state = states[index]
      if not state.unknown and not state.after_cancel and state.confirm_since == nil
        and state.checking_load == nil and state.undecided == nil then return state end
    end
    return buffer and buffer.last_settled_state or {}
  end

  -- (#2147, #2148, #2149) `last`: the state the change sent last leaves
  -- (a refused load counted as the one before it): the engine holds it
  -- once a check answered with the slot's count agreed shows every load
  -- arrived (M.loads_checked). nil where a loss is among the candidates:
  -- the check's bit never says which load it was
  local function undecided_state(buffer, states, kept, last)
    if kept.path == nil and kept.missing_path == nil and buffer.unsure_clear then
      for index = #buffer.unsure, 1, -1 do
        local state = buffer.unsure[index]
        if state.path ~= nil and not state.after_cancel and (state.take_number == nil or state.take_seconds ~= nil)
          and state.confirm_since == nil and state.checking_load == nil then  -- (#2098: settled, never a load in flight)
          kept = state
          break
        end
      end
    end
    local state = empty_buffer_state("unverified")
    state.undecided = {states = states, saved = {path = kept.path or kept.missing_path or "", start = kept.start or 0},
      last = not states.lost and last or nil}
    return state
  end

  -- (#2147) The state load `number` left, if it took effect: the next
  -- load's entry's previous (pending_loads or untracked_loads), or `shown`
  -- for the newest (`newest`); nil when no entry says
  local function state_after(buffer, number, newest, shown)
    if number == newest then return shown end
    for _, list in ipairs({buffer.pending_loads, buffer.untracked_loads}) do
      for _, load in ipairs(list) do
        if load.number == number + 1 then
          return load.previous.undecided and load.previous.undecided.last or load.previous
        end
      end
    end
    return nil
  end

  -- (#2096, #2097) The state the first change after a clear not known to
  -- have arrived replaces, as a load's entry or a take's previous keeps it:
  -- while nothing has been sent since the clear and the slot shows its
  -- empty slot, the engine may still hold what the clear replaced, so a
  -- refusal of the load, or a cancel of the take before it changed the
  -- slot, gives back a slot that weighs both by the engine's next report
  function M.weigh_unsure_clear(slot, state)
    local buffer = S.buffers[slot]
    if buffer.unsure_clear and buffer.loads_sent == buffer.loads_boundary and not state.loaded
      and state.path == nil and state.missing_path == nil and state.take_number == nil
      and not state.after_cancel and state.undecided == nil then
      local states = unresolved_states(buffer, buffer.loads_sent)
      states[#states + 1] = state
      local weighed = undecided_state(buffer, states, state, state)
      weighed.undecided.clear = buffer.clears_sent  -- (its `last` once that clear is known to have arrived, M.clear_arrived)
      return weighed
    end
    return state
  end

  -- (#2100) A take's candidates (weigh_load_in_flight's: `weighed`, and
  -- `load`, the load in flight's own state) once a load before the take is
  -- refused: without the load's state when it is the newest (`newest`),
  -- else the same; nil when the take kept no such candidates
  local function narrowed_candidates(buffer, previous, newest)
    local undecided = previous.undecided
    if undecided == nil or not undecided.weighed then return nil end
    if not newest or not undecided.load then return previous end
    local states = {}
    for _, state in ipairs(undecided.states) do
      if state ~= undecided.load then states[#states + 1] = state end
    end
    local last = undecided.last
    if last == undecided.load then last = undecided.last_before end
    local narrowed = undecided_state(buffer, states, undecided.saved, last)
    narrowed.undecided.weighed = true
    return narrowed
  end

  -- (#2100) What a replace take sent while the slot's newest load is in
  -- flight (no report of it acted on) replaces: canceled before it changed
  -- the slot, it leaves the load's file if that arrived, or what the load
  -- replaced if it was refused, so the slot weighs every unresolved state
  -- by the engine's next length, and buffers.data keeps the last settled one
  function M.weigh_load_in_flight(slot, state)
    local buffer = S.buffers[slot]
    if state.undecided ~= nil or not state.loaded or state.confirm_since == nil
      or buffer.loads_resolved >= buffer.loads_sent then return state end
    local states = unresolved_states(buffer, buffer.loads_sent)
    states[#states + 1] = state
    local weighed = undecided_state(buffer, states, last_settled(states, buffer), state)
    weighed.undecided.weighed, weighed.undecided.load = true, state
    weighed.undecided.last_before = state_after(buffer, buffer.loads_sent - 1, nil, nil)
    return weighed
  end

  -- (#2149) A refused arm's slot whose owner Lua cannot name (its file
  -- retracted by its own refusal): no candidate, so no length decides it,
  -- and buffers.data keeps the slot's last settled state, never ""
  local function unverified_arm(buffer)
    return undecided_state(buffer, {}, last_settled({}, buffer))
  end

  -- A file's sample rate and length in seconds (audio.file_info), or nil, nil
  -- for a file it cannot open
  local function file_length(path)
    if not (audio and audio.file_info) then return nil, nil end
    local inspected, _, frames, rate = pcall(audio.file_info, path)
    if not inspected or type(frames) ~= "number" or type(rate) ~= "number" or frames <= 0 or rate <= 0 then
      return nil, nil
    end
    return rate, frames / rate
  end

  -- The seconds of a file at sample_rate a slot holds: buffer_seconds, or
  -- fewer above the server rate. The engine's slot is buffer_seconds of
  -- frames at the server rate (loadSlot's slotFrames), so a 96 kHz file
  -- keeps half as many seconds (#326). nil (a file whose rate is unknown)
  -- counts as the server rate
  local function slot_file_seconds(sample_rate)
    local seconds = S.performance.buffer_seconds
    local server_rate = S.constants.NORNS_SAMPLE_RATE
    if type(sample_rate) == "number" and sample_rate > server_rate then return seconds * server_rate / sample_rate end
    return seconds
  end
  M.slot_file_seconds = slot_file_seconds

  -- The largest start (seconds into the file) that still leaves the slot
  -- full: 0 for a file the slot holds whole
  local function longest_start(file_seconds, sample_rate)
    return math.max(0, file_seconds - slot_file_seconds(sample_rate))
  end
  M.longest_start = longest_start

  -- per slot: the id of the clock that reloads the slot's file at a new
  -- start, and its handle (a clock helper's, #870)
  local start_reload_clocks = {}
  M.start_reload_clocks = start_reload_clocks  -- the tests find the clock ids here
  local start_reload_handles = {}

  -- End the slot's pending start reload: stopped, never canceled while its
  -- wake may be posted (a detent 0.3 s after the last), or, at cleanup
  -- (`ending`), canceled at once
  local function cancel_start_reload(slot, ending)
    local handle = start_reload_handles[slot]
    if ending then S.lib.clocks.cancel(handle) else S.lib.clocks.stop(handle) end
    start_reload_handles[slot], start_reload_clocks[slot] = nil, nil
  end

  -- the number of the slot's load that never reached the engine, which
  -- M.reload_lost sends again, set only for its load_buffer call
  local resending = nil

  -- Load path into the slot from start seconds into the file (default 0)
  function load_buffer(slot, path, start)
    local lost = resending
    resending = nil
    slot = slot_index(slot)
    if not slot or not is_sound_file_path(path) then return end
    start = (type(start) == "number" and start == start and start > 0 and start < math.huge) and start or 0
    local buffer = S.buffers[slot]
    -- remembered (with what it replaces) until a clear or recording, or
    -- tracked_loads newer loads, in case the engine reports it failed.
    -- A load being checked (the slot's checking_load, or one a tracked
    -- load's state would give back) is never dropped while it is, and does
    -- not count in the bound: its failure must end its check (#980). The
    -- list holds those and at most tracked_loads others
    local previous_arm = buffer.arm_loads
    buffer.arm_loads = nil
    local rollback = buffer.load_rollback
    local latest = buffer.pending_loads[#buffer.pending_loads]
    -- #1875: the engine gate's repair sends a load lost at sclang's socket
    -- again through M.reload_lost, naming it. The gate names the newest of
    -- a check span's loads, which arrived when only an older one was lost:
    -- one the engine has reported under its own number (reported) is
    -- resent as a plain reload. While the named load is still the slot's
    -- newest and its newest entry, unreported, it is taken as
    -- lost: it left the slot as it was, as a refusal that changed nothing does: this load
    -- takes over its rollback state and its entry, its number counts in
    -- the rollback's refused span, and the rollback stays the one the lost
    -- load kept. A long file's check (checking_load) is the lost load's
    -- too: this load starts its own. A recording since leaves no entry
    -- (record_buffer empties pending_loads) and owns the slot's rollback
    -- (recording_started); the gate resends the load only while the
    -- slot's count differs, which a take bound to it that arrived would
    -- have settled, so both were lost and the engine holds what the load
    -- replaced: the take kept the load's entry state and rollback
    -- (S.lib.record.load_before_take), which this load takes over as from
    -- an entry (#2041)
    local resent = lost ~= nil and latest ~= nil and latest.number == lost and lost == buffer.loads_sent
      and not latest.reported
    local bound = not resent and lost ~= nil and latest == nil and lost == buffer.loads_sent
      and S.lib.record.load_before_take(slot, lost)
    if bound then
      latest, resent = {number = lost, previous = bound.previous}, true
      rollback = bound.rollback
      buffer.load_rollback = rollback
    end
    -- (#1876) a restore's resend is still the restore: it counts once its
    -- audio is reported, and fails as a restore does
    local restoring = resent and buffer.restoring
    local previous
    if resent then
      previous = latest.previous
      -- (#2064) The gate names the newest load whichever was lost, and
      -- until a check adopts Lua's count the engine numbers the one that
      -- arrived as the load before it. While a load before the named one
      -- is unresolved, Lua cannot tell which state the engine holds: a
      -- refusal gives back a slot that says so, holding every candidate
      -- (unresolved_states, and the named file as the slot shows it now)
      -- for the length the engine then reports to tell apart
      -- (decide_undecided). Meanwhile buffers.data keeps the earlier file,
      -- the state the named one replaced, or, when that state is no file
      -- (a load over an armed take), what the rollback's settled state saves
      if lost - 1 > buffer.loads_resolved then
        local named = M.shown_state(slot)
        if named.path ~= path or named.take_number ~= nil then
          named = {path = path, loaded = true, start = start}
          named.sample_rate, named.file_seconds = file_length(path)
        end
        local states = unresolved_states(buffer, lost)
        states[#states + 1] = named
        local kept = latest.previous
        -- (#2145) over a slot already weighing candidates, what it kept
        if kept.undecided then
          kept = kept.undecided.saved
        elseif kept.path == nil or kept.after_cancel then
          kept = rollback and rollback.previous or {}
          if kept.confirm_since ~= nil or kept.checking_load ~= nil or kept.after_cancel then kept = {} end
        end
        previous = undecided_state(buffer, states, kept)
      end
      table.remove(buffer.pending_loads)
      rejected_load_span(rollback, buffer.loads_sent, latest.number, false)
      latest = nil
    else
      -- (#2096: the gate sends a clear again only while it is the slot's
      -- latest change, and a refusal, or the resend refused, gives this back)
      previous = M.weigh_unsure_clear(slot, buffer_state_before_load(slot))
    end
    if rollback and latest and latest.number == buffer.loads_sent and latest.zero and previous.loaded
      and previous.path == latest.path and previous.confirm_since == nil and buffer.load_reported_audio then
      -- Remember the published successor even if later requests evict its
      -- ordinary rollback entry. A failure naming this file invalidates it.
      rollback.file = {number = latest.number, state = previous, seconds = buffer.seconds}
    end
    buffer.loads_sent = buffer.loads_sent + 1
    buffer.load_reported_audio = false
    -- (the oldest other goes, one at a time, until fewer than tracked_loads
    -- are left, so the list comes back to its bound once a chain of checks
    -- has ended; which loads are checked is worked out again after each
    -- drop, since a dropped load's state may have been all that named one)
    while true do
      local checked = {[buffer.checking_load or false] = true}
      for _, load in ipairs(buffer.pending_loads) do checked[load.previous.checking_load or false] = true end
      local others, oldest = 0, nil
      for index, load in ipairs(buffer.pending_loads) do
        if not checked[load.number] then
          others = others + 1
          oldest = oldest or index
        end
      end
      if others < BUFFER_SETTLE.tracked_loads then break end
      local dropped = table.remove(buffer.pending_loads, oldest)
      -- (#2132) what it replaced stays a candidate while its outcome is
      -- unresolved (unresolved_states), however many loads are in flight:
      -- the bound limits what is tracked in detail, never whether a wait
      -- ends. Entries the engine has since reached are dropped here, and a
      -- clear or recording drops them all (they are past its boundary)
      local after, untracked = math.max(buffer.loads_resolved, buffer.loads_boundary), {}
      for _, load in ipairs(buffer.untracked_loads) do
        if load.number > after then untracked[#untracked + 1] = load end
      end
      if dropped.number > after then untracked[#untracked + 1] = {number = dropped.number, previous = dropped.previous} end
      buffer.untracked_loads = untracked
    end
    local take = S.lib.record.replacement_before_load(slot)
    local settled = previous.loaded and not previous.confirm_since and not previous.checking_load
      and S.lib.samples.is_bound(slot)
    if not resent and (take or (rollback and rollback.applied) or (not rollback and settled)) then
      take = take or (rollback and rollback.take)
      buffer.load_rollback = {take = take, kept = take and take.ended, previous = previous,
        before_seconds = buffer.seconds, first = buffer.loads_sent, rejected = {}}
      if take and previous.loaded and previous.take_number == take.number
        and buffer.settings_take_number == take.number and S.lib.samples.is_bound(slot) then
        buffer.load_rollback.had_settings = true
        buffer.load_rollback.settings = S.lib.samples.snapshot(slot)
      end
      if previous_arm and take == previous_arm.take and previous.after_cancel then
        -- At most one pre-arm span (rooted in settled audio) and one
        -- post-arm span. The earlier receipts name only loads before this one.
        previous_arm.last = buffer.loads_sent - 1
        previous_arm.unverified = unverified_arm(buffer)  -- (#2149: saves the last settled state)
        buffer.load_rollback.arm = previous_arm
      end
    end
    table.insert(buffer.pending_loads, {number = buffer.loads_sent, path = path, previous = previous})
    -- loading cancels a recording in progress in the engine
    S.lib.record.end_take(slot)
    cancel_start_reload(slot)
    engine.loadBuffer(slot - 1, path, start)
    -- the overview shown is the replaced audio's: it goes now, even for a
    -- file of the same length (#401)
    S.lib.waveforms.forget(slot)
    -- the BUFFER page's file selector and a restore on start load directly
    set_buffer_file_param(slot, path)
    -- a scratch take restored on start keeps its take name
    buffer.name = path == scratch_take_path(slot) and ("take " .. slot) or path:match("[^/]*$")
    -- shown at once; the engine's report settles loaded (buffer_state_changed)
    buffer.loaded = true
    buffer.recording = false
    buffer.finishing = false
    buffer.restoring = restoring
    buffer.settled_empty = false
    buffer.kept_state, buffer.undecided = nil, nil
    buffer.take_number, buffer.take_unsaved = nil, false
    buffer.confirm_since = util.time()
    S.lib.ui_slice_editor.close(slot)
    buffer.path = path
    buffer.missing_path = nil
    buffer.start, buffer.sent_start = start, start
    buffer.sample_rate, buffer.file_seconds = file_length(path)
    -- (without the bufferState poll no report could ever end a check; the
    -- engine names no load in its check, so its reports of the old audio
    -- meanwhile name the load before this one and never act, #983)
    buffer.checking_from = (S.buffer_polls.state ~= nil and checked_before_load(path, start)) and buffer.seconds or nil
    buffer.checking_load = buffer.checking_from ~= nil and buffer.loads_sent or nil
    if buffer.checking_load then start_check_notice(slot, buffer.checking_load) end
    -- over audio, the engine reports 0 s when the load takes effect: until
    -- then a report of audio is the old audio's (a check waits for a report
    -- that differs instead; without the polls no report could end the
    -- wait, and without the failure report a bad file would wait forever)
    buffer.awaiting_zero = buffer.checking_from == nil and buffer.seconds > 0
      and S.buffer_polls.state ~= nil and S.buffer_polls.load_failed ~= nil
    buffer_display_changed()
  end

  -- The engine gate's resend of the slot's load number lost, which never
  -- reached the engine (lib/engine_gate.lua, #1391): an ordinary load
  -- through the gate, which takes over the lost load's rollback (#1875)
  function M.reload_lost(slot, path, start, lost)
    resending = type(lost) == "number" and lost or nil
    load_buffer(slot, path, start)
  end

  function clear_buffer(slot)
    slot = slot_index(slot)
    if not slot then return end
    M.unresolved_before_change(slot, true)  -- #2064, #2096 (before anything here changes the slot)
    S.lib.record.end_take(slot)
    cancel_start_reload(slot)
    local buffer = S.buffers[slot]
    buffer.clears_sent = buffer.clears_sent + 1  -- (before the command: the gate numbers it, #2107)
    buffer.cleared_loads = buffer.loads_sent
    engine.clearBuffer(slot - 1)
    set_buffer_file_param(slot, _path.audio)
    buffer.arm_loads, buffer.load_rollback = nil, nil
    buffer.name = "empty"
    buffer.loaded = false
    buffer.recording = false
    buffer.finishing = false
    buffer.restoring = false
    buffer.settled_empty = false
    buffer.kept_state, buffer.undecided = nil, nil
    buffer.take_number, buffer.take_unsaved = nil, false
    buffer.awaiting_zero = false
    buffer.seconds = 0
    S.lib.scan.slot_length_changed(slot)  -- #1336
    buffer.confirm_since = nil
    buffer.path = nil
    buffer.missing_path = nil
    buffer.checking_from, buffer.checking_load = nil, nil
    buffer.start, buffer.sent_start, buffer.sample_rate, buffer.file_seconds = 0, 0, nil, nil
    buffer.pending_loads, buffer.untracked_loads = {}, {}  -- a failure reported for an earlier load changes nothing now
    S.lib.samples.drop_own(slot)  -- 3.7: a take's settings go with it
    S.lib.samples.unbind(slot)
    -- no overview, and no mark of a load it superseded (#976)
    S.lib.waveforms.changed(slot)
    buffer_display_changed()
  end

  -- A save's path in flight (any slot's tracked save) or a file already there
  local function save_path_taken(path)
    if util.file_exists(path) then return true end
    for slot = 1, NUM_BUFFERS do
      for _, save in ipairs(S.buffers[slot].pending_saves) do
        if save.path == path then return true end
      end
    end
    return false
  end

  -- Timestamped stereo WAV in audio/strata/, so it shows in the file
  -- browser; kind "loop" names a loop region's file. The time is to the
  -- second, so a name another save of this session still writes, or a file
  -- already has (the clock set back), takes a counter: -2, -3, ... (#522)
  function buffer_save_path(slot, kind)
    local base = buffer_audio_dir .. os.date("%Y%m%d-%H%M%S") .. "-buf" .. slot .. (kind == "loop" and "-loop" or "")
    local path, count = base .. ".wav", 1
    while save_path_taken(path) do
      count = count + 1
      path = base .. "-" .. count .. ".wav"
    end
    return path
  end

  -- The next save must fit in the four consecutive numbers from the oldest
  -- outstanding one. A later result can leave a hole inside that span.
  local function save_queue_full(buffer)
    local oldest = buffer.pending_saves[1]
    return oldest and buffer.saves_sent + 1 - oldest.number >= BUFFER_SETTLE.tracked_saves
  end

  -- PARAMETERS draws the trigger's name itself while its menu is open.
  local function update_save_param(slot, buffer)
    local trigger = params:lookup_param("buf" .. slot .. "_save")
    trigger.name = "buffer " .. slot .. (save_queue_full(buffer) and " save queue full" or " save")
  end

  -- One private, preallocated inode per Lua/engine lifetime (#1091).
  -- Only Lua removes its mktemp name. Both sides retain their open handle.
  local receipt = {}
  local function remove_receipt_name()
    if receipt.path then
      local removed, why = os.remove(receipt.path)
      if removed then receipt.path = nil else print("cannot unlink save receipt: " .. tostring(why)) end
    end
  end

  local function receipt_ready()
    if not receipt.file then return false end
    if not receipt.ready then
      if not receipt.file:seek("set", receipt.start - 4) then return false end
      receipt.ready = receipt.file:read(4) == "\0\0\0\1"
      if receipt.ready then remove_receipt_name() end
    end
    return receipt.ready
  end

  local function bind_save_receipt()
    -- norns has /dev/shm (tmpfs). macOS, for the off-device checks, uses /tmp.
    local opened, pipe = pcall(io.popen, "dir=/dev/shm; test -d $dir || dir=/tmp; mktemp $dir/strata-save-XXXXXXXXXXXXXXXXXXXXXXXX")
    if not opened or not pipe then return end
    local path = pipe:read("*l")
    local created = pipe:close()
    local token = path and path:match("/strata%-save%-(%w+)$")
    if not created or not token or #token ~= 24 or
      (path ~= "/dev/shm/strata-save-" .. token and path ~= "/tmp/strata-save-" .. token) then return end
    receipt.path, receipt.token = path, token
    local file = io.open(path, "r+b")
    receipt.file = file
    if not file then remove_receipt_name(); return end
    local header = "strata-save-v1 " .. token .. "\n"
    receipt.start = #header + 4
    if file:setvbuf("no") and file:write(header, string.rep("\0", 4 + NUM_BUFFERS * 4 * 8)) and file:flush() then
      local ok, why = pcall(function() engine.bindSaveResults(token) end)
      if ok then return end
      print("save result binding unavailable (restart norns): " .. tostring(why))
    end
    file:close()
    receipt.file = nil
    remove_receipt_name()
  end

  -- Retry a lost startup binding on an attempted save, at most once per
  -- second. The same still-open inode and token survive every retry.
  local function ensure_save_receipt()
    if receipt_ready() then return true end
    local now = util.time()
    if not receipt.last_bind or now < receipt.last_bind or now - receipt.last_bind >= 1 then
      receipt.last_bind = now
      if receipt.file then
        pcall(function() engine.bindSaveResults(receipt.token) end)
      else
        bind_save_receipt()
      end
    end
    return receipt_ready()
  end

  local function saved_outcome(slot, number)
    if not receipt_ready() then return nil end
    local cell = (slot - 1) * 4 + (number - 1) % 4
    if not receipt.file:seek("set", receipt.start + cell * 8) then return nil end
    local bytes = receipt.file:read(8)
    if not bytes or #bytes ~= 8 or bytes:sub(1, 4) ~= bytes:sub(5) then return nil end
    local a, b, c, d = bytes:byte(1, 4)
    local encoded = ((a * 256 + b) * 256 + c) * 256 + d
    if math.floor(encoded / 2) == number then return encoded % 2 == 1 end
    return nil
  end

  local sweep_save_results
  local function watch_save_results()
    if receipt.clock then return end
    receipt.clock = S.lib.clocks.run(function(handle)
      while handle.sleep(1) do
        for slot, buffer in ipairs(S.buffers) do
          sweep_save_results(slot)
          local oldest = buffer.pending_saves[1]
          if oldest then
            local age = util.time() - oldest.sent_at
            if age < 0 or age >= 1 then
              engine.requestSaveResult(slot - 1, oldest.number)
            end
          end
        end
      end
    end)
  end

  -- Save refusals: "invalid" for a bad slot, "busy" while recording or
  -- finishing, "loading" until the new file is confirmed, and "empty"
  -- when the engine reports no audio.
  -- "save queue full" while the oldest outstanding save holds the window.
  local function save_refusal(slot)
    if not valid_buffer_slot(slot) then return "invalid" end
    local buffer = S.buffers[slot]
    if buffer.recording or buffer.finishing then
      print("buffer " .. slot .. " is recording, nothing to save yet")
      return "busy"
    end
    if unconfirmed_take(slot) then
      print("buffer " .. slot .. "'s take awaits the engine's word, nothing to save yet")
      return "busy"
    end
    if buffer.confirm_since ~= nil then
      header_flash("buf " .. slot .. " loading")
      print("buffer " .. slot .. " is loading, nothing to save yet")
      return "loading"
    end
    if buffer.seconds <= 0 then
      print("buffer " .. slot .. " is empty, nothing to save")
      return "empty"
    end
    if save_queue_full(buffer) then
      print("buffer " .. slot .. " save queue full")
      header_flash("save queue full")
      return "save queue full"
    end
    return nil
  end

  -- The loop (start, length: fractions of the slot) a save of the slot's loop
  -- region writes: the selected voice's if it reads the slot, else the
  -- lowest-numbered voice's that does, else the whole slot
  local function loop_region(slot)
    local LOOP = S.lib.loops.LOOP
    local reader = nil
    if voice_buffer_slot(S.selected_voice) == slot then
      reader = S.selected_voice
    else
      for voice_idx = 1, NUM_VOICES do
        if voice_buffer_slot(voice_idx) == slot then
          reader = voice_idx
          break
        end
      end
    end
    if not reader then return 0, 1 end
    local values = S.voices[reader].values
    return values[LOOP.start_key] or 0, values[LOOP.length_key] or 1
  end

  -- Admit before choosing a name, numbering or sending. Keep the filename
  -- and the whole save's settings until this particular result arrives.
  local function send_save(slot, loop)
    slot = slot_index(slot)
    if receipt.retired then return false, "save unavailable" end
    local refusal = save_refusal(slot)
    if refusal then return false, refusal end
    if not ensure_save_receipt() then
      header_flash("save unavailable")
      print("buffer " .. slot .. " save unavailable: no engine receipt")
      return false, "save unavailable"
    end
    local start, length = 0, 1
    if loop then
      start, length = loop_region(slot)
      start = util.clamp(start, 0, 1)
      length = util.clamp(length, 0, 1 - start)
    end
    util.make_dir(buffer_audio_dir)
    local path = buffer_save_path(slot, loop and "loop")
    local clock_ok, why = pcall(watch_save_results)
    if not clock_ok then
      print("buffer " .. slot .. " save unavailable: " .. tostring(why))
      return false, "save unavailable"
    end
    local buffer = S.buffers[slot]
    buffer.saves_sent = buffer.saves_sent + 1
    table.insert(buffer.pending_saves, {number = buffer.saves_sent, path = path, loop = loop, sent_at = util.time(),
      settings = (not loop) and S.lib.samples.snapshot(slot) or nil})
    engine.saveBufferRequest(slot - 1, path, start, length, buffer.saves_sent, receipt.token)
    update_save_param(slot, buffer)
    request_redraw()
    print("buffer " .. slot .. (loop and " saving its loop to " or " saving to ") .. path)
    return true
  end

  function save_buffer(slot) return send_save(slot) end
  function save_buffer_loop(slot) return send_save(slot, true) end

  -- The legacy poll identifies a physical write. Direct callers can occupy
  -- those numbers too. A matching entry in our session inode independently
  -- proves this Lua request's outcome; a plain poll can only wake a scan.
  local stop_save_clock_when_idle
  -- The pending save at index ends, failed or written: the queue advances
  -- and its flash shows (the receipt's outcome, or a save the engine gate
  -- found lost at sclang's socket, save_lost)
  local function finish_save(slot, buffer, index, failed)
    local save = table.remove(buffer.pending_saves, index)
    update_save_param(slot, buffer)
    if failed then
      print("buffer " .. slot .. ": cannot save " .. save.path .. " (the engine wrote nothing; a file already there is kept)")
    else
      print("buffer " .. slot .. " saved to " .. save.path)
      -- 3.7: a whole save's file has the settings the slot had at the send
      if save.settings then S.lib.samples.store_file(save.path, save.settings) end
    end
    -- (a failure in the header, on every page, and the hint row's saving
    -- flash it answers ends, never another flash raised since; a file
    -- written in BUFFER's hint row, #878)
    if save.number == buffer.saves_sent and failed then
      header_flash("buf " .. slot .. " save failed")
      if S.lib.ui_flash.text("hints") == M.saving_flash_text(slot, save.loop) then buffer_page_flash(nil) end
    elseif save.number == buffer.saves_sent then
      buffer_page_flash("saved buf " .. slot .. (save.loop and " loop" or ""))
    end
    request_redraw()  -- the row's saving mark may end (M.saving, #905)
    return true
  end

  local function settle_save(slot, buffer, index)
    local failed = saved_outcome(slot, buffer.pending_saves[index].number)
    if failed == nil then return end
    return finish_save(slot, buffer, index, failed)
  end

  -- The result clock ends once no slot has a save pending
  stop_save_clock_when_idle = function()
    for _, other in ipairs(S.buffers) do
      if other.pending_saves[1] then return end
    end
    if receipt.clock then S.lib.clocks.stop(receipt.clock) end
    receipt.clock = nil
  end

  sweep_save_results = function(slot)
    local buffer = S.buffers[slot]
    if not buffer.pending_saves[1] then return end
    local index = 1
    while buffer.pending_saves[index] do
      if not settle_save(slot, buffer, index) then index = index + 1 end
    end
    stop_save_clock_when_idle()
  end

  -- #1391: the engine gate found this save's saveBufferRequest lost at
  -- sclang's socket (the engine never heard it, so no result will come):
  -- it settles as a failed save does, unless its result came meanwhile
  function M.save_lost(slot, number)
    local buffer = valid_buffer_slot(slot) and S.buffers[slot]
    if not buffer then return false end
    for index, save in ipairs(buffer.pending_saves) do
      if save.number == number then
        if settle_save(slot, buffer, index) == nil then finish_save(slot, buffer, index, true) end
        stop_save_clock_when_idle()
        return true
      end
    end
    return false
  end

  function buffer_save_result(value)
    if value == 0 then receipt_ready(); return end  -- bind acknowledgement
    if type(value) ~= "number" or value ~= value or value < 0 or value == math.huge
      or value ~= math.floor(value) then return end
    sweep_save_results(math.floor(value % NUM_BUFFERS) + 1)
  end

  -- A recording and an explicit load can name the same scratch WAV. Only
  -- the recording that made the RAM audio owns its write result.
  local function forget_take_path(state, number)
    if not state or state.take_number ~= number or state.take_unsaved then return false end
    state.path, state.take_unsaved = nil, true
    return true
  end

  -- An armed replacement keeps both possible owners until its cancellation
  -- and the slot length say whether the prior audio survived.
  local function forget_displaced_take_path(previous, number)
    forget_take_path(previous, number)
    if previous.after_cancel then forget_take_path(previous.kept, number) end
  end

  -- takeWriteFailed poll (#312): the engine could not write the scratch
  -- take of one of the slot's recordings (a full card, a folder it cannot
  -- make). The magnitude is record number * NUM_BUFFERS + slot index. Lua
  -- assigns the number (records_sent); its requests have negative reports.
  -- Match the recording that owns each copy of the RAM audio. An armed
  -- recording can still be canceled, giving an older take back.
  local function take_write_failed(value)
    -- Only numbered requests have negative reports. The positive poll of
    -- a legacy caller may carry the very same slot and request number.
    if type(value) ~= "number" or value ~= value or value >= 0 or value == -math.huge
      or value ~= math.floor(value) then return end
    value = -value
    local slot = math.floor(value % NUM_BUFFERS) + 1
    local number = math.floor(value / NUM_BUFFERS)
    if not valid_buffer_slot(slot) then return end
    local buffer = S.buffers[slot]
    -- A retained previous take can have the maximum ID just after a wrap.
    -- Each destination below must independently own this exact number.
    if number < 1 then return end
    local arm = buffer.arm_loads or (buffer.load_rollback and buffer.load_rollback.arm)
    if arm then
      if arm.loads.take and arm.loads.take.number == number then arm.loads.take.write_failed = true end
      forget_take_path(arm.loads.previous, number)
    end
    local rollback = buffer.load_rollback
    if rollback then
      if rollback.take and rollback.take.number == number then rollback.take.write_failed = true end
      forget_displaced_take_path(rollback.previous, number)
    end
    if rollback and rollback.arm then
      forget_take_path(rollback.arm.take.previous, number)
    end
    local previous = S.lib.record.scratch_write_failed(slot, number)
    forget_take_path(previous, number)
    forget_take_path(buffer.kept_state, number)
    for _, load in ipairs(buffer.pending_loads) do
      forget_displaced_take_path(load.previous, number)
    end
    if buffer.recording then
      if number ~= buffer.records_sent then
        -- The new recording owns take_unsaved. It may still display the
        -- previous recording's path until it ends.
        if buffer.take_number == number and buffer.path then
          buffer.path = nil
          buffer_display_changed()
        end
        return
      end
      buffer.take_unsaved = true
    elseif not forget_take_path(buffer, number) then
      return
    end
    print("buffer " .. slot .. ": cannot write its take to " .. scratch_take_path(slot)
      .. " (it plays until the script ends; save the buffer to keep it)")
    header_flash("take " .. slot .. " unsaved")  -- a failure: on every page, whole in its room (#878)
    buffer_display_changed()
  end

  local function settled_replacement(buffer)
    return buffer.settled_empty == "take" or buffer.settled_empty == "kept take"
  end

  -- (#2064) A length report under the slot's newest load while it is
  -- undecided: the engine holds the candidate that gives that length
  -- (reported_hundredths: a file's rate, its start and every slot length
  -- the engine may have, or 0 s for an empty slot, in the report's
  -- hundredths, which #1691 compares too). One match settles it on that state (the same
  -- file from the same start, or an empty slot, counted once); two, or
  -- none, or a candidate whose length is unknown leave it undecided (a
  -- check that agrees ends it, M.loads_checked, #2147, #2148). True
  -- when it settled
  local function decide_undecided(slot, seconds)
    local candidates = S.buffers[slot].undecided
    local reported = math.floor(seconds * 100 + 0.5)
    local match, match_key
    for _, state in ipairs(candidates.states) do
      local lowest, highest = reported_hundredths(state)
      if lowest == nil then return false end
      if lowest <= reported and reported <= highest then
        local key = state.loaded and ((state.path or ("take " .. tostring(state.take_number))) .. "\0"
          .. tostring(state.start or 0)) or "empty"
        if match and key ~= match_key then return false end
        match, match_key = state, key
      end
    end
    if not match then return false end
    local state = {}
    for key, value in pairs(match) do state[key] = value end
    state.confirm_since, state.checking_from, state.checking_load, state.undecided = nil, nil, nil, nil
    state.restoring, state.settled_empty = false, false
    apply_buffer_state(slot, state)
    return true
  end

  -- bufferState poll: one slot per message, (load number * (NUM_BUFFERS +
  -- 1) + slot index) * BUFFER_STATE_STRIDE + seconds (#578). The load
  -- number is the loadBuffer commands the engine had received for the slot
  -- when it sent the report, modulo BUFFER_STATE_LOADS, whatever change the
  -- report is of, but never a load still in its check, nor any after it
  -- (#983: the reports then name the load before it); load_buffer counts
  -- the same commands (loads_sent). A report with another number was sent
  -- before the engine had the slot's newest load, or before its check
  -- ended: it tells what that load replaces, so it is ignored, and
  -- two quick loads never show the first one's length or status. A clear,
  -- a recording or a failed load sent since reaches the engine after that
  -- load, so its reports (and the periodic ones after it) carry its number.
  -- More than BUFFER_STATE_LOADS loads of a slot in flight wrap the number:
  -- an older report can then pass, as every report did before (the
  -- awaiting_zero and check rules still apply); the slot and the seconds
  -- never depend on it. Slot index NUM_BUFFERS is the slots' length, which
  -- names no load (number 0). The seconds are rounded to the hundredth the
  -- engine sent: a 32-bit float keeps the largest value, 61300, to 2^-8 s.
  -- It also settles a take or load awaiting the engine (confirm_since set,
  -- settle_buffer_slot), on any report, repeated or not: audio settles it at
  -- once, 0 s only BUFFER_SETTLE.confirm_seconds after the change. A take or
  -- load that settled empty (a periodic 0 before a slow take or file read
  -- completed) is adopted when audio is reported later, as long as nothing
  -- else (load, clear, a new recording) happened in the slot since. A load
  -- the engine is still checking (checking_from) settles nothing until its
  -- own 0 s, the load taking effect (its read then settles as any load's),
  -- or, for a check a later load's failure gave back, the first report
  -- that names that later load (#983); a report under that check's own
  -- number is its rejection's, whose seconds alone are kept (#1016).
  local function buffer_state_changed(value)
    local peaks_unavailable = value < 0 or nil
    value = math.abs(value)
    local cell = math.floor(value / BUFFER_STATE_STRIDE)
    local engine_slot = cell % (NUM_BUFFERS + 1)
    local load_number = math.floor(cell / (NUM_BUFFERS + 1))
    local seconds = math.floor((value - cell * BUFFER_STATE_STRIDE) * 100 + 0.5) / 100
    -- slot index NUM_BUFFERS: the engine's slot length, not a slot (#153)
    if engine_slot == NUM_BUFFERS then
      if load_number == 0 then S.lib.performance.engine_slot_seconds(seconds) end
      return
    end
    local slot = engine_slot + 1
    if not valid_buffer_slot(slot) then return end
    local buffer = S.buffers[slot]
    -- a check a later load's failure gave back, rejected after canceling a
    -- recording: the engine re-reports the length the cancel left under
    -- the checked load's own number just before its failure, and no other
    -- report names that load once every later one has failed (#1016). Its
    -- seconds are what the failure's undo reads (resolve_previous); it
    -- ends no check and settles nothing
    local given_back = buffer.checking_load ~= nil and buffer.checking_load ~= buffer.loads_sent
    if given_back and load_number == buffer.checking_load % BUFFER_STATE_LOADS
        and load_number ~= buffer.loads_sent % BUFFER_STATE_LOADS then
      if seconds > 0 then
        for _, load in ipairs(buffer.pending_loads) do
          if load.number == buffer.checking_load then load.reported_audio = true; break end
        end
      end
      buffer.peaks_unavailable = peaks_unavailable
      if buffer.seconds ~= seconds then
        buffer.seconds = seconds
        S.lib.scan.slot_length_changed(slot)  -- #1336
        request_redraw()
        if S.lib.grid_core.any_page(S.constants.GRID_PAGES.sources) or S.lib.grid_core.any_page(S.constants.GRID_PAGES.positions, 2) then grid_redraw() end
      end
      return
    end
    -- (#2104) The engine's count of the loads it received lies between the
    -- last one Lua has proven (loads_proven: a report's or an answered
    -- check's) and loads_sent, and a report names no count above it. Under
    -- BUFFER_STATE_LOADS apart, the number names exactly one count in that
    -- range, proven from then on; that many apart or more (that many loads
    -- out with no report back), it may be a wrapped one and proves
    -- nothing: the report is held back until the check answers
    -- (M.loads_checked). (A long file's check names an older count, #983:
    -- with nothing lost the engine's count is loads_sent all the same)
    local span = buffer.loads_sent - buffer.loads_proven
    if span >= BUFFER_STATE_LOADS and S.lib.engine_gate.checked() then
      if load_number == buffer.loads_sent % BUFFER_STATE_LOADS then buffer.reports_held = true end
      return
    end
    local named
    if span < BUFFER_STATE_LOADS then
      named = buffer.loads_sent - (buffer.loads_sent - load_number) % BUFFER_STATE_LOADS
      if named > buffer.loads_proven then buffer.loads_proven = named end
    end
    -- sent before the engine had the slot's newest load (#578). (#2145) A 0 s
    -- under an older count, over a state that reports audio, is that load
    -- taking effect if the engine's count is Lua's there, which a lost load
    -- before it would break: noted on the load's entry (zero), it counts
    -- once a check answers with the slot's count agreed (M.loads_checked)
    if load_number ~= buffer.loads_sent % BUFFER_STATE_LOADS then
      if seconds == 0 and named and named > buffer.loads_resolved then
        for _, list in ipairs({buffer.untracked_loads, buffer.pending_loads}) do
          for _, load in ipairs(list) do
            local lowest = load.number == named and reported_hundredths(load.previous)
            if lowest and lowest > 0 then load.zero = true end
          end
        end
      end
      return
    end
    -- the engine had the newest load, so a gate resend naming it is no
    -- lost load's: a plain reload (#1875)
    local newest = buffer.pending_loads[#buffer.pending_loads]
    if newest and newest.number == buffer.loads_sent then newest.reported = true end
    buffer.loads_resolved = buffer.loads_sent
    -- (#2064) a load after the last clear or recording reported: what it kept is past
    if buffer.loads_sent > buffer.loads_boundary then buffer.unsure, buffer.unsure_clear = nil, false end  -- (#2096: a load's entry keeps a clear's)
    -- (#2096) the clear's own 0 s, where it proves the clear arrived
    if seconds == 0 and buffer.clear_proof and buffer.loads_sent == buffer.loads_boundary then
      buffer.unsure_clear, buffer.clear_proof = false, false
    end
    if (buffer.finishing or settled_replacement(buffer)) and not S.lib.record.accepts_finishing_length(slot, seconds) then return end
    if buffer.load_rollback then
      buffer.load_rollback.seconds = seconds
      local latest = buffer.pending_loads[#buffer.pending_loads]
      if latest and latest.number == buffer.loads_sent then
        if seconds == 0 then latest.zero = true
        elseif buffer.checking_load == latest.number then latest.reported_audio = true end
      end
    end
    if seconds > 0 then buffer.load_reported_audio = true end
    local changed = buffer.seconds ~= seconds
    local overview_changed = changed or buffer.peaks_unavailable ~= peaks_unavailable
    buffer.peaks_unavailable = peaks_unavailable
    buffer.seconds = seconds
    if changed then S.lib.scan.slot_length_changed(slot) end  -- #1336
    local has_audio = seconds > 0
    local rollback = buffer.load_rollback
    if rollback and rollback.arm and rollback.applied then
      if settle_refused_arm(slot, rollback) then changed = true end
    end
    -- the first report after a replace take was canceled (the engine sends
    -- it right after "canceled") says what the take left: audio means it had
    -- not prepared the slot, which is as it was before the take
    if buffer.kept_state ~= nil then
      settle_kept_state(slot, has_audio)
      changed = true  -- (#2098: what buffers.data saves follows it either way)
    elseif buffer.arm_loads and buffer.arm_loads.restored and resolve_ending_take(slot, buffer.arm_loads) then
      apply_buffer_state(slot, buffer.arm_loads.take.previous)
      buffer.arm_loads = nil
      changed = true
    end
    if S.lib.record.slot_reported(slot, seconds) then changed = true end
    -- A change in the length or the publication outcome invalidates the
    -- cached overview, even for a replacement of the same length (#1187);
    -- another change with audio (a dub's slot now loaded) only rereads it
    if overview_changed then
      S.lib.waveforms.changed(slot)
      if peaks_unavailable then S.lib.samples.send_gain(slot) end
    elseif changed and has_audio then
      S.lib.waveforms.stale(slot)
    end
    if buffer.checking_from ~= nil then
      -- the engine names no load still in its check (#983), so this report
      -- comes after the checked load's outcome. Under its own number
      -- (checking_load, the newest) only its 0 s says it took effect: any
      -- other length is the slot's old audio, reported at its rejection,
      -- whose failure report undoes it. Under a later load's number (that
      -- load's failure gave the check back) every load up to it has an
      -- outcome: the checked one took effect, its 0 s perhaps sent before
      -- the later load reached the engine, or its failure is still to come
      if buffer.checking_load == buffer.loads_sent and has_audio then
        if changed then request_redraw() end
        return
      end
      buffer.checking_from, buffer.checking_load = nil, nil
      cancel_buffer_recording_timer(slot)  -- the check's notice
      buffer.confirm_since = util.time()
      changed = true
      -- a later load's snapshot of this check says it is over too: if that
      -- load fails, the slot comes back as a load awaiting its read, never
      -- as a check no report will end (#399)
      for _, load in ipairs(buffer.pending_loads) do
        if load.previous.checking_from ~= nil then
          load.previous.checking_from, load.previous.checking_load = nil, nil
          load.previous.confirm_since = buffer.confirm_since
        end
      end
    end
    -- a take stopped while still armed has recorded nothing: no length
    -- settles it (a synced take's slot still reports its old audio), only
    -- its "canceled" or "recording" report, or the finishing fallback
    local take = buffer.finishing and S.lib.record.state(slot) or nil
    local stopped_armed = take ~= nil and take.phase == "armed"
    -- a load over audio settles only after its 0 s report (awaiting_zero)
    if buffer.awaiting_zero and not has_audio then buffer.awaiting_zero = false end
    if buffer.confirm_since ~= nil and not stopped_armed and not buffer.awaiting_zero
      and (has_audio or util.time() - buffer.confirm_since >= BUFFER_SETTLE.confirm_seconds) then
      settle_buffer_slot(slot)
      changed = true
    elseif undecided_of(buffer) then
      if decide_undecided(slot, seconds) then changed = true end
    elseif has_audio and buffer.settled_empty and buffer.settled_empty ~= "unverified" then
      confirm_buffer_audio(slot, settled_replacement(buffer))
      changed = true
    end
    -- the periodic poll repeats unchanged values: redraw only on a change
    if not changed then return end
    request_redraw()  -- the BUFFER page shows the seconds, SETUP the restored count
    if S.lib.grid_core.any_page(S.constants.GRID_PAGES.sources) or S.lib.grid_core.any_page(S.constants.GRID_PAGES.positions, 2) then grid_redraw() end
    remember()  -- a take that settled has its scratch path now
  end

  -- (#2147, #2148, #2107) An undecided state's `last` holds the slot: the
  -- slot's own undecided state takes it, or the state a canceled take keeps
  local function settle_on_last(slot, undecided)
    local buffer = S.buffers[slot]
    local state = {}
    for key, value in pairs(undecided.last) do state[key] = value end
    state.undecided, state.awaiting_zero, state.restoring = nil, false, false
    if state.confirm_since ~= nil then state.confirm_since = util.time() end
    if undecided == buffer.undecided then
      apply_buffer_state(slot, state)
    else
      local kept = buffer.kept_state
      if buffer.arm_loads and buffer.arm_loads.take.previous == kept then buffer.arm_loads.take.previous = state end
      buffer.kept_state = state
    end
    buffer_display_changed()
  end

  -- (#2104) A check the engine answered covered the slot's loads up to
  -- `count`: the engine holds Lua's count from there (proven). A report
  -- held back meanwhile named a count that cannot be told (the newest
  -- load's or one a wrap older), so none is read. `agreed` (no load lost)
  -- with `count` the newest: the engine has the newest load, and a report
  -- naming it now comes after it took effect, its 0 s included, so the
  -- load no longer waits for a 0 s (awaiting_zero) a held report may have
  -- carried
  function M.loads_checked(slot, count, agreed)
    local buffer = S.buffers[slot]
    if not buffer then return end
    if count > buffer.loads_proven then buffer.loads_proven = count end
    local held = buffer.reports_held
    buffer.reports_held = false
    if held and agreed and count == buffer.loads_sent then buffer.awaiting_zero = false end
    -- (#2145) a load's 0 s under its own count (zero) proves it took effect
    -- once the engine's count agrees with Lua's past it; a disagreeing count
    -- (a load lost) makes every such count unsure
    local resolved = buffer.loads_resolved
    for _, list in ipairs({buffer.untracked_loads, buffer.pending_loads}) do
      for _, load in ipairs(list) do
        if load.zero and not agreed then load.zero = nil
        elseif load.zero and load.number <= count and load.number > buffer.loads_resolved then
          buffer.loads_resolved = load.number
        end
      end
    end
    -- the slot weighing an unresolved load under refused ones: every load
    -- before them has reached the engine, so it holds what the oldest
    -- refused one replaced
    local refused = buffer.loads_resolved > resolved and undecided_of(buffer) and buffer.undecided.refused
    if refused and buffer.loads_resolved >= refused.below then
      apply_buffer_state(slot, refused.left)
      buffer_display_changed()
    end
    -- (#2147, #2148, #2149) an undecided slot, or the state a canceled
    -- take keeps (kept_state): a lost load makes its `last` unsure; the
    -- slot's count agreed past every load shows each arrived, and a load or
    -- clear sent later always wins in the engine (slotChanges), so the slot
    -- holds `last` (a refusal still to come undoes it as any load's)
    local kept = buffer.kept_state
    for _, undecided in ipairs({undecided_of(buffer) and buffer.undecided or false,
        kept and kept.undecided or false}) do
      if undecided and not agreed then
        undecided.last = nil
      elseif undecided and undecided.last and not undecided.clear and count == buffer.loads_sent then
        settle_on_last(slot, undecided)
      end
    end
  end

  -- (#2107) The gate's check answered with the buffers' count clean after
  -- the slot's clear `number` was sent: it arrived, and every load before
  -- it can no longer change the slot (a later change always wins)
  function M.clear_arrived(slot, number)
    local buffer = S.buffers[slot]
    if not buffer or number ~= buffer.clears_sent then return end
    -- every state weighing this clear: the slot's, a canceled take's, a
    -- take's own previous and a load's entry's
    local kept, take = buffer.kept_state, S.lib.record.state(slot)
    for _, undecided in ipairs({undecided_of(buffer) and buffer.undecided or false, kept and kept.undecided or false}) do
      if undecided and undecided.clear == number and undecided.last then settle_on_last(slot, undecided) end
    end
    local function decided(state)
      if not (state and state.undecided and state.undecided.clear == number and state.undecided.last) then return state end
      local last = {}
      for key, value in pairs(state.undecided.last) do last[key] = value end
      last.undecided = nil
      return last
    end
    if take then take.previous = decided(take.previous) end
    for _, list in ipairs({buffer.pending_loads, buffer.untracked_loads}) do
      for _, load in ipairs(list) do load.previous = decided(load.previous) end
    end
    buffer.unsure, buffer.unsure_clear, buffer.clear_proof = nil, false, false
    buffer.loads_resolved = math.max(buffer.loads_resolved, buffer.cleared_loads)
    -- with no load sent since, a state noted before the clear is past: the
    -- slot last settled on what the clear left, or a take noted since
    if buffer.loads_sent == buffer.cleared_loads and buffer.settled_clear < number then
      buffer.last_settled_state, buffer.settled_clear = empty_buffer_state(false), number
    end
    buffer_display_changed()
  end

  -- bufferLoadFailed poll: the engine could not use the file of one of the
  -- slot's loads (missing, unreadable, unsupported, empty or damaged). value =
  -- (load number * 2 + emptied) * NUM_BUFFERS + slot index; the engine and
  -- load_buffer count a slot's loads alike, from 1. emptied is 0 when the load
  -- left the slot as it was (canceling a recording in it) or a later load,
  -- clear or recording changed the slot since, 1 when it left it empty (the
  -- server's read failed after the slot was zeroed) and nothing has changed
  -- it since (#1035). The failed load is undone only while the slot still
  -- tracks it (pending_loads), or when it is a restore's own that the bound
  -- pushed out (#980), or, emptied, when the slot tracks no load and awaits
  -- a plain load's read or settled it unsettled (#1035, #1040: the
  -- engine's slot is then empty), or when it is the load just before the
  -- oldest tracked one, which was sent over its state (#1040): the
  -- newest load gives the slot the state the failed load left (the state it
  -- replaced: name, path, the file param, settled or not, from
  -- buffer_state_before_load; or an empty slot), so the bad path is never
  -- remembered in buffers.data. A load sent after it (before the report
  -- arrived) stays and inherits that state, to put back if it fails too.
  -- Reports can arrive out of load order (a failed server read is reported
  -- after the fade and the read, a missing file at once), and the splice
  -- handles either order. A clear or a new recording forgets every tracked
  -- load, so it wins; a repeated report finds nothing. The BUFFER page
  -- flashes the failure. `lost`: the engine gate's verdict (M.load_lost,
  -- #2090), with no console line or flash of a failure
  local function load_refused(slot, load_number, emptied, lost)
    local buffer = S.buffers[slot]
    local rollback = buffer.load_rollback
    local arm = buffer.arm_loads or (rollback and rollback.arm)
    if arm and (not arm.last or load_number <= arm.last) then
      -- This refusal belongs to a file sent before the arm. Only its
      -- cancellation can give the old audio back to the displayed slot.
      local returned, file = rejected_load_span(arm.loads, arm.last_load, load_number, emptied)
      -- Its own numbered refusal also retracts a provisional file when
      -- a gap still prevents us from identifying what it replaced. (An
      -- emptied refusal of a later load needs no clause here: it roots the
      -- span at itself, so `returned` already decides it, #1880.)
      local refused_file = arm.file_number and load_number <= arm.last_load and load_number == arm.file_number
      if returned or file or refused_file then
        local ending = returned and returned.take
        local state = (returned and not ending and returned.previous) or (file and file.state)
          or narrowed_candidates(buffer, arm.take.previous, load_number == arm.last_load)
          or unverified_arm(buffer)
        arm.file_number, arm.reported_file = file and file.number, nil
        local kept_changed = buffer.kept_state ~= nil and buffer.kept_state == arm.take.previous
        if kept_changed then buffer.kept_state = state end
        arm.take.previous = state
        arm.known, arm.complete = (returned ~= nil and not ending) or file ~= nil, returned ~= nil
        if rollback and rollback.arm == arm then
          if rollback.applied and settle_refused_arm(slot, rollback) then buffer_display_changed() end
        elseif arm.restored then
          if resolve_ending_take(slot, arm) then state = arm.take.previous end
          apply_buffer_state(slot, state)
          buffer_display_changed()
        elseif S.lib.record.state(slot) == arm.take and arm.take.recovered_armed then
          arm.take.armed_audio = nil
          if M.update_recovered_arm(slot, arm.take) then buffer_display_changed() end
        end
        if returned and arm.known then buffer.arm_loads = nil end
        if kept_changed then buffer_display_changed() end  -- (#2098: buffers.data saves the kept state)
      end
      return
    end
    local returned, file = rejected_load_span(buffer.load_rollback, buffer.loads_sent, load_number, emptied)
    local pending = buffer.pending_loads
    local found = nil
    for index, load in ipairs(pending) do
      if load.number == load_number then
        found = index
        break
      end
    end
    -- A failure with no entry, in a slot that tracks no load: the failures
    -- of every later load gave back a load whose own entry the bound pushed
    -- out, and that load's failure empties the slot as a tracked one's
    -- does. (#980's twin) A restore's: its load (load 1, init's first of
    -- the slot) is the only one whose outcome is still to come, so this is
    -- its failure (a repeated report of a later one's names another
    -- number), and a restore loads into the empty slot of a fresh script.
    -- (#1035) A plain load's, awaiting its read or (#1040) settled
    -- `unsettled` since, on an emptied report: the engine's slot is empty
    -- with no load applied since (every later load was rejected),
    -- whichever load the report names; so is a restore's (load 1) once it
    -- has settled `unsettled` (no longer restoring). Only those settled
    -- states: a repeat of the report (a value request sends the poll's
    -- last value again) finds the slot it emptied, or what came since
    local forgotten_restore = buffer.restoring and load_number == 1
    local settled_forgotten = buffer.settled_empty == "load"
      or (buffer.settled_empty == "restore" and load_number == 1)
    local forgotten_load = emptied and (buffer.confirm_since ~= nil or settled_forgotten)
      and not buffer.restoring and buffer.checking_from == nil and not buffer.recording and not buffer.finishing
    -- (#1040) A failure with no entry, emptied, of the load just before
    -- the oldest tracked one, which was sent over that load's own state
    -- (a load awaiting its outcome: a clear or a recording between leaves
    -- no confirm_since, and a take may still complete, #890): spliced in
    -- as a tracked failure is. The engine's slot was empty when that next
    -- load reached it, and nothing between changed it
    local next_load = pending[1]
    local below_oldest = not found and emptied and next_load ~= nil and next_load.number == load_number + 1
      and next_load.previous.confirm_since ~= nil
    -- (#2090) the gate's verdict on a load a take was sent right after: the
    -- take kept the load's entry (record_buffer emptied pending_loads)
    local after, take
    if not found and lost then after, take = S.lib.record.load_before_take(slot, load_number) end
    local failed, left, heir
    if after then
      local state = emptied and empty_buffer_state(false) or resolve_previous(slot, after.previous)
      if lost and load_number - 1 > buffer.loads_resolved then
        -- (#2090) a load before this one is unresolved too: the check's bit
        -- says only that some load in its span never arrived, so the slot
        -- weighs every state the engine could hold (the take kept them in
        -- `unsure`: each load's previous state and the newest file) by its
        -- next length, and buffers.data keeps the last settled one
        local states = unresolved_states(buffer, load_number)
        state = undecided_state(buffer, states, last_settled(states, buffer))
      end
      if buffer.kept_state == take.previous then buffer.kept_state = state end
      take.previous, take.after_load = state, nil
    elseif found then
      if load_number - 1 <= buffer.loads_resolved then
        buffer.loads_resolved = math.max(buffer.loads_resolved, load_number)
      end
      failed = table.remove(pending, found)
      left = emptied and empty_buffer_state(false) or resolve_previous(slot, failed.previous)
      heir = pending[found]
    elseif below_oldest then
      failed, left, heir = {path = next_load.previous.path}, empty_buffer_state(false), next_load
    elseif returned or file then
      -- The entry aged out, but its exact receipt finished a known span.
      left = returned and returned.previous or file.state
    elseif #pending == 0 and (forgotten_restore or forgotten_load) then
      failed, left = {path = buffer.path}, empty_buffer_state(false)
    else
      return
    end
    if after then
      failed = {path = after.path}
    elseif heir then
      heir.previous = left
    else
      -- buffers_restored needs no undo: a restore loads into a slot that is empty at start, so no report of old audio counted it
      if returned then
        apply_load_rollback(slot, returned, resolve_previous(slot, returned.previous))
      elseif file then
        apply_buffer_state(slot, file.state)
        if buffer.seconds ~= file.seconds then
          buffer.seconds = file.seconds
          S.lib.scan.slot_length_changed(slot)
        end
      elseif buffer.load_rollback and not buffer.load_rollback.applied and #pending == 0
        and buffer.loads_resolved < load_number then
        -- All tracked files refused, but at least one older outcome is
        -- unknown (#2145): the slot weighs what each unresolved load left
        -- and what the oldest refused one replaced by the engine's next
        -- length, and buffers.data keeps the last settled one meanwhile
        local states = unresolved_states(buffer, load_number)
        states[#states + 1] = left
        local weighed = undecided_state(buffer, states, last_settled(states, buffer), left)
        local below = buffer.loads_resolved
        for _, load in ipairs(buffer.untracked_loads) do
          if load.number < load_number then below = math.max(below, load.number) end
        end
        weighed.undecided.refused = {left = left, below = below}  -- (M.loads_checked)
        apply_buffer_state(slot, weighed)
      else
        apply_buffer_state(slot, left)
      end
      -- an earlier load still being checked: its notice starts again; a
      -- state with no check keeps no notice of the failed one (2a's review)
      if buffer.checking_load then start_check_notice(slot, buffer.checking_load)
      elseif S.lib.record.clock_role(slot) == "notice" then cancel_buffer_recording_timer(slot) end
    end
    if not lost then
      print("buffer " .. slot .. ": cannot load " .. (failed and failed.path or "requested file") .. " (missing, unreadable, empty or damaged)"
        .. (emptied and "; the buffer is now empty" or ""))
      header_flash("buf " .. slot .. " load failed")  -- a failure: on every page (#878)
    end
    buffer_display_changed()
  end
  function buffer_load_failed(value)
    if type(value) ~= "number" or value ~= value or value < 0 or value == math.huge
      or value ~= math.floor(value) then return end
    local slot = math.floor(value % NUM_BUFFERS) + 1
    local load_and_emptied = math.floor(value / NUM_BUFFERS)
    if valid_buffer_slot(slot) then load_refused(slot, math.floor(load_and_emptied / 2), load_and_emptied % 2 == 1) end
  end

  -- (#2090) The engine gate's verdict on the slot's load `number`: its
  -- check showed the load never arrived, and a later change to the slot
  -- means it is not sent again. The engine left the slot as the load found
  -- it, as a refusal that changed nothing does
  function M.load_lost(slot, number)
    if valid_buffer_slot(slot) and type(number) == "number" then load_refused(slot_index(slot), number, false, true) end
  end

  -- Buffer disk persistence: buffers.data remembers, per slot, the loaded file
  -- or the scratch take, so buffer-sourced voices and scenes are not silent
  -- after a restart. It holds only paths; the audio stays in its own files.
  -- It is kept in Strata's data folder, beside scenes.data: the folder is
  -- the scenes' scene_data_dir, read at call time (lib/scenes.lua loads
  -- after this module)
  local function buffer_data_file()
    return S.lib.scenes.scene_data_dir .. "buffers.data"
  end
  -- Set when a buffers file could not be loaded and could not be moved aside
  S.buffer_autosave_blocked = false
  -- Set once load_buffers_from_disk has run to its end in this session: a
  -- start that failed before init's restore leaves it false, and cleanup()
  -- then does not overwrite buffers.data with the empty paths (#72)
  S.buffers_loaded = false
  -- What is known of buffers.data in this session (as S.scene_file, for
  -- SETUP's status rows): load_problem, nil or "unreadable" (the start's
  -- read); write_problem, nil or "not saved" (the last write's); problem,
  -- what SETUP reads, derived and never stored: the write's while one
  -- failed, else the load's (#868: one field held both, and a good write
  -- after a failed one lost the set-aside's row); backup, the name an
  -- unreadable file was kept under (nil: still in place); text, the bytes
  -- last written or found unchanged, which remember compares with, so a
  -- report that changes no path or start costs no file read; save_clock, the
  -- clock of the one pending deferred write (nil when none)
  S.buffer_file = setmetatable({load_problem = nil, write_problem = nil, backup = nil, text = nil, save_clock = nil},
    {__index = function(state, key)
      if key == "problem" then return rawget(state, "write_problem") or rawget(state, "load_problem") end
    end})

  -- What buffers.data holds: per slot the loaded file or scratch take (a
  -- remembered file that was missing on start is kept: it may be on a drive
  -- that is mounted again later), "" for none, the start, and (3.7) a
  -- take's settings, or false
  -- (#2098) A provisional state, which the engine's next length report
  -- decides (a canceled take's kept_state, #311; an undecided slot, #2064),
  -- saves what the settled state it stands for saves: so does a write in
  -- its window, at the script's exit too, a take's settings included.
  -- `state`: the slot itself or the state it keeps (both have the fields
  -- read here, and the kept one is applied as it is: settle_kept_state).
  -- Returns the path, the start and the path whose take settings go along
  local function saved_of(state)
    local undecided = undecided_of(state)
    if undecided then return undecided.saved.path, undecided.saved.start, undecided.saved.path end
    return state.path or state.missing_path or "", state.start or 0, state.path
  end
  local function remembered_buffers()
    local paths, starts, settings = {}, {}, {}
    for slot = 1, NUM_BUFFERS do
      local buffer = S.buffers[slot]
      local own_path
      -- (#2101) a take no report shows reached the engine, stopped
      -- (finishing) or settled from a length, saves what it would leave if
      -- it never did: what it replaced, a load still in flight weighed
      -- against the file before it (one still recording saves as before)
      local unshown = S.lib.record.unshown_take(slot)
      if unshown and unshown == S.lib.record.state(slot) and not buffer.finishing then unshown = nil end
      local stands_for = buffer.kept_state or (unshown and unshown.previous and M.weigh_load_in_flight(slot, unshown.previous)) or buffer
      local before = stands_for ~= buffer and stands_for ~= buffer.kept_state and unshown.number or nil
      -- (#2107) a finishing take whose slot names no file (a late ended
      -- receipt: lib/record.lua's adopt_recording_audio), and (#2143) a
      -- take kept with no length (#1701), save what the slot's last
      -- settled state saves until the take's own length settles it (after
      -- a clear the gate's check showed arrived, the cleared slot, #2107)
      if stands_for == buffer and (buffer.finishing or buffer.settled_empty == "kept take")
        and buffer.path == nil and buffer.missing_path == nil and buffer.last_settled_state then
        stands_for, before = buffer.last_settled_state, buffer.records_sent
      end
      paths[slot], starts[slot], own_path = saved_of(stands_for)
      settings[slot] = S.lib.samples.stored_own(slot, own_path or false, before)
    end
    return {version = BUFFER_DATA_VERSION, paths = paths, starts = starts, settings = settings}
  end

  -- buffers.data's writer (3.9, #906): the side files' one debounced writer
  -- (S.lib.side_files.writer), its clock in S.buffer_file.save_clock and
  -- the text last written in S.buffer_file.text. It may write once the
  -- restore at start has run and unless an unloadable file is still in
  -- place. Each write's outcome sets SETUP's fields: a failure the write's
  -- problem, a write that works clears it, and an unreadable file still in
  -- place (this write replaced it); one set aside keeps its row (#868)
  local function report_buffers_write(written, detail, path)
    local state = S.buffer_file
    if not written then
      state.write_problem = "not saved"
      print("error: buffer paths not saved to " .. path .. " (" .. tostring(detail) .. "); the file is as it was")
      request_redraw()
      return
    end
    if state.write_problem ~= nil or (state.load_problem == "unreadable" and not state.backup) then
      state.write_problem = nil
      if not state.backup then state.load_problem = nil end
      request_redraw()
    end
    S.buffer_autosave_blocked = false
    if detail == "written" then print("buffer paths saved to " .. path) end
  end
  local buffers_writer = S.lib.side_files.writer({name = "buffers", path = buffer_data_file,
    value = remembered_buffers, holder = S.buffer_file, clock_field = "save_clock", text_field = "text",
    save_delay = BUFFER_DATA_SAVE.delay, report = report_buffers_write,
    may_write = function() return S.buffers_loaded and not S.buffer_autosave_blocked end})

  -- Write the paths now: true and "written" or "unchanged", or false and
  -- why (the file is then as it was, whole). As the scenes' save: a checked
  -- .part renamed over buffers.data (S.lib.data_files.write, #301)
  function save_buffers_to_disk()
    return buffers_writer.write()
  end

  -- The slots changed (buffer_display_changed, a bufferState report that
  -- changed something): write buffers.data if what it would hold differs
  -- from what was last written (#327), once the restore at start has run
  -- and unless an unloadable file is still in place. The restore's own
  -- loads write nothing (S.buffers_loaded is false until it ends), nor do
  -- set_start's detents (the reload they schedule does). A failed write is
  -- tried again at the next change and at exit. #566: one write
  -- BUFFER_DATA_SAVE.delay s after the first change of a burst, carrying
  -- the newest state; never inside a poll callback (the writer's save)
  -- (#2104) The slot's own state while nothing about it is provisional:
  -- what an undecided slot keeps when its candidates no longer hold a
  -- settled one (last_settled). (#2112) A load rollback stays past its
  -- loads' settle, for a refusal still to come (#1716), until a load over an
  -- applied one, a clear or a recording: only an applied one shows its guess
  local function note_settled(slot)
    local buffer = S.buffers[slot]
    local rollback = buffer.load_rollback
    if buffer.confirm_since == nil and buffer.checking_load == nil and not buffer.recording
      and not buffer.finishing and buffer.settled_empty ~= "kept take" and buffer.settled_empty ~= "unverified"
      and buffer.kept_state == nil and undecided_of(buffer) == nil
      and not buffer.awaiting_zero and buffer.loads_resolved >= buffer.loads_sent
      and not (rollback and rollback.applied) and S.lib.record.unshown_take(slot) == nil then
      buffer.last_settled_state, buffer.settled_clear = M.shown_state(slot), buffer.clears_sent
    end
  end
  remember = function()
    for slot = 1, NUM_BUFFERS do note_settled(slot) end
    buffers_writer.save()
  end

  local function preserve_unloadable_buffer_file()
    local backup = S.lib.scenes.move_aside_unloadable_file(buffer_data_file(), "buffers")
    if not backup then S.buffer_autosave_blocked = true end
    S.buffer_file.load_problem, S.buffer_file.backup = "unreadable", backup
  end

  -- Reload each remembered path that still exists through load_buffer. A
  -- missing or damaged file loads nothing and never stops init. A slot counts
  -- in buffers_restored once the engine reports audio in it
  -- (buffer_state_changed); a missing file's path is kept for the next save.
  local function restore_buffers_from_file()
    S.buffers_restored = 0
    S.buffer_autosave_blocked = false
    S.buffer_file.load_problem, S.buffer_file.write_problem, S.buffer_file.backup = nil, nil, nil
    -- the file is parsed, never run as Lua (lib/data_files.lua, #464)
    local loaded, problem, detail = S.lib.data_files.read(buffer_data_file())
    if loaded == nil and problem == "missing" then
      print("no saved buffers file found")
      return
    end
    if type(loaded) ~= "table" then
      print("error loading buffers file: " .. tostring(detail))
      preserve_unloadable_buffer_file()
      return
    end
    -- Versions BUFFER_FORMAT_FLOOR to BUFFER_DATA_VERSION load (a start
    -- that is missing is 0); an older one (version 1, 3.2's) is set aside
    -- whole, never converted, and so is a newer one or one with no path list
    local version = loaded.version
    local known = type(version) == "number" and version == math.floor(version)
      and version >= BUFFER_FORMAT_FLOOR and version <= BUFFER_DATA_VERSION
    if not known or type(loaded.paths) ~= "table" then
      if type(version) == "number" and version < BUFFER_FORMAT_FLOOR then
        print("error: buffers file has version " .. version .. ", older than version " .. BUFFER_FORMAT_FLOOR
          .. ", the oldest this version loads: it is set aside, not converted")
      else
        print("error: buffers file has version " .. tostring(version) ..
          " or no path list, expected version " .. BUFFER_FORMAT_FLOOR .. " to " .. BUFFER_DATA_VERSION)
      end
      preserve_unloadable_buffer_file()
      return
    end
    local reloading = 0
    -- 3.7: version 3 keeps a take's settings per slot; the floor, version 2, has none
    local settings = version > BUFFER_FORMAT_FLOOR and type(loaded.settings) == "table" and loaded.settings or {}
    for slot = 1, NUM_BUFFERS do
      local path = loaded.paths[slot]
      local start = type(loaded.starts) == "table" and tonumber(loaded.starts[slot]) or 0
      -- the reader reads inf and nan as numbers (tab.load dropped or refused
      -- them): a start that is not finite is 0
      if not (start > -math.huge and start < math.huge) then start = 0 end
      if is_sound_file_path(path) then
        -- the file may have been deleted or be on an unmounted drive, or a
        -- take was never written
        if util.file_exists(path) then
          -- a file replaced by a shorter one since: the start stays inside it
          local sample_rate, file_seconds = file_length(path)
          if file_seconds then
            start = util.clamp(start, 0, longest_start(file_seconds, sample_rate))
          end
          if path == scratch_take_path(slot) then S.lib.samples.restore_own(slot, settings[slot]) end
          load_buffer(slot, path, start)
          S.buffers[slot].restoring = true
          reloading = reloading + 1
        else
          S.buffers[slot].missing_path = path
          S.buffers[slot].start = (start and start > 0 and start < math.huge) and start or 0  -- kept with the path
          S.buffers[slot].sent_start = S.buffers[slot].start  -- what a failed load puts back
          print("buffer " .. slot .. ": " .. path .. " not found, not restored (kept for the next start)")
        end
      end
    end
    print(reloading .. " buffers reloading from " .. buffer_data_file())
  end

  -- init's restore: from here on the buffer paths are saved (whenever they
  -- change, remember, and by cleanup())
  function load_buffers_from_disk()
    restore_buffers_from_file()
    S.buffers_loaded = true
  end

  -- init's start steps: the polls (valid seconds per buffer slot, failed
  -- loads and save results, from the engine), and later, after the scenes, which may
  -- use them, the restore. A start that fails before the restore leaves
  -- S.buffers_loaded false, so cleanup() does not save (#72)
  S.register_start(S.constants.START_ORDER.buffer_polls, function()
    S.buffer_polls.state = poll.set("bufferState", function(value)
      buffer_state_changed(value)
      M.note_confirmations()
    end)
    if S.buffer_polls.state then
      S.buffer_polls.state:start()
    else
      print("bufferState poll not found")
    end
    S.buffer_polls.load_failed = poll.set("bufferLoadFailed", buffer_load_failed)
    if S.buffer_polls.load_failed then
      S.buffer_polls.load_failed:start()
    else
      print("bufferLoadFailed poll not found")
    end
    S.buffer_polls.save_result = poll.set("bufferSaveResult", buffer_save_result)
    if S.buffer_polls.save_result then
      S.buffer_polls.save_result:start()
    else
      print("bufferSaveResult poll not found")
    end
    receipt.last_bind = util.time()
    bind_save_receipt()
    S.buffer_polls.take_write_failed = poll.set("takeWriteFailed", take_write_failed)
    if S.buffer_polls.take_write_failed then
      S.buffer_polls.take_write_failed:start()
    else
      print("takeWriteFailed poll not found")
    end
  end)
  S.register_start(S.constants.START_ORDER.buffers_load, function()
    -- Reload the buffers remembered on exit (after the scenes, which may use them)
    load_buffers_from_disk()
    -- a file that cannot be read is named on the hint row, as the scenes'
    -- (one text for both: this flash replaces theirs; beside a scenes file
    -- of an older Strata it says "not loaded", true of both files)
    if S.buffer_file.load_problem == "unreadable" then
      local scenes_problem = S.scene_file.problem
      local text = (scenes_problem == "unreadable" and "data files unreadable (SETUP)")
        or (scenes_problem == "older" and "data files not loaded (SETUP)") or "buffers unreadable (SETUP)"
      S.lib.ui_flash.start("hints", text, S.lib.scenes.SCENE_LOAD.start_flash_seconds)
    end
  end)

  -- cleanup()'s steps: remember each buffer's file or scratch take for the
  -- next start (unless the paths were never loaded in this session, a failed
  -- start, or the save would overwrite a buffers file that failed to load
  -- and could not be moved aside), and later stop the polls and the
  -- recording timers (the engine finishes or frees any recording itself)
  S.register_cleanup(S.constants.CLEANUP_ORDER.buffer_paths_save, function()
    if not S.buffers_loaded then
      print("buffer paths not auto-saved: they were not loaded from " .. buffer_data_file() .. " in this session")
    elseif S.buffer_autosave_blocked then
      print("buffer paths not auto-saved: " .. buffer_data_file() .. " could not be loaded")
    end
    -- the timed write canceled, and the paths written while they may be
    buffers_writer.save_now()
  end)
  S.register_cleanup(S.constants.CLEANUP_ORDER.buffer_start_reload, function()
    -- a canceled reload's untried start goes back to what plays (after the save above)
    for slot = 1, NUM_BUFFERS do
      cancel_start_reload(slot, true)
      S.buffers[slot].start = S.buffers[slot].sent_start
    end
  end)
  S.register_cleanup(S.constants.CLEANUP_ORDER.buffer_polls, function()
    receipt.retired = true
    if S.buffer_polls.state then S.buffer_polls.state:stop() end
    if S.buffer_polls.load_failed then S.buffer_polls.load_failed:stop() end
    if S.buffer_polls.save_result then
      S.buffer_polls.save_result.callback = nil
      S.buffer_polls.save_result:stop()
    end
    S.lib.clocks.cancel(receipt.clock)
    receipt.clock = nil
    for slot, buffer in ipairs(S.buffers) do
      for _, save in ipairs(buffer.pending_saves) do
        print("buffer " .. slot .. " save unconfirmed at cleanup: " .. save.path)
      end
      buffer.pending_saves = {}
    end
    if receipt.file then receipt.file:close(); receipt.file = nil end
    remove_receipt_name()
    if S.buffer_polls.take_write_failed then S.buffer_polls.take_write_failed:stop() end
    S.lib.record.stop_all()
  end)

  -- A slot finishes only a recording, and only a replace take's (3.9,
  -- #903); records only with a take; keeps a canceled take's state only
  -- once it no longer records, checks a load only while it awaits the
  -- engine's report, never settles empty while loaded, remembers a
  -- missing file only as a path (no file held, not loaded), restores only
  -- a load that awaits the engine, names a path with an unsaved take only
  -- while it records (a dub over a file keeps the file's until it ends),
  -- runs a check's notice only while it checks a load, and shows a start other than the last
  -- sent one only while a start reload is pending
  S.register_invariant("buffer slots", function()
    for slot = 1, NUM_BUFFERS do
      local buffer = S.buffers[slot]
      local take = S.lib.record.state(slot)
      if buffer.finishing and not buffer.recording then
        return "slot " .. slot .. " is finishing but not recording"
      end
      if buffer.finishing and take and take.kind ~= "take" then
        return "slot " .. slot .. " is finishing a take that is not a replace take (" .. tostring(take.kind) .. ")"
      end
      if buffer.recording and take == nil then
        return "slot " .. slot .. " records with no take"
      end
      if buffer.missing_path ~= nil and (buffer.path ~= nil or buffer.loaded) then
        return "slot " .. slot .. " remembers the missing " .. tostring(buffer.missing_path) .. " but holds "
          .. tostring(buffer.path) .. " (loaded " .. tostring(buffer.loaded) .. ")"
      end
      if buffer.restoring and buffer.confirm_since == nil then
        return "slot " .. slot .. " is restoring but awaits no report (confirm_since nil)"
      end
      if buffer.take_unsaved and buffer.path ~= nil and not buffer.recording then
        return "slot " .. slot .. " has an unsaved take but names the path " .. tostring(buffer.path)
      end
      if S.lib.record.clock_role(slot) == "notice" and buffer.checking_from == nil then
        return "slot " .. slot .. " runs a check's notice clock but checks no load"
      end
      if buffer.kept_state ~= nil and buffer.recording then
        return "slot " .. slot .. " records but keeps a canceled take's state"
      end
      if buffer.checking_from ~= nil and buffer.confirm_since == nil then
        return "slot " .. slot .. " is checking a load but awaits no report (confirm_since nil)"
      end
      if buffer.awaiting_zero and buffer.confirm_since == nil then
        return "slot " .. slot .. " awaits a load's 0 s but no load awaits the engine (confirm_since nil)"
      end
      if buffer.settled_empty and buffer.loaded then
        return "slot " .. slot .. " is loaded but settled empty (" .. tostring(buffer.settled_empty) .. ")"
      end
      -- a take is named for its own slot, on a whole-numbered scratch path (a
      -- float slot from a poll value names it "take 3.0", #300); a loaded
      -- file whose name starts with "take " is not a take
      if type(buffer.name) == "string" and buffer.name:match("^take [%d.]+$") and buffer.name ~= "take " .. slot then
        return "slot " .. slot .. " is named " .. buffer.name
      end
      if type(buffer.path) == "string" and buffer.path:sub(1, #buffer_scratch_dir) == buffer_scratch_dir
        and buffer.path:match("/buf[^/]*%.wav$") and not buffer.path:match("/buf%d+%.wav$") then
        return "slot " .. slot .. " has the scratch path " .. buffer.path
      end
      if not start_reload_clocks[slot] and buffer.start ~= buffer.sent_start then
        return "slot " .. slot .. " shows start " .. tostring(buffer.start) .. " but the load last sent was at "
          .. tostring(buffer.sent_start) .. " with no start reload pending"
      end
    end
  end)

  -- What the slot holds, derived from its fields and its take
  -- (S.lib.record.state), the first case that applies: "finishing" (whatever
  -- the take's phase: an armed replace take stopped with K3 finishes too),
  -- "armed", "loop" / "dub" / "recording" (a playable take that loops, one that does
  -- not, a replace take), "loading" (a load the engine has not confirmed,
  -- checking or not), "loaded", "unsettled" (a named load that reported no
  -- length yet; a later report adopts it), "missing" (a remembered file not
  -- found on start), "empty". nil for a slot out of range. The fill, the
  -- BUFFER page and the grid read it, through is_free
  function M.status(slot)
    slot = slot_index(slot)
    if not slot then return nil end
    local buffer = S.buffers[slot]
    local take = S.lib.record.state(slot)
    if buffer.finishing then return "finishing" end
    if take and take.phase == "armed" then return "armed" end
    if buffer.recording then
      if take and take.kind == "playable" then return take.loop and "loop" or "dub" end
      return "recording"
    end
    if buffer.confirm_since ~= nil then return "loading" end
    if unconfirmed_take(slot) then return "unsettled" end
    if buffer.loaded then return "loaded" end
    -- The file was refused; the server may have finished the interrupted
    -- replacement. Its numbered cancellation is what releases the slot.
    if buffer.load_rollback and buffer.load_rollback.applied then return "unsettled" end
    if buffer.kept_state and buffer.arm_loads and buffer.arm_loads.loads.take then return "unsettled" end
    if buffer.settled_empty and buffer.settled_empty ~= "take" then return "unsettled" end
    if buffer.missing_path then return "missing" end
    return "empty"
  end

  -- A slot nothing holds or awaits: "empty", or "missing" (its remembered
  -- file is only a path); false for a slot out of range
  function M.is_free(slot)
    local status = M.status(slot)
    return status == "empty" or status == "missing"
  end

  -- (#2105) What BUFFER's row shows of the slot: whether it names what the
  -- slot holds (a file or a settled take has a path, and a dub into an
  -- empty slot is a named take once it holds audio, before its path comes
  -- at "ended", #400; never its name, #436) and whether it is lit as
  -- holding audio (loaded or recording). An unconfirmed take is neither,
  -- as an undecided slot. false, false for a slot out of range
  function M.row(slot)
    slot = slot_index(slot)
    if not slot or unconfirmed_take(slot) then return false, false end
    local buffer = S.buffers[slot]
    return buffer.path ~= nil or buffer.loaded == true, buffer.loaded == true or buffer.recording == true
  end

  -- Whether a save of the slot awaits the engine's bufferSaveResult report
  -- (a tracked save, pending_saves; #905): BUFFER's row shows saving until
  -- it settles by poll or replay. An invalid slot has no pending save.
  function M.saving(slot)
    slot = slot_index(slot)
    return slot ~= nil and #S.buffers[slot].pending_saves > 0
  end

  -- The hint row's flash for a save of the slot sent (`loop`: its loop
  -- region): BUFFER's ALT+K3 raises it, and the save's failure ends it
  -- only while it still shows (#878)
  function M.saving_flash_text(slot, loop)
    return "saving buf " .. slot .. (loop and " loop" or "")
  end

  -- The remembered file of a "missing" slot (its path, found missing on
  -- start and kept for the next one), else nil: BUFFER's row names it (#877)
  function M.missing_file(slot)
    if M.status(slot) ~= "missing" then return nil end
    return S.buffers[slot_index(slot)].missing_path
  end

  M.valid_buffer_slot = valid_buffer_slot
  M.slot_index = slot_index
  M.buffer_state_changed = buffer_state_changed
  M.BUFFER_SETTLE = BUFFER_SETTLE
  M.display_changed = buffer_display_changed
  -- (3.7) lib/samples.lua: a take's settings changed, for buffers.data
  function M.remember() remember() end
  -- A recordBuffer was just sent for the slot (lib/record.lua's record_buffer
  -- calls it, before it sets buffer.recording, so it says the take's kind):
  -- the pending start reload is canceled either way. A replace take
  -- (`playable` false or nil) is at the server rate and has no file, so the
  -- start is 0 and the file's rate and length are forgotten; a playable
  -- recording keeps the slot's audio, so it keeps all three until it ends
  -- (lib/record.lua's "ended" report) or is canceled (it keeps them).
  function M.recording_started(slot, playable, delayed_take, last_load)
    slot = slot_index(slot)
    if not slot then return end
    cancel_start_reload(slot)
    local buffer = S.buffers[slot]
    buffer.arm_loads = nil
    local loads = buffer.load_rollback
    -- (#2064) an undecided slot has no load in flight (any load ends it):
    -- the take keeps the state it replaced, candidates and all, to give back
    if delayed_take and loads and not loads.arm and not loads.applied and loads.first <= last_load
      and not undecided_of(buffer) then
      local take = delayed_take
      -- A short file may already have been refused at the engine when the
      -- new command is sent. Its optimistic selection is no proof of audio.
      local latest = buffer.pending_loads[#buffer.pending_loads]
      -- A still-checked suffix is superseded. Only the earlier files can
      -- own the slot; their refusals can have been delayed independently.
      local first = last_load + 1
      for i = #loads.rejected, 1, -1 do
        local span = loads.rejected[i]
        if span[1] > last_load then table.remove(loads.rejected, i)
        else
          span[2] = math.min(span[2], last_load)
          if span[2] == last_load then first = span[1] end
        end
      end
      local arm = {loads = loads, take = take, file_number = last_load, last_load = last_load}
      if latest and latest.number == last_load and latest.zero and buffer.load_reported_audio
        and take.previous.loaded and take.previous.path == latest.path and not take.previous.confirm_since then
        loads.file = {number = latest.number, state = take.previous, seconds = buffer.seconds}
      end
      local returned, file = owner_before_refusals(loads, first)
      if returned and not returned.take then
        take.previous = returned.previous
      elseif file then
        take.previous, arm.file_number = file.state, file.number
        arm.known = true
      else
        if not buffer.checking_load and buffer.load_reported_audio and take.previous.sample_rate then
          arm.reported_file = take.previous
        end
        -- (#2100) the owner is not known: a load still in flight leaves its
        -- candidates (weigh_load_in_flight), else the slot says it is not known
        -- (#2149) or it weighs what each unresolved load left: the newest
        -- not refused (first - 1) holds the slot once a check agrees, and
        -- buffers.data keeps the last settled state meanwhile, never ""
        local shown = take.previous
        take.previous = M.weigh_load_in_flight(slot, shown)
        if take.previous.undecided == nil then
          local states = unresolved_states(buffer, last_load)
          add_state(states, shown)
          take.previous = undecided_state(buffer, states, last_settled(states, buffer),
            state_after(buffer, first - 1, last_load, shown))
          take.previous.undecided.weighed, take.previous.undecided.load = true, shown
          take.previous.undecided.last_before = state_after(buffer, first - 2, last_load, shown)
        end
      end
      arm.complete = returned ~= nil
      if loads.take and not arm.known then
        -- The old take can still own the RAM. The superseded file's
        -- optimistic selection must not be written while this arm waits.
        apply_buffer_state(slot, empty_buffer_state(false))
      end
      if not returned or returned.take then buffer.arm_loads = arm end
    end
    buffer.load_rollback = nil
    buffer.settings_take_number = nil
    buffer.take_unsaved = false  -- the new take's own scratch file is to come
    buffer.awaiting_zero = false
    if not playable then
      buffer.start, buffer.sent_start, buffer.sample_rate, buffer.file_seconds = 0, 0, nil, nil
    else
      buffer.start = buffer.sent_start  -- the reload that would have made a new start true is canceled
    end
  end

  -- Set the slot's file start (seconds into it), clamped to what the file
  -- leaves after a slot's length, and reload the file there once
  -- FILES.restart_seconds pass without another call (one clock per slot,
  -- canceled by the next call, a load, a clear, a recording and cleanup).
  -- Does nothing for a slot with no file length (a take, a clear, a file that
  -- did not open) and while the slot records.
  function M.set_start(slot, seconds)
    slot = slot_index(slot)
    if not slot or type(seconds) ~= "number" or seconds ~= seconds then return end
    local buffer = S.buffers[slot]
    if S.lib.record.state(slot) ~= nil or not buffer.file_seconds or not buffer.path then return end
    local longest = longest_start(buffer.file_seconds, buffer.sample_rate)
    if longest <= 0 then return end  -- the file fits the slot: nothing to move
    local clamped = util.clamp(seconds, 0, longest)
    if clamped == buffer.start and not start_reload_clocks[slot] then return end
    buffer.start = clamped
    cancel_start_reload(slot)
    local handle = S.lib.clocks.run(function(handle)
      if not handle.sleep(S.constants.FILES.restart_seconds) then return end
      -- forgotten before load_buffer, which ends the slot's reload
      start_reload_handles[slot], start_reload_clocks[slot] = nil, nil
      if S.buffers[slot].path then load_buffer(slot, S.buffers[slot].path, S.buffers[slot].start) end
    end)
    start_reload_handles[slot], start_reload_clocks[slot] = handle, handle.id
    request_redraw()
  end
  return M
end
