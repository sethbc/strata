-- tools/factory/lib/sets/cuts.lua
--
-- **cuts** plays three samples from its buffers: a two-bar drum loop cut
-- into 16 slices (slot 1), a short melody in A minor (slot 2) and a slow,
-- wide haze of air (slot 3). Each scene is a bed of the phrase or the air
-- that sounds on its own; press K2 on SEQ to play the patterns and the
-- sliced beat comes in. Everything runs at 96 BPM: change the tempo with
-- ALT+E3 on SEQ and the beat and the phrase stretch to follow it.
--
-- Scenes:
-- 1 `loop`: the beat's 16 slices played in order rebuild the loop over the
--   phrase. Try moving a step's `slice` on SEQ (hold ALT+K2 on a step,
--   then let go, to open its edit view).
-- 2 `shuffle`: the same slices out of order, with ratchets and a chance
--   lane five steps long, so no two bars drop the same hits. Try the
--   `len chance` row in SEQ's edit view, or a quick ALT+K2 for a new
--   pattern.
-- 3 `halves`: voice 1 alternates its own two one-bar patterns, A A B A,
--   while voice 5 plays hats on 12 steps with lanes of 5 and 7. Try SEQ's
--   `letter` row in the edit view to switch letters by hand (or the grid's
--   voices page, with a grid).
-- 4 `melt`: the phrase smeared in long, slow grains, the beat at half
--   speed and a fourth down into a synced delay. Try FX's delay rows.
-- 5 `dust`: the air, with sparks of the beat, and a beat thinned out by
--   step conditions (`1:2`, `pre` and the others), so it changes bar by
--   bar. Try a step's `cond` row in SEQ's edit view.
-- 6 `turn`: everything at once. The chain is set up over scenes 1 to 4,
--   four bars each, and left off: turn on the `chain` row in SEQ's edit
--   view (its chain section) and the patterns walk through the first four
--   scenes.

-- How the recipe is built (not part of the user page):
-- - Voice 1 is the sliced beat in every scene: buffer scan 1, one shot,
--   follow stretch and slices `one`, the facts' "sliced loop on the beat"
--   (docs/user/voices-and-grains.md). Voice 2 is the phrase, voice 3 the
--   air, voice 4 a second reader of the beat (hats in `turn`, sparks in
--   `dust`), voice 5 the hat layer of `halves` only. Pulse step mode, so
--   with the patterns stopped every voice sounds and a one-shot beat falls
--   silent after its pass: the bed voices have no steps and carry the
--   scene.
-- - Params, steps, lanes and letters all carry over from one scene to the
--   next in the session, so each scene sets every voice it uses from
--   VOICE_BASE and every effect from FX_BASE, plus its own values, and
--   writes each pattern whole through `pattern`: every step cleared first
--   (`clear = true`), every lane back to follow and the order off, then its
--   own steps, lanes and order. A voice a scene stops is cleared the same
--   way, since a step starts a stopped voice when the patterns play.
-- - `halves` leaves letter B on voice 1 in the later scenes, with the order
--   off: a second bar a player can switch to, which plays nothing unless
--   they do. The helpers have no call that makes a letter unused again.
-- - A voice a scene stops keeps the params it last had (`voice` sets only
--   the running ones), so a player who starts it hears the sound it had in
--   the set; that is meant, not a leak.
-- - Voice 4 is given the pulse type (never heard on a buffer voice) because
--   its own, sub, has no pan for a scene to keep.
-- - Levels: the three files are normalized (the slot's gain brings each
--   peak to full scale), and the voices' amps are drafted by the scene
--   meter to a bed near -20 dBFS with the patterns stopped.

-- The samples' slots, and each voice's source option (1 synth, 2-9 buf 1-8)
local SLOT = {beat = 1, phrase = 2, air = 3}
local SOURCE = {beat = 2, phrase = 3, air = 4}

-- The files' settings: the beat in equal slices (the samples record's mode
-- 2), one an eighth note; the phrase's key note, A3 (MIDI 57)
local SLICE_MODE_EQUAL = 2
local BEAT_SLICES = 16
local PHRASE_KEY = 57

