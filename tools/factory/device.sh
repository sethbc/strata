#!/bin/sh
# tools/factory/device.sh: the factory sets' device helper (4.0 design
# section 6), a thin wrapper over ssh and rsync run from a workstation.
#
#   tools/factory/device.sh [<host>] <command> ...
#
# The host is the first argument, else $STRATA_NORNS_HOST; it is never
# written into the repository. The device's user is $STRATA_NORNS_USER,
# else norns' own user we (a plain name, checked), and every path on
# it is under one of three folders of its home: dust/code/strata,
# dust/data/strata (with its kept copy dust/data/strata-kept-<date>) and
# dust/audio/strata (its factory/ and save_latency.lua's save-latency/). A
# path outside them is an error before ssh runs, and the one recursive
# delete is mirror(), below. See
# docs/notes/tools/factory-device.md.

set -eu

usage() {
  cat >&2 <<'EOF'
usage: tools/factory/device.sh [<host>] <command> ...  (the host, else $STRATA_NORNS_HOST)
  push <commit> [--drafts <dir>]    the commit's export to dust/code/strata, the drafts as its factory/
  restart                           restart norns-jack, norns-sclang and norns-main, and wait until all are up
  pull <pset number> <out dir>      a PSET's files to <out dir>/data/, its audio to <out dir>/audio/
  run lua|sc [--wait <s>] <text>    a line to matron (5555) or sclang (5556), the reply printed
  run lua|sc [--wait <s>] --file <path>
  take-saves <new dir>              save_latency.lua's WAVs copied to <new dir>, then removed from the device
  set-aside                         the script ended, dust/data/strata renamed to dust/data/strata-kept-<YYYY-MM-DD>
  restore                           the script ended, a first run's dust/data/strata removed, today's
                                    kept folder renamed back
  restore --kept <YYYY-MM-DD>       an earlier day's: dust/data/strata listed, and the value to confirm with
  restore --kept <YYYY-MM-DD> --confirm <value> [--copy-to <new dir>]
                                    dust/data/strata copied to the workstation and checked, then restored
EOF
  exit 2
}

die() {
  printf 'device.sh: %s\n' "$*" >&2
  exit 1
}

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)

# What a first run writes in dust/data/strata: test/unit/factory_device_test.lua
# runs a first run on the test stubs for a minute, then its cleanup, and
# requires restore to accept every name it finds; notes.data and
# performance.data a probe saw too, and pset-last.txt and strata.pmap are
# norns' own. The peaks files buf1.peaks to buf8.peaks are added by hand
# too: the engine writes them (StrataWaveform.sc) and rebuilds each at
# every load into its slot, so they hold nothing of the player's. Files,
# then folders (a folder's own contents are files too)
FIRST_RUN_FILES="scenes.data factory.data samples.data buffers.data gestures.data io.data macros.data matrix.data
  sequences.data notes.data performance.data performance_active.data pset-last.txt strata.pmap
  buf1.peaks buf2.peaks buf3.peaks buf4.peaks buf5.peaks buf6.peaks buf7.peaks buf8.peaks"
FIRST_RUN_FOLDERS="tunings"
# What the script's own code can write into the data folder in a session
# (#1389, #1385): the backups .bak and .bak.2 to .bak.9 (DATA_FILES.backups)
# of each data file it sets aside, scenes.data's .kept and .kept.2 to .kept.9
# (SCENE_LOAD.kept_suffix) and a load's give-way's scenes.data.bak.dropped;
# restore of today's kept folder lists and removes each by name (an earlier
# day's refuses them: they may be the player's), and a test compares the
# names with the script's constants and scans lib/ for a data file or
# backup suffix this list lacks
SESSION_FILES="scenes.data.bak.dropped"
for session_base in scenes.data buffers.data samples.data notes.data factory.data voices.data gestures.data \
  sequences.data matrix.data macros.data grids.data io.data; do
  SESSION_FILES="$SESSION_FILES $session_base.bak"
  for session_number in 2 3 4 5 6 7 8 9; do
    SESSION_FILES="$SESSION_FILES $session_base.bak.$session_number"
  done
done
SESSION_FILES="$SESSION_FILES scenes.data.kept"
for session_number in 2 3 4 5 6 7 8 9; do
  SESSION_FILES="$SESSION_FILES scenes.data.kept.$session_number"
done
# matron's answer to the clear, and the seconds the clear may take (the
# script's cleanup writes its files)
CLEAR_MARK="strata-device: script="
CLEAR_SECONDS=30
# A folder's contents, a line each, sorted: "dir <path>", "other <path>"
# (neither a file nor a folder) and each file's cksum (CRC, bytes, path).
# Run in the folder, on the device and on the workstation alike (POSIX
# find, printf, cksum and sort): two folders hold the same when their
# listings are equal
CONTENT_LISTING='{ find . -mindepth 1 -type d -exec printf "dir %s\n" {} +;
  find . -mindepth 1 ! -type d ! -type f -exec printf "other %s\n" {} +;
  find . -type f -exec cksum {} +; } | LC_ALL=C sort'
