# The device rig's rule changes

Every change to a verdict rule in `test/device/judge.py` gets a row here: the date, the rule (a threshold
constant's name, or a judge function's), the old and the new value or line, the reason, and the proof
rerun that shows the rule failing on its target broken on purpose. `test/device/tests.py` holds each
threshold constant to its value pinned in `test/fixtures/device_rig/thresholds.json` (the values of
2026-12-02, before this log began) or to the new value of the last row naming it here, each row's old
value being the value before it: a threshold changed without a row fails the tests. A value is a Python
literal (`none` for a constant that did not exist).

Before this log, phase 2's rules changed after failing runs and each rerun overwrote the failed run's
evidence (the phase 2 review, findings 3 and 11): `RISING_FORWARD` and `RISING_REVERSED` moved to 0.6 and
0.4 after a run read 0.66 and 0.33; 4.4's ringing proof, a resonant tail, read as not ringing and was
replaced by a steady tone; 4.1's smoothness spread failed at 10.4 and 8.7 dB and was demoted to told. The
rows of 2026-12-02 below make those verdicts NOT YET until each is calibrated again on the device. A row's "review finding N" is that review's numbering, which is not in the repository: each finding still open is listed by subject in `docs/notes/test-harness/device-rig.md` (Open findings).

| Date | Rule | Old | New | Reason | Proof rerun |
|---|---|---|---|---|---|
| 2026-12-02 | `freeze_hold` | the spectral half judged by its level holding when the amp falls | judged only with the mode read back and a test only spectral passes; else NOT YET | review finding 2: the amp falls before the ring, so a frozen hold keeps its level too | owed on the device: hold mode frozen on a sweep must move (`SPECTRAL_HOLD_MOVES`) |
| 2026-12-02 | `SPECTRAL_ONLY_RATIO` | none | 1.05 | the spectral freeze on a sweep holds one spectrum: the same bound as `HOLD_RATIO` | owed with the spectral rerun |
| 2026-12-02 | `SPECTRAL_HOLD_MOVES` | none | 1.2 | hold mode frozen on a sweep replays its ring: the same bound as `MOVE_RATIO` | owed with the spectral rerun |
| 2026-12-02 | `loop_region` | PASSED at 95 % of a quarter's grains inside | NOT YET until a short region and a few-percent escape proof are measured | review finding 4: the line is looser than the measure, and edge starts are about 1 % of the grains | owed: loop length 0.26 must read as escaping |
| 2026-12-02 | `SHORT_OUTSIDE` | none | 1 | review finding 4: at most 1 of 50 or more grains of a short region outside | owed with the 4.2 rerun |
| 2026-12-02 | `variation` | PASSED on the rising lines | NOT YET until calibrated on references made by sox | review finding 3: the lines were set onto a failing run's figures | owed: sox's straight and reversed chirps as references |
| 2026-12-02 | `filter_sends` | the FDN tail and the bypass judged | each NOT YET until its proof acts (a tail that rings; the returns silenced and back) | review findings 1 and 10 | owed on the device |
| 2026-12-02 | `late_load_start` | PASSED when a late start sounds | NOT YET until the issue's window is forced (the zero report's handler) and Lua's pass is compared with the engine's scan | review finding 8 | owed on the device |
| 2026-12-02 | `pixel_exact` | PASSED for #1377 and #1380 on pixel equality | NOT YET until the uncovered checks are made (MAIN's type-name gap; SCENES' box; the tree's stub calls) | review finding 5 | the marked frame still differs (L10/pixels.json) |
| 2026-12-02 | `reproduced_1386` | #1386 judged by `reloads` (PASSED) | NOT DONE while the fault was never seen before the fix | review finding 6: 0 of 76 before the fix, so no contrast | none possible on this unit |
| 2026-12-02 | `backups_gave_way` | the expected name echoed | the name measured from the contents, and the move down a name checked | review finding 9 | fixtures: a duplicate's content and a backup that did not move |
| 2026-12-02 | `cm3_load` | any xrun fails | xruns over the idle background at the same clock fail (`BACKGROUND_SIGMAS`), read "fails under the proxy" with the clock sweep; 7.3's silent voices #1391's when they fall silent at full speed too | review finding 7 | fixtures both sides of the bound; the background is xruns/xr600.json |
| 2026-12-02 | `BACKGROUND_SIGMAS` | none | 3.0 | a Poisson count's 3 sigma over the background's expected count, and one | fixtures: 4 passes and 6 fails against 1.3 expected |
| 2026-12-02 | `with_counts` | a failure with a loss called a "#1391 recurrence" | every verdict of a counted step carries its counts; a loss names #1391 without claiming the verdict comes from it | review finding 13 | fixtures: a loss in a passing step is recorded |
| 2026-12-02 | `wavmeasure.ZERO_RUN_NEIGHBOR` | none | 0.001 | 4e4eddbd: 17.1's rerun read a 34-sample zero run at a scene's fade-in, a 16-bit fade from silence holding runs of zeros among single steps; a zero run now needs a sample of -60 dB or more beside it on both sides | fixtures: a fade-in quantized to 16 bits is no zero run, one JACK period of zeros inside sound still is (tests.py) |
| 2026-12-02 | `wavmeasure.zero_runs.neighbor` | none | 0.001 | the same change: `zero_runs`' default is `ZERO_RUN_NEIGHBOR` | the same fixtures |
| 2026-12-02 | `wavmeasure.LATE_PORT_FRAMES` | none | 256 | 8a6b777f: jack_rec can join its second port a period or two after the first, and that channel's step into sound read as a click at 3 ms (every click of tide's scenes in section 17's rerun) | fixtures: jack_rec's late port is no click, an injected click still is (tests.py) |
| 2026-12-02 | `wavmeasure.lead_zeros.limit` | none | 256 | the same change: `lead_zeros`' default is `LATE_PORT_FRAMES` | the same fixtures |
| 2026-12-02 | `LOAD_GAP_BOUND_S` | none | 0.1 | #1404's check on the device: sclang serving no command for longer than `GAP_BOUND_MS`'s felt wait at a load fails; the issue expects a few to tens of ms after the fix and estimated 0.3 to 12 s before it | each run's injected 0.5 s stall (`1388/load-gaps-*.json`, `proof`) read by the same ticker; the figures at 70464358 and 085a86bb in RESULTS.md's #1404 row |
| 2026-12-02 | `STALL_SEEN` | none | 0.8 | the ticker is shown seeing a stall before its gaps count: a 0.5 s busy loop in sclang must read at least 0.4 s | the same proof in each `1388/load-gaps-*.json` |
| 2026-12-02 | `LOAD_GAP_BOUND_S` | 0.1 | removed | the first device run read 87 to 104 ms at a 16 s load, quiet 16 ms: a standard slot's check decodes the file at once in the command by design (77 ms on the device, `1388/load-steps-high-16s-full.json`'s decode step), so a fixed bound judged the decode, not #1404's writeback | `1388/load-gaps-high-16s-085a86bb.json`'s first run |
| 2026-12-02 | `LOAD_GAP_DECODES` | none | 3 | the engine check's own rule (`checkLoadTimes`: the gap under 3 times the check's decode alone and 5 ms), with the decode timed on the device in the same run: #1404's stall (the delete waiting on the snapshot's writeback, estimated 0.3 s and more on an SD card) is far over it, the decode's own hold under it | the fixtures on both sides in tests.py; each run's `decodes_s` |
| 2026-12-02 | `LOAD_GAP_SLACK_S` | none | 0.005 | the same rule's slack | the same |
| 2026-12-02 | `RESUME_LINES_PER_RELOAD` | none | 1 | #1410: norns' own resume line after a reload is documented as harmless (docs/user/technical.md: about one reload in seven); counted apart, failing only over one a reload | `L10/reloads.json`: 7 resume lines (each with its two traceback lines) in 50 reloads, 0.14 a reload, under the bound by 7 times; the fixtures on both sides in tests.py |
