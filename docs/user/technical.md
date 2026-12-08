# Technical Details

Architecture and signal flow of the engine, and the off-device checks, for the curious. Developers should also read AGENTS.md and the files in docs/notes/. Back to the [README](../../README.md).

## Architecture

The engine uses SuperCollider for synthesis and granular processing:
- Seven independent synthesis voices
- Up to eight notes on each voice: its own note and up to seven extra notes from a note pool the seven voices share (Performance tiers, below). A synth voice's extra note is another synth of the voice's kind on its voice bus, so the voice's one granular processor grains the whole chord; a buffer or input voice's extra note is a granular processor of its own, playing at the note's rate; a frozen synth voice's notes are streams of its frozen sound. Every note of a voice goes through the voice's one mix stage. The script decides which slot a note takes and which note a new one replaces; the engine holds at most one sounding and one fading synth in a slot, and never more notes than the pool, whatever arrives
- Individual audio buses for each voice
- Per-voice granular processors: two sample-aligned `GrainBuf`s (left and right) per voice. A synth- or input-sourced voice's grains read a ring buffer of its recent sound (a voice-sourced one, 3.8, the read voice's output ring: the last 4 s of what that voice plays dry), a buffer-sourced voice's read the sample; both pan their grains the same way (the same fixed pan spread), and a buffer- or input-sourced voice's pan places it as it does a synth voice. A buffer grain never reads past the end of the sample, so short samples play at an even level. Grain pitch is the grain's playback rate, an exact transposition with no pitch-shifter stage
- Real-time synthesis memory does not depend on grain size: what counts is how many synths run at once. Each voice keeps at most its running synths plus one fading out and one being cut, and each extra note one sounding and one being cut, however fast notes, source changes or scene recalls come, so all seven voices fit in norns' 8 MB real-time pool with room to spare. With no extra note playing, at the worst moment, with six engine LFOs, scatter and sixteen envelopes running, about 3.6 MB is in use on the standard tier and about 4.3 MB on the high tier (the engine check's memory test as CI runs it, on SuperCollider 3.13, at 3.7), and the check requires at least 3 MB of the pool left free on standard (3.5 MB on high). With all sixteen extra notes the pool allows playing at once, the worst moment the check measures leaves 1970 KB free on standard and 1760 KB on high (1750 KB on SuperCollider 3.14.1), against the 1280 KB the check requires there
- Eight stereo buffers (each a pair of mono buffers: 16 s on the standard tier, about 49 MB in all, up to 300 s on the high tier) and a live stereo input bus. Each voice also keeps the last 4 s of its own sound and, for a frozen input or voice source, a 4 s copy of its own (about 22 MB for the seven), plus 4 s of what it plays dry for the voices that read it (its output ring, about 10.75 MB for the seven), and the input keeps its history (16 s, 60 s on the high tier)
- Switching a voice's source replaces its grain synth; synths never stack
- Cross-modulation routing via control buses
- Each voice generates a modulation signal from its output (buffer-, input- and voice-sourced voices copy their grains back to their voice bus, so they modulate other voices too)
- One mix stage per voice after its grains (the Voice Stage of the signal flow below): the voice's own filter, the level of a buffer-, input- or voice-sourced voice (a synth voice's level is set in its synth), and its delay and reverb sends. It writes the voice's dry sound to the main bus and its sends to a delay send bus and a reverb send bus beside it ([Each voice's filter and sends](effects.md#each-voices-filter-and-sends))
- Master effects chain: the multimode filter (on the main bus and on each send bus, with the same settings), stereo delay (fed by the delay send), reverb (fed by the reverb send and the delay)
- A limiter, then soft saturation, on master output
- MIDI and most LFOs run in the Lua script and reach the engine as parameter changes; an LFO on a voice's grain pitch, position, size, filter cutoff or level runs in the engine itself

## Performance tiers

Strata runs on one of two tiers, chosen by the engine each time the script starts:

| | standard | high |
|---|---|---|
| buffer length (each of the eight) | 16 s | 16, 60, 120 or 300 s (60 by default) |
| grains per voice (at most) | 128 | 128 |
| live input history | 16 s | 60 s |
| note pool (extra notes the voices share, by default) | 4 | 8 |

The **performance** field on the SETUP page picks the tier ([SETUP](pages/setup.md)):
- **auto** (the default) - high on a Pi 4 or Compute Module 4 norns (CM4, CM4S), standard on a CM3, a Pi 3 or anything else
- **standard** - standard on every norns
- **high** - high on every norns; on a CM3 or Pi 3 it may cause audio dropouts (xruns), and SETUP says `may xrun`

The **note pool** field on SETUP sets how many extra notes the seven voices can play at once, 0-16 on either tier (0 plays one note per voice). The default follows the tier: 4 on standard, 8 on high. Every extra note is another synth running, so a large pool asks more of the CPU: on the standard tier SETUP shows `may xrun` under a pool above 4, since how many notes a CM3 plays without dropouts has not been measured on a norns yet. The real-time memory holds the full 16 on both tiers (Architecture, above). Like the performance setting, the pool is a setting of the norns, not of a patch: it is saved at once to `notes.data` in Strata's data folder and no PSET or scene holds it, but it takes effect at once.

On the high tier the **buffer length** field sets how long each buffer is. The buffers live in the norns' memory (eight stereo buffers of 300 s take about 922 MB), so the engine checks how much memory is free when it starts: if the chosen length would leave less than 1 GB free, it steps down to 120, 60 or 16 s, and SETUP shows it (`300 s -> 120 s (memory)`).

Both fields are settings of the norns, not of a patch: no PSET or scene holds them. They are saved at once to `performance.data` in Strata's data folder (`~/dust/data/strata/`) and take effect the next time the script starts (restart the script, or norns, to apply them); until then SETUP shows `(next start)`. The status line `running: high, 60 s` or `running: standard` shows what runs now. The engine writes what it chose to `performance_active.data` beside it, which the script reads as it starts. If that file cannot be written and no old one is left, Strata runs standard. An old file the engine cannot replace (the data folder or the file became read-only) is what the script reads, so the engine runs the tier that file names, high included, until the file is removed by hand: SETUP then shows `old active file kept`.

## Long buffers

On the high tier each buffer holds up to the buffer length (60 s by default, up to 300 s). Recording, loading, clearing and saving work as on the standard tier, with a few differences:
- **Loading** a file longer than 16 s checks it first (decoding it, to catch a damaged file) without stopping the rest of Strata: the buffer keeps what it held until the check is done, then fades and loads the new file. Load, record into or clear the buffer meanwhile and the later action wins. A longer file than the buffer holds loads its first part (a 300 s file on 60 s buffers loads its first 60 s). The part being loaded is copied to temporary files first (115 MB for 300 s of stereo), kept in the norns' memory (`/dev/shm`) while there is room there, so the SD card never writes files that live a few seconds, and on its storage otherwise; ones a crash leaves are deleted the next time Strata starts (`dust/audio/strata/scratch/` still holds the recorded takes).
- **Saving** a long buffer takes a while (a 300 s buffer about 2 s on a desktop computer, several seconds on the norns; the file appears when it is complete) and needs room for two temporary files of about 58 MB each, kept in the norns' memory (`/dev/shm`) while there is room there, else on its storage. If the memory fills up after Strata starts (another program used it), one save or slice analysis can fail; the next ones use the storage and succeed, and Strata tries the memory again a minute later.
- **What Strata cleans up when it starts**: in `dust/audio/strata/` and `dust/audio/strata/scratch/` it deletes only its own unfinished files a crash left (older than a minute, with names like `<date-time>-buf1.wav.1-4-<32 digits and capital letters A to F>.part`, or starting `strata-load-`, and those Strata 3.9 left: `<date-time>-buf1.wav.1-4.part` in `dust/audio/strata/` and `buf1.wav.1-4.part` in its `scratch/`), never your own files: a `.part` file you keep there (a partial download, say) stays. In its data folder (`dust/data/strata/`) it deletes any `.part` file older than a minute.
- The BUFFER page shows lengths of a minute and more as minutes and seconds (`1:05`).
- Buffer scan is a speed (since 3.7; 1 is the audio's own rate), so a scan moves through a 300 s buffer as many seconds of audio a second as through a 16 s one, and takes about 19 times as long to cross it.

## Audio Signal Flow

With a synth source, the voice synth feeds its voice bus and ring. The audio input has its own bus and ring. The granular processor reads from the chosen ring, a stereo sample buffer, or a voice’s output ring. Its grains go to the voice stage, which applies the voice filter and sets the dry level and effect sends.

The dry signal, delay send and reverb send each pass through a separate copy of the master filter. The dry path goes straight to the master. The delay returns to the master and can also feed the reverb. The reverb returns to the master, where drift, limiting and saturation shape the final output.

For cross-modulation, a modulation synth reads the voice bus and writes to a modulation bus that other voices’ synths can use.

```
Synth source:   Voice Synth → Voice Bus → Voice Ring → Granular Processor ┐
Buffer source:  Buffer (L/R) → Granular Processor ───────────────────────┼→ Voice Stage
Input source:   Audio input → Input Bus → Input Ring → Granular Processor ┤
Voice source:   a Voice Stage → its Output Ring ────── Granular Processor ┘

Voice Stage ─ dry ────────── Filter ─────────────────────┐
            ─ delay send ─── Filter → Delay ─┬───────────┤
            ─ reverb send ── Filter ─────────┴→ Reverb ──┴→ Master (drift, limiter, saturation) → Output

(one Voice Stage per voice: the voice filter, its level, the delay and reverb sends, the copy of a buffer, input or voice-source voice's grains to its Voice Bus, and the voice's sound before its dry level into its Output Ring, clipped softly, which any voice can read)
(a synth voice's extra notes are more Voice Synths on its Voice Bus; a buffer or input voice's are more Granular Processors into its Voice Stage)

Voice Bus → Mod Synth → Mod Bus → Other Voice Synths (cross-modulation)
```

## Engine messages (the engine gate)

Everything Strata tells the engine goes through one gate:
- **Paced, never dropped.** Up to 100 messages go at once, then 2000 a second (40 every 20 ms), under what the engine handles. Messages beyond that wait their turn in the order sent, so a hit never overtakes the settings before it. A very long wait (1000 messages) puts one line in maiden.
- **Lost messages are found and resent.** About a second after a burst's first message, Strata asks the engine how many messages of each voice, of the buffers and of the global settings it received. It asks sooner if a message just before the burst already started that second, and, if a question is already out when the burst starts, a second after its answer. It asks only once everything queued has gone out, so when that second ends while the burst is still being sent, it asks at the burst's end. Where the counts differ, it sends a voice's whole set, the global settings or a lost load again, so a voice can snap to its settings about a second after a heavy burst begins, or as soon as a longer one ends: that is the repair. A recording or save whose message was lost shows `buf <n> rec lost` or `buf <n> save failed` ([BUFFER](pages/buffer.md)).
- **Steps can land late, within limits.** A recall that switches all seven voices at once takes about a third of a second to send, so a step played just behind it can land up to 0.32 s late. Steps whose own notes need more than about 40 messages every 20 ms (for example 102-message steps at sixteenths at 300 BPM) land late, later the longer they last: lower the tempo, the ratchets or the chord sizes. Fades, morph, LFOs, the arpeggiator, expression and the drift give way to a step's notes, so under a long fade with expression their values move more coarsely instead of the beat coming late ([SCENES](scenes.md), [Sequencer](sequencer.md)).

## Troubleshooting

- **`clock.lua:62: bad argument #1 to 'resume' (thread expected)` in maiden after loading a script again**: harmless, and norns' own. A clock whose wait ends while norns is still waiting to start the reload has its wake delivered after the old script's clocks are gone, and norns prints this line once for each such clock. Strata stops its clocks at the very start of its cleanup, so this is rare (about one reload in seven on a device), but no script can prevent it entirely, since norns' own clocks do it too. Nothing is lost and nothing else happens; ignore the line.

- **No sound at all after loading the script again**: the screen and the keys work but nothing sounds, and maiden's last lines are `free engine` and `CroneEngine.free`. Before loading Strata again norns frees the old engine and waits for the audio server's answer; if that answer is lost, no engine loads. Strata reads the server's answers as it frees and starts so this does not happen; if it ever does, SYSTEM > RESTART brings the sound back (loading the script again does not).

## Development

Off-device checks (no norns needed):
- `lua test/run.lua` (or `luajit test/run.lua`) - behavior tests against norns stubs
- `lua test/sync_check.lua` - checks Lua `engine.*` calls against the engine's commands
- `test/run_engine_check.sh [path/to/norns]` - compiles and exercises the SuperCollider engine against the norns `sc/core` classes (requires SuperCollider; the norns source defaults to `~/src/norns` or `$NORNS_DIR`)

The engine check uses `$SCLANG` if set, else `sclang` on `PATH`, else the macOS app. On Linux, install `supercollider-language`, `supercollider-server` and `jackd2`, start a JACK server with a dummy driver (scsynth needs one, no sound card required) and run the check headless:

```sh
jackd --no-realtime -d dummy -r 48000 -p 1024 &
QT_QPA_PLATFORM=offscreen test/run_engine_check.sh ~/src/norns
```

Two runs on the same scsynth port collide (it is 57110 unless `STRATA_SC_PORT` says otherwise), so give each run its own `STRATA_SC_PORT` to run checks side by side, avoiding 57120 and the few ports above it.

`test/run.lua` also checks that AGENTS.md's engine command table lists exactly the engine's commands, and that the docs name no engine command or repository file that no longer exists.

GitHub Actions (`.github/workflows/test.yml`) runs all three on every pull request and on pushes to `main`: the Lua tests under Lua 5.3 (the version norns runs) and LuaJIT, and the engine check on Ubuntu with SuperCollider, a dummy JACK server and `monome/norns` at a pinned commit. Both jobs (`lua`, `engine`) are required to pass before a pull request can merge into `main`.
