## Must not break

- **On demand only** (#1391's reproduction): never in the suite, a full engine check or CI. It needs an LD_PRELOAD shim (`test/command_loss/rcvbuf.c`, built by `run.sh`), Linux's `/proc/net/udp` and a local sclang, and it runs for minutes.
- **The socket is norns'**: sclang asks for a 4 MB `SO_RCVBUF`; norns' kernel caps it at `rmem_max` (180224) and doubles it (360448 bytes, about 375 of Strata's datagrams on x86-64). The shim caps every `SO_RCVBUF` request at `STRATA_RCVBUF` (180224 unless set), so the kernel's doubling gives the device's size on a machine whose `rmem_max` is larger. Docker refuses the `net.core.rmem_*` sysctls, hence the shim.
- **The stream is Lua's own**: `capture.lua` runs the script on the test stubs through `tools/factory/lib/session.lua` with the engine gate at its own window (the harness opens it for every other use: `capture.lua` sets `S.lib.engine_gate.settings` back), and stamps each command with the stub clock's time as it reaches the engine. `send.py` replays it at those times, one datagram a command, as matron sends them.
- **A run stops only the engine it started** (#1412): `run.sh` keeps the PID of the `test/run_engine_check.sh` it backgrounds (`engine_pid`) and its `stop_engine` sends that one TERM (the engine check's trap stops its sclang and the scsynth sclang booted, and its log ends with `interrupted`), then waits up to 20 s for its own port's scsynth to go (`-u $STRATA_SC_PORT`, the port whole); one still there fails the run with one line (`a scsynth still holds port ...`), so no engine starts on a held port. Its own trap (`INT`, `TERM`, `HUP`) runs `stop_engine` and exits 130: a background job of a non-interactive shell ignores `INT`, so without it a Ctrl-C left the engine running to its timeout. Never a `pgrep` or `pkill` by the script's name: every run's sclang, from any worktree and on any port, has `.../test/command_loss/engine.scd` in its command line, and so does any shell that only mentions it, so two runs on different ports would stop each other's engines.
- **The live runs repair against the real engine**: `live.lua` runs the script in real time and sends each command as it reaches the engine; `engine.scd` points the `commandCheck` poll at `STRATA_LOSS_REPLY_PORT` and the stub engine answers no check (`context.engine_answers_checks` false), so every repair comes from the real engine's counts. It needs Lua 5.3 (`string.pack`) and luasocket.

## What it does

`test/command_loss/run.sh <folder> [path/to/norns]` (an absolute folder of its own: a new one, or an earlier run's, whose built sets it reuses):

1. builds `rcvbuf.so` and an `sclang` wrapper that preloads it;
2. writes noise WAVs for the factory sets tide and cuts (`send.py --audio`) and builds both sets into `<folder>/factory`;
3. captures three bursts (`capture.lua`), each counted as the rig counts (from its start through 8 s after; a load: after `loading()` turns false): tide's load, cuts' load after it (three `loadBuffer` and two source switches among them), and the device rig's source switches (70 switches 150 ms apart, then all seven voices at once: 7 × 77 commands), with what Lua holds at each one's end (`<burst>-lua.txt`: each voice's last `setGrainSource` and whether it runs);
4. for each burst, starts a fresh engine under the shim (`engine.scd`, through `test/run_engine_check.sh` with `STRATA_ENGINE_CHECK_SCRIPT`), sends the state before the burst paced, then the burst, waits 8 s and prints `== <burst>: sent, received, lost, drops` (drops: the kernel's counter for sclang's socket), each voice's state and `voices:`, the engine's per-voice source, running state and synths against Lua's (a running synth-source voice has a voice synth and a grain synth, any other source a grain synth only);
5. the live runs (`live.lua`), each on a fresh engine: cuts' load after tide's, and the switches, with the gate's window off (`LIVE_GATE_WINDOW`, 0: each burst at once, as before #1391) and the checks on, so the socket loses and the gate's checks, answered by the engine, find the loss and repair it; then, once three answered checks in a row found nothing (at most 20 s), `== live <burst> (gate off): sent, received, lost, drops, repairs`, the engine's voices and `voices:` as above.

`GATE_WINDOW=0` captures Lua's stream as it was before #1391 (each burst at once); `GATE_WINDOW=<n>` another window to try; `LIVE_GATE_WINDOW=<n>` the live runs' window; `STRATA_RCVBUF=<bytes>` a smaller socket, standing in for a slower device.

## Figures (x86-64, SuperCollider 3.13, 2026-12-02)

| Burst | Commands | Lost before the gate | Lost at 100 a 20 ms window |
|---|---|---|---|
| tide's load | 428 (332 counted to 2 s after) | 0 | 0 |
| cuts' load | 444 | 58 to 61 (voice 3's `voiceOff` among them) | 0 |
| the switches | 5401 | 119 to 162 (voices left on the wrong source) | 0 |

With the gate (2026-12-02, fix round 1), every replayed burst ends with the engine's voices as Lua holds them. The live runs without the gate: cuts' load lost 46 of 744 at the socket and the checks made 5 repairs; the switches lost 40 of 5451 and the checks made 1; both ended with the engine's voices as Lua holds them.

The gate's window against the socket's size: no loss down to a third of norns' socket (`STRATA_RCVBUF=60000`, about 125 datagrams); at a fifth (36000) tide loses 29, cuts 70 and the switches 204. Paced in Python before the gate was built, 300 commands a 20 ms window lost nothing and 500 lost 59 (cuts) and 122 (switches). So `ENGINE_GATE.commands_per_window` 100 keeps a margin of three both ways.

The server's own replies are few beside Lua's commands: in the switches, 179 (`/n_go` 89, `/n_end` 90) against 5392 commands. Handler times here: `setGrainSource` on a running voice 0.36 ms on average, `setGrainParam` 0.016 ms, `loadBuffer` about 4 ms (a file of up to 16 s is checked in the handler). The switches take 539 commands at once without the gate and 120 ms with it; cuts' load takes about 100 ms.

## The device's bursts against the capture's

The rig counted 529 commands at tide's load and 789 at cuts' (17.8, main at 2bb38fc4; the capture's 332 and 445 before this round). The rig counts every engine command from its zero to 8 s after `loading()` turns false, in the session the rig left: a first run (tide, its tour on) 9 s before tide's load, which came 10 s before cuts'. Measured on the stubs (the experiments are in the fix round's report):
- **The window**: tide's morph LFO (LFO 1 on `v2_main`) sends about 25 commands a second, so counting to 8 s after the load instead of 2 s takes tide from 332 to 428; `capture.lua` now counts as the rig does.
- **The device's sequence** on the stubs (a first run of tide, tide, cuts, each counted as the rig counts): 428, 259 and 443. The first run with the script's load (335 on the device) is about 763, against the device's 735. A second tide load sends almost nothing but the LFO: the engine already holds what it would send.
- **Not the code or the tier**: the tree the device ran (2bb38fc4) gives the same on the stubs (421, 251, 440), and the high tier the same as the standard.
- **The tour**: each of tide's fades (at 20 s and 40 s after its load) sends 400 to 560 commands over its 7 s (unchanged by #1413: under the budget, 20 to 28 a step against its 30 a window); a load cancels a running fade at its fourth step, at once on the stubs.

The stubs cannot give the device's timing: a load on them takes no time (its files install and its buffers answer at once), and an LFO's sends depend on its phase (at most 48 a second). The rig's counts carry no command names, so the rest (about 100 at tide, about 350 at cuts) is not attributed; the rig's counted steps should log each command's name to settle it. Whatever they were, they are periodic sends (an LFO, a fade's steps) through the same gate; what overflows the socket is a burst sent at once, and the capture's bursts carry the loads' own, where the device lost.
