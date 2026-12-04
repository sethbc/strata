#!/bin/bash
# test/device/rig.sh: the device rig, the hardware check (#6) run on a norns
# with nobody at it. The host is the first argument, else
# $STRATA_NORNS_HOST; it is never written in the repository. The evidence
# goes to $STRATA_RIG_OUT (or --out <folder>).
#
#   test/device/rig.sh [<host>] <command> [arguments]
#
# The commands are test/device/rig.py's. See
# docs/notes/test-harness/device-rig.md (read its "Must not break" before a
# first run on a device).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
commands=" check restart load status record shot soak proof step counts results rejudge verdict publish "

host=${STRATA_NORNS_HOST:-}
if [ $# -ge 1 ] && [[ $commands != *" $1 "* ]]; then
  host=$1
  shift
fi
# results, rejudge and the steps that judge saved evidence again
# (sections.OFFLINE) read only the evidence: no device, so no host needed
offline_steps=" judge_proof4 judge_each_set judge_reloads judge_backups judge_load_steps rejudge_soak judge_load_gaps "
if [ -z "$host" ] && [ $# -ge 1 ] && { [ "$1" = results ] || [ "$1" = rejudge ] ||
  { [ "$1" = step ] && [ $# -ge 2 ] && [[ $offline_steps == *" $2 "* ]]; }; }; then
  host=offline.invalid
fi
if [ -z "$host" ] || [ $# -lt 1 ]; then
  echo "usage: test/device/rig.sh [<host>] <command> [arguments]  (the host, else \$STRATA_NORNS_HOST)" >&2
  echo "  commands:$commands" >&2
  exit 2
fi
case $host in
  -* | *[!A-Za-z0-9._-]*) echo "rig.sh: not a host name: $host" >&2; exit 2 ;;
esac
exec python3 "$here/rig.py" --host "$host" "$@"
