# Handover: Strata 4.0, 2026-12-02

The state of the 4.0 release work at the moment one controller session stopped and another takes over, on the same machine and checkout. It is a snapshot: once the work it lists is done, delete this file in the release pull request. Where this file and the ledger differ, the ledger's tail is newer.

Read in this order: AGENTS.md, `docs/workflow.md` (the controller's role, the ledger, landing in batches), `docs/status.md`, this file, then the tail of the review ledger (below).

## Where 4.0 stands

- `main` is at `3f896039`: the 4.0 plan's tasks (the factory sets, `docs/superpowers/plans/2026-12-01-4.0-plan.md`) and twelve landings of the final review's fixes are on it. CI was green there.
- The final review runs in rounds until a round finds nothing. Round 5 found 13 things; seven landed (landing 12, #1419), six are fixed on the rig's branch (below). Round 6 is owed over everything landed since round 5's range, the two fix branches and the rig's changes.
- The release itself (the release pull request, the 4.0 file of docs/decisions/, ROADMAP.md, CHANGELOG.md, the tag) has not started. It waits for the two fixes below, a round that finds nothing, and the hardware check, issue #6.

## Branches not yet on main

All are pushed. None has a pull request. They land together as one batch ("landing 13"), one pull request, rebase merge (`docs/workflow.md`, Landing in batches).

| Branch | Head | What | Review |
|---|---|---|---|
| `fix6-snapshot-tmpfs` | `bae2ccdf` | #1404: a load's snapshot and a save's and the onset pass's float temporaries are staged in `/dev/shm/strata-<uid>/` when it is accepted and has room, else where they went before | Approved after one fix round. Follow-ups: #1422 |
| `fix6-gate-rate-2` | `8d5fe17a` | #1391 and #1420: the gate is a token bucket (burst 100, 40 a 20 ms window after); a start is judged gone only by the server's node tree; the check carries Lua's running voices; continuous sends yield to the gate | Engine side approved. Lua side: two small changes requested after round 2, see below |
| `device-rig-7` | `1e745a58` | The device rig's work since landing 11, 16 commits: fixes #1406 to #1411, the socket trace, the section 4 re-measurements, 16.1's first run | `device-rig-2-fix`'s commits were reviewed and approved. Everything from `ba4381d9` on (five commits) has had no task review |

`fix6-gate-rate-2` holds `fix6-gate-rate`'s three commits; `device-rig-7` holds every earlier `device-rig-*` branch. The older branches can be deleted once landing 13 merges.

### The gate fix's review

The second re-review of the Lua side (after fix round 2) found the yielding right: under every load below the limit a hit waits 2 ms with nothing queued, a seven-voice recall's steps are on time again 0.56 s after it, and every value lands. It asks for two small changes, which no worker has been given yet (fix round 3, the first thing to do):

1. `docs/notes/lua/engine-gate.md` and the comment at `test/unit/engine_gate_test.lua:1677` say "484 ms behind a recall's burst". That case held a 0.5 s fade whose values did not yield; a true hits-only run reads 198 ms before and after, and the case reads 214 ms now. Say that.
2. No test fails when the gate's `if waiting() > 0 then return 0 end` is removed from `continuous_room` (on the stubs the floor alone covers it; on a device it matters when the flush clock wakes late). Add one.

Also to say in the notes, as the accepted cost against `main`: under 40-command steps at 1/32, expression gets about 30 % less room and arp lists 45 to 70 % less; one LFO's longest gap between sends is 55 to 60 ms (40 on `main`), and 621 to 720 ms during a 2 s fade (200 on `main`). The reviewer's probes: `.superpowers/sdd/2026-11-30-4.0-final-review/round-5/task-x22-rereview2-lua/`. After the round, a scoped re-review of its diff. A separate finding in untouched code is #1423 (pitch bends from seven voices at once queue the gate).

### What landing 13 needs besides the branches

- AGENTS.md (it must stay under 8,000 words; it is at 7,998, so each addition needs a cut):
  - the `checkCommands` row's purpose: "The gate's check: number 1-127, ack (0 none), its mask (9 bits) with Lua's running voices in bits 9-15 (a voice the engine runs otherwise differs), counts mod 2^24, slot loads. Answered on `commandCheck`";
  - the Notes rule's clause: "its flush sends at most 16 `noteExpression` a step, within the budget's continuous room (`continuous_room`, `count_continuous`), the rest due at a later step with the newest values, never deferred."
- `docs/status.md` line 21: "A modulation writer's sends share 27 messages per 20 ms window, 1350 a second, and only the gate's room above its hit floor"; and its open-items list (below).
- The engine check's area times, in `.github/workflows/test.yml`'s comment and the shard sums there and in `docs/checks.md`: lifecycle about 212 s (the table says 183), buffers about 105 s (103), files about 80 s. Measure them on the 3.13 Docker run of the combined branch; the slowest shard's limit is 570 s.
- The two fix branches both touch the engine: run the whole 3.13 Docker check (`test/run_engine_check_313.sh -n 1 -j 7 -o <dir> ~/src/norns`), both Lua suites and the sync check on the combined branch before the pull request.
- Close at the merge: #1404, #1391, #1420 only after the device confirms them (next section); #1406 to #1411 with the rig's commits.

## Next steps, in order

1. The gate fix's round 3 (above) and its scoped re-review (at most five rounds a task).
2. A task review of the rig's unreviewed commits (`ba4381d9..1e745a58` on `device-rig-7`).
3. Landing 13.
4. Confirm on the device, at landing 13's head, with the rig:
   - the gate at refill 40, with 30 and 50 around it; sclang's service rate; lost `/n_go` lines and repairs; #1420's sequence (fast seven-voice source switches); a hit's lateness in a fast fade (#1413) and behind a seven-voice switch;
   - #1404: a 300 s load's gap, warm and cold (the first load of a file not in memory); a 300 s save's gap; that `/dev/shm/strata-<uid>/` is made and the room the start measures;
   - #1388: more 60 s loads (the pooled rule needs 29 a slot length; one xrun in 31 so far).
5. The rig's remaining sections of #6 (the notes' "Open findings" in `docs/notes/test-harness/device-rig.md` on `device-rig-7` give the next step for each): 16.1's second run and 16.2 to 16.5; section 8; #1377/#1380 and #1379; the scanned spectral hold's clicks (one of six holds had 3: 20 scanned and 20 unscanned holds to tell an artifact from a fault); then sections 7 and 17.10, which waited for the gate fix, and 12 to 14.
6. Round 6 of the final review. Then rounds until one finds nothing.
7. The issues nobody holds: #1421, #1422, #1423, #1405, #1402, #1390, #1364, #1355, #1276, #1272.
8. The release: the 4.0 file of docs/decisions/ (`docs/decisions/README.md`) from the ledgers (search both for `Ruling:` and `USER DECISION`), the release pull request (`docs/workflow.md`, At a release), the tag.

## Decisions waiting for the maintainer

- #1392: seven synth voices overrun a CM3 at standard tier. The rig has only a Pi 4 slowed to 600 MHz as a stand-in; the gate's rate was measured on a Pi 4 alone. Is a real CM3 norns available for the rig, or does 4.0 ship on the stand-in's figures?
- #1350 and #1393 need a listening session (the Karplus voice's level; the envelope after a type change).
- Whether #6's items that only a hand, eye, ear, grid, arc or MIDI device can check are done by hand before 4.0, and by whom.

## The device and the rig

- One norns (a Pi 4 shield, high tier) is given over to the rig with full access; no other device. Its host name is in the review ledger's last lines, not in any tracked file: the rig reads it from `STRATA_NORNS_HOST`, set in the shell only. One worker at a time connects to it.
- It holds Strata at `3f896039` with the factory drafts, loaded, all voices stopped, the tier setting auto 16, the CPU at 1500 MHz, lingering on for its user (without it logind removes JACK's shared memory at a logout, #1381), tcpdump installed, nothing kept or set aside by the rig. It was shut down and booted from outside once on 2026-12-02; the rig's start-up checks passed after.
- The rig is `test/device/` (`docs/notes/test-harness/device-rig.md`): every verdict comes from `judge.py`; a missing field is NOT YET; each technique is first shown to fail on a broken target.
- Evidence so far is untracked, under `.superpowers/sdd/2026-12-01-4.0-plan/device-rig/out2/` (the result file, `verdicts.json`, a folder a section). Set `STRATA_RIG_OUT` to it and add to it; never overwrite evidence.

Verdicts at `3f896039` (before the two fixes):

| Item | Verdict | Note |
|---|---|---|
| #1391 the command gate | FAILED | commands are lost only at sclang's socket (port 57120, about 210 to 237 datagrams); sclang serves 2200 to 2900 a second during a seven-voice switch; a switch is 520 to 710 commands |
| #1420 voices with no grain synth | open | a lost `/n_go` made the engine free running synths; fixed on `fix6-gate-rate-2` |
| #1404 a 300 s load's stall | FAILED | the snapshot (115 MB) passes the kernel's dirty threshold; `File.delete` waits 0.6 to 0.8 s, a cold decode up to 1.5 s |
| #1388 xruns at a load | FAILED by the pooled rule | 16 s slots 0 in 30 loads; 60 s slots 1 in 31 |
| #1384 reload errors | PASSED | |
| 3.4, 4.1, 4.2, 4.3, 4.4, 17.2 | PASSED | |
| 17.4 | PROXY | the CM3 half is the stand-in |
| 17.6, 17.7 | FAILED under the stand-in | full-scale peaks, one silent stretch at 600 MHz |
| 3.3, 17.8, 16.1 | NOT YET | 3.3 lacks its MIDI half; 17.8 a CM3; 16.1 a second run and the release with sound playing |

About ten of #6's 146 items have an earned pass. Sections 7 to 16 are mostly not yet measured.

## Rulings that bind the work in flight

The ledgers hold every ruling with its reason and its cost if wrong. These are the ones the branches above rest on:

- #1391 (the maintainer's choice): pace every command and repair what is lost, rather than drop or coalesce.
- The gate is a token bucket whose sustained rate stays under sclang's measured service rate; a smaller fixed window was rejected.
- #1420 is fixed in the engine (a start is freed only when the server's tree says its node is gone) and in the check (Lua's running voices in the mask argument), both.
- Continuous sends (the deferrable budget, the notes' flush, arp lists, scale notes, the drift tick) yield to the gate: none while its queue holds anything, never below a floor kept for hits. Hits wait only when hits alone exceed the refill; that limit is documented and pinned by a test, not fixed.
- A load's snapshot goes to a memory file system when one is there with room; nothing that is renamed into the audio folder moves there; no shell runs in a load or save.
- Verdicts on the device are never typed by hand, and a PASSED needs its stated minimum of evidence.

## Where things are on this machine

- The review ledger: `.superpowers/sdd/2026-11-30-4.0-final-review/progress.md` (untracked, in the main checkout). Its folder holds each round's review diffs, probes and landing bodies (`round-5/` is the current one).
- The plan's ledger: `.superpowers/sdd/2026-12-01-4.0-plan/progress.md`, with the rig's brief and evidence under `device-rig/`.
- Worktrees: `git worktree list` shows about fifty under `.claude/worktrees/` from finished workers, plus two in a session scratch folder. Every branch they hold but the three in the table above is merged or superseded: remove each with `git worktree remove`, never `rm`.
- After a reboot of this machine the engine check needs its JACK dummy server started again (`docs/checks.md`). Each worktree's engine runs take their own `STRATA_SC_PORT`. Workers' Lua runs go under `( ulimit -v 4000000; ... )`.