# Where an earlier day's restore copies dust/data/strata by default: a new
# folder under this, named for the host and the time
COPIES_FOLDER=strata-device-copies
# sclang's answer to whether the engine is freed (Crone.engine is nil once
# its deinit has run: norns' Script.clear only sends /engine/free), how
# many times it is asked, a second apart, and how many times the data
# folder is looked at, a second apart, for an engine write's .part
ENGINE_MARK="strata-device: engine="
ENGINE_TRIES=10
PART_TRIES=5
# The wait instead of sclang's answer when it cannot be read (its text was
# read from norns' source, never seen on a device): Crone's deinit frees
# the engine's OSC commands, runs Strata's free (nodes and buffers freed,
# the mover's FIFO closed: no wait in it) and one server sync, well under a
# second, and the mover's last renames end within peaksMoverTimeout (1 s,
# its subprocess fallback); 5 s is several times both, and the .part check
# after it still decides
ENGINE_FALLBACK_SECONDS=5
# How much of an unreadable answer the fallback's line shows
ANSWER_SHOWN=160
# test/hardware/save_latency.lua's saves (#1276), which take-saves empties
SAVES_FOLDER=dust/audio/strata/save-latency
# restart (#1381): the services it restarts, in the order norns starts them
# (norns-sclang and norns-main both come After= and Require= norns-jack:
# image/config/etc/systemd/system/ in norns' source), and the seconds it
# waits, inside its one ssh session, for matron's and sclang's REPLs to
# answer and scsynth to be a JACK client connected to crone: jackd's own
# start waits up to 10 s (jack_wait -t 10), scsynth's boot a few seconds,
# and norns-main's restarts are 500 ms apart; 90 s is several times the
# whole, and only a norns that fails waits it out
RESTART_SERVICES="norns-jack norns-sclang norns-main"
RESTART_SECONDS=90
# How long each REPL's answer is waited for in one poll, and its mark
REPL_POLL_SECONDS=2
UP_MARK="strata-device: up="

is_command() {
  case $1 in push | restart | pull | run | take-saves | set-aside | restore) return 0 ;; esac
  return 1
}

if [ $# -ge 1 ] && ! is_command "$1"; then
  host=$1
  shift
else
  host=${STRATA_NORNS_HOST:-}
fi
[ -n "$host" ] && [ $# -ge 1 ] || usage
case $host in
  -* | *[!A-Za-z0-9._-]*) die "not a host name: $host" ;;
esac
# The device's user: $STRATA_NORNS_USER, else we (every norns image runs
# matron, sclang and JACK as we); a plain name, so it can be no ssh option
user=${STRATA_NORNS_USER:-we}
case $user in
  [!a-z_]* | *[!a-z0-9_-]*) die "not a user name: $user" ;;
esac
command=$1
shift

newline='
'

# A remote path (from the device's home folder) checked: under one of the
# three folders, with no . or .. segment, no empty segment and no newline;
# anything else ends the script
check_path() {
  case $1 in *"$newline"*) die "refusing a path with a newline: outside the three folders" ;; esac
  case "/$1/" in
    */./* | */../* | *//*) die "refusing $1: outside the three folders" ;;
  esac
  case $1 in
    dust/code/strata | dust/code/strata/* | dust/data/strata | dust/data/strata/*) return 0 ;;
    dust/audio/strata/factory | dust/audio/strata/factory/*) return 0 ;;
    dust/audio/strata/save-latency | dust/audio/strata/save-latency/*) return 0 ;;
    dust/data/strata-kept-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) return 0 ;;
    dust/data/strata-kept-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/*) return 0 ;;
  esac
  die "refusing $1: outside the three folders (dust/code/strata, dust/data/strata and its kept copy, dust/audio/strata/factory and save-latency)"
}

# A word quoted for the device's shell
q() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# A command run on the device, from its home folder (built only from checked paths)
remote() {
  ssh -n -o BatchMode=yes "$user@$host" "$1"
}

# This run's scratch folders on the workstation: work, and empty (the
# source a folder is emptied from)
work=""
empty=""
cleanup_work() {
  if [ -n "$work" ] && [ -d "$work" ]; then
    mirror "$empty" "$work" > /dev/null 2>&1 || true
    rmdir -- "$work" 2> /dev/null || true
  fi
  if [ -n "$empty" ]; then rmdir -- "$empty" 2> /dev/null || true; fi
}
make_work() {
  empty=$(mktemp -d "${TMPDIR:-/tmp}/strata-device-empty.XXXXXX")
  work=$(mktemp -d "${TMPDIR:-/tmp}/strata-device.XXXXXX")
  trap cleanup_work EXIT
  trap 'exit 130' INT TERM
}

# The one recursive delete (GUARDED_RECURSIVE_DELETES in
# test/unit/structure_test.lua): mirror <source> <target> [rsync options]
# makes the folder target hold exactly what source holds, deleting whatever
# else it held. target is push's dust/code/strata or its factory/, a pushed
# draft's installed audio dust/audio/strata/factory/<key>-<version>, or
# this run's own scratch folder; any other is an error, and so is a source
# that is not a named folder (an empty name would make it /)
mirror() {
  source=$1
  target=$2
  shift 2
  case $source in '' | / | *:*) die "refusing to mirror from '$source'" ;; esac
  [ -d "$source" ] || die "refusing to mirror from $source: not a folder"
  case $target in
    "$user@$host:dust/code/strata" | "$user@$host:dust/code/strata/factory") ;;
    "$user@$host:dust/audio/strata/factory/"*)
      name=${target#"$user@$host:dust/audio/strata/factory/"}
      case $name in '' | */* | . | ..) die "refusing to delete $target" ;; esac
      ;;
    *)
      [ -n "$work" ] && [ "$target" = "$work" ] || die "refusing to delete $target"
      ;;
  esac
  case $target in "$user@$host:"*) check_path "${target#"$user@$host:"}" ;; esac
  rsync -rlpt --delete "$@" -- "$source/" "$target/"
}

# A remote folder's presence: yes or no; an error (a failed ssh, any other
# answer) ends the script, naming the folder
remote_folder() {
  answer=$(remote "if [ -d $(q "$1") ]; then echo yes; else echo no; fi") || answer=""
  case $answer in
    yes | no) printf '%s\n' "$answer" ;;
    *) die "could not ask the device whether $1 is there" ;;
  esac
}

# A path on the workstation rsync is given: one holding a colon would be
# read as host:path
check_local() {
  case $1 in *:*) die "refusing $1: a path holding a colon, which rsync reads as a host" ;; esac
}

