## Must not break

- Each `lib/arc/<page>.lua` sets only the arc fields (`arc_delta`, `arc_redraw`, `arc_alt_delta`, `arc_alt_redraw`) on `S.registry.pages[UI_PAGES.index.<PAGE>]`, never another field of the record (the page file owns those, `arc_button` included; tests check both). Avoid page field names (`key`, `name`, `enter`, ...) as keys in a ring file's own tables: the ownership tests read every `<field> =` in the file. A second test watches the includes as the script loads: each page file sets no arc field, and each arc file sets only arc fields, only on its own page's record (which exists before it loads), and removes none (`test/unit/ui_pages_test.lua`).
- Every ring is drawn through `arc_ring_fill` or `arc_ring_fill_bipolar`. A ring showing a param draws from `param_fraction(id)` (`arc_ring_fill_param` picks the bipolar fill for a range through 0), so a changed param range moves the ring (a test swaps the controlspec to check). A ring showing a cursor or a step level draws exactly these fractions:
  - SEQ ring 1: `(S.cursors.seq_step - 1) / (PATTERN_LENGTH - 1)` (these position rings and SCENES ring 1 draw through `arc_ring_fill_position`: the first position, fraction 0, lights LED 1 at the ring's level instead of nothing, #510);
  - SEQ ring 2: `S.patterns[S.selected_voice][step] / MAX_STEP_LEVEL`;
  - SEQ ring 4: `(S.selected_voice - 1) / (NUM_VOICES - 1)`;
  - SCENES ring 1: `(S.cursors.scene - 1) / (NUM_SCENES + #SCENES_FIELDS - 1)`.
  - A ring showing an option or number param that spans no 0 (VOICE's option, number and type rows, SEQ ring 3's tempo, LFO ring 4's clocked division, SCENES ring 4 and MOD's ALT ring 4, `morph_b`) is a position ring too: `arc_ring_fill_param` fills it through `arc_ring_fill_position`, so its first value lights LED 1 (#1952). A test pins each (`a whole-step position ring at its first position lights at least one LED`).
- Every continuous ring sweeps its control param's whole range in `UI_PAGES.ARC_TICKS_PER_SWEEP` (1024) ticks through `arc_sweep_param`. Never give a ring its own scale. The only exceptions step whole values through `arc_whole_steps(key, delta, ticks)` and then `delta_with_detent(id, steps)` (or move a cursor):
  - LFO: depth 10 ticks per percent, clocked division 20 ticks per division (`"lfo:<ring>"`);
  - VOICE: option and number rows 20 ticks per step (`"voice:<ring>"`; the type row, 3.8, steps its pending choice, `S.lib.types.turn`, never the param, which the settle applies); a binary row (a registered param, kind `"binary"`) steps the same way as a two-value option, set with `set_binary_param` (a step up on, a step down off; it is `params:set` plus the MIDI-map feedback norns' `params:delta` sends, #519), and its ring is drawn with `arc_ring_fill` from its value (dark off, whole ring on);
  - SEQ: 10 ticks per step, 10 per level, 10 per BPM, 20 per voice (`"seq:<ring>"`);
  - SEQ's step editor: ring 4 `prob` `ARC_TICKS_PER_SWEEP / SEQ.max_prob` (10.24) ticks per percent (`"seq_editor:4"`), and with ALT every ring 20 ticks per step (`"seq_editor:alt:<ring>"`); its rings 1-3 are locks, not params, so they move through `S.lib.pages_seq.turn_step` with `delta / ARC_TICKS_PER_SWEEP` of the lock's param's range (the full-turn sweep, from the param's controlspec), never `arc_sweep_param`;
  - SCENES: ring 1 10 ticks per stop (`"scenes:1"`), ring 4 20 ticks per scene (`"scenes:4"`, `morph_b`);
  - MOD: 20 ticks a step: ALT ring 4 `morph_b` (`"mod:morph_b"`), the routing view's source, destination and routing (`"mod:source"`, `"mod:dest"`, `"mod:routing"`), the target view's row (`"mod:target_row"`) and 3.7's settings view's row and value (`"mod:settings_row"`, `"mod:setting"`, the value's carry also forgotten when the row changes).
- MOD's target view rings 1-2 are the cursor row's min and max, not params: each is 0-1 in `ARC_TICKS_PER_SWEEP` ticks (a full turn) and is drawn with `arc_ring_fill` from the fraction itself (the "cursor or value" rule below gains this case).
- Carried ticks belong to what they were turned on: LFO ring 4's are forgotten when the selected LFO or its mode changes (`forget_arc_lfo_period_ticks()`), the depth rings' when the LFO page's window moves, a VOICE ring's when the ring's row is another param, SEQ ring 2's when the cursor's voice or step changes, the step editor's when its voice or step changes (and every carry when it opens or closes, `lib/pages/seq.lua`), MOD's when the view (each opening of one), the cursor's section, the shown bank, the macro or the routing changes (`S.lib.pages_mod.carry_context`: each carry remembers the context it was turned in and is forgotten before it counts in another; the routing ring's context leaves out the routing it steps). They never step another param, LFO, step or routing. VOICE's, SEQ ring 2's, the step editor's and MOD's rings pass what they step as `arc_whole_steps`' `context` (`docs/notes/lua/arc-core.md`, #933), which forgets a carry turned in another; no ring file keeps a record of a carry's context.
- The step editor's rings (`lib/arc/seq.lua`) are set on its modal owner (`S.lib.pages_seq.step_editor_owner`'s `arc_delta` and `arc_redraw`), never on SEQ's record: `lib/arc/core.lua` sends a pushed owner the turns and the redraw, so the page's rings are not reached while it is open. They edit only through `S.lib.pages_seq.turn_step`, the edit view's own E3 path, so the rings and the encoder agree on `off` and the ranges.
- MOD's rings read and move the page's state only through `S.lib.pages_mod` (`view`, `section`, `cursor_routing`, `routing`, `macro`, `target_row`, `target_bounds`, `nudge_bound`, `move_target_row`, `move_routing`, `step_source`, `step_dest`, `source_position`, `dest_position`, `routing_plays`, `carry_context`, and 3.7's `settings_row`, `settings_count`, `move_settings_row`, `turn_setting`), never `S.mod_page` itself; a routing's source and destination change only through the page's `step_source` and `step_dest` (`S.lib.matrix.edit_routing`).
- VOICE's rings read the cursor only from `S.lib.ui_cursors.sync("voice")` (the cursor module's re-anchoring, which returns `rows, cursor`), in `arc_delta` and `arc_redraw` alike, never `S.cursors.voice` raw (after a source switch the raw cursor can sit past the last row or on a section label) and never through the VOICE page module (a test checks). Tests place the cursor with `S.lib.pages_voice.place_cursor(index)`, the page's name for `S.lib.ui_cursors.place("voice", index)`.
- Rings past the VOICE group's last row and MAIN's ALT pan ring for Sub are dark (no segment, no LED) and ignore turns.
- SCENES ring 1 moves the cursor only through `S.lib.pages_scenes.move_cursor(slot)`, the page's own move (E2 uses it too), which disarms a pending overwrite confirmation and clears its prompt. The ring never touches `S.scenes_page` itself.

## Owns

- `lib/arc/main.lua`, `lib/arc/voice.lua`, `lib/arc/seq.lua`, `lib/arc/fx.lua`, `lib/arc/lfo.lua`, `lib/arc/mod.lua`, `lib/arc/buffer.lua`, `lib/arc/scenes.lua`, `lib/arc/io.lua` (`S.lib.arc_main`, ...): each page's rings. `strata.lua` includes them after every page file. SETUP has no arc file (no ring fields on its record).
- `ARC_MAIN_ALT_KEYS` and `ARC_MAIN_LEVELS` (`lib/arc/main.lua`), `ARC_VOICE` (`lib/arc/voice.lua`), `ARC_SEQ` (`lib/arc/seq.lua`), `ARC_FX_RINGS` and `ARC_FX_ALT_RINGS` (`lib/arc/fx.lua`), `ARC_LFO` (`lib/arc/lfo.lua`), `ARC_MOD` (`lib/arc/mod.lua`), `ARC_BUFFER_RINGS` (`lib/arc/buffer.lua`), `ARC_SCENES` (`lib/arc/scenes.lua`), `ARC_IO_RINGS` (`lib/arc/io.lua`).
- Unit tests: `test/unit/arc_pages_test.lua`. The dispatch, fills, carried ticks and button are `lib/arc/core.lua`'s (`docs/notes/lua/arc-core.md`).

## Rings per page

MAIN (`arc_main_delta`/`arc_main_redraw`, with ALT `arc_main_alt_delta`/`arc_main_alt_redraw`):
- Ring 1: master density.
- Ring 2: the selected voice's main parameter (`main_param_id`; `buf_pos` for a buffer-sourced voice, `grain_size` for an input-sourced one).
- Ring 3: the selected voice's grain size; grain pitch for an input-sourced voice (neither `voice_uses_synth` nor `voice_uses_buffer`), whose ring 2 already is grain size. This is MAIN's third field for that voice.
- Ring 4: the selected voice's grain density.
- ALT (`ARC_MAIN_ALT_KEYS`): grain pitch, grain spread, level (`amp`), pan. Sub has no pan (`S.lib.voices.is_synth_key(i, "pan")` is false): its ring 4 is dark and ignores turns.
- Every ring, plain and ALT, sweeps through `arc_sweep_param` and draws through `arc_ring_fill_param` (pan bipolar).
- The button is MAIN's `arc_button` (`start_stop_selected_voice`, set by `lib/pages/main.lua`: K3, start or stop the selected voice).

VOICE (`arc_voice_delta`/`arc_voice_redraw`):
- `voice_page_group(voice_page_rows(S.selected_voice), S.cursors.voice)` gives up to four row indices; ring n edits the n-th. Control rows sweep (`arc_sweep_param`), option and number rows (grain mode and cloud, the mod sources, the source) step one whole value per `ARC_VOICE.ticks_per_step` (20) ticks, under `"voice:<n>"`, with the row's param id as the carry's context, so ring n's ticks are forgotten when its row is another param (the cursor's group or the selected voice changed; ring 3 is the grain mode in one group and the grain cloud in the next).
- Drawn through `arc_ring_fill_param`: the cursor row's ring at 15, the others at 12; rings past the group's rows dark. An option, number or type row at its first value lights LED 1 (a position, #1952), so only a ring past the rows is dark. While the voice has a pending type choice (`S.lib.types.pending(S.selected_voice)`), the type row's ring is drawn at that choice's place, `arc_ring_fill_position` at `param_value_fraction("v<i>_type", pending)`, at `ARC_VOICE.pending_level` (4), as the screen dims the pending name; once the settle applies it, at the applied type again (#1953). A binary row's ring is `arc_ring_fill(port, n, value, level)`: a binary param has no range for `param_fraction`.
- Registered rows (`S.registry.voice_params`, `docs/notes/lua/ui/field-list-and-cursors.md`) reach the rings through `voice_page_rows`, with nothing to add here.

SEQ (`arc_seq_delta`/`arc_seq_redraw`, `ARC_SEQ`), in the pattern view and the edit view alike (the edit view's step is the cursor's):
- Ring 1: the step cursor, `S.lib.ui_cursors.move("seq_step", steps)` (clamped at 1 and `PATTERN_LENGTH`).
- Ring 2: the cursor step's level on the selected voice's pattern (`S.patterns[v][step]`, clamped to 0..`MAX_STEP_LEVEL`), written directly as the SEQ page's E3 does, then `grid_redraw()`. The carry is forgotten when the target `"<voice>:<step>"` changes.
- Ring 3: `tempo` (a number param), `delta_with_detent("tempo", steps)`.
- Ring 4: the voice row, `S.lib.ui_keys.select_voice_by(steps)` (as ALT+E2 on SEQ and E2 on MAIN: the voice list and an omni pitchbend follow).
- Rings 1-2 at 15, rings 3-4 at 12. Ring 1 at step 1, ring 2 at level 0 and ring 4 at voice 1 light nothing (fraction 0).

SEQ's step editor (`editor_delta`/`editor_redraw`, `ARC_SEQ.editor_rings`, `ARC_SEQ.editor_alt_rings`; design 8.7), on the editor's voice and step (`S.lib.pages_seq.step_editor()`), over any page:
- Rings 1-3: the step's locks `pos`, `pitch` and `size`, each `turn_step(voice, step, key, nil, {raw = delta / ARC_TICKS_PER_SWEEP})`: a full turn sweeps the lock's param's range (`v<i>_buf_pos`, `v<i>_grain_pitch`, `v<i>_grain_size`, following its controlspec); from `off` at the param's stored value, past the range's start `off` again. Ticks finer than size's 0.01 step add up (the lock keeps its raw place, `docs/notes/lua/pages/seq.md`).
- Ring 4: `prob`, whole percents (10.24 ticks each, a full turn for 0-100), from 100 % (`off`); 100 % is stored as nil.
- With ALT (read at each turn; the owner has no ALT fields): ring 1 `ratchet` (1-4), ring 2 `note` (the note under the editor's cursor, `S.lib.pages_seq.editor_note_index()`: the first off the note rows and on `add note`; `turn_step(..., {index = k})`, from `off` at 0, below -14 that note removed; its ticks carried under `"seq_editor:alt:2"` for `"<voice>:<step>:<index>"`, so a cursor move forgets them), ring 3 `bookmark` (1..`NUM_BOOKMARKS`; dark and ignored while the voice has no set bookmark, `has_bookmarks`), ring 4 the step's `level`, 20 ticks a step (`ARC_SEQ.editor_ticks`).
- Drawn: a set lock through `arc_ring_fill` at `param_value_fraction(param, value)`, an off one at the param's `param_fraction` (where a turn starts); prob, ratchet, note, bookmark and level through `arc_ring_fill_position` at their place in their range (prob 0-100, ratchet 1-4, note -14..14, bookmark 1..4, level 0-15), off ones at their start (100 %, one hit, note 0, bookmark 1). Set or level rings at 15 (`ARC_SEQ.editor_set_level`), off ones at 4 (`ARC_SEQ.editor_off_level`).
- The button does nothing while the editor is open (its owner has no `arc_key`).

FX (`arc_fx_delta`/`arc_fx_redraw`, with ALT `arc_fx_alt_delta`/`arc_fx_alt_redraw`; `ARC_FX_RINGS`, `{param_id, synced?}` per ring; `ARC_FX` holds the level and the steps' ticks):
- ring 1 `filter_freq`, ring 2 `filter_res`, ring 3 `delay_time`, ring 4 `delay_mix`;
- each drawn at level 12 to `param_fraction(param_id)` of a turn, so the exp params (filter freq, delay time) follow their controlspec warp.
- 3.7: while the delay plays a division (`S.lib.delay_sync.playing()`), ring 3 steps `delay_division` (its `synced`) one division per 20 ticks (`ARC_FX.ticks_per_step`) through `arc_whole_steps("fx:3", ...)` and `delay_with_detent`, drawn through `arc_ring_fill_position` at the division's place among the twelve; `delay_time` is left alone. A turn while unsynced forgets the carry.
- 3.8, with ALT (`arc_alt_delta`/`arc_alt_redraw`, `ARC_FX_ALT_RINGS`, design §7.6): ring 1 `delay_feedback`, ring 2 `reverb_mix` (the reverb's level), ring 3 `shimmer_delay`, ring 4 `shimmer_reverb`, each a control param swept through `arc_sweep_param` and drawn at level 12 (`ARC_FX.level`) through `arc_ring_fill` to `param_fraction(param_id)`. No ALT ring is synced or carries ticks.

IO (`ARC_IO_RINGS`, `{param_id}` per ring; 3.6):
- ring 1 `tapeloop_level`, ring 2 `tapeloop_rate`, ring 3 `tapeloop_feedback`, ring 4 `tapeloop_wear`, through `arc_sweep_param`;
- each drawn through `arc_ring_fill_param` at level 12. Tape speed fills clockwise for forward and counterclockwise for reverse. At zero only LED 1 lights, at level 3. The tape's senders ignore a ring turn while the tape is off (the param still moves).

LFO:
- Rings 1-3 (`ARC_LFO.depth_rings`): the depths (`strata_lfo<n>_depth`) of the LFO page's window of three, `S.lib.lfos.window(S.selected_lfo)` + ring - 1 (LFOs 1-3 with LFO 1 or 2 selected, 4-6 with 5 or 6), in whole percents. `arc_whole_steps("lfo:<ring>", ...)` accumulates `ARC_LFO.ticks_per_percent` = 10 ticks per percent per ring, keeping the remainder, so the one-percent control never holds a fraction.
- Ring 4 (`ARC_LFO.rate_ring`): the rate of `S.selected_lfo` (`rate_param_id`):
  - free mode: `strata_lfo<n>_rate` through `arc_sweep_param`;
  - clocked mode: `strata_lfo<n>_division`, one option per `ARC_LFO.ticks_per_rate` = 20 ticks.
  - Drawn through `arc_ring_fill_param` at `ARC_LFO.levels.rate`: the free rate from 0, the clocked division as a position (the first division lights LED 1, #1952).
- Ring 4's carried remainder (`S.arc_ticks["lfo:4"]`) belongs to one LFO's division.
  - The page's `select_lfo` (`forget_arc_ticks("lfo:4")`) clears it when `S.selected_lfo` changes, and `forget_arc_lfo_period_ticks()` when the selected LFO's `strata_lfo<n>_mode` changes (the mode action, `lib/lfos.lua`), so it never steps another LFO or mode.
  - The depth rings keep theirs while the window stays; a selection that moves the window forgets `lfo:1`-`lfo:3` (as a page change forgets every carry).

BUFFER (`ARC_BUFFER_RINGS` and `ARC_BUFFER_ALT_RINGS`, `{voice_key | param_id}` per ring, drawn with `arc_ring_fill_param`, so `buf_scan` is bipolar):
- plain: ring 1 `v<selected>_buf_pos` (every tick calls `S.lib.positions.scrub_turned(voice)`, which starts the friction glide), 2 `v<selected>_loop_start`, 3 `v<selected>_loop_length`, 4 `v<selected>_buf_scan`;
- ALT: ring 1 as plain, 2 `v<selected>_buf_rate`, 3 `scrub_friction`, 4 `record_feedback`;
- the first ALT ring 1 tick calls `hold_scan(voice, true, "arc")` on the selected voice and remembers it (`held_voice`); if the selected voice changes while ALT is held, or the arc is no longer one of the voice's holders (`S.lib.positions.holds_scan(voice, "arc")` false: a voice sync, its restart, emptied the holders, #238; the arc rejoins even while a grid holds the voice, so the hold survives that grid's release), the next ALT ring 1 tick lets go of the old hold (`hold_scan(held_voice, false, "arc")`, nothing when the arc no longer holds it) and holds the selected voice; the `S.register_alt_release` hook releases whichever is held, never the then-selected one. The arc is one holder among the grids' (`docs/notes/lua/positions.md`, States), so its release never ends a grid's hold. ALT+K2 and ALT+K3 never hold;
- rings adjust the voice's params whatever its source, drawn at 15 for a buffer-sourced voice, 4 otherwise; ALT ring 4 (a global param) always 12; ALT ring 1 at `ARC_BUFFER_LEVELS.held` (8) while the selected voice's scan is held, whoever holds it (`S.lib.positions.scan_held`, as the grid's HD key shows it, #934; the hold's change asks for a redraw, so a grid's HD press shows on the ring). Record duration and level are on the screen only. The friction ring (ALT ring 3, a global param) follows the voice's level (15 or 4) by design (3.3 design §11); only ALT ring 4 is always 12.
- The slice editor's rings (3.7, `ARC_SLICE_EDITOR`): `lib/arc/buffer.lua` sets `arc_delta` and `arc_redraw` on the editor's owner (`S.lib.ui_slice_editor.owner`), as `lib/arc/seq.lua` does for the step editor, so they replace BUFFER's rings, ALT included, while it is open. Ring 1 picks a marker, `marker_ticks` (20) ticks a step under `"slice_editor:1"` (`pick_marker`); ring 2 nudges it one nudge a tick (`nudge(delta, S.alt_held)`: 1 ms, with ALT 0.1 ms); ring 3 turns the amount (`turn_row("amount", steps)`, the count 2-64 or the sensitivity 0-100 in a turn, `"slice_editor:3"`); ring 4 the tempo (`turn_row("tempo", steps)`, 20-300 in a turn in 0.1 steps, `"slice_editor:4"`). They are not params, so they step through `arc_whole_steps` and the editor's functions, never `arc_sweep_param`. Drawn at 15 from `ring_fractions()`: ring 1 `(marker - 1) / (markers - 1)` through `arc_ring_fill_position`, ring 2 the marker's frame over the slot's, ring 3 the amount in its range, ring 4 the tempo in 20-300 (dark with no tempo), each through `arc_ring_fill`. The editor's open forgets every carry.

BUFFER's ALT scan hold (`held_voice` in `lib/arc/buffer.lua`, with positions' holder `"arc"`; its invariant is positions' `scan holds`, `docs/notes/lua/positions.md`). ALT ring 1 shows it at its held level (8, #934), as the grid's HD key and the BUFFER page do, and it ends at ALT's release whatever page shows:

| Event | Effect |
|---|---|
| The first ALT ring 1 turn | the hold is joined for the selected voice (`held_voice`) |
| The selected voice changes while ALT is held | the next ALT ring 1 turn lets go of the old voice's hold and joins the selected one's |
| A voice sync drops the holders (the voice restarted, #238) | the next ALT ring 1 turn joins again (`holds_scan(voice, "arc")` is false), even while a grid holds the voice |
| ALT released (also when the held keys are forgotten) | the `S.register_alt_release` hook lets go of `held_voice`'s hold, never the then-selected voice's |

SCENES (`arc_scenes_delta`/`arc_scenes_redraw`, `ARC_SCENES`):
- Ring 1: the scene cursor over E2's 23 stops (slots 1..`NUM_SCENES`, 1-16 in both banks, then the seven `SCENES_FIELDS`), `S.lib.pages_scenes.move_cursor(S.cursors.scene + steps)`, `ARC_SCENES.ticks_per_stop` (10) ticks a stop under `"scenes:1"`, so a turn from slot 8 to 9 shows bank 2. `move_cursor` disarms the overwrite confirmation and clears its prompt, as E2 does (`docs/notes/lua/pages/scenes.md`).
- Ring 2: `scene_transition_time` through `arc_sweep_param`.
- The button is the page's `arc_button` (`lib/pages/scenes.lua`): an instant recall of the cursor's slot through `S.lib.quantize.schedule("scene", ...)`, as K3.
- Ring 3 (3.4, design §9.4): `morph` through `arc_sweep_param`. Ring 4: `morph_b`, `ARC_SCENES.ticks_per_scene` (20) ticks a scene under `"scenes:4"`, `delta_with_detent("morph_b", steps, {source = "arc"})`. Both drawn through `arc_ring_fill_param`.
- Every ring at 12; ring 1 at slot 1 lights LED 1.

MOD (`arc_mod_delta`/`arc_mod_redraw`, with ALT `arc_mod_alt_delta`/`arc_mod_alt_redraw`, `ARC_MOD`; 3.4, design §10 and §10.2):
- The list view: rings 1-4 the shown bank's four macros (`S.lib.macros.bank_macros(S.lib.macros.bank())`: `macro_1`-`macro_4` on bank 1, `macro_13`-`macro_16` on bank 4) through `arc_sweep_param`; with the cursor on a routing, the depths of the four routings around it (R1-R4, R5-R8, R9-R12, R13-R16, `matrix_<k>_depth`), bipolar through `arc_ring_fill_param`. A bank change from any surface (E3 or K3 on the bank row, ALT+E2, the button, a grid's bank keys) moves the rings at once.
- With ALT in the list view: ring 1 `morph`, ring 2 `scatter_depth`, ring 3 `scatter_rate` (each `arc_sweep_param`), ring 4 `morph_b` in whole steps (`"mod:morph_b"`, `delta_with_detent("morph_b", steps, {source = "arc"})`). The views keep their own rings with ALT.
- The target view: ring 1 the cursor row's min, ring 2 its max (`S.lib.pages_mod.nudge_bound`, delta / `ARC_TICKS_PER_SWEEP`; an empty row takes none), drawn with `arc_ring_fill` from the fraction; ring 3 the macro (`macro_<m>`, swept); ring 4 the row, `(row - 1) / (MACRO_TARGETS - 1)` through `arc_ring_fill_position`.
- The routing view: ring 1 the depth (swept, bipolar); ring 2 the source and ring 3 the destination, stepped through `S.lib.pages_mod.step_source`/`step_dest` along `S.lib.mod_sources.registered()` (every source, the sixteen macros whatever bank shows: ruling 77) and `S.lib.matrix.destination_ids()` (none first) and drawn from their positions there; ring 4 the routing, `(k - 1) / (MATRIX_SLOTS - 1)`, through `S.lib.pages_mod.move_routing`, which cancels learn armed for the routing it leaves. Rings 2-4 through `arc_ring_fill_position`.
- The settings view (3.7, design §0.4, plan ruling 14): ring 1 the row (`move_settings_row`, whole steps), drawn as `(row - 1) / (rows - 1)` through `arc_ring_fill_position`; ring 2 the row's value in whole steps (`turn_setting`: the field's `enc`, its `fine_enc` with ALT), drawn dark (a field has no range); rings 3 and 4 dark and inert. With ALT the view keeps these rings.
- The button is the page's `arc_button` (`lib/pages/mod.lua`): the routing's on/off in the matrix section and the routing view, the next bank on a macro or bank row (4 wraps to 1), the recorder's press on a gesture row, scatter on/off elsewhere.

SETUP: no rings.

## LED feedback

- MAIN brightness shows the voice state (`ARC_MAIN_LEVELS`):
  - ring 1 (density): 15 always;
  - ring 2 (the main param): 15 active, 4 stopped;
  - rings 3-4 and every ALT ring: 12 active, 3 stopped.
- Each level table is a named constant of its file (`ARC_MAIN_LEVELS`, `ARC_VOICE`, `ARC_SEQ.levels`, `ARC_SCENES.level`, `ARC_FX_LEVEL`, `ARC_LFO.levels`, `ARC_BUFFER_LEVELS`, `ARC_MOD.levels`), and `test/unit/arc_pages_test.lua` (`ring brightness: ...`) pins every state below (MOD's list, ALT, matrix with an off and an incomplete routing, routing view and target view) through `device.segments[ring].level` (#439), plus the menu-close redraw of `reconcile()`.
- VOICE: the cursor row's ring 15, the others 12, the type row's at 4 while its choice is pending. SEQ: rings 1-2 at 15, 3-4 at 12; its step editor's set attributes and the level at 15, the off ones at 4. SCENES at 12.
- FX rings at 12. BUFFER rings at 15 (buffer source) or 4, ALT ring 4 at 12, ALT ring 1 at 8 while the scan is held. LFO depth rings at 15 (running) or 4, ring 4 at 12.
- MOD rings at 12 (`ARC_MOD.levels.ring`), a routing's depth ring at 4 while the routing does not play (off, at depth 0, incomplete: `S.lib.pages_mod.routing_plays`, the matrix's `status`; `ARC_MOD.levels.dim`).