-- Option indexes
local SCAN = {wrap = 1, bounce = 2, one_shot = 3}
local FOLLOW = {off = 1, stretch = 2}
local SLICES = {off = 1, one = 2}
local CLOUD = {density = 1, overlap = 2}
local FILTER = {lowpass = 1, highpass = 2, bandpass = 3}
local DIVISION = {d16 = 3, d8 = 5, d4 = 6}
local GATE_MODE = {pulse = 4}
local TYPE_PULSE = 5  -- v<i>_type's option for pulse
local DELAY_DIVISION = {d8 = 6, d8_dotted = 7, d4 = 9}

local TEMPO = 96
local NUM_VOICES = 7       -- S.constants.NUM_VOICES
local PATTERN_LENGTH = 16  -- S.constants.PATTERN_LENGTH
local LANES = {"a", "b", "chance", "repeats", "gate"}  -- S.lib.lanes.LANES

-- Every voice param a scene changes, at the value it has when a scene does
-- not name it (a buffer voice, playing clean and centered)
local VOICE_BASE = {
  amp = 0.5, pan = 0, attack = 0.01, release = 1,
  buf_pos = 0, buf_rate = 1, buf_scan = 1, scan_mode = SCAN.wrap, follow = FOLLOW.stretch, slices = SLICES.off,
  loop_length = 1, loop_start = 0,
  grain_size = 0.1, grain_density = 20, grain_cloud = CLOUD.overlap, grain_overlap = 2, grain_pitch = 1,
  grain_spread = 0, grain_prob = 100, pan_wander = 0, pan_jitter = 0, pitch_jitter = 0, size_jitter = 0, reverse = 0,
  filter_type = FILTER.lowpass, filter_freq = 5000, filter_res = 0.2, filter_mix = 0,
  dry = 1, delay_send = 0, reverb_send = 0.3,
  seq_division = DIVISION.d8, seq_length = 16, seq_gate = GATE_MODE.pulse, seq_gate_length = 1,
  seq_gate_release = 0.05, seq_swing = 50,
}

-- The sliced beat: short overlapping grains that follow the scan closely
local BEAT = {
  amp = 0.6, scan_mode = SCAN.one_shot, slices = SLICES.one, grain_size = 0.05, grain_overlap = 2,
  delay_send = 0.15, reverb_send = 0.15,
}

-- The phrase as a bed: long soft grains, a little spread, lowpassed
local PHRASE_BED = {
  amp = 1, attack = 2, release = 4, grain_size = 0.25, grain_overlap = 3, grain_spread = 0.05, pan_wander = 30,
  filter_freq = 2600, filter_mix = 1, reverb_send = 0.6,
}

-- The air: wide, slow grains (the file is stereo)
local AIR_BED = {
  amp = 0.8, attack = 3, release = 5, grain_size = 0.3, grain_overlap = 3, grain_spread = 0.2,
  reverb_send = 0.5,
}

-- Every effect a scene changes, at its value when a scene does not name it
local FX_BASE = {
  master_density = 1, drift_amount = 0.005,
  filter_mix = 0,
  delay_mix = 0, delay_feedback = 0.4, delay_sync = 0, delay_time = 0.375, delay_division = DELAY_DIVISION.d8_dotted,
  delay_pingpong = 0,
  reverb_mix = 0.3, reverb_size = 0.6, reverb_damp = 0.5, delay_to_reverb = 0.5,
  shimmer_delay = 0, shimmer_reverb = 0,
  mutation_enabled = 0,
}

-- The beat's slices by what starts them (beat.scd's pattern strings)
-- kick 1 6 9 | snare 3 7 11 15 | hat 2 4 5 10 12 14 | open hat 8 16 | 13 empty at its start

-- A copy of each table merged in order, the later winning
local function merged(...)
  local out = {}
  for index = 1, select("#", ...) do
    for key, value in pairs(select(index, ...)) do out[key] = value end
  end
  return out
end