# A folder on the workstation a copy from the device is made in, checked
# before anything reaches the device: no colon, outside every working tree
# of the repository (git worktree list: the main checkout and each worktree,
# physical paths), new (never a folder a run made before), in a folder that
# is there
check_new_folder() {
  check_local "$1"
  [ ! -e "$1" ] && [ ! -L "$1" ] || die "$1 is already there: name a new folder; nothing was touched"
  parent=$(dirname -- "$1")
  [ -d "$parent" ] || die "no folder $parent to make the copy in; nothing was touched"
  parent=$(cd -P -- "$parent" && pwd -P)
  # in a repository, git must list its working trees (a failure refuses);
  # with no repository around the script (an exported copy) there is none
  # to protect but the script's own folder
  inside=$(git -C "$repo" rev-parse --git-dir 2>&1) && inside=yes || {
    case $inside in
      *"not a git repository"*) inside=no ;;
      *) die "could not tell whether $repo is a repository ($(printf '%s' "$inside" | head -n 1)); nothing was touched" ;;
    esac
  }
  trees=$repo
  if [ "$inside" = yes ]; then
    listing=$(git -C "$repo" worktree list --porcelain 2>&1) ||
      die "could not list the repository's working trees to keep the copy out of them ($(printf '%s' "$listing" | head -n 1)); nothing was touched"
    trees=$(printf '%s\n' "$listing" | sed -n 's/^worktree //p')
    [ -n "$trees" ] || die "git listed no working tree of the repository; nothing was touched"
  fi
  while IFS= read -r tree <&3; do
    [ -d "$tree" ] || continue
    tree=$(cd -P -- "$tree" && pwd -P)
    case "$parent/" in
      "$tree"/*) die "$1 is inside a working tree of the repository ($tree): name a folder outside it; nothing was touched" ;;
    esac
  done 3<< EOF
$trees
EOF
}

# The running script ended through matron's REPL, so its cleanup writes into
# the folder it was loaded from and nothing writes after: norns.script.clear()
# and then matron's norns.state.name, which must be none. A REPL that does
# not answer, or a script still loaded, ends the script before anything is
# touched. Then the engine settled (settle_engine, given $1)
end_script() {
  answer=$(python3 "$here/repl.py" "$host" 5555 lua --wait "$CLEAR_SECONDS" --until "$CLEAR_MARK" \
    "--text=norns.script.clear(); print(\"strata-device: \" .. \"script=\" .. tostring(norns.state.name))" 2>&1) || true
  loaded=$(printf '%s\n' "$answer" | sed -n "s/^$CLEAR_MARK//p" | tail -n 1)
  case $loaded in
    none) echo "the running script ended (norns.script.clear())" ;;
    '') die "matron's REPL did not answer the clear within $CLEAR_SECONDS s; nothing was touched" ;;
    *) die "a script is still loaded after the clear ($loaded); nothing was touched" ;;
  esac
  settle_engine "${1:-}"
}

# A by-hand removal of one file of dust/data/strata, as the maintainer types it
removal_line() {
  printf '  ssh %s "rm -- %s"\n' "$user@$host" "$(q "dust/data/strata/$1")"
}

# norns' Script.clear frees the engine asynchronously (it sends
# /engine/free to sclang, whose deinit runs after matron has answered), and
# a peaks file the engine staged as a .part is renamed by its mover after
# that: so before a rename or a listing, sclang's Crone.engine must be nil:
# an answer read as false after ENGINE_TRIES ends the script, touching
# nothing; one that cannot be read (no reply, a refused connection, other
# text) is shown in one line and replaced by ENGINE_FALLBACK_SECONDS of
# waiting. Then, either way, dust/data/strata must hold no .part: one that
# stays ends the script, named with its removal, when $1 is refuse-parts
# (set-aside), and is left to restore's listing otherwise, which refuses it
# with the rest of what no first run writes
settle_engine() {
  tries=0
  while :; do
    answer=$(python3 "$here/repl.py" "$host" 5556 sc --wait 5 --until "$ENGINE_MARK" \
      "--text=postln(\"strata-device: \" ++ \"engine=\" ++ Crone.engine.isNil)" 2>&1) || true
    freed=$(printf '%s\n' "$answer" | sed -n "s/^$ENGINE_MARK//p" | tail -n 1)
    case $freed in
      true) break ;;
      false)
        tries=$((tries + 1))
        [ "$tries" -lt "$ENGINE_TRIES" ] ||
          die "sclang answers that the engine is still there after $ENGINE_TRIES questions a second apart (Crone.engine.isNil: false); nothing was touched"
        sleep 1
        ;;
      *)
        # plain text only: newlines as |, every other byte that is no
        # printable ASCII (CR, ESC, UTF-8) as ?
        shown=$(printf '%s' "$answer" | tr '\n' '|' | LC_ALL=C tr -c ' -~' '?' | cut -c "1-$ANSWER_SHOWN")
        echo "sclang's answer about the engine could not be read (received: \"$shown\"); waiting $ENGINE_FALLBACK_SECONDS s instead"
        sleep "$ENGINE_FALLBACK_SECONDS"
        break
        ;;
    esac
  done
  tries=0
  while :; do
    parts=$(remote 'if [ -d dust/data/strata ]; then cd dust/data/strata && find . -mindepth 1 -name "*.part" -print | sed "s|^\./||"; fi') ||
      die "could not look for an engine write's .part in dust/data/strata; nothing was touched"
    [ -n "$parts" ] || break
    tries=$((tries + 1))
    if [ "$tries" -ge "$PART_TRIES" ]; then
      if [ "$1" != refuse-parts ]; then
        echo "the engine is freed; dust/data/strata still holds an engine write's .part"
        return 0
      fi
      {
        echo "dust/data/strata still holds an engine write's .part, left by a write cut short; nothing was touched."
        echo "Remove each by hand, then run the command again:"
        printf '%s\n' "$parts" | while IFS= read -r part; do removal_line "$part"; done
      } >&2
      exit 1
    fi
    sleep 1
  done
  echo "the engine is freed, and no write of its is left in dust/data/strata"
}

# The sets an index.data lists, "<key> <version>" a line (data_files'
# text: each table after its "-- Table:" line, its keys sorted, so a set's
# ["key"] comes before its ["version"]); the file is read, never run
index_sets() {
  awk '
    function flush() { if (key != "") print key " " version; key = ""; version = "" }
    /^-- Table:/ { flush(); next }
    /^ *\["key"\]="/ { key = $0; sub(/^ *\["key"\]="/, "", key); sub(/",$/, "", key) }
    /^ *\["version"\]=/ { version = $0; sub(/^ *\["version"\]=/, "", version); sub(/,$/, "", version) }
    END { flush() }
  ' "$1"
}

# push <commit> [--drafts <dir>]
push() {
  [ $# -ge 1 ] || usage
  commit=$1
  shift
  drafts=""
  if [ $# -gt 0 ]; then
    [ $# -eq 2 ] && [ "$1" = --drafts ] || usage
    drafts=$2
  fi
  case $commit in
    '' | -* | *[!A-Za-z0-9._/~^-]*) die "not a commit: $commit" ;;
  esac
  sets=""
  if [ -n "$drafts" ]; then
    check_local "$drafts"
    [ -f "$drafts/index.data" ] || die "no index.data in $drafts"
    sets=$(index_sets "$drafts/index.data")
    [ -n "$sets" ] || die "$drafts/index.data lists no set"
    while read -r key version <&3; do
      check_path "dust/audio/strata/factory/$key-$version"
      case $version in '' | *[!0-9]*) die "set $key: no whole version in $drafts/index.data" ;; esac
      case $key in '' | */* | *[!A-Za-z0-9_-]*) die "set $key: not a set's key" ;; esac
    done 3<< EOF
