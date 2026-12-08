-- lib/slices.lua
-- Slices (3.7, design §3.1-§3.6; decisions 1, 2, 5, 8, 11), S.lib.slices:
-- a slot's slices, an ascending list of at most SLICES.max markers (frames,
-- the first 0) kept in the file's settings (S.lib.samples: markers, frames,
-- rate, edited), made from equal parts or from the candidates of the
-- transients pass (engine.analyzeBuffer, the bufferOnsets poll, the slot's
-- buf<n>.onsets file in the settings folder, read by a clock, never in the
-- poll's callback) and edited by hand (add, delete, nudge). The voice
-- param v<i>_slices (off, one, overlap; a registered record whose sync
-- sends the own note's region) and the one way a slice plays: play, which
-- gives S.lib.notes a note with the slice's region. A bind or unbind of a
-- slot (S.lib.samples.on_bind) drops its candidates and, at the next LFO
-- step (a listener never sends), ends the regions of the voices that read
-- it and analyzes a transients slot whose take or overdub ended. Sliced
-- Stretch (#1768): prepare_stretch sends engine.prepareStretch for an
-- eligible voice (the playable markers, frames, scan, size and density)
-- or withdraws it with frames 0; S.lib.scan's settle, the option's action,
-- marker edits, play_region and the "sliced Stretch" engine resend call
-- it. Start step slices_poll, cleanup step slices_poll. See
-- docs/notes/lua/slices.md.

return function(S)
  local M = {}
  local NUM_VOICES = S.constants.NUM_VOICES
  local NUM_BUFFERS = S.constants.NUM_BUFFERS

  -- The tunables (design §1): the most markers a slot holds, the shortest
  -- slice (s), the first slice's MIDI note, a grid bank's slices, the
  -- voice option's names and the onsets file's first line; the builder's:
  -- the option param's key and VOICE section, the options' and the file
  -- modes' indices (S.lib.samples' modes), the sensitivity's top, the
  -- file's length tolerance (s, as the peaks'), the poll's name and the
  -- rate used while a slot's is unknown
  local SLICES = {max = 64, min_seconds = 0.01, first_note = 36, bank_size = 16,
    options = {"off", "one", "overlap"}, magic = "strata-onsets 1",
    key = "slices", section = "synth", off = 1, one = 2, overlap = 3, equal = 2, transients = 3,
    sensitivity_max = 100, threshold_margin = 1e-9, length_tolerance = 0.01, poll = "bufferOnsets",
    default_rate = S.constants.NORNS_SAMPLE_RATE,
    -- s after which an awaited pass no longer blocks a new one (#872): a
    -- 300 s slot's pass reports in 0.6-0.7 s on a desktop, most of it the
    -- server's write of 115 MB of temporary float files
    -- (docs/notes/engine/onsets.md), so 30 s leaves a Pi's slower card
    -- about 45 times that; past it the report is taken as lost
    analysis_timeout_seconds = 30}
  M.SLICES = SLICES

  local function finite(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
  end
  local function whole_in(value, low, high)
    return finite(value) and value % 1 == 0 and value >= low and value <= high
  end
  local function valid_slot(slot) return S.lib.buffers.valid_buffer_slot(slot) end
  local function valid_voice(voice) return whole_in(voice, 1, NUM_VOICES) end

  local function copy_list(list)
    if not list then return nil end
    local copy = {}
    for index, value in ipairs(list) do copy[index] = value end
    return copy
  end

  -- Per slot: the analyses sent (counted from 1, as the engine counts
  -- them), the one awaited (its number, nil when none), the slot's
  -- generation (raised at every bind and unbind) and the one an analysis
  -- was sent in, the candidates held, the reports waiting for the read
  -- clock, and the recordings sent at the slot's last bind
  local analyses, awaited, generations, analysis_generations = {}, {}, {}, {}
  -- per slot: util.time() at the newest analysis's send (#872's timeout)
  local analysis_sent_at = {}
  local candidates, due_reads, records_seen = {}, {}, {}
  for slot = 1, NUM_BUFFERS do analyses[slot], generations[slot] = 0, 0 end
  local reader = {clock = nil, poll = nil}
  -- the binds the next LFO step acts on: per slot, true, and whether to analyze
  local due_binds = {}
  local pending_equal = {}  -- explicit cuts awaiting waveform metadata

  local function settings(slot)
    return valid_slot(slot) and S.lib.samples.settings(slot) or nil
  end

  -- The slot's frames and rate: its peaks file's (S.lib.waveforms), else
  -- the record's when they still give the slot's length; nil when unknown
  local function slot_frames(slot, record)
    local frames, rate = S.lib.waveforms.frames(slot), S.lib.waveforms.rate(slot)
    if frames and rate then return frames, rate end
    record = record or settings(slot)
    if record and record.frames and record.rate
        and math.abs(record.frames / record.rate - S.buffers[slot].seconds) <= SLICES.length_tolerance then
      return record.frames, record.rate
    end
    return nil
  end

  -- The markers that lie inside the slot's frames (a shorter slot drops
  -- the rest), and the frames; nil when the slot has none
  local function usable(slot)
    local record = settings(slot)
    if not record or not record.markers then return nil end
    local frames = slot_frames(slot, record)
    if not frames then return nil end
    local list = {}
    for _, frame in ipairs(record.markers) do
      if frame < frames then list[#list + 1] = frame end
    end
    return list, frames
  end

  M.playable_markers = usable

  -- Regular forward grains, anchored at the slice's first frame. The
  -- engine checks each reader's own bufRate, generation and exact region.
  -- An own note's pitch change leaves other held readers at their own rates.
  local stretch_controls = {buf_pos = 0, grain_pitch = 1, grain_spread = 0,
    grain_mode = 1, grain_cloud = 1, grain_prob = 100,
    size_jitter = 0, pitch_jitter = 0, reverse = 0, intervals = 1, arp = 1, quantize = 0}
  -- The engine values sliced Stretch copies (#1892; slices_test compares
  -- each with the engine source): the window bank's shapes and skews and
  -- its centered Hann (StrataGrainDefs.sc's windowShapes, windowSkews,
  -- windowHannShape; the skew middle is (skews - 1) div 2), the density
  -- prepareStretch keeps (1-200 Hz, its clip: a reader outside never
  -- matches the request), and the scatter destinations that refuse a table,
  -- pitch, position and size (stretchScatterChanged's bitAnd(7))
  -- The causes a refusal names (#1901), in prepare's order: no peaks file frames, no file or
  -- clock tempo, a scan Stretch cannot take (not one shot, not forward),
  -- a freeze, a scan hold or scrub, a grain control off its value, the
  -- window, any modulation of an input, the density; then the voice's own
  -- buffer rate off 1, which keeps the request (prepare's comment)
  local STRETCH = {window_shapes = 8, window_skews = 15, hann_shape = 4,
    density_min = 1, density_max = 200, scatter_destinations = 7,
    causes = {"peaks", "tempo", "scan", "frozen", "held", "grain", "window", "mod", "density", "rate"}}
  STRETCH.skew_middle = math.floor((STRETCH.window_skews - 1) / 2)
  M.STRETCH = STRETCH
  local prepared, last_slot, repair = {}, {}, {}
  local stretch_inputs, expected_values = {}, {}
  local fast_keys = {"grain_pitch", "buf_pos", "grain_size"}
  for voice = 1, NUM_VOICES do
    local prefix = "v" .. voice .. "_"
    for key, expected in pairs(stretch_controls) do
      stretch_inputs[prefix .. key] = voice
      expected_values[prefix .. key] = expected
    end
    for _, key in ipairs({"grain_shape", "grain_skew", "grain_size", "grain_density", "buf_scan"}) do
      stretch_inputs[prefix .. key] = voice
    end
  end

  -- Whether id (a destination, as resolved) moves one of the voice's
  -- Stretch inputs or the master density
  local function moves_input(id, voice)
    return id == "master_density" or stretch_inputs[id] == voice
  end

  -- Whether macro id (macro_<m>) targets one of the voice's Stretch inputs
  -- or the master density (a v<i>_main row through main_param_id, as the
  -- macro's apply resolves it)
  local function macro_moves_input(id, voice)
    local m = type(id) == "string" and tonumber(id:match("^macro_(%d+)$"))
    for _, row in ipairs(m and S.lib.macros.targets(m) or {}) do
      local main_voice = row.id:match("^v(%d+)_main$")
      if moves_input(main_voice and main_param_id(tonumber(main_voice)) or row.id, voice) then return true end
    end
    return false
  end

  -- #1895: a scene fade or the morph moving a macro (both set it silently,
  -- and write its targets' own values step by step). Per macro, its value
  -- at the last look while neither ran; while one runs, a macro whose
  -- value has left that one is being moved, until the fade ends or the
  -- morph rests. A macro that only stands at a value never counts. The
  -- look is also taken at every LFO step (look_at_macros, read only, from
  -- the module's step hook), not only when a voice's prepare reaches the
  -- macros: a macro set while every voice stopped earlier (frozen, held)
  -- stands at its own value when a fade begins; and as a fade or the morph
  -- begins (M.look_before_move, #2070), so a value set by hand since the
  -- last step stands too. Only a macro with a row on
  -- some voice's Stretch input or the master density can count, so only
  -- those are read
  local macro_still = {}
  local function macros_moving() return S.scene_transition_active or S.morph_clock end
  local function macro_moving(m)
    local value = params:get("macro_" .. m)
    if not macros_moving() or macro_still[m] == nil then
      macro_still[m] = value
      return false
    end
    return value ~= macro_still[m]
  end
  -- #1935: a scene fade or the morph moving one of the voice's request
  -- inputs itself (the size, the density, the master density, the scan),
  -- no macro involved, is modulation while it moves, as #1895's macro is.
  -- Per voice, their stored values at the last look while neither ran
  -- (taken at every LFO step, and in each prepare that reaches them);
  -- while one runs, values that have left those are moving, until the
  -- fade ends (S.scene_transition_active cleared: its landing, a recall
  -- over it, a cancel) or the morph rests (S.morph_clock cleared), so the
  -- voice is withdrawn at most once and prepared once at the settled
  -- values by the next settle. #2129: the stored values are the ones a
  -- fade's step and the morph write (S.lib.scenes.set_value), never the
  -- values as sent: those also move with the tempo follow's factor on the
  -- scan and a step's base override, which a fade or the morph never
  -- sets, so such a change during one is taken as it is with neither
  -- running (one preparation). And the other way round: a base override
  -- held while a fade or the morph moves the stored value keeps the value
  -- as sent still, so an input counts only when its base as sent
  -- (engine_base_value: the override, else the stored value; the factor
  -- and the offsets left out, the factor being #2129's tempo and the
  -- offsets modulated's) has moved with its stored value
  local input_ids, still_stored, still_base, looked = {}, {}, {}, {}
  for voice = 1, NUM_VOICES do
    local prefix = "v" .. voice .. "_"
    input_ids[voice] = {prefix .. "grain_size", prefix .. "grain_density", "master_density", prefix .. "buf_scan"}
    still_stored[voice], still_base[voice] = {}, {}
  end
  local function voice_inputs(prefix)
    return engine_param_value(prefix .. "grain_size"),
      engine_param_value(prefix .. "grain_density") * engine_param_value("master_density")
  end
  local function look_at_inputs(voice)
    for n, id in ipairs(input_ids[voice]) do
      still_stored[voice][n], still_base[voice][n] = params:get(id), S.lib.engine_sync.engine_base_value(id)
    end
    looked[voice] = true
  end
  local function inputs_moving(voice)
    if not macros_moving() or not looked[voice] then
      look_at_inputs(voice)
      return false
    end
    for n, id in ipairs(input_ids[voice]) do
      if params:get(id) ~= still_stored[voice][n]
        and S.lib.engine_sync.engine_base_value(id) ~= still_base[voice][n] then return true end
    end
    return false
  end
  local function look_at_macros()
    if macros_moving() then return end
    for voice = 1, NUM_VOICES do look_at_inputs(voice) end
    for m = 1, S.constants.NUM_MACROS do
      for _, row in ipairs(S.lib.macros.targets(m) or {}) do
        local main_voice = row.id:match("^v(%d+)_main$")
        local id = main_voice and main_param_id(tonumber(main_voice)) or row.id
        if id == "master_density" or stretch_inputs[id] then
          macro_still[m] = params:get("macro_" .. m)
          break
        end
      end
    end
  end

  local function modulated(voice, prefix)
    for slot = 1, S.constants.NUM_MOD_SLOTS do
      if engine_param_value(prefix .. "mod_source_" .. slot) > 0
        and engine_param_value(prefix .. "mod_freq_amt_" .. slot) ~= 0 then return true end
    end
    for _, key in ipairs(fast_keys) do
      if S.lib.matrix.offset(prefix .. key) ~= 0 then return true end
    end
    for route = 1, S.constants.MATRIX_SLOTS do
      if moves_input(S.lib.matrix.playing(route), voice) then return true end
    end
    for n = 1, S.constants.NUM_LFOS do
      local place = S.lib.lfos.place(n)
      if place == "engine" or place == "matrix" then
        if moves_input(S.lib.lfos.destination(n).resolve(), voice) then return true end
      elseif place == "direct" then
        -- an LFO on a macro moves its targets' engine values for as long
        -- as it plays, crossing 0 twice a cycle (#1895)
        if macro_moves_input(S.lib.lfos.destination(n).resolve(), voice) then return true end
      end
    end
    for m = 1, S.constants.NUM_MACROS do
      if macro_moving(m) and macro_moves_input("macro_" .. m, voice) then return true end
    end
    return S.lib.scatter.affects(voice, STRETCH.scatter_destinations)
  end

  local function has_step_slice(voice)
    for step, attrs in pairs(S.pattern_steps[voice]) do
      if attrs.slice and S.patterns[voice][step] > 0 and step <= params:get("v" .. voice .. "_seq_length") then
        return true
      end
    end
    return false
  end

  -- Whether the voice is prepared, false with the cause of a refusal (a
  -- STRETCH.causes word) for a sliced voice whose follow is stretch, false
  -- alone for any other (#1901: VOICE's follow row shows the cause). A
  -- prepared voice whose own buffer rate (as sent: a step's override
  -- counts) is not 1 returns true and "rate": the engine binds no reader at
  -- another bufRate, so its own note and every note started at that rate
  -- play plain, but a live extra note keeps the bufRate it started with (a
  -- per-note control), so one started at rate 1 before the change stays
  -- bound, and the request stays rather than clear its maps mid-note
  local function own_rate_cause(prefix)
    if engine_param_value(prefix .. "buf_rate") ~= 1 then return "rate" end
    return nil
  end

  local function prepare(voice, force)
    if not S.lib.scan.follows_stretch(voice) then return false end
    -- With the option off only a step plays a slice, and every step whose
    -- slice reaches play_region is one has_step_slice finds (#1893)
    if S.voices[voice].values.slices == SLICES.off and not has_step_slice(voice) then return false end
    local slot = voice_buffer_slot(voice)
    if S.lib.buffers.status(slot) ~= "loaded" then return false end
    local record = settings(slot)
    -- Only the peaks file's frames are the engine's bufferFrames exactly
    -- (written in the action that sets them); the record's pass the length
    -- check up to 480 frames away, and the engine ignores other frames.
    -- Without them (not read yet, or never written) the row says "peaks"
    if not (record and record.markers and #record.markers > 0) then return false end
    local frames = S.lib.waveforms.frames(slot)
    if not frames then return false, "peaks" end
    local scan = S.lib.scan.stretch_scan(voice)
    if not scan then return false, S.lib.scan.following(voice) and "scan" or "tempo" end
    if S.lib.freeze.is_frozen(voice) then return false, "frozen" end
    if S.lib.positions.scan_held(voice) or S.lib.positions.scrub_rate(voice) ~= 0 then return false, "held" end
    local prefix = "v" .. voice .. "_"
    for key, expected in pairs(stretch_controls) do
      if engine_param_value(prefix .. key) ~= expected then return false, "grain" end
    end
    -- The engine rounds to its window bank (STRETCH). Its centered Hann
    -- includes the shipped shape 0.57 and the fixture's 0.50.
    local shape = math.floor(engine_param_value(prefix .. "grain_shape") * (STRETCH.window_shapes - 1) + 0.5)
    local skew = math.floor((engine_param_value(prefix .. "grain_skew") + 1) * STRETCH.skew_middle + 0.5)
    if shape ~= STRETCH.hann_shape or skew ~= STRETCH.skew_middle then return false, "window" end
    if modulated(voice, prefix) then return false, "mod" end
    if inputs_moving(voice) then return false, "mod" end
    local size, density = voice_inputs(prefix)
    if density < STRETCH.density_min or density > STRETCH.density_max then return false, "density" end
    local old = prepared[voice]
    local same = not force and old and old.slot == slot and old.generation == generations[slot]
      and old.frames == frames and old.scan == scan and old.size == size and old.density == density
    if same and old.markers == record.markers then return true, own_rate_cause(prefix) end
    local markers = usable(slot)
    -- one slice is the whole slot, a region the engine binds too (#1894)
    if not markers or #markers == 0 then return false end
    for n, frame in ipairs(markers) do markers[n] = string.format("%d", frame) end
    local csv = table.concat(markers, ",")
    if same and old.csv == csv then
      old.markers = record.markers
      return true, own_rate_cause(prefix)
    end
    -- The engine ignores a request it cannot use and keeps the older one
    -- (#1784): a voice on another slot, or other audio, withdraws it first
    if old and (old.slot ~= slot or old.generation ~= generations[slot]) then
      engine.prepareStretch(voice - 1, old.slot - 1, 0, 0, 0, 0, "")
    end
    engine.prepareStretch(voice - 1, slot - 1, frames, scan, size, density, csv)
    last_slot[voice] = slot
    prepared[voice] = {slot = slot, generation = generations[slot], frames = frames,
      markers = record.markers, csv = csv, scan = scan, size = size, density = density}
    return true, own_rate_cause(prefix)
  end

  -- Per voice: what stretch_state returns, kept where prepare_stretch
  -- decides it; a change asks for a redraw (VOICE's follow row shows it)
  local states, causes = {}, {}
  local function keep_state(voice, state, cause)
    if states[voice] == state and causes[voice] == cause then return end
    states[voice], causes[voice] = state, cause
    request_redraw()
  end

  -- "prepared", or "refused" and its cause (a STRETCH.causes word: the
  -- voice's own note gets no Stretch; at "rate" the request stays), for a
  -- sliced voice whose follow is stretch, as the last prepare_stretch
  -- found it; nil for any other voice
  function M.stretch_state(voice)
    if not valid_voice(voice) then return nil end
    return states[voice], causes[voice]
  end

  function M.prepare_stretch(voice)
    if not valid_voice(voice) then return end
    local force = repair[voice]
    repair[voice] = nil
    local ok, cause = prepare(voice, force)
    keep_state(voice, (cause and "refused") or (ok and "prepared") or nil, cause)
    if ok then return end
    if prepared[voice] or (force and last_slot[voice]) then
      engine.prepareStretch(voice - 1, last_slot[voice] - 1, 0, 0, 0, 0, "")
      prepared[voice] = nil
    end
  end

  S.register_engine_resend({name = "sliced Stretch", voice = true, fn = function(voice)
    -- resend_voice sends the source after these hooks. Its slices sync can
    -- safely warm the replacement once that selection is on the wire.
    repair[voice] = true
  end})

  -- #2070: the standing look, taken by a fade's start (recall_scene) and
  -- the morph's clock start just before either runs, so a value set by
  -- hand since the last LFO step stands, as the fade or the morph finds it
  function M.look_before_move() look_at_macros() end

  function M.stretch_value_changed(id)
    local voice = stretch_inputs[id]
    if voice and prepared[voice] and expected_values[id] ~= nil and engine_param_value(id) ~= expected_values[id] then
      M.prepare_stretch(voice)
    end
  end

  -- How many slices the slot has (0: none)
  function M.count(slot)
    local list = usable(slot)
    return list and #list or 0
  end

  -- A copy of the slot's markers, or nil
  function M.markers(slot)
    local record = settings(slot)
    return record and copy_list(record.markers) or nil
  end

  -- Slice n's {start, length}, fractions of the slot's valid region, or nil
  function M.region(slot, n)
    local list, frames = usable(slot)
    if not list or not whole_in(n, 1, #list) then return nil end
    local start = list[n]
    local finish = list[n + 1] or frames
    return {start / frames, (finish - start) / frames}
  end

  -- Slots bound to the same file and offset share a settings record.
  local function markers_changed(record)
    for voice = 1, NUM_VOICES do
      if settings(voice_buffer_slot(voice)) == record then S.lib.scan.sync_stretch(voice) end
    end
  end

  -- Set the slot's markers: sorted, the 0 kept, none past the frames or
  -- within min_seconds of the one before, at most max; the frames and rate
  -- they were made on and the edited mark are kept with them. false when
  -- the slot has no settings or its frames are unknown
  local function set_markers(slot, markers, edited, minimum_count)
    local record = settings(slot)
    if not record or type(markers) ~= "table" then return false end
    local frames, rate = slot_frames(slot, record)
    if not frames then return false end
    local sorted = {0}
    for _, frame in ipairs(markers) do
      if whole_in(frame, 1, frames - 1) then sorted[#sorted + 1] = frame end
    end
    table.sort(sorted)
    local gap = math.ceil(SLICES.min_seconds * (rate or SLICES.default_rate))
    -- A hand edit leaves the stored cuts as they are (#1290, #1313): the end
    -- rule and the spacing hold the cut the edit adds or moves, never a
    -- stored cut against the end or another stored cut. Counted per frame,
    -- so an add on a stored cut is a second cut there, and dropped
    local stored = {}
    if minimum_count then
      for _, frame in ipairs(record.markers or {}) do
        if frame < frames then stored[frame] = (stored[frame] or 0) + 1 end
      end
    end
    local kept, kept_stored = {}, {}
    for _, frame in ipairs(sorted) do
      local was_stored = (stored[frame] or 0) > 0
      local clear_of_end = was_stored or frames - frame >= gap
      local spaced = #kept == 0 or (was_stored and kept_stored[#kept]) or frame - kept[#kept] >= gap
      if #kept == 0 or (spaced and clear_of_end and #kept < SLICES.max) then
        kept[#kept + 1] = frame
        kept_stored[#kept] = was_stored
        if was_stored then stored[frame] = stored[frame] - 1 end
      end
    end
    -- Hand edits affect only visible cuts. The rest belong to the longer file.
    if minimum_count then
      local hidden = false
      for _, frame in ipairs(record.markers or {}) do
        if frame >= frames then
          kept[#kept + 1] = frame
          hidden = true
        end
      end
      if #kept < minimum_count then return false end
      if hidden then frames, rate = record.frames, record.rate end
    end
    S.lib.samples.set(slot, "markers", kept)
    S.lib.samples.set(slot, "frames", frames)
    S.lib.samples.set(slot, "rate", rate)
    S.lib.samples.set(slot, "edited", edited == true)
    markers_changed(record)
    grid_redraw()
    return true
  end

  function M.set_markers(slot, markers, edited)
    return set_markers(slot, markers, edited)
  end

  -- An analysis of the slot: counted, then sent (its report names its
  -- number). None while a pass of the audio the slot holds now (its
  -- generation) is awaited: the engine runs every pass it is sent, so a
  -- detent of the editor would start another over the whole slot; the
  -- awaited one makes the markers at the settings it finds (#872). Past
  -- SLICES.analysis_timeout_seconds its report is taken as lost and a new
  -- pass is sent; the old one's report, if it comes, is refused by its count
  function M.analyze(slot)
    if not valid_slot(slot) or S.buffers[slot].seconds <= 0 then return false end
    if awaited[slot] ~= nil and analysis_generations[slot] == generations[slot]
      and util.time() - analysis_sent_at[slot] < SLICES.analysis_timeout_seconds then
      return true
    end
    analyses[slot] = analyses[slot] + 1
    analysis_sent_at[slot] = util.time()
    awaited[slot] = analyses[slot]
    analysis_generations[slot] = generations[slot]
    engine.analyzeBuffer(slot - 1)
    request_redraw()
    return true
  end

  function M.analyzing(slot) return valid_slot(slot) and awaited[slot] ~= nil end

  -- A copy of the candidates held for the slot ({frames, strengths}), or nil
  function M.candidates(slot)
    local held = valid_slot(slot) and candidates[slot]
    if not held then return nil end
    return {frames = copy_list(held.frames), strengths = copy_list(held.strengths)}
  end

  -- The candidates' markers at the slot's sensitivity: 0 and every
  -- candidate whose strength is at least 1 - sensitivity / 100 (within
  -- SLICES.threshold_margin: a strength printed at the threshold is taken,
  -- whatever the subtraction's rounding)
  local function transient_markers(slot, record)
    local held = candidates[slot]
    local threshold = 1 - record.sensitivity / SLICES.sensitivity_max - SLICES.threshold_margin
    local list = {0}
    for index, frame in ipairs(held.frames) do
      if held.strengths[index] >= threshold then list[#list + 1] = frame end
    end
    return list
  end

  -- Make the slot's slices from its settings' mode (clearing edited):
  -- equal, count parts; transients, the candidates held, or an analysis
  -- whose candidates make them when they arrive; off, none
  function M.make(slot)
    local record = settings(slot)
    if not record then return false end
    pending_equal[slot] = nil
    if record.mode == SLICES.equal then
      local frames = slot_frames(slot, record)
      if not frames then
        pending_equal[slot] = {record = record, markers = record.markers, load = S.buffers[slot].loads_sent}
        return false
      end
      local list = {}
      for k = 1, record.count do list[k] = math.floor((k - 1) * frames / record.count) end
      return M.set_markers(slot, list, false)
    elseif record.mode == SLICES.transients then
      if candidates[slot] then return M.set_markers(slot, transient_markers(slot, record), false) end
      S.lib.samples.set(slot, "edited", false)
      return M.analyze(slot)
    end
    -- off: no markers, and nothing of what they were made on, so a record
    -- otherwise at its defaults leaves samples.data (the final review's M-2)
    S.lib.samples.set(slot, "markers", nil)
    S.lib.samples.set(slot, "frames", nil)
    S.lib.samples.set(slot, "rate", nil)
    S.lib.samples.set(slot, "edited", false)
    markers_changed(record)
    grid_redraw()
    return true
  end

  S.lib.waveforms.on_read(function(slot)
    local pending = pending_equal[slot]
    if not pending then return end
    pending_equal[slot] = nil
    local record = settings(slot)
    if record == pending.record and record.mode == SLICES.equal and record.markers == pending.markers
      and S.buffers[slot].loads_sent == pending.load then M.make(slot) end
  end)

  -- Hand edits (design §3.2): each through set_markers, marked edited
  -- An add: false at max markers, or where set_markers keeps none more
  -- (past the frames, too near another)
  function M.add_marker(slot, frame)
    local list = M.markers(slot) or {0}
    if #list >= SLICES.max or not whole_in(frame, 1, math.huge) then return false end
    list[#list + 1] = frame
    return set_markers(slot, list, true, #list)
  end

  function M.delete_marker(slot, index)
    local list = M.markers(slot)
    if not list or not whole_in(index, 2, #list) then return false end
    local total = slot_frames(slot)
    if not total or list[index] >= total then return false end
    table.remove(list, index)
    return set_markers(slot, list, true, #list)
  end

  local function sign(value) return value > 0 and 1 or (value < 0 and -1 or 0) end

  -- Move marker index (never the first) by frames, stopping min_seconds
  -- short of its neighbors (the next one, or the slot's end). A nudge moves
  -- its own way or not at all (#1312): false when the cut already sits at
  -- or past the limit it moves toward (a cut stored in the end's 10 ms)
  function M.nudge_marker(slot, index, frames)
    local list = M.markers(slot)
    if not list or not whole_in(index, 2, #list) or not finite(frames) then return false end
    local total, rate = slot_frames(slot)
    if not total or list[index] >= total then return false end
    local gap = math.ceil(SLICES.min_seconds * (rate or SLICES.default_rate))
    local low = list[index - 1] + gap
    local high = math.min(list[index + 1] or total, total) - gap
    if low > high then return false end
    local moved = util.clamp(math.floor(list[index] + frames + 0.5), low, high)
    if sign(moved - list[index]) ~= sign(frames) then return false end
    list[index] = moved
    return set_markers(slot, list, true, #list)
  end

  ---------------------------------------------------------------------------
  -- The onsets file and its poll
  ---------------------------------------------------------------------------

  local function onsets_path(slot) return S.lib.scenes.scene_data_dir .. "buf" .. slot .. ".onsets" end

  local function numbers(text)
    local list = {}
    for token in (text or ""):gmatch("%S+") do
      local value = tonumber(token)
      if not finite(value) then return nil end
      list[#list + 1] = value
    end
    return list
  end

  -- The candidates in an onsets file's text for slot, or nil and why
  local function parse(slot, text)
    local lines = {}
    for line in text:gmatch("[^\r\n]+") do lines[#lines + 1] = line end
    if lines[1] ~= SLICES.magic then return nil, "not an onsets file" end
    local fields = {}
    for index = 2, #lines do
      local key, rest = lines[index]:match("^(%a+)%s*(.*)$")
      if key then fields[key] = rest end
    end
    if tonumber(fields.slot) ~= slot then return nil, "another slot's" end
    local frames, rate = tonumber(fields.frames), tonumber(fields.rate)
    if not whole_in(frames, 1, math.huge) or not finite(rate) or rate <= 0
        or math.abs(frames / rate - S.buffers[slot].seconds) > SLICES.length_tolerance then
      return nil, "another length"
    end
    local onsets, strengths = numbers(fields.onsets), numbers(fields.strengths)
    if not onsets or not strengths or #onsets ~= #strengths then return nil, "its lists differ" end
    for index, frame in ipairs(onsets) do
      if not whole_in(frame, 0, frames - 1) or (index > 1 and frame <= onsets[index - 1]) then
        return nil, "a frame out of place"
      end
      if strengths[index] < 0 or strengths[index] > 1 then return nil, "a strength out of range" end
    end
    return {frames = onsets, strengths = strengths}
  end

  -- Read the slot's file for its count-th analysis: its candidates held
  -- when the file is for what the slot holds now (one console line when
  -- not), then a transients slot's markers made unless edited
  local function read_onsets(slot, count)
    if count ~= analyses[slot] or analysis_generations[slot] ~= generations[slot] then return end
    local file = io.open(onsets_path(slot), "r")
    local text = file and file:read("*a")
    if file then file:close() end
    local held, why = nil, "no file"
    if text then held, why = parse(slot, text) end
    if not held then
      print("strata: buf" .. slot .. ".onsets is not this slot's analysis (" .. tostring(why) .. "): ignored")
      return
    end
    candidates[slot] = held
    local record = settings(slot)
    if record and record.mode == SLICES.transients and not record.edited then
      M.set_markers(slot, transient_markers(slot, record), false)
    end
    request_redraw()
  end

  -- One clock reads the reports' files, from its first wake on (never in
  -- the poll's callback); it ends when none waits. Each read is contained,
  -- so one that raises prints once and never leaves the clock recorded.
  -- reader.clock is the clock helper's handle (#870); only cleanup ends it
  local read_errors = {}
  local function start_reader()
    if reader.clock then return end
    reader.clock = S.lib.clocks.run(function(handle)
      if not handle.sleep(0) then return end
      while true do
        local slot = next(due_reads)
        if not slot then break end
        local count = due_reads[slot]
        due_reads[slot] = nil
        S.lib.ui_frame.contained_call(read_errors, slot, "onsets read", read_onsets, slot, count)
      end
      reader.clock = nil
    end)
  end

  -- bufferOnsets: ((count * 2) + failed) * NUM_BUFFERS + slot index. Only
  -- the newest analysis of a slot acts: its end stops the wait, and a
  -- written file is read by the clock
  local function onsets_reported(value)
    if not finite(value) or value < 0 then return end
    value = math.floor(value + 0.5)
    local slot = value % NUM_BUFFERS + 1
    local rest = math.floor(value / NUM_BUFFERS)
    local failed, count = rest % 2 == 1, math.floor(rest / 2)
    if count ~= awaited[slot] then return end
    awaited[slot] = nil
    request_redraw()
    if failed then return end
    due_reads[slot] = count
    start_reader()
  end

  S.register_start(S.constants.START_ORDER.slices_poll, function()
    reader.poll = poll.set(SLICES.poll, onsets_reported)
    if reader.poll then reader.poll:start() end
  end)

  S.register_cleanup(S.constants.CLEANUP_ORDER.slices_poll, function()
    if reader.poll then reader.poll:stop() end
    S.lib.clocks.cancel(reader.clock)
    reader.clock = nil
    due_reads = {}
  end)

  ---------------------------------------------------------------------------
  -- A slot's audio changed
  ---------------------------------------------------------------------------

  -- Every bind and unbind (a listener: it sends nothing): the candidates go
  -- (an awaited analysis is for the audio before), and the next LFO step
  -- ends the regions of the voices reading the slot and, when a take or an
  -- overdub ended (a recording since the slot's last bind) on a transients
  -- slot, analyzes it
  S.lib.samples.on_bind(function(slot)
    pending_equal[slot] = nil
    for voice = 1, NUM_VOICES do
      if voice_buffer_slot(voice) == slot then S.lib.notes.retire_regions(voice) end
    end
    generations[slot] = generations[slot] + 1
    candidates[slot] = nil
    awaited[slot] = nil
    local recorded = S.buffers[slot].records_sent or 0
    local took = recorded ~= (records_seen[slot] or 0) and S.buffers[slot].path == scratch_take_path(slot)
    records_seen[slot] = recorded
    local record = settings(slot)
    due_binds[slot] = {analyze = took and record ~= nil and record.mode == SLICES.transients}
  end)

  S.lib.lfos.on_step(function()
    look_at_macros()
    if next(due_binds) == nil then return end
    local binds = due_binds
    due_binds = {}
    for slot = 1, NUM_BUFFERS do
      if binds[slot] then
        for voice = 1, NUM_VOICES do
          if voice_buffer_slot(voice) == slot then S.lib.notes.end_regions(voice, true) end
        end
        if binds[slot].analyze then M.analyze(slot) end
      end
    end
  end)

  ---------------------------------------------------------------------------
  -- Playing them (design §3.5)
  ---------------------------------------------------------------------------

  local function option(voice) return S.voices[voice].values[SLICES.key] or SLICES.off end

  -- The voice's option's name: "off", "one" or "overlap"
  function M.option(voice)
    if not valid_voice(voice) then return nil end
    return SLICES.options[option(voice)]
  end

  -- Slice n of the slot the voice reads, or nil (no buffer, no such slice)
  function M.voice_region(voice, n)
    if not valid_voice(voice) or not voice_uses_buffer(voice) then return nil end
    return M.region(voice_buffer_slot(voice), n)
  end

  -- A real note, including the sequencer's own note, can precede the
  -- clock's first observation of a marker or tempo edit.
  function M.play_region(voice, n)
    local region = M.voice_region(voice, n)
    if region then S.lib.scan.sync_stretch(voice) end
    return region
  end

  -- Whether MIDI notes and a grid's row play the voice's slices
  function M.takes_notes(voice)
    return valid_voice(voice) and voice_uses_buffer(voice) and option(voice) ~= SLICES.off
      and M.count(voice_buffer_slot(voice)) > 0
  end

  local function play_nothing() end

  -- Play slice n of the voice's slot as note (S.lib.notes.play's owner,
  -- key, velocity, and park, quiet, extra_only, expression and steals when
  -- given) at the voice's own pitch, with the slice's region; in one shot
  -- with a moving scan it plays to its end (hold_to_end). With the
  -- option one, or off (a step's), it is the own note. The slot it took;
  -- false for a slice that does not exist (and nothing is sent)
  function M.play(voice, n, note)
    if type(note) ~= "table" then return false end
    local region = M.play_region(voice, n)
    if not region then return false end
    local _, rate = S.lib.notes.pass_seconds(voice, region[2])
    local slot = S.lib.notes.play(voice, {owner = note.owner, key = note.key, pitch = S.lib.notes.own_pitch(voice),
      velocity = note.velocity, set_own = play_nothing, park = note.park, quiet = note.quiet,
      extra_only = note.extra_only, expression = note.expression, steals = note.steals, region = region,
      hold_to_end = rate ~= nil or nil, own_only = option(voice) ~= SLICES.overlap or nil})
    return slot or false
  end

  -- A slice note's key let go: released, unless it plays to its end
  function M.note_off(voice, owner, key)
    return S.lib.notes.release(voice, owner, key)
  end

  -- The slice numbers sounding on the voice now, ascending: its held extra
  -- notes' regions, and the own region while it plays from any owner (slot
  -- 1's note held by MIDI or a grid, not parked or played out; or set by the
  -- step playing, S.lib.sequencer.playing_region)
  function M.playing(voice)
    local list = {}
    if not valid_voice(voice) or not voice_uses_buffer(voice) then return list end
    -- the markers read once (it runs once per grid cell: the final
    -- review's M-1), each start as M.region gives it
    local markers, frames = usable(voice_buffer_slot(voice))
    local starts = {}
    for n, frame in ipairs(markers or {}) do starts[frame / frames] = n end
    local seen = {}
    local function add(region)
      local n = region and starts[region[1]]
      if n and not seen[n] then
        seen[n] = true
        list[#list + 1] = n
      end
    end
    for _, used in ipairs(S.lib.notes.slots(voice)) do
      if used.held then add(used.slot > 1 and used.region or S.lib.notes.own_region(voice)) end
    end
    -- a step's slice on the own note (one, or overlap's first), which no
    -- slot-1 record holds, while it sounds
    add(S.lib.sequencer.playing_region(voice))
    table.sort(list)
    return list
  end

  ---------------------------------------------------------------------------
  -- The option (a registered voice param)
  ---------------------------------------------------------------------------

  local function param_id(voice) return "v" .. voice .. "_" .. SLICES.key end

  -- #1901: the voice's sliced Stretch refused for its density, the
  -- longest cause (STRETCH.causes), the cursor on its follow row: 2 s in
  -- slot 1 with its peaks, four equal slices, the file at 120 BPM against
  -- 90, every other condition met, after an LFO step
  local function refused_stretch(context, voice)
    local prefix, seconds = "v" .. voice .. "_", 2
    load_buffer(1, "/tmp/stretch.wav")
    context.polls.fire("bufferState", context.polls.buffer_state_value(1, S.buffers[1].loads_sent, seconds))
    local folder = S.lib.scenes.scene_data_dir
    util.make_dir(folder)
    local file = io.open(folder .. "buf1.peaks", "w")
    if file then
      file:write(string.format("strata-peaks 1\nslot 1\nframes %d\nrate %d\ngeneration 1\npeaks %s\n",
        seconds * SLICES.default_rate, SLICES.default_rate, string.rep("0.500 ", S.constants.WAVEFORM_POINTS)))
      file:close()
    end
    context.clock.run_for(0.2)
    params:set(prefix .. "source", S.constants.SOURCE_SYNTH + 1)
    S.lib.samples.set(1, "mode", SLICES.equal)
    S.lib.samples.set(1, "count", 4)
    M.make(1)
    params:set(param_id(voice), SLICES.one)
    params:set("clock_tempo", 90)
    S.lib.samples.set(1, "tempo", 120)
    for key, value in pairs({scan_mode = S.lib.scan.MODE.one_shot, buf_scan = 1, grain_spread = 0,
        grain_shape = 0.5, grain_size = 0.02, grain_density = 5, follow = S.lib.scan.FOLLOWS.stretch}) do
      params:set(prefix .. key, value)
    end
    params:set("master_density", 0.1)
    context.clock.advance_until(S.lfo_clock)
    S.lib.pages_voice.place_cursor(S.lib.pages_voice.row_of(prefix .. "follow"))
  end

  -- VOICE's layout tests and page renders: voices 1 and 7 on buffer 1, the
  -- cursor on the row, then the last voice's refused Stretch (above); one
  -- setup selects the voice (ui_detent_test counts each file's sites)
  local layout_states = {}
  for _, spec in ipairs({{voice = 1}, {voice = NUM_VOICES}, {voice = NUM_VOICES, refused = true}}) do
    local voice = spec.voice
    table.insert(layout_states, {
      name = string.format(spec.refused and "v%d sliced stretch refused" or "v%d buffer slices", voice),
      setup = function(context)
        S.selected_voice = voice
        if spec.refused then return refused_stretch(context, voice) end
        params:set("v" .. voice .. "_source", S.constants.SOURCE_SYNTH + 1)
        params:set(param_id(voice), SLICES.overlap)
        S.lib.pages_voice.place_cursor(S.lib.pages_voice.row_of(param_id(voice)))
      end,
    })
  end

  local record
  record = {
    name = "slices",
    count = 1,
    add = function(voice)
      S.lib.params_setup.add_voice_param(voice, record, SLICES.key, {
        type = "option", name = "slices", options = SLICES.options, default = SLICES.off,
        -- the own note's slice ends with the option it was played under
        action = function()
          S.lib.notes.set_own_region(voice, nil)
          M.prepare_stretch(voice)
        end,
      })
    end,
    -- A type edit keeps the running scan. Other syncs send the own region
    -- (a clear for none), before voiceOn at a start so the first slice plays;
    -- a running voice's (a source switch's, a recall's) only when the engine
    -- keeps another (#1347: a resend's regionLength restarts the own scan)
    sync = function(voice, reason)
      if repair[voice] then M.prepare_stretch(voice) end
      if reason ~= "type" then S.lib.notes.sync_own_region(voice, S.voices[voice].active) end
    end,
    scene_defaults = {[SLICES.key] = SLICES.off},
    discrete = {[SLICES.key] = {1, #SLICES.options}},
    voice_rows = {section = SLICES.section, rows = {SLICES.key}, when = function(voice) return voice_uses_buffer(voice) end},
    layout_states = layout_states,
    fader = false,
  }
  S.register_voice_params(record)

  return M
end
