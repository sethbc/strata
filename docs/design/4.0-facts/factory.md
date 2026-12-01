# Facts for the 4.0 factory-sets design (main checkout, 2026-11-30)

Paths are relative to the repository unless absolute. "Probe" means
<scratch>/probe.lua,
a standalone Lua program run outside test/run.lua (see Q2). It wrote only under the scratch folder.

## 1. The set folder as the loader reads it

**Where things are.** Set: `norns.state.path .. "factory/<key>/"` (lib/factory.lua:62); index:
`norns.state.path .. "factory/index.data"` (:61); marker `_path.data .. "strata/factory.data"` (:63);
install folder `_path.audio .. "strata/factory/<key>-<version>/"` (:64). On a device that is
/home/we/dust/code/strata/factory/... read, /home/we/dust/audio/strata/factory/<key>-<version>/ written.
Names: the `FACTORY` table, lib/factory.lua:38-56 (`copy_chunk_bytes` 1 MiB, `key_pattern` `^[%w_%-]+$`).

**Version constants** (lib/factory.lua:24-27): `FACTORY_DATA_VERSION = 1`, `FACTORY_FORMAT_FLOOR = 1` (marker),
`FACTORY_INDEX_DATA_VERSION = 1`, `FACTORY_SET_DATA_VERSION = 1` (set.samples.data). Exposed as
`FACTORY.index_version` and `FACTORY.set_version` (:55). Side files carry their own module's versions:
set.scenes.data 10, floor 10 (lib/constants.lua:11,15); set.macros.data 1 (lib/macros.lua:42);
set.matrix.data 2, floor 1 (lib/matrix.lua:51-52); set.gestures.data 1 (lib/gestures.lua:40);
set.sequences.data 1 (lib/random_sequences.lua:43). All data files are the tabutil text that
`S.lib.data_files.encode` writes (lib/data_files.lua:74; parsed, never run).

**Each file:**
- `index.data`: `{version = 1, sets = {{key, name, version}, ...}, first_run = <key> | nil}`. Checked by
  `index_problem` (lib/factory.lua:109-124): wrong version, no `sets` table, an entry that is no
  `{key matching key_pattern, string name, whole version >= 1}`, a key listed twice, or `first_run`
  naming no listed set: the whole index is refused with one line and reads as none (never moved, :128-137).
  Missing = no sets, silently.
- `set.params`: a PSET's line form. Read with `S.lib.data_files.read_text` (:458); unreadable: `load` returns
  `false, "unreadable"`. Parsed by `parse_params(text)` (:93-102) through
  `S.lib.params_setup.pset_line(line)` (lib/params_setup.lua:203-209): a `--` line is none; a line's first
  quoted string followed by `:` is the id (`\"` unquoted), the rest is the raw value; trailing `\r` dropped;
  first line of an id wins. Result `{[id] = raw string}`.
- `set.samples.data`: `{version = 1, files = {[<bare file name>] = <settings record>}}` (:203-215).
  Missing = `{}` (no audio installed). Unusable (wrong version, `files` not a table, a name with `/`, `.`
  or `..`, a record that is no table): `false, "unreadable"`. A record is lib/samples.lua's settings record
  `{tempo, key, normalize, mode, count, sensitivity, edited, markers, frames, rate}` (FIELDS :33, CHECKS
  :58-70: tempo 20-300, key 0-127, mode 1-3 off/equal/transients, count 2-64, sensitivity 0-100, markers
  ascending whole frames from 0, at most 64; frames/rate of the audio when markers were made).
  The audio list comes only from this file: a file in `audio/` it does not name is never copied.
- `audio/`: the files the samples file names, copied byte for byte.
- `set.scenes.data`, `set.macros.data`, `set.matrix.data`, `set.gestures.data`, `set.sequences.data`: each
  exactly its module's PSET side file (`<path_base>.<name>.data`, path_base = `<set folder>set`). There
  is no morph file: morph's hook only stops its clock (lib/morph.lua:842-845); morph's state is params.

