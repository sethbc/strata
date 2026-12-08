"""Issue #6, 8.1 and 8.2. Read all seven voice taps and all eight writer
heads together while the same source switches run with zero, one and eight
pre-master loops. A separate first-run data folder holds the test session.
"""
from decimal import Decimal, InvalidOperation
import math
import os
from pathlib import Path
import re
import subprocess
import time
import uuid

import consoles
import judge
import late
import norns
import section3
import rig as rig_module
import section7
import section17
import section1388
import startup
import wavmeasure

SECTION = "8"
NAME = "record-load"
READER_SOURCES = [1, 0, 0, 0, 0, 0, 0]
METER_HZ = 20
WAV_HEADER_BYTES = 44
MAX_SIZE_S = 0.5  # v<n>_grain_size's controlspec
SCRATCH = "dust/audio/strata/scratch"
KEPT = norns.RIG_AUDIO + "/record-load-scratch"


def switch_blocks():
    """One voice holds its new source long enough for the old synths to
    free. The other five keep switching throughout that observation."""
    for held in range(1, 7):
        others = [v for v in range(1, 7) if v != held]
        for source in (1 if held % 2 else 10, 0):
            block = [(held, source)]
            for k in range(9):
                v = others[k % len(others)]
                block.extend(((v, 1 if v % 2 else 10), (v, 0)))
            yield held, block


def switch_plan():
    return [change for _, block in switch_blocks() for change in block]


def switches():
    pairs = ",".join("{%d,%d}" % (v + 1, s + 1) for v, s in switch_plan())
    return ('rig.record_load_done = false; rig.switches = clock.run(function() '
            'local function read(k) rig.audio({switch=k, at=util.time()}) end; local plan={%s}; read(0); '
            'for k, pair in ipairs(plan) do params:set("v" .. pair[1] .. "_source", pair[2]); '
            'clock.sleep(%s); read(k) end read(#plan+1); rig.record_load_done = true end); print("rig8 switching")'
            % (pairs, section7.SWITCH_INTERVAL_S))


# SendReply is last on the server, after the stage taps and the record synths.
# The sclang record proves the intended source and loop; the bus proves that
# the server is actually writing. No voice is soloed or stopped for a read.
SC_METER = r'''
var e = Crone.engine, rec = e.areaState[\record];
OSCdef(\rig8levels, { arg msg;
    var loops = rec[\takes].collect({ arg t;
        (t.notNil and: { t[\started] and: { t[\stopping].not and: { (t[\source] == 1) and: { (t[\loop] == 1) and: { t[\level] > 0 } } } } }).binaryValue
    });
    var cols = [e.grainSource, e.grainControls.collect({ arg c; c[\grainSize] ? -1 }),
        (0..6).collect({ arg v; e.synths[e.grainKey(v)].notNil.binaryValue }),
        loops, msg.copyRange(10,17), msg.copyRange(3,9),
        (0..6).collect({ arg v; e.fadingSynths[v].size + e.cuttingSynths[v].size })];
    ~rig8last = cols[5];
    postln("rig8row " ++ Main.elapsedTime ++ " " ++ cols.collect({ arg col; col.join($,) }).join(" "));
}, '/rig8levels', Crone.server.addr);
~rig8meter = {
    var levels = rec[\voiceTaps].collect({ arg b;
        var a = Amplitude.kr(In.ar(b.index, 2)); a[0].max(a[1])
    });
    var heads = (0..7).collect({ arg i; In.kr(e.slotHeadBus(i).index) });
    Line.kr(0, 1, 60, doneAction:2);
    SendReply.kr(Impulse.kr(METER_HZ), '/rig8levels', levels ++ heads);
    Silent.ar
}.play(RootNode(Crone.server), 0, 0, \addToTail);
postln("rig8 meter on")
'''.replace('METER_HZ', str(METER_HZ))
SC_OFF = r'''~rig8meter !? { ~rig8meter.free }; ~rig8meter = nil; ~rig8last = nil; OSCdef(\rig8levels) !? { |o| o.free }; postln("rig8 meter off")'''


