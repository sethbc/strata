# The factory tool: rendering the samples

## Must not break

- **Seeded, so identical bytes on one SuperCollider version.** Every render script seeds both generators: `RandSeed.ir(1, <seed>)` is the first UGen of every SynthDef (after its `var` lines, with no UGen in a `var` initializer before it), and `thisThread.randSeed = <seed>` comes before the score is built. Two renders on one version give the same bytes (the fixture's test checks it); scsynth seeds its generators from the clock otherwise. Another version may differ.
- **A WAV is committed once, with its tuned set** (design section 5), after it has been approved by ear. Until then it is rendered into a draft folder outside the repository and pushed to the devices from there. This package commits no WAV: the tests render what they check, and the fixture is a script.
- **Every sample meets the plan's audio limits**: WAV, 48 kHz, 16-bit, at most 16 s, a peak at or under -1 dBFS (0.891 linear), mono unless width is the point. The levels are set in each script to stay under the peak; `wav.info` measures it after, in the test and in the runner's line.
- **The exact length**: scsynth's NRT render writes one block (64 frames) past the score's last time, so each script ends its score a block early (`seconds - (block / rate)`), and the file holds exactly `seconds × 48000` frames.
- **A failed render never leaves a file that passes**: the runner removes `<out.wav>` first and again on every failure, and an `ERROR` in sclang's output fails the render even when sclang exits 0.
- **`wav.info(path) -> {channels, rate, bits, frames, peak} | nil, reason`** keeps its name and return value: the factory tool's other commands and tests load `tools/factory/lib/wav.lua` with `dofile` and call it.
- Every `.lua` file of the tool is under `tools/factory/lib/` (norns' script menu skips a `lib` folder; a structure test, #813).

## Owns

- `tools/factory/lib/wav.lua`: a small RIFF reader. `wav.info(path)` walks the chunks after `RIFF<size>WAVE`, takes the `fmt ` and `data` chunks (a chunk running past the end of the file is refused), and accepts PCM (format 1, or an extensible format whose sub-format is PCM) at 16 bits. It returns `channels`, `rate`, `bits`, `frames` (the data's samples over the channels) and `peak`, the largest absolute sample over 32768, linear. Anything else is `nil` and a reason: no file, not RIFF WAVE, no `fmt ` or `data` chunk, not PCM, not 16-bit. It reads the samples with `string.unpack` on Lua 5.3 (the tool's) and with byte arithmetic where there is none (LuaJIT, which the suites also run on).
- `tools/factory/render.sh <script.scd> <out.wav>`: runs `QT_QPA_PLATFORM=offscreen sclang <script> <out> <score>`, where `<score>` is a temporary file for the score's OSC commands. The script reads them as `thisProcess.argv[0]` and `[1]`. Its output goes to a temporary log, line buffered through `stdbuf` where it exists (sclang's output to a file is otherwise block buffered, and after an error sclang waits at its prompt with the `ERROR` line still in its buffer). The runner checks the log each second and stops sclang and its children (`ps`, children first) at the first `ERROR` or at `FACTORY_RENDER_TIMEOUT` seconds (default 120; without `stdbuf`, as on macOS, an error is found only then). Then `lua` reads the result with `wav.info`: a 48 kHz 16-bit WAV prints `rendered <out>: <frames> frames, <channels> channels, peak <peak>` and exits 0; anything else prints one line, `render failed: <why>`, and exits 1 (2 for wrong arguments). It needs `sclang` and `lua` on the path and no audio device or JACK: `Score.recordNRT` runs scsynth without one.
- `tools/factory/render.sh --all <key> <out dir>`: renders every `tools/factory/render/<key>/<name>.scd` to `<out dir>/<name>.wav`, in name order, and stops at the first failure.
- `tools/factory/render/fixture/tick.scd`: the runner's test fixture, 0.1 s mono (4,800 frames), a tick with seeded noise in it, so its two renders match only while the seeds hold.
- `tools/factory/render/cuts/`: the cuts set's three samples (below).

## The scripts

Each is one `Score.recordNRT` at 48 kHz, `"WAV"`, `"int16"`, with the SynthDefs sent as `/d_recv` at time 0 and a `/c_set` at the end time; its action posts `ERROR: scsynth exited <n>` when scsynth fails and ends in `0.exit` (sclang would wait otherwise). A SynthDef's `var` lines come first: a statement before a `var` is a parse error (the facts' gotcha, `docs/design/4.0-facts/samples.md` section 3). Hits are placed to the sample with `OffsetOut`.

- `beat.scd`, `beat.wav`: two bars at 96 BPM, exactly 5 s (240,000 frames), mono. A kick, a snare with ghost notes and closed and open hats, written as one string a voice, a character a sixteenth. Every hit starts on its sixteenth's frame (7,500 frames apart), so the 16 equal slices of the set's slicing fall on the 15,000-frame eighth-note cuts. The hats' and ghosts' levels vary from the seeded sclang generator. Peak 0.695.
- `phrase.scd`, `phrase.wav`: four bars at 96 BPM, exactly 10 s (480,000 frames), mono, in A minor with its key note A3 (MIDI 57, the set's `key`): an FM pluck melody from A3 to A3 over a quiet pad (Am, F, C over G, Am). The last note and the pad have faded before the end. Peak 0.516.
- `air.scd`, `air.wav`: 12 s (576,000 frames), stereo, the set's one sample whose width is the point. Fourteen partials a side on A minor's notes, each a whole number of cycles in 12 s, swelling at whole numbers of cycles too, so the frame after the last is the first again and the loop has no click; band-passed noise swells through a window that is silent at both ends. Peak 0.528.

The three together are 3.7 MB (air 2.3 MB, phrase 0.96 MB, beat 0.48 MB), of the 8 MB all the sets' audio shares.

## Tests

`test/unit/factory_render_test.lua`: the reader on WAVs the test writes (a 12,000-frame mono file with one sample at 0.5; a stereo pair with a negative peak; seven refusals), and, with `sclang` on the path, the fixture rendered twice to identical bytes, a script with an error failing with one line and its stale output removed, and the cuts set's lengths, channels, rate, bits and peaks. Without `sclang` (the Lua CI jobs) the three render tests each print one `skipped` line.
