"""The device checks owed by the fixes for #1377, #1380 and #1384 to #1389 (main 70464358), each a rig
step with a computed verdict: `reloads` (#1386/#1387: 50 script reloads;
#1384: matron's stream over them), `soak_after_reload` (#1386/#1387: 30
minutes after a reload), `backups_and_restore` (#1385: a factory set load
with all nine backup names taken, twice; #1389: device.sh restore after a
set-aside session that loaded four sets) and `pixels` (#1377/#1380: page
states' screenshots against the render of the same frame's draw calls)."""
import glob
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import time
import uuid

import consoles
import judge
import norns
import rig as rig_module
import section17

SECTION = "L10"
RELOAD_PATH = "L10/reloads.json"
SOAK_PATH = "L10/soak.json"
DATA = "dust/data/strata"
MISSING = re.compile(r"was missing after the engine's start")
UNFINISHED = re.compile(r"the free begun before it has not finished")
# rig.log's line at each reloads run's start, with the date and time: the
# first one divides "before the fix" from after it (times_before)
RELOADS_MARK = "reloads on the device at"
# the same line as runs before this one wrote it (no date): kept because
# existing rig.log files hold it, so their loads before it still count
OLD_MARK = "landing 10 on the device"


def df20(rig):
    """sclang's socket's dropped datagrams (port 57120, DF20 in /proc/net/udp)."""
    text = rig.device.ssh("awk '$2 ~ /:DF20$/ {print $NF}' /proc/net/udp").split()
    return int(text[0]) if text else None


def stamped(path):
    with open(path, encoding="utf-8", errors="replace") as handle:
        return handle.read().splitlines()


