"""Issue #6, 8.1 and 8.2. Read all seven voice taps and all eight writer
heads together while the same source switches run with zero, one and eight
pre-master loops. A separate first-run data folder holds the test session.
"""
import os
import re
import time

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


def switch_plan():
    # Voice 1 stays on slot 1. Five other synth voices keep feeding the
    # pre-master when a sixth switches onto the slot or voice 1's ring.
    return [(voice, source) for alternate in (1, 10, 1, 10, 1)
            for voice in range(1, section7.VOICES) for source in (alternate, 0)]


def switches():
    pairs = ",".join("{%d,%d}" % (v + 1, s + 1) for v, s in switch_plan())
    return ('rig.record_load_done = false; rig.switches = clock.run(function() '
            'for _, pair in ipairs({%s}) do params:set("v" .. pair[1] .. "_source", pair[2]); '
            'clock.sleep(%s) end rig.record_load_done = true end); print("rig8 switching")'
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
        loops, msg.copyRange(10,17), msg.copyRange(3,9)];
    ~rig8last = cols.last;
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
        if fields[:1] != ["rig8row"] or len(fields) != 8:
            continue
        try:
            vals = [[float(v) for v in col.split(",")] for col in fields[2:]]
            rows.append(dict(zip(("sources", "sizes", "running", "loops", "heads", "levels"), vals), t=float(fields[1])))
        except ValueError:
            continue
    return rows


def read_lines(path):
    with open(path, encoding="utf-8", errors="replace") as handle:
        return handle.read().splitlines()


def file_size(rig, handle):
    status, reply = rig.device.ssh("stat -c %s -- " + handle["remote"], check=False)
    return int(reply) if status == 0 and reply.strip().isdigit() else 0


def phase(rig, writers, case):
    paths = rig.listen(SECTION)
    handle = None
    try:
        if writers:
            first = 1 if writers == 1 else 2
            rig.report('for slot = %d, %d do record_buffer(slot) end; rig.status()' % (first, writers), "status")
        # Wait for preparations (including large initial zeroes) to finish
        # before the switch workload. The meter checks every writer again.
        time_end = time.monotonic() + 60
        while writers and time.monotonic() < time_end:
            if rig.device.sc_value(r'Crone.engine.areaState[\record][\takes].count({ |t| t.notNil and: { t[\started] } })') == str(writers):
                break
            time.sleep(0.3)
        rig.device.sc(SC_METER, wait=3, until="rig8 meter on")
        handle = rig.record_start(section7.WINDOW_S, "record-load-%d" % writers)
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline and file_size(rig, handle) <= WAV_HEADER_BYTES:
            time.sleep(0.3)
        rig.device.lua(section17.LUA_ZERO, wait=2, until="rig-zeroed")
        rig.device.sc(section1388.SC_TICK_RESET, wait=2, until="rig-tick reset")
        section7.xrun_count(rig)
        case["samples"] = [rig.sample()]
        case["bytes_before"] = file_size(rig, handle)
        rig.device.lua("rig.watch_gaps(%s); " % (len(switch_plan()) * section7.SWITCH_INTERVAL_S + 1) + switches(), wait=2, until="rig8 switching")
        deadline = time.monotonic() + section7.WINDOW_S
        while time.monotonic() < deadline:
            time.sleep(0.5)
            case["samples"].append(rig.sample(case["samples"][-1]))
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
            rig.device.sc(SC_OFF, wait=2, until="rig8 meter off")
            if handle is not None:
                path, _ = rig.record_finish(handle, SECTION, keep=True, analyze=False)
                case["wav"] = os.path.basename(path)
                if "bytes_before" in case and "bytes_after" in case:
                    rate, channels = wavmeasure.read_wav(path, byte_window=(case["bytes_before"], case["bytes_after"]))
                    case["capture"] = wavmeasure.analyze(channels, rate)
        finally:
            _, case["faults"] = rig.quiet()
            logs = [read_lines(p) for p in paths]
            case["consoles"] = [os.path.basename(p) for p in paths]
            case["rows"] = parse_rows(logs[1])
            for line in logs[0]:
                line = consoles.STAMP.sub("", line)
                if line.startswith("rig: gaps "):
                    case["matron_gap"] = rig_module.parse_report(line)
            case["console_marks"] = [any(consoles.STAMP.sub("", line).strip() == marker for line in log)
                                     and not any("rig-console: lost" in line for line in log)
                                     for log, marker in zip(logs, ("rig8 matron end", "rig8 sclang end"))]