$sets
EOF
  fi
  make_work
  mkdir "$work/export"
  git -C "$repo" archive --format=tar "$commit" > "$work/export.tar" || die "git archive $commit failed"
  tar -x -f "$work/export.tar" -C "$work/export"
  if [ -n "$drafts" ]; then
    mirror "$work/export" "$user@$host:dust/code/strata" --checksum --exclude=/.git --exclude=/factory
    # a build's leftover .<key>.old or .<key>.new is no draft
    mirror "$drafts" "$user@$host:dust/code/strata/factory" --checksum --exclude='/.*'
  else
    mirror "$work/export" "$user@$host:dust/code/strata" --checksum --exclude=/.git
  fi
  echo "pushed $commit to dust/code/strata${drafts:+, with $drafts as its factory folder}"
  if [ -n "$sets" ]; then
    while read -r key version <&3; do
      installed="dust/audio/strata/factory/$key-$version"
      there=$(remote_folder "$installed") || die "the installed copy $installed may be stale: remove it before loading the set"
      if [ "$there" = yes ]; then
        mirror "$empty" "$user@$host:$installed"
        remote "rmdir -- $(q "$installed")" || die "could not remove the emptied $installed"
        echo "removed the installed copy $installed"
      fi
    done 3<< EOF
$sets
EOF
  fi
}

# What restart runs on the device, after its settings (restart() puts
# them first): the three services stopped (matron, sclang, JACK) and
# started (JACK, sclang, matron), then, polling about once a second (the
# bound is checked after each whole poll, so the last one may overrun it by
# its own length), matron's and sclang's REPLs asked through repl.py's own text run
# by the device's python3 against 127.0.0.1 (0: answered, 4: refused, 3:
# took the connection but no answer) and jack_lsp -c read for scsynth's
# ports and the four connections Crone.finishBoot makes with crone's. All
# three in one poll: exit 0; at the bound: exit 4, a line for each that is
# not up and the services' states. Exit 5: nothing restarted (a tool
# missing); 1: systemctl failed, with each unit's state: a failed stop
# still starts them and waits, and then fails (one that kept running did
# not restart); a failed start ends it
RESTART_SCRIPT='
for tool in python3 jack_lsp; do
  command -v "$tool" > /dev/null 2>&1 || { echo "the device has no $tool to check the restart with; nothing was restarted"; exit 5; }
done
stop_order=""
for unit in $services; do stop_order="$unit${stop_order:+ }$stop_order"; done
deadline=$(( $(date +%s) + seconds ))
states() {
  for unit in $services; do printf "  %s: %s\n" "$unit" "$(systemctl is-active "$unit" 2> /dev/null)"; done
}
stopped=yes
if ! sudo systemctl stop $stop_order; then
  stopped=""
  echo "systemctl could not stop $stop_order; the units now:"
  states
  echo "starting them all the same, and waiting for them in this session"
fi
sudo systemctl reset-failed $stop_order > /dev/null 2>&1 || true
if ! sudo systemctl start $services; then
  echo "systemctl could not start $services; the units now:"
  states
  exit 1
fi
ask() {
  python3 -c "$repl" 127.0.0.1 "$1" "$2" --wait "$poll" --until "$mark" "--text=$3" > /dev/null 2>&1
  case $? in
    0) ;;
    4) missing="$missing$4 refused the connection: nothing listens on it$newline" ;;
    3) missing="$missing$4 took the connection but did not answer within $poll s$newline" ;;
    *) missing="$missing$4 took the connection but the exchange failed$newline" ;;
  esac
}
newline="
"
while :; do
  missing=""
  ask 5555 lua "print(\"strata-device: \" .. \"up=\" .. \"matron\")" "matron'"'"'s REPL (port 5555)"
  ask 5556 sc "postln(\"strata-device: \" ++ \"up=\" ++ \"sclang\")" "sclang'"'"'s REPL (port 5556)"
  ports=$(jack_lsp -c 2> /dev/null | awk "/^[^ \t]/ { port = \$0; print port; next } { sub(/^[ \t]+/, \"\"); print port \" \" \$0 }")
  if ! printf "%s\n" "$ports" | grep -q "^SuperCollider:"; then
    missing="${missing}scsynth is no JACK client: jack_lsp lists no SuperCollider port$newline"
  else
    for pair in "crone:output_5 SuperCollider:in_1" "crone:output_6 SuperCollider:in_2" \
      "SuperCollider:out_1 crone:input_5" "SuperCollider:out_2 crone:input_6"; do
      if ! printf "%s\n" "$ports" | grep -qx "$pair"; then
        missing="${missing}scsynth'"'"'s ports are not connected to crone'"'"'s (jack_lsp -c lists no ${pair% *} to ${pair#* })$newline"
        break
      fi
    done
  fi
  if [ -z "$missing" ]; then
    echo "matron, sclang and scsynth are up"
    [ -n "$stopped" ] && exit 0
    echo "but the stop failed: a unit it could not stop kept running and did not restart (an engine change may not be loaded)"
    exit 1
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "not up within $seconds s of the restart:"
    printf "%s" "$missing" | sed "s/^/  /"
    states
    exit 4
  fi
  sleep 1
