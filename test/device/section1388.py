"""#1388's cause on the device (`step load_steps`, after #1388's fix
worker's draft): which step of a buffer load costs the xruns? Seven voices
playing, buffer 8 empty and read by no voice, the rig's long file (120 s,
48 kHz stereo): JACK's xruns read before each step of a load and 3 s after
it ends, each step run alone in sclang (test/device/load-steps.scd, the
engine's own methods step for step as loadSlot and applyLoad), after a
quiet 30 s. Also `step socket_buffers` (#1391): the kernel's receive buffer
limits and sclang's socket's own."""
import json
import os
import re
import time

import judge
import norns
import section3
import section7
import startup

SECTION = "1388"
HERE = os.path.dirname(os.path.abspath(__file__))
DATA = "dust/data/strata"
RIG_AUDIO = norns.RIG_AUDIO
KEPT = ((DATA, "buf8.peaks"), (DATA, "buffers.data"))  # what the peaks step and the loads write, put back after
# each trial in this order: the load as Lua sends it, then its steps as the
# engine runs them at the head (the decode writes the snapshot every later
# step reads; split splits a staged one; readChannel, the form before
# #1388's fix, reads the stage, which stays until unlink), then the
# engine's load with no Lua
# (engineLoad last: loadSlot with no load number counts a load Lua never sent,
# so Lua's next load's report would carry a number Lua does not expect; a
# script reload after it re-allocates the engine and both counts start again)
ORDER = ["lua_load", "decode", "busy", "split", "zero", "readChannel", "zero", "read", "readL", "peaks", "unlink",
         "engineLoad"]
UNMEASURED = set()


def probe_text(long_path):
    with open(os.path.join(HERE, "load-steps.scd"), encoding="utf-8") as handle:
        return handle.read().replace("RIG_LONG_FILE", long_path)


def run_one(rig, name, long_path):
    """One step, waited for; (seconds, state)."""
    if name == "lua_load":
        began = time.time()
        rig.report('load_buffer(8, "%s"); rig.status()' % long_path, "status")
        section3.wait_loaded(rig, 8, limit=120)
        return round(time.time() - began, 3), "done"
    rig.device.sc("~loadSteps.run(\\%s)" % name, wait=2.0)
    for _ in range(1200):
        state = rig.device.sc_value("~loadSteps[\\state]")
        if state != "running":
            return float(rig.device.sc_value("~loadSteps[\\seconds]")), state
        time.sleep(0.1)
    return None, "timeout"


def load_steps_proof(rig):
    """#1408: the probe shown failing where its files are missing: a read
    with no decode, and a read after one of the decoded files is deleted
    (both must read failed), beside a whole decode and read (done); voices
    playing, buffer 8 empty, as load_steps runs it (judge.load_steps_proof)."""
    norns.require_window(rig, "load_steps_proof")
    long_path = section3.make_signals(rig)["long"]
    kept = norns.keep_files(rig, KEPT)
    out = {}
    rig.listen(SECTION)
    try:
        rig.report('clear_buffer(8); rig.goto_page("MAIN"); rig.mute_all(false); rig.start_all(); rig.status()',
                   "status")
        reply = rig.device.sc(probe_text(long_path), wait=10.0, until="load steps ready")
        out["probe"] = re.findall(r"load steps ready.*", reply)
        rig.device.sc("~loadSteps.run(\\cleanup)", wait=2.0)
        out["no_decode"] = {"read": run_one(rig, "read", long_path)[1]}
        out["missing_file"] = {"decode": run_one(rig, "decode", long_path)[1]}
        out["missing_file"]["split"] = run_one(rig, "split", long_path)[1]  # the mono files (skipped above 16 s)
        rig.device.sc('File.delete(~loadSteps[\\snapshot][\\paths].first); postln("rig-deleted")', wait=3.0,
                      until="rig-deleted")
        out["missing_file"]["read"] = run_one(rig, "read", long_path)[1]
        rig.device.sc("~loadSteps.run(\\cleanup)", wait=2.0)
        out["whole"] = {"decode": run_one(rig, "decode", long_path)[1]}
        out["whole"]["split"] = run_one(rig, "split", long_path)[1]
        out["whole"]["read"] = run_one(rig, "read", long_path)[1]
        rig.device.sc("~loadSteps.run(\\cleanup)", wait=2.0)
    finally:
        rig.device.sc("~loadSteps !? { ~loadSteps.run(\\cleanup) }", wait=2.0)
        time.sleep(1)
        rig.report("clear_buffer(8); rig.stop_all(); rig.status()", "status")
        norns.put_back_files(rig, kept)
        out["consoles"], out["faults"] = rig.quiet()
    out["proved"], out["text"] = judge.load_steps_proof(out)
    rig.save_json(SECTION, "load-steps-proof", out)
    rig.log("#1408 load-steps proof: %s" % out["text"])
    return 0 if out["proved"] else 1


