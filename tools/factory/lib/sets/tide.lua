-- tools/factory/lib/sets/tide.lua
-- tide: slow synth drones washing through the reverb, the delay and the
-- shimmer, with no samples and nothing to plug in. It is the set Strata
-- loads the first time it starts: the scene sequencer is on, so it moves
-- through its six scenes by itself, 20 seconds each with a 6 second fade,
-- and starts again from the first. To stay on one scene, turn `seq` off on
-- SCENES. On every scene, macro 1 (MOD) opens the brightness and macro 2
-- adds space; the morph's four corners are the first four scenes. Recalling
-- a scene sets the tempo to 70. The tour's next fade puts back every
-- setting the next scene holds, a voice's lock among them (whether the
-- patterns play is not one), so before you try a scene's tip, turn `seq`
-- off on SCENES (E3 to the left on the `seq` field); K3 on a slot there
-- recalls the scene you want.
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
-- mutation), then places all seven voices (running or resting), sets its
-- effects and movement and saves it. Every value is a draft for tuning by
-- ear on the devices.
--
-- The voices are laid out for the tour. A fade steps every continuous
-- value of every voice toward the next scene, a voice that stops at its
-- end included, and switches a type at its end, which cuts a voice still
-- sounding. So, on each of the six steps, the last to the first included:
-- - a voice running on both sides keeps its type and freq (it fades its
--   other values, the scene's own change);
-- - a voice that stops holds, in the scene after, every continuous value
--   it has in the scene before, so it only fades out;
-- - a voice that starts holds, in the scene before, the values it starts
--   with (resting there with them), except a type's own keys when it
--   changes type, which land with the type at the fade's end.
-- Each voice's role in a scene is a table (ROLES, below); a resting voice
-- takes the role it has just left, or else the one it is about to play:
--
--   voice  1 low tide    2 glass       3 breath      4 swell       5 undertow    6 open water
--   1      sub           (sub)         (sub)         sub           (sub)         sub
--   2      wave_low      (wave_low)    noise         (noise)       (wave_open)   wave_open
--   3      add_low       add_glass     (add_glass)   saw           (saw)         add_open
--   4      (reso_open)   (formant_lo)  formant_lo    (formant_lo)  reso_under    reso_open
--   5      (fold_open)   (formant_hi)  formant_hi    (formant_hi)  fold_under    fold_open
--   6      (pulse_open)  karp_glass    (karp_glass)  (pulse_under) pulse_under   pulse_open
--   7      (karp_open)   ring          (ring)        fm            (fm)          karp_open
--
-- A voice resting for one scene between two roles of another type (voice 2
-- in glass, 3 in breath and undertow, 4 and 5 in swell, 6 and 7 in low
-- tide, 7 in breath and undertow) links the two: the fade compares the
-- values that are not a type's own (the grains, the envelope's attack and
-- release, the voice's filter, the crossmod amounts). So those are one
-- table a voice for the whole set (VOICE_BASE), and only a type's own keys
-- (freq, amp, pan and the type's params) change with the role. Voice 1
-- rests in glass and breath and again in undertow, each time between two
-- subs, so it plays one sub table throughout.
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
local GATE = {accent = 1, pulse = 4}  -- pulse: v<i>_seq_gate's default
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
-- never starts a voice a scene keeps resting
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

-- Each voice's values that are not a type's own, the same in every scene
-- (the layout above says why). Voices 2, 4 and 5 keep their own lowpass
-- on throughout: breath's noise and vowels play through it (its LFOs move
-- it there), and the wave, resonator and folder under it sit well below
-- its cutoff. Voices 4 to 6 keep undertow's crossmod depths; a scene with
-- no crossmod source (all but undertow) reads silence through them
local VOICE_BASE = {
  {attack = 2, release = 12, grain_size = 0.3, grain_density = 12},
  {attack = 0.5, release = 12, grain_size = 0.25, grain_density = 14,
    filter_type = FILTER.lowpass, filter_freq = 2500, filter_res = 0.2, filter_mix = 1},
  {attack = 8, release = 12, grain_size = 0.25, grain_density = 14, grain_spread = 0.6},
  {attack = 6, release = 10, mod_amp_amt_1 = 0.7,
    filter_type = FILTER.lowpass, filter_freq = 2000, filter_res = 0.2, filter_mix = 1},
  {attack = 6, release = 8, mod_freq_amt_1 = 0.15,
    filter_type = FILTER.lowpass, filter_freq = 3000, filter_res = 0.2, filter_mix = 1},
  {attack = 2, release = 6, mod_amp_amt_1 = 0.5},
  {attack = 2, release = 6, grain_size = 0.15, grain_density = 16},
}

-- Each role: a type and its own keys (freq, amp, pan and the type's params)
local ROLES = {
  sub = {type = TYPE.sub, freq = 55, drift = 0.03, amp = 0.3},
  wave_low = {type = TYPE.wave, freq = 110, morph = 0.35, morphRate = 0.03, morphDepth = 0.3, detune = 0.006,
    amp = 0.3, pan = -0.3},
  wave_open = {type = TYPE.wave, freq = 110, morph = 0.5, morphRate = 0.04, morphDepth = 0.3, detune = 0.006,
    amp = 0.18, pan = -0.5},
  noise = {type = TYPE.noise, freq = 220, color = 0.45, grit = 0.2, dust = 4, q = 0.04, bank = 0.8, amp = 0.4,
    pan = -0.2},
  add_low = {type = TYPE.additive, freq = 164.81, tilt = 1.6, stretch = 0, oddEven = 0.4, wander = 0.1, amp = 0.26,
    pan = 0.3},
  add_glass = {type = TYPE.additive, freq = 164.81, tilt = 1.0, stretch = 0.35, oddEven = 0.6, wander = 0.15,
    amp = 0.65, pan = 0},
  add_open = {type = TYPE.additive, freq = 164.81, tilt = 1.2, stretch = 0.1, oddEven = 0.5, wander = 0.1,
    amp = 0.2, pan = 0.5},
  saw = {type = TYPE.saw, freq = 220, width = 0.5, detune = 0.009, cutoff = 2000, res = 0.25, amp = 0.26, pan = 0.2},
  formant_lo = {type = TYPE.formant, freq = 110, formant = 1, vowel = 0.3, bw = 0.4, amp = 0.7, pan = 0.1},
  formant_hi = {type = TYPE.formant, freq = 164.81, formant = 1.2, vowel = 0.7, bw = 0.5, amp = 0.6, pan = 0.5},
  reso_under = {type = TYPE.resonator, freq = 73.42, rq = 0.06, noise = 0.4, mod1 = 0.08, mod2 = 0.12, amp = 0.46,
    pan = -0.3},
  reso_open = {type = TYPE.resonator, freq = 73.42, rq = 0.08, noise = 0.3, mod1 = 0.08, mod2 = 0.12, amp = 0.18,
    pan = -0.2},
  fold_under = {type = TYPE.folder, freq = 55, fold = 1.8, mod = 0.3, amp = 0.32, pan = 0.3},
  fold_open = {type = TYPE.folder, freq = 55, fold = 1.2, mod = 0.2, amp = 0.12, pan = 0.2},
  karp_glass = {type = TYPE.karplus, freq = 329.63, decay = 7, damping = 0.3, excite = 0.5, amp = 0.9, pan = -0.4},
  karp_open = {type = TYPE.karplus, freq = 440, decay = 6, damping = 0.35, excite = 0.25, amp = 0.4, pan = 0.6},
  pulse_under = {type = TYPE.pulse, freq = 110, width = 0.3, cutoff = 1000, res = 0.45, amp = 0.28, pan = 0},
  pulse_open = {type = TYPE.pulse, freq = 110, width = 0.4, cutoff = 1200, res = 0.3, amp = 0.12, pan = 0},
  ring = {type = TYPE.ring, freq = 659.26, ratio = 2.76, mod = 0.15, brightness = 0.7, amp = 0.6, pan = 0.4},
  fm = {type = TYPE.fm, freq = 110, ratio = 2, index = 1.2, modFreq = 0.03, amp = 0.2, pan = -0.3},
}

-- Each scene's seven voices: a role and whether it runs (the layout above)
local function run(role) return {role = role, on = true} end
local function rest(role) return {role = role, on = false} end
local LAYOUT = {
  {run("sub"), run("wave_low"), run("add_low"), rest("reso_open"), rest("fold_open"), rest("pulse_open"),
    rest("karp_open")},
  {rest("sub"), rest("wave_low"), run("add_glass"), rest("formant_lo"), rest("formant_hi"), run("karp_glass"),
    run("ring")},
  {rest("sub"), run("noise"), rest("add_glass"), run("formant_lo"), run("formant_hi"), rest("karp_glass"),
    rest("ring")},
  {run("sub"), rest("noise"), run("saw"), rest("formant_lo"), rest("formant_hi"), rest("pulse_under"), run("fm")},
  {rest("sub"), rest("wave_open"), rest("saw"), run("reso_under"), run("fold_under"), run("pulse_under"),
    rest("fm")},
  {run("sub"), run("wave_open"), run("add_open"), run("reso_open"), run("fold_open"), run("pulse_open"),
    run("karp_open")},
}

return {
  key = "tide",
  name = "tide",
  version = 1,
  audio = {},
  build = function(r)
    -- Settings (sorted, so a build is the same every time) as v<i>_<key>
    local function set_all(i, settings)
      local keys = {}
      for key in pairs(settings) do keys[#keys + 1] = key end
      table.sort(keys)
      for _, key in ipairs(keys) do
        if key ~= "type" then r.set("v" .. i .. "_" .. key, settings[key]) end
      end
    end

    -- A scene's seven voices: each its base, its role's type and keys,
    -- then started or left resting
    local function place(scene)
      for i = 1, NUM_VOICES do
        local role = ROLES[LAYOUT[scene][i].role]
        r.set("v" .. i .. "_type", role.type)
        set_all(i, VOICE_BASE[i])
        set_all(i, role)
        r.voice(i, LAYOUT[scene][i].on)
      end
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

    -- The quiet baseline every scene starts from: the voices are placed by
    -- each scene (place), so only their discrete crossmod sources and the
    -- plucking voices' steps and step gates are cleared here
    local function baseline()
      for i = 1, NUM_VOICES do
        r.voice(i, false)
        r.set("v" .. i .. "_mod_source_1", 0)
      end
      for _, i in ipairs(PLUCK_VOICES) do
        r.pattern(i, SILENT)
        r.set("v" .. i .. "_seq_gate", GATE.pulse)  -- back to the default; glass and open water set accent
      end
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

    r.set("tempo", TEMPO)  -- rig: the packer drops its line, the scenes keep it

    ---------------------------------------------------------------------------
    -- 1 low tide: sub, wave and additive drones in the reverb, a slow LFO on
    -- the wave's morph. Voices 1-3 on A1, A2 and E3; the reverb carries it.
    -- The wave's short attack is the first run's first sound.
    ---------------------------------------------------------------------------
    baseline()
    place(1)
    lfo(1, "v2_main", SHAPE.sine, 0.04, 40)  -- the wave's morph, one sweep every 25 s
    -- macro 1's row 3: the additive drone's tilt (its main) falling, brighter
    effects({filter_freq = 3500, reverb_mix = 0.5, reverb_size = 0.88, reverb_damp = 0.45,
      timbre = {"v3_main", tilt_position(ROLES.add_low.tilt), tilt_position(0.5)}})
    r.scene(1, "low tide")

    ---------------------------------------------------------------------------
    -- 2 glass: additive (voice 3 carried on from low tide, glassier: a lower
    -- tilt and stretched partials), ring and a self-plucking karplus under
    -- an octave of shimmer, the delay in ping-pong on a dotted quarter.
    ---------------------------------------------------------------------------
    baseline()
    place(2)
    r.set("v6_seq_gate", GATE.accent)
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
    place(3)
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
      timbre = {"v4_filter_freq", filter_position(VOICE_BASE[4].filter_freq), filter_position(8000)}})
    r.scene(3, "breath")

    ---------------------------------------------------------------------------
    -- 4 swell: a saw pad over fm and sub, an LFO on master density. Macro 1
    -- opens the master filter, set low here so it has room; macro 2 space.
    ---------------------------------------------------------------------------
    baseline()
    place(4)
    lfo(5, "master_density", SHAPE.sine, 0.03, 30)  -- one rise and fall every 33 s
    effects({filter_freq = 3000, reverb_mix = 0.45, reverb_size = 0.9, reverb_damp = 0.5})
    r.scene(4, "swell")

    ---------------------------------------------------------------------------
    -- 5 undertow: resonator, folder and pulse cross-modulating in a ring
    -- (pulse shapes the resonator's level, the resonator the folder's pitch,
    -- the folder the pulse's level; the depths are VOICE_BASE's), mutations
    -- on.
    ---------------------------------------------------------------------------
    baseline()
    place(5)
    r.set("v4_mod_source_1", 6)
    r.set("v5_mod_source_1", 4)
    r.set("v6_mod_source_1", 5)
    r.set("mutation_rate", 3)
    r.set("mutation_probability", 0.12)
    r.set("mutation_amount", 0.25)
    r.set("mutation_enabled", 1)
    r.set("delay_time", 1.1)
    r.set("delay_feedback", 0.45)
    r.set("delay_mix", 0.2)
    r.set("delay_pingpong", 0.3)
    effects({filter_freq = 2500, reverb_mix = 0.4, reverb_size = 0.75, reverb_damp = 0.6})
    r.scene(5, "undertow")

    ---------------------------------------------------------------------------
    -- 6 open water: all seven voices, quieter each, the effects open:
    -- undertow's three on their types and freqs (no longer modulating each
    -- other), low tide's three on theirs, and a plucked string on top.
    ---------------------------------------------------------------------------
    baseline()
    place(6)
    r.set("v7_seq_gate", GATE.accent)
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
      timbre = {"v3_main", tilt_position(ROLES.add_open.tilt), tilt_position(0.4)}})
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
