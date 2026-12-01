#!/bin/sh
# tools/factory/device.sh: the factory sets' device helper (4.0 design
# section 6), a thin wrapper over ssh and rsync run from a workstation.
#
#   tools/factory/device.sh [<host>] <command> ...
#
# The host is the first argument, else $STRATA_NORNS_HOST; it is never
# written into the repository. The device's user is we, and every path on
# it is under one of three folders of its home: dust/code/strata,
# dust/data/strata (with its kept copy dust/data/strata-kept-<date>) and
# dust/audio/strata/factory. A path outside them is an error before ssh
# runs, and the one recursive delete is mirror(), below. See
# docs/notes/tools/factory-device.md.

set -eu

usage() {
  cat >&2 <<'EOF'
usage: tools/factory/device.sh [<host>] <command> ...  (the host, else $STRATA_NORNS_HOST)
  push <commit> [--drafts <dir>]    the commit's export to dust/code/strata, the drafts as its factory/
  restart                           restart norns-sclang and norns-main
  pull <pset number> <out dir>      a PSET's files to <out dir>/data/, its audio to <out dir>/audio/
  run lua|sc [--wait <s>] <text>    a line to matron (5555) or sclang (5556), the reply printed
  run lua|sc [--wait <s>] --file <path>
  set-aside                         dust/data/strata renamed to dust/data/strata-kept-<YYYY-MM-DD>
  restore                           a first run's dust/data/strata removed, the kept folder renamed back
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
# norns' own. Files, then folders (a folder's own contents are files too)
FIRST_RUN_FILES="scenes.data factory.data samples.data buffers.data gestures.data io.data macros.data matrix.data
  sequences.data notes.data performance.data performance_active.data pset-last.txt strata.pmap"
FIRST_RUN_FOLDERS="tunings"

is_command() {
  case $1 in push | restart | pull | run | set-aside | restore) return 0 ;; esac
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
    dust/data/strata-kept-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) return 0 ;;
    dust/data/strata-kept-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/*) return 0 ;;
  esac
  die "refusing $1: outside the three folders (dust/code/strata, dust/data/strata and its kept copy, dust/audio/strata/factory)"
}

# A word quoted for the device's shell
q() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# A command run on the device, from its home folder (built only from checked paths)
remote() {
  ssh -n -o BatchMode=yes "we@$host" "$1"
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
# draft's installed audio dust/audio/strata/factory/<key>-<version>, the
# first run's dust/data/strata, or this run's own scratch folder; any other
# is an error
mirror() {
  source=$1
  target=$2
  shift 2
  case $target in
    "we@$host:dust/code/strata" | "we@$host:dust/code/strata/factory" | "we@$host:dust/data/strata") ;;
    "we@$host:dust/audio/strata/factory/"*)
      name=${target#"we@$host:dust/audio/strata/factory/"}
      case $name in '' | */* | . | ..) die "refusing to delete $target" ;; esac
      ;;
    *)
      [ -n "$work" ] && [ "$target" = "$work" ] || die "refusing to delete $target"
      ;;
  esac
  case $target in "we@$host:"*) check_path "${target#"we@$host:"}" ;; esac
  rsync -rlpt --delete "$@" -- "$source/" "$target/"
}

# A remote folder's presence: yes or nothing
remote_folder() {
  remote "if [ -d $(q "$1") ]; then echo yes; fi"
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
    mirror "$work/export" "we@$host:dust/code/strata" --checksum --exclude=/.git --exclude=/factory
    mirror "$drafts" "we@$host:dust/code/strata/factory" --checksum
  else
    mirror "$work/export" "we@$host:dust/code/strata" --checksum --exclude=/.git
  fi
  echo "pushed $commit to dust/code/strata${drafts:+, with $drafts as its factory folder}"
  if [ -n "$sets" ]; then
    while read -r key version <&3; do
      installed="dust/audio/strata/factory/$key-$version"
      if [ "$(remote_folder "$installed")" = yes ]; then
        mirror "$empty" "we@$host:$installed"
        remote "rmdir -- $(q "$installed")"
        echo "removed the installed copy $installed"
      fi
    done 3<< EOF
$sets
EOF
  fi
}