def load_steps(rig, limit="0", trials="3"):
    """The steps' xruns at the running tier and slot length, with the cores
    at 600 MHz when `limit` is 600 (the rig's put-back restores them)."""
    norns.require_window(rig, "load_steps")
    kept = norns.keep_files(rig, KEPT)
    limited = section7.limit_cpus(rig) if str(limit) == "600" else False
    long_path = section3.make_signals(rig)["long"]
    status = rig.status()
    name = "load-steps-%s-%ss-%s" % (status.get("tier"), status.get("slot_seconds"), "600mhz" if limited else "full")
    out = {"tier": status.get("tier"), "slot_seconds": status.get("slot_seconds"), "cpu_limited": limited,
           "trials": [], "failed": []}
    def fresh():
        """Strata loaded again (both load counts from the start), buffer 8
        empty, the voices playing, the probe evaluated in the new engine."""
        rig.load_script()
        rig.send_driver()
        rig.report('clear_buffer(8); rig.goto_page("MAIN"); rig.mute_all(false); rig.start_all(); rig.status()',
                   "status")
        reply = rig.device.sc(probe_text(long_path), wait=10.0, until="load steps ready")
        out.setdefault("probe", []).extend(re.findall(r"load steps ready.*", reply))
        time.sleep(8)
    try:
        fresh()
        section7.xrun_count(rig)
        time.sleep(30)
        out["quiet_30s"] = section7.xrun_count(rig)
        for trial in range(int(trials)):
            rows = []
            for step in ORDER:
                section7.xrun_count(rig)
                seconds, state = run_one(rig, step, long_path)
                time.sleep(judge.LOAD_STEP_READ_AFTER_S)
                after = section7.xrun_count(rig)
                if state not in ("done", "skipped"):
                    out["failed"].append([trial + 1, step, state])
                if step not in UNMEASURED:
                    rows.append({"step": step, "seconds": seconds, "state": state, "xruns": after})
                if step == "lua_load":
                    rig.report("clear_buffer(8); rig.status()", "status")
                    time.sleep(1)
            out["trials"].append(rows)
            rig.log("%s trial %d: %s" % (name, trial + 1, [(r["step"], r["xruns"]) for r in rows]))
            rig.device.sc("~loadSteps.run(\\cleanup)", wait=2.0)
            fresh()  # after engineLoad's uncounted load
    finally:
        rig.device.sc("~loadSteps.run(\\cleanup)", wait=2.0)
        time.sleep(1)
        rig.report("clear_buffer(8); rig.stop_all(); rig.status()", "status")
        norns.put_back_files(rig, kept)
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, name, out)
    return 0


# sclang's largest gap between the wakes of a routine asking to wake every
# millisecond (the engine check's own measure, test/engine_check/buffers.scd):
# while sclang is held (a blocking call, a long handler) it serves no command
SC_TICK_ON = ('~rigTicker !? { ~rigTicker.stop }; ~rigTickGap = 0; ~rigTickLast = Main.elapsedTime; '
              '~rigTicker = Routine({ loop { var now = Main.elapsedTime; ~rigTickGap = ~rigTickGap.max(now - ~rigTickLast); '
              '~rigTickLast = now; 0.001.wait } }).play(SystemClock); postln("rig-tick on")')
SC_TICK_RESET = '~rigTickGap = 0; ~rigTickLast = Main.elapsedTime; postln("rig-tick reset")'
SC_TICK_READ = 'postln("rig-tick " ++ ~rigTickGap.max(Main.elapsedTime - ~rigTickLast))'
SC_TICK_OFF = '~rigTicker !? { ~rigTicker.stop }; ~rigTicker = nil; postln("rig-tick off")'
# the engine check's decode alone (checkLoadTimes): at most a standard
# slot's frames of the file, three times, in the running engine
SC_DECODES = ('~rigDecodes = 3.collect({ var source = SoundFile.openRead("%s"), began = Main.elapsedTime, took; '
              'Crone.engine.fileDecodes(source, (%d * source.sampleRate).asInteger.min(Crone.engine.loadCheckAtOnceFrames), '
              'false, nil, nil, nil); took = Main.elapsedTime - began; source.close; took }); '
              'postln("rig-decodes " ++ ~rigDecodes.join(","))')