done
'

# restart (#1381): JACK restarted with sclang and matron, and the wait for
# all three, in one ssh session, so that the session's end (an SSH logout
# removes the user's IPC on a norns: docs/notes/tools/factory-device.md)
# cannot take the new jackd's shared memory before its clients connect
restart() {
  [ $# -eq 0 ] || usage
  settings="services=$(q "$RESTART_SERVICES"); seconds=$RESTART_SECONDS; poll=$REPL_POLL_SECONDS; mark=$(q "$UP_MARK")"
  settings="$settings; repl=$(q "$(cat "$here/repl.py")")"
  status=0
  answer=$(remote "$settings$newline$RESTART_SCRIPT") || status=$?
  case $status in
    0)
      printf '%s\n' "$answer"
      echo "restarted $RESTART_SERVICES; the script loads again from SELECT or maiden"
      ;;
    255) die "the connection to the device failed during the restart, so its services' state is not known: run restart again" ;;
    5) die "$answer" ;;
    *)
      printf '%s\n' "$answer" >&2
      die "restart did not leave a working norns (exit $status): see above; a reboot of the norns clears it (SYSTEM > RESTART restarts no jackd)"
      ;;
  esac
}

# pull <pset number> <out dir>
pull() {
  [ $# -eq 2 ] || usage
  number=$1
  out=$2
  case $number in
    [1-9] | 0[1-9] | [1-9][0-9]) ;;
    *) die "not a PSET number (1 to 99): $number" ;;
  esac
  nn=$(printf '%02d' "${number#0}")
  base="dust/data/strata/strata-$nn"
  files="$base.pset $base.scenes.data $base.macros.data $base.matrix.data $base.gestures.data $base.sequences.data
    dust/data/strata/performance_active.data"
  # the script writes these only on a change or at its cleanup, and pack
  # takes a data folder without them (no samples: the defaults; no
  # buffers.data: refused only for a PSET that loads audio)
  optional="dust/data/strata/samples.data dust/data/strata/buffers.data"
  for file in $files $optional; do check_path "$file"; done
  check_local "$out"
  if [ -e "$out/data" ] || [ -e "$out/audio" ]; then die "$out already holds data/ or audio/: pull into a new folder"; fi
  present=$(remote "for f in $(for file in $optional; do printf '%s ' "$(q "$file")"; done); do if [ -f \"\$f\" ]; then printf '%s\\n' \"\$f\"; fi; done") ||
    die "could not ask the device which of samples.data and buffers.data it holds"
  mkdir -p "$out/data" "$out/audio"
  for file in $optional; do
    case "$newline$present$newline" in
      *"$newline$file$newline"*) files="$files $file" ;;
      *) echo "no ${file##*/} on the device (the script has written none yet): pulled without it" ;;
    esac
  done
  for file in $files; do
    rsync -st -- "$user@$host:$file" "$out/data/" || die "could not copy $file"
  done
  # the audio the PSET's buffer lines name: every one checked before any is copied
  wanted=""
  lines=$(sed -n 's/^"buf[0-9][0-9]*_file":[[:space:]]*//p' "$out/data/strata-$nn.pset" | tr -d '\r')
  while IFS= read -r value <&3; do
    case $value in '' | - | */) continue ;; esac
    case $value in
      "/home/$user/dust/audio/strata/factory/"?*) relative=${value#"/home/$user/dust/audio/"} ;;
      *) die "a buffer line names $value, outside dust/audio/strata/factory: no audio pulled" ;;
    esac
    check_path "dust/audio/$relative"
    wanted="$wanted$relative$newline"
  done 3<< EOF
$lines
EOF
  wanted=$(printf '%s' "$wanted" | sort -u)
  while IFS= read -r relative <&3; do
    [ -n "$relative" ] || continue
    mkdir -p "$out/audio/$(dirname "$relative")"
    rsync -st -- "$user@$host:dust/audio/$relative" "$out/audio/$relative" || die "could not copy dust/audio/$relative"
    echo "pulled dust/audio/$relative"
  done 3<< EOF
$wanted
EOF
  echo "pulled PSET $nn to $out/data/"
}

