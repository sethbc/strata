# Strata 3.9.0: inventory for the 4.0 factory sets

Main checkout at 39ea3834. Param ids, ranges and defaults below come from a dump of every param through the test stubs (`h.load_strata`, standard tier and again with a high-tier `performance_active.data`). The script is in `work/dump.lua` and the output in `work/params.txt` and `work/params_high.txt` next to this file. Prose sources are cited inline. Per-voice ids are `v<i>_<key>` (`docs/notes/lua/params.md:94`); the tables show voice 1.

## 0. What a set can and cannot hold (read this first)

- A set is `factory/<key>/` holding `set.params`, `set.scenes.data`, `set.macros.data`, `set.matrix.data`, `set.gestures.data`, `set.sequences.data`, `set.samples.data` and `audio/` (`docs/notes/lua/factory.md`, "A set"). `factory/index.data` names `first_run`. 3.9.0 ships no `factory/` folder.
- **Rig params are refused** (one console line each): the groups `strata_midi`, `strata_zones`, `strata_out_midi`, `strata_crow`, `strata_out_ii`, `strata_out_nb`, `strata_tape`, `strata_record` (`record_source`, `record_feedback`, `record_loop`, `record_threshold`, `record_sync`, `record_beats`) and `strata_input` (`input_follow_gain`), plus `tempo` and `seq_follow_transport`. Triggers are refused too (`delay_freeze`, `delay_clear`, `save_scenes`, `buf<n>_record`, ...). A set *can* set `scene_sequencer_enabled`, `mutation_enabled`, `v<i>_solo`, `record_duration` and `record_level` (factory.md, `is_rig`).
- **Every sound param a set does not name is reset to its default**, never kept from the session (factory.md, Must not break 2). Params are applied in menu order, so `scale`, `root`, `scale_mask`, `tuning_*` and `v<i>_quantize` land before the `freq`s.
- **A load recalls no scene.** The sound comes from `set.params`. The live patterns and which voices run are not params: they live in scenes (`docs/notes/lua/scenes/capture.md`, "What a scene holds": `{active, source, type, values}`, the locks and the patterns). At startup voice 1 starts at once and voice 2 0.5 s later (`docs/notes/lua/state-and-voices.md:106`). A first-run load runs at start order 117, before that clock at 120, but it is not awaited (factory.md). So set A's first sound is most likely voices 1 and 2 under the set's params, with whatever patterns are live (none on a fresh install), until a scene is recalled. Unverified: setting `scene_sequencer_enabled` 1 in `set.params` would start the sequencer, and a PSET with it on "recalls position 1 at that tick" (`docs/notes/lua/params.md:116`, `docs/user/scenes.md` Automatic, item 10). Check on the factory path that this recalls the set's scene 1 and not the old one (the set's scenes are read in step 5, after the params).
- **Tempo cannot be in `set.params`**, but every scene stores `tempo` (`lib/scenes.lua:106`, `S.SCENE_GLOBAL_PARAMS`), so a scene recall sets norns' clock tempo.
- Not settable by a set at all: the note pool (`notes.data`, SETUP), the performance tier and buffer length (`performance.data`), the delay and reverb freezes (saved nowhere), fill, and loops and rolls (never saved).
- Audio: a `"buf<n>_file": <name>` line names a file in the set's `audio/`. It is copied to `~/dust/audio/strata/factory/<key>-<version>/`. `set.samples.data` carries each file's tempo, key, normalize and slices (factory.md; `docs/user/files.md`).

## 1. Voices and types

Seven voices. The default types by voice are resonator, fm, folder, sub, pulse, karplus, ring. `v<i>_type` is an option in this order (index 1-12): resonator, fm, folder, sub, pulse, karplus, ring, wave, additive, noise, saw, formant. Every voice holds every type's params; a type switch keeps the others (`docs/user/voices-and-grains.md:22-28`). `amp` is 0-1 on every type and `pan` -1..1 (default 0) on all but sub. Every type's `freq` is 20-2000 Hz, exp, step 0. Sources: `lib/types/<key>.lua`, `docs/user/voices-and-grains.md:42-155`.