**Load order** (`M.load(key)` :448-470, then `run_load` :411-442 in `S.factory_clock`):
0. Before the clock: `"loading"` if a load runs; `"no set"` for a bad key or one the index lacks;
   `"unreadable"` for an unusable samples file or unreadable set.params (one line each).
1. `clock.sleep(0)`; `install` (:279-306): mkdir the install folder; per name in sorted order, a file
   already there with the source's size is kept; a source missing from `audio/` gets one line and its
   slot line is later skipped; else `copy_file` (:221-262: `.part`, 1 MiB chunks with `clock.sleep(0)`
   between full chunks, read/write/flush/close checked, `os.rename`). **A failed copy stops the load**
   (one line, nothing marked). `clock.sleep(0)` after each file.
2. `S.lib.samples.store_file(install_path, record)` per installed file (lib/samples.lua:328-346: checked
   like a samples.data entry; refused = one line, file keeps no settings; stored at start 0).
3. `S.lib.scenes.back_up_live()` (lib/scenes.lua:1559-1576). **False stops the load** (one line,
   flash `set not loaded`).
4. In a pcall: `cancel_scene_transition()`; `apply_params` (:344-379): lines naming a rig param, no param,
   norns' own param (not in `record_param_ids()`), or a never-saved/trigger param are refused (one line each,
   id order); every voice's pending type canceled; then **every sound param in menu order**
   (`record_param_ids()`, lib/params_setup.lua:273) gets its line via `param:set(value)` (actions run) or,
   with no line, `load_default(param)` (lib/params_setup.lua:258-269). `line_value` (:322-336): text = raw;
   file = must be a bare name installed, resolved to the install path (else skipped with a line; a file
   param has no default, so **a slot the set does not name keeps the player's audio**); number = rounded;
   others = tonumber, `inf`/`-inf`; non-number skipped with a line.
5. `read_side_files` (:383-395): inside `S.lib.side_files.read_only`, the PSET hooks named in
   `FACTORY.pset_hooks` = scenes, macros, morph, gestures, sequences, matrix, voice_presets, run in registry
   order as `hook.read(path_base, nil, path_base..".params", false)`, each pcall'd. An unusable side file is
   skipped ("a factory file, never moved: skipped", lib/side_files.lua:34, 237-240) and loads as missing.
   Scenes: `take_scenes`, no PSET mark, autosave (lib/scenes.lua:1606-1613). **No scene is recalled.**
6. `S.lib.scenes.autosave()` always; an error from step 4/5 is re-raised (nothing marked). `finish` (:399-409):
   marker `loaded[key] = version`, `pending` cleared, `header_flash(name)`, redraws.
Not run for a set: the hooks engine_params, voice_params, tuning, buffer_files, seq_chain, scatter,
mutation, fx_hold and the IO hooks (they act only on silent reads or are rig).

**FACTORY.rig** (:44-50): groups `strata_midi, strata_zones, strata_out_midi, strata_crow, strata_out_ii,
strata_out_nb, strata_tape, strata_record, strata_input`; patterns `^midi_ ^mpe_ ^v%d+_out_ ^v%d+_zone
^cc_out%d+_ ^crow_ ^jf_ ^wsyn_ ^txo_ ^tapeloop ^record_source$ ^record_feedback$ ^record_loop$
^record_threshold$ ^record_sync$ ^record_beats$ ^input_follow_gain$ ^tempo$ ^seq_follow_transport$`.
`is_rig(id)` tests only the patterns (:82-88); a test checks every group param matches one
(test/unit/factory_test.lua:109-140). Notes: 194 rig params (docs/notes/lua/factory.md:35).
`record_duration`, `record_level`, `scene_sequencer_enabled`, `mutation_enabled`, `v<i>_solo` are sound.

**first_run** (start step `START_ORDER.factory_first_run`, :495-515): no index: nothing, nothing written.
Marker `pending` naming a listed set: load it again (refused: pending cleared). Marker found (even unusable,
set aside as `factory.data.bak`): no load. No marker, `S.scene_file.start_outcome == "missing"` and
`index.first_run`: write `{pending = key, loaded = {}}`, then `load` (not awaited). Otherwise write
`{loaded = {}}`. So a first run happens once and never for a player with a scenes file.

## 2. Driving a whole Strata session off-device

- **`h.load_strata(options)`** (test/helpers.lua:155-176): `stubs.install{signatures, engine_polls,
  engine_spec, data_dir, quiet = true, module_sources, script_dir}`, then `loadfile(strata.lua)()`, sets
  `norns.script.redraw/refresh`, `init()`, `context.check_param_groups()`. data_dir =
  `h.data_root .. (options.data_subdir or "load<n>") .. "/"`. Returns `context` with `data_dir`,
  `audio_dir` (= data_dir.."audio/"), `script_dir`, `clock`, `polls`, `engine_calls`, `printed`, `params`,
  `audio`, `calls_named`, `take_script_errors`. Options: `script_dir`, `data_subdir`, `source`,
  `module_sources`, `before_load`, `before_init`.
- Folders the stub sets (test/norns_stubs.lua:3534-3556): `_path.data = data_dir`,
  `_path.audio = data_dir.."audio/"`, `norns.state.data = data_dir.."strata/"`, `norns.state.shortname =
  "strata"`, `norns.state.path = script_dir or data_dir.."script/"` (made empty). `include` always reads the
  repo (`script_folder` = the stubs file's folder/.., :3115-3140), independent of `norns.state.path`.
- **`h.data_root`**: made at require time (helpers.lua:34-49) with `os.tmpname()` (/tmp/lua_XXXXXX), or
  `STRATA_TEST_DATA_ROOT` if it is `<dir>/workers/<name>/` and `<dir>/workers/worker.sh` exists. Only
  test/run.lua:288 removes it (`h.remove_tree`).
- **Clocks**: virtual; nothing runs unless stepped: `context.clock.advance()` (one 1 ms tick),
  `advance_until(coro_id)`, `run_for(seconds)` (norns_stubs.lua:2056-2150). `h.finish_startup(context)` =
  `run_for(STARTUP.voice_delay_seconds)` (0.5 s; strata.lua:210, 230-240: voice 1 at once, voice 2 at
  0.5 s). `h.next_frame`, `h.wake(context, name)`. Clock errors are kept until claimed
  (`stubs.take_clock_errors`), script errors likewise (`stubs.take_script_errors`); `h.check_invariants()`.
- **How tests act** (all globals or `S = h.local_value("S")`): params `params:set(id, v)`; voices
  `toggle_voice(i)` (lib/engine_sync.lua:696; voice "active" is no param); scene `capture_scene(n)`
  (lib/scenes.lua:344, captures blocks, globals, voices, locks, `S.patterns`) or `S.lib.scenes.save(n)`
  (:1738, capture + write scenes.data at once); patterns `S.lib.sequencer.set_level(v, step, level)`
  (lib/sequencer.lua:314), `set_step_attr(v, step, key, value)` (:335), `replace_pattern(v, steps)`,
  `replace_whole(v, pattern)`, `toggle_pattern_step(v, s)`; macros `S.lib.macros.set_target(m, k, id, min,
  max)` (lib/macros.lua:535) plus params `macro_<m>`; matrix `S.lib.matrix.set_routing(k, source_key,
  dest_id)` (lib/matrix.lua:685) and depth params `matrix_<k>_depth`; LFOs params `strata_lfo<n>_*` and
  `S.lib.matrix.set_home(n, dest_id)` (:703); random sequences `S.lib.random_sequences.set_value(n, i, v)`
  (lib/random_sequences.lua:131); sample settings `S.lib.samples.set(slot, field, value)`
  (lib/samples.lua:374) and `S.lib.slices.set_markers(slot, markers, edited)` (lib/slices.lua:168).
- **PSET**: `params:write(abs_path, name)` or `params:write(n)` -> `norns.state.data.."strata-NN.pset"`
  (norns lua/core/paramset.lua:498-522; stub follows it). Then `params.action_write` ->
  `run_pset_hooks("write")` (lib/params_setup.lua:328-364) writes **synchronously**
  `<base>.scenes.data`, `.macros.data`, `.matrix.data`, `.gestures.data`, `.sequences.data` (base = path
  without `.pset`). Probe output: strata-01.pset (1280 lines, 26 KB) + those five files.
- **Writes that wait on clocks**: samples.data (0.1 s debounce, lib/samples.lua:26 `save_delay`),
  buffers.data (0.1 s), live macros/matrix/gestures (0.1 s), sequences (0.5 s). PSET side files and
  `scenes.save` do not wait.
- **A standalone program works** (probe, run with `STRATA_TEST_DATA_ROOT=<scratch>/run/workers/probe/`):
  set `arg[0]` to a path inside test/ (helpers.lua:7 derives test_dir from it), prepend
  `<repo>/test/?.lua` to `package.path`, `require("helpers")`, `h.load_strata{}`,
  `h.finish_startup(context)`, act, `params:write`, `h.remove_tree(...)`. test/run.lua adds only the unit
  file runner, its os.execute/io.popen marking (run.lua:89-98) and the os.exit trap (:280-286): a tool
  need not repeat them. Alternatively bypass helpers: `require("norns_stubs")`, parse with
  `stubs.parse_engine_signatures/parse_engine_polls/parse_engine_spec(stubs.engine_sources(repo))`,
  `stubs.install{...}` as helpers.lua:24-27,160-173 do.
- **What stops or bends it**:
  - Everything is a global (`engine`, `params`, `clock`, `util`, `norns`, `_path`, `print` captured into
    `context.printed` when quiet); one session at a time per process.
  - **The engine stub never answers**: `load_buffer` sends `loadBuffer` and the slot stays unsettled, so
    `S.lib.samples.settings(slot)` is nil and `samples.set` refuses, until the tool fires
    `context.polls.fire("bufferState", context.polls.buffer_state_value(slot, S.buffers[slot].loads_sent,
    seconds))` (a 0 s report first if `awaiting_zero`; test/unit/samples_test.lua:15-28). Transient slices
    need a faked `bufferOnsets` poll; peaks files are the engine's (slices then fall back to the record's
    frames/rate, lib/slices.lua:79-88). `audio.file_info` reads real WAV headers (norns_stubs.lua:3425-3459).
  - Buffer file params and PSET lines hold the stub's absolute paths (`<data_dir>audio/...`).
  - Number formatting differs Lua 5.3 vs LuaJIT (status.md:22: the largest scenes file is 3,278,194 bytes on
    Lua, 3,271,986 on LuaJIT): byte-identical builds need one pinned interpreter.

## 3. A PSET on a real norns, and packing it

- Files for PSET N in /home/we/dust/data/strata/: `strata-NN.pset` (NN two digits) and
  `strata-NN.scenes.data`, `strata-NN.macros.data`, `strata-NN.matrix.data`, `strata-NN.gestures.data`,
  `strata-NN.sequences.data` (suffixes: lib/scenes.lua:1528, lib/macros.lua:44, lib/matrix.lua:54,
  lib/gestures.lua:42, lib/random_sequences.lua:37). Live, not per PSET: `samples.data`, `buffers.data`,
  `scenes.data`, `notes.data` (note pool), `voices.data`, `io.data`, `grids.data`, `performance*.data`,
  `factory.data`, `tunings/*.scl`; norns' `pset-last.txt`, `strata.pmap`.
- The .pset: `-- <name>` then `"<id>": <param:get()>` for every param with `save` that is not a trigger or
  separator, norns' own included (paramset.lua:511-516). Probe: 1280 lines, of which 175 rig and 25 norns'
  own (of 1344 Strata record params). Binary params with behavior trigger are written (loader refuses them).
- **Lines to drop** = what `apply_params` would refuse (lib/factory.lua:352-360): `is_rig(id)`, ids that are
  no param, ids not in `record_param_ids()`, and params failing `sound_param` (save false, trigger,
  separator, group, binary trigger). Using `S.lib.factory.is_rig` and `record_param_ids` in the packer keeps
  it in step.
- **Buffer lines** `"buf<n>_file": <abs path>` (lib/buffers.lua:261-272): rewrite to the bare file name in
  the set's `audio/`. An empty slot's line holds the audio folder (`_path.audio`, ends in `/`) or `-`: drop
  it (the loader would print "names no file of the set's audio" and keep the player's audio). A take's line
  names `/home/we/dust/audio/strata/scratch/buf<n>.wav` (`scratch_take_path`, :155), overwritten by the
  next take: copy and rename it. Two slots naming one file share one record.
- **The load start**: the file param's action loads from 0 (`load_buffer(slot, path)`, :269-270, :533-536).
  A slot's start lives only in buffers.data `starts[slot]` (:1211-1218, live, not per PSET); a set cannot
  carry a start (store_file stores at start 0), so a slot played from a later start must be trimmed (which
  shifts its markers) or refused.
- **Settings into set.samples.data**: samples.data is `{version = 1, files = {{path, start, used,
  settings}, ...}}` (lib/samples.lua:164-176), keyed by path and start, at most 256 entries, default records
  pruned (:146-160). For a file slot take `settings` of the entry with that path and start 0; for a take,
  buffers.data `settings[slot]` (the own record, `stored_own`, :350-355). Missing entry = defaults (write
  `{}` or `{normalize = false}`). Markers are frames of the file at `rate`; `frames`/`rate` must be kept.
- **Side files**: copy byte for byte (`strata-NN.<x>.data` -> `set.<x>.data`). No absolute paths in them:
  scenes hold voice values, sources as slot indexes, patterns and blocks ("the source's buffer contents are
  not captured", lib/scenes.lua:333); macros/matrix hold param ids and source keys; tuning is inline text
  params (`tuning_name`, `tuning_tones`, lib/tuning.lua:479-485), not a file. Device-dependent content:
  every scene stores `tempo` (a rig param) as a scene global (lib/scenes.lua:106) and a recall sets it.

## 4. Tiers (standard CM3, high Pi 4)

`S.performance = {tier, buffer_seconds, max_grains, history_seconds, reason}` from
performance_active.data (lib/performance.lua:19-31; standard: 16 s, 128 grains, 16 s history; high: slots
16/60/120/300, 128 grains, 60 s history). The tier is read before any param is added, so specs differ.
- **Slot length**: `S.performance.buffer_seconds` (16 on standard). The engine reads at most that much of a
  file from its start (`loadBuffer`); longer audio is cut. Slice markers past the slot's frames are dropped
  when read (lib/slices.lua:90-101). Nothing refuses.
- **`record_duration`**: control 0.5..buffer_seconds (lib/params_setup.lua:749): a high value clamps.
- **`v<i>_history`**: control 0..history_seconds (lib/history.lua:25-27, 82-92): 60 s clamps to 16.
- **`v<i>_freeze_mode`**: option list {hold, spectral} on high, {hold} on standard (lib/freeze.lua:34-44,
  135-140); 2 clamps to 1 when set. The scene check uses the full list (`discrete`, :147), so a high scene
  stays valid on standard.
- **`reverb_freeze`**: save false (lib/fx_hold.lua:168), never in a set; refused on standard (:148-160).
- **Reverb**: the same four params and shimmer drive FreeVerb2 on standard and the FDN on high (AGENTS.md
  setReverb row; docs/notes/engine/reverb.md:4,12): a set tuned on high sounds different on standard.
- **Note pool** default 4 standard / 8 high (lib/constants.lua:324, lib/notes.lua:101-103), kept in
  notes.data, never in a set.
- Option and number params clamp on `set`; controls clamp through their spec. No line is refused for tier.

## 5. Scenes data

- `SCENE_DATA_VERSION = 10`, `SCENE_FORMAT_FLOOR = 10` (lib/constants.lua:11,15): exactly version 10 loads.
  The side-file reader refuses any other version ("not a version 10 scenes file",
  lib/side_files.lua:226-232); for a set it is skipped and the set loads without scenes.
- `fill_scene` (lib/scenes.lua:309-327) only adds missing fields (globals, blocks, each voice's keys of its
  type, `normalize_scene`); no code keyed on version. `validate_scene` (:1451-1507) and `valid_voice_data`
  (:1399-1422) refuse an unknown key in a voice's values, a value outside a range/limits, a malformed
  block; one bad scene refuses the whole table (`validate_scene_data`, :1511-1521).
- So for a shipped set: a later release that adds keys under version 10 still loads it (filled with
  defaults); one that removes or renames a key, or raises the version (the floor rises with it, as since
  3.8), makes every shipped set's scenes unloadable: the sets must be rebuilt with that release.
- Sizes: the fixture's set.scenes.data (16 empty slots) is 1,788 bytes. Probe: one populated scene at near
  defaults 23,192 bytes; sixteen populated 373,948 bytes. Largest possible (docs/status.md:22): 19,474 tables,
  about 3.3 MB. Reader caps: 12 MB, 98,304 tables (lib/data_files.lua:27-53).
- Patterns, step data, lane lengths and letters live only in scenes (docs/notes/lua/lanes.md:17,
  docs/notes/lua/pattern-letters.md:10), and which voices run is a scene field (`active`), not a param.

## 6. A test that loads every shipped set

- factory_test.lua: `script_copy()` (:30-38) `cp -R` of test/fixtures/factory/ into
  `h.data_root.."factory-script-<n>/factory/"`; `write_index(dir, sets, first_run)` (:42-45);
  `session(opts)` (:52-60) = copy, index without first_run, `load_strata{script_dir = dir}`,
  `finish_startup`; `run_load(context)` (:62-69) loops `context.clock.advance()` up to 1000 times until
  `S.lib.factory.loading()` is false; results read with `params:get`, `local_value("S").scenes`,
  `marker(context)` (`data_files.read(data_dir.."strata/factory.data")`), `install_dir(context)`,
  `stored_settings` (`run_for(0.11)` then samples.data), `lines_with(context, text)` over `context.printed`.
- The same walks a repo `factory/` by copying `h.repo_root.."/factory/"` instead of the fixture and loading
  each `S.lib.factory.sets()` entry in turn (one load at a time). Each 1 MiB chunk costs a sleep, so large
  audio needs a higher cap than 1000 advances; copying real audio costs suite time and disk.
- Pointing `script_dir` at the repo root directly would be read-only for the set (side files read only,
  index never moved) but breaks ruling 53 (docs/decisions/3.8.md:230), and a start there would run the
  index's first_run load.
- **No test asserts that the repository ships no set**: tests use an empty script folder by default
  (test/unit/stubs_test.lua:69-82; factory_test "a start with no index writes nothing", :806-813;
  pages_setup_test :1178-1215 use their own copies). Only prose says 3.8 ships none:
  docs/notes/lua/factory.md:26, lib/factory.lua:126 comment, docs/design/3.8-design.md:471,
  docs/decisions/3.8.md:256. `.gitignore` ignores `*.pset` and `data/` (a set folder must not be named so).
