-- chime: a just tuning, scale masks, step notes and chords
--
-- chime plays in one tuning for the whole set, ji normal (just intonation:
-- the thirds and fifths are pure ratios, not twelve equal steps). It has
-- twelve tones to the octave, so each scene's scale mask picks the tones
-- its voices may land on. Every scene sounds as soon as it is recalled,
-- with the patterns stopped; press K2 on SEQ to hear its step notes and
-- chords. No samples, and nothing to plug in, except a MIDI keyboard for
-- the last scene. Loading the set sets the tempo to 72 BPM. The tuning
-- stays chosen until you pick another in SETUP's scale & tuning editor.
--
-- 1 `bells`: a self-plucking karplus string and a ring voice over a
--   five-note mask (C D E G A), quantize on. Try: play the patterns, then
--   turn the karplus voice's freq on MAIN: it steps from tone to tone of
--   the mask and never leaves it.
-- 2 `choir`: formant and additive voices singing three-note chords in C
--   minor, two voices at a time, four extra notes in all (the standard
--   pool). Try: play the patterns and listen to the pure minor thirds; turn
--   the formant voice's `form` on MAIN for another vowel.
-- 3 `ladder`: a wave voice whose grains climb a chord of the scale and
--   come back down (intervals `chord`, arp `up-down`), over a soft
--   additive pad, in C lydian. Try: play the patterns: each step moves the
--   whole ladder; turn grain density for a faster or slower climb.
-- 4 `drone`: sub and resonator on a root and its pure fifth, the root
--   moved to D, under a shimmer a fifth up. Try: change `root` in the
--   scale settings and hear both voices follow it.
-- 5 `hands`: set for a MIDI keyboard: the scale off, so every key plays
--   one of the twelve just tones; each key opens an envelope on the
--   voice's filter, pressure opens the filter (or raises the karplus
--   voice's level) and slide moves the main control. With no keyboard it
--   plays a sparse pattern by itself. Try: play the patterns, then play
--   along on voice 7 or voice 6.

-- tools/factory/lib/sets/chime.lua: the recipe (4.0, Task 7d). The comment
-- above is the set's part of the user page; this one is for the builder.
-- Build: `lua tools/factory/lib/factory.lua build tools/factory/lib/sets/chime.lua
-- --out <scratch folder>`. The voices each scene uses are listed at its
-- start. A step's attributes stay on the step when its level goes back to
-- 0 and the helpers cannot clear them, so a voice's notes from an earlier
-- scene stay on silent steps of later ones: choir's chords count again in
-- ladder, drone and hands (verify.rules counts every step's chord), which
-- therefore hold no chords of their own.

-- The params' option indexes this recipe uses, by name
local SCALE_OFF, SCALE_CUSTOM = 1, 43             -- `scale`: off, ..., custom (the mask)
local ROOT_C, ROOT_D = 1, 3                       -- `root`: C, C#, D, ...
local TYPE = {sub = 4, karplus = 6, ring = 7, resonator = 1, fm = 2, wave = 8, additive = 9, formant = 12}
local GATE = {accent = 1, pulse = 4}              -- `v<i>_seq_gate`
local DIVISION = {eighth = 5, quarter = 6}        -- `v<i>_seq_division`
local DELAY_DIVISION = {eighth_dotted = 7, quarter = 9, quarter_dotted = 10, half = 11}
local SHIMMER = {fifth = 2, octave = 3}           -- `shimmer_interval`
local INTERVALS_CHORD, ARP_UP_DOWN = 4, 4         -- `v<i>_intervals`, `v<i>_arp`
local TARGET = {amp = 2, main = 4, cutoff = 8}    -- `v<i>_press_target`, `v<i>_slide_target`
local FILTER_LP = 1

-- The scale masks: bit k is the tone k steps above the root (C = bit 0)
local MASK = {
  pentatonic = 1 + 4 + 16 + 128 + 512,                    -- C D E G A: 661
  minor = 1 + 4 + 8 + 32 + 128 + 256 + 1024,              -- C D Eb F G Ab Bb: 1453
  lydian = 1 + 4 + 16 + 64 + 128 + 512 + 2048,            -- C D E F# G A B: 2773
  suspended = 1 + 4 + 32 + 128 + 1024,                    -- from D: D E G A C: 1189
}

local NUM_VOICES = 7
local SILENT = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}

