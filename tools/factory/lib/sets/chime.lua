-- chime: a just tuning, scale masks, step notes and chords
--
-- chime plays in one tuning for the whole set, ji normal (just intonation:
-- the thirds and fifths are pure ratios, not twelve equal steps). It has
-- twelve tones to the octave, so each scene's scale mask picks the tones
-- its voices may land on; SETUP's scale & tuning editor shows the root and
-- the mask's notes. Every scene sounds as soon as it is recalled, with the
-- patterns stopped; press K2 on SEQ to hear its step notes and chords. No
-- samples, and nothing to plug in, except a MIDI keyboard for the last
-- scene. Loading the set sets the tempo to 72 BPM. Recalling a scene never
-- changes the tuning: it stays until you pick another in SETUP's scale &
-- tuning editor, load a PSET or load another set (the other sets play in
-- twelve equal tones).
--
-- 1 `bells`: a self-plucking karplus string and a ring voice over a
--   five-note mask (C D E G A), quantize on. Try: play the patterns, then
--   turn voice 1's `freq` on VOICE: it steps from tone to tone of the mask
--   and never leaves it.
-- 2 `choir`: formant and additive voices singing three-note chords in C
--   minor, two voices at a time, four extra notes in all (the standard
--   pool). Try: play the patterns and listen to the pure minor thirds;
--   then, on MAIN, pick voice 3 with E2, press K2 until `>` is on `form`
--   (its first field) and turn E3: its timbre shifts. Or turn its `vowel`
--   on VOICE for another vowel.
-- 3 `ladder`: a wave voice whose grains climb a chord of the scale and
--   come back down (intervals `chord`, arp `up-down`), over a soft
--   additive pad, in C lydian. Try: play the patterns: each step moves the
--   whole ladder; then, on MAIN, pick voice 5 with E2, press K2 until `>`
--   is on `dens` (its third field) and turn E3 for a faster or slower
--   climb.
-- 4 `drone`: sub and resonator on a root and its pure fifth, the root
--   moved to D, under a shimmer a fifth up. Try: change `root` in SETUP's
--   scale & tuning editor and hear both voices follow it.
-- 5 `hands`: set for a MIDI keyboard: the scale off, so every key plays
--   one of the twelve just tones. With the patterns stopped an fm voice
--   holds a low, dark note and a karplus string plucks itself about every
--   seven seconds; press K2 on SEQ and the fm voice plays a sparse
--   pattern. Each key, and each of the fm voice's steps, opens an
--   envelope on its voice's filter. Pressure (aftertouch) opens the fm
--   voice's filter and swells the karplus voice's note. Try: play along
--   on MIDI channel 7 (the fm voice) or 6 (the karplus voice), or set
--   SETUP's `channels` row to omni and select the voice with E2. An MPE
--   controller, with `channels` set to `mpe selected`, also slides: its
--   slide moves the voice's main control (the fm voice's index, the
--   karplus voice's decay).

-- tools/factory/lib/sets/chime.lua: the recipe (4.0, Task 7d). The comment
-- above is the set's part of the user page; this one is for the builder.
-- Build: `lua tools/factory/lib/factory.lua build tools/factory/lib/sets/chime.lua
-- --out <scratch folder>`. The voices each scene uses are listed at its
-- start. Each scene sets every value its voices and globals use; the
-- carry-overs left on purpose are named where they happen. A stopped
-- voice's steps are cleared outright (r.step's clear: level and
-- attributes), and a playing voice's before its own are written, so no
-- note or chord of an earlier scene stays on a silent step (#1328).
-- Levels: drafted on the scene meter (tools/factory/lib/meter.lua), with
-- the patterns stopped.

-- The script's constants this recipe needs (the recipe is given only the
-- helpers, so it names them: S.constants.NUM_VOICES and PATTERN_LENGTH)
local NUM_VOICES, PATTERN_LENGTH = 7, 16
local TEMPO = 72                                  -- every scene's, in BPM
local OFF, ON = 0, 1                              -- binary params