# run lua|sc [--wait <seconds>] <text> | --file <path>
run() {
  [ $# -ge 2 ] || usage
  case $1 in
    lua) port=5555 ;;
    sc) port=5556 ;;
    *) usage ;;
  esac
  language=$1
  shift
  wait=2
  if [ "$1" = --wait ]; then
    [ $# -ge 3 ] || usage
    wait=$2
    shift 2
  fi
  case $wait in '' | *[!0-9.]*) die "not a number of seconds: $wait" ;; esac
  if [ "$1" = --file ]; then
    [ $# -eq 2 ] || usage
    [ -f "$2" ] || die "no file $2"
    set -- "--file=$2"
  else
    [ $# -eq 1 ] || usage
    set -- "--text=$1"
  fi
  python3 "$here/repl.py" "$host" "$port" "$language" --wait "$wait" "$@"
}

# take-saves <new dir>: test/hardware/save_latency.lua's WAVs (in
# SAVES_FOLDER, a folder only it writes) copied to a new folder on the
# workstation, the copy checked, then each removed by name, and the folder
# with rmdir: never a recursive delete. A .part (a save still written) or
# anything but a WAV refuses, touching nothing
take_saves() {
  [ $# -eq 1 ] || usage
  out=$1
  check_new_folder "$out"
  check_path "$SAVES_FOLDER"
  names=$(remote "if [ -d $(q "$SAVES_FOLDER") ]; then cd $(q "$SAVES_FOLDER") && find . -mindepth 1 -print | sed 's|^\./||'; fi") ||
    die "could not list $SAVES_FOLDER; nothing was touched"
  [ -n "$names" ] || die "no WAV in $SAVES_FOLDER to take; nothing was touched"
  wavs=""
  while IFS= read -r name <&3; do
    case $name in
      */* | .* | *[!A-Za-z0-9._-]*) die "$SAVES_FOLDER holds $name, which no save names; nothing was touched" ;;
      *.wav) check_path "$SAVES_FOLDER/$name"; wavs="$wavs $name" ;;
      *.part)
        {
          echo "device.sh: $SAVES_FOLDER holds $name, a save still written or left by one cut short; nothing was touched."
          echo "Wait for a running save to end; a crashed one's is never swept (the engine sweeps only audio/strata/ itself"
          echo "and its scratch folder): remove it by hand, then take again:"
          printf '  ssh %s "rm -- %s"\n' "$user@$host" "$(q "$SAVES_FOLDER/$name")"
        } >&2
        exit 1
        ;;
      *) die "$SAVES_FOLDER holds $name, not a finished save; nothing was touched" ;;
    esac
  done 3<< EOF
$names
EOF
  mkdir -- "$out" || die "could not make $out; nothing was touched"
  for name in $wavs; do
    rsync -st -- "$user@$host:$SAVES_FOLDER/$name" "$out/" || die "could not copy $SAVES_FOLDER/$name to $out, so nothing was removed"
  done
  # the copies' cksums, compared again on the device in the removal's own command
  # shellcheck disable=SC2086 # the names are checked words
  sums=$(cd -- "$out" && cksum -- $wavs | LC_ALL=C sort) || die "could not read the copies in $out, so nothing was removed"
  removal="set -e; now=\$(cd $(q "$SAVES_FOLDER") && cksum --$wavs | LC_ALL=C sort); [ \"\$now\" = $(q "$sums") ] || exit 3"
  for name in $wavs; do removal="$removal; rm -f -- $(q "$SAVES_FOLDER/$name")"; done
  # what arrived after the copy stays, and is named
  removal="$removal; if ! rmdir -- $(q "$SAVES_FOLDER") 2> /dev/null; then cd $(q "$SAVES_FOLDER") && find . -mindepth 1 -print | sed 's|^\\./||'; fi"
  status=0
  left=$(remote "$removal") || status=$?
  case $status in
    0) ;;
    3) die "a WAV in $SAVES_FOLDER differs from its copy in $out, so nothing was removed" ;;
    *) die "the removal in $SAVES_FOLDER failed (exit $status): the copies are in $out; list the folder before taking again" ;;
  esac
  echo "took save_latency.lua's WAVs to $out:$(printf ' %s' $wavs)"
  if [ -n "$left" ]; then
    echo "left on the device in $SAVES_FOLDER (arrived after the copy; take again for them):"
    printf '%s\n' "$left" | sed 's/^/  /'
  fi
}

# The kept folders on the device, a line each
kept_folders() {
  remote 'for k in dust/data/strata-kept-*; do if [ -e "$k" ]; then printf "%s\n" "$k"; fi; done'
}

# set-aside
set_aside() {
  [ $# -eq 0 ] || usage
  kept="dust/data/strata-kept-$(date +%Y-%m-%d)"
  check_path dust/data/strata
  check_path "$kept"
  found=$(kept_folders) || die "could not list the kept folders on the device; nothing was set aside"
  [ -z "$found" ] || die "a kept folder exists already: $found (restore it first)"
  there=$(remote_folder dust/data/strata) || exit 1
  [ "$there" = yes ] || die "no dust/data/strata to set aside"
  end_script refuse-parts
  rename_status=0
  remote "if [ -e $(q "$kept") ]; then exit 1; fi; mv -- dust/data/strata $(q "$kept")" || rename_status=$?
  if [ "$rename_status" -eq 255 ]; then
    # the connection dropped: the rename may have gone through, its reply
    # lost (#1919), so the device is asked again, as restore's rename back
    state=$(remote "if [ -d $(q "$kept") ] && [ ! -e dust/data/strata ]; then echo moved; elif [ -d dust/data/strata ] && [ ! -e $(q "$kept") ]; then echo in-place; else echo neither; fi" 2> /dev/null) || state=""
    case $state in
      moved) echo "the connection dropped as dust/data/strata was renamed, but the rename went through" ;;
      in-place) die "the connection dropped before dust/data/strata was renamed; nothing was set aside" ;;
      *) die "the connection dropped during the rename of dust/data/strata to $kept, and the device $([ -n "$state" ] && echo "answered neither as renamed nor as in place" || echo "could not be asked again"): the state is unknown. Look for $kept on the device: if it is there and dust/data/strata is not, the data is set aside, and restore must run before the session ends" ;;
    esac
  elif [ "$rename_status" -ne 0 ]; then
    die "could not rename dust/data/strata to $kept; nothing was set aside"
  fi
  echo "dust/data/strata set aside as $kept; run restore before the session ends"
  echo "the preset reload measurement takes this folder's name: strata_file(<scenes>, \"${kept##*/}\")"
}

# A date as set-aside names a kept folder: YYYY-MM-DD
check_date() {
  case $1 in
    [0-9][0-9][0-9][0-9]-0[1-9]-0[1-9] | [0-9][0-9][0-9][0-9]-0[1-9]-[12][0-9] | [0-9][0-9][0-9][0-9]-0[1-9]-3[01]) ;;
    [0-9][0-9][0-9][0-9]-1[0-2]-0[1-9] | [0-9][0-9][0-9][0-9]-1[0-2]-[12][0-9] | [0-9][0-9][0-9][0-9]-1[0-2]-3[01]) ;;
    *) die "not a date (YYYY-MM-DD): $1" ;;
  esac
}

