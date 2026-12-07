-- lib/engine_sync.lua
-- Param -> engine: send_param_to_engine and the engine senders
-- (S.engine_senders), the values the engine last got (S.engine_param_values),
-- and starting, stopping, locking and syncing a voice (the registered voice params'
-- grain keys and syncs included). The functions that were global stay
-- global, as does engine_param_value; engine_mod_source, with_lfo_offsets,
-- send_engine_value and grain_key_message are fields of this module's table
-- (S.lib.engine_sync) for the code that calls them: engine_mod_source in
-- lib/voices.lua (the crossmod record), grain_key_message in
-- lib/params_setup.lua, with_lfo_offsets in lib/matrix.lua,
-- lib/expression.lua and lib/delay_sync.lua, send_engine_value in those
-- and lib/lfos.lua, lib/envelopes.lua, lib/scan.lua and
-- lib/params_setup.lua; start_voice for the pattern clock (lib/sequencer.lua);
-- add_voice_sender for lib/params_setup.lua's voice params, whose sends
-- to a stopped voice the send budget leaves uncounted (#642).
-- 3.4's hooks are fields too: the base override (set_base_override,
-- clear_base_override, engine_base_value; 3.9's is_overridden), extra offsets
-- (set_extra_offset) and the send budget (deferrable, budget_state;
-- S.deferrable_write, S.engine_budget_clock). 3.5's: count_sends (direct
-- sends counted in the budget's window) and the voice-stop hooks
-- (S.registry.voice_stop) after every voiceOff. 3.7's: retrigger (the only
-- caller of engine.retrigger), extra_note_hit and start_voice's options,
-- which tell the voice_hit hooks once per hit, and the engine factors
-- (set_engine_factor, clear_engine_factor, engine_factor), applied last in
-- with_lfo_offsets. Registers the cleanup step
-- that sends a voiceOff for every running voice (norns has freed the
-- engine by then, so none arrives: the voices stopped with it) and the
-- budget's.