-- The keys of a table, sorted (so a build always sets them in one order;
-- loop_length comes before loop_start, as a scene's lines need)
local function sorted_keys(t)
  local keys = {}
  for key in pairs(t) do keys[#keys + 1] = key end
  table.sort(keys)
  return keys
end

return {
  key = "cuts",
  name = "cuts",
  version = 1,
  audio = {"beat.wav", "phrase.wav", "air.wav"},
  build = function(r)
    -- A voice from the base, its role and the scene's own values; its
    -- source first, then the rest in key order
    local function voice(v, source, ...)
      local values = merged(VOICE_BASE, ...)
      r.set("v" .. v .. "_source", source)
      for _, key in ipairs(sorted_keys(values)) do r.set("v" .. v .. "_" .. key, values[key]) end
    end

    local function fx(values)
      local all = merged(FX_BASE, values or {})
      for _, key in ipairs(sorted_keys(all)) do r.set(key, all[key]) end
    end

    -- Voice v's playing pattern, written whole: its order off, every lane
    -- back to follow, every step cleared, then the steps given, each
    -- {level, slice, attrs} or 0 (off), and the lanes given (lane = length)
    local function pattern(v, steps, lanes)
      r.letters(v, {})
      for _, lane in ipairs(LANES) do r.lane_length(v, lane, nil) end
      for step = 1, PATTERN_LENGTH do
        local entry = (steps or {})[step]
        if entry == 0 or entry == nil then
          r.step(v, step, 0, {clear = true})
        else
          r.step(v, step, entry[1], merged({clear = true, slice = entry[2]}, entry[3] or {}))
        end
      end
      for _, lane in ipairs(LANES) do
        if lanes and lanes[lane] then r.lane_length(v, lane, lanes[lane]) end
      end
    end

    -- Exactly these voices run; every other voice's pattern is emptied,
    -- since a step starts a stopped voice when the patterns play
    local function running(list)
      local on = {}
      for _, v in ipairs(list) do on[v] = true end
      for v = 1, NUM_VOICES do
        r.voice(v, on[v] == true)
        if not on[v] then pattern(v) end
      end
    end

    -- The set's audio (each normalized), its tempo, and the chain's
    -- settings (PSET only: scenes never hold them), prepared over scenes 1
    -- to 4 and left off
    r.set("tempo", TEMPO)  -- rig: the packer drops its line, every scene keeps it
    r.file(SLOT.beat, "beat.wav", {tempo = TEMPO, mode = SLICE_MODE_EQUAL, count = BEAT_SLICES, normalize = true})
    r.file(SLOT.phrase, "phrase.wav", {tempo = TEMPO, key = PHRASE_KEY, normalize = true})
    r.file(SLOT.air, "air.wav", {normalize = true})
    r.set("seq_chain", 0)
    r.set("seq_chain_from", 1)
    r.set("seq_chain_scenes", 4)
    r.set("seq_chain_bars", 4)
    -- Voice 4 starts on sub, the one type with no pan, so a scene would not
    -- keep its pan: a buffer voice's type is never heard, so give it pulse
    r.set("v4_type", TYPE_PULSE)

    -- 1 loop: the slices in order at an eighth each rebuild the two bars,
    -- downbeats accented; the phrase at its own time underneath
    voice(1, SOURCE.beat, BEAT)
    voice(2, SOURCE.phrase, PHRASE_BED)
    pattern(1, {
      {15, 1}, {11, 2}, {12, 3}, {11, 4}, {14, 5}, {11, 6}, {12, 7}, {11, 8},
      {15, 9}, {11, 10}, {12, 11}, {11, 12}, {14, 13}, {11, 14}, {12, 15}, {11, 16},
    })
    pattern(2)
    fx({reverb_mix = 0.4})
    running({1, 2})
    r.scene(1, "loop")

    -- 2 shuffle: a bar of sixteenths, each step a slice's first half, out
    -- of order, with ratchets on the hats and swing; the chance lane is
    -- five cells long (steps 1-5's prob), so its drops walk across the bar.
    -- The phrase plays backward in part, at half speed, darker
    voice(1, SOURCE.beat, BEAT, {seq_division = DIVISION.d16, seq_gate_length = 0.7, seq_swing = 56})
    voice(2, SOURCE.phrase, PHRASE_BED, {buf_scan = 0.5, reverse = 40, grain_size = 0.15, filter_freq = 1800})
    pattern(1, {
      {15, 1}, {9, 2, {prob = 50}}, {13, 9}, {9, 12, {prob = 80}}, {15, 3, {prob = 35}},
      {10, 4, {ratchet = 2}}, {13, 6}, {8, 5}, {14, 1}, {9, 14},
      {12, 9}, {10, 8}, {15, 7}, {9, 10, {ratchet = 3}}, {15, 15}, {8, 2, {ratchet = 4}},
    }, {chance = 5})
    pattern(2)
    fx({reverb_mix = 0.35, reverb_size = 0.5})
    running({1, 2})
    r.scene(2, "shuffle")

    -- 3 halves: voice 1 plays one bar (8 eighths) a letter: A the beat's
    -- first bar, B its second bar re-cut, in the order A A B A. Voice 5
    -- reads the beat's hat slices on 12 sixteenths with its chance lane 5
    -- long and its repeats lane 7, so the three lengths drift apart. The
    -- air is the bed
    voice(1, SOURCE.beat, BEAT, {seq_length = 8, seq_gate_length = 0.9, pan = -0.15})
    voice(3, SOURCE.air, AIR_BED, {filter_freq = 3000, filter_mix = 1})
    voice(5, SOURCE.beat, BEAT, {
      amp = 0.45, pan = 0.4, seq_division = DIVISION.d16, seq_length = 12, seq_gate_length = 0.4,
      reverb_send = 0.3,
    })
    pattern(1, {{15, 1}, {11, 2}, {13, 3}, {11, 4}, {14, 5}, {11, 6}, {13, 7}, {10, 8}})
    r.letter(1, "B")
    pattern(1, {{15, 9}, {12, 13}, {13, 11}, {10, 12}, {15, 9}, {12, 6}, {14, 15}, {11, 16, {ratchet = 2}}})
    r.letter(1, "A")
    r.letters(1, {"A", "A", "B", "A"})
    -- voice 5: prob on steps 1-5 (the chance lane's cells), ratchets on
    -- steps 1-7 (the repeats lane's)
    pattern(5, {
      {9, 2}, {6, 4, {prob = 40}}, {8, 5, {ratchet = 2}}, {6, 10, {prob = 70}}, {9, 12, {prob = 55}},
      {7, 14, {ratchet = 3}}, {8, 2}, {6, 4}, {9, 10}, {6, 12}, {8, 14}, {7, 5},
    }, {chance = 5, repeats = 7})
    pattern(3)
    fx({reverb_mix = 0.3, reverb_size = 0.7})
    running({1, 3, 5})
    r.scene(3, "halves")

    -- 4 melt: the phrase scanned at an eighth of its speed in long grains,
    -- a little backward; the beat's slices in order on quarter notes, its
    -- scan at half speed (each slice lasts a quarter) and its rate 0.75, a
    -- fourth down (the kick stays above 30 Hz); the delay synced to a
    -- quarter, both voices sending to it
    voice(1, SOURCE.beat, BEAT, {
      buf_scan = 0.5, buf_rate = 0.75, grain_size = 0.12, grain_overlap = 3, seq_division = DIVISION.d4,
      delay_send = 0.5, reverb_send = 0.35,
    })
    voice(2, SOURCE.phrase, PHRASE_BED, {
      buf_scan = 0.12, follow = FOLLOW.off, grain_size = 0.45, grain_overlap = 4, grain_spread = 0.2, pan_wander = 60,
      reverse = 15, filter_freq = 3500, delay_send = 0.5, reverb_send = 0.8,
    })
    pattern(1, {
      {15, 1}, {11, 2}, {12, 3}, {11, 4}, {14, 5}, {11, 6}, {12, 7}, {11, 8},
      {15, 9}, {11, 10}, {12, 11}, {11, 12}, {14, 13}, {11, 14}, {12, 15}, {11, 16},
    })
    pattern(2)
    fx({
      delay_mix = 0.35, delay_feedback = 0.55, delay_sync = 1, delay_division = DELAY_DIVISION.d4, delay_pingpong = 0.5,
      reverb_mix = 0.4, reverb_size = 0.85,
    })
    running({1, 2})
    r.scene(4, "melt")

    -- 5 dust: the air up front; voice 4 throws sparse, tiny grains of the
    -- beat an octave up across the field (no steps, so it sounds stopped
    -- too); voice 1 plays the slices in order, highpassed, most of them
    -- under a condition, so each bar of the cycle differs
    voice(1, SOURCE.beat, BEAT, {
      amp = 0.5, filter_type = FILTER.highpass, filter_freq = 300, filter_mix = 1, delay_send = 0.4, reverb_send = 0.4,
    })
    voice(3, SOURCE.air, AIR_BED, {reverb_send = 0.6})
    voice(4, SOURCE.beat, {
      amp = 0.35, buf_scan = 0.25, grain_size = 0.03, grain_cloud = CLOUD.density, grain_density = 6, grain_prob = 50,
      grain_pitch = 2, grain_spread = 1, pan_jitter = 0.8, reverse = 50,
      filter_type = FILTER.highpass, filter_freq = 1500, filter_mix = 1, reverb_send = 0.7, delay_send = 0.3,
    })
    pattern(1, {
      {15, 1}, {9, 2, {cond = "!1:3"}}, {13, 3, {cond = "1:2"}}, 0,
      {10, 5, {cond = "3:4"}}, {12, 6, {cond = "pre"}}, {13, 7, {cond = "2:2"}}, 0,
      {15, 9}, 0, {13, 11, {cond = "1:4"}}, {9, 12, {cond = "!pre"}},
      0, {10, 14, {cond = "2:3"}}, {13, 15, {cond = "1:2"}}, {9, 16, {cond = "4:4"}},
    })
    pattern(3)
    pattern(4)
    fx({
      delay_mix = 0.25, delay_feedback = 0.45, delay_sync = 1, delay_division = DELAY_DIVISION.d8_dotted,
      delay_pingpong = 0.7, reverb_mix = 0.4, reverb_size = 0.8,
    })
    running({1, 3, 4})
    r.scene(5, "dust")

    -- 6 turn: the loop again with ratchets at each bar's end, the phrase
    -- and the air under it, and voice 4 doubling the hats on sixteenths,
    -- some by chance
    voice(1, SOURCE.beat, BEAT, {pan = -0.1})
    voice(2, SOURCE.phrase, PHRASE_BED, {amp = 0.7})
    voice(3, SOURCE.air, AIR_BED, {amp = 0.5})
    voice(4, SOURCE.beat, BEAT, {
      amp = 0.35, pan = 0.35, seq_division = DIVISION.d16, seq_gate_length = 0.35, reverb_send = 0.3,
    })
    pattern(1, {
      {15, 1}, {11, 2}, {12, 3}, {11, 4}, {14, 5}, {11, 6}, {12, 7}, {11, 8, {ratchet = 2}},
      {15, 9}, {11, 10}, {12, 11}, {11, 12}, {14, 13}, {11, 14}, {12, 15}, {12, 16, {ratchet = 3}},
    })
    pattern(4, {
      0, {8, 2}, 0, {6, 4, {prob = 60}}, 0, {8, 5}, 0, {6, 10, {prob = 60}},
      0, {8, 12}, 0, {6, 14, {prob = 60}}, 0, {8, 2}, {5, 4, {prob = 40}}, {7, 10, {ratchet = 2}},
    })
    pattern(2)
    pattern(3)
    fx({delay_mix = 0.2, delay_sync = 1, delay_division = DELAY_DIVISION.d8_dotted, reverb_mix = 0.35})
    running({1, 2, 3, 4})
    r.scene(6, "turn")
  end,
}
