-- tools/factory/lib/sets/tide.lua
-- tide: slow synth drones washing through the reverb, the delay and the
-- shimmer, with no samples and nothing to plug in. It is the set Strata
-- loads the first time it starts: the scene sequencer is on, so it moves
-- through its six scenes by itself, 20 seconds each with a 6 second fade,
-- and starts again from the first. To stay on one scene, turn `seq` off on
-- SCENES. On every scene, macro 1 (MOD) opens the brightness and macro 2
-- adds space; the morph's four corners are the first four scenes. Recalling
-- a scene sets the tempo to 70.
--
-- Scenes:
-- 1 `low tide`: a sub, a wavetable and an additive drone on A, deep in the
--   reverb, the wavetable slowly changing shape. Try: on MAIN, pick voice 3
--   with E2 and, with `>` on its first field (`tilt`), turn E3 down to
--   brighten the additive drone.
-- 2 `glass`: the additive drone turns glassy beside a ring voice and a
--   string that plucks itself, an octave of shimmer above, echoes bouncing
--   left and right. Try: press K2 on SEQ, and the string plucks on its steps.
-- 3 `breath`: noise and vowel voices, each through its own filter, slow
--   LFOs opening and closing the filters, scatter nudging the grains.
--   Try: raise the scatter depth on MOD for a restless breath.
-- 4 `swell`: a wide saw pad over fm and a sub, the grain density rising
--   and falling. Try: turn macro 1 for a brighter pad, macro 2 for a
--   larger room.
-- 5 `undertow`: resonator, folder and pulse voices modulating each other,
--   mutations nudging their settings every few seconds. Try: lock a voice
--   you like (ALT+K3 on MAIN) and let the others keep moving.
-- 6 `open water`: all seven voices together, the effects open. Try: stop
--   a few voices with K3 on MAIN and listen to what is left.

