#!/usr/bin/env python3
"""The device rig's start-up checks, run before any data is taken (and at
every start of a run): the unit's state is established, never assumed.

- JACK answers from a fresh SSH session (#1381: on a norns without
  lingering an SSH logout removes JACK's shared memory, and no new JACK
  client connects after that), and whether lingering is on;
- both REPLs answer (refused, the process is down, told from not yet);
- dust/code/strata holds the commit, file for file (sha256), and its
  factory/ the drafts when drafts are named;
- the engine running is that commit's: sclang started after the newest
  .sc on the device, every .sc under lib equals the commit's, and the
  running Engine_Strata answers every method the commit's engine files
  define, each from its own file; no other Engine_Strata source is in dust;
- the data folder, a kept folder, the script loaded;
- nothing of an earlier run is left outside Strata's folders: the
  snd-virmidi module, the CPU frequency limit and governor, JACK's
  connections (the norns' own, put back when a run left them changed);
- the counters the run reads (dropped datagrams at sclang's and scsynth's
  ports, matron's xruns), as the run's starting values.

See docs/notes/test-harness/device-rig.md.
"""
import hashlib
import os
import re
import subprocess

import norns

METHOD = re.compile(r"^    ([a-zA-Z][A-Za-z0-9_]*) \{")


def engine_methods(text):
    """The instance methods an engine file defines for Engine_Strata (its
    class body or a `+ Engine_Strata` extension), in order: the names at
    the body's first indent (class methods, *name, are left out)."""
    names, inside = [], False
    for line in text.splitlines():
        if re.match(r"^(\+ Engine_Strata \{|Engine_Strata : )", line):
            inside = True
            continue
        if inside and line.startswith("}"):
            inside = False
            continue
        match = METHOD.match(line) if inside else None
        if match:
            names.append(match.group(1))
    return names


def read_sums(text, prefix):
    """`sha256sum` output as {path relative to prefix: sum}."""
    sums = {}
    for line in text.splitlines():
        parts = line.split(None, 1)
        if len(parts) == 2 and parts[1].startswith(prefix):
            sums[parts[1][len(prefix):].lstrip("*")] = parts[0]
    return sums


def checksum_problems(local, device):
    problems = []
    for path in sorted(set(local) | set(device)):
        if path not in device:
            problems.append("missing on the device: " + path)
        elif path not in local:
            problems.append("extra on the device: " + path)
        elif local[path] != device[path]:
            problems.append("differs: " + path)
    return problems


def jack_connections(listing):
    """`jack_lsp -c` as a set of (port, connected port) pairs."""
    pairs, port = set(), None
    for line in listing.splitlines():
        if not line.strip():
            continue
        if line[0].isspace():
            if port:
                pairs.add((port, line.strip()))
        else:
            port = line.strip()
    return pairs


def connection_changes(before, after):
    """(added, removed) pairs from before to after, sorted."""
    return sorted(after - before), sorted(before - after)


def engine_fresh(sclang_start, newest_sc):
    """Whether sclang started after the newest engine file was written."""
    return sclang_start > newest_sc


# Each engine file's change time, modification time and path. The change
# time is what counts: device.sh push sets mtimes to the commit's time (git
# archive, rsync -t), and nothing but a write sets a ctime. The two folders'
# own times too: a .sc deleted or renamed leaves no file, but changes its folder
SC_TIMES = ("find dust/code/strata/lib -name '*.sc' -printf '%C@ %T@ %p\\n'; "
            "find dust/code/strata/lib dust/code/strata/lib/engine -maxdepth 0 -printf '%C@ %T@ %p\\n'")


def stale_engine_files(listing, sclang_start):
    """The engine files changed (ctime) at or after sclang's start: sclang
    compiled other bytes than these. None stale and the checksums equal to
    the commit's means the running engine is the commit's."""
    stale = []
    for line in listing.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and float(parts[0]) >= sclang_start:
            stale.append(parts[2])
    return sorted(stale)


CPU_LISTING = ("for c in /sys/devices/system/cpu/cpu[0-9]*/cpufreq; do echo $(cat $c/scaling_governor) "
               "$(cat $c/scaling_max_freq); done")


def parse_cpus(text):
    """Each core's governor and maximum frequency (kHz), in core order."""
    return [[parts[0], int(parts[1])] for parts in (line.split() for line in text.splitlines()) if len(parts) == 2]