def parse_rows(lines):
    rows = []
    for line in lines:
        fields = consoles.STAMP.sub("", line).strip().split()
        if fields[:1] != ["rig8row"] or len(fields) != 9:
            continue
        try:
            vals = [[float(v) for v in col.split(",")] for col in fields[2:]]
            rows.append(dict(zip(("sources", "sizes", "running", "loops", "heads", "levels", "tails"), vals), t=float(fields[1])))
        except ValueError:
            continue
    return rows


def read_lines(path):
    with open(path, encoding="utf-8", errors="replace") as handle:
        return handle.read().splitlines()


def parse_cpu_rows(lines, host_window=None):
    """Read tagged dwell samples. For archive recovery the listener's host
    timestamps must fall inside the independent phase's soak samples."""
    rows = []
    for line in lines:
        stamp = consoles.STAMP.match(line)
        if stamp:
            line = line[stamp.end():]
        if not line.startswith("rig: audio "):
            continue
        fields = rig_module.parse_report(line)
        try:
            row = {"switch": int(fields["switch"]), "at": float(fields["at"])}
        except (KeyError, ValueError):
            continue
        if host_window is not None:
            if not stamp or not host_window[0] <= float(stamp[0]) <= host_window[1]:
                return []
        if not math.isfinite(row["at"]):
            continue
        try:
            cpu = float(fields.get("cpu", "nan"))
        except ValueError:
            cpu = math.nan
        if math.isfinite(cpu) and cpu >= 0:
            row["cpu"] = cpu
        try:
            count = Decimal(fields.get("xruns", "NaN"))
        except InvalidOperation:
            count = Decimal("NaN")
        if (count.is_finite() and math.isfinite(float(count)) and count >= 0 and
                count == count.to_integral_value()):
            row["xruns"] = int(count)
        rows.append(row)
    return rows


def archived_cpu(rig, out):
    """Recover missing reads from the same phase of the immutable run.
    Keep its original JSON and any already captured observations intact."""
    folder = out.get("folder")
    if not isinstance(folder, str) or not re.fullmatch(r"8/record-load-[0-9a-f]{32}", folder):
        return out
    root = Path(rig.out).resolve()
    directory = root / folder
    result = directory / "result.json"
    if out.get("result_file") != folder + "/result.json" or result.resolve() != result:
        return out
    try:
        snapshot = rig.read_json(out["result_file"], None)
    except (OSError, ValueError):
        return out
    if not snapshot or snapshot != out:
        return out
    cases = dict(out.get("cases") or {})
    names = [case["consoles"][0] for case in cases.values() if case.get("consoles")]
    for n, case in cases.items():
        paths = case.get("consoles") or []
        if len(paths) != 2 or not isinstance(paths[0], str) or names.count(paths[0]) != 1:
            continue
        path = root / paths[0]
        if path.parent != directory or not re.fullmatch(r"matron-[0-9]{6}\.txt", path.name) or path.resolve() != path:
            continue
        times = [sample.get("t") for sample in case.get("samples") or []]
        if (len(times) < 2 or not all(type(t) in (float, int) and math.isfinite(t) for t in times) or
                not all(a < b for a, b in zip(times, times[1:]))):
            continue
        try:
            reads = parse_cpu_rows(read_lines(path), host_window=(times[0], times[-1]))
        except OSError:
            continue
        # Older firmware can mix plain and decimal-form counts. Retain all
        # existing readings unless every one agrees with the raw console.
        previous = case.get("cpu_during") or []
        if len(reads) > len(previous) and all(row in reads for row in previous):
            cases[n] = dict(case, cpu_during=reads)
    return dict(out, cases=cases)


def file_size(rig, handle):
    status, reply = rig.device.ssh("stat -c %s -- " + handle["remote"], check=False)
    return int(reply) if status == 0 and reply.strip().isdigit() else 0


