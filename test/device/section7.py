"""Section 7 of the hardware check (#6), the factory norns (a CM3 on the
standard tier), by technique 6: this Pi 4 on the standard tier, forced
through Strata's own setting, with its cores limited to 600 MHz (the CM3
proxy); and #1388's xrun probe around a buffer load on each tier and
limit. Each step is a function of a Rig (rig.py), registered in
sections.STEPS. The CPU limit is set inside each step and put back by the
run's end (rig.end_run); the tier setting stays until `step tier` puts it
back. See docs/notes/test-harness/device-rig.md (Technique 6).
"""
import json
import os
import re
import struct
import subprocess
import time
import uuid

import consoles
import judge
import late
import norns
import section3
import section1391
import startup
import wavmeasure

SECTION = "7"
LIMIT_KHZ = startup.CM3_PROXY_KHZ
VOICES = 7
WINDOW_S = 20
LISTEN_S = 10.0
ALONE_S = 2.5
ORIGINAL = "tier-original.json"
# an awk loop that keeps one core busy for about a second at full speed:
# its time at full speed and under the limit shows the limit bites
BENCHMARK = ("s=$(date +%s.%N); awk 'BEGIN { for (i = 0; i < 3000000; i++) s += i * i }'; "
             "e=$(date +%s.%N); echo $s $e")
# fast source switches (7.3): each voice in turn every 150 ms through
# synth, buffer 1, the input and voice 2's ring, ten times round; all back
# on their synths at the end
MAX_GRAINS = 'for v = 1, %d do params:set_raw("v" .. v .. "_grain_size", 1) end; ' % VOICES
SWITCH_INTERVAL_S = 0.15
def switches_command(on_done=""):
    """Run the 70 requested changes and the simultaneous return, then acknowledge completion."""
    return ('rig.switches = clock.run(function() local sources = {1, 2, 10, 12} '
            'for k = 0, 69 do local voice = (k %% %d) + 1 '
            'params:set("v" .. voice .. "_source", sources[(k // %d) %% 4 + 1]) clock.sleep(%s) end '
            'for voice = 1, %d do params:set("v" .. voice .. "_source", 1) end %sprint("rig: switches done") end)'
            % (VOICES, VOICES, SWITCH_INTERVAL_S, VOICES, on_done))


SWITCHES = switches_command()

# Observe the applied engine state during the unchanged Lua switch clock.
# The requested ten rounds plus the return to synth fit in eleven samples
# per voice; a twelfth distinct state is enough to disqualify the run.
def source_watch(include_nodes=False):
    # Read the engine's own synth handles only when adding a history entry.
    nodes = (", e.synths[e.grainKey(v)].notNil.binaryValue, e.synths[e.voiceKey(v)].notNil.binaryValue"
             if include_nodes else "")
    return r"""(
~rigSourceWatch.tryPerform(\stop);
~rigSourceHistory = Array.fill(7, { List.new(12) });
~rigSourceWatch = Routine({
    var previous = Main.elapsedTime;
    loop {
        var e = Crone.engine, now = Main.elapsedTime;
        ~rigSourceHistory.do { arg history, v;
            var source = e.grainSource[v], size = e.grainControls[v][\grainSize];
            if ((history.size < 12) and: { history.isEmpty or: {
                (history.last[0] != source) or: { history.last[1] != size }
            } }) { history.add([source, size, (previous * 1000).floor.asInteger, (now * 1000).ceil.asInteger%s]) };
        };
        previous = now;
        0.05.wait
    }
}).play(SystemClock);
"rig-source-watch-on".postln;
)""" % nodes


SOURCE_WATCH = source_watch()
SOURCE_READ = r"""(
~rigSourceHistory.do { arg history, v;
    ("rig-source-row " ++ (v+1) ++ " " ++ history.collect({ arg entry; entry.join(":") }).join(",")).postln;
};
"rig-source-history-end".postln;
)"""
SOURCE_OFF = '~rigSourceWatch.tryPerform(\\stop); ~rigSourceWatch = nil; ~rigSourceHistory = nil; "rig-source-off".postln;'


def source_changes(text, include_nodes=False):
    changes = {}
    for voice, history in re.findall(r"^rig-source-row (\d+) (.*)$", text, re.M):
        try:
            rows = []
            for entry in history.strip().split(","):
                source, size, lower, upper, *nodes = entry.split(":")
                if len(nodes) != (2 if include_nodes else 0):
                    raise ValueError("unexpected source history fields")
                rows.append([int(source), float(size), int(lower), int(upper), *map(int, nodes)])
            changes[voice] = rows
        except ValueError:
            changes[voice] = []
    return changes



def tier_running(status, tier, seconds):
    """True when the running tier (rig.status) is `tier` with `seconds` slots."""
    return status.get("tier") == tier and str(status.get("slot_seconds")) == str(seconds)


def is_cm3(model):
    return "Compute Module 3" in (model or "")


def board_model(rig):
    return rig.device.ssh("tr -d '\\0' < /proc/device-tree/model").strip()


def benchmark_s(rig):
    started, ended = (float(x) for x in rig.device.ssh(BENCHMARK, timeout=60).split()[-2:])
    return round(ended - started, 3)


def limit_cpus(rig):
    """The CM3 proxy's limit set on every core; whether it holds."""
    startup.set_cpu_limit(rig.device, LIMIT_KHZ)
    return startup.cpu_limited(startup.parse_cpus(rig.device.ssh(startup.CPU_LISTING)), LIMIT_KHZ)


def cpus_limited(rig):
    return startup.cpu_limited(startup.parse_cpus(rig.device.ssh(startup.CPU_LISTING)), LIMIT_KHZ)


def setting(rig):
    reply = rig.device.lua('local s = rig.state().lib.performance.setting() '
                           'print("rig-setting " .. s.performance .. " " .. s.buffer_seconds)', wait=3,
                           until="rig-setting")
    found = re.findall(r"rig-setting (\S+) (\d+)", reply)
    return {"performance": found[-1][0], "buffer_seconds": int(found[-1][1])} if found else None


