#!/bin/sh
# #1391's reproduction, on demand (docs/notes/test-harness/command-loss.md):
# builds the SO_RCVBUF shim, copies the shipped factory sets (factory/,
# tide's and cuts' among them, with cuts' audio; its index without the
# first run, #2040), captures Lua's command stream for three bursts
# (capture.lua), then replays each on a fresh engine whose sclang socket
# holds what norns' holds (rcvbuf.c), and prints what arrived and whether
# the engine's voices are as Lua holds them. Then the live runs (live.lua):
# the script in real time against a fresh engine, cuts' load and the
# switches, with the gate's window off (LIVE_GATE_WINDOW, 0), so the socket
# loses and the checks, answered by the engine, find and repair the loss.
#
# usage: [GATE_WINDOW=100] [LIVE_GATE_WINDOW=0] [STRATA_RCVBUF=180224]
#        [STRATA_SC_PORT=57800] [STRATA_LOSS_REPLY_PORT=57813]
#        test/command_loss/run.sh <new or earlier run folder> [path/to/norns]
#   GATE_WINDOW: the engine gate's commands_per_window for the capture (0:
#   Lua's stream before #1391, each burst at once); STRATA_RCVBUF: the
#   receive buffer, in bytes as the kernel reports it, of every UDP socket
#   sclang and its scsynth bind (norns: 180224, its rmem_default, since
#   SuperCollider 3.13 sets none), whatever the sclang version asks. Each
#   engine's socket is measured (ss) and printed; a run whose socket is not
#   that size stops. Linux only (LD_PRELOAD, /proc/net/udp, ss); needs cc,
#   lua (5.3, with luasocket for the live runs), python3 and sclang.
set -u
dir=${1:?usage: test/command_loss/run.sh <folder> [path/to/norns]}
norns=${2:-$HOME/src/norns}
case $dir in /*) ;; *) echo "the folder must be an absolute path" >&2; exit 2 ;; esac
tree=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$dir/scratch" || exit 1
cd "$tree" || exit 1

cc -shared -fPIC -O2 -o "$dir/rcvbuf.so" test/command_loss/rcvbuf.c -ldl || exit 1
real_sclang=$(command -v sclang) || { echo "no sclang on PATH" >&2; exit 1; }
printf '#!/bin/sh\nLD_PRELOAD="%s" exec "%s" "$@"\n' "$dir/rcvbuf.so" "$real_sclang" > "$dir/sclang"
chmod +x "$dir/sclang"

# The shipped sets (#1903: the set folders are their own source, no
# recipe): factory/ whole into <folder>/factory, the script folder the
# session reads them from, and cuts' audio into <folder>/audio, where
# send.py and live.lua point each loadBuffer. Copied over each run: every
# file of the same name is replaced, but with no recursive delete (#134) an
# earlier run's other files stay; a new folder plays exactly these sets
mkdir -p "$dir/factory" "$dir/audio" || exit 1
cp -R factory/. "$dir/factory/" || exit 1
cp factory/cuts/audio/*.wav "$dir/audio/" || exit 1
# The copy's index names no first run (#2040): the shipped one names
# tide's, which a session over a fresh data folder runs at its start (its
# first scene recalled, its scene tour on), so tide's load would be a
# second load and the live switches would carry the tour's fades. The
# capture measures tide's load from the start-up state, as a first load;
# capture.lua and live.lua stop on a session that ran one anyway
grep -v '^[[:space:]]*\["first_run"\]=' factory/index.data > "$dir/factory/index.data" || exit 1
if grep -q 'first_run' "$dir/factory/index.data"; then
  echo "the copied index still names a first run: $dir/factory/index.data" >&2
  exit 1
fi
( ulimit -v 4000000; GATE_WINDOW=${GATE_WINDOW:-100} lua test/command_loss/capture.lua "$dir" ) || exit 1

# Stop the engine this run started, and only it (#1412: never a pattern
# that matches another tree's or another port's run): its
# run_engine_check.sh, whose TERM trap stops its sclang and the scsynth
# that sclang booted; then wait up to 20 s for this port's scsynth to go.
# Fails (status 1, one line) when it is still there, so no engine starts
# on a port still held
engine_pid=
stop_engine() {
  if [ -n "$engine_pid" ]; then
    kill -TERM "$engine_pid" 2>/dev/null
    wait "$engine_pid" 2>/dev/null
    engine_pid=
  fi
  i=0
  while [ $i -lt 40 ] && pgrep -f "scsynth.*-u ${STRATA_SC_PORT:-57800}( |$)" > /dev/null; do sleep 0.5; i=$((i + 1)); done
  if pgrep -f "scsynth.*-u ${STRATA_SC_PORT:-57800}( |$)" > /dev/null; then
    echo "a scsynth still holds port ${STRATA_SC_PORT:-57800} after 20 s (another run's, or one left running): stop it or set STRATA_SC_PORT" >&2
    return 1
  fi
  return 0
}

# A background job of a non-interactive shell ignores INT, so a Ctrl-C
# (or a TERM or HUP) would leave the engine running until its timeout:
# the run stops its own engine first
trap 'stop_engine; exit 130' INT TERM HUP

# a fresh engine under the shim; $1 names its log, $2 (optional) the port
# its commandCheck poll answers on (the live runs)
start_engine() {
  stop_engine || exit 1
  rm -f -- "$dir/ready.txt"
  for read in "$dir"/read-*.txt; do [ -f "$read" ] && rm -f -- "$read"; done
  QT_QPA_PLATFORM=offscreen STRATA_LOSS_DIR=$dir STRATA_SC_PORT=${STRATA_SC_PORT:-57800} SCLANG=$dir/sclang \
    STRATA_LOSS_REPLY_PORT=${2:-} STRATA_ENGINE_CHECK_AREAS=voices \
    STRATA_ENGINE_CHECK_SCRIPT=$tree/test/command_loss/engine.scd ENGINE_CHECK_TIMEOUT=900 \
    test/run_engine_check.sh "$norns" > "$dir/engine-$1.log" 2>&1 &
  engine_pid=$!
  i=0
  while [ $i -lt 90 ] && [ ! -f "$dir/ready.txt" ]; do sleep 1; i=$((i + 1)); done
  [ -f "$dir/ready.txt" ] || { echo "the engine did not start: $dir/engine-$1.log" >&2; stop_engine; exit 1; }
  check_socket "$1" || { stop_engine; exit 1; }
}

# sclang's socket, measured: the kernel's rb for its port (ready.txt) must
# be what the shim set (STRATA_RCVBUF, even: the kernel doubles half of it).
# A machine whose rmem_max is below half of it, or a sclang the shim does
# not reach, gives another size, and the run stops rather than measure a
# socket the device does not have
check_socket() {
  port=$(head -n 1 "$dir/ready.txt")
  want=$(( ${STRATA_RCVBUF:-180224} / 2 * 2 ))
  got=$(ss -uamn "sport = :$port" 2>/dev/null | sed -n 's/.*skmem:([^)]*rb\([0-9]*\).*/\1/p' | head -n 1)
  echo "== socket $1: sclang's port $port holds ${got:-an unmeasured size} bytes (wanted $want)"
  [ "$got" = "$want" ] || { echo "sclang's socket is not $want bytes: no run on another size" >&2; return 1; }
}

for burst in tide cuts switches; do
  start_engine "$burst"
  python3 -I test/command_loss/send.py "$dir" "$dir/$burst-pre.tsv" "$dir/$burst.tsv" --label "$burst" > "$dir/result-$burst.txt"
  grep -E "^== |^voice |^voices: " "$dir/result-$burst.txt"
done
reply_port=${STRATA_LOSS_REPLY_PORT:-57813}
for burst in cuts switches; do
  start_engine "live-$burst" "$reply_port"
  ( ulimit -v 4000000; GATE_WINDOW=${LIVE_GATE_WINDOW:-0} STRATA_LOSS_REPLY_PORT=$reply_port \
    lua test/command_loss/live.lua "$dir" "$burst" ) > "$dir/result-live-$burst.txt" 2>&1
  grep -E "^== |^voice |^voices: " "$dir/result-live-$burst.txt"
done
stop_engine