def phase(rig, folder, writers, case):
    paths = rig.listen(folder)
    handle = None
    try:
        if writers:
            first = 1 if writers == 1 else 2
            rig.report('for slot = %d, %d do record_buffer(slot) end; rig.status()' % (first, writers), "status")
            case["requested_slots"] = list(range(first, writers+1))
        # Wait for preparations (including large initial zeroes) to finish
        # before the switch workload. The meter checks every writer again.
        time_end = time.monotonic() + 60
        while writers and time.monotonic() < time_end:
            if rig.device.sc_value(r'Crone.engine.areaState[\record][\takes].count({ |t| t.notNil and: { t[\started] } })') == str(writers):
                break
            time.sleep(0.3)
        rig.device.sc(SC_METER, wait=3, until="rig8 meter on")
        duration = math.ceil(len(switch_plan()) * section7.SWITCH_INTERVAL_S)
        handle = rig.record_start(duration + section7.WINDOW_S, "record-load-%d" % writers)
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline and file_size(rig, handle) <= WAV_HEADER_BYTES:
            time.sleep(0.3)
        section17.zero_counts(rig)
        rig.device.sc(section1388.SC_TICK_RESET, wait=2, until="rig-tick reset")
        case["samples"] = [rig.sample(read_audio=False)]
        case["bytes_before"] = file_size(rig, handle)
        rig.device.lua("rig.watch_gaps(%s); " % (len(switch_plan()) * section7.SWITCH_INTERVAL_S + 1) + switches(), wait=2, until="rig8 switching")
        deadline = time.monotonic() + duration + section7.WINDOW_S
        while time.monotonic() < deadline:
            time.sleep(0.5)
            case["samples"].append(rig.sample(case["samples"][-1], read_audio=False))
            if rig.device.lua_value("rig.record_load_done") == "true":
                case["done"] = True
                break
        case["bytes_after"] = file_size(rig, handle)
        case["live_after"] = handle["process"].poll() is None
        case["gap_s"] = section1388.tick_read(rig)
        case["counts"] = section17.read_counts(rig)
        rig.device.lua('print("rig8 matron end")', wait=2, until="rig8 matron end")
        rig.device.sc('postln("rig8 sclang end")', wait=2, until="rig8 sclang end")
    finally:
        try:
            try:
                norns.sc_confirmed(rig.device, SC_OFF, "rig8 meter off",
                                   "the recording-load meter's removal (section8_load.SC_OFF)", wait=2)
            except (OSError, norns.RigError, subprocess.TimeoutExpired) as error:
                case["meter_stop_error"] = str(error)
                raise
            finally:
                if handle is not None:
                    path, _ = rig.record_finish(handle, folder, keep=True, analyze=False)
                    case["wav"] = os.path.join(folder, os.path.basename(path))
                    if "bytes_before" in case and "bytes_after" in case:
                        rate, channels = wavmeasure.read_wav(path, byte_window=(case["bytes_before"], case["bytes_after"]))
                        case["capture"] = wavmeasure.analyze(channels, rate)
        finally:
            _, case["faults"] = rig.quiet(case)
            logs = [read_lines(p) for p in paths]
            case["consoles"] = [os.path.join(folder, os.path.basename(p)) for p in paths]
            case["rows"] = parse_rows(logs[1])
            case["cpu_during"] = parse_cpu_rows(logs[0])
            for line in logs[0]:
                line = consoles.STAMP.sub("", line)
                if line.startswith("rig: gaps "):
                    case["matron_gap"] = rig_module.parse_report(line)
            case["console_marks"] = [any(consoles.STAMP.sub("", line).strip() == marker for line in log)
                                     and not judge.console_gaps(case, names=(name,))
                                     for log, marker, name in zip(logs, ("rig8 matron end", "rig8 sclang end"),
                                                                  ("matron", "sclang"))]


