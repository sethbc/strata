-- lib/envelopes.lua
-- The envelopes (3.7, design §7, decision 4), S.lib.envelopes: one
-- envelope per voice (attack to 1, decay to the sustain, the hit's hold,
-- release to 0, each slope bent by the curve; loop starts it again when it
-- ends), fired by its own voice's hits, a unipolar modulation source
-- (env1..env7, section envelopes, EN1..EN7, 0..1) with its six params as
-- settings rows. Lua models it (shape, value: a voice_hit hook keeps each
-- voice's last hit), which the matrix reads for its Lua destinations and
-- MOD draws. A playing matrix routing from an envelope to a fast
-- destination is the engine's (owns): the matrix leaves it out of its sum,
-- and each 48 Hz step (S.lib.lfos.on_step) brings the engine's route for
-- that slot to it through the LFOs' round robin and the send budget:
-- setFastEnv when its settings differ from what the engine has or will
-- have, stopFastEnv when the slot stops being owned. Only this module
-- calls those two commands. Params: the voice-param record envelopes
-- (v<i>_env_attack, _decay, _sustain, _release, _curve, _loop; scene
-- fields, the loop discrete). Nothing here sends from a hook, yields or
-- redraws. See docs/notes/lua/envelopes.md.

return function(S)
  local M = {}
  local NUM_VOICES = S.constants.NUM_VOICES
  local ENVELOPES = S.constants.ENVELOPES
  M.ENVELOPES = ENVELOPES

  -- The six params' keys (v<i>_<key>) and defaults (design §7.2), the
  -- curve's range, the loop's options, the curve under which a slope is
  -- worked out as a line, the section and the round robin's key per route
  local ENV = {
    keys = {"env_attack", "env_decay", "env_sustain", "env_release", "env_curve", "env_loop"},
    labels = {"attack", "decay", "sustain", "release", "curve", "loop"},
    defaults = {env_attack = 0.005, env_decay = 0.2, env_sustain = 0, env_release = 0.2, env_curve = -4, env_loop = 1},
    curve_range = {-8, 8},
    loop_options = {"off", "on"},
    loop_on = 2,
    linear_below = 1e-6,
    ms_below = 0.9995,     -- s: a time shown in ms below it, in s from it
    section = "envelopes",
    route_prefix = "env route ",
    -- #1301: the engine node's control block (frames; its
    -- envControlBlockFrames, a unit test compares them), the blocks its loop
    -- waits after its end, and the float's 23 bits of mantissa (a time
    -- reaches the engine as a 32-bit float)
    control_block = 64,
    restart_blocks = 1,
    float_bits = 23,
    -- #1317: the engine's fade of a route's change (its
    -- fastLfoFadeSeconds, a unit test compares them)
    fade_seconds = 0.02,
  }
  M.CONTROL_BLOCK = ENV.control_block
  -- control blocks a second at norns' rate (750)
  local BLOCK_RATE = S.constants.NORNS_SAMPLE_RATE / ENV.control_block
  -- A route's changes that start an engine fade (another source, voice or
  -- destination) are at least the fade and a block apart (#1317), so one
  -- never reaches the engine while the last one still fades
  M.CHANGE_INTERVAL = ENV.fade_seconds + 1 / BLOCK_RATE

  local function valid(voice_idx)
    return type(voice_idx) == "number" and voice_idx % 1 == 0 and voice_idx >= 1 and voice_idx <= NUM_VOICES
  end
  local function is_route(k)
    return type(k) == "number" and k % 1 == 0 and k >= 1 and k <= ENVELOPES.routes
  end

  -- Voice v's settings now, {attack, decay, sustain, release, curve, loop},
  -- in one table per voice filled again at each call (read at once, never
  -- kept: the 48 Hz step and MOD's draws make none)
  local settings_of = {}
  for voice_idx = 1, NUM_VOICES do settings_of[voice_idx] = {} end
  local function setting(values, key)
    local value = values[key]
    if value == nil then return ENV.defaults[key] end
    return value
  end
  local function settings(voice_idx)
    local values, set = S.voices[voice_idx].values, settings_of[voice_idx]
    set.attack, set.decay = setting(values, "env_attack"), setting(values, "env_decay")
    set.sustain, set.release = setting(values, "env_sustain"), setting(values, "env_release")
    set.curve, set.loop = setting(values, "env_curve"), setting(values, "env_loop") == ENV.loop_on
    return set
  end

  ---------------------------------------------------------------------------
  -- The shape (\strataEnvelope's, design §7.1)
  ---------------------------------------------------------------------------

  -- A slope from `from` to `to` over T s, t s in: from + (to - from) x
  -- (1 - exp(curve t / T)) / (1 - exp(curve)), a line at curve 0
  local function slope(from, to, t, T, curve)
    if T <= 0 then return to end
    local x = util.clamp(t / T, 0, 1)
    if math.abs(curve) < ENV.linear_below then return from + (to - from) * x end
    return from + (to - from) * (1 - math.exp(curve * x)) / (1 - math.exp(curve))
  end

  -- A time as the engine receives it, a 32-bit float (OSC's f): rounded to
  -- 24 significant bits, half to even. A time is positive and normal
  local function as_float(x)
    if x <= 0 or x ~= x or x == math.huge then return x end
    local exponent = math.floor(math.log(x) / math.log(2))
    if 2 ^ exponent > x then exponent = exponent - 1 elseif 2 ^ (exponent + 1) <= x then exponent = exponent + 1 end
    local scale = 2 ^ (ENV.float_bits - exponent)
    local scaled = x * scale
    local rounded = math.floor(scaled + 0.5)
    if rounded - scaled == 0.5 and rounded % 2 == 1 then rounded = rounded - 1 end
    return rounded / scale
  end

  -- A segment's time in the engine node (#1301): EnvGen.kr counts it in
  -- control blocks, its time x the control rate rounded down (SuperCollider
  -- 3.13, norns'), and at least one, so a hold or release of no time takes a
  -- block
  local function engine_time(duration)
    return math.max(1, math.floor(as_float(duration) * BLOCK_RATE)) / BLOCK_RATE
  end

  -- EnvGen takes a segment's destination, duration and curve when entering
  -- it. Edits during the segment take effect at the next boundary (#1233).
  -- The duration is the engine's, in whole blocks
  local function latch(hit, segment, start, target, duration, curve)
    hit.segment, hit.started = segment, start
    hit.from, hit.target, hit.duration, hit.curve = hit.target, target, engine_time(duration), curve
  end

  local function start_hit(set, now, from, hold)
    local hit = {target = from, hold = hold, time = now}
    latch(hit, "attack", now, 1, set.attack, set.curve)
    return hit
  end

  local function advance(hit, set, now)
    while not hit.ended do
      local boundary = hit.started + hit.duration
      if now < boundary then
        return slope(hit.from, hit.target, now - hit.started, hit.duration, hit.curve)
      end
      if hit.segment == "attack" then
        latch(hit, "decay", boundary, set.sustain, set.decay, set.curve)
      elseif hit.segment == "decay" then
        latch(hit, "hold", boundary, set.sustain, set.sustain > 0 and hit.hold or 0, set.curve)
      elseif hit.segment == "hold" then
        latch(hit, "release", boundary, 0, set.sustain > 0 and set.release or 0, set.curve)
      elseif set.loop then
        -- The node starts again a block after its end (its end reaches
        -- LocalIn a block later), reading 0 until then (#1301). Every edit
        -- advances the old settings first. Whole cycles after this restart
        -- therefore share one shape, each segment in the engine's blocks,
        -- even after a long sleep.
        local restart = boundary + ENV.restart_blocks / BLOCK_RATE
        if now < restart then return 0 end
        local held = set.sustain > 0
        local cycle = engine_time(set.attack) + engine_time(set.decay) + engine_time(held and hit.hold or 0)
          + engine_time(held and set.release or 0) + ENV.restart_blocks / BLOCK_RATE
        hit.time = restart + math.floor((now - restart) / cycle) * cycle
        latch(hit, "attack", hit.time, 1, set.attack, set.curve)
      else
        hit.ended = true
      end
    end
    return 0
  end

  -- Pure shape for a run whose settings stay fixed. The live model moves
  -- the same segments forward in place and allocates nothing on a step.
  function M.shape(set, elapsed, hold, from)
    return advance(start_hit(set, 0, from or 0, math.max(hold or 0, 0)), set, math.max(elapsed or 0, 0))
  end

  local hits = {}

  function M.value(voice_idx)
    if not valid(voice_idx) then return 0 end
    local hit = hits[voice_idx]
    if not hit or hit.ended then return 0 end
    return util.clamp(advance(hit, settings(voice_idx), util.time()), 0, 1)
  end

  -- A hit's hold: its gate length when the caller knows it (a gated
  -- step's), else a gated voice's gate length, else 0. Gated is the gate
  -- rule's answer (3.9: a gate voice, or a pulse voice with a step while
  -- the patterns play), as the engine's hold reads seqGate
  local function hold_for(voice_idx, info)
    if info and type(info.gate_seconds) == "number" then return info.gate_seconds end
    local sequencer = S.lib.sequencer
    if sequencer.gate_wanted(voice_idx) == 1 then
      return sequencer.gate_seconds(voice_idx) or 0
    end
    return 0
  end

  -- Every hit of a voice (lib/engine_sync.lua's voice_hit: a start, a
  -- retrigger, a played extra note's start; a chord step is one)
  S.register_voice_hit({name = "envelopes", hit = function(voice_idx, info)
    if not valid(voice_idx) then return end
    local from = M.value(voice_idx)
    hits[voice_idx] = start_hit(settings(voice_idx), util.time(), from, hold_for(voice_idx, info))
  end})

  -- When loop turns off, the current cycle simply finishes. Turning it on
  -- starts an idle envelope from zero, or repeats the current run at its end.
  local function loop_changed(voice_idx, on)
    local hit = hits[voice_idx]
    if on and (not hit or hit.ended) then
      hits[voice_idx] = start_hit(settings(voice_idx), util.time(), 0, 0)
    end
  end

  ---------------------------------------------------------------------------
  -- The engine's routes (design §7.3)
  ---------------------------------------------------------------------------

  -- The voice whose envelope routing k's source is (env<v>), else nil
  -- (S.lib.matrix.status reads it: such a routing to a fast destination is
  -- the envelopes')
  local function source_voice(k)
    local source = S.matrix[k] and S.matrix[k].source
    local voice_idx = type(source) == "string" and tonumber(source:match("^env(%d+)$"))
    if valid(voice_idx) then return voice_idx end
    return nil
  end
  M.source_voice = source_voice

  -- What route k carries while its routing is the envelopes' (playing,
  -- from env<v>, to a fast destination), filled into the route's own
  -- table (one per route, made once: a step builds none), else nil
  local wants = {}
  for k = 1, ENVELOPES.routes do wants[k] = {} end
  local function route_want(k)
    local voice_from = source_voice(k)
    if not voice_from then return nil end
    local id, depth = S.lib.matrix.playing(k)
    if not id then return nil end
    local voice_idx, destination = S.lib.lfos.fast_destination(id)
    if not voice_idx then return nil end
    local set, want = settings(voice_from), wants[k]
    want.source, want.voice, want.destination, want.depth = voice_from, voice_idx, destination, depth / 100
    want.attack, want.decay, want.sustain, want.release = set.attack, set.decay, set.sustain, set.release
    want.curve, want.loop = set.curve, set.loop and 1 or 0
    return want
  end

  -- Whether matrix routing k is the engine's: a playing routing from an
  -- envelope to a fast destination, the matrix's one answer
  -- (S.lib.matrix.status(k) "owned", #926)
  function M.owns(k)
    return is_route(k) and S.lib.matrix.status(k) == "owned"
  end

  local ROUTE_FIELDS = {"source", "voice", "destination", "depth", "attack", "decay", "sustain", "release", "curve",
    "loop"}
  local function same(want, had)
    if type(had) ~= "table" then return false end
    for _, field in ipairs(ROUTE_FIELDS) do
      if want[field] ~= had[field] then return false end
    end
    return true
  end

  -- The table handed to the budget is a copy: the route's own is filled
  -- again at the next step, and the budget's answer must keep what was sent
  local function copy(want)
    local handed = {}
    for _, field in ipairs(ROUTE_FIELDS) do handed[field] = want[field] end
    return handed
  end

  -- Each route is one deferrable id of the send budget (no param id holds
  -- a space): its engine sender sends setFastEnv for the settings it is
  -- given, or stopFastEnv for false; what the engine has or will have is
  -- the budget's own answer (expected_value). The round robin's send, made
  -- once per route, reads the routing when it runs (a send that waited is
  -- never an older one) and hands it on only when it differs
  -- Each route's last sent source, voice and destination, and when a send
  -- last changed one of them (a fade began in the engine). A change of
  -- them sooner than CHANGE_INTERVAL after that is held back: the step does
  -- not mark the route (it takes no send slot) until the interval is over,
  -- and the step then reads the routing (the latest wins). Any other change
  -- (depth, times) goes at once. A stop keeps them, with when it went: a
  -- set within CHANGE_INTERVAL of it moves the engine's releasing node (a
  -- fade, as before the stop), while a later one finds the node ended and
  -- the route forgotten, so the engine starts a fresh node with no fade, as
  -- for a route's first send, and the spacing forgets the route (#1338).
  -- The interval is the release (the fade) and a block: a set close to its
  -- end is taken as a fade, so Lua never spaces less than the engine holds
  local route_keys, route_sends, last_route = {}, {}, {}
  local function expected(k) return S.lib.engine_sync.expected_value(route_keys[k]) end
  local function held_back(k, want)
    local last = last_route[k]
    return want ~= nil and last ~= nil
      and (want.source ~= last.source or want.voice ~= last.voice or want.destination ~= last.destination)
      and util.time() - last.time < M.CHANGE_INTERVAL
  end
  for k = 1, ENVELOPES.routes do
    local key = ENV.route_prefix .. k
    route_keys[k] = key
    S.engine_senders[key] = function(want)
      local last, now = last_route[k], util.time()
      if want then
        if last and last.stopped and now - last.stopped >= M.CHANGE_INTERVAL then last = nil end
        if not last or want.source ~= last.source or want.voice ~= last.voice
            or want.destination ~= last.destination then
          last_route[k] = {source = want.source, voice = want.voice, destination = want.destination,
            time = last and now or -math.huge}
        else
          last.stopped = nil
        end
        engine.setFastEnv(k - 1, want.source - 1, want.voice - 1, want.destination, want.depth, want.attack,
          want.decay, want.sustain, want.release, want.curve, want.loop)
      else
        if last and not last.stopped then last.stopped = now end
        engine.stopFastEnv(k - 1)
      end
    end
    -- false when it finds nothing to send, so it takes none of the round
    -- robin's send slots: a route marked before a send that starts its hold
    -- (the gate's repair between the mark and the drain) is left to the
    -- step's reconcile (#1898)
    route_sends[k] = function()
      local want, had = route_want(k), expected(k)
      if want == nil and not had then return false end
      if want ~= nil and same(want, had) then return false end
      if held_back(k, want) then return false end
      S.lib.engine_sync.send_engine_value(key, want and copy(want) or false)
    end
  end

  local function mark(k) S.lib.lfos.mark_due(route_keys[k], route_sends[k]) end

  -- #1391: the engine gate's global repair: every route its whole want
  -- again through its sender (setFastEnv), or its stop (stopFastEnv, a
  -- no-op where no node runs), so a lost stop never leaves one playing. A
  -- route whose change the spacing holds back (#1338: a fade the engine is
  -- still in) is left to its reconcile, which sends it when the interval
  -- is over. Each goes through the budget (send_engine_value, as the
  -- matrix's resend does), so a value of the route still waiting there,
  -- older than the repair's, is dropped and never lands after it (#1897),
  -- and the budget's answer is what the repair sent
  S.register_engine_resend({name = "envelope routes", fn = function()
    for k = 1, ENVELOPES.routes do
      local want = route_want(k)
      if not held_back(k, want) then
        S.lib.engine_sync.send_engine_value(route_keys[k], want and copy(want) or false)
      end
    end
  end})

  -- Route k against its routing: marked when what it should carry differs
  -- from what the engine has or will have, or it should stop
  local function reconcile(k)
    local had = expected(k)
    if not had and not source_voice(k) then return end
    local want = route_want(k)
    if held_back(k, want) then return end
    if (want and not same(want, had)) or (not want and had) then mark(k) end
  end

  local step_errors, step_labels = {}, {}
  for k = 1, ENVELOPES.routes do step_labels[k] = "envelope route " .. k end
  S.lib.lfos.on_step(function()
    for k = 1, ENVELOPES.routes do
      S.lib.ui_frame.contained_call(step_errors, k, step_labels[k], reconcile, k)
    end
  end)

  -- A voice's param changed: each route it fires is marked, but one held
  -- back (#1322): it would take a send slot to send nothing, and the step
  -- reconciles it, with the new value, once its hold is over
  local function mark_routes_of(voice_idx)
    for k = 1, ENVELOPES.routes do
      local want = route_want(k)
      if source_voice(k) == voice_idx and want and not held_back(k, want) then mark(k) end
    end
  end

  ---------------------------------------------------------------------------
  -- Params
  ---------------------------------------------------------------------------

  -- A time in whole ms, as it is shown below a second (the exp map stores
  -- 0.05 as 0.04999...: compared unrounded, a time shown as 50ms could be
  -- marked as under 50 ms)
  local function shown_ms(seconds) return math.floor(seconds * 1000 + 0.5) end

  -- A time as MOD and the menu show it: 5ms, 200ms, 1.5s, 10s
  local function time_text(seconds)
    if seconds < ENV.ms_below then return string.format("%dms", shown_ms(seconds)) end
    return (string.format("%.1f", seconds):gsub("%.0$", "")) .. "s"
  end

  local function time_param(name, default)
    return {type = "control", name = name,
      controlspec = controlspec.new(ENVELOPES.time_min, ENVELOPES.time_max, "exp", 0, default, "s"),
      formatter = function(param) return time_text(param:get()) end}
  end

  local record
  record = {
    name = "envelopes",
    count = #ENV.keys,
    add = function(voice_idx)
      local add = S.lib.params_setup.add_voice_param
      local function changed() mark_routes_of(voice_idx) end
      local params_by_key = {
        env_attack = time_param("env attack", ENV.defaults.env_attack),
        env_decay = time_param("env decay", ENV.defaults.env_decay),
        env_sustain = {type = "control", name = "env sustain",
          controlspec = controlspec.new(0, 1, "lin", 0, ENV.defaults.env_sustain),
          formatter = function(param) return string.format("%.2f", param:get()) end},
        env_release = time_param("env release", ENV.defaults.env_release),
        env_curve = {type = "control", name = "env curve",
          controlspec = controlspec.new(ENV.curve_range[1], ENV.curve_range[2], "lin", 0, ENV.defaults.env_curve),
          formatter = function(param) return string.format("%.1f", param:get()) end},
        env_loop = {type = "option", name = "env loop", options = ENV.loop_options, default = ENV.defaults.env_loop},
      }
      for _, key in ipairs(ENV.keys) do
        local param = params_by_key[key]
        param.action = function(value)
          if key == "env_loop" then loop_changed(voice_idx, value == ENV.loop_on) end
          changed()
        end
        add(voice_idx, record, key, param)
        -- Cross any elapsed boundaries with the settings in force then,
        -- before add_voice_param stores the edit (#969, #1233).
        local added = params:lookup_param("v" .. voice_idx .. "_" .. key)
        local store = added.action
        added.action = function(value)
          M.value(voice_idx)
          store(value)
        end
      end
    end,
    scene_defaults = ENV.defaults,
    discrete = {env_loop = {1, #ENV.loop_options}},
    scene_ranges = {env_attack = {ENVELOPES.time_min, ENVELOPES.time_max},
      env_decay = {ENVELOPES.time_min, ENVELOPES.time_max}, env_sustain = {0, 1},
      env_release = {ENVELOPES.time_min, ENVELOPES.time_max}, env_curve = {ENV.curve_range[1], ENV.curve_range[2]}},
    fader = false,
  }
  S.register_voice_params(record)

  ---------------------------------------------------------------------------
  -- The modulation sources and their settings rows
  ---------------------------------------------------------------------------

  -- Whether voice v's envelope reaches a Lua destination through a playing
  -- routing (where the model, stepped at 48 Hz, plays it)
  local function routed_to_lua(voice_idx)
    for k = 1, ENVELOPES.routes do
      if source_voice(k) == voice_idx then
        local id = S.lib.matrix.playing(k)
        if id and not S.lib.lfos.fast_destination(id) then return true end
      end
    end
    return false
  end

  local function describe(voice_idx)
    local set = settings(voice_idx)
    local under = shown_ms(ENVELOPES.approximate_under)
    local fast = shown_ms(set.attack) < under or shown_ms(set.decay) < under
    local mark_text = (fast and routed_to_lua(voice_idx)) and "~" or ""
    return mark_text .. time_text(set.attack) .. " " .. time_text(set.decay)
  end

  local function rows_for(voice_idx)
    local rows = {}
    for index, key in ipairs(ENV.keys) do
      local id = "v" .. voice_idx .. "_" .. key
      local function turn(d) enc_param_delta(3, id, d) end
      -- a control row turns finely under ALT (enc_param_delta reads it):
      -- its fine_enc says so, for MOD's ALT hint; the loop, an option, has none
      rows[index] = {label = ENV.labels[index], value = function() return tostring(params:string(id)) end,
        enc = turn, fine_enc = key ~= "env_loop" and turn or nil}
    end
    return rows
  end

  for voice_idx = 1, NUM_VOICES do
    S.register_mod_source({
      key = "env" .. voice_idx,
      name = "EN" .. voice_idx,
      section = ENV.section,
      range = {0, 1},
      value = function() return M.value(voice_idx) end,
      describe = function() return describe(voice_idx) end,
      fields = rows_for(voice_idx),
    })
  end

  return M
end
