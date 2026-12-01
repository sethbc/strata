#!/bin/sh
# tools/factory/render.sh: render a factory sample from its SuperCollider
# script, headless (4.0 design, section 5).
#
#   tools/factory/render.sh <script.scd> <out.wav>
#   tools/factory/render.sh --all <key> <out dir>
#
# The first renders one script: sclang runs it with the output path and a
# temporary score path as its arguments (thisProcess.argv[0] and [1]); the
# script's Score.recordNRT writes the WAV and its action ends sclang. The
# second renders every tools/factory/render/<key>/<name>.scd to
# <out dir>/<name>.wav, in name order, and stops at the first failure.
#
# Exit 0 with a 48 kHz 16-bit WAV at <out.wav> and one line naming it, or a
# non-zero exit and one line saying why ("render failed: ..."): an ERROR in
# sclang's output (even when it exits 0, since sclang waits at its prompt
# after an error), no result within FACTORY_RENDER_TIMEOUT seconds (default
# 120; without stdbuf, as on macOS, an error is found only at the limit,
# so that line keeps sclang's output and names it), or an output that is
# missing or not a 48 kHz 16-bit WAV. <out.wav> is removed first, so a
# stale file never passes. sclang and its children are stopped with TERM,
# then KILL after GRACE_SECONDS; an INT or TERM to the runner stops them
# the same way and removes the run's temporary files. Needs sclang and lua
# (5.3, the tool's; it reads the WAV with lib/wav.lua) on the path, and no
# audio device: Score.recordNRT runs scsynth without one.

set -u

here=$(cd "$(dirname "$0")" && pwd)
lua_cmd=${LUA:-lua}
stdbuf_cmd=$(command -v stdbuf || command -v gstdbuf || true)
limit=${FACTORY_RENDER_TIMEOUT:-120}
grace=2  # GRACE_SECONDS: from TERM to KILL
temp_dir=${TMPDIR:-/tmp}
temp_dir=${temp_dir%/}
rate=48000
bits=16

usage() {
  echo "usage: tools/factory/render.sh <script.scd> <out.wav> | --all <key> <out dir>" >&2
  exit 2
}

case $limit in
  ''|*[!0-9]*) echo "render failed: FACTORY_RENDER_TIMEOUT must be a number of seconds, got \"$limit\"" >&2; exit 2 ;;
esac

# The PIDs of a process's children (POSIX ps)
child_pids() {
  ps -A -o pid= -o ppid= 2>/dev/null | awk -v parent="$1" '$2 == parent { print $1 }'
}

# A process and all its descendants, children first (the scsynth sclang
# started included)
tree_pids() {
  for child in $(child_pids "$1"); do tree_pids "$child"; done
  echo "$1"
}

# Whether process $1 runs (an ended one waiting to be reaped does not)
alive() {
  case $(ps -p "$1" -o stat= 2>/dev/null) in ''|*Z*) return 1 ;; esac
  return 0
}

# Stop process $1 and its descendants: TERM to each, then KILL to each still
# running grace seconds later, with whatever it started meanwhile. The tree
# is listed before the TERM: a wrapper that ends at once (a stdbuf that
# runs sclang as its child) would leave its children out of reach
stop_tree() {
  pids=$(tree_pids "$1")
  # shellcheck disable=SC2086
  kill $pids 2>/dev/null
  waited=0
  while :; do
    left=
    for pid in $pids; do alive "$pid" && left="$left $pid"; done
    [ -z "$left" ] && return 0
    [ "$waited" -ge "$grace" ] && break
    sleep 1
    waited=$((waited + 1))
  done
  for pid in $left; do
    # shellcheck disable=SC2046
    kill -KILL $(tree_pids "$pid") 2>/dev/null
  done
}

# An INT or TERM to the runner: sclang's tree stops, the run's own files go
sclang_pid=
score=
log=
out=
stop_on_signal() {
  trap '' INT TERM HUP
  [ -z "$sclang_pid" ] || stop_tree "$sclang_pid"
  for file in "$score" "$log" "$out"; do [ -z "$file" ] || rm -f -- "$file"; done
  echo "render failed: interrupted; sclang stopped" >&2
  exit 130
}
trap stop_on_signal INT TERM HUP

# An absolute path for $1, whose folder must exist
absolute() {
  folder=$(cd "$(dirname "$1")" 2>/dev/null && pwd) || return 1
  printf '%s/%s\n' "$folder" "$(basename "$1")"
}