def measure(rig, out):
    folder = out["folder"]
    out["tier"] = rig.status().get("tier")
    out["model"] = section7.board_model(rig)
    out["max_khz"] = [c[1] for c in startup.parse_cpus(rig.device.ssh(startup.CPU_LISTING))]
    out["hardware_khz"] = startup.parse_boot(rig.device.ssh(startup.BOOT_LISTING))["cpuinfo_max"]
    late.quiet_strata(rig)
    tone = section3.make_signals(rig)["tone48"]
    rig.report("clear_buffer(8); rig.status()", "status")
    for slot in range(1, 8):
        rig.report('load_buffer(%d, "%s"); rig.status()' % (slot, tone), "status")
        section3.wait_loaded(rig, slot)
    rig.listen(folder)
    try:
        rig.device.sc(SC_METER, wait=3, until="rig8 meter on")
        time.sleep(1)
    finally:
        norns.sc_confirmed(rig.device, SC_OFF, "rig8 meter off", "the meter's removal (section8_load.SC_OFF)", wait=2)
        paths, faults = rig.quiet()
    out["quiet_console"] = [os.path.join(folder, os.path.basename(p)) for p in paths]
    out["quiet_levels"] = [r["levels"] for r in parse_rows(read_lines(paths[1]))]
    out["quiet_faults"] = faults
    rig.report(section7.MAX_GRAINS + 'rig.mute_all(false); for v = 1, 7 do '
               'params:set("v" .. v .. "_source", v == 1 and 2 or 1) end; params:set("record_source", 2); '
               'params:set("record_level", 0.5); params:set("record_loop", 2); params:set("record_feedback", 0); params:set("record_threshold", 1); '
               'params:set("record_sync", 1); params:set("record_duration", 8); rig.start_all(); rig.status()', "status")
    time.sleep(3)
    # Check the identity of each server tap before the load. The same meter
    # must go quiet on just the muted voice, with its six neighbors audible.
    out["mute_levels"] = []
    rig.listen(folder)
    try:
        rig.device.sc(SC_METER, wait=3, until="rig8 meter on")
        for voice in range(1, 8):
            rig.report('params:set("v%d_mute", 1); rig.status()' % voice, "status")
            time.sleep(0.5)
            levels = rig.device.sc_value('(~rig8last ? []).join($,)')
            out["mute_levels"].append([float(v) for v in levels.split(",")] if levels else [])
            rig.report('params:set("v%d_mute", 0); rig.status()' % voice, "status")
    finally:
        norns.sc_confirmed(rig.device, SC_OFF, "rig8 meter off", "the meter's removal (section8_load.SC_OFF)", wait=2)
        out["mute_console"] = [os.path.join(folder, os.path.basename(p)) for p in rig.quiet()[0]]
    # An empty slot deliberately supplies a silent replacement for voice 2.
    # The old synth is audible while fading. Require silence after /n_end.
    rig.listen(folder)
    try:
        rig.device.sc(SC_METER, wait=3, until="rig8 meter on")
        time.sleep(0.3)
        rig.report('params:set("v2_source", 9); rig.status()', "status")
        time.sleep(float(rig.device.sc_value("Crone.engine.grainRelease")) + 1)
    finally:
        norns.sc_confirmed(rig.device, SC_OFF, "rig8 meter off", "the meter's removal (section8_load.SC_OFF)", wait=2)
        paths, _ = rig.quiet()
        out["replacement_console"] = [os.path.join(folder, os.path.basename(p)) for p in paths]
        out["replacement_control"] = [{"source": r["sources"][1], "tails": r["tails"][1], "level": r["levels"][1]}
                                      for r in parse_rows(read_lines(paths[1]))]
        rig.report('params:set("v2_source", 1); rig.status()', "status")
    rig.report('load_buffer(8, "%s"); rig.status()' % tone, "status")
    section3.wait_loaded(rig, 8)
    try:
        section17.counting_on(rig)
        rig.device.sc(section1388.SC_TICK_ON, wait=3, until="rig-tick on")
        rig.device.sc(section1388.SC_TICK_RESET, wait=2, until="rig-tick reset")
        rig.device.sc(section1388.SC_STALL % section1388.STALL_S, wait=5, until="rig-stalled")
        out["stall_proof"] = {"stall_s": section1388.STALL_S, "gap_s": section1388.tick_read(rig)}
        for writers in (0, 1, 8):
            case = out["cases"][str(writers)] = {}
            phase(rig, folder, writers, case)
    finally:
        try:
            norns.sc_confirmed(rig.device, section1388.SC_TICK_OFF, "rig-tick off",
                               "the ticker's removal (section1388.SC_TICK_OFF)", wait=2)
        finally:
            section17.counting_off(rig)