# tier-original.json kept by a rig before #2049, with no window: it is never replaced or applied. The old `step
# tier` ran unwindowed, so inside another step's window too, where the file holds that window's first-run folder's
# setting; with no window open it holds what SETUP had then, the player's own unless an earlier run had changed it.
#
# "Set SETUP back to it" is the answer that can harm (it writes a first-run folder's value over the player's tier),
# and deleting it would lose the player's only record of their tier when it was theirs, so the line never says to
# delete it (only to move it aside, kept), and each answer is given only on corroborated evidence; everything else
# is "cannot tell", which keeps the file and writes nothing. The old code's order (git show
# 0af3f3c3:test/device/section7.py, force_tier, tier and proof; rig.py, preflight and main):
#   preflight's start-up checks: rig.log's `start-up checks (startup/startup-HHMMSS.txt)` entry, its evidence file
#     written just before (its mtime dates the entry), whose kept-folder line names the open window, or none;
#   force_tier, file absent: tier-original.json written (once: it is never rewritten while it exists, so its mtime
#     is when it was kept), then set_setting (a refusal raises), load_script, status, and only then `tier forced`;
#   force_tier, file present: no write; set, load, status, `tier forced`;
#   proof6 logs `technique 6 proof: {...}` after its force_tier, its `as_found` the setting it read just before;
#   tier's put-back: force_tier to the file's values, then the file removed.
# The file's time alone is not evidence: a touch, an editor or a copy moves it later, a backup or `touch -d`
# earlier, into a run that never kept it. So it is corroborated by what that run logged. Conclusive, for either
# answer: the start-up checks logged last before the file's time are dated (their evidence file there, named by no
# other entry, its time of day the entry's within LEGACY_SLACK_S, so a folder copied without its times dates
# nothing), every dated entry is in time order, those checks passed with their kept-folder line, the file is dated
# at most LEGACY_KEPT_WITHIN_S after them, their run (up to the next start-up checks) logged `tier forced`, that line
# is dated (by those checks' date and its time of day) no earlier than the file, and no `technique 6 proof` line of
# that run found a setting other than the file's. A file kept by a run that was refused or killed has no line
# after it and cannot tell: neither answer is safe there, since a file moved into any run that never forced looks
# the same. A window there: the file holds that window's first-run folder's setting (set nothing, move it aside).
# None there, that run's `tier forced` the last in rig.log (a later one may be a put-back, after which this file
# is a later keep's, moved), and no start-up check after it shows a window or a failure: it was kept with no window
# open, so it holds what SETUP had when that run began, the player's own unless an earlier run had already changed
# it (an old no-window run that forced while another file existed), which the rig cannot tell.
LEGACY_CHECK = re.compile(r"no kept data folder but the rig's own open window \(the data is not left set aside\): (.*)$")
LEGACY_OPEN = re.compile(r"set aside by the rig's first run \((strata-kept-[0-9-]+)\)")
LEGACY_ENTRY = re.compile(r"^(\d\d:\d\d:\d\d) (.*)$")
LEGACY_CHECKS = re.compile(r"^start-up checks \((.+)\):$")
LEGACY_PROOF = "technique 6 proof: "
LEGACY_QUOTED = 6
# an evidence file is written just before its entry is logged: a time of day further from the entry's than this
# (an output folder copied without its times, a file touched since) leaves the entry undated
LEGACY_SLACK_S = 5
# How long after its run's start-up checks the old code kept the file. From the checks' evidence write to the keep
# it ran preflight's sclang leftovers' removal and engine probe, the body's driver (send_driver) and then the step:
# `step tier` one setting read; `step proof6` the board, status and setting reads, two busy loops (about 1 s at full
# speed, more than twice that limited), two 10 s CPU windows read every second (about 22 s with their reads) and
# three CPU listings over ssh, then force_tier's setting read and the keep. Each round trip takes well under a
# second to a few seconds on a device that answers, so `step tier` keeps within seconds and proof6, the slower,
# within about a minute: twice that is the bound. The calls' own timeouts allow more, but a call near its timeout
# is a device in trouble, and a keep that slow only reads "cannot tell". A file dated later after its checks was
# not kept there: its time was moved (touch, an editor, a copy without its times).
LEGACY_KEPT_WITHIN_S = 120
DAY_S = 86400
LEGACY_ORIGINAL = "tier-original.json in %s records no window: a rig before #2049 kept it, so nothing is forced or put back. "
LEGACY_INSIDE = (
    "The start-up checks logged last before it list the set-aside window %s; it was %s, so it holds that window's "
    "first-run folder's setting (%s), not the player's. By hand: set nothing in SETUP, and move the file aside "
    "(rename it and keep it; never delete it)")
LEGACY_FORCED_AFTER = (
    "; but the tier was forced with no window open after it was kept (%s): the player's own folder was forced then, "
    "and their earlier setting was kept nowhere, so check SETUP's tier with the player")
LEGACY_OUTSIDE = (
    "The start-up checks logged last before it passed and list no kept folder; it was %s, that line is the last "
    "`tier forced` in rig.log, and no start-up check after it shows a window or a failure: it was kept by a run with "
    "no window open, so it holds what SETUP had when that run began (%s), which is the player's own setting unless "
    "an earlier run had already changed it, and the rig cannot tell which. By hand: with the player's folder in "
    "place (no window open), note SETUP's tier and slot length, compare them with it and set them back in SETUP if "
    "they differ; then move the file aside (rename it and keep it)")
LEGACY_MEASURED = ("kept %d s after those checks (at most %d s) at %s, and its run's `tier forced` line logged %d s "
                   "after it")
LEGACY_UNKNOWN = (
    "The rig cannot tell where it was kept (%s). The player's own setting is on SETUP's page: write nothing over it "
    "unless the no-window case below is shown, and keep the file until then. In rig.log, find the start-up checks "
    "logged last before the file's time (%s; each entry's evidence file under startup/ carries its date); the file "
    "is theirs only if it is dated at most %d s after them and their run logged `tier forced` after the file's time "
    "(a file whose time was moved by a touch, an editor or a copy is not). (1) If they passed, their `no kept data "
    "folder` line lists no strata-kept folder, their `tier forced` line is the last in rig.log, and no start-up "
    "check after it lists one or failed, the file was kept by a run with no window open and holds what SETUP had "
    "when that run began (%s), the player's own setting unless an earlier run had already changed it, which the rig "
    "cannot tell: with their folder in place, note SETUP's tier and slot length, compare them with it and set them "
    "back in SETUP if they differ, then move the file aside. (2) If they read `set aside by the rig's first run`, it "
    "holds that window's first-run folder's setting: set nothing, and move the file aside (never delete it). "
    "Otherwise leave it and SETUP as they are")