def times_before(rig):
    """The engine's free and alloc times and the script's load times from
    the evidence taken before the first reloads run (every sclang console
    outside L10/, and rig.log's load lines before its first reloads mark),
    the commit that evidence came from (runs.json; None when not recorded)
    and the cutoff: the first reloads run's date and time, which divides
    #1386's recurrences before the fix from those after it (None for a mark
    written without a date)."""
    times, consoles_read = [], []
    for path in sorted(glob.glob(os.path.join(rig.out, "*", "sclang-*.txt"))):
        if os.sep + SECTION + os.sep not in path:
            times += judge.engine_times(stamped(path))
            consoles_read.append(os.path.relpath(path, rig.out))
    loads, cutoff = [], None
    log = os.path.join(rig.out, "rig.log")
    if os.path.exists(log):
        with open(log, encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if RELOADS_MARK in line:
                    found = re.search(re.escape(RELOADS_MARK) + r" (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})", line)
                    cutoff = found.group(1) if found else None
                    break
                if OLD_MARK in line:
                    break
                found = re.search(r"Strata loaded in ([\d.]+) s", line)
                if found:
                    loads.append(float(found.group(1)))
    commit = rig.run_of(", ".join(consoles_read)).get("commit") if consoles_read else None
    return {"free_s": judge.spread(t["free_s"] for t in times), "alloc_s": judge.spread(t["alloc_s"] for t in times),
            "load_s": judge.spread(loads), "loads": len(loads), "cutoff": cutoff, "commit": commit}


def before_text(before):
    """The times before the fix, with the commit they come from when recorded."""
    commit = before.get("commit")
    head = ("at %s" % commit[:8]) if commit else "before the fix (commit not recorded)"
    return "%s: engine free %s, alloc %s, script load %s" % (head, before["free_s"], before["alloc_s"],
                                                            before["load_s"])


def before_1386(out, recurrences):
    """(seen, loads, after): #1386's recurrences timed before the first
    reloads run (out["before"]["cutoff"]), the loads before it, and the
    recurrences at or after it (a mix stage missing once the fix was on the
    device: a failure of the fix). With no cutoff (a file written before it
    was kept, or a mark with no date) the loads come from the load times'
    spread (`..., <n>)`), and how often #1386 showed before is unknown (None)
    when recurrences.json holds it, none when it does not."""
    before = out.get("before") or {}
    found = re.search(r", (\d+)\)$", before.get("load_s") or "")
    loads = before["loads"] if "loads" in before else (int(found.group(1)) if found else 0)
    seen_all = recurrences.get("#1386") or []
    cutoff = before.get("cutoff")
    if cutoff:
        return (len([r for r in seen_all if (r.get("at") or "") < cutoff]), loads,
                [r for r in seen_all if (r.get("at") or "") >= cutoff])
    return (None if seen_all else 0), loads, []


def reloads(rig, count="50"):
    """50 script reloads, each: sclang's DF20 before and after, the engine
    probe after (the seven stages, the persistent nodes); both consoles
    throughout (`free engine` to `done loading engine`, the start's
    `was missing` lines, a second free's give-up, matron's error lines)."""
    count = int(count)
    rig.log("%s %s: %d reloads" % (RELOADS_MARK, time.strftime("%Y-%m-%d %H:%M:%S"), count))
    first_had_engine = rig.strata_loaded()  # else the first load frees no engine
    paths = rig.listen(SECTION)
    rows = []
    try:
        for _ in range(count):
            before = df20(rig)
            rig.load_script()
            probe = rig.last_probe
            rows.append({"df20_before": before, "df20_after": df20(rig), "missing": probe["missing"],
                         "voices": probe["voices"], "nodes": probe.get("nodes") or [], "load_s": rig.last_load_s})
    finally:
        observation = {}
        _, faults = rig.quiet(observation)
    sclang = stamped(paths[1])
    matron_faults = [(kind, line) for kind, line in consoles.scan(stamped(paths[0]))]
    out = {**observation, "capture_id": uuid.uuid4().hex, "count": count, "first_had_engine": first_had_engine, "reloads": rows, "times": judge.engine_times(sclang),
           "missing_lines": [line for line in sclang if MISSING.search(line)],
           "unfinished_lines": [line for line in sclang if UNFINISHED.search(line)],
           "matron_faults": matron_faults, "faults": faults, "consoles": paths, "before": times_before(rig)}
    out["engine_broken"] = rig.engine_broken
    rig.save_json(SECTION, "reloads", out)
    return judge_reloads(rig)


def judge_reloads(rig, live_source=RELOAD_PATH):
    """The reloads' verdicts from L10/reloads.json: #1386 and #1387 (one
    reading for both; the soak after a reload adds to #1387's), #1384."""
    import rejudge
    out = rig.read_json(RELOAD_PATH, None)
    if out is None:
        return soak_without_reloads(rig, live_source)
    verdict, what = judge.reloads(out)
    what += "; " + before_text(out["before"])
    judge_1386(rig, out, live_source)
    verdict_1387(rig, verdict, what, out, live_source)
    rig.verdict("#1384", *judge.reload_errors([tuple(f) for f in out["matron_faults"]], out["count"],
                                               gaps=judge.console_gaps(out, names=("matron",))),
                evidence="L10/reloads.json, L10/matron-*.txt",
                kept=rejudge.capture_probe(rig, "#1384", [RELOAD_PATH], {RELOAD_PATH: out}, live_source))
    return 0


def judge_1386(rig, out, live_source):
    import rejudge
    ledger = rig.read_json("recurrences.json", {})
    seen, loads, after = before_1386(out, ledger)
    verdict, what = judge.reproduced_1386(out, seen, loads, after=after)
    previous = rig.read_json("verdicts.json", {}).get("#1386", {})
    if not ledger.get("#1386") and verdict == judge.NOT_DONE and previous.get("verdict") == judge.FAILED:
        # Some copies omit the pre/post-fix contrast. Its absence cannot clear
        # a failure already observed for this very reload series.
        old_id = previous.get("evidence_ids", {}).get(RELOAD_PATH)
        if old_id:
            same = rig.run_of("", [RELOAD_PATH], include_ids=True).get("evidence_ids", {}).get(RELOAD_PATH) == old_id
        else:
            cited = [p.strip() for p in previous.get("evidence", "").split(",")]
            same = (RELOAD_PATH in cited and previous.get("date") and previous.get("commit") and
                    rejudge.legacy_group_inputs(rig, previous, [RELOAD_PATH], [RELOAD_PATH]))
        if same:
            rig.log("#1386: keeping this reload's measured failure without its historical recurrence ledger")
            return
    rig.verdict("#1386", verdict, what, evidence="L10/reloads.json, L10/sclang-*.txt",
                kept=rejudge.capture_probe(rig, "#1386", [RELOAD_PATH], {RELOAD_PATH: out}, live_source))


def soak_after_reload(rig, minutes="30"):
    """30 minutes after a reload (the soak's set, tour and patterns, no
    loads): no collector error or crash (one pid each, no fault line),
    added to #1387's reloads verdict (FAILED if either fails)."""
    norns.require_window(rig, "soak_after_reload")
    import sections
    out = rig.read_json(os.path.join(SECTION, "reloads.json"), None)
    origin = rig.read_json("runs.json", {}).get("L10/reloads.json", {})
    capture_id = reload_capture_id(out, origin) if out else None
    rig.load_script()
    sections.soak(rig, float(minutes), loads=0, section=SECTION, reload_capture_id=capture_id)
    # a row judged again from saved files this soak is not among (#1384 and #1386 always, #1387 when the soak
    # binds to no reload series) is a rejudge of it, which leaves a hand override as it is (#1800)
    import rejudge
    return judge_reloads(rejudge.KeepOverrides(rig, "step soak_after_reload", measured=SOAK_PATH),
                         live_source=SOAK_PATH)


SOAK_ARCHIVE = re.compile(r"L10/soak-\d{8}-\d{6}(?:-\d+)?\.json")


def soak_without_reloads(rig, live_source):
    import rejudge
    summary = rig.read_json(SOAK_PATH, None)
    rig.log("#1387: no L10/reloads.json")
    if summary is not None:
        verdict, what = judge.soak_crash(summary)
        previous = rig.read_json("verdicts.json", {}).get("#1387", {})
        current_ids = rig.run_of("", [SOAK_PATH], include_ids=True).get("evidence_ids", {})
        old_ids = previous.get("evidence_ids", {})
        if old_ids and SOAK_PATH in current_ids:
            replaced = current_ids[SOAK_PATH] not in old_ids.values()
        else:
            old_soak = (previous.get("capture_ids") or {}).get("soak")
            _, current = read_capture(rig, SOAK_PATH, rig.read_json("runs.json", {}))
            replaced = old_soak and current != old_soak
        # An incomplete copy cannot disprove a measured failure of its absent
        # reloads. Earlier combined failures with no component reading stay too.
        reload_cited = RELOAD_PATH in [p.strip() for p in previous.get("evidence", "").split(",")]
        reload_reading = (previous.get("readings") or {}).get("reloads")
        old_probe = previous.get("probe_ids") or []
        reload_probe = previous.get("engine_broken") and (not old_probe or old_ids.get(RELOAD_PATH) in old_probe)
        if reload_cited and (reload_probe or reload_reading not in (judge.PASSED, judge.NOT_YET)):
            replaced = False
        if verdict == judge.FAILED or previous.get("verdict") != judge.FAILED or replaced:
            rig.verdict("#1387", judge.FAILED if verdict == judge.FAILED else judge.NOT_YET,
                        "no L10/reloads.json. Soak: " + what, evidence=SOAK_PATH,
                        kept=rejudge.capture_probe(rig, "#1387", [SOAK_PATH], {SOAK_PATH: summary}, live_source))
    return 0


def reload_capture_id(out, origin):
    if out.get("capture_id"):
        return out["capture_id"]
    # A new soak can still be explicitly attached to an older reload file
    # without changing it. Include its recorded origin in the content digest.
    source = json.dumps([origin, out], sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(source).hexdigest()


def read_capture(rig, path, runs):
    """Return the parsed observation and the fingerprint of the very bytes parsed."""
    try:
        raw = Path(rig.out, path).read_bytes()
        data = json.loads(raw)
    except (OSError, ValueError, UnicodeError):
        return None, None
    if not isinstance(data, dict):
        return None, None
    run = runs.get(path) or {}
    return data, {"sha256": hashlib.sha256(raw).hexdigest(), "commit": run.get("commit"), "date": run.get("date")}


def historical_paths(runs, name, origin):
    """Count even displaced captures which the copy omitted but the ledger still records."""
    stem, ext = os.path.splitext(name)
    archive = re.compile(re.escape(stem) + r"-\d{8}-\d{6}(?:-\d+)?" + re.escape(ext))
    return [p for p, run in runs.items() if (p == name or archive.fullmatch(p))
            and run.get("commit") == origin.get("commit") and run.get("date") == origin.get("date")]


def post_reload_soak(rig, out, previous, what, runs, origin):
    """Select the soak actually observed with these reloads, including a displaced capture."""
    from rig import kept_versions
    previous_ids = previous.get("capture_ids") or {}
    old = previous_ids.get("soak") if previous_ids.get("reloads") == origin else None
    record = runs.get(RELOAD_PATH) or {}
    reload_ids = {reload_capture_id(out, record)}
    if not out.get("capture_id") and "file_id" in record:
        # A soak may have linked this historical reload before replay gave the
        # ledger a file ID. The caller has already excluded indistinct peers.
        reload_ids.add(reload_capture_id(out, {k: v for k, v in record.items() if k != "file_id"}))
    candidates = [SOAK_PATH] + [path for _, path in reversed(kept_versions(rig.out, SOAK_PATH))]
    linked, historical = [], {}
    for path in candidates:
        data, identity = read_capture(rig, path, runs)
        if data is None or identity["commit"] != origin["commit"]:
            continue
        row = (path, data, identity)
        if data.get("reload_capture_id") in reload_ids:
            linked.append(row)
        elif not data.get("reload_capture_id"):
            historical[path] = row

    if linked:
        path, _, newest = linked[0]
        if not old or old == newest:
            return linked[0]
        prior = next((row for row in linked if row[2] == old), None)
        # A later linked soak can supersede the one already reported. Within
        # one ledger minute its displacement to an archive supplies the order.
        if ((newest["date"] and old.get("date") and newest["date"] > old["date"])
                or (path == SOAK_PATH and prior and newest["date"] == old.get("date"))):
            return linked[0]
        return prior
    if out.get("capture_id"):
        return None

    # A previously issued receipt cannot distinguish two untagged reloads
    # with identical bytes, commit and date. Check the ledger first.
    if not origin["date"] or len(historical_paths(runs, "L10/reloads.json", origin)) != 1:
        return None
    if old:
        return next((row for row in historical.values() if row[2] == old), None)
    soak_origin = dict(origin)
    if (not previous_ids and previous.get("what", "").startswith(what + ". Soak:")
            and previous.get("commit") == origin["commit"] and previous.get("date", "") >= origin["date"]):
        soak_origin["date"] = previous["date"]
    matches = historical_paths(runs, SOAK_PATH, soak_origin)
    return historical.get(matches[0]) if len(matches) == 1 else None


def verdict_1387(rig, verdict, what, reloads=None, live_source=RELOAD_PATH):
    """Combine this reload capture and its own crash observation."""
    import rejudge
    previous = rig.read_json("verdicts.json", {}).get("#1387", {})
    runs = rig.read_json("runs.json", {})
    source, origin = read_capture(rig, "L10/reloads.json", runs)
    peers = historical_paths(runs, "L10/reloads.json", origin) if origin and not source.get("capture_id") else []
    # A modern soak can bind to a legacy reload by its content, unless a
    # displaced capture has the same content (or is missing from the copy).
    indistinct = False
    for peer in peers:
        if peer != "L10/reloads.json":
            other, _ = read_capture(rig, peer, runs)
            if other is None or other == source:
                indistinct = True
                break
    selected = None
    if source and source == reloads and not indistinct:
        selected = post_reload_soak(rig, source, previous, what, runs, origin)
    path, summary, soak_id = selected or (None, None, None)
    sources = {RELOAD_PATH: source} if source else {}
    if summary is None:
        cited = [path.strip() for path in previous.get("evidence", "").split(",")]
        old_soak = next((p for p in cited if p == SOAK_PATH or SOAK_ARCHIVE.fullmatch(p)), None)
        prior_origin = (previous.get("capture_ids") or {}).get("reloads")
        reload_id = previous.get("evidence_ids", {}).get(RELOAD_PATH)
        if reload_id:
            same = rig.run_of("", [RELOAD_PATH], include_ids=True).get("evidence_ids", {}).get(RELOAD_PATH) == reload_id
        else:
            same = (prior_origin == origin if prior_origin else
                    origin and len(historical_paths(runs, RELOAD_PATH, origin)) == 1)
        if previous.get("verdict") == judge.FAILED and old_soak and same and not indistinct:
            if verdict == judge.FAILED:
                rig.log("#1387: reloads independently failed: " + what)
            rig.log("#1387: no %s matching its cited observation; keeping the previous verdict" % old_soak)
            return
        rig.log("#1387: no L10/soak.json matching these reloads")
        rig.verdict("#1387", judge.FAILED if verdict == judge.FAILED else judge.NOT_YET,
                    what + ". Soak: not yet", evidence="L10/reloads.json, L10/sclang-*.txt",
                    kept=rejudge.capture_probe(rig, "#1387", list(sources), sources, live_source), readings={"reloads": verdict})
        return
    sources[path] = summary
    soak_verdict, soak_what = judge.soak_crash(summary)
    combined = next(level for level in (judge.FAILED, judge.NOT_YET, judge.PASSED) if level in (verdict, soak_verdict))
    rig.verdict("#1387", combined, "%s. Soak: %s" % (what, soak_what),
                evidence="L10/reloads.json, %s, L10/sclang-*.txt" % path, judged_from=["L10/reloads.json", path],
                capture_ids={"reloads": origin, "soak": soak_id}, readings={"reloads": verdict, "soak": soak_verdict},
                kept=rejudge.capture_probe(rig, "#1387", list(sources), sources, live_source))


FLASH_WATCH_S = 25
BACKUP_NAMES =["scenes.data.bak"] + ["scenes.data.bak.%d" % n for n in range(2, 10)]


def write_backups(rig, contents, unreadable=None):
    """The nine backup names filled, each with its text, by name."""
    commands = ["cd %s" % DATA]
    for name, text in zip(BACKUP_NAMES, contents):
        commands.append("chmod u+rw -- %s 2>/dev/null; printf '%%s\\n' '%s' > %s" % (name, text, name))
    if unreadable:
        commands.append("chmod 000 -- %s" % unreadable)
    rig.device.ssh(" && ".join(commands))


def backup_sums(rig):
    """{name: cksum} of every scenes backup name there is (an unreadable
    one made readable after the load, to be read)."""
    text = rig.device.ssh("cd %s && for f in scenes.data.bak scenes.data.bak.[2-9]; do [ -e \"$f\" ] && "
                          "chmod u+r -- \"$f\" && echo \"$f $(cksum < \"$f\" | cut -d' ' -f1,2)\"; done; true" % DATA)
    out = {}
    for line in text.splitlines():
        name, _, value = line.partition(" ")
        out[name] = value
    return out


# The driver's say() writes a value's spaces as underscores
GAVE_WAY_FLASH = "hints:old_scenes_backup_removed"


def backup_flashes(line):
    """The hint row's `old scenes backup removed` appearances in one
    watch_flash line (`rig: flashes seen=t:slot:text|...`)."""
    body = line.split("seen=", 1)[-1] if "rig: flashes" in line else ""
    return [part for part in body.split("|") if part.endswith(GAVE_WAY_FLASH)]


def flash_lines(path):
    return [line for line in stamped(path) if "rig: flashes" in line]


def flashes_seen(path, since):
    """The backup flashes in the last watch_flash line written after `since`."""
    seen = []
    for line in flash_lines(path):
        try:
            if float(line.partition(" ")[0]) < since:
                continue
        except ValueError:
            continue
        seen = backup_flashes(line)
    return seen


def judge_backups(rig):
    """#1385 again from L10/backups.json, each trial's flashes read again
    from matron's console (its n-th watch line is the n-th trial's)."""
    saved = rig.read_json(os.path.join(SECTION, "backups.json"), None)
    # the console's path as the run wrote it (an absolute path on its workstation), else beside the evidence
    console = saved.get("matron")
    if console and not os.path.exists(console):
        console = os.path.join(rig.out, SECTION, os.path.basename(console))
    lines = flash_lines(console) if console and os.path.exists(console) else []
    for index, trial in enumerate(saved["trials"]):
        if index < len(lines):
            trial["flashes"] = backup_flashes(lines[index])
    run = rig.run_of("L10/backups.json", "L10/backups.json")  # the run the trials come from, not this one
    rig.save_json(SECTION, "backups", saved, run=run)
    rig.verdict("#1385", *judge.backups_gave_way(saved["trials"]), evidence="L10/backups.json, L10/matron-*.txt")
    return 0


def loaded(rig, key):
    marker = rig.device.lua_value('(function() local m = rig.state().lib.data_files.read(norns.state.data .. '
                                  '"factory.data") return tostring(m and m.loaded and m.loaded["%s"]) end)()' % key)
    return marker not in ("nil", "false", None) and rig.scene().get("scene") not in ("0", None)


def gave_way_trial(rig, key, contents, gone, unreadable, matron):
    write_backups(rig, contents, unreadable)
    before = {name: "%s" % text for name, text in zip(BACKUP_NAMES, contents)}
    since = time.time()
    rig.device.lua("rig.watch_flash(%d)" % FLASH_WATCH_S, wait=0.3)
    section17.load_set(rig, key)
    time.sleep(1)
    is_loaded = loaded(rig, key)
    while time.time() - since < FLASH_WATCH_S + 3:  # the watch's line
        time.sleep(0.5)
    sums = backup_sums(rig)
    by_text = {}
    for name, text in before.items():
        by_text[name] = rig.device.ssh("printf '%%s\\n' '%s' | cksum | cut -d' ' -f1,2" % text).strip()
    lines = [l.partition(" ")[2] for l in stamped(matron) if "scenes in no PSET kept as" in l]
    return {"key": key, "before": by_text, "after": sums, "gone": gone, "unreadable": unreadable, "loaded": is_loaded,
            "flashes": flashes_seen(matron, since), "lines": lines[-1:]}


def backups_and_restore(rig):
    """#1385 and #1389 in one set-aside window: the data set aside (the
    first run loads its set), the nine backup names filled and a set loaded
    (all distinct with the first unreadable: the oldest readable gives way;
    then all readable with .bak.4 a copy of .bak.7: .bak.4 gives way), a
    fourth set loaded, then device.sh restore and the folder compared with
    what set-aside kept. With a kept folder on the device it refuses first,
    recording nothing (the step's precondition, never #1389's verdict)."""
    norns.require_no_window(rig, "backups_and_restore")
    status, text = rig.device_sh("set-aside", timeout=180)
    rig.log("set-aside (%d):\n%s" % (status, text))
    if status != 0 and norns.KEPT_EXISTS in text:
        raise norns.RigError(norns.no_window_text("backups_and_restore", "a kept folder") + ": " + text[-300:])
    if status != 0:
        # no line of set-aside is #1385's or #1389's behavior: whatever stopped it, neither check ran (#2146)
        raise norns.RigError(
            "device.sh set-aside stopped (exit %d) before the window opened, so the backups were never tried and no "
            "verdict is recorded (#1385 and #1389 did not run); what it said: %s. Act on its words, then rerun "
            "`step backups_and_restore` (L10/rig.log).%s" % (status, " ".join(text.split())[-300:],
                                                              section17.engine_fault_text(text)))
    kept = re.search(r"strata-kept-\d{4}-\d{2}-\d{2}", text).group(0)
    rig.set_aside_window(kept)
    trials, sets, sums_kept, paths = [], [], {}, []
    try:
        sums_kept = section17.data_sums(rig, "dust/data/" + kept)
        paths = rig.listen(SECTION)
        rig.load_script()
        for _ in range(180):  # the first run's set
            if rig.status().get("first_run") in ("recalled", "failed"):
                break
            time.sleep(1)
        sets.append("first run")
        distinct = ["rig backup %d" % n for n in range(1, 10)]
        trials.append(gave_way_trial(rig, "cuts", distinct, "scenes.data.bak.2", "scenes.data.bak", paths[0]))
        sets.append("cuts")
        copy = list(distinct)
        copy[3] = copy[6]  # .bak.4 holds .bak.7's bytes
        trials.append(gave_way_trial(rig, "mirror", copy, "scenes.data.bak.4", None, paths[0]))
        sets.append("mirror")
        section17.load_set(rig, "chime")
        sets.append("chime")
        rig.quiet()
    finally:
        # guarded (#2146): raising here skipped the restore, lost the trials' #1385 and replaced any error of the
        # body; the listing is evidence no verdict reads, saved unread (None)
        try:
            listing = rig.device.ssh("ls -A %s" % DATA)
        except Exception as error:  # noqa: BLE001 - the listing unread: listing_before_restore None
            listing = None
            rig.log("backups_and_restore: the data folder could not be listed before the restore (%s)" % error)
        try:
            status, text = rig_module.restore_window(rig)
        except (OSError, norns.RigError, subprocess.TimeoutExpired) as error:
            # device.sh timed out or could not start, or the kept files refused (#2146): a stopped restore with
            # no exit status, the error its text; the window may still be open, so expected.json keeps naming it
            status, text = None, "device.sh restore did not finish (%s: %s)" % (type(error).__name__, error)
        rig.log("restore (%s):\n%s" % (status, text))
        # the reads after the restore are guarded (#2146): one that raises leaves its value unread (None), so
        # #1385 and #1389 are still judged from what the step holds, #1389 NOT YET where it needs the read
        try:
            left = rig.device.ssh("ls -d dust/data/strata-kept-* 2>/dev/null || true").split()
        except Exception as error:  # noqa: BLE001 - the kept folders unread: kept_left None, NOT YET
            left = None
            rig.log("backups_and_restore: the kept folders could not be listed after the restore (%s)" % error)
        if left == [] or (left is None and status == 0):
            # device.sh restore exits 0 only once the kept folder is renamed back: closed, even if unread
            rig.set_aside_window(None)
        if status is None:
            said = ("backups_and_restore: %s; %s" % (text, "no kept folder is left, so the window is closed: rerun "
                    "`step backups_and_restore` for #1389" if left == [] else "the window may still be open. Way "
                    "out: `step restore`, then rerun `step backups_and_restore` for #1389"))
            print(said)
            rig.log(said)
        try:
            sums_restored = section17.data_sums(rig)
        except Exception as error:  # noqa: BLE001 - the checksums unread: sums_restored None, NOT YET
            sums_restored = None
            rig.log("backups_and_restore: the data folder's checksums could not be read after the restore (%s)"
                    % error)
    rig.save_json(SECTION, "backups", {"trials": trials, "listing_before_restore": listing.split() if listing is not None else None,
                                       "matron": paths[0] if paths else None})
    rig.verdict("#1385", *judge.backups_gave_way(trials), evidence="L10/backups.json, L10/matron-*.txt")
    removed = sorted(set(re.findall(r"(scenes\.data\.(?:bak|kept)\S*|\S+\.data\.bak\S*)", text)))
    out = {"status": status, "text": text, "kept_left": left, "sums_before": sums_kept, "sums_restored": sums_restored,
           "removed": removed, "sets": sets}
    rig.save_json(SECTION, "restore", out)
    rig.verdict("#1389", *judge.restore_after_sets(out), evidence="L10/restore.json")
    rig.load_script()
    return 0


# The page states #1377's and #1380's fixes changed (BUFFER, FX, LFO, MAIN synth, SCENES, SEQ, SETUP), each set
# up through the script's own handlers and the driver
PIXEL_STATES = [
    ("MAIN synth", 'rig.goto_page("MAIN")'),
    ("SCENES bank 1", 'rig.goto_page("SCENES"); rig.scenes_goto(1)'),
    ("SEQ cleared", 'rig.goto_page("SEQ"); local S = rig.state(); rig.kept_patterns = {}; '
                    'for v = 1, S.constants.NUM_VOICES do rig.kept_patterns[v] = {} '
                    'for s = 1, S.constants.PATTERN_LENGTH do rig.kept_patterns[v][s] = S.patterns[v][s]; '
                    'S.patterns[v][s] = 0 end end; request_redraw()'),
    ("BUFFER", 'rig.goto_page("BUFFER")'),
    ("LFO", 'rig.goto_page("LFO")'),
    ("FX", 'rig.goto_page("FX")'),
    ("SETUP", 'rig.goto_page("SETUP")'),
]


PIXEL_MAIN = ('local S = rig.state(); rig.pixel_kept = {params = rig.pixel_params("v1_"), voice = S.selected_voice}; '
              'rig.stop_all(); S.lib.ui_keys.select_voice_by(1 - S.selected_voice); params:set("v1_source", 1); '
              'S.lib.types.set(1, "resonator"); rig.status()')
PIXEL_PUT_BACK = ('local S, kept = rig.state(), rig.pixel_kept; '
                  'if rig.kept_patterns then for v, steps in ipairs(rig.kept_patterns) do '
                  'for s, level in ipairs(steps) do S.patterns[v][s] = level end end rig.kept_patterns = nil end; '
                  'if kept then params:set("v1_type", kept.params.v1_type); params:set("v1_source", kept.params.v1_source); '
                  'for id, value in pairs(kept.params) do if params:get(id) ~= value then params:set(id, value) end end; '
                  'S.lib.ui_keys.select_voice_by(kept.voice - S.selected_voice); rig.pixel_kept = nil end; '
                  'rig.goto_page("MAIN"); rig.status()')


def pixels(rig):
    """#1377/#1380: the real frame, a replay of its calls, an independent
    stub redraw from captured inputs, and the two direct geometry checks."""
    results, checks = {}, {"stub_calls_equal": {}}
    try:
        rig.report(PIXEL_MAIN, "status")
        rig.lua('rig.goto_page("MAIN")', wait=1.0)
        time.sleep(0.5)
        marked = rig.capture("l10-marked", SECTION, "marked", mark=True)
        proof = {k: marked[k] for k in ("explained_pixels", "unexplained", "flagged", "folder", "mark")}
        for state, setup in PIXEL_STATES:
            rig.lua(setup, wait=1.0)
            time.sleep(0.5)
            result = rig.capture("l10-" + state.lower().replace(" ", "-"), SECTION, state, matched=True)
            results[state] = {k: result[k] for k in ("explained_pixels", "unexplained", "flagged", "folder")}
            checks["stub_calls_equal"][state] = result.get("stub_calls")
            if result.get("stub_error"):
                results[state]["stub_error"] = result["stub_error"]
            for check in ("type_name_gap", "scenes_box_closed"):
                if result.get(check) is not None:
                    checks[check] = result[check]
    finally:
        rig.report(PIXEL_PUT_BACK, "status")
    rig.save_json(SECTION, "pixels", {"states": results, "proof": proof, "checks": checks})
    for issue in ("#1377", "#1380"):
        rig.verdict(issue, *judge.pixel_exact(results, proof=proof, issue=issue, checks=checks),
                    evidence="L10/pixels.json, L10/rig-l10-*/compare.png")
    return 0
