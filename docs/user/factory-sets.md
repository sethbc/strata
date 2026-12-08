# Factory Sets

The sets of sounds that come with Strata, how to load one, what a load changes and what each set has to try. Back to the [README](../../README.md).

A factory set is a ready-made starting point: the sound of all seven voices, the effects, LFOs, macros, matrix, sequences and gestures, a bank of named scenes, and, for one set, its own samples. Strata 4.0 has four: `tide`, `cuts`, `mirror` and `chime`. All four come with Strata. A fresh install starts Tide. On an existing installation you can choose any set from SETUP.

## Loading a set

On SETUP, K3 on **factory sets** opens the list of the sets: E2 moves between them, K3 loads the one under the cursor and K2 goes back ([SETUP's Factory sets](pages/setup.md#factory-sets)). If a scene of this session is not saved to disk yet, the first K3 only asks (`K3 again: drop unsaved`) and a second K3 within 2 seconds loads. While the list is open the header reads `SETS`. As a load starts, the hint row flashes `loading` (or `set not loaded` when the set's files cannot be read), and a K3 while a set is still loading only flashes `loading` again; when the load is done the header flashes the set's name.

A load that stops partway says so on the hint row, on whatever page you are on:
- **`set not loaded`**: a sample could not be copied (a full card, a damaged file; the console names it) or your scenes could not be backed up. Nothing of the set is in place but its samples copied so far. Load it again once the cause is gone.
- **`set partly loaded`**: an error stopped the load (a fault in Strata; the console shows it). What it set up to the error stays: the set's settings up to the one that failed (in the order of the PARAMETERS menu) and the buffers among them, the rest of your settings, and, if it had got as far as the scenes, the set's scenes in place of yours, which are kept in this load's backup (below). Load the set again, or load a PSET, to get a whole sound back.
- **`set loaded`**: the whole set is in place, but an error stopped the load as it finished, when Strata writes down which sets it has loaded (a fault in Strata; the console shows it). The sound and scenes are the set's; only that note is missing, and the header may not show the set's name.

A load ends on the set's first scene: once its sound and scenes are in, its lowest-numbered scene is recalled at once, with no fade and without waiting for quantize actions. The voices that play are that scene's (voices you were playing that it does not run stop), and the tempo becomes the one that scene holds.

**What a load changes**: every sound setting (the voices, grains, effects, LFOs, macros, matrix, sequences and gestures, the scale and the tuning, and the record duration and level), the sixteen scenes, the buffers the set names, and the tempo its first scene holds. Settings the set does not name go back to their defaults, so a set sounds the same whatever was playing before, but for what a load leaves as it is: a held freeze of the delay or the reverb (ALT+K3 on one of FX's delay or reverb rows releases it), fill's latch (the `fill` row in SEQ's edit view) and whether the patterns play (K2 on SEQ).

**What a load keeps**: your rig (the MIDI and MPE settings, the zones, the outputs to MIDI, crow, ii and nb, the tape, the transport, the record settings other than the duration and level, the input follow gain, the scene overwrite confirmation time, the action quantize (SEQ's `quantize` row) and the scrub friction (BUFFER's `fric`)) and norns' own settings; your scenes: before the set replaces them, scenes that are in no PSET are kept as a backup in Strata's data folder, as a PSET load keeps them: the first free name of `scenes.data.bak`, `scenes.data.bak.2`, ... `scenes.data.bak.9` (so after an earlier PSET or set load it is not `scenes.data.bak`), which the console line `scenes in no PSET kept as <name>` names (an old backup is removed when all nine names are taken; if that cannot be done the set does not load), and scenes a PSET holds stay in that PSET; and the audio in every buffer slot the set does not use. A set's samples are copied once into `audio/strata/factory/<set>-<version>/` and loaded from there.

## The first run

The first time Strata starts on a card with no data of its own yet (no scenes of yours), it loads the first-run set, `tide`, by itself, once, and starts by playing its first scene instead of the usual two voices. `tide` turns the scene sequencer on, so it moves through its six scenes on its own and starts again from the first.
- **To stop the tour** and stay on the scene that is playing, turn `seq` off on SCENES (E3 to the left on the `seq` field).
- **To load another set**, open SETUP's **factory sets** list and load it as above.

If the set cannot load, voices 1 and 2 start as usual, and Strata does not try it again at the next start. A first run happens only once: after it, and for anyone who already has scenes, Strata never loads a set by itself. Only a first run cut short by a restart while it loads runs again at the next start, and only while you still have no scenes. A scenes file Strata could not read or use (one from an older Strata too), kept aside as `scenes.data.kept` (or `.kept.2`, ...), counts as your scenes, so it stops the first run. Once Strata has noted that, the first run does not come back, even if you delete the copy: to hear `tide`, load it from SETUP's **factory sets** list.

## The sets

Only `cuts` has samples. `mirror` uses the norns' audio input in three of its scenes, and `chime`'s last scene is made for a MIDI keyboard; every scene of every set sounds as soon as it is recalled, with the patterns stopped and nothing plugged in.

In 4.0 the karplus voice loses its DC offset and its plucks play about 12 dB louder. Sets and saved scenes using karplus inherit the new level, including the signal it sends to effects or uses to modulate another voice.

### tide

Slow synth drones washing through the reverb, the delay and the shimmer, with no samples and nothing to plug in. It is the first-run set: its scene sequencer is on, so it tours its six scenes by itself, each for about 20 seconds with a fade of about 6, from its first scene even when your own tour was already running. In every scene macro 1 (MOD) opens the brightness and macro 2 adds space, and the morph's four corners are its first four scenes. The tour's next fade puts back every setting the next scene holds, a voice's lock among them (whether the patterns play is not one), so before you try a scene's tip, turn `seq` off on SCENES (E3 to the left on the `seq` field); K3 on a slot there recalls the scene you want.
1. `low tide`: a sub, a wavetable and an additive drone deep in the reverb, the wavetable slowly changing shape. Try: on MAIN, pick voice 3 with E2 and turn its first field (`tilt`) down to brighten the additive drone.
2. `glass`: the additive drone turns glassy beside a ring voice and a string that plucks itself, an octave of shimmer above, echoes bouncing left and right. Try: press K2 on SEQ, and the string plucks on its steps.
3. `breath`: noise and vowel voices, each through its own filter, slow LFOs opening and closing the filters, scatter nudging the grains. Try: raise the scatter depth on MOD.
4. `swell`: a wide saw pad over fm and a sub, the grain density rising and falling. Try: turn macro 1 for a brighter pad, macro 2 for a larger room.
5. `undertow`: resonator, folder and pulse voices modulating each other, mutations nudging their settings every few seconds. Try: lock a voice you like (ALT+K3 on MAIN) and let the others keep moving.
6. `open water`: all seven voices together, the effects open. Try: stop a few voices with K3 on MAIN and listen to what is left.

### cuts

Three samples in its buffers: a two-bar drum loop cut into 16 slices (slot 1), a short melody in A minor (slot 2) and a slow, wide haze of air (slot 3). Each scene is a bed of the melody or the air that sounds on its own; press K2 on SEQ to play the patterns, and the sliced beat comes in. Change the tempo (ALT+E3 on SEQ) and the beat and the melody stretch to follow it.
1. `loop`: the beat's 16 slices played in order rebuild the loop over the melody. Try: change a step's `slice` in SEQ's edit view (hold ALT+K2 on a step, then let go, to open it).
2. `shuffle`: the same slices out of order, with ratchets and a chance lane of its own length, so no two bars drop the same hits. Try: the `len chance` row in SEQ's edit view, or a quick ALT+K2 for a new pattern.
3. `halves`: voice 1 alternates its own two one-bar patterns, A A B A, while another voice plays hats on lanes of different lengths. Try: the `letter` row in SEQ's edit view to switch letters by hand (or a grid's voices page).
4. `melt`: the melody smeared in long, slow grains, the beat at half speed into a synced delay. Try: FX's delay rows.
5. `dust`: the air, with sparks of the beat, and a beat thinned out by step conditions, so it changes bar by bar. Try: a step's `cond` row in SEQ's edit view.
6. `turn`: everything at once. The chain is set up over scenes 1 to 4 and left off: turn on the `chain` row in SEQ's edit view (its chain section) and the patterns walk through the first four scenes.

### mirror

Voices that listen: they take their sound from the norns' audio input and from each other instead of their own synths, and the freezes hold what they hear. Every scene sounds with nothing plugged in; scenes 2, 3 and 5 come alive with something in the input (a mic, an instrument, a phone). No scene starts frozen.
1. `halo`: a plucked string plays itself, and two voices read it higher up, left and right. Try: switch one of those voices back to its own synth (its source, on BUFFER) to hear what reading adds.
2. `listen`: two voices grain the input in small grains, a little behind it, over a synth bed. Try: play or speak into the input, freeze voice 1 on a phrase you like and play over it.
3. `smear`: the input stretched into long grains from up to 16 seconds back, an octave of shimmer in the reverb. Try: feed it a held note or a chord, then freeze voices 1 and 2 to hold the cloud.
4. `loopback`: a plucked string read by a chain of voices, each reading the one before, and one voice that reads itself, ringing out whatever it played last. A voice reading only voices has no synth of its own, so a loop of them takes in nothing new: it rings and dies away. Try: switch a voice that is sounding to read itself (its source on BUFFER, its own number) and its tail rings out; turn its level up for a longer tail. Leave its grain size, density, shape and cloud (VOICE's grain section) where the scene puts them, and FX's density at 1 or below: larger or denser grains, a flatter grain shape or the overlap cloud can hold a loop at full scale, where it never dies.
5. `trail`: the input in short grains into a long ping-pong delay, with a string plucking itself. Try: play a phrase, then freeze the delay and play over the loop; K2 on SEQ chops the input in a rhythm.

### chime

One tuning for the whole set, `ji normal` (just intonation: the thirds and fifths are pure ratios, not twelve equal steps), with twelve tones to the octave, so each scene's scale mask picks the tones its voices may land on; SETUP's scale & tuning editor shows the root and the mask's notes. Press K2 on SEQ to hear each scene's step notes and chords. Recalling a scene never changes the tuning: it stays until you pick another in that editor, load a PSET or load another set (the other sets play in twelve equal tones).
1. `bells`: a self-plucking string and a ring voice over a five-note mask, quantize on. Try: play the patterns, then turn voice 1's `freq` on VOICE: it steps from tone to tone of the mask and never leaves it.
2. `choir`: formant and additive voices singing three-note chords in C minor, filling the standard pool of extra notes between them. Try: listen to the pure minor thirds; then, on MAIN, pick voice 3 with E2, press K2 until `>` is on `form` (its first field) and turn E3, or turn its `vowel` on VOICE.
3. `ladder`: a wave voice whose grains climb a chord of the scale and come back down (intervals `chord`, arp `up-down`), over an additive pad. Try: play the patterns; then, on MAIN, pick voice 5 with E2, press K2 until `>` is on `dens` (its third field) and turn E3 for a faster or slower climb.
4. `drone`: sub and resonator on a root and its pure fifth, the root moved by the scene, under a shimmer a fifth up. Try: change `root` in SETUP's scale & tuning editor and hear both voices follow it.
5. `hands`: set for a MIDI keyboard, with the scale off so every key plays one of the twelve just tones. With the patterns stopped an fm voice holds a low, dark note and a karplus string plucks itself about every seven seconds; press K2 on SEQ and the fm voice plays a sparse pattern. Each key, and each of the fm voice's steps, opens an envelope on its voice's filter. Pressure (aftertouch) opens the fm voice's filter and swells the karplus voice's note. Try: play along on the MIDI channel of the voice you want (channel 7 for the fm voice, 6 for the karplus voice), or set SETUP's `channels` row to omni and pick the voice with E2. An MPE controller, with `channels` set to `mpe selected`, also slides: its slide moves the voice's main control (the fm voice's index, the karplus voice's decay).

## Freezes and the play key

No set saves a freeze: a scene never starts frozen, so you freeze what you hear.
- **A voice's freeze**: E3 on the `freeze` row of VOICE's mix section, or the FZ key on a grid's voices page ([Freeze](pages/voice.md#freeze)). With SETUP's performance at high, a voice whose freeze mode is `spectral` holds a smooth spectrum; on standard every freeze holds the sound.
- **The delay's freeze**: ALT+K3 on one of FX's delay rows, or its `freeze` row ([FX](pages/fx.md)). It holds what the delay is playing as a loop you can play over.
- **The reverb's freeze** (high setting only): ALT+K3 on one of FX's reverb rows.
- **The play key**: K2 on SEQ plays and stops the patterns ([SEQ](pages/seq.md)). Every scene sounds with the patterns stopped; playing them brings in each scene's steps, rhythms and chords.