def legacy_log(rig):
    """rig.log's start-up checks, `tier forced` and `technique 6 proof`
    lines, in order (None for no rig.log): each a dict of its kind
    ("checks", "forced" or "proof"), its time of day and text; checks also
    its window (the kept folder's name, "" for none, None for no kept-folder
    line), whether any check failed, the kept-folder line, and its date: its
    evidence file's time, None when the file is gone or another entry names
    the same file; a proof its `as_found` setting (None if unreadable)."""
    try:
        with open(rig.log_path, encoding="utf-8", errors="replace") as handle:
            lines = handle.read().splitlines()
    except OSError:
        return None
    entries, current = [], None
    for line in lines:
        entry = LEGACY_ENTRY.match(line)
        if entry:
            current = None
            at, text = entry.groups()
            checks = LEGACY_CHECKS.match(text)
            if checks:
                current = dict(kind="checks", time=at, text=text, path=checks.group(1), window=None, failed=False,
                               kept_line="")
                entries.append(current)
            elif text.startswith("tier forced: "):
                entries.append(dict(kind="forced", time=at, text=text))
            elif text.startswith(LEGACY_PROOF):
                try:
                    found = json.loads(text[len(LEGACY_PROOF):])["as_found"]["setting"]
                except (ValueError, KeyError, TypeError):
                    found = None
                entries.append(dict(kind="proof", time=at, text=text, setting=found))
            continue
        if current is not None:
            current["failed"] = current["failed"] or line.startswith("FAIL")
            check = LEGACY_CHECK.search(line)
            if check:
                opened = LEGACY_OPEN.search(check.group(1))
                current["window"] = opened.group(1) if opened else ""
                current["kept_line"] = line.strip()
    named = {}
    for entry in entries:
        if entry["kind"] == "checks":
            name = os.path.basename(entry["path"])
            named[name] = named.get(name, 0) + 1
    for entry in entries:
        if entry["kind"] != "checks":
            continue
        entry["date"] = None
        if named[os.path.basename(entry["path"])] == 1:
            # the path logged, else the same name in this folder's startup/ (an output folder moved since)
            for path in (os.path.join(rig.out, entry["path"]),
                         os.path.join(rig.out, "startup", os.path.basename(entry["path"]))):
                if os.path.isfile(path):
                    written = os.path.getmtime(path)
                    apart = (legacy_seconds(entry["time"]) - int(written - legacy_midnight(written))) % DAY_S
                    if min(apart, DAY_S - apart) <= LEGACY_SLACK_S:
                        entry["date"] = written
                    break
    return entries


def legacy_seconds(time_of_day):
    hours, minutes, seconds = (int(part) for part in time_of_day.split(":"))
    return hours * 3600 + minutes * 60 + seconds


def legacy_midnight(seconds):
    return time.mktime(time.localtime(seconds)[:3] + (0, 0, 0, 0, 0, -1))


def legacy_line_date(checks, line):
    """A line's date (whole seconds) from the dated start-up checks of its
    run: their entry's time of day placed on their evidence file's day, and
    the line's time of day the first after it."""
    entry = legacy_midnight(checks["date"]) + legacy_seconds(checks["time"])
    if entry - checks["date"] > DAY_S / 2:
        entry -= DAY_S
    elif checks["date"] - entry > DAY_S / 2:
        entry += DAY_S
    return int(entry) + (legacy_seconds(line["time"]) - legacy_seconds(checks["time"])) % DAY_S


def legacy_kept_time(rig):
    """tier-original.json's time (when it was kept), or None."""
    try:
        return os.path.getmtime(os.path.join(rig.out, ORIGINAL))
    except OSError:
        return None


def legacy_stamp(seconds):
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(seconds)) if seconds is not None else "unread"


def legacy_quote(entries):
    """The rig.log lines read, as written (time and text), each checks entry
    with its kept-folder line and its evidence file's date."""
    quoted = []
    for entry in entries:
        if entry["kind"] == "checks":
            quoted.append("%s %s [dated %s] %s" % (entry["time"], entry["text"], legacy_stamp(entry["date"]),
                                                  entry["kept_line"] or "(no kept-folder line)"))
        else:
            quoted.append("%s %s" % (entry["time"], entry["text"]))
    return " | ".join(quoted)


def legacy_case(rig, values=None):
    """Where a legacy tier-original.json (its setting `values`, else read
    from the file) was kept, from its time corroborated by rig.log:
    ("inside", window, read, forced after with no window, measured),
    ("outside", None, read, [], measured) or ("unknown", why, read, [],
    None); measured is the file's time, its gap after its checks and its
    run's `tier forced` line's after it."""
    if values is None:
        values = {key: (rig.read_json(ORIGINAL, None) or {}).get(key) for key in ("performance", "buffer_seconds")}
    entries = legacy_log(rig)
    if entries is None:
        return "unknown", "no rig.log in this folder", [], [], None
    kept = legacy_kept_time(rig)
    forced = [entry for entry in entries if entry["kind"] == "forced"]
    if kept is None:
        return "unknown", "the file's time cannot be read", forced[-LEGACY_QUOTED:], [], None
    dated = [entry["date"] for entry in entries if entry["kind"] == "checks" and entry["date"] is not None]
    if dated != sorted(dated):
        return "unknown", "the start-up checks' evidence files are out of time order", forced[-LEGACY_QUOTED:], [], None
    before = [index for index, entry in enumerate(entries)
              if entry["kind"] == "checks" and entry["date"] is not None and entry["date"] <= kept]
    if not before:
        return ("unknown", "no start-up checks in rig.log are dated before it was kept (the log begins later, or their "
                "evidence files are gone)", forced[-LEGACY_QUOTED:], [], None)
    start = before[-1]
    own = entries[start]
    end = next((index for index in range(start + 1, len(entries)) if entries[index]["kind"] == "checks"),
               len(entries))
    run = entries[start + 1:end]
    line = next((entry for entry in run if entry["kind"] == "forced"), None)
    read = [own] + ([line] if line else [])
    if own["failed"] or own["window"] is None:
        return "unknown", "the start-up checks before it failed or list no data folders", read, [], None
    gap = kept - own["date"]
    if gap > LEGACY_KEPT_WITHIN_S:
        return ("unknown", "it is dated %d s after the start-up checks logged last before it, more than the %d s the "
                "old rig took from them to its keep: its time was moved" % (gap, LEGACY_KEPT_WITHIN_S), read, [], None)
    if line is None:
        return ("unknown", "the run of the start-up checks logged last before it logged no `tier forced`: it was "
                "refused or killed, or the file's time was moved into a run that never forced", read, [], None)
    after = legacy_line_date(own, line) - int(kept)
    if after < 0:
        return ("unknown", "its run's `tier forced` line was logged %d s before the file's time: its time was moved"
                % -after, read, [], None)
    found = [entry for entry in run if entry["kind"] == "proof" and entry["setting"] != values]
    if found:
        return ("unknown", "its run's proof6 found the setting %s, not the file's" % found[0]["setting"],
                read + found[:1], [], None)
    measured = (kept, gap, after)
    if own["window"]:
        # a `tier forced` with no window open after the keep forced the player's folder while the file existed
        window, unwindowed = own["window"], []
        for entry in entries[start + 1:]:
            if entry["kind"] == "checks":
                window = entry["window"]
            elif entry["kind"] == "forced" and window == "":
                unwindowed.append(entry)
        return "inside", own["window"], read + unwindowed[-LEGACY_QUOTED:], unwindowed, measured
    if forced[-1] is not line:
        return ("unknown", "a `tier forced` line comes after its run's: it may be a put-back, after which the file is "
                "a later keep's", read + forced[-1:], [], None)
    since = [entry for entry in entries[end:] if entry["kind"] == "checks"]
    against = [entry for entry in since if entry["failed"] or entry["window"] != ""]
    if against:
        return ("unknown", "a start-up check after the last `tier forced` line shows a window open or a failure",
                read + against[:LEGACY_QUOTED], [], None)
    return "outside", None, read, [], measured