# the ticker's proof: sclang held this long by a busy loop
SC_STALL = 'var until = Main.elapsedTime + %s; while { Main.elapsedTime < until } { 100.do({ 1.0.sqrt }) }; postln("rig-stalled")'
STALL_S = 0.5
QUIET_S = 20
LONG_300 = "long-300s.wav"


def tick_read(rig):
    found = re.findall(r"rig-tick ([\d.e-]+)", rig.device.sc(SC_TICK_READ, wait=3, until="rig-tick "))
    if not found:
        raise norns.RigError("no rig-tick line")
    return round(float(found[-1]), 4)


def long_300(rig):
    """A 300 s file (the high tier's longest slot), made with sox once."""
    rig.device.ssh("cd %s && ( [ -f %s ] || sox -n -r 48000 -c 2 -b 16 %s synth 300 sine 100:2000 pinknoise "
                   "remix 1,2 1,2 gain -12 )" % (RIG_AUDIO, LONG_300, LONG_300), timeout=300)
    return norns.home() + "/%s/%s" % (RIG_AUDIO, LONG_300)


def load_cpu_readings(rig):
    readings = {}
    try:
        readings["model"] = section7.board_model(rig)
        readings["core_limits_khz"] = [cap for _, cap in startup.parse_cpus(rig.device.ssh(startup.CPU_LISTING))]
        readings["hardware_max_khz"] = startup.parse_boot(rig.device.ssh(startup.BOOT_LISTING))["cpuinfo_max"]
    except (norns.RigError, ValueError) as error:
        readings["cpu_read_error"] = str(error)
    readings.setdefault("core_limits_khz", [])
    return readings


