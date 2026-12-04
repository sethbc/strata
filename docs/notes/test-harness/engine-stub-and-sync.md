## Must not break

- Every engine command needs an entry in the stub's `engine_argument_checks` (an empty one when it takes no index or enumerated value), so a new command fails until its limits are decided.
- Every parser of the engine source runs `stubs.strip_sc_comments` first, so commented-out code is never counted.
- Call engine commands only as `engine.<name>(...)`. Any other use of the global `engine` fails the sync check, which cannot see what it calls.

The sync check allows the retained external four-argument `saveBuffer` command. The script sends `saveBufferRequest` with its own session token and request number.

## Engine stub

The command-check receiver models recording acceptance at `context.engine_sample_rate` (48,000 Hz by default) after OSC float32 conversion. A compatible bound start carries its managed file count in the same command. Its accepted-load observation lives through the next check, matching the engine’s one-shot comparison (#1702).


For save results, `context.save_result(value, lose_poll, bytes_written)` writes through the simulated engine's own handle to the current session receipt. Tests may drop the notification or shorten the write. `context.polls.fire("bufferSaveResult", value)` delivers a raw poll without publishing a receipt, including one held across reload. `NORNS_DIR=<norns> lua test/run.lua --dir test/fixtures/save-result-registry` drives the pinned norns registry through old and new production save handlers.

The files engine check compares all 256 receipt bytes after request 1 succeeds on SC slot 0 and fails on slot 7 with `test/fixtures/save-receipt-slots.hex` (four cells per line, one line per slot). The Lua buffer test supplies the same bytes through `context.write_save_receipt_cells(bytes)` and drives the production poll handler and timer.

**Norns' `Engine.commands`** (#1391): the stub's `engine.commands[name]` is `{id, name, fmt, func}` as `lua/core/engine.lua` builds it from the engine's report (ids from 1 in name order), and `engine.<name>` reads that entry's `func`, so the engine gate's wrapper is what a call reaches. A name the engine lacks is still a function that raises when called. The stub plays the engine's commands area too: each call that reaches it is counted in its bucket (`spec.command_buckets`, parsed from `commandBuckets`, modulo `spec.command_count_modulus`), and a `checkCommands` is answered at once on `commandCheck` as the engine would answer it (`context.engine_answers_checks`, true unless a test sets it false). `context.lose_engine_calls(n)` makes the next `n` calls vanish before the engine (counted in `context.lost_engine_calls`, never recorded or counted), standing in for sclang's full socket.

It rejects any `engine.*` call whose name, argument count or types do not match the SC `addCommand` signatures. An `f` or `i` argument must also be finite: a NaN fails every `<` and `>` of the range checks below and an infinity passes an open one, so both are refused as types (`must be a finite number`, `must be an integer`) (#477).

It range-checks the values, with limits parsed from the engine source by `stubs.parse_engine_spec` (`numVoices`, `numBuffers`, `inputSource`, `voiceTypeDefs` (3.8: the types, at least `numVoices`; the stub keeps each voice's type from the `setVoiceType` calls it sees, voice v on type v at each install, and checks `setVoiceParam`'s names against that type's def), the SynthDef `arg` lists):
- voice 0..numVoices-1, slot 0..numBuffers-1, source 0..numBuffers+1;
- mod slot 1..N (`modBus1..N` on every voice SynthDef), mod source -1..numVoices-1;
- the whole-number controls the engine rounds and clips (`name.round.clip(low, high)`: `filterType` 0-2, `grainMode` 0-1, and the stage's `seqGate` and `voiceMute` 0-1, 3.4; 3.8's `overlapOn`, `arpOn` and `arpFold` 0-1);
- 3.4's five fast-modulation commands (`docs/notes/engine/modulation.md`), each index as the engine checks it, from the modulation area's `numFastLfos`, `numFastDestinations`, `numFastLfoShapes` and `fastModNoteSlots` (literal `name { ^N }` methods, which `stubs.engine_spec_problems` requires): `setFastLfo`'s lfo 0..numFastLfos-1 (0-5), voice, destination 0..numFastDestinations-1 (0-4) and shape 0..numFastLfoShapes-1 (0-7); the lfo of `stopFastLfo` and `syncFastLfo`; `setScatter`'s masks, a bit per destination (0-31) and per voice (0-127); `setFastOffset`'s voice, note slot 0..fastModNoteSlots-1 and destination. Their continuous arguments are the engine's own clips (below: rate 0.003-50, depth 0-1, offset -2..2, phase 0-1, scatter rate 0.01-1). `setFastOffset`'s offset need only be finite (the type check): the engine clamps it after its own finite check, so Lua's matrix may send a sum past ±2.
- 3.5's four note commands (`docs/notes/engine/notes.md`), each index as the engine checks it, from the notes area's `noteSlots` and `notePoolMax` (literal `name { ^N }` methods, which `stubs.engine_spec_problems` requires): the voice and slot 0..noteSlots-1 (0-7) of `noteOn`, `noteOff` and `noteExpression`, `noteOff`'s cut 0 or 1, and `setNotePool`'s size 0..notePoolMax (0-16). Their continuous arguments are the engine's own clips: note -24 to 151, freq 8-20000, rate 0.25-4, velocity 0-1, bend 0.0625-16, amp 0-2, position, size and main -1..1.
- 3.8's tuning pair (`docs/notes/engine/tuning.md`), from the scale area's `tuningMaxTones`, `tuningMinPeriod` and `tuningMaxPeriod` (literal `name { ^N }` methods, which `stubs.engine_spec_problems` requires): `setTuning`'s count 1..tuningMaxTones and period tuningMinPeriod..tuningMaxPeriod cents; a valid `setTuning` opens a set the stub keeps (its count and period), and `setTuningTone` is refused with no set open, at an index outside 0..count - 1 or at cents outside 0 to below the set's period. The set's last tone (every index received; one sent again replaces it) closes the set and checks it as the engine does: tone 0 is 0 and each above the last, else it is refused. The engine hears the period and the cents as OSC floats, so the stub checks their float32 values (#960; `string.pack` on Lua 5.3, an `ffi` float on LuaJIT): two tones that differ only as doubles are equal, and a period of 4800.0001 is 4800. A refusal names what Lua sent beside the float32; the calls are recorded as Lua sent them.
- 3.7's three (`docs/notes/engine/positions.md`, `docs/notes/engine/notes.md`, `docs/notes/engine/buffers.md`): `noteRegion`'s voice and extra slot 1..noteSlots-1 (the own note's region is `setGrainParam`'s), `syncScan`'s voice, `setSlotGain`'s slot. Their continuous arguments are the engine's clips: start and length 0-1, phase 0-2, gain 0-16. `scanMode` (0-2) is an enumeration, read from `scanMode.round.clip(0, 2)`; `rootNote` is a grain param by its handler's key alone; `slotGain`, `t_scanSync` and `scanSyncPhase` are engine-owned, so `setGrainParam` refuses them.

Continuous arguments are checked where the engine enforces a limit (`argument_limits`):
- an FX control its SynthDef clips as it is (`feedback.clip(0, 0.95)`, `freq.lag(0.05).clip(20, 20000)`: the filter's freq, res and mix, the delay's time, feedback and mix);
- or an argument the command clips itself (`msg[2].clip(0, 1)`: `retrigger`'s velocity, `syncFastLfo`'s phase). A command's limits, its `setSynth` settings and its `param == \name` names are read from its own `addCommand( ... )` call, to the call's closing parenthesis, never from the methods after the last command of a file (#487);
- or 3.3's arguments of the three buffer commands, checked by hand in the stub's `checks` table: `loadBuffer`'s `start` at least 0, `saveBuffer`'s `start` and `length` 0-1, `recordBuffer`'s `feedback` and `threshold` 0-1, `source` 0-9 (2 + `numVoices`), `loop` 0-1 and `delay` at least 0;
- a rounding error of 1e-12 of the limit passes (a 0.01 step makes 0.95 into 0.9500000000000001).
- The engine clips no crossmod depth or mod speed, but AGENTS.md's table documents their ranges. So `setModAmpAmt`, `setModFreqAmt` and `setModSpeed` are checked against the controlspec of the Lua param that sends them (`DOCUMENTED_LIMITS`, read at call time). A test checks that AGENTS.md's row states that range.

Param names:
- A `setVoiceParam` name must be a control of that voice's SynthDef (`bend` is one).
- A `setGrainParam` name must be a control of either grain SynthDef (`grainDefFor`; the engine keeps the value for a later source switch) or a name an area handles itself (a `grainParamHandlers` key, such as `history`).

Keeping it current:
- Every engine command needs an entry in the stub's `engine_argument_checks`.
- Every `SynthDef(\name, {` in the engine source opens its function with an argument list (`arg ...;` or `|...|`): the stub reads each def's controls and defaults from it, and a def without one fails the stub's load (`SynthDef \name has no argument list the stub can read`), so every test fails (#777).
- A control added to a SynthDef needs no stub change, and the voice, slot and source limits follow `numVoices` and `numBuffers` (a test parses a patched copy of the engine).

Comments:
- Every parser of the engine source (the stub's `engine_signatures_from_source`, `engine_polls_from_source` and `engine_spec_from_source`, `sync_check.lua`, which uses the stub's, and the AGENTS.md table check) first runs `stubs.strip_sc_comments`.
- It blanks `//` and (nested) `/* */` comments but not strings, quoted symbols or `$x` characters, so a commented-out command, poll, SynthDef, argument or `Env` is never counted.
- An unterminated string, symbol or block comment is an error naming its line (it would otherwise swallow the rest of the file).

The spec also holds:
- `bufferSeconds` (its initial value), `standardBufferSeconds`, `bufferStateStride`, `bufferStateLoads` (#578), `numModSlots`;
- each SynthDef's numeric argument defaults (`synthdef_defaults`);
- `fx_commands`: the commands whose body sets an FX synth (`synths[\key] = Synth(\def, ...)`) through `this.setSynth(\key, \control, msg[i], ...)`, as a list of `{argument, synthdef, control}` read from every such `setSynth` call in the body.

Tests built on it:
- One sends every `strata_fx` param's default through `send_param_to_engine` and checks that each FX command then carries its SynthDef's defaults (the script never bangs its params, so until a param changes the engine plays those).
- Another checks that `numVoices`, `numBuffers`, `bufferStateStride`, `bufferStateLoads` and `numModSlots` equal `NUM_VOICES`, `NUM_BUFFERS`, `BUFFER_STATE_STRIDE`, `BUFFER_STATE_LOADS` and `NUM_MOD_SLOTS` (and `numModSlots` the `modBus1..N` count), a third that `standardBufferSeconds` equals `STANDARD_BUFFER_SECONDS` (the running length is a tier value, `S.performance.buffer_seconds`), a fourth that `numFastDestinations` and `fastModNoteSlots` equal `NUM_FAST_DESTINATIONS` (5) and `FAST_MOD_NOTE_SLOTS` (1), and a fifth that `noteSlots` and `notePoolMax` equal `NOTE_SLOTS` (8) and `NOTE_POOL.max` (16).
- The engine stub reads the tier from the test's `performance_active.data` (`stubs.active_buffer_seconds`, which validates it with the script's own `parse_active_text` from `lib/performance.lua`, so a file Lua rejects runs standard in the stub too): `recordBuffer` may not ask for more seconds than a slot holds on it. `h.write_performance_active(fields)` writes that file for the next `load_strata` (fields as the engine writes them, or a string as it is; none: no file, so Lua runs standard and prints its one line). `norns.platform` is 0 (unknown) unless a test sets it.

## Sync check

`lua test/sync_check.lua` is a static check over the script's Lua files (`strata.lua` and every `lib/**/*.lua`):
- every `engine.<name>(...)` call has a matching `addCommand` with the same number of arguments (a grouped expression or a table constructor counts as one), and every command is used, but the pending ones;
- **pending commands** (`sync_check.PENDING_COMMANDS`, one name per line): commands the engine has before the script calls them, each from the engine change that adds it until the Lua that calls it lands (3.4's fast-modulation and 3.5's note commands were pending so, and are all called now). A pending command may go uncalled; a call of one fails the check (`<path>:<line> engine.<name> is called but still pending`), and so does a pending name the engine does not have, so the list never outlives its use: an engine change that lands a command before its caller adds its name, and the caller's change removes it. `check_sources` takes the list as its third argument (default `PENDING_COMMANDS`), and the summary counts the pending ones. Its test checks the mechanism on a two-file fixture (a script file and an engine source of its own), never on the full sources;
- any other use of the global `engine` fails it, because the check cannot see what it calls: `engine[name](...)`, a command referenced without a call (`local f = engine.voiceOn`), `engine:x()`, a call without parentheses (`engine.loadBuffer "x"`) or the table itself as a value (`local e = engine`);
- only `engine.name` may be read or set. A table key or function parameter named `engine` (`{ engine = 1 }`, `function(a, engine)`) and `#engine` name no command and pass.
- `sync_check.check_sources(lua_sources, sc_source)` runs it on any list of `{ path = ..., text = ... }` files and reports `<path>:<line>`. The test patches `strata.lua` with each form, and checks that a bad call in a module is reported.
- `sync_check.check(lua_source, sc_source)` runs it on one source, reported as `strata.lua`.
