# Strata roadmap

The Shipped table lists the releases from 3.1 through 4.0 and links to each design. No release after 4.0 is planned yet. `docs/status.md` has the open items.

Date: 2026-11-07
Status: brainstorm, reviewed 2026-11-07; cross-release decisions added 2026-11-08 (see "Cross-release decisions (2026-11-08)"). Added 2026-11-11, at the maintainer's request: releases 3.7 (rhythm) and 3.8 (sound), with fourteen features from a review of four hardware granular instruments, and in 3.6 the iii scripts and program change. It sets the order and scope of the releases after 3.0.2. It is not a build plan: each release gets its own design document (like `docs/design/3.0-design.md`) and an implementation plan before any code is written.
Builds on: Strata 3.0.2, the UI review of 2026-11-07 (summarized in the 3.1 section, since removed) and a survey of other norns granular scripts (glut, angl, mangl, rangl, twine, twins, granchild, grains, graintopia, silos, haze, Pappus, oooooo, barcode, amen, cheat codes 2, sam).

## Intent

The goal is for Strata to be the most complete granular script on norns. Strata is already alone in combining seven synth voices, cross-modulation, scenes with a sequencer, and grid and arc. It is behind in three places:
- **Reach.** Much of it can't be played from the norns alone. Stopping voices, scenes and patterns need a grid, and the small grids get much less than the 256.
- **Live and sampled audio in performance.** Other scripts have freeze, reverse grains, loop regions, overdub, resampling, grid rows that set the play position, and arc scrub gestures.
- **Expression.** There are no chords and no MPE.

The development norns is a shield with a Raspberry Pi 4 (8 GB). 3.0.2 has run on it, without detailed measurements: everything runs and there is plenty of headroom. A CM3 norns must keep working.

## Goals