-- How the recipe is built. Each scene starts from a quiet baseline (every
-- voice off, the effects at the set's resting values, no LFO, scatter or
-- mutation), then sets that scene's voices, effects and movement and saves
-- it. Every value here is a draft for tuning by ear on the devices.
--
-- The voices are laid out for the tour. A voice that sounds in one scene
-- and changes type in the next is cut when the fade ends (the engine cuts
-- a running voice's synth on a type switch), and a voice that keeps
-- sounding slides to the next scene's freq through the fade. So a voice
-- sounding in a scene keeps its type and freq in the next one, the last to
-- the first included; a voice changes type only while it is stopped:
--
--   voice      1 low tide  2 glass   3 breath  4 swell  5 undertow  6 open water
--   1          sub 55      -         -         sub 55   -           sub 55
--   2          wave 110    -         noise     -        -           wave 110
--   3          add 164.81  add 164.81 -        saw 220  -           add 164.81
--   4          -           -         formant   -        reso 73.42  reso 73.42
--   5          -           -         formant   -        fold 55     fold 55
--   6          -           karplus   -         -        pulse 110   pulse 110
--   7          -           ring      -         fm 110   -           karplus 440
--
-- `low tide` parks voices 4 to 7 (type and freq set, the voice stopped) on
-- `open water`'s types and freqs, so the wrap from the last scene to the
-- first stops them without a cut or a slide.
--
-- The first run: `low tide`'s wave (voice 2) has a half-second attack, so
-- a first run is heard within about a second of the load; the sub (2 s)
-- and the additive drone (8 s) swell in under it.

local TEMPO = 70  -- every scene's tempo (a rig param: the scenes keep it)

-- The option indexes the recipe uses (v<i>_type, v<i>_filter_type,
-- filter_type, v<i>_seq_gate, delay_division, strata_lfo<n>_shape,
-- shimmer_interval), named so the scenes read as words
local TYPE = {resonator = 1, fm = 2, folder = 3, sub = 4, pulse = 5, karplus = 6, ring = 7, wave = 8, additive = 9,
  noise = 10, saw = 11, formant = 12}
local FILTER = {lowpass = 1, highpass = 2, bandpass = 3}
local GATE = {accent = 1}
local DIVISION = {dotted_quarter = 10}
local SHAPE = {sine = 1, tri = 2, drunk = 8}
local OCTAVE_UP = 3

-- S.constants.NUM_VOICES and NUM_LFOS, which the helpers do not expose
local NUM_VOICES = 7
local NUM_LFOS = 6
local SILENT = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
-- The plucked string's steps (voice 6 in glass, voice 7 in open water):
-- sparse accents. The voice's gate is set to accent, so the patterns never
-- gate it, and every other scene clears the steps, so playing the patterns
-- never starts a voice a scene keeps stopped
local PLUCKS = {12, 0, 0, 0, 0, 0, 8, 0, 0, 0, 10, 0, 0, 0, 0, 6}
local PLUCK_VOICES = {6, 7}

-- A macro row's ends are positions along the param's range (0-1): these
-- turn a value into its position. FILTER_FREQ is the range of filter_freq
-- (lib/params_setup.lua) and of v<i>_filter_freq (lib/voice_mix.lua),
-- both controlspec.new(20, 20000, "exp", ...). It is written here, not
-- read from the spec, because a recipe reaches the script only through
-- its helpers, and the recipes test runs build() with stand-in helpers
-- and no session to read a spec from
local FILTER_FREQ = {20, 20000}
local function filter_position(hz) return math.log(hz / FILTER_FREQ[1]) / math.log(FILTER_FREQ[2] / FILTER_FREQ[1]) end
local TILT_MAX = 3  -- additive's tilt, 0-3 linear: lower is brighter
local function tilt_position(tilt) return tilt / TILT_MAX end
local BRIGHT = {filter_freq = 16000, reverb_damp = 0.1}  -- macro 1's far ends
local SPACE = {reverb_mix = 0.75, reverb_size = 0.97}    -- macro 2's far ends

return {
  key = "tide",
  name = "tide",
  version = 1,
  audio = {},
  build = function(r)
    -- A voice's type and settings (sorted, so a build is the same every
    -- time) as v<i>_<key>, leaving it stopped
    local function park(i, type_index, settings)
      r.set("v" .. i .. "_type", type_index)
      local keys = {}
      for key in pairs(settings) do keys[#keys + 1] = key end
      table.sort(keys)
      for _, key in ipairs(keys) do r.set("v" .. i .. "_" .. key, settings[key]) end
    end

    -- The same, then start it
    local function voice(i, type_index, settings)
      park(i, type_index, settings)
      r.voice(i, true)
    end

    -- One engine LFO, on and homed on a destination
    local function lfo(n, dest_id, shape, rate, depth)
      r.lfo_home(n, dest_id)
      r.set("strata_lfo" .. n .. "_shape", shape)
      r.set("strata_lfo" .. n .. "_rate", rate)
      r.set("strata_lfo" .. n .. "_depth", depth)
      r.set("strata_lfo" .. n, 1)
    end

    -- Macro 1 brightness (the master filter opens, the reverb's damping
    -- lifts, and row 3 a voice's own brightness where the scene has one),
    -- macro 2 space (the reverb's level and size). A macro's targets are
    -- the LFO destinations (S.lib.macros.target_ids()), so a voice's
    -- brightness is its main (v<i>_main: additive's tilt) or its own filter
    -- (v<i>_filter_freq), never a type's own param. Each scene's rows start
    -- at that scene's own values, so a macro at 0 is the scene as saved and
    -- turning it up only opens it further. The rows are a scene's own, so
    -- every scene writes all of them (an empty row 3 as "")
    local function macros(s)
      r.macro(1, 1, "filter_freq", filter_position(s.filter_freq), filter_position(BRIGHT.filter_freq))
      r.macro(1, 2, "reverb_damp", s.reverb_damp, BRIGHT.reverb_damp)  -- low above high: it falls
      if s.timbre then
        r.macro(1, 3, s.timbre[1], s.timbre[2], s.timbre[3])
      else
        r.macro(1, 3, "", 0, 1)
      end
      r.macro(2, 1, "reverb_mix", s.reverb_mix, SPACE.reverb_mix)
      r.macro(2, 2, "reverb_size", s.reverb_size, SPACE.reverb_size)
    end

    -- The effects a scene sets, with its macros' rows starting at them
    local function effects(s)
      r.set("filter_freq", s.filter_freq)
      r.set("reverb_mix", s.reverb_mix)
      r.set("reverb_size", s.reverb_size)
      r.set("reverb_damp", s.reverb_damp)
      macros(s)
    end

    -- The quiet baseline every scene starts from
    local function baseline()
      for i = 1, NUM_VOICES do
        r.voice(i, false)
        r.set("v" .. i .. "_mod_source_1", 0)
        r.set("v" .. i .. "_filter_mix", 0)
        r.set("v" .. i .. "_pan", 0)
      end
      for _, i in ipairs(PLUCK_VOICES) do r.pattern(i, SILENT) end
      for n = 1, NUM_LFOS do r.set("strata_lfo" .. n, 0) end
      r.set("master_density", 1)
      r.set("drift_amount", 0.01)
      r.set("filter_type", FILTER.lowpass)
      r.set("filter_res", 0.1)
      r.set("filter_mix", 1)
      r.set("delay_mix", 0)
      r.set("delay_feedback", 0.4)
      r.set("delay_pingpong", 0)
      r.set("delay_sync", 0)
      r.set("delay_time", 0.6)
      r.set("delay_to_reverb", 1)
      r.set("shimmer_interval", OCTAVE_UP)
      r.set("shimmer_delay", 0)
      r.set("shimmer_reverb", 0)
      r.set("scatter", 0)
      r.set("mutation_enabled", 0)
    end

    -- The voices that stay on one type and freq across a tour step (the
    -- layout above), shared by the scenes that hold them
    local SUB_FREQ, WAVE_FREQ, ADDITIVE_FREQ = 55, 110, 164.81
    local RESONATOR_FREQ, FOLDER_FREQ, PULSE_FREQ, OPEN_KARPLUS_FREQ = 73.42, 55, 110, 440

    r.set("tempo", TEMPO)  -- rig: the packer drops its line, the scenes keep it

    ---------------------------------------------------------------------------
    -- 1 low tide: sub, wave and additive drones in the reverb, a slow LFO on
    -- the wave's morph. Voices 1-3 on A1, A2 and E3; the reverb carries it.
    -- The wave's short attack is the first run's first sound.
    ---------------------------------------------------------------------------
    baseline()
    voice(1, TYPE.sub, {freq = SUB_FREQ, drift = 0.03, amp = 0.32, attack = 2, release = 12,
      grain_size = 0.3, grain_density = 12})
    voice(2, TYPE.wave, {freq = WAVE_FREQ, morph = 0.35, morphRate = 0.03, morphDepth = 0.3, detune = 0.006, amp = 0.26,
      pan = -0.3, attack = 0.5, release = 12, grain_size = 0.25, grain_density = 14})
    voice(3, TYPE.additive, {freq = ADDITIVE_FREQ, tilt = 1.6, stretch = 0, oddEven = 0.4, wander = 0.1, amp = 0.22,
      pan = 0.3, attack = 8, release = 12, grain_size = 0.25, grain_density = 14})
    -- parked on open water's types and freqs, for the wrap
    park(4, TYPE.resonator, {freq = RESONATOR_FREQ})
    park(5, TYPE.folder, {freq = FOLDER_FREQ})
    park(6, TYPE.pulse, {freq = PULSE_FREQ})
    park(7, TYPE.karplus, {freq = OPEN_KARPLUS_FREQ})
    lfo(1, "v2_main", SHAPE.sine, 0.04, 40)  -- the wave's morph, one sweep every 25 s
    -- macro 1's row 3: the additive drone's tilt (its main) falling, brighter
    effects({filter_freq = 3500, reverb_mix = 0.5, reverb_size = 0.88, reverb_damp = 0.45,
      timbre = {"v3_main", tilt_position(1.6), tilt_position(0.5)}})
    r.scene(1, "low tide")

    ---------------------------------------------------------------------------
    -- 2 glass: additive (voice 3 carried on from low tide, glassier: a lower
    -- tilt and stretched partials), ring and a self-plucking karplus under
    -- an octave of shimmer, the delay in ping-pong on a dotted quarter.
    ---------------------------------------------------------------------------
    baseline()
    voice(3, TYPE.additive, {freq = ADDITIVE_FREQ, tilt = 1.0, stretch = 0.35, oddEven = 0.6, wander = 0.15, amp = 0.65,
      pan = 0, attack = 6, release = 10, grain_size = 0.2, grain_density = 14})
    voice(6, TYPE.karplus, {freq = 329.63, decay = 7, damping = 0.3, excite = 0.5, amp = 0.9, pan = -0.4,
      attack = 0.01, release = 4, seq_gate = GATE.accent})
    voice(7, TYPE.ring, {freq = 659.26, ratio = 2.76, mod = 0.15, brightness = 0.7, amp = 0.6, pan = 0.4,
      attack = 5, release = 8, grain_size = 0.15, grain_density = 16})
    r.pattern(6, PLUCKS)
    r.set("delay_sync", 1)
    r.set("delay_division", DIVISION.dotted_quarter)
    r.set("delay_feedback", 0.55)
    r.set("delay_mix", 0.3)
    r.set("delay_pingpong", 1)
    r.set("shimmer_delay", 0.3)
    r.set("shimmer_reverb", 0.45)
    effects({filter_freq = 12000, reverb_mix = 0.45, reverb_size = 0.85, reverb_damp = 0.3})
    r.scene(2, "glass")

    ---------------------------------------------------------------------------
    -- 3 breath: noise and formant voices through their own filters, LFOs on
    -- the cutoffs (the fast vfilt destination), scatter on size and cutoff.
    ---------------------------------------------------------------------------
    baseline()
    voice(2, TYPE.noise, {freq = 220, color = 0.45, grit = 0.2, dust = 4, q = 0.04, bank = 0.8, amp = 0.8,
      pan = -0.2, attack = 6, release = 8, filter_type = FILTER.bandpass, filter_freq = 900, filter_res = 0.15,
      filter_mix = 1})
    voice(4, TYPE.formant, {freq = 110, formant = 1, vowel = 0.3, bw = 0.4, amp = 0.75, pan = 0.1, attack = 6,
      release = 8, filter_type = FILTER.lowpass, filter_freq = 2000, filter_res = 0.2, filter_mix = 1})
    voice(5, TYPE.formant, {freq = 164.81, formant = 1.2, vowel = 0.7, bw = 0.5, amp = 0.6, pan = 0.5,
      attack = 8, release = 8, filter_type = FILTER.lowpass, filter_freq = 3000, filter_res = 0.2, filter_mix = 1})
    lfo(2, "v2_filter_freq", SHAPE.sine, 0.07, 35)
    lfo(3, "v4_filter_freq", SHAPE.tri, 0.05, 40)
    lfo(4, "v5_filter_freq", SHAPE.drunk, 0.1, 30)
    r.set("scatter_depth", 25)
    r.set("scatter_rate", 0.08)
    r.set("scatter_pitch", 0)
    r.set("scatter_pos", 0)
    r.set("scatter_size", 1)
    r.set("scatter_cutoff", 1)
    r.set("scatter_amp", 0)
    r.set("scatter", 1)
    -- macro 1's row 3: the low vowel's filter opening
    effects({filter_freq = 6000, reverb_mix = 0.5, reverb_size = 0.8, reverb_damp = 0.5,
      timbre = {"v4_filter_freq", filter_position(2000), filter_position(8000)}})
    r.scene(3, "breath")

    ---------------------------------------------------------------------------
    -- 4 swell: a saw pad over fm and sub, macro 1 brightness (the pad's own
    -- filter), macro 2 space, an LFO on master density.
    ---------------------------------------------------------------------------
    baseline()
    voice(1, TYPE.sub, {freq = SUB_FREQ, drift = 0.02, amp = 0.35, attack = 8, release = 12, grain_size = 0.3,
      grain_density = 12})
    voice(7, TYPE.fm, {freq = 110, ratio = 2, index = 1.2, modFreq = 0.03, amp = 0.2, pan = -0.3, attack = 6,
      release = 10, grain_size = 0.2, grain_density = 15})
    -- the pad: its own lowpass open, its voice filter (macro 1's row 3)
    -- holding it dark until the macro opens it
    voice(3, TYPE.saw, {freq = 220, width = 0.5, detune = 0.009, cutoff = 4000, res = 0.25, amp = 0.26, pan = 0.2,
      attack = 8, release = 10, grain_size = 0.3, grain_density = 14, grain_spread = 0.7,
      filter_type = FILTER.lowpass, filter_freq = 1000, filter_res = 0.2, filter_mix = 1})
    lfo(5, "master_density", SHAPE.sine, 0.03, 30)  -- one rise and fall every 33 s
    effects({filter_freq = 8000, reverb_mix = 0.45, reverb_size = 0.9, reverb_damp = 0.5,
      timbre = {"v3_filter_freq", filter_position(1000), filter_position(9000)}})
    r.scene(4, "swell")

    ---------------------------------------------------------------------------
    -- 5 undertow: resonator, folder and pulse cross-modulating in a ring
    -- (pulse shapes the resonator's level, the resonator the folder's pitch,
    -- the folder the pulse's level), mutations on.
    ---------------------------------------------------------------------------
    baseline()
    voice(4, TYPE.resonator, {freq = RESONATOR_FREQ, rq = 0.06, noise = 0.4, mod1 = 0.08, mod2 = 0.12, amp = 0.42,
      pan = -0.3, attack = 6, release = 10, mod_source_1 = 6, mod_amp_amt_1 = 0.7})
    voice(5, TYPE.folder, {freq = FOLDER_FREQ, fold = 1.8, mod = 0.3, amp = 0.3, pan = 0.3, attack = 5, release = 8,
      mod_source_1 = 4, mod_freq_amt_1 = 0.15})
    voice(6, TYPE.pulse, {freq = PULSE_FREQ, width = 0.3, cutoff = 1200, res = 0.45, amp = 0.28, pan = 0, attack = 4,
      release = 8, mod_source_1 = 5, mod_amp_amt_1 = 0.5,
      filter_type = FILTER.lowpass, filter_freq = 1500, filter_res = 0.2, filter_mix = 1})
    r.set("mutation_rate", 3)
    r.set("mutation_probability", 0.12)
    r.set("mutation_amount", 0.25)
    r.set("mutation_enabled", 1)
    r.set("delay_time", 1.1)
    r.set("delay_feedback", 0.45)
    r.set("delay_mix", 0.2)
    r.set("delay_pingpong", 0.3)
    effects({filter_freq = 2500, reverb_mix = 0.4, reverb_size = 0.75, reverb_damp = 0.6,
      timbre = {"v6_filter_freq", filter_position(1500), filter_position(6000)}})
    r.scene(5, "undertow")

    ---------------------------------------------------------------------------
    -- 6 open water: all seven voices, quieter each, the effects open:
    -- undertow's three on their types and freqs (no longer modulating each
    -- other), low tide's three on theirs, and a plucked string on top.
    ---------------------------------------------------------------------------
    baseline()
    voice(1, TYPE.sub, {freq = SUB_FREQ, drift = 0.03, amp = 0.28, attack = 8, release = 12, grain_size = 0.3,
      grain_density = 12})
    voice(2, TYPE.wave, {freq = WAVE_FREQ, morph = 0.5, morphRate = 0.04, morphDepth = 0.3, detune = 0.006, amp = 0.18,
      pan = -0.5, attack = 8, release = 12, grain_size = 0.25, grain_density = 14})
    voice(3, TYPE.additive, {freq = ADDITIVE_FREQ, tilt = 1.2, stretch = 0.1, oddEven = 0.5, wander = 0.1, amp = 0.2,
      pan = 0.5, attack = 8, release = 12, grain_size = 0.25, grain_density = 14})
    voice(4, TYPE.resonator, {freq = RESONATOR_FREQ, rq = 0.08, noise = 0.3, amp = 0.18, pan = -0.2, attack = 6,
      release = 10})
    voice(5, TYPE.folder, {freq = FOLDER_FREQ, fold = 1.2, mod = 0.2, amp = 0.12, pan = 0.2, attack = 5, release = 8})
    voice(6, TYPE.pulse, {freq = PULSE_FREQ, width = 0.4, cutoff = 1200, res = 0.3, amp = 0.12, pan = 0, attack = 4,
      release = 8, filter_type = FILTER.lowpass, filter_freq = 2500, filter_res = 0.2, filter_mix = 1})
    voice(7, TYPE.karplus, {freq = OPEN_KARPLUS_FREQ, decay = 6, damping = 0.35, excite = 0.25, amp = 0.4, pan = 0.6,
      attack = 0.01, release = 4, seq_gate = GATE.accent})
    r.pattern(7, PLUCKS)
    lfo(1, "v2_main", SHAPE.sine, 0.03, 40)
    lfo(5, "master_density", SHAPE.sine, 0.02, 20)
    r.set("scatter_depth", 15)
    r.set("scatter_rate", 0.05)
    r.set("scatter_pitch", 0)
    r.set("scatter_pos", 0)
    r.set("scatter_size", 1)
    r.set("scatter_cutoff", 0)
    r.set("scatter_amp", 0)
    r.set("scatter", 1)
    r.set("delay_sync", 1)
    r.set("delay_division", DIVISION.dotted_quarter)
    r.set("delay_feedback", 0.5)
    r.set("delay_mix", 0.25)
    r.set("delay_pingpong", 1)
    r.set("shimmer_reverb", 0.3)
    -- macro 1's row 3: the additive drone's tilt, as in low tide
    effects({filter_freq = 10000, reverb_mix = 0.5, reverb_size = 0.92, reverb_damp = 0.4,
      timbre = {"v3_main", tilt_position(1.2), tilt_position(0.4)}})
    r.scene(6, "open water")

    ---------------------------------------------------------------------------
    -- The set's own params (not in scenes): the morph's corners on scenes 1
    -- to 4, and the scene sequencer touring all six, set last so it never
    -- runs while the scenes are built
    ---------------------------------------------------------------------------
    r.set("morph_a", 1)
    r.set("morph_b", 2)
    r.set("morph_c", 3)
    r.set("morph_d", 4)
    r.set("scene_sequence_length", 6)
    r.set("scene_duration", 20)
    r.set("scene_transition_time", 6)
    r.set("scene_chance_next", 100)
    r.set("scene_chance_previous", 0)
    r.set("scene_chance_random", 0)
    r.set("scene_sequencer_enabled", 1)
  end,
}