def legacy_original_text(rig, kept):
    """What to do by hand with a tier-original.json kept before #2049: the
    case its time and rig.log show conclusively, or both cases and how to
    tell them apart; with the rig.log lines read, quoted, and the gaps
    measured."""
    values = {key: kept.get(key) for key in ("performance", "buffer_seconds")}
    case, detail, read, unwindowed, measured = legacy_case(rig, values)
    head = LEGACY_ORIGINAL % rig.out
    if measured:
        measures = LEGACY_MEASURED % (measured[1], LEGACY_KEPT_WITHIN_S, legacy_stamp(measured[0]), measured[2])
    if case == "inside":
        text = LEGACY_INSIDE % (detail, measures, values)
        if unwindowed:
            text += LEGACY_FORCED_AFTER % legacy_quote(unwindowed[-LEGACY_QUOTED:])
    elif case == "outside":
        text = LEGACY_OUTSIDE % (measures, values)
    else:
        text = LEGACY_UNKNOWN % (detail, legacy_stamp(legacy_kept_time(rig)), LEGACY_KEPT_WITHIN_S, values)
    return head + text + ". rig.log lines read: " + (legacy_quote(read) or "none")


def tier_window(rig, what):
    """The set-aside window the tier is forced in (#2049): its kept folder's
    name and identity. Strata's performance.data is written only in the
    window's first-run folder, never the player's. A tier-original.json kept
    before #2049 (no window) refuses here with its by-hand line, read from
    the output folder alone (#2121): with no window open after the window's
    refusal, with one open before anything but the window check reaches the
    device, so `step proof6` never runs its benchmark and CPU windows first
    and neither step writes anything."""
    try:
        kept = rig.read_json(ORIGINAL, None)
    except (OSError, ValueError) as error:  # corrupt or unreadable: named, never guessed at (round 1 of #2121's fix)
        kept, legacy = None, ("tier-original.json in %s could not be read (%s): nothing is forced or put back; look "
                              "at it, then move it aside (rename it and keep it; never delete it)" % (rig.out, error))
    else:
        legacy = legacy_original_text(rig, kept) if isinstance(kept, dict) and "window" not in kept else None
    try:
        name = norns.require_window(rig, what)
    except norns.RigError as refusal:
        if legacy:
            raise norns.RigError("%s. %s" % (refusal, legacy)) from refusal
        raise
    if legacy:
        raise norns.RigError(legacy)
    window = norns.open_window_identity(rig)
    if window[0] != name:
        raise norns.RigError("%s: expected.json names the window %s, but the device's kept folder is %s"
                             % (what, name, window[0]))
    return window


def force_tier(rig, choice, seconds, what="tier"):
    """Strata's own setting (SETUP's set_setting) written in the open
    window's first-run folder, then Strata loaded again so the engine
    allocates on it; the setting as found kept once per window
    (tier-original.json, with the window's name and identity) for `step
    tier` to put back. One kept in another window, whose first-run folder
    went with it, is moved aside (keep_earlier) and this window's kept in
    its place. Returns the running tier (rig.status)."""
    window = tier_window(rig, what)  # refuses a legacy tier-original.json (#2121)
    kept = rig.read_json(ORIGINAL, None)
    if kept is not None and not norns.same_window(kept, *window):
        import rig as rig_module
        moved = rig_module.keep_earlier(os.path.join(rig.out, ORIGINAL))
        rig.log("tier-original.json was kept in another window (%s); its first-run folder is gone, so it is kept "
                "aside as %s and this window's setting kept in its place" % (norns.window_text(
                    kept["window"], kept.get("window_id")), moved))
        kept = None
    if kept is None:
        rig.write_json_atomic(ORIGINAL, dict(setting(rig), window=window[0], window_id=window[1]))
    reply = rig.device.lua('local p = rig.state().lib.performance print("rig-set " .. tostring('
                           'p.set_setting("performance", "%s")) .. " " .. tostring(p.set_setting("buffer_seconds", %d)))'
                           % (choice, int(seconds)), wait=3, until="rig-set")
    if "rig-set true true" not in reply:
        raise norns.RigError("the setting %s %s was refused: %r" % (choice, seconds, reply[-200:]))
    rig.load_script()
    status = rig.status()
    rig.log("tier forced: setting %s %s s, running %s with %s s slots" % (choice, seconds, status.get("tier"),
                                                                          status.get("slot_seconds")))
    return status


def xrun_count(rig):
    """The xruns since the last read (each read clears matron's count)."""
    return int(float(rig.report("rig.audio()", "audio")["xruns"]))


def window(rig, seconds=WINDOW_S):
    """norns' CPU readout (the JACK load home shows) read every second
    for `seconds`, and the xruns in that time (no recorder runs in it)."""
    xrun_count(rig)
    loads, xruns = [], 0
    for _ in range(int(seconds)):
        time.sleep(1)
        audio = rig.report("rig.audio()", "audio")
        loads.append(float(audio["cpu"]))
        xruns += int(float(audio["xruns"]))
    return {"jack_cpu_max": max(loads), "jack_cpu_mean": round(sum(loads) / len(loads), 1), "xruns": xruns,
            "window_s": int(seconds), "jack_cpu": loads}


# Live voices and their outstanding release and cut tails; persistent
# stages, ring writers and effects remain part of Strata's idle load.
VOICE_NODES = ("{ var e = Crone.engine; var primary = (0..(e.numVoices - 1)).sum { arg v; "
               "e.synths[e.voiceKey(v)].notNil.binaryValue + e.synths[e.grainKey(v)].notNil.binaryValue "
               "+ e.releasingSynths[v].size + e.fadingSynths[v].size + e.cuttingSynths[v].size }; "
               "[primary, e.recordSynths.count(_.notNil), e.heldNoteCount, e.cuttingNoteRecords.size].join(\",\") }.value")


def idle_state(rig):
    state = {}
    try:
        state.update(rig.status())
        state.update(rig.scene())
        state["core_limits_khz"] = [limit for _, limit in startup.parse_cpus(rig.device.ssh(startup.CPU_LISTING))]
        values = [int(value) for value in rig.device.sc_value(VOICE_NODES).split(",")]
        if len(values) == 4:
            state.update(zip(("server_voice_nodes", "record_nodes", "held_notes", "cutting_notes"), values))
    except (norns.RigError, ValueError) as error:
        state["read_error"] = str(error)
    return state


