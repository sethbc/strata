## Must not break

- **The delay has one engine sender** (`lib/engine_sync.lua`, the `send_delay_to_engine` local; `S.engine_senders` of `delay_time`, `delay_feedback`, `delay_mix` and this module's three params): `engine.setDelay(S.lib.delay_sync.time(), engine_param_value("delay_feedback"), engine_param_value("delay_mix"), engine_param_value("delay_pingpong"))`, then `S.lib.delay_sync.sent(time)`. No other code calls `engine.setDelay`.
- **A synced delay plays its division and nothing else**: while `delay_sync` is on, `M.time()` is the division's beats at `S.lib.params_setup.beat_seconds_now()`, halved until at most `DELAY.max_seconds` (decision 9); `delay_time`, its hand edits, a scene's fade and its LFO and matrix offsets move the stored value and `engine_param_value("delay_time")`, which play again when sync is off. Never a base override for this: any hand edit of the param ends one.
- **`DELAY.max_seconds` equals the engine's limit** on `setDelay`'s time (`\strataDelay`'s `time.clip(0.01, 5.4)`, read by the engine stub; 5.4 s since 3.8, the line a buffer, design §0.2; a test compares them), and `delay_time`'s range ends there.
- **A recall never sends a mix of old and new delay settings**: while a scene applies (`S.scene_recall_in_progress`: an instant recall, a fade's end, morph's discrete entries) the sender only holds the send (`M.hold()`); the module's scene-applied hook (`S.register_scene_applied`, run once as `apply_entries` ends) sends one `setDelay` with every value the scene set, through `send_engine_value`. A recall's and a fade landing's go at once, never deferred (`docs/notes/lua/engine-sync.md`); morph's discrete entries apply inside morph's `deferrable`, so their send waits with the window full, as every morph write does (morph's rule, not a recall's). A fade's steps send `delay_pingpong` and `delay_time` as they move (outside the flag).
- **A tempo move is resent within a step, a small one never**: the step hook (`S.lib.lfos.on_step`) compares `M.time()` with the time last sent (`M.sent`; `delay_time`'s default before any send) and marks the send due when it moved by more than `DELAY.threshold` (0.5%) of itself. The send goes through the round robin and the send budget under the key `"delay sync"` (`S.lib.engine_sync.send_engine_value`), whose engine sender is the delay's. Synced at a tempo that gives no length, it goes under `delay_time`'s own key instead, the key the matrix and the macros mark (`M.time_unheard()` is false there) before the hook runs: a step the modulation also marked sends one `setDelay`, never two with the same value (#770), and a step it did not (no modulation, the step the tempo stops giving a length) still sends the time.
- **A synced delay under modulation sends nothing it would not hear** (#741): `M.time_unheard()` is true while synced at a finite division, after the delay's first send, with the feedback, mix and ping-pong the engine has (`engine_param_value`) equal those `M.sent` noted at that send. It ignores the time last sent: a synced time that moved is the step hook's to resend (above), so a tempo move under modulation sends exactly one `setDelay` a step (#768; before, the matrix saw the time move first and sent a second).
- **The matrix's guard** (#741): while `M.time_unheard()` is true the matrix marks no `delay_time` send due (one line of `update_lua`, `docs/notes/lua/matrix.md`), so an LFO's home or a routing on `delay_time` sends no `setDelay` and takes no slot of the round robin; it still sets the extra offset, and a sum returning to 0 is still sent once.
- **The macros' guard** (#762): an LFO on a macro whose target is `delay_time` is guarded the same way: while it is true the macros mark no `delay_time` send due (`mark_target` in `lib/macros.lua`, `docs/notes/lua/macros.md`), neither for a moved extra nor for one cleared as the LFO reaches the stored value, and the extra offset is still set. So the value delivered for `delay_time` can be stale while synced (the sends it skipped); nothing synced at a finite division plays it, and a tempo that gives no length plays `delay_time` with its offsets as they are now (`M.time()`, #768).
- **A hand edit of the feedback or mix** under a synced, modulated delay sends one `setDelay` with the synced time.
- **Turning sync off sends `delay_time` as modulated now** (`send_param_to_engine("delay_time", params:get("delay_time"))`), never the delivered `engine_param_value("delay_time")`, which a run of skipped sends leaves stale, and records `delay_sync`'s own send as well (`S.lib.engine_sync.record_as_sent`, #987), so after every `setDelay` each delay sender's record (`expected_value` of `delay_time`, `delay_sync`, `delay_division`, `delay_pingpong`) is what the engine holds. Turning it on sends `delay_sync`.
- 3.6's sound by default: `delay_sync` off, `delay_pingpong` 0; the engine's `pingPong` default is 0 and every `setDelay` carries it.
- Scenes store the three: `delay_sync` and `delay_division` switch at a fade's end (`discrete`), `delay_pingpong` crossfades; a scene without them loads with their defaults (`fill_scene`).
- No 3.7 param joins a randomize (ruling 35): FX's delay draw is still time, feedback and mix.

## Machines

### synced delay
- **State:** the mode, `mode()` (a local: `"free"` while `delay_sync` is off, `"division"` while synced at a tempo that gives a length, `"synced, no length"` while synced at one that gives none, an external clock at 0), read from outside as `delay_sync` and `M.playing()` (nil but in the division); with it `held` (`M.held()`, a send held while a scene applies) and the time last sent (`last_sent`, `M.sent`).
- **Invariant:** `delay sync`: `held` only while a scene's apply runs (`S.scene_recall_in_progress`); with sync off, once a send has gone, the time last sent is `M.time()` exactly (every change of an unsynced time sends at once). The two synced modes are not checked: a tempo moves with no event this module sees, and the LFO step catches up within a step, so between the move and the step the two legally differ; the table's rows assert the sends instead.
- **Test:** `test/unit/delay_sync_test.lua`: "synced delay: every cell is decided" and its rows (a MIDI clock at 120 BPM, 0 for the no-length states; `delay_time` 0.6 s, 1/8D; each event then one LFO step; each row's check counts the `setDelay` sends and the time each carries, and a sync toggle's also those it sent before its step), "the delay sync invariant names a held send outside a recall's apply" and "the delay sync invariant names an unsynced time the engine was never sent, and leaves a synced one to the step".

A held state is entered inside a real `apply_entries`, suspended in a coroutine after its `delay_feedback` entry's action held the send. `apply ends` resumes it; `apply fails` resumes it with its entry raising: `apply_entries` puts the flag back and runs the scene-applied hooks before raising the error again, so this module's hook (`"delay sync"`, `S.register_scene_applied`) flushes the held send either way. A recall from a held state is an apply inside the running one, which keeps the outer's flag set (#892), so the send stays held until the outer ends. From an unheld state, `apply ends` and `apply fails` are an apply that sets no delay param (here `reverb_mix`), suspended and ended: `held` stays false, so the hook sends nothing. `tempo back` is the tempo returning from 0 to one with a length; from a free state at another tempo the event first brings it to 0 (a free delay hears neither). The cells that cannot happen, by the code, are not rows: `tempo back` from the division states (`mode()` gives a division only at a tempo that gives a length, so the tempo is not 0); `tempo move` and `tempo to 0` from the no-length states (no length is a tempo of 0, an external clock's, which moves only to one with a length, `tempo back`).

| State | Event | Next | Effect |
|---|---|---|---|
| `free` | `tempo move` | `free` | nothing: unsynced, the tempo plays no part |
| `free` | `modulation of the time` | `free` | one `setDelay` a step, the modulated `delay_time` |
| `free` | `feedback edit` | `free` | one `setDelay`: `delay_time`, the new feedback |
| `free` | `sync toggle` | `division` | one `setDelay` at the toggle, before any step: the division (0.375 s, 1/8D at 120 BPM) |
| `free` | `recall` | `free` | one `setDelay` as the apply ends: `delay_time`, the scene's feedback |
| `free` | `tempo to 0` | `free` | nothing |
| `free` | `tempo back` | `free` | nothing (from 0: the event first brings a free delay there, which it does not hear either) |
| `free` | `apply ends` | `free` | nothing: an apply that set no delay param held no send, and the hook sends none |
| `free` | `apply fails` | `free` | nothing, the same |
| `division` | `tempo move` | `division` | one `setDelay` at the next step: the division at the new tempo |
| `division` | `modulation of the time` | `division` | nothing: `time_unheard()` (#741) |
| `division` | `feedback edit` | `division` | one `setDelay`: the division, the new feedback |
| `division` | `sync toggle` | `free` | one `setDelay` at the toggle: `delay_time` with its offsets now |
| `division` | `recall` | `division` | one `setDelay` as the apply ends: the division, the scene's feedback |
| `division` | `tempo to 0` | `synced, no length` | one `setDelay` at the next step, under `delay_time`'s key: `delay_time` with its offsets (#768) |
| `division` | `apply ends` | `division` | nothing: no send was held |
| `division` | `apply fails` | `division` | nothing |
| `synced, no length` | `modulation of the time` | `synced, no length` | one `setDelay` a step: `delay_time` with its offsets (#770) |
| `synced, no length` | `feedback edit` | `synced, no length` | one `setDelay`: `delay_time` with its offsets, the new feedback |
| `synced, no length` | `sync toggle` | `free` | one `setDelay` at the toggle: `delay_time` with its offsets |
| `synced, no length` | `recall` | `synced, no length` | one `setDelay` as the apply ends: `delay_time`, the scene's feedback |
| `synced, no length` | `tempo back` | `division` | one `setDelay` at the next step: the division |
| `synced, no length` | `apply ends` | `synced, no length` | nothing: no send was held |
| `synced, no length` | `apply fails` | `synced, no length` | nothing |
| `free, held` | `tempo move` | `free, held` | nothing; the apply's end sends `delay_time` |
| `free, held` | `modulation of the time` | `free, held` | the sends held; the apply's end sends the modulated time |
| `free, held` | `feedback edit` | `free, held` | held; the apply's end sends the edit's feedback |
| `free, held` | `sync toggle` | `division, held` | held; the apply's end sends the division |
| `free, held` | `recall` | `free, held` | an apply inside the running one keeps the send held; the outer's end sends the inner scene's feedback |
| `free, held` | `tempo to 0` | `free, held` | nothing; the apply's end sends `delay_time` |
| `free, held` | `tempo back` | `free, held` | nothing; the apply's end sends `delay_time` |
| `free, held` | `apply ends` | `free` | the hook sends one `setDelay`, every value the scene set |
| `free, held` | `apply fails` | `free` | the same: the hooks run before the error is raised again |
| `division, held` | `tempo move` | `division, held` | the step's resend held; the apply's end sends the new division time |
| `division, held` | `modulation of the time` | `division, held` | nothing; the apply's end sends the division |
| `division, held` | `feedback edit` | `division, held` | held; the apply's end sends the edit's feedback |
| `division, held` | `sync toggle` | `free, held` | held; the apply's end sends `delay_time` |
| `division, held` | `recall` | `division, held` | held (an inner apply); the outer's end sends the inner scene's feedback |
| `division, held` | `tempo to 0` | `synced, no length, held` | the step's send held; the apply's end sends `delay_time` |
| `division, held` | `apply ends` | `division` | one `setDelay`: the division, the scene's values |
| `division, held` | `apply fails` | `division` | the same |
| `synced, no length, held` | `modulation of the time` | `synced, no length, held` | held; the apply's end sends the modulated time |
| `synced, no length, held` | `feedback edit` | `synced, no length, held` | held; the apply's end sends the edit's feedback |
| `synced, no length, held` | `sync toggle` | `free, held` | held; the apply's end sends `delay_time` |
| `synced, no length, held` | `recall` | `synced, no length, held` | held (an inner apply); the outer's end sends the inner scene's feedback |
| `synced, no length, held` | `tempo back` | `division, held` | the step's resend held; the apply's end sends the division |
| `synced, no length, held` | `apply ends` | `synced, no length` | one `setDelay`: `delay_time`, the scene's values |
| `synced, no length, held` | `apply fails` | `synced, no length` | the same |

## Owns

`lib/delay_sync.lua` (`S.lib.delay_sync`, 3.7 design §6, package 1d), included after `lib/voice_mix.lua` and before `lib/fx_hold.lua` and `lib/shimmer.lua`, so in the fx group its three params follow `lib/voice_mix.lua`'s bypasses and `delay_to_reverb` and come before the FX hold's and shimmer's:
- `M.DELAY = {max_seconds = 5.4, default_division = 7, threshold = 0.005}`.
- `M.time()`: the seconds the delay plays (above). Unsynced, `engine_param_value("delay_time")`; synced at a tempo that gives no finite, positive length (an external clock reporting 0), `delay_time` with its offsets as they are now (`S.lib.engine_sync.with_lfo_offsets("delay_time", params:get("delay_time"))`), never the delivered value, which skipped sends leave stale (#768).
- `M.playing()`: `{division = index into S.constants.DIVISIONS, halvings = n}` while synced, else nil. FX's time row, arc ring 3 and the FX grid page's time fader (page 7, on every grid) turn the division while it is not nil.
- `M.label()`: `1/8D`, or while halved the division and what plays: `1 bar>1/2` (the division whose beats equal the halved length) or `1/4D>3.75 s` (seconds when none does); nil while not synced.
- `M.hold()`, `M.held()`, `M.resend()`, `M.sent(time)`: a scene's held send (and whether one is held), the step hook's resend and the time last sent, with the feedback, mix and ping-pong it carried (above). The local `mode()` (3.9, #911) names the mode `M.time()`, `M.time_unheard()` and the step hook read (Machines). `M.time_unheard()`: whether a `delay_time` send would change nothing the engine plays (above).
- The fx record `delay sync` (`S.register_fx_params`, three params after the group's own, the bypasses and `delay_to_reverb`): `delay_sync` (binary toggle, 0), `delay_division` (option, `DIVISIONS.names`, default 7, `1/8D`), `delay_pingpong` (control 0-1, step 0.01, 0). Each action calls `send_param_to_engine`; sync's and the division's also redraw the grids while any grid shows the FX page (`S.lib.grid_core.any_fx_faders()`, not while a scene sets them) and request a redraw (FX's time row, arc ring 3).
- The three scene fields, the step hook and the invariant `delay sync` (Machines).

Elsewhere: the delay's sender and its hold are `lib/engine_sync.lua`'s; the rows are FX's (`docs/notes/lua/pages/fx.md`), ring 3 `lib/arc/fx.lua`'s (`docs/notes/lua/arc-pages.md`), the FX grid page's time fader `S.lib.grid_faders.fx_fader_id("delay_time")` (`docs/notes/lua/grid/pages/fx.md`); `\strataDelay` and its ping-pong are the effects area's (`docs/notes/engine/effects.md`).

## Tests

`test/unit/delay_sync_test.lua`: the four values with sync off; the division at 120 and 90 BPM; halving at 30, 20, 10, 5 and 3 BPM, not at 60, and at the boundary not at 44.5 BPM and once at 44.4 (the labels); a tempo change sent at the next step and a move under 0.5% not at all; a synced delay ignoring `delay_time` and an offset on it; a `delay_sync` set off the grid repainting a pane on the FX grid page at once, on and off, on every arrangement (#1963); the scene fields (fade, defaults, ranges); a recall's one `setDelay` at once with the scene's values (an instant recall changing only the feedback or mix, a fade's landing, a morph crossing carrying only `delay_sync`); `DELAY.max_seconds` against the stub's limit; #741's synced delay under a 5 Hz LFO's home or a routing on `delay_time` (no `setDelay` in 48 steps, all 12 probe keys run every step), on an external clock wavering under 0.5%, a feedback edit under it (one `setDelay`, 0.375 and 0.5), the feedback's, mix's or ping-pong's engine value changed without a send (`record_as_sent`; `time_unheard()` false until a `setDelay` carries it, then the next step sends one, #1985), sync off (the modulated time at once, never the delivered one, which the LFO's unsynced steps before the sync leave stale, #1961) and a tempo move under it (resent within a step, one `setDelay` a step through a tempo ramp, #768); #987's sync off, by hand and by a recall (one `setDelay` at `delay_time`, and every delay sender's `expected_value` what that send carried, `delay_sync` 0); #762's synced delay under a 5 Hz LFO homed on a macro whose rows target `delay_time` and `reverb_mix`, the macro at 0 and at 0.5 (no `setDelay` in 48 steps while `reverb_mix` moves and is sent), a feedback edit under it (one `setDelay`, 0.375 and 0.5), sync off (the modulated time at once) and, unsynced, one `setDelay` a step; #768's probe (the macro's LFO off while synced, then a tempo of 0: the param's time with its offsets, not the stale delivered one); #770's probe (synced under LFO 1 homed on `delay_time`, and under a macro's LFO on it, eight steps of a MIDI clock at tempo 0: at most one `setDelay` a step, the last carrying the param's time with its offset; back at 120 BPM one send of the division) and an unmodulated synced delay going to tempo 0 and back to 120 (one send at each change, `delay_time` then the division); the table `synced delay` and the invariant's two tests (Machines). The tests that set an external clock's tempo put it back through `restoring_tempo`, which a failed assertion cannot skip. The FX rows in `pages_fx_test.lua`, ring 3 in `arc_pages_test.lua`, the time fader (the division while synced, and a division set elsewhere moving it) in `grid_pages_fx_test.lua`.