return function(S)
  local M = {}
  local NUM_VOICES = S.constants.NUM_VOICES
  local NUM_MOD_SLOTS = S.constants.NUM_MOD_SLOTS

  -- Convert a Lua mod source (0 = none, 1..NUM_VOICES = voice number) to the
  -- engine's 0-indexed form (-1 = none, 0..NUM_VOICES-1 = voice index)
  local function engine_mod_source(source)
    if source == 0 then return -1 end
    return source - 1
  end

  -- Param -> engine. A param action stores its value and calls
  -- send_param_to_engine(id, value), which adds the offsets modulating that
  -- param (the matrix's, an LFO's home routing among them, and the macros'
  -- LFO extras), so an edit (or the drift, a mutation, a scene fade) never
  -- sends the plain value under a running LFO. The LFOs and the matrix drive
  -- the engine through the same path (send_engine_value). engine_senders[id]
  -- holds the engine call for a param (gated on the voice running where the
  -- engine needs that). engine_param_values remembers the last value sent per
  -- param, so a command that carries several params (setFilter, setDelay,
  -- setReverb, grain density x master density) sends the others as the engine
  -- has them: an LFO on filter res and one on filter freq do not undo each
  -- other.
  S.engine_senders = {}
  S.engine_param_values = {}

  -- The value the engine last got for a param (its stored value until sent)
  function engine_param_value(param_id)
    local value = S.engine_param_values[param_id]
    if value == nil then return params:get(param_id) end
    return value
  end

  -- 3.4's modulation state (design §0.1), local to this module and reached
  -- through the functions below: per param id, the base override a step
  -- lock or note holds (the sequencer's; nil: the stored value), and the
  -- extra offsets, per param id {source_key = offset in the param's units}
  local base_overrides = {}
  local extra_offsets = {}
  -- 3.7's (design §0.3): per param id, the factors on the value the engine
  -- gets, {key = factor} (set_engine_factor)
  local engine_factors = {}

  -- The product of every key's factor on param_id, 1 with none
  local function engine_factor(param_id)
    local product = 1
    for _, factor in pairs(engine_factors[param_id] or {}) do product = product * factor end
    return product
  end

  -- value times the param's factors, value itself with none
  local function factored(param_id, value)
    if engine_factors[param_id] == nil then return value end
    return value * engine_factor(param_id)
  end

  -- value plus every extra offset on param_id (the matrix's, which sums the
  -- LFOs' home routings with the R routings, and the macros' LFO extras),
  -- clamped once to the range; value itself when nothing modulates it. A
  -- base override set on the param takes value's place (a step lock holds
  -- the engine there). The param's engine factors multiply the result
  -- last, after the clamp, so a factor can take the engine past the
  -- param's range (3.7). The name is 3.4's: the LFOs' offsets come through
  -- the matrix since the groundwork before 3.8
  local function with_lfo_offsets(param_id, value)
    local override = base_overrides[param_id]
    if override ~= nil then value = override end
    local extras = extra_offsets[param_id]
    if not extras then return factored(param_id, value) end
    local offset = 0
    for _, extra in pairs(extras) do offset = offset + extra end
    return factored(param_id, util.clamp(value + offset, param_range(param_id)))
  end

  -- A voice param's engine sender (lib/params_setup.lua's synthesis, grain,
  -- buffer and crossmod params and the registered grain keys): its call
  -- runs only while the voice runs (a start sends everything:
  -- M.start_voice). voice_gates keeps, per param id, the voice and the
  -- gated sender, so the send budget can ask whether a send reaches the
  -- engine before it counts it (#642). A sender installed over it later
  -- (another S.engine_senders entry) is no longer gated
  -- 3.8 (package 0d): reaches, optional, a function of no argument: the
  -- sender also sends only while it holds (a synth key while the voice's
  -- type has it), and the budget counts it so
  local voice_gates = {}

  function M.add_voice_sender(voice_idx, param_id, send, reaches)
    local function sender(value)
      if S.voices[voice_idx].active and (reaches == nil or reaches()) then send(value) end
    end
    S.engine_senders[param_id] = sender
    voice_gates[param_id] = {voice = voice_idx, sender = sender, reaches = reaches}
  end

  -- The master density's sender (below): one grainDensity per running voice
  local send_master_density_to_engine

  -- Ids whose sender is not the engine's (the tape's softcut senders, #703):
  -- still called, with the offset value, but they count no engine message,
  -- never wait for the budget and take no round-robin slot
  local not_engine = {}
  function M.mark_not_engine(param_id)
    assert(type(param_id) == "string" and param_id ~= "", "mark_not_engine: an id is a non-empty string")
    not_engine[param_id] = true
  end

  -- Senders shared by several ids may update several stages. Look up the
  -- count by the installed function so a replacement keeps its own cost.
  local sender_costs = {}
  function M.add_counted_sender(param_id, sender, cost)
    S.engine_senders[param_id] = sender
    sender_costs[sender] = cost
  end

  -- How many engine messages a send of the id makes now (what the budget
  -- counts): 0 for an id with no sender (#646) and for a stopped voice's
  -- param (or one its reaches refuses), whose gated sender sends nothing; one per running voice for the
  -- master density (#645); one per changed effective mute (#1574); else 1
  local function engine_messages(param_id)
    local sender = S.engine_senders[param_id]
    if sender == nil or not_engine[param_id] then return 0 end
    local cost = sender_costs[sender]
    if cost then return cost() end
    local gate = voice_gates[param_id]
    if gate ~= nil and sender == gate.sender then
      return (S.voices[gate.voice].active and (gate.reaches == nil or gate.reaches())) and 1 or 0
    end
    if sender == send_master_density_to_engine then
      local running = 0
      for i = 1, NUM_VOICES do
        if S.voices[i].active then running = running + 1 end
      end
      return running
    end
    return 1
  end

  -- Whether a send of the id reaches the engine now
  local function reaches_engine(param_id)
    return engine_messages(param_id) > 0
  end

  -- The send budget (Question 23): every send_engine_value counts the
  -- engine messages it makes (engine_messages) against the current window,
  -- math.floor(util.time() / window_seconds), which never goes back. A
  -- send made while S.deferrable_write is set (the Lua LFOs, morph, gesture
  -- playback, the macros: deferrable(fn)) whose messages the window has no
  -- room left for (messages_per_window) waits as its id's
  -- pending value, the newest winning, and goes first in the next window,
  -- in the order the ids first waited: from S.engine_budget_clock, which
  -- runs only while something waits, or from the first send of that
  -- window, whichever comes first. Every other send goes at once and drops
  -- its id's pending value. A send that reaches no engine (a stopped
  -- voice's param, reaches_engine) never counts and never waits: its value
  -- is recorded at once, as one that reaches the engine would be (#642)
  local ENGINE_BUDGET = S.constants.ENGINE_BUDGET
  S.deferrable_write = false
  S.engine_budget_clock = nil
  -- failed: the ids whose sender raised on a waiting value (reported once)
  -- carry: what the continuous senders that never wait (count_continuous)
  -- counted past this window's budget, which the next window starts with
  local budget = {window = -math.huge, sent = 0, carry = 0, pending = {}, order = {}, failed = {}}

  -- Store a param's value as the engine has it (S.engine_param_values),
  -- the one place it is stored: deliver's and record_as_sent's. A value
  -- that changed is told to the scan (#1302: S.lib.scan.engine_value_changed
  -- acts on a voice's scan or loop, whose rate its estimates read)
  local function store_value(param_id, value)
    local changed = S.engine_param_values[param_id] ~= value
    S.engine_param_values[param_id] = value
    if changed and S.lib.scan then S.lib.scan.engine_value_changed(param_id) end
  end

  -- Record the value as sent, and when it reaches the engine count its
  -- messages and run the param's engine call (none when the value already
  -- went in a start's own messages)
  local function deliver(param_id, value, already_sent)
    local messages = engine_messages(param_id)
    if messages == 0 then
      store_value(param_id, value)
      local sender = not_engine[param_id] and S.engine_senders[param_id]
      if sender and not already_sent then sender(value) end
      return
    end
    budget.sent = budget.sent + messages
    store_value(param_id, value)
    local sender = S.engine_senders[param_id]
    if sender and not already_sent then sender(value) end
  end

  local function drop_pending(param_id)
    if budget.pending[param_id] == nil then return end
    budget.pending[param_id] = nil
    for index, waiting in ipairs(budget.order) do
      if waiting == param_id then table.remove(budget.order, index); break end
    end
  end

  -- What the engine gate lets a continuous send take now (X22, fix round
  -- 2): nothing while its queue holds anything, never the allowance below
  -- its hit floor (S.lib.engine_gate.continuous_room)
  local function gate_room()
    local gate = S.lib.engine_gate
    return gate and gate.continuous_room() or math.huge
  end

  -- The senders that never wait (the notes' flush, the arpeggiator's
  -- lists) that left work at their last LFO step for lack of room: by name
  -- (X22, fix round 2). While one did, the deferrable sends leave them
  -- ENGINE_BUDGET.step_room of the gate's room
  local step_short = {}

  -- A sender that never waits says, at the end of its LFO step, whether it
  -- left work for lack of room (short true) or not
  function M.step_short(name, short)
    assert(type(name) == "string", "step_short: a sender's name")
    step_short[name] = short and true or nil
  end

  -- Whether the window has room for a deferrable send of messages more:
  -- the gate's room first, less ENGINE_BUDGET.step_room while a sender that
  -- never waits is short of room (step_short), then the budget's. An empty
  -- window takes any send the gate has room for, so one larger than a whole
  -- window costs that window and never blocks the flush
  local function window_has_room(messages)
    local kept = next(step_short) ~= nil and ENGINE_BUDGET.step_room or 0
    if gate_room() - kept < messages then return false end
    return budget.sent == 0 or budget.sent + messages <= ENGINE_BUDGET.messages_per_window
  end

  -- The waiting values, oldest first, as far as the window's budget goes
  -- (one whose messages do not fit stops the flush: the order is kept).
  -- Each goes on its own: a sender that raises is reported once per param
  -- ("strata: engine send <id> failed: <error>") and the rest still go, so
  -- the flush clock never dies with values waiting and the send that
  -- opened the window never carries another param's error (#637)
  local function flush_pending()
    while #budget.order > 0 and window_has_room(engine_messages(budget.order[1])) do
      local param_id = table.remove(budget.order, 1)
      local value = budget.pending[param_id]
      budget.pending[param_id] = nil
      local sent, failure = xpcall(function() deliver(param_id, value) end, with_traceback)
      if not sent and not budget.failed[param_id] then
        budget.failed[param_id] = true
        print("strata: engine send " .. param_id .. " failed: " .. tostring(failure))
      end
    end
  end

  -- What window starts with of the continuous senders' carry (X22): a
  -- window's budget of it a window passed since, never more than one
  -- window's budget, so a window's sends pay it back
  local function carried_into(window)
    local passed = window - budget.window - 1
    local carried = passed > 0 and budget.carry - passed * ENGINE_BUDGET.messages_per_window or budget.carry
    return math.min(math.max(0, carried), ENGINE_BUDGET.messages_per_window)
  end

  -- Move to window (never back): a new window's count starts at what the
  -- continuous senders carried into it (0 without) and its first sends are
  -- the waiting values
  local function enter_window(window)
    if window <= budget.window then return end
    budget.sent = carried_into(window)
    budget.carry = 0
    budget.window = window
    flush_pending()
  end

  -- The engine gate's windows (#1391): the same tolerance, so the flush
  -- clock's wake at a window's start counts in that window, in the gate's
  -- count as in the budget's
  local function current_window()
    return math.floor(util.time() / ENGINE_BUDGET.window_seconds + S.constants.ENGINE_GATE.window_tolerance)
  end

  -- Start the flush clock if it is not running: it sleeps to the next
  -- window's start, enters it and sends what waits, until nothing does.
  -- It is never canceled while the script runs (#654): matron may have
  -- posted its resume when a send empties the waiting list (another clock
  -- of its tick, delivered first), and norns' clock.resume raises on a
  -- canceled coroutine. So it ends at its own wake, once it finds nothing
  -- waiting; a value that waits meanwhile is this clock's, sent at that
  -- wake, the next window's start (never a second clock)
  local function start_budget_clock()
    if S.engine_budget_clock then return end
    S.engine_budget_clock = clock.run(function()
      while #budget.order > 0 do
        local next_window = math.max(current_window(), budget.window) + 1
        clock.sleep(math.max(0, next_window * ENGINE_BUDGET.window_seconds - util.time()))
        enter_window(math.max(current_window(), next_window))
      end
      S.engine_budget_clock = nil
    end)
  end

  -- Send now, whatever S.deferrable_write says: counted, dropping the id's
  -- pending value (older than this one)
  local function send_now(param_id, value, already_sent)
    enter_window(current_window())
    drop_pending(param_id)
    deliver(param_id, value, already_sent)
  end

  -- Send a param's value to the engine (one path for every value), within
  -- the budget (a send that reaches no engine goes at once, uncounted)
  local function send_engine_value(param_id, value)
    local messages = S.deferrable_write and engine_messages(param_id) or 0
    if messages > 0 then
      enter_window(current_window())
      if not window_has_room(messages) then
        if budget.pending[param_id] == nil then table.insert(budget.order, param_id) end
        budget.pending[param_id] = value
        start_budget_clock()
        return
      end
    end
    send_now(param_id, value)
  end

  -- Run fn with S.deferrable_write set: its sends may wait for the next
  -- window. The flag comes back as it was, even when fn raises (the error
  -- is raised again, with its traceback). fn never yields (no clock.sleep
  -- or clock.sync inside it): the flag would stay set across the wait, and
  -- a hand edit made meanwhile would be deferred. A caller that waits
  -- sleeps outside deferrable and wraps each burst of writes
  function M.deferrable(fn)
    local outer = S.deferrable_write
    S.deferrable_write = true
    local ran, run_error = xpcall(fn, with_traceback)
    S.deferrable_write = outer
    if not ran then error(run_error, 0) end
  end

  -- The value the engine has or will have for the id: the one waiting in
  -- the budget when there is one, else the one it last received (nil when
  -- neither). A compare that decides whether to send reads this, never
  -- S.engine_param_values alone (#591)
  function M.expected_value(param_id)
    local waiting = budget.pending[param_id]
    if waiting ~= nil then return waiting end
    return S.engine_param_values[param_id]
  end

  -- Record the id as sent with value and drop its waiting value, as a
  -- delivered send does, sending nothing and counting nothing: for a send
  -- that carries the id in another id's command (#965: the engine params'
  -- PSET hook records every param of a group it changed, then sends the
  -- group's command once). The one writer of S.engine_param_values outside
  -- this module's own sends
  function M.record_as_sent(param_id, value)
    drop_pending(param_id)
    store_value(param_id, value)
  end

  -- Count n engine messages (a whole number, at least 0) a module sent
  -- itself, outside send_engine_value (3.5's notes, design §6.4), in the
  -- current window, as deliver counts a send (a new window first, with its
  -- waiting values). Defers nothing and sends nothing: the deferrable sends
  -- make room. Anything else raises
  function M.count_sends(n)
    if type(n) ~= "number" or n ~= n or n < 0 or n == math.huge or n % 1 ~= 0 then
      error("count_sends: a whole number of messages, at least 0, not " .. tostring(n), 2)
    end
    if n == 0 then return end
    enter_window(current_window())
    budget.sent = budget.sent + n
  end

  -- The room a continuous sender that never waits has now (X22: the notes'
  -- flush, the arpeggiator's lists at an LFO step): this window's budget
  -- and the next one's, less what the window has counted, and never more
  -- than the engine gate lets continuous sends take (fix round 2: none
  -- while its queue holds anything, never its allowance below the hit
  -- floor). What it sends past this window's budget (count_continuous) is
  -- carried into the next window, whose deferrable sends wait for it, so
  -- every continuous send together stays within messages_per_window a
  -- window, sustained, and backs off whenever hits need more; an expression
  -- or a list the room leaves out is due at a later step with its newest
  -- values, never queued
  function M.continuous_room()
    enter_window(current_window())
    return math.min(math.max(0, 2 * ENGINE_BUDGET.messages_per_window - budget.sent), gate_room())
  end

  -- Count n messages (a whole number, at least 0) a continuous sender sent
  -- within continuous_room, as count_sends counts, carrying what passes
  -- this window's budget into the next window
  function M.count_continuous(n)
    if type(n) ~= "number" or n ~= n or n < 0 or n == math.huge or n % 1 ~= 0 then
      error("count_continuous: a whole number of messages, at least 0, not " .. tostring(n), 2)
    end
    if n == 0 then return end
    enter_window(current_window())
    local over = math.max(0, budget.sent - ENGINE_BUDGET.messages_per_window)
    budget.sent = budget.sent + n
    budget.carry = budget.carry + math.max(0, budget.sent - ENGINE_BUDGET.messages_per_window) - over
  end

  -- For tests: this window's sends and the ids waiting
  function M.budget_state()
    local sent = budget.sent
    local window = current_window()
    if window > budget.window then sent = carried_into(window) end
    return {sent = sent, pending = #budget.order}
  end

  -- A value waits only while the flush clock runs (it may run on with
  -- nothing waiting, to its next wake, where it ends), the clock is a live
  -- coroutine, and every waiting id has a value (#654)
  S.register_invariant("engine budget", function()
    if #budget.order > 0 and S.engine_budget_clock == nil then
      return #budget.order .. " values wait but no flush clock runs"
    end
    local thread = S.engine_budget_clock and clock.threads and clock.threads[S.engine_budget_clock]
    if S.engine_budget_clock and type(thread) == "thread" and coroutine.status(thread) == "dead" then
      return "the flush clock " .. tostring(S.engine_budget_clock) .. " has ended"
    end
    for _, param_id in ipairs(budget.order) do
      if budget.pending[param_id] == nil then return param_id .. " waits with no value" end
    end
  end)

  -- Cancel the flush clock; what waits is never sent (norns has freed the
  -- engine by then, #461)
  S.register_cleanup(S.constants.CLEANUP_ORDER.engine_budget, function()
    budget.pending, budget.order = {}, {}
    if S.engine_budget_clock then
      clock.cancel(S.engine_budget_clock)
      S.engine_budget_clock = nil
    end
  end)

  -- A param's stored value, as modulated (with_lfo_offsets). Always sends.
  function send_param_to_engine(param_id, value)
    send_engine_value(param_id, with_lfo_offsets(param_id, value))
  end

  -- The base override (the sequencer's step locks and notes, its one user;
  -- an LFO on a macro moves extra offsets instead): while one is set the
  -- engine starts from it instead of the stored value, which keeps
  -- changing underneath (a param action's send is held under it). Setting
  -- and clearing send at once. Only a hand edit of the param clears it (the
  -- touch hook below), never the drift, morph, a macro or gesture playback
  local function send_base(param_id)
    send_engine_value(param_id, with_lfo_offsets(param_id, params:get(param_id)))
  end

  -- The value is a finite number: anything else raises, naming the param
  -- (a caller clears with clear_base_override)
  function M.set_base_override(param_id, value)
    if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
      error("set_base_override: " .. tostring(param_id) .. "'s override is a finite number, not " .. tostring(value), 2)
    end
    local started = base_overrides[param_id] == nil
    base_overrides[param_id] = value
    send_base(param_id)
    -- VOICE marks the row while one holds it (#882): a redraw when one
    -- comes or goes, never for a held one's new value (no arc ring shows it)
    if started then S.lib.ui_frame.request_screen_redraw() end
  end

  function M.clear_base_override(param_id)
    if base_overrides[param_id] == nil then return end
    base_overrides[param_id] = nil
    send_base(param_id)
    S.lib.ui_frame.request_screen_redraw()
  end

  -- Whether a base override holds the param (#882: VOICE marks its row);
  -- read from base_overrides at each call
  function M.is_overridden(param_id)
    return base_overrides[param_id] ~= nil
  end

  -- The value the engine starts from: the override, else the stored value
  function M.engine_base_value(param_id)
    local override = base_overrides[param_id]
    if override ~= nil then return override end
    return params:get(param_id)
  end

  S.register_param_touch(function(param_id) M.clear_base_override(param_id) end)

  -- An extra offset on a Lua destination, in the param's units (nil
  -- clears): summed with the others in with_lfo_offsets and clamped once
  -- with them. Sends nothing: the source sends the param when it moves
  function M.set_extra_offset(source_key, param_id, offset)
    local extras = extra_offsets[param_id]
    if offset == nil then
      if extras then
        extras[source_key] = nil
        if next(extras) == nil then extra_offsets[param_id] = nil end
      end
      return
    end
    if not extras then
      extras = {}
      extra_offsets[param_id] = extras
    end
    extras[source_key] = offset
  end

  -- An engine factor (3.7, design §0.3; tempo follow's on buf_scan): the
  -- engine gets the value with its offsets, clamped, times the product of
  -- every key's factor (with_lfo_offsets); the stored param never changes.
  -- factor is a finite number above 0, else it raises; 1 or nil clears the
  -- key's. Setting or clearing one resends the param, as a base override
  -- does (send_base)
  function M.clear_engine_factor(key, param_id)
    local factors = engine_factors[param_id]
    if factors == nil or factors[key] == nil then return end
    factors[key] = nil
    if next(factors) == nil then engine_factors[param_id] = nil end
    send_base(param_id)
  end

  function M.set_engine_factor(key, param_id, factor)
    if key == nil then error("set_engine_factor: a factor needs a key", 2) end
    if factor == nil or factor == 1 then
      M.clear_engine_factor(key, param_id)
      return
    end
    if type(factor) ~= "number" or factor ~= factor or factor <= 0 or factor == math.huge then
      error("set_engine_factor: " .. tostring(param_id) .. "'s factor is a finite number above 0, not "
        .. tostring(factor), 2)
    end
    engine_factors[param_id] = engine_factors[param_id] or {}
    engine_factors[param_id][key] = factor
    send_base(param_id)
  end

  M.engine_factor = engine_factor

  -- sync_voice_values_to_engine sends a voice's stored values: forget what
  -- was sent for its params before, and every value of theirs still
  -- waiting for the budget (older than what the sync sends)
  local function forget_sent_voice_values(voice_idx)
    local prefix = "v" .. voice_idx .. "_"
    for param_id in pairs(S.engine_param_values) do
      if param_id:sub(1, #prefix) == prefix then
        S.engine_param_values[param_id] = nil
      end
    end
    for index = #budget.order, 1, -1 do
      local param_id = budget.order[index]
      if param_id:sub(1, #prefix) == prefix then drop_pending(param_id) end
    end
  end

  -- A start's value for a param (#632): while a base override, an extra
  -- offset or an engine factor is held on it, the value with them
  -- (with_lfo_offsets), so the start's first value is the one the engine
  -- should play; else the stored value, as before 3.4. carried notes each
  -- modulated value sent, so the start's resend only records it
  local function start_value(carried, param_id, value)
    if base_overrides[param_id] == nil and extra_offsets[param_id] == nil and engine_factors[param_id] == nil then
      return value
    end
    value = with_lfo_offsets(param_id, value)
    carried[param_id] = value
    return value
  end

  -- The end of a voice's sync and start: a sync's own sends carry the
  -- stored values, so every param of the voice that holds a base override,
  -- an extra offset or an engine factor is sent again with them
  -- (with_lfo_offsets), at once
  -- (never deferred), in id order. A start's own sends already carried
  -- them (carried: start_value's), which are only recorded as sent, so
  -- nothing it sent before voiceOn follows it again. Sends nothing while
  -- none is held
  local function resend_modulated_voice_params(voice_idx, carried)
    local prefix = "v" .. voice_idx .. "_"
    local ids, listed = {}, {}
    for _, held in ipairs({base_overrides, extra_offsets, engine_factors}) do
      for param_id in pairs(held) do
        if param_id:sub(1, #prefix) == prefix and not listed[param_id] then
          listed[param_id] = true
          ids[#ids + 1] = param_id
        end
      end
    end
    table.sort(ids)
    for _, param_id in ipairs(ids) do
      local value = with_lfo_offsets(param_id, params:get(param_id))
      send_now(param_id, value, carried ~= nil and carried[param_id] == value)
    end
  end

  -- Effects chain (filter -> delay -> reverb -> master). Each filter, delay or
  -- reverb param sends its whole command, with the values the engine has for
  -- the others.
  local function send_filter_to_engine()
    engine.setFilter(engine_param_value("filter_freq"), engine_param_value("filter_res"),
      engine_param_value("filter_type") - 1, engine_param_value("filter_mix"))
  end

  -- The delay's one sender (3.7): its time is S.lib.delay_sync's (the
  -- division at the tempo while synced, else delay_time), its fourth value
  -- the ping-pong amount. While a scene applies (S.scene_recall_in_progress)
  -- it only holds the send: the scene's other delay settings are not all in
  -- place yet, so S.lib.delay_sync's scene-applied hook sends it once with
  -- every one of them as apply_entries ends, never a mix of old and new
  local function send_delay_to_engine()
    if S.scene_recall_in_progress then
      S.lib.delay_sync.hold()
      return
    end
    local time = S.lib.delay_sync.time()
    engine.setDelay(time, engine_param_value("delay_feedback"), engine_param_value("delay_mix"),
      engine_param_value("delay_pingpong"))
    S.lib.delay_sync.sent(time)
  end

  -- The reverb's one sender: its level (a return level since 3.8), size,
  -- damping and how much of the delay's return it takes (3.8's
  -- delay_to_reverb, lib/voice_mix.lua)
  local function send_reverb_to_engine()
    engine.setReverb(engine_param_value("reverb_mix"), engine_param_value("reverb_size"),
      engine_param_value("reverb_damp"), engine_param_value("delay_to_reverb"))
  end

  -- Master density scales every running voice's grain rate: one message
  -- per running voice, as the budget counts it (engine_messages, which
  -- declares this local): its grain density, or in 3.8's overlap mode
  -- (S.lib.grain.overlap) its overlap, which the engine divides by the
  -- size (ruling 35: the engine has no master density of its own)
  function send_master_density_to_engine(density)
    for i = 1, NUM_VOICES do
      if S.voices[i].active then
        if S.lib.grain.overlap(i) then
          engine.setGrainParam(i - 1, "grainOverlap", engine_param_value("v" .. i .. "_grain_overlap") * density)
        else
          engine.setGrainParam(i - 1, "grainDensity", engine_param_value("v" .. i .. "_grain_density") * density)
        end
      end
    end
  end

  S.engine_senders.master_density = send_master_density_to_engine
  S.engine_senders.filter_type = send_filter_to_engine
  S.engine_senders.filter_freq = send_filter_to_engine
  S.engine_senders.filter_res = send_filter_to_engine
  S.engine_senders.filter_mix = send_filter_to_engine
  S.engine_senders.delay_time = send_delay_to_engine
  S.engine_senders.delay_feedback = send_delay_to_engine
  S.engine_senders.delay_mix = send_delay_to_engine
  S.engine_senders.reverb_mix = send_reverb_to_engine
  S.engine_senders.reverb_size = send_reverb_to_engine
  S.engine_senders.reverb_damp = send_reverb_to_engine
  S.engine_senders.delay_to_reverb = send_reverb_to_engine
  S.engine_senders.drift_amount = function(value) engine.setMasterDrift(value) end

  -- #1391: the engine gate's global repair: the filter, delay and reverb
  -- (each sender sends its whole command) and the drift, from the params
  S.register_engine_resend({name = "effects", fn = function()
    for _, id in ipairs({"filter_freq", "delay_time", "reverb_mix", "drift_amount"}) do
      if params.lookup[id] then send_param_to_engine(id, params:get(id)) end
    end
  end})

  -- The source each voice's engine has (what engine.setGrainSource last
  -- sent), per voice. A running voice whose source changes gets a new
  -- grain synth, so the grain-restart hooks run (S.registry.grain_restart)
  -- (lives in this load's constructor, on the fresh S: a script reload resets it)
  local sent_sources = {}

  -- The grain-restart hooks, each told the voice and why it runs (#909):
  -- reason "start" (start_voice, after its voiceOn, the voice not yet
  -- marked running), "source" (a running voice's source switch) or
  -- "repair" (#1869: resend_voice's voiceOn on a voice that never stopped,
  -- which needs what voiceOn resets and keeps every mark of Lua's). A
  -- hook reads the reason, never voice.active (a structure test). At a
  -- switch or a repair each is contained, as the voice-stop hooks are
  -- (#910): one that raises is printed once per distinct message and the
  -- next still runs, so the rest is still sent. A start runs them bare,
  -- inside its own rollback (#382), so a raise there undoes the start and
  -- is raised
  local grain_restart_errors = {}
  local function run_grain_restart_hooks(voice_idx, reason)
    for index, hook in ipairs(S.registry.grain_restart) do
      if reason == "start" then
        hook(voice_idx, reason)
      else
        S.lib.ui_frame.contained_call(grain_restart_errors, index, "grain restart hook", hook, voice_idx, reason)
      end
    end
  end

  -- Every engine.setGrainSource goes through here, so the remembered source
  -- stays true. The same source again, or a stopped voice's change, runs no
  -- hook (a stopped voice has no grain synth; voiceOn builds the right one)
  function M.send_grain_source(voice_idx)
    local source = S.voices[voice_idx].source
    engine.setGrainSource(voice_idx - 1, source - 1)
    local changed = sent_sources[voice_idx] ~= source
    sent_sources[voice_idx] = source
    if changed and S.voices[voice_idx].active then run_grain_restart_hooks(voice_idx, "source") end
  end

  -- 3.8 (package 0d): the one caller of engine.setVoiceType: the voice's
  -- current type (S.lib.types.of), 0-based, as the engine's voiceTypeDefs
  -- order is the registry's. The v<i>_type action sends it always (a
  -- stopped voice's engine side records it), a start right after the source
  function M.send_voice_type(voice_idx)
    engine.setVoiceType(voice_idx - 1, S.lib.types.of(voice_idx).index - 1)
  end

  -- The voice-stop hooks (S.registry.voice_stop, 3.5), run after each
  -- engine.voiceOff that stops a voice, with the voice (a stopped voice's
  -- repair, resend_voice, stops none and runs none). Each is protected,
  -- as the LFO step hooks are: one that raises is printed with its
  -- traceback once per distinct message per hook (contained_call) and the
  -- next still runs, so no hook breaks a stop (its redraws, a failed
  -- start's own error, the other voices' voiceOffs and later cleanup steps)
  local voice_stop_errors = {}
  local function run_voice_stop_hooks(voice_idx)
    for index, hook in ipairs(S.registry.voice_stop) do
      S.lib.ui_frame.contained_call(voice_stop_errors, index, "voice stop hook", hook, voice_idx)
    end
  end

  -- 3.7's hit (design §0.2, plan ruling 12): the voice_hit hooks
  -- (S.registry.voice_hit, read at each use) are told once per hit, each
  -- with its own copy of info = {velocity, source, slot, gate_seconds}, in
  -- registration order and contained (contained_call: one that raises is
  -- printed once per distinct message and the next still runs). A hit is a
  -- retrigger (M.retrigger), a played extra note's start (M.extra_note_hit)
  -- and a start no retrigger follows (M.start_voice)
  local voice_hit_errors = {}
  local function tell_voice_hit(voice_idx, velocity, source, slot, gate_seconds)
    for _, hook in ipairs(S.registry.voice_hit) do
      local info = {velocity = velocity, source = source, slot = slot, gate_seconds = gate_seconds}
      S.lib.ui_frame.contained_call(voice_hit_errors, hook.name, "voice hit hook", hook.hit, voice_idx, info)
    end
  end

  local HIT_SOURCES = {step = true, note = true, action = true}
  local function valid_voice(voice_idx)
    return type(voice_idx) == "number" and voice_idx % 1 == 0 and voice_idx >= 1 and voice_idx <= NUM_VOICES
  end

  -- The only caller of engine.retrigger: accent voice_idx at velocity (0-1)
  -- and tell the hooks. source is "step", "note" or "action" (anything else
  -- raises); gate_seconds is the hit's gate length where the caller knows
  -- it (a gated voice's step), else nil. A voice outside 1..NUM_VOICES is
  -- left alone
  function M.retrigger(voice_idx, velocity, source, gate_seconds)
    if not HIT_SOURCES[source] then
      error("retrigger: a source is step, note or action, not " .. tostring(source), 2)
    end
    if not valid_voice(voice_idx) then return end
    engine.retrigger(voice_idx - 1, velocity)
    tell_voice_hit(voice_idx, velocity, source, 1, gate_seconds)
  end

  -- A played extra note's start in slot 2..NOTE_SLOTS (lib/notes.lua's
  -- start_extra, unless the note is a step's chord's): a hit, source "note".
  -- 3.7: the sequencer's overlap step whose hit is its slice's in an extra
  -- slot (the own note's slice ringing) passes source "step" and its gate length
  function M.extra_note_hit(voice_idx, slot, velocity, gate_seconds, source)
    if not valid_voice(voice_idx) then return end
    if type(slot) ~= "number" or slot % 1 ~= 0 or slot < 2 or slot > S.constants.NOTE_SLOTS then return end
    tell_voice_hit(voice_idx, velocity, HIT_SOURCES[source] and source or "note", slot, gate_seconds)
  end

  -- options.retrigger_follows (start_voice's): true where a retrigger
  -- always follows the start, which is then that retrigger's one hit
  function toggle_voice(voice_idx, options)
    if voice_idx < 1 or voice_idx > NUM_VOICES then return end
    local voice = S.voices[voice_idx]
    
    if voice.active then
      engine.voiceOff(voice_idx - 1)
      voice.active = false
      run_voice_stop_hooks(voice_idx)
    else
      M.start_voice(voice_idx, options)
    end

    update_voice_list()
    request_redraw()
    grid_redraw()
  end

  -- The lock's one writer (#917): set voice_idx's lock (S.locked) to
  -- locked and, only when that changed it, run the lock hooks
  -- (S.registry.lock_change, fn(voice_idx, locked)) once each, in
  -- registration order. Each is contained, as the other hooks are (#910):
  -- one that raises is printed once per distinct message and the next still
  -- runs. A voice outside 1..NUM_VOICES or a locked that is no boolean does
  -- nothing. Redraws are the caller's
  local lock_change_errors = {}
  function M.set_locked(voice_idx, locked)
    if not valid_voice(voice_idx) or type(locked) ~= "boolean" then return end
    if S.locked[voice_idx] == locked then return end
    S.locked[voice_idx] = locked
    for index, hook in ipairs(S.registry.lock_change) do
      S.lib.ui_frame.contained_call(lock_change_errors, index, "lock change hook", hook, voice_idx, locked)
    end
  end

  -- Flip a voice's lock through set_locked, then redraw
  function toggle_lock(voice_idx)
    if not valid_voice(voice_idx) then return end
    M.set_locked(voice_idx, not S.locked[voice_idx])
    update_voice_list()
    request_redraw()
    grid_redraw()
  end

  -- A registered record's grain key (one of a record's grain_keys: an
  -- engine name, or {name, value = fn}), a stored value and the voice: the
  -- setGrainParam name and the value to send (3.9: value is called with the
  -- value and the voice, fn(x, voice_idx))
  local function grain_key_message(grain_key, value, voice_idx)
    if type(grain_key) == "table" then
      return grain_key.name, grain_key.value and grain_key.value(value, voice_idx) or value
    end
    return grain_key, value
  end

  -- A part's value for a voice param: the stored value for a sync (carried
  -- nil), a start's value (start_value) for a start
  local function part_value(carried, voice_idx, key, value)
    if not carried then return value end
    return start_value(carried, "v" .. voice_idx .. "_" .. key, value)
  end

  -- One entry of a voice's engine parts (S.lib.params_setup's
  -- voice_engine_parts): its key's stored value (a start's carries the
  -- param's override and offsets unless the entry says carry = false),
  -- through the entry's value conversion, as setGrainParam, setVoiceParam
  -- or the entry's own send. A keyless entry sends no value
  local function send_part_entry(voice_idx, entry, carried)
    local value
    if entry.key ~= nil then
      value = S.voices[voice_idx].values[entry.key]
      if entry.carry ~= false then value = part_value(carried, voice_idx, entry.key, value) end
      if entry.value then value = entry.value(value, voice_idx) end
    end
    if entry.grain then
      engine.setGrainParam(voice_idx - 1, entry.grain, value)
    elseif entry.voice then
      engine.setVoiceParam(voice_idx - 1, entry.voice, value)
    else
      entry.send(voice_idx, value)
    end
  end

  -- Every part's entries of one kind ("kept" or "voice_level"), part by part
  local function send_parts(voice_idx, parts, kind, carried)
    for _, part in ipairs(parts) do
      for _, entry in ipairs(part[kind]) do send_part_entry(voice_idx, entry, carried) end
    end
  end

  -- A running voice's whole state after its source (a source switch, which
  -- sends the source itself, and a scene recall): per part, in the parts'
  -- order (synth, grain, crossmod, bend, then each registered record), its
  -- voice-level entries, then its kept ones, then the modulated params
  -- again. An ordinary source sync can reuse confirmed inherited values
  -- in these built-in parts. The registered hooks and the modulated sends
  -- still run. A start sends the full state in its own order (M.start_voice).
  -- These names belong to registered built-in records. The generated
  -- bend part has no registered name, so its sends stay unconditional.
  local source_sync_parts = {
    synth = true, grain = true, grain_controls = true, variation = true,
    notes = true, scan = true, loops = true, arp = true, crossmod = true,
  }

  function sync_voice_values_to_engine(voice_idx, reason, inherit)
    -- the engine now gets this voice's stored values (LFOs re-apply theirs
    -- on their next step)
    forget_sent_voice_values(voice_idx)
    for _, part in ipairs(S.lib.params_setup.voice_engine_parts(voice_idx, reason)) do
      local function send()
        for _, entry in ipairs(part.voice_level) do send_part_entry(voice_idx, entry) end
        for _, entry in ipairs(part.kept) do send_part_entry(voice_idx, entry) end
      end
      if inherit and source_sync_parts[part.name] then S.lib.engine_gate.source_sync(voice_idx, send) else send() end
    end
    resend_modulated_voice_params(voice_idx)
  end

  -- A start's voiceOn (start_voice's and resend_voice's), with value(key,
  -- stored) and stored(key) the start's. A type without pan (sub) plays it
  -- at 0, its hidden pan unsent (ruling 20)
  local function send_voice_on(voice_idx, value, stored)
    local pan = S.lib.voices.is_synth_key(voice_idx, "pan") and value("pan", stored("pan")) or 0
    engine.voiceOn(voice_idx - 1, value("freq", stored("freq")), value("amp", stored("amp")),
      pan, value("grain_size", stored("grain_size")),
      value("grain_density", stored("grain_density")) * engine_param_value("master_density"),
      value("grain_pitch", stored("grain_pitch")))
  end

  -- Start a stopped voice and mark it running, redrawing nothing:
  -- toggle_voice redraws after it, and a pattern step once for all the
  -- voices it starts (#527). A voice outside 1..NUM_VOICES, or one already
  -- running, is left alone.
  -- The source, the type (3.8) and every part's kept entries (S.lib.params_setup's
  -- voice_engine_parts: the grain values) go first: the engine keeps a stopped
  -- voice's and builds or re-gates its grain synth with them inside voiceOn's
  -- own bundle, so the first grain plays this start's values, never the last
  -- run's (#325). Every value a start sends carries the param's base
  -- override and extra offsets (start_value: a step's locks and note, set
  -- before the start, #632), so the first grain plays them too. voiceOn
  -- carries the values just sent, and every part's voice-level entries follow it.
  -- The grain-restart hooks run after voiceOn, told "start", before the
  -- voice is marked running. A send that raises before
  -- voiceOn has started nothing; once voiceOn is sent, a hook or a send
  -- that raises sends voiceOff and raises the error again, so the engine
  -- and voice.active always agree (#382). A start that took effect is a
  -- hit (3.7): after its sends it tells the voice_hit hooks (velocity 1,
  -- source "start", slot 1), unless options.retrigger_follows is true (a
  -- note that starts a stopped voice, a gated voice's first step: their
  -- retrigger is the hit)
  function M.start_voice(voice_idx, options)
    if not valid_voice(voice_idx) then return end
    local voice = S.voices[voice_idx]
    if voice.active then return end
    local carried = {}  -- param id -> the modulated value the start sent (start_value)
    local function value(key, stored) return part_value(carried, voice_idx, key, stored) end
    local function stored(key) return voice.values[key] end
    local parts = S.lib.params_setup.voice_engine_parts(voice_idx)
    forget_sent_voice_values(voice_idx)
    -- not running yet, so no restart hook runs here
    M.send_grain_source(voice_idx)
    M.send_voice_type(voice_idx)
    send_parts(voice_idx, parts, "kept", carried)
    send_voice_on(voice_idx, value, stored)
    local started, start_error = xpcall(function()
      -- voiceOn built the synths for the source the engine has recorded
      run_grain_restart_hooks(voice_idx, "start")
      send_parts(voice_idx, parts, "voice_level", carried)
    end, with_traceback)
    if not started then
      engine.voiceOff(voice_idx - 1)
      run_voice_stop_hooks(voice_idx)
      -- level 0: the message already carries its traceback
      error(start_error, 0)
    end
    voice.active = true
    -- the overridden and offset params: recorded as sent (the start carried
    -- them), or sent last when a hook changed one meanwhile
    resend_modulated_voice_params(voice_idx, carried)
    if not (options and options.retrigger_follows) then tell_voice_hit(voice_idx, 1, "start", 1) end
  end

  -- #1391: the engine gate's repair of a voice the engine missed commands
  -- of. A running voice gets a start's whole set again, in a start's
  -- order (the source, the type, the kept values, voiceOn, which re-gates
  -- and never stacks, the grain restart hooks, the voice-level values, the
  -- modulated params), and stays running; no hit is told. A stopped voice
  -- gets voiceOff, then its source, type and kept values. #1869: a repair
  -- is no start or stop for Lua's books: the records' syncs and the grain
  -- restart hooks are told "repair" (the hooks contained), and a stopped
  -- voice's repair runs no stop hook (it stopped before, and they ran then)
  function M.resend_voice(voice_idx)
    if not valid_voice(voice_idx) then return end
    local voice = S.voices[voice_idx]
    local parts = S.lib.params_setup.voice_engine_parts(voice_idx, "repair")
    -- what the engine may have missed is not what Lua recorded as sent:
    -- each owner's per-voice resend (S.register_engine_resend with voice)
    -- forgets its record, so the set below sends it, and sends what no set
    -- carries (the matrix's fast offsets, which the engine keeps through
    -- voiceOn), each contained
    for _, record in ipairs(S.registry.engine_resend) do
      if record.voice then
        local ok, problem = xpcall(function() record.fn(voice_idx) end, with_traceback)
        if not ok then
          print("strata: engine check: voice " .. voice_idx .. "'s resend of " .. record.name .. " failed: " .. tostring(problem))
        end
      end
    end
    if not voice.active then
      engine.voiceOff(voice_idx - 1)
      forget_sent_voice_values(voice_idx)
      M.send_grain_source(voice_idx)
      M.send_voice_type(voice_idx)
      send_parts(voice_idx, parts, "kept", {})
      return
    end
    local carried = {}
    local function value(key, stored) return part_value(carried, voice_idx, key, stored) end
    local function stored(key) return voice.values[key] end
    forget_sent_voice_values(voice_idx)
    M.send_grain_source(voice_idx)
    M.send_voice_type(voice_idx)
    send_parts(voice_idx, parts, "kept", carried)
    send_voice_on(voice_idx, value, stored)
    run_grain_restart_hooks(voice_idx, "repair")
    send_parts(voice_idx, parts, "voice_level", carried)
    resend_modulated_voice_params(voice_idx, carried)
  end

  -- A voiceOff for every running voice (after MIDI is detached, so no note
  -- can start one again). norns frees the engine before it calls cleanup()
  -- (Script.clear), so none of these arrives: the voices stopped at once with
  -- the engine, without a release
  S.register_cleanup(S.constants.CLEANUP_ORDER.voices_off, function()
    for i = 1, NUM_VOICES do
      if S.voices[i].active then
        engine.voiceOff(i - 1)
        run_voice_stop_hooks(i)
      end
    end
  end)

  M.engine_mod_source = engine_mod_source
  M.with_lfo_offsets = with_lfo_offsets
  M.send_engine_value = send_engine_value
  M.grain_key_message = grain_key_message
  M.reaches_engine = reaches_engine  -- the LFOs' round robin (lib/lfos.lua, #644)

  return M
end
