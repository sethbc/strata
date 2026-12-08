-- lib/voice_mix.lua
-- Each voice's own filter, dry level and effect sends, and the effects'
-- bypass. A registered voice-param record (S.register_voice_params),
-- voice_mix: v<i>_filter_type, _filter_freq, _filter_res and _filter_mix
-- (the voice filter after its grains; mix 0, the default, leaves it out),
-- v<i>_dry (3.8: the stage's dry level, 0-1, default 1) and v<i>_delay_send
-- and _reverb_send (0-1, default 1), plain sends taken before the dry
-- level. They are grain params, scene fields (the type switches at a
-- transition's end), a VOICE section "filter & sends" and LFO destinations
-- (the cutoff and both sends; dry is none). Two fx params
-- (S.register_fx_params), delay_bypass and reverb_bypass, free and
-- re-create the effect's engine node (engine.setBypass); PSETs store them,
-- scenes never do. A third fx record, sends, holds 3.8's delay_to_reverb
-- (how much of the delay's return the reverb takes, setReverb's fourth
-- value; a scene global and an LFO destination, dly>rev). MAIN's randomize
-- and mutation never touch any of them; the fader pages show the cutoff,
-- res and mix, dry and both sends (the record's fader group, rank 1: right
-- after 3.7's faders), never the filter type, mute or solo; VOICE's ALT+K2
-- on its section draws all but the filter's mix and dry (the record's
-- randomize, #557). 3.4 adds v<i>_mute and v<i>_solo (binary,
-- default 0): silenced(voice) is the answer, sent to the engine as the
-- stage's voiceMute (a scene stores the mute, never the solo). See
-- docs/notes/lua/voice-mix.md.

return function(S)
  local M = {}

  -- The voice params: key, engine grain param, and the LFO labels
  M.VOICE_MIX = {
    section = "filter & sends",   -- VOICE's last section, after mix
    filter_types = {"lowpass", "highpass", "bandpass"},
    keys = {"filter_type", "filter_freq", "filter_res", "filter_mix", "dry", "delay_send", "reverb_send", "mute",
      "solo"},
    lfo = {{label = "vfilt", key = "filter_freq"}, {label = "dsend", key = "delay_send"},
      {label = "rsend", key = "reverb_send"},
      {label = "amp", key = "amp"}},
  }

  -- The bypass params, by effect: the param id and engine.setBypass's
  -- effect number (0 delay, 1 reverb)
  M.BYPASS = {
    delay = {param_id = "delay_bypass", name = "delay bypass", engine_effect = 0},
    reverb = {param_id = "reverb_bypass", name = "reverb bypass", engine_effect = 1},
  }
  M.BYPASS_ORDER = {"delay", "reverb"}

  -- Whether an effect ("delay", "reverb") is bypassed; the filter never is
  function M.bypassed(effect)
    local bypass = M.BYPASS[effect]
    return bypass ~= nil and params:get(bypass.param_id) == 1
  end

  -- Whether a voice is silenced: muted, or some voice is soloed and it is
  -- not. False for anything that is not a voice 1..NUM_VOICES
  function M.silenced(voice)
    local count = S.constants.NUM_VOICES
    if type(voice) ~= "number" or voice < 1 or voice > count or voice % 1 ~= 0 then return false end
    local function held(index, key)
      local voice_state = S.voices[index]
      return voice_state ~= nil and voice_state.values ~= nil and voice_state.values[key] == 1
    end
    if held(voice, "mute") then return true end
    if held(voice, "solo") then return false end
    for index = 1, count do
      if held(index, "solo") then return true end
    end
    return false
  end

  -- Whether a voice is soloed: its solo is on and it is not muted, so it is
  -- not silenced. False for anything that is not a voice 1..NUM_VOICES
  function M.soloed(voice)
    if type(voice) ~= "number" or voice < 1 or voice > S.constants.NUM_VOICES or voice % 1 ~= 0 then return false end
    local voice_state = S.voices[voice]
    local values = voice_state and voice_state.values
    return values ~= nil and values.solo == 1 and not M.silenced(voice)
  end

  -- What each voice's stage last got as voiceMute (1 or 0; nil, the
  -- engine's 0): a voice is sent only when its answer changes. A voice's
  -- sync sets it
  local sent_mute = {}

  local function mute_value(voice_idx) return M.silenced(voice_idx) and 1 or 0 end

  -- Every voice whose answer changed gets it, running or not (#640): the
  -- stage is one persistent node per voice, so a stopped voice's release
  -- still sounding goes silent within the mute's 20 ms (an exception to
  -- "param actions reach only active voices", with the source, the type
  -- and the slices' prepareStretch hint; it creates no node)
  -- With no send, count the same changes for admission to the send budget.
  local function changed_mutes(send)
    local count = 0
    for voice_idx = 1, S.constants.NUM_VOICES do
      local value = mute_value(voice_idx)
      if (sent_mute[voice_idx] or 0) ~= value then
        count = count + 1
        if send then
          sent_mute[voice_idx] = value
          engine.setGrainParam(voice_idx - 1, "voiceMute", value)
        end
      end
    end
    return count
  end

  local function send_changed_mutes() changed_mutes(true) end

  -- 3.6's silence hooks (S.registry.silence_change, read at each call): the
  -- answer of silenced(voice) the module last told them, per voice (false
  -- at start). Kept apart from sent_mute, which a voice's sync also writes
  -- (plan ruling 16). Each hook runs contained, with (voice_idx, silenced), for
  -- each voice whose answer changed, in voice order
  local told_silenced = {}
  local silence_errors = {}
  local function tell_silence_changes()
    for voice_idx = 1, S.constants.NUM_VOICES do
      local silenced = M.silenced(voice_idx)
      if (told_silenced[voice_idx] or false) ~= silenced then
        told_silenced[voice_idx] = silenced
        for index, hook in ipairs(S.registry.silence_change) do
          S.lib.ui_frame.contained_call(silence_errors, index, "silence change hook " .. index, hook, voice_idx, silenced)
        end
      end
    end
  end

  -- The sends and the dry level are 0-1 values shown as a percent (display only)
  local function send_percent(param) return string.format("%d %%", math.floor(param:get() * 100 + 0.5)) end

  -- The params' specs (a params:add table without an id), by key
  local function voice_mix_param(key)
    if key == "mute" or key == "solo" then
      return {type = "binary", name = key, behavior = "toggle", default = 0,
        action = function()
          tell_silence_changes()
          update_voice_list()  -- MAIN's list marks it
          request_redraw()
          grid_redraw()  -- the grids light a silenced voice
        end}
    elseif key == "filter_type" then
      return {type = "option", name = "filter type", options = M.VOICE_MIX.filter_types, default = 1}
    elseif key == "filter_freq" then
      return {type = "control", name = "filter freq", controlspec = controlspec.new(20, 20000, "exp", 0, 5000, "Hz")}
    elseif key == "filter_res" then
      return {type = "control", name = "filter res", controlspec = controlspec.new(0, 1, "lin", 0.01, 0.5)}
    elseif key == "filter_mix" then
      return {type = "control", name = "filter mix", controlspec = controlspec.new(0, 1, "lin", 0.01, 0)}
    elseif key == "dry" then
      return {type = "control", name = "dry", controlspec = controlspec.new(0, 1, "lin", 0.01, 1),
        formatter = send_percent}
    elseif key == "delay_send" then
      return {type = "control", name = "delay send", controlspec = controlspec.new(0, 1, "lin", 0.01, 1),
        formatter = send_percent}
    end
    return {type = "control", name = "reverb send", controlspec = controlspec.new(0, 1, "lin", 0.01, 1),
      formatter = send_percent}
  end

  -- VOICE's layout tests and page renders: each source, the cursor on the
  -- section's first and last row, at the values that draw widest
  local function layout_state(voice_idx, source_name, source_option, edge)
    return {
      name = string.format("v%d %s filter & sends %s", voice_idx, source_name, edge),
      setup = function()
        local prefix = "v" .. voice_idx .. "_"
        S.selected_voice = voice_idx
        params:set(prefix .. "source", source_option)
        params:set(prefix .. "filter_type", #M.VOICE_MIX.filter_types)
        params:set(prefix .. "filter_freq", 20000)
        local key = edge == "first" and M.VOICE_MIX.keys[1] or M.VOICE_MIX.keys[#M.VOICE_MIX.keys]
        S.lib.pages_voice.place_cursor(S.lib.pages_voice.row_of(prefix .. key))
      end,
    }
  end
  local layout_states = {}
  for voice_idx = 1, S.constants.NUM_VOICES do
    for _, source in ipairs({{"synth", S.constants.SOURCE_SYNTH}, {"buf 1", S.constants.SOURCE_SYNTH + 1},
      {"input", S.constants.SOURCE_INPUT}}) do
      for _, edge in ipairs({"first", "last"}) do
        table.insert(layout_states, layout_state(voice_idx, source[1], source[2], edge))
      end
    end
  end

  local record
  record = {
    name = "voice_mix",
    count = #M.VOICE_MIX.keys,
    add = function(voice_idx)
      for _, key in ipairs(M.VOICE_MIX.keys) do
        S.lib.params_setup.add_voice_param(voice_idx, record, key, voice_mix_param(key))
      end
      -- mute and solo send the effective mute (not a grain key: that sends
      -- a stored value as it is) to the voices whose answer changed
      for _, key in ipairs({"mute", "solo"}) do
        S.lib.engine_sync.add_counted_sender("v" .. voice_idx .. "_" .. key, send_changed_mutes, changed_mutes)
      end
    end,
    -- the voice sync (the voice may not be marked running yet): the
    -- effective mute
    sync = function(voice_idx)
      sent_mute[voice_idx] = mute_value(voice_idx)
      engine.setGrainParam(voice_idx - 1, "voiceMute", sent_mute[voice_idx])
    end,
    grain_keys = {
      filter_type = {name = "filterType", value = function(option) return option - 1 end},
      filter_freq = "filterFreq",
      filter_res = "filterRes",
      filter_mix = "filterMix",
      dry = "dry",
      delay_send = "delaySend",
      reverb_send = "reverbSend",
    },
    scene_defaults = {filter_type = 1, filter_freq = 5000, filter_res = 0.5, filter_mix = 0, dry = 1, delay_send = 1,
      reverb_send = 1, mute = 0},
    discrete = {filter_type = {1, #M.VOICE_MIX.filter_types}, mute = {0, 1}},
    voice_rows = {section = M.VOICE_MIX.section, rows = M.VOICE_MIX.keys},
    layout_states = layout_states,
    fader = {{keys = {"filter_freq", "filter_res", "filter_mix", "dry", "delay_send", "reverb_send"}, rank = 1}},
    -- VOICE's ALT+K2 on this section (#557): the type a uniform option, the
    -- cutoff 100-8000 Hz even in octaves (2 ^ uniform(log2 100, log2 8000)),
    -- the res below self-oscillation and the sends moderate. The filter's
    -- mix is kept: 0 would leave the filter out; and dry: a draw near 0
    -- would silence the voice's dry sound
    randomize = {
      filter_type = function() return math.random(#M.VOICE_MIX.filter_types) end,
      filter_freq = function() return 100 * (8000 / 100) ^ math.random() end,
      filter_res = function() return math.random() * 0.7 end,
      delay_send = function() return math.random() * 0.6 end,
      reverb_send = function() return math.random() * 0.6 end,
    },
  }
  S.register_voice_params(record)
  for _, destination in ipairs(M.VOICE_MIX.lfo) do
    S.register_lfo_destination(destination.label, destination.key)
  end

  -- The bypass params, at the end of the fx group. Each sends
  -- engine.setBypass through its engine sender, a bypass after releasing
  -- its effect's freeze (lib/fx_hold.lua); neither touches the mix (the FX
  -- page's K3 toggles them, lib/pages/fx.lua)
  S.register_fx_params({
    name = "bypass",
    count = #M.BYPASS_ORDER,
    add = function()
      for _, effect in ipairs(M.BYPASS_ORDER) do
        local bypass = M.BYPASS[effect]
        params:add{
          type = "binary",
          id = bypass.param_id,
          name = bypass.name,
          behavior = "toggle",
          default = 0,
          -- a bypass ends its effect's freeze first (design §7.3), so the
          -- engine keeps no freeze for the lift (S.lib.fx_hold, included
          -- later: read at each use)
          action = function(x)
            if x == 1 then S.lib.fx_hold.release(effect) end
            send_param_to_engine(bypass.param_id, x)
          end,
        }
        S.engine_senders[bypass.param_id] = function(value) engine.setBypass(bypass.engine_effect, value) end
      end
    end,
  })

  -- #1391: the engine gate's global repair: each bypass from its param.
  -- Registered ahead of S.lib.fx_hold's freezes (included later), so a
  -- lifted bypass re-creates its effect before its freeze is sent, and a
  -- bypassed one (its freeze released first, design §7.3) is bypassed
  -- before its freeze's 0
  S.register_engine_resend({name = "bypasses", fn = function()
    for _, effect in ipairs(M.BYPASS_ORDER) do
      local id = M.BYPASS[effect].param_id
      if params.lookup[id] then send_param_to_engine(id, params:get(id)) end
    end
  end})

  -- 3.8's delay into the reverb (design §7.1), after the bypass params: how
  -- much of the delay's return feeds the reverb, 0-1 (1, the default, is
  -- 3.7's). Its engine sender is the reverb's (setReverb's fourth value,
  -- lib/engine_sync.lua); a continuous scene global and a global LFO
  -- destination
  M.DELAY_TO_REVERB = {param_id = "delay_to_reverb", name = "delay to reverb", lfo_label = "dly>rev"}
  S.register_fx_params({
    name = "sends",
    count = 1,
    add = function()
      local id = M.DELAY_TO_REVERB.param_id
      params:add{
        type = "control",
        id = id,
        name = M.DELAY_TO_REVERB.name,
        controlspec = controlspec.new(0, 1, "lin", 0.01, 1),
        formatter = send_percent,
        action = function(x)
          note_param_edit(id)  -- a page randomize sets it: an edit ends its undo
          send_param_to_engine(id, x)
        end,
      }
    end,
  })
  S.register_scene_field({id = M.DELAY_TO_REVERB.param_id, default = 1})
  S.register_lfo_global_destination(M.DELAY_TO_REVERB.lfo_label, M.DELAY_TO_REVERB.param_id)

  return M
end