-- The params' option indexes this recipe uses, by name
local SCALE_OFF, SCALE_CUSTOM = 1, 43             -- `scale`: off, ..., custom (the mask)
local ROOT_C, ROOT_D = 1, 3                       -- `root`: C, C#, D, ...
local TYPE = {sub = 4, karplus = 6, ring = 7, resonator = 1, fm = 2, wave = 8, additive = 9, formant = 12}
local GATE = {accent = 1, pulse = 4}              -- `v<i>_seq_gate`
local DIVISION = {sixteenth = 3, eighth = 5, quarter = 6}  -- `v<i>_seq_division`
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
  chromatic = 4095,                                       -- all twelve (the default)
}

return {
  key = "chime",
  name = "chime",
  version = 1,
  audio = {},
  build = function(r)
    local function set_voice(voice, key, value) r.set("v" .. voice .. "_" .. key, value) end

    -- Clear every step of a voice: its level and every attribute
    local function clear_steps(voice)
      for step = 1, PATTERN_LENGTH do r.step(voice, step, 0, {clear = true}) end
    end

    -- Start exactly the voices listed and stop the others, clearing a
    -- stopped voice's steps (a step on a stopped voice would start it, and
    -- a silent step's chord would still count and sound when turned on)
    local function play_only(voices)
      local on = {}
      for _, voice in ipairs(voices) do on[voice] = true end
      for voice = 1, NUM_VOICES do
        if not on[voice] then
          clear_steps(voice)
          r.voice(voice, false)
        end
      end
      for _, voice in ipairs(voices) do r.voice(voice, true) end
    end

    -- A quantized voice's freq: the quantize filter snaps every freq set
    -- on a quantized voice, so set it with quantize off, then turn
    -- quantize on, which moves it to the nearest tone of the mask
    local function tone(voice, freq)
      set_voice(voice, "quantize", OFF)
      set_voice(voice, "freq", freq)
      set_voice(voice, "quantize", ON)
    end

    -- A voice's level, place and envelope times
    local function level(voice, amp, pan, attack, release)
      set_voice(voice, "amp", amp)
      if pan then set_voice(voice, "pan", pan) end  -- sub has no pan
      set_voice(voice, "attack", attack)
      set_voice(voice, "release", release)
    end

    -- A voice's grains: size, density, spread
    local function grains(voice, size, density, spread)
      set_voice(voice, "grain_size", size)
      set_voice(voice, "grain_density", density)
      set_voice(voice, "grain_spread", spread)
    end

    -- A voice's own filter (mix 0 leaves it out)
    local function filter(voice, freq, res, mix)
      set_voice(voice, "filter_type", FILTER_LP)
      set_voice(voice, "filter_freq", freq)
      set_voice(voice, "filter_res", res)
      set_voice(voice, "filter_mix", mix)
    end

    -- A voice's sequencer: its step mode and the length of a step
    local function sequencer(voice, gate, division)
      set_voice(voice, "seq_gate", gate)
      set_voice(voice, "seq_division", division)
    end

    -- A voice's steps {step, level, notes, prob}, after clearing all 16:
    -- notes are degrees of the scale from the voice's own pitch (one note
    -- moves the voice; more are a chord)
    local function steps(voice, list)
      clear_steps(voice)
      for _, entry in ipairs(list) do
        r.step(voice, entry[1], entry[2], {notes = entry[3], prob = entry[4]})
      end
    end

    -- The scale every quantized voice and every step note follows
    local function scale(kind, root, mask)
      r.set("scale", kind)
      r.set("root", root)
      r.set("scale_mask", mask)
    end

    -- The two LFOs this set uses (on or off in every scene). Their homes
    -- and rates stay from the scene that set them while they are off.
    local function lfos(first, second)
      r.set("strata_lfo1", first)
      r.set("strata_lfo2", second)
    end

    -- The effects, every one of them set in every scene so nothing is
    -- carried over from the scene built before
    local function effects(fx)
      r.set("reverb_mix", fx.reverb)
      r.set("reverb_size", fx.size)
      r.set("reverb_damp", fx.damp)
      r.set("delay_mix", fx.delay)
      r.set("delay_feedback", fx.feedback)
      r.set("delay_sync", ON)
      r.set("delay_division", fx.division)
      r.set("delay_pingpong", fx.pingpong)
      r.set("shimmer_interval", fx.shimmer_interval or SHIMMER.octave)
      r.set("shimmer_delay", fx.shimmer_delay or 0)
      r.set("shimmer_reverb", fx.shimmer_reverb or 0)
    end

    -- The whole set: one tuning, one tempo (each scene keeps the tempo)
    r.set("tempo", TEMPO)  -- rig: the packer drops its line, the scenes keep it
    r.tuning("ji normal")

    ---------------------------------------------------------------------
    -- 1 bells: voice 1 karplus, voice 2 ring; C D E G A; quantize on.
    -- With the patterns stopped the string plucks itself about every two
    -- seconds and the ring voice holds a low C; playing, both step through
    -- the mask in eighths, the string accented, never gated.
    ---------------------------------------------------------------------
    scale(SCALE_CUSTOM, ROOT_C, MASK.pentatonic)

    set_voice(1, "type", TYPE.karplus)
    tone(1, 392)                   -- G4
    set_voice(1, "decay", 5)
    set_voice(1, "damping", 0.35)  -- brighter than the default
    set_voice(1, "excite", 0.5)    -- self-plucks about every 2 s
    level(1, 0.9, -0.3, 0.01, 2)
    grains(1, 0.12, 22, 0.4)
    filter(1, 5000, 0.5, 0)
    sequencer(1, GATE.accent, DIVISION.eighth)
    steps(1, {{1, 15, {0}}, {3, 9, {2}}, {6, 12, {1}}, {8, 8, {3}}, {11, 13, {-1}}, {14, 10, {4}, 60}})

    set_voice(2, "type", TYPE.ring)
    tone(2, 130.8)                 -- C3
    set_voice(2, "ratio", 1.5)     -- sum and difference tones on the harmonic series
    set_voice(2, "mod", 0.15)
    set_voice(2, "brightness", 0.35)
    level(2, 0.7, 0.3, 3, 5)
    grains(2, 0.15, 15, 0.3)
    filter(2, 5000, 0.5, 0)
    sequencer(2, GATE.accent, DIVISION.eighth)
    steps(2, {{1, 12, {0}}, {5, 8, {2}}, {9, 10, {-2}}, {13, 8, {1}}})

    lfos(OFF, OFF)
    effects({reverb = 0.6, size = 0.85, damp = 0.4, delay = 0.4, feedback = 0.45,
      division = DELAY_DIVISION.quarter_dotted, pingpong = 0.7})
    play_only({1, 2})
    r.scene(1, "bells")

    ---------------------------------------------------------------------
    -- 2 choir: voice 3 formant, voice 4 additive; C minor; quantize on.
    -- Chords of three notes on both voices, a chord a bar: i, VI, iv, VII,
    -- the formant voice in root position, the additive voice an octave up
    -- in first inversion. An LFO moves the formant voice's `form` (its
    -- formants' frequencies: the timbre shifts).
    ---------------------------------------------------------------------
    scale(SCALE_CUSTOM, ROOT_C, MASK.minor)

    set_voice(3, "type", TYPE.formant)
    tone(3, 130.8)                 -- C3
    set_voice(3, "formant", 1)
    set_voice(3, "vowel", 0.3)
    set_voice(3, "bw", 0.4)
    level(3, 0.7, -0.35, 3, 6)
    grains(3, 0.08, 25, 0.4)
    filter(3, 5000, 0.5, 0)
    sequencer(3, GATE.accent, DIVISION.quarter)
    -- three notes a chord on each of the two voices: two extra notes each,
    -- four in all, the standard tier's whole pool, so no chord grows past three.
    -- In accent mode a chord's notes are held to the next chord, which
    -- re-pitches them in place (lib/notes.lua's branch 1; the engine's live
    -- slot: no new node and no release), so no tail is cut on either tier.
    -- Only a restart of the patterns within the 6 to 8 s releases after a
    -- stop cuts the old tails on standard (makeNoteRoom), where high's pool
    -- lets them ring (the fix wave's probe, #1361)
    steps(3, {{1, 12, {0, 2, 4}}, {5, 10, {-2, 0, 2}}, {9, 11, {-4, -2, 0}}, {13, 10, {-1, 1, 3}}})

    set_voice(4, "type", TYPE.additive)
    tone(4, 261.6)                 -- C4
    set_voice(4, "tilt", 1.6)
    set_voice(4, "stretch", 0)
    set_voice(4, "oddEven", 0.4)
    set_voice(4, "wander", 0.15)
    level(4, 0.5, 0.35, 4, 8)
    grains(4, 0.2, 10, 0.2)
    filter(4, 5000, 0.5, 0)
    sequencer(4, GATE.accent, DIVISION.quarter)
    steps(4, {{1, 10, {2, 4, 7}}, {5, 9, {0, 2, 5}}, {9, 9, {-2, 0, 3}}, {13, 9, {1, 3, 6}}})

    r.lfo_home(1, "v3_main")       -- the formant's `form`
    r.set("strata_lfo1_rate", 0.05)
    r.set("strata_lfo1_depth", 10)
    lfos(ON, OFF)
    effects({reverb = 0.6, size = 0.9, damp = 0.5, delay = 0.15, feedback = 0.35,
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

    set_voice(5, "type", TYPE.wave)
    tone(5, 261.6)                 -- C4
    set_voice(5, "morph", 0.45)
    set_voice(5, "morphRate", 0.05)
    set_voice(5, "morphDepth", 0.3)
    set_voice(5, "detune", 0.004)
    level(5, 0.75, 0, 2, 4)
    set_voice(5, "intervals", INTERVALS_CHORD)
    set_voice(5, "arp", ARP_UP_DOWN)
    grains(5, 0.25, 7, 0.5)        -- density is the climb's speed: a step a grain
    filter(5, 5000, 0.5, 0)
    sequencer(5, GATE.accent, DIVISION.quarter)
    steps(5, {{1, 12, {0}}, {5, 10, {1}}, {9, 11, {-2}}, {13, 10, {3}}})

    -- voice 4 stays additive from choir; every additive key set again
    tone(4, 130.8)                 -- C3, the pad under the ladder
    set_voice(4, "tilt", 2.2)      -- nearly a sine
    set_voice(4, "stretch", 0)
    set_voice(4, "oddEven", 0.5)
    set_voice(4, "wander", 0.1)
    level(4, 0.5, 0, 4, 8)
    grains(4, 0.2, 10, 0.2)
    filter(4, 5000, 0.5, 0)
    sequencer(4, GATE.pulse, DIVISION.sixteenth)  -- the defaults: it has no steps
    clear_steps(4)                 -- choir's chords off its silent steps

    lfos(OFF, OFF)
    effects({reverb = 0.5, size = 0.75, damp = 0.45, delay = 0.4, feedback = 0.5,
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

    set_voice(6, "type", TYPE.sub)
    tone(6, 73.4)                  -- D2
    set_voice(6, "drift", 0.01)
    level(6, 0.24, nil, 6, 10)     -- a slow swell in; at 0.35, and once in three runs at 0.28, the meter saw the limiter work
    grains(6, 0.2, 10, 0.2)
    filter(6, 5000, 0.5, 0)
    sequencer(6, GATE.pulse, DIVISION.sixteenth)  -- the defaults: no steps

    set_voice(7, "type", TYPE.resonator)
    tone(7, 110)                   -- A2, a just fifth over the sub
    set_voice(7, "rq", 0.05)
    set_voice(7, "noise", 0.4)
    set_voice(7, "mod1", 0.05)
    set_voice(7, "mod2", 0.08)
    level(7, 0.25, 0, 4, 8)
    grains(7, 0.1, 20, 0.4)
    filter(7, 1500, 0.2, 0.5)
    sequencer(7, GATE.pulse, DIVISION.sixteenth)  -- the defaults: no steps

    r.lfo_home(2, "v7_filter_freq")
    r.set("strata_lfo2_rate", 0.02)
    r.set("strata_lfo2_depth", 30)
    lfos(OFF, ON)
    effects({reverb = 0.55, size = 0.95, damp = 0.6, delay = 0, feedback = 0.3,
      division = DELAY_DIVISION.half, pingpong = 0, shimmer_interval = SHIMMER.fifth, shimmer_reverb = 0.3})
    play_only({6, 7})              -- clears their steps too: none
    r.scene(4, "drone")

    ---------------------------------------------------------------------
    -- 5 hands: voice 7 fm (a sparse pattern), voice 6 karplus (no steps,
    -- for the keyboard); the scale off, so all twelve just tones (the mask
    -- back to all twelve, for a player who turns the scale to custom);
    -- quantize on (to those twelve). Each voice's envelope, fired by its
    -- steps and keys, opens its filter (routings 1 and 2); pressure opens
    -- voice 7's filter and raises voice 6's level; slide moves the main
    -- control (fm index, karplus decay). Carried over on purpose: voice
    -- 6's sub `drift` and voice 7's resonator keys stay from drone, unused
    -- by these types; LFO 2's home and rate stay, the LFO off.
    ---------------------------------------------------------------------
    scale(SCALE_OFF, ROOT_C, MASK.chromatic)

    set_voice(7, "type", TYPE.fm)
    tone(7, 130.8)                 -- C3
    set_voice(7, "ratio", 2)
    set_voice(7, "index", 1.5)
    set_voice(7, "modFreq", 0.05)
    level(7, 0.45, -0.1, 0.02, 2.5)
    grains(7, 0.1, 20, 0.4)
    filter(7, 600, 0.3, 1)
    set_voice(7, "env_attack", 0.005)
    set_voice(7, "env_decay", 0.8)
    set_voice(7, "env_sustain", 0.15)
    set_voice(7, "env_release", 1.2)
    r.route(1, "env7", "v7_filter_freq", 35)
    set_voice(7, "press_target", TARGET.cutoff)
    set_voice(7, "press_depth", 60)
    set_voice(7, "slide_target", TARGET.main)
    set_voice(7, "slide_depth", 40)
    -- degrees are the twelve tones here: 7 the fifth, 4 the major third
    sequencer(7, GATE.accent, DIVISION.eighth)
    steps(7, {{1, 15, {0}}, {7, 10, {7}}, {11, 8, {4}, 70}, {16, 9, {-5}, 50}})

    set_voice(6, "type", TYPE.karplus)
    tone(6, 196)                   -- G3
    set_voice(6, "decay", 3)
    set_voice(6, "damping", 0.5)
    set_voice(6, "excite", 0.15)
    level(6, 0.5, 0.15, 0.01, 2)
    grains(6, 0.08, 22, 0.25)
    filter(6, 2500, 0.5, 1)
    set_voice(6, "env_decay", 0.5)
    r.route(2, "env6", "v6_filter_freq", 25)
    set_voice(6, "press_target", TARGET.amp)
    set_voice(6, "press_depth", 50)
    set_voice(6, "slide_target", TARGET.main)
    set_voice(6, "slide_depth", 50)
    sequencer(6, GATE.pulse, DIVISION.sixteenth)  -- the defaults: no steps

    lfos(OFF, OFF)
    effects({reverb = 0.45, size = 0.7, damp = 0.5, delay = 0.3, feedback = 0.4,
      division = DELAY_DIVISION.eighth_dotted, pingpong = 0.5})
    play_only({7, 6})
    r.scene(5, "hands")
  end,
}