1. 3.1: everything playable from the norns alone, with grid and arc as accelerators. The small grids catch up with the 256.
2. 3.2: a hardware performance setting, and a deeper grain engine with real freeze, reverse grains, per-grain variation, scales, loop regions and live-input history.
3. 3.3: buffers as instruments. Overdub, resampling, waveforms, play-position grids and arc gestures.
4. 3.4: modulation and sequencing. Scene morphing, macros, more and faster LFOs, gesture recorders and a deeper step sequencer.
5. 3.5: polyphony inside each voice, and MPE for the LinnStrument (128 and 200), Osmose and Exquis.
6. 3.6: integration. crow, Just Friends and other ii (i2c) devices reached through crow, MIDI out, transport, OSC, dedicated controller layouts, and iii scripts for grids and arcs that run them.
7. 3.7: rhythm (added 2026-11-11). Sample slices, buffers that follow the tempo and carry a key, scan modes, trig conditions, pattern directions, scene chains with chance, a synced delay, and envelope and random-sequence modulators.
8. 3.8: sound (added 2026-11-11). More voice types, a deeper grain (a continuous window, grain probability, a grain arpeggiator, constant overlap), voices that grain each other, an input channel per voice, microtuning with a scale editor, shimmer, a delay freeze and per-voice sound presets.
9. 3.9: what 3.8 delays (added 2026-11-18). A version number was kept free before 4.0 for this: a feature cut from 3.8 or a finding too large for its last fix wave is built here. It shipped as 3.9.0 (2026-11-25) in three parts: the state machines made explicit, the grid's sequencer reworked and the high tier's reverb freeze.
10. 4.0: a full code review of the whole project once 3.9 is out, then 4.0 with its fixes, the hardware check (#6) and the factory presets' sounds. No pre-4.0 release was made (`docs/design/4.0-design.md`, decision 9).

## Non-goals

- More than seven voices, or voice banks. "More voices" means polyphony inside each voice (decided 2026-11-07). Banks of 14 voices were the rejected alternative and could come back after 3.5.
- Using softcut as a grain source. SuperCollider can't read softcut's buffers. softcut may appear in 3.6 as an output layer, never as a source.
- Replacing norns' own CC learn, PSET or TAPE.

## Anti-goals

- Breaking a CM3 norns. Every feature works on the standard tier, perhaps with smaller limits, and the default `auto` setting never picks the high tier on a CM3 or a Pi 3.
- Making old scenes unloadable. Every release that adds scene fields bumps `SCENE_DATA_VERSION` with defaults that sound like the previous release.
- Changing what a grid row means on a layout that already has it, unless a release says so and the README is updated in the same change.
- Hiding state. Anything that changes the sound shows on the screen with its unit.

*2026-11-15:* before 4.0, the second and third of these no longer limit a design: layouts, menus and storage may change where a release is better for it, and the release says so (the maintainer, during the 3.7 brainstorm; `docs/design/3.7-design.md`, decision 18). A file an older build cannot read is still set aside, never overwritten.

## Constraints (all releases)

- Everything in AGENTS.md still applies: Lua and engine in sync, the command table, named constants, `send_param_to_engine`, replace-never-stack, the tests and the docs check.
- **scsynth's real-time pool is 8192 KB on every norns, Pi 4 included, whatever the board's RAM.** It is a fixed area scsynth reserves at boot for the delay lines and tables of running synths. norns' `Crone.sc` boots the server with `memSize` at SuperCollider's default (8192 KB), and a script can't change it: the server is already running when the script starts. When it runs out, a UGen silently outputs zeros, so a voice goes quiet with nothing on screen. A user can raise it on their own norns by editing `Crone.sc`, but a norns update undoes that and other users don't have it, so Strata must fit in 8192 KB. Buffers (`b_alloc`) are not in that pool: they come from ordinary RAM, where the development Pi 4 has 8 GB.
- **scsynth is single-threaded.** A Pi 4 has about twice a CM3's per-core speed, not four times.
- **Lua's 200-local limit.** `strata.lua` is 5063 lines and its main chunk uses 184 locals. 3.1 started by splitting it into modules.
- **CI** compiles the engine against norns' `sc/core` without sc3-plugins. Any UGen from sc3-plugins (JPverb, Greyhole, ...) means adding sc3-plugins to CI and checking that norns ships the same version.
- matron polls carry one float, so any engine-to-Lua data stream (meters, playheads, waveforms) must be encoded as `bufferState` is, or written to a file.

## Order and why

| Release | Theme | Touches | Risk |
|---|---|---|---|
| 3.1 | Playable from the norns alone | Lua only (plus a module split) | Low |
| 3.2 | Performance setting, one grain path | Engine rework, Lua | High |
| 3.3 | Buffers as instruments | Engine and Lua | Medium |
| 3.4 | Modulation and sequencing | Mostly Lua, some engine | Medium |
| 3.5 | Polyphony and MPE | Engine and Lua | High |
| 3.6 | Integration | Mostly Lua | Low to medium |
| 3.7 | Rhythm: slices, tempo-aware buffers, scan modes, sequencer and scene-chain depth, modulators | Engine and Lua | Medium |
| 3.8 | Sound: voice types, a deeper grain, voice-to-voice graining, microtuning, shimmer, voice presets | Engine and Lua | Medium to high |
| 3.9 | What 3.8 delays: the state machines made explicit, the grid's sequencer reworked, the high tier's reverb freeze | Engine and Lua | Medium |

- 3.1 comes first. Every later release adds controls, and 3.1's page model is what gives them room. It needs no engine work.
- 3.2's grain-engine rework comes before 3.3 and 3.5. Freeing memory per voice makes polyphony affordable, and the unified grain path gives buffer, input and synth voices the same features.
- 3.3 comes before 3.4 (2026-11-08): 3.4 builds on 3.3's scene version, its bookmarks and its per-voice mix stage. The brainstorm's "3.4 can move ahead of 3.3" no longer holds.
- 3.7 and 3.8 (added 2026-11-11) come after 3.6: slices and trig conditions build on 3.4's sequencer and 3.3's positions, and new voice types, microtuning and voice presets on 3.5's note allocation, so neither is designed before those have shipped. Each gets its own design first, like every release.
- 3.9 (added 2026-11-18) takes what 3.8 delays, so that 3.8 ships at its planned scope less what failed its own conditions and nothing is pushed into the review. Its three parts went in the order the maintainer set on 2026-11-23: the state machines made explicit, the grid's sequencer, then the reverb freeze, all shipped in 3.9.0 (2026-11-25).
- The full review comes last, after 3.9, when every planned feature is in, so it reviews the code 4.0 ships. Since 2026-11-16 it is the review alone: everything else once kept for it was moved up to before 3.8 or into 3.8 (the maintainer), and only what needs a norns in hand (#6, the factory sounds) waits for 4.0.

## Development approach (all releases)

The code and documents are restructured for agent-driven development, and every release is planned to run as parallel as possible (decided 2026-11-07). In practice:
- **The restructure is done.** 3.1 split the script into modules with registries, one file per page, grid layout and arc page, with tests and notes per module, changelog fragments and engine checks on a configurable port; 3.2 did the same for the engine (class-extension files under lib/engine/, one check area and notes file each). AGENTS.md describes the result and `docs/workflow.md` how packages run through agents.
- **Every release design ends with work packages.** Each lists the files it owns, the interfaces it depends on, its tests, and which packages run at the same time, grouped in waves.
- **Releases can overlap.** Once 3.1's restructure is merged, Lua-only work in a later release (for example 3.4's sequencer or 3.6's controller layouts) can run alongside engine work in another, because they touch different files.

---

## Shipped: 3.1 to 4.0

| Release | Theme | Design | Shipped |
|---|---|---|---|
| 3.1 | Playable from the norns alone | `docs/design/3.1-design.md` | 3.1.0, 2026-11-07 |
| 3.2 | Performance setting, one grain path | `docs/design/3.2-design.md` | 3.2.0, 2026-11-09 |
| 3.3 | Buffers as instruments | `docs/design/3.3-design.md` | 3.3.0, 2026-11-11 |
| 3.4 | Modulation and sequencing | `docs/design/3.4-design.md` | 3.4.0, 2026-11-12 |
| 3.5 | Polyphony and MPE | `docs/design/3.5-design.md` | 3.5.0, 2026-11-13 |
| 3.6 | Integration | `docs/design/3.6-design.md` | 3.6.0, 2026-11-15 |
| 3.7 | Rhythm | `docs/design/3.7-design.md` | 3.7.0, 2026-11-16 |
| 3.8 | Sound | `docs/design/3.8-design.md` | 3.8.0, 2026-11-18 |
| 3.9 | What 3.8 delays | `docs/design/3.9-state-machines-design.md`, `docs/design/3.9-grid-sequencer-design.md`, `docs/design/3.9-reverb-freeze-design.md` | 3.9.0, 2026-11-25 |
| 4.0 | Factory sets and the whole-project review | `docs/design/4.0-design.md` | 4.0.0, 2026-12-08 |

Their sections of this roadmap were removed on 2026-11-12 (3.5's on 2026-11-13, 3.6's on 2026-11-15, 3.7's on 2026-11-16, 3.8's on 2026-11-18, 3.9's on 2026-11-25, the pre-4.0 and 4.0 section on 2026-12-04): each release's design replaced its section, CHANGELOG.md and `docs/history.md` say what shipped, and git history keeps the text (the file was docs/design/3.1-3.6-roadmap.md until then). A release that ships moves from its section to this table; no section is left, as no release after 4.0 is planned yet. The work between 3.7 and 3.8 (done 2026-11-17: the three revisions, `frozen` renamed `locked`, the 256's fader pages for newer params and MIDI note off as latch or release; the fixes of #738-#744 and #747-#754; and the three questions moved up from the pre-4.0 review: an LFO's own destination as a home routing of the matrix, one stepper under the pattern chain and the scene sequencer, the per-voice values as one table with one registration path, and scenes that travel with the PSET) had no release of its own and shipped in 3.8.0; its design is `docs/design/3.8-groundwork-design.md`. 3.9 took what 3.8 delayed, in three parts, each with its own design (above): the state machines made explicit (#864-#949, and #951-#1040 that its build found), the grid's sequencer reworked (for which old scenes and PSETs need not play as before, the maintainer's word of 2026-11-24), and the high tier's reverb freeze (#819, cut from 3.8).

---

## Decisions (2026-11-07)

1. **3.2's sound change:** accepted. Synth voices transpose by grain rate, and their grains start a grain length in the past.
2. **3.5 note assignment:** both modes, selected voice as the default (3.5, MIDI and MPE).
3. **3.6 hardware:** crow, Just Friends, W/, ER-301, TELEXo, Teletype, Launchpad, TouchOSC, Disting NT, OXI One, OXI E16, Faderpunk and Faderbank (including the Faderbank 16nx; added 2026-11-11, #555). The E16 takes the place the Midi Fighter Twister had in the brainstorm (no Twister layout is planned).
4. **Pi 4 RAM:** 8 GB, so the high tier offers buffers up to 300 s (the 3.2 section's "Longer buffers", since removed).
5. **After the last feature release** (2026-11-08; 3.6 then, 3.8 since 2026-11-11, 3.9 since 2026-11-18): a full code review of the whole project, then 4.0 (no pre-4.0 release was made: `docs/design/4.0-design.md`, decision 9). Every finding, whatever its priority, gets its own issue and its own fix; none is deferred or accepted. *2026-12-08:* this held through the final review's nine rounds and round 9's fix wave; on 2026-12-08 the project's owner ended the review after that wave and kept #2151 as a stated limit of 4.0 (`docs/decisions/4.0.md`).

## Cross-release decisions (2026-11-08)

Taken by the maintainer from what 3.5 (polyphony and MPE) and 3.6 (integration) need, so neither redesigns 3.3 or 3.4. `docs/design/3.4-design.md` ("Decided 2026-11-08 (cross-release)") holds 3.4's detail; the 3.3 design's amendment holds the first.

1. **3.3's per-voice mix stage.** 3.3's Wave 0 (package 0c) moves the voice filter and the sends out of every grain synth into one per-voice stage after the grains. 3.4's cutoff and amp modulation act on that stage (its `filterFreq` control and `voiceLevel`), and 3.5's notes share their voice's stage.
2. **3.4's fast-modulation bus per note slot.** The engine offset bus is indexed by (voice, note slot, destination), with one note slot per voice in 3.4 (35 channels, where the approved layout had them). 3.5 raises the slot count for per-note pressure and slide without a redesign. *Set aside by 3.5 (its design's Question 1, decided 2026-11-12):* per-note values are controls on each note's own synth, set by one `noteExpression` per note, and the bus keeps one slot per voice (`fastModNoteSlots` 1); the addressing stays for a later release that wants per-note engine modulation.
3. **Chord-capable steps.** 3.4's pattern and scene format stores a list of notes per step (up to eight). 3.4's UI edits one note and its voices play the first; 3.5 adds chord editing and plays the whole list, with no format change.
4. **A step output registry.** The sequencer fires each step through outputs registered with `S.register_step_output(...)`; 3.4 registers only Strata's voices, and 3.6 adds MIDI out, Just Friends and W/ over ii and nb as one registration each.
5. **A modulation source registry.** LFOs, macros and gesture recorders register with `S.register_mod_source(...)` (a key, a name, a value and its range) and MOD lists sources generically; 3.5 registers MPE pressure and slide, 3.6 crow CV and MIDI CC.
6. **Transport following in 3.4.** The sequencer follows norns' clock transport (`clock.transport.start` and `stop`), so Link and MIDI clock start and stop Strata, as a SETUP option on by default. 3.6 then only adds MIDI out.
7. **16 macros** in four banks of four, in place of four: MOD, the arc and the grids show one shared bank, the 256's rows 10-13 show it, and scenes store all 16. 3.6's OXI E16 maps its 16 encoders one to one.

## Calls made in this brainstorm (any can be reversed)

- K1 held as ALT, with ALT+E3 as fine adjustment.
- Eight screen pages in 3.1 (VOICE, SEQ and SCENES added; SEQ chosen 2026-11-07). MOD arrives in 3.4.
- Lock and freeze are separate controls; the scene field name `frozen` stays (reversed: `locked` since scene format 9).
- Randomize keeps one level of undo.
- The performance setting is stored outside scenes and PSETs and applies at the next start.
- Buffer waveforms go through a file, not a poll.
- Playheads are estimated in Lua.
- 16 scenes in two banks (3.4).
- Six LFOs and engine-side fast modulation for a fixed set of destinations (3.4).
- 3.4 may swap places with 3.3 (reversed 2026-11-08: 3.4 depends on 3.3).
- Each release still gets its own design document, builder check and plan before code.
