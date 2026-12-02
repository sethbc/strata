-- tools/factory/lib/sets/mirror.lua
-- mirror: voices that listen. Its voices take their sound from the norns'
-- audio input and from each other instead of their own synths, and the
-- freezes hold what they hear. Every scene sounds with nothing plugged in;
-- scenes 2, 3 and 5 come alive with something in the input (a mic, an
-- instrument, a phone). No scene starts frozen: freeze a voice on VOICE's
-- `freeze` row (E3; with SETUP's performance at high, a voice whose freeze
-- mode is spectral holds a smooth spectrum, and on standard every freeze
-- holds the sound), and freeze the delay with ALT+K3 on one of FX's delay
-- rows.
--
-- Scenes:
-- 1 `halo`: a plucked string plays itself; voices 2 and 3 read it an
--   octave and a fifth up, left and right. Try switching voice 2 or 3 back
--   to its own synth (BUFFER, its source) to hear what reading adds.
-- 2 `listen`: two voices grain the input in small grains, half a second
--   and two seconds behind, over a quiet bed. Play or speak into the input;
--   freeze voice 1 on a phrase you like and play over it.
-- 3 `smear`: the input stretched into long grains from up to 16 seconds
--   back, an octave of shimmer in the reverb. Feed it a held note or a
--   chord, then freeze voices 1 and 2 to hold the cloud.
-- 4 `loopback`: a plucked string read by voice 2, which voice 3 reads in
--   turn, each a pitch apart, and by voice 5 an octave down; voice 4 reads
--   itself, ringing out whatever it played last. Switch any voice that is
--   sounding to read itself (BUFFER, its source: its own number) and its
--   tail rings out and dies away. Turn that voice's level up for a longer
--   tail: with this scene's grains even full level keeps the loop dying.
--   Leave its grain size, density, shape and cloud (VOICE's grain
--   section) where the scene puts them, and FX's density at 1 or below:
--   larger or denser grains, a flatter grain shape or the overlap cloud
--   can hold a loop at full scale, where it never dies.
-- 5 `trail`: the input in short grains into a long ping-pong delay, with a
--   string plucking itself. Play a phrase, then freeze the delay (FX,
--   ALT+K3 on a delay row) and play over the loop; K2 on SEQ chops the
--   input in a rhythm.
--
-- The recipe (4.0, Task 7c; a draft the maintainer tunes by ear, design
-- section 1). Each scene starts from the same baseline (every param any
-- scene changes, at one value, and every voice stopped with its steps
-- cleared), then sets only what the scene is about, so a scene reads on
-- its own. Levels were set by
-- the scene meter (tools/factory/lib/meter.lua) toward its drafting aims.
--
-- Gain under one (the design's rule for voice-source loops and the
-- delay): the delay's feedback is at most 0.65 in every scene. The only
-- voice-source loop the set holds is voice 4 in `loopback`, reading
-- itself. A reader's gain on one pass is its level times its grains'
-- overlap (size x density) times 0.5, the Hann window's mean, at most,
-- when its grains are in step (pitch 1, no spread); spread and pitch only
-- lower it. A flatter grain shape raises the window's mean (the engine's
-- shapes above the Hann are 1 - cos^4, 1 - cos^8 and 1 - cos^16 of pi x,
-- means 0.63, 0.73 and 0.80), so a voice here at full level with a shape
-- of 0.79 or more (the last two) gains 1.09 or 1.21 a pass; a pointed
-- shape lowers it, and the skew keeps it (a piecewise linear warp of a
-- window symmetric about its middle, StrataGrainDefs.sc's windowTables).
-- The overlap cloud plays grain_overlap x FX density grains at once in
-- place of size x density (0.25-16, 2 when first turned on: 1.0 a pass at
-- full level, a loop that never dies). Every voice here keeps the default
-- shape (the Hann) and the density cloud, and the header names both as
-- what to leave where the scene puts them. FX's density
-- (`master_density`, 0.1-2, 1 in every scene) multiplies every voice's
-- density, so it multiplies a loop's gain too.
-- In `loopback` every voice's grains have size x density at most 1.5
-- (LOOPBACK_OVERLAP), so any voice there the player switches to read
-- itself (the header's gesture) gains at most 0.75 a pass at full level
-- and FX density 1; voice 4 as recalled, at level 0.55, at most 0.41. At
-- FX density 2 a full-level loop would gain 1.5: the header names FX
-- density as the control to leave at 1 or below (keeping a loop under one
-- there too would need overlaps under 1, gappy grains with a tail under a
-- second, which is not the scene). The loop voices' filters are off (a
-- resonant filter could gain more than one near its cutoff), they have no
-- steps (an accent doubles a level for a moment), and nothing modulates
-- them (no LFO, routing, crossmod, scatter or mutation). A voice's output
-- ring is tapped before its dry level, so no send or effect return closes
-- a loop. Every other reader reads a voice that does not read it back: a
-- chain, never a loop.

-- v<i>_source's options: 1 synth, 2-9 buffers 1-8, 10 input, 11-17 voices 1-7
local SOURCE = {synth = 1, input = 10}
local function voice_source(n) return SOURCE.input + n end

-- v<i>_type's options (lib/types, type order)
local TYPE = {sub = 4, karplus = 6, wave = 8, additive = 9}

local FREEZE = {hold = 1, spectral = 2}

-- The most size x density any voice of `loopback` has: 0.75 a pass at full
-- level by the model above
local LOOPBACK_OVERLAP = 1.5

-- Strata's voices (the recipe stops every voice a scene does not play) and
-- the steps of a pattern (S.constants.PATTERN_LENGTH: the recipe is given
-- only the helpers)
local ALL_VOICES = {1, 2, 3, 4, 5, 6, 7}
local PATTERN_LENGTH = 16

-- The voices any scene plays, and the per-voice params any scene changes,
-- at the baseline every scene starts from
local USED_VOICES = {1, 2, 3, 4, 5}
local VOICE_BASE = {
  {"source", SOURCE.synth},
  {"amp", 0.3}, {"pan", 0},
  {"grain_size", 0.1}, {"grain_density", 20}, {"grain_pitch", 1}, {"grain_spread", 0.5},
  {"pitch_jitter", 0}, {"grain_prob", 100},
  {"history", 0}, {"freeze_mode", FREEZE.hold},
  {"dry", 1}, {"delay_send", 1}, {"reverb_send", 1},
  {"attack", 1}, {"release", 4},
}

-- The synths the scenes play: voice 1 and 3 karplus, voice 4 wave (additive
-- in `smear`), voice 5 sub
local SYNTH_BASE = {
  {"v1_type", TYPE.karplus}, {"v1_freq", 147}, {"v1_decay", 4}, {"v1_damping", 0.5}, {"v1_excite", 0.3},
  {"v3_type", TYPE.karplus}, {"v3_freq", 220}, {"v3_decay", 4}, {"v3_damping", 0.5}, {"v3_excite", 0.3},
  {"v4_type", TYPE.wave}, {"v4_freq", 110}, {"v4_morph", 0.3}, {"v4_tilt", 1},
  {"v5_type", TYPE.sub}, {"v5_freq", 55},
}

-- The effects every scene sets (stored in scenes); FX's density stays 1
-- and the master filter off
local FX_BASE = {
  {"master_density", 1},
  {"filter_type", 1}, {"filter_freq", 5000}, {"filter_res", 0.5}, {"filter_mix", 0},
  {"reverb_mix", 0.43}, {"reverb_size", 0.8}, {"reverb_damp", 0.5},
  {"delay_mix", 0}, {"delay_time", 0.375}, {"delay_feedback", 0.4}, {"delay_pingpong", 0},
  {"delay_to_reverb", 1},
  {"shimmer_interval", 3}, {"shimmer_reverb", 0}, {"shimmer_delay", 0},
}

local function set_all(r, list)
  for _, pair in ipairs(list) do r.set(pair[1], pair[2]) end
end

-- One voice's settings: {key = value} for v<voice>_<key>, the source first
local function voice(r, n, settings)
  if settings.source then r.set("v" .. n .. "_source", settings.source) end
  local keys = {}
  for key in pairs(settings) do
    if key ~= "source" then keys[#keys + 1] = key end
  end
  table.sort(keys)
  for _, key in ipairs(keys) do r.set("v" .. n .. "_" .. key, settings[key]) end
end

-- A `loopback` voice: its settings, refused when its grains' overlap passes
-- LOOPBACK_OVERLAP (so a later edit cannot quietly take a loop over one)
local function loop_voice(r, n, settings)
  local overlap = settings.grain_size * settings.grain_density
  if overlap > LOOPBACK_OVERLAP + 1e-9 then
    error("loopback voice " .. n .. ": size x density " .. overlap .. " passes " .. LOOPBACK_OVERLAP, 2)
  end
  voice(r, n, settings)
end

-- The baseline: every voice stopped with every step cleared (its level and
-- attributes, as the other recipes clear theirs: no scene keeps a pattern
-- of the scene built before), every param a scene changes at its base value
local function baseline(r)
  for _, n in ipairs(ALL_VOICES) do
    for step = 1, PATTERN_LENGTH do r.step(n, step, 0, {clear = true}) end
    r.voice(n, false)
  end
  for _, n in ipairs(USED_VOICES) do
    for _, pair in ipairs(VOICE_BASE) do r.set("v" .. n .. "_" .. pair[1], pair[2]) end
  end
  set_all(r, SYNTH_BASE)
  set_all(r, FX_BASE)
end

-- Start exactly these voices
local function play(r, voices)
  for _, n in ipairs(voices) do r.voice(n, true) end
end

return {
  key = "mirror",
  name = "mirror",
  version = 1,
  audio = {},
  build = function(r)
    r.set("tempo", 80)  -- rig: the packer drops its line, the scenes keep it

    -- 1 halo: needs nothing. Voice 1, a karplus string plucking itself
    -- twice a second with a long ring, is the only sound source; voices 2
    -- and 3 read it (a chain from voice 1, no loop): dense clouds of long
    -- grains (about 26 at once each, which is what lifts a pluck to a halo's
    -- level) an octave and a fifth up, spread across the field. Reverb and
    -- a soft octave shimmer make the halo; a ping-pong delay widens it.
    -- No voice here reads itself, so the clouds' gain closes no loop.
    baseline(r)
    r.set("v1_freq", 147)  -- D3
    r.set("v1_decay", 10)
    r.set("v1_damping", 0.15)
    r.set("v1_excite", 2)
    voice(r, 1, {amp = 1, attack = 0.5, release = 6, grain_size = 0.2, grain_density = 20})
    voice(r, 2, {source = voice_source(1), amp = 1, pan = -0.6, grain_pitch = 2, grain_size = 0.4,
      grain_density = 64, grain_spread = 1, attack = 3, release = 6})
    voice(r, 3, {source = voice_source(1), amp = 1, pan = 0.6, grain_pitch = 1.5, grain_size = 0.5,
      grain_density = 52, grain_spread = 1, attack = 4, release = 6})
    r.set("reverb_mix", 1)
    r.set("reverb_size", 0.88)
    r.set("reverb_damp", 0.4)
    r.set("shimmer_reverb", 0.45)  -- an octave up (shimmer_interval 3)
    r.set("delay_mix", 0.6)
    r.set("delay_time", 0.62)
    r.set("delay_feedback", 0.45)
    r.set("delay_pingpong", 0.3)
    play(r, {1, 2, 3})
    r.scene(1, "halo")

    -- 2 listen: voices 1 and 2 grain the input in small grains (history
    -- 0.5 s and 2 s: they answer just behind the player), voice 2 an
    -- octave up and thinned by chance. With nothing plugged in only the
    -- bed sounds: voice 4's slow wave and voice 5's sub. No voice reads a
    -- voice.
    baseline(r)
    voice(r, 1, {source = SOURCE.input, history = 0.5, amp = 0.5, pan = -0.5, grain_size = 0.06,
      grain_density = 25, grain_spread = 0.3})
    voice(r, 2, {source = SOURCE.input, history = 2, amp = 0.35, pan = 0.5, grain_pitch = 2, grain_size = 0.03,
      grain_density = 40, grain_spread = 0.6, grain_prob = 70})
    r.set("v4_morph", 0.15)
    voice(r, 4, {amp = 0.3, attack = 6, release = 8})
    voice(r, 5, {amp = 0.35, attack = 6, release = 8})
    r.set("reverb_mix", 0.35)
    r.set("reverb_size", 0.6)
    r.set("reverb_damp", 0.55)
    r.set("delay_mix", 0.12)
    r.set("delay_feedback", 0.3)
    play(r, {1, 2, 4, 5})
    r.scene(2, "listen")

    -- 3 smear: voices 1 and 2 grain the input from anywhere in its last
    -- 16 s (history 16, the standard tier's most) in long sparse grains,
    -- voice 2 an octave down; voice 3 reads voice 1 an octave up (a chain,
    -- no loop). Every voice freezes spectral where the tier has it (it
    -- holds on standard). With nothing plugged in voice 4's additive drone
    -- sounds under an octave of shimmer in a large reverb.
    baseline(r)
    voice(r, 1, {source = SOURCE.input, history = 16, freeze_mode = FREEZE.spectral, amp = 0.45, pan = -0.4,
      grain_size = 0.45, grain_density = 6, grain_spread = 1, pitch_jitter = 0.2, attack = 3, release = 8})
    voice(r, 2, {source = SOURCE.input, history = 16, freeze_mode = FREEZE.spectral, amp = 0.4, pan = 0.4,
      grain_pitch = 0.5, grain_size = 0.5, grain_density = 4, grain_spread = 1, attack = 3, release = 8})
    voice(r, 3, {source = voice_source(1), freeze_mode = FREEZE.spectral, amp = 0.25, grain_pitch = 2,
      grain_size = 0.4, grain_density = 5, grain_spread = 1, attack = 3, release = 8})
    r.set("v4_type", TYPE.additive)
    r.set("v4_freq", 98)  -- G2
    r.set("v4_tilt", 2.2)
    voice(r, 4, {freeze_mode = FREEZE.spectral, amp = 0.6, attack = 8, release = 10})
    r.set("reverb_mix", 0.55)
    r.set("reverb_size", 0.9)
    r.set("reverb_damp", 0.35)
    r.set("shimmer_reverb", 0.4)  -- an octave up
    r.set("delay_mix", 0.15)
    r.set("delay_time", 1.1)
    r.set("delay_feedback", 0.5)
    r.set("delay_pingpong", 0.3)
    play(r, {1, 2, 3, 4})
    r.scene(3, "smear")

    -- 4 loopback: needs nothing. Voice 1, a karplus string plucking itself
    -- twice a second, is the source outside any loop; voice 2 reads voice
    -- 1 an octave up, voice 3 reads voice 2 a fourth down (a fifth over
    -- voice 1), voice 5 reads voice 1 an octave down: a chain of passes,
    -- each shifting the pitch and smearing the time. Voice 4 reads itself:
    -- the loop. Recalled, it holds whatever voice 4 last played (the bed
    -- of `listen` or `smear` when the player comes from there, silence
    -- after `halo` or a cold recall), which rings out and dies away. Every
    -- voice here has size x density at most LOOPBACK_OVERLAP (loop_voice
    -- refuses more): voice 4 at level 0.55 gains at most 0.41 a pass, and
    -- any voice the player switches to read itself at most 0.75 at full
    -- level. Voice 4's grains reach up to 0.5 s back (spread 1), so its
    -- tail is a cloud of a few seconds, not a comb.
    baseline(r)
    r.set("v1_freq", 98)  -- G2
    r.set("v1_decay", 10)
    r.set("v1_damping", 0.15)
    r.set("v1_excite", 2)
    loop_voice(r, 1, {amp = 1, attack = 0.5, release = 6, grain_size = 0.1, grain_density = 15})
    loop_voice(r, 2, {source = voice_source(1), amp = 1, pan = -0.5, grain_pitch = 2, grain_size = 0.15,
      grain_density = 10, grain_spread = 0.4})
    loop_voice(r, 3, {source = voice_source(2), amp = 1, pan = 0.5, grain_pitch = 0.75, grain_size = 0.25,
      grain_density = 6, grain_spread = 0.8})
    loop_voice(r, 4, {source = voice_source(4), amp = 0.55, grain_pitch = 1, grain_size = 0.25,
      grain_density = 6, grain_spread = 1})
    -- voice 5 reads voice 1 an octave down: another branch of the chain
    loop_voice(r, 5, {source = voice_source(1), amp = 1, grain_pitch = 0.5, grain_size = 0.25,
      grain_density = 6, grain_spread = 1})
    r.set("reverb_mix", 1)
    r.set("reverb_size", 0.8)
    r.set("delay_mix", 0.75)
    r.set("delay_time", 0.45)
    r.set("delay_feedback", 0.45)
    r.set("delay_pingpong", 0.2)
    play(r, {1, 2, 3, 4, 5})
    r.scene(4, "loopback")

    -- 5 trail: voice 1 grains the input just behind the player in short
    -- grains, mostly into the delay (dry 0.35): a long ping-pong at
    -- feedback 0.65, ready for the delay freeze. With nothing plugged in
    -- voice 3, a karplus string, plucks itself twice a second into the
    -- same echoes (a synth voice; the header teaches no self-read here).
    -- Voice 1's pattern only matters while the patterns play (K2 on SEQ):
    -- pulse gates it to its steps, chopping the input.
    baseline(r)
    voice(r, 1, {source = SOURCE.input, amp = 0.5, pan = -0.3, grain_size = 0.08, grain_density = 12,
      grain_spread = 0.2, dry = 0.35})
    r.pattern(1, {12, 0, 0, 12, 0, 0, 12, 0, 0, 0, 12, 0, 0, 12, 0, 0})
    r.set("v3_decay", 10)
    r.set("v3_damping", 0.15)
    r.set("v3_excite", 2)
    voice(r, 3, {amp = 1, pan = 0.4, dry = 1, attack = 0.5, grain_size = 0.2, grain_density = 40})
    r.set("reverb_mix", 0.8)
    r.set("reverb_size", 0.75)
    r.set("delay_mix", 1)
    r.set("delay_time", 0.75)
    r.set("delay_feedback", 0.65)
    r.set("delay_pingpong", 0.7)
    play(r, {1, 3})
    r.scene(5, "trail")
  end,
}