return {
  key = "chime",
  name = "chime",
  version = 1,
  audio = {},
  build = function(r)
    -- Start exactly the voices listed and stop the others, emptying a
    -- stopped voice's pattern (a step on a stopped voice would start it)
    local function play_only(voices)
      local on = {}
      for _, voice in ipairs(voices) do on[voice] = true end
      for voice = 1, NUM_VOICES do
        if not on[voice] then
          r.pattern(voice, SILENT)
          r.voice(voice, false)
        end
      end
      for _, voice in ipairs(voices) do r.voice(voice, true) end
    end

    -- A quantized voice's freq: the quantize filter snaps every freq set
    -- on a quantized voice, so set it with quantize off, then turn
    -- quantize on, which moves it to the nearest tone of the mask
    local function tone(voice, freq)
      r.set("v" .. voice .. "_quantize", 0)
      r.set("v" .. voice .. "_freq", freq)
      r.set("v" .. voice .. "_quantize", 1)
    end

    -- The scale every quantized voice and every step note follows
    local function scale(kind, root, mask)
      r.set("scale", kind)
      r.set("root", root)
      if mask then r.set("scale_mask", mask) end
    end

    -- The effects, every one of them set in every scene so nothing is
    -- carried over from the scene built before
    local function effects(fx)
      r.set("reverb_mix", fx.reverb)
      r.set("reverb_size", fx.size)
      r.set("reverb_damp", fx.damp)
      r.set("delay_mix", fx.delay)
      r.set("delay_feedback", fx.feedback)
      r.set("delay_sync", 1)
      r.set("delay_division", fx.division)
      r.set("delay_pingpong", fx.pingpong)
      r.set("shimmer_interval", fx.shimmer_interval or SHIMMER.octave)
      r.set("shimmer_delay", fx.shimmer_delay or 0)
      r.set("shimmer_reverb", fx.shimmer_reverb or 0)
    end

    -- A voice's sequencer: its step mode and the length of a step
    local function sequencer(voice, gate, division)
      r.set("v" .. voice .. "_seq_gate", gate)
      r.set("v" .. voice .. "_seq_division", division)
    end

    -- Steps {step, level, notes, prob}: notes are degrees of the scale from
    -- the voice's own pitch (one note moves the voice; more are a chord)
    local function steps(voice, list)
      r.pattern(voice, SILENT)
      for _, entry in ipairs(list) do
        r.step(voice, entry[1], entry[2], {notes = entry[3], prob = entry[4]})
      end
    end

    -- The whole set: one tuning, one tempo (each scene keeps the tempo)
    r.set("tempo", 72)  -- rig: the packer drops its line, the scenes keep it
    r.tuning("ji normal")
    r.set("strata_lfo1", 0)
    r.set("strata_lfo2", 0)

    ---------------------------------------------------------------------
    -- 1 bells: voice 1 karplus, voice 2 ring; C D E G A; quantize on.
    -- With the patterns stopped the string plucks itself about every
    -- three seconds and the ring voice holds a low C; playing, both step
    -- through the mask in eighths, the string accented, never gated.
    ---------------------------------------------------------------------
    scale(SCALE_CUSTOM, ROOT_C, MASK.pentatonic)

    r.set("v1_type", TYPE.karplus)
    tone(1, 392)                   -- G4
    r.set("v1_decay", 5)
    r.set("v1_damping", 0.35)      -- brighter than the default
    r.set("v1_excite", 0.35)       -- self-plucks about every 3 s
    r.set("v1_amp", 0.35)
    r.set("v1_pan", -0.3)
    r.set("v1_grain_size", 0.12)
    r.set("v1_grain_spread", 0.4)
    sequencer(1, GATE.accent, DIVISION.eighth)
    steps(1, {{1, 15, {0}}, {3, 9, {2}}, {6, 12, {1}}, {8, 8, {3}}, {11, 13, {-1}}, {14, 10, {4}, 60}})

    r.set("v2_type", TYPE.ring)
    tone(2, 130.8)                 -- C3
    r.set("v2_ratio", 1.5)         -- sum and difference tones on the harmonic series
    r.set("v2_mod", 0.15)
    r.set("v2_brightness", 0.35)
    r.set("v2_amp", 0.2)
    r.set("v2_pan", 0.3)
    sequencer(2, GATE.accent, DIVISION.eighth)
    steps(2, {{1, 12, {0}}, {5, 8, {2}}, {9, 10, {-2}}, {13, 8, {1}}})

    effects({reverb = 0.45, size = 0.85, damp = 0.4, delay = 0.3, feedback = 0.45,
      division = DELAY_DIVISION.quarter_dotted, pingpong = 0.7})
    play_only({1, 2})
    r.scene(1, "bells")

    ---------------------------------------------------------------------
    -- 2 choir: voice 3 formant, voice 4 additive; C minor; quantize on.
    -- Chords of three notes on both voices (two extra notes each, the
    -- standard tier's pool of four between them), a chord a bar: i, VI,
    -- iv, VII, the formant voice in root position, the additive voice an
    -- octave up in first inversion. An LFO turns the formant's vowel.
    ---------------------------------------------------------------------
    scale(SCALE_CUSTOM, ROOT_C, MASK.minor)

    r.set("v3_type", TYPE.formant)
    tone(3, 130.8)                 -- C3
    r.set("v3_formant", 1)
    r.set("v3_vowel", 0.3)
    r.set("v3_bw", 0.4)
    r.set("v3_amp", 0.2)
    r.set("v3_pan", -0.35)
    sequencer(3, GATE.accent, DIVISION.quarter)
    steps(3, {{1, 12, {0, 2, 4}}, {5, 10, {-2, 0, 2}}, {9, 11, {-4, -2, 0}}, {13, 10, {-1, 1, 3}}})

    r.set("v4_type", TYPE.additive)
    tone(4, 261.6)                 -- C4
    r.set("v4_tilt", 1.6)
    r.set("v4_stretch", 0)
    r.set("v4_oddEven", 0.4)
    r.set("v4_wander", 0.15)
    r.set("v4_amp", 0.15)
    r.set("v4_pan", 0.35)
    sequencer(4, GATE.accent, DIVISION.quarter)
    steps(4, {{1, 10, {2, 4, 7}}, {5, 9, {0, 2, 5}}, {9, 9, {-2, 0, 3}}, {13, 9, {1, 3, 6}}})

    r.lfo_home(1, "v3_main")       -- the formant's `form`: the vowel's color
    r.set("strata_lfo1_rate", 0.05)
    r.set("strata_lfo1_depth", 10)
    r.set("strata_lfo1", 1)
    effects({reverb = 0.5, size = 0.9, damp = 0.5, delay = 0.15, feedback = 0.35,
      division = DELAY_DIVISION.half, pingpong = 0.3, shimmer_reverb = 0.25})
    play_only({3, 4})
    r.scene(2, "choir")

    ---------------------------------------------------------------------
    -- 3 ladder: voice 5 wave, voice 4 additive (a pad, no steps);
    -- C lydian; quantize on. The wave voice's grains walk its chord
    -- (root, third, fifth and seventh of the scale) up and back down, one
    -- step a grain, seven grains a second; its steps move the ladder's
    -- foot: C, D, the A below, F#.
    ---------------------------------------------------------------------
    scale(SCALE_CUSTOM, ROOT_C, MASK.lydian)

    r.set("v5_type", TYPE.wave)
    tone(5, 261.6)                 -- C4
    r.set("v5_morph", 0.45)
    r.set("v5_morphRate", 0.05)
    r.set("v5_morphDepth", 0.3)
    r.set("v5_detune", 0.004)
    r.set("v5_amp", 0.28)
    r.set("v5_intervals", INTERVALS_CHORD)
    r.set("v5_arp", ARP_UP_DOWN)
    r.set("v5_grain_density", 7)   -- the climb's speed: a step a grain
    r.set("v5_grain_size", 0.25)
    r.set("v5_grain_spread", 0.5)
    sequencer(5, GATE.accent, DIVISION.quarter)
    steps(5, {{1, 12, {0}}, {5, 10, {1}}, {9, 11, {-2}}, {13, 10, {3}}})

    tone(4, 130.8)                 -- C3, the pad under the ladder
    r.set("v4_tilt", 2.2)          -- nearly a sine
    r.set("v4_amp", 0.2)
    r.set("v4_pan", 0)
    r.pattern(4, SILENT)

    r.set("strata_lfo1", 0)
    effects({reverb = 0.4, size = 0.75, damp = 0.45, delay = 0.35, feedback = 0.5,
      division = DELAY_DIVISION.quarter, pingpong = 1, shimmer_delay = 0.2})
    play_only({5, 4})
    r.scene(3, "ladder")

    ---------------------------------------------------------------------
    -- 4 drone: voice 6 sub, voice 7 resonator; the root moved to D;
    -- D E G A C; quantize on; no steps. The sub on D, the resonator on
    -- the pure fifth above (A), its filter opening and closing over about
    -- a minute; the reverb's shimmer a fifth up.
    ---------------------------------------------------------------------
    scale(SCALE_CUSTOM, ROOT_D, MASK.suspended)

    r.set("v6_type", TYPE.sub)
    tone(6, 73.4)                  -- D2
    r.set("v6_drift", 0.01)
    r.set("v6_amp", 0.35)
    r.pattern(6, SILENT)

    r.set("v7_type", TYPE.resonator)
    tone(7, 110)                   -- A2, a just fifth over the sub
    r.set("v7_rq", 0.05)
    r.set("v7_noise", 0.4)
    r.set("v7_mod1", 0.05)
    r.set("v7_mod2", 0.08)
    r.set("v7_amp", 0.3)
    r.set("v7_pan", 0)
    r.set("v7_filter_type", FILTER_LP)
    r.set("v7_filter_freq", 1500)
    r.set("v7_filter_res", 0.2)
    r.set("v7_filter_mix", 0.5)
    r.pattern(7, SILENT)

    r.lfo_home(2, "v7_filter_freq")
    r.set("strata_lfo2_rate", 0.02)
    r.set("strata_lfo2_depth", 30)
    r.set("strata_lfo2", 1)
    effects({reverb = 0.55, size = 0.95, damp = 0.6, delay = 0, feedback = 0.3,
      division = DELAY_DIVISION.half, pingpong = 0, shimmer_interval = SHIMMER.fifth, shimmer_reverb = 0.3})
    play_only({6, 7})
    r.scene(4, "drone")

    ---------------------------------------------------------------------
    -- 5 hands: voice 7 fm (a sparse pattern), voice 6 karplus (no steps,
    -- for the keyboard); the scale off, so all twelve just tones; quantize
    -- on (to those twelve). Each voice's envelope, fired by its steps and
    -- keys, opens its filter (routings 1 and 2); pressure opens voice 7's
    -- filter and raises voice 6's level; slide moves the main control
    -- (fm index, karplus decay).
    ---------------------------------------------------------------------
    scale(SCALE_OFF, ROOT_C)

    r.set("v7_type", TYPE.fm)
    tone(7, 130.8)                 -- C3
    r.set("v7_ratio", 2)
    r.set("v7_index", 1.5)
    r.set("v7_modFreq", 0.05)
    r.set("v7_amp", 0.25)
    r.set("v7_pan", -0.2)
    r.set("v7_attack", 0.02)
    r.set("v7_release", 2.5)
    r.set("v7_filter_freq", 600)
    r.set("v7_filter_res", 0.3)
    r.set("v7_filter_mix", 1)
    r.set("v7_env_attack", 0.005)
    r.set("v7_env_decay", 0.8)
    r.set("v7_env_sustain", 0.15)
    r.set("v7_env_release", 1.2)
    r.route(1, "env7", "v7_filter_freq", 35)
    r.set("v7_press_target", TARGET.cutoff)
    r.set("v7_press_depth", 60)
    r.set("v7_slide_target", TARGET.main)
    r.set("v7_slide_depth", 40)
    -- degrees are the twelve tones here: 7 the fifth, 4 the major third
    sequencer(7, GATE.accent, DIVISION.eighth)
    steps(7, {{1, 15, {0}}, {7, 10, {7}}, {11, 8, {4}, 70}, {16, 9, {-5}, 50}})

    r.set("v6_type", TYPE.karplus)
    tone(6, 196)                   -- G3
    r.set("v6_decay", 3)
    r.set("v6_damping", 0.5)
    r.set("v6_excite", 0.15)
    r.set("v6_amp", 0.3)
    r.set("v6_attack", 0.01)
    r.set("v6_release", 2)
    r.set("v6_filter_type", FILTER_LP)
    r.set("v6_filter_freq", 2500)
    r.set("v6_filter_mix", 1)
    r.set("v6_env_decay", 0.5)
    r.route(2, "env6", "v6_filter_freq", 25)
    r.set("v6_press_target", TARGET.amp)
    r.set("v6_press_depth", 50)
    r.set("v6_slide_target", TARGET.main)
    r.set("v6_slide_depth", 50)
    r.pattern(6, SILENT)

    r.set("strata_lfo2", 0)
    effects({reverb = 0.4, size = 0.7, damp = 0.5, delay = 0.25, feedback = 0.4,
      division = DELAY_DIVISION.eighth_dotted, pingpong = 0.5})
    play_only({7, 6})
    r.scene(5, "hands")
  end,
}
