# Slices

Since 3.7 a buffer slot's audio can be cut into slices, and a buffer voice can play them as notes: from a MIDI keyboard or pads, from a grid's row, or from the sequencer's steps. A sliced drum loop plays back hit by hit, in any order.

## What a slice is

A slot's slices are up to 64 markers in its audio, the first always at its start. Slice 1 runs from the first marker to the second, and the last runs to the end of the slot's audio. A slice shorter than 10 ms is never made: two markers are always at least 10 ms apart.

The slices belong to the file, as its tempo and key do ([Files](files.md)): load the same file again, into any slot, and its slices come back.

With a file tempo and Repitch follow, the last slice scans at the same speed as the other slices. Near the file edge, new grains start at the last position that leaves room to play their full duration.

With Stretch follow and a file tempo, Strata can keep a steady pitched slice in tune when the clock moves. This applies to forward one-shot slices with centered Hann grains, fixed pitch and position, and enough steady sound to measure on both channels or on one channel when the other is silent. Strata prepares newly loaded or edited slices in the background. A note played immediately can use the original granular sound while preparation finishes. Transient and unmeasurable material also uses the original sound.

Every one of these conditions must hold, or the voice's slices play the original granular sound. VOICE's `follow` row then reads `stretch [<cause>]` with the first condition that fails ([VOICE](pages/voice.md)):

- `peaks`: the slot's waveform (its peaks file) has been read. Just after a load this lasts a moment. A slot whose waveform could not be written stays here and is never stretched: BUFFER shows no waveform for it, and maiden's console names the file (`strata: cannot write <path>`, `buf<n>.peaks` in `~/dust/data/strata/`). Loading the file into the slot again writes the waveform again, as recording into the slot does (a new take or an overdub); saving the buffer does not. If the write failed because the card is full, free some space first.

- `tempo`: the file has a tempo and the clock gives one.
- `scan`: `scan mode` is `one shot`, the scan runs forward, and it follows the tempo: not a scan set to cancel the follow, nor one other than `1.00x` while the clock runs at the file's tempo.
- `frozen`: the voice is not frozen.
- `held`: its scan is not held or scrubbed (grid, arc).
- `grain`: grain position 0, grain pitch 1, spread 0, probability 100%, cloud density, size and pitch jitter 0, reverse, intervals, arpeggiator and quantize off, and continuous grain mode.
- `window`: a centered Hann window (shape near the middle, skew centered).
- `mod`: no modulation of any depth reaches the voice's Stretch inputs: no crossmod slot with a source and a frequency amount, no matrix routing, LFO, LFO on a macro, or scene fade or morph moving a macro, playing on its grain position, pitch, size, density, shape, skew, scan or any control under `grain`, or on master density; no scene fade or morph moving its size, density or scan or the master density (it is prepared once the fade ends or the morph rests; a tempo change, or a step's lock, note or value, during a fade or morph that moves none of them does not count, and prepares it at once; and a step's lock, note or value that holds one of them while the fade or morph moves it keeps the voice prepared while it holds, since the voice keeps playing the step's value); and no scatter on its pitch, position or size.
- `density`: grain density times master density is between 1 and 200 Hz.
- `rate`: the voice's buffer rate is 1 (a step lock on it counts). At another rate every note you start plays the original sound: the voice's own note and each new slice, which plays at the voice's rate. Only a slice note (`overlap`) already sounding when the rate changed keeps its rate and stays stretched, so Strata keeps preparing: that note keeps its tone, and a return to rate 1 needs no new preparation.

Each note must also play without MIDI pitchbend and without a bend, position or size from per-note expression (MPE): a note that has any of these plays the original sound. These belong to single notes and come and go while you play, so the row cannot show them.

The mark shows only on a voice with slices to play and follow set to `stretch`; a voice whose Stretch applies reads `stretch`.

## Making them

A file's slices are made and edited in BUFFER's slice editor: K3 on BUFFER's `slices` field opens it for the buffer under the cursor ([BUFFER](pages/buffer.md#the-slice-editor); its arc rings: [Arc](arc.md)). Its `mode` picks one of three ways, and BUFFER's field shows the result (`eq 12`, `tr 12` or `off`):