# restart
restart() {
  [ $# -eq 0 ] || usage
  remote "sudo systemctl restart norns-sclang norns-main"
  echo "restarted norns-sclang and norns-main; the script loads again from SELECT or maiden"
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
    dust/data/strata/samples.data dust/data/strata/buffers.data dust/data/strata/performance_active.data"
  for file in $files; do check_path "$file"; done
  if [ -e "$out/data" ] || [ -e "$out/audio" ]; then die "$out already holds data/ or audio/: pull into a new folder"; fi
  mkdir -p "$out/data" "$out/audio"
  for file in $files; do
    rsync -st -- "we@$host:$file" "$out/data/" || die "could not copy $file"
  done
  # the audio the PSET's buffer lines name: every one checked before any is copied
  wanted=""
  lines=$(sed -n 's/^"buf[0-9][0-9]*_file":[[:space:]]*//p' "$out/data/strata-$nn.pset" | tr -d '\r')
  while IFS= read -r value <&3; do
    case $value in '' | - | */) continue ;; esac
    case $value in
      /home/we/dust/audio/strata/factory/?*) relative=${value#/home/we/dust/audio/} ;;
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
    rsync -st -- "we@$host:dust/audio/$relative" "$out/audio/$relative" || die "could not copy dust/audio/$relative"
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
  found=$(kept_folders)
  [ -z "$found" ] || die "a kept folder exists already: $found (restore it first)"
  [ "$(remote_folder dust/data/strata)" = yes ] || die "no dust/data/strata to set aside"
  remote "if [ -e $(q "$kept") ]; then exit 1; fi; mv -- dust/data/strata $(q "$kept")"
  echo "dust/data/strata set aside as $kept; run restore before the session ends"
}

# Whether "<type> <name>" (find's %y %P) is something a first run writes
first_run_entry() {
  kind=${1%% *}
  name=${1#* }
  case $kind in
    f) allowed=$FIRST_RUN_FILES ;;
    d) allowed=$FIRST_RUN_FOLDERS ;;
    *) return 1 ;;
  esac
  for allowed_name in $allowed; do
    [ "$name" = "$allowed_name" ] && return 0
  done
  return 1
}

# restore
restore() {
  [ $# -eq 0 ] || usage
  found=$(kept_folders)
  [ -n "$found" ] || die "nothing was set aside: no dust/data/strata-kept-* folder"
  case $found in *"$newline"*) die "more than one kept folder: $found" ;; esac
  kept=$found
  check_path "$kept"
  case $kept in dust/data/strata-kept-*) ;; *) die "not a kept folder: $kept" ;; esac
  listing=$(remote 'if [ -d dust/data/strata ]; then cd dust/data/strata && find . -mindepth 1 -printf "%y %P\n"; fi')
  if [ -n "$listing" ]; then
    extra=""
    while IFS= read -r entry <&3; do
      first_run_entry "$entry" || extra="$extra  ${entry#* }$newline"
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
      } >&2
      exit 1
    fi
    echo "removing the first run's dust/data/strata, which holds:"
    printf '%s\n' "$listing" | sed 's/^[a-z] /  /'
    make_work
    mirror "$empty" "we@$host:dust/data/strata"
    remote "rmdir -- dust/data/strata"
  fi
  remote "if [ -e dust/data/strata ]; then exit 1; fi; mv -- $(q "$kept") dust/data/strata"
  echo "$kept renamed back to dust/data/strata"
}

case $command in
  push) push "$@" ;;
  restart) restart "$@" ;;
  pull) pull "$@" ;;
  run) run "$@" ;;
  set-aside) set_aside "$@" ;;
  restore) restore "$@" ;;
  *) usage ;;
esac
