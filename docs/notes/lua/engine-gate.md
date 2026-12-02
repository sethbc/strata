## Must not break

- **Every engine command goes through the gate, in the order sent** (#1391). Its start step (`START_ORDER.engine_gate`, 1: before anything sends) replaces each entry's `func` of norns' `engine.commands` (`lua/core/engine.lua`: `engine.<name>` is that entry's `func`) once a load; cleanup step `CLEANUP_ORDER.engine_gate` puts norns' funcs back (only where the entry still holds Strata's wrapper), so no later script inherits them. The `engine.<name>(...)` call sites do not change: the sync check and the engine stub's argument checks still read them. `lib/engine_gate.lua` is the one file that may read `engine.commands` (the sync check's `COMMANDS_READER`).
- **Without norns' table, or with one of another shape** (missing, empty, an entry without a function `func`), nothing is wrapped and the commands go out unpaced and unchecked, with one console line (`strata: engine gate: ...`), never an error.
- **Paced, never dropped while the script runs**: at most `ENGINE_GATE.commands_per_window` (100) commands go out per `window_seconds` (0.02) window. A command goes at once while nothing waits and the window has room; otherwise it waits, first in, first out, for the next windows. Once anything waits, everything after it waits behind it, a step's `retrigger` or `noteOn` too, so a hit never passes its voice's params. A waiting command that raises is printed once per message and the rest still go.
- **The flush and check clocks are never canceled while the script runs** (#654's way): each ends at a wake that finds nothing to do. Only the cleanup step cancels them.
- **Cleanup drops what waits**: norns frees the engine before it calls cleanup (#461), so a queued command would reach nothing, or, after a reload, the next engine.
- **One count per command on the wire**, in its bucket: a voice command whose first argument is a voice (0-based) in that voice's (1..`NUM_VOICES`), a buffer command in the buffers' bucket, every other command (a voice command with a voice out of range too) in the global one. `ENGINE_GATE.voice_commands` and `buffer_commands` are the engine's `commandBuckets` (a docs test, `engine_gate_test.lua`); counts are modulo `count_modulus` (2^24, the engine's `commandCountModulus`). A check counts nowhere.
- **A check goes only while nothing waits**, so every command counted before it is on the wire ahead of it, and loopback UDP keeps the order.
- **Repairs**: at most `repairs_per_check` (2) a check, one console line each and one line for the rest, never a flash for a voice; a bucket repaired at `give_up` (3) checks in a row is left (acknowledged, one line) until a check finds it equal. `M.repairs()` counts them for the rig.
- **A lost buffer command is never sent again**, but a load: a recording sent late records the wrong moment. The loss is named on the console (`a buffer command missed, not sent again: ...`) and a recording's or a save's with its failure flash (`buf <n> rec lost`, `buf <n> save failed`).

## Owns

`lib/engine_gate.lua` (`S.lib.engine_gate`): `install`, `uninstall`, `wraps(name)`, `waiting()`, `counts()`, `repairs()`, `paced()`, `bucket_of(name, first)`, `answered(value)` (the `commandCheck` poll's callback), `state()`; `GLOBAL_BUCKET`, `BUFFER_BUCKET`. The constants are `S.constants.ENGINE_GATE` (`lib/constants.lua`). Its start step 1 and cleanup step 129 (`docs/notes/lua/state-and-voices.md`).

It uses `S.lib.engine_sync.resend_voice` (a voice's repair), `S.lib.notes.release_extras` and `resend_pool`, `S.lib.variation.send_scale`, `S.lib.tuning.send`, `send_param_to_engine` and `load_buffer`.

## How it works

### Pacing

The window is `floor(time / window_seconds)`; each command sent in it counts against `commands_per_window`. A command sent while the window has room and nothing waits goes at once (a hand edit, a step's hit, a note: no audible delay). Past that, it is queued. A send first drains what waits as far as the window allows, so a window's turn always takes the oldest first. The flush clock sleeps to each window's start and drains up to a window's worth.

The worst delay a command sees is the queue ahead of it: one window per `commands_per_window` commands waiting. The largest bursts Lua makes: a factory set's load (cuts: 445 commands, three `loadBuffer` and two source switches among them) about 100 ms; all seven voices switching source at once (7 × 77 commands, the device rig's last step, or a recall that switches them) about 120 ms; a full tuning (up to 129 commands) about 40 ms. A step's hit sent behind such a burst waits up to that long, in order behind its voice's params. With nothing waiting it goes at once.

`commands_per_window` is the one value the device rig varies. It was tuned off-device against the capped-socket reproduction (`docs/notes/test-harness/command-loss.md`): no loss at 100 down to a third of norns' socket, loss at a fifth; unpaced streams lose dozens to hundreds of commands at norns' size; paced at 300 a window nothing was lost here and at 500 cuts lost 59. So 100 keeps a margin of three both ways.

### The send budget and the gate

The budget (`docs/notes/lua/engine-sync.md`, The send budget) decides whether a deferrable value is sent now or waits for its next window, coalescing a param's waiting values into its newest. The gate never decides anything about values: it only delays what was sent, in order. They count separately: the budget counts `send_engine_value`'s deferrable sends at the moment it hands them on, the gate every command at the moment it puts it on the wire. Neither starves the other: the budget's 150 a 0.1 s window (1500 a second) is under the gate's 5000 a second, so the budget's sends alone never make the gate queue; behind a burst they wait their turn in the gate's order like any command, and the budget's own clock still sends at its windows (the gate queues what it sends).

### Discrete switches (ruling 93 since #1391)

A recall's, a transition's end's and a morph crossing's discrete switches (voice starts and stops, source switches and their syncs, the option actions that call the engine) are still never counted or deferred by the budget. Since #1391 they go through the gate like every command: whole and in recall order, behind whatever waits, so they can land some tens of ms after the recall, never out of order (`engine_sync_test.lua`, "a morph crossing at a full window": the crossing lands within one window per 100 commands waiting ahead of it and in it).

### Checks

`check_seconds` (1 s) after a counted command, when no check is due or waiting for its answer, a check is due; the check clock sends it once nothing waits: `engine.checkCommands(number, ack, ack mask, the counts by bucket, each slot's loads_sent)`. `number` runs 1..127. `ack` names the last answer Lua acted on and the mask the buckets it repaired then (0 for none). With no answer in `reply_seconds` (0.5 s) it asks again with a new number, at most `check_retries` (2) times, then prints one line and waits for the next counted command.

The engine (`docs/notes/engine/structure.md`, Commands) answers on the `commandCheck` poll: `number * 2^17 + slots * 2^9 + buckets` (one float32). A bucket differs when Lua's count less the engine's is not the baseline the last acknowledged repair left there; acknowledging moves the baseline, so a loss is repaired once. An answer to any other check is late and ignored. After an answer, a new check is due when counted commands went out since the check, or a bucket was left for the next check.

### Repairs

- **A voice** (its bucket differs): its extra notes are released through `S.lib.notes.release_extras` (noteOff, a release, each slot's hooks told it ended, so `S.lib.io_targets` ends its notes in step; a stuck note is worse than a cut one), then `S.lib.engine_sync.resend_voice`: a running voice gets a start's whole set again in a start's order (source, type, kept values, `voiceOn`, which re-gates and never stacks, the grain restart hooks contained, the voice-level values, the modulated params), and stays running with no hit told; a stopped voice gets `voiceOff`, its stop hooks, then its source, type and kept values.
- **The global bucket**: the filter, delay, reverb, drift and shimmer senders again, the scale (`setScale`), the tuning and the note pool. Engine LFOs, envelopes and scatter follow their next change (named in its console line).
- **The buffers' bucket**: the buffer commands sent up to the check named, never resent (above).
- **A slot whose load count differs**: the engine took Lua's count (the engine adopts Lua's, not the other way: every load Lua counted reached the socket before the check, so from the check on both count the same loads, and Lua's waiting loads keep the numbers they wait on). When the slot's last buffer command was a load, Lua loads it once more (`load_buffer(slot, path, start)`), numbered after the lost one; a slot cleared or recorded since is left.

## Tests

`test/unit/engine_gate_test.lua`: the wrapping and unwrapping, the unpaced fallback, the window and its order, a hit at once and behind a queue, the buckets, the checks and their retries, each repair (by fabricated answers and end to end with the stub engine losing a command: `context.lose_engine_calls(n)`), the give-up, the buckets agreeing with the engine's, cleanup. The harness opens the window and turns the checks off for every other test (`load_strata({paced_engine = true})` keeps the gate's own: `docs/notes/test-harness/run-and-helpers.md`).