- **equal**: 2 to 64 parts of the same length.
- **transients**: Strata listens through the slot's audio once and finds where its hits are (the strongest 63, at least 30 ms apart). The sensitivity picks how many of them become markers: at 100% every hit found, at 0% only the strongest. Turning the sensitivity after that listens to nothing again; it only picks again from the hits already found. Strata listens again when you record over the slot or overdub it; loading a file never does. The hits found are kept only while the slot holds that audio: a file loaded again brings back its slices, and the first turn of its sensitivity (or a change to transients) listens to it once more. While Strata listens, the editor's slice line shows `analyzing`; turning the sensitivity or the mode meanwhile starts no second listen, and the markers come at the settings you have when it ends. If it still shows `analyzing` after 30 s (the answer was lost), the next turn of the sensitivity or the mode listens again.
- **by hand**: add, delete and nudge the markers. A marker stops 10 ms short of its neighbors and the end; a nudge with no room that way moves nothing and the hint row says `too close`. A slice made by hand stays until you change the mode or turn the count or the sensitivity, which makes the slices again (the hint row says `edits dropped`); a new listen after a take leaves hand-edited slices alone.

If the slot later holds less audio than a file's markers reach (a shorter slot on another performance setting, a file trimmed by its start point), the editor and playback show only the cuts within the loaded audio. A longer reload brings the other cuts back, including after hand edits to the shorter section.

## Playing them

Each buffer voice has a `slices` setting on VOICE (in its synth section, while it reads a buffer) and in the PARAMETERS menu ([Parameters](params.md)):

- **off** (the default): MIDI notes play the voice at their pitch, as before 3.7.
- **one**: each slice note takes the voice's own note, so a new slice replaces the last. It never starts another synth.
- **overlap**: each slice note plays in a note of its own, as a chord's notes do, up to the voice's note cap and the note pool all voices share ([Notes](voices-and-grains.md)).

A slice always plays at the voice's own pitch (`buffer rate`); its number picked the slice, not a pitch.

**From MIDI**: on a voice whose `slices` is one or overlap and whose slot has slices, note 36 (C1 on most pads) plays slice 1, note 37 slice 2, and so on. A note outside the slices does nothing on that voice. Velocity, pressure and slide work as for any note ([Expression](modulation.md#expression)); a position they move stays inside the slice. The `midi note off` setting applies as for any note, but for a one-shot slice: it plays to its end, so on an overlap voice taps one after another ring over each other.

**From a grid**: on every grid's positions page, the line of a voice that takes slice notes shows 16 of its slices, with the voice's bookmark keys on the page's second side picking which 16 ([Slice rows](grid/pages/positions.md#slice-rows)).

**From the sequencer**: a step's `slice` (on SEQ, after `cond`, while the voice reads a buffer: off, or 1 to 64) plays that slice at the step's first hit. On a voice set to overlap a step's slice takes the voice's own note first, as on one; while an earlier step's slice still rings there (in one shot with the scan moving, a slice rings on to its end, past the next step), the step's slice plays in a note of its own instead, and the ringing slice is not restarted. A slice that does not ring to its end is released at the voice's next step that plays. A chord's step plays inside its slice, as on one. When there is no room under the cap and the pool, the oldest step slice of that voice is cut to make room (a MIDI note is never cut for it). On a voice set to one, or off, the step's slice is the voice's own note for that step, and a chord on the step plays every note inside the same slice. A step naming a slice the slot does not have plays as a plain step.

## When a slice ends

What happens at a slice's end follows the voice's scan:

- In **one shot** with the scan moving, a slice plays once to its end whatever its key does: letting go of a key (or a pad) ends nothing early, and a note of its own ends by itself when its slice is through.
- In **wrap** and **bounce**, and in one shot with the scan at 0, a slice sounds while its key is held, as any note does; a step's slice sounds until the voice's next step that plays.
- With `midi note off` on release, a voice's last key normally stops it; while a slice of it plays to its end, the voice runs on and stops once that slice is through.

A step's gate can still cut a slice short. Loading, clearing or recording over the slot, switching the voice's source and stopping the voice all end the slices that voice plays.