def data_folders(rig):
    """The original directory retains its filesystem and inode across mv."""
    command = ('for d in dust/data/strata dust/data/strata-kept-*; do '
               '[ ! -e "$d" ] || stat -c "%n %d:%i" -- "$d" || exit 1; done')
    for attempt in range(3):
        try:
            return dict(line.split() for line in rig.device.ssh(command).splitlines())
        except (OSError, norns.RigError):
            if attempt == 2:
                raise
            time.sleep(0.3)


def owned_data(rig, original):
    folders = data_folders(rig)
    kept = [path for path in folders if path != "dust/data/strata"]
    if len(kept) == 1 and folders[kept[0]] == original:
        return os.path.basename(kept[0])
    if not kept and folders.get("dust/data/strata") == original:
        return None
    raise norns.RigError("cannot identify the original data directory %s among %r; inspect the set-aside" %
                         (original, folders))


def record_load(rig):
    folder = os.path.join(SECTION, NAME + "-" + uuid.uuid4().hex)
    out = {"cases": {}, "folder": folder, "result_file": os.path.join(folder, "result.json")}
    norns.require_no_window(rig, "record_load")  # the player's folder in place, no window open
    # The factory helper drains old engine writes before changing the data
    # folder. Keep the entire scratch directory by rename on the same disk:
    # a full disk cannot turn a failed backup copy into an "absent" file.
    if rig.device.ssh("test ! -e " + KEPT, check=False)[0]:
        raise norns.RigError("restore the earlier recording load's scratch backup before running again: " + KEPT)
    folders = data_folders(rig)
    if set(folders) != {"dust/data/strata"}:
        raise norns.RigError("set-aside requires the live data directory alone; found %r" % folders)
    original = out["original_data_id"] = folders["dust/data/strata"]
    identity = {"original_data_id": original}
    rig.save_json(folder, "identity", identity)
    opened = False
    try:
        status, message = rig.device_sh("set-aside", timeout=180)
        rig.write_evidence(folder, "set-aside.txt", message)
        if status:
            raise norns.RigError(message)
        kept = owned_data(rig, original)
        if kept is None:
            raise norns.RigError("the original data directory did not move")
        opened = True
        rig.set_aside_window(kept)
        # The helper has now drained the player's last session writes.
        scratch_id = rig.device.ssh(f"""
            if [ -d {SCRATCH} ]; then stat -c %d:%i -- {SCRATCH}
            elif [ ! -e {SCRATCH} ] && [ ! -L {SCRATCH} ]; then echo absent
            else exit 1; fi
        """).strip()
        if scratch_id != "absent" and not re.fullmatch(r"\d+:\d+", scratch_id):
            raise norns.RigError("cannot identify the original scratch directory: %r" % scratch_id)
        identity["original_scratch_id"] = scratch_id
        rig.save_json(folder, "scratch-identity", identity)
        run = os.path.basename(folder)
        rig.device.ssh(f"""
            set -e
            mkdir -p {norns.RIG_AUDIO} {os.path.dirname(SCRATCH)}
            mkdir {KEPT}
            if [ -e {SCRATCH} ]; then mv -- {SCRATCH} {KEPT}/original
            else echo {run} > {KEPT}/absent; fi
            mkdir {SCRATCH}
            stat -c %d:%i -- {SCRATCH} > {SCRATCH}/.{run}.owner
        """)
        rig.load_script()
        measure(rig, out)
    except (OSError, ValueError, norns.RigError, subprocess.TimeoutExpired) as error:
        out["error"] = str(error)
    finally:
        try:
            rig.save_json(folder, "result", out)
            rig.save_json(SECTION, NAME, out)
        finally:
            restore_original(rig, folder, identity, opened)
    rig.verdict("8.1", *judge.record_load(out, "8.1"), evidence="8/record-load.json")
    rig.verdict("8.2", *judge.record_load(out, "8.2"), evidence="8/record-load.json")
    return 0