# What the boot state can be read from: each core's hardware maximum, and
# the modules loaded at boot
BOOT_LISTING = ("cat /sys/devices/system/cpu/cpu[0-9]*/cpufreq/cpuinfo_max_freq; echo --modules--; "
                "cat /etc/modules /etc/modules-load.d/*.conf 2>/dev/null; true")
# the JACK clients norns connects at boot, by pair: crone between the
# system's ports, softcut and SuperCollider, never two of those directly
BOOT_PAIRS = {frozenset(("crone", "system")), frozenset(("crone", "softcut")), frozenset(("crone", "SuperCollider"))}


def parse_boot(text):
    cpus, _, modules = text.partition("--modules--")
    return {"cpuinfo_max": [int(x) for x in cpus.split()], "boot_modules": modules}


def boot_problems(snapshot, boot):
    """Why a first snapshot of the outside state is not the state norns
    boots in: a core limited under its hardware maximum, the cores'
    governors differing, virmidi loaded though no boot file loads it, a
    JACK connection between clients norns does not connect."""
    problems = []
    for core, (_, khz) in enumerate(snapshot.get("cpus") or []):
        if core < len(boot["cpuinfo_max"]) and khz < boot["cpuinfo_max"][core]:
            problems.append("cpu%d limited to %d kHz (its maximum %d)" % (core, khz, boot["cpuinfo_max"][core]))
    if len({governor for governor, _ in snapshot.get("cpus") or []}) > 1:
        problems.append("the cores' governors differ (%s)" % [g for g, _ in snapshot["cpus"]])
    if snapshot.get("virmidi") and not re.search(r"snd[-_]virmidi", boot["boot_modules"]):
        problems.append("snd-virmidi loaded, and no boot file loads it")
    for a, b in snapshot.get("connections") or []:
        if frozenset((a.split(":")[0], b.split(":")[0])) not in BOOT_PAIRS:
            problems.append("a JACK connection norns does not make at boot: %s - %s" % (a, b))
    return problems


def snapshot_outside(device):
    """What the rig may change outside Strata's folders, as found: the
    virmidi module, each core's governor and limit, JACK's connections."""
    virmidi = device.ssh("lsmod | grep -c '^snd_virmidi' || true").strip() not in ("", "0")
    return {"virmidi": virmidi, "cpus": parse_cpus(device.ssh(CPU_LISTING)),
            "connections": sorted([list(p) for p in jack_connections(device.ssh("jack_lsp -c"))])}


def outside_differences(original, now):
    """How the outside state now differs from the original, one line each."""
    lines = []
    if original["virmidi"] != now["virmidi"]:
        lines.append("snd-virmidi %s" % ("loaded" if now["virmidi"] else "unloaded"))
    for core, (was, is_) in enumerate(zip(original["cpus"], now["cpus"])):
        if was != is_:
            lines.append("cpu%d %s %d, was %s %d" % (core, is_[0], is_[1], was[0], was[1]))
    added, removed = connection_changes({tuple(p) for p in original["connections"]},
                                        {tuple(p) for p in now["connections"]})
    if added or removed:
        lines.append("JACK connections added %s, removed %s" % (added, removed))
    return lines


def put_back_commands(original, now):
    """The shell commands that make the outside state the original again
    (only what differs; each JACK pair once)."""
    commands = []
    if now["virmidi"] and not original["virmidi"]:
        commands.append("sudo modprobe -r snd-virmidi")
    for core, (was, is_) in enumerate(zip(original["cpus"], now["cpus"])):
        if was != is_:
            base = "/sys/devices/system/cpu/cpu%d/cpufreq" % core
            commands.append("echo %s | sudo tee %s/scaling_governor > /dev/null; echo %d | sudo tee %s/scaling_max_freq "
                            "> /dev/null" % (was[0], base, was[1], base))
    added, removed = connection_changes({tuple(p) for p in original["connections"]},
                                        {tuple(p) for p in now["connections"]})
    for a, b in added:
        if (b, a) in added and a > b:
            continue
        commands.append("jack_disconnect %s %s" % (a, b))
    for a, b in removed:
        if (b, a) in removed and a > b:
            continue
        commands.append("jack_connect %s %s" % (a, b))
    return commands


def repl_state(output):
    if "Connection refused" in output:
        return "refused"
    return "ready" if output.strip() else "not yet"