def idle_control(rig):
    """The same step's 30 s at standard/600 with Strata loaded and idle.
    Wait for a voice's release before starting the xrun count."""
    kept = late.quiet_strata(rig)
    try:
        deadline = time.monotonic() + 60
        before = idle_state(rig)
        while (before.get("server_voice_nodes", 0) or before.get("held_notes", 0)
               or before.get("cutting_notes", 0)) and time.monotonic() < deadline:
            time.sleep(0.5)
            before = idle_state(rig)
        control = {"before": before}
        if judge.proxy_idle(before):
            xrun_count(rig)
            time.sleep(judge.PROXY_IDLE_SECONDS)
            control.update(xruns=xrun_count(rig), window_s=judge.PROXY_IDLE_SECONDS, after=idle_state(rig))
        return control
    finally:
        late.unquiet_strata(rig, kept)


def recorded_channels(rig, seconds, name, **options):
    """Keep a recorder or WAV read failure alongside the other observations."""
    try:
        _, summary = rig.record(seconds, name, SECTION, **options)
    except (norns.RigError, OSError, subprocess.SubprocessError, ValueError, struct.error, ZeroDivisionError) as error:
        return [], str(error)
    if not isinstance(summary, dict) or not isinstance(summary.get("channels"), list) or not summary["channels"]:
        return [], "no WAV channels in the recording summary"
    return summary["channels"], None


def listen(rig, name):
    channels, error = recorded_channels(rig, LISTEN_S, name)
    result = listen_summary(channels)
    if error is not None:
        result["read_error"] = error
    return result


def listen_summary(channels):
    rows = [c if isinstance(c, dict) else {} for c in channels]
    result = {k: [c.get(k) for c in rows] for k in ("silent", "dropouts_measurable", "rms_db")}
    for k in ("dropouts", "zero_runs"):
        result[k] = [len(c[k]) if isinstance(c.get(k), list) else None for c in rows]
    return result


def voices_alone(rig, name):
    """Each voice alone (the other six muted) for 2.5 s: its level, and
    the voices silent alone."""
    silent, levels, channels, errors = [], {}, {}, {}
    try:
        for voice in range(1, VOICES + 1):
            rig.report('rig.mute_all(true); params:set("v%d_mute", 0); rig.status()' % voice, "status")
            time.sleep(0.5)
            rows, error = recorded_channels(rig, ALONE_S, "%s-v%d" % (name, voice), keep=True)
            if error is not None:
                errors[voice] = error
                continue
            rows = [c if isinstance(c, dict) else {} for c in rows]
            levels[voice] = [c.get("rms_db") for c in rows]
            channels[voice] = [{key: c.get(key) for key in ("peak_db", "rms_db")} for c in rows]
            if len(rows) == 2 and all(c.get("silent") is True for c in rows):
                silent.append(voice)
    finally:
        rig.report("rig.mute_all(false); rig.status()", "status")
    return silent, levels, channels, errors


# Read each running node from scsynth, including its gate. A lost set on
# the way to the server must not qualify on the strength of the language's
# desired controls. Node IDs select the particular voice, grain and stage.
WORKLOAD_SC = r"""(
var e = Crone.engine, server = e.context.server, mark = "%s", bufferWork = %s;
var pending = Dictionary.new, responder, read;
read = { arg v, role, node, controls;
    var prefix = mark ++ " node " ++ v ++ " " ++ role ++ " ";
    if (node.isNil) {
        (prefix ++ "absent").postln
    } {
        pending[node.nodeID] = [prefix ++ node.defName, controls];
        server.sendMsg(*(['/s_get', node.nodeID] ++ controls))
    }
};
responder = OSCFunc({ arg msg;
    var row = pending[msg[1]];
    if (row.notNil and: { msg[2,4..] == row[1] }) {
        (row[0] ++ " " ++ msg[2..].join(" ")).postln;
        pending.removeAt(msg[1])
    }
}, '/n_set', server.addr);
SystemClock.sched(1, { responder.free; (mark ++ " done").postln; nil });
if (bufferWork) { (mark ++ " slot " ++ e.buffersL[0].bufnum ++ " " ++ e.buffersR[0].bufnum).postln };
7.do { arg v;
    var grain = e.synths[e.grainKey(v)], controls = #[gate, grainSize], mix = #[voiceMute];
    (mark ++ " source " ++ v ++ " " ++ e.grainSource[v]).postln;
    if (bufferWork and: { v == 0 }) {
        mix = #[voiceMute, filterType, filterFreq, filterRes, filterMix];
        if (grain.notNil and: { grain.defName.asSymbol == 'strataGrainBuf' }) {
            controls = controls ++ #[reverseProb, pitchJitter, bufnumL, bufnumR, bufFrames]
        }
    };
    read.value(v, "grain", grain, controls);
    read.value(v, "voice", e.synths[e.voiceKey(v)], #[gate]);
    read.value(v, "mix", e.synths[e.voiceMixKey(v)], mix);
};
)"""


def measured_status(rig):
    try:
        return rig.status()
    except (norns.RigError, OSError) as problem:
        return {"read_error": str(problem)}


def workload_state(rig, item, status):
    state = {**status, "voices": [{} for _ in range(VOICES)]}
    mark = "rig-workload-" + uuid.uuid4().hex
    end = mark + " done"
    try:
        reply = rig.device.sc(WORKLOAD_SC % (mark, "true" if item == "7.4" else "false"), wait=4, until=end)
        lines = reply.splitlines()
        if end not in lines:
            return dict(state, read_error="server control read did not finish")
        for line in lines:
            if not line.startswith(mark + " ") or line == end:
                continue
            _, kind, *fields = line.split()
            if kind == "slot":
                state["slot_buffers"] = [int(n) for n in fields]
                continue
            index = int(fields[0])
            if not 0 <= index < VOICES:
                raise ValueError("unknown voice in server control reply")
            if kind == "source":
                state["voices"][index]["source"] = int(fields[1])
            elif kind == "node":
                _, role, synth, *pairs = fields
                if len(pairs) % 2:
                    raise ValueError("incomplete server control pair")
                node = {"def": synth, **{k: float(v) for k, v in zip(pairs[::2], pairs[1::2])}}
                state["voices"][index][role] = None if synth == "absent" else node
    except (IndexError, ValueError, norns.RigError, OSError) as problem:
        state["read_error"] = str(problem)
    return state


def measure(rig, item, name, alone=False):
    """One item's figures under the proxy: the tier and the limit, the
    CPU window, a listen, each voice alone (7.3), the engine probe and the
    console faults."""
    status = measured_status(rig)
    out = {"tier": status.get("tier"), "slot_seconds": status.get("slot_seconds"), "cpu_limited": cpus_limited(rig)}
    if item in ("7.2", "7.4"):
        out["workload_before"] = workload_state(rig, item, status)
    out.update(window(rig))
    out["listen"] = listen(rig, name)
    if item in ("7.2", "7.4"):
        out["workload_after"] = workload_state(rig, item, measured_status(rig))
    if alone:
        out["voices_silent"], out["voice_db"], out["solo_channels"], out["solo_errors"] = voices_alone(rig, name)
    out["probe"] = rig.probe_engine(SECTION)
    return out


