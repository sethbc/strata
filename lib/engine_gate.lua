-- lib/engine_gate.lua
-- The engine gate (#1391), S.lib.engine_gate: every engine command goes
-- through it, paced and in order, so a burst never fills sclang's UDP
-- socket (which drops what does not fit: 180224 bytes on norns, its
-- rmem_default, since SuperCollider 3.13 sets no receive buffer; about 210
-- datagrams). At its start step it wraps each entry of norns'
-- engine.commands (lua/core/engine.lua: engine.<name> is that entry's
-- func) once; cleanup puts norns' funcs back. A command goes at once while
-- the allowance has room and nothing waits; otherwise it waits behind the
-- others, in the order sent, for the next windows (ENGINE_GATE). The
-- allowance is a token bucket: a burst of commands_per_window, refilled by
-- refill_per_window each window, below sclang's service rate. Never
-- dropped while the script runs: cleanup drops what still waits (norns has
-- freed the engine by then, #461).
-- Each command sent counts in a bucket (a voice's, the global one or the
-- buffers'); check_seconds after a counted command a check
-- (engine.checkCommands) carries the counts and each slot's loads, and the
-- engine answers on the commandCheck poll with the buckets whose counts
-- differ and the slots whose load number it took from Lua. A differing
-- voice gets its per-voice resends (S.register_engine_resend with voice)
-- and its whole set again (S.lib.engine_sync.resend_voice, its extra notes
-- released first); a differing global bucket runs every registered global
-- resend (S.register_engine_resend without voice; today the effects, engine
-- LFOs, tuning, scale, bypasses, slot gains, scatter, envelope routes,
-- note pool, freezes, shimmer), naming a one-shot it never sends again; a
-- differing buffers' bucket names the span's buffer commands on the
-- console, settles each save of the span as failed
-- (S.lib.buffers.save_lost) and each recording the engine has not reported as lost
-- (S.lib.record.recording_lost; a late report of it revives it, #1414),
-- and retries a current clear, stop or missing file. A recording following
-- an unconfirmed load carries its number, so receiver acceptance decides
-- whether the file still needs repair. Analysis and saves leave it current. See
-- docs/notes/lua/engine-gate.md (Repairs).

return function(S)
  local M = {}
  local GATE = S.constants.ENGINE_GATE
  local NUM_VOICES = S.constants.NUM_VOICES
  local NUM_BUFFERS = S.constants.NUM_BUFFERS
  -- buckets 1..NUM_VOICES are the voices', then the global one, then the buffers'
  local GLOBAL_BUCKET = NUM_VOICES + 1
  local BUFFER_BUCKET = NUM_VOICES + 2
  local NUM_BUCKETS = BUFFER_BUCKET
  -- the answer's fields: number * 2^(8 + buckets) + slots * 2^buckets + buckets
  local SLOT_SHIFT = 2 ^ NUM_BUCKETS
  local NUMBER_SHIFT = SLOT_SHIFT * 2 ^ NUM_BUFFERS
  -- the check's mask argument: the ack's buckets below, Lua's running
  -- voices above (bit NUM_BUCKETS + v - 1 for voice v, #1420)
  local RUN_SHIFT = 2 ^ NUM_BUCKETS
  local ANSWER_POLL = "commandCheck"
  -- a command's arguments i..n, nils kept (no table.unpack in CI's LuaJIT)
  local function unpack(args, i, n)
    if i <= n then return args[i], unpack(args, i + 1, n) end
  end

  local voice_commands, buffer_commands, uncounted = {}, {}, {}
  for _, name in ipairs(GATE.voice_commands) do voice_commands[name] = true end
  for _, name in ipairs(GATE.buffer_commands) do buffer_commands[name] = true end
  for _, name in ipairs(GATE.uncounted_commands) do uncounted[name] = true end
  local one_shots = {}
  for _, name in ipairs(GATE.one_shot_commands) do one_shots[name] = true end

  -- nil for an uncounted command
  local function bucket_of(name, first)
    if uncounted[name] then return nil end
    if voice_commands[name] then
      if type(first) == "number" and first % 1 == 0 and first >= 0 and first < NUM_VOICES then return first + 1 end
      return GLOBAL_BUCKET
    end
    if buffer_commands[name] then return BUFFER_BUCKET end
    return GLOBAL_BUCKET
  end

  -- wrapped: [name] = {entry, original, wrapper} while installed; paced:
  -- false when norns' table was missing or of another shape
  local gate = {wrapped = {}, installed = false, paced = false}
  -- the waiting commands, first..last: {name, original, args, n, bucket}
  local queue = {first = 1, last = 0}
  -- the allowance (a token bucket): tokens left, as of window index
  local window = {index = nil, tokens = 0}
  -- Each plain MIDI wheel can have one bend in the FIFO. Start its next
  -- window from delivery, including when earlier traffic delayed it.
  local wheel_queued, wheel_window = {}, {}
  local counts = {}
  for bucket = 1, NUM_BUCKETS do counts[bucket] = 0 end
  -- Source replacements take these absolute controls from grainControls
  -- and voiceControls (StrataLifecycle.sc). Keep special handlers and
  -- refreshes of the persistent mix and modulation nodes on the wire.
  local inherited_params = {
    setGrainParam = {
      grainSize = true, grainDensity = true, pitchShift = true, posSpread = true, grainMode = true,
      bufPos = true, bufScan = true, windowShape = true, windowSkew = true, grainProb = true,
      overlapOn = true, grainOverlap = true, panSpread = true, loopLength = true, loopStart = true,
      intervalProb = true, panJitter = true, pitchJitter = true, quantize = true, reverseProb = true,
      sizeJitter = true, interval1 = true, interval2 = true, interval3 = true, interval4 = true,
      interval5 = true, interval6 = true, interval7 = true, interval8 = true, intervalCount = true,
      scanMode = true, followRate = true, arpOn = true, arpFold = true,
    },
    setVoiceParam = {
      attackTime = true, releaseTime = true, freq = true, pan = true, bend = true, mod1 = true, mod2 = true,
      noise = true, rq = true, index = true, modFreq = true, ratio = true, fold = true, mod = true,
      drift = true, cutoff = true, res = true, width = true, damping = true, decay = true, excite = true,
      brightness = true,
    },
    setModFreqAmt = {[1] = true, [2] = true, [3] = true},
  }
  local inherited = {}
  for voice = 1, NUM_VOICES do inherited[voice] = {} end
  local confirmed_through = {}
  -- #1929: each voice's last send of each command that restarts or moves
  -- its own scan in the engine (the item, its wired_at once on the wire,
  -- held once a clean check covers it or a repair followed it), and the
  -- total its bucket was last acknowledged at (repaired or given up: the
  -- engine moves its baseline there, so a clean check proves only what went
  -- to the wire after it). A record and a query (own_scan_confirmed): no
  -- send, count or check changes. SCAN_GRAIN_KEYS: the setGrainParam keys
  -- (the own region's pair, t_scanReset, and the speed, span and mode the
  -- phase runs on: StrataPositions.sc's slotScanPhase); SCAN_COMMANDS: the
  -- other commands (a retrigger only on a one-shot voice: positionsHit)
  local SCAN_GRAIN_KEYS = {regionStart = true, regionLength = true, t_scanReset = true, bufScan = true,
    freeze = true, scanHold = true, scrubRate = true, loopStart = true, loopLength = true, scanMode = true}
  local SCAN_COMMANDS = {syncScan = true, setGrainSource = true, voiceOn = true, retrigger = true}
  local scan_sends, acked_through = {}, {}
  local function forget_scan_sends()
    for voice = 1, NUM_VOICES do scan_sends[voice], acked_through[voice] = {}, 0 end
  end
  forget_scan_sends()
  -- The kind an item counts as (nil: it moves no scan)
  local function scan_kind(item)
    if not item.bucket or item.bucket > NUM_VOICES then return nil end
    if item.name == "setGrainParam" then return SCAN_GRAIN_KEYS[item.args[2]] and item.args[2] or nil end
    if not SCAN_COMMANDS[item.name] then return nil end
    if item.name == "retrigger" then
      local scan = S.lib.scan
      if not (scan and scan.mode(item.bucket) == scan.MODE.one_shot) then return nil end
    end
    return item.name
  end
  -- Every recorded item of voice's wired in (after, through] is held
  local function hold_scan_sends(voice, after, through)
    for _, item in pairs(scan_sends[voice]) do
      if item.wired_at and item.wired_at > after and item.wired_at <= through then item.held = true end
    end
  end
  local syncing_source
  local check = {
    number = 0,           -- the last check's number
    outstanding = nil,    -- the check waiting for its answer: {number, sent_at, total, span_end, retries}
    due = nil,            -- when the next check goes (nil: none due)
    ack = {number = 0, mask = 0},  -- the answer acted on and the buckets it repaired
    streak = {},          -- [bucket] = the checks in a row it was repaired at
    total = 0,            -- counted commands sent (a check's own not counted)
  }
  local repairs = 0
  -- the buffer commands sent since the last check that covered them:
  -- each keeps its slot and args, including read-only analyses and saves.
  local buffer_span = {}
  -- Only a change to the slot or its recorder can supersede a repair.
  -- Track the newest submission even while it waits behind other traffic.
  local changes_slot = {loadBuffer = true, clearBuffer = true, stopRecord = true,
    recordBuffer = true, recordBufferRequest = true}
  local last_slot_change = {}
  -- latest managed file per slot: pending (still the slot's selection, so
  -- resent if lost) until a newer change or a covering answer, unanswered
  -- until a covering answer says whether it arrived (#2090)
  local selected_load = {}
  local bound_record = "recordBufferAfterLoad"
  changes_slot[bound_record] = true
  -- the global one-shots sent since the last check that covered them (names)
  local one_shot_span = {}
  local clocks = {flush = nil, check = nil}
  local error_lines = {}

  local function window_index(now)
    return math.floor(now / GATE.window_seconds + GATE.window_tolerance)
  end

  -- Run-time gate settings for the device rig (test/device/section1391.py).
  -- Each script load takes its initial values from ENGINE_GATE.
  M.settings = {commands_per_window = GATE.commands_per_window, refill_per_window = GATE.refill_per_window,
    checks = GATE.checks}

  -- The commands the allowance has room for now: full (the burst) at the
  -- first ask, refill_per_window more for each window since, never past
  -- the burst (a burst of math.huge, the harness's, is no pacing)
  local function room()
    local index = window_index(util.time())
    local burst = M.settings.commands_per_window
    if window.index == nil then
      window.tokens = burst
    elseif index > window.index then
      window.tokens = window.tokens + M.settings.refill_per_window * (index - window.index)
    end
    window.index = math.max(index, window.index or index)
    window.tokens = math.min(window.tokens, burst)
    return window.tokens
  end

  local function waiting() return queue.last - queue.first + 1 end

  local ensure_check_clock

  local function buffer_slot(first)
    if type(first) == "number" and first % 1 == 0 and first >= 0 and first < NUM_BUFFERS then return first + 1 end
  end

  -- One command on the wire: norns' func, then, once it has sent it,
  -- counted (a check's own is not). A func that raises (a nil argument)
  -- sent nothing, so nothing counts: the engine's count and Lua's agree
  local function wire(item)
    item.original(unpack(item.args, 1, item.n))
    window.tokens = window.tokens - 1
    if item.bucket then
      counts[item.bucket] = (counts[item.bucket] + 1) % GATE.count_modulus
      check.total = check.total + 1
      if item.inherited or item.scan or item.name == "loadBuffer" then item.wired_at = check.total end
      if item.name == bound_record then
        local file = selected_load[item.slot]
        if file and file.load_number % GATE.count_modulus == item.args[12] then
          file.last_start_at = check.total
        end
      end
      if item.bucket == BUFFER_BUCKET then buffer_span[#buffer_span + 1] = item end
      if item.bucket == GLOBAL_BUCKET and one_shots[item.name] then one_shot_span[#one_shot_span + 1] = item.name end
      if M.settings.checks and check.due == nil and check.outstanding == nil then
        check.due = util.time() + GATE.check_seconds
        ensure_check_clock()
      end
    end
  end

  -- The waiting commands the window has room for, in order. One that
  -- raises is printed once per message, with its name and a traceback (its
  -- caller has long returned: the line is all that is left of it), and the
  -- rest still go
  local function drain()
    while queue.first <= queue.last and room() > 0 do
      local item = queue[queue.first]
      queue[queue.first] = nil
      queue.first = queue.first + 1
      if item.name == bound_record then item.queued = false end
      local ok, problem = xpcall(function() wire(item) end, debug.traceback)
      if item.wheel then
        wheel_queued[item.wheel] = nil
        wheel_window[item.wheel] = window.index
      end
      if not ok then
        local message = tostring(problem):match("^[^\n]*")
        local key = item.name .. ": " .. message
        if not error_lines[key] then
          error_lines[key] = true
          print("strata: engine gate: queued " .. item.name .. " failed: " .. tostring(problem))
        end
      end
    end
    if queue.first > queue.last then queue.first, queue.last = 1, 0; gate.warned = false end
  end

  -- The flush clock (#654's way): never canceled while the script runs; it
  -- sleeps to the next window's start and ends at a wake that finds nothing
  -- waiting
  local function ensure_flush_clock()
    if clocks.flush then return end
    clocks.flush = S.lib.clocks.run(function(handle)
      while true do
        local next_start = M.next_window_start(util.time())
        if not handle.sleep(math.max(next_start - util.time(), 0)) then return end
        if waiting() == 0 then break end
        drain()
        if waiting() == 0 then break end
      end
      clocks.flush = nil
    end)
  end

  local function submit(item)
    if item.bucket == BUFFER_BUCKET then item.slot = buffer_slot(item.args[1]) end
    -- (#2107) the slot's clear it is (a resend of the latest is the same)
    if item.name == "clearBuffer" and item.slot then item.clear_number = S.buffers[item.slot].clears_sent end
    if queue.first <= queue.last then drain() end
    if queue.first > queue.last and room() > 0 then
      wire(item)
    else
      queue.last = queue.last + 1
      queue[queue.last] = item
      if item.name == bound_record then item.queued = true end
      if not gate.warned and waiting() >= GATE.queue_warning then
        gate.warned = true
        print("strata: engine gate: " .. GATE.queue_warning .. " commands wait; the newest lands about "
          .. math.floor(GATE.queue_warning / M.settings.refill_per_window * GATE.window_seconds * 1000 + 0.5)
          .. " ms late")
      end
      ensure_flush_clock()
    end
    if item.slot and changes_slot[item.name] then
      local prior = selected_load[item.slot]
      last_slot_change[item.slot] = item
      if item.name == "loadBuffer" and S.buffers[item.slot].loads_sent ~= (prior and prior.load_number or 0) then
        item.load_number, item.pending, item.unanswered = S.buffers[item.slot].loads_sent, true, true
        selected_load[item.slot] = item
      elseif item.name ~= bound_record and prior then
        prior.pending = false
      end
    end
  end

  local function covered(voice, item)
    local confirmed = confirmed_through[voice]
    return M.settings.checks and confirmed ~= nil and item ~= nil and item.wired_at ~= nil
      and item.wired_at <= confirmed
  end

  -- Keep a newer value even while it waits, so it can disqualify the
  -- preceding one. An equal resend preserves the earlier receipt.
  local function reuse_source_control(item)
    local voice, name = item.bucket, item.name
    local values = inherited[voice]
    if not values then return false end
    if name == "setGrainSource" then
      item.inherited = true
      values.source = item
    elseif name == "voiceOff" then
      values.source = nil
    elseif name == "voiceOn" then
      -- voiceOn replaces voiceControls and carries these three grain values
      values.setVoiceParam, values.setModFreqAmt = nil, nil
      local grain = values.setGrainParam
      if grain then grain.grainSize, grain.grainDensity, grain.pitchShift = nil, nil, nil end
    else
      local eligible, key = inherited_params[name], item.args[2]
      if eligible and eligible[key] then
        local setters = values[name]
        if not setters then
          setters = {}
          values[name] = setters
        end
        local previous = setters[key]
        if covered(voice, previous) and previous.args[3] == item.args[3] then
          return syncing_source == voice
        end
        item.inherited = true
        setters[key] = item
      end
    end
    return false
  end

  function M.source_confirmed(voice, source)
    local latest = inherited[voice].source
    return covered(voice, latest) and latest.args[2] == source
  end

  -- The built-in parts of an ordinary active source sync opt in for one
  -- voice. Their functions send synchronously, and a failure clears the scope.
  function M.source_sync(voice, send)
    local previous = syncing_source
    syncing_source = voice
    local ok, problem = xpcall(send, debug.traceback)
    syncing_source = previous
    if not ok then error(problem, 0) end
  end

  -- norns' table, when it has the shape lua/core/engine.lua gives it
  local function norns_commands()
    local commands = engine.commands
    if type(commands) ~= "table" then return nil, "norns' engine.commands is missing" end
    local found = false
    for name, entry in pairs(commands) do
      if type(name) ~= "string" or type(entry) ~= "table" or type(entry.func) ~= "function" then
        return nil, "norns' engine.commands has another shape"
      end
      found = true
    end
    if not found then return nil, "norns' engine.commands is empty" end
    return commands
  end

  -- Wrap each command once (a second call wraps nothing). Without norns'
  -- table, or with one of another shape, nothing is wrapped and the
  -- commands go out unpaced: one console line, never an error
  function M.install()
    if gate.installed then return end
    gate.installed = true
    local commands, problem = norns_commands()
    if not commands then
      gate.paced = false
      print("strata: engine gate: " .. problem .. "; engine commands go out unpaced and unchecked")
      return
    end
    gate.paced = true
    for name, entry in pairs(commands) do
      local original = entry.func
      local function wrapper(...)
        local first = ...
        if M.settings.checks and (name == "recordBuffer" or name == "recordBufferRequest") then
          local file = selected_load[buffer_slot(first)]
          local capable = gate.wrapped[bound_record]
          local numbered = name == "recordBufferRequest"
          if file and file.pending and M.wraps(bound_record) and type(engine.commands) == "table"
            and engine.commands[bound_record] == capable.entry
            and capable.entry.fmt == "ifffififfiii"
            and select("#", ...) == (numbered and 10 or 9) then
            local slot, seconds, level, feedback, source, threshold, loop, delay, sent, request = ...
            if not numbered then request = 0 end
            engine.recordBufferAfterLoad(slot, seconds, level, feedback, source, threshold, loop, delay, sent,
              request, numbered and 1 or 0, file.load_number % GATE.count_modulus)
            return
          end
        end
        local item = {name = name, original = original, args = {...}, n = select("#", ...), bucket = bucket_of(name, first)}
        if not reuse_source_control(item) then
          local kind = scan_kind(item)
          if kind then
            item.scan = true
            scan_sends[item.bucket][kind] = item
          end
          submit(item)
        end
      end
      entry.func = wrapper
      gate.wrapped[name] = {entry = entry, original = original, wrapper = wrapper}
    end
  end

  -- norns' funcs back, where the entry still holds Strata's wrapper (a
  -- table norns has built again since is left alone)
  function M.uninstall()
    for name, wrapped in pairs(gate.wrapped) do
      if wrapped.entry.func == wrapped.wrapper then wrapped.entry.func = wrapped.original end
      gate.wrapped[name] = nil
    end
    for voice = 1, NUM_VOICES do inherited[voice] = {} end
    confirmed_through = {}
    forget_scan_sends()
    gate.installed, gate.paced = false, false
  end

  -- Whether engine.<name> goes through the gate now
  function M.wraps(name)
    local wrapped = gate.wrapped[name]
    return wrapped ~= nil and wrapped.entry.func == wrapped.wrapper
  end

  function M.waiting() return waiting() end

  -- Take the wheel's ordinary FIFO turn even behind a burst of hand edits.
  -- Until that command reaches the wire and a new window opens, the MIDI
  -- input keeps the newest sample for its next attempt.
  function M.try_wheel_bend(voice, ratio)
    local index = window_index(util.time())
    if wheel_queued[voice] or (wheel_window[voice] and index <= wheel_window[voice]) then return false end
    local paced = M.wraps("setVoiceParam")
    engine.setVoiceParam(voice - 1, "bend", ratio)
    if paced and waiting() > 0 then
      queue[queue.last].wheel = voice
      wheel_queued[voice] = true
    else
      wheel_window[voice] = paced and window.index or window_index(util.time())
    end
    return true
  end

  function M.next_window_start(now)
    return (window_index(now) + 1) * GATE.window_seconds
  end

  -- What a continuous send may take of the allowance now (X22, fix round
  -- 2: S.lib.engine_sync's budget asks before each continuous send): none
  -- while anything waits, else what lies above ENGINE_GATE.hit_floor, kept
  -- for hits; math.huge while the commands go unpaced (no gate, or the
  -- harness's open burst)
  function M.continuous_room()
    if not gate.paced then return math.huge end
    if waiting() > 0 then return 0 end
    return math.max(0, room() - GATE.hit_floor)
  end
  function M.repairs() return repairs end
  function M.paced() return gate.paced end
  -- Whether a check can answer: paced, with checks on (#2104)
  function M.checked() return gate.paced and M.settings.checks == true end

  -- #2101: whether a check may still say slot's take `number` never
  -- arrived: its command (recordBufferRequest, or the bound record it
  -- became) still waits or went out in a span no answer has covered.
  -- False while the commands go unpaced or unchecked: no verdict will come
  function M.take_unchecked(slot, number)
    if not M.checked() then return false end
    local function is_take(item)
      return item.slot == slot and item.args[10] == number
        and (item.name == "recordBufferRequest" or (item.name == bound_record and item.args[11] == 1))
    end
    for index = queue.first, queue.last do
      if is_take(queue[index]) then return true end
    end
    for _, item in ipairs(buffer_span) do
      if is_take(item) then return true end
    end
    return false
  end

  -- #2133: a take waits for a check's verdict (S.lib.record's fallback):
  -- with no check due or outstanding (none since a check was given up,
  -- check_retries unanswered), one becomes due check_seconds from now, as
  -- after a counted command, so the take's wait ends at an answer and never
  -- waits for the player's next command
  function M.check_for_take()
    if not M.checked() or check.due ~= nil or check.outstanding ~= nil then return end
    check.due = util.time() + GATE.check_seconds
    ensure_check_clock()
  end

  -- #1929: whether the engine holds voice's own scan as Lua models it: the
  -- last send of each command that restarts or moves it (SCAN_GRAIN_KEYS,
  -- SCAN_COMMANDS), both halves of the own region among them, went to the
  -- wire in a span a clean check confirmed for the voice (after its
  -- bucket's last acknowledgment) or one a repair followed. False for a bad
  -- voice, a region half never sent through the gate, or any such command
  -- still queued or unconfirmed
  function M.own_scan_confirmed(voice)
    if type(voice) ~= "number" or voice % 1 ~= 0 or voice < 1 or voice > NUM_VOICES then return false end
    local sends = scan_sends[voice]
    if not (sends.regionStart and sends.regionLength) then return false end
    for _, item in pairs(sends) do
      if not item.held then return false end
    end
    return true
  end

  -- A copy of the counts, by bucket (1..NUM_VOICES, then the global one,
  -- then the buffers')
  function M.counts()
    local copy = {}
    for bucket = 1, NUM_BUCKETS do copy[bucket] = counts[bucket] end
    return copy
  end

  -- The bucket a command with this first argument counts in
  M.bucket_of = bucket_of
  M.GLOBAL_BUCKET, M.BUFFER_BUCKET = GLOBAL_BUCKET, BUFFER_BUCKET

  -- The check itself: never counted, sent through the gate's window like
  -- any command, only while nothing waits (so every command counted before
  -- it is on the wire ahead of it)
  local function send_check()
    check.number = check.number % GATE.check_numbers + 1
    -- After a wrap, the old ack must differ from this answer's own number.
    if check.number == check.ack.number then check.number = check.number % GATE.check_numbers + 1 end
    local loads, takes, loads_sent = {}, {}, {}
    for slot = 1, NUM_BUFFERS do
      loads_sent[slot] = S.buffers[slot].loads_sent
      loads[slot] = S.buffers[slot].loads_sent % GATE.count_modulus
      takes[slot] = S.lib.record.judged_take(slot)
    end
    local retries = check.outstanding and check.outstanding.retries + 1 or 0
    check.outstanding = {number = check.number, sent_at = util.time(), total = check.total,
      span_end = #buffer_span, one_shot_end = #one_shot_span, retries = retries, loads = loads, takes = takes,
      loads_sent = loads_sent}
    check.due = nil
    -- number, ack, ack mask with Lua's running voices above it (#1420: a
    -- voice the engine runs otherwise differs), the counts by bucket (the
    -- voices', global, buffers'), each slot's loads: the engine's
    -- checkCommands reads them so
    local running = 0
    for v = 1, NUM_VOICES do
      if S.voices[v].active then running = running + 2 ^ (v - 1) end
    end
    local c = counts
    engine.checkCommands(check.number, check.ack.number, check.ack.mask + running * RUN_SHIFT, c[1], c[2], c[3], c[4], c[5], c[6], c[7],
      c[GLOBAL_BUCKET], c[BUFFER_BUCKET], loads[1], loads[2], loads[3], loads[4], loads[5], loads[6], loads[7], loads[8])
  end

  -- The check clock: sends the check when it is due and nothing waits,
  -- asks again after reply_seconds without an answer (at most
  -- check_retries times, then one console line), and ends with no check due
  -- or outstanding. Never canceled while the script runs
  function ensure_check_clock()
    if clocks.check or not gate.paced then return end
    clocks.check = S.lib.clocks.run(function(handle)
      while true do
        local now = util.time()
        local outstanding = check.outstanding
        local wake
        if not M.settings.checks then
          check.outstanding, check.due = nil, nil
          break
        elseif outstanding then
          wake = outstanding.sent_at + GATE.reply_seconds
        elseif check.due then
          wake = check.due
        else
          break
        end
        if wake > now then
          if not handle.sleep(wake - now) then return end
        elseif waiting() > 0 then
          if not handle.sleep(GATE.window_seconds) then return end
        elseif outstanding then
          if outstanding.retries >= GATE.check_retries then
            check.outstanding = nil
            -- (#2133) while a take waits for its verdict its fallback asks
            -- again each cycle: the line says so, once until an answer
            local take_waits = false
            for slot = 1, NUM_BUFFERS do
              if S.lib.record.unshown_take(slot) then take_waits = true end
            end
            local count = "strata: engine check: no answer to " .. (outstanding.retries + 1) .. " checks; "
            if not take_waits then
              print(count .. "checks wait for the next command")
            elseif not check.take_line then
              check.take_line = true
              print(count .. "asked again while a take waits for its verdict")
            end
          else
            send_check()
          end
        else
          send_check()
        end
      end
      clocks.check = nil
    end)
  end

  -- The voice's repair: its extra notes released through S.lib.notes (the
  -- targets' notes end with them), then its whole set again
  local function repair_voice(voice)
    S.lib.notes.release_extras(voice)
    S.lib.engine_sync.resend_voice(voice)
    if S.voices[voice].active then S.lib.notes.resend_own_expression(voice) end
    print("strata: engine check: voice " .. voice .. " missed commands; its whole set sent again ("
      .. (S.voices[voice].active and "running" or "stopped") .. ")")
  end

  -- The global bucket's repair: the whole global state from Lua's values,
  -- through each owner's registered global resend (S.register_engine_resend
  -- without voice), in registration order, each contained; a one-shot the
  -- span sent is named, never sent again
  local function repair_global(one_shot_end)
    local names = {}
    for _, record in ipairs(S.registry.engine_resend) do
      if not record.voice then
        local ok, problem = xpcall(record.fn, debug.traceback)
        names[#names + 1] = record.name
        if not ok then print("strata: engine check: the resend of " .. record.name .. " failed: " .. tostring(problem)) end
      end
    end
    local line = "strata: engine check: global commands missed; sent again: " .. table.concat(names, ", ")
    if one_shot_end > 0 then
      local lost = {}
      for index = 1, one_shot_end do lost[#lost + 1] = one_shot_span[index] end
      line = line .. "; not sent again: " .. table.concat(lost, ", ")
    end
    print(line)
  end

  -- The buffers' bucket: the commands the check covered named on the
  -- console. A recording or a save is never sent again (sent late it
  -- records the wrong moment, or writes what the slot holds by then): each
  -- settles through its owner as lost, a save as a failed one
  -- (S.lib.buffers.save_lost), a recording the engine never reported as a
  -- canceled one (S.lib.record.recording_lost), each with its flash. A
  -- clear or a stop that is still its slot's last change is sent
  -- again (each a no-op where it arrived: the slot already empty, no
  -- recording to stop); a load's own slot bit says whether it arrived
  -- (M.answered). analyzeBuffer's owner sends it again past its timeout
  local function report_buffers(span_end, takes)
    local names, ended = {}, {}
    for index = 1, span_end do
      local command = buffer_span[index]
      local slot = command.slot
      names[#names + 1] = command.name .. (slot and (" slot " .. slot) or "")
      if slot and command.name == "saveBufferRequest" then
        S.lib.buffers.save_lost(slot, command.args[5])
      elseif slot and not ended[slot] and (command.name == "recordBufferRequest"
          or (command.name == bound_record and command.args[11] == 1))
        and command.args[10] == S.buffers[slot].records_sent then
        ended[slot] = true
        if takes[slot] and takes[slot] == S.lib.record.judged_take(slot) then S.lib.record.recording_lost(slot) end
      elseif slot and last_slot_change[slot] == command and command.name == "clearBuffer" then
        engine.clearBuffer(slot - 1)
      elseif slot and last_slot_change[slot] == command and command.name == "stopRecord" then
        engine.stopRecord(slot - 1)
      end
    end
    print("strata: engine check: a buffer command missed: " .. table.concat(names, ", ")
      .. " (a save or recording settled as lost, a slot's last clear or stop sent again)")
  end

  local function decode(value)
    value = math.floor(value + 0.5)
    local number = math.floor(value / NUMBER_SHIFT)
    local slots = math.floor(value / SLOT_SHIFT) % 2 ^ NUM_BUFFERS
    return number, slots, value % SLOT_SHIFT
  end

  local function bit(mask, index) return math.floor(mask / 2 ^ (index - 1)) % 2 == 1 end

  -- The commandCheck poll: the answer to the outstanding check (any other
  -- is late and ignored)
  function M.answered(value)
    local number, slots, differ = decode(math.abs(value))
    local outstanding = check.outstanding
    if not outstanding or number ~= outstanding.number then return end
    check.outstanding, check.take_line = nil, nil
    -- A matching ack retires every slot bit. Wait for an answer covering
    -- the newer start before consuming any part of this older receipt.
    for slot = 1, NUM_BUFFERS do
      local file, last = selected_load[slot], last_slot_change[slot]
      if bit(slots, slot) and file and file.pending and last.name == bound_record
        and (last.queued or (file.last_start_at or 0) > outstanding.total) then
        check.due = util.time() + GATE.check_seconds
        ensure_check_clock()
        return
      end
    end
    -- (#2104) the engine holds Lua's load counts as of this check now
    for slot = 1, NUM_BUFFERS do
      S.lib.buffers.loads_checked(slot, outstanding.loads_sent[slot], not bit(slots, slot))
    end
    -- (#2107) the buffers' count clean: every buffer command this answer
    -- covers arrived (each answer covers the span since the last), a clear
    -- among them included
    if not bit(differ, BUFFER_BUCKET) then
      for index = 1, outstanding.span_end do
        local command = buffer_span[index]
        if command.name == "clearBuffer" and command.clear_number then
          S.lib.buffers.clear_arrived(command.slot, command.clear_number)
        end
      end
    end
    for voice = 1, NUM_VOICES do
      if bit(differ, voice) then
        inherited[voice] = {}
        confirmed_through[voice] = nil
      elseif value >= 0 then
        -- Only a clean (non-negative) answer confirms. A negative one
        -- (#1550) means a start is unjudged: the engine may yet drop its
        -- synths. Its counts agree all the same, so the clean answer that
        -- follows confirms the same span; until then the source sync and
        -- the scan's resend send in full (#1929, #1933)
        confirmed_through[voice] = outstanding.total
        -- #1929: the engine's count of this voice's commands equals Lua's
        -- since the bucket's last acknowledgment, so every one wired in
        -- that span arrived
        hold_scan_sends(voice, acked_through[voice], outstanding.total)
      end
    end
    local ack, done, left = 0, 0, false
    for bucket = 1, NUM_BUCKETS do
      if not bit(differ, bucket) then
        check.streak[bucket] = nil
      elseif (check.streak[bucket] or 0) >= GATE.give_up then
        if check.streak[bucket] == GATE.give_up then
          check.streak[bucket] = GATE.give_up + 1
          print("strata: engine check: " .. (bucket <= NUM_VOICES and ("voice " .. bucket) or "the "
            .. (bucket == GLOBAL_BUCKET and "global" or "buffers'") .. " bucket")
            .. " still differs after " .. GATE.give_up .. " repairs; left as it is")
        end
        ack = ack + 2 ^ (bucket - 1)
      elseif bucket == BUFFER_BUCKET then
        report_buffers(outstanding.span_end, outstanding.takes)
        ack = ack + 2 ^ (bucket - 1)
      elseif done >= GATE.repairs_per_check then
        left = true
      else
        if bucket == GLOBAL_BUCKET then
          repair_global(outstanding.one_shot_end)
        else
          repair_voice(bucket)
          -- #1929: the repair resent the region unless all was confirmed,
          -- restarting the engine's scan and Lua's playhead together after
          -- everything the check covered: none of it is in doubt any more
          hold_scan_sends(bucket, -math.huge, outstanding.total)
        end
        done, repairs = done + 1, repairs + 1
        check.streak[bucket] = (check.streak[bucket] or 0) + 1
        ack = ack + 2 ^ (bucket - 1)
      end
    end
    if left then print("strata: engine check: more buckets differ; the rest at the next check") end
    for index = outstanding.span_end, 1, -1 do table.remove(buffer_span, index) end
    for index = outstanding.one_shot_end, 1, -1 do table.remove(one_shot_span, index) end
    for slot = 1, NUM_BUFFERS do
      local file, last = selected_load[slot], last_slot_change[slot]
      if file and file.unanswered and file.wired_at and file.wired_at <= outstanding.total
        and file.load_number % GATE.count_modulus == outstanding.loads[slot] then
        local selected = file.pending
        file.pending, file.unanswered = false, false
        if bit(slots, slot) then
          local path, start
          if selected and last == file then
            path, start = S.buffers[slot].path, S.buffers[slot].start
          elseif selected and last.name == bound_record and last.args[12] == outstanding.loads[slot] then
            path, start = file.args[2], file.args[3]
          end
          if path then
            print("strata: engine check: buffer " .. slot .. "'s last load never arrived; loading it again")
            S.lib.buffers.reload_lost(slot, path, start, file.load_number)
          else
            -- (#2090) a later stop or clear (under a take bound to the load
            -- the load is resent, #2041): a resend after it could
            -- undo it (a stop erases the engine's mark of a take bound to
            -- the load, so the bit cannot say that take never arrived).
            -- The load is settled as never having arrived instead
            print("strata: engine check: buffer " .. slot .. "'s load never arrived; a later change replaced it")
            S.lib.buffers.load_lost(slot, file.load_number)
          end
        end
      end
    end
    check.ack = {number = number, mask = ack}
    for voice = 1, NUM_VOICES do
      if bit(ack, voice) then acked_through[voice] = outstanding.total end
    end
    -- A negative answer asks for another census after a live start is judged.
    if value < 0 or left or check.total ~= outstanding.total then
      check.due = util.time() + GATE.check_seconds
      ensure_check_clock()
    end
  end

  -- What waits is dropped and the clocks end at once: norns frees the
  -- engine before cleanup (#461), so nothing sent now would reach this
  -- engine, and a reload's next engine must not get this one's commands
  local function stop()
    queue = {first = 1, last = 0}
    last_slot_change, selected_load = {}, {}
    wheel_queued, wheel_window = {}, {}
    check.outstanding, check.due = nil, nil
    for key, handle in pairs(clocks) do
      S.lib.clocks.cancel(handle)
      clocks[key] = nil
    end
  end

  function M.state()
    return {waiting = waiting(), window = window.index, tokens = window.tokens, due = check.due,
      outstanding = check.outstanding and check.outstanding.number, flush = clocks.flush ~= nil,
      check = clocks.check ~= nil}
  end

  S.register_start(S.constants.START_ORDER.engine_gate, function()
    M.install()
    local answer = poll.set(ANSWER_POLL, function(value)
      M.answered(value)
      S.lib.buffers.note_confirmations()   -- (#2105) a clean check confirms a take
    end)
    if answer then answer:start() end
    gate.poll = answer
  end)

  S.register_cleanup(S.constants.CLEANUP_ORDER.engine_gate, function()
    if gate.poll then gate.poll:stop() end
    stop()
    M.uninstall()
  end)

  return M
end
