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

SECTION = "1388"
HERE = os.path.dirname(os.path.abspath(__file__))
DATA = "dust/data/strata"
RIG_AUDIO = norns.RIG_AUDIO
SCRATCH = "dust/audio/strata/scratch"  # under the device user's home (norns.home())
KEPT = ((DATA, "buf8.peaks"), (DATA, "buffers.data"))  # what the peaks step and the loads write, put back after
# each trial in this order: the load as Lua sends it, the engine's load with
# no Lua, then its steps (the reads need the snapshot the decode writes; mono
# writes the files readMono reads, not measured)
# (engineLoad last: loadSlot with no load number counts a load Lua never sent,
# so Lua's next load's report would carry a number Lua does not expect; a
# script reload after it re-allocates the engine and both counts start again)
ORDER = ["lua_load", "decode", "busy", "zero", "read", "readL", "zero", "readPieces",
         "mono", "zero", "readMono", "peaks", "unlink", "engineLoad"]
UNMEASURED = {"mono"}


def probe_text(long_path):
    with open(os.path.join(HERE, "load-steps.scd"), encoding="utf-8") as handle:
        return handle.read().replace("RIG_LONG_FILE", long_path).replace("RIG_SCRATCH", norns.home() + "/" + SCRATCH)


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


def load_steps(rig, limit="0", trials="3"):
    """The steps' xruns at the running tier and slot length, with the cores
    at 600 MHz when `limit` is 600 (the rig's put-back restores them)."""
    limited = section7.limit_cpus(rig) if str(limit) == "600" else False
    long_path = section3.make_signals(rig)["long"]
    status = rig.status()
    name = "load-steps-%s-%ss-%s" % (status.get("tier"), status.get("slot_seconds"), "600mhz" if limited else "full")
    kept = norns.keep_files(rig, KEPT)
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
                if state != "done":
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
    rig.save_json(SECTION, "load-steps-table", {k: v for k, v in table.items() if k != "text"})
    rig.write_evidence(SECTION, "load-steps-table.md", table["text"] + "\n")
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