def finish(rig, item, name, out, control):
    """The item's evidence saved, then judged as `rig.sh rejudge` judges it
    (with the proxy's idle background and clock sweep, rejudge.background)."""
    import rejudge
    out["idle_control"] = control
    out["consoles"], out["faults"] = rig.quiet(out)
    if item == "17.10":
        with open(out["consoles"][0], encoding="utf-8", errors="replace") as handle:
            out["loaded_sets"] = judge.loaded_sets(handle)
    rig.save_json(SECTION, name, out)
    entry = next(e for e in rejudge.ENTRIES if e[0] == item)
    rig.verdict(item, *entry[2](rig, out), evidence="%s/%s.json" % (SECTION, name))


def proof(rig):
    """Technique 6 shown failing first: on the tier as found, the
    standard-tier check must fail; on the cores as found, the limit check
    must fail; then the limit set (the busy loop slower by more than two)
    and the standard tier forced (both checks pass). 7.1 is judged from
    the board and auto's choice as found. Only inside the set-aside window,
    whose first-run folder the tier is forced in (#2049)."""
    tier_window(rig, "proof6")
    out = {"model": board_model(rig)}
    found = rig.status()
    original = setting(rig)
    out["as_found"] = {"setting": original, "tier": found.get("tier"), "slot_seconds": found.get("slot_seconds")}
    out["tier_check_fails_unforced"] = not tier_running(found, "standard", 16)
    out["limit_check_fails_unlimited"] = not cpus_limited(rig)
    out["benchmark_full_s"] = benchmark_s(rig)
    out["jack_cpu_full"] = window(rig, 10)
    out["limit_holds"] = limit_cpus(rig)
    out["benchmark_limited_s"] = benchmark_s(rig)
    out["jack_cpu_limited"] = window(rig, 10)
    out["slowdown"] = round(out["benchmark_limited_s"] / out["benchmark_full_s"], 2)
    status = force_tier(rig, "standard", 16, "proof6")
    out["tier_check_passes_forced"] = tier_running(status, "standard", 16)
    out["forced"] = {"tier": status.get("tier"), "slot_seconds": status.get("slot_seconds")}
    out["proved"] = (out["tier_check_fails_unforced"] and out["limit_check_fails_unlimited"] and out["limit_holds"]
                     and out["slowdown"] > 2.0 and out["tier_check_passes_forced"])
    rig.save_json(SECTION, "technique6-proof", out)
    auto = {"model": out["model"], "auto_tier": found.get("tier") if (original or {}).get("performance") == "auto"
            else "not auto (%s)" % original, "slot_seconds": found.get("slot_seconds")}
    rig.save_json(SECTION, "tier-auto", auto)
    rig.verdict("7.1", *judge.tier_auto(auto), evidence="7/tier-auto.json")
    rig.log("technique 6 proof: %s" % json.dumps({k: out[k] for k in out if k not in ("jack_cpu_full",
                                                                                        "jack_cpu_limited")}))
    return 0 if out["proved"] else 1


def tier(rig, choice=None, seconds=None):
    """The tier setting forced in the open window's first-run folder (`step
    tier standard 16`), or with no arguments put back to tier-original.json's
    (then that file removed), only in the window it was kept in (#2049)."""
    if choice is None:
        window = tier_window(rig, "tier")  # refuses a legacy tier-original.json (#2121)
        original = rig.read_json(ORIGINAL, None)
        if original is None:
            rig.log("no tier-original.json: the setting was never forced")
            return 0
        if not norns.same_window(original, *window):
            raise norns.RigError(
                "tier-original.json was kept in the set-aside window %s, not the one open now (%s): nothing put "
                "back. Its setting belonged to that window's first-run folder, which went with it; the player's own "
                "setting is never forced (the tier is forced only inside a window). Remove %s/tier-original.json "
                "by hand, or force the tier in this window, which keeps it aside" % (
                    norns.window_text(original["window"], original.get("window_id")), norns.window_text(*window),
                    rig.out))
        force_tier(rig, original["performance"], original["buffer_seconds"])
        os.remove(os.path.join(rig.out, ORIGINAL))
        found = setting(rig)
        return 0 if found == {k: original[k] for k in ("performance", "buffer_seconds")} else 1
    force_tier(rig, choice, int(seconds))
    return 0


def cm3(rig):
    """7.2 to 7.4 under the CM3 proxy (the standard tier forced first by
    `step proof6` or `step tier standard 16`): seven voices on their
    synths; then grain size at maximum on all seven and fast source
    switches; then voice 1 on a buffer with reverse, pitch jitter and its
    filter on, the other six still at maximum."""
    norns.require_window(rig, "cm3")
    if not limit_cpus(rig):
        raise norns.RigError("the 600 MHz limit did not hold")
    control = idle_control(rig)
    rig.listen(SECTION)
    rig.report('rig.goto_page("MAIN"); rig.mute_all(false); for v = 1, %d do params:set("v" .. v .. "_source", 1) end; '
               'rig.start_all(); rig.status()' % VOICES, "status")
    time.sleep(5)
    out = measure(rig, "7.2", "seven-synths")
    finish(rig, "7.2", "seven-synths", out, control)
    # 7.3
    rig.listen(SECTION)
    rig.report(MAX_GRAINS + "rig.status()", "status")
    # Read every control before switching. Physical seconds differ with the
    # spec; its raw maximum is always 1 on the control that actually ran.
    sizes = rig.device.lua_value('(function() local t = {} for v = 1, %d do '
                                 't[v] = params:get_raw("v" .. v .. "_grain_size") end '
                                 'return table.concat(t, ",") end)()' % VOICES)
    try:
        rig.device.sc(SOURCE_WATCH, wait=3, until="rig-source-watch-on")
        reply = rig.device.lua(SWITCHES, wait=20, until="rig: switches done")
        switched = "rig: switches done" in reply
        time.sleep(3)
        history = source_changes(rig.device.sc(SOURCE_READ, wait=3, until="rig-source-history-end"))
    finally:
        norns.sc_confirmed(rig.device, SOURCE_OFF, "rig-source-off", "the source watch's removal (section7.SOURCE_OFF)",
                           wait=3)
    out = measure(rig, "7.3", "max-size-switches", alone=True)
    out["switches_done"] = switched
    out["source_changes"] = history
    out["grain_size_raw"] = [float(value) for value in sizes.split(",")]
    finish(rig, "7.3", "max-size-switches", out, control)
    # 7.4
    signals = section3.make_signals(rig)
    rig.listen(SECTION)
    rig.report('load_buffer(1, "%s"); rig.status()' % signals["long"], "status")
    section3.wait_loaded(rig, 1, limit=120)
    rig.report('params:set("v1_source", 2); params:set("v1_reverse", 50); params:set("v1_pitch_jitter", 6); '
               'params:set("v1_filter_type", 3); params:set("v1_filter_freq", 800); params:set("v1_filter_res", 0.5); '
               'params:set("v1_filter_mix", 1); rig.status()', "status")
    time.sleep(5)
    out = measure(rig, "7.4", "buffer-variation-filter")
    finish(rig, "7.4", "buffer-variation-filter", out, control)
    rig.report('rig.stop_all(); params:set("v1_filter_mix", 0); params:set("v1_reverse", 0); '
               'params:set("v1_pitch_jitter", 0); params:set("v1_source", 1); rig.status()', "status")
    return 0


