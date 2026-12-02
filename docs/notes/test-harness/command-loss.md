## Must not break

- **On demand only** (#1391's reproduction): never in the suite, a full engine check or CI. It needs an LD_PRELOAD shim (`test/command_loss/rcvbuf.c`, built by `run.sh`), Linux's `/proc/net/udp` and a local sclang, and it runs for minutes.
- **The socket is norns'**: sclang asks for a 4 MB `SO_RCVBUF`; norns' kernel caps it at `rmem_max` (180224) and doubles it (360448 bytes, about 375 of Strata's datagrams on x86-64). The shim caps every `SO_RCVBUF` request at `STRATA_RCVBUF` (180224 unless set), so the kernel's doubling gives the device's size on a machine whose `rmem_max` is larger. Docker refuses the `net.core.rmem_*` sysctls, hence the shim.
- **The stream is Lua's own**: `capture.lua` runs the script on the test stubs through `tools/factory/lib/session.lua` with the engine gate at its own window (the harness opens it for every other use), and stamps each command with the stub clock's time as it reaches the engine. `send.py` replays it at those times, one datagram a command, as matron sends them.

## What it does

`test/command_loss/run.sh <folder> [path/to/norns]` (an absolute folder of its own: a new one, or an earlier run's, whose built sets it reuses):

1. builds `rcvbuf.so` and an `sclang` wrapper that preloads it;
2. writes noise WAVs for the factory sets tide and cuts (`send.py --audio`) and builds both sets into `<folder>/factory`;
3. captures three bursts (`capture.lua`): tide's load, cuts' load after it (three `loadBuffer` and two source switches among 445 commands), and the device rig's source switches (70 switches 150 ms apart, then all seven voices at once: 7 × 77 commands);
4. for each burst, starts a fresh engine under the shim (`engine.scd`, through `test/run_engine_check.sh` with `STRATA_ENGINE_CHECK_SCRIPT`), sends the state before the burst paced, then the burst, waits 8 s and prints `== <burst>: sent, received, lost, drops` (drops: the kernel's counter for sclang's socket) and each voice's state.

`GATE_WINDOW=0` captures Lua's stream as it was before #1391 (each burst at once); `GATE_WINDOW=<n>` another window to try; `STRATA_RCVBUF=<bytes>` a smaller socket, standing in for a slower device.

## Figures (x86-64, SuperCollider 3.13, 2026-12-02)

| Burst | Commands | Lost before the gate | Lost at 100 a 20 ms window |
|---|---|---|---|
| tide's load | 332 | 0 | 0 |
| cuts' load | 445 | 58 to 61 (voice 3's `voiceOff` among them) | 0 |
| the switches | 5402 | 119 to 162 (voices left on the wrong source) | 0 |

The gate's window against the socket's size: no loss down to a third of norns' socket (`STRATA_RCVBUF=60000`, about 125 datagrams); at a fifth (36000) tide loses 29, cuts 70 and the switches 204. Paced in Python before the gate was built, 300 commands a 20 ms window lost nothing and 500 lost 59 (cuts) and 122 (switches). So `ENGINE_GATE.commands_per_window` 100 keeps a margin of three both ways.

The server's own replies are few beside Lua's commands: in the switches, 179 (`/n_go` 89, `/n_end` 90) against 5392 commands. Handler times here: `setGrainSource` on a running voice 0.36 ms on average, `setGrainParam` 0.016 ms, `loadBuffer` about 4 ms (a file of up to 16 s is checked in the handler). The switches take 539 commands at once without the gate and 120 ms with it; cuts' load takes about 100 ms.
