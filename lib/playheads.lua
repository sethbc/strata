-- lib/playheads.lua
-- Where each running buffer voice's grains start, estimated: the phase of
-- its scan is integrated from the scan the engine has (an LFO's offset,
-- tempo follow's factor, freeze, the scan hold and the scrub glide count)
-- as a speed over the span in play (the own note's region, else the
-- loop), in the voice's scan mode (wrap, bounce, one shot), in beats for a
-- voice that follows the tempo, and restarts at 0 exactly where the
-- engine's does (a grain restart, a jump, a scan mode change, a one-shot
-- voice's hit). Also the record head of a slot recording playably, and a
-- 15 Hz clock that follows all of it and redraws a grid that shows the
-- position page when its LEDs change. See docs/notes/lua/playheads.md.

return function(S)
  local M = {}
  local NUM_VOICES = S.constants.NUM_VOICES
  local NUM_LFOS = S.constants.NUM_LFOS
  -- the envelope routes (lib/envelopes.lua's, one per matrix routing)
  local NUM_ROUTES = S.constants.ENVELOPES.routes
  local PLAYHEADS = S.constants.PLAYHEADS
  -- the page the grids show positions on (design 3.3 section 9)
  local POSITION_PAGE = S.constants.GRID_PAGES.positions
  -- The largest buf_pos the engine's wrap takes (its lastLoopPosition,
  -- StrataLoop.sc): buf_pos 1 is the span's last start, not its first (#726)
  local LAST_POSITION = 0.999999
  -- scan_mode's option indices (lib/scan.lua)
  local MODE = {wrap = 1, bounce = 2, one_shot = 3}
  -- the own grain synth's note slot, as S.lib.scan's readers count them
  local OWN_READER = 1

  -- per voice: {phase = the scan's phase (0-1 in wrap, 0-2 in bounce,
  -- unbounded in one shot), at = the time it is true at, beat = the beat,
  -- rate = the scan's rate then, spans a second, beat_seconds = the beat's
  -- length then (#1302)}
  local heads = {}
  local clock_id
  -- the page-5 grids' LED levels as of their last redraw (nil: none shown)
  local shown_signature
  -- per tick part (TICK_PARTS' keys): the key (`message`) of its error
  -- last printed (nil after the part ran well)
  local last_errors = {}

  local function valid_voice(voice_idx)
    return type(voice_idx) == "number" and voice_idx >= 1 and voice_idx <= NUM_VOICES and voice_idx % 1 == 0
  end

  local function running_buffer_voice(voice_idx)
    return valid_voice(voice_idx) and S.voices[voice_idx].active and voice_uses_buffer(voice_idx)
  end

  local function param_id(voice_idx, key) return "v" .. voice_idx .. "_" .. key end

  -- The own note's region (S.lib.notes.own_region: a copy of the
  -- positional {start, length}, or nil) as start, length; nil for none
  local function own_region(voice_idx)
    local region = S.lib.notes.own_region(voice_idx)
    if type(region) ~= "table" then return nil end
    local start, length = region[1], region[2]
    if type(start) ~= "number" or type(length) ~= "number" or length <= 0 then return nil end
    return start, length
  end

  -- The span the voice's grains start in, as the engine has it (slotSpan,
  -- StrataLoop.sc): the own note's region, else the loop; start and length
  -- as fractions of the slot's valid region, the length cut at its end
  local function span(voice_idx)
    local start, length = own_region(voice_idx)
    if not start then
      start = engine_param_value(param_id(voice_idx, "loop_start"))
      length = engine_param_value(param_id(voice_idx, "loop_length"))
    end
    start = util.clamp(start, 0, 1)
    return start, math.min(util.clamp(length, 0, 1), 1 - start)
  end

  -- The scan's rate in spans a second, as the engine has it: the scan is
  -- a speed (1 crosses the span in its own length of audio), stopped by
  -- freeze and the hold; the glide adds its rate in spans a second. nil
  -- unless a buffer voice runs. The playhead is the own grain synth's
  -- scan (OWN_READER), which waits for a length if it started while its
  -- slot read 0 s (#1379)
  local function scan_effective(voice_idx)
    if not running_buffer_voice(voice_idx) then return nil end
    local _, length = span(voice_idx)
    return S.lib.scan.span_rate(voice_idx, length, OWN_READER)
  end

  -- A phase kept in its mode's range: 0-1 in wrap, 0-2 in bounce (two
  -- passes), unbounded in one shot (the engine's Sweep never wraps)
  local function kept(voice_idx, phase)
    local mode = S.lib.scan.mode(voice_idx)
    if mode == MODE.bounce then return phase % 2 end
    if mode == MODE.one_shot then return phase end
    return phase % 1
  end

  -- Forget a voice's phase: its scan restarts at 0 now
  function M.reset(voice_idx)
    if not valid_voice(voice_idx) then return end
    heads[voice_idx] = {phase = 0, at = util.time(), beat = clock.get_beats(), rate = scan_effective(voice_idx),
      beat_seconds = S.lib.params_setup.beat_seconds_now()}
  end

  -- Bring a voice's phase up to now at the rate it has now: over the time
  -- since, or for a voice that follows the tempo (S.lib.scan.following)
  -- over the beats since at the beat's length the head last saw (#1302: a
  -- tempo change counts from the next advance), so its estimate stays on
  -- the beat (a beat that goes back counts none). The positions module
  -- calls it before it changes the hold or the glide's rate. With stored,
  -- the time since counts at the rate the head last saw (#1302: a change's
  -- notice, S.lib.scan.rate_changed, comes after the change); either way
  -- the head then keeps the rate now
  local function advance_with(voice_idx, stored)
    if not valid_voice(voice_idx) then return end
    local head = heads[voice_idx]
    if not head then
      M.reset(voice_idx)
      return
    end
    local now, beat = util.time(), clock.get_beats()
    if running_buffer_voice(voice_idx) then
      local seconds
      if S.lib.scan.following(voice_idx) then
        seconds = math.max(beat - head.beat, 0) * (head.beat_seconds or S.lib.params_setup.beat_seconds_now())
      else
        seconds = math.max(now - head.at, 0)
      end
      local rate = scan_effective(voice_idx)
      if stored then rate = head.rate or rate end
      if seconds > 0 then head.phase = kept(voice_idx, head.phase + rate * seconds) end
    end
    head.at, head.beat, head.rate = math.max(now, head.at), beat, scan_effective(voice_idx)
    head.beat_seconds = S.lib.params_setup.beat_seconds_now()
  end

  -- Bring a voice's phase up to now at the rate it has now (advance_with)
  function M.advance(voice_idx) advance_with(voice_idx, false) end

  -- The voice's scan rate just changed (S.lib.scan.rate_changed): the time
  -- since counts at the rate the head last saw (#1302)
  function M.rate_changed(voice_idx) advance_with(voice_idx, true) end

  -- buf_pos, the phase up to now in its mode's range, and the mode
  local function scan_state(voice_idx)
    M.advance(voice_idx)
    local buf_pos = engine_param_value(param_id(voice_idx, "buf_pos"))
    return buf_pos, kept(voice_idx, heads[voice_idx].phase), S.lib.scan.mode(voice_idx)
  end

  -- A voice's read position (0-1 of the slot's valid region), or nil
  -- unless a buffer voice runs: the span's start + a fraction of its
  -- length, as the engine's modes give it (slotScanPosition): in wrap
  -- (buf_pos, at most its last start, + the phase) wrapped; in bounce the
  -- sum folded; in one shot held at the edges
  function M.position(voice_idx)
    if not running_buffer_voice(voice_idx) then return nil end
    local buf_pos, phase, mode = scan_state(voice_idx)
    local start, length = span(voice_idx)
    local fraction
    if mode == MODE.bounce then
      fraction = (buf_pos + phase) % 2
      if fraction > 1 then fraction = 2 - fraction end
    elseif mode == MODE.one_shot then
      fraction = util.clamp(buf_pos + phase, 0, 1)
    else
      fraction = (math.min(buf_pos, LAST_POSITION) + phase) % 1
    end
    return start + fraction * length
  end

  -- The scan's phase as engine.syncScan takes it (0-1 in wrap, 0-2 in
  -- bounce; in one shot as it runs), or nil unless a buffer voice runs
  function M.phase(voice_idx)
    if not running_buffer_voice(voice_idx) then return nil end
    local _, phase = scan_state(voice_idx)
    return phase
  end

  -- #1337: what Lua knows of the engine's own writers on a voice's fast
  -- destination, in half ranges: each engine LFO playing there (its node
  -- writes (2u - 1) x depth + offset, which home_m models; a random shape's
  -- draws are the engine's own, so only its offset counts) and each
  -- envelope route there (S.lib.envelopes.owns: the envelope of its source,
  -- S.lib.envelopes.value, x its depth, as the route's node writes it)
  local function engine_writers(voice_idx, destination)
    local lfos, envelopes, sum = S.lib.lfos, S.lib.envelopes, 0
    for n = 1, NUM_LFOS do
      local fast = lfos.place(n) == "engine" and lfos.destination(n).fast
      if fast and fast.voice == voice_idx and fast.destination == destination then
        if lfos.LFO.random_shapes[params:string(lfos.param_id(n, "shape"))] then
          sum = sum + 2 * params:get(lfos.param_id(n, "offset")) / 100
        else
          sum = sum + (lfos.home_m(n) or 0)
        end
      end
    end
    for k = 1, NUM_ROUTES do
      local source = envelopes.source_voice(k)  -- nil (most routings) skips the matrix's examination
      if source and envelopes.owns(k) then
        local id, depth = S.lib.matrix.playing(k)
        local route_voice, route_destination = lfos.fast_destination(id)
        if route_voice == voice_idx and route_destination == destination then
          sum = sum + envelopes.value(source) * depth / 100
        end
      end
    end
    return sum
  end

  -- #1314: the position a one-shot level reads (the engine's
  -- fastModPosition, before the phase): buf_pos + the position's half range
  -- x (the matrix's fast offset on it, as sent: S.engine_param_values under
  -- lib/matrix.lua's channel key; what Lua knows of the engine LFOs and
  -- envelope routes on it, #1337; and a note's position expression as
  -- sent, note_position, nil for none), clipped to 0-1. Scatter adds to it
  -- there too, which Lua cannot know
  function M.gate_position(voice_idx, note_position)
    local destination = S.lib.lfos.FAST_DESTINATIONS.buf_pos
    local fast = S.engine_param_values["matrix fast " .. voice_idx .. " " .. destination] or 0
    fast = fast + engine_writers(voice_idx, destination)
    local offset = S.lib.lfos.LFO.fast_half_ranges[destination] * (fast + (note_position or 0))
    return util.clamp(engine_param_value(param_id(voice_idx, "buf_pos")) + offset, 0, 1)
  end

  -- Whether a one-shot voice has played out: its gate position (with the
  -- own note's position as sent) + the phase strictly past 1 or below 0,
  -- where the engine's level is 0 (exactly 1 sounds)
  function M.finished(voice_idx)
    if not running_buffer_voice(voice_idx) then return false end
    local _, phase, mode = scan_state(voice_idx)
    local sum = M.gate_position(voice_idx, S.lib.notes.sent_position(voice_idx, 1)) + phase
    return mode == MODE.one_shot and (sum > 1 or sum < 0)
  end

  -- The width grains are spread over (the position spread x the span's
  -- length), or nil unless a buffer voice runs
  function M.spread(voice_idx)
    if not running_buffer_voice(voice_idx) then return nil end
    local _, length = span(voice_idx)
    return params:get(param_id(voice_idx, "grain_spread")) * length
  end

  -- The cell (1..columns) of `columns` that a fraction is in
  function M.cell_of(fraction, columns)
    return math.min(math.max(math.floor(fraction * columns + 1e-9) + 1, 1), columns)
  end

  -- The cell (1..columns) a voice's playhead is in, or nil
  function M.column(voice_idx, columns)
    local position = M.position(voice_idx)
    if not position or type(columns) ~= "number" or columns < 1 then return nil end
    return M.cell_of(position, columns)
  end

  -- A slot's record head (0-1 of its valid region), from the "recording"
  -- report's time, the record length D and the valid length; it wraps over D
  -- in loop mode and stops at D in a one-shot. nil unless the slot records
  -- playably (a replace take plays nothing)
  function M.record_head(slot)
    if not S.lib.buffers.valid_buffer_slot(slot) then return nil end  -- the one slot check (#402)
    local state = S.lib.record.state(slot)
    if not state or state.kind ~= "playable" or state.phase ~= "recording" then return nil end
    local duration = state.seconds
    if type(duration) ~= "number" or duration <= 0 then return nil end
    local valid = math.max(S.buffers[slot].seconds or 0, duration)
    local elapsed = math.max(util.time() - state.started_at, 0)
    elapsed = state.loop and elapsed % duration or math.min(elapsed, duration)
    return elapsed / valid
  end

  -- Whether a slot reports audio (its seconds above 0): the one check of
  -- whether a voice's head means anything there, read by BUFFER's heads
  -- and ticks, moving() and the grid's position rows (#433). An empty slot
  -- and one recording a replace take report none
  function M.has_audio(slot)
    return S.lib.buffers.valid_buffer_slot(slot) and (S.buffers[slot].seconds or 0) > 0
  end

  -- Whether something drawn on a slot moves: its record head (it records
  -- playably), or a running voice's head on its audio. A replace take, and
  -- voices on a slot that holds nothing, show nothing that moves (#433)
  function M.moving(slot)
    if not S.lib.buffers.valid_buffer_slot(slot) then return false end
    if M.record_head(slot) then return true end
    if not M.has_audio(slot) then return false end
    for voice_idx = 1, NUM_VOICES do
      if running_buffer_voice(voice_idx) and voice_buffer_slot(voice_idx) == slot then return true end
    end
    return false
  end

  -- The clock's work, in three parts that each contain their own error
  -- (guarded_tick): follow the scan (an LFO moves it); end the grid holds
  -- whose grid left; and redraw the grids that show the position page when
  -- an LED they show changed (a head changing column, and also buf_pos, a
  -- loop or a bookmark changed by a param, a scene fade or an LFO). A fault
  -- that persists in one part never skips the others: a gone grid's hold is
  -- always released
  local function follow_scans()
    for voice_idx = 1, NUM_VOICES do
      if running_buffer_voice(voice_idx) then M.advance(voice_idx) end
    end
  end

  local function end_stale_holds() S.lib.positions.end_stale_holds() end

  -- Whether a pane of a connected grid shows the position page now
  local function shows_positions()
    return S.lib.grid_core.any_page(POSITION_PAGE)
  end

  local function redraw_position_grids()
    if shows_positions() then
      local signature = S.lib.positions.display_signature()
      -- the first look draws too: a change made between the grid's arrival
      -- on the page and this look (up to one tick) is in what it finds (#322)
      if signature ~= shown_signature then grid_redraw() end
      shown_signature = signature
    else
      shown_signature = nil
    end
  end

  local TICK_PARTS = {
    {key = "scan", run = follow_scans},
    {key = "holds", run = end_stale_holds},
    {key = "blink", run = function() S.lib.grid_core.blink_tick() end},
    {key = "redraw", run = redraw_position_grids},
  }

  -- The playhead clock's id, nil when it is not running (the cleanup test)
  function M.clock_id() return clock_id end

  local function stop_clock()
    if clock_id then
      clock.cancel(clock_id)
      clock_id = nil
    end
  end

  -- Run one tick: each part under its own xpcall (the frame's
  -- contained_call). A part's error is printed once per distinct message
  -- (that part's good run forgets it) and never ends the clock or skips
  -- another part
  local function guarded_tick()
    for _, part in ipairs(TICK_PARTS) do
      S.lib.ui_frame.contained_call(last_errors, part.key, "playhead tick", part.run)
    end
  end

  local function start_clock()
    stop_clock()
    clock_id = clock.run(function()
      while true do
        clock.sleep(1 / PLAYHEADS.update_hz)
        guarded_tick()
      end
    end)
  end

  -- Every grain restart (a voiceOn, a running voice's source switch)
  -- restarts the engine's scan at 0, in a new own grain synth: #1379, one
  -- started while its slot reads 0 s waits for a length (S.lib.scan's
  -- reader_started, here: this hook runs before the scan's and the notes').
  -- #1869: a repair (the engine gate's resend of a running voice) restarts
  -- no scan of a live reader, which also keeps the length it holds, so it
  -- is no new reader. #1929: only a repair that resends the own region
  -- (S.lib.notes.repair_resent_region: the gate could not confirm every
  -- command that restarts or moves the own scan) restarts the engine's own
  -- scan, at its regionLength, and the playhead with it. What Lua cannot
  -- see: a grain synth the engine lost on its own, with every command
  -- arrived, which the repair's voiceOn starts again at 0
  S.register_grain_restart(function(voice_idx, reason)
    if reason ~= "repair" then S.lib.scan.reader_started(voice_idx, OWN_READER) end
    if reason ~= "repair" or S.lib.notes.repair_resent_region(voice_idx) then M.reset(voice_idx) end
  end)
  -- A hit on a one-shot voice's own note restarts its scan (the engine's
  -- positionsHit, a retrigger's); sends nothing
  S.register_voice_hit({name = "playheads", hit = function(voice_idx, info)
    if info.slot == 1 and S.lib.scan.mode(voice_idx) == MODE.one_shot then M.reset(voice_idx) end
  end})
  S.register_start(S.constants.START_ORDER.playheads, start_clock)
  S.register_cleanup(S.constants.CLEANUP_ORDER.playheads, stop_clock)

  return M
end