def halo_state(rig):
    """Which scene and voices are actually sounding at a window edge."""
    state = rig.scene()
    reply = rig.device.sc(section1391.SC_VOICES, wait=3, until="rig-voices-sc")
    state["engine_voices"] = section1391.parse_voices(reply, "rig-voices-sc")
    reply = rig.device.sc_value(r"(1..2).collect { arg v; var g = Crone.engine.grainControls[v]; "
                                r'[g[\grainSize], g[\grainDensity]].join(":") }.join(",")')
    try:
        state["reader_grains"] = [[float(x) for x in row.split(":")] for row in reply.split(",")]
    except ValueError:
        state["reader_grains"] = None
    return state


def growing_recording(rig, handle, timeout=10):
    """Two reads of the new recorder's file with actual growth between.
    A recording of this name is unique to this invocation."""
    deadline = time.monotonic() + timeout
    previous = 0
    while time.monotonic() < deadline:
        text = rig.device.ssh("stat -c %s -- " + handle["remote"] + " 2>/dev/null || true").strip()
        size = int(text) if text.isdigit() else 0
        if 0 < previous < size:
            return [previous, size]
        previous = size
        time.sleep(0.1)


def listen_frames(channels, rate, span):
    section = wavmeasure.analyze([c[span[0]:span[1]] for c in channels], rate)["channels"]
    return listen_summary(section)


def halo(rig):
    """17.10 under the CM3 proxy: `mirror` loaded (inside a set-aside
    window: a set load replaces the scenes), its first scene `halo`
    recalled, norns' CPU readout read every second for a minute, then a
    listen, the probe and the consoles."""
    norns.require_window(rig, "halo")
    import section17
    if not limit_cpus(rig):
        raise norns.RigError("the 600 MHz limit did not hold")
    rig.listen(SECTION)
    out = {"load_s": section17.load_set(rig, "mirror")}
    # The same JACK recorder runs in the idle control and throughout the
    # workload. Reset its launch/connection xruns before either window.
    launched = time.monotonic()
    handle = rig.record_start(150, "halo-minute-%d" % time.time_ns())
    capture = {"wav": handle["name"] + ".wav"}
    try:
        capture["ready_bytes"] = growing_recording(rig, handle)
        capture["ready_s"] = time.monotonic() - launched
        time.sleep(consoles.RECORDER_EDGE_S)
        control = idle_control(rig)
        scene = rig.report("recall_scene(1, 0); rig.scene()", "scene")
        out["scene"] = scene.get("name")
        time.sleep(3)
        status = rig.status()
        out.update({"tier": status.get("tier"), "slot_seconds": status.get("slot_seconds"),
                    "cpu_limited": cpus_limited(rig)})
        out["halo_before"] = halo_state(rig)
        begin = time.monotonic() - launched
        out.update(window(rig, 60))
        capture["cpu_s"] = [begin, time.monotonic() - launched]
        capture["end_bytes"] = growing_recording(rig, handle)
        out["halo_after"] = halo_state(rig)
    finally:
        try:
            path, _ = rig.record_finish(handle, SECTION, keep=True, analyze=False)
        except (OSError, norns.RigError, subprocess.TimeoutExpired) as error:
            path = None
            capture["error"] = str(error)
    out["audio_capture"] = capture
    if path:
        try:
            rate, channels = wavmeasure.read_wav(path)
            capture.update(rate=rate, frames=[len(c) for c in channels], file_bytes=os.path.getsize(path))
            spans = judge.halo_audio_bounds(capture)
            if spans:
                out["listen"] = listen_frames(channels, rate, spans[0])
                out["inner_listen"] = listen_frames(channels, rate, spans[1])
        except (OSError, ValueError) as error:
            capture["error"] = str(error)
    out["probe"] = rig.probe_engine(SECTION)
    finish(rig, "17.10", "halo", out, control)
    return 0


SAVE_TAKE_WAIT_S = 30.0  # the 16 s take's start and end, as long as the loaded poll after it (120 x 0.25 s)


def save_take(rig):
    """7.5 under the CM3 proxy: the patterns playing (K2 on SEQ), a 16 s
    take recorded into buffer 8 from the master before its effects (K3 on
    BUFFER), then saved with ALT+K3 while E2 turns every 100 ms; matron's
    longest clock wait and the hint row's flashes watched in matron. The
    slot's state before the press and the take's own engine reports are
    kept (`take`, #2033): only a take seen recording and ending is judged."""
    norns.require_window(rig, "save_take")
    if not limit_cpus(rig):
        raise norns.RigError("the 600 MHz limit did not hold")
    status = rig.status()
    out = {"tier": status.get("tier"), "cpu_limited": cpus_limited(rig)}
    before = section3.saved_paths_before(rig)
    rig.listen(SECTION)
    rig.report('params:set("record_source", 2); params:set("record_duration", 16); params:set("record_feedback", 0); '
               'params:set("record_loop", 1); params:set("record_threshold", 1); params:set("record_sync", 1); '
               'rig.mute_all(false); rig.start_all(); rig.goto_page("SEQ"); '
               'if not rig.state().pattern_playing then rig.press(2) end; rig.goto_page("BUFFER"); rig.buffer_goto(8); '
               'rig.status()', "status")
    out["patterns_on"] = rig.device.lua_value("rig.state().pattern_playing")
    time.sleep(2)
    # #2033: slot 8 as the press finds it, and the take's own engine reports (its number's start and end, as
    # 17.8's take reads them), since a slot already holding 16 s satisfies the poll below with no take made
    import section17
    take = out["take"] = {"before": {"status": rig.device.lua_value("rig.state().lib.buffers.status(8)"),
                                     "seconds": rig.device.lua_value("rig.state().buffers[8].seconds")}}
    try:
        take["number"] = (int(rig.device.lua_value("rig.state().buffers[8].records_sent"))
                          % section17.MAX_RECORD_NUMBER + 1)
    except (ValueError, norns.RigError):
        take["number"] = None
    rig.report("rig.press(3); rig.status()", "status")
    take["states"], take["answered"], take["answered_after_end"] = (
        section17.record_states(rig, 8, take["number"], SAVE_TAKE_WAIT_S, end_s=judge.TAKE_END_S)
        if take["number"] else ([], 0, 0))
    for _ in range(120):
        if (rig.device.lua_value("rig.state().lib.buffers.status(8)") == "loaded"
                and float(rig.device.lua_value("rig.state().buffers[8].seconds")) > 15):
            break
        time.sleep(0.25)
    out["take_seconds"] = rig.device.lua_value("rig.state().buffers[8].seconds")
    time.sleep(1)
    rig.device.lua("rig.watch_gaps(4); rig.watch_flash(4)", wait=0.3)
    saved_at = time.time()
    reply = rig.device.lua(section3.TURNS_DURING_SAVE % 8, wait=10, until="rig-turns")
    turns = re.findall(r"rig-turns (.*)", reply)
    out["e2_turns_during_save"] = turns[-1].split() if turns else None
    for _ in range(240):
        if rig.device.lua_value("#rig.state().buffers[8].pending_saves") == "0":
            break
        time.sleep(0.25)
    out["save_polled_done_s"] = round(time.time() - saved_at, 2)
    time.sleep(4)
    out["cpus_limited_after"] = cpus_limited(rig)
    out["consoles"], out["faults"] = rig.quiet(out)
    out["flashes"] = section3.console_flashes(out["consoles"][0])
    with open(out["consoles"][0], encoding="utf-8", errors="replace") as handle:
        out["gaps"] = [line.split("rig: gaps", 1)[1].strip() for line in handle if "rig: gaps" in line]
    out["saves"] = section3.remove_new_saves(rig, before)
    rig.report('rig.goto_page("SEQ"); if rig.state().pattern_playing then rig.press(2) end; rig.stop_all(); '
               'rig.goto_page("MAIN"); rig.status()', "status")
    rig.save_json(SECTION, "save-take", out)
    rig.verdict("7.5", *judge.cm3_save(out), evidence="7/save-take.json")
    return 0


