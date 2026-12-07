## Must not break

- **Only `S.lib.envelopes` calls `engine.setFastEnv` and `engine.stopFastEnv`** (plan's One door each), and only from the engine senders of its route keys, never from a hook, a param action or the step itself: every send goes through the LFOs' round robin (`S.lib.lfos.mark_due`) and the send budget (`S.lib.engine_sync.send_engine_value`, inside `deferrable`). The engine gate's repair is the exception: it calls `send_engine_value` outside `deferrable` and never `mark_due`, so each of its sends goes at once, counted by the budget, and never waits (#1897, The engine gate's resend).
- **A route is a matrix slot**: `ENVELOPES.routes` (16) equals `MATRIX_SLOTS` and the engine's `numEnvRoutes`; routing k's route is `k - 1`.
- **The matrix leaves an owned routing out of its sum** (`docs/notes/lua/matrix.md`): a playing routing from `env<v>` to a fast destination plays only in its engine node, so a hit never reaches the fast channel twice. Everything else about the routing (its depth and on/off params, its scene block entry, its PSET and live files, `uses_source`, `affects`) is the matrix's as for any routing.
- **A step builds no table**: a voice's settings and a route's wanted settings are filled into tables made once (one per voice, one per route); only a send that hands new settings to the budget copies them (the budget keeps what it was handed, and the route's own table is filled again at the next step).
- **A route's fade-starting sends are `CHANGE_INTERVAL` apart** (#1317): a send that changes the route's source, voice or destination starts a fade in the engine; the next such change waits the engine's fade (`ENV.fade_seconds`, its `fastLfoFadeSeconds`, which a unit test compares) and a control block, 0.0213 s. The engine sender keeps each route's last sent source, voice and destination and when one of them last changed (a route's first send starts no fade: its node is new; so does a send `CHANGE_INTERVAL` or more after the route's stop, whose node has ended and whose place the engine forgot, so a stop keeps its time and such a send forgets the route, #1338, while a send sooner moves the releasing node, a fade); the step, and a param edit of the source voice (`mark_routes_of`), leave a route whose change would come sooner unmarked, so it takes none of the step's twelve send slots, and marks it once the interval is over, reading the routing then (the latest wins). A route marked before its hold began (the gate's repair sent it between the mark and the drain) still takes none: its send, finding the change held back or nothing to send, returns `false`, which the round robin counts as no slot (#1898). Every other change (depth, times) is sent at the step it is seen, 48 a second.
- **What a route has is the budget's answer**: the engine has or will have `S.lib.engine_sync.expected_value("env route <k>")`: the settings table last handed on (waiting or delivered), `false` once a stop was handed on, nil before any send. A step marks the route due when its owned settings differ from it, or when it holds settings and the slot is no longer owned; the round robin's send reads the routing again when it runs and hands on nothing when it already matches. So a stop is sent once, a set once per change, and nothing at all while no envelope is routed to a fast destination (a test counts the calls).
- **A hit never sends**: the `voice_hit` hook only records the voice's hit (its time, the level then and its hold), as a hook must (`docs/notes/lua/engine-sync.md`). The engine fires its routes from its own `voiceHit` (`docs/notes/engine/envelopes.md`).
- **An ended envelope stays ended** (#969): with the loop off, a hit whose run is over reads 0 until the next hit, whatever its times are set to after, as `\strataEnvelope`'s done `EnvGen` holds its end (a `setFastEnv` sends no `t_hit`). Every envelope param's action advances the run under its old settings before storing the new value.
- **`shape` is the engine's shape**: `\strataEnvelope`'s segments (attack from the level at the hit to 1, decay to the sustain, the hold, release to 0, each `from + (to - from) × (1 - exp(curve × t / T)) / (1 - exp(curve))`, a line at curve 0), with sustain 0 holding and releasing at level 0, and a loop that starts again from 0 with the same hold. Its times are the node's (#1301): each segment lasts whole control blocks, `engine_time` (its time as the 32-bit float the engine is sent, × 750 blocks a second, rounded down, at least one: a hold or release of no time takes a block), and a loop starts again `ENV.restart_blocks` (1) block after its end, so over 30 s of a 0.205 s loop (156 blocks, 0.208 s) the model's phase is the engine node's, where the exact cycle drifted 3 ms a cycle. `ENV.control_block` (64 frames, `M.CONTROL_BLOCK`) is the engine's `envControlBlockFrames` (a unit test compares them). The rounding is SuperCollider 3.13's (norns'): 3.14.1's `EnvGen` carries each segment's fraction into the next, which can make a cycle a block longer or shorter for some times, so the model follows a 3.14.1 node only where the two agree (the engine check's three loops). A change to the def's shape changes this function in the same change.
- **The six params are scene fields that default to the engine def's values** (`docs/notes/engine/envelopes.md`, `\strataEnvelope`'s arguments): a scene saved before them loads every envelope as 3.7 starts. They are never VOICE rows, faders, a randomize's or a mutation's (`fader = false`, no `voice_rows`, no `randomize`: plan ruling 35).

## Machines

### envelope model
- **State:** per voice, `hits[v]` is nil before the first hit. A hit holds the cycle start, the hit’s hold and the current segment’s start time, start level, target, duration and curve. Reading `value(v)` or editing a parameter advances completed segments to the clock time under the stored settings. Each new segment latches its own settings (#1233). A completed run with the loop off stays ended. Turning the loop on starts an idle envelope, so each voice is in one of four states: `no hit`, `running`, `ended` or `looping`.
- **Invariant:** none: every pair of a hit and the loop flag is legal, and the level is computed from them when read.
- **Test:** `test/unit/envelopes_test.lua`: "envelope model: every cell is decided" and its rows (voice 3 at the defaults, a run of 0.205 s; the state read from the module's `hits` and the stored settings; `looping` entered in its third cycle), "turning loop off finishes the cycle it is in, as the engine does", "a silent raise of a time after the end leaves the level at 0", "an ended envelope whose times were raised starts again when the loop goes on"; and the modulation walk (`test/unit/modulation_walk_test.lua`), whose model fails any level above 0 after an end it saw until the next hit. It takes an end as seen when the level reads 0 after the run, or once the longest run the settings seen since the hit allow is over (each time's longest, at the hit, at every compare since and before the instant recall of the walk's crossed fade, which can raise a time and cut it back before a compare (`observe_envelopes`), as a segment latches one of them, #1233, and a control block for each of the four segments), so a model held above 0 on one voice fails within that run (#1899; "the modulation walk fails an envelope held above zero past the longest run seen since its hit").

Every cell is a row. A silent PSET read is no event of its own here: the `voice_params` hook, the last PSET hook (#951), sets each envelope param the read moved with its action, so the read reaches the model as the rows' `the loop on`, `the loop off` and a changed time do.

| State | Event | Next | Effect |
|---|---|---|---|
| `no hit` | `a hit` | `running` | from 0, with the hit's hold |
| `no hit` | `time passes` | `no hit` | nothing |
| `no hit` | `the loop on` | `looping` | a hit recorded now, from 0, with no hold, as the engine's node starts at once |
| `no hit` | `the loop off` | `no hit` | nothing |
| `no hit` | `a longer decay` | `no hit` | nothing |
| `running` | `a hit` | `running` | a new run from the level it is at, as `EnvGen` does |
| `running` | `time passes` | `ended` | its run's end: the level 0 |
| `running` | `the loop on` | `looping` | the hit runs on, then loops |
| `running` | `the loop off` | `running` | nothing (it was off) |
| `running` | `a longer decay` | `running` | the current decay keeps its duration, then the next decay takes the edit |
| `ended` | `a hit` | `running` | a new run from 0 |
| `ended` | `time passes` | `ended` | the level stays 0 |
| `ended` | `the loop on` | `looping` | a new hit now, from 0, with no hold |
| `ended` | `the loop off` | `ended` | nothing (it was off) |
| `ended` | `a longer decay` | `ended` | the level stays 0 (#969): the action marks the hit `ended` at the settings it ran with before it stores the new value, as the engine's done `EnvGen` holds its end |
| `looping` | `a hit` | `looping` | a new run from the level it is at, looping |
| `looping` | `time passes` | `looping` | each cycle again from 0, with the same hold, a control block after the last one's end (#1301) |
| `looping` | `the loop on` | `looping` | nothing (it was on) |
| `looping` | `the loop off` | `running` | in its first cycle the hit runs on; in a later one the hit moves to the cycle's start (from 0, the same hold), so the cycle finishes as the engine's does |
| `looping` | `a longer decay` | `looping` | the current decay keeps its duration, then the next cycle takes the edit |

### envelope route
- **State:** per route k, the send budget's record under `env route <k>` (`S.lib.engine_sync.expected_value`): nil (never sent), a settings table (the engine has or will have the node so), or `false` (a stop was handed on). The module keeps no record of its own; what the route should carry is `route_want(k)`, a pure read of the routing and its source voice's settings, and `S.lib.envelopes.owns(k)` says whether it is the engine's.
- **Invariant:** none: the record is what was handed on, and the step's compare brings it to the routing.
- **Two facts:** nil and `false` both mean "no node": nil that nothing was ever sent, `false` that a stop was.
- **Test:** `test/unit/envelopes_test.lua`: "envelope route: every cell is decided" and its rows (route 3, from `env2` to voice 5's cutoff at 50 %; each event is a change and two LFO steps; the state read from the budget's record), "a routing from an envelope to a fast destination is the engine's", "turning the routing off, to a Lua destination or to another source stops its route", "with no envelope routed nothing is sent".

Every cell is a row. `route it` makes the routing owned (set and on); `unroute it` turns it off, as a Lua destination, another source, depth 0 or a cleared routing would; `a setting changed` is a param of the source voice, as the depth, the destination or the source voice would be.

| State | Event | Next | Effect |
|---|---|---|---|
| `nil` | `route it` | `settings` | marked due; the round robin's send hands a copy to the budget, whose sender sends `setFastEnv` |
| `nil` | `a step` | `nil` | nothing |
| `nil` | `a setting changed` | `nil` | nothing: no routing owns the route |
| `nil` | `unroute it` | `nil` | nothing: no stop is sent for a route that never had settings |
| `settings` | `route it` | `settings` | nothing: the same settings |
| `settings` | `a step` | `settings` | nothing |
| `settings` | `a setting changed` | `settings` | marked due; `setFastEnv` again (the engine moves the node) |
| `settings` | `unroute it` | `false` | marked due; `stopFastEnv` once |
| `false` | `route it` | `settings` | marked due; `setFastEnv` |
| `false` | `a step` | `false` | nothing |
| `false` | `a setting changed` | `false` | nothing |
| `false` | `unroute it` | `false` | nothing: the stop went once |

## Owns

`lib/envelopes.lua` (`S.lib.envelopes`, 3.7 package 2f, design §7, decision 4), included after `lib/random_sequences.lua` and before `lib/matrix.lua`:
- `M.ENVELOPES` (`S.constants.ENVELOPES`): `routes` 16, `time_min` 0.001, `time_max` 10, `approximate_under` 0.05 s. The module's own names and defaults are its local `ENV` table, among them (#1301) `control_block` (64 frames, the engine's `envControlBlockFrames`, also `M.CONTROL_BLOCK`), `restart_blocks` (1) and `float_bits` (23, the 32-bit float's mantissa a time is rounded to).
- The voice-param record `envelopes` (count 6, `fader = false`, no VOICE rows), per voice: `v<i>_env_attack`, `v<i>_env_decay`, `v<i>_env_release` (control 0.001-10 s, exp; defaults 0.005, 0.2, 0.2; shown `5ms`, `200ms`, `1.5s`, `10s`), `v<i>_env_sustain` (control 0-1, 0), `v<i>_env_curve` (control -8 to 8, -4) and `v<i>_env_loop` (option off, on; off). The five controls crossfade in scenes (`scene_ranges` refuses one outside its range); the loop is discrete, switched at a transition's end. Each action marks the voice's routes; turning the loop on starts an envelope that is not running.
- `shape(settings, elapsed, hold, from)`: pure, `settings` `{attack, decay, sustain, release, curve, loop}`.
- `value(voice)`: `shape` now, from the voice's last hit (0 before any hit, once that hit's run has ended with the loop off until the next hit, and for a voice outside 1..7).
- `owns(k)`: whether matrix routing k is the engine's, the matrix's one answer (`S.lib.matrix.status(k)` is `owned`, #926); the matrix's step reads the status itself, so it calls no `owns`. `source_voice(k)`: the voice whose envelope routing k's source is (`env<v>`), else nil, which `status` reads to tell an envelope's routing from any other.
- The sources `env1`..`env7` (section `envelopes`, names `EN1`..`EN7`, range 0-1, no `row`): `describe` is the attack and decay (`5ms 200ms`), with `~` in front while the envelope reaches a Lua destination through a playing routing and its attack or decay, as shown in whole ms, is under 50 ms (the exp map stores 0.05 as 0.04999..., so an unrounded compare would mark a time shown as `50ms`) (MOD's row says the model is coarse there, as IO marks an engine LFO's model); `fields` lists six rows, `attack`, `decay`, `sustain`, `release`, `curve`, `loop`, each `params:string` and `enc_param_delta(3, id, d)`; the five control rows give the same function as their `fine_enc` (it turns finely under ALT itself), so MOD's ALT hint names `E3:fine` there, and `loop`, an option, has none.
- The `voice_hit` hook `envelopes`, an LFO step hook, and the engine senders of the 16 route keys `env route <k>`.
- Its tests: `test/unit/envelopes_test.lua` (and the matrix's hand-off in `test/unit/matrix_test.lua`). Its user page: `docs/user/modulators.md` (Envelopes).

## The model

The hook keeps, per voice, the last hit: `util.time()`, the level `value` had at that moment (a new hit starts its attack from the level it is at, as `EnvGen` does) and the hold: `info.gate_seconds` when the hit carries it (a gated step's), else the voice's gate length (`S.lib.sequencer.gate_seconds`) while the gate rule holds (3.9: `S.lib.sequencer.gate_wanted(voice) == 1`, a gate voice or a pulse voice with a step while the patterns play, as the engine's hold reads `seqGate`; `docs/notes/lua/sequencer/modes.md`), else 0. A hit is what `docs/notes/lua/engine-sync.md` (One hit) says: a start no retrigger follows, a retrigger (a step, a MIDI note, an action) and a played extra note's start; a chord step is one hit.

The matrix reads `value` through the source (`S.lib.mod_sources.normalized`, unipolar) at each 48 Hz step for a Lua destination: exact for slow envelopes, coarse under about 50 ms (a step is about 21 ms, and the Lua path lags the value it sends). The model and the engine differ where `docs/notes/engine/envelopes.md` (Hits) says: a start its retrigger follows is one hit here and two there, chord notes are hits only there, and a start Lua rolls back fires the engine's routes only.

Each segment takes the engine node's time, whole control blocks of 1/750 s (`engine_time`), and a loop restarts a block after its end, as the node does (#1301; `docs/notes/engine/envelopes.md`, The loop's period). Turning the loop on with no hit, or after an envelope has ended, starts a run from 0 with no hold. A running envelope completes its current cycle and then loops. Turning the loop off lets the current cycle finish. Whole cycles between parameter edits share one set of timings and can be skipped in one calculation. Both the model and the engine routing read the stored loop setting. After a silent PSET read, the `voice_params` hook sets each changed parameter through its action (#875, #951).

## The routes

Each step (the hooks run in registration order: the envelopes' before the matrix's) brings each slot's route to its routing:
- **Owned** (`S.lib.matrix.playing(k)` gives a fast destination id, `S.lib.lfos.fast_destination`, and the source is `env<v>`): the route should carry `{source v, voice, destination, depth / 100, the source voice's attack, decay, sustain, release, curve, loop 0/1}`, sent as `engine.setFastEnv(k - 1, v - 1, voice - 1, destination, depth / 100, attack, decay, sustain, release, curve, loop)`. A new destination or source voice is a set, never a stop and a set: the engine moves the route's node.
- **Not owned** (off, depth 0, cleared, a Lua destination, another source) while the route has settings: `engine.stopFastEnv(k - 1)`.

The engine sender delivers the value it is handed, which the round robin's send works out when it runs: a value that waited in the budget is never older than the routing. A param change of voice v marks every route v fires (at most sixteen); the same step's compare finds them too.

## The engine gate's resend (#1391)

The record `envelope routes` (`S.register_engine_resend`), when the engine gate finds the global bucket's count differing (`docs/notes/lua/engine-gate.md`): every route's want again through its own sender (`setFastEnv`), or `stopFastEnv` for a route that carries nothing (a no-op where no node runs), so a lost stop never leaves a node playing. Each goes through `send_engine_value` (as the matrix's resend does) outside `deferrable`, so it goes at once, counted by the budget, and never waits; a value of the route still waiting in the budget, older than the repair's, is dropped and never lands after it, and `expected_value` is what the repair sent (#1897). A route the spacing holds back is left to its reconcile, which sends it once the interval is over.