def measure(rig, out):
    out["tier"] = rig.status().get("tier")
    out["model"] = section7.board_model(rig)
    out["max_khz"] = [c[1] for c in startup.parse_cpus(rig.device.ssh(startup.CPU_LISTING))]
    out["hardware_khz"] = startup.parse_boot(rig.device.ssh(startup.BOOT_LISTING))["cpuinfo_max"]
    late.quiet_strata(rig)
    tone = section3.make_signals(rig)["tone48"]
    for slot in range(1, 9):
        rig.report('load_buffer(%d, "%s"); rig.status()' % (slot, tone), "status")
        section3.wait_loaded(rig, slot)
    rig.listen(SECTION)
    try:
        rig.device.sc(SC_METER, wait=3, until="rig8 meter on")
        time.sleep(1)
    finally:
        rig.device.sc(SC_OFF, wait=2, until="rig8 meter off")
        paths, faults = rig.quiet()
    out["quiet_console"] = [os.path.basename(p) for p in paths]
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
    rig.listen(SECTION)
    try:
        rig.device.sc(SC_METER, wait=3, until="rig8 meter on")
        for voice in range(1, 8):
            rig.report('params:set("v%d_mute", 1); rig.status()' % voice, "status")
            time.sleep(0.5)
            levels = rig.device.sc_value('(~rig8last ? []).join($,)')
            out["mute_levels"].append([float(v) for v in levels.split(",")] if levels else [])
            rig.report('params:set("v%d_mute", 0); rig.status()' % voice, "status")
    finally:
        rig.device.sc(SC_OFF, wait=2, until="rig8 meter off")
        out["mute_console"] = [os.path.basename(p) for p in rig.quiet()[0]]
    try:
        section17.counting_on(rig)
        rig.device.sc(section1388.SC_TICK_ON, wait=3, until="rig-tick on")
        rig.device.sc(section1388.SC_TICK_RESET, wait=2, until="rig-tick reset")
        rig.device.sc(section1388.SC_STALL % section1388.STALL_S, wait=5, until="rig-stalled")
        out["stall_proof"] = {"stall_s": section1388.STALL_S, "gap_s": section1388.tick_read(rig)}
        for writers in (0, 1, 8):
            case = out["cases"][str(writers)] = {}
            phase(rig, writers, case)
    finally:
        try:
            rig.device.sc(section1388.SC_TICK_OFF, wait=2, until="rig-tick off")
        finally:
            section17.counting_off(rig)


def record_load(rig):
    out = {"cases": {}}
    # The factory helper drains old engine writes before changing the data
    # folder. Keep the entire scratch directory by rename on the same disk:
    # a full disk cannot turn a failed backup copy into an "absent" file.
    if rig.device.ssh("test ! -e " + KEPT, check=False)[0]:
        raise norns.RigError("restore the earlier recording load's scratch backup before running again: " + KEPT)
    status, message = rig.device_sh("set-aside", timeout=180)
    if status:
        raise norns.RigError(message)
    try:
        rig.write_evidence(SECTION, "record-load-set-aside.txt", message)
        rig.set_aside_window(re.search(r"strata-kept-\d{4}-\d{2}-\d{2}", message).group())
        rig.device.ssh("mkdir -p " + norns.RIG_AUDIO + " && mkdir " + KEPT +
                       " && if [ -e " + SCRATCH + " ]; then mv -- " + SCRATCH + " " + KEPT + "/original; "
                       "else touch " + KEPT + "/absent; fi")
        rig.load_script()
        measure(rig, out)
    except (OSError, ValueError, norns.RigError) as error:
        out["error"] = str(error)
    finally:
        try:
            rig.save_json(SECTION, NAME, out)
        finally:
            restore_original(rig)
    rig.verdict("8.1", *judge.record_load(out, "8.1"), evidence="8/record-load.json")
    rig.verdict("8.2", *judge.record_load(out, "8.2"), evidence="8/record-load.json")
    return 0


def restore_original(rig):
    status, message = rig.device_sh("restore", timeout=300)
    if status:
        raise norns.RigError(message)
    # Consult the durable backup, including when the SSH reply to the
    # original rename was lost. An empty marker directory alone does not
    # authorize removing anything in scratch.
    names = " ".join(SCRATCH + "/buf%d.wav" % i for i in range(1, 9))
    rig.device.ssh("if [ -d " + KEPT + "/original ] || [ -f " + KEPT + "/absent ]; then "
                   "rm -f -- " + names + " && if [ -d " + SCRATCH + " ]; then rmdir " + SCRATCH +
                   "; fi && if [ -d " + KEPT + "/original ]; then mv " + KEPT + "/original " + SCRATCH +
                   "; else rm -- " + KEPT + "/absent; fi; fi && if [ -d " + KEPT + " ]; then rmdir " + KEPT + "; fi")
    rig.set_aside_window(None)
    rig.load_script()
    rig.write_evidence(SECTION, "record-load-restore.txt", message)