def type_costs(rig, seconds="15"):
    """#1392's figures (the standard tier forced first by `step tier
    standard 16`): at 600 MHz, the xruns over `seconds` with voice 1 alone on
    its synth as each type, then with all seven voices on the cheapest type;
    every voice's type and source put back after."""
    seconds = float(seconds)
    if not limit_cpus(rig):
        raise norns.RigError("the 600 MHz limit did not hold")
    status = rig.status()
    keys = rig.device.lua_value('(function() local t = {} for _, r in ipairs(rig.state().lib.types.list()) do '
                                't[#t + 1] = r.key end return table.concat(t, ",") end)()').split(",")
    saved = rig.device.lua_value('(function() local t = {} for v = 1, %d do t[#t + 1] = params:get("v" .. v .. '
                                 '"_type") .. ":" .. params:get("v" .. v .. "_source") end return table.concat(t, ",") '
                                 'end)()' % VOICES).split(",")
    out = {"tier": status.get("tier"), "slot_seconds": status.get("slot_seconds"), "seconds": seconds,
           "cpu_limited": cpus_limited(rig), "single": {}, "saved": saved}

    def measure_params(commands):
        # Each type gets the same attack. Restoring a custom Karplus keeps it too.
        rig.report('rig.state().lib.params_setup.apply_saved_params(function() ' + commands + ' end); rig.status()',
                   "status")

    def window_xruns():
        time.sleep(3)
        xrun_count(rig)
        time.sleep(seconds)
        return xrun_count(rig)
    try:
        rig.report('rig.stop_all(); rig.mute_all(false); params:set("v1_source", 1); rig.goto_page("MAIN"); '
                   'rig.status()', "status")
        for key in keys:
            index = rig.device.lua_value('rig.state().lib.types.record("%s").index' % key)
            measure_params('params:set("v1_type", %s)' % index)
            rig.report("toggle_voice(1); rig.status()", "status")
            out["single"][key] = window_xruns()
            rig.report("rig.stop_all(); rig.status()", "status")
            time.sleep(2.5)  # its release ends
        cheapest = min(out["single"], key=lambda key: (out["single"][key], key))
        index = rig.device.lua_value('rig.state().lib.types.record("%s").index' % cheapest)
        measure_params('for v = 1, %d do params:set("v" .. v .. "_type", %s); params:set("v" .. v .. "_source", 1) end'
                       % (VOICES, index))
        rig.report("rig.start_all(); rig.status()", "status")
        out["seven"] = {"key": cheapest, "xruns": window_xruns()}
        out["cpu_limited"] = out["cpu_limited"] and cpus_limited(rig)
    finally:
        measure_params("rig.stop_all(); " + " ".join(
            'params:set("v%d_type", %s); params:set("v%d_source", %s);' % (
                v + 1, pair.split(":")[0], v + 1, pair.split(":")[1]) for v, pair in enumerate(saved)))
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json("1392", "type-costs", out)
    rig.verdict("#1392", *judge.type_costs(out), evidence="1392/type-costs.json")
    return 0


def load_xruns(rig, limit="0", trials="3"):
    """#1388's probe: all voices playing, the xruns of a quiet 30 s, then
    of each of `trials` loads of the long file into buffer 8 (read 3 s
    after it is loaded), on the running tier, with the cores limited to
    600 MHz when `limit` is 600. Figures only; each load with xruns is a
    recurrence of #1388."""
    norns.require_window(rig, "load_xruns")
    limited = limit_cpus(rig) if str(limit) == "600" else False
    signals = section3.make_signals(rig)
    status = rig.status()
    name = "load-xruns-%s-%ss-%s" % (status.get("tier"), status.get("slot_seconds"), "600mhz" if limited else "full")
    rig.report('rig.goto_page("MAIN"); rig.mute_all(false); rig.start_all(); rig.status()', "status")
    time.sleep(8)
    out = {"tier": status.get("tier"), "slot_seconds": status.get("slot_seconds"), "cpu_limited": cpus_limited(rig),
           "trials": []}
    xrun_count(rig)
    time.sleep(30)
    out["quiet_30s"] = xrun_count(rig)
    for _ in range(int(trials)):
        xrun_count(rig)
        began = time.time()
        rig.report('load_buffer(8, "%s"); rig.status()' % signals["long"], "status")
        section3.wait_loaded(rig, 8, limit=120)
        load_s = round(time.time() - began, 2)
        time.sleep(3)
        at_load = xrun_count(rig)
        out["trials"].append({"load_s": load_s, "xruns_load": at_load})
        if at_load:
            rig.recurrence("#1388", "%d xruns at a load (%s, %s s slots, %s)" % (
                at_load, out["tier"], out["slot_seconds"], "600 MHz" if limited else "full speed"),
                "1388/%s.json" % name, partial=out)
        time.sleep(5)
    rig.report("rig.stop_all(); rig.status()", "status")
    rig.save_json("1388", name, out)
    rig.log("%s: %s" % (name, json.dumps(out)))
    return 0