def matron_started(journal):
    """Whether norns-main's journal since a restart shows matron's startup
    done: "ok" (it then resumes the last script or prints NO SCRIPT, undoing
    a load sent before), "timeout" (SuperCollider failed), or None (not
    yet). matron's REPL answers seconds before this."""
    for line in journal.splitlines():
        if line.rstrip().endswith("norns.startup_status.ok"):
            return "ok"
        if line.rstrip().endswith("norns.startup_status.timeout"):
            return "timeout"
    return None


PROBE = re.compile(r"rig-probe (\S+) engine=([01]) voices=(\d+) missing=([\d,]*)(?: nodes=([\w,]*))?")
VOICES = 7


def parse_probe(line, token):
    """The engine probe's line (PROBE_SC's print) for this token: whether an
    engine is running, its voice count, the voices (0-based) whose mix
    stage the server does not hold and the other persistent nodes (the
    engine's effectKeys) it does not; None for no line or another probe's."""
    match = PROBE.search(line)
    if not match or match.group(1) != token:
        return None
    missing = [int(v) for v in match.group(4).split(",") if v != ""]
    nodes = [k for k in (match.group(5) or "").split(",") if k]
    return {"engine": match.group(2) == "1", "voices": int(match.group(3)), "missing": missing, "nodes": nodes}


def engine_broken(probe, voices=VOICES):
    """Why a probe shows the engine broken, or None: no engine (#1387), a
    mix stage missing (#1386), fewer voices than seven, a persistent node
    missing. A step's verdicts after it fail (rig.note_probe)."""
    if not probe["engine"]:
        return "#1387 recurrence: no running engine"
    problems = []
    if probe["missing"]:
        problems.append("#1386 recurrence: voice %s's mix stage not on the server"
                        % ", ".join(str(v + 1) for v in probe["missing"]))
    if probe["voices"] < voices:
        problems.append("the engine has %d voices, not %d" % (probe["voices"], voices))
    if probe.get("nodes"):
        problems.append("a persistent node not on the server: %s" % ", ".join(probe["nodes"]))
    return "; ".join(problems) or None


def probe_faults(probe):
    """[(issue, what)]: the filed findings a probe shows again."""
    if not probe["engine"]:
        return [("#1387", "no running engine after the load (Crone.engine freed or missing)")]
    return [("#1386", "voice %d's mix stage is not on the server" % (voice + 1)) for voice in probe["missing"]]


# ------------------------------------------------------------ the commit