def restore_original(rig, folder, identity, opened):
    original = identity["original_data_id"]
    message = ""
    try:
        if owned_data(rig, original):
            status = None
            try:
                status, message = rig_module.restore_window(rig)
                if status:
                    message = "restore exit %s: %s" % (status, message)
            except (OSError, norns.RigError, subprocess.TimeoutExpired) as error:
                message = str(error)
            try:
                still = owned_data(rig, original)
            except (OSError, norns.RigError, subprocess.TimeoutExpired) as error:
                if status != 0:
                    raise
                # device.sh restore exits 0 only once the kept folder is renamed back: the window is closed
                # whatever this read says, so the scratch folder goes back and expected.json is cleared (#2146)
                still = None
                rig.log("record_load: the data folders could not be read after the restore (%s)" % error)
            if still:
                raise norns.RigError("original data directory is still set aside")
        elif not opened:
            if rig.device.lua_value("norns.state.name") == "none":
                rig.load_script()
            return
        if "original_scratch_id" in identity:
            restore_scratch(rig, folder, identity["original_scratch_id"])
        rig.set_aside_window(None)
        rig.load_script()
    except (OSError, norns.RigError, subprocess.TimeoutExpired) as error:
        detail = "%s; %s" % (message, error) if message else str(error)
        rig.save_json(folder, "restore-pending", dict(identity, scratch_backup=KEPT, error=detail))
        raise norns.RigError("recording-load restoration pending: " + detail) from error
    rig.write_evidence(folder, "restore.txt", message)


def restore_scratch(rig, folder, scratch_id):
    # A set-aside can disconnect before scratch is moved. When the backup
    # exists, verify its inode (or this run's absent marker) before deleting
    # any of the workload's WAVs. Never follow a replacement live symlink.
    backup = KEPT + "/original"
    marker = KEPT + "/absent"
    workload_owner = f"{SCRATCH}/.{os.path.basename(folder)}.owner"
    if scratch_id == "absent":
        live_matches = f"[ ! -e {SCRATCH} ] && [ ! -L {SCRATCH} ]"
        check = f"""
            [ ! -e {backup} ] && [ ! -L {backup} ] || exit 1
            [ -f {marker} ] && [ ! -L {marker} ] || exit 1
            [ "$(cat -- {marker})" = "{os.path.basename(folder)}" ]
        """
        recover = f"rm -- {marker}"
    else:
        live_matches = f'[ "$(stat -c %d:%i -- {SCRATCH})" = "{scratch_id}" ]'
        check = f"""
            [ -d {backup} ]
            [ "$(stat -c %d:%i -- {backup})" = "{scratch_id}" ]
            [ ! -e {marker} ] && [ ! -L {marker} ] || exit 1
        """
        recover = f"mv -- {backup} {SCRATCH}"
    names = " ".join(SCRATCH + "/buf%d.wav" % i for i in range(1, 9))
    rig.device.ssh(f"""
        set -e
        if [ ! -e {KEPT} ] && [ ! -L {KEPT} ]; then
            {live_matches} || exit 1
        else
            [ ! -L {KEPT} ]
            {check}
            [ ! -L {SCRATCH} ]
            if [ -e {SCRATCH} ]; then
                [ -d {SCRATCH} ]
                [ -f {workload_owner} ] && [ ! -L {workload_owner} ] || exit 1
                [ "$(cat -- {workload_owner})" = "$(stat -c %d:%i -- {SCRATCH})" ]
                rm -f -- {names}
                rm -- {workload_owner}
                rmdir {SCRATCH}
            fi
            {recover}
            rmdir {KEPT}
        fi
    """)