def load_gaps(rig, trials="3", limit="0"):
    """#1388 and #1404 after the fix, on the running tier and slot length:
    seven voices playing, buffer 8 empty, `trials` loads of a 300 s file
    into it (as much as the slot holds), each with JACK's xruns read 3 s
    after it is loaded and sclang's largest gap (SC_TICK_*) from just
    before the load_buffer to then; first the ticker's proof (an injected
    STALL_S stall must read as one), the decode alone (SC_DECODES, the
    engine check's measure for its bound) and a quiet QUIET_S's xruns and
    gap. With `limit` 600 the cores run at 600 MHz (the CM3 proxy, after
    `step tier standard 16`; the rig's put-back restores them): the figure
    #1388's acceptance asks to be given."""
    norns.require_window(rig, "load_gaps")
    kept = norns.keep_files(rig, KEPT)
    limited = section7.limit_cpus(rig) if str(limit) == "600" else False
    path = long_300(rig)
    status = rig.status()
    run = rig.this_run()
    cpu = load_cpu_readings(rig)
    mode = judge.load_cpu_mode(cpu)
    name = "load-gaps-%s-%ss-%s%s" % (status.get("tier"), status.get("slot_seconds"), "600mhz-" if limited else "",
                                      (run.get("commit") or "unknown")[:8])
    out = dict(cpu, tier=status.get("tier"), slot_seconds=int(status.get("slot_seconds")), commit=run.get("commit"),
               cpu_limited={"600 MHz": True, "full": False}.get(mode), trials=[], shams=[])
    rig.listen(SECTION)
    rig.device.sc(SC_TICK_ON, wait=3, until="rig-tick on")
    try:
        rig.report('clear_buffer(8); rig.goto_page("MAIN"); rig.mute_all(false); rig.start_all(); rig.status()', "status")
        time.sleep(8)
        rig.device.sc(SC_TICK_RESET, wait=3, until="rig-tick reset")
        rig.device.sc(SC_STALL % STALL_S, wait=5, until="rig-stalled")
        out["proof"] = {"stall_s": STALL_S, "gap_s": tick_read(rig)}
        found = re.findall(r"rig-decodes ([\d.,e-]+)", rig.device.sc(SC_DECODES % (path, out["slot_seconds"]), wait=30,
                                                                       until="rig-decodes"))
        out["decodes_s"] = [round(float(x), 4) for x in found[-1].split(",")] if found else []
        section7.xrun_count(rig)
        rig.device.sc(SC_TICK_RESET, wait=3, until="rig-tick reset")
        time.sleep(QUIET_S)
        out["quiet"] = {"seconds": QUIET_S, "gap_s": tick_read(rig), "xruns": section7.xrun_count(rig)}
        for _ in range(int(trials)):
            section7.xrun_count(rig)
            rig.device.sc(SC_TICK_RESET, wait=3, until="rig-tick reset")
            began = time.time()
            rig.report('load_buffer(8, "%s"); rig.status()' % path, "status")
            section3.wait_loaded(rig, 8, limit=400)
            load_s = round(time.time() - began, 2)
            gap = tick_read(rig)
            time.sleep(3)
            trial = {"load_s": load_s, "gap_s": gap, "xruns": section7.xrun_count(rig)}
            out["trials"].append(trial)
            rig.log("%s: %s" % (name, trial))
            if trial["xruns"]:
                rig.recurrence("#1388", "%d xruns at a load (%s, %s s slots, %s)" % (
                    trial["xruns"], out["tier"], out["slot_seconds"], (run.get("commit") or "")[:8]),
                    "1388/%s.json" % name, partial=out)
            rig.report("clear_buffer(8); rig.status()", "status")
            time.sleep(4)
            # the sham: every call of the trial but the load, as long
            section7.xrun_count(rig)
            rig.device.sc(SC_TICK_RESET, wait=3, until="rig-tick reset")
            began = time.time()
            rig.report("rig.status()", "status")
            while True:  # wait_loaded's polls, for as long as the load took
                rig.device.lua_value("rig.state().buffers[8].seconds")
                rig.device.lua_value("rig.state().lib.buffers.status(8)")
                if time.time() - began >= load_s:
                    break
                time.sleep(0.25)
            sham_gap = tick_read(rig)
            time.sleep(3)
            sham = {"gap_s": sham_gap, "xruns": section7.xrun_count(rig)}
            out["shams"].append(sham)
            rig.log("%s sham: %s" % (name, sham))
            rig.report("clear_buffer(8); rig.status()", "status")
            time.sleep(4)
    finally:
        try:
            norns.sc_confirmed(rig.device, SC_TICK_OFF, "rig-tick off", "the ticker's removal (SC_TICK_OFF)", wait=3)
        finally:
            rig.report("clear_buffer(8); rig.stop_all(); rig.status()", "status")
            norns.put_back_files(rig, kept)
            out["consoles"], out["faults"] = rig.quiet()
    out["engine_broken"] = rig.engine_broken
    rig.save_json(SECTION, name, out, run=run)
    return judge_load_gaps(rig, live="%s/%s.json" % (SECTION, name))


# every load_gaps run's file: its own name, or the name rig.keep_earlier
# moved it aside to (a time added) when a later run of the same name came
LOAD_GAPS_FILE = re.compile(r"^load-gaps-\w+-\d+s-(?:600mhz-)?\w+(?:-\d{8}-\d{6}(?:-\d+)?)?\.json$")


def rows_judged_on(runs, file):
    """The rows (#1388, #1404) whose verdict is judged on the run saved as
    `file` (#1800): #1388 on the fixed commit's full-speed 16 s and 60 s
    runs and its CM3 proxy, #1404 on its full-speed 16, 60 and 300 s runs,
    both on a run the rig cannot place (it keeps them NOT YET); a run
    either only tells (the commit before the fix, another length or mode)
    is not what that row is judged on."""
    run = next((r for r in runs if r.get("file") == file), None)
    fixed, before, _ = judge.fix_runs(runs)
    if run is None or any(r is run for r in before):
        return set()
    for (length, mode), group in fixed.items():
        if any(r is run for r in group):
            rows = set()
            if (length in (16, 60) and mode in ("full", "legacy full")) or judge.load_proxy_1388(run, mode):
                rows.add("#1388")
            if length in (16, 60, 300) and mode in ("full", "legacy full"):
                rows.add("#1404")
            return rows
    return {"#1388", "#1404"}


