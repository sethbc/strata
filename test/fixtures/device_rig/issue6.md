**Held to 4.0.** This list is run once, on the 4.0 build; no 3.x release waits on it, and nothing added since 3.2 has run on a device yet. Each release's section below lists what that release added, to be checked then.

The essential checks that only a real norns can do. CI already covers the logic, the command interface and the engine on SuperCollider 3.13 and 3.14. These cover what it can't: norns' own scsynth, sound, CPU, the SD card and real controllers. **About 40 minutes on the Pi 4 shield, plus about 12 on the factory norns (§7).** Each item says what passing looks like.

**Setup:** install current `main`, restart norns from its menu (SYSTEM > RESTART; maiden's `;restart` restarts only matron and never picks up an engine change), open Strata, keep maiden's console visible, and have one long (60 s or more) stereo file and one 44.1 kHz file in `~/dust/audio`.

## 1. Starts cleanly (2 min)
- [x] Strata loads with **no errors** in maiden. This is the first run of the current engine on norns' own scsynth.
- [x] SETUP shows tier **high** on the Pi 4 shield, with 60 s buffers or more.

## 2. Sound, levels, CPU (8 min)
- [x] Start all 7 voices on their synths. The sound is **clean, with no dropouts or crackles**. norns' CPU readout (menu) stays **below about 70%**.
- [x] Levels are **balanced** voice to voice. The Resonator sits in the mix and isn't far louder. Switch a voice to a buffer and to the input: **no big level jump** (3-6 dB is acceptable).
- [x] Turn grain size up to its maximum on all 7, then switch sources fast on several voices: **no "alloc failed"** in maiden, **no voice goes silent**, no clicks. That's the real-time memory worst case.

## 3. Buffers and files (8 min)
- [ ] Record a take on BUFFER, then save it (ALT+K3): the screen shows **`saving buf <n>`, then `saved buf <n>`**.
- [ ] Load the **44.1 kHz file**: it plays at the **right pitch**.
- [ ] Load the **long file** into a slot, then save it: the save finishes in **a few seconds**, and while it runs **encoders and MIDI still respond**.
- [ ] `;restart` (or reload Strata): the buffers **come back**, and SETUP shows `buffers: k restored`.

## 4. The 3.2 sound features (10 min)
- [ ] **Freeze:** on a synth voice and on a buffer voice the sound holds; **spectral** freeze on high gives a smooth held spectrum, with no buzz.
- [ ] **Loop region** on a buffer voice: grains stay inside the region, including reversed grains.
- [ ] **Variation:** reverse probability and pitch jitter are audible; **scale quantize** keeps notes in key.
- [ ] **Per-voice filter and sends:** each type (low, high, band) works, and delay and reverb sends work per voice. **FX bypass** on and off has **no click**. The high-tier **FDN reverb** sounds smooth, with no metallic ringing.

## 5. Controls (8 min)
- [ ] Keys and encoders on each page do what their hint row says. The screen is **legible**, and no text is clipped (MAIN, VOICE, SEQ, BUFFER).
- [ ] **MIDI** from a controller: notes, velocity and pitchbend play the voice; a CC mapped through PARAMS > MAP moves its param.
- [ ] **Scene recall and mapped CC echo (#1063).** Map a control with MIDI echo enabled, then recall a scene that holds its current value. Verify the controller receives one CC with the mapped value even though the control does not move.
- [ ] **Grid** (if connected): pattern steps play, the **playhead matches the SEQ page**, and one sequence-length key press repaints once. On a 64 grid with the pattern stopped, row 8 column 1 shows **which half is up** (dim for steps 1-8, brighter for 9-16).
- [ ] **Arc** (if connected): rings sweep smoothly and feel right on MAIN, FX and BUFFER, and the LEDs look right at each ring's maximum and minimum.

## 6. Leave it running (passive, while you do 2-5)
- [ ] With the pattern and the scene sequencer running, use it normally for **about 30 minutes**, including two or three long loads and saves: **sclang never crashes**. A crash shows in maiden as `grey count error` or Strata going silent. This is the real-world check for #131, a garbage-collector bug in norns' SuperCollider 3.13; long loads and saves are the stressful part.

## 7. Factory norns: CM3, standard tier (12 min)
Strata must never break a CM3. Install the same `main` and run:
- [ ] SETUP shows tier **standard** on its own (`auto` must never pick high on a CM3), with 16 s buffers.
- [ ] All 7 voices on their synths: clean sound, **no dropouts**, and norns' CPU readout leaves headroom (**below about 85%**).
- [ ] Grain size at maximum on all 7, then fast source switches: **no "alloc failed"**, no silent voice.
- [ ] One buffer voice with variation on (reverse, jitter) plus the per-voice filter: still **no dropouts**. Grain synths are heavier in 3.2, and this is the CPU worst case that matters on a CM3.
- [ ] Record and save a 16 s take: it shows `saved`, and pattern steps and MIDI **don't stutter** while it saves.

## 8. The 3.3 additions (Pi 4 shield and CM3)
Run each on both norns unless it says otherwise.
- [ ] **CPU at the worst case** (seven voices at grain size maximum, fast source switches) with **one recording** running (a pre-master loop recording into a slot a voice reads), then with **all eight slots recording**: no dropouts, and norns' CPU readout leaves headroom.
- [ ] **Real-time memory** on norns' own scsynth with recordings running (the worst case above): no `alloc failed` in maiden, no silent voice.
- [ ] **A clock-synced take** (BUFFER sync beat, then bar) starts on the beat, with the **internal clock** and with **Link**.
- [ ] **The head guard by ear:** a buffer voice reading a slot during a **loop recording** into it, at **rate 1** and at **rate 4**: no click where the grains meet the record head.
- [ ] **The threshold pre-roll** on drums: a take armed by level keeps each hit's attack.
- [ ] **A 300 s file's start point** (Pi 4, high): moving the start reloads it in an acceptable time, and the engine keeps responding meanwhile.
- [ ] **The arc glide** at a few scrub frictions (100%, 50%, 0%): letting go of the scrub ring glides and slows down as expected.
- [ ] **CPU of an idle engine** against 3.2 (on the CM3, watch for denormals in the 14 always-running filter banks of the seven mix stages: the idle CPU must not creep up over a few minutes), and of **seven playing voices** against 3.2 (the seven mix stages).
- [ ] **A voice filter at 200 Hz, res 0.9**, by ear, through a voice's attack, a source switch and a cut: the fades run before the filter now (about -2 dB of difference at that setting while a fade runs, `docs/design/3.3-design.md` §0c.4, exception 1); nothing objectionable.
- [ ] **The master at default drift**, by ear with all seven voices: the shifter's shorter window (#306) holds a steady tone with no flutter, and the limiter does not pump.
- [ ] **Pi 4 on high:** SETUP shows the buffer length you expect, now that the per-voice copy rings take about 10.8 MB more (#494, #495).
- [ ] **A monome 128 stood upright** with SETUP's rotation at 90 or 270 gets the 8×16 layout, and it is back to normal after you leave Strata (#323).
- [ ] **A MIDI controller with LED feedback** mapped to a voice's freeze follows the grid's freeze keys and scene recalls (#519, #538), and all notes off stops held drones.

## 9. The 3.4 additions (Pi 4 shield and CM3; about 25 minutes, plus the soak running while you do them)
Run each on both norns unless it says otherwise.
- [ ] **CPU at the worst case with modulation** (#617): the worst case of §2 (seven voices at grain size maximum, fast source switches) with six LFOs on fast destinations (pitch, position, size, filter cutoff, level, at 20 Hz) and scatter at full depth on all five destinations: no dropouts, and norns' CPU readout leaves headroom (below about 70% on the Pi 4, 85% on the CM3). Scatter alone is about 180 control-rate UGens, about twice the design's estimate.
- [ ] **Real-time memory** on norns' own scsynth, on both tiers, with that modulation running: no `alloc failed` in maiden, no silent voice.
- [ ] **A soak with every message source at once** (an hour on the Pi 4, 15 minutes on the CM3; #617): six LFOs (three running in Lua at 10 Hz, three in the engine), a recorder looping the morph, recorders looping macros, all 16 macros moved at once from MIDI CCs, 16 matrix routings (eight on fast destinations), the patterns at 300 BPM with ratchets. Up to 576 messages a second come from the LFOs and the matrix and 1500 from the send budget. Passes: no xruns, sclang's CPU steady, and sclang never crashes (#131: `grey count error` in maiden, or Strata going silent).
- [ ] **The 48 Hz LFO clock's cost:** with six LFOs running in Lua, matron's CPU stays low (`top` over SSH) and the screen, keys and grid stay responsive.
- [ ] **The morph at 10 applies a second** with seven voices: a fast sweep of `morph` (a CC or the arc) between two scenes that switch sources plays without dropouts or stuck voices.
- [ ] **Gesture playback against Link:** a bar-quantized recorder loop stays on the bar for 5 minutes in a Link session, and a Link start plays it from the first beat.
- [ ] **A quantized loop woken by a MIDI start** (fixed off-device; worth a listen): a bar-quantized loop playing when a MIDI clock sends start plays from the first beat, never a loop's length of silence.
- [ ] **Ratchets at 300 BPM:** steps with four ratchets at 1/16 sound even and never stutter.
- [ ] **The step keys by hand:** a tap toggles its step as the key comes up; a step held 0.3 s opens the step editor on the screen, and letting go closes it and toggles nothing.
- [ ] **Transport following** from a MIDI clock (start, stop; continue does nothing) and from Link with start/stop sync on: a start plays every voice from step 1, a stop stops them, also when the start arrives while the norns is busy (a long load).
- [ ] **A clocked LFO in the engine with the MIDI clock stopped:** note what it does (it keeps running at the last tempo, where an LFO running in Lua freezes) and whether that matters in play.
- [ ] **The scene name entry** (SCENES, ALT+K2 on a slot): naming a slot through norns' text entry, also with the norns menu opened and closed during it, leaves the page, keys, arc and grid working.

---

## 10. The 3.5 additions (Pi 4 shield and CM3; about 25 minutes, with an MPE controller and a plain keyboard)

- [ ] **A chord on each source, both tiers:** hold a chord of four on a synth voice (Karplus, then Resonator), a buffer voice and an input voice: every note at its pitch, clean starts and ends, no xrun at the default pool (8 on high, 4 on standard).
- [ ] **The pool on the CM3:** raise SETUP's `note pool` from 4 with chords held on several voices (Karplus first, then buffer voices) until it xruns; confirm the default of 4 or note what it should be. On the Pi 4, the same up to 16.
- [ ] **Each controller in `mpe selected`** (a LinnStrument, the Osmose, the Exquis; its bend range matched to `mpe bend range`, 48): every note bends on its own, pressure swells its note, slide moves the main control from where the touch began; the Osmose's 14-bit pressure and slide are smooth.
- [ ] **A LinnStrument's two splits in `mpe split`:** the left half plays voice 1 and the right voice 2 with nothing else set; a range learned in SETUP's `mpe & zones` editor (ALT+K3, two notes) routes as set, and the two learned notes sound nothing.
- [ ] **Full MPE expression for a minute on the CM3:** eight fingers pressing and sliding on one voice: no xruns, no stuck note, the other voices' LFOs keep their rate.
- [ ] **A frozen voice played as a chord:** freeze a synth voice under a held chord (its extra notes end), then play keys: each plays the frozen sound at its pitch; unfreeze with keys held: the notes continue as synths, not struck again.
- [ ] **The unfreeze tail:** a frozen synth voice held as a chord, the voice's own key lifted during the freeze, then the unfreeze: is the lifted note's tail (about 0.3 s at the defaults, up to about 1 s at full position spread with 0.5 s grains) heard as a fault?
- [ ] **A source switch under a held chord on Karplus:** the restarted notes are not plucked again; is the wait for the string's own exciter heard as a gap?
- [ ] **A frozen synth voice's chord through a scene recall to a buffer voice:** every note in tune.
- [ ] **A plain keyboard with aftertouch, note off on auto (latch):** press a chord hard and lift: it holds up to 6 dB over the struck level; `press target` off restores 3.4's. Is that the wanted default?
- [ ] **A MIDI chord on a gated voice** (`seq gate` on, patterns stopped): every added key opens the gate, with no extra accent.
- [ ] **A latched MIDI note under a pattern on the same voice, `note cap` 1:** every step plays and re-pitches the voice, as in 3.4.
- [ ] **Long files on the high tier (#211's fix):** right after the script loads, load a file of several minutes into a buffer and save a long buffer right after, several times, with maiden open: no `grey count error`, each load shows its length and waveform, each save's file appears, the engine keeps running.

## 11. The 3.6 additions (integration; with whichever of these devices are at hand; each check a minute or two)

Nothing in 3.6 has run on a device: it was built from the devices' documents and from stubs. Check what you own; a device you do not own stays unchecked.

Per device:
- [ ] **MIDI out, plain**: a synth on a USB port. IO > voice: `midi` port the synth's, channel its channel. Start a voice or a pattern: notes sound; stop: they end (no stuck note). Unplug and replug mid-note: all notes off, then plays again.
- [ ] **MIDI out, a device moved**: with a pattern playing to the synth, open SYSTEM > DEVICES and move it to another port: no note stays on (it gets all notes off where it arrives), and whatever now sits on its old port plays nothing of its.
- [ ] **MIDI out, MPE**: an MPE synth (or the Disting NT). Voice mode `mpe`, members set to match the synth. Play two notes with bend: each bends alone. Set a second voice to MPE on the same port: `port has an mpe voice` flashes and the settings go back.
- [ ] **CC out and program change**: `cc 1` source `lfo1` to a synth parameter mapped to that CC: it moves. `pc out` on: recall scene 3, the synth gets program 2. `pc in` on: send program 4 from a controller, scene 5 recalls.
- [ ] **OXI ONE**: Multitrack tracks on channels 1 to 7, USB: voices play. Clock source midi: start on the OXI starts the patterns, stop stops them. Arranger program change recalls a scene (check which scene: off by one?).
- [ ] **Disting NT**: plain and MPE as above on a polysynth algorithm; a CC slot moves a mapped parameter; `pc out` loads the preset `#<n>`.
- [ ] **crow**: in 1 `cv` range -5..5 with a voltage: MOD's `CR1` follows. In 1 `trigger`, action `next scene`: a pulse past 1 V recalls it. out 1 `v1 pitch` and out 2 `v1 gate` on a scope: 1 V an octave, note 60 at 0 V; out 3 `clock` div 1: a 5 V pulse every beat. Unplug and replug crow: it resets and the outputs return.
- [ ] **crow, a gate into an envelope**: out 2 `v1 gate` into an envelope, a pattern on voice 1 with `seq gate` off: every step retriggers the envelope (the gate drops about 0.03 s before the next step). Turn the output's source from `v1 gate` to `v2 gate` while voice 1 sounds: the jack goes to 0 V.
- [ ] **ii bus, Strata leads** (crow connected to the modules): `bus leader` `strata leads`. Just Friends: set `jf` on a voice, notes sound (SPEED at sound). W/ synth: `w/ syn` on, notes sound. ER-301: `er-301` port 1 with `SC.CV` and `SC.TR` on port 1. TELEXo: `txo` output 1, pitch then envelope. Consecutive steps retrigger the ER-301's and the TELEXo's gates.
- [ ] **ii bus, crow unplugged mid-note**: a note held on an ER-301 port or a TELEXo output, crow's USB pulled and put back: the gate falls once Strata leads the bus again.
- [ ] **ii bus, Teletype leads**: `teletype leads`; Teletype runs `CROW.C1 3` (scene 3), `CROW.C2 1 1` (voice 1 starts), `CROW.C3 1 1 100` (retrigger). Strata's own ii targets (`jf`, `w/ syn`) stay silent. (That Strata sends no ii message at all needs a bus monitor; without one it cannot be checked.)
- [ ] **W/ tape**: `strata leads`, Tape engine on the W/: each row of `w/ tape` does its command; `ii queue full` never shows in normal use.
- [ ] **nb**: with a voice mod installed and enabled (restart norns), `v1 nb` lists its players; choose one: steps and played notes sound; stop the voice, nothing stuck. A PSET load picks the player again by name. With a player chosen while `bus leader` is not `strata leads`, the `voice` section's title shows `[!]`; set the bus to `strata leads` and it goes. (No page render covers these rows: say whether they fit the screen.)
- [ ] **OXI E16**: `e16 port` set; encoders turn the macros one detent a step. With `extras/e16/strata.lua` loaded: rings follow the macros and labels read the macros' targets. The script uses `string.char`, which the E16 manual does not list: if it errors, note it.
- [ ] **Fader box**: `faders port` set: a fader moves its macro only after it meets the macro's value; the strip on `controllers` shows `|` and `.`; with hires on, a 14-bit box is smooth.
- [ ] **A controller on the MIDI input's port**: set `e16 port` to the port SETUP's `midi` row names: Strata plays no notes from that port, and SETUP's row shows the owner.
- [ ] **iii grid and arc**: upload with diii, set `grid port` / `arc port`: they attach (`16x8`, `4 rings`); keys and LEDs work; unplug and replug re-attaches. A voice routed to the grid's port by MIDI out lights nothing on it.
- [ ] **midigrid**: mod on, `midi grid` on, a Launchpad: it attaches as `16x8`, and pressing its pads plays no voice even when it is on the MIDI input's port. After unplugging and replugging it, `midi grid` off and on brings it back.
- [ ] **OSC**: from TouchOSC (both layouts: open each, check it loads) send `/strata/scene 2`, a macro fader on page 1, voice run. `feedback` on: values come back, and no loop on a moved control.
- [ ] **Tape loop**: `tape` on: Strata's output loops; `speed` -1 plays backward; a PSET read while it runs lets no input into the loop; leaving the script puts norns' mixer levels back.

Per bound (what to watch):
- [ ] **MPE messages**: sixteen held MPE notes all moving: no stall, newest values win (at most 24 messages a step).
- [ ] **crow lines**: six LFOs on crow's outputs plus notes: gates and pulses never late, followed values updated each tenth of a second (at most 32 lines; counting them needs a scope or crow's own monitor, so without one check only that nothing is late).
- [ ] **ii queue**: a chord of eight to four ii devices at 300 BPM with ratchets: every note sounds and none sticks; a start is refused while 48 wait (the title shows `<n> dropped`), an end is never lost. (The four messages a 1/48 s cannot be measured without a bus monitor. Under a load that stays above the bus's rate the voices share the bus in turn: #710, fixed in 3.7.)
- [ ] **Remote grid**: a full page change on a 16x16 grid in iii mode reaches it within about a tenth of a second (96 LEDs a 1/30 s).
- [ ] **OSC feedback**: moving many watched params at once: at most 32 messages a 1/15 s, the longest-waiting first, none starved.
- [ ] **Defaults**: a fresh Strata (or a 3.5 PSET) sends nothing to any port, crow, ii or OSC.

Two the build raised:
- [ ] **How many ii messages crow takes at once before it drops one**: with the bus led by Strata and many gates high, change `bus leader` away from `strata leads`. Strata sends at most fourteen offs and fifteen lines in all at that moment, on the reading that crow's leader queue holds sixteen, and lowers any gate left high when it next leads. Count which gates stay high, and find the number crow accepts before it drops. Changing straight from `strata leads` to `teletype leads` can send eighteen lines at once: say what crow does with them.
- [ ] **TELEXo in envelope mode**: a note there has two offs (the trigger and the envelope gate), so seven voices on an ER-301 and a TELEXo can have twenty-one offs waiting. Stop all seven voices and the patterns at once: every gate and envelope must fall. Then leave the bus with all of them sounding: tell which stay high past the fourteenth, and that they fall when `strata leads` is set again.

## 12. The 3.7 additions (rhythm; Pi 4 shield and CM3; about 30 minutes, with two or three drum loops, a metronome and a 16x16 and a 16x8 grid if at hand)

Nothing in 3.7 has run on a device: slices, the transients pass, scan and follow, the synced delay, the envelopes and fill were built from the documents and checked against stubs and a silent scsynth.

- [ ] **Transients on real drum loops:** load a drum loop (a clean break, then a dense or reverberant one) into a buffer; BUFFER, K3 on the `slices` field, `mode` `transients`. When `analyzing` goes, step through the slices (E2) and play each from a pad (note 36 up, the voice's `slices` on `one`): every hit has a slice starting at it, no slice starts mid-hit or in a tail, and turning `sens` from 0% to 100% adds hits from the strongest down (and listens to nothing again: no `analyzing`). Note the sensitivity that suits each loop, and any hit it misses.
- [ ] **A sliced loop against a metronome, three tempos:** a one- or two-bar loop sliced (`equal` 8 or 16, or transients), its `bars` row set so its tempo is right; the voice's `buffer scan` 1, `scan mode` one shot, `follow` stretch, `slices` overlap; a pattern whose steps play slices 1 to 8 (or 16) in order. With a metronome or drum machine following norns' clock (MIDI clock out or Link), play it at 90, 120 and 160 BPM: each slice lands on its step and the loop stays on the beat for a minute at each tempo, with no drift and no slice cut short or doubled. Then `follow` repitch at 90: in time, and lower.
- [ ] **The transients pass's time:** with a stopwatch, from the change to `transients` (or the first turn of `sens` after a load) to `analyzing` going away: a full 16 s slot and a full 300 s slot on the Pi 4 (high tier, `buffer length` 300), and a 16 s slot on the CM3 (and a 300 s one if the high tier runs there). Meanwhile a pattern and an LFO keep their time, no xrun, and maiden shows no `grey count error`. Note each time.
- [ ] **Sixteen overlapping slices on a CM3:** SETUP's `note pool` at 16, two buffer voices with `slices` on overlap and `scan mode` one shot (their `note cap` at 8), a fast pattern of slice steps on both (or a pad drum roll): no xrun, no stuck slice, every slice ends at its end; then the pool back at its default.
- [ ] **The synced delay by ear across a tempo change:** FX's delay `sync` on, `time` at 1/8D, `fdbk` about 60%, a percussive pattern. The repeats sit on the dotted eighth; change the tempo from 120 to 90 and back (the 256's tempo keys or PARAMETERS > CLOCK): the repeats move with it within a moment, with a short glide and no click or burst. At 60 BPM, `time` at 1 bar shows `1 bar>1/2` and plays a half note. `ping` at 100%: the repeats alternate left and right.
- [ ] **A five-millisecond envelope on a filter:** EN1 at `attack` 5ms, `decay` 200ms, `sustain` 0; routing R1 from EN1 to `v1 vfilt` at +100%; voice 1's filter lowpass, `mix` 100%, its freq low (about 300 Hz); a pattern on voice 1. Every step plucks the filter open at once with no click, as crisp at 16th notes as at quarters; a gated step with `sustain` 0.5 holds it open for its gate. The same envelope routed to a slow destination (`v1 dens`) shows `EN1 ~5ms 200ms` on MOD.
- [ ] **An envelope route moved under a held note, by ear (4.0's fades: #1309, #1315-#1317, #1340):** EN1 at `sustain` 100% with a long `release`; routing R1 from EN1 to `v2 amp~` at -50%; voices 2 and 3 sustained pads, voice 1 gated so EN1 holds. On MOD, turn R1's destination between `v2 amp~` and `v3 amp~` several times a second, then its source between two gated voices, then recall two scenes that route R1 differently within a second. Each change fades over about 20 ms with no click on either voice, and each voice is back at its own level a second after the turning stops; the same under section 9's soak load, on the Pi 4 and the CM3.
- [ ] **The fill keys, 256 and 128h:** a pattern with some steps' `cond` set to `fill` and some to `!fill`. Hold the 256's row 8 column 9 (the 128h's row 8 column 4): the `fill` steps play and the `!fill` steps go quiet while it is held, the key lights 15 and SEQ shows `fill` on the selected voice's row; let go: back as before. Latch fill on SEQ's `fill` row (K3): the key lights 15 and a press and release leave it on. Hold the key and change the grid's page, or unplug the grid: fill ends. On the 128h, columns 1-3 still play and stop the patterns.

## 13. The 3.8 additions (sound; Pi 4 shield and CM3; about 25 minutes, with a MIDI keyboard and a grid if at hand)

Nothing in 3.8 has run on a device: it was built from the documents and checked against stubs and a silent scsynth (SuperCollider 3.13 and 3.14.1).

- [ ] **The new types' CPU on a CM3:** all seven voices on `wave`, then `additive` (a four-note chord held on each), `noise`, `saw` and `formant`, at their defaults with a pattern running: no xrun, no `alloc failed` in maiden; note the CPU meter for each (additive is the heaviest).
- [ ] **Types by ear:** turn a playing voice's `type` row on VOICE through several types: the sound changes once, when E3 rests, with one short cut and no click or stuck note; a held chord plays on the new type. Listen for a level step between types at their defaults (wave against Pulse, additive against the others), and judge the aliasing of wave at `morph` 1 and additive at `stretch` 1 played at 1-2 kHz.
- [ ] **Voices that grain each other, on a CM3:** every voice on another voice's source at size 0.5, density 200: no xrun. Two voices reading each other at `level` 2 build and hold under the limiter, never run away, and fall quiet when one level comes down.
- [ ] **Tunings:** load Partch's 43 in the scale and tuning editor and play a keyboard: keys step through its tones from the root and a quantized voice lands on them; a `.scl` file copied from a computer (CRLF line ends, a BOM) into `data/strata/tunings/` is listed and loads.
- [ ] **A 3.7 PSET and plain sends:** a fresh start on the CM3 sounds as 3.7.0 did; a PSET saved by 3.7 loads with no error line, the reverb a little quieter (about 3 dB) and the delay's echoes over the dry sound.
- [ ] **The delay's freeze and clear:** freeze the delay over a playing patch (ALT+K3 on a delay row): the loop holds its level and brightness for a minute and lets no new sound in; `clear` while echoing stops the echoes at once with no click. FX's dot in the header stands as a tall bar on every page while frozen, readable from arm's length.
- [ ] **Shimmer, five minutes, CM3 and Pi 4:** every interval on the delay and on the reverb: steady, no growth, no xrun; a reverb at size 1 with `shimmer reverb` 100% holds a quiet halo that never runs away. Note by ear the size and damping at which a dense send loses its reverb shimmer (to tune `shimmerOverInput`).
- [ ] **Voice presets:** save a voice into a slot with the name entry, restart Strata: it is listed; load it into a running voice; ALT+K2 on VOICE within 5 s undoes the load.
- [ ] **Every grid's seven pages** (the sizes at hand): each page key opens its page on each side; faders follow their params; a type key changes a running voice's sound at once; voices' mute, solo, lock and freeze light at once; the FX page's DF freezes the delay. On the 8x8, the chooser picks page, side and half.
- [ ] **norns' script list:** after a fresh copy, SELECT lists `strata` alone; the E16 script loads from `extras/lib/e16/strata.lua`.

## 14. The 3.9 additions, first part (the state machines made explicit; Pi 4 shield and CM3; about 20 minutes, with a grid, a MIDI synth, crow and a TELEXo if at hand)

Nothing of 3.9's first part has run on a device: its fixes and the states it shows were built against stubs and a silent scsynth. CI's tests and seeded walks cover its logic, so these cover only what they can't: norns' own clock scheduler and scsynth, the OLED and the grid's LEDs, real outside devices and the SD card.

- [ ] **No clock error, anywhere:** run the passes below with maiden's console in view, then for five minutes: a pattern, an LFO and the scene sequencer playing; start and stop the scene sequencer and recall scenes during a crossfade, many times; replace a flash just as it ends; release a grid hold just as it fires; switch a crow clock output off, set a controller's port to off, unplug a remote grid and turn OSC feedback off. Maiden never prints `bad argument #1 to 'resume'`.
- [ ] **Spectral freeze bursts, Pi 4 (high tier):** a voice on its synth source, `freeze mode` spectral; hammer the freeze key while switching the freeze mode (or sweep both from a MIDI controller). The audio server never dies, and after the last unfreeze the voice plays live again (no held sound). A freeze mapped to a controller and sent right after Strata loads gives a held voice and a working unfreeze.
- [ ] **The delay's freeze, clear and a silent read:** freeze the delay over a sound, then `clear` (FX's row or the grid's DC): the freeze ends, the loop stops and new sound echoes again one delay time later, with no click beyond a normal release. While frozen, FX's `time` row shows `held`, readable on and off the cursor. From maiden, `params:read(<n>, true)` a PSET with another type and source on a running voice, another filter, delay level, reverb, shimmer, scale and tuning, its delay bypassed while the live delay is frozen: the sound follows the PSET at once, the voice plays its type and source, and the delay's freeze ends.
- [ ] **The delay's CPU with Clear and shimmer (CM3, standard tier):** all 7 voices playing, delay at 0.5 s, feedback 80%, `shimmer delay` 100%, an LFO sweeping the delay time; press `clear` every 2 seconds for a minute: no xrun, and the CPU readout stays below 85% and within 3 points of the same patch with shimmer at 0 and no clears.
- [ ] **What the OLED shows (arm's length):** SEQ's 5 px pattern rows on rows 1, 4 and 7 (the cursor's outline touches the cells above and below; the dim voice numbers 2-6 stack with no gap) and its status line (`[reset at bar]` while a division reset waits, `[S1 4 bars]` counting down with the chain on); VOICE's and MAIN's `[S]` in a field's place while a step locks it; the header's `STEP`, `ZONES` and `SCALE` while those editors are on top, and the page's title again when each closes; MOD's dim rows (an off LFO's L row, a routing at depth 0, on the arc ring too). Each is readable.
- [ ] **What the grid shows (a varibright grid):** with quantize actions on bar, PL (the 64's NV), FZ, a scene key pair and a released position cell blink after a press until the bar, and PL goes back at once when SEQ's K2 cancels; a freeze key pressed on a frozen voice whose source is then switched before the bar leaves it unfrozen at the bar. A set whose buffer file was moved blinks that slot's keys slowly (1 s on, 1 s off) on the sources page until a load or clear. A recorder in overdub (ALT+K3 on its MOD row, `dub`) sits at its own level on the scenes page, between playing and recording. Each level is told apart from its neighbors.
- [ ] **Outside devices around SYSTEM > DEVICES and a script change:** with a synth on a voice's port, move it to another port in the menu while a note sounds there and back: the note's off arrives as the menu closes. With a remote grid set in the rig on an E16's port (IO's row reads `in use` and `[held]`), load another script: a synth owed a note gets its off (and an MPE voice's zone its takedown, no setup), and the E16 gets no hello ask (CC 2 = 0) and no CC 4 = 0. Unplug crow with an ER-301 gate high: IO shows `n owed`.
- [ ] **A TELEXo's envelope under a flooded bus:** with crow and a TELEXo, Strata leading the ii bus, play chords on every voice to ii targets at a fast tempo until the ii title shows drops; set a voice's txo output to envelope mode during the flood. Stop the flood and change any voice's txo output: the envelope follows the gates with the `txo attack` and `txo decay` values (a long attack is heard), and back in pitch mode the gate no longer shapes it.
- [ ] **Buffers' states, high tier:** load a short file, then at once a long one (over 16 s): BUFFER shows `...` until it is read, never the short file's length, then its own. A long load whose check fails right after another load shows the earlier file back. A buffer whose remembered file was renamed shows `missing`, and ALT+K2 held (fill) leaves it alone. A 300 s save shows `saving` until `saved`; a full card shows `take <n> unsaved` or `buf <n> save failed` in the header; a grid overdub into a 44.1 kHz file's slot flashes `buf <n> replaced`. Turning `sens` during `analyzing` on a long slot keeps the slice editor responsive, and an overdub ended by K3 while the engine is busy shows `DUB` gone within about 5 s. A take synced to the bar with a delay under 10 ms starts (the slot leaves ARM).
- [ ] **By ear:** a buffer voice holding a chord, switched to a slot whose file has another key: the held notes keep their pitch with no click and no re-strike. A macro swept across an engine LFO's depth (`v1 pitch~`) through 0 and back: no click or phase jump at 0, and the wobble resumes where its cycle was.
- [ ] **A start the pool can't hold (was #939, closed into this line):** a known defect, read in the code and never run. When the real-time pool is exhausted at a start, the refused `/s_new` is forgotten only at the voice's next `voiceOn`, so the voice stays silent while Lua shows it running until it is stopped and started again. A refused mod synth leaves crossmod reading nothing, and a refused record synth waits for `stopRecord`. On the Pi 4 and the CM3, at the tier's worst case (every voice on its heaviest type and source, extra notes, both effects, shimmer), start and switch voices until maiden shows a `/s_new` failure, if it ever does. Note the voice, what the screen shows and what brings it back. If it happens in normal play, the fix is an engine report of a failed start (a poll naming the voice) that Lua shows as stopped: open an issue for it with what you saw.

Report: tick what passes. For anything that fails, add a comment with what you saw, maiden's console output and the voice, page and source settings, and it becomes its own issue. Earlier comments here (measurements from 3.0-3.2 development) are superseded by this list. They covered timing details CI now checks, or measurements that are no longer essential.







## 15. The 3.9 additions, second part (the grid's sequencer reworked; Pi 4 shield and CM3; about 30 minutes, with a 16x16 grid, an 8x8 if at hand, a MIDI keyboard and an external clock)

**Steps, values and pitch**
- [ ] A gated voice at `seq gate floor` 25 % plays at about a quarter of its level between steps and at full level on a step; at 0 % it is silent between steps, as before.
- [ ] A pulse voice's gate is tight on each source kind. P, G and M read clearly on SEQ's rows (check the `f` before an `M`).
- [ ] A position value on a buffer voice holds through plain steps and goes back at a stop. A cutoff value chosen by hand opens the filter.
- [ ] A pitch value on a synth voice: listen at position spread 0 and 1 for lateness or smearing from the ring lookback. A held MIDI key plays the key's pitch, and the next value step after its release moves the voice again.

**The grid**
- [ ] The lane side's lights read apart at 1, 2, 3, 4 and 8, and a short lane visibly drifts against the hits. On an 8×8, side 2's halves read as the user page says.
- [ ] Step view, on a 256 and a 128: hold a step 0.3 s with side 2 shown and the bars appear; K2 with the key down returns the pane to the lanes. On the 128v the bars grow from the top, and the clearing key is the last lit one: check that both feel right.
- [ ] Loop, on each size (64 both halves, 128h, 128v, 256): hold a step, press a second key of its line while playing. It loops between them and lands back in time on release, with the steps outside dimmed. Then hold a loop, switch the letter and press a further key: the loop's end moves and no step is written.
- [ ] On a 16×16 with side 1 over side 2, the two panes' keys are independent.
- [ ] Roll: hold R1-R4 on a 1/16 voice at 120 BPM. The repeats are even (31 ms at R4), a move voice's roll swells, and a position value stutters. The roll stops the instant the key is let go and the voice is back in time. With two roll keys held, letting the first go changes nothing.
- [ ] Perform side: on an 8×8, build an order with OR and the letters on the left half while holding FL on the right. On a 16×16 with both panes on side 2, FL, OR and the letters behave as on one pane.

**Letters and the chain**
- [ ] With an external clock (MIDI or Link), pick another letter while playing. It switches on the next bar and plays from that bar's first step, with the chain on and off.
- [ ] An order of four letters walks a bar each, from its first letter at a start.
- [ ] RN on a move voice: the new hits move the voice.
- [ ] A voice preset loaded during a fade, with letters and lane lengths set, keeps the voice's pattern.
- [ ] A chain at chain bars 1, under heavy load, never loads several scenes on one beat.

**Screen and files**
- [ ] On the OLED, SEQ's rows `len repeats` / `16` and `letter` / `A ABDABDAB` read clearly, and the hint `K2:back K3:step E3:lane len` reads whole.
- [ ] Load and save the largest scenes file (every letter of every voice full, about 3.3 MB, 19474 tables) on the CM3 and the Pi 4: time the read and the save, and watch memory.



## 16. The 3.9 additions, third part (the high tier's reverb freeze; Pi 4 shield for the freeze, CM3 for its refusal; about 10 minutes, with a MIDI controller if at hand)

The freeze was measured on a silent scsynth only: the 3.8.0 match (difference 0), the one-minute bar on thirteen cases, the pool. These checks cover what that can't: the sound by ear, norns' CPU, and its own server's pool.

- [ ] **It holds for a minute (Pi 4, high tier):** play a sound into the reverb at size 0.8, damp 0.5, then freeze it (`reverb freeze` in PARAMS, ALT+K3 on FX's reverb row, or the grid's RF) and stop the sound. For a minute the tail neither fades nor brightens nor dulls, with no click at the freeze and none at the release. Released with nothing playing, it decays as a normal tail; released with sound playing, it is back to the live reverb within about 3 s. Repeat at shimmer 1.
- [ ] **What moves while frozen:** turning `size` while frozen changes nothing until the release, then glides. FX's size row shows `held` meanwhile. Turning `damp` darkens and brightens the held tail, and back at its value it sounds as before. Shimmer adds nothing while frozen. New sound played into it is not heard in the tail.
- [ ] **A bypass, a PSET and fast toggles:** bypass the frozen reverb, then lift it: it comes back empty and unfrozen, with `reverb freeze` at 0 and a mapped controller's LED off. Load a PSET that leaves the reverb running: it stays frozen. Load one that bypasses it: the freeze ends. Toggle the freeze ten times in two seconds from a controller: no click, no stuck tail, and maiden prints nothing.
- [ ] **CPU and pool (Pi 4):** with every voice running and the reverb frozen, note norns' CPU (its menu's or `top`'s scsynth line) frozen and unfrozen; the freeze should add little. At the tightest worst case (`docs/status.md`'s memory paragraph: about 4350 KB free, 766 above the floor, on the check's server), maiden shows no `/s_new` failure.
- [ ] **Standard tier (CM3):** `reverb freeze` is refused: set from PARAMS or a controller it goes back to 0, a mapped controller hears the 0, FX's reverb rows show `--` for it, and ALT+K3 on them does nothing. The reverb sounds as in 3.8.0.




## 17. The 4.0 additions (factory sets; Pi 4 shield and CM3; about 25 minutes, with an audio input and a MIDI keyboard if at hand)

The sets were checked on the stubs only (`test/unit/factory_sets_test.lua`: each loads clean on both tiers and keeps the rules) and drafted against the meter on a silent scsynth. These checks cover the first run on a real card and each set by ear. Run the first two inside the set-aside window (`tools/factory/device.sh set-aside` first, `restore` after the measurements), as `docs/notes/tools/factory-device.md` orders the session.

- [ ] **First run (Pi 4, data set aside):** after `set-aside`, load Strata. Within a few seconds `tide` plays its first scene, `low tide`, with no voices 1 and 2 starting first; the header shows `tide`; SCENES shows `seq` on, and the scenes move on by themselves (about 20 s each, a fade of about 6) through all six and back to the first, with no click, cut or voice drifting at a change. maiden prints only information lines.
- [ ] **Stopping the tour and loading another set:** turn `seq` off on SCENES: the scene playing stays. Load `cuts` from SETUP's factory sets list (the second K3 if asked): it ends on its first scene. Restart Strata: no set loads by itself.
- [ ] **Restore:** after the measurements, `restore` accepts the first run's folder, removes it and puts the data back; Strata starts with your own scenes again.
- [ ] **Each set on both tiers (Pi 4 and CM3):** load `tide`, `cuts`, `mirror` and `chime` in turn. Each loads without a console line but its information lines, ends on its first scene, and every scene sounds when recalled with the patterns stopped and nothing plugged in; K2 on SEQ brings in its steps. `cuts`' samples copy once (a second load copies nothing). On the CM3 nothing is refused and `mirror`'s spectral freeze modes hold as `hold`.
- [ ] **What the sets ask of you:** in `mirror`, scenes 2, 3 and 5 take a mic or an instrument into the input, a voice freeze holds it, ALT+K3 on FX's delay row freezes `trail`'s delay; in `loopback`, a sounding voice switched to read itself rings out and dies away. In `chime`'s `hands`, a MIDI keyboard on channel 6 or 7 plays the just tones.
- [ ] **Levels (by ear, both tiers):** no scene clips the limiter audibly or is near silent. The Karplus voice's level beside the other voice types is still to be decided (#1350): listen to a Karplus voice beside a wave and an FM voice at the same amp, then to `mirror`'s `loopback` and `trail`, which the meter read 11 to 12 dB and 4 to 5 dB under the other scenes with nothing plugged in (#1350 lists what could lift each and what it costs), and to `halo`, the set's first scene, which sits at the floor with about 2 dB under the limiter.
- [ ] **With the patterns playing (both tiers):** press K2 on SEQ in each set's scenes and listen again: `chime`'s `choir` may bring its peaks near the limiter while its chords play. At each chord change the held notes move to their new pitches with a fresh accent and no tail under them, the same on both tiers; on the CM3 only, stopping the patterns and starting them again within a few seconds cuts the old chord's tails (its pool holds four extra notes).
- [ ] **Lost replies (both norns, after the session's loads, saves, recordings, freezes and scene changes; #1352):** on each norns run `awk 'NR==1 || $2 ~ /:(DF16|DF20)$/ {print $2, $NF}' /proc/net/udp` (over SSH: quote it for the remote shell). The last column is each socket's count of dropped datagrams: `DF20` is sclang's port (57120), `DF16` scsynth's (57110). Write both counts for each norns here. 0 says a lost reply is remote on a device; a count above 0 on `DF20` means replies were lost, and maiden's log then holds `strata: ...: no /synced from the server within ...` lines where the engine asked again or went on: copy those lines here too.
- [ ] **The device helper's first use (#1363):** at the session's first `set-aside`, read its output: if it prints that sclang's answer about the engine could not be read and quotes what came back, copy that line here (the helper then waited a fixed time and checked for half-written files; the expected text is corrected from this line). An earlier day's kept folder is restored in two runs, `restore --kept <date>` then `restore --kept <date> --confirm <value>`, which copies the data folder to the workstation first.
- [ ] **`halo` on the CM3:** its two reading voices hold about 26 grains at once each; watch the CPU on SYSTEM and listen for dropouts while it plays for a minute.