# A failure of restore after it began to change things: what happened, and
# that the kept folder still holds the data set aside
restore_failed() {
  printf 'device.sh: restore stopped: %s\n%s still holds the data set aside; run restore again.\n' "$1" "$kept" >&2
  if [ -n "${copied_to:-}" ]; then printf 'The copy of dust/data/strata is at %s.\n' "$copied_to" >&2; fi
  exit 1
}

# Whether "<type> <name>" (find's %y %P) is something a first run writes
first_run_entry() {
  kind=${1%% *}
  name=${1#* }
  case $kind in
    f) allowed=$FIRST_RUN_FILES
       if [ -z "$earlier" ]; then allowed="$allowed $SESSION_FILES"; fi ;;
    d) allowed=$FIRST_RUN_FOLDERS ;;
    *) return 1 ;;
  esac
  for allowed_name in $allowed; do
    [ "$name" = "$allowed_name" ] && return 0
  done
  return 1
}

# dust/data/strata's contents (CONTENT_LISTING), or nothing when it is not
# there; a failed ssh ends the script
data_contents() {
  remote "if [ -d dust/data/strata ]; then cd dust/data/strata && $CONTENT_LISTING; fi" ||
    die "could not list dust/data/strata; nothing was touched"
}

# dust/data/strata copied to copy_dir (a read), and the copy checked
# against contents, the listing the removal will check again; any failure
# ends the script before anything is removed
copy_data() {
  mkdir -- "$copy_dir" || die "could not make $copy_dir; nothing was removed, and $kept still holds the data set aside"
  rsync -rlt -- "$user@$host:dust/data/strata/" "$copy_dir/" ||
    die "the copy of dust/data/strata to $copy_dir failed, so nothing was removed; $kept still holds the data set aside"
  copied=$(cd -- "$copy_dir" && sh -c "$CONTENT_LISTING") ||
    die "could not read the copy at $copy_dir, so nothing was removed; $kept still holds the data set aside"
  [ "$copied" = "$contents" ] ||
    die "the copy at $copy_dir differs from dust/data/strata, so nothing was removed; $kept still holds the data set aside"
  copied_to=$copy_dir
  echo "copied dust/data/strata to $copy_dir (every file checked)"
}

# restore [--kept <YYYY-MM-DD> [--confirm <value> [--copy-to <new dir>]]]
restore() {
  named=""
  confirm=""
  copy_dir=""
  old_yes=""
  while [ $# -gt 0 ]; do
    case $1 in
      --kept | --confirm | --copy-to)
        [ $# -ge 2 ] || usage
        case $1 in
          --kept) named=$2 ;;
          --confirm) confirm=$2 ;;
          *) copy_dir=$2 ;;
        esac
        shift 2
        ;;
      --yes)
        old_yes=yes
        shift
        ;;
      *) usage ;;
    esac
  done
  # the one-call form deleted in the run that listed (#1359): refused, in
  # whatever order its words come
  if [ -n "$old_yes" ]; then
    die "restore --yes no longer restores; nothing was touched. An earlier day's kept folder is restored in two steps: restore --kept <YYYY-MM-DD> lists dust/data/strata and prints a value, then restore --kept <YYYY-MM-DD> --confirm <value> [--copy-to <new dir>] copies dust/data/strata to this workstation, checks the copy and restores"
  fi
  if [ -n "$confirm" ] && [ -z "$named" ]; then usage; fi
  if [ -n "$copy_dir" ] && [ -z "$confirm" ]; then usage; fi
  case $confirm in *[!0-9]*) die "not a value from restore --kept's listing: $confirm" ;; esac
  if [ -n "$named" ]; then check_date "$named"; fi
  if [ -n "$copy_dir" ]; then check_new_folder "$copy_dir"; fi
  kept=""
  found=$(kept_folders) || die "could not list the kept folders on the device; nothing was touched"
  [ -n "$found" ] || die "nothing was set aside: no dust/data/strata-kept-* folder"
  case $found in *"$newline"*) die "more than one kept folder, so none was restored: $found" ;; esac
  check_path "$found"
  date=${found#dust/data/strata-kept-}
  [ "$found" != "$date" ] || die "not a kept folder: $found"
  if [ -n "$named" ] && [ "$named" != "$date" ]; then die "no kept folder of $named: the kept folder is $found"; fi
  kept=$found
  earlier=""
  if [ "$date" != "$(date +%Y-%m-%d)" ]; then
    earlier=yes
    if [ -z "$named" ]; then
      die "$kept was set aside on $date, not today, so dust/data/strata may hold the player's own files since; nothing was touched. To restore it anyway, in two steps: restore --kept $date lists the files dust/data/strata holds now, with their dates, and prints a value; restore --kept $date --confirm <that value> copies dust/data/strata to this workstation, checks the copy and restores"
    fi
  elif [ -n "$confirm" ]; then
    die "$kept is today's: run restore without --kept and --confirm; nothing was touched"
  fi
  end_script
  listing=$(remote 'if [ -d dust/data/strata ]; then echo present; cd dust/data/strata && find . -mindepth 1 -printf "%y %P\n"; fi') ||
    die "could not list dust/data/strata; nothing was touched"
  present=""
  if [ -n "$listing" ]; then
    present=yes
    listing=$(printf '%s\n' "$listing" | sed '1d')
    extra=""
    leftovers=""
    others=""
    while IFS= read -r entry <&3; do
      [ -n "$entry" ] || continue
      first_run_entry "$entry" && continue
      extra="$extra  ${entry#* }$newline"
      # what this session leaves that the helper knows: an interrupted
      # preset_reload's PSET 97 to 99 and its side files, an engine write's .part
      case $entry in
        "f strata-9"[789].* | "f "*.part) leftovers="$leftovers${entry#* }$newline" ;;
        *) others="$others  ${entry#* }$newline" ;;
      esac
    done 3<< EOF