def git(*arguments, data=None):
    return subprocess.run(["git", "-C", os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")]
                          + list(arguments), input=data, stdout=subprocess.PIPE, check=True).stdout


def commit_files(commit):
    """{path: sha256} of every file of a commit (git's own objects)."""
    listing = git("ls-tree", "-r", "-z", commit).decode().split("\0")
    entries = []
    for entry in listing:
        if not entry:
            continue
        meta, path = entry.split("\t", 1)
        mode, kind, obj = meta.split()
        if kind == "blob" and mode != "120000":
            entries.append((path, obj))
    blobs = git("cat-file", "--batch", data="".join(obj + "\n" for _, obj in entries).encode())
    sums, position = {}, 0
    for path, obj in entries:
        header_end = blobs.index(b"\n", position)
        size = int(blobs[position:header_end].split()[2])
        body = blobs[header_end + 1:header_end + 1 + size]
        position = header_end + 1 + size + 1
        sums[path] = hashlib.sha256(body).hexdigest()
    return sums


def commit_sc_sources(commit):
    """{lib path: text} of the commit's engine files."""
    out = {}
    for path in commit_files(commit):
        if path.startswith("lib/") and path.endswith(".sc"):
            out[path] = git("show", commit + ":" + path).decode("utf-8", "replace")
    return out


# ------------------------------------------------------------ the checks

def check(name, ok, detail, advice=""):
    return {"name": name, "ok": bool(ok), "detail": detail, "advice": advice}


def linger_check(device):
    """Whether lingering is on for the device's user (norns.user()): it
    keeps JACK's shared memory across SSH logouts (#1381); the rig only reads it."""
    user = norns.user()
    linger = device.ssh("loginctl show-user %s -p Linger 2>&1" % user, check=False)[1].strip()
    return check("lingering for %s (keeps JACK across logouts)" % user, linger == "Linger=yes", linger,
                 "" if linger == "Linger=yes" else "without it every SSH logout can break new JACK clients "
                 "(#1381): `sudo loginctl enable-linger %s`" % user)


def kept_check(lines, set_aside):
    """The data folders found (`lines`) against the set-aside window the
    rig itself opened (`set_aside`, the kept folder's name, or None):
    (ok, detail, advice)."""
    kept = [line for line in lines if "kept" in line]
    if set_aside:
        ok = kept == ["dust/data/" + set_aside]
        detail = ("set aside by the rig's first run (%s): its restore ends the window" % set_aside if ok
                  else "the rig set aside %s but found %s" % (set_aside, ", ".join(lines) or "no data folder"))
        return ok, detail, "" if ok else "see the kept folders by hand before anything else"
    return (not kept, ", ".join(lines) or "no data folder",
            "" if not kept else "a session ended set aside: tools/factory/device.sh restore")


def run(device, commit, drafts=None, put_back=True, original=None, set_aside=None):
    """Every start-up check, in order, as a list of check records. With
    put_back, what an earlier run left outside Strata's folders is put
    back first (to `original`, the state the rig found, when known)."""
    checks = []
    status, uptime = device.ssh("uptime -s; uptime -p", check=False)
    checks.append(check("ssh answers", status == 0, uptime.replace("\n", ", ")))
    if status != 0:
        return checks
    # a fresh session (this ssh) must still see JACK's files and a listing
    shm = device.ssh("ls /dev/shm | wc -l; jack_lsp 2>&1 | wc -l; jack_lsp 2>&1 | head -1", check=False)[1].splitlines()
    shm_count = int(shm[0]) if shm and shm[0].isdigit() else 0
    ports = int(shm[1]) if len(shm) > 1 and shm[1].isdigit() else 0
    jack_ok = shm_count > 0 and ports >= 20 and "connect" not in (shm[2] if len(shm) > 2 else "")
    checks.append(check("JACK answers from a fresh SSH session (#1381)", jack_ok,
                        "%d files in /dev/shm, %d ports listed" % (shm_count, ports),
                        "" if jack_ok else "an SSH logout removed JACK's shared memory (logind RemoveIPC, #1381): "
                        "`sudo reboot` clears it; `sudo loginctl enable-linger %s` keeps it from happening again"
                        % norns.user()))
    checks.append(linger_check(device))
    try:
        seconds = device.wait_ready(limit=180)
        checks.append(check("both REPLs answer", True, "within %.0f s" % seconds))
    except Exception as problem:  # noqa: BLE001 - reported as a failed check
        checks.append(check("both REPLs answer", False, str(problem), "restart the services (device.sh restart) "
                            "or reboot; a refused port means the process is down"))
        return checks

    # the code: every file but factory/ and .git, then factory/ against the drafts
    local = {p: s for p, s in commit_files(commit).items() if not p.startswith("factory/")}
    listing = device.ssh("cd dust/code && find strata -path strata/.git -prune -o -path strata/factory -prune "
                         "-o -type f -print0 | xargs -0 sha256sum", timeout=120)
    remote = read_sums(listing, "strata/")
    problems = checksum_problems(local, remote)
    checks.append(check("dust/code/strata holds %s, file for file" % commit[:8], not problems,
                        "%d files equal" % len(local) if not problems else "; ".join(problems[:6]) +
                        (" (and %d more)" % (len(problems) - 6) if len(problems) > 6 else ""),
                        "" if not problems else "push it: tools/factory/device.sh push <commit> [--drafts <dir>], then "
                        "device.sh restart"))
    factory = device.ssh("cd dust/code/strata && find factory -type f -print0 2>/dev/null | xargs -0 -r sha256sum",
                         check=False)[1]
    factory_sums = read_sums(factory, "factory/")
    if drafts:
        wanted = {}
        for root, _, files in os.walk(drafts):
            for name in files:
                full = os.path.join(root, name)
                relative = os.path.relpath(full, drafts)
                if relative.split(os.sep)[0].startswith("."):
                    continue
                with open(full, "rb") as handle:
                    wanted[relative] = hashlib.sha256(handle.read()).hexdigest()
        drift = checksum_problems(wanted, factory_sums)
        checks.append(check("factory/ holds the drafts", not drift, "%d files equal" % len(wanted) if not drift
                            else "; ".join(drift[:6])))
    else:
        local_factory = {p[len("factory/"):]: s for p, s in commit_files(commit).items() if p.startswith("factory/")}
        drift = checksum_problems(local_factory, factory_sums)
        checks.append(check("factory/ holds the commit's factory sets", not drift,
                            "%d files equal" % len(local_factory) if not drift else "; ".join(drift[:6])))

    # the engine: sclang started after every .sc last changed (ctime), and
    # answering the commit's methods
    started = float(device.ssh("echo $(( $(date +%s) - $(ps -o etimes= -p $(pgrep -x sclang | head -1)) ))").strip())
    listing = device.ssh(SC_TIMES)
    stale = stale_engine_files(listing, started)
    newest = max(float(line.split()[0]) for line in listing.splitlines() if line.strip())
    checks.append(check("sclang started after every .sc on the device last changed (ctime)", not stale,
                        "sclang started %.0f s after the newest change" % (started - newest) if not stale
                        else "changed since sclang started: " + ", ".join(stale[:6]),
                        "" if not stale else "restart: tools/factory/device.sh restart"))
    sources = commit_sc_sources(commit)
    pairs = []
    for path, text in sorted(sources.items()):
        for name in engine_methods(text):
            pairs.append((name, os.path.basename(path)))
    query = "[" + ",".join("[\\%s,\"%s\"]" % pair for pair in pairs) + "]"
    answer = device.sc_value(
        query + ".reject({ |p| var m = Engine_Strata.findRespondingMethodFor(p[0]); "
        "m.notNil and: { m.filenameSymbol.asString.basename == p[1] } }).collect(_.first)", wait=20)
    answered = answer.strip() in ("[  ]", "[]")
    checks.append(check("the running Engine_Strata answers the commit's %d methods, each from its file" % len(pairs),
                        answered, "all answer" if answered else "not answered or from another file: " + answer[:300],
                        "" if answered else "restart sclang (device.sh restart) after a push"))
    others = device.ssh("grep -rl --include=*.sc 'Engine_Strata' dust 2>/dev/null | grep -v '^dust/code/strata/' "
                        "| head -5", check=False)[1].strip()
    checks.append(check("no other Engine_Strata source in dust", not others, others or "none"))

    # the data, the script and what a run may have left
    data = device.ssh("for d in dust/data/strata dust/data/strata-kept-*; do [ -e \"$d\" ] && echo \"$d\"; done; true")
    ok, detail, advice = kept_check(data.splitlines(), set_aside)
    checks.append(check("no kept data folder but the rig's own open window (the data is not left set aside)", ok,
                        detail, advice))
    script = device.lua_value("norns.state.name")
    checks.append(check("the script loaded (information)", True, script))
    checks += outside_state(device, put_back, original)
    counters = device.ssh("awk '$2 ~ /:(DF16|DF20)$/ {print $2, $NF}' /proc/net/udp")
    checks.append(check("dropped datagrams at scsynth (DF16) and sclang (DF20) (information)", True,
                        counters.replace("\n", ", ")))
    return checks


def outside_state(device, put_back=True, original=None):
    """The rig's changes outside Strata's folders, each put back when
    put_back (an earlier run cut short): the virmidi module, the CPU
    limit, JACK's connections, against `original`: what the rig found
    before its first change (Rig.begin_run keeps it), never assumed values."""
    if original is None:
        raise ValueError("no record of the outside state as the rig found it (outside-original.json)")
    now = snapshot_outside(device)
    if put_back:
        for command in put_back_commands(original, now):
            device.ssh(command, check=False)
        now = snapshot_outside(device)
    differences = outside_differences(original, now)
    return [check("the outside state is as the rig found it (virmidi, CPU, JACK connections)", not differences,
                  "as found" if not differences else "; ".join(differences))]


def cpu_limit_command(khz):
    """Every core's maximum frequency set to `khz` (the CM3 proxy); the
    governor is left as it is, and the put-back restores both as found."""
    return ("for c in /sys/devices/system/cpu/cpu[0-9]*/cpufreq; do echo %d | sudo tee $c/scaling_max_freq "
            "> /dev/null; done" % int(khz))


def set_cpu_limit(device, khz):
    device.ssh(cpu_limit_command(khz))


CM3_PROXY_KHZ = 600000  # technique 6: a Pi 4's Cortex-A72 at 600 MHz for the CM3's Cortex-A53 at 1.2 GHz


def cpu_limited(cpus, khz):
    """True when every core's maximum frequency (parse_cpus) is at or
    under `khz`: the CM3 proxy's limit holds."""
    return bool(cpus) and all(limit <= khz for _, limit in cpus)


def format_checks(checks):
    lines = []
    for item in checks:
        lines.append("%s %s: %s" % ("ok  " if item["ok"] else "FAIL", item["name"], item["detail"]))
        if item["advice"]:
            lines.append("     what to do: " + item["advice"])
    return "\n".join(lines)