def judge_load_gaps(rig, live=None):
    """#1388's and #1404's rows from every 1388/load-gaps-*.json, the files
    earlier runs of the same name were moved aside to included: each judge
    pools every run of a commit known to hold the fix. `live`: the file the
    step just measured; a row not judged on it keeps a hand override."""
    runs, files = [], []
    for file in sorted(os.listdir(rig.folder(SECTION))):
        if LOAD_GAPS_FILE.match(file):
            with open(os.path.join(rig.folder(SECTION), file), encoding="utf-8") as handle:
                runs.append(dict(json.load(handle), file="%s/%s" % (SECTION, file)))
            files.append("%s/%s" % (SECTION, file))
    import rejudge
    if live:
        told = tuple(sorted({"#1388", "#1404"} - rows_judged_on(runs, live)))
        if told:
            rig = rejudge.KeepOverrides(rig, "step load_gaps", items=told)
    fixed, _, _ = judge.fix_runs(runs)
    previous = rig.read_json("verdicts.json", {})

    def observations(item):
        kept = rejudge.capture_observations(rig, previous.get(item), files, pooled=True)
        if kept is None or kept.get("engine_broken"):
            return kept
        for (length, mode), cohort in fixed.items():
            lengths = (16, 60) if item == "#1388" else (16, 60, 300)
            full = mode in ("full", "legacy full") and length in lengths
            for run in cohort:
                if run.get("engine_broken") and (full or (item == "#1388" and judge.load_proxy_1388(run, mode))):
                    kept["engine_broken"] = run["engine_broken"]
                    ids = rig.run_of(run["file"], include_ids=True).get("evidence_ids", {})
                    if ids:
                        kept["probe_ids"] = list(ids.values())
                    return kept
        if any("engine_broken" in run for run in runs):
            # Live collection already saved the probe with its own run.
            kept["engine_broken"] = None
        return kept

    xruns, gaps = observations("#1388"), observations("#1404")
    if xruns is not None:
        rig.verdict("#1388", *judge.load_xruns_1388(runs), evidence=", ".join(files), kept=xruns)
    if gaps is not None:
        rig.verdict("#1404", *judge.load_gap_1404(runs), evidence=", ".join(files), kept=gaps)
    return 0


def judge_load_steps(rig):
    """The table over every condition's file there is (1388/load-steps-*.json)."""
    outs = {}
    for file in sorted(os.listdir(rig.folder(SECTION))):
        found = re.match(r"load-steps-(\w+)-(\d+)s-(600mhz|full)\.json$", file)
        if found:
            with open(os.path.join(rig.folder(SECTION), file), encoding="utf-8") as handle:
                outs["%s s, %s, %s" % (found.group(2), found.group(1),
                                       "600 MHz" if found.group(3) == "600mhz" else "full speed")] = json.load(handle)
    table = judge.load_steps(outs)
    table["proof"] = judge.load_steps_proof(rig.read_json(os.path.join(SECTION, "load-steps-proof.json"), None))[1]
    rig.save_json(SECTION, "load-steps-table", {k: v for k, v in table.items() if k != "text"})
    rig.write_evidence(SECTION, "load-steps-table.md", table["text"] + "\n\nThe probe's proof (#1408): " + table["proof"] + "\n")
    rig.log("#1388 load steps: costly %s\n%s" % (table["costly"], table["text"]))
    return 0


def socket_buffer(text):
    """sclang's socket's receive buffer and drops from `ss -uamn`'s skmem."""
    found = re.search(r"skmem:\(r\d+,rb(\d+),.*?d(\d+)\)", text)
    return {"rb": int(found.group(1)), "drops": int(found.group(2))} if found else None


def socket_buffers(rig):
    """#1391: the kernel's limits and sclang's socket's actual buffer."""
    out = {"rmem_max": rig.device.ssh("cat /proc/sys/net/core/rmem_max").strip(),
           "rmem_default": rig.device.ssh("cat /proc/sys/net/core/rmem_default").strip(),
           "ss": rig.device.ssh("ss -uamnp 'sport = :57120' 2>/dev/null || true")}
    out["sclang"] = socket_buffer(out["ss"])
    if out["sclang"] is None:
        # ss shows no skmem without the kernel's udp_diag module, which the rig
        # may not load; SuperCollider 3.13's SC_UdpInPort sets only
        # send_buffer_size (65536), so sclang's receive buffer is rmem_default
        out["sclang_by_source"] = {"rb": int(out["rmem_default"]), "why": "SC_ComPort.cpp sets only send_buffer_size; "
                                   "ss has no skmem without udp_diag"}
    rig.save_json(SECTION, "socket-buffers", out)
    rig.log("socket buffers (#1391): rmem_max %s, rmem_default %s, sclang's %s" % (
        out["rmem_max"], out["rmem_default"], out["sclang"]))
    return 0