$listing
EOF
    if [ -n "$extra" ]; then
      {
        echo "dust/data/strata holds more than a first run writes, so nothing was removed and $kept stays."
        echo "It holds:"
        printf '%s\n' "$listing" | sed 's/^[a-z] /  /'
        echo "Not a first run's:"
        printf '%s' "$extra"
        if [ -n "$earlier" ]; then
          echo "These may be the player's own, written since $date: nothing here removes them. Copy dust/data/strata"
          echo "off the device (rsync -rt $user@$host:dust/data/strata/ <new dir>/) and settle them by hand before restoring."
        else
          if [ -n "$leftovers" ]; then
            echo "Left by this session (an interrupted preset_reload's PSET 97 to 99, an engine write's .part): remove each by hand, then run restore again:"
            printf '%s' "$leftovers" | while IFS= read -r name; do removal_line "$name"; done
          fi
          if [ -n "$others" ]; then
            echo "Not left by anything this helper knows (a PSET saved during the session?): copy each off the device first"
            echo "(rsync -t $user@$host:dust/data/strata/<name> <dir>/), then remove it by hand and run restore again:"
            printf '%s' "$others"
          fi
        fi
      } >&2
      exit 1
    fi
  fi
  # an earlier day's (#1359): its listing-only run prints the value, and
  # the restoring run copies the folder to the workstation, checked, then
  # removes only while the folder still holds what was copied
  guard=""
  if [ -n "$earlier" ]; then
    contents=$(data_contents)
    value=$(printf '%s\n' "$contents" | cksum | cut -d ' ' -f 1)
    if [ -z "$confirm" ]; then
      echo "dust/data/strata now holds (modified, name):"
      remote 'if [ -d dust/data/strata ]; then cd dust/data/strata && find . -mindepth 1 -printf "  %TY-%Tm-%Td %TH:%TM  %P\n"; fi' ||
        die "could not list dust/data/strata; nothing was touched"
      die "$kept is from $date, not today; nothing was removed or renamed. To copy what is listed above to this workstation and then restore $kept: tools/factory/device.sh restore --kept $date --confirm $value [--copy-to <new dir>]"
    fi
    [ "$confirm" = "$value" ] ||
      die "dust/data/strata changed since the listing that printed $confirm; nothing was touched. List it again: restore --kept $date"
    if [ -n "$present" ]; then
      if [ -z "$copy_dir" ]; then
        copies="${HOME:?}/$COPIES_FOLDER"
        mkdir -p -- "$copies" || die "could not make $copies; nothing was touched"
        copy_dir="$copies/$host-$(date +%Y-%m-%d-%H%M%S)"
        check_new_folder "$copy_dir"
      fi
      copy_data
      guard="; now=\$(cd dust/data/strata && $CONTENT_LISTING); [ \"\$now\" = $(q "$contents") ] || exit 3"
    fi
  fi
  if [ -n "$present" ]; then
    echo "removing the first run's dust/data/strata, which holds:"
    printf '%s\n' "$listing" | sed 's/^[a-z] /  /'
    # by name, in one command: a file written since the listing is no name
    # of the list, so it stays and the last rmdir fails; an earlier day's
    # removes nothing unless the folder holds what was copied (guard)
    removal="set -e$guard"
    all_files=$FIRST_RUN_FILES
    if [ -z "$earlier" ]; then all_files="$all_files $SESSION_FILES"; fi
    for name in $all_files; do
      path=$(q "dust/data/strata/$name")
      removal="$removal; if [ -f $path ]; then rm -f -- $path; fi"
    done
    for name in $FIRST_RUN_FOLDERS; do
      path=$(q "dust/data/strata/$name")
      removal="$removal; if [ -d $path ]; then rmdir -- $path; fi"
    done
    removal="$removal; rmdir -- dust/data/strata"
    removal_status=0
    remote "$removal" || removal_status=$?
    # 255 is ssh's own: the command never ran, or the connection dropped
    if [ "$removal_status" -eq 255 ]; then
      restore_failed "the connection failed during the removal, so dust/data/strata may be as it was"
    fi
    if [ -n "$guard" ] && [ "$removal_status" -eq 3 ]; then
      die "dust/data/strata changed after it was copied to $copy_dir, so nothing was removed; $kept still holds the data set aside. List it again: restore --kept $date"
    fi
    if [ "$removal_status" -ne 0 ]; then
      left=$(remote 'cd dust/data/strata && find . -mindepth 1 -printf "  %P\n"' 2> /dev/null || true)
      restore_failed "dust/data/strata still holds files that are not a first run's (written since the listing?):$newline$left"
    fi
  fi
  rename_status=0
  remote "if [ -e dust/data/strata ]; then exit 1; fi; mv -- $(q "$kept") dust/data/strata" || rename_status=$?
  if [ "$rename_status" -eq 255 ]; then
    # the connection dropped: the rename may have gone through, its reply lost
    state=$(remote "if [ -e $(q "$kept") ]; then echo kept; elif [ -d dust/data/strata ]; then echo restored; fi" 2> /dev/null) || state=""
    case $state in
      restored)
        echo "the connection dropped as $kept was renamed back, but the rename went through: $kept renamed back to dust/data/strata"
        return 0
        ;;
      kept) restore_failed "the connection dropped before $kept was renamed back" ;;
      *) restore_failed "the connection dropped during the rename back, and the device could not be asked again: if $kept is gone and dust/data/strata is there, the restore is done" ;;
    esac
  fi
  [ "$rename_status" -eq 0 ] ||
    restore_failed "could not rename $kept back to dust/data/strata (is there a dust/data/strata again?)"
  echo "$kept renamed back to dust/data/strata"
}

case $command in
  push) push "$@" ;;
  restart) restart "$@" ;;
  pull) pull "$@" ;;
  run) run "$@" ;;
  set-aside) set_aside "$@" ;;
  restore) restore "$@" ;;
  take-saves) take_saves "$@" ;;
  *) usage ;;
esac