| key (list) | character | own params: range, default | main (MAIN E3) | amp | env a/r s |
|---|---|---|---|---|---|
| resonator (reso) | noise ringing 4 resonances (1, 1.5, 2.3, 3.7×) with slow swells | freq 100; rq 0.01-1, 0.1; noise 0-1, 0.5; mod1 0.01-1 Hz, 0.1; mod2 0.01-1 Hz, 0.15 | freq (note_main rq) | 0.3 | 4/8 |
| fm (fm) | 2-op FM, harmonic to clangorous, index wanders | freq 80; ratio 0.5-8, 1.5; index 0-10, 2; modFreq 0.01-1 Hz, 0.05 (level swell rate) | index | 0.25 | 5/10 |
| folder (fold) | sine into a wavefolder, wandering fold, LP 1-3 kHz | freq 60; fold 0.1-5, 1; mod 0.01-2, 0.2 | fold | 0.3 | 3/6 |
| sub (sub) | sine plus an octave below, slow pitch drift, no pan | freq 40; drift 0.001-0.1, 0.02 | drift | 0.4 | 8/12 |
| pulse (pulse) | PWM through a resonant LP | freq 120; width 0.05-0.95, 0.5; cutoff 100-8000 Hz, 2000; res 0.1-1, 0.8 | width | 0.3 | 2/4 |
| karplus (karp) | plucked string that self-plucks; steps and notes pluck it | freq 200; decay 0.5-10 s, 4; damping 0.1-0.9, 0.5; excite 0.1-2 Hz, 0.3 | decay | 0.35 | 0.01/2 |
| ring (ring) | ring mod, metallic and bell-like | freq 300; ratio 0.5-8, 1.618; mod 0.01-2, 0.2; brightness 0-1, 0.5 | ratio | 0.25 | 3/5 |
| wave (wave) | 8 wavetables from sine to buzz, 3 detuned copies | freq 100; morph 0-1, 0.3; morphRate 0.01-1 Hz, 0.05; morphDepth 0-1, 0.2; detune 0-0.02, 0.003 | morph | 0.3 | 3/6 |
| additive (add) | up to 16 sine partials: tilt, stretch, odd/even, wander | freq 100; tilt 0-3, 1; stretch -1..1, 0; oddEven 0-1, 0.5; wander 0.01-1 Hz, 0.2 | tilt | 0.3 | 4/8 |
| noise (noise) | pink noise plus dust into 4 resonances at pitch: breath to whistle | freq 100; color 0-1, 0.5; grit 0-1, 0.3; dust 0.5-50 /s, 8; q 0.005-1, 0.05; bank 0-1, 0.7 | q | 0.3 | 3/6 |
| saw (saw) | 3 detuned variable saws a side through pulse's LP: wide pad | freq 100; width (pulse's); detune 0-0.02, 0.003; cutoff, res (pulse's) | width | 0.3 | 3/6 |
| formant (vox) | vowel voice, "ee" to "ah", wandering | freq 100; formant 0.5-2, 1 (label `form`); vowel 0-1, 0.5; bw 0.1-1, 0.5 | formant | 0.3 | 3/6 |

- Keys shared across types are one param per voice, taking the default of the voice's starting type: `freq`, `amp` and `pan` on every type (`v1_freq` 100, `v2_freq` 80, `v7_freq` 300); `v1_ratio` (fm, ring; 1.5 on voice 1, 1.618 on voice 7), `v1_mod` (folder, ring), `v1_width`, `v1_cutoff` and `v1_res` (pulse, saw), `v1_detune` (wave, saw).
- The "env a/r" column is the type record's `envelope`. The voice params `v<i>_attack` (0.005-30 s) and `v<i>_release` (0.01-30 s) default by voice to 4, 5, 3, 8, 2, 0.01, 3 and 8, 10, 6, 12, 4, 2, 5. A type switch keeps them (voices-and-grains.md:26).
- MAIN's third field is buffer position on a buffer voice and grain size on an input or voice-source voice (`docs/user/pages/main.md`).
- Voice presets (64 slots, `voices.data`) belong to the device, not to a set. A factory load clears the preset names (factory.md).

**Grain and voice params** (every voice; a "by voice" default lists voices 1-7):

| id | range | default |
|---|---|---|
| `v1_source` | option: synth, buf 1-8, input, voice 1-7 (index 1, 2-9, 10, 11-17) | 1 synth |
| `v1_buf_pos`, `v1_buf_rate`, `v1_buf_scan` | 0-1; 0.25-4 (step 0); -2..2 (a speed, 1 = the audio's own rate) | 0; 1; 0 |
| `v1_grain_size` | 0.01-0.5 s | by voice 0.1, 0.15, 0.08, 0.2, 0.12, 0.08, 0.1 |
| `v1_grain_density` | 1-100 /s | by voice 20, 15, 25, 10, 18, 22, 20 |
| `v1_grain_pitch` | 0.25-4 x (step 0) | 1 |
| `v1_grain_spread` | 0-1 | by voice 0.5, 0.3, 0.4, 0.2, 0.35, 0.25, 0.4 |
| `v1_grain_mode` | continuous, triggered | 1 |
| `v1_grain_shape` / `v1_grain_skew` | 0-1 (0.57 = Hann) / -1..1 | 0.57 / 0 |
| `v1_grain_prob` | 0-100 % (continuous mode only) | 100 |
| `v1_grain_cloud` / `v1_grain_overlap` | density, overlap / 0.25-16 x | density / 2 |
| `v1_pan_wander` | 0-100 % | 50 |
| `v1_reverse`, `v1_pitch_jitter`, `v1_pan_jitter`, `v1_size_jitter` | 0-100 %; 0-12 st; 0-1; 0-1 | 0 |
| `v1_intervals`, `v1_interval_prob` | off, octaves, fifths, chord, custom; 0-100 % | off; 100 |
| `v1_custom_interval_1..5` | -24..24 st | -12, 0, 7, 12, 19 |
| `v1_arp` | off, up, down, up-down, shuffle | off |
| `v1_quantize` | binary | 0 |
| `v1_mod_source_1..3`, `v1_mod_amp_amt_n`, `v1_mod_freq_amt_n` | number 0-7 (0 = none); -2..2; -2..2 | 0 |
| `v1_mod_speed` | 0.1-50 Hz | 10 |
| `v1_filter_type/freq/res/mix` (the voice's own filter) | LP/HP/BP; 20-20000 Hz; 0-1; 0-1 | LP; 5000; 0.5; 0 (out) |
| `v1_dry`, `v1_delay_send`, `v1_reverb_send` | 0-1 | 1, 1, 1 |
| `v1_mute`, `v1_solo` | binary (scenes keep mute, never solo) | 0 |
| `v1_note_cap` | 1-8 (PSET only, never in scenes) | 8 |
| `v1_press_target`, `v1_slide_target` | off, amp, level, main, size, density, position, cutoff | amp; main |
| `v1_press_depth`, `v1_slide_depth` | -100..100 % | 100; 50 |

## 2. Sources and buffer features

- **synth**: needs nothing. **buf 1-8**: needs audio in the slot, from a file param `buf<n>_file`, a take, or a restored file. **input** (option 10): needs norns' audio input. `v1_input_channel` stereo/left/right; `v1_history` 0-16 s (0-60 high) sets how far back the grains read. **voice 1-7** (11-17): reads that voice's last 4 s of dry output, before its dry level. A voice may read itself, and feedback loops are allowed and soft-clipped (`docs/user/sources-and-buffers.md`, "Voices as sources"). Buffer, input and voice sources have no synth: the synth params do nothing there, but amp and pan still work.
- **Buffers**: 8 stereo slots, 16 s at 48 kHz on standard (16, 60, 120 or 300 s on high; default 60). A 96 kHz file keeps 8 s. `buf<n>_file` is a file param; `buf<n>_record`, `_clear` and `_save` are triggers.
- **Loop region**: `v1_loop_start` 0-1 (default 0) and `v1_loop_length` 0.001-1 (default 1). Scenes fade them; a set's lines should give length before start (`docs/notes/lua/loops.md` rule in AGENTS.md).
- **Scan**: `v1_buf_scan` is a speed. `v1_scan_mode` wrap, bounce, one shot (one shot replays at each hit). `v1_follow` off, stretch, repitch follows the clock tempo against the file's tempo. The recipe for "a sliced loop on the beat" is scan 1, one shot, follow stretch (voices-and-grains.md:179-187).
- **Bookmarks**: `v1_bookmark_1..4`, 0-1, defaults 0, 0.25, 0.5, 0.75. Recalled with BUFFER's `bm` field (E3), a grid key or a step's bookmark lock. Scenes fade them.
- **Slices**: up to 64 per file, made in BUFFER's slice editor by equal (2-64), transients (the strongest 63, at least 30 ms apart, with a sensitivity) or by hand. They belong to the file and are carried in `set.samples.data`. `v1_slices` off, one, overlap. Played by MIDI notes 36 and up, a grid row, or a step's `slice` 1-64 (`docs/user/slices.md`).
- **File settings** (`docs/user/files.md`): tempo 20-300 BPM (or bars), key (a MIDI note: note 60 plays rate 1 when no key is set), normalize (up to +24 dB). Kept by path in `samples.data`; the factory load stores a record for each installed file (factory.md step 2).
- **Recording / overdub**: `record_duration` 0.5-16 s (to 60 on high; default 8) and `record_level` 0-2 (1) are sound. Source, feedback, loop, threshold, sync and beats are rig params, so a set cannot preset them. Record sources: input, pre-master, post-master, voice 1-7. Feedback above 0, or loop on, gives an overdub that keeps playing. The default setup is input, a 0 % replace take, loop off, no threshold, no sync, 16 beats.

## 3. Effects and master (`strata_fx`, all sound)

| id | range | default | notes |
|---|---|---|---|
| `master_density` | 0.1-2.0 | 1.0 | scales every voice's grain rate |
| `drift_amount` (tape drift) | 0-0.1 | 0.01 (±0.2 %) | pitch only; the largest is ±2 % |
| `filter_type`, `filter_freq`, `filter_res`, `filter_mix` | LP/HP/BP; 20-20000 Hz; 0-1; 0-1 | LP; 5000; 0.5; 0 (bypass) | one copy on the dry bus and one on each send, never on the returns |
| `delay_time` | 0.01-5.4 s | 0.375 | |
| `delay_feedback` | 0-0.95 | 0.4 | |
| `delay_mix` (delay level, the return) | 0-1 | **0 (silent)** | |
| `delay_sync`, `delay_division` | binary; 1/32, 1/16T, 1/16, 1/16D, 1/8T, 1/8, 1/8D, 1/4T, 1/4, 1/4D, 1/2, 1 bar | 0; 7 (1/8D) | a division that does not fit in 5.4 s is halved until it fits |
| `delay_pingpong` | 0-1 | 0 | |
| `delay_bypass`, `reverb_bypass` | binary | 0 | PSET only (in a set), not scenes |
| `delay_freeze` (binary), `delay_clear` (trigger) | | 0 | never saved; refused in a set |
| `reverb_mix` (level), `reverb_size`, `reverb_damp` | 0-1 | 0.43, 0.8, 0.5 | standard: FreeVerb2; high: the FDN |
| `delay_to_reverb` | 0-1 | 1 | how much of the delay's return the reverb takes |
| `reverb_freeze` | binary | 0 | high only, never saved |
| `shimmer_interval` | oct down, fifth, octave, oct+5th, 2 oct | 3 (octave) | shared by both effects |
| `shimmer_delay`, `shimmer_reverb` | 0-1 | 0 | at 0 the effect is exactly as without shimmer |

- The master stage: dry + returns × 0.7, then a limiter, then tanh saturation, with no user params. The limiter comes before the saturator (`docs/user/effects.md`, AGENTS.md).
- A default start: reverb at 43 %, delay silent, every voice at dry 100 % and both sends 100 % (effects.md, "Plain sends").
- Delay freeze: feedback exactly 1, input closed, the loop keeps its length. Clear empties the line (effects.md). Reverb freeze holds the tail within 1 dB for a minute; `damp` shades it and `size` waits. Shimmer reverb at a large size and a high amount sustains on its own as a quiet halo.

## 4. Movement

**LFOs 1-6** (`strata_lfo<n>` group, n = 1-6):

| id | range | default |
|---|---|---|
| `strata_lfo<n>` (on) | binary | 0 |
| `strata_lfo<n>_shape` | sine, tri, square, up, down, s&h, smooth, drunk | sine |
| `strata_lfo<n>_mode` | free, clocked | free |
| `strata_lfo<n>_rate` | 0.003-50 Hz | 0.25 |
| `strata_lfo<n>_division` | 1/16, 1/8, 1/4, 5/16, 1/3, 3/8, 1/2, 3/4, 1, 1.5, 2, 3, 4, 6, 8, 16, 32 ... 1024 (bars) | 13 (= 4 bars) |
| `strata_lfo<n>_depth` / `_offset` / `_phase` | 0-100 % / -100..100 % / 0-100 % | 25 / 0 / 0 |
| `strata_lfo<n>_rate_mod`, `_depth_mod` (+ `_amt`, -100..100 %) | none or a lower-numbered LFO | none |

- An LFO's destination is not a param. It is the LFO's own routing in the matrix (slot 16 + n), stored in `set.matrix.data` and in scenes. Destinations are the globals (density, drift, filter freq, res and mix, delay time, feedback and level, reverb level, size and damp, `dly>rev`, `shim dly`, `shim rev`), then each voice's `main`, `size`, `dens`, `pitch`, `spread`, `pos`, `rate`, `scan`, `shape`, `skew`, `hist`, `vfilt`, `dsend`, `rsend`, `amp`, then the macros (`docs/user/modulation.md`, Global LFOs).
- **Fast** destinations run in the engine at up to 50 Hz and are marked `~`: a voice's pitch, pos, size, vfilt and amp. Every other destination runs in Lua at up to 10 Hz. At 100 % an LFO swings half the range; on cutoff that is ±5 octaves, on amp silence to double.
- **Matrix**: `matrix_<k>_depth` -100..100 % (default 0) and `matrix_<k>` on (default 1), k = 1-16. Sources: L1-L6, M1-M16, G1-G4, IN (the input level), RS1-RS4, EN1-EN7, PRES/SLID/PR1-7/SL1-7. A routing's source and destination live in `set.matrix.data`. Routings add up with the LFOs.
- **Macros**: `macro_1..16`, 0-1, default 0. Each has up to 8 targets with two ends, stored in `set.macros.data`. A scene, a fade or the morph sets a macro silently, without moving its targets.
- **Morph**: `morph` and `morph_y` (0-1, 0), `morph_a..d` (scene 1-16; 1, 2, 3, 4). Not stored in scenes; a PSET or set stores them, and a load does not apply the position. On screen it is MOD's `morph` and `y` rows, E3.
- **Scatter**: `scatter` (0), `scatter_depth` 0-100 % (10), `scatter_rate` 0.01-1 Hz (0.1), `scatter_pitch` 1, `scatter_pos` 1, `scatter_size` 0, `scatter_cutoff` 0, `scatter_amp` 0. Runs in the engine on unlocked voices. Scenes store all eight. A factory load leaves the scatter alone, its hook not run (factory.md), but its params are sound and a set's lines still set them.
- **Envelopes** (one per voice, a modulation source fired by the voice's hits): `v1_env_attack` 0.001-10 s (0.005), `_decay` (0.2), `_sustain` 0-1 (0), `_release` (0.2), `_curve` -8..8 (-4), `_loop` off/on (with loop on it is a free-running LFO). Routed to a fast destination the envelope runs in the engine (`docs/user/modulators.md`).
- **Random sequences**: `rseq<n>_length` 2-16 (8), `rseq<n>_drift` 0-100 (0), `rseq<n>_clock` 1/32 to 1 bar or voice 1-7 (6 = 1/8). The values live in `set.sequences.data` and in scenes.
- **Gesture recorders**: `gesture_<k>_quantize` free, beat, bar; `gesture_<k>_play` binary (in scenes). The loops live in `set.gestures.data`.
- **Drift** (per voice): an always-on, mean-reverting walk of grain pitch and buffer position on running, unlocked, unfrozen voices. There is no param (not found); lock stops it (`docs/notes/lua/mutation.md`).
- **Mutation**: `mutation_enabled` (0), `mutation_rate` 0.5-10 s (2), `mutation_probability` 0-1 (0.15), `mutation_amount` 0-1 (0.25). It moves the synth keys (not amp or pan) or the buffer params, then grain size, pitch and spread. Scenes store all four. The tips suggest rate 2-3 s, probability 0.10-0.15, amount 0.20-0.30 (`docs/user/tips.md`).
- **Randomize** (ALT+K2): a player action with one undo; a set has nothing to store for it.
- **Scenes**: 16 slots, each with a name of up to 12 characters. A scene stores every voice's active state, source, type, values (each record's scene keys) and lock; the patterns (all lanes, letters A-D and orders); and the globals: master density, **tempo**, mutations, filter, delay, reverb, drift, every LFO setting and destination, `scale`, `root`, `scale_mask`, the scatter eight, `delay_to_reverb`, the shimmer three, `delay_sync`, `delay_division`, `delay_pingpong`, the matrix depths and ons plus its routings, the macros plus their targets, the random sequences' values and `gesture_<k>_play` (`lib/scenes.lua:104-131`, the `register_scene_field` and `register_scene_block` calls; capture.md).
  - **Not in scenes**: the audio, file settings, `v<i>_note_cap`, `v<i>_solo`, the tuning, the morph params, the bypasses, the freezes, the chain settings, the scene-sequencer chances, `quantize_actions`, the record settings, and the note pool.
  - In a fade, discrete keys (sources, types, modes, intervals, quantize, scale, filter type, the on/off switches) switch at the end; an LFO's destination switches at the middle.
- **Scene sequencer**: `scene_sequencer_enabled` (0), `scene_transition_time` 0-30 s (2), `scene_duration` 4-120 s (16), `scene_sequence_length` 1-16 (4), `scene_chance_next/previous/random` 0-100 (100, 0, 0). Each scene plays max(duration, transition).

## 5. Sequencer

- The patterns are 16 steps a voice, each off or at level 1-15 (`S.patterns[voice][step]`). **They are stored only in scenes** and travel in `set.scenes.data`; no param holds them.
- Per voice: `v1_seq_length` 1-16 (16), `v1_seq_division` 1/32, 1/16t, 1/16, 1/8t, 1/8, 1/4, 1/2, 1 bar (3 = 1/16), `v1_seq_gate` accent, gate, move, pulse (**4 = pulse**), `v1_seq_gate_length` 0.05-16 steps (0.5), `v1_seq_gate_release` 0.005-4 s (0.1), `v1_seq_gate_floor` 0-1 (0), `v1_seq_swing` 50-75 (50), `v1_seq_direction` forward, reverse, ping-pong, random, `v1_seq_misstep` 0-100 (0), `v1_seq_move_a` auto, position, pitch, size, cutoff (auto), `v1_seq_move_b` off/... (off).
- What a step holds (`docs/user/sequencer.md`, "What a step holds"): a condition (A:B, first, pre, nei, fill and their `!` forms), prob 0-100, ratchet 1-4, step locks (pos, pitch, size), a note (scale degree -14..14), a chord (up to 8 notes from the pool), a bookmark 1-4, a gate 0.05-16 steps, a slice 1-64, values A and B 1-15. Six lanes: hits, value A, value B, chance, repeats and gate; each lane but hits can have its own length 1-16. Letters A-D and an order of up to 8 letters, switched once a bar.
- **Pulse (the default) gates a voice to its steps** while the patterns play and the voice has a step. A voice with no steps sounds as usual.
- Global: `seq_chain` (0), `seq_chain_from` 1-16 (1), `seq_chain_scenes` 1-16 (2), `seq_chain_bars` 1-16 (4), `seq_chain_next/previous/random` (100, 0, 0), `quantize_actions` off, beat, bar (off), `seq_fill` (never saved), `seq_division_reset` (a trigger, refused). The chain loads a scene's patterns, step attributes, lanes, letters and per-voice length, division, direction and misstep, and nothing else.
- Code: patterns are replaced only through `S.lib.sequencer.replace_pattern`; play and stop through `pattern_toggle()`; steps through `toggle_pattern_step(voice, step)` (used in `test/render_pages.lua`); step locks, notes and values are base overrides (`S.lib.engine_sync.set_base_override`). Per AGENTS.md, a set's patterns are authored as scene data, not code.
- Clock: the patterns sync to norns' clock. A set cannot set the tempo; its scenes can. Follow transport is a rig param (default on).

## 6. Pitch

- `scale`: option 1 = off, then norns' 41 scales (Major ... Chromatic), then `custom` (43). `root` C-B (1 = C). `scale_mask` 1-4095 (4095), the custom scale's notes. Shared by every voice with `v<i>_quantize` on. Scenes store all three.
- **Tunings** (`lib/tuning.lua:67-79`): 12 equal (the default), ji normal, ptolemy, overtone, undertone, lamonte, pythagorean, meantone 1/4, 19 equal, 24 equal, 31 equal, partch 43; plus the player's own `.scl` files in `data/strata/tunings/` (up to 128 tones, a period of 100-4800 cents). Chosen in SETUP's `scale & tuning` editor. Stored as the text params `tuning_name` and `tuning_tones`, which a set can carry since they are sound and applied before the freqs (factory.md tests "a 19-tone tuning both ways"). Scenes do not store the tuning. A scale applies only in a 12-tone, 1200-cent tuning.
- Quantize snaps every grain's pitch, including jitter and intervals, and a synth voice's freq to the scale.
- **Without any controller**: step notes (degrees) and chords on SEQ; `v1_intervals` (octaves, fifths, chord, custom) with the arp (up, down, up-down, shuffle) walking the interval set; pitch jitter; step values on pitch (±7 degrees); cross-mod freq. All of these follow the tuning and scale.
- **Needs MIDI**: played notes and chords (up to 8 a voice, from the shared pool: 4 on standard, 8 on high, 0-16 on SETUP), latch or release, pitchbend ±2 st, aftertouch/pressure, MPE per-note bend, pressure and slide (`docs/user/midi.md`). The arp's held-chord list needs held keys, or a step's chord. MIDI routing params are rig, so a set cannot set them.

## 7. Tiers

| | standard (CM3) | high (Pi 4 / CM4) |
|---|---|---|
| buffer length | 16 s | 16, 60, 120 or 300 s (60 default; steps down for memory) |
| `record_duration` max | 16 s | buffer length |
| input history (`v<i>_history` max) | 16 s | 60 s |
| `v<i>_freeze_mode` options | `hold` only | `hold`, `spectral` |
| reverb | FreeVerb2, no freeze (`reverb_freeze` goes back to 0) | FDN (`\strataReverbFDN`), freeze available |
| note pool default | 4 (SETUP warns `may xrun` above 4) | 8 |
| grains per voice | 128 | 128 |

Sources: `docs/user/technical.md` "Performance tiers"; `docs/user/effects.md` "Reverb freeze"; the param dump diff. A set that names `v<i>_freeze_mode` 2, a `v<i>_history` above 16 or a `record_duration` above 16 meets a smaller range on standard. Unverified whether it clamps or is refused. A sample longer than 16 s at 48 kHz is cut to its first 16 s on standard. A buffer voice's freeze always holds; spectral applies only to synth, input and voice sources.

## 8. Hands: norns alone (`docs/user/controls.md`, `docs/user/pages/*.md`)

- E1 picks the page: MAIN, VOICE, SEQ, FX, LFO, MOD, BUFFER, SCENES, SETUP, IO. K1 held is ALT.
- **MAIN**: E2 selects the voice; E3 adjusts the field under `>` (main param, `size`, `dens`); K2 moves to the next field; K3 starts or stops the voice; ALT+K2 (quick) randomizes the voice, again within 5 s to undo; ALT+K3 locks.
- **SCENES**: E2 moves through slots 1-16, then the fields; E3 on a slot sets the transition time; K2 recalls with the fade; K3 recalls at once; ALT+K3 saves (asks to confirm on a full slot); ALT+K2 names. The fields are fade, seq (the sequencer on/off), len, dur, next, prev, random.
- **FX**: E2 picks a row (density, drift, the filter's four, delay time/fdbk/level/sync/ping/freeze/clear, reverb level/size/damp/from delay/freeze, shimmer interval/delay/reverb); E3 changes it. K3 on a delay or reverb row toggles the bypass; on a filter row it toggles the mix; on `clear` it clears. ALT+K3 on a delay row freezes the delay, on a reverb row the reverb (high only). ALT+K2 randomizes the section.
- **SEQ**: E2 moves the step; E3 sets the level 0-15; K3 toggles the step; **K2 plays or stops the patterns**; ALT+E2 picks the voice; ALT+E3 sets the tempo; ALT+K2 (quick) randomizes the pattern, held opens the step edit view; ALT+K3 clears.
- **Morph** on screen: MOD's morph rows (A-D, `morph`, `y`) with E3. **Freeze**: VOICE's `freeze` row with E3 (mix section). **Source**: BUFFER's `v<n>` field or VOICE. **Record**: BUFFER K3; K2 loads a file; ALT+K2 loads a random file.
- First minute with no grid: K3 on MAIN starts voices; K2 or K3 on SCENES recalls; K2 on SEQ plays the set's patterns, which arrive with a scene recall; FX ALT+K3 freezes the delay.

## 9. Guidance already in the docs

- **Levels**: amp defaults are 0.25-0.4 (voices-and-grains.md:44). The master sums dry and returns × 0.7 into a limiter and then the saturator. Chords are louder: "nothing turns a voice down for its number of notes, and the master limiter is the bound" (voices-and-grains.md:224). Additive at tilt 0 is about 13 dB under tilt 3. Noise's narrow q is limited. Resonator was level-matched in 3.8. Pulse/saw res 0.8 rings. A take recorded at `record_level` above 1 can pass full scale. Normalize adds up to +24 dB.
- **Feedback risks**: voice-source loops grow to full scale with a loop gain above 1, soft-clipped ("turn a voice's level down ... to let a loop die away"). `delay_feedback` stops at 0.95. Shimmer reverb at a high amount and a large size self-sustains as a halo (effects.md). Cross-mod tips: amp mod 0.5-1.5, freq mod 0.1-0.3 (tips.md).
- **CPU and memory** (`docs/status.md` "Limits"): the RT pool is 8192 KB. The worst case (all seven voices on Karplus, six engine LFOs, scatter, 16 looping envelopes, spectral on every voice, the FDN) leaves 4350 KB free on high and 2080 KB with the pool full; the standard tier has more. Extra notes cost CPU; a CM3 above a pool of 4 is unmeasured (`may xrun`). Lua LFOs top out at 10 Hz. A modulation send budget of 150 messages per 100 ms is shared by the LFO, matrix, macro and gesture writers. A morph crossing that starts all seven voices costs about 417 messages, at most once per 0.3 s. Nothing has run on a device since 3.2 (#6), so a set's CPU on a CM3 is unverified.
- **Combinations to avoid or remember**:
  - Pulse mode gates any voice that has steps, so a set meant to drone should give a voice no steps, or use accent or move, or raise `seq_gate_floor`.
  - The delay level defaults to 0, so a set wanting echoes must raise `delay_mix`.
  - Input sources are silent with nothing plugged in.
  - On standard, spectral freeze and the reverb freeze do not exist.
  - Morph and the chain do nothing with empty scenes.
  - Scenes never store the tuning.
  - LFO random shapes in the engine are not the values a routing sees.
  - `v<i>_quantize` loads before `freq` (handled by menu order).
- Usage tips (tips.md): start with 2-3 voices; lock what you like; master density for swells; mutations for slow change.