# Render script $1 to $2; prints one line, returns 0 or 1
render_one() {
  script=$(absolute "$1") && [ -f "$script" ] || { echo "render failed: no script at $1" >&2; return 1; }
  out=$(absolute "$2") || { echo "render failed: no folder for $2" >&2; return 1; }
  command -v sclang >/dev/null 2>&1 || { echo "render failed: sclang is not on the path" >&2; return 1; }
  command -v "$lua_cmd" >/dev/null 2>&1 || { echo "render failed: $lua_cmd is not on the path" >&2; return 1; }
  rm -f -- "$out"
  score=$(mktemp "$temp_dir/factory-render-score.XXXXXX") || { echo "render failed: no temporary file" >&2; return 1; }
  log=$(mktemp "$temp_dir/factory-render-log.XXXXXX") || { rm -f -- "$score"; echo "render failed: no temporary file" >&2; return 1; }
  # sclang's output to a file is block buffered, which would hold an ERROR
  # line back while sclang waits at its prompt: line buffered where stdbuf is
  set --
  [ -n "$stdbuf_cmd" ] && set -- "$stdbuf_cmd" -oL -eL
  QT_QPA_PLATFORM=offscreen "$@" sclang "$script" "$out" "$score" > "$log" 2>&1 &
  sclang_pid=$!
  elapsed=0
  stopped=
  kept=
  while kill -0 "$sclang_pid" 2>/dev/null; do
    if grep -q "ERROR" "$log"; then
      stopped="sclang: $(grep "ERROR" "$log" | head -n 1)"
    elif [ "$elapsed" -ge "$limit" ]; then
      stopped="no result within $limit s; a script error may be the cause (sclang's output is kept in $log)"
      kept=$log
    fi
    if [ -n "$stopped" ]; then
      stop_tree "$sclang_pid"
      break
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  wait "$sclang_pid" 2>/dev/null
  status=$?
  sclang_pid=
  if [ -z "$stopped" ] && grep -q "ERROR" "$log"; then
    stopped="sclang: $(grep "ERROR" "$log" | head -n 1)"
  elif [ -z "$stopped" ] && [ "$status" -ne 0 ]; then
    stopped="sclang exited $status"
  fi
  rm -f -- "$score"
  [ -n "$kept" ] || rm -f -- "$log"
  score=
  log=
  if [ -z "$stopped" ]; then
    # one line from lib/wav.lua: "ok <frames> <channels> <peak>" or the reason
    checked=$("$lua_cmd" - "$here/lib/wav.lua" "$out" "$rate" "$bits" <<'LUA'
local wav = dofile(arg[1])
local info, reason = wav.info(arg[2])
if not info then print("not a WAV: " .. reason) return end
if info.rate ~= tonumber(arg[3]) or info.bits ~= tonumber(arg[4]) then
  print(string.format("%d Hz %d-bit, not %s Hz %s-bit", info.rate, info.bits, arg[3], arg[4])) return
end
if info.frames < 1 then print("no frames") return end
print(string.format("ok %d %d %.4f", info.frames, info.channels, info.peak))
LUA
)
    case $checked in
      ok\ *) set -- $checked
             echo "rendered $out: $2 frames, $3 channels, peak $4"
             out=
             return 0 ;;
      *) stopped="$out: ${checked:-could not be read}" ;;
    esac
  fi
  rm -f -- "$out"
  out=
  echo "render failed: $stopped" >&2
  return 1
}

if [ "${1:-}" = "--all" ]; then
  [ $# -eq 3 ] || usage
  key=$2
  case $key in ''|*[!A-Za-z0-9_-]*) echo "render failed: not a set key: $key" >&2; exit 2 ;; esac
  [ -d "$here/render/$key" ] || { echo "render failed: no scripts at tools/factory/render/$key" >&2; exit 1; }
  mkdir -p -- "$3" || { echo "render failed: cannot make $3" >&2; exit 1; }
  found=
  for script in "$here/render/$key"/*.scd; do
    [ -f "$script" ] || continue
    found=1
    render_one "$script" "$3/$(basename "$script" .scd).wav" || exit 1
  done
  [ -n "$found" ] || { echo "render failed: no scripts at tools/factory/render/$key" >&2; exit 1; }
  exit 0
fi

[ $# -eq 2 ] || usage
render_one "$1" "$2" || exit 1
